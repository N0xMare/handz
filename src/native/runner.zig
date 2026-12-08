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
const net_util = @import("net_util.zig");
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
    /// Protected by `mutex`. Only non-null while inside `executeEnginePluginRequest`; cleared under
    /// `mutex` in `defer` before returning or closing the engine.
    active_engine: ?*engine_plugin.SharedEngine = null,
    /// Protected by `mutex`. Non-null while waiting to acquire a busy `SharedEngine` so `cancel()`
    /// immediately wakes the condvar waiter.
    waiting_engine: ?*engine_plugin.SharedEngine = null,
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
            const rc = std.posix.system.read(self.wakeup_r, &scratch, scratch.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => if (rc == 0) break,
                .INTR => continue,
                else => break,
            }
        }
    }

    fn signalWakeupLocked(self: *RunControl) void {
        if (comptime !is_posix_pipes) return;
        if (self.wakeup_w < 0) return;
        const byte = [1]u8{'w'};
        while (true) {
            const rc = std.posix.system.write(self.wakeup_w, &byte, 1);
            if (std.posix.errno(rc) == .INTR) continue;
            break;
        }
    }

    /// Immediately cancels active HTTP/WS sockets and kills active bash process group.
    /// Never touches `Session` cross-thread; the runner thread observes `isCancelled()` and marks `Session` cancelled.
    pub fn cancel(self: *RunControl) void {
        self.cancelled.store(true, .seq_cst);
        self.socket_guard.abort(self.io);
        self.active_proc.cancel();

        var waiting_eng: ?*engine_plugin.SharedEngine = null;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (comptime build_options.enable_net) {
                if (self.active_ws) |client| {
                    client.close();
                }
            }
            if (self.active_engine) |eng| {
                eng.cancel();
            }
            waiting_eng = self.waiting_engine;
            for (self.active_parallel_procs) |*ap| {
                ap.cancel();
            }
            self.signalWakeupLocked();
        }
        if (waiting_eng) |weng| {
            weng.wakeWaiters(self.io);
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

/// Reusable warm runtime state persisted across user turns of a single durable session
/// (attached to `ManagedSession` in `hz serve` via `RunOptions.warm`).
///
/// Reuses warm HTTP/1.1 keep-alive connections (`SessionTransport`), Responses WebSocket
/// (`PersistentWs`), warm Bash co-process (`PersistentShell`), and append-only log handles
/// (`SessionLogHandles`) while `runSession` still acquires/releases `SessionLock` and
/// stat-checks `config.json` / `transcript.json` per turn so external `hz --resume`/edits work cleanly.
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

    pub fn deinit(self: *WarmSession) void {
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
    no_stream_override: ?bool = null,
    max_output_tokens_override: ?u64 = null,
    extra_headers_override: ?[]const pmod.Header = null,
    engine_plugin_path: ?[]const u8 = null,
    engine_config_json: ?[]const u8 = null,
    shared_engine: ?*engine_plugin.SharedEngine = null,
    /// Optional warm runtime state reused across user turns of the same session (`hz serve`).
    warm: ?*WarmSession = null,

    pub fn toConfigLoadOptions(self: RunOptions) config.ConfigLoadOptions {
        return .{
            .session_dir = self.session_dir,
            .environ_map = self.environ_map,
            .interactive = self.interactive,
            .steerable = self.steerable,
            .model_override = self.model_override,
            .effort_override = self.effort_override,
            .persist_mode_override = self.persist_mode_override,
            .ws_mode_override = self.ws_mode_override,
            .shell_mode_override = self.shell_mode_override,
            .parallel_tools_override = self.parallel_tools_override,
            .speed_override = self.speed_override,
            .service_tier_override = self.service_tier_override,
            .max_turns_override = self.max_turns_override,
            .max_cost_override = self.max_cost_override,
            .bash_timeout_override = self.bash_timeout_override,
            .context_window_override = self.context_window_override,
            .compaction_mode_override = self.compaction_mode_override,
            .compaction_threshold_override = self.compaction_threshold_override,
            .raw_output_override = self.raw_output_override,
            .engine_plugin_path = self.engine_plugin_path,
            .engine_config_json = self.engine_config_json,
            .provider_override = self.provider_override,
            .api_base_override = self.api_base_override,
            .api_key_env_override = self.api_key_env_override,
            .auth_mode_override = self.auth_mode_override,
            .no_stream_override = self.no_stream_override,
            .max_output_tokens_override = self.max_output_tokens_override,
            .extra_headers_override = self.extra_headers_override,
        };
    }

    pub fn toTransportContext(self: RunOptions) transports.TransportContext {
        return .{
            .session_dir = self.session_dir,
            .environ_map = self.environ_map,
            .sink = self.sink,
            .control = self.control,
        };
    }
};

fn runSessionStartHook(
    allocator: Allocator,
    io: Io,
    hook_cfg: *const exec.HookConfig,
    session_dir: []const u8,
    workdir: []const u8,
    ephemeral: bool,
    session_transport: *exec.HookTransport,
    hook_ctx: exec.HookRunContext,
    sess: *harness.Session,
) !void {
    if (hook_cfg.on_session_start.len == 0) return;
    const clean_sdir = std.mem.trimEnd(u8, session_dir, "/");
    const sid_name = std.fs.path.basename(clean_sdir);
    var pa = std.heap.ArenaAllocator.init(allocator);
    defer pa.deinit();
    const aa = pa.allocator();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &po, "session", sid_name);
    try json_util.putString(aa, &po, "session_dir", session_dir);
    if (!ephemeral) {
        const jpath = try std.fmt.allocPrint(aa, "{s}/log/journal.jsonl", .{clean_sdir});
        const odir = try std.fmt.allocPrint(aa, "{s}/log/outputs", .{clean_sdir});
        try json_util.putString(aa, &po, "journal_path", jpath);
        try json_util.putString(aa, &po, "outputs_dir", odir);
    } else {
        try json_util.putValue(aa, &po, "journal_path", .null);
        try json_util.putValue(aa, &po, "outputs_dir", .null);
    }
    try json_util.putString(aa, &po, "cwd", workdir);
    const pjson = try json_util.stringify(aa, Value{ .object = po });
    var dec = exec.runHookEventStructuredWithContext(
        allocator,
        io,
        hook_cfg.on_session_start,
        .on_session_start,
        pjson,
        workdir,
        session_transport,
        hook_ctx,
    ) catch |err| {
        config.warnRunner(io, "on_session_start hook failed", err);
        return;
    };
    defer dec.deinit(allocator);
    if (dec.note) |note| {
        try sess.injectHarnessNote(note);
    }
}

fn runPreTurnHook(
    allocator: Allocator,
    io: Io,
    hook_cfg: *const exec.HookConfig,
    session_dir: []const u8,
    workdir: []const u8,
    sess: *const harness.Session,
    upcoming_turn: u64,
    last_tool_exit: ?i32,
    session_transport: *exec.HookTransport,
    hook_ctx: exec.HookRunContext,
) !exec.HookDecision {
    if (hook_cfg.pre_turn.len == 0) return .{};
    const sid_name = std.fs.path.basename(std.mem.trimEnd(u8, session_dir, "/"));
    var pa = std.heap.ArenaAllocator.init(allocator);
    defer pa.deinit();
    const aa = pa.allocator();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &po, "session", sid_name);
    try json_util.putString(aa, &po, "cwd", workdir);
    try json_util.putInt(aa, &po, "turn", @intCast(upcoming_turn));
    try json_util.putInt(aa, &po, "context_tokens", @intCast(sess.context_est orelse sess.meta.last_context_tokens));
    if (sess.cfg.context_window) |cw| {
        try json_util.putInt(aa, &po, "context_window", @intCast(cw));
    } else {
        try json_util.putValue(aa, &po, "context_window", .null);
    }
    try json_util.putString(aa, &po, "model", sess.cfg.model);
    if (sess.cfg.reasoning_effort) |e| {
        try json_util.putString(aa, &po, "effort", e);
    } else {
        try json_util.putValue(aa, &po, "effort", .null);
    }
    if (sess.cfg.speed) |sp| {
        try json_util.putString(aa, &po, "speed", sp);
    } else {
        try json_util.putValue(aa, &po, "speed", .null);
    }
    if (sess.cfg.service_tier) |st| {
        try json_util.putString(aa, &po, "service_tier", st);
    } else {
        try json_util.putValue(aa, &po, "service_tier", .null);
    }
    if (last_tool_exit) |code| {
        try json_util.putInt(aa, &po, "last_tool_exit", code);
    } else {
        try json_util.putValue(aa, &po, "last_tool_exit", .null);
    }
    const pjson = try json_util.stringify(aa, Value{ .object = po });
    return exec.runHookEventStructuredWithContext(
        allocator,
        io,
        hook_cfg.pre_turn,
        .pre_turn,
        pjson,
        workdir,
        session_transport,
        hook_ctx,
    );
}

fn runPreBashHook(
    allocator: Allocator,
    io: Io,
    hook_cfg: *const exec.HookConfig,
    sid_name: []const u8,
    workdir: []const u8,
    command: []const u8,
    session_transport: *exec.HookTransport,
    hook_ctx: exec.HookRunContext,
) !exec.HookDecision {
    if (hook_cfg.pre_bash.len == 0) return .{};
    var pa = std.heap.ArenaAllocator.init(allocator);
    defer pa.deinit();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(pa.allocator(), &po, "session", sid_name);
    try json_util.putString(pa.allocator(), &po, "cwd", workdir);
    try json_util.putString(pa.allocator(), &po, "command", command);
    const pjson = try json_util.stringify(pa.allocator(), Value{ .object = po });
    return exec.runHookEventStructuredWithContext(
        allocator,
        io,
        hook_cfg.pre_bash,
        .pre_bash,
        pjson,
        workdir,
        session_transport,
        hook_ctx,
    );
}

fn runPostBashHook(
    allocator: Allocator,
    io: Io,
    hook_cfg: *const exec.HookConfig,
    sid_name: []const u8,
    workdir: []const u8,
    command: []const u8,
    bres: *const exec.BashResult,
    output_file_opt: ?[]const u8,
    session_transport: *exec.HookTransport,
    hook_ctx: exec.HookRunContext,
) !exec.HookDecision {
    if (hook_cfg.post_bash.len == 0) return .{};
    var pa = std.heap.ArenaAllocator.init(allocator);
    defer pa.deinit();
    const aa = pa.allocator();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &po, "session", sid_name);
    try json_util.putString(aa, &po, "cwd", workdir);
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
    if (output_file_opt) |of| {
        try json_util.putString(aa, &po, "output_file", of);
    } else {
        try json_util.putValue(aa, &po, "output_file", .null);
    }
    const pjson = try json_util.stringify(aa, Value{ .object = po });
    return exec.runHookEventStructuredWithContext(
        allocator,
        io,
        hook_cfg.post_bash,
        .post_bash,
        pjson,
        workdir,
        session_transport,
        hook_ctx,
    );
}

