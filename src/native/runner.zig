const std = @import("std");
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

const NoNetSocketGuard = struct {
    pub fn reset(_: *@This(), _: Io) void {}
    pub fn abort(_: *@This(), _: Io) void {}
};
const NetSocketGuard = if (build_options.enable_net) http.SocketGuard else NoNetSocketGuard;
const NetWsClientPtr = if (build_options.enable_net) ?*ws.WsClient else ?*anyopaque;

fn warnRunner(io: Io, context: []const u8, err: anyerror) void {
    var buf: [256]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.print("hz warning: {s}: {s}\n", .{ context, @errorName(err) }) catch return;
    w.interface.flush() catch {};
}

fn resetNetConnections(session_transport: *exec.HookTransport) void {
    if (comptime build_options.enable_net) {
        session_transport.resetConnections();
    }
}

pub const Value = json_util.Value;

pub const MAX_HOOK_CONTINUATIONS: u32 = 16;
pub const MAX_PARALLEL_TOOLS: u8 = 8;
const HOOK_OUTPUT_PREVIEW_BYTES: usize = 2048;

pub const EventSink = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, ev: *const harness.HarnessEvent) void,

    pub fn emit(self: EventSink, ev: *const harness.HarnessEvent) void {
        self.func(self.ctx, ev);
    }
};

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
    /// BEFORE `client.deinit()`, so `cancel()` / `steer()` never race destruction.
    active_ws: NetWsClientPtr = null,
    /// Protected by `mutex`. Only non-null while inside `executeEnginePluginRequest`; cleared under
    /// `mutex` in `defer` before returning or closing the engine.
    active_engine: ?*engine_plugin.SharedEngine = null,
    /// Protected by `mutex`. Non-empty only while a parallel bash batch is executing; cleared under
    /// `mutex` before worker handles go out of scope.
    active_parallel_procs: []exec.ActiveProcess = &.{},
    /// Protected by `mutex`. Only non-null while the runner thread is strictly blocked inside
    /// `client.recvText()` (`ws_in_recv == true`) and therefore not accessing `Session`.
    active_session: ?*harness.Session = null,
    ws_in_recv: bool = false,
    queued_steers: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: Allocator, io: Io) RunControl {
        return .{ .io = io, .allocator = allocator };
    }

    pub fn deinit(self: *RunControl) void {
        for (self.queued_steers.items) |s| self.allocator.free(s);
        self.queued_steers.deinit(self.allocator);
    }

    pub fn reset(self: *RunControl) void {
        self.cancelled.store(false, .seq_cst);
        self.socket_guard.reset(self.io);
        self.active_proc.reset();
    }

    pub fn isCancelled(self: *const RunControl) bool {
        return self.cancelled.load(.seq_cst);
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
        if (self.active_engine) |eng| {
            eng.cancel();
        }
        for (self.active_parallel_procs) |*ap| {
            ap.cancel();
        }
    }

    /// Queues a steering message. If the runner is currently blocked in a live Responses WebSocket
    /// `recvText()`, immediately constructs and sends `response.steer` while holding `mutex` (mutually
    /// exclusive with the runner thread touching `Session`); otherwise enqueues for the runner thread.
    pub fn steer(self: *RunControl, text: []const u8) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        if (comptime build_options.enable_net) {
            if (self.ws_in_recv) {
                if (self.active_session) |sess| {
                    const maybe_frame = try sess.queueSteer(text, null);
                    if (maybe_frame) |frame| {
                        defer self.allocator.free(frame);
                        if (self.active_ws) |client| {
                            // Best-effort live steer send: message is already queued in `sess.inbox`;
                            // any socket drop is observed and handled by the active recv loop.
                            client.sendText(frame) catch {};
                        }
                    }
                    return;
                }
            }
        }
        try self.queued_steers.append(self.allocator, try self.allocator.dupe(u8, text));
    }

    /// Drains any queued steers into `sess` on the runner thread (sending WS frames if `ws_client` is active).
    pub fn drainSteers(self: *RunControl, sess: *harness.Session, ws_client: NetWsClientPtr) !void {
        var batch: std.ArrayList([]u8) = .empty;
        defer {
            for (batch.items) |s| self.allocator.free(s);
            batch.deinit(self.allocator);
        }
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.queued_steers.items.len == 0) return;
            batch = self.queued_steers;
            self.queued_steers = .empty;
        }
        for (batch.items) |st| {
            if (try sess.queueSteer(st, null)) |frame| {
                defer self.allocator.free(frame);
                if (comptime build_options.enable_net) {
                    if (ws_client) |client| {
                        // Best-effort live steer send; recv loop handles transport errors.
                        client.sendText(frame) catch {};
                    }
                }
            }
        }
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
    engine_plugin_path: ?[]const u8 = null,
    engine_config_json: ?[]const u8 = null,
    shared_engine: ?*engine_plugin.SharedEngine = null,
};

const PersistentWs = if (build_options.enable_net) struct {
    client: ?ws.WsClient = null,
    url: []u8 = &.{},
    headers_hash: [32]u8 = @splat(0),

    fn init() @This() {
        return .{};
    }

    fn deinit(self: *@This(), allocator: Allocator) void {
        self.close(allocator);
    }

    fn close(self: *@This(), allocator: Allocator) void {
        if (self.client) |*c| {
            c.deinit();
            self.client = null;
        }
        if (self.url.len > 0) {
            allocator.free(self.url);
            self.url = &.{};
        }
        self.headers_hash = @splat(0);
    }

    fn matches(self: *const @This(), url: []const u8, headers_hash: [32]u8) bool {
        return self.client != null and
            std.mem.eql(u8, self.url, url) and
            std.mem.eql(u8, &self.headers_hash, &headers_hash);
    }
} else struct {
    fn init() @This() {
        return .{};
    }
    fn deinit(_: *@This(), _: Allocator) void {}
    fn close(_: *@This(), _: Allocator) void {}
};

fn hashHeaders(headers: []const pmod.Header) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (headers) |h| {
        var lens: [16]u8 = undefined;
        std.mem.writeInt(u64, lens[0..8], h.name.len, .little);
        std.mem.writeInt(u64, lens[8..16], h.value.len, .little);
        hasher.update(&lens);
        hasher.update(h.name);
        hasher.update(h.value);
    }
    return hasher.finalResult();
}

const PersistState = struct {
    last_good_sha: [32]u8 = @splat(0),
    has_last_good_sha: bool = false,

    fn initFromTranscript(tr: *const core.transcript.Transcript) PersistState {
        var ps: PersistState = .{};
        if (tr.last_good_json) |lg| {
            std.crypto.hash.sha2.Sha256.hash(lg, &ps.last_good_sha, .{});
            ps.has_last_good_sha = true;
        }
        return ps;
    }
};

/// Git-style racy-clean guard window: any file modified within the last 10 ms falls back to
/// full SHA-256 verification so rapid same-tick same-length in-place edits are never missed.
const RACY_CLEAN_WINDOW_NS: u96 = 10 * std.time.ns_per_ms;

/// O(1) stat-signature cache avoiding redundant full reads & SHA-256 hashes of `transcript.json`
/// when unchanged since our last write or read (guarded by `ctime_ns` + 10 ms racy-clean window).
const TranscriptStatCache = struct {
    last_stat: ?store.FileStatSig = null,

    fn update(self: *TranscriptStatCache, io: Io, tr_path: []const u8) void {
        self.last_stat = store.statFileSig(io, tr_path);
    }

    fn sigIsUnchanged(self: *const TranscriptStatCache, io: Io, cur: store.FileStatSig) bool {
        const prev = self.last_stat orelse return false;
        if (!prev.eql(cur)) return false;
        const now_ns: i96 = Io.Clock.real.now(io).nanoseconds;
        if (@abs(now_ns - cur.mtime_ns) < RACY_CLEAN_WINDOW_NS) return false;
        if (@abs(now_ns - cur.ctime_ns) < RACY_CLEAN_WINDOW_NS) return false;
        return true;
    }

    fn isUnchanged(self: *const TranscriptStatCache, io: Io, tr_path: []const u8) bool {
        const cur = store.statFileSig(io, tr_path) orelse return false;
        return self.sigIsUnchanged(io, cur);
    }
};

/// Lazily opened persistent append handles for `journal.jsonl`, `blobs.jsonl`, and `requests.jsonl`
/// (zero open/stat/close syscalls per flush; completely unused in `.ephemeral` mode).
const SessionLogHandles = struct {
    journal: store.AppendHandle = .{},
    blobs: store.AppendHandle = .{},
    requests: store.AppendHandle = .{},
    warned_journal: bool = false,
    warned_blobs: bool = false,
    warned_requests: bool = false,

    fn close(self: *SessionLogHandles, io: Io) void {
        self.journal.close(io);
        self.blobs.close(io);
        self.requests.close(io);
    }

    fn appendJournal(self: *SessionLogHandles, allocator: Allocator, io: Io, session_dir: []const u8, data: []const u8) void {
        if (data.len == 0) return;
        if (self.journal.file == null) {
            const jpath = std.fmt.allocPrint(allocator, "{s}/log/journal.jsonl", .{session_dir}) catch |err| {
                if (!self.warned_journal) {
                    warnRunner(io, "failed to allocate log/journal.jsonl path", err);
                    self.warned_journal = true;
                }
                return;
            };
            defer allocator.free(jpath);
            self.journal = store.AppendHandle.open(io, jpath) catch |err| {
                if (!self.warned_journal) {
                    warnRunner(io, "failed to open log/journal.jsonl", err);
                    self.warned_journal = true;
                }
                return;
            };
        }
        self.journal.append(io, data) catch |err| {
            if (!self.warned_journal) {
                warnRunner(io, "failed to append log/journal.jsonl", err);
                self.warned_journal = true;
            }
        };
    }

    fn appendBlobs(self: *SessionLogHandles, allocator: Allocator, io: Io, trace_dir: []const u8, data: []const u8) void {
        if (data.len == 0 or trace_dir.len == 0) return;
        if (self.blobs.file == null) {
            const bpath = std.fmt.allocPrint(allocator, "{s}/blobs.jsonl", .{trace_dir}) catch |err| {
                if (!self.warned_blobs) {
                    warnRunner(io, "failed to allocate trace/blobs.jsonl path", err);
                    self.warned_blobs = true;
                }
                return;
            };
            defer allocator.free(bpath);
            self.blobs = store.AppendHandle.open(io, bpath) catch |err| {
                if (!self.warned_blobs) {
                    warnRunner(io, "failed to open trace/blobs.jsonl", err);
                    self.warned_blobs = true;
                }
                return;
            };
        }
        self.blobs.append(io, data) catch |err| {
            if (!self.warned_blobs) {
                warnRunner(io, "failed to append trace/blobs.jsonl", err);
                self.warned_blobs = true;
            }
        };
    }

    fn appendRequests(self: *SessionLogHandles, allocator: Allocator, io: Io, trace_dir: []const u8, data: []const u8) void {
        if (data.len == 0 or trace_dir.len == 0) return;
        if (self.requests.file == null) {
            const rpath = std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{trace_dir}) catch |err| {
                if (!self.warned_requests) {
                    warnRunner(io, "failed to allocate trace/requests.jsonl path", err);
                    self.warned_requests = true;
                }
                return;
            };
            defer allocator.free(rpath);
            self.requests = store.AppendHandle.open(io, rpath) catch |err| {
                if (!self.warned_requests) {
                    warnRunner(io, "failed to open trace/requests.jsonl", err);
                    self.warned_requests = true;
                }
                return;
            };
        }
        self.requests.append(io, data) catch |err| {
            if (!self.warned_requests) {
                warnRunner(io, "failed to append trace/requests.jsonl", err);
                self.warned_requests = true;
            }
        };
    }
};

