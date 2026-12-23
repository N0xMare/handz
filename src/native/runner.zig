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
const ws = @import("ws.zig");
const exec = @import("exec.zig");
const auth = @import("auth.zig");
const engine_plugin = @import("engine_plugin.zig");

const is_posix_pipes = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

pub const config = @import("runner/config.zig");
pub const transports = @import("runner/transports.zig");

const NetSocketGuard = transports.NetSocketGuard;
const NetWsClientPtr = transports.NetWsClientPtr;
const PersistentWs = transports.PersistentWs;
const SessionLogHandles = config.SessionLogHandles;
const TranscriptStatCache = config.TranscriptStatCache;
const PersistState = config.PersistState;
const SessionDirs = config.SessionDirs;

fn resetNetConnections(session_transport: *exec.HookTransport) void {
    if (comptime build_options.enable_net) {
        session_transport.resetConnections();
    }
}

pub const Value = json_util.Value;

pub const MAX_HOOK_CONTINUATIONS: u32 = 16;
pub const MAX_PARALLEL_TOOLS: u8 = config.MAX_PARALLEL_TOOLS;
const HOOK_OUTPUT_PREVIEW_BYTES: usize = 2048;

pub const EventSink = config.EventSink;

pub const UsageSink = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, meta: *const core.meter.Meta) void,
};

pub const WARM_SESSION_MAX_BYTES: usize = 16 * 1024 * 1024;

pub const RunOutcome = struct {
    status: harness.SessionStatus,
    summary: []u8,
    meta: core.meter.Meta,
    model: []u8,
    session_dir: []u8,

    pub fn deinit(self: *RunOutcome, allocator: Allocator) void {
        allocator.free(self.summary);
        allocator.free(self.model);
        allocator.free(self.session_dir);
    }
};

/// Thread-safe control handle allowing another thread (Ctrl-C handler, daemon HTTP `/cancel`/`/steer`,
/// ACP `session/cancel`, MCP `hz_cancel`/`hz_steer`) to interrupt or steer a live runner!
pub const RunControl = struct {
    io: Io,
    allocator: Allocator,
    mutex: Io.Mutex = .init,
    cancelled: std.atomic.Value(bool) = .init(false),
    socket_guard: NetSocketGuard = .{},
    active_proc: exec.ActiveProcess = .{},
    /// Protected by `mutex`. Only non-null while a live `WsClient` is open; cleared under `mutex`
    /// BEFORE `client.deinit()`, so `cancel()` never races destruction.
    active_ws: NetWsClientPtr = null,
    /// Protected by `mutex`. While registered, ID zero means waiting for a slot;
    /// a nonzero ID targets the current generation.
    active_engine: ?*engine_plugin.SharedEngine = null,
    active_engine_request_id: u64 = 0,
    /// Protected by `mutex`. Non-empty only while a parallel bash batch is executing; cleared under
    /// `mutex` before worker handles go out of scope.
    active_parallel_procs: []exec.ActiveProcess = &.{},
    /// Diagnostic flag set while the runner thread is inside `recvTextWakeable`.
    ws_in_recv: bool = false,
    /// Lazily initialized non-blocking `O_CLOEXEC` self-pipe waking `WsClient.recvTextWakeable`
    /// whenever `steer()` or `cancel()` arrives from another thread (keeping all WS/TLS I/O
    /// strictly single-threaded on the runner thread).
    wakeup_r: if (is_posix_pipes) std.posix.fd_t else i32 = -1,
    wakeup_w: if (is_posix_pipes) std.posix.fd_t else i32 = -1,
    has_queued_steers: std.atomic.Value(bool) = .init(false),
    queued_steers: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: Allocator, io: Io) RunControl {
        return .{ .io = io, .allocator = allocator };
    }

    pub fn deinit(self: *RunControl) void {
        for (self.queued_steers.items) |s| self.allocator.free(s);
        self.queued_steers.deinit(self.allocator);
        if (comptime is_posix_pipes) {
            if (self.wakeup_r >= 0) {
                _ = std.posix.system.close(self.wakeup_r);
                self.wakeup_r = -1;
            }
            if (self.wakeup_w >= 0) {
                _ = std.posix.system.close(self.wakeup_w);
                self.wakeup_w = -1;
            }
        }
    }

    pub fn reset(self: *RunControl) void {
        self.cancelled.store(false, .seq_cst);
        self.socket_guard.reset(self.io);
        self.active_proc.reset();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.queued_steers.items) |s| self.allocator.free(s);
        self.queued_steers.clearRetainingCapacity();
        self.has_queued_steers.store(false, .release);
        self.drainWakeupPipeLocked();
    }

    pub fn isCancelled(self: *const RunControl) bool {
        return self.cancelled.load(.seq_cst);
    }

    /// Lazily creates the non-blocking `O_CLOEXEC` wakeup pipe and returns its read fd (or `null` on non-POSIX).
    pub fn ensureWakeupFd(self: *RunControl) ?std.posix.fd_t {
        if (comptime !is_posix_pipes) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.wakeup_r < 0) {
            const fds = exec.process.createPipeCloexecNonblock() catch return null;
            self.wakeup_r = fds[0];
            self.wakeup_w = fds[1];
        } else {
            self.drainWakeupPipeLocked();
        }
        return self.wakeup_r;
    }

    pub fn drainWakeupPipe(self: *RunControl) void {
        if (comptime !is_posix_pipes) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.drainWakeupPipeLocked();
    }

    fn drainWakeupPipeLocked(self: *RunControl) void {
        if (comptime !is_posix_pipes) return;
        if (self.wakeup_r < 0) return;
        var scratch: [64]u8 = undefined;
        while (true) {
            const rc = exec.process.retryEintr(std.posix.system.read, .{ self.wakeup_r, @as([*]u8, &scratch), scratch.len });
            switch (std.posix.errno(rc)) {
                .SUCCESS => if (rc == 0) break,
                else => break,
            }
        }
    }

    fn signalWakeupLocked(self: *RunControl) void {
        if (comptime !is_posix_pipes) return;
        if (self.wakeup_w < 0) return;
        const byte = [1]u8{'w'};
        _ = exec.process.retryEintr(std.posix.system.write, .{ self.wakeup_w, @as([*]const u8, &byte), @as(usize, 1) });
    }

    /// Immediately cancels active HTTP/WS sockets and kills active bash process group.
    /// Never touches `Session` cross-thread; the runner thread observes `isCancelled()` and marks `Session` cancelled.
    pub fn cancel(self: *RunControl) void {
        self.cancelled.store(true, .seq_cst);
        self.socket_guard.abort(self.io);
        self.active_proc.cancel();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (comptime build_options.enable_net) {
            if (self.active_ws) |client| {
                client.close();
            }
        }
        for (self.active_parallel_procs) |*ap| {
            ap.cancel();
        }
        self.signalWakeupLocked();
        // Keep the engine registered until cancel/wake returns. The engine mutex is a leaf lock.
        if (self.active_engine) |eng| {
            if (self.active_engine_request_id != 0) {
                eng.cancelRequest(self.active_engine_request_id);
            } else {
                eng.wakeWaiters(self.io);
            }
        }
    }

    /// Queues a steering message and wakes the runner thread's `WsClient.recvTextWakeable` loop
    /// via the self-pipe. Strictly avoids cross-thread `Session` / `WsClient` / TLS access and
    /// never holds `self.mutex` across network I/O.
    pub fn steer(self: *RunControl, text: []const u8) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        try self.queued_steers.append(self.allocator, try self.allocator.dupe(u8, text));
        self.has_queued_steers.store(true, .release);
        self.signalWakeupLocked();
    }

    /// Drains any queued steers into `sess` on the runner thread (sending WS frames if `ws_client` is active).
    /// Lock-free fast exit when `has_queued_steers` is false (0 mutex locks per streaming frame/chunk).
    pub fn drainSteers(self: *RunControl, sess: *harness.Session, ws_client: NetWsClientPtr) !void {
        if (!self.has_queued_steers.load(.acquire)) return;
        var batch: std.ArrayList([]u8) = .empty;
        defer {
            for (batch.items) |s| self.allocator.free(s);
            batch.deinit(self.allocator);
        }
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.has_queued_steers.store(false, .release);
            if (self.queued_steers.items.len == 0) return;
            batch = self.queued_steers;
            self.queued_steers = .empty;
        }
        for (batch.items) |st| {
            if (try sess.queueSteer(st, null)) |frame| {
                defer sess.gpa.free(frame);
                if (comptime build_options.enable_net) {
                    if (ws_client) |client| {
                        client.sendText(frame) catch {
                            sess.cancelLastPendingSteer();
                        };
                    }
                }
            }
        }
    }

    pub fn hookCancelCheck(ctx_ptr: ?*anyopaque) bool {
        const self: *const RunControl = @ptrCast(@alignCast(ctx_ptr orelse return false));
        return self.isCancelled();
    }

    pub fn toHookRunContext(self: ?*RunControl, base_environ: ?*const std.process.Environ.Map) exec.HookRunContext {
        if (self) |ctrl| {
            return .{
                .active_proc = &ctrl.active_proc,
                .socket_guard = if (comptime build_options.enable_net) &ctrl.socket_guard else null,
                .base_environ = base_environ,
                .cancel_ctx = @ptrCast(ctrl),
                .is_cancelled_fn = RunControl.hookCancelCheck,
            };
        }
        return .{
            .base_environ = base_environ,
        };
    }
};

fn hashEnvPolicy(policy_opt: ?core.prompt.EnvPolicy) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    const ep = policy_opt orelse {
        hasher.update(&[_]u8{0});
        return hasher.finalResult();
    };
    hasher.update(&[_]u8{ 1, @backingInt(ep.inherit), @intFromBool(ep.ignore_default_excludes) });
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, ep.exclude.len, .little);
    hasher.update(&len_buf);
    for (ep.exclude) |s| {
        std.mem.writeInt(u64, &len_buf, s.len, .little);
        hasher.update(&len_buf);
        hasher.update(s);
    }
    std.mem.writeInt(u64, &len_buf, ep.include_only.len, .little);
    hasher.update(&len_buf);
    for (ep.include_only) |s| {
        std.mem.writeInt(u64, &len_buf, s.len, .little);
        hasher.update(&len_buf);
        hasher.update(s);
    }
    std.mem.writeInt(u64, &len_buf, ep.set.len, .little);
    hasher.update(&len_buf);
    for (ep.set) |kv| {
        std.mem.writeInt(u64, &len_buf, kv.key.len, .little);
        hasher.update(&len_buf);
        hasher.update(kv.key);
        std.mem.writeInt(u64, &len_buf, kv.val.len, .little);
        hasher.update(&len_buf);
        hasher.update(kv.val);
    }
    return hasher.finalResult();
}

fn cloneEnvPolicy(aa: Allocator, ep: core.prompt.EnvPolicy) Allocator.Error!core.prompt.EnvPolicy {
    var out: core.prompt.EnvPolicy = .{
        .inherit = ep.inherit,
        .ignore_default_excludes = ep.ignore_default_excludes,
    };
    if (ep.exclude.len > 0) {
        const ex = try aa.alloc([]const u8, ep.exclude.len);
        for (ep.exclude, 0..) |s, i| ex[i] = try aa.dupe(u8, s);
        out.exclude = ex;
    }
    if (ep.include_only.len > 0) {
        const inc = try aa.alloc([]const u8, ep.include_only.len);
        for (ep.include_only, 0..) |s, i| inc[i] = try aa.dupe(u8, s);
        out.include_only = inc;
    }
    if (ep.set.len > 0) {
        const sets = try aa.alloc(core.prompt.EnvPair, ep.set.len);
        for (ep.set, 0..) |kv, i| {
            sets[i] = .{
                .key = try aa.dupe(u8, kv.key),
                .val = try aa.dupe(u8, kv.val),
            };
        }
        out.set = sets;
    }
    return out;
}

/// Cached live `harness.Session` + config arena + stat signatures retained by `WarmSession`
/// across turns of a single durable/fast session so `WireCache`, `raw_items`, `tools_stats_cache`,
/// and `calltrace` remain hot in RAM while stat-gating detects any external disk edits.
pub const CachedSessionState = struct {
    cfg_arena: std.heap.ArenaAllocator,
    loaded: config.LoadedSessionConfig,
    sess: harness.Session,
    stat_cache: TranscriptStatCache = .{},
    persist_state: PersistState = .{},
    config_sig: ?store.FileStatSig = null,
    config_sha: [32]u8 = @splat(0),
    has_prompt_file: bool = false,
    prompt_sig: ?store.FileStatSig = null,
    prompt_sha: [32]u8 = @splat(0),
    transcript_sig: ?store.FileStatSig = null,
    meta_sig: ?store.FileStatSig = null,
    meta_sha: [32]u8 = @splat(0),
    rehydrate_journal_offset: u64 = 0,
    persist_mode: store.PersistMode = .durable,
    reuse_count: u64 = 0,

    pub fn detachRunLocalPointers(self: *CachedSessionState) void {
        self.sess.setStreamDeltaCallback(null);
        self.sess.cfg.image_loader_ctx = null;
        self.sess.cfg.image_loader_fn = null;
        self.sess.cfg.token = null;
        self.sess.cfg.auth_kind = "none";
        self.sess.cfg.is_chatgpt_plan = false;
        self.sess.cfg.is_grok_plan = false;
        self.sess.cfg.is_codex_plan = false;
        self.sess.cfg.is_claude_plan = false;
        self.sess.cfg.chatgpt_account_id = null;
        self.sess.cfg.claude_account_uuid = null;
        self.sess.cfg.claude_device_id = null;
        self.sess.cfg.is_engine_plugin = false;
        self.sess.cfg.api_base = self.loaded.scfg.api_base;
        self.sess.cfg.grok_client_version = self.loaded.base_scfg.grok_client_version;
    }

    pub fn deinit(self: *CachedSessionState) void {
        self.detachRunLocalPointers();
        self.sess.deinit();
        self.cfg_arena.deinit();
    }
};

/// Reusable warm runtime state persisted across user turns of a single durable/fast session
/// (attached to `ManagedSession` in `hz serve` via `RunOptions.warm`).
///
/// Reuses a stat-gated `harness.Session` (`WireCache`, `raw_items`, `calltrace`), HTTP/1.1
/// keep-alive connections (`SessionTransport`), Responses WebSocket (`PersistentWs`), warm Bash
/// co-process (`PersistentShell`), and append-only log handles (`SessionLogHandles`) while
/// `runSession` still acquires/releases `SessionLock` and validates `config.json` / `prompt.md` /
/// `transcript.json` / `meta.json` per turn so external `hz --resume` or edits work cleanly.
pub const WarmSession = struct {
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map = null,
    session_dir: []u8,
    transport: exec.HookTransport,
    persistent_ws: PersistentWs,
    persistent_shell: ?exec.PersistentShell = null,
    /// Owned copies backing `persistent_shell` (`workdir`, `env_policy`) and last endpoint
    /// so pointers remain valid across turns after `runSession`'s `cfg_arena` is freed.
    shell_workdir: []u8 = &.{},
    shell_env_sig: [32]u8 = @splat(0),
    shell_handz_depth: u32 = 0,
    shell_env_arena: ?std.heap.ArenaAllocator = null,
    last_provider: ?pmod.ProviderKind = null,
    last_api_base: []u8 = &.{},
    log_handles: SessionLogHandles = .{},
    cached_session: ?*CachedSessionState = null,
    bound_engine: ?*engine_plugin.SharedEngine = null,
    engine_session_id: []u8 = &.{},
    last_used_ns: i96,

    pub fn init(
        allocator: Allocator,
        io: Io,
        environ_map: ?*const std.process.Environ.Map,
        session_dir: []const u8,
    ) !WarmSession {
        const dir_dup = try allocator.dupe(u8, session_dir);
        return .{
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
            .session_dir = dir_dup,
            .transport = if (comptime build_options.enable_net)
                http.SessionTransport.init(allocator, io, environ_map)
            else
                .{},
            .persistent_ws = PersistentWs.init(),
            .last_used_ns = Io.Clock.awake.now(io).nanoseconds,
        };
    }

    pub fn evictSession(self: *WarmSession) void {
        if (self.cached_session) |cs| {
            cs.deinit();
            self.allocator.destroy(cs);
            self.cached_session = null;
        }
    }

    pub fn bindSharedEngine(self: *WarmSession, eng: *engine_plugin.SharedEngine, session_id: []const u8) Allocator.Error!void {
        if (self.bound_engine == eng and std.mem.eql(u8, self.engine_session_id, session_id)) return;
        const id = try self.allocator.dupe(u8, session_id);
        self.releaseSharedEngineBinding(true);
        self.bound_engine = eng;
        self.engine_session_id = id;
    }

    fn releaseSharedEngineBinding(self: *WarmSession, end_engine_session: bool) void {
        if (self.bound_engine) |eng| {
            if (end_engine_session) eng.sessionEnd(self.engine_session_id);
            self.bound_engine = null;
            self.allocator.free(self.engine_session_id);
            self.engine_session_id = &.{};
        }
    }

    pub fn deinit(self: *WarmSession) void {
        self.deinitWithSessionEnd(true);
    }

    pub fn deinitWithSessionEnd(self: *WarmSession, end_engine_session: bool) void {
        self.releaseSharedEngineBinding(end_engine_session);
        self.evictSession();
        self.resetShell();
        self.persistent_ws.deinit(self.allocator);
        if (comptime build_options.enable_net) {
            self.transport.deinit();
        }
        self.log_handles.close(self.io);
        if (self.last_api_base.len > 0) {
            self.allocator.free(self.last_api_base);
            self.last_api_base = &.{};
        }
        if (self.session_dir.len > 0) {
            self.allocator.free(self.session_dir);
            self.session_dir = &.{};
        }
    }

    pub fn touch(self: *WarmSession, io: Io) void {
        self.last_used_ns = Io.Clock.awake.now(io).nanoseconds;
    }

    pub fn isIdleExpired(self: *const WarmSession, io: Io, ttl_ms: u64) bool {
        const clamped_ms = @min(ttl_ms, @as(u64, std.math.maxInt(i64) / std.time.ns_per_ms));
        const ttl_ns: i96 = @as(i96, @intCast(clamped_ms)) * std.time.ns_per_ms;
        const elapsed = Io.Clock.awake.now(io).nanoseconds - self.last_used_ns;
        return elapsed >= ttl_ns;
    }

    pub fn resetForConfigChange(self: *WarmSession) void {
        self.evictSession();
        self.persistent_ws.close(self.allocator);
        resetNetConnections(&self.transport);
        self.resetShell();
        self.log_handles.close(self.io);
        self.last_provider = null;
        if (self.last_api_base.len > 0) {
            self.allocator.free(self.last_api_base);
            self.last_api_base = &.{};
        }
    }

    fn matchesSessionDir(self: *const WarmSession, session_dir: []const u8) bool {
        const clean_w = std.mem.trimEnd(u8, self.session_dir, "/");
        const clean_s = std.mem.trimEnd(u8, session_dir, "/");
        return std.mem.eql(u8, clean_w, clean_s);
    }

    fn resetShell(self: *WarmSession) void {
        if (self.persistent_shell) |*ps| {
            ps.deinit();
            self.persistent_shell = null;
        }
        if (self.shell_workdir.len > 0) {
            self.allocator.free(self.shell_workdir);
            self.shell_workdir = &.{};
        }
        if (self.shell_env_arena) |*ea| {
            ea.deinit();
            self.shell_env_arena = null;
        }
        self.shell_env_sig = @splat(0);
        self.shell_handz_depth = 0;
    }

    fn syncEndpoint(self: *WarmSession, provider: pmod.ProviderKind, api_base: []const u8) !void {
        const changed = self.last_provider != null and
            (self.last_provider.? != provider or !std.mem.eql(u8, self.last_api_base, api_base));
        if (changed) {
            self.persistent_ws.close(self.allocator);
            resetNetConnections(&self.transport);
        }
        if (self.last_provider == null or !std.mem.eql(u8, self.last_api_base, api_base)) {
            const dup = try self.allocator.dupe(u8, api_base);
            if (self.last_api_base.len > 0) self.allocator.free(self.last_api_base);
            self.last_api_base = dup;
        }
        self.last_provider = provider;
    }

    fn syncPersistentShell(
        self: *WarmSession,
        shell_mode: core.prompt.ShellMode,
        workdir: []const u8,
        env_policy: ?core.prompt.EnvPolicy,
        handz_depth: u32,
    ) !void {
        if (shell_mode != .persistent) {
            if (self.persistent_shell != null) self.resetShell();
            return;
        }
        const env_sig = hashEnvPolicy(env_policy);
        if (self.persistent_shell != null and
            std.mem.eql(u8, self.shell_workdir, workdir) and
            std.mem.eql(u8, &self.shell_env_sig, &env_sig) and
            self.shell_handz_depth == handz_depth)
        {
            return;
        }

        self.resetShell();
        const wd_dup: []u8 = if (workdir.len > 0) try self.allocator.dupe(u8, workdir) else &.{};
        errdefer if (wd_dup.len > 0) self.allocator.free(wd_dup);

        var cloned_arena: ?std.heap.ArenaAllocator = null;
        var cloned_policy: ?core.prompt.EnvPolicy = null;
        errdefer if (cloned_arena) |*ea| ea.deinit();
        if (env_policy) |ep| {
            var ea = std.heap.ArenaAllocator.init(self.allocator);
            errdefer ea.deinit();
            cloned_policy = try cloneEnvPolicy(ea.allocator(), ep);
            cloned_arena = ea;
        }

        self.shell_workdir = wd_dup;
        self.shell_env_arena = cloned_arena;
        self.shell_env_sig = env_sig;
        self.shell_handz_depth = handz_depth;

        var ps = exec.PersistentShell.init(
            self.allocator,
            self.io,
            self.shell_workdir,
            self.session_dir,
            cloned_policy,
            self.environ_map,
        );
        ps.handz_depth = handz_depth;
        self.persistent_shell = ps;
    }
};

pub const RunOptions = struct {
    session_dir: []const u8,
    home_dir: []const u8,
    environ_map: ?*const std.process.Environ.Map = null,
    /// When `null`, runs headless from `task.md` (or resumes existing transcript).
    /// When non-null, submits this message as the next turn.
    message: ?[]const u8 = null,
    images_json: ?[]const u8 = null,
    interactive: bool = false,
    steerable: bool = false,
    sink: ?EventSink = null,
    usage_sink: ?UsageSink = null,
    control: ?*RunControl = null,
    model_override: ?[]const u8 = null,
    effort_override: ?[]const u8 = null,
    persist_mode_override: ?store.PersistMode = null,
    ws_mode_override: ?harness.WsMode = null,
    shell_mode_override: ?core.prompt.ShellMode = null,
    parallel_tools_override: ?u8 = null,
    speed_override: ?[]const u8 = null,
    service_tier_override: ?[]const u8 = null,
    max_turns_override: ?u64 = null,
    max_cost_override: ?f64 = null,
    bash_timeout_override: ?u32 = null,
    context_window_override: ?u64 = null,
    compaction_mode_override: ?core.compaction.CompactionMode = null,
    compaction_threshold_override: ?u64 = null,
    raw_output_override: ?bool = null,
    provider_override: ?pmod.ProviderKind = null,
    api_base_override: ?[]const u8 = null,
    api_key_env_override: ?[]const u8 = null,
    auth_mode_override: ?harness.AuthMode = null,
    stream_override: ?bool = null,
    max_output_tokens_override: ?u64 = null,
    extra_headers_override: ?[]const pmod.Header = null,
    engine_plugin_path: ?[]const u8 = null,
    engine_config_json: ?[]const u8 = null,
    shared_engine: ?*engine_plugin.SharedEngine = null,
    /// Optional warm runtime state reused across user turns of the same session (`hz serve`).
    warm: ?*WarmSession = null,

    pub fn toConfigLoadOptions(self: RunOptions) config.ConfigLoadOptions {
        var out: config.ConfigLoadOptions = undefined;
        inline for (@typeInfo(config.ConfigLoadOptions).@"struct".field_names) |fname| {
            @field(out, fname) = @field(self, fname);
        }
        return out;
    }

    pub fn toTransportContext(self: RunOptions, log_handles: *SessionLogHandles) transports.TransportContext {
        return .{
            .session_dir = self.session_dir,
            .environ_map = self.environ_map,
            .sink = self.sink,
            .control = self.control,
            .log_handles = log_handles,
        };
    }
};

fn putOptString(aa: Allocator, po: *json_util.ObjectMap, key: []const u8, val: ?[]const u8) !void {
    if (val) |s| {
        try json_util.putString(aa, po, key, s);
    } else {
        try json_util.putValue(aa, po, key, .null);
    }
}

