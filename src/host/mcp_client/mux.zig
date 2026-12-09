const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const native = @import("native");
const config = @import("config.zig");
const transport = @import("transport.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const Value = config.Value;
const http_mod = native.http;
const KV = config.KV;
const ServerSpec = config.ServerSpec;
const StdioTransport = transport.StdioTransport;
const HttpTransport = transport.HttpTransport;

const PendingSlot = struct {
    in_use: bool = false,
    id: i64 = 0,
    done: bool = false,
    response: ?std.json.Parsed(Value) = null,
    err_msg: ?[]u8 = null,
    cond: Io.Condition = .init,
};

const HttpMuxState = struct {
    url: []u8,
    headers: []KV,
    environ_map: ?*const std.process.Environ.Map,
    /// Persistent thread-safe HTTP/1.1 keep-alive transport shared across all concurrent
    /// requests to this upstream MCP server (avoids cold TCP+TLS handshakes per tool call).
    shared_http: ?*http_mod.SharedSessionTransport = null,
    state_mutex: Io.Mutex = .init,
    session_id: ?[]u8 = null,
    protocol_version: ?[]u8 = null,
    aborted: bool = false,
    active_guards: std.ArrayList(*http_mod.SocketGuard) = .empty,

    fn init(
        allocator: Allocator,
        io: Io,
        spec: *const ServerSpec,
        environ_map: ?*const std.process.Environ.Map,
    ) !HttpMuxState {
        const raw_url = spec.url orelse return error.InvalidServerSpec;
        const url = try allocator.dupe(u8, raw_url);
        errdefer allocator.free(url);

        const hdrs = try config.copyHeaders(allocator, spec.headers, environ_map, true);
        errdefer config.freeHeaders(allocator, hdrs);

        const shared_http = try HttpTransport.createSharedHttp(allocator, io, environ_map);
        errdefer HttpTransport.destroySharedHttp(allocator, shared_http);

        return .{
            .url = url,
            .headers = hdrs,
            .environ_map = environ_map,
            .shared_http = shared_http,
        };
    }

    fn deinit(self: *HttpMuxState, allocator: Allocator) void {
        HttpTransport.destroySharedHttp(allocator, self.shared_http);
        self.shared_http = null;
        self.active_guards.deinit(allocator);
        allocator.free(self.url);
        config.freeHeaders(allocator, self.headers);
        if (self.session_id) |s| allocator.free(s);
        if (self.protocol_version) |v| allocator.free(v);
        self.* = undefined;
    }

    fn registerGuard(self: *HttpMuxState, allocator: Allocator, io: Io, guard: *http_mod.SocketGuard) !void {
        self.state_mutex.lockUncancelable(io);
        if (self.aborted) {
            self.state_mutex.unlock(io);
            guard.abort(io);
            return error.ServerExited;
        }
        self.active_guards.append(allocator, guard) catch |err| {
            self.state_mutex.unlock(io);
            return err;
        };
        self.state_mutex.unlock(io);
    }

    fn unregisterGuard(self: *HttpMuxState, io: Io, guard: *http_mod.SocketGuard) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        for (self.active_guards.items, 0..) |item, idx| {
            if (item == guard) {
                _ = self.active_guards.swapRemove(idx);
                break;
            }
        }
    }

    fn abortAll(self: *HttpMuxState, io: Io) void {
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        self.aborted = true;
        for (self.active_guards.items) |guard| {
            guard.abort(io);
        }
    }

    fn updateSessionId(self: *HttpMuxState, allocator: Allocator, io: Io, val: []const u8) void {
        const trimmed = std.mem.trim(u8, val, " \t");
        if (trimmed.len == 0) return;
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.session_id) |old| {
            if (std.mem.eql(u8, old, trimmed)) return;
        }
        const dup = allocator.dupe(u8, trimmed) catch return;
        if (self.session_id) |old| allocator.free(old);
        self.session_id = dup;
    }

    fn setProtocolVersion(self: *HttpMuxState, allocator: Allocator, io: Io, version: []const u8) !void {
        const dup = try allocator.dupe(u8, version);
        self.state_mutex.lockUncancelable(io);
        defer self.state_mutex.unlock(io);
        if (self.protocol_version) |old| allocator.free(old);
        self.protocol_version = dup;
    }

    fn createTransport(self: *HttpMuxState, allocator: Allocator, io: Io, timeout_ms: u32) !HttpTransport {
        self.state_mutex.lockUncancelable(io);
        const sid_copy: ?[]u8 = if (self.session_id) |s| allocator.dupe(u8, s) catch {
            self.state_mutex.unlock(io);
            return error.OutOfMemory;
        } else null;
        const pv_copy: ?[]u8 = if (self.protocol_version) |v| allocator.dupe(u8, v) catch {
            self.state_mutex.unlock(io);
            if (sid_copy) |s| allocator.free(s);
            return error.OutOfMemory;
        } else null;
        self.state_mutex.unlock(io);

        defer if (sid_copy) |s| allocator.free(s);
        defer if (pv_copy) |v| allocator.free(v);

        return HttpTransport.initSnapshot(
            allocator,
            io,
            self.url,
            self.headers,
            self.environ_map,
            sid_copy,
            pv_copy,
            timeout_ms,
            self.shared_http,
        );
    }
};

