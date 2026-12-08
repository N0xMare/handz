const std = @import("std");
const core = @import("core");
const native = @import("native");
const config = @import("config.zig");
const http_server = @import("../http_server.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const Value = config.Value;
const http_mod = native.http;
const KV = config.KV;
const ServerSpec = config.ServerSpec;

// =============================================================================
// Stdio Transport
// =============================================================================

pub const StdioTransport = struct {
    allocator: Allocator,
    io: Io,
    child: std.process.Child,
    read_buf: std.ArrayList(u8) = .empty,
    err_tail: std.ArrayList(u8) = .empty,
    stdout_eof: bool = false,
    stderr_eof: bool = false,
    last_error: ?[]u8 = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        spec: *const ServerSpec,
        environ_map: ?*const std.process.Environ.Map,
    ) !StdioTransport {
        const command = spec.command orelse return error.InvalidServerSpec;

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.ensureTotalCapacity(allocator, 1 + spec.args.len);
        try argv.append(allocator, command);
        for (spec.args) |a| try argv.append(allocator, a);

        var owned_env: ?std.process.Environ.Map = null;
        defer if (owned_env) |*em| em.deinit();

        const spawn_env: ?*const std.process.Environ.Map = if (spec.env.len > 0) blk: {
            var map = try config.cloneOrFallbackEnv(allocator, io, environ_map);
            errdefer map.deinit();
            for (spec.env) |kv| {
                const expanded = try config.expandEnvVars(allocator, kv.value, environ_map);
                defer allocator.free(expanded);
                if (std.process.Environ.Map.validateKeyForPut(kv.key)) {
                    try map.put(kv.key, expanded);
                }
            }
            owned_env = map;
            break :blk &owned_env.?;
        } else environ_map;

        const spawn_cwd: std.process.Child.Cwd = if (spec.cwd) |c|
            .{ .path = c }
        else
            .inherit;

        const child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = spawn_cwd,
            .environ_map = spawn_env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });

        return .{
            .allocator = allocator,
            .io = io,
            .child = child,
        };
    }

    pub fn deinit(self: *StdioTransport) void {
        self.closeChild();
        self.read_buf.deinit(self.allocator);
        self.err_tail.deinit(self.allocator);
        if (self.last_error) |e| self.allocator.free(e);
        self.last_error = null;
    }

    fn setError(self: *StdioTransport, msg: []u8) void {
        if (self.last_error) |old| self.allocator.free(old);
        self.last_error = msg;
    }

    pub fn appendErrTail(self: *StdioTransport, data: []const u8) void {
        if (data.len == 0) return;
        self.err_tail.appendSlice(self.allocator, data) catch return;
        if (self.err_tail.items.len > config.MAX_ERR_TAIL_BYTES * 2) {
            const drop = self.err_tail.items.len - config.MAX_ERR_TAIL_BYTES;
            std.mem.copyForwards(u8, self.err_tail.items[0..config.MAX_ERR_TAIL_BYTES], self.err_tail.items[drop..]);
            self.err_tail.items.len = config.MAX_ERR_TAIL_BYTES;
        }
    }

    pub fn saidSuffix(self: *const StdioTransport, allocator: Allocator) []u8 {
        const trimmed = std.mem.trim(u8, self.err_tail.items, " \t\r\n");
        if (trimmed.len == 0) return allocator.dupe(u8, "") catch &.{};
        const start = if (trimmed.len > config.MAX_ERR_TAIL_BYTES) trimmed.len - config.MAX_ERR_TAIL_BYTES else 0;
        return std.fmt.allocPrint(allocator, "; it said:\n{s}", .{trimmed[start..]}) catch (allocator.dupe(u8, "") catch &.{});
    }

    pub fn send(self: *StdioTransport, message_json: []const u8) !void {
        const stdin_file = self.child.stdin orelse {
            self.drainStderrBriefly();
            const said = self.saidSuffix(self.allocator);
            defer self.allocator.free(said);
            self.setError(try std.fmt.allocPrint(self.allocator, "the server stopped{s}", .{said}));
            return error.ServerExited;
        };

        const line = try std.fmt.allocPrint(self.allocator, "{s}\n", .{message_json});
        defer self.allocator.free(line);

        stdin_file.writeStreamingAll(self.io, line) catch {
            self.drainStderrBriefly();
            const said = self.saidSuffix(self.allocator);
            defer self.allocator.free(said);
            self.setError(try std.fmt.allocPrint(self.allocator, "the server stopped{s}", .{said}));
            return error.ServerExited;
        };
    }

    pub fn receive(self: *StdioTransport, allocator: Allocator, timeout_s: f64) !std.json.Parsed(Value) {
        const start_ts = Io.Clock.awake.now(self.io);
        const timeout_ns: i96 = @intFromFloat(@max(0.01, timeout_s) * @as(f64, @floatFromInt(std.time.ns_per_s)));

        while (true) {
            if (try self.popBufferedJsonLine(allocator)) |parsed| {
                return parsed;
            }

            if (self.stdout_eof) {
                // Check any trailing line without newline before EOF.
                if (self.read_buf.items.len > 0) {
                    const tail = std.mem.trim(u8, self.read_buf.items, " \t\r\n");
                    defer self.read_buf.clearRetainingCapacity();
                    if (tail.len > 0) {
                        if (json_util.parse(allocator, tail)) |parsed| {
                            if (parsed.value == .object) return parsed;
                            var p = parsed;
                            p.deinit();
                        } else |_| {
                            // Non-JSON trailing stdout noise; record in diagnostics below.
                        }
                        self.appendErrTail(tail);
                        self.appendErrTail("\n");
                    }
                }
                self.drainStderrBriefly();
                const said = self.saidSuffix(self.allocator);
                defer self.allocator.free(said);

                if (self.child.id) |pid| {
                    // Brief non-blocking wait to see exit status if it already exited.
                    var tries: usize = 0;
                    while (tries < 5) : (tries += 1) {
                        if (config.tryWaitChildPosix(pid)) |raw_status| {
                            self.cleanupChildAfterReap();
                            if (std.posix.W.IFEXITED(raw_status)) {
                                const code = std.posix.W.EXITSTATUS(raw_status);
                                self.setError(try std.fmt.allocPrint(self.allocator, "the server stopped (exit status {d}){s}", .{ code, said }));
                            } else {
                                self.setError(try std.fmt.allocPrint(self.allocator, "the server stopped unexpectedly{s}", .{said}));
                            }
                            return error.ServerExited;
                        }
                        // Best-effort short poll sleep while checking child exit status.
                        self.io.sleep(.fromMilliseconds(15), .awake) catch {};
                    }
                }
                self.setError(try std.fmt.allocPrint(self.allocator, "the server closed its output before replying{s}", .{said}));
                return error.ServerExited;
            }

            const elapsed_ns = start_ts.untilNow(self.io, .awake).nanoseconds;
            if (elapsed_ns >= timeout_ns) {
                self.drainStderrNonBlocking();
                const said = self.saidSuffix(self.allocator);
                defer self.allocator.free(said);
                self.setError(try std.fmt.allocPrint(self.allocator, "no answer from the server in {d:.1} seconds{s}", .{ timeout_s, said }));
                return error.Timeout;
            }

            const remaining_ms_i64: i64 = @intCast(@divTrunc(timeout_ns - elapsed_ns, std.time.ns_per_ms));
            const poll_ms: i32 = @intCast(@max(@as(i64, 1), @min(remaining_ms_i64, 1000)));

            const stdout_file = self.child.stdout orelse {
                self.stdout_eof = true;
                continue;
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
            if (!self.stderr_eof) {
                if (self.child.stderr) |se| {
                    stderr_idx = nfds;
                    fds[nfds] = .{
                        .fd = se.handle,
                        .events = std.posix.POLL.IN,
                        .revents = 0,
                    };
                    nfds += 1;
                }
            }

            const ready = std.posix.poll(fds[0..nfds], poll_ms) catch 0;
            if (ready == 0) continue;

            if (stderr_idx) |si| {
                const rev = fds[si].revents;
                if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                    var tmp: [4096]u8 = undefined;
                    const n = std.posix.read(fds[si].fd, &tmp) catch 0;
                    if (n == 0) {
                        self.stderr_eof = true;
                    } else {
                        self.appendErrTail(tmp[0..n]);
                    }
                }
            }

            const out_rev = fds[0].revents;
            if ((out_rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                var tmp: [8192]u8 = undefined;
                const n = std.posix.read(fds[0].fd, &tmp) catch 0;
                if (n == 0) {
                    self.stdout_eof = true;
                } else {
                    if (self.read_buf.items.len + n > config.MAX_LINE_BYTES) {
                        self.setError(try self.allocator.dupe(u8, "server output line exceeded maximum length"));
                        return error.McpProtocolError;
                    }
                    try self.read_buf.appendSlice(self.allocator, tmp[0..n]);
                }
            }
        }
    }

    fn popBufferedJsonLine(self: *StdioTransport, allocator: Allocator) !?std.json.Parsed(Value) {
        while (std.mem.indexOfScalar(u8, self.read_buf.items, '\n')) |nl| {
            const raw_line = try self.allocator.dupe(u8, self.read_buf.items[0..nl]);
            defer self.allocator.free(raw_line);

            const rest_len = self.read_buf.items.len - (nl + 1);
            if (rest_len > 0) {
                std.mem.copyForwards(u8, self.read_buf.items[0..rest_len], self.read_buf.items[nl + 1 ..]);
            }
            self.read_buf.items.len = rest_len;

            const trimmed = std.mem.trim(u8, raw_line, " \t\r");
            if (trimmed.len == 0) continue;

            if (json_util.parse(allocator, trimmed)) |parsed| {
                if (parsed.value == .object) return parsed;
                var p = parsed;
                p.deinit();
            } else |_| {
                // Non-JSON line printed by server on stdout -> record in diagnostics below.
            }

            self.appendErrTail(trimmed);
            self.appendErrTail("\n");
        }
        return null;
    }

    pub fn drainStderrNonBlocking(self: *StdioTransport) void {
        if (self.stderr_eof) return;
        const se = self.child.stderr orelse return;
        var fds = [_]std.posix.pollfd{.{
            .fd = se.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        var rounds: usize = 0;
        while (rounds < 8) : (rounds += 1) {
            const ready = std.posix.poll(&fds, 0) catch break;
            if (ready == 0) break;
            var tmp: [4096]u8 = undefined;
            const n = std.posix.read(se.handle, &tmp) catch {
                self.stderr_eof = true;
                break;
            };
            if (n == 0) {
                self.stderr_eof = true;
                break;
            }
            self.appendErrTail(tmp[0..n]);
        }
    }

    pub fn drainStderrBriefly(self: *StdioTransport) void {
        if (self.stderr_eof) return;
        const se = self.child.stderr orelse return;
        var fds = [_]std.posix.pollfd{.{
            .fd = se.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 20) catch return;
        if (ready == 0) return;
        self.drainStderrNonBlocking();
    }

    fn cleanupChildAfterReap(self: *StdioTransport) void {
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }
        if (self.child.stdout) |f| {
            f.close(self.io);
            self.child.stdout = null;
        }
        if (self.child.stderr) |f| {
            f.close(self.io);
            self.child.stderr = null;
        }
        self.child.id = null;
    }

    fn closeChild(self: *StdioTransport) void {
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }
        const pid = self.child.id orelse {
            self.cleanupChildAfterReap();
            return;
        };

        // Graceful shutdown: wait up to 1.5s for child to exit upon stdin EOF.
        var step: usize = 0;
        while (step < 75) : (step += 1) {
            if (config.tryWaitChildPosix(pid) != null) {
                self.cleanupChildAfterReap();
                return;
            }
            // Best-effort grace-period poll sleep during child teardown.
            self.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }

        // Send SIGTERM to process group and wait up to 500ms.
        config.killProcessGroup(pid, .TERM);
        step = 0;
        while (step < 25) : (step += 1) {
            if (config.tryWaitChildPosix(pid) != null) {
                self.cleanupChildAfterReap();
                return;
            }
            // Best-effort SIGTERM grace poll sleep during child teardown.
            self.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }

        // Force kill process group and reap.
        config.killProcessGroup(pid, .KILL);
        self.child.kill(self.io);
    }
};

// =============================================================================
// Streamable HTTP Transport (JSON + SSE via core.sse.Parser)
// =============================================================================

pub const HttpTransport = struct {
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    url: []u8,
    headers: []KV,
    session_id: ?[]u8 = null,
    protocol_version: ?[]u8 = null,
    timeout_s: f64,
    socket_guard: ?*http_mod.SocketGuard = null,
    inbox: std.ArrayList([]u8) = .empty,
    last_error: ?[]u8 = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        spec: *const ServerSpec,
        environ_map: ?*const std.process.Environ.Map,
        timeout_s: f64,
    ) !HttpTransport {
        const raw_url = spec.url orelse return error.InvalidServerSpec;
        const url = try allocator.dupe(u8, raw_url);
        errdefer allocator.free(url);

        var hdrs: std.ArrayList(KV) = .empty;
        errdefer {
            for (hdrs.items) |*kv| kv.deinit(allocator);
            hdrs.deinit(allocator);
        }
        for (spec.headers) |kv| {
            try hdrs.append(allocator, .{
                .key = try allocator.dupe(u8, kv.key),
                .value = try config.expandEnvVars(allocator, kv.value, environ_map),
            });
        }

        return .{
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
            .url = url,
            .headers = try hdrs.toOwnedSlice(allocator),
            .timeout_s = timeout_s,
        };
    }

    /// Initializes a thread-local HTTP transport from already-expanded headers and
    /// shared MCP session state (used by `DaemonMux` for parallel HTTP tool calls).
    pub fn initSnapshot(
        allocator: Allocator,
        io: Io,
        url: []const u8,
        expanded_headers: []const KV,
        environ_map: ?*const std.process.Environ.Map,
        session_id: ?[]const u8,
        protocol_version: ?[]const u8,
        timeout_s: f64,
    ) !HttpTransport {
        const url_dup = try allocator.dupe(u8, url);
        errdefer allocator.free(url_dup);

        var hdrs: std.ArrayList(KV) = .empty;
        errdefer {
            for (hdrs.items) |*kv| kv.deinit(allocator);
            hdrs.deinit(allocator);
        }
        for (expanded_headers) |kv| {
            try hdrs.append(allocator, .{
                .key = try allocator.dupe(u8, kv.key),
                .value = try allocator.dupe(u8, kv.value),
            });
        }

        const sid_dup: ?[]u8 = if (session_id) |s| try allocator.dupe(u8, s) else null;
        errdefer if (sid_dup) |s| allocator.free(s);

        const pv_dup: ?[]u8 = if (protocol_version) |v| try allocator.dupe(u8, v) else null;
        errdefer if (pv_dup) |v| allocator.free(v);

        return .{
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
            .url = url_dup,
            .headers = try hdrs.toOwnedSlice(allocator),
            .session_id = sid_dup,
            .protocol_version = pv_dup,
            .timeout_s = timeout_s,
        };
    }

    pub fn deinit(self: *HttpTransport) void {
        self.allocator.free(self.url);
        for (self.headers) |*kv| kv.deinit(self.allocator);
        if (self.headers.len > 0) self.allocator.free(self.headers);
        if (self.session_id) |s| self.allocator.free(s);
        if (self.protocol_version) |v| self.allocator.free(v);
        for (self.inbox.items) |item| self.allocator.free(item);
        self.inbox.deinit(self.allocator);
        if (self.last_error) |e| self.allocator.free(e);
        self.* = undefined;
    }

    fn setError(self: *HttpTransport, msg: []u8) void {
        if (self.last_error) |old| self.allocator.free(old);
        self.last_error = msg;
    }

    fn checkAborted(self: *HttpTransport) !void {
        if (self.socket_guard) |g| {
            if (g.isAborted()) {
                self.setError(try self.allocator.dupe(u8, "daemon shutting down"));
                return error.Cancelled;
            }
        }
    }

    pub fn setProtocolVersion(self: *HttpTransport, version: []const u8) !void {
        const dup = try self.allocator.dupe(u8, version);
        if (self.protocol_version) |old| self.allocator.free(old);
        self.protocol_version = dup;
    }

    fn updateSessionId(self: *HttpTransport, val: []const u8) !void {
        const trimmed = std.mem.trim(u8, val, " \t");
        if (trimmed.len == 0) return;
        const dup = try self.allocator.dupe(u8, trimmed);
        if (self.session_id) |old| self.allocator.free(old);
        self.session_id = dup;
    }

    const SseCollector = struct {
        transport: *HttpTransport,
        wanted_id: ?i64,
        found_wanted: bool = false,

        fn onEvent(self: *SseCollector, ev: core.sse.Event) !void {
            const trimmed = std.mem.trim(u8, ev.data, " \t\r\n");
            if (trimmed.len == 0) return;
            const matched = try self.transport.enqueueJsonText(trimmed, self.wanted_id);
            if (matched) self.found_wanted = true;
        }
    };

    fn enqueueJsonText(self: *HttpTransport, text: []const u8, wanted_id: ?i64) !bool {
        var parsed = json_util.parse(self.allocator, text) catch return false;
        defer parsed.deinit();

        var found = false;
        switch (parsed.value) {
            .object => {
                if (isMatchingRpcResponse(parsed.value, wanted_id)) found = true;
                try self.inbox.append(self.allocator, try self.allocator.dupe(u8, text));
            },
            .array => |arr| {
                for (arr.items) |item| {
                    if (item != .object) continue;
                    if (isMatchingRpcResponse(item, wanted_id)) found = true;
                    const encoded = try json_util.stringify(self.allocator, item);
                    errdefer self.allocator.free(encoded);
                    try self.inbox.append(self.allocator, encoded);
                }
            },
            else => {},
        }
        return found;
    }

    pub fn send(self: *HttpTransport, message_json: []const u8, wanted_id: ?i64) !void {
        if (config.startsWithIgnoreCase(self.url, "unix://") or config.startsWithIgnoreCase(self.url, "http+unix://")) {
            return self.sendUnix(message_json, wanted_id);
        }
        return self.sendHttp(message_json, wanted_id);
    }

    fn sendHttp(self: *HttpTransport, message_json: []const u8, wanted_id: ?i64) !void {
        try self.checkAborted();

        var uri = std.Uri.parse(self.url) catch {
            self.setError(try std.fmt.allocPrint(self.allocator, "invalid URL '{s}'", .{self.url}));
            return error.InvalidUri;
        };
        if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
            uri.scheme = "http";
        } else if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
            uri.scheme = "https";
        } else {
            self.setError(try std.fmt.allocPrint(self.allocator, "unsupported URL scheme '{s}'", .{uri.scheme}));
            return error.UnsupportedUriScheme;
        }

        var client: std.http.Client = .{
            .allocator = self.allocator,
            .io = self.io,
        };
        defer client.deinit();

        var proxy_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer proxy_arena.deinit();
        if (self.environ_map) |em| {
            var host_buf: [Io.net.HostName.max_len]u8 = undefined;
            const host_slice: []const u8 = if (uri.host) |h| (h.toRaw(&host_buf) catch "") else "";
            if (!http_mod.isLoopbackHost(host_slice)) {
                client.initDefaultProxies(proxy_arena.allocator(), em) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
        }

        var req_headers: std.http.Client.Request.Headers = .{
            .content_type = .{ .override = "application/json" },
            .user_agent = .{ .override = config.CLIENT_NAME ++ "/" ++ config.CLIENT_VERSION },
            .accept_encoding = .{ .override = "identity" },
        };
        var extra_headers: std.ArrayList(std.http.Header) = .empty;
        defer extra_headers.deinit(self.allocator);

        var has_accept = false;
        var has_session_override = false;
        var has_proto_override = false;
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.key, "accept")) has_accept = true;
            if (std.ascii.eqlIgnoreCase(h.key, "mcp-session-id")) has_session_override = true;
            if (std.ascii.eqlIgnoreCase(h.key, "mcp-protocol-version")) has_proto_override = true;
        }

        if (!has_accept) {
            try extra_headers.append(self.allocator, .{
                .name = "Accept",
                .value = "application/json, text/event-stream",
            });
        }
        if (self.session_id) |sid| {
            if (!has_session_override) {
                try extra_headers.append(self.allocator, .{
                    .name = "Mcp-Session-Id",
                    .value = sid,
                });
            }
        }
        if (self.protocol_version) |pv| {
            if (!has_proto_override) {
                try extra_headers.append(self.allocator, .{
                    .name = "MCP-Protocol-Version",
                    .value = pv,
                });
            }
        }

        for (self.headers) |h| {
            if (!http_server.isValidHeaderName(h.key) or !http_server.isSafeHeaderValue(h.value)) continue;
            if (std.ascii.eqlIgnoreCase(h.key, "host")) {
                req_headers.host = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.key, "authorization")) {
                req_headers.authorization = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.key, "user-agent")) {
                req_headers.user_agent = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.key, "content-type")) {
                req_headers.content_type = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.key, "accept-encoding")) {
                req_headers.accept_encoding = .{ .override = h.value };
            } else if (std.ascii.eqlIgnoreCase(h.key, "connection") or
                std.ascii.eqlIgnoreCase(h.key, "content-length") or
                std.ascii.eqlIgnoreCase(h.key, "transfer-encoding"))
            {
                continue;
            } else {
                try extra_headers.append(self.allocator, .{ .name = h.key, .value = h.value });
            }
        }

        var req = client.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .headers = req_headers,
            .extra_headers = extra_headers.items,
            .keep_alive = false,
        }) catch |err| {
            try self.checkAborted();
            self.setError(try std.fmt.allocPrint(self.allocator, "could not reach {s} ({s})", .{ self.url, @errorName(err) }));
            return error.HttpError;
        };
        defer req.deinit();
        defer if (self.socket_guard) |g| g.clear(self.io);

        if (req.connection) |conn| {
            conn.closing = true;
            config.setSocketTimeout(conn.stream_reader.stream.socket.handle, self.timeout_s);
            if (self.socket_guard) |g| {
                g.track(self.io, conn.stream_reader.stream.socket.handle) catch {
                    self.setError(try self.allocator.dupe(u8, "daemon shutting down"));
                    return error.Cancelled;
                };
            }
        }

        req.transfer_encoding = .{ .content_length = message_json.len };
        sendHttpPayload(&req, message_json) catch |err| {
            try self.checkAborted();
            self.setError(try std.fmt.allocPrint(self.allocator, "could not send request to {s} ({s})", .{ self.url, @errorName(err) }));
            return error.HttpError;
        };

        var response = req.receiveHead(&.{}) catch |err| {
            try self.checkAborted();
            self.setError(try std.fmt.allocPrint(self.allocator, "could not reach {s} ({s})", .{ self.url, @errorName(err) }));
            return error.HttpError;
        };
        if (req.connection) |conn| {
            conn.closing = true;
        }

        const status: u16 = @backingInt(response.head.status);
        const content_encoding = response.head.content_encoding;

        // Copy headers BEFORE readerDecompressing() invalidates response.head strings.
        var content_type: []u8 = &.{};
        defer if (content_type.len > 0) self.allocator.free(content_type);
        if (response.head.content_type) |ct| {
            const trimmed = std.mem.trim(u8, ct, " \t");
            if (trimmed.len > 0) content_type = try self.allocator.dupe(u8, trimmed);
        }

        {
            var it = response.head.iterateHeaders();
            while (it.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                    try self.updateSessionId(h.value);
                }
            }
        }

        if (status == 202 or status == 204) {
            return;
        }

        const decompress_buf: []u8 = switch (content_encoding) {
            .identity => &.{},
            .deflate, .gzip => try self.allocator.alloc(u8, std.compress.flate.max_window_len),
            .zstd => try self.allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
            .compress => {
                self.setError(try self.allocator.dupe(u8, "unsupported HTTP content-encoding"));
                return error.HttpError;
            },
        };
        defer if (decompress_buf.len > 0) self.allocator.free(decompress_buf);

        var transfer_buf: [8192]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const body_reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

        try self.checkAborted();

        if (status < 200 or status >= 300) {
            var err_body: std.ArrayList(u8) = .empty;
            defer err_body.deinit(self.allocator);
            while (err_body.items.len < 500) {
                const avail = body_reader.peekGreedy(1) catch break;
                const take = @min(avail.len, 500 - err_body.items.len);
                try err_body.appendSlice(self.allocator, avail[0..take]);
                body_reader.toss(take);
            }
            const detail = std.mem.trim(u8, err_body.items, " \t\r\n");
            if (detail.len > 0) {
                self.setError(try std.fmt.allocPrint(self.allocator, "the server answered HTTP {d}: {s}", .{ status, detail }));
            } else {
                self.setError(try std.fmt.allocPrint(self.allocator, "the server answered HTTP {d}", .{status}));
            }
            return error.HttpError;
        }

        const media_type = baseMediaType(content_type);
        if (std.ascii.eqlIgnoreCase(media_type, "text/event-stream")) {
            var parser = core.sse.Parser.init(self.allocator);
            defer parser.deinit();
            var collector = SseCollector{
                .transport = self,
                .wanted_id = wanted_id,
            };

            while (true) {
                const avail = body_reader.peekGreedy(1) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.ReadFailed => {
                        try self.checkAborted();
                        if (collector.found_wanted) break;
                        self.setError(try std.fmt.allocPrint(self.allocator, "error reading SSE stream from {s}", .{self.url}));
                        return error.HttpError;
                    },
                };
                try parser.feed(avail, &collector, SseCollector.onEvent);
                body_reader.toss(avail.len);
                if (collector.found_wanted) break;
                try self.checkAborted();
            }
            if (!collector.found_wanted) {
                try self.checkAborted();
                try parser.finish(&collector, SseCollector.onEvent);
            }
        } else {
            var body_buf: std.ArrayList(u8) = .empty;
            defer body_buf.deinit(self.allocator);
            while (true) {
                const avail = body_reader.peekGreedy(1) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.ReadFailed => {
                        try self.checkAborted();
                        self.setError(try std.fmt.allocPrint(self.allocator, "error reading response body from {s}", .{self.url}));
                        return error.HttpError;
                    },
                };
                if (body_buf.items.len + avail.len > config.MAX_HTTP_BODY_BYTES) {
                    self.setError(try self.allocator.dupe(u8, "HTTP response body too large"));
                    return error.HttpError;
                }
                try body_buf.appendSlice(self.allocator, avail);
                body_reader.toss(avail.len);
            }
            try self.checkAborted();
            const trimmed = std.mem.trim(u8, body_buf.items, " \t\r\n");
            if (trimmed.len > 0) {
                _ = try self.enqueueJsonText(trimmed, wanted_id);
            }
        }
    }

    fn sendUnix(self: *HttpTransport, message_json: []const u8, wanted_id: ?i64) !void {
        try self.checkAborted();

        var target = http_mod.parseUnixUrl(self.allocator, self.io, self.url) catch {
            self.setError(try std.fmt.allocPrint(self.allocator, "invalid unix URL '{s}'", .{self.url}));
            return error.InvalidUri;
        };
        defer target.deinit(self.allocator);

        const ua = Io.net.UnixAddress.init(target.socket_path) catch {
            self.setError(try self.allocator.dupe(u8, "unix socket path too long"));
            return error.InvalidUri;
        };
        const stream = ua.connect(self.io) catch |err| {
            try self.checkAborted();
            self.setError(try std.fmt.allocPrint(self.allocator, "could not reach {s} ({s})", .{ self.url, @errorName(err) }));
            return error.HttpError;
        };
        defer stream.close(self.io);
        defer if (self.socket_guard) |g| g.clear(self.io);
        config.setSocketTimeout(stream.socket.handle, self.timeout_s);
        if (self.socket_guard) |g| {
            g.track(self.io, stream.socket.handle) catch {
                self.setError(try self.allocator.dupe(u8, "daemon shutting down"));
                return error.Cancelled;
            };
        }

        var wbuf: [4096]u8 = undefined;
        var sw = stream.writer(self.io, &wbuf);
        const w = &sw.interface;

        try w.print("POST {s} HTTP/1.1\r\n", .{target.request_path});
        try w.writeAll("Host: localhost\r\n");
        try w.writeAll("Connection: close\r\n");
        try w.print("Content-Length: {d}\r\n", .{message_json.len});

        var has_ct = false;
        var has_accept = false;
        var has_ua = false;
        var has_sid = false;
        var has_pv = false;
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.key, "content-type")) has_ct = true;
            if (std.ascii.eqlIgnoreCase(h.key, "accept")) has_accept = true;
            if (std.ascii.eqlIgnoreCase(h.key, "user-agent")) has_ua = true;
            if (std.ascii.eqlIgnoreCase(h.key, "mcp-session-id")) has_sid = true;
            if (std.ascii.eqlIgnoreCase(h.key, "mcp-protocol-version")) has_pv = true;
        }
        if (!has_ct) try w.writeAll("Content-Type: application/json\r\n");
        if (!has_accept) try w.writeAll("Accept: application/json, text/event-stream\r\n");
        if (!has_ua) try w.writeAll("User-Agent: " ++ config.CLIENT_NAME ++ "/" ++ config.CLIENT_VERSION ++ "\r\n");
        if (self.session_id) |sid| {
            if (!has_sid) try w.print("Mcp-Session-Id: {s}\r\n", .{sid});
        }
        if (self.protocol_version) |pv| {
            if (!has_pv) try w.print("MCP-Protocol-Version: {s}\r\n", .{pv});
        }
        for (self.headers) |h| {
            if (!http_server.isValidHeaderName(h.key) or !http_server.isSafeHeaderValue(h.value)) continue;
            if (std.ascii.eqlIgnoreCase(h.key, "host") or
                std.ascii.eqlIgnoreCase(h.key, "connection") or
                std.ascii.eqlIgnoreCase(h.key, "content-length") or
                std.ascii.eqlIgnoreCase(h.key, "transfer-encoding"))
            {
                continue;
            }
            try w.print("{s}: {s}\r\n", .{ h.key, h.value });
        }
        try w.writeAll("\r\n");
        try w.writeAll(message_json);
        w.flush() catch {
            try self.checkAborted();
            self.setError(try std.fmt.allocPrint(self.allocator, "could not send request to {s}", .{self.url}));
            return error.HttpError;
        };

        var rbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        const r = &sr.interface;

        var head_buf: std.ArrayList(u8) = .empty;
        defer head_buf.deinit(self.allocator);
        var hp: std.http.HeadParser = .{};
        while (hp.state != .finished) {
            const avail = r.peekGreedy(1) catch {
                try self.checkAborted();
                self.setError(try std.fmt.allocPrint(self.allocator, "incomplete HTTP response from {s}", .{self.url}));
                return error.HttpError;
            };
            const consumed = hp.feed(avail);
            if (head_buf.items.len + consumed > http_server.DEFAULT_MAX_HEADER_BYTES) return error.HttpError;
            try head_buf.appendSlice(self.allocator, avail[0..consumed]);
            r.toss(consumed);
        }

        // Parse status + headers
        var lines = std.mem.splitScalar(u8, head_buf.items, '\n');
        const status_line = std.mem.trimEnd(u8, lines.first(), "\r");
        const sp = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.HttpError;
        const after_sp = std.mem.trimStart(u8, status_line[sp + 1 ..], " ");
        if (after_sp.len < 3) return error.HttpError;
        const status = std.fmt.parseInt(u16, after_sp[0..3], 10) catch return error.HttpError;

        var content_type: []const u8 = "";
        var content_length: ?usize = null;
        var is_chunked = false;
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const hname = std.mem.trim(u8, line[0..colon], " \t");
            const hval = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(hname, "content-type")) {
                content_type = hval;
            } else if (std.ascii.eqlIgnoreCase(hname, "mcp-session-id")) {
                try self.updateSessionId(hval);
            } else if (std.ascii.eqlIgnoreCase(hname, "content-length")) {
                content_length = std.fmt.parseInt(usize, hval, 10) catch null;
            } else if (std.ascii.eqlIgnoreCase(hname, "transfer-encoding")) {
                if (core.errors.containsIgnoreCase(hval, "chunked")) is_chunked = true;
            }
        }

        if (status == 202 or status == 204) return;

        var body_buf: std.ArrayList(u8) = .empty;
        defer body_buf.deinit(self.allocator);
        if (is_chunked) {
            const decoded = http_server.readChunkedBody(self.allocator, r, config.MAX_HTTP_BODY_BYTES) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.HttpError,
            };
            defer self.allocator.free(decoded);
            try body_buf.appendSlice(self.allocator, decoded);
        } else if (content_length) |cl| {
            if (cl > config.MAX_HTTP_BODY_BYTES) {
                self.setError(try std.fmt.allocPrint(
                    self.allocator,
                    "response body from {s} exceeds maximum size ({d} > {d} bytes)",
                    .{ self.url, cl, config.MAX_HTTP_BODY_BYTES },
                ));
                return error.HttpError;
            }
            var rem = cl;
            while (rem > 0) {
                const avail = r.peekGreedy(1) catch break;
                const n = @min(avail.len, rem);
                try body_buf.appendSlice(self.allocator, avail[0..n]);
                r.toss(n);
                rem -= n;
            }
        } else {
            while (true) {
                const avail = r.peekGreedy(1) catch break;
                if (avail.len > config.MAX_HTTP_BODY_BYTES - body_buf.items.len) {
                    self.setError(try std.fmt.allocPrint(
                        self.allocator,
                        "response body from {s} exceeds maximum size ({d} bytes)",
                        .{ self.url, config.MAX_HTTP_BODY_BYTES },
                    ));
                    return error.HttpError;
                }
                try body_buf.appendSlice(self.allocator, avail);
                r.toss(avail.len);
            }
        }

        try self.checkAborted();

        if (status < 200 or status >= 300) {
            const detail = std.mem.trim(u8, body_buf.items[0..@min(body_buf.items.len, 500)], " \t\r\n");
            self.setError(try std.fmt.allocPrint(self.allocator, "the server answered HTTP {d}: {s}", .{ status, detail }));
            return error.HttpError;
        }

        if (std.ascii.eqlIgnoreCase(baseMediaType(content_type), "text/event-stream")) {
            var parser = core.sse.Parser.init(self.allocator);
            defer parser.deinit();
            var collector = SseCollector{
                .transport = self,
                .wanted_id = wanted_id,
            };
            try parser.feed(body_buf.items, &collector, SseCollector.onEvent);
            if (!collector.found_wanted) {
                try parser.finish(&collector, SseCollector.onEvent);
            }
        } else {
            const trimmed = std.mem.trim(u8, body_buf.items, " \t\r\n");
            if (trimmed.len > 0) {
                _ = try self.enqueueJsonText(trimmed, wanted_id);
            }
        }
    }

    pub fn receive(self: *HttpTransport, allocator: Allocator) !std.json.Parsed(Value) {
        if (self.inbox.items.len == 0) {
            self.setError(try self.allocator.dupe(u8, "the server's answer did not hold the reply that was asked for"));
            return error.McpProtocolError;
        }
        const raw = self.inbox.orderedRemove(0);
        defer self.allocator.free(raw);
        return json_util.parse(allocator, raw) catch {
            self.setError(try self.allocator.dupe(u8, "invalid JSON message from HTTP server"));
            return error.McpProtocolError;
        };
    }
};

