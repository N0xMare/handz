const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");

pub const Value = json_util.Value;
pub const HOLE = "<items>";

/// Returns a cloned copy of `items` with `cache_control: {"type": "ephemeral"}` added to the
/// last content block of each index in `points`. Input items are never mutated.
pub fn markCachePoints(allocator: Allocator, items: []const Value, points: []const usize) !Value {
    var out = json_util.Array.init(allocator);
    try out.ensureTotalCapacity(items.len);
    for (items, 0..) |it, idx| {
        if (!containsIdx(points, idx)) {
            try out.append(try json_util.clone(allocator, it));
            continue;
        }
        var cloned = try json_util.clone(allocator, it);
        if (cloned == .object) {
            if (cloned.object.getPtr("content")) |c_ptr| {
                if (c_ptr.* == .array and c_ptr.array.items.len > 0) {
                    const last = &c_ptr.array.items[c_ptr.array.items.len - 1];
                    if (last.* == .object) {
                        var cc: json_util.ObjectMap = .empty;
                        try json_util.putString(allocator, &cc, "type", "ephemeral");
                        try json_util.putValue(allocator, &last.object, "cache_control", .{ .object = cc });
                    }
                }
            }
        }
        try out.append(cloned);
    }
    return .{ .array = out };
}

fn containsIdx(points: []const usize, idx: usize) bool {
    for (points) |p| if (p == idx) return true;
    return false;
}

fn readEscapedStringRemainder(
    scanner: *std.json.Scanner,
    first: std.json.Token,
    buf: []u8,
) !?[]const u8 {
    var len: usize = 0;
    var overflow = false;
    var tok = first;
    while (true) {
        const piece: []const u8 = switch (tok) {
            .string => |s| s,
            .partial_string => |s| s,
            .partial_string_escaped_1 => |*a| a[0..],
            .partial_string_escaped_2 => |*a| a[0..],
            .partial_string_escaped_3 => |*a| a[0..],
            .partial_string_escaped_4 => |*a| a[0..],
            else => return error.SyntaxError,
        };
        if (!overflow) {
            if (len + piece.len > buf.len) {
                overflow = true;
            } else {
                @memcpy(buf[len .. len + piece.len], piece);
                len += piece.len;
            }
        }
        if (tok == .string) return if (overflow) null else buf[0..len];
        tok = try scanner.next();
    }
}

