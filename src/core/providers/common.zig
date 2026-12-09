const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const mod = @import("mod.zig");

pub const Value = json_util.Value;

/// Maximum JSON object fields scanned by provider fast-path SSE/WS scanners before bailing out
/// to the full DOM parser, bounding work on deeply-padded or hostile JSON objects.
pub const MAX_FAST_SCAN_FIELDS: u32 = 64;

pub const FastScanError = error{Fallback};

/// Advances a fast-path `std.json.Scanner` one key inside an already-opened JSON object.
/// Returns `null` after consuming `.object_end`, an unescaped key slice on success, or
/// `error.Fallback` on malformed input, escaped/non-string keys, or >`MAX_FAST_SCAN_FIELDS`.
pub inline fn nextFastObjectKey(scanner: *std.json.Scanner, fields: *usize) FastScanError!?[]const u8 {
    const peek = scanner.peekNextTokenType() catch return error.Fallback;
    if (peek == .object_end) {
        _ = scanner.next() catch return error.Fallback;
        return null;
    }
    if (fields.* >= MAX_FAST_SCAN_FIELDS) return error.Fallback;
    fields.* += 1;
    return json_util.scanSimpleKey(scanner) orelse error.Fallback;
}

pub const AuthHeaderMode = enum {
    bearer,
    x_api_key,
};

pub const HeaderKV = struct {
    name: []const u8,
    value: []const u8,
};

pub const PathImagePolicy = enum {
    anthropic,
    responses,
};

/// Shared builder for per-item wire JSON slices, binary `[32]u8` SHA-256 digests,
/// and contiguous `WireCache` hit prefix tracking (`stable_prefix_count`).
pub const WireItemList = struct {
    items: [][]const u8,
    digests: [][32]u8,
    len: usize = 0,
    stable_prefix_count: usize = 0,
    prefix_stable: bool = true,

    pub fn init(aa: Allocator, capacity: usize) Allocator.Error!WireItemList {
        return .{
            .items = try aa.alloc([]const u8, capacity),
            .digests = try aa.alloc([32]u8, capacity),
        };
    }

    pub fn appendHit(self: *WireItemList, bytes: []const u8, digest: [32]u8) void {
        self.items[self.len] = bytes;
        self.digests[self.len] = digest;
        self.len += 1;
        if (self.prefix_stable) self.stable_prefix_count = self.len;
    }

    pub fn appendMiss(self: *WireItemList, bytes: []const u8, digest: [32]u8) void {
        self.prefix_stable = false;
        self.items[self.len] = bytes;
        self.digests[self.len] = digest;
        self.len += 1;
    }

    pub fn appendUncached(self: *WireItemList, bytes: []const u8) void {
        self.appendMiss(bytes, json_util.sha256Bytes(bytes));
    }

    pub fn breakPrefix(self: *WireItemList) void {
        self.prefix_stable = false;
    }

    pub fn itemsSlice(self: *const WireItemList) []const []const u8 {
        return self.items[0..self.len];
    }

    pub fn digestsSlice(self: *const WireItemList) []const [32]u8 {
        return self.digests[0..self.len];
    }
};

pub const startsWithIgnoreCase = json_util.startsWithIgnoreCase;
pub const endsWithIgnoreCase = json_util.endsWithIgnoreCase;
pub const indexOfIgnoreCase = json_util.indexOfIgnoreCase;

pub fn startsWithAnyIgnoreCase(haystack: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| {
        if (startsWithIgnoreCase(haystack, p)) return true;
    }
    return false;
}

pub fn endsWithAnyIgnoreCase(haystack: []const u8, suffixes: []const []const u8) bool {
    for (suffixes) |s| {
        if (endsWithIgnoreCase(haystack, s)) return true;
    }
    return false;
}

pub fn nonEmpty(opt: ?[]const u8) ?[]const u8 {
    const s = opt orelse return null;
    return if (s.len > 0) s else null;
}

pub fn isEmptyJsonArray(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return trimmed.len == 0 or std.mem.eql(u8, trimmed, "[]");
}

