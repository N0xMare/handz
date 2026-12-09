const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const pmod = core.providers.mod;

const store = @import("store.zig");
const http = @import("http.zig");
const net_util = @import("net_util.zig");

pub const Value = json_util.Value;

pub const AGENT_NAME = "handz";
pub const DYNAMIC_CLIENT_ID = "dynamic_agent_client";
pub const RESOURCE = "https://api.openai.com/v1";
pub const PLAN_SCOPE = "chatgpt.tokens.use.direct";
pub const SCOPE = "openid profile email offline_access resource.invoke " ++ PLAN_SCOPE;
pub const CALLBACK_PATH = "/auth/callback";
pub const DEFAULT_PORT: u16 = 1455;
pub const USAGE_URL = "https://chatgpt.com/settings/usage";
pub const SYNC_REFRESH_MARGIN_S: f64 = 60.0;
pub const ASYNC_REFRESH_MARGIN_S: f64 = 600.0;
pub const ASYNC_REFRESH_FAIL_COOLDOWN_S: i64 = 30;
pub const ASYNC_REFRESH_SUCCESS_COOLDOWN_S: i64 = 60;
pub const OAUTH_HTTP_TIMEOUT_MS: u32 = 20_000;
pub const CALLBACK_READ_TIMEOUT_MS: u32 = 5_000;

pub const GROK_ISSUER = "https://auth.x.ai";
pub const GROK_CLIENT_ID = "b1a00492-073a-47ea-816f-4c329264a828";
pub const GROK_SCOPE = "openid profile email offline_access grok-cli:access api:access conversations:read conversations:write workspaces:read workspaces:write";
pub const GROK_PROXY_API_BASE = "https://cli-chat-proxy.grok.com/v1";
pub const GROK_API_BASE = "https://api.x.ai/v1";
pub const GROK_DEVICE_GRANT_TYPE = "urn:ietf:params:oauth:grant-type:device_code";

const AsyncRefreshKind = enum {
    chatgpt,
    grok,
};

const AsyncRefreshState = struct {
    mutex: Io.Mutex = .init,
    thread: ?std.Thread = null,
    inflight: std.atomic.Value(bool) = .init(false),
    last_fail_s: std.atomic.Value(i64) = .init(0),
    last_fail_home: std.atomic.Value(u64) = .init(0),
    last_success_s: std.atomic.Value(i64) = .init(0),
    last_success_home: std.atomic.Value(u64) = .init(0),
};

var chatgpt_async_refresh: AsyncRefreshState = .{};
var grok_async_refresh: AsyncRefreshState = .{};
var host_id_mutex: Io.Mutex = .init;

fn asyncRefreshState(kind: AsyncRefreshKind) *AsyncRefreshState {
    return switch (kind) {
        .chatgpt => &chatgpt_async_refresh,
        .grok => &grok_async_refresh,
    };
}

fn hashHomePath(home: []const u8) u64 {
    const h = std.hash.Wyhash.hash(0, std.mem.trimEnd(u8, home, "/"));
    return if (h == 0) 1 else h;
}

pub fn isAsyncRefreshInflight() bool {
    return chatgpt_async_refresh.inflight.load(.acquire) or
        grok_async_refresh.inflight.load(.acquire);
}

/// Joins any in-flight or completed background OAuth refresh worker threads.
pub fn waitForAsyncRefresh() void {
    if (comptime builtin.single_threaded or !build_options.enable_oauth) return;
    const io = Io.Threaded.global_single_threaded.io();
    const states = [_]*AsyncRefreshState{ &chatgpt_async_refresh, &grok_async_refresh };
    for (states) |state| {
        state.mutex.lockUncancelable(io);
        const th = state.thread;
        state.thread = null;
        state.mutex.unlock(io);
        if (th) |t| t.join();
    }
}

fn warnAuth(io: Io, context: []const u8, err: anyerror) void {
    var buf: [256]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.print("hz warning: {s}: {s}\n", .{ context, @errorName(err) }) catch return;
    w.interface.flush() catch {};
}

const AsyncRefreshCtx = struct {
    kind: AsyncRefreshKind,
    home: []u8,
    auth_base: ?[]u8 = null,
    grok_client_version: ?[]u8 = null,
    proxy_vars: std.ArrayList(EnvCopy) = .empty,

    const EnvCopy = struct {
        key: []u8,
        val: []u8,
    };

    fn deinit(self: *AsyncRefreshCtx, alloc: Allocator) void {
        alloc.free(self.home);
        if (self.auth_base) |b| alloc.free(b);
        if (self.grok_client_version) |v| alloc.free(v);
        for (self.proxy_vars.items) |kv| {
            alloc.free(kv.key);
            alloc.free(kv.val);
        }
        self.proxy_vars.deinit(alloc);
        alloc.destroy(self);
    }
};