/// Sans-IO content-addressed calltrace encoder (`blobs.jsonl` + `requests.jsonl`).
pub const TraceEncoder = struct {
    gpa: Allocator,
    enabled: bool = true,
    seen: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    n: u64 = 0,
    last: std.ArrayList([32]u8) = .empty,
    pending_blobs: std.ArrayList([]u8) = .empty,
    pending_requests: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator) TraceEncoder {
        return .{
            .gpa = gpa,
        };
    }

    pub fn deinit(self: *TraceEncoder) void {
        self.seen.deinit(self.gpa);
        self.last.deinit(self.gpa);
        self.clearPending();
        self.pending_blobs.deinit(self.gpa);
        self.pending_requests.deinit(self.gpa);
    }

    pub fn clearPending(self: *TraceEncoder) void {
        for (self.pending_blobs.items) |l| self.gpa.free(l);
        self.pending_blobs.clearRetainingCapacity();
        for (self.pending_requests.items) |l| self.gpa.free(l);
        self.pending_requests.clearRetainingCapacity();
    }

    /// Validates a single `blobs.jsonl` line as a complete JSON object containing both a valid
    /// 64-hex `"h"` digest and a complete JSON `"v"` value before admitting the digest to `seen`.
    /// Silently ignores blank, torn, or malformed lines; propagates `error.OutOfMemory`.
    pub fn loadBlobLine(self: *TraceEncoder, raw_line: []const u8) Allocator.Error!void {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) return;

        var scanner = std.json.Scanner.initCompleteInput(self.gpa, line);
        defer scanner.deinit();

        const first = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (first != .object_begin) return;

        var digest_opt: ?[32]u8 = null;
        var has_value = false;

        while (true) {
            const peek = scanner.peekNextTokenType() catch return;
            if (peek == .object_end) {
                _ = scanner.next() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return,
                };
                break;
            }

            var key_buf: [16]u8 = undefined;
            const key_tok = scanner.next() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            const key: ?[]const u8 = switch (key_tok) {
                .string => |s| s,
                .partial_string,
                .partial_string_escaped_1,
                .partial_string_escaped_2,
                .partial_string_escaped_3,
                .partial_string_escaped_4,
                => readEscapedStringRemainder(&scanner, key_tok, &key_buf) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return,
                },
                else => return,
            };

            if (key != null and std.mem.eql(u8, key.?, "h")) {
                var hex_buf: [64]u8 = undefined;
                const val_tok = scanner.next() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return,
                };
                const hex_opt: ?[]const u8 = switch (val_tok) {
                    .string => |s| s,
                    .partial_string,
                    .partial_string_escaped_1,
                    .partial_string_escaped_2,
                    .partial_string_escaped_3,
                    .partial_string_escaped_4,
                    => readEscapedStringRemainder(&scanner, val_tok, &hex_buf) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return,
                    },
                    else => return,
                };
                const hex = hex_opt orelse return;
                digest_opt = json_util.digestFromHex(hex) orelse return;
            } else if (key != null and std.mem.eql(u8, key.?, "v")) {
                scanner.skipValue() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return,
                };
                has_value = true;
            } else {
                scanner.skipValue() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return,
                };
            }
        }

        const eof = scanner.next() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (eof != .end_of_document) return;

        if (digest_opt) |digest| {
            if (has_value) {
                try self.seen.put(self.gpa, digest, {});
            }
        }
    }

    /// Loads a single `requests.jsonl` line to advance `last` and `n` on resume.
    /// Silently ignores blank, non-request, or malformed lines; propagates `error.OutOfMemory`.
    pub fn loadRequestLine(self: *TraceEncoder, raw_line: []const u8) Allocator.Error!void {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) return;
        var parsed = json_util.parse(self.gpa, line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const kind = json_util.getString(parsed.value, "kind") orelse return;
        if (!std.mem.eql(u8, kind, "request")) return;
        const req_n = json_util.getInt(parsed.value, "n") orelse return;
        const keep_i = json_util.getInt(parsed.value, "keep") orelse 0;
        const add_arr = json_util.getArray(parsed.value, "add") orelse return;
        const keep: usize = if (keep_i <= 0)
            0
        else if (@as(u64, @intCast(keep_i)) >= self.last.items.len)
            self.last.items.len
        else
            @intCast(keep_i);

        var add_count: usize = 0;
        for (add_arr) |item| {
            if (item == .string and json_util.digestFromHex(item.string) != null) add_count += 1;
        }
        try self.last.ensureTotalCapacity(self.gpa, keep + add_count);
        self.last.shrinkRetainingCapacity(keep);
        for (add_arr) |item| {
            if (item == .string) {
                if (json_util.digestFromHex(item.string)) |digest| {
                    self.last.appendAssumeCapacity(digest);
                }
            }
        }
        self.n = @intCast(@max(0, req_n));
    }

    /// Rehydrates `seen`, `n`, and `last` from existing `blobs.jsonl` & `requests.jsonl` on resume.
    pub fn loadExisting(self: *TraceEncoder, blobs_jsonl: []const u8, requests_jsonl: []const u8) Allocator.Error!void {
        var b_lines = std.mem.splitScalar(u8, blobs_jsonl, '\n');
        while (b_lines.next()) |line| {
            try self.loadBlobLine(line);
        }
        var r_lines = std.mem.splitScalar(u8, requests_jsonl, '\n');
        while (r_lines.next()) |line| {
            try self.loadRequestLine(line);
        }
    }

    fn putRawDigest(self: *TraceEncoder, raw_json: []const u8, digest: [32]u8) !void {
        if (!self.enabled) return;
        const gop = try self.seen.getOrPut(self.gpa, digest);
        if (!gop.found_existing) {
            errdefer _ = self.seen.remove(digest);
            const h = json_util.hexFromDigest(digest);
            const line = try std.fmt.allocPrint(self.gpa, "{{\"h\":\"{s}\",\"v\":{s}}}\n", .{ &h, raw_json });
            errdefer self.gpa.free(line);
            try self.pending_blobs.append(self.gpa, line);
        }
    }

    pub fn putRaw(self: *TraceEncoder, raw_json: []const u8, digest: [32]u8) !void {
        try self.putRawDigest(raw_json, digest);
    }

    pub fn put(self: *TraceEncoder, val: Value) ![32]u8 {
        const text = try json_util.stringify(self.gpa, val);
        defer self.gpa.free(text);
        const digest = json_util.sha256Bytes(text);
        try self.putRawDigest(text, digest);
        return digest;
    }

    pub fn recordRequest(
        self: *TraceEncoder,
        body: Value,
        key: []const u8,
        turn: u64,
        ts_s: f64,
        cache_points: []const usize,
        wire_bytes: []const u8,
    ) !u64 {
        if (!self.enabled) {
            self.n +|= 1;
            return self.n;
        }
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        const items_slice: []const Value = if (body == .object) (json_util.getArray(body, key) orelse &.{}) else &.{};
        const digests = try aa.alloc([32]u8, items_slice.len);
        for (items_slice, 0..) |it, idx| {
            digests[idx] = try self.put(it);
        }

        var frame_obj: json_util.ObjectMap = .empty;
        if (body == .object) {
            var it = body.object.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, key)) {
                    try json_util.putString(aa, &frame_obj, entry.key_ptr.*, HOLE);
                } else {
                    try frame_obj.put(aa, entry.key_ptr.*, entry.value_ptr.*);
                }
            }
        }
        const frame_digest = try self.put(.{ .object = frame_obj });
        return self.emitRequestRecord(aa, frame_digest, key, turn, ts_s, digests, cache_points, wire_bytes);
    }

    /// Records a request using pre-serialized wire item JSON slices and cached binary SHA-256 digests
    /// (bit-for-bit identical to `recordRequest`, avoiding O(N) re-stringification, re-hashing,
    /// and redundant hashmap lookups on the unchanged prefix).
    pub fn recordRequestFast(
        self: *TraceEncoder,
        trace_frame: Value,
        key: []const u8,
        wire_items: []const []const u8,
        wire_digests: []const [32]u8,
        turn: u64,
        ts_s: f64,
        cache_points: []const usize,
        wire_bytes: []const u8,
    ) !u64 {
        return self.recordRequestFastWithRawTools(
            trace_frame,
            key,
            wire_items,
            wire_digests,
            null,
            turn,
            ts_s,
            cache_points,
            wire_bytes,
        );
    }

    /// Variant of `recordRequestFast` that splices pre-serialized `raw_tools_json` into `"tools"`
    /// when `trace_frame` holds a placeholder string for `"tools"`.
    pub fn recordRequestFastWithRawTools(
        self: *TraceEncoder,
        trace_frame: Value,
        key: []const u8,
        wire_items: []const []const u8,
        wire_digests: []const [32]u8,
        raw_tools_json: ?[]const u8,
        turn: u64,
        ts_s: f64,
        cache_points: []const usize,
        wire_bytes: []const u8,
    ) !u64 {
        if (!self.enabled) {
            self.n +|= 1;
            return self.n;
        }
        std.debug.assert(wire_items.len == wire_digests.len);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        // Compute shared prefix FIRST so unchanged items [0..keep) skip hashmap lookups.
        var keep: usize = 0;
        const max_keep = @min(wire_digests.len, self.last.items.len);
        while (keep < max_keep and std.mem.eql(u8, &wire_digests[keep], &self.last.items[keep])) : (keep += 1) {}

        const put_start: usize = if (self.seen.count() == 0) 0 else keep;
        for (wire_items[put_start..], wire_digests[put_start..]) |raw_item, digest| {
            try self.putRawDigest(raw_item, digest);
        }

        const frame_digest: [32]u8 = if (raw_tools_json != null and
            trace_frame == .object and
            trace_frame.object.get("tools") != null)
        blk: {
            const text = try json_util.stringifyObjectWithRawField(self.gpa, trace_frame.object, "tools", raw_tools_json.?);
            defer self.gpa.free(text);
            const digest = json_util.sha256Bytes(text);
            try self.putRawDigest(text, digest);
            break :blk digest;
        } else try self.put(trace_frame);

        return self.emitRequestRecordWithKeep(aa, frame_digest, key, turn, ts_s, wire_digests, keep, cache_points, wire_bytes);
    }

    fn emitRequestRecord(
        self: *TraceEncoder,
        aa: Allocator,
        frame_digest: [32]u8,
        key: []const u8,
        turn: u64,
        ts_s: f64,
        digests: []const [32]u8,
        cache_points: []const usize,
        wire_bytes: []const u8,
    ) !u64 {
        var keep: usize = 0;
        const max_keep = @min(digests.len, self.last.items.len);
        while (keep < max_keep and std.mem.eql(u8, &digests[keep], &self.last.items[keep])) : (keep += 1) {}
        return self.emitRequestRecordWithKeep(aa, frame_digest, key, turn, ts_s, digests, keep, cache_points, wire_bytes);
    }

    fn emitRequestRecordWithKeep(
        self: *TraceEncoder,
        aa: Allocator,
        frame_digest: [32]u8,
        key: []const u8,
        turn: u64,
        ts_s: f64,
        digests: []const [32]u8,
        keep: usize,
        cache_points: []const usize,
        wire_bytes: []const u8,
    ) !u64 {
        try self.last.ensureTotalCapacity(self.gpa, digests.len);

        const next_n = self.n +| 1;
        const frame_hash = json_util.hexFromDigest(frame_digest);
        const wire_sha = json_util.sha256Hex(wire_bytes);

        var add_arr = json_util.Array.init(aa);
        try add_arr.ensureTotalCapacity(digests.len - keep);
        for (digests[keep..]) |d| {
            const h = json_util.hexFromDigest(d);
            try add_arr.append(.{ .string = try aa.dupe(u8, &h) });
        }

        var rec: json_util.ObjectMap = .empty;
        try json_util.putInt(aa, &rec, "n", @intCast(@min(next_n, @as(u64, std.math.maxInt(i64)))));
        try json_util.putString(aa, &rec, "kind", "request");
        try json_util.putFloat(aa, &rec, "ts", @round(ts_s * 1000.0) / 1000.0);
        try json_util.putInt(aa, &rec, "turn", @intCast(@min(turn, @as(u64, std.math.maxInt(i64)))));
        try json_util.putString(aa, &rec, "frame", &frame_hash);
        try json_util.putString(aa, &rec, "key", key);
        try json_util.putInt(aa, &rec, "keep", @intCast(keep));
        try json_util.putValue(aa, &rec, "add", .{ .array = add_arr });
        try json_util.putInt(aa, &rec, "items", @intCast(digests.len));
        try json_util.putString(aa, &rec, "sha", &wire_sha);
        try json_util.putInt(aa, &rec, "bytes", @intCast(wire_bytes.len));
        if (cache_points.len > 0) {
            var cp = json_util.Array.init(aa);
            try cp.ensureTotalCapacity(cache_points.len);
            for (cache_points) |p| try cp.append(.{ .integer = @intCast(p) });
            try json_util.putValue(aa, &rec, "cache_points", .{ .array = cp });
        }

        try self.emitRecord(.{ .object = rec });

        // Retain unchanged prefix [0..keep) in place and append only the new suffix.
        self.n = next_n;
        self.last.shrinkRetainingCapacity(keep);
        self.last.appendSliceAssumeCapacity(digests[keep..]);
        return self.n;
    }

    pub fn recordResponseOk(
        self: *TraceEncoder,
        n: u64,
        ts_s: f64,
        latency_s: f64,
        status: []const u8,
        output: Value,
        usage: Value,
        stop_reason: ?[]const u8,
        refusal: ?Value,
        incomplete_details: ?Value,
    ) !void {
        if (!self.enabled) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        var rec: json_util.ObjectMap = .empty;
        try json_util.putInt(aa, &rec, "n", @intCast(@min(n, @as(u64, std.math.maxInt(i64)))));
        try json_util.putString(aa, &rec, "kind", "response");
        try json_util.putFloat(aa, &rec, "ts", @round(ts_s * 1000.0) / 1000.0);
        try json_util.putBool(aa, &rec, "ok", true);
        try json_util.putFloat(aa, &rec, "latency_s", @round(latency_s * 1000.0) / 1000.0);
        try json_util.putString(aa, &rec, "status", status);

        if (output == .array) {
            var out_hashes = json_util.Array.init(aa);
            for (output.array.items) |it| {
                const h = json_util.hexFromDigest(try self.put(it));
                try out_hashes.append(.{ .string = try aa.dupe(u8, &h) });
            }
            try json_util.putValue(aa, &rec, "output", .{ .array = out_hashes });
        } else {
            const h = json_util.hexFromDigest(try self.put(output));
            var out_hashes = json_util.Array.init(aa);
            try out_hashes.append(.{ .string = try aa.dupe(u8, &h) });
            try json_util.putValue(aa, &rec, "output", .{ .array = out_hashes });
        }
        try json_util.putValue(aa, &rec, "usage", usage);
        if (stop_reason) |sr| try json_util.putString(aa, &rec, "stop_reason", sr);
        if (refusal) |rf| try json_util.putValue(aa, &rec, "refusal", rf);
        if (incomplete_details) |inc| try json_util.putValue(aa, &rec, "incomplete_details", inc);

        try self.emitRecord(.{ .object = rec });
    }

    pub fn recordResponseErr(
        self: *TraceEncoder,
        n: u64,
        ts_s: f64,
        latency_s: f64,
        error_type: []const u8,
        status: ?u16,
        code: ?[]const u8,
        error_text: []const u8,
    ) !void {
        if (!self.enabled) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        var rec: json_util.ObjectMap = .empty;
        try json_util.putInt(aa, &rec, "n", @intCast(@min(n, @as(u64, std.math.maxInt(i64)))));
        try json_util.putString(aa, &rec, "kind", "response");
        try json_util.putFloat(aa, &rec, "ts", @round(ts_s * 1000.0) / 1000.0);
        try json_util.putBool(aa, &rec, "ok", false);
        try json_util.putFloat(aa, &rec, "latency_s", @round(latency_s * 1000.0) / 1000.0);
        try json_util.putString(aa, &rec, "error_type", error_type);
        if (status) |st| try json_util.putInt(aa, &rec, "status", st);
        if (code) |c| try json_util.putString(aa, &rec, "code", c);
        try json_util.putString(aa, &rec, "error", error_text);
        try self.emitRecord(.{ .object = rec });
    }

    pub fn recordNote(self: *TraceEncoder, n: ?u64, kind: []const u8, ts_s: f64, text: []const u8) !void {
        if (!self.enabled) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        var rec: json_util.ObjectMap = .empty;
        if (n) |req_n| {
            try json_util.putInt(aa, &rec, "n", @intCast(@min(req_n, @as(u64, std.math.maxInt(i64)))));
        } else {
            try json_util.putValue(aa, &rec, "n", .null);
        }
        try json_util.putString(aa, &rec, "kind", kind);
        try json_util.putFloat(aa, &rec, "ts", @round(ts_s * 1000.0) / 1000.0);
        try json_util.putString(aa, &rec, "text", text);
        try self.emitRecord(.{ .object = rec });
    }

    pub fn recordEdit(
        self: *TraceEncoder,
        turn: u64,
        when: []const u8,
        ts_s: f64,
        old_items: []const Value,
        new_items: []const Value,
    ) !void {
        if (!self.enabled) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        const before = try aa.alloc([32]u8, old_items.len);
        for (old_items, 0..) |it, idx| before[idx] = try self.put(it);
        const after = try aa.alloc([32]u8, new_items.len);
        for (new_items, 0..) |it, idx| after[idx] = try self.put(it);

        var in_before = std.AutoHashMap([32]u8, void).init(aa);
        for (before) |d| try in_before.put(d, {});
        var in_after = std.AutoHashMap([32]u8, void).init(aa);
        for (after) |d| try in_after.put(d, {});

        var removed_arr = json_util.Array.init(aa);
        for (before) |d| {
            if (!in_after.contains(d)) {
                const h = json_util.hexFromDigest(d);
                try removed_arr.append(.{ .string = try aa.dupe(u8, &h) });
            }
        }
        var added_arr = json_util.Array.init(aa);
        for (after) |d| {
            if (!in_before.contains(d)) {
                const h = json_util.hexFromDigest(d);
                try added_arr.append(.{ .string = try aa.dupe(u8, &h) });
            }
        }
        var after_arr = json_util.Array.init(aa);
        for (after) |d| {
            const h = json_util.hexFromDigest(d);
            try after_arr.append(.{ .string = try aa.dupe(u8, &h) });
        }

        var rec: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &rec, "kind", "edit");
        try json_util.putFloat(aa, &rec, "ts", @round(ts_s * 1000.0) / 1000.0);
        try json_util.putInt(aa, &rec, "turn", @intCast(turn));
        try json_util.putString(aa, &rec, "when", when);
        try json_util.putValue(aa, &rec, "removed", .{ .array = removed_arr });
        try json_util.putValue(aa, &rec, "added", .{ .array = added_arr });
        try json_util.putValue(aa, &rec, "after", .{ .array = after_arr });
        try self.emitRecord(.{ .object = rec });
    }

    fn emitRecord(self: *TraceEncoder, rec: Value) !void {
        const s = try json_util.stringify(self.gpa, rec);
        defer self.gpa.free(s);
        const line = try std.fmt.allocPrint(self.gpa, "{s}\n", .{s});
        errdefer self.gpa.free(line);
        try self.pending_requests.append(self.gpa, line);
    }
};