fn runPostTurnHook(
    allocator: Allocator,
    io: Io,
    hook_cfg: *const exec.HookConfig,
    session_dir: []const u8,
    workdir: []const u8,
    ephemeral: bool,
    status: harness.SessionStatus,
    turn: u64,
    summary: []const u8,
    session_transport: *exec.HookTransport,
    hook_ctx: exec.HookRunContext,
) !exec.HookDecision {
    if (hook_cfg.post_turn.len == 0) return .{};
    const clean_sdir = std.mem.trimEnd(u8, session_dir, "/");
    const sid_name = std.fs.path.basename(clean_sdir);
    var pa = std.heap.ArenaAllocator.init(allocator);
    defer pa.deinit();
    const aa = pa.allocator();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &po, "session", sid_name);
    try json_util.putString(aa, &po, "session_dir", session_dir);
    if (!ephemeral) {
        const jpath = try std.fmt.allocPrint(aa, "{s}/log/journal.jsonl", .{clean_sdir});
        const odir = try std.fmt.allocPrint(aa, "{s}/log/outputs", .{clean_sdir});
        try json_util.putString(aa, &po, "journal_path", jpath);
        try json_util.putString(aa, &po, "outputs_dir", odir);
    } else {
        try json_util.putValue(aa, &po, "journal_path", .null);
        try json_util.putValue(aa, &po, "outputs_dir", .null);
    }
    try json_util.putString(aa, &po, "cwd", workdir);
    try json_util.putString(aa, &po, "status", status.toString());
    try json_util.putInt(aa, &po, "turn", @intCast(turn));
    try json_util.putString(aa, &po, "summary", summary[0..core.output.utf8FloorBoundary(summary, 4096)]);
    const pjson = try json_util.stringify(aa, Value{ .object = po });
    return exec.runHookEventStructuredWithContext(
        allocator,
        io,
        hook_cfg.post_turn,
        .post_turn,
        pjson,
        workdir,
        session_transport,
        hook_ctx,
    );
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

fn pwsAllocatorFor(opts: RunOptions, fallback: Allocator) Allocator {
    if (opts.warm) |w| {
        if (w.matchesSessionDir(opts.session_dir)) return w.allocator;
    }
    return fallback;
}

fn executeToolAction(
    allocator: Allocator,
    io: Io,
    opts: RunOptions,
    scfg: *const harness.SessionConfig,
    env_policy: ?core.prompt.EnvPolicy,
    hook_cfg: *const exec.HookConfig,
    out_dir_opt: ?[]const u8,
    trace_dir: []const u8,
    persist_mode: store.PersistMode,
    log_handles: *SessionLogHandles,
    sess: *harness.Session,
    aproc: *exec.ActiveProcess,
    persistent_shell: *?exec.PersistentShell,
    pws: *PersistentWs,
    session_transport: *exec.HookTransport,
    last_tool_exit: *?i32,
    child_handz_depth: u32,
    t: @FieldType(harness.Action, "tool_exec"),
) !void {
    const sid_name = std.fs.path.basename(std.mem.trimEnd(u8, opts.session_dir, "/"));

    const pws_alloc = pwsAllocatorFor(opts, allocator);

    // Pre-bash structured hook (allow / block / rewrite / note)
    const hook_ctx = RunControl.toHookRunContext(opts.control, opts.environ_map);
    var pre_dec = try runPreBashHook(allocator, io, hook_cfg, sid_name, scfg.workdir, t.command, session_transport, hook_ctx);
    defer pre_dec.deinit(allocator);
    if (opts.control != null and opts.control.?.isCancelled()) {
        pws.close(pws_alloc);
        resetNetConnections(session_transport);
        sess.cancel();
        return;
    }
    if (pre_dec.note) |note| {
        try sess.injectHarnessNote(note);
    }
    if (pre_dec.kind == .block or pre_dec.kind == .stop) {
        const reason = pre_dec.reason orelse "hook blocked";
        const msg = try std.fmt.allocPrint(allocator, "bash: blocked by hook: {s}", .{reason});
        defer allocator.free(msg);
        try sess.feedToolRawResult(t.call_id, msg);
        try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);
        return;
    }
    const exec_command: []const u8 = if (pre_dec.command) |cmd| cmd else t.command;

    const out_info = try allocToolOutputPath(allocator, out_dir_opt, persist_mode, sess.meta.turn, t.tool_index);
    defer out_info.cleanup(allocator);

    aproc.reset();
    if (opts.control) |c| {
        if (c.isCancelled()) {
            pws.close(pws_alloc);
            resetNetConnections(session_transport);
            sess.cancel();
            return;
        }
    }

    const bash_call_res = if (scfg.shell_mode == .persistent and persistent_shell.* != null)
        persistent_shell.*.?.run(allocator, exec_command, out_info.path, t.timeout_s, aproc)
    else
        exec.runBash(allocator, io, .{
            .command = exec_command,
            .workdir = scfg.workdir,
            .output_file_path = out_info.path,
            .session_dir = opts.session_dir,
            .timeout_s = t.timeout_s,
            .shell_mode = scfg.shell_mode,
            .env_policy = env_policy,
            .base_environ = opts.environ_map,
            .active_proc = aproc,
            .handz_depth = child_handz_depth,
        });

    if (bash_call_res) |bres_val| {
        var bres = bres_val;
        defer bres.deinit(allocator);

        if (bres.cancelled or (opts.control != null and opts.control.?.isCancelled())) {
            pws.close(pws_alloc);
            resetNetConnections(session_transport);
            sess.cancel();
            return;
        }

        last_tool_exit.* = bres.exit_code;
        const reported_out_file: ?[]const u8 = out_info.path;

        // Post-bash structured hook (replace output / inject note)
        var post_dec = runPostBashHook(
            allocator,
            io,
            hook_cfg,
            sid_name,
            scfg.workdir,
            exec_command,
            &bres,
            reported_out_file,
            session_transport,
            hook_ctx,
        ) catch |err| blk: {
            config.warnRunner(io, "post_bash hook failed", err);
            break :blk exec.HookDecision{};
        };
        defer post_dec.deinit(allocator);
        if (post_dec.note) |note| {
            try sess.injectHarnessNote(note);
        }
        const final_output: []const u8 = if (post_dec.output) |out| out else bres.output;

        try sess.feedToolResultWithCwd(
            t.call_id,
            final_output,
            bres.exit_code,
            bres.timed_out,
            bres.duration_s,
            reported_out_file,
            bres.cwd,
            store.nowMs(io),
        );
        try config.drainPendingAttachmentsToSession(allocator, io, opts.session_dir, sess);
    } else |err| {
        const err_msg = try std.fmt.allocPrint(allocator, "bash: the tool call failed ({s})", .{@errorName(err)});
        defer allocator.free(err_msg);
        try sess.feedToolRawResult(t.call_id, err_msg);
    }
    try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);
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

fn executeParallelBashBatch(
    allocator: Allocator,
    io: Io,
    opts: RunOptions,
    scfg: *const harness.SessionConfig,
    env_policy: ?core.prompt.EnvPolicy,
    hook_cfg: *const exec.HookConfig,
    out_dir_opt: ?[]const u8,
    trace_dir: []const u8,
    persist_mode: store.PersistMode,
    log_handles: *SessionLogHandles,
    sess: *harness.Session,
    pws: *PersistentWs,
    session_transport: *exec.HookTransport,
    last_tool_exit: *?i32,
    child_handz_depth: u32,
    batch_n: usize,
) !void {
    const sid_name = std.fs.path.basename(std.mem.trimEnd(u8, opts.session_dir, "/"));
    const pws_alloc = pwsAllocatorFor(opts, allocator);
    const base_idx = sess.next_call_idx;
    const capped_n = @min(batch_n, @as(usize, MAX_PARALLEL_TOOLS));
    const batch = try sess.beginParallelBashBatch(capped_n, store.nowMs(io));
    if (batch.len == 0) return;

    // Emit all tool_start events before workers spawn.
    try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);

    var slots: [MAX_PARALLEL_TOOLS]ParallelSlot = @splat(.{});
    defer for (slots[0..batch.len]) |*s| s.deinit(allocator);

    // 1. Run pre_bash hooks sequentially in deterministic original order.
    const hook_ctx = RunControl.toHookRunContext(opts.control, opts.environ_map);
    var first_runnable: ?usize = null;
    for (batch, 0..) |call, i| {
        const slot = &slots[i];
        slot.call_id = call.call_id;
        slot.orig_command = call.command;
        slot.exec_command = call.command;
        slot.timeout_s = call.timeout_s;
        slot.tool_index = @intCast(base_idx + i + 1);

        var pre_dec = try runPreBashHook(allocator, io, hook_cfg, sid_name, scfg.workdir, call.command, session_transport, hook_ctx);
        defer pre_dec.deinit(allocator);
        if (opts.control != null and opts.control.?.isCancelled()) {
            pws.close(pws_alloc);
            resetNetConnections(session_transport);
            sess.cancel();
            return;
        }
        if (pre_dec.note) |note| {
            try sess.injectHarnessNote(note);
        }
        if (pre_dec.kind == .block or pre_dec.kind == .stop) {
            const reason = pre_dec.reason orelse "hook blocked";
            slot.blocked_msg = try std.fmt.allocPrint(allocator, "bash: blocked by hook: {s}", .{reason});
            continue;
        }
        if (pre_dec.command != null) {
            slot.owned_rewritten_cmd = pre_dec.command;
            pre_dec.command = null;
            slot.exec_command = slot.owned_rewritten_cmd.?;
        }
        slot.out_info = try allocToolOutputPath(allocator, out_dir_opt, persist_mode, sess.meta.turn, slot.tool_index);
        if (first_runnable == null) first_runnable = i;
    }

    // 2. Execute all non-blocked slots concurrently (registering per-slot ActiveProcess handles on RunControl).
    if (first_runnable) |inline_idx| {
        var procs: [MAX_PARALLEL_TOOLS]exec.ActiveProcess = @splat(.{});
        if (opts.control) |ctrl| {
            ctrl.mutex.lockUncancelable(io);
            const cancelled = ctrl.isCancelled();
            if (!cancelled) {
                ctrl.active_parallel_procs = procs[0..batch.len];
            }
            ctrl.mutex.unlock(io);
            if (cancelled) {
                pws.close(pws_alloc);
                resetNetConnections(session_transport);
                sess.cancel();
                return;
            }
        }
        defer if (opts.control) |ctrl| {
            ctrl.mutex.lockUncancelable(io);
            ctrl.active_parallel_procs = &.{};
            ctrl.mutex.unlock(io);
        };

        var ctxs: [MAX_PARALLEL_TOOLS]ParallelWorkerCtx = undefined;
        var threads: [MAX_PARALLEL_TOOLS]?std.Thread = @splat(null);
        var ran_in_thread: [MAX_PARALLEL_TOOLS]bool = @splat(false);
        defer {
            for (threads[0..batch.len]) |t_opt| {
                if (t_opt) |th| th.join();
            }
        }

        for (0..batch.len) |i| {
            if (slots[i].blocked_msg != null) continue;
            ctxs[i] = .{
                .allocator = allocator,
                .io = io,
                .slot = &slots[i],
                .workdir = scfg.workdir,
                .session_dir = opts.session_dir,
                .shell_mode = scfg.shell_mode,
                .env_policy = env_policy,
                .base_environ = opts.environ_map,
                .aproc = &procs[i],
                .handz_depth = child_handz_depth,
            };
            if (i == inline_idx) continue;
            if (std.Thread.spawn(.{}, ParallelWorkerCtx.run, .{&ctxs[i]})) |th| {
                threads[i] = th;
                ran_in_thread[i] = true;
            } else |_| {
                ran_in_thread[i] = false;
            }
        }

        // Execute the first runnable slot directly on the caller thread while workers run in parallel.
        ParallelWorkerCtx.run(&ctxs[inline_idx]);
        // Fallback inline execution for any slot whose thread spawn failed.
        for (0..batch.len) |i| {
            if (slots[i].blocked_msg != null or i == inline_idx or ran_in_thread[i]) continue;
            ParallelWorkerCtx.run(&ctxs[i]);
        }

        // Join all worker threads explicitly before inspecting results or clearing active_parallel_procs.
        for (0..batch.len) |i| {
            if (threads[i]) |th| {
                th.join();
                threads[i] = null;
            }
        }
    }

    // 3. Check cancellation across all workers.
    var any_cancelled = opts.control != null and opts.control.?.isCancelled();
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
        pws.close(pws_alloc);
        resetNetConnections(session_transport);
        sess.cancel();
        return;
    }

    // 4. Run post_bash hooks and feed all results strictly in original deterministic index order.
    for (slots[0..batch.len]) |*slot| {
        if (slot.blocked_msg) |msg| {
            try sess.feedToolRawResult(slot.call_id, msg);
        } else if (slot.bash_err) |err| {
            const err_msg = try std.fmt.allocPrint(allocator, "bash: the tool call failed ({s})", .{@errorName(err)});
            defer allocator.free(err_msg);
            try sess.feedToolRawResult(slot.call_id, err_msg);
        } else if (slot.bash_res) |*bres| {
            last_tool_exit.* = bres.exit_code;
            const reported_out_file: ?[]const u8 = slot.out_info.path;

            var post_dec = runPostBashHook(
                allocator,
                io,
                hook_cfg,
                sid_name,
                scfg.workdir,
                slot.exec_command,
                bres,
                reported_out_file,
                session_transport,
                hook_ctx,
            ) catch |err| blk: {
                config.warnRunner(io, "post_bash hook failed", err);
                break :blk exec.HookDecision{};
            };
            defer post_dec.deinit(allocator);
            if (post_dec.note) |note| {
                try sess.injectHarnessNote(note);
            }
            const final_output: []const u8 = if (post_dec.output) |out| out else bres.output;

            try sess.feedToolResultWithCwd(
                slot.call_id,
                final_output,
                bres.exit_code,
                bres.timed_out,
                bres.duration_s,
                reported_out_file,
                bres.cwd,
                store.nowMs(io),
            );
        }
    }
    try config.drainPendingAttachmentsToSession(allocator, io, opts.session_dir, sess);
    try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);
}