const SessionDirs = struct {
    out_dir: []u8,
    trace_dir: []u8,

    fn deinit(self: *SessionDirs, allocator: Allocator) void {
        allocator.free(self.out_dir);
        allocator.free(self.trace_dir);
    }
};

fn ensureSessionDirs(allocator: Allocator, io: Io, session_dir: []const u8) !SessionDirs {
    const log_dir = try std.fmt.allocPrint(allocator, "{s}/log", .{session_dir});
    defer allocator.free(log_dir);
    const out_dir = try std.fmt.allocPrint(allocator, "{s}/log/outputs", .{session_dir});
    errdefer allocator.free(out_dir);
    const state_dir = try std.fmt.allocPrint(allocator, "{s}/.state", .{session_dir});
    defer allocator.free(state_dir);
    const trace_dir = try store.traceDir(allocator, session_dir);
    errdefer allocator.free(trace_dir);

    try store.ensureDir(io, log_dir);
    try store.ensureDir(io, out_dir);
    try store.ensureDir(io, state_dir);
    try store.ensureDir(io, trace_dir);

    return .{
        .out_dir = out_dir,
        .trace_dir = trace_dir,
    };
}

const RunnerConfigExtra = struct {
    persist_mode: store.PersistMode = .durable,
    parallel_tools: u8 = 1,
    engine_plugin_path: ?[]const u8 = null,
    engine_config_json: ?[]const u8 = null,
};

const LoadedConfig = struct {
    scfg: harness.SessionConfig,
    env_policy: ?core.prompt.EnvPolicy,
    extra: RunnerConfigExtra,
};

fn clampParallelTools(n: u8) u8 {
    return std.math.clamp(n, 1, MAX_PARALLEL_TOOLS);
}

