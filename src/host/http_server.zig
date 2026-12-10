const std = @import("std");
const builtin = @import("builtin");
const native = @import("native");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const store = native.store;

pub const Header = std.http.Header;

pub const DEFAULT_MAX_HEADER_BYTES: usize = 64 * 1024;
pub const DEFAULT_MAX_BODY_BYTES: usize = 16 * 1024 * 1024;
pub const DEFAULT_MAX_HEADERS: usize = 128;
pub const MAX_CONCURRENT_CONNS: usize = 64;
pub const SOCKET_RECV_TIMEOUT_MS: u32 = 30_000;

pub const SERVER_BUSY_BODY = "{\"error\":\"server_busy\"}\n";
pub const SERVER_BUSY_HTTP_RESPONSE = std.fmt.comptimePrint(
    "HTTP/1.1 503 Service Unavailable\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: {d}\r\n" ++
        "Connection: close\r\n\r\n" ++
        "{s}",
    .{ SERVER_BUSY_BODY.len, SERVER_BUSY_BODY },
);

pub const TargetParts = struct {
    path: []const u8,
    query: []const u8,
    fragment: []const u8,
};

pub const ReadBodyError = error{
    ExpectationFailed,
    PayloadTooLarge,
    WriteFailed,
    ReadFailed,
    OutOfMemory,
};

/// Owned snapshot of `std.http.Server.Request` head metadata and headers captured BEFORE
/// calling `readerExpectContinue()`, which invalidates slices pointing into `req.head`.
pub const RequestHeadSnapshot = struct {
    method: std.http.Method,
    keep_alive: bool,
    target: []u8,
    path: []const u8,
    query: []const u8,
    headers: []Header,

    pub fn snapshot(allocator: Allocator, req: *std.http.Server.Request) !RequestHeadSnapshot {
        const target = try allocator.dupe(u8, req.head.target);
        errdefer allocator.free(target);

        var hdrs: std.ArrayList(Header) = .empty;
        errdefer {
            for (hdrs.items) |h| {
                allocator.free(h.name);
                allocator.free(h.value);
            }
            hdrs.deinit(allocator);
        }

        var it = req.iterateHeaders();
        while (it.next()) |h| {
            const name_dup = try allocator.dupe(u8, h.name);
            errdefer allocator.free(name_dup);
            const val_dup = try allocator.dupe(u8, h.value);
            errdefer allocator.free(val_dup);
            try hdrs.append(allocator, .{ .name = name_dup, .value = val_dup });
        }

        const parts = splitTarget(target);
        return .{
            .method = req.head.method,
            .keep_alive = req.head.keep_alive,
            .target = target,
            .path = parts.path,
            .query = parts.query,
            .headers = try hdrs.toOwnedSlice(allocator),
        };
    }

    pub fn deinit(self: *RequestHeadSnapshot, allocator: Allocator) void {
        for (self.headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(self.headers);
        allocator.free(self.target);
        self.* = undefined;
    }

    pub fn header(self: *const RequestHeadSnapshot, name: []const u8) ?[]const u8 {
        return findHeader(self.headers, name);
    }
};

pub fn findHeader(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) {
            return std.mem.trim(u8, h.value, " \t");
        }
    }
    return null;
}

pub fn isValidHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ':') return false;
    }
    return true;
}

pub fn isSafeHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

pub fn splitTarget(target: []const u8) TargetParts {
    const before_frag, const fragment = if (std.mem.indexOfScalar(u8, target, '#')) |h|
        .{ target[0..h], target[h + 1 ..] }
    else
        .{ target, "" };
    if (std.mem.indexOfScalar(u8, before_frag, '?')) |q| {
        return .{
            .path = before_frag[0..q],
            .query = before_frag[q + 1 ..],
            .fragment = fragment,
        };
    }
    return .{
        .path = before_frag,
        .query = "",
        .fragment = fragment,
    };
}

pub fn normalizePath(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

pub fn getQueryParam(query: []const u8, name: []const u8) ?[]const u8 {
    if (query.len == 0) return null;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            if (std.mem.eql(u8, pair[0..eq], name)) {
                return pair[eq + 1 ..];
            }
        } else if (std.mem.eql(u8, pair, name)) {
            return "";
        }
    }
    return null;
}

