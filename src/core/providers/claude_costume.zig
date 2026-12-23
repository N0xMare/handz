const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const mod = @import("mod.zig");
const common = @import("common.zig");

pub const Value = json_util.Value;

pub const CC_VERSION = "2.1.354";
pub const IDENTITY = "You are Claude Code, Anthropic's official CLI for Claude.";
pub const USER_AGENT = "claude-cli/" ++ CC_VERSION ++ " (external, cli)";
pub const MESSAGES_QUERY = "beta=true";
pub const CCH_PLACEHOLDER = "cch=00000";
const BILLING_MARKER = "x-anthropic-billing-header:";
const CCH_SEED: u64 = 0x4D659218E32A3268;
const CCH_SEARCH_WINDOW: usize = 150;
const VERSION_SALT = "59cf53e54c78";
const VERSION_INDICES = [_]usize{ 4, 7, 20 };

pub const BASELINE_BETAS = "claude-code-20250219,oauth-2025-04-20,interleaved-thinking-2025-05-14,context-management-2025-06-27,prompt-caching-scope-2026-01-05,tool-provenance-2026-10-26,thinking-token-count-2026-05-13,advanced-tool-use-2025-11-20,mid-conversation-system-clear-at-2026-08-21,effort-2025-11-24,thinking-binding-controls-2026-08-01,thinking-display-updates-2026-08-18,extended-cache-ttl-2025-04-11,cache-diagnosis-2026-04-07";
pub const ENROLLED_BETAS = "claude-code-20250219,oauth-2025-04-20,interleaved-thinking-2025-05-14,context-management-2025-06-27,prompt-caching-scope-2026-01-05,per-turn-control-2026-07-01,mid-conversation-tool-changes-2026-07-01,tool-provenance-2026-10-26,thinking-token-count-2026-05-13,advanced-tool-use-2025-11-20,mid-conversation-system-clear-at-2026-08-21,effort-2025-11-24,thinking-binding-controls-2026-08-01,thinking-display-updates-2026-08-18,extended-cache-ttl-2025-04-11,cache-diagnosis-2026-04-07";

pub fn betaHeader(model: []const u8) []const u8 {
    var norm_buf: [128]u8 = undefined;
    const raw = blk: {
        if (common.indexOfIgnoreCase(model, "claude-")) |idx| break :blk model[idx..];
        break :blk model;
    };
    const name = if (std.mem.indexOfScalar(u8, raw, '.') != null and raw.len <= norm_buf.len) blk: {
        for (raw, 0..) |ch, i| norm_buf[i] = if (ch == '.') '-' else ch;
        break :blk norm_buf[0..raw.len];
    } else raw;
    const enrolled = [_][]const u8{
        "claude-opus-5-6",
        "claude-sonnet-5-6",
        "claude-opus-5-5",
        "claude-sonnet-5-5",
        "claude-haiku-5-5",
        "claude-fable-5-2",
        "claude-fable-5-1",
    };
    for (enrolled) |prefix| {
        if (common.startsWithIgnoreCase(name, prefix)) return ENROLLED_BETAS;
    }
    return BASELINE_BETAS;
}

pub fn firstUserText(items: []const Value) []const u8 {
    for (items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (!std.mem.eql(u8, role, "user")) continue;
        if (json_util.getString(it, "content")) |s| {
            if (s.len > 0) return s;
        }
        const blocks = json_util.getArray(it, "content") orelse continue;
        for (blocks) |b| {
            if (b != .object) continue;
            if (!std.mem.eql(u8, json_util.getString(b, "type") orelse "", "text")) continue;
            return json_util.getString(b, "text") orelse "";
        }
    }
    return "";
}

fn utf16UnitAt(text: []const u8, want: usize) u16 {
    var i: usize = 0;
    var u: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            if (u == want) return text[i];
            u += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + seq_len]) catch {
            if (u == want) return text[i];
            u += 1;
            i += 1;
            continue;
        };
        if (cp <= 0xFFFF) {
            if (u == want) return @intCast(cp);
            u += 1;
        } else {
            const adj = cp - 0x10000;
            const hi: u16 = @intCast(0xD800 + (adj >> 10));
            const lo: u16 = @intCast(0xDC00 + (adj & 0x3FF));
            if (u == want) return hi;
            if (u + 1 == want) return lo;
            u += 2;
        }
        i += seq_len;
    }
    return '0';
}