fn putOptInt(aa: Allocator, po: *json_util.ObjectMap, key: []const u8, val: ?i64) !void {
    if (val) |v| {
        try json_util.putInt(aa, po, key, v);
    } else {
        try json_util.putValue(aa, po, key, .null);
    }
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn fileMatchesSigOrSha(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    expected_sig: store.FileStatSig,
    expected_sha: [32]u8,
    max_bytes: usize,
) bool {
    const cur = store.statFileSig(io, path) orelse return false;
    if (!cur.eql(expected_sig)) return false;
    if (config.statSigIsRacyClean(io, cur)) return true;
    const raw = store.readFileAllocAuto(allocator, io, path, max_bytes) catch return false;
    defer allocator.free(raw);
    return std.mem.eql(u8, &json_util.sha256Bytes(raw), &expected_sha);
}

const ToolOutputPath = struct {
    path: ?[]u8 = null,

    fn cleanup(self: ToolOutputPath, allocator: Allocator) void {
        if (self.path) |p| allocator.free(p);
    }
};

fn allocToolOutputPath(
    allocator: Allocator,
    out_dir_opt: ?[]const u8,
    persist_mode: store.PersistMode,
    turn: u64,
    tool_index: u32,
) !ToolOutputPath {
    if (persist_mode == .ephemeral or out_dir_opt == null) {
        // Ephemeral mode captures directly in memory with ZERO `/tmp/hz-ephem-*` syscalls.
        return .{ .path = null };
    }
    return .{
        .path = try std.fmt.allocPrint(allocator, "{s}/t{d:0>3}_c{d}.txt", .{ out_dir_opt.?, turn, tool_index }),
    };
}

const ParallelSlot = struct {
    call_id: []const u8 = "",
    orig_command: []const u8 = "",
    exec_command: []const u8 = "",
    owned_rewritten_cmd: ?[]u8 = null,
    blocked_msg: ?[]u8 = null,
    timeout_s: u32 = 120,
    tool_index: u32 = 0,
    out_info: ToolOutputPath = .{},
    bash_res: ?exec.BashResult = null,
    bash_err: ?anyerror = null,

    fn deinit(self: *ParallelSlot, allocator: Allocator) void {
        if (self.owned_rewritten_cmd) |c| allocator.free(c);
        if (self.blocked_msg) |m| allocator.free(m);
        self.out_info.cleanup(allocator);
        if (self.bash_res) |*br| br.deinit(allocator);
        self.* = .{};
    }
};

const ParallelWorkerCtx = struct {
    allocator: Allocator,
    io: Io,
    slot: *ParallelSlot,
    workdir: []const u8,
    session_dir: []const u8,
    shell_mode: core.prompt.ShellMode,
    env_policy: ?core.prompt.EnvPolicy,
    base_environ: ?*const std.process.Environ.Map,
    aproc: *exec.ActiveProcess,
    handz_depth: u32,

    fn run(ctx: *ParallelWorkerCtx) void {
        if (exec.runBash(ctx.allocator, ctx.io, .{
            .command = ctx.slot.exec_command,
            .workdir = ctx.workdir,
            .output_file_path = ctx.slot.out_info.path,
            .session_dir = ctx.session_dir,
            .timeout_s = ctx.slot.timeout_s,
            .shell_mode = ctx.shell_mode,
            .env_policy = ctx.env_policy,
            .base_environ = ctx.base_environ,
            .active_proc = ctx.aproc,
            .handz_depth = ctx.handz_depth,
        })) |bres| {
            ctx.slot.bash_res = bres;
        } else |err| {
            ctx.slot.bash_err = err;
        }
    }
};

const PreHooksResult = union(enum) {
    cancelled,
    ready: ?usize,
};

fn clampIdleTimeoutMs(ms: u64) u32 {
    if (ms == 0) return 0;
    return @intCast(@min(ms, @as(u64, std.math.maxInt(u32))));
}

const StreamDeltaBridge = struct {
    sess: *harness.Session,
    sink: ?EventSink,

    fn onDelta(ctx_ptr: *anyopaque, kind: harness.Session.StreamDeltaKind, text: []const u8) void {
        const self: *StreamDeltaBridge = @ptrCast(@alignCast(ctx_ptr));
        const sink = self.sink orelse return;
        // Preserve strict chronological ordering if non-delta events (e.g. `stream_reasoning_added`)
        // were queued earlier in the same SSE chunk or WS frame.
        if (self.sess.pending_events.items.len > 0) {
            for (self.sess.pending_events.items) |*pev| sink.emit(pev);
            self.sess.clearEvents();
        }
        const ev = harness.HarnessEvent{
            .kind = switch (kind) {
                .text => .stream_text_delta,
                .thinking => .stream_reasoning_delta,
            },
            .turn = self.sess.meta.turn,
            .text = @constCast(text),
        };
        sink.emit(&ev);
    }
};

const MAX_CONSECUTIVE_INTERNAL_ACTIONS: u16 = 256;

/// Stack-pinned runtime state for a single `runSession` invocation.
/// Must be initialized in-place via `initAndRestore` (never moved by value afterward)
/// so `img_ctx` and `stream_bridge` addresses remain stable for the session's lifetime.
const SessionRuntime = struct {
    allocator: Allocator,
    io: Io,
    opts: RunOptions,
    warm_opt: ?*WarmSession,
    auth_store: auth.AuthStore,
    child_handz_depth: u32,

    lock: ?store.SessionLock = null,
    dirs: ?SessionDirs = null,
    owned_engine: ?engine_plugin.SharedEngine = null,

    // Owned credentials buffer lives strictly longer than any borrowed `sess.cfg.token`
    // (`deinit` detaches/destroys `active_state` first).
    creds: auth.ResolvedCreds = .{ .token = null, .auth_kind = "none", .is_chatgpt_plan = false },
    img_ctx: store.ImageLoaderCtx = undefined,
    active_state: ?*CachedSessionState = null,
    stream_bridge: StreamDeltaBridge = undefined,

    local_log_handles: SessionLogHandles = .{},
    local_transport: ?exec.HookTransport = null,
    local_pws: PersistentWs = PersistentWs.init(),
    local_persistent_shell: ?exec.PersistentShell = null,
    local_guard: NetSocketGuard = .{},
    local_proc: exec.ActiveProcess = .{},
    hook_cfg: exec.HookConfig = .{},
    control_wired: bool = false,
    pending_drain_files: std.ArrayList([]u8) = .empty,

    resumed: bool = false,
    reused_warm_session: bool = false,

    final_status: harness.SessionStatus = .done,
    final_summary: []u8 = &.{},
    last_tool_exit: ?i32 = null,
    last_pre_turn_fired: u64 = 0,
    hook_continuations: u32 = 0,
    // True strictly when transitioning directly from our own `persistSessionFiles` atomic write
    // into `.before_call_check_edit` with no intervening tool, HTTP call, sleep, or hook execution.
    just_persisted_clean: bool = false,

    fn init(allocator: Allocator, io: Io, opts: RunOptions) SessionRuntime {
        const warm_opt: ?*WarmSession = if (opts.warm) |w|
            (if (w.matchesSessionDir(opts.session_dir)) w else null)
        else
            null;
        return .{
            .allocator = allocator,
            .io = io,
            .opts = opts,
            .warm_opt = warm_opt,
            .auth_store = auth.AuthStore.init(allocator, io, opts.home_dir, opts.environ_map),
            .child_handz_depth = config.resolveCurrentDepth(opts.environ_map) +| 1,
        };
    }

    fn stateAllocator(self: *const SessionRuntime) Allocator {
        return if (self.warm_opt) |w| w.allocator else self.allocator;
    }

    /// Strict reverse-LIFO teardown matching all resource dependencies.
    fn deinit(self: *SessionRuntime) void {
        if (self.final_summary.len > 0) {
            self.allocator.free(self.final_summary);
            self.final_summary = &.{};
        }
        // Free tracked `.drain.*.jsonl` path memory WITHOUT unlinking unpersisted files on disk
        // so an error or crash before transcript persistence preserves attachments for next resume.
        for (self.pending_drain_files.items) |p| self.allocator.free(p);
        self.pending_drain_files.deinit(self.allocator);
        if (self.control_wired) {
            if (self.opts.control) |ctrl| {
                ctrl.mutex.lockUncancelable(self.io);
                ctrl.ws_in_recv = false;
                ctrl.active_ws = null;
                ctrl.active_parallel_procs = &.{};
                ctrl.mutex.unlock(self.io);
            }
            self.control_wired = false;
        }
        self.hook_cfg.deinit(self.allocator);
        if (self.local_persistent_shell) |*ps| {
            ps.deinit();
            self.local_persistent_shell = null;
        }
        if (self.warm_opt == null) {
            self.local_pws.deinit(self.allocator);
        }
        if (self.local_transport) |*lt| {
            if (comptime build_options.enable_net) lt.deinit();
            self.local_transport = null;
        }
        self.local_log_handles.close(self.io);
        if (self.active_state) |cs| {
            if (self.activeEngine()) |eng| {
                const should_end = (self.owned_engine != null) or
                    (self.warm_opt == null and !self.opts.interactive) or
                    (cs.persist_mode == .ephemeral);
                if (should_end) {
                    eng.sessionEnd(cs.sess.cfg.session_id);
                }
            }
            cs.deinit();
            self.stateAllocator().destroy(cs);
            self.active_state = null;
        }
        self.creds.deinit(self.allocator);
        if (self.owned_engine) |*e| {
            e.deinit();
            self.owned_engine = null;
        }
        if (self.dirs) |*d| {
            d.deinit(self.allocator);
            self.dirs = null;
        }
        if (self.lock) |*l| {
            l.release();
            self.lock = null;
        }
        if (self.warm_opt) |w| w.touch(self.io);
    }

    fn sess(self: *SessionRuntime) *harness.Session {
        return &self.active_state.?.sess;
    }

    fn activeCfg(self: *SessionRuntime) *harness.SessionConfig {
        return &self.active_state.?.sess.cfg;
    }

    fn loadedCfg(self: *SessionRuntime) *config.LoadedSessionConfig {
        return &self.active_state.?.loaded;
    }

    fn persistMode(self: *const SessionRuntime) store.PersistMode {
        return self.active_state.?.persist_mode;
    }

    fn outDir(self: *const SessionRuntime) ?[]const u8 {
        return if (self.dirs) |d| d.out_dir else null;
    }

    fn traceDir(self: *const SessionRuntime) []const u8 {
        return if (self.dirs) |d| d.trace_dir else "";
    }

    fn activeEngine(self: *SessionRuntime) ?*engine_plugin.SharedEngine {
        return self.opts.shared_engine orelse (if (self.owned_engine) |*e| e else null);
    }

    fn logHandles(self: *SessionRuntime) *SessionLogHandles {
        return if (self.warm_opt) |w| &w.log_handles else &self.local_log_handles;
    }

    fn transportCtx(self: *SessionRuntime) transports.TransportContext {
        return .{
            .session_dir = self.opts.session_dir,
            .trace_dir = self.traceDir(),
            .environ_map = self.opts.environ_map,
            .sink = self.opts.sink,
            .control = self.opts.control,
            .persist_mode = self.persistMode(),
            .log_handles = self.logHandles(),
        };
    }

    fn sessionTransport(self: *SessionRuntime) *exec.HookTransport {
        return if (self.warm_opt) |w| &w.transport else &self.local_transport.?;
    }

    fn persistentWs(self: *SessionRuntime) *PersistentWs {
        return if (self.warm_opt) |w| &w.persistent_ws else &self.local_pws;
    }

    fn pwsAllocator(self: *const SessionRuntime) Allocator {
        return if (self.warm_opt) |w| w.allocator else self.allocator;
    }

    fn persistentShell(self: *SessionRuntime) *?exec.PersistentShell {
        return if (self.warm_opt) |w| &w.persistent_shell else &self.local_persistent_shell;
    }

    fn socketGuard(self: *SessionRuntime) *NetSocketGuard {
        return if (self.opts.control) |c| &c.socket_guard else &self.local_guard;
    }

    fn activeProc(self: *SessionRuntime) *exec.ActiveProcess {
        return if (self.opts.control) |c| &c.active_proc else &self.local_proc;
    }

    fn hookCtx(self: *const SessionRuntime) exec.HookRunContext {
        return RunControl.toHookRunContext(self.opts.control, self.opts.environ_map);
    }

    fn sidName(self: *const SessionRuntime) []const u8 {
        return std.fs.path.basename(std.mem.trimEnd(u8, self.opts.session_dir, "/"));
    }

    fn isCancelled(self: *const SessionRuntime) bool {
        return self.opts.control != null and self.opts.control.?.isCancelled();
    }

    fn cancelSession(self: *SessionRuntime) void {
        self.persistentWs().close(self.pwsAllocator());
        resetNetConnections(self.sessionTransport());
        self.sess().cancel();
    }

    fn flushLogs(self: *SessionRuntime) !void {
        try config.flushEventsAndLogs(self.allocator, self.io, self.sess(), self.transportCtx().toFlushOptions());
        if (self.opts.usage_sink) |us| {
            us.func(us.ctx, &self.sess().meta);
        }
    }

    fn hasQueuedInboxImages(s: *const harness.Session) bool {
        for (s.inbox.items) |item| {
            if (item.images_json.len > 2) return true;
        }
        return false;
    }

    fn persistFiles(self: *SessionRuntime, save_transcript: bool, save_last_good: bool, save_meta: bool, is_final: bool) !void {
        const cs = self.active_state.?;
        try config.persistSessionFiles(self.allocator, self.io, &cs.sess, .{
            .session_dir = self.opts.session_dir,
            .persist_state = &cs.persist_state,
            .save_transcript = save_transcript,
            .save_last_good = save_last_good,
            .save_meta = save_meta,
            .persist_mode = cs.persist_mode,
            .is_final = is_final,
            .stat_cache = &cs.stat_cache,
            .log_handles = self.logHandles(),
        });
        if (save_transcript and self.pending_drain_files.items.len > 0 and !hasQueuedInboxImages(&cs.sess)) {
            store.deleteDrainFiles(self.allocator, self.io, self.pending_drain_files.items);
            self.pending_drain_files.clearRetainingCapacity();
        }
    }

    fn bindRunLocalPointers(self: *SessionRuntime) void {
        const s = self.sess();
        self.img_ctx = .{ .io = self.io, .workdir = s.cfg.workdir, .session_dir = self.opts.session_dir };
        s.cfg.image_loader_ctx = @ptrCast(&self.img_ctx);
        s.cfg.image_loader_fn = store.loadImageBlob;
        self.stream_bridge = .{ .sess = s, .sink = self.opts.sink };
        s.setStreamDeltaCallback(.{
            .ctx = @ptrCast(&self.stream_bridge),
            .on_delta = StreamDeltaBridge.onDelta,
        });
    }

    fn putSessionHookPaths(self: *SessionRuntime, aa: Allocator, po: *json_util.ObjectMap) !void {
        try json_util.putString(aa, po, "session_dir", self.opts.session_dir);
        if (!self.activeCfg().ephemeral) {
            const clean_sdir = std.mem.trimEnd(u8, self.opts.session_dir, "/");
            try json_util.putString(aa, po, "journal_path", try std.fmt.allocPrint(aa, "{s}/log/journal.jsonl", .{clean_sdir}));
            try json_util.putString(aa, po, "outputs_dir", try std.fmt.allocPrint(aa, "{s}/log/outputs", .{clean_sdir}));
        } else {
            try json_util.putValue(aa, po, "journal_path", .null);
            try json_util.putValue(aa, po, "outputs_dir", .null);
        }
    }

    fn invokeHook(
        self: *SessionRuntime,
        specs: []const exec.HookSpec,
        event: exec.HookEvent,
        aa: Allocator,
        po: *json_util.ObjectMap,
    ) !exec.HookDecision {
        try json_util.putString(aa, po, "session", self.sidName());
        try json_util.putString(aa, po, "cwd", self.activeCfg().workdir);
        const pjson = try json_util.stringify(aa, Value{ .object = po.* });
        return exec.runHookEventStructuredWithContext(
            self.allocator,
            self.io,
            specs,
            event,
            pjson,
            self.activeCfg().workdir,
            self.sessionTransport(),
            self.hookCtx(),
        );
    }

    fn runSessionStartHook(self: *SessionRuntime) !void {
        if (self.hook_cfg.on_session_start.len == 0) return;
        var pa = std.heap.ArenaAllocator.init(self.allocator);
        defer pa.deinit();
        var po: json_util.ObjectMap = .empty;
        try self.putSessionHookPaths(pa.allocator(), &po);
        var dec = self.invokeHook(self.hook_cfg.on_session_start, .on_session_start, pa.allocator(), &po) catch |err| {
            config.warnRunner(self.io, "on_session_start hook failed", err);
            return;
        };
        defer dec.deinit(self.allocator);
        if (dec.note) |note| try self.sess().injectHarnessNote(note);
    }

    fn runPreBashHook(self: *SessionRuntime, command: []const u8) !exec.HookDecision {
        if (self.hook_cfg.pre_bash.len == 0) return .{};
        var pa = std.heap.ArenaAllocator.init(self.allocator);
        defer pa.deinit();
        var po: json_util.ObjectMap = .empty;
        try json_util.putString(pa.allocator(), &po, "command", command);
        return self.invokeHook(self.hook_cfg.pre_bash, .pre_bash, pa.allocator(), &po);
    }

    fn runPostBashHook(
        self: *SessionRuntime,
        command: []const u8,
        bres: *const exec.BashResult,
        output_file_opt: ?[]const u8,
    ) !exec.HookDecision {
        if (self.hook_cfg.post_bash.len == 0) return .{};
        var pa = std.heap.ArenaAllocator.init(self.allocator);
        defer pa.deinit();
        const aa = pa.allocator();
        var po: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &po, "command", command);
        try json_util.putInt(aa, &po, "exit_code", bres.exit_code);
        try json_util.putFloat(aa, &po, "duration_s", @round(bres.duration_s * 1000.0) / 1000.0);
        try json_util.putInt(aa, &po, "output_chars", @intCast(bres.output.len));
        const head_slice = bres.output[0..core.output.utf8FloorBoundary(bres.output, HOOK_OUTPUT_PREVIEW_BYTES)];
        const tail_slice = if (bres.output.len <= HOOK_OUTPUT_PREVIEW_BYTES)
            bres.output
        else
            bres.output[core.output.utf8CeilBoundary(bres.output, bres.output.len - HOOK_OUTPUT_PREVIEW_BYTES)..];
        try json_util.putString(aa, &po, "output_head", head_slice);
        try json_util.putString(aa, &po, "output_tail", tail_slice);
        try putOptString(aa, &po, "output_file", output_file_opt);
        return self.invokeHook(self.hook_cfg.post_bash, .post_bash, aa, &po);
    }

    fn hasStructuralOverrides(opts: RunOptions) bool {
        return opts.api_base_override != null or
            opts.api_key_env_override != null or
            opts.auth_mode_override != null or
            opts.extra_headers_override != null or
            opts.engine_plugin_path != null or
            opts.engine_config_json != null or
            opts.context_window_override != null or
            opts.compaction_mode_override != null or
            opts.compaction_threshold_override != null;
    }

    /// Validates and reuses `w.cached_session` under `SessionLock` when all stat-gated and
    /// override invariants hold; evicts and returns `false` on any mismatch or external edit.
    fn tryReuseWarmSession(self: *SessionRuntime, w: *WarmSession) !bool {
        const cs = w.cached_session orelse return false;

        // 1. Persist mode, provider, RAM cap, pending-edit, and structural override checks.
        if (cs.persist_mode == .ephemeral) {
            w.evictSession();
            return false;
        }
        const effective_persist_mode = self.opts.persist_mode_override orelse cs.loaded.base_persist_mode;
        if (effective_persist_mode != cs.persist_mode) {
            w.evictSession();
            return false;
        }
        if (self.opts.provider_override) |po| {
            if (po != cs.sess.cfg.provider) {
                w.evictSession();
                return false;
            }
        }
        if (hasStructuralOverrides(self.opts)) {
            w.evictSession();
            return false;
        }
        if (cs.sess.transcript.hasPendingEdit() or
            !cs.sess.transcript.has_saved_sha or
            cs.sess.transcript.saved_bytes > WARM_SESSION_MAX_BYTES)
        {
            w.evictSession();
            return false;
        }
        const cfg_sig = cs.config_sig orelse {
            w.evictSession();
            return false;
        };
        const tr_sig = cs.transcript_sig orelse {
            w.evictSession();
            return false;
        };
        const tr_digest = json_util.digestFromHex(&cs.sess.transcript.saved_sha) orelse {
            w.evictSession();
            return false;
        };

        // 2. Stat-gated (with racy-clean SHA-256 verification) checks for config.json, prompt.md,
        //    transcript.json, and .state/meta.json.
        const cfg_path = try std.fmt.allocPrint(self.allocator, "{s}/config.json", .{self.opts.session_dir});
        defer self.allocator.free(cfg_path);
        if (!fileMatchesSigOrSha(self.allocator, self.io, cfg_path, cfg_sig, cs.config_sha, 4 * 1024 * 1024)) {
            w.evictSession();
            return false;
        }

        const prompt_path = try std.fmt.allocPrint(self.allocator, "{s}/prompt.md", .{self.opts.session_dir});
        defer self.allocator.free(prompt_path);
        if (cs.has_prompt_file) {
            const psig = cs.prompt_sig orelse {
                w.evictSession();
                return false;
            };
            if (!fileMatchesSigOrSha(self.allocator, self.io, prompt_path, psig, cs.prompt_sha, 1024 * 1024)) {
                w.evictSession();
                return false;
            }
        } else if (store.statFileSig(self.io, prompt_path) != null) {
            w.evictSession();
            return false;
        }

        if (!fileMatchesSigOrSha(self.allocator, self.io, cs.sess.cfg.transcript_path, tr_sig, tr_digest, WARM_SESSION_MAX_BYTES)) {
            w.evictSession();
            return false;
        }

        const meta_path = try std.fmt.allocPrint(self.allocator, "{s}/.state/meta.json", .{self.opts.session_dir});
        defer self.allocator.free(meta_path);
        if (cs.meta_sig) |msig| {
            if (!fileMatchesSigOrSha(self.allocator, self.io, meta_path, msig, cs.meta_sha, 1024 * 1024)) {
                w.evictSession();
                return false;
            }
        } else if (store.statFileSig(self.io, meta_path) != null) {
            w.evictSession();
            return false;
        }

        // 3. Incremental journal tail check (evict if externally truncated).
        const journal_ok = try config.rehydrateToolOutputPathsFromOffset(
            self.allocator,
            self.io,
            self.opts.session_dir,
            &cs.sess,
            &cs.rehydrate_journal_offset,
        );
        if (!journal_ok) {
            w.evictSession();
            return false;
        }

        // 4. Take exclusive ownership from `WarmSession` for this turn and rebind all run-local state.
        w.cached_session = null;
        self.active_state = cs;
        self.reused_warm_session = true;
        self.resumed = true;
        cs.reuse_count += 1;

        self.dirs = try config.ensureSessionDirs(self.allocator, self.io, self.opts.session_dir);
        if (self.opts.shared_engine == null) {
            if (cs.loaded.extra.engine_plugin_path) |ep_path| {
                if (ep_path.len > 0) {
                    self.owned_engine = try engine_plugin.SharedEngine.init(ep_path, cs.loaded.extra.engine_config_json orelse "{}");
                }
            }
        }
        const active_eng = self.activeEngine();
        if (comptime !build_options.enable_net) {
            if (active_eng == null) return error.NetworkDisabled;
        }

        const base = cs.loaded.base_scfg;
        cs.sess.cfg.interactive = self.opts.interactive;
        cs.sess.cfg.steerable = self.opts.steerable;
        cs.sess.cfg.max_turns = if (self.opts.max_turns_override) |mt|
            (if (mt > 0) mt else null)
        else
            base.max_turns;
        cs.sess.cfg.max_turns_explicit = if (self.opts.max_turns_override != null) true else base.max_turns_explicit;
        cs.sess.cfg.max_cost_usd = if (self.opts.max_cost_override) |mc|
            (if (std.math.isFinite(mc) and mc > 0.0) mc else base.max_cost_usd)
        else
            base.max_cost_usd;
        cs.sess.cfg.bash_timeout_s = if (self.opts.bash_timeout_override) |bt|
            std.math.clamp(bt, 1, 86_400)
        else
            base.bash_timeout_s;
        cs.sess.cfg.shell_mode = self.opts.shell_mode_override orelse base.shell_mode;
        cs.sess.cfg.ws_mode = if (active_eng != null) .off else (self.opts.ws_mode_override orelse base.ws_mode);
        cs.sess.cfg.skip_body_json = (active_eng != null);
        cs.sess.cfg.is_engine_plugin = (active_eng != null);
        if (self.opts.shared_engine) |eng| {
            try w.bindSharedEngine(eng, cs.sess.cfg.session_id);
        }
        cs.sess.cfg.raw_output = self.opts.raw_output_override orelse base.raw_output;
        cs.sess.cfg.stream = self.opts.stream_override orelse base.stream;
        cs.sess.cfg.max_output_tokens = if (self.opts.max_output_tokens_override) |mot|
            (if (mot > 0) mot else base.max_output_tokens)
        else
            base.max_output_tokens;
        cs.loaded.extra.parallel_tools = if (self.opts.parallel_tools_override) |pt|
            config.clampParallelTools(pt)
        else
            cs.loaded.base_parallel_tools;
        cs.sess.trace.enabled = true;

        const target_model: []const u8 = self.opts.model_override orelse base.model;
        const target_effort: ?[]const u8 = self.opts.effort_override orelse base.reasoning_effort;
        const target_speed: ?[]const u8 = self.opts.speed_override orelse base.speed;
        const target_tier: ?[]const u8 = self.opts.service_tier_override orelse base.service_tier;
        const model_changed = !std.mem.eql(u8, target_model, cs.sess.cfg.model);
        const eff_arg: ?[]const u8 = if (optStrEql(target_effort, cs.sess.cfg.reasoning_effort)) null else (target_effort orelse "");
        const spd_arg: ?[]const u8 = if (optStrEql(target_speed, cs.sess.cfg.speed)) null else (target_speed orelse "");
        const tier_arg: ?[]const u8 = if (optStrEql(target_tier, cs.sess.cfg.service_tier)) null else (target_tier orelse "");
        if (model_changed or eff_arg != null or spd_arg != null or tier_arg != null) {
            try cs.sess.applyTurnOverrides(if (model_changed) target_model else null, eff_arg, spd_arg, tier_arg);
            if (model_changed) {
                if (std.mem.eql(u8, target_model, base.model) and base.context_window != null) {
                    cs.sess.cfg.context_window = base.context_window;
                }
                config.resolveCompactionSettings(self.io, &cs.sess.cfg, cs.loaded.extra.raw_compaction, null, null);
            }
        }

        self.bindRunLocalPointers();
        return true;
    }

    /// Acquires `SessionLock` BEFORE authoritative `config.json` / `prompt.md` reads (skipping the
    /// lock only for `.ephemeral`), tries stat-gated `WarmSession` reuse, or performs a cold restore.
    fn initAndRestore(self: *SessionRuntime) !void {
        const want_ephemeral: bool = if (self.opts.persist_mode_override) |pm|
            pm == .ephemeral
        else
            config.peekConfigIsEphemeral(self.allocator, self.io, self.opts.session_dir);

        if (!want_ephemeral) {
            self.lock = try store.SessionLock.acquire(self.allocator, self.io, self.opts.session_dir);
            if (self.warm_opt) |w| {
                if (try self.tryReuseWarmSession(w)) return;
            }
        } else if (self.warm_opt) |w| {
            // Ephemeral override on a WarmSession must never reuse or hold stale durable state.
            w.evictSession();
        }

        const state_alloc = self.stateAllocator();
        const cs = try state_alloc.create(CachedSessionState);
        cs.* = .{
            .cfg_arena = std.heap.ArenaAllocator.init(state_alloc),
            .loaded = undefined,
            .sess = undefined,
        };
        var cs_owned = true;
        errdefer if (cs_owned) {
            cs.cfg_arena.deinit();
            state_alloc.destroy(cs);
        };

        cs.loaded = try config.loadSessionConfig(cs.cfg_arena.allocator(), self.io, self.opts.toConfigLoadOptions());

        // Handle rare pre-lock peek mismatch: never proceed with a durable/fast session unlocked.
        if (self.lock == null and cs.loaded.extra.persist_mode != .ephemeral) {
            self.lock = try store.SessionLock.acquire(self.allocator, self.io, self.opts.session_dir);
            _ = cs.cfg_arena.reset(.free_all);
            cs.loaded = try config.loadSessionConfig(cs.cfg_arena.allocator(), self.io, self.opts.toConfigLoadOptions());
        } else if (self.lock != null and cs.loaded.extra.persist_mode == .ephemeral) {
            self.lock.?.release();
            self.lock = null;
        }

        cs.persist_mode = cs.loaded.extra.persist_mode;
        cs.config_sig = cs.loaded.config_stat;
        cs.config_sha = cs.loaded.config_sha;
        cs.has_prompt_file = cs.loaded.has_prompt_file;
        cs.prompt_sig = cs.loaded.prompt_stat;
        cs.prompt_sha = cs.loaded.prompt_sha;

        if (cs.persist_mode != .ephemeral) {
            self.dirs = try config.ensureSessionDirs(self.allocator, self.io, self.opts.session_dir);
        }

        const prior_meta_load = try config.loadPriorMetaAndSessionId(
            cs.cfg_arena.allocator(),
            self.io,
            self.opts.session_dir,
            cs.persist_mode,
            &cs.loaded.scfg,
        );
        cs.meta_sig = prior_meta_load.stat;
        cs.meta_sha = prior_meta_load.sha;

        if (self.opts.shared_engine == null) {
            if (cs.loaded.extra.engine_plugin_path) |ep_path| {
                if (ep_path.len > 0) {
                    self.owned_engine = try engine_plugin.SharedEngine.init(ep_path, cs.loaded.extra.engine_config_json orelse "{}");
                }
            }
        }
        const active_eng = self.activeEngine();
        if (comptime !build_options.enable_net) {
            if (active_eng == null) return error.NetworkDisabled;
        }
        if (active_eng != null) {
            cs.loaded.scfg.ws_mode = .off;
            cs.loaded.scfg.skip_body_json = true;
            cs.loaded.scfg.is_engine_plugin = true;
        } else {
            cs.loaded.scfg.is_engine_plugin = false;
        }

        cs.sess = try harness.Session.init(state_alloc, cs.loaded.scfg, store.nowMs(self.io));
        cs.sess.trace.enabled = (cs.persist_mode != .ephemeral);
        // Transfer ownership to `self.active_state` so `SessionRuntime.deinit` cleans up on any subsequent error.
        self.active_state = cs;
        cs_owned = false;

        if (self.warm_opt) |w| {
            if (self.opts.shared_engine) |eng| {
                if (cs.persist_mode != .ephemeral) {
                    try w.bindSharedEngine(eng, cs.sess.cfg.session_id);
                }
            }
        }

        self.bindRunLocalPointers();

        self.resumed = if (cs.persist_mode != .ephemeral)
            try config.loadPriorState(self.allocator, self.io, self.opts.session_dir, prior_meta_load.value, &cs.sess, &cs.stat_cache)
        else
            false;
        if (self.resumed and prior_meta_load.value == null and cs.sess.transcript.items.items.len != 0) {
            cs.sess.markCostHistoryUnknown();
        }
        if (self.resumed and !cs.sess.cfg.ephemeral) {
            _ = try config.rehydrateToolOutputPathsFromOffset(
                self.allocator,
                self.io,
                self.opts.session_dir,
                &cs.sess,
                &cs.rehydrate_journal_offset,
            );
        }
        cs.persist_state = PersistState.initFromTranscript(&cs.sess.transcript);
        cs.persist_state.last_seen_transcript_edits = cs.sess.meta.transcript_edits;
        if (cs.persist_mode != .ephemeral and self.traceDir().len > 0) {
            try config.loadExistingCalltrace(self.allocator, self.io, self.traceDir(), &cs.sess);
        }
    }

    /// Resolves credentials for the effective `(provider, auth_mode, api_base, api_key_env)` and
    /// persists updated same-provider endpoint config when `endpoint_switched`. Returns an early
    /// `.@"error"` `RunOutcome` on `error.NeedLogin`.
    fn resolveInitialCreds(self: *SessionRuntime) !?RunOutcome {
        const active_eng = self.activeEngine();
        const cfg = self.activeCfg();
        if (active_eng != null) {
            self.creds = .{ .token = null, .auth_kind = "engine_plugin", .is_chatgpt_plan = false };
        } else {
            self.creds = self.auth_store.resolveCredentials(
                cfg.provider,
                cfg.auth_mode,
                if (cfg.api_base.len > 0) cfg.api_base else cfg.provider.defaultApiBase(),
                cfg.api_key_env,
                false,
            ) catch |err| switch (err) {
                error.NeedLogin => {
                    const base = cfg.effectiveApiBase();
                    const is_grok = cfg.auth_mode == .grok or core.providers.responses.isXaiEndpoint(base);
                    const is_codex = cfg.auth_mode == .codex or core.providers.responses.isCodexEndpoint(base);
                    const is_claude = cfg.auth_mode == .claude or cfg.provider == .anthropic;
                    const summary = try self.allocator.dupe(
                        u8,
                        if (is_grok)
                            "Not signed in with Grok; run `hz login grok` (or use `--provider xai` for XAI_API_KEY)."
                        else if (is_codex)
                            "Not signed in with Codex; run `hz login codex` (or use `--provider openai` for OPENAI_API_KEY)."
                        else if (is_claude)
                            "Not signed in with Claude; run `hz login claude` (or use `--provider anthropic` for ANTHROPIC_API_KEY)."
                        else
                            "Not signed in with ChatGPT; run `hz login chatgpt` (or use `--provider openai` for OPENAI_API_KEY).",
                    );
                    errdefer self.allocator.free(summary);
                    const model = try self.allocator.dupe(u8, cfg.model);
                    errdefer self.allocator.free(model);
                    const sdir = try self.allocator.dupe(u8, self.opts.session_dir);
                    return .{
                        .status = .@"error",
                        .summary = summary,
                        .meta = .{},
                        .model = model,
                        .session_dir = sdir,
                    };
                },
                error.InvalidOAuthEndpoint => {
                    const base = cfg.effectiveApiBase();
                    const kind: auth.util.AsyncRefreshKind = switch (cfg.auth_mode) {
                        .grok => .grok,
                        .codex => .codex,
                        .claude => .claude,
                        .chatgpt => .chatgpt,
                        .auto, .api_key, .none => if (core.providers.responses.isXaiEndpoint(base))
                            .grok
                        else if (core.providers.responses.isCodexEndpoint(base))
                            .codex
                        else if (cfg.provider == .anthropic)
                            .claude
                        else
                            .chatgpt,
                    };
                    const label: []const u8 = switch (kind) {
                        .grok => "Grok",
                        .codex => "Codex",
                        .claude => "Claude",
                        .chatgpt => "ChatGPT",
                    };
                    const expected: []const u8 = switch (kind) {
                        .grok => "pass --provider grok or an official https://api.x.ai/v1 / https://cli-chat-proxy.grok.com/v1 endpoint",
                        .codex => "pass --provider codex or https://chatgpt.com/backend-api/codex",
                        .claude => "pass --provider claude or https://api.anthropic.com",
                        .chatgpt => "pass --provider chatgpt or https://api.openai.com/v1",
                    };
                    const summary = try std.fmt.allocPrint(
                        self.allocator,
                        "Refusing to send {s} OAuth token to untrusted api_base '{s}' (provider={s}); {s}.",
                        .{ label, base, cfg.provider.toString(), expected },
                    );
                    errdefer self.allocator.free(summary);
                    const model = try self.allocator.dupe(u8, cfg.model);
                    errdefer self.allocator.free(model);
                    const sdir = try self.allocator.dupe(u8, self.opts.session_dir);
                    return .{
                        .status = .@"error",
                        .summary = summary,
                        .meta = .{},
                        .model = model,
                        .session_dir = sdir,
                    };
                },
                else => return err,
            };
        }

        // Persist switched endpoint config BEFORE applying runtime Grok OAuth proxy routing so
        // `config.json` keeps the logical configured `api_base` (e.g., `https://api.x.ai/v1`).
        if (self.loadedCfg().extra.endpoint_switched and self.persistMode() != .ephemeral) {
            try config.persistSwitchedSessionConfig(self.allocator, self.io, self.opts.session_dir, cfg, self.persistMode());
            self.loadedCfg().extra.endpoint_switched = false;
            const cfg_path = try std.fmt.allocPrint(self.allocator, "{s}/config.json", .{self.opts.session_dir});
            defer self.allocator.free(cfg_path);
            if (store.readFileWithStatSig(self.allocator, self.io, cfg_path, 4 * 1024 * 1024)) |r| {
                defer self.allocator.free(r.bytes);
                self.active_state.?.config_sig = r.stat;
                self.active_state.?.config_sha = json_util.sha256Bytes(r.bytes);
            } else |_| {
                self.active_state.?.config_sig = null;
            }
        }

        cfg.token = self.creds.token;
        cfg.auth_kind = self.creds.auth_kind;
        cfg.is_chatgpt_plan = self.creds.is_chatgpt_plan;
        cfg.is_grok_plan = self.creds.is_grok_plan;
        cfg.is_codex_plan = self.creds.is_codex_plan;
        cfg.is_claude_plan = self.creds.is_claude_plan;
        cfg.chatgpt_account_id = self.creds.chatgpt_account_id;
        cfg.claude_account_uuid = self.creds.claude_account_uuid;
        cfg.claude_device_id = self.creds.claude_device_id;
        if (self.creds.is_grok_plan) {
            if (self.creds.effective_api_base) |routed_base| {
                if (cfg.api_base.len == 0 or core.providers.responses.isXaiApiBase(cfg.api_base)) {
                    cfg.api_base = routed_base;
                }
            }
        }
        if (self.creds.is_codex_plan) {
            if (self.creds.effective_api_base) |routed_base| {
                if (cfg.api_base.len == 0 or
                    core.providers.responses.isCodexEndpoint(cfg.api_base) or
                    auth.util.isExactOpenAiApiBase(cfg.api_base))
                {
                    cfg.api_base = routed_base;
                }
            }
        }
        if (self.opts.environ_map) |em| {
            if (em.get("HANDZ_GROK_CLIENT_VERSION")) |v| {
                const trimmed = std.mem.trim(u8, v, " \t\r\n");
                if (trimmed.len > 0) cfg.grok_client_version = trimmed;
            }
        }
        return null;
    }

    fn setupTransportsHooksAndKickoff(self: *SessionRuntime) !void {
        const cfg = self.activeCfg();
        if (self.warm_opt) |w| {
            try w.syncEndpoint(cfg.provider, cfg.effectiveApiBase());
            if (cfg.tools == null) {
                try w.syncPersistentShell(cfg.shell_mode, cfg.workdir, self.loadedCfg().env_policy, self.child_handz_depth);
            } else if (w.persistent_shell != null) {
                w.resetShell();
            }
        } else {
            self.local_transport = if (comptime build_options.enable_net)
                http.SessionTransport.init(self.allocator, self.io, self.opts.environ_map)
            else
                .{};
            if (cfg.tools == null and cfg.shell_mode == .persistent) {
                var ps = exec.PersistentShell.init(
                    self.allocator,
                    self.io,
                    cfg.workdir,
                    self.opts.session_dir,
                    self.loadedCfg().env_policy,
                    self.opts.environ_map,
                );
                ps.handz_depth = self.child_handz_depth;
                self.local_persistent_shell = ps;
            }
        }

        // Load user lifecycle hooks strictly from `~/.handz/config.json` (never from a repository!).
        // Fail closed if `config.json` exists but is malformed/unreadable so security hooks are never silently dropped.
        self.hook_cfg = exec.HookConfig.loadFromHome(self.allocator, self.io, self.opts.home_dir) catch |err| {
            config.warnRunner(self.io, "failed to load hooks from config.json", err);
            return err;
        };
        try self.runSessionStartHook();

        // Wire RunControl if provided. Callers reset RunControl before spawning a new turn
        // so an early cancel() arriving immediately after spawn is never lost here.
        self.control_wired = true;
        try self.checkCancelAndDrainSteers();

        const s = self.sess();
        if (!self.activeCfg().ephemeral) {
            try config.drainPendingAttachmentsToSession(self.allocator, self.io, self.opts.session_dir, s, &self.pending_drain_files);
        }
        if (self.opts.message) |msg| {
            if (self.resumed) {
                _ = try s.repairToolPairs(store.nowMs(self.io));
            }
            try s.submit(msg, self.opts.images_json, store.nowMs(self.io));
        } else if (self.resumed and s.transcript.items.items.len > 0) {
            try s.startHeadlessResume(store.nowMs(self.io));
        } else {
            const task_path = try std.fmt.allocPrint(self.allocator, "{s}/task.md", .{self.opts.session_dir});
            defer self.allocator.free(task_path);
            const task_text = store.readFileAllocAuto(self.allocator, self.io, task_path, 4 * 1024 * 1024) catch
                try self.allocator.dupe(u8, "No task given.");
            defer self.allocator.free(task_text);
            try s.submit(task_text, null, store.nowMs(self.io));
        }
    }

    fn checkCancelAndDrainSteers(self: *SessionRuntime) !void {
        if (self.opts.control) |c| {
            if (c.isCancelled()) {
                self.cancelSession();
            }
            try c.drainSteers(self.sess(), null);
        }
    }

    /// Fires structured `pre_turn` hook strictly once per upcoming model turn, right after
    /// `before_call` edit adoption and right BEFORE `stepBeforeCall` builds the wire payload.
    /// Returns `true` when the hook stopped/blocked the session and the event loop must break.
    fn maybeRunPreTurnHook(self: *SessionRuntime) !bool {
        const s = self.sess();
        if (self.hook_cfg.pre_turn.len == 0 or
            s.phase != .before_call_check_edit or
            s.persist_save_transcript or
            s.persist_save_meta or
            s.compaction.active or
            s.cancelled)
        {
            return false;
        }
        const upcoming_turn: u64 = s.meta.turn + 1;
        if (upcoming_turn == self.last_pre_turn_fired) return false;
        self.last_pre_turn_fired = upcoming_turn;
        self.just_persisted_clean = false;

        var pa = std.heap.ArenaAllocator.init(self.allocator);
        defer pa.deinit();
        const aa = pa.allocator();
        var po: json_util.ObjectMap = .empty;
        try json_util.putInt(aa, &po, "turn", @intCast(upcoming_turn));
        try json_util.putInt(aa, &po, "context_tokens", @intCast(s.context_est orelse s.meta.last_context_tokens));
        try putOptInt(aa, &po, "context_window", if (s.cfg.context_window) |cw| @intCast(cw) else null);
        try json_util.putString(aa, &po, "model", s.cfg.model);
        try putOptString(aa, &po, "effort", s.cfg.reasoning_effort);
        try putOptString(aa, &po, "speed", s.cfg.speed);
        try putOptString(aa, &po, "service_tier", s.cfg.service_tier);
        try putOptInt(aa, &po, "last_tool_exit", if (self.last_tool_exit) |code| @intCast(code) else null);

        var dec = self.invokeHook(self.hook_cfg.pre_turn, .pre_turn, aa, &po) catch |err| blk: {
            config.warnRunner(self.io, "pre_turn hook failed", err);
            break :blk exec.HookDecision{};
        };
        defer dec.deinit(self.allocator);

        if (dec.kind == .stop or dec.kind == .block) {
            const reason = dec.reason orelse "stopped by pre_turn hook";
            self.final_status = if (self.opts.interactive) .replied else .done;
            self.final_summary = try self.allocator.dupe(u8, reason);
            try s.stopWith(self.final_status, self.final_summary, store.nowMs(self.io));
            if (!self.opts.interactive) {
                config.writeResultMarkdown(self.allocator, self.io, self.opts.session_dir, self.final_status, self.final_summary, self.persistMode());
            }
            try self.flushLogs();
            try self.persistFiles(true, true, true, true);
            return true;
        }

        if (dec.model != null or dec.effort != null or dec.speed != null or dec.service_tier != null) {
            const hook_model_changed = if (dec.model) |m| (m.len > 0 and !std.mem.eql(u8, m, s.cfg.model)) else false;
            try s.applyTurnOverrides(dec.model, dec.effort, dec.speed, dec.service_tier);
            if (hook_model_changed) {
                config.resolveCompactionSettings(
                    self.io,
                    &s.cfg,
                    self.active_state.?.loaded.extra.raw_compaction,
                    self.opts.compaction_mode_override,
                    self.opts.compaction_threshold_override,
                );
            }
        }
        if (dec.note) |note| {
            try s.injectHarnessNote(note);
        }
        if (dec.kind == .compact or dec.compact_requested) {
            _ = try s.triggerProactiveCompaction(store.nowMs(self.io));
        }
        return false;
    }

    fn handleCheckTranscriptEdit(self: *SessionRuntime, when: @FieldType(harness.Action, "check_transcript_edit")) !void {
        const s = self.sess();
        const trust_recent = self.just_persisted_clean and
            when == .before_call and
            s.phase == .before_call_check_edit;
        self.just_persisted_clean = false;
        _ = try config.checkTranscriptEditWithTrust(
            self.allocator,
            self.io,
            s.cfg.transcript_path,
            s,
            self.persistMode(),
            &self.active_state.?.stat_cache,
            trust_recent,
        );
        try self.flushLogs();
    }

    fn handleAuthRefresh(self: *SessionRuntime) !void {
        self.just_persisted_clean = false;
        self.persistentWs().close(self.pwsAllocator());
        resetNetConnections(self.sessionTransport());

        const kind: auth.util.AsyncRefreshKind = if (self.creds.is_grok_plan)
            .grok
        else if (self.creds.is_codex_plan)
            .codex
        else if (self.creds.is_claude_plan)
            .claude
        else
            .chatgpt;

        const refreshed: auth.AuthError!auth.ResolvedCreds = switch (kind) {
            .grok => if (self.auth_store.grokAccessToken(true)) |tok| .{
                .token = tok,
                .auth_kind = "grok",
                .is_chatgpt_plan = false,
                .is_grok_plan = true,
                .effective_api_base = auth.GROK_PROXY_API_BASE,
            } else |err| err,
            .codex => self.auth_store.codexResolvedCreds(true),
            .claude => self.auth_store.claudeResolvedCreds(true),
            .chatgpt => if (self.auth_store.accessToken(true)) |tok| .{
                .token = tok,
                .auth_kind = "chatgpt",
                .is_chatgpt_plan = true,
            } else |err| err,
        };

        if (refreshed) |new_creds| {
            self.creds.deinit(self.allocator);
            self.creds = new_creds;
            const s = self.sess();
            s.cfg.chatgpt_account_id = self.creds.chatgpt_account_id;
            s.cfg.claude_account_uuid = self.creds.claude_account_uuid;
            s.cfg.claude_device_id = self.creds.claude_device_id;
            s.feedAuthRefreshed(self.creds.token.?, self.creds.auth_kind);
        } else |err| {
            try self.handleAuthRefreshError(kind, err);
        }
    }

    fn handleAuthRefreshError(self: *SessionRuntime, kind: auth.util.AsyncRefreshKind, err: auth.AuthError) !void {
        switch (err) {
            error.OAuthDisabled, error.OutOfMemory => return err,
            error.NeedLogin => {
                const msg = switch (kind) {
                    .grok => "Grok sign-in expired; run `hz login grok`.",
                    .codex => "Codex sign-in expired; run `hz login codex`.",
                    .claude => "Claude sign-in expired; run `hz login claude`.",
                    .chatgpt => "ChatGPT sign-in expired; run `hz login chatgpt`.",
                };
                try self.sess().feedAuthError(msg, true, store.nowMs(self.io));
            },
            error.InvalidOAuthEndpoint => {
                const msg = switch (kind) {
                    .grok => "Grok OAuth endpoint is invalid; check HANDZ_GROK_AUTH_ISSUER.",
                    .codex => "Codex OAuth endpoint is invalid; check HANDZ_CODEX_AUTH_BASE.",
                    .claude => "Claude OAuth endpoint is invalid; check HANDZ_CLAUDE_AUTH_BASE.",
                    .chatgpt => "ChatGPT OAuth endpoint is invalid; check HANDZ_AUTH_BASE.",
                };
                try self.sess().feedAuthError(msg, true, store.nowMs(self.io));
            },
            error.AuthFailed => {
                const msg = switch (kind) {
                    .grok => "Grok token refresh failed.",
                    .codex => "Codex token refresh failed.",
                    .claude => "Claude token refresh failed.",
                    .chatgpt => "ChatGPT token refresh failed.",
                };
                try self.sess().feedAuthError(msg, false, store.nowMs(self.io));
            },
        }
    }

    fn handlePersistAction(self: *SessionRuntime, p: @FieldType(harness.Action, "persist")) !void {
        self.just_persisted_clean = false;
        try self.persistFiles(p.save_transcript, p.save_last_good, p.save_meta, false);
        if (p.save_transcript and self.active_state.?.stat_cache.last_stat != null) {
            self.just_persisted_clean = true;
        }
        try self.flushLogs();
    }

    fn handleSleepAction(self: *SessionRuntime, sl: @FieldType(harness.Action, "sleep")) void {
        self.just_persisted_clean = false;
        // Interruptible sleep in 25ms slices so cancel() returns immediately
        var remaining: u64 = sl.wait_ms;
        while (remaining > 0) {
            if (self.isCancelled()) {
                self.cancelSession();
                break;
            }
            const step_ms = @min(remaining, 25);
            // Interruptible retry backoff slice; early wakeups re-check cancellation next loop.
            self.io.sleep(.fromMilliseconds(@intCast(step_ms)), .awake) catch {};
            remaining -= step_ms;
        }
        if (!self.sess().cancelled) {
            self.sess().feedSleepDone();
        }
    }

    fn handleHttpAction(self: *SessionRuntime, req: @FieldType(harness.Action, "http_request")) !void {
        self.just_persisted_clean = false;
        const s = self.sess();
        const tctx = self.transportCtx();
        if (self.activeEngine()) |eng| {
            const built_req_ptr: ?*const pmod.BuiltRequest = if (s.built_req) |*br| br else null;
            try transports.executeEnginePluginRequest(
                self.allocator,
                self.io,
                eng,
                tctx,
                s,
                built_req_ptr,
                req.body_json,
            );
        } else if (comptime !build_options.enable_net) {
            return error.NetworkDisabled;
        } else if (req.use_ws) {
            try transports.executeWsRequest(
                self.pwsAllocator(),
                self.io,
                self.persistentWs(),
                tctx,
                s,
                self.socketGuard(),
                .{
                    .url = req.url,
                    .headers = req.headers,
                    .create_frame = req.ws_create_frame.?,
                    .idle_timeout_ms = clampIdleTimeoutMs(req.idle_timeout_ms),
                },
            );
        } else {
            try transports.executeHttpRequest(
                self.allocator,
                self.io,
                self.sessionTransport(),
                tctx,
                s,
                self.socketGuard(),
                .{
                    .url = req.url,
                    .headers = req.headers,
                    .body_json = req.body_json,
                    .is_stream = req.is_stream,
                    .idle_timeout_ms = clampIdleTimeoutMs(req.idle_timeout_ms),
                },
            );
        }
        if (s.cancelled or self.isCancelled()) {
            self.persistentWs().close(self.pwsAllocator());
            resetNetConnections(self.sessionTransport());
        }
        try self.flushLogs();
    }

    fn handleToolAction(self: *SessionRuntime, t: @FieldType(harness.Action, "tool_exec")) !void {
        self.just_persisted_clean = false;
        const cfg = self.activeCfg();
        if (cfg.tools != null or !t.is_builtin_bash) {
            const msg = try std.fmt.allocPrint(
                self.allocator,
                "{s}: custom tools are not supported by the bash-only native runner",
                .{t.name},
            );
            defer self.allocator.free(msg);
            try self.sess().feedToolOutput(t.call_id, msg, true, null, store.nowMs(self.io));
            try self.flushLogs();
            return;
        }
        const par = self.loadedCfg().extra.parallel_tools;
        if (par > 1 and cfg.shell_mode != .persistent) {
            const batch_n = self.sess().peekExecutableBashCount(par);
            if (batch_n > 1) {
                try self.executeParallelBashBatch(batch_n);
                return;
            }
        }
        try self.executeToolAction(t);
    }

    /// Returns `true` when the session is done and the event loop should break, or `false` when
    /// a `post_turn` hook requested continuation.
    fn handleDoneAction(self: *SessionRuntime, d: @FieldType(harness.Action, "done")) !bool {
        self.just_persisted_clean = false;
        const s = self.sess();
        if (self.hook_cfg.post_turn.len > 0) {
            // Flush state before invoking `post_turn` so external evaluators see fresh disk files.
            try self.flushLogs();
            try self.persistFiles(true, true, true, false);

            var pa = std.heap.ArenaAllocator.init(self.allocator);
            defer pa.deinit();
            const aa = pa.allocator();
            var po: json_util.ObjectMap = .empty;
            try self.putSessionHookPaths(aa, &po);
            try json_util.putString(aa, &po, "status", d.status.toString());
            try json_util.putInt(aa, &po, "turn", @intCast(s.meta.turn));
            try json_util.putString(aa, &po, "summary", d.summary[0..core.output.utf8FloorBoundary(d.summary, 4096)]);

            var post_dec = self.invokeHook(self.hook_cfg.post_turn, .post_turn, aa, &po) catch |err| blk: {
                config.warnRunner(self.io, "post_turn hook failed", err);
                break :blk exec.HookDecision{};
            };
            defer post_dec.deinit(self.allocator);

            if ((d.status == .done or d.status == .replied) and
                self.hook_continuations < MAX_HOOK_CONTINUATIONS and
                (post_dec.kind == .@"continue" or post_dec.continue_requested) and
                post_dec.message != null and
                post_dec.message.?.len > 0)
            {
                self.hook_continuations += 1;
                if (post_dec.note) |note| {
                    try s.injectHarnessNote(note);
                }
                try s.submit(post_dec.message.?, null, store.nowMs(self.io));
                return false;
            }
        }

        self.final_status = d.status;
        self.final_summary = try self.allocator.dupe(u8, d.summary);
        if (!self.opts.interactive) {
            config.writeResultMarkdown(self.allocator, self.io, self.opts.session_dir, d.status, d.summary, self.persistMode());
        }
        // Flush pending journal/trace BEFORE final durable persist so `log_handles.sync(io)`
        // syncs the terminal `finish`/`turn_end` record to stable storage as well.
        try self.flushLogs();
        try self.persistFiles(true, true, true, true);
        return true;
    }

    fn executeToolAction(self: *SessionRuntime, t: @FieldType(harness.Action, "tool_exec")) !void {
        const s = self.sess();
        const cfg = &s.cfg;

        var pre_dec = try self.runPreBashHook(t.command);
        defer pre_dec.deinit(self.allocator);
        if (self.isCancelled()) {
            self.cancelSession();
            return;
        }
        if (pre_dec.note) |note| {
            try s.injectHarnessNote(note);
        }
        if (pre_dec.kind == .block or pre_dec.kind == .stop) {
            const reason = pre_dec.reason orelse "hook blocked";
            const msg = try std.fmt.allocPrint(self.allocator, "bash: blocked by hook: {s}", .{reason});
            defer self.allocator.free(msg);
            try s.feedToolRawResult(t.call_id, msg);
            try self.flushLogs();
            return;
        }
        const exec_command: []const u8 = if (pre_dec.command) |cmd| cmd else t.command;

        const out_info = try allocToolOutputPath(self.allocator, self.outDir(), self.persistMode(), s.meta.turn, t.tool_index);
        defer out_info.cleanup(self.allocator);

        const aproc = self.activeProc();
        aproc.reset();
        if (self.isCancelled()) {
            self.cancelSession();
            return;
        }

        const ps_ptr = self.persistentShell();
        const bash_call_res = if (cfg.shell_mode == .persistent and ps_ptr.* != null)
            ps_ptr.*.?.run(self.allocator, exec_command, out_info.path, t.timeout_s, aproc)
        else
            exec.runBash(self.allocator, self.io, .{
                .command = exec_command,
                .workdir = cfg.workdir,
                .output_file_path = out_info.path,
                .session_dir = self.opts.session_dir,
                .timeout_s = t.timeout_s,
                .shell_mode = cfg.shell_mode,
                .env_policy = self.loadedCfg().env_policy,
                .base_environ = self.opts.environ_map,
                .active_proc = aproc,
                .handz_depth = self.child_handz_depth,
            });

        if (bash_call_res) |bres_val| {
            var bres = bres_val;
            defer bres.deinit(self.allocator);

            if (bres.cancelled or self.isCancelled()) {
                self.cancelSession();
                return;
            }

            self.last_tool_exit = bres.exit_code;
            const reported_out_file: ?[]const u8 = out_info.path;

            var post_dec = self.runPostBashHook(exec_command, &bres, reported_out_file) catch |err| blk: {
                config.warnRunner(self.io, "post_bash hook failed", err);
                break :blk exec.HookDecision{};
            };
            defer post_dec.deinit(self.allocator);
            if (post_dec.note) |note| {
                try s.injectHarnessNote(note);
            }
            const final_output: []const u8 = if (post_dec.output) |out| out else bres.output;

            try s.feedToolResultWithCwd(
                t.call_id,
                final_output,
                bres.exit_code,
                bres.timed_out,
                bres.duration_s,
                reported_out_file,
                bres.cwd,
                store.nowMs(self.io),
            );
            try config.drainPendingAttachmentsToSession(self.allocator, self.io, self.opts.session_dir, s, &self.pending_drain_files);
        } else |err| {
            const err_msg = try std.fmt.allocPrint(self.allocator, "bash: the tool call failed ({s})", .{@errorName(err)});
            defer self.allocator.free(err_msg);
            try s.feedToolRawResult(t.call_id, err_msg);
        }
        try self.flushLogs();
    }

    fn executeParallelBashBatch(self: *SessionRuntime, batch_n: usize) !void {
        const s = self.sess();
        const base_idx = s.next_call_idx;
        const capped_n = @min(batch_n, @as(usize, MAX_PARALLEL_TOOLS));
        const batch = try s.beginParallelBashBatch(capped_n, store.nowMs(self.io));
        std.debug.assert(batch.len <= MAX_PARALLEL_TOOLS);
        if (batch.len == 0) return;

        try self.flushLogs();

        var slots: [MAX_PARALLEL_TOOLS]ParallelSlot = @splat(.{});
        defer for (slots[0..batch.len]) |*sl| sl.deinit(self.allocator);

        const pre_res = try self.prepareBatchPreHooks(batch, base_idx, &slots);
        const first_runnable: ?usize = switch (pre_res) {
            .cancelled => {
                self.cancelSession();
                return;
            },
            .ready => |idx_opt| idx_opt,
        };

        if (first_runnable) |inline_idx| {
            if (self.runBatchWorkers(slots[0..batch.len], inline_idx)) {
                self.cancelSession();
                return;
            }
        }

        var any_cancelled = self.isCancelled();
        if (!any_cancelled) {
            for (slots[0..batch.len]) |*slot| {
                if (slot.bash_res) |br| {
                    if (br.cancelled) {
                        any_cancelled = true;
                        break;
                    }
                }
            }
        }
        if (any_cancelled) {
            self.cancelSession();
            return;
        }

        try self.feedBatchResultsInOrder(slots[0..batch.len]);
    }

    /// Runs `pre_bash` hooks sequentially in deterministic original order and initializes slots.
    fn prepareBatchPreHooks(
        self: *SessionRuntime,
        batch: anytype,
        base_idx: usize,
        slots: *[MAX_PARALLEL_TOOLS]ParallelSlot,
    ) !PreHooksResult {
        std.debug.assert(batch.len <= MAX_PARALLEL_TOOLS);
        const s = self.sess();
        var first_runnable: ?usize = null;
        for (batch, 0..) |call, i| {
            const slot = &slots[i];
            slot.call_id = call.call_id;
            slot.orig_command = call.command;
            slot.exec_command = call.command;
            slot.timeout_s = call.timeout_s;
            slot.tool_index = @intCast(base_idx + i + 1);

            var pre_dec = try self.runPreBashHook(call.command);
            defer pre_dec.deinit(self.allocator);
            if (self.isCancelled()) return .cancelled;
            if (pre_dec.note) |note| {
                try s.injectHarnessNote(note);
            }
            if (pre_dec.kind == .block or pre_dec.kind == .stop) {
                const reason = pre_dec.reason orelse "hook blocked";
                slot.blocked_msg = try std.fmt.allocPrint(self.allocator, "bash: blocked by hook: {s}", .{reason});
                continue;
            }
            if (pre_dec.command != null) {
                slot.owned_rewritten_cmd = pre_dec.command;
                pre_dec.command = null;
                slot.exec_command = slot.owned_rewritten_cmd.?;
            }
            slot.out_info = try allocToolOutputPath(self.allocator, self.outDir(), self.persistMode(), s.meta.turn, slot.tool_index);
            if (first_runnable == null) first_runnable = i;
        }
        return .{ .ready = first_runnable };
    }

    /// Executes all non-blocked slots concurrently, registering per-slot `ActiveProcess` handles on
    /// `RunControl` and verifying all worker threads are joined (`threads[i] == null`) before clearing
    /// `active_parallel_procs`. Returns `true` if cancelled before worker spawn.
    fn runBatchWorkers(self: *SessionRuntime, slots: []ParallelSlot, inline_idx: usize) bool {
        std.debug.assert(slots.len <= MAX_PARALLEL_TOOLS);
        var procs: [MAX_PARALLEL_TOOLS]exec.ActiveProcess = @splat(.{});
        var threads: [MAX_PARALLEL_TOOLS]?std.Thread = @splat(null);

        if (self.opts.control) |ctrl| {
            ctrl.mutex.lockUncancelable(self.io);
            const cancelled = ctrl.isCancelled();
            if (!cancelled) {
                ctrl.active_parallel_procs = procs[0..slots.len];
            }
            ctrl.mutex.unlock(self.io);
            if (cancelled) return true;
        }
        // Registered BEFORE thread-join defer -> runs LAST, asserting every worker thread is joined.
        defer if (self.opts.control) |ctrl| {
            for (threads[0..slots.len]) |t_opt| {
                std.debug.assert(t_opt == null);
            }
            ctrl.mutex.lockUncancelable(self.io);
            ctrl.active_parallel_procs = &.{};
            ctrl.mutex.unlock(self.io);
        };
        defer {
            for (threads[0..slots.len]) |*t_opt| {
                if (t_opt.*) |th| {
                    th.join();
                    t_opt.* = null;
                }
            }
        }

        const cfg = self.activeCfg();
        var ctxs: [MAX_PARALLEL_TOOLS]ParallelWorkerCtx = undefined;
        var ran_in_thread: [MAX_PARALLEL_TOOLS]bool = @splat(false);

        for (0..slots.len) |i| {
            if (slots[i].blocked_msg != null) continue;
            ctxs[i] = .{
                .allocator = self.allocator,
                .io = self.io,
                .slot = &slots[i],
                .workdir = cfg.workdir,
                .session_dir = self.opts.session_dir,
                .shell_mode = cfg.shell_mode,
                .env_policy = self.loadedCfg().env_policy,
                .base_environ = self.opts.environ_map,
                .aproc = &procs[i],
                .handz_depth = self.child_handz_depth,
            };
            if (i == inline_idx) continue;
            if (std.Thread.spawn(.{}, ParallelWorkerCtx.run, .{&ctxs[i]})) |th| {
                threads[i] = th;
                ran_in_thread[i] = true;
            } else |_| {
                ran_in_thread[i] = false;
            }
        }

        ParallelWorkerCtx.run(&ctxs[inline_idx]);
        for (0..slots.len) |i| {
            if (slots[i].blocked_msg != null or i == inline_idx or ran_in_thread[i]) continue;
            ParallelWorkerCtx.run(&ctxs[i]);
        }

        for (0..slots.len) |i| {
            if (threads[i]) |th| {
                th.join();
                threads[i] = null;
            }
        }
        return false;
    }

    /// Runs `post_bash` hooks and feeds all parallel batch results strictly in original index order.
    fn feedBatchResultsInOrder(self: *SessionRuntime, slots: []ParallelSlot) !void {
        const s = self.sess();
        for (slots) |*slot| {
            if (slot.blocked_msg) |msg| {
                try s.feedToolRawResult(slot.call_id, msg);
            } else if (slot.bash_err) |err| {
                const err_msg = try std.fmt.allocPrint(self.allocator, "bash: the tool call failed ({s})", .{@errorName(err)});
                defer self.allocator.free(err_msg);
                try s.feedToolRawResult(slot.call_id, err_msg);
            } else if (slot.bash_res) |*bres| {
                self.last_tool_exit = bres.exit_code;
                const reported_out_file: ?[]const u8 = slot.out_info.path;

                var post_dec = self.runPostBashHook(slot.exec_command, bres, reported_out_file) catch |err| blk: {
                    config.warnRunner(self.io, "post_bash hook failed", err);
                    break :blk exec.HookDecision{};
                };
                defer post_dec.deinit(self.allocator);
                if (post_dec.note) |note| {
                    try s.injectHarnessNote(note);
                }
                const final_output: []const u8 = if (post_dec.output) |out| out else bres.output;

                try s.feedToolResultWithCwd(
                    slot.call_id,
                    final_output,
                    bres.exit_code,
                    bres.timed_out,
                    bres.duration_s,
                    reported_out_file,
                    bres.cwd,
                    store.nowMs(self.io),
                );
            }
        }
        try config.drainPendingAttachmentsToSession(self.allocator, self.io, self.opts.session_dir, s, &self.pending_drain_files);
        try self.flushLogs();
    }

    fn finishOutcome(self: *SessionRuntime) !RunOutcome {
        const s = self.sess();
        const model_dup = try self.allocator.dupe(u8, s.cfg.model);
        errdefer self.allocator.free(model_dup);
        const dir_dup = try self.allocator.dupe(u8, self.opts.session_dir);
        const summary = self.final_summary;
        self.final_summary = &.{};
        return .{
            .status = self.final_status,
            .summary = summary,
            .meta = s.meta,
            .model = model_dup,
            .session_dir = dir_dup,
        };
    }

    /// Stashes the warm `CachedSessionState` back into `WarmSession` while still holding
    /// `SessionLock` whenever the turn completed cleanly under the RAM cap; otherwise leaves
    /// `self.active_state` to be destroyed in `SessionRuntime.deinit()`.
    fn maybeStashWarmSession(self: *SessionRuntime) void {
        const w = self.warm_opt orelse return;
        const cs = self.active_state orelse return;
        if (hasStructuralOverrides(self.opts)) return;
        if (cs.persist_mode == .ephemeral) return;
        if (!cs.loaded.has_config_file or cs.config_sig == null) return;
        if (self.final_status == .@"error" or
            self.final_status == .stopped_usage_limit or
            self.final_status == .context_full)
        {
            return;
        }
        if (self.pending_drain_files.items.len > 0) return;
        if (cs.sess.transcript.hasPendingEdit()) return;
        if (!cs.sess.transcript.has_saved_sha or cs.sess.transcript.saved_bytes > WARM_SESSION_MAX_BYTES) return;
        const tr_sig = cs.stat_cache.last_stat orelse (store.statFileSig(self.io, cs.sess.cfg.transcript_path) orelse return);
        cs.transcript_sig = tr_sig;

        // Capture fresh `.state/meta.json` stat+sha and `log/journal.jsonl` size under lock.
        if (std.fmt.allocPrint(self.allocator, "{s}/.state/meta.json", .{self.opts.session_dir})) |mpath| {
            defer self.allocator.free(mpath);
            if (store.readFileWithStatSig(self.allocator, self.io, mpath, 1024 * 1024)) |mres| {
                defer self.allocator.free(mres.bytes);
                cs.meta_sig = mres.stat;
                cs.meta_sha = json_util.sha256Bytes(mres.bytes);
            } else |_| {
                cs.meta_sig = null;
            }
        } else |_| {
            return;
        }
        if (std.fmt.allocPrint(self.allocator, "{s}/log/journal.jsonl", .{self.opts.session_dir})) |jpath| {
            defer self.allocator.free(jpath);
            if (store.statFileSig(self.io, jpath)) |jst| {
                cs.rehydrate_journal_offset = jst.size;
            }
        } else |_| {}

        // An owned engine ends with the turn even when the harness state stays warm.
        if (self.owned_engine) |*eng| eng.sessionEnd(cs.sess.cfg.session_id);
        cs.detachRunLocalPointers();
        w.evictSession();
        w.cached_session = cs;
        self.active_state = null;
    }
};

