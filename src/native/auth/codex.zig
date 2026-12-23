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
const ResolvedCreds = auth_store.ResolvedCreds;
const AuthError = util.AuthError;
const GrokLoginError = util.GrokLoginError;
const Value = util.Value;

pub const CODEX_CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann";
pub const CODEX_AUTH_BASE = "https://auth.openai.com";
pub const CODEX_API_BASE = "https://chatgpt.com/backend-api/codex";
pub const CODEX_VERIFICATION_URL = "https://auth.openai.com/codex/device";
pub const CODEX_DEVICE_REDIRECT = "https://auth.openai.com/deviceauth/callback";

pub const CodexLoginResult = struct {
    email: ?[]u8,

    pub fn deinit(self: *CodexLoginResult, allocator: Allocator) void {
        if (self.email) |e| allocator.free(e);
        self.email = null;
    }
};

pub const CodexAccountStatus = struct {
    email: ?[]u8,
    expired: bool,
    has_refresh: bool,

    pub fn deinit(self: *CodexAccountStatus, allocator: Allocator) void {
        if (self.email) |e| allocator.free(e);
        self.email = null;
    }
};

pub const CodexLogoutResult = struct {
    removed: bool,
    revoked: bool,
    concurrent_change: bool = false,
};

pub fn hasCodexLogin(self: AuthStore) bool {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const root = self.loadAuthObjLeaky(arena.allocator()) catch return false;
    const obj = AuthStore.getIsolatedObject(root, "codex") orelse return false;
    const acct = json_util.getString(obj, "account_id") orelse return false;
    if (acct.len == 0) return false;
    if (json_util.getString(obj, "refresh_token")) |rt| {
        if (rt.len > 0) return true;
    }
    if (json_util.getString(obj, "access_token")) |at| {
        const exp = json_util.getFloat(obj, "expires_at") orelse 0.0;
        if (at.len > 0 and exp > self.nowSec()) return true;
    }
    return false;
}

pub fn codexStatus(self: AuthStore) !?CodexAccountStatus {
    const fields = (try self.isolatedStatusFields("codex", false, "email")) orelse return null;
    return .{
        .email = fields.identity,
        .expired = fields.expired,
        .has_refresh = fields.has_refresh,
    };
}

pub fn codexAccessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
    if (comptime !build_options.enable_codex_oauth) return error.OAuthDisabled;
    const res = try self.isolatedAccessToken("codex", force_refresh, .codex, null, null, refreshCodexObject);
    return res.token;
}

pub fn codexResolvedCreds(self: AuthStore, force_refresh: bool) AuthError!ResolvedCreds {
    if (comptime !build_options.enable_codex_oauth) return error.OAuthDisabled;
    var res = try self.isolatedAccessToken("codex", force_refresh, .codex, "account_id", null, refreshCodexObject);
    errdefer res.deinit(self.allocator);
    const acct = res.extra orelse return error.NeedLogin;
    const tok = res.token;
    res.token = &.{};
    res.extra = null;
    return .{
        .token = tok,
        .auth_kind = "codex",
        .is_chatgpt_plan = false,
        .is_codex_plan = true,
        .effective_api_base = CODEX_API_BASE,
        .chatgpt_account_id = acct,
    };
}

pub fn refreshCodexLocked(self: AuthStore, force_refresh: bool, margin_s: f64, seen_token: ?[]const u8) AuthError![]u8 {
    const res = try self.refreshIsolatedLocked("codex", force_refresh, margin_s, seen_token, null, null, refreshCodexObject);
    return res.token;
}