pub fn ccVersionSuffix(first_user_text: []const u8, version: []const u8) [3]u8 {
    // Three UTF-16 samples, each at most one BMP scalar (3 UTF-8 bytes).
    var picked: [9]u8 = undefined;
    var n: usize = 0;
    for (VERSION_INDICES) |idx| {
        const unit = utf16UnitAt(first_user_text, idx);
        const cp: u21 = if (unit >= 0xD800 and unit <= 0xDFFF) 0xFFFD else unit;
        n += std.unicode.utf8Encode(cp, picked[n..]) catch unreachable;
    }
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(VERSION_SALT);
    hasher.update(picked[0..n]);
    hasher.update(version);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..2], .lower);
    return .{ hex[0], hex[1], hex[2] };
}

pub fn billingHeader(allocator: Allocator, first_user_text: []const u8) ![]u8 {
    const suffix = ccVersionSuffix(first_user_text, CC_VERSION);
    return std.fmt.allocPrint(
        allocator,
        "x-anthropic-billing-header: cc_version={s}.{s}; cc_entrypoint=cli; {s};",
        .{ CC_VERSION, suffix, CCH_PLACEHOLDER },
    );
}

fn findSubslice(haystack: []const u8, needle: []const u8) ?usize {
    return std.mem.indexOf(u8, haystack, needle);
}

fn cchArrayEnd(body: []const u8, start: usize) ?usize {
    var cursor = start;
    var depth: usize = 1;
    var quoted = false;
    while (cursor < body.len) {
        const byte = body[cursor];
        cursor += 1;
        if (quoted and byte == '\\') {
            cursor += 1;
            continue;
        }
        if (byte == '"') {
            quoted = !quoted;
            continue;
        }
        if (!quoted and byte == '[') depth += 1;
        if (!quoted and byte == ']') {
            depth -= 1;
            if (depth == 0) return cursor;
        }
    }
    return null;
}

fn cchFieldSeparator(body: []const u8, cursor: usize, start: usize, end: usize) FieldRange {
    var range_start = start;
    var range_end = end;
    if (range_end < body.len and body[range_end] == ',') {
        range_end += 1;
    } else if (range_start > cursor and body[range_start - 1] == ',') {
        range_start -= 1;
    }
    return .{ .start = range_start, .end = range_end };
}

const FieldRange = struct { start: usize, end: usize };

fn nextCchField(body: []const u8, cursor: usize) ?FieldRange {
    var best: ?FieldRange = null;
    if (findSubslice(body[cursor..], "\"fallbacks\":[")) |off| {
        const start = cursor + off;
        if (cchArrayEnd(body, start + "\"fallbacks\":[".len)) |end| {
            best = cchFieldSeparator(body, cursor, start, end);
        }
    }
    if (findSubslice(body[cursor..], "\"fallback_credit_token\":\"")) |off| {
        const start = cursor + off;
        const value = start + "\"fallback_credit_token\":\"".len;
        if (findSubslice(body[value..], "\"")) |q| {
            const sep = cchFieldSeparator(body, cursor, start, value + q + 1);
            if (best == null or sep.start < best.?.start) best = sep;
        }
    }
    var search = cursor;
    while (findSubslice(body[search..], "\"max_tokens\":")) |off| {
        const start = search + off;
        const value = start + "\"max_tokens\":".len;
        var digits: usize = 0;
        while (value + digits < body.len and std.ascii.isDigit(body[value + digits])) : (digits += 1) {}
        if (digits > 0) {
            const sep = cchFieldSeparator(body, cursor, start, value + digits);
            if (best == null or sep.start < best.?.start) best = sep;
            break;
        }
        search = value;
    }
    return best;
}

fn nextModelValue(body: []const u8, cursor: usize) ?FieldRange {
    const off = findSubslice(body[cursor..], "\"model\":\"") orelse return null;
    const start = cursor + off + "\"model\":\"".len;
    const q = findSubslice(body[start..], "\"") orelse return null;
    return .{ .start = start, .end = start + q };
}

fn cchUpdate(hasher: *std.hash.XxHash64, body: []const u8, start: usize, end: usize, restore_at: ?usize) void {
    if (restore_at) |at| {
        const restore_end = at + 5;
        if (start < restore_end and end > at) {
            if (start < at) hasher.update(body[start..at]);
            const from = @max(start, at);
            const to = @min(end, restore_end);
            hasher.update("00000"[from - at .. to - at]);
            if (restore_end < end) hasher.update(body[restore_end..end]);
            return;
        }
    }
    hasher.update(body[start..end]);
}

