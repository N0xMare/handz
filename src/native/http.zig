const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const net_util = @import("net_util.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = core.providers.mod.Header;
const NetworkErrorKind = core.harness.NetworkErrorKind;

pub const setTcpNoDelay = net_util.setTcpNoDelay;
pub const isLoopbackHost = net_util.isLoopbackHost;

const is_posix_sockets = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

/// Thread-safe socket fd tracker enabling immediate cancellation of blocked
/// connects, header waits, and streaming reads via `shutdown(.both)`.
/// `mutex` is held across `shutdownHandle` in `abort()` so `clear(io)` cannot return
/// (and the owner cannot `close(fd)`) while a concurrent `shutdown(fd)` is in flight.
pub const SocketGuard = struct {
    mutex: Io.Mutex = .init,
    fd: std.atomic.Value(i32) = .init(-1),
    aborted: std.atomic.Value(bool) = .init(false),

    pub fn track(self: *SocketGuard, io: Io, handle: std.posix.fd_t) error{Cancelled}!void {
        const handle_i32: i32 = @intCast(handle);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.aborted.load(.seq_cst)) {
            self.fd.store(-1, .seq_cst);
            shutdownHandle(io, handle);
            return error.Cancelled;
        }
        self.fd.store(handle_i32, .seq_cst);
    }

    pub fn clear(self: *SocketGuard, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.fd.store(-1, .seq_cst);
    }

    pub fn clearIfFd(self: *SocketGuard, io: Io, handle: std.posix.fd_t) void {
        const handle_i32: i32 = @intCast(handle);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.fd.load(.seq_cst) == handle_i32) {
            self.fd.store(-1, .seq_cst);
        }
    }

    pub fn abort(self: *SocketGuard, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.aborted.store(true, .seq_cst);
        const prev = self.fd.swap(-1, .seq_cst);
        if (prev >= 0) {
            shutdownHandle(io, @intCast(prev));
        }
    }

    pub fn reset(self: *SocketGuard, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.aborted.store(false, .seq_cst);
        self.fd.store(-1, .seq_cst);
    }

    pub fn isAborted(self: *const SocketGuard) bool {
        return self.aborted.load(.seq_cst);
    }

    fn shutdownHandle(io: Io, handle: std.posix.fd_t) void {
        const stream: Io.net.Stream = .{
            .socket = .{
                .handle = handle,
                .address = undefined,
            },
        };
        stream.shutdown(io, .both) catch {};
    }
};

pub const HttpResponse = struct {
    status: u16,
    content_type: []u8,
    retry_after: ?[]u8,
    /// Populated when non-streaming or status >= 400; empty when streamed via `on_chunk`.
    body: []u8,
    streamed: bool,
    response_started: bool,
    /// All response headers captured from the HTTP response head (owned by `HttpResponse`,
    /// freed in `deinit`). Header names and values are trimmed of leading/trailing ASCII whitespace.
    response_headers: []RawHeader = &.{},

    /// Case-insensitive lookup across `response_headers` (returns the last matching value,
    /// or `null` if absent).
    pub fn getHeader(self: *const HttpResponse, name: []const u8) ?[]const u8 {
        var i: usize = self.response_headers.len;
        while (i > 0) {
            i -= 1;
            if (std.ascii.eqlIgnoreCase(self.response_headers[i].name, name)) {
                return self.response_headers[i].value;
            }
        }
        return null;
    }

    pub fn deinit(self: *HttpResponse, allocator: Allocator) void {
        if (self.content_type.len > 0) allocator.free(self.content_type);
        if (self.retry_after) |ra| allocator.free(ra);
        if (self.body.len > 0) allocator.free(self.body);
        freeRawHeaders(allocator, self.response_headers);
        self.content_type = &.{};
        self.retry_after = null;
        self.body = &.{};
        self.response_headers = &.{};
    }
};

/// Sentinel error a `ChunkCallback` may return to stop reading a streaming response early
/// while still receiving the populated `HttpResponse` (including `status`, `content_type`,
/// and `response_headers`).
pub const StreamControlError = error{StopStream};

pub const ChunkCallback = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, chunk: []const u8) anyerror!void,

    pub fn emit(self: ChunkCallback, chunk: []const u8) anyerror!void {
        try self.func(self.ctx, chunk);
    }
};

pub const RawHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const RequestOptions = struct {
    headers: []const RawHeader = &.{},
    body: ?[]const u8 = null,
    expect_stream: bool = false,
    guard: ?*SocketGuard = null,
    on_chunk: ?ChunkCallback = null,
    max_body_bytes: usize = DEFAULT_MAX_BODY_BYTES,
    /// Optional per-request socket I/O timeout in milliseconds (0 = none).
    socket_timeout_ms: u32 = 0,
    /// When `false` (default), skips heap-duping 30-60 response headers on inference requests
    /// (still parsing `Content-Type`, `Retry-After`, rate-limit reset headers, and `Location`
    /// on 3xx redirects). Set `true` when callers read custom headers like `Mcp-Session-Id`.
    capture_headers: bool = false,
};

fn freeRawHeaders(allocator: Allocator, headers: []RawHeader) void {
    for (headers) |h| {
        if (h.name.len > 0) allocator.free(h.name);
        if (h.value.len > 0) allocator.free(h.value);
    }
    if (headers.len > 0) allocator.free(headers);
}

pub const UnixTarget = struct {
    socket_path: []u8,
    request_path: []u8,

    pub fn deinit(self: *UnixTarget, allocator: Allocator) void {
        allocator.free(self.socket_path);
        allocator.free(self.request_path);
    }
};

/// Returns true when the response should be delivered incrementally via `on_chunk`:
/// `status == 200 and on_chunk != null and ("event-stream" in ctype or (expect_stream and "json" not in ctype))`.
pub fn shouldStream(status: u16, content_type: []const u8, expect_stream: bool, has_callback: bool) bool {
    if (status != 200 or !has_callback) return false;
    if (core.errors.containsIgnoreCase(content_type, "event-stream")) return true;
    return expect_stream and !core.errors.containsIgnoreCase(content_type, "json");
}

fn percentDecodeAlloc(allocator: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%' and i + 2 < input.len) {
            if (std.fmt.parseInt(u8, input[i + 1 .. i + 3], 16)) |byte| {
                try out.append(allocator, byte);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn isValidHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c == ':' or c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

fn isValidHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn isUnixScheme(url: []const u8) bool {
    return startsWithIgnoreCase(url, "unix://") or startsWithIgnoreCase(url, "http+unix://");
}

/// Parses:
/// - `http+unix://%2Fpath%2Fto%2Fsock/v1/chat/completions`
/// - `unix:///path/to/sock:/v1/chat/completions`
/// - `unix:///path/to/sock/v1/chat/completions`
pub fn parseUnixUrl(allocator: Allocator, io_opt: ?Io, raw_url: []const u8) !UnixTarget {
    const url = if (std.mem.indexOfScalar(u8, raw_url, '#')) |hash| raw_url[0..hash] else raw_url;

    if (startsWithIgnoreCase(url, "http+unix://")) {
        const rest = url["http+unix://".len..];
        const split_idx = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
        const encoded_sock = rest[0..split_idx];
        const tail = rest[split_idx..];

        const socket_path = try percentDecodeAlloc(allocator, encoded_sock);
        errdefer allocator.free(socket_path);
        if (socket_path.len == 0) return error.InvalidUri;

        const request_path = if (tail.len == 0)
            try allocator.dupe(u8, "/")
        else if (tail[0] == '?')
            try std.fmt.allocPrint(allocator, "/{s}", .{tail})
        else
            try allocator.dupe(u8, tail);

        return .{
            .socket_path = socket_path,
            .request_path = request_path,
        };
    }

    if (startsWithIgnoreCase(url, "unix://")) {
        const rest = url["unix://".len..];
        if (rest.len == 0) return error.InvalidUri;

        const q_pos = std.mem.indexOfScalar(u8, rest, '?') orelse rest.len;
        const before_query = rest[0..q_pos];
        const query_part = rest[q_pos..];

        // Explicit colon delimiter: `unix:///path/to/sock:/v1/chat/completions`
        if (std.mem.indexOfScalar(u8, before_query, ':')) |colon_idx| {
            const sock_raw = before_query[0..colon_idx];
            const req_raw = rest[colon_idx + 1 ..];

            const socket_path = try percentDecodeAlloc(allocator, sock_raw);
            errdefer allocator.free(socket_path);
            if (socket_path.len == 0) return error.InvalidUri;

            const request_path = if (req_raw.len == 0)
                try allocator.dupe(u8, "/")
            else if (req_raw[0] == '/')
                try allocator.dupe(u8, req_raw)
            else
                try std.fmt.allocPrint(allocator, "/{s}", .{req_raw});

            return .{
                .socket_path = socket_path,
                .request_path = request_path,
            };
        }

        // Embedded path form: `unix:///path/to/sock/v1/chat/completions`
        // 1. If Io is available, check longest existing unix_domain_socket prefix on disk.
        if (io_opt) |io| {
            var end: usize = before_query.len;
            while (end > 1) {
                const candidate = before_query[0..end];
                if (Io.Dir.cwd().statFile(io, candidate, .{})) |st| {
                    if (st.kind == .unix_domain_socket) {
                        const socket_path = try allocator.dupe(u8, candidate);
                        errdefer allocator.free(socket_path);
                        const tail = before_query[end..];
                        const request_path = if (tail.len == 0)
                            try std.fmt.allocPrint(allocator, "/{s}", .{query_part})
                        else
                            try std.fmt.allocPrint(allocator, "{s}{s}", .{ tail, query_part });
                        return .{
                            .socket_path = socket_path,
                            .request_path = request_path,
                        };
                    }
                } else |_| {}
                const prev_slash = std.mem.lastIndexOfScalar(u8, before_query[0..end], '/') orelse break;
                end = prev_slash;
            }
        }

        // 2. Fallback heuristic: `.sock/` or `.socket/` boundary.
        const sock_exts = [_][]const u8{ ".sock/", ".socket/" };
        for (sock_exts) |ext| {
            if (std.mem.indexOf(u8, before_query, ext)) |idx| {
                const split_at = idx + ext.len - 1;
                const socket_path = try allocator.dupe(u8, before_query[0..split_at]);
                errdefer allocator.free(socket_path);
                const request_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ before_query[split_at..], query_part });
                return .{
                    .socket_path = socket_path,
                    .request_path = request_path,
                };
            }
        }

        // 3. Fallback heuristic: known API route prefix.
        const api_prefixes = [_][]const u8{ "/v1/", "/api/", "/responses", "/messages", "/chat/", "/health", "/mcp" };
        for (api_prefixes) |prefix| {
            if (std.mem.indexOf(u8, before_query, prefix)) |idx| {
                if (idx > 0) {
                    const socket_path = try allocator.dupe(u8, before_query[0..idx]);
                    errdefer allocator.free(socket_path);
                    const request_path = try std.fmt.allocPrint(allocator, "{s}{s}", .{ before_query[idx..], query_part });
                    return .{
                        .socket_path = socket_path,
                        .request_path = request_path,
                    };
                }
            }
        }

        // 4. Whole path is the socket path with root request path.
        const socket_path = try allocator.dupe(u8, before_query);
        errdefer allocator.free(socket_path);
        const request_path = try std.fmt.allocPrint(allocator, "/{s}", .{query_part});
        return .{
            .socket_path = socket_path,
            .request_path = request_path,
        };
    }

    return error.UnsupportedUriScheme;
}

/// Maps Zig `std.Io` / `std.http.Client` / TLS errors to core `NetworkErrorKind`.
pub fn classifyNetworkError(err: anyerror) NetworkErrorKind {
    return switch (err) {
        error.ConnectionRefused,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.NetworkDown,
        error.AddressUnavailable,
        error.FileNotFound,
        => .connection_refused,

        error.UnknownHostName,
        error.NameServerFailure,
        error.NoAddressReturned,
        error.ResolvConfParseFailed,
        error.InvalidDnsARecord,
        error.InvalidDnsAAAARecord,
        error.InvalidDnsCnameRecord,
        error.InvalidDnsPacket,
        error.DetectingNetworkConfigurationFailed,
        error.InvalidHostName,
        error.TemporaryNameServerFailure,
        => .dns_error,

        error.Timeout,
        error.ConnectionTimedOut,
        => .timeout,

        error.TlsInitializationFailed,
        error.CertificateBundleLoadFailure,
        error.TlsCertificateNotVerified,
        error.CertificateExpired,
        error.CertificateNotYetValid,
        error.CertificateHostMismatch,
        error.CertificateIssuerMismatch,
        error.CertificateSignatureInvalid,
        error.CertificateSignatureInvalidLength,
        error.CertificateSignatureAlgorithmMismatch,
        error.CertificateSignatureAlgorithmUnsupported,
        error.CertificateSignatureNamedCurveUnsupported,
        error.CertificateSignatureUnsupportedBitCount,
        error.CertificateFieldHasInvalidLength,
        error.CertificateFieldHasWrongDataType,
        error.CertificatePublicKeyInvalid,
        error.CertificateTimeInvalid,
        error.CertificateHasUnrecognizedObjectId,
        error.CertificateHasInvalidBitString,
        error.UnsupportedCertificateVersion,
        error.TlsAlert,
        error.TlsBadSignatureScheme,
        error.TlsBadRsaSignatureBitCount,
        error.TlsBadRecordMac,
        error.TlsDecryptFailure,
        error.TlsDecryptError,
        error.TlsIllegalParameter,
        error.TlsUnexpectedMessage,
        error.TlsDecodeError,
        error.TlsRecordOverflow,
        error.TlsBadLength,
        error.TlsSequenceOverflow,
        error.SignatureVerificationFailed,
        => .tls_cert_error,

        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.ConnectionAborted,
        error.SocketUnconnected,
        error.Closed,
        error.EndOfStream,
        error.UnexpectedEndOfStream,
        error.HttpConnectionClosing,
        error.HttpRequestTruncated,
        error.HttpChunkTruncated,
        error.TlsConnectionTruncated,
        => .connection_reset,

        else => .other,
    };
}

pub const DEFAULT_MAX_BODY_BYTES: usize = 64 * 1024 * 1024;

fn headersToRawHeaders(allocator: Allocator, headers: []const Header) ![]RawHeader {
    if (headers.len == 0) return &.{};
    const out = try allocator.alloc(RawHeader, headers.len);
    for (headers, 0..) |h, i| {
        out[i] = .{ .name = h.name, .value = h.value };
    }
    return out;
}

fn uriDefaultPort(uri: std.Uri) u16 {
    return uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
}

fn needsTls(uri: std.Uri, client: *const std.http.Client) bool {
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return true;
    if (client.http_proxy) |p| if (p.protocol == .tls) return true;
    if (client.https_proxy) |p| if (p.protocol == .tls) return true;
    return false;
}

fn dispatchRequest(
    transport: anytype,
    method: std.http.Method,
    url: []const u8,
    opts: RequestOptions,
) !HttpResponse {
    if (comptime !build_options.enable_net) return error.NetworkDisabled;
    if (opts.guard) |g| {
        if (g.isAborted()) return error.Cancelled;
    }
    if (isUnixScheme(url)) {
        return requestUnix(
            transport.allocator,
            transport.io,
            transport.unixPool(),
            method,
            url,
            transport.keepAlive(),
            opts,
        );
    }
    if (startsWithIgnoreCase(url, "https://")) {
        if (comptime !build_options.enable_tls) return error.TlsDisabled;
        return transport.requestHttp(method, url, opts);
    }
    if (startsWithIgnoreCase(url, "http://")) {
        if (comptime build_options.enable_tls) {
            return transport.requestHttp(method, url, opts);
        } else {
            return requestPlainHttp(
                transport.allocator,
                transport.io,
                transport.environ_map,
                transport.plainPool(),
                method,
                url,
                transport.keepAlive(),
                opts,
            );
        }
    }
    return error.UnsupportedUriScheme;
}

