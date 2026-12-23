const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;

const store = @import("../store.zig");
const http = @import("../http.zig");
const util = @import("util.zig");
const auth_store = @import("store.zig");

const AuthStore = auth_store.AuthStore;
const AuthError = util.AuthError;
const Value = util.Value;

pub const AGENT_NAME = "handz";
pub const DYNAMIC_CLIENT_ID = "dynamic_agent_client";
pub const RESOURCE = "https://api.openai.com/v1";
pub const PLAN_SCOPE = "chatgpt.tokens.use.direct";
pub const SCOPE = "openid profile email offline_access resource.invoke " ++ PLAN_SCOPE;
pub const CALLBACK_PATH = "/auth/callback";
pub const DEFAULT_PORT: u16 = 1455;
pub const USAGE_URL = "https://chatgpt.com/settings/usage";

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

pub const LoginOptions = struct {
    new_account: bool = false,
    in_file: ?Io.File = null,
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

pub const PreparedAuthFlow = struct {
    reauth: bool,
    client_id: []const u8,
    existing_subject: ?[]const u8,
    verifier: []const u8,
    state: []const u8,
    nonce: []const u8,
    redirect_uri: []const u8,
    auth_url: []const u8,
};

pub const CallbackOutcome = struct {
    auth_code: []const u8,
    issued_client_id: []const u8,
};

const VerifiedTokens = struct {
    token_val: Value,
    claims: IdTokenClaims,
};

const AttemptOutcome = enum {
    confirmed,
    stop,
    retry,
};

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

    const claims = try util.decodeJwtPayloadLeaky(aa, id_token);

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

pub fn hasChatGptLogin(self: AuthStore) bool {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const root = self.loadAuthObjLeaky(arena.allocator()) catch return false;
    const acct = AuthStore.getActiveAccount(root) orelse return false;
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
    const acct = AuthStore.getActiveAccount(root) orelse return null;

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
        const acct = AuthStore.getActiveAccount(root) orelse return error.NeedLogin;
        const rt = json_util.getString(acct, "refresh_token") orelse return error.NeedLogin;
        if (rt.len == 0) return error.NeedLogin;

        const cur_tok = json_util.getString(acct, "access_token");
        const expires_at = json_util.getFloat(acct, "expires_at") orelse 0.0;
        const now_sec = self.nowSec();
        if (!force_refresh and cur_tok != null and cur_tok.?.len > 0 and expires_at - util.SYNC_REFRESH_MARGIN_S > now_sec) {
            if (expires_at - util.ASYNC_REFRESH_MARGIN_S <= now_sec) {
                self.spawnAsyncRefresh(.chatgpt);
            }
            return try self.allocator.dupe(u8, cur_tok.?);
        }
        if (cur_tok) |t| {
            seen_token = try self.allocator.dupe(u8, t);
        }
    }

    return refreshLocked(self, force_refresh, util.SYNC_REFRESH_MARGIN_S, seen_token);
}

