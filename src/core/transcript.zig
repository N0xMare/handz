const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const output = @import("output.zig");

pub const Value = json_util.Value;

pub const IMAGE_TOKENS_EST: u64 = 1500;
pub const IMAGE_REMOVED = "[harness] an attached image was removed because the API rejected it as invalid image data]";
pub const NO_RESULT = "[harness] this tool call has no result: the agent process stopped before it returned";

pub fn imageMime(data: []const u8) ?[]const u8 {
    if (data.len >= 8 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) return "image/png";
    if (data.len >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF) return "image/jpeg";
    if (data.len >= 6 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) return "image/gif";
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return "image/webp";
    return null;
}

pub fn imagePartFromBytes(allocator: Allocator, data: []const u8) !?Value {
    const mime = imageMime(data) orelse return null;
    const enc_len = std.base64.standard.Encoder.calcSize(data.len);
    const b64 = try allocator.alloc(u8, enc_len);
    defer allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, data);

    const url = try std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ mime, b64 });
    defer allocator.free(url);

    var obj: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &obj, "type", "input_image");
    try json_util.putString(allocator, &obj, "image_url", url);
    try json_util.putString(allocator, &obj, "detail", "auto");
    return .{ .object = obj };
}

pub fn isImagePartType(t: ?[]const u8) bool {
    const s = t orelse return false;
    return std.mem.eql(u8, s, "input_image") or
        std.mem.eql(u8, s, "image") or
        std.mem.eql(u8, s, "image_url");
}

pub fn isTextPartType(t: ?[]const u8) bool {
    const s = t orelse return true;
    return std.mem.eql(u8, s, "text") or
        std.mem.eql(u8, s, "input_text") or
        std.mem.eql(u8, s, "output_text");
}

pub fn imagePayload(part: Value) []const u8 {
    if (part != .object) return "";
    const t = json_util.getString(part, "type") orelse "";
    if (std.mem.eql(u8, t, "image")) {
        if (part.object.get("source")) |src| {
            if (src == .object) {
                if (json_util.getString(src, "data")) |d| if (d.len > 0) return d;
                if (json_util.getString(src, "url")) |u| if (u.len > 0) return u;
            }
        }
        return "";
    }
    if (part.object.get("image_url")) |iu| {
        if (iu == .string) return iu.string;
        if (iu == .object) {
            if (json_util.getString(iu, "url")) |u| return u;
        }
    }
    return "";
}

pub const ImageDims = struct {
    kb: usize,
    w: ?u32 = null,
    h: ?u32 = null,
};

/// Parses image size (KB) and width/height directly from raw PNG, GIF, JPEG, or WebP bytes.
pub fn imageDimsFromBytes(data: []const u8) ImageDims {
    var dims = ImageDims{
        .kb = data.len / 1024,
    };

    if (data.len >= 24 and std.mem.eql(u8, data[0..8], "\x89PNG\r\n\x1a\n")) {
        dims.w = std.mem.readInt(u32, data[16..20], .big);
        dims.h = std.mem.readInt(u32, data[20..24], .big);
    } else if (data.len >= 10 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) {
        dims.w = std.mem.readInt(u16, data[6..8], .little);
        dims.h = std.mem.readInt(u16, data[8..10], .little);
    } else if (data.len >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF) {
        var i: usize = 2;
        while (i + 9 < data.len and data[i] == 0xFF) {
            const marker = data[i + 1];
            const length = std.mem.readInt(u16, data[i + 2 ..][0..2], .big);
            if (marker >= 0xC0 and marker <= 0xCF and marker != 0xC4 and marker != 0xC8 and marker != 0xCC) {
                dims.h = std.mem.readInt(u16, data[i + 5 ..][0..2], .big);
                dims.w = std.mem.readInt(u16, data[i + 7 ..][0..2], .big);
                break;
            }
            if (length < 2) break;
            i += 2 + length;
        }
    } else if (data.len >= 25 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) {
        if (std.mem.eql(u8, data[12..16], "VP8X") and data.len >= 30) {
            const w_m1 = @as(u32, data[24]) | (@as(u32, data[25]) << 8) | (@as(u32, data[26]) << 16);
            const h_m1 = @as(u32, data[27]) | (@as(u32, data[28]) << 8) | (@as(u32, data[29]) << 16);
            dims.w = w_m1 + 1;
            dims.h = h_m1 + 1;
        } else if (std.mem.eql(u8, data[12..16], "VP8 ") and data.len >= 30 and
            data[23] == 0x9D and data[24] == 0x01 and data[25] == 0x2A)
        {
            dims.w = std.mem.readInt(u16, data[26..28], .little) & 0x3FFF;
            dims.h = std.mem.readInt(u16, data[28..30], .little) & 0x3FFF;
        } else if (std.mem.eql(u8, data[12..16], "VP8L") and data[20] == 0x2F) {
            const bits = std.mem.readInt(u32, data[21..25], .little);
            dims.w = (bits & 0x3FFF) + 1;
            dims.h = ((bits >> 14) & 0x3FFF) + 1;
        }
    }
    return dims;
}

/// Parses image size (KB) and width/height from PNG, GIF, JPEG, or WebP headers inside base64 or `data:` URL.
pub fn imageSize(allocator: Allocator, payload: []const u8) !ImageDims {
    const b64 = if (std.mem.startsWith(u8, payload, "data:")) blk: {
        if (std.mem.indexOf(u8, payload, "base64,")) |idx| {
            break :blk payload[idx + 7 ..];
        }
        break :blk payload;
    } else payload;

    const total_kb = (b64.len * 3 / 4) / 1024;
    const max_b64 = @min(b64.len, 87_384);
    const aligned_len = (max_b64 / 4) * 4;
    if (aligned_len == 0) return .{ .kb = total_kb };

    const slice = b64[0..aligned_len];
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(slice) catch return .{ .kb = total_kb };
    const head = try allocator.alloc(u8, dec_len);
    defer allocator.free(head);
    std.base64.standard.Decoder.decode(head, slice) catch return .{ .kb = total_kb };

    var dims = imageDimsFromBytes(head);
    dims.kb = total_kb;
    return dims;
}

pub const TextSize = struct {
    chars: usize,
    images: usize,
};

/// Returns `(json_chars_without_image_data, image_count)` for transcript token estimation.
pub fn textSize(allocator: Allocator, items: []const Value) !TextSize {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var images: usize = 0;
    var arr = json_util.Array.init(aa);
    for (items) |it| {
        try arr.append(try stripImagesForSize(aa, it, &images));
    }
    const serialized = try json_util.stringify(aa, Value{ .array = arr });
    return .{ .chars = serialized.len, .images = images };
}

fn stripImagesForSize(allocator: Allocator, val: Value, images: *usize) Allocator.Error!Value {
    return stripImagesForSizeDepth(allocator, val, images, 0);
}

fn stripImagesForSizeDepth(allocator: Allocator, val: Value, images: *usize, depth: u16) Allocator.Error!Value {
    if (depth >= json_util.MAX_JSON_DEPTH) return .null;
    switch (val) {
        .object => |obj| {
            const t = json_util.getString(val, "type");
            if (isImagePartType(t)) {
                images.* += 1;
                var stub: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &stub, "type", t.?);
                return .{ .object = stub };
            }
            var out: json_util.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |entry| {
                try out.put(allocator, entry.key_ptr.*, try stripImagesForSizeDepth(allocator, entry.value_ptr.*, images, depth + 1));
            }
            return .{ .object = out };
        },
        .array => |arr| {
            var out = json_util.Array.init(allocator);
            for (arr.items) |item| {
                try out.append(try stripImagesForSizeDepth(allocator, item, images, depth + 1));
            }
            return .{ .array = out };
        },
        else => return val,
    }
}