pub const Transport = struct {
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map = null,

    pub fn init(allocator: Allocator, io: Io, environ_map: ?*const std.process.Environ.Map) Transport {
        return .{
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
        };
    }

    fn plainPool(_: Transport) ?*PlainConnPool {
        return null;
    }

    fn unixPool(_: Transport) ?*UnixConnPool {
        return null;
    }

    fn keepAlive(_: Transport) bool {
        return false;
    }

    pub fn post(
        self: Transport,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        expect_stream: bool,
        guard: ?*SocketGuard,
        on_chunk: ?ChunkCallback,
    ) !HttpResponse {
        return self.postCapped(url, headers, body, expect_stream, guard, on_chunk, DEFAULT_MAX_BODY_BYTES);
    }

    pub fn postCapped(
        self: Transport,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        expect_stream: bool,
        guard: ?*SocketGuard,
        on_chunk: ?ChunkCallback,
        max_body_bytes: usize,
    ) !HttpResponse {
        const raw_headers = try headersToRawHeaders(self.allocator, headers);
        defer if (raw_headers.len > 0) self.allocator.free(raw_headers);
        return self.requestRaw(.POST, url, raw_headers, body, expect_stream, guard, on_chunk, max_body_bytes);
    }

    pub fn get(
        self: Transport,
        url: []const u8,
        headers: []const Header,
        guard: ?*SocketGuard,
    ) !HttpResponse {
        const raw_headers = try headersToRawHeaders(self.allocator, headers);
        defer if (raw_headers.len > 0) self.allocator.free(raw_headers);
        return self.requestRaw(.GET, url, raw_headers, null, false, guard, null, DEFAULT_MAX_BODY_BYTES);
    }

    pub fn postForm(
        self: Transport,
        url: []const u8,
        form_body: []const u8,
        extra_headers: []const Header,
        guard: ?*SocketGuard,
    ) !HttpResponse {
        return self.postFormWithTimeout(url, form_body, extra_headers, guard, 0);
    }

    pub fn postFormWithTimeout(
        self: Transport,
        url: []const u8,
        form_body: []const u8,
        extra_headers: []const Header,
        guard: ?*SocketGuard,
        socket_timeout_ms: u32,
    ) !HttpResponse {
        var raw_headers: std.ArrayList(RawHeader) = .empty;
        defer raw_headers.deinit(self.allocator);
        try raw_headers.ensureTotalCapacity(self.allocator, extra_headers.len + 2);

        var has_ct = false;
        var has_accept = false;
        for (extra_headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type")) has_ct = true;
            if (std.ascii.eqlIgnoreCase(h.name, "accept")) has_accept = true;
            try raw_headers.append(self.allocator, .{ .name = h.name, .value = h.value });
        }
        if (!has_ct) {
            try raw_headers.append(self.allocator, .{
                .name = "Content-Type",
                .value = "application/x-www-form-urlencoded",
            });
        }
        if (!has_accept) {
            try raw_headers.append(self.allocator, .{
                .name = "Accept",
                .value = "application/json",
            });
        }
        return self.request(.POST, url, .{
            .headers = raw_headers.items,
            .body = form_body,
            .expect_stream = false,
            .guard = guard,
            .on_chunk = null,
            .max_body_bytes = DEFAULT_MAX_BODY_BYTES,
            .socket_timeout_ms = socket_timeout_ms,
        });
    }

    pub fn request(
        self: Transport,
        method: std.http.Method,
        url: []const u8,
        opts: RequestOptions,
    ) !HttpResponse {
        return dispatchRequest(self, method, url, opts);
    }

    pub fn requestRaw(
        self: Transport,
        method: std.http.Method,
        url: []const u8,
        headers: []const RawHeader,
        body_opt: ?[]const u8,
        expect_stream: bool,
        guard: ?*SocketGuard,
        on_chunk: ?ChunkCallback,
        max_body_bytes: usize,
    ) !HttpResponse {
        return self.request(method, url, .{
            .headers = headers,
            .body = body_opt,
            .expect_stream = expect_stream,
            .guard = guard,
            .on_chunk = on_chunk,
            .max_body_bytes = max_body_bytes,
        });
    }

    fn requestHttp(
        self: Transport,
        method: std.http.Method,
        url: []const u8,
        opts: RequestOptions,
    ) !HttpResponse {
        if (comptime !build_options.enable_tls) return error.TlsDisabled;
        return executeHttpWithRedirects(self, method, url, opts);
    }

    fn requestHttpSingleHop(
        self: Transport,
        method: std.http.Method,
        uri: std.Uri,
        opts: RequestOptions,
    ) !HttpResponse {
        if (comptime !build_options.enable_tls) return error.TlsDisabled;

        var client: std.http.Client = .{
            .allocator = self.allocator,
            .io = self.io,
        };
        defer client.deinit();

        var proxy_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer proxy_arena.deinit();

        if (self.environ_map) |em| {
            var host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
            const host_slice: []const u8 = if (uri.host) |h| (h.toRaw(&host_buf) catch "") else "";
            if (!net_util.shouldBypassProxyFromEnv(host_slice, uriDefaultPort(uri), em)) {
                client.initDefaultProxies(proxy_arena.allocator(), em) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
        }

        if (needsTls(uri, &client)) {
            try net_util.sharedCaBundleCache().populateHttpClient(net_util.sharedCaAllocator(), &client);
        }

        var prep = try prepareHttpHeaders(self.allocator, opts.headers, opts.expect_stream);
        defer prep.deinit(self.allocator);

        return executeHttpAttempt(
            self.allocator,
            self.io,
            &client,
            method,
            uri,
            &prep,
            false,
            opts,
            null,
        );
    }
};

const PlainConnPool = struct {
    stream: ?Io.net.Stream = null,
    host_buf: [Io.net.HostName.max_len + 2]u8 = undefined,
    host_len: usize = 0,
    port: u16 = 0,

    fn close(self: *PlainConnPool, io: Io) void {
        if (self.stream) |s| {
            s.close(io);
            self.stream = null;
        }
        self.host_len = 0;
        self.port = 0;
    }

    fn take(self: *PlainConnPool, host: []const u8, port: u16) ?Io.net.Stream {
        const s = self.stream orelse return null;
        if (self.port == port and std.ascii.eqlIgnoreCase(self.host_buf[0..self.host_len], host)) {
            self.stream = null;
            return s;
        }
        return null;
    }

    fn put(self: *PlainConnPool, io: Io, host: []const u8, port: u16, s: Io.net.Stream) void {
        self.close(io);
        if (host.len > self.host_buf.len) {
            s.close(io);
            return;
        }
        @memcpy(self.host_buf[0..host.len], host);
        self.host_len = host.len;
        self.port = port;
        self.stream = s;
    }
};

const UnixConnPool = struct {
    mutex: Io.Mutex = .init,
    stream: ?Io.net.Stream = null,
    path_buf: [Io.net.UnixAddress.max_len]u8 = undefined,
    path_len: usize = 0,

    fn close(self: *UnixConnPool, io: Io) void {
        self.mutex.lockUncancelable(io);
        const old = self.stream;
        self.stream = null;
        self.path_len = 0;
        self.mutex.unlock(io);
        if (old) |s| {
            s.close(io);
        }
    }

    fn take(self: *UnixConnPool, io: Io, sock_path: []const u8) ?Io.net.Stream {
        self.mutex.lockUncancelable(io);
        const s = self.stream orelse {
            self.mutex.unlock(io);
            return null;
        };
        if (std.mem.eql(u8, self.path_buf[0..self.path_len], sock_path)) {
            self.stream = null;
            self.mutex.unlock(io);
            return s;
        }
        self.stream = null;
        self.path_len = 0;
        self.mutex.unlock(io);
        s.close(io);
        return null;
    }

    fn put(self: *UnixConnPool, io: Io, sock_path: []const u8, s: Io.net.Stream) void {
        if (sock_path.len > self.path_buf.len) {
            s.close(io);
            return;
        }
        self.mutex.lockUncancelable(io);
        const old = self.stream;
        @memcpy(self.path_buf[0..sock_path.len], sock_path);
        self.path_len = sock_path.len;
        self.stream = s;
        self.mutex.unlock(io);
        if (old) |prev| {
            prev.close(io);
        }
    }
};

/// Session-scoped persistent HTTP/1.1 keep-alive transport (single-threaded per session).
/// Reuses warm TCP/TLS/`AF_UNIX` sockets and cached CA bundles across turns, bypasses proxies
/// cleanly for loopback/`NO_PROXY` hosts, and transparently recovers once if the
/// server closes an idle pooled socket before response headers arrive.
/// Note: callers own one `SessionTransport` per runner thread; concurrent cancellation
/// occurs exclusively through `SocketGuard.abort()`.
pub const SessionTransport = struct {
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map = null,
    direct_client: if (build_options.enable_tls) std.http.Client else void = if (build_options.enable_tls) undefined else {},
    proxied_client: if (build_options.enable_tls) ?std.http.Client else void = if (build_options.enable_tls) null else {},
    proxy_arena: if (build_options.enable_tls) ?std.heap.ArenaAllocator else void = if (build_options.enable_tls) null else {},
    proxies_initialized: bool = false,
    has_proxies: bool = false,
    plain_pool: if (build_options.enable_tls) void else PlainConnPool = if (build_options.enable_tls) {} else .{},
    unix_pool: UnixConnPool = .{},

    pub fn init(allocator: Allocator, io: Io, environ_map: ?*const std.process.Environ.Map) SessionTransport {
        if (comptime build_options.enable_tls) {
            return .{
                .allocator = allocator,
                .io = io,
                .environ_map = environ_map,
                .direct_client = .{ .allocator = allocator, .io = io },
                .proxied_client = null,
                .proxy_arena = null,
            };
        } else {
            return .{
                .allocator = allocator,
                .io = io,
                .environ_map = environ_map,
            };
        }
    }

    pub fn deinit(self: *SessionTransport) void {
        if (comptime build_options.enable_tls) {
            self.direct_client.deinit();
            if (self.proxied_client) |*pc| {
                pc.deinit();
                self.proxied_client = null;
            }
            if (self.proxy_arena) |*pa| {
                pa.deinit();
                self.proxy_arena = null;
            }
        } else {
            self.plain_pool.close(self.io);
        }
        self.unix_pool.close(self.io);
    }

    pub fn resetConnections(self: *SessionTransport) void {
        if (comptime build_options.enable_tls) {
            closeIdleConnections(&self.direct_client);
            if (self.proxied_client) |*pc| closeIdleConnections(pc);
        } else {
            self.plain_pool.close(self.io);
        }
        self.unix_pool.close(self.io);
    }

    fn plainPool(self: *SessionTransport) ?*PlainConnPool {
        return if (comptime build_options.enable_tls) null else &self.plain_pool;
    }

    fn unixPool(self: *SessionTransport) ?*UnixConnPool {
        return &self.unix_pool;
    }

    fn keepAlive(_: *SessionTransport) bool {
        return true;
    }

    pub fn post(
        self: *SessionTransport,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        expect_stream: bool,
        guard: ?*SocketGuard,
        on_chunk: ?ChunkCallback,
    ) !HttpResponse {
        return self.postWithTimeout(url, headers, body, expect_stream, guard, on_chunk, 0);
    }

    pub fn postWithTimeout(
        self: *SessionTransport,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        expect_stream: bool,
        guard: ?*SocketGuard,
        on_chunk: ?ChunkCallback,
        socket_timeout_ms: u32,
    ) !HttpResponse {
        const raw_headers = try headersToRawHeaders(self.allocator, headers);
        defer if (raw_headers.len > 0) self.allocator.free(raw_headers);
        return self.request(.POST, url, .{
            .headers = raw_headers,
            .body = body,
            .expect_stream = expect_stream,
            .guard = guard,
            .on_chunk = on_chunk,
            .max_body_bytes = DEFAULT_MAX_BODY_BYTES,
            .socket_timeout_ms = socket_timeout_ms,
        });
    }

    pub fn postCapped(
        self: *SessionTransport,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        expect_stream: bool,
        guard: ?*SocketGuard,
        on_chunk: ?ChunkCallback,
        max_body_bytes: usize,
    ) !HttpResponse {
        const raw_headers = try headersToRawHeaders(self.allocator, headers);
        defer if (raw_headers.len > 0) self.allocator.free(raw_headers);
        return self.requestRaw(.POST, url, raw_headers, body, expect_stream, guard, on_chunk, max_body_bytes);
    }

    pub fn get(
        self: *SessionTransport,
        url: []const u8,
        headers: []const Header,
        guard: ?*SocketGuard,
    ) !HttpResponse {
        const raw_headers = try headersToRawHeaders(self.allocator, headers);
        defer if (raw_headers.len > 0) self.allocator.free(raw_headers);
        return self.requestRaw(.GET, url, raw_headers, null, false, guard, null, DEFAULT_MAX_BODY_BYTES);
    }

    pub fn request(
        self: *SessionTransport,
        method: std.http.Method,
        url: []const u8,
        opts: RequestOptions,
    ) !HttpResponse {
        return dispatchRequest(self, method, url, opts);
    }

    pub fn requestRaw(
        self: *SessionTransport,
        method: std.http.Method,
        url: []const u8,
        headers: []const RawHeader,
        body_opt: ?[]const u8,
        expect_stream: bool,
        guard: ?*SocketGuard,
        on_chunk: ?ChunkCallback,
        max_body_bytes: usize,
    ) !HttpResponse {
        return self.request(method, url, .{
            .headers = headers,
            .body = body_opt,
            .expect_stream = expect_stream,
            .guard = guard,
            .on_chunk = on_chunk,
            .max_body_bytes = max_body_bytes,
        });
    }

    fn selectClient(self: *SessionTransport, uri: std.Uri) !*std.http.Client {
        if (comptime !build_options.enable_tls) unreachable;
        const em = self.environ_map orelse return &self.direct_client;
        var host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
        const host_slice: []const u8 = if (uri.host) |h| (h.toRaw(&host_buf) catch "") else "";
        if (net_util.shouldBypassProxyFromEnv(host_slice, uriDefaultPort(uri), em)) {
            return &self.direct_client;
        }
        if (!self.proxies_initialized) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            var pc: std.http.Client = .{ .allocator = self.allocator, .io = self.io };
            pc.initDefaultProxies(arena.allocator(), em) catch |err| switch (err) {
                error.OutOfMemory => {
                    pc.deinit();
                    arena.deinit();
                    return error.OutOfMemory;
                },
                else => {},
            };
            if (pc.http_proxy != null or pc.https_proxy != null) {
                self.proxied_client = pc;
                self.proxy_arena = arena;
                self.has_proxies = true;
            } else {
                pc.deinit();
                arena.deinit();
                self.has_proxies = false;
            }
            self.proxies_initialized = true;
        }
        return if (self.has_proxies) &self.proxied_client.? else &self.direct_client;
    }

    fn requestHttp(
        self: *SessionTransport,
        method: std.http.Method,
        url: []const u8,
        opts: RequestOptions,
    ) !HttpResponse {
        if (comptime !build_options.enable_tls) return error.TlsDisabled;
        return executeHttpWithRedirects(self, method, url, opts);
    }

    fn requestHttpSingleHop(
        self: *SessionTransport,
        method: std.http.Method,
        uri: std.Uri,
        opts: RequestOptions,
    ) !HttpResponse {
        if (comptime !build_options.enable_tls) return error.TlsDisabled;
        const client = try self.selectClient(uri);

        if (needsTls(uri, client)) {
            try net_util.sharedCaBundleCache().populateHttpClient(net_util.sharedCaAllocator(), client);
        }

        var prep = try prepareHttpHeaders(self.allocator, opts.headers, opts.expect_stream);
        defer prep.deinit(self.allocator);

        var retry_stale = false;
        return executeHttpAttempt(
            self.allocator,
            self.io,
            client,
            method,
            uri,
            &prep,
            true,
            opts,
            &retry_stale,
        ) catch |err| {
            if (retry_stale and (opts.guard == null or !opts.guard.?.isAborted())) {
                // Drop remaining idle sockets on this client so the single retry uses a fresh connection.
                closeIdleConnections(client);
                return executeHttpAttempt(
                    self.allocator,
                    self.io,
                    client,
                    method,
                    uri,
                    &prep,
                    true,
                    opts,
                    null,
                );
            }
            return err;
        };
    }
};

/// Thread-safe persistent HTTP/1.1 keep-alive transport wrapping a bounded checkout pool of
/// `SessionTransport` instances (protected by `Io.Mutex`).
/// Safe for concurrent calls across worker threads (e.g., `mcp_client/mux.zig`), eliminating
/// `client.io` / proxy-init / `PlainConnPool` races while preserving warm TCP/TLS/`AF_UNIX`
/// keep-alive connections without head-of-line blocking or re-entrant callback deadlocks.
pub const SharedSessionTransport = struct {
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map = null,
    mutex: Io.Mutex = .init,
    idle: [MAX_POOLED_TRANSPORTS]?*SessionTransport = @splat(null),
    idle_len: usize = 0,

    const MAX_POOLED_TRANSPORTS: usize = 4;

    pub fn init(allocator: Allocator, io: Io, environ_map: ?*const std.process.Environ.Map) SharedSessionTransport {
        return .{
            .allocator = allocator,
            .io = io,
            .environ_map = environ_map,
        };
    }

    pub fn deinit(self: *SharedSessionTransport) void {
        self.mutex.lockUncancelable(self.io);
        var to_free: [MAX_POOLED_TRANSPORTS]?*SessionTransport = @splat(null);
        const count = self.idle_len;
        for (0..count) |i| {
            to_free[i] = self.idle[i];
            self.idle[i] = null;
        }
        self.idle_len = 0;
        self.mutex.unlock(self.io);

        for (to_free[0..count]) |slot| {
            if (slot) |st| {
                st.deinit();
                self.allocator.destroy(st);
            }
        }
    }

    pub fn resetConnections(self: *SharedSessionTransport) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.idle[0..self.idle_len]) |slot| {
            if (slot) |st| st.resetConnections();
        }
    }

    fn checkout(self: *SharedSessionTransport) Allocator.Error!*SessionTransport {
        self.mutex.lockUncancelable(self.io);
        if (self.idle_len > 0) {
            self.idle_len -= 1;
            const st = self.idle[self.idle_len].?;
            self.idle[self.idle_len] = null;
            self.mutex.unlock(self.io);
            return st;
        }
        self.mutex.unlock(self.io);

        const st = try self.allocator.create(SessionTransport);
        st.* = SessionTransport.init(self.allocator, self.io, self.environ_map);
        return st;
    }

    fn checkin(self: *SharedSessionTransport, st: *SessionTransport, reset_first: bool) void {
        if (reset_first) st.resetConnections();
        self.mutex.lockUncancelable(self.io);
        if (self.idle_len < MAX_POOLED_TRANSPORTS) {
            self.idle[self.idle_len] = st;
            self.idle_len += 1;
            self.mutex.unlock(self.io);
            return;
        }
        self.mutex.unlock(self.io);
        st.deinit();
        self.allocator.destroy(st);
    }

    pub fn requestRaw(
        self: *SharedSessionTransport,
        method: std.http.Method,
        url: []const u8,
        opts: RequestOptions,
    ) !HttpResponse {
        const st = try self.checkout();
        const res = st.request(method, url, opts);
        const reset_first = if (res) |_|
            false
        else |err|
            (err == error.Cancelled or (opts.guard != null and opts.guard.?.isAborted()));
        self.checkin(st, reset_first);
        return res;
    }

    pub fn request(
        self: *SharedSessionTransport,
        method: std.http.Method,
        url: []const u8,
        opts: RequestOptions,
    ) !HttpResponse {
        return self.requestRaw(method, url, opts);
    }
};

fn isRedirectStatus(status: u16) bool {
    return status == 301 or status == 302 or status == 303 or status == 307 or status == 308;
}

fn isSameOrigin(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    if (uriDefaultPort(a) != uriDefaultPort(b)) return false;
    var abuf: [Io.net.HostName.max_len + 2]u8 = undefined;
    var bbuf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const ah = if (a.host) |h| (h.toRaw(&abuf) catch return false) else return false;
    const bh = if (b.host) |h| (h.toRaw(&bbuf) catch return false) else return false;
    return std.ascii.eqlIgnoreCase(ah, bh);
}

fn resolveRedirectUrl(allocator: Allocator, base_uri: std.Uri, location: []const u8) ![]u8 {
    if (startsWithIgnoreCase(location, "http://") or startsWithIgnoreCase(location, "https://")) {
        return allocator.dupe(u8, location);
    }
    var host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const host = if (base_uri.host) |h| (h.toRaw(&host_buf) catch return error.InvalidUrl) else return error.InvalidUrl;
    const is_ipv6 = std.mem.indexOfScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "[");
    const host_fmt = if (is_ipv6)
        try std.fmt.allocPrint(allocator, "[{s}]", .{host})
    else
        try allocator.dupe(u8, host);
    defer allocator.free(host_fmt);

    if (std.mem.startsWith(u8, location, "//")) {
        return std.fmt.allocPrint(allocator, "{s}:{s}", .{ base_uri.scheme, location });
    }
    const port_part = if (base_uri.port) |p|
        try std.fmt.allocPrint(allocator, ":{d}", .{p})
    else
        try allocator.dupe(u8, "");
    defer allocator.free(port_part);

    if (std.mem.startsWith(u8, location, "/")) {
        return std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}", .{ base_uri.scheme, host_fmt, port_part, location });
    }
    var base_path_buf: [2048]u8 = undefined;
    const base_path = base_uri.path.toRaw(&base_path_buf) catch "/";
    const slash = std.mem.lastIndexOfScalar(u8, base_path, '/') orelse 0;
    const prefix = if (slash == 0) "/" else base_path[0 .. slash + 1];
    return std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}{s}", .{ base_uri.scheme, host_fmt, port_part, prefix, location });
}

/// Runs HTTP requests with explicit hop-by-hop GET redirect handling (up to 3 hops) so
/// `SocketGuard.clear(io)` always runs before the previous socket is closed by `req.deinit()`.
fn executeHttpWithRedirects(
    self: anytype,
    method: std.http.Method,
    url: []const u8,
    opts: RequestOptions,
) !HttpResponse {
    const allow_redirects = (method == .GET and opts.body == null);
    if (!allow_redirects) {
        const uri = try parseHttpUri(url);
        return self.requestHttpSingleHop(method, uri, opts);
    }

    var cur_url: []const u8 = url;
    var owned_url: ?[]u8 = null;
    defer if (owned_url) |u| self.allocator.free(u);

    var filtered_headers: std.ArrayList(RawHeader) = .empty;
    defer filtered_headers.deinit(self.allocator);
    var cur_opts = opts;

    var hops: u8 = 0;
    while (true) {
        const uri = try parseHttpUri(cur_url);
        var resp = try self.requestHttpSingleHop(method, uri, cur_opts);
        if (hops >= 3 or !isRedirectStatus(resp.status)) {
            return resp;
        }
        const loc = resp.getHeader("location") orelse return resp;
        if (loc.len == 0) return resp;

        const next_url = resolveRedirectUrl(self.allocator, uri, loc) catch return resp;
        const next_uri = parseHttpUri(next_url) catch {
            self.allocator.free(next_url);
            return resp;
        };
        if (!isSameOrigin(uri, next_uri)) {
            var next_headers: std.ArrayList(RawHeader) = .empty;
            errdefer next_headers.deinit(self.allocator);
            for (cur_opts.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization") or
                    std.ascii.eqlIgnoreCase(h.name, "cookie") or
                    std.ascii.eqlIgnoreCase(h.name, "x-api-key") or
                    std.ascii.eqlIgnoreCase(h.name, "api-key") or
                    std.ascii.eqlIgnoreCase(h.name, "proxy-authorization") or
                    std.ascii.eqlIgnoreCase(h.name, "host"))
                {
                    continue;
                }
                try next_headers.append(self.allocator, h);
            }
            filtered_headers.deinit(self.allocator);
            filtered_headers = next_headers;
            cur_opts.headers = filtered_headers.items;
        }
        resp.deinit(self.allocator);
        if (owned_url) |old| self.allocator.free(old);
        owned_url = next_url;
        cur_url = next_url;
        hops += 1;
    }
}