fn asyncRefreshWorker(ctx: *AsyncRefreshCtx) void {
    const alloc = std.heap.smp_allocator;
    var threaded: Io.Threaded = .init(alloc, .{ .environ = .empty });
    const io = threaded.io();
    const state = asyncRefreshState(ctx.kind);
    const home_hash = hashHomePath(ctx.home);
    var succeeded = false;
    defer {
        const now_s: i64 = @divFloor(store.nowMs(io), 1000);
        const stamped: i64 = if (now_s > 0) now_s else 1;
        if (succeeded) {
            state.last_fail_s.store(0, .release);
            state.last_fail_home.store(0, .release);
            state.last_success_home.store(home_hash, .release);
            state.last_success_s.store(stamped, .release);
        } else {
            state.last_fail_home.store(home_hash, .release);
            state.last_fail_s.store(stamped, .release);
        }
        threaded.deinit();
        ctx.deinit(alloc);
        state.inflight.store(false, .release);
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    if (ctx.auth_base) |base| {
        const key = if (ctx.kind == .grok) "HANDZ_GROK_AUTH_ISSUER" else "HANDZ_AUTH_BASE";
        env_map.put(key, base) catch return;
    }
    if (ctx.grok_client_version) |ver| {
        env_map.put("HANDZ_GROK_CLIENT_VERSION", ver) catch return;
    }
    for (ctx.proxy_vars.items) |kv| {
        env_map.put(kv.key, kv.val) catch return;
    }

    const bg_store = AuthStore.init(alloc, io, ctx.home, &env_map);
    switch (ctx.kind) {
        .chatgpt => if (comptime build_options.enable_chatgpt_oauth) {
            if (bg_store.refreshLocked(false, ASYNC_REFRESH_MARGIN_S, null)) |tok| {
                alloc.free(tok);
                succeeded = true;
            } else |_| {}
        },
        .grok => if (comptime build_options.enable_grok_oauth) {
            if (bg_store.refreshGrokLocked(false, ASYNC_REFRESH_MARGIN_S, null)) |tok| {
                alloc.free(tok);
                succeeded = true;
            } else |_| {}
        },
    }
}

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

pub const AccountSummary = struct {
    subject: []u8,
    email: ?[]u8,
    plan_usage: bool,
    expires_at: f64,
    has_refresh: bool,

    pub fn deinit(self: *AccountSummary, allocator: Allocator) void {
        allocator.free(self.subject);
        if (self.email) |e| allocator.free(e);
        self.subject = &.{};
        self.email = null;
    }
};

pub const GrokAccountStatus = struct {
    email: ?[]u8,
    issuer: []u8,
    expires_at: f64,
    expired: bool,
    has_refresh: bool,

    pub fn deinit(self: *GrokAccountStatus, allocator: Allocator) void {
        if (self.email) |e| allocator.free(e);
        allocator.free(self.issuer);
        self.email = null;
        self.issuer = &.{};
    }
};

pub const GrokLoginResult = struct {
    email: ?[]u8,
    issuer: []u8,
    expires_at: f64,

    pub fn deinit(self: *GrokLoginResult, allocator: Allocator) void {
        if (self.email) |e| allocator.free(e);
        allocator.free(self.issuer);
        self.email = null;
        self.issuer = &.{};
    }
};

pub const ResolvedCreds = struct {
    token: ?[]u8,
    auth_kind: []const u8,
    is_chatgpt_plan: bool,
    is_grok_plan: bool = false,
    effective_api_base: ?[]const u8 = null,

    pub fn deinit(self: *ResolvedCreds, allocator: Allocator) void {
        if (self.token) |t| allocator.free(t);
        self.token = null;
    }
};

pub const LoginOptions = struct {
    port: u16 = DEFAULT_PORT,
    new_account: bool = false,
    no_browser: bool = false,
    timeout_s: u32 = 600,
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?*const fn (ctx: ?*anyopaque, msg: []const u8) void = null,
};

pub const LoginResult = struct {
    subject: []u8,
    email: ?[]u8,
    plan_usage: bool,
    first_sign_in: bool,

    pub fn deinit(self: *LoginResult, allocator: Allocator) void {
        allocator.free(self.subject);
        if (self.email) |e| allocator.free(e);
        self.subject = &.{};
        self.email = null;
    }
};

pub const IdTokenClaims = struct {
    sub: []u8,
    email: ?[]u8,

    pub fn deinit(self: *IdTokenClaims, allocator: Allocator) void {
        allocator.free(self.sub);
        if (self.email) |e| allocator.free(e);
        self.sub = &.{};
        self.email = null;
    }
};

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

fn urlDecode(allocator: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, s.len);

    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '+') {
            try out.append(allocator, ' ');
            i += 1;
        } else if (s[i] == '%' and i + 2 < s.len) {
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

const FormField = struct {
    key: []const u8,
    val: []const u8,
};

fn encodeForm(allocator: Allocator, fields: []const FormField) ![]u8 {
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

fn decodeJwtPayloadLeaky(aa: Allocator, jwt: []const u8) AuthError!Value {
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

fn extractJwtEmailLeaky(aa: Allocator, jwt: []const u8) Allocator.Error!?[]const u8 {
    const claims = decodeJwtPayloadLeaky(aa, jwt) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (json_util.getString(claims, "email")) |em| {
        if (em.len > 0) return em;
    }
    return null;
}

/// Validates an OpenID Connect ID token's claims (`iss`, `aud`, `exp`, `nonce`, `sub`)
/// per OIDC Core 3.1.3.7 over a direct TLS token response with a 60-second clock-skew allowance.
pub fn checkIdToken(
    allocator: Allocator,
    id_token: []const u8,
    expected_iss: []const u8,
    expected_aud: []const u8,
    expected_nonce: []const u8,
    now_s: f64,
) AuthError!IdTokenClaims {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const claims = try decodeJwtPayloadLeaky(aa, id_token);

    const iss = json_util.getString(claims, "iss") orelse return error.AuthFailed;
    if (!std.mem.eql(u8, iss, expected_iss)) return error.AuthFailed;

    const aud_val = claims.object.get("aud") orelse return error.AuthFailed;
    const aud_ok = switch (aud_val) {
        .string => |s| std.mem.eql(u8, s, expected_aud),
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (item == .string and std.mem.eql(u8, item.string, expected_aud)) {
                    break :blk true;
                }
            }
            break :blk false;
        },
        else => false,
    };
    if (!aud_ok) return error.AuthFailed;

    const exp = json_util.getFloat(claims, "exp") orelse 0.0;
    if (!std.math.isFinite(exp) or exp < now_s - 60.0) return error.AuthFailed;

    const nonce = json_util.getString(claims, "nonce") orelse return error.AuthFailed;
    if (!std.mem.eql(u8, nonce, expected_nonce)) return error.AuthFailed;

    const sub = json_util.getString(claims, "sub") orelse return error.AuthFailed;
    if (sub.len == 0) return error.AuthFailed;

    const sub_dup = try allocator.dupe(u8, sub);
    errdefer allocator.free(sub_dup);

    const email_dup: ?[]u8 = if (json_util.getString(claims, "email")) |em|
        (if (em.len > 0) try allocator.dupe(u8, em) else null)
    else
        null;

    return .{
        .sub = sub_dup,
        .email = email_dup,
    };
}

pub const AuthStore = struct {
    allocator: Allocator,
    io: Io,
    home: []const u8,
    environ_map: ?*const std.process.Environ.Map,

    pub fn init(
        allocator: Allocator,
        io: Io,
        home: []const u8,
        environ_map: ?*const std.process.Environ.Map,
    ) AuthStore {
        return .{
            .allocator = allocator,
            .io = io,
            .home = home,
            .environ_map = environ_map,
        };
    }

    pub fn authBase(self: AuthStore) []const u8 {
        if (self.environ_map) |em| {
            if (em.get("HANDZ_AUTH_BASE")) |v| {
                const trimmed = std.mem.trimEnd(u8, v, "/");
                if (trimmed.len > 0) return trimmed;
            }
        }
        return "https://auth.openai.com";
    }

    pub fn grokIssuer(self: AuthStore) []const u8 {
        if (self.environ_map) |em| {
            if (em.get("HANDZ_GROK_AUTH_ISSUER")) |v| {
                const trimmed = std.mem.trimEnd(u8, v, "/");
                if (trimmed.len > 0) return trimmed;
            }
        }
        return GROK_ISSUER;
    }

    fn effectiveGrokIssuer(self: AuthStore, grok_val: Value) []const u8 {
        if (self.environ_map) |em| {
            if (em.get("HANDZ_GROK_AUTH_ISSUER")) |v| {
                const trimmed = std.mem.trimEnd(u8, v, "/");
                if (trimmed.len > 0 and isValidIssuerUrl(trimmed)) return trimmed;
            }
        }
        if (json_util.getString(grok_val, "issuer")) |iss| {
            const trimmed = std.mem.trimEnd(u8, iss, "/");
            if (trimmed.len > 0 and isValidIssuerUrl(trimmed)) return trimmed;
        }
        return GROK_ISSUER;
    }

    fn grokClientVersion(self: AuthStore) []const u8 {
        if (self.environ_map) |em| {
            if (em.get("HANDZ_GROK_CLIENT_VERSION")) |v| {
                const trimmed = std.mem.trim(u8, v, " \t\r\n");
                if (trimmed.len > 0) return trimmed;
            }
        }
        return core.providers.responses.GROK_DEFAULT_CLIENT_VERSION;
    }

    fn grokPollOverrideMs(self: AuthStore) ?u64 {
        const em = self.environ_map orelse return null;
        const raw = em.get("HANDZ_GROK_POLL_MS") orelse return null;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return null;
        return std.fmt.parseInt(u64, trimmed, 10) catch null;
    }

    fn postGrokForm(self: AuthStore, url: []const u8, form_body: []const u8) !http.HttpResponse {
        const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
        const hdrs = [_]http.RawHeader{
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "x-grok-client-version", .value = self.grokClientVersion() },
        };
        return transport.request(.POST, url, .{
            .headers = &hdrs,
            .body = form_body,
            .socket_timeout_ms = OAUTH_HTTP_TIMEOUT_MS,
        });
    }

    pub fn authPath(self: AuthStore, allocator: Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/auth.json", .{std.mem.trimEnd(u8, self.home, "/")});
    }

    fn lockPath(self: AuthStore, allocator: Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/auth.lock", .{std.mem.trimEnd(u8, self.home, "/")});
    }

    fn hostIdPath(self: AuthStore, allocator: Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/host_id", .{std.mem.trimEnd(u8, self.home, "/")});
    }

    fn nowSec(self: AuthStore) f64 {
        return @as(f64, @floatFromInt(store.nowMs(self.io))) / 1000.0;
    }

    /// Opaque, stable, per-install ID (`urn:uuid:<uuid36>`), persisted atomically mode `0600` in `<home>/host_id`.
    /// Serializes fresh initialization with an in-process mutex + `<home>/auth.lock` double-check.
    pub fn hostId(self: AuthStore) ![]u8 {
        const path = try self.hostIdPath(self.allocator);
        defer self.allocator.free(path);

        if (try self.readExistingHostId(path)) |existing| {
            return existing;
        }

        host_id_mutex.lockUncancelable(self.io);
        defer host_id_mutex.unlock(self.io);

        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = try store.FileLock.acquire(self.io, lp);
        defer lk.release();

        if (try self.readExistingHostId(path)) |existing| {
            return existing;
        }

        const hex32 = store.generateUuidHex32(self.io);
        const uuid36 = json_util.formatUuid36(&hex32);
        const value = try std.fmt.allocPrint(self.allocator, "urn:uuid:{s}", .{&uuid36});
        errdefer self.allocator.free(value);

        const with_nl = try std.fmt.allocPrint(self.allocator, "{s}\n", .{value});
        defer self.allocator.free(with_nl);

        try store.writeFileAtomicSync(self.allocator, self.io, path, with_nl, true, .full);
        return value;
    }

    fn readExistingHostId(self: AuthStore, path: []const u8) !?[]u8 {
        if (store.readFileAllocAuto(self.allocator, self.io, path, 4096)) |raw| {
            defer self.allocator.free(raw);
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (std.mem.startsWith(u8, trimmed, "urn:uuid:") and trimmed.len > "urn:uuid:".len) {
                return try self.allocator.dupe(u8, trimmed);
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
        return null;
    }

    fn loadAuthObjLeaky(self: AuthStore, aa: Allocator) !json_util.ObjectMap {
        const path = try self.authPath(aa);
        var root: json_util.ObjectMap = .empty;

        if (store.readFileAllocAuto(aa, self.io, path, 4 * 1024 * 1024)) |raw| {
            const parsed = try json_util.parseLeaky(aa, raw);
            if (parsed == .object) {
                root = parsed.object;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }

        if (root.get("active") == null) {
            try json_util.putValue(aa, &root, "active", .null);
        }
        if (root.getPtr("accounts")) |ap| {
            if (ap.* != .object) ap.* = .{ .object = .empty };
        } else {
            try json_util.putValue(aa, &root, "accounts", .{ .object = .empty });
        }
        return root;
    }

    fn saveAuthObj(self: AuthStore, aa: Allocator, root: json_util.ObjectMap) !void {
        const path = try self.authPath(aa);
        const encoded = try json_util.stringifyPretty(aa, Value{ .object = root });
        const with_nl = try std.fmt.allocPrint(aa, "{s}\n", .{encoded});
        try store.writeFileAtomicSync(self.allocator, self.io, path, with_nl, true, .full);
    }

    fn getActiveAccount(root: json_util.ObjectMap) ?Value {
        const active_val = root.get("active") orelse return null;
        if (active_val != .string or active_val.string.len == 0) return null;
        const accounts_val = root.get("accounts") orelse return null;
        if (accounts_val != .object) return null;
        const acct = accounts_val.object.get(active_val.string) orelse return null;
        if (acct != .object) return null;
        return acct;
    }

    fn getActiveAccountPtr(root: *json_util.ObjectMap) ?*json_util.ObjectMap {
        const active_val = root.get("active") orelse return null;
        if (active_val != .string or active_val.string.len == 0) return null;
        const active_key = active_val.string;
        const accounts_val = root.getPtr("accounts") orelse return null;
        if (accounts_val.* != .object) return null;
        const acct_ptr = accounts_val.object.getPtr(active_key) orelse return null;
        if (acct_ptr.* != .object) return null;
        return &acct_ptr.object;
    }

    fn getGrokObject(root: json_util.ObjectMap) ?Value {
        const v = root.get("grok") orelse return null;
        if (v != .object) return null;
        return v;
    }

    fn getGrokObjectPtr(root: *json_util.ObjectMap) ?*json_util.ObjectMap {
        const v = root.getPtr("grok") orelse return null;
        if (v.* != .object) return null;
        return &v.object;
    }

    pub fn hasGrokLogin(self: AuthStore) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.loadAuthObjLeaky(arena.allocator()) catch return false;
        const grok = getGrokObject(root) orelse return false;
        if (json_util.getString(grok, "refresh_token")) |rt| {
            if (rt.len > 0) return true;
        }
        if (json_util.getString(grok, "access_token")) |at| {
            const exp = json_util.getFloat(grok, "expires_at") orelse 0.0;
            if (at.len > 0 and exp > self.nowSec()) return true;
        }
        return false;
    }

    pub fn grokStatus(self: AuthStore) !?GrokAccountStatus {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const root = self.loadAuthObjLeaky(aa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const grok = getGrokObject(root) orelse return null;
        const at = json_util.getString(grok, "access_token") orelse "";
        const rt = json_util.getString(grok, "refresh_token") orelse "";
        if (at.len == 0 and rt.len == 0) return null;

        const iss_str = if (json_util.getString(grok, "issuer")) |iss|
            (if (iss.len > 0) iss else GROK_ISSUER)
        else
            GROK_ISSUER;
        const iss_dup = try self.allocator.dupe(u8, iss_str);
        errdefer self.allocator.free(iss_dup);

        const email_dup: ?[]u8 = if (json_util.getString(grok, "email")) |em|
            (if (em.len > 0) try self.allocator.dupe(u8, em) else null)
        else
            null;
        errdefer if (email_dup) |e| self.allocator.free(e);

        const expires_at = json_util.getFloat(grok, "expires_at") orelse 0.0;
        return .{
            .email = email_dup,
            .issuer = iss_dup,
            .expires_at = expires_at,
            .expired = expires_at <= self.nowSec(),
            .has_refresh = rt.len > 0,
        };
    }

    /// Removes isolated `"grok"` credentials from `~/.handz/auth.json` under `<home>/auth.lock`.
    /// Returns `true` if a Grok login existed and was removed, `false` if already signed out,
    /// and propagates unreadable/corrupt `auth.json` errors truthfully.
    pub fn logoutGrok(self: AuthStore) !bool {
        {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const root = try self.loadAuthObjLeaky(arena.allocator());
            if (root.get("grok") == null) return false;
        }

        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = try store.FileLock.acquire(self.io, lp);
        defer lk.release();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var root = try self.loadAuthObjLeaky(aa);
        if (!root.orderedRemove("grok")) return false;
        try self.saveAuthObj(aa, root);
        return true;
    }

    pub fn hasChatGptLogin(self: AuthStore) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.loadAuthObjLeaky(arena.allocator()) catch return false;
        const acct = getActiveAccount(root) orelse return false;
        const rt = json_util.getString(acct, "refresh_token") orelse return false;
        const plan = json_util.getBool(acct, "plan_usage") orelse false;
        return rt.len > 0 and plan;
    }

    pub fn activeAccountSummary(self: AuthStore) !?AccountSummary {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const root = self.loadAuthObjLeaky(aa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const active_val = root.get("active") orelse return null;
        if (active_val != .string or active_val.string.len == 0) return null;
        const acct = getActiveAccount(root) orelse return null;

        const subj_str = json_util.getString(acct, "subject") orelse active_val.string;
        const subj_dup = try self.allocator.dupe(u8, subj_str);
        errdefer self.allocator.free(subj_dup);

        const email_dup: ?[]u8 = if (json_util.getString(acct, "email")) |em|
            (if (em.len > 0) try self.allocator.dupe(u8, em) else null)
        else
            null;

        const rt = json_util.getString(acct, "refresh_token") orelse "";
        return .{
            .subject = subj_dup,
            .email = email_dup,
            .plan_usage = json_util.getBool(acct, "plan_usage") orelse false,
            .expires_at = json_util.getFloat(acct, "expires_at") orelse 0.0,
            .has_refresh = rt.len > 0,
        };
    }

    pub fn getSavedApiKey(self: AuthStore, env_name: []const u8) !?[]u8 {
        if (env_name.len == 0) return null;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.loadAuthObjLeaky(arena.allocator()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const keys_val = root.get("api_keys") orelse return null;
        if (keys_val != .object) return null;
        const val = keys_val.object.get(env_name) orelse return null;
        if (val != .string or val.string.len == 0) return null;
        return try self.allocator.dupe(u8, val.string);
    }

    pub fn listSavedApiKeyNames(self: AuthStore) ![][]u8 {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.loadAuthObjLeaky(arena.allocator()) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try self.allocator.alloc([]u8, 0),
        };
        const keys_val = root.get("api_keys") orelse return try self.allocator.alloc([]u8, 0);
        if (keys_val != .object) return try self.allocator.alloc([]u8, 0);

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |k| self.allocator.free(k);
            out.deinit(self.allocator);
        }

        var it = keys_val.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == .string and entry.value_ptr.string.len > 0) {
                try out.append(self.allocator, try self.allocator.dupe(u8, entry.key_ptr.*));
            }
        }

        std.sort.insertion([]u8, out.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        return out.toOwnedSlice(self.allocator);
    }

    /// Save an API key under `env_name`, or remove it when `value == null`.
    /// Serialized under `<home>/auth.lock` with atomic `0600` write.
    pub fn setApiKey(self: AuthStore, env_name: []const u8, value: ?[]const u8) !bool {
        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = try store.FileLock.acquire(self.io, lp);
        defer lk.release();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var root = try self.loadAuthObjLeaky(aa);
        const keys = try ensureChildObjectPtr(aa, &root, "api_keys");

        if (value) |v| {
            try json_util.putString(aa, keys, env_name, v);
        } else {
            if (!keys.orderedRemove(env_name)) {
                return false;
            }
        }

        try self.saveAuthObj(aa, root);
        return true;
    }

    /// Resolves an API key: environment variable first (if non-empty), else saved key in `auth.json`.
    pub fn resolveApiKey(self: AuthStore, env_name: ?[]const u8) !?[]u8 {
        const name = env_name orelse return null;
        if (name.len == 0) return null;
        if (self.environ_map) |em| {
            if (em.get(name)) |v| {
                if (v.len > 0) return try self.allocator.dupe(u8, v);
            }
        }
        return self.getSavedApiKey(name);
    }

    /// Determines whether a request should authenticate with the ChatGPT plan token:
    /// Only `.openai_responses` can use the ChatGPT plan token.
    /// Explicit `.chatgpt` returns true; `.api_key`/`.none` return false.
    /// `.auto` requires `api_base` to equal `https://api.openai.com/v1`, no custom `api_key_env`
    /// resolved, and an active ChatGPT plan login — so a gateway/local server NEVER receives
    /// the user's ChatGPT token.
    pub fn planSigns(
        self: AuthStore,
        provider: pmod.ProviderKind,
        auth_mode: harness.AuthMode,
        api_base: []const u8,
        api_key_env: ?[]const u8,
    ) bool {
        if (provider != .openai_responses) return false;
        if (auth_mode != .auto) {
            return auth_mode == .chatgpt and isAllowedExplicitOAuthBase(api_base, .chatgpt);
        }
        if (comptime !build_options.enable_chatgpt_oauth) return false;

        const default_base = pmod.ProviderKind.openai_responses.defaultApiBase();
        const effective_base = if (api_base.len > 0) api_base else default_base;
        if (!std.mem.eql(
            u8,
            std.mem.trimEnd(u8, effective_base, "/"),
            std.mem.trimEnd(u8, default_base, "/"),
        )) {
            return false;
        }

        if (api_key_env) |env| {
            const default_env = pmod.ProviderKind.openai_responses.defaultApiKeyEnv();
            if (env.len > 0 and !std.mem.eql(u8, env, default_env)) {
                if (self.resolveApiKey(env) catch null) |k| {
                    self.allocator.free(k);
                    return false;
                }
            }
        }

        return self.hasChatGptLogin();
    }

    /// Determines whether a request should authenticate with the Grok OAuth token:
    /// Only `.openai_responses` can use Grok OAuth. Explicit `.grok` returns true;
    /// `.auto` strictly confines host to `api.x.ai` or `cli-chat-proxy.grok.com`,
    /// respects custom non-`XAI_API_KEY` env overrides, and requires an active Grok login.
    pub fn grokPlanSigns(
        self: AuthStore,
        provider: pmod.ProviderKind,
        auth_mode: harness.AuthMode,
        api_base: []const u8,
        api_key_env: ?[]const u8,
    ) bool {
        if (provider != .openai_responses) return false;
        if (auth_mode != .auto) {
            return auth_mode == .grok and isAllowedExplicitOAuthBase(api_base, .grok);
        }
        if (comptime !build_options.enable_grok_oauth) return false;
        if (!core.providers.responses.isXaiEndpoint(api_base)) return false;

        if (api_key_env) |env| {
            if (env.len > 0 and !std.mem.eql(u8, env, "XAI_API_KEY")) {
                if (self.resolveApiKey(env) catch null) |k| {
                    self.allocator.free(k);
                    return false;
                }
            }
        }

        return self.hasGrokLogin();
    }

    /// Returns a valid ChatGPT access token for the active account with two-tier refresh:
    /// - TTL > `ASYNC_REFRESH_MARGIN_S` (600s): returns cached token immediately.
    /// - `SYNC_REFRESH_MARGIN_S` (60s) < TTL <= `ASYNC_REFRESH_MARGIN_S` (600s): returns cached
    ///   token immediately (`0 ms` stall) while kicking off a single-flight background refresh.
    /// - TTL <= `SYNC_REFRESH_MARGIN_S` (60s) or `force_refresh`: refreshes synchronously under `<home>/auth.lock`.
    /// Clears tokens and returns `error.NeedLogin` on terminal refresh errors.
    pub fn accessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
        if (comptime !build_options.enable_chatgpt_oauth) return error.OAuthDisabled;
        var seen_token: ?[]u8 = null;
        defer if (seen_token) |s| self.allocator.free(s);

        {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const root = self.loadAuthObjLeaky(arena.allocator()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.NeedLogin,
            };
            const acct = getActiveAccount(root) orelse return error.NeedLogin;
            const rt = json_util.getString(acct, "refresh_token") orelse return error.NeedLogin;
            if (rt.len == 0) return error.NeedLogin;

            const cur_tok = json_util.getString(acct, "access_token");
            const expires_at = json_util.getFloat(acct, "expires_at") orelse 0.0;
            const now_sec = self.nowSec();
            if (!force_refresh and cur_tok != null and cur_tok.?.len > 0 and expires_at - SYNC_REFRESH_MARGIN_S > now_sec) {
                if (expires_at - ASYNC_REFRESH_MARGIN_S <= now_sec) {
                    self.spawnAsyncRefresh(.chatgpt);
                }
                return try self.allocator.dupe(u8, cur_tok.?);
            }
            if (cur_tok) |t| {
                seen_token = try self.allocator.dupe(u8, t);
            }
        }

        return self.refreshLocked(force_refresh, SYNC_REFRESH_MARGIN_S, seen_token);
    }

    /// Returns a valid Grok OAuth access token with the same two-tier sync/async refresh design.
    pub fn grokAccessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
        if (comptime !build_options.enable_grok_oauth) return error.OAuthDisabled;
        var seen_token: ?[]u8 = null;
        defer if (seen_token) |s| self.allocator.free(s);

        {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const root = self.loadAuthObjLeaky(arena.allocator()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.NeedLogin,
            };
            const grok = getGrokObject(root) orelse return error.NeedLogin;
            const cur_tok = json_util.getString(grok, "access_token");
            const rt = json_util.getString(grok, "refresh_token");
            const expires_at = json_util.getFloat(grok, "expires_at") orelse 0.0;
            const now_sec = self.nowSec();
            if (!force_refresh and cur_tok != null and cur_tok.?.len > 0) {
                if (rt == null or rt.?.len == 0) {
                    if (expires_at > now_sec) return try self.allocator.dupe(u8, cur_tok.?);
                } else if (expires_at - SYNC_REFRESH_MARGIN_S > now_sec) {
                    if (expires_at - ASYNC_REFRESH_MARGIN_S <= now_sec) {
                        self.spawnAsyncRefresh(.grok);
                    }
                    return try self.allocator.dupe(u8, cur_tok.?);
                }
            }
            if (rt == null or rt.?.len == 0) return error.NeedLogin;
            if (cur_tok) |t| {
                seen_token = try self.allocator.dupe(u8, t);
            }
        }

        return self.refreshGrokLocked(force_refresh, SYNC_REFRESH_MARGIN_S, seen_token);
    }

    fn spawnAsyncRefresh(self: AuthStore, kind: AsyncRefreshKind) void {
        if (comptime builtin.single_threaded or !build_options.enable_oauth) return;
        const state = asyncRefreshState(kind);
        const now_s: i64 = @divFloor(store.nowMs(self.io), 1000);
        const home_hash = hashHomePath(self.home);
        const last_fail = state.last_fail_s.load(.acquire);
        if (last_fail > 0 and
            state.last_fail_home.load(.acquire) == home_hash and
            now_s >= last_fail and
            (now_s - last_fail) < ASYNC_REFRESH_FAIL_COOLDOWN_S)
        {
            return;
        }
        // Guard against refresh storms when an issuer mints short-TTL (<= 600s) access tokens.
        const last_ok = state.last_success_s.load(.acquire);
        if (last_ok > 0 and
            state.last_success_home.load(.acquire) == home_hash and
            now_s >= last_ok and
            (now_s - last_ok) < ASYNC_REFRESH_SUCCESS_COOLDOWN_S)
        {
            return;
        }
        if (state.inflight.load(.acquire)) return;
        state.mutex.lockUncancelable(self.io);
        defer state.mutex.unlock(self.io);
        if (state.inflight.load(.acquire)) return;
        if (state.thread) |prev| {
            state.thread = null;
            prev.join();
        }
        const alloc = std.heap.smp_allocator;
        const ctx = alloc.create(AsyncRefreshCtx) catch return;
        ctx.* = .{
            .kind = kind,
            .home = alloc.dupe(u8, self.home) catch {
                alloc.destroy(ctx);
                return;
            },
        };
        if (self.environ_map) |em| {
            const base_key = if (kind == .grok) "HANDZ_GROK_AUTH_ISSUER" else "HANDZ_AUTH_BASE";
            if (em.get(base_key)) |v| {
                const trimmed = std.mem.trimEnd(u8, v, "/");
                if (trimmed.len > 0) {
                    ctx.auth_base = alloc.dupe(u8, trimmed) catch {
                        ctx.deinit(alloc);
                        return;
                    };
                }
            }
            if (kind == .grok) {
                if (em.get("HANDZ_GROK_CLIENT_VERSION")) |v| {
                    const trimmed = std.mem.trim(u8, v, " \t\r\n");
                    if (trimmed.len > 0) {
                        ctx.grok_client_version = alloc.dupe(u8, trimmed) catch {
                            ctx.deinit(alloc);
                            return;
                        };
                    }
                }
            }
            const forwarded_keys = [_][]const u8{
                "HTTPS_PROXY",   "https_proxy",
                "HTTP_PROXY",    "http_proxy",
                "ALL_PROXY",     "all_proxy",
                "NO_PROXY",      "no_proxy",
                "SSL_CERT_FILE", "SSL_CERT_DIR",
            };
            for (forwarded_keys) |k| {
                if (em.get(k)) |v| {
                    if (v.len > 0) {
                        const kd = alloc.dupe(u8, k) catch continue;
                        const vd = alloc.dupe(u8, v) catch {
                            alloc.free(kd);
                            continue;
                        };
                        ctx.proxy_vars.append(alloc, .{ .key = kd, .val = vd }) catch {
                            alloc.free(kd);
                            alloc.free(vd);
                        };
                    }
                }
            }
        }

        state.inflight.store(true, .release);
        const th = std.Thread.spawn(.{}, asyncRefreshWorker, .{ctx}) catch {
            ctx.deinit(alloc);
            state.last_fail_home.store(home_hash, .release);
            state.last_fail_s.store(if (now_s > 0) now_s else 1, .release);
            state.inflight.store(false, .release);
            return;
        };
        state.thread = th;
    }

    fn persistRefreshedAuth(self: AuthStore, aa: Allocator, root: json_util.ObjectMap) AuthError!void {
        self.saveAuthObj(aa, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                warnAuth(self.io, "failed to persist refreshed auth.json; retrying once", err);
                self.saveAuthObj(aa, root) catch |retry_err| switch (retry_err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        warnAuth(self.io, "failed to persist refreshed auth.json after retry; using in-memory token", retry_err);
                    },
                };
            },
        };
    }

    fn refreshLocked(self: AuthStore, force_refresh: bool, margin_s: f64, seen_token: ?[]const u8) AuthError![]u8 {
        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = store.FileLock.acquire(self.io, lp) catch return error.AuthFailed;
        defer lk.release();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var root = self.loadAuthObjLeaky(aa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NeedLogin,
        };
        const acct_ptr = getActiveAccountPtr(&root) orelse return error.NeedLogin;
        const acct_val = Value{ .object = acct_ptr.* };
        const rt = json_util.getString(acct_val, "refresh_token") orelse return error.NeedLogin;
        if (rt.len == 0) return error.NeedLogin;

        const cur_tok = json_util.getString(acct_val, "access_token");
        const expires_at = json_util.getFloat(acct_val, "expires_at") orelse 0.0;
        const fresh = expires_at - margin_s > self.nowSec();
        const token_changed = if (seen_token) |s|
            (if (cur_tok) |c| !std.mem.eql(u8, s, c) else true)
        else
            (cur_tok != null and cur_tok.?.len > 0);

        if (fresh and cur_tok != null and cur_tok.?.len > 0 and (!force_refresh or token_changed)) {
            return try self.allocator.dupe(u8, cur_tok.?);
        }

        const client_id = json_util.getString(acct_val, "client_id") orelse return error.NeedLogin;
        if (client_id.len == 0) return error.NeedLogin;

        const form_body = try encodeForm(aa, &.{
            .{ .key = "grant_type", .val = "refresh_token" },
            .{ .key = "client_id", .val = client_id },
            .{ .key = "refresh_token", .val = rt },
            .{ .key = "resource", .val = RESOURCE },
        });
        const token_url = try std.fmt.allocPrint(aa, "{s}/api/accounts/oauth/token", .{self.authBase()});

        const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
        var resp = transport.postFormWithTimeout(token_url, form_body, &.{}, null, OAUTH_HTTP_TIMEOUT_MS) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        defer resp.deinit(self.allocator);

        if (resp.status < 200 or resp.status >= 300) {
            const code = try core.errors.extractErrorCode(aa, resp.body);
            if (isTerminalRefreshError(code)) {
                clearTokens(acct_ptr);
                self.saveAuthObj(aa, root) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.AuthFailed,
                };
                return error.NeedLogin;
            }
            return error.AuthFailed;
        }

        const token_val = json_util.parseLeaky(aa, resp.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        _ = try applyTokenResponse(aa, acct_ptr, token_val, self.nowSec());
        try self.persistRefreshedAuth(aa, root);

        const updated_tok = json_util.getString(Value{ .object = acct_ptr.* }, "access_token") orelse return error.AuthFailed;
        return try self.allocator.dupe(u8, updated_tok);
    }

    fn refreshGrokLocked(self: AuthStore, force_refresh: bool, margin_s: f64, seen_token: ?[]const u8) AuthError![]u8 {
        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = store.FileLock.acquire(self.io, lp) catch return error.AuthFailed;
        defer lk.release();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var root = self.loadAuthObjLeaky(aa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NeedLogin,
        };
        const grok_ptr = getGrokObjectPtr(&root) orelse return error.NeedLogin;
        const grok_val = Value{ .object = grok_ptr.* };
        const rt = json_util.getString(grok_val, "refresh_token") orelse return error.NeedLogin;
        if (rt.len == 0) return error.NeedLogin;

        const cur_tok = json_util.getString(grok_val, "access_token");
        const expires_at = json_util.getFloat(grok_val, "expires_at") orelse 0.0;
        const fresh = expires_at - margin_s > self.nowSec();
        const token_changed = if (seen_token) |s|
            (if (cur_tok) |c| !std.mem.eql(u8, s, c) else true)
        else
            (cur_tok != null and cur_tok.?.len > 0);

        if (fresh and cur_tok != null and cur_tok.?.len > 0 and (!force_refresh or token_changed)) {
            return try self.allocator.dupe(u8, cur_tok.?);
        }

        const issuer = self.effectiveGrokIssuer(grok_val);
        const client_id = if (json_util.getString(grok_val, "client_id")) |cid|
            (if (cid.len > 0) cid else GROK_CLIENT_ID)
        else
            GROK_CLIENT_ID;

        const form_body = try encodeForm(aa, &.{
            .{ .key = "grant_type", .val = "refresh_token" },
            .{ .key = "refresh_token", .val = rt },
            .{ .key = "client_id", .val = client_id },
        });
        const token_url = try std.fmt.allocPrint(aa, "{s}/oauth2/token", .{issuer});

        var resp = self.postGrokForm(token_url, form_body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        defer resp.deinit(self.allocator);

        if (resp.status < 200 or resp.status >= 300) {
            const code = try core.errors.extractErrorCode(aa, resp.body);
            if (isGrokTerminalRefreshError(code)) {
                var clear_root = root;
                // Re-check auth.json before clearing: another process may have already rotated tokens.
                if (self.loadAuthObjLeaky(aa)) |latest_root| {
                    clear_root = latest_root;
                    if (getGrokObject(latest_root)) |latest_grok| {
                        const latest_rt = json_util.getString(latest_grok, "refresh_token") orelse "";
                        const latest_tok = json_util.getString(latest_grok, "access_token") orelse "";
                        const latest_exp = json_util.getFloat(latest_grok, "expires_at") orelse 0.0;
                        const rt_rotated = latest_rt.len > 0 and !std.mem.eql(u8, latest_rt, rt);
                        const tok_rotated = latest_tok.len > 0 and (cur_tok == null or !std.mem.eql(u8, latest_tok, cur_tok.?));
                        if ((rt_rotated or tok_rotated) and latest_tok.len > 0 and latest_exp - margin_s > self.nowSec()) {
                            return try self.allocator.dupe(u8, latest_tok);
                        }
                        if (rt_rotated) {
                            return error.AuthFailed;
                        }
                    }
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                }
                if (clear_root.orderedRemove("grok")) {
                    self.saveAuthObj(aa, clear_root) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.AuthFailed,
                    };
                }
                return error.NeedLogin;
            }
            return error.AuthFailed;
        }

        const token_val = json_util.parseLeaky(aa, resp.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        const applied = try applyGrokTokenResponse(aa, grok_ptr, token_val, issuer, client_id, self.nowSec());
        try self.persistRefreshedAuth(aa, root);

        return try self.allocator.dupe(u8, applied.access_token);
    }

    /// Resolves the credential for a model call: `"grok"`, `"chatgpt"`, `"api_key"`, or `"none"`.
    pub fn resolveCredentials(
        self: AuthStore,
        provider: pmod.ProviderKind,
        auth_mode: harness.AuthMode,
        api_base: []const u8,
        api_key_env: ?[]const u8,
        force_refresh: bool,
    ) AuthError!ResolvedCreds {
        if (auth_mode == .grok) {
            if (provider != .openai_responses or !isAllowedExplicitOAuthBase(api_base, .grok)) {
                return error.InvalidOAuthEndpoint;
            }
            const tok = try self.grokAccessToken(force_refresh);
            return .{
                .token = tok,
                .auth_kind = "grok",
                .is_chatgpt_plan = false,
                .is_grok_plan = true,
                .effective_api_base = GROK_PROXY_API_BASE,
            };
        }
        if (auth_mode == .chatgpt) {
            if (provider != .openai_responses or !isAllowedExplicitOAuthBase(api_base, .chatgpt)) {
                return error.InvalidOAuthEndpoint;
            }
            const tok = try self.accessToken(force_refresh);
            return .{
                .token = tok,
                .auth_kind = "chatgpt",
                .is_chatgpt_plan = true,
                .is_grok_plan = false,
                .effective_api_base = null,
            };
        }
        if (self.grokPlanSigns(provider, auth_mode, api_base, api_key_env)) {
            const tok = try self.grokAccessToken(force_refresh);
            return .{
                .token = tok,
                .auth_kind = "grok",
                .is_chatgpt_plan = false,
                .is_grok_plan = true,
                .effective_api_base = GROK_PROXY_API_BASE,
            };
        }
        if (self.planSigns(provider, auth_mode, api_base, api_key_env)) {
            const tok = try self.accessToken(force_refresh);
            return .{
                .token = tok,
                .auth_kind = "chatgpt",
                .is_chatgpt_plan = true,
                .is_grok_plan = false,
                .effective_api_base = null,
            };
        }
        if (auth_mode == .auto or auth_mode == .api_key) {
            const env_name = if (api_key_env) |e|
                (if (e.len > 0) e else provider.defaultApiKeyEnv())
            else
                provider.defaultApiKeyEnv();
            if (try self.resolveApiKey(env_name)) |k| {
                return .{
                    .token = k,
                    .auth_kind = "api_key",
                    .is_chatgpt_plan = false,
                    .is_grok_plan = false,
                    .effective_api_base = null,
                };
            }
        }
        return .{
            .token = null,
            .auth_kind = "none",
            .is_chatgpt_plan = false,
            .is_grok_plan = false,
            .effective_api_base = null,
        };
    }

    /// Runs the xAI Grok RFC 8628 OAuth 2.0 Device Authorization Grant sign-in flow.
    pub fn loginGrokDeviceCode(self: AuthStore, stderr_out: bool) GrokLoginError!GrokLoginResult {
        if (comptime !build_options.enable_grok_oauth) return error.OAuthDisabled;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const issuer = self.grokIssuer();
        const device_url = try std.fmt.allocPrint(aa, "{s}/oauth2/device/code", .{issuer});
        const device_form = try encodeForm(aa, &.{
            .{ .key = "client_id", .val = GROK_CLIENT_ID },
            .{ .key = "scope", .val = GROK_SCOPE },
        });

        var dev_resp = self.postGrokForm(device_url, device_form) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        defer dev_resp.deinit(self.allocator);
        if (dev_resp.status < 200 or dev_resp.status >= 300) return error.AuthFailed;

        const dev_val = json_util.parseLeaky(aa, dev_resp.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        if (dev_val != .object) return error.AuthFailed;

        const device_code = json_util.getString(dev_val, "device_code") orelse return error.AuthFailed;
        const user_code = json_util.getString(dev_val, "user_code") orelse return error.AuthFailed;
        const verification_uri = json_util.getString(dev_val, "verification_uri") orelse return error.AuthFailed;
        if (device_code.len == 0 or user_code.len == 0 or verification_uri.len == 0) return error.AuthFailed;

        const verification_uri_complete: ?[]const u8 = if (json_util.getString(dev_val, "verification_uri_complete")) |u|
            (if (u.len > 0) u else null)
        else
            null;

        const expires_in_s: u64 = blk: {
            if (json_util.getInt(dev_val, "expires_in")) |ei| {
                if (ei > 0) break :blk @min(@as(u64, @intCast(ei)), 3600);
            }
            break :blk 600;
        };

        var interval_s: u64 = blk: {
            if (json_util.getInt(dev_val, "interval")) |iv| {
                if (iv > 0) break :blk @min(@as(u64, @intCast(iv)), 60);
            }
            break :blk 5;
        };
        const env_poll_ms = self.grokPollOverrideMs();

        const display_url = verification_uri_complete orelse verification_uri;
        {
            var buf: [1024]u8 = undefined;
            var w: Io.File.Writer = .init(if (stderr_out) .stderr() else .stdout(), self.io, &buf);
            w.interface.print(
                "Continue with Grok in your browser:\n  {s}\nEnter code: {s}\n",
                .{ display_url, user_code },
            ) catch {};
            w.interface.flush() catch {};
        }

        const token_url = try std.fmt.allocPrint(aa, "{s}/oauth2/token", .{issuer});
        const poll_form = try encodeForm(aa, &.{
            .{ .key = "grant_type", .val = GROK_DEVICE_GRANT_TYPE },
            .{ .key = "device_code", .val = device_code },
            .{ .key = "client_id", .val = GROK_CLIENT_ID },
        });

        const start_ts = Io.Clock.awake.now(self.io);
        const deadline_ms: i64 = @intCast(expires_in_s * 1000);

        while (true) {
            const elapsed_ms = start_ts.durationTo(Io.Clock.awake.now(self.io)).toMilliseconds();
            if (elapsed_ms >= deadline_ms) return error.DeviceCodeExpired;
            const sleep_ms: u64 = if (env_poll_ms) |ms| ms else interval_s * 1000;
            if (sleep_ms > 0) {
                const rem_ms: u64 = @intCast(deadline_ms - elapsed_ms);
                self.io.sleep(.fromMilliseconds(@intCast(@min(sleep_ms, rem_ms))), .awake) catch {};
                if (start_ts.durationTo(Io.Clock.awake.now(self.io)).toMilliseconds() >= deadline_ms) {
                    return error.DeviceCodeExpired;
                }
            }

            var poll_resp = self.postGrokForm(token_url, poll_form) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.AuthFailed,
            };
            defer poll_resp.deinit(self.allocator);

            if (poll_resp.status >= 200 and poll_resp.status < 300) {
                const token_val = json_util.parseLeaky(aa, poll_resp.body) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.AuthFailed,
                };
                return self.persistGrokTokensUnderLock(issuer, GROK_CLIENT_ID, token_val);
            }

            if (poll_resp.status == 400 or poll_resp.status == 429) {
                var poll_arena = std.heap.ArenaAllocator.init(self.allocator);
                defer poll_arena.deinit();
                const code = try core.errors.extractErrorCode(poll_arena.allocator(), poll_resp.body);
                if (code) |c| {
                    if (std.mem.eql(u8, c, "authorization_pending")) continue;
                    if (std.mem.eql(u8, c, "slow_down")) {
                        interval_s = @min(interval_s + 5, 60);
                        continue;
                    }
                    if (std.mem.eql(u8, c, "expired_token")) return error.DeviceCodeExpired;
                    if (std.mem.eql(u8, c, "access_denied")) return error.LoginDenied;
                }
            } else if (poll_resp.status >= 500) {
                continue;
            }
            return error.AuthFailed;
        }
    }

    fn persistGrokTokensUnderLock(
        self: AuthStore,
        issuer: []const u8,
        client_id: []const u8,
        token_val: Value,
    ) AuthError!GrokLoginResult {
        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = store.FileLock.acquire(self.io, lp) catch return error.AuthFailed;
        defer lk.release();

        var save_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer save_arena.deinit();
        const sa = save_arena.allocator();

        var root = self.loadAuthObjLeaky(sa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        var grok_obj: json_util.ObjectMap = .empty;
        const applied = try applyGrokTokenResponse(sa, &grok_obj, token_val, issuer, client_id, self.nowSec());
        try json_util.putValue(sa, &root, "grok", .{ .object = grok_obj });

        self.saveAuthObj(sa, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };

        const out_issuer = try self.allocator.dupe(u8, issuer);
        errdefer self.allocator.free(out_issuer);
        const out_email: ?[]u8 = if (json_util.getString(Value{ .object = grok_obj }, "email")) |em|
            (if (em.len > 0) try self.allocator.dupe(u8, em) else null)
        else
            null;
        return .{
            .email = out_email,
            .issuer = out_issuer,
            .expires_at = @floatFromInt(applied.expires_at),
        };
    }

    const PreparedAuthFlow = struct {
        reauth: bool,
        client_id: []const u8,
        existing_subject: ?[]const u8,
        verifier: []const u8,
        state: []const u8,
        nonce: []const u8,
        redirect_uri: []const u8,
        auth_url: []const u8,
    };

    const CallbackOutcome = struct {
        auth_code: []const u8,
        issued_client_id: []const u8,
    };

    const VerifiedTokens = struct {
        token_val: Value,
        claims: IdTokenClaims,
    };

    /// Runs the OpenAI ChatGPT OAuth 2.0 + PKCE loopback browser sign-in flow.
    pub fn loginChatGpt(self: AuthStore, opts: LoginOptions) AuthError!LoginResult {
        if (comptime !build_options.enable_chatgpt_oauth) return error.OAuthDisabled;
        const host_id = self.hostId() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        defer self.allocator.free(host_id);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        // Bind loopback callback server before notifying or opening browser.
        // Do NOT set reuse_address (which enables SO_REUSEPORT on POSIX) so a busy port
        // reliably returns AddressInUse and falls back to an ephemeral 127.0.0.1:0 port.
        const requested_addr: Io.net.IpAddress = .{ .ip4 = .loopback(opts.port) };
        var server = requested_addr.listen(self.io, .{}) catch blk: {
            if (opts.port == 0) return error.AuthFailed;
            const any_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
            break :blk any_addr.listen(self.io, .{}) catch return error.AuthFailed;
        };
        defer server.deinit(self.io);
        const bound_port = server.socket.address.getPort();

        const flow = try self.preparePkceAndAuthUrl(aa, opts, host_id, bound_port);
        const cb = try self.awaitLoopbackCallback(aa, &server, bound_port, opts, flow);
        var verified = try self.exchangeAndVerifyTokens(aa, flow, cb);
        defer verified.claims.deinit(self.allocator);
        return self.persistAccountUnderLock(host_id, cb.issued_client_id, &verified);
    }

    fn preparePkceAndAuthUrl(
        self: AuthStore,
        aa: Allocator,
        opts: LoginOptions,
        host_id: []const u8,
        bound_port: u16,
    ) AuthError!PreparedAuthFlow {
        var reauth = false;
        var client_id: []const u8 = DYNAMIC_CLIENT_ID;
        var existing_email: ?[]const u8 = null;
        var existing_subject: ?[]const u8 = null;

        if (!opts.new_account) {
            if (self.loadAuthObjLeaky(aa)) |existing_root| {
                if (getActiveAccount(existing_root)) |acct| {
                    if (json_util.getString(acct, "client_id")) |cid| {
                        if (cid.len > 0) {
                            reauth = true;
                            client_id = cid;
                            existing_email = json_util.getString(acct, "email");
                            existing_subject = json_util.getString(acct, "subject");
                        }
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }

        var verifier_raw: [32]u8 = undefined;
        var state_raw: [32]u8 = undefined;
        var nonce_raw: [32]u8 = undefined;
        self.io.random(&verifier_raw);
        self.io.random(&state_raw);
        self.io.random(&nonce_raw);

        const enc_len = comptime std.base64.url_safe_no_pad.Encoder.calcSize(32);
        const verifier_buf = try aa.alloc(u8, enc_len);
        const state_buf = try aa.alloc(u8, enc_len);
        const nonce_buf = try aa.alloc(u8, enc_len);
        const verifier = std.base64.url_safe_no_pad.Encoder.encode(verifier_buf, &verifier_raw);
        const state = std.base64.url_safe_no_pad.Encoder.encode(state_buf, &state_raw);
        const nonce = std.base64.url_safe_no_pad.Encoder.encode(nonce_buf, &nonce_raw);

        var challenge_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(verifier, &challenge_digest, .{});
        var challenge_buf: [enc_len]u8 = undefined;
        const code_challenge = std.base64.url_safe_no_pad.Encoder.encode(&challenge_buf, &challenge_digest);

        const redirect_uri = try std.fmt.allocPrint(aa, "http://127.0.0.1:{d}{s}", .{ bound_port, CALLBACK_PATH });

        var params: std.ArrayList(FormField) = .empty;
        try params.appendSlice(aa, &.{
            .{ .key = "client_id", .val = client_id },
            .{ .key = "response_type", .val = "code" },
            .{ .key = "redirect_uri", .val = redirect_uri },
            .{ .key = "scope", .val = SCOPE },
            .{ .key = "resource", .val = RESOURCE },
            .{ .key = "state", .val = state },
            .{ .key = "nonce", .val = nonce },
            .{ .key = "code_challenge", .val = code_challenge },
            .{ .key = "code_challenge_method", .val = "S256" },
            .{ .key = "ext_agent_host_id", .val = host_id },
        });
        if (reauth) {
            if (existing_email) |em| {
                if (em.len > 0) try params.append(aa, .{ .key = "login_hint", .val = em });
            }
        } else {
            try params.append(aa, .{ .key = "agent_name_hint", .val = AGENT_NAME });
        }

        const qs = try encodeForm(aa, params.items);
        const auth_url = try std.fmt.allocPrint(aa, "{s}/api/accounts/authorize?{s}", .{ self.authBase(), qs });

        return .{
            .reauth = reauth,
            .client_id = client_id,
            .existing_subject = existing_subject,
            .verifier = verifier,
            .state = state,
            .nonce = nonce,
            .redirect_uri = redirect_uri,
            .auth_url = auth_url,
        };
    }

    fn awaitLoopbackCallback(
        self: AuthStore,
        aa: Allocator,
        server: *Io.net.Server,
        bound_port: u16,
        opts: LoginOptions,
        flow: PreparedAuthFlow,
    ) AuthError!CallbackOutcome {
        // Start callback accept loop concurrently before notifying / opening browser
        var cb_ctx = CallbackServer{
            .allocator = self.allocator,
            .io = self.io,
            .server = server,
            .expected_state = flow.state,
        };
        defer cb_ctx.deinit();

        var cb_future = self.io.concurrent(CallbackServer.serve, .{&cb_ctx}) catch return error.AuthFailed;
        var cb_joined = false;
        defer {
            if (!cb_joined) {
                cb_ctx.stopAndAbort(bound_port);
                cb_future.await(self.io);
            }
        }

        if (opts.notify_fn) |nfn| {
            const msg = try std.fmt.allocPrint(
                aa,
                "Continue with ChatGPT in your browser. If it does not open, visit:\n{s}",
                .{flow.auth_url},
            );
            nfn(opts.notify_ctx, msg);
        }

        if (!opts.no_browser) {
            openBrowser(self.io, flow.auth_url, self.environ_map);
        }

        const wait_res = cb_ctx.done.waitTimeout(self.io, .{
            .duration = .{
                .raw = .fromSeconds(@intCast(opts.timeout_s)),
                .clock = .awake,
            },
        });

        cb_ctx.stopAndAbort(bound_port);
        cb_future.await(self.io);
        cb_joined = true;

        wait_res catch return error.AuthFailed;

        if (cb_ctx.err_code != null) return error.AuthFailed;
        const raw_code = cb_ctx.code orelse return error.AuthFailed;
        if (raw_code.len == 0) return error.AuthFailed;

        const issued: []const u8 = if (flow.reauth) blk: {
            if (cb_ctx.client_id) |cb_cid| {
                if (cb_cid.len > 0 and !std.mem.eql(u8, cb_cid, flow.client_id)) {
                    return error.AuthFailed;
                }
            }
            break :blk flow.client_id;
        } else blk: {
            const cb_cid = cb_ctx.client_id orelse return error.AuthFailed;
            if (cb_cid.len == 0 or std.mem.eql(u8, cb_cid, DYNAMIC_CLIENT_ID)) {
                return error.AuthFailed;
            }
            break :blk try aa.dupe(u8, cb_cid);
        };

        return .{
            .auth_code = try aa.dupe(u8, raw_code),
            .issued_client_id = issued,
        };
    }

    fn exchangeAndVerifyTokens(
        self: AuthStore,
        aa: Allocator,
        flow: PreparedAuthFlow,
        cb: CallbackOutcome,
    ) AuthError!VerifiedTokens {
        const exch_form = try encodeForm(aa, &.{
            .{ .key = "grant_type", .val = "authorization_code" },
            .{ .key = "client_id", .val = cb.issued_client_id },
            .{ .key = "code", .val = cb.auth_code },
            .{ .key = "code_verifier", .val = flow.verifier },
            .{ .key = "redirect_uri", .val = flow.redirect_uri },
            .{ .key = "resource", .val = RESOURCE },
        });
        const token_url = try std.fmt.allocPrint(aa, "{s}/api/accounts/oauth/token", .{self.authBase()});

        const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
        var resp = transport.postFormWithTimeout(token_url, exch_form, &.{}, null, OAUTH_HTTP_TIMEOUT_MS) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        defer resp.deinit(self.allocator);

        if (resp.status < 200 or resp.status >= 300) return error.AuthFailed;

        const token_val = json_util.parseLeaky(aa, resp.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        const id_token = json_util.getString(token_val, "id_token") orelse return error.AuthFailed;
        if (id_token.len == 0) return error.AuthFailed;

        var claims = try checkIdToken(self.allocator, id_token, self.authBase(), cb.issued_client_id, flow.nonce, self.nowSec());
        errdefer claims.deinit(self.allocator);

        if (flow.reauth) {
            if (flow.existing_subject) |esub| {
                if (esub.len > 0 and !std.mem.eql(u8, claims.sub, esub)) {
                    return error.AuthFailed;
                }
            }
        }
        return .{ .token_val = token_val, .claims = claims };
    }

    fn persistAccountUnderLock(
        self: AuthStore,
        host_id: []const u8,
        issued_client_id: []const u8,
        verified: *const VerifiedTokens,
    ) AuthError!LoginResult {
        const claims = verified.claims;
        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = store.FileLock.acquire(self.io, lp) catch return error.AuthFailed;
        defer lk.release();

        var save_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer save_arena.deinit();
        const sa = save_arena.allocator();

        var root = self.loadAuthObjLeaky(sa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        const accounts = try ensureChildObjectPtr(sa, &root, "accounts");
        const acct_ptr = try ensureChildObjectPtr(sa, accounts, claims.sub);

        const prev_cid = json_util.getString(Value{ .object = acct_ptr.* }, "client_id") orelse "";
        const first_sign_in = prev_cid.len == 0;

        try json_util.putString(sa, acct_ptr, "subject", claims.sub);
        if (claims.email) |em| {
            try json_util.putString(sa, acct_ptr, "email", em);
        } else {
            try json_util.putValue(sa, acct_ptr, "email", .null);
        }
        try json_util.putString(sa, acct_ptr, "issuer", self.authBase());
        try json_util.putString(sa, acct_ptr, "client_id", issued_client_id);
        try json_util.putString(sa, acct_ptr, "ext_agent_host_id", host_id);

        const plan_usage = try applyTokenResponse(sa, acct_ptr, verified.token_val, self.nowSec());
        try json_util.putString(sa, &root, "active", claims.sub);

        self.saveAuthObj(sa, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };

        const out_sub = try self.allocator.dupe(u8, claims.sub);
        errdefer self.allocator.free(out_sub);
        const out_email: ?[]u8 = if (claims.email) |em| try self.allocator.dupe(u8, em) else null;

        return .{
            .subject = out_sub,
            .email = out_email,
            .plan_usage = plan_usage,
            .first_sign_in = first_sign_in,
        };
    }

    /// Discovers OIDC revocation endpoint, revokes the refresh token (up to 3 attempts),
    /// and clears tokens locally while preserving `client_id` and `host_id`.
    /// Returns whether revocation was confirmed by the server (or true if already signed out).
    pub fn logoutChatGpt(self: AuthStore) !bool {
        var active_sub_opt: ?[]u8 = null;
        defer if (active_sub_opt) |s| self.allocator.free(s);
        var refresh_token_opt: ?[]u8 = null;
        defer if (refresh_token_opt) |rt| self.allocator.free(rt);
        var client_id_opt: ?[]u8 = null;
        defer if (client_id_opt) |cid| self.allocator.free(cid);

        {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const root = try self.loadAuthObjLeaky(arena.allocator());
            const active_val = root.get("active") orelse return true;
            if (active_val != .string or active_val.string.len == 0) return true;
            const acct = getActiveAccount(root) orelse return true;
            const rt = json_util.getString(acct, "refresh_token") orelse return true;
            if (rt.len == 0) return true;
            active_sub_opt = try self.allocator.dupe(u8, active_val.string);
            refresh_token_opt = try self.allocator.dupe(u8, rt);
            if (json_util.getString(acct, "client_id")) |cid| {
                if (cid.len > 0) client_id_opt = try self.allocator.dupe(u8, cid);
            }
        }

        var revoked = false;

        if (comptime build_options.enable_chatgpt_oauth) {
            const refresh_token = refresh_token_opt.?;
            if (client_id_opt) |client_id| {
                const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
                const get_hdrs = [_]http.RawHeader{.{ .name = "Accept", .value = "application/json" }};

                const auth_base = self.authBase();
                const disco_url = try std.fmt.allocPrint(self.allocator, "{s}/.well-known/openid-configuration", .{auth_base});
                defer self.allocator.free(disco_url);

                const revoke_form = try encodeForm(self.allocator, &.{
                    .{ .key = "token", .val = refresh_token },
                    .{ .key = "token_type_hint", .val = "refresh_token" },
                    .{ .key = "client_id", .val = client_id },
                });
                defer self.allocator.free(revoke_form);

                var attempt: usize = 0;
                while (attempt < 3) : (attempt += 1) {
                    const outcome = blk: {
                        var disco_resp = transport.request(.GET, disco_url, .{
                            .headers = &get_hdrs,
                            .socket_timeout_ms = OAUTH_HTTP_TIMEOUT_MS,
                        }) catch break :blk AttemptOutcome.retry;
                        defer disco_resp.deinit(self.allocator);
                        if (disco_resp.status >= 400 and disco_resp.status < 500) break :blk AttemptOutcome.stop;
                        if (disco_resp.status < 200 or disco_resp.status >= 300) break :blk AttemptOutcome.retry;

                        var parsed = json_util.parse(self.allocator, disco_resp.body) catch break :blk AttemptOutcome.retry;
                        defer parsed.deinit();
                        const rev_ep = json_util.getString(parsed.value, "revocation_endpoint") orelse break :blk AttemptOutcome.retry;
                        if (rev_ep.len == 0) break :blk AttemptOutcome.retry;
                        if (!isValidRevocationEndpoint(auth_base, rev_ep)) break :blk AttemptOutcome.stop;

                        var rev_resp = transport.postFormWithTimeout(rev_ep, revoke_form, &.{}, null, OAUTH_HTTP_TIMEOUT_MS) catch break :blk AttemptOutcome.retry;
                        defer rev_resp.deinit(self.allocator);
                        if (rev_resp.status >= 200 and rev_resp.status < 300) break :blk AttemptOutcome.confirmed;
                        if (rev_resp.status >= 400 and rev_resp.status < 500) break :blk AttemptOutcome.stop;
                        break :blk AttemptOutcome.retry;
                    };

                    switch (outcome) {
                        .confirmed => {
                            revoked = true;
                            break;
                        },
                        .stop => break,
                        .retry => {
                            if (attempt < 2) {
                                self.io.sleep(.fromMilliseconds(@as(i64, @intCast(attempt + 1)) * 1000), .awake) catch {};
                            }
                        },
                    }
                }
            }
        }

        // Clear tokens locally while preserving client_id, host_id, api_keys.
        // Re-verify active account and refresh_token under lock so a concurrent fresh login is not wiped.
        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = try store.FileLock.acquire(self.io, lp);
        defer lk.release();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var root = try self.loadAuthObjLeaky(aa);
        const cur_active = root.get("active");
        const same_active = (cur_active != null and cur_active.? == .string and active_sub_opt != null and
            std.mem.eql(u8, cur_active.?.string, active_sub_opt.?));
        if (same_active) {
            if (getActiveAccountPtr(&root)) |acct_ptr| {
                const cur_rt = json_util.getString(Value{ .object = acct_ptr.* }, "refresh_token");
                if (cur_rt != null and refresh_token_opt != null and std.mem.eql(u8, cur_rt.?, refresh_token_opt.?)) {
                    clearTokens(acct_ptr);
                    try self.saveAuthObj(aa, root);
                }
            }
        }

        return revoked;
    }
};

const AttemptOutcome = enum {
    confirmed,
    stop,
    retry,
};

fn isValidIssuerUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) return false;
    var host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const host = if (uri.host) |h| (h.toRaw(&host_buf) catch return false) else return false;
    if (host.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http") and net_util.isLoopbackHost(host)) return true;
    return false;
}

/// Validates an `api_base` target for explicit `--auth chatgpt` / `--auth grok`: permits only the
/// corresponding official `https://` origin (default port 443, no userinfo/query/fragment) or a
/// loopback address for local test mocks.
fn isAllowedExplicitOAuthBase(api_base: []const u8, kind: AsyncRefreshKind) bool {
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
        .grok => core.providers.responses.isXaiEndpoint(api_base),
        .chatgpt => std.ascii.eqlIgnoreCase(host, "api.openai.com"),
    };
}

fn uriPortDefault(uri: std.Uri) u16 {
    return uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
}

/// Validates that a discovered `revocation_endpoint` matches the auth issuer origin and uses
/// `https://` (allowing `http://` only when BOTH issuer and endpoint target the exact same loopback origin).
fn isValidRevocationEndpoint(auth_base: []const u8, rev_ep: []const u8) bool {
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

fn ensureChildObjectPtr(aa: Allocator, parent: *json_util.ObjectMap, key: []const u8) !*json_util.ObjectMap {
    if (parent.getPtr(key)) |existing| {
        if (existing.* != .object) existing.* = .{ .object = .empty };
        return &existing.object;
    }
    const k = try aa.dupe(u8, key);
    try parent.put(aa, k, .{ .object = .empty });
    return &parent.getPtr(k).?.object;
}

fn clearTokens(acct: *json_util.ObjectMap) void {
    _ = acct.orderedRemove("access_token");
    _ = acct.orderedRemove("refresh_token");
    _ = acct.orderedRemove("id_token");
    _ = acct.orderedRemove("expires_at");
}

fn formatIsoUtc(aa: Allocator, now_s: f64) ![]u8 {
    const epoch_s: u64 = if (now_s > 0.0 and std.math.isFinite(now_s) and now_s < 9.0e18) @intFromFloat(now_s) else 0;
    const d = store.epochToYmdHms(epoch_s);
    return std.fmt.allocPrint(aa, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        d.year, d.month, d.day, d.hour, d.min, d.sec,
    });
}

fn applyTokenResponse(
    aa: Allocator,
    acct: *json_util.ObjectMap,
    token_val: Value,
    now_s: f64,
) AuthError!bool {
    if (token_val != .object) return error.AuthFailed;
    const access_token = json_util.getString(token_val, "access_token") orelse return error.AuthFailed;
    const refresh_token = json_util.getString(token_val, "refresh_token") orelse return error.AuthFailed;
    const expires_in = json_util.getFloat(token_val, "expires_in") orelse return error.AuthFailed;
    if (access_token.len == 0 or refresh_token.len == 0 or !std.math.isFinite(expires_in) or expires_in <= 0.0) {
        return error.AuthFailed;
    }

    const token_type_raw = json_util.getString(token_val, "token_type") orelse "";
    const token_type = if (token_type_raw.len > 0) token_type_raw else "Bearer";

    var scopes_arr = json_util.Array.init(aa);
    if (json_util.getString(token_val, "scope")) |scope_str| {
        var tok_it = std.mem.tokenizeAny(u8, scope_str, " \t\r\n");
        while (tok_it.next()) |s| {
            try scopes_arr.append(.{ .string = try aa.dupe(u8, s) });
        }
    }
    if (scopes_arr.items.len == 0) {
        if (acct.get("scopes")) |prev_scopes| {
            if (prev_scopes == .array) {
                for (prev_scopes.array.items) |item| {
                    if (item == .string and item.string.len > 0) {
                        try scopes_arr.append(.{ .string = try aa.dupe(u8, item.string) });
                    }
                }
            }
        }
    }

    var plan_usage = false;
    for (scopes_arr.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, PLAN_SCOPE)) {
            plan_usage = true;
            break;
        }
    }

    const saved_at = try formatIsoUtc(aa, now_s);
    try json_util.putString(aa, acct, "access_token", access_token);
    try json_util.putString(aa, acct, "refresh_token", refresh_token);
    try json_util.putString(aa, acct, "token_type", token_type);
    try json_util.putFloat(aa, acct, "expires_at", now_s + expires_in);
    try json_util.putValue(aa, acct, "scopes", .{ .array = scopes_arr });
    try json_util.putBool(aa, acct, "plan_usage", plan_usage);
    try json_util.putString(aa, acct, "saved_at", saved_at);

    if (json_util.getString(token_val, "id_token")) |id_tok| {
        if (id_tok.len > 0) {
            try json_util.putString(aa, acct, "id_token", id_tok);
        }
    }
    return plan_usage;
}

const AppliedGrokTokens = struct {
    access_token: []const u8,
    expires_at: i64,
};

fn applyGrokTokenResponse(
    aa: Allocator,
    grok: *json_util.ObjectMap,
    token_val: Value,
    issuer: []const u8,
    client_id: []const u8,
    now_s: f64,
) AuthError!AppliedGrokTokens {
    if (token_val != .object) return error.AuthFailed;
    const access_token = json_util.getString(token_val, "access_token") orelse return error.AuthFailed;
    if (access_token.len == 0) return error.AuthFailed;

    const MAX_EXPIRES_IN_S: f64 = 10.0 * 365.0 * 86400.0;
    const expires_in: f64 = blk: {
        if (token_val.object.get("expires_in") != null) {
            const ei = json_util.getFloat(token_val, "expires_in") orelse return error.AuthFailed;
            if (!std.math.isFinite(ei) or ei <= 0.0 or ei > MAX_EXPIRES_IN_S) return error.AuthFailed;
            break :blk ei;
        }
        break :blk 3600.0;
    };
    const exp_f = @floor(now_s + expires_in);
    if (!std.math.isFinite(exp_f) or exp_f < 0.0 or exp_f >= 9.0e18) return error.AuthFailed;
    const expires_at: i64 = @intFromFloat(exp_f);

    try json_util.putString(aa, grok, "access_token", access_token);
    if (json_util.getString(token_val, "refresh_token")) |rt| {
        if (rt.len > 0) try json_util.putString(aa, grok, "refresh_token", rt);
    }
    try json_util.putInt(aa, grok, "expires_at", expires_at);

    var email_opt: ?[]const u8 = null;
    if (json_util.getString(token_val, "id_token")) |id_tok| {
        if (id_tok.len > 0) email_opt = try extractJwtEmailLeaky(aa, id_tok);
    }
    if (email_opt == null) {
        email_opt = try extractJwtEmailLeaky(aa, access_token);
    }
    if (email_opt) |em| {
        try json_util.putString(aa, grok, "email", em);
    } else if (!grok.contains("email")) {
        try json_util.putValue(aa, grok, "email", .null);
    }

    try json_util.putString(aa, grok, "issuer", issuer);
    try json_util.putString(aa, grok, "client_id", client_id);

    return .{
        .access_token = access_token,
        .expires_at = expires_at,
    };
}

fn openBrowser(io: Io, url: []const u8, environ_map: ?*const std.process.Environ.Map) void {
    switch (builtin.os.tag) {
        .macos => {
            const argv = [_][]const u8{ "open", url };
            var child = std.process.spawn(io, .{
                .argv = &argv,
                .environ_map = environ_map,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            }) catch return;
            _ = child.wait(io) catch {};
        },
        .linux => {
            // Double-fork via subshell so `wait` reaps immediately with zero zombie process.
            const argv = [_][]const u8{ "/bin/sh", "-c", "xdg-open \"$1\" >/dev/null 2>&1 &", "_", url };
            var child = std.process.spawn(io, .{
                .argv = &argv,
                .environ_map = environ_map,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            }) catch return;
            _ = child.wait(io) catch {};
        },
        else => return,
    }
}

fn wakeLoopback(io: Io, port: u16) void {
    const wake_addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    if (wake_addr.connect(io, .{ .mode = .stream })) |s| {
        s.close(io);
    } else |_| {}
}

const CallbackServer = struct {
    allocator: Allocator,
    io: Io,
    server: *Io.net.Server,
    expected_state: []const u8,
    read_timeout_ms: u32 = CALLBACK_READ_TIMEOUT_MS,
    done: Io.Event = .unset,
    stop: std.atomic.Value(bool) = .init(false),
    active_guard: http.SocketGuard = .{},
    code: ?[]u8 = null,
    client_id: ?[]u8 = null,
    err_code: ?[]u8 = null,

    fn deinit(self: *CallbackServer) void {
        if (self.code) |c| self.allocator.free(c);
        if (self.client_id) |c| self.allocator.free(c);
        if (self.err_code) |e| self.allocator.free(e);
        self.code = null;
        self.client_id = null;
        self.err_code = null;
    }

    fn stopAndAbort(self: *CallbackServer, port: u16) void {
        self.stop.store(true, .release);
        self.active_guard.abort(self.io);
        if (!self.done.isSet()) wakeLoopback(self.io, port);
    }

    fn serve(self: *CallbackServer) void {
        while (!self.stop.load(.acquire)) {
            const conn = self.server.accept(self.io) catch break;
            defer conn.close(self.io);
            if (self.stop.load(.acquire)) break;

            if (self.handleConn(conn)) {
                self.done.set(self.io);
                break;
            }
        }
    }

    fn handleConn(self: *CallbackServer, conn: Io.net.Stream) bool {
        self.active_guard.track(self.io, conn.socket.handle) catch return false;
        defer self.active_guard.clear(self.io);

        var read_dl = net_util.DeadlineIo.init(self.io, self.read_timeout_ms);
        var rbuf: [4096]u8 = undefined;
        var sr = conn.reader(read_dl.io(), &rbuf);
        const r = &sr.interface;

        var req_buf: [16384]u8 = undefined;
        var req_len: usize = 0;

        while (req_len < req_buf.len) {
            if (self.stop.load(.acquire)) return false;
            const avail = r.peekGreedy(1) catch break;
            const take = @min(avail.len, req_buf.len - req_len);
            @memcpy(req_buf[req_len .. req_len + take], avail[0..take]);
            req_len += take;
            r.toss(take);
            if (std.mem.indexOf(u8, req_buf[0..req_len], "\r\n\r\n") != null or
                std.mem.indexOf(u8, req_buf[0..req_len], "\n\n") != null)
            {
                break;
            }
        }
        if (req_len == 0 or self.stop.load(.acquire)) return false;

        const req = req_buf[0..req_len];
        const line_end = std.mem.indexOfAny(u8, req, "\r\n") orelse req.len;
        const req_line = req[0..line_end];

        var line_it = std.mem.splitScalar(u8, req_line, ' ');
        const method = line_it.next() orelse {
            sendHtmlPage(self.io, conn, 400, "Bad Request", "Invalid request.");
            return false;
        };
        const target = line_it.next() orelse {
            sendHtmlPage(self.io, conn, 400, "Bad Request", "Invalid request.");
            return false;
        };
        if (!std.mem.eql(u8, method, "GET")) {
            sendHtmlPage(self.io, conn, 405, "Method Not Allowed", "Method not allowed.");
            return false;
        }

        const target_no_frag = if (std.mem.indexOfScalar(u8, target, '#')) |h| target[0..h] else target;
        const q_idx = std.mem.indexOfScalar(u8, target_no_frag, '?');
        const path = if (q_idx) |qi| target_no_frag[0..qi] else target_no_frag;
        const query = if (q_idx) |qi| target_no_frag[qi + 1 ..] else "";

        if (!std.mem.eql(u8, path, CALLBACK_PATH)) {
            sendHtmlPage(self.io, conn, 404, "Not Found", "Not found.");
            return false;
        }

        var q_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer q_arena.deinit();
        const qa = q_arena.allocator();

        var q_state: ?[]const u8 = null;
        var q_code: ?[]const u8 = null;
        var q_error: ?[]const u8 = null;
        var q_client_id: ?[]const u8 = null;

        var q_it = std.mem.splitScalar(u8, query, '&');
        while (q_it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=');
            const raw_k = if (eq) |e| pair[0..e] else pair;
            const raw_v = if (eq) |e| pair[e + 1 ..] else "";
            const k = urlDecode(qa, raw_k) catch continue;
            const v = urlDecode(qa, raw_v) catch continue;
            if (std.mem.eql(u8, k, "state") and q_state == null) {
                q_state = v;
            } else if (std.mem.eql(u8, k, "code") and q_code == null) {
                q_code = v;
            } else if (std.mem.eql(u8, k, "error") and q_error == null) {
                q_error = v;
            } else if (std.mem.eql(u8, k, "client_id") and q_client_id == null) {
                q_client_id = v;
            }
        }

        if (q_state == null or !std.mem.eql(u8, q_state.?, self.expected_state)) {
            sendHtmlPage(self.io, conn, 400, "Bad Request", "This sign-in link does not match the pending handz sign-in.");
            return false;
        }

        if (q_error) |err_str| {
            if (err_str.len > 0) {
                sendHtmlPage(self.io, conn, 400, "Bad Request", "ChatGPT was not connected. You can close this window.");
                self.err_code = self.allocator.dupe(u8, err_str) catch null;
                return true;
            }
        }

        if (q_code == null or q_code.?.len == 0) {
            sendHtmlPage(self.io, conn, 400, "Bad Request", "The callback did not contain an authorization code.");
            self.err_code = self.allocator.dupe(u8, "missing_code") catch null;
            return true;
        }

        sendHtmlPage(self.io, conn, 200, "OK", "Signed in. You can close this window and return to the terminal.");
        self.code = self.allocator.dupe(u8, q_code.?) catch null;
        if (q_client_id) |cid| {
            if (cid.len > 0) self.client_id = self.allocator.dupe(u8, cid) catch null;
        }
        return true;
    }
};

fn sendHtmlPage(io: Io, conn: Io.net.Stream, status: u16, reason: []const u8, text: []const u8) void {
    var body_buf: [512]u8 = undefined;
    const body = std.fmt.bufPrint(
        &body_buf,
        "<!doctype html><meta charset=utf-8><title>handz</title><body style='font-family:system-ui;padding:3em'><p>{s}</p></body>",
        .{text},
    ) catch return;

    var write_dl = net_util.DeadlineIo.init(io, CALLBACK_READ_TIMEOUT_MS);
    var wbuf: [1024]u8 = undefined;
    var sw = conn.writer(write_dl.io(), &wbuf);
    const w = &sw.interface;
    w.print(
        "HTTP/1.1 {d} {s}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ status, reason, body.len, body },
    ) catch return;
    w.flush() catch {};
}

fn testTmpHome(allocator: Allocator, io: Io, tag: []const u8) ![]u8 {
    var r: [6]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const path = try std.fmt.allocPrint(allocator, "/tmp/hz-auth-test-{s}-{s}", .{ tag, &hex });
    try store.ensureDir(io, path);
    return path;
}

fn testReadHttpRequest(allocator: Allocator, io: Io, conn: Io.net.Stream) ![]u8 {
    if (comptime !builtin.is_test) @compileError("test-only helper");
    var rbuf: [4096]u8 = undefined;
    var sr = conn.reader(io, &rbuf);
    const r = &sr.interface;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var header_end: ?usize = null;
    var content_len: usize = 0;

    for (0..4096) |_| {
        if (header_end) |he| {
            if (out.items.len >= he + content_len) break;
        }
        if (out.items.len >= 4 * 1024 * 1024) break;
        const avail = r.peekGreedy(1) catch break;
        try out.appendSlice(allocator, avail);
        r.toss(avail.len);

        if (header_end == null) {
            if (std.mem.indexOf(u8, out.items, "\r\n\r\n")) |idx| {
                header_end = idx + 4;
                const head = out.items[0..idx];
                var lines = std.mem.splitSequence(u8, head, "\r\n");
                _ = lines.next();
                while (lines.next()) |line| {
                    if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                        const hname = std.mem.trim(u8, line[0..colon], " \t");
                        if (std.ascii.eqlIgnoreCase(hname, "content-length")) {
                            const hval = std.mem.trim(u8, line[colon + 1 ..], " \t");
                            content_len = std.fmt.parseInt(usize, hval, 10) catch 0;
                        }
                    }
                }
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

fn testWriteHttpResponse(io: Io, conn: Io.net.Stream, status_line: []const u8, body: []const u8) !void {
    var wbuf: [4096]u8 = undefined;
    var sw = conn.writer(io, &wbuf);
    const w = &sw.interface;
    try w.print(
        "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ status_line, body.len, body },
    );
    try w.flush();
}

fn testMakeJwt(allocator: Allocator, payload_json: []const u8) ![]u8 {
    const hdr = "{\"alg\":\"RS256\",\"typ\":\"JWT\"}";
    const hdr_len = std.base64.url_safe_no_pad.Encoder.calcSize(hdr.len);
    const pay_len = std.base64.url_safe_no_pad.Encoder.calcSize(payload_json.len);
    const hdr_b64 = try allocator.alloc(u8, hdr_len);
    defer allocator.free(hdr_b64);
    const pay_b64 = try allocator.alloc(u8, pay_len);
    defer allocator.free(pay_b64);
    _ = std.base64.url_safe_no_pad.Encoder.encode(hdr_b64, hdr);
    _ = std.base64.url_safe_no_pad.Encoder.encode(pay_b64, payload_json);
    return std.fmt.allocPrint(allocator, "{s}.{s}.fakesig", .{ hdr_b64, pay_b64 });
}

test "hostId persistence, urn:uuid format, and 0600 permissions" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "hostid");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const st = AuthStore.init(alloc, io, home, null);
    const id1 = try st.hostId();
    defer alloc.free(id1);

    try std.testing.expect(std.mem.startsWith(u8, id1, "urn:uuid:"));
    try std.testing.expectEqual(@as(usize, "urn:uuid:".len + 36), id1.len);
    const u = id1["urn:uuid:".len..];
    try std.testing.expectEqual(@as(u8, '-'), u[8]);
    try std.testing.expectEqual(@as(u8, '-'), u[13]);
    try std.testing.expectEqual(@as(u8, '-'), u[18]);
    try std.testing.expectEqual(@as(u8, '-'), u[23]);

    const id2 = try st.hostId();
    defer alloc.free(id2);
    try std.testing.expectEqualStrings(id1, id2);

    const hid_path = try std.fmt.allocPrint(alloc, "{s}/host_id", .{home});
    defer alloc.free(hid_path);
    const f = try store.openFileAuto(io, hid_path, .{ .mode = .read_only });
    defer f.close(io);
    const stat = try f.stat(io);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
}

test "setApiKey, getSavedApiKey, listSavedApiKeyNames, and resolveApiKey env precedence" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "apikeys");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("OPENAI_API_KEY", "env-openai-key");
    try env_map.put("ANTHROPIC_API_KEY", "");

    const st = AuthStore.init(alloc, io, home, &env_map);

    try std.testing.expect((try st.getSavedApiKey("OPENAI_API_KEY")) == null);
    try std.testing.expect(!(try st.setApiKey("NONEXISTENT_KEY", null)));

    try std.testing.expect(try st.setApiKey("OPENAI_API_KEY", "saved-openai-key"));
    try std.testing.expect(try st.setApiKey("ANTHROPIC_API_KEY", "saved-anthropic-key"));
    try std.testing.expect(try st.setApiKey("OPENROUTER_API_KEY", "saved-or-key"));
    try std.testing.expect(try st.setApiKey("GEMINI_API_KEY", "saved-gemini-key"));
    try std.testing.expect(try st.setApiKey("MY_CUSTOM_KEY", "saved-custom-key"));

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    {
        const f = try store.openFileAuto(io, apath, .{ .mode = .read_only });
        defer f.close(io);
        const stat = try f.stat(io);
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
    }

    const saved_oai = (try st.getSavedApiKey("OPENAI_API_KEY")).?;
    defer alloc.free(saved_oai);
    try std.testing.expectEqualStrings("saved-openai-key", saved_oai);

    const res_oai = (try st.resolveApiKey("OPENAI_API_KEY")).?;
    defer alloc.free(res_oai);
    try std.testing.expectEqualStrings("env-openai-key", res_oai);

    const res_anth = (try st.resolveApiKey("ANTHROPIC_API_KEY")).?;
    defer alloc.free(res_anth);
    try std.testing.expectEqualStrings("saved-anthropic-key", res_anth);

    const res_custom = (try st.resolveApiKey("MY_CUSTOM_KEY")).?;
    defer alloc.free(res_custom);
    try std.testing.expectEqualStrings("saved-custom-key", res_custom);

    const names = try st.listSavedApiKeyNames();
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 5), names.len);
    try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", names[0]);
    try std.testing.expectEqualStrings("GEMINI_API_KEY", names[1]);
    try std.testing.expectEqualStrings("MY_CUSTOM_KEY", names[2]);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", names[3]);
    try std.testing.expectEqualStrings("OPENROUTER_API_KEY", names[4]);

    try std.testing.expect(try st.setApiKey("MY_CUSTOM_KEY", null));
    try std.testing.expect((try st.getSavedApiKey("MY_CUSTOM_KEY")) == null);
    try std.testing.expect((try st.resolveApiKey("MY_CUSTOM_KEY")) == null);
}

