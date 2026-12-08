const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const cli = @import("cli.zig");
const http_server = @import("http_server.zig");
const signal_guard = @import("signal_guard.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const store = native.store;
const runner = native.runner;

pub const Value = json_util.Value;

pub const DEFAULT_HOST = "127.0.0.1";
pub const DEFAULT_PORT: u16 = 7842;
pub const MAX_SESSION_EVENTS: usize = 4096;
pub const MAX_CONCURRENT_CONNS: usize = 64;
pub const DEFAULT_WARM_IDLE_TTL_MS: u64 = 5 * 60 * 1000;
pub const DEFAULT_MAX_IDLE_SESSIONS: usize = 256;

const MAX_REQUEST_BODY_BYTES: usize = 16 * 1024 * 1024;
const SSE_WAIT_TIMEOUT_MS: i64 = 100;
const SSE_KEEPALIVE_INTERVAL_MS: i64 = 15_000;
const SWEEP_INTERVAL_MS: i64 = 1_000;
const SOCKET_RECV_TIMEOUT_S: f64 = 30.0;
const is_posix_server = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;
const SERVER_BUSY_BODY = "{\"error\":\"server_busy\"}\n";
const SERVER_BUSY_HTTP_RESPONSE = std.fmt.comptimePrint(
    "HTTP/1.1 503 Service Unavailable\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: {d}\r\n" ++
        "Connection: close\r\n\r\n" ++
        "{s}",
    .{ SERVER_BUSY_BODY.len, SERVER_BUSY_BODY },
);

pub const ServeFlags = struct {
    host: []const u8 = DEFAULT_HOST,
    port: u16 = DEFAULT_PORT,
    socket: ?[]const u8 = null,
    token: ?[]const u8 = null,
    allow_unauthenticated: bool = false,
    engine_plugin: ?[]const u8 = null,
    engine_config: ?[]const u8 = null,
    as_json: bool = false,
    show_help: bool = false,
};

pub fn requiresTokenForBind(flags: ServeFlags) bool {
    if (flags.socket != null) return false;
    if (flags.allow_unauthenticated) return false;
    if (flags.token) |t| {
        if (t.len > 0) return false;
    }
    return !native.net_util.isLoopbackHost(flags.host);
}

pub fn parseServeFlags(args: []const []const u8) error{ InvalidFlag, InvalidPort, MissingValue }!ServeFlags {
    var flags = ServeFlags{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            flags.show_help = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            flags.as_json = true;
        } else if (std.mem.eql(u8, a, "--allow-unauthenticated")) {
            flags.allow_unauthenticated = true;
        } else if (std.mem.eql(u8, a, "--host")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            flags.host = args[i];
        } else if (std.mem.eql(u8, a, "--port")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            flags.port = std.fmt.parseInt(u16, args[i], 10) catch return error.InvalidPort;
        } else if (std.mem.eql(u8, a, "--socket")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            flags.socket = args[i];
        } else if (std.mem.eql(u8, a, "--token")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            flags.token = args[i];
        } else if (std.mem.eql(u8, a, "--engine-plugin")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            flags.engine_plugin = args[i];
        } else if (std.mem.eql(u8, a, "--engine-config")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            flags.engine_config = args[i];
        } else {
            return error.InvalidFlag;
        }
    }
    return flags;
}

pub fn printServeUsage(w: *Io.Writer) !void {
    try w.writeAll(
        \\Usage: hz serve [options]
        \\
        \\Multi-session HTTP+SSE / AF_UNIX agent daemon.
        \\
        \\Options:
        \\  --host ADDR              Bind address for TCP listener (default: 127.0.0.1)
        \\  --port N                 TCP port (default: 7842; 0 for ephemeral port)
        \\  --socket PATH            Listen on AF_UNIX socket instead of TCP (mode 0600)
        \\  --token SECRET           Require Authorization: Bearer <SECRET> (except GET /health)
        \\  --allow-unauthenticated  Allow binding non-loopback host without --token
        \\  --engine-plugin PATH     Load one shared C-ABI engine plugin (.dylib/.so) for all sessions
        \\  --engine-config JSON     JSON config passed to --engine-plugin
        \\  --json                   Print single JSON readiness line to stdout
        \\  -h, --help               Show this help
        \\
    );
}

// =============================================================================
// Event Log & Managed Session
// =============================================================================

pub const RecordedEvent = struct {
    seq: u64,
    turn_gen: u64,
    kind: []u8,
    data_json: []u8,
    is_terminal: bool = false,

    pub fn deinit(self: *RecordedEvent, allocator: Allocator) void {
        allocator.free(self.kind);
        allocator.free(self.data_json);
    }
};