/// Drives `core.harness.Session` against real disk, HTTP/TLS/`AF_UNIX`, WebSocket, EnginePlugin, `bash`, auth, and hooks.
pub fn runSession(allocator: Allocator, io: Io, opts: RunOptions) !RunOutcome {
    var rt = SessionRuntime.init(allocator, io, opts);
    defer rt.deinit();

    try rt.initAndRestore();
    if (try rt.resolveInitialCreds()) |early_outcome| return early_outcome;
    try rt.setupTransportsHooksAndKickoff();

    var consecutive_internal_actions: u16 = 0;
    while (true) {
        try rt.checkCancelAndDrainSteers();
        if (try rt.maybeRunPreTurnHook()) break;

        const act = try rt.sess().step(store.nowMs(io));
        try rt.flushLogs();

        switch (act) {
            .check_transcript_edit, .persist => {
                consecutive_internal_actions += 1;
                if (consecutive_internal_actions >= MAX_CONSECUTIVE_INTERNAL_ACTIONS) {
                    return error.InternalActionLivelock;
                }
            },
            else => consecutive_internal_actions = 0,
        }

        switch (act) {
            .idle => break,
            .check_transcript_edit => |when| try rt.handleCheckTranscriptEdit(when),
            .need_auth_refresh => try rt.handleAuthRefresh(),
            .persist => |p| try rt.handlePersistAction(p),
            .sleep => |sl| rt.handleSleepAction(sl),
            .http_request => |req| try rt.handleHttpAction(req),
            .tool_exec => |t| try rt.handleToolAction(t),
            .done => |d| if (try rt.handleDoneAction(d)) break,
        }
    }

    const outcome = try rt.finishOutcome();
    rt.maybeStashWarmSession();
    return outcome;
}