fn sendHttpPayload(req: *std.http.Client.Request, payload: []const u8) !void {
    var bw = try req.sendBodyUnflushed(&.{});
    if (payload.len > 0) {
        try bw.writer.writeAll(payload);
    }
    try bw.end();
    try req.connection.?.flush();
}

fn baseMediaType(content_type: []const u8) []const u8 {
    const semi = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
    return std.mem.trim(u8, content_type[0..semi], " \t");
}

fn isMatchingRpcResponse(val: Value, wanted_id: ?i64) bool {
    const wanted = wanted_id orelse return false;
    if (val != .object) return false;
    if (val.object.get("method") != null) return false;
    const id_val = val.object.get("id") orelse return false;
    if (id_val != .integer or id_val.integer != wanted) return false;
    return val.object.get("result") != null or val.object.get("error") != null;
}

// =============================================================================
// Unified MCP JSON-RPC 2.0 Client (`McpClient`)
// =============================================================================

pub const McpClient = struct {
    pub const Transport = union(enum) {
        stdio: StdioTransport,
        http: HttpTransport,
    };

    allocator: Allocator,
    io: Io,
    name: []u8,
    timeout_s: f64,
    next_id: i64 = 0,
    transport: Transport,
    last_error: ?[]u8 = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        name: []const u8,
        spec: *const ServerSpec,
        environ_map: ?*const std.process.Environ.Map,
        timeout_s: f64,
    ) !McpClient {
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);

        const transport: Transport = if (spec.url != null)
            .{ .http = try HttpTransport.init(allocator, io, spec, environ_map, timeout_s) }
        else
            .{ .stdio = try StdioTransport.init(allocator, io, spec, environ_map) };

        return .{
            .allocator = allocator,
            .io = io,
            .name = owned_name,
            .timeout_s = timeout_s,
            .transport = transport,
        };
    }

    pub fn deinit(self: *McpClient) void {
        switch (self.transport) {
            .stdio => |*st| st.deinit(),
            .http => |*ht| ht.deinit(),
        }
        self.allocator.free(self.name);
        if (self.last_error) |e| self.allocator.free(e);
        self.last_error = null;
    }

    fn setError(self: *McpClient, msg: []u8) void {
        if (self.last_error) |old| self.allocator.free(old);
        self.last_error = msg;
    }

    fn syncTransportError(self: *McpClient) void {
        const terr: ?[]const u8 = switch (self.transport) {
            .stdio => |*st| st.last_error,
            .http => |*ht| ht.last_error,
        };
        if (terr) |e| {
            const dup = self.allocator.dupe(u8, e) catch return;
            self.setError(dup);
        }
    }

    fn transportSend(self: *McpClient, json_text: []const u8, wanted_id: ?i64) !void {
        switch (self.transport) {
            .stdio => |*st| st.send(json_text) catch |err| {
                self.syncTransportError();
                return err;
            },
            .http => |*ht| ht.send(json_text, wanted_id) catch |err| {
                self.syncTransportError();
                return err;
            },
        }
    }

    fn transportReceive(self: *McpClient, allocator: Allocator) !std.json.Parsed(Value) {
        return switch (self.transport) {
            .stdio => |*st| st.receive(allocator, self.timeout_s) catch |err| {
                self.syncTransportError();
                return err;
            },
            .http => |*ht| ht.receive(allocator) catch |err| {
                self.syncTransportError();
                return err;
            },
        };
    }

    /// Performs the MCP `initialize` handshake and sends `notifications/initialized`.
    pub fn initialize(self: *McpClient) !void {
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

        var hello = try self.request(self.allocator, "initialize", .{ .object = params });
        defer hello.deinit();

        switch (self.transport) {
            .http => |*ht| {
                const pv = json_util.getString(hello.value, "protocolVersion") orelse config.PROTOCOL_VERSION;
                try ht.setProtocolVersion(if (pv.len > 0) pv else config.PROTOCOL_VERSION);
            },
            .stdio => {},
        }

        try self.transportSend("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", null);
    }

    /// Sends a JSON-RPC 2.0 request and waits for the matching response.
    /// Automatically replies `{}` to server `ping` requests and `-32601` to unsupported requests.
    pub fn request(
        self: *McpClient,
        allocator: Allocator,
        method: []const u8,
        params: ?Value,
    ) !std.json.Parsed(Value) {
        self.next_id += 1;
        const wanted = self.next_id;

        const req_json = try config.encodeJsonRpcRequest(self.allocator, wanted, method, params);
        defer self.allocator.free(req_json);

        try self.transportSend(req_json, wanted);

        while (true) {
            var msg = try self.transportReceive(self.allocator);
            defer msg.deinit();

            if (msg.value != .object) continue;

            // Server-initiated request or notification
            if (msg.value.object.get("method")) |mval| {
                if (msg.value.object.get("id")) |srv_id| {
                    if (srv_id != .null) {
                        const srv_method = if (mval == .string) mval.string else "";
                        const reply_json = try config.encodeServerReply(self.allocator, srv_id, std.mem.eql(u8, srv_method, "ping"));
                        defer self.allocator.free(reply_json);
                        try self.transportSend(reply_json, null);
                    }
                }
                continue;
            }

            const id_val = msg.value.object.get("id") orelse continue;
            if (id_val != .integer or id_val.integer != wanted) continue;

            if (msg.value.object.get("error")) |err_val| {
                if (err_val != .null) {
                    const err_msg = if (err_val == .object and json_util.getString(err_val, "message") != null)
                        try self.allocator.dupe(u8, json_util.getString(err_val, "message").?)
                    else
                        try json_util.stringify(self.allocator, err_val);
                    self.setError(err_msg);
                    return error.McpServerError;
                }
            }

            const res_val = msg.value.object.get("result") orelse json_util.newObject();
            const encoded = if (res_val == .object)
                try json_util.stringify(self.allocator, res_val)
            else
                try self.allocator.dupe(u8, "{}");
            defer self.allocator.free(encoded);

            return json_util.parse(allocator, encoded);
        }
    }

    /// Lists all tools exposed by the server, following `nextCursor` pagination up to 50 pages
    /// with a cycle guard. Returns a `Parsed(Value)` containing a JSON `.array` of tool objects.
    pub fn listTools(self: *McpClient, allocator: Allocator) !std.json.Parsed(Value) {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var all_tools = json_util.Array.init(aa);
        var seen_cursors = std.StringHashMap(void).init(aa);
        var cursor: ?[]u8 = null;

        var page_idx: usize = 0;
        while (page_idx < config.MAX_TOOLS_PAGES) : (page_idx += 1) {
            var params_val: ?Value = null;
            if (cursor) |c| {
                var p: json_util.ObjectMap = .empty;
                try json_util.putString(aa, &p, "cursor", c);
                params_val = .{ .object = p };
            }

            var page = try self.request(self.allocator, "tools/list", params_val);
            defer page.deinit();

            if (json_util.getArray(page.value, "tools")) |tools_slice| {
                for (tools_slice) |t| {
                    if (t != .object) continue;
                    const tname = json_util.getString(t, "name") orelse continue;
                    if (tname.len == 0) continue;
                    try all_tools.append(try json_util.clone(aa, t));
                }
            }

            const next_val = if (page.value == .object) page.value.object.get("nextCursor") else null;
            if (next_val == null or next_val.? == .null) {
                const encoded = try json_util.stringify(self.allocator, Value{ .array = all_tools });
                defer self.allocator.free(encoded);
                return json_util.parse(allocator, encoded);
            }
            if (next_val.? != .string) {
                self.setError(try self.allocator.dupe(u8, "the server returned an invalid or repeated tools/list cursor"));
                return error.McpProtocolError;
            }
            const next_cursor = next_val.?.string;
            if (next_cursor.len == 0) {
                const encoded = try json_util.stringify(self.allocator, Value{ .array = all_tools });
                defer self.allocator.free(encoded);
                return json_util.parse(allocator, encoded);
            }
            if (seen_cursors.contains(next_cursor)) {
                self.setError(try self.allocator.dupe(u8, "the server returned an invalid or repeated tools/list cursor"));
                return error.McpProtocolError;
            }
            const owned_cursor = try aa.dupe(u8, next_cursor);
            try seen_cursors.put(owned_cursor, {});
            cursor = owned_cursor;
        }

        self.setError(try self.allocator.dupe(u8, "the server's tool list exceeded 50 pages; the list is incomplete"));
        return error.McpProtocolError;
    }

    /// Invokes `tools/call` with the given tool name and JSON object arguments.
    pub fn callTool(
        self: *McpClient,
        allocator: Allocator,
        tool_name: []const u8,
        arguments: Value,
    ) !std.json.Parsed(Value) {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        var params: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &params, "name", tool_name);
        try json_util.putValue(aa, &params, "arguments", try json_util.clone(aa, arguments));

        return self.request(allocator, "tools/call", .{ .object = params });
    }
};