fn loadSessionConfig(ca: Allocator, io: Io, opts: RunOptions) !LoadedConfig {
    var scfg = harness.SessionConfig{
        .interactive = opts.interactive,
        .steerable = opts.steerable,
        .transcript_path = try std.fmt.allocPrint(ca, "{s}/transcript.json", .{opts.session_dir}),
        .user_name = resolveUserName(opts.environ_map),
    };

    var env_policy: ?core.prompt.EnvPolicy = null;
    var extra: RunnerConfigExtra = .{};
    const cfg_path = try std.fmt.allocPrint(ca, "{s}/config.json", .{opts.session_dir});
    if (store.readFileAllocAuto(ca, io, cfg_path, 4 * 1024 * 1024)) |cfg_raw| {
        if (json_util.parseLeaky(ca, cfg_raw)) |v| {
            try applyConfigFile(ca, io, &scfg, &env_policy, &extra, v);
        } else |err| {
            warnRunner(io, "failed to parse session config.json", err);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => warnRunner(io, "failed to read session config.json", err),
    }

    if (opts.model_override) |m| scfg.model = try ca.dupe(u8, m);
    if (opts.effort_override) |e| scfg.reasoning_effort = try ca.dupe(u8, e);
    if (opts.ws_mode_override) |wm| scfg.ws_mode = wm;
    if (opts.shell_mode_override) |sm| scfg.shell_mode = sm;
    if (opts.speed_override) |sp| scfg.speed = try ca.dupe(u8, sp);
    if (opts.service_tier_override) |st| scfg.service_tier = try ca.dupe(u8, st);
    if (opts.parallel_tools_override) |pt| extra.parallel_tools = clampParallelTools(pt);
    if (opts.engine_plugin_path) |ep| {
        if (ep.len > 0) extra.engine_plugin_path = try ca.dupe(u8, ep);
    }
    if (opts.engine_config_json) |ec| extra.engine_config_json = try ca.dupe(u8, ec);
    if (opts.persist_mode_override) |pm| extra.persist_mode = pm;

    const prompt_path = try std.fmt.allocPrint(ca, "{s}/prompt.md", .{opts.session_dir});
    if (store.readFileAllocAuto(ca, io, prompt_path, 1024 * 1024)) |p_raw| {
        scfg.prompt_template = p_raw;
    } else |_| {}

    return .{
        .scfg = scfg,
        .env_policy = env_policy,
        .extra = extra,
    };
}

fn loadPriorMetaAndSessionId(
    ca: Allocator,
    io: Io,
    session_dir: []const u8,
    persist_mode: store.PersistMode,
    scfg: *harness.SessionConfig,
) !?Value {
    var prior_meta: ?Value = null;
    if (persist_mode != .ephemeral) {
        const meta_path = try std.fmt.allocPrint(ca, "{s}/.state/meta.json", .{session_dir});
        if (store.readFileAllocAuto(ca, io, meta_path, 1024 * 1024)) |m_raw| {
            if (json_util.parseLeaky(ca, m_raw)) |mv| {
                if (mv == .object) prior_meta = mv;
            } else |err| {
                warnRunner(io, "failed to parse .state/meta.json", err);
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => warnRunner(io, "failed to read .state/meta.json", err),
        }
    }

    if (prior_meta) |pm| {
        if (json_util.getString(pm, "session_id")) |sid| {
            if (sid.len > 0) {
                scfg.session_id = sid;
                return prior_meta;
            }
        }
    }
    const fresh = store.generateUuidHex32(io);
    scfg.session_id = try ca.dupe(u8, &fresh);
    return prior_meta;
}

fn loadExistingCalltrace(allocator: Allocator, io: Io, trace_dir: []const u8, sess: *harness.Session) !void {
    const blobs_path = try std.fmt.allocPrint(allocator, "{s}/blobs.jsonl", .{trace_dir});
    defer allocator.free(blobs_path);
    const reqs_path = try std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{trace_dir});
    defer allocator.free(reqs_path);
    const b_raw = store.readFileAllocAuto(allocator, io, blobs_path, 64 * 1024 * 1024) catch null;
    defer if (b_raw) |b| allocator.free(b);
    const r_raw = store.readFileAllocAuto(allocator, io, reqs_path, 64 * 1024 * 1024) catch null;
    defer if (r_raw) |r| allocator.free(r);
    if (b_raw != null or r_raw != null) {
        try sess.trace.loadExisting(b_raw orelse "", r_raw orelse "");
    }
}

fn utf8HeadSlice(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

fn utf8TailSlice(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var start = s.len - max_bytes;
    while (start < s.len and (s[start] & 0xC0) == 0x80) : (start += 1) {}
    return s[start..];
}

fn checkTranscriptEdit(
    allocator: Allocator,
    io: Io,
    tr_path: []const u8,
    sess: *harness.Session,
    persist_mode: store.PersistMode,
    stat_cache: *TranscriptStatCache,
) !bool {
    const now = store.nowMs(io);
    if (persist_mode == .ephemeral) {
        try sess.feedTranscriptUnchanged(now);
        return true;
    }
    const cur = store.statFileSig(io, tr_path);
    if (cur) |c| {
        if (stat_cache.sigIsUnchanged(io, c)) {
            try sess.feedTranscriptUnchanged(now);
            return true;
        }
    } else {
        stat_cache.last_stat = null;
        try sess.feedTranscriptUnchanged(now);
        return false;
    }
    const disk = store.readFileAllocAuto(allocator, io, tr_path, 64 * 1024 * 1024) catch null;
    defer if (disk) |d| allocator.free(d);
    try sess.feedTranscriptDisk(disk, now);
    stat_cache.last_stat = if (disk != null) cur else null;
    return false;
}

fn runSessionStartHook(
    allocator: Allocator,
    io: Io,
    hook_cfg: *const exec.HookConfig,
    session_dir: []const u8,
    workdir: []const u8,
    session_transport: *exec.HookTransport,
    sess: *harness.Session,
) !void {
    if (hook_cfg.on_session_start.len == 0) return;
    const sid_name = std.fs.path.basename(std.mem.trimEnd(u8, session_dir, "/"));
    var pa = std.heap.ArenaAllocator.init(allocator);
    defer pa.deinit();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(pa.allocator(), &po, "session", sid_name);
    try json_util.putString(pa.allocator(), &po, "cwd", workdir);
    const pjson = try json_util.stringify(pa.allocator(), Value{ .object = po });
    var dec = exec.runHookEventStructured(
        allocator,
        io,
        hook_cfg.on_session_start,
        .on_session_start,
        pjson,
        workdir,
        session_transport,
    ) catch |err| {
        warnRunner(io, "on_session_start hook failed", err);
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
    return exec.runHookEventStructured(
        allocator,
        io,
        hook_cfg.pre_turn,
        .pre_turn,
        pjson,
        workdir,
        session_transport,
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
) !exec.HookDecision {
    if (hook_cfg.pre_bash.len == 0) return .{};
    var pa = std.heap.ArenaAllocator.init(allocator);
    defer pa.deinit();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(pa.allocator(), &po, "session", sid_name);
    try json_util.putString(pa.allocator(), &po, "cwd", workdir);
    try json_util.putString(pa.allocator(), &po, "command", command);
    const pjson = try json_util.stringify(pa.allocator(), Value{ .object = po });
    return exec.runHookEventStructured(
        allocator,
        io,
        hook_cfg.pre_bash,
        .pre_bash,
        pjson,
        workdir,
        session_transport,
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
    try json_util.putString(aa, &po, "output_head", utf8HeadSlice(bres.output, HOOK_OUTPUT_PREVIEW_BYTES));
    try json_util.putString(aa, &po, "output_tail", utf8TailSlice(bres.output, HOOK_OUTPUT_PREVIEW_BYTES));
    if (output_file_opt) |of| {
        try json_util.putString(aa, &po, "output_file", of);
    } else {
        try json_util.putValue(aa, &po, "output_file", .null);
    }
    const pjson = try json_util.stringify(aa, Value{ .object = po });
    return exec.runHookEventStructured(
        allocator,
        io,
        hook_cfg.post_bash,
        .post_bash,
        pjson,
        workdir,
        session_transport,
    );
}

fn runPostTurnHook(
    allocator: Allocator,
    io: Io,
    hook_cfg: *const exec.HookConfig,
    session_dir: []const u8,
    workdir: []const u8,
    status: harness.SessionStatus,
    turn: u64,
    summary: []const u8,
    session_transport: *exec.HookTransport,
) !exec.HookDecision {
    if (hook_cfg.post_turn.len == 0) return .{};
    const sid_name = std.fs.path.basename(std.mem.trimEnd(u8, session_dir, "/"));
    var pa = std.heap.ArenaAllocator.init(allocator);
    defer pa.deinit();
    const aa = pa.allocator();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &po, "session", sid_name);
    try json_util.putString(aa, &po, "cwd", workdir);
    try json_util.putString(aa, &po, "status", status.toString());
    try json_util.putInt(aa, &po, "turn", @intCast(turn));
    try json_util.putString(aa, &po, "summary", utf8HeadSlice(summary, 4096));
    const pjson = try json_util.stringify(aa, Value{ .object = po });
    return exec.runHookEventStructured(
        allocator,
        io,
        hook_cfg.post_turn,
        .post_turn,
        pjson,
        workdir,
        session_transport,
    );
}

const ToolOutputPath = struct {
    path: []u8,
    ephem_dir: ?[]u8 = null,

    fn isEphemeral(self: ToolOutputPath) bool {
        return self.ephem_dir != null;
    }

    fn cleanup(self: ToolOutputPath, allocator: Allocator, io: Io) void {
        if (self.ephem_dir) |ed| {
            store.deleteTreeAuto(io, ed);
            allocator.free(ed);
        }
        allocator.free(self.path);
    }
};

fn allocToolOutputPath(
    allocator: Allocator,
    io: Io,
    out_dir_opt: ?[]const u8,
    persist_mode: store.PersistMode,
    turn: u64,
    tool_index: u32,
) !ToolOutputPath {
    if (persist_mode == .ephemeral or out_dir_opt == null) {
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const ephem_dir = try std.fmt.allocPrint(allocator, "/tmp/hz-ephem-{s}", .{&hex});
        errdefer allocator.free(ephem_dir);

        try Io.Dir.createDirAbsolute(io, ephem_dir, Io.File.Permissions.fromMode(0o700));
        errdefer store.deleteTreeAuto(io, ephem_dir);

        const path = try std.fmt.allocPrint(allocator, "{s}/out.txt", .{ephem_dir});
        errdefer allocator.free(path);

        const f = try store.createFileAuto(io, path, .{
            .truncate = true,
            .read = false,
            .permissions = Io.File.Permissions.fromMode(0o600),
        });
        // Best-effort permission hardening (file was already created with 0o600;
        // some filesystems do not support fchmod).
        f.setPermissions(io, Io.File.Permissions.fromMode(0o600)) catch {};
        f.close(io);

        return .{
            .path = path,
            .ephem_dir = ephem_dir,
        };
    }
    return .{
        .path = try std.fmt.allocPrint(allocator, "{s}/t{d:0>3}_c{d}.txt", .{ out_dir_opt.?, turn, tool_index }),
        .ephem_dir = null,
    };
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
    t: @FieldType(harness.Action, "tool_exec"),
) !void {
    const sid_name = std.fs.path.basename(std.mem.trimEnd(u8, opts.session_dir, "/"));

    // Pre-bash structured hook (allow / block / rewrite / note)
    var pre_dec = try runPreBashHook(allocator, io, hook_cfg, sid_name, scfg.workdir, t.command, session_transport);
    defer pre_dec.deinit(allocator);
    if (pre_dec.note) |note| {
        try sess.injectHarnessNote(note);
    }
    if (pre_dec.kind == .block or pre_dec.kind == .stop) {
        const reason = pre_dec.reason orelse "hook blocked";
        const msg = try std.fmt.allocPrint(allocator, "bash: blocked by hook: {s}", .{reason});
        defer allocator.free(msg);
        try sess.feedToolRawResult(t.call_id, msg);
        try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);
        return;
    }
    const exec_command: []const u8 = if (pre_dec.kind == .rewrite and pre_dec.command != null)
        pre_dec.command.?
    else
        t.command;

    const out_info = try allocToolOutputPath(allocator, io, out_dir_opt, persist_mode, sess.meta.turn, t.tool_index);
    defer out_info.cleanup(allocator, io);

    aproc.reset();
    if (opts.control) |c| {
        if (c.isCancelled()) {
            pws.close(allocator);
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
        });

    if (bash_call_res) |bres_val| {
        var bres = bres_val;
        defer bres.deinit(allocator);

        if (bres.cancelled or (opts.control != null and opts.control.?.isCancelled())) {
            pws.close(allocator);
            resetNetConnections(session_transport);
            sess.cancel();
            return;
        }

        last_tool_exit.* = bres.exit_code;
        const reported_out_file: ?[]const u8 = if (out_info.isEphemeral()) null else out_info.path;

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
        ) catch |err| blk: {
            warnRunner(io, "post_bash hook failed", err);
            break :blk exec.HookDecision{};
        };
        defer post_dec.deinit(allocator);
        if (post_dec.note) |note| {
            try sess.injectHarnessNote(note);
        }
        const final_output: []const u8 = if (post_dec.kind == .replace and post_dec.output != null)
            post_dec.output.?
        else
            bres.output;

        try sess.feedToolResult(
            t.call_id,
            final_output,
            bres.exit_code,
            bres.timed_out,
            bres.duration_s,
            reported_out_file,
            store.nowMs(io),
        );
    } else |err| {
        const err_msg = try std.fmt.allocPrint(allocator, "bash: the tool call failed ({s})", .{@errorName(err)});
        defer allocator.free(err_msg);
        try sess.feedToolRawResult(t.call_id, err_msg);
    }
    try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);
}

const ParallelSlot = struct {
    call_id: []const u8 = "",
    orig_command: []const u8 = "",
    exec_command: []const u8 = "",
    owned_rewritten_cmd: ?[]u8 = null,
    blocked_msg: ?[]u8 = null,
    timeout_s: u32 = 120,
    tool_index: u32 = 0,
    out_info: ?ToolOutputPath = null,
    bash_res: ?exec.BashResult = null,
    bash_err: ?anyerror = null,

    fn deinit(self: *ParallelSlot, allocator: Allocator, io: Io) void {
        if (self.owned_rewritten_cmd) |c| allocator.free(c);
        if (self.blocked_msg) |m| allocator.free(m);
        if (self.out_info) |oi| oi.cleanup(allocator, io);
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

    fn run(ctx: *ParallelWorkerCtx) void {
        const oi = ctx.slot.out_info orelse {
            ctx.slot.bash_err = error.InvalidOutputPath;
            return;
        };
        if (exec.runBash(ctx.allocator, ctx.io, .{
            .command = ctx.slot.exec_command,
            .workdir = ctx.workdir,
            .output_file_path = oi.path,
            .session_dir = ctx.session_dir,
            .timeout_s = ctx.slot.timeout_s,
            .shell_mode = ctx.shell_mode,
            .env_policy = ctx.env_policy,
            .base_environ = ctx.base_environ,
            .active_proc = ctx.aproc,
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
    batch_n: usize,
) !void {
    const sid_name = std.fs.path.basename(std.mem.trimEnd(u8, opts.session_dir, "/"));
    const base_idx = sess.next_call_idx;
    const capped_n = @min(batch_n, @as(usize, MAX_PARALLEL_TOOLS));
    const batch = try sess.beginParallelBashBatch(capped_n, store.nowMs(io));
    if (batch.len == 0) return;

    // Emit all tool_start events before workers spawn.
    try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);

    var slots: [MAX_PARALLEL_TOOLS]ParallelSlot = @splat(.{});
    defer for (slots[0..batch.len]) |*s| s.deinit(allocator, io);

    // 1. Run pre_bash hooks sequentially in deterministic original order.
    var first_runnable: ?usize = null;
    for (batch, 0..) |call, i| {
        const slot = &slots[i];
        slot.call_id = call.call_id;
        slot.orig_command = call.command;
        slot.exec_command = call.command;
        slot.timeout_s = call.timeout_s;
        slot.tool_index = @intCast(base_idx + i + 1);

        var pre_dec = try runPreBashHook(allocator, io, hook_cfg, sid_name, scfg.workdir, call.command, session_transport);
        defer pre_dec.deinit(allocator);
        if (pre_dec.note) |note| {
            try sess.injectHarnessNote(note);
        }
        if (pre_dec.kind == .block or pre_dec.kind == .stop) {
            const reason = pre_dec.reason orelse "hook blocked";
            slot.blocked_msg = try std.fmt.allocPrint(allocator, "bash: blocked by hook: {s}", .{reason});
            continue;
        }
        if (pre_dec.kind == .rewrite and pre_dec.command != null) {
            slot.owned_rewritten_cmd = pre_dec.command;
            pre_dec.command = null;
            slot.exec_command = slot.owned_rewritten_cmd.?;
        }
        slot.out_info = try allocToolOutputPath(allocator, io, out_dir_opt, persist_mode, sess.meta.turn, slot.tool_index);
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
                pws.close(allocator);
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
        pws.close(allocator);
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
            const reported_out_file: ?[]const u8 = if (slot.out_info) |oi|
                (if (oi.isEphemeral()) null else oi.path)
            else
                null;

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
            ) catch |err| blk: {
                warnRunner(io, "post_bash hook failed", err);
                break :blk exec.HookDecision{};
            };
            defer post_dec.deinit(allocator);
            if (post_dec.note) |note| {
                try sess.injectHarnessNote(note);
            }
            const final_output: []const u8 = if (post_dec.kind == .replace and post_dec.output != null)
                post_dec.output.?
            else
                bres.output;

            try sess.feedToolResult(
                slot.call_id,
                final_output,
                bres.exit_code,
                bres.timed_out,
                bres.duration_s,
                reported_out_file,
                store.nowMs(io),
            );
        }
    }
    try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);
}

fn writeResultMarkdown(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    status: harness.SessionStatus,
    summary: []const u8,
    persist_mode: store.PersistMode,
) void {
    if (persist_mode == .ephemeral) return;
    const res_path = std.fmt.allocPrint(allocator, "{s}/log/result.md", .{session_dir}) catch |err| {
        warnRunner(io, "failed to allocate log/result.md path", err);
        return;
    };
    defer allocator.free(res_path);
    const res_md = std.fmt.allocPrint(allocator, "# {s}\n\n{s}\n", .{ status.toString(), summary }) catch |err| {
        warnRunner(io, "failed to format log/result.md", err);
        return;
    };
    defer allocator.free(res_md);
    store.writeFileAtomicOpts(allocator, io, res_path, res_md, false, persist_mode == .durable) catch |err| {
        warnRunner(io, "failed to write log/result.md", err);
    };
}

/// Drives `core.harness.Session` against real disk, HTTP/TLS/`AF_UNIX`, WebSocket, EnginePlugin, `bash`, auth, and hooks.
pub fn runSession(allocator: Allocator, io: Io, opts: RunOptions) !RunOutcome {
    // 1. Arena holding config strings, prompt template, extra headers, accounts for the session's lifetime.
    //    Load config first so `.ephemeral` mode skips advisory locking and directory creation entirely.
    var cfg_arena = std.heap.ArenaAllocator.init(allocator);
    defer cfg_arena.deinit();
    var loaded = try loadSessionConfig(cfg_arena.allocator(), io, opts);
    var scfg = &loaded.scfg;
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
        dirs = try ensureSessionDirs(allocator, io, opts.session_dir);
    }
    defer if (dirs) |*d| d.deinit(allocator);
    const out_dir_opt: ?[]const u8 = if (dirs) |d| d.out_dir else null;
    const trace_dir: []const u8 = if (dirs) |d| d.trace_dir else "";

    const prior_meta = try loadPriorMetaAndSessionId(
        cfg_arena.allocator(),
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

    // Resolve credentials via AuthStore (bypassed for local zero-HTTP EnginePlugin sessions)
    const auth_store = auth.AuthStore.init(allocator, io, opts.home_dir, opts.environ_map);
    var creds: auth.ResolvedCreds = if (active_eng != null)
        .{ .token = null, .auth_kind = "engine_plugin", .is_chatgpt_plan = false }
    else
        auth_store.resolveCredentials(
            scfg.provider,
            scfg.auth_mode,
            if (scfg.api_base.len > 0) scfg.api_base else scfg.provider.defaultApiBase(),
            scfg.api_key_env,
            false,
        ) catch |err| switch (err) {
            error.NeedLogin => {
                return .{
                    .status = .@"error",
                    .summary = try allocator.dupe(u8, "Not signed in with ChatGPT; run `hz login` or configure an API key."),
                    .meta = .{},
                    .model = try allocator.dupe(u8, scfg.model),
                    .session_dir = try allocator.dupe(u8, opts.session_dir),
                };
            },
            else => return err,
        };
    defer creds.deinit(allocator);

    scfg.token = creds.token;
    scfg.auth_kind = creds.auth_kind;
    scfg.is_chatgpt_plan = creds.is_chatgpt_plan;

    // Anthropic local image path materializer hook
    var img_ctx = store.ImageLoaderCtx{ .io = io, .workdir = scfg.workdir };
    scfg.image_loader_ctx = @ptrCast(&img_ctx);
    scfg.image_loader_fn = store.loadImageForAnthropic;

    // 4. Initialize Sans-IO Session, O(1) stat cache & log handles, restore prior state & calltrace
    var sess = try harness.Session.init(allocator, scfg.*, store.nowMs(io));
    defer sess.deinit();

    var stat_cache: TranscriptStatCache = .{};
    var log_handles: SessionLogHandles = .{};
    defer log_handles.close(io);

    const resumed = if (effective_persist_mode != .ephemeral)
        try loadPriorState(allocator, io, opts.session_dir, prior_meta, &sess, &stat_cache)
    else
        false;
    var persist_state = PersistState.initFromTranscript(&sess.transcript);
    if (effective_persist_mode != .ephemeral and trace_dir.len > 0) {
        try loadExistingCalltrace(allocator, io, trace_dir, &sess);
    }

    // Persistent session-scoped HTTP keep-alive pool, Responses WebSocket handle, and optional PersistentShell.
    var session_transport: exec.HookTransport = if (comptime build_options.enable_net)
        http.SessionTransport.init(allocator, io, opts.environ_map)
    else
        .{};
    defer if (comptime build_options.enable_net) session_transport.deinit();
    var pws = PersistentWs.init();
    defer pws.deinit(allocator);

    var persistent_shell: ?exec.PersistentShell = if (scfg.shell_mode == .persistent)
        exec.PersistentShell.init(allocator, io, scfg.workdir, opts.session_dir, loaded.env_policy, opts.environ_map)
    else
        null;
    defer if (persistent_shell) |*ps| ps.deinit();

    // Load user lifecycle hooks strictly from `~/.handz/config.json` (never from a repository!)
    var hook_cfg = exec.HookConfig.loadFromHome(allocator, io, opts.home_dir) catch |err| blk: {
        warnRunner(io, "failed to load hooks from config.json", err);
        break :blk exec.HookConfig{};
    };
    defer hook_cfg.deinit(allocator);
    try runSessionStartHook(allocator, io, &hook_cfg, opts.session_dir, scfg.workdir, &session_transport, &sess);

    var local_guard = NetSocketGuard{};
    var local_proc = exec.ActiveProcess{};
    const guard: *NetSocketGuard = if (opts.control) |c| &c.socket_guard else &local_guard;
    const aproc: *exec.ActiveProcess = if (opts.control) |c| &c.active_proc else &local_proc;

    // Wire RunControl if provided. Callers reset RunControl before spawning a new turn
    // so an early cancel() arriving immediately after spawn is never lost here.
    if (opts.control) |ctrl| {
        if (ctrl.isCancelled()) {
            pws.close(allocator);
            resetNetConnections(&session_transport);
            sess.cancel();
        }
        try ctrl.drainSteers(&sess, null);
    }
    defer if (opts.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.ws_in_recv = false;
        ctrl.active_session = null;
        ctrl.active_ws = null;
        ctrl.active_engine = null;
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

    while (true) {
        if (opts.control) |c| {
            if (c.isCancelled()) {
                pws.close(allocator);
                resetNetConnections(&session_transport);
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
                var dec = runPreTurnHook(
                    allocator,
                    io,
                    &hook_cfg,
                    opts.session_dir,
                    scfg.workdir,
                    &sess,
                    upcoming_turn,
                    last_tool_exit,
                    &session_transport,
                ) catch |err| blk: {
                    warnRunner(io, "pre_turn hook failed", err);
                    break :blk exec.HookDecision{};
                };
                defer dec.deinit(allocator);

                if (dec.kind == .stop or dec.kind == .block) {
                    const reason = dec.reason orelse "stopped by pre_turn hook";
                    final_status = if (opts.interactive) .replied else .done;
                    final_summary = try allocator.dupe(u8, reason);
                    try sess.stopWith(final_status, final_summary, store.nowMs(io));
                    if (!opts.interactive) {
                        writeResultMarkdown(allocator, io, opts.session_dir, final_status, final_summary, effective_persist_mode);
                    }
                    try persistSessionFiles(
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
                    try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, &log_handles);
                    break;
                }

                if (dec.model != null or dec.effort != null or dec.speed != null or dec.service_tier != null) {
                    try sess.applyTurnOverrides(dec.model, dec.effort, dec.speed, dec.service_tier);
                }
                if (dec.note) |note| {
                    try sess.injectHarnessNote(note);
                }
                if (dec.kind == .compact) {
                    _ = try sess.triggerProactiveCompaction(store.nowMs(io));
                }
            }
        }

        const act = try sess.step(store.nowMs(io));
        try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, &log_handles);

        switch (act) {
            .idle => break,

            .check_transcript_edit => {
                _ = try checkTranscriptEdit(allocator, io, scfg.transcript_path, &sess, effective_persist_mode, &stat_cache);
                try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, &log_handles);
            },

            .need_auth_refresh => {
                pws.close(allocator);
                resetNetConnections(&session_transport);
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
                try persistSessionFiles(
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
                try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, &log_handles);
            },

            .sleep => |sl| {
                // Interruptible sleep in 25ms slices so cancel() returns immediately
                var remaining: u64 = sl.wait_ms;
                while (remaining > 0) {
                    if (opts.control) |c| {
                        if (c.isCancelled()) {
                            pws.close(allocator);
                            resetNetConnections(&session_transport);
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
                if (active_eng) |eng| {
                    try executeEnginePluginRequest(
                        allocator,
                        io,
                        eng,
                        opts,
                        &sess,
                        req.body_json,
                        trace_dir,
                        effective_persist_mode,
                        &log_handles,
                    );
                } else if (comptime !build_options.enable_net) {
                    return error.NetworkDisabled;
                } else if (req.use_ws) {
                    try executeWsRequest(
                        allocator,
                        io,
                        &pws,
                        opts,
                        &sess,
                        guard,
                        req.url,
                        req.headers,
                        req.ws_create_frame.?,
                        trace_dir,
                        effective_persist_mode,
                        &log_handles,
                    );
                } else {
                    try executeHttpRequest(
                        allocator,
                        io,
                        &session_transport,
                        opts,
                        &sess,
                        guard,
                        req.url,
                        req.headers,
                        req.body_json,
                        req.is_stream,
                        trace_dir,
                        effective_persist_mode,
                        &log_handles,
                    );
                }
                if (sess.cancelled or (opts.control != null and opts.control.?.isCancelled())) {
                    pws.close(allocator);
                    resetNetConnections(&session_transport);
                }
                try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, &log_handles);
            },

            .tool_exec => |t| {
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
                            &log_handles,
                            &sess,
                            &pws,
                            &session_transport,
                            &last_tool_exit,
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
                    &log_handles,
                    &sess,
                    aproc,
                    &persistent_shell,
                    &pws,
                    &session_transport,
                    &last_tool_exit,
                    t,
                );
            },

            .done => |d| {
                if (hook_cfg.post_turn.len > 0) {
                    // Flush state before invoking `post_turn` so external evaluators see fresh disk files.
                    try persistSessionFiles(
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
                    try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, &log_handles);

                    var post_dec = runPostTurnHook(
                        allocator,
                        io,
                        &hook_cfg,
                        opts.session_dir,
                        scfg.workdir,
                        d.status,
                        sess.meta.turn,
                        d.summary,
                        &session_transport,
                    ) catch |err| blk: {
                        warnRunner(io, "post_turn hook failed", err);
                        break :blk exec.HookDecision{};
                    };
                    defer post_dec.deinit(allocator);

                    if ((d.status == .done or d.status == .replied) and
                        hook_continuations < MAX_HOOK_CONTINUATIONS and
                        post_dec.kind == .@"continue" and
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
                    writeResultMarkdown(allocator, io, opts.session_dir, d.status, d.summary, effective_persist_mode);
                }
                try persistSessionFiles(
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
                try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, &sess, opts.sink, effective_persist_mode, &log_handles);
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

const SseStreamBridge = struct {
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    trace_dir: []const u8,
    sess: *harness.Session,
    sink: ?EventSink,
    control: ?*RunControl,
    persist_mode: store.PersistMode,
    log_handles: ?*SessionLogHandles,

    fn onChunk(ctx_ptr: *anyopaque, chunk: []const u8) anyerror!void {
        const self: *SseStreamBridge = @ptrCast(@alignCast(ctx_ptr));
        if (self.control) |c| {
            if (c.isCancelled()) {
                self.sess.cancel();
                return error.Cancelled;
            }
            try c.drainSteers(self.sess, null);
        }
        try self.sess.feedSseChunk(chunk, store.nowMs(self.io));
        try flushEventsAndLogs(
            self.allocator,
            self.io,
            self.session_dir,
            self.trace_dir,
            self.sess,
            self.sink,
            self.persist_mode,
            self.log_handles,
        );
    }
};

fn executeHttpRequest(
    allocator: Allocator,
    io: Io,
    transport: *http.SessionTransport,
    opts: RunOptions,
    sess: *harness.Session,
    guard: *http.SocketGuard,
    url: []const u8,
    headers: []const pmod.Header,
    body_json: []const u8,
    is_stream: bool,
    trace_dir: []const u8,
    persist_mode: store.PersistMode,
    log_handles: ?*SessionLogHandles,
) !void {
    if (opts.control) |c| {
        if (c.isCancelled()) {
            transport.resetConnections();
            sess.cancel();
            return;
        }
    }
    guard.reset(io);
    if (opts.control) |c| {
        if (c.isCancelled()) {
            transport.resetConnections();
            sess.cancel();
            return;
        }
    }

    var bridge = SseStreamBridge{
        .allocator = allocator,
        .io = io,
        .session_dir = opts.session_dir,
        .trace_dir = trace_dir,
        .sess = sess,
        .sink = opts.sink,
        .control = opts.control,
        .persist_mode = persist_mode,
        .log_handles = log_handles,
    };
    const cb = http.ChunkCallback{
        .ctx = @ptrCast(&bridge),
        .func = SseStreamBridge.onChunk,
    };

    const res = transport.post(url, headers, body_json, is_stream, guard, if (is_stream) cb else null);
    if (res) |resp_val| {
        var resp = resp_val;
        defer resp.deinit(allocator);
        if (resp.streamed) {
            try sess.feedSseEof(resp.retry_after, store.nowMs(io));
        } else {
            try sess.feedHttpResponse(resp.status, resp.retry_after, resp.body, store.nowMs(io));
        }
    } else |err| {
        if (err == error.Cancelled or (opts.control != null and opts.control.?.isCancelled())) {
            transport.resetConnections();
            sess.cancel();
            return;
        }
        if (err == error.TlsDisabled or err == error.NetworkDisabled) {
            return err;
        }
        const nk = http.classifyNetworkError(err);
        try sess.feedNetworkError(nk, @errorName(err), store.nowMs(io));
    }
}

const ExtractedEngineParams = struct {
    prompt: []const u8,
    messages_json: []const u8,
    tools_json: []const u8,
    max_tokens: u32,
    temperature: f32,
};

fn extractEngineParams(aa: Allocator, sess: *const harness.Session, body_json: []const u8) !ExtractedEngineParams {
    var prompt: []const u8 = sess.rendered_prompt;
    var messages_json: []const u8 = body_json;
    var tools_json: []const u8 = "[]";
    var max_tokens: u32 = if (sess.cfg.max_output_tokens) |mt|
        @intCast(@min(mt, std.math.maxInt(u32)))
    else
        0;
    var temperature: f32 = 0.0;

    if (json_util.parseLeaky(aa, body_json)) |root| {
        if (root == .object) {
            if (root.object.get("instructions")) |iv| {
                if (iv == .string) prompt = iv.string;
            } else if (root.object.get("system")) |sv| {
                switch (sv) {
                    .string => |s| prompt = s,
                    .array => |arr| {
                        var joined: std.ArrayList(u8) = .empty;
                        for (arr.items) |part| {
                            if (json_util.getString(part, "text")) |t| {
                                if (joined.items.len > 0) try joined.append(aa, '\n');
                                try joined.appendSlice(aa, t);
                            }
                        }
                        if (joined.items.len > 0) prompt = joined.items;
                    },
                    else => {},
                }
            }

            if (root.object.get("input")) |inp| {
                if (json_util.stringify(aa, inp)) |s| {
                    messages_json = s;
                } else |_| {}
            } else if (root.object.get("messages")) |msgs| {
                if (json_util.stringify(aa, msgs)) |s| {
                    messages_json = s;
                } else |_| {}
            }

            if (root.object.get("tools")) |tv| {
                if (json_util.stringify(aa, tv)) |s| {
                    tools_json = s;
                } else |_| {}
            }

            if (json_util.getInt(root, "max_output_tokens") orelse
                json_util.getInt(root, "max_completion_tokens") orelse
                json_util.getInt(root, "max_tokens")) |mt|
            {
                if (mt > 0) {
                    max_tokens = @intCast(@min(@as(u64, @intCast(mt)), std.math.maxInt(u32)));
                }
            }

            if (json_util.getFloat(root, "temperature")) |temp| {
                if (std.math.isFinite(temp)) {
                    temperature = @floatCast(temp);
                }
            }
        }
    } else |_| {}

    return .{
        .prompt = prompt,
        .messages_json = messages_json,
        .tools_json = tools_json,
        .max_tokens = max_tokens,
        .temperature = temperature,
    };
}

const EngineTokenCtx = struct {
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    trace_dir: []const u8,
    sess: *harness.Session,
    sink: ?EventSink,
    control: ?*RunControl,
    persist_mode: store.PersistMode,
    log_handles: ?*SessionLogHandles,
    cancelled: bool = false,

    fn onToken(
        user_data: ?*anyopaque,
        text_ptr: ?[*]const u8,
        text_len: usize,
        is_reasoning: u8,
    ) callconv(.c) c_int {
        const ctx: *EngineTokenCtx = @ptrCast(@alignCast(user_data orelse return 0));
        if (ctx.control) |ctrl| {
            if (ctrl.isCancelled()) {
                ctx.cancelled = true;
                return 1;
            }
        }
        const ptr = text_ptr orelse return 0;
        if (text_len == 0) return 0;
        ctx.sess.emitStreamDelta(ptr[0..text_len], is_reasoning != 0) catch |err| {
            warnRunner(ctx.io, "failed to emit engine stream delta", err);
        };
        flushEventsAndLogs(
            ctx.allocator,
            ctx.io,
            ctx.session_dir,
            ctx.trace_dir,
            ctx.sess,
            ctx.sink,
            ctx.persist_mode,
            ctx.log_handles,
        ) catch |err| {
            warnRunner(ctx.io, "failed to flush events/logs during engine streaming", err);
        };
        if (ctx.control) |ctrl| {
            if (ctrl.isCancelled()) {
                ctx.cancelled = true;
                return 1;
            }
        }
        return 0;
    }
};

fn executeEnginePluginRequest(
    allocator: Allocator,
    io: Io,
    eng: *engine_plugin.SharedEngine,
    opts: RunOptions,
    sess: *harness.Session,
    body_json: []const u8,
    trace_dir: []const u8,
    persist_mode: store.PersistMode,
    log_handles: ?*SessionLogHandles,
) !void {
    if (opts.control) |ctrl| {
        if (ctrl.isCancelled()) {
            sess.cancel();
            return;
        }
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const extracted = try extractEngineParams(scratch.allocator(), sess, body_json);

    var tctx = EngineTokenCtx{
        .allocator = allocator,
        .io = io,
        .session_dir = opts.session_dir,
        .trace_dir = trace_dir,
        .sess = sess,
        .sink = opts.sink,
        .control = opts.control,
        .persist_mode = persist_mode,
        .log_handles = log_handles,
    };

    const params = engine_plugin.GenerateParams{
        .prompt_ptr = extracted.prompt.ptr,
        .prompt_len = extracted.prompt.len,
        .messages_json_ptr = extracted.messages_json.ptr,
        .messages_json_len = extracted.messages_json.len,
        .tools_json_ptr = extracted.tools_json.ptr,
        .tools_json_len = extracted.tools_json.len,
        .max_tokens = extracted.max_tokens,
        .temperature = extracted.temperature,
        .on_token = EngineTokenCtx.onToken,
        .user_data = @ptrCast(&tctx),
    };

    // Check cancellation before blocking on `eng.mutex`.
    if (opts.control) |ctrl| {
        if (ctrl.isCancelled()) {
            sess.cancel();
            return;
        }
    }

    // Serialize `generate_fn` per SharedEngine handle while keeping `eng.cancel()` strictly lock-free.
    eng.mutex.lockUncancelable(io);
    defer eng.mutex.unlock(io);

    // Re-check cancellation immediately after acquiring `eng.mutex`, and only register
    // `ctrl.active_engine` while holding `eng.mutex`. LIFO defer clears `ctrl.active_engine`
    // under `ctrl.mutex` BEFORE `eng.mutex` is released.
    if (opts.control) |ctrl| {
        if (ctrl.isCancelled()) {
            sess.cancel();
            return;
        }
        ctrl.mutex.lockUncancelable(io);
        const cancelled = ctrl.isCancelled();
        if (!cancelled) {
            ctrl.active_engine = eng;
        }
        ctrl.mutex.unlock(io);
        if (cancelled) {
            sess.cancel();
            return;
        }
    }
    defer if (opts.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.active_engine = null;
        ctrl.mutex.unlock(io);
    };

    var result = std.mem.zeroes(engine_plugin.GenerateResult);
    const call_rc = eng.plugin.generate_fn(eng.handle, &params, &result);
    defer if (result.response_json_ptr != null) {
        if (eng.plugin.free_result_fn) |free_fn| {
            free_fn(eng.handle, &result);
        }
    };

    // Clear active_engine immediately after generate_fn finishes (still holding `eng.mutex`).
    if (opts.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.active_engine = null;
        ctrl.mutex.unlock(io);
    }

    if (tctx.cancelled or
        result.status == -2 or
        call_rc == -2 or
        (opts.control != null and opts.control.?.isCancelled()))
    {
        sess.cancel();
        return;
    }

    if (call_rc == 0 and result.status == 0 and result.response_json_ptr != null and result.response_json_len > 0) {
        const resp_json = result.response_json_ptr.?[0..result.response_json_len];
        try sess.feedHttpResponse(200, null, resp_json, store.nowMs(io));
    } else {
        try sess.feedNetworkError(.other, "engine_plugin error", store.nowMs(io));
    }
}

fn isWsCancelled(ctrl_opt: ?*RunControl, guard: *const http.SocketGuard) bool {
    return guard.isAborted() or (ctrl_opt != null and ctrl_opt.?.isCancelled());
}

fn detachWsControl(io: Io, ctrl_opt: ?*RunControl, guard: *http.SocketGuard) bool {
    guard.clear(io);
    if (ctrl_opt) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.ws_in_recv = false;
        ctrl.active_session = null;
        ctrl.active_ws = null;
        const cancelled = ctrl.isCancelled();
        ctrl.mutex.unlock(io);
        return cancelled or guard.isAborted();
    }
    return guard.isAborted();
}

fn openFreshWsInto(
    allocator: Allocator,
    io: Io,
    pws: *PersistentWs,
    opts: RunOptions,
    sess: *harness.Session,
    guard: *http.SocketGuard,
    url: []const u8,
    headers: []const pmod.Header,
    hhash: [32]u8,
) !bool {
    if (isWsCancelled(opts.control, guard)) {
        sess.cancel();
        return false;
    }

    var hs_fail: ?ws.HandshakeFailure = null;
    defer if (hs_fail) |*hf| hf.deinit(allocator);

    const TrackCtx = struct { guard: *http.SocketGuard, io: Io };
    var tctx = TrackCtx{ .guard = guard, .io = io };

    const client_res = ws.WsClient.connect(allocator, io, url, .{
        .headers = headers,
        .environ_map = opts.environ_map,
        .handshake_err_out = &hs_fail,
        .on_socket_ctx = @ptrCast(&tctx),
        .on_socket_fn = struct {
            fn track(ctx_ptr: ?*anyopaque, fd: std.posix.fd_t) void {
                const tc: *TrackCtx = @ptrCast(@alignCast(ctx_ptr.?));
                // `track()` only errors on `error.Cancelled` and has already called `shutdown(fd)`;
                // `openFreshWsInto` checks `isWsCancelled()` immediately when connect returns.
                tc.guard.track(tc.io, fd) catch {};
            }
        }.track,
    });

    var client = client_res catch |err| {
        guard.clear(io);
        if (err == error.TlsDisabled or err == error.NetworkDisabled) {
            return err;
        }
        if (err == error.HandshakeFailed) {
            if (hs_fail) |hf| {
                try sess.feedWsHandshakeError(hf.status, hf.retry_after, hf.body, store.nowMs(io));
                return false;
            }
        }
        if (isWsCancelled(opts.control, guard)) {
            sess.cancel();
            return false;
        }
        try sess.feedNetworkError(http.classifyNetworkError(err), @errorName(err), store.nowMs(io));
        return false;
    };
    errdefer {
        guard.clear(io);
        client.deinit();
    }

    const url_dup = try allocator.dupe(u8, url);
    pws.client = client;
    pws.url = url_dup;
    pws.headers_hash = hhash;

    if (opts.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        const cancelled = ctrl.isCancelled();
        if (!cancelled) {
            ctrl.active_ws = &pws.client.?;
        }
        ctrl.mutex.unlock(io);
        if (cancelled) {
            guard.clear(io);
            pws.close(allocator);
            sess.cancel();
            return false;
        }
    }
    return true;
}

fn executeWsRequest(
    allocator: Allocator,
    io: Io,
    pws: *PersistentWs,
    opts: RunOptions,
    sess: *harness.Session,
    guard: *http.SocketGuard,
    url: []const u8,
    headers: []const pmod.Header,
    create_frame: []const u8,
    trace_dir: []const u8,
    persist_mode: store.PersistMode,
    log_handles: ?*SessionLogHandles,
) !void {
    if (opts.control) |ctrl| {
        if (ctrl.isCancelled()) {
            pws.close(allocator);
            sess.cancel();
            return;
        }
    }
    guard.reset(io);
    if (opts.control) |ctrl| {
        if (ctrl.isCancelled()) {
            pws.close(allocator);
            sess.cancel();
            return;
        }
    }

    var keep_ws = false;
    defer {
        _ = detachWsControl(io, opts.control, guard);
        if (!keep_ws) {
            pws.close(allocator);
        }
    }

    const hhash = hashHeaders(headers);
    var reused = false;
    if (pws.matches(url, hhash)) {
        reused = true;
        guard.track(io, pws.client.?.socketHandle()) catch {
            sess.cancel();
            return;
        };
        if (opts.control) |ctrl| {
            ctrl.mutex.lockUncancelable(io);
            const cancelled = ctrl.isCancelled();
            if (!cancelled) {
                ctrl.active_ws = &pws.client.?;
            }
            ctrl.mutex.unlock(io);
            if (cancelled) {
                sess.cancel();
                return;
            }
        }
    } else {
        pws.close(allocator);
        if (!try openFreshWsInto(allocator, io, pws, opts, sess, guard, url, headers, hhash)) return;
    }

    if (pws.client.?.sendText(create_frame)) |_| {} else |err| {
        if (isWsCancelled(opts.control, guard)) {
            sess.cancel();
            return;
        }
        if (reused) {
            if (detachWsControl(io, opts.control, guard)) {
                sess.cancel();
                return;
            }
            pws.close(allocator);
            reused = false;
            if (!try openFreshWsInto(allocator, io, pws, opts, sess, guard, url, headers, hhash)) return;
            pws.client.?.sendText(create_frame) catch |err2| {
                if (isWsCancelled(opts.control, guard)) {
                    sess.cancel();
                    return;
                }
                try sess.feedNetworkError(.connection_reset, @errorName(err2), store.nowMs(io));
                return;
            };
        } else {
            try sess.feedNetworkError(.connection_reset, @errorName(err), store.nowMs(io));
            return;
        }
    }

    var saw_server_event = false;
    while (sess.phase == .awaiting_http) {
        if (opts.control) |ctrl| {
            if (ctrl.isCancelled()) {
                sess.cancel();
                return;
            }
            try ctrl.drainSteers(sess, &pws.client.?);
            ctrl.mutex.lockUncancelable(io);
            ctrl.active_session = sess;
            ctrl.ws_in_recv = true;
            ctrl.mutex.unlock(io);
        }
        const recv_res = pws.client.?.recvText(allocator);
        if (opts.control) |ctrl| {
            ctrl.mutex.lockUncancelable(io);
            ctrl.ws_in_recv = false;
            ctrl.active_session = null;
            ctrl.mutex.unlock(io);
        }
        const frame = recv_res catch |err| {
            if (isWsCancelled(opts.control, guard)) {
                sess.cancel();
                return;
            }
            if (reused and !saw_server_event) {
                if (detachWsControl(io, opts.control, guard)) {
                    sess.cancel();
                    return;
                }
                pws.close(allocator);
                reused = false;
                if (!try openFreshWsInto(allocator, io, pws, opts, sess, guard, url, headers, hhash)) return;
                pws.client.?.sendText(create_frame) catch |send_err| {
                    if (isWsCancelled(opts.control, guard)) {
                        sess.cancel();
                        return;
                    }
                    try sess.feedNetworkError(.connection_reset, @errorName(send_err), store.nowMs(io));
                    return;
                };
                continue;
            }
            try sess.feedNetworkError(.connection_reset, @errorName(err), store.nowMs(io));
            return;
        };
        saw_server_event = true;
        defer allocator.free(frame);

        if (try sess.feedWsTextFrame(frame, store.nowMs(io))) |out_frames| {
            defer {
                for (out_frames) |f| allocator.free(f);
                allocator.free(out_frames);
            }
            for (out_frames) |f| {
                // Best-effort steer frame flush; recvText handles socket drop on next iteration.
                pws.client.?.sendText(f) catch {};
            }
        }
        try flushEventsAndLogs(allocator, io, opts.session_dir, trace_dir, sess, opts.sink, persist_mode, log_handles);
    }

    // Detach control handle & fd guard BEFORE checking cancel so a late concurrent `cancel()`
    // cannot close a WebSocket we decide to keep open for the next turn.
    if (detachWsControl(io, opts.control, guard)) {
        sess.cancel();
        return;
    }
    if (!sess.cancelled and sess.phase == .executing_tools and pws.client != null) {
        keep_ws = true;
    }
}

fn persistSessionFiles(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    sess: *harness.Session,
    persist_state: *PersistState,
    save_transcript: bool,
    save_last_good: bool,
    save_meta: bool,
    persist_mode: store.PersistMode,
    is_final: bool,
    stat_cache: ?*TranscriptStatCache,
) !void {
    if (persist_mode == .ephemeral) return;
    const do_fsync = (persist_mode == .durable) and is_final;

    if (save_transcript) {
        const raw = try sess.transcript.serialize(allocator);
        defer allocator.free(raw);
        const tr_path = try std.fmt.allocPrint(allocator, "{s}/transcript.json", .{session_dir});
        defer allocator.free(tr_path);
        try store.writeFileAtomicOpts(allocator, io, tr_path, raw, false, do_fsync);
        if (stat_cache) |sc| sc.update(io, tr_path);
        try sess.transcript.markSaved(raw, save_last_good);
        if (save_last_good and !sess.transcript.edited_pending) {
            var sha: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(raw, &sha, .{});
            if (!persist_state.has_last_good_sha or !std.mem.eql(u8, &persist_state.last_good_sha, &sha)) {
                const lg_path = try std.fmt.allocPrint(allocator, "{s}/.state/transcript.last_good.json", .{session_dir});
                defer allocator.free(lg_path);
                try store.writeFileAtomicOpts(allocator, io, lg_path, raw, false, do_fsync);
                persist_state.last_good_sha = sha;
                persist_state.has_last_good_sha = true;
            }
        }
    }
    if (save_meta) {
        const meta_json = try sess.serializeMetaJson(allocator, store.nowMs(io));
        defer allocator.free(meta_json);
        const meta_path = try std.fmt.allocPrint(allocator, "{s}/.state/meta.json", .{session_dir});
        defer allocator.free(meta_path);
        try store.writeFileAtomicOpts(allocator, io, meta_path, meta_json, false, do_fsync);
    }
}

fn flushEventsAndLogs(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    trace_dir: []const u8,
    sess: *harness.Session,
    sink: ?EventSink,
    persist_mode: store.PersistMode,
    log_handles: ?*SessionLogHandles,
) !void {
    if (sess.pending_events.items.len > 0) {
        for (sess.pending_events.items) |*ev| {
            if (sink) |s| s.emit(ev);
        }
        sess.clearEvents();
    }
    if (persist_mode == .ephemeral) {
        sess.clearJournal();
        sess.trace.clearPending();
        return;
    }
    if (sess.pending_journal.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.pending_journal.items) |line| try buf.appendSlice(allocator, line);
        if (log_handles) |lh| {
            lh.appendJournal(allocator, io, session_dir, buf.items);
        } else {
            const jpath = try std.fmt.allocPrint(allocator, "{s}/log/journal.jsonl", .{session_dir});
            defer allocator.free(jpath);
            store.appendFile(io, jpath, buf.items) catch |err| {
                warnRunner(io, "failed to append log/journal.jsonl", err);
            };
        }
        sess.clearJournal();
    }
    if (sess.trace.pending_blobs.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.trace.pending_blobs.items) |line| try buf.appendSlice(allocator, line);
        if (log_handles) |lh| {
            lh.appendBlobs(allocator, io, trace_dir, buf.items);
        } else if (trace_dir.len > 0) {
            const bpath = try std.fmt.allocPrint(allocator, "{s}/blobs.jsonl", .{trace_dir});
            defer allocator.free(bpath);
            store.appendFile(io, bpath, buf.items) catch |err| {
                warnRunner(io, "failed to append trace/blobs.jsonl", err);
            };
        }
    }
    if (sess.trace.pending_requests.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.trace.pending_requests.items) |line| try buf.appendSlice(allocator, line);
        if (log_handles) |lh| {
            lh.appendRequests(allocator, io, trace_dir, buf.items);
        } else if (trace_dir.len > 0) {
            const rpath = try std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{trace_dir});
            defer allocator.free(rpath);
            store.appendFile(io, rpath, buf.items) catch |err| {
                warnRunner(io, "failed to append trace/requests.jsonl", err);
            };
        }
    }
    sess.trace.clearPending();
}

fn loadPriorState(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    prior_meta: ?Value,
    sess: *harness.Session,
    stat_cache: ?*TranscriptStatCache,
) !bool {
    const pm = prior_meta orelse return false;
    if (json_util.getInt(pm, "turn")) |v| sess.meta.turn = @intCast(@max(0, v));
    if (json_util.getFloat(pm, "t0")) |v| sess.meta.t0_ms = @intFromFloat(v * 1000.0);
    if (json_util.getInt(pm, "model_calls")) |v| sess.meta.model_calls = @intCast(@max(0, v));
    if (json_util.getInt(pm, "input_tokens")) |v| sess.meta.input_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "cached_tokens")) |v| sess.meta.cached_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "cache_write_tokens")) |v| sess.meta.cache_write_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "output_tokens")) |v| sess.meta.output_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "reasoning_tokens")) |v| sess.meta.reasoning_tokens = @intCast(@max(0, v));
    if (json_util.getFloat(pm, "cost_usd")) |v| sess.meta.cost_usd = v;
    if (json_util.getBool(pm, "cost_known")) |v| sess.meta.cost_known = v;
    if (json_util.getInt(pm, "last_context_tokens")) |v| sess.meta.last_context_tokens = @intCast(@max(0, v));
    if (json_util.getFloat(pm, "model_latency_s")) |v| sess.meta.model_latency_s = v;
    if (json_util.getInt(pm, "throttle_waits")) |v| sess.meta.throttle_waits = @intCast(@max(0, v));
    if (json_util.getFloat(pm, "throttle_wait_s")) |v| sess.meta.throttle_wait_s = v;
    if (json_util.getInt(pm, "tool_calls")) |v| sess.meta.tool_calls = @intCast(@max(0, v));
    if (json_util.getInt(pm, "bash_calls")) |v| sess.meta.bash_calls = @intCast(@max(0, v));
    if (json_util.getInt(pm, "transcript_edits")) |v| sess.meta.transcript_edits = @intCast(@max(0, v));
    if (json_util.getBool(pm, "transcript_edit_pending")) |v| sess.transcript.edited_pending = v;

    const tr_path = try std.fmt.allocPrint(allocator, "{s}/transcript.json", .{session_dir});
    defer allocator.free(tr_path);
    const lg_path = try std.fmt.allocPrint(allocator, "{s}/.state/transcript.last_good.json", .{session_dir});
    defer allocator.free(lg_path);

    if (store.readFileAllocAuto(allocator, io, lg_path, 64 * 1024 * 1024)) |lg_raw| {
        if (lg_raw.len > 0) {
            sess.transcript.last_good_json = lg_raw;
        } else {
            allocator.free(lg_raw);
        }
    } else |_| {}

    if (store.readFileAllocAuto(allocator, io, tr_path, 64 * 1024 * 1024)) |raw| {
        defer allocator.free(raw);
        if (json_util.parse(allocator, raw)) |p_val| {
            var p = p_val;
            defer p.deinit();
            if (p.value == .object) {
                if (json_util.getArray(p.value, "items")) |arr| {
                    try sess.transcript.replaceItemsClone(arr);
                    try sess.transcript.markSaved(raw, false);
                    if (stat_cache) |sc| sc.update(io, tr_path);
                    return true;
                }
            }
        } else |_| {
            _ = try sess.transcript.revertToLastGood();
        }
    } else |_| {}
    return true;
}