pub fn getQueryParamDecoded(allocator: Allocator, query: []const u8, name: []const u8) !?[]u8 {
    const raw = getQueryParam(query, name) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '+') {
            try out.append(allocator, ' ');
            i += 1;
        } else if (raw[i] == '%' and i + 2 < raw.len) {
            if (std.fmt.parseInt(u8, raw[i + 1 .. i + 3], 16)) |b| {
                try out.append(allocator, b);
                i += 3;
                continue;
            } else |_| {
                // Invalid hex escape: preserve literal '%' and advance by one byte.
                try out.append(allocator, raw[i]);
                i += 1;
            }
        } else {
            try out.append(allocator, raw[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn writeBestEffort(writer: *Io.Writer, data: []const u8) void {
    writer.writeAll(data) catch return;
    writer.flush() catch {};
}

pub fn writeAllStream(io: Io, stream: Io.net.Stream, data: []const u8) !void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(data);
    try sw.interface.flush();
}

pub fn writeStreamBestEffort(io: Io, stream: Io.net.Stream, data: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    writeBestEffort(&sw.interface, data);
}

pub fn writeFileBestEffort(io: Io, file: Io.File, text: []const u8) void {
    var buf: [2048]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(file, io, &buf);
    writeBestEffort(&w.interface, text);
}

pub fn writeStderrBestEffort(io: Io, text: []const u8) void {
    writeFileBestEffort(io, .stderr(), text);
}

pub fn writeStdoutBestEffort(io: Io, text: []const u8) void {
    writeFileBestEffort(io, .stdout(), text);
}

/// Reads a bounded HTTP request body from `std.http.Server.Request`, sending `100 Continue`
/// when requested and capping allocations at `max_bytes`.
pub fn readServerRequestBody(
    allocator: Allocator,
    req: *std.http.Server.Request,
    max_bytes: usize,
) ReadBodyError![]u8 {
    if (req.head.content_length) |cl| {
        if (cl > @as(u64, max_bytes)) {
            req.head.expect = null;
            return error.PayloadTooLarge;
        }
    }
    var transfer_buf: [8192]u8 = undefined;
    const reader = req.readerExpectContinue(&transfer_buf) catch |err| switch (err) {
        error.HttpExpectationFailed => return error.ExpectationFailed,
        error.WriteFailed => return error.WriteFailed,
    };
    return reader.allocRemaining(allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.PayloadTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
}

pub fn respond(
    req: *std.http.Server.Request,
    status: std.http.Status,
    keep_alive: bool,
    extra_headers: []const Header,
    body: []const u8,
) !void {
    if (!keep_alive and req.server.reader.state == .received_head) {
        // When rejecting/closing without reading the request body, never emit
        // `100 Continue` (nor fail on an unrecognized Expect header).
        req.head.expect = null;
    }
    try req.respond(body, .{
        .status = status,
        .keep_alive = keep_alive,
        .extra_headers = extra_headers,
    });
}

pub fn respondBestEffort(
    req: *std.http.Server.Request,
    status: std.http.Status,
    keep_alive: bool,
    extra_headers: []const Header,
    body: []const u8,
) void {
    respond(req, status, keep_alive, extra_headers, body) catch {
        // Intentional: peer socket may have already disconnected before receiving the response.
        req.server.reader.state = .closing;
    };
}

pub fn respondJson(
    req: *std.http.Server.Request,
    status: std.http.Status,
    keep_alive: bool,
    json_body: []const u8,
) !void {
    const headers = [_]Header{
        .{ .name = "content-type", .value = "application/json" },
    };
    try respond(req, status, keep_alive, &headers, json_body);
}

pub fn respondJsonBestEffort(
    req: *std.http.Server.Request,
    status: std.http.Status,
    keep_alive: bool,
    json_body: []const u8,
) void {
    respondJson(req, status, keep_alive, json_body) catch {
        // Intentional: peer socket may have already disconnected before receiving the response.
        req.server.reader.state = .closing;
    };
}

pub fn respondJsonWithHeaders(
    req: *std.http.Server.Request,
    status: std.http.Status,
    keep_alive: bool,
    extra_headers: []const Header,
    json_body: []const u8,
) !void {
    for (extra_headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            try respond(req, status, keep_alive, extra_headers, json_body);
            return;
        }
    }
    var stack_combined: [16]Header = undefined;
    if (extra_headers.len + 1 <= stack_combined.len) {
        stack_combined[0] = .{ .name = "Content-Type", .value = "application/json" };
        @memcpy(stack_combined[1 .. 1 + extra_headers.len], extra_headers);
        try respond(req, status, keep_alive, stack_combined[0 .. 1 + extra_headers.len], json_body);
        return;
    }
    const heap_combined = try std.heap.page_allocator.alloc(Header, extra_headers.len + 1);
    defer std.heap.page_allocator.free(heap_combined);
    heap_combined[0] = .{ .name = "Content-Type", .value = "application/json" };
    @memcpy(heap_combined[1..], extra_headers);
    try respond(req, status, keep_alive, heap_combined, json_body);
}

pub const SseStream = struct {
    bw: std.http.BodyWriter,
    chunked: bool,

    pub fn isEliding(self: *const SseStream) bool {
        return self.bw.isEliding();
    }
};

/// Begins an SSE `text/event-stream` response and flushes the HTTP headers immediately.
/// Uses `Transfer-Encoding: chunked` on HTTP/1.1 and raw unchunked streaming on HTTP/1.0.
pub fn beginSseStream(req: *std.http.Server.Request, body_buf: []u8) !SseStream {
    if (req.server.reader.state == .received_head) {
        req.head.expect = null;
    }
    const use_chunked = req.head.version != .@"HTTP/1.0";
    const chunked_headers = [_]Header{
        .{ .name = "content-type", .value = "text/event-stream" },
        .{ .name = "cache-control", .value = "no-cache" },
        .{ .name = "x-accel-buffering", .value = "no" },
        .{ .name = "transfer-encoding", .value = "chunked" },
    };
    const raw_headers = [_]Header{
        .{ .name = "content-type", .value = "text/event-stream" },
        .{ .name = "cache-control", .value = "no-cache" },
        .{ .name = "x-accel-buffering", .value = "no" },
    };
    var bw = try req.respondStreaming(body_buf, .{
        .respond_options = .{
            .version = if (use_chunked) .@"HTTP/1.1" else .@"HTTP/1.0",
            .status = .ok,
            .keep_alive = false,
            .transfer_encoding = .none,
            .extra_headers = if (use_chunked) &chunked_headers else &raw_headers,
        },
    });
    try bw.flush();
    return .{ .bw = bw, .chunked = use_chunked };
}

pub fn writeSseChunk(sse: *SseStream, data: []const u8) !void {
    if (data.len == 0) return;
    if (sse.chunked) {
        try sse.bw.writer.print("{x}\r\n{s}\r\n", .{ data.len, data });
    } else {
        try sse.bw.writer.writeAll(data);
    }
    try sse.bw.writer.flush();
    try sse.bw.flush();
}

pub fn endSseStream(sse: *SseStream) !void {
    if (sse.bw.isEliding() or !sse.chunked) return;
    try sse.bw.writer.writeAll("0\r\n\r\n");
    try sse.bw.writer.flush();
    try sse.bw.flush();
}

/// Constant-time (SHA-256 hashed) `Authorization: Bearer <token>` check shared by
/// `hz serve` and `hz mcp-serve`. Returns `true` when `expected_token` is `null`.
pub fn verifyBearerToken(expected_token: ?[]const u8, auth_header: ?[]const u8) bool {
    const expected = expected_token orelse return true;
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

fn isValidHttpPort(port_str: []const u8) bool {
    if (port_str.len == 0 or port_str.len > 5) return false;
    if (port_str[0] == '0') return false;
    for (port_str) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    const port = std.fmt.parseInt(u16, port_str, 10) catch return false;
    return port > 0;
}

fn isLoopbackIpv6Literal(addr: []const u8) bool {
    return std.mem.eql(u8, addr, "::1") or std.mem.eql(u8, addr, "0:0:0:0:0:0:0:1");
}

fn isLoopbackIpv4Literal(addr: []const u8) bool {
    if (!std.mem.startsWith(u8, addr, "127.")) return false;
    var octets: usize = 0;
    var it = std.mem.splitScalar(u8, addr, '.');
    while (it.next()) |part| {
        if (part.len == 0 or part.len > 3) return false;
        if (part.len > 1 and part[0] == '0') return false;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        _ = std.fmt.parseInt(u8, part, 10) catch return false;
        octets += 1;
    }
    return octets == 4;
}

fn isLoopbackHostnameOrIpv4(host: []const u8) bool {
    if (host.len == 0) return false;
    const no_dot = if (host[host.len - 1] == '.') host[0 .. host.len - 1] else host;
    if (std.ascii.eqlIgnoreCase(no_dot, "localhost")) return true;
    return isLoopbackIpv4Literal(host);
}

/// Returns `true` when an HTTP `Host` header value (or origin authority) names a loopback
/// address: `localhost` (case-insensitive, optional single trailing `.`), `127.0.0.0/8`,
/// `[::1]`, `::1`, or `[0:0:0:0:0:0:0:1]` / `0:0:0:0:0:0:0:1`, with optional `:port`.
pub fn isLoopbackHostValue(host: []const u8) bool {
    const trimmed = std.mem.trim(u8, host, " \t");
    if (trimmed.len == 0) return false;

    if (trimmed[0] == '[') {
        const close_idx = std.mem.indexOfScalar(u8, trimmed, ']') orelse return false;
        const inner = trimmed[1..close_idx];
        if (!isLoopbackIpv6Literal(inner)) return false;
        if (close_idx + 1 == trimmed.len) return true;
        if (trimmed[close_idx + 1] != ':') return false;
        return isValidHttpPort(trimmed[close_idx + 2 ..]);
    }

    if (std.mem.indexOfScalar(u8, trimmed, ':')) |first_colon| {
        if (std.mem.lastIndexOfScalar(u8, trimmed, ':').? != first_colon) {
            return isLoopbackIpv6Literal(trimmed);
        }
        return isLoopbackHostnameOrIpv4(trimmed[0..first_colon]) and isValidHttpPort(trimmed[first_colon + 1 ..]);
    }

    return isLoopbackHostnameOrIpv4(trimmed);
}

/// Loopback CSRF and DNS-rebinding guard for unauthenticated local HTTP servers:
/// - When `host_header` is present, it MUST be a loopback host (`localhost`, `127.0.0.1`,
///   `[::1]`, `::1`, optional `:port`) — rejecting DNS-rebinding `Host: evil.com:8765`.
/// - When `origin_header` is absent or empty, allows non-browser CLI/curl/SDK/MCP clients.
/// - When `origin_header` is present, it MUST parse as `http://` or `https://` with a
///   loopback authority (`localhost`, `127.0.0.1`, `[::1]`, optional `:port`) — rejecting
///   cross-origin browser requests (`Origin: https://evil.com`) and opaque `Origin: null`.
pub fn isLoopbackRequestOriginAllowed(host_header: ?[]const u8, origin_header: ?[]const u8) bool {
    if (host_header) |h| {
        if (!isLoopbackHostValue(h)) return false;
    }

    const raw_origin = origin_header orelse return true;
    const origin = std.mem.trim(u8, raw_origin, " \t");
    if (origin.len == 0) return true;

    const authority: []const u8 = if (origin.len >= 7 and std.ascii.eqlIgnoreCase(origin[0..7], "http://"))
        origin[7..]
    else if (origin.len >= 8 and std.ascii.eqlIgnoreCase(origin[0..8], "https://"))
        origin[8..]
    else
        return false;

    if (authority.len == 0 or authority[0] == ' ' or authority[0] == '\t') return false;
    // RFC 3986 / RFC 6454: IPv6 literals inside URL origins must be bracketed (`[::1]`).
    if (authority[0] != '[') {
        if (std.mem.indexOfScalar(u8, authority, ':')) |first_colon| {
            if (std.mem.lastIndexOfScalar(u8, authority, ':').? != first_colon) return false;
        }
    }
    return isLoopbackHostValue(authority);
}

/// Thread-safe registry of live accepted client socket fds so HTTP daemon shutdown
/// can `shutdown(.both)` in-flight sockets without touching closed/reused fds.
pub const OpenFdTracker = struct {
    mutex: Io.Mutex = .init,
    fds: std.ArrayList(std.posix.fd_t) = .empty,

    pub fn deinit(self: *OpenFdTracker, allocator: Allocator, io: Io) void {
        self.mutex.lockUncancelable(io);
        std.debug.assert(self.fds.items.len == 0);
        self.fds.deinit(allocator);
        self.mutex.unlock(io);
    }

    /// Registers `fd` unless `stop_flag` is already set. Returns `false` if stopping.
    pub fn register(
        self: *OpenFdTracker,
        allocator: Allocator,
        io: Io,
        fd: std.posix.fd_t,
        stop_flag: *const std.atomic.Value(bool),
        warn_prefix: []const u8,
    ) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (stop_flag.load(.seq_cst)) return false;
        self.fds.append(allocator, fd) catch |err| {
            var wbuf: [192]u8 = undefined;
            if (std.fmt.bufPrint(&wbuf, "{s}: warning: failed to track open connection fd ({s})\n", .{ warn_prefix, @errorName(err) })) |msg| {
                writeStderrBestEffort(io, msg);
            } else |_| {}
        };
        return true;
    }

    /// Unregisters `fd` (MUST be called before `stream.close(io)`).
    pub fn unregister(self: *OpenFdTracker, io: Io, fd: std.posix.fd_t) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.fds.items, 0..) |item, idx| {
            if (item == fd) {
                _ = self.fds.swapRemove(idx);
                break;
            }
        }
    }

    pub fn contains(self: *OpenFdTracker, io: Io, fd: std.posix.fd_t) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return std.mem.indexOfScalar(std.posix.fd_t, self.fds.items, fd) != null;
    }

    pub fn shutdownAll(self: *OpenFdTracker, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.fds.items) |fd| {
            const s: Io.net.Stream = .{ .socket = .{ .handle = fd, .address = undefined } };
            // Best-effort shutdown; peer may have already closed the socket.
            s.shutdown(io, .both) catch {};
        }
    }
};

