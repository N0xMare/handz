const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Header = core.providers.mod.Header;
const NetworkErrorKind = core.harness.NetworkErrorKind;

/// Disables Nagle's algorithm (`TCP_NODELAY = 1`) on connected TCP sockets to avoid
/// Linux's 40 ms Nagle + Delayed-ACK stall on persistent HTTP/1.1 keep-alive writes.
/// Gracefully ignores errors (e.g. `AF_UNIX` or non-TCP sockets).
pub fn setTcpNoDelay(fd: std.posix.fd_t) void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    const one: c_int = 1;
    const opt = std.mem.asBytes(&one);
    _ = std.posix.system.setsockopt(
        fd,
        std.posix.IPPROTO.TCP,
        std.posix.TCP.NODELAY,
        opt.ptr,
        @intCast(opt.len),
    );
}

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

    pub fn deinit(self: *HttpResponse, allocator: Allocator) void {
        if (self.content_type.len > 0) allocator.free(self.content_type);
        if (self.retry_after) |ra| allocator.free(ra);
        if (self.body.len > 0) allocator.free(self.body);
        self.content_type = &.{};
        self.retry_after = null;
        self.body = &.{};
    }
};

pub const ChunkCallback = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, chunk: []const u8) anyerror!void,

    pub fn emit(self: ChunkCallback, chunk: []const u8) anyerror!void {
        try self.func(self.ctx, chunk);
    }
};

const RawHeader = struct {
    name: []const u8,
    value: []const u8,
};

pub const UnixTarget = struct {
    socket_path: []u8,
    request_path: []u8,

    pub fn deinit(self: *UnixTarget, allocator: Allocator) void {
        allocator.free(self.socket_path);
        allocator.free(self.request_path);
    }
};

/// Returns true when the response should be delivered incrementally via `on_chunk`.
/// Matches FreeHand (`providers.py:625`):
/// `status == 200 and on_chunk != null and ("event-stream" in ctype or (expect_stream and "json" not in ctype))`.
pub fn shouldStream(status: u16, content_type: []const u8, expect_stream: bool, has_callback: bool) bool {
    if (status != 200 or !has_callback) return false;
    if (core.errors.containsIgnoreCase(content_type, "event-stream")) return true;
    return expect_stream and !core.errors.containsIgnoreCase(content_type, "json");
}

pub fn isLoopbackHost(host: []const u8) bool {
    var h = std.mem.trim(u8, host, " \t");
    if (h.len >= 2 and h[0] == '[' and h[h.len - 1] == ']') {
        h = h[1 .. h.len - 1];
    }
    h = std.mem.trimEnd(u8, h, ".");
    if (std.ascii.eqlIgnoreCase(h, "localhost") or std.mem.eql(u8, h, "::1")) return true;
    // RFC 1122 127.0.0.0/8 IPv4 loopback block
    if (std.mem.startsWith(u8, h, "127.")) {
        var octets: usize = 0;
        var it = std.mem.splitScalar(u8, h, '.');
        while (it.next()) |part| {
            if (part.len == 0 or part.len > 3) return false;
            _ = std.fmt.parseInt(u8, part, 10) catch return false;
            octets += 1;
        }
        return octets == 4;
    }
    return false;
}

fn shouldBypassProxy(host: []const u8, environ_map: *const std.process.Environ.Map) bool {
    if (isLoopbackHost(host)) return true;

    const no_proxy_upper = environ_map.get("NO_PROXY") orelse "";
    const no_proxy = if (no_proxy_upper.len > 0) no_proxy_upper else (environ_map.get("no_proxy") orelse "");
    if (no_proxy.len == 0) return false;

    var clean_host = std.mem.trim(u8, host, " \t");
    if (clean_host.len >= 2 and clean_host[0] == '[' and clean_host[clean_host.len - 1] == ']') {
        clean_host = clean_host[1 .. clean_host.len - 1];
    }
    clean_host = std.mem.trimEnd(u8, clean_host, ".");

    var it = std.mem.splitScalar(u8, no_proxy, ',');
    while (it.next()) |raw_entry| {
        var entry = std.mem.trim(u8, raw_entry, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (entry[0] == '[') {
            if (std.mem.indexOfScalar(u8, entry, ']')) |close_b| {
                entry = entry[1..close_b];
            }
        } else if (std.mem.indexOfScalar(u8, entry, ':')) |colon| {
            // Strip optional :port unless it looks like an unbracketed IPv6 address.
            if (std.mem.lastIndexOfScalar(u8, entry, ':') == colon) {
                entry = entry[0..colon];
            }
        }
        const trimmed = std.mem.trim(u8, entry, ".");
        if (trimmed.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(clean_host, trimmed)) return true;
        if (clean_host.len > trimmed.len and
            std.ascii.endsWithIgnoreCase(clean_host, trimmed) and
            clean_host[clean_host.len - trimmed.len - 1] == '.')
        {
            return true;
        }
    }
    return false;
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
        if (c == ':' or c == '\r' or c == '\n') return false;
    }
    return true;
}