fn parseHttpUri(url: []const u8) !std.Uri {
    var uri = try std.Uri.parse(url);
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        uri.scheme = "http";
    } else if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        uri.scheme = "https";
    } else {
        return error.UnsupportedUriScheme;
    }
    return uri;
}

const PreparedHeaders = struct {
    req_headers: std.http.Client.Request.Headers = .{},
    extra_headers: std.ArrayList(std.http.Header) = .empty,

    fn deinit(self: *PreparedHeaders, allocator: Allocator) void {
        self.extra_headers.deinit(allocator);
    }
};

fn prepareHttpHeaders(allocator: Allocator, headers: []const RawHeader, expect_stream: bool) !PreparedHeaders {
    var prep: PreparedHeaders = .{};
    errdefer prep.deinit(allocator);
    try prep.extra_headers.ensureTotalCapacity(allocator, headers.len);

    var saw_accept_encoding = false;
    for (headers) |h| {
        if (!isValidHeaderName(h.name) or !isValidHeaderValue(h.value)) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "host")) {
            prep.req_headers.host = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            prep.req_headers.authorization = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
            prep.req_headers.user_agent = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
            // Keep connection lifecycle under client control (`keep_alive` flag).
            continue;
        } else if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) {
            prep.req_headers.accept_encoding = .{ .override = h.value };
            saw_accept_encoding = true;
        } else if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            prep.req_headers.content_type = .{ .override = h.value };
        } else if (std.ascii.eqlIgnoreCase(h.name, "content-length") or
            std.ascii.eqlIgnoreCase(h.name, "transfer-encoding"))
        {
            continue;
        } else {
            try prep.extra_headers.append(allocator, .{ .name = h.name, .value = h.value });
        }
    }
    if (expect_stream and !saw_accept_encoding) {
        prep.req_headers.accept_encoding = .{ .override = "identity" };
    }
    return prep;
}

const ResponseMeta = struct {
    status: u16,
    content_encoding: std.http.ContentEncoding,
    content_type: []u8,
    retry_after: ?[]u8,
    response_headers: []RawHeader,

    fn deinit(self: *ResponseMeta, allocator: Allocator) void {
        if (self.content_type.len > 0) allocator.free(self.content_type);
        if (self.retry_after) |ra| allocator.free(ra);
        freeRawHeaders(allocator, self.response_headers);
        self.content_type = &.{};
        self.retry_after = null;
        self.response_headers = &.{};
    }
};

fn isRateLimitResetHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-requests-minute") or
        std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-tokens-minute") or
        std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-requests") or
        std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-tokens");
}

const HeaderAccumulator = struct {
    content_type: []u8 = &.{},
    retry_after: ?[]u8 = null,
    rl_reset: ?[]u8 = null,
    rl_reset_secs: f64 = -1.0,
    headers: std.ArrayList(RawHeader) = .empty,
    content_length: ?u64 = null,
    is_chunked: bool = false,
    connection_close: bool = false,

    const Finished = struct {
        content_type: []u8,
        retry_after: ?[]u8,
        response_headers: []RawHeader,
        content_length: ?u64,
        is_chunked: bool,
        connection_close: bool,
    };

    fn deinit(self: *HeaderAccumulator, allocator: Allocator) void {
        if (self.content_type.len > 0) allocator.free(self.content_type);
        if (self.retry_after) |ra| allocator.free(ra);
        if (self.rl_reset) |rr| allocator.free(rr);
        for (self.headers.items) |h| {
            allocator.free(h.name);
            if (h.value.len > 0) allocator.free(h.value);
        }
        self.headers.deinit(allocator);
        self.* = .{};
    }

    fn feed(
        self: *HeaderAccumulator,
        allocator: Allocator,
        raw_name: []const u8,
        raw_value: []const u8,
        parse_framing: bool,
        capture_headers: bool,
        capture_location: bool,
    ) !void {
        const name = std.mem.trim(u8, raw_name, " \t");
        if (name.len == 0) return;
        const value = std.mem.trim(u8, raw_value, " \t");

        if (capture_headers or (capture_location and std.ascii.eqlIgnoreCase(name, "location"))) {
            const name_dup = try allocator.dupe(u8, name);
            errdefer allocator.free(name_dup);
            const val_dup: []const u8 = if (value.len > 0) try allocator.dupe(u8, value) else "";
            errdefer if (val_dup.len > 0) allocator.free(val_dup);
            try self.headers.append(allocator, .{ .name = name_dup, .value = val_dup });
        }

        if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            const next_ct: []u8 = if (value.len > 0) try allocator.dupe(u8, value) else &.{};
            if (self.content_type.len > 0) allocator.free(self.content_type);
            self.content_type = next_ct;
        } else if (std.ascii.eqlIgnoreCase(name, "retry-after")) {
            if (value.len > 0) {
                const next_ra = try allocator.dupe(u8, value);
                if (self.retry_after) |old| allocator.free(old);
                self.retry_after = next_ra;
            }
        } else if (isRateLimitResetHeader(name)) {
            if (std.fmt.parseFloat(f64, value)) |secs| {
                if (std.math.isFinite(secs) and secs >= 0.0 and secs > self.rl_reset_secs) {
                    const next_rr = try allocator.dupe(u8, value);
                    if (self.rl_reset) |old| allocator.free(old);
                    self.rl_reset = next_rr;
                    self.rl_reset_secs = secs;
                }
            } else |_| {}
        } else if (parse_framing) {
            if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                if (core.errors.containsIgnoreCase(value, "chunked")) {
                    self.is_chunked = true;
                }
            } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                const parsed_cl = std.fmt.parseInt(u64, value, 10) catch return error.InvalidContentLength;
                if (self.content_length) |existing| {
                    if (existing != parsed_cl) return error.InvalidContentLength;
                } else {
                    self.content_length = parsed_cl;
                }
            } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
                if (core.errors.containsIgnoreCase(value, "close")) {
                    self.connection_close = true;
                }
            }
        }
    }

    fn finish(self: *HeaderAccumulator, allocator: Allocator) !Finished {
        if (self.retry_after == null and self.rl_reset != null) {
            self.retry_after = self.rl_reset;
            self.rl_reset = null;
        } else if (self.rl_reset) |rr| {
            allocator.free(rr);
            self.rl_reset = null;
        }
        const owned_headers = try self.headers.toOwnedSlice(allocator);
        const out: Finished = .{
            .content_type = self.content_type,
            .retry_after = self.retry_after,
            .response_headers = owned_headers,
            .content_length = self.content_length,
            .is_chunked = self.is_chunked,
            .connection_close = self.connection_close,
        };
        self.content_type = &.{};
        self.retry_after = null;
        self.headers = .empty;
        return out;
    }
};

/// Copy head strings BEFORE calling `readerDecompressing()`, which invalidates `response.head` strings.
fn extractResponseMeta(allocator: Allocator, head: *const std.http.Client.Response.Head, capture_headers: bool) !ResponseMeta {
    var acc: HeaderAccumulator = .{};
    errdefer acc.deinit(allocator);

    const status_u16: u16 = @backingInt(head.status);
    const capture_location = !capture_headers and isRedirectStatus(status_u16);

    var it = head.iterateHeaders();
    while (it.next()) |h| {
        try acc.feed(allocator, h.name, h.value, false, capture_headers, capture_location);
    }

    if (acc.content_type.len == 0) {
        if (head.content_type) |ct| {
            const trimmed = std.mem.trim(u8, ct, " \t");
            if (trimmed.len > 0) acc.content_type = try allocator.dupe(u8, trimmed);
        }
    }

    const res = try acc.finish(allocator);
    return .{
        .status = status_u16,
        .content_encoding = head.content_encoding,
        .content_type = res.content_type,
        .retry_after = res.retry_after,
        .response_headers = res.response_headers,
    };
}

const ReadBodyResult = struct {
    body: []u8,
    stopped_early: bool,
};

/// Delivers a slice of response body bytes either to `on_chunk` or into `body_list`.
/// Returns `true` when `on_chunk` signals `error.StopStream` to end streaming early.
fn deliverBodySlice(
    allocator: Allocator,
    slice: []const u8,
    do_stream: bool,
    on_chunk: ?ChunkCallback,
    body_list: *std.ArrayList(u8),
    max_body_bytes: usize,
) !bool {
    if (do_stream) {
        on_chunk.?.emit(slice) catch |err| {
            if (err == error.StopStream) return true;
            return err;
        };
        return false;
    }
    if (slice.len > max_body_bytes - body_list.items.len) {
        return error.ResponseBodyTooLarge;
    }
    try body_list.appendSlice(allocator, slice);
    return false;
}

fn readOrStreamResponseBody(
    allocator: Allocator,
    req: *std.http.Client.Request,
    response: *std.http.Client.Response,
    content_encoding: std.http.ContentEncoding,
    do_stream: bool,
    guard: ?*SocketGuard,
    on_chunk: ?ChunkCallback,
    max_body_bytes: usize,
    deadline_io_opt: ?*DeadlineIo,
    idle_timeout_ms: u32,
) !ReadBodyResult {
    if (!do_stream) {
        if (response.head.content_length) |cl| {
            if (cl > max_body_bytes) return error.ResponseBodyTooLarge;
        }
    }

    const decompress_buf: []u8 = switch (content_encoding) {
        .identity => &.{},
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
        .compress => return error.HttpContentEncodingUnsupported,
    };
    defer if (decompress_buf.len > 0) allocator.free(decompress_buf);

    var transfer_buf: [8192]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const body_reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

    var body_list: std.ArrayList(u8) = .empty;
    errdefer body_list.deinit(allocator);

    while (true) {
        const avail = body_reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            error.ReadFailed => return extractClientReadError(req, response, &decompress, guard),
        };
        if (idle_timeout_ms > 0) {
            if (deadline_io_opt) |dl| dl.reset(idle_timeout_ms);
        }
        const stopped = try deliverBodySlice(allocator, avail, do_stream, on_chunk, &body_list, max_body_bytes);
        body_reader.toss(avail.len);
        if (stopped) {
            return .{ .body = &.{}, .stopped_early = true };
        }
    }

    return .{
        .body = if (do_stream) &.{} else try body_list.toOwnedSlice(allocator),
        .stopped_early = false,
    };
}

const DeadlineIo = net_util.DeadlineIo;

const GuardHookCtx = struct {
    guard: *SocketGuard,
    io: Io,

    fn hooks(self: *GuardHookCtx) net_util.DeadlineIo.SocketHooks {
        return .{
            .ctx = @ptrCast(self),
            .track = trackFn,
            .clear_if_fd = clearIfFdFn,
            .is_aborted = isAbortedFn,
        };
    }

    fn trackFn(ctx: ?*anyopaque, fd: std.posix.fd_t) error{Cancelled}!void {
        const self: *GuardHookCtx = @ptrCast(@alignCast(ctx.?));
        return self.guard.track(self.io, fd);
    }

    fn clearIfFdFn(ctx: ?*anyopaque, fd: std.posix.fd_t) void {
        const self: *GuardHookCtx = @ptrCast(@alignCast(ctx.?));
        self.guard.clearIfFd(self.io, fd);
    }

    fn isAbortedFn(ctx: ?*anyopaque) bool {
        const self: *GuardHookCtx = @ptrCast(@alignCast(ctx.?));
        return self.guard.isAborted();
    }
};

fn isStaleKeepAliveError(err: anyerror) bool {
    return switch (err) {
        error.ConnectionResetByPeer,
        error.BrokenPipe,
        error.ConnectionAborted,
        error.SocketUnconnected,
        error.EndOfStream,
        error.UnexpectedEndOfStream,
        error.HttpConnectionClosing,
        error.TlsConnectionTruncated,
        error.WriteFailed,
        error.ReadFailed,
        => true,
        else => false,
    };
}

fn poolFreeLen(client: *std.http.Client) usize {
    const pool = &client.connection_pool;
    pool.mutex.lockUncancelable(client.io);
    defer pool.mutex.unlock(client.io);
    return pool.free_len;
}

fn closeIdleConnections(client: *std.http.Client) void {
    const pool = &client.connection_pool;
    pool.mutex.lockUncancelable(client.io);
    defer pool.mutex.unlock(client.io);
    while (pool.free.popFirst()) |node| {
        const conn: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", node));
        pool.free_len -= 1;
        conn.destroy(client.io);
    }
}

fn executeHttpAttempt(
    allocator: Allocator,
    io: Io,
    client: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    prep: *const PreparedHeaders,
    keep_alive: bool,
    opts: RequestOptions,
    stale_retry_out: ?*bool,
) !HttpResponse {
    const body_opt = opts.body;
    const expect_stream = opts.expect_stream;
    const guard = opts.guard;
    const on_chunk = opts.on_chunk;
    const max_body_bytes = opts.max_body_bytes;
    const socket_timeout_ms = opts.socket_timeout_ms;

    if (stale_retry_out) |sr| sr.* = false;

    // Always keep redirect handling in our outer hop-by-hop loop so `guard.clear(io)` always
    // runs BEFORE `req.deinit()` closes the old socket (preventing recycled-fd cancel hazards).
    const redirect_behavior: std.http.Client.Request.RedirectBehavior = .unhandled;

    var guard_hook_ctx: GuardHookCtx = undefined;
    const dl_hooks: net_util.DeadlineIo.SocketHooks = if (guard) |g| blk: {
        guard_hook_ctx = .{ .guard = g, .io = io };
        break :blk guard_hook_ctx.hooks();
    } else .{};
    const use_deadline_io = (comptime is_posix_sockets) and (socket_timeout_ms > 0 or guard != null);
    var deadline_io: DeadlineIo = if (use_deadline_io)
        DeadlineIo.initWithHooks(io, socket_timeout_ms, dl_hooks)
    else
        undefined;

    const orig_client_io = client.io;
    if (use_deadline_io) {
        client.io = deadline_io.io();
    }
    defer client.io = orig_client_io;

    const free_before = if (keep_alive) poolFreeLen(client) else 0;
    var req = client.request(method, uri, .{
        .redirect_behavior = redirect_behavior,
        .headers = prep.req_headers,
        .extra_headers = prep.extra_headers.items,
        .keep_alive = keep_alive,
    }) catch |err| {
        if (guard) |g| {
            g.clear(io);
            if (g.isAborted()) return error.Cancelled;
        }
        if (use_deadline_io and deadline_io.timed_out) return error.ConnectionTimedOut;
        return err;
    };
    const reused_conn = keep_alive and poolFreeLen(client) < free_before;
    const initial_conn = req.connection;

    // Default to closing the socket on ANY error, abort, or unconsumed stream so
    // `req.deinit()` never blocks draining unread bytes and never poisons the pool.
    var keep_connection = false;
    defer {
        if (req.connection) |conn| {
            conn.stream_reader.io = orig_client_io;
            conn.stream_writer.io = orig_client_io;
        }
        client.io = orig_client_io;
        if (!keep_connection) {
            if (req.connection) |conn| conn.closing = true;
        }
        req.deinit();
    }
    defer if (guard) |g| g.clear(io);

    if (req.connection) |conn| {
        const handle = conn.stream_reader.stream.socket.handle;
        if (!reused_conn) {
            net_util.setTcpNoDelay(handle);
        }
        if (use_deadline_io) {
            if (socket_timeout_ms > 0) deadline_io.reset(socket_timeout_ms);
            conn.stream_reader.io = deadline_io.io();
            conn.stream_writer.io = deadline_io.io();
        }
        if (guard) |g| {
            try g.track(io, handle);
        }
    }

    var response_started = false;
    if (body_opt) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        sendPayload(&req, payload) catch |err| {
            if (guard) |g| if (g.isAborted()) return error.Cancelled;
            const mapped = mapClientWriteError(&req, err);
            if (reused_conn and !response_started and isStaleKeepAliveError(mapped)) {
                if (stale_retry_out) |sr| sr.* = true;
            }
            return mapped;
        };
    } else {
        req.sendBodiless() catch |err| {
            if (guard) |g| if (g.isAborted()) return error.Cancelled;
            const mapped = mapClientWriteError(&req, err);
            if (reused_conn and !response_started and isStaleKeepAliveError(mapped)) {
                if (stale_retry_out) |sr| sr.* = true;
            }
            return mapped;
        };
    }

    if (use_deadline_io and socket_timeout_ms > 0) {
        deadline_io.reset(socket_timeout_ms);
    }

    var interim_count: u8 = 0;
    var response: std.http.Client.Response = undefined;
    var meta: ResponseMeta = undefined;
    while (true) {
        response = req.receiveHead(&.{}) catch |err| {
            if (guard) |g| if (g.isAborted()) return error.Cancelled;
            const mapped = mapReceiveHeadError(&req, err);
            if (reused_conn and !response_started and req.connection == initial_conn and isStaleKeepAliveError(mapped)) {
                if (stale_retry_out) |sr| sr.* = true;
            }
            return mapped;
        };
        if (use_deadline_io and socket_timeout_ms > 0) {
            deadline_io.reset(socket_timeout_ms);
        }
        const status_code: u16 = @backingInt(response.head.status);
        if (status_code >= 100 and status_code < 200 and status_code != 101) {
            interim_count += 1;
            if (interim_count >= 8) return error.HttpHeadersInvalid;
            req.reader.state = .ready;
            continue;
        }
        response_started = true;
        meta = try extractResponseMeta(allocator, &response.head, opts.capture_headers);
        break;
    }
    errdefer meta.deinit(allocator);

    // Responses with no message body per RFC 9110.
    if (method == .HEAD or meta.status == 204 or meta.status == 304 or (meta.status >= 100 and meta.status < 200)) {
        if (guard) |g| {
            g.clear(io);
            if (g.isAborted()) return error.Cancelled;
        }
        if (keep_alive and (method == .HEAD or meta.status == 204 or meta.status == 304)) {
            if (meta.status == 204 or meta.status == 304) req.reader.state = .ready;
            keep_connection = true;
        }
        return .{
            .status = meta.status,
            .content_type = meta.content_type,
            .retry_after = meta.retry_after,
            .body = &.{},
            .streamed = false,
            .response_started = true,
            .response_headers = meta.response_headers,
        };
    }

    const do_stream = shouldStream(meta.status, meta.content_type, expect_stream, on_chunk != null);
    const body_res = try readOrStreamResponseBody(
        allocator,
        &req,
        &response,
        meta.content_encoding,
        do_stream,
        guard,
        on_chunk,
        max_body_bytes,
        if (use_deadline_io) &deadline_io else null,
        socket_timeout_ms,
    );
    errdefer if (body_res.body.len > 0) allocator.free(body_res.body);

    // Clear fd tracking BEFORE checking `isAborted()` so no late concurrent `abort()` can
    // call `shutdown()` on a socket we are about to return to the keep-alive pool.
    if (guard) |g| {
        g.clear(io);
        if (g.isAborted()) return error.Cancelled;
    }
    if (keep_alive and !body_res.stopped_early and req.reader.state == .ready) {
        keep_connection = true;
    }

    return .{
        .status = meta.status,
        .content_type = meta.content_type,
        .retry_after = meta.retry_after,
        .body = body_res.body,
        .streamed = do_stream,
        .response_started = true,
        .response_headers = meta.response_headers,
    };
}