pub const PollAcceptResult = enum { ready, timeout, error_backoff };

/// Polls a listening socket up to `timeout_ms` on POSIX so accept loops can periodically
/// reap finished workers / sweep idle sessions without blocking indefinitely.
pub fn pollListenerReadable(fd: std.posix.fd_t, timeout_ms: i32) PollAcceptResult {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) {
        return .ready;
    }
    var pfd = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = std.posix.poll(&pfd, timeout_ms) catch return .timeout;
    if (ready == 0) return .timeout;
    if ((pfd[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) return .error_backoff;
    return .ready;
}

pub fn rejectServerBusy(io: Io, stream: Io.net.Stream) void {
    writeStreamBestEffort(io, stream, SERVER_BUSY_HTTP_RESPONSE);
    stream.close(io);
}

var g_umask_mutex: Io.Mutex = .init;

pub const setTcpNoDelay = native.net_util.setTcpNoDelay;

pub fn setProcessUmask(mask: u32) u32 {
    if (builtin.link_libc) {
        return @intCast(std.c.umask(@intCast(mask)));
    } else if (builtin.os.tag == .linux) {
        return @intCast(std.os.linux.syscall1(.umask, mask));
    } else {
        return 0;
    }
}

/// Binds an `AF_UNIX` listening socket with owner-only `0600` permissions (ensuring parent
/// directory, unlinking any stale socket, clamping umask to `0077` under a mutex so concurrent
/// `mkdir` keeps owner `+x` while masking all group/other bits, and enforcing `chmod 0600`).
pub fn bindUnixSocket0600(io: Io, socket_path: []const u8, kernel_backlog: u31) !Io.net.Server {
    if (std.fs.path.dirname(socket_path)) |parent| {
        if (parent.len > 0) try store.ensureDir(io, parent);
    }
    store.deleteFileAuto(io, socket_path);

    const ua = try Io.net.UnixAddress.init(socket_path);
    var net_srv = blk: {
        g_umask_mutex.lockUncancelable(io);
        defer g_umask_mutex.unlock(io);
        const old_umask = setProcessUmask(0o077);
        defer _ = setProcessUmask(old_umask);
        break :blk try ua.listen(io, .{ .kernel_backlog = kernel_backlog });
    };
    errdefer {
        net_srv.deinit(io);
        store.deleteFileAuto(io, socket_path);
    }

    if (builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
        try Io.Dir.cwd().setFilePermissions(io, socket_path, Io.File.Permissions.fromMode(0o600), .{});
    }
    return net_srv;
}

/// Filesystem `(dev, ino)` identity of a bound Unix socket path (used for race-safe cleanup).
pub const SocketIdentity = struct {
    dev: u64,
    ino: u64,

    pub fn eql(a: SocketIdentity, b: SocketIdentity) bool {
        return a.dev == b.dev and a.ino == b.ino;
    }
};

/// Returns the `(dev, ino)` filesystem identity of `path` without following symlinks (`lstat`),
/// or `null` if `path` does not exist or cannot be stat'd.
pub fn statPathIdentity(io: Io, path: []const u8) ?SocketIdentity {
    if (path.len == 0) return null;
    if (comptime builtin.os.tag == .linux) {
        if (path.len >= std.posix.PATH_MAX) return null;
        var zbuf: [std.posix.PATH_MAX]u8 = undefined;
        @memcpy(zbuf[0..path.len], path);
        zbuf[path.len] = 0;
        const path_z: [:0]const u8 = zbuf[0..path.len :0];

        const linux = std.os.linux;
        const flags: u32 = linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW;
        while (true) {
            var stx = std.mem.zeroes(linux.Statx);
            switch (linux.errno(linux.statx(linux.AT.FDCWD, path_z.ptr, flags, .{ .INO = true }, &stx))) {
                .SUCCESS => return .{
                    .dev = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor),
                    .ino = stx.ino,
                },
                .INTR => continue,
                else => return null,
            }
        }
    } else if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
        if (path.len >= std.posix.PATH_MAX) return null;
        var zbuf: [std.posix.PATH_MAX]u8 = undefined;
        @memcpy(zbuf[0..path.len], path);
        zbuf[path.len] = 0;
        const path_z: [:0]const u8 = zbuf[0..path.len :0];

        while (true) {
            var st = std.mem.zeroes(std.posix.Stat);
            switch (std.posix.errno(std.posix.system.fstatat(std.posix.AT.FDCWD, path_z.ptr, &st, std.posix.AT.SYMLINK_NOFOLLOW))) {
                .SUCCESS => {
                    const dev_u64: u64 = if (@typeInfo(@TypeOf(st.dev)).int.signedness == .signed)
                        @bitCast(@as(i64, st.dev))
                    else
                        @intCast(st.dev);
                    const ino_u64: u64 = if (@typeInfo(@TypeOf(st.ino)).int.signedness == .signed)
                        @bitCast(@as(i64, st.ino))
                    else
                        @intCast(st.ino);
                    return .{
                        .dev = dev_u64,
                        .ino = ino_u64,
                    };
                },
                .INTR => continue,
                else => return null,
            }
        }
    } else {
        const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
        return .{ .dev = 0, .ino = @intCast(st.inode) };
    }
}