/// Thread-safe multiplexed MCP JSON-RPC 2.0 dispatcher supporting concurrent calls over
/// either a single warm stdio MCP child process (via a dedicated upstream reader thread +
/// JSON-RPC `id` slot table) or a Streamable HTTP MCP server (via concurrent per-request
/// `HttpTransport` snapshots sharing `Mcp-Session-Id` & `MCP-Protocol-Version`).
pub const DaemonMux = struct {
    const Upstream = union(enum) {
        stdio: StdioTransport,
        http: HttpMuxState,
    };

    allocator: Allocator,
    io: Io,
    name: []u8,
    upstream: Upstream,

    next_id: std.atomic.Value(i64) = .init(0),
    shutting_down: std.atomic.Value(bool) = .init(false),
    upstream_dead: std.atomic.Value(bool) = .init(false),

    send_mutex: Io.Mutex = .init,
    send_cond: Io.Condition = .init,
    send_busy: bool = false,
    in_flight_reply: ?[]u8 = null,
    in_flight_offset: usize = 0,
    has_in_flight_reply: std.atomic.Value(bool) = .init(false),
    pending_replies_mutex: Io.Mutex = .init,
    pending_server_replies: std.ArrayList([]u8) = .empty,
    pending_reply_count: std.atomic.Value(usize) = .init(0),
    pending_mutex: Io.Mutex = .init,
    slots: [config.MAX_PENDING_SLOTS]PendingSlot = @splat(.{}),
    upstream_closed: bool = false,
    upstream_close_err: ?[]u8 = null,
    reader_thread: ?std.Thread = null,

    pub fn create(
        allocator: Allocator,
        io: Io,
        name: []const u8,
        spec: *const ServerSpec,
        environ_map: ?*const std.process.Environ.Map,
        timeout_ms: u32,
        err_detail: ?*?[]u8,
    ) !*DaemonMux {
        var transferred_to_destroy = false;

        const self = try allocator.create(DaemonMux);
        errdefer if (!transferred_to_destroy) allocator.destroy(self);

        const owned_name = try allocator.dupe(u8, name);
        errdefer if (!transferred_to_destroy) allocator.free(owned_name);

        const upstream: Upstream = if (spec.url != null)
            .{ .http = try HttpMuxState.init(allocator, io, spec, environ_map) }
        else
            .{
                .stdio = StdioTransport.init(allocator, io, spec, environ_map) catch |err| {
                    const desc = spec.describeAlloc(allocator) catch null;
                    defer if (desc) |d| allocator.free(d);
                    if (desc) |d| {
                        if (std.fmt.allocPrint(allocator, "could not start `{s}` ({s})", .{ d, @errorName(err) })) |m| {
                            config.setErrDetailOwned(allocator, err_detail, m);
                        } else |_| {
                            // OOM formatting optional detail; caller falls back to @errorName(err).
                        }
                    }
                    return err;
                },
            };

        self.* = .{
            .allocator = allocator,
            .io = io,
            .name = owned_name,
            .upstream = upstream,
        };
        transferred_to_destroy = true;
        errdefer self.destroy();

        if (self.upstream == .stdio) {
            if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
                if (self.upstream.stdio.child.stdin) |f| {
                    native.exec.process.setNonBlocking(f.handle) catch {};
                }
            }
            self.reader_thread = try std.Thread.spawn(.{}, readerThreadMain, .{self});
        }

        try self.initialize(timeout_ms, err_detail);

        return self;
    }

    pub fn isDead(self: *const DaemonMux) bool {
        return self.upstream_dead.load(.seq_cst);
    }

    pub fn beginShutdown(self: *DaemonMux) void {
        if (self.shutting_down.swap(true, .seq_cst)) return;

        // Wake all pending stdio waiters immediately so no client thread deadlocks on stop.
        self.pending_mutex.lockUncancelable(self.io);
        self.upstream_closed = true;
        for (&self.slots) |*slot| {
            if (slot.in_use and !slot.done) {
                slot.done = true;
                if (slot.err_msg == null) {
                    slot.err_msg = self.allocator.dupe(u8, "daemon shutting down") catch null;
                }
                slot.cond.broadcast(self.io);
            }
        }
        self.pending_mutex.unlock(self.io);

        // Close child stdin after waiting for any active send permit to finish so the stdio
        // child sees EOF and exits promptly without closing an fd mid-write/poll, or abort
        // all in-flight HTTP upstream sockets immediately so workers unblock.
        switch (self.upstream) {
            .stdio => |*st| {
                self.send_mutex.lockUncancelable(self.io);
                self.send_cond.broadcast(self.io);
                while (self.send_busy) {
                    self.send_cond.waitTimeout(self.io, &self.send_mutex, .{
                        .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake },
                    }) catch {};
                }
                if (st.child.stdin) |f| {
                    f.close(self.io);
                    st.child.stdin = null;
                }
                self.send_mutex.unlock(self.io);
            },
            .http => |*hs| {
                hs.abortAll(self.io);
            },
        }
    }

    pub fn destroy(self: *DaemonMux) void {
        self.beginShutdown();

        if (self.reader_thread) |th| {
            th.join();
            self.reader_thread = null;
        }
        std.debug.assert(self.reader_thread == null);

        // Defensively free any remaining queued/in-flight server replies and pending slot buffers
        // (reader thread and all workers are already joined).
        if (self.in_flight_reply) |r| {
            self.allocator.free(r);
            self.in_flight_reply = null;
            self.in_flight_offset = 0;
            self.has_in_flight_reply.store(false, .release);
        }
        for (self.pending_server_replies.items) |item| self.allocator.free(item);
        self.pending_server_replies.deinit(self.allocator);
        self.pending_reply_count.store(0, .release);

        for (&self.slots) |*slot| {
            if (slot.response) |*r| r.deinit();
            if (slot.err_msg) |e| self.allocator.free(e);
            slot.response = null;
            slot.err_msg = null;
            slot.in_use = false;
        }
        if (self.upstream_close_err) |e| {
            self.allocator.free(e);
            self.upstream_close_err = null;
        }

        switch (self.upstream) {
            .stdio => |*st| st.deinit(),
            .http => |*hs| hs.deinit(self.allocator),
        }
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }

    const MuxRequester = struct {
        mux: *DaemonMux,
        err_alloc: Allocator,
        timeout_ms: u32,
        err_detail: ?*?[]u8,

        pub fn rpcRequest(self: MuxRequester, allocator: Allocator, method: []const u8, params: ?Value) !std.json.Parsed(Value) {
            return self.mux.request(allocator, method, params, self.timeout_ms, self.err_detail);
        }

        pub fn setProtocolError(self: MuxRequester, msg: []const u8) void {
            config.setErrDetail(self.err_alloc, self.err_detail, msg);
        }

        pub fn finishInitialize(self: MuxRequester, protocol_version: []const u8) !void {
            switch (self.mux.upstream) {
                .http => |*hs| {
                    try hs.setProtocolVersion(self.mux.allocator, self.mux.io, protocol_version);
                    try self.mux.notifyHttp(self.err_alloc, config.protocol.INITIALIZED_NOTIFICATION, self.timeout_ms, self.err_detail);
                },
                .stdio => {
                    const deadline_ns = Io.Clock.awake.now(self.mux.io).nanoseconds + config.timeoutMsToNs(self.timeout_ms);
                    self.mux.sendStdioRaw(config.protocol.INITIALIZED_NOTIFICATION, deadline_ns) catch |err| {
                        if (err == error.Timeout) {
                            setTimeoutErrDetail(self.err_alloc, self.timeout_ms, self.err_detail);
                        }
                        return err;
                    };
                },
            }
        }
    };

    fn initialize(self: *DaemonMux, timeout_ms: u32, err_detail: ?*?[]u8) !void {
        return config.protocol.initialize(MuxRequester{
            .mux = self,
            .err_alloc = self.allocator,
            .timeout_ms = timeout_ms,
            .err_detail = err_detail,
        }, self.allocator);
    }

    pub fn request(
        self: *DaemonMux,
        allocator: Allocator,
        method: []const u8,
        params: ?Value,
        timeout_ms: u32,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        return switch (self.upstream) {
            .stdio => self.requestStdio(allocator, method, params, timeout_ms, err_detail),
            .http => self.requestHttp(allocator, method, params, timeout_ms, err_detail),
        };
    }

    pub fn listTools(
        self: *DaemonMux,
        allocator: Allocator,
        timeout_ms: u32,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        return config.protocol.listTools(MuxRequester{
            .mux = self,
            .err_alloc = allocator,
            .timeout_ms = timeout_ms,
            .err_detail = err_detail,
        }, allocator);
    }

    pub fn callTool(
        self: *DaemonMux,
        allocator: Allocator,
        tool_name: []const u8,
        arguments: Value,
        timeout_ms: u32,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        return config.protocol.callTool(MuxRequester{
            .mux = self,
            .err_alloc = allocator,
            .timeout_ms = timeout_ms,
            .err_detail = err_detail,
        }, allocator, tool_name, arguments);
    }

    const NonBlockWriteResult = union(enum) {
        wrote: usize,
        would_block,
        broken,
    };

    fn writeNonBlockingOnce(fd: std.posix.fd_t, data: []const u8) NonBlockWriteResult {
        while (true) {
            const rc = std.posix.system.write(fd, data.ptr, data.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    return if (n == 0) .broken else .{ .wrote = n };
                },
                .INTR => continue,
                .AGAIN => return .would_block,
                else => return .broken,
            }
        }
    }

    fn setTimeoutErrDetail(allocator: Allocator, timeout_ms: u32, err_detail: ?*?[]u8) void {
        const secs = @as(f64, @floatFromInt(timeout_ms)) / 1000.0;
        if (std.fmt.allocPrint(allocator, "no answer from the server in {d:.1} seconds", .{secs})) |m| {
            config.setErrDetailOwned(allocator, err_detail, m);
        } else |_| {
            // OOM formatting timeout message; caller falls back to @errorName(error.Timeout).
        }
    }

    fn acquireSendPermit(self: *DaemonMux, deadline_ns: i96) !void {
        self.send_mutex.lockUncancelable(self.io);
        defer self.send_mutex.unlock(self.io);

        while (self.send_busy) {
            if (self.shutting_down.load(.seq_cst) or self.upstream_dead.load(.seq_cst)) {
                return error.ServerExited;
            }
            const now_ns = Io.Clock.awake.now(self.io).nanoseconds;
            if (now_ns >= deadline_ns) return error.Timeout;
            const rem_ns: i64 = @intCast(@min(deadline_ns - now_ns, @as(i96, 50 * std.time.ns_per_ms)));
            self.send_cond.waitTimeout(self.io, &self.send_mutex, .{
                .duration = .{ .raw = .fromNanoseconds(@max(rem_ns, 1)), .clock = .awake },
            }) catch {};
        }
        if (self.shutting_down.load(.seq_cst) or self.upstream_dead.load(.seq_cst)) {
            return error.ServerExited;
        }
        self.send_busy = true;
    }

    fn releaseSendPermit(self: *DaemonMux) void {
        self.send_mutex.lockUncancelable(self.io);
        std.debug.assert(self.send_busy);
        self.send_busy = false;
        self.send_cond.broadcast(self.io);
        self.send_mutex.unlock(self.io);
    }

    fn poisonStdioTransportLocked(self: *DaemonMux, reason: []const u8) void {
        // Caller owns the exclusive send permit (`send_busy == true`).
        self.clearInFlightReplyLocked();
        self.clearPendingServerReplies();
        if (self.upstream.stdio.child.stdin) |f| {
            f.close(self.io);
            self.upstream.stdio.child.stdin = null;
        }
        self.upstream_dead.store(true, .seq_cst);
        self.markUpstreamClosed(reason);
    }

    fn writeUntilDeadlineLocked(
        self: *DaemonMux,
        stdin_file: Io.File,
        data: []const u8,
        offset: *usize,
        deadline_ns: i96,
    ) !void {
        if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) {
            if (Io.Clock.awake.now(self.io).nanoseconds >= deadline_ns) return error.Timeout;
            stdin_file.writeStreamingAll(self.io, data[offset.*..]) catch return error.ServerExited;
            offset.* = data.len;
            return;
        }
        while (offset.* < data.len) {
            if (self.shutting_down.load(.seq_cst)) return error.ServerExited;
            if (Io.Clock.awake.now(self.io).nanoseconds >= deadline_ns) return error.Timeout;
            switch (writeNonBlockingOnce(stdin_file.handle, data[offset.*..])) {
                .wrote => |n| offset.* += n,
                .would_block => {
                    const now_ns = Io.Clock.awake.now(self.io).nanoseconds;
                    if (now_ns >= deadline_ns) return error.Timeout;
                    const rem_ns = deadline_ns - now_ns;
                    const rem_ms_i96 = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                    const poll_ms: i32 = @intCast(@max(@as(i96, 1), @min(rem_ms_i96, @as(i96, 50))));

                    var pfds = [_]std.posix.pollfd{.{
                        .fd = stdin_file.handle,
                        .events = std.posix.POLL.OUT,
                        .revents = 0,
                    }};
                    const ready = std.posix.poll(&pfds, poll_ms) catch return error.ServerExited;
                    if (ready == 0) continue;
                    if ((pfds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
                        return error.ServerExited;
                    }
                },
                .broken => return error.ServerExited,
            }
        }
    }

    fn writeAllWithPollLocked(self: *DaemonMux, stdin_file: Io.File, data: []const u8, deadline_ns: i96) !void {
        var written: usize = 0;
        self.writeUntilDeadlineLocked(stdin_file, data, &written, deadline_ns) catch |err| {
            if (err == error.Timeout and written > 0) {
                // Partial bytes of an NDJSON frame were already written to stdin; poison the
                // stdio transport so subsequent callers never corrupt framing and trigger reconnect.
                self.poisonStdioTransportLocked("stdio write timed out mid-frame");
            }
            return err;
        };
    }

    fn hasPendingReplies(self: *const DaemonMux) bool {
        return self.has_in_flight_reply.load(.acquire) or self.pending_reply_count.load(.acquire) > 0;
    }

    fn sendStdioRaw(self: *DaemonMux, message_json: []const u8, deadline_ns: i96) !void {
        const line = try std.fmt.allocPrint(self.allocator, "{s}\n", .{message_json});
        defer self.allocator.free(line);

        try self.acquireSendPermit(deadline_ns);
        defer self.releaseSendPermit();

        if (self.shutting_down.load(.seq_cst) or self.upstream_dead.load(.seq_cst)) return error.ServerExited;
        const stdin_file = self.upstream.stdio.child.stdin orelse return error.ServerExited;
        try self.drainPendingServerRepliesLocked(stdin_file, deadline_ns);
        try self.writeAllWithPollLocked(stdin_file, line, deadline_ns);
        self.drainPendingServerRepliesLocked(stdin_file, deadline_ns) catch |err| switch (err) {
            error.Timeout => {},
            else => return err,
        };
    }

    fn enqueueStdioServerReply(self: *DaemonMux, reply_json: []const u8) void {
        const line = std.fmt.allocPrint(self.allocator, "{s}\n", .{reply_json}) catch return;
        {
            self.pending_replies_mutex.lockUncancelable(self.io);
            defer self.pending_replies_mutex.unlock(self.io);
            if (self.pending_server_replies.items.len >= config.MAX_PENDING_SERVER_REPLIES) {
                const dropped = self.pending_server_replies.orderedRemove(0);
                self.allocator.free(dropped);
            }
            self.pending_server_replies.append(self.allocator, line) catch {
                self.allocator.free(line);
                return;
            };
            self.pending_reply_count.store(self.pending_server_replies.items.len, .release);
        }
        self.tryFlushPendingServerReplies();
    }

    fn clearPendingServerReplies(self: *DaemonMux) void {
        self.pending_replies_mutex.lockUncancelable(self.io);
        defer self.pending_replies_mutex.unlock(self.io);
        for (self.pending_server_replies.items) |item| self.allocator.free(item);
        self.pending_server_replies.clearRetainingCapacity();
        self.pending_reply_count.store(0, .release);
    }

    fn clearInFlightReplyLocked(self: *DaemonMux) void {
        if (self.in_flight_reply) |r| {
            self.allocator.free(r);
            self.in_flight_reply = null;
        }
        self.in_flight_offset = 0;
        self.has_in_flight_reply.store(false, .release);
    }

    fn drainPendingServerRepliesLocked(self: *DaemonMux, stdin_file: Io.File, deadline_ns: i96) !void {
        while (true) {
            if (self.in_flight_reply == null) {
                self.pending_replies_mutex.lockUncancelable(self.io);
                if (self.pending_server_replies.items.len == 0) {
                    self.pending_reply_count.store(0, .release);
                    self.pending_replies_mutex.unlock(self.io);
                    return;
                }
                const item = self.pending_server_replies.orderedRemove(0);
                self.pending_reply_count.store(self.pending_server_replies.items.len, .release);
                self.pending_replies_mutex.unlock(self.io);

                self.in_flight_reply = item;
                self.in_flight_offset = 0;
                self.has_in_flight_reply.store(true, .release);
            }

            const active = self.in_flight_reply.?;
            self.writeUntilDeadlineLocked(stdin_file, active, &self.in_flight_offset, deadline_ns) catch |err| {
                if (err != error.Timeout) {
                    self.clearInFlightReplyLocked();
                    self.clearPendingServerReplies();
                }
                return err;
            };
            self.clearInFlightReplyLocked();
        }
    }

    /// Non-blocking flush invoked by `readerThreadMain` so replies to server-initiated
    /// `ping` / unsupported requests NEVER block `readerThreadMain` on `send_mutex` or a full stdin pipe.
    /// Uses `O_NONBLOCK` + partial-write offset tracking (`in_flight_reply`/`in_flight_offset`).
    fn tryFlushPendingServerReplies(self: *DaemonMux) void {
        if (!self.hasPendingReplies()) return;
        if (self.shutting_down.load(.seq_cst) or self.upstream_dead.load(.seq_cst)) return;
        if (!self.send_mutex.tryLock()) return;
        if (self.send_busy or self.shutting_down.load(.seq_cst) or self.upstream_dead.load(.seq_cst)) {
            self.send_mutex.unlock(self.io);
            return;
        }
        self.send_busy = true;
        self.send_mutex.unlock(self.io);
        defer self.releaseSendPermit();

        const stdin_file = self.upstream.stdio.child.stdin orelse return;

        while (true) {
            if (self.in_flight_reply == null) {
                self.pending_replies_mutex.lockUncancelable(self.io);
                if (self.pending_server_replies.items.len == 0) {
                    self.pending_reply_count.store(0, .release);
                    self.pending_replies_mutex.unlock(self.io);
                    return;
                }
                const item = self.pending_server_replies.orderedRemove(0);
                self.pending_reply_count.store(self.pending_server_replies.items.len, .release);
                self.pending_replies_mutex.unlock(self.io);

                self.in_flight_reply = item;
                self.in_flight_offset = 0;
                self.has_in_flight_reply.store(true, .release);
            }

            const active = self.in_flight_reply.?;
            if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) {
                stdin_file.writeStreamingAll(self.io, active[self.in_flight_offset..]) catch {
                    self.clearInFlightReplyLocked();
                    self.clearPendingServerReplies();
                    return;
                };
                self.clearInFlightReplyLocked();
                continue;
            }

            switch (writeNonBlockingOnce(stdin_file.handle, active[self.in_flight_offset..])) {
                .wrote => |n| {
                    self.in_flight_offset += n;
                    if (self.in_flight_offset >= active.len) {
                        self.clearInFlightReplyLocked();
                    }
                },
                .would_block => {
                    // Pipe buffer is full right now; keep `in_flight_reply` & `in_flight_offset`
                    // and return immediately so `readerThreadMain` keeps draining stdout.
                    return;
                },
                .broken => {
                    self.clearInFlightReplyLocked();
                    self.clearPendingServerReplies();
                    return;
                },
            }
        }
    }

    fn releaseSlot(self: *DaemonMux, slot_idx: usize) void {
        self.pending_mutex.lockUncancelable(self.io);
        defer self.pending_mutex.unlock(self.io);
        const slot = &self.slots[slot_idx];
        std.debug.assert(slot.in_use);
        if (slot.response) |*r| r.deinit();
        if (slot.err_msg) |e| self.allocator.free(e);
        slot.response = null;
        slot.err_msg = null;
        slot.done = false;
        slot.id = 0;
        slot.in_use = false;
    }

    fn requestStdio(
        self: *DaemonMux,
        allocator: Allocator,
        method: []const u8,
        params: ?Value,
        timeout_ms: u32,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        // Establish one absolute per-request deadline at entry covering send queuing,
        // non-blocking stdin writes, and the response wait loop.
        const timeout_ns = config.timeoutMsToNs(timeout_ms);
        const deadline_ns: i96 = Io.Clock.awake.now(self.io).nanoseconds + timeout_ns;

        const wanted_id = self.next_id.fetchAdd(1, .monotonic) + 1;
        const req_json = try config.encodeJsonRpcRequest(allocator, wanted_id, method, params);
        defer allocator.free(req_json);

        // Register pending slot BEFORE writing to child stdin so fast replies can never race ahead.
        var slot_idx: usize = undefined;
        {
            self.pending_mutex.lockUncancelable(self.io);
            defer self.pending_mutex.unlock(self.io);

            if (self.shutting_down.load(.seq_cst) or self.upstream_closed) {
                config.setErrDetail(allocator, err_detail, self.upstream_close_err orelse "the server stopped");
                return error.ServerExited;
            }

            var found: ?usize = null;
            for (&self.slots, 0..) |*s, idx| {
                if (!s.in_use) {
                    s.in_use = true;
                    s.id = wanted_id;
                    s.done = false;
                    s.response = null;
                    s.err_msg = null;
                    found = idx;
                    break;
                }
            }
            slot_idx = found orelse {
                config.setErrDetail(allocator, err_detail, "too many concurrent in-flight MCP requests");
                return error.TooManyRequests;
            };
        }
        defer self.releaseSlot(slot_idx);

        self.sendStdioRaw(req_json, deadline_ns) catch |err| {
            if (err == error.Timeout) {
                setTimeoutErrDetail(allocator, timeout_ms, err_detail);
                return error.Timeout;
            }
            self.pending_mutex.lockUncancelable(self.io);
            const detail = self.upstream_close_err orelse "the server stopped";
            config.setErrDetail(allocator, err_detail, detail);
            self.pending_mutex.unlock(self.io);
            return err;
        };

        var resp_parsed: ?std.json.Parsed(Value) = null;
        var slot_err: ?[]u8 = null;
        defer if (resp_parsed) |*r| r.deinit();
        defer if (slot_err) |e| self.allocator.free(e);

        {
            self.pending_mutex.lockUncancelable(self.io);
            defer self.pending_mutex.unlock(self.io);

            const slot = &self.slots[slot_idx];
            while (!slot.done) {
                if (self.shutting_down.load(.seq_cst) or self.upstream_closed) {
                    config.setErrDetail(allocator, err_detail, self.upstream_close_err orelse "the server stopped");
                    return error.ServerExited;
                }
                const now_ns = Io.Clock.awake.now(self.io).nanoseconds;
                if (now_ns >= deadline_ns) {
                    setTimeoutErrDetail(allocator, timeout_ms, err_detail);
                    return error.Timeout;
                }
                const rem_ns: i64 = @intCast(@min(deadline_ns - now_ns, @as(i96, 250 * std.time.ns_per_ms)));
                // Periodic timeout wakes waiter to re-check deadline and shutdown state.
                slot.cond.waitTimeout(self.io, &self.pending_mutex, .{
                    .duration = .{ .raw = .fromNanoseconds(@max(rem_ns, 1)), .clock = .awake },
                }) catch {};
            }

            resp_parsed = slot.response;
            slot.response = null;
            slot_err = slot.err_msg;
            slot.err_msg = null;
        }

        if (slot_err) |emsg| {
            config.setErrDetail(allocator, err_detail, emsg);
            return error.ServerExited;
        }

        if (resp_parsed) |*msg| {
            const out = try config.unwrapJsonRpcResult(allocator, msg, err_detail);
            resp_parsed = null;
            return out;
        }

        config.setErrDetail(allocator, err_detail, "missing MCP response");
        return error.McpProtocolError;
    }

    const HttpExchange = struct {
        mux: *DaemonMux,
        ht: *HttpTransport,
        err_alloc: Allocator,
        err_detail: ?*?[]u8,

        pub fn send(self: HttpExchange, msg_json: []const u8, wanted_id: ?i64, timeout_ms: u32) !void {
            self.ht.timeout_ms = timeout_ms;
            self.ht.send(msg_json, wanted_id) catch |err| {
                if (self.ht.last_error) |e| config.setErrDetail(self.err_alloc, self.err_detail, e);
                return err;
            };
            if (self.ht.session_id) |sid| {
                self.mux.upstream.http.updateSessionId(self.mux.allocator, self.mux.io, sid);
            }
        }

        pub fn receive(self: HttpExchange, allocator: Allocator, _: u32) !std.json.Parsed(Value) {
            return self.ht.receive(allocator) catch |err| {
                if (self.ht.last_error) |e| config.setErrDetail(self.err_alloc, self.err_detail, e);
                return err;
            };
        }

        pub fn checkCancelled(self: HttpExchange) !void {
            if (self.mux.shutting_down.load(.seq_cst)) {
                config.setErrDetail(self.err_alloc, self.err_detail, "daemon shutting down");
                return error.Cancelled;
            }
        }

        pub fn setTimeoutError(self: HttpExchange, _: u32) void {
            config.setErrDetail(self.err_alloc, self.err_detail, "no answer from the server before deadline");
        }

        pub fn setProtocolError(self: HttpExchange, msg: []const u8) void {
            config.setErrDetail(self.err_alloc, self.err_detail, msg);
        }

        pub fn unwrapResult(self: HttpExchange, msg: *std.json.Parsed(Value)) !std.json.Parsed(Value) {
            return config.unwrapJsonRpcResult(self.err_alloc, msg, self.err_detail);
        }
    };

    fn notifyHttp(self: *DaemonMux, allocator: Allocator, notif_json: []const u8, timeout_ms: u32, err_detail: ?*?[]u8) !void {
        var guard: http_mod.SocketGuard = .{};
        self.upstream.http.registerGuard(self.allocator, self.io, &guard) catch |err| {
            if (err == error.ServerExited) config.setErrDetail(allocator, err_detail, "daemon shutting down");
            return err;
        };
        defer self.upstream.http.unregisterGuard(self.io, &guard);

        var ht = try self.upstream.http.createTransport(self.allocator, self.io, timeout_ms);
        defer ht.deinit();
        ht.socket_guard = &guard;

        const ex = HttpExchange{ .mux = self, .ht = &ht, .err_alloc = allocator, .err_detail = err_detail };
        try ex.send(notif_json, null, timeout_ms);
    }

    fn requestHttp(
        self: *DaemonMux,
        allocator: Allocator,
        method: []const u8,
        params: ?Value,
        timeout_ms: u32,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        const wanted_id = self.next_id.fetchAdd(1, .monotonic) + 1;
        const req_json = try config.encodeJsonRpcRequest(allocator, wanted_id, method, params);
        defer allocator.free(req_json);

        var guard: http_mod.SocketGuard = .{};
        self.upstream.http.registerGuard(self.allocator, self.io, &guard) catch |err| {
            if (err == error.ServerExited) config.setErrDetail(allocator, err_detail, "daemon shutting down");
            return err;
        };
        defer self.upstream.http.unregisterGuard(self.io, &guard);

        var ht = try self.upstream.http.createTransport(self.allocator, self.io, timeout_ms);
        defer ht.deinit();
        ht.socket_guard = &guard;

        const ex = HttpExchange{ .mux = self, .ht = &ht, .err_alloc = allocator, .err_detail = err_detail };
        return config.protocol.exchangeJsonRpc(ex, allocator, self.io, wanted_id, req_json, timeout_ms);
    }

    fn readerThreadMain(self: *DaemonMux) void {
        const st = &self.upstream.stdio;
        var line_overflow = false;

        while (!self.shutting_down.load(.seq_cst)) {
            if (self.hasPendingReplies()) {
                self.tryFlushPendingServerReplies();
            }
            if (st.stdout_eof) break;

            const poll_ms: i32 = if (self.hasPendingReplies()) 2 else 25;
            const step = st.pollReadStep(poll_ms) catch {
                st.stdout_eof = true;
                break;
            };
            switch (step) {
                .timeout => {},
                .data_read => self.drainStdioBufferedLines(),
                .stdout_eof => break,
                .line_too_long => {
                    line_overflow = true;
                    st.stdout_eof = true;
                    break;
                },
            }
        }

        if (!self.shutting_down.load(.seq_cst)) {
            // Check any trailing line without trailing newline before EOF.
            if (st.read_buf.items.len > 0) {
                const tail = self.allocator.dupe(u8, st.read_buf.items) catch null;
                st.read_buf.clearRetainingCapacity();
                if (tail) |t| {
                    defer self.allocator.free(t);
                    self.dispatchStdioLine(t);
                }
            }

            const close_msg: ?[]u8 = if (line_overflow)
                self.allocator.dupe(u8, "server output line exceeded maximum length") catch null
            else
                st.reapAndFormatExit(self.allocator, false) catch null;
            defer if (close_msg) |m| self.allocator.free(m);

            self.markUpstreamClosed(close_msg orelse "the server closed its output before replying");
            self.upstream_dead.store(true, .seq_cst);
        }
    }

    fn drainStdioBufferedLines(self: *DaemonMux) void {
        const st = &self.upstream.stdio;
        while (st.popRawLine(self.allocator) catch return) |raw_line| {
            defer self.allocator.free(raw_line);
            self.dispatchStdioLine(raw_line);
        }
    }

    fn dispatchStdioLine(self: *DaemonMux, raw_line: []const u8) void {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (trimmed.len == 0) return;

        var parsed = json_util.parse(self.allocator, trimmed) catch {
            // Non-JSON line printed by server on stdout -> record in diagnostics, keep reading.
            self.upstream.stdio.appendErrTail(trimmed);
            self.upstream.stdio.appendErrTail("\n");
            return;
        };
        var transferred = false;
        defer if (!transferred) parsed.deinit();

        if (parsed.value != .object) {
            self.upstream.stdio.appendErrTail(trimmed);
            self.upstream.stdio.appendErrTail("\n");
            return;
        }

        if (parsed.value.object.get("method")) |mval| {
            if (parsed.value.object.get("id")) |srv_id| {
                if (srv_id != .null) {
                    const srv_method = if (mval == .string) mval.string else "";
                    const reply_json = config.encodeServerReply(self.allocator, srv_id, std.mem.eql(u8, srv_method, "ping")) catch return;
                    defer self.allocator.free(reply_json);
                    self.enqueueStdioServerReply(reply_json);
                }
            }
            return;
        }

        const id_val = parsed.value.object.get("id") orelse return;
        if (id_val != .integer) return;
        const resp_id = id_val.integer;

        self.pending_mutex.lockUncancelable(self.io);
        defer self.pending_mutex.unlock(self.io);

        for (&self.slots) |*slot| {
            if (slot.in_use and !slot.done and slot.id == resp_id) {
                std.debug.assert(slot.response == null);
                slot.response = parsed;
                transferred = true;
                slot.done = true;
                slot.cond.signal(self.io);
                return;
            }
        }
    }

    fn markUpstreamClosed(self: *DaemonMux, msg: []const u8) void {
        self.pending_mutex.lockUncancelable(self.io);
        defer self.pending_mutex.unlock(self.io);

        self.upstream_closed = true;
        if (self.upstream_close_err == null) {
            self.upstream_close_err = self.allocator.dupe(u8, msg) catch null;
        }
        const err_str = self.upstream_close_err orelse msg;
        for (&self.slots) |*slot| {
            if (slot.in_use and !slot.done) {
                slot.done = true;
                if (slot.err_msg == null) {
                    slot.err_msg = self.allocator.dupe(u8, err_str) catch null;
                }
                slot.cond.broadcast(self.io);
            }
        }
    }
};