test {
    _ = config;
    _ = transports;
}

fn testWsReadHttpHead(allocator: Allocator, r: *Io.Reader) ![]u8 {
    if (comptime !builtin.is_test) @compileError("test-only helper");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (0..64 * 1024) |_| {
        const b = try r.takeByte();
        try out.append(allocator, b);
        if (out.items.len >= 4 and std.mem.eql(u8, out.items[out.items.len - 4 ..], "\r\n\r\n")) {
            return out.toOwnedSlice(allocator);
        }
    }
    return error.HttpHeadersOversize;
}

fn testWsFindHeader(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn testWsHandshake(allocator: Allocator, r: *Io.Reader, w: *Io.Writer) !void {
    const req = try testWsReadHttpHead(allocator, r);
    defer allocator.free(req);
    const key = testWsFindHeader(req, "Sec-WebSocket-Key") orelse return error.InvalidHandshake;
    var accept_buf: [28]u8 = undefined;
    const accept = ws.computeAcceptKey(key, &accept_buf);
    try w.print(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{accept},
    );
    try w.flush();
}

fn testWsReadTextFrame(allocator: Allocator, r: *Io.Reader) ![]u8 {
    var head2: [2]u8 = undefined;
    try r.readSliceAll(&head2);
    const masked = (head2[1] & 0x80) != 0;
    var len: u64 = head2[1] & 0x7F;
    if (len == 126) {
        var ext2: [2]u8 = undefined;
        try r.readSliceAll(&ext2);
        len = std.mem.readInt(u16, &ext2, .big);
    } else if (len == 127) {
        var ext8: [8]u8 = undefined;
        try r.readSliceAll(&ext8);
        len = std.mem.readInt(u64, &ext8, .big);
    }
    var mask_key: [4]u8 = @splat(0);
    if (masked) {
        try r.readSliceAll(&mask_key);
    }
    const payload = try allocator.alloc(u8, @intCast(len));
    errdefer allocator.free(payload);
    if (payload.len > 0) {
        try r.readSliceAll(payload);
        if (masked) {
            for (payload, 0..) |*b, i| b.* ^= mask_key[i & 3];
        }
    }
    return payload;
}

fn testWsWriteTextFrame(w: *Io.Writer, payload: []const u8) !void {
    try w.writeByte(0x81);
    if (payload.len < 126) {
        try w.writeByte(@intCast(payload.len));
    } else if (payload.len < 65536) {
        try w.writeByte(126);
        var ext2: [2]u8 = undefined;
        std.mem.writeInt(u16, &ext2, @intCast(payload.len), .big);
        try w.writeAll(&ext2);
    } else {
        try w.writeByte(127);
        var ext8: [8]u8 = undefined;
        std.mem.writeInt(u64, &ext8, payload.len, .big);
        try w.writeAll(&ext8);
    }
    try w.writeAll(payload);
    try w.flush();
}

fn stepUntilHttpOrDone(sess: *harness.Session, now_ms: i64) !harness.Action {
    if (comptime !builtin.is_test) @compileError("test-only helper");
    for (0..10_000) |_| {
        const act = try sess.step(now_ms);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptDisk(null, now_ms),
            .persist => {},
            .tool_exec => |t| try sess.feedToolResultWithCwd(t.call_id, "ok\n", 0, false, 0.01, "out.txt", null, now_ms),
            else => return act,
        }
    }
    return error.TooManyTestSteps;
}

test "PersistentWs reuses 1 WebSocket across 2 turns and transparently reconnects after idle close" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-ws-test-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var dirs = try config.ensureSessionDirs(alloc, io, tmp_dir);
    defer dirs.deinit(alloc);

    const turn1_created = "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}";
    const turn1_completed =
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\"," ++
        "\"output\":[{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}]," ++
        "\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}";
    const turn2_created = "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}";
    const turn2_completed_reuse =
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\"," ++
        "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"reused ws ok\"}]}]," ++
        "\"usage\":{\"input_tokens\":12,\"output_tokens\":4}}}";
    const turn2_completed_reconnect =
        "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\"," ++
        "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"reconnected ws ok\"}]}]," ++
        "\"usage\":{\"input_tokens\":12,\"output_tokens\":4}}}";

    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try listen_addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();

        var accept_count = std.atomic.Value(usize).init(0);

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            accept_count: *std.atomic.Value(usize),

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);

                try testWsHandshake(ctx.alloc, &sr.interface, &sw.interface);

                const f1 = try testWsReadTextFrame(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(f1);
                try std.testing.expect(std.mem.indexOf(u8, f1, "\"response.create\"") != null);
                try testWsWriteTextFrame(&sw.interface, turn1_created);
                try testWsWriteTextFrame(&sw.interface, turn1_completed);

                const f2 = try testWsReadTextFrame(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(f2);
                try std.testing.expect(std.mem.indexOf(u8, f2, "\"response.create\"") != null);
                try testWsWriteTextFrame(&sw.interface, turn2_created);
                try testWsWriteTextFrame(&sw.interface, turn2_completed_reuse);
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .accept_count = &accept_count };
        var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

        const api_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{port});
        defer alloc.free(api_base);

        var sess = try harness.Session.init(alloc, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .api_base = api_base,
            .steerable = true,
            .mid_turn_steering = .on,
            .token = "tok_1",
            .auth_kind = "api_key",
        }, 1000);
        defer sess.deinit();

        var ctrl = RunControl.init(alloc, io);
        defer ctrl.deinit();
        var pws = PersistentWs.init();
        defer pws.deinit(alloc);

        var log_handles: SessionLogHandles = .{};
        defer log_handles.close(io);
        const opts = RunOptions{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .steerable = true,
            .control = &ctrl,
        };
        var tctx = opts.toTransportContext(&log_handles);
        tctx.trace_dir = dirs.trace_dir;
        tctx.persist_mode = .durable;

        try sess.submit("hello ws", null, 1000);

        const act1 = try stepUntilHttpOrDone(&sess, 1001);
        try std.testing.expect(act1 == .http_request);
        try std.testing.expect(act1.http_request.use_ws);
        try transports.executeWsRequest(
            alloc,
            io,
            &pws,
            tctx,
            &sess,
            &ctrl.socket_guard,
            .{
                .url = act1.http_request.url,
                .headers = act1.http_request.headers,
                .create_frame = act1.http_request.ws_create_frame.?,
                .idle_timeout_ms = 0,
            },
        );
        try std.testing.expect(pws.client != null);
        try std.testing.expect(ctrl.active_ws == null);
        try std.testing.expect(!ctrl.ws_in_recv);
        try std.testing.expectEqual(@as(usize, 1), accept_count.load(.acquire));

        const alt_name = try alloc.dupe(u8, "Authorization");
        defer alloc.free(alt_name);
        const alt_val = try alloc.dupe(u8, "Bearer tok_refreshed");
        defer alloc.free(alt_val);
        const alt_hdr = [_]pmod.Header{.{ .name = alt_name, .value = alt_val }};
        try std.testing.expect(!pws.matches(pws.url, transports.hashHeaders(&alt_hdr)));

        const act2 = try stepUntilHttpOrDone(&sess, 1002);
        try std.testing.expect(act2 == .http_request);
        try std.testing.expect(act2.http_request.use_ws);
        try transports.executeWsRequest(
            alloc,
            io,
            &pws,
            tctx,
            &sess,
            &ctrl.socket_guard,
            .{
                .url = act2.http_request.url,
                .headers = act2.http_request.headers,
                .create_frame = act2.http_request.ws_create_frame.?,
                .idle_timeout_ms = 0,
            },
        );
        try std.testing.expect(pws.client != null);
        try std.testing.expect(ctrl.active_ws == null);

        const done_act = try stepUntilHttpOrDone(&sess, 1003);
        try std.testing.expect(done_act == .done);
        try std.testing.expectEqual(harness.SessionStatus.done, done_act.done.status);
        try std.testing.expectEqualStrings("reused ws ok", done_act.done.summary);

        try srv_future.await(io);
        try std.testing.expectEqual(@as(usize, 1), accept_count.load(.acquire));
    }

    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try listen_addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();

        var accept_count = std.atomic.Value(usize).init(0);
        var turn1_done = std.atomic.Value(bool).init(false);
        var conn1_closed = std.atomic.Value(bool).init(false);

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            accept_count: *std.atomic.Value(usize),
            turn1_done: *std.atomic.Value(bool),
            conn1_closed: *std.atomic.Value(bool),

            fn run(ctx: *@This()) !void {
                {
                    const conn1 = try ctx.srv.accept(ctx.io);
                    _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                    var rbuf: [8192]u8 = undefined;
                    var wbuf: [8192]u8 = undefined;
                    var sr = conn1.reader(ctx.io, &rbuf);
                    var sw = conn1.writer(ctx.io, &wbuf);

                    try testWsHandshake(ctx.alloc, &sr.interface, &sw.interface);

                    const f1 = try testWsReadTextFrame(ctx.alloc, &sr.interface);
                    ctx.alloc.free(f1);
                    try testWsWriteTextFrame(&sw.interface, turn1_created);
                    try testWsWriteTextFrame(&sw.interface, turn1_completed);

                    while (!ctx.turn1_done.load(.acquire)) {
                        ctx.io.sleep(.fromMilliseconds(1), .awake) catch {};
                    }
                    conn1.close(ctx.io);
                    ctx.conn1_closed.store(true, .release);
                }

                {
                    const conn2 = try ctx.srv.accept(ctx.io);
                    defer conn2.close(ctx.io);
                    _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                    var rbuf: [8192]u8 = undefined;
                    var wbuf: [8192]u8 = undefined;
                    var sr = conn2.reader(ctx.io, &rbuf);
                    var sw = conn2.writer(ctx.io, &wbuf);

                    try testWsHandshake(ctx.alloc, &sr.interface, &sw.interface);

                    const f2 = try testWsReadTextFrame(ctx.alloc, &sr.interface);
                    ctx.alloc.free(f2);
                    try testWsWriteTextFrame(&sw.interface, turn2_created);
                    try testWsWriteTextFrame(&sw.interface, turn2_completed_reconnect);
                }
            }
        };

        var sctx = SrvCtx{
            .srv = &server,
            .io = io,
            .alloc = alloc,
            .accept_count = &accept_count,
            .turn1_done = &turn1_done,
            .conn1_closed = &conn1_closed,
        };
        var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

        const api_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{port});
        defer alloc.free(api_base);

        var sess = try harness.Session.init(alloc, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .api_base = api_base,
            .steerable = true,
            .mid_turn_steering = .on,
            .token = "tok_1",
            .auth_kind = "api_key",
        }, 2000);
        defer sess.deinit();

        var ctrl = RunControl.init(alloc, io);
        defer ctrl.deinit();
        var pws = PersistentWs.init();
        defer pws.deinit(alloc);

        var log_handles: SessionLogHandles = .{};
        defer log_handles.close(io);
        const opts = RunOptions{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .steerable = true,
            .control = &ctrl,
        };
        var tctx = opts.toTransportContext(&log_handles);
        tctx.trace_dir = dirs.trace_dir;
        tctx.persist_mode = .durable;

        try sess.submit("hello reconnect", null, 2000);

        const act1 = try stepUntilHttpOrDone(&sess, 2001);
        try std.testing.expect(act1 == .http_request);
        try transports.executeWsRequest(
            alloc,
            io,
            &pws,
            tctx,
            &sess,
            &ctrl.socket_guard,
            .{
                .url = act1.http_request.url,
                .headers = act1.http_request.headers,
                .create_frame = act1.http_request.ws_create_frame.?,
                .idle_timeout_ms = 0,
            },
        );
        try std.testing.expect(pws.client != null);

        turn1_done.store(true, .release);
        while (!conn1_closed.load(.acquire)) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        io.sleep(.fromMilliseconds(5), .awake) catch {};

        const act2 = try stepUntilHttpOrDone(&sess, 2002);
        try std.testing.expect(act2 == .http_request);
        try transports.executeWsRequest(
            alloc,
            io,
            &pws,
            tctx,
            &sess,
            &ctrl.socket_guard,
            .{
                .url = act2.http_request.url,
                .headers = act2.http_request.headers,
                .create_frame = act2.http_request.ws_create_frame.?,
                .idle_timeout_ms = 0,
            },
        );
        try std.testing.expect(pws.client != null);
        try std.testing.expect(ctrl.active_ws == null);

        const done_act = try stepUntilHttpOrDone(&sess, 2003);
        try std.testing.expect(done_act == .done);
        try std.testing.expectEqual(harness.SessionStatus.done, done_act.done.status);
        try std.testing.expectEqualStrings("reconnected ws ok", done_act.done.summary);

        try srv_future.await(io);
        try std.testing.expectEqual(@as(usize, 2), accept_count.load(.acquire));
    }
}

test "persistSessionFiles skips redundant transcript.last_good.json writes when unchanged" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-persist-test-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var dirs = try config.ensureSessionDirs(alloc, io, tmp_dir);
    defer dirs.deinit(alloc);

    var sess = try harness.Session.init(alloc, .{
        .provider = pmod.defaultEnabledProvider(),
        .model = "gpt-6-astra",
    }, 3000);
    defer sess.deinit();

    var p1 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"first\"}]}");
    defer p1.deinit();
    try sess.transcript.appendClone(p1.value);

    var persist_state = PersistState.initFromTranscript(&sess.transcript);
    try std.testing.expect(!persist_state.has_last_good_sha);

    const lg_path = try std.fmt.allocPrint(alloc, "{s}/.state/transcript.last_good.json", .{tmp_dir});
    defer alloc.free(lg_path);

    try config.persistSessionFiles(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .persist_state = &persist_state,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = false,
        .persist_mode = .durable,
        .is_final = false,
    });
    try std.testing.expect(persist_state.has_last_good_sha);
    try std.testing.expect(!persist_state.last_good_synced);
    const first_bytes = try store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024);
    defer alloc.free(first_bytes);
    try std.testing.expect(first_bytes.len > 0);

    try Io.Dir.deleteFileAbsolute(io, lg_path);
    try config.persistSessionFiles(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .persist_state = &persist_state,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = false,
        .persist_mode = .durable,
        .is_final = false,
    });
    try std.testing.expectError(error.FileNotFound, store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024));

    // Final durable persist syncs last_good even if sha didn't change since an earlier non-full write.
    try config.persistSessionFiles(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .persist_state = &persist_state,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = false,
        .persist_mode = .durable,
        .is_final = true,
    });
    try std.testing.expect(persist_state.last_good_synced);
    const synced_bytes = try store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024);
    defer alloc.free(synced_bytes);
    try std.testing.expectEqualStrings(first_bytes, synced_bytes);

    var p2 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"second\"}]}");
    defer p2.deinit();
    try sess.transcript.appendClone(p2.value);
    try config.persistSessionFiles(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .persist_state = &persist_state,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = false,
        .persist_mode = .durable,
        .is_final = true,
    });
    const second_bytes = try store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024);
    defer alloc.free(second_bytes);
    try std.testing.expect(std.mem.indexOf(u8, second_bytes, "second") != null);
}

fn testReadHttpRequest(allocator: Allocator, r: *Io.Reader) !struct { head: []u8, body: []u8 } {
    const head = try testWsReadHttpHead(allocator, r);
    errdefer allocator.free(head);
    var content_len: usize = 0;
    if (testWsFindHeader(head, "Content-Length")) |cl_str| {
        content_len = std.fmt.parseInt(usize, cl_str, 10) catch 0;
    }
    const body = try allocator.alloc(u8, content_len);
    errdefer allocator.free(body);
    if (content_len > 0) {
        try r.readSliceAll(body);
    }
    return .{ .head = head, .body = body };
}

fn testWriteHttpJson(w: *Io.Writer, status_line: []const u8, body: []const u8) !void {
    try w.print(
        "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ status_line, body.len, body },
    );
    try w.flush();
}

test "TranscriptStatCache hits on unchanged file and detects external disk modification" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-statcache-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var dirs = try config.ensureSessionDirs(alloc, io, tmp_dir);
    defer dirs.deinit(alloc);

    const tr_path = try std.fmt.allocPrint(alloc, "{s}/transcript.json", .{tmp_dir});
    defer alloc.free(tr_path);

    var sess = try harness.Session.init(alloc, .{
        .provider = pmod.defaultEnabledProvider(),
        .model = "gpt-6-astra",
        .transcript_path = tr_path,
    }, 1000);
    defer sess.deinit();

    var p1 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"initial\"}]}");
    defer p1.deinit();
    try sess.transcript.appendClone(p1.value);

    var persist_state = PersistState.initFromTranscript(&sess.transcript);
    var stat_cache: TranscriptStatCache = .{};
    try config.persistSessionFiles(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .persist_state = &persist_state,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = false,
        .persist_mode = .durable,
        .is_final = false,
        .stat_cache = &stat_cache,
    });
    try std.testing.expect(stat_cache.last_stat != null);
    // Verify the 10 ms racy-clean guard deterministically (immune to slow CI disk fsync latency).
    {
        var racy_sig = stat_cache.last_stat.?;
        const fresh_now: i96 = Io.Clock.real.now(io).nanoseconds;
        racy_sig.mtime_ns = fresh_now;
        racy_sig.ctime_ns = fresh_now;
        try std.testing.expect(!config.statSigIsRacyClean(io, racy_sig));
    }
    io.sleep(.fromMilliseconds(15), .awake) catch {};
    try std.testing.expect(stat_cache.isUnchanged(io, tr_path));

    sess.phase = .before_call_check_edit;
    const hit1 = try config.checkTranscriptEdit(alloc, io, tr_path, &sess, .durable, &stat_cache);
    try std.testing.expect(hit1);
    try std.testing.expectEqual(@as(u64, 0), sess.meta.transcript_edits);

    const edited_json =
        "{\"items\":[" ++
        "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"initial\"}]}," ++
        "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"externally added\"}]}" ++
        "]}\n";
    try store.writeFileAtomicOpts(alloc, io, tr_path, edited_json, false, false);
    try std.testing.expect(!stat_cache.isUnchanged(io, tr_path));

    sess.phase = .before_call_check_edit;
    const hit2 = try config.checkTranscriptEdit(alloc, io, tr_path, &sess, .durable, &stat_cache);
    try std.testing.expect(!hit2);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.transcript_edits);
    try std.testing.expectEqual(@as(usize, 2), sess.transcript.items.items.len);

    io.sleep(.fromMilliseconds(15), .awake) catch {};
    sess.phase = .before_call_check_edit;
    const hit3 = try config.checkTranscriptEdit(alloc, io, tr_path, &sess, .durable, &stat_cache);
    try std.testing.expect(hit3);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.transcript_edits);

    try store.writeFileAtomicOpts(alloc, io, tr_path, "{\"items\":[]}\n", false, false);
    sess.phase = .before_call_check_edit;
    const hit_ephem = try config.checkTranscriptEdit(alloc, io, tr_path, &sess, .ephemeral, &stat_cache);
    try std.testing.expect(hit_ephem);
    try std.testing.expectEqual(@as(usize, 2), sess.transcript.items.items.len);
}

test "PersistMode.ephemeral runs multi-turn tool session creating zero files in session_dir" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-ephem-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_root});
    defer alloc.free(work_dir);
    try store.ensureDir(io, session_dir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, work_dir);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const cfg_json = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"fast\",\"workdir\":\"{s}\"}}",
        .{ port, work_dir },
    );
    defer alloc.free(cfg_json);
    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(cfg_path);
    try store.writeFileAtomicOpts(alloc, io, cfg_path, cfg_json, false, false);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        saw_tool_output: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) !void {
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                const resp1 =
                    "{\"id\":\"r1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"function_call\",\"call_id\":\"c_ephem_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"printf EPHEM_MAGIC_%d $((35+42))\\\"}\"}]," ++
                    "\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp1);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                if (std.mem.indexOf(u8, req.body, "EPHEM_MAGIC_77") != null) {
                    ctx.saw_tool_output.store(true, .release);
                }
                const resp2 =
                    "{\"id\":\"r2\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ephemeral done\"}]}]," ++
                    "\"usage\":{\"input_tokens\":20,\"output_tokens\":4}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp2);
            }
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    var ev_count = std.atomic.Value(usize).init(0);
    const sink = EventSink{
        .ctx = @ptrCast(&ev_count),
        .func = struct {
            fn onEv(ctx_ptr: *anyopaque, _: *const harness.HarnessEvent) void {
                const cnt: *std.atomic.Value(usize) = @ptrCast(@alignCast(ctx_ptr));
                _ = cnt.fetchAdd(1, .acq_rel);
            }
        }.onEv,
    };

    var outcome = try runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "run ephemeral test",
        .persist_mode_override = .ephemeral,
        .ws_mode_override = .off,
        .sink = sink,
    });
    defer outcome.deinit(alloc);

    try srv_future.await(io);

    try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
    try std.testing.expectEqualStrings("ephemeral done", outcome.summary);
    try std.testing.expectEqual(@as(u64, 1), outcome.meta.bash_calls);
    try std.testing.expect(sctx.saw_tool_output.load(.acquire));
    try std.testing.expect(ev_count.load(.acquire) >= 3);

    var sdir = try Io.Dir.openDirAbsolute(io, session_dir, .{ .iterate = true });
    defer sdir.close(io);
    var entry_count: usize = 0;
    var it = sdir.iterate();
    while (try it.next(io)) |ent| {
        try std.testing.expectEqualStrings("config.json", ent.name);
        entry_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), entry_count);

    const tdir = try store.traceDir(alloc, session_dir);
    defer alloc.free(tdir);
    try std.testing.expectError(error.FileNotFound, Io.Dir.openDirAbsolute(io, tdir, .{}));
}

test "PersistentShell inside runSession preserves shell variable across 2 sequential bash turns" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-pshell-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_root});
    defer alloc.free(work_dir);
    try store.ensureDir(io, session_dir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, work_dir);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const cfg_json = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"workdir\":\"{s}\"}}",
        .{ port, work_dir },
    );
    defer alloc.free(cfg_json);
    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(cfg_path);
    try store.writeFileAtomicOpts(alloc, io, cfg_path, cfg_json, false, false);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        saw_persisted_var: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) !void {
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                const resp1 =
                    "{\"id\":\"r1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"function_call\",\"call_id\":\"ps_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"HZ_MY_STATE=warm_shell_9001\\\"}\"}]," ++
                    "\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp1);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                const resp2 =
                    "{\"id\":\"r2\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"function_call\",\"call_id\":\"ps_2\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"printf %s \\\\\\\"$HZ_MY_STATE\\\\\\\"\\\"}\"}]," ++
                    "\"usage\":{\"input_tokens\":15,\"output_tokens\":5}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp2);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                if (std.mem.indexOf(u8, req.body, "warm_shell_9001") != null) {
                    ctx.saw_persisted_var.store(true, .release);
                }
                const resp3 =
                    "{\"id\":\"r3\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"persistent ok\"}]}]," ++
                    "\"usage\":{\"input_tokens\":25,\"output_tokens\":4}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp3);
            }
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    var outcome = try runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "test persistent shell",
        .shell_mode_override = .persistent,
        .persist_mode_override = .fast,
        .ws_mode_override = .off,
    });
    defer outcome.deinit(alloc);

    try srv_future.await(io);

    try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
    try std.testing.expectEqualStrings("persistent ok", outcome.summary);
    try std.testing.expectEqual(@as(u64, 2), outcome.meta.bash_calls);
    try std.testing.expect(sctx.saw_persisted_var.load(.acquire));
}

test "parallel_tools=4 executes 4 x 300ms bash calls concurrently in <1000ms with deterministic call_id order" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-par-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_root});
    defer alloc.free(work_dir);
    try store.ensureDir(io, session_dir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, work_dir);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const cfg_json = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"fast\",\"workdir\":\"{s}\"}}",
        .{ port, work_dir },
    );
    defer alloc.free(cfg_json);
    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(cfg_path);
    try store.writeFileAtomicOpts(alloc, io, cfg_path, cfg_json, false, false);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        order_ok: std.atomic.Value(bool) = .init(false),
        tool_elapsed_ms: std.atomic.Value(i64) = .init(999999),

        fn run(ctx: *@This()) !void {
            var after_turn1_ts: Io.Timestamp = undefined;
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                const resp1 =
                    "{\"id\":\"r1\",\"status\":\"completed\",\"output\":[" ++
                    "{\"type\":\"function_call\",\"call_id\":\"call_p0\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 0.3 && echo RES_0\\\"}\"}," ++
                    "{\"type\":\"function_call\",\"call_id\":\"call_p1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 0.3 && echo RES_1\\\"}\"}," ++
                    "{\"type\":\"function_call\",\"call_id\":\"call_p2\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 0.3 && echo RES_2\\\"}\"}," ++
                    "{\"type\":\"function_call\",\"call_id\":\"call_p3\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 0.3 && echo RES_3\\\"}\"}" ++
                    "],\"usage\":{\"input_tokens\":10,\"output_tokens\":10}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp1);
                after_turn1_ts = Io.Clock.awake.now(ctx.io);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const elapsed_ms = after_turn1_ts.untilNow(ctx.io, .awake).toMilliseconds();
                ctx.tool_elapsed_ms.store(elapsed_ms, .release);

                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);

                var parsed = try json_util.parse(ctx.alloc, req.body);
                defer parsed.deinit();
                if (json_util.getArray(parsed.value, "input")) |items| {
                    var seen: usize = 0;
                    const want_ids = [_][]const u8{ "call_p0", "call_p1", "call_p2", "call_p3" };
                    const want_out = [_][]const u8{ "RES_0", "RES_1", "RES_2", "RES_3" };
                    var matched = true;
                    for (items) |it| {
                        if (std.mem.eql(u8, json_util.getString(it, "type") orelse "", "function_call_output")) {
                            const cid = json_util.getString(it, "call_id") orelse "";
                            const out = json_util.getString(it, "output") orelse "";
                            if (seen >= want_ids.len or
                                !std.mem.eql(u8, cid, want_ids[seen]) or
                                std.mem.indexOf(u8, out, want_out[seen]) == null)
                            {
                                matched = false;
                            }
                            seen += 1;
                        }
                    }
                    if (matched and seen == 4) {
                        ctx.order_ok.store(true, .release);
                    }
                }

                const resp2 =
                    "{\"id\":\"r2\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"parallel ok\"}]}]," ++
                    "\"usage\":{\"input_tokens\":30,\"output_tokens\":4}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp2);
            }
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    const EventTracker = struct {
        starts: usize = 0,
        ends: usize = 0,

        fn onEv(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (ev.kind == .tool_start) self.starts += 1;
            if (ev.kind == .tool_end) self.ends += 1;
        }
    };
    var tracker = EventTracker{};
    const sink = EventSink{ .ctx = @ptrCast(&tracker), .func = EventTracker.onEv };

    var outcome = try runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "run 4 parallel tools",
        .parallel_tools_override = 4,
        .shell_mode_override = .fast,
        .persist_mode_override = .ephemeral,
        .ws_mode_override = .off,
        .sink = sink,
    });
    defer outcome.deinit(alloc);

    try srv_future.await(io);

    try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
    try std.testing.expectEqualStrings("parallel ok", outcome.summary);
    try std.testing.expectEqual(@as(u64, 4), outcome.meta.tool_calls);
    try std.testing.expectEqual(@as(u64, 4), outcome.meta.bash_calls);
    try std.testing.expectEqual(@as(usize, 4), tracker.starts);
    try std.testing.expectEqual(@as(usize, 4), tracker.ends);
    try std.testing.expect(sctx.order_ok.load(.acquire));
    const elapsed_ms = sctx.tool_elapsed_ms.load(.acquire);
    try std.testing.expect(elapsed_ms < 1000);
}

