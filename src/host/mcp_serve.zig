const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const cli = @import("cli.zig");
const http_server = @import("http_server.zig");
const signal_guard = @import("signal_guard.zig");
const stdio_rpc = @import("stdio_rpc.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const store = native.store;
const runner = native.runner;

pub const Value = json_util.Value;

pub const PROTOCOL_VERSION = "2025-06-18";
pub const SERVER_NAME = "handz";
pub const SERVER_VERSION = core.version;
pub const MAX_RECENT_EVENTS: usize = 64;
pub const MAX_RETAINED_FINISHED_JOBS: usize = 128;
pub const MAX_HTTP_BODY_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_CONCURRENT_CONNS: usize = 64;

const MAX_STREAM_PREVIEW_BYTES: usize = 512;
const SOCKET_RECV_TIMEOUT_S: f64 = 30.0;
const is_posix_mcp_serve = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;
const SERVER_BUSY_BODY = "{\"error\":\"server_busy\"}\n";
const SERVER_BUSY_HTTP_RESPONSE = std.fmt.comptimePrint(
    "HTTP/1.1 503 Service Unavailable\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: {d}\r\n" ++
        "Connection: close\r\n\r\n" ++
        "{s}",
    .{ SERVER_BUSY_BODY.len, SERVER_BUSY_BODY },
);

// -------------------------------------------------------------------------
// JSON-RPC 2.0 Error Codes
// -------------------------------------------------------------------------

const ERR_PARSE: i64 = -32700;
const ERR_INVALID_REQUEST: i64 = -32600;
const ERR_METHOD_NOT_FOUND: i64 = -32601;
const ERR_INVALID_PARAMS: i64 = -32602;
const ERR_INTERNAL: i64 = -32603;

// -------------------------------------------------------------------------
// Tool Argument & Result Types
// -------------------------------------------------------------------------

pub const ToolRunArgs = struct {
    task: []const u8,
    cwd: ?[]const u8 = null,
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    api_base: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    shell_mode: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    auth: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    stream: ?bool = null,
    steerable: ?bool = null,
    no_project_instructions: ?bool = null,
    raw_args: ?Value = null,
};

pub const SyncRunResult = struct {
    status: harness.SessionStatus,
    summary: []u8,
    session_id: []u8,
    model: []u8,
    meta: core.meter.Meta,

    pub fn deinit(self: *SyncRunResult, allocator: Allocator) void {
        allocator.free(self.summary);
        allocator.free(self.session_id);
        allocator.free(self.model);
    }
};

pub const StartJobResult = struct {
    job_id: []u8,
    session_id: []u8,

    pub fn deinit(self: *StartJobResult, allocator: Allocator) void {
        allocator.free(self.job_id);
        allocator.free(self.session_id);
    }
};

pub const JobEvent = struct {
    event: []u8,
    turn: u64,
    detail: []u8,
    timestamp_ms: i64,

    pub fn deinit(self: *JobEvent, allocator: Allocator) void {
        allocator.free(self.event);
        allocator.free(self.detail);
    }
};

pub const JobStatusSnapshot = struct {
    job_id: []u8,
    session_id: []u8,
    status: []u8,
    done: bool,
    turns: u64,
    tool_calls: u64,
    model_calls: u64,
    input_tokens: u64,
    output_tokens: u64,
    cost_usd: f64,
    summary: []u8,
    recent_events: []JobEvent,

    pub fn deinit(self: *JobStatusSnapshot, allocator: Allocator) void {
        allocator.free(self.job_id);
        allocator.free(self.session_id);
        allocator.free(self.status);
        allocator.free(self.summary);
        for (self.recent_events) |*ev| ev.deinit(allocator);
        allocator.free(self.recent_events);
    }
};

pub const CancelJobResult = struct {
    cancelled: bool,
    status: []u8,

    pub fn deinit(self: *CancelJobResult, allocator: Allocator) void {
        allocator.free(self.status);
    }
};

const PreparedSession = struct {
    session_id: []u8,
    session_dir: []u8,
    message: ?[]u8,
    interactive: bool,
    model_override: ?[]u8,
    effort_override: ?[]u8,
    steerable: bool,

    fn deinit(self: *PreparedSession, allocator: Allocator) void {
        allocator.free(self.session_id);
        allocator.free(self.session_dir);
        if (self.message) |m| allocator.free(m);
        if (self.model_override) |m| allocator.free(m);
        if (self.effort_override) |e| allocator.free(e);
    }
};

// -------------------------------------------------------------------------
// Thread-Safe Async Job & JobManager
// -------------------------------------------------------------------------

const AsyncJob = struct {
    allocator: Allocator,
    io: Io,
    job_id: []u8,
    session_id: []u8,
    session_dir: []u8,
    home_dir: []u8,
    environ_map: ?*const std.process.Environ.Map,
    message: ?[]u8,
    interactive: bool,
    model_override: ?[]u8,
    effort_override: ?[]u8,
    steerable: bool,

    control: runner.RunControl,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,
    worker_finished: std.atomic.Value(bool) = .init(false),
    /// Protected by `JobManager.mutex`. Counts active borrowers so eviction never frees an in-use job.
    active_refs: usize = 0,
    finished_seq: u64 = 0,

    state_mutex: Io.Mutex = .init,
    status: []u8,
    done: bool = false,
    turns: u64 = 0,
    tool_calls: u64 = 0,
    model_calls: u64 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cost_usd: f64 = 0.0,
    summary: []u8,
    recent_events: std.ArrayList(JobEvent) = .empty,
    /// Fixed preview buffer for the active coalesced streaming delta burst (zero `allocPrint` churn).
    stream_preview_buf: [MAX_STREAM_PREVIEW_BYTES]u8 = undefined,
    stream_preview_len: usize = 0,
    stream_preview_active: bool = false,

    fn deinit(self: *AsyncJob) void {
        const alloc = self.allocator;
        self.control.deinit();
        alloc.free(self.job_id);
        alloc.free(self.session_id);
        alloc.free(self.session_dir);
        alloc.free(self.home_dir);
        if (self.message) |m| alloc.free(m);
        if (self.model_override) |m| alloc.free(m);
        if (self.effort_override) |e| alloc.free(e);
        alloc.free(self.status);
        alloc.free(self.summary);
        if (self.stream_preview_active and self.recent_events.items.len > 0) {
            self.recent_events.items[self.recent_events.items.len - 1].detail = &.{};
            self.stream_preview_active = false;
            self.stream_preview_len = 0;
        }
        for (self.recent_events.items) |*ev| ev.deinit(alloc);
        self.recent_events.deinit(alloc);
    }

    fn flushActivePreviewLocked(self: *AsyncJob) void {
        if (!self.stream_preview_active) return;
        self.stream_preview_active = false;
        if (self.recent_events.items.len == 0) {
            self.stream_preview_len = 0;
            return;
        }
        const last = &self.recent_events.items[self.recent_events.items.len - 1];
        last.detail = self.allocator.dupe(u8, self.stream_preview_buf[0..self.stream_preview_len]) catch &.{};
        self.stream_preview_len = 0;
    }

    fn appendEventLocked(self: *AsyncJob, kind: []const u8, turn: u64, detail: []const u8) void {
        const alloc = self.allocator;
        const now = store.nowMs(self.io);
        const is_stream_delta = std.mem.eql(u8, kind, "stream_text_delta") or
            std.mem.eql(u8, kind, "stream_reasoning_delta");

        // Coalesce consecutive streaming text/reasoning deltas directly into `stream_preview_buf`
        // (zero heap allocation per delta burst).
        if (is_stream_delta and self.stream_preview_active and self.recent_events.items.len > 0) {
            const last = &self.recent_events.items[self.recent_events.items.len - 1];
            if (std.mem.eql(u8, last.event, kind) and last.turn == turn) {
                if (self.stream_preview_len < MAX_STREAM_PREVIEW_BYTES and detail.len > 0) {
                    const add_len = core.output.utf8FloorBoundary(detail, MAX_STREAM_PREVIEW_BYTES - self.stream_preview_len);
                    if (add_len > 0) {
                        @memcpy(
                            self.stream_preview_buf[self.stream_preview_len .. self.stream_preview_len + add_len],
                            detail[0..add_len],
                        );
                        self.stream_preview_len += add_len;
                        last.detail = self.stream_preview_buf[0..self.stream_preview_len];
                    }
                }
                last.timestamp_ms = now;
                return;
            }
        }

        self.flushActivePreviewLocked();

        if (self.recent_events.items.len >= MAX_RECENT_EVENTS) {
            var oldest = self.recent_events.orderedRemove(0);
            oldest.deinit(alloc);
        }

        const ev_name = alloc.dupe(u8, kind) catch return;
        if (is_stream_delta) {
            const init_len = core.output.utf8FloorBoundary(detail, MAX_STREAM_PREVIEW_BYTES);
            if (init_len > 0) {
                @memcpy(self.stream_preview_buf[0..init_len], detail[0..init_len]);
            }
            self.stream_preview_len = init_len;
            self.recent_events.append(alloc, .{
                .event = ev_name,
                .turn = turn,
                .detail = self.stream_preview_buf[0..init_len],
                .timestamp_ms = now,
            }) catch {
                alloc.free(ev_name);
                self.stream_preview_len = 0;
                return;
            };
            self.stream_preview_active = true;
            return;
        }

        const clipped = detail[0..core.output.utf8FloorBoundary(detail, 256)];
        const ev_detail = alloc.dupe(u8, clipped) catch {
            alloc.free(ev_name);
            return;
        };
        self.recent_events.append(alloc, .{
            .event = ev_name,
            .turn = turn,
            .detail = ev_detail,
            .timestamp_ms = now,
        }) catch {
            alloc.free(ev_name);
            alloc.free(ev_detail);
        };
    }

    fn setStatusLocked(self: *AsyncJob, new_status: []const u8) void {
        const dup = self.allocator.dupe(u8, new_status) catch return;
        self.allocator.free(self.status);
        self.status = dup;
    }

    fn setSummaryLocked(self: *AsyncJob, new_summary: []const u8) void {
        const dup = self.allocator.dupe(u8, new_summary) catch return;
        self.allocator.free(self.summary);
        self.summary = dup;
    }
};

const JobSinkBridge = struct {
    job: *AsyncJob,

    fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
        const self: *JobSinkBridge = @ptrCast(@alignCast(ctx_ptr));
        const job = self.job;

        // Re-assert cancellation if cancel arrived before runner.runSession called ctrl.reset().
        if (job.cancel_requested.load(.seq_cst) and !job.control.isCancelled()) {
            job.control.cancel();
        }

        job.state_mutex.lockUncancelable(job.io);
        defer job.state_mutex.unlock(job.io);

        if (ev.turn > job.turns) job.turns = ev.turn;
        if (ev.kind == .tool_start) job.tool_calls += 1;

        var detail_buf: [320]u8 = undefined;
        const detail: []const u8 = switch (ev.kind) {
            .model_call => std.fmt.bufPrint(&detail_buf, "turn {d}", .{ev.turn}) catch "",
            .stream_text_delta, .stream_reasoning_delta => ev.text,
            .tool_start => std.fmt.bufPrint(
                &detail_buf,
                "{s} {s}",
                .{ ev.tool_name, ev.tool_args_json[0..core.output.utf8FloorBoundary(ev.tool_args_json, 200)] },
            ) catch ev.tool_name,
            .tool_end => std.fmt.bufPrint(
                &detail_buf,
                "{s}: {s}",
                .{ ev.tool_name, ev.text[0..core.output.utf8FloorBoundary(ev.text, 200)] },
            ) catch ev.tool_name,
            .retry => std.fmt.bufPrint(
                &detail_buf,
                "{s} (attempt {d}, wait {d}ms)",
                .{ ev.text[0..core.output.utf8FloorBoundary(ev.text, 160)], ev.attempt, ev.wait_ms },
            ) catch ev.text,
            .transcript_edit => std.fmt.bufPrint(
                &detail_buf,
                "{s} ({d} -> {d} items)",
                .{ ev.text[0..core.output.utf8FloorBoundary(ev.text, 160)], ev.items_before, ev.items_after },
            ) catch ev.text,
            else => ev.text,
        };
        job.appendEventLocked(@tagName(ev.kind), ev.turn, detail);
    }
};

fn jobWorkerMain(job: *AsyncJob) void {
    // Runs LAST (LIFO) after `job.done = true` and `job.state_mutex.unlock`, signaling safe thread reap.
    defer job.worker_finished.store(true, .release);

    if (job.cancel_requested.load(.seq_cst)) {
        job.state_mutex.lockUncancelable(job.io);
        job.setStatusLocked("interrupted");
        job.setSummaryLocked("Cancelled before start.");
        job.appendEventLocked("done", job.turns, "interrupted");
        job.done = true;
        job.state_mutex.unlock(job.io);
        return;
    }

    var bridge = JobSinkBridge{ .job = job };
    const sink = runner.EventSink{
        .ctx = @ptrCast(&bridge),
        .func = JobSinkBridge.onEvent,
    };

    const res = runner.runSession(job.allocator, job.io, .{
        .session_dir = job.session_dir,
        .home_dir = job.home_dir,
        .environ_map = job.environ_map,
        .message = job.message,
        .interactive = job.interactive,
        .steerable = job.steerable,
        .sink = sink,
        .control = &job.control,
        .model_override = job.model_override,
        .effort_override = job.effort_override,
    });

    job.state_mutex.lockUncancelable(job.io);
    defer job.state_mutex.unlock(job.io);
    if (res) |out_val| {
        var out = out_val;
        defer out.deinit(job.allocator);
        const final_status = if (job.cancel_requested.load(.seq_cst) and out.status == .@"error")
            "interrupted"
        else
            out.status.toString();
        job.setStatusLocked(final_status);
        job.setSummaryLocked(out.summary);
        if (out.meta.turn > job.turns) job.turns = out.meta.turn;
        if (out.meta.tool_calls > job.tool_calls) job.tool_calls = out.meta.tool_calls;
        job.model_calls = out.meta.model_calls;
        job.input_tokens = out.meta.input_tokens;
        job.output_tokens = out.meta.output_tokens;
        job.cost_usd = out.meta.cost_usd;
        job.appendEventLocked("done", job.turns, final_status);
    } else |err| {
        if (job.cancel_requested.load(.seq_cst)) {
            job.setStatusLocked("interrupted");
            job.setSummaryLocked("Cancelled.");
            job.appendEventLocked("done", job.turns, "interrupted");
        } else {
            job.setStatusLocked("error");
            var msg_buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "runner error: {s}", .{@errorName(err)}) catch @errorName(err);
            job.setSummaryLocked(msg);
            job.appendEventLocked("error", job.turns, msg);
        }
    }
    job.done = true;
}