test "planSigns and resolveCredentials never leak ChatGPT token to custom api_base" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "plansigns");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("OPENAI_API_KEY", "sk-openai-default");
    try env_map.put("GATEWAY_KEY", "sk-gateway");

    const st = AuthStore.init(alloc, io, home, &env_map);

    try std.testing.expect(!st.hasChatGptLogin());
    try std.testing.expect(!st.planSigns(.openai_responses, .auto, RESOURCE, "OPENAI_API_KEY"));
    try std.testing.expect(st.planSigns(.openai_responses, .chatgpt, RESOURCE, "OPENAI_API_KEY"));
    try std.testing.expect(!st.planSigns(.anthropic, .chatgpt, "https://api.anthropic.com", "ANTHROPIC_API_KEY"));
    try std.testing.expect(!st.planSigns(.openai_chat, .chatgpt, RESOURCE, "OPENAI_API_KEY"));

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const future_exp = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0 + 3600.0;
    const auth_json = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": "user-1",
        \\ "accounts": {{
        \\  "user-1": {{
        \\   "subject": "user-1",
        \\   "email": "u@example.com",
        \\   "client_id": "cid-1",
        \\   "access_token": "chatgpt-access-tok",
        \\   "refresh_token": "chatgpt-refresh-tok",
        \\   "expires_at": {d:.1},
        \\   "plan_usage": true
        \\  }}
        \\ }}
        \\}}
        \\
    , .{future_exp});
    defer alloc.free(auth_json);
    try store.writeFileAtomic(alloc, io, apath, auth_json, true);

    try std.testing.expect(st.hasChatGptLogin());

    if (comptime build_options.enable_chatgpt_oauth) {
        try std.testing.expect(st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
        try std.testing.expect(st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1/", "OPENAI_API_KEY"));

        try std.testing.expect(!st.planSigns(.openai_responses, .auto, "https://my-gateway.local/v1", "OPENAI_API_KEY"));
        try std.testing.expect(!st.planSigns(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "OPENAI_API_KEY"));

        try std.testing.expect(!st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1", "GATEWAY_KEY"));

        try std.testing.expect(st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1", "UNSET_CUSTOM_KEY"));

        try std.testing.expect(!st.planSigns(.anthropic, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
        try std.testing.expect(!st.planSigns(.openai_chat, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));

        try std.testing.expect(!st.planSigns(.openai_responses, .api_key, RESOURCE, "OPENAI_API_KEY"));
        try std.testing.expect(!st.planSigns(.openai_responses, .none, RESOURCE, "OPENAI_API_KEY"));

        {
            var c = try st.resolveCredentials(.openai_responses, .auto, RESOURCE, "OPENAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(c.is_chatgpt_plan);
            try std.testing.expectEqualStrings("chatgpt", c.auth_kind);
            try std.testing.expectEqualStrings("chatgpt-access-tok", c.token.?);
        }
    } else {
        try std.testing.expect(!st.planSigns(.openai_responses, .auto, "https://api.openai.com/v1", "OPENAI_API_KEY"));
        {
            var c = try st.resolveCredentials(.openai_responses, .auto, RESOURCE, "OPENAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(!c.is_chatgpt_plan);
            try std.testing.expectEqualStrings("api_key", c.auth_kind);
            try std.testing.expectEqualStrings("sk-openai-default", c.token.?);
        }
        try std.testing.expectError(error.OAuthDisabled, st.resolveCredentials(.openai_responses, .chatgpt, RESOURCE, "OPENAI_API_KEY", false));
        try std.testing.expectError(error.OAuthDisabled, st.loginChatGpt(.{ .no_browser = true, .timeout_s = 1 }));
    }
    {
        var c = try st.resolveCredentials(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "OPENAI_API_KEY", false);
        defer c.deinit(alloc);
        try std.testing.expect(!c.is_chatgpt_plan);
        try std.testing.expectEqualStrings("api_key", c.auth_kind);
        try std.testing.expectEqualStrings("sk-openai-default", c.token.?);
    }
    {
        var c = try st.resolveCredentials(.openai_responses, .none, RESOURCE, "OPENAI_API_KEY", false);
        defer c.deinit(alloc);
        try std.testing.expect(!c.is_chatgpt_plan);
        try std.testing.expectEqualStrings("none", c.auth_kind);
        try std.testing.expect(c.token == null);
    }
}

test "accessToken cached hit, expiry refresh, and terminal refresh_token_reused clearing tokens" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "refresh");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const expected_base = base_url[0 .. base_url.len - 1];
    try std.testing.expectEqualStrings(expected_base, st.authBase());

    try std.testing.expectError(error.NeedLogin, st.accessToken(false));

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const now_s = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0;
    {
        const raw = try std.fmt.allocPrint(alloc,
            \\{{
            \\ "active": "sub-1",
            \\ "accounts": {{
            \\  "sub-1": {{
            \\   "subject": "sub-1",
            \\   "email": "dev@example.com",
            \\   "client_id": "issued-cid",
            \\   "access_token": "cached-tok-1",
            \\   "refresh_token": "rt-1",
            \\   "expires_at": {d:.1},
            \\   "scopes": ["openid", "chatgpt.tokens.use.direct"],
            \\   "plan_usage": true
            \\  }}
            \\ }}
            \\}}
            \\
        , .{now_s + 3600.0});
        defer alloc.free(raw);
        try store.writeFileAtomic(alloc, io, apath, raw, true);
    }

    {
        const tok = try st.accessToken(false);
        defer alloc.free(tok);
        try std.testing.expectEqualStrings("cached-tok-1", tok);
    }

    {
        const near_raw = try std.fmt.allocPrint(alloc,
            \\{{
            \\ "active": "sub-1",
            \\ "accounts": {{
            \\  "sub-1": {{
            \\   "subject": "sub-1",
            \\   "email": "dev@example.com",
            \\   "client_id": "issued-cid",
            \\   "access_token": "expiring-tok",
            \\   "refresh_token": "rt-1",
            \\   "expires_at": {d:.1},
            \\   "scopes": ["openid", "chatgpt.tokens.use.direct"],
            \\   "plan_usage": true
            \\  }}
            \\ }}
            \\}}
            \\
        , .{now_s + 30.0});
        defer alloc.free(near_raw);
        try store.writeFileAtomic(alloc, io, apath, near_raw, true);

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "200 OK",
                    "{\"access_token\":\"rotated-tok-2\",\"refresh_token\":\"rt-2\",\"expires_in\":3600,\"token_type\":\"Bearer\"}",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const tok2 = try st.accessToken(false);
        defer alloc.free(tok2);
        try fut.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqualStrings("rotated-tok-2", tok2);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "POST /api/accounts/oauth/token HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "grant_type=refresh_token") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "client_id=issued-cid") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "refresh_token=rt-1") != null);

        const tok2_cached = try st.accessToken(false);
        defer alloc.free(tok2_cached);
        try std.testing.expectEqualStrings("rotated-tok-2", tok2_cached);
        try std.testing.expect(st.hasChatGptLogin());
    }

    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "500 Internal Server Error",
                    "{\"error\":{\"code\":\"server_error\"}}",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = st.accessToken(true);
        try fut.await(io);
        try std.testing.expectError(error.AuthFailed, res);
        try std.testing.expect(st.hasChatGptLogin());
    }

    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "401 Unauthorized",
                    "{\"error\":{\"code\":\"refresh_token_reused\",\"message\":\"Refresh token was already used\"}}",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = st.accessToken(true);
        try fut.await(io);
        try std.testing.expectError(error.NeedLogin, res);

        try std.testing.expect(!st.hasChatGptLogin());
        var summary = (try st.activeAccountSummary()).?;
        defer summary.deinit(alloc);
        try std.testing.expect(!summary.has_refresh);
        try std.testing.expectEqual(@as(f64, 0.0), summary.expires_at);

        const disk_raw = try store.readFileAllocAuto(alloc, io, apath, 64 * 1024);
        defer alloc.free(disk_raw);
        try std.testing.expect(std.mem.indexOf(u8, disk_raw, "\"client_id\": \"issued-cid\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, disk_raw, "rotated-tok-2") == null);
        try std.testing.expect(std.mem.indexOf(u8, disk_raw, "rt-2") == null);
    }
}

test "checkIdToken valid claims and rejected iss, aud, nonce, expiry, sub" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const now_s: f64 = 1_700_000_000.0;

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"cid-1\",\"exp\":1700003600,\"nonce\":\"n-123\",\"sub\":\"usr-42\",\"email\":\"a@b.com\"}",
        );
        defer alloc.free(tok);

        var claims = try checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s);
        defer claims.deinit(alloc);
        try std.testing.expectEqualStrings("usr-42", claims.sub);
        try std.testing.expectEqualStrings("a@b.com", claims.email.?);
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":[\"other\",\"cid-1\"],\"exp\":1699999950,\"nonce\":\"n-123\",\"sub\":\"usr-99\"}",
        );
        defer alloc.free(tok);

        var claims = try checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s);
        defer claims.deinit(alloc);
        try std.testing.expectEqualStrings("usr-99", claims.sub);
        try std.testing.expect(claims.email == null);
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"cid-1\",\"exp\":1700003600,\"nonce\":\"wrong\",\"sub\":\"usr-42\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"other-cid\",\"exp\":1700003600,\"nonce\":\"n-123\",\"sub\":\"usr-42\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://evil.example.com\",\"aud\":\"cid-1\",\"exp\":1700003600,\"nonce\":\"n-123\",\"sub\":\"usr-42\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"cid-1\",\"exp\":1699999900,\"nonce\":\"n-123\",\"sub\":\"usr-42\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
    }

    {
        const tok = try testMakeJwt(
            alloc,
            "{\"iss\":\"https://auth.openai.com\",\"aud\":\"cid-1\",\"exp\":1700003600,\"nonce\":\"n-123\"}",
        );
        defer alloc.free(tok);
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, tok, "https://auth.openai.com", "cid-1", "n-123", now_s));
        try std.testing.expectError(error.AuthFailed, checkIdToken(alloc, "not-a-jwt", "https://auth.openai.com", "cid-1", "n-123", now_s));
    }
}

