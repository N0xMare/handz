const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const cli = @import("cli.zig");
const http_server = @import("http_server.zig");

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
pub const MAX_HTTP_BODY_BYTES: usize = 16 * 1024 * 1024;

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
        for (self.recent_events.items) |*ev| ev.deinit(alloc);
        self.recent_events.deinit(alloc);
    }

    fn appendEventLocked(self: *AsyncJob, kind: []const u8, turn: u64, detail: []const u8) void {
        const alloc = self.allocator;
        const now = store.nowMs(self.io);

        // Coalesce consecutive streaming text/reasoning deltas so milestones stay visible.
        if (std.mem.eql(u8, kind, "stream_text_delta") or std.mem.eql(u8, kind, "stream_reasoning_delta")) {
            if (self.recent_events.items.len > 0) {
                const last = &self.recent_events.items[self.recent_events.items.len - 1];
                if (std.mem.eql(u8, last.event, kind) and last.turn == turn) {
                    const max_preview: usize = 512;
                    if (last.detail.len < max_preview and detail.len > 0) {
                        const add_len = @min(detail.len, max_preview - last.detail.len);
                        const merged = std.fmt.allocPrint(alloc, "{s}{s}", .{ last.detail, detail[0..add_len] }) catch return;
                        alloc.free(last.detail);
                        last.detail = merged;
                    }
                    last.timestamp_ms = now;
                    return;
                }
            }
        }

        if (self.recent_events.items.len >= MAX_RECENT_EVENTS) {
            var oldest = self.recent_events.orderedRemove(0);
            oldest.deinit(alloc);
        }

        const clipped = detail[0..@min(detail.len, 256)];
        const ev_name = alloc.dupe(u8, kind) catch return;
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
                .{ ev.tool_name, ev.tool_args_json[0..@min(ev.tool_args_json.len, 200)] },
            ) catch ev.tool_name,
            .tool_end => std.fmt.bufPrint(
                &detail_buf,
                "{s}: {s}",
                .{ ev.tool_name, ev.text[0..@min(ev.text.len, 200)] },
            ) catch ev.tool_name,
            .retry => std.fmt.bufPrint(
                &detail_buf,
                "{s} (attempt {d}, wait {d}ms)",
                .{ ev.text[0..@min(ev.text.len, 160)], ev.attempt, ev.wait_ms },
            ) catch ev.text,
            .transcript_edit => std.fmt.bufPrint(
                &detail_buf,
                "{s} ({d} -> {d} items)",
                .{ ev.text[0..@min(ev.text.len, 160)], ev.items_before, ev.items_after },
            ) catch ev.text,
            else => ev.text,
        };
        job.appendEventLocked(@tagName(ev.kind), ev.turn, detail);
    }
};