pub const RebuiltRequest = struct {
    n: u64,
    turn: u64,
    frame_hash: []const u8,
    key: []const u8,
    item_hashes: []const []const u8,
    cache_points: []const usize,
    sha: []const u8,
    bytes: usize,
    new_count: usize,
};

pub const TraceReader = struct {
    arena: std.heap.ArenaAllocator,
    blobs: std.StringHashMap(Value),
    requests: std.array_hash_map.Auto(u64, RebuiltRequest),
    response_ok: std.AutoHashMap(u64, bool),
    response_summary: std.AutoHashMap(u64, []const u8),
    edit_count: usize = 0,
    failed_count: usize = 0,

    pub fn parse(gpa: Allocator, blobs_jsonl: []const u8, requests_jsonl: []const u8) !TraceReader {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var blobs = std.StringHashMap(Value).init(aa);
        var b_lines = std.mem.splitScalar(u8, blobs_jsonl, '\n');
        while (b_lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const v = json_util.parseLeaky(aa, line) catch continue;
            if (v != .object) continue;
            const h = json_util.getString(v, "h") orelse continue;
            const val = v.object.get("v") orelse continue;
            try blobs.put(h, val);
        }

        var requests: std.array_hash_map.Auto(u64, RebuiltRequest) = .empty;
        var response_ok = std.AutoHashMap(u64, bool).init(aa);
        var response_summary = std.AutoHashMap(u64, []const u8).init(aa);
        var edit_count: usize = 0;
        var failed_count: usize = 0;

        var last: std.ArrayList([]const u8) = .empty;
        var r_lines = std.mem.splitScalar(u8, requests_jsonl, '\n');
        while (r_lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const v = json_util.parseLeaky(aa, line) catch continue;
            if (v != .object) continue;
            const kind = json_util.getString(v, "kind") orelse continue;
            if (std.mem.eql(u8, kind, "request")) {
                const n: u64 = @intCast(@max(0, json_util.getInt(v, "n") orelse 0));
                const turn: u64 = @intCast(@max(0, json_util.getInt(v, "turn") orelse 0));
                const frame = json_util.getString(v, "frame") orelse continue;
                const key = json_util.getString(v, "key") orelse continue;
                const sha_s = json_util.getString(v, "sha") orelse "";
                const bytes_i = json_util.getInt(v, "bytes") orelse 0;
                const bytes: usize = if (bytes_i <= 0)
                    0
                else
                    @intCast(@min(@as(u64, @intCast(bytes_i)), @as(u64, std.math.maxInt(usize))));
                const keep_i = json_util.getInt(v, "keep") orelse 0;
                const keep: usize = if (keep_i <= 0)
                    0
                else if (@as(u64, @intCast(keep_i)) >= last.items.len)
                    last.items.len
                else
                    @intCast(keep_i);
                const add_arr = json_util.getArray(v, "add") orelse &.{};

                last.shrinkRetainingCapacity(keep);
                for (add_arr) |h_val| {
                    if (h_val == .string) try last.append(aa, h_val.string);
                }
                const list_copy = try aa.dupe([]const u8, last.items);

                var cp_list: std.ArrayList(usize) = .empty;
                if (json_util.getArray(v, "cache_points")) |cp_arr| {
                    for (cp_arr) |p| {
                        if (p == .integer and p.integer >= 0 and @as(u64, @intCast(p.integer)) <= @as(u64, std.math.maxInt(usize))) {
                            try cp_list.append(aa, @intCast(p.integer));
                        }
                    }
                }
                try requests.put(aa, n, .{
                    .n = n,
                    .turn = turn,
                    .frame_hash = frame,
                    .key = key,
                    .item_hashes = list_copy,
                    .cache_points = try cp_list.toOwnedSlice(aa),
                    .sha = sha_s,
                    .bytes = bytes,
                    .new_count = add_arr.len,
                });
            } else if (std.mem.eql(u8, kind, "edit")) {
                edit_count += 1;
            } else if (std.mem.eql(u8, kind, "response")) {
                const n: u64 = @intCast(@max(0, json_util.getInt(v, "n") orelse 0));
                const ok = json_util.getBool(v, "ok") orelse false;
                try response_ok.put(n, ok);
                if (!ok) {
                    failed_count += 1;
                    if (json_util.getInt(v, "status")) |st| {
                        try response_summary.put(n, try std.fmt.allocPrint(aa, "failed: HTTP {d}", .{st}));
                    } else if (json_util.getString(v, "error_type")) |et| {
                        try response_summary.put(n, try std.fmt.allocPrint(aa, "failed: {s}", .{et}));
                    } else {
                        try response_summary.put(n, "failed");
                    }
                } else {
                    const usage = v.object.get("usage");
                    const inp: i64 = if (usage) |u| (json_util.getInt(u, "input_tokens") orelse 0) else 0;
                    const outp: i64 = if (usage) |u| (json_util.getInt(u, "output_tokens") orelse 0) else 0;
                    try response_summary.put(n, try std.fmt.allocPrint(aa, "ok · {d} in, {d} out", .{ inp, outp }));
                }
            }
        }

        return .{
            .arena = arena,
            .blobs = blobs,
            .requests = requests,
            .response_ok = response_ok,
            .response_summary = response_summary,
            .edit_count = edit_count,
            .failed_count = failed_count,
        };
    }

    pub fn deinit(self: *TraceReader) void {
        self.arena.deinit();
    }

    pub fn rebuildBody(self: *const TraceReader, allocator: Allocator, n: u64) !?Value {
        const rec = self.requests.get(n) orelse return null;
        const frame_val = self.blobs.get(rec.frame_hash) orelse return null;
        var body = try json_util.clone(allocator, frame_val);
        if (body != .object) return null;

        const items = try allocator.alloc(Value, rec.item_hashes.len);
        defer allocator.free(items);
        for (rec.item_hashes, 0..) |h, idx| {
            items[idx] = self.blobs.get(h) orelse return null;
        }
        const marked = try markCachePoints(allocator, items, rec.cache_points);
        try json_util.putValue(allocator, &body.object, rec.key, marked);
        return body;
    }

    pub fn verify(self: *const TraceReader, allocator: Allocator, n: u64) !bool {
        const rec = self.requests.get(n) orelse return false;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const body = (try self.rebuildBody(arena.allocator(), n)) orelse return false;
        const raw = try json_util.stringify(arena.allocator(), body);
        const h = json_util.sha256Hex(raw);
        return std.mem.eql(u8, &h, rec.sha);
    }
};