fn mapClientWriteError(req: *const std.http.Client.Request, err: anyerror) anyerror {
    if (err == error.WriteFailed) {
        if (req.connection) |conn| {
            if (conn.stream_writer.err) |werr| return werr;
        }
    }
    return err;
}

fn mapReceiveHeadError(req: *const std.http.Client.Request, err: anyerror) anyerror {
    if (err == error.ReadFailed) {
        if (req.connection) |conn| {
            return extractConnReadError(conn);
        }
    }
    if (err == error.WriteFailed) {
        if (req.connection) |conn| {
            if (conn.stream_writer.err) |werr| return werr;
        }
    }
    return err;
}

fn requestPlainHttp(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    pool_opt: ?*PlainConnPool,
    method: std.http.Method,
    url: []const u8,
    keep_alive: bool,
    opts: RequestOptions,
) !HttpResponse {
    const uri = try parseHttpUri(url);
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return error.TlsDisabled;

    const host_comp = uri.host orelse return error.InvalidUri;
    var host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const raw_host = host_comp.toRaw(&host_buf) catch return error.InvalidUri;
    if (raw_host.len == 0) return error.InvalidUri;
    const target_port: u16 = uri.port orelse 80;

    var host_hdr_buf: [Io.net.HostName.max_len + 16]u8 = undefined;
    const default_host = if (target_port == 80)
        raw_host
    else if (std.mem.indexOfScalar(u8, raw_host, ':') != null and raw_host[0] != '[')
        try std.fmt.bufPrint(&host_hdr_buf, "[{s}]:{d}", .{ raw_host, target_port })
    else
        try std.fmt.bufPrint(&host_hdr_buf, "{s}:{d}", .{ raw_host, target_port });

    // Optional plain HTTP proxy resolution (bypassed for loopback and NO_PROXY)
    var proxy_host_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    var connect_host: []const u8 = raw_host;
    var connect_port: u16 = target_port;
    var via_proxy = false;
    var proxy_auth_header: ?[]u8 = null;
    defer if (proxy_auth_header) |pa| allocator.free(pa);
    if (environ_map) |em| {
        if (!net_util.shouldBypassProxyFromEnv(raw_host, target_port, em)) {
            const p_trimmed = blk: {
                if (em.get("http_proxy")) |v| {
                    const t = std.mem.trim(u8, v, " \t");
                    if (t.len > 0) break :blk t;
                }
                if (em.get("HTTP_PROXY")) |v| {
                    const t = std.mem.trim(u8, v, " \t");
                    if (t.len > 0) break :blk t;
                }
                break :blk "";
            };
            if (p_trimmed.len > 0) {
                if (startsWithIgnoreCase(p_trimmed, "https://")) return error.TlsDisabled;
                if (startsWithIgnoreCase(p_trimmed, "http://")) {
                    if (std.Uri.parse(p_trimmed)) |puri| {
                        if (puri.host) |ph| {
                            if (ph.toRaw(&proxy_host_buf)) |ph_raw| {
                                if (ph_raw.len > 0) {
                                    connect_host = ph_raw;
                                    connect_port = puri.port orelse 8080;
                                    via_proxy = true;
                                    if (puri.user != null or puri.password != null) {
                                        var cred_buf: Io.Writer.Allocating = .init(allocator);
                                        defer cred_buf.deinit();
                                        if (puri.user) |u| try u.formatRaw(&cred_buf.writer);
                                        try cred_buf.writer.writeByte(':');
                                        if (puri.password) |pw| try pw.formatRaw(&cred_buf.writer);
                                        const raw_creds = cred_buf.written();
                                        const b64_len = std.base64.standard.Encoder.calcSize(raw_creds.len);
                                        const b64_buf = try allocator.alloc(u8, b64_len);
                                        defer allocator.free(b64_buf);
                                        const encoded = std.base64.standard.Encoder.encode(b64_buf, raw_creds);
                                        proxy_auth_header = try std.fmt.allocPrint(allocator, "Basic {s}", .{encoded});
                                    }
                                }
                            } else |_| {}
                        }
                    } else |_| {}
                }
            }
        }
    }

    const raw_path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    const path_part = if (raw_path.len > 0) raw_path else "/";
    const query_part: ?[]const u8 = if (uri.query) |q| switch (q) {
        .raw => |s| if (s.len > 0) s else null,
        .percent_encoded => |s| if (s.len > 0) s else null,
    } else null;

    const url_no_frag = if (std.mem.indexOfScalar(u8, url, '#')) |hash| url[0..hash] else url;
    const req_target = if (via_proxy)
        try allocator.dupe(u8, url_no_frag)
    else if (query_part) |q|
        try std.fmt.allocPrint(allocator, "{s}?{s}", .{ path_part, q })
    else
        try allocator.dupe(u8, path_part);
    defer allocator.free(req_target);

    var eff_opts = opts;
    var proxy_headers: std.ArrayList(RawHeader) = .empty;
    defer proxy_headers.deinit(allocator);
    if (proxy_auth_header) |pa| {
        var has_proxy_auth = false;
        for (opts.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "proxy-authorization")) {
                has_proxy_auth = true;
                break;
            }
        }
        if (!has_proxy_auth) {
            try proxy_headers.ensureTotalCapacity(allocator, opts.headers.len + 1);
            try proxy_headers.appendSlice(allocator, opts.headers);
            try proxy_headers.append(allocator, .{ .name = "Proxy-Authorization", .value = pa });
            eff_opts.headers = proxy_headers.items;
        }
    }

    var retry_stale = false;
    return executePlainHttpAttempt(
        allocator,
        io,
        pool_opt,
        connect_host,
        connect_port,
        default_host,
        method,
        req_target,
        keep_alive,
        eff_opts,
        &retry_stale,
    ) catch |err| {
        if (retry_stale and (opts.guard == null or !opts.guard.?.isAborted())) {
            if (pool_opt) |p| p.close(io);
            return executePlainHttpAttempt(
                allocator,
                io,
                pool_opt,
                connect_host,
                connect_port,
                default_host,
                method,
                req_target,
                keep_alive,
                eff_opts,
                null,
            );
        }
        return err;
    };
}

fn connectTcpPlain(io: Io, host: []const u8, port: u16) !Io.net.Stream {
    return connectTcpPlainTimeout(io, host, port, 0, null);
}

fn connectTcpPlainTimeout(io: Io, host: []const u8, port: u16, timeout_ms: u32, guard: ?*SocketGuard) !Io.net.Stream {
    const clean = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']')
        host[1 .. host.len - 1]
    else
        host;
    var guard_hook_ctx: GuardHookCtx = undefined;
    const dl_hooks: net_util.DeadlineIo.SocketHooks = if (guard) |g| blk: {
        guard_hook_ctx = .{ .guard = g, .io = io };
        break :blk guard_hook_ctx.hooks();
    } else .{};
    const use_dl = (comptime is_posix_sockets) and (timeout_ms > 0 or guard != null);
    var dl: DeadlineIo = if (use_dl) DeadlineIo.initWithHooks(io, timeout_ms, dl_hooks) else undefined;
    const dial_io: Io = if (use_dl) dl.io() else io;

    const stream = if (Io.net.IpAddress.resolve(dial_io, clean, port)) |ip_addr|
        ip_addr.connect(dial_io, .{ .mode = .stream, .protocol = .tcp, .timeout = .none }) catch |err| {
            if (guard) |g| if (g.isAborted()) return error.Cancelled;
            if (use_dl and dl.timed_out) return error.ConnectionTimedOut;
            return err;
        }
    else |_| blk: {
        const host_name = Io.net.HostName.init(clean) catch return error.InvalidHostName;
        break :blk host_name.connect(dial_io, port, .{ .mode = .stream, .protocol = .tcp, .timeout = .none }) catch |err| {
            if (guard) |g| if (g.isAborted()) return error.Cancelled;
            if (use_dl and dl.timed_out) return error.ConnectionTimedOut;
            return err;
        };
    };
    net_util.setTcpNoDelay(stream.socket.handle);
    return stream;
}

const StreamHttpResult = struct {
    response: HttpResponse,
    reusable: bool,
};

fn executePlainHttpAttempt(
    allocator: Allocator,
    io: Io,
    pool_opt: ?*PlainConnPool,
    connect_host: []const u8,
    connect_port: u16,
    default_host: []const u8,
    method: std.http.Method,
    req_target: []const u8,
    keep_alive: bool,
    opts: RequestOptions,
    stale_retry_out: ?*bool,
) !HttpResponse {
    if (stale_retry_out) |sr| sr.* = false;

    var reused = false;
    const stream: Io.net.Stream = blk: {
        if (keep_alive) {
            if (pool_opt) |pool| {
                if (pool.take(connect_host, connect_port)) |s| {
                    reused = true;
                    break :blk s;
                }
                pool.close(io);
            }
        }
        break :blk connectTcpPlainTimeout(io, connect_host, connect_port, opts.socket_timeout_ms, opts.guard) catch |err| {
            if (opts.guard) |g| if (g.isAborted()) return error.Cancelled;
            return err;
        };
    };

    var keep_stream = false;
    defer if (!keep_stream) stream.close(io);

    const res = try executeHttp1OverStream(
        allocator,
        io,
        stream,
        reused,
        method,
        req_target,
        default_host,
        keep_alive,
        opts,
        stale_retry_out,
    );

    if (res.reusable and pool_opt != null) {
        pool_opt.?.put(io, connect_host, connect_port, stream);
        keep_stream = true;
    }
    return res.response;
}

fn requestUnix(
    allocator: Allocator,
    io: Io,
    pool_opt: ?*UnixConnPool,
    method: std.http.Method,
    url: []const u8,
    keep_alive: bool,
    opts: RequestOptions,
) !HttpResponse {
    var target = try parseUnixUrl(allocator, io, url);
    defer target.deinit(allocator);

    var retry_stale = false;
    return executeUnixHttpAttempt(
        allocator,
        io,
        pool_opt,
        target.socket_path,
        method,
        target.request_path,
        keep_alive,
        opts,
        &retry_stale,
    ) catch |err| {
        if (retry_stale and (opts.guard == null or !opts.guard.?.isAborted())) {
            if (pool_opt) |p| p.close(io);
            return executeUnixHttpAttempt(
                allocator,
                io,
                pool_opt,
                target.socket_path,
                method,
                target.request_path,
                keep_alive,
                opts,
                null,
            );
        }
        return err;
    };
}

fn executeUnixHttpAttempt(
    allocator: Allocator,
    io: Io,
    pool_opt: ?*UnixConnPool,
    socket_path: []const u8,
    method: std.http.Method,
    request_path: []const u8,
    keep_alive: bool,
    opts: RequestOptions,
    stale_retry_out: ?*bool,
) !HttpResponse {
    if (stale_retry_out) |sr| sr.* = false;

    var reused = false;
    const stream: Io.net.Stream = blk: {
        if (keep_alive) {
            if (pool_opt) |pool| {
                if (pool.take(io, socket_path)) |s| {
                    reused = true;
                    break :blk s;
                }
            }
        }
        const unix_addr = try Io.net.UnixAddress.init(socket_path);
        var guard_hook_ctx: GuardHookCtx = undefined;
        const dl_hooks: net_util.DeadlineIo.SocketHooks = if (opts.guard) |g| gh: {
            guard_hook_ctx = .{ .guard = g, .io = io };
            break :gh guard_hook_ctx.hooks();
        } else .{};
        const use_dl = (comptime is_posix_sockets) and (opts.socket_timeout_ms > 0 or opts.guard != null);
        var connect_dl: DeadlineIo = if (use_dl) DeadlineIo.initWithHooks(io, opts.socket_timeout_ms, dl_hooks) else undefined;
        const dial_io: Io = if (use_dl) connect_dl.io() else io;
        break :blk unix_addr.connect(dial_io) catch |err| {
            if (opts.guard) |g| {
                g.clear(io);
                if (g.isAborted()) return error.Cancelled;
            }
            if (use_dl and connect_dl.timed_out) return error.ConnectionTimedOut;
            return err;
        };
    };

    var keep_stream = false;
    defer if (!keep_stream) stream.close(io);

    const res = try executeHttp1OverStream(
        allocator,
        io,
        stream,
        reused,
        method,
        request_path,
        "localhost",
        keep_alive,
        opts,
        stale_retry_out,
    );

    if (res.reusable and pool_opt != null) {
        pool_opt.?.put(io, socket_path, stream);
        keep_stream = true;
    }
    return res.response;
}

/// Shared HTTP/1.1 request/response framing over any `Io.net.Stream` (plain TCP or `AF_UNIX`).
fn executeHttp1OverStream(
    allocator: Allocator,
    io: Io,
    stream: Io.net.Stream,
    reused: bool,
    method: std.http.Method,
    req_target: []const u8,
    default_host: []const u8,
    keep_alive: bool,
    opts: RequestOptions,
    stale_retry_out: ?*bool,
) !StreamHttpResult {
    const guard = opts.guard;
    const expect_stream = opts.expect_stream;
    const on_chunk = opts.on_chunk;
    const max_body_bytes = opts.max_body_bytes;

    defer if (guard) |g| g.clear(io);

    var guard_hook_ctx: GuardHookCtx = undefined;
    const dl_hooks: net_util.DeadlineIo.SocketHooks = if (guard) |g| blk: {
        guard_hook_ctx = .{ .guard = g, .io = io };
        break :blk guard_hook_ctx.hooks();
    } else .{};
    const use_deadline_io = (comptime is_posix_sockets) and (opts.socket_timeout_ms > 0 or guard != null);
    var deadline_io: DeadlineIo = if (use_deadline_io)
        DeadlineIo.initWithHooks(io, opts.socket_timeout_ms, dl_hooks)
    else
        undefined;
    const stream_io: Io = if (use_deadline_io) deadline_io.io() else io;
    if (guard) |g| {
        try g.track(io, stream.socket.handle);
    }

    var write_buf: [4096]u8 = undefined;
    var sw = stream.writer(stream_io, &write_buf);
    const w = &sw.interface;

    writeHttp1Request(w, method, req_target, default_host, opts.headers, opts.body, expect_stream, keep_alive) catch |err| {
        if (guard) |g| if (g.isAborted()) return error.Cancelled;
        const mapped = if (err == error.WriteFailed) (sw.err orelse error.WriteFailed) else err;
        if (reused and isStaleKeepAliveError(mapped)) {
            if (stale_retry_out) |sr| sr.* = true;
        }
        return mapped;
    };

    if (use_deadline_io and opts.socket_timeout_ms > 0) {
        deadline_io.reset(opts.socket_timeout_ms);
    }

    // Read HTTP/1.1 response head (skipping interim 1xx responses except 101, capped at 8).
    var read_buf: [8192]u8 = undefined;
    var sr = stream.reader(stream_io, &read_buf);
    const r = &sr.interface;

    var head_buf: std.ArrayList(u8) = .empty;
    defer head_buf.deinit(allocator);
    const max_head_len: usize = 64 * 1024;

    var interim_count: u8 = 0;
    var parsed = while (true) {
        head_buf.clearRetainingCapacity();
        var hp: std.http.HeadParser = .{};
        while (hp.state != .finished) {
            const avail = r.peekGreedy(1) catch |err| {
                if (guard) |g| if (g.isAborted()) return error.Cancelled;
                const mapped = if (err == error.ReadFailed)
                    (sr.err orelse error.ReadFailed)
                else if (head_buf.items.len == 0)
                    error.HttpConnectionClosing
                else
                    error.HttpRequestTruncated;
                if (reused and head_buf.items.len == 0 and isStaleKeepAliveError(mapped)) {
                    if (stale_retry_out) |sr_out| sr_out.* = true;
                }
                return mapped;
            };
            const consumed = hp.feed(avail);
            if (head_buf.items.len + consumed > max_head_len) return error.HttpHeadersOversize;
            try head_buf.appendSlice(allocator, avail[0..consumed]);
            r.toss(consumed);
        }

        if (use_deadline_io and opts.socket_timeout_ms > 0) {
            deadline_io.reset(opts.socket_timeout_ms);
        }

        var p = try parseHttpHead(allocator, head_buf.items, opts.capture_headers);
        if (p.status >= 100 and p.status < 200 and p.status != 101) {
            p.deinit(allocator);
            interim_count += 1;
            if (interim_count >= 8) return error.HttpHeadersInvalid;
            continue;
        }
        break p;
    };
    errdefer parsed.deinit(allocator);

    const status = parsed.status;
    if (method == .HEAD or status == 204 or status == 304 or (status >= 100 and status < 200)) {
        if (guard) |g| {
            g.clear(io);
            if (g.isAborted()) return error.Cancelled;
        }
        const reusable = keep_alive and !parsed.connection_close and r.buffered().len == 0 and (method == .HEAD or status == 204 or status == 304);
        return .{
            .response = .{
                .status = status,
                .content_type = parsed.content_type,
                .retry_after = parsed.retry_after,
                .body = &.{},
                .streamed = false,
                .response_started = true,
                .response_headers = parsed.response_headers,
            },
            .reusable = reusable,
        };
    }

    const do_stream = shouldStream(status, parsed.content_type, expect_stream, on_chunk != null);
    var body_list: std.ArrayList(u8) = .empty;
    errdefer body_list.deinit(allocator);

    const dl_ptr: ?*DeadlineIo = if (use_deadline_io) &deadline_io else null;
    var framing_allows_reuse = false;
    var stopped_early = false;
    if (parsed.is_chunked) {
        stopped_early = try readChunkedBody(allocator, r, &sr, guard, do_stream, on_chunk, &body_list, max_body_bytes, dl_ptr, opts.socket_timeout_ms);
        framing_allows_reuse = !stopped_early;
    } else if (parsed.content_length) |cl| {
        if (!do_stream and cl > max_body_bytes) return error.ResponseBodyTooLarge;
        var remaining: u64 = cl;
        while (remaining > 0) {
            const avail = r.peekGreedy(1) catch |err| {
                if (guard) |g| if (g.isAborted()) return error.Cancelled;
                if (err == error.ReadFailed) return sr.err orelse error.ReadFailed;
                return error.UnexpectedEndOfStream;
            };
            if (opts.socket_timeout_ms > 0) {
                if (dl_ptr) |dl| dl.reset(opts.socket_timeout_ms);
            }
            const take_len: usize = @intCast(@min(@as(u64, avail.len), remaining));
            const stopped = try deliverBodySlice(allocator, avail[0..take_len], do_stream, on_chunk, &body_list, max_body_bytes);
            r.toss(take_len);
            remaining -= take_len;
            if (stopped) {
                stopped_early = true;
                break;
            }
        }
        framing_allows_reuse = !stopped_early;
    } else {
        while (true) {
            const avail = r.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => {
                    if (guard) |g| if (g.isAborted()) return error.Cancelled;
                    return sr.err orelse error.ReadFailed;
                },
            };
            if (opts.socket_timeout_ms > 0) {
                if (dl_ptr) |dl| dl.reset(opts.socket_timeout_ms);
            }
            const stopped = try deliverBodySlice(allocator, avail, do_stream, on_chunk, &body_list, max_body_bytes);
            r.toss(avail.len);
            if (stopped) {
                stopped_early = true;
                break;
            }
        }
    }

    // Clear fd tracking BEFORE checking `isAborted()` so no late concurrent `abort()` can
    // shut down a socket right as we hand it back to `PlainConnPool` / `UnixConnPool`.
    if (guard) |g| {
        g.clear(io);
        if (g.isAborted()) return error.Cancelled;
    }

    const body: []u8 = if (do_stream) &.{} else try body_list.toOwnedSlice(allocator);
    return .{
        .response = .{
            .status = status,
            .content_type = parsed.content_type,
            .retry_after = parsed.retry_after,
            .body = body,
            .streamed = do_stream,
            .response_started = true,
            .response_headers = parsed.response_headers,
        },
        .reusable = keep_alive and framing_allows_reuse and !stopped_early and !parsed.connection_close and r.buffered().len == 0,
    };
}