pub const ManagedSession = struct {
    allocator: Allocator,
    io: Io,
    id: []u8,
    dir: []u8,
    cwd: []u8 = &.{},
    running: std.atomic.Value(bool) = .init(false),
    control: runner.RunControl,

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    events: std.ArrayList(RecordedEvent) = .empty,
    events_head: usize = 0,
    max_events: usize = MAX_SESSION_EVENTS,
    dropped_through_seq: u64 = 0,
    next_seq: u64 = 1,
    next_seq_hint: std.atomic.Value(u64) = .init(1),
    turn_gen: u64 = 0,
    cancel_requested_gen: std.atomic.Value(u64) = .init(0),
    last_status: harness.SessionStatus = .idle,
    last_summary: []u8 = &.{},
    worker: ?std.Thread = null,
    worker_finished: bool = false,
    /// Persistent warm runner state (live `Session`, HTTP/WS keep-alive, persistent shell)
    /// lazily initialized on first turn and evicted after `DaemonHub.warm_idle_ttl_ms`.
    /// Heap-allocated so its address never moves after `init` and can be deinited outside locks.
    warm: ?*runner.WarmSession = null,
    /// Protected by `DaemonHub.mutex`. Counts active borrowers (HTTP handlers, SSE streams,
    /// worker joiners) so idle session eviction never destroys a session while referenced.
    active_refs: usize = 0,
    last_access_seq: std.atomic.Value(u64) = .init(0),

    pub fn init(allocator: Allocator, io: Io, id: []const u8, dir: []const u8, cwd_opt: ?[]const u8) !*ManagedSession {
        const self = try allocator.create(ManagedSession);
        errdefer allocator.destroy(self);

        const id_dup = try allocator.dupe(u8, id);
        errdefer allocator.free(id_dup);
        const dir_dup = try allocator.dupe(u8, dir);
        errdefer allocator.free(dir_dup);
        const cwd_dup: []u8 = if (cwd_opt) |c|
            (if (c.len > 0) try allocator.dupe(u8, c) else &.{})
        else
            readSessionCwd(allocator, io, dir);
        errdefer if (cwd_dup.len > 0) allocator.free(cwd_dup);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .id = id_dup,
            .dir = dir_dup,
            .cwd = cwd_dup,
            .control = runner.RunControl.init(allocator, io),
        };
        return self;
    }

    fn readSessionCwd(allocator: Allocator, io: Io, dir: []const u8) []u8 {
        const sjson_path = std.fmt.allocPrint(allocator, "{s}/session.json", .{dir}) catch return &.{};
        defer allocator.free(sjson_path);
        const raw = store.readFileAllocAuto(allocator, io, sjson_path, 256 * 1024) catch return &.{};
        defer allocator.free(raw);
        var parsed = json_util.parse(allocator, raw) catch return &.{};
        defer parsed.deinit();
        const cwd_val = json_util.getString(parsed.value, "cwd") orelse return &.{};
        if (cwd_val.len == 0) return &.{};
        return allocator.dupe(u8, cwd_val) catch &.{};
    }

    pub fn deinit(self: *ManagedSession) void {
        self.requestCancel();
        if (self.worker) |w| {
            w.join();
            self.worker = null;
            self.worker_finished = false;
        }
        if (self.warm) |w| {
            w.deinit();
            self.allocator.destroy(w);
            self.warm = null;
        }
        self.control.deinit();
        for (self.events.items) |*ev| ev.deinit(self.allocator);
        self.events.deinit(self.allocator);
        if (self.last_summary.len > 0) self.allocator.free(self.last_summary);
        if (self.cwd.len > 0) self.allocator.free(self.cwd);
        self.allocator.free(self.id);
        self.allocator.free(self.dir);
    }

    /// Detaches a finished turn worker thread under `self.mutex` without blocking.
    pub fn takeFinishedWorker(self: *ManagedSession) ?std.Thread {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.worker_finished and !self.running.load(.seq_cst)) {
            if (self.worker) |w| {
                self.worker = null;
                self.worker_finished = false;
                return w;
            }
        }
        return null;
    }

    /// Reaps a completed turn worker thread outside `self.mutex` (no-op if still running or already reaped).
    pub fn reapFinishedWorker(self: *ManagedSession) void {
        if (self.takeFinishedWorker()) |w| {
            w.join();
        }
    }

    pub fn requestCancel(self: *ManagedSession) void {
        self.mutex.lockUncancelable(self.io);
        const gen = self.turn_gen;
        self.mutex.unlock(self.io);
        if (gen > 0) {
            self.cancel_requested_gen.store(gen, .seq_cst);
        }
        self.control.cancel();
    }

    pub fn wakeSubscribers(self: *ManagedSession) void {
        self.mutex.lockUncancelable(self.io);
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    pub fn retainedCount(self: *const ManagedSession) usize {
        return self.events.items.len;
    }

    pub fn oldestRetainedSeq(self: *const ManagedSession) u64 {
        if (self.events.items.len == 0) return self.next_seq;
        return self.events.items[self.events_head].seq;
    }

    fn eventAtLogical(self: *const ManagedSession, logical_idx: usize) *const RecordedEvent {
        const len = self.events.items.len;
        const phys = (self.events_head + logical_idx) % len;
        return &self.events.items[phys];
    }

    fn nextEventAfter(self: *const ManagedSession, last_sent_seq: u64) ?*const RecordedEvent {
        const len = self.events.items.len;
        if (len == 0) return null;
        const first_seq = self.events.items[self.events_head].seq;
        const last_seq = self.eventAtLogical(len - 1).seq;
        if (last_sent_seq >= last_seq) return null;
        if (last_sent_seq < first_seq) return self.eventAtLogical(0);

        const offset: usize = @intCast(last_sent_seq - first_seq + 1);
        if (offset < len) {
            const ev = self.eventAtLogical(offset);
            if (ev.seq == last_sent_seq + 1) return ev;
        }
        for (0..len) |i| {
            const ev = self.eventAtLogical(i);
            if (ev.seq > last_sent_seq) return ev;
        }
        return null;
    }

    fn formatEventJson(
        allocator: Allocator,
        seq: u64,
        kind: []const u8,
        write_fields_fn: anytype,
        ctx: anytype,
        suffix_offset_out: *usize,
    ) ![]u8 {
        var out: Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;

        try w.print("{{\"seq\":{d}", .{seq});
        suffix_offset_out.* = out.written().len;
        try w.writeAll(",\"type\":");
        try std.json.Stringify.value(kind, .{}, w);
        try write_fields_fn(allocator, w, ctx);
        try w.writeByte('}');
        return out.toOwnedSlice();
    }

    fn rewriteEventSeq(
        allocator: Allocator,
        seq: u64,
        suffix: []const u8,
        suffix_offset_out: *usize,
    ) ![]u8 {
        var out: Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;

        try w.print("{{\"seq\":{d}", .{seq});
        suffix_offset_out.* = out.written().len;
        try w.writeAll(suffix);
        return out.toOwnedSlice();
    }

    pub fn pushEvent(
        self: *ManagedSession,
        turn_gen: u64,
        kind: []const u8,
        write_fields_fn: anytype,
        ctx: anytype,
        is_terminal: bool,
    ) void {
        // Format JSON directly via `Io.Writer.Allocating` + `std.json.Stringify.value`
        // completely OUTSIDE `self.mutex` (zero DOM / ArenaAllocator, zero mutex contention
        // during serialization), acquiring `self.mutex` only for O(1) ring append + broadcast.
        var expected_seq = self.next_seq_hint.load(.acquire);
        var suffix_offset: usize = 0;
        var data_json = formatEventJson(self.allocator, expected_seq, kind, write_fields_fn, ctx, &suffix_offset) catch return;
        var data_owned = true;
        defer if (data_owned) self.allocator.free(data_json);

        const kind_dup = self.allocator.dupe(u8, kind) catch return;
        var kind_owned = true;
        defer if (kind_owned) self.allocator.free(kind_dup);

        var evicted: ?RecordedEvent = null;
        defer if (evicted) |*ev| ev.deinit(self.allocator);

        self.mutex.lockUncancelable(self.io);
        var retries: u8 = 0;
        while (self.next_seq != expected_seq and retries < 8) : (retries += 1) {
            const actual_seq = self.next_seq;
            self.mutex.unlock(self.io);

            var new_offset: usize = 0;
            const rebuilt = rewriteEventSeq(self.allocator, actual_seq, data_json[suffix_offset..], &new_offset) catch return;
            self.allocator.free(data_json);
            data_json = rebuilt;
            suffix_offset = new_offset;
            expected_seq = actual_seq;

            self.mutex.lockUncancelable(self.io);
        }
        defer self.mutex.unlock(self.io);

        if (self.next_seq != expected_seq) {
            var new_offset: usize = 0;
            const rebuilt = rewriteEventSeq(self.allocator, self.next_seq, data_json[suffix_offset..], &new_offset) catch return;
            self.allocator.free(data_json);
            data_json = rebuilt;
            expected_seq = self.next_seq;
        }

        const seq = self.next_seq;
        const new_ev: RecordedEvent = .{
            .seq = seq,
            .turn_gen = turn_gen,
            .kind = kind_dup,
            .data_json = data_json,
            .is_terminal = is_terminal,
        };
        const cap = @max(@as(usize, 1), self.max_events);

        if (self.events.items.len < cap and self.events_head == 0) {
            self.events.append(self.allocator, new_ev) catch return;
        } else if (self.events.items.len == cap) {
            // Steady-state O(1) ring eviction: swap oldest slot out and free it OUTSIDE `self.mutex`.
            const oldest = &self.events.items[self.events_head];
            self.dropped_through_seq = oldest.seq;
            evicted = oldest.*;
            oldest.* = new_ev;
            self.events_head = (self.events_head + 1) % cap;
        } else {
            // Defensive path when `max_events` was changed after events were already appended.
            if (self.events_head > 0) {
                std.mem.rotate(RecordedEvent, self.events.items, self.events_head);
                self.events_head = 0;
            }
            while (self.events.items.len >= cap) {
                var oldest = self.events.orderedRemove(0);
                self.dropped_through_seq = oldest.seq;
                oldest.deinit(self.allocator);
            }
            self.events.append(self.allocator, new_ev) catch return;
        }
        data_owned = false;
        kind_owned = false;
        self.next_seq = seq + 1;
        self.next_seq_hint.store(self.next_seq, .release);
        self.cond.broadcast(self.io);
    }

    pub fn recordHarnessEvent(self: *ManagedSession, turn_gen: u64, ev: *const harness.HarnessEvent) void {
        const kind: []const u8 = switch (ev.kind) {
            .stream_text_delta => "text",
            .stream_reasoning_delta => "reasoning",
            .stream_reasoning_added => "reasoning_added",
            .stream_reasoning_done => "reasoning_done",
            .model_call => "model_call",
            .tool_start => "tool_start",
            .tool_end => "tool_end",
            .transcript_edit => "context_edit",
            .retry => "retry",
            .transport_fallback => "transport_fallback",
            .compaction_start => "compaction_start",
            .compaction => "compaction",
            .compaction_failed => "compaction_failed",
            .delivered => "delivered",
            .log => "log",
        };

        const Fill = struct {
            fn write(alloc: Allocator, w: *Io.Writer, e: *const harness.HarnessEvent) !void {
                try w.print(",\"turn\":{d}", .{e.turn});
                switch (e.kind) {
                    .stream_text_delta, .stream_reasoning_delta => {
                        try w.writeAll(",\"delta\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                    },
                    .stream_reasoning_added, .stream_reasoning_done, .model_call => {},
                    .tool_start => {
                        try w.writeAll(",\"name\":");
                        try std.json.Stringify.value(e.tool_name, .{}, w);
                        if (e.tool_call_id.len > 0) {
                            try w.writeAll(",\"call_id\":");
                            try std.json.Stringify.value(e.tool_call_id, .{}, w);
                        }
                        try w.writeAll(",\"args\":");
                        if (json_util.parse(alloc, e.tool_args_json)) |parsed_val| {
                            var p = parsed_val;
                            defer p.deinit();
                            try json_util.writeJsonValue(w, p.value, false, 0, 0);
                        } else |_| {
                            try std.json.Stringify.value(e.tool_args_json, .{}, w);
                        }
                    },
                    .tool_end => {
                        try w.writeAll(",\"name\":");
                        try std.json.Stringify.value(e.tool_name, .{}, w);
                        if (e.tool_call_id.len > 0) {
                            try w.writeAll(",\"call_id\":");
                            try std.json.Stringify.value(e.tool_call_id, .{}, w);
                        }
                        try w.writeAll(",\"result\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                    },
                    .transcript_edit => {
                        try w.writeAll(",\"when\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                        try w.print(",\"before\":{d},\"after\":{d}", .{ e.items_before, e.items_after });
                    },
                    .retry => {
                        try w.writeAll(",\"reason\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                        try w.print(",\"attempt\":{d},\"wait_ms\":{d}", .{ e.attempt, e.wait_ms });
                        if (e.layer) |l| {
                            try w.writeAll(",\"layer\":");
                            try std.json.Stringify.value(l.toString(), .{}, w);
                        }
                    },
                    .transport_fallback => {
                        try w.writeAll(",\"detail\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                    },
                    .compaction_start => {
                        if (e.tokens_before) |tb| try w.print(",\"tokens_before\":{d}", .{tb});
                        try w.writeAll(",\"reason\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                    },
                    .compaction => {
                        if (e.tokens_before) |tb| try w.print(",\"tokens_before\":{d}", .{tb});
                        if (e.tokens_after_est) |ta| try w.print(",\"estimated_tokens_after\":{d}", .{ta});
                    },
                    .compaction_failed => {
                        try w.writeAll(",\"error\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                    },
                    .delivered => {
                        try w.writeAll(",\"text\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                        try w.writeAll(if (e.steered) ",\"steered\":true" else ",\"steered\":false");
                    },
                    .log => {
                        try w.writeAll(",\"text\":");
                        try std.json.Stringify.value(e.text, .{}, w);
                    },
                }
            }
        };

        self.pushEvent(turn_gen, kind, Fill.write, ev, false);
    }

    pub fn recordTurnEnd(
        self: *ManagedSession,
        turn_gen: u64,
        status: harness.SessionStatus,
        summary: []const u8,
        model: []const u8,
        meta: core.meter.Meta,
        err_name: ?[]const u8,
    ) void {
        // Update status & summary under lock, then append terminal turn_end event.
        self.mutex.lockUncancelable(self.io);
        self.last_status = status;
        if (self.last_summary.len > 0) self.allocator.free(self.last_summary);
        self.last_summary = if (summary.len > 0)
            (self.allocator.dupe(u8, summary) catch &.{})
        else
            &.{};
        self.mutex.unlock(self.io);

        const EndCtx = struct {
            session_id: []const u8,
            status: harness.SessionStatus,
            summary: []const u8,
            model: []const u8,
            meta: core.meter.Meta,
            err_name: ?[]const u8,
        };
        const Fill = struct {
            fn write(_: Allocator, w: *Io.Writer, c: EndCtx) !void {
                try w.writeAll(",\"session_id\":");
                try std.json.Stringify.value(c.session_id, .{}, w);
                try w.writeAll(",\"status\":");
                try std.json.Stringify.value(c.status.toString(), .{}, w);
                try w.writeAll(",\"summary\":");
                try std.json.Stringify.value(c.summary, .{}, w);
                if (c.model.len > 0) {
                    try w.writeAll(",\"model\":");
                    try std.json.Stringify.value(c.model, .{}, w);
                }
                if (c.err_name) |en| {
                    try w.writeAll(",\"error\":");
                    try std.json.Stringify.value(en, .{}, w);
                }
                try w.print(
                    ",\"usage\":{{\"turn\":{d},\"model_calls\":{d},\"tool_calls\":{d},\"bash_calls\":{d}," ++
                        "\"input_tokens\":{d},\"cached_tokens\":{d},\"cache_write_tokens\":{d}," ++
                        "\"output_tokens\":{d},\"reasoning_tokens\":{d},\"cost_usd\":",
                    .{
                        c.meta.turn,
                        c.meta.model_calls,
                        c.meta.tool_calls,
                        c.meta.bash_calls,
                        c.meta.input_tokens,
                        c.meta.cached_tokens,
                        c.meta.cache_write_tokens,
                        c.meta.output_tokens,
                        c.meta.reasoning_tokens,
                    },
                );
                try json_util.writeCompactFloat(w, c.meta.cost_usd);
                try w.writeByte('}');
            }
        };

        self.pushEvent(turn_gen, "turn_end", Fill.write, EndCtx{
            .session_id = self.id,
            .status = status,
            .summary = summary,
            .model = model,
            .meta = meta,
            .err_name = err_name,
        }, true);
    }
};

// =============================================================================
// DaemonHub (reusable in unit tests without spawning a subprocess)
// =============================================================================

pub const DaemonHub = struct {
    allocator: Allocator,
    io: Io,
    home: []u8,
    environ_map: ?*const std.process.Environ.Map = null,
    token: ?[]u8 = null,
    shared_engine: ?*native.engine_plugin.SharedEngine = null,

    mutex: Io.Mutex = .init,
    sessions: std.StringHashMap(*ManagedSession),
    shutting_down: std.atomic.Value(bool) = .init(false),
    warm_idle_ttl_ms: u64 = DEFAULT_WARM_IDLE_TTL_MS,
    max_idle_sessions: usize = DEFAULT_MAX_IDLE_SESSIONS,
    access_seq: std.atomic.Value(u64) = .init(0),
    last_sweep_ms: std.atomic.Value(i64) = .init(0),

    pub fn init(
        allocator: Allocator,
        io: Io,
        home: []const u8,
        environ_map: ?*const std.process.Environ.Map,
        token: ?[]const u8,
    ) !DaemonHub {
        const home_dup = try allocator.dupe(u8, home);
        errdefer allocator.free(home_dup);
        const tok_dup: ?[]u8 = if (token) |t|
            (if (t.len > 0) try allocator.dupe(u8, t) else null)
        else
            null;
        errdefer if (tok_dup) |td| allocator.free(td);

        return .{
            .allocator = allocator,
            .io = io,
            .home = home_dup,
            .environ_map = environ_map,
            .token = tok_dup,
            .sessions = std.StringHashMap(*ManagedSession).init(allocator),
        };
    }

    pub fn deinit(self: *DaemonHub) void {
        self.shutting_down.store(true, .seq_cst);
        self.wakeAllSubscribers();
        self.joinAllWorkers();

        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.sessions.deinit();
        if (self.token) |t| self.allocator.free(t);
        self.allocator.free(self.home);
    }

    pub fn sessionCount(self: *DaemonHub) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.sessions.count();
    }

    pub fn wakeAllSubscribers(self: *DaemonHub) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var it = self.sessions.valueIterator();
        while (it.next()) |s_ptr| {
            s_ptr.*.wakeSubscribers();
        }
    }

    pub fn cancelAll(self: *DaemonHub) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var it = self.sessions.valueIterator();
        while (it.next()) |s_ptr| {
            s_ptr.*.requestCancel();
        }
    }

    pub fn joinAllWorkers(self: *DaemonHub) void {
        // Pass 1: cancel ALL sessions first so no worker can block or re-enter a shared engine
        // while we are joining another session's worker thread.
        self.cancelAll();

        // Cancel the shared engine after all sessions are marked cancelled so any in-flight
        // generation unwinds immediately and no session starts a new generation afterwards.
        if (self.shared_engine) |eng| {
            eng.cancel();
        }

        // Pass 2: join every session's worker thread without holding `self.mutex` across `join()`.
        while (true) {
            var next_worker: ?std.Thread = null;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                var it = self.sessions.valueIterator();
                while (it.next()) |s_ptr| {
                    const s = s_ptr.*;
                    s.mutex.lockUncancelable(self.io);
                    if (s.worker) |w| {
                        next_worker = w;
                        s.worker = null;
                        s.worker_finished = false;
                        s.mutex.unlock(self.io);
                        break;
                    }
                    s.mutex.unlock(self.io);
                }
            }
            if (next_worker) |w| {
                w.join();
            } else {
                break;
            }
        }
    }

    pub fn isAuthorized(self: *const DaemonHub, auth_header: ?[]const u8) bool {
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

    fn touchSession(self: *DaemonHub, sess: *ManagedSession) void {
        const seq = self.access_seq.fetchAdd(1, .monotonic) + 1;
        sess.last_access_seq.store(seq, .release);
    }

    pub fn getManagedSession(self: *DaemonHub, id: []const u8) ?*ManagedSession {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.sessions.get(id);
    }

    /// Acquires a pinned reference to a managed session (`active_refs += 1` under `self.mutex`),
    /// preventing idle session eviction while the caller uses it. Caller must call `releaseSession`.
    fn acquireSession(self: *DaemonHub, id: []const u8) !?*ManagedSession {
        return self.getOrLoadSessionInternal(id, true);
    }

    fn releaseSession(self: *DaemonHub, sess: *ManagedSession) void {
        self.mutex.lockUncancelable(self.io);
        std.debug.assert(sess.active_refs > 0);
        sess.active_refs -= 1;
        self.touchSession(sess);
        self.mutex.unlock(self.io);
    }

    /// Looks up a managed session in memory, or lazily attaches one from `<home>/sessions/<id>` if present on disk.
    pub fn getOrLoadSession(self: *DaemonHub, id: []const u8) !?*ManagedSession {
        return self.getOrLoadSessionInternal(id, false);
    }

    fn getOrLoadSessionInternal(self: *DaemonHub, id: []const u8, pin: bool) !?*ManagedSession {
        if (!isValidSessionId(id)) return null;

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.sessions.get(id)) |s| {
                if (pin) s.active_refs += 1;
                self.touchSession(s);
                return s;
            }
        }

        const sroot = try store.sessionsDir(self.allocator, self.home);
        defer self.allocator.free(sroot);
        const sdir = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ sroot, id });
        defer self.allocator.free(sdir);
        const sjson = try std.fmt.allocPrint(self.allocator, "{s}/session.json", .{sdir});
        defer self.allocator.free(sjson);
        if (!store.fileExists(self.io, sjson)) return null;

        var need_evict = false;
        const result: *ManagedSession = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.sessions.get(id)) |s| {
                if (pin) s.active_refs += 1;
                self.touchSession(s);
                break :blk s;
            }

            const managed = try ManagedSession.init(self.allocator, self.io, id, sdir, null);
            errdefer {
                managed.deinit();
                self.allocator.destroy(managed);
            }
            const key = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(key);
            if (pin) managed.active_refs = 1;
            self.touchSession(managed);
            try self.sessions.put(key, managed);
            need_evict = self.sessions.count() > self.max_idle_sessions;
            break :blk managed;
        };

        if (need_evict) {
            self.sweepMaintenanceExcluding(result);
        }
        return result;
    }

    pub const CreatedSession = struct {
        id: []const u8,
        path: []const u8,
        session: *ManagedSession,
    };

    pub fn createSession(
        self: *DaemonHub,
        cwd: []const u8,
        interactive: bool,
        overrides: cli.CliOverrides,
    ) !CreatedSession {
        return self.createSessionInternal(cwd, interactive, overrides, false);
    }

    fn createSessionInternal(
        self: *DaemonHub,
        cwd: []const u8,
        interactive: bool,
        overrides: cli.CliOverrides,
        pin: bool,
    ) !CreatedSession {
        const cfg_json = try cli.buildSessionConfigJson(
            self.allocator,
            self.io,
            self.home,
            cwd,
            self.environ_map,
            overrides,
        );
        defer self.allocator.free(cfg_json);

        const sdir = try store.createSessionDir(self.allocator, self.io, self.home, cwd, interactive, cfg_json);
        defer self.allocator.free(sdir);

        const sid = std.fs.path.basename(std.mem.trimEnd(u8, sdir, "/"));
        const managed = try ManagedSession.init(self.allocator, self.io, sid, sdir, cwd);
        errdefer {
            managed.deinit();
            self.allocator.destroy(managed);
        }

        var need_evict = false;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const key = try self.allocator.dupe(u8, sid);
            errdefer self.allocator.free(key);
            if (pin) managed.active_refs = 1;
            self.touchSession(managed);
            try self.sessions.put(key, managed);
            need_evict = self.sessions.count() > self.max_idle_sessions;
        }

        if (need_evict) {
            self.sweepMaintenanceExcluding(managed);
        }

        return .{
            .id = managed.id,
            .path = managed.dir,
            .session = managed,
        };
    }

    /// Rate-limited maintenance hook safe to invoke from `serveLoop` and HTTP handlers.
    pub fn maybePeriodicSweep(self: *DaemonHub) void {
        const now = store.nowMs(self.io);
        const prev = self.last_sweep_ms.load(.monotonic);
        if (now - prev < SWEEP_INTERVAL_MS) return;
        if (self.last_sweep_ms.cmpxchgStrong(prev, now, .acq_rel, .monotonic) == null) {
            self.sweepMaintenance();
        }
    }

    /// Reaps finished turn worker threads, evicts idle-expired `WarmSession`s, and enforces
    /// `max_idle_sessions` by evicting the least-recently-used unreferenced idle sessions.
    /// Never holds `self.mutex` or `sess.mutex` across `Thread.join()`, `WarmSession.deinit()`,
    /// or `ManagedSession.deinit()`.
    pub fn sweepMaintenance(self: *DaemonHub) void {
        self.sweepMaintenanceExcluding(null);
    }

    fn sweepMaintenanceExcluding(self: *DaemonHub, exclude: ?*const ManagedSession) void {
        // 1. Reap completed turn worker threads outside locks (pinning `active_refs` during join).
        const WorkerJoin = struct { sess: *ManagedSession, thread: std.Thread };
        var pass: usize = 0;
        while (pass < 64) : (pass += 1) {
            var batch: [16]WorkerJoin = undefined;
            var batch_len: usize = 0;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                var it = self.sessions.valueIterator();
                while (it.next()) |s_ptr| {
                    const s = s_ptr.*;
                    s.mutex.lockUncancelable(self.io);
                    if (s.worker_finished and !s.running.load(.seq_cst)) {
                        if (s.worker) |w| {
                            s.worker = null;
                            s.worker_finished = false;
                            s.active_refs += 1;
                            batch[batch_len] = .{ .sess = s, .thread = w };
                            batch_len += 1;
                        }
                    }
                    s.mutex.unlock(self.io);
                    if (batch_len == batch.len) break;
                }
            }
            if (batch_len == 0) break;
            for (batch[0..batch_len]) |item| {
                item.thread.join();
                self.releaseSession(item.sess);
            }
            if (batch_len < batch.len) break;
        }

        // 2. Evict idle-expired `WarmSession`s outside locks.
        pass = 0;
        while (pass < 64) : (pass += 1) {
            var expired: [16]*runner.WarmSession = undefined;
            var expired_len: usize = 0;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                var it = self.sessions.valueIterator();
                while (it.next()) |s_ptr| {
                    const s = s_ptr.*;
                    s.mutex.lockUncancelable(self.io);
                    if (!s.running.load(.seq_cst) and s.worker == null) {
                        if (s.warm) |w| {
                            if (w.isIdleExpired(self.io, self.warm_idle_ttl_ms)) {
                                s.warm = null;
                                expired[expired_len] = w;
                                expired_len += 1;
                            }
                        }
                    }
                    s.mutex.unlock(self.io);
                    if (expired_len == expired.len) break;
                }
            }
            if (expired_len == 0) break;
            for (expired[0..expired_len]) |w| {
                w.deinit();
                self.allocator.destroy(w);
            }
            if (expired_len < expired.len) break;
        }

        // 3. Evict least-recently-used unreferenced idle sessions beyond `max_idle_sessions`.
        pass = 0;
        while (pass < 64) : (pass += 1) {
            var victims: [16]*ManagedSession = undefined;
            var victims_len: usize = 0;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);

                while (victims_len < victims.len) {
                    var idle_count: usize = 0;
                    var oldest_key: ?[]const u8 = null;
                    var oldest_seq: u64 = std.math.maxInt(u64);

                    var it = self.sessions.iterator();
                    while (it.next()) |entry| {
                        const s = entry.value_ptr.*;
                        if (s.active_refs > 0) continue;
                        s.mutex.lockUncancelable(self.io);
                        const is_idle = !s.running.load(.seq_cst) and s.worker == null;
                        s.mutex.unlock(self.io);
                        if (!is_idle) continue;

                        idle_count += 1;
                        if (exclude != null and s == exclude.?) continue;
                        const seq = s.last_access_seq.load(.acquire);
                        if (oldest_key == null or seq < oldest_seq) {
                            oldest_key = entry.key_ptr.*;
                            oldest_seq = seq;
                        }
                    }

                    if (idle_count <= self.max_idle_sessions) break;
                    const vkey = oldest_key orelse break;
                    if (self.sessions.fetchRemove(vkey)) |kv| {
                        self.allocator.free(kv.key);
                        victims[victims_len] = kv.value;
                        victims_len += 1;
                    } else {
                        break;
                    }
                }
            }
            if (victims_len == 0) break;
            for (victims[0..victims_len]) |s| {
                s.deinit();
                self.allocator.destroy(s);
            }
            if (victims_len < victims.len) break;
        }
    }

    const TurnWorkerCtx = struct {
        hub: *DaemonHub,
        session: *ManagedSession,
        turn_gen: u64,
        text: []u8,
        images_json: ?[]u8,
        steerable: bool,
        model_override: ?[]u8,
        effort_override: ?[]u8,
        speed_override: ?[]u8,
        service_tier_override: ?[]u8,
        shell_mode_override: ?core.prompt.ShellMode,
        ws_mode_override: ?harness.WsMode,
        persist_mode_override: ?store.PersistMode,
        parallel_tools_override: ?u8,

        fn deinit(self: *TurnWorkerCtx, allocator: Allocator) void {
            allocator.free(self.text);
            if (self.images_json) |im| allocator.free(im);
            if (self.model_override) |m| allocator.free(m);
            if (self.effort_override) |e| allocator.free(e);
            if (self.speed_override) |sp| allocator.free(sp);
            if (self.service_tier_override) |st| allocator.free(st);
            allocator.destroy(self);
        }
    };

    const SessionSinkBridge = struct {
        session: *ManagedSession,
        turn_gen: u64,

        fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
            const self: *SessionSinkBridge = @ptrCast(@alignCast(ctx_ptr));
            self.session.recordHarnessEvent(self.turn_gen, ev);
        }
    };

    fn turnWorkerMain(wctx: *TurnWorkerCtx) void {
        const hub = wctx.hub;
        const sess = wctx.session;
        const my_gen = wctx.turn_gen;

        defer {
            wctx.deinit(hub.allocator);
            hub.touchSession(sess);
            sess.mutex.lockUncancelable(hub.io);
            sess.running.store(false, .seq_cst);
            sess.worker_finished = true;
            sess.cond.broadcast(hub.io);
            sess.mutex.unlock(hub.io);
        }

        if (sess.cancel_requested_gen.load(.seq_cst) >= my_gen or hub.shutting_down.load(.seq_cst)) {
            sess.recordTurnEnd(my_gen, .interrupted, "Interrupted.", "", .{}, null);
            return;
        }

        // Lazily initialize `WarmSession` on first turn (exclusive ownership while `sess.running == true`).
        const warm_ptr: ?*runner.WarmSession = blk: {
            sess.mutex.lockUncancelable(hub.io);
            const existing = sess.warm;
            sess.mutex.unlock(hub.io);
            if (existing) |w| break :blk w;

            const w = hub.allocator.create(runner.WarmSession) catch break :blk null;
            w.* = runner.WarmSession.init(hub.allocator, hub.io, hub.environ_map, sess.dir) catch {
                hub.allocator.destroy(w);
                break :blk null;
            };
            sess.mutex.lockUncancelable(hub.io);
            sess.warm = w;
            sess.mutex.unlock(hub.io);
            break :blk w;
        };
        defer if (warm_ptr) |w| w.touch(hub.io);

        var bridge = SessionSinkBridge{
            .session = sess,
            .turn_gen = my_gen,
        };
        const sink = runner.EventSink{
            .ctx = @ptrCast(&bridge),
            .func = SessionSinkBridge.onEvent,
        };

        const res = runner.runSession(hub.allocator, hub.io, .{
            .session_dir = sess.dir,
            .home_dir = hub.home,
            .environ_map = hub.environ_map,
            .message = wctx.text,
            .images_json = wctx.images_json,
            .interactive = true,
            .steerable = wctx.steerable,
            .sink = sink,
            .control = &sess.control,
            .model_override = wctx.model_override,
            .effort_override = wctx.effort_override,
            .persist_mode_override = wctx.persist_mode_override,
            .ws_mode_override = wctx.ws_mode_override,
            .shell_mode_override = wctx.shell_mode_override,
            .parallel_tools_override = wctx.parallel_tools_override,
            .speed_override = wctx.speed_override,
            .service_tier_override = wctx.service_tier_override,
            .shared_engine = hub.shared_engine,
            .warm = warm_ptr,
        });

        if (res) |out_val| {
            var out = out_val;
            defer out.deinit(hub.allocator);
            sess.recordTurnEnd(my_gen, out.status, out.summary, out.model, out.meta, null);
        } else |err| {
            const ename = @errorName(err);
            sess.recordTurnEnd(my_gen, .@"error", ename, "", .{}, ename);
        }
    }

    pub const StartTurnOptions = struct {
        text: []const u8,
        images_json: ?[]const u8 = null,
        steerable: bool = false,
        model_override: ?[]const u8 = null,
        effort_override: ?[]const u8 = null,
        speed_override: ?[]const u8 = null,
        service_tier_override: ?[]const u8 = null,
        shell_mode_override: ?core.prompt.ShellMode = null,
        ws_mode_override: ?harness.WsMode = null,
        persist_mode_override: ?store.PersistMode = null,
        parallel_tools_override: ?u8 = null,
    };

    pub const StartTurnError = error{
        AlreadyRunning,
        OutOfMemory,
    } || std.Thread.SpawnError;

    pub fn startTurn(self: *DaemonHub, sess: *ManagedSession, opts: StartTurnOptions) StartTurnError!u64 {
        var prev_worker: ?std.Thread = null;
        var new_gen: u64 = 0;

        {
            sess.mutex.lockUncancelable(self.io);
            defer sess.mutex.unlock(self.io);

            if (sess.running.load(.seq_cst)) {
                return error.AlreadyRunning;
            }
            prev_worker = sess.worker;
            sess.worker = null;
            sess.worker_finished = false;

            sess.running.store(true, .seq_cst);
            sess.turn_gen += 1;
            new_gen = sess.turn_gen;
            sess.last_status = .running;
            sess.control.reset();
            self.touchSession(sess);
            sess.cond.broadcast(self.io);
        }

        // Join any completed previous worker thread outside `sess.mutex`.
        if (prev_worker) |pw| pw.join();

        const wctx = self.allocator.create(TurnWorkerCtx) catch |err| {
            sess.mutex.lockUncancelable(self.io);
            sess.running.store(false, .seq_cst);
            sess.last_status = .@"error";
            sess.cond.broadcast(self.io);
            sess.mutex.unlock(self.io);
            return err;
        };
        errdefer {
            sess.mutex.lockUncancelable(self.io);
            sess.running.store(false, .seq_cst);
            sess.last_status = .@"error";
            sess.cond.broadcast(self.io);
            sess.mutex.unlock(self.io);
        }

        var wctx_owned = true;
        wctx.* = .{
            .hub = self,
            .session = sess,
            .turn_gen = new_gen,
            .text = &.{},
            .images_json = null,
            .steerable = opts.steerable,
            .model_override = null,
            .effort_override = null,
            .speed_override = null,
            .service_tier_override = null,
            .shell_mode_override = opts.shell_mode_override,
            .ws_mode_override = opts.ws_mode_override,
            .persist_mode_override = opts.persist_mode_override,
            .parallel_tools_override = opts.parallel_tools_override,
        };
        errdefer if (wctx_owned) wctx.deinit(self.allocator);

        wctx.text = try self.allocator.dupe(u8, opts.text);
        if (opts.images_json) |im| wctx.images_json = try self.allocator.dupe(u8, im);
        if (opts.model_override) |m| wctx.model_override = try self.allocator.dupe(u8, m);
        if (opts.effort_override) |e| wctx.effort_override = try self.allocator.dupe(u8, e);
        if (opts.speed_override) |sp| wctx.speed_override = try self.allocator.dupe(u8, sp);
        if (opts.service_tier_override) |st| wctx.service_tier_override = try self.allocator.dupe(u8, st);

        // Hold `sess.mutex` while spawning & storing `sess.worker` so the worker thread
        // cannot clear `sess.running` before `sess.worker` is stored.
        sess.mutex.lockUncancelable(self.io);
        defer sess.mutex.unlock(self.io);

        const th = try std.Thread.spawn(.{}, turnWorkerMain, .{wctx});
        wctx_owned = false;
        sess.worker = th;
        sess.worker_finished = false;
        return new_gen;
    }

    /// Handles a single HTTP request over `std.http.Server.Request` (works over both TCP and `AF_UNIX`).
    pub fn handleHttpRequest(self: *DaemonHub, req: *std.http.Server.Request) void {
        self.handleHttpRequestWithFd(req, null);
    }

    pub fn handleHttpRequestWithFd(
        self: *DaemonHub,
        req: *std.http.Server.Request,
        client_fd: ?std.posix.fd_t,
    ) void {
        self.maybePeriodicSweep();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        // Snapshot all needed request head metadata & headers BEFORE reading body
        // (because `readerExpectContinue` invalidates `req.head` slices!).
        const head = http_server.RequestHeadSnapshot.snapshot(aa, req) catch {
            http_server.respondJsonBestEffort(req, .internal_server_error, false, "{\"error\":\"out of memory\"}");
            return;
        };

        const method = head.method;
        const keep_alive = head.keep_alive;
        // Body-less routes must never ask `std.http.Server.Request.respond` to drain an
        // uncapped request body via `discardRemaining()`, so disable keep-alive if a body
        // was declared on a route that does not read it.
        const bodyless_keep_alive = keep_alive and req.head.content_length == null and req.head.transfer_encoding == .none;
        const auth_header = head.header("authorization");
        const last_event_id = head.header("last-event-id");
        const path = http_server.normalizePath(head.path);
        const query = head.query;

        // 1. GET /health (exempt from bearer auth)
        if (std.mem.eql(u8, path, "/health")) {
            if (method != .GET and method != .HEAD) {
                http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}");
                return;
            }
            req.head.expect = null;
            self.routeHealth(aa, req, bodyless_keep_alive);
            return;
        }

        // 2. Bearer token enforcement on all other routes (close without draining unread body)
        if (!self.isAuthorized(auth_header)) {
            http_server.respondBestEffort(req, .unauthorized, false, &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "www-authenticate", .value = "Bearer" },
            }, "{\"error\":\"unauthorized\"}");
            return;
        }

        // 3. /sessions
        if (std.mem.eql(u8, path, "/sessions")) {
            switch (method) {
                .GET => {
                    req.head.expect = null;
                    self.routeListSessions(aa, req, query, bodyless_keep_alive);
                },
                .POST => {
                    const body = readBodyOrReply(aa, req) orelse return;
                    self.routeCreateSession(aa, req, body, keep_alive);
                },
                else => http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}"),
            }
            return;
        }

        // 4. /sessions/<id>[/<subroute>]
        const prefix = "/sessions/";
        if (std.mem.startsWith(u8, path, prefix)) {
            const rest = path[prefix.len..];
            if (rest.len == 0) {
                http_server.respondJsonBestEffort(req, .not_found, false, "{\"error\":\"not found\"}");
                return;
            }
            if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
                const sid = rest[0..slash];
                const sub = rest[slash + 1 ..];
                if (std.mem.eql(u8, sub, "turns")) {
                    if (method != .POST) {
                        http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}");
                        return;
                    }
                    const body = readBodyOrReply(aa, req) orelse return;
                    self.routeSubmitTurn(aa, req, sid, body, keep_alive);
                    return;
                }
                if (std.mem.eql(u8, sub, "steer")) {
                    if (method != .POST) {
                        http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}");
                        return;
                    }
                    const body = readBodyOrReply(aa, req) orelse return;
                    self.routeSteer(aa, req, sid, body, keep_alive);
                    return;
                }
                if (std.mem.eql(u8, sub, "cancel")) {
                    if (method != .POST) {
                        http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}");
                        return;
                    }
                    _ = readBodyOrReply(aa, req) orelse return;
                    self.routeCancel(req, sid, keep_alive);
                    return;
                }
                if (std.mem.eql(u8, sub, "events")) {
                    if (method != .GET) {
                        http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}");
                        return;
                    }
                    req.head.expect = null;
                    self.routeEvents(req, sid, query, last_event_id, client_fd);
                    return;
                }
                if (std.mem.eql(u8, sub, "transcript")) {
                    if (method != .GET) {
                        http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}");
                        return;
                    }
                    req.head.expect = null;
                    self.routeTranscript(aa, req, sid, bodyless_keep_alive);
                    return;
                }
                if (std.mem.eql(u8, sub, "config")) {
                    if (method != .PATCH and method != .PUT) {
                        http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}");
                        return;
                    }
                    const body = readBodyOrReply(aa, req) orelse return;
                    self.routeUpdateConfig(aa, req, sid, body, keep_alive);
                    return;
                }
                http_server.respondJsonBestEffort(req, .not_found, false, "{\"error\":\"not found\"}");
                return;
            } else {
                const sid = rest;
                if (method != .GET) {
                    http_server.respondJsonBestEffort(req, .method_not_allowed, false, "{\"error\":\"method not allowed\"}");
                    return;
                }
                req.head.expect = null;
                self.routeGetSession(aa, req, sid, bodyless_keep_alive);
                return;
            }
        }

        http_server.respondJsonBestEffort(req, .not_found, false, "{\"error\":\"not found\"}");
    }

    fn respondOom(req: *std.http.Server.Request) void {
        http_server.respondJsonBestEffort(req, .internal_server_error, false, "{\"error\":\"out of memory\"}");
    }

    fn routeHealth(self: *DaemonHub, aa: Allocator, req: *std.http.Server.Request, keep_alive: bool) void {
        var o: json_util.ObjectMap = .empty;
        json_util.putBool(aa, &o, "ok", true) catch {
            respondOom(req);
            return;
        };
        json_util.putString(aa, &o, "version", core.version) catch {
            respondOom(req);
            return;
        };
        json_util.putInt(aa, &o, "sessions", @intCast(self.sessionCount())) catch {
            respondOom(req);
            return;
        };
        const encoded = json_util.stringify(aa, Value{ .object = o }) catch {
            respondOom(req);
            return;
        };
        http_server.respondJsonBestEffort(req, .ok, keep_alive, encoded);
    }

    fn routeCreateSession(
        self: *DaemonHub,
        aa: Allocator,
        req: *std.http.Server.Request,
        body: []const u8,
        keep_alive: bool,
    ) void {
        var parsed_val: Value = .{ .object = .empty };
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len > 0) {
            parsed_val = json_util.parseLeaky(aa, trimmed) catch {
                http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"invalid JSON body\"}");
                return;
            };
            if (parsed_val != .object) {
                http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"expected JSON object\"}");
                return;
            }
        }

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd: []const u8 = blk: {
            if (json_util.getString(parsed_val, "cwd")) |c| {
                if (c.len > 0) break :blk c;
            }
            const n = std.process.currentPath(self.io, &cwd_buf) catch {
                break :blk ".";
            };
            break :blk cwd_buf[0..n];
        };

        var extra_headers: std.ArrayList(cli.HeaderKV) = .empty;
        if (json_util.getObject(parsed_val, "extra_headers")) |hdr_obj| {
            var it = hdr_obj.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* == .string) {
                    extra_headers.append(aa, .{
                        .name = e.key_ptr.*,
                        .value = e.value_ptr.string,
                    }) catch {
                        respondOom(req);
                        return;
                    };
                }
            }
        }

        const default_shared_engine_provider: []const u8 = if (comptime build_options.enable_chat)
            "openai-chat"
        else
            core.providers.mod.defaultEnabledProvider().toString();
        var overrides: cli.CliOverrides = .{ .headers = extra_headers.items };
        overrides.applyJson(parsed_val);
        if (self.shared_engine != null) {
            if (overrides.provider == null) overrides.provider = default_shared_engine_provider;
            if (overrides.auth_mode == null) overrides.auth_mode = "none";
        }
        const interactive = json_util.getBool(parsed_val, "interactive") orelse true;

        const created = self.createSessionInternal(cwd, interactive, overrides, true) catch |err| {
            if (err == error.UnknownProvider) {
                http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"unknown provider\"}");
                return;
            }
            var eo: json_util.ObjectMap = .empty;
            json_util.putString(aa, &eo, "error", @errorName(err)) catch {
                respondOom(req);
                return;
            };
            const ejson = json_util.stringify(aa, Value{ .object = eo }) catch {
                respondOom(req);
                return;
            };
            http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, ejson);
            return;
        };
        defer self.releaseSession(created.session);

        var o: json_util.ObjectMap = .empty;
        json_util.putString(aa, &o, "id", created.id) catch {
            respondOom(req);
            return;
        };
        json_util.putString(aa, &o, "path", created.path) catch {
            respondOom(req);
            return;
        };
        const encoded = json_util.stringify(aa, Value{ .object = o }) catch {
            respondOom(req);
            return;
        };
        http_server.respondJsonBestEffort(req, .created, keep_alive, encoded);
    }

    fn buildListSessionsJson(
        self: *DaemonHub,
        aa: Allocator,
        disk_list: []const store.SessionMetaSummary,
        filter_cwd: ?[]const u8,
    ) ![]u8 {
        var seen = std.StringHashMap(void).init(aa);
        var arr = json_util.Array.init(aa);

        for (disk_list) |ds| {
            try seen.put(ds.id, {});
            var item: json_util.ObjectMap = .empty;
            try json_util.putString(aa, &item, "id", ds.id);
            try json_util.putString(aa, &item, "path", ds.path);
            try json_util.putString(aa, &item, "cwd", ds.cwd);
            try json_util.putString(aa, &item, "created", ds.created);
            try json_util.putString(aa, &item, "title", ds.title);
            try json_util.putString(aa, &item, "model", ds.model);
            try json_util.putString(aa, &item, "provider", ds.provider);
            try json_util.putInt(aa, &item, "turns", @intCast(ds.turns));
            try json_util.putInt(aa, &item, "model_calls", @intCast(ds.model_calls));
            try json_util.putInt(aa, &item, "input_tokens", @intCast(ds.input_tokens));
            try json_util.putInt(aa, &item, "output_tokens", @intCast(ds.output_tokens));
            try json_util.putFloat(aa, &item, "cost_usd", ds.cost_usd);
            try json_util.putInt(aa, &item, "updated_s", ds.updated_s);

            var is_run = false;
            var st_str: []const u8 = "idle";
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.sessions.get(ds.id)) |ms| {
                    ms.mutex.lockUncancelable(self.io);
                    is_run = ms.running.load(.seq_cst);
                    st_str = if (is_run) "running" else ms.last_status.toString();
                    ms.mutex.unlock(self.io);
                }
            }
            try json_util.putBool(aa, &item, "running", is_run);
            try json_util.putString(aa, &item, "status", st_str);
            try arr.append(.{ .object = item });
        }

        // Also include any in-memory managed sessions not returned by disk scan,
        // respecting `filter_cwd` so filtered-out sessions are never re-added.
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            var mit = self.sessions.valueIterator();
            while (mit.next()) |ms_ptr| {
                const ms = ms_ptr.*;
                if (seen.contains(ms.id)) continue;
                if (filter_cwd) |fc| {
                    if (!std.mem.eql(u8, ms.cwd, fc)) continue;
                }
                var item: json_util.ObjectMap = .empty;
                try json_util.putString(aa, &item, "id", ms.id);
                try json_util.putString(aa, &item, "path", ms.dir);
                if (ms.cwd.len > 0) try json_util.putString(aa, &item, "cwd", ms.cwd);
                ms.mutex.lockUncancelable(self.io);
                const is_run = ms.running.load(.seq_cst);
                const st_str = if (is_run) "running" else ms.last_status.toString();
                ms.mutex.unlock(self.io);
                try json_util.putBool(aa, &item, "running", is_run);
                try json_util.putString(aa, &item, "status", st_str);
                try arr.append(.{ .object = item });
            }
        }

        var o: json_util.ObjectMap = .empty;
        try json_util.putValue(aa, &o, "sessions", .{ .array = arr });
        return json_util.stringify(aa, Value{ .object = o });
    }

    fn routeListSessions(
        self: *DaemonHub,
        aa: Allocator,
        req: *std.http.Server.Request,
        query: []const u8,
        keep_alive: bool,
    ) void {
        const filter_cwd = http_server.getQueryParamDecoded(aa, query, "cwd") catch {
            respondOom(req);
            return;
        };

        const disk_list = store.listSessions(self.allocator, self.io, self.home, filter_cwd) catch |err| {
            var eo: json_util.ObjectMap = .empty;
            json_util.putString(aa, &eo, "error", @errorName(err)) catch {
                respondOom(req);
                return;
            };
            const ejson = json_util.stringify(aa, Value{ .object = eo }) catch {
                respondOom(req);
                return;
            };
            http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, ejson);
            return;
        };
        defer {
            for (disk_list) |*s| s.deinit(self.allocator);
            self.allocator.free(disk_list);
        }

        const encoded = self.buildListSessionsJson(aa, disk_list, filter_cwd) catch {
            respondOom(req);
            return;
        };
        http_server.respondJsonBestEffort(req, .ok, keep_alive, encoded);
    }

    fn routeGetSession(
        self: *DaemonHub,
        aa: Allocator,
        req: *std.http.Server.Request,
        sid: []const u8,
        keep_alive: bool,
    ) void {
        const sess = (self.acquireSession(sid) catch {
            http_server.respondJsonBestEffort(req, .internal_server_error, false, "{\"error\":\"failed to load session\"}");
            return;
        }) orelse {
            http_server.respondJsonBestEffort(req, .not_found, false, "{\"error\":\"session not found\"}");
            return;
        };
        defer self.releaseSession(sess);

        sess.reapFinishedWorker();

        sess.mutex.lockUncancelable(self.io);
        const is_run = sess.running.load(.seq_cst);
        const status_str = if (is_run) "running" else sess.last_status.toString();
        const summary_dup = aa.dupe(u8, sess.last_summary) catch {
            sess.mutex.unlock(self.io);
            respondOom(req);
            return;
        };
        sess.mutex.unlock(self.io);

        var meta_val: Value = .{ .object = .empty };
        const meta_path = std.fmt.allocPrint(aa, "{s}/.state/meta.json", .{sess.dir}) catch {
            respondOom(req);
            return;
        };
        if (store.readFileAllocAuto(aa, self.io, meta_path, 4 * 1024 * 1024)) |mraw| {
            if (json_util.parseLeaky(aa, mraw)) |mv| {
                meta_val = mv;
            } else |err| {
                logServeWarning(self.io, "failed to parse session meta '{s}' ({s})\n", .{ meta_path, @errorName(err) });
            }
        } else |err| switch (err) {
            error.FileNotFound => {}, // Normal for newly created sessions before first turn.
            else => logServeWarning(self.io, "failed to read session meta '{s}' ({s})\n", .{ meta_path, @errorName(err) }),
        }

        var o: json_util.ObjectMap = .empty;
        json_util.putString(aa, &o, "id", sess.id) catch {
            respondOom(req);
            return;
        };
        json_util.putString(aa, &o, "path", sess.dir) catch {
            respondOom(req);
            return;
        };
        json_util.putBool(aa, &o, "running", is_run) catch {
            respondOom(req);
            return;
        };
        json_util.putString(aa, &o, "status", status_str) catch {
            respondOom(req);
            return;
        };
        json_util.putString(aa, &o, "summary", summary_dup) catch {
            respondOom(req);
            return;
        };
        json_util.putValue(aa, &o, "meta", meta_val) catch {
            respondOom(req);
            return;
        };
        const encoded = json_util.stringify(aa, Value{ .object = o }) catch {
            respondOom(req);
            return;
        };
        http_server.respondJsonBestEffort(req, .ok, keep_alive, encoded);
    }

    fn routeSubmitTurn(
        self: *DaemonHub,
        aa: Allocator,
        req: *std.http.Server.Request,
        sid: []const u8,
        body: []const u8,
        keep_alive: bool,
    ) void {
        const sess = (self.acquireSession(sid) catch {
            http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, "{\"error\":\"failed to load session\"}");
            return;
        }) orelse {
            http_server.respondJsonBestEffort(req, .not_found, keep_alive, "{\"error\":\"session not found\"}");
            return;
        };
        defer self.releaseSession(sess);

        const parsed = json_util.parseLeaky(aa, std.mem.trim(u8, body, " \t\r\n")) catch {
            http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"invalid JSON body\"}");
            return;
        };
        if (parsed != .object) {
            http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"expected JSON object\"}");
            return;
        }
        const text = json_util.getString(parsed, "text") orelse {
            http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"missing 'text' field\"}");
            return;
        };

        var images_json: ?[]const u8 = null;
        if (parsed.object.get("images")) |im| {
            if (im != .null) {
                images_json = json_util.stringify(aa, im) catch {
                    respondOom(req);
                    return;
                };
            }
        }

        const shell_mode_override: ?core.prompt.ShellMode = if (json_util.getString(parsed, "shell_mode")) |sm|
            core.prompt.ShellMode.fromString(sm)
        else
            null;
        const ws_mode_override: ?harness.WsMode = if (json_util.getString(parsed, "ws_mode")) |wm|
            harness.WsMode.fromString(wm)
        else
            null;
        const persist_mode_override: ?store.PersistMode = if (json_util.getString(parsed, "persist_mode")) |pm|
            store.PersistMode.fromString(pm)
        else
            null;
        const parallel_tools_override: ?u8 = if (json_util.getInt(parsed, "parallel_tools")) |pt|
            @as(u8, @intCast(std.math.clamp(pt, 1, 8)))
        else
            null;

        _ = self.startTurn(sess, .{
            .text = text,
            .images_json = images_json,
            .steerable = json_util.getBool(parsed, "steerable") orelse false,
            .model_override = json_util.getString(parsed, "model"),
            .effort_override = json_util.getString(parsed, "effort") orelse json_util.getString(parsed, "reasoning_effort"),
            .speed_override = json_util.getString(parsed, "speed"),
            .service_tier_override = json_util.getString(parsed, "service_tier"),
            .shell_mode_override = shell_mode_override,
            .ws_mode_override = ws_mode_override,
            .persist_mode_override = persist_mode_override,
            .parallel_tools_override = parallel_tools_override,
        }) catch |err| switch (err) {
            error.AlreadyRunning => {
                http_server.respondJsonBestEffort(req, .conflict, keep_alive, "{\"error\":\"session is already running a turn\"}");
                return;
            },
            else => {
                var eo: json_util.ObjectMap = .empty;
                json_util.putString(aa, &eo, "error", @errorName(err)) catch {
                    respondOom(req);
                    return;
                };
                const ejson = json_util.stringify(aa, Value{ .object = eo }) catch {
                    respondOom(req);
                    return;
                };
                http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, ejson);
                return;
            },
        };

        var o: json_util.ObjectMap = .empty;
        json_util.putBool(aa, &o, "ok", true) catch {
            respondOom(req);
            return;
        };
        json_util.putString(aa, &o, "session_id", sess.id) catch {
            respondOom(req);
            return;
        };
        json_util.putString(aa, &o, "status", "running") catch {
            respondOom(req);
            return;
        };
        const encoded = json_util.stringify(aa, Value{ .object = o }) catch {
            respondOom(req);
            return;
        };
        http_server.respondJsonBestEffort(req, .accepted, keep_alive, encoded);
    }

    fn routeSteer(
        self: *DaemonHub,
        aa: Allocator,
        req: *std.http.Server.Request,
        sid: []const u8,
        body: []const u8,
        keep_alive: bool,
    ) void {
        const sess = (self.acquireSession(sid) catch {
            http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, "{\"error\":\"failed to load session\"}");
            return;
        }) orelse {
            http_server.respondJsonBestEffort(req, .not_found, keep_alive, "{\"error\":\"session not found\"}");
            return;
        };
        defer self.releaseSession(sess);

        const parsed = json_util.parseLeaky(aa, std.mem.trim(u8, body, " \t\r\n")) catch {
            http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"invalid JSON body\"}");
            return;
        };
        if (parsed != .object) {
            http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"expected JSON object\"}");
            return;
        }
        const text = json_util.getString(parsed, "text") orelse {
            http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"missing 'text' field\"}");
            return;
        };

        if (!sess.running.load(.seq_cst)) {
            http_server.respondJsonBestEffort(req, .conflict, keep_alive, "{\"error\":\"session is not running\"}");
            return;
        }

        sess.control.steer(text) catch |err| {
            var eo: json_util.ObjectMap = .empty;
            json_util.putString(aa, &eo, "error", @errorName(err)) catch {
                respondOom(req);
                return;
            };
            const ejson = json_util.stringify(aa, Value{ .object = eo }) catch {
                respondOom(req);
                return;
            };
            http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, ejson);
            return;
        };

        http_server.respondJsonBestEffort(req, .ok, keep_alive, "{\"ok\":true}");
    }

    fn routeCancel(
        self: *DaemonHub,
        req: *std.http.Server.Request,
        sid: []const u8,
        keep_alive: bool,
    ) void {
        const sess = (self.acquireSession(sid) catch {
            http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, "{\"error\":\"failed to load session\"}");
            return;
        }) orelse {
            http_server.respondJsonBestEffort(req, .not_found, keep_alive, "{\"error\":\"session not found\"}");
            return;
        };
        defer self.releaseSession(sess);

        sess.requestCancel();
        http_server.respondJsonBestEffort(req, .ok, keep_alive, "{\"ok\":true}");
    }

    fn isPeerDisconnected(fd: std.posix.fd_t) bool {
        if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) {
            return false;
        }
        var pfd = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, 0) catch return true;
        if (ready <= 0) return false;
        if ((pfd[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
            return true;
        }
        if ((pfd[0].revents & std.posix.POLL.IN) != 0) {
            var peek_byte: [1]u8 = undefined;
            const flags: u32 = std.posix.MSG.PEEK | std.posix.MSG.DONTWAIT;
            const rc = std.posix.system.recvfrom(fd, &peek_byte, 1, flags, null, null);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return rc == 0,
                .AGAIN, .INTR => return false,
                else => return true,
            }
        }
        return false;
    }

    fn routeEvents(
        self: *DaemonHub,
        req: *std.http.Server.Request,
        sid: []const u8,
        query: []const u8,
        last_event_id: ?[]const u8,
        client_fd: ?std.posix.fd_t,
    ) void {
        const sess = (self.acquireSession(sid) catch {
            http_server.respondJsonBestEffort(req, .internal_server_error, false, "{\"error\":\"failed to load session\"}");
            return;
        }) orelse {
            http_server.respondJsonBestEffort(req, .not_found, false, "{\"error\":\"session not found\"}");
            return;
        };
        defer {
            sess.reapFinishedWorker();
            self.releaseSession(sess);
        }

        var since: u64 = 0;
        if (http_server.getQueryParam(query, "since")) |s_raw| {
            since = std.fmt.parseInt(u64, s_raw, 10) catch 0;
        } else if (last_event_id) |lei| {
            since = std.fmt.parseInt(u64, std.mem.trim(u8, lei, " \t"), 10) catch 0;
        }

        var follow = true;
        if (http_server.getQueryParam(query, "follow")) |f_raw| {
            if (std.mem.eql(u8, f_raw, "0") or std.ascii.eqlIgnoreCase(f_raw, "false")) {
                follow = false;
            }
        }

        // Send HTTP 200 SSE headers with immediate per-event flushing.
        var body_buf: [1024]u8 = undefined;
        var sse = http_server.beginSseStream(req, &body_buf) catch {
            req.server.reader.state = .closing;
            return;
        };

        var last_sent_seq: u64 = since;
        var frame_buf: std.ArrayList(u8) = .empty;
        defer frame_buf.deinit(self.allocator);

        sess.mutex.lockUncancelable(self.io);
        const min_terminal_gen: u64 = @max(@as(u64, 1), sess.turn_gen);
        sess.mutex.unlock(self.io);

        const eliding = sse.isEliding();
        var write_failed = false;
        var last_activity = Io.Clock.awake.now(self.io);
        while (true) {
            var next_turn_gen: u64 = 0;
            var next_is_terminal = false;
            var frame_oom = false;
            var idle_wait = false;
            frame_buf.clearRetainingCapacity();

            {
                sess.mutex.lockUncancelable(self.io);
                defer sess.mutex.unlock(self.io);

                if (sess.dropped_through_seq > 0 and last_sent_seq < sess.dropped_through_seq) {
                    const dropped = sess.dropped_through_seq;
                    last_sent_seq = dropped;
                    if (!eliding) {
                        frame_buf.print(
                            self.allocator,
                            "id: {d}\nevent: history_truncated\ndata: {{\"dropped_through\":{d},\"next_seq\":{d}}}\n\n",
                            .{ dropped, dropped, dropped + 1 },
                        ) catch {
                            frame_oom = true;
                        };
                    }
                } else if (sess.nextEventAfter(last_sent_seq)) |ev| {
                    last_sent_seq = ev.seq;
                    next_turn_gen = ev.turn_gen;
                    next_is_terminal = ev.is_terminal;
                    if (!eliding) {
                        frame_buf.print(
                            self.allocator,
                            "id: {d}\nevent: {s}\ndata: {s}\n\n",
                            .{ ev.seq, ev.kind, ev.data_json },
                        ) catch {
                            frame_oom = true;
                        };
                    }
                } else {
                    if (self.shutting_down.load(.seq_cst)) break;
                    if (!follow and !sess.running.load(.seq_cst)) break;

                    // Timeout wakes periodically so we re-check shutting_down, follow, peer EOF, and keepalives.
                    sess.cond.waitTimeout(self.io, &sess.mutex, .{
                        .duration = .{ .raw = .fromMilliseconds(SSE_WAIT_TIMEOUT_MS), .clock = .awake },
                    }) catch {};
                    idle_wait = true;
                }
            }

            if (idle_wait) {
                if (client_fd) |cfd| {
                    if (isPeerDisconnected(cfd)) {
                        write_failed = true;
                        break;
                    }
                }
                const now = Io.Clock.awake.now(self.io);
                if (!eliding and last_activity.durationTo(now).toMilliseconds() >= SSE_KEEPALIVE_INTERVAL_MS) {
                    last_activity = now;
                    http_server.writeSseChunk(&sse, ": keepalive\n\n") catch {
                        write_failed = true;
                        break;
                    };
                }
                continue;
            }

            if (frame_oom) {
                write_failed = true;
                break;
            }

            if (!eliding) {
                http_server.writeSseChunk(&sse, frame_buf.items) catch {
                    write_failed = true;
                    break;
                };
                last_activity = Io.Clock.awake.now(self.io);
                if (frame_buf.capacity > 64 * 1024) {
                    frame_buf.deinit(self.allocator);
                    frame_buf = .empty;
                }
            }

            if (next_is_terminal and next_turn_gen >= min_terminal_gen) {
                break;
            }
        }

        if (!write_failed) {
            http_server.endSseStream(&sse) catch return;
        }
    }

    fn routeTranscript(
        self: *DaemonHub,
        aa: Allocator,
        req: *std.http.Server.Request,
        sid: []const u8,
        keep_alive: bool,
    ) void {
        const sess = (self.acquireSession(sid) catch {
            http_server.respondJsonBestEffort(req, .internal_server_error, false, "{\"error\":\"failed to load session\"}");
            return;
        }) orelse {
            http_server.respondJsonBestEffort(req, .not_found, false, "{\"error\":\"session not found\"}");
            return;
        };
        defer self.releaseSession(sess);

        const tr_path = std.fmt.allocPrint(aa, "{s}/transcript.json", .{sess.dir}) catch {
            respondOom(req);
            return;
        };
        const raw = store.readFileAllocAuto(aa, self.io, tr_path, 64 * 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => {
                http_server.respondJsonBestEffort(req, .ok, keep_alive, "{\"items\":[]}");
                return;
            },
            else => {
                http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, "{\"error\":\"failed to read transcript\"}");
                return;
            },
        };
        http_server.respondJsonBestEffort(req, .ok, keep_alive, raw);
    }

    fn routeUpdateConfig(
        self: *DaemonHub,
        aa: Allocator,
        req: *std.http.Server.Request,
        sid: []const u8,
        body: []const u8,
        keep_alive: bool,
    ) void {
        const sess = (self.acquireSession(sid) catch {
            http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, "{\"error\":\"failed to load session\"}");
            return;
        }) orelse {
            http_server.respondJsonBestEffort(req, .not_found, keep_alive, "{\"error\":\"session not found\"}");
            return;
        };
        defer self.releaseSession(sess);

        const parsed = json_util.parseLeaky(aa, std.mem.trim(u8, body, " \t\r\n")) catch {
            http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"invalid JSON body\"}");
            return;
        };
        if (parsed != .object) {
            http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"expected JSON object\"}");
            return;
        }

        sess.reapFinishedWorker();
        sess.mutex.lockUncancelable(self.io);
        if (sess.running.load(.seq_cst)) {
            sess.mutex.unlock(self.io);
            http_server.respondJsonBestEffort(req, .conflict, keep_alive, "{\"error\":\"cannot update config while session is running\"}");
            return;
        }
        const updated_res = cli.patchSessionConfigFile(aa, self.io, sess.dir, parsed);
        if (updated_res) |_| {
            if (sess.warm) |w| {
                w.resetForConfigChange();
            }
        } else |_| {}
        sess.mutex.unlock(self.io);

        const updated_json = updated_res catch |err| switch (err) {
            error.InvalidConfigValue => {
                http_server.respondJsonBestEffort(req, .bad_request, keep_alive, "{\"error\":\"invalid config value\"}");
                return;
            },
            else => {
                var eo: json_util.ObjectMap = .empty;
                json_util.putString(aa, &eo, "error", @errorName(err)) catch {
                    respondOom(req);
                    return;
                };
                const ejson = json_util.stringify(aa, Value{ .object = eo }) catch {
                    respondOom(req);
                    return;
                };
                http_server.respondJsonBestEffort(req, .internal_server_error, keep_alive, ejson);
                return;
            },
        };

        http_server.respondJsonBestEffort(req, .ok, keep_alive, updated_json);
    }
};