fn isLocalOrUnixApiBase(api_base: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(api_base, "unix://") or
        std.ascii.startsWithIgnoreCase(api_base, "http+unix://"))
    {
        return true;
    }
    const uri = std.Uri.parse(api_base) catch return false;
    var host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const host = if (uri.host) |h| (h.toRaw(&host_buf) catch return false) else return false;
    return net_util.isLoopbackHost(host);
}

fn clampIdleTimeoutMs(ms: u64) u32 {
    if (ms == 0) return 0;
    return @intCast(@min(ms, @as(u64, std.math.maxInt(u32))));
}

/// Atomically commits a cross-provider or endpoint switch on disk:
/// 1. Preserves pre-switch backups (`.state/config.pre_switch.json`, `.state/transcript.pre_switch.json`)
/// 2. Persists converted `transcript.json` (WITHOUT clobbering `.state/transcript.last_good.json`,
///    and with durable `fsync` when `.durable`) and `prompt.md` FIRST
/// 3. Flips `config.json` LAST so a mid-switch crash never pairs new-provider `config.json` with
///    an old-format `transcript.json`.
fn commitProviderSwitchFiles(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    sess: *harness.Session,
    persist_state: *PersistState,
    switched_provider: bool,
    persist_mode: store.PersistMode,
    stat_cache: *TranscriptStatCache,
) !void {
    if (persist_mode == .ephemeral) return;
    const do_fsync = (persist_mode == .durable);

    // 1. Preserve pre-switch backups of existing config.json and transcript.json.
    const cfg_src = try std.fmt.allocPrint(allocator, "{s}/config.json", .{session_dir});
    defer allocator.free(cfg_src);
    if (store.readFileAllocAuto(allocator, io, cfg_src, 4 * 1024 * 1024)) |cfg_raw| {
        defer allocator.free(cfg_raw);
        const cfg_bak = try std.fmt.allocPrint(allocator, "{s}/.state/config.pre_switch.json", .{session_dir});
        defer allocator.free(cfg_bak);
        try store.writeFileAtomicOpts(allocator, io, cfg_bak, cfg_raw, false, do_fsync);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    if (switched_provider) {
        const tr_src = try std.fmt.allocPrint(allocator, "{s}/transcript.json", .{session_dir});
        defer allocator.free(tr_src);
        if (store.readFileAllocAuto(allocator, io, tr_src, 64 * 1024 * 1024)) |tr_raw| {
            defer allocator.free(tr_raw);
            const tr_bak = try std.fmt.allocPrint(allocator, "{s}/.state/transcript.pre_switch.json", .{session_dir});
            defer allocator.free(tr_bak);
            try store.writeFileAtomicOpts(allocator, io, tr_bak, tr_raw, false, do_fsync);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        // 2. Persist converted transcript.json (with proper fsync in `.durable` mode, WITHOUT
        //    clobbering `.state/transcript.last_good.json`) and prompt.md BEFORE flipping config.json.
        try config.persistSessionFiles(
            allocator,
            io,
            session_dir,
            sess,
            persist_state,
            true,
            false,
            false,
            persist_mode,
            true,
            stat_cache,
        );
        try config.persistPromptFile(
            allocator,
            io,
            session_dir,
            sess.rendered_prompt,
            sess.cfg.progress_updates,
            persist_mode,
        );
    }

    // 3. Flip config.json LAST.
    try config.persistSwitchedSessionConfig(allocator, io, session_dir, &sess.cfg, persist_mode);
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

/// Drives `core.harness.Session` against real disk, HTTP/TLS/`AF_UNIX`, WebSocket, EnginePlugin, `bash`, auth, and hooks.
pub fn runSession(allocator: Allocator, io: Io, opts: RunOptions) !RunOutcome {
    const warm_opt: ?*WarmSession = if (opts.warm) |w|
        (if (w.matchesSessionDir(opts.session_dir)) w else null)
    else
        null;
    defer if (warm_opt) |w| w.touch(io);

    // 1. Arena holding config strings, prompt template, extra headers, accounts for the session's lifetime.
    //    Load config first so `.ephemeral` mode skips advisory locking and directory creation entirely.
    var cfg_arena = std.heap.ArenaAllocator.init(allocator);
    defer cfg_arena.deinit();
    const ca = cfg_arena.allocator();
    var loaded = try config.loadSessionConfig(ca, io, opts.toConfigLoadOptions());
    const scfg = &loaded.scfg;
    const effective_persist_mode = loaded.extra.persist_mode;
    const parallel_tools = loaded.extra.parallel_tools;

    // 2. Advisory lock on `<session>/.state/session.lock` + standard session directories (skipped when ephemeral)
    var lock: ?store.SessionLock = null;
    if (effective_persist_mode != .ephemeral) {
        lock = try store.SessionLock.acquire(allocator, io, opts.session_dir);
    }
    defer if (lock) |*l| l.release();

    var dirs: ?SessionDirs = null;
    if (effective_persist_mode != .ephemeral) {
        dirs = try config.ensureSessionDirs(allocator, io, opts.session_dir);
    }
    defer if (dirs) |*d| d.deinit(allocator);
    const out_dir_opt: ?[]const u8 = if (dirs) |d| d.out_dir else null;
    const trace_dir: []const u8 = if (dirs) |d| d.trace_dir else "";

    const prior_meta = try config.loadPriorMetaAndSessionId(
        ca,
        io,
        opts.session_dir,
        effective_persist_mode,
        scfg,
    );

    // 3. Optional zero-HTTP EnginePlugin (shared caller engine or session-owned dlopen engine)
    var owned_engine: ?engine_plugin.SharedEngine = null;
    if (opts.shared_engine == null) {
        if (loaded.extra.engine_plugin_path) |ep_path| {
            if (ep_path.len > 0) {
                owned_engine = try engine_plugin.SharedEngine.init(ep_path, loaded.extra.engine_config_json orelse "{}");
            }
        }
    }
    defer if (owned_engine) |*e| e.deinit();
    const active_eng: ?*engine_plugin.SharedEngine = opts.shared_engine orelse (if (owned_engine) |*e| e else null);
    if (comptime !build_options.enable_net) {
        if (active_eng == null) return error.NetworkDisabled;
    }
    if (active_eng != null) {
        scfg.ws_mode = .off;
    }

    // Owned credentials buffer lives strictly longer than `sess` (LIFO defer frees `sess` first).
    const auth_store = auth.AuthStore.init(allocator, io, opts.home_dir, opts.environ_map);
    var creds: auth.ResolvedCreds = .{ .token = null, .auth_kind = "none", .is_chatgpt_plan = false };
    defer creds.deinit(allocator);

    // Local image path materializer hook (unconditional across Responses, Anthropic, and Chat providers)
    var img_ctx = store.ImageLoaderCtx{ .io = io, .workdir = scfg.workdir, .session_dir = opts.session_dir };
    scfg.image_loader_ctx = @ptrCast(&img_ctx);
    scfg.image_loader_fn = store.loadImageBlob;

    // 4. Initialize Sans-IO Session with original provider config so any prior `transcript.json`
    //    is restored in its original provider format before an optional cross-provider switch.
    var sess = try harness.Session.init(allocator, scfg.*, store.nowMs(io));
    defer sess.deinit();

    // Direct zero-alloc borrowed stream delta delivery to `opts.sink` (or no-op when `opts.sink == null`)
    // across HTTP SSE, WebSocket, and EnginePlugin paths.
    var stream_bridge = StreamDeltaBridge{
        .sess = &sess,
        .sink = opts.sink,
    };
    sess.setStreamDeltaCallback(.{
        .ctx = @ptrCast(&stream_bridge),
        .on_delta = StreamDeltaBridge.onDelta,
    });
    defer sess.setStreamDeltaCallback(null);

    var stat_cache: TranscriptStatCache = .{};
    var local_log_handles: SessionLogHandles = .{};
    defer local_log_handles.close(io);
    const log_handles: *SessionLogHandles = if (warm_opt) |w| &w.log_handles else &local_log_handles;

    const resumed = if (effective_persist_mode != .ephemeral)
        try config.loadPriorState(allocator, io, opts.session_dir, prior_meta, &sess, &stat_cache)
    else
        false;
    if (prior_meta != null and !scfg.ephemeral) {
        try config.rehydrateToolOutputPaths(allocator, io, opts.session_dir, &sess);
    }
    var persist_state = PersistState.initFromTranscript(&sess.transcript);
    persist_state.last_seen_transcript_edits = sess.meta.transcript_edits;
    if (effective_persist_mode != .ephemeral and trace_dir.len > 0) {
        try config.loadExistingCalltrace(allocator, io, trace_dir, &sess);
    }

    // 4b. Optional cross-provider `--resume` via `Session.switchApi`:
    //     converts restored transcript, updates endpoint/auth defaults, re-resolves context window & compaction.
    var switched_provider = false;
    if (opts.provider_override) |new_provider| {
        if (new_provider != sess.cfg.provider) {
            const new_model: []const u8 = if (opts.model_override) |m|
                try ca.dupe(u8, m)
            else
                sess.cfg.model;
            const new_api_base: []const u8 = if (opts.api_base_override) |ab|
                try ca.dupe(u8, ab)
            else
                new_provider.defaultApiBase();
            const new_api_key_env: ?[]const u8 = if (opts.api_key_env_override) |ake|
                (if (ake.len > 0) try ca.dupe(u8, ake) else null)
            else
                new_provider.defaultApiKeyEnv();
            const new_auth_mode: harness.AuthMode = opts.auth_mode_override orelse .auto;

            sess.cfg.api_base = new_api_base;
            sess.cfg.api_key_env = new_api_key_env;
            sess.cfg.auth_mode = new_auth_mode;
            // Clear provider-specific speed / service_tier on cross-provider switch unless explicitly overridden
            // (e.g. OpenAI `--speed ultrafast` is rejected with HTTP 400 by Anthropic Messages API).
            if (opts.speed_override == null) sess.cfg.speed = null;
            if (opts.service_tier_override == null) sess.cfg.service_tier = null;
            try sess.switchApi(new_model, new_provider, store.nowMs(io));

            if (opts.context_window_override) |cw| {
                if (cw > 0) sess.cfg.context_window = cw;
            }
            config.resolveCompactionSettings(
                io,
                &sess.cfg,
                loaded.extra.raw_compaction,
                opts.compaction_mode_override,
                opts.compaction_threshold_override,
            );
            scfg.* = sess.cfg;
            switched_provider = true;
        }
    }

    // 4c. Resolve credentials for the final effective `(provider, auth_mode, api_base, api_key_env)`.
    if (active_eng != null) {
        creds = .{ .token = null, .auth_kind = "engine_plugin", .is_chatgpt_plan = false };
    } else {
        creds = auth_store.resolveCredentials(
            sess.cfg.provider,
            sess.cfg.auth_mode,
            if (sess.cfg.api_base.len > 0) sess.cfg.api_base else sess.cfg.provider.defaultApiBase(),
            sess.cfg.api_key_env,
            false,
        ) catch |err| switch (err) {
            error.NeedLogin => {
                return .{
                    .status = .@"error",
                    .summary = try allocator.dupe(u8, "Not signed in with ChatGPT; run `hz login` or configure an API key."),
                    .meta = .{},
                    .model = try allocator.dupe(u8, sess.cfg.model),
                    .session_dir = try allocator.dupe(u8, opts.session_dir),
                };
            },
            else => return err,
        };
    }
    sess.cfg.token = creds.token;
    sess.cfg.auth_kind = creds.auth_kind;
    sess.cfg.is_chatgpt_plan = creds.is_chatgpt_plan;
    scfg.token = creds.token;
    scfg.auth_kind = creds.auth_kind;
    scfg.is_chatgpt_plan = creds.is_chatgpt_plan;

    // Persist updated `transcript.json` + `prompt.md` + `config.json` (in crash-safe order with
    // pre-switch backups, without clobbering `last_good`) once credentials/config are valid; if
    // credentials are missing for a remote cloud provider under `.auto`/`.api_key`, defer committing
    // switched files until the first model call succeeds so an immediate 401 never corrupts the session.
    const prior_model_calls = sess.meta.model_calls;
    var pending_switch_commit = false;
    if ((switched_provider or loaded.extra.endpoint_switched) and effective_persist_mode != .ephemeral) {
        const eff_base = if (sess.cfg.api_base.len > 0) sess.cfg.api_base else sess.cfg.provider.defaultApiBase();
        const creds_valid_for_commit = (active_eng != null) or
            (sess.cfg.auth_mode == .none) or
            (creds.token != null) or
            isLocalOrUnixApiBase(eff_base);
        if (creds_valid_for_commit) {
            try commitProviderSwitchFiles(
                allocator,
                io,
                opts.session_dir,
                &sess,
                &persist_state,
                switched_provider,
                effective_persist_mode,
                &stat_cache,
            );
        } else {
            pending_switch_commit = true;
        }
    }

    // Persistent session-scoped HTTP keep-alive pool, Responses WebSocket handle, and optional PersistentShell.
    // When `opts.warm` matches `opts.session_dir`, reuse warm handles across user turns (re-opening cleanly
    // if `shell_mode`, `workdir`, `env_policy`, `provider`, or `api_base` changed).
    var local_transport: ?exec.HookTransport = if (warm_opt == null)
        (if (comptime build_options.enable_net)
            http.SessionTransport.init(allocator, io, opts.environ_map)
        else
            .{})
    else
        null;
    defer if (local_transport) |*lt| {
        if (comptime build_options.enable_net) lt.deinit();
    };
    var local_pws = PersistentWs.init();
    defer if (warm_opt == null) local_pws.deinit(allocator);

    const child_handz_depth: u32 = config.resolveCurrentDepth(opts.environ_map) +| 1;

    var local_persistent_shell: ?exec.PersistentShell = if (warm_opt == null and scfg.shell_mode == .persistent) blk: {
        var ps = exec.PersistentShell.init(allocator, io, scfg.workdir, opts.session_dir, loaded.env_policy, opts.environ_map);
        ps.handz_depth = child_handz_depth;
        break :blk ps;
    } else null;
    defer if (local_persistent_shell) |*ps| ps.deinit();

    if (warm_opt) |w| {
        try w.syncEndpoint(sess.cfg.provider, sess.cfg.effectiveApiBase());
        try w.syncPersistentShell(scfg.shell_mode, scfg.workdir, loaded.env_policy, child_handz_depth);
    }

    const session_transport: *exec.HookTransport = if (warm_opt) |w| &w.transport else &local_transport.?;
    const pws: *PersistentWs = if (warm_opt) |w| &w.persistent_ws else &local_pws;
    const pws_alloc: Allocator = if (warm_opt) |w| w.allocator else allocator;
    const persistent_shell: *?exec.PersistentShell = if (warm_opt) |w| &w.persistent_shell else &local_persistent_shell;

    // Load user lifecycle hooks strictly from `~/.handz/config.json` (never from a repository!).
    // Fail closed if `config.json` exists but is malformed/unreadable so security hooks are never silently dropped.
    var hook_cfg = exec.HookConfig.loadFromHome(allocator, io, opts.home_dir) catch |err| {
        config.warnRunner(io, "failed to load hooks from config.json", err);
        return err;
    };
    defer hook_cfg.deinit(allocator);
    const hook_ctx = RunControl.toHookRunContext(opts.control, opts.environ_map);
    try runSessionStartHook(allocator, io, &hook_cfg, opts.session_dir, scfg.workdir, scfg.ephemeral, session_transport, hook_ctx, &sess);

    var local_guard = NetSocketGuard{};
    var local_proc = exec.ActiveProcess{};
    const guard: *NetSocketGuard = if (opts.control) |c| &c.socket_guard else &local_guard;
    const aproc: *exec.ActiveProcess = if (opts.control) |c| &c.active_proc else &local_proc;
    const transport_ctx = opts.toTransportContext();

    // Wire RunControl if provided. Callers reset RunControl before spawning a new turn
    // so an early cancel() arriving immediately after spawn is never lost here.
    if (opts.control) |ctrl| {
        if (ctrl.isCancelled()) {
            pws.close(pws_alloc);
            resetNetConnections(session_transport);
            sess.cancel();
        }
        try ctrl.drainSteers(&sess, null);
    }
    defer if (opts.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.ws_in_recv = false;
        ctrl.active_ws = null;
        ctrl.active_engine = null;
        ctrl.waiting_engine = null;
        ctrl.active_parallel_procs = &.{};
        ctrl.mutex.unlock(io);
    };

    // Kick off session turn
    if (opts.message) |msg| {
        if (resumed) {
            _ = try sess.repairToolPairs(store.nowMs(io));
        }
        try sess.submit(msg, opts.images_json, store.nowMs(io));
    } else if (resumed and sess.transcript.items.items.len > 0) {
        try sess.startHeadlessResume(store.nowMs(io));
    } else {
        const task_path = try std.fmt.allocPrint(allocator, "{s}/task.md", .{opts.session_dir});
        defer allocator.free(task_path);
        const task_text = store.readFileAllocAuto(allocator, io, task_path, 4 * 1024 * 1024) catch
            try allocator.dupe(u8, "No task given.");
        defer allocator.free(task_text);
        try sess.submit(task_text, null, store.nowMs(io));
    }

    // 5. Main Sans-IO Event Loop
    var final_status: harness.SessionStatus = .done;
    var final_summary: []u8 = &.{};
    errdefer if (final_summary.len > 0) allocator.free(final_summary);
    var last_tool_exit: ?i32 = null;
    var last_pre_turn_fired: u64 = 0;
    var hook_continuations: u32 = 0;
    // True strictly when transitioning directly from our own `persistSessionFiles` atomic write
    // into `.before_call_check_edit` with no intervening tool, HTTP call, sleep, or hook execution.
    var just_persisted_clean = false;

    while (true) {
        if (opts.control) |c| {
            if (c.isCancelled()) {
                pws.close(pws_alloc);
                resetNetConnections(session_transport);
                sess.cancel();
            }
            try c.drainSteers(&sess, null);
        }

        // Fire structured `pre_turn` hook strictly once per upcoming model turn, right after
        // `before_call` edit adoption and right BEFORE `stepBeforeCall` builds the wire payload.
        if (hook_cfg.pre_turn.len > 0 and
            sess.phase == .before_call_check_edit and
            !sess.persist_save_transcript and
            !sess.persist_save_meta and
            !sess.compaction.active and
            !sess.cancelled)
        {
            const upcoming_turn: u64 = sess.meta.turn + 1;
            if (upcoming_turn != last_pre_turn_fired) {
                last_pre_turn_fired = upcoming_turn;
                just_persisted_clean = false;
                var dec = runPreTurnHook(
                    allocator,
                    io,
                    &hook_cfg,
                    opts.session_dir,
                    scfg.workdir,
                    &sess,
                    upcoming_turn,
                    last_tool_exit,
                    session_transport,
                    hook_ctx,
                ) catch |err| blk: {
                    config.warnRunner(io, "pre_turn hook failed", err);
                    break :blk exec.HookDecision{};
                };
                defer dec.deinit(allocator);

                if (dec.kind == .stop or dec.kind == .block) {
                    const reason = dec.reason orelse "stopped by pre_turn hook";
                    final_status = if (opts.interactive) .replied else .done;
                    final_summary = try allocator.dupe(u8, reason);
                    try sess.stopWith(final_status, final_summary, store.nowMs(io));
                    if (!opts.interactive) {
                        config.writeResultMarkdown(allocator, io, opts.session_dir, final_status, final_summary, effective_persist_mode);
                    }
                    if (!pending_switch_commit) {
                        try config.persistSessionFiles(
                            allocator,
                            io,
                            opts.session_dir,
                            &sess,
                            &persist_state,
                            true,
                            true,
                            true,
                            effective_persist_mode,
                            true,
                            &stat_cache,
                        );
                    }
                    try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, log_handles);
                    break;
                }

                if (dec.model != null or dec.effort != null or dec.speed != null or dec.service_tier != null) {
                    try sess.applyTurnOverrides(dec.model, dec.effort, dec.speed, dec.service_tier);
                }
                if (dec.note) |note| {
                    try sess.injectHarnessNote(note);
                }
                if (dec.kind == .compact or dec.compact_requested) {
                    _ = try sess.triggerProactiveCompaction(store.nowMs(io));
                }
            }
        }

        const act = try sess.step(store.nowMs(io));
        try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, log_handles);

        switch (act) {
            .idle => break,

            .check_transcript_edit => |when| {
                const trust_recent = just_persisted_clean and
                    when == .before_call and
                    sess.phase == .before_call_check_edit;
                just_persisted_clean = false;
                _ = try config.checkTranscriptEditWithTrust(
                    allocator,
                    io,
                    scfg.transcript_path,
                    &sess,
                    effective_persist_mode,
                    &stat_cache,
                    trust_recent,
                );
                try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, log_handles);
            },

            .need_auth_refresh => {
                just_persisted_clean = false;
                pws.close(pws_alloc);
                resetNetConnections(session_transport);
                if (auth_store.accessToken(true)) |new_tok| {
                    if (creds.token) |old| allocator.free(old);
                    creds.token = new_tok;
                    sess.feedAuthRefreshed(new_tok, "chatgpt");
                } else |err| {
                    if (err == error.OAuthDisabled) return err;
                    const need_login = err == error.NeedLogin;
                    const msg = if (need_login)
                        "ChatGPT sign-in expired; run `hz login`."
                    else
                        "ChatGPT token refresh failed.";
                    try sess.feedAuthError(msg, need_login, store.nowMs(io));
                }
            },

            .persist => |p| {
                just_persisted_clean = false;
                if (pending_switch_commit) {
                    if (sess.meta.model_calls > prior_model_calls) {
                        try commitProviderSwitchFiles(
                            allocator,
                            io,
                            opts.session_dir,
                            &sess,
                            &persist_state,
                            switched_provider,
                            effective_persist_mode,
                            &stat_cache,
                        );
                        pending_switch_commit = false;
                    }
                }
                if (!pending_switch_commit) {
                    try config.persistSessionFiles(
                        allocator,
                        io,
                        opts.session_dir,
                        &sess,
                        &persist_state,
                        p.save_transcript,
                        p.save_last_good,
                        p.save_meta,
                        effective_persist_mode,
                        false,
                        &stat_cache,
                    );
                    if (p.save_transcript and stat_cache.last_stat != null) {
                        just_persisted_clean = true;
                    }
                }
                try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, log_handles);
            },

            .sleep => |sl| {
                just_persisted_clean = false;
                // Interruptible sleep in 25ms slices so cancel() returns immediately
                var remaining: u64 = sl.wait_ms;
                while (remaining > 0) {
                    if (opts.control) |c| {
                        if (c.isCancelled()) {
                            pws.close(pws_alloc);
                            resetNetConnections(session_transport);
                            sess.cancel();
                            break;
                        }
                    }
                    const step_ms = @min(remaining, 25);
                    // Interruptible retry backoff slice; early wakeups re-check cancellation next loop.
                    io.sleep(.fromMilliseconds(@intCast(step_ms)), .awake) catch {};
                    remaining -= step_ms;
                }
                if (!sess.cancelled) {
                    sess.feedSleepDone();
                }
            },

            .http_request => |req| {
                just_persisted_clean = false;
                if (active_eng) |eng| {
                    const built_req_ptr: ?*const pmod.BuiltRequest = if (sess.built_req) |*br| br else null;
                    try transports.executeEnginePluginRequest(
                        allocator,
                        io,
                        eng,
                        transport_ctx,
                        &sess,
                        built_req_ptr,
                        req.body_json,
                        trace_dir,
                        effective_persist_mode,
                        log_handles,
                    );
                } else if (comptime !build_options.enable_net) {
                    return error.NetworkDisabled;
                } else if (req.use_ws) {
                    try transports.executeWsRequest(
                        pws_alloc,
                        io,
                        pws,
                        transport_ctx,
                        &sess,
                        guard,
                        req.url,
                        req.headers,
                        req.ws_create_frame.?,
                        clampIdleTimeoutMs(req.idle_timeout_ms),
                        trace_dir,
                        effective_persist_mode,
                        log_handles,
                    );
                } else {
                    try transports.executeHttpRequest(
                        allocator,
                        io,
                        session_transport,
                        transport_ctx,
                        &sess,
                        guard,
                        req.url,
                        req.headers,
                        req.body_json,
                        req.is_stream,
                        clampIdleTimeoutMs(req.idle_timeout_ms),
                        trace_dir,
                        effective_persist_mode,
                        log_handles,
                    );
                }
                if (sess.cancelled or (opts.control != null and opts.control.?.isCancelled())) {
                    pws.close(pws_alloc);
                    resetNetConnections(session_transport);
                }
                try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, log_handles);
            },

            .tool_exec => |t| {
                just_persisted_clean = false;
                if (parallel_tools > 1 and scfg.shell_mode != .persistent) {
                    const batch_n = sess.peekExecutableBashCount(parallel_tools);
                    if (batch_n > 1) {
                        try executeParallelBashBatch(
                            allocator,
                            io,
                            opts,
                            scfg,
                            loaded.env_policy,
                            &hook_cfg,
                            out_dir_opt,
                            trace_dir,
                            effective_persist_mode,
                            log_handles,
                            &sess,
                            pws,
                            session_transport,
                            &last_tool_exit,
                            child_handz_depth,
                            batch_n,
                        );
                        continue;
                    }
                }
                try executeToolAction(
                    allocator,
                    io,
                    opts,
                    scfg,
                    loaded.env_policy,
                    &hook_cfg,
                    out_dir_opt,
                    trace_dir,
                    effective_persist_mode,
                    log_handles,
                    &sess,
                    aproc,
                    persistent_shell,
                    pws,
                    session_transport,
                    &last_tool_exit,
                    child_handz_depth,
                    t,
                );
            },

            .done => |d| {
                just_persisted_clean = false;
                if (pending_switch_commit and d.status != .@"error" and sess.meta.model_calls > prior_model_calls) {
                    try commitProviderSwitchFiles(
                        allocator,
                        io,
                        opts.session_dir,
                        &sess,
                        &persist_state,
                        switched_provider,
                        effective_persist_mode,
                        &stat_cache,
                    );
                    pending_switch_commit = false;
                }
                if (hook_cfg.post_turn.len > 0) {
                    // Flush state before invoking `post_turn` so external evaluators see fresh disk files.
                    if (!pending_switch_commit) {
                        try config.persistSessionFiles(
                            allocator,
                            io,
                            opts.session_dir,
                            &sess,
                            &persist_state,
                            true,
                            true,
                            true,
                            effective_persist_mode,
                            false,
                            &stat_cache,
                        );
                    }
                    try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, log_handles);

                    var post_dec = runPostTurnHook(
                        allocator,
                        io,
                        &hook_cfg,
                        opts.session_dir,
                        scfg.workdir,
                        scfg.ephemeral,
                        d.status,
                        sess.meta.turn,
                        d.summary,
                        session_transport,
                        hook_ctx,
                    ) catch |err| blk: {
                        config.warnRunner(io, "post_turn hook failed", err);
                        break :blk exec.HookDecision{};
                    };
                    defer post_dec.deinit(allocator);

                    if ((d.status == .done or d.status == .replied) and
                        hook_continuations < MAX_HOOK_CONTINUATIONS and
                        (post_dec.kind == .@"continue" or post_dec.continue_requested) and
                        post_dec.message != null and
                        post_dec.message.?.len > 0)
                    {
                        hook_continuations += 1;
                        if (post_dec.note) |note| {
                            try sess.injectHarnessNote(note);
                        }
                        try sess.submit(post_dec.message.?, null, store.nowMs(io));
                        continue;
                    }
                }

                final_status = d.status;
                final_summary = try allocator.dupe(u8, d.summary);
                if (!opts.interactive) {
                    config.writeResultMarkdown(allocator, io, opts.session_dir, d.status, d.summary, effective_persist_mode);
                }
                if (!pending_switch_commit) {
                    try config.persistSessionFiles(
                        allocator,
                        io,
                        opts.session_dir,
                        &sess,
                        &persist_state,
                        true,
                        true,
                        true,
                        effective_persist_mode,
                        true,
                        &stat_cache,
                    );
                }
                try config.flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, log_handles);
                break;
            },
        }
    }

    return .{
        .status = final_status,
        .summary = final_summary,
        .meta = sess.meta,
        .model = try allocator.dupe(u8, sess.cfg.model),
        .session_dir = try allocator.dupe(u8, opts.session_dir),
    };
}

