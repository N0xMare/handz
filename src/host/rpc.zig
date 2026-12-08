const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const cli = @import("cli.zig");
const signal_guard = @import("signal_guard.zig");
const stdio_rpc = @import("stdio_rpc.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const store = native.store;
const runner = native.runner;

pub const Value = json_util.Value;

const RpcSession = struct {
    id: []u8,
    dir: []u8,
    control: runner.RunControl,
    running: std.atomic.Value(bool) = .init(false),
    worker: ?std.Thread = null,
    last_status: harness.SessionStatus = .idle,
    last_summary: []u8 = &.{},

    fn deinit(self: *RpcSession, allocator: Allocator) void {
        self.control.cancel();
        if (self.worker) |w| {
            w.join();
            self.worker = null;
        }
        self.control.deinit();
        allocator.free(self.id);
        allocator.free(self.dir);
        if (self.last_summary.len > 0) allocator.free(self.last_summary);
    }
};

pub const RpcEngine = struct {
    allocator: Allocator,
    io: Io,
    home: []u8,
    environ_map: ?*const std.process.Environ.Map,
    writer: *stdio_rpc.LockedLineWriter,
    mutex: Io.Mutex = .init,
    sessions: std.StringHashMap(*RpcSession),
    should_exit: bool = false,

    pub fn init(
        allocator: Allocator,
        io: Io,
        home: []const u8,
        environ_map: ?*const std.process.Environ.Map,
        writer: *stdio_rpc.LockedLineWriter,
    ) !RpcEngine {
        return .{
            .allocator = allocator,
            .io = io,
            .home = try allocator.dupe(u8, home),
            .environ_map = environ_map,
            .writer = writer,
            .sessions = std.StringHashMap(*RpcSession).init(allocator),
        };
    }

    pub fn cancelAll(self: *RpcEngine) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var it = self.sessions.valueIterator();
        while (it.next()) |sp| {
            sp.*.control.cancel();
        }
    }

    pub fn deinit(self: *RpcEngine) void {
        self.cancelAll();
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            e.value_ptr.*.deinit(self.allocator);
            self.allocator.destroy(e.value_ptr.*);
            self.allocator.free(e.key_ptr.*);
        }
        self.sessions.deinit();
        self.allocator.free(self.home);
    }

    pub fn handleLine(self: *RpcEngine, line: []const u8) !void {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return;

        var parsed = json_util.parse(self.allocator, trimmed) catch {
            try self.emitError(null, "invalid JSON");
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            try self.emitError(null, "expected JSON object");
            return;
        }

        const id_val = parsed.value.object.get("id");
        const op = json_util.getString(parsed.value, "op") orelse {
            try self.emitError(id_val, "missing 'op' field");
            return;
        };

        if (std.mem.eql(u8, op, "ping")) {
            try self.emitOk(id_val, "{\"pong\":true}");
        } else if (std.mem.eql(u8, op, "shutdown")) {
            self.should_exit = true;
            try self.emitOk(id_val, "{\"shutting_down\":true}");
        } else if (std.mem.eql(u8, op, "create")) {
            try self.opCreate(id_val, parsed.value);
        } else if (std.mem.eql(u8, op, "submit")) {
            try self.opSubmit(id_val, parsed.value);
        } else if (std.mem.eql(u8, op, "steer")) {
            try self.opSteer(id_val, parsed.value);
        } else if (std.mem.eql(u8, op, "cancel")) {
            try self.opCancel(id_val, parsed.value);
        } else if (std.mem.eql(u8, op, "status")) {
            try self.opStatus(id_val, parsed.value);
        } else if (std.mem.eql(u8, op, "configure")) {
            try self.opConfigure(id_val, parsed.value);
        } else {
            try self.emitError(id_val, "unknown op");
        }
    }

    fn opCreate(self: *RpcEngine, id_val: ?Value, req: Value) !void {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = if (json_util.getString(req, "cwd")) |c| c else blk: {
            const n = try std.process.currentPath(self.io, &cwd_buf);
            break :blk cwd_buf[0..n];
        };

        var overrides: cli.CliOverrides = .{};
        overrides.applyJson(req);
        const cfg_json = cli.buildSessionConfigJson(self.allocator, self.io, self.home, cwd, self.environ_map, overrides) catch |err| switch (err) {
            error.UnknownProvider => {
                try self.emitError(id_val, "unknown provider");
                return;
            },
            else => return err,
        };
        defer self.allocator.free(cfg_json);

        const sdir = try store.createSessionDir(self.allocator, self.io, self.home, cwd, true, cfg_json);
        var owned_in_map = false;
        errdefer if (!owned_in_map) self.allocator.free(sdir);
        const sid = try self.allocator.dupe(u8, std.fs.path.basename(sdir));
        errdefer if (!owned_in_map) self.allocator.free(sid);

        const rs = try self.allocator.create(RpcSession);
        errdefer if (!owned_in_map) self.allocator.destroy(rs);
        rs.* = .{
            .id = sid,
            .dir = sdir,
            .control = runner.RunControl.init(self.allocator, self.io),
        };
        errdefer if (!owned_in_map) rs.control.deinit();

        const key = try self.allocator.dupe(u8, sid);
        errdefer if (!owned_in_map) self.allocator.free(key);

        {
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            try self.sessions.put(key, rs);
            owned_in_map = true;
        }

        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        var o: json_util.ObjectMap = .empty;
        if (id_val) |iv| try json_util.putValue(aa.allocator(), &o, "id", iv);
        try json_util.putBool(aa.allocator(), &o, "ok", true);
        try json_util.putString(aa.allocator(), &o, "session_id", sid);
        try json_util.putString(aa.allocator(), &o, "path", sdir);
        const encoded = try json_util.stringify(aa.allocator(), Value{ .object = o });
        self.writer.writeLineBestEffort(encoded);
    }

    const WorkerCtx = struct {
        engine: *RpcEngine,
        session: *RpcSession,
        id_json: ?[]u8,
        text: []u8,
        images_json: ?[]u8,
        steerable: bool,
        model_override: ?[]u8 = null,
        effort_override: ?[]u8 = null,
        speed_override: ?[]u8 = null,
        service_tier_override: ?[]u8 = null,
        shell_mode_override: ?core.prompt.ShellMode = null,
        ws_mode_override: ?harness.WsMode = null,
        persist_mode_override: ?store.PersistMode = null,
        parallel_tools_override: ?u8 = null,

        fn deinit(self: *WorkerCtx, allocator: Allocator) void {
            if (self.id_json) |ij| allocator.free(ij);
            if (self.text.len > 0) allocator.free(self.text);
            if (self.images_json) |im| allocator.free(im);
            if (self.model_override) |m| allocator.free(m);
            if (self.effort_override) |e| allocator.free(e);
            if (self.speed_override) |sp| allocator.free(sp);
            if (self.service_tier_override) |st| allocator.free(st);
            allocator.destroy(self);
        }
    };

    const SinkBridge = struct {
        engine: *RpcEngine,
        session_id: []const u8,

        fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
            const self: *SinkBridge = @ptrCast(@alignCast(ctx_ptr));
            var aa = std.heap.ArenaAllocator.init(self.engine.allocator);
            defer aa.deinit();
            const a = aa.allocator();
            var o: json_util.ObjectMap = .empty;
            json_util.putString(a, &o, "type", "event") catch return;
            json_util.putString(a, &o, "session_id", self.session_id) catch return;
            json_util.putString(a, &o, "event", @tagName(ev.kind)) catch return;
            json_util.putInt(a, &o, "turn", @intCast(ev.turn)) catch return;
            if (ev.text.len > 0) json_util.putString(a, &o, "text", ev.text) catch return;
            if (ev.tool_name.len > 0) json_util.putString(a, &o, "tool", ev.tool_name) catch return;
            if (ev.tool_call_id.len > 0) json_util.putString(a, &o, "call_id", ev.tool_call_id) catch return;
            const s = json_util.stringify(a, Value{ .object = o }) catch return;
            self.engine.writer.writeLineBestEffort(s);
        }
    };

    fn buildWorkerCompletionJson(
        allocator: Allocator,
        id_json: ?[]const u8,
        session_id: []const u8,
        res_ok: ?*const runner.RunOutcome,
        res_err: ?anyerror,
    ) ![]u8 {
        var aa = std.heap.ArenaAllocator.init(allocator);
        defer aa.deinit();
        const a = aa.allocator();
        var o: json_util.ObjectMap = .empty;
        if (id_json) |ij| {
            const iv = try json_util.parseLeaky(a, ij);
            try json_util.putValue(a, &o, "id", iv);
        }
        if (res_ok) |out| {
            try json_util.putBool(a, &o, "ok", !out.status.isErrorExit());
            try json_util.putString(a, &o, "session_id", session_id);
            try json_util.putString(a, &o, "status", out.status.toString());
            try json_util.putString(a, &o, "summary", out.summary);
            var u: json_util.ObjectMap = .empty;
            try json_util.putInt(a, &u, "model_calls", @intCast(out.meta.model_calls));
            try json_util.putInt(a, &u, "tool_calls", @intCast(out.meta.tool_calls));
            try json_util.putInt(a, &u, "input_tokens", @intCast(out.meta.input_tokens));
            try json_util.putInt(a, &u, "output_tokens", @intCast(out.meta.output_tokens));
            try json_util.putFloat(a, &u, "cost_usd", out.meta.cost_usd);
            try json_util.putValue(a, &o, "usage", .{ .object = u });
        } else if (res_err) |err| {
            try json_util.putBool(a, &o, "ok", false);
            try json_util.putString(a, &o, "session_id", session_id);
            try json_util.putString(a, &o, "error", @errorName(err));
        }
        return json_util.stringify(allocator, Value{ .object = o });
    }

    fn emitWorkerOomFallback(writer: *stdio_rpc.LockedLineWriter, id_json: ?[]const u8) void {
        var stack_buf: [512]u8 = undefined;
        if (id_json) |ij| {
            if (std.fmt.bufPrint(&stack_buf, "{{\"id\":{s},\"ok\":false,\"error\":\"out_of_memory\"}}", .{ij})) |line| {
                writer.writeLineBestEffort(line);
                return;
            } else |_| {}
        }
        writer.writeLineBestEffort("{\"ok\":false,\"error\":\"out_of_memory\"}");
    }

    fn workerMain(wctx: *WorkerCtx) void {
        const eng = wctx.engine;
        const sess = wctx.session;
        defer {
            wctx.deinit(eng.allocator);
            sess.running.store(false, .seq_cst);
        }

        var bridge = SinkBridge{ .engine = eng, .session_id = sess.id };
        const sink = runner.EventSink{ .ctx = @ptrCast(&bridge), .func = SinkBridge.onEvent };

        const res = runner.runSession(eng.allocator, eng.io, .{
            .session_dir = sess.dir,
            .home_dir = eng.home,
            .environ_map = eng.environ_map,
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
        });

        if (res) |out_val| {
            var out = out_val;
            defer out.deinit(eng.allocator);
            {
                eng.mutex.lockUncancelable(eng.io);
                defer eng.mutex.unlock(eng.io);
                sess.last_status = out.status;
                if (sess.last_summary.len > 0) eng.allocator.free(sess.last_summary);
                sess.last_summary = eng.allocator.dupe(u8, out.summary) catch &.{};
            }
            if (buildWorkerCompletionJson(eng.allocator, wctx.id_json, sess.id, &out, null)) |encoded| {
                defer eng.allocator.free(encoded);
                eng.writer.writeLineBestEffort(encoded);
            } else |_| {
                emitWorkerOomFallback(eng.writer, wctx.id_json);
            }
        } else |err| {
            eng.mutex.lockUncancelable(eng.io);
            sess.last_status = .@"error";
            eng.mutex.unlock(eng.io);
            if (buildWorkerCompletionJson(eng.allocator, wctx.id_json, sess.id, null, err)) |encoded| {
                defer eng.allocator.free(encoded);
                eng.writer.writeLineBestEffort(encoded);
            } else |_| {
                emitWorkerOomFallback(eng.writer, wctx.id_json);
            }
        }
    }

    fn opSubmit(self: *RpcEngine, id_val: ?Value, req: Value) !void {
        const sid = json_util.getString(req, "session_id") orelse {
            try self.emitError(id_val, "missing 'session_id'");
            return;
        };
        const text = json_util.getString(req, "text") orelse {
            try self.emitError(id_val, "missing 'text'");
            return;
        };

        try self.mutex.lock(self.io);
        const sess_opt = self.sessions.get(sid);
        self.mutex.unlock(self.io);

        const sess = sess_opt orelse {
            try self.emitError(id_val, "unknown session_id");
            return;
        };
        if (sess.running.cmpxchgStrong(false, true, .seq_cst, .seq_cst) != null) {
            try self.emitError(id_val, "session is already running a turn");
            return;
        }
        var spawned = false;
        errdefer if (!spawned) sess.running.store(false, .seq_cst);

        if (sess.worker) |prev| {
            prev.join();
            sess.worker = null;
        }
        {
            self.mutex.lockUncancelable(self.io);
            sess.last_status = .running;
            self.mutex.unlock(self.io);
        }
        sess.control.reset();

        const shell_mode_override: ?core.prompt.ShellMode = if (json_util.getString(req, "shell_mode")) |sm|
            core.prompt.ShellMode.fromString(sm)
        else
            null;
        const ws_mode_override: ?harness.WsMode = if (json_util.getString(req, "ws_mode")) |wm|
            harness.WsMode.fromString(wm)
        else
            null;
        const persist_mode_override: ?store.PersistMode = if (json_util.getString(req, "persist_mode")) |pm|
            store.PersistMode.fromString(pm)
        else
            null;
        const parallel_tools_override: ?u8 = if (json_util.getInt(req, "parallel_tools")) |pt|
            @as(u8, @intCast(std.math.clamp(pt, 1, 8)))
        else
            null;

        const wctx = try self.allocator.create(WorkerCtx);
        wctx.* = .{
            .engine = self,
            .session = sess,
            .id_json = null,
            .text = &.{},
            .images_json = null,
            .steerable = json_util.getBool(req, "steerable") orelse false,
            .shell_mode_override = shell_mode_override,
            .ws_mode_override = ws_mode_override,
            .persist_mode_override = persist_mode_override,
            .parallel_tools_override = parallel_tools_override,
        };
        errdefer if (!spawned) wctx.deinit(self.allocator);

        if (id_val) |iv| wctx.id_json = try json_util.stringify(self.allocator, iv);
        wctx.text = try self.allocator.dupe(u8, text);
        if (req.object.get("images")) |im| {
            if (im != .null) wctx.images_json = try json_util.stringify(self.allocator, im);
        }
        if (json_util.getString(req, "model")) |m| wctx.model_override = try self.allocator.dupe(u8, m);
        if (json_util.getString(req, "effort") orelse json_util.getString(req, "reasoning_effort")) |e| {
            wctx.effort_override = try self.allocator.dupe(u8, e);
        }
        if (json_util.getString(req, "speed")) |sp| wctx.speed_override = try self.allocator.dupe(u8, sp);
        if (json_util.getString(req, "service_tier")) |st| wctx.service_tier_override = try self.allocator.dupe(u8, st);
        sess.worker = try std.Thread.spawn(.{}, workerMain, .{wctx});
        spawned = true;
    }

    fn opConfigure(self: *RpcEngine, id_val: ?Value, req: Value) !void {
        const sid = json_util.getString(req, "session_id") orelse {
            try self.emitError(id_val, "missing 'session_id'");
            return;
        };

        try self.mutex.lock(self.io);
        const sess_opt = self.sessions.get(sid);
        self.mutex.unlock(self.io);

        const sess = sess_opt orelse {
            try self.emitError(id_val, "unknown session_id");
            return;
        };
        if (sess.running.load(.seq_cst)) {
            try self.emitError(id_val, "cannot configure session while running");
            return;
        }

        const updated = cli.patchSessionConfigFile(self.allocator, self.io, sess.dir, req) catch |err| switch (err) {
            error.InvalidConfigValue => {
                try self.emitError(id_val, "invalid config value");
                return;
            },
            else => {
                try self.emitError(id_val, @errorName(err));
                return;
            },
        };
        self.allocator.free(updated);

        try self.emitOk(id_val, "{\"data\":{\"configured\":true}}");
    }

    fn opSteer(self: *RpcEngine, id_val: ?Value, req: Value) !void {
        const sid = json_util.getString(req, "session_id") orelse {
            try self.emitError(id_val, "missing 'session_id'");
            return;
        };
        const text = json_util.getString(req, "text") orelse {
            try self.emitError(id_val, "missing 'text'");
            return;
        };
        try self.mutex.lock(self.io);
        const sess = self.sessions.get(sid);
        self.mutex.unlock(self.io);
        if (sess) |s| {
            if (!s.running.load(.seq_cst)) {
                try self.emitError(id_val, "session is not running");
                return;
            }
            try s.control.steer(text);
            try self.emitOk(id_val, "{\"steered\":true}");
        } else {
            try self.emitError(id_val, "unknown session_id");
        }
    }

    fn opCancel(self: *RpcEngine, id_val: ?Value, req: Value) !void {
        const sid = json_util.getString(req, "session_id") orelse {
            try self.emitError(id_val, "missing 'session_id'");
            return;
        };
        try self.mutex.lock(self.io);
        const sess = self.sessions.get(sid);
        self.mutex.unlock(self.io);
        if (sess) |s| {
            s.control.cancel();
            try self.emitOk(id_val, "{\"cancelled\":true}");
        } else {
            try self.emitError(id_val, "unknown session_id");
        }
    }

    fn opStatus(self: *RpcEngine, id_val: ?Value, req: Value) !void {
        const sid = json_util.getString(req, "session_id") orelse {
            try self.emitError(id_val, "missing 'session_id'");
            return;
        };
        self.mutex.lockUncancelable(self.io);
        const sess = self.sessions.get(sid);
        const is_run: bool = if (sess) |s| s.running.load(.seq_cst) else false;
        const status_str: ?[]const u8 = if (sess) |s|
            (if (is_run) "running" else s.last_status.toString())
        else
            null;
        self.mutex.unlock(self.io);
        if (sess) |s| {
            var aa = std.heap.ArenaAllocator.init(self.allocator);
            defer aa.deinit();
            var o: json_util.ObjectMap = .empty;
            if (id_val) |iv| try json_util.putValue(aa.allocator(), &o, "id", iv);
            try json_util.putBool(aa.allocator(), &o, "ok", true);
            try json_util.putString(aa.allocator(), &o, "session_id", s.id);
            try json_util.putBool(aa.allocator(), &o, "running", is_run);
            try json_util.putString(aa.allocator(), &o, "status", status_str.?);
            const encoded = try json_util.stringify(aa.allocator(), Value{ .object = o });
            self.writer.writeLineBestEffort(encoded);
        } else {
            try self.emitError(id_val, "unknown session_id");
        }
    }

    fn emitOk(self: *RpcEngine, id_val: ?Value, extra_obj_json: []const u8) !void {
        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();
        var o: json_util.ObjectMap = .empty;
        if (id_val) |iv| try json_util.putValue(a, &o, "id", iv);
        try json_util.putBool(a, &o, "ok", true);
        if (json_util.parseLeaky(a, extra_obj_json)) |ev| {
            if (ev == .object) {
                var it = ev.object.iterator();
                while (it.next()) |e| try o.put(a, e.key_ptr.*, e.value_ptr.*);
            }
        } else |_| {}
        const encoded = try json_util.stringify(a, Value{ .object = o });
        self.writer.writeLineBestEffort(encoded);
    }

    fn emitError(self: *RpcEngine, id_val: ?Value, msg: []const u8) !void {
        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();
        var o: json_util.ObjectMap = .empty;
        if (id_val) |iv| try json_util.putValue(a, &o, "id", iv);
        try json_util.putBool(a, &o, "ok", false);
        try json_util.putString(a, &o, "error", msg);
        const encoded = try json_util.stringify(a, Value{ .object = o });
        self.writer.writeLineBestEffort(encoded);
    }

    /// Reads bounded NDJSON RPC requests from `reader` until EOF or `shutdown`.
    /// Lines exceeding `max_line_bytes` emit a JSON error response and drain cleanly
    /// so framing remains intact without unbounded memory allocation.
    pub fn serveReader(self: *RpcEngine, reader: *Io.Reader, max_line_bytes: usize) !void {
        try self.serveReaderInterruptible(reader, max_line_bytes, null, null);
    }

    pub fn serveReaderInterruptible(
        self: *RpcEngine,
        reader: *Io.Reader,
        max_line_bytes: usize,
        stdin_fd: ?std.posix.fd_t,
        stop: ?*const stdio_rpc.StopWakeup,
    ) !void {
        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(self.allocator);

        while (!self.should_exit and !self.writer.hasFailed()) {
            if (stop) |st| {
                if (st.isStopped()) break;
            }
            const res = try stdio_rpc.readLineBoundedInterruptible(self.allocator, reader, &line_buf, max_line_bytes, stdin_fd, stop);
            switch (res) {
                .eof => break,
                .too_long => {
                    self.writer.writeLineBestEffort("{\"type\":\"error\",\"message\":\"request line exceeds maximum length\"}");
                },
                .line => |line| {
                    try self.handleLine(line);
                },
            }
        }
    }
};