pub const TokenEstimate = struct {
    est: ?u64,
    images_before: usize,
    images_after: usize,
};

pub fn estimateTokens(allocator: Allocator, t0: u64, before: []const Value, after: []const Value) !TokenEstimate {
    const b = try textSize(allocator, before);
    const a = try textSize(allocator, after);
    if (t0 == 0 or b.chars == 0) {
        return .{ .est = null, .images_before = b.images, .images_after = a.images };
    }
    const img_before_tok = b.images * IMAGE_TOKENS_EST;
    const text_tok: f64 = if (t0 > img_before_tok) @floatFromInt(t0 - img_before_tok) else 0.0;
    const scaled = text_tok * @as(f64, @floatFromInt(a.chars)) / @as(f64, @floatFromInt(b.chars)) +
        @as(f64, @floatFromInt(a.images * IMAGE_TOKENS_EST));
    return .{
        .est = @intFromFloat(@round(scaled)),
        .images_before = b.images,
        .images_after = a.images,
    };
}

/// Validates tool call arguments and returns a human-readable rejection message if invalid.
pub fn invalidArguments(allocator: Allocator, name: []const u8, args: Value) !?[]u8 {
    if (args != .object) {
        return try std.fmt.allocPrint(allocator, "{s}: arguments must be a JSON object; nothing was run", .{name});
    }
    if (std.mem.eql(u8, name, "bash")) {
        const cmd = args.object.get("command");
        if (cmd == null or cmd.? != .string) {
            const raw = try json_util.stringify(allocator, args);
            defer allocator.free(raw);
            return try std.fmt.allocPrint(
                allocator,
                "{s}: missing or invalid argument(s) command; nothing was run. Received: {s}",
                .{ name, raw[0..output.utf8FloorBoundary(raw, @min(raw.len, 500))] },
            );
        }
        if (args.object.get("timeout_s")) |tv| {
            if (!isNumericArg(tv)) {
                return try allocator.dupe(u8, "bash: timeout_s must be a number of seconds; nothing was run");
            }
        }
    }
    return null;
}