test "calltrace encodes prefix deltas, transient cache_points, and verifies exact rebuild" {
    const gpa = std.testing.allocator;
    var enc = TraceEncoder.init(gpa);
    defer enc.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const body1 = try json_util.parseLeaky(
        aa,
        "{\"model\":\"claude-opus-5-5\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}]}",
    );
    const wire1 = try json_util.stringify(aa, body1);
    const n1 = try enc.recordRequest(body1, "messages", 1, 100.0, &.{}, wire1);
    try std.testing.expectEqual(@as(u64, 1), n1);

    const body2 = try json_util.parseLeaky(
        aa,
        "{\"model\":\"claude-opus-5-5\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]},{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}]}",
    );
    const marked2 = try markCachePoints(aa, body2.object.get("messages").?.array.items, &.{0});
    var sent2 = try json_util.clone(aa, body2);
    try json_util.putValue(aa, &sent2.object, "messages", marked2);
    const wire2 = try json_util.stringify(aa, sent2);
    const n2 = try enc.recordRequest(body2, "messages", 2, 101.0, &.{0}, wire2);
    try std.testing.expectEqual(@as(u64, 2), n2);

    var blobs_buf: std.ArrayList(u8) = .empty;
    defer blobs_buf.deinit(gpa);
    for (enc.pending_blobs.items) |l| try blobs_buf.appendSlice(gpa, l);
    var reqs_buf: std.ArrayList(u8) = .empty;
    defer reqs_buf.deinit(gpa);
    for (enc.pending_requests.items) |l| try reqs_buf.appendSlice(gpa, l);

    var reader = try TraceReader.parse(gpa, blobs_buf.items, reqs_buf.items);
    defer reader.deinit();

    try std.testing.expect(try reader.verify(gpa, 1));
    try std.testing.expect(try reader.verify(gpa, 2));
    try std.testing.expectEqual(@as(usize, 1), reader.requests.get(2).?.new_count);

    var enc_fast = TraceEncoder.init(gpa);
    defer enc_fast.deinit();
    const frame1 = try json_util.parseLeaky(aa, "{\"model\":\"claude-opus-5-5\",\"messages\":\"<items>\"}");
    const item0 = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}";
    const d0 = json_util.sha256Bytes(item0);
    const fn1 = try enc_fast.recordRequestFast(frame1, "messages", &.{item0}, &.{d0}, 1, 100.0, &.{}, wire1);
    try std.testing.expectEqual(@as(u64, 1), fn1);
    try std.testing.expectEqualStrings(enc.pending_requests.items[0], enc_fast.pending_requests.items[0]);
}