// =============================================================================
// Unit Tests
// =============================================================================

test {
    _ = config;
    _ = transports;
}

fn testWsReadHttpHead(allocator: Allocator, r: *Io.Reader) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    while (true) {
        const b = try r.takeByte();
        try out.append(allocator, b);
        if (out.items.len >= 4 and std.mem.eql(u8, out.items[out.items.len - 4 ..], "\r\n\r\n")) {
            return out.toOwnedSlice(allocator);
        }
    }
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
    while (true) {
        const act = try sess.step(now_ms);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptDisk(null, now_ms),
            .persist => {},
            .tool_exec => |t| try sess.feedToolResultWithCwd(t.call_id, "ok\n", 0, false, 0.01, "out.txt", null, now_ms),
            else => return act,
        }
    }
}

test "PersistentWs reuses 1 WebSocket across 2 turns and transparently reconnects after idle close" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Create isolated temp session directory for log/trace writes.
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

    // --- Subtest 1: Reuse 1 WebSocket connection across Turn 1 and Turn 2 (accept_count == 1) ---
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

                // Turn 1 frame on conn #1
                const f1 = try testWsReadTextFrame(ctx.alloc, &sr.interface);
                defer ctx.alloc.free(f1);
                try std.testing.expect(std.mem.indexOf(u8, f1, "\"response.create\"") != null);
                try testWsWriteTextFrame(&sw.interface, turn1_created);
                try testWsWriteTextFrame(&sw.interface, turn1_completed);

                // Turn 2 frame on the SAME conn #1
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

        const opts = RunOptions{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .steerable = true,
            .control = &ctrl,
        };
        const tctx = opts.toTransportContext();

        try sess.submit("hello ws", null, 1000);

        // Turn 1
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
            act1.http_request.url,
            act1.http_request.headers,
            act1.http_request.ws_create_frame.?,
            0,
            dirs.trace_dir,
            .durable,
            null,
        );
        try std.testing.expect(pws.client != null);
        try std.testing.expect(ctrl.active_ws == null);
        try std.testing.expect(!ctrl.ws_in_recv);
        try std.testing.expectEqual(@as(usize, 1), accept_count.load(.acquire));

        // Header change must invalidate `PersistentWs.matches`.
        const alt_name = try alloc.dupe(u8, "Authorization");
        defer alloc.free(alt_name);
        const alt_val = try alloc.dupe(u8, "Bearer tok_refreshed");
        defer alloc.free(alt_val);
        const alt_hdr = [_]pmod.Header{.{ .name = alt_name, .value = alt_val }};
        try std.testing.expect(!pws.matches(pws.url, transports.hashHeaders(&alt_hdr)));

        // Turn 2 (same URL + headers -> reuses conn #1)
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
            act2.http_request.url,
            act2.http_request.headers,
            act2.http_request.ws_create_frame.?,
            0,
            dirs.trace_dir,
            .durable,
            null,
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

    // --- Subtest 2: Server closes idle WS between Turn 1 and Turn 2 -> transparent single reconnect (accept_count == 2) ---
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
                // Connection #1: serve Turn 1, then close while idle between turns.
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

                // Connection #2: accept the client's transparent single reconnect for Turn 2.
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

        const opts = RunOptions{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .steerable = true,
            .control = &ctrl,
        };
        const tctx = opts.toTransportContext();

        try sess.submit("hello reconnect", null, 2000);

        // Turn 1
        const act1 = try stepUntilHttpOrDone(&sess, 2001);
        try std.testing.expect(act1 == .http_request);
        try transports.executeWsRequest(
            alloc,
            io,
            &pws,
            tctx,
            &sess,
            &ctrl.socket_guard,
            act1.http_request.url,
            act1.http_request.headers,
            act1.http_request.ws_create_frame.?,
            0,
            dirs.trace_dir,
            .durable,
            null,
        );
        try std.testing.expect(pws.client != null);

        // Let the server close the idle socket before Turn 2 starts.
        turn1_done.store(true, .release);
        while (!conn1_closed.load(.acquire)) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        io.sleep(.fromMilliseconds(5), .awake) catch {};

        // Turn 2: transparently detects dead idle WS and reconnects ONCE.
        const act2 = try stepUntilHttpOrDone(&sess, 2002);
        try std.testing.expect(act2 == .http_request);
        try transports.executeWsRequest(
            alloc,
            io,
            &pws,
            tctx,
            &sess,
            &ctrl.socket_guard,
            act2.http_request.url,
            act2.http_request.headers,
            act2.http_request.ws_create_frame.?,
            0,
            dirs.trace_dir,
            .durable,
            null,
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

    // First clean persist writes transcript.last_good.json and records its SHA-256.
    try config.persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, false, null);
    try std.testing.expect(persist_state.has_last_good_sha);
    const first_bytes = try store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024);
    defer alloc.free(first_bytes);
    try std.testing.expect(first_bytes.len > 0);

    // Remove the file and call persistSessionFiles again with unchanged transcript: must skip write.
    try Io.Dir.deleteFileAbsolute(io, lg_path);
    try config.persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, false, null);
    try std.testing.expectError(error.FileNotFound, store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024));

    // Modify transcript and persist again: SHA changed, so transcript.last_good.json IS rewritten.
    var p2 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"second\"}]}");
    defer p2.deinit();
    try sess.transcript.appendClone(p2.value);
    try config.persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, true, null);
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
    try config.persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, false, &stat_cache);
    try std.testing.expect(stat_cache.last_stat != null);
    // Immediately after write (<10 ms racy-clean window), stat cache conservatively falls back to SHA-256.
    try std.testing.expect(!stat_cache.isUnchanged(io, tr_path));
    // Once past the 10 ms racy-clean window, unchanged file hits stat cache in O(1).
    io.sleep(.fromMilliseconds(15), .awake) catch {};
    try std.testing.expect(stat_cache.isUnchanged(io, tr_path));

    // Unchanged file hits stat cache and skips reading/hashing disk.
    sess.phase = .before_call_check_edit;
    const hit1 = try config.checkTranscriptEdit(alloc, io, tr_path, &sess, .durable, &stat_cache);
    try std.testing.expect(hit1);
    try std.testing.expectEqual(@as(u64, 0), sess.meta.transcript_edits);

    // External atomic modification invalidates stat cache and is adopted cleanly.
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

    // Subsequent check past the racy-clean window hits the refreshed stat cache again.
    io.sleep(.fromMilliseconds(15), .awake) catch {};
    sess.phase = .before_call_check_edit;
    const hit3 = try config.checkTranscriptEdit(alloc, io, tr_path, &sess, .durable, &stat_cache);
    try std.testing.expect(hit3);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.transcript_edits);

    // Ephemeral mode skips disk completely even if disk changes.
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
            // Turn 1 -> bash tool call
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
            // Turn 2 -> verify bash output arrived and reply done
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

    // Verify ZERO new files or directories were created inside session_dir (only pre-existing config.json).
    var sdir = try Io.Dir.openDirAbsolute(io, session_dir, .{ .iterate = true });
    defer sdir.close(io);
    var entry_count: usize = 0;
    var it = sdir.iterate();
    while (try it.next(io)) |ent| {
        try std.testing.expectEqualStrings("config.json", ent.name);
        entry_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), entry_count);

    // Verify sibling trace directory was NOT created either.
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
            // Turn 1: set shell variable (non-exported local shell var proves same bash process!)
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
            // Turn 2: read shell variable back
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
            // Turn 3: verify Turn 2 returned warm_shell_9001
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
            // Turn 1: emit 4 bash calls of 300ms each (serial would be >= 1200ms).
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
            // Turn 2: verify elapsed < 1000ms and strict deterministic call_id order p0, p1, p2, p3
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
    // 4 x 300ms = 1200ms serial; <1000ms proves true parallel execution even while CI compiles concurrently.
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

    // Write user hooks into <home_dir>/config.json pointing to the AF_UNIX server.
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

    // Start mock LLM HTTP server.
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

    // AF_UNIX Hook server: serves pre_turn(1), pre_bash(1), post_bash(1), pre_turn(2), post_turn(1->continue), pre_turn(3), post_turn(2->allow) = 7 calls.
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
            // Turn 1: verify pre_turn model/effort/speed/note took effect ON THIS WIRE PAYLOAD!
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
            // Turn 2: verify post_bash replaced output & injected note (and raw secret was hidden!)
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
            // Turn 3: triggered by post_turn continuation!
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