test "HttpTransport.sendUnix rejects Content-Length exceeding MAX_HTTP_BODY_BYTES" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [6]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const sock_path = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-cl-{s}.sock", .{&hex});
    defer {
        native.store.deleteFileAuto(io, sock_path);
        gpa.free(sock_path);
    }

    var listener = try http_server.bindUnixSocket0600(io, sock_path, 8);
    defer listener.deinit(io);

    const OversizedSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            var req = http_server.readRequestFromStream(ctx.alloc, ctx.io, conn, .{}) catch return;
            req.deinit(ctx.alloc);
            var buf: [256]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &buf,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{config.MAX_HTTP_BODY_BYTES + 1},
            ) catch return;
            http_server.writeStreamBestEffort(ctx.io, conn, resp);
        }
    };

    var sctx = OversizedSrv{ .srv = &listener, .io = io, .alloc = gpa };
    var fut = try io.concurrent(OversizedSrv.run, .{&sctx});

    const url = try std.fmt.allocPrint(gpa, "unix://{s}:/mcp", .{sock_path});
    defer gpa.free(url);

    const spec = ServerSpec{ .url = url };
    var tr = try HttpTransport.init(gpa, io, &spec, null, 5.0);
    defer tr.deinit();

    try std.testing.expectError(error.HttpError, tr.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", 1));
    try fut.await(io);
}