// =============================================================================
// DaemonServer (TCP or AF_UNIX listener + concurrent per-connection threads)
// =============================================================================

pub const ListenBind = union(enum) {
    tcp: struct {
        host: []const u8 = DEFAULT_HOST,
        port: u16 = DEFAULT_PORT,
    },
    unix: struct {
        path: []const u8,
    },
};

pub const DaemonServer = struct {
    allocator: Allocator,
    io: Io,
    hub: *DaemonHub,
    listener: Io.net.Server,
    is_unix: bool,
    bound_ip: ?Io.net.IpAddress = null,
    socket_path: ?[]u8 = null,
    url: []u8,
    shared_engine: ?native.engine_plugin.SharedEngine = null,

    stopping: std.atomic.Value(bool) = .init(false),
    accept_thread: ?std.Thread = null,

    active_conns: std.atomic.Value(usize) = .init(0),
    max_concurrent_conns: usize = MAX_CONCURRENT_CONNS,
    conn_mutex: Io.Mutex = .init,
    conn_cond: Io.Condition = .init,
    open_fds: std.ArrayList(std.posix.fd_t) = .empty,

    pub fn init(allocator: Allocator, io: Io, hub: *DaemonHub, bind: ListenBind) !*DaemonServer {
        signal_guard.ignoreSigPipe();

        const self = try allocator.create(DaemonServer);
        errdefer allocator.destroy(self);

        switch (bind) {
            .tcp => |tcp| {
                const raw_host = if (tcp.host.len >= 2 and tcp.host[0] == '[' and tcp.host[tcp.host.len - 1] == ']')
                    tcp.host[1 .. tcp.host.len - 1]
                else
                    tcp.host;
                const resolved_host = if (std.ascii.eqlIgnoreCase(raw_host, "localhost")) "127.0.0.1" else raw_host;
                const addr = try Io.net.IpAddress.parse(resolved_host, tcp.port);
                var net_srv = try addr.listen(io, .{ .reuse_address = true });
                errdefer net_srv.deinit(io);

                const actual_addr = net_srv.socket.address;
                const actual_port = actual_addr.getPort();
                const url = switch (actual_addr) {
                    .ip6 => try std.fmt.allocPrint(allocator, "http://[{s}]:{d}", .{ resolved_host, actual_port }),
                    .ip4 => try std.fmt.allocPrint(allocator, "http://{s}:{d}", .{ resolved_host, actual_port }),
                };

                self.* = .{
                    .allocator = allocator,
                    .io = io,
                    .hub = hub,
                    .listener = net_srv,
                    .is_unix = false,
                    .bound_ip = actual_addr,
                    .socket_path = null,
                    .url = url,
                };
                return self;
            },
            .unix => |u| {
                var net_srv = try http_server.bindUnixSocket0600(io, u.path, 128);
                errdefer {
                    net_srv.deinit(io);
                    store.deleteFileAuto(io, u.path);
                }

                const spath = try allocator.dupe(u8, u.path);
                errdefer allocator.free(spath);
                const url = try std.fmt.allocPrint(allocator, "unix://{s}", .{u.path});
                errdefer allocator.free(url);

                self.* = .{
                    .allocator = allocator,
                    .io = io,
                    .hub = hub,
                    .listener = net_srv,
                    .is_unix = true,
                    .bound_ip = null,
                    .socket_path = spath,
                    .url = url,
                };
                return self;
            },
        }
    }

    pub fn port(self: *const DaemonServer) u16 {
        return if (self.bound_ip) |ip| ip.getPort() else 0;
    }

    /// Loads one shared C-ABI engine plugin instance owned by this `DaemonServer` and attaches
    /// it to `self.hub` so all session turns reuse the same loaded engine handle.
    pub fn loadSharedEngine(self: *DaemonServer, plugin_path: []const u8, config_json: ?[]const u8) !void {
        var eng = try native.engine_plugin.SharedEngine.init(plugin_path, config_json orelse "{}");
        errdefer eng.deinit();
        self.shared_engine = eng;
        self.hub.shared_engine = &self.shared_engine.?;
    }

    /// Runs the accept loop synchronously on the current thread until `stop()` is called.
    pub fn serveLoop(self: *DaemonServer) void {
        while (!self.stopping.load(.seq_cst)) {
            if (comptime is_posix_server) {
                var pfd = [_]std.posix.pollfd{.{
                    .fd = self.listener.socket.handle,
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = std.posix.poll(&pfd, 1_000) catch 0;
                if (self.stopping.load(.seq_cst)) break;
                if (ready == 0) {
                    self.hub.maybePeriodicSweep();
                    continue;
                }
                if ((pfd[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                    self.io.sleep(.fromMilliseconds(10), .awake) catch {};
                    continue;
                }
            }
            const stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.ConnectionAborted => continue,
                else => {
                    if (self.stopping.load(.seq_cst)) break;
                    // Best-effort backoff after a transient accept error.
                    self.io.sleep(.fromMilliseconds(10), .awake) catch {};
                    continue;
                },
            };

            if (self.stopping.load(.seq_cst)) {
                stream.close(self.io);
                break;
            }

            if (self.active_conns.load(.seq_cst) >= self.max_concurrent_conns) {
                http_server.writeStreamBestEffort(self.io, stream, SERVER_BUSY_HTTP_RESPONSE);
                stream.close(self.io);
                continue;
            }

            const ctx = self.allocator.create(ConnCtx) catch {
                http_server.writeStreamBestEffort(self.io, stream, SERVER_BUSY_HTTP_RESPONSE);
                stream.close(self.io);
                continue;
            };
            ctx.* = .{
                .server = self,
                .stream = stream,
            };

            _ = self.active_conns.fetchAdd(1, .seq_cst);
            const th = std.Thread.spawn(.{}, handleConnThread, .{ctx}) catch {
                self.allocator.destroy(ctx);
                http_server.writeStreamBestEffort(self.io, stream, SERVER_BUSY_HTTP_RESPONSE);
                stream.close(self.io);
                self.conn_mutex.lockUncancelable(self.io);
                const prev = self.active_conns.fetchSub(1, .seq_cst);
                if (prev == 1) self.conn_cond.broadcast(self.io);
                self.conn_mutex.unlock(self.io);
                continue;
            };
            th.detach();
        }
    }

    /// Spawns `serveLoop` in a background thread (convenient for unit tests and in-process daemons).
    pub fn startBackground(self: *DaemonServer) !void {
        self.accept_thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    /// Signals stop, unblocks `accept()` via self-connect, wakes SSE streams, and shuts down active sockets.
    pub fn stop(self: *DaemonServer) void {
        if (self.stopping.swap(true, .seq_cst)) return;

        self.hub.shutting_down.store(true, .seq_cst);
        self.hub.cancelAll();
        self.hub.wakeAllSubscribers();

        // Wake any keep-alive or stalled connection handlers cleanly.
        {
            self.conn_mutex.lockUncancelable(self.io);
            for (self.open_fds.items) |fd| {
                const s: Io.net.Stream = .{ .socket = .{ .handle = fd, .address = undefined } };
                // Best-effort shutdown; peer may have already closed the socket.
                s.shutdown(self.io, .both) catch {};
            }
            self.conn_mutex.unlock(self.io);
        }

        // Unblock `listener.accept()` reliably across macOS and Linux via self-connect.
        self.pokeListener();
    }

    fn pokeListener(self: *DaemonServer) void {
        if (self.is_unix) {
            if (self.socket_path) |p| http_server.pokeUnixListener(self.io, p);
        } else if (self.bound_ip) |ip| {
            http_server.pokeTcpListener(self.io, ip);
        }
    }

    pub fn deinit(self: *DaemonServer) void {
        self.stop();

        if (self.accept_thread) |th| {
            th.join();
            self.accept_thread = null;
        }

        // Wait for all detached connection threads to finish before freeing resources.
        self.conn_mutex.lockUncancelable(self.io);
        while (self.active_conns.load(.seq_cst) > 0) {
            // Periodic timeout wakeup to re-check active_conns count.
            self.conn_cond.waitTimeout(self.io, &self.conn_mutex, .{
                .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake },
            }) catch {};
        }
        self.open_fds.deinit(self.allocator);
        self.conn_mutex.unlock(self.io);

        self.hub.joinAllWorkers();
        if (self.shared_engine) |*eng| {
            self.hub.shared_engine = null;
            eng.deinit();
            self.shared_engine = null;
        }

        self.listener.deinit(self.io);
        if (self.socket_path) |p| {
            store.deleteFileAuto(self.io, p);
            self.allocator.free(p);
        }
        self.allocator.free(self.url);
        self.allocator.destroy(self);
    }

    const ConnCtx = struct {
        server: *DaemonServer,
        stream: Io.net.Stream,
    };

    fn registerOpenFd(self: *DaemonServer, fd: std.posix.fd_t) void {
        self.conn_mutex.lockUncancelable(self.io);
        self.open_fds.append(self.allocator, fd) catch |err| {
            logServeWarning(self.io, "failed to track open connection fd ({s})\n", .{@errorName(err)});
        };
        self.conn_mutex.unlock(self.io);
    }

    fn unregisterOpenFd(self: *DaemonServer, fd: std.posix.fd_t) void {
        self.conn_mutex.lockUncancelable(self.io);
        for (self.open_fds.items, 0..) |item, idx| {
            if (item == fd) {
                _ = self.open_fds.swapRemove(idx);
                break;
            }
        }
        self.conn_mutex.unlock(self.io);
    }

    fn handleConnThread(ctx: *ConnCtx) void {
        const srv = ctx.server;
        const io = srv.io;
        const stream = ctx.stream;
        const fd = stream.socket.handle;

        if (!srv.is_unix) {
            http_server.setTcpNoDelay(fd);
        }

        srv.registerOpenFd(fd);

        defer {
            // Unregister BEFORE closing fd so `stop()` can never shutdown a closed/reused fd.
            srv.unregisterOpenFd(fd);
            stream.close(io);
            srv.allocator.destroy(ctx);

            srv.conn_mutex.lockUncancelable(io);
            const prev = srv.active_conns.fetchSub(1, .seq_cst);
            if (prev == 1) {
                srv.conn_cond.broadcast(io);
            }
            srv.conn_mutex.unlock(io);
        }

        if (srv.stopping.load(.seq_cst)) return;

        var read_buf: [16 * 1024]u8 = undefined;
        var write_buf: [16 * 1024]u8 = undefined;
        const read_timeout_ms = native.net_util.timeoutSecondsToMs(SOCKET_RECV_TIMEOUT_S);
        var read_deadline = native.net_util.DeadlineIo.init(io, read_timeout_ms);
        var sr = stream.reader(read_deadline.io(), &read_buf);
        var sw = stream.writer(io, &write_buf);
        var http_srv = std.http.Server.init(&sr.interface, &sw.interface);

        while (!srv.stopping.load(.seq_cst)) {
            read_deadline.reset(read_timeout_ms);
            var req = http_srv.receiveHead() catch break;
            srv.hub.handleHttpRequestWithFd(&req, fd);
            if (http_srv.reader.state != .ready) break;
        }
    }
};

// =============================================================================
// CLI Entry Point: `hz serve`
// =============================================================================

pub fn cmdServe(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    const flags = parseServeFlags(args) catch |err| {
        logServeStderr(io, "hz serve: invalid arguments ({s}). Run `hz serve --help`.\n", .{@errorName(err)});
        return 2;
    };

    if (flags.show_help) {
        var buf: [1024]u8 = undefined;
        var w: Io.File.Writer = .init(.stdout(), io, &buf);
        try printServeUsage(&w.interface);
        try w.interface.flush();
        return 0;
    }

    if (requiresTokenForBind(flags)) {
        logServeStderr(
            io,
            "hz serve: refusing to bind non-loopback host '{s}' without --token (pass --token SECRET or --allow-unauthenticated)\n",
            .{flags.host},
        );
        return 2;
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var hub = try DaemonHub.init(allocator, io, home, environ_map, flags.token);
    defer hub.deinit();

    const bind: ListenBind = if (flags.socket) |spath|
        .{ .unix = .{ .path = spath } }
    else
        .{ .tcp = .{ .host = flags.host, .port = flags.port } };

    const srv = DaemonServer.init(allocator, io, &hub, bind) catch |err| {
        logServeStderr(io, "hz serve: failed to bind ({s})\n", .{@errorName(err)});
        return 1;
    };
    defer srv.deinit();

    if (flags.engine_plugin) |ep_path| {
        srv.loadSharedEngine(ep_path, flags.engine_config) catch |err| {
            const ename = @errorName(err);
            if (std.mem.eql(u8, ename, "StaticBuildCannotDlopen")) {
                logServeStderr(io, "hz serve: --engine-plugin requires a dynamically linked libc build on Linux (build with `zig build -Dlink-libc=true` or `zig build linux-gnu`)\n", .{});
            } else {
                logServeStderr(io, "hz serve: failed to load engine plugin '{s}' ({s})\n", .{ ep_path, ename });
            }
            return 1;
        };
    }

    // Watch for SIGINT/SIGTERM via zero-wakeup self-pipe so the accept loop exits cleanly
    // and unlinks any AF_UNIX socket. Registered after `defer srv.deinit()` so `sig_guard.deinit()`
    // joins the watcher thread before `srv` is freed.
    const StopBridge = struct {
        fn onSignal(ctx: *anyopaque, _: u8) void {
            const s: *DaemonServer = @ptrCast(@alignCast(ctx));
            s.stop();
        }
    };
    var sig_guard = signal_guard.SignalGuard.init(.{
        .on_signal = .{
            .ctx = @ptrCast(srv),
            .func = StopBridge.onSignal,
        },
    });
    sig_guard.install();
    defer sig_guard.deinit();

    // Emit readiness announcement so orchestrators / tests know the exact bound address/port.
    if (flags.as_json) {
        var aa = std.heap.ArenaAllocator.init(allocator);
        defer aa.deinit();
        const a = aa.allocator();
        var o: json_util.ObjectMap = .empty;
        try json_util.putString(a, &o, "url", srv.url);
        try json_util.putString(a, &o, "socket", srv.socket_path orelse "");
        try json_util.putString(a, &o, "version", core.version);
        const line = try json_util.stringify(a, Value{ .object = o });

        var buf: [1024]u8 = undefined;
        var w: Io.File.Writer = .init(.stdout(), io, &buf);
        try w.interface.writeAll(line);
        try w.interface.writeByte('\n');
        try w.interface.flush();
    } else {
        var buf: [512]u8 = undefined;
        var w: Io.File.Writer = .init(.stderr(), io, &buf);
        try w.interface.print("hz serve {s} listening on {s}\n", .{ core.version, srv.url });
        try w.interface.flush();
    }

    srv.serveLoop();
    return 0;
}

// =============================================================================
// HTTP & Path Helpers
// =============================================================================

fn logServeStderr(io: Io, comptime fmt: []const u8, args: anytype) void {
    var msg_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, fmt, args) catch return;
    http_server.writeStderrBestEffort(io, msg);
}

fn logServeWarning(io: Io, comptime fmt: []const u8, args: anytype) void {
    var msg_buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "hz serve: warning: " ++ fmt, args) catch return;
    http_server.writeStderrBestEffort(io, msg);
}

fn readBodyOrReply(aa: Allocator, req: *std.http.Server.Request) ?[]u8 {
    return http_server.readServerRequestBody(aa, req, MAX_REQUEST_BODY_BYTES) catch |err| switch (err) {
        error.ExpectationFailed => {
            http_server.respondJsonBestEffort(req, .expectation_failed, false, "{\"error\":\"expectation failed\"}");
            return null;
        },
        error.WriteFailed => return null,
        error.PayloadTooLarge => {
            http_server.respondJsonBestEffort(req, .payload_too_large, false, "{\"error\":\"request body too large\"}");
            return null;
        },
        error.OutOfMemory => {
            http_server.respondJsonBestEffort(req, .internal_server_error, false, "{\"error\":\"out of memory\"}");
            return null;
        },
        error.ReadFailed => {
            http_server.respondJsonBestEffort(req, .bad_request, false, "{\"error\":\"failed to read request body\"}");
            return null;
        },
    };
}

fn isValidSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 200) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    for (id) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
    }
    if (std.mem.indexOf(u8, id, "..") != null) return false;
    return true;
}

