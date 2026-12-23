const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;

const util = @import("util.zig");
const auth_store = @import("store.zig");

const AuthStore = auth_store.AuthStore;
const ResolvedCreds = auth_store.ResolvedCreds;
const AuthError = util.AuthError;
const Value = util.Value;

pub const CLAUDE_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
pub const CLAUDE_AUTHORIZE_URL = "https://claude.com/cai/oauth/authorize";
pub const CLAUDE_TOKEN_URL = "https://platform.claude.com/v1/oauth/token";
pub const CLAUDE_REDIRECT = "https://platform.claude.com/oauth/code/callback";
pub const CLAUDE_API_BASE = "https://api.anthropic.com";
pub const CLAUDE_SCOPE = "org:create_api_key user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload";
pub const CLAUDE_REFRESH_SCOPE = "user:profile user:inference user:sessions:claude_code user:mcp_servers user:file_upload";

pub const ClaudeLoginResult = struct {
    account_uuid: ?[]u8,

    pub fn deinit(self: *ClaudeLoginResult, allocator: Allocator) void {
        if (self.account_uuid) |v| allocator.free(v);
        self.account_uuid = null;
    }
};

pub const ClaudeAccountStatus = struct {
    account_uuid: ?[]u8,
    expired: bool,
    has_refresh: bool,

    pub fn deinit(self: *ClaudeAccountStatus, allocator: Allocator) void {
        if (self.account_uuid) |v| allocator.free(v);
        self.account_uuid = null;
    }
};

pub const ClaudeLoginOptions = struct {
    in_file: ?Io.File = null,
    notify_ctx: ?*anyopaque = null,
    notify_fn: ?*const fn (ctx: ?*anyopaque, msg: []const u8) void = null,
};

pub fn hasClaudeLogin(self: AuthStore) bool {
    return self.hasIsolatedLogin("claude");
}

pub fn claudeStatus(self: AuthStore) !?ClaudeAccountStatus {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const root = self.loadAuthObjLeaky(arena.allocator()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const obj = AuthStore.getIsolatedObject(root, "claude") orelse return null;
    const at = json_util.getString(obj, "access_token") orelse "";
    const rt = json_util.getString(obj, "refresh_token") orelse "";
    if (at.len == 0 and rt.len == 0) return null;
    const uuid_dup: ?[]u8 = if (json_util.getString(obj, "account_uuid")) |u|
        (if (u.len > 0) try self.allocator.dupe(u8, u) else null)
    else
        null;
    const expires_at = json_util.getFloat(obj, "expires_at") orelse 0.0;
    return .{
        .account_uuid = uuid_dup,
        .expired = expires_at <= self.nowSec(),
        .has_refresh = rt.len > 0,
    };
}

pub fn claudeAccessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
    if (comptime !build_options.enable_claude_oauth) return error.OAuthDisabled;
    const res = try self.isolatedAccessToken("claude", force_refresh, .claude, null, refreshClaudeObject);
    return res.token;
}

fn loadClaudeField(self: AuthStore, field: []const u8) AuthError!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const root = self.loadAuthObjLeaky(arena.allocator()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NeedLogin,
    };
    const obj = AuthStore.getIsolatedObject(root, "claude") orelse return error.NeedLogin;
    const val = json_util.getString(obj, field) orelse return null;
    if (val.len == 0) return null;
    return try self.allocator.dupe(u8, val);
}

pub fn claudeResolvedCreds(self: AuthStore, force_refresh: bool) AuthError!ResolvedCreds {
    if (comptime !build_options.enable_claude_oauth) return error.OAuthDisabled;
    var res = try self.isolatedAccessToken("claude", force_refresh, .claude, "account_uuid", refreshClaudeObject);
    errdefer res.deinit(self.allocator);
    const device = (try loadClaudeField(self, "device_id")) orelse return error.NeedLogin;
    errdefer self.allocator.free(device);
    const tok = res.token;
    const acct = res.extra;
    res.token = &.{};
    res.extra = null;
    return .{
        .token = tok,
        .auth_kind = "claude",
        .is_chatgpt_plan = false,
        .is_claude_plan = true,
        .effective_api_base = CLAUDE_API_BASE,
        .claude_account_uuid = acct,
        .claude_device_id = device,
    };
}

