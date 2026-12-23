const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const cli = @import("cli.zig");
const http_server = @import("http_server.zig");
const http_transport = if (build_options.enable_net) @import("mcp_serve/http.zig") else struct {};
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
pub const MAX_WARM_SESSIONS: usize = 16;
pub const DEFAULT_WARM_IDLE_TTL_MS: u64 = 10 * 60 * 1000;
pub const MAX_HTTP_BODY_BYTES: usize = 16 * 1024 * 1024;

const MAX_STREAM_PREVIEW_BYTES: usize = 512;

const ERR_PARSE: i64 = -32700;
const ERR_INVALID_REQUEST: i64 = -32600;
const ERR_METHOD_NOT_FOUND: i64 = -32601;
const ERR_INVALID_PARAMS: i64 = -32602;

pub const ToolRunArgs = struct {
    task: []const u8,
    cwd: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    steerable: ?bool = null,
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

    pub fn clone(self: JobEvent, allocator: Allocator) !JobEvent {
        const ev_name = try allocator.dupe(u8, self.event);
        errdefer allocator.free(ev_name);
        const ev_detail = try allocator.dupe(u8, self.detail);
        return .{
            .event = ev_name,
            .turn = self.turn,
            .detail = ev_detail,
            .timestamp_ms = self.timestamp_ms,
        };
    }

    pub fn deinit(self: *JobEvent, allocator: Allocator) void {
        allocator.free(self.event);
        allocator.free(self.detail);
    }
};

pub const JobStatusSnapshot = struct {
    job_id: []u8,
    session_id: []u8,
    status: harness.SessionStatus,
    done: bool,
    meta: core.meter.Meta = .{},
    summary: []u8,
    last_event: ?JobEvent = null,
    recent_events: ?[]JobEvent = null,

    pub fn deinit(self: *JobStatusSnapshot, allocator: Allocator) void {
        allocator.free(self.job_id);
        allocator.free(self.session_id);
        allocator.free(self.summary);
        if (self.last_event) |*ev| ev.deinit(allocator);
        if (self.recent_events) |evs| {
            for (evs) |*ev| ev.deinit(allocator);
            allocator.free(evs);
        }
    }
};

pub const CancelJobResult = struct {
    cancelled: bool,
    status: harness.SessionStatus,
};

const PreparedSession = struct {
    session_id: []u8,
    session_dir: []u8,
    message: ?[]u8,
    interactive: bool,
    turn_overrides: cli.TurnOverrides = .{},
    steerable: bool,

    fn deinit(self: *PreparedSession, allocator: Allocator) void {
        allocator.free(self.session_id);
        allocator.free(self.session_dir);
        if (self.message) |m| allocator.free(m);
        self.turn_overrides.deinit(allocator);
    }
};

/// Bounded, TTL-evicted exclusive-lease pool of `runner.WarmSession` keyed by `session_id`
/// so resumed `hz_run` / `hz_start` turns reuse warm `harness.Session`, HTTP/WS connections,
/// and persistent shells while preventing concurrent turns on the same session from colliding.
const WarmPool = struct {
    const Entry = struct {
        session_id: []const u8,
        warm: ?*runner.WarmSession,
        state: enum { leased, idle, evicting },
        last_used_seq: u64 = 0,
    };

    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    mutex: Io.Mutex = .init,
    entries: std.ArrayList(Entry) = .empty,
    max_entries: usize = MAX_WARM_SESSIONS,
    idle_ttl_ms: u64 = DEFAULT_WARM_IDLE_TTL_MS,
    use_seq: u64 = 0,

    fn init(allocator: Allocator, io: Io, environ_map: ?*const std.process.Environ.Map) WarmPool {
        return .{ .allocator = allocator, .io = io, .environ_map = environ_map };
    }

    fn deinit(self: *WarmPool) void {
        for (self.entries.items) |e| {
            std.debug.assert(e.state == .idle);
            e.warm.?.deinit();
            self.allocator.destroy(e.warm.?);
            self.allocator.free(e.session_id);
        }
        self.entries.deinit(self.allocator);
    }

    fn count(self: *WarmPool) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.entries.items.len;
    }

    fn newWarm(self: *WarmPool, session_dir: []const u8) !*runner.WarmSession {
        const warm = try self.allocator.create(runner.WarmSession);
        errdefer self.allocator.destroy(warm);
        warm.* = try runner.WarmSession.init(self.allocator, self.io, self.environ_map, session_dir);
        return warm;
    }

    /// Even a cold turn reserves its ID until release. Never run cold over a live lease
    /// or a pending engine session_end for the same ID.
    fn acquire(self: *WarmPool, session_id: []const u8, session_dir: []const u8) !?*runner.WarmSession {
        var victim: ?Entry = null;
        defer if (victim) |e| self.finishEviction(e);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var oldest: ?usize = null;
        var warm_count: usize = 0;
        for (self.entries.items, 0..) |*e, i| {
            if (std.mem.eql(u8, e.session_id, session_id)) {
                if (e.state != .idle) return error.SessionBusy;
                e.state = .leased;
                return e.warm;
            }
            if (e.state == .evicting or e.warm == null) continue;
            warm_count += 1;
            if (e.state == .idle and (oldest == null or e.last_used_seq < self.entries.items[oldest.?].last_used_seq)) oldest = i;
        }
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const sid = try self.allocator.dupe(u8, session_id);
        const full = warm_count >= self.max_entries;
        const warm = if (!full or (oldest != null and self.max_entries != 0)) self.newWarm(session_dir) catch null else null;
        if (full and warm != null) {
            const e = &self.entries.items[oldest.?];
            e.state = .evicting;
            victim = e.*;
        }
        self.entries.appendAssumeCapacity(.{ .session_id = sid, .warm = warm, .state = .leased });
        return warm;
    }

    fn release(self: *WarmPool, session_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items, 0..) |*e, i| {
            if (!std.mem.eql(u8, e.session_id, session_id)) continue;
            std.debug.assert(e.state == .leased);
            if (e.warm) |warm| {
                warm.touch(self.io);
                self.use_seq += 1;
                e.last_used_seq = self.use_seq;
                e.state = .idle;
            } else {
                self.allocator.free(self.entries.swapRemove(i).session_id);
            }
            return;
        }
        unreachable;
    }

    fn finishEviction(self: *WarmPool, victim: Entry) void {
        victim.warm.?.deinit();
        self.allocator.destroy(victim.warm.?);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items, 0..) |e, i| {
            if (e.session_id.ptr != victim.session_id.ptr) continue;
            std.debug.assert(e.state == .evicting);
            self.allocator.free(self.entries.swapRemove(i).session_id);
            return;
        }
        unreachable;
    }

    fn evictExpired(self: *WarmPool) void {
        var expired: [MAX_WARM_SESSIONS]Entry = undefined;
        var len: usize = 0;
        self.mutex.lockUncancelable(self.io);
        for (self.entries.items) |*e| {
            if (e.state != .idle or !e.warm.?.isIdleExpired(self.io, self.idle_ttl_ms)) continue;
            e.state = .evicting;
            expired[len] = e.*;
            len += 1;
            if (len == expired.len) break;
        }
        self.mutex.unlock(self.io);
        for (expired[0..len]) |e| self.finishEviction(e);
    }
};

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
    turn_overrides: cli.TurnOverrides = .{},
    steerable: bool,

    control: runner.RunControl,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,
    worker_finished: std.atomic.Value(bool) = .init(false),
    /// Protected by `JobManager.mutex`. Counts active borrowers so eviction never frees an in-use job.
    active_refs: usize = 0,
    finished_seq: u64 = 0,

    state_mutex: Io.Mutex = .init,
    status: harness.SessionStatus = .running,
    done: bool = false,
    meta: core.meter.Meta = .{},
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
        self.turn_overrides.deinit(alloc);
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

    fn setSummaryLocked(self: *AsyncJob, new_summary: []const u8) void {
        const dup = self.allocator.dupe(u8, new_summary) catch return;
        self.allocator.free(self.summary);
        self.summary = dup;
    }

    fn applyMetaLocked(self: *AsyncJob, meta: *const core.meter.Meta) void {
        const turn = self.meta.turn;
        const tool_calls = self.meta.tool_calls;
        self.meta = meta.*;
        self.meta.turn = @max(turn, meta.turn);
        self.meta.tool_calls = @max(tool_calls, meta.tool_calls);
    }
};