fn isValidHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n') return false;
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
        const api_prefixes = [_][]const u8{ "/v1/", "/api/", "/responses", "/messages", "/chat/", "/health" };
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
        var raw_headers: std.ArrayList(RawHeader) = .empty;
        defer raw_headers.deinit(self.allocator);
        try raw_headers.ensureTotalCapacity(self.allocator, headers.len);
        for (headers) |h| {
            try raw_headers.append(self.allocator, .{ .name = h.name, .value = h.value });
        }
        return self.requestRaw(.POST, url, raw_headers.items, body, expect_stream, guard, on_chunk, max_body_bytes);
    }

    pub fn get(
        self: Transport,
        url: []const u8,
        headers: []const Header,
        guard: ?*SocketGuard,
    ) !HttpResponse {
        var raw_headers: std.ArrayList(RawHeader) = .empty;
        defer raw_headers.deinit(self.allocator);
        try raw_headers.ensureTotalCapacity(self.allocator, headers.len);
        for (headers) |h| {
            try raw_headers.append(self.allocator, .{ .name = h.name, .value = h.value });
        }
        return self.requestRaw(.GET, url, raw_headers.items, null, false, guard, null, DEFAULT_MAX_BODY_BYTES);
    }

    pub fn postForm(
        self: Transport,
        url: []const u8,
        form_body: []const u8,
        extra_headers: []const Header,
        guard: ?*SocketGuard,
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
        return self.requestRaw(.POST, url, raw_headers.items, form_body, false, guard, null, DEFAULT_MAX_BODY_BYTES);
    }

    fn requestRaw(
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
        if (comptime !build_options.enable_net) return error.NetworkDisabled;
        if (guard) |g| {
            if (g.isAborted()) return error.Cancelled;
        }
        if (isUnixScheme(url)) {
            return requestUnix(self.allocator, self.io, method, url, headers, body_opt, expect_stream, guard, on_chunk, max_body_bytes);
        }
        if (startsWithIgnoreCase(url, "https://")) {
            if (comptime !build_options.enable_tls) return error.TlsDisabled;
            return self.requestHttp(method, url, headers, body_opt, expect_stream, guard, on_chunk, max_body_bytes);
        }
        if (startsWithIgnoreCase(url, "http://")) {
            if (comptime build_options.enable_tls) {
                return self.requestHttp(method, url, headers, body_opt, expect_stream, guard, on_chunk, max_body_bytes);
            } else {
                return requestPlainHttp(
                    self.allocator,
                    self.io,
                    self.environ_map,
                    null,
                    method,
                    url,
                    headers,
                    body_opt,
                    expect_stream,
                    false,
                    guard,
                    on_chunk,
                    max_body_bytes,
                );
            }
        }
        return error.UnsupportedUriScheme;
    }

    fn requestHttp(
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
        if (comptime !build_options.enable_tls) return error.TlsDisabled;
        const uri = try parseHttpUri(url);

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
            if (!shouldBypassProxy(host_slice, em)) {
                client.initDefaultProxies(proxy_arena.allocator(), em) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {},
                };
            }
        }

        var prep = try prepareHttpHeaders(self.allocator, headers, expect_stream);
        defer prep.deinit(self.allocator);

        return executeHttpAttempt(
            self.allocator,
            self.io,
            &client,
            method,
            uri,
            &prep,
            body_opt,
            expect_stream,
            false,
            guard,
            on_chunk,
            max_body_bytes,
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

/// Session-scoped persistent HTTP/1.1 keep-alive transport (single-threaded per session).
/// Reuses warm TCP/TLS sockets and cached CA bundles across turns, bypasses proxies
/// cleanly for loopback/`NO_PROXY` hosts, and transparently recovers once if the
/// server closes an idle pooled socket before response headers arrive.
/// Note: callers own one `SessionTransport` per runner thread; concurrent cancellation
/// occurs exclusively through `SocketGuard.abort()`.
pub const SessionTransport = struct {
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map = null,
    direct_client: if (build_options.enable_tls) std.http.Client else void = if (build_options.enable_tls) undefined else {},
    proxied_client: if (build_options.enable_tls) std.http.Client else void = if (build_options.enable_tls) undefined else {},
    proxy_arena: if (build_options.enable_tls) std.heap.ArenaAllocator else void = if (build_options.enable_tls) undefined else {},
    proxies_initialized: bool = false,
    has_proxies: bool = false,
    plain_pool: if (build_options.enable_tls) void else PlainConnPool = if (build_options.enable_tls) {} else .{},

    pub fn init(allocator: Allocator, io: Io, environ_map: ?*const std.process.Environ.Map) SessionTransport {
        if (comptime build_options.enable_tls) {
            return .{
                .allocator = allocator,
                .io = io,
                .environ_map = environ_map,
                .direct_client = .{ .allocator = allocator, .io = io },
                .proxied_client = .{ .allocator = allocator, .io = io },
                .proxy_arena = std.heap.ArenaAllocator.init(allocator),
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
            self.proxied_client.deinit();
            self.proxy_arena.deinit();
        } else {
            self.plain_pool.close(self.io);
        }
    }

    pub fn resetConnections(self: *SessionTransport) void {
        if (comptime build_options.enable_tls) {
            closeIdleConnections(&self.direct_client);
            closeIdleConnections(&self.proxied_client);
        } else {
            self.plain_pool.close(self.io);
        }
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
        return self.postCapped(url, headers, body, expect_stream, guard, on_chunk, DEFAULT_MAX_BODY_BYTES);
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
        var raw_headers: std.ArrayList(RawHeader) = .empty;
        defer raw_headers.deinit(self.allocator);
        try raw_headers.ensureTotalCapacity(self.allocator, headers.len);
        for (headers) |h| {
            try raw_headers.append(self.allocator, .{ .name = h.name, .value = h.value });
        }
        return self.requestRaw(.POST, url, raw_headers.items, body, expect_stream, guard, on_chunk, max_body_bytes);
    }

    fn requestRaw(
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
        if (comptime !build_options.enable_net) return error.NetworkDisabled;
        if (guard) |g| {
            if (g.isAborted()) return error.Cancelled;
        }
        if (isUnixScheme(url)) {
            return requestUnix(self.allocator, self.io, method, url, headers, body_opt, expect_stream, guard, on_chunk, max_body_bytes);
        }
        if (startsWithIgnoreCase(url, "https://")) {
            if (comptime !build_options.enable_tls) return error.TlsDisabled;
            return self.requestHttp(method, url, headers, body_opt, expect_stream, guard, on_chunk, max_body_bytes);
        }
        if (startsWithIgnoreCase(url, "http://")) {
            if (comptime build_options.enable_tls) {
                return self.requestHttp(method, url, headers, body_opt, expect_stream, guard, on_chunk, max_body_bytes);
            } else {
                return requestPlainHttp(
                    self.allocator,
                    self.io,
                    self.environ_map,
                    &self.plain_pool,
                    method,
                    url,
                    headers,
                    body_opt,
                    expect_stream,
                    true,
                    guard,
                    on_chunk,
                    max_body_bytes,
                );
            }
        }
        return error.UnsupportedUriScheme;
    }

    fn selectClient(self: *SessionTransport, uri: std.Uri) !*std.http.Client {
        if (comptime !build_options.enable_tls) unreachable;
        const em = self.environ_map orelse return &self.direct_client;
        var host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const host_slice: []const u8 = if (uri.host) |h| (h.toRaw(&host_buf) catch "") else "";
        if (shouldBypassProxy(host_slice, em)) {
            return &self.direct_client;
        }
        if (!self.proxies_initialized) {
            self.proxied_client.initDefaultProxies(self.proxy_arena.allocator(), em) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
            self.has_proxies = (self.proxied_client.http_proxy != null or self.proxied_client.https_proxy != null);
            self.proxies_initialized = true;
        }
        return if (self.has_proxies) &self.proxied_client else &self.direct_client;
    }

    fn requestHttp(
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
        if (comptime !build_options.enable_tls) return error.TlsDisabled;
        const uri = try parseHttpUri(url);
        const client = try self.selectClient(uri);

        var prep = try prepareHttpHeaders(self.allocator, headers, expect_stream);
        defer prep.deinit(self.allocator);

        var retry_stale = false;
        return executeHttpAttempt(
            self.allocator,
            self.io,
            client,
            method,
            uri,
            &prep,
            body_opt,
            expect_stream,
            true,
            guard,
            on_chunk,
            max_body_bytes,
            &retry_stale,
        ) catch |err| {
            if (retry_stale and (guard == null or !guard.?.isAborted())) {
                // Drop remaining idle sockets on this client so the single retry uses a fresh connection.
                closeIdleConnections(client);
                return executeHttpAttempt(
                    self.allocator,
                    self.io,
                    client,
                    method,
                    uri,
                    &prep,
                    body_opt,
                    expect_stream,
                    true,
                    guard,
                    on_chunk,
                    max_body_bytes,
                    null,
                );
            }
            return err;
        };
    }
};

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

    fn deinit(self: *ResponseMeta, allocator: Allocator) void {
        if (self.content_type.len > 0) allocator.free(self.content_type);
        if (self.retry_after) |ra| allocator.free(ra);
        self.content_type = &.{};
        self.retry_after = null;
    }
};

fn isRateLimitResetHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-requests-minute") or
        std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-tokens-minute") or
        std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-requests") or
        std.ascii.eqlIgnoreCase(name, "x-ratelimit-reset-tokens");
}