test "logoutChatGpt OIDC discovery, token revocation, and local token clear preserving client_id and host_id" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "logout");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const hid = try st.hostId();
    defer alloc.free(hid);

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const auth_json =
        \\{
        \\ "active": "sub-logout",
        \\ "accounts": {
        \\  "sub-logout": {
        \\   "subject": "sub-logout",
        \\   "email": "bye@example.com",
        \\   "client_id": "cid-keep-me",
        \\   "access_token": "tok-to-clear",
        \\   "refresh_token": "rt-to-revoke",
        \\   "id_token": "id-to-clear",
        \\   "expires_at": 1900000000.0,
        \\   "plan_usage": true
        \\  }
        \\ }
        \\}
        \\
    ;
    try store.writeFileAtomic(alloc, io, apath, auth_json, true);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        base_url: []const u8,
        disco_req: ?[]u8 = null,
        revoke_req: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.disco_req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                const body = try std.fmt.allocPrint(
                    ctx.alloc,
                    "{{\"revocation_endpoint\":\"{s}/oauth/revoke\"}}",
                    .{ctx.base_url},
                );
                defer ctx.alloc.free(body);
                try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.revoke_req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                try testWriteHttpResponse(ctx.io, conn, "200 OK", "{}");
            }
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .base_url = base_url };
    var fut = try io.concurrent(SrvCtx.run, .{&sctx});

    const revoked = try st.logoutChatGpt();
    try fut.await(io);
    defer if (sctx.disco_req) |d| alloc.free(d);
    defer if (sctx.revoke_req) |r| alloc.free(r);

    try std.testing.expect(revoked);
    try std.testing.expect(std.mem.indexOf(u8, sctx.disco_req.?, "GET /.well-known/openid-configuration HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, sctx.revoke_req.?, "POST /oauth/revoke HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, sctx.revoke_req.?, "token=rt-to-revoke") != null);
    try std.testing.expect(std.mem.indexOf(u8, sctx.revoke_req.?, "token_type_hint=refresh_token") != null);
    try std.testing.expect(std.mem.indexOf(u8, sctx.revoke_req.?, "client_id=cid-keep-me") != null);

    try std.testing.expect(!st.hasChatGptLogin());
    const hid_after = try st.hostId();
    defer alloc.free(hid_after);
    try std.testing.expectEqualStrings(hid, hid_after);

    const disk_raw = try store.readFileAllocAuto(alloc, io, apath, 64 * 1024);
    defer alloc.free(disk_raw);
    try std.testing.expect(std.mem.indexOf(u8, disk_raw, "\"client_id\": \"cid-keep-me\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, disk_raw, "tok-to-clear") == null);
    try std.testing.expect(std.mem.indexOf(u8, disk_raw, "rt-to-revoke") == null);
    try std.testing.expect(std.mem.indexOf(u8, disk_raw, "id-to-clear") == null);
}

test "loginChatGpt end-to-end loopback PKCE callback, code exchange, and JWT verification" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "login");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var oauth_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer oauth_srv.deinit(io);
    const oauth_port = oauth_srv.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{oauth_port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);

    const NotifyBridge = struct {
        alloc: Allocator,
        io: Io,
        url_ready: Io.Event = .unset,
        auth_url: ?[]u8 = null,

        fn onNotify(ctx_ptr: ?*anyopaque, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            if (std.mem.indexOf(u8, msg, "http://")) |idx| {
                self.auth_url = self.alloc.dupe(u8, msg[idx..]) catch null;
            }
            self.url_ready.set(self.io);
        }
    };

    var bridge = NotifyBridge{ .alloc = alloc, .io = io };
    defer if (bridge.auth_url) |u| alloc.free(u);

    const BrowserSim = struct {
        alloc: Allocator,
        io: Io,
        bridge: *NotifyBridge,
        nonce_out: ?[]u8 = null,
        challenge_out: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            try ctx.bridge.url_ready.wait(ctx.io);
            const url = ctx.bridge.auth_url orelse return error.MissingUrl;
            const q_idx = std.mem.indexOfScalar(u8, url, '?') orelse return error.MissingQuery;
            const qs = url[q_idx + 1 ..];

            var redirect_uri: ?[]u8 = null;
            defer if (redirect_uri) |r| ctx.alloc.free(r);
            var state: ?[]u8 = null;
            defer if (state) |s| ctx.alloc.free(s);

            var it = std.mem.splitScalar(u8, qs, '&');
            while (it.next()) |pair| {
                const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
                const k = try urlDecode(ctx.alloc, pair[0..eq]);
                defer ctx.alloc.free(k);
                const v = try urlDecode(ctx.alloc, pair[eq + 1 ..]);
                if (std.mem.eql(u8, k, "redirect_uri")) {
                    redirect_uri = v;
                } else if (std.mem.eql(u8, k, "state")) {
                    state = v;
                } else if (std.mem.eql(u8, k, "nonce")) {
                    ctx.nonce_out = v;
                } else if (std.mem.eql(u8, k, "code_challenge")) {
                    ctx.challenge_out = v;
                } else {
                    ctx.alloc.free(v);
                }
            }

            const tr = http.Transport.init(ctx.alloc, ctx.io, null);

            const bad_url = try std.fmt.allocPrint(ctx.alloc, "{s}?code=bad&state=wrong&client_id=cid-issued", .{redirect_uri.?});
            defer ctx.alloc.free(bad_url);
            var bad_resp = try tr.get(bad_url, &.{}, null);
            defer bad_resp.deinit(ctx.alloc);
            if (bad_resp.status != 400) return error.ExpectedBadState400;

            const good_url = try std.fmt.allocPrint(ctx.alloc, "{s}?code=auth-code-xyz&state={s}&client_id=cid-issued", .{ redirect_uri.?, state.? });
            defer ctx.alloc.free(good_url);
            var good_resp = try tr.get(good_url, &.{}, null);
            defer good_resp.deinit(ctx.alloc);
            if (good_resp.status != 200) return error.ExpectedOk200;
        }
    };

    const TokenSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        base_url: []const u8,
        browser: *BrowserSim,
        captured: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            ctx.captured = try testReadHttpRequest(ctx.alloc, ctx.io, conn);

            const now_i: i64 = @divFloor(store.nowMs(ctx.io), 1000) + 3600;
            const payload = try std.fmt.allocPrint(
                ctx.alloc,
                "{{\"iss\":\"{s}\",\"aud\":\"cid-issued\",\"exp\":{d},\"nonce\":\"{s}\",\"sub\":\"user-e2e\",\"email\":\"e2e@example.com\"}}",
                .{ ctx.base_url, now_i, ctx.browser.nonce_out.? },
            );
            defer ctx.alloc.free(payload);
            const id_tok = try testMakeJwt(ctx.alloc, payload);
            defer ctx.alloc.free(id_tok);

            const body = try std.fmt.allocPrint(
                ctx.alloc,
                "{{\"access_token\":\"at-e2e\",\"refresh_token\":\"rt-e2e\",\"expires_in\":3600,\"scope\":\"{s}\",\"id_token\":\"{s}\"}}",
                .{ SCOPE, id_tok },
            );
            defer ctx.alloc.free(body);
            try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
        }
    };

    var browser = BrowserSim{ .alloc = alloc, .io = io, .bridge = &bridge };
    defer if (browser.nonce_out) |n| alloc.free(n);
    defer if (browser.challenge_out) |c| alloc.free(c);

    var token_srv = TokenSrv{ .srv = &oauth_srv, .io = io, .alloc = alloc, .base_url = base_url, .browser = &browser };
    defer if (token_srv.captured) |c| alloc.free(c);

    var browser_fut = try io.concurrent(BrowserSim.run, .{&browser});
    var token_fut = try io.concurrent(TokenSrv.run, .{&token_srv});

    var res = try st.loginChatGpt(.{
        .port = 0,
        .no_browser = true,
        .timeout_s = 10,
        .notify_ctx = @ptrCast(&bridge),
        .notify_fn = NotifyBridge.onNotify,
    });
    defer res.deinit(alloc);

    try browser_fut.await(io);
    try token_fut.await(io);

    try std.testing.expectEqualStrings("user-e2e", res.subject);
    try std.testing.expectEqualStrings("e2e@example.com", res.email.?);
    try std.testing.expect(res.plan_usage);
    try std.testing.expect(res.first_sign_in);
    try std.testing.expect(st.hasChatGptLogin());

    const cap = token_srv.captured.?;
    const body_start = (std.mem.indexOf(u8, cap, "\r\n\r\n") orelse unreachable) + 4;
    const form_body = cap[body_start..];
    var verifier_opt: ?[]u8 = null;
    defer if (verifier_opt) |v| alloc.free(v);
    var fit = std.mem.splitScalar(u8, form_body, '&');
    while (fit.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], "code_verifier")) {
            verifier_opt = try urlDecode(alloc, pair[eq + 1 ..]);
        }
    }
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier_opt.?, &digest, .{});
    var chal_buf: [std.base64.url_safe_no_pad.Encoder.calcSize(32)]u8 = undefined;
    const expected_chal = std.base64.url_safe_no_pad.Encoder.encode(&chal_buf, &digest);
    try std.testing.expectEqualStrings(browser.challenge_out.?, expected_chal);
}