pub const JobManager = struct {
    allocator: Allocator,
    io: Io,
    home: []u8,
    environ_map: ?*const std.process.Environ.Map,
    default_overrides: cli.CliOverrides,
    mutex: Io.Mutex = .init,
    jobs: std.StringHashMap(*AsyncJob),
    sync_controls: std.ArrayList(*runner.RunControl) = .empty,
    cancelling_all: std.atomic.Value(bool) = .init(false),
    max_retained_finished_jobs: usize = MAX_RETAINED_FINISHED_JOBS,
    finish_counter: u64 = 0,

    pub fn init(
        allocator: Allocator,
        io: Io,
        home: []const u8,
        environ_map: ?*const std.process.Environ.Map,
        default_overrides: cli.CliOverrides,
    ) !JobManager {
        return .{
            .allocator = allocator,
            .io = io,
            .home = try allocator.dupe(u8, home),
            .environ_map = environ_map,
            .default_overrides = default_overrides,
            .jobs = std.StringHashMap(*AsyncJob).init(allocator),
        };
    }

    /// Cancels all active async jobs AND in-flight synchronous `runSync` calls immediately
    /// (safe to call from the signal watcher thread).
    pub fn cancelAll(self: *JobManager) void {
        self.cancelling_all.store(true, .seq_cst);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var it = self.jobs.valueIterator();
        while (it.next()) |job_ptr| {
            const job = job_ptr.*;
            job.cancel_requested.store(true, .seq_cst);
            job.control.cancel();
        }
        for (self.sync_controls.items) |ctrl| {
            ctrl.cancel();
        }
    }

    /// Cancels every active async and sync run in parallel, joins all worker threads, and frees resources.
    pub fn deinit(self: *JobManager) void {
        // Pass 1: cancel all active async and sync runs immediately so they unwind concurrently.
        self.cancelAll();
        // Pass 2: join every worker thread before destroying job state.
        {
            var it = self.jobs.iterator();
            while (it.next()) |entry| {
                const job = entry.value_ptr.*;
                if (job.worker) |w| {
                    w.join();
                    job.worker = null;
                }
            }
        }
        // Pass 3: free all jobs and map entries.
        {
            var it = self.jobs.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.*.deinit();
                self.allocator.destroy(entry.value_ptr.*);
                self.allocator.free(entry.key_ptr.*);
            }
        }
        self.sync_controls.deinit(self.allocator);
        self.jobs.deinit();
        self.allocator.free(self.home);
    }

    fn prepareSession(self: *JobManager, args: ToolRunArgs, default_steerable: bool) !PreparedSession {
        const task_trimmed = std.mem.trim(u8, args.task, " \t\r\n");
        if (task_trimmed.len == 0) return error.EmptyTask;

        const steerable = args.steerable orelse (self.default_overrides.steerable or default_steerable);

        // Continuing an existing session by ID or unique prefix.
        if (args.session_id) |sid_raw| {
            const sid_trimmed = std.mem.trim(u8, sid_raw, " \t\r\n");
            if (sid_trimmed.len > 0) {
                const sdir = (try store.findSessionByPrefix(self.allocator, self.io, self.home, sid_trimmed)) orelse
                    return error.SessionNotFound;
                errdefer self.allocator.free(sdir);

                const sid = try self.allocator.dupe(u8, std.fs.path.basename(std.mem.trimEnd(u8, sdir, "/")));
                errdefer self.allocator.free(sid);

                const msg = try self.allocator.dupe(u8, task_trimmed);
                errdefer self.allocator.free(msg);

                const model_ovr = if (args.model orelse self.default_overrides.model) |m|
                    try self.allocator.dupe(u8, m)
                else
                    null;
                errdefer if (model_ovr) |m| self.allocator.free(m);

                const effort_ovr = if (args.effort orelse self.default_overrides.effort) |e|
                    try self.allocator.dupe(u8, e)
                else
                    null;

                return .{
                    .session_id = sid,
                    .session_dir = sdir,
                    .message = msg,
                    .interactive = true,
                    .model_override = model_ovr,
                    .effort_override = effort_ovr,
                    .steerable = steerable,
                };
            }
        }

        // Fresh session directory
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd: []const u8 = if (args.cwd) |c| blk: {
            const ct = std.mem.trim(u8, c, " \t\r\n");
            if (ct.len > 0) break :blk ct;
            const n = try std.process.currentPath(self.io, &cwd_buf);
            break :blk cwd_buf[0..n];
        } else blk: {
            const n = try std.process.currentPath(self.io, &cwd_buf);
            break :blk cwd_buf[0..n];
        };

        var overrides = self.default_overrides;
        if (args.raw_args) |rv| overrides.applyJson(rv);
        if (args.model) |m| overrides.model = m;
        if (args.effort) |e| overrides.effort = e;
        if (args.provider) |p| overrides.provider = p;
        if (args.api_base) |u| overrides.api_base = u;
        if (args.api_key_env) |k| overrides.api_key_env = k;
        if (args.auth) |am| overrides.auth_mode = am;
        if (args.shell_mode) |sm| overrides.shell_mode = sm;
        if (args.stream) |st| overrides.no_stream = !st;
        if (args.no_project_instructions) |npi| overrides.no_project_instructions = npi;
        overrides.steerable = steerable;

        const cfg_json = try cli.buildSessionConfigJson(
            self.allocator,
            self.io,
            self.home,
            cwd,
            self.environ_map,
            overrides,
        );
        defer self.allocator.free(cfg_json);

        const sdir = try store.createSessionDir(self.allocator, self.io, self.home, cwd, false, cfg_json);
        errdefer self.allocator.free(sdir);

        const sid = try self.allocator.dupe(u8, std.fs.path.basename(std.mem.trimEnd(u8, sdir, "/")));
        errdefer self.allocator.free(sid);

        const ctx_block = try store.buildContextBlockForSession(self.allocator, self.io, .{
            .home = self.home,
            .cwd = cwd,
            .config_json = cfg_json,
            .include_project = !overrides.no_project_instructions,
            .environ_map = self.environ_map,
        });
        defer self.allocator.free(ctx_block);

        const full_task = try std.fmt.allocPrint(self.allocator, "{s}{s}\n", .{ ctx_block, task_trimmed });
        defer self.allocator.free(full_task);
        const task_path = try std.fmt.allocPrint(self.allocator, "{s}/task.md", .{sdir});
        defer self.allocator.free(task_path);
        try store.writeFileAtomic(self.allocator, self.io, task_path, full_task, false);

        return .{
            .session_id = sid,
            .session_dir = sdir,
            .message = null,
            .interactive = false,
            .model_override = null,
            .effort_override = null,
            .steerable = steerable,
        };
    }

    pub fn runSync(self: *JobManager, args: ToolRunArgs) !SyncRunResult {
        var prep = try self.prepareSession(args, false);
        defer prep.deinit(self.allocator);

        var control = runner.RunControl.init(self.allocator, self.io);
        defer control.deinit();

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.cancelling_all.load(.seq_cst)) {
                control.cancel();
            }
            try self.sync_controls.append(self.allocator, &control);
        }
        defer {
            self.mutex.lockUncancelable(self.io);
            for (self.sync_controls.items, 0..) |c, idx| {
                if (c == &control) {
                    _ = self.sync_controls.swapRemove(idx);
                    break;
                }
            }
            self.mutex.unlock(self.io);
        }

        var outcome = try runner.runSession(self.allocator, self.io, .{
            .session_dir = prep.session_dir,
            .home_dir = self.home,
            .environ_map = self.environ_map,
            .message = prep.message,
            .interactive = prep.interactive,
            .steerable = prep.steerable,
            .control = &control,
            .model_override = prep.model_override,
            .effort_override = prep.effort_override,
        });
        errdefer outcome.deinit(self.allocator);

        const sid = try self.allocator.dupe(u8, prep.session_id);
        errdefer self.allocator.free(sid);

        const summary = outcome.summary;
        const model = outcome.model;
        self.allocator.free(outcome.session_dir);

        return .{
            .status = outcome.status,
            .summary = summary,
            .session_id = sid,
            .model = model,
            .meta = outcome.meta,
        };
    }

    pub fn startJob(self: *JobManager, args: ToolRunArgs) !StartJobResult {
        self.reapAndEvictFinishedJobs();

        var prep = try self.prepareSession(args, true);
        errdefer prep.deinit(self.allocator);

        var rand_bytes: [6]u8 = undefined;
        self.io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const job_id = try std.fmt.allocPrint(self.allocator, "job-{s}", .{&rand_hex});
        var job_id_owned = true;
        errdefer if (job_id_owned) self.allocator.free(job_id);

        var job_owned = true;
        const job = try self.allocator.create(AsyncJob);
        const home_dup = self.allocator.dupe(u8, self.home) catch |err| {
            self.allocator.destroy(job);
            return err;
        };
        const init_status = self.allocator.dupe(u8, "running") catch |err| {
            self.allocator.free(home_dup);
            self.allocator.destroy(job);
            return err;
        };
        const init_summary = self.allocator.dupe(u8, "") catch |err| {
            self.allocator.free(init_status);
            self.allocator.free(home_dup);
            self.allocator.destroy(job);
            return err;
        };

        // Transfer ownership of `job_id`, `prep`, `home_dup`, `init_status`, `init_summary` into `job`.
        job.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .job_id = job_id,
            .session_id = prep.session_id,
            .session_dir = prep.session_dir,
            .home_dir = home_dup,
            .environ_map = self.environ_map,
            .message = prep.message,
            .interactive = prep.interactive,
            .model_override = prep.model_override,
            .effort_override = prep.effort_override,
            .steerable = prep.steerable,
            .control = runner.RunControl.init(self.allocator, self.io),
            .status = init_status,
            .summary = init_summary,
        };
        // Disarm `prep` and `job_id` cleanup — `job` now owns them exclusively.
        job_id_owned = false;
        prep.session_id = &.{};
        prep.session_dir = &.{};
        prep.message = null;
        prep.model_override = null;
        prep.effort_override = null;
        errdefer if (job_owned) {
            job.deinit();
            self.allocator.destroy(job);
        };

        const ret_job_id = try self.allocator.dupe(u8, job.job_id);
        errdefer self.allocator.free(ret_job_id);
        const ret_session_id = try self.allocator.dupe(u8, job.session_id);
        errdefer self.allocator.free(ret_session_id);

        const map_key = try self.allocator.dupe(u8, job.job_id);
        var map_key_owned = true;
        errdefer if (map_key_owned) self.allocator.free(map_key);

        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        try self.jobs.put(map_key, job);
        map_key_owned = false;
        errdefer {
            if (self.jobs.fetchRemove(job.job_id)) |kv| {
                self.allocator.free(kv.key);
            }
        }

        job.worker = try std.Thread.spawn(.{}, jobWorkerMain, .{job});
        job_owned = false;

        return .{
            .job_id = ret_job_id,
            .session_id = ret_session_id,
        };
    }

    fn acquireJob(self: *JobManager, job_id: []const u8) !?*AsyncJob {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const job = self.jobs.get(job_id) orelse return null;
        job.active_refs += 1;
        return job;
    }

    fn releaseJob(self: *JobManager, job: *AsyncJob) void {
        self.mutex.lockUncancelable(self.io);
        std.debug.assert(job.active_refs > 0);
        job.active_refs -= 1;
        self.mutex.unlock(self.io);
    }

    /// Joins completed `AsyncJob` worker threads outside `self.mutex` so finished threads never linger.
    pub fn reapFinishedJobThreads(self: *JobManager) void {
        const WorkerJoin = struct { job: *AsyncJob, thread: std.Thread };
        var pass: usize = 0;
        while (pass < 64) : (pass += 1) {
            var batch: [16]WorkerJoin = undefined;
            var batch_len: usize = 0;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                var it = self.jobs.valueIterator();
                while (it.next()) |job_ptr| {
                    const job = job_ptr.*;
                    if (job.worker != null and job.worker_finished.load(.acquire)) {
                        const th = job.worker.?;
                        job.worker = null;
                        job.active_refs += 1;
                        if (job.finished_seq == 0) {
                            self.finish_counter += 1;
                            job.finished_seq = self.finish_counter;
                        }
                        batch[batch_len] = .{ .job = job, .thread = th };
                        batch_len += 1;
                        if (batch_len == batch.len) break;
                    }
                }
            }
            if (batch_len == 0) break;
            for (batch[0..batch_len]) |item| {
                item.thread.join();
                self.releaseJob(item.job);
            }
            if (batch_len < batch.len) break;
        }
    }

    /// Reaps finished job worker threads and evicts oldest unreferenced finished jobs beyond
    /// `max_retained_finished_jobs` (default 128) so long-running `hz mcp-serve` stays bounded.
    pub fn reapAndEvictFinishedJobs(self: *JobManager) void {
        self.reapFinishedJobThreads();

        var pass: usize = 0;
        while (pass < 64) : (pass += 1) {
            var victims: [16]*AsyncJob = undefined;
            var victims_len: usize = 0;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);

                while (victims_len < victims.len) {
                    var finished_count: usize = 0;
                    var oldest_key: ?[]const u8 = null;
                    var oldest_seq: u64 = std.math.maxInt(u64);

                    var it = self.jobs.iterator();
                    while (it.next()) |entry| {
                        const job = entry.value_ptr.*;
                        if (job.worker != null or !job.worker_finished.load(.acquire)) continue;
                        if (job.finished_seq == 0) {
                            self.finish_counter += 1;
                            job.finished_seq = self.finish_counter;
                        }
                        if (job.active_refs > 0) continue;
                        finished_count += 1;
                        if (oldest_key == null or job.finished_seq < oldest_seq) {
                            oldest_key = entry.key_ptr.*;
                            oldest_seq = job.finished_seq;
                        }
                    }

                    if (finished_count <= self.max_retained_finished_jobs) break;
                    const vkey = oldest_key orelse break;
                    if (self.jobs.fetchRemove(vkey)) |kv| {
                        self.allocator.free(kv.key);
                        victims[victims_len] = kv.value;
                        victims_len += 1;
                    } else {
                        break;
                    }
                }
            }
            if (victims_len == 0) break;
            for (victims[0..victims_len]) |job| {
                job.deinit();
                self.allocator.destroy(job);
            }
            if (victims_len < victims.len) break;
        }
    }

    pub fn steerJob(self: *JobManager, job_id: []const u8, text: []const u8) !void {
        const job = (try self.acquireJob(job_id)) orelse return error.UnknownJob;
        defer self.releaseJob(job);

        try job.state_mutex.lock(self.io);
        const is_done = job.done;
        job.state_mutex.unlock(self.io);
        if (is_done) return error.JobNotRunning;

        try job.control.steer(text);

        job.state_mutex.lockUncancelable(self.io);
        job.appendEventLocked("steer", job.turns, text);
        job.state_mutex.unlock(self.io);
    }

    pub fn getStatus(self: *JobManager, allocator: Allocator, job_id: []const u8) !?JobStatusSnapshot {
        const job = (try self.acquireJob(job_id)) orelse return null;
        defer self.reapFinishedJobThreads();
        defer self.releaseJob(job);

        try job.state_mutex.lock(self.io);
        defer job.state_mutex.unlock(self.io);

        const jid = try allocator.dupe(u8, job.job_id);
        errdefer allocator.free(jid);
        const sid = try allocator.dupe(u8, job.session_id);
        errdefer allocator.free(sid);
        const st = try allocator.dupe(u8, job.status);
        errdefer allocator.free(st);
        const sum = try allocator.dupe(u8, job.summary);
        errdefer allocator.free(sum);

        var evs = try allocator.alloc(JobEvent, job.recent_events.items.len);
        var filled: usize = 0;
        errdefer {
            for (evs[0..filled]) |*e| e.deinit(allocator);
            allocator.free(evs);
        }
        for (job.recent_events.items, 0..) |ev, idx| {
            const ev_name = try allocator.dupe(u8, ev.event);
            errdefer allocator.free(ev_name);
            const ev_detail = try allocator.dupe(u8, ev.detail);
            evs[idx] = .{
                .event = ev_name,
                .turn = ev.turn,
                .detail = ev_detail,
                .timestamp_ms = ev.timestamp_ms,
            };
            filled += 1;
        }

        return .{
            .job_id = jid,
            .session_id = sid,
            .status = st,
            .done = job.done,
            .turns = job.turns,
            .tool_calls = job.tool_calls,
            .model_calls = job.model_calls,
            .input_tokens = job.input_tokens,
            .output_tokens = job.output_tokens,
            .cost_usd = job.cost_usd,
            .summary = sum,
            .recent_events = evs,
        };
    }

    pub fn cancelJob(self: *JobManager, allocator: Allocator, job_id: []const u8) !?CancelJobResult {
        const job = (try self.acquireJob(job_id)) orelse return null;
        defer self.reapFinishedJobThreads();
        defer self.releaseJob(job);

        try job.state_mutex.lock(self.io);
        const already_done = job.done;
        if (!already_done) {
            job.cancel_requested.store(true, .seq_cst);
            job.appendEventLocked("cancel_requested", job.turns, "cancelled via hz_cancel");
        }
        const st = try allocator.dupe(u8, job.status);
        job.state_mutex.unlock(self.io);

        if (!already_done) {
            job.control.cancel();
        }

        return .{
            .cancelled = !already_done,
            .status = st,
        };
    }
};