const JobSinkBridge = struct {
    job: *AsyncJob,

    fn onUsage(ctx_ptr: *anyopaque, meta: *const core.meter.Meta) void {
        const self: *JobSinkBridge = @ptrCast(@alignCast(ctx_ptr));
        const job = self.job;
        job.state_mutex.lockUncancelable(job.io);
        defer job.state_mutex.unlock(job.io);
        job.applyMetaLocked(meta);
    }

    fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
        const self: *JobSinkBridge = @ptrCast(@alignCast(ctx_ptr));
        const job = self.job;

        job.state_mutex.lockUncancelable(job.io);
        defer job.state_mutex.unlock(job.io);

        if (ev.turn > job.meta.turn) job.meta.turn = ev.turn;
        if (ev.kind == .tool_start) job.meta.tool_calls += 1;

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

fn jobWorkerMain(mgr: *JobManager, job: *AsyncJob) void {
    // Runs LAST (LIFO) after `job.done = true` and `job.state_mutex.unlock`, signaling safe thread reap.
    defer job.worker_finished.store(true, .release);

    if (job.cancel_requested.load(.seq_cst)) {
        job.state_mutex.lockUncancelable(job.io);
        job.status = .interrupted;
        job.setSummaryLocked("Cancelled before start.");
        job.appendEventLocked("done", job.meta.turn, "interrupted");
        job.done = true;
        job.state_mutex.unlock(job.io);
        return;
    }

    var bridge = JobSinkBridge{ .job = job };
    const sink = runner.EventSink{
        .ctx = @ptrCast(&bridge),
        .func = JobSinkBridge.onEvent,
    };
    const usage_sink = runner.UsageSink{
        .ctx = @ptrCast(&bridge),
        .func = JobSinkBridge.onUsage,
    };

    var run_opts: runner.RunOptions = .{
        .session_dir = job.session_dir,
        .home_dir = job.home_dir,
        .environ_map = job.environ_map,
        .message = job.message,
        .interactive = job.interactive,
        .steerable = job.steerable,
        .sink = sink,
        .usage_sink = usage_sink,
        .control = &job.control,
    };
    job.turn_overrides.applyToRunOptions(&run_opts);
    const res = mgr.runWithLease(job.session_id, run_opts);

    job.state_mutex.lockUncancelable(job.io);
    defer job.state_mutex.unlock(job.io);
    if (res) |out_val| {
        var out = out_val;
        defer out.deinit(job.allocator);
        const final_status: harness.SessionStatus = if (job.cancel_requested.load(.seq_cst) and out.status == .@"error")
            .interrupted
        else
            out.status;
        job.status = final_status;
        job.setSummaryLocked(out.summary);
        job.applyMetaLocked(&out.meta);
        job.appendEventLocked("done", job.meta.turn, final_status.toString());
    } else |err| {
        if (job.cancel_requested.load(.seq_cst)) {
            job.status = .interrupted;
            job.setSummaryLocked("Cancelled.");
            job.appendEventLocked("done", job.meta.turn, "interrupted");
        } else {
            job.status = .@"error";
            var msg_buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "runner error: {s}", .{@errorName(err)}) catch @errorName(err);
            job.setSummaryLocked(msg);
            job.appendEventLocked("error", job.meta.turn, msg);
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
    shared_engine: ?*native.engine_plugin.SharedEngine = null,
    mutex: Io.Mutex = .init,
    jobs: std.StringHashMap(*AsyncJob),
    warm_pool: WarmPool,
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
            .warm_pool = WarmPool.init(allocator, io, environ_map),
        };
    }

    /// Cancels all active async jobs AND in-flight synchronous `runSync` calls immediately
    /// (safe to call from the signal watcher thread).
    pub fn cancelAll(self: *JobManager) void {
        self.cancelling_all.store(true, .seq_cst);
        {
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
        if (self.shared_engine) |eng| eng.cancelAllAndWake(self.io);
    }

    /// Cancels every active async and sync run in parallel, joins all worker threads, and frees resources.
    pub fn deinit(self: *JobManager) void {
        self.cancelAll();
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
        {
            var it = self.jobs.iterator();
            while (it.next()) |entry| {
                entry.value_ptr.*.deinit();
                self.allocator.destroy(entry.value_ptr.*);
                self.allocator.free(entry.key_ptr.*);
            }
        }
        self.warm_pool.deinit();
        self.sync_controls.deinit(self.allocator);
        self.jobs.deinit();
        self.allocator.free(self.home);
    }

    fn prepareSession(self: *JobManager, args: ToolRunArgs, default_steerable: bool) !PreparedSession {
        const task_trimmed = std.mem.trim(u8, args.task, " \t\r\n");
        if (task_trimmed.len == 0) return error.EmptyTask;

        const steerable = args.steerable orelse (self.default_overrides.steerable or default_steerable);
        var overrides = self.default_overrides;
        if (args.raw_args) |rv| overrides.applyJson(rv);
        overrides.steerable = steerable;

        if (args.session_id) |sid_raw| {
            const sid_trimmed = std.mem.trim(u8, sid_raw, " \t\r\n");
            if (sid_trimmed.len > 0) {
                const sdir = (try store.findSessionByPrefix(self.allocator, self.io, self.home, sid_trimmed)) orelse
                    return error.SessionNotFound;
                errdefer self.allocator.free(sdir);

                var turn = cli.TurnOverrides.fromCli(overrides);
                // Only the request can select a provider on resume, never the server default.
                if (args.raw_args) |rv| try turn.applyResumeProviderJson(self.allocator, self.io, sdir, rv);

                const sid = try self.allocator.dupe(u8, std.fs.path.basename(std.mem.trimEnd(u8, sdir, "/")));
                errdefer self.allocator.free(sid);

                const msg = try self.allocator.dupe(u8, task_trimmed);
                errdefer self.allocator.free(msg);

                return .{
                    .session_id = sid,
                    .session_dir = sdir,
                    .message = msg,
                    .interactive = true,
                    .turn_overrides = try turn.dupe(self.allocator),
                    .steerable = steerable,
                };
            }
        }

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
            .include_mcp_servers = build_options.enable_mcp_client,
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
            .turn_overrides = .{},
            .steerable = steerable,
        };
    }

    fn runWithLease(self: *JobManager, session_id: []const u8, options: runner.RunOptions) !runner.RunOutcome {
        var opts = options;
        opts.shared_engine = self.shared_engine;
        opts.warm = try self.warm_pool.acquire(session_id, opts.session_dir);
        defer self.warm_pool.release(session_id);

        // The runner ends cold headless sessions itself. For an interactive overflow
        // turn, retain its actual engine UUID only until this lease is released.
        var transient: ?runner.WarmSession = null;
        if (opts.warm == null and opts.shared_engine != null and opts.interactive) {
            transient = try runner.WarmSession.init(self.allocator, self.io, self.environ_map, opts.session_dir);
            opts.warm = &transient.?;
        }
        defer if (transient) |*warm| warm.deinit();
        return runner.runSession(self.allocator, self.io, opts);
    }

    pub fn runSync(self: *JobManager, args: ToolRunArgs) !SyncRunResult {
        if (self.cancelling_all.load(.seq_cst)) return error.ServerShuttingDown;
        self.warm_pool.evictExpired();
        var prep = try self.prepareSession(args, false);
        defer prep.deinit(self.allocator);

        var control = runner.RunControl.init(self.allocator, self.io);
        defer control.deinit();

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.cancelling_all.load(.seq_cst)) return error.ServerShuttingDown;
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

        var run_opts: runner.RunOptions = .{
            .session_dir = prep.session_dir,
            .home_dir = self.home,
            .environ_map = self.environ_map,
            .message = prep.message,
            .interactive = prep.interactive,
            .steerable = prep.steerable,
            .control = &control,
        };
        prep.turn_overrides.applyToRunOptions(&run_opts);
        var outcome = try self.runWithLease(prep.session_id, run_opts);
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
        if (self.cancelling_all.load(.seq_cst)) return error.ServerShuttingDown;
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
        const init_summary = self.allocator.dupe(u8, "") catch |err| {
            self.allocator.free(home_dup);
            self.allocator.destroy(job);
            return err;
        };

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
            .turn_overrides = prep.turn_overrides,
            .steerable = prep.steerable,
            .control = runner.RunControl.init(self.allocator, self.io),
            .status = .running,
            .summary = init_summary,
        };
        // Disarm `prep` and `job_id` cleanup — `job` now owns them exclusively.
        job_id_owned = false;
        prep.session_id = &.{};
        prep.session_dir = &.{};
        prep.message = null;
        prep.turn_overrides = .{};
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

        if (self.cancelling_all.load(.seq_cst)) return error.ServerShuttingDown;

        try self.jobs.put(map_key, job);
        map_key_owned = false;
        errdefer {
            if (self.jobs.fetchRemove(job.job_id)) |kv| {
                self.allocator.free(kv.key);
            }
        }

        job.worker = try std.Thread.spawn(.{}, jobWorkerMain, .{ self, job });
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
        self.warm_pool.evictExpired();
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
        job.appendEventLocked("steer", job.meta.turn, text);
        job.state_mutex.unlock(self.io);
    }

    pub fn getStatus(
        self: *JobManager,
        allocator: Allocator,
        job_id: []const u8,
        include_events: bool,
    ) !?JobStatusSnapshot {
        const job = (try self.acquireJob(job_id)) orelse return null;
        defer self.reapFinishedJobThreads();
        defer self.releaseJob(job);

        try job.state_mutex.lock(self.io);
        defer job.state_mutex.unlock(self.io);

        const jid = try allocator.dupe(u8, job.job_id);
        errdefer allocator.free(jid);
        const sid = try allocator.dupe(u8, job.session_id);
        errdefer allocator.free(sid);
        const sum = try allocator.dupe(u8, job.summary);
        errdefer allocator.free(sum);

        var last_event: ?JobEvent = if (job.recent_events.items.len > 0)
            try job.recent_events.items[job.recent_events.items.len - 1].clone(allocator)
        else
            null;
        errdefer if (last_event) |*le| le.deinit(allocator);

        var recent_events: ?[]JobEvent = null;
        if (include_events) {
            var evs = try allocator.alloc(JobEvent, job.recent_events.items.len);
            var filled: usize = 0;
            errdefer {
                for (evs[0..filled]) |*e| e.deinit(allocator);
                allocator.free(evs);
            }
            for (job.recent_events.items, 0..) |ev, idx| {
                evs[idx] = try ev.clone(allocator);
                filled += 1;
            }
            recent_events = evs;
        }

        return .{
            .job_id = jid,
            .session_id = sid,
            .status = job.status,
            .done = job.done,
            .meta = job.meta,
            .summary = sum,
            .last_event = last_event,
            .recent_events = recent_events,
        };
    }

    pub fn cancelJob(self: *JobManager, job_id: []const u8) !?CancelJobResult {
        const job = (try self.acquireJob(job_id)) orelse return null;
        defer self.reapFinishedJobThreads();
        defer self.releaseJob(job);

        try job.state_mutex.lock(self.io);
        const already_done = job.done;
        if (!already_done) {
            job.cancel_requested.store(true, .seq_cst);
            job.appendEventLocked("cancel_requested", job.meta.turn, "cancelled via hz_cancel");
        }
        const st = job.status;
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

    pub fn setSharedEngine(self: *McpServer, engine: *native.engine_plugin.SharedEngine) void {
        std.debug.assert(self.jobs.shared_engine == null);
        self.jobs.shared_engine = engine;
    }

    pub fn cancelAllJobs(self: *McpServer) void {
        self.jobs.cancelAll();
    }

    pub fn deinit(self: *McpServer) void {
        self.jobs.deinit();
    }

    pub const JsonRpcOutcome = struct {
        reply: ?[]u8 = null,
        is_initialize: bool = false,

        pub fn deinit(self: *JsonRpcOutcome, allocator: Allocator) void {
            if (self.reply) |r| allocator.free(r);
            self.reply = null;
        }
    };

    /// Processes a single JSON-RPC 2.0 payload (object or batch array) in ONE JSON parse.
    /// Returns the optional minified JSON reply string alongside whether any request in the
    /// payload invoked `initialize` (used by Streamable HTTP to assign a fresh `Mcp-Session-Id`).
    pub fn handleJsonRpcDetailed(self: *McpServer, raw_json: []const u8) !JsonRpcOutcome {
        const trimmed = std.mem.trim(u8, raw_json, " \t\r\n");
        if (trimmed.len == 0) return .{};

        var parsed = json_util.parse(self.allocator, trimmed) catch {
            return .{
                .reply = try buildJsonRpcError(self.allocator, null, ERR_PARSE, "Parse error: invalid JSON"),
                .is_initialize = false,
            };
        };
        defer parsed.deinit();

        switch (parsed.value) {
            .object => return .{
                .reply = try self.handleSingleRequest(parsed.value),
                .is_initialize = isInitializeObject(parsed.value),
            },
            .array => |arr| {
                if (arr.items.len == 0) {
                    return .{
                        .reply = try buildJsonRpcError(self.allocator, null, ERR_INVALID_REQUEST, "Invalid Request: empty batch"),
                        .is_initialize = false,
                    };
                }
                var out: Io.Writer.Allocating = .init(self.allocator);
                errdefer out.deinit();
                const w = &out.writer;
                try w.writeByte('[');
                var count: usize = 0;
                var saw_init = false;

                for (arr.items) |item| {
                    if (isInitializeObject(item)) saw_init = true;
                    const maybe_rep: ?[]u8 = if (item != .object)
                        try buildJsonRpcError(self.allocator, null, ERR_INVALID_REQUEST, "Invalid Request")
                    else
                        try self.handleSingleRequest(item);
                    if (maybe_rep) |rep_s| {
                        defer self.allocator.free(rep_s);
                        if (count > 0) try w.writeByte(',');
                        try w.writeAll(rep_s);
                        count += 1;
                    }
                }
                if (count == 0) {
                    out.deinit();
                    return .{ .reply = null, .is_initialize = saw_init };
                }
                try w.writeByte(']');
                return .{ .reply = try out.toOwnedSlice(), .is_initialize = saw_init };
            },
            else => return .{
                .reply = try buildJsonRpcError(self.allocator, null, ERR_INVALID_REQUEST, "Invalid Request: expected JSON object"),
                .is_initialize = false,
            },
        }
    }

    /// Processes a single JSON-RPC 2.0 payload (object or batch array).
    /// Returns an owned minified JSON reply string, or `null` for notifications (no response).
    pub fn handleJsonRpc(self: *McpServer, raw_json: []const u8) !?[]u8 {
        const out = try self.handleJsonRpcDetailed(raw_json);
        return out.reply;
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
            return try buildJsonRpcResultRaw(self.allocator, id_val.?, INITIALIZE_RESULT_JSON);
        }
        if (std.mem.eql(u8, method, "ping")) {
            if (is_notification) return null;
            return try buildJsonRpcResultRaw(self.allocator, id_val.?, "{}");
        }
        if (std.mem.eql(u8, method, "tools/list")) {
            if (is_notification) return null;
            return try buildJsonRpcResultRaw(self.allocator, id_val.?, TOOLS_LIST_RESULT_JSON);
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
            .session_id = json_util.getString(args_val, "session_id"),
            .steerable = json_util.getBool(args_val, "steerable"),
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

        const text = try json_util.stringifyAny(self.allocator, .{
            .status = res.status.toString(),
            .summary = res.summary,
            .session_id = res.session_id,
            .model = res.model,
            .usage = cli.usageJson(res.meta),
        });
        defer self.allocator.free(text);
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

        const text = try json_util.stringifyAny(self.allocator, .{
            .job_id = started.job_id,
            .session_id = started.session_id,
            .status = "running",
        });
        defer self.allocator.free(text);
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

        const text = try json_util.stringifyAny(self.allocator, .{
            .job_id = job_id,
            .steered = true,
        });
        defer self.allocator.free(text);
        return try buildMcpToolResult(self.allocator, id_val, text, false);
    }

    fn stringifyStatusPayload(
        allocator: Allocator,
        snap: *const JobStatusSnapshot,
        last_event: anytype,
    ) ![]u8 {
        return json_util.stringifyAny(allocator, .{
            .job_id = snap.job_id,
            .session_id = snap.session_id,
            .status = snap.status.toString(),
            .turns = snap.meta.turn,
            .tool_calls = snap.meta.tool_calls,
            .summary = snap.summary,
            .last_event = last_event,
            .recent_events = snap.recent_events,
            .done = snap.done,
            .usage = cli.usageJson(snap.meta),
        });
    }

    fn toolStatus(self: *McpServer, id_val: Value, args_val: Value) ![]u8 {
        const job_id = json_util.getString(args_val, "job_id") orelse {
            return try buildMcpToolError(self.allocator, id_val, "missing required argument 'job_id'");
        };
        const include_events: bool = if (args_val.object.get("include_events")) |v| switch (v) {
            .bool => |b| b,
            .null => false,
            else => return try buildMcpToolError(self.allocator, id_val, "argument 'include_events' must be a boolean"),
        } else false;

        var snap = (try self.jobs.getStatus(self.allocator, job_id, include_events)) orelse {
            return try buildMcpToolError(self.allocator, id_val, "unknown job_id");
        };
        defer snap.deinit(self.allocator);

        const text = if (snap.last_event) |le|
            try stringifyStatusPayload(self.allocator, &snap, le)
        else
            try stringifyStatusPayload(self.allocator, &snap, null);
        defer self.allocator.free(text);
        return try buildMcpToolResult(self.allocator, id_val, text, false);
    }

    fn toolCancel(self: *McpServer, id_val: Value, args_val: Value) ![]u8 {
        const job_id = json_util.getString(args_val, "job_id") orelse {
            return try buildMcpToolError(self.allocator, id_val, "missing required argument 'job_id'");
        };

        const res = (try self.jobs.cancelJob(job_id)) orelse {
            return try buildMcpToolError(self.allocator, id_val, "unknown job_id");
        };

        const text = try json_util.stringifyAny(self.allocator, .{
            .job_id = job_id,
            .cancelled = res.cancelled,
            .status = res.status.toString(),
        });
        defer self.allocator.free(text);
        return try buildMcpToolResult(self.allocator, id_val, text, false);
    }
};