pub fn cmdRpc(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
) !u8 {
    signal_guard.ignoreSigPipe();

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var writer = stdio_rpc.LockedLineWriter{ .io = io, .out_file = Io.File.stdout() };
    var engine = try RpcEngine.init(allocator, io, home, environ_map, &writer);
    defer engine.deinit();

    var stop_wakeup = stdio_rpc.StopWakeup.init();
    defer stop_wakeup.deinit();

    const StopBridge = struct {
        engine: *RpcEngine,
        wakeup: *stdio_rpc.StopWakeup,

        fn onSignal(ctx: *anyopaque, _: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.engine.cancelAll();
            self.wakeup.trigger();
        }
    };
    var bridge = StopBridge{ .engine = &engine, .wakeup = &stop_wakeup };
    var sig_guard = signal_guard.SignalGuard.init(.{
        .stop_flag = &stop_wakeup.stop_flag,
        .on_signal = .{
            .ctx = @ptrCast(&bridge),
            .func = StopBridge.onSignal,
        },
    });
    sig_guard.install();
    defer sig_guard.deinit();

    var in_buf: [8192]u8 = undefined;
    const stdin_file = Io.File.stdin();
    var stdin_r = stdin_file.readerStreaming(io, &in_buf);
    const stdin_fd: ?std.posix.fd_t = if (comptime stdio_rpc.is_posix_stdio) stdin_file.handle else null;
    try engine.serveReaderInterruptible(&stdin_r.interface, stdio_rpc.MAX_LINE_BYTES, stdin_fd, &stop_wakeup);
    const sig = sig_guard.triggeredSignal();
    return if (sig != 0) signal_guard.signalExitCode(sig) else 0;
}

