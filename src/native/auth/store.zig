const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const pmod = core.providers.mod;

const store = @import("../store.zig");
const http = @import("../http.zig");
const util = @import("util.zig");
const chatgpt = @import("chatgpt.zig");
const grok = @import("grok.zig");
const codex = @import("codex.zig");
const claude = @import("claude.zig");

pub const Value = util.Value;
pub const AsyncRefreshKind = util.AsyncRefreshKind;
pub const AuthError = util.AuthError;
pub const GrokLoginError = util.GrokLoginError;

pub const ResolvedCreds = struct {
    token: ?[]u8,
    auth_kind: []const u8,
    is_chatgpt_plan: bool,
    is_grok_plan: bool = false,
    is_codex_plan: bool = false,
    is_claude_plan: bool = false,
    effective_api_base: ?[]const u8 = null,
    chatgpt_account_id: ?[]u8 = null,
    claude_account_uuid: ?[]u8 = null,
    claude_device_id: ?[]u8 = null,

    pub fn deinit(self: *ResolvedCreds, allocator: Allocator) void {
        if (self.token) |t| allocator.free(t);
        if (self.chatgpt_account_id) |v| allocator.free(v);
        if (self.claude_account_uuid) |v| allocator.free(v);
        if (self.claude_device_id) |v| allocator.free(v);
        self.token = null;
        self.chatgpt_account_id = null;
        self.claude_account_uuid = null;
        self.claude_device_id = null;
    }
};

pub const IsolatedTokenResult = struct {
    token: []u8,
    extra: ?[]u8 = null,
    extra2: ?[]u8 = null,

    pub fn deinit(self: *IsolatedTokenResult, allocator: Allocator) void {
        if (self.token.len > 0) allocator.free(self.token);
        if (self.extra) |v| allocator.free(v);
        if (self.extra2) |v| allocator.free(v);
        self.token = &.{};
        self.extra = null;
        self.extra2 = null;
    }
};

pub const IsolatedStatusFields = struct {
    identity: ?[]u8,
    issuer: ?[]u8,
    expires_at: f64,
    expired: bool,
    has_refresh: bool,

    pub fn deinit(self: *IsolatedStatusFields, allocator: Allocator) void {
        if (self.identity) |id| allocator.free(id);
        if (self.issuer) |i| allocator.free(i);
        self.identity = null;
        self.issuer = null;
    }
};

pub const AsyncRefreshState = struct {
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
var codex_async_refresh: AsyncRefreshState = .{};
var claude_async_refresh: AsyncRefreshState = .{};
var host_id_mutex: Io.Mutex = .init;

pub fn asyncRefreshState(kind: AsyncRefreshKind) *AsyncRefreshState {
    return switch (kind) {
        .chatgpt => &chatgpt_async_refresh,
        .grok => &grok_async_refresh,
        .codex => &codex_async_refresh,
        .claude => &claude_async_refresh,
    };
}

fn hashHomePath(home: []const u8) u64 {
    const h = std.hash.Wyhash.hash(0, std.mem.trimEnd(u8, home, "/"));
    return if (h == 0) 1 else h;
}

pub fn isAsyncRefreshInflight() bool {
    return chatgpt_async_refresh.inflight.load(.acquire) or
        grok_async_refresh.inflight.load(.acquire) or
        codex_async_refresh.inflight.load(.acquire) or
        claude_async_refresh.inflight.load(.acquire);
}

/// Joins any in-flight or completed background OAuth refresh worker threads.
pub fn waitForAsyncRefresh() void {
    if (comptime builtin.single_threaded or !build_options.enable_oauth) return;
    const io = Io.Threaded.global_single_threaded.io();
    const states = [_]*AsyncRefreshState{ &chatgpt_async_refresh, &grok_async_refresh, &codex_async_refresh, &claude_async_refresh };
    for (states) |state| {
        state.mutex.lockUncancelable(io);
        const th = state.thread;
        state.thread = null;
        state.mutex.unlock(io);
        if (th) |t| t.join();
    }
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
        const key = switch (ctx.kind) {
            .grok => "HANDZ_GROK_AUTH_ISSUER",
            .codex => "HANDZ_CODEX_AUTH_BASE",
            .chatgpt => "HANDZ_AUTH_BASE",
            .claude => "HANDZ_CLAUDE_AUTH_BASE",
        };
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
            if (chatgpt.refreshLocked(bg_store, false, util.ASYNC_REFRESH_MARGIN_S, null)) |tok| {
                alloc.free(tok);
                succeeded = true;
            } else |_| {}
        },
        .grok => if (comptime build_options.enable_grok_oauth) {
            if (grok.refreshGrokLocked(bg_store, false, util.ASYNC_REFRESH_MARGIN_S, null)) |tok| {
                alloc.free(tok);
                succeeded = true;
            } else |_| {}
        },
        .codex => if (comptime build_options.enable_codex_oauth) {
            if (codex.refreshCodexLocked(bg_store, false, util.ASYNC_REFRESH_MARGIN_S, null)) |tok| {
                alloc.free(tok);
                succeeded = true;
            } else |_| {}
        },
        .claude => if (comptime build_options.enable_claude_oauth) {
            if (claude.refreshClaudeLocked(bg_store, false, util.ASYNC_REFRESH_MARGIN_S, null)) |tok| {
                alloc.free(tok);
                succeeded = true;
            } else |_| {}
        },
    }
}