const INITIALIZE_RESULT_JSON =
    "{\"protocolVersion\":\"" ++ PROTOCOL_VERSION ++
    "\",\"capabilities\":{\"tools\":{}}" ++
    ",\"serverInfo\":{\"name\":\"" ++ SERVER_NAME ++
    "\",\"version\":\"" ++ SERVER_VERSION ++ "\"}}";

const RUN_INPUT_SCHEMA_JSON =
    "{\"type\":\"object\",\"properties\":{" ++
    "\"task\":{\"type\":\"string\",\"description\":\"Task prompt or follow-up instruction to execute.\"}," ++
    "\"cwd\":{\"type\":\"string\",\"description\":\"Working directory for the session (defaults to server cwd).\"}," ++
    "\"model\":{\"type\":\"string\",\"description\":\"Model slug override (e.g. gpt-6.2-sol, claude-opus-5-5, local model).\"}," ++
    "\"provider\":{\"type\":\"string\",\"description\":\"Provider wire format or preset.\",\"enum\":[\"openai-responses\",\"anthropic\",\"openai-chat\",\"openai\",\"chatgpt\",\"codex\",\"claude\",\"xai\",\"grok\",\"openrouter\",\"gemini\",\"cerebras\"]}," ++
    "\"api_base\":{\"type\":\"string\",\"description\":\"Provider API base URL (http://, https://, or unix:///path.sock).\"}," ++
    "\"effort\":{\"type\":\"string\",\"description\":\"Reasoning effort level.\",\"enum\":[\"off\",\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]}," ++
    "\"speed\":{\"type\":\"string\",\"description\":\"Inference speed tier (maps to OpenAI service_tier or Anthropic speed).\",\"enum\":[\"standard\",\"fast\",\"ultrafast\"]}," ++
    "\"service_tier\":{\"type\":\"string\",\"description\":\"OpenAI service tier override.\",\"enum\":[\"default\",\"flex\",\"priority\",\"ultrafast\",\"scale\"]}," ++
    "\"shell_mode\":{\"type\":\"string\",\"description\":\"Bash tool shell startup mode.\",\"enum\":[\"fast\",\"login\",\"persistent\"]}," ++
    "\"persist_mode\":{\"type\":\"string\",\"description\":\"Session persistence mode.\",\"enum\":[\"durable\",\"fast\",\"ephemeral\"]}," ++
    "\"ws_mode\":{\"type\":\"string\",\"description\":\"WebSocket transport mode.\",\"enum\":[\"auto\",\"on\",\"off\"]}," ++
    "\"parallel_tools\":{\"type\":\"integer\",\"description\":\"Max parallel tool executions per turn (1..8).\",\"minimum\":1,\"maximum\":8}," ++
    "\"max_output_tokens\":{\"type\":\"integer\",\"description\":\"Cap output tokens per turn.\",\"minimum\":1}," ++
    "\"max_turns\":{\"type\":\"integer\",\"description\":\"Cap turns for this run.\",\"minimum\":1}," ++
    "\"max_cost\":{\"type\":\"number\",\"description\":\"Cap session spend in USD (> 0).\"}," ++
    "\"bash_timeout_s\":{\"type\":\"integer\",\"description\":\"Default bash tool timeout in seconds (1..86400).\",\"minimum\":1,\"maximum\":86400}," ++
    "\"compaction\":{\"type\":\"string\",\"description\":\"Context compaction mode.\",\"enum\":[\"auto\",\"mask_only\",\"summarize\",\"off\"]}," ++
    "\"session_id\":{\"type\":\"string\",\"description\":\"Existing session ID (or unique prefix) to continue.\"}," ++
    "\"auth\":{\"type\":\"string\",\"description\":\"Authentication mode override.\",\"enum\":[\"auto\",\"chatgpt\",\"grok\",\"codex\",\"claude\",\"api_key\",\"none\"]}," ++
    "\"api_key_env\":{\"type\":\"string\",\"description\":\"Environment variable holding the provider API key.\"}," ++
    "\"stream\":{\"type\":\"boolean\",\"description\":\"Whether to stream provider responses (default true).\"}," ++
    "\"steerable\":{\"type\":\"boolean\",\"description\":\"Enable live WebSocket steering when supported by the provider.\"}," ++
    "\"no_project_instructions\":{\"type\":\"boolean\",\"description\":\"Skip discovering project AGENTS.md and project skills.\"}" ++
    "},\"required\":[\"task\"]}";

const JOB_ID_SCHEMA_JSON =
    "{\"type\":\"object\",\"properties\":{" ++
    "\"job_id\":{\"type\":\"string\",\"description\":\"Background job ID returned by hz_start.\"}" ++
    "},\"required\":[\"job_id\"]}";

const STATUS_INPUT_SCHEMA_JSON =
    "{\"type\":\"object\",\"properties\":{" ++
    "\"job_id\":{\"type\":\"string\",\"description\":\"Background job ID returned by hz_start.\"}," ++
    "\"include_events\":{\"type\":\"boolean\",\"description\":\"Include full recent_events array (default false; compact last_event is always returned).\"}" ++
    "},\"required\":[\"job_id\"]}";

const JOB_STEER_SCHEMA_JSON =
    "{\"type\":\"object\",\"properties\":{" ++
    "\"job_id\":{\"type\":\"string\",\"description\":\"Background job ID returned by hz_start.\"}," ++
    "\"text\":{\"type\":\"string\",\"description\":\"Steering instruction to send to the live job.\"}" ++
    "},\"required\":[\"job_id\",\"text\"]}";

const TOOLS_LIST_RESULT_JSON =
    "{\"tools\":[" ++
    "{\"name\":\"hz_run\",\"description\":\"Run a coding-agent task synchronously to completion in handz (hz) and return JSON with status, summary, session_id, and usage.\",\"inputSchema\":" ++ RUN_INPUT_SCHEMA_JSON ++ "}," ++
    "{\"name\":\"hz_start\",\"description\":\"Start an asynchronous background coding-agent job in handz (hz) and immediately return job_id, session_id, and running status.\",\"inputSchema\":" ++ RUN_INPUT_SCHEMA_JSON ++ "}," ++
    "{\"name\":\"hz_steer\",\"description\":\"Immediately send a live steering message to a running handz background job.\",\"inputSchema\":" ++ JOB_STEER_SCHEMA_JSON ++ "}," ++
    "{\"name\":\"hz_status\",\"description\":\"Check live status, turn/tool counts, summary, usage, and last_event of a handz background job (set include_events=true for full recent_events).\",\"inputSchema\":" ++ STATUS_INPUT_SCHEMA_JSON ++ "}," ++
    "{\"name\":\"hz_cancel\",\"description\":\"Immediately cancel a running handz background job (aborts active HTTP/WS sockets and kills active bash process group).\",\"inputSchema\":" ++ JOB_ID_SCHEMA_JSON ++ "}" ++
    "]}";

fn buildJsonRpcResultRaw(allocator: Allocator, id_val: Value, raw_result_json: []const u8) ![]u8 {
    return json_util.stringifyAny(allocator, .{
        .jsonrpc = "2.0",
        .id = id_val,
        .result = json_util.Raw{ .bytes = raw_result_json },
    });
}

fn buildJsonRpcError(allocator: Allocator, id_val: ?Value, code: i64, message: []const u8) ![]u8 {
    return json_util.stringifyAny(allocator, .{
        .jsonrpc = "2.0",
        .id = id_val orelse Value.null,
        .@"error" = .{ .code = code, .message = message },
    });
}

fn buildMcpToolResult(allocator: Allocator, id_val: Value, text: []const u8, is_error: bool) ![]u8 {
    return json_util.stringifyAny(allocator, .{
        .jsonrpc = "2.0",
        .id = id_val,
        .result = .{
            .content = .{.{ .type = "text", .text = text }},
            .isError = is_error,
        },
    });
}

fn buildMcpToolError(allocator: Allocator, id_val: Value, message: []const u8) ![]u8 {
    const inner = try json_util.stringifyAny(allocator, .{ .@"error" = message });
    defer allocator.free(inner);
    return buildMcpToolResult(allocator, id_val, inner, true);
}

fn buildMcpToolErrorFromErr(allocator: Allocator, id_val: Value, err: anyerror) ![]u8 {
    const msg: []const u8 = switch (err) {
        error.EmptyTask => "argument 'task' must not be empty",
        error.SessionNotFound => "no unique session matches the given 'session_id'",
        error.UnknownJob => "unknown job_id",
        error.JobNotRunning => "job is no longer running",
        error.ServerShuttingDown => "server is shutting down",
        error.UnknownProvider => "unknown provider (expected openai-responses, anthropic, openai-chat, openai, chatgpt, codex, claude, xai, grok, openrouter, gemini, or cerebras)",
        else => cli.describeRunnerError(err),
    };
    return try buildMcpToolError(allocator, id_val, msg);
}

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

fn isInitializeObject(val: Value) bool {
    if (val != .object) return false;
    const method = json_util.getString(val, "method") orelse return false;
    return std.mem.eql(u8, method, "initialize");
}

fn writeStderr(io: Io, text: []const u8) void {
    http_server.writeStderrBestEffort(io, text);
}

fn writeStdout(io: Io, text: []const u8) void {
    http_server.writeStdoutBestEffort(io, text);
}