test "urlEncode and loginChatGpt busy port fallback + timeout cleanup" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const enc = try urlEncode(alloc, "https://api.openai.com/v1 a+b~c_d-e.f");
    defer alloc.free(enc);
    try std.testing.expectEqualStrings("https%3A%2F%2Fapi.openai.com%2Fv1%20a%2Bb~c_d-e.f", enc);

    const home = try testTmpHome(alloc, io, "busyport");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const busy_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var busy_srv = try busy_addr.listen(io, .{});
    defer busy_srv.deinit(io);
    const busy_port = busy_srv.socket.address.getPort();

    const Capture = struct {
        alloc: Allocator,
        msg: ?[]u8 = null,

        fn cb(ctx_ptr: ?*anyopaque, msg: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            self.msg = self.alloc.dupe(u8, msg) catch null;
        }
    };
    var cap = Capture{ .alloc = alloc };
    defer if (cap.msg) |m| alloc.free(m);

    const st = AuthStore.init(alloc, io, home, null);
    try std.testing.expectError(error.AuthFailed, st.loginChatGpt(.{
        .port = busy_port,
        .no_browser = true,
        .timeout_s = 0,
        .notify_ctx = @ptrCast(&cap),
        .notify_fn = Capture.cb,
    }));

    try std.testing.expect(cap.msg != null);
    const busy_needle = try std.fmt.allocPrint(alloc, "127.0.0.1%3A{d}%2Fauth%2Fcallback", .{busy_port});
    defer alloc.free(busy_needle);
    try std.testing.expect(std.mem.indexOf(u8, cap.msg.?, busy_needle) == null);
    try std.testing.expect(std.mem.indexOf(u8, cap.msg.?, "127.0.0.1%3A") != null);
}