/// Clones a tool parameter JSON Schema object, defaulting missing/non-object schemas to
/// `{"type":"object","properties":{}}` and injecting `"type":"object"` when omitted.
pub fn normalizeToolParameters(allocator: Allocator, params_opt: ?Value) Allocator.Error!Value {
    if (params_opt) |params| {
        if (params == .object) {
            var cloned = try json_util.clone(allocator, params);
            if (!cloned.object.contains("type")) {
                try json_util.putString(allocator, &cloned.object, "type", "object");
                if (!cloned.object.contains("properties")) {
                    try json_util.putValue(allocator, &cloned.object, "properties", json_util.newObject());
                }
            }
            return cloned;
        }
    }
    var fallback: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &fallback, "type", "object");
    try json_util.putValue(allocator, &fallback, "properties", json_util.newObject());
    return .{ .object = fallback };
}

/// JSON truthiness check (null, false, 0, 0.0, "", "0" number_string, [], and {} are falsy).
pub fn isTruthy(opt: ?Value) bool {
    const v = opt orelse return false;
    return switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |i| i != 0,
        .float => |f| f != 0.0,
        .number_string => |s| s.len > 0 and !std.mem.eql(u8, s, "0"),
        .string => |s| s.len > 0,
        .array => |a| a.items.len > 0,
        .object => |o| o.count() > 0,
    };
}

pub fn getU64(val: Value, key: []const u8) u64 {
    const v = json_util.getInt(val, key) orelse return 0;
    return if (v > 0) @intCast(v) else 0;
}

pub fn getOptU64(val: Value, key: []const u8) ?u64 {
    if (val != .object) return null;
    const raw = val.object.get(key) orelse return null;
    return switch (raw) {
        .integer => |v| if (v >= 0) @intCast(v) else null,
        else => null,
    };
}

/// Case-insensitively replaces an existing header's value or appends a new header.
/// Assumes all header names/values in `headers` were allocated with `allocator`.
pub fn upsertHeader(
    allocator: Allocator,
    headers: *std.ArrayList(mod.Header),
    name: []const u8,
    value: []const u8,
) Allocator.Error!void {
    for (headers.items) |*h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) {
            const new_val = try allocator.dupe(u8, value);
            allocator.free(h.value);
            h.value = new_val;
            return;
        }
    }
    const name_dup = try allocator.dupe(u8, name);
    errdefer allocator.free(name_dup);
    const val_dup = try allocator.dupe(u8, value);
    errdefer allocator.free(val_dup);
    try headers.append(allocator, .{
        .name = name_dup,
        .value = val_dup,
    });
}

/// Builds base JSON request headers (`Content-Type`, `User-Agent`, optional auth header,
/// provider-specific headers, and `ctx.extra_headers` applied last as overrides).
pub fn buildBaseHeaders(
    allocator: Allocator,
    ctx: mod.RequestContext,
    auth_mode: AuthHeaderMode,
    provider_headers: []const HeaderKV,
) Allocator.Error![]mod.Header {
    var hdrs: std.ArrayList(mod.Header) = .empty;
    errdefer {
        for (hdrs.items) |h| h.deinit(allocator);
        hdrs.deinit(allocator);
    }
    try upsertHeader(allocator, &hdrs, "Content-Type", "application/json");
    try upsertHeader(allocator, &hdrs, "User-Agent", ctx.user_agent);
    if (nonEmpty(ctx.token)) |tok| {
        switch (auth_mode) {
            .bearer => {
                const auth_val = try std.fmt.allocPrint(allocator, "Bearer {s}", .{tok});
                defer allocator.free(auth_val);
                try upsertHeader(allocator, &hdrs, "Authorization", auth_val);
            },
            .x_api_key => try upsertHeader(allocator, &hdrs, "x-api-key", tok),
        }
    }
    for (provider_headers) |ph| {
        try upsertHeader(allocator, &hdrs, ph.name, ph.value);
    }
    for (ctx.extra_headers) |eh| {
        try upsertHeader(allocator, &hdrs, eh.name, eh.value);
    }
    return hdrs.toOwnedSlice(allocator);
}