/// Copy head strings BEFORE calling `readerDecompressing()`, which invalidates `response.head` strings.
fn extractResponseMeta(allocator: Allocator, head: *const std.http.Client.Response.Head) !ResponseMeta {
    var content_type: []u8 = &.{};
    errdefer if (content_type.len > 0) allocator.free(content_type);
    if (head.content_type) |ct| {
        const trimmed = std.mem.trim(u8, ct, " \t");
        if (trimmed.len > 0) content_type = try allocator.dupe(u8, trimmed);
    }

    var retry_after: ?[]u8 = null;
    errdefer if (retry_after) |ra| allocator.free(ra);
    var rl_reset: ?[]u8 = null;
    errdefer if (rl_reset) |rr| allocator.free(rr);
    var rl_reset_secs: f64 = -1.0;

    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            const trimmed = std.mem.trim(u8, h.value, " \t");
            if (trimmed.len > 0) {
                if (retry_after) |old| allocator.free(old);
                retry_after = try allocator.dupe(u8, trimmed);
            }
        } else if (isRateLimitResetHeader(h.name)) {
            const trimmed = std.mem.trim(u8, h.value, " \t");
            if (std.fmt.parseFloat(f64, trimmed)) |secs| {
                if (std.math.isFinite(secs) and secs >= 0.0 and secs > rl_reset_secs) {
                    if (rl_reset) |old| allocator.free(old);
                    rl_reset = try allocator.dupe(u8, trimmed);
                    rl_reset_secs = secs;
                }
            } else |_| {}
        }
    }

    if (retry_after == null and rl_reset != null) {
        retry_after = rl_reset;
        rl_reset = null;
    } else if (rl_reset) |rr| {
        allocator.free(rr);
    }

    return .{
        .status = @backingInt(head.status),
        .content_encoding = head.content_encoding,
        .content_type = content_type,
        .retry_after = retry_after,
    };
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
) ![]u8 {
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
        if (do_stream) {
            try on_chunk.?.emit(avail);
        } else {
            if (avail.len > max_body_bytes - body_list.items.len) {
                return error.ResponseBodyTooLarge;
            }
            try body_list.appendSlice(allocator, avail);
        }
        body_reader.toss(avail.len);
    }

    return if (do_stream) &.{} else try body_list.toOwnedSlice(allocator);
}