fn cchDigest(body: []const u8, restore_at: ?usize) u64 {
    var hasher = std.hash.XxHash64.init(CCH_SEED);
    var cursor: usize = 0;
    var field = nextCchField(body, cursor);
    while (true) {
        const model = nextModelValue(body, cursor);
        const excluded: FieldRange, const consumed_field: bool = blk: {
            if (model) |m| {
                if (field) |f| {
                    if (f.start < m.start) break :blk .{ f, true };
                }
                break :blk .{ m, false };
            }
            if (field) |f| break :blk .{ f, true };
            cchUpdate(&hasher, body, cursor, body.len, restore_at);
            return hasher.final();
        };
        cchUpdate(&hasher, body, cursor, excluded.start, restore_at);
        cursor = excluded.end;
        if (consumed_field) field = nextCchField(body, cursor);
    }
}

pub fn attestCch(body: []u8) !void {
    const marker = findSubslice(body, BILLING_MARKER) orelse return;
    const search_from = marker + BILLING_MARKER.len;
    const search_to = @min(body.len, search_from + CCH_SEARCH_WINDOW);
    const rel = findSubslice(body[search_from..search_to], CCH_PLACEHOLDER) orelse return error.InvalidClaudeCostume;
    const idx = search_from + rel;
    const digest = cchDigest(body, null);
    var buf: [5]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{x:0>5}", .{digest & 0xFFFFF}) catch unreachable;
    @memcpy(body[idx + 4 .. idx + 9], &buf);
}

pub fn cchMatchesBody(body: []const u8) bool {
    const marker = findSubslice(body, BILLING_MARKER) orelse return false;
    const search_from = marker + BILLING_MARKER.len;
    const search_to = @min(body.len, search_from + CCH_SEARCH_WINDOW);
    const rel = findSubslice(body[search_from..search_to], "cch=") orelse return false;
    const hex_at = search_from + rel + 4;
    if (hex_at + 5 > body.len) return false;
    const observed = body[hex_at .. hex_at + 5];
    for (observed) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    const digest = cchDigest(body, hex_at);
    var buf: [5]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{x:0>5}", .{digest & 0xFFFFF}) catch unreachable;
    return std.mem.eql(u8, observed, &buf);
}

fn textBlock(allocator: Allocator, text: []const u8) !Value {
    var blk: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &blk, "type", "text");
    try json_util.putString(allocator, &blk, "text", text);
    return .{ .object = blk };
}

pub fn applySystemAndMetadata(allocator: Allocator, params: *json_util.ObjectMap, ctx: mod.RequestContext) !void {
    const billing = try billingHeader(allocator, firstUserText(ctx.items));
    var system = json_util.Array.init(allocator);
    try system.append(try textBlock(allocator, billing));
    try system.append(try textBlock(allocator, IDENTITY));
    if (ctx.system_prompt.len > 0) {
        try system.append(try textBlock(allocator, ctx.system_prompt));
    }
    try json_util.putValue(allocator, params, "system", .{ .array = system });

    const account = ctx.claude_account_uuid orelse "";
    const device = ctx.claude_device_id orelse "";
    const user_id = try stringifyUserId(allocator, account, device, ctx.session_id);
    var meta: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &meta, "user_id", user_id);
    try json_util.putValue(allocator, params, "metadata", .{ .object = meta });
}