fn writeHttp1Request(
    w: *Io.Writer,
    method: std.http.Method,
    req_path: []const u8,
    default_host: []const u8,
    headers: []const RawHeader,
    body_opt: ?[]const u8,
    expect_stream: bool,
    keep_alive: bool,
) Io.Writer.Error!void {
    try w.print("{s} {s} HTTP/1.1\r\n", .{ @tagName(method), req_path });

    var has_host = false;
    var has_ua = false;
    var has_ae = false;
    for (headers) |h| {
        if (!isValidHeaderName(h.name) or !isValidHeaderValue(h.value)) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "host")) has_host = true;
        if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) has_ua = true;
        if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding")) has_ae = true;
    }

    if (!has_host) {
        try w.print("Host: {s}\r\n", .{default_host});
    }
    if (!has_ua) {
        try w.writeAll("User-Agent: handz/" ++ core.version ++ "\r\n");
    }
    if (expect_stream and !has_ae) {
        try w.writeAll("Accept-Encoding: identity\r\n");
    }
    if (body_opt) |body| {
        try w.print("Content-Length: {d}\r\n", .{body.len});
    } else if (method == .POST or method == .PUT) {
        try w.writeAll("Content-Length: 0\r\n");
    }
    try w.writeAll(if (keep_alive) "Connection: keep-alive\r\n" else "Connection: close\r\n");

    for (headers) |h| {
        if (!isValidHeaderName(h.name) or !isValidHeaderValue(h.value)) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "connection") or
            std.ascii.eqlIgnoreCase(h.name, "content-length") or
            std.ascii.eqlIgnoreCase(h.name, "transfer-encoding"))
        {
            continue;
        }
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    try w.writeAll("\r\n");
    if (body_opt) |body| {
        if (body.len > 0) try w.writeAll(body);
    }
    try w.flush();
}

fn sendPayload(req: *std.http.Client.Request, payload: []const u8) !void {
    var bw = try req.sendBodyUnflushed(&.{});
    if (payload.len > 0) {
        try bw.writer.writeAll(payload);
    }
    try bw.end();
    try req.connection.?.flush();
}

fn extractConnReadError(conn: *const std.http.Client.Connection) anyerror {
    return switch (conn.protocol) {
        .plain => conn.stream_reader.err orelse error.ReadFailed,
        .tls => conn.getReadError() orelse error.ReadFailed,
    };
}

fn extractClientReadError(
    req: *const std.http.Client.Request,
    response: *const std.http.Client.Response,
    decompress: *const std.http.Decompress,
    guard: ?*SocketGuard,
) anyerror {
    if (guard) |g| if (g.isAborted()) return error.Cancelled;
    if (response.bodyErr()) |berr| return berr;
    switch (decompress.*) {
        .flate => |*d| {
            if (d.err) |derr| {
                if (derr != error.ReadFailed) return derr;
            }
        },
        .zstd => |*d| {
            if (d.err) |derr| {
                if (derr != error.ReadFailed) return derr;
            }
        },
        .none => {},
    }
    if (req.connection) |conn| {
        return extractConnReadError(conn);
    }
    return error.ReadFailed;
}

const ParsedHead = struct {
    status: u16,
    content_type: []u8,
    retry_after: ?[]u8,
    response_headers: []RawHeader,
    content_length: ?u64,
    is_chunked: bool,
    connection_close: bool = false,

    fn deinit(self: *ParsedHead, allocator: Allocator) void {
        if (self.content_type.len > 0) allocator.free(self.content_type);
        if (self.retry_after) |ra| allocator.free(ra);
        freeRawHeaders(allocator, self.response_headers);
        self.content_type = &.{};
        self.retry_after = null;
        self.response_headers = &.{};
    }
};

fn parseHttpHead(allocator: Allocator, head_bytes: []const u8, capture_headers: bool) !ParsedHead {
    var lines = std.mem.splitScalar(u8, head_bytes, '\n');
    const raw_status_line = lines.first();
    const status_line = std.mem.trimEnd(u8, raw_status_line, "\r");
    if (!startsWithIgnoreCase(status_line, "HTTP/")) return error.HttpHeadersInvalid;

    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.HttpHeadersInvalid;
    const after_sp = std.mem.trimStart(u8, status_line[sp1 + 1 ..], " ");
    if (after_sp.len < 3) return error.HttpHeadersInvalid;
    const status = std.fmt.parseInt(u16, after_sp[0..3], 10) catch return error.HttpHeadersInvalid;
    if (status < 100 or status > 999) return error.HttpHeadersInvalid;

    var acc: HeaderAccumulator = .{};
    errdefer acc.deinit(allocator);
    const capture_location = !capture_headers and isRedirectStatus(status);

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        try acc.feed(allocator, line[0..colon], line[colon + 1 ..], true, capture_headers, capture_location);
    }

    const res = try acc.finish(allocator);
    return .{
        .status = status,
        .content_type = res.content_type,
        .retry_after = res.retry_after,
        .response_headers = res.response_headers,
        .content_length = res.content_length,
        .is_chunked = res.is_chunked,
        .connection_close = res.connection_close,
    };
}

fn readLineStream(
    allocator: Allocator,
    r: *Io.Reader,
    sr: *Io.net.Stream.Reader,
    guard: ?*SocketGuard,
    out: *std.ArrayList(u8),
) !bool {
    out.clearRetainingCapacity();
    const max_line: usize = 16 * 1024;
    while (true) {
        const avail = r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                if (guard) |g| if (g.isAborted()) return error.Cancelled;
                if (out.items.len == 0) return false;
                return error.HttpChunkTruncated;
            },
            error.ReadFailed => {
                if (guard) |g| if (g.isAborted()) return error.Cancelled;
                return sr.err orelse error.ReadFailed;
            },
        };
        if (std.mem.indexOfScalar(u8, avail, '\n')) |nl| {
            if (out.items.len + nl > max_line) return error.HttpChunkInvalid;
            try out.appendSlice(allocator, avail[0..nl]);
            r.toss(nl + 1);
            if (out.items.len > 0 and out.items[out.items.len - 1] == '\r') {
                out.items.len -= 1;
            }
            return true;
        }
        if (out.items.len + avail.len > max_line) return error.HttpChunkInvalid;
        try out.appendSlice(allocator, avail);
        r.toss(avail.len);
    }
}

/// Reads an HTTP/1.1 chunked body. Returns `true` if streaming was ended early via `error.StopStream`.
fn readChunkedBody(
    allocator: Allocator,
    r: *Io.Reader,
    sr: *Io.net.Stream.Reader,
    guard: ?*SocketGuard,
    do_stream: bool,
    on_chunk: ?ChunkCallback,
    body_list: *std.ArrayList(u8),
    max_body_bytes: usize,
    deadline_io_opt: ?*DeadlineIo,
    idle_timeout_ms: u32,
) !bool {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

    while (true) {
        const got_line = try readLineStream(allocator, r, sr, guard, &line_buf);
        if (!got_line) return error.HttpChunkTruncated;
        if (idle_timeout_ms > 0) {
            if (deadline_io_opt) |dl| dl.reset(idle_timeout_ms);
        }

        // Strip optional chunk extensions (`;ext=val`) and whitespace.
        const raw_size = if (std.mem.indexOfScalar(u8, line_buf.items, ';')) |semi|
            line_buf.items[0..semi]
        else
            line_buf.items;
        const size_str = std.mem.trim(u8, raw_size, " \t");
        if (size_str.len == 0) return error.HttpChunkInvalid;

        const chunk_size = std.fmt.parseInt(u64, size_str, 16) catch return error.HttpChunkInvalid;
        if (chunk_size == 0) {
            // Drain optional trailer headers up to terminating empty line (capped at 128 trailers).
            // EOF before the terminating empty line MUST fail so dead sockets are never pooled.
            var trailer_count: usize = 0;
            while (true) {
                const got_trailer = try readLineStream(allocator, r, sr, guard, &line_buf);
                if (!got_trailer) return error.HttpChunkTruncated;
                if (idle_timeout_ms > 0) {
                    if (deadline_io_opt) |dl| dl.reset(idle_timeout_ms);
                }
                if (line_buf.items.len == 0) break;
                trailer_count += 1;
                if (trailer_count > 128) return error.HttpHeadersOversize;
            }
            return false;
        }

        var remaining: u64 = chunk_size;
        while (remaining > 0) {
            const avail = r.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => {
                    if (guard) |g| if (g.isAborted()) return error.Cancelled;
                    return error.HttpChunkTruncated;
                },
                error.ReadFailed => {
                    if (guard) |g| if (g.isAborted()) return error.Cancelled;
                    return sr.err orelse error.ReadFailed;
                },
            };
            if (idle_timeout_ms > 0) {
                if (deadline_io_opt) |dl| dl.reset(idle_timeout_ms);
            }
            const take_len: usize = @intCast(@min(@as(u64, avail.len), remaining));
            const stopped = try deliverBodySlice(allocator, avail[0..take_len], do_stream, on_chunk, body_list, max_body_bytes);
            r.toss(take_len);
            remaining -= take_len;
            if (stopped) return true;
        }

        // Consume CRLF (or LF) after chunk data.
        const crlf_line = try readLineStream(allocator, r, sr, guard, &line_buf);
        if (!crlf_line or line_buf.items.len != 0) return error.HttpChunkInvalid;
        if (idle_timeout_ms > 0) {
            if (deadline_io_opt) |dl| dl.reset(idle_timeout_ms);
        }
    }
}

// =============================================================================
// Unit Tests
// =============================================================================

const TestChunkCollector = struct {
    allocator: Allocator,
    chunks: std.ArrayList([]u8) = .empty,
    all: std.ArrayList(u8) = .empty,
    first_chunk_seen: ?*std.atomic.Value(bool) = null,

    fn deinit(self: *TestChunkCollector) void {
        for (self.chunks.items) |c| self.allocator.free(c);
        self.chunks.deinit(self.allocator);
        self.all.deinit(self.allocator);
    }

    fn callback(self: *TestChunkCollector) ChunkCallback {
        return .{
            .ctx = self,
            .func = onChunk,
        };
    }

    fn onChunk(ctx: *anyopaque, chunk: []const u8) anyerror!void {
        const self: *TestChunkCollector = @ptrCast(@alignCast(ctx));
        try self.chunks.append(self.allocator, try self.allocator.dupe(u8, chunk));
        try self.all.appendSlice(self.allocator, chunk);
        if (self.first_chunk_seen) |flag| {
            flag.store(true, .release);
        }
    }
};

fn readHttpRequestFromStream(allocator: Allocator, io: Io, stream: Io.net.Stream) ![]u8 {
    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const r = &sr.interface;

    var req_buf: std.ArrayList(u8) = .empty;
    errdefer req_buf.deinit(allocator);
    var hp: std.http.HeadParser = .{};

    while (hp.state != .finished) {
        const avail = r.peekGreedy(1) catch break;
        const consumed = hp.feed(avail);
        try req_buf.appendSlice(allocator, avail[0..consumed]);
        r.toss(consumed);
    }

    // Extract Content-Length if present and read exact body.
    var content_len: usize = 0;
    var lines = std.mem.splitScalar(u8, req_buf.items, '\n');
    _ = lines.first();
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_len = std.fmt.parseInt(usize, val, 10) catch 0;
        }
    }

    var remaining = content_len;
    while (remaining > 0) {
        const avail = r.peekGreedy(1) catch break;
        const n = @min(avail.len, remaining);
        try req_buf.appendSlice(allocator, avail[0..n]);
        r.toss(n);
        remaining -= n;
    }
    return req_buf.toOwnedSlice(allocator);
}

fn writeAllStream(io: Io, stream: Io.net.Stream, data: []const u8) !void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(data);
    try sw.interface.flush();
}

test "parseUnixUrl, isLoopbackHost, shouldStream, classifyNetworkError" {
    const alloc = std.testing.allocator;

    // 1. Colon-separated unix URL
    {
        var t = try parseUnixUrl(alloc, null, "unix:///path/to/sock:/v1/chat/completions?foo=1");
        defer t.deinit(alloc);
        try std.testing.expectEqualStrings("/path/to/sock", t.socket_path);
        try std.testing.expectEqualStrings("/v1/chat/completions?foo=1", t.request_path);
    }
    // 2. Embedded path unix URL (heuristic fallback when socket doesn't exist)
    {
        var t = try parseUnixUrl(alloc, null, "unix:///path/to/sock/v1/chat/completions");
        defer t.deinit(alloc);
        try std.testing.expectEqualStrings("/path/to/sock", t.socket_path);
        try std.testing.expectEqualStrings("/v1/chat/completions", t.request_path);
    }
    // 3. Embedded .sock path unix URL
    {
        var t = try parseUnixUrl(alloc, null, "unix:///tmp/my.sock/custom/route?a=2");
        defer t.deinit(alloc);
        try std.testing.expectEqualStrings("/tmp/my.sock", t.socket_path);
        try std.testing.expectEqualStrings("/custom/route?a=2", t.request_path);
    }
    // 4. http+unix percent-encoded URL
    {
        var t = try parseUnixUrl(alloc, null, "http+unix://%2Fpath%2Fto%2Fsock/v1/chat/completions");
        defer t.deinit(alloc);
        try std.testing.expectEqualStrings("/path/to/sock", t.socket_path);
        try std.testing.expectEqualStrings("/v1/chat/completions", t.request_path);
    }

    // Loopback detection
    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(isLoopbackHost("LOCALHOST."));
    try std.testing.expect(isLoopbackHost("::1"));
    try std.testing.expect(isLoopbackHost("[::1]"));
    try std.testing.expect(!isLoopbackHost("api.openai.com"));
    try std.testing.expect(!isLoopbackHost("10.0.0.1"));

    // Streaming decision parity
    try std.testing.expect(shouldStream(200, "text/event-stream; charset=utf-8", false, true));
    try std.testing.expect(shouldStream(200, "", true, true));
    try std.testing.expect(!shouldStream(200, "application/json", true, true));
    try std.testing.expect(!shouldStream(429, "text/event-stream", true, true));
    try std.testing.expect(!shouldStream(500, "", true, true));
    try std.testing.expect(!shouldStream(200, "text/event-stream", true, false));

    // Error classification
    try std.testing.expectEqual(NetworkErrorKind.connection_refused, classifyNetworkError(error.ConnectionRefused));
    try std.testing.expectEqual(NetworkErrorKind.dns_error, classifyNetworkError(error.UnknownHostName));
    try std.testing.expectEqual(NetworkErrorKind.timeout, classifyNetworkError(error.ConnectionTimedOut));
    try std.testing.expectEqual(NetworkErrorKind.tls_cert_error, classifyNetworkError(error.TlsInitializationFailed));
    try std.testing.expectEqual(NetworkErrorKind.tls_cert_error, classifyNetworkError(error.CertificateExpired));
    try std.testing.expectEqual(NetworkErrorKind.connection_reset, classifyNetworkError(error.ConnectionResetByPeer));
    try std.testing.expectEqual(NetworkErrorKind.connection_reset, classifyNetworkError(error.TlsConnectionTruncated));
    try std.testing.expectEqual(NetworkErrorKind.other, classifyNetworkError(error.OutOfMemory));
}

test "HTTP POST JSON response, custom headers, Retry-After, postForm, get, and loopback proxy bypass" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    // Configure an unreachable HTTP_PROXY to prove loopback bypass skips initDefaultProxies.
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HTTP_PROXY", "http://127.0.0.1:1");

    const transport = Transport.init(alloc, io, &env_map);

    // --- Case 1: POST returning 429 JSON + Retry-After (non-streamed even with expect_stream + on_chunk) ---
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                const body = "{\"error\":{\"message\":\"rate limited\"}}";
                const resp = try std.fmt.allocPrint(
                    ctx.alloc,
                    "HTTP/1.1 429 Too Many Requests\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Retry-After: 7\r\n" ++
                        "Content-Length: {d}\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "{s}",
                    .{ body.len, body },
                );
                defer ctx.alloc.free(resp);
                try writeAllStream(ctx.io, conn, resp);
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var future = try io.concurrent(SrvCtx.run, .{&sctx});

        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1/responses", .{port});
        defer alloc.free(url);

        const h_name = try alloc.dupe(u8, "X-Test-Auth");
        defer alloc.free(h_name);
        const h_val = try alloc.dupe(u8, "secret-token");
        defer alloc.free(h_val);
        const ct_name = try alloc.dupe(u8, "Content-Type");
        defer alloc.free(ct_name);
        const ct_val = try alloc.dupe(u8, "application/json");
        defer alloc.free(ct_val);
        const hdrs = [_]Header{
            .{ .name = h_name, .value = h_val },
            .{ .name = ct_name, .value = ct_val },
        };

        var collector = TestChunkCollector{ .allocator = alloc };
        defer collector.deinit();

        var resp = try transport.post(url, &hdrs, "{\"model\":\"gpt-test\"}", true, null, collector.callback());
        defer resp.deinit(alloc);

        try future.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqual(@as(u16, 429), resp.status);
        try std.testing.expectEqualStrings("application/json", resp.content_type);
        try std.testing.expect(resp.retry_after != null);
        try std.testing.expectEqualStrings("7", resp.retry_after.?);
        try std.testing.expectEqualStrings("{\"error\":{\"message\":\"rate limited\"}}", resp.body);
        try std.testing.expect(!resp.streamed);
        try std.testing.expect(resp.response_started);
        try std.testing.expectEqual(@as(usize, 0), collector.chunks.items.len);

        const req_raw = sctx.captured.?;
        try std.testing.expect(std.mem.indexOf(u8, req_raw, "POST /v1/responses HTTP/1.1") != null);
        try std.testing.expect(core.errors.containsIgnoreCase(req_raw, "x-test-auth: secret-token"));
        try std.testing.expect(std.mem.indexOf(u8, req_raw, "{\"model\":\"gpt-test\"}") != null);
    }

    // --- Case 2: postForm + get helpers ---
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                try writeAllStream(
                    ctx.io,
                    conn,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 17\r\nConnection: close\r\n\r\n{\"token\":\"ok123\"}",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var future = try io.concurrent(SrvCtx.run, .{&sctx});

        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/oauth/token", .{port});
        defer alloc.free(url);

        var resp = try transport.postForm(url, "grant_type=refresh_token&refresh_token=abc", &.{}, null);
        defer resp.deinit(alloc);

        try future.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("{\"token\":\"ok123\"}", resp.body);
        const req_raw = sctx.captured.?;
        try std.testing.expect(core.errors.containsIgnoreCase(req_raw, "content-type: application/x-www-form-urlencoded"));
        try std.testing.expect(core.errors.containsIgnoreCase(req_raw, "accept: application/json"));
        try std.testing.expect(std.mem.indexOf(u8, req_raw, "grant_type=refresh_token&refresh_token=abc") != null);
    }

    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                try writeAllStream(
                    ctx.io,
                    conn,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var future = try io.concurrent(SrvCtx.run, .{&sctx});

        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/health", .{port});
        defer alloc.free(url);

        var resp = try transport.get(url, &.{}, null);
        defer resp.deinit(alloc);

        try future.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("hello", resp.body);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "GET /health HTTP/1.1") != null);
    }
}