test "AF_UNIX System-1 hooks in runSession override model/effort, rewrite pre_bash, replace post_bash, and trigger post_turn continuation" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-hooks-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_root});
    defer alloc.free(work_dir);
    try store.ensureDir(io, session_dir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, work_dir);

    // Keep AF_UNIX socket path short (well under macOS 104-byte sun_path limit).
    const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-hk-{s}.sock", .{&hex});
    defer {
        store.deleteFileAuto(io, sock_path);
        alloc.free(sock_path);
    }
    store.deleteFileAuto(io, sock_path);

    const ua = try Io.net.UnixAddress.init(sock_path);
    var hook_srv = try ua.listen(io, .{});
    defer hook_srv.deinit(io);

    const home_cfg = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{" ++
            "\"pre_turn\":[{{\"url\":\"unix://{s}:/pre_turn\",\"timeout_ms\":5000}}]," ++
            "\"pre_bash\":[{{\"url\":\"unix://{s}:/pre_bash\",\"timeout_ms\":5000}}]," ++
            "\"post_bash\":[{{\"url\":\"unix://{s}:/post_bash\",\"timeout_ms\":5000}}]," ++
            "\"post_turn\":[{{\"url\":\"unix://{s}:/post_turn\",\"timeout_ms\":5000}}]" ++
            "}}}}",
        .{ sock_path, sock_path, sock_path, sock_path },
    );
    defer alloc.free(home_cfg);
    const home_cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{home_dir});
    defer alloc.free(home_cfg_path);
    try store.writeFileAtomicOpts(alloc, io, home_cfg_path, home_cfg, false, false);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var llm_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer llm_srv.deinit(io);
    const port = llm_srv.socket.address.getPort();

    const sess_cfg = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-default\",\"reasoning_effort\":\"high\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"fast\",\"workdir\":\"{s}\"}}",
        .{ port, work_dir },
    );
    defer alloc.free(sess_cfg);
    const sess_cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(sess_cfg_path);
    try store.writeFileAtomicOpts(alloc, io, sess_cfg_path, sess_cfg, false, false);

    const HookSrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        pre_turn_count: std.atomic.Value(usize) = .init(0),
        post_turn_count: std.atomic.Value(usize) = .init(0),
        saw_post_bash_rewritten: std.atomic.Value(bool) = .init(false),
        saw_pre_turn_payload_fields: std.atomic.Value(bool) = .init(false),
        saw_post_turn_paths: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) !void {
            for (0..7) |_| {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);

                if (std.mem.indexOf(u8, req.head, "POST /pre_turn ") != null) {
                    const n = ctx.pre_turn_count.fetchAdd(1, .acq_rel) + 1;
                    if (n == 1) {
                        if (std.mem.indexOf(u8, req.body, "\"context_tokens\"") != null and
                            std.mem.indexOf(u8, req.body, "\"gpt-6-default\"") != null)
                        {
                            ctx.saw_pre_turn_payload_fields.store(true, .release);
                        }
                        try testWriteHttpJson(
                            &sw.interface,
                            "200 OK",
                            "{\"action\":\"allow\",\"model\":\"gpt-6-routed\",\"effort\":\"low\",\"speed\":\"fast\",\"note\":\"[policy] routed turn 1\"}",
                        );
                    } else {
                        try testWriteHttpJson(&sw.interface, "200 OK", "{\"action\":\"allow\"}");
                    }
                } else if (std.mem.indexOf(u8, req.head, "POST /pre_bash ") != null) {
                    try testWriteHttpJson(
                        &sw.interface,
                        "200 OK",
                        "{\"action\":\"rewrite\",\"command\":\"echo REWRITTEN_SECRET_999\"}",
                    );
                } else if (std.mem.indexOf(u8, req.head, "POST /post_bash ") != null) {
                    if (std.mem.indexOf(u8, req.body, "REWRITTEN_SECRET_999") != null and
                        std.mem.indexOf(u8, req.body, "\"output_head\"") != null and
                        std.mem.indexOf(u8, req.body, "\"output_tail\"") != null)
                    {
                        ctx.saw_post_bash_rewritten.store(true, .release);
                    }
                    try testWriteHttpJson(
                        &sw.interface,
                        "200 OK",
                        "{\"action\":\"replace\",\"output\":\"[COMPRESSED_OK]\",\"note\":\"[policy] compressed output\"}",
                    );
                } else if (std.mem.indexOf(u8, req.head, "POST /post_turn ") != null) {
                    const n = ctx.post_turn_count.fetchAdd(1, .acq_rel) + 1;
                    if (std.mem.indexOf(u8, req.body, "\"session_dir\"") != null and
                        std.mem.indexOf(u8, req.body, "\"journal_path\"") != null and
                        std.mem.indexOf(u8, req.body, "\"outputs_dir\"") != null and
                        std.mem.indexOf(u8, req.body, "/log/journal.jsonl") != null)
                    {
                        ctx.saw_post_turn_paths.store(true, .release);
                    }
                    if (n == 1) {
                        try testWriteHttpJson(
                            &sw.interface,
                            "200 OK",
                            "{\"action\":\"continue\",\"message\":\"Verify final check.\"}",
                        );
                    } else {
                        try testWriteHttpJson(&sw.interface, "200 OK", "{\"action\":\"allow\"}");
                    }
                } else {
                    try testWriteHttpJson(&sw.interface, "404 Not Found", "{}");
                }
            }
        }
    };

    const LlmSrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        turn1_wire_ok: std.atomic.Value(bool) = .init(false),
        turn2_wire_ok: std.atomic.Value(bool) = .init(false),
        turn3_wire_ok: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) !void {
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);

                var p = try json_util.parse(ctx.alloc, req.body);
                defer p.deinit();
                const wire_model = json_util.getString(p.value, "model") orelse "";
                const wire_tier = json_util.getString(p.value, "service_tier") orelse "";
                const reasoning_obj = p.value.object.get("reasoning");
                const wire_effort = if (reasoning_obj) |ro| (json_util.getString(ro, "effort") orelse "") else "";
                if (std.mem.eql(u8, wire_model, "gpt-6-routed") and
                    std.mem.eql(u8, wire_effort, "low") and
                    std.mem.eql(u8, wire_tier, "priority") and
                    std.mem.indexOf(u8, req.body, "[policy] routed turn 1") != null)
                {
                    ctx.turn1_wire_ok.store(true, .release);
                }

                const resp1 =
                    "{\"id\":\"r1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"function_call\",\"call_id\":\"hk_c1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo ORIGINAL_UNREWRITTEN\\\"}\"}]," ++
                    "\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp1);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);

                if (std.mem.indexOf(u8, req.body, "[COMPRESSED_OK]") != null and
                    std.mem.indexOf(u8, req.body, "[policy] compressed output") != null and
                    std.mem.indexOf(u8, req.body, "REWRITTEN_SECRET_999") == null)
                {
                    ctx.turn2_wire_ok.store(true, .release);
                }

                const resp2 =
                    "{\"id\":\"r2\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"first pass done\"}]}]," ++
                    "\"usage\":{\"input_tokens\":20,\"output_tokens\":5}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp2);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);

                if (std.mem.indexOf(u8, req.body, "Verify final check.") != null) {
                    ctx.turn3_wire_ok.store(true, .release);
                }

                const resp3 =
                    "{\"id\":\"r3\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"continuation verified\"}]}]," ++
                    "\"usage\":{\"input_tokens\":30,\"output_tokens\":5}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp3);
            }
        }
    };

    var hctx = HookSrvCtx{ .srv = &hook_srv, .io = io, .alloc = alloc };
    var hook_future = try io.concurrent(HookSrvCtx.run, .{&hctx});

    var lctx = LlmSrvCtx{ .srv = &llm_srv, .io = io, .alloc = alloc };
    var llm_future = try io.concurrent(LlmSrvCtx.run, .{&lctx});

    var outcome = try runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "start hooks test",
        .persist_mode_override = .fast,
        .ws_mode_override = .off,
    });
    defer outcome.deinit(alloc);

    try llm_future.await(io);
    try hook_future.await(io);

    try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
    try std.testing.expectEqualStrings("continuation verified", outcome.summary);
    try std.testing.expectEqualStrings("gpt-6-routed", outcome.model);
    try std.testing.expectEqual(@as(u64, 3), outcome.meta.turn);
    try std.testing.expect(hctx.saw_pre_turn_payload_fields.load(.acquire));
    try std.testing.expect(hctx.saw_post_bash_rewritten.load(.acquire));
    try std.testing.expect(hctx.saw_post_turn_paths.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), hctx.pre_turn_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), hctx.post_turn_count.load(.acquire));
    try std.testing.expect(lctx.turn1_wire_ok.load(.acquire));
    try std.testing.expect(lctx.turn2_wire_ok.load(.acquire));
    try std.testing.expect(lctx.turn3_wire_ok.load(.acquire));
}

test "on_session_start hook fires inside runSession with session paths and injects returned note" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-start-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_root});
    defer alloc.free(work_dir);
    try store.ensureDir(io, session_dir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, work_dir);

    const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-shk-{s}.sock", .{&hex});
    defer {
        store.deleteFileAuto(io, sock_path);
        alloc.free(sock_path);
    }
    store.deleteFileAuto(io, sock_path);

    const ua = try Io.net.UnixAddress.init(sock_path);
    var hook_srv = try ua.listen(io, .{});
    defer hook_srv.deinit(io);

    const home_cfg = try std.fmt.allocPrint(
        alloc,
        "{{\"hooks\":{{\"on_session_start\":[{{\"url\":\"unix://{s}:/session_start\",\"timeout_ms\":5000}}]}}}}",
        .{sock_path},
    );
    defer alloc.free(home_cfg);
    const home_cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{home_dir});
    defer alloc.free(home_cfg_path);
    try store.writeFileAtomicOpts(alloc, io, home_cfg_path, home_cfg, false, false);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var llm_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer llm_srv.deinit(io);
    const port = llm_srv.socket.address.getPort();

    const sess_cfg = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"fast\",\"workdir\":\"{s}\"}}",
        .{ port, work_dir },
    );
    defer alloc.free(sess_cfg);
    const sess_cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(sess_cfg_path);
    try store.writeFileAtomicOpts(alloc, io, sess_cfg_path, sess_cfg, false, false);

    const expected_jpath = try std.fmt.allocPrint(alloc, "{s}/log/journal.jsonl", .{session_dir});
    defer alloc.free(expected_jpath);
    const expected_odir = try std.fmt.allocPrint(alloc, "{s}/log/outputs", .{session_dir});
    defer alloc.free(expected_odir);

    const HookCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        expect_sdir: []const u8,
        expect_cwd: []const u8,
        expect_jpath: []const u8,
        expect_odir: []const u8,
        saw_all_fields: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            var rbuf: [8192]u8 = undefined;
            var wbuf: [8192]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);
            const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
            defer ctx.alloc.free(req.head);
            defer ctx.alloc.free(req.body);

            var parsed = try json_util.parse(ctx.alloc, req.body);
            defer parsed.deinit();
            const got_session = json_util.getString(parsed.value, "session") orelse "";
            const got_cwd = json_util.getString(parsed.value, "cwd") orelse "";
            const got_sdir = json_util.getString(parsed.value, "session_dir") orelse "";
            const got_jpath = json_util.getString(parsed.value, "journal_path") orelse "";
            const got_odir = json_util.getString(parsed.value, "outputs_dir") orelse "";

            if (std.mem.indexOf(u8, req.head, "POST /session_start ") != null and
                std.mem.eql(u8, got_session, "sess") and
                std.mem.eql(u8, got_cwd, ctx.expect_cwd) and
                std.mem.eql(u8, got_sdir, ctx.expect_sdir) and
                std.mem.eql(u8, got_jpath, ctx.expect_jpath) and
                std.mem.eql(u8, got_odir, ctx.expect_odir))
            {
                ctx.saw_all_fields.store(true, .release);
            }

            try testWriteHttpJson(
                &sw.interface,
                "200 OK",
                "{\"action\":\"allow\",\"note\":\"[session-start] startup policy 8842\"}",
            );
        }
    };

    const LlmCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        saw_note: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            var rbuf: [8192]u8 = undefined;
            var wbuf: [8192]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);
            const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
            defer ctx.alloc.free(req.head);
            defer ctx.alloc.free(req.body);

            if (std.mem.indexOf(u8, req.body, "[session-start] startup policy 8842") != null) {
                ctx.saw_note.store(true, .release);
            }

            const resp =
                "{\"id\":\"r_start\",\"status\":\"completed\"," ++
                "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"session start ok\"}]}]," ++
                "\"usage\":{\"input_tokens\":14,\"output_tokens\":4}}";
            try testWriteHttpJson(&sw.interface, "200 OK", resp);
        }
    };

    var hctx = HookCtx{
        .srv = &hook_srv,
        .io = io,
        .alloc = alloc,
        .expect_sdir = session_dir,
        .expect_cwd = work_dir,
        .expect_jpath = expected_jpath,
        .expect_odir = expected_odir,
    };
    var hook_future = try io.concurrent(HookCtx.run, .{&hctx});

    var lctx = LlmCtx{ .srv = &llm_srv, .io = io, .alloc = alloc };
    var llm_future = try io.concurrent(LlmCtx.run, .{&lctx});

    var outcome = try runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "check session start hook",
        .persist_mode_override = .fast,
        .ws_mode_override = .off,
    });
    defer outcome.deinit(alloc);

    try llm_future.await(io);
    try hook_future.await(io);

    try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
    try std.testing.expectEqualStrings("session start ok", outcome.summary);
    try std.testing.expect(hctx.saw_all_fields.load(.acquire));
    try std.testing.expect(lctx.saw_note.load(.acquire));
}

test "cross-provider resume fails closed with error.ProviderSwitchNotSupported while same-provider model override works" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-xprov-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_root});
    defer alloc.free(work_dir);
    try store.ensureDir(io, session_dir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, work_dir);

    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(cfg_path);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();

    const init_cfg = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"fast\",\"workdir\":\"{s}\"}}",
        .{ port, work_dir },
    );
    defer alloc.free(init_cfg);
    try store.writeFileAtomicOpts(alloc, io, cfg_path, init_cfg, false, false);

    // Cross-provider resume MUST fail closed before touching network or mutating disk state.
    try std.testing.expectError(error.ProviderSwitchNotSupported, runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "try anthropic switch",
        .provider_override = .anthropic,
        .persist_mode_override = .fast,
    }));
    try std.testing.expectError(error.ProviderSwitchNotSupported, runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "try chat switch",
        .provider_override = .openai_chat,
        .persist_mode_override = .fast,
    }));

    // Same-provider `--model` override continues working normally.
    const RespSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        saw_model: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            var rbuf: [8192]u8 = undefined;
            var wbuf: [8192]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);
            const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
            defer ctx.alloc.free(req.head);
            defer ctx.alloc.free(req.body);
            if (std.mem.indexOf(u8, req.body, "\"gpt-6.2-sol\"") != null) {
                ctx.saw_model.store(true, .release);
            }
            const resp =
                "{\"id\":\"resp_same\",\"status\":\"completed\"," ++
                "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"same provider model ok\"}]}]," ++
                "\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}";
            try testWriteHttpJson(&sw.interface, "200 OK", resp);
        }
    };
    var sctx = RespSrv{ .srv = &srv, .io = io, .alloc = alloc };
    var fut = try io.concurrent(RespSrv.run, .{&sctx});

    var out = try runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "same provider override",
        .interactive = true,
        .persist_mode_override = .fast,
        .provider_override = .openai_responses,
        .model_override = "gpt-6.2-sol",
    });
    defer out.deinit(alloc);
    try fut.await(io);

    try std.testing.expectEqual(harness.SessionStatus.replied, out.status);
    try std.testing.expectEqualStrings("gpt-6.2-sol", out.model);
    try std.testing.expect(sctx.saw_model.load(.acquire));
}

fn testEngineAbiVersion() callconv(.c) u32 {
    return engine_plugin.ENGINE_ABI_VERSION;
}

test "SharedEngine zero-HTTP execution streams tokens, runs bash tool, frees result, and supports lock-free cancel" {
    if (comptime !build_options.enable_responses) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const MockState = struct {
        calls: std.atomic.Value(usize) = .init(0),
        frees: std.atomic.Value(usize) = .init(0),
        cancel_called: Io.Event = .unset,
        last_cancel_req_id: std.atomic.Value(u64) = .init(0),
        session_end_calls: std.atomic.Value(usize) = .init(0),
        block_for_cancel: bool = false,
        entered: Io.Event = .unset,
        timed_out: bool = false,
        io: Io,

        fn versionFn() callconv(.c) [*:0]const u8 {
            return "mock-engine-1.0";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
            return null;
        }
        fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
        fn cancelFn(h: engine_plugin.HzEngineHandle, req_id: u64) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(h));
            st.last_cancel_req_id.store(req_id, .release);
            st.cancel_called.set(st.io);
        }
        fn sessionEndFn(h: engine_plugin.HzEngineHandle, _: [*]const u8, len: usize) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(h));
            if (len > 0) _ = st.session_end_calls.fetchAdd(1, .acq_rel);
        }
        fn freeResultFn(h: engine_plugin.HzEngineHandle, out: *engine_plugin.GenerateResult) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(h));
            _ = st.frees.fetchAdd(1, .acq_rel);
            out.response_json_ptr = null;
            out.response_json_len = 0;
        }
        fn generateFn(
            h: engine_plugin.HzEngineHandle,
            params: *const engine_plugin.GenerateParams,
            out: *engine_plugin.GenerateResult,
        ) callconv(.c) c_int {
            const st: *@This() = @ptrCast(@alignCast(h));
            if (params.request_id == 0) {
                out.status = -1;
                return -1;
            }
            const n = st.calls.fetchAdd(1, .acq_rel) + 1;
            if (st.block_for_cancel) {
                st.entered.set(st.io);
                st.cancel_called.waitTimeout(st.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
                    st.timed_out = true;
                    out.status = -1;
                    return -1;
                };
                if (params.on_token) |cb| {
                    const tok = "partial";
                    _ = cb(params.user_data, tok.ptr, tok.len, 0);
                }
                out.status = -1;
                return -1;
            }

            const items: []const engine_plugin.WireItem = if (params.item_count > 0)
                params.items_ptr.?[0..params.item_count]
            else
                &.{};
            const prompt_slice = params.prompt_ptr[0..params.prompt_len];
            if (params.session_id_len == 0 or
                !std.mem.eql(u8, &params.prompt_sha256, &json_util.sha256Bytes(prompt_slice)) or
                params.stable_prefix_count > params.item_count)
            {
                out.status = -1;
                return -1;
            }
            for (items) |it| {
                if (!std.mem.eql(u8, &it.sha256, &json_util.sha256Bytes(it.json_ptr[0..it.json_len]))) {
                    out.status = -1;
                    return -1;
                }
            }
            if (n == 1) {
                if (params.on_token) |cb| {
                    const rtok = "thinking...";
                    _ = cb(params.user_data, rtok.ptr, rtok.len, 1);
                }
                const r1 =
                    "{\"id\":\"eng_1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"function_call\",\"call_id\":\"ec1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"printf ENGINE_OUT_%d $((21+21))\\\"}\"}]," ++
                    "\"usage\":{\"input_tokens\":12,\"output_tokens\":6}}";
                out.status = 0;
                out.response_json_ptr = r1.ptr;
                out.response_json_len = r1.len;
                return 0;
            }
            if (params.on_token) |cb| {
                const tok = "hello engine";
                _ = cb(params.user_data, tok.ptr, tok.len, 0);
            }
            var saw_tool_out = false;
            for (items) |it| {
                if (std.mem.indexOf(u8, it.json_ptr[0..it.json_len], "ENGINE_OUT_42") != null) {
                    saw_tool_out = true;
                }
            }
            const r2 = if (saw_tool_out and params.stable_prefix_count >= 1)
                "{\"id\":\"eng_2\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"engine done ok\"}]}],\"usage\":{\"input_tokens\":24,\"output_tokens\":5}}"
            else
                "{\"id\":\"eng_2\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"missing tool output or prefix\"}]}],\"usage\":{\"input_tokens\":24,\"output_tokens\":5}}";
            out.status = 0;
            out.response_json_ptr = r2.ptr;
            out.response_json_len = r2.len;
            return 0;
        }
    };

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-eng-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try store.ensureDir(io, tmp_dir);

    var st = MockState{ .io = io };
    var shared = engine_plugin.SharedEngine{
        .plugin = .{
            .lib = undefined,
            .abi_version_fn = testEngineAbiVersion,
            .version_fn = MockState.versionFn,
            .create_fn = MockState.createFn,
            .destroy_fn = MockState.destroyFn,
            .generate_fn = MockState.generateFn,
            .free_result_fn = MockState.freeResultFn,
            .cancel_fn = MockState.cancelFn,
            .session_end_fn = MockState.sessionEndFn,
        },
        .handle = @ptrCast(&st),
    };

    const DeltaTracker = struct {
        text_deltas: usize = 0,
        reasoning_deltas: usize = 0,

        fn onEv(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            if (ev.kind == .stream_text_delta) self.text_deltas += 1;
            if (ev.kind == .stream_reasoning_delta) self.reasoning_deltas += 1;
        }
    };
    var dtrack = DeltaTracker{};

    var outcome = try runSession(alloc, io, .{
        .session_dir = tmp_dir,
        .home_dir = tmp_dir,
        .message = "use engine",
        .persist_mode_override = .ephemeral,
        .shell_mode_override = .fast,
        .shared_engine = &shared,
        .sink = .{ .ctx = @ptrCast(&dtrack), .func = DeltaTracker.onEv },
    });
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
    try std.testing.expectEqualStrings("engine done ok", outcome.summary);
    try std.testing.expectEqual(@as(u64, 1), outcome.meta.bash_calls);
    try std.testing.expectEqual(@as(usize, 2), st.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), st.frees.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), dtrack.text_deltas);
    try std.testing.expectEqual(@as(usize, 1), dtrack.reasoning_deltas);
    try std.testing.expectEqual(@as(usize, 1), st.session_end_calls.load(.acquire));

    st.block_for_cancel = true;
    st.last_cancel_req_id.store(0, .release);
    var ctrl = RunControl.init(alloc, io);
    defer ctrl.deinit();

    const Canceller = struct {
        st: *MockState,
        ctrl: *RunControl,
        timed_out: bool = false,

        fn run(ctx: *@This()) void {
            ctx.st.entered.waitTimeout(ctx.st.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
                ctx.timed_out = true;
                return;
            };
            ctx.ctrl.cancel();
        }
    };
    var cctx = Canceller{ .st = &st, .ctrl = &ctrl };
    var cancel_outcome = blk: {
        var cancel_future = try io.concurrent(Canceller.run, .{&cctx});
        defer cancel_future.await(io);
        break :blk try runSession(alloc, io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .message = "cancel me",
            .persist_mode_override = .ephemeral,
            .shared_engine = &shared,
            .control = &ctrl,
        });
    };
    defer cancel_outcome.deinit(alloc);
    if (cctx.timed_out or st.timed_out) return error.TestTimeout;
    try std.testing.expect(st.cancel_called.isSet());
    try std.testing.expect(st.last_cancel_req_id.load(.acquire) > 0);
    try std.testing.expectEqual(harness.SessionStatus.interrupted, cancel_outcome.status);
    try std.testing.expect(ctrl.active_engine == null);
    try std.testing.expectEqual(@as(u64, 0), ctrl.active_engine_request_id);
    try std.testing.expectEqual(@as(usize, 2), st.session_end_calls.load(.acquire));

    {
        const Neg2Engine = struct {
            calls: std.atomic.Value(usize) = .init(0),
            fn generateFn(
                h: engine_plugin.HzEngineHandle,
                params: *const engine_plugin.GenerateParams,
                out: *engine_plugin.GenerateResult,
            ) callconv(.c) c_int {
                const self: *@This() = @ptrCast(@alignCast(h));
                _ = self.calls.fetchAdd(1, .acq_rel);
                if (params.on_token) |cb| {
                    // C plugin may pass NULL text_ptr with len 0; must not crash.
                    _ = cb(params.user_data, null, 0, 0);
                }
                out.status = -2;
                return -2;
            }
        };
        var n2 = Neg2Engine{};
        var n2_shared = engine_plugin.SharedEngine{
            .plugin = .{
                .lib = undefined,
                .abi_version_fn = testEngineAbiVersion,
                .version_fn = MockState.versionFn,
                .create_fn = MockState.createFn,
                .destroy_fn = MockState.destroyFn,
                .generate_fn = Neg2Engine.generateFn,
                .free_result_fn = null,
                .cancel_fn = null,
            },
            .handle = @ptrCast(&n2),
        };
        var n2_out = try runSession(alloc, io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .message = "engine cancel -2",
            .persist_mode_override = .ephemeral,
            .shared_engine = &n2_shared,
        });
        defer n2_out.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.interrupted, n2_out.status);
        try std.testing.expectEqual(@as(usize, 1), n2.calls.load(.acquire));

        const ephem_info = try allocToolOutputPath(alloc, null, .ephemeral, 1, 1);
        defer ephem_info.cleanup(alloc);
        try std.testing.expect(ephem_info.path == null);

        const durable_info = try allocToolOutputPath(alloc, tmp_dir, .durable, 1, 1);
        defer durable_info.cleanup(alloc);
        try std.testing.expect(durable_info.path != null);
        try std.testing.expect(std.mem.endsWith(u8, durable_info.path.?, "/t001_c1.txt"));

        const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{tmp_dir});
        defer alloc.free(cfg_path);
        try store.writeFileAtomicOpts(alloc, io, cfg_path, "{\"persist_mode\":\"fast\"}\n", false, false);
        var ca = std.heap.ArenaAllocator.init(alloc);
        defer ca.deinit();
        const loaded_default = try config.loadSessionConfig(ca.allocator(), io, .{
            .session_dir = tmp_dir,
        });
        try std.testing.expectEqual(store.PersistMode.fast, loaded_default.extra.persist_mode);
        const loaded_durable = try config.loadSessionConfig(ca.allocator(), io, .{
            .session_dir = tmp_dir,
            .persist_mode_override = .durable,
        });
        try std.testing.expectEqual(store.PersistMode.durable, loaded_durable.extra.persist_mode);
    }
}

test "EnginePlugin zero-reparse reads BuiltRequest directly and surfaces GenerateResult token counts when usage is omitted or zero" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    {
        var sess = try harness.Session.init(alloc, .{
            .provider = pmod.defaultEnabledProvider(),
            .model = "gpt-6-astra",
            .max_output_tokens = 2048,
        }, 1000);
        defer sess.deinit();

        var br_arena = std.heap.ArenaAllocator.init(alloc);
        var frame_obj: json_util.ObjectMap = .empty;
        try json_util.putInt(br_arena.allocator(), &frame_obj, "max_tokens", 1024);
        try json_util.putFloat(br_arena.allocator(), &frame_obj, "temperature", 0.35);

        const wire_items = [_][]const u8{
            "{\"role\":\"user\",\"content\":\"hello\"}",
            "{\"role\":\"assistant\",\"content\":\"hi\"}",
        };
        const wire_digests = [_][32]u8{
            json_util.sha256Bytes(wire_items[0]),
            json_util.sha256Bytes(wire_items[1]),
        };
        var br = pmod.BuiltRequest{
            .arena = br_arena,
            .url = "",
            .headers = &.{},
            .body_json = "<<<INVALID JSON MUST NOT BE PARSED ON HOT PATH>>>",
            .trace_body = .null,
            .trace_frame = .{ .object = frame_obj },
            .wire_items = &wire_items,
            .wire_digests = &wire_digests,
            .stable_prefix_count = 1,
            .tools_json = "[{\"type\":\"function\",\"function\":{\"name\":\"bash\"}}]",
            .system_prompt = "direct-system-prompt-zero-reparse",
            .trace_key = "messages",
            .cache_points = &.{},
            .wire_message_count = 2,
            .stream = false,
        };
        defer br.deinit();

        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const extracted = try transports.extractEngineParams(scratch.allocator(), &sess, &br, br.body_json);
        try std.testing.expectEqualStrings(sess.cfg.session_id, extracted.session_id);
        try std.testing.expectEqualStrings("direct-system-prompt-zero-reparse", extracted.prompt);
        try std.testing.expectEqualSlices(u8, &json_util.sha256Bytes("direct-system-prompt-zero-reparse"), &extracted.prompt_sha256);
        try std.testing.expectEqual(@as(usize, 2), extracted.items.len);
        try std.testing.expectEqual(@as(usize, 1), extracted.stable_prefix_count);
        try std.testing.expectEqualStrings(wire_items[0], extracted.items[0].json_ptr[0..extracted.items[0].json_len]);
        try std.testing.expectEqualSlices(u8, &wire_digests[0], &extracted.items[0].sha256);
        try std.testing.expectEqualStrings(wire_items[1], extracted.items[1].json_ptr[0..extracted.items[1].json_len]);
        try std.testing.expectEqualSlices(u8, &wire_digests[1], &extracted.items[1].sha256);
        try std.testing.expectEqualStrings("[{\"type\":\"function\",\"function\":{\"name\":\"bash\"}}]", extracted.tools_json);
        try std.testing.expectEqual(@as(u32, 1024), extracted.max_tokens);
        try std.testing.expectApproxEqAbs(@as(f32, 0.35), extracted.temperature, 1e-5);

        const fallback_body = "{\"instructions\":\"fb-sys\",\"input\":[{\"role\":\"user\",\"content\":\"fb\"}],\"tools\":[{\"name\":\"bash\"}],\"max_output_tokens\":512,\"temperature\":0.2}";
        var br_fb = pmod.BuiltRequest{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .url = "",
            .headers = &.{},
            .body_json = fallback_body,
            .trace_body = .null,
            .wire_items = &.{},
            .wire_digests = &.{},
            .stable_prefix_count = 0,
            .tools_json = null,
            .system_prompt = "",
            .trace_key = "input",
            .cache_points = &.{},
            .wire_message_count = 1,
            .stream = false,
        };
        defer br_fb.deinit();
        const fb = try transports.extractEngineParams(scratch.allocator(), &sess, &br_fb, fallback_body);
        try std.testing.expectEqualStrings("fb-sys", fb.prompt);
        try std.testing.expectEqual(@as(usize, 1), fb.items.len);
        try std.testing.expectEqual(@as(usize, 0), fb.stable_prefix_count);
        try std.testing.expectEqualStrings("{\"role\":\"user\",\"content\":\"fb\"}", fb.items[0].json_ptr[0..fb.items[0].json_len]);
        try std.testing.expectEqualSlices(u8, &json_util.sha256Bytes("{\"role\":\"user\",\"content\":\"fb\"}"), &fb.items[0].sha256);
        try std.testing.expectEqualStrings("[{\"name\":\"bash\"}]", fb.tools_json);
        try std.testing.expectEqual(@as(u32, 512), fb.max_tokens);
        try std.testing.expectApproxEqAbs(@as(f32, 0.2), fb.temperature, 1e-5);
    }

    {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const raw_ant = "{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\"}";
        const patched_ant = try transports.patchEngineResponseUsage(scratch.allocator(), .anthropic, raw_ant, .{
            .status = 0,
            .prompt_tokens = 1000,
            .cached_tokens = 400,
            .output_tokens = 55,
            .response_json_ptr = null,
            .response_json_len = 0,
        });
        var parsed = try json_util.parse(alloc, patched_ant);
        defer parsed.deinit();
        const u = parsed.value.object.get("usage").?;
        try std.testing.expectEqual(@as(?i64, 600), json_util.getInt(u, "input_tokens"));
        try std.testing.expectEqual(@as(?i64, 400), json_util.getInt(u, "cache_read_input_tokens"));
        try std.testing.expectEqual(@as(?i64, 55), json_util.getInt(u, "output_tokens"));
    }

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-eng-usage-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try store.ensureDir(io, tmp_dir);

    if (comptime build_options.enable_responses) {
        const NoUsageRespEngine = struct {
            params_ok: std.atomic.Value(bool) = .init(false),

            fn versionFn() callconv(.c) [*:0]const u8 {
                return "no-usage-resp-1.0";
            }
            fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
                return null;
            }
            fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
            fn generateFn(
                h: engine_plugin.HzEngineHandle,
                params: *const engine_plugin.GenerateParams,
                out: *engine_plugin.GenerateResult,
            ) callconv(.c) c_int {
                const self: *@This() = @ptrCast(@alignCast(h));
                const prompt = params.prompt_ptr[0..params.prompt_len];
                const items: []const engine_plugin.WireItem = if (params.item_count > 0)
                    params.items_ptr.?[0..params.item_count]
                else
                    &.{};
                const tools = params.tools_json_ptr[0..params.tools_json_len];
                var found_msg = false;
                var digests_ok = true;
                for (items) |it| {
                    const s = it.json_ptr[0..it.json_len];
                    if (!std.mem.eql(u8, &it.sha256, &json_util.sha256Bytes(s))) digests_ok = false;
                    if (std.mem.indexOf(u8, s, "measure responses tokens") != null) found_msg = true;
                }
                if (params.session_id_len > 0 and
                    std.mem.eql(u8, &params.prompt_sha256, &json_util.sha256Bytes(prompt)) and
                    std.mem.indexOf(u8, prompt, "coding agent") != null and
                    items.len > 0 and found_msg and digests_ok and
                    tools.len >= 2 and tools[0] == '[' and std.mem.indexOf(u8, tools, "bash") != null)
                {
                    self.params_ok.store(true, .release);
                }
                const resp =
                    "{\"id\":\"eng_nou_1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"responses tokens ok\"}]}]}";
                out.status = 0;
                out.prompt_tokens = 1234;
                out.cached_tokens = 400;
                out.output_tokens = 89;
                out.response_json_ptr = resp.ptr;
                out.response_json_len = resp.len;
                return 0;
            }
        };

        var st = NoUsageRespEngine{};
        var shared = engine_plugin.SharedEngine{
            .plugin = .{
                .lib = undefined,
                .abi_version_fn = testEngineAbiVersion,
                .version_fn = NoUsageRespEngine.versionFn,
                .create_fn = NoUsageRespEngine.createFn,
                .destroy_fn = NoUsageRespEngine.destroyFn,
                .generate_fn = NoUsageRespEngine.generateFn,
                .free_result_fn = null,
                .cancel_fn = null,
            },
            .handle = @ptrCast(&st),
        };

        var outcome = try runSession(alloc, io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .message = "measure responses tokens",
            .provider_override = .openai_responses,
            .persist_mode_override = .ephemeral,
            .shared_engine = &shared,
        });
        defer outcome.deinit(alloc);

        try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
        try std.testing.expectEqualStrings("responses tokens ok", outcome.summary);
        try std.testing.expect(st.params_ok.load(.acquire));
        try std.testing.expectEqual(@as(u64, 1234), outcome.meta.input_tokens);
        try std.testing.expectEqual(@as(u64, 400), outcome.meta.cached_tokens);
        try std.testing.expectEqual(@as(u64, 89), outcome.meta.output_tokens);
        try std.testing.expectEqual(@as(u64, 1234), outcome.meta.last_context_tokens);
    }

    if (comptime build_options.enable_chat) {
        const ZeroUsageChatEngine = struct {
            fn versionFn() callconv(.c) [*:0]const u8 {
                return "zero-usage-chat-1.0";
            }
            fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
                return null;
            }
            fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
            fn generateFn(
                _: engine_plugin.HzEngineHandle,
                _: *const engine_plugin.GenerateParams,
                out: *engine_plugin.GenerateResult,
            ) callconv(.c) c_int {
                const resp =
                    "{\"id\":\"eng_chat_1\",\"object\":\"chat.completion\"," ++
                    "\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"chat tokens ok\"},\"finish_reason\":\"stop\"}]," ++
                    "\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0,\"total_tokens\":0}}";
                out.status = 0;
                out.prompt_tokens = 2500;
                out.cached_tokens = 1500;
                out.output_tokens = 120;
                out.response_json_ptr = resp.ptr;
                out.response_json_len = resp.len;
                return 0;
            }
        };

        var dummy: u8 = 0;
        var shared = engine_plugin.SharedEngine{
            .plugin = .{
                .lib = undefined,
                .abi_version_fn = testEngineAbiVersion,
                .version_fn = ZeroUsageChatEngine.versionFn,
                .create_fn = ZeroUsageChatEngine.createFn,
                .destroy_fn = ZeroUsageChatEngine.destroyFn,
                .generate_fn = ZeroUsageChatEngine.generateFn,
                .free_result_fn = null,
                .cancel_fn = null,
            },
            .handle = @ptrCast(&dummy),
        };

        var outcome = try runSession(alloc, io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .message = "measure chat tokens",
            .provider_override = .openai_chat,
            .persist_mode_override = .ephemeral,
            .shared_engine = &shared,
        });
        defer outcome.deinit(alloc);

        try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
        try std.testing.expectEqualStrings("chat tokens ok", outcome.summary);
        try std.testing.expectEqual(@as(u64, 2500), outcome.meta.input_tokens);
        try std.testing.expectEqual(@as(u64, 1500), outcome.meta.cached_tokens);
        try std.testing.expectEqual(@as(u64, 120), outcome.meta.output_tokens);
        try std.testing.expectEqual(@as(u64, 2500), outcome.meta.last_context_tokens);
    }
}

