const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;

const http = @import("../http.zig");
const util = @import("util.zig");
const auth_store = @import("store.zig");

const AuthStore = auth_store.AuthStore;
const AuthError = util.AuthError;
const GrokLoginError = util.GrokLoginError;
const Value = util.Value;

pub const GROK_ISSUER = "https://auth.x.ai";
pub const GROK_CLIENT_ID = "b1a00492-073a-47ea-816f-4c329264a828";
pub const GROK_SCOPE = "openid profile email offline_access grok-cli:access api:access conversations:read conversations:write workspaces:read workspaces:write";
pub const GROK_PROXY_API_BASE = "https://cli-chat-proxy.grok.com/v1";
pub const GROK_API_BASE = "https://api.x.ai/v1";
pub const GROK_DEVICE_GRANT_TYPE = "urn:ietf:params:oauth:grant-type:device_code";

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

pub const AppliedGrokTokens = struct {
    access_token: []const u8,
    expires_at: i64,
};

pub fn effectiveGrokIssuer(self: AuthStore, grok_val: Value) []const u8 {
    if (self.environ_map) |em| {
        if (em.get("HANDZ_GROK_AUTH_ISSUER")) |v| {
            const trimmed = std.mem.trimEnd(u8, v, "/");
            if (trimmed.len > 0 and util.isValidIssuerUrl(trimmed)) return trimmed;
        }
    }
    if (json_util.getString(grok_val, "issuer")) |iss| {
        const trimmed = std.mem.trimEnd(u8, iss, "/");
        if (trimmed.len > 0 and util.isValidIssuerUrl(trimmed)) return trimmed;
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

fn postGrokForm(self: AuthStore, url: []const u8, form_body: []const u8) !http.HttpResponse {
    const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
    const hdrs = [_]http.RawHeader{
        .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "x-grok-client-version", .value = grokClientVersion(self) },
    };
    return transport.request(.POST, url, .{
        .headers = &hdrs,
        .body = form_body,
        .socket_timeout_ms = util.OAUTH_HTTP_TIMEOUT_MS,
    });
}

pub fn hasGrokLogin(self: AuthStore) bool {
    return self.hasIsolatedLogin("grok");
}

pub fn grokStatus(self: AuthStore) !?GrokAccountStatus {
    var fields = (try self.isolatedStatusFields("grok", true, "email")) orelse return null;
    errdefer fields.deinit(self.allocator);

    const issuer = fields.issuer orelse try self.allocator.dupe(u8, GROK_ISSUER);
    fields.issuer = null;
    const email = fields.identity;
    fields.identity = null;

    return .{
        .email = email,
        .issuer = issuer,
        .expires_at = fields.expires_at,
        .expired = fields.expired,
        .has_refresh = fields.has_refresh,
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
    return (try self.logoutIsolated("grok", null)) == .removed;
}

/// Returns a valid Grok OAuth access token with two-tier sync/async refresh.
pub fn grokAccessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
    if (comptime !build_options.enable_grok_oauth) return error.OAuthDisabled;
    const res = try self.isolatedAccessToken("grok", force_refresh, .grok, null, null, refreshGrokObject);
    return res.token;
}

pub fn refreshGrokLocked(self: AuthStore, force_refresh: bool, margin_s: f64, seen_token: ?[]const u8) AuthError![]u8 {
    const res = try self.refreshIsolatedLocked("grok", force_refresh, margin_s, seen_token, null, null, refreshGrokObject);
    return res.token;
}

pub fn refreshGrokObject(self: AuthStore, aa: Allocator, obj: *json_util.ObjectMap) AuthError!void {
    const grok_val = Value{ .object = obj.* };
    const rt = json_util.getString(grok_val, "refresh_token") orelse return error.NeedLogin;
    if (rt.len == 0) return error.NeedLogin;

    const issuer = effectiveGrokIssuer(self, grok_val);
    const client_id = if (json_util.getString(grok_val, "client_id")) |cid|
        (if (cid.len > 0) cid else GROK_CLIENT_ID)
    else
        GROK_CLIENT_ID;

    const form_body = try util.encodeForm(aa, &.{
        .{ .key = "grant_type", .val = "refresh_token" },
        .{ .key = "refresh_token", .val = rt },
        .{ .key = "client_id", .val = client_id },
    });
    const token_url = try std.fmt.allocPrint(aa, "{s}/oauth2/token", .{issuer});

    var resp = postGrokForm(self, token_url, form_body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    defer resp.deinit(self.allocator);

    if (resp.status < 200 or resp.status >= 300) {
        const code = try core.errors.extractErrorCode(aa, resp.body);
        if (util.isGrokTerminalRefreshError(code)) return error.NeedLogin;
        return error.AuthFailed;
    }

    const token_val = json_util.parseLeaky(aa, resp.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    _ = try applyGrokTokenResponse(aa, obj, token_val, issuer, client_id, self.nowSec());
}

/// Runs the xAI Grok RFC 8628 OAuth 2.0 Device Authorization Grant sign-in flow.
pub fn loginGrokDeviceCode(self: AuthStore, stderr_out: bool) GrokLoginError!GrokLoginResult {
    if (comptime !build_options.enable_grok_oauth) return error.OAuthDisabled;

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const issuer = self.grokIssuer();
    if (!util.isValidIssuerUrl(issuer)) return error.InvalidOAuthEndpoint;
    const device_url = try std.fmt.allocPrint(aa, "{s}/oauth2/device/code", .{issuer});
    const device_form = try util.encodeForm(aa, &.{
        .{ .key = "client_id", .val = GROK_CLIENT_ID },
        .{ .key = "scope", .val = GROK_SCOPE },
    });

    var dev_resp = postGrokForm(self, device_url, device_form) catch |err| switch (err) {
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
    const env_poll_ms = self.oauthPollOverrideMs("HANDZ_GROK_POLL_MS");

    const display_url = verification_uri_complete orelse verification_uri;
    {
        var buf: [1024]u8 = undefined;
        var w: Io.File.Writer = .initStreaming(if (stderr_out) .stderr() else .stdout(), self.io, &buf);
        w.interface.print(
            "Continue with Grok in your browser:\n  {s}\nEnter code: {s}\n",
            .{ display_url, user_code },
        ) catch {};
        w.interface.flush() catch {};
    }

    const token_url = try std.fmt.allocPrint(aa, "{s}/oauth2/token", .{issuer});
    const poll_form = try util.encodeForm(aa, &.{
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

        var poll_resp = postGrokForm(self, token_url, poll_form) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        defer poll_resp.deinit(self.allocator);

        if (poll_resp.status >= 200 and poll_resp.status < 300) {
            const token_val = json_util.parseLeaky(aa, poll_resp.body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.AuthFailed,
            };
            return persistGrokTokensUnderLock(self, issuer, GROK_CLIENT_ID, token_val);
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

const PersistGrokCtx = struct {
    issuer: []const u8,
    client_id: []const u8,
    token_val: Value,
};

fn persistGrokApply(sa: Allocator, obj: *json_util.ObjectMap, _: ?Value, ctx: PersistGrokCtx, now_s: f64) AuthError!void {
    _ = try applyGrokTokenResponse(sa, obj, ctx.token_val, ctx.issuer, ctx.client_id, now_s);
}

fn persistGrokExtract(allocator: Allocator, obj_val: Value, ctx: PersistGrokCtx) Allocator.Error!GrokLoginResult {
    const out_issuer = try allocator.dupe(u8, ctx.issuer);
    errdefer allocator.free(out_issuer);
    const out_email: ?[]u8 = if (json_util.getString(obj_val, "email")) |em|
        (if (em.len > 0) try allocator.dupe(u8, em) else null)
    else
        null;
    return .{
        .email = out_email,
        .issuer = out_issuer,
        .expires_at = json_util.getFloat(obj_val, "expires_at") orelse 0.0,
    };
}

fn persistGrokTokensUnderLock(
    self: AuthStore,
    issuer: []const u8,
    client_id: []const u8,
    token_val: Value,
) AuthError!GrokLoginResult {
    return self.persistIsolatedUnderLock(
        "grok",
        GrokLoginResult,
        PersistGrokCtx{
            .issuer = issuer,
            .client_id = client_id,
            .token_val = token_val,
        },
        persistGrokApply,
        persistGrokExtract,
    );
}

pub fn applyGrokTokenResponse(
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
        if (id_tok.len > 0) email_opt = try util.extractJwtEmailLeaky(aa, id_tok);
    }
    if (email_opt == null) {
        email_opt = try util.extractJwtEmailLeaky(aa, access_token);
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