// -------------------------------------------------------------------------
// MCP JSON-RPC 2.0 Dispatcher (`McpServer`)
// -------------------------------------------------------------------------

pub const McpServer = struct {
    allocator: Allocator,
    io: Io,
    jobs: JobManager,

    pub fn init(
        allocator: Allocator,
        io: Io,
        home: []const u8,
        environ_map: ?*const std.process.Environ.Map,
        default_overrides: cli.CliOverrides,
    ) !McpServer {
        return .{
            .allocator = allocator,
            .io = io,
            .jobs = try JobManager.init(allocator, io, home, environ_map, default_overrides),
        };
    }

    pub fn cancelAllJobs(self: *McpServer) void {
        self.jobs.cancelAll();
    }

    pub fn deinit(self: *McpServer) void {
        self.jobs.deinit();
    }

    /// Processes a single JSON-RPC 2.0 payload (object or batch array).
    /// Returns an owned minified JSON reply string, or `null` for notifications (no response).
    pub fn handleJsonRpc(self: *McpServer, raw_json: []const u8) !?[]u8 {
        const trimmed = std.mem.trim(u8, raw_json, " \t\r\n");
        if (trimmed.len == 0) return null;

        var parsed = json_util.parse(self.allocator, trimmed) catch {
            return try buildJsonRpcError(self.allocator, null, ERR_PARSE, "Parse error: invalid JSON");
        };
        defer parsed.deinit();

        switch (parsed.value) {
            .object => return try self.handleSingleRequest(parsed.value),
            .array => |arr| {
                if (arr.items.len == 0) {
                    return try buildJsonRpcError(self.allocator, null, ERR_INVALID_REQUEST, "Invalid Request: empty batch");
                }
                var aa = std.heap.ArenaAllocator.init(self.allocator);
                defer aa.deinit();
                const a = aa.allocator();
                var replies = json_util.Array.init(a);

                for (arr.items) |item| {
                    if (item != .object) {
                        const err_s = try buildJsonRpcError(self.allocator, null, ERR_INVALID_REQUEST, "Invalid Request");
                        defer self.allocator.free(err_s);
                        try replies.append(try json_util.parseLeaky(a, err_s));
                        continue;
                    }
                    if (try self.handleSingleRequest(item)) |rep_s| {
                        defer self.allocator.free(rep_s);
                        try replies.append(try json_util.parseLeaky(a, rep_s));
                    }
                }
                if (replies.items.len == 0) return null;
                return try json_util.stringify(self.allocator, Value{ .array = replies });
            },
            else => return try buildJsonRpcError(self.allocator, null, ERR_INVALID_REQUEST, "Invalid Request: expected JSON object"),
        }
    }

    fn handleSingleRequest(self: *McpServer, req: Value) !?[]u8 {
        const id_val = req.object.get("id");
        const is_notification = id_val == null;

        const method = json_util.getString(req, "method") orelse {
            return try buildJsonRpcError(self.allocator, id_val, ERR_INVALID_REQUEST, "Invalid Request: missing 'method'");
        };

        // Notifications produce no JSON-RPC response (202 Accepted on Streamable HTTP).
        if (std.mem.eql(u8, method, "notifications/initialized") or std.mem.startsWith(u8, method, "notifications/")) {
            return null;
        }

        if (std.mem.eql(u8, method, "initialize")) {
            if (is_notification) return null;
            return try self.handleInitialize(id_val.?);
        }
        if (std.mem.eql(u8, method, "ping")) {
            if (is_notification) return null;
            var aa = std.heap.ArenaAllocator.init(self.allocator);
            defer aa.deinit();
            return try buildJsonRpcResult(self.allocator, id_val.?, .{ .object = .empty });
        }
        if (std.mem.eql(u8, method, "tools/list")) {
            if (is_notification) return null;
            return try self.handleToolsList(id_val.?);
        }
        if (std.mem.eql(u8, method, "tools/call")) {
            const params = req.object.get("params") orelse Value{ .object = .empty };
            if (is_notification) return null;
            return try self.handleToolsCall(id_val.?, params);
        }

        if (is_notification) return null;
        var err_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "Method not found: {s}", .{method[0..core.output.utf8FloorBoundary(method, 120)]}) catch "Method not found";
        return try buildJsonRpcError(self.allocator, id_val, ERR_METHOD_NOT_FOUND, msg);
    }

    fn handleInitialize(self: *McpServer, id_val: Value) ![]u8 {
        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var tools_cap: json_util.ObjectMap = .empty;
        var caps: json_util.ObjectMap = .empty;
        try json_util.putValue(a, &caps, "tools", .{ .object = tools_cap });
        _ = &tools_cap;

        var info: json_util.ObjectMap = .empty;
        try json_util.putString(a, &info, "name", SERVER_NAME);
        try json_util.putString(a, &info, "version", SERVER_VERSION);

        var result: json_util.ObjectMap = .empty;
        try json_util.putString(a, &result, "protocolVersion", PROTOCOL_VERSION);
        try json_util.putValue(a, &result, "capabilities", .{ .object = caps });
        try json_util.putValue(a, &result, "serverInfo", .{ .object = info });

        return try buildJsonRpcResult(self.allocator, id_val, .{ .object = result });
    }

    fn handleToolsList(self: *McpServer, id_val: Value) ![]u8 {
        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        const tools_val = try buildToolsListResult(a);
        return try buildJsonRpcResult(self.allocator, id_val, tools_val);
    }

    fn handleToolsCall(self: *McpServer, id_val: Value, params: Value) ![]u8 {
        if (params != .object) {
            return try buildJsonRpcError(self.allocator, id_val, ERR_INVALID_PARAMS, "Invalid params: expected object");
        }
        const raw_name = json_util.getString(params, "name") orelse {
            return try buildJsonRpcError(self.allocator, id_val, ERR_INVALID_PARAMS, "Invalid params: missing tool 'name'");
        };
        const args_val: Value = if (params.object.get("arguments")) |av| blk: {
            if (av == .null) break :blk Value{ .object = .empty };
            if (av != .object) {
                return try buildJsonRpcError(self.allocator, id_val, ERR_INVALID_PARAMS, "Invalid params: 'arguments' must be an object");
            }
            break :blk av;
        } else Value{ .object = .empty };

        if (std.mem.eql(u8, raw_name, "hz_run") or std.mem.eql(u8, raw_name, "handz_run")) {
            return try self.toolRun(id_val, args_val);
        }
        if (std.mem.eql(u8, raw_name, "hz_start") or std.mem.eql(u8, raw_name, "handz_start")) {
            return try self.toolStart(id_val, args_val);
        }
        if (std.mem.eql(u8, raw_name, "hz_steer") or std.mem.eql(u8, raw_name, "handz_steer")) {
            return try self.toolSteer(id_val, args_val);
        }
        if (std.mem.eql(u8, raw_name, "hz_status") or std.mem.eql(u8, raw_name, "handz_status")) {
            return try self.toolStatus(id_val, args_val);
        }
        if (std.mem.eql(u8, raw_name, "hz_cancel") or std.mem.eql(u8, raw_name, "handz_cancel")) {
            return try self.toolCancel(id_val, args_val);
        }

        var err_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "Unknown tool: {s}", .{raw_name[0..core.output.utf8FloorBoundary(raw_name, 120)]}) catch "Unknown tool";
        return try buildJsonRpcError(self.allocator, id_val, ERR_INVALID_PARAMS, msg);
    }

    fn parseRunToolArgs(args_val: Value) ?ToolRunArgs {
        const task = json_util.getString(args_val, "task") orelse return null;
        return .{
            .task = task,
            .cwd = json_util.getString(args_val, "cwd"),
            .model = json_util.getString(args_val, "model"),
            .provider = json_util.getString(args_val, "provider"),
            .api_base = json_util.getString(args_val, "api_base"),
            .effort = json_util.getString(args_val, "effort"),
            .shell_mode = json_util.getString(args_val, "shell_mode"),
            .session_id = json_util.getString(args_val, "session_id"),
            .auth = json_util.getString(args_val, "auth"),
            .api_key_env = json_util.getString(args_val, "api_key_env"),
            .stream = json_util.getBool(args_val, "stream"),
            .steerable = json_util.getBool(args_val, "steerable"),
            .no_project_instructions = json_util.getBool(args_val, "no_project_instructions"),
            .raw_args = args_val,
        };
    }

    fn toolRun(self: *McpServer, id_val: Value, args_val: Value) ![]u8 {
        const run_args = parseRunToolArgs(args_val) orelse {
            return try buildMcpToolError(self.allocator, id_val, "missing required argument 'task'");
        };

        var res = self.jobs.runSync(run_args) catch |err| {
            return try buildMcpToolErrorFromErr(self.allocator, id_val, err);
        };
        defer res.deinit(self.allocator);

        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var usage: json_util.ObjectMap = .empty;
        try json_util.putInt(a, &usage, "turns", @intCast(res.meta.turn));
        try json_util.putInt(a, &usage, "model_calls", @intCast(res.meta.model_calls));
        try json_util.putInt(a, &usage, "tool_calls", @intCast(res.meta.tool_calls));
        try json_util.putInt(a, &usage, "input_tokens", @intCast(res.meta.input_tokens));
        try json_util.putInt(a, &usage, "cached_tokens", @intCast(res.meta.cached_tokens));
        try json_util.putInt(a, &usage, "cache_write_tokens", @intCast(res.meta.cache_write_tokens));
        try json_util.putInt(a, &usage, "output_tokens", @intCast(res.meta.output_tokens));
        try json_util.putInt(a, &usage, "reasoning_tokens", @intCast(res.meta.reasoning_tokens));
        try json_util.putFloat(a, &usage, "cost_usd", res.meta.cost_usd);

        var payload: json_util.ObjectMap = .empty;
        try json_util.putString(a, &payload, "status", res.status.toString());
        try json_util.putString(a, &payload, "summary", res.summary);
        try json_util.putString(a, &payload, "session_id", res.session_id);
        try json_util.putString(a, &payload, "model", res.model);
        try json_util.putValue(a, &payload, "usage", .{ .object = usage });

        const text = try json_util.stringify(a, Value{ .object = payload });
        return try buildMcpToolResult(self.allocator, id_val, text, res.status.isErrorExit());
    }

    fn toolStart(self: *McpServer, id_val: Value, args_val: Value) ![]u8 {
        const run_args = parseRunToolArgs(args_val) orelse {
            return try buildMcpToolError(self.allocator, id_val, "missing required argument 'task'");
        };

        var started = self.jobs.startJob(run_args) catch |err| {
            return try buildMcpToolErrorFromErr(self.allocator, id_val, err);
        };
        defer started.deinit(self.allocator);

        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var payload: json_util.ObjectMap = .empty;
        try json_util.putString(a, &payload, "job_id", started.job_id);
        try json_util.putString(a, &payload, "session_id", started.session_id);
        try json_util.putString(a, &payload, "status", "running");

        const text = try json_util.stringify(a, Value{ .object = payload });
        return try buildMcpToolResult(self.allocator, id_val, text, false);
    }

    fn toolSteer(self: *McpServer, id_val: Value, args_val: Value) ![]u8 {
        const job_id = json_util.getString(args_val, "job_id") orelse {
            return try buildMcpToolError(self.allocator, id_val, "missing required argument 'job_id'");
        };
        const text_msg = json_util.getString(args_val, "text") orelse {
            return try buildMcpToolError(self.allocator, id_val, "missing required argument 'text'");
        };

        self.jobs.steerJob(job_id, text_msg) catch |err| {
            return try buildMcpToolErrorFromErr(self.allocator, id_val, err);
        };

        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var payload: json_util.ObjectMap = .empty;
        try json_util.putString(a, &payload, "job_id", job_id);
        try json_util.putBool(a, &payload, "steered", true);

        const text = try json_util.stringify(a, Value{ .object = payload });
        return try buildMcpToolResult(self.allocator, id_val, text, false);
    }

    fn toolStatus(self: *McpServer, id_val: Value, args_val: Value) ![]u8 {
        const job_id = json_util.getString(args_val, "job_id") orelse {
            return try buildMcpToolError(self.allocator, id_val, "missing required argument 'job_id'");
        };

        var snap = (try self.jobs.getStatus(self.allocator, job_id)) orelse {
            return try buildMcpToolError(self.allocator, id_val, "unknown job_id");
        };
        defer snap.deinit(self.allocator);

        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var ev_arr = json_util.Array.init(a);
        try ev_arr.ensureTotalCapacity(snap.recent_events.len);
        for (snap.recent_events) |ev| {
            var eo: json_util.ObjectMap = .empty;
            try json_util.putString(a, &eo, "event", ev.event);
            try json_util.putInt(a, &eo, "turn", @intCast(ev.turn));
            try json_util.putString(a, &eo, "detail", ev.detail);
            try json_util.putInt(a, &eo, "timestamp_ms", ev.timestamp_ms);
            try ev_arr.append(.{ .object = eo });
        }

        var usage: json_util.ObjectMap = .empty;
        try json_util.putInt(a, &usage, "model_calls", @intCast(snap.model_calls));
        try json_util.putInt(a, &usage, "input_tokens", @intCast(snap.input_tokens));
        try json_util.putInt(a, &usage, "output_tokens", @intCast(snap.output_tokens));
        try json_util.putFloat(a, &usage, "cost_usd", snap.cost_usd);

        var payload: json_util.ObjectMap = .empty;
        try json_util.putString(a, &payload, "job_id", snap.job_id);
        try json_util.putString(a, &payload, "session_id", snap.session_id);
        try json_util.putString(a, &payload, "status", snap.status);
        try json_util.putInt(a, &payload, "turns", @intCast(snap.turns));
        try json_util.putInt(a, &payload, "tool_calls", @intCast(snap.tool_calls));
        try json_util.putString(a, &payload, "summary", snap.summary);
        try json_util.putValue(a, &payload, "recent_events", .{ .array = ev_arr });
        try json_util.putBool(a, &payload, "done", snap.done);
        try json_util.putValue(a, &payload, "usage", .{ .object = usage });

        const text = try json_util.stringify(a, Value{ .object = payload });
        return try buildMcpToolResult(self.allocator, id_val, text, false);
    }

    fn toolCancel(self: *McpServer, id_val: Value, args_val: Value) ![]u8 {
        const job_id = json_util.getString(args_val, "job_id") orelse {
            return try buildMcpToolError(self.allocator, id_val, "missing required argument 'job_id'");
        };

        var res = (try self.jobs.cancelJob(self.allocator, job_id)) orelse {
            return try buildMcpToolError(self.allocator, id_val, "unknown job_id");
        };
        defer res.deinit(self.allocator);

        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var payload: json_util.ObjectMap = .empty;
        try json_util.putString(a, &payload, "job_id", job_id);
        try json_util.putBool(a, &payload, "cancelled", res.cancelled);
        try json_util.putString(a, &payload, "status", res.status);

        const text = try json_util.stringify(a, Value{ .object = payload });
        return try buildMcpToolResult(self.allocator, id_val, text, false);
    }
};