fn isStaleKeepAliveError(err: anyerror) bool {
    return switch (err) {
        error.ConnectionResetByPeer,
        error.BrokenPipe,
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
    body_opt: ?[]const u8,
    expect_stream: bool,
    keep_alive: bool,
    guard: ?*SocketGuard,
    on_chunk: ?ChunkCallback,
    max_body_bytes: usize,
    stale_retry_out: ?*bool,
) !HttpResponse {
    if (stale_retry_out) |sr| sr.* = false;

    const redirect_behavior: std.http.Client.Request.RedirectBehavior = if (body_opt == null and method == .GET)
        .init(3)
    else
        .unhandled;

    const free_before = if (keep_alive) poolFreeLen(client) else 0;
    var req = client.request(method, uri, .{
        .redirect_behavior = redirect_behavior,
        .headers = prep.req_headers,
        .extra_headers = prep.extra_headers.items,
        .keep_alive = keep_alive,
    }) catch |err| {
        if (guard) |g| if (g.isAborted()) return error.Cancelled;
        return err;
    };
    const reused_conn = keep_alive and poolFreeLen(client) < free_before;
    const initial_conn = req.connection;

    // Default to closing the socket on ANY error, abort, or unconsumed stream so
    // `req.deinit()` never blocks draining unread bytes and never poisons the pool.
    var keep_connection = false;
    defer {
        if (!keep_connection) {
            if (req.connection) |conn| conn.closing = true;
        }
        req.deinit();
    }
    defer if (guard) |g| g.clear(io);

    if (req.connection) |conn| {
        if (!reused_conn) {
            setTcpNoDelay(conn.stream_reader.stream.socket.handle);
        }
        if (guard) |g| {
            try g.track(io, conn.stream_reader.stream.socket.handle);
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

    var redirect_buf_storage: [8192]u8 = undefined;
    const redirect_buf: []u8 = if (redirect_behavior == .unhandled) &.{} else &redirect_buf_storage;

    var response = req.receiveHead(redirect_buf) catch |err| {
        if (guard) |g| if (g.isAborted()) return error.Cancelled;
        const mapped = mapReceiveHeadError(&req, err);
        if (reused_conn and !response_started and req.connection == initial_conn and isStaleKeepAliveError(mapped)) {
            if (stale_retry_out) |sr| sr.* = true;
        }
        return mapped;
    };
    response_started = true;

    // Re-track connection fd (and ensure TCP_NODELAY) if GET followed a redirect to a new socket.
    if (req.connection) |conn| {
        const new_handle = conn.stream_reader.stream.socket.handle;
        if (req.connection != initial_conn) {
            setTcpNoDelay(new_handle);
        }
        if (guard) |g| {
            if (@as(i32, @intCast(new_handle)) != g.fd.load(.seq_cst)) {
                try g.track(io, new_handle);
            }
        }
    }

    var meta = try extractResponseMeta(allocator, &response.head);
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
        };
    }

    const do_stream = shouldStream(meta.status, meta.content_type, expect_stream, on_chunk != null);
    const body = try readOrStreamResponseBody(
        allocator,
        &req,
        &response,
        meta.content_encoding,
        do_stream,
        guard,
        on_chunk,
        max_body_bytes,
    );
    errdefer if (body.len > 0) allocator.free(body);

    // Clear fd tracking BEFORE checking `isAborted()` so no late concurrent `abort()` can
    // call `shutdown()` on a socket we are about to return to the keep-alive pool.
    if (guard) |g| {
        g.clear(io);
        if (g.isAborted()) return error.Cancelled;
    }
    if (keep_alive and req.reader.state == .ready) {
        keep_connection = true;
    }

    return .{
        .status = meta.status,
        .content_type = meta.content_type,
        .retry_after = meta.retry_after,
        .body = body,
        .streamed = do_stream,
        .response_started = true,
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
    headers: []const RawHeader,
    body_opt: ?[]const u8,
    expect_stream: bool,
    keep_alive: bool,
    guard: ?*SocketGuard,
    on_chunk: ?ChunkCallback,
    max_body_bytes: usize,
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
    if (environ_map) |em| {
        if (!shouldBypassProxy(raw_host, em)) {
            const p_raw = em.get("http_proxy") orelse em.get("HTTP_PROXY") orelse "";
            const p_trimmed = std.mem.trim(u8, p_raw, " \t");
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

    const req_target = if (via_proxy)
        try allocator.dupe(u8, url)
    else if (query_part) |q|
        try std.fmt.allocPrint(allocator, "{s}?{s}", .{ path_part, q })
    else
        try allocator.dupe(u8, path_part);
    defer allocator.free(req_target);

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
        headers,
        body_opt,
        expect_stream,
        keep_alive,
        guard,
        on_chunk,
        max_body_bytes,
        &retry_stale,
    ) catch |err| {
        if (retry_stale and (guard == null or !guard.?.isAborted())) {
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
                headers,
                body_opt,
                expect_stream,
                keep_alive,
                guard,
                on_chunk,
                max_body_bytes,
                null,
            );
        }
        return err;
    };
}

fn connectTcpPlain(io: Io, host: []const u8, port: u16) !Io.net.Stream {
    const clean = if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']')
        host[1 .. host.len - 1]
    else
        host;
    const stream = if (Io.net.IpAddress.resolve(io, clean, port)) |ip_addr|
        try ip_addr.connect(io, .{ .mode = .stream, .protocol = .tcp, .timeout = .none })
    else |_| blk: {
        const host_name = Io.net.HostName.init(clean) catch return error.InvalidHostName;
        break :blk try host_name.connect(io, port, .{ .mode = .stream, .protocol = .tcp, .timeout = .none });
    };
    setTcpNoDelay(stream.socket.handle);
    return stream;
}

fn executePlainHttpAttempt(
    allocator: Allocator,
    io: Io,
    pool_opt: ?*PlainConnPool,
    connect_host: []const u8,
    connect_port: u16,
    default_host: []const u8,
    method: std.http.Method,
    req_target: []const u8,
    headers: []const RawHeader,
    body_opt: ?[]const u8,
    expect_stream: bool,
    keep_alive: bool,
    guard: ?*SocketGuard,
    on_chunk: ?ChunkCallback,
    max_body_bytes: usize,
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
        break :blk connectTcpPlain(io, connect_host, connect_port) catch |err| {
            if (guard) |g| if (g.isAborted()) return error.Cancelled;
            return err;
        };
    };

    var keep_stream = false;
    defer if (!keep_stream) stream.close(io);
    defer if (guard) |g| g.clear(io);

    if (guard) |g| {
        try g.track(io, stream.socket.handle);
    }

    var write_buf: [4096]u8 = undefined;
    var sw = stream.writer(io, &write_buf);
    const w = &sw.interface;

    writePlainRequest(w, method, req_target, default_host, headers, body_opt, expect_stream, keep_alive) catch |err| {
        if (guard) |g| if (g.isAborted()) return error.Cancelled;
        const mapped = if (err == error.WriteFailed) (sw.err orelse error.WriteFailed) else err;
        if (reused and isStaleKeepAliveError(mapped)) {
            if (stale_retry_out) |sr| sr.* = true;
        }
        return mapped;
    };

    var read_buf: [8192]u8 = undefined;
    var sr = stream.reader(io, &read_buf);
    const r = &sr.interface;

    var head_buf: std.ArrayList(u8) = .empty;
    defer head_buf.deinit(allocator);
    const max_head_len: usize = 64 * 1024;

    const parsed = while (true) {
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

        const p = try parseHttpHead(allocator, head_buf.items);
        if (p.status == 100) {
            if (p.content_type.len > 0) allocator.free(p.content_type);
            if (p.retry_after) |ra| allocator.free(ra);
            continue;
        }
        break p;
    };
    const content_type = parsed.content_type;
    errdefer if (content_type.len > 0) allocator.free(content_type);
    const retry_after = parsed.retry_after;
    errdefer if (retry_after) |ra| allocator.free(ra);

    const status = parsed.status;
    if (method == .HEAD or status == 204 or status == 304 or (status >= 100 and status < 200)) {
        if (guard) |g| {
            g.clear(io);
            if (g.isAborted()) return error.Cancelled;
        }
        if (keep_alive and !parsed.connection_close and pool_opt != null and (method == .HEAD or status == 204 or status == 304)) {
            pool_opt.?.put(io, connect_host, connect_port, stream);
            keep_stream = true;
        }
        return .{
            .status = status,
            .content_type = content_type,
            .retry_after = retry_after,
            .body = &.{},
            .streamed = false,
            .response_started = true,
        };
    }

    const do_stream = shouldStream(status, content_type, expect_stream, on_chunk != null);
    var body_list: std.ArrayList(u8) = .empty;
    errdefer body_list.deinit(allocator);

    var framing_allows_reuse = false;
    if (parsed.is_chunked) {
        try readChunkedBody(allocator, r, &sr, guard, do_stream, on_chunk, &body_list, max_body_bytes);
        framing_allows_reuse = true;
    } else if (parsed.content_length) |cl| {
        if (!do_stream and cl > max_body_bytes) return error.ResponseBodyTooLarge;
        var remaining: u64 = cl;
        while (remaining > 0) {
            const avail = r.peekGreedy(1) catch |err| {
                if (guard) |g| if (g.isAborted()) return error.Cancelled;
                if (err == error.ReadFailed) return sr.err orelse error.ReadFailed;
                return error.UnexpectedEndOfStream;
            };
            const take_len: usize = @intCast(@min(@as(u64, avail.len), remaining));
            const slice = avail[0..take_len];
            if (do_stream) {
                try on_chunk.?.emit(slice);
            } else {
                if (slice.len > max_body_bytes - body_list.items.len) return error.ResponseBodyTooLarge;
                try body_list.appendSlice(allocator, slice);
            }
            r.toss(take_len);
            remaining -= take_len;
        }
        framing_allows_reuse = true;
    } else {
        while (true) {
            const avail = r.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => {
                    if (guard) |g| if (g.isAborted()) return error.Cancelled;
                    return sr.err orelse error.ReadFailed;
                },
            };
            if (do_stream) {
                try on_chunk.?.emit(avail);
            } else {
                if (avail.len > max_body_bytes - body_list.items.len) return error.ResponseBodyTooLarge;
                try body_list.appendSlice(allocator, avail);
            }
            r.toss(avail.len);
        }
    }

    if (guard) |g| {
        g.clear(io);
        if (g.isAborted()) return error.Cancelled;
    }
    if (keep_alive and framing_allows_reuse and !parsed.connection_close and pool_opt != null) {
        pool_opt.?.put(io, connect_host, connect_port, stream);
        keep_stream = true;
    }

    return .{
        .status = status,
        .content_type = content_type,
        .retry_after = retry_after,
        .body = if (do_stream) &.{} else try body_list.toOwnedSlice(allocator),
        .streamed = do_stream,
        .response_started = true,
    };
}

