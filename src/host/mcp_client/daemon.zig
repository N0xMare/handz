const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const native = @import("native");
const config = @import("config.zig");
const mux_mod = @import("mux.zig");
const http_server = @import("../http_server.zig");
const signal_guard = @import("../signal_guard.zig");
const stdio_rpc = @import("../stdio_rpc.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const Value = config.Value;
const store = native.store;
const ServerSpec = config.ServerSpec;
const DaemonMux = mux_mod.DaemonMux;

/// Computes a stable short Unix socket path under `<home>/mcp/<name>-<sig12>.sock`,
/// falling back to `/tmp/hz-mcp-<sig12>.sock` (with uid isolation if room) when > 96 bytes
/// or if `<home>/mcp` cannot be created.
pub fn socketPath(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    name: []const u8,
    spec: *const ServerSpec,
    environ_map: ?*const std.process.Environ.Map,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var sig_obj: json_util.ObjectMap = .empty;
    if (spec.command) |c| {
        try json_util.putString(aa, &sig_obj, "command", c);
    } else {
        try json_util.putValue(aa, &sig_obj, "command", .null);
    }

    var args_arr = json_util.Array.init(aa);
    for (spec.args) |a| {
        try args_arr.append(.{ .string = try aa.dupe(u8, a) });
    }
    try json_util.putValue(aa, &sig_obj, "args", .{ .array = args_arr });

    if (spec.cwd) |c| {
        try json_util.putString(aa, &sig_obj, "cwd", c);
    } else {
        try json_util.putValue(aa, &sig_obj, "cwd", .null);
    }

    var env_obj: json_util.ObjectMap = .empty;
    for (spec.env) |kv| {
        const expanded = try config.expandEnvVars(aa, kv.value, environ_map);
        try json_util.putString(aa, &env_obj, kv.key, expanded);
    }
    try json_util.putValue(aa, &sig_obj, "env", .{ .object = env_obj });

    if (spec.url) |u| {
        try json_util.putString(aa, &sig_obj, "url", u);
        if (spec.headers.len > 0) {
            var hdrs_obj: json_util.ObjectMap = .empty;
            for (spec.headers) |kv| {
                const expanded = try config.expandEnvVars(aa, kv.value, environ_map);
                try json_util.putString(aa, &hdrs_obj, kv.key, expanded);
            }
            try json_util.putValue(aa, &sig_obj, "headers", .{ .object = hdrs_obj });
        }
    }

    const canonical = try json_util.stringifySorted(aa, Value{ .object = sig_obj });
    const digest = json_util.sha256Hex(canonical);
    const sig12 = digest[0..12];

    const mcp_dir = try std.fmt.allocPrint(allocator, "{s}/mcp", .{std.mem.trimEnd(u8, home, "/")});
    defer allocator.free(mcp_dir);

    var short_buf: [20]u8 = undefined;
    const short_len = @min(name.len, short_buf.len);
    for (name[0..short_len], 0..) |c, idx| {
        short_buf[idx] = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-') c else '_';
    }
    const short = short_buf[0..short_len];

    const candidate = try std.fmt.allocPrint(allocator, "{s}/{s}-{s}.sock", .{ mcp_dir, short, sig12 });
    if (candidate.len <= 96) {
        if (store.ensureDir(io, mcp_dir)) |_| {
            if (builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
                Io.Dir.cwd().setFilePermissions(io, mcp_dir, Io.File.Permissions.fromMode(0o700), .{}) catch |err| {
                    var wbuf: [256]u8 = undefined;
                    if (std.fmt.bufPrint(&wbuf, "hz mcp: warning: failed to chmod 0700 '{s}' ({s})\n", .{ mcp_dir, @errorName(err) })) |msg| {
                        config.writeStderr(io, msg);
                    } else |_| {}
                };
            }
            return candidate;
        } else |err| {
            var wbuf: [256]u8 = undefined;
            if (std.fmt.bufPrint(&wbuf, "hz mcp: warning: failed to create '{s}' ({s}); falling back to /tmp\n", .{ mcp_dir, @errorName(err) })) |msg| {
                config.writeStderr(io, msg);
            } else |_| {}
        }
    }
    allocator.free(candidate);

    const uid = config.getUid();
    const with_uid = try std.fmt.allocPrint(allocator, "/tmp/hz-mcp-{d}-{s}.sock", .{ uid, sig12 });
    if (with_uid.len <= 96) return with_uid;
    allocator.free(with_uid);
    return std.fmt.allocPrint(allocator, "/tmp/hz-mcp-{s}.sock", .{sig12});
}

/// Sends one JSONL request to a persistent AF_UNIX daemon and reads its JSONL reply.
pub fn sockCall(
    allocator: Allocator,
    io: Io,
    sock_path: []const u8,
    payload_json: []const u8,
    timeout_ms: u32,
    err_detail: ?*?[]u8,
) !std.json.Parsed(Value) {
    const ua = try Io.net.UnixAddress.init(sock_path);
    const stream = try ua.connect(io);
    defer stream.close(io);

    var deadline_io: native.net_util.DeadlineIo = undefined;
    const conn_io: Io = if (timeout_ms > 0) blk: {
        deadline_io = native.net_util.DeadlineIo.init(io, timeout_ms);
        break :blk deadline_io.io();
    } else io;

    {
        var wbuf: [4096]u8 = undefined;
        var sw = stream.writer(conn_io, &wbuf);
        try sw.interface.writeAll(payload_json);
        try sw.interface.writeByte('\n');
        try sw.interface.flush();
        // Best-effort half-close so peer sees request EOF; ignore if already closed.
        stream.shutdown(io, .send) catch {};
    }

    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(conn_io, &rbuf);
    const r = &sr.interface;

    var resp_buf: std.ArrayList(u8) = .empty;
    defer resp_buf.deinit(allocator);
    while (true) {
        const avail = r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return sr.err orelse error.ReadFailed,
        };
        if (resp_buf.items.len + avail.len > config.MAX_SOCKET_RESP_BYTES) return error.StreamTooLong;
        try resp_buf.appendSlice(allocator, avail);
        r.toss(avail.len);
    }

    const trimmed = std.mem.trim(u8, resp_buf.items, " \t\r\n");
    if (trimmed.len == 0) {
        if (err_detail) |ed| ed.* = allocator.dupe(u8, "the persistent MCP proxy closed without answering") catch null;
        return error.McpProtocolError;
    }

    var parsed = json_util.parse(allocator, trimmed) catch {
        if (err_detail) |ed| ed.* = allocator.dupe(u8, "invalid JSON response from persistent MCP proxy") catch null;
        return error.McpProtocolError;
    };
    errdefer parsed.deinit();

    if (json_util.getString(parsed.value, "error")) |emsg| {
        if (emsg.len > 0) {
            if (err_detail) |ed| ed.* = allocator.dupe(u8, emsg) catch null;
            return error.McpServerError;
        }
    }
    return parsed;
}

