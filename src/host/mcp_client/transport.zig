const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const config = @import("config.zig");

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
                const expanded = try config.expandEnvVars(allocator, kv.value, &map);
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
                if ((rev & std.posix.POLL.NVAL) != 0) {
                    self.stderr_eof = true;
                } else if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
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
            if ((out_rev & std.posix.POLL.NVAL) != 0) {
                self.stdout_eof = true;
            } else if ((out_rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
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
        // Close stdout/stderr BEFORE waiting so children writing shutdown logs into a full
        // pipe get EPIPE immediately instead of deadlocking for the 1.5s grace window.
        if (self.child.stdout) |f| {
            f.close(self.io);
            self.child.stdout = null;
        }
        if (self.child.stderr) |f| {
            f.close(self.io);
            self.child.stderr = null;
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
    /// Persistent thread-safe HTTP/1.1 keep-alive transport (owned when created via `init`,
    /// or borrowed from `HttpMuxState` when created via `initSnapshot`).
    shared_http: ?*http_mod.SharedSessionTransport = null,
    owns_http: bool = false,
    inbox: std.ArrayList([]u8) = .empty,
    inbox_bytes: usize = 0,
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
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
            .url = url,
            .headers = try hdrs.toOwnedSlice(allocator),
            .timeout_s = timeout_s,
            .shared_http = shared_http,
            .owns_http = shared_http != null,
        };
    }

    /// Initializes a thread-local HTTP transport from already-expanded headers,
    /// shared MCP session state, and a borrowed thread-safe keep-alive `SharedSessionTransport`
    /// (used by `DaemonMux` for parallel HTTP tool calls).
    pub fn initSnapshot(
        allocator: Allocator,
        io: Io,
        url: []const u8,
        expanded_headers: []const KV,
        environ_map: ?*const std.process.Environ.Map,
        session_id: ?[]const u8,
        protocol_version: ?[]const u8,
        timeout_s: f64,
        shared_http: ?*http_mod.SharedSessionTransport,
    ) !HttpTransport {
        const url_dup = try allocator.dupe(u8, url);
        errdefer allocator.free(url_dup);

        var hdrs: std.ArrayList(KV) = .empty;
        errdefer {
            for (hdrs.items) |*kv| kv.deinit(allocator);
            hdrs.deinit(allocator);
        }
        for (expanded_headers) |kv| {
            try hdrs.ensureUnusedCapacity(allocator, 1);
            const k = try allocator.dupe(u8, kv.key);
            errdefer allocator.free(k);
            const v = try allocator.dupe(u8, kv.value);
            hdrs.appendAssumeCapacity(.{ .key = k, .value = v });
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
            .shared_http = shared_http,
            .owns_http = false,
        };
    }

    pub fn deinit(self: *HttpTransport) void {
        if (comptime build_options.enable_net) {
            if (self.owns_http) {
                if (self.shared_http) |tr| {
                    tr.deinit();
                    self.allocator.destroy(tr);
                }
            }
        }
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

    const MAX_AUX_SSE_REPLIES: usize = 64;

    const SseCollector = struct {
        transport: *HttpTransport,
        wanted_id: ?i64,
        found_wanted: bool = false,
        events_seen: usize = 0,
        aux_replies_sent: usize = 0,

        fn onEvent(self: *SseCollector, ev: core.sse.Event) !void {
            const trimmed = std.mem.trim(u8, ev.data, " \t\r\n");
            if (trimmed.len == 0) return;
            self.events_seen += 1;
            if (self.events_seen > config.MAX_SKIPPED_MESSAGES) {
                return error.McpProtocolError;
            }
            const matched = try self.transport.enqueueJsonText(trimmed, self.wanted_id, true, &self.aux_replies_sent);
            if (matched) self.found_wanted = true;
        }
    };

    fn appendRequestHeaders(
        self: *const HttpTransport,
        raw_headers: *std.ArrayList(http_mod.RawHeader),
    ) !void {
        try raw_headers.ensureTotalCapacity(self.allocator, self.headers.len + 6);

        var has_ct = false;
        var has_ua = false;
        var has_ae = false;
        var has_accept = false;
        var has_sid = false;
        var has_proto = false;

        for (self.headers) |h| {
            if (!isValidHeaderName(h.key) or !isSafeHeaderValue(h.value)) {
                return error.InvalidHeader;
            }
            if (std.ascii.eqlIgnoreCase(h.key, "connection") or
                std.ascii.eqlIgnoreCase(h.key, "content-length") or
                std.ascii.eqlIgnoreCase(h.key, "transfer-encoding"))
            {
                continue;
            }
            if (std.ascii.eqlIgnoreCase(h.key, "content-type")) has_ct = true;
            if (std.ascii.eqlIgnoreCase(h.key, "user-agent")) has_ua = true;
            if (std.ascii.eqlIgnoreCase(h.key, "accept-encoding")) has_ae = true;
            if (std.ascii.eqlIgnoreCase(h.key, "accept")) has_accept = true;
            if (std.ascii.eqlIgnoreCase(h.key, "mcp-session-id")) has_sid = true;
            if (std.ascii.eqlIgnoreCase(h.key, "mcp-protocol-version")) has_proto = true;
            try raw_headers.append(self.allocator, .{ .name = h.key, .value = h.value });
        }

        if (!has_ct) {
            try raw_headers.append(self.allocator, .{ .name = "Content-Type", .value = "application/json" });
        }
        if (!has_ua) {
            try raw_headers.append(self.allocator, .{
                .name = "User-Agent",
                .value = config.CLIENT_NAME ++ "/" ++ config.CLIENT_VERSION,
            });
        }
        if (!has_ae) {
            try raw_headers.append(self.allocator, .{ .name = "Accept-Encoding", .value = "identity" });
        }
        if (!has_accept) {
            try raw_headers.append(self.allocator, .{
                .name = "Accept",
                .value = "application/json, text/event-stream",
            });
        }
        if (self.session_id) |sid| {
            if (!has_sid) {
                try raw_headers.append(self.allocator, .{ .name = "Mcp-Session-Id", .value = sid });
            }
        }
        if (self.protocol_version) |pv| {
            if (!has_proto) {
                try raw_headers.append(self.allocator, .{ .name = "MCP-Protocol-Version", .value = pv });
            }
        }
    }

    /// Sends an independent, short-bounded auxiliary POST reply to a server-initiated
    /// JSON-RPC request received mid-SSE stream WITHOUT re-entering `self.send` or mutating `self`.
    fn sendAuxiliaryReply(self: *const HttpTransport, reply_json: []const u8) void {
        if (comptime !build_options.enable_net) return;
        if (self.socket_guard) |g| {
            if (g.isAborted()) return;
        }
        var raw_headers: std.ArrayList(http_mod.RawHeader) = .empty;
        defer raw_headers.deinit(self.allocator);
        self.appendRequestHeaders(&raw_headers) catch return;

        const aux_timeout_ms: u32 = @min(native.net_util.timeoutSecondsToMs(self.timeout_s), 5_000);
        const tr = http_mod.Transport.init(self.allocator, self.io, self.environ_map);
        var resp = tr.request(.POST, self.url, .{
            .headers = raw_headers.items,
            .body = reply_json,
            .expect_stream = false,
            .guard = self.socket_guard,
            .on_chunk = null,
            .max_body_bytes = 64 * 1024,
            .socket_timeout_ms = @max(aux_timeout_ms, 500),
        }) catch return;
        resp.deinit(self.allocator);
    }

    fn appendInboxBounded(self: *HttpTransport, owned_msg: []u8, is_wanted: bool) !void {
        if (owned_msg.len > config.MAX_HTTP_INBOX_BYTES) {
            self.allocator.free(owned_msg);
            if (is_wanted) return error.ResponseBodyTooLarge;
            return;
        }
        // Evict oldest buffered items when full; non-wanted items are dropped if still over cap.
        while (self.inbox.items.len >= config.MAX_HTTP_INBOX_ITEMS or
            self.inbox_bytes + owned_msg.len > config.MAX_HTTP_INBOX_BYTES)
        {
            if (self.inbox.items.len == 0) break;
            if (!is_wanted) {
                self.allocator.free(owned_msg);
                return;
            }
            const dropped = self.inbox.orderedRemove(0);
            self.inbox_bytes -|= dropped.len;
            self.allocator.free(dropped);
        }
        self.inbox.append(self.allocator, owned_msg) catch |err| {
            self.allocator.free(owned_msg);
            return err;
        };
        self.inbox_bytes += owned_msg.len;
    }

    fn handleOneJsonObject(
        self: *HttpTransport,
        obj_val: Value,
        raw_text_opt: ?[]const u8,
        wanted_id: ?i64,
        live_sse: bool,
        aux_replies_sent: ?*usize,
    ) !bool {
        if (obj_val != .object) return false;

        if (live_sse) {
            // During an open SSE stream, answer server-initiated requests immediately via an
            // independent auxiliary POST (preventing server/client deadlock) and drop pure
            // notifications so endless SSE streams cannot grow `self.inbox` unbounded.
            if (obj_val.object.get("method")) |mval| {
                if (obj_val.object.get("id")) |srv_id| {
                    if (srv_id != .null) {
                        const can_send = if (aux_replies_sent) |cnt| blk: {
                            if (cnt.* >= MAX_AUX_SSE_REPLIES) break :blk false;
                            cnt.* += 1;
                            break :blk true;
                        } else true;
                        if (can_send) {
                            const srv_method = if (mval == .string) mval.string else "";
                            if (config.encodeServerReply(self.allocator, srv_id, std.mem.eql(u8, srv_method, "ping"))) |reply_json| {
                                defer self.allocator.free(reply_json);
                                self.sendAuxiliaryReply(reply_json);
                            } else |_| {}
                        }
                    }
                }
                return false;
            }
        }

        const matched = isMatchingRpcResponse(obj_val, wanted_id);
        const owned = if (raw_text_opt) |rt|
            try self.allocator.dupe(u8, rt)
        else
            try json_util.stringify(self.allocator, obj_val);
        try self.appendInboxBounded(owned, matched);
        return matched;
    }

    fn enqueueJsonText(
        self: *HttpTransport,
        text: []const u8,
        wanted_id: ?i64,
        live_sse: bool,
        aux_replies_sent: ?*usize,
    ) !bool {
        var parsed = json_util.parse(self.allocator, text) catch return false;
        defer parsed.deinit();

        var found = false;
        switch (parsed.value) {
            .object => {
                if (try self.handleOneJsonObject(parsed.value, text, wanted_id, live_sse, aux_replies_sent)) {
                    found = true;
                }
            },
            .array => |arr| {
                for (arr.items) |item| {
                    if (item != .object) continue;
                    if (try self.handleOneJsonObject(item, null, wanted_id, live_sse, aux_replies_sent)) {
                        found = true;
                    }
                }
            },
            else => {},
        }
        return found;
    }

    const SseStreamCtx = struct {
        parser: core.sse.Parser,
        collector: SseCollector,

        fn onChunk(ctx_ptr: *anyopaque, chunk: []const u8) anyerror!void {
            const self: *SseStreamCtx = @ptrCast(@alignCast(ctx_ptr));
            try self.parser.feed(chunk, &self.collector, SseCollector.onEvent);
            if (self.collector.found_wanted) {
                return http_mod.StreamControlError.StopStream;
            }
        }
    };

    pub fn send(self: *HttpTransport, message_json: []const u8, wanted_id: ?i64) !void {
        if (comptime !build_options.enable_net) {
            self.setError(try self.allocator.dupe(u8, "networking is disabled in this build"));
            return error.NetDisabled;
        }
        try self.checkAborted();

        var raw_headers: std.ArrayList(http_mod.RawHeader) = .empty;
        defer raw_headers.deinit(self.allocator);
        self.appendRequestHeaders(&raw_headers) catch |err| switch (err) {
            error.InvalidHeader => {
                self.setError(try self.allocator.dupe(u8, "invalid or unsafe HTTP header name/value"));
                return error.InvalidHeader;
            },
            else => return err,
        };

        var sse_ctx = SseStreamCtx{
            .parser = core.sse.Parser.init(self.allocator),
            .collector = .{
                .transport = self,
                .wanted_id = wanted_id,
            },
        };
        defer sse_ctx.parser.deinit();

        const req_opts: http_mod.RequestOptions = .{
            .headers = raw_headers.items,
            .body = message_json,
            .expect_stream = false,
            .guard = self.socket_guard,
            .on_chunk = .{
                .ctx = @ptrCast(&sse_ctx),
                .func = SseStreamCtx.onChunk,
            },
            .max_body_bytes = config.MAX_HTTP_BODY_BYTES,
            .socket_timeout_ms = native.net_util.timeoutSecondsToMs(self.timeout_s),
            .capture_headers = true,
        };

        var resp = (if (self.shared_http) |shared_tr|
            shared_tr.requestRaw(.POST, self.url, req_opts)
        else blk: {
            const one_shot = http_mod.Transport.init(self.allocator, self.io, self.environ_map);
            break :blk one_shot.request(.POST, self.url, req_opts);
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try self.checkAborted();
            switch (@as(anyerror, err)) {
                error.Cancelled => {
                    self.setError(try self.allocator.dupe(u8, "daemon shutting down"));
                    return error.Cancelled;
                },
                error.InvalidUri, error.InvalidFormat, error.InvalidPort => {
                    self.setError(try std.fmt.allocPrint(self.allocator, "invalid URL '{s}'", .{self.url}));
                    return error.InvalidUri;
                },
                error.UnsupportedUriScheme => {
                    self.setError(try std.fmt.allocPrint(self.allocator, "unsupported URL scheme in '{s}'", .{self.url}));
                    return error.UnsupportedUriScheme;
                },
                error.TlsDisabled => {
                    self.setError(try self.allocator.dupe(u8, "TLS is disabled in this build"));
                    return error.TlsDisabled;
                },
                error.McpProtocolError => {
                    self.setError(try self.allocator.dupe(u8, "server sent too many SSE events before replying"));
                    return error.McpProtocolError;
                },
                error.ResponseBodyTooLarge => {
                    self.setError(try std.fmt.allocPrint(
                        self.allocator,
                        "response body from {s} exceeds maximum size ({d} bytes)",
                        .{ self.url, config.MAX_HTTP_BODY_BYTES },
                    ));
                    return error.HttpError;
                },
                else => {
                    self.setError(try std.fmt.allocPrint(self.allocator, "could not reach {s} ({s})", .{ self.url, @errorName(err) }));
                    return error.HttpError;
                },
            }
        };
        defer resp.deinit(self.allocator);

        if (resp.getHeader("Mcp-Session-Id")) |sid| {
            try self.updateSessionId(sid);
        }

        if (resp.status == 202 or resp.status == 204) {
            return;
        }

        if (resp.status < 200 or resp.status >= 300) {
            const cap = @min(resp.body.len, 500);
            const detail = std.mem.trim(u8, resp.body[0..cap], " \t\r\n");
            if (detail.len > 0) {
                self.setError(try std.fmt.allocPrint(self.allocator, "the server answered HTTP {d}: {s}", .{ resp.status, detail }));
            } else {
                self.setError(try std.fmt.allocPrint(self.allocator, "the server answered HTTP {d}", .{resp.status}));
            }
            return error.HttpError;
        }

        if (resp.streamed) {
            if (!sse_ctx.collector.found_wanted) {
                try self.checkAborted();
                try sse_ctx.parser.finish(&sse_ctx.collector, SseCollector.onEvent);
            }
        } else if (std.ascii.eqlIgnoreCase(baseMediaType(resp.content_type), "text/event-stream")) {
            try sse_ctx.parser.feed(resp.body, &sse_ctx.collector, SseCollector.onEvent);
            if (!sse_ctx.collector.found_wanted) {
                try sse_ctx.parser.finish(&sse_ctx.collector, SseCollector.onEvent);
            }
        } else {
            const trimmed = std.mem.trim(u8, resp.body, " \t\r\n");
            if (trimmed.len > 0) {
                _ = try self.enqueueJsonText(trimmed, wanted_id, false, null);
            }
        }
    }

    pub fn receive(self: *HttpTransport, allocator: Allocator) !std.json.Parsed(Value) {
        if (self.inbox.items.len == 0) {
            self.setError(try self.allocator.dupe(u8, "the server's answer did not hold the reply that was asked for"));
            return error.McpProtocolError;
        }
        const raw = self.inbox.orderedRemove(0);
        self.inbox_bytes -|= raw.len;
        defer self.allocator.free(raw);
        return json_util.parse(allocator, raw) catch {
            self.setError(try self.allocator.dupe(u8, "invalid JSON message from HTTP server"));
            return error.McpProtocolError;
        };
    }
};

fn isValidHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ':') return false;
    }
    return true;
}