fn printMcpServeUsage(io: Io) void {
    const http_usage = if (build_options.enable_net)
        \\  hz mcp-serve --http 127.0.0.1:8765    Run Streamable HTTP on HOST:PORT
        \\  hz mcp-serve --port 8765              Run Streamable HTTP on 127.0.0.1:PORT
        \\
    else
        "";
    const http_options = if (build_options.enable_net)
        \\  --http HOST:PORT            Bind Streamable HTTP server (POST /mcp, POST /, GET /health)
        \\  --port PORT                 Bind Streamable HTTP server on 127.0.0.1:PORT
        \\  --host HOST                 Host to pair with --port (default 127.0.0.1)
        \\  --token SECRET              Require Authorization: Bearer <SECRET> for HTTP endpoints (except GET /health)
        \\  --allow-unauthenticated     Allow binding non-loopback HTTP host without --token
        \\
    else
        "";
    const options =
        \\  --engine-plugin PATH        Load one shared C-ABI engine plugin (.dylib/.so) for all jobs
        \\  --engine-config JSON        JSON config passed to --engine-plugin
        \\  --model MODEL               Default model override for delegated runs
        \\  --provider NAME             Default provider (openai-responses | anthropic | openai-chat | openai | chatgpt | codex | claude | xai | grok | openrouter | gemini | cerebras)
        \\  --api-base URL              Default provider API base URL
        \\  --effort LEVEL              Default reasoning effort (off|low|medium|high|xhigh|max)
        \\  --shell-mode MODE           Default shell mode (fast | login | persistent)
        \\  --auth MODE                 Default auth mode (auto | chatgpt | grok | codex | claude | api_key | none)
        \\  --api-key-env VAR           Default API key environment variable
        \\  --no-stream                 Disable provider streaming by default
        \\  --no-project-instructions   Skip project AGENTS.md and skills by default
        \\  -h, --help                  Show this help
        \\
    ;
    const transport = if (build_options.enable_net) "" else ", stdio-only build";
    writeStdout(io, "hz mcp-serve - MCP delegation server (protocol " ++ PROTOCOL_VERSION ++ transport ++ ")\n\n" ++
        "Usage:\n  hz mcp-serve [options]                 Run over stdio (NDJSON JSON-RPC 2.0)\n" ++
        http_usage ++ "\nOptions:\n" ++ http_options ++ options);
}

pub const McpServeFlags = struct {
    show_help: bool = false,
    http_spec: ?[]const u8 = null,
    port_opt: ?u16 = null,
    host_opt: []const u8 = "127.0.0.1",
    host_set: bool = false,
    token_opt: ?[]const u8 = null,
    allow_unauthenticated: bool = false,
    defaults: cli.CliOverrides = .{},
};

fn nextFlagValue(io: Io, args: []const []const u8, idx: *usize, missing_msg: []const u8) ?[]const u8 {
    if (idx.* + 1 >= args.len) {
        writeStderr(io, missing_msg);
        return null;
    }
    idx.* += 1;
    return args[idx.*];
}

fn parseMcpServeFlags(allocator: Allocator, io: Io, args: []const []const u8) !?McpServeFlags {
    var flags: McpServeFlags = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            flags.show_help = true;
            return flags;
        } else if (std.mem.eql(u8, arg, "--http")) {
            flags.http_spec = nextFlagValue(io, args, &i, "hz mcp-serve: option '--http' requires a value\n") orelse return null;
        } else if (std.mem.startsWith(u8, arg, "--http=")) {
            flags.http_spec = arg["--http=".len..];
        } else if (std.mem.eql(u8, arg, "--port") or std.mem.startsWith(u8, arg, "--port=")) {
            const raw_port = if (std.mem.eql(u8, arg, "--port"))
                (nextFlagValue(io, args, &i, "hz mcp-serve: option '--port' requires a value\n") orelse return null)
            else
                arg["--port=".len..];
            flags.port_opt = std.fmt.parseInt(u16, raw_port, 10) catch {
                writeStderr(io, "hz mcp-serve: invalid --port value\n");
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--host")) {
            flags.host_opt = nextFlagValue(io, args, &i, "hz mcp-serve: option '--host' requires a value\n") orelse return null;
            flags.host_set = true;
        } else if (std.mem.startsWith(u8, arg, "--host=")) {
            flags.host_opt = arg["--host=".len..];
            flags.host_set = true;
        } else if (std.mem.eql(u8, arg, "--token")) {
            flags.token_opt = nextFlagValue(io, args, &i, "hz mcp-serve: --token requires a secret value\n") orelse return null;
        } else if (std.mem.startsWith(u8, arg, "--token=")) {
            flags.token_opt = arg["--token=".len..];
        } else if (std.mem.eql(u8, arg, "--allow-unauthenticated")) {
            flags.allow_unauthenticated = true;
        } else if (std.mem.eql(u8, arg, "--engine-plugin") or std.mem.startsWith(u8, arg, "--engine-plugin=")) {
            const val = if (std.mem.eql(u8, arg, "--engine-plugin"))
                (nextFlagValue(io, args, &i, "hz mcp-serve: option '--engine-plugin' requires a value\n") orelse return null)
            else
                arg["--engine-plugin=".len..];
            if (val.len == 0) {
                writeStderr(io, "hz mcp-serve: option '--engine-plugin' requires a non-empty path\n");
                return null;
            }
            flags.defaults.engine_plugin = val;
        } else if (std.mem.eql(u8, arg, "--engine-config") or std.mem.startsWith(u8, arg, "--engine-config=")) {
            const val = if (std.mem.eql(u8, arg, "--engine-config"))
                (nextFlagValue(io, args, &i, "hz mcp-serve: option '--engine-config' requires a value\n") orelse return null)
            else
                arg["--engine-config=".len..];
            if (val.len == 0) {
                writeStderr(io, "hz mcp-serve: option '--engine-config' requires a non-empty JSON value\n");
                return null;
            }
            flags.defaults.engine_config = val;
        } else if (std.mem.eql(u8, arg, "--model")) {
            flags.defaults.model = nextFlagValue(io, args, &i, "hz mcp-serve: option '--model' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--provider")) {
            const val = nextFlagValue(io, args, &i, "hz mcp-serve: option '--provider' requires a value\n") orelse return null;
            if (!cli.isKnownProviderName(val)) {
                const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: unknown --provider value '{s}'\n", .{val});
                defer allocator.free(msg);
                writeStderr(io, msg);
                return null;
            }
            flags.defaults.provider = val;
        } else if (std.mem.eql(u8, arg, "--api-base")) {
            flags.defaults.api_base = nextFlagValue(io, args, &i, "hz mcp-serve: option '--api-base' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--effort")) {
            flags.defaults.effort = nextFlagValue(io, args, &i, "hz mcp-serve: option '--effort' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--shell-mode")) {
            flags.defaults.shell_mode = nextFlagValue(io, args, &i, "hz mcp-serve: option '--shell-mode' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--auth")) {
            const val = nextFlagValue(io, args, &i, "hz mcp-serve: option '--auth' requires a value\n") orelse return null;
            flags.defaults.auth_mode = cli.parseAuthModeValue(val) orelse {
                const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: invalid --auth value '{s}' (expected auto|chatgpt|grok|codex|claude|api_key|none)\n", .{val});
                defer allocator.free(msg);
                writeStderr(io, msg);
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--api-key-env")) {
            flags.defaults.api_key_env = nextFlagValue(io, args, &i, "hz mcp-serve: option '--api-key-env' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--no-stream")) {
            flags.defaults.stream = false;
        } else if (std.mem.eql(u8, arg, "--no-project-instructions")) {
            flags.defaults.no_project_instructions = true;
        } else {
            const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: unknown option '{s}'\n", .{arg});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return null;
        }
    }
    if (flags.defaults.engine_config != null and flags.defaults.engine_plugin == null) {
        writeStderr(io, "hz mcp-serve: --engine-config requires --engine-plugin\n");
        return null;
    }
    return flags;
}