test "HTTP POST SSE streaming chunked delivery" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const chunk1 = "data: {\"delta\":\"hello\"}\n\n";
    const chunk2 = "data: {\"delta\":\" world\"}\n\n";
    const chunk3 = "data: [DONE]\n\n";

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            const req_raw = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
            ctx.alloc.free(req_raw);

            var wbuf: [1024]u8 = undefined;
            var sw = conn.writer(ctx.io, &wbuf);
            const w = &sw.interface;

            try w.writeAll(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: text/event-stream\r\n" ++
                    "Transfer-Encoding: chunked\r\n" ++
                    "Connection: close\r\n\r\n",
            );
            try w.flush();

            inline for (.{ chunk1, chunk2, chunk3 }) |part| {
                try w.print("{x}\r\n{s}\r\n", .{ part.len, part });
                try w.flush();
                ctx.io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
            try w.writeAll("0\r\n\r\n");
            try w.flush();
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
    var future = try io.concurrent(SrvCtx.run, .{&sctx});

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1/chat/completions", .{port});
    defer alloc.free(url);

    var collector = TestChunkCollector{ .allocator = alloc };
    defer collector.deinit();

    const transport = Transport.init(alloc, io, null);
    var resp = try transport.post(url, &.{}, "{\"stream\":true}", true, null, collector.callback());
    defer resp.deinit(alloc);

    try future.await(io);

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expect(resp.streamed);
    try std.testing.expect(resp.response_started);
    try std.testing.expectEqual(@as(usize, 0), resp.body.len);
    try std.testing.expectEqualStrings("text/event-stream", resp.content_type);
    try std.testing.expect(collector.chunks.items.len >= 2);
    try std.testing.expectEqualStrings(chunk1 ++ chunk2 ++ chunk3, collector.all.items);

    // Also verify ChatGPT-style SSE (no Content-Type header at all + expect_stream=true) streams via on_chunk.
    {
        const NoCtSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req_raw = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req_raw);
                try writeAllStream(
                    ctx.io,
                    conn,
                    "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\ndata: {\"ok\":1}\n\n",
                );
            }
        };
        var nctx = NoCtSrv{ .srv = &server, .io = io, .alloc = alloc };
        var nfut = try io.concurrent(NoCtSrv.run, .{&nctx});

        var c2 = TestChunkCollector{ .allocator = alloc };
        defer c2.deinit();

        var r2 = try transport.post(url, &.{}, "{\"stream\":true}", true, null, c2.callback());
        defer r2.deinit(alloc);
        try nfut.await(io);

        try std.testing.expectEqual(@as(u16, 200), r2.status);
        try std.testing.expect(r2.streamed);
        try std.testing.expectEqualStrings("", r2.content_type);
        try std.testing.expectEqual(@as(usize, 0), r2.body.len);
        try std.testing.expectEqualStrings("data: {\"ok\":1}\n\n", c2.all.items);
    }
}

test "AF_UNIX HTTP+SSE POST round-trip (Content-Length and chunked across URL schemes)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-http-test-{s}.sock", .{&hex});
    defer alloc.free(sock_path);

    Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

    const ua = try Io.net.UnixAddress.init(sock_path);
    var server = try ua.listen(io, .{});
    defer server.deinit(io);

    const transport = Transport.init(alloc, io, null);

    // --- 1. Embedded unix:// URL + Content-Length JSON + Retry-After ---
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                const payload = "{\"ok\":true}";
                const resp = try std.fmt.allocPrint(
                    ctx.alloc,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Retry-After: 3\r\n" ++
                        "Content-Length: {d}\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "{s}",
                    .{ payload.len, payload },
                );
                defer ctx.alloc.free(resp);
                try writeAllStream(ctx.io, conn, resp);
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var future = try io.concurrent(SrvCtx.run, .{&sctx});

        const url = try std.fmt.allocPrint(alloc, "unix://{s}/v1/chat/completions", .{sock_path});
        defer alloc.free(url);

        var resp = try transport.post(url, &.{}, "{\"ping\":1}", false, null, null);
        defer resp.deinit(alloc);

        try future.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("application/json", resp.content_type);
        try std.testing.expectEqualStrings("3", resp.retry_after.?);
        try std.testing.expectEqualStrings("{\"ok\":true}", resp.body);
        try std.testing.expect(!resp.streamed);
        try std.testing.expect(resp.response_started);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "POST /v1/chat/completions HTTP/1.1") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "Host: localhost") != null);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "{\"ping\":1}") != null);
    }

    // --- 2. Colon-delimited unix:// URL + Chunked SSE streaming ---
    {
        const part1 = "data: {\"tok\":\"a\"}\n\n";
        const part2 = "data: {\"tok\":\"b\"}\n\n";

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req_raw = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req_raw);

                var wbuf: [1024]u8 = undefined;
                var sw = conn.writer(ctx.io, &wbuf);
                const w = &sw.interface;
                try w.writeAll(
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Transfer-Encoding: Chunked\r\n" ++
                        "Connection: close\r\n\r\n",
                );
                try w.flush();
                try w.print("{x};ext=1\r\n{s}\r\n", .{ part1.len, part1 });
                try w.flush();
                ctx.io.sleep(.fromMilliseconds(10), .awake) catch {};
                try w.print("{x}\r\n{s}\r\n0\r\n\r\n", .{ part2.len, part2 });
                try w.flush();
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var future = try io.concurrent(SrvCtx.run, .{&sctx});

        const url = try std.fmt.allocPrint(alloc, "unix://{s}:/v1/chat/completions", .{sock_path});
        defer alloc.free(url);

        var collector = TestChunkCollector{ .allocator = alloc };
        defer collector.deinit();

        var resp = try transport.post(url, &.{}, "{\"stream\":true}", true, null, collector.callback());
        defer resp.deinit(alloc);

        try future.await(io);

        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(resp.streamed);
        try std.testing.expectEqual(@as(usize, 0), resp.body.len);
        try std.testing.expectEqualStrings(part1 ++ part2, collector.all.items);
    }

    // --- 3. http+unix:// percent-encoded URL + Chunked JSON body (non-streamed) ---
    {
        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            captured: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                ctx.captured = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                try writeAllStream(
                    ctx.io,
                    conn,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Transfer-Encoding: chunked\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "8\r\n{\"unix\":\r\n" ++
                        "5\r\ntrue}\r\n" ++
                        "0\r\n\r\n",
                );
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var future = try io.concurrent(SrvCtx.run, .{&sctx});

        var enc_buf: std.ArrayList(u8) = .empty;
        defer enc_buf.deinit(alloc);
        for (sock_path) |ch| {
            if (ch == '/') {
                try enc_buf.appendSlice(alloc, "%2F");
            } else {
                try enc_buf.append(alloc, ch);
            }
        }
        const url = try std.fmt.allocPrint(alloc, "http+unix://{s}/v1/responses", .{enc_buf.items});
        defer alloc.free(url);

        var collector = TestChunkCollector{ .allocator = alloc };
        defer collector.deinit();

        var resp = try transport.post(url, &.{}, "{}", true, null, collector.callback());
        defer resp.deinit(alloc);

        try future.await(io);
        defer if (sctx.captured) |c| alloc.free(c);

        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expect(!resp.streamed);
        try std.testing.expectEqualStrings("{\"unix\":true}", resp.body);
        try std.testing.expectEqual(@as(usize, 0), collector.chunks.items.len);
        try std.testing.expect(std.mem.indexOf(u8, sctx.captured.?, "POST /v1/responses HTTP/1.1") != null);
    }
}

test "SocketGuard abort unblocks stalled HTTP and AF_UNIX reads" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const transport = Transport.init(alloc, io, null);

    // --- 1. Pre-aborted guard fails immediately with Cancelled ---
    {
        var guard: SocketGuard = .{};
        guard.abort(io);
        try std.testing.expectError(
            error.Cancelled,
            transport.post("http://127.0.0.1:1/never", &.{}, "{}", false, &guard, null),
        );
        guard.reset(io);
        try std.testing.expect(!guard.isAborted());
    }

    // --- 2. Stalled HTTP TCP read before headers arrive ---
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try listen_addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();

        var saw_request = std.atomic.Value(bool).init(false);

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            saw_request: *std.atomic.Value(bool),

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req_raw = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req_raw);
                ctx.saw_request.store(true, .release);
                // Stall without sending headers until client shuts down / closes.
                var drain_buf: [64]u8 = undefined;
                var slices = [_][]u8{&drain_buf};
                while (true) {
                    const n = conn.read(ctx.io, &slices) catch break;
                    if (n == 0) break;
                }
            }
        };

        const AbortCtx = struct {
            io: Io,
            guard: *SocketGuard,
            saw_request: *std.atomic.Value(bool),

            fn run(ctx: *@This()) void {
                while (!ctx.saw_request.load(.acquire)) {
                    ctx.io.sleep(.fromMilliseconds(5), .awake) catch return;
                }
                ctx.io.sleep(.fromMilliseconds(15), .awake) catch return;
                ctx.guard.abort(ctx.io);
            }
        };

        var guard: SocketGuard = .{};
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .saw_request = &saw_request };
        var actx = AbortCtx{ .io = io, .guard = &guard, .saw_request = &saw_request };

        var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});
        var abort_future = try io.concurrent(AbortCtx.run, .{&actx});

        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/stall", .{port});
        defer alloc.free(url);

        const res = transport.post(url, &.{}, "{\"stall\":true}", true, &guard, null);
        try std.testing.expectError(error.Cancelled, res);

        abort_future.await(io);
        try srv_future.await(io);
    }

    // --- 3. Stalled AF_UNIX SSE read mid-stream ---
    {
        var rand_bytes: [6]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-http-test-abort-{s}.sock", .{&hex});
        defer alloc.free(sock_path);

        Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
        defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

        const ua = try Io.net.UnixAddress.init(sock_path);
        var server = try ua.listen(io, .{});
        defer server.deinit(io);

        var first_chunk_seen = std.atomic.Value(bool).init(false);
        const first_sse = "data: {\"partial\":1}\n\n";

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,

            fn run(ctx: *@This()) !void {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const req_raw = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                ctx.alloc.free(req_raw);

                var wbuf: [1024]u8 = undefined;
                var sw = conn.writer(ctx.io, &wbuf);
                const w = &sw.interface;
                try w.writeAll(
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Transfer-Encoding: chunked\r\n" ++
                        "Connection: close\r\n\r\n",
                );
                try w.print("{x}\r\n{s}\r\n", .{ first_sse.len, first_sse });
                try w.flush();

                // Stall mid-stream until client disconnects via SocketGuard.abort().
                var drain_buf: [64]u8 = undefined;
                var slices = [_][]u8{&drain_buf};
                while (true) {
                    const n = conn.read(ctx.io, &slices) catch break;
                    if (n == 0) break;
                }
            }
        };

        const AbortCtx = struct {
            io: Io,
            guard: *SocketGuard,
            first_chunk_seen: *std.atomic.Value(bool),

            fn run(ctx: *@This()) void {
                while (!ctx.first_chunk_seen.load(.acquire)) {
                    ctx.io.sleep(.fromMilliseconds(5), .awake) catch return;
                }
                ctx.io.sleep(.fromMilliseconds(15), .awake) catch return;
                ctx.guard.abort(ctx.io);
            }
        };

        var guard: SocketGuard = .{};
        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var actx = AbortCtx{ .io = io, .guard = &guard, .first_chunk_seen = &first_chunk_seen };

        var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});
        var abort_future = try io.concurrent(AbortCtx.run, .{&actx});

        var collector = TestChunkCollector{
            .allocator = alloc,
            .first_chunk_seen = &first_chunk_seen,
        };
        defer collector.deinit();

        const url = try std.fmt.allocPrint(alloc, "unix://{s}/v1/chat/completions", .{sock_path});
        defer alloc.free(url);

        const res = transport.post(url, &.{}, "{\"stream\":true}", true, &guard, collector.callback());
        try std.testing.expectError(error.Cancelled, res);
        try std.testing.expectEqualStrings(first_sse, collector.all.items);

        abort_future.await(io);
        try srv_future.await(io);
    }
}

fn readHttpRequestFromReader(allocator: Allocator, r: *Io.Reader) !?[]u8 {
    var req_buf: std.ArrayList(u8) = .empty;
    errdefer req_buf.deinit(allocator);
    var hp: std.http.HeadParser = .{};

    while (hp.state != .finished) {
        const avail = r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                if (req_buf.items.len == 0) return null;
                return error.UnexpectedEndOfStream;
            },
            error.ReadFailed => return error.ReadFailed,
        };
        const consumed = hp.feed(avail);
        try req_buf.appendSlice(allocator, avail[0..consumed]);
        r.toss(consumed);
    }

    var content_len: usize = 0;
    var lines = std.mem.splitScalar(u8, req_buf.items, '\n');
    _ = lines.first();
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_len = std.fmt.parseInt(usize, val, 10) catch 0;
        }
    }

    var remaining = content_len;
    while (remaining > 0) {
        const avail = r.peekGreedy(1) catch return error.UnexpectedEndOfStream;
        const n = @min(avail.len, remaining);
        try req_buf.appendSlice(allocator, avail[0..n]);
        r.toss(n);
        remaining -= n;
    }
    return try req_buf.toOwnedSlice(allocator);
}

test "SessionTransport reuses 1 TCP connection across sequential POST/SSE requests" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var accept_count = std.atomic.Value(usize).init(0);
    var req_count = std.atomic.Value(usize).init(0);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        accept_count: *std.atomic.Value(usize),
        req_count: *std.atomic.Value(usize),

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            _ = ctx.accept_count.fetchAdd(1, .acq_rel);

            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);
            const r = &sr.interface;
            const w = &sw.interface;

            // Handle 2 sequential keep-alive POST/SSE requests on the single accepted socket.
            for (0..2) |idx| {
                const req_raw = (try readHttpRequestFromReader(ctx.alloc, r)) orelse return error.UnexpectedEndOfStream;
                defer ctx.alloc.free(req_raw);
                _ = ctx.req_count.fetchAdd(1, .acq_rel);

                const sse_payload = if (idx == 0)
                    "data: {\"turn\":1}\n\n"
                else
                    "data: {\"turn\":2}\n\n";
                try w.writeAll(
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Transfer-Encoding: chunked\r\n\r\n",
                );
                try w.print("{x}\r\n{s}\r\n0\r\n\r\n", .{ sse_payload.len, sse_payload });
                try w.flush();
            }
        }
    };

    var sctx = SrvCtx{
        .srv = &server,
        .io = io,
        .alloc = alloc,
        .accept_count = &accept_count,
        .req_count = &req_count,
    };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    // Also configure an unreachable proxy to verify SessionTransport bypasses proxies on loopback.
    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("HTTP_PROXY", "http://127.0.0.1:1");

    var st = SessionTransport.init(alloc, io, &env_map);
    defer st.deinit();

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1/responses", .{port});
    defer alloc.free(url);

    var guard: SocketGuard = .{};

    var c1 = TestChunkCollector{ .allocator = alloc };
    defer c1.deinit();
    var r1 = try st.post(url, &.{}, "{\"turn\":1}", true, &guard, c1.callback());
    defer r1.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r1.status);
    try std.testing.expect(r1.streamed);
    try std.testing.expectEqualStrings("data: {\"turn\":1}\n\n", c1.all.items);

    var c2 = TestChunkCollector{ .allocator = alloc };
    defer c2.deinit();
    var r2 = try st.post(url, &.{}, "{\"turn\":2}", true, &guard, c2.callback());
    defer r2.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r2.status);
    try std.testing.expect(r2.streamed);
    try std.testing.expectEqualStrings("data: {\"turn\":2}\n\n", c2.all.items);

    try srv_future.await(io);
    try std.testing.expectEqual(@as(usize, 1), accept_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), req_count.load(.acquire));

    // Verify resetConnections() cleanly tears down idle pooled sockets.
    st.resetConnections();
}

test "SessionTransport transparently recovers when server closes idle keep-alive socket" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var accept_count = std.atomic.Value(usize).init(0);
    var req1_done = std.atomic.Value(bool).init(false);
    var conn1_closed = std.atomic.Value(bool).init(false);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        accept_count: *std.atomic.Value(usize),
        req1_done: *std.atomic.Value(bool),
        conn1_closed: *std.atomic.Value(bool),

        fn run(ctx: *@This()) !void {
            // Connection #1: serve request 1 with keep-alive, then close while idle.
            {
                const conn1 = try ctx.srv.accept(ctx.io);
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                var rbuf: [4096]u8 = undefined;
                var sr = conn1.reader(ctx.io, &rbuf);
                const req1 = (try readHttpRequestFromReader(ctx.alloc, &sr.interface)) orelse return error.UnexpectedEndOfStream;
                ctx.alloc.free(req1);

                const body1 = "{\"ok\":1}";
                const resp1 = try std.fmt.allocPrint(
                    ctx.alloc,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                    .{ body1.len, body1 },
                );
                defer ctx.alloc.free(resp1);
                try writeAllStream(ctx.io, conn1, resp1);

                // Wait until client returns conn1 to its idle pool, then close conn1.
                while (!ctx.req1_done.load(.acquire)) {
                    ctx.io.sleep(.fromMilliseconds(1), .awake) catch {};
                }
                conn1.close(ctx.io);
                ctx.conn1_closed.store(true, .release);
            }

            // Connection #2: accept the client's transparent fresh-socket retry.
            {
                const conn2 = try ctx.srv.accept(ctx.io);
                defer conn2.close(ctx.io);
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                var rbuf: [4096]u8 = undefined;
                var sr = conn2.reader(ctx.io, &rbuf);
                const req2 = (try readHttpRequestFromReader(ctx.alloc, &sr.interface)) orelse return error.UnexpectedEndOfStream;
                ctx.alloc.free(req2);

                const body2 = "{\"ok\":2}";
                const resp2 = try std.fmt.allocPrint(
                    ctx.alloc,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                    .{ body2.len, body2 },
                );
                defer ctx.alloc.free(resp2);
                try writeAllStream(ctx.io, conn2, resp2);
            }
        }
    };

    var sctx = SrvCtx{
        .srv = &server,
        .io = io,
        .alloc = alloc,
        .accept_count = &accept_count,
        .req1_done = &req1_done,
        .conn1_closed = &conn1_closed,
    };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    var st = SessionTransport.init(alloc, io, null);
    defer st.deinit();

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1/responses", .{port});
    defer alloc.free(url);

    var r1 = try st.post(url, &.{}, "{\"req\":1}", false, null, null);
    defer r1.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r1.status);
    try std.testing.expectEqualStrings("{\"ok\":1}", r1.body);

    req1_done.store(true, .release);
    while (!conn1_closed.load(.acquire)) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    // Brief yield so the kernel delivers the FIN to the idle client socket.
    io.sleep(.fromMilliseconds(5), .awake) catch {};

    var r2 = try st.post(url, &.{}, "{\"req\":2}", false, null, null);
    defer r2.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r2.status);
    try std.testing.expectEqualStrings("{\"ok\":2}", r2.body);

    try srv_future.await(io);
    try std.testing.expectEqual(@as(usize, 2), accept_count.load(.acquire));
}