const DaemonWorkerSlot = struct {
    thread: ?std.Thread = null,
    finished: std.atomic.Value(bool) = .init(false),
    conn: Io.net.Stream = undefined,
    state: *DaemonServeState = undefined,
    slot_idx: usize = 0,
};

const DaemonServeState = struct {
    allocator: Allocator,
    io: Io,
    mux: *DaemonMux,
    stop_requested: std.atomic.Value(bool) = .init(false),
    worker_mutex: Io.Mutex = .init,
    worker_cond: Io.Condition = .init,
    workers: [config.MAX_CONCURRENT_CLIENTS]DaemonWorkerSlot = @splat(.{}),
    active_workers: usize = 0,

    fn reapFinished(self: *DaemonServeState, last_active: *Io.Timestamp) void {
        for (&self.workers) |*slot| {
            if (slot.thread != null and slot.finished.load(.acquire)) {
                slot.thread.?.join();
                slot.thread = null;
                slot.finished.store(false, .monotonic);
                std.debug.assert(self.active_workers > 0);
                self.active_workers -= 1;
                last_active.* = Io.Clock.awake.now(self.io);
            }
        }
    }

    fn joinAll(self: *DaemonServeState) void {
        for (&self.workers) |*slot| {
            if (slot.thread) |th| {
                th.join();
                slot.thread = null;
                slot.finished.store(false, .monotonic);
            }
        }
        self.active_workers = 0;
    }
};

fn daemonWorkerMain(slot: *DaemonWorkerSlot) void {
    const state = slot.state;
    const conn = slot.conn;
    const should_stop = handleDaemonConnection(state.allocator, state.io, conn, state.mux);
    // Close client socket FIRST so `sockCall` observes clean EOF before daemon shutdown proceeds.
    conn.close(state.io);
    if (should_stop) {
        state.stop_requested.store(true, .seq_cst);
    }
    slot.finished.store(true, .release);
    state.worker_mutex.lockUncancelable(state.io);
    state.worker_cond.broadcast(state.io);
    state.worker_mutex.unlock(state.io);
}

const is_posix_daemon = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

fn setFdNonBlocking(fd: std.posix.fd_t, nonblock: bool) bool {
    if (comptime !is_posix_daemon) return false;
    const zero_arg: if (builtin.link_libc) c_int else usize = 0;
    const get_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, zero_arg);
    if (std.posix.errno(get_rc) != .SUCCESS) return false;
    const cur_u32: u32 = @intCast(get_rc);
    var flags: std.posix.O = @bitCast(cur_u32);
    flags.NONBLOCK = nonblock;
    const new_u32: u32 = @bitCast(flags);
    const set_arg: if (builtin.link_libc) c_int else usize = if (builtin.link_libc) @bitCast(new_u32) else new_u32;
    return std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFL, set_arg)) == .SUCCESS;
}

fn acceptNonBlockingUnix(listen_fd: std.posix.fd_t) !?Io.net.Stream {
    if (comptime !is_posix_daemon) return null;
    while (true) {
        const rc = std.posix.system.accept(listen_fd, null, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const fd: std.posix.fd_t = @intCast(rc);
                native.exec.process.setCloexec(fd);
                // macOS inherits O_NONBLOCK from the listening socket; restore blocking
                // mode on accepted client streams so Zig's `Io.net.Stream` I/O never hits EAGAIN.
                _ = setFdNonBlocking(fd, false);
                return .{ .socket = .{ .handle = fd, .address = undefined } };
            },
            .INTR => continue,
            .AGAIN, .CONNABORTED => return null,
            else => return error.AcceptFailed,
        }
    }
}