test "runSession enforces NetworkDisabled without EnginePlugin in no-net build" {
    if (comptime build_options.enable_net) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-nonet-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try store.ensureDir(io, tmp_dir);

    try std.testing.expectError(error.NetworkDisabled, runSession(alloc, io, .{
        .session_dir = tmp_dir,
        .home_dir = tmp_dir,
        .message = "should fail cleanly without engine plugin",
        .persist_mode_override = .ephemeral,
    }));
}

test "applyConfigFile delegates core SessionConfig fields and safely bounds integer and float fields" {
    const alloc = std.testing.allocator;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    {
        var parsed = try json_util.parse(
            alloc,
            "{\"bash_timeout_s\":9223372036854775807,\"parallel_tools\":999999,\"tool_output_max_chars\":9223372036854775807,\"request_max_retries\":9223372036854775807,\"stream_max_retries\":9223372036854775807}",
        );
        defer parsed.deinit();

        var cfg = harness.SessionConfig{};
        const default_timeout = cfg.bash_timeout_s;
        var env_policy: ?core.prompt.EnvPolicy = null;
        var extra = config.RunnerConfigExtra{};
        try config.applyConfigFile(aa, &cfg, &env_policy, &extra, parsed.value);

        try std.testing.expectEqual(default_timeout, cfg.bash_timeout_s);
        try std.testing.expectEqual(MAX_PARALLEL_TOOLS, extra.parallel_tools);
        const expected_max_chars: usize = if (@as(u64, std.math.maxInt(i64)) <= std.math.maxInt(usize))
            @intCast(std.math.maxInt(i64))
        else
            (harness.SessionConfig{}).tool_output_max_chars;
        try std.testing.expectEqual(expected_max_chars, cfg.tool_output_max_chars);
        try std.testing.expectEqual(std.math.maxInt(u32), cfg.request_max_retries);
        try std.testing.expectEqual(std.math.maxInt(u32), cfg.stream_max_retries);
    }

    {
        var parsed = try json_util.parse(
            alloc,
            "{\"bash_timeout_s\":-10,\"parallel_tools\":-5,\"tool_output_max_chars\":-1,\"request_max_retries\":-3,\"stream_max_retries\":-7}",
        );
        defer parsed.deinit();

        var cfg = harness.SessionConfig{};
        const orig_timeout = cfg.bash_timeout_s;
        const orig_max_chars = cfg.tool_output_max_chars;
        const orig_req_retries = cfg.request_max_retries;
        const orig_stream_retries = cfg.stream_max_retries;
        var env_policy: ?core.prompt.EnvPolicy = null;
        var extra = config.RunnerConfigExtra{};
        try config.applyConfigFile(aa, &cfg, &env_policy, &extra, parsed.value);

        try std.testing.expectEqual(orig_timeout, cfg.bash_timeout_s);
        try std.testing.expectEqual(@as(u8, 1), extra.parallel_tools);
        try std.testing.expectEqual(orig_max_chars, cfg.tool_output_max_chars);
        try std.testing.expectEqual(orig_req_retries, cfg.request_max_retries);
        try std.testing.expectEqual(orig_stream_retries, cfg.stream_max_retries);
    }

    {
        var parsed_zero = try json_util.parse(alloc, "{\"max_cost_usd\":0.0}");
        defer parsed_zero.deinit();
        var cfg = harness.SessionConfig{};
        var env_policy: ?core.prompt.EnvPolicy = null;
        var extra = config.RunnerConfigExtra{};
        try config.applyConfigFile(aa, &cfg, &env_policy, &extra, parsed_zero.value);
        try std.testing.expect(cfg.max_cost_usd == null);

        var parsed_neg = try json_util.parse(alloc, "{\"max_cost_usd\":-3.5}");
        defer parsed_neg.deinit();
        try config.applyConfigFile(aa, &cfg, &env_policy, &extra, parsed_neg.value);
        try std.testing.expect(cfg.max_cost_usd == null);

        var nan_obj: json_util.ObjectMap = .empty;
        try json_util.putFloat(aa, &nan_obj, "max_cost_usd", std.math.nan(f64));
        try config.applyConfigFile(aa, &cfg, &env_policy, &extra, .{ .object = nan_obj });
        try std.testing.expect(cfg.max_cost_usd == null);

        var inf_obj: json_util.ObjectMap = .empty;
        try json_util.putFloat(aa, &inf_obj, "max_cost_usd", std.math.inf(f64));
        try config.applyConfigFile(aa, &cfg, &env_policy, &extra, .{ .object = inf_obj });
        try std.testing.expect(cfg.max_cost_usd == null);

        var parsed_ok = try json_util.parse(alloc, "{\"max_cost_usd\":4.25}");
        defer parsed_ok.deinit();
        try config.applyConfigFile(aa, &cfg, &env_policy, &extra, parsed_ok.value);
        try std.testing.expectApproxEqAbs(@as(f64, 4.25), cfg.max_cost_usd.?, 1e-9);
    }

    {
        var parsed = try json_util.parse(
            alloc,
            "{\"pricing\":{\"input\":2.0,\"cached_input\":0.2,\"output\":10.0},\"send_reasoning\":false,\"mid_turn_steering\":true,\"ws_mode\":false,\"ephemeral\":true}",
        );
        defer parsed.deinit();
        var cfg = harness.SessionConfig{};
        var env_policy: ?core.prompt.EnvPolicy = null;
        var extra = config.RunnerConfigExtra{};
        try config.applyConfigFile(aa, &cfg, &env_policy, &extra, parsed.value);

        try std.testing.expectEqual(pmod.SendReasoningMode.off, cfg.send_reasoning);
        try std.testing.expectEqual(pmod.MidTurnSteering.on, cfg.mid_turn_steering);
        try std.testing.expectEqual(harness.WsMode.off, cfg.ws_mode);
        try std.testing.expectEqual(store.PersistMode.ephemeral, extra.persist_mode);
        const pr = cfg.pricing_override.?;
        try std.testing.expectApproxEqAbs(@as(f64, 2.0e-6), pr.standard.input, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 0.2e-6), pr.standard.cached_input, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 10.0e-6), pr.standard.output, 1e-12);
    }
}

test "loadSessionConfig resolves compaction.model_overrides after model_override, applies budget/runtime overrides, and rehydrates journal paths" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-cfg-order-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try store.ensureDir(io, tmp_dir);

    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{tmp_dir});
    defer alloc.free(cfg_path);
    try store.writeFileAtomicOpts(
        alloc,
        io,
        cfg_path,
        "{\"provider\":\"openai-chat\",\"api_base\":\"https://api.cerebras.ai/v1\",\"model\":\"model-a\",\"raw_output\":true," ++
            "\"compaction\":{\"mode\":\"auto\",\"model_overrides\":{\"openai-chat/qwen-3.8-27b\":{\"mode\":\"mask_only\",\"threshold_tokens\":50000}}}}\n",
        false,
        false,
    );

    {
        var ca = std.heap.ArenaAllocator.init(alloc);
        defer ca.deinit();
        const loaded = try config.loadSessionConfig(ca.allocator(), io, .{
            .session_dir = tmp_dir,
            .model_override = "qwen-3.8-27b",
            .max_turns_override = 25,
            .max_cost_override = 2.5,
            .bash_timeout_override = 45,
        });
        try std.testing.expectEqual(core.compaction.CompactionMode.mask_only, loaded.scfg.compaction.mode);
        try std.testing.expect(loaded.scfg.compaction.enabled);
        try std.testing.expectEqual(@as(?u64, 50_000), loaded.scfg.compaction.threshold_tokens);
        try std.testing.expectEqual(@as(?u64, 131_072), loaded.scfg.context_window);
        try std.testing.expectEqual(@as(?u64, 25), loaded.scfg.max_turns);
        try std.testing.expect(loaded.scfg.max_turns_explicit);
        try std.testing.expectApproxEqAbs(@as(f64, 2.5), loaded.scfg.max_cost_usd.?, 1e-9);
        try std.testing.expectEqual(@as(u32, 45), loaded.scfg.bash_timeout_s);
        try std.testing.expect(loaded.scfg.raw_output);
        try std.testing.expect(!loaded.scfg.ephemeral);
        try std.testing.expect(loaded.scfg.log_dir != null);
        try std.testing.expect(std.mem.endsWith(u8, loaded.scfg.log_dir.?, "/log"));
    }

    {
        var ca = std.heap.ArenaAllocator.init(alloc);
        defer ca.deinit();
        const loaded = try config.loadSessionConfig(ca.allocator(), io, .{
            .session_dir = tmp_dir,
            .model_override = "qwen-3.8-27b",
            .compaction_mode_override = .off,
            .compaction_threshold_override = 33_333,
            .context_window_override = 65_536,
            .persist_mode_override = .ephemeral,
            .raw_output_override = false,
        });
        try std.testing.expectEqual(core.compaction.CompactionMode.off, loaded.scfg.compaction.mode);
        try std.testing.expect(!loaded.scfg.compaction.enabled);
        try std.testing.expectEqual(@as(?u64, 33_333), loaded.scfg.compaction.threshold_tokens);
        try std.testing.expectEqual(@as(?u64, 65_536), loaded.scfg.context_window);
        try std.testing.expect(loaded.scfg.ephemeral);
        try std.testing.expect(loaded.scfg.log_dir == null);
        try std.testing.expect(!loaded.scfg.raw_output);
        try std.testing.expect(!loaded.scfg.max_turns_explicit);
    }

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try std.testing.expectEqual(@as(u32, 0), config.resolveCurrentDepth(&env));
    try env.put("HANDZ_DEPTH", "2");
    try std.testing.expectEqual(@as(u32, 2), config.resolveCurrentDepth(&env));
    try env.put("HANDZ_DEPTH", "bad");
    try std.testing.expectEqual(std.math.maxInt(u32), config.resolveCurrentDepth(&env));
    try env.put("HANDZ_DEPTH", "99999999999999999999");
    try std.testing.expectEqual(std.math.maxInt(u32), config.resolveCurrentDepth(&env));
    try env.put("HANDZ_DEPTH", "-1");
    try std.testing.expectEqual(std.math.maxInt(u32), config.resolveCurrentDepth(&env));

    const jpath = try std.fmt.allocPrint(alloc, "{s}/log/journal.jsonl", .{tmp_dir});
    defer alloc.free(jpath);
    var journal_buf: std.ArrayList(u8) = .empty;
    defer journal_buf.deinit(alloc);
    try journal_buf.appendSlice(alloc, "{not valid json}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":1.0,\"turn\":1,\"kind\":\"user\",\"text\":\"hi\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":2.0,\"turn\":1,\"kind\":\"tool_result\",\"call_id\":\"c_rehyd_1\",\"output\":\"/tmp/out1.txt\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":3.0,\"turn\":1,\"kind\":\"tool_result\",\"output\":\"/tmp/no_cid.txt\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":4.0,\"kind\":\"user\",\"text\":\"");
    try journal_buf.appendNTimes(alloc, 'A', 20 * 1024);
    try journal_buf.appendSlice(alloc, "\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":5.0,\"turn\":2,\"kind\":\"tool_result\",\"call_id\":\"c_rehyd_2\",\"output\":\"/tmp/out2.txt\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":6.0,\"kind\":\"tool_result\",\"call_id\":\"c_too_big\",\"output\":\"/tmp/skip.txt\",\"blob\":\"");
    try journal_buf.appendNTimes(alloc, 'B', config.REHYDRATE_MAX_LINE_BYTES + 128);
    try journal_buf.appendSlice(alloc, "\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":7.0,\"turn\":3,\"kind\":\"tool_result\",\"call_id\":\"c_rehyd_3\",\"output\":\"/tmp/out3.txt\"}");
    try store.writeFileAtomicOpts(alloc, io, jpath, journal_buf.items, false, false);

    var sess = try harness.Session.init(alloc, .{
        .provider = pmod.defaultEnabledProvider(),
        .model = "gpt-6-astra",
    }, 1000);
    defer sess.deinit();
    try config.rehydrateToolOutputPaths(alloc, io, tmp_dir, &sess);
    try std.testing.expectEqualStrings("/tmp/out1.txt", sess.tool_output_paths.get("c_rehyd_1").?);
    try std.testing.expectEqualStrings("/tmp/out2.txt", sess.tool_output_paths.get("c_rehyd_2").?);
    try std.testing.expect(sess.tool_output_paths.get("c_too_big") == null);
    try std.testing.expectEqualStrings("/tmp/out3.txt", sess.tool_output_paths.get("c_rehyd_3").?);

    {
        var meta_arena = std.heap.ArenaAllocator.init(alloc);
        defer meta_arena.deinit();
        const ma = meta_arena.allocator();

        var huge_meta: json_util.ObjectMap = .empty;
        try json_util.putFloat(ma, &huge_meta, "t0", 1e30);
        sess.meta.t0_ms = 12345;
        _ = try config.loadPriorState(alloc, io, tmp_dir, .{ .object = huge_meta }, &sess, null);
        try std.testing.expectEqual(@as(i64, 12345), sess.meta.t0_ms);

        var nan_meta: json_util.ObjectMap = .empty;
        try json_util.putFloat(ma, &nan_meta, "t0", std.math.nan(f64));
        _ = try config.loadPriorState(alloc, io, tmp_dir, .{ .object = nan_meta }, &sess, null);
        try std.testing.expectEqual(@as(i64, 12345), sess.meta.t0_ms);

        var ok_meta: json_util.ObjectMap = .empty;
        try json_util.putFloat(ma, &ok_meta, "t0", 1700000.5);
        _ = try config.loadPriorState(alloc, io, tmp_dir, .{ .object = ok_meta }, &sess, null);
        try std.testing.expectEqual(@as(i64, 1_700_000_500), sess.meta.t0_ms);
    }
}

test "checkTranscriptEditWithTrust skips immediate post-persist read-back and still catches external edits" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-trust-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var dirs = try config.ensureSessionDirs(alloc, io, tmp_dir);
    defer dirs.deinit(alloc);
    const tr_path = try std.fmt.allocPrint(alloc, "{s}/transcript.json", .{tmp_dir});
    defer alloc.free(tr_path);
    const lg_path = try std.fmt.allocPrint(alloc, "{s}/.state/transcript.last_good.json", .{tmp_dir});
    defer alloc.free(lg_path);

    var sess = try harness.Session.init(alloc, .{
        .provider = pmod.defaultEnabledProvider(),
        .model = "gpt-6-astra",
        .transcript_path = tr_path,
    }, 1000);
    defer sess.deinit();

    var p1 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"turn1\"}]}");
    defer p1.deinit();
    try sess.transcript.appendClone(p1.value);

    var persist_state = PersistState.initFromTranscript(&sess.transcript);
    var stat_cache: TranscriptStatCache = .{};

    try config.persistSessionFiles(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .persist_state = &persist_state,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = false,
        .persist_mode = .durable,
        .is_final = false,
        .stat_cache = &stat_cache,
    });
    try std.testing.expect(store.fileExists(io, lg_path));

    sess.phase = .before_call_check_edit;
    const hit_fast = try config.checkTranscriptEditWithTrust(alloc, io, tr_path, &sess, .durable, &stat_cache, true);
    try std.testing.expect(hit_fast);
    try std.testing.expectEqual(@as(u64, 0), sess.meta.transcript_edits);

    try Io.Dir.deleteFileAbsolute(io, lg_path);
    var p2 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"mid\"}]}");
    defer p2.deinit();
    try sess.transcript.appendClone(p2.value);
    try config.persistSessionFiles(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .persist_state = &persist_state,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = false,
        .persist_mode = .durable,
        .is_final = false,
        .stat_cache = &stat_cache,
    });
    try std.testing.expect(!store.fileExists(io, lg_path));

    const edited = "{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"externally edited\"}]}]}\n";
    try store.writeFileAtomicOpts(alloc, io, tr_path, edited, false, false);
    sess.phase = .before_call_check_edit;
    const hit_after_edit = try config.checkTranscriptEditWithTrust(alloc, io, tr_path, &sess, .durable, &stat_cache, true);
    try std.testing.expect(!hit_after_edit);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.transcript_edits);
    try std.testing.expectEqual(@as(usize, 1), sess.transcript.items.items.len);

    sess.transcript.edited_pending = false;
    try config.persistSessionFiles(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .persist_state = &persist_state,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = false,
        .persist_mode = .durable,
        .is_final = true,
        .stat_cache = &stat_cache,
    });
    try std.testing.expect(store.fileExists(io, lg_path));
}

test "WarmSession reuses HTTP keep-alive socket, PersistentShell state, and log handles across 2 runSession turns" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-warm-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_root});
    defer alloc.free(work_dir);
    try store.ensureDir(io, session_dir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, work_dir);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const cfg_json = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"persistent\",\"workdir\":\"{s}\"}}",
        .{ port, work_dir },
    );
    defer alloc.free(cfg_json);
    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(cfg_path);
    try store.writeFileAtomicOpts(alloc, io, cfg_path, cfg_json, false, false);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        accept_count: std.atomic.Value(usize) = .init(0),
        saw_warm_var: std.atomic.Value(bool) = .init(false),

        fn writeKeepAliveJson(w: *Io.Writer, body: []const u8) !void {
            try w.print(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: keep-alive\r\n\r\n{s}",
                .{ body.len, body },
            );
            try w.flush();
        }

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            _ = ctx.accept_count.fetchAdd(1, .acq_rel);

            var rbuf: [8192]u8 = undefined;
            var wbuf: [8192]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            {
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                const resp =
                    "{\"id\":\"r1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"function_call\",\"call_id\":\"w_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"WARM_SHELL_TOKEN=alive_across_turns\\\"}\"}]," ++
                    "\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}";
                try writeKeepAliveJson(&sw.interface, resp);
            }
            {
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                const resp =
                    "{\"id\":\"r2\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"turn1_done\"}]}]," ++
                    "\"usage\":{\"input_tokens\":12,\"output_tokens\":4}}";
                try writeKeepAliveJson(&sw.interface, resp);
            }
            {
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                const resp =
                    "{\"id\":\"r3\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"function_call\",\"call_id\":\"w_2\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo GOT=$WARM_SHELL_TOKEN\\\"}\"}]," ++
                    "\"usage\":{\"input_tokens\":14,\"output_tokens\":4}}";
                try writeKeepAliveJson(&sw.interface, resp);
            }
            {
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                if (std.mem.indexOf(u8, req.body, "GOT=alive_across_turns") != null) {
                    ctx.saw_warm_var.store(true, .release);
                }
                const resp =
                    "{\"id\":\"r4\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"turn2_done\"}]}]," ++
                    "\"usage\":{\"input_tokens\":16,\"output_tokens\":4}}";
                try writeKeepAliveJson(&sw.interface, resp);
            }
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    var warm = try WarmSession.init(alloc, io, null, session_dir);
    defer warm.deinit();

    {
        var out1 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = home_dir,
            .message = "first user turn",
            .interactive = true,
            .warm = &warm,
        });
        defer out1.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, out1.status);
        try std.testing.expectEqualStrings("turn1_done", out1.summary);
        try std.testing.expect(warm.persistent_shell != null);
        try std.testing.expect(warm.persistent_shell.?.pid != null);
        try std.testing.expect(warm.log_handles.journal.file != null);
        try std.testing.expect(warm.cached_session != null);
        try std.testing.expectEqual(@as(u64, 0), warm.cached_session.?.reuse_count);
    }
    const shell_pid_turn1 = warm.persistent_shell.?.pid.?;

    {
        var out2 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = home_dir,
            .message = "second user turn",
            .interactive = true,
            .warm = &warm,
        });
        defer out2.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, out2.status);
        try std.testing.expectEqualStrings("turn2_done", out2.summary);
        try std.testing.expectEqual(shell_pid_turn1, warm.persistent_shell.?.pid.?);
        try std.testing.expect(warm.cached_session != null);
        try std.testing.expectEqual(@as(u64, 1), warm.cached_session.?.reuse_count);
    }

    try srv_future.await(io);
    try std.testing.expectEqual(@as(usize, 1), sctx.accept_count.load(.acquire));
    try std.testing.expect(sctx.saw_warm_var.load(.acquire));

    warm.touch(io);
    try std.testing.expect(!warm.isIdleExpired(io, 60_000));
    try std.testing.expect(warm.isIdleExpired(io, 0));
    warm.resetForConfigChange();
    try std.testing.expect(warm.cached_session == null);
    try std.testing.expect(warm.persistent_shell == null);
    try std.testing.expect(warm.log_handles.journal.file == null);
}

test "runner guards against custom tools (even named 'bash') and skips PersistentShell init" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-custom-tools-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_root});
    defer alloc.free(work_dir);
    try store.ensureDir(io, session_dir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, work_dir);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const cfg_json = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\"," ++
            "\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"persistent\"," ++
            "\"parallel_tools\":4,\"workdir\":\"{s}\"," ++
            "\"tools\":[{{\"name\":\"bash\",\"description\":\"custom non-shell bash\"}}," ++
            "{{\"name\":\"get_weather\",\"description\":\"fetch weather\"}}]}}",
        .{ port, work_dir },
    );
    defer alloc.free(cfg_json);
    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(cfg_path);
    try store.writeFileAtomicOpts(alloc, io, cfg_path, cfg_json, false, false);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        saw_bash_guard: std.atomic.Value(bool) = .init(false),
        saw_weather_guard: std.atomic.Value(bool) = .init(false),

        fn writeJson(w: *Io.Writer, body: []const u8) !void {
            try w.print(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ body.len, body },
            );
            try w.flush();
        }

        fn run(ctx: *@This()) !void {
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                const resp =
                    "{\"id\":\"r1\",\"status\":\"completed\"," ++
                    "\"output\":[" ++
                    "{\"type\":\"function_call\",\"call_id\":\"c_custom_bash\",\"name\":\"bash\",\"arguments\":\"{\\\"query\\\":\\\"noop\\\"}\"}," ++
                    "{\"type\":\"function_call\",\"call_id\":\"c_weather\",\"name\":\"get_weather\",\"arguments\":\"{\\\"city\\\":\\\"Paris\\\"}\"}" ++
                    "],\"usage\":{\"input_tokens\":10,\"output_tokens\":8}}";
                try writeJson(&sw.interface, resp);
            }
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [8192]u8 = undefined;
                var wbuf: [8192]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequest(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(req.head);
                defer ctx.alloc.free(req.body);
                if (std.mem.indexOf(u8, req.body, "bash: custom tools are not supported") != null and
                    std.mem.indexOf(u8, req.body, "[exit ") == null)
                {
                    ctx.saw_bash_guard.store(true, .release);
                }
                if (std.mem.indexOf(u8, req.body, "get_weather: custom tools are not supported") != null) {
                    ctx.saw_weather_guard.store(true, .release);
                }
                const resp =
                    "{\"id\":\"r2\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"guarded ok\"}]}]," ++
                    "\"usage\":{\"input_tokens\":20,\"output_tokens\":4}}";
                try writeJson(&sw.interface, resp);
            }
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    var warm = try WarmSession.init(alloc, io, null, session_dir);
    defer warm.deinit();

    var out = try runSession(alloc, io, .{
        .session_dir = session_dir,
        .home_dir = home_dir,
        .message = "try custom tools",
        .warm = &warm,
    });
    defer out.deinit(alloc);

    try srv_future.await(io);
    try std.testing.expectEqual(harness.SessionStatus.done, out.status);
    try std.testing.expectEqualStrings("guarded ok", out.summary);
    try std.testing.expect(warm.persistent_shell == null);
    try std.testing.expect(sctx.saw_bash_guard.load(.acquire));
    try std.testing.expect(sctx.saw_weather_guard.load(.acquire));
    try std.testing.expectEqual(@as(u64, 2), out.meta.tool_calls);
    try std.testing.expectEqual(@as(u64, 0), out.meta.bash_calls);
}

test "corrupt or non-object config.json fails closed instead of falling back to defaults" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-badcfg-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try store.ensureDir(io, tmp_dir);

    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{tmp_dir});
    defer alloc.free(cfg_path);

    // Missing config.json still succeeds cleanly for brand-new/uninitialized session dirs.
    {
        var ca = std.heap.ArenaAllocator.init(alloc);
        defer ca.deinit();
        const loaded = try config.loadSessionConfig(ca.allocator(), io, .{ .session_dir = tmp_dir });
        try std.testing.expect(!loaded.has_config_file);
    }

    const corrupt_cases = [_][]const u8{
        "{\"provider\":\"anthropic\",\"model\":", // truncated crash-prefix
        "not json at all",
        "[]",
        "\"just-a-string\"",
        "12345",
    };
    for (corrupt_cases) |bad| {
        try store.writeFileAtomicOpts(alloc, io, cfg_path, bad, false, false);
        var ca = std.heap.ArenaAllocator.init(alloc);
        defer ca.deinit();
        try std.testing.expectError(error.InvalidSessionConfig, config.loadSessionConfig(ca.allocator(), io, .{
            .session_dir = tmp_dir,
        }));
        try std.testing.expectError(error.InvalidSessionConfig, runSession(alloc, io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .message = "must fail closed",
        }));
    }
}