fn isNumericArg(v: Value) bool {
    return switch (v) {
        .null, .integer, .float => true,
        .string => |s| blk: {
            const t = std.mem.trim(u8, s, " \t\r\n");
            if (t.len == 0) break :blk false;
            for (t) |c| if (!std.ascii.isDigit(c)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

pub const TimeoutResult = union(enum) {
    ok: u32,
    err_msg: []u8,
};

pub fn resolveBashTimeout(allocator: Allocator, args: Value, default_timeout_s: u32) !TimeoutResult {
    if (args != .object) return .{ .ok = default_timeout_s };
    const tv = args.object.get("timeout_s") orelse return .{ .ok = default_timeout_s };
    if (tv == .null) return .{ .ok = default_timeout_s };

    const ParsedTimeout = union(enum) {
        int: i64,
        out_of_range_float: f64,
        invalid,
    };

    const parsed: ParsedTimeout = switch (tv) {
        .integer => |i| .{ .int = i },
        .float => |f| if (!std.math.isFinite(f))
            .invalid
        else if (f < 1.0 or f > 86_400.0)
            .{ .out_of_range_float = f }
        else
            .{ .int = @intFromFloat(f) },
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (std.fmt.parseFloat(f64, trimmed)) |f| {
                if (!std.math.isFinite(f)) break :blk .invalid;
                if (f < 1.0 or f > 86_400.0) break :blk .{ .out_of_range_float = f };
                break :blk .{ .int = @intFromFloat(f) };
            } else |_| break :blk .invalid;
        },
        else => .invalid,
    };

    switch (parsed) {
        .invalid => {
            const raw = try json_util.stringify(allocator, tv);
            defer allocator.free(raw);
            return .{ .err_msg = try std.fmt.allocPrint(
                allocator,
                "bash: timeout_s must be a number of seconds, got {s}; the command was not run",
                .{raw[0..output.utf8FloorBoundary(raw, @min(raw.len, 200))]},
            ) };
        },
        .out_of_range_float => |f| {
            var num_buf: [48]u8 = undefined;
            const num_s = json_util.formatCompactFloat(&num_buf, f);
            return .{ .err_msg = try std.fmt.allocPrint(
                allocator,
                "bash: timeout_s must be between 1 and 86400 seconds, got {s}; the command was not run",
                .{num_s},
            ) };
        },
        .int => |val| {
            if (val < 1 or val > 86_400) {
                return .{ .err_msg = try std.fmt.allocPrint(
                    allocator,
                    "bash: timeout_s must be between 1 and 86400 seconds, got {d}; the command was not run",
                    .{val},
                ) };
            }
            return .{ .ok = @intCast(val) };
        },
    }
}

pub const EditOutcome = union(enum) {
    unchanged,
    parse_error: []u8,
    adopted: struct {
        items_before: usize,
        items_after: usize,
        tail_len: usize,
        bytes_before: usize,
        bytes_after: usize,
        old_items: []Value,
        new_items: []Value,
        note: []u8,
    },
};

pub const WireCacheTag = enum(u8) {
    none = 0,
    responses = 1,
    anthropic_plain = 2,
    chat_no_reasoning = 3,
    chat_reasoning = 4,
    chat_reasoning_fill_empty = 5,
    chat_reasoning_key_reasoning = 6,
    anthropic_system = 7,
};

pub const WireEntry = struct {
    /// Pre-serialized minified wire JSON bytes for a single transcript item.
    /// Empty slice `""` is the sentinel for an item omitted/skipped on the wire.
    /// Owned by `WireCache.gpa` whenever `bytes.len > 0`.
    bytes: []u8 = &.{},
    /// Lowercase hex SHA-256 of `bytes` (valid whenever `bytes.len > 0`).
    sha256: [64]u8 = @splat(0),
    /// Provider-specific variant tag (e.g. Anthropic mid-conversation `system` wire role:
    /// `0` = kept as `"system"` / default, `1` = rewritten to `"user"`).
    variant: u8 = 0,
};

/// Append-only per-item wire JSON + SHA-256 cache owned by `Transcript`.
/// Automatically invalidated when the provider/mode `tag` changes or items are mutated.
pub const WireCache = struct {
    gpa: Allocator,
    tag: WireCacheTag = .none,
    entries: std.ArrayListUnmanaged(?WireEntry) = .empty,

    pub fn init(gpa: Allocator) WireCache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *WireCache) void {
        self.clear();
        self.entries.deinit(self.gpa);
    }

    pub fn clear(self: *WireCache) void {
        for (self.entries.items) |slot| {
            if (slot) |e| {
                if (e.bytes.len > 0) self.gpa.free(e.bytes);
            }
        }
        self.entries.clearRetainingCapacity();
        self.tag = .none;
    }

    pub fn invalidateFrom(self: *WireCache, start_idx: usize) void {
        if (start_idx >= self.entries.items.len) return;
        for (self.entries.items[start_idx..]) |slot| {
            if (slot) |e| {
                if (e.bytes.len > 0) self.gpa.free(e.bytes);
            }
        }
        self.entries.shrinkRetainingCapacity(start_idx);
    }

    pub fn invalidateItem(self: *WireCache, idx: usize) void {
        if (idx >= self.entries.items.len) return;
        if (self.entries.items[idx]) |e| {
            if (e.bytes.len > 0) self.gpa.free(e.bytes);
            self.entries.items[idx] = null;
        }
    }

    /// Synchronizes cache tag and slot count with `item_count`, invalidating all slots if `tag` changed.
    pub fn prepare(self: *WireCache, tag: WireCacheTag, item_count: usize) Allocator.Error!void {
        if (self.tag != tag) {
            self.clear();
            self.tag = tag;
        }
        if (self.entries.items.len > item_count) {
            self.invalidateFrom(item_count);
        } else if (self.entries.items.len < item_count) {
            const old_len = self.entries.items.len;
            try self.entries.resize(self.gpa, item_count);
            @memset(self.entries.items[old_len..], null);
        }
    }

    /// Takes ownership of `owned_bytes` (allocated with `self.gpa`), caches its SHA-256, and returns the entry.
    pub fn put(self: *WireCache, idx: usize, owned_bytes: []u8) WireEntry {
        return self.putVariant(idx, owned_bytes, 0);
    }

    /// Takes ownership of `owned_bytes` with a provider-specific `variant` tag, caches its SHA-256, and returns the entry.
    pub fn putVariant(self: *WireCache, idx: usize, owned_bytes: []u8, variant: u8) WireEntry {
        std.debug.assert(idx < self.entries.items.len);
        if (self.entries.items[idx]) |old| {
            if (old.bytes.len > 0) self.gpa.free(old.bytes);
        }
        const entry = WireEntry{
            .bytes = owned_bytes,
            .sha256 = if (owned_bytes.len > 0) json_util.sha256Hex(owned_bytes) else @splat(0),
            .variant = variant,
        };
        self.entries.items[idx] = entry;
        return entry;
    }

    /// Records item `idx` as omitted on the wire using the empty-slice sentinel.
    pub fn putSkipped(self: *WireCache, idx: usize) WireEntry {
        return self.put(idx, &.{});
    }
};

/// Counts estimated character weight of a single JSON transcript value (matches `compaction.estimateValue`).
pub fn countItemChars(v: Value) u64 {
    return countItemCharsDepth(v, 0);
}

fn countItemCharsDepth(v: Value, depth: u16) u64 {
    if (depth >= json_util.MAX_JSON_DEPTH) return 0;
    return switch (v) {
        .string => |s| s.len,
        .array => |arr| blk: {
            var sum: u64 = 0;
            for (arr.items) |x| sum += countItemCharsDepth(x, depth + 1);
            break :blk sum;
        },
        .object => |obj| blk: {
            const t = json_util.getString(v, "type") orelse "";
            if (isImagePartType(t)) {
                break :blk 4800;
            }
            var sum: u64 = 0;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                if (std.mem.eql(u8, k, "id") or
                    std.mem.eql(u8, k, "signature") or
                    std.mem.eql(u8, k, "encrypted_content") or
                    std.mem.eql(u8, k, "thought_signature"))
                {
                    continue;
                }
                sum += countItemCharsDepth(entry.value_ptr.*, depth + 1);
            }
            break :blk sum;
        },
        else => 0,
    };
}

/// O(1) prefix stability stamp captured from `Transcript.stampPrefix()`.
pub const PrefixStamp = struct {
    prefix_generation: u64,
    count: usize,
};

/// In-memory editable transcript DOM with SHA-256 edit detection, mid-turn tail merge, last_good rollback,
/// O(1) mutation/prefix generation tracking, and append-only per-item pre-serialized byte & token caches.
pub const Transcript = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Value) = .empty,
    raw_items: std.ArrayListUnmanaged(?[]u8) = .empty,
    item_chars: std.ArrayListUnmanaged(?u64) = .empty,
    wire_cache: WireCache,
    generation: u64 = 0,
    prefix_generation: u64 = 0,
    append_only_count: usize = 0,
    saved_sha: [64]u8 = @splat(0),
    has_saved_sha: bool = false,
    saved_len: usize = 0,
    saved_bytes: usize = 0,
    edited_pending: bool = false,
    compacted_pending: bool = false,
    last_good_json: ?[]u8 = null,

    pub fn hasPendingEdit(self: *const Transcript) bool {
        return self.edited_pending or self.compacted_pending;
    }

    pub fn init(gpa: Allocator) Transcript {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .wire_cache = WireCache.init(gpa),
        };
    }

    pub fn deinit(self: *Transcript) void {
        self.clearRawCache();
        self.raw_items.deinit(self.gpa);
        self.item_chars.deinit(self.gpa);
        self.wire_cache.deinit();
        if (self.last_good_json) |lg| self.gpa.free(lg);
        self.arena.deinit();
    }

    pub fn allocator(self: *Transcript) Allocator {
        return self.arena.allocator();
    }

    fn clearRawCache(self: *Transcript) void {
        for (self.raw_items.items) |slot| {
            if (slot) |buf| self.gpa.free(buf);
        }
        self.raw_items.clearRetainingCapacity();
        self.item_chars.clearRetainingCapacity();
    }

    fn syncRawCache(self: *Transcript) Allocator.Error!void {
        const n = self.items.items.len;
        if (self.raw_items.items.len > n) {
            for (self.raw_items.items[n..]) |slot| {
                if (slot) |buf| self.gpa.free(buf);
            }
            self.raw_items.shrinkRetainingCapacity(n);
        } else if (self.raw_items.items.len < n) {
            const old_len = self.raw_items.items.len;
            try self.raw_items.resize(self.gpa, n);
            @memset(self.raw_items.items[old_len..], null);
        }
    }

    fn syncItemChars(self: *Transcript) Allocator.Error!void {
        const n = self.items.items.len;
        if (self.item_chars.items.len > n) {
            self.item_chars.shrinkRetainingCapacity(n);
        } else if (self.item_chars.items.len < n) {
            const old_len = self.item_chars.items.len;
            try self.item_chars.resize(self.gpa, n);
            @memset(self.item_chars.items[old_len..], null);
        }
    }

    /// Invalidates all cached raw, token, and wire item bytes (must be called after bulk/in-place mutations).
    pub fn invalidateCache(self: *Transcript) void {
        self.clearRawCache();
        self.wire_cache.clear();
        self.append_only_count = 0;
        self.generation +%= 1;
        self.prefix_generation +%= 1;
    }

    /// Invalidates cached raw, token, and wire item bytes from `start_idx` onward.
    pub fn invalidateFrom(self: *Transcript, start_idx: usize) void {
        if (start_idx < self.raw_items.items.len) {
            for (self.raw_items.items[start_idx..]) |slot| {
                if (slot) |buf| self.gpa.free(buf);
            }
            self.raw_items.shrinkRetainingCapacity(start_idx);
        }
        if (start_idx < self.item_chars.items.len) {
            self.item_chars.shrinkRetainingCapacity(start_idx);
        }
        self.wire_cache.invalidateFrom(start_idx);
        self.append_only_count = @min(self.append_only_count, @min(start_idx, self.items.items.len));
        self.generation +%= 1;
    }

    /// Invalidates cached raw, token, and wire bytes for a single item index.
    pub fn invalidateItem(self: *Transcript, idx: usize) void {
        if (idx < self.raw_items.items.len) {
            if (self.raw_items.items[idx]) |buf| {
                self.gpa.free(buf);
                self.raw_items.items[idx] = null;
            }
        }
        if (idx < self.item_chars.items.len) {
            self.item_chars.items[idx] = null;
        }
        self.wire_cache.invalidateItem(idx);
        self.append_only_count = @min(self.append_only_count, @min(idx, self.items.items.len));
        self.generation +%= 1;
    }

    /// Captures an O(1) stamp of the current `[0..items.len]` prefix for fast stability checks.
    pub fn stampPrefix(self: *Transcript) PrefixStamp {
        const n = self.items.items.len;
        if (self.append_only_count < n) {
            self.prefix_generation +%= 1;
            self.append_only_count = n;
        }
        return .{
            .prefix_generation = self.prefix_generation,
            .count = n,
        };
    }

    /// O(1) check whether `[0..stamp.count]` is guaranteed unmodified since `stamp` was captured.
    pub fn isPrefixUnchanged(self: *const Transcript, stamp: PrefixStamp) bool {
        return self.prefix_generation == stamp.prefix_generation and
            stamp.count <= self.append_only_count and
            stamp.count <= self.items.items.len;
    }

    /// Estimates tokens (`ceil(chars / 4)`) for `items[start_idx..]` using the per-item char cache,
    /// walking only newly appended or invalidated items (`O(delta)` on steady-state turns).
    pub fn estimateItemsCached(self: *Transcript, start_idx: usize) Allocator.Error!u64 {
        const n = self.items.items.len;
        if (start_idx >= n) return 0;
        try self.syncItemChars();
        var total: u64 = 0;
        for (start_idx..n) |i| {
            const chars = self.item_chars.items[i] orelse blk: {
                const c = countItemChars(self.items.items[i]);
                self.item_chars.items[i] = c;
                break :blk c;
            };
            total += chars;
        }
        return (total + 3) / 4;
    }

    fn assertHeaderInvariants(self: *const Transcript) void {
        if (comptime std.debug.runtime_safety) {
            std.debug.assert(self.items.items.len <= self.items.capacity);
            std.debug.assert(self.raw_items.items.len <= self.items.items.len);
            std.debug.assert(self.item_chars.items.len <= self.items.items.len);
            std.debug.assert(self.wire_cache.entries.items.len <= self.items.items.len);
            std.debug.assert(self.append_only_count <= self.items.items.len);
            if (!self.has_saved_sha) {
                std.debug.assert(self.saved_len == 0 and self.saved_bytes == 0);
            } else {
                for (self.saved_sha) |c| {
                    std.debug.assert((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
                }
            }
            if (self.last_good_json) |lg| {
                std.debug.assert(lg.len > 0);
            }
        }
    }

    pub fn assertValidItems(self: *const Transcript) void {
        if (comptime std.debug.runtime_safety) {
            self.assertHeaderInvariants();
            for (self.items.items) |it| {
                std.debug.assert(!json_util.exceedsMaxDepth(it, json_util.MAX_JSON_DEPTH));
            }
        }
    }

    /// Appends an item already allocated on `self.allocator()`, preserving all prior cache entries.
    pub fn appendOwned(self: *Transcript, item: Value) !void {
        const old_len = self.items.items.len;
        const aa = self.arena.allocator();
        try self.items.append(aa, item);
        if (self.append_only_count == old_len) {
            self.append_only_count = self.items.items.len;
        }
        self.generation +%= 1;
        if (comptime std.debug.runtime_safety) {
            self.assertHeaderInvariants();
            std.debug.assert(!json_util.exceedsMaxDepth(item, json_util.MAX_JSON_DEPTH));
        }
    }

    pub fn appendClone(self: *Transcript, item: Value) !void {
        const old_len = self.items.items.len;
        const aa = self.arena.allocator();
        const c = try json_util.clone(aa, item);
        try self.items.append(aa, c);
        if (self.append_only_count == old_len) {
            self.append_only_count = self.items.items.len;
        }
        self.generation +%= 1;
        if (comptime std.debug.runtime_safety) {
            self.assertHeaderInvariants();
            std.debug.assert(!json_util.exceedsMaxDepth(c, json_util.MAX_JSON_DEPTH));
        }
    }

    /// Shrinks the transcript to `new_len` items and invalidates truncated cache entries.
    pub fn truncate(self: *Transcript, new_len: usize) void {
        if (new_len == 0) {
            self.clear();
            return;
        }
        const clamped = @min(new_len, self.items.items.len);
        self.items.shrinkRetainingCapacity(clamped);
        self.invalidateFrom(clamped);
        self.prefix_generation +%= 1;
        self.assertValidItems();
    }

    /// Removes all transcript items, clears all cached bytes, and releases arena memory.
    pub fn clear(self: *Transcript) void {
        self.items = .empty;
        _ = self.arena.reset(.free_all);
        self.invalidateCache();
        self.assertValidItems();
    }

    /// Re-clones all surviving `items` into a fresh `ArenaAllocator` and frees the old arena,
    /// releasing RSS pinned by evicted tool outputs, stripped images/reasoning, or truncated items.
    /// Preserves `raw_items`, `item_chars`, `wire_cache`, generation stamps, and `last_good_json`.
    pub fn compactArena(self: *Transcript) Allocator.Error!void {
        if (self.items.items.len == 0) {
            self.items = .empty;
            _ = self.arena.reset(.free_all);
            self.assertValidItems();
            return;
        }
        var next_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();
        var next_arr: std.ArrayList(Value) = .empty;
        try next_arr.ensureTotalCapacity(aa, self.items.items.len);
        for (self.items.items) |it| {
            try next_arr.append(aa, try json_util.clone(aa, it));
        }
        self.arena.deinit();
        self.arena = next_arena;
        self.items = next_arr;
        self.assertValidItems();
    }

    pub fn replaceItemsClone(self: *Transcript, new_items: []const Value) !void {
        var next_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();
        var next_arr: std.ArrayList(Value) = .empty;
        try next_arr.ensureTotalCapacity(aa, new_items.len);
        for (new_items) |it| {
            try next_arr.append(aa, try json_util.clone(aa, it));
        }
        self.invalidateCache();
        self.arena.deinit();
        self.arena = next_arena;
        self.items = next_arr;
        self.append_only_count = self.items.items.len;
        std.debug.assert(self.items.items.len == new_items.len);
        self.assertValidItems();
    }

    /// Replaces transcript items with compacted history, advancing generation/prefix counters
    /// and marking compaction pending until the next accepted model call.
    pub fn markCompacted(self: *Transcript, new_items: []const Value) !void {
        try self.replaceItemsClone(new_items);
        self.compacted_pending = true;
        self.assertValidItems();
    }

    /// Serializes `{"items": [...]}\n` matching `json_util.stringifyPretty` byte-for-byte via
    /// linear memcpy of per-item cached slices (serializing only cache-miss items).
    pub fn serialize(self: *Transcript, alloc: Allocator) ![]u8 {
        self.assertValidItems();
        const n = self.items.items.len;
        if (n == 0) {
            return alloc.dupe(u8, "{\n \"items\": []\n}\n");
        }

        try self.syncRawCache();

        const prefix = "{\n \"items\": [\n  ";
        const sep = ",\n  ";
        const suffix = "\n ]\n}\n";

        var total: usize = prefix.len + suffix.len + (n - 1) * sep.len;
        for (self.items.items, 0..) |it, i| {
            if (self.raw_items.items[i] == null) {
                self.raw_items.items[i] = try json_util.stringifyPrettyAt(self.gpa, it, 2, 2);
            }
            total += self.raw_items.items[i].?.len;
        }

        const out = try alloc.alloc(u8, total);
        var pos: usize = 0;
        @memcpy(out[pos .. pos + prefix.len], prefix);
        pos += prefix.len;
        for (0..n) |i| {
            if (i > 0) {
                @memcpy(out[pos .. pos + sep.len], sep);
                pos += sep.len;
            }
            const slice = self.raw_items.items[i].?;
            @memcpy(out[pos .. pos + slice.len], slice);
            pos += slice.len;
        }
        @memcpy(out[pos .. pos + suffix.len], suffix);
        pos += suffix.len;
        std.debug.assert(pos == total);
        return out;
    }

    /// Marks the current transcript as persisted; updates SHA, `saved_len`, and `last_good_json` if clean.
    pub fn markSaved(self: *Transcript, raw_bytes: []const u8, good: bool) !void {
        self.saved_sha = json_util.sha256Hex(raw_bytes);
        self.has_saved_sha = true;
        self.saved_len = self.items.items.len;
        self.saved_bytes = raw_bytes.len;
        if (good and !self.hasPendingEdit() and raw_bytes.len > 0) {
            if (self.last_good_json) |old| self.gpa.free(old);
            self.last_good_json = try self.gpa.dupe(u8, raw_bytes);
        }
        self.assertValidItems();
    }

    /// Loads `transcript.json` bytes if modified externally (mid-turn by bash or between turns by user).
    pub fn adoptDiskBytes(self: *Transcript, scratch: Allocator, raw: []const u8) !EditOutcome {
        const disk_sha = json_util.sha256Hex(raw);
        if (self.has_saved_sha and std.mem.eql(u8, &disk_sha, &self.saved_sha)) {
            return .unchanged;
        }

        const parsed_res = json_util.parse(scratch, raw) catch |err| {
            self.saved_sha = disk_sha;
            self.has_saved_sha = true;
            return .{ .parse_error = try std.fmt.allocPrint(
                scratch,
                "[harness] transcript.json was edited but could not be loaded ({s}); the previous transcript is used.",
                .{@errorName(err)},
            ) };
        };
        var parsed = parsed_res;
        defer parsed.deinit();

        const items_val: Value = switch (parsed.value) {
            .object => |o| o.get("items") orelse {
                self.saved_sha = disk_sha;
                self.has_saved_sha = true;
                return .{ .parse_error = try scratch.dupe(
                    u8,
                    "[harness] transcript.json was edited but could not be loaded (expected {\"items\": [ {...}, ... ]}); the previous transcript is used.",
                ) };
            },
            .array => parsed.value,
            else => {
                self.saved_sha = disk_sha;
                self.has_saved_sha = true;
                return .{ .parse_error = try scratch.dupe(
                    u8,
                    "[harness] transcript.json was edited but could not be loaded (expected {\"items\": [ {...}, ... ]}); the previous transcript is used.",
                ) };
            },
        };

        if (items_val != .array) {
            self.saved_sha = disk_sha;
            self.has_saved_sha = true;
            return .{ .parse_error = try scratch.dupe(
                u8,
                "[harness] transcript.json was edited but could not be loaded (expected {\"items\": [ {...}, ... ]}); the previous transcript is used.",
            ) };
        }
        for (items_val.array.items) |entry| {
            if (entry != .object) {
                self.saved_sha = disk_sha;
                self.has_saved_sha = true;
                return .{ .parse_error = try scratch.dupe(
                    u8,
                    "[harness] transcript.json was edited but could not be loaded (expected {\"items\": [ {...}, ... ]}); the previous transcript is used.",
                ) };
            }
        }

        const before_len = @min(self.saved_len, self.items.items.len);
        const bytes_before = self.saved_bytes;
        const tail = self.items.items[before_len..];

        // Snapshot old and edited items into scratch for trace/token estimation.
        const old_snap = try scratch.alloc(Value, before_len);
        for (self.items.items[0..before_len], 0..) |it, idx| {
            old_snap[idx] = try json_util.clone(scratch, it);
        }
        const new_snap = try scratch.alloc(Value, items_val.array.items.len);
        for (items_val.array.items, 0..) |it, idx| {
            new_snap[idx] = try json_util.clone(scratch, it);
        }

        // Rebuild internal arena with `edited + tail`.
        var next_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer next_arena.deinit();
        const aa = next_arena.allocator();
        var next_arr: std.ArrayList(Value) = .empty;
        try next_arr.ensureTotalCapacity(aa, items_val.array.items.len + tail.len);
        for (items_val.array.items) |it| {
            try next_arr.append(aa, try json_util.clone(aa, it));
        }
        for (tail) |it| {
            try next_arr.append(aa, try json_util.clone(aa, it));
        }
        self.invalidateCache();
        self.arena.deinit();
        self.arena = next_arena;
        self.items = next_arr;
        self.append_only_count = self.items.items.len;
        self.saved_sha = disk_sha;
        self.has_saved_sha = true;
        self.saved_len = items_val.array.items.len;
        self.saved_bytes = raw.len;
        self.edited_pending = true;
        std.debug.assert(self.has_saved_sha and self.edited_pending);
        std.debug.assert(self.items.items.len == items_val.array.items.len + tail.len);
        self.assertValidItems();

        const note = if (tail.len > 0)
            try std.fmt.allocPrint(
                scratch,
                "[harness] loaded your edited transcript.json ({d} -> {d} items; the {d} items of the current turn were appended after them).",
                .{ before_len, items_val.array.items.len, tail.len },
            )
        else
            try std.fmt.allocPrint(
                scratch,
                "[harness] loaded your edited transcript.json ({d} -> {d} items).",
                .{ before_len, items_val.array.items.len },
            );

        return .{ .adopted = .{
            .items_before = before_len,
            .items_after = items_val.array.items.len,
            .tail_len = tail.len,
            .bytes_before = bytes_before,
            .bytes_after = raw.len,
            .old_items = old_snap,
            .new_items = new_snap,
            .note = note,
        } };
    }

    pub fn revertToLastGood(self: *Transcript) !bool {
        const lg = self.last_good_json orelse return false;
        var parsed = try json_util.parse(self.gpa, lg);
        defer parsed.deinit();
        const items_val = if (parsed.value == .object) (parsed.value.object.get("items") orelse return false) else return false;
        if (items_val != .array) return false;
        try self.replaceItemsClone(items_val.array.items);
        self.edited_pending = false;
        self.compacted_pending = false;
        std.debug.assert(!self.hasPendingEdit());
        self.assertValidItems();
        return true;
    }
};

test "transcript image sniff, PNG dimensions, tail merge, and rollback" {
    const gpa = std.testing.allocator;

    // Minimal valid 24-byte PNG header (width=320, height=240)
    var png: [24]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[16..20], 320, .big);
    std.mem.writeInt(u32, png[20..24], 240, .big);

    try std.testing.expectEqualStrings("image/png", imageMime(&png).?);
    try std.testing.expect(imageMime("<html>not png</html>") == null);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const img_part = (try imagePartFromBytes(arena.allocator(), &png)).?;
    const dims = try imageSize(gpa, imagePayload(img_part));
    try std.testing.expectEqual(@as(?u32, 320), dims.w);
    try std.testing.expectEqual(@as(?u32, 240), dims.h);

    // Mid-turn edit tail merge + rollback
    var tr = Transcript.init(gpa);
    defer tr.deinit();

    var p1 = try json_util.parse(gpa, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hello\"}]}");
    defer p1.deinit();
    try tr.appendClone(p1.value);
    const saved = try tr.serialize(gpa);
    defer gpa.free(saved);
    try tr.markSaved(saved, true);

    // Append current turn tail item
    var p2 = try json_util.parse(gpa, "{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}");
    defer p2.deinit();
    try tr.appendClone(p2.value);

    // Simulate model editing transcript.json on disk to add an image
    var edit_arena = std.heap.ArenaAllocator.init(gpa);
    defer edit_arena.deinit();
    const img_json = try json_util.stringify(edit_arena.allocator(), img_part);
    const edited_disk = try std.fmt.allocPrint(
        edit_arena.allocator(),
        "{{\"items\":[{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"hello\"}},{s}]}}]}}\n",
        .{img_json},
    );

    const outcome = try tr.adoptDiskBytes(edit_arena.allocator(), edited_disk);
    try std.testing.expect(outcome == .adopted);
    try std.testing.expectEqual(@as(usize, 1), outcome.adopted.tail_len);
    try std.testing.expectEqual(@as(usize, 2), tr.items.items.len);
    try std.testing.expect(tr.edited_pending);

    // Rollback restores original 1-item transcript
    try std.testing.expect(try tr.revertToLastGood());
    try std.testing.expectEqual(@as(usize, 1), tr.items.items.len);
    try std.testing.expect(!tr.edited_pending);

    // Deep nested JSON tree (> MAX_JSON_DEPTH) is bounded safely in textSize
    var deep: Value = .{ .string = "leaf" };
    for (0..120) |_| {
        var wrap = json_util.Array.init(arena.allocator());
        try wrap.append(deep);
        deep = .{ .array = wrap };
    }
    const ts = try textSize(gpa, &.{deep});
    try std.testing.expect(ts.chars > 0);
}