pub fn refreshClaudeLocked(self: AuthStore, force_refresh: bool, margin_s: f64, seen_token: ?[]const u8) AuthError![]u8 {
    const res = try self.refreshIsolatedLocked("claude", force_refresh, margin_s, seen_token, null, refreshClaudeObject);
    return res.token;
}

fn tokenUrl(self: AuthStore, aa: Allocator) AuthError![]const u8 {
    if (self.claudeAuthBase()) |base| {
        if (!util.isValidIssuerUrl(base)) return error.InvalidOAuthEndpoint;
        return std.fmt.allocPrint(aa, "{s}/v1/oauth/token", .{base}) catch return error.OutOfMemory;
    }
    return CLAUDE_TOKEN_URL;
}

fn authorizeUrl(self: AuthStore, aa: Allocator, query: []const u8) AuthError![]const u8 {
    if (self.claudeAuthBase()) |base| {
        if (!util.isValidIssuerUrl(base)) return error.InvalidOAuthEndpoint;
        return std.fmt.allocPrint(aa, "{s}/cai/oauth/authorize?{s}", .{ base, query }) catch return error.OutOfMemory;
    }
    return std.fmt.allocPrint(aa, "{s}?{s}", .{ CLAUDE_AUTHORIZE_URL, query }) catch return error.OutOfMemory;
}

pub fn refreshClaudeObject(self: AuthStore, aa: Allocator, obj: *json_util.ObjectMap) AuthError!void {
    const rt = json_util.getString(Value{ .object = obj.* }, "refresh_token") orelse return error.NeedLogin;
    if (rt.len == 0) return error.NeedLogin;
    const body = try util.stringifyObject(aa, &.{
        .{ .key = "grant_type", .val = "refresh_token" },
        .{ .key = "refresh_token", .val = rt },
        .{ .key = "client_id", .val = CLAUDE_CLIENT_ID },
        .{ .key = "scope", .val = CLAUDE_REFRESH_SCOPE },
    });
    const url = try tokenUrl(self, aa);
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
    try applyClaudeTokenResponse(aa, obj, token_val, self.nowSec(), false);
}

fn isBareCode(code: []const u8) bool {
    if (code.len < 16 or code.len > 2048) return false;
    for (code) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == '/' or c == '+' or c == '=')) {
            return false;
        }
    }
    return true;
}

pub fn parseClaudeAuthorizationInput(aa: Allocator, raw: []const u8, expected_state: []const u8) AuthError![]const u8 {
    var input = std.mem.trim(u8, raw, " \t\r\n");
    if (input.len >= 2 and ((input[0] == '"' and input[input.len - 1] == '"') or (input[0] == '\'' and input[input.len - 1] == '\''))) {
        input = std.mem.trim(u8, input[1 .. input.len - 1], " \t\r\n");
    }
    if (expected_state.len == 0 or input.len == 0 or input.len > 8192) return error.AuthFailed;

    var code: []const u8 = "";
    var state: ?[]const u8 = null;
    if (std.mem.indexOf(u8, input, "code=") == null and std.mem.indexOf(u8, input, "://") == null) {
        if (std.mem.indexOfScalar(u8, input, '#')) |h| {
            code = input[0..h];
            state = input[h + 1 ..];
        } else {
            code = input;
        }
        if (!isBareCode(code)) return error.AuthFailed;
    } else {
        const query = if (std.mem.indexOfScalar(u8, input, '?')) |qi| blk: {
            const prefix = input[0..qi];
            if (!std.mem.eql(u8, prefix, CLAUDE_REDIRECT) and
                !std.mem.eql(u8, prefix, "https://console.anthropic.com/oauth/code/callback") and
                std.mem.indexOf(u8, prefix, "127.0.0.1") == null and
                std.mem.indexOf(u8, prefix, "localhost") == null)
            {
                return error.AuthFailed;
            }
            break :blk input[qi + 1 ..];
        } else input;
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.AuthFailed;
            const k = try util.urlDecode(aa, pair[0..eq]);
            const v = try util.urlDecode(aa, pair[eq + 1 ..]);
            if (std.mem.eql(u8, k, "code")) {
                if (code.len > 0) return error.AuthFailed;
                code = v;
            } else if (std.mem.eql(u8, k, "state")) {
                if (state != null) return error.AuthFailed;
                state = v;
            } else if (!std.mem.eql(u8, k, "scope")) {
                return error.AuthFailed;
            }
        }
        if (code.len == 0) return error.AuthFailed;
    }
    if (state) |st| {
        if (!util.constantTimeEql(st, expected_state)) return error.AuthFailed;
    }
    return code;
}