test "SessionTransport SocketGuard.abort cancels pooled streaming request without blocking or leaking" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var first_chunk_seen = std.atomic.Value(bool).init(false);
    var accept_count = std.atomic.Value(usize).init(0);
    const first_sse = "data: {\"partial\":1}\n\n";

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        accept_count: *std.atomic.Value(usize),

        fn run(ctx: *@This()) !void {
            // Connection #1: stream 1 chunk and stall until client aborts.
            {
                const conn1 = try ctx.srv.accept(ctx.io);
                defer conn1.close(ctx.io);
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                var rbuf: [4096]u8 = undefined;
                var sr = conn1.reader(ctx.io, &rbuf);
                const req1 = (try readHttpRequestFromReader(ctx.alloc, &sr.interface)) orelse return error.UnexpectedEndOfStream;
                ctx.alloc.free(req1);

                var wbuf: [1024]u8 = undefined;
                var sw = conn1.writer(ctx.io, &wbuf);
                const w = &sw.interface;
                try w.writeAll(
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Transfer-Encoding: chunked\r\n\r\n",
                );
                try w.print("{x}\r\n{s}\r\n", .{ first_sse.len, first_sse });
                try w.flush();

                var drain_buf: [64]u8 = undefined;
                var slices = [_][]u8{&drain_buf};
                while (true) {
                    const n = conn1.read(ctx.io, &slices) catch break;
                    if (n == 0) break;
                }
            }

            // Connection #2: verify aborted socket did not poison the pool.
            {
                const conn2 = try ctx.srv.accept(ctx.io);
                defer conn2.close(ctx.io);
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                var rbuf: [4096]u8 = undefined;
                var sr = conn2.reader(ctx.io, &rbuf);
                const req2 = (try readHttpRequestFromReader(ctx.alloc, &sr.interface)) orelse return error.UnexpectedEndOfStream;
                ctx.alloc.free(req2);

                try writeAllStream(
                    ctx.io,
                    conn2,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"ok\":true}",
                );
            }
        }
    };

    const AbortCtx = struct {
        io: Io,
        guard: *SocketGuard,
        first_chunk_seen: *std.atomic.Value(bool),

        fn run(ctx: *@This()) void {
            while (!ctx.first_chunk_seen.load(.acquire)) {
                ctx.io.sleep(.fromMilliseconds(2), .awake) catch return;
            }
            ctx.io.sleep(.fromMilliseconds(10), .awake) catch return;
            ctx.guard.abort(ctx.io);
        }
    };

    var guard: SocketGuard = .{};
    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc, .accept_count = &accept_count };
    var actx = AbortCtx{ .io = io, .guard = &guard, .first_chunk_seen = &first_chunk_seen };

    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});
    var abort_future = try io.concurrent(AbortCtx.run, .{&actx});

    var st = SessionTransport.init(alloc, io, null);
    defer st.deinit();

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1/responses", .{port});
    defer alloc.free(url);

    var collector = TestChunkCollector{
        .allocator = alloc,
        .first_chunk_seen = &first_chunk_seen,
    };
    defer collector.deinit();

    const res1 = st.post(url, &.{}, "{\"stream\":true}", true, &guard, collector.callback());
    try std.testing.expectError(error.Cancelled, res1);
    try std.testing.expectEqualStrings(first_sse, collector.all.items);
    abort_future.await(io);

    // Next request on the same SessionTransport must succeed on a fresh socket.
    guard.reset(io);
    var r2 = try st.post(url, &.{}, "{\"after_abort\":true}", false, &guard, null);
    defer r2.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r2.status);
    try std.testing.expectEqualStrings("{\"ok\":true}", r2.body);

    try srv_future.await(io);
    try std.testing.expectEqual(@as(usize, 2), accept_count.load(.acquire));
}

test "postCapped rejects oversized HTTP and AF_UNIX response bodies with ResponseBodyTooLarge" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,

        fn run(ctx: *@This()) !void {
            const conn = try ctx.srv.accept(ctx.io);
            defer conn.close(ctx.io);
            const req = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
            ctx.alloc.free(req);
            const big_body: [256]u8 = @splat('A');
            const resp = try std.fmt.allocPrint(
                ctx.alloc,
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ big_body.len, &big_body },
            );
            defer ctx.alloc.free(resp);
            writeAllStream(ctx.io, conn, resp) catch {};
        }
    };
    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    var st = SessionTransport.init(alloc, io, null);
    defer st.deinit();

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/hook", .{port});
    defer alloc.free(url);

    try std.testing.expectError(
        error.ResponseBodyTooLarge,
        st.postCapped(url, &.{}, "{}", false, null, null, 64),
    );
    try srv_future.await(io);

    if (comptime !build_options.enable_tls) {
        try std.testing.expectError(error.TlsDisabled, st.post("https://example.com/v1/chat/completions", &.{}, "{}", false, null, null));
        const one_shot = Transport.init(alloc, io, null);
        try std.testing.expectError(error.TlsDisabled, one_shot.get("https://example.com/", &.{}, null));
    }
}

test "setTcpNoDelay enables TCP_NODELAY on TCP sockets and ignores non-TCP AF_UNIX sockets" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const AcceptCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        fn run(ctx: *@This()) !void {
            const c = try ctx.srv.accept(ctx.io);
            c.close(ctx.io);
        }
    };
    var actx = AcceptCtx{ .srv = &server, .io = io };
    var fut = try io.concurrent(AcceptCtx.run, .{&actx});

    const stream = try connectTcpPlain(io, "127.0.0.1", port);
    defer stream.close(io);

    var val: c_int = 0;
    var len: std.posix.socklen_t = @sizeOf(c_int);
    const rc = std.posix.system.getsockopt(
        stream.socket.handle,
        std.posix.IPPROTO.TCP,
        std.posix.TCP.NODELAY,
        std.mem.asBytes(&val).ptr,
        &len,
    );
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    try std.testing.expect(val != 0);

    try fut.await(io);

    // Calling setTcpNoDelay on an AF_UNIX socket must ignore errors gracefully without panicking.
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-nodelay-test-{s}.sock", .{&hex});
    defer alloc.free(sock_path);
    Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

    const ua = try Io.net.UnixAddress.init(sock_path);
    var userver = try ua.listen(io, .{});
    defer userver.deinit(io);
    setTcpNoDelay(userver.socket.handle);
}

test "parseHttpHead falls back to x-ratelimit-reset-* headers when Retry-After is absent" {
    const alloc = std.testing.allocator;

    // 1. Falls back to largest numeric x-ratelimit-reset-* header when Retry-After is omitted
    const raw1 =
        "HTTP/1.1 429 Too Many Requests\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Mcp-Session-Id: sess-abc\r\n" ++
        "x-ratelimit-reset-tokens-minute: 12.5\r\n" ++
        "x-ratelimit-reset-requests-minute: 48.2\r\n" ++
        "Content-Length: 2\r\n\r\n";
    var h1 = try parseHttpHead(alloc, raw1, true);
    defer h1.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 429), h1.status);
    try std.testing.expectEqualStrings("48.2", h1.retry_after.?);
    try std.testing.expectEqual(@as(usize, 5), h1.response_headers.len);

    // 1b. With capture_headers = false, response_headers is empty while Retry-After/Content-Type still parse.
    var h1_no_cap = try parseHttpHead(alloc, raw1, false);
    defer h1_no_cap.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), h1_no_cap.response_headers.len);
    try std.testing.expectEqualStrings("48.2", h1_no_cap.retry_after.?);
    try std.testing.expectEqualStrings("application/json", h1_no_cap.content_type);

    // 2. Explicit Retry-After takes precedence over x-ratelimit-reset-*
    const raw2 =
        "HTTP/1.1 429 Too Many Requests\r\n" ++
        "x-ratelimit-reset-requests-minute: 60\r\n" ++
        "Retry-After: 9\r\n" ++
        "Content-Length: 2\r\n\r\n";
    var h2 = try parseHttpHead(alloc, raw2, false);
    defer h2.deinit(alloc);
    try std.testing.expectEqualStrings("9", h2.retry_after.?);
}

test "requestRaw/request: arbitrary methods, response_headers/getHeader, AF_UNIX Accept-Encoding: identity, and StopStream" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // --- 1. TCP HTTP: POST with MCP headers, response_headers + case-insensitive getHeader, DELETE, and StopStream ---
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try listen_addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();

        const SrvCtx = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            req1: ?[]u8 = null,
            req2: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                // Request 1: POST returning JSON + Mcp-Session-Id + duplicate X-Custom
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.req1 = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                    const body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
                    const resp = try std.fmt.allocPrint(
                        ctx.alloc,
                        "HTTP/1.1 200 OK\r\n" ++
                            "Content-Type: application/json\r\n" ++
                            "Mcp-Session-Id: mcp-sess-42\r\n" ++
                            "X-Custom: first\r\n" ++
                            "X-Custom: second\r\n" ++
                            "Content-Length: {d}\r\n" ++
                            "Connection: close\r\n\r\n{s}",
                        .{ body.len, body },
                    );
                    defer ctx.alloc.free(resp);
                    try writeAllStream(ctx.io, conn, resp);
                }
                // Request 2: DELETE returning 204 No Content + Mcp-Session-Id
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.req2 = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                    try writeAllStream(
                        ctx.io,
                        conn,
                        "HTTP/1.1 204 No Content\r\nMcp-Session-Id: mcp-sess-42\r\nConnection: close\r\n\r\n",
                    );
                }
                // Request 3: POST returning infinite SSE stream; client stops early via error.StopStream
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const req3 = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                    ctx.alloc.free(req3);
                    const ev1 = "data: {\"id\":99,\"result\":true}\n\n";
                    var wbuf: [1024]u8 = undefined;
                    var sw = conn.writer(ctx.io, &wbuf);
                    const w = &sw.interface;
                    try w.writeAll(
                        "HTTP/1.1 200 OK\r\n" ++
                            "Content-Type: text/event-stream\r\n" ++
                            "Mcp-Session-Id: sse-sess-7\r\n" ++
                            "Transfer-Encoding: chunked\r\n\r\n",
                    );
                    try w.print("{x}\r\n{s}\r\n", .{ ev1.len, ev1 });
                    try w.flush();
                    // Hold stream open until client closes upon StopStream.
                    var tmp: [32]u8 = undefined;
                    var vecs = [_][]u8{&tmp};
                    while (true) {
                        const n = conn.read(ctx.io, &vecs) catch break;
                        if (n == 0) break;
                    }
                }
            }
        };

        var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = alloc };
        var fut = try io.concurrent(SrvCtx.run, .{&sctx});

        const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{port});
        defer alloc.free(url);

        var st = SessionTransport.init(alloc, io, null);
        defer st.deinit();

        const req_hdrs = [_]RawHeader{
            .{ .name = "Accept", .value = "application/json, text/event-stream" },
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "MCP-Protocol-Version", .value = "2025-03-26" },
        };

        // Case 1: POST JSON + response header lookup (explicit capture_headers = true)
        var r1 = try st.request(.POST, url, .{
            .headers = &req_hdrs,
            .body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\"}",
            .socket_timeout_ms = 5000,
            .capture_headers = true,
        });
        defer r1.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 200), r1.status);
        try std.testing.expectEqualStrings("mcp-sess-42", r1.getHeader("mcp-session-id").?);
        try std.testing.expectEqualStrings("mcp-sess-42", r1.getHeader("MCP-SESSION-ID").?);
        try std.testing.expectEqualStrings("application/json", r1.getHeader("content-type").?);
        try std.testing.expectEqualStrings("second", r1.getHeader("x-custom").?);
        try std.testing.expect(r1.getHeader("x-missing") == null);

        // Case 2: DELETE bodiless request
        const del_hdrs = [_]RawHeader{
            .{ .name = "Mcp-Session-Id", .value = "mcp-sess-42" },
        };
        var r2 = try st.request(.DELETE, url, .{
            .headers = &del_hdrs,
            .capture_headers = true,
        });
        defer r2.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 204), r2.status);
        try std.testing.expectEqual(@as(usize, 0), r2.body.len);
        try std.testing.expectEqualStrings("mcp-sess-42", r2.getHeader("Mcp-Session-Id").?);

        // Case 3: SSE early stop via error.StopStream returns full HttpResponse + headers
        const Stopper = struct {
            allocator: Allocator,
            seen: std.ArrayList(u8) = .empty,

            fn deinit(self: *@This()) void {
                self.seen.deinit(self.allocator);
            }

            fn onChunk(ctx: *anyopaque, chunk: []const u8) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                try self.seen.appendSlice(self.allocator, chunk);
                return error.StopStream;
            }
        };
        var stopper = Stopper{ .allocator = alloc };
        defer stopper.deinit();

        var r3 = try st.request(.POST, url, .{
            .headers = &req_hdrs,
            .body = "{\"id\":99}",
            .on_chunk = .{ .ctx = &stopper, .func = Stopper.onChunk },
            .capture_headers = true,
        });
        defer r3.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 200), r3.status);
        try std.testing.expect(r3.streamed);
        try std.testing.expectEqualStrings("sse-sess-7", r3.getHeader("mcp-session-id").?);
        try std.testing.expect(std.mem.indexOf(u8, stopper.seen.items, "\"id\":99") != null);

        try fut.await(io);
        defer if (sctx.req1) |b| alloc.free(b);
        defer if (sctx.req2) |b| alloc.free(b);

        try std.testing.expect(core.errors.containsIgnoreCase(sctx.req1.?, "accept: application/json, text/event-stream"));
        try std.testing.expect(core.errors.containsIgnoreCase(sctx.req1.?, "mcp-protocol-version: 2025-03-26"));
        try std.testing.expect(std.mem.startsWith(u8, sctx.req2.?, "DELETE /mcp HTTP/1.1"));
        try std.testing.expect(core.errors.containsIgnoreCase(sctx.req2.?, "mcp-session-id: mcp-sess-42"));
    }

    // --- 2. AF_UNIX: Accept-Encoding: identity on streaming, DELETE, unix:///path & unix:///path:/subpath ---
    {
        var rand_bytes: [6]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-http-mcp-{s}.sock", .{&hex});
        defer alloc.free(sock_path);
        Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
        defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

        const ua = try Io.net.UnixAddress.init(sock_path);
        var server = try ua.listen(io, .{});
        defer server.deinit(io);

        const UnixSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            req1: ?[]u8 = null,
            req2: ?[]u8 = null,

            fn run(ctx: *@This()) !void {
                // 1. Streaming POST to unix:///path (expect Accept-Encoding: identity + Mcp-Session-Id response)
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.req1 = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                    try writeAllStream(
                        ctx.io,
                        conn,
                        "HTTP/1.1 200 OK\r\n" ++
                            "Content-Type: text/event-stream\r\n" ++
                            "Mcp-Session-Id: unix-sess-1\r\n" ++
                            "Connection: close\r\n\r\n" ++
                            "data: {\"ok\":1}\n\n",
                    );
                }
                // 2. DELETE to unix:///path:/mcp
                {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    ctx.req2 = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                    try writeAllStream(
                        ctx.io,
                        conn,
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
                    );
                }
            }
        };

        var uctx = UnixSrv{ .srv = &server, .io = io, .alloc = alloc };
        var ufut = try io.concurrent(UnixSrv.run, .{&uctx});

        const transport = Transport.init(alloc, io, null);

        const root_url = try std.fmt.allocPrint(alloc, "unix://{s}", .{sock_path});
        defer alloc.free(root_url);
        var col = TestChunkCollector{ .allocator = alloc };
        defer col.deinit();
        var ur1 = try transport.request(.POST, root_url, .{
            .body = "{}",
            .expect_stream = true,
            .on_chunk = col.callback(),
            .capture_headers = true,
        });
        defer ur1.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 200), ur1.status);
        try std.testing.expect(ur1.streamed);
        try std.testing.expectEqualStrings("unix-sess-1", ur1.getHeader("mcp-session-id").?);
        try std.testing.expectEqualStrings("data: {\"ok\":1}\n\n", col.all.items);

        const sub_url = try std.fmt.allocPrint(alloc, "unix://{s}:/mcp", .{sock_path});
        defer alloc.free(sub_url);
        var ur2 = try transport.requestRaw(.DELETE, sub_url, &.{}, null, false, null, null, DEFAULT_MAX_BODY_BYTES);
        defer ur2.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 200), ur2.status);
        try std.testing.expectEqualStrings("{}", ur2.body);

        try ufut.await(io);
        defer if (uctx.req1) |b| alloc.free(b);
        defer if (uctx.req2) |b| alloc.free(b);

        try std.testing.expect(std.mem.startsWith(u8, uctx.req1.?, "POST / HTTP/1.1"));
        try std.testing.expect(core.errors.containsIgnoreCase(uctx.req1.?, "accept-encoding: identity"));
        try std.testing.expect(std.mem.startsWith(u8, uctx.req2.?, "DELETE /mcp HTTP/1.1"));
    }
}

test "HeaderAccumulator deinit has no wrong-size free or double-free on parseHttpHead error" {
    const alloc = std.testing.allocator;
    const bad = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Type: application/json\r\nX-Custom: abc\r\nContent-Length: not-a-number\r\n\r\n";
    try std.testing.expectError(error.InvalidContentLength, parseHttpHead(alloc, bad, true));
}