fn tryAcquireExclusiveLockFile(io: Io, lock_path: []const u8) !?Io.File {
    if (std.fs.path.dirname(lock_path)) |parent| {
        if (parent.len > 0) try store.ensureDir(io, parent);
    }
    const f = try store.createFileAuto(io, lock_path, .{
        .truncate = false,
        .read = true,
        .permissions = Io.File.Permissions.fromMode(0o600),
    });
    errdefer f.close(io);
    const locked = try f.tryLock(io, .exclusive);
    if (!locked) {
        f.close(io);
        return null;
    }
    return f;
}

fn isDaemonLockHeld(io: Io, lock_path: []const u8) bool {
    const f_opt = tryAcquireExclusiveLockFile(io, lock_path) catch return false;
    if (f_opt) |f| {
        f.unlock(io);
        f.close(io);
        return false;
    }
    return true;
}

fn unlinkSocketIfSameIdentity(io: Io, sock_path: []const u8, expected_id: ?http_server.SocketIdentity) void {
    const want = expected_id orelse return;
    const cur = http_server.statPathIdentity(io, sock_path) orelse return;
    if (!cur.eql(want)) return;
    store.deleteFileAuto(io, sock_path);
}

/// Runs a persistent multiplexed `AF_UNIX` daemon (`0600`) keeping one MCP server
/// (stdio OR Streamable HTTP) warm across concurrent client calls until idle for
/// `idle_ms` milliseconds (default 300s) or until `{"op":"stop"}` / `SIGINT` / `SIGTERM` is received.
pub fn serveDaemon(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    name: []const u8,
    spec: *const ServerSpec,
    environ_map: ?*const std.process.Environ.Map,
    idle_ms: u32,
) !u8 {
    // Ignore SIGPIPE via an exec-safe caught no-op handler so client disconnects / child exits
    // never kill the daemon while spawned stdio MCP servers still start with SIG_DFL.
    signal_guard.ignoreSigPipeExecSafe();

    const sock_path = try socketPath(allocator, io, home, name, spec, environ_map);
    defer allocator.free(sock_path);

    // Hold a lifetime non-blocking exclusive lockfile so concurrent daemon startups
    // can never race past the ping check and unlink a live daemon's socket.
    // Fail closed on any acquisition error (PermissionDenied, AccessDenied, InputOutput, etc.);
    // only ordinary WouldBlock contention (`null`) indicates another daemon already holds the lock.
    const daemon_lock_path = try std.fmt.allocPrint(allocator, "{s}.daemon.lock", .{sock_path});
    defer allocator.free(daemon_lock_path);

    var daemon_lock = (tryAcquireExclusiveLockFile(io, daemon_lock_path) catch |err| {
        var wbuf: [256]u8 = undefined;
        if (std.fmt.bufPrint(&wbuf, "hz mcp: error: failed to acquire daemon lifetime lock '{s}' ({s})\n", .{ daemon_lock_path, @errorName(err) })) |msg| {
            config.writeStderr(io, msg);
        } else |_| {}
        return err;
    }) orelse return 0;
    defer {
        daemon_lock.unlock(io);
        daemon_lock.close(io);
    }

    // If another daemon is already serving this socket, exit cleanly.
    if (sockCall(allocator, io, sock_path, "{\"op\":\"ping\"}", 1_000, null)) |p_val| {
        var p = p_val;
        p.deinit();
        return 0;
    } else |_| {
        // Expected when no existing daemon is listening on `sock_path`.
    }

    const mux = try DaemonMux.create(allocator, io, name, spec, environ_map, config.DEFAULT_TIMEOUT_MS, null);
    defer mux.destroy();

    var server = try http_server.bindUnixSocket0600(io, sock_path, 64);
    const bound_id = http_server.statPathIdentity(io, sock_path);
    const nonblock_listener = setFdNonBlocking(server.socket.handle, true);

    var server_open = true;
    defer if (server_open) {
        server.deinit(io);
        unlinkSocketIfSameIdentity(io, sock_path, bound_id);
    };

    var state = DaemonServeState{
        .allocator = allocator,
        .io = io,
        .mux = mux,
    };
    defer {
        // Close listener & unlink socket (only if identity still matches) first so no new clients
        // connect during shutdown, wake blocked workers via `beginShutdown`, then join all workers
        // BEFORE `mux.destroy()` runs.
        if (server_open) {
            server.deinit(io);
            unlinkSocketIfSameIdentity(io, sock_path, bound_id);
            server_open = false;
        }
        mux.beginShutdown();
        state.joinAll();
    }

    var stop_wakeup = stdio_rpc.StopWakeup.init();
    defer stop_wakeup.deinit();

    const StopBridge = struct {
        state: *DaemonServeState,
        wakeup: *stdio_rpc.StopWakeup,

        fn onSignal(ctx: *anyopaque, _: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.state.stop_requested.store(true, .seq_cst);
            self.wakeup.trigger();
            self.state.worker_mutex.lockUncancelable(self.state.io);
            self.state.worker_cond.broadcast(self.state.io);
            self.state.worker_mutex.unlock(self.state.io);
        }
    };
    var stop_bridge = StopBridge{ .state = &state, .wakeup = &stop_wakeup };
    var sig_guard = signal_guard.SignalGuard.init(.{
        .stop_flag = &state.stop_requested,
        .on_signal = .{
            .ctx = @ptrCast(&stop_bridge),
            .func = StopBridge.onSignal,
        },
    });
    sig_guard.install();
    defer sig_guard.deinit();

    const idle_ns: i96 = @as(i96, @max(@as(u32, 50), idle_ms)) * std.time.ns_per_ms;
    var last_active = Io.Clock.awake.now(io);

    while (true) {
        state.reapFinished(&last_active);

        if (state.stop_requested.load(.seq_cst) or stop_wakeup.isStopped()) break;
        if (mux.isDead()) break;

        const elapsed_ns = last_active.untilNow(io, .awake).nanoseconds;
        if (state.active_workers == 0 and elapsed_ns >= idle_ns) break;

        // If at concurrency cap, wait briefly for a worker slot to free up before accepting more.
        if (state.active_workers >= config.MAX_CONCURRENT_CLIENTS) {
            state.worker_mutex.lockUncancelable(io);
            // Periodic timeout wakes accept loop to re-check worker completion & stop_requested.
            state.worker_cond.waitTimeout(io, &state.worker_mutex, .{
                .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake },
            }) catch {};
            state.worker_mutex.unlock(io);
            continue;
        }

        const remaining_ms: i64 = if (state.active_workers > 0)
            20
        else
            @intCast(@divTrunc(@max(@as(i96, 0), idle_ns - elapsed_ns), std.time.ns_per_ms));
        const max_poll_ms: i64 = if (state.active_workers > 0) 20 else 250;
        const poll_ms: i32 = @intCast(@max(@as(i64, 5), @min(remaining_ms, max_poll_ms)));

        var fds: [2]std.posix.pollfd = undefined;
        var nfds: usize = 1;
        fds[0] = .{
            .fd = server.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        };
        if (comptime is_posix_daemon) {
            if (stop_wakeup.pipe_fds[0] >= 0) {
                fds[1] = .{
                    .fd = stop_wakeup.pipe_fds[0],
                    .events = std.posix.POLL.IN,
                    .revents = 0,
                };
                nfds = 2;
            }
        }

        const ready = std.posix.poll(fds[0..nfds], poll_ms) catch continue;
        if (ready == 0) continue;
        if ((fds[0].revents & (std.posix.POLL.NVAL | std.posix.POLL.ERR)) != 0) break;
        if (nfds == 2 and (fds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
            break;
        }
        if ((fds[0].revents & std.posix.POLL.IN) == 0) continue;

        const conn: Io.net.Stream = if (nonblock_listener)
            (acceptNonBlockingUnix(server.socket.handle) catch continue) orelse continue
        else
            server.accept(io) catch continue;
        last_active = Io.Clock.awake.now(io);

        var free_slot: ?usize = null;
        for (&state.workers, 0..) |*slot, idx| {
            if (slot.thread == null) {
                free_slot = idx;
                break;
            }
        }
        const slot_idx = free_slot orelse {
            conn.close(io);
            continue;
        };

        const slot = &state.workers[slot_idx];
        slot.finished.store(false, .monotonic);
        slot.conn = conn;
        slot.state = &state;
        slot.slot_idx = slot_idx;

        const th = std.Thread.spawn(.{}, daemonWorkerMain, .{slot}) catch {
            conn.close(io);
            continue;
        };
        slot.thread = th;
        state.active_workers += 1;
    }

    return 0;
}

