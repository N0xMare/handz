const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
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

        var hdrs: std.ArrayList(KV) = .empty;
        errdefer {
            for (hdrs.items) |*kv| kv.deinit(allocator);
            hdrs.deinit(allocator);
        }
        for (spec.headers) |kv| {
            try hdrs.ensureUnusedCapacity(allocator, 1);
            const k = try allocator.dupe(u8, kv.key);
            errdefer allocator.free(k);
            const v = try config.expandEnvVars(allocator, kv.value, environ_map);
            hdrs.appendAssumeCapacity(.{ .key = k, .value = v });
        }

        const shared_http: ?*http_mod.SharedSessionTransport = if (comptime build_options.enable_net) blk: {
            const tr = try allocator.create(http_mod.SharedSessionTransport);
            tr.* = http_mod.SharedSessionTransport.init(allocator, io, environ_map);
            break :blk tr;
        } else null;
        errdefer if (comptime build_options.enable_net) {
            if (shared_http) |tr| {
                tr.deinit();
                allocator.destroy(tr);
            }
        };

        return .{
            .url = url,
            .headers = try hdrs.toOwnedSlice(allocator),
            .environ_map = environ_map,
            .shared_http = shared_http,
        };
    }

    fn deinit(self: *HttpMuxState, allocator: Allocator) void {
        if (comptime build_options.enable_net) {
            if (self.shared_http) |tr| {
                tr.deinit();
                allocator.destroy(tr);
                self.shared_http = null;
            }
        }
        self.active_guards.deinit(allocator);
        allocator.free(self.url);
        for (self.headers) |*kv| kv.deinit(allocator);
        if (self.headers.len > 0) allocator.free(self.headers);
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

    fn createTransport(self: *HttpMuxState, allocator: Allocator, io: Io, timeout_s: f64) !HttpTransport {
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
            timeout_s,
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
        timeout_s: f64,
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

        try self.initialize(timeout_s, err_detail);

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

    fn initialize(self: *DaemonMux, timeout_s: f64, err_detail: ?*?[]u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var client_info: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &client_info, "name", config.CLIENT_NAME);
        try json_util.putString(aa, &client_info, "version", config.CLIENT_VERSION);

        var params: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &params, "protocolVersion", config.PROTOCOL_VERSION);
        try json_util.putValue(aa, &params, "capabilities", json_util.newObject());
        try json_util.putValue(aa, &params, "clientInfo", .{ .object = client_info });

        var hello = try self.request(self.allocator, "initialize", .{ .object = params }, timeout_s, err_detail);
        defer hello.deinit();

        const init_notif = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";
        switch (self.upstream) {
            .http => |*hs| {
                const pv = json_util.getString(hello.value, "protocolVersion") orelse config.PROTOCOL_VERSION;
                try hs.setProtocolVersion(self.allocator, self.io, if (pv.len > 0) pv else config.PROTOCOL_VERSION);
                try self.notifyHttp(self.allocator, init_notif, timeout_s, err_detail);
            },
            .stdio => {
                try self.sendStdioRaw(init_notif);
            },
        }
    }

    pub fn request(
        self: *DaemonMux,
        allocator: Allocator,
        method: []const u8,
        params: ?Value,
        timeout_s: f64,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        return switch (self.upstream) {
            .stdio => self.requestStdio(allocator, method, params, timeout_s, err_detail),
            .http => self.requestHttp(allocator, method, params, timeout_s, err_detail),
        };
    }

    pub fn listTools(
        self: *DaemonMux,
        allocator: Allocator,
        timeout_s: f64,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        const out_arena = try allocator.create(std.heap.ArenaAllocator);
        out_arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer {
            out_arena.deinit();
            allocator.destroy(out_arena);
        }
        const out_a = out_arena.allocator();

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        var all_tools = json_util.Array.init(out_a);
        var seen_cursors = std.StringHashMap(void).init(sa);
        var cursor: ?[]u8 = null;

        var page_idx: usize = 0;
        while (page_idx < config.MAX_TOOLS_PAGES) : (page_idx += 1) {
            var params_val: ?Value = null;
            if (cursor) |c| {
                var p: json_util.ObjectMap = .empty;
                try json_util.putString(sa, &p, "cursor", c);
                params_val = .{ .object = p };
            }

            var page = try self.request(allocator, "tools/list", params_val, timeout_s, err_detail);
            defer page.deinit();

            if (json_util.getArray(page.value, "tools")) |tools_slice| {
                for (tools_slice) |t| {
                    if (t != .object) continue;
                    const tname = json_util.getString(t, "name") orelse continue;
                    if (tname.len == 0) continue;
                    try all_tools.append(try json_util.clone(out_a, t));
                }
            }

            const next_val = if (page.value == .object) page.value.object.get("nextCursor") else null;
            if (next_val == null or next_val.? == .null) {
                return .{
                    .arena = out_arena,
                    .value = .{ .array = all_tools },
                };
            }
            if (next_val.? != .string) {
                config.setErrDetail(allocator, err_detail, "the server returned an invalid or repeated tools/list cursor");
                return error.McpProtocolError;
            }
            const next_cursor = next_val.?.string;
            if (next_cursor.len == 0) {
                return .{
                    .arena = out_arena,
                    .value = .{ .array = all_tools },
                };
            }
            if (seen_cursors.contains(next_cursor)) {
                config.setErrDetail(allocator, err_detail, "the server returned an invalid or repeated tools/list cursor");
                return error.McpProtocolError;
            }
            const owned_cursor = try sa.dupe(u8, next_cursor);
            try seen_cursors.put(owned_cursor, {});
            cursor = owned_cursor;
        }

        config.setErrDetail(allocator, err_detail, "the server's tool list exceeded 50 pages; the list is incomplete");
        return error.McpProtocolError;
    }

    pub fn callTool(
        self: *DaemonMux,
        allocator: Allocator,
        tool_name: []const u8,
        arguments: Value,
        timeout_s: f64,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var params: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &params, "name", tool_name);
        try json_util.putValue(aa, &params, "arguments", try json_util.clone(aa, arguments));

        return self.request(allocator, "tools/call", .{ .object = params }, timeout_s, err_detail);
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
        timeout_s: f64,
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
        const timeout_ns: i96 = @intFromFloat(@max(0.01, timeout_s) * @as(f64, @floatFromInt(std.time.ns_per_s)));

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
                    if (std.fmt.allocPrint(allocator, "no answer from the server in {d:.1} seconds", .{timeout_s})) |m| {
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

    fn notifyHttp(self: *DaemonMux, allocator: Allocator, notif_json: []const u8, timeout_s: f64, err_detail: ?*?[]u8) !void {
        var guard: http_mod.SocketGuard = .{};
        self.upstream.http.registerGuard(self.allocator, self.io, &guard) catch |err| {
            if (err == error.ServerExited) config.setErrDetail(allocator, err_detail, "daemon shutting down");
            return err;
        };
        defer self.upstream.http.unregisterGuard(self.io, &guard);

        var ht = try self.upstream.http.createTransport(self.allocator, self.io, timeout_s);
        defer ht.deinit();
        ht.socket_guard = &guard;

        ht.send(notif_json, null) catch |err| {
            if (ht.last_error) |e| config.setErrDetail(allocator, err_detail, e);
            return err;
        };
        if (ht.session_id) |sid| {
            self.upstream.http.updateSessionId(self.allocator, self.io, sid);
        }
    }

    fn requestHttp(
        self: *DaemonMux,
        allocator: Allocator,
        method: []const u8,
        params: ?Value,
        timeout_s: f64,
        err_detail: ?*?[]u8,
    ) !std.json.Parsed(Value) {
        const start_ts = Io.Clock.awake.now(self.io);
        const timeout_ns: i96 = @intFromFloat(@max(0.01, timeout_s) * @as(f64, @floatFromInt(std.time.ns_per_s)));

        const wanted_id = self.next_id.fetchAdd(1, .monotonic) + 1;
        const req_json = try config.encodeJsonRpcRequest(allocator, wanted_id, method, params);
        defer allocator.free(req_json);

        var guard: http_mod.SocketGuard = .{};
        self.upstream.http.registerGuard(self.allocator, self.io, &guard) catch |err| {
            if (err == error.ServerExited) config.setErrDetail(allocator, err_detail, "daemon shutting down");
            return err;
        };
        defer self.upstream.http.unregisterGuard(self.io, &guard);

        var ht = try self.upstream.http.createTransport(self.allocator, self.io, timeout_s);
        defer ht.deinit();
        ht.socket_guard = &guard;

        ht.send(req_json, wanted_id) catch |err| {
            if (ht.last_error) |e| config.setErrDetail(allocator, err_detail, e);
            return err;
        };
        if (ht.session_id) |sid| {
            self.upstream.http.updateSessionId(self.allocator, self.io, sid);
        }

        var skipped: usize = 0;
        while (true) {
            if (self.shutting_down.load(.seq_cst)) {
                config.setErrDetail(allocator, err_detail, "daemon shutting down");
                return error.Cancelled;
            }
            if (start_ts.untilNow(self.io, .awake).nanoseconds >= timeout_ns) {
                config.setErrDetail(allocator, err_detail, "no answer from the server before deadline");
                return error.Timeout;
            }
            var msg = ht.receive(allocator) catch |err| {
                if (ht.last_error) |e| config.setErrDetail(allocator, err_detail, e);
                return err;
            };
            var keep_msg = false;
            defer if (!keep_msg) msg.deinit();

            if (msg.value == .object) {
                if (msg.value.object.get("method")) |mval| {
                    if (msg.value.object.get("id")) |srv_id| {
                        if (srv_id != .null) {
                            const srv_method = if (mval == .string) mval.string else "";
                            const reply_json = try config.encodeServerReply(allocator, srv_id, std.mem.eql(u8, srv_method, "ping"));
                            defer allocator.free(reply_json);
                            ht.send(reply_json, null) catch |err| {
                                if (ht.last_error) |e| config.setErrDetail(allocator, err_detail, e);
                                return err;
                            };
                            if (ht.session_id) |sid| {
                                self.upstream.http.updateSessionId(self.allocator, self.io, sid);
                            }
                        }
                    }
                } else if (msg.value.object.get("id")) |id_val| {
                    if (id_val == .integer and id_val.integer == wanted_id) {
                        const out = try config.unwrapJsonRpcResult(allocator, &msg, err_detail);
                        keep_msg = true;
                        return out;
                    }
                }
            }

            skipped += 1;
            if (skipped >= config.MAX_SKIPPED_MESSAGES) {
                config.setErrDetail(allocator, err_detail, "server sent too many unrelated messages before replying");
                return error.McpProtocolError;
            }
        }
    }

    fn readerThreadMain(self: *DaemonMux) void {
        const st = &self.upstream.stdio;
        var line_overflow = false;

        while (!self.shutting_down.load(.seq_cst)) {
            if (self.hasPendingReplies()) {
                self.tryFlushPendingServerReplies();
            }
            if (st.stdout_eof) break;

            const stdout_file = st.child.stdout orelse {
                st.stdout_eof = true;
                break;
            };

            var fds: [2]std.posix.pollfd = undefined;
            var nfds: usize = 0;
            fds[nfds] = .{
                .fd = stdout_file.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            };
            nfds += 1;

            var stderr_idx: ?usize = null;
            if (!st.stderr_eof) {
                if (st.child.stderr) |se| {
                    stderr_idx = nfds;
                    fds[nfds] = .{
                        .fd = se.handle,
                        .events = std.posix.POLL.IN,
                        .revents = 0,
                    };
                    nfds += 1;
                }
            }

            const poll_ms: i32 = if (self.hasPendingReplies()) 2 else 25;
            const ready = std.posix.poll(fds[0..nfds], poll_ms) catch 0;
            if (ready == 0) continue;

            if (stderr_idx) |si| {
                const rev = fds[si].revents;
                if ((rev & std.posix.POLL.NVAL) != 0) {
                    st.stderr_eof = true;
                } else if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                    var tmp: [4096]u8 = undefined;
                    const n = std.posix.read(fds[si].fd, &tmp) catch 0;
                    if (n == 0) {
                        st.stderr_eof = true;
                    } else {
                        st.appendErrTail(tmp[0..n]);
                    }
                }
            }

            const out_rev = fds[0].revents;
            if ((out_rev & std.posix.POLL.NVAL) != 0) {
                st.stdout_eof = true;
                break;
            }
            if ((out_rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                var tmp: [8192]u8 = undefined;
                const n = std.posix.read(fds[0].fd, &tmp) catch 0;
                if (n == 0) {
                    st.stdout_eof = true;
                    break;
                }
                if (st.read_buf.items.len + n > config.MAX_LINE_BYTES) {
                    line_overflow = true;
                    st.stdout_eof = true;
                    break;
                }
                st.read_buf.appendSlice(self.allocator, tmp[0..n]) catch {
                    st.stdout_eof = true;
                    break;
                };
                self.drainStdioBufferedLines();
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

            st.drainStderrBriefly();
            const said = st.saidSuffix(self.allocator);
            defer self.allocator.free(said);

            var close_msg: ?[]u8 = null;
            if (line_overflow) {
                close_msg = self.allocator.dupe(u8, "server output line exceeded maximum length") catch null;
            } else if (st.child.id) |pid| {
                var tries: usize = 0;
                while (tries < 5) : (tries += 1) {
                    if (config.tryWaitChildPosix(pid)) |raw_status| {
                        // Record reap without touching child.stdin (owned by send_mutex/shutdown).
                        st.child.id = null;
                        if (std.posix.W.IFEXITED(raw_status)) {
                            const code = std.posix.W.EXITSTATUS(raw_status);
                            close_msg = std.fmt.allocPrint(self.allocator, "the server stopped (exit status {d}){s}", .{ code, said }) catch null;
                        } else {
                            close_msg = std.fmt.allocPrint(self.allocator, "the server stopped unexpectedly{s}", .{said}) catch null;
                        }
                        break;
                    }
                    // Best-effort short poll sleep while checking child exit status.
                    self.io.sleep(.fromMilliseconds(15), .awake) catch {};
                }
            }
            if (close_msg == null) {
                close_msg = std.fmt.allocPrint(self.allocator, "the server closed its output before replying{s}", .{said}) catch null;
            }
            defer if (close_msg) |m| self.allocator.free(m);

            self.markUpstreamClosed(close_msg orelse "the server closed its output before replying");
            self.upstream_dead.store(true, .seq_cst);
        }
    }

    fn drainStdioBufferedLines(self: *DaemonMux) void {
        const st = &self.upstream.stdio;
        while (std.mem.indexOfScalar(u8, st.read_buf.items, '\n')) |nl| {
            const raw_line = self.allocator.dupe(u8, st.read_buf.items[0..nl]) catch return;
            defer self.allocator.free(raw_line);

            const rest_len = st.read_buf.items.len - (nl + 1);
            if (rest_len > 0) {
                std.mem.copyForwards(u8, st.read_buf.items[0..rest_len], st.read_buf.items[nl + 1 ..]);
            }
            st.read_buf.items.len = rest_len;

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