fn resolveUserName(environ_map: ?*const std.process.Environ.Map) []const u8 {
    if (environ_map) |em| {
        if (em.get("USER")) |u| if (u.len > 0) return u;
        if (em.get("LOGNAME")) |u| if (u.len > 0) return u;
    }
    return "root";
}

fn clampConfigInt(comptime T: type, val: i64, min_v: T, max_v: T) T {
    if (val <= 0) return min_v;
    const uval: u64 = @intCast(val);
    const clamped = std.math.clamp(uval, @as(u64, min_v), @as(u64, max_v));
    return @intCast(clamped);
}

fn applyConfigFile(
    aa: Allocator,
    io: Io,
    cfg: *harness.SessionConfig,
    env_policy: *?core.prompt.EnvPolicy,
    extra: *RunnerConfigExtra,
    v: Value,
) !void {
    if (v != .object) return;
    if (json_util.getString(v, "provider")) |s| {
        if (pmod.ProviderKind.fromString(s)) |pk| cfg.provider = pk;
    }
    if (json_util.getString(v, "model")) |s| cfg.model = s;
    if (json_util.getString(v, "api_base")) |s| cfg.api_base = s;
    if (v.object.get("api_key_env")) |akv| {
        cfg.api_key_env = if (akv == .string) akv.string else null;
    }
    if (json_util.getString(v, "auth")) |s| cfg.auth_mode = harness.AuthMode.fromString(s);
    if (json_util.getBool(v, "stream")) |b| cfg.stream = b;
    if (json_util.getBool(v, "prompt_cache_key")) |b| cfg.prompt_cache_key = b;
    if (v.object.get("reasoning_effort")) |rv| {
        cfg.reasoning_effort = if (rv == .string) rv.string else null;
    }
    if (v.object.get("reasoning_summary")) |rv| {
        cfg.reasoning_summary = if (rv == .string) rv.string else null;
    }
    if (v.object.get("service_tier")) |sv| {
        cfg.service_tier = if (sv == .string) sv.string else null;
    }
    if (v.object.get("speed")) |sv| {
        cfg.speed = if (sv == .string) sv.string else null;
    }
    if (json_util.getBool(v, "progress_updates")) |b| cfg.progress_updates = b;
    if (json_util.getInt(v, "max_output_tokens")) |i| if (i > 0) {
        cfg.max_output_tokens = @intCast(i);
    };
    if (json_util.getBool(v, "parallel_tool_calls")) |b| cfg.parallel_tool_calls = b;
    if (json_util.getBool(v, "keep_reasoning_items")) |b| cfg.keep_reasoning_items = b;
    if (json_util.getString(v, "workdir")) |s| cfg.workdir = s;
    if (json_util.getInt(v, "bash_timeout_s")) |i| if (i > 0) {
        cfg.bash_timeout_s = clampConfigInt(u32, i, 1, std.math.maxInt(u32));
    };
    if (json_util.getString(v, "shell_mode")) |s| cfg.shell_mode = core.prompt.ShellMode.fromString(s);
    if (json_util.getString(v, "ws_mode")) |s| cfg.ws_mode = harness.WsMode.fromString(s);
    if (json_util.getBool(v, "ws_mode")) |b| cfg.ws_mode = if (b) .on else .off;
    if (json_util.getInt(v, "parallel_tools")) |i| {
        extra.parallel_tools = clampConfigInt(u8, i, 1, MAX_PARALLEL_TOOLS);
    }
    if (json_util.getString(v, "persist_mode")) |s| {
        extra.persist_mode = store.PersistMode.fromString(s);
    }
    if (json_util.getString(v, "engine_plugin")) |s| {
        if (s.len > 0) extra.engine_plugin_path = s;
    }
    if (v.object.get("engine_config")) |ecv| {
        switch (ecv) {
            .string => |s| extra.engine_config_json = s,
            .object => {
                extra.engine_config_json = try json_util.stringify(aa, ecv);
            },
            else => {},
        }
    }
    if (json_util.getInt(v, "tool_output_max_chars")) |i| if (i >= 0) {
        cfg.tool_output_max_chars = clampConfigInt(usize, i, 0, std.math.maxInt(usize));
    };
    if (json_util.getBool(v, "status_line")) |b| cfg.status_line = b;
    if (v.object.get("max_turns")) |mtv| {
        cfg.max_turns = if (mtv == .integer and mtv.integer > 0) @intCast(mtv.integer) else null;
    }
    if (json_util.getFloat(v, "max_cost_usd")) |f| cfg.max_cost_usd = f;
    if (json_util.getInt(v, "context_window")) |i| if (i > 0) {
        cfg.context_window = @intCast(i);
    };
    if (json_util.getString(v, "send_reasoning")) |s| cfg.send_reasoning = pmod.SendReasoningMode.fromString(s);
    if (json_util.getBool(v, "send_reasoning")) |b| cfg.send_reasoning = if (b) .on else .off;
    if (json_util.getString(v, "mid_turn_steering")) |s| cfg.mid_turn_steering = pmod.MidTurnSteering.fromString(s);
    if (json_util.getBool(v, "mid_turn_steering")) |b| cfg.mid_turn_steering = if (b) .on else .off;
    if (json_util.getFloat(v, "retry_budget_s")) |f| cfg.retry_budget_s = f;
    if (json_util.getInt(v, "request_max_retries")) |i| if (i >= 0) {
        cfg.request_max_retries = clampConfigInt(u32, i, 0, std.math.maxInt(u32));
    };
    if (json_util.getInt(v, "stream_max_retries")) |i| if (i >= 0) {
        cfg.stream_max_retries = clampConfigInt(u32, i, 0, std.math.maxInt(u32));
    };
    if (json_util.getBool(v, "unbounded_connection_retries")) |b| cfg.unbounded_connection_retries = b;
    if (json_util.getInt(v, "stream_idle_timeout_ms")) |i| if (i > 0) {
        cfg.stream_idle_timeout_ms = @intCast(i);
    };
    if (json_util.getInt(v, "retry_delay_base_ms")) |i| if (i >= 0) {
        cfg.retry_delay_base_ms = @intCast(i);
    };

    if (v.object.get("pricing_per_token")) |pv| {
        if (pv == .object) {
            const inp = json_util.getFloat(pv, "input") orelse 0.0;
            const cached = json_util.getFloat(pv, "cached_input") orelse 0.0;
            const write = json_util.getFloat(pv, "cache_write") orelse inp;
            const outp = json_util.getFloat(pv, "output") orelse 0.0;
            cfg.pricing_override = .{ .standard = .{
                .input = inp,
                .cached_input = cached,
                .cache_write = write,
                .output = outp,
            } };
        }
    }

    if (v.object.get("compaction")) |cv| {
        if (core.compaction.parseSettings(cv, cfg.provider.toString(), cfg.model)) |cs| {
            cfg.compaction = cs;
        } else |err| {
            warnRunner(io, "ignoring invalid compaction settings in config.json", err);
        }
    }

    if (v.object.get("request_extra")) |re| {
        if (re == .object) {
            cfg.request_extra_json = try json_util.stringify(aa, re);
        }
    }

    if (v.object.get("accounts")) |av| {
        if (av == .object) {
            var accs: std.ArrayList(core.meter.AccountMapping) = .empty;
            var it = av.object.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* == .string) {
                    try accs.append(aa, .{ .prefix = e.key_ptr.*, .account = e.value_ptr.string });
                }
            }
            cfg.accounts = accs.items;
        }
    }

    if (v.object.get("extra_headers")) |hv| {
        if (hv == .object) {
            var hdrs: std.ArrayList(pmod.Header) = .empty;
            var it = hv.object.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* == .string) {
                    try hdrs.append(aa, .{
                        .name = try aa.dupe(u8, e.key_ptr.*),
                        .value = try aa.dupe(u8, e.value_ptr.string),
                    });
                }
            }
            cfg.extra_headers = hdrs.items;
        }
    }

    if (v.object.get("shell_environment_policy")) |epv| {
        if (epv == .object) {
            var ep = core.prompt.EnvPolicy{};
            if (json_util.getString(epv, "inherit")) |inh| {
                if (std.ascii.eqlIgnoreCase(inh, "none")) ep.inherit = .none else if (std.ascii.eqlIgnoreCase(inh, "core")) ep.inherit = .core else ep.inherit = .all;
            }
            if (json_util.getBool(epv, "ignore_default_excludes")) |b| ep.ignore_default_excludes = b;
            if (json_util.getArray(epv, "exclude")) |arr| {
                var ex: std.ArrayList([]const u8) = .empty;
                for (arr) |x| if (x == .string) try ex.append(aa, x.string);
                ep.exclude = ex.items;
            }
            if (json_util.getArray(epv, "include_only")) |arr| {
                var inc: std.ArrayList([]const u8) = .empty;
                for (arr) |x| if (x == .string) try inc.append(aa, x.string);
                ep.include_only = inc.items;
            }
            if (epv.object.get("set")) |sv| {
                if (sv == .object) {
                    var sets: std.ArrayList(core.prompt.EnvPair) = .empty;
                    var it = sv.object.iterator();
                    while (it.next()) |e| {
                        if (e.value_ptr.* == .string) {
                            try sets.append(aa, .{ .key = e.key_ptr.*, .val = e.value_ptr.string });
                        }
                    }
                    ep.set = sets.items;
                }
            }
            env_policy.* = ep;
        }
    }
}