test "two-tier async OAuth refresh returns immediately for 180s TTL and updates auth.json in background" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    waitForAsyncRefresh();
    chatgpt_async_refresh.last_fail_s.store(0, .release);

    const home = try testTmpHome(alloc, io, "async-refresh");
    defer {
        waitForAsyncRefresh();
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);

    const now_s = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0;
    const seed_raw = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": "sub-async",
        \\ "accounts": {{
        \\  "sub-async": {{
        \\   "subject": "sub-async",
        \\   "email": "async@example.com",
        \\   "client_id": "cid-async",
        \\   "access_token": "existing-valid-tok",
        \\   "refresh_token": "rt-async-1",
        \\   "expires_at": {d:.1},
        \\   "scopes": ["openid", "chatgpt.tokens.use.direct"],
        \\   "plan_usage": true
        \\  }}
        \\ }}
        \\}}
        \\
    , .{now_s + 180.0});
    defer alloc.free(seed_raw);
    try store.writeFileAtomic(alloc, io, apath, seed_raw, true);

    var server_responded = std.atomic.Value(bool).init(false);
    const SlowFakeAuth = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        responded: *std.atomic.Value(bool),

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
            defer ctx.alloc.free(req);
            ctx.io.sleep(.fromMilliseconds(100), .awake) catch {};
            try testWriteHttpResponse(
                ctx.io,
                conn,
                "200 OK",
                "{\"access_token\":\"async-rotated-tok\",\"refresh_token\":\"rt-async-2\",\"expires_in\":3600,\"token_type\":\"Bearer\"}",
            );
            ctx.responded.store(true, .release);
        }
    };

    var sctx = SlowFakeAuth{
        .srv = &server,
        .io = io,
        .alloc = alloc,
        .responded = &server_responded,
    };
    var fut = try io.concurrent(SlowFakeAuth.run, .{&sctx});

    const t0 = Io.Clock.awake.now(io);
    const tok1 = try st.accessToken(false);
    defer alloc.free(tok1);
    const elapsed_ms = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();

    try std.testing.expectEqualStrings("existing-valid-tok", tok1);
    try std.testing.expect(elapsed_ms < 80);
    try std.testing.expect(!server_responded.load(.acquire));

    const tok1_dup = try st.accessToken(false);
    defer alloc.free(tok1_dup);
    try std.testing.expectEqualStrings("existing-valid-tok", tok1_dup);

    waitForAsyncRefresh();
    try fut.await(io);
    try std.testing.expect(server_responded.load(.acquire));
    try std.testing.expect(!isAsyncRefreshInflight());

    const tok2 = try st.accessToken(false);
    defer alloc.free(tok2);
    try std.testing.expectEqualStrings("async-rotated-tok", tok2);
    try std.testing.expect(!isAsyncRefreshInflight());

    {
        const fail_home = try testTmpHome(alloc, io, "async-cooldown");
        defer {
            waitForAsyncRefresh();
            chatgpt_async_refresh.last_fail_s.store(0, .release);
            store.deleteTreeAuto(io, fail_home);
            alloc.free(fail_home);
        }
        var fail_env = std.process.Environ.Map.init(alloc);
        defer fail_env.deinit();
        var dead_srv = try listen_addr.listen(io, .{ .reuse_address = true });
        const dead_port = dead_srv.socket.address.getPort();
        dead_srv.deinit(io);
        const dead_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{dead_port});
        defer alloc.free(dead_base);
        try fail_env.put("HANDZ_AUTH_BASE", dead_base);
        try fail_env.put("SSL_CERT_FILE", "/tmp/nonexistent-ca.pem");
        try fail_env.put("SSL_CERT_DIR", "/tmp");

        const fst = AuthStore.init(alloc, io, fail_home, &fail_env);
        const fpath = try fst.authPath(alloc);
        defer alloc.free(fpath);
        try store.writeFileAtomic(alloc, io, fpath, seed_raw, true);

        const ft1 = try fst.accessToken(false);
        defer alloc.free(ft1);
        try std.testing.expectEqualStrings("existing-valid-tok", ft1);
        waitForAsyncRefresh();
        try std.testing.expect(chatgpt_async_refresh.last_fail_s.load(.acquire) > 0);

        const ft2 = try fst.accessToken(false);
        defer alloc.free(ft2);
        try std.testing.expectEqualStrings("existing-valid-tok", ft2);
        try std.testing.expect(!isAsyncRefreshInflight());
    }
}