fn writePlainRequest(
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
        try w.writeAll("User-Agent: handz/0.1.0\r\n");
    }
    if (expect_stream and !has_ae) {
        try w.writeAll("Accept-Encoding: identity\r\n");
    }
    if (body_opt) |body| {
        try w.print("Content-Length: {d}\r\n", .{body.len});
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

fn requestUnix(
    allocator: Allocator,
    io: Io,
    method: std.http.Method,
    url: []const u8,
    headers: []const RawHeader,
    body_opt: ?[]const u8,
    expect_stream: bool,
    guard: ?*SocketGuard,
    on_chunk: ?ChunkCallback,
    max_body_bytes: usize,
) !HttpResponse {
    var target = try parseUnixUrl(allocator, io, url);
    defer target.deinit(allocator);

    const unix_addr = try Io.net.UnixAddress.init(target.socket_path);
    const stream = unix_addr.connect(io) catch |err| {
        if (guard) |g| if (g.isAborted()) return error.Cancelled;
        return err;
    };
    defer stream.close(io);
    defer if (guard) |g| g.clear(io);

    if (guard) |g| {
        try g.track(io, stream.socket.handle);
    }

    // Send HTTP/1.1 request over AF_UNIX stream.
    var write_buf: [4096]u8 = undefined;
    var sw = stream.writer(io, &write_buf);
    const w = &sw.interface;

    writeUnixRequest(w, method, target.request_path, headers, body_opt) catch |err| {
        if (guard) |g| if (g.isAborted()) return error.Cancelled;
        if (err == error.WriteFailed) return sw.err orelse error.WriteFailed;
        return err;
    };

    // Read HTTP/1.1 response head (skipping any 100 Continue interim responses).
    var read_buf: [8192]u8 = undefined;
    var sr = stream.reader(io, &read_buf);
    const r = &sr.interface;

    var head_buf: std.ArrayList(u8) = .empty;
    defer head_buf.deinit(allocator);
    const max_head_len: usize = 64 * 1024;

    const parsed = while (true) {
        head_buf.clearRetainingCapacity();
        var hp: std.http.HeadParser = .{};
        while (hp.state != .finished) {
            const avail = r.peekGreedy(1) catch |err| {
                if (guard) |g| if (g.isAborted()) return error.Cancelled;
                if (err == error.ReadFailed) return sr.err orelse error.ReadFailed;
                if (head_buf.items.len == 0) return error.HttpConnectionClosing;
                return error.HttpRequestTruncated;
            };
            const consumed = hp.feed(avail);
            if (head_buf.items.len + consumed > max_head_len) return error.HttpHeadersOversize;
            try head_buf.appendSlice(allocator, avail[0..consumed]);
            r.toss(consumed);
        }

        const p = try parseHttpHead(allocator, head_buf.items);
        if (p.status == 100) {
            if (p.content_type.len > 0) allocator.free(p.content_type);
            if (p.retry_after) |ra| allocator.free(ra);
            continue;
        }
        break p;
    };
    const content_type = parsed.content_type;
    errdefer if (content_type.len > 0) allocator.free(content_type);
    const retry_after = parsed.retry_after;
    errdefer if (retry_after) |ra| allocator.free(ra);

    const status = parsed.status;
    if (method == .HEAD or status == 204 or status == 304 or (status >= 100 and status < 200)) {
        if (guard) |g| if (g.isAborted()) return error.Cancelled;
        return .{
            .status = status,
            .content_type = content_type,
            .retry_after = retry_after,
            .body = &.{},
            .streamed = false,
            .response_started = true,
        };
    }

    const do_stream = shouldStream(status, content_type, expect_stream, on_chunk != null);
    var body_list: std.ArrayList(u8) = .empty;
    errdefer body_list.deinit(allocator);

    if (parsed.is_chunked) {
        try readChunkedBody(allocator, r, &sr, guard, do_stream, on_chunk, &body_list, max_body_bytes);
    } else if (parsed.content_length) |cl| {
        if (!do_stream and cl > max_body_bytes) return error.ResponseBodyTooLarge;
        var remaining: u64 = cl;
        while (remaining > 0) {
            const avail = r.peekGreedy(1) catch |err| {
                if (guard) |g| if (g.isAborted()) return error.Cancelled;
                if (err == error.ReadFailed) return sr.err orelse error.ReadFailed;
                return error.UnexpectedEndOfStream;
            };
            const take_len: usize = @intCast(@min(@as(u64, avail.len), remaining));
            const slice = avail[0..take_len];
            if (do_stream) {
                try on_chunk.?.emit(slice);
            } else {
                if (slice.len > max_body_bytes - body_list.items.len) return error.ResponseBodyTooLarge;
                try body_list.appendSlice(allocator, slice);
            }
            r.toss(take_len);
            remaining -= take_len;
        }
    } else {
        while (true) {
            const avail = r.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => {
                    if (guard) |g| if (g.isAborted()) return error.Cancelled;
                    return sr.err orelse error.ReadFailed;
                },
            };
            if (do_stream) {
                try on_chunk.?.emit(avail);
            } else {
                if (avail.len > max_body_bytes - body_list.items.len) return error.ResponseBodyTooLarge;
                try body_list.appendSlice(allocator, avail);
            }
            r.toss(avail.len);
        }
    }

    if (guard) |g| if (g.isAborted()) return error.Cancelled;

    return .{
        .status = status,
        .content_type = content_type,
        .retry_after = retry_after,
        .body = if (do_stream) &.{} else try body_list.toOwnedSlice(allocator),
        .streamed = do_stream,
        .response_started = true,
    };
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
        .tls => if (conn.stream_reader.err != null)
            (conn.getReadError() orelse error.ReadFailed)
        else
            error.ReadFailed,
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

fn writeUnixRequest(
    w: *Io.Writer,
    method: std.http.Method,
    req_path: []const u8,
    headers: []const RawHeader,
    body_opt: ?[]const u8,
) Io.Writer.Error!void {
    try w.print("{s} {s} HTTP/1.1\r\n", .{ @tagName(method), req_path });

    var has_host = false;
    var has_ua = false;
    for (headers) |h| {
        if (!isValidHeaderName(h.name) or !isValidHeaderValue(h.value)) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "host")) has_host = true;
        if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) has_ua = true;
    }

    if (!has_host) {
        try w.writeAll("Host: localhost\r\n");
    }
    if (!has_ua) {
        try w.writeAll("User-Agent: handz/0.1.0\r\n");
    }
    if (body_opt) |body| {
        try w.print("Content-Length: {d}\r\n", .{body.len});
    }
    try w.writeAll("Connection: close\r\n");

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

