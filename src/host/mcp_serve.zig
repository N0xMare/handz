const std = @import("std");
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
pub const MAX_WARM_SESSIONS: usize = 16;
pub const DEFAULT_WARM_IDLE_TTL_MS: u64 = 10 * 60 * 1000;
pub const MAX_HTTP_BODY_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_CONCURRENT_CONNS: usize = http_server.MAX_CONCURRENT_CONNS;

const MAX_STREAM_PREVIEW_BYTES: usize = 512;

const ERR_PARSE: i64 = -32700;
const ERR_INVALID_REQUEST: i64 = -32600;
const ERR_METHOD_NOT_FOUND: i64 = -32601;
const ERR_INVALID_PARAMS: i64 = -32602;
const ERR_INTERNAL: i64 = -32603;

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
    turns: u64,
    tool_calls: u64,
    model_calls: u64,
    input_tokens: u64,
    cached_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    output_tokens: u64,
    reasoning_tokens: u64 = 0,
    cost_usd: f64,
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
    turn_overrides: cli.OwnedTurnOverrides = .{},
    provider_override: ?core.providers.mod.ProviderKind = null,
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
        session_id: []u8,
        warm: *runner.WarmSession,
        in_use: bool = false,
        last_used_seq: u64 = 0,

        fn destroy(self: Entry, allocator: Allocator) void {
            self.warm.deinit();
            allocator.destroy(self.warm);
            allocator.free(self.session_id);
        }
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
        return .{
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
        };
    }

    fn deinit(self: *WarmPool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items) |e| {
            std.debug.assert(!e.in_use);
            e.destroy(self.allocator);
        }
        self.entries.deinit(self.allocator);
    }

    fn count(self: *WarmPool) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.entries.items.len;
    }

    /// Exclusively leases a `WarmSession` for `session_id` (creating one if absent and capacity
    /// permits). Returns `null` if that `session_id` is already leased by another active turn,
    /// all pool slots are currently in use, or allocation fails (caller runs cleanly cold).
    fn acquire(self: *WarmPool, session_id: []const u8, session_dir: []const u8) ?*runner.WarmSession {
        if (session_id.len == 0 or self.max_entries == 0) return null;

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.entries.items) |*e| {
                if (std.mem.eql(u8, e.session_id, session_id)) {
                    if (e.in_use) return null;
                    e.in_use = true;
                    self.use_seq += 1;
                    e.last_used_seq = self.use_seq;
                    return e.warm;
                }
            }
        }

        const sid_dup = self.allocator.dupe(u8, session_id) catch return null;
        var sid_owned = true;
        defer if (sid_owned) self.allocator.free(sid_dup);

        const warm_ptr = self.allocator.create(runner.WarmSession) catch return null;
        var warm_owned = true;
        var warm_inited = false;
        defer if (warm_owned) {
            if (warm_inited) warm_ptr.deinit();
            self.allocator.destroy(warm_ptr);
        };
        warm_ptr.* = runner.WarmSession.init(self.allocator, self.io, self.environ_map, session_dir) catch return null;
        warm_inited = true;

        var evicted: ?Entry = null;
        defer if (evicted) |e| e.destroy(self.allocator);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // Re-check in case another turn inserted the same `session_id` while unlocked.
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.session_id, session_id)) {
                if (e.in_use) return null;
                e.in_use = true;
                self.use_seq += 1;
                e.last_used_seq = self.use_seq;
                return e.warm;
            }
        }

        if (self.entries.items.len >= self.max_entries) {
            var victim_idx: ?usize = null;
            var victim_expired = false;
            var victim_seq: u64 = std.math.maxInt(u64);
            for (self.entries.items, 0..) |e, idx| {
                if (e.in_use) continue;
                const exp = e.warm.isIdleExpired(self.io, self.idle_ttl_ms);
                if (victim_idx == null or
                    (exp and !victim_expired) or
                    (exp == victim_expired and e.last_used_seq < victim_seq))
                {
                    victim_idx = idx;
                    victim_expired = exp;
                    victim_seq = e.last_used_seq;
                }
            }
            const vidx = victim_idx orelse return null;
            evicted = self.entries.swapRemove(vidx);
        }

        self.use_seq += 1;
        self.entries.append(self.allocator, .{
            .session_id = sid_dup,
            .warm = warm_ptr,
            .in_use = true,
            .last_used_seq = self.use_seq,
        }) catch return null;

        sid_owned = false;
        warm_owned = false;
        return warm_ptr;
    }

    fn release(self: *WarmPool, warm: *runner.WarmSession) void {
        warm.touch(self.io);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items) |*e| {
            if (e.warm == warm) {
                std.debug.assert(e.in_use);
                e.in_use = false;
                self.use_seq += 1;
                e.last_used_seq = self.use_seq;
                return;
            }
        }
    }

    /// Evicts idle entries exceeding `idle_ttl_ms`, destroying `WarmSession`s outside `self.mutex`.
    fn evictExpired(self: *WarmPool) void {
        var pass: usize = 0;
        while (pass < 64) : (pass += 1) {
            var expired: [16]Entry = undefined;
            var expired_len: usize = 0;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                var i: usize = 0;
                while (i < self.entries.items.len and expired_len < expired.len) {
                    const e = self.entries.items[i];
                    if (!e.in_use and e.warm.isIdleExpired(self.io, self.idle_ttl_ms)) {
                        expired[expired_len] = self.entries.swapRemove(i);
                        expired_len += 1;
                    } else {
                        i += 1;
                    }
                }
            }
            if (expired_len == 0) break;
            for (expired[0..expired_len]) |e| e.destroy(self.allocator);
            if (expired_len < expired.len) break;
        }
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
    turn_overrides: cli.OwnedTurnOverrides = .{},
    provider_override: ?core.providers.mod.ProviderKind = null,
    steerable: bool,
    warm_pool: ?*WarmPool = null,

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
    turns: u64 = 0,
    tool_calls: u64 = 0,
    model_calls: u64 = 0,
    input_tokens: u64 = 0,
    cached_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    output_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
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
        if (meta.turn > self.turns) self.turns = meta.turn;
        if (meta.tool_calls > self.tool_calls) self.tool_calls = meta.tool_calls;
        self.model_calls = meta.model_calls;
        self.input_tokens = meta.input_tokens;
        self.cached_tokens = meta.cached_tokens;
        self.cache_write_tokens = meta.cache_write_tokens;
        self.output_tokens = meta.output_tokens;
        self.reasoning_tokens = meta.reasoning_tokens;
        self.cost_usd = meta.cost_usd;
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
        job.status = .interrupted;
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
    const usage_sink = runner.UsageSink{
        .ctx = @ptrCast(&bridge),
        .func = JobSinkBridge.onUsage,
    };

    const leased_warm: ?*runner.WarmSession = if (job.warm_pool) |wp|
        wp.acquire(job.session_id, job.session_dir)
    else
        null;
    defer if (leased_warm) |w| job.warm_pool.?.release(w);

    var run_opts: runner.RunOptions = .{
        .session_dir = job.session_dir,
        .home_dir = job.home_dir,
        .environ_map = job.environ_map,
        .message = job.message,
        .interactive = job.interactive,
        .steerable = job.steerable,
        .provider_override = job.provider_override,
        .sink = sink,
        .usage_sink = usage_sink,
        .control = &job.control,
        .warm = leased_warm,
    };
    job.turn_overrides.applyToRunOptions(&run_opts);
    const res = runner.runSession(job.allocator, job.io, run_opts);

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
        job.appendEventLocked("done", job.turns, final_status.toString());
    } else |err| {
        if (job.cancel_requested.load(.seq_cst)) {
            job.status = .interrupted;
            job.setSummaryLocked("Cancelled.");
            job.appendEventLocked("done", job.turns, "interrupted");
        } else {
            job.status = .@"error";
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

        if (args.session_id) |sid_raw| {
            const sid_trimmed = std.mem.trim(u8, sid_raw, " \t\r\n");
            if (sid_trimmed.len > 0) {
                const sdir = (try store.findSessionByPrefix(self.allocator, self.io, self.home, sid_trimmed)) orelse
                    return error.SessionNotFound;
                errdefer self.allocator.free(sdir);

                const provider_override: ?core.providers.mod.ProviderKind = if (args.provider) |raw_p| blk: {
                    const tp = std.mem.trim(u8, raw_p, " \t\r\n");
                    if (tp.len > 0) {
                        break :blk cli.resolveProviderKind(tp) orelse return error.UnknownProvider;
                    }
                    break :blk if (args.raw_args) |rv| try cli.parseJsonProviderOverride(rv) else null;
                } else if (args.raw_args) |rv|
                    try cli.parseJsonProviderOverride(rv)
                else
                    null;

                const sid = try self.allocator.dupe(u8, std.fs.path.basename(std.mem.trimEnd(u8, sdir, "/")));
                errdefer self.allocator.free(sid);

                const msg = try self.allocator.dupe(u8, task_trimmed);
                errdefer self.allocator.free(msg);

                var turn_ovr: cli.TurnOverrides = if (args.raw_args) |rv| cli.TurnOverrides.parseJson(rv) else .{};
                if (args.model) |m| turn_ovr.model = m;
                if (args.effort) |e| turn_ovr.effort = e;
                if (args.shell_mode) |sm| turn_ovr.shell_mode = core.prompt.ShellMode.fromString(sm);
                if (turn_ovr.model == null) turn_ovr.model = self.default_overrides.model;
                if (turn_ovr.effort == null) turn_ovr.effort = self.default_overrides.effort;
                if (turn_ovr.speed == null) turn_ovr.speed = self.default_overrides.speed;
                if (turn_ovr.service_tier == null) turn_ovr.service_tier = self.default_overrides.service_tier;
                if (turn_ovr.shell_mode == null) {
                    if (self.default_overrides.shell_mode) |sm| turn_ovr.shell_mode = core.prompt.ShellMode.fromString(sm);
                }
                if (turn_ovr.ws_mode == null) {
                    if (self.default_overrides.ws_mode) |wm| turn_ovr.ws_mode = harness.WsMode.fromString(wm);
                }
                if (turn_ovr.persist_mode == null) {
                    if (self.default_overrides.persist_mode) |pm| turn_ovr.persist_mode = store.PersistMode.fromString(pm);
                }
                if (turn_ovr.parallel_tools == null) turn_ovr.parallel_tools = self.default_overrides.parallel_tools;

                const owned_ovr = try turn_ovr.dupeOwned(self.allocator);
                errdefer {
                    var tmp = owned_ovr;
                    tmp.deinit(self.allocator);
                }

                return .{
                    .session_id = sid,
                    .session_dir = sdir,
                    .message = msg,
                    .interactive = true,
                    .turn_overrides = owned_ovr,
                    .provider_override = provider_override,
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
            .turn_overrides = .{},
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

        const leased_warm = self.warm_pool.acquire(prep.session_id, prep.session_dir);
        defer if (leased_warm) |w| self.warm_pool.release(w);

        var run_opts: runner.RunOptions = .{
            .session_dir = prep.session_dir,
            .home_dir = self.home,
            .environ_map = self.environ_map,
            .message = prep.message,
            .interactive = prep.interactive,
            .steerable = prep.steerable,
            .provider_override = prep.provider_override,
            .control = &control,
            .warm = leased_warm,
        };
        prep.turn_overrides.applyToRunOptions(&run_opts);
        var outcome = try runner.runSession(self.allocator, self.io, run_opts);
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
            .provider_override = prep.provider_override,
            .steerable = prep.steerable,
            .warm_pool = &self.warm_pool,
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
        job.appendEventLocked("steer", job.turns, text);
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
            .turns = job.turns,
            .tool_calls = job.tool_calls,
            .model_calls = job.model_calls,
            .input_tokens = job.input_tokens,
            .cached_tokens = job.cached_tokens,
            .cache_write_tokens = job.cache_write_tokens,
            .output_tokens = job.output_tokens,
            .reasoning_tokens = job.reasoning_tokens,
            .cost_usd = job.cost_usd,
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
            job.appendEventLocked("cancel_requested", job.turns, "cancelled via hz_cancel");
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
        snap_meta: core.meter.Meta,
        last_event: anytype,
    ) ![]u8 {
        return json_util.stringifyAny(allocator, .{
            .job_id = snap.job_id,
            .session_id = snap.session_id,
            .status = snap.status.toString(),
            .turns = snap.turns,
            .tool_calls = snap.tool_calls,
            .summary = snap.summary,
            .last_event = last_event,
            .recent_events = snap.recent_events,
            .done = snap.done,
            .usage = cli.usageJson(snap_meta),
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

        const snap_meta: core.meter.Meta = .{
            .turn = snap.turns,
            .model_calls = snap.model_calls,
            .tool_calls = snap.tool_calls,
            .input_tokens = snap.input_tokens,
            .cached_tokens = snap.cached_tokens,
            .cache_write_tokens = snap.cache_write_tokens,
            .output_tokens = snap.output_tokens,
            .reasoning_tokens = snap.reasoning_tokens,
            .cost_usd = snap.cost_usd,
        };

        const text = if (snap.last_event) |le|
            try stringifyStatusPayload(self.allocator, &snap, snap_meta, le)
        else
            try stringifyStatusPayload(self.allocator, &snap, snap_meta, null);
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
    "\"provider\":{\"type\":\"string\",\"description\":\"Provider wire format or preset.\",\"enum\":[\"openai-responses\",\"anthropic\",\"openai-chat\",\"openai\",\"grok\",\"xai\",\"openrouter\",\"gemini\",\"cerebras\"]}," ++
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
    "\"auth\":{\"type\":\"string\",\"description\":\"Authentication mode override.\",\"enum\":[\"auto\",\"chatgpt\",\"grok\",\"api_key\",\"none\"]}," ++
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
        error.SessionBusy => "session is already locked by another active run",
        error.UnknownJob => "unknown job_id",
        error.JobNotRunning => "job is no longer running",
        error.UnknownProvider => "unknown provider (expected openai-responses, anthropic, openai-chat, openai, grok, xai, openrouter, gemini, or cerebras)",
        else => if (std.mem.eql(u8, @errorName(err), "ProviderSwitchNotSupported"))
            "cannot switch provider on an existing session; start a new session or use the same provider"
        else
            @errorName(err),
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
    enforce_loopback_origin: bool = true,
    stop: std.atomic.Value(bool) = .init(false),
    active_conns: std.atomic.Value(usize) = .init(0),
    max_concurrent_conns: usize = MAX_CONCURRENT_CONNS,
    workers: std.ArrayList(*ConnWorker) = .empty,
    open_fds: http_server.OpenFdTracker = .{},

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
        return http_server.verifyBearerToken(self.token, auth_header);
    }

    pub fn port(self: *const HttpMcpServer) u16 {
        return self.net_server.socket.address.getPort();
    }

    pub fn shutdown(self: *HttpMcpServer) void {
        self.stop.store(true, .seq_cst);
        self.mcp.cancelAllJobs();
        self.open_fds.shutdownAll(self.io);
        http_server.pokeTcpListener(self.io, self.net_server.socket.address);
    }

    /// Cancels active jobs, shuts down active client sockets, joins all HTTP connection worker
    /// threads, and closes the listening socket.
    pub fn deinit(self: *HttpMcpServer) void {
        self.stop.store(true, .seq_cst);
        self.mcp.cancelAllJobs();
        self.open_fds.shutdownAll(self.io);
        for (self.workers.items) |w| {
            if (w.thread) |t| t.join();
            self.allocator.destroy(w);
        }
        self.workers.deinit(self.allocator);
        self.open_fds.deinit(self.allocator, self.io);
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

    pub fn serve(self: *HttpMcpServer) void {
        while (!self.stop.load(.acquire)) {
            switch (http_server.pollListenerReadable(self.net_server.socket.handle, 1_000)) {
                .timeout => {
                    if (self.stop.load(.acquire)) break;
                    self.reapFinishedWorkers();
                    continue;
                },
                .error_backoff => {
                    if (self.stop.load(.acquire)) break;
                    self.io.sleep(Io.Duration.fromMilliseconds(10), .awake) catch {};
                    continue;
                },
                .ready => {
                    if (self.stop.load(.acquire)) break;
                },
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
                http_server.rejectServerBusy(self.io, conn);
                continue;
            }

            const worker = self.allocator.create(ConnWorker) catch {
                http_server.rejectServerBusy(self.io, conn);
                continue;
            };
            worker.* = .{
                .server = self,
                .conn = conn,
            };
            _ = self.active_conns.fetchAdd(1, .seq_cst);
            worker.thread = std.Thread.spawn(.{}, connWorkerMain, .{worker}) catch {
                std.debug.assert(self.active_conns.load(.acquire) > 0);
                const prev = self.active_conns.fetchSub(1, .seq_cst);
                std.debug.assert(prev > 0);
                self.allocator.destroy(worker);
                http_server.rejectServerBusy(self.io, conn);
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
            std.debug.assert(srv.active_conns.load(.acquire) > 0);
            const prev = srv.active_conns.fetchSub(1, .seq_cst);
            std.debug.assert(prev > 0);
            w.finished.store(true, .release);
        }

        http_server.setTcpNoDelay(fd);
        if (!srv.open_fds.register(srv.allocator, srv.io, fd, &srv.stop, "hz mcp-serve")) {
            w.conn.close(srv.io);
            return;
        }
        defer {
            // Unregister BEFORE closing fd so `shutdown()`/`deinit()` never shuts down a closed/reused fd.
            srv.open_fds.unregister(srv.io, fd);
            std.debug.assert(!srv.open_fds.contains(srv.io, fd));
            w.conn.close(srv.io);
        }
        srv.handleConnection(w.conn);
    }

    fn handleConnection(self: *HttpMcpServer, conn: Io.net.Stream) void {
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var read_deadline = native.net_util.DeadlineIo.init(self.io, http_server.SOCKET_RECV_TIMEOUT_MS);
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

        if (self.token == null and self.enforce_loopback_origin) {
            if (!http_server.isLoopbackRequestOriginAllowed(head.header("host"), head.header("origin"))) {
                try http_server.respondJson(req, .forbidden, false, "{\"error\":\"forbidden_origin\"}");
                return;
            }
        }

        const client_sid: ?[]const u8 = if (head.header("mcp-session-id")) |v|
            if (v.len > 0 and v.len <= 128 and http_server.isSafeHeaderValue(v)) v else null
        else
            null;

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

        if (!self.isAuthorized(head.header("authorization"))) {
            try http_server.respond(req, .unauthorized, false, &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "www-authenticate", .value = "Bearer" },
            }, "{\"error\":\"unauthorized\"}");
            return;
        }

        if (!std.mem.eql(u8, path, "/mcp") and !std.mem.eql(u8, path, "/")) {
            try http_server.respondJson(req, .not_found, false, "{\"error\":\"not found\"}");
            return;
        }

        switch (method) {
            .OPTIONS => try http_server.respond(req, .no_content, false, &.{.{ .name = "Allow", .value = "POST, DELETE, OPTIONS" }}, ""),
            .DELETE => try http_server.respond(req, .no_content, false, &.{.{ .name = "Mcp-Session-Id", .value = client_sid orelse &self.default_session_id }}, ""),
            .POST => try self.handleMcpPost(req, client_sid),
            else => try http_server.respondJsonWithHeaders(
                req,
                .method_not_allowed,
                false,
                &.{.{ .name = "Allow", .value = "POST, DELETE, OPTIONS" }},
                "{\"error\":\"method not allowed\"}",
            ),
        }
    }

    fn handleMcpPost(self: *HttpMcpServer, req: *std.http.Server.Request, client_sid: ?[]const u8) !void {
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

        var outcome = self.mcp.handleJsonRpcDetailed(body) catch {
            const err_sid: []const u8 = client_sid orelse &self.default_session_id;
            const static_err = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}";
            const err_reply_owned = buildJsonRpcError(self.allocator, null, ERR_INTERNAL, "Internal error") catch null;
            defer if (err_reply_owned) |er| self.allocator.free(er);
            try http_server.respondJsonWithHeaders(
                req,
                .internal_server_error,
                false,
                &.{.{ .name = "Mcp-Session-Id", .value = err_sid }},
                err_reply_owned orelse static_err,
            );
            return;
        };
        defer outcome.deinit(self.allocator);

        var fresh_sid_buf: [36]u8 = undefined;
        const session_id_hdr: []const u8 = if (client_sid) |cs| cs else if (outcome.is_initialize) blk: {
            const hex32 = store.generateUuidHex32(self.io);
            fresh_sid_buf = json_util.formatUuid36(&hex32);
            break :blk &fresh_sid_buf;
        } else &self.default_session_id;

        if (outcome.reply) |reply| {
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
        \\  --provider NAME             Default provider (openai-responses | anthropic | openai-chat | grok | openrouter | gemini | cerebras)
        \\  --api-base URL              Default provider API base URL
        \\  --effort LEVEL              Default reasoning effort (off|low|medium|high|xhigh|max)
        \\  --shell-mode MODE           Default shell mode (fast | login | persistent)
        \\  --auth MODE                 Default auth mode (auto | chatgpt | grok | api_key | none)
        \\  --api-key-env VAR           Default API key environment variable
        \\  --no-stream                 Disable provider streaming by default
        \\  --no-project-instructions   Skip project AGENTS.md and skills by default
        \\  -h, --help                  Show this help
        \\
    );
}

const McpServeFlags = struct {
    show_help: bool = false,
    http_spec: ?[]const u8 = null,
    port_opt: ?u16 = null,
    host_opt: []const u8 = "127.0.0.1",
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
        } else if (std.mem.startsWith(u8, arg, "--host=")) {
            flags.host_opt = arg["--host=".len..];
        } else if (std.mem.eql(u8, arg, "--token")) {
            flags.token_opt = nextFlagValue(io, args, &i, "hz mcp-serve: --token requires a secret value\n") orelse return null;
        } else if (std.mem.startsWith(u8, arg, "--token=")) {
            flags.token_opt = arg["--token=".len..];
        } else if (std.mem.eql(u8, arg, "--allow-unauthenticated")) {
            flags.allow_unauthenticated = true;
        } else if (std.mem.eql(u8, arg, "--model")) {
            flags.defaults.model = nextFlagValue(io, args, &i, "hz mcp-serve: option '--model' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--provider")) {
            flags.defaults.provider = nextFlagValue(io, args, &i, "hz mcp-serve: option '--provider' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--api-base")) {
            flags.defaults.api_base = nextFlagValue(io, args, &i, "hz mcp-serve: option '--api-base' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--effort")) {
            flags.defaults.effort = nextFlagValue(io, args, &i, "hz mcp-serve: option '--effort' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--shell-mode")) {
            flags.defaults.shell_mode = nextFlagValue(io, args, &i, "hz mcp-serve: option '--shell-mode' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--auth")) {
            flags.defaults.auth_mode = nextFlagValue(io, args, &i, "hz mcp-serve: option '--auth' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--api-key-env")) {
            flags.defaults.api_key_env = nextFlagValue(io, args, &i, "hz mcp-serve: option '--api-key-env' requires a value\n") orelse return null;
        } else if (std.mem.eql(u8, arg, "--no-stream")) {
            flags.defaults.no_stream = true;
        } else if (std.mem.eql(u8, arg, "--no-project-instructions")) {
            flags.defaults.no_project_instructions = true;
        } else {
            const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: unknown option '{s}'\n", .{arg});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return null;
        }
    }
    return flags;
}

fn runHttpMcpServe(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    flags: McpServeFlags,
) !u8 {
    const bind_addr: Io.net.IpAddress = if (flags.http_spec) |spec|
        parseBindAddress(spec) catch {
            const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: invalid --http address '{s}'\n", .{spec});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return 2;
        }
    else blk: {
        const p = flags.port_opt.?;
        const clean_host = stripHostBrackets(flags.host_opt);
        if (std.ascii.eqlIgnoreCase(clean_host, "localhost")) {
            break :blk .{ .ip4 = .loopback(p) };
        }
        break :blk Io.net.IpAddress.parse(clean_host, p) catch {
            const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: invalid --host '{s}'\n", .{flags.host_opt});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return 2;
        };
    };

    const bind_host = resolveBindHost(flags.http_spec, flags.host_opt);
    if (requiresTokenForHttpBind(bind_host, flags.token_opt, flags.allow_unauthenticated)) {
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

    var mcp = try McpServer.init(allocator, io, home, environ_map, flags.defaults);
    defer mcp.deinit();

    var http_srv = try HttpMcpServer.initWithToken(allocator, io, &mcp, bind_addr, flags.token_opt);
    defer http_srv.deinit();
    if (flags.allow_unauthenticated and !native.net_util.isLoopbackHost(bind_host)) {
        http_srv.enforce_loopback_origin = false;
    }

    // Watch for SIGINT/SIGTERM via zero-wakeup self-pipe so the accept loop exits cleanly,
    // cancels running `hz_start` sessions, and shuts down active client sockets.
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

    if (flags.http_spec != null or flags.port_opt != null) {
        return runHttpMcpServe(allocator, io, environ_map, flags);
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var mcp = try McpServer.init(allocator, io, home, environ_map, flags.defaults);
    defer mcp.deinit();

    return try runStdioLoop(allocator, io, &mcp);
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
                var has_grok = false;
                var has_xai = false;
                for (prov_enum) |v| {
                    if (v == .string and std.mem.eql(u8, v.string, "grok")) has_grok = true;
                    if (v == .string and std.mem.eql(u8, v.string, "xai")) has_xai = true;
                }
                try std.testing.expect(has_grok and has_xai);
                const auth_enum = json_util.getArray(props.get("auth").?, "enum").?;
                var has_grok_auth = false;
                for (auth_enum) |v| {
                    if (v == .string and std.mem.eql(u8, v.string, "grok")) has_grok_auth = true;
                }
                try std.testing.expect(has_grok_auth);
                try std.testing.expectEqual(@as(usize, 1), req.len);
                try std.testing.expectEqualStrings("task", req[0].string);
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
    try std.testing.expectEqualStrings("0.0.0.0", resolveBindHost("0.0.0.0:8765", "127.0.0.1"));
    try std.testing.expectEqualStrings("::1", resolveBindHost("[::1]:8765", "127.0.0.1"));
    try std.testing.expectEqualStrings("127.0.0.1", resolveBindHost("localhost:8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("127.0.0.1", resolveBindHost(":8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("127.0.0.1", resolveBindHost("8765", "0.0.0.0"));
    try std.testing.expectEqualStrings("0.0.0.0", resolveBindHost(null, "0.0.0.0"));
    try std.testing.expectEqualStrings("::1", resolveBindHost(null, "::1"));
    try std.testing.expectEqualStrings("127.0.0.1", resolveBindHost(null, "localhost"));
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
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(!requiresTokenForHttpBind("127.0.0.1", null, false));
    try std.testing.expect(!requiresTokenForHttpBind("localhost", null, false));
    try std.testing.expect(!requiresTokenForHttpBind("::1", null, false));

    try std.testing.expect(requiresTokenForHttpBind("0.0.0.0", null, false));
    try std.testing.expect(requiresTokenForHttpBind("0.0.0.0", "", false));
    try std.testing.expect(requiresTokenForHttpBind("::", null, false));
    try std.testing.expect(requiresTokenForHttpBind("10.0.0.5", null, false));

    try std.testing.expect(!requiresTokenForHttpBind("0.0.0.0", "secret", false));
    try std.testing.expect(!requiresTokenForHttpBind("0.0.0.0", null, true));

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

    const empty_reply = (try mcp.handleJsonRpc("{}")).?;
    defer gpa.free(empty_reply);
    var ep = try json_util.parse(gpa, empty_reply);
    defer ep.deinit();
    try std.testing.expectEqual(Value.null, ep.value.object.get("id").?);
    try std.testing.expectEqual(@as(i64, ERR_INVALID_REQUEST), json_util.getInt(ep.value.object.get("error").?, "code").?);

    try std.testing.expectEqualStrings("::1", resolveBindHost(null, "[::1]"));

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
        .speed = "standard",
        .parallel_tools = 2,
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
        "{\"task\":\"follow-up\",\"session_id\":\"x\",\"speed\":\"fast\",\"service_tier\":\"priority\",\"shell_mode\":\"persistent\",\"ws_mode\":\"off\",\"persist_mode\":\"ephemeral\",\"parallel_tools\":4}",
    );
    defer raw_resume.deinit();

    var prep_resumed = try mcp.jobs.prepareSession(.{
        .task = "follow-up",
        .session_id = prep_new.session_id,
        .model = "gpt-6.2-astra",
        .effort = "medium",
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

    var prep_fallback = try mcp.jobs.prepareSession(.{
        .task = "fallback defaults",
        .session_id = prep_new.session_id,
    }, true);
    defer prep_fallback.deinit(gpa);
    try std.testing.expectEqualStrings("standard", prep_fallback.turn_overrides.speed.?);
    try std.testing.expectEqual(@as(u8, 2), prep_fallback.turn_overrides.parallel_tools.?);
}

test "mcp_serve WarmPool enforces exclusive leases, LRU eviction, and TTL expiry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var pool = WarmPool.init(gpa, io, null);
    defer pool.deinit();
    pool.max_entries = 2;
    pool.idle_ttl_ms = 60_000;

    // Acquire s1: succeeds; concurrent second acquire for s1 returns null (no collision).
    const w1 = pool.acquire("s1", "/tmp/s1").?;
    try std.testing.expect(pool.acquire("s1", "/tmp/s1") == null);
    try std.testing.expectEqual(@as(usize, 1), pool.count());

    // Acquire s2 while s1 is in use: fills pool to max_entries=2; s3 cannot evict in-use entries.
    const w2 = pool.acquire("s2", "/tmp/s2").?;
    try std.testing.expect(pool.acquire("s3", "/tmp/s3") == null);
    try std.testing.expectEqual(@as(usize, 2), pool.count());

    // Release s1 and reacquire s1: returns exact same WarmSession pointer.
    pool.release(w1);
    const w1_again = pool.acquire("s1", "/tmp/s1").?;
    try std.testing.expectEqual(w1, w1_again);

    // Release s2 (making it the only idle entry), then acquire s3 -> evicts idle s2 while preserving in-use s1.
    pool.release(w2);
    const w3 = pool.acquire("s3", "/tmp/s3").?;
    try std.testing.expectEqual(@as(usize, 2), pool.count());

    pool.release(w1_again);
    pool.release(w3);

    // Expire all idle entries with ttl=0.
    pool.idle_ttl_ms = 0;
    pool.evictExpired();
    try std.testing.expectEqual(@as(usize, 0), pool.count());
}

test "mcp_serve unauthenticated HTTP rejects non-loopback Host and Origin with 403 forbidden_origin" {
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

    const bind_addr = try parseBindAddress("127.0.0.1:0");
    var http_srv = try HttpMcpServer.init(gpa, io, &mcp, bind_addr);
    defer http_srv.deinit();

    const port_num = http_srv.port();
    var srv_thread = try std.Thread.spawn(.{}, HttpMcpServer.serve, .{&http_srv});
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
    if (comptime !build_options.enable_responses) return;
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
    try std.testing.expect(json_util.getFloat(usage, "cost_usd").? > 0.0);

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
    if (comptime !build_options.enable_responses) return;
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

    // 4. Same provider (wire name, matching preset "openai") and omitted provider all succeed.
    const ok_cases = [_]struct { extra: []const u8, expect_summary: []const u8 }{
        .{ .extra = ",\"provider\":\"openai-responses\"", .expect_summary = "Wire same ok." },
        .{ .extra = ",\"provider\":\"openai\"", .expect_summary = "Preset same ok." },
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