fn existingDeviceId(self: AuthStore, aa: Allocator) ?[]const u8 {
    const root = self.loadAuthObjLeaky(aa) catch return null;
    const obj = AuthStore.getIsolatedObject(root, "claude") orelse return null;
    const id = json_util.getString(obj, "device_id") orelse return null;
    if (id.len != 64) return null;
    for (id) |c| {
        if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return null;
    }
    return id;
}

pub fn loginClaude(self: AuthStore, opts: ClaudeLoginOptions) AuthError!ClaudeLoginResult {
    if (comptime !build_options.enable_claude_oauth) return error.OAuthDisabled;
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var verifier_raw: [32]u8 = undefined;
    var state_raw: [32]u8 = undefined;
    self.io.random(&verifier_raw);
    self.io.random(&state_raw);
    const enc_len = comptime std.base64.url_safe_no_pad.Encoder.calcSize(32);
    const verifier_buf = try aa.alloc(u8, enc_len);
    const state_buf = try aa.alloc(u8, enc_len);
    const verifier = std.base64.url_safe_no_pad.Encoder.encode(verifier_buf, &verifier_raw);
    const state = std.base64.url_safe_no_pad.Encoder.encode(state_buf, &state_raw);
    var challenge_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &challenge_digest, .{});
    var challenge_buf: [enc_len]u8 = undefined;
    const challenge = std.base64.url_safe_no_pad.Encoder.encode(&challenge_buf, &challenge_digest);

    const qs = try util.encodeForm(aa, &.{
        .{ .key = "code", .val = "true" },
        .{ .key = "client_id", .val = CLAUDE_CLIENT_ID },
        .{ .key = "response_type", .val = "code" },
        .{ .key = "redirect_uri", .val = CLAUDE_REDIRECT },
        .{ .key = "scope", .val = CLAUDE_SCOPE },
        .{ .key = "code_challenge", .val = challenge },
        .{ .key = "code_challenge_method", .val = "S256" },
        .{ .key = "state", .val = state },
    });
    const auth_url = try authorizeUrl(self, aa, qs);
    const prompt = try std.fmt.allocPrint(
        aa,
        "Open this URL in any browser to sign in with Claude:\n  {s}\n\nAfter approving, paste the code, code#state, or callback URL here: ",
        .{auth_url},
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
    const code = try parseClaudeAuthorizationInput(aa, raw_line, state);
    const body = try util.stringifyObject(aa, &.{
        .{ .key = "grant_type", .val = "authorization_code" },
        .{ .key = "code", .val = code },
        .{ .key = "redirect_uri", .val = CLAUDE_REDIRECT },
        .{ .key = "client_id", .val = CLAUDE_CLIENT_ID },
        .{ .key = "code_verifier", .val = verifier },
        .{ .key = "state", .val = state },
    });
    const url = try tokenUrl(self, aa);
    var resp = self.postJson(url, body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    defer resp.deinit(self.allocator);
    if (resp.status < 200 or resp.status >= 300) return error.AuthFailed;
    const token_val = json_util.parseLeaky(aa, resp.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AuthFailed,
    };
    return persistClaudeTokensUnderLock(self, token_val);
}

const PersistClaudeCtx = struct {
    token_val: Value,
    device_id: []const u8,
};

fn persistClaudeApply(sa: Allocator, obj: *json_util.ObjectMap, ctx: PersistClaudeCtx, now_s: f64) AuthError!void {
    try applyClaudeTokenResponse(sa, obj, ctx.token_val, now_s, true);
    try json_util.putString(sa, obj, "device_id", ctx.device_id);
}

fn persistClaudeExtract(allocator: Allocator, obj_val: Value, _: PersistClaudeCtx) Allocator.Error!ClaudeLoginResult {
    const uuid_dup: ?[]u8 = if (json_util.getString(obj_val, "account_uuid")) |u|
        (if (u.len > 0) try allocator.dupe(u8, u) else null)
    else
        null;
    return .{ .account_uuid = uuid_dup };
}

fn persistClaudeTokensUnderLock(self: AuthStore, token_val: Value) AuthError!ClaudeLoginResult {
    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const kept = existingDeviceId(self, aa);
    var generated: [64]u8 = undefined;
    const device_id = if (kept) |id| id else blk: {
        var raw: [32]u8 = undefined;
        self.io.random(&raw);
        generated = std.fmt.bytesToHex(raw, .lower);
        break :blk generated[0..];
    };
    return self.persistIsolatedUnderLock(
        "claude",
        ClaudeLoginResult,
        PersistClaudeCtx{ .token_val = token_val, .device_id = device_id },
        persistClaudeApply,
        persistClaudeExtract,
    );
}

pub fn logoutClaude(self: AuthStore) !bool {
    var refresh_token_opt: ?[]u8 = null;
    defer if (refresh_token_opt) |rt| self.allocator.free(rt);
    {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = try self.loadAuthObjLeaky(arena.allocator());
        const obj = AuthStore.getIsolatedObject(root, "claude") orelse return false;
        if (json_util.getString(obj, "refresh_token")) |rt| {
            if (rt.len > 0) refresh_token_opt = try self.allocator.dupe(u8, rt);
        }
    }
    const outcome = try self.logoutIsolated("claude", refresh_token_opt);
    return outcome == .removed;
}

fn accountUuidFromToken(token_val: Value) ?[]const u8 {
    if (json_util.getString(token_val, "account_uuid")) |u| {
        if (u.len > 0) return u;
    }
    const account = token_val.object.get("account") orelse return null;
    if (account != .object) return null;
    const uuid = json_util.getString(account, "uuid") orelse return null;
    if (uuid.len == 0) return null;
    return uuid;
}

pub fn applyClaudeTokenResponse(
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
    if (accountUuidFromToken(token_val)) |uuid| {
        try json_util.putString(aa, obj, "account_uuid", uuid);
    }
    const MAX_EXPIRES_IN_S: f64 = 10.0 * 365.0 * 86400.0;
    const expires_at: i64 = blk: {
        if (token_val.object.get("expires_in") != null) {
            const ei = json_util.getFloat(token_val, "expires_in") orelse return error.AuthFailed;
            if (!std.math.isFinite(ei) or ei <= 0.0 or ei > MAX_EXPIRES_IN_S) return error.AuthFailed;
            break :blk @intFromFloat(@floor(now_s + ei));
        }
        if (!require_refresh) {
            if (json_util.getFloat(Value{ .object = obj.* }, "expires_at")) |prev| {
                if (prev > 0.0) break :blk @intFromFloat(@floor(prev));
            }
        }
        break :blk @intFromFloat(@floor(now_s + 3600.0));
    };
    try json_util.putInt(aa, obj, "expires_at", expires_at);
    try json_util.putString(aa, obj, "client_id", CLAUDE_CLIENT_ID);
}

test "parseClaudeAuthorizationInput accepts code, code#state, and callback URL" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    const state = "state-token-value-123456";
    try std.testing.expectEqualStrings("auth-code-value-16", try parseClaudeAuthorizationInput(aa, "auth-code-value-16", state));
    try std.testing.expectEqualStrings("auth-code-value-16", try parseClaudeAuthorizationInput(aa, "auth-code-value-16#state-token-value-123456", state));
    try std.testing.expectEqualStrings(
        "auth-code-value-16",
        try parseClaudeAuthorizationInput(aa, "https://platform.claude.com/oauth/code/callback?code=auth-code-value-16&state=state-token-value-123456", state),
    );
    try std.testing.expectError(error.AuthFailed, parseClaudeAuthorizationInput(aa, "auth-code-value-16#wrong-state-value", state));
    try std.testing.expectError(error.AuthFailed, parseClaudeAuthorizationInput(aa, "https://evil.example/callback?code=auth-code-value-16&state=state-token-value-123456", state));
}