test "CallbackServer times out stalled speculative preconnects, aborts active clients on stop, and validates revocation_endpoint" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(isValidRevocationEndpoint("https://auth.openai.com", "https://auth.openai.com/oauth/revoke"));
    try std.testing.expect(!isValidRevocationEndpoint("https://auth.openai.com", "http://auth.openai.com/oauth/revoke"));
    try std.testing.expect(!isValidRevocationEndpoint("https://auth.openai.com", "https://evil.example.com/oauth/revoke"));
    try std.testing.expect(!isValidRevocationEndpoint("https://auth.openai.com", "https://auth.openai.com:8443/oauth/revoke"));
    try std.testing.expect(isValidRevocationEndpoint("http://127.0.0.1:9999", "http://127.0.0.1:9999/oauth/revoke"));
    try std.testing.expect(!isValidRevocationEndpoint("http://127.0.0.1:9999", "http://127.0.0.1:8888/oauth/revoke"));

    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try listen_addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();

        var cb_ctx = CallbackServer{
            .allocator = alloc,
            .io = io,
            .server = &server,
            .expected_state = "st-ok",
            .read_timeout_ms = 80,
        };
        defer cb_ctx.deinit();

        var cb_fut = try io.concurrent(CallbackServer.serve, .{&cb_ctx});

        const connect_addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const preconn = try connect_addr.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer preconn.close(io);

        const tr = http.Transport.init(alloc, io, null);
        const cb_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}{s}?code=good-code&state=st-ok&client_id=cid-1", .{ port, CALLBACK_PATH });
        defer alloc.free(cb_url);
        var resp = try tr.get(cb_url, &.{}, null);
        defer resp.deinit(alloc);

        cb_fut.await(io);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("good-code", cb_ctx.code.?);
    }

    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try listen_addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();

        var cb_ctx = CallbackServer{
            .allocator = alloc,
            .io = io,
            .server = &server,
            .expected_state = "st-abort",
            .read_timeout_ms = 5_000,
        };
        defer cb_ctx.deinit();

        var cb_fut = try io.concurrent(CallbackServer.serve, .{&cb_ctx});

        const connect_addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const stalled = try connect_addr.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer stalled.close(io);

        io.sleep(.fromMilliseconds(25), .awake) catch {};

        const t0 = Io.Clock.awake.now(io);
        cb_ctx.stopAndAbort(port);
        cb_fut.await(io);
        try std.testing.expect(t0.untilNow(io, .awake).toMilliseconds() < 1000);
    }
}

test "logoutChatGpt propagates unreadable and corrupt auth.json errors truthfully" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "logout-err");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const st = AuthStore.init(alloc, io, home, null);

    // 1. Missing auth.json: already signed out -> returns true.
    try std.testing.expect(try st.logoutChatGpt());

    // 2. Corrupt JSON in auth.json: must return an error, NOT true.
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    try store.writeFileAtomic(alloc, io, apath, "{corrupt json", true);
    try std.testing.expect(std.meta.isError(st.logoutChatGpt()));

    // 3. Unreadable auth.json (directory at auth.json path -> IsDir): must return an error, NOT true.
    store.deleteFileAuto(io, apath);
    try store.ensureDir(io, apath);
    try std.testing.expectError(error.IsDir, st.logoutChatGpt());
}

test "refreshLocked returns in-memory rotated token when saveAuthObj fails after token rotation" {
    if (comptime !build_options.enable_chatgpt_oauth) return;
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    if (comptime builtin.link_libc) {
        if (std.c.geteuid() == 0) return;
    }
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "save-fail-tok");
    defer {
        Io.Dir.cwd().setFilePermissions(io, home, Io.File.Permissions.fromMode(0o700), .{}) catch {};
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const base_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(base_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_AUTH_BASE", base_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);

    const now_s = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0;
    const seed_raw = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": "sub-savefail",
        \\ "accounts": {{
        \\  "sub-savefail": {{
        \\   "subject": "sub-savefail",
        \\   "email": "sf@example.com",
        \\   "client_id": "cid-sf",
        \\   "access_token": "old-tok",
        \\   "refresh_token": "rt-old",
        \\   "expires_at": {d:.1},
        \\   "scopes": ["openid", "chatgpt.tokens.use.direct"],
        \\   "plan_usage": true
        \\  }}
        \\ }}
        \\}}
        \\
    , .{now_s + 10.0});
    defer alloc.free(seed_raw);
    try store.writeFileAtomic(alloc, io, apath, seed_raw, true);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        home_dir: []const u8,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
            ctx.alloc.free(req);
            // Make home read-only while refresh is in flight so saveAuthObj fails with AccessDenied.
            try Io.Dir.cwd().setFilePermissions(ctx.io, ctx.home_dir, Io.File.Permissions.fromMode(0o500), .{});
            try testWriteHttpResponse(
                ctx.io,
                conn,
                "200 OK",
                "{\"access_token\":\"inmem-rotated-tok\",\"refresh_token\":\"rt-new\",\"expires_in\":3600,\"token_type\":\"Bearer\"}",
            );
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .home_dir = home };
    var fut = try io.concurrent(SrvCtx.run, .{&sctx});

    const tok = try st.accessToken(false);
    defer alloc.free(tok);
    try fut.await(io);

    // Restore permissions before cleanup and verify we received the rotated token in memory.
    Io.Dir.cwd().setFilePermissions(io, home, Io.File.Permissions.fromMode(0o700), .{}) catch {};
    try std.testing.expectEqualStrings("inmem-rotated-tok", tok);
}

test "loginGrokDeviceCode handles pending, slow_down, JWT email, expired_token, and access_denied" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "grok-device");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    if (comptime !build_options.enable_grok_oauth) {
        const st = AuthStore.init(alloc, io, home, null);
        try std.testing.expectError(error.OAuthDisabled, st.loginGrokDeviceCode(true));
        return;
    }

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const issuer_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/", .{port});
    defer alloc.free(issuer_url);
    const expected_issuer = issuer_url[0 .. issuer_url.len - 1];

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_GROK_AUTH_ISSUER", issuer_url);
    try env_map.put("HANDZ_GROK_POLL_MS", "2");
    try env_map.put("HANDZ_GROK_CLIENT_VERSION", "1.9.9");

    const st = AuthStore.init(alloc, io, home, &env_map);
    try std.testing.expectEqualStrings(expected_issuer, st.grokIssuer());
    try std.testing.expect(try st.setApiKey("OPENAI_API_KEY", "sk-keep-me"));

    // 1. Happy path: device code -> authorization_pending -> slow_down -> 200 OK with JWT email.
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            device_req: ?[]u8 = null,
            poll_reqs: [3]?[]u8 = @splat(null),

            fn deinit(ctx: *@This()) void {
                if (ctx.device_req) |r| ctx.alloc.free(r);
                for (ctx.poll_reqs) |p| if (p) |r| ctx.alloc.free(r);
            }

            fn run(ctx: *@This()) !void {
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.device_req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    try testWriteHttpResponse(
                        ctx.io,
                        conn,
                        "200 OK",
                        "{\"device_code\":\"dev-123\",\"user_code\":\"ABCD-EFGH\",\"verification_uri\":\"https://auth.x.ai/activate\",\"verification_uri_complete\":\"https://auth.x.ai/activate?user_code=ABCD-EFGH\",\"expires_in\":600,\"interval\":5}",
                    );
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.poll_reqs[0] = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"authorization_pending\"}");
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.poll_reqs[1] = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"slow_down\"}");
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.poll_reqs[2] = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    const id_tok = try testMakeJwt(ctx.alloc, "{\"sub\":\"grok-u1\",\"email\":\"grok@example.com\"}");
                    defer ctx.alloc.free(id_tok);
                    const body = try std.fmt.allocPrint(
                        ctx.alloc,
                        "{{\"access_token\":\"grok-at-1\",\"refresh_token\":\"grok-rt-1\",\"expires_in\":3600,\"id_token\":\"{s}\"}}",
                        .{id_tok},
                    );
                    defer ctx.alloc.free(body);
                    try testWriteHttpResponse(ctx.io, conn, "200 OK", body);
                }
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        defer sctx.deinit();
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        var res = try st.loginGrokDeviceCode(true);
        defer res.deinit(alloc);
        try fut.await(io);

        try std.testing.expectEqualStrings("grok@example.com", res.email.?);
        try std.testing.expectEqualStrings(expected_issuer, res.issuer);
        try std.testing.expect(res.expires_at > @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0);
        try std.testing.expect(st.hasGrokLogin());

        try std.testing.expect(std.mem.indexOf(u8, sctx.device_req.?, "POST /oauth2/device/code HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.device_req.?, "client_id=" ++ GROK_CLIENT_ID) != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.device_req.?, "x-grok-client-version: 1.9.9") != null);
        for (sctx.poll_reqs) |p| {
            try std.testing.expect(std.mem.indexOf(u8, p.?, "POST /oauth2/token HTTP/1.1") != null);
            try std.testing.expect(std.mem.indexOf(u8, p.?, "device_code=dev-123") != null);
            try std.testing.expect(std.mem.indexOf(u8, p.?, "client_id=" ++ GROK_CLIENT_ID) != null);
        }

        var status = (try st.grokStatus()).?;
        defer status.deinit(alloc);
        try std.testing.expectEqualStrings("grok@example.com", status.email.?);
        try std.testing.expectEqualStrings(expected_issuer, status.issuer);
        try std.testing.expect(!status.expired);
        try std.testing.expect(status.has_refresh);

        // Verify 0600 permissions and isolation alongside saved API keys.
        const apath = try st.authPath(alloc);
        defer alloc.free(apath);
        {
            const f = try store.openFileAuto(io, apath, .{ .mode = .read_only });
            defer f.close(io);
            const stat = try f.stat(io);
            try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
        }
        const saved_key = (try st.getSavedApiKey("OPENAI_API_KEY")).?;
        defer alloc.free(saved_key);
        try std.testing.expectEqualStrings("sk-keep-me", saved_key);
    }

    // 2. expired_token -> DeviceCodeExpired, access_denied -> LoginDenied.
    inline for (.{
        .{ "expired_token", error.DeviceCodeExpired },
        .{ "access_denied", error.LoginDenied },
    }) |case| {
        const SrvErr = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            err_code: []const u8,

            fn run(ctx: *@This()) !void {
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    try testWriteHttpResponse(
                        ctx.io,
                        conn,
                        "200 OK",
                        "{\"device_code\":\"dev-err\",\"user_code\":\"WXYZ-1234\",\"verification_uri\":\"https://auth.x.ai/activate\",\"expires_in\":600,\"interval\":1}",
                    );
                }
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req);
                    const body = try std.fmt.allocPrint(ctx.alloc, "{{\"error\":\"{s}\"}}", .{ctx.err_code});
                    defer ctx.alloc.free(body);
                    try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", body);
                }
            }
        };
        var sctx = SrvErr{ .srv = &server, .io = io, .alloc = alloc, .err_code = case[0] };
        var fut = try io.concurrent(SrvErr.run, .{&sctx});
        const res = st.loginGrokDeviceCode(true);
        try fut.await(io);
        try std.testing.expectError(case[1], res);
    }
}