pub fn cmdMcpServe(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    const flags = (try parseMcpServeFlags(allocator, io, args)) orelse return 2;
    if (flags.show_help) {
        printMcpServeUsage(io);
        return 0;
    }

    if (comptime !build_options.enable_net) {
        if (flags.http_spec != null or flags.port_opt != null or flags.host_set or flags.token_opt != null or flags.allow_unauthenticated) {
            writeStderr(io, "hz mcp-serve: HTTP transport is disabled in this build (-Dno-net=true); run without --http/--port for stdio mode\n");
            return 2;
        }
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    // Declare shared engine BEFORE `mcp` so LIFO defers cancel & join all background
    // `hz_start` worker threads before destroying the engine.
    var shared_engine_storage: ?native.engine_plugin.SharedEngine = null;
    defer if (shared_engine_storage) |*eng| eng.deinit();
    if (flags.defaults.engine_plugin) |ep_path| {
        shared_engine_storage = cli.loadSharedEngineOrReport(allocator, io, "hz mcp-serve", ep_path, flags.defaults.engine_config) orelse return 2;
    }

    var mcp = try McpServer.init(allocator, io, home, environ_map, flags.defaults);
    defer mcp.deinit();
    if (shared_engine_storage) |*eng| mcp.setSharedEngine(eng);

    if (comptime build_options.enable_net) {
        if (flags.http_spec != null or flags.port_opt != null) {
            return http_transport.runHttpMcpServe(allocator, io, &mcp, flags);
        }
    }
    return runStdioLoop(allocator, io, &mcp);
}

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

    {
        const reply = try mcp.handleJsonRpc("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
        try std.testing.expect(reply == null);
    }

    {
        const reply = (try mcp.handleJsonRpc("{\"jsonrpc\":\"2.0\",\"id\":\"p-1\",\"method\":\"ping\"}")).?;
        defer gpa.free(reply);
        var p = try json_util.parse(gpa, reply);
        defer p.deinit();
        try std.testing.expectEqualStrings("p-1", json_util.getString(p.value, "id").?);
        try std.testing.expectEqual(@as(usize, 0), p.value.object.get("result").?.object.count());
    }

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
                const prov_enum = json_util.getArray(props.get("provider").?, "enum").?;
                var has_chatgpt = false;
                var has_codex = false;
                var has_claude = false;
                var has_grok = false;
                var has_xai = false;
                for (prov_enum) |v| {
                    if (v == .string) {
                        if (std.mem.eql(u8, v.string, "chatgpt")) has_chatgpt = true;
                        if (std.mem.eql(u8, v.string, "codex")) has_codex = true;
                        if (std.mem.eql(u8, v.string, "claude")) has_claude = true;
                        if (std.mem.eql(u8, v.string, "grok")) has_grok = true;
                        if (std.mem.eql(u8, v.string, "xai")) has_xai = true;
                        try std.testing.expect(!std.mem.eql(u8, v.string, "claude-subscription"));
                    }
                }
                try std.testing.expect(has_chatgpt and has_codex and has_claude and has_grok and has_xai);
                const auth_enum = json_util.getArray(props.get("auth").?, "enum").?;
                var has_chatgpt_auth = false;
                var has_grok_auth = false;
                var has_codex_auth = false;
                var has_claude_auth = false;
                for (auth_enum) |v| {
                    if (v == .string) {
                        if (std.mem.eql(u8, v.string, "chatgpt")) has_chatgpt_auth = true;
                        if (std.mem.eql(u8, v.string, "grok")) has_grok_auth = true;
                        if (std.mem.eql(u8, v.string, "codex")) has_codex_auth = true;
                        if (std.mem.eql(u8, v.string, "claude")) has_claude_auth = true;
                    }
                }
                try std.testing.expect(has_chatgpt_auth and has_grok_auth and has_codex_auth and has_claude_auth);
                try std.testing.expectEqual(@as(usize, 1), req.len);
                try std.testing.expectEqualStrings("task", req[0].string);
                try std.testing.expect((try parseMcpServeFlags(gpa, std.testing.io, &.{ "--provider", "claude", "--auth", "claude" })) != null);
                try std.testing.expect((try parseMcpServeFlags(gpa, std.testing.io, &.{ "--provider", "codex", "--auth", "codex" })) != null);
            } else if (std.mem.eql(u8, ename, "hz_steer")) {
                try std.testing.expect(props.contains("job_id"));
                try std.testing.expect(props.contains("text"));
                try std.testing.expectEqual(@as(usize, 2), req.len);
            } else if (std.mem.eql(u8, ename, "hz_status")) {
                try std.testing.expect(props.contains("job_id"));
                try std.testing.expect(props.contains("include_events"));
                try std.testing.expectEqualStrings("boolean", json_util.getString(props.get("include_events").?, "type").?);
                try std.testing.expectEqual(@as(usize, 1), req.len);
                try std.testing.expectEqualStrings("job_id", req[0].string);
            } else {
                try std.testing.expect(props.contains("job_id"));
                try std.testing.expectEqual(@as(usize, 1), req.len);
                try std.testing.expectEqualStrings("job_id", req[0].string);
            }
        }
    }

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
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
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
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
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

    var wait_i: usize = 0;
    while (!mctx.started.load(.seq_cst) and wait_i < 200) : (wait_i += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(mctx.started.load(.seq_cst));
    io.sleep(.fromMilliseconds(30), .awake) catch {};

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
        try std.testing.expect(inner.value.object.get("recent_events") == null);
        const last_ev = inner.value.object.get("last_event").?;
        try std.testing.expect(last_ev == .object);
        try std.testing.expect(json_util.getString(last_ev, "event").?.len > 0);
        try std.testing.expect(json_util.getString(last_ev, "detail") != null);
    }

    const status_full_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":220,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_status\",\"arguments\":{{\"job_id\":\"{s}\",\"include_events\":true}}}}}}",
        .{job_id},
    );
    defer gpa.free(status_full_req);
    {
        const rep = (try mcp.handleJsonRpc(status_full_req)).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
        var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        defer inner.deinit();
        const last_ev = inner.value.object.get("last_event").?;
        try std.testing.expect(last_ev == .object);
        try std.testing.expect(json_util.getString(last_ev, "event").?.len > 0);
        try std.testing.expect(json_util.getString(last_ev, "detail") != null);
        const evs = json_util.getArray(inner.value, "recent_events").?;
        try std.testing.expect(evs.len > 0);
        const tail = evs[evs.len - 1];
        try std.testing.expectEqualStrings(json_util.getString(last_ev, "event").?, json_util.getString(tail, "event").?);
        try std.testing.expectEqualStrings(json_util.getString(last_ev, "detail").?, json_util.getString(tail, "detail").?);
    }

    const status_bad_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":221,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_status\",\"arguments\":{{\"job_id\":\"{s}\",\"include_events\":\"yes\"}}}}}}",
        .{job_id},
    );
    defer gpa.free(status_bad_req);
    {
        const rep = (try mcp.handleJsonRpc(status_bad_req)).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(true, json_util.getBool(res, "isError").?);
        const err_text = json_util.getString(json_util.getArray(res, "content").?[0], "text").?;
        try std.testing.expect(std.mem.indexOf(u8, err_text, "include_events") != null);
    }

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
    if (comptime !build_options.enable_net) return;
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

    const bind_addr = try http_transport.parseBindAddress("127.0.0.1:0");
    var http_srv = try http_transport.HttpMcpServer.init(gpa, io, &mcp, bind_addr);
    defer http_srv.deinit();

    const port_num = http_srv.port();
    var srv_thread = try std.Thread.spawn(.{}, http_transport.HttpMcpServer.serve, .{&http_srv});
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

    {
        var rep = try testHttpRequest(gpa, io, .GET, health_url, null, null);
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rep.status);
        try std.testing.expectEqualStrings("{\"ok\":true}", rep.body);
    }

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
        .steerable = false,
        .control = runner.RunControl.init(gpa, io),
        .status = .running,
        .summary = try gpa.dupe(u8, ""),
    };
    defer job.deinit();

    var s256: std.ArrayList(u8) = .empty;
    defer s256.deinit(gpa);
    try s256.appendNTimes(gpa, 'a', 254);
    try s256.appendSlice(gpa, "🚀日本語");
    job.appendEventLocked("log", 1, s256.items);
    try std.testing.expectEqual(@as(usize, 1), job.recent_events.items.len);
    const clipped_log = job.recent_events.items[0].detail;
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped_log));
    try std.testing.expectEqual(@as(usize, 254), clipped_log.len);

    var s255: std.ArrayList(u8) = .empty;
    defer s255.deinit(gpa);
    try s255.appendNTimes(gpa, 'b', 255);
    job.appendEventLocked("stream_text_delta", 1, s255.items);
    job.appendEventLocked("stream_text_delta", 1, s255.items);
    job.appendEventLocked("stream_text_delta", 1, "日本語🚀");
    const coalesced = job.recent_events.items[job.recent_events.items.len - 1].detail;
    try std.testing.expect(std.unicode.utf8ValidateSlice(coalesced));
    try std.testing.expectEqual(@as(usize, 510), coalesced.len);

    job.appendEventLocked("stream_reasoning_delta", 2, s255.items);
    job.appendEventLocked("stream_reasoning_delta", 2, s255.items[0..254]);
    job.appendEventLocked("stream_reasoning_delta", 2, "xy🚀");
    const coalesced2 = job.recent_events.items[job.recent_events.items.len - 1].detail;
    try std.testing.expect(std.unicode.utf8ValidateSlice(coalesced2));
    try std.testing.expectEqual(@as(usize, 511), coalesced2.len);
    try std.testing.expect(std.mem.endsWith(u8, coalesced2, "xy"));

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
    if (comptime !build_options.enable_net) return;
    try std.testing.expectEqualStrings("0.0.0.0", http_transport.resolveBindHost("0.0.0.0:8765", "127.0.0.1"));
    try std.testing.expectEqualStrings("::1", http_transport.resolveBindHost("[::1]:8765", "127.0.0.1"));
    try std.testing.expectEqualStrings("127.0.0.1", http_transport.resolveBindHost("localhost:8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("127.0.0.1", http_transport.resolveBindHost(":8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("127.0.0.1", http_transport.resolveBindHost("8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("0.0.0.0", http_transport.resolveBindHost(null, "0.0.0.0"));
    try std.testing.expectEqualStrings("::1", http_transport.resolveBindHost(null, "::1"));
    try std.testing.expectEqualStrings("127.0.0.1", http_transport.resolveBindHost(null, "localhost"));
}

test "mcp_serve single-parse handleJsonRpcDetailed detects initialize cleanly without substring false positives" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-init-det-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    const cases = [_]struct { body: []const u8, is_init: bool, expect_reply: bool }{
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}", .is_init = true, .expect_reply = true },
        .{ .body = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{}}]", .is_init = true, .expect_reply = true },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":{}}", .is_init = true, .expect_reply = false },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"unknown\",\"arguments\":{\"task\":\"explain \\\"initialize\\\" handshake\"}}}", .is_init = false, .expect_reply = true },
        .{ .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"method\":\"initialize\"}}", .is_init = false, .expect_reply = true },
        .{ .body = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"},{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{\"note\":\"initialize\"}}]", .is_init = false, .expect_reply = true },
        .{ .body = "\"initialize\"", .is_init = false, .expect_reply = true },
        .{ .body = "[\"initialize\"]", .is_init = false, .expect_reply = true },
        .{ .body = "", .is_init = false, .expect_reply = false },
        .{ .body = "{not json \"initialize\"", .is_init = false, .expect_reply = true },
    };

    for (cases) |c| {
        var out = try mcp.handleJsonRpcDetailed(c.body);
        defer out.deinit(gpa);
        try std.testing.expectEqual(c.is_init, out.is_initialize);
        try std.testing.expectEqual(c.expect_reply, out.reply != null);
    }
}

test "mcp_serve Streamable HTTP --token bearer auth enforces 401/200 and allows GET /health" {
    if (comptime !build_options.enable_net) return;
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

    const bind_addr = try http_transport.parseBindAddress("127.0.0.1:0");
    var http_srv = try http_transport.HttpMcpServer.initWithToken(gpa, io, &mcp, bind_addr, "mcp-top-secret");
    defer http_srv.deinit();

    const port_num = http_srv.port();
    var srv_thread = try std.Thread.spawn(.{}, http_transport.HttpMcpServer.serve, .{&http_srv});
    defer {
        http_srv.shutdown();
        srv_thread.join();
    }

    const health_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/health", .{port_num});
    defer gpa.free(health_url);
    const mcp_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{port_num});
    defer gpa.free(mcp_url);

    {
        var rep = try testHttpRequestWithAuth(gpa, io, .GET, health_url, null, null, null);
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rep.status);
    }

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
    if (comptime !build_options.enable_net) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(!http_transport.requiresTokenForHttpBind("127.0.0.1", null, false));
    try std.testing.expect(!http_transport.requiresTokenForHttpBind("localhost", null, false));
    try std.testing.expect(!http_transport.requiresTokenForHttpBind("::1", null, false));

    try std.testing.expect(http_transport.requiresTokenForHttpBind("0.0.0.0", null, false));
    try std.testing.expect(http_transport.requiresTokenForHttpBind("0.0.0.0", "", false));
    try std.testing.expect(http_transport.requiresTokenForHttpBind("::", null, false));
    try std.testing.expect(http_transport.requiresTokenForHttpBind("10.0.0.5", null, false));

    try std.testing.expect(!http_transport.requiresTokenForHttpBind("0.0.0.0", "secret", false));
    try std.testing.expect(!http_transport.requiresTokenForHttpBind("0.0.0.0", null, true));

    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--http", "0.0.0.0:0" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--host", "0.0.0.0", "--port", "0" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--http", "0.0.0.0:0", "--token", "" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--token"}));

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

    const bind_addr = try http_transport.parseBindAddress("127.0.0.1:0");
    var http_srv = try http_transport.HttpMcpServer.init(gpa, io, &mcp, bind_addr);
    defer http_srv.deinit();
    http_srv.max_concurrent_conns = 1;

    const port_num = http_srv.port();
    var srv_thread = try std.Thread.spawn(.{}, http_transport.HttpMcpServer.serve, .{&http_srv});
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

    const empty_reply = (try mcp.handleJsonRpc("{}")).?;
    defer gpa.free(empty_reply);
    var ep = try json_util.parse(gpa, empty_reply);
    defer ep.deinit();
    try std.testing.expectEqual(Value.null, ep.value.object.get("id").?);
    try std.testing.expectEqual(@as(i64, ERR_INVALID_REQUEST), json_util.getInt(ep.value.object.get("error").?, "code").?);

    if (comptime build_options.enable_net) {
        try std.testing.expectEqualStrings("::1", http_transport.resolveBindHost(null, "[::1]"));
    }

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
    try std.testing.expectError(error.ServerShuttingDown, mgr.runSync(.{ .task = "rejected during shutdown" }));
    try std.testing.expectError(error.ServerShuttingDown, mgr.startJob(.{
        .task = "rejected during shutdown",
        .cwd = home,
    }));
    try std.testing.expectEqual(@as(usize, 0), mgr.jobs.count());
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
            .steerable = false,
            .control = runner.RunControl.init(gpa, io),
            .status = .done,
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

    mgr.reapFinishedJobThreads();
    try std.testing.expect(mgr.jobs.get("job-1").?.worker == null);

    const pinned = (try mgr.acquireJob("job-2")).?;
    var pinned_held = true;
    defer if (pinned_held) mgr.releaseJob(pinned);

    mgr.reapAndEvictFinishedJobs();
    try std.testing.expect(mgr.jobs.get("job-2") != null);
    try std.testing.expect(mgr.jobs.get("job-3") == null);
    try std.testing.expect(mgr.jobs.get("job-4") != null);
    try std.testing.expect(mgr.jobs.get("job-1") != null);

    mgr.releaseJob(pinned);
    pinned_held = false;
    mgr.reapAndEvictFinishedJobs();
    try std.testing.expectEqual(@as(usize, 2), mgr.jobs.count());
    try std.testing.expect(mgr.jobs.get("job-2") == null);
    try std.testing.expect(mgr.jobs.get("job-4") != null);
    try std.testing.expect(mgr.jobs.get("job-1") != null);
}

