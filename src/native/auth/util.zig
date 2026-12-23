const std = @import("std");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;

const store = @import("../store.zig");
const net_util = @import("../net_util.zig");

pub const Value = json_util.Value;

pub const SYNC_REFRESH_MARGIN_S: f64 = 60.0;
pub const ASYNC_REFRESH_MARGIN_S: f64 = 600.0;
pub const ASYNC_REFRESH_FAIL_COOLDOWN_S: i64 = 30;
pub const ASYNC_REFRESH_SUCCESS_COOLDOWN_S: i64 = 60;
pub const OAUTH_HTTP_TIMEOUT_MS: u32 = 20_000;
pub const MAX_CALLBACK_LINE_BYTES: usize = 8192;

pub const AsyncRefreshKind = enum {
    chatgpt,
    grok,
    codex,
    claude,
};

pub const TERMINAL_REFRESH_ERRORS = [_][]const u8{
    "invalid_grant",
    "invalid_refresh_token",
    "token_expired",
    "refresh_token_expired",
    "refresh_token_invalidated",
    "refresh_token_reused",
};

pub const AuthError = error{
    NeedLogin,
    AuthFailed,
    InvalidOAuthEndpoint,
    OAuthDisabled,
    OutOfMemory,
};

pub const GrokLoginError = AuthError || error{
    DeviceCodeExpired,
    LoginDenied,
};

pub const FormField = struct {
    key: []const u8,
    val: []const u8,
};

pub fn warnAuth(io: Io, context: []const u8, err: anyerror) void {
    var buf: [256]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(.stderr(), io, &buf);
    w.interface.print("hz warning: {s}: {s}\n", .{ context, @errorName(err) }) catch return;
    w.interface.flush() catch {};
}

pub fn isTerminalRefreshError(code: ?[]const u8) bool {
    const c = code orelse return false;
    for (TERMINAL_REFRESH_ERRORS) |item| {
        if (std.mem.eql(u8, c, item)) return true;
    }
    return false;
}

pub fn isGrokTerminalRefreshError(code: ?[]const u8) bool {
    if (isTerminalRefreshError(code)) return true;
    const c = code orelse return false;
    return std.mem.eql(u8, c, "invalid_client");
}

/// RFC 3986 percent-encoding (unreserved chars `A-Z a-z 0-9 - _ . ~` pass through;
/// all other bytes encoded as uppercase `%XX`). Safe for both query strings and
/// `application/x-www-form-urlencoded` bodies.
pub fn urlEncode(allocator: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, s.len);

    const hex_upper = "0123456789ABCDEF";
    for (s) |c| {
        if (isUnreserved(c)) {
            try out.append(allocator, c);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex_upper[c >> 4]);
            try out.append(allocator, hex_upper[c & 0x0F]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
}

pub fn urlDecode(allocator: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, s.len);

    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '+') {
            try out.append(allocator, ' ');
            i += 1;
        } else if (s[i] == '%' and i + 2 < s.len and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |byte| {
                try out.append(allocator, byte);
                i += 3;
                continue;
            } else |_| {
                try out.append(allocator, s[i]);
                i += 1;
            }
        } else {
            try out.append(allocator, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn encodeForm(allocator: Allocator, fields: []const FormField) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    for (fields, 0..) |f, idx| {
        if (idx > 0) try out.append(allocator, '&');
        const ek = try urlEncode(allocator, f.key);
        defer allocator.free(ek);
        const ev = try urlEncode(allocator, f.val);
        defer allocator.free(ev);
        try out.appendSlice(allocator, ek);
        try out.append(allocator, '=');
        try out.appendSlice(allocator, ev);
    }
    return out.toOwnedSlice(allocator);
}

pub fn stringifyObject(aa: Allocator, fields: []const FormField) ![]u8 {
    var obj: json_util.ObjectMap = .empty;
    for (fields) |f| try json_util.putString(aa, &obj, f.key, f.val);
    return json_util.stringify(aa, Value{ .object = obj });
}

pub fn decodeJwtPayloadLeaky(aa: Allocator, jwt: []const u8) AuthError!Value {
    var parts = std.mem.splitScalar(u8, jwt, '.');
    const hdr_part = parts.next() orelse return error.AuthFailed;
    const payload_part = parts.next() orelse return error.AuthFailed;
    _ = parts.next() orelse return error.AuthFailed;
    if (parts.next() != null) return error.AuthFailed;
    if (hdr_part.len == 0 or payload_part.len == 0) return error.AuthFailed;

    const payload_clean = std.mem.trimEnd(u8, payload_part, "=");
    const dec_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload_clean) catch return error.AuthFailed;
    const decoded = try aa.alloc(u8, dec_len);
    std.base64.url_safe_no_pad.Decoder.decode(decoded, payload_clean) catch return error.AuthFailed;

    const claims = json_util.parseLeaky(aa, decoded) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    if (claims != .object) return error.AuthFailed;
    return claims;
}