/// Exclusive non-blocking lifetime lock on `<socket_path>.lock` paired with `(dev, ino)`
/// ownership tracking so live Unix listeners can never be clobbered or unlinked by another process.
pub const UnixSocketLock = struct {
    lock_file: ?Io.File = null,
    bound_id: ?SocketIdentity = null,

    /// Acquires an exclusive non-blocking `flock` on `<socket_path>.lock` (mode `0600`).
    /// Fails closed with `error.AddressInUse` when another live listener holds the lock,
    /// and propagates filesystem/permission errors instead of proceeding unlocked.
    pub fn acquire(io: Io, socket_path: []const u8) !UnixSocketLock {
        if (std.fs.path.dirname(socket_path)) |parent| {
            if (parent.len > 0) try store.ensureDir(io, parent);
        }
        var lock_buf: [4096]u8 = undefined;
        const lock_path = std.fmt.bufPrint(&lock_buf, "{s}.lock", .{socket_path}) catch return error.NameTooLong;
        const f = try store.createFileAuto(io, lock_path, .{
            .truncate = false,
            .read = true,
            .permissions = Io.File.Permissions.fromMode(0o600),
        });
        errdefer f.close(io);

        const locked = try f.tryLock(io, .exclusive);
        if (!locked) return error.AddressInUse;

        return .{
            .lock_file = f,
            .bound_id = null,
        };
    }

    /// Records the filesystem `(dev, ino)` identity of the bound socket at `socket_path`.
    pub fn recordBoundPath(self: *UnixSocketLock, io: Io, socket_path: []const u8) void {
        self.bound_id = statPathIdentity(io, socket_path);
    }

    /// Unlinks `socket_path` ONLY if its current `(dev, ino)` still matches the bound socket
    /// identity recorded via `recordBoundPath`, then releases `<socket_path>.lock`.
    pub fn cleanup(self: *UnixSocketLock, io: Io, socket_path: []const u8) void {
        if (self.bound_id) |want| {
            if (statPathIdentity(io, socket_path)) |cur| {
                if (cur.eql(want)) {
                    store.deleteFileAuto(io, socket_path);
                }
            }
            self.bound_id = null;
        }
        self.release(io);
    }

    /// Releases `<socket_path>.lock` without unlinking `socket_path` (idempotent).
    pub fn release(self: *UnixSocketLock, io: Io) void {
        if (self.lock_file) |f| {
            f.unlock(io);
            f.close(io);
            self.lock_file = null;
        }
    }
};