// =============================================================================
// Unit Tests
// =============================================================================

test {
    _ = http_server;
    _ = signal_guard;
}

fn testReadHttpRequestBody(allocator: Allocator, io: Io, conn: Io.net.Stream) ![]u8 {
    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var sr = conn.reader(io, &rbuf);
    var sw = conn.writer(io, &wbuf);
    var http_srv = std.http.Server.init(&sr.interface, &sw.interface);
    var req = try http_srv.receiveHead();
    return http_server.readServerRequestBody(allocator, &req, MAX_REQUEST_BODY_BYTES);
}

fn makeTempRoot(allocator: Allocator, io: Io, prefix: []const u8) ![]u8 {
    var r: [6]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const dir = try std.fmt.allocPrint(allocator, "/tmp/{s}-{s}", .{ prefix, &hex });
    try store.ensureDir(io, dir);
    return dir;
}

test "parseServeFlags parses host, port, socket, token, json, and defaults" {
    const def = try parseServeFlags(&.{});
    try std.testing.expectEqualStrings(DEFAULT_HOST, def.host);
    try std.testing.expectEqual(DEFAULT_PORT, def.port);
    try std.testing.expect(def.socket == null);
    try std.testing.expect(def.token == null);
    try std.testing.expect(!def.allow_unauthenticated);
    try std.testing.expect(!def.as_json);

    const custom = try parseServeFlags(&.{
        "--host",
        "0.0.0.0",
        "--port",
        "0",
        "--socket",
        "/tmp/hz.sock",
        "--token",
        "s3cr3t",
        "--allow-unauthenticated",
        "--engine-plugin",
        "/tmp/libmock_engine_plugin.dylib",
        "--engine-config",
        "{\"delay_ms\":5}",
        "--json",
    });
    try std.testing.expectEqualStrings("0.0.0.0", custom.host);
    try std.testing.expectEqual(@as(u16, 0), custom.port);
    try std.testing.expectEqualStrings("/tmp/hz.sock", custom.socket.?);
    try std.testing.expectEqualStrings("s3cr3t", custom.token.?);
    try std.testing.expect(custom.allow_unauthenticated);
    try std.testing.expectEqualStrings("/tmp/libmock_engine_plugin.dylib", custom.engine_plugin.?);
    try std.testing.expectEqualStrings("{\"delay_ms\":5}", custom.engine_config.?);
    try std.testing.expect(custom.as_json);

    try std.testing.expectError(error.InvalidPort, parseServeFlags(&.{ "--port", "nope" }));
    try std.testing.expectError(error.MissingValue, parseServeFlags(&.{"--token"}));
    try std.testing.expectError(error.MissingValue, parseServeFlags(&.{"--engine-plugin"}));
    try std.testing.expectError(error.MissingValue, parseServeFlags(&.{"--engine-config"}));
    try std.testing.expectError(error.InvalidFlag, parseServeFlags(&.{"--bogus"}));
}