fn handleDaemonConnection(allocator: Allocator, io: Io, conn: Io.net.Stream, mux: *DaemonMux) bool {
    var read_dl = native.net_util.DeadlineIo.init(io, config.DEFAULT_TIMEOUT_MS);
    var rbuf: [8192]u8 = undefined;
    var sr = conn.reader(read_dl.io(), &rbuf);
    const r = &sr.interface;

    // Immediately abort on oversized AF_UNIX requests rather than draining to '\n'.
    var req_buf: std.ArrayList(u8) = .empty;
    defer req_buf.deinit(allocator);
    while (true) {
        const avail = r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return false,
        };
        if (std.mem.indexOfScalar(u8, avail, '\n')) |nl| {
            if (req_buf.items.len + nl > config.MAX_LINE_BYTES) {
                writeSocketLine(io, conn, "{\"error\":\"request too large\"}");
                return false;
            }
            req_buf.appendSlice(allocator, avail[0..nl]) catch return false;
            r.toss(nl + 1);
            break;
        }
        if (req_buf.items.len + avail.len > config.MAX_LINE_BYTES) {
            writeSocketLine(io, conn, "{\"error\":\"request too large\"}");
            return false;
        }
        req_buf.appendSlice(allocator, avail) catch return false;
        r.toss(avail.len);
    }

    const trimmed = std.mem.trim(u8, req_buf.items, " \t\r\n");
    if (trimmed.len == 0) return false;
    var parsed = json_util.parse(allocator, trimmed) catch {
        writeSocketLine(io, conn, "{\"error\":\"invalid JSON request\"}");
        return false;
    };
    defer parsed.deinit();

    const req_timeout_ms = config.parseJsonTimeoutMs(parsed.value, config.DEFAULT_TIMEOUT_MS);

    const op = json_util.getString(parsed.value, "op") orelse "";
    if (std.mem.eql(u8, op, "ping")) {
        if (mux.isDead()) {
            writeSocketLine(io, conn, "{\"error\":\"upstream MCP server exited\"}");
        } else {
            writeSocketLine(io, conn, "{\"ok\":true}");
        }
        return false;
    }
    if (std.mem.eql(u8, op, "stop")) {
        writeSocketLine(io, conn, "{\"ok\":true}");
        return true;
    }
    if (std.mem.eql(u8, op, "tools")) {
        var err_detail: ?[]u8 = null;
        defer if (err_detail) |d| allocator.free(d);

        var tools = mux.listTools(allocator, req_timeout_ms, &err_detail) catch |err| {
            const owned = encodeDaemonError(allocator, err_detail orelse @errorName(err)) catch null;
            defer if (owned) |o| allocator.free(o);
            writeSocketLine(io, conn, owned orelse "{\"error\":\"tools failed\"}");
            return false;
        };
        defer tools.deinit();

        const reply = encodeWrappedField(allocator, "tools", tools.value) catch {
            writeSocketLine(io, conn, "{\"error\":\"out of memory\"}");
            return false;
        };
        defer allocator.free(reply);
        writeSocketLine(io, conn, reply);
        return false;
    }
    if (std.mem.eql(u8, op, "call")) {
        const tool_name = json_util.getString(parsed.value, "tool") orelse "";
        if (tool_name.len == 0) {
            writeSocketLine(io, conn, "{\"error\":\"missing tool name\"}");
            return false;
        }
        const args_val = config.extractToolArgs(parsed.value) orelse {
            writeSocketLine(io, conn, "{\"error\":\"arguments must be a JSON object\"}");
            return false;
        };

        var err_detail: ?[]u8 = null;
        defer if (err_detail) |d| allocator.free(d);

        var res = mux.callTool(allocator, tool_name, args_val, req_timeout_ms, &err_detail) catch |err| {
            const owned = encodeDaemonError(allocator, err_detail orelse @errorName(err)) catch null;
            defer if (owned) |o| allocator.free(o);
            writeSocketLine(io, conn, owned orelse "{\"error\":\"call failed\"}");
            return false;
        };
        defer res.deinit();

        const reply = encodeWrappedField(allocator, "result", res.value) catch {
            writeSocketLine(io, conn, "{\"error\":\"out of memory\"}");
            return false;
        };
        defer allocator.free(reply);
        writeSocketLine(io, conn, reply);
        return false;
    }

    const owned = encodeDaemonError(allocator, "unknown op") catch null;
    defer if (owned) |o| allocator.free(o);
    writeSocketLine(io, conn, owned orelse "{\"error\":\"unknown op\"}");
    return false;
}