test "calltrace TraceEncoder OOM safety leaves zero leaked keys or lines" {
    const TestFn = struct {
        fn run(alloc: Allocator) !void {
            var enc = TraceEncoder.init(alloc);
            defer enc.deinit();

            var parsed = try json_util.parse(
                alloc,
                "{\"model\":\"claude-opus-5-5\",\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}]}",
            );
            defer parsed.deinit();

            const wire = try json_util.stringify(alloc, parsed.value);
            defer alloc.free(wire);

            _ = try enc.recordRequest(parsed.value, "messages", 1, 100.0, &.{}, wire);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, TestFn.run, .{});
}

test "calltrace safely bounds untrusted >u32 integers without wasm32 @intCast panic" {
    const gpa = std.testing.allocator;
    const huge_reqs =
        "{\"n\":1,\"kind\":\"request\",\"turn\":1,\"frame\":\"f1\",\"key\":\"messages\",\"keep\":5000000000,\"add\":[],\"sha\":\"aa\",\"bytes\":5000000000,\"cache_points\":[0,5000000000]}\n";

    var enc = TraceEncoder.init(gpa);
    defer enc.deinit();
    try enc.loadExisting("", huge_reqs);
    try std.testing.expectEqual(@as(u64, 1), enc.n);

    var reader = try TraceReader.parse(gpa, "", huge_reqs);
    defer reader.deinit();
    try std.testing.expect(reader.requests.get(1) != null);
}

test "calltrace prefix-first recordRequestFastWithRawTools and loadExisting [32]u8 dedup" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const tools_raw = "[{\"type\":\"function\",\"name\":\"bash\"}]";
    const frame = try json_util.parseLeaky(aa, "{\"model\":\"gpt-6-astra\",\"input\":\"<items>\",\"tools\":\"<tools>\"}");
    const item0 = "{\"role\":\"user\",\"content\":\"turn1\"}";
    const item1 = "{\"role\":\"assistant\",\"content\":\"reply1\"}";
    const item2 = "{\"role\":\"user\",\"content\":\"turn2\"}";
    const h0 = json_util.sha256Bytes(item0);
    const h1 = json_util.sha256Bytes(item1);
    const h2 = json_util.sha256Bytes(item2);

    const wire1 = try json_util.stringifyObjectWithRawArrayAndField(aa, frame.object, "input", &.{item0}, "tools", tools_raw);
    const wire2 = try json_util.stringifyObjectWithRawArrayAndField(aa, frame.object, "input", &.{ item0, item1 }, "tools", tools_raw);
    const wire3 = try json_util.stringifyObjectWithRawArrayAndField(aa, frame.object, "input", &.{ item0, item1, item2 }, "tools", tools_raw);

    var enc = TraceEncoder.init(gpa);
    defer enc.deinit();
    _ = try enc.recordRequestFastWithRawTools(frame, "input", &.{item0}, &.{h0}, tools_raw, 1, 10.0, &.{}, wire1);
    try std.testing.expectEqual(@as(usize, 2), enc.seen.count());
    _ = try enc.recordRequestFastWithRawTools(frame, "input", &.{ item0, item1 }, &.{ h0, h1 }, tools_raw, 2, 11.0, &.{}, wire2);
    try std.testing.expectEqual(@as(usize, 3), enc.seen.count());

    var blobs_buf: std.ArrayList(u8) = .empty;
    defer blobs_buf.deinit(gpa);
    for (enc.pending_blobs.items) |l| try blobs_buf.appendSlice(gpa, l);
    var reqs_buf: std.ArrayList(u8) = .empty;
    defer reqs_buf.deinit(gpa);
    for (enc.pending_requests.items) |l| try reqs_buf.appendSlice(gpa, l);

    var enc2 = TraceEncoder.init(gpa);
    defer enc2.deinit();
    try enc2.loadExisting(blobs_buf.items, reqs_buf.items);
    try std.testing.expectEqual(@as(usize, 3), enc2.seen.count());
    _ = try enc2.recordRequestFastWithRawTools(frame, "input", &.{ item0, item1, item2 }, &.{ h0, h1, h2 }, tools_raw, 3, 12.0, &.{}, wire3);
    try std.testing.expectEqual(@as(usize, 1), enc2.pending_blobs.items.len);

    for (enc2.pending_blobs.items) |l| try blobs_buf.appendSlice(gpa, l);
    for (enc2.pending_requests.items) |l| try reqs_buf.appendSlice(gpa, l);

    var reader = try TraceReader.parse(gpa, blobs_buf.items, reqs_buf.items);
    defer reader.deinit();
    try std.testing.expect(try reader.verify(gpa, 1));
    try std.testing.expect(try reader.verify(gpa, 2));
    try std.testing.expect(try reader.verify(gpa, 3));
}