pub fn extractInlineImageUrl(part: Value) ?[]const u8 {
    if (part != .object) return null;
    const iu = part.object.get("image_url") orelse return null;
    const url: []const u8 = switch (iu) {
        .string => |s| s,
        .object => json_util.getString(iu, "url") orelse return null,
        else => return null,
    };
    return if (url.len > 0) url else null;
}

pub fn isPathImagePart(part: Value, comptime policy: PathImagePolicy) bool {
    if (part != .object) return false;
    const t = json_util.getString(part, "type") orelse return false;
    if (std.mem.eql(u8, t, "image")) {
        return switch (policy) {
            .anthropic => !validImageSource(part.object.get("source")),
            .responses => part.object.contains("path") or part.object.get("source") == null,
        };
    }
    if (std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image_url")) {
        if (extractInlineImageUrl(part)) |url| {
            switch (policy) {
                .anthropic => if (mod.parseDataUrl(url) != null) return false,
                .responses => return false,
            }
        }
        return part.object.contains("path");
    }
    return false;
}

pub fn extraOverridesKey(extra_opt: ?Value, key: []const u8) bool {
    const extra = extra_opt orelse return false;
    if (extra != .object) return false;
    return extra.object.contains(key);
}

pub fn applyRequestExtra(
    allocator: Allocator,
    body: *json_util.ObjectMap,
    extra_opt: ?Value,
) Allocator.Error!void {
    const extra = extra_opt orelse return;
    if (extra != .object) return;
    var it = extra.object.iterator();
    while (it.next()) |entry| {
        try body.put(
            allocator,
            try allocator.dupe(u8, entry.key_ptr.*),
            try json_util.clone(allocator, entry.value_ptr.*),
        );
    }
}

pub fn validImageSource(source: ?Value) bool {
    const src = source orelse return false;
    if (src != .object) return false;
    const t = json_util.getString(src, "type") orelse return false;
    if (std.mem.eql(u8, t, "url")) {
        const u = json_util.getString(src, "url") orelse return false;
        return u.len > 0;
    }
    if (std.mem.eql(u8, t, "base64")) {
        const mt = json_util.getString(src, "media_type") orelse return false;
        const ok_mt = std.mem.eql(u8, mt, "image/png") or
            std.mem.eql(u8, mt, "image/jpeg") or
            std.mem.eql(u8, mt, "image/gif") or
            std.mem.eql(u8, mt, "image/webp");
        if (!ok_mt) return false;
        const data = json_util.getString(src, "data") orelse return false;
        return data.len > 0;
    }
    return false;
}

pub const LoadedLocalImage = union(enum) {
    ok: struct {
        media_type: []const u8,
        base64_data: []const u8,
        is_immutable_blob: bool,
    },
    unavailable: []const u8,
};

/// Shared local-image loader for Responses, Anthropic, and Chat providers.
/// Validates the `path` field (non-empty, NUL-free), invokes `loader_fn`, and clears
/// `all_blobs_immutable.* = false` whenever a blob is unavailable or not verified immutable.
pub fn loadLocalImageFromPart(
    allocator: Allocator,
    part: Value,
    loader_ctx: ?*anyopaque,
    loader_fn: ?*const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8) mod.ImageLoadResult,
    all_blobs_immutable: ?*bool,
) LoadedLocalImage {
    const raw = json_util.getString(part, "path") orelse {
        if (all_blobs_immutable) |abi| abi.* = false;
        return .{ .unavailable = "missing or invalid source and no local image path." };
    };
    if (raw.len == 0) {
        if (all_blobs_immutable) |abi| abi.* = false;
        return .{ .unavailable = "missing or invalid source and no local image path." };
    }
    if (std.mem.indexOfScalar(u8, raw, 0) != null) {
        if (all_blobs_immutable) |abi| abi.* = false;
        return .{ .unavailable = "local image path contains a NUL byte." };
    }
    if (loader_fn) |lfn| {
        if (loader_ctx) |lctx| {
            switch (lfn(lctx, allocator, raw)) {
                .ok => |img| {
                    if (!img.is_immutable_blob) {
                        if (all_blobs_immutable) |abi| abi.* = false;
                    }
                    return .{ .ok = .{
                        .media_type = img.media_type,
                        .base64_data = img.base64_data,
                        .is_immutable_blob = img.is_immutable_blob,
                    } };
                },
                .unavailable => |reason| {
                    if (all_blobs_immutable) |abi| abi.* = false;
                    return .{ .unavailable = reason };
                },
            }
        }
    }
    if (all_blobs_immutable) |abi| abi.* = false;
    return .{ .unavailable = "local image loader is not available." };
}