fn testCloseFd(fd: std.posix.fd_t) void {
    _ = std.posix.system.close(fd);
}

fn testWriteAllFd(fd: std.posix.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = std.posix.system.write(fd, data[off..].ptr, data.len - off);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return error.WriteFailed;
                off += n;
            },
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

fn testCreatePipeMux(allocator: Allocator, io: Io) !struct {
    mux: *DaemonMux,
    stdin_read_fd: std.posix.fd_t,
    stdout_write_fd: std.posix.fd_t,
} {
    var stdin_fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.pipe(&stdin_fds)));
    errdefer {
        testCloseFd(stdin_fds[0]);
        testCloseFd(stdin_fds[1]);
    }
    var stdout_fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.pipe(&stdout_fds)));
    errdefer {
        testCloseFd(stdout_fds[0]);
        testCloseFd(stdout_fds[1]);
    }

    try native.exec.process.setNonBlocking(stdin_fds[1]);

    const mux = try allocator.create(DaemonMux);
    errdefer allocator.destroy(mux);
    const owned_name = try allocator.dupe(u8, "pipe-test");
    errdefer allocator.free(owned_name);

    mux.* = .{
        .allocator = allocator,
        .io = io,
        .name = owned_name,
        .upstream = .{
            .stdio = .{
                .allocator = allocator,
                .io = io,
                .child = .{
                    .id = null,
                    .thread_handle = if (builtin.os.tag == .windows) undefined else {},
                    .stdin = .{ .handle = stdin_fds[1], .flags = .{ .nonblocking = true } },
                    .stdout = .{ .handle = stdout_fds[0], .flags = .{ .nonblocking = false } },
                    .stderr = null,
                    .request_resource_usage_statistics = false,
                },
            },
        },
    };
    mux.reader_thread = try std.Thread.spawn(.{}, DaemonMux.readerThreadMain, .{mux});

    return .{
        .mux = mux,
        .stdin_read_fd = stdin_fds[0],
        .stdout_write_fd = stdout_fds[1],
    };
}