test "TCP daemon: GET /health, POST /sessions, GET /sessions, GET /sessions/<id>, GET /transcript" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-tcp");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    try srv.startBackground();

    const transport = native.http.Transport.init(gpa, io, null);
    const base = srv.url;

    // 1. GET /health
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/health", .{base});
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        try std.testing.expectEqual(true, json_util.getBool(p.value, "ok").?);
        try std.testing.expectEqualStrings(core.version, json_util.getString(p.value, "version").?);
        try std.testing.expectEqual(@as(i64, 0), json_util.getInt(p.value, "sessions").?);
    }

    // 2. POST /sessions
    const create_body = try std.fmt.allocPrint(
        gpa,
        "{{\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"auth\":\"none\",\"extra_headers\":{{\"X-Test\":\"yes\"}}}}",
        .{home},
    );
    defer gpa.free(create_body);

    const sid: []u8 = blk: {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, create_body, false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 201), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        const id_str = json_util.getString(p.value, "id").?;
        const path_str = json_util.getString(p.value, "path").?;
        try std.testing.expect(id_str.len > 0);
        try std.testing.expect(std.mem.endsWith(u8, path_str, id_str));
        break :blk try gpa.dupe(u8, id_str);
    };
    defer gpa.free(sid);

    // 3. GET /sessions
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        const arr = json_util.getArray(p.value, "sessions").?;
        try std.testing.expectEqual(@as(usize, 1), arr.len);
        try std.testing.expectEqualStrings(sid, json_util.getString(arr[0], "id").?);
    }

    // 4. GET /sessions/<id> and 404 on unknown id
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        try std.testing.expectEqualStrings(sid, json_util.getString(p.value, "id").?);
        try std.testing.expectEqual(false, json_util.getBool(p.value, "running").?);
        try std.testing.expectEqualStrings("idle", json_util.getString(p.value, "status").?);

        const url404 = try std.fmt.allocPrint(gpa, "{s}/sessions/does-not-exist", .{base});
        defer gpa.free(url404);
        var r404 = try transport.get(url404, &.{}, null);
        defer r404.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 404), r404.status);
    }

    // 5. GET /sessions/<id>/transcript before any turn -> {"items":[]}
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/transcript", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("{\"items\":[]}", resp.body);
    }

    // 6. GET /sessions/<id>/events?follow=0 on idle session closes cleanly immediately
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/events?follow=0", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("text/event-stream", resp.content_type);
        try std.testing.expectEqualStrings("", resp.body);
    }
}