test "transcript serialize byte cache matches uncached stringifyPretty and invalidates on all mutations" {
    const gpa = std.testing.allocator;
    var tr = Transcript.init(gpa);
    defer tr.deinit();

    // Helper matching the original uncached DOM serialization byte-for-byte
    const uncachedSerialize = struct {
        fn run(alloc: Allocator, items: []const Value) ![]u8 {
            var managed = json_util.Array.init(alloc);
            defer managed.deinit();
            try managed.appendSlice(items);
            var wrapper: json_util.ObjectMap = .empty;
            defer wrapper.deinit(alloc);
            try wrapper.put(alloc, "items", .{ .array = managed });
            const body = try json_util.stringifyPretty(alloc, Value{ .object = wrapper });
            defer alloc.free(body);
            const with_nl = try alloc.alloc(u8, body.len + 1);
            @memcpy(with_nl[0..body.len], body);
            with_nl[body.len] = '\n';
            return with_nl;
        }
    }.run;

    // 1. Empty transcript
    {
        const cached = try tr.serialize(gpa);
        defer gpa.free(cached);
        const expected = try uncachedSerialize(gpa, tr.items.items);
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, cached);
    }

    // 2. Append items incrementally -> prefix cache entries reused, exact byte parity
    var p1 = try json_util.parse(gpa, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"line1\\n\\\"quoted\\\"\"}]}");
    defer p1.deinit();
    try tr.appendClone(p1.value);
    const s1 = try tr.serialize(gpa);
    defer gpa.free(s1);
    const e1 = try uncachedSerialize(gpa, tr.items.items);
    defer gpa.free(e1);
    try std.testing.expectEqualStrings(e1, s1);
    try tr.markSaved(s1, true);
    const cached_ptr_0 = tr.raw_items.items[0].?.ptr;

    var p2 = try json_util.parse(gpa, "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"opaque==\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"think\"}]}");
    defer p2.deinit();
    try tr.appendClone(p2.value);
    const s2 = try tr.serialize(gpa);
    defer gpa.free(s2);
    const e2 = try uncachedSerialize(gpa, tr.items.items);
    defer gpa.free(e2);
    try std.testing.expectEqualStrings(e2, s2);
    // Item 0 stayed cached (exact same pointer, never re-serialized!)
    try std.testing.expectEqual(cached_ptr_0, tr.raw_items.items[0].?.ptr);
    try std.testing.expectEqual(@as(usize, 2), tr.raw_items.items.len);

    // 3. WireCache tag switch invalidates automatically
    try tr.wire_cache.prepare(.responses, 2);
    _ = tr.wire_cache.put(0, try gpa.dupe(u8, "{\"a\":1}"));
    _ = tr.wire_cache.putSkipped(1);
    try std.testing.expectEqual(WireCacheTag.responses, tr.wire_cache.tag);
    try std.testing.expectEqualStrings("{\"a\":1}", tr.wire_cache.entries.items[0].?.bytes);
    try std.testing.expectEqual(@as(usize, 0), tr.wire_cache.entries.items[1].?.bytes.len);

    try tr.wire_cache.prepare(.anthropic_plain, 2);
    try std.testing.expectEqual(WireCacheTag.anthropic_plain, tr.wire_cache.tag);
    try std.testing.expect(tr.wire_cache.entries.items[0] == null);
    try std.testing.expect(tr.wire_cache.entries.items[1] == null);

    // 4. adoptDiskBytes invalidates both raw_items and wire_cache
    _ = tr.wire_cache.put(0, try gpa.dupe(u8, "{\"x\":2}"));
    var edit_arena = std.heap.ArenaAllocator.init(gpa);
    defer edit_arena.deinit();
    const out = try tr.adoptDiskBytes(edit_arena.allocator(), "{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"edited\"}]}]}\n");
    try std.testing.expect(out == .adopted);
    try std.testing.expectEqual(@as(usize, 0), tr.raw_items.items.len);
    try std.testing.expectEqual(@as(usize, 0), tr.wire_cache.entries.items.len);

    const s_edited = try tr.serialize(gpa);
    defer gpa.free(s_edited);
    const e_edited = try uncachedSerialize(gpa, tr.items.items);
    defer gpa.free(e_edited);
    try std.testing.expectEqualStrings(e_edited, s_edited);
    try std.testing.expect(std.mem.indexOf(u8, s_edited, "\"edited\"") != null);

    // 5. truncate invalidates tail only; clear resets all
    tr.truncate(1);
    try std.testing.expectEqual(@as(usize, 1), tr.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), tr.raw_items.items.len);
    const s_trunc = try tr.serialize(gpa);
    defer gpa.free(s_trunc);
    const e_trunc = try uncachedSerialize(gpa, tr.items.items);
    defer gpa.free(e_trunc);
    try std.testing.expectEqualStrings(e_trunc, s_trunc);

    // 6. revertToLastGood invalidates cache and restores original bytes
    try std.testing.expect(try tr.revertToLastGood());
    try std.testing.expectEqual(@as(usize, 0), tr.raw_items.items.len);
    const s_rev = try tr.serialize(gpa);
    defer gpa.free(s_rev);
    try std.testing.expectEqualStrings(s1, s_rev);

    tr.clear();
    try std.testing.expectEqual(@as(usize, 0), tr.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), tr.raw_items.items.len);
}