/// Owned `0600` `AF_UNIX` listening socket guarded by `UnixSocketLock`:
/// - Acquires exclusive non-blocking `<socket_path>.lock` BEFORE unlinking stale sockets.
/// - Fails closed with `error.AddressInUse` if another live listener owns the path.
/// - Records bound `(dev, ino)` and `cleanup()` unlinks `<socket_path>` ONLY on inode match.
pub const BoundUnixListener = struct {
    server: Io.net.Server,
    lock: UnixSocketLock,
    socket_path: []u8,

    pub fn bind(allocator: Allocator, io: Io, socket_path: []const u8, kernel_backlog: u31) !BoundUnixListener {
        const owned_path = try allocator.dupe(u8, socket_path);
        errdefer allocator.free(owned_path);

        var lock = try UnixSocketLock.acquire(io, owned_path);
        errdefer lock.release(io);

        const server = try bindUnixSocket0600(io, owned_path, kernel_backlog);
        lock.recordBoundPath(io, owned_path);

        return .{
            .server = server,
            .lock = lock,
            .socket_path = owned_path,
        };
    }

    pub fn boundIdentity(self: *const BoundUnixListener) ?SocketIdentity {
        return self.lock.bound_id;
    }

    pub fn cleanup(self: *BoundUnixListener, allocator: Allocator, io: Io) void {
        self.server.deinit(io);
        self.lock.cleanup(io, self.socket_path);
        allocator.free(self.socket_path);
        self.* = undefined;
    }
};