// =============================================================================
// Unit Tests
// =============================================================================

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
            .tool_exec => |t| try sess.feedToolResult(t.call_id, "ok\n", 0, false, 0.01, "out.txt", now_ms),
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

    var dirs = try ensureSessionDirs(alloc, io, tmp_dir);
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

        try sess.submit("hello ws", null, 1000);

        // Turn 1
        const act1 = try stepUntilHttpOrDone(&sess, 1001);
        try std.testing.expect(act1 == .http_request);
        try std.testing.expect(act1.http_request.use_ws);
        try executeWsRequest(
            alloc,
            io,
            &pws,
            opts,
            &sess,
            &ctrl.socket_guard,
            act1.http_request.url,
            act1.http_request.headers,
            act1.http_request.ws_create_frame.?,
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
        try std.testing.expect(!pws.matches(pws.url, hashHeaders(&alt_hdr)));

        // Turn 2 (same URL + headers -> reuses conn #1)
        const act2 = try stepUntilHttpOrDone(&sess, 1002);
        try std.testing.expect(act2 == .http_request);
        try std.testing.expect(act2.http_request.use_ws);
        try executeWsRequest(
            alloc,
            io,
            &pws,
            opts,
            &sess,
            &ctrl.socket_guard,
            act2.http_request.url,
            act2.http_request.headers,
            act2.http_request.ws_create_frame.?,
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

        try sess.submit("hello reconnect", null, 2000);

        // Turn 1
        const act1 = try stepUntilHttpOrDone(&sess, 2001);
        try std.testing.expect(act1 == .http_request);
        try executeWsRequest(
            alloc,
            io,
            &pws,
            opts,
            &sess,
            &ctrl.socket_guard,
            act1.http_request.url,
            act1.http_request.headers,
            act1.http_request.ws_create_frame.?,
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
        try executeWsRequest(
            alloc,
            io,
            &pws,
            opts,
            &sess,
            &ctrl.socket_guard,
            act2.http_request.url,
            act2.http_request.headers,
            act2.http_request.ws_create_frame.?,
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

    var dirs = try ensureSessionDirs(alloc, io, tmp_dir);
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
    try persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, false, null);
    try std.testing.expect(persist_state.has_last_good_sha);
    const first_bytes = try store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024);
    defer alloc.free(first_bytes);
    try std.testing.expect(first_bytes.len > 0);

    // Remove the file and call persistSessionFiles again with unchanged transcript: must skip write.
    try Io.Dir.deleteFileAbsolute(io, lg_path);
    try persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, false, null);
    try std.testing.expectError(error.FileNotFound, store.readFileAllocAuto(alloc, io, lg_path, 1024 * 1024));

    // Modify transcript and persist again: SHA changed, so transcript.last_good.json IS rewritten.
    var p2 = try json_util.parse(alloc, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"second\"}]}");
    defer p2.deinit();
    try sess.transcript.appendClone(p2.value);
    try persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, true, null);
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

    var dirs = try ensureSessionDirs(alloc, io, tmp_dir);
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
    try persistSessionFiles(alloc, io, tmp_dir, &sess, &persist_state, true, true, false, .durable, false, &stat_cache);
    try std.testing.expect(stat_cache.last_stat != null);
    // Immediately after write (<10 ms racy-clean window), stat cache conservatively falls back to SHA-256.
    try std.testing.expect(!stat_cache.isUnchanged(io, tr_path));
    // Once past the 10 ms racy-clean window, unchanged file hits stat cache in O(1).
    io.sleep(.fromMilliseconds(15), .awake) catch {};
    try std.testing.expect(stat_cache.isUnchanged(io, tr_path));

    // Unchanged file hits stat cache and skips reading/hashing disk.
    const hit1 = try checkTranscriptEdit(alloc, io, tr_path, &sess, .durable, &stat_cache);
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

    const hit2 = try checkTranscriptEdit(alloc, io, tr_path, &sess, .durable, &stat_cache);
    try std.testing.expect(!hit2);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.transcript_edits);
    try std.testing.expectEqual(@as(usize, 2), sess.transcript.items.items.len);

    // Subsequent check past the racy-clean window hits the refreshed stat cache again.
    io.sleep(.fromMilliseconds(15), .awake) catch {};
    const hit3 = try checkTranscriptEdit(alloc, io, tr_path, &sess, .durable, &stat_cache);
    try std.testing.expect(hit3);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.transcript_edits);

    // Ephemeral mode skips disk completely even if disk changes.
    try store.writeFileAtomicOpts(alloc, io, tr_path, "{\"items\":[]}\n", false, false);
    const hit_ephem = try checkTranscriptEdit(alloc, io, tr_path, &sess, .ephemeral, &stat_cache);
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
    try std.testing.expectEqual(@as(usize, 3), hctx.pre_turn_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), hctx.post_turn_count.load(.acquire));
    try std.testing.expect(lctx.turn1_wire_ok.load(.acquire));
    try std.testing.expect(lctx.turn2_wire_ok.load(.acquire));
    try std.testing.expect(lctx.turn3_wire_ok.load(.acquire));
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

        // Ephemeral tool output directory must be 0700 and out.txt must be 0600.
        const ephem_info = try allocToolOutputPath(alloc, io, null, .ephemeral, 1, 1);
        defer ephem_info.cleanup(alloc, io);
        const dir_st = try Io.Dir.cwd().statFile(io, ephem_info.ephem_dir.?, .{});
        try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(dir_st.permissions.toMode() & 0o777)));
        const file_st = try Io.Dir.cwd().statFile(io, ephem_info.path, .{});
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(file_st.permissions.toMode() & 0o777)));

        // persist_mode_override = .durable overrides "fast" in config.json.
        const cfg_path = try std.fmt.allocPrint(alloc, "{s}/config.json", .{tmp_dir});
        defer alloc.free(cfg_path);
        try store.writeFileAtomicOpts(alloc, io, cfg_path, "{\"persist_mode\":\"fast\"}\n", false, false);
        var ca = std.heap.ArenaAllocator.init(alloc);
        defer ca.deinit();
        const loaded_default = try loadSessionConfig(ca.allocator(), io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
        });
        try std.testing.expectEqual(store.PersistMode.fast, loaded_default.extra.persist_mode);
        const loaded_durable = try loadSessionConfig(ca.allocator(), io, .{
            .session_dir = tmp_dir,
            .home_dir = tmp_dir,
            .persist_mode_override = .durable,
        });
        try std.testing.expectEqual(store.PersistMode.durable, loaded_durable.extra.persist_mode);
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