fn writeSocketLine(io: Io, conn: Io.net.Stream, line: []const u8) void {
    var write_dl = native.net_util.DeadlineIo.init(io, config.DEFAULT_TIMEOUT_MS);
    var wbuf: [4096]u8 = undefined;
    var sw = conn.writer(write_dl.io(), &wbuf);
    sw.interface.writeAll(line) catch return;
    http_server.writeBestEffort(&sw.interface, "\n");
}

pub fn encodeDaemonError(allocator: Allocator, msg: []const u8) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("{\"error\":");
    try std.json.Stringify.value(msg, .{}, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn encodeWrappedField(allocator: Allocator, field: []const u8, val: Value) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeByte('{');
    try std.json.Stringify.value(field, .{}, &out.writer);
    try out.writer.writeByte(':');
    try std.json.Stringify.value(val, .{}, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

/// Sends a `tools/call` request to a persistent AF_UNIX daemon socket and returns the unwrapped `"result"` object.
pub fn sockCallTool(
    allocator: Allocator,
    io: Io,
    sock_path: []const u8,
    tool_name: []const u8,
    arguments: Value,
    timeout_ms: u32,
    err_detail: ?*?[]u8,
) !std.json.Parsed(Value) {
    var payload_buf: Io.Writer.Allocating = .init(allocator);
    defer payload_buf.deinit();
    try payload_buf.writer.writeAll("{\"op\":\"call\",\"tool\":");
    try std.json.Stringify.value(tool_name, .{}, &payload_buf.writer);
    try payload_buf.writer.writeAll(",\"arguments\":");
    try std.json.Stringify.value(arguments, .{}, &payload_buf.writer);
    try payload_buf.writer.writeAll(",\"timeout\":");
    try json_util.writeCompactFloat(&payload_buf.writer, @as(f64, @floatFromInt(timeout_ms)) / 1000.0);
    try payload_buf.writer.writeByte('}');

    var resp = try sockCall(allocator, io, sock_path, payload_buf.written(), timeout_ms +| 2_000, err_detail);
    const res_opt: ?Value = if (resp.value == .object) resp.value.object.get("result") else null;
    resp.value = if (res_opt != null and res_opt.? == .object)
        res_opt.?
    else
        json_util.newObject();
    return resp;
}

pub const PersistentClient = struct {
    allocator: Allocator,
    io: Io,
    name: []u8,
    sock_path: []u8,
    environ_map: ?*const std.process.Environ.Map,
    timeout_ms: u32,
    last_error: ?[]u8 = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        home: []const u8,
        name: []const u8,
        spec: *const ServerSpec,
        environ_map: ?*const std.process.Environ.Map,
        timeout_ms: u32,
    ) !PersistentClient {
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        const sp = try socketPath(allocator, io, home, name, spec, environ_map);
        errdefer allocator.free(sp);

        return .{
            .allocator = allocator,
            .io = io,
            .name = owned_name,
            .sock_path = sp,
            .environ_map = environ_map,
            .timeout_ms = timeout_ms,
        };
    }

    pub fn deinit(self: *PersistentClient) void {
        self.allocator.free(self.name);
        self.allocator.free(self.sock_path);
        if (self.last_error) |e| self.allocator.free(e);
        self.last_error = null;
    }

    fn setError(self: *PersistentClient, msg: []u8) void {
        if (self.last_error) |old| self.allocator.free(old);
        self.last_error = msg;
    }

    pub fn ensureDaemon(self: *PersistentClient) !void {
        if (self.pingDaemon()) return;

        // Serialize concurrent startup attempts on `<sock_path>.lock` (best-effort with warning).
        const lock_path = std.fmt.allocPrint(self.allocator, "{s}.lock", .{self.sock_path}) catch null;
        defer if (lock_path) |lp| self.allocator.free(lp);
        var lk: ?store.FileLock = if (lock_path) |lp|
            store.FileLock.acquire(self.io, lp) catch |err| blk: {
                var wbuf: [256]u8 = undefined;
                if (std.fmt.bufPrint(&wbuf, "hz mcp: warning: failed to acquire daemon lock '{s}' ({s})\n", .{ lp, @errorName(err) })) |msg| {
                    config.writeStderr(self.io, msg);
                } else |_| {}
                break :blk null;
            }
        else
            null;
        defer if (lk) |*l| l.release();

        if (self.pingDaemon()) return;

        // If another daemon already holds the lifetime lock (e.g. still initializing a slow MCP child),
        // wait for it to finish starting instead of deleting its socket or spawning a duplicate.
        const daemon_lock_path = std.fmt.allocPrint(self.allocator, "{s}.daemon.lock", .{self.sock_path}) catch null;
        defer if (daemon_lock_path) |dlp| self.allocator.free(dlp);
        const already_starting = if (daemon_lock_path) |dlp| isDaemonLockHeld(self.io, dlp) else false;

        var spawned_child: ?std.process.Child = null;
        defer if (spawned_child) |*ch| {
            if (ch.id) |pid| {
                // Reap any early-exiting daemon process without blocking a healthy background daemon.
                if (config.tryWaitChildPosix(pid) != null) ch.id = null;
            }
        };

        if (!already_starting) {
            if (builtin.is_test and config.test_daemon_spawner != null) {
                config.test_daemon_spawner.?(config.test_daemon_spawner_ctx, self.name) catch |err| {
                    self.setError(try std.fmt.allocPrint(self.allocator, "could not start persistent daemon ({s})", .{@errorName(err)}));
                    return error.DaemonStartFailed;
                };
            } else {
                const exe_owned: ?[:0]u8 = std.process.executablePathAlloc(self.io, self.allocator) catch null;
                defer if (exe_owned) |p| self.allocator.free(p);
                const exe: []const u8 = if (exe_owned) |p| p else "hz";

                const argv = [_][]const u8{ exe, "mcp", "_daemon", self.name };
                spawned_child = std.process.spawn(self.io, .{
                    .argv = &argv,
                    .environ_map = self.environ_map,
                    .stdin = .ignore,
                    .stdout = .ignore,
                    .stderr = .ignore,
                    .pgid = 0,
                }) catch |err| {
                    self.setError(try std.fmt.allocPrint(self.allocator, "could not start persistent daemon ({s})", .{@errorName(err)}));
                    return error.DaemonStartFailed;
                };
            }
        }

        const wait_ms: u32 = @max(@as(u32, 100), @min(@as(u32, 15_000), self.timeout_ms));
        const wait_ns: i96 = @as(i96, wait_ms) * std.time.ns_per_ms;
        const start_ts = Io.Clock.awake.now(self.io);

        while (start_ts.untilNow(self.io, .awake).nanoseconds < wait_ns) {
            if (self.pingDaemon()) return;
            if (spawned_child) |*ch| {
                if (ch.id) |pid| {
                    if (config.tryWaitChildPosix(pid) != null) {
                        ch.id = null;
                        // Re-check ping once in case the daemon exited 0 because another daemon won the race.
                        if (self.pingDaemon()) return;
                    }
                }
            }
            // Best-effort poll interval waiting for newly spawned daemon socket readiness.
            self.io.sleep(.fromMilliseconds(25), .awake) catch {};
        }

        self.setError(try self.allocator.dupe(u8, "the persistent server did not start in time"));
        return error.DaemonStartFailed;
    }

    fn pingDaemon(self: *PersistentClient) bool {
        var resp = sockCall(self.allocator, self.io, self.sock_path, "{\"op\":\"ping\"}", 2_000, null) catch return false;
        resp.deinit();
        return true;
    }

    pub fn listTools(self: *PersistentClient, allocator: Allocator) !std.json.Parsed(Value) {
        var payload_buf: Io.Writer.Allocating = .init(self.allocator);
        defer payload_buf.deinit();
        try payload_buf.writer.writeAll("{\"op\":\"tools\",\"timeout\":");
        try json_util.writeCompactFloat(&payload_buf.writer, @as(f64, @floatFromInt(self.timeout_ms)) / 1000.0);
        try payload_buf.writer.writeByte('}');

        var err_msg: ?[]u8 = null;
        defer if (err_msg) |e| allocator.free(e);

        var resp = sockCall(allocator, self.io, self.sock_path, payload_buf.written(), self.timeout_ms +| 2_000, &err_msg) catch |err| {
            if (err_msg) |e| self.setError(try self.allocator.dupe(u8, e));
            return err;
        };

        const tools_opt: ?Value = if (resp.value == .object) resp.value.object.get("tools") else null;
        resp.value = if (tools_opt != null and tools_opt.? == .array)
            tools_opt.?
        else
            .{ .array = json_util.Array.init(resp.arena.allocator()) };
        return resp;
    }

    pub fn callTool(
        self: *PersistentClient,
        allocator: Allocator,
        tool_name: []const u8,
        arguments: Value,
    ) !std.json.Parsed(Value) {
        var err_msg: ?[]u8 = null;
        defer if (err_msg) |e| allocator.free(e);

        return sockCallTool(allocator, self.io, self.sock_path, tool_name, arguments, self.timeout_ms, &err_msg) catch |err| {
            if (err_msg) |e| self.setError(try self.allocator.dupe(u8, e));
            return err;
        };
    }
};

test "Persistent AF_UNIX daemon keeps stdio server warm across calls with 0600 socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-d-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    const warm_script =
        \\count=0
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18"}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"inc","description":"Increment counter"}]}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      count=$((count + 1))
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"count=%d"}]}}\n' "$id" "$count"
        \\      ;;
        \\  esac
        \\done
    ;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();

    var spec = ServerSpec{
        .command = try gpa.dupe(u8, "/bin/sh"),
        .args = blk: {
            var a = try gpa.alloc([]u8, 2);
            a[0] = try gpa.dupe(u8, "-c");
            a[1] = try gpa.dupe(u8, warm_script);
            break :blk a;
        },
        .persistent = true,
    };
    defer spec.deinit(gpa);

    var long_seg: [95]u8 = @splat('a');
    const long_home = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ tmp_home, &long_seg });
    defer gpa.free(long_home);
    const fb_path = try socketPath(gpa, io, long_home, "warm", &spec, &env_map);
    defer gpa.free(fb_path);
    try std.testing.expect(std.mem.startsWith(u8, fb_path, "/tmp/hz-mcp-"));
    try std.testing.expect(fb_path.len <= 96);

    const spath = try socketPath(gpa, io, tmp_home, "warm", &spec, &env_map);
    defer gpa.free(spath);

    const DaemonRunner = struct {
        alloc: Allocator,
        io: Io,
        home: []const u8,
        spec: *const ServerSpec,
        env: *const std.process.Environ.Map,

        fn run(self: *@This()) !u8 {
            return serveDaemon(self.alloc, self.io, self.home, "warm", self.spec, self.env, 10_000);
        }
    };

    var dr = DaemonRunner{
        .alloc = gpa,
        .io = io,
        .home = tmp_home,
        .spec = &spec,
        .env = &env_map,
    };
    var future = try io.concurrent(DaemonRunner.run, .{&dr});

    var ready = false;
    var tries: usize = 0;
    while (tries < 60) : (tries += 1) {
        if (sockCall(gpa, io, spath, "{\"op\":\"ping\"}", 2_000, null)) |p_val| {
            var p = p_val;
            p.deinit();
            ready = true;
            break;
        } else |_| {
            io.sleep(.fromMilliseconds(25), .awake) catch {};
        }
    }
    try std.testing.expect(ready);

    const st = try Io.Dir.cwd().statFile(io, spath, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);

    var pc = try PersistentClient.init(gpa, io, tmp_home, "warm", &spec, &env_map, 10_000);
    defer pc.deinit();

    var tools = try pc.listTools(gpa);
    defer tools.deinit();
    try std.testing.expectEqual(@as(usize, 1), tools.value.array.items.len);
    try std.testing.expectEqualStrings("inc", json_util.getString(tools.value.array.items[0], "name").?);

    var empty_args = try json_util.parse(gpa, "{}");
    defer empty_args.deinit();

    var c1 = try pc.callTool(gpa, "inc", empty_args.value);
    defer c1.deinit();
    const t1 = try config.formatToolResult(gpa, c1.value);
    defer gpa.free(t1);
    try std.testing.expectEqualStrings("count=1", t1);

    var c2 = try pc.callTool(gpa, "inc", empty_args.value);
    defer c2.deinit();
    const t2 = try config.formatToolResult(gpa, c2.value);
    defer gpa.free(t2);
    try std.testing.expectEqualStrings("count=2", t2);

    var stop_resp = try sockCall(gpa, io, spath, "{\"op\":\"stop\"}", 2_000, null);
    stop_resp.deinit();

    const rc = try future.await(io);
    try std.testing.expectEqual(@as(u8, 0), rc);
}