test "calltrace loadBlobLine rejects torn hash prefixes and supports streaming load" {
    const gpa = std.testing.allocator;
    const item = "{\"role\":\"user\",\"content\":\"hello\"}";
    const digest = json_util.sha256Bytes(item);
    const hex = json_util.hexFromDigest(digest);

    var enc = TraceEncoder.init(gpa);
    defer enc.deinit();

    // 70-byte torn prefix (missing value & closing brace) MUST NOT be admitted to seen.
    const torn_prefix = try std.fmt.allocPrint(gpa, "{{\"h\":\"{s}\"", .{&hex});
    defer gpa.free(torn_prefix);
    try enc.loadBlobLine(torn_prefix);
    try std.testing.expectEqual(@as(usize, 0), enc.seen.count());

    // Valid JSON object missing "v" field MUST NOT be admitted.
    const missing_v = try std.fmt.allocPrint(gpa, "{{\"h\":\"{s}\"}}", .{&hex});
    defer gpa.free(missing_v);
    try enc.loadBlobLine(missing_v);
    try std.testing.expectEqual(@as(usize, 0), enc.seen.count());

    // Truncated "v" object MUST NOT be admitted.
    const torn_v = try std.fmt.allocPrint(gpa, "{{\"h\":\"{s}\",\"v\":{{\"role\":\"user\"", .{&hex});
    defer gpa.free(torn_v);
    try enc.loadBlobLine(torn_v);
    try std.testing.expectEqual(@as(usize, 0), enc.seen.count());

    // Trailing garbage after closing brace MUST NOT be admitted.
    const trailing = try std.fmt.allocPrint(gpa, "{{\"h\":\"{s}\",\"v\":{s}}}junk", .{ &hex, item });
    defer gpa.free(trailing);
    try enc.loadBlobLine(trailing);
    try std.testing.expectEqual(@as(usize, 0), enc.seen.count());

    // Complete valid blob line IS admitted (both canonical and reversed key order).
    const valid = try std.fmt.allocPrint(gpa, "{{\"h\":\"{s}\",\"v\":{s}}}", .{ &hex, item });
    defer gpa.free(valid);
    try enc.loadBlobLine(valid);
    try std.testing.expectEqual(@as(usize, 1), enc.seen.count());
    try std.testing.expect(enc.seen.contains(digest));

    const item2 = "{\"role\":\"assistant\",\"content\":\"world\"}";
    const d2 = json_util.sha256Bytes(item2);
    const h2 = json_util.hexFromDigest(d2);
    const reversed = try std.fmt.allocPrint(gpa, "{{\"v\":{s},\"h\":\"{s}\"}}", .{ item2, &h2 });
    defer gpa.free(reversed);
    try enc.loadBlobLine(reversed);
    try std.testing.expectEqual(@as(usize, 2), enc.seen.count());
    try std.testing.expect(enc.seen.contains(d2));

    // Streaming request line load updates last and n accurately.
    const req1 = try std.fmt.allocPrint(gpa, "{{\"n\":1,\"kind\":\"request\",\"keep\":0,\"add\":[\"{s}\"]}}", .{&hex});
    defer gpa.free(req1);
    const req2 = try std.fmt.allocPrint(gpa, "{{\"n\":2,\"kind\":\"request\",\"keep\":1,\"add\":[\"{s}\"]}}", .{&h2});
    defer gpa.free(req2);
    try enc.loadRequestLine(req1);
    try enc.loadRequestLine(req2);
    try std.testing.expectEqual(@as(u64, 2), enc.n);
    try std.testing.expectEqual(@as(usize, 2), enc.last.items.len);
    try std.testing.expectEqualSlices(u8, &digest, &enc.last.items[0]);
    try std.testing.expectEqualSlices(u8, &d2, &enc.last.items[1]);
}