pub fn extractJwtEmailLeaky(aa: Allocator, jwt: []const u8) Allocator.Error!?[]const u8 {
    const claims = decodeJwtPayloadLeaky(aa, jwt) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (json_util.getString(claims, "email")) |em| {
        if (em.len > 0) return em;
    }
    return null;
}

pub fn jwtExpUnix(aa: Allocator, jwt: []const u8) ?f64 {
    const claims = decodeJwtPayloadLeaky(aa, jwt) catch return null;
    const exp = json_util.getFloat(claims, "exp") orelse return null;
    if (!std.math.isFinite(exp) or exp <= 0.0) return null;
    return exp;
}

pub fn jwtChatGptAccountId(aa: Allocator, jwt: []const u8) ?[]const u8 {
    const claims = decodeJwtPayloadLeaky(aa, jwt) catch return null;
    const auth_val = claims.object.get("https://api.openai.com/auth") orelse return null;
    if (auth_val != .object) return null;
    const acct = json_util.getString(auth_val, "chatgpt_account_id") orelse return null;
    if (acct.len == 0) return null;
    return acct;
}

pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

pub fn pkceMatches(verifier: []const u8, challenge: []const u8) bool {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    const enc_len = comptime std.base64.url_safe_no_pad.Encoder.calcSize(32);
    var buf: [enc_len]u8 = undefined;
    const got = std.base64.url_safe_no_pad.Encoder.encode(&buf, &digest);
    return constantTimeEql(got, challenge);
}

pub fn formatIsoUtc(aa: Allocator, now_s: f64) ![]u8 {
    const epoch_s: u64 = if (now_s > 0.0 and std.math.isFinite(now_s) and now_s < 9.0e18) @intFromFloat(now_s) else 0;
    const d = store.epochToYmdHms(epoch_s);
    return std.fmt.allocPrint(aa, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        d.year, d.month, d.day, d.hour, d.min, d.sec,
    });
}

pub fn readCallbackLine(aa: Allocator, io: Io, f: Io.File) AuthError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var ch: [1]u8 = undefined;
    var cr_count: usize = 0;
    while (true) {
        const n = store.readStreamingChunk(io, f, &ch) catch return error.AuthFailed;
        if (n == 0 or ch[0] == '\n') break;
        if (ch[0] == '\r') {
            cr_count += 1;
            if (cr_count > MAX_CALLBACK_LINE_BYTES) return error.AuthFailed;
            continue;
        }
        if (out.items.len >= MAX_CALLBACK_LINE_BYTES) return error.AuthFailed;
        try out.append(aa, ch[0]);
    }
    return out.items;
}

pub fn isValidIssuerUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return false;
    var host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const host = if (uri.host) |h| (h.toRaw(&host_buf) catch return false) else return false;
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http") and net_util.isLoopbackHost(host)) return true;
    return false;
}

/// Strictly pins `https://chatgpt.com/backend-api/codex` (default port 443, exact path prefix,
/// no userinfo/query/fragment/percent-encoded traversal).
pub fn isStrictCodexEndpoint(api_base: []const u8) bool {
    return core.providers.responses.isCodexEndpoint(api_base);
}

/// Strictly pins `https://api.anthropic.com` (empty path or `/`, default port 443,
/// no userinfo/query/fragment/percent-encoding). Empty `api_base` is treated as the default.
pub fn isExactAnthropicApiBase(api_base: []const u8) bool {
    if (api_base.len == 0) return true;
    var host_buf: [256]u8 = undefined;
    const host = core.errors.strictHttpsHost(api_base, &host_buf) orelse return false;
    if (!std.ascii.eqlIgnoreCase(host, "api.anthropic.com")) return false;
    const uri = std.Uri.parse(api_base) catch return false;
    const path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| blk: {
            if (std.mem.indexOfScalar(u8, s, '%') != null) return false;
            break :blk s;
        },
    };
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return trimmed.len == 0;
}