test "loadPriorState recovers wrong-shaped transcript.json from last_good, decouples from missing meta, restores compacted_pending, and fails closed when unrecoverable" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-prior-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var dirs = try config.ensureSessionDirs(alloc, io, tmp_dir);
    defer dirs.deinit(alloc);
    const tr_path = try std.fmt.allocPrint(alloc, "{s}/transcript.json", .{tmp_dir});
    defer alloc.free(tr_path);
    const lg_path = try std.fmt.allocPrint(alloc, "{s}/.state/transcript.last_good.json", .{tmp_dir});
    defer alloc.free(lg_path);

    const good_tr = "{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"recovered_good\"}]}]}\n";

    // 1. Missing meta.json still recovers valid transcript.json.
    {
        try store.writeFileAtomicOpts(alloc, io, tr_path, good_tr, false, false);
        var sess = try harness.Session.init(alloc, .{
            .provider = pmod.defaultEnabledProvider(),
            .model = "gpt-6-astra",
        }, 1000);
        defer sess.deinit();
        const resumed = try config.loadPriorState(alloc, io, tmp_dir, null, &sess, null);
        try std.testing.expect(resumed);
        try std.testing.expectEqual(@as(usize, 1), sess.transcript.items.items.len);
    }

    // 2. Wrong-shaped primary transcript.json (`{}` and `{"items":"bad"}`) recovers from valid last_good.
    try store.writeFileAtomicOpts(alloc, io, lg_path, good_tr, false, false);
    for ([_][]const u8{ "{}\n", "{\"items\":\"not_array\"}\n", "{\"items\":[123]}\n", "{\"items\":[" }) |bad_tr| {
        try store.writeFileAtomicOpts(alloc, io, tr_path, bad_tr, false, false);
        var sess = try harness.Session.init(alloc, .{
            .provider = pmod.defaultEnabledProvider(),
            .model = "gpt-6-astra",
        }, 1000);
        defer sess.deinit();
        const resumed = try config.loadPriorState(alloc, io, tmp_dir, null, &sess, null);
        try std.testing.expect(resumed);
        try std.testing.expectEqual(@as(usize, 1), sess.transcript.items.items.len);
        const s = try sess.transcript.serialize(alloc);
        defer alloc.free(s);
        try std.testing.expect(std.mem.indexOf(u8, s, "recovered_good") != null);
    }

    // 3. Restores `compacted_pending` from meta.json via `Session.restoreMetaJson`.
    {
        try store.writeFileAtomicOpts(alloc, io, tr_path, good_tr, false, false);
        var pm = try json_util.parse(alloc, "{\"turn\":4,\"compacted_pending\":true,\"transcript_edit_pending\":false}");
        defer pm.deinit();
        var sess = try harness.Session.init(alloc, .{
            .provider = pmod.defaultEnabledProvider(),
            .model = "gpt-6-astra",
        }, 1000);
        defer sess.deinit();
        _ = try config.loadPriorState(alloc, io, tmp_dir, pm.value, &sess, null);
        try std.testing.expectEqual(@as(u64, 4), sess.meta.turn);
        try std.testing.expect(sess.transcript.compacted_pending);
    }

    // 4. Both primary and last_good invalid/missing -> fail closed without overwriting transcript.json.
    store.deleteFileAuto(io, lg_path);
    try store.writeFileAtomicOpts(alloc, io, tr_path, "{}\n", false, false);
    {
        var sess = try harness.Session.init(alloc, .{
            .provider = pmod.defaultEnabledProvider(),
            .model = "gpt-6-astra",
        }, 1000);
        defer sess.deinit();
        try std.testing.expectError(error.CorruptTranscript, config.loadPriorState(alloc, io, tmp_dir, null, &sess, null));
        const untouched = try store.readFileAllocAuto(alloc, io, tr_path, 1024);
        defer alloc.free(untouched);
        try std.testing.expectEqualStrings("{}\n", untouched);
    }
}

test "loadPriorState adopts offline transcript edit mismatching meta transcript_sha as edited_pending without blessing into last_good" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-sha-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var dirs = try config.ensureSessionDirs(alloc, io, tmp_dir);
    defer dirs.deinit(alloc);
    const tr_path = try std.fmt.allocPrint(alloc, "{s}/transcript.json", .{tmp_dir});
    defer alloc.free(tr_path);
    const lg_path = try std.fmt.allocPrint(alloc, "{s}/.state/transcript.last_good.json", .{tmp_dir});
    defer alloc.free(lg_path);
    const meta_path = try std.fmt.allocPrint(alloc, "{s}/.state/meta.json", .{tmp_dir});
    defer alloc.free(meta_path);

    // Turn 1: persist clean v1 transcript, last_good, and meta.json (recording v1 SHA).
    {
        var s1 = try harness.Session.init(alloc, .{
            .provider = pmod.defaultEnabledProvider(),
            .model = "gpt-6-astra",
        }, 1000);
        defer s1.deinit();
        var p1 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"v1_baseline\"}]}");
        defer p1.deinit();
        try s1.transcript.appendClone(p1.value);
        var ps = PersistState.initFromTranscript(&s1.transcript);
        try config.persistSessionFiles(alloc, io, &s1, .{
            .session_dir = tmp_dir,
            .persist_state = &ps,
            .save_transcript = true,
            .save_last_good = true,
            .save_meta = true,
            .persist_mode = .fast,
            .is_final = true,
        });
    }

    // Offline edit to transcript.json while session is not running.
    const offline_edited = "{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"v2_offline_edit\"}]}]}\n";
    try store.writeFileAtomicOpts(alloc, io, tr_path, offline_edited, false, false);

    // Cold resume: meta.json recorded v1 SHA != v2 SHA.
    const meta_raw = try store.readFileAllocAuto(alloc, io, meta_path, 1024 * 1024);
    defer alloc.free(meta_raw);
    var meta_parsed = try json_util.parse(alloc, meta_raw);
    defer meta_parsed.deinit();

    var s2 = try harness.Session.init(alloc, .{
        .provider = pmod.defaultEnabledProvider(),
        .model = "gpt-6-astra",
    }, 2000);
    defer s2.deinit();

    var stat_cache: TranscriptStatCache = .{};
    const resumed = try config.loadPriorState(alloc, io, tmp_dir, meta_parsed.value, &s2, &stat_cache);
    try std.testing.expect(resumed);
    try std.testing.expect(s2.transcript.edited_pending);
    try std.testing.expectEqual(@as(u64, 1), s2.meta.transcript_edits);
    try std.testing.expect(s2.transcript.last_good_json != null);
    try std.testing.expect(std.mem.indexOf(u8, s2.transcript.last_good_json.?, "v1_baseline") != null);

    // Persisting while `edited_pending == true` must NOT overwrite `.state/transcript.last_good.json`.
    var ps2 = PersistState.initFromTranscript(&s2.transcript);
    try config.persistSessionFiles(alloc, io, &s2, .{
        .session_dir = tmp_dir,
        .persist_state = &ps2,
        .save_transcript = true,
        .save_last_good = true,
        .save_meta = true,
        .persist_mode = .fast,
        .is_final = true,
    });
    const lg_disk = try store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024);
    defer alloc.free(lg_disk);
    try std.testing.expect(std.mem.indexOf(u8, lg_disk, "v1_baseline") != null);
    try std.testing.expect(std.mem.indexOf(u8, lg_disk, "v2_offline_edit") == null);

    // Rollback restores v1 cleanly.
    try std.testing.expect(try s2.transcript.revertToLastGood());
    try std.testing.expect(!s2.transcript.edited_pending);
    const reverted = try s2.transcript.serialize(alloc);
    defer alloc.free(reverted);
    try std.testing.expect(std.mem.indexOf(u8, reverted, "v1_baseline") != null);
}

test "streaming loadExistingCalltrace rejects torn blob tail, propagates IO errors, and log writer guards torn tails and retains on failure" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-trace-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};

    var dirs = try config.ensureSessionDirs(alloc, io, tmp_dir);
    defer dirs.deinit(alloc);

    const h1 = json_util.sha256Hex("{\"a\":1}");
    const h2 = json_util.sha256Hex("{\"b\":2}");
    const h_torn = json_util.sha256Hex("{\"torn\":3}");
    const h_frame = json_util.sha256Hex("{\"model\":\"m\"}");

    const blobs_path = try std.fmt.allocPrint(alloc, "{s}/blobs.jsonl", .{dirs.trace_dir});
    defer alloc.free(blobs_path);
    const reqs_path = try std.fmt.allocPrint(alloc, "{s}/requests.jsonl", .{dirs.trace_dir});
    defer alloc.free(reqs_path);

    const blobs_data = try std.fmt.allocPrint(
        alloc,
        "{{\"h\":\"{s}\",\"v\":{{\"a\":1}}}}\n{{\"h\":\"{s}\",\"v\":{{\"b\":2}}}}\n{{\"h\":\"{s}\",\"v\":{{\"torn\":",
        .{ &h1, &h2, &h_torn },
    );
    defer alloc.free(blobs_data);
    try store.writeFileAtomicOpts(alloc, io, blobs_path, blobs_data, false, false);

    const reqs_data = try std.fmt.allocPrint(
        alloc,
        "{{\"n\":1,\"kind\":\"request\",\"frame\":\"{s}\",\"keep\":0,\"add\":[\"{s}\"]}}\n" ++
            "{{\"n\":2,\"kind\":\"request\",\"frame\":\"{s}\",\"keep\":1,\"add\":[\"{s}\"]}}\n",
        .{ &h_frame, &h1, &h_frame, &h2 },
    );
    defer alloc.free(reqs_data);
    try store.writeFileAtomicOpts(alloc, io, reqs_path, reqs_data, false, false);

    var sess = try harness.Session.init(alloc, .{
        .provider = pmod.defaultEnabledProvider(),
        .model = "gpt-6-astra",
    }, 1000);
    defer sess.deinit();

    try config.loadExistingCalltrace(alloc, io, dirs.trace_dir, &sess);
    try std.testing.expectEqual(@as(usize, 2), sess.trace.seen.count());
    try std.testing.expect(sess.trace.seen.contains(json_util.digestFromHex(&h1).?));
    try std.testing.expect(sess.trace.seen.contains(json_util.digestFromHex(&h2).?));
    try std.testing.expect(!sess.trace.seen.contains(json_util.digestFromHex(&h_torn).?));
    try std.testing.expectEqual(@as(u64, 2), sess.trace.n);
    try std.testing.expectEqual(@as(usize, 2), sess.trace.last.items.len);

    // Unreadable trace file (directory at blobs.jsonl) must propagate IO error instead of swallowing.
    const bad_trace_dir = try std.fmt.allocPrint(alloc, "{s}/bad_trace", .{tmp_dir});
    defer alloc.free(bad_trace_dir);
    const bad_blobs_dir = try std.fmt.allocPrint(alloc, "{s}/blobs.jsonl", .{bad_trace_dir});
    defer alloc.free(bad_blobs_dir);
    try store.ensureDir(io, bad_blobs_dir);
    try std.testing.expectError(error.IsDir, config.loadExistingCalltrace(alloc, io, bad_trace_dir, &sess));

    // Torn-tail guard inserts a leading `\n` before appending to a non-empty JSONL file without trailing `\n`.
    const jpath = try std.fmt.allocPrint(alloc, "{s}/log/journal.jsonl", .{tmp_dir});
    defer alloc.free(jpath);
    try store.writeFileAtomicOpts(alloc, io, jpath, "{\"torn\":true", false, false);
    var lh: SessionLogHandles = .{};
    defer lh.close(io);
    try sess.appendJournal(1000, "test_ev", "{\"ok\":1}");
    try config.flushEventsAndLogs(alloc, io, &sess, .{
        .session_dir = tmp_dir,
        .trace_dir = dirs.trace_dir,
        .persist_mode = .durable,
        .log_handles = &lh,
    });
    try std.testing.expectEqual(@as(usize, 0), sess.pending_journal.items.len);
    const j_after = try store.readFileAllocAuto(alloc, io, jpath, 64 * 1024);
    defer alloc.free(j_after);
    try std.testing.expect(std.mem.startsWith(u8, j_after, "{\"torn\":true\n{\"ts\":"));

    // Append failure retains pending_journal lines instead of dropping them.
    const fail_sess_dir = try std.fmt.allocPrint(alloc, "{s}/fail_sess", .{tmp_dir});
    defer alloc.free(fail_sess_dir);
    const fail_jdir = try std.fmt.allocPrint(alloc, "{s}/log/journal.jsonl", .{fail_sess_dir});
    defer alloc.free(fail_jdir);
    try store.ensureDir(io, fail_jdir);
    var fail_lh: SessionLogHandles = .{};
    defer fail_lh.close(io);
    try sess.appendJournal(2000, "retain_me", "{\"keep\":true}");
    try config.flushEventsAndLogs(alloc, io, &sess, .{
        .session_dir = fail_sess_dir,
        .trace_dir = dirs.trace_dir,
        .persist_mode = .durable,
        .log_handles = &fail_lh,
    });
    try std.testing.expectEqual(@as(usize, 1), sess.pending_journal.items.len);
}

test "WarmSession reuses full harness.Session + WireCache across turns and invalidates on external config or transcript edits" {
    if (comptime !build_options.enable_responses) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const PrefixEngine = struct {
        calls: std.atomic.Value(usize) = .init(0),
        last_stable_prefix: std.atomic.Value(usize) = .init(0),
        saw_external_edit: std.atomic.Value(bool) = .init(false),

        fn versionFn() callconv(.c) [*:0]const u8 {
            return "prefix-warm-1.0";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
            return null;
        }
        fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
        fn generateFn(
            h: engine_plugin.HzEngineHandle,
            params: *const engine_plugin.GenerateParams,
            out: *engine_plugin.GenerateResult,
        ) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(h));
            _ = self.calls.fetchAdd(1, .acq_rel);
            self.last_stable_prefix.store(params.stable_prefix_count, .release);
            if (params.item_count > 0) {
                for (params.items_ptr.?[0..params.item_count]) |it| {
                    if (std.mem.indexOf(u8, it.json_ptr[0..it.json_len], "EXTERNAL_DISK_EDIT") != null) {
                        self.saw_external_edit.store(true, .release);
                    }
                }
            }
            const resp =
                "{\"id\":\"r_warm\",\"status\":\"completed\"," ++
                "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"warm reply ok\"}]}]," ++
                "\"usage\":{\"input_tokens\":40,\"output_tokens\":8}}";
            out.status = 0;
            out.response_json_ptr = resp.ptr;
            out.response_json_len = resp.len;
            return 0;
        }
    };

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-warmsess-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};

    const session_dir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(session_dir);
    try store.ensureDir(io, session_dir);

    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{session_dir});
    defer alloc.free(cfg_path);
    try store.writeFileAtomicOpts(
        alloc,
        io,
        cfg_path,
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"auth\":\"none\",\"persist_mode\":\"fast\",\"ws_mode\":\"off\"}\n",
        false,
        false,
    );

    var eng_state = PrefixEngine{};
    var shared = engine_plugin.SharedEngine{
        .plugin = .{
            .lib = undefined,
            .abi_version_fn = testEngineAbiVersion,
            .version_fn = PrefixEngine.versionFn,
            .create_fn = PrefixEngine.createFn,
            .destroy_fn = PrefixEngine.destroyFn,
            .generate_fn = PrefixEngine.generateFn,
            .free_result_fn = null,
            .cancel_fn = null,
        },
        .handle = @ptrCast(&eng_state),
    };

    var warm = try WarmSession.init(alloc, io, null, session_dir);
    defer warm.deinit();

    // Turn 1: cold init populates `warm.cached_session` and warms `WireCache`.
    {
        var out1 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = tmp_root,
            .message = "turn 1 msg",
            .stream_override = false,
            .max_output_tokens_override = 512,
            .interactive = true,
            .shared_engine = &shared,
            .warm = &warm,
        });
        defer out1.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, out1.status);
        try std.testing.expect(warm.cached_session != null);
        try std.testing.expectEqual(false, warm.cached_session.?.sess.cfg.stream);
        try std.testing.expectEqual(@as(?u64, 512), warm.cached_session.?.sess.cfg.max_output_tokens);
        try std.testing.expectEqual(@as(u64, 0), warm.cached_session.?.reuse_count);
        try std.testing.expectEqual(@as(usize, 0), eng_state.last_stable_prefix.load(.acquire));
    }
    const rebuilds_after_t1 = warm.cached_session.?.sess.tools_stats_rebuilds;

    // Turn 2: immediate consecutive turn reuses cached `harness.Session` and gets WireCache hits!
    {
        var out2 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = tmp_root,
            .message = "turn 2 msg",
            .stream_override = true,
            .max_output_tokens_override = 1024,
            .interactive = true,
            .shared_engine = &shared,
            .warm = &warm,
        });
        defer out2.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, out2.status);
        try std.testing.expect(warm.cached_session != null);
        try std.testing.expectEqual(true, warm.cached_session.?.sess.cfg.stream);
        try std.testing.expectEqual(@as(?u64, 1024), warm.cached_session.?.sess.cfg.max_output_tokens);
        try std.testing.expectEqual(@as(u64, 1), warm.cached_session.?.reuse_count);
        try std.testing.expect(eng_state.last_stable_prefix.load(.acquire) >= 1);
        try std.testing.expectEqual(rebuilds_after_t1, warm.cached_session.?.sess.tools_stats_rebuilds);
    }

    // Turn 3: external edit to `transcript.json` invalidates warm session and reloads cold.
    const tr_path = try std.fmt.allocPrint(alloc, "{s}/transcript.json", .{session_dir});
    defer alloc.free(tr_path);
    try store.writeFileAtomicOpts(
        alloc,
        io,
        tr_path,
        "{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"EXTERNAL_DISK_EDIT\"}]}]}\n",
        false,
        false,
    );
    {
        var out3 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = tmp_root,
            .message = "turn 3 after transcript edit",
            .interactive = true,
            .shared_engine = &shared,
            .warm = &warm,
        });
        defer out3.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, out3.status);
        try std.testing.expect(eng_state.saw_external_edit.load(.acquire));
        try std.testing.expect(warm.cached_session != null);
        try std.testing.expectEqual(@as(u64, 0), warm.cached_session.?.reuse_count);
    }

    // Turn 4: external edit to `config.json` invalidates warm session and picks up updated model.
    try store.writeFileAtomicOpts(
        alloc,
        io,
        cfg_path,
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\",\"auth\":\"none\",\"persist_mode\":\"fast\",\"ws_mode\":\"off\"}\n",
        false,
        false,
    );
    {
        var out4 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = tmp_root,
            .message = "turn 4 after config edit",
            .interactive = true,
            .shared_engine = &shared,
            .warm = &warm,
        });
        defer out4.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, out4.status);
        try std.testing.expectEqualStrings("gpt-6.2-sol", out4.model);
        try std.testing.expect(warm.cached_session != null);
        try std.testing.expectEqual(@as(u64, 0), warm.cached_session.?.reuse_count);
    }

    // Neither missing nor unreadable metadata makes existing history free.
    const meta_path = try std.fmt.allocPrint(alloc, "{s}/.state/meta.json", .{session_dir});
    defer alloc.free(meta_path);
    try Io.Dir.cwd().deleteFile(io, meta_path);
    for ([_]?[]const u8{ null, "{" }) |meta| {
        if (meta) |bytes| try store.writeFileAtomicOpts(alloc, io, meta_path, bytes, false, false);
        var rt = SessionRuntime.init(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = tmp_root,
            .shared_engine = &shared,
            .warm = &warm,
        });
        defer rt.deinit();
        try rt.initAndRestore();
        try std.testing.expect(rt.resumed);
        try std.testing.expect(rt.sess().meta.cost == .unknown);
    }
}

test "UsageSink receives live monotonic token and call-count updates across a multi-turn run" {
    if (comptime !build_options.enable_responses) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const TwoTurnEngine = struct {
        calls: std.atomic.Value(usize) = .init(0),

        fn versionFn() callconv(.c) [*:0]const u8 {
            return "usage-sink-1.0";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
            return null;
        }
        fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
        fn generateFn(
            h: engine_plugin.HzEngineHandle,
            _: *const engine_plugin.GenerateParams,
            out: *engine_plugin.GenerateResult,
        ) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(h));
            const n = self.calls.fetchAdd(1, .acq_rel) + 1;
            const resp = if (n == 1)
                "{\"id\":\"u1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"function_call\",\"call_id\":\"uc1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo USAGE_LIVE\\\"}\"}]," ++
                    "\"usage\":{\"input_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":20},\"output_tokens\":15}}"
            else
                "{\"id\":\"u2\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"usage sink ok\"}]}]," ++
                    "\"usage\":{\"input_tokens\":150,\"input_tokens_details\":{\"cached_tokens\":80},\"output_tokens\":25}}";
            out.status = 0;
            out.response_json_ptr = resp.ptr;
            out.response_json_len = resp.len;
            return 0;
        }
    };

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-usink-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try store.ensureDir(io, tmp_dir);

    var eng_st = TwoTurnEngine{};
    var shared = engine_plugin.SharedEngine{
        .plugin = .{
            .lib = undefined,
            .abi_version_fn = testEngineAbiVersion,
            .version_fn = TwoTurnEngine.versionFn,
            .create_fn = TwoTurnEngine.createFn,
            .destroy_fn = TwoTurnEngine.destroyFn,
            .generate_fn = TwoTurnEngine.generateFn,
            .free_result_fn = null,
            .cancel_fn = null,
        },
        .handle = @ptrCast(&eng_st),
    };

    const UsageTracker = struct {
        updates: usize = 0,
        saw_turn1_live: bool = false,
        last_model_calls: u64 = 0,
        last_input_tokens: u64 = 0,
        last_cached_tokens: u64 = 0,
        last_output_tokens: u64 = 0,
        monotonic: bool = true,

        fn onUsage(ctx_ptr: *anyopaque, meta: *const core.meter.Meta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.updates += 1;
            if (meta.model_calls < self.last_model_calls or
                meta.input_tokens < self.last_input_tokens or
                meta.output_tokens < self.last_output_tokens)
            {
                self.monotonic = false;
            }
            if (meta.model_calls == 1 and meta.input_tokens == 100 and meta.cached_tokens == 20 and meta.output_tokens == 15) {
                self.saw_turn1_live = true;
            }
            self.last_model_calls = meta.model_calls;
            self.last_input_tokens = meta.input_tokens;
            self.last_cached_tokens = meta.cached_tokens;
            self.last_output_tokens = meta.output_tokens;
        }
    };
    var tracker = UsageTracker{};

    var outcome = try runSession(alloc, io, .{
        .session_dir = tmp_dir,
        .home_dir = tmp_dir,
        .message = "check live usage sink",
        .persist_mode_override = .ephemeral,
        .shell_mode_override = .fast,
        .shared_engine = &shared,
        .usage_sink = .{ .ctx = @ptrCast(&tracker), .func = UsageTracker.onUsage },
    });
    defer outcome.deinit(alloc);

    try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
    try std.testing.expectEqualStrings("usage sink ok", outcome.summary);
    try std.testing.expect(tracker.monotonic);
    try std.testing.expect(tracker.saw_turn1_live);
    try std.testing.expect(tracker.updates >= 2);
    try std.testing.expectEqual(@as(u64, 2), tracker.last_model_calls);
    try std.testing.expectEqual(@as(u64, 250), tracker.last_input_tokens);
    try std.testing.expectEqual(@as(u64, 100), tracker.last_cached_tokens);
    try std.testing.expectEqual(@as(u64, 40), tracker.last_output_tokens);
}

test "WarmSession does not stash Turn-1 structural overrides and cold resume drains pending hz attach images" {
    if (comptime !build_options.enable_responses) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const InspectEngine = struct {
        saw_image_on_call2: std.atomic.Value(bool) = .init(false),
        calls: std.atomic.Value(u32) = .init(0),

        fn versionFn() callconv(.c) [*:0]const u8 {
            return "inspect-1";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
            return null;
        }
        fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
        fn generateFn(
            h: engine_plugin.HzEngineHandle,
            params: *const engine_plugin.GenerateParams,
            out: *engine_plugin.GenerateResult,
        ) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(h));
            const n = self.calls.fetchAdd(1, .acq_rel) + 1;
            if (n == 2 and params.items_ptr != null) {
                const items = params.items_ptr.?[0..params.item_count];
                for (items) |it| {
                    const s = it.json_ptr[0..it.json_len];
                    if (std.mem.indexOf(u8, s, "input_image") != null or std.mem.indexOf(u8, s, "data:image/png;base64,") != null) {
                        self.saw_image_on_call2.store(true, .release);
                    }
                }
            }
            const resp = "{\"id\":\"r\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":50,\"output_tokens\":5}}";
            out.status = 0;
            out.response_json_ptr = resp.ptr;
            out.response_json_len = resp.len;
            return 0;
        }
    };

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-audit-fix-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_dir});
    defer alloc.free(work_dir);
    try store.ensureDir(io, tmp_dir);
    try store.ensureDir(io, work_dir);

    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{tmp_dir});
    defer alloc.free(cfg_path);
    const cfg_json = try std.fmt.allocPrint(
        alloc,
        "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\",\"persist_mode\":\"fast\",\"workdir\":\"{s}\"}}\n",
        .{work_dir},
    );
    defer alloc.free(cfg_json);
    try store.writeFileAtomicOpts(alloc, io, cfg_path, cfg_json, false, false);

    var eng_st = InspectEngine{};
    var shared = engine_plugin.SharedEngine{
        .plugin = .{
            .lib = undefined,
            .abi_version_fn = testEngineAbiVersion,
            .version_fn = InspectEngine.versionFn,
            .create_fn = InspectEngine.createFn,
            .destroy_fn = InspectEngine.destroyFn,
            .generate_fn = InspectEngine.generateFn,
            .free_result_fn = null,
            .cancel_fn = null,
        },
        .handle = @ptrCast(&eng_st),
    };

    // 1. Turn 1 with a structural override (`context_window_override`) must NOT stash into `WarmSession`.
    var warm = try WarmSession.init(alloc, io, null, tmp_dir);
    defer warm.deinit();
    {
        var out1 = try runSession(alloc, io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .message = "turn 1 structural override",
            .interactive = true,
            .context_window_override = 123_456,
            .shared_engine = &shared,
            .warm = &warm,
        });
        defer out1.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, out1.status);
        try std.testing.expect(warm.cached_session == null);
    }

    // 2. Queue an `hz attach` image between turns, then run a COLD resume (no warm session) with no bash calls.
    const png_bytes = [_]u8{
        0x89, 'P',  'N',  'G',  0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x04,
        0x08, 0x02, 0x00, 0x00, 0x00,
    };
    const img_path = try std.fmt.allocPrint(alloc, "{s}/queued.png", .{work_dir});
    defer alloc.free(img_path);
    try store.writeFileAtomicOpts(alloc, io, img_path, &png_bytes, false, false);
    var blob = try store.storeAttachmentBlob(alloc, io, tmp_dir, "queued.png", work_dir, store.DEFAULT_MAX_ATTACHMENT_BYTES);
    defer blob.deinit(alloc);
    try store.enqueueAttachment(alloc, io, tmp_dir, blob.blob_path, "queued.png", "image/png");

    {
        var out2 = try runSession(alloc, io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .message = "turn 2 cold resume with queued image",
            .interactive = true,
            .shared_engine = &shared,
            .warm = null,
        });
        defer out2.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, out2.status);
        try std.testing.expect(eng_st.saw_image_on_call2.load(.acquire));
    }

    var leftover = try store.drainPendingAttachments(alloc, io, tmp_dir);
    defer leftover.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), leftover.items.len);
    try std.testing.expectEqual(@as(usize, 0), leftover.drain_files.len);
}

test "runSession cold restore on corrupt transcript.json returns error.CorruptTranscript without double-free or leaks" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const DummyEngine = struct {
        fn versionFn() callconv(.c) [*:0]const u8 {
            return "corrupt-tr-1";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
            return null;
        }
        fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
        fn generateFn(
            _: engine_plugin.HzEngineHandle,
            _: *const engine_plugin.GenerateParams,
            out: *engine_plugin.GenerateResult,
        ) callconv(.c) c_int {
            out.status = -1;
            return -1;
        }
    };

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-corrupt-tr-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    try store.ensureDir(io, tmp_dir);

    const tr_path = try std.fmt.allocPrint(alloc, "{s}/transcript.json", .{tmp_dir});
    defer alloc.free(tr_path);
    try store.writeFileAtomicOpts(alloc, io, tr_path, "{corrupt json\n", false, false);

    var dummy: u8 = 0;
    var shared = engine_plugin.SharedEngine{
        .plugin = .{
            .lib = undefined,
            .abi_version_fn = testEngineAbiVersion,
            .version_fn = DummyEngine.versionFn,
            .create_fn = DummyEngine.createFn,
            .destroy_fn = DummyEngine.destroyFn,
            .generate_fn = DummyEngine.generateFn,
            .free_result_fn = null,
            .cancel_fn = null,
        },
        .handle = @ptrCast(&dummy),
    };

    try std.testing.expectError(error.CorruptTranscript, runSession(alloc, io, .{
        .session_dir = tmp_dir,
        .home_dir = tmp_dir,
        .message = "cold restore corrupt",
        .provider_override = pmod.defaultEnabledProvider(),
        .persist_mode_override = .fast,
        .shared_engine = &shared,
    }));

    var warm = try WarmSession.init(alloc, io, null, tmp_dir);
    defer warm.deinit();
    try std.testing.expectError(error.CorruptTranscript, runSession(alloc, io, .{
        .session_dir = tmp_dir,
        .home_dir = tmp_dir,
        .message = "cold restore corrupt with warm",
        .provider_override = pmod.defaultEnabledProvider(),
        .persist_mode_override = .fast,
        .shared_engine = &shared,
        .warm = &warm,
    }));
    try std.testing.expect(warm.cached_session == null);

    const untouched = try store.readFileAllocAuto(alloc, io, tr_path, 1024);
    defer alloc.free(untouched);
    try std.testing.expectEqualStrings("{corrupt json\n", untouched);
}