fn isSafeHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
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

    fn transportReceiveWithTimeout(self: *McpClient, allocator: Allocator, timeout_s: f64) !std.json.Parsed(Value) {
        return switch (self.transport) {
            .stdio => |*st| st.receive(allocator, timeout_s) catch |err| {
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

        const start_ts = Io.Clock.awake.now(self.io);
        const timeout_ns: i96 = @intFromFloat(@max(0.01, self.timeout_s) * @as(f64, @floatFromInt(std.time.ns_per_s)));
        var skipped: usize = 0;

        while (true) {
            const elapsed_ns = start_ts.untilNow(self.io, .awake).nanoseconds;
            if (elapsed_ns >= timeout_ns) {
                self.setError(try std.fmt.allocPrint(self.allocator, "no answer from the server in {d:.1} seconds", .{self.timeout_s}));
                return error.Timeout;
            }
            const rem_s: f64 = @as(f64, @floatFromInt(timeout_ns - elapsed_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s));
            var msg = try self.transportReceiveWithTimeout(allocator, @max(0.01, rem_s));
            var keep_msg = false;
            defer if (!keep_msg) msg.deinit();

            if (msg.value == .object) {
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
                } else if (msg.value.object.get("id")) |id_val| {
                    if (id_val == .integer and id_val.integer == wanted) {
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
                        msg.value = if (res_val == .object) res_val else json_util.newObject();
                        keep_msg = true;
                        return msg;
                    }
                }
            }

            skipped += 1;
            if (skipped >= config.MAX_SKIPPED_MESSAGES) {
                self.setError(try self.allocator.dupe(u8, "server sent too many unrelated messages before replying"));
                return error.McpProtocolError;
            }
        }
    }

    /// Lists all tools exposed by the server, following `nextCursor` pagination up to 50 pages
    /// with a cycle guard. Returns a `Parsed(Value)` containing a JSON `.array` of tool objects.
    pub fn listTools(self: *McpClient, allocator: Allocator) !std.json.Parsed(Value) {
        const out_arena = try allocator.create(std.heap.ArenaAllocator);
        out_arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer {
            out_arena.deinit();
            allocator.destroy(out_arena);
        }
        const out_a = out_arena.allocator();

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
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

            var page = try self.request(self.allocator, "tools/list", params_val);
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
                self.setError(try self.allocator.dupe(u8, "the server returned an invalid or repeated tools/list cursor"));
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
                self.setError(try self.allocator.dupe(u8, "the server returned an invalid or repeated tools/list cursor"));
                return error.McpProtocolError;
            }
            const owned_cursor = try sa.dupe(u8, next_cursor);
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

fn testDrainHttpStream(io: Io, conn: Io.net.Stream) void {
    var rbuf: [8192]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var sr = conn.reader(io, &rbuf);
    var sw = conn.writer(io, &wbuf);
    var srv = std.http.Server.init(&sr.interface, &sw.interface);
    var req = srv.receiveHead() catch return;
    var tbuf: [4096]u8 = undefined;
    const reader = req.readerExpectContinue(&tbuf) catch return;
    _ = reader.discardRemaining() catch {};
}

fn testWriteStreamBestEffort(io: Io, conn: Io.net.Stream, data: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var sw = conn.writer(io, &wbuf);
    sw.interface.writeAll(data) catch return;
    sw.interface.flush() catch {};
}

test "HttpTransport over unix:// rejects Content-Length exceeding MAX_HTTP_BODY_BYTES" {
    if (comptime !build_options.enable_net) return;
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

    const ua = try Io.net.UnixAddress.init(sock_path);
    var listener = try ua.listen(io, .{ .kernel_backlog = 8 });
    defer listener.deinit(io);

    const OversizedSrv = struct {
        srv: *Io.net.Server,
        io: Io,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            testDrainHttpStream(ctx.io, conn);
            var buf: [256]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &buf,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                .{config.MAX_HTTP_BODY_BYTES + 1},
            ) catch return;
            testWriteStreamBestEffort(ctx.io, conn, resp);
        }
    };

    var sctx = OversizedSrv{ .srv = &listener, .io = io };
    var fut = try io.concurrent(OversizedSrv.run, .{&sctx});

    const url = try std.fmt.allocPrint(gpa, "unix://{s}:/mcp", .{sock_path});
    defer gpa.free(url);

    const spec = ServerSpec{ .url = url };
    var tr = try HttpTransport.init(gpa, io, &spec, null, 5.0);
    defer tr.deinit();

    try std.testing.expectError(error.HttpError, tr.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}", 1));
    try fut.await(io);
}