test "DaemonMux: requestStdio honors deadline on paused pipe (0 bytes keeps stream alive; partial write poisons transport)" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const h = try testCreatePipeMux(gpa, io);
    var stdin_read_open = true;
    var stdout_write_open = true;
    defer {
        if (stdout_write_open) testCloseFd(h.stdout_write_fd);
        if (stdin_read_open) testCloseFd(h.stdin_read_fd);
        h.mux.destroy();
    }

    // 1. Pre-fill stdin pipe to capacity so write() immediately returns EAGAIN (0 bytes written).
    const stdin_fd = h.mux.upstream.stdio.child.stdin.?.handle;
    const fill_chunk: [4096]u8 = @splat('Z');
    var filled_bytes: usize = 0;
    while (true) {
        switch (DaemonMux.writeNonBlockingOnce(stdin_fd, &fill_chunk)) {
            .wrote => |n| filled_bytes += n,
            .would_block => break,
            .broken => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(filled_bytes > 0);

    // requestStdio must hit error.Timeout cleanly without hanging or poisoning the stream.
    var err_detail: ?[]u8 = null;
    defer if (err_detail) |d| gpa.free(d);
    const t0 = Io.Clock.awake.now(io);
    try std.testing.expectError(error.Timeout, h.mux.request(gpa, "ping", null, 60, &err_detail));
    const elapsed_0_ms: i64 = @intCast(@divTrunc(t0.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
    try std.testing.expect(elapsed_0_ms < 1_000);
    try std.testing.expect(err_detail != null);
    try std.testing.expect(!h.mux.isDead());
    try std.testing.expect(h.mux.upstream.stdio.child.stdin != null);

    // Drain the pre-filled bytes from the paused pipe, then verify a normal request still succeeds.
    var drained: usize = 0;
    var drain_buf: [4096]u8 = undefined;
    while (drained < filled_bytes) {
        const want = @min(drain_buf.len, filled_bytes - drained);
        const n = try std.posix.read(h.stdin_read_fd, drain_buf[0..want]);
        try std.testing.expect(n > 0);
        drained += n;
    }

    const Responder = struct {
        read_fd: std.posix.fd_t,
        write_fd: std.posix.fd_t,
        fn run(ctx: *@This()) void {
            var buf: [4096]u8 = undefined;
            var total: usize = 0;
            while (total < buf.len) {
                const n = std.posix.read(ctx.read_fd, buf[total..]) catch return;
                if (n == 0) return;
                total += n;
                if (std.mem.indexOfScalar(u8, buf[0..total], '\n') != null) break;
            }
            const reply = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"recovered\":true}}\n";
            testWriteAllFd(ctx.write_fd, reply) catch {};
        }
    };
    var resp_ctx = Responder{ .read_fd = h.stdin_read_fd, .write_fd = h.stdout_write_fd };
    const resp_th = try std.Thread.spawn(.{}, Responder.run, .{&resp_ctx});
    defer resp_th.join();

    var recovered = try h.mux.request(gpa, "ping", null, 2_000, null);
    defer recovered.deinit();
    try std.testing.expectEqual(true, json_util.getBool(recovered.value, "recovered") orelse false);

    // 2. Now pause reading again and send a payload much larger than OS pipe capacity so
    //    partial bytes (>0) are written before EAGAIN -> must time out AND poison transport.
    const big_payload = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(big_payload);
    @memset(big_payload, 'A');
    var params_obj: json_util.ObjectMap = .empty;
    defer params_obj.deinit(gpa);
    try params_obj.put(gpa, "blob", .{ .string = big_payload });

    var err_detail2: ?[]u8 = null;
    defer if (err_detail2) |d| gpa.free(d);
    const t1 = Io.Clock.awake.now(io);
    try std.testing.expectError(error.Timeout, h.mux.request(gpa, "big_write", .{ .object = params_obj }, 60, &err_detail2));
    const elapsed_1_ms: i64 = @intCast(@divTrunc(t1.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
    try std.testing.expect(elapsed_1_ms < 1_000);
    try std.testing.expect(h.mux.isDead());
    try std.testing.expect(h.mux.upstream.stdio.child.stdin == null);

    // Subsequent caller must immediately observe ServerExited rather than corrupting framing.
    var err_detail3: ?[]u8 = null;
    defer if (err_detail3) |d| gpa.free(d);
    try std.testing.expectError(error.ServerExited, h.mux.request(gpa, "after_poison", null, 2_000, &err_detail3));
    try std.testing.expect(err_detail3 != null);

    testCloseFd(h.stdout_write_fd);
    stdout_write_open = false;
    testCloseFd(h.stdin_read_fd);
    stdin_read_open = false;
}

test "DaemonMux: requestStdio honors deadline against stalled real stdio child" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const stall_script =
        \\IFS= read -r line
        \\id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18"}}\n' "$id"
        \\sleep 30
    ;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();

    var spec = ServerSpec{
        .command = try gpa.dupe(u8, "/bin/sh"),
        .args = blk: {
            var a = try gpa.alloc([]u8, 2);
            a[0] = try gpa.dupe(u8, "-c");
            a[1] = try gpa.dupe(u8, stall_script);
            break :blk a;
        },
    };
    defer spec.deinit(gpa);

    const mux = try DaemonMux.create(gpa, io, "stalled-child", &spec, &env_map, 5_000, null);
    defer mux.destroy();

    const big_payload = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(big_payload);
    @memset(big_payload, 'B');
    var args_obj: json_util.ObjectMap = .empty;
    defer args_obj.deinit(gpa);
    try args_obj.put(gpa, "data", .{ .string = big_payload });

    var err_detail: ?[]u8 = null;
    defer if (err_detail) |d| gpa.free(d);
    const start_ts = Io.Clock.awake.now(io);
    try std.testing.expectError(error.Timeout, mux.callTool(gpa, "stall", .{ .object = args_obj }, 80, &err_detail));
    const elapsed_ms: i64 = @intCast(@divTrunc(start_ts.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms));
    try std.testing.expect(elapsed_ms < 1_000);
    try std.testing.expect(mux.isDead());
}

test "DaemonMux: direct parsed reply ownership leaks nothing across matched, error, abandoned, parse-error, and shutdown paths" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const h = try testCreatePipeMux(gpa, io);
    defer {
        testCloseFd(h.stdout_write_fd);
        testCloseFd(h.stdin_read_fd);
        h.mux.destroy();
    }

    // Feed non-JSON garbage, non-object JSON, and unsolicited reply before real requests.
    const noise = "not valid json\n[1,2,3]\n{\"jsonrpc\":\"2.0\",\"id\":9999,\"result\":{\"unmatched\":true}}\n";
    try testWriteAllFd(h.stdout_write_fd, noise);

    // 1. Matched success reply (id = 1).
    const ok_sender = struct {
        write_fd: std.posix.fd_t,
        io: Io,
        fn run(ctx: *@This()) void {
            ctx.io.sleep(.fromMilliseconds(15), .awake) catch {};
            testWriteAllFd(ctx.write_fd, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"nested\":{\"msg\":\"zero-double-parse\"}}}\n") catch {};
        }
    };
    var s1 = ok_sender{ .write_fd = h.stdout_write_fd, .io = io };
    const th1 = try std.Thread.spawn(.{}, ok_sender.run, .{&s1});
    var ok_res = try h.mux.request(gpa, "ok_method", null, 2_000, null);
    th1.join();
    defer ok_res.deinit();
    const nested = json_util.getObject(ok_res.value, "nested").?;
    try std.testing.expectEqualStrings("zero-double-parse", json_util.getString(.{ .object = nested }, "msg").?);

    // 2. Matched JSON-RPC error reply (id = 2) -> must return McpServerError and free parsed reply.
    const err_sender = struct {
        write_fd: std.posix.fd_t,
        io: Io,
        fn run(ctx: *@This()) void {
            ctx.io.sleep(.fromMilliseconds(15), .awake) catch {};
            testWriteAllFd(ctx.write_fd, "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32001,\"message\":\"server exploded\"}}\n") catch {};
        }
    };
    var s2 = err_sender{ .write_fd = h.stdout_write_fd, .io = io };
    const th2 = try std.Thread.spawn(.{}, err_sender.run, .{&s2});
    var err_detail: ?[]u8 = null;
    defer if (err_detail) |d| gpa.free(d);
    try std.testing.expectError(error.McpServerError, h.mux.request(gpa, "err_method", null, 2_000, &err_detail));
    th2.join();
    try std.testing.expectEqualStrings("server exploded", err_detail.?);

    // 3. Timed-out / abandoned slot (id = 3) followed by a late reply after slot release.
    try std.testing.expectError(error.Timeout, h.mux.request(gpa, "slow_method", null, 40, null));
    try testWriteAllFd(h.stdout_write_fd, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"late\":true}}\n");
    io.sleep(.fromMilliseconds(40), .awake) catch {};

    // 4. Pending request woken by beginShutdown() (id = 4).
    const ShutdownTrigger = struct {
        mux: *DaemonMux,
        io: Io,
        fn run(ctx: *@This()) void {
            ctx.io.sleep(.fromMilliseconds(25), .awake) catch {};
            ctx.mux.beginShutdown();
        }
    };
    var st = ShutdownTrigger{ .mux = h.mux, .io = io };
    const th4 = try std.Thread.spawn(.{}, ShutdownTrigger.run, .{&st});
    var shut_detail: ?[]u8 = null;
    defer if (shut_detail) |d| gpa.free(d);
    try std.testing.expectError(error.ServerExited, h.mux.request(gpa, "shutdown_method", null, 5_000, &shut_detail));
    th4.join();
    try std.testing.expect(shut_detail != null);
}