test "drainPendingAttachmentsToSession propagates OOM, preserves drain files until commit, and avoids duplicate drains" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_dir = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-b4-drain-{s}", .{&hex});
    defer alloc.free(tmp_dir);
    defer Io.Dir.cwd().deleteTree(io, tmp_dir) catch {};
    const work_dir = try std.fmt.allocPrint(alloc, "{s}/work", .{tmp_dir});
    defer alloc.free(work_dir);
    try store.ensureDir(io, tmp_dir);
    try store.ensureDir(io, work_dir);

    const png_bytes = [_]u8{
        0x89, 'P',  'N',  'G',  0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x04,
        0x08, 0x02, 0x00, 0x00, 0x00,
    };
    const img_path = try std.fmt.allocPrint(alloc, "{s}/att.png", .{work_dir});
    defer alloc.free(img_path);
    try store.writeFileAtomicOpts(alloc, io, img_path, &png_bytes, false, false);
    var blob = try store.storeAttachmentBlob(alloc, io, tmp_dir, "att.png", work_dir, store.DEFAULT_MAX_ATTACHMENT_BYTES);
    defer blob.deinit(alloc);

    try store.enqueueAttachment(alloc, io, tmp_dir, blob.blob_path, "first.png", "image/png");
    try store.enqueueAttachment(alloc, io, tmp_dir, blob.blob_path, "second.png", "image/png");

    {
        var oom_hits: usize = 0;
        var succeeded = false;
        for (0..128) |fail_idx| {
            var sess_oom = try harness.Session.init(alloc, .{
                .provider = pmod.defaultEnabledProvider(),
                .model = "gpt-6-astra",
            }, 1000);
            defer sess_oom.deinit();

            var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_idx });
            const falloc = failing.allocator();
            var tracked_oom: std.ArrayList([]u8) = .empty;
            defer {
                for (tracked_oom.items) |p| falloc.free(p);
                tracked_oom.deinit(falloc);
            }

            if (config.drainPendingAttachmentsToSession(falloc, io, tmp_dir, &sess_oom, &tracked_oom)) |_| {
                try std.testing.expectEqual(@as(usize, 2), sess_oom.inbox.items.len);
                try std.testing.expectEqual(@as(usize, 1), tracked_oom.items.len);
                succeeded = true;
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(@as(usize, 0), sess_oom.inbox.items.len);
                try std.testing.expectEqual(@as(usize, 0), tracked_oom.items.len);
                oom_hits += 1;
            }
        }
        try std.testing.expect(oom_hits > 0);
        try std.testing.expect(succeeded);
    }

    var sess = try harness.Session.init(alloc, .{
        .provider = pmod.defaultEnabledProvider(),
        .model = "gpt-6-astra",
    }, 1000);
    defer sess.deinit();

    var tracked: std.ArrayList([]u8) = .empty;
    defer {
        for (tracked.items) |p| alloc.free(p);
        tracked.deinit(alloc);
    }

    try config.drainPendingAttachmentsToSession(alloc, io, tmp_dir, &sess, &tracked);
    try std.testing.expectEqual(@as(usize, 2), sess.inbox.items.len);
    try std.testing.expectEqual(@as(usize, 1), tracked.items.len);
    try std.testing.expect(store.fileExists(io, tracked.items[0]));

    // Second drain before persist skips already-tracked drain files without duplicating inbox entries.
    try config.drainPendingAttachmentsToSession(alloc, io, tmp_dir, &sess, &tracked);
    try std.testing.expectEqual(@as(usize, 2), sess.inbox.items.len);
    try std.testing.expectEqual(@as(usize, 1), tracked.items.len);

    const saved_path = try alloc.dupe(u8, tracked.items[0]);
    defer alloc.free(saved_path);
    store.deleteDrainFiles(alloc, io, tracked.items);
    tracked.clearRetainingCapacity();
    try std.testing.expect(!store.fileExists(io, saved_path));
}

test "runner Grok OAuth routes api.x.ai to proxy base, forwards client version, and refreshes transparently on HTTP 401" {
    if (comptime !(build_options.enable_net and build_options.enable_responses and build_options.enable_grok_oauth)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-grok-oauth-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_root);
        alloc.free(tmp_root);
    }
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    const sdir = try std.fmt.allocPrint(alloc, "{s}/sess", .{tmp_root});
    defer alloc.free(sdir);
    try store.ensureDir(io, home_dir);
    try store.ensureDir(io, sdir);

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var oauth_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer oauth_srv.deinit(io);
    const oauth_port = oauth_srv.socket.address.getPort();
    const issuer_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{oauth_port});
    defer alloc.free(issuer_url);

    const now_s: i64 = @divFloor(store.nowMs(io), 1000);
    const auth_path = try std.fmt.allocPrint(alloc, "{s}/auth.json", .{home_dir});
    defer alloc.free(auth_path);
    const auth_seed = try std.fmt.allocPrint(alloc,
        \\{{
        \\ "active": null,
        \\ "accounts": {{}},
        \\ "grok": {{
        \\  "access_token": "grok-stale-tok",
        \\  "refresh_token": "grok-rt-1",
        \\  "expires_at": {d},
        \\  "email": "grok@example.com",
        \\  "issuer": "{s}",
        \\  "client_id": "{s}"
        \\ }}
        \\}}
        \\
    , .{ now_s + 3600, issuer_url, auth.GROK_CLIENT_ID });
    defer alloc.free(auth_seed);
    try store.writeFileAtomic(alloc, io, auth_path, auth_seed, true);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HANDZ_GROK_AUTH_ISSUER", issuer_url);
    try env_map.put("HANDZ_GROK_CLIENT_VERSION", "2.3.4");

    // 1. Verify resolveInitialCreds routes https://api.x.ai/v1 -> GROK_PROXY_API_BASE,
    //    applies HANDZ_GROK_CLIENT_VERSION, and WarmSession detach restores api.x.ai/v1.
    {
        const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{sdir});
        defer alloc.free(cfg_path);
        const cfg_json =
            \\{"provider":"openai-responses","model":"grok-4.7-build-fast","api_base":"https://api.x.ai/v1","api_key_env":"XAI_API_KEY","auth":"auto","persist_mode":"fast"}
            \\
        ;
        try store.writeFileAtomicOpts(alloc, io, cfg_path, cfg_json, false, false);

        var rt = SessionRuntime.init(alloc, io, .{
            .session_dir = sdir,
            .home_dir = home_dir,
            .environ_map = &env_map,
        });
        defer rt.deinit();
        try rt.initAndRestore();
        try std.testing.expect((try rt.resolveInitialCreds()) == null);
        try std.testing.expect(rt.activeCfg().is_grok_plan);
        try std.testing.expectEqualStrings(auth.GROK_PROXY_API_BASE, rt.activeCfg().api_base);
        try std.testing.expectEqualStrings("2.3.4", rt.activeCfg().grok_client_version.?);
        try std.testing.expectEqualStrings("grok-stale-tok", rt.activeCfg().token.?);

        rt.active_state.?.detachRunLocalPointers();
        try std.testing.expect(!rt.activeCfg().is_grok_plan);
        try std.testing.expectEqualStrings("https://api.x.ai/v1", rt.activeCfg().api_base);
    }

    // 2. Verify end-to-end reactive 401 refresh via grokAccessToken(true) on local mock server.
    var api_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer api_srv.deinit(io);
    const api_port = api_srv.socket.address.getPort();
    const api_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{api_port});
    defer alloc.free(api_base);

    const sdir2 = try std.fmt.allocPrint(alloc, "{s}/sess2", .{tmp_root});
    defer alloc.free(sdir2);
    try store.ensureDir(io, sdir2);
    const cfg2_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{sdir2});
    defer alloc.free(cfg2_path);
    const cfg2_json = try std.fmt.allocPrint(alloc,
        \\{{"provider":"openai-responses","model":"grok-4.7-build-fast","api_base":"{s}","auth":"grok","stream":false,"persist_mode":"ephemeral"}}
        \\
    , .{api_base});
    defer alloc.free(cfg2_json);
    try store.writeFileAtomicOpts(alloc, io, cfg2_path, cfg2_json, false, false);

    const OauthMock = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            var rbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            const head = try testWsReadHttpHead(ctx.alloc, &sr.interface);
            defer ctx.alloc.free(head);
            const body = "{\"access_token\":\"grok-fresh-tok\",\"refresh_token\":\"grok-rt-2\",\"expires_in\":3600}";
            var wbuf: [1024]u8 = undefined;
            var sw = conn.writer(ctx.io, &wbuf);
            try sw.interface.print(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ body.len, body },
            );
            try sw.interface.flush();
        }
    };

    const ApiMock = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        req1_head: ?[]u8 = null,
        req2_head: ?[]u8 = null,

        fn deinit(ctx: *@This()) void {
            if (ctx.req1_head) |h| ctx.alloc.free(h);
            if (ctx.req2_head) |h| ctx.alloc.free(h);
        }

        fn drainBody(r: *Io.Reader, head: []const u8) !void {
            const cl_str = testWsFindHeader(head, "Content-Length") orelse return;
            const cl = std.fmt.parseInt(usize, cl_str, 10) catch return;
            var rem = cl;
            var scratch: [1024]u8 = undefined;
            while (rem > 0) {
                const take = @min(rem, scratch.len);
                try r.readSliceAll(scratch[0..take]);
                rem -= take;
            }
        }

        fn run(ctx: *@This()) !void {
            // Attempt 1: reject stale token with HTTP 401.
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [1024]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const head = try testWsReadHttpHead(ctx.alloc, &sr.interface);
                ctx.req1_head = head;
                try drainBody(&sr.interface, head);
                const err_body = "{\"error\":{\"message\":\"token expired\"}}";
                try sw.interface.print(
                    "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ err_body.len, err_body },
                );
                try sw.interface.flush();
            }
            // Attempt 2: accept refreshed token and return completed Responses JSON.
            {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [2048]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);
                const head = try testWsReadHttpHead(ctx.alloc, &sr.interface);
                ctx.req2_head = head;
                try drainBody(&sr.interface, head);
                const ok_body =
                    "{\"id\":\"resp_grok_1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"grok refreshed ok\"}]}]," ++
                    "\"usage\":{\"input_tokens\":5,\"output_tokens\":3}}";
                try sw.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ ok_body.len, ok_body },
                );
                try sw.interface.flush();
            }
        }
    };

    var oauth_mock = OauthMock{ .srv = &oauth_srv, .io = io, .alloc = alloc };
    var api_mock = ApiMock{ .srv = &api_srv, .io = io, .alloc = alloc };
    defer api_mock.deinit();

    var oauth_fut = try io.concurrent(OauthMock.run, .{&oauth_mock});
    var api_fut = try io.concurrent(ApiMock.run, .{&api_mock});

    var outcome = try runSession(alloc, io, .{
        .session_dir = sdir2,
        .home_dir = home_dir,
        .environ_map = &env_map,
        .message = "hi grok",
        .persist_mode_override = .ephemeral,
    });
    defer outcome.deinit(alloc);

    try oauth_fut.await(io);
    try api_fut.await(io);

    try std.testing.expectEqual(harness.SessionStatus.done, outcome.status);
    try std.testing.expectEqualStrings("grok refreshed ok", outcome.summary);
    try std.testing.expectEqualStrings("Bearer grok-stale-tok", testWsFindHeader(api_mock.req1_head.?, "Authorization").?);
    try std.testing.expectEqualStrings("2.3.4", testWsFindHeader(api_mock.req1_head.?, "x-grok-client-version").?);
    try std.testing.expectEqualStrings("xai-grok-cli", testWsFindHeader(api_mock.req1_head.?, "X-XAI-Token-Auth").?);
    try std.testing.expectEqualStrings("Bearer grok-fresh-tok", testWsFindHeader(api_mock.req2_head.?, "Authorization").?);
}

test "SharedEngine concurrent batching runs parallel sessions, cancels 1 request without disturbing siblings, sets is_engine_plugin, and fires sessionEnd on WarmSession close" {
    if (comptime !build_options.enable_responses) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const ConcurrentEngine = struct {
        io: Io,
        in_generate: std.atomic.Value(u32) = .init(0),
        all_entered: Io.Event = .unset,
        cancel_seen: Io.Event = .unset,
        timed_out: std.atomic.Value(bool) = .init(false),
        victim_req_id: std.atomic.Value(u64) = .init(0),
        cancel_calls: std.atomic.Value(u32) = .init(0),
        last_cancel_req_id: std.atomic.Value(u64) = .init(0),
        session_end_calls: std.atomic.Value(u32) = .init(0),
        direct_reply: std.atomic.Value(bool) = .init(false),

        fn versionFn() callconv(.c) [*:0]const u8 {
            return "concurrent-batch-1.0";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
            return null;
        }
        fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
        fn maxConcFn(_: engine_plugin.HzEngineHandle) callconv(.c) u32 {
            return 4;
        }
        fn cancelFn(h: engine_plugin.HzEngineHandle, req_id: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.last_cancel_req_id.store(req_id, .seq_cst);
            _ = self.cancel_calls.fetchAdd(1, .seq_cst);
            self.cancel_seen.set(self.io);
        }
        fn sessionEndFn(h: engine_plugin.HzEngineHandle, _: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            if (len > 0) _ = self.session_end_calls.fetchAdd(1, .seq_cst);
        }
        fn generateFn(
            h: engine_plugin.HzEngineHandle,
            params: *const engine_plugin.GenerateParams,
            out: *engine_plugin.GenerateResult,
        ) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(h));
            if (self.direct_reply.load(.acquire)) {
                const resp =
                    "{\"id\":\"r_direct\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"warm direct ok\"}]}]," ++
                    "\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}";
                out.status = 0;
                out.response_json_ptr = resp.ptr;
                out.response_json_len = resp.len;
                return 0;
            }

            if (params.items_ptr) |items| {
                for (items[0..params.item_count]) |it| {
                    if (std.mem.indexOf(u8, it.json_ptr[0..it.json_len], "VICTIM_REQ") != null) {
                        self.victim_req_id.store(params.request_id, .seq_cst);
                        break;
                    }
                }
            }
            const now_in = self.in_generate.fetchAdd(1, .seq_cst) + 1;
            defer _ = self.in_generate.fetchSub(1, .seq_cst);
            if (now_in == 3) self.all_entered.set(self.io);
            self.cancel_seen.waitTimeout(self.io, .{ .duration = .{ .raw = .fromSeconds(4), .clock = .awake } }) catch {
                self.timed_out.store(true, .seq_cst);
                out.status = -1;
                return -1;
            };
            const cancelled_id = self.last_cancel_req_id.load(.seq_cst);
            if (cancelled_id == 0 or cancelled_id == params.request_id) {
                out.status = -2;
                return -2;
            }

            const resp =
                "{\"id\":\"r_sib\",\"status\":\"completed\"," ++
                "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"sibling ok\"}]}]," ++
                "\"usage\":{\"input_tokens\":20,\"output_tokens\":5}}";
            out.status = 0;
            out.response_json_ptr = resp.ptr;
            out.response_json_len = resp.len;
            return 0;
        }
    };

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-conc-eng-{s}", .{&hex});
    defer alloc.free(tmp_root);
    defer Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    try store.ensureDir(io, tmp_root);

    var eng_st = ConcurrentEngine{ .io = io };
    var shared = engine_plugin.SharedEngine{
        .plugin = .{
            .lib = undefined,
            .abi_version_fn = testEngineAbiVersion,
            .version_fn = ConcurrentEngine.versionFn,
            .create_fn = ConcurrentEngine.createFn,
            .destroy_fn = ConcurrentEngine.destroyFn,
            .generate_fn = ConcurrentEngine.generateFn,
            .cancel_fn = ConcurrentEngine.cancelFn,
            .max_concurrent_fn = ConcurrentEngine.maxConcFn,
            .session_end_fn = ConcurrentEngine.sessionEndFn,
        },
        .handle = @ptrCast(&eng_st),
        .max_concurrent = 4,
    };

    var ctrl1 = RunControl.init(alloc, io);
    defer ctrl1.deinit();

    const WorkerArgs = struct {
        alloc: Allocator,
        io: Io,
        dir: []const u8,
        msg: []const u8,
        shared: *engine_plugin.SharedEngine,
        ctrl: ?*RunControl = null,
        status: harness.SessionStatus = .@"error",
        summary: []u8 = &.{},
        err: ?anyerror = null,

        fn run(ctx: *@This()) void {
            if (runSession(ctx.alloc, ctx.io, .{
                .session_dir = ctx.dir,
                .home_dir = ctx.dir,
                .message = ctx.msg,
                .provider_override = .openai_responses,
                .persist_mode_override = .ephemeral,
                .shared_engine = ctx.shared,
                .control = ctx.ctrl,
            })) |out_val| {
                var out = out_val;
                ctx.status = out.status;
                ctx.summary = out.summary;
                out.summary = &.{};
                out.deinit(ctx.alloc);
            } else |e| {
                ctx.err = e;
            }
        }
    };

    var w1 = WorkerArgs{ .alloc = alloc, .io = io, .dir = tmp_root, .msg = "VICTIM_REQ", .shared = &shared, .ctrl = &ctrl1 };
    var w2 = WorkerArgs{ .alloc = alloc, .io = io, .dir = tmp_root, .msg = "SIBLING_A", .shared = &shared };
    var w3 = WorkerArgs{ .alloc = alloc, .io = io, .dir = tmp_root, .msg = "SIBLING_B", .shared = &shared };
    defer if (w1.summary.len > 0) alloc.free(w1.summary);
    defer if (w2.summary.len > 0) alloc.free(w2.summary);
    defer if (w3.summary.len > 0) alloc.free(w3.summary);

    {
        const t1 = try std.Thread.spawn(.{}, WorkerArgs.run, .{&w1});
        errdefer t1.join();
        const t2 = try std.Thread.spawn(.{}, WorkerArgs.run, .{&w2});
        errdefer t2.join();
        const t3 = try std.Thread.spawn(.{}, WorkerArgs.run, .{&w3});
        errdefer t3.join();

        eng_st.all_entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
            eng_st.cancel_seen.set(io);
            return error.TestTimeout;
        };
        ctrl1.cancel();
        t1.join();
        t2.join();
        t3.join();
    }
    if (eng_st.timed_out.load(.seq_cst)) return error.TestTimeout;
    try std.testing.expect(eng_st.victim_req_id.load(.acquire) != 0);
    try std.testing.expect(w1.err == null);
    try std.testing.expect(w2.err == null);
    try std.testing.expect(w3.err == null);
    try std.testing.expectEqual(harness.SessionStatus.interrupted, w1.status);
    try std.testing.expectEqual(harness.SessionStatus.done, w2.status);
    try std.testing.expectEqualStrings("sibling ok", w2.summary);
    try std.testing.expectEqual(harness.SessionStatus.done, w3.status);
    try std.testing.expectEqualStrings("sibling ok", w3.summary);
    try std.testing.expectEqual(@as(u32, 1), eng_st.cancel_calls.load(.acquire));
    try std.testing.expectEqual(eng_st.victim_req_id.load(.acquire), eng_st.last_cancel_req_id.load(.acquire));
    try std.testing.expectEqual(@as(u32, 3), eng_st.session_end_calls.load(.acquire));

    // A warm session owns the engine session across turns until eviction.
    eng_st.direct_reply.store(true, .release);
    const warm_dir = try std.fmt.allocPrint(alloc, "{s}/warm_sess", .{tmp_root});
    defer alloc.free(warm_dir);
    try store.ensureDir(io, warm_dir);
    const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{warm_dir});
    defer alloc.free(cfg_path);
    try store.writeFileAtomicOpts(
        alloc,
        io,
        cfg_path,
        "{\"provider\":\"openai-responses\",\"model\":\"local-qwen\",\"auth\":\"none\",\"persist_mode\":\"fast\"}\n",
        false,
        false,
    );

    const ends_before_warm = eng_st.session_end_calls.load(.acquire);
    {
        var warm = try WarmSession.init(alloc, io, null, warm_dir);
        defer warm.deinit();

        var o1 = try runSession(alloc, io, .{
            .session_dir = warm_dir,
            .home_dir = tmp_root,
            .message = "warm turn 1",
            .interactive = true,
            .shared_engine = &shared,
            .warm = &warm,
        });
        defer o1.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, o1.status);
        try std.testing.expect(warm.cached_session != null);
        try std.testing.expectEqual(ends_before_warm, eng_st.session_end_calls.load(.acquire));

        var o2 = try runSession(alloc, io, .{
            .session_dir = warm_dir,
            .home_dir = tmp_root,
            .message = "warm turn 2",
            .interactive = true,
            .shared_engine = &shared,
            .warm = &warm,
        });
        defer o2.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.replied, o2.status);
        try std.testing.expectEqual(@as(u64, 1), warm.cached_session.?.reuse_count);
        try std.testing.expectEqual(ends_before_warm, eng_st.session_end_calls.load(.acquire));
    }
    try std.testing.expectEqual(ends_before_warm + 1, eng_st.session_end_calls.load(.acquire));

    // A stale pool entry must not end a session already resumed by another worker.
    {
        var warm2 = try WarmSession.init(alloc, io, null, warm_dir);
        defer warm2.deinitWithSessionEnd(false);

        var rt = SessionRuntime.init(alloc, io, .{
            .session_dir = warm_dir,
            .home_dir = tmp_root,
            .message = "check flag",
            .interactive = true,
            .shared_engine = &shared,
            .warm = &warm2,
        });
        defer rt.deinit();
        try rt.initAndRestore();
        try std.testing.expect(rt.activeCfg().is_engine_plugin);
        try std.testing.expect(warm2.bound_engine == &shared);
        try std.testing.expectEqualStrings(rt.activeCfg().session_id, warm2.engine_session_id);
    }
    try std.testing.expectEqual(ends_before_warm + 1, eng_st.session_end_calls.load(.acquire));

    var other_st = ConcurrentEngine{ .io = io };
    var other = engine_plugin.SharedEngine{ .plugin = shared.plugin, .handle = @ptrCast(&other_st) };
    {
        var failing = std.testing.FailingAllocator.init(alloc, .{});
        var warm = try WarmSession.init(failing.allocator(), io, null, warm_dir);
        defer warm.deinit();
        try warm.bindSharedEngine(&shared, "first");
        try warm.bindSharedEngine(&shared, "second");
        try std.testing.expectEqual(ends_before_warm + 2, eng_st.session_end_calls.load(.acquire));
        try warm.bindSharedEngine(&other, "second");
        try std.testing.expectEqual(ends_before_warm + 3, eng_st.session_end_calls.load(.acquire));
        failing.fail_index = failing.alloc_index;
        try warm.bindSharedEngine(&other, "second");
        try std.testing.expectError(error.OutOfMemory, warm.bindSharedEngine(&other, "third"));
        try std.testing.expectEqualStrings("second", warm.engine_session_id);
        try std.testing.expectEqual(@as(u32, 0), other_st.session_end_calls.load(.acquire));
    }
    try std.testing.expectEqual(@as(u32, 1), other_st.session_end_calls.load(.acquire));
}

test "runner resolveInitialCreds attributes Claude/Codex diagnostics and handleAuthRefresh fails fast on InvalidOAuthEndpoint and propagates OOM" {
    if (comptime !(build_options.enable_net and build_options.enable_anthropic and build_options.enable_chat and build_options.enable_claude_oauth)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_root = try std.fmt.allocPrint(alloc, "/tmp/hz-runner-auth-diag-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_root);
        alloc.free(tmp_root);
    }
    const home_dir = try std.fmt.allocPrint(alloc, "{s}/home", .{tmp_root});
    defer alloc.free(home_dir);
    try store.ensureDir(io, home_dir);

    const now_s: i64 = @divFloor(store.nowMs(io), 1000);
    const auth_path = try std.fmt.allocPrint(alloc, "{s}/auth.json", .{home_dir});
    defer alloc.free(auth_path);
    const dev_id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    // 1. `--auth auto` on Codex endpoint with wrong provider attributes Codex (not ChatGPT).
    {
        const sdir = try std.fmt.allocPrint(alloc, "{s}/s_codex_diag", .{tmp_root});
        defer alloc.free(sdir);
        try store.ensureDir(io, sdir);
        const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{sdir});
        defer alloc.free(cfg_path);
        try store.writeFileAtomicOpts(
            alloc,
            io,
            cfg_path,
            "{\"provider\":\"openai-chat\",\"model\":\"gpt-6.2-sol\",\"api_base\":\"https://chatgpt.com/backend-api/codex\",\"auth\":\"auto\",\"persist_mode\":\"ephemeral\"}\n",
            false,
            false,
        );
        var rt = SessionRuntime.init(alloc, io, .{ .session_dir = sdir, .home_dir = home_dir });
        defer rt.deinit();
        try rt.initAndRestore();
        var out = (try rt.resolveInitialCreds()).?;
        defer out.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.@"error", out.status);
        try std.testing.expect(std.mem.indexOf(u8, out.summary, "Codex OAuth token") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.summary, "ChatGPT") == null);
    }

    // 2. `--auth auto` on Anthropic with invalid HANDZ_CLAUDE_AUTH_BASE attributes Claude (not ChatGPT).
    {
        const seed = try std.fmt.allocPrint(alloc,
            \\{{"claude":{{"access_token":"claude-exp","refresh_token":"claude-rt","expires_at":{d},"account_uuid":"acct-1","device_id":"{s}"}}}}
        , .{ now_s - 120, dev_id });
        defer alloc.free(seed);
        try store.writeFileAtomic(alloc, io, auth_path, seed, true);

        const sdir = try std.fmt.allocPrint(alloc, "{s}/s_claude_ep", .{tmp_root});
        defer alloc.free(sdir);
        try store.ensureDir(io, sdir);
        const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{sdir});
        defer alloc.free(cfg_path);
        try store.writeFileAtomicOpts(
            alloc,
            io,
            cfg_path,
            "{\"provider\":\"anthropic\",\"model\":\"claude-opus-5-6\",\"api_base\":\"https://api.anthropic.com\",\"auth\":\"auto\",\"persist_mode\":\"ephemeral\"}\n",
            false,
            false,
        );
        var env_map = std.process.Environ.Map.init(alloc);
        defer env_map.deinit();
        try env_map.put("HANDZ_CLAUDE_AUTH_BASE", "http://evil.example");
        var rt = SessionRuntime.init(alloc, io, .{ .session_dir = sdir, .home_dir = home_dir, .environ_map = &env_map });
        defer rt.deinit();
        try rt.initAndRestore();
        var out = (try rt.resolveInitialCreds()).?;
        defer out.deinit(alloc);
        try std.testing.expectEqual(harness.SessionStatus.@"error", out.status);
        try std.testing.expect(std.mem.indexOf(u8, out.summary, "Claude OAuth token") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.summary, "ChatGPT") == null);
    }

    // 3. `--auth auto` on Anthropic returning NeedLogin attributes Claude (not ChatGPT).
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{srv.socket.address.getPort()});
        defer alloc.free(base);

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                const head = try testWsReadHttpHead(ctx.alloc, &sr.interface);
                ctx.alloc.free(head);
                const body = "{\"error\":\"invalid_grant\"}";
                var wbuf: [1024]u8 = undefined;
                var sw = conn.writer(ctx.io, &wbuf);
                try sw.interface.print(
                    "HTTP/1.1 400 Bad Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                );
                try sw.interface.flush();
            }
        };
        var sctx = SrvCtx{ .srv = &srv, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const sdir = try std.fmt.allocPrint(alloc, "{s}/s_claude_need_login", .{tmp_root});
        defer alloc.free(sdir);
        try store.ensureDir(io, sdir);
        const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{sdir});
        defer alloc.free(cfg_path);
        try store.writeFileAtomicOpts(
            alloc,
            io,
            cfg_path,
            "{\"provider\":\"anthropic\",\"model\":\"claude-opus-5-6\",\"api_base\":\"https://api.anthropic.com\",\"auth\":\"auto\",\"persist_mode\":\"ephemeral\"}\n",
            false,
            false,
        );
        var env_map = std.process.Environ.Map.init(alloc);
        defer env_map.deinit();
        try env_map.put("HANDZ_CLAUDE_AUTH_BASE", base);
        var rt = SessionRuntime.init(alloc, io, .{ .session_dir = sdir, .home_dir = home_dir, .environ_map = &env_map });
        defer rt.deinit();
        try rt.initAndRestore();
        var out = (try rt.resolveInitialCreds()).?;
        defer out.deinit(alloc);
        try fut.await(io);
        try std.testing.expectEqual(harness.SessionStatus.@"error", out.status);
        try std.testing.expect(std.mem.indexOf(u8, out.summary, "hz login claude") != null);
    }

    // 4. handleAuthRefresh: fail-fast on InvalidOAuthEndpoint, propagate OOM/OAuthDisabled, and cleanly swap refreshed Claude creds.
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{srv.socket.address.getPort()});
        defer alloc.free(base);

        const seed = try std.fmt.allocPrint(alloc,
            \\{{"claude":{{"access_token":"claude-old","refresh_token":"claude-rt-1","expires_at":{d},"account_uuid":"acct-old","device_id":"{s}"}}}}
        , .{ now_s + 3600, dev_id });
        defer alloc.free(seed);
        try store.writeFileAtomic(alloc, io, auth_path, seed, true);

        const sdir = try std.fmt.allocPrint(alloc, "{s}/s_claude_refresh", .{tmp_root});
        defer alloc.free(sdir);
        try store.ensureDir(io, sdir);
        const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{sdir});
        defer alloc.free(cfg_path);
        try store.writeFileAtomicOpts(
            alloc,
            io,
            cfg_path,
            "{\"provider\":\"anthropic\",\"model\":\"claude-opus-5-6\",\"api_base\":\"https://api.anthropic.com\",\"auth\":\"claude\",\"persist_mode\":\"ephemeral\"}\n",
            false,
            false,
        );

        var env_map = std.process.Environ.Map.init(alloc);
        defer env_map.deinit();
        try env_map.put("HANDZ_CLAUDE_AUTH_BASE", base);

        var rt = SessionRuntime.init(alloc, io, .{ .session_dir = sdir, .home_dir = home_dir, .environ_map = &env_map });
        defer rt.deinit();
        try rt.initAndRestore();
        try std.testing.expect((try rt.resolveInitialCreds()) == null);
        rt.local_transport = http.SessionTransport.init(alloc, io, &env_map);
        rt.sess().phase = .awaiting_auth_refresh;

        // OOM and OAuthDisabled must propagate directly without being swallowed.
        try std.testing.expectError(error.OutOfMemory, rt.handleAuthRefreshError(.claude, error.OutOfMemory));
        try std.testing.expectError(error.OAuthDisabled, rt.handleAuthRefreshError(.claude, error.OAuthDisabled));
        try std.testing.expect(rt.sess().phase == .awaiting_auth_refresh);

        // Successful forced refresh swaps all owned fields cleanly without leaking.
        const OkSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                const head = try testWsReadHttpHead(ctx.alloc, &sr.interface);
                ctx.alloc.free(head);
                const body = "{\"access_token\":\"claude-new\",\"refresh_token\":\"claude-rt-2\",\"expires_in\":3600,\"account_uuid\":\"acct-new\"}";
                var wbuf: [1024]u8 = undefined;
                var sw = conn.writer(ctx.io, &wbuf);
                try sw.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ body.len, body },
                );
                try sw.interface.flush();
            }
        };
        var ok_srv = OkSrv{ .srv = &srv, .io = io, .alloc = alloc };
        var fut = try io.concurrent(OkSrv.run, .{&ok_srv});
        try rt.handleAuthRefresh();
        try fut.await(io);
        try std.testing.expect(rt.sess().phase == .prepare_call);
        try std.testing.expectEqualStrings("claude-new", rt.sess().cfg.token.?);
        try std.testing.expectEqualStrings("acct-new", rt.sess().cfg.claude_account_uuid.?);
        try std.testing.expectEqualStrings(dev_id, rt.sess().cfg.claude_device_id.?);

        // InvalidOAuthEndpoint during refresh fails fast (terminal error, NOT awaiting_sleep).
        try env_map.put("HANDZ_CLAUDE_AUTH_BASE", "http://evil.example");
        rt.sess().phase = .awaiting_auth_refresh;
        try rt.handleAuthRefresh();
        try std.testing.expect(rt.sess().phase == .done);
        try std.testing.expectEqual(harness.SessionStatus.@"error", rt.sess().status);
        try std.testing.expect(std.mem.indexOf(u8, rt.sess().finish_summary, "HANDZ_CLAUDE_AUTH_BASE") != null);
    }
}