pub fn formatDataUrl(allocator: Allocator, media_type: []const u8, base64_data: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ media_type, base64_data });
}

pub fn unavailableImagePart(
    allocator: Allocator,
    text_type: []const u8,
    reason: []const u8,
    cache_control: ?Value,
) Allocator.Error!Value {
    const msg = try std.fmt.allocPrint(allocator, "[harness] image not sent: {s}", .{reason});
    var obj: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &obj, "type", text_type);
    try obj.put(allocator, try allocator.dupe(u8, "text"), .{ .string = msg });
    if (cache_control) |cc| {
        try json_util.putValue(allocator, &obj, "cache_control", try json_util.clone(allocator, cc));
    }
    return .{ .object = obj };
}

test "providers/common: upsertHeader, isTruthy, getU64/getOptU64, validImageSource, loadLocalImageFromPart" {
    const gpa = std.testing.allocator;

    var hdrs: std.ArrayList(mod.Header) = .empty;
    defer {
        for (hdrs.items) |h| h.deinit(gpa);
        hdrs.deinit(gpa);
    }
    try upsertHeader(gpa, &hdrs, "Content-Type", "application/json");
    try upsertHeader(gpa, &hdrs, "User-Agent", mod.default_user_agent);
    try upsertHeader(gpa, &hdrs, "user-agent", "custom/2.0");
    try upsertHeader(gpa, &hdrs, "X-Test", "1");
    try std.testing.expectEqual(@as(usize, 3), hdrs.items.len);
    try std.testing.expectEqualStrings("custom/2.0", hdrs.items[1].value);
    try std.testing.expectEqualStrings("1", hdrs.items[2].value);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    try std.testing.expect(!isTruthy(null));
    try std.testing.expect(!isTruthy(.null));
    try std.testing.expect(!isTruthy(.{ .bool = false }));
    try std.testing.expect(isTruthy(.{ .bool = true }));
    try std.testing.expect(!isTruthy(.{ .string = "" }));
    try std.testing.expect(isTruthy(.{ .string = "x" }));
    try std.testing.expect(!isTruthy(.{ .number_string = "0" }));
    try std.testing.expect(isTruthy(.{ .number_string = "1" }));

    const nums = try json_util.parseLeaky(aa, "{\"pos\":42,\"zero\":0,\"neg\":-3}");
    try std.testing.expectEqual(@as(u64, 42), getU64(nums, "pos"));
    try std.testing.expectEqual(@as(u64, 0), getU64(nums, "neg"));
    try std.testing.expectEqual(@as(?u64, 0), getOptU64(nums, "zero"));
    try std.testing.expectEqual(@as(?u64, null), getOptU64(nums, "neg"));
    try std.testing.expectEqual(@as(?u64, null), getOptU64(nums, "missing"));

    try std.testing.expect(validImageSource(try json_util.parseLeaky(aa, "{\"type\":\"base64\",\"media_type\":\"image/webp\",\"data\":\"AA\"}")));
    try std.testing.expect(!validImageSource(try json_util.parseLeaky(aa, "{\"type\":\"base64\",\"media_type\":\"image/svg+xml\",\"data\":\"AA\"}")));

    const Loader = struct {
        fn load(_: *anyopaque, _: Allocator, path: []const u8) mod.ImageLoadResult {
            if (std.mem.eql(u8, path, "/imm.png")) {
                return .{ .ok = .{ .media_type = "image/png", .base64_data = "QUJD", .is_immutable_blob = true } };
            }
            return .{ .ok = .{ .media_type = "image/png", .base64_data = "QUJD", .is_immutable_blob = false } };
        }
    };
    var dummy: u8 = 0;

    var imm = true;
    const ok_imm = loadLocalImageFromPart(aa, try json_util.parseLeaky(aa, "{\"path\":\"/imm.png\"}"), &dummy, Loader.load, &imm);
    try std.testing.expect(ok_imm == .ok);
    try std.testing.expect(imm);

    var mut = true;
    const ok_mut = loadLocalImageFromPart(aa, try json_util.parseLeaky(aa, "{\"path\":\"/mut.png\"}"), &dummy, Loader.load, &mut);
    try std.testing.expect(ok_mut == .ok);
    try std.testing.expect(!mut);

    var nul = true;
    const bad_nul = loadLocalImageFromPart(aa, try json_util.parseLeaky(aa, "{\"path\":\"a\\u0000b\"}"), &dummy, Loader.load, &nul);
    try std.testing.expect(bad_nul == .unavailable);
    try std.testing.expect(!nul);

    var wl = try WireItemList.init(aa, 4);
    wl.appendHit("{\"a\":1}", json_util.sha256Bytes("{\"a\":1}"));
    wl.appendHit("{\"b\":2}", json_util.sha256Bytes("{\"b\":2}"));
    wl.appendUncached("{\"c\":3}");
    wl.appendHit("{\"d\":4}", json_util.sha256Bytes("{\"d\":4}"));
    try std.testing.expectEqual(@as(usize, 4), wl.itemsSlice().len);
    try std.testing.expectEqual(@as(usize, 4), wl.digestsSlice().len);
    try std.testing.expectEqual(@as(usize, 2), wl.stable_prefix_count);
}