test "applyConfigFile clamps huge and negative integer config fields safely without @intCast panic" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. Huge i64 values clamp cleanly to u32 / u8 / usize bounds.
    {
        var parsed = try json_util.parse(
            alloc,
            "{\"bash_timeout_s\":9223372036854775807,\"parallel_tools\":999999,\"tool_output_max_chars\":9223372036854775807,\"request_max_retries\":9223372036854775807,\"stream_max_retries\":9223372036854775807}",
        );
        defer parsed.deinit();

        var cfg = harness.SessionConfig{};
        var env_policy: ?core.prompt.EnvPolicy = null;
        var extra = RunnerConfigExtra{};
        try applyConfigFile(aa, io, &cfg, &env_policy, &extra, parsed.value);

        try std.testing.expectEqual(std.math.maxInt(u32), cfg.bash_timeout_s);
        try std.testing.expectEqual(MAX_PARALLEL_TOOLS, extra.parallel_tools);
        try std.testing.expectEqual(@as(usize, @intCast(@min(@as(u64, std.math.maxInt(usize)), @as(u64, std.math.maxInt(i64))))), cfg.tool_output_max_chars);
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
        var extra = RunnerConfigExtra{};
        try applyConfigFile(aa, io, &cfg, &env_policy, &extra, parsed.value);

        try std.testing.expectEqual(orig_timeout, cfg.bash_timeout_s);
        try std.testing.expectEqual(@as(u8, 1), extra.parallel_tools);
        try std.testing.expectEqual(orig_max_chars, cfg.tool_output_max_chars);
        try std.testing.expectEqual(orig_req_retries, cfg.request_max_retries);
        try std.testing.expectEqual(orig_stream_retries, cfg.stream_max_retries);
    }
}