const ParsedHead = struct {
    status: u16,
    content_type: []u8,
    retry_after: ?[]u8,
    content_length: ?u64,
    is_chunked: bool,
    connection_close: bool = false,
};

fn parseHttpHead(allocator: Allocator, head_bytes: []const u8) !ParsedHead {
    var content_type: []u8 = &.{};
    errdefer if (content_type.len > 0) allocator.free(content_type);
    var retry_after: ?[]u8 = null;
    errdefer if (retry_after) |ra| allocator.free(ra);
    var rl_reset: ?[]u8 = null;
    errdefer if (rl_reset) |rr| allocator.free(rr);
    var rl_reset_secs: f64 = -1.0;

    var lines = std.mem.splitScalar(u8, head_bytes, '\n');
    const raw_status_line = lines.first();
    const status_line = std.mem.trimEnd(u8, raw_status_line, "\r");
    if (!startsWithIgnoreCase(status_line, "HTTP/")) return error.HttpHeadersInvalid;

    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.HttpHeadersInvalid;
    const after_sp = std.mem.trimStart(u8, status_line[sp1 + 1 ..], " ");
    if (after_sp.len < 3) return error.HttpHeadersInvalid;
    const status = std.fmt.parseInt(u16, after_sp[0..3], 10) catch return error.HttpHeadersInvalid;
    if (status < 100 or status > 999) return error.HttpHeadersInvalid;

    var content_length: ?u64 = null;
    var is_chunked = false;
    var connection_close = false;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (name.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            if (content_type.len > 0) allocator.free(content_type);
            content_type = if (value.len > 0) try allocator.dupe(u8, value) else &.{};
        } else if (std.ascii.eqlIgnoreCase(name, "retry-after")) {
            if (value.len > 0) {
                if (retry_after) |old| allocator.free(old);
                retry_after = try allocator.dupe(u8, value);
            }
        } else if (isRateLimitResetHeader(name)) {
            if (std.fmt.parseFloat(f64, value)) |secs| {
                if (std.math.isFinite(secs) and secs >= 0.0 and secs > rl_reset_secs) {
                    if (rl_reset) |old| allocator.free(old);
                    rl_reset = try allocator.dupe(u8, value);
                    rl_reset_secs = secs;
                }
            } else |_| {}
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (core.errors.containsIgnoreCase(value, "chunked")) {
                is_chunked = true;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const parsed_cl = std.fmt.parseInt(u64, value, 10) catch return error.InvalidContentLength;
            content_length = parsed_cl;
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (core.errors.containsIgnoreCase(value, "close")) {
                connection_close = true;
            }
        }
    }

    if (retry_after == null and rl_reset != null) {
        retry_after = rl_reset;
        rl_reset = null;
    } else if (rl_reset) |rr| {
        allocator.free(rr);
    }

    return .{
        .status = status,
        .content_type = content_type,
        .retry_after = retry_after,
        .content_length = content_length,
        .is_chunked = is_chunked,
        .connection_close = connection_close,
    };
}