test "cross-provider resume converts transcript.json and updates config.json across openai-responses -> anthropic -> openai-chat" {
    if (comptime !(build_options.enable_net and build_options.enable_responses and build_options.enable_anthropic and build_options.enable_chat)) return;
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
    const tr_path = try std.fmt.allocPrint(alloc, "{s}/transcript.json", .{session_dir});
    defer alloc.free(tr_path);
    const prompt_path = try std.fmt.allocPrint(alloc, "{s}/prompt.md", .{session_dir});
    defer alloc.free(prompt_path);
    const journal_path = try std.fmt.allocPrint(alloc, "{s}/log/journal.jsonl", .{session_dir});
    defer alloc.free(journal_path);

    // --- Turn 1: Initial session on openai-responses ---
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();

        const init_cfg = try std.fmt.allocPrint(
            alloc,
            "{{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"api_key_env\":\"OPENAI_API_KEY\",\"auth\":\"none\",\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"fast\",\"workdir\":\"{s}\",\"custom_preserved_flag\":\"keep_me_42\",\"compaction\":{{\"mode\":\"auto\",\"model_overrides\":{{\"anthropic/claude-opus-5-5\":{{\"mode\":\"mask_only\",\"threshold_tokens\":77777}}}}}}}}",
            .{ port, work_dir },
        );
        defer alloc.free(init_cfg);
        try store.writeFileAtomicOpts(alloc, io, cfg_path, init_cfg, false, false);

        const RespSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            saw_responses_path: std.atomic.Value(bool) = .init(false),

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

                if (std.mem.indexOf(u8, req.head, "POST /v1/responses ") != null) {
                    ctx.saw_responses_path.store(true, .release);
                }

                const resp =
                    "{\"id\":\"resp_t1\",\"status\":\"completed\"," ++
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"turn1 from responses\"}]}]," ++
                    "\"usage\":{\"input_tokens\":15,\"output_tokens\":6}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp);
            }
        };

        var sctx = RespSrv{ .srv = &srv, .io = io, .alloc = alloc };
        var f = try io.concurrent(RespSrv.run, .{&sctx});

        var out1 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = home_dir,
            .message = "hello turn 1",
            .interactive = true,
            .persist_mode_override = .fast,
            .ws_mode_override = .off,
        });
        defer out1.deinit(alloc);
        try f.await(io);

        try std.testing.expectEqual(harness.SessionStatus.replied, out1.status);
        try std.testing.expectEqualStrings("turn1 from responses", out1.summary);
        try std.testing.expect(sctx.saw_responses_path.load(.acquire));
    }

    // --- Turn 2: Cross-provider resume openai-responses -> anthropic ---
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const ant_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
        defer alloc.free(ant_base);

        const AntSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            wire_ok: std.atomic.Value(bool) = .init(false),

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

                var p = try json_util.parse(ctx.alloc, req.body);
                defer p.deinit();
                const model = json_util.getString(p.value, "model") orelse "";
                const max_tok = json_util.getInt(p.value, "max_tokens") orelse 0;
                const stream = json_util.getBool(p.value, "stream") orelse true;
                const hdr_val = testWsFindHeader(req.head, "X-Switch-Test") orelse "";

                if (std.mem.indexOf(u8, req.head, "POST /v1/messages ") != null and
                    std.mem.eql(u8, model, "claude-opus-5-5") and
                    max_tok == 4096 and
                    !stream and
                    std.mem.eql(u8, hdr_val, "ant-ok") and
                    std.mem.indexOf(u8, req.body, "hello turn 1") != null and
                    std.mem.indexOf(u8, req.body, "turn1 from responses") != null and
                    std.mem.indexOf(u8, req.body, "Anthropic Messages") != null and
                    std.mem.indexOf(u8, req.body, "continue on anthropic") != null)
                {
                    ctx.wire_ok.store(true, .release);
                }

                const resp =
                    "{\"id\":\"msg_t2\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\"," ++
                    "\"content\":[{\"type\":\"text\",\"text\":\"turn2 from anthropic\"}]," ++
                    "\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":30,\"output_tokens\":8}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp);
            }
        };

        var sctx = AntSrv{ .srv = &srv, .io = io, .alloc = alloc };
        var f = try io.concurrent(AntSrv.run, .{&sctx});

        const hname = try alloc.dupe(u8, "X-Switch-Test");
        defer alloc.free(hname);
        const hval = try alloc.dupe(u8, "ant-ok");
        defer alloc.free(hval);
        const hdrs = [_]pmod.Header{.{ .name = hname, .value = hval }};

        var out2 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = home_dir,
            .message = "continue on anthropic",
            .interactive = true,
            .persist_mode_override = .fast,
            .provider_override = .anthropic,
            .model_override = "claude-opus-5-5",
            .api_base_override = ant_base,
            .api_key_env_override = "CUSTOM_ANT_KEY",
            .auth_mode_override = .none,
            .no_stream_override = true,
            .max_output_tokens_override = 4096,
            .extra_headers_override = &hdrs,
        });
        defer out2.deinit(alloc);
        try f.await(io);

        try std.testing.expectEqual(harness.SessionStatus.replied, out2.status);
        try std.testing.expectEqualStrings("turn2 from anthropic", out2.summary);
        try std.testing.expectEqualStrings("claude-opus-5-5", out2.model);
        try std.testing.expect(sctx.wire_ok.load(.acquire));

        // Verify persisted config.json updated provider/model/api_base/api_key_env/auth AND preserved unrelated keys!
        const cfg_raw = try store.readFileAllocAuto(alloc, io, cfg_path, 1024 * 1024);
        defer alloc.free(cfg_raw);
        var cfg_p = try json_util.parse(alloc, cfg_raw);
        defer cfg_p.deinit();
        try std.testing.expectEqualStrings("anthropic", json_util.getString(cfg_p.value, "provider").?);
        try std.testing.expectEqualStrings("claude-opus-5-5", json_util.getString(cfg_p.value, "model").?);
        try std.testing.expectEqualStrings(ant_base, json_util.getString(cfg_p.value, "api_base").?);
        try std.testing.expectEqualStrings("CUSTOM_ANT_KEY", json_util.getString(cfg_p.value, "api_key_env").?);
        try std.testing.expectEqualStrings("none", json_util.getString(cfg_p.value, "auth").?);
        try std.testing.expectEqualStrings("keep_me_42", json_util.getString(cfg_p.value, "custom_preserved_flag").?);

        // Verify compaction & context_window resolve cleanly for the persisted Anthropic config.
        var check_arena = std.heap.ArenaAllocator.init(alloc);
        defer check_arena.deinit();
        const reloaded = try config.loadSessionConfig(check_arena.allocator(), io, .{
            .session_dir = session_dir,
        });
        try std.testing.expectEqual(pmod.ProviderKind.anthropic, reloaded.scfg.provider);
        try std.testing.expectEqual(core.compaction.CompactionMode.mask_only, reloaded.scfg.compaction.mode);
        try std.testing.expectEqual(@as(?u64, 77_777), reloaded.scfg.compaction.threshold_tokens);
        try std.testing.expectEqual(@as(?u64, 1_000_000), reloaded.scfg.context_window);

        // Verify transcript.json is valid JSON converted to Anthropic format and prompt.md + journal api_switch exist.
        const tr_raw = try store.readFileAllocAuto(alloc, io, tr_path, 1024 * 1024);
        defer alloc.free(tr_raw);
        var tr_p = try json_util.parse(alloc, tr_raw);
        defer tr_p.deinit();
        const tr_items = json_util.getArray(tr_p.value, "items").?;
        try std.testing.expect(tr_items.len >= 4);
        var saw_ant_text_block = false;
        for (tr_items) |item| {
            if (json_util.getArray(item, "content")) |blocks| {
                for (blocks) |blk| {
                    if (std.mem.eql(u8, json_util.getString(blk, "type") orelse "", "text") and
                        std.mem.eql(u8, json_util.getString(blk, "text") orelse "", "turn2 from anthropic"))
                    {
                        saw_ant_text_block = true;
                    }
                }
            }
        }
        try std.testing.expect(saw_ant_text_block);
        try std.testing.expect(std.mem.indexOf(u8, tr_raw, "\"output_text\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, tr_raw, "\"input_text\"") == null);

        const prompt_raw = try store.readFileAllocAuto(alloc, io, prompt_path, 1024 * 1024);
        defer alloc.free(prompt_raw);
        try std.testing.expect(prompt_raw.len > 0);

        const j_raw = try store.readFileAllocAuto(alloc, io, journal_path, 1024 * 1024);
        defer alloc.free(j_raw);
        try std.testing.expect(std.mem.indexOf(u8, j_raw, "\"kind\":\"api_switch\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, j_raw, "\"before\":\"openai-responses\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, j_raw, "\"after\":\"anthropic\"") != null);
    }

    // --- Turn 3: Cross-provider resume anthropic -> openai-chat ---
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const chat_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{port});
        defer alloc.free(chat_base);

        const ChatSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            wire_ok: std.atomic.Value(bool) = .init(false),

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

                var p = try json_util.parse(ctx.alloc, req.body);
                defer p.deinit();
                const model = json_util.getString(p.value, "model") orelse "";
                const msgs = json_util.getArray(p.value, "messages") orelse &.{};
                const first_role = if (msgs.len > 0) (json_util.getString(msgs[0], "role") orelse "") else "";

                if (std.mem.indexOf(u8, req.head, "POST /v1/chat/completions ") != null and
                    std.mem.eql(u8, model, "qwen-3.8-27b") and
                    std.mem.eql(u8, first_role, "system") and
                    std.mem.indexOf(u8, req.body, "hello turn 1") != null and
                    std.mem.indexOf(u8, req.body, "turn2 from anthropic") != null and
                    std.mem.indexOf(u8, req.body, "Chat Completions") != null and
                    std.mem.indexOf(u8, req.body, "finish on chat") != null)
                {
                    ctx.wire_ok.store(true, .release);
                }

                const resp =
                    "{\"id\":\"chatcmpl_t3\",\"object\":\"chat.completion\",\"model\":\"qwen-3.8-27b\"," ++
                    "\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"turn3 from chat\"},\"finish_reason\":\"stop\"}]," ++
                    "\"usage\":{\"prompt_tokens\":45,\"completion_tokens\":7,\"total_tokens\":52}}";
                try testWriteHttpJson(&sw.interface, "200 OK", resp);
            }
        };

        var sctx = ChatSrv{ .srv = &srv, .io = io, .alloc = alloc };
        var f = try io.concurrent(ChatSrv.run, .{&sctx});

        var out3 = try runSession(alloc, io, .{
            .session_dir = session_dir,
            .home_dir = home_dir,
            .message = "finish on chat",
            .interactive = true,
            .persist_mode_override = .fast,
            .provider_override = .openai_chat,
            .model_override = "qwen-3.8-27b",
            .api_base_override = chat_base,
            .auth_mode_override = .none,
            .no_stream_override = true,
        });
        defer out3.deinit(alloc);
        try f.await(io);

        try std.testing.expectEqual(harness.SessionStatus.replied, out3.status);
        try std.testing.expectEqualStrings("turn3 from chat", out3.summary);
        try std.testing.expectEqualStrings("qwen-3.8-27b", out3.model);
        try std.testing.expect(sctx.wire_ok.load(.acquire));

        const cfg_raw = try store.readFileAllocAuto(alloc, io, cfg_path, 1024 * 1024);
        defer alloc.free(cfg_raw);
        var cfg_p = try json_util.parse(alloc, cfg_raw);
        defer cfg_p.deinit();
        try std.testing.expectEqualStrings("openai-chat", json_util.getString(cfg_p.value, "provider").?);
        try std.testing.expectEqualStrings("qwen-3.8-27b", json_util.getString(cfg_p.value, "model").?);
        try std.testing.expectEqualStrings(chat_base, json_util.getString(cfg_p.value, "api_base").?);
        // `api_key_env_override` was omitted -> defaulted to openai-chat's default `OPENAI_API_KEY`.
        try std.testing.expectEqualStrings("OPENAI_API_KEY", json_util.getString(cfg_p.value, "api_key_env").?);
        try std.testing.expectEqualStrings("none", json_util.getString(cfg_p.value, "auth").?);
        try std.testing.expectEqualStrings("keep_me_42", json_util.getString(cfg_p.value, "custom_preserved_flag").?);

        const tr_raw = try store.readFileAllocAuto(alloc, io, tr_path, 1024 * 1024);
        defer alloc.free(tr_raw);
        var tr_p = try json_util.parse(alloc, tr_raw);
        defer tr_p.deinit();
        const tr_items = json_util.getArray(tr_p.value, "items").?;
        try std.testing.expect(tr_items.len >= 4);
        var saw_chat_reply = false;
        for (tr_items) |item| {
            if (std.mem.eql(u8, json_util.getString(item, "role") orelse "", "assistant") and
                std.mem.eql(u8, json_util.getString(item, "content") orelse "", "turn3 from chat"))
            {
                saw_chat_reply = true;
            }
        }
        try std.testing.expect(saw_chat_reply);
    }
}