pub fn refreshCodexObject(self: AuthStore, aa: Allocator, obj: *json_util.ObjectMap) AuthError!void {
    const base = self.codexAuthBase();
    if (!util.isValidIssuerUrl(base)) return error.InvalidOAuthEndpoint;
    const rt = json_util.getString(Value{ .object = obj.* }, "refresh_token") orelse return error.NeedLogin;
    if (rt.len == 0) return error.NeedLogin;

    const body = try util.stringifyObject(aa, &.{
        .{ .key = "client_id", .val = CODEX_CLIENT_ID },
        .{ .key = "grant_type", .val = "refresh_token" },
        .{ .key = "refresh_token", .val = rt },
    });
    const url = try std.fmt.allocPrint(aa, "{s}/oauth/token", .{base});
    var resp = self.postJson(url, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    defer resp.deinit(self.allocator);
    if (resp.status < 200 or resp.status >= 300) {
        const code = try core.errors.extractErrorCode(aa, resp.body);
        if (util.isTerminalRefreshError(code)) return error.NeedLogin;
        return error.AuthFailed;
    }
    const token_val = json_util.parseLeaky(aa, resp.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    try applyCodexTokenResponse(aa, obj, token_val, self.nowSec(), false);
}

pub fn loginCodexDeviceCode(self: AuthStore, stderr_out: bool) GrokLoginError!CodexLoginResult {
    if (comptime !build_options.enable_codex_oauth) return error.OAuthDisabled;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const base = self.codexAuthBase();
    if (!util.isValidIssuerUrl(base)) return error.InvalidOAuthEndpoint;

    const start_body = try util.stringifyObject(aa, &.{.{ .key = "client_id", .val = CODEX_CLIENT_ID }});
    const start_url = try std.fmt.allocPrint(aa, "{s}/api/accounts/deviceauth/usercode", .{base});
    var start_resp = self.postJson(start_url, start_body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    defer start_resp.deinit(self.allocator);
    if (start_resp.status < 200 or start_resp.status >= 300) return error.AuthFailed;

    const start_val = json_util.parseLeaky(aa, start_resp.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    const device_auth_id = json_util.getString(start_val, "device_auth_id") orelse return error.AuthFailed;
    const user_code = json_util.getString(start_val, "user_code") orelse json_util.getString(start_val, "usercode") orelse return error.AuthFailed;
    if (device_auth_id.len == 0 or user_code.len == 0) return error.AuthFailed;

    var interval_s: u64 = 5;
    if (json_util.getString(start_val, "interval")) |iv| {
        interval_s = std.fmt.parseInt(u64, std.mem.trim(u8, iv, " \t"), 10) catch 5;
    } else if (json_util.getInt(start_val, "interval")) |iv| {
        if (iv > 0) interval_s = @intCast(iv);
    }
    if (interval_s == 0) interval_s = 1;
    if (interval_s > 30) return error.AuthFailed;

    {
        var buf: [1024]u8 = undefined;
        var w: Io.File.Writer = .initStreaming(if (stderr_out) .stderr() else .stdout(), self.io, &buf);
        w.interface.print(
            "Continue with Codex in your browser:\n  {s}\nEnter code: {s}\n",
            .{ CODEX_VERIFICATION_URL, user_code },
        ) catch {};
        w.interface.flush() catch {};
    }

    const poll_url = try std.fmt.allocPrint(aa, "{s}/api/accounts/deviceauth/token", .{base});
    const poll_body = try util.stringifyObject(aa, &.{
        .{ .key = "device_auth_id", .val = device_auth_id },
        .{ .key = "user_code", .val = user_code },
    });
    const env_poll_ms = self.oauthPollOverrideMs("HANDZ_CODEX_POLL_MS");
    const start_ts = Io.Clock.awake.now(self.io);
    const deadline_ms: i64 = 900_000;
    var authorization_code: []const u8 = "";
    var code_verifier: []const u8 = "";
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
        var poll_resp = self.postJson(poll_url, poll_body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        defer poll_resp.deinit(self.allocator);

        if (poll_resp.status >= 200 and poll_resp.status < 300) {
            const poll_val = json_util.parseLeaky(aa, poll_resp.body) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.AuthFailed,
            };
            authorization_code = json_util.getString(poll_val, "authorization_code") orelse return error.AuthFailed;
            code_verifier = json_util.getString(poll_val, "code_verifier") orelse return error.AuthFailed;
            const code_challenge = json_util.getString(poll_val, "code_challenge") orelse return error.AuthFailed;
            if (authorization_code.len == 0 or code_verifier.len == 0 or code_challenge.len == 0) return error.AuthFailed;
            if (!util.pkceMatches(code_verifier, code_challenge)) return error.AuthFailed;
            break;
        }
        if (poll_resp.status == 429) {
            interval_s = @min(interval_s + 5, 60);
            continue;
        }
        if (poll_resp.status == 400 or poll_resp.status == 403 or poll_resp.status == 404) {
            var poll_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer poll_arena.deinit();
            const code = try core.errors.extractErrorCode(poll_arena.allocator(), poll_resp.body);
            if (code) |c| {
                if (std.mem.eql(u8, c, "access_denied")) return error.LoginDenied;
                if (std.mem.eql(u8, c, "expired_token")) return error.DeviceCodeExpired;
                if (std.mem.eql(u8, c, "slow_down")) {
                    interval_s = @min(interval_s + 5, 60);
                    continue;
                }
                if (std.mem.eql(u8, c, "authorization_pending")) continue;
            }
            if (poll_resp.status == 403 or poll_resp.status == 404) continue;
            return error.AuthFailed;
        }
        if (poll_resp.status >= 500) continue;
        return error.AuthFailed;
    }

    const redirect = if (!std.mem.eql(u8, base, CODEX_AUTH_BASE))
        try std.fmt.allocPrint(aa, "{s}/deviceauth/callback", .{base})
    else
        CODEX_DEVICE_REDIRECT;
    const exch = try util.encodeForm(aa, &.{
        .{ .key = "grant_type", .val = "authorization_code" },
        .{ .key = "code", .val = authorization_code },
        .{ .key = "redirect_uri", .val = redirect },
        .{ .key = "client_id", .val = CODEX_CLIENT_ID },
        .{ .key = "code_verifier", .val = code_verifier },
    });
    const token_url = try std.fmt.allocPrint(aa, "{s}/oauth/token", .{base});
    const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
    var token_resp = transport.postFormWithTimeout(token_url, exch, &.{}, null, util.OAUTH_HTTP_TIMEOUT_MS) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    defer token_resp.deinit(self.allocator);
    if (token_resp.status < 200 or token_resp.status >= 300) return error.AuthFailed;
    const token_val = json_util.parseLeaky(aa, token_resp.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    return persistCodexTokensUnderLock(self, token_val);
}

const PersistCodexCtx = struct {
    token_val: Value,
};

fn persistCodexApply(sa: Allocator, obj: *json_util.ObjectMap, _: ?Value, ctx: PersistCodexCtx, now_s: f64) AuthError!void {
    try applyCodexTokenResponse(sa, obj, ctx.token_val, now_s, true);
}

fn persistCodexExtract(allocator: Allocator, obj_val: Value, _: PersistCodexCtx) Allocator.Error!CodexLoginResult {
    const email_dup: ?[]u8 = if (json_util.getString(obj_val, "email")) |em|
        (if (em.len > 0) try allocator.dupe(u8, em) else null)
    else
        null;
    return .{ .email = email_dup };
}

fn persistCodexTokensUnderLock(self: AuthStore, token_val: Value) AuthError!CodexLoginResult {
    return self.persistIsolatedUnderLock(
        "codex",
        CodexLoginResult,
        PersistCodexCtx{ .token_val = token_val },
        persistCodexApply,
        persistCodexExtract,
    );
}

/// Revokes the Codex refresh token (when `codexAuthBase()` passes `isValidIssuerUrl`) and removes
/// `"codex"` under `<home>/auth.lock` after verifying the stored `refresh_token` has not been replaced
/// by a concurrent login.
pub fn logoutCodex(self: AuthStore) !CodexLogoutResult {
    var refresh_token_opt: ?[]u8 = null;
    defer if (refresh_token_opt) |rt| self.allocator.free(rt);
    {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = try self.loadAuthObjLeaky(arena.allocator());
        const codex = AuthStore.getIsolatedObject(root, "codex") orelse return .{ .removed = false, .revoked = false };
        if (json_util.getString(codex, "refresh_token")) |rt| {
            if (rt.len > 0) refresh_token_opt = try self.allocator.dupe(u8, rt);
        }
    }

    var revoked = false;
    if (comptime build_options.enable_codex_oauth) {
        if (refresh_token_opt) |rt| {
            const base = self.codexAuthBase();
            if (util.isValidIssuerUrl(base)) {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const aa = arena.allocator();
                const form = try util.encodeForm(aa, &.{
                    .{ .key = "token", .val = rt },
                    .{ .key = "token_type_hint", .val = "refresh_token" },
                    .{ .key = "client_id", .val = CODEX_CLIENT_ID },
                });
                const url = try std.fmt.allocPrint(aa, "{s}/oauth/revoke", .{base});
                const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
                if (transport.postFormWithTimeout(url, form, &.{}, null, util.OAUTH_HTTP_TIMEOUT_MS)) |resp_val| {
                    var resp = resp_val;
                    defer resp.deinit(self.allocator);
                    if (resp.status >= 200 and resp.status < 300) revoked = true;
                } else |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                }
            }
        }
    }

    const outcome = try self.logoutIsolated("codex", refresh_token_opt);
    return .{
        .removed = outcome == .removed,
        .revoked = revoked,
        .concurrent_change = outcome == .token_changed,
    };
}

pub fn applyCodexTokenResponse(
    aa: Allocator,
    obj: *json_util.ObjectMap,
    token_val: Value,
    now_s: f64,
    require_refresh: bool,
) AuthError!void {
    if (token_val != .object) return error.AuthFailed;
    const access_in = json_util.getString(token_val, "access_token");
    if (access_in) |at| {
        if (at.len == 0) return error.AuthFailed;
        try json_util.putString(aa, obj, "access_token", at);
    } else if (require_refresh or json_util.getString(Value{ .object = obj.* }, "access_token") == null) {
        return error.AuthFailed;
    }

    if (json_util.getString(token_val, "refresh_token")) |rt| {
        if (rt.len > 0) try json_util.putString(aa, obj, "refresh_token", rt);
    } else if (require_refresh) {
        return error.AuthFailed;
    }
    if (require_refresh) {
        const rt = json_util.getString(Value{ .object = obj.* }, "refresh_token") orelse return error.AuthFailed;
        if (rt.len == 0) return error.AuthFailed;
    }

    if (json_util.getString(token_val, "id_token")) |id_tok| {
        if (id_tok.len > 0) {
            try json_util.putString(aa, obj, "id_token", id_tok);
            if (try util.extractJwtEmailLeaky(aa, id_tok)) |em| {
                try json_util.putString(aa, obj, "email", em);
            }
            if (util.jwtChatGptAccountId(aa, id_tok)) |acct| {
                try json_util.putString(aa, obj, "account_id", acct);
            }
        }
    }
    const access_now = json_util.getString(Value{ .object = obj.* }, "access_token") orelse return error.AuthFailed;
    if (json_util.getString(Value{ .object = obj.* }, "account_id") == null) {
        if (util.jwtChatGptAccountId(aa, access_now)) |acct| {
            try json_util.putString(aa, obj, "account_id", acct);
        }
    }
    const account_id = json_util.getString(Value{ .object = obj.* }, "account_id") orelse return error.AuthFailed;
    if (account_id.len == 0) return error.AuthFailed;

    const MAX_EXPIRES_IN_S: f64 = 10.0 * 365.0 * 86400.0;
    const expires_at: i64 = blk: {
        if (token_val.object.get("expires_in") != null) {
            const ei = json_util.getFloat(token_val, "expires_in") orelse return error.AuthFailed;
            if (!std.math.isFinite(ei) or ei <= 0.0 or ei > MAX_EXPIRES_IN_S) return error.AuthFailed;
            const exp_f = @floor(now_s + ei);
            if (!std.math.isFinite(exp_f) or exp_f < 0.0 or exp_f >= 9.0e18) return error.AuthFailed;
            break :blk @intFromFloat(exp_f);
        }
        if (util.jwtExpUnix(aa, access_now)) |exp| {
            if (exp >= 9.0e18) return error.AuthFailed;
            break :blk @intFromFloat(@floor(exp));
        }
        if (json_util.getString(Value{ .object = obj.* }, "id_token")) |id_tok| {
            if (util.jwtExpUnix(aa, id_tok)) |exp| {
                if (exp >= 9.0e18) return error.AuthFailed;
                break :blk @intFromFloat(@floor(exp));
            }
        }
        if (!require_refresh) {
            if (json_util.getFloat(Value{ .object = obj.* }, "expires_at")) |prev| {
                if (prev > 0.0 and prev < 9.0e18) break :blk @intFromFloat(@floor(prev));
            }
        }
        const exp_f = @floor(now_s + 3600.0);
        break :blk @intFromFloat(exp_f);
    };
    try json_util.putInt(aa, obj, "expires_at", expires_at);
    try json_util.putString(aa, obj, "client_id", CODEX_CLIENT_ID);
}