test "mcp_serve: tools/list exposes runtime overrides and resumed sessions forward TurnOverrides" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-schema-ovr-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{
        .model = "default-local",
        .effort = "high",
        .shell_mode = "fast",
        .stream = false,
    });
    defer mcp.deinit();

    const list_reply = (try mcp.handleJsonRpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}")).?;
    defer gpa.free(list_reply);
    var parsed_list = try json_util.parse(gpa, list_reply);
    defer parsed_list.deinit();

    const tools = parsed_list.value.object.get("result").?.object.get("tools").?.array.items;
    const expected_props = [_][]const u8{
        "speed",
        "service_tier",
        "persist_mode",
        "ws_mode",
        "parallel_tools",
        "max_output_tokens",
        "max_turns",
        "max_cost",
        "bash_timeout_s",
        "compaction",
    };
    for (tools[0..2]) |tool| {
        const props = tool.object.get("inputSchema").?.object.get("properties").?.object;
        for (expected_props) |key| {
            try std.testing.expect(props.get(key) != null);
        }
    }

    var prep_new = try mcp.jobs.prepareSession(.{
        .task = "initial task",
        .cwd = "/tmp",
    }, false);
    defer prep_new.deinit(gpa);

    var raw_resume = try json_util.parse(
        gpa,
        "{\"task\":\"follow-up\",\"model\":\"gpt-6.2-astra\",\"effort\":\"medium\",\"max_output_tokens\":2048,\"stream\":true,\"speed\":\"fast\",\"service_tier\":\"priority\",\"shell_mode\":\"persistent\",\"ws_mode\":\"off\",\"persist_mode\":\"ephemeral\",\"parallel_tools\":4,\"max_turns\":7,\"max_cost\":1.25,\"bash_timeout_s\":45,\"compaction\":\"mask_only\",\"compaction_threshold\":32000}",
    );
    defer raw_resume.deinit();

    var prep_resumed = try mcp.jobs.prepareSession(.{
        .task = "follow-up",
        .session_id = prep_new.session_id,
        .raw_args = raw_resume.value,
    }, true);
    defer prep_resumed.deinit(gpa);

    try std.testing.expect(prep_resumed.interactive);
    try std.testing.expectEqualStrings("gpt-6.2-astra", prep_resumed.turn_overrides.model.?);
    try std.testing.expectEqualStrings("medium", prep_resumed.turn_overrides.effort.?);
    try std.testing.expectEqualStrings("fast", prep_resumed.turn_overrides.speed.?);
    try std.testing.expectEqualStrings("priority", prep_resumed.turn_overrides.service_tier.?);
    try std.testing.expectEqual(core.prompt.ShellMode.persistent, prep_resumed.turn_overrides.shell_mode.?);
    try std.testing.expectEqual(harness.WsMode.off, prep_resumed.turn_overrides.ws_mode.?);
    try std.testing.expectEqual(store.PersistMode.ephemeral, prep_resumed.turn_overrides.persist_mode.?);
    try std.testing.expectEqual(@as(u8, 4), prep_resumed.turn_overrides.parallel_tools.?);
    try std.testing.expectEqual(@as(?u64, 7), prep_resumed.turn_overrides.max_turns);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), prep_resumed.turn_overrides.max_cost_usd.?, 1e-9);
    try std.testing.expectEqual(@as(?u32, 45), prep_resumed.turn_overrides.bash_timeout_s);
    try std.testing.expectEqual(@as(?core.compaction.CompactionMode, .mask_only), prep_resumed.turn_overrides.compaction_mode);
    try std.testing.expectEqual(@as(?u64, 32000), prep_resumed.turn_overrides.compaction_threshold);

    var run_opts: runner.RunOptions = .{
        .session_dir = prep_resumed.session_dir,
        .home_dir = home,
    };
    prep_resumed.turn_overrides.applyToRunOptions(&run_opts);
    try std.testing.expectEqual(@as(?u64, 2048), run_opts.max_output_tokens_override);
    try std.testing.expectEqual(@as(?bool, true), run_opts.stream_override);
    try std.testing.expectEqual(@as(?u64, 7), run_opts.max_turns_override);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), run_opts.max_cost_override.?, 1e-9);
    try std.testing.expectEqual(@as(?u32, 45), run_opts.bash_timeout_override);
    try std.testing.expectEqual(@as(?core.compaction.CompactionMode, .mask_only), run_opts.compaction_mode_override);
    try std.testing.expectEqual(@as(?u64, 32000), run_opts.compaction_threshold_override);

    var prep_fallback = try mcp.jobs.prepareSession(.{
        .task = "fallback defaults",
        .session_id = prep_new.session_id,
    }, true);
    defer prep_fallback.deinit(gpa);
    try std.testing.expectEqualStrings("default-local", prep_fallback.turn_overrides.model.?);
    try std.testing.expectEqualStrings("high", prep_fallback.turn_overrides.effort.?);
    try std.testing.expectEqual(core.prompt.ShellMode.fast, prep_fallback.turn_overrides.shell_mode.?);
    try std.testing.expectEqual(@as(?bool, false), prep_fallback.turn_overrides.stream);
    try std.testing.expect(prep_fallback.turn_overrides.max_output_tokens == null);
}

test "mcp_serve WarmPool enforces exclusive leases, LRU eviction, and TTL expiry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var pool = WarmPool.init(gpa, io, null);
    defer pool.deinit();
    pool.max_entries = 2;
    pool.idle_ttl_ms = 60_000;

    const w1 = (try pool.acquire("s1", "/tmp/s1")).?;
    try std.testing.expectError(error.SessionBusy, pool.acquire("s1", "/tmp/s1"));
    try std.testing.expectEqual(@as(usize, 1), pool.count());

    try std.testing.expect(try pool.acquire("s2", "/tmp/s2") != null);
    try std.testing.expect(try pool.acquire("s3", "/tmp/s3") == null);
    try std.testing.expectError(error.SessionBusy, pool.acquire("s3", "/tmp/s3"));
    pool.release("s3");
    try std.testing.expectEqual(@as(usize, 2), pool.count());

    pool.release("s1");
    try std.testing.expectEqual(w1, (try pool.acquire("s1", "/tmp/s1")).?);
    pool.release("s2");
    try std.testing.expect(try pool.acquire("s3", "/tmp/s3") != null);
    try std.testing.expectEqual(@as(usize, 2), pool.count());
    pool.release("s1");
    pool.release("s3");

    // Between detaching a victim and returning from session_end, even a cold resume is unsafe.
    pool.entries.items[0].state = .evicting;
    const victim = pool.entries.items[0];
    try std.testing.expectError(error.SessionBusy, pool.acquire(victim.session_id, victim.warm.?.session_dir));
    pool.finishEviction(victim);

    // Expire all idle entries with ttl=0.
    pool.idle_ttl_ms = 0;
    pool.evictExpired();
    try std.testing.expectEqual(@as(usize, 0), pool.count());
}

test "mcp_serve unauthenticated HTTP rejects non-loopback Host and Origin with 403 forbidden_origin" {
    if (comptime !build_options.enable_net) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-csrf-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    const bind_addr = try http_transport.parseBindAddress("127.0.0.1:0");
    var http_srv = try http_transport.HttpMcpServer.init(gpa, io, &mcp, bind_addr);
    defer http_srv.deinit();

    const port_num = http_srv.port();
    var srv_thread = try std.Thread.spawn(.{}, http_transport.HttpMcpServer.serve, .{&http_srv});
    defer {
        http_srv.shutdown();
        srv_thread.join();
    }

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(port_num) };
    const RawHttp = struct {
        fn send(alloc: Allocator, io_: Io, a: Io.net.IpAddress, raw_req: []const u8) ![]u8 {
            const conn = try a.connect(io_, .{ .mode = .stream });
            defer conn.close(io_);
            var dl = native.net_util.DeadlineIo.init(io_, 5_000);
            try http_server.writeAllStream(io_, conn, raw_req);
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(alloc);
            var tmp: [1024]u8 = undefined;
            while (true) {
                var slices = [_][]u8{&tmp};
                const n = conn.read(dl.io(), &slices) catch break;
                if (n == 0) break;
                try buf.appendSlice(alloc, tmp[0..n]);
            }
            return buf.toOwnedSlice(alloc);
        }
    };

    const ping_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}";

    // 1. DNS-rebinding Host: evil.com rejected with 403.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: evil.com:8765\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ ping_body.len, ping_body },
        );
        defer gpa.free(req);
        const resp = try RawHttp.send(gpa, io, addr, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 403 "));
        try std.testing.expect(std.mem.indexOf(u8, resp, "{\"error\":\"forbidden_origin\"}") != null);
    }

    // 2. Cross-origin Origin: https://evil.com rejected with 403.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: https://evil.com\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ port_num, ping_body.len, ping_body },
        );
        defer gpa.free(req);
        const resp = try RawHttp.send(gpa, io, addr, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 403 "));
        try std.testing.expect(std.mem.indexOf(u8, resp, "{\"error\":\"forbidden_origin\"}") != null);
    }

    // 3. Normal loopback POST without Origin succeeds with 200.
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ port_num, ping_body.len, ping_body },
        );
        defer gpa.free(req);
        const resp = try RawHttp.send(gpa, io, addr, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 "));
        try std.testing.expect(std.mem.indexOf(u8, resp, "\"result\":{}") != null);
    }
}

test "mcp_serve hz_status reports live non-zero usage while async job is still running" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-live-usage-{s}", .{&rh});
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

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var mock_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer mock_srv.deinit(io);
    const mock_port = mock_srv.socket.address.getPort();

    const TwoTurnMock = struct {
        alloc: Allocator,
        srv: *Io.net.Server,
        io: Io,
        turn2_started: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This()) void {
            // Turn 1: return a bash tool call with concrete token usage (including cached + reasoning tokens).
            {
                const conn = ctx.srv.accept(ctx.io) catch return;
                defer conn.close(ctx.io);
                testDrainHttpRequest(ctx.alloc, ctx.io, conn);

                const sse1 =
                    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_live_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo live_ok\\\"}\"}}\n\n" ++
                    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_live_1\",\"status\":\"completed\",\"model\":\"gpt-6.1-sol\",\"output\":[],\"usage\":{\"input_tokens\":1200,\"input_tokens_details\":{\"cached_tokens\":300},\"output_tokens\":80,\"output_tokens_details\":{\"reasoning_tokens\":25}}}}\n\n";
                var resp_buf: [4096]u8 = undefined;
                const http1 = std.fmt.bufPrint(
                    &resp_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                    .{ sse1.len, sse1 },
                ) catch return;
                http_server.writeAllStream(ctx.io, conn, http1) catch return;
            }

            // Turn 2: stream a partial delta and hold open so the job stays `running` while hz_status is polled.
            {
                const conn = ctx.srv.accept(ctx.io) catch return;
                defer conn.close(ctx.io);
                testDrainHttpRequest(ctx.alloc, ctx.io, conn);

                const chunk =
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n" ++
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Still working...\"}\n\n";
                http_server.writeAllStream(ctx.io, conn, chunk) catch return;
                ctx.turn2_started.store(true, .seq_cst);

                var ticks: usize = 0;
                while (!ctx.release.load(.seq_cst) and ticks < 250) : (ticks += 1) {
                    ctx.io.sleep(.fromMilliseconds(20), .awake) catch break;
                }
            }
        }
    };

    var mctx = TwoTurnMock{ .alloc = gpa, .srv = &mock_srv, .io = io };
    var mock_thread = try std.Thread.spawn(.{}, TwoTurnMock.run, .{&mctx});
    defer {
        mctx.release.store(true, .seq_cst);
        http_server.pokeTcpListener(io, mock_srv.socket.address);
        mock_thread.join();
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    const start_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":30,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_start\",\"arguments\":{{\"task\":\"check live usage\",\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6.1-sol\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"shell_mode\":\"fast\",\"no_project_instructions\":true}}}}}}",
        .{ workdir, mock_port },
    );
    defer gpa.free(start_req);

    const start_rep = (try mcp.handleJsonRpc(start_req)).?;
    defer gpa.free(start_rep);
    var sp = try json_util.parse(gpa, start_rep);
    defer sp.deinit();
    const stext = json_util.getString(json_util.getArray(sp.value.object.get("result").?, "content").?[0], "text").?;
    var sdata = try json_util.parse(gpa, stext);
    defer sdata.deinit();
    const job_id = try gpa.dupe(u8, json_util.getString(sdata.value, "job_id").?);
    defer gpa.free(job_id);

    var waited: usize = 0;
    while (!mctx.turn2_started.load(.seq_cst) and waited < 400) : (waited += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(mctx.turn2_started.load(.seq_cst));
    io.sleep(.fromMilliseconds(20), .awake) catch {};

    const status_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_status\",\"arguments\":{{\"job_id\":\"{s}\"}}}}}}",
        .{job_id},
    );
    defer gpa.free(status_req);

    const status_rep = (try mcp.handleJsonRpc(status_req)).?;
    defer gpa.free(status_rep);
    var stp = try json_util.parse(gpa, status_rep);
    defer stp.deinit();
    const res = stp.value.object.get("result").?;
    try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
    var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
    defer inner.deinit();

    try std.testing.expectEqualStrings("running", json_util.getString(inner.value, "status").?);
    try std.testing.expectEqual(false, json_util.getBool(inner.value, "done").?);

    const usage = inner.value.object.get("usage").?;
    try std.testing.expectEqual(@as(i64, 1), json_util.getInt(usage, "model_calls").?);
    try std.testing.expectEqual(@as(i64, 1200), json_util.getInt(usage, "input_tokens").?);
    try std.testing.expectEqual(@as(i64, 300), json_util.getInt(usage, "cached_tokens").?);
    try std.testing.expectEqual(@as(i64, 80), json_util.getInt(usage, "output_tokens").?);
    try std.testing.expectEqual(@as(i64, 25), json_util.getInt(usage, "reasoning_tokens").?);
    try std.testing.expect(usage.object.get("cost_usd").? == .null);

    // Cleanly cancel the stalled turn 2 before teardown.
    const cancel_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":32,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_cancel\",\"arguments\":{{\"job_id\":\"{s}\"}}}}}}",
        .{job_id},
    );
    defer gpa.free(cancel_req);
    const cancel_rep = (try mcp.handleJsonRpc(cancel_req)).?;
    defer gpa.free(cancel_rep);
    mctx.release.store(true, .seq_cst);
}