// -------------------------------------------------------------------------
// JSON-RPC & MCP Schema Builders
// -------------------------------------------------------------------------

fn buildJsonRpcResult(allocator: Allocator, id_val: Value, result_val: Value) ![]u8 {
    var aa = std.heap.ArenaAllocator.init(allocator);
    defer aa.deinit();
    const a = aa.allocator();

    var root: json_util.ObjectMap = .empty;
    try json_util.putString(a, &root, "jsonrpc", "2.0");
    try json_util.putValue(a, &root, "id", try json_util.clone(a, id_val));
    try json_util.putValue(a, &root, "result", try json_util.clone(a, result_val));
    return try json_util.stringify(allocator, Value{ .object = root });
}

fn buildJsonRpcError(allocator: Allocator, id_val: ?Value, code: i64, message: []const u8) ![]u8 {
    var aa = std.heap.ArenaAllocator.init(allocator);
    defer aa.deinit();
    const a = aa.allocator();

    var err_obj: json_util.ObjectMap = .empty;
    try json_util.putInt(a, &err_obj, "code", code);
    try json_util.putString(a, &err_obj, "message", message);

    var root: json_util.ObjectMap = .empty;
    try json_util.putString(a, &root, "jsonrpc", "2.0");
    if (id_val) |iv| {
        try json_util.putValue(a, &root, "id", try json_util.clone(a, iv));
    } else {
        try json_util.putValue(a, &root, "id", .null);
    }
    try json_util.putValue(a, &root, "error", .{ .object = err_obj });
    return try json_util.stringify(allocator, Value{ .object = root });
}

fn buildMcpToolResult(allocator: Allocator, id_val: Value, text: []const u8, is_error: bool) ![]u8 {
    var aa = std.heap.ArenaAllocator.init(allocator);
    defer aa.deinit();
    const a = aa.allocator();

    var block: json_util.ObjectMap = .empty;
    try json_util.putString(a, &block, "type", "text");
    try json_util.putString(a, &block, "text", text);

    var content = json_util.Array.init(a);
    try content.append(.{ .object = block });

    var result: json_util.ObjectMap = .empty;
    try json_util.putValue(a, &result, "content", .{ .array = content });
    try json_util.putBool(a, &result, "isError", is_error);

    return try buildJsonRpcResult(allocator, id_val, .{ .object = result });
}

fn buildMcpToolError(allocator: Allocator, id_val: Value, message: []const u8) ![]u8 {
    var aa = std.heap.ArenaAllocator.init(allocator);
    defer aa.deinit();
    const a = aa.allocator();

    var payload: json_util.ObjectMap = .empty;
    try json_util.putString(a, &payload, "error", message);
    const text = try json_util.stringify(a, Value{ .object = payload });
    return try buildMcpToolResult(allocator, id_val, text, true);
}

fn buildMcpToolErrorFromErr(allocator: Allocator, id_val: Value, err: anyerror) ![]u8 {
    const msg: []const u8 = switch (err) {
        error.EmptyTask => "argument 'task' must not be empty",
        error.SessionNotFound => "no unique session matches the given 'session_id'",
        error.SessionBusy => "session is already locked by another active run",
        error.UnknownJob => "unknown job_id",
        error.JobNotRunning => "job is no longer running",
        else => @errorName(err),
    };
    return try buildMcpToolError(allocator, id_val, msg);
}

fn putStringProp(
    a: Allocator,
    props: *json_util.ObjectMap,
    name: []const u8,
    desc: []const u8,
    enum_vals: ?[]const []const u8,
) !void {
    var p: json_util.ObjectMap = .empty;
    try json_util.putString(a, &p, "type", "string");
    try json_util.putString(a, &p, "description", desc);
    if (enum_vals) |vals| {
        var arr = json_util.Array.init(a);
        for (vals) |v| try arr.append(.{ .string = try a.dupe(u8, v) });
        try json_util.putValue(a, &p, "enum", .{ .array = arr });
    }
    try json_util.putValue(a, props, name, .{ .object = p });
}

fn putBoolProp(a: Allocator, props: *json_util.ObjectMap, name: []const u8, desc: []const u8) !void {
    var p: json_util.ObjectMap = .empty;
    try json_util.putString(a, &p, "type", "boolean");
    try json_util.putString(a, &p, "description", desc);
    try json_util.putValue(a, props, name, .{ .object = p });
}

fn buildRunInputSchema(a: Allocator) !Value {
    var props: json_util.ObjectMap = .empty;
    try putStringProp(a, &props, "task", "Task prompt or follow-up instruction to execute.", null);
    try putStringProp(a, &props, "cwd", "Working directory for the session (defaults to server cwd).", null);
    try putStringProp(a, &props, "model", "Model slug override (e.g. gpt-6.1-sol, claude-opus-5-5, local model).", null);
    try putStringProp(a, &props, "provider", "Provider wire format or preset.", &.{ "openai-responses", "anthropic", "openai-chat", "openrouter", "gemini", "cerebras" });
    try putStringProp(a, &props, "api_base", "Provider API base URL (http://, https://, or unix:///path.sock).", null);
    try putStringProp(a, &props, "effort", "Reasoning effort level.", &.{ "off", "low", "medium", "high", "xhigh", "max" });
    try putStringProp(a, &props, "shell_mode", "Bash tool shell startup mode.", &.{ "fast", "login", "persistent" });
    try putStringProp(a, &props, "session_id", "Existing session ID (or unique prefix) to continue.", null);
    try putStringProp(a, &props, "auth", "Authentication mode override.", &.{ "auto", "chatgpt", "api_key", "none" });
    try putStringProp(a, &props, "api_key_env", "Environment variable holding the provider API key.", null);
    try putBoolProp(a, &props, "stream", "Whether to stream provider responses (default true).");
    try putBoolProp(a, &props, "steerable", "Enable live WebSocket steering when supported by the provider.");
    try putBoolProp(a, &props, "no_project_instructions", "Skip discovering project AGENTS.md and project skills.");

    var req = json_util.Array.init(a);
    try req.append(.{ .string = try a.dupe(u8, "task") });

    var schema: json_util.ObjectMap = .empty;
    try json_util.putString(a, &schema, "type", "object");
    try json_util.putValue(a, &schema, "properties", .{ .object = props });
    try json_util.putValue(a, &schema, "required", .{ .array = req });
    return .{ .object = schema };
}

fn buildJobIdSchema(a: Allocator, include_text: bool) !Value {
    var props: json_util.ObjectMap = .empty;
    try putStringProp(a, &props, "job_id", "Background job ID returned by hz_start.", null);
    if (include_text) {
        try putStringProp(a, &props, "text", "Steering instruction to send to the live job.", null);
    }

    var req = json_util.Array.init(a);
    try req.append(.{ .string = try a.dupe(u8, "job_id") });
    if (include_text) {
        try req.append(.{ .string = try a.dupe(u8, "text") });
    }

    var schema: json_util.ObjectMap = .empty;
    try json_util.putString(a, &schema, "type", "object");
    try json_util.putValue(a, &schema, "properties", .{ .object = props });
    try json_util.putValue(a, &schema, "required", .{ .array = req });
    return .{ .object = schema };
}

fn buildToolDef(a: Allocator, name: []const u8, description: []const u8, schema: Value) !Value {
    var obj: json_util.ObjectMap = .empty;
    try json_util.putString(a, &obj, "name", name);
    try json_util.putString(a, &obj, "description", description);
    try json_util.putValue(a, &obj, "inputSchema", schema);
    return .{ .object = obj };
}

fn buildToolsListResult(a: Allocator) !Value {
    var tools = json_util.Array.init(a);

    try tools.append(try buildToolDef(
        a,
        "hz_run",
        "Run a coding-agent task synchronously to completion in handz (hz) and return JSON with status, summary, session_id, and usage.",
        try buildRunInputSchema(a),
    ));
    try tools.append(try buildToolDef(
        a,
        "hz_start",
        "Start an asynchronous background coding-agent job in handz (hz) and immediately return job_id, session_id, and running status.",
        try buildRunInputSchema(a),
    ));
    try tools.append(try buildToolDef(
        a,
        "hz_steer",
        "Immediately send a live steering message to a running handz background job.",
        try buildJobIdSchema(a, true),
    ));
    try tools.append(try buildToolDef(
        a,
        "hz_status",
        "Check live status, turn/tool counts, summary, and recent events of a handz background job.",
        try buildJobIdSchema(a, false),
    ));
    try tools.append(try buildToolDef(
        a,
        "hz_cancel",
        "Immediately cancel a running handz background job (aborts active HTTP/WS sockets and kills active bash process group).",
        try buildJobIdSchema(a, false),
    ));

    var res: json_util.ObjectMap = .empty;
    try json_util.putValue(a, &res, "tools", .{ .array = tools });
    return .{ .object = res };
}

// -------------------------------------------------------------------------
// Transport 1: Stdio NDJSON JSON-RPC 2.0
// -------------------------------------------------------------------------

fn serveStdioReader(
    allocator: Allocator,
    mcp: *McpServer,
    reader: *Io.Reader,
    writer: *stdio_rpc.LockedLineWriter,
    max_line_bytes: usize,
) !void {
    try serveStdioReaderInterruptible(allocator, mcp, reader, writer, max_line_bytes, null, null);
}

fn serveStdioReaderInterruptible(
    allocator: Allocator,
    mcp: *McpServer,
    reader: *Io.Reader,
    writer: *stdio_rpc.LockedLineWriter,
    max_line_bytes: usize,
    stdin_fd: ?std.posix.fd_t,
    stop: ?*const stdio_rpc.StopWakeup,
) !void {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

    while (!writer.hasFailed()) {
        if (stop) |st| {
            if (st.isStopped()) break;
        }
        const res = try stdio_rpc.readLineBoundedInterruptible(allocator, reader, &line_buf, max_line_bytes, stdin_fd, stop);
        switch (res) {
            .eof => break,
            .too_long => {
                const err_reply = try buildJsonRpcError(
                    allocator,
                    null,
                    ERR_PARSE,
                    "Parse error: request line exceeds maximum length",
                );
                defer allocator.free(err_reply);
                writer.writeLine(err_reply) catch break;
            },
            .line => |line| {
                if (try mcp.handleJsonRpc(line)) |reply| {
                    defer allocator.free(reply);
                    writer.writeLine(reply) catch break;
                }
            },
        }
    }
}

fn runStdioLoop(allocator: Allocator, io: Io, mcp: *McpServer) !u8 {
    signal_guard.ignoreSigPipe();

    var stop_wakeup = stdio_rpc.StopWakeup.init();
    defer stop_wakeup.deinit();

    const StopBridge = struct {
        mcp: *McpServer,
        wakeup: *stdio_rpc.StopWakeup,

        fn onSignal(ctx: *anyopaque, _: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mcp.cancelAllJobs();
            self.wakeup.trigger();
        }
    };
    var bridge = StopBridge{ .mcp = mcp, .wakeup = &stop_wakeup };
    var sig_guard = signal_guard.SignalGuard.init(.{
        .stop_flag = &stop_wakeup.stop_flag,
        .on_signal = .{
            .ctx = @ptrCast(&bridge),
            .func = StopBridge.onSignal,
        },
    });
    sig_guard.install();
    defer sig_guard.deinit();

    var writer = stdio_rpc.LockedLineWriter{ .io = io, .out_file = Io.File.stdout() };
    var in_buf: [8192]u8 = undefined;
    const stdin_file = Io.File.stdin();
    var stdin_r = stdin_file.readerStreaming(io, &in_buf);
    const stdin_fd: ?std.posix.fd_t = if (comptime stdio_rpc.is_posix_stdio) stdin_file.handle else null;
    try serveStdioReaderInterruptible(allocator, mcp, &stdin_r.interface, &writer, stdio_rpc.MAX_LINE_BYTES, stdin_fd, &stop_wakeup);
    const sig = sig_guard.triggeredSignal();
    return if (sig != 0) signal_guard.signalExitCode(sig) else 0;
}

// -------------------------------------------------------------------------
// Transport 2: MCP Streamable HTTP (`std.http.Server`)
// -------------------------------------------------------------------------

const ConnWorker = struct {
    server: *HttpMcpServer,
    conn: Io.net.Stream,
    thread: ?std.Thread = null,
    finished: std.atomic.Value(bool) = .init(false),
};