test {
    _ = stdio_rpc;
}

test "rpc engine ping, create, status, error handling, and shutdown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-rpc-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    var writer = stdio_rpc.LockedLineWriter{ .io = io, .mem_buf = &out_buf, .mem_alloc = gpa };

    var eng = try RpcEngine.init(gpa, io, home, null, &writer);
    defer eng.deinit();

    try eng.handleLine("{\"id\":1,\"op\":\"ping\"}");
    try eng.handleLine("{\"id\":2,\"op\":\"create\",\"model\":\"gpt-6-astra\"}");
    try eng.handleLine("{\"id\":3,\"op\":\"unknown\"}");
    try eng.handleLine("{\"id\":4,\"op\":\"shutdown\"}");

    try std.testing.expect(eng.should_exit);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "\"pong\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "\"session_id\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "\"error\":\"unknown op\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "\"shutting_down\":true") != null);
}

test "rpc serveReader rejects oversized lines cleanly and keeps framing intact" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-rpc-oversized-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    var writer = stdio_rpc.LockedLineWriter{ .io = io, .mem_buf = &out_buf, .mem_alloc = gpa };

    var eng = try RpcEngine.init(gpa, io, home, null, &writer);
    defer eng.deinit();

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(gpa);
    try input.appendSlice(gpa, "{\"id\":1,\"op\":\"ping\"}\n");
    try input.appendSlice(gpa, "{\"id\":99,\"op\":\"ping\",\"pad\":\"");
    try input.appendNTimes(gpa, 'X', 256);
    try input.appendSlice(gpa, "\"}\n");
    try input.appendSlice(gpa, "{\"id\":2,\"op\":\"ping\"}\n");
    try input.appendSlice(gpa, "{\"id\":3,\"op\":\"shutdown\"}\n");

    var reader = Io.Reader.fixed(input.items);
    try eng.serveReader(&reader, 64);

    try std.testing.expect(eng.should_exit);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out_buf.items, "\n"), '\n');

    const l0 = it.next().?;
    try std.testing.expect(std.mem.indexOf(u8, l0, "\"id\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, l0, "\"pong\":true") != null);

    const l1 = it.next().?;
    try std.testing.expectEqualStrings("{\"type\":\"error\",\"message\":\"request line exceeds maximum length\"}", l1);

    const l2 = it.next().?;
    try std.testing.expect(std.mem.indexOf(u8, l2, "\"id\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, l2, "\"pong\":true") != null);

    const l3 = it.next().?;
    try std.testing.expect(std.mem.indexOf(u8, l3, "\"id\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, l3, "\"shutting_down\":true") != null);
    try std.testing.expect(it.next() == null);
}