fn dupOptionalField(allocator: Allocator, obj: Value, field_opt: ?[]const u8) Allocator.Error!?[]u8 {
    const field = field_opt orelse return null;
    const val = json_util.getString(obj, field) orelse return null;
    if (val.len == 0) return null;
    return try allocator.dupe(u8, val);
}

fn buildIsolatedTokenResult(
    allocator: Allocator,
    token: []const u8,
    obj: Value,
    extra_field: ?[]const u8,
    extra_field2: ?[]const u8,
) Allocator.Error!IsolatedTokenResult {
    const tok_dup = try allocator.dupe(u8, token);
    errdefer allocator.free(tok_dup);
    const extra_dup = try dupOptionalField(allocator, obj, extra_field);
    errdefer if (extra_dup) |v| allocator.free(v);
    const extra2_dup = try dupOptionalField(allocator, obj, extra_field2);
    return .{
        .token = tok_dup,
        .extra = extra_dup,
        .extra2 = extra2_dup,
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

    pub fn codexAuthBase(self: AuthStore) []const u8 {
        if (self.environ_map) |em| {
            if (em.get("HANDZ_CODEX_AUTH_BASE")) |v| {
                const trimmed = std.mem.trimEnd(u8, v, "/");
                if (trimmed.len > 0) return trimmed;
            }
        }
        return codex.CODEX_AUTH_BASE;
    }

    pub fn claudeAuthBase(self: AuthStore) ?[]const u8 {
        if (self.environ_map) |em| {
            if (em.get("HANDZ_CLAUDE_AUTH_BASE")) |v| {
                const trimmed = std.mem.trimEnd(u8, v, "/");
                if (trimmed.len > 0) return trimmed;
            }
        }
        return null;
    }

    pub fn grokIssuer(self: AuthStore) []const u8 {
        if (self.environ_map) |em| {
            if (em.get("HANDZ_GROK_AUTH_ISSUER")) |v| {
                const trimmed = std.mem.trimEnd(u8, v, "/");
                if (trimmed.len > 0) return trimmed;
            }
        }
        return grok.GROK_ISSUER;
    }

    pub fn oauthPollOverrideMs(self: AuthStore, key: []const u8) ?u64 {
        const em = self.environ_map orelse return null;
        const raw = em.get(key) orelse return null;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return null;
        return std.fmt.parseInt(u64, trimmed, 10) catch null;
    }

    pub fn authPath(self: AuthStore, allocator: Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/auth.json", .{std.mem.trimEnd(u8, self.home, "/")});
    }

    pub fn lockPath(self: AuthStore, allocator: Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/auth.lock", .{std.mem.trimEnd(u8, self.home, "/")});
    }

    fn hostIdPath(self: AuthStore, allocator: Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/host_id", .{std.mem.trimEnd(u8, self.home, "/")});
    }

    pub fn nowSec(self: AuthStore) f64 {
        return @as(f64, @floatFromInt(store.nowMs(self.io))) / 1000.0;
    }

    pub fn postJson(self: AuthStore, url: []const u8, body: []const u8) !http.HttpResponse {
        const transport = http.Transport.init(self.allocator, self.io, self.environ_map);
        const hdrs = [_]http.RawHeader{
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json" },
        };
        return transport.request(.POST, url, .{
            .headers = &hdrs,
            .body = body,
            .socket_timeout_ms = util.OAUTH_HTTP_TIMEOUT_MS,
        });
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

    pub fn loadAuthObjLeaky(self: AuthStore, aa: Allocator) !json_util.ObjectMap {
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

    pub fn saveAuthObj(self: AuthStore, aa: Allocator, root: json_util.ObjectMap) !void {
        const path = try self.authPath(aa);
        const encoded = try json_util.stringifyPretty(aa, Value{ .object = root });
        const with_nl = try std.fmt.allocPrint(aa, "{s}\n", .{encoded});
        try store.writeFileAtomicSync(self.allocator, self.io, path, with_nl, true, .full);
    }

    pub fn persistRefreshedAuth(self: AuthStore, aa: Allocator, root: json_util.ObjectMap) AuthError!void {
        self.saveAuthObj(aa, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                util.warnAuth(self.io, "failed to persist refreshed auth.json; retrying once", err);
                self.saveAuthObj(aa, root) catch |retry_err| switch (retry_err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        util.warnAuth(self.io, "failed to persist refreshed auth.json after retry; using in-memory token", retry_err);
                    },
                };
            },
        };
    }

    pub fn getActiveAccount(root: json_util.ObjectMap) ?Value {
        const active_val = root.get("active") orelse return null;
        if (active_val != .string or active_val.string.len == 0) return null;
        const accounts_val = root.get("accounts") orelse return null;
        if (accounts_val != .object) return null;
        const acct = accounts_val.object.get(active_val.string) orelse return null;
        if (acct != .object) return null;
        return acct;
    }

    pub fn getActiveAccountPtr(root: *json_util.ObjectMap) ?*json_util.ObjectMap {
        const active_val = root.get("active") orelse return null;
        if (active_val != .string or active_val.string.len == 0) return null;
        const active_key = active_val.string;
        const accounts_val = root.getPtr("accounts") orelse return null;
        if (accounts_val.* != .object) return null;
        const acct_ptr = accounts_val.object.getPtr(active_key) orelse return null;
        if (acct_ptr.* != .object) return null;
        return &acct_ptr.object;
    }

    pub fn getIsolatedObject(root: json_util.ObjectMap, key: []const u8) ?Value {
        const v = root.get(key) orelse return null;
        if (v != .object) return null;
        return v;
    }

    pub fn getIsolatedObjectPtr(root: *json_util.ObjectMap, key: []const u8) ?*json_util.ObjectMap {
        const v = root.getPtr(key) orelse return null;
        if (v.* != .object) return null;
        return &v.object;
    }

    pub fn hasIsolatedLogin(self: AuthStore, key: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const root = self.loadAuthObjLeaky(arena.allocator()) catch return false;
        const obj = getIsolatedObject(root, key) orelse return false;
        if (json_util.getString(obj, "refresh_token")) |rt| {
            if (rt.len > 0) return true;
        }
        if (json_util.getString(obj, "access_token")) |at| {
            const exp = json_util.getFloat(obj, "expires_at") orelse 0.0;
            if (at.len > 0 and exp > self.nowSec()) return true;
        }
        return false;
    }

    pub fn isolatedStatusFields(
        self: AuthStore,
        key: []const u8,
        include_issuer: bool,
        identity_field: []const u8,
    ) Allocator.Error!?IsolatedStatusFields {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const root = self.loadAuthObjLeaky(aa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        const obj = getIsolatedObject(root, key) orelse return null;
        const at = json_util.getString(obj, "access_token") orelse "";
        const rt = json_util.getString(obj, "refresh_token") orelse "";
        if (at.len == 0 and rt.len == 0) return null;

        const identity_dup: ?[]u8 = if (json_util.getString(obj, identity_field)) |id|
            (if (id.len > 0) try self.allocator.dupe(u8, id) else null)
        else
            null;
        errdefer if (identity_dup) |id| self.allocator.free(id);

        const issuer_dup: ?[]u8 = if (include_issuer) blk: {
            if (json_util.getString(obj, "issuer")) |iss| {
                if (iss.len > 0) break :blk try self.allocator.dupe(u8, iss);
            }
            break :blk null;
        } else null;
        errdefer if (issuer_dup) |i| self.allocator.free(i);

        const expires_at = json_util.getFloat(obj, "expires_at") orelse 0.0;
        return .{
            .identity = identity_dup,
            .issuer = issuer_dup,
            .expires_at = expires_at,
            .expired = expires_at <= self.nowSec(),
            .has_refresh = rt.len > 0,
        };
    }

    pub fn isolatedAccessToken(
        self: AuthStore,
        key: []const u8,
        force_refresh: bool,
        kind: AsyncRefreshKind,
        extra_field: ?[]const u8,
        extra_field2: ?[]const u8,
        comptime refresher: fn (AuthStore, Allocator, *json_util.ObjectMap) AuthError!void,
    ) AuthError!IsolatedTokenResult {
        var seen_token: ?[]u8 = null;
        defer if (seen_token) |s| self.allocator.free(s);
        {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const root = self.loadAuthObjLeaky(arena.allocator()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.NeedLogin,
            };
            const obj = getIsolatedObject(root, key) orelse return error.NeedLogin;
            const cur_tok = json_util.getString(obj, "access_token");
            const rt = json_util.getString(obj, "refresh_token");
            const expires_at = json_util.getFloat(obj, "expires_at") orelse 0.0;
            const now_sec = self.nowSec();
            if (!force_refresh and cur_tok != null and cur_tok.?.len > 0) {
                if (rt == null or rt.?.len == 0) {
                    if (expires_at > now_sec) {
                        return buildIsolatedTokenResult(self.allocator, cur_tok.?, obj, extra_field, extra_field2);
                    }
                } else if (expires_at - util.SYNC_REFRESH_MARGIN_S > now_sec) {
                    if (expires_at - util.ASYNC_REFRESH_MARGIN_S <= now_sec) {
                        self.spawnAsyncRefresh(kind);
                    }
                    return buildIsolatedTokenResult(self.allocator, cur_tok.?, obj, extra_field, extra_field2);
                }
            }
            if (rt == null or rt.?.len == 0) return error.NeedLogin;
            if (cur_tok) |t| seen_token = try self.allocator.dupe(u8, t);
        }
        return self.refreshIsolatedLocked(key, force_refresh, util.SYNC_REFRESH_MARGIN_S, seen_token, extra_field, extra_field2, refresher);
    }

    pub fn refreshIsolatedLocked(
        self: AuthStore,
        key: []const u8,
        force_refresh: bool,
        margin_s: f64,
        seen_token: ?[]const u8,
        extra_field: ?[]const u8,
        extra_field2: ?[]const u8,
        comptime refresher: fn (AuthStore, Allocator, *json_util.ObjectMap) AuthError!void,
    ) AuthError!IsolatedTokenResult {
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
        const obj_ptr = getIsolatedObjectPtr(&root, key) orelse return error.NeedLogin;
        const obj_val = Value{ .object = obj_ptr.* };
        const rt = json_util.getString(obj_val, "refresh_token") orelse return error.NeedLogin;
        if (rt.len == 0) return error.NeedLogin;

        const cur_tok = json_util.getString(obj_val, "access_token");
        const expires_at = json_util.getFloat(obj_val, "expires_at") orelse 0.0;
        const fresh = expires_at - margin_s > self.nowSec();
        const token_changed = if (seen_token) |s|
            (if (cur_tok) |c| !std.mem.eql(u8, s, c) else true)
        else
            (cur_tok != null and cur_tok.?.len > 0);
        if (fresh and cur_tok != null and cur_tok.?.len > 0 and (!force_refresh or token_changed)) {
            return buildIsolatedTokenResult(self.allocator, cur_tok.?, obj_val, extra_field, extra_field2);
        }

        refresher(self, aa, obj_ptr) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NeedLogin => {
                var clear_root = root;
                // Re-check auth.json before clearing: another process may have already rotated tokens.
                if (self.loadAuthObjLeaky(aa)) |latest_root| {
                    clear_root = latest_root;
                    if (getIsolatedObject(latest_root, key)) |latest_obj| {
                        const latest_rt = json_util.getString(latest_obj, "refresh_token") orelse "";
                        const latest_tok = json_util.getString(latest_obj, "access_token") orelse "";
                        const latest_exp = json_util.getFloat(latest_obj, "expires_at") orelse 0.0;
                        const rt_rotated = latest_rt.len > 0 and !std.mem.eql(u8, latest_rt, rt);
                        const tok_rotated = latest_tok.len > 0 and (cur_tok == null or !std.mem.eql(u8, latest_tok, cur_tok.?));
                        if ((rt_rotated or tok_rotated) and latest_tok.len > 0 and latest_exp - margin_s > self.nowSec()) {
                            return buildIsolatedTokenResult(self.allocator, latest_tok, latest_obj, extra_field, extra_field2);
                        }
                        if (rt_rotated) {
                            return error.AuthFailed;
                        }
                    }
                } else |load_err| switch (load_err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                }
                if (clear_root.orderedRemove(key)) {
                    self.saveAuthObj(aa, clear_root) catch |save_err| switch (save_err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.AuthFailed,
                    };
                }
                return error.NeedLogin;
            },
            else => return err,
        };

        try self.persistRefreshedAuth(aa, root);
        const updated_val = Value{ .object = obj_ptr.* };
        const updated_tok = json_util.getString(updated_val, "access_token") orelse return error.AuthFailed;
        return buildIsolatedTokenResult(self.allocator, updated_tok, updated_val, extra_field, extra_field2);
    }

    pub fn persistIsolatedUnderLock(
        self: AuthStore,
        key: []const u8,
        comptime ResultT: type,
        ctx: anytype,
        comptime apply_fn: fn (Allocator, *json_util.ObjectMap, ?Value, @TypeOf(ctx), f64) AuthError!void,
        comptime extract_fn: fn (Allocator, Value, @TypeOf(ctx)) Allocator.Error!ResultT,
    ) AuthError!ResultT {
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
        const existing = getIsolatedObject(root, key);
        var obj: json_util.ObjectMap = .empty;
        try apply_fn(sa, &obj, existing, ctx, self.nowSec());
        try json_util.putValue(sa, &root, key, .{ .object = obj });

        self.saveAuthObj(sa, root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.AuthFailed,
        };
        return try extract_fn(self.allocator, Value{ .object = obj }, ctx);
    }

    pub const LogoutIsolatedOutcome = enum {
        removed,
        not_present,
        token_changed,
    };

    /// Removes isolated `key` under `<home>/auth.lock`. When `expected_rt_opt` is given,
    /// re-verifies `cur_rt == expected_rt` under lock so a concurrent fresh login is never wiped.
    pub fn logoutIsolated(self: AuthStore, key: []const u8, expected_rt_opt: ?[]const u8) !LogoutIsolatedOutcome {
        const lp = try self.lockPath(self.allocator);
        defer self.allocator.free(lp);
        var lk = try store.FileLock.acquire(self.io, lp);
        defer lk.release();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var root = try self.loadAuthObjLeaky(aa);
        if (expected_rt_opt) |expected_rt| {
            const cur_obj = getIsolatedObject(root, key) orelse return .not_present;
            const cur_rt = json_util.getString(cur_obj, "refresh_token") orelse return .token_changed;
            if (!std.mem.eql(u8, cur_rt, expected_rt)) return .token_changed;
        }
        if (!root.orderedRemove(key)) return .not_present;
        try self.saveAuthObj(aa, root);
        return .removed;
    }

    pub fn spawnAsyncRefresh(self: AuthStore, kind: AsyncRefreshKind) void {
        if (comptime builtin.single_threaded or !build_options.enable_oauth) return;
        const state = asyncRefreshState(kind);
        const now_s: i64 = @divFloor(store.nowMs(self.io), 1000);
        const home_hash = hashHomePath(self.home);
        const last_fail = state.last_fail_s.load(.acquire);
        if (last_fail > 0 and
            state.last_fail_home.load(.acquire) == home_hash and
            now_s >= last_fail and
            (now_s - last_fail) < util.ASYNC_REFRESH_FAIL_COOLDOWN_S)
        {
            return;
        }
        // Guard against refresh storms when an issuer mints short-TTL (<= 600s) access tokens.
        const last_ok = state.last_success_s.load(.acquire);
        if (last_ok > 0 and
            state.last_success_home.load(.acquire) == home_hash and
            now_s >= last_ok and
            (now_s - last_ok) < util.ASYNC_REFRESH_SUCCESS_COOLDOWN_S)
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
            const base_key = switch (kind) {
                .grok => "HANDZ_GROK_AUTH_ISSUER",
                .codex => "HANDZ_CODEX_AUTH_BASE",
                .chatgpt => "HANDZ_AUTH_BASE",
                .claude => "HANDZ_CLAUDE_AUTH_BASE",
            };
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
        const keys = try util.ensureChildObjectPtr(aa, &root, "api_keys");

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

    // ---- ChatGPT delegates ----

    pub fn hasChatGptLogin(self: AuthStore) bool {
        return chatgpt.hasChatGptLogin(self);
    }

    pub fn activeAccountSummary(self: AuthStore) !?chatgpt.AccountSummary {
        return chatgpt.activeAccountSummary(self);
    }

    pub fn accessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
        return chatgpt.accessToken(self, force_refresh);
    }

    pub fn loginChatGpt(self: AuthStore, opts: chatgpt.LoginOptions) AuthError!chatgpt.LoginResult {
        return chatgpt.loginChatGpt(self, opts);
    }

    pub fn logoutChatGpt(self: AuthStore) !bool {
        return chatgpt.logoutChatGpt(self);
    }

    // ---- Grok delegates ----

    pub fn hasGrokLogin(self: AuthStore) bool {
        return grok.hasGrokLogin(self);
    }

    pub fn grokStatus(self: AuthStore) !?grok.GrokAccountStatus {
        return grok.grokStatus(self);
    }

    pub fn grokAccessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
        return grok.grokAccessToken(self, force_refresh);
    }

    pub fn loginGrokDeviceCode(self: AuthStore, stderr_out: bool) GrokLoginError!grok.GrokLoginResult {
        return grok.loginGrokDeviceCode(self, stderr_out);
    }

    pub fn logoutGrok(self: AuthStore) !bool {
        return grok.logoutGrok(self);
    }

    // ---- Codex delegates ----

    pub fn hasCodexLogin(self: AuthStore) bool {
        return codex.hasCodexLogin(self);
    }

    pub fn codexStatus(self: AuthStore) !?codex.CodexAccountStatus {
        return codex.codexStatus(self);
    }

    pub fn codexAccessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
        return codex.codexAccessToken(self, force_refresh);
    }

    pub fn codexResolvedCreds(self: AuthStore, force_refresh: bool) AuthError!ResolvedCreds {
        return codex.codexResolvedCreds(self, force_refresh);
    }

    pub fn loginCodexDeviceCode(self: AuthStore, stderr_out: bool) GrokLoginError!codex.CodexLoginResult {
        return codex.loginCodexDeviceCode(self, stderr_out);
    }

    pub fn logoutCodex(self: AuthStore) !codex.CodexLogoutResult {
        return codex.logoutCodex(self);
    }

    // ---- Claude delegates ----

    pub fn hasClaudeLogin(self: AuthStore) bool {
        return claude.hasClaudeLogin(self);
    }

    pub fn claudeStatus(self: AuthStore) !?claude.ClaudeAccountStatus {
        return claude.claudeStatus(self);
    }

    pub fn claudeAccessToken(self: AuthStore, force_refresh: bool) AuthError![]u8 {
        return claude.claudeAccessToken(self, force_refresh);
    }

    pub fn claudeResolvedCreds(self: AuthStore, force_refresh: bool) AuthError!ResolvedCreds {
        return claude.claudeResolvedCreds(self, force_refresh);
    }

    pub fn loginClaude(self: AuthStore, opts: claude.ClaudeLoginOptions) AuthError!claude.ClaudeLoginResult {
        return claude.loginClaude(self, opts);
    }

    pub fn logoutClaude(self: AuthStore) !bool {
        return claude.logoutClaude(self);
    }

    // ---- Credential routing ----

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
            return auth_mode == .chatgpt and util.isAllowedExplicitOAuthBase(api_base, .chatgpt);
        }
        if (comptime !build_options.enable_chatgpt_oauth) return false;

        const default_base = pmod.ProviderKind.openai_responses.defaultApiBase();
        const effective_base = if (api_base.len > 0) api_base else default_base;
        if (!util.isExactOpenAiApiBase(effective_base)) {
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
            return auth_mode == .grok and util.isAllowedExplicitOAuthBase(api_base, .grok);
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

    /// Determines whether a request should authenticate with the Codex OAuth token:
    /// Only `.openai_responses` can use Codex OAuth.
    /// Explicit `.codex` pins to `isAllowedExplicitOAuthBase(api_base, .codex)`.
    /// `.auto` signs strictly for `https://chatgpt.com/backend-api/codex` or (when no ChatGPT
    /// login or API key is configured) exact `https://api.openai.com/v1` — NEVER loopback URLs.
    pub fn codexPlanSigns(
        self: AuthStore,
        provider: pmod.ProviderKind,
        auth_mode: harness.AuthMode,
        api_base: []const u8,
        api_key_env: ?[]const u8,
    ) bool {
        if (provider != .openai_responses) return false;
        if (auth_mode != .auto) {
            return auth_mode == .codex and util.isAllowedExplicitOAuthBase(api_base, .codex);
        }
        if (comptime !build_options.enable_codex_oauth) return false;
        if (!self.hasCodexLogin()) return false;
        if (util.isStrictCodexEndpoint(api_base)) return true;
        if ((comptime build_options.enable_chatgpt_oauth) and self.hasChatGptLogin()) return false;
        const default_base = pmod.ProviderKind.openai_responses.defaultApiBase();
        const effective = if (api_base.len > 0) api_base else default_base;
        if (!util.isExactOpenAiApiBase(effective)) return false;
        if (self.resolveApiKey("OPENAI_API_KEY") catch null) |k| {
            self.allocator.free(k);
            return false;
        }
        if (api_key_env) |env| {
            if (env.len > 0 and !std.mem.eql(u8, env, "OPENAI_API_KEY")) {
                if (self.resolveApiKey(env) catch null) |k| {
                    self.allocator.free(k);
                    return false;
                }
            }
        }
        return true;
    }

    /// Determines whether a request should authenticate with the Claude OAuth token:
    /// Only `.anthropic` can use Claude OAuth.
    /// Explicit `.claude` pins to `isAllowedExplicitOAuthBase(api_base, .claude)`.
    /// `.auto` signs strictly for `https://api.anthropic.com` after API-key resolution fails.
    pub fn claudePlanSigns(
        self: AuthStore,
        provider: pmod.ProviderKind,
        auth_mode: harness.AuthMode,
        api_base: []const u8,
        api_key_env: ?[]const u8,
    ) bool {
        if (provider != .anthropic) return false;
        if (auth_mode != .auto) {
            return auth_mode == .claude and util.isAllowedExplicitOAuthBase(api_base, .claude);
        }
        if (comptime !build_options.enable_claude_oauth) return false;
        if (!util.isExactAnthropicApiBase(api_base)) return false;
        const env_name = if (api_key_env) |e|
            (if (e.len > 0) e else provider.defaultApiKeyEnv())
        else
            provider.defaultApiKeyEnv();
        if (self.resolveApiKey(env_name) catch null) |k| {
            self.allocator.free(k);
            return false;
        }
        return self.hasClaudeLogin();
    }

    /// Resolves the credential for a model call.
    pub fn resolveCredentials(
        self: AuthStore,
        provider: pmod.ProviderKind,
        auth_mode: harness.AuthMode,
        api_base: []const u8,
        api_key_env: ?[]const u8,
        force_refresh: bool,
    ) AuthError!ResolvedCreds {
        if (auth_mode == .grok) {
            if (provider != .openai_responses or !util.isAllowedExplicitOAuthBase(api_base, .grok)) {
                return error.InvalidOAuthEndpoint;
            }
            const tok = try self.grokAccessToken(force_refresh);
            return .{
                .token = tok,
                .auth_kind = "grok",
                .is_chatgpt_plan = false,
                .is_grok_plan = true,
                .effective_api_base = grok.GROK_PROXY_API_BASE,
            };
        }
        if (auth_mode == .chatgpt) {
            if (provider != .openai_responses or !util.isAllowedExplicitOAuthBase(api_base, .chatgpt)) {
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
        if (auth_mode == .codex) {
            if (provider != .openai_responses or !util.isAllowedExplicitOAuthBase(api_base, .codex)) {
                return error.InvalidOAuthEndpoint;
            }
            return codex.codexResolvedCreds(self, force_refresh);
        }
        if (auth_mode == .claude) {
            if (provider != .anthropic or !util.isAllowedExplicitOAuthBase(api_base, .claude)) {
                return error.InvalidOAuthEndpoint;
            }
            return claude.claudeResolvedCreds(self, force_refresh);
        }
        if (self.grokPlanSigns(provider, auth_mode, api_base, api_key_env)) {
            const tok = try self.grokAccessToken(force_refresh);
            return .{
                .token = tok,
                .auth_kind = "grok",
                .is_chatgpt_plan = false,
                .is_grok_plan = true,
                .effective_api_base = grok.GROK_PROXY_API_BASE,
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
        if (self.codexPlanSigns(provider, auth_mode, api_base, api_key_env)) {
            return codex.codexResolvedCreds(self, force_refresh);
        }
        // Never send an API key to chatgpt.com/backend-api/codex under `--auth auto` or `--auth api_key`.
        if (util.isStrictCodexEndpoint(api_base)) {
            if (auth_mode == .auto and provider == .openai_responses) {
                return if (comptime build_options.enable_codex_oauth) error.NeedLogin else error.OAuthDisabled;
            }
            if (auth_mode == .auto or auth_mode == .api_key) {
                return error.InvalidOAuthEndpoint;
            }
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
        if (self.claudePlanSigns(provider, auth_mode, api_base, api_key_env)) {
            return claude.claudeResolvedCreds(self, force_refresh);
        }
        return .{
            .token = null,
            .auth_kind = "none",
            .is_chatgpt_plan = false,
            .is_grok_plan = false,
            .effective_api_base = null,
        };
    }
};
