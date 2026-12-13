const std = @import("std");
const native = @import("native");
const json_util = @import("core").json_util;
const http_server = @import("../http_server.zig");
const signal_guard = @import("../signal_guard.zig");
const mcp_serve = @import("../mcp_serve.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const store = native.store;
const McpServer = mcp_serve.McpServer;
const writeStderr = http_server.writeStderrBestEffort;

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
    max_concurrent_conns: usize = http_server.MAX_CONCURRENT_CONNS,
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
        const body = http_server.readServerRequestBody(self.allocator, req, mcp_serve.MAX_HTTP_BODY_BYTES) catch |err| switch (err) {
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
            try http_server.respondJsonWithHeaders(
                req,
                .internal_server_error,
                false,
                &.{.{ .name = "Mcp-Session-Id", .value = err_sid }},
                static_err,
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

pub fn resolveBindHost(http_spec: ?[]const u8, host_opt: []const u8) []const u8 {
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

pub fn runHttpMcpServe(
    allocator: Allocator,
    io: Io,
    mcp: *McpServer,
    flags: mcp_serve.McpServeFlags,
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

    var http_srv = try HttpMcpServer.initWithToken(allocator, io, mcp, bind_addr, flags.token_opt);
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
            .{ bind_host, http_srv.port(), mcp_serve.PROTOCOL_VERSION },
        ),
        .ip4 => try std.fmt.allocPrint(
            allocator,
            "hz mcp-serve listening on http://{s}:{d}/mcp (protocol {s})\n",
            .{ bind_host, http_srv.port(), mcp_serve.PROTOCOL_VERSION },
        ),
    };
    defer allocator.free(notice);
    writeStderr(io, notice);

    http_srv.serve();
    return 0;
}
