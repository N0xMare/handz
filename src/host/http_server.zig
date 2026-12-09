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

// =============================================================================
// Header & Target Helpers
// =============================================================================

/// Case-insensitive header lookup returning the first matching header value (trimmed of OWS).
pub fn findHeader(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) {
            return std.mem.trim(u8, h.value, " \t");
        }
    }
    return null;
}

/// Validates an HTTP header field name (non-empty, no whitespace, ':', control chars, or non-ASCII).
pub fn isValidHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ':') return false;
    }
    return true;
}

/// Validates an HTTP header field value (no CR, LF, or NUL to prevent header injection).
pub fn isSafeHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

/// Splits a request target into `path`, `query` (after `?`), and `fragment` (after `#`).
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

/// Strips trailing `/` from non-root paths (`/sessions/` -> `/sessions`, `/` -> `/`).
pub fn normalizePath(path: []const u8) []const u8 {
    if (path.len <= 1) return path;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

/// Extracts the raw value of query parameter `name` (or `null` if absent).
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

/// Extracts and percent-decodes (`+` -> space, `%XX` -> byte) query parameter `name`.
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

// =============================================================================
// Best-Effort I/O Helpers
// =============================================================================

/// Intentional best-effort write+flush (for disconnected sockets or terminal diagnostics).
pub fn writeBestEffort(writer: *Io.Writer, data: []const u8) void {
    writer.writeAll(data) catch return;
    writer.flush() catch {};
}

/// Writes `data` completely to an `Io.net.Stream` and flushes.
pub fn writeAllStream(io: Io, stream: Io.net.Stream, data: []const u8) !void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(data);
    try sw.interface.flush();
}

/// Intentional best-effort stream write (peer disconnect / EPIPE is non-fatal).
pub fn writeStreamBestEffort(io: Io, stream: Io.net.Stream, data: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    writeBestEffort(&sw.interface, data);
}

/// Intentional best-effort write to stderr for diagnostic / warning messages.
pub fn writeStderrBestEffort(io: Io, text: []const u8) void {
    var buf: [2048]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    writeBestEffort(&w.interface, text);
}

/// Intentional best-effort write to stdout.
pub fn writeStdoutBestEffort(io: Io, text: []const u8) void {
    var buf: [2048]u8 = undefined;
    var w: Io.File.Writer = .init(.stdout(), io, &buf);
    writeBestEffort(&w.interface, text);
}

// =============================================================================
// `std.http.Server.Request` Shared Framing Adapters (TCP + AF_UNIX + SSE)
// =============================================================================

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

/// Responds to a `std.http.Server.Request` with explicit status, keep-alive, and extra headers.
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

/// Best-effort variant of `respond` for handlers where client disconnect (EPIPE/ECONNRESET) is non-fatal.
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

/// Responds with `Content-Type: application/json`.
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

/// Best-effort JSON response for HTTP handlers where client disconnect is non-fatal.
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

/// Responds with `Content-Type: application/json` plus arbitrary caller-supplied headers.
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

/// Writes one complete SSE frame (chunked on HTTP/1.1, raw on HTTP/1.0) and flushes immediately.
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

/// Terminates a chunked HTTP/1.1 SSE stream cleanly with `0\r\n\r\n` (no-op for HEAD or HTTP/1.0).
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

/// Sends a static `503 Service Unavailable` JSON response and closes `stream`.
pub fn rejectServerBusy(io: Io, stream: Io.net.Stream) void {
    writeStreamBestEffort(io, stream, SERVER_BUSY_HTTP_RESPONSE);
    stream.close(io);
}

// =============================================================================
// Shared Socket Lifecycle Helpers (TCP_NODELAY, AF_UNIX 0600 Bind, Wakeup)
// =============================================================================

var g_umask_mutex: Io.Mutex = .init;

/// Disables Nagle's algorithm (`TCP_NODELAY`) on a TCP socket (delegated to `native.net_util`).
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

/// Unblocks a blocking TCP `accept()` call reliably across macOS and Linux via best-effort self-connect.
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

/// Unblocks a blocking `AF_UNIX` `accept()` call via best-effort self-connect.
pub fn pokeUnixListener(io: Io, socket_path: []const u8) void {
    const ua = Io.net.UnixAddress.init(socket_path) catch return;
    if (ua.connect(io)) |s| {
        s.close(io);
    } else |_| {
        // Intentional: socket may already be closed or unlinked during shutdown.
    }
}

// =============================================================================
// Unit Tests
// =============================================================================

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

    // HTTP/1.0: raw stream without chunked header or chunk framing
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

    // HTTP/1.1: chunked framing preserved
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