fn testRpcReadHttpRequest(allocator: Allocator, io: Io, conn: Io.net.Stream) ![]u8 {
    var rbuf: [8192]u8 = undefined;
    var sr = conn.reader(io, &rbuf);
    const r = &sr.interface;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var hp: std.http.HeadParser = .{};
    while (hp.state != .finished) {
        const avail = try r.peekGreedy(1);
        const consumed = hp.feed(avail);
        try out.appendSlice(allocator, avail[0..consumed]);
        r.toss(consumed);
    }

    const head = std.http.Server.Request.Head.parse(out.items) catch return out.toOwnedSlice(allocator);
    if (head.content_length) |cl| {
        var rem: u64 = cl;
        while (rem > 0) {
            const avail = r.peekGreedy(1) catch break;
            const take: usize = @intCast(@min(@as(u64, avail.len), rem));
            try out.appendSlice(allocator, avail[0..take]);
            r.toss(take);
            rem -= take;
        }
    }
    return out.toOwnedSlice(allocator);
}

test "rpc configure op (idle success + running rejection) and per-turn submit overrides" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-rpc-cfg-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    // Local mock OpenAI Responses HTTP server capturing the wire request body.
    const mock_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var mock_listener = try mock_addr.listen(io, .{ .reuse_address = true });
    defer mock_listener.deinit(io);
    const mock_port = mock_listener.socket.address.getPort();

    var captured_req: []u8 = &.{};
    defer if (captured_req.len > 0) gpa.free(captured_req);

    const MockSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        captured: *[]u8,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            ctx.captured.* = try testRpcReadHttpRequest(ctx.alloc, ctx.io, conn);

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
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"RPC OK\"}\n\n",
                "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"RPC OK\"}]}}\n\n",
                "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"model\":\"gpt-6-rpc-override\",\"output\":[],\"usage\":{\"input_tokens\":40,\"output_tokens\":4}}}\n\n",
            };
            for (chunks) |ch| {
                try w.print("{x}\r\n{s}\r\n", .{ ch.len, ch });
                try w.flush();
            }
            try w.writeAll("0\r\n\r\n");
            try w.flush();
        }
    };

    var mock_ctx = MockSrv{
        .srv = &mock_listener,
        .io = io,
        .alloc = gpa,
        .captured = &captured_req,
    };
    var mock_future = try io.concurrent(MockSrv.run, .{&mock_ctx});

    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    var writer = stdio_rpc.LockedLineWriter{ .io = io, .mem_buf = &out_buf, .mem_alloc = gpa };

    var eng = try RpcEngine.init(gpa, io, home, null, &writer);
    defer eng.deinit();

    // 1. Create session pointed at mock server
    const create_cmd = try std.fmt.allocPrint(
        gpa,
        "{{\"id\":1,\"op\":\"create\",\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"model\":\"gpt-6-init\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"auth\":\"none\"}}",
        .{ home, mock_port },
    );
    defer gpa.free(create_cmd);
    try eng.handleLine(create_cmd);

    // Extract session_id from line 1
    const first_nl = std.mem.indexOfScalar(u8, out_buf.items, '\n').?;
    var c_parsed = try json_util.parse(gpa, out_buf.items[0..first_nl]);
    defer c_parsed.deinit();
    const sid = try gpa.dupe(u8, json_util.getString(c_parsed.value, "session_id").?);
    defer gpa.free(sid);
    const sdir = try gpa.dupe(u8, json_util.getString(c_parsed.value, "path").?);
    defer gpa.free(sdir);

    // 2. Configure while idle -> {"id":2,"ok":true,"data":{"configured":true}}
    out_buf.clearRetainingCapacity();
    const cfg_cmd = try std.fmt.allocPrint(
        gpa,
        "{{\"id\":2,\"op\":\"configure\",\"session_id\":\"{s}\",\"model\":\"gpt-6-configured\",\"effort\":\"medium\",\"speed\":\"fast\",\"service_tier\":\"flex\",\"shell_mode\":\"persistent\",\"ws_mode\":\"off\",\"persist_mode\":\"fast\",\"parallel_tools\":5,\"workdir\":\"/ignored\"}}",
        .{sid},
    );
    defer gpa.free(cfg_cmd);
    try eng.handleLine(cfg_cmd);

    var cfg_resp = try json_util.parse(gpa, std.mem.trim(u8, out_buf.items, " \t\r\n"));
    defer cfg_resp.deinit();
    try std.testing.expectEqual(@as(i64, 2), json_util.getInt(cfg_resp.value, "id").?);
    try std.testing.expectEqual(true, json_util.getBool(cfg_resp.value, "ok").?);
    const data_obj = cfg_resp.value.object.get("data").?;
    try std.testing.expectEqual(true, json_util.getBool(data_obj, "configured").?);

    // Verify persisted config.json on disk
    const cfg_path = try std.fmt.allocPrint(gpa, "{s}/config.json", .{sdir});
    defer gpa.free(cfg_path);
    const cfg_raw = try store.readFileAllocAuto(gpa, io, cfg_path, 1024 * 1024);
    defer gpa.free(cfg_raw);
    var disk_cfg = try json_util.parse(gpa, cfg_raw);
    defer disk_cfg.deinit();
    try std.testing.expectEqualStrings("gpt-6-configured", json_util.getString(disk_cfg.value, "model").?);
    try std.testing.expectEqualStrings("medium", json_util.getString(disk_cfg.value, "reasoning_effort").?);
    try std.testing.expectEqualStrings("fast", json_util.getString(disk_cfg.value, "speed").?);
    try std.testing.expectEqualStrings("flex", json_util.getString(disk_cfg.value, "service_tier").?);
    try std.testing.expectEqualStrings("persistent", json_util.getString(disk_cfg.value, "shell_mode").?);
    try std.testing.expectEqualStrings("off", json_util.getString(disk_cfg.value, "ws_mode").?);
    try std.testing.expectEqualStrings("fast", json_util.getString(disk_cfg.value, "persist_mode").?);
    try std.testing.expectEqual(@as(i64, 5), json_util.getInt(disk_cfg.value, "parallel_tools").?);
    try std.testing.expectEqualStrings(home, json_util.getString(disk_cfg.value, "workdir").?);

    // 3. Configure while running -> rejected with ok:false error
    {
        const sess = eng.sessions.get(sid).?;
        sess.running.store(true, .seq_cst);
        defer sess.running.store(false, .seq_cst);

        out_buf.clearRetainingCapacity();
        const blocked_cmd = try std.fmt.allocPrint(
            gpa,
            "{{\"id\":3,\"op\":\"configure\",\"session_id\":\"{s}\",\"model\":\"blocked\"}}",
            .{sid},
        );
        defer gpa.free(blocked_cmd);
        try eng.handleLine(blocked_cmd);

        var err_resp = try json_util.parse(gpa, std.mem.trim(u8, out_buf.items, " \t\r\n"));
        defer err_resp.deinit();
        try std.testing.expectEqual(false, json_util.getBool(err_resp.value, "ok").?);
        try std.testing.expect(json_util.getString(err_resp.value, "error") != null);
    }

    // 4. Submit with per-turn overrides -> verify wire request reflects overrides
    out_buf.clearRetainingCapacity();
    const submit_cmd = try std.fmt.allocPrint(
        gpa,
        "{{\"id\":4,\"op\":\"submit\",\"session_id\":\"{s}\",\"text\":\"Hello RPC\",\"model\":\"gpt-6-rpc-override\",\"effort\":\"low\",\"speed\":\"ultrafast\",\"service_tier\":\"priority\",\"shell_mode\":\"fast\",\"ws_mode\":\"off\",\"persist_mode\":\"fast\",\"parallel_tools\":2}}",
        .{sid},
    );
    defer gpa.free(submit_cmd);
    try eng.handleLine(submit_cmd);

    // Join worker thread via session before reading output buffer
    const sess = eng.sessions.get(sid).?;
    if (sess.worker) |w| {
        w.join();
        sess.worker = null;
    }

    try mock_future.await(io);
    try std.testing.expect(std.mem.indexOf(u8, captured_req, "\"model\":\"gpt-6-rpc-override\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured_req, "\"effort\":\"low\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, captured_req, "\"service_tier\":\"priority\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "\"summary\":\"RPC OK\"") != null);
}