test "SharedEngine zero-HTTP execution streams tokens, runs bash tool, frees result, and supports lock-free cancel" {
    if (comptime !build_options.enable_responses) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const MockState = struct {
        calls: std.atomic.Value(usize) = .init(0),
        frees: std.atomic.Value(usize) = .init(0),
        cancel_called: std.atomic.Value(bool) = .init(false),
        block_for_cancel: bool = false,
        in_generate: std.atomic.Value(bool) = .init(false),
        io: Io,

        fn versionFn() callconv(.c) [*:0]const u8 {
            return "mock-engine-1.0";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?engine_plugin.HzEngineHandle {
            return null;
        }
        fn destroyFn(_: engine_plugin.HzEngineHandle) callconv(.c) void {}
        fn cancelFn(h: engine_plugin.HzEngineHandle) callconv(.c) void {
            const st: *@This() = @ptrCast(@alignCast(h));
            st.cancel_called.store(true, .release);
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
            const n = st.calls.fetchAdd(1, .acq_rel) + 1;
            st.in_generate.store(true, .release);
            defer st.in_generate.store(false, .release);

            if (st.block_for_cancel) {
                while (!st.cancel_called.load(.acquire)) {
                    st.io.sleep(.fromMilliseconds(2), .awake) catch {};
                }
                if (params.on_token) |cb| {
                    const tok = "partial";
                    _ = cb(params.user_data, tok.ptr, tok.len, 0);
                }
                out.status = -1;
                return -1;
            }

            const msgs = params.messages_json_ptr[0..params.messages_json_len];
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
            const r2 = if (std.mem.indexOf(u8, msgs, "ENGINE_OUT_42") != null)
                "{\"id\":\"eng_2\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"engine done ok\"}]}],\"usage\":{\"input_tokens\":24,\"output_tokens\":5}}"
            else
                "{\"id\":\"eng_2\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"missing tool output\"}]}],\"usage\":{\"input_tokens\":24,\"output_tokens\":5}}";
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

    // 1. Happy path: 2-turn bash session over SharedEngine with zero HTTP and zero credentials.
    var st = MockState{ .io = io };
    var shared = engine_plugin.SharedEngine{
        .plugin = .{
            .lib = undefined,
            .version_fn = MockState.versionFn,
            .create_fn = MockState.createFn,
            .destroy_fn = MockState.destroyFn,
            .generate_fn = MockState.generateFn,
            .free_result_fn = MockState.freeResultFn,
            .cancel_fn = MockState.cancelFn,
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

    // 2. Lock-free cancel while generate_fn is blocked.
    st.block_for_cancel = true;
    st.cancel_called.store(false, .release);
    var ctrl = RunControl.init(alloc, io);
    defer ctrl.deinit();

    const Canceller = struct {
        st: *MockState,
        ctrl: *RunControl,
        io: Io,
        fn run(ctx: *@This()) void {
            while (!ctx.st.in_generate.load(.acquire)) {
                ctx.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            ctx.ctrl.cancel();
        }
    };
    var cctx = Canceller{ .st = &st, .ctrl = &ctrl, .io = io };
    var cancel_future = try io.concurrent(Canceller.run, .{&cctx});

    var cancel_outcome = try runSession(alloc, io, .{
        .session_dir = tmp_dir,
        .home_dir = tmp_dir,
        .message = "cancel me",
        .persist_mode_override = .ephemeral,
        .shared_engine = &shared,
        .control = &ctrl,
    });
    defer cancel_outcome.deinit(alloc);
    cancel_future.await(io);

    try std.testing.expect(st.cancel_called.load(.acquire));
    try std.testing.expectEqual(harness.SessionStatus.interrupted, cancel_outcome.status);
    try std.testing.expect(ctrl.active_engine == null);

    // 3. Audit fixes: null text_ptr in onToken, status == -2 engine cancel without RunControl,
    //    ephemeral /tmp 0700/0600 permissions, and persist_mode_override = .durable overriding config.json.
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
        // Must cancel immediately without looping into retries!
        try std.testing.expectEqual(@as(usize, 1), n2.calls.load(.acquire));

        // Ephemeral tool output must bypass /tmp completely (path == null -> pure in-memory capture).
        const ephem_info = try allocToolOutputPath(alloc, null, .ephemeral, 1, 1);
        defer ephem_info.cleanup(alloc);
        try std.testing.expect(ephem_info.path == null);

        // Durable mode still allocates a concrete per-turn output path under log/outputs.
        const durable_info = try allocToolOutputPath(alloc, tmp_dir, .durable, 1, 1);
        defer durable_info.cleanup(alloc);
        try std.testing.expect(durable_info.path != null);
        try std.testing.expect(std.mem.endsWith(u8, durable_info.path.?, "/t001_c1.txt"));

        // persist_mode_override = .durable overrides "fast" in config.json.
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

    // 1. Direct zero-reparse test: `body_json` is intentionally invalid JSON, proving `extractEngineParams`
    //    reads `system_prompt`, `wire_items_json`, `tools_json`, and `trace_frame` directly from `BuiltRequest`.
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
        var br = pmod.BuiltRequest{
            .arena = br_arena,
            .url = "",
            .headers = &.{},
            .body_json = "<<<INVALID JSON MUST NOT BE PARSED ON HOT PATH>>>",
            .trace_body = .null,
            .trace_frame = .{ .object = frame_obj },
            .wire_items_json = &wire_items,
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
        try std.testing.expectEqualStrings("direct-system-prompt-zero-reparse", extracted.prompt);
        try std.testing.expectEqualStrings(
            "[{\"role\":\"user\",\"content\":\"hello\"},{\"role\":\"assistant\",\"content\":\"hi\"}]",
            extracted.messages_json,
        );
        try std.testing.expectEqualStrings("[{\"type\":\"function\",\"function\":{\"name\":\"bash\"}}]", extracted.tools_json);
        try std.testing.expectEqual(@as(u32, 1024), extracted.max_tokens);
        try std.testing.expectApproxEqAbs(@as(f32, 0.35), extracted.temperature, 1e-5);

        // Fallback path when `wire_items_json` is empty parses `body_json`.
        const fallback_body = "{\"instructions\":\"fb-sys\",\"input\":[{\"role\":\"user\",\"content\":\"fb\"}],\"tools\":[{\"name\":\"bash\"}],\"max_output_tokens\":512,\"temperature\":0.2}";
        var br_fb = pmod.BuiltRequest{
            .arena = std.heap.ArenaAllocator.init(alloc),
            .url = "",
            .headers = &.{},
            .body_json = fallback_body,
            .trace_body = .null,
            .wire_items_json = &.{},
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
        try std.testing.expectEqualStrings("[{\"role\":\"user\",\"content\":\"fb\"}]", fb.messages_json);
        try std.testing.expectEqualStrings("[{\"name\":\"bash\"}]", fb.tools_json);
        try std.testing.expectEqual(@as(u32, 512), fb.max_tokens);
        try std.testing.expectApproxEqAbs(@as(f32, 0.2), fb.temperature, 1e-5);
    }

    // 2. Patching Anthropic usage accounts for uncached input_tokens + cache_read_input_tokens accurately.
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

    // 3. End-to-end SharedEngine (Responses) omitting `"usage"` -> surfaces GenerateResult token counts.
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
                const msgs = params.messages_json_ptr[0..params.messages_json_len];
                const tools = params.tools_json_ptr[0..params.tools_json_len];
                if (std.mem.indexOf(u8, prompt, "coding agent") != null and
                    msgs.len >= 2 and msgs[0] == '[' and msgs[msgs.len - 1] == ']' and
                    std.mem.indexOf(u8, msgs, "measure responses tokens") != null and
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

    // 4. End-to-end SharedEngine (Chat) returning zero `"usage"` -> patches Chat usage shape from GenerateResult.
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

    // 1. Huge i64 values clamp or reject out-of-range fields cleanly without @intCast panic.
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

    // 2. Negative values are ignored or safely clamped to min bounds.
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

    // 3. max_cost_usd ignores zero/negative/non-finite values and accepts finite positive values.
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

    // 4. Delegated core fields: `"pricing"` (USD per 1M tokens) and boolean modes.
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

    // 1. model_override changes effective model BEFORE compaction.model_overrides is resolved!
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

    // 2. CLI compaction/context/ephemeral/raw overrides take precedence over config.json & model_overrides.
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

    // 3. resolveCurrentDepth parses HANDZ_DEPTH cleanly and fails closed on malformed/overflow values.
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

    // 4. rehydrateToolOutputPaths streams log/journal.jsonl across chunk boundaries, skips >1MiB lines,
    //    handles trailing lines without '\n', and ignores malformed lines safely.
    const jpath = try std.fmt.allocPrint(alloc, "{s}/log/journal.jsonl", .{tmp_dir});
    defer alloc.free(jpath);
    var journal_buf: std.ArrayList(u8) = .empty;
    defer journal_buf.deinit(alloc);
    try journal_buf.appendSlice(alloc, "{not valid json}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":1.0,\"turn\":1,\"kind\":\"user\",\"text\":\"hi\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":2.0,\"turn\":1,\"kind\":\"tool_result\",\"call_id\":\"c_rehyd_1\",\"output\":\"/tmp/out1.txt\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":3.0,\"turn\":1,\"kind\":\"tool_result\",\"output\":\"/tmp/no_cid.txt\"}\n");
    // Padding > 16 KiB so the following valid entry spans chunk boundaries
    try journal_buf.appendSlice(alloc, "{\"ts\":4.0,\"kind\":\"user\",\"text\":\"");
    try journal_buf.appendNTimes(alloc, 'A', 20 * 1024);
    try journal_buf.appendSlice(alloc, "\"}\n");
    try journal_buf.appendSlice(alloc, "{\"ts\":5.0,\"turn\":2,\"kind\":\"tool_result\",\"call_id\":\"c_rehyd_2\",\"output\":\"/tmp/out2.txt\"}\n");
    // Oversized > 1 MiB line must be skipped cleanly without aborting subsequent lines
    try journal_buf.appendSlice(alloc, "{\"ts\":6.0,\"kind\":\"tool_result\",\"call_id\":\"c_too_big\",\"output\":\"/tmp/skip.txt\",\"blob\":\"");
    try journal_buf.appendNTimes(alloc, 'B', config.REHYDRATE_MAX_LINE_BYTES + 128);
    try journal_buf.appendSlice(alloc, "\"}\n");
    // Final valid entry WITHOUT trailing newline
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

    // 5. loadPriorState guards t0 against non-finite and out-of-i64-range float values.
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

    // 1. Initial persist writes transcript.json + initial transcript.last_good.json.
    try config.persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, false, &stat_cache);
    try std.testing.expect(store.fileExists(io, lg_path));

    // 2. Immediately (<10ms) with trust_recent_write=true -> hits exact stat cache (0 read-back / 0 SHA-256).
    sess.phase = .before_call_check_edit;
    const hit_fast = try config.checkTranscriptEditWithTrust(alloc, io, tr_path, &sess, .durable, &stat_cache, true);
    try std.testing.expect(hit_fast);
    try std.testing.expectEqual(@as(u64, 0), sess.meta.transcript_edits);

    // 3. Clean mid-turn append persist (`is_final = false`) skips redundant 2nd atomic write to last_good.json.
    try Io.Dir.deleteFileAbsolute(io, lg_path);
    var p2 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"mid\"}]}");
    defer p2.deinit();
    try sess.transcript.appendClone(p2.value);
    try config.persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, false, &stat_cache);
    try std.testing.expect(!store.fileExists(io, lg_path));

    // 4. External atomic edit right after our write MUST still be detected even when trust_recent_write=true!
    const edited = "{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"externally edited\"}]}]}\n";
    try store.writeFileAtomicOpts(alloc, io, tr_path, edited, false, false);
    sess.phase = .before_call_check_edit;
    const hit_after_edit = try config.checkTranscriptEditWithTrust(alloc, io, tr_path, &sess, .durable, &stat_cache, true);
    try std.testing.expect(!hit_after_edit);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.transcript_edits);
    try std.testing.expectEqual(@as(usize, 1), sess.transcript.items.items.len);

    // 5. Final persist flushes updated transcript.last_good.json once edit is cleared.
    sess.transcript.edited_pending = false;
    try config.persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, true, &stat_cache);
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

    // Keep-alive HTTP server serving 4 requests across 2 separate `runSession` turns on 1 TCP connection.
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

            // User Turn 1, Call 1 -> set non-exported shell variable in PersistentShell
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
            // User Turn 1, Call 2 -> reply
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
            // User Turn 2, Call 1 -> read shell variable back (proves same live bash process!)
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
            // User Turn 2, Call 2 -> verify GOT=alive_across_turns arrived and reply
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

    // User Turn 1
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
    }
    const shell_pid_turn1 = warm.persistent_shell.?.pid.?;

    // User Turn 2 using the SAME WarmSession: reuses HTTP keep-alive TCP socket, live Bash PID, and log handles!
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
    }

    try srv_future.await(io);
    try std.testing.expectEqual(@as(usize, 1), sctx.accept_count.load(.acquire));
    try std.testing.expect(sctx.saw_warm_var.load(.acquire));

    // Verify touch / isIdleExpired / resetForConfigChange lifecycle.
    warm.touch(io);
    try std.testing.expect(!warm.isIdleExpired(io, 60_000));
    try std.testing.expect(warm.isIdleExpired(io, 0));
    warm.resetForConfigChange();
    try std.testing.expect(warm.persistent_shell == null);
    try std.testing.expect(warm.log_handles.journal.file == null);
}