fn readLineUnix(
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

fn readChunkedBody(
    allocator: Allocator,
    r: *Io.Reader,
    sr: *Io.net.Stream.Reader,
    guard: ?*SocketGuard,
    do_stream: bool,
    on_chunk: ?ChunkCallback,
    body_list: *std.ArrayList(u8),
    max_body_bytes: usize,
) !void {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

    while (true) {
        const got_line = try readLineUnix(allocator, r, sr, guard, &line_buf);
        if (!got_line) return error.HttpChunkTruncated;

        // Strip optional chunk extensions (`;ext=val`) and whitespace.
        const raw_size = if (std.mem.indexOfScalar(u8, line_buf.items, ';')) |semi|
            line_buf.items[0..semi]
        else
            line_buf.items;
        const size_str = std.mem.trim(u8, raw_size, " \t");
        if (size_str.len == 0) return error.HttpChunkInvalid;

        const chunk_size = std.fmt.parseInt(u64, size_str, 16) catch return error.HttpChunkInvalid;
        if (chunk_size == 0) {
            // Drain optional trailer headers up to terminating empty line.
            while (true) {
                const got_trailer = try readLineUnix(allocator, r, sr, guard, &line_buf);
                if (!got_trailer or line_buf.items.len == 0) break;
            }
            return;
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
            const take_len: usize = @intCast(@min(@as(u64, avail.len), remaining));
            const slice = avail[0..take_len];
            if (do_stream) {
                try on_chunk.?.emit(slice);
            } else {
                if (slice.len > max_body_bytes - body_list.items.len) return error.ResponseBodyTooLarge;
                try body_list.appendSlice(allocator, slice);
            }
            r.toss(take_len);
            remaining -= take_len;
        }

        // Consume CRLF (or LF) after chunk data.
        const crlf_line = try readLineUnix(allocator, r, sr, guard, &line_buf);
        if (!crlf_line or line_buf.items.len != 0) return error.HttpChunkInvalid;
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
        "x-ratelimit-reset-tokens-minute: 12.5\r\n" ++
        "x-ratelimit-reset-requests-minute: 48.2\r\n" ++
        "Content-Length: 2\r\n\r\n";
    const h1 = try parseHttpHead(alloc, raw1);
    defer {
        if (h1.content_type.len > 0) alloc.free(h1.content_type);
        if (h1.retry_after) |ra| alloc.free(ra);
    }
    try std.testing.expectEqual(@as(u16, 429), h1.status);
    try std.testing.expectEqualStrings("48.2", h1.retry_after.?);

    // 2. Explicit Retry-After takes precedence over x-ratelimit-reset-*
    const raw2 =
        "HTTP/1.1 429 Too Many Requests\r\n" ++
        "x-ratelimit-reset-requests-minute: 60\r\n" ++
        "Retry-After: 9\r\n" ++
        "Content-Length: 2\r\n\r\n";
    const h2 = try parseHttpHead(alloc, raw2);
    defer {
        if (h2.content_type.len > 0) alloc.free(h2.content_type);
        if (h2.retry_after) |ra| alloc.free(ra);
    }
    try std.testing.expectEqualStrings("9", h2.retry_after.?);
}