test "mcp_serve B2: resuming existing session rejects cross-provider switches and unknown providers while allowing same/omitted provider" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-b2-test-{s}", .{&rh});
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
                "Initial ok.",
                "Wire same ok.",
                "Preset same ok.",
                "Omitted same ok.",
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
                        "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"resp_b2_{d}\",\"status\":\"completed\",\"model\":\"gpt-6.1-sol\",\"output\":[{{\"type\":\"message\",\"role\":\"assistant\",\"id\":\"msg_b2_{d}\",\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\"}}]}}],\"usage\":{{\"input_tokens\":50,\"output_tokens\":10}}}}}}\n\n",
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

    // Server defaults to a DIFFERENT provider ("anthropic") to verify omitted per-call
    // `provider` on resumed sessions does NOT trigger a false ProviderSwitchNotSupported.
    var mcp = try McpServer.init(gpa, io, home, null, .{ .provider = "anthropic" });
    defer mcp.deinit();

    // 1. Create an `openai-responses` session.
    const req1 = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_run\",\"arguments\":{{\"task\":\"init\",\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6.1-sol\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\",\"shell_mode\":\"fast\",\"no_project_instructions\":true}}}}}}",
        .{ workdir, mock_port },
    );
    defer gpa.free(req1);
    const rep1 = (try mcp.handleJsonRpc(req1)).?;
    defer gpa.free(rep1);
    var p1 = try json_util.parse(gpa, rep1);
    defer p1.deinit();
    const res1 = p1.value.object.get("result").?;
    try std.testing.expectEqual(false, json_util.getBool(res1, "isError").?);
    var inner1 = try json_util.parse(gpa, json_util.getString(json_util.getArray(res1, "content").?[0], "text").?);
    defer inner1.deinit();
    const sid = try gpa.dupe(u8, json_util.getString(inner1.value, "session_id").?);
    defer gpa.free(sid);

    // Create a second session persisted with `anthropic` to test preset `"cerebras"` vs `"anthropic"`.
    const ant_sdir = try store.createSessionDir(
        gpa,
        io,
        home,
        workdir,
        false,
        "{\"provider\":\"anthropic\",\"model\":\"claude-opus-5-5\",\"auth\":\"none\"}\n",
    );
    defer gpa.free(ant_sdir);
    const ant_sid = std.fs.path.basename(std.mem.trimEnd(u8, ant_sdir, "/"));

    // 2. Cross-provider switches (wire name, preset name, and cerebras vs anthropic) fail closed.
    const fail_cases = [_]struct { sid: []const u8, prov: []const u8, expect_substr: []const u8 }{
        .{ .sid = sid, .prov = "anthropic", .expect_substr = "cannot switch provider on an existing session" },
        .{ .sid = sid, .prov = "cerebras", .expect_substr = "cannot switch provider on an existing session" },
        .{ .sid = ant_sid, .prov = "cerebras", .expect_substr = "cannot switch provider on an existing session" },
        .{ .sid = sid, .prov = "not-a-provider", .expect_substr = "unknown provider" },
    };
    for (fail_cases, 2..) |fc, id_num| {
        const req = try std.fmt.allocPrint(
            gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_run\",\"arguments\":{{\"task\":\"follow-up\",\"session_id\":\"{s}\",\"provider\":\"{s}\"}}}}}}",
            .{ id_num, fc.sid, fc.prov },
        );
        defer gpa.free(req);
        const rep = (try mcp.handleJsonRpc(req)).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(true, json_util.getBool(res, "isError").?);
        const err_text = json_util.getString(json_util.getArray(res, "content").?[0], "text").?;
        try std.testing.expect(std.mem.indexOf(u8, err_text, fc.expect_substr) != null);
    }

    // 3. Async `hz_start` with cross-provider override also forwards `provider_override` and fails closed.
    {
        const start_req = try std.fmt.allocPrint(
            gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_start\",\"arguments\":{{\"task\":\"async switch\",\"session_id\":\"{s}\",\"provider\":\"anthropic\"}}}}}}",
            .{sid},
        );
        defer gpa.free(start_req);
        const start_rep = (try mcp.handleJsonRpc(start_req)).?;
        defer gpa.free(start_rep);
        var sp = try json_util.parse(gpa, start_rep);
        defer sp.deinit();
        var sdata = try json_util.parse(gpa, json_util.getString(json_util.getArray(sp.value.object.get("result").?, "content").?[0], "text").?);
        defer sdata.deinit();
        const job_id = try gpa.dupe(u8, json_util.getString(sdata.value, "job_id").?);
        defer gpa.free(job_id);

        const status_req = try std.fmt.allocPrint(
            gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_status\",\"arguments\":{{\"job_id\":\"{s}\"}}}}}}",
            .{job_id},
        );
        defer gpa.free(status_req);
        var saw_err = false;
        for (0..200) |_| {
            const rep = (try mcp.handleJsonRpc(status_req)).?;
            defer gpa.free(rep);
            var p = try json_util.parse(gpa, rep);
            defer p.deinit();
            var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(p.value.object.get("result").?, "content").?[0], "text").?);
            defer inner.deinit();
            if (json_util.getBool(inner.value, "done").?) {
                try std.testing.expectEqualStrings("error", json_util.getString(inner.value, "status").?);
                try std.testing.expect(std.mem.indexOf(u8, json_util.getString(inner.value, "summary").?, "ProviderSwitchNotSupported") != null);
                saw_err = true;
                break;
            }
            io.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        try std.testing.expect(saw_err);
    }

    // 4. Same provider (wire name, matching preset "openai" with explicit mock endpoint, and omitted provider) all succeed.
    const preset_extra = try std.fmt.allocPrint(
        gpa,
        ",\"provider\":\"openai\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\"",
        .{mock_port},
    );
    defer gpa.free(preset_extra);
    const ok_cases = [_]struct { extra: []const u8, expect_summary: []const u8 }{
        .{ .extra = ",\"provider\":\"openai-responses\"", .expect_summary = "Wire same ok." },
        .{ .extra = preset_extra, .expect_summary = "Preset same ok." },
        .{ .extra = "", .expect_summary = "Omitted same ok." },
    };
    for (ok_cases, 20..) |oc, id_num| {
        const req = try std.fmt.allocPrint(
            gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"hz_run\",\"arguments\":{{\"task\":\"continue\",\"session_id\":\"{s}\"{s}}}}}}}",
            .{ id_num, sid, oc.extra },
        );
        defer gpa.free(req);
        const rep = (try mcp.handleJsonRpc(req)).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
        var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        defer inner.deinit();
        try std.testing.expectEqualStrings("replied", json_util.getString(inner.value, "status").?);
        try std.testing.expectEqualStrings(oc.expect_summary, json_util.getString(inner.value, "summary").?);
    }

    try std.testing.expectEqual(@as(u32, 4), mctx.requests_served.load(.seq_cst));
}

test "mcp_serve hz_status compact default returns last_event (or null) and omits recent_events unless include_events=true" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-status-compact-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    const job = try gpa.create(AsyncJob);
    job.* = .{
        .allocator = gpa,
        .io = io,
        .job_id = try gpa.dupe(u8, "job-compact"),
        .session_id = try gpa.dupe(u8, "sess-compact"),
        .session_dir = try gpa.dupe(u8, home),
        .home_dir = try gpa.dupe(u8, home),
        .environ_map = null,
        .message = null,
        .interactive = false,
        .steerable = false,
        .control = runner.RunControl.init(gpa, io),
        .status = .running,
        .summary = try gpa.dupe(u8, ""),
    };
    try mcp.jobs.jobs.put(try gpa.dupe(u8, "job-compact"), job);

    // 1. Empty recent_events: default emits explicit `"last_event":null` and omits `recent_events`.
    {
        const rep = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_status\",\"arguments\":{\"job_id\":\"job-compact\"}}}",
        )).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
        var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        defer inner.deinit();
        try std.testing.expectEqual(Value.null, inner.value.object.get("last_event").?);
        try std.testing.expect(inner.value.object.get("recent_events") == null);
    }

    // 2. Empty recent_events with include_events=true: emits `"last_event":null` and `"recent_events":[]`.
    {
        const rep = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_status\",\"arguments\":{\"job_id\":\"job-compact\",\"include_events\":true}}}",
        )).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
        var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        defer inner.deinit();
        try std.testing.expectEqual(Value.null, inner.value.object.get("last_event").?);
        try std.testing.expectEqual(@as(usize, 0), json_util.getArray(inner.value, "recent_events").?.len);
    }

    // Populate multiple events.
    job.state_mutex.lockUncancelable(io);
    job.appendEventLocked("model_call", 1, "turn 1");
    job.appendEventLocked("tool_start", 1, "bash {\"command\":\"zig test\"}");
    job.state_mutex.unlock(io);

    // 3. Direct snapshot check: include_events=false skips cloning recent_events.
    {
        var snap = (try mcp.jobs.getStatus(gpa, "job-compact", false)).?;
        defer snap.deinit(gpa);
        try std.testing.expect(snap.recent_events == null);
        try std.testing.expectEqualStrings("tool_start", snap.last_event.?.event);
        try std.testing.expectEqualStrings("bash {\"command\":\"zig test\"}", snap.last_event.?.detail);
    }

    // 4. Default hz_status returns latest event in last_event and omits recent_events.
    {
        const rep = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_status\",\"arguments\":{\"job_id\":\"job-compact\"}}}",
        )).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
        var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        defer inner.deinit();
        try std.testing.expect(inner.value.object.get("recent_events") == null);
        const last_ev = inner.value.object.get("last_event").?;
        try std.testing.expectEqualStrings("tool_start", json_util.getString(last_ev, "event").?);
        try std.testing.expectEqualStrings("bash {\"command\":\"zig test\"}", json_util.getString(last_ev, "detail").?);
    }

    // 5. Explicit include_events=true returns both last_event and full recent_events array.
    {
        const rep = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_status\",\"arguments\":{\"job_id\":\"job-compact\",\"include_events\":true}}}",
        )).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
        var inner = try json_util.parse(gpa, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        defer inner.deinit();
        const last_ev = inner.value.object.get("last_event").?;
        try std.testing.expectEqualStrings("tool_start", json_util.getString(last_ev, "event").?);
        const evs = json_util.getArray(inner.value, "recent_events").?;
        try std.testing.expectEqual(@as(usize, 2), evs.len);
        try std.testing.expectEqualStrings("model_call", json_util.getString(evs[0], "event").?);
        try std.testing.expectEqualStrings("tool_start", json_util.getString(evs[1], "event").?);
    }

    // 6. Non-boolean include_events returns a clean tool error.
    {
        const rep = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_status\",\"arguments\":{\"job_id\":\"job-compact\",\"include_events\":123}}}",
        )).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        try std.testing.expectEqual(true, json_util.getBool(res, "isError").?);
    }
}