test "transcript imageDimsFromBytes, generation/prefix stamps, item masking, and cached token estimates" {
    const gpa = std.testing.allocator;

    // Raw PNG, GIF, and WebP VP8X dimension detection without base64 decode
    var png: [24]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[16..20], 640, .big);
    std.mem.writeInt(u32, png[20..24], 480, .big);
    const png_dims = imageDimsFromBytes(&png);
    try std.testing.expectEqual(@as(?u32, 640), png_dims.w);
    try std.testing.expectEqual(@as(?u32, 480), png_dims.h);

    var gif: [10]u8 = @splat(0);
    @memcpy(gif[0..6], "GIF89a");
    std.mem.writeInt(u16, gif[6..8], 128, .little);
    std.mem.writeInt(u16, gif[8..10], 96, .little);
    const gif_dims = imageDimsFromBytes(&gif);
    try std.testing.expectEqual(@as(?u32, 128), gif_dims.w);
    try std.testing.expectEqual(@as(?u32, 96), gif_dims.h);

    var webp: [30]u8 = @splat(0);
    @memcpy(webp[0..4], "RIFF");
    @memcpy(webp[8..12], "WEBP");
    @memcpy(webp[12..16], "VP8X");
    // 800x600 encoded as (w-1), (h-1) little-endian 24-bit
    webp[24] = @intCast(799 & 0xFF);
    webp[25] = @intCast((799 >> 8) & 0xFF);
    webp[26] = @intCast((799 >> 16) & 0xFF);
    webp[27] = @intCast(599 & 0xFF);
    webp[28] = @intCast((599 >> 8) & 0xFF);
    webp[29] = @intCast((599 >> 16) & 0xFF);
    const webp_dims = imageDimsFromBytes(&webp);
    try std.testing.expectEqual(@as(?u32, 800), webp_dims.w);
    try std.testing.expectEqual(@as(?u32, 600), webp_dims.h);

    // Generation tracking, O(1) prefix stability, masking, and cached token estimates
    var tr = Transcript.init(gpa);
    defer tr.deinit();
    try std.testing.expectEqual(@as(u64, 0), tr.generation);

    var p_resp = try json_util.parse(gpa, "{\"type\":\"function_call_output\",\"call_id\":\"c1\",\"output\":\"0123456789abcdef0123456789abcdef\"}");
    defer p_resp.deinit();
    var p_chat = try json_util.parse(gpa, "{\"role\":\"tool\",\"tool_call_id\":\"c2\",\"content\":\"chat tool output body\"}");
    defer p_chat.deinit();
    var p_anth = try json_util.parse(gpa, "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"c3\",\"content\":\"anthropic tool output\"}]}");
    defer p_anth.deinit();

    try tr.appendClone(p_resp.value);
    try tr.appendClone(p_chat.value);
    try std.testing.expectEqual(@as(u64, 2), tr.generation);

    const stamp = tr.stampPrefix();
    try std.testing.expect(tr.isPrefixUnchanged(stamp));

    // Appending preserves prefix stamp and advances generation
    try tr.appendClone(p_anth.value);
    try std.testing.expectEqual(@as(u64, 3), tr.generation);
    try std.testing.expect(tr.isPrefixUnchanged(stamp));

    // Tail-only invalidation (index 2 >= stamp.count 2) preserves earlier prefix stamp
    tr.invalidateFrom(2);
    try std.testing.expect(tr.isPrefixUnchanged(stamp));

    // Estimate cached tokens matches direct countItemChars sum
    const est_all = try tr.estimateItemsCached(0);
    var direct_chars: u64 = 0;
    for (tr.items.items) |it| direct_chars += countItemChars(it);
    try std.testing.expectEqual((direct_chars + 3) / 4, est_all);

    // Invalidating item 0 breaks the old prefix stamp (index 0 < stamp.count 2) and refreshes cached token estimate
    tr.items.items[0].object.getPtr("output").?.* = .{ .string = "[omitted]" };
    tr.invalidateItem(0);
    try std.testing.expect(!tr.isPrefixUnchanged(stamp));
    const est_masked = try tr.estimateItemsCached(0);
    try std.testing.expect(est_masked < est_all);

    // Truncate + re-append cannot fool a stamp via ABA length match
    const stamp2 = tr.stampPrefix();
    try std.testing.expect(tr.isPrefixUnchanged(stamp2));
    tr.truncate(1);
    try tr.appendClone(p_chat.value);
    try tr.appendClone(p_anth.value);
    try std.testing.expectEqual(@as(usize, 3), tr.items.items.len);
    try std.testing.expect(!tr.isPrefixUnchanged(stamp2));

    // markCompacted advances generation and sets compacted_pending (distinct from user edited_pending)
    const gen_before = tr.generation;
    try tr.markCompacted(tr.items.items[0..1]);
    try std.testing.expect(tr.generation != gen_before);
    try std.testing.expect(tr.compacted_pending);
    try std.testing.expect(!tr.edited_pending);
    try std.testing.expect(tr.hasPendingEdit());
}