pub fn pokeTcpListener(io: Io, ip: Io.net.IpAddress) void {
    const connect_addr: Io.net.IpAddress = switch (ip) {
        .ip4 => |v4| if (std.mem.allEqual(u8, &v4.bytes, 0))
            .{ .ip4 = .loopback(v4.port) }
        else
            ip,
        .ip6 => |v6| if (std.mem.allEqual(u8, &v6.bytes, 0))
            .{ .ip6 = .loopback(v6.port) }
        else
            ip,
    };
    if (connect_addr.connect(io, .{ .mode = .stream })) |s| {
        s.close(io);
    } else |_| {
        // Intentional: listener may already be closed during shutdown.
    }
}

pub fn pokeUnixListener(io: Io, socket_path: []const u8) void {
    const ua = Io.net.UnixAddress.init(socket_path) catch return;
    if (ua.connect(io)) |s| {
        s.close(io);
    } else |_| {
        // Intentional: socket may already be closed or unlinked during shutdown.
    }
}

test "http_server: findHeader, target splitting, query decoding, header validation" {
    const gpa = std.testing.allocator;

    const hdrs = [_]Header{
        .{ .name = "Content-Type", .value = " application/json " },
        .{ .name = "X-Custom-Token", .value = "abc123" },
    };
    try std.testing.expectEqualStrings("application/json", findHeader(&hdrs, "content-type").?);
    try std.testing.expectEqualStrings("abc123", findHeader(&hdrs, "X-CUSTOM-TOKEN").?);
    try std.testing.expect(findHeader(&hdrs, "missing") == null);

    try std.testing.expect(isValidHeaderName("Authorization"));
    try std.testing.expect(!isValidHeaderName(""));
    try std.testing.expect(!isValidHeaderName("Bad:Name"));
    try std.testing.expect(!isValidHeaderName("Bad\r\nName"));
    try std.testing.expect(isSafeHeaderValue("Bearer tok-1"));
    try std.testing.expect(!isSafeHeaderValue("bad\r\ninject"));
    try std.testing.expect(!isSafeHeaderValue("bad\x00nul"));

    const t1 = splitTarget("/sessions/abc/?cwd=%2Ftmp%2Fmy+dir&follow=0#top");
    try std.testing.expectEqualStrings("/sessions/abc/", t1.path);
    try std.testing.expectEqualStrings("/sessions/abc", normalizePath(t1.path));
    try std.testing.expectEqualStrings("/", normalizePath("/"));
    try std.testing.expectEqualStrings("cwd=%2Ftmp%2Fmy+dir&follow=0", t1.query);
    try std.testing.expectEqualStrings("top", t1.fragment);

    try std.testing.expectEqualStrings("0", getQueryParam(t1.query, "follow").?);
    const decoded = (try getQueryParamDecoded(gpa, t1.query, "cwd")).?;
    defer gpa.free(decoded);
    try std.testing.expectEqualStrings("/tmp/my dir", decoded);
}

test "http_server: respondJsonWithHeaders preserves more than 8 extra headers" {
    const gpa = std.testing.allocator;

    var in_r = Io.Reader.fixed("GET /test HTTP/1.1\r\nHost: localhost\r\n\r\n");
    var out_w: Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();

    var srv = std.http.Server.init(&in_r, &out_w.writer);
    var req = try srv.receiveHead();

    var extra: [20]Header = undefined;
    var name_bufs: [20][16]u8 = undefined;
    for (0..20) |i| {
        const n = std.fmt.bufPrint(&name_bufs[i], "X-Extra-{d}", .{i}) catch unreachable;
        extra[i] = .{ .name = n, .value = "ok" };
    }

    try respondJsonWithHeaders(&req, .ok, false, &extra, "{\"n\":20}");
    const wire = out_w.written();
    try std.testing.expect(std.mem.indexOf(u8, wire, "Content-Type: application/json\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "X-Extra-0: ok\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, wire, "X-Extra-19: ok\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, wire, "\r\n\r\n{\"n\":20}"));
}

test "http_server: readServerRequestBody rejects oversized Content-Length before 100 Continue" {
    const gpa = std.testing.allocator;

    var in_r = Io.Reader.fixed("POST /upload HTTP/1.1\r\nHost: localhost\r\nExpect: 100-continue\r\nContent-Length: 999999\r\n\r\n");
    var out_w: Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();

    var srv = std.http.Server.init(&in_r, &out_w.writer);
    var req = try srv.receiveHead();

    try std.testing.expectError(error.PayloadTooLarge, readServerRequestBody(gpa, &req, 1024));
    try std.testing.expectEqual(@as(usize, 0), out_w.written().len);
    try respondJson(&req, .payload_too_large, false, "{\"error\":\"too large\"}");
    const wire = out_w.written();
    try std.testing.expect(std.mem.indexOf(u8, wire, "100 Continue") == null);
    try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.1 413"));
}

test "http_server: beginSseStream omits Transfer-Encoding: chunked on HTTP/1.0" {
    const gpa = std.testing.allocator;

    {
        var in_r = Io.Reader.fixed("GET /events HTTP/1.0\r\nHost: localhost\r\n\r\n");
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var srv = std.http.Server.init(&in_r, &out_w.writer);
        var req = try srv.receiveHead();

        var buf: [256]u8 = undefined;
        var sse = try beginSseStream(&req, &buf);
        try std.testing.expect(!sse.chunked);
        try writeSseChunk(&sse, "data: hi\n\n");
        try endSseStream(&sse);

        const wire = out_w.written();
        try std.testing.expect(std.mem.startsWith(u8, wire, "HTTP/1.0 200"));
        try std.testing.expect(std.mem.indexOf(u8, wire, "transfer-encoding") == null);
        try std.testing.expect(std.mem.endsWith(u8, wire, "\r\n\r\ndata: hi\n\n"));
    }

    {
        var in_r = Io.Reader.fixed("GET /events HTTP/1.1\r\nHost: localhost\r\n\r\n");
        var out_w: Io.Writer.Allocating = .init(gpa);
        defer out_w.deinit();
        var srv = std.http.Server.init(&in_r, &out_w.writer);
        var req = try srv.receiveHead();

        var buf: [256]u8 = undefined;
        var sse = try beginSseStream(&req, &buf);
        try std.testing.expect(sse.chunked);
        try writeSseChunk(&sse, "data: hi\n\n");
        try endSseStream(&sse);

        const wire = out_w.written();
        try std.testing.expect(std.mem.indexOf(u8, wire, "transfer-encoding: chunked\r\n") != null);
        try std.testing.expect(std.mem.endsWith(u8, wire, "\r\n\r\na\r\ndata: hi\n\n\r\n0\r\n\r\n"));
    }
}

test "http_server: verifyBearerToken and OpenFdTracker invariants" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(verifyBearerToken(null, null));
    try std.testing.expect(!verifyBearerToken("secret-tok", null));
    try std.testing.expect(!verifyBearerToken("secret-tok", "Basic abc"));
    try std.testing.expect(!verifyBearerToken("secret-tok", "Bearer wrong"));
    try std.testing.expect(verifyBearerToken("secret-tok", "Bearer secret-tok"));
    try std.testing.expect(verifyBearerToken("secret-tok", "  bearer   secret-tok  "));

    if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
        var tracker = OpenFdTracker{};
        defer tracker.deinit(gpa, io);
        var stop = std.atomic.Value(bool).init(false);

        try std.testing.expect(tracker.register(gpa, io, 42, &stop, "test"));
        try std.testing.expect(tracker.contains(io, 42));
        tracker.unregister(io, 42);
        try std.testing.expect(!tracker.contains(io, 42));

        stop.store(true, .seq_cst);
        try std.testing.expect(!tracker.register(gpa, io, 43, &stop, "test"));
    }
}