test "sockCall times out cleanly via DeadlineIo without panicking on stalled AF_UNIX server" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const sock_path = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-timeout-{s}.sock", .{&hex});
    defer gpa.free(sock_path);
    store.deleteFileAuto(io, sock_path);
    defer store.deleteFileAuto(io, sock_path);

    var srv = try http_server.bindUnixSocket0600(io, sock_path, 4);
    defer srv.deinit(io);

    const SilentServer = struct {
        srv: *Io.net.Server,
        io: Io,
        fn run(ctx: *@This()) void {
            const c = ctx.srv.accept(ctx.io) catch return;
            defer c.close(ctx.io);
            ctx.io.sleep(.fromMilliseconds(250), .awake) catch {};
        }
    };
    var ss = SilentServer{ .srv = &srv, .io = io };
    var fut = try io.concurrent(SilentServer.run, .{&ss});
    defer fut.await(io);

    const res = sockCall(gpa, io, sock_path, "{\"op\":\"ping\"}", 60, null);
    try std.testing.expectError(error.ConnectionTimedOut, res);
}

test "serveDaemon fails closed on lifetime lock acquisition error and treats WouldBlock contention cleanly" {
    if (comptime !is_posix_daemon) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-dfail-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();

    var spec = ServerSpec{
        .command = try gpa.dupe(u8, "/bin/sh"),
        .args = blk: {
            var a = try gpa.alloc([]u8, 2);
            a[0] = try gpa.dupe(u8, "-c");
            a[1] = try gpa.dupe(u8, "exit 0");
            break :blk a;
        },
        .persistent = true,
    };
    defer spec.deinit(gpa);

    const spath = try socketPath(gpa, io, tmp_home, "failclosed", &spec, &env_map);
    defer gpa.free(spath);

    // Place a sentinel file at sock_path to verify neither error nor contention clobbers it.
    {
        const sf = try store.createFileAuto(io, spath, .{
            .truncate = true,
            .permissions = Io.File.Permissions.fromMode(0o600),
        });
        sf.close(io);
    }
    const sentinel_id = http_server.statPathIdentity(io, spath).?;

    const lock_path = try std.fmt.allocPrint(gpa, "{s}.daemon.lock", .{spath});
    defer gpa.free(lock_path);

    // 1. Obstruct lock_path with a directory so opening the lifetime lock fails with IsDir ->
    //    serveDaemon MUST fail closed (return error) and leave sock_path untouched.
    try store.ensureDir(io, lock_path);
    try std.testing.expectError(error.IsDir, serveDaemon(gpa, io, tmp_home, "failclosed", &spec, &env_map, 1_000));
    try std.testing.expect(sentinel_id.eql(http_server.statPathIdentity(io, spath).?));

    // Remove obstructing directory and also verify AccessDenied fails closed when non-root.
    store.deleteTreeAuto(io, lock_path);
    if (config.getUid() != 0) {
        const ro_f = try store.createFileAuto(io, lock_path, .{
            .truncate = true,
            .permissions = Io.File.Permissions.fromMode(0o000),
        });
        ro_f.close(io);
        defer {
            Io.Dir.cwd().setFilePermissions(io, lock_path, Io.File.Permissions.fromMode(0o600), .{}) catch {};
            store.deleteFileAuto(io, lock_path);
        }
        try std.testing.expectError(error.AccessDenied, serveDaemon(gpa, io, tmp_home, "failclosed", &spec, &env_map, 1_000));
        try std.testing.expect(sentinel_id.eql(http_server.statPathIdentity(io, spath).?));
    }

    // 2. Hold an ordinary exclusive flock on lock_path (WouldBlock contention) ->
    //    serveDaemon MUST treat it as an already-running daemon and exit 0 without clobbering sock_path.
    const held = (try tryAcquireExclusiveLockFile(io, lock_path)).?;
    defer {
        held.unlock(io);
        held.close(io);
    }
    const rc = try serveDaemon(gpa, io, tmp_home, "failclosed", &spec, &env_map, 1_000);
    try std.testing.expectEqual(@as(u8, 0), rc);
    try std.testing.expect(sentinel_id.eql(http_server.statPathIdentity(io, spath).?));
}