test "AF_UNIX daemon: stale unlink, 0600 permissions, CRUD routes, and socket removal on exit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-unix");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var r: [6]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const sock_path = try std.fmt.allocPrint(gpa, "/tmp/hz-daemon-{s}.sock", .{&hex});
    defer {
        store.deleteFileAuto(io, sock_path);
        gpa.free(sock_path);
    }

    // Create a stale file at sock_path to confirm DaemonServer unlinks it before binding.
    try store.writeFileAtomic(gpa, io, sock_path, "stale", false);

    {
        var hub = try DaemonHub.init(gpa, io, home, null, null);
        defer hub.deinit();

        const srv = try DaemonServer.init(gpa, io, &hub, .{ .unix = .{ .path = sock_path } });
        defer srv.deinit();
        try srv.startBackground();

        // Verify socket mode is 0600 on POSIX.
        const st = try Io.Dir.cwd().statFile(io, sock_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);

        const transport = native.http.Transport.init(gpa, io, null);

        // GET /health over unix://
        {
            const url = try std.fmt.allocPrint(gpa, "unix://{s}:/health", .{sock_path});
            defer gpa.free(url);
            var resp = try transport.get(url, &.{}, null);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"ok\":true") != null);
        }

        // POST /sessions over unix://
        const sid: []u8 = blk: {
            const url = try std.fmt.allocPrint(gpa, "unix://{s}:/sessions", .{sock_path});
            defer gpa.free(url);
            var resp = try transport.post(url, &.{}, "{\"provider\":\"openai-responses\",\"auth\":\"none\"}", false, null, null);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 201), resp.status);
            var p = try json_util.parse(gpa, resp.body);
            defer p.deinit();
            break :blk try gpa.dupe(u8, json_util.getString(p.value, "id").?);
        };
        defer gpa.free(sid);

        // GET /sessions/<id>/transcript over unix://
        {
            const url = try std.fmt.allocPrint(gpa, "unix://{s}:/sessions/{s}/transcript", .{ sock_path, sid });
            defer gpa.free(url);
            var resp = try transport.get(url, &.{}, null);
            defer resp.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 200), resp.status);
            try std.testing.expectEqualStrings("{\"items\":[]}", resp.body);
        }
    }

    // Socket file must be removed on exit.
    try std.testing.expect(!store.fileExists(io, sock_path));
}