pub const HttpMcpServer = struct {
    allocator: Allocator,
    io: Io,
    mcp: *McpServer,
    net_server: Io.net.Server,
    default_session_id: [36]u8,
    token: ?[]u8 = null,
    stop: std.atomic.Value(bool) = .init(false),
    active_conns: std.atomic.Value(usize) = .init(0),
    max_concurrent_conns: usize = MAX_CONCURRENT_CONNS,
    workers: std.ArrayList(*ConnWorker) = .empty,
    conn_mutex: Io.Mutex = .init,
    open_fds: std.ArrayList(std.posix.fd_t) = .empty,

    pub fn init(
        allocator: Allocator,
        io: Io,
        mcp: *McpServer,
        bind_addr: Io.net.IpAddress,
    ) !HttpMcpServer {
        return initWithToken(allocator, io, mcp, bind_addr, null);
    }

    pub fn initWithToken(
        allocator: Allocator,
        io: Io,
        mcp: *McpServer,
        bind_addr: Io.net.IpAddress,
        token: ?[]const u8,
    ) !HttpMcpServer {
        signal_guard.ignoreSigPipe();
        const tok_dup: ?[]u8 = if (token) |t|
            (if (t.len > 0) try allocator.dupe(u8, t) else null)
        else
            null;
        errdefer if (tok_dup) |td| allocator.free(td);

        const net_srv = try bind_addr.listen(io, .{ .reuse_address = true });
        const hex32 = store.generateUuidHex32(io);
        return .{
            .allocator = allocator,
            .io = io,
            .mcp = mcp,
            .net_server = net_srv,
            .default_session_id = json_util.formatUuid36(&hex32),
            .token = tok_dup,
        };
    }

    pub fn isAuthorized(self: *const HttpMcpServer, auth_header: ?[]const u8) bool {
        const expected = self.token orelse return true;
        const raw = auth_header orelse return false;
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len < 7) return false;
        if (!std.ascii.eqlIgnoreCase(trimmed[0..7], "Bearer ")) return false;
        const provided = std.mem.trim(u8, trimmed[7..], " \t");
        var h_expected: [32]u8 = undefined;
        var h_provided: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(expected, &h_expected, .{});
        std.crypto.hash.sha2.Sha256.hash(provided, &h_provided, .{});
        return std.crypto.timing_safe.eql([32]u8, h_expected, h_provided);
    }

    pub fn port(self: *const HttpMcpServer) u16 {
        return self.net_server.socket.address.getPort();
    }

    fn registerOpenFd(self: *HttpMcpServer, fd: std.posix.fd_t) bool {
        self.conn_mutex.lockUncancelable(self.io);
        defer self.conn_mutex.unlock(self.io);
        if (self.stop.load(.seq_cst)) return false;
        self.open_fds.append(self.allocator, fd) catch |err| {
            var wbuf: [160]u8 = undefined;
            if (std.fmt.bufPrint(&wbuf, "hz mcp-serve: warning: failed to track open connection fd ({s})\n", .{@errorName(err)})) |msg| {
                writeStderr(self.io, msg);
            } else |_| {}
        };
        return true;
    }

    fn unregisterOpenFd(self: *HttpMcpServer, fd: std.posix.fd_t) void {
        self.conn_mutex.lockUncancelable(self.io);
        for (self.open_fds.items, 0..) |item, idx| {
            if (item == fd) {
                _ = self.open_fds.swapRemove(idx);
                break;
            }
        }
        self.conn_mutex.unlock(self.io);
    }

    fn shutdownOpenFds(self: *HttpMcpServer) void {
        self.conn_mutex.lockUncancelable(self.io);
        for (self.open_fds.items) |fd| {
            const s: Io.net.Stream = .{ .socket = .{ .handle = fd, .address = undefined } };
            // Best-effort shutdown; peer may have already closed the socket.
            s.shutdown(self.io, .both) catch {};
        }
        self.conn_mutex.unlock(self.io);
    }

    pub fn shutdown(self: *HttpMcpServer) void {
        self.stop.store(true, .seq_cst);
        self.mcp.cancelAllJobs();
        self.shutdownOpenFds();
        http_server.pokeTcpListener(self.io, self.net_server.socket.address);
    }

    /// Cancels active jobs, shuts down active client sockets, joins all HTTP connection worker
    /// threads, and closes the listening socket.
    pub fn deinit(self: *HttpMcpServer) void {
        self.stop.store(true, .seq_cst);
        self.mcp.cancelAllJobs();
        self.shutdownOpenFds();
        for (self.workers.items) |w| {
            if (w.thread) |t| t.join();
            self.allocator.destroy(w);
        }
        self.workers.deinit(self.allocator);
        self.conn_mutex.lockUncancelable(self.io);
        self.open_fds.deinit(self.allocator);
        self.conn_mutex.unlock(self.io);
        if (self.token) |t| self.allocator.free(t);
        self.net_server.deinit(self.io);
    }

    fn reapFinishedWorkers(self: *HttpMcpServer) void {
        var i: usize = 0;
        while (i < self.workers.items.len) {
            const w = self.workers.items[i];
            if (w.thread != null and w.finished.load(.acquire)) {
                w.thread.?.join();
                self.allocator.destroy(w);
                _ = self.workers.swapRemove(i);
            } else {
                i += 1;
            }
        }
        self.mcp.jobs.reapAndEvictFinishedJobs();
    }

    /// Accept loop; returns once `shutdown()` is called.
    pub fn serve(self: *HttpMcpServer) void {
        while (!self.stop.load(.acquire)) {
            if (comptime is_posix_mcp_serve) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.net_server.socket.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, 1_000) catch 0;
                if (self.stop.load(.acquire)) break;
                if (ready == 0) {
                    self.reapFinishedWorkers();
                    continue;
                }
                if ((pfd[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                    self.io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch {};
                    continue;
                }
            }
            const conn = self.net_server.accept(self.io) catch |err| {
                if (self.stop.load(.acquire)) break;
                if (err == error.ConnectionAborted) continue;
                self.io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch {};
                continue;
            };
            if (self.stop.load(.acquire)) {
                conn.close(self.io);
                break;
            }
            self.reapFinishedWorkers();

            if (self.active_conns.load(.seq_cst) >= self.max_concurrent_conns) {
                http_server.writeStreamBestEffort(self.io, conn, SERVER_BUSY_HTTP_RESPONSE);
                conn.close(self.io);
                continue;
            }

            const worker = self.allocator.create(ConnWorker) catch {
                http_server.writeStreamBestEffort(self.io, conn, SERVER_BUSY_HTTP_RESPONSE);
                conn.close(self.io);
                continue;
            };
            worker.* = .{
                .server = self,
                .conn = conn,
            };
            _ = self.active_conns.fetchAdd(1, .seq_cst);
            worker.thread = std.Thread.spawn(.{}, connWorkerMain, .{worker}) catch {
                _ = self.active_conns.fetchSub(1, .seq_cst);
                self.allocator.destroy(worker);
                http_server.writeStreamBestEffort(self.io, conn, SERVER_BUSY_HTTP_RESPONSE);
                conn.close(self.io);
                continue;
            };
            self.workers.append(self.allocator, worker) catch {
                worker.thread.?.join();
                self.allocator.destroy(worker);
            };
        }
    }

    fn connWorkerMain(w: *ConnWorker) void {
        const srv = w.server;
        const fd = w.conn.socket.handle;
        defer {
            _ = srv.active_conns.fetchSub(1, .seq_cst);
            w.finished.store(true, .release);
        }

        http_server.setTcpNoDelay(fd);
        if (!srv.registerOpenFd(fd)) {
            w.conn.close(srv.io);
            return;
        }
        defer {
            // Unregister BEFORE closing fd so `shutdown()`/`deinit()` never shuts down a closed/reused fd.
            srv.unregisterOpenFd(fd);
            w.conn.close(srv.io);
        }
        srv.handleConnection(w.conn);
    }

    fn handleConnection(self: *HttpMcpServer, conn: Io.net.Stream) void {
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        const read_timeout_ms = native.net_util.timeoutSecondsToMs(SOCKET_RECV_TIMEOUT_S);
        var read_deadline = native.net_util.DeadlineIo.init(self.io, read_timeout_ms);
        var sr = conn.reader(read_deadline.io(), &rbuf);
        var sw = conn.writer(self.io, &wbuf);
        var http_srv = std.http.Server.init(&sr.interface, &sw.interface);

        var req = http_srv.receiveHead() catch return;
        self.handleHttpRequest(&req) catch |err| switch (err) {
            error.OutOfMemory => http_server.writeStderrBestEffort(self.io, "hz mcp-serve: warning: out of memory handling HTTP request\n"),
            else => {
                // Intentional: peer socket may have closed before receiving the response.
            },
        };
    }

    fn handleHttpRequest(self: *HttpMcpServer, req: *std.http.Server.Request) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        // Snapshot head values BEFORE calling readerExpectContinue(), which invalidates head slices.
        const head = try http_server.RequestHeadSnapshot.snapshot(aa, req);
        const method = head.method;
        const path = head.path;

        const client_sid: ?[]const u8 = if (head.header("mcp-session-id")) |v|
            if (v.len > 0 and v.len <= 128 and http_server.isSafeHeaderValue(v)) v else null
        else
            null;

        // GET /health -> 200 {"ok":true} (exempt from bearer auth)
        if (method == .GET and std.mem.eql(u8, path, "/health")) {
            try http_server.respondJsonWithHeaders(
                req,
                .ok,
                false,
                &.{.{ .name = "Cache-Control", .value = "no-store" }},
                "{\"ok\":true}",
            );
            return;
        }

        // Bearer token enforcement on all other routes (close without draining unread body)
        if (!self.isAuthorized(head.header("authorization"))) {
            try http_server.respond(req, .unauthorized, false, &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "www-authenticate", .value = "Bearer" },
            }, "{\"error\":\"unauthorized\"}");
            return;
        }

        const is_mcp_path = std.mem.eql(u8, path, "/mcp") or std.mem.eql(u8, path, "/");
        if (!is_mcp_path) {
            try http_server.respondJson(req, .not_found, false, "{\"error\":\"not found\"}");
            return;
        }

        if (method == .OPTIONS) {
            try http_server.respond(req, .no_content, false, &.{.{ .name = "Allow", .value = "POST, DELETE, OPTIONS" }}, "");
            return;
        }

        if (method == .DELETE) {
            const sid_val = client_sid orelse &self.default_session_id;
            try http_server.respond(req, .no_content, false, &.{.{ .name = "Mcp-Session-Id", .value = sid_val }}, "");
            return;
        }

        if (method != .POST) {
            try http_server.respondJsonWithHeaders(
                req,
                .method_not_allowed,
                false,
                &.{.{ .name = "Allow", .value = "POST, DELETE, OPTIONS" }},
                "{\"error\":\"method not allowed\"}",
            );
            return;
        }

        // POST /mcp or POST /
        const body = http_server.readServerRequestBody(self.allocator, req, MAX_HTTP_BODY_BYTES) catch |err| switch (err) {
            error.ExpectationFailed => {
                try http_server.respondJson(req, .expectation_failed, false, "{\"error\":\"expectation failed\"}");
                return;
            },
            error.PayloadTooLarge => {
                try http_server.respondJson(req, .payload_too_large, false, "{\"error\":\"invalid request body\"}");
                return;
            },
            error.WriteFailed => return,
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => {
                try http_server.respondJson(req, .bad_request, false, "{\"error\":\"invalid request body\"}");
                return;
            },
        };
        defer self.allocator.free(body);

        // Determine Mcp-Session-Id: echo client's header, or mint a fresh UUID on `initialize`.
        var fresh_sid_buf: [36]u8 = undefined;
        const session_id_hdr: []const u8 = if (client_sid) |cs| cs else blk: {
            if (isInitializeJsonRpcRequest(self.allocator, body)) {
                const hex32 = store.generateUuidHex32(self.io);
                fresh_sid_buf = json_util.formatUuid36(&hex32);
                break :blk &fresh_sid_buf;
            }
            break :blk &self.default_session_id;
        };

        const maybe_reply = self.mcp.handleJsonRpc(body) catch {
            const static_err = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}";
            const err_reply_owned = buildJsonRpcError(self.allocator, null, ERR_INTERNAL, "Internal error") catch null;
            defer if (err_reply_owned) |er| self.allocator.free(er);
            try http_server.respondJsonWithHeaders(
                req,
                .internal_server_error,
                false,
                &.{.{ .name = "Mcp-Session-Id", .value = session_id_hdr }},
                err_reply_owned orelse static_err,
            );
            return;
        };

        if (maybe_reply) |reply| {
            defer self.allocator.free(reply);
            try http_server.respondJsonWithHeaders(
                req,
                .ok,
                false,
                &.{
                    .{ .name = "Mcp-Session-Id", .value = session_id_hdr },
                    .{ .name = "Cache-Control", .value = "no-cache" },
                },
                reply,
            );
        } else {
            // Notifications (e.g., notifications/initialized) return 202 Accepted with empty body.
            try http_server.respond(
                req,
                .accepted,
                false,
                &.{.{ .name = "Mcp-Session-Id", .value = session_id_hdr }},
                "",
            );
        }
    }
};

fn isInitializeObject(val: Value) bool {
    if (val != .object) return false;
    const method = json_util.getString(val, "method") orelse return false;
    return std.mem.eql(u8, method, "initialize");
}