test "rpc: opStatus reports running while active, idle steer fails closed, and worker OOM fallback preserves id" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-rpc-hardening-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    var writer = stdio_rpc.LockedLineWriter{ .io = io, .mem_buf = &out_buf, .mem_alloc = gpa };

    var eng = try RpcEngine.init(gpa, io, home, null, &writer);
    defer eng.deinit();

    try eng.handleLine("{\"id\":1,\"op\":\"create\",\"model\":\"gpt-6-astra\"}");
    var c_resp = try json_util.parse(gpa, std.mem.trim(u8, out_buf.items, " \t\r\n"));
    defer c_resp.deinit();
    const sid = json_util.getString(c_resp.value, "session_id").?;

    // 1. Steer while idle -> ok:false
    out_buf.clearRetainingCapacity();
    const steer_cmd = try std.fmt.allocPrint(gpa, "{{\"id\":2,\"op\":\"steer\",\"session_id\":\"{s}\",\"text\":\"nope\"}}", .{sid});
    defer gpa.free(steer_cmd);
    try eng.handleLine(steer_cmd);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "not running") != null);

    // 2. Status while running reports status:"running" even if last_status was idle
    const sess = eng.sessions.get(sid).?;
    sess.running.store(true, .seq_cst);
    defer sess.running.store(false, .seq_cst);
    out_buf.clearRetainingCapacity();
    const st_cmd = try std.fmt.allocPrint(gpa, "{{\"id\":3,\"op\":\"status\",\"session_id\":\"{s}\"}}", .{sid});
    defer gpa.free(st_cmd);
    try eng.handleLine(st_cmd);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "\"running\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.items, "\"status\":\"running\"") != null);

    // 3. Worker completion OOM fails cleanly to stack fallback preserving raw id
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, RpcEngine.buildWorkerCompletionJson(failing.allocator(), "77", sid, null, error.Unexpected));
    out_buf.clearRetainingCapacity();
    RpcEngine.emitWorkerOomFallback(&writer, "77");
    try std.testing.expectEqualStrings("{\"id\":77,\"ok\":false,\"error\":\"out_of_memory\"}\n", out_buf.items);
}