test "Full POST /turns + live SSE /events streaming against mock OpenAI Responses server" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-turn");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    // Local mock OpenAI Responses HTTP server
    const mock_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var mock_listener = try mock_addr.listen(io, .{ .reuse_address = true });
    defer mock_listener.deinit(io);
    const mock_port = mock_listener.socket.address.getPort();

    const MockSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            const req_body = try testReadHttpRequestBody(ctx.alloc, ctx.io, conn);
            ctx.alloc.free(req_body);

            var wbuf: [4096]u8 = undefined;
            var sw = conn.writer(ctx.io, &wbuf);
            const w = &sw.interface;

            try w.writeAll(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: text/event-stream\r\n" ++
                    "Transfer-Encoding: chunked\r\n" ++
                    "Connection: close\r\n\r\n",
            );
            try w.flush();

            const chunks = [_][]const u8{
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hello \"}\n\n",
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"world!\"}\n\n",
                "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello world!\"}]}}\n\n",
                "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":120,\"input_tokens_details\":{\"cached_tokens\":20},\"output_tokens\":15}}}\n\n",
            };
            for (chunks) |ch| {
                try w.print("{x}\r\n{s}\r\n", .{ ch.len, ch });
                try w.flush();
                ctx.io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
            try w.writeAll("0\r\n\r\n");
            try w.flush();
        }
    };

    var mock_ctx = MockSrv{ .srv = &mock_listener, .io = io, .alloc = gpa };
    var mock_future = try io.concurrent(MockSrv.run, .{&mock_ctx});

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    try srv.startBackground();

    const transport = native.http.Transport.init(gpa, io, null);
    const base = srv.url;

    // 1. Create session pointing at local mock OpenAI Responses server
    const create_body = try std.fmt.allocPrint(
        gpa,
        "{{\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\"}}",
        .{ home, mock_port },
    );
    defer gpa.free(create_body);

    const sid: []u8 = blk: {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, create_body, false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 201), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        break :blk try gpa.dupe(u8, json_util.getString(p.value, "id").?);
    };
    defer gpa.free(sid);

    // 2. Submit turn -> 202 Accepted
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/turns", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, "{\"text\":\"Say hello\",\"steerable\":false}", false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 202), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        try std.testing.expectEqual(true, json_util.getBool(p.value, "ok").?);
        try std.testing.expectEqualStrings(sid, json_util.getString(p.value, "session_id").?);
        try std.testing.expectEqualStrings("running", json_util.getString(p.value, "status").?);
    }

    // 3. Stream live events via GET /sessions/<id>/events until turn_end
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/events", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("text/event-stream", resp.content_type);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "event: model_call\ndata: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "event: text\ndata: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"delta\":\"Hello \"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"delta\":\"world!\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "event: turn_end\ndata: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"summary\":\"Hello world!\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"input_tokens\":120") != null);
    }

    try mock_future.await(io);

    // 4. Verify ?since=N skips earlier events and replays remaining events cleanly
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/events?since=1&follow=0", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "id: 1\n") == null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "event: turn_end\ndata: ") != null);
    }

    // 5. Verify GET /sessions/<id>/transcript contains the persisted assistant reply
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/transcript", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "Hello world!") != null);
    }

    // 6. Verify GET /sessions/<id> shows status=replied and summary
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        try std.testing.expectEqualStrings("Hello world!", json_util.getString(p.value, "summary").?);
    }
}

test "POST /cancel interrupts an active turn, 409 rejects concurrent turns, and POST /steer queues steer" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-cancel");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    // Mock server that receives the LLM request, sends one partial SSE delta, and then stalls until client disconnects.
    const mock_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var mock_listener = try mock_addr.listen(io, .{ .reuse_address = true });
    defer mock_listener.deinit(io);
    const mock_port = mock_listener.socket.address.getPort();

    var mock_got_req = std.atomic.Value(bool).init(false);

    const StallMock = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        got_req: *std.atomic.Value(bool),

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            const req_body = try testReadHttpRequestBody(ctx.alloc, ctx.io, conn);
            ctx.alloc.free(req_body);

            var wbuf: [1024]u8 = undefined;
            var sw = conn.writer(ctx.io, &wbuf);
            const w = &sw.interface;
            const part = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Working...\"}\n\n";
            try w.writeAll(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: text/event-stream\r\n" ++
                    "Transfer-Encoding: chunked\r\n" ++
                    "Connection: close\r\n\r\n",
            );
            try w.print("{x}\r\n{s}\r\n", .{ part.len, part });
            try w.flush();

            ctx.got_req.store(true, .release);

            // Wait until the cancelled runner closes its socket.
            var drain: [64]u8 = undefined;
            var slices = [_][]u8{&drain};
            while (true) {
                const n = conn.read(ctx.io, &slices) catch break;
                if (n == 0) break;
            }
        }
    };

    var mctx = StallMock{
        .srv = &mock_listener,
        .io = io,
        .alloc = gpa,
        .got_req = &mock_got_req,
    };
    var mock_future = try io.concurrent(StallMock.run, .{&mctx});

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    try srv.startBackground();

    const transport = native.http.Transport.init(gpa, io, null);
    const base = srv.url;

    // 1. Create session
    const create_body = try std.fmt.allocPrint(
        gpa,
        "{{\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\"}}",
        .{ home, mock_port },
    );
    defer gpa.free(create_body);

    const sid: []u8 = blk: {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, create_body, false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 201), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        break :blk try gpa.dupe(u8, json_util.getString(p.value, "id").?);
    };
    defer gpa.free(sid);

    // 2. Start turn -> 202
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/turns", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, "{\"text\":\"Long task\"}", false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 202), resp.status);
    }

    // Wait until mock server is actively mid-stream
    while (!mock_got_req.load(.acquire)) {
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }

    // 3. Second concurrent POST /turns must return 409 Conflict
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/turns", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, "{\"text\":\"Overlap\"}", false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 409), resp.status);
    }

    // 4. POST /steer returns 200 {"ok":true}
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/steer", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, "{\"text\":\"Adjust course\"}", false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("{\"ok\":true}", resp.body);
    }

    // 5. POST /cancel interrupts the active turn immediately -> 200 {"ok":true}
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/cancel", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, "{}", false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("{\"ok\":true}", resp.body);
    }

    // 6. SSE stream receives the partial delta and terminal turn_end with status="interrupted"
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/events", .{ base, sid });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "event: turn_end\ndata: ") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"status\":\"interrupted\"") != null);
    }

    try mock_future.await(io);
}

test "Optional --token bearer auth allows GET /health and enforces 401/200 on protected routes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-auth");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, "super-secret-token");
    defer hub.deinit();

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    try srv.startBackground();

    const transport = native.http.Transport.init(gpa, io, null);
    const base = srv.url;

    // 1. GET /health succeeds WITHOUT token
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/health", .{base});
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }

    // 2. GET /sessions fails with 401 WITHOUT token
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    // 3. GET /sessions fails with 401 with WRONG token
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        const bad_hdrs = [_]core.providers.mod.Header{
            .{ .name = @constCast("Authorization"), .value = @constCast("Bearer wrong-token") },
        };
        var resp = try transport.get(url, &bad_hdrs, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    // 4. GET /sessions and POST /sessions succeed WITH valid Bearer token
    const good_hdrs = [_]core.providers.mod.Header{
        .{ .name = @constCast("Authorization"), .value = @constCast("Bearer super-secret-token") },
    };
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        var resp = try transport.get(url, &good_hdrs, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
    }
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        var resp = try transport.post(url, &good_hdrs, "{\"auth\":\"none\"}", false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 201), resp.status);
    }
}

fn testSendJsonMethod(
    allocator: Allocator,
    io: Io,
    method: std.http.Method,
    url: []const u8,
    body: []const u8,
) !struct { status: u16, body: []u8 } {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(url);
    var req = try client.request(method, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = "application/json" },
        },
    });
    defer req.deinit();

    const body_mut = try allocator.dupe(u8, body);
    defer allocator.free(body_mut);
    try req.sendBodyComplete(body_mut);

    var response = try req.receiveHead(&.{});
    const status: u16 = @backingInt(response.head.status);
    var transfer_buf: [4096]u8 = undefined;
    const reader = response.reader(&transfer_buf);
    const resp_body = try reader.allocRemaining(allocator, .limited(1024 * 1024));
    return .{ .status = status, .body = resp_body };
}

test "PATCH/PUT /sessions/<id>/config (200 idle, 409 running) and per-turn POST /turns overrides" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-cfg");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    // Mock OpenAI Responses server capturing the full incoming HTTP request body so we can verify per-turn overrides.
    const mock_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var mock_listener = try mock_addr.listen(io, .{ .reuse_address = true });
    defer mock_listener.deinit(io);
    const mock_port = mock_listener.socket.address.getPort();

    var captured_req: []u8 = &.{};
    defer if (captured_req.len > 0) gpa.free(captured_req);

    const CaptureMock = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        captured: *[]u8,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            ctx.captured.* = try testReadHttpRequestBody(ctx.alloc, ctx.io, conn);

            var wbuf: [4096]u8 = undefined;
            var sw = conn.writer(ctx.io, &wbuf);
            const w = &sw.interface;
            try w.writeAll(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: text/event-stream\r\n" ++
                    "Transfer-Encoding: chunked\r\n" ++
                    "Connection: close\r\n\r\n",
            );
            const chunks = [_][]const u8{
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Overrides ok.\"}\n\n",
                "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Overrides ok.\"}]}}\n\n",
                "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"model\":\"gpt-6-turn-override\",\"output\":[],\"usage\":{\"input_tokens\":50,\"output_tokens\":5}}}\n\n",
            };
            for (chunks) |ch| {
                try w.print("{x}\r\n{s}\r\n", .{ ch.len, ch });
                try w.flush();
            }
            try w.writeAll("0\r\n\r\n");
            try w.flush();
        }
    };

    var mock_ctx = CaptureMock{
        .srv = &mock_listener,
        .io = io,
        .alloc = gpa,
        .captured = &captured_req,
    };
    var mock_future = try io.concurrent(CaptureMock.run, .{&mock_ctx});

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    try srv.startBackground();

    const transport = native.http.Transport.init(gpa, io, null);
    const base = srv.url;

    // 1. Create session
    const create_body = try std.fmt.allocPrint(
        gpa,
        "{{\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6-initial\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\"}}",
        .{ home, mock_port },
    );
    defer gpa.free(create_body);

    const sid: []u8 = blk: {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions", .{base});
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, create_body, false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 201), resp.status);
        var p = try json_util.parse(gpa, resp.body);
        defer p.deinit();
        break :blk try gpa.dupe(u8, json_util.getString(p.value, "id").?);
    };
    defer gpa.free(sid);

    const cfg_url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/config", .{ base, sid });
    defer gpa.free(cfg_url);

    // 2. PATCH /sessions/<id>/config when idle -> 200 OK with updated config JSON
    {
        const res = try testSendJsonMethod(
            gpa,
            io,
            .PATCH,
            cfg_url,
            "{\"model\":\"gpt-6-patched\",\"effort\":\"medium\",\"speed\":\"fast\",\"service_tier\":\"flex\",\"shell_mode\":\"persistent\",\"ws_mode\":\"off\",\"persist_mode\":\"fast\",\"parallel_tools\":4,\"workdir\":\"/should-not-change\"}",
        );
        defer gpa.free(res.body);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        var p = try json_util.parse(gpa, res.body);
        defer p.deinit();
        try std.testing.expectEqualStrings("gpt-6-patched", json_util.getString(p.value, "model").?);
        try std.testing.expectEqualStrings("medium", json_util.getString(p.value, "reasoning_effort").?);
        try std.testing.expectEqualStrings("fast", json_util.getString(p.value, "speed").?);
        try std.testing.expectEqualStrings("flex", json_util.getString(p.value, "service_tier").?);
        try std.testing.expectEqualStrings("persistent", json_util.getString(p.value, "shell_mode").?);
        try std.testing.expectEqualStrings("off", json_util.getString(p.value, "ws_mode").?);
        try std.testing.expectEqualStrings("fast", json_util.getString(p.value, "persist_mode").?);
        try std.testing.expectEqual(@as(i64, 4), json_util.getInt(p.value, "parallel_tools").?);
        try std.testing.expectEqualStrings(home, json_util.getString(p.value, "workdir").?);
    }

    // 3. PUT /sessions/<id>/config alias also works when idle -> 200 OK
    {
        const res = try testSendJsonMethod(gpa, io, .PUT, cfg_url, "{\"parallel_tools\":3}");
        defer gpa.free(res.body);
        try std.testing.expectEqual(@as(u16, 200), res.status);
        var p = try json_util.parse(gpa, res.body);
        defer p.deinit();
        try std.testing.expectEqual(@as(i64, 3), json_util.getInt(p.value, "parallel_tools").?);
    }

    // 4. PATCH /sessions/<id>/config while session is running -> 409 Conflict
    {
        const ms = hub.getManagedSession(sid).?;
        ms.running.store(true, .seq_cst);
        defer ms.running.store(false, .seq_cst);

        const res = try testSendJsonMethod(gpa, io, .PATCH, cfg_url, "{\"model\":\"blocked\"}");
        defer gpa.free(res.body);
        try std.testing.expectEqual(@as(u16, 409), res.status);
    }

    // 5. POST /sessions/<id>/turns with per-turn override fields -> verify wire request reflects them!
    {
        const turns_url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/turns", .{ base, sid });
        defer gpa.free(turns_url);
        var resp = try transport.post(
            turns_url,
            &.{},
            "{\"text\":\"Test overrides\",\"model\":\"gpt-6-turn-override\",\"effort\":\"low\",\"speed\":\"ultrafast\",\"service_tier\":\"priority\",\"shell_mode\":\"fast\",\"ws_mode\":\"off\",\"persist_mode\":\"fast\",\"parallel_tools\":2}",
            false,
            null,
            null,
        );
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 202), resp.status);
    }

    // Wait for turn to finish via SSE stream
    {
        const ev_url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/events", .{ base, sid });
        defer gpa.free(ev_url);
        var resp = try transport.get(ev_url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "event: turn_end\ndata: ") != null);
    }

    try mock_future.await(io);
    try std.testing.expect(std.mem.indexOf(u8, captured_req, "\"model\":\"gpt-6-turn-override\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured_req, "\"effort\":\"low\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured_req, "\"service_tier\":\"priority\"") != null);
}