pub fn refreshLocked(self: AuthStore, force_refresh: bool, margin_s: f64, seen_token: ?[]const u8) AuthError![]u8 {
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
    const acct_ptr = AuthStore.getActiveAccountPtr(&root) orelse return error.NeedLogin;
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

    const auth_base = self.authBase();
    if (!util.isValidIssuerUrl(auth_base)) return error.InvalidOAuthEndpoint;
    const form_body = try util.encodeForm(aa, &.{
        .{ .key = "grant_type", .val = "refresh_token" },
        .{ .key = "client_id", .val = client_id },
        .{ .key = "refresh_token", .val = rt },
        .{ .key = "resource", .val = RESOURCE },
    });
    const token_url = try std.fmt.allocPrint(aa, "{s}/api/accounts/oauth/token", .{auth_base});

    const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
    var resp = transport.postFormWithTimeout(token_url, form_body, &.{}, null, util.OAUTH_HTTP_TIMEOUT_MS) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    defer resp.deinit(self.allocator);

    if (resp.status < 200 or resp.status >= 300) {
        const code = try core.errors.extractErrorCode(aa, resp.body);
        if (util.isTerminalRefreshError(code)) {
            var clear_root = root;
            // Re-check auth.json before clearing: another process may have already rotated tokens.
            if (self.loadAuthObjLeaky(aa)) |latest_root| {
                clear_root = latest_root;
                if (AuthStore.getActiveAccount(latest_root)) |latest_acct| {
                    const latest_rt = json_util.getString(latest_acct, "refresh_token") orelse "";
                    const latest_tok = json_util.getString(latest_acct, "access_token") orelse "";
                    const latest_exp = json_util.getFloat(latest_acct, "expires_at") orelse 0.0;
                    const rt_rotated = latest_rt.len > 0 and !std.mem.eql(u8, latest_rt, rt);
                    const tok_rotated = latest_tok.len > 0 and (cur_tok == null or !std.mem.eql(u8, latest_tok, cur_tok.?));
                    if ((rt_rotated or tok_rotated) and latest_tok.len > 0 and latest_exp - margin_s > self.nowSec()) {
                        return try self.allocator.dupe(u8, latest_tok);
                    }
                    if (rt_rotated) {
                        return error.AuthFailed;
                    }
                }
            } else |load_err| switch (load_err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
            if (AuthStore.getActiveAccountPtr(&clear_root)) |clear_acct| {
                util.clearTokens(clear_acct);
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
    _ = try applyTokenResponse(aa, acct_ptr, token_val, self.nowSec());
    try self.persistRefreshedAuth(aa, root);

    const updated_tok = json_util.getString(Value{ .object = acct_ptr.* }, "access_token") orelse return error.AuthFailed;
    return try self.allocator.dupe(u8, updated_tok);
}

/// Runs the OpenAI ChatGPT OAuth 2.0 + PKCE paste-URL sign-in flow.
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

    const flow = try preparePkceAndAuthUrl(self, aa, opts, host_id, DEFAULT_PORT);
    const prompt = try std.fmt.allocPrint(
        aa,
        "Open this URL in any browser to sign in with ChatGPT:\n  {s}\n\nAfter approving, your browser will redirect to {s}?... (connection refused is expected).\nPaste the full redirected URL here: ",
        .{ flow.auth_url, flow.redirect_uri },
    );
    if (opts.notify_fn) |nfn| {
        nfn(opts.notify_ctx, prompt);
    } else {
        var buf: [2048]u8 = undefined;
        var w: Io.File.Writer = .initStreaming(.stdout(), self.io, &buf);
        w.interface.writeAll(prompt) catch {};
        w.interface.flush() catch {};
    }

    const raw_line = try util.readCallbackLine(aa, self.io, opts.in_file orelse Io.File.stdin());
    const cb = try parseCallbackUrl(aa, raw_line, flow);
    var verified = try exchangeAndVerifyTokens(self, aa, flow, cb);
    defer verified.claims.deinit(self.allocator);
    return persistAccountUnderLock(self, host_id, cb.issued_client_id, &verified);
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
            if (AuthStore.getActiveAccount(existing_root)) |acct| {
                if (json_util.getString(acct, "client_id")) |cid| {
                    if (cid.len > 0 and !std.mem.eql(u8, cid, DYNAMIC_CLIENT_ID)) {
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

    var params: std.ArrayList(util.FormField) = .empty;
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

    const auth_base = self.authBase();
    if (!util.isValidIssuerUrl(auth_base)) return error.InvalidOAuthEndpoint;
    const qs = try util.encodeForm(aa, params.items);
    const auth_url = try std.fmt.allocPrint(aa, "{s}/api/accounts/authorize?{s}", .{ auth_base, qs });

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

fn exchangeAndVerifyTokens(
    self: AuthStore,
    aa: Allocator,
    flow: PreparedAuthFlow,
    cb: CallbackOutcome,
) AuthError!VerifiedTokens {
    const auth_base = self.authBase();
    if (!util.isValidIssuerUrl(auth_base)) return error.InvalidOAuthEndpoint;
    const exch_form = try util.encodeForm(aa, &.{
        .{ .key = "grant_type", .val = "authorization_code" },
        .{ .key = "client_id", .val = cb.issued_client_id },
        .{ .key = "code", .val = cb.auth_code },
        .{ .key = "code_verifier", .val = flow.verifier },
        .{ .key = "redirect_uri", .val = flow.redirect_uri },
        .{ .key = "resource", .val = RESOURCE },
    });
    const token_url = try std.fmt.allocPrint(aa, "{s}/api/accounts/oauth/token", .{auth_base});

    const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
    var resp = transport.postFormWithTimeout(token_url, exch_form, &.{}, null, util.OAUTH_HTTP_TIMEOUT_MS) catch |err| switch (err) {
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
    const accounts = try util.ensureChildObjectPtr(sa, &root, "accounts");
    const acct_ptr = try util.ensureChildObjectPtr(sa, accounts, claims.sub);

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
        const acct = AuthStore.getActiveAccount(root) orelse return true;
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
            if (util.isValidIssuerUrl(auth_base)) {
                const disco_url = try std.fmt.allocPrint(self.allocator, "{s}/.well-known/openid-configuration", .{auth_base});
                defer self.allocator.free(disco_url);

                const revoke_form = try util.encodeForm(self.allocator, &.{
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
                            .socket_timeout_ms = util.OAUTH_HTTP_TIMEOUT_MS,
                        }) catch break :blk AttemptOutcome.retry;
                        defer disco_resp.deinit(self.allocator);
                        if (disco_resp.status >= 400 and disco_resp.status < 500) break :blk AttemptOutcome.stop;
                        if (disco_resp.status < 200 or disco_resp.status >= 300) break :blk AttemptOutcome.retry;

                        var parsed = json_util.parse(self.allocator, disco_resp.body) catch break :blk AttemptOutcome.retry;
                        defer parsed.deinit();
                        const rev_ep = json_util.getString(parsed.value, "revocation_endpoint") orelse break :blk AttemptOutcome.retry;
                        if (rev_ep.len == 0) break :blk AttemptOutcome.retry;
                        if (!util.isValidRevocationEndpoint(auth_base, rev_ep)) break :blk AttemptOutcome.stop;

                        var rev_resp = transport.postFormWithTimeout(rev_ep, revoke_form, &.{}, null, util.OAUTH_HTTP_TIMEOUT_MS) catch break :blk AttemptOutcome.retry;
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
        if (AuthStore.getActiveAccountPtr(&root)) |acct_ptr| {
            const cur_rt = json_util.getString(Value{ .object = acct_ptr.* }, "refresh_token");
            if (cur_rt != null and refresh_token_opt != null and std.mem.eql(u8, cur_rt.?, refresh_token_opt.?)) {
                util.clearTokens(acct_ptr);
                try self.saveAuthObj(aa, root);
            }
        }
    }

    return revoked;
}

pub fn applyTokenResponse(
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

    const saved_at = try util.formatIsoUtc(aa, now_s);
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

pub fn parseCallbackUrl(aa: Allocator, raw_line: []const u8, flow: PreparedAuthFlow) AuthError!CallbackOutcome {
    var trimmed = std.mem.trim(u8, raw_line, " \t\r\n");
    if (trimmed.len >= 2 and
        ((trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') or
            (trimmed[0] == '\'' and trimmed[trimmed.len - 1] == '\'')))
    {
        trimmed = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
    }
    if (trimmed.len == 0) return error.AuthFailed;

    const no_frag = if (std.mem.indexOfScalar(u8, trimmed, '#')) |h| trimmed[0..h] else trimmed;
    const query: []const u8 = if (std.mem.indexOfScalar(u8, no_frag, '?')) |qi|
        no_frag[qi + 1 ..]
    else if (std.mem.indexOf(u8, no_frag, "code=") != null)
        no_frag
    else
        return error.AuthFailed;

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
        const k = try util.urlDecode(aa, raw_k);
        const v = try util.urlDecode(aa, raw_v);
        if (std.mem.eql(u8, k, "state")) {
            if (q_state != null) return error.AuthFailed;
            q_state = v;
        } else if (std.mem.eql(u8, k, "code")) {
            if (q_code != null) return error.AuthFailed;
            q_code = v;
        } else if (std.mem.eql(u8, k, "error")) {
            q_error = v;
        } else if (std.mem.eql(u8, k, "client_id")) {
            if (q_client_id != null) return error.AuthFailed;
            q_client_id = v;
        }
    }

    if (q_error != null) return error.AuthFailed;

    const state = q_state orelse return error.AuthFailed;
    if (flow.state.len == 0 or !util.constantTimeEql(state, flow.state)) return error.AuthFailed;

    const code = q_code orelse return error.AuthFailed;
    if (code.len == 0) return error.AuthFailed;

    const issued: []const u8 = if (flow.reauth) blk: {
        if (flow.client_id.len == 0 or std.mem.eql(u8, flow.client_id, DYNAMIC_CLIENT_ID)) return error.AuthFailed;
        if (q_client_id) |cb_cid| {
            if (cb_cid.len > 0 and !std.mem.eql(u8, cb_cid, flow.client_id)) {
                return error.AuthFailed;
            }
        }
        break :blk flow.client_id;
    } else blk: {
        const cb_cid = q_client_id orelse return error.AuthFailed;
        if (cb_cid.len == 0 or std.mem.eql(u8, cb_cid, DYNAMIC_CLIENT_ID)) {
            return error.AuthFailed;
        }
        break :blk try aa.dupe(u8, cb_cid);
    };

    return .{
        .auth_code = try aa.dupe(u8, code),
        .issued_client_id = issued,
    };
}
