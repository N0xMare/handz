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

fn hexNibble(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

fn hexToDigest(hex: []const u8) ?[32]u8 {
    if (hex.len != 64) return null;
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = hexNibble(hex[i * 2]) orelse return null;
        const lo = hexNibble(hex[i * 2 + 1]) orelse return null;
        out[i] = (@as(u8, hi) << 4) | @as(u8, lo);
    }
    return out;
}

/// Sans-IO content-addressed calltrace encoder (`blobs.jsonl` + `requests.jsonl`).
pub const TraceEncoder = struct {
    gpa: Allocator,
    enabled: bool = true,
    seen: std.AutoHashMapUnmanaged([32]u8, void) = .empty,
    n: u64 = 0,
    last: std.ArrayList([64]u8) = .empty,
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

    /// Rehydrates `seen`, `n`, and `last` from existing `blobs.jsonl` & `requests.jsonl` on resume.
    pub fn loadExisting(self: *TraceEncoder, blobs_jsonl: []const u8, requests_jsonl: []const u8) !void {
        var b_lines = std.mem.splitScalar(u8, blobs_jsonl, '\n');
        while (b_lines.next()) |line| {
            if (line.len >= 70 and std.mem.startsWith(u8, line, "{\"h\":\"")) {
                const h = line[6..70];
                if (hexToDigest(h)) |digest| {
                    try self.seen.put(self.gpa, digest, {});
                }
            }
        }
        var r_lines = std.mem.splitScalar(u8, requests_jsonl, '\n');
        while (r_lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;
            var parsed = json_util.parse(self.gpa, line) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const kind = json_util.getString(parsed.value, "kind") orelse continue;
            if (!std.mem.eql(u8, kind, "request")) continue;
            const req_n = json_util.getInt(parsed.value, "n") orelse continue;
            const keep_i = json_util.getInt(parsed.value, "keep") orelse 0;
            const add_arr = json_util.getArray(parsed.value, "add") orelse continue;
            const keep: usize = if (keep_i <= 0)
                0
            else if (@as(u64, @intCast(keep_i)) >= self.last.items.len)
                self.last.items.len
            else
                @intCast(keep_i);
            self.last.shrinkRetainingCapacity(keep);
            for (add_arr) |item| {
                if (item == .string and item.string.len == 64) {
                    var h: [64]u8 = undefined;
                    @memcpy(&h, item.string);
                    try self.last.append(self.gpa, h);
                }
            }
            self.n = @intCast(@max(0, req_n));
        }
    }

    fn putRawDigest(self: *TraceEncoder, raw_json: []const u8, h: [64]u8, digest: [32]u8) !void {
        if (!self.enabled) return;
        const gop = try self.seen.getOrPut(self.gpa, digest);
        if (!gop.found_existing) {
            errdefer _ = self.seen.remove(digest);
            const line = try std.fmt.allocPrint(self.gpa, "{{\"h\":\"{s}\",\"v\":{s}}}\n", .{ &h, raw_json });
            errdefer self.gpa.free(line);
            try self.pending_blobs.append(self.gpa, line);
        }
    }

    pub fn putRaw(self: *TraceEncoder, raw_json: []const u8, h: [64]u8) !void {
        if (!self.enabled) return;
        const digest = hexToDigest(&h) orelse blk: {
            var d: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(raw_json, &d, .{});
            break :blk d;
        };
        try self.putRawDigest(raw_json, h, digest);
    }

    pub fn put(self: *TraceEncoder, val: Value) ![64]u8 {
        const text = try json_util.stringify(self.gpa, val);
        defer self.gpa.free(text);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        const h = std.fmt.bytesToHex(digest, .lower);
        try self.putRawDigest(text, h, digest);
        return h;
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
        const hs = try aa.alloc([64]u8, items_slice.len);
        for (items_slice, 0..) |it, idx| {
            hs[idx] = try self.put(it);
        }

        // Build frame with key replaced by "<items>"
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
        const frame_hash = try self.put(.{ .object = frame_obj });
        return self.emitRequestRecord(aa, frame_hash, key, turn, ts_s, hs, cache_points, wire_bytes);
    }

    /// Records a request using pre-serialized wire item JSON slices and cached SHA-256 hashes
    /// (bit-for-bit identical to `recordRequest`, avoiding O(N) re-stringification, re-hashing,
    /// and redundant hashmap lookups on the unchanged prefix).
    pub fn recordRequestFast(
        self: *TraceEncoder,
        trace_frame: Value,
        key: []const u8,
        wire_items_json: []const []const u8,
        wire_item_hashes: []const [64]u8,
        turn: u64,
        ts_s: f64,
        cache_points: []const usize,
        wire_bytes: []const u8,
    ) !u64 {
        return self.recordRequestFastWithRawTools(
            trace_frame,
            key,
            wire_items_json,
            wire_item_hashes,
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
        wire_items_json: []const []const u8,
        wire_item_hashes: []const [64]u8,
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
        std.debug.assert(wire_items_json.len == wire_item_hashes.len);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        // Compute shared prefix FIRST so unchanged items [0..keep) skip hashmap lookups.
        var keep: usize = 0;
        const max_keep = @min(wire_item_hashes.len, self.last.items.len);
        while (keep < max_keep and std.mem.eql(u8, &wire_item_hashes[keep], &self.last.items[keep])) : (keep += 1) {}

        const put_start: usize = if (self.seen.count() == 0) 0 else keep;
        for (wire_items_json[put_start..], wire_item_hashes[put_start..]) |raw_item, h| {
            try self.putRaw(raw_item, h);
        }

        const frame_hash: [64]u8 = if (raw_tools_json != null and
            trace_frame == .object and
            trace_frame.object.get("tools") != null)
        blk: {
            const text = try json_util.stringifyObjectWithRawField(self.gpa, trace_frame.object, "tools", raw_tools_json.?);
            defer self.gpa.free(text);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
            const fh = std.fmt.bytesToHex(digest, .lower);
            try self.putRawDigest(text, fh, digest);
            break :blk fh;
        } else try self.put(trace_frame);

        return self.emitRequestRecordWithKeep(aa, frame_hash, key, turn, ts_s, wire_item_hashes, keep, cache_points, wire_bytes);
    }

    fn emitRequestRecord(
        self: *TraceEncoder,
        aa: Allocator,
        frame_hash: [64]u8,
        key: []const u8,
        turn: u64,
        ts_s: f64,
        hs: []const [64]u8,
        cache_points: []const usize,
        wire_bytes: []const u8,
    ) !u64 {
        var keep: usize = 0;
        const max_keep = @min(hs.len, self.last.items.len);
        while (keep < max_keep and std.mem.eql(u8, &hs[keep], &self.last.items[keep])) : (keep += 1) {}
        return self.emitRequestRecordWithKeep(aa, frame_hash, key, turn, ts_s, hs, keep, cache_points, wire_bytes);
    }

    fn emitRequestRecordWithKeep(
        self: *TraceEncoder,
        aa: Allocator,
        frame_hash: [64]u8,
        key: []const u8,
        turn: u64,
        ts_s: f64,
        hs: []const [64]u8,
        keep: usize,
        cache_points: []const usize,
        wire_bytes: []const u8,
    ) !u64 {
        const wire_sha = json_util.sha256Hex(wire_bytes);
        self.n +|= 1;

        var add_arr = json_util.Array.init(aa);
        try add_arr.ensureTotalCapacity(hs.len - keep);
        for (hs[keep..]) |h| {
            try add_arr.append(.{ .string = try aa.dupe(u8, &h) });
        }

        var rec: json_util.ObjectMap = .empty;
        try json_util.putInt(aa, &rec, "n", @intCast(@min(self.n, @as(u64, std.math.maxInt(i64)))));
        try json_util.putString(aa, &rec, "kind", "request");
        try json_util.putFloat(aa, &rec, "ts", @round(ts_s * 1000.0) / 1000.0);
        try json_util.putInt(aa, &rec, "turn", @intCast(@min(turn, @as(u64, std.math.maxInt(i64)))));
        try json_util.putString(aa, &rec, "frame", &frame_hash);
        try json_util.putString(aa, &rec, "key", key);
        try json_util.putInt(aa, &rec, "keep", @intCast(keep));
        try json_util.putValue(aa, &rec, "add", .{ .array = add_arr });
        try json_util.putInt(aa, &rec, "items", @intCast(hs.len));
        try json_util.putString(aa, &rec, "sha", &wire_sha);
        try json_util.putInt(aa, &rec, "bytes", @intCast(wire_bytes.len));
        if (cache_points.len > 0) {
            var cp = json_util.Array.init(aa);
            try cp.ensureTotalCapacity(cache_points.len);
            for (cache_points) |p| try cp.append(.{ .integer = @intCast(p) });
            try json_util.putValue(aa, &rec, "cache_points", .{ .array = cp });
        }

        try self.emitRecord(.{ .object = rec });

        self.last.clearRetainingCapacity();
        try self.last.appendSlice(self.gpa, hs);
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
                const h = try self.put(it);
                try out_hashes.append(.{ .string = try aa.dupe(u8, &h) });
            }
            try json_util.putValue(aa, &rec, "output", .{ .array = out_hashes });
        } else {
            const h = try self.put(output);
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

        const before = try aa.alloc([64]u8, old_items.len);
        for (old_items, 0..) |it, idx| before[idx] = try self.put(it);
        const after = try aa.alloc([64]u8, new_items.len);
        for (new_items, 0..) |it, idx| after[idx] = try self.put(it);

        var in_before = std.StringHashMap(void).init(aa);
        for (before) |*h| try in_before.put(h[0..], {});
        var in_after = std.StringHashMap(void).init(aa);
        for (after) |*h| try in_after.put(h[0..], {});

        var removed_arr = json_util.Array.init(aa);
        for (before) |*h| {
            if (!in_after.contains(h[0..])) try removed_arr.append(.{ .string = try aa.dupe(u8, h) });
        }
        var added_arr = json_util.Array.init(aa);
        for (after) |*h| {
            if (!in_before.contains(h[0..])) try added_arr.append(.{ .string = try aa.dupe(u8, h) });
        }
        var after_arr = json_util.Array.init(aa);
        for (after) |*h| try after_arr.append(.{ .string = try aa.dupe(u8, h) });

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

    // recordRequestFast matches recordRequest bit-for-bit
    var enc_fast = TraceEncoder.init(gpa);
    defer enc_fast.deinit();
    const frame1 = try json_util.parseLeaky(aa, "{\"model\":\"claude-opus-5-5\",\"messages\":\"<items>\"}");
    const item0 = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}";
    const h0 = json_util.sha256Hex(item0);
    const fn1 = try enc_fast.recordRequestFast(frame1, "messages", &.{item0}, &.{h0}, 1, 100.0, &.{}, wire1);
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
    const h0 = json_util.sha256Hex(item0);
    const h1 = json_util.sha256Hex(item1);
    const h2 = json_util.sha256Hex(item2);

    const wire1 = try json_util.stringifyObjectWithRawArrayAndField(aa, frame.object, "input", &.{item0}, "tools", tools_raw);
    const wire2 = try json_util.stringifyObjectWithRawArrayAndField(aa, frame.object, "input", &.{ item0, item1 }, "tools", tools_raw);
    const wire3 = try json_util.stringifyObjectWithRawArrayAndField(aa, frame.object, "input", &.{ item0, item1, item2 }, "tools", tools_raw);

    var enc = TraceEncoder.init(gpa);
    defer enc.deinit();
    _ = try enc.recordRequestFastWithRawTools(frame, "input", &.{item0}, &.{h0}, tools_raw, 1, 10.0, &.{}, wire1);
    try std.testing.expectEqual(@as(usize, 2), enc.seen.count()); // item0 + frame
    _ = try enc.recordRequestFastWithRawTools(frame, "input", &.{ item0, item1 }, &.{ h0, h1 }, tools_raw, 2, 11.0, &.{}, wire2);
    try std.testing.expectEqual(@as(usize, 3), enc.seen.count()); // item0 + frame + item1

    var blobs_buf: std.ArrayList(u8) = .empty;
    defer blobs_buf.deinit(gpa);
    for (enc.pending_blobs.items) |l| try blobs_buf.appendSlice(gpa, l);
    var reqs_buf: std.ArrayList(u8) = .empty;
    defer reqs_buf.deinit(gpa);
    for (enc.pending_requests.items) |l| try reqs_buf.appendSlice(gpa, l);

    // Rehydrate a fresh encoder from blobs + requests and verify [32]u8 dedup skips existing blobs
    var enc2 = TraceEncoder.init(gpa);
    defer enc2.deinit();
    try enc2.loadExisting(blobs_buf.items, reqs_buf.items);
    try std.testing.expectEqual(@as(usize, 3), enc2.seen.count());
    _ = try enc2.recordRequestFastWithRawTools(frame, "input", &.{ item0, item1, item2 }, &.{ h0, h1, h2 }, tools_raw, 3, 12.0, &.{}, wire3);
    try std.testing.expectEqual(@as(usize, 1), enc2.pending_blobs.items.len); // only item2 emitted!

    for (enc2.pending_blobs.items) |l| try blobs_buf.appendSlice(gpa, l);
    for (enc2.pending_requests.items) |l| try reqs_buf.appendSlice(gpa, l);

    var reader = try TraceReader.parse(gpa, blobs_buf.items, reqs_buf.items);
    defer reader.deinit();
    try std.testing.expect(try reader.verify(gpa, 1));
    try std.testing.expect(try reader.verify(gpa, 2));
    try std.testing.expect(try reader.verify(gpa, 3));
}