pub fn isInitializeJsonRpcRequest(allocator: Allocator, body: []const u8) bool {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return false;

    var parsed = json_util.parse(allocator, trimmed) catch return false;
    defer parsed.deinit();

    return switch (parsed.value) {
        .object => isInitializeObject(parsed.value),
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (isInitializeObject(item)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

pub fn requiresTokenForHttpBind(bind_host: []const u8, token: ?[]const u8, allow_unauthenticated: bool) bool {
    if (allow_unauthenticated) return false;
    if (token) |t| {
        if (t.len > 0) return false;
    }
    return !native.net_util.isLoopbackHost(bind_host);
}

pub fn parseBindAddress(spec_raw: []const u8) !Io.net.IpAddress {
    const spec = std.mem.trim(u8, spec_raw, " \t\r\n");
    if (spec.len == 0) return error.InvalidAddress;

    if (spec[0] == '[') {
        const close_idx = std.mem.indexOfScalar(u8, spec, ']') orelse return error.InvalidAddress;
        if (close_idx + 2 > spec.len or spec[close_idx + 1] != ':') return error.InvalidPort;
        const host = spec[1..close_idx];
        const port_val = std.fmt.parseInt(u16, spec[close_idx + 2 ..], 10) catch return error.InvalidPort;
        return Io.net.IpAddress.parseIp6(host, port_val) catch return error.InvalidAddress;
    }

    if (spec[0] == ':') {
        const port_val = std.fmt.parseInt(u16, spec[1..], 10) catch return error.InvalidPort;
        return .{ .ip4 = .loopback(port_val) };
    }

    if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
        const host = spec[0..colon];
        const port_str = spec[colon + 1 ..];
        const port_val = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidPort;
        if (host.len == 0 or std.ascii.eqlIgnoreCase(host, "localhost")) {
            return .{ .ip4 = .loopback(port_val) };
        }
        return Io.net.IpAddress.parse(host, port_val) catch return error.InvalidAddress;
    }

    const port_val = std.fmt.parseInt(u16, spec, 10) catch return error.InvalidAddress;
    return .{ .ip4 = .loopback(port_val) };
}

fn stripHostBrackets(host: []const u8) []const u8 {
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
        return host[1 .. host.len - 1];
    }
    return host;
}

fn resolveBindHost(http_spec: ?[]const u8, host_opt: []const u8) []const u8 {
    if (http_spec) |spec_raw| {
        const spec = std.mem.trim(u8, spec_raw, " \t\r\n");
        if (spec.len > 0 and spec[0] == '[') {
            if (std.mem.indexOfScalar(u8, spec, ']')) |close_idx| {
                return spec[1..close_idx];
            }
        } else if (spec.len > 0 and spec[0] == ':') {
            return "127.0.0.1";
        } else if (std.mem.lastIndexOfScalar(u8, spec, ':')) |colon| {
            const h = spec[0..colon];
            if (h.len == 0 or std.ascii.eqlIgnoreCase(h, "localhost")) return "127.0.0.1";
            return h;
        }
        return "127.0.0.1";
    }
    const clean = stripHostBrackets(host_opt);
    if (std.ascii.eqlIgnoreCase(clean, "localhost")) return "127.0.0.1";
    return clean;
}

// -------------------------------------------------------------------------
// CLI Entry Point (`hz mcp-serve`)
// -------------------------------------------------------------------------

fn writeStderr(io: Io, text: []const u8) void {
    http_server.writeStderrBestEffort(io, text);
}

fn writeStdout(io: Io, text: []const u8) void {
    http_server.writeStdoutBestEffort(io, text);
}

fn printMcpServeUsage(io: Io) void {
    writeStdout(io,
        \\hz mcp-serve - MCP delegation server (protocol 2025-06-18)
        \\
        \\Usage:
        \\  hz mcp-serve                          Run over stdio (NDJSON JSON-RPC 2.0)
        \\  hz mcp-serve --http 127.0.0.1:8765    Run Streamable HTTP on HOST:PORT
        \\  hz mcp-serve --port 8765              Run Streamable HTTP on 127.0.0.1:PORT
        \\
        \\Options:
        \\  --http HOST:PORT            Bind Streamable HTTP server (POST /mcp, POST /, GET /health)
        \\  --port PORT                 Bind Streamable HTTP server on 127.0.0.1:PORT
        \\  --host HOST                 Host to pair with --port (default 127.0.0.1)
        \\  --token SECRET              Require Authorization: Bearer <SECRET> for HTTP endpoints (except GET /health)
        \\  --allow-unauthenticated     Allow binding non-loopback HTTP host without --token
        \\  --model MODEL               Default model override for delegated runs
        \\  --provider NAME             Default provider (openai-responses | anthropic | openai-chat | openrouter | gemini | cerebras)
        \\  --api-base URL              Default provider API base URL
        \\  --effort LEVEL              Default reasoning effort (off|low|medium|high|xhigh|max)
        \\  --shell-mode MODE           Default shell mode (fast | login | persistent)
        \\  --auth MODE                 Default auth mode (auto | chatgpt | api_key | none)
        \\  --api-key-env VAR           Default API key environment variable
        \\  --no-stream                 Disable provider streaming by default
        \\  --no-project-instructions   Skip project AGENTS.md and skills by default
        \\  -h, --help                  Show this help
        \\
    );
}

pub fn cmdMcpServe(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    var http_spec: ?[]const u8 = null;
    var port_opt: ?u16 = null;
    var host_opt: []const u8 = "127.0.0.1";
    var token_opt: ?[]const u8 = null;
    var allow_unauthenticated = false;
    var defaults = cli.CliOverrides{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printMcpServeUsage(io);
            return 0;
        } else if (std.mem.eql(u8, arg, "--http")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--http' requires a value\n");
                return 2;
            }
            i += 1;
            http_spec = args[i];
        } else if (std.mem.startsWith(u8, arg, "--http=")) {
            http_spec = arg["--http=".len..];
        } else if (std.mem.eql(u8, arg, "--port")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--port' requires a value\n");
                return 2;
            }
            i += 1;
            port_opt = std.fmt.parseInt(u16, args[i], 10) catch {
                writeStderr(io, "hz mcp-serve: invalid --port value\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--port=")) {
            port_opt = std.fmt.parseInt(u16, arg["--port=".len..], 10) catch {
                writeStderr(io, "hz mcp-serve: invalid --port value\n");
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--host")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--host' requires a value\n");
                return 2;
            }
            i += 1;
            host_opt = args[i];
        } else if (std.mem.startsWith(u8, arg, "--host=")) {
            host_opt = arg["--host=".len..];
        } else if (std.mem.eql(u8, arg, "--token")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: --token requires a secret value\n");
                return 2;
            }
            i += 1;
            token_opt = args[i];
        } else if (std.mem.startsWith(u8, arg, "--token=")) {
            token_opt = arg["--token=".len..];
        } else if (std.mem.eql(u8, arg, "--allow-unauthenticated")) {
            allow_unauthenticated = true;
        } else if (std.mem.eql(u8, arg, "--model")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--model' requires a value\n");
                return 2;
            }
            i += 1;
            defaults.model = args[i];
        } else if (std.mem.eql(u8, arg, "--provider")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--provider' requires a value\n");
                return 2;
            }
            i += 1;
            defaults.provider = args[i];
        } else if (std.mem.eql(u8, arg, "--api-base")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--api-base' requires a value\n");
                return 2;
            }
            i += 1;
            defaults.api_base = args[i];
        } else if (std.mem.eql(u8, arg, "--effort")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--effort' requires a value\n");
                return 2;
            }
            i += 1;
            defaults.effort = args[i];
        } else if (std.mem.eql(u8, arg, "--shell-mode")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--shell-mode' requires a value\n");
                return 2;
            }
            i += 1;
            defaults.shell_mode = args[i];
        } else if (std.mem.eql(u8, arg, "--auth")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--auth' requires a value\n");
                return 2;
            }
            i += 1;
            defaults.auth_mode = args[i];
        } else if (std.mem.eql(u8, arg, "--api-key-env")) {
            if (i + 1 >= args.len) {
                writeStderr(io, "hz mcp-serve: option '--api-key-env' requires a value\n");
                return 2;
            }
            i += 1;
            defaults.api_key_env = args[i];
        } else if (std.mem.eql(u8, arg, "--no-stream")) {
            defaults.no_stream = true;
        } else if (std.mem.eql(u8, arg, "--no-project-instructions")) {
            defaults.no_project_instructions = true;
        } else {
            const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: unknown option '{s}'\n", .{arg});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return 2;
        }
    }

    // Streamable HTTP transport if `--http` or `--port` specified.
    if (http_spec != null or port_opt != null) {
        const bind_addr: Io.net.IpAddress = if (http_spec) |spec|
            parseBindAddress(spec) catch {
                const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: invalid --http address '{s}'\n", .{spec});
                defer allocator.free(msg);
                writeStderr(io, msg);
                return 2;
            }
        else blk: {
            const p = port_opt.?;
            const clean_host = stripHostBrackets(host_opt);
            if (std.ascii.eqlIgnoreCase(clean_host, "localhost")) {
                break :blk .{ .ip4 = .loopback(p) };
            }
            break :blk Io.net.IpAddress.parse(clean_host, p) catch {
                const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: invalid --host '{s}'\n", .{host_opt});
                defer allocator.free(msg);
                writeStderr(io, msg);
                return 2;
            };
        };

        const bind_host = resolveBindHost(http_spec, host_opt);
        if (requiresTokenForHttpBind(bind_host, token_opt, allow_unauthenticated)) {
            const msg = try std.fmt.allocPrint(
                allocator,
                "hz mcp-serve: refusing to bind non-loopback host '{s}' without --token (pass --token SECRET or --allow-unauthenticated)\n",
                .{bind_host},
            );
            defer allocator.free(msg);
            writeStderr(io, msg);
            return 2;
        }

        const home = try store.homeDir(allocator, environ_map);
        defer allocator.free(home);

        var mcp = try McpServer.init(allocator, io, home, environ_map, defaults);
        defer mcp.deinit();

        var http_srv = try HttpMcpServer.initWithToken(allocator, io, &mcp, bind_addr, token_opt);
        defer http_srv.deinit();

        // Watch for SIGINT/SIGTERM via zero-wakeup self-pipe so the accept loop exits cleanly,
        // cancels running `hz_start` sessions, and shuts down active client sockets.
        // Registered after `defer http_srv.deinit()` so `sig_guard.deinit()` joins the watcher
        // thread before `http_srv` or `mcp` is torn down.
        const StopBridge = struct {
            fn onSignal(ctx: *anyopaque, _: u8) void {
                const s: *HttpMcpServer = @ptrCast(@alignCast(ctx));
                s.shutdown();
            }
        };
        var sig_guard = signal_guard.SignalGuard.init(.{
            .stop_flag = &http_srv.stop,
            .on_signal = .{
                .ctx = @ptrCast(&http_srv),
                .func = StopBridge.onSignal,
            },
        });
        sig_guard.install();
        defer sig_guard.deinit();

        const notice = switch (http_srv.net_server.socket.address) {
            .ip6 => try std.fmt.allocPrint(
                allocator,
                "hz mcp-serve listening on http://[{s}]:{d}/mcp (protocol {s})\n",
                .{ bind_host, http_srv.port(), PROTOCOL_VERSION },
            ),
            .ip4 => try std.fmt.allocPrint(
                allocator,
                "hz mcp-serve listening on http://{s}:{d}/mcp (protocol {s})\n",
                .{ bind_host, http_srv.port(), PROTOCOL_VERSION },
            ),
        };
        defer allocator.free(notice);
        writeStderr(io, notice);

        http_srv.serve();
        return 0;
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var mcp = try McpServer.init(allocator, io, home, environ_map, defaults);
    defer mcp.deinit();

    // Default: stdio NDJSON JSON-RPC 2.0 transport.
    return try runStdioLoop(allocator, io, &mcp);
}

// -------------------------------------------------------------------------
// Unit Tests
// -------------------------------------------------------------------------

fn testDrainHttpRequest(allocator: Allocator, io: Io, conn: Io.net.Stream) void {
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var sr = conn.reader(io, &rbuf);
    var sw = conn.writer(io, &wbuf);
    var http_srv = std.http.Server.init(&sr.interface, &sw.interface);
    var req = http_srv.receiveHead() catch return;
    const body = http_server.readServerRequestBody(allocator, &req, MAX_HTTP_BODY_BYTES) catch return;
    allocator.free(body);
}

test "mcp_serve initialize, notifications/initialized, ping, tools/list (all 5 tools + schemas), and errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-init-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    // 1. initialize
    {
        const reply = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1.0\"}}}",
        )).?;
        defer gpa.free(reply);

        var p = try json_util.parse(gpa, reply);
        defer p.deinit();
        try std.testing.expectEqualStrings("2.0", json_util.getString(p.value, "jsonrpc").?);
        try std.testing.expectEqual(@as(i64, 1), json_util.getInt(p.value, "id").?);

        const res = p.value.object.get("result").?;
        try std.testing.expectEqualStrings("2025-06-18", json_util.getString(res, "protocolVersion").?);
        const caps = res.object.get("capabilities").?;
        try std.testing.expect(caps.object.get("tools").? == .object);
        const info = res.object.get("serverInfo").?;
        try std.testing.expectEqualStrings("handz", json_util.getString(info, "name").?);
        try std.testing.expectEqualStrings(core.version, json_util.getString(info, "version").?);
    }

    // 2. notifications/initialized -> no response
    {
        const reply = try mcp.handleJsonRpc("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
        try std.testing.expect(reply == null);
    }

    // 3. ping -> {}
    {
        const reply = (try mcp.handleJsonRpc("{\"jsonrpc\":\"2.0\",\"id\":\"p-1\",\"method\":\"ping\"}")).?;
        defer gpa.free(reply);
        var p = try json_util.parse(gpa, reply);
        defer p.deinit();
        try std.testing.expectEqualStrings("p-1", json_util.getString(p.value, "id").?);
        try std.testing.expectEqual(@as(usize, 0), p.value.object.get("result").?.object.count());
    }

    // 4. tools/list -> all 5 tools with complete inputSchema
    {
        const reply = (try mcp.handleJsonRpc("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}")).?;
        defer gpa.free(reply);

        var p = try json_util.parse(gpa, reply);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        const tools = json_util.getArray(res, "tools").?;
        try std.testing.expectEqual(@as(usize, 5), tools.len);

        const expected_names = [_][]const u8{ "hz_run", "hz_start", "hz_steer", "hz_status", "hz_cancel" };
        for (expected_names, 0..) |ename, idx| {
            const tool = tools[idx];
            try std.testing.expectEqualStrings(ename, json_util.getString(tool, "name").?);
            const desc = json_util.getString(tool, "description").?;
            try std.testing.expect(desc.len > 0);
            const schema = tool.object.get("inputSchema").?;
            try std.testing.expectEqualStrings("object", json_util.getString(schema, "type").?);
            const props = schema.object.get("properties").?.object;
            const req = json_util.getArray(schema, "required").?;
            if (std.mem.eql(u8, ename, "hz_run") or std.mem.eql(u8, ename, "hz_start")) {
                try std.testing.expect(props.contains("task"));
                try std.testing.expect(props.contains("cwd"));
                try std.testing.expect(props.contains("model"));
                try std.testing.expect(props.contains("provider"));
                try std.testing.expect(props.contains("api_base"));
                try std.testing.expect(props.contains("effort"));
                try std.testing.expect(props.contains("shell_mode"));
                try std.testing.expect(props.contains("session_id"));
                try std.testing.expectEqual(@as(usize, 1), req.len);
                try std.testing.expectEqualStrings("task", req[0].string);
            } else if (std.mem.eql(u8, ename, "hz_steer")) {
                try std.testing.expect(props.contains("job_id"));
                try std.testing.expect(props.contains("text"));
                try std.testing.expectEqual(@as(usize, 2), req.len);
            } else {
                try std.testing.expect(props.contains("job_id"));
                try std.testing.expectEqual(@as(usize, 1), req.len);
                try std.testing.expectEqualStrings("job_id", req[0].string);
            }
        }
    }

    // 5. Error responses (unknown method, unknown tool, parse error)
    {
        const rep1 = (try mcp.handleJsonRpc("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"unknown/method\"}")).?;
        defer gpa.free(rep1);
        var p1 = try json_util.parse(gpa, rep1);
        defer p1.deinit();
        try std.testing.expectEqual(ERR_METHOD_NOT_FOUND, json_util.getInt(p1.value.object.get("error").?, "code").?);

        const rep2 = (try mcp.handleJsonRpc("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\",\"arguments\":{}}}")).?;
        defer gpa.free(rep2);
        var p2 = try json_util.parse(gpa, rep2);
        defer p2.deinit();
        try std.testing.expectEqual(ERR_INVALID_PARAMS, json_util.getInt(p2.value.object.get("error").?, "code").?);

        const rep3 = (try mcp.handleJsonRpc("{not valid json")).?;
        defer gpa.free(rep3);
        var p3 = try json_util.parse(gpa, rep3);
        defer p3.deinit();
        try std.testing.expectEqual(ERR_PARSE, json_util.getInt(p3.value.object.get("error").?, "code").?);
    }
}

test "mcp_serve hz_run and handz_run alias against local mock OpenAI Responses HTTP server" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-run-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    const home = try std.fmt.allocPrint(gpa, "{s}/home", .{tmp_root});
    defer gpa.free(home);
    const workdir = try std.fmt.allocPrint(gpa, "{s}/work", .{tmp_root});
    defer gpa.free(workdir);
    try store.ensureDir(io, home);
    try store.ensureDir(io, workdir);

    // Local mock OpenAI Responses HTTP server handling 2 sequential requests (initial + alias continuation).
    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var mock_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer mock_srv.deinit(io);
    const mock_port = mock_srv.socket.address.getPort();

    const MockCtx = struct {
        alloc: Allocator,
        srv: *Io.net.Server,
        io: Io,
        requests_served: std.atomic.Value(u32) = .init(0),

        fn run(ctx: *@This()) void {
            const replies = [_][]const u8{
                "Fixed the bug cleanly.",
                "Follow-up verified.",
            };
            for (replies, 0..) |reply_text, idx| {
                const conn = ctx.srv.accept(ctx.io) catch return;
                defer conn.close(ctx.io);
                testDrainHttpRequest(ctx.alloc, ctx.io, conn);

                var sse_buf: [2048]u8 = undefined;
                const sse_body = std.fmt.bufPrint(
                    &sse_buf,
                    "event: response.output_text.delta\n" ++
                        "data: {{\"type\":\"response.output_text.delta\",\"delta\":\"{s}\"}}\n\n" ++
                        "event: response.completed\n" ++
                        "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"resp_{d}\",\"status\":\"completed\",\"model\":\"gpt-6.1-sol\",\"output\":[{{\"type\":\"message\",\"role\":\"assistant\",\"id\":\"msg_{d}\",\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\"}}]}}],\"usage\":{{\"input_tokens\":150,\"output_tokens\":42}}}}}}\n\n",
                    .{ reply_text, idx + 1, idx + 1, reply_text },
                ) catch return;

                var resp_buf: [4096]u8 = undefined;
                const http_resp = std.fmt.bufPrint(
                    &resp_buf,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Content-Length: {d}\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "{s}",
                    .{ sse_body.len, sse_body },
                ) catch return;
                http_server.writeAllStream(ctx.io, conn, http_resp) catch return;
                _ = ctx.requests_served.fetchAdd(1, .seq_cst);
            }
        }
    };

    var mctx = MockCtx{ .alloc = gpa, .srv = &mock_srv, .io = io };
    var mock_thread = try std.Thread.spawn(.{}, MockCtx.run, .{&mctx});
    defer mock_thread.join();

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    // Call 1: hz_run
    const req1 = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_run\",\"arguments\":{{\"task\":\"fix build\",\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6.1-sol\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"effort\":\"low\",\"shell_mode\":\"fast\",\"no_project_instructions\":true}}}}}}",
        .{ workdir, mock_port },
    );
    defer gpa.free(req1);

    const rep1 = (try mcp.handleJsonRpc(req1)).?;
    defer gpa.free(rep1);

    var p1 = try json_util.parse(gpa, rep1);
    defer p1.deinit();
    const res1 = p1.value.object.get("result").?;
    try std.testing.expectEqual(false, json_util.getBool(res1, "isError").?);
    const content1 = json_util.getArray(res1, "content").?;
    try std.testing.expectEqual(@as(usize, 1), content1.len);
    try std.testing.expectEqualStrings("text", json_util.getString(content1[0], "type").?);

    var inner1 = try json_util.parse(gpa, json_util.getString(content1[0], "text").?);
    defer inner1.deinit();
    try std.testing.expectEqualStrings("done", json_util.getString(inner1.value, "status").?);
    try std.testing.expectEqualStrings("Fixed the bug cleanly.", json_util.getString(inner1.value, "summary").?);
    const sid = json_util.getString(inner1.value, "session_id").?;
    try std.testing.expect(sid.len > 0);
    const usage1 = inner1.value.object.get("usage").?;
    try std.testing.expectEqual(@as(i64, 150), json_util.getInt(usage1, "input_tokens").?);
    try std.testing.expectEqual(@as(i64, 42), json_util.getInt(usage1, "output_tokens").?);
    try std.testing.expectEqual(@as(i64, 1), json_util.getInt(usage1, "model_calls").?);

    // Call 2: handz_run alias continuing the same session_id
    const req2 = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{{\"name\":\"handz_run\",\"arguments\":{{\"task\":\"verify follow-up\",\"session_id\":\"{s}\"}}}}}}",
        .{sid},
    );
    defer gpa.free(req2);

    const rep2 = (try mcp.handleJsonRpc(req2)).?;
    defer gpa.free(rep2);

    var p2 = try json_util.parse(gpa, rep2);
    defer p2.deinit();
    const res2 = p2.value.object.get("result").?;
    try std.testing.expectEqual(false, json_util.getBool(res2, "isError").?);
    const content2 = json_util.getArray(res2, "content").?;
    var inner2 = try json_util.parse(gpa, json_util.getString(content2[0], "text").?);
    defer inner2.deinit();
    try std.testing.expectEqualStrings("replied", json_util.getString(inner2.value, "status").?);
    try std.testing.expectEqualStrings("Follow-up verified.", json_util.getString(inner2.value, "summary").?);
    try std.testing.expectEqualStrings(sid, json_util.getString(inner2.value, "session_id").?);
    try std.testing.expectEqual(@as(u32, 2), mctx.requests_served.load(.seq_cst));
}