fn stringifyUserId(allocator: Allocator, account: []const u8, device: []const u8, session_id: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll("{\"account_uuid\":") catch return error.OutOfMemory;
    json_util.writeJsonString(w, account) catch return error.OutOfMemory;
    w.writeAll(",\"device_id\":") catch return error.OutOfMemory;
    json_util.writeJsonString(w, device) catch return error.OutOfMemory;
    w.writeAll(",\"session_id\":") catch return error.OutOfMemory;
    json_util.writeJsonString(w, session_id) catch return error.OutOfMemory;
    w.writeByte('}') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub fn patchAttestedSystem(params: *json_util.ObjectMap, body: []const u8) void {
    const sys = params.getPtr("system") orelse return;
    if (sys.* != .array or sys.array.items.len == 0) return;
    const first = &sys.array.items[0];
    if (first.* != .object) return;
    const text_ptr = first.object.getPtr("text") orelse return;
    if (text_ptr.* != .string) return;
    const marker = findSubslice(body, BILLING_MARKER) orelse return;
    const search_from = marker + BILLING_MARKER.len;
    const search_to = @min(body.len, search_from + CCH_SEARCH_WINDOW);
    const rel = findSubslice(body[search_from..search_to], "cch=") orelse return;
    const hex_at = search_from + rel + 4;
    if (hex_at + 5 > body.len) return;
    const local = findSubslice(text_ptr.string, "cch=") orelse return;
    if (local + 9 > text_ptr.string.len) return;
    const mut = @constCast(text_ptr.string);
    @memcpy(mut[local + 4 .. local + 9], body[hex_at .. hex_at + 5]);
}

fn stainlessOs() []const u8 {
    return switch (builtin.os.tag) {
        .macos => "MacOS",
        .linux => "Linux",
        .windows => "Windows",
        else => @tagName(builtin.os.tag),
    };
}

fn stainlessArch() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        else => @tagName(builtin.cpu.arch),
    };
}

pub const PROVIDER_HEADER_COUNT: usize = 15;

pub fn fillHeaders(ctx: mod.RequestContext, out: *[PROVIDER_HEADER_COUNT]common.HeaderKV) void {
    const req_id = if (ctx.session_id.len > 0) ctx.session_id else "handz";
    out.* = .{
        .{ .name = "User-Agent", .value = USER_AGENT },
        .{ .name = "anthropic-beta", .value = betaHeader(ctx.model) },
        .{ .name = "anthropic-dangerous-direct-browser-access", .value = "true" },
        .{ .name = "x-app", .value = "cli" },
        .{ .name = "x-stainless-arch", .value = stainlessArch() },
        .{ .name = "x-stainless-lang", .value = "js" },
        .{ .name = "x-stainless-os", .value = stainlessOs() },
        .{ .name = "x-stainless-package-version", .value = "0.128.0" },
        .{ .name = "x-stainless-retry-count", .value = "0" },
        .{ .name = "x-stainless-runtime", .value = "node" },
        .{ .name = "x-stainless-runtime-version", .value = "v26.12.1" },
        .{ .name = "x-stainless-timeout", .value = "600" },
        .{ .name = "x-client-request-id", .value = req_id },
        .{ .name = "x-claude-code-session-id", .value = req_id },
        .{ .name = "Accept", .value = "application/json" },
    };
}

test "claude costume cc_version suffix matches native vectors" {
    try std.testing.expectEqualStrings("05d", &ccVersionSuffix("", "2.1.353"));
    try std.testing.expectEqualStrings("bca", &ccVersionSuffix("hello", "2.1.353"));
    try std.testing.expectEqualStrings("f97", &ccVersionSuffix("😀hello world abcdefghijkl", "2.1.258"));
    try std.testing.expectEqualStrings("e07", &ccVersionSuffix("日本語の文章です。これはテスト用の長い文です。", "2.1.354"));
    try std.testing.expectEqualStrings(ENROLLED_BETAS, betaHeader("claude-opus-5.6"));
    try std.testing.expectEqualStrings(ENROLLED_BETAS, betaHeader("claude-sonnet-5.6"));
}

test "claude costume attests cch over serialized body" {
    const gpa = std.testing.allocator;
    const body = try gpa.dupe(u8, "{\"model\":\"claude-opus-5-5\",\"max_tokens\":128000,\"system\":[{\"type\":\"text\",\"text\":\"x-anthropic-billing-header: cc_version=2.1.354.05d; cc_entrypoint=cli; cch=00000;\"}]}");
    defer gpa.free(body);
    try attestCch(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "cch=00000") == null);
    try std.testing.expect(cchMatchesBody(body));
}

test "claude costume user_id JSON escapes session metadata" {
    const gpa = std.testing.allocator;
    const user_id = try stringifyUserId(gpa, "acct\"1", "dev\\ice", "sess\nid\"x");
    defer gpa.free(user_id);
    const parsed = try json_util.parse(gpa, user_id);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("acct\"1", json_util.getString(parsed.value, "account_uuid").?);
    try std.testing.expectEqualStrings("dev\\ice", json_util.getString(parsed.value, "device_id").?);
    try std.testing.expectEqualStrings("sess\nid\"x", json_util.getString(parsed.value, "session_id").?);
}