test "resolveBashTimeout bounds huge, negative, zero, NaN, and Inf floats without panicking" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // Huge positive & negative floats (both JSON float and string) return range error without @intFromFloat panic
    const range_floats = [_]f64{ 1e30, -1e30, 0.0, -5.0, 99999.0 };
    for (range_floats) |f| {
        var obj: json_util.ObjectMap = .empty;
        try json_util.putFloat(aa, &obj, "timeout_s", f);
        const res = try resolveBashTimeout(gpa, .{ .object = obj }, 120);
        try std.testing.expect(res == .err_msg);
        defer gpa.free(res.err_msg);
        try std.testing.expect(std.mem.indexOf(u8, res.err_msg, "between 1 and 86400 seconds") != null);
    }

    for ([_][]const u8{ "1e30", "-1e30", "0", "99999" }) |s| {
        var obj: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &obj, "timeout_s", s);
        const res = try resolveBashTimeout(gpa, .{ .object = obj }, 120);
        try std.testing.expect(res == .err_msg);
        defer gpa.free(res.err_msg);
        try std.testing.expect(std.mem.indexOf(u8, res.err_msg, "between 1 and 86400 seconds") != null);
    }

    // NaN / Inf return invalid-number error cleanly
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |nf| {
        var obj: json_util.ObjectMap = .empty;
        try json_util.putFloat(aa, &obj, "timeout_s", nf);
        const res = try resolveBashTimeout(gpa, .{ .object = obj }, 120);
        try std.testing.expect(res == .err_msg);
        defer gpa.free(res.err_msg);
        try std.testing.expect(std.mem.indexOf(u8, res.err_msg, "must be a number of seconds") != null);
    }

    // Valid int, float, and string timeouts succeed
    {
        var o1: json_util.ObjectMap = .empty;
        try json_util.putFloat(aa, &o1, "timeout_s", 45.0);
        try std.testing.expectEqual(@as(u32, 45), (try resolveBashTimeout(gpa, .{ .object = o1 }, 120)).ok);

        var o2: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &o2, "timeout_s", "86400");
        try std.testing.expectEqual(@as(u32, 86_400), (try resolveBashTimeout(gpa, .{ .object = o2 }, 120)).ok);
    }
}