fn jobWorkerMain(job: *AsyncJob) void {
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

    /// Cancels every active async job in parallel, joins all worker threads, and frees resources.
    pub fn deinit(self: *JobManager) void {
        // Pass 1: cancel all active jobs immediately so they unwind concurrently.
        {
            var it = self.jobs.iterator();
            while (it.next()) |entry| {
                const job = entry.value_ptr.*;
                job.cancel_requested.store(true, .seq_cst);
                job.control.cancel();
            }
        }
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

        // Collect configured MCP server names for <context>
        var mcp_names: std.ArrayList([]u8) = .empty;
        defer {
            for (mcp_names.items) |n| self.allocator.free(n);
            mcp_names.deinit(self.allocator);
        }
        if (try store.loadSettingsRaw(self.allocator, self.io, self.home)) |sraw| {
            defer self.allocator.free(sraw);
            if (json_util.parse(self.allocator, sraw)) |sp_val| {
                var sp = sp_val;
                defer sp.deinit();
                if (json_util.getObject(sp.value, "mcp_servers")) |ms| {
                    var it = ms.iterator();
                    while (it.next()) |e| {
                        if (e.value_ptr.* == .object) {
                            try mcp_names.append(self.allocator, try self.allocator.dupe(u8, e.key_ptr.*));
                        }
                    }
                }
            } else |err| {
                var wbuf: [256]u8 = undefined;
                if (std.fmt.bufPrint(&wbuf, "hz mcp-serve: warning: failed to parse config.json ({s})\n", .{@errorName(err)})) |msg| {
                    http_server.writeStderrBestEffort(self.io, msg);
                } else |_| {}
            }
        }
        const mcp_slices = try self.allocator.alloc([]const u8, mcp_names.items.len);
        defer self.allocator.free(mcp_slices);
        for (mcp_names.items, 0..) |n, idx| mcp_slices[idx] = n;

        const sm = if (overrides.shell_mode) |s| core.prompt.ShellMode.fromString(s) else .login;
        const ctx_block = try store.buildContextBlockForCwd(
            self.allocator,
            self.io,
            self.home,
            cwd,
            sm,
            !overrides.no_project_instructions,
            self.environ_map,
            mcp_slices,
        );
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

        var outcome = try runner.runSession(self.allocator, self.io, .{
            .session_dir = prep.session_dir,
            .home_dir = self.home,
            .environ_map = self.environ_map,
            .message = prep.message,
            .interactive = prep.interactive,
            .steerable = prep.steerable,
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

    fn lookupJob(self: *JobManager, job_id: []const u8) !?*AsyncJob {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        return self.jobs.get(job_id);
    }

    pub fn steerJob(self: *JobManager, job_id: []const u8, text: []const u8) !void {
        const job = (try self.lookupJob(job_id)) orelse return error.UnknownJob;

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
        const job = (try self.lookupJob(job_id)) orelse return null;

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
        const job = (try self.lookupJob(job_id)) orelse return null;

        job.cancel_requested.store(true, .seq_cst);
        job.control.cancel();

        try job.state_mutex.lock(self.io);
        defer job.state_mutex.unlock(self.io);
        job.appendEventLocked("cancel_requested", job.turns, "cancelled via hz_cancel");
        const st = try allocator.dupe(u8, job.status);

        return .{
            .cancelled = true,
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
            if (is_notification) return null;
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
        const msg = std.fmt.bufPrint(&err_buf, "Method not found: {s}", .{method[0..@min(method.len, 120)]}) catch "Method not found";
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
        const msg = std.fmt.bufPrint(&err_buf, "Unknown tool: {s}", .{raw_name[0..@min(raw_name.len, 120)]}) catch "Unknown tool";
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
    try putStringProp(a, &props, "provider", "Provider wire format.", &.{ "openai-responses", "anthropic", "openai-chat" });
    try putStringProp(a, &props, "api_base", "Provider API base URL (http://, https://, or unix:///path.sock).", null);
    try putStringProp(a, &props, "effort", "Reasoning effort level.", &.{ "low", "medium", "high", "xhigh", "max" });
    try putStringProp(a, &props, "shell_mode", "Bash tool shell startup mode.", &.{ "login", "fast" });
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

pub const StdioWriter = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    out_file: ?Io.File = null,
    mem_buf: ?*std.ArrayList(u8) = null,
    mem_alloc: ?Allocator = null,

    pub fn writeLine(self: *StdioWriter, line: []const u8) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);

        if (self.mem_buf) |mb| {
            const alloc = self.mem_alloc orelse return;
            try mb.appendSlice(alloc, line);
            try mb.append(alloc, '\n');
            return;
        }
        const f = self.out_file orelse Io.File.stdout();
        var buf: [4096]u8 = undefined;
        var w: Io.File.Writer = .init(f, self.io, &buf);
        try w.interface.writeAll(line);
        try w.interface.writeByte('\n');
        try w.interface.flush();
    }
};

fn runStdioLoop(allocator: Allocator, io: Io, mcp: *McpServer) !u8 {
    var writer = StdioWriter{ .io = io, .out_file = Io.File.stdout() };

    const stdin = Io.File.stdin();
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);
    var tmp: [4096]u8 = undefined;

    while (true) {
        var slices = [_][]u8{&tmp};
        const n = stdin.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        for (tmp[0..n]) |b| {
            if (b == '\n') {
                if (try mcp.handleJsonRpc(line_buf.items)) |reply| {
                    defer allocator.free(reply);
                    try writer.writeLine(reply);
                }
                line_buf.clearRetainingCapacity();
            } else {
                try line_buf.append(allocator, b);
            }
        }
    }
    if (line_buf.items.len > 0) {
        if (try mcp.handleJsonRpc(line_buf.items)) |reply| {
            defer allocator.free(reply);
            try writer.writeLine(reply);
        }
    }
    return 0;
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
    stop: std.atomic.Value(bool) = .init(false),
    workers: std.ArrayList(*ConnWorker) = .empty,

    pub fn init(
        allocator: Allocator,
        io: Io,
        mcp: *McpServer,
        bind_addr: Io.net.IpAddress,
    ) !HttpMcpServer {
        const net_srv = try bind_addr.listen(io, .{ .reuse_address = true });
        const hex32 = store.generateUuidHex32(io);
        return .{
            .allocator = allocator,
            .io = io,
            .mcp = mcp,
            .net_server = net_srv,
            .default_session_id = json_util.formatUuid36(&hex32),
        };
    }

    pub fn port(self: *const HttpMcpServer) u16 {
        return self.net_server.socket.address.getPort();
    }

    pub fn shutdown(self: *HttpMcpServer) void {
        self.stop.store(true, .seq_cst);
        http_server.pokeTcpListener(self.io, self.net_server.socket.address);
    }

    /// Joins all active HTTP connection worker threads and closes the listening socket.
    pub fn deinit(self: *HttpMcpServer) void {
        self.stop.store(true, .seq_cst);
        for (self.workers.items) |w| {
            if (w.thread) |t| t.join();
            self.allocator.destroy(w);
        }
        self.workers.deinit(self.allocator);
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
    }

    /// Accept loop; returns once `shutdown()` is called or the listening socket errors.
    pub fn serve(self: *HttpMcpServer) void {
        while (!self.stop.load(.acquire)) {
            const conn = self.net_server.accept(self.io) catch break;
            if (self.stop.load(.acquire)) {
                conn.close(self.io);
                break;
            }
            self.reapFinishedWorkers();

            const worker = self.allocator.create(ConnWorker) catch {
                self.handleConnection(conn);
                conn.close(self.io);
                continue;
            };
            worker.* = .{
                .server = self,
                .conn = conn,
            };
            worker.thread = std.Thread.spawn(.{}, connWorkerMain, .{worker}) catch {
                self.allocator.destroy(worker);
                self.handleConnection(conn);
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
        defer w.finished.store(true, .release);
        defer w.conn.close(w.server.io);
        w.server.handleConnection(w.conn);
    }

    fn handleConnection(self: *HttpMcpServer, conn: Io.net.Stream) void {
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var sr = conn.reader(self.io, &rbuf);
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

        // GET /health -> 200 {"ok":true}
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
            if (isInitializeRequest(body)) {
                const hex32 = store.generateUuidHex32(self.io);
                fresh_sid_buf = json_util.formatUuid36(&hex32);
                break :blk &fresh_sid_buf;
            }
            break :blk &self.default_session_id;
        };

        const maybe_reply = self.mcp.handleJsonRpc(body) catch {
            const err_reply = buildJsonRpcError(self.allocator, null, ERR_INTERNAL, "Internal error") catch return;
            defer self.allocator.free(err_reply);
            try http_server.respondJsonWithHeaders(
                req,
                .internal_server_error,
                false,
                &.{.{ .name = "Mcp-Session-Id", .value = session_id_hdr }},
                err_reply,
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

fn isInitializeRequest(body: []const u8) bool {
    return std.mem.indexOf(u8, body, "\"initialize\"") != null;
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
        \\  --model MODEL               Default model override for delegated runs
        \\  --provider NAME             Default provider (openai-responses | anthropic | openai-chat)
        \\  --api-base URL              Default provider API base URL
        \\  --effort LEVEL              Default reasoning effort (low|medium|high|xhigh|max)
        \\  --shell-mode MODE           Default shell mode (login | fast)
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
    var defaults = cli.CliOverrides{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printMcpServeUsage(io);
            return 0;
        } else if (std.mem.eql(u8, arg, "--http") and i + 1 < args.len) {
            i += 1;
            http_spec = args[i];
        } else if (std.mem.startsWith(u8, arg, "--http=")) {
            http_spec = arg["--http=".len..];
        } else if (std.mem.eql(u8, arg, "--port") and i + 1 < args.len) {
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
        } else if (std.mem.eql(u8, arg, "--host") and i + 1 < args.len) {
            i += 1;
            host_opt = args[i];
        } else if (std.mem.eql(u8, arg, "--model") and i + 1 < args.len) {
            i += 1;
            defaults.model = args[i];
        } else if (std.mem.eql(u8, arg, "--provider") and i + 1 < args.len) {
            i += 1;
            defaults.provider = args[i];
        } else if (std.mem.eql(u8, arg, "--api-base") and i + 1 < args.len) {
            i += 1;
            defaults.api_base = args[i];
        } else if (std.mem.eql(u8, arg, "--effort") and i + 1 < args.len) {
            i += 1;
            defaults.effort = args[i];
        } else if (std.mem.eql(u8, arg, "--shell-mode") and i + 1 < args.len) {
            i += 1;
            defaults.shell_mode = args[i];
        } else if (std.mem.eql(u8, arg, "--auth") and i + 1 < args.len) {
            i += 1;
            defaults.auth_mode = args[i];
        } else if (std.mem.eql(u8, arg, "--api-key-env") and i + 1 < args.len) {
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

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var mcp = try McpServer.init(allocator, io, home, environ_map, defaults);
    defer mcp.deinit();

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
            if (std.ascii.eqlIgnoreCase(host_opt, "localhost")) {
                break :blk .{ .ip4 = .loopback(p) };
            }
            break :blk Io.net.IpAddress.parse(host_opt, p) catch {
                const msg = try std.fmt.allocPrint(allocator, "hz mcp-serve: invalid --host '{s}'\n", .{host_opt});
                defer allocator.free(msg);
                writeStderr(io, msg);
                return 2;
            };
        };

        var http_srv = try HttpMcpServer.init(allocator, io, &mcp, bind_addr);
        defer http_srv.deinit();

        const notice = try std.fmt.allocPrint(
            allocator,
            "hz mcp-serve listening on http://127.0.0.1:{d}/mcp (protocol {s})\n",
            .{ http_srv.port(), PROTOCOL_VERSION },
        );
        defer allocator.free(notice);
        writeStderr(io, notice);

        http_srv.serve();
        return 0;
    }

    // Default: stdio NDJSON JSON-RPC 2.0 transport.
    return try runStdioLoop(allocator, io, &mcp);
}

// -------------------------------------------------------------------------
// Unit Tests
// -------------------------------------------------------------------------

fn testDrainHttpRequest(allocator: Allocator, io: Io, conn: Io.net.Stream) void {
    var parsed = http_server.readRequestFromStream(allocator, io, conn, .{}) catch return;
    parsed.deinit(allocator);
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
        try std.testing.expectEqualStrings("0.1.0", json_util.getString(info, "version").?);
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
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(url);
    var extra_hdrs: [2]std.http.Header = undefined;
    var extra_len: usize = 0;
    if (body_opt != null) {
        extra_hdrs[extra_len] = .{ .name = "Content-Type", .value = "application/json" };
        extra_len += 1;
    }
    if (session_id) |sid| {
        extra_hdrs[extra_len] = .{ .name = "Mcp-Session-Id", .value = sid };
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
    const status: u16 = @intFromEnum(resp.head.status);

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