test "grokAccessToken refresh, rotation recovery, terminal invalid_grant clearing, async refresh, and logoutGrok" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "grok-refresh");
    defer {
        waitForAsyncRefresh();
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    // Truthful logoutGrok behavior even when OAuth is compiled out.
    {
        const st_plain = AuthStore.init(alloc, io, home, null);
        try std.testing.expect(!(try st_plain.logoutGrok()));

        const apath = try st_plain.authPath(alloc);
        defer alloc.free(apath);
        try store.writeFileAtomic(alloc, io, apath, "{corrupt json", true);
        try std.testing.expect(std.meta.isError(st_plain.logoutGrok()));

        store.deleteFileAuto(io, apath);
        try store.ensureDir(io, apath);
        try std.testing.expectError(error.IsDir, st_plain.logoutGrok());
        store.deleteTreeAuto(io, apath);
    }

    if (comptime !build_options.enable_grok_oauth) {
        const st_off = AuthStore.init(alloc, io, home, null);
        try std.testing.expectError(error.OAuthDisabled, st_off.grokAccessToken(false));
        return;
    }

    waitForAsyncRefresh();
    grok_async_refresh.last_fail_s.store(0, .release);
    grok_async_refresh.last_success_s.store(0, .release);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const issuer_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(issuer_url);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_GROK_AUTH_ISSUER", issuer_url);

    const st = AuthStore.init(alloc, io, home, &env_map);
    const apath = try st.authPath(alloc);
    defer alloc.free(apath);

    try std.testing.expectError(error.NeedLogin, st.grokAccessToken(false));

    const now_s: i64 = @divFloor(store.nowMs(io), 1000);
    const writeGrokSeed = struct {
        fn call(a: Allocator, io_in: Io, path: []const u8, at: []const u8, rt: []const u8, exp: i64, iss: []const u8) !void {
            const raw = try std.fmt.allocPrint(a,
                \\{{
                \\ "active": null,
                \\ "accounts": {{}},
                \\ "api_keys": {{ "XAI_API_KEY": "xai-saved-key" }},
                \\ "grok": {{
                \\  "access_token": "{s}",
                \\  "refresh_token": "{s}",
                \\  "expires_at": {d},
                \\  "email": "grok@example.com",
                \\  "issuer": "{s}",
                \\  "client_id": "{s}"
                \\ }}
                \\}}
                \\
            , .{ at, rt, exp, iss, GROK_CLIENT_ID });
            defer a.free(raw);
            try store.writeFileAtomic(a, io_in, path, raw, true);
        }
    }.call;

    // 1. Cached fresh token (TTL > 600s) returns immediately without HTTP.
    try writeGrokSeed(alloc, io, apath, "grok-cached-1", "grok-rt-1", now_s + 3600, issuer_url);
    {
        const tok = try st.grokAccessToken(false);
        defer alloc.free(tok);
        try std.testing.expectEqualStrings("grok-cached-1", tok);
        try std.testing.expect(!isAsyncRefreshInflight());
    }

    // 2. Expiring token (TTL <= 60s) performs synchronous refresh and persists rotated tokens.
    try writeGrokSeed(alloc, io, apath, "grok-old", "grok-rt-1", now_s + 20, issuer_url);
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "200 OK",
                    "{\"access_token\":\"grok-rot-2\",\"refresh_token\":\"grok-rt-2\",\"expires_in\":3600}",
                );
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const tok = try st.grokAccessToken(false);
        defer alloc.free(tok);
        try fut.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqualStrings("grok-rot-2", tok);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "POST /oauth2/token HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "grant_type=refresh_token") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "refresh_token=grok-rt-1") != null);
    }

    // 3. Rotated-token recovery on invalid_grant: if disk rotated while HTTP was in flight, return disk's fresh token.
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            apath: []const u8,
            now_s: i64,
            iss: []const u8,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                try writeGrokSeed(ctx.alloc, ctx.io, ctx.apath, "grok-disk-rotated", "grok-rt-3", ctx.now_s + 3600, ctx.iss);
                try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", "{\"error\":\"invalid_grant\"}");
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .apath = apath, .now_s = now_s, .iss = issuer_url };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const tok = try st.grokAccessToken(true);
        defer alloc.free(tok);
        try fut.await(io);

        try std.testing.expectEqualStrings("grok-disk-rotated", tok);
        try std.testing.expect(st.hasGrokLogin());
    }

    // 4. Two-tier async background refresh for 180s TTL returns immediately and updates auth.json in background.
    try writeGrokSeed(alloc, io, apath, "grok-valid-180", "grok-rt-async-1", now_s + 180, issuer_url);
    {
        var server_responded = std.atomic.Value(bool).init(false);
        const SlowSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            responded: *std.atomic.Value(bool),

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                defer ctx.alloc.free(req);
                ctx.io.sleep(.fromMilliseconds(80), .awake) catch {};
                try testWriteHttpResponse(
                    ctx.io,
                    conn,
                    "200 OK",
                    "{\"access_token\":\"grok-async-rot\",\"refresh_token\":\"grok-rt-async-2\",\"expires_in\":3600}",
                );
                ctx.responded.store(true, .release);
            }
        };
        var sctx = SlowSrv{ .srv = &server, .io = io, .alloc = alloc, .responded = &server_responded };
        var fut = try io.concurrent(SlowSrv.run, .{&sctx});

        const t0 = Io.Clock.awake.now(io);
        const tok1 = try st.grokAccessToken(false);
        defer alloc.free(tok1);
        try std.testing.expectEqualStrings("grok-valid-180", tok1);
        try std.testing.expect(t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < 70);

        waitForAsyncRefresh();
        try fut.await(io);
        try std.testing.expect(server_responded.load(.acquire));

        const tok2 = try st.grokAccessToken(false);
        defer alloc.free(tok2);
        try std.testing.expectEqualStrings("grok-async-rot", tok2);
    }

    // 5. Confirmed terminal invalid_grant / invalid_client clears "grok" entry and returns NeedLogin while preserving api_keys.
    try std.testing.expect(isGrokTerminalRefreshError("invalid_grant"));
    try std.testing.expect(isGrokTerminalRefreshError("invalid_client"));
    try std.testing.expect(!isGrokTerminalRefreshError("server_error"));
    inline for (.{ "invalid_grant", "invalid_client" }) |term_code| {
        try writeGrokSeed(alloc, io, apath, "grok-term-tok", "grok-rt-term", now_s + 3600, issuer_url);
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            code: []const u8,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req = try testReadHttpRequest(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req);
                const body = try std.fmt.allocPrint(ctx.alloc, "{{\"error\":\"{s}\"}}", .{ctx.code});
                defer ctx.alloc.free(body);
                try testWriteHttpResponse(ctx.io, conn, "400 Bad Request", body);
            }
        };
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .code = term_code };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const res = st.grokAccessToken(true);
        try fut.await(io);
        try std.testing.expectError(error.NeedLogin, res);
        try std.testing.expect(!st.hasGrokLogin());
        try std.testing.expect((try st.grokStatus()) == null);
        const saved = (try st.getSavedApiKey("XAI_API_KEY")).?;
        defer alloc.free(saved);
        try std.testing.expectEqualStrings("xai-saved-key", saved);
    }

    // 6. logoutGrok removes "grok" entry and returns true, then false when already signed out.
    try writeGrokSeed(alloc, io, apath, "grok-bye", "grok-rt-bye", now_s + 3600, issuer_url);
    try std.testing.expect(st.hasGrokLogin());
    try std.testing.expect(try st.logoutGrok());
    try std.testing.expect(!st.hasGrokLogin());
    try std.testing.expect(!(try st.logoutGrok()));
}

test "grokPlanSigns strict host confinement and resolveCredentials routing" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const home = try testTmpHome(alloc, io, "grok-plansigns");
    defer {
        store.deleteTreeAuto(io, home);
        alloc.free(home);
    }

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("XAI_API_KEY", "xai-env-key");
    try env_map.put("CUSTOM_XAI_KEY", "xai-custom-key");

    const st = AuthStore.init(alloc, io, home, &env_map);

    try std.testing.expect(!st.hasGrokLogin());
    try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, GROK_API_BASE, "XAI_API_KEY"));
    try std.testing.expect(st.grokPlanSigns(.openai_responses, .grok, GROK_API_BASE, "XAI_API_KEY"));
    try std.testing.expect(!st.grokPlanSigns(.anthropic, .grok, GROK_API_BASE, "XAI_API_KEY"));
    try std.testing.expect(!st.grokPlanSigns(.openai_chat, .grok, GROK_API_BASE, "XAI_API_KEY"));

    const apath = try st.authPath(alloc);
    defer alloc.free(apath);
    const future_exp: i64 = @divFloor(store.nowMs(io), 1000) + 3600;
    const auth_json = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": null,
        \\ "accounts": {{}},
        \\ "grok": {{
        \\  "access_token": "grok-oauth-tok",
        \\  "refresh_token": "grok-oauth-rt",
        \\  "expires_at": {d},
        \\  "email": "grok@example.com",
        \\  "issuer": "{s}",
        \\  "client_id": "{s}"
        \\ }}
        \\}}
        \\
    , .{ future_exp, GROK_ISSUER, GROK_CLIENT_ID });
    defer alloc.free(auth_json);
    try store.writeFileAtomic(alloc, io, apath, auth_json, true);

    try std.testing.expect(st.hasGrokLogin());

    if (comptime build_options.enable_grok_oauth) {
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, "https://api.x.ai/v1", "XAI_API_KEY"));
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, "https://api.x.ai/v1/", "XAI_API_KEY"));
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, "https://cli-chat-proxy.grok.com/v1", "XAI_API_KEY"));
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, "https://cli-chat-proxy.grok.com/v1/", "XAI_API_KEY"));

        // Strict host confinement: never send Grok OAuth token to OpenAI or lookalike/arbitrary hosts.
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://api.openai.com/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://api.x.ai.evil.com/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "http://api.x.ai/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://cli-chat-proxy.grok.com.evil.com/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "http://127.0.0.1:8080/v1", "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "", "XAI_API_KEY"));

        // Custom api_key_env resolving to a key suppresses auto Grok OAuth; unset custom env still allows it.
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, GROK_API_BASE, "CUSTOM_XAI_KEY"));
        try std.testing.expect(st.grokPlanSigns(.openai_responses, .auto, GROK_API_BASE, "UNSET_CUSTOM_KEY"));

        // Non-responses providers and explicit api_key/none modes never use Grok OAuth.
        try std.testing.expect(!st.grokPlanSigns(.anthropic, .auto, GROK_API_BASE, "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_chat, .auto, GROK_API_BASE, "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .api_key, GROK_API_BASE, "XAI_API_KEY"));
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .none, GROK_API_BASE, "XAI_API_KEY"));

        // Auto mode on api.x.ai/v1 routes to GROK_PROXY_API_BASE with Grok OAuth token.
        {
            var c = try st.resolveCredentials(.openai_responses, .auto, GROK_API_BASE, "XAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(c.is_grok_plan);
            try std.testing.expect(!c.is_chatgpt_plan);
            try std.testing.expectEqualStrings("grok", c.auth_kind);
            try std.testing.expectEqualStrings("grok-oauth-tok", c.token.?);
            try std.testing.expectEqualStrings(GROK_PROXY_API_BASE, c.effective_api_base.?);
        }
    } else {
        try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, GROK_API_BASE, "XAI_API_KEY"));
        {
            var c = try st.resolveCredentials(.openai_responses, .auto, GROK_API_BASE, "XAI_API_KEY", false);
            defer c.deinit(alloc);
            try std.testing.expect(!c.is_grok_plan);
            try std.testing.expectEqualStrings("api_key", c.auth_kind);
            try std.testing.expectEqualStrings("xai-env-key", c.token.?);
            try std.testing.expect(c.effective_api_base == null);
        }
        try std.testing.expectError(error.OAuthDisabled, st.resolveCredentials(.openai_responses, .grok, GROK_API_BASE, "XAI_API_KEY", false));
    }

    // Explicit --auth api_key uses XAI_API_KEY and does not set is_grok_plan or effective_api_base.
    {
        var c = try st.resolveCredentials(.openai_responses, .api_key, GROK_API_BASE, "XAI_API_KEY", false);
        defer c.deinit(alloc);
        try std.testing.expect(!c.is_grok_plan);
        try std.testing.expect(!c.is_chatgpt_plan);
        try std.testing.expectEqualStrings("api_key", c.auth_kind);
        try std.testing.expectEqualStrings("xai-env-key", c.token.?);
        try std.testing.expect(c.effective_api_base == null);
    }

    // Explicit --auth grok / --auth chatgpt fail closed on cross-provider, untrusted, non-443, userinfo, and plaintext hosts.
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "https://api.openai.com/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "https://evil.com/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "http://cli-chat-proxy.grok.com/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "https://cli-chat-proxy.grok.com:8443/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .grok, "https://user:pass@cli-chat-proxy.grok.com/v1", "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.anthropic, .grok, GROK_API_BASE, "XAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .chatgpt, GROK_API_BASE, "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .chatgpt, "https://evil.com/v1", "OPENAI_API_KEY", false));
    try std.testing.expectError(error.InvalidOAuthEndpoint, st.resolveCredentials(.openai_responses, .chatgpt, "http://api.openai.com/v1", "OPENAI_API_KEY", false));
    try std.testing.expect(st.grokPlanSigns(.openai_responses, .grok, "http://127.0.0.1:9999/v1", "XAI_API_KEY"));
    try std.testing.expect(st.planSigns(.openai_responses, .chatgpt, "http://127.0.0.1:9999/v1", "OPENAI_API_KEY"));
    try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://cli-chat-proxy.grok.com:8443/v1", "XAI_API_KEY"));
    try std.testing.expect(!st.grokPlanSigns(.openai_responses, .auto, "https://user:pass@cli-chat-proxy.grok.com/v1", "XAI_API_KEY"));

    // Untrusted giant expires_in is rejected cleanly without float-to-int overflow.
    {
        var aa = std.heap.ArenaAllocator.init(alloc);
        defer aa.deinit();
        var grok_obj: json_util.ObjectMap = .empty;
        const bad_tok = try json_util.parseLeaky(aa.allocator(), "{\"access_token\":\"tok\",\"expires_in\":1e30}");
        try std.testing.expectError(error.AuthFailed, applyGrokTokenResponse(aa.allocator(), &grok_obj, bad_tok, GROK_ISSUER, GROK_CLIENT_ID, 1_700_000_000.0));
    }

    // Plaintext remote issuer in auth.json is ignored in favor of GROK_ISSUER.
    {
        var aa = std.heap.ArenaAllocator.init(alloc);
        defer aa.deinit();
        const plain_st = AuthStore.init(alloc, io, home, null);
        const bad_iss = try json_util.parseLeaky(aa.allocator(), "{\"issuer\":\"http://evil.example\"}");
        try std.testing.expectEqualStrings(GROK_ISSUER, plain_st.effectiveGrokIssuer(bad_iss));
        const ok_loop = try json_util.parseLeaky(aa.allocator(), "{\"issuer\":\"http://127.0.0.1:1234\"}");
        try std.testing.expectEqualStrings("http://127.0.0.1:1234", plain_st.effectiveGrokIssuer(ok_loop));
    }

    // Access-token-only Grok login (no refresh_token) with 30s remaining TTL stays consistent across hasGrokLogin and grokAccessToken.
    if (comptime build_options.enable_grok_oauth) {
        const soon_exp: i64 = @divFloor(store.nowMs(io), 1000) + 30;
        const short_json = try std.fmt.allocPrint(alloc,
            \\{{ "active": null, "accounts": {{}}, "grok": {{ "access_token": "grok-short-only", "expires_at": {d}, "issuer": "{s}", "client_id": "{s}" }} }}
        , .{ soon_exp, GROK_ISSUER, GROK_CLIENT_ID });
        defer alloc.free(short_json);
        try store.writeFileAtomic(alloc, io, apath, short_json, true);
        try std.testing.expect(st.hasGrokLogin());
        const tok = try st.grokAccessToken(false);
        defer alloc.free(tok);
        try std.testing.expectEqualStrings("grok-short-only", tok);
    }
}