test "mcp_serve hz_start -> hz_steer -> hz_status -> hz_cancel async job lifecycle" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-async-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    const home = try std.fmt.allocPrint(gpa, "{s}/home", .{tmp_root});
    defer gpa.free(home);
    const workdir = try std.fmt.allocPrint(gpa, "{s}/work", .{tmp_root});
    defer gpa.free(workdir);
    try store.ensureDir(io, home);
    try store.ensureDir(io, workdir);

    // Mock streaming Responses server that sends a partial SSE event then pauses until cancelled.
    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var mock_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer mock_srv.deinit(io);
    const mock_port = mock_srv.socket.address.getPort();

    const SlowMockCtx = struct {
        alloc: Allocator,
        srv: *Io.net.Server,
        io: Io,
        started: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            const conn = ctx.srv.accept(ctx.io) catch return;
            defer conn.close(ctx.io);
            testDrainHttpRequest(ctx.alloc, ctx.io, conn);

            const chunk =
                "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: text/event-stream\r\n" ++
                "Cache-Control: no-cache\r\n" ++
                "Connection: close\r\n\r\n" ++
                "event: response.output_text.delta\n" ++
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Working...\"}\n\n";
            http_server.writeAllStream(ctx.io, conn, chunk) catch return;
            ctx.started.store(true, .seq_cst);

            // Hold open until test stops us (or client aborts socket via RunControl.cancel).
            var ticks: usize = 0;
            while (!ctx.stop.load(.seq_cst) and ticks < 250) : (ticks += 1) {
                ctx.io.sleep(.fromMilliseconds(20), .awake) catch break;
            }
        }
    };

    var mctx = SlowMockCtx{ .alloc = gpa, .srv = &mock_srv, .io = io };
    var mock_thread = try std.Thread.spawn(.{}, SlowMockCtx.run, .{&mctx});
    defer {
        mctx.stop.store(true, .seq_cst);
        http_server.pokeTcpListener(io, mock_srv.socket.address);
        mock_thread.join();
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    // 1. hz_start
    const start_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_start\",\"arguments\":{{\"task\":\"long refactor\",\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6.1-sol\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"shell_mode\":\"fast\",\"no_project_instructions\":true}}}}}}",
        .{ workdir, mock_port },
    );
    defer gpa.free(start_req);

    const start_rep = (try mcp.handleJsonRpc(start_req)).?;
    defer gpa.free(start_rep);

    var sp = try json_util.parse(gpa, start_rep);
    defer sp.deinit();
    const sres = sp.value.object.get("result").?;
    try std.testing.expectEqual(false, json_util.getBool(sres, "isError").?);
    const stext = json_util.getString(json_util.getArray(sres, "content").?[0], "text").?;
    var sdata = try json_util.parse(gpa, stext);
    defer sdata.deinit();

    const job_id = try gpa.dupe(u8, json_util.getString(sdata.value, "job_id").?);
    defer gpa.free(job_id);
    const session_id = try gpa.dupe(u8, json_util.getString(sdata.value, "session_id").?);
    defer gpa.free(session_id);
    try std.testing.expectEqualStrings("running", json_util.getString(sdata.value, "status").?);

    // Wait briefly until mock server has accepted and sent the first SSE delta.
    var wait_i: usize = 0;
    while (!mctx.started.load(.seq_cst) and wait_i < 200) : (wait_i += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(mctx.started.load(.seq_cst));
    io.sleep(.fromMilliseconds(30), .awake) catch {};

    // 2. hz_steer
    const steer_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_steer\",\"arguments\":{{\"job_id\":\"{s}\",\"text\":\"focus on unit tests\"}}}}}}",
        .{job_id},
    );
    defer gpa.free(steer_req);
    const steer_rep = (try mcp.handleJsonRpc(steer_req)).?;
    defer gpa.free(steer_rep);
    var stp = try json_util.parse(gpa, steer_rep);
    defer stp.deinit();
    try std.testing.expectEqual(false, json_util.getBool(stp.value.object.get("result").?, "isError").?);

    // 3. hz_status while running
    const status_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_status\",\"arguments\":{{\"job_id\":\"{s}\"}}}}}}",
        .{job_id},
    );
    defer gpa.free(status_req);
    {
        const rep = (try mcp.handleJsonRpc(status_req)).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
        var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        defer inner.deinit();
        try std.testing.expectEqualStrings(job_id, json_util.getString(inner.value, "job_id").?);
        try std.testing.expectEqualStrings(session_id, json_util.getString(inner.value, "session_id").?);
        try std.testing.expectEqualStrings("running", json_util.getString(inner.value, "status").?);
        try std.testing.expect(json_util.getArray(inner.value, "recent_events").?.len > 0);
    }

    // 4. hz_cancel (using handz_cancel alias to verify alias dispatch too)
    const cancel_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":23,\"method\":\"tools/call\",\"params\":{{\"name\":\"handz_cancel\",\"arguments\":{{\"job_id\":\"{s}\"}}}}}}",
        .{job_id},
    );
    defer gpa.free(cancel_req);
    {
        const rep = (try mcp.handleJsonRpc(cancel_req)).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
        var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        defer inner.deinit();
        try std.testing.expectEqual(true, json_util.getBool(inner.value, "cancelled").?);
    }

    // Poll hz_status until worker finishes in "interrupted" state.
    var final_interrupted = false;
    var poll_i: usize = 0;
    while (poll_i < 200) : (poll_i += 1) {
        const rep = (try mcp.handleJsonRpc(status_req)).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const text = json_util.getString(json_util.getArray(p.value.object.get("result").?, "content").?[0], "text").?;
        var inner = try json_util.parse(gpa, text);
        defer inner.deinit();
        if (std.mem.eql(u8, json_util.getString(inner.value, "status").?, "interrupted")) {
            final_interrupted = true;
            break;
        }
        io.sleep(.fromMilliseconds(15), .awake) catch break;
    }
    try std.testing.expect(final_interrupted);
}

const TestHttpReply = struct {
    status: u16,
    body: []u8,
    content_type: ?[]u8 = null,
    mcp_session_id: ?[]u8 = null,

    fn deinit(self: *TestHttpReply, allocator: Allocator) void {
        allocator.free(self.body);
        if (self.content_type) |ct| allocator.free(ct);
        if (self.mcp_session_id) |sid| allocator.free(sid);
    }
};

fn testHttpRequest(
    allocator: Allocator,
    io: Io,
    method: std.http.Method,
    url: []const u8,
    body_opt: ?[]const u8,
    session_id: ?[]const u8,
) !TestHttpReply {
    return testHttpRequestWithAuth(allocator, io, method, url, body_opt, session_id, null);
}

fn testHttpRequestWithAuth(
    allocator: Allocator,
    io: Io,
    method: std.http.Method,
    url: []const u8,
    body_opt: ?[]const u8,
    session_id: ?[]const u8,
    auth_header: ?[]const u8,
) !TestHttpReply {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(url);
    var extra_hdrs: [3]std.http.Header = undefined;
    var extra_len: usize = 0;
    if (body_opt != null) {
        extra_hdrs[extra_len] = .{ .name = "Content-Type", .value = "application/json" };
        extra_len += 1;
    }
    if (session_id) |sid| {
        extra_hdrs[extra_len] = .{ .name = "Mcp-Session-Id", .value = sid };
        extra_len += 1;
    }
    if (auth_header) |ah| {
        extra_hdrs[extra_len] = .{ .name = "Authorization", .value = ah };
        extra_len += 1;
    }

    var req = try client.request(method, uri, .{
        .extra_headers = extra_hdrs[0..extra_len],
        .keep_alive = false,
    });
    defer req.deinit();

    if (body_opt) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var bw = try req.sendBody(&.{});
        try bw.writer.writeAll(payload);
        try bw.end();
    } else {
        try req.sendBodiless();
    }

    var resp = try req.receiveHead(&.{});
    const status: u16 = @backingInt(resp.head.status);

    var ct: ?[]u8 = null;
    errdefer if (ct) |c| allocator.free(c);
    if (resp.head.content_type) |v| ct = try allocator.dupe(u8, v);

    var sid_out: ?[]u8 = null;
    errdefer if (sid_out) |s| allocator.free(s);
    {
        var it = resp.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                if (sid_out) |old| allocator.free(old);
                sid_out = try allocator.dupe(u8, std.mem.trim(u8, h.value, " \t"));
            }
        }
    }

    var rbuf: [4096]u8 = undefined;
    const reader = resp.reader(&rbuf);
    const body = try reader.allocRemaining(allocator, .limited(1024 * 1024));
    return .{
        .status = status,
        .body = body,
        .content_type = ct,
        .mcp_session_id = sid_out,
    };
}

test "mcp_serve Streamable HTTP GET /health, POST /mcp, POST / round-trip over ephemeral loopback port" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-http-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    const bind_addr = try parseBindAddress("127.0.0.1:0");
    var http_srv = try HttpMcpServer.init(gpa, io, &mcp, bind_addr);
    defer http_srv.deinit();

    const port_num = http_srv.port();
    var srv_thread = try std.Thread.spawn(.{}, HttpMcpServer.serve, .{&http_srv});
    defer {
        http_srv.shutdown();
        srv_thread.join();
    }

    const health_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/health", .{port_num});
    defer gpa.free(health_url);
    const mcp_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{port_num});
    defer gpa.free(mcp_url);
    const root_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/", .{port_num});
    defer gpa.free(root_url);

    // 1. GET /health -> 200 {"ok":true}
    {
        var rep = try testHttpRequest(gpa, io, .GET, health_url, null, null);
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rep.status);
        try std.testing.expectEqualStrings("{\"ok\":true}", rep.body);
    }

    // 2. POST /mcp initialize -> 200 application/json + Mcp-Session-Id header
    var session_id: []u8 = &.{};
    defer if (session_id.len > 0) gpa.free(session_id);
    {
        var rep = try testHttpRequest(
            gpa,
            io,
            .POST,
            mcp_url,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
            null,
        );
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rep.status);
        try std.testing.expectEqualStrings("application/json", rep.content_type.?);
        try std.testing.expect(rep.mcp_session_id != null and rep.mcp_session_id.?.len == 36);
        session_id = try gpa.dupe(u8, rep.mcp_session_id.?);

        var p = try json_util.parse(gpa, rep.body);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqualStrings("2025-06-18", json_util.getString(res, "protocolVersion").?);
    }

    // 3. POST /mcp notifications/initialized -> 202 Accepted
    {
        var rep = try testHttpRequest(
            gpa,
            io,
            .POST,
            mcp_url,
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            session_id,
        );
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 202), rep.status);
        try std.testing.expectEqualStrings(session_id, rep.mcp_session_id.?);
    }

    // 4. POST /mcp tools/list -> 200 with echoed Mcp-Session-Id and all 5 tools
    {
        var rep = try testHttpRequest(
            gpa,
            io,
            .POST,
            mcp_url,
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}",
            session_id,
        );
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rep.status);
        try std.testing.expectEqualStrings(session_id, rep.mcp_session_id.?);
        var p = try json_util.parse(gpa, rep.body);
        defer p.deinit();
        const tools = json_util.getArray(p.value.object.get("result").?, "tools").?;
        try std.testing.expectEqual(@as(usize, 5), tools.len);
    }

    // 5. POST / ping -> 200 {}
    {
        var rep = try testHttpRequest(
            gpa,
            io,
            .POST,
            root_url,
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}",
            session_id,
        );
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rep.status);
        try std.testing.expect(std.mem.indexOf(u8, rep.body, "\"result\":{}") != null);
    }
}