test "adoptDiskBytes updates saved_len and saved_bytes across chained edits without dropping or duplicating tail" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // Case A: before_call edit shrinks transcript (3 -> 1), turn appends 2 items, mid_turn edit replaces disk (1 -> 2)
    {
        var tr = Transcript.init(gpa);
        defer tr.deinit();
        try tr.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"a\"}"));
        try tr.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"assistant\",\"content\":\"b\"}"));
        try tr.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"c\"}"));
        const s0 = try tr.serialize(gpa);
        defer gpa.free(s0);
        try tr.markSaved(s0, true);
        try std.testing.expectEqual(@as(usize, 3), tr.saved_len);

        const shrink_disk = "{\"items\":[{\"role\":\"user\",\"content\":\"shrunk\"}]}\n";
        const out1 = try tr.adoptDiskBytes(aa, shrink_disk);
        try std.testing.expect(out1 == .adopted);
        try std.testing.expectEqual(@as(usize, 1), tr.saved_len);
        try std.testing.expectEqual(shrink_disk.len, tr.saved_bytes);
        try std.testing.expectEqual(@as(usize, 1), tr.items.items.len);

        // Current turn appends 2 items without persisting yet
        try tr.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"assistant\",\"content\":\"turn_call\"}"));
        try tr.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"tool\",\"content\":\"turn_res\"}"));
        try std.testing.expectEqual(@as(usize, 3), tr.items.items.len);

        // Second mid-turn edit on disk (1 -> 2 items): must keep BOTH current-turn tail items!
        const mid_disk = "{\"items\":[{\"role\":\"user\",\"content\":\"mid1\"},{\"role\":\"user\",\"content\":\"mid2\"}]}\n";
        const out2 = try tr.adoptDiskBytes(aa, mid_disk);
        try std.testing.expect(out2 == .adopted);
        try std.testing.expectEqual(@as(usize, 2), out2.adopted.tail_len);
        try std.testing.expectEqual(@as(usize, 4), tr.items.items.len);
        try std.testing.expectEqualStrings("mid1", json_util.getString(tr.items.items[0], "content").?);
        try std.testing.expectEqualStrings("mid2", json_util.getString(tr.items.items[1], "content").?);
        try std.testing.expectEqualStrings("turn_call", json_util.getString(tr.items.items[2], "content").?);
        try std.testing.expectEqualStrings("turn_res", json_util.getString(tr.items.items[3], "content").?);
    }

    // Case B: before_call edit grows transcript (1 -> 3), turn appends 1 item, mid_turn edit runs -> no duplication
    {
        var tr = Transcript.init(gpa);
        defer tr.deinit();
        try tr.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"u0\"}"));
        const s0 = try tr.serialize(gpa);
        defer gpa.free(s0);
        try tr.markSaved(s0, true);

        const grow_disk = "{\"items\":[{\"role\":\"user\",\"content\":\"g1\"},{\"role\":\"user\",\"content\":\"g2\"},{\"role\":\"user\",\"content\":\"g3\"}]}\n";
        const out1 = try tr.adoptDiskBytes(aa, grow_disk);
        try std.testing.expect(out1 == .adopted);
        try std.testing.expectEqual(@as(usize, 3), tr.saved_len);

        try tr.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"assistant\",\"content\":\"t_only\"}"));
        const mid_disk = "{\"items\":[{\"role\":\"user\",\"content\":\"m1\"}]}\n";
        const out2 = try tr.adoptDiskBytes(aa, mid_disk);
        try std.testing.expect(out2 == .adopted);
        try std.testing.expectEqual(@as(usize, 1), out2.adopted.tail_len);
        try std.testing.expectEqual(@as(usize, 2), tr.items.items.len);
        try std.testing.expectEqualStrings("m1", json_util.getString(tr.items.items[0], "content").?);
        try std.testing.expectEqualStrings("t_only", json_util.getString(tr.items.items[1], "content").?);
    }
}