test "mcp_serve parseMcpServeFlags handles --engine-plugin/--engine-config, validation, and -Dno-net HTTP rejection" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Space-separated --engine-plugin and --engine-config populate default CliOverrides.
    {
        const f = (try parseMcpServeFlags(gpa, io, &.{
            "--engine-plugin",
            "/opt/libqwengine_hz.so",
            "--engine-config",
            "{\"gpu\":0}",
            "--model",
            "qwen3-local",
        })).?;
        try std.testing.expectEqualStrings("/opt/libqwengine_hz.so", f.defaults.engine_plugin.?);
        try std.testing.expectEqualStrings("{\"gpu\":0}", f.defaults.engine_config.?);
        try std.testing.expectEqualStrings("qwen3-local", f.defaults.model.?);
    }

    // 2. Equals-separated --engine-plugin= and --engine-config= forms work identically.
    {
        const f = (try parseMcpServeFlags(gpa, io, &.{
            "--engine-plugin=/opt/libqwengine_hz.dylib",
            "--engine-config={\"threads\":8}",
        })).?;
        try std.testing.expectEqualStrings("/opt/libqwengine_hz.dylib", f.defaults.engine_plugin.?);
        try std.testing.expectEqualStrings("{\"threads\":8}", f.defaults.engine_config.?);
    }

    // 3. --engine-config without --engine-plugin is rejected with exit 2; --help still succeeds.
    try std.testing.expect((try parseMcpServeFlags(gpa, io, &.{ "--engine-config", "{}" })) == null);
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--engine-config", "{}" }));
    {
        const f_help = (try parseMcpServeFlags(gpa, io, &.{ "--engine-config", "{}", "--help" })).?;
        try std.testing.expect(f_help.show_help);
    }

    // 4. Missing or empty --engine-plugin / --engine-config values fail with exit 2.
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--engine-plugin"}));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--engine-plugin", "" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--engine-plugin="}));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--engine-config"}));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--engine-plugin", "/tmp/p.so", "--engine-config", "" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--engine-plugin", "/tmp/p.so", "--engine-config=" }));

    // 5. Missing engine plugin shared library fails cleanly at startup with exit 2.
    try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--engine-plugin", "/nonexistent/libqwengine_hz.so" }));

    // 6. Under -Dno-net=true, any HTTP transport flag fails cleanly with exit 2.
    if (comptime !build_options.enable_net) {
        try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--http", "127.0.0.1:8765" }));
        try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--port", "8765" }));
        try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--host", "127.0.0.1" }));
        try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{ "--token", "secret" }));
        try std.testing.expectEqual(@as(u8, 2), try cmdMcpServe(gpa, io, null, &.{"--allow-unauthenticated"}));
    }
}

test "mcp_serve hz_status emits null before usage and for unmetered models, numeric cost when known" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-cost-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var mcp = try McpServer.init(gpa, io, home, null, .{});
    defer mcp.deinit();

    const job = try gpa.create(AsyncJob);
    job.* = .{
        .allocator = gpa,
        .io = io,
        .job_id = try gpa.dupe(u8, "job-cost"),
        .session_id = try gpa.dupe(u8, "sess-cost"),
        .session_dir = try gpa.dupe(u8, home),
        .home_dir = try gpa.dupe(u8, home),
        .environ_map = null,
        .message = null,
        .interactive = false,
        .steerable = false,
        .control = runner.RunControl.init(gpa, io),
        .status = .done,
        .done = true,
        .summary = try gpa.dupe(u8, "ok"),
    };
    try mcp.jobs.jobs.put(try gpa.dupe(u8, "job-cost"), job);

    {
        const rep = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_status\",\"arguments\":{\"job_id\":\"job-cost\"}}}",
        )).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        const payload_text = json_util.getString(json_util.getArray(res, "content").?[0], "text").?;
        try std.testing.expect(std.mem.indexOf(u8, payload_text, "\"cost_usd\":null") != null);
        var inner = try json_util.parse(gpa, payload_text);
        defer inner.deinit();
        const usage = inner.value.object.get("usage").?;
        try std.testing.expectEqual(Value.null, usage.object.get("cost_usd").?);
    }

    {
        const unmetered_meta: core.meter.Meta = .{
            .turn = 1,
            .model_calls = 1,
            .input_tokens = 250,
            .output_tokens = 60,
            .cost = .unknown,
        };
        job.state_mutex.lockUncancelable(io);
        job.applyMetaLocked(&unmetered_meta);
        job.state_mutex.unlock(io);

        const rep = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_status\",\"arguments\":{\"job_id\":\"job-cost\"}}}",
        )).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        const payload_text = json_util.getString(json_util.getArray(res, "content").?[0], "text").?;
        try std.testing.expect(std.mem.indexOf(u8, payload_text, "\"cost_usd\":null") != null);
        var inner = try json_util.parse(gpa, payload_text);
        defer inner.deinit();
        const usage = inner.value.object.get("usage").?;
        try std.testing.expectEqual(Value.null, usage.object.get("cost_usd").?);
    }

    {
        const metered_meta: core.meter.Meta = .{
            .turn = 2,
            .model_calls = 2,
            .input_tokens = 500,
            .output_tokens = 120,
            .cost = .{ .known = 0.07 },
        };
        job.state_mutex.lockUncancelable(io);
        job.applyMetaLocked(&metered_meta);
        job.state_mutex.unlock(io);

        const rep = (try mcp.handleJsonRpc(
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"hz_status\",\"arguments\":{\"job_id\":\"job-cost\"}}}",
        )).?;
        defer gpa.free(rep);
        var p = try json_util.parse(gpa, rep);
        defer p.deinit();
        const res = p.value.object.get("result").?;
        const payload_text = json_util.getString(json_util.getArray(res, "content").?[0], "text").?;
        var inner = try json_util.parse(gpa, payload_text);
        defer inner.deinit();
        const usage = inner.value.object.get("usage").?;
        try std.testing.expectApproxEqAbs(@as(f64, 0.07), json_util.getFloat(usage, "cost_usd").?, 1e-9);
    }
}

test "mcp_serve net-free hz_run, hz_start, and hz_cancel via SharedEngine" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const ep = native.engine_plugin;
    const provider = comptime core.providers.mod.defaultEnabledProvider();
    const Fake = struct {
        io: Io,
        block: bool = false,
        entered: Io.Event = .unset,
        cancelled: Io.Event = .unset,
        request_id: u64 = 0,
        cancelled_id: u64 = 0,
        max_tokens: u32 = 0,
        ended: usize = 0,
        session_hash: [32]u8 = @splat(0),

        fn abiVersion() callconv(.c) u32 {
            return 2;
        }
        fn version() callconv(.c) [*:0]const u8 {
            return "in-process-test";
        }
        fn create(_: [*]const u8, _: usize) callconv(.c) ?ep.HzEngineHandle {
            return null;
        }
        fn destroy(_: ep.HzEngineHandle) callconv(.c) void {}
        fn maxConcurrent(_: ep.HzEngineHandle) callconv(.c) u32 {
            return 2;
        }
        fn cancel(handle: ep.HzEngineHandle, id: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(handle));
            if (id != 0 and id != self.request_id) return;
            self.cancelled_id = id;
            self.cancelled.set(self.io);
        }
        fn sessionEnd(handle: ep.HzEngineHandle, ptr: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(handle));
            std.debug.assert(std.mem.eql(u8, &self.session_hash, &json_util.sha256Bytes(ptr[0..len])));
            self.ended += 1;
        }
        fn generate(handle: ep.HzEngineHandle, params: *const ep.GenerateParams, result: *ep.GenerateResult) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(handle));
            self.session_hash = json_util.sha256Bytes(params.session_id_ptr[0..params.session_id_len]);
            self.max_tokens = params.max_tokens;
            if (self.block) {
                self.request_id = params.request_id;
                self.entered.set(self.io);
                self.cancelled.waitTimeout(self.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch return -2;
                result.status = -2;
                return -2;
            }
            const response = switch (provider) {
                .openai_responses =>
                \\{"id":"r1","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"local ok"}]}],"usage":{"input_tokens":10,"output_tokens":2}}
                ,
                .openai_chat =>
                \\{"id":"c1","choices":[{"index":0,"message":{"role":"assistant","content":"local ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":2}}
                ,
                .anthropic =>
                \\{"id":"m1","type":"message","role":"assistant","content":[{"type":"text","text":"local ok"}],"stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":2}}
                ,
            };
            result.response_json_ptr = response.ptr;
            result.response_json_len = response.len;
            result.status = 0;
            return 0;
        }

        fn call(a: Allocator, server: *McpServer, name: []const u8, args: anytype) !Value {
            const req = try json_util.stringifyAny(a, .{
                .jsonrpc = "2.0",
                .id = @as(i64, 1),
                .method = "tools/call",
                .params = .{ .name = name, .arguments = args },
            });
            const reply = (try server.handleJsonRpc(req)).?;
            defer server.allocator.free(reply);
            const res = (try json_util.parseLeaky(a, reply)).object.get("result").?;
            try std.testing.expectEqual(false, json_util.getBool(res, "isError").?);
            return json_util.parseLeaky(a, json_util.getString(json_util.getArray(res, "content").?[0], "text").?);
        }
    };

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, "/tmp/hz-mcp-engine-{s}", .{&store.generateUuidHex32(io)});
    try store.ensureDir(io, home);
    defer store.deleteTreeAuto(io, home);

    var state = Fake{ .io = io };
    const plugin = ep.EnginePlugin{
        .lib = undefined,
        .abi_version_fn = Fake.abiVersion,
        .version_fn = Fake.version,
        .create_fn = Fake.create,
        .destroy_fn = Fake.destroy,
        .max_concurrent_fn = Fake.maxConcurrent,
        .cancel_fn = Fake.cancel,
        .generate_fn = Fake.generate,
        .session_end_fn = Fake.sessionEnd,
    };
    var fake_eng = ep.SharedEngine{
        .plugin = plugin,
        .handle = &state,
        .max_concurrent = try ep.SharedEngine.validateMaxConcurrent(&plugin, &state),
    };
    var mcp = try McpServer.init(gpa, io, home, null, .{
        .provider = provider.toString(),
        .model = "local-test",
        .engine_plugin = "in-process-test",
        .no_project_instructions = true,
    });
    defer mcp.deinit();
    mcp.setSharedEngine(&fake_eng);

    const first = try Fake.call(a, &mcp, "hz_run", .{ .task = "first", .cwd = home });
    try std.testing.expectEqualStrings("done", json_util.getString(first, "status").?);
    try std.testing.expectEqualStrings("local ok", json_util.getString(first, "summary").?);
    try std.testing.expectEqual(Value.null, first.object.get("usage").?.object.get("cost_usd").?);
    try std.testing.expectEqual(@as(usize, 0), state.ended);
    const sid = json_util.getString(first, "session_id").?;

    mcp.jobs.warm_pool.idle_ttl_ms = 0;
    mcp.jobs.warm_pool.max_entries = 0;
    const resumed = try Fake.call(a, &mcp, "hz_run", .{ .task = "again", .session_id = sid, .max_output_tokens = @as(u64, 512), .stream = false });
    try std.testing.expectEqualStrings("replied", json_util.getString(resumed, "status").?);
    try std.testing.expectEqual(@as(u32, 512), state.max_tokens);
    try std.testing.expectEqual(@as(usize, 2), state.ended);

    state.block = true;
    mcp.jobs.warm_pool.max_entries = 1;
    const started = try Fake.call(a, &mcp, "hz_start", .{ .task = "wait", .cwd = home });
    const job_id = json_util.getString(started, "job_id").?;
    const args = .{ .job_id = job_id };
    try state.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    const live = try Fake.call(a, &mcp, "hz_status", args);
    try std.testing.expectEqualStrings("running", json_util.getString(live, "status").?);
    try std.testing.expectEqual(Value.null, live.object.get("usage").?.object.get("cost_usd").?);
    const cancelled = try Fake.call(a, &mcp, "hz_cancel", args);
    try std.testing.expect(json_util.getBool(cancelled, "cancelled").?);
    try std.testing.expect(state.request_id != 0);
    try std.testing.expectEqual(state.request_id, state.cancelled_id);
    const job = mcp.jobs.jobs.get(job_id).?;
    if (job.worker) |worker| {
        worker.join();
        job.worker = null;
    }
    const final = try Fake.call(a, &mcp, "hz_status", args);
    try std.testing.expect(json_util.getBool(final, "done").?);
    try std.testing.expectEqualStrings("interrupted", json_util.getString(final, "status").?);
    try std.testing.expectEqual(Value.null, final.object.get("usage").?.object.get("cost_usd").?);
}