test "mcp_serve event detail truncation preserves valid UTF-8 across multi-byte boundaries" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var job = AsyncJob{
        .allocator = gpa,
        .io = io,
        .job_id = try gpa.dupe(u8, "job-utf8"),
        .session_id = try gpa.dupe(u8, "sess-utf8"),
        .session_dir = try gpa.dupe(u8, "/tmp/sess-utf8"),
        .home_dir = try gpa.dupe(u8, "/tmp/home-utf8"),
        .environ_map = null,
        .message = null,
        .interactive = false,
        .model_override = null,
        .effort_override = null,
        .steerable = false,
        .control = runner.RunControl.init(gpa, io),
        .status = try gpa.dupe(u8, "running"),
        .summary = try gpa.dupe(u8, ""),
    };
    defer job.deinit();

    // 1. Direct appendEventLocked clipping at 256 bytes where a 4-byte emoji (🚀) straddles index 256.
    var s256: std.ArrayList(u8) = .empty;
    defer s256.deinit(gpa);
    try s256.appendNTimes(gpa, 'a', 254);
    try s256.appendSlice(gpa, "🚀日本語");
    job.appendEventLocked("log", 1, s256.items);
    try std.testing.expectEqual(@as(usize, 1), job.recent_events.items.len);
    const clipped_log = job.recent_events.items[0].detail;
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped_log));
    try std.testing.expectEqual(@as(usize, 254), clipped_log.len);

    // 2. Coalesced stream_text_delta clipping at 512 bytes where a 3-byte char (日) straddles index 512.
    var s255: std.ArrayList(u8) = .empty;
    defer s255.deinit(gpa);
    try s255.appendNTimes(gpa, 'b', 255);
    job.appendEventLocked("stream_text_delta", 1, s255.items);
    job.appendEventLocked("stream_text_delta", 1, s255.items); // 510 bytes
    job.appendEventLocked("stream_text_delta", 1, "日本語🚀"); // 2 bytes left -> must not split '日'
    const coalesced = job.recent_events.items[job.recent_events.items.len - 1].detail;
    try std.testing.expect(std.unicode.utf8ValidateSlice(coalesced));
    try std.testing.expectEqual(@as(usize, 510), coalesced.len);

    // Partial ASCII fit before straddling 4-byte emoji at 512-byte boundary (509 + "xy🚀" -> 511 ending with "xy").
    job.appendEventLocked("stream_reasoning_delta", 2, s255.items);
    job.appendEventLocked("stream_reasoning_delta", 2, s255.items[0..254]); // 509 bytes
    job.appendEventLocked("stream_reasoning_delta", 2, "xy🚀");
    const coalesced2 = job.recent_events.items[job.recent_events.items.len - 1].detail;
    try std.testing.expect(std.unicode.utf8ValidateSlice(coalesced2));
    try std.testing.expectEqual(@as(usize, 511), coalesced2.len);
    try std.testing.expect(std.mem.endsWith(u8, coalesced2, "xy"));

    // 3. JobSinkBridge.onEvent slicing for tool_start (200), tool_end (200), retry (160), transcript_edit (160).
    var bridge = JobSinkBridge{ .job = &job };
    var bash_name = "bash".*;
    var s200: std.ArrayList(u8) = .empty;
    defer s200.deinit(gpa);
    try s200.appendNTimes(gpa, 'c', 198);
    try s200.appendSlice(gpa, "🚀tail");

    var s160: std.ArrayList(u8) = .empty;
    defer s160.deinit(gpa);
    try s160.appendNTimes(gpa, 'd', 158);
    try s160.appendSlice(gpa, "🚀tail");

    const ev_tool_start = harness.HarnessEvent{
        .kind = .tool_start,
        .turn = 2,
        .tool_name = &bash_name,
        .tool_args_json = s200.items,
    };
    const ev_tool_end = harness.HarnessEvent{
        .kind = .tool_end,
        .turn = 2,
        .tool_name = &bash_name,
        .text = s200.items,
    };
    const ev_retry = harness.HarnessEvent{
        .kind = .retry,
        .turn = 2,
        .text = s160.items,
        .attempt = 1,
        .wait_ms = 500,
    };
    const ev_edit = harness.HarnessEvent{
        .kind = .transcript_edit,
        .turn = 2,
        .text = s160.items,
        .items_before = 10,
        .items_after = 6,
    };
    JobSinkBridge.onEvent(@ptrCast(&bridge), &ev_tool_start);
    JobSinkBridge.onEvent(@ptrCast(&bridge), &ev_tool_end);
    JobSinkBridge.onEvent(@ptrCast(&bridge), &ev_retry);
    JobSinkBridge.onEvent(@ptrCast(&bridge), &ev_edit);

    // Every recorded event detail must be valid UTF-8 and survive JSON stringify + parse cleanly.
    for (job.recent_events.items) |ev| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(ev.detail));
        var aa = std.heap.ArenaAllocator.init(gpa);
        defer aa.deinit();
        var o: json_util.ObjectMap = .empty;
        try json_util.putString(aa.allocator(), &o, "detail", ev.detail);
        const encoded = try json_util.stringify(aa.allocator(), json_util.Value{ .object = o });
        var reparsed = try json_util.parse(gpa, encoded);
        defer reparsed.deinit();
        try std.testing.expectEqualStrings(ev.detail, json_util.getString(reparsed.value, "detail").?);
    }
}

test "mcp_serve serveStdioReader emits -32700 on oversized line and keeps framing intact" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-stdio-oversized-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    try input.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\n");
    try input.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\",\"pad\":\"");
    try input.appendNTimes(gpa, 'Z', 200);
    try input.appendSlice(gpa, "\"}\n");
    try input.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}\n");

    var reader = Io.Reader.fixed(input.items);
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    var writer = stdio_rpc.LockedLineWriter{ .io = io, .mem_buf = &out_buf, .mem_alloc = gpa };

    try serveStdioReader(gpa, &mcp, &reader, &writer, 64);

    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out_buf.items, "\n"), '\n');

    var p0 = try json_util.parse(gpa, it.next().?);
    defer p0.deinit();
    try std.testing.expectEqual(@as(i64, 1), json_util.getInt(p0.value, "id").?);
    try std.testing.expect(p0.value.object.get("result") != null);

    var p1 = try json_util.parse(gpa, it.next().?);
    defer p1.deinit();
    try std.testing.expect(p1.value.object.get("id").? == .null);
    try std.testing.expectEqual(ERR_PARSE, json_util.getInt(p1.value.object.get("error").?, "code").?);

    var p2 = try json_util.parse(gpa, it.next().?);
    defer p2.deinit();
    try std.testing.expectEqual(@as(i64, 3), json_util.getInt(p2.value, "id").?);
    try std.testing.expect(p2.value.object.get("result") != null);
    try std.testing.expect(it.next() == null);
}

test "mcp_serve resolveBindHost handles IPv4, localhost, IPv6 brackets, and port-only specs" {
    try std.testing.expectEqualStrings("0.0.0.0", resolveBindHost("0.0.0.0:8765", "127.0.0.1"));
    try std.testing.expectEqualStrings("::1", resolveBindHost("[::1]:8765", "127.0.0.1"));
    try std.testing.expectEqualStrings("127.0.0.1", resolveBindHost("localhost:8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("127.0.0.1", resolveBindHost(":8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("127.0.0.1", resolveBindHost("8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("0.0.0.0", resolveBindHost(null, "0.0.0.0"));
    try std.testing.expectEqualStrings("::1", resolveBindHost(null, "::1"));
    try std.testing.expectEqualStrings("127.0.0.1", resolveBindHost(null, "localhost"));
}

test "mcp_serve isInitializeJsonRpcRequest parses JSON cleanly and avoids substring false positives" {
    const gpa = std.testing.allocator;

    // Real initialize request
    try std.testing.expect(isInitializeJsonRpcRequest(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
    ));
    // Batch array containing an initialize object
    try std.testing.expect(isInitializeJsonRpcRequest(
        gpa,
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{}}]",
    ));
    // False-positive: literal "initialize" inside tool argument string
    try std.testing.expect(!isInitializeJsonRpcRequest(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_run\",\"arguments\":{\"task\":\"explain \\\"initialize\\\" handshake\"}}}",
    ));
    // False-positive: nested "method":"initialize" inside params (not top-level)
    try std.testing.expect(!isInitializeJsonRpcRequest(
        gpa,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"method\":\"initialize\"}}",
    ));
    // Batch without any initialize method
    try std.testing.expect(!isInitializeJsonRpcRequest(
        gpa,
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{\"note\":\"initialize\"}}]",
    ));
    // Bare JSON string, empty input, and malformed JSON
    try std.testing.expect(!isInitializeJsonRpcRequest(gpa, "\"initialize\""));
    try std.testing.expect(!isInitializeJsonRpcRequest(gpa, "[\"initialize\"]"));
    try std.testing.expect(!isInitializeJsonRpcRequest(gpa, ""));
    try std.testing.expect(!isInitializeJsonRpcRequest(gpa, "{not json \"initialize\""));
}

test "mcp_serve Streamable HTTP --token bearer auth enforces 401/200 and allows GET /health" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-auth-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    const bind_addr = try parseBindAddress("127.0.0.1:0");
    var http_srv = try HttpMcpServer.initWithToken(gpa, io, &mcp, bind_addr, "mcp-top-secret");
    defer http_srv.deinit();

    const port_num = http_srv.port();
    var srv_thread = try std.Thread.spawn(.{}, HttpMcpServer.serve, .{&http_srv});
    defer {
        http_srv.shutdown();
        srv_thread.join();
    }

    const health_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/health", .{port_num});
    defer gpa.free(health_url);
    const mcp_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{port_num});
    defer gpa.free(mcp_url);

    // 1. GET /health succeeds without token
    {
        var rep = try testHttpRequestWithAuth(gpa, io, .GET, health_url, null, null, null);
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rep.status);
    }

    // 2. POST /mcp without token -> 401
    {
        var rep = try testHttpRequestWithAuth(
            gpa,
            io,
            .POST,
            mcp_url,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}",
            null,
            null,
        );
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), rep.status);
    }

    // 3. POST /mcp with wrong token -> 401
    {
        var rep = try testHttpRequestWithAuth(
            gpa,
            io,
            .POST,
            mcp_url,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}",
            null,
            "Bearer wrong-secret",
        );
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), rep.status);
    }

    // 4. POST /mcp with valid Bearer token -> 200
    {
        var rep = try testHttpRequestWithAuth(
            gpa,
            io,
            .POST,
            mcp_url,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}",
            null,
            "Bearer mcp-top-secret",
        );
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rep.status);
        try std.testing.expect(std.mem.indexOf(u8, rep.body, "\"result\":{}") != null);
    }
}

test "mcp_serve non-loopback HTTP bind fails closed without --token or --allow-unauthenticated and caps concurrent conns" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Loopback allowed without token
    try std.testing.expect(!requiresTokenForHttpBind("127.0.0.1", null, false));
    try std.testing.expect(!requiresTokenForHttpBind("localhost", null, false));
    try std.testing.expect(!requiresTokenForHttpBind("::1", null, false));

    // Non-loopback rejected without token or --allow-unauthenticated (including empty --token "")
    try std.testing.expect(requiresTokenForHttpBind("0.0.0.0", null, false));
    try std.testing.expect(requiresTokenForHttpBind("0.0.0.0", "", false));
    try std.testing.expect(requiresTokenForHttpBind("::", null, false));
    try std.testing.expect(requiresTokenForHttpBind("10.0.0.5", null, false));

    // Allowed when --token or --allow-unauthenticated is set
    try std.testing.expect(!requiresTokenForHttpBind("0.0.0.0", "secret", false));
    try std.testing.expect(!requiresTokenForHttpBind("0.0.0.0", null, true));

    // cmdMcpServe returns exit 2 on non-loopback without auth and on missing --token value
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--http", "0.0.0.0:0" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--host", "0.0.0.0", "--port", "0" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--http", "0.0.0.0:0", "--token", "" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--token"}));

    // Connection cap: when active_conns >= max_concurrent_conns, respond 503 Service Unavailable
    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-cap-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    const bind_addr = try parseBindAddress("127.0.0.1:0");
    var http_srv = try HttpMcpServer.init(gpa, io, &mcp, bind_addr);
    defer http_srv.deinit();
    http_srv.max_concurrent_conns = 1;

    const port_num = http_srv.port();
    var srv_thread = try std.Thread.spawn(.{}, HttpMcpServer.serve, .{&http_srv});
    defer {
        http_srv.shutdown();
        srv_thread.join();
    }

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(port_num) };
    const held = try addr.connect(io, .{ .mode = .stream });
    defer held.close(io);
    var waited: usize = 0;
    while (http_srv.active_conns.load(.seq_cst) < 1 and waited < 500) : (waited += 1) {
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), http_srv.active_conns.load(.seq_cst));

    const extra = try addr.connect(io, .{ .mode = .stream });
    defer extra.close(io);
    var dl = native.net_util.DeadlineIo.init(io, 5_000);
    var resp_buf: std.ArrayList(u8) = .empty;
    defer resp_buf.deinit(gpa);
    var tmp: [256]u8 = undefined;
    while (true) {
        var slices = [_][]u8{&tmp};
        const n = extra.read(dl.io(), &slices) catch break;
        if (n == 0) break;
        try resp_buf.appendSlice(gpa, tmp[0..n]);
    }
    try std.testing.expect(std.mem.startsWith(u8, resp_buf.items, "HTTP/1.1 503 Service Unavailable\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp_buf.items, "{\"error\":\"server_busy\"}\n") != null);
}

test "mcp_serve: empty JSON object returns -32600, bracketed [::1] strips cleanly, and missing flag values fail with exit 2" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-misc-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    // `{}` without `id` or `method` must return -32600 Invalid Request (not null).
    const empty_reply = (try mcp.handleJsonRpc("{}")).?;
    defer gpa.free(empty_reply);
    var ep = try json_util.parse(gpa, empty_reply);
    defer ep.deinit();
    try std.testing.expectEqual(Value.null, ep.value.object.get("id").?);
    try std.testing.expectEqual(@as(i64, ERR_INVALID_REQUEST), json_util.getInt(ep.value.object.get("error").?, "code").?);

    // `[::1]` brackets stripped in resolveBindHost.
    try std.testing.expectEqualStrings("::1", resolveBindHost(null, "[::1]"));

    // Missing values on flags return exit 2.
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--http"}));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--port"}));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--host"}));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--model"}));
}

test "mcp_serve: cancelAll cancels in-flight runSync controls registered on JobManager" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-sync-cancel-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mgr = try JobManager.init(gpa, io, home, null, .{});
    defer mgr.deinit();

    var ctrl = runner.RunControl.init(gpa, io);
    defer ctrl.deinit();
    try mgr.sync_controls.append(gpa, &ctrl);
    defer _ = mgr.sync_controls.pop();

    try std.testing.expect(!ctrl.isCancelled());
    mgr.cancelAll();
    try std.testing.expect(ctrl.isCancelled());
    try std.testing.expect(mgr.cancelling_all.load(.acquire));
}

test "mcp_serve: JobManager reaps finished worker threads and caps retained finished jobs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-reap-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mgr = try JobManager.init(gpa, io, home, null, .{});
    defer mgr.deinit();
    mgr.max_retained_finished_jobs = 2;

    const NoopWorker = struct {
        fn run(job: *AsyncJob) void {
            defer job.worker_finished.store(true, .release);
            job.state_mutex.lockUncancelable(job.io);
            job.appendEventLocked("stream_text_delta", 1, "hello ");
            job.appendEventLocked("stream_text_delta", 1, "world");
            job.done = true;
            job.state_mutex.unlock(job.io);
        }
    };

    const ids = [_][]const u8{ "job-1", "job-2", "job-3", "job-4" };
    for (ids, 0..) |jid, idx| {
        const job = try gpa.create(AsyncJob);
        job.* = .{
            .allocator = gpa,
            .io = io,
            .job_id = try gpa.dupe(u8, jid),
            .session_id = try gpa.dupe(u8, "sess"),
            .session_dir = try gpa.dupe(u8, home),
            .home_dir = try gpa.dupe(u8, home),
            .environ_map = null,
            .message = null,
            .interactive = false,
            .model_override = null,
            .effort_override = null,
            .steerable = false,
            .control = runner.RunControl.init(gpa, io),
            .status = try gpa.dupe(u8, "done"),
            .summary = try gpa.dupe(u8, ""),
        };
        const key = try gpa.dupe(u8, jid);
        try mgr.jobs.put(key, job);
        if (idx == 0) {
            job.worker = try std.Thread.spawn(.{}, NoopWorker.run, .{job});
            while (!job.worker_finished.load(.acquire)) {
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
        } else {
            job.done = true;
            job.worker_finished.store(true, .release);
            mgr.finish_counter += 1;
            job.finished_seq = mgr.finish_counter;
        }
    }

    // Reap worker thread on job-1 (also assigns it the newest finished_seq), then pin job-2.
    mgr.reapFinishedJobThreads();
    try std.testing.expect(mgr.jobs.get("job-1").?.worker == null);

    const pinned = (try mgr.acquireJob("job-2")).?;
    var pinned_held = true;
    defer if (pinned_held) mgr.releaseJob(pinned);

    mgr.reapAndEvictFinishedJobs();
    // job-2 is pinned; job-3 is oldest unpinned so evicted; job-4 and job-1 survive (plus pinned job-2 = 3).
    try std.testing.expect(mgr.jobs.get("job-2") != null);
    try std.testing.expect(mgr.jobs.get("job-3") == null);
    try std.testing.expect(mgr.jobs.get("job-4") != null);
    try std.testing.expect(mgr.jobs.get("job-1") != null);

    mgr.releaseJob(pinned);
    pinned_held = false;
    mgr.reapAndEvictFinishedJobs();
    // Now job-2 (oldest unpinned) is evicted, leaving exactly 2 finished jobs (job-4 and job-1).
    try std.testing.expectEqual(@as(usize, 2), mgr.jobs.count());
    try std.testing.expect(mgr.jobs.get("job-2") == null);
    try std.testing.expect(mgr.jobs.get("job-4") != null);
    try std.testing.expect(mgr.jobs.get("job-1") != null);
}