test "providers/common: nextFastObjectKey 64-field boundary, 65-field fallback, malformed, and escaped keys" {
    const gpa = std.testing.allocator;

    const scanAllKeys = struct {
        fn run(raw: []const u8) !usize {
            var fba_buf: [json_util.SCANNER_STACK_BYTES]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
            var scanner = std.json.Scanner.initCompleteInput(fba.allocator(), raw);
            if ((scanner.next() catch return error.Fallback) != .object_begin) return error.Fallback;
            var fields: usize = 0;
            while (try nextFastObjectKey(&scanner, &fields)) |_| {
                scanner.skipValue() catch return error.Fallback;
            }
            if ((scanner.next() catch return error.Fallback) != .end_of_document) return error.Fallback;
            return fields;
        }
    }.run;

    try std.testing.expectEqual(@as(usize, 0), try scanAllKeys("{}"));
    try std.testing.expectError(error.Fallback, scanAllKeys("{\"a\":1"));
    try std.testing.expectError(error.Fallback, scanAllKeys("{\"a\\nb\":1}"));

    var obj64: std.ArrayList(u8) = .empty;
    defer obj64.deinit(gpa);
    try obj64.append(gpa, '{');
    var kv_buf: [32]u8 = undefined;
    for (0..MAX_FAST_SCAN_FIELDS) |i| {
        if (i > 0) try obj64.append(gpa, ',');
        const kv = std.fmt.bufPrint(&kv_buf, "\"f{d}\":{d}", .{ i, i }) catch unreachable;
        try obj64.appendSlice(gpa, kv);
    }
    try obj64.append(gpa, '}');
    try std.testing.expectEqual(@as(usize, MAX_FAST_SCAN_FIELDS), try scanAllKeys(obj64.items));

    var obj65: std.ArrayList(u8) = .empty;
    defer obj65.deinit(gpa);
    try obj65.appendSlice(gpa, obj64.items[0 .. obj64.items.len - 1]);
    try obj65.appendSlice(gpa, ",\"overflow\":64}");
    try std.testing.expectError(error.Fallback, scanAllKeys(obj65.items));
}