test "H5: early 401/404/405 rejections close immediately without 100 Continue or body drain" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-h5");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, "top-secret");
    defer hub.deinit();

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    try srv.startBackground();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(srv.port()) };

    // 1. Unauthenticated POST with Expect: 100-continue and 1 GiB Content-Length (body never sent)
    {
        const conn = try addr.connect(io, .{ .mode = .stream });
        defer conn.close(io);
        var dl = native.net_util.DeadlineIo.init(io, 5_000);
        try http_server.writeAllStream(
            io,
            conn,
            "POST /sessions HTTP/1.1\r\n" ++
                "Host: 127.0.0.1\r\n" ++
                "Expect: 100-continue\r\n" ++
                "Content-Length: 1073741824\r\n" ++
                "Connection: keep-alive\r\n\r\n",
        );

        var resp_buf: std.ArrayList(u8) = .empty;
        defer resp_buf.deinit(gpa);
        var tmp: [1024]u8 = undefined;
        while (true) {
            var slices = [_][]u8{&tmp};
            const n = conn.read(dl.io(), &slices) catch break;
            if (n == 0) break;
            try resp_buf.appendSlice(gpa, tmp[0..n]);
        }
        try std.testing.expect(std.mem.startsWith(u8, resp_buf.items, "HTTP/1.1 401 "));
        try std.testing.expect(std.mem.indexOf(u8, resp_buf.items, "100 Continue") == null);
        try std.testing.expect(core.errors.containsIgnoreCase(resp_buf.items, "connection: close"));
    }

    // 2. Authorized POST to unknown route with Expect: 100-continue and 1 GiB Content-Length
    {
        const conn = try addr.connect(io, .{ .mode = .stream });
        defer conn.close(io);
        var dl = native.net_util.DeadlineIo.init(io, 5_000);
        try http_server.writeAllStream(
            io,
            conn,
            "POST /does-not-exist HTTP/1.1\r\n" ++
                "Host: 127.0.0.1\r\n" ++
                "Authorization: Bearer top-secret\r\n" ++
                "Expect: 100-continue\r\n" ++
                "Content-Length: 1073741824\r\n" ++
                "Connection: keep-alive\r\n\r\n",
        );

        var resp_buf: std.ArrayList(u8) = .empty;
        defer resp_buf.deinit(gpa);
        var tmp: [1024]u8 = undefined;
        while (true) {
            var slices = [_][]u8{&tmp};
            const n = conn.read(dl.io(), &slices) catch break;
            if (n == 0) break;
            try resp_buf.appendSlice(gpa, tmp[0..n]);
        }
        try std.testing.expect(std.mem.startsWith(u8, resp_buf.items, "HTTP/1.1 404 "));
        try std.testing.expect(std.mem.indexOf(u8, resp_buf.items, "100 Continue") == null);
        try std.testing.expect(core.errors.containsIgnoreCase(resp_buf.items, "connection: close"));
    }

    // 3. Method not allowed on /health with 1 GiB Content-Length
    {
        const conn = try addr.connect(io, .{ .mode = .stream });
        defer conn.close(io);
        var dl = native.net_util.DeadlineIo.init(io, 5_000);
        try http_server.writeAllStream(
            io,
            conn,
            "POST /health HTTP/1.1\r\n" ++
                "Host: 127.0.0.1\r\n" ++
                "Content-Length: 1073741824\r\n" ++
                "Connection: keep-alive\r\n\r\n",
        );

        var resp_buf: std.ArrayList(u8) = .empty;
        defer resp_buf.deinit(gpa);
        var tmp: [1024]u8 = undefined;
        while (true) {
            var slices = [_][]u8{&tmp};
            const n = conn.read(dl.io(), &slices) catch break;
            if (n == 0) break;
            try resp_buf.appendSlice(gpa, tmp[0..n]);
        }
        try std.testing.expect(std.mem.startsWith(u8, resp_buf.items, "HTTP/1.1 405 "));
        try std.testing.expect(core.errors.containsIgnoreCase(resp_buf.items, "connection: close"));
    }
}

test "ManagedSession bounded event window caps retained events leak-free and emits history_truncated" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-evcap");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    const created = try hub.createSession(home, true, .{});
    const sess = created.session;
    sess.max_events = 5;

    // Push 7 streaming text deltas + 1 terminal turn_end = 8 total events.
    // With max_events = 5, seqs 1..3 must be evicted and freed cleanly while seqs 4..8 are retained.
    var msg_buf: [32]u8 = undefined;
    for (1..8) |i| {
        const delta = try std.fmt.bufPrint(&msg_buf, "chunk-{d}", .{i});
        const ev = harness.HarnessEvent{
            .kind = .stream_text_delta,
            .turn = 1,
            .text = delta,
        };
        sess.recordHarnessEvent(1, &ev);
    }
    sess.recordTurnEnd(1, .replied, "done", "test-model", .{}, null);

    try std.testing.expectEqual(@as(usize, 5), sess.retainedCount());
    try std.testing.expectEqual(@as(u64, 3), sess.dropped_through_seq);
    try std.testing.expectEqual(@as(u64, 4), sess.oldestRetainedSeq());
    try std.testing.expectEqual(@as(u64, 9), sess.next_seq);

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    try srv.startBackground();

    const transport = native.http.Transport.init(gpa, io, null);
    const base = srv.url;

    // 1. ?since=0&follow=0 must emit history_truncated BEFORE retained events 4..8.
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/events?since=0&follow=0", .{ base, created.id });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);

        const trunc_frame =
            "id: 3\n" ++
            "event: history_truncated\n" ++
            "data: {\"dropped_through\":3,\"next_seq\":4}\n\n";
        const trunc_pos = std.mem.indexOf(u8, resp.body, trunc_frame) orelse return error.TestUnexpectedResult;
        const seq4_pos = std.mem.indexOf(u8, resp.body, "id: 4\nevent: text\n") orelse return error.TestUnexpectedResult;
        try std.testing.expect(trunc_pos < seq4_pos);

        // Evicted events 1..3 must not appear as normal text events; retained 4..8 must appear.
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "id: 1\n") == null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "id: 2\n") == null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"delta\":\"chunk-3\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"delta\":\"chunk-4\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"delta\":\"chunk-7\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "id: 8\nevent: turn_end\n") != null);
    }

    // 2. Last-Event-ID: 1 (< dropped_through_seq 3) also emits history_truncated before 4..8.
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/events?follow=0", .{ base, created.id });
        defer gpa.free(url);
        const hdrs = [_]core.providers.mod.Header{
            .{ .name = @constCast("Last-Event-ID"), .value = @constCast("1") },
        };
        var resp = try transport.get(url, &hdrs, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "event: history_truncated\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "id: 4\nevent: text\n") != null);
    }

    // 3. ?since=3&follow=0 missed nothing (3 == dropped_through_seq) -> no history_truncated, streams 4..8.
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/events?since=3&follow=0", .{ base, created.id });
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "history_truncated") == null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "id: 4\nevent: text\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "id: 8\nevent: turn_end\n") != null);
    }
}

test "non-loopback bind requires --token or --allow-unauthenticated; AF_UNIX and loopback allowed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Loopback hosts allowed without token
    try std.testing.expect(!requiresTokenForBind(.{ .host = "127.0.0.1" }));
    try std.testing.expect(!requiresTokenForBind(.{ .host = "localhost" }));
    try std.testing.expect(!requiresTokenForBind(.{ .host = "::1" }));
    try std.testing.expect(!requiresTokenForBind(.{ .host = "[::1]" }));

    // Non-loopback hosts rejected without token or --allow-unauthenticated
    try std.testing.expect(requiresTokenForBind(.{ .host = "0.0.0.0" }));
    try std.testing.expect(requiresTokenForBind(.{ .host = "::" }));
    try std.testing.expect(requiresTokenForBind(.{ .host = "192.168.1.10" }));
    // Empty token must NOT bypass non-loopback guard
    try std.testing.expect(requiresTokenForBind(.{ .host = "0.0.0.0", .token = "" }));

    // --token allows non-loopback
    try std.testing.expect(!requiresTokenForBind(.{ .host = "0.0.0.0", .token = "secret" }));
    // --allow-unauthenticated allows non-loopback
    try std.testing.expect(!requiresTokenForBind(.{ .host = "0.0.0.0", .allow_unauthenticated = true }));
    // AF_UNIX socket mode is unaffected by host
    try std.testing.expect(!requiresTokenForBind(.{ .host = "0.0.0.0", .socket = "/tmp/hz.sock" }));

    // cmdServe fails closed with exit code 2 on non-loopback without auth
    try std.testing.expectEqual(@as(u8, 2), try cmdServe(gpa, io, null, &.{ "--host", "0.0.0.0", "--port", "0" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdServe(gpa, io, null, &.{ "--host", "0.0.0.0", "--token", "" }));
}

test "DaemonServer caps concurrent connections at max_concurrent_conns and replies 503 server_busy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-cap");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    srv.max_concurrent_conns = 1;
    try srv.startBackground();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(srv.port()) };

    // Hold 1 active connection slot open
    const held = try addr.connect(io, .{ .mode = .stream });
    defer held.close(io);
    var waited: usize = 0;
    while (srv.active_conns.load(.seq_cst) < 1 and waited < 500) : (waited += 1) {
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 1), srv.active_conns.load(.seq_cst));

    // Second concurrent connection must immediately receive 503 Service Unavailable
    {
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
        try std.testing.expect(core.errors.containsIgnoreCase(resp_buf.items, "connection: close"));
    }
}

test "DaemonServer reclaims connection slot promptly when SSE client disconnects abruptly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-sse-disc");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    const created = try hub.createSession(home, true, .{});

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    srv.max_concurrent_conns = 2;
    try srv.startBackground();

    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(srv.port()) };

    // Open and abruptly close 4 SSE follow=true streams on an idle session (exceeding max_concurrent_conns=2).
    for (0..4) |_| {
        const s = try addr.connect(io, .{ .mode = .stream });
        const req_str = try std.fmt.allocPrint(
            gpa,
            "GET /sessions/{s}/events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n",
            .{created.id},
        );
        defer gpa.free(req_str);
        try http_server.writeAllStream(io, s, req_str);

        // Read SSE headers so we know routeEvents entered the wait loop.
        var hdr_buf: [512]u8 = undefined;
        var slices = [_][]u8{&hdr_buf};
        var dl = native.net_util.DeadlineIo.init(io, 5_000);
        const n = try s.read(dl.io(), &slices);
        try std.testing.expect(n > 0);
        try std.testing.expect(std.mem.indexOf(u8, hdr_buf[0..n], "text/event-stream") != null);

        // Abruptly close client TCP socket.
        s.close(io);

        // Connection slot must be reclaimed promptly (well within 2s).
        var waited: usize = 0;
        while (srv.active_conns.load(.seq_cst) > 0 and waited < 200) : (waited += 1) {
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        try std.testing.expectEqual(@as(usize, 0), srv.active_conns.load(.seq_cst));
    }
}

test "GET /sessions?cwd=... excludes non-matching in-memory sessions and POST /steer rejects idle session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-cwd-steer");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    const s_a = try hub.createSession("/tmp/proj-a", true, .{});
    const s_b = try hub.createSession("/tmp/proj-b", true, .{});

    const srv = try DaemonServer.init(gpa, io, &hub, .{ .tcp = .{ .host = "127.0.0.1", .port = 0 } });
    defer srv.deinit();
    try srv.startBackground();

    const transport = native.http.Transport.init(gpa, io, null);

    // 1. GET /sessions?cwd=%2Ftmp%2Fproj-a must return ONLY s_a, NOT s_b.
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions?cwd=%2Ftmp%2Fproj-a", .{srv.url});
        defer gpa.free(url);
        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, s_a.id) != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, s_b.id) == null);
    }

    // 2. POST /steer while idle must return 409 Conflict.
    {
        const url = try std.fmt.allocPrint(gpa, "{s}/sessions/{s}/steer", .{ srv.url, s_a.id });
        defer gpa.free(url);
        var resp = try transport.post(url, &.{}, "{\"text\":\"stale steer\"}", false, null, null);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 409), resp.status);
    }
}

test "DaemonHub routes respond 500 with keep_alive=false on OOM instead of skipping req.respond" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-oom");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();

    // Use a 0-budget FailingAllocator for the per-route arena so routeHealth hits OOM.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var in_r = Io.Reader.fixed("GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var out_w: Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();

    var http_srv = std.http.Server.init(&in_r, &out_w.writer);
    var req = try http_srv.receiveHead();
    hub.routeHealth(failing.allocator(), &req, true);

    try std.testing.expect(http_srv.reader.state == .closing);
    try std.testing.expect(std.mem.startsWith(u8, out_w.written(), "HTTP/1.1 500"));
    try std.testing.expect(std.mem.indexOf(u8, out_w.written(), "out of memory") != null);
}

test "ManagedSession direct SSE event formatting emits valid single-line JSON and DaemonHub evicts oldest idle sessions" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const home = try makeTempRoot(gpa, io, "hz-srv-evict");
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var hub = try DaemonHub.init(gpa, io, home, null, null);
    defer hub.deinit();
    hub.max_idle_sessions = 2;

    // 1. Direct JSON formatting for tool_start (pretty JSON + raw fallback), retry, compaction, delivered, turn_end.
    const s1 = try hub.createSession(home, true, .{});
    const sess = s1.session;

    const ev_tool_pretty = harness.HarnessEvent{
        .kind = .tool_start,
        .turn = 2,
        .tool_name = @constCast("bash"),
        .tool_call_id = @constCast("call_1"),
        .tool_args_json = @constCast("{\n  \"command\": \"echo hi\"\n}"),
    };
    sess.recordHarnessEvent(1, &ev_tool_pretty);

    const ev_tool_bad = harness.HarnessEvent{
        .kind = .tool_start,
        .turn = 2,
        .tool_name = @constCast("bash"),
        .tool_args_json = @constCast("not-json\nline2"),
    };
    sess.recordHarnessEvent(1, &ev_tool_bad);

    const ev_retry = harness.HarnessEvent{
        .kind = .retry,
        .turn = 2,
        .text = @constCast("rate limited"),
        .attempt = 2,
        .wait_ms = 500,
        .layer = .request,
    };
    sess.recordHarnessEvent(1, &ev_retry);

    const ev_delivered = harness.HarnessEvent{
        .kind = .delivered,
        .turn = 2,
        .text = @constCast("steer text"),
        .steered = true,
    };
    sess.recordHarnessEvent(1, &ev_delivered);

    sess.recordTurnEnd(1, .replied, "All done", "gpt-6-astra", .{
        .turn = 2,
        .model_calls = 1,
        .tool_calls = 1,
        .bash_calls = 1,
        .input_tokens = 100,
        .output_tokens = 25,
        .cost_usd = 0.00125,
    }, null);

    try std.testing.expectEqual(@as(usize, 5), sess.retainedCount());
    for (sess.events.items) |ev| {
        // SSE data payloads must never contain raw newlines.
        try std.testing.expect(std.mem.indexOfScalar(u8, ev.data_json, '\n') == null);
        var parsed = try json_util.parse(gpa, ev.data_json);
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, @intCast(ev.seq)), json_util.getInt(parsed.value, "seq").?);
        try std.testing.expectEqualStrings(ev.kind, json_util.getString(parsed.value, "type").?);
    }
    {
        var p0 = try json_util.parse(gpa, sess.events.items[0].data_json);
        defer p0.deinit();
        try std.testing.expectEqualStrings("echo hi", json_util.getString(p0.value.object.get("args").?, "command").?);
        var p1 = try json_util.parse(gpa, sess.events.items[1].data_json);
        defer p1.deinit();
        try std.testing.expectEqualStrings("not-json\nline2", json_util.getString(p1.value, "args").?);
        var p4 = try json_util.parse(gpa, sess.events.items[4].data_json);
        defer p4.deinit();
        try std.testing.expectEqualStrings("All done", json_util.getString(p4.value, "summary").?);
        try std.testing.expectEqual(@as(i64, 100), json_util.getInt(p4.value.object.get("usage").?, "input_tokens").?);
    }

    // 2. Bounded idle session eviction respects `max_idle_sessions` and active ref pinning.
    const s1_id = try gpa.dupe(u8, s1.id);
    defer gpa.free(s1_id);
    const pinned = (try hub.acquireSession(s1_id)).?;
    var pinned_held = true;
    defer if (pinned_held) hub.releaseSession(pinned);

    const s2 = try hub.createSession(home, true, .{});
    const s2_id = try gpa.dupe(u8, s2.id);
    defer gpa.free(s2_id);
    const s3 = try hub.createSession(home, true, .{});
    const s3_id = try gpa.dupe(u8, s3.id);
    defer gpa.free(s3_id);
    const s4 = try hub.createSession(home, true, .{});
    const s4_id = try gpa.dupe(u8, s4.id);
    defer gpa.free(s4_id);

    // s1 is pinned (`active_refs == 1`), s3 and s4 are the 2 newest idle sessions, so s2 must be evicted.
    try std.testing.expect(hub.getManagedSession(s1_id) != null);
    try std.testing.expect(hub.getManagedSession(s2_id) == null);
    try std.testing.expect(hub.getManagedSession(s3_id) != null);
    try std.testing.expect(hub.getManagedSession(s4_id) != null);

    // After releasing s1, an explicit sweep enforces `max_idle_sessions == 2` cleanly.
    hub.releaseSession(pinned);
    pinned_held = false;
    hub.sweepMaintenance();
    try std.testing.expectEqual(@as(usize, 2), hub.sessionCount());
    try std.testing.expect(hub.getManagedSession(s1_id) != null);
    try std.testing.expect(hub.getManagedSession(s3_id) == null);
    try std.testing.expect(hub.getManagedSession(s4_id) != null);
}