test "invalidArguments and resolveBashTimeout preserve valid UTF-8 when truncating multi-byte payloads" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 4-byte emoji repeated so byte 200 and byte 500 land mid-codepoint
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    for (0..200) |_| try payload.appendSlice(gpa, "\xF0\x9F\x98\x80");

    var bad_cmd: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &bad_cmd, "other", payload.items);
    const inv_msg = (try invalidArguments(gpa, "bash", .{ .object = bad_cmd })).?;
    defer gpa.free(inv_msg);
    try std.testing.expect(std.unicode.utf8ValidateSlice(inv_msg));

    var bad_to: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &bad_to, "timeout_s", payload.items);
    const to_res = try resolveBashTimeout(gpa, .{ .object = bad_to }, 120);
    try std.testing.expect(to_res == .err_msg);
    defer gpa.free(to_res.err_msg);
    try std.testing.expect(std.unicode.utf8ValidateSlice(to_res.err_msg));
}

test "Transcript.compactArena and clear release pinned arena RSS while preserving items and caches" {
    const gpa = std.testing.allocator;
    var tr = Transcript.init(gpa);
    defer tr.deinit();

    // Allocate a large 256 KiB tool output inside Transcript.arena
    const big = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(big);
    @memset(big, 'A');

    {
        var tmp = std.heap.ArenaAllocator.init(gpa);
        defer tmp.deinit();
        const ta = tmp.allocator();
        var m0: json_util.ObjectMap = .empty;
        try json_util.putString(ta, &m0, "type", "message");
        try json_util.putString(ta, &m0, "role", "user");
        try json_util.putString(ta, &m0, "content", "keep me");
        try tr.appendClone(.{ .object = m0 });

        var m1: json_util.ObjectMap = .empty;
        try json_util.putString(ta, &m1, "type", "function_call_output");
        try json_util.putString(ta, &m1, "call_id", "c1");
        try json_util.putString(ta, &m1, "output", big);
        try tr.appendClone(.{ .object = m1 });
    }

    // Warm raw_items & wire_cache for item 0
    const s_before = try tr.serialize(gpa);
    defer gpa.free(s_before);
    try tr.wire_cache.prepare(.responses, 2);
    _ = tr.wire_cache.put(0, try gpa.dupe(u8, "{\"k\":0}"));
    const ptr0_raw = tr.raw_items.items[0].?.ptr;
    const ptr0_wire = tr.wire_cache.entries.items[0].?.bytes.ptr;
    const cap_before = tr.arena.queryCapacity();
    try std.testing.expect(cap_before >= 256 * 1024);

    // Simulate in-place eviction of item 1's huge payload + compactArena
    tr.items.items[1].object.getPtr("output").?.* = .{ .string = "[evicted]" };
    tr.invalidateItem(1);
    try tr.compactArena();

    const cap_after = tr.arena.queryCapacity();
    try std.testing.expect(cap_after < 32 * 1024);
    try std.testing.expectEqual(@as(usize, 2), tr.items.items.len);
    try std.testing.expectEqualStrings("keep me", json_util.getString(tr.items.items[0], "content").?);
    try std.testing.expectEqualStrings("[evicted]", json_util.getString(tr.items.items[1], "output").?);
    // Unmodified item 0's raw & wire caches stayed warm (exact same pointers!)
    try std.testing.expectEqual(ptr0_raw, tr.raw_items.items[0].?.ptr);
    try std.testing.expectEqual(ptr0_wire, tr.wire_cache.entries.items[0].?.bytes.ptr);

    // clear() releases all arena pages
    tr.clear();
    try std.testing.expectEqual(@as(usize, 0), tr.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), tr.arena.queryCapacity());
}