test "SessionTransport reuses AF_UNIX keep-alive socket, recovers from stale close, rejects EOF pooling, and times out cleanly" {
    if (comptime !build_options.enable_net) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-http-unix-ka-{s}.sock", .{&hex});
    defer alloc.free(sock_path);

    Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

    const ua = try Io.net.UnixAddress.init(sock_path);
    var server = try ua.listen(io, .{});
    defer server.deinit(io);

    var accept_count = std.atomic.Value(usize).init(0);
    var req_count = std.atomic.Value(usize).init(0);
    var req2_done = std.atomic.Value(bool).init(false);
    var conn1_closed = std.atomic.Value(bool).init(false);

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        accept_count: *std.atomic.Value(usize),
        req_count: *std.atomic.Value(usize),
        req2_done: *std.atomic.Value(bool),
        conn1_closed: *std.atomic.Value(bool),
        req1_raw: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            // Connection #1: serve 2 sequential keep-alive requests (Content-Length + chunked SSE), then close idle.
            {
                const conn1 = try ctx.srv.accept(ctx.io);
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = conn1.reader(ctx.io, &rbuf);
                var sw = conn1.writer(ctx.io, &wbuf);
                const r = &sr.interface;
                const w = &sw.interface;

                ctx.req1_raw = (try readHttpRequestFromReader(ctx.alloc, r)) orelse return error.UnexpectedEndOfStream;
                _ = ctx.req_count.fetchAdd(1, .acq_rel);
                const body1 = "{\"n\":1}";
                try w.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                    .{ body1.len, body1 },
                );
                try w.flush();

                const req2 = (try readHttpRequestFromReader(ctx.alloc, r)) orelse return error.UnexpectedEndOfStream;
                ctx.alloc.free(req2);
                _ = ctx.req_count.fetchAdd(1, .acq_rel);
                const sse2 = "data: {\"n\":2}\n\n";
                try w.writeAll(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n",
                );
                try w.print("{x}\r\n{s}\r\n0\r\n\r\n", .{ sse2.len, sse2 });
                try w.flush();

                while (!ctx.req2_done.load(.acquire)) {
                    ctx.io.sleep(.fromMilliseconds(1), .awake) catch {};
                }
                conn1.close(ctx.io);
                ctx.conn1_closed.store(true, .release);
            }

            // Connection #2: accept transparent fresh retry for Req 3, reuse for Req 4 (EOF-delimited, must not pool).
            {
                const conn2 = try ctx.srv.accept(ctx.io);
                defer conn2.close(ctx.io);
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = conn2.reader(ctx.io, &rbuf);
                var sw = conn2.writer(ctx.io, &wbuf);
                const r = &sr.interface;
                const w = &sw.interface;

                const req3 = (try readHttpRequestFromReader(ctx.alloc, r)) orelse return error.UnexpectedEndOfStream;
                ctx.alloc.free(req3);
                _ = ctx.req_count.fetchAdd(1, .acq_rel);
                const body3 = "{\"n\":3}";
                try w.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
                    .{ body3.len, body3 },
                );
                try w.flush();

                const req4 = (try readHttpRequestFromReader(ctx.alloc, r)) orelse return error.UnexpectedEndOfStream;
                ctx.alloc.free(req4);
                _ = ctx.req_count.fetchAdd(1, .acq_rel);
                try w.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\neof-body");
                try w.flush();
            }

            // Connection #3: stall without replying so socket_timeout_ms aborts cleanly.
            {
                const conn3 = try ctx.srv.accept(ctx.io);
                defer conn3.close(ctx.io);
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);

                var rbuf: [4096]u8 = undefined;
                var sr = conn3.reader(ctx.io, &rbuf);
                const req5 = (try readHttpRequestFromReader(ctx.alloc, &sr.interface)) orelse return error.UnexpectedEndOfStream;
                ctx.alloc.free(req5);

                var drain_buf: [64]u8 = undefined;
                var slices = [_][]u8{&drain_buf};
                while (true) {
                    const n = conn3.read(ctx.io, &slices) catch break;
                    if (n == 0) break;
                }
            }
        }
    };

    var sctx = SrvCtx{
        .srv = &server,
        .io = io,
        .alloc = alloc,
        .accept_count = &accept_count,
        .req_count = &req_count,
        .req2_done = &req2_done,
        .conn1_closed = &conn1_closed,
    };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    var st = SessionTransport.init(alloc, io, null);
    defer st.deinit();

    const url1 = try std.fmt.allocPrint(alloc, "unix://{s}:/req1", .{sock_path});
    defer alloc.free(url1);
    const url2 = try std.fmt.allocPrint(alloc, "unix://{s}:/req2", .{sock_path});
    defer alloc.free(url2);
    const url3 = try std.fmt.allocPrint(alloc, "unix://{s}:/req3", .{sock_path});
    defer alloc.free(url3);
    const url4 = try std.fmt.allocPrint(alloc, "unix://{s}:/req4", .{sock_path});
    defer alloc.free(url4);
    const url5 = try std.fmt.allocPrint(alloc, "unix://{s}:/stall", .{sock_path});
    defer alloc.free(url5);

    // 1. First AF_UNIX request with per-request socket_timeout_ms pools the socket cleanly.
    var r1 = try st.request(.POST, url1, .{
        .body = "{\"r\":1}",
        .socket_timeout_ms = 5000,
    });
    defer r1.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r1.status);
    try std.testing.expectEqualStrings("{\"n\":1}", r1.body);
    try std.testing.expectEqual(@as(usize, 1), accept_count.load(.acquire));
    try std.testing.expect(st.unix_pool.stream != null);

    // 2. Second sequential AF_UNIX request reuses the exact same accepted socket (accept_count == 1).
    var col = TestChunkCollector{ .allocator = alloc };
    defer col.deinit();
    var r2 = try st.post(url2, &.{}, "{\"r\":2}", true, null, col.callback());
    defer r2.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r2.status);
    try std.testing.expect(r2.streamed);
    try std.testing.expectEqualStrings("data: {\"n\":2}\n\n", col.all.items);
    try std.testing.expectEqual(@as(usize, 1), accept_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), req_count.load(.acquire));
    try std.testing.expect(st.unix_pool.stream != null);

    // 3. Server closes idle Conn #1 -> Req 3 transparently recovers on a fresh dial (accept_count == 2).
    req2_done.store(true, .release);
    while (!conn1_closed.load(.acquire)) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    io.sleep(.fromMilliseconds(5), .awake) catch {};

    var r3 = try st.post(url3, &.{}, "{\"r\":3}", false, null, null);
    defer r3.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r3.status);
    try std.testing.expectEqualStrings("{\"n\":3}", r3.body);
    try std.testing.expectEqual(@as(usize, 2), accept_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), req_count.load(.acquire));
    try std.testing.expect(st.unix_pool.stream != null);

    // 4. Req 4 reuses Conn #2, receives EOF-delimited body -> must NOT return socket to pool.
    var r4 = try st.post(url4, &.{}, "{\"r\":4}", false, null, null);
    defer r4.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r4.status);
    try std.testing.expectEqualStrings("eof-body", r4.body);
    try std.testing.expectEqual(@as(usize, 2), accept_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 4), req_count.load(.acquire));
    try std.testing.expect(st.unix_pool.stream == null);

    // 5. Req 5 stalls on Conn #3 -> socket_timeout_ms aborts cleanly with ConnectionTimedOut.
    const stall_start = Io.Clock.awake.now(io);
    try std.testing.expectError(
        error.ConnectionTimedOut,
        st.request(.POST, url5, .{ .body = "{}", .socket_timeout_ms = 80 }),
    );
    try std.testing.expect(stall_start.untilNow(io, .awake).toMilliseconds() < 1000);
    try std.testing.expect(st.unix_pool.stream == null);

    try srv_future.await(io);
    defer if (sctx.req1_raw) |b| alloc.free(b);
    try std.testing.expectEqual(@as(usize, 3), accept_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 4), req_count.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, sctx.req1_raw.?, "User-Agent: handz/" ++ core.version ++ "\r\n") != null);
    try std.testing.expect(core.errors.containsIgnoreCase(sctx.req1_raw.?, "connection: keep-alive"));

    st.resetConnections();
    try std.testing.expect(st.unix_pool.stream == null);
}

test "Multi-hop cross-origin HTTP GET redirects strip sensitive headers without aliasing and handle uppercase scheme" {
    if (comptime !build_options.enable_net or !build_options.enable_tls) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Spin up 3 distinct local HTTP servers (different ports = different origins): A -> B -> C
    // Plus a same-origin hop on A: /same -> /to-b -> B:/hop2 -> C:/final
    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var srv_a = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_a.deinit(io);
    const port_a = srv_a.socket.address.getPort();

    var srv_b = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_b.deinit(io);
    const port_b = srv_b.socket.address.getPort();

    var srv_c = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv_c.deinit(io);
    const port_c = srv_c.socket.address.getPort();

    const HopSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        requests_to_serve: usize,
        loc1: []const u8,
        loc2: ?[]const u8 = null,
        body: []const u8 = "",
        req1: ?[]u8 = null,
        req2: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            var i: usize = 0;
            while (i < ctx.requests_to_serve) : (i += 1) {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const raw = try readHttpRequestFromStream(ctx.alloc, ctx.io, conn);
                if (i == 0) ctx.req1 = raw else ctx.req2 = raw;

                const loc = if (i == 0) ctx.loc1 else (ctx.loc2 orelse "");
                if (loc.len > 0) {
                    const resp = try std.fmt.allocPrint(
                        ctx.alloc,
                        "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        .{loc},
                    );
                    defer ctx.alloc.free(resp);
                    try writeAllStream(ctx.io, conn, resp);
                } else {
                    const resp = try std.fmt.allocPrint(
                        ctx.alloc,
                        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ ctx.body.len, ctx.body },
                    );
                    defer ctx.alloc.free(resp);
                    try writeAllStream(ctx.io, conn, resp);
                }
            }
        }
    };

    const loc_to_b = try std.fmt.allocPrint(alloc, "HTTP://127.0.0.1:{d}/hop2", .{port_b});
    defer alloc.free(loc_to_b);
    const loc_to_c = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/final", .{port_c});
    defer alloc.free(loc_to_c);

    var ctx_a = HopSrv{ .srv = &srv_a, .io = io, .alloc = alloc, .requests_to_serve = 2, .loc1 = "/to-b", .loc2 = loc_to_b };
    var ctx_b = HopSrv{ .srv = &srv_b, .io = io, .alloc = alloc, .requests_to_serve = 1, .loc1 = loc_to_c };
    var ctx_c = HopSrv{ .srv = &srv_c, .io = io, .alloc = alloc, .requests_to_serve = 1, .loc1 = "", .body = "redirected-ok" };

    var fut_a = try io.concurrent(HopSrv.run, .{&ctx_a});
    var fut_b = try io.concurrent(HopSrv.run, .{&ctx_b});
    var fut_c = try io.concurrent(HopSrv.run, .{&ctx_c});

    const start_url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/same", .{port_a});
    defer alloc.free(start_url);

    const t = Transport.init(alloc, io, null);
    const hdrs = [_]RawHeader{
        .{ .name = "Authorization", .value = "Bearer secret-tok" },
        .{ .name = "Cookie", .value = "sid=secret-cookie" },
        .{ .name = "x-api-key", .value = "sk-ant-secret" },
        .{ .name = "api-key", .value = "azure-secret" },
        .{ .name = "Proxy-Authorization", .value = "Basic c2VjcmV0" },
        .{ .name = "Host", .value = "custom-origin.example" },
        .{ .name = "X-Trace", .value = "keep-me-123" },
    };

    var resp = try t.request(.GET, start_url, .{ .headers = &hdrs });
    defer resp.deinit(alloc);

    try fut_a.await(io);
    try fut_b.await(io);
    try fut_c.await(io);
    defer if (ctx_a.req1) |b| alloc.free(b);
    defer if (ctx_a.req2) |b| alloc.free(b);
    defer if (ctx_b.req1) |b| alloc.free(b);
    defer if (ctx_c.req1) |b| alloc.free(b);

    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings("redirected-ok", resp.body);

    // Same-origin hop on A preserves credentials and X-Trace.
    try std.testing.expect(core.errors.containsIgnoreCase(ctx_a.req2.?, "authorization: bearer secret-tok"));
    try std.testing.expect(core.errors.containsIgnoreCase(ctx_a.req2.?, "x-api-key: sk-ant-secret"));
    try std.testing.expect(core.errors.containsIgnoreCase(ctx_a.req2.?, "x-trace: keep-me-123"));

    // Cross-origin hops (B and C) strip ALL sensitive headers + explicit Host, and preserve X-Trace with no aliasing corruption.
    for ([_][]const u8{ ctx_b.req1.?, ctx_c.req1.? }) |req_raw| {
        try std.testing.expect(!core.errors.containsIgnoreCase(req_raw, "secret-tok"));
        try std.testing.expect(!core.errors.containsIgnoreCase(req_raw, "secret-cookie"));
        try std.testing.expect(!core.errors.containsIgnoreCase(req_raw, "sk-ant-secret"));
        try std.testing.expect(!core.errors.containsIgnoreCase(req_raw, "azure-secret"));
        try std.testing.expect(!core.errors.containsIgnoreCase(req_raw, "proxy-authorization"));
        try std.testing.expect(!core.errors.containsIgnoreCase(req_raw, "custom-origin.example"));
        try std.testing.expect(core.errors.containsIgnoreCase(req_raw, "x-trace: keep-me-123"));
    }
}

test "Chunked trailer EOF returns HttpChunkTruncated without pooling, conflicting CL fails, 102/103 skipped, and per-chunk idle timeout resets" {
    if (comptime !build_options.enable_net) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. Conflicting duplicate Content-Length is rejected.
    {
        const bad_cl = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 10\r\n\r\n";
        try std.testing.expectError(error.InvalidContentLength, parseHttpHead(alloc, bad_cl, false));
        // Identical duplicate Content-Length is allowed.
        var ok_cl = try parseHttpHead(alloc, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n", false);
        defer ok_cl.deinit(alloc);
        try std.testing.expectEqual(@as(?u64, 5), ok_cl.content_length);
    }

    // 2. AF_UNIX server tests: chunked trailer EOF, 102+103 interim responses, bodiless POST Content-Length: 0, and streaming idle-timeout reset.
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-http-chunk-eof-{s}.sock", .{&hex});
    defer alloc.free(sock_path);
    Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

    const ua = try Io.net.UnixAddress.init(sock_path);
    var server = try ua.listen(io, .{});
    defer server.deinit(io);

    const Srv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        bodiless_post_req: ?[]u8 = null,

        fn run(ctx: *@This()) !void {
            // Conn 1: chunked body terminated by `0\r\n` then immediate EOF (missing final `\r\n`).
            {
                const c = try ctx.srv.accept(ctx.io);
                defer c.close(ctx.io);
                const req = try readHttpRequestFromStream(ctx.alloc, ctx.io, c);
                ctx.alloc.free(req);
                try writeAllStream(ctx.io, c, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n");
            }
            // Conn 2: 102 Processing + 103 Early Hints + 200 OK on bodiless POST.
            {
                const c = try ctx.srv.accept(ctx.io);
                defer c.close(ctx.io);
                ctx.bodiless_post_req = try readHttpRequestFromStream(ctx.alloc, ctx.io, c);
                try writeAllStream(
                    ctx.io,
                    c,
                    "HTTP/1.1 102 Processing\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </a.js>\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
                );
            }
            // Conn 3: 4 SSE chunks spaced 45ms apart (total ~135ms > 80ms per-chunk timeout).
            {
                const c = try ctx.srv.accept(ctx.io);
                defer c.close(ctx.io);
                const req = try readHttpRequestFromStream(ctx.alloc, ctx.io, c);
                ctx.alloc.free(req);
                try writeAllStream(ctx.io, c, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n");
                for (0..4) |_| {
                    ctx.io.sleep(.fromMilliseconds(45), .awake) catch {};
                    try writeAllStream(ctx.io, c, "6\r\ndata:x\r\n");
                }
                try writeAllStream(ctx.io, c, "0\r\n\r\n");
            }
        }
    };

    var sctx = Srv{ .srv = &server, .io = io, .alloc = alloc };
    var fut = try io.concurrent(Srv.run, .{&sctx});

    var st = SessionTransport.init(alloc, io, null);
    defer st.deinit();

    const url = try std.fmt.allocPrint(alloc, "unix://{s}:/test", .{sock_path});
    defer alloc.free(url);

    // 2a. Chunked trailer EOF must return error.HttpChunkTruncated and NOT pool the dead socket.
    try std.testing.expectError(error.HttpChunkTruncated, st.request(.GET, url, .{}));
    try std.testing.expect(st.unix_pool.stream == null);

    // 2b. Bodiless POST gets Content-Length: 0 and skips 102/103 interim responses cleanly.
    var r2 = try st.request(.POST, url, .{ .body = null });
    defer r2.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r2.status);
    try std.testing.expectEqualStrings("ok", r2.body);

    // 2c. Per-chunk idle timeout resets on every streamed chunk (total 180ms > 90ms idle timeout succeeds).
    var col = TestChunkCollector{ .allocator = alloc };
    defer col.deinit();
    var r3 = try st.request(.POST, url, .{
        .body = "{}",
        .expect_stream = true,
        .on_chunk = col.callback(),
        .socket_timeout_ms = 110,
    });
    defer r3.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), r3.status);
    try std.testing.expectEqualStrings("data:xdata:xdata:xdata:x", col.all.items);

    try fut.await(io);
    defer if (sctx.bodiless_post_req) |b| alloc.free(b);
    try std.testing.expect(core.errors.containsIgnoreCase(sctx.bodiless_post_req.?, "content-length: 0"));
}

test "SharedSessionTransport safely pools keep-alive connections across sequential and concurrent callers" {
    if (comptime !build_options.enable_net) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var accept_count = std.atomic.Value(usize).init(0);
    var total_reqs = std.atomic.Value(usize).init(0);
    const expected_reqs: usize = 6; // 2 sequential + 4 concurrent (2 threads x 2 reqs)

    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        accept_count: *std.atomic.Value(usize),
        total_reqs: *std.atomic.Value(usize),
        stop: std.atomic.Value(bool) = .init(false),

        fn handleConn(conn: Io.net.Stream, c_io: Io, c_alloc: Allocator, total: *std.atomic.Value(usize)) void {
            defer conn.close(c_io);
            var rbuf: [4096]u8 = undefined;
            var sr = conn.reader(c_io, &rbuf);
            const r = &sr.interface;
            while (true) {
                var req_buf: std.ArrayList(u8) = .empty;
                defer req_buf.deinit(c_alloc);
                var hp: std.http.HeadParser = .{};
                while (hp.state != .finished) {
                    const avail = r.peekGreedy(1) catch return;
                    const consumed = hp.feed(avail);
                    req_buf.appendSlice(c_alloc, avail[0..consumed]) catch return;
                    r.toss(consumed);
                }
                var cl: usize = 0;
                var lines = std.mem.splitScalar(u8, req_buf.items, '\n');
                _ = lines.first();
                while (lines.next()) |raw| {
                    const line = std.mem.trimEnd(u8, raw, "\r");
                    if (line.len == 0) break;
                    const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                    const name = std.mem.trim(u8, line[0..colon], " \t");
                    const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                    if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                        cl = std.fmt.parseInt(usize, val, 10) catch 0;
                    }
                }
                var rem = cl;
                while (rem > 0) {
                    const avail = r.peekGreedy(1) catch return;
                    const take = @min(avail.len, rem);
                    r.toss(take);
                    rem -= take;
                }
                _ = total.fetchAdd(1, .acq_rel);
                writeAllStream(
                    c_io,
                    conn,
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Mcp-Session-Id: shared-42\r\n" ++
                        "Content-Length: 2\r\n" ++
                        "Connection: keep-alive\r\n\r\n{}",
                ) catch return;
            }
        }

        fn run(ctx: *@This()) void {
            var threads: [8]?std.Thread = @splat(null);
            var t_count: usize = 0;
            defer for (threads[0..t_count]) |th| if (th) |t| t.join();

            while (!ctx.stop.load(.acquire)) {
                if (comptime is_posix_sockets) {
                    var pfd = [_]std.posix.pollfd{.{ .fd = ctx.srv.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                    const rc = std.posix.poll(&pfd, 25) catch 0;
                    if (rc == 0) continue;
                }
                const conn = ctx.srv.accept(ctx.io) catch break;
                _ = ctx.accept_count.fetchAdd(1, .acq_rel);
                if (t_count < threads.len) {
                    threads[t_count] = std.Thread.spawn(.{}, handleConn, .{ conn, ctx.io, ctx.alloc, ctx.total_reqs }) catch {
                        conn.close(ctx.io);
                        continue;
                    };
                    t_count += 1;
                } else {
                    conn.close(ctx.io);
                }
            }
        }
    };

    var sctx = SrvCtx{
        .srv = &server,
        .io = io,
        .alloc = alloc,
        .accept_count = &accept_count,
        .total_reqs = &total_reqs,
    };
    const srv_th = try std.Thread.spawn(.{}, SrvCtx.run, .{&sctx});

    var shared = SharedSessionTransport.init(alloc, io, null);
    defer {
        shared.deinit();
        sctx.stop.store(true, .release);
        srv_th.join();
    }

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/mcp", .{port});
    defer alloc.free(url);

    // 1. Sequential requests: verify capture_headers default=false vs true, and 1 TCP connection reused!
    {
        var r1 = try shared.requestRaw(.POST, url, .{ .body = "{}" });
        defer r1.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 200), r1.status);
        try std.testing.expectEqual(@as(usize, 0), r1.response_headers.len);
        try std.testing.expect(r1.getHeader("Mcp-Session-Id") == null);

        var r2 = try shared.requestRaw(.POST, url, .{ .body = "{}", .capture_headers = true });
        defer r2.deinit(alloc);
        try std.testing.expectEqual(@as(u16, 200), r2.status);
        try std.testing.expectEqualStrings("shared-42", r2.getHeader("Mcp-Session-Id").?);
        try std.testing.expectEqual(@as(usize, 1), accept_count.load(.acquire));
    }

    // 2. Concurrent requests across 2 worker threads using the same SharedSessionTransport.
    const WorkerCtx = struct {
        shared: *SharedSessionTransport,
        alloc: Allocator,
        url: []const u8,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This()) void {
            for (0..2) |_| {
                var r = w.shared.requestRaw(.POST, w.url, .{
                    .body = "{}",
                    .capture_headers = true,
                    .socket_timeout_ms = 5000,
                }) catch {
                    w.failed.store(true, .release);
                    return;
                };
                defer r.deinit(w.alloc);
                if (r.status != 200) {
                    w.failed.store(true, .release);
                    return;
                }
                const sid = r.getHeader("mcp-session-id") orelse {
                    w.failed.store(true, .release);
                    return;
                };
                if (!std.mem.eql(u8, sid, "shared-42")) {
                    w.failed.store(true, .release);
                    return;
                }
            }
        }
    };

    var wctx = WorkerCtx{ .shared = &shared, .alloc = alloc, .url = url };
    const t1 = try std.Thread.spawn(.{}, WorkerCtx.run, .{&wctx});
    const t2 = try std.Thread.spawn(.{}, WorkerCtx.run, .{&wctx});
    t1.join();
    t2.join();

    try std.testing.expect(!wctx.failed.load(.acquire));
    try std.testing.expectEqual(expected_reqs, total_reqs.load(.acquire));
    // Reused pooled keep-alive sockets (at most 2 connections for 6 requests across 2 concurrent threads).
    try std.testing.expect(accept_count.load(.acquire) <= 2);
}