/// Strictly pins `https://api.openai.com/v1` (trimmed of trailing `/`, default port 443,
/// no userinfo/query/fragment/percent-encoding).
pub fn isExactOpenAiApiBase(api_base: []const u8) bool {
    var host_buf: [256]u8 = undefined;
    const host = core.errors.strictHttpsHost(api_base, &host_buf) orelse return false;
    if (!std.ascii.eqlIgnoreCase(host, "api.openai.com")) return false;
    const uri = std.Uri.parse(api_base) catch return false;
    const path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| blk: {
            if (std.mem.indexOfScalar(u8, s, '%') != null) return false;
            break :blk s;
        },
    };
    return std.mem.eql(u8, std.mem.trimEnd(u8, path, "/"), "/v1");
}

fn hasCleanUriPath(uri: std.Uri) bool {
    const path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| blk: {
            if (std.mem.indexOfScalar(u8, s, '%') != null) return false;
            break :blk s;
        },
    };
    var segs = std.mem.splitScalar(u8, path, '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

/// Validates an `api_base` target for explicit `--auth chatgpt` / `--auth grok` / `--auth codex` / `--auth claude`:
/// permits only the corresponding official `https://` origin (default port 443, no userinfo/query/fragment)
/// or a loopback address for local test mocks.
pub fn isAllowedExplicitOAuthBase(api_base: []const u8, kind: AsyncRefreshKind) bool {
    if (api_base.len == 0) return true;
    const uri = std.Uri.parse(api_base) catch return false;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return false;
    var host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const host = if (uri.host) |h| (h.toRaw(&host_buf) catch return false) else return false;
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        return net_util.isLoopbackHost(host);
    }
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    if (net_util.isLoopbackHost(host)) return true;
    if (uri.port) |p| if (p != 443) return false;
    return switch (kind) {
        .grok => core.providers.responses.isXaiEndpoint(api_base) and hasCleanUriPath(uri),
        .chatgpt => isExactOpenAiApiBase(api_base),
        .codex => isStrictCodexEndpoint(api_base) or isExactOpenAiApiBase(api_base),
        .claude => isExactAnthropicApiBase(api_base) and hasCleanUriPath(uri),
    };
}

fn uriPortDefault(uri: std.Uri) u16 {
    return uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
}

/// Validates that a discovered `revocation_endpoint` matches the auth issuer origin and uses
/// `https://` (allowing `http://` only when BOTH issuer and endpoint target the exact same loopback origin).
pub fn isValidRevocationEndpoint(auth_base: []const u8, rev_ep: []const u8) bool {
    const base_uri = std.Uri.parse(auth_base) catch return false;
    const rev_uri = std.Uri.parse(rev_ep) catch return false;
    if (!std.ascii.eqlIgnoreCase(base_uri.scheme, rev_uri.scheme)) return false;

    var base_host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    var rev_host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const base_host = if (base_uri.host) |h| (h.toRaw(&base_host_buf) catch return false) else return false;
    const rev_host = if (rev_uri.host) |h| (h.toRaw(&rev_host_buf) catch return false) else return false;
    if (base_host.len == 0 or !std.ascii.eqlIgnoreCase(base_host, rev_host)) return false;
    if (uriPortDefault(base_uri) != uriPortDefault(rev_uri)) return false;

    if (std.ascii.eqlIgnoreCase(rev_uri.scheme, "https")) return true;
    if (std.ascii.eqlIgnoreCase(rev_uri.scheme, "http") and net_util.isLoopbackHost(rev_host)) return true;
    return false;
}

pub fn ensureChildObjectPtr(aa: Allocator, parent: *json_util.ObjectMap, key: []const u8) !*json_util.ObjectMap {
    if (parent.getPtr(key)) |existing| {
        if (existing.* != .object) existing.* = .{ .object = .empty };
        return &existing.object;
    }
    const k = try aa.dupe(u8, key);
    try parent.put(aa, k, .{ .object = .empty });
    return &parent.getPtr(k).?.object;
}

pub fn clearTokens(acct: *json_util.ObjectMap) void {
    _ = acct.orderedRemove("access_token");
    _ = acct.orderedRemove("refresh_token");
    _ = acct.orderedRemove("id_token");
    _ = acct.orderedRemove("expires_at");
}