test "http_server: isLoopbackHostValue and isLoopbackRequestOriginAllowed guard CSRF & DNS rebinding" {
    // Valid loopback Host values (with & without ports).
    try std.testing.expect(isLoopbackHostValue("localhost"));
    try std.testing.expect(isLoopbackHostValue("LOCALHOST"));
    try std.testing.expect(isLoopbackHostValue("localhost."));
    try std.testing.expect(isLoopbackHostValue("localhost:8765"));
    try std.testing.expect(isLoopbackHostValue("localhost.:7842"));
    try std.testing.expect(isLoopbackHostValue("127.0.0.1"));
    try std.testing.expect(isLoopbackHostValue("127.0.0.1:8765"));
    try std.testing.expect(isLoopbackHostValue("127.255.0.2:65535"));
    try std.testing.expect(isLoopbackHostValue("[::1]"));
    try std.testing.expect(isLoopbackHostValue("[::1]:8765"));
    try std.testing.expect(isLoopbackHostValue("::1"));
    try std.testing.expect(isLoopbackHostValue("[0:0:0:0:0:0:0:1]:8765"));
    try std.testing.expect(isLoopbackHostValue("0:0:0:0:0:0:0:1"));
    try std.testing.expect(isLoopbackHostValue("  localhost:8080  "));

    // Invalid / non-loopback / malformed Host values.
    try std.testing.expect(!isLoopbackHostValue(""));
    try std.testing.expect(!isLoopbackHostValue("   "));
    try std.testing.expect(!isLoopbackHostValue("evil.com"));
    try std.testing.expect(!isLoopbackHostValue("evil.com:8765"));
    try std.testing.expect(!isLoopbackHostValue("127.0.0.1.evil.com"));
    try std.testing.expect(!isLoopbackHostValue("127.0.0.1.evil.com:8765"));
    try std.testing.expect(!isLoopbackHostValue("localhost.evil.com"));
    try std.testing.expect(!isLoopbackHostValue("localhost.evil.com:8765"));
    try std.testing.expect(!isLoopbackHostValue("localhost.."));
    try std.testing.expect(!isLoopbackHostValue("sub.localhost"));
    try std.testing.expect(!isLoopbackHostValue("127.0.0.256"));
    try std.testing.expect(!isLoopbackHostValue("127.0.0.01"));
    try std.testing.expect(!isLoopbackHostValue("128.0.0.1"));
    try std.testing.expect(!isLoopbackHostValue("localhost:"));
    try std.testing.expect(!isLoopbackHostValue("localhost:0"));
    try std.testing.expect(!isLoopbackHostValue("localhost:99999"));
    try std.testing.expect(!isLoopbackHostValue("localhost:abc"));
    try std.testing.expect(!isLoopbackHostValue("localhost:8765/path"));
    try std.testing.expect(!isLoopbackHostValue("localhost@evil.com"));
    try std.testing.expect(!isLoopbackHostValue("[::1]:"));
    try std.testing.expect(!isLoopbackHostValue("[::1]:99999"));
    try std.testing.expect(!isLoopbackHostValue("[::2]:8765"));
    try std.testing.expect(!isLoopbackHostValue("[localhost]"));
    try std.testing.expect(!isLoopbackHostValue("[127.0.0.1]"));
    try std.testing.expect(!isLoopbackHostValue("::1:8765"));

    // Allowed request Host + Origin combinations.
    try std.testing.expect(isLoopbackRequestOriginAllowed(null, null));
    try std.testing.expect(isLoopbackRequestOriginAllowed("127.0.0.1:7842", null));
    try std.testing.expect(isLoopbackRequestOriginAllowed("localhost:8765", ""));
    try std.testing.expect(isLoopbackRequestOriginAllowed("localhost:8765", "   "));
    try std.testing.expect(isLoopbackRequestOriginAllowed("localhost:8765", "http://localhost:3000"));
    try std.testing.expect(isLoopbackRequestOriginAllowed("127.0.0.1:8765", "https://127.0.0.1"));
    try std.testing.expect(isLoopbackRequestOriginAllowed("127.0.0.1:8765", "http://127.0.0.1:5173"));
    try std.testing.expect(isLoopbackRequestOriginAllowed("[::1]:8765", "http://[::1]:3000"));
    try std.testing.expect(isLoopbackRequestOriginAllowed("[::1]:8765", "https://[::1]"));
    try std.testing.expect(isLoopbackRequestOriginAllowed("localhost", "HTTP://LOCALHOST:8080"));
    try std.testing.expect(isLoopbackRequestOriginAllowed(null, "http://localhost:8080"));

    // Rejected DNS-rebinding Host headers (even when Origin is absent).
    try std.testing.expect(!isLoopbackRequestOriginAllowed("evil.com:8765", null));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("127.0.0.1.evil.com:8765", null));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("", null));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("evil.com:8765", "http://localhost:3000"));

    // Rejected cross-origin / opaque / malformed Origin headers.
    try std.testing.expect(!isLoopbackRequestOriginAllowed("127.0.0.1:8765", "https://evil.com"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("127.0.0.1:8765", "http://127.0.0.1.evil.com:8765"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("localhost:8765", "https://localhost.evil.com"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("localhost:8765", "null"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("localhost:8765", "file://localhost"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("localhost:8765", "ws://localhost:8765"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("localhost:8765", "http://localhost:8765/path"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("localhost:8765", "http://localhost@evil.com"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("localhost:8765", "http://::1"));
    try std.testing.expect(!isLoopbackRequestOriginAllowed("localhost:8765", "http:// localhost"));
}

test "http_server: BoundUnixListener refuses live-lock clobber and verifies inode before unlink" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;

    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const dir = try std.fmt.allocPrint(gpa, "/tmp/hz-ulock-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, dir);
        gpa.free(dir);
    }
    const sock_path = try std.fmt.allocPrint(gpa, "{s}/srv.sock", .{dir});
    defer gpa.free(sock_path);

    // 1. Bind first listener; verify 0600 permissions and recorded (dev, ino).
    var first = try BoundUnixListener.bind(gpa, io, sock_path, 16);
    const first_id = first.boundIdentity().?;
    try std.testing.expect(first_id.ino != 0);
    const st = try Io.Dir.cwd().statFile(io, sock_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);

    // 2. Second concurrent bind on the same path MUST fail closed with AddressInUse
    //    and MUST NOT unlink or alter the live first listener's socket inode.
    try std.testing.expectError(error.AddressInUse, BoundUnixListener.bind(gpa, io, sock_path, 16));
    const after_refusal_id = statPathIdentity(io, sock_path).?;
    try std.testing.expect(first_id.eql(after_refusal_id));

    // 3. Normal cleanup unlinks socket_path when inode matches and releases the lock.
    first.cleanup(gpa, io);
    try std.testing.expect(statPathIdentity(io, sock_path) == null);

    // 4. Rebinding after cleanup succeeds (lock was released), and if an external actor
    //    replaces socket_path with a different inode, cleanup MUST NOT unlink the replacement.
    var second = try BoundUnixListener.bind(gpa, io, sock_path, 16);
    const second_id = second.boundIdentity().?;
    try std.testing.expect(second_id.ino != 0);

    // Simulate external replacement at sock_path with a distinct inode.
    store.deleteFileAuto(io, sock_path);
    const replacement = try store.createFileAuto(io, sock_path, .{
        .truncate = true,
        .permissions = Io.File.Permissions.fromMode(0o600),
    });
    replacement.close(io);
    const replacement_id = statPathIdentity(io, sock_path).?;
    try std.testing.expect(!second_id.eql(replacement_id));

    second.cleanup(gpa, io);
    // Replacement file MUST still exist with its own inode intact!
    const preserved_id = statPathIdentity(io, sock_path).?;
    try std.testing.expect(replacement_id.eql(preserved_id));
}

test "http_server: sequential initStreaming writes to a regular file append without overwriting offset 0" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const path = try std.fmt.allocPrint(gpa, "/tmp/hz-streaming-write-{s}.txt", .{&hex});
    defer {
        store.deleteFileAuto(io, path);
        gpa.free(path);
    }

    {
        const f = try store.createFileAuto(io, path, .{
            .truncate = true,
            .read = true,
            .permissions = Io.File.Permissions.fromMode(0o600),
        });
        defer f.close(io);

        writeFileBestEffort(io, f, "first-line\n");
        writeFileBestEffort(io, f, "second-line\n");
        writeFileBestEffort(io, f, "third-line\n");
    }

    const content = try store.readFileAllocAuto(gpa, io, path, 4096);
    defer gpa.free(content);
    try std.testing.expectEqualStrings("first-line\nsecond-line\nthird-line\n", content);
}
