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

// =============================================================================
// Multiplexed Upstream Dispatcher (`DaemonMux`)
// =============================================================================

const PendingSlot = struct {
    in_use: bool = false,
    id: i64 = 0,
    done: bool = false,
    response_json: ?[]u8 = null,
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

        // Close child stdin under send_mutex so the stdio child sees EOF and exits promptly,
        // or abort all in-flight HTTP upstream sockets immediately so workers unblock.
        switch (self.upstream) {
            .stdio => |*st| {
                self.send_mutex.lockUncancelable(self.io);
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
            if (slot.response_json) |r| self.allocator.free(r);
            if (slot.err_msg) |e| self.allocator.free(e);
            slot.response_json = null;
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
                    try self.mux.sendStdioRaw(config.protocol.INITIALIZED_NOTIFICATION);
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

    fn writeAllWithPollLocked(self: *DaemonMux, stdin_file: Io.File, data: []const u8) !void {
        if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) {
            stdin_file.writeStreamingAll(self.io, data) catch return error.ServerExited;
            return;
        }
        var written: usize = 0;
        while (written < data.len) {
            if (self.shutting_down.load(.seq_cst)) return error.ServerExited;
            switch (writeNonBlockingOnce(stdin_file.handle, data[written..])) {
                .wrote => |n| written += n,
                .would_block => {
                    var pfds = [_]std.posix.pollfd{.{
                        .fd = stdin_file.handle,
                        .events = std.posix.POLL.OUT,
                        .revents = 0,
                    }};
                    const ready = std.posix.poll(&pfds, 50) catch return error.ServerExited;
                    if (ready == 0) continue;
                    if ((pfds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
                        return error.ServerExited;
                    }
                },
                .broken => return error.ServerExited,
            }
        }
    }

    fn hasPendingReplies(self: *const DaemonMux) bool {
        return self.has_in_flight_reply.load(.acquire) or self.pending_reply_count.load(.acquire) > 0;
    }

    fn sendStdioRaw(self: *DaemonMux, message_json: []const u8) !void {
        const line = try std.fmt.allocPrint(self.allocator, "{s}\n", .{message_json});
        defer self.allocator.free(line);

        self.send_mutex.lockUncancelable(self.io);
        defer self.send_mutex.unlock(self.io);

        if (self.shutting_down.load(.seq_cst)) return error.ServerExited;
        const stdin_file = self.upstream.stdio.child.stdin orelse return error.ServerExited;
        try self.drainPendingServerRepliesLocked(stdin_file);
        try self.writeAllWithPollLocked(stdin_file, line);
        try self.drainPendingServerRepliesLocked(stdin_file);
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

    fn drainPendingServerRepliesLocked(self: *DaemonMux, stdin_file: Io.File) !void {
        // First finish any partially-written reply line to preserve JSON-RPC line framing.
        if (self.in_flight_reply) |rem_line| {
            self.writeAllWithPollLocked(stdin_file, rem_line[self.in_flight_offset..]) catch |err| {
                self.clearInFlightReplyLocked();
                self.clearPendingServerReplies();
                return err;
            };
            self.clearInFlightReplyLocked();
        }

        var batch: std.ArrayList([]u8) = .empty;
        {
            self.pending_replies_mutex.lockUncancelable(self.io);
            defer self.pending_replies_mutex.unlock(self.io);
            if (self.pending_server_replies.items.len == 0) return;
            batch = self.pending_server_replies;
            self.pending_server_replies = .empty;
            self.pending_reply_count.store(0, .release);
        }
        defer {
            for (batch.items) |item| self.allocator.free(item);
            batch.deinit(self.allocator);
        }
        for (batch.items) |item| {
            try self.writeAllWithPollLocked(stdin_file, item);
        }
    }

    /// Non-blocking flush invoked by `readerThreadMain` so replies to server-initiated
    /// `ping` / unsupported requests NEVER block `readerThreadMain` on `send_mutex` or a full stdin pipe.
    /// Uses `O_NONBLOCK` + partial-write offset tracking (`in_flight_reply`/`in_flight_offset`).
    fn tryFlushPendingServerReplies(self: *DaemonMux) void {
        if (!self.hasPendingReplies()) return;
        if (self.shutting_down.load(.seq_cst)) return;
        if (!self.send_mutex.tryLock()) return;
        defer self.send_mutex.unlock(self.io);

        if (self.shutting_down.load(.seq_cst)) return;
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
        if (slot.response_json) |r| self.allocator.free(r);
        if (slot.err_msg) |e| self.allocator.free(e);
        slot.response_json = null;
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
                    s.response_json = null;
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

        self.sendStdioRaw(req_json) catch |err| {
            self.pending_mutex.lockUncancelable(self.io);
            const detail = self.upstream_close_err orelse "the server stopped";
            config.setErrDetail(allocator, err_detail, detail);
            self.pending_mutex.unlock(self.io);
            return err;
        };

        const start_ts = Io.Clock.awake.now(self.io);
        const timeout_ns = config.timeoutMsToNs(timeout_ms);

        var resp_json: ?[]u8 = null;
        var slot_err: ?[]u8 = null;
        defer if (resp_json) |r| self.allocator.free(r);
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
                const elapsed_ns = start_ts.untilNow(self.io, .awake).nanoseconds;
                if (elapsed_ns >= timeout_ns) {
                    const secs = @as(f64, @floatFromInt(timeout_ms)) / 1000.0;
                    if (std.fmt.allocPrint(allocator, "no answer from the server in {d:.1} seconds", .{secs})) |m| {
                        config.setErrDetailOwned(allocator, err_detail, m);
                    } else |_| {
                        // OOM formatting timeout message; caller falls back to @errorName(error.Timeout).
                    }
                    return error.Timeout;
                }
                const rem_ns: i64 = @intCast(@min(timeout_ns - elapsed_ns, @as(i96, 250 * std.time.ns_per_ms)));
                // Periodic timeout wakes waiter to re-check deadline and shutdown state.
                slot.cond.waitTimeout(self.io, &self.pending_mutex, .{
                    .duration = .{ .raw = .fromNanoseconds(@max(rem_ns, 1)), .clock = .awake },
                }) catch {};
            }

            resp_json = slot.response_json;
            slot.response_json = null;
            slot_err = slot.err_msg;
            slot.err_msg = null;
        }

        if (slot_err) |emsg| {
            config.setErrDetail(allocator, err_detail, emsg);
            return error.ServerExited;
        }

        const raw = resp_json orelse {
            config.setErrDetail(allocator, err_detail, "out of memory receiving MCP response");
            return error.OutOfMemory;
        };

        return config.parseJsonRpcResult(allocator, raw, err_detail);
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
        defer parsed.deinit();

        if (parsed.value != .object) {
            self.upstream.stdio.appendErrTail(trimmed);
            self.upstream.stdio.appendErrTail("\n");
            return;
        }

        // Server-initiated request or notification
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
                slot.response_json = self.allocator.dupe(u8, trimmed) catch null;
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