test "HttpTransport SSE stops streaming early via StopStream and captures Mcp-Session-Id" {
    if (comptime !build_options.enable_net) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try listen_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    const OpenSseSrv = struct {
        srv: *Io.net.Server,
        io: Io,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            testDrainHttpStream(ctx.io, conn);

            const ev = "data: {\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"ok\":true}}\n\n";
            var wbuf: [1024]u8 = undefined;
            var sw = conn.writer(ctx.io, &wbuf);
            try sw.interface.writeAll(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: text/event-stream\r\n" ++
                    "Mcp-Session-Id: early-stop-sid\r\n" ++
                    "Transfer-Encoding: chunked\r\n" ++
                    "Connection: close\r\n\r\n",
            );
            try sw.interface.print("{x}\r\n{s}\r\n", .{ ev.len, ev });
            try sw.interface.flush();

            // Hold socket open without sending 0\r\n\r\n until client closes after StopStream.
            var drain: [64]u8 = undefined;
            var slices = [_][]u8{&drain};
            while (true) {
                const n = conn.read(ctx.io, &slices) catch break;
                if (n == 0) break;
            }
        }
    };

    var sctx = OpenSseSrv{ .srv = &listener, .io = io };
    var fut = try io.concurrent(OpenSseSrv.run, .{&sctx});

    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{port});
    defer gpa.free(url);

    const spec = ServerSpec{ .url = url };
    var tr = try HttpTransport.init(gpa, io, &spec, null, 5.0);
    defer tr.deinit();

    try tr.send("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}", 7);
    try fut.await(io);

    try std.testing.expectEqualStrings("early-stop-sid", tr.session_id.?);
    var msg = try tr.receive(gpa);
    defer msg.deinit();
    try std.testing.expectEqual(@as(i64, 7), json_util.getInt(msg.value, "id").?);
}
