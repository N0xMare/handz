const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const native = @import("native");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const store = native.store;

pub const Header = std.http.Header;

pub const DEFAULT_MAX_HEADER_BYTES: usize = 64 * 1024;
pub const DEFAULT_MAX_BODY_BYTES: usize = 16 * 1024 * 1024;
pub const DEFAULT_MAX_HEADERS: usize = 128;
const MAX_CHUNK_LINE_BYTES: usize = 8 * 1024;
pub const MAX_CHUNK_TRAILER_BYTES: usize = 16 * 1024;

pub const ReadLimits = struct {
    max_header_bytes: usize = DEFAULT_MAX_HEADER_BYTES,
    max_body_bytes: usize = DEFAULT_MAX_BODY_BYTES,
    max_headers: usize = DEFAULT_MAX_HEADERS,
};

pub const TargetParts = struct {
    path: []const u8,
    query: []const u8,
    fragment: []const u8,
};

pub const ParseError = error{
    BadRequest,
    InvalidRequestLine,
    InvalidHeader,
    HeadersTooLarge,
    TooManyHeaders,
    PayloadTooLarge,
    InvalidContentLength,
    InvalidChunkedEncoding,
    UnexpectedEof,
    ReadFailed,
    OutOfMemory,
};

pub const ReadBodyError = error{
    ExpectationFailed,
    PayloadTooLarge,
    WriteFailed,
    ReadFailed,
    OutOfMemory,
};

pub const ParsedRequestHead = struct {
    method: std.http.Method,
    method_raw: []const u8,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    version_minor: u8,
    keep_alive: bool,
    content_length: ?usize,
    chunked: bool,
    headers: []Header,

    pub fn header(self: *const ParsedRequestHead, name: []const u8) ?[]const u8 {
        return findHeader(self.headers, name);
    }
};

pub const ParsedRequest = struct {
    method: std.http.Method,
    method_raw: []const u8,
    target: []const u8,
    path: []const u8,
    query: []const u8,
    version_minor: u8,
    keep_alive: bool,
    headers: []Header,
    body: []u8,
    raw_head: []u8,

    pub fn deinit(self: *ParsedRequest, allocator: Allocator) void {
        allocator.free(self.headers);
        allocator.free(self.body);
        allocator.free(self.raw_head);
        self.* = undefined;
    }

    pub fn header(self: *const ParsedRequest, name: []const u8) ?[]const u8 {
        return findHeader(self.headers, name);
    }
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
// Header, Status, Method & Target Helpers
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

fn isAsciiDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn isAsciiHexDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

/// Standard HTTP/1.1 reason phrase for `status`.
pub fn statusText(status: std.http.Status) []const u8 {
    return status.phrase() orelse switch (status) {
        .ok => "OK",
        .created => "Created",
        .accepted => "Accepted",
        .no_content => "No Content",
        .bad_request => "Bad Request",
        .unauthorized => "Unauthorized",
        .forbidden => "Forbidden",
        .not_found => "Not Found",
        .method_not_allowed => "Method Not Allowed",
        .conflict => "Conflict",
        .payload_too_large => "Payload Too Large",
        .expectation_failed => "Expectation Failed",
        .too_many_requests => "Too Many Requests",
        .internal_server_error => "Internal Server Error",
        .bad_gateway => "Bad Gateway",
        .service_unavailable => "Service Unavailable",
        .gateway_timeout => "Gateway Timeout",
        else => "Unknown",
    };
}

/// Parses a standard HTTP/1.1 method token.
pub fn parseMethod(raw: []const u8) ?std.http.Method {
    if (std.mem.eql(u8, raw, "GET")) return .GET;
    if (std.mem.eql(u8, raw, "HEAD")) return .HEAD;
    if (std.mem.eql(u8, raw, "POST")) return .POST;
    if (std.mem.eql(u8, raw, "PUT")) return .PUT;
    if (std.mem.eql(u8, raw, "DELETE")) return .DELETE;
    if (std.mem.eql(u8, raw, "CONNECT")) return .CONNECT;
    if (std.mem.eql(u8, raw, "OPTIONS")) return .OPTIONS;
    if (std.mem.eql(u8, raw, "TRACE")) return .TRACE;
    if (std.mem.eql(u8, raw, "PATCH")) return .PATCH;
    return null;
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
// HTTP/1.1 Request Parser & Bounded Chunked / Content-Length Body Reader
// =============================================================================

/// Parses a complete HTTP/1.1 request head (`METHOD TARGET HTTP/1.x\r\n...headers...\r\n\r\n`).
/// Returned header/target slices borrow from `raw_head`; caller owns `headers` slice.
pub fn parseRequestHead(allocator: Allocator, raw_head: []const u8, max_headers: usize) ParseError!ParsedRequestHead {
    var lines = std.mem.splitSequence(u8, raw_head, "\r\n");
    const req_line = lines.first();
    if (req_line.len == 0) return error.InvalidRequestLine;

    const sp1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse return error.InvalidRequestLine;
    const method_raw = req_line[0..sp1];
    const method = parseMethod(method_raw) orelse return error.InvalidRequestLine;

    const rest1 = req_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest1, ' ') orelse return error.InvalidRequestLine;
    const target = rest1[0..sp2];
    const version = rest1[sp2 + 1 ..];
    if (target.len == 0) return error.InvalidRequestLine;

    const version_minor: u8 = if (std.mem.eql(u8, version, "HTTP/1.1"))
        1
    else if (std.mem.eql(u8, version, "HTTP/1.0"))
        0
    else
        return error.InvalidRequestLine;

    var hdrs: std.ArrayList(Header) = .empty;
    errdefer hdrs.deinit(allocator);

    var content_length: ?usize = null;
    var has_transfer_encoding = false;
    var chunked = false;
    var keep_alive = (version_minor >= 1);

    while (lines.next()) |line| {
        if (line.len == 0) break;
        if (hdrs.items.len >= max_headers) return error.TooManyHeaders;

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
        // RFC 9112 §5.1: no whitespace is allowed between the field name and colon.
        const raw_name = line[0..colon];
        if (!isValidHeaderName(raw_name)) return error.InvalidHeader;
        const hname = raw_name;
        const hval = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (!isSafeHeaderValue(hval)) return error.InvalidHeader;

        if (std.ascii.eqlIgnoreCase(hname, "content-length")) {
            if (!isAsciiDigits(hval)) return error.InvalidContentLength;
            const cl = std.fmt.parseInt(usize, hval, 10) catch return error.InvalidContentLength;
            if (content_length) |prev| {
                if (prev != cl) return error.InvalidContentLength;
            } else {
                content_length = cl;
            }
            if (has_transfer_encoding) return error.BadRequest;
        } else if (std.ascii.eqlIgnoreCase(hname, "transfer-encoding")) {
            if (has_transfer_encoding or !std.ascii.eqlIgnoreCase(hval, "chunked")) {
                return error.BadRequest;
            }
            has_transfer_encoding = true;
            chunked = true;
            if (content_length != null) return error.BadRequest;
        } else if (std.ascii.eqlIgnoreCase(hname, "connection")) {
            if (core.errors.containsIgnoreCase(hval, "close")) {
                keep_alive = false;
            } else if (core.errors.containsIgnoreCase(hval, "keep-alive")) {
                keep_alive = true;
            }
        }

        try hdrs.append(allocator, .{ .name = hname, .value = hval });
    }

    if (content_length != null and has_transfer_encoding) {
        return error.BadRequest;
    }

    const parts = splitTarget(target);
    return .{
        .method = method,
        .method_raw = method_raw,
        .target = target,
        .path = parts.path,
        .query = parts.query,
        .version_minor = version_minor,
        .keep_alive = keep_alive,
        .content_length = content_length,
        .chunked = chunked,
        .headers = try hdrs.toOwnedSlice(allocator),
    };
}

const ReaderSource = struct {
    r: *Io.Reader,

    fn peek(self: *ReaderSource) ParseError![]const u8 {
        return self.r.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return error.UnexpectedEof,
            error.ReadFailed => return error.ReadFailed,
        };
    }

    fn toss(self: *ReaderSource, n: usize) void {
        self.r.toss(n);
    }
};

const PosixFdSource = struct {
    fd: std.posix.fd_t,
    buf: [8192]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn peek(self: *PosixFdSource) ParseError![]const u8 {
        if (self.start < self.end) return self.buf[self.start..self.end];
        self.start = 0;
        self.end = 0;
        const n = std.posix.read(self.fd, &self.buf) catch return error.ReadFailed;
        if (n == 0) return error.UnexpectedEof;
        self.end = n;
        return self.buf[0..n];
    }

    fn toss(self: *PosixFdSource, n: usize) void {
        self.start = @min(self.start + n, self.end);
    }
};

fn readChunkedFromSource(allocator: Allocator, src: anytype, max_body_bytes: usize) ParseError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);

    while (true) {
        line_buf.clearRetainingCapacity();
        while (true) {
            const avail = try src.peek();
            if (std.mem.indexOfScalar(u8, avail, '\n')) |nl| {
                if (line_buf.items.len + nl > MAX_CHUNK_LINE_BYTES) return error.InvalidChunkedEncoding;
                try line_buf.appendSlice(allocator, avail[0..nl]);
                src.toss(nl + 1);
                break;
            }
            if (line_buf.items.len + avail.len > MAX_CHUNK_LINE_BYTES) return error.InvalidChunkedEncoding;
            try line_buf.appendSlice(allocator, avail);
            src.toss(avail.len);
        }

        const trimmed_cr = std.mem.trimEnd(u8, line_buf.items, "\r");
        const semi = std.mem.indexOfScalar(u8, trimmed_cr, ';') orelse trimmed_cr.len;
        const size_str = std.mem.trim(u8, trimmed_cr[0..semi], " \t");
        if (!isAsciiHexDigits(size_str)) return error.InvalidChunkedEncoding;
        const chunk_size = std.fmt.parseInt(usize, size_str, 16) catch return error.InvalidChunkedEncoding;

        if (chunk_size == 0) {
            // Drain optional trailer header lines terminated by an empty CRLF/LF line,
            // bounding total trailer bytes to `MAX_CHUNK_TRAILER_BYTES`.
            var trailer_bytes: usize = 0;
            while (true) {
                line_buf.clearRetainingCapacity();
                while (true) {
                    const avail = src.peek() catch |err| switch (err) {
                        error.UnexpectedEof => return try out.toOwnedSlice(allocator),
                        else => return err,
                    };
                    if (std.mem.indexOfScalar(u8, avail, '\n')) |nl| {
                        const step = nl + 1;
                        if (nl > MAX_CHUNK_LINE_BYTES - line_buf.items.len) return error.InvalidChunkedEncoding;
                        if (step > MAX_CHUNK_TRAILER_BYTES - trailer_bytes) return error.InvalidChunkedEncoding;
                        trailer_bytes += step;
                        try line_buf.appendSlice(allocator, avail[0..nl]);
                        src.toss(step);
                        break;
                    }
                    if (avail.len > MAX_CHUNK_LINE_BYTES - line_buf.items.len) return error.InvalidChunkedEncoding;
                    if (avail.len > MAX_CHUNK_TRAILER_BYTES - trailer_bytes) return error.InvalidChunkedEncoding;
                    trailer_bytes += avail.len;
                    try line_buf.appendSlice(allocator, avail);
                    src.toss(avail.len);
                }
                if (std.mem.trimEnd(u8, line_buf.items, "\r").len == 0) break;
            }
            return try out.toOwnedSlice(allocator);
        }

        if (chunk_size > max_body_bytes or out.items.len > max_body_bytes - chunk_size) {
            return error.PayloadTooLarge;
        }

        var rem = chunk_size;
        while (rem > 0) {
            const avail = try src.peek();
            const take = @min(avail.len, rem);
            try out.appendSlice(allocator, avail[0..take]);
            src.toss(take);
            rem -= take;
        }

        // Require strict CRLF (`\r\n`) immediately after each chunk payload.
        var crlf: [2]u8 = undefined;
        var crlf_filled: usize = 0;
        while (crlf_filled < 2) {
            const avail = try src.peek();
            const take = @min(avail.len, 2 - crlf_filled);
            @memcpy(crlf[crlf_filled .. crlf_filled + take], avail[0..take]);
            src.toss(take);
            crlf_filled += take;
        }
        if (crlf[0] != '\r' or crlf[1] != '\n') return error.InvalidChunkedEncoding;
    }
}

fn readRequestFromSource(allocator: Allocator, src: anytype, limits: ReadLimits) ParseError!ParsedRequest {
    var head_buf: std.ArrayList(u8) = .empty;
    errdefer head_buf.deinit(allocator);

    var hp: std.http.HeadParser = .{};
    while (hp.state != .finished) {
        const avail = try src.peek();
        const consumed = hp.feed(avail);
        if (head_buf.items.len + consumed > limits.max_header_bytes) {
            return error.HeadersTooLarge;
        }
        try head_buf.appendSlice(allocator, avail[0..consumed]);
        src.toss(consumed);
    }

    const raw_head = try head_buf.toOwnedSlice(allocator);
    errdefer allocator.free(raw_head);

    const parsed_head = try parseRequestHead(allocator, raw_head, limits.max_headers);
    errdefer allocator.free(parsed_head.headers);

    const body: []u8 = if (parsed_head.chunked)
        try readChunkedFromSource(allocator, src, limits.max_body_bytes)
    else if (parsed_head.content_length) |cl| blk: {
        if (cl > limits.max_body_bytes) return error.PayloadTooLarge;
        const buf = try allocator.alloc(u8, cl);
        errdefer allocator.free(buf);
        var filled: usize = 0;
        while (filled < cl) {
            const avail = try src.peek();
            const take = @min(avail.len, cl - filled);
            @memcpy(buf[filled .. filled + take], avail[0..take]);
            src.toss(take);
            filled += take;
        }
        break :blk buf;
    } else try allocator.alloc(u8, 0);

    return .{
        .method = parsed_head.method,
        .method_raw = parsed_head.method_raw,
        .target = parsed_head.target,
        .path = parsed_head.path,
        .query = parsed_head.query,
        .version_minor = parsed_head.version_minor,
        .keep_alive = parsed_head.keep_alive,
        .headers = parsed_head.headers,
        .body = body,
        .raw_head = raw_head,
    };
}

/// Decodes a bounded HTTP/1.1 `Transfer-Encoding: chunked` body from an `Io.Reader`.
pub fn readChunkedBody(allocator: Allocator, reader: *Io.Reader, max_body_bytes: usize) ParseError![]u8 {
    var src = ReaderSource{ .r = reader };
    return readChunkedFromSource(allocator, &src, max_body_bytes);
}

/// Reads and parses a complete HTTP/1.1 request (head + chunked/Content-Length body) from an `Io.Reader`.
pub fn readRequestFromReader(allocator: Allocator, reader: *Io.Reader, limits: ReadLimits) ParseError!ParsedRequest {
    var src = ReaderSource{ .r = reader };
    return readRequestFromSource(allocator, &src, limits);
}

/// Reads and parses a complete HTTP/1.1 request from an `Io.net.Stream` (TCP or `AF_UNIX`).
pub fn readRequestFromStream(
    allocator: Allocator,
    io: Io,
    stream: Io.net.Stream,
    limits: ReadLimits,
) ParseError!ParsedRequest {
    var rbuf: [8192]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    return readRequestFromReader(allocator, &sr.interface, limits);
}

/// Reads and parses a complete HTTP/1.1 request directly from a raw POSIX file descriptor.
pub fn readRequestFromFd(
    allocator: Allocator,
    fd: std.posix.fd_t,
    limits: ReadLimits,
) ParseError!ParsedRequest {
    var src = PosixFdSource{ .fd = fd };
    return readRequestFromSource(allocator, &src, limits);
}

// =============================================================================
// HTTP/1.1 Response Writers & Best-Effort I/O Helpers
// =============================================================================

/// Writes a complete HTTP/1.1 response with `Content-Length`, `Connection`, and optional extra headers.
pub fn writeResponse(
    writer: *Io.Writer,
    status: std.http.Status,
    extra_headers: []const Header,
    body: []const u8,
    keep_alive: bool,
) !void {
    try writeResponseImpl(writer, status, extra_headers, null, body, keep_alive);
}

/// Writes an HTTP/1.1 JSON response (`Content-Type: application/json`) to `writer`.
pub fn writeJsonResponse(
    writer: *Io.Writer,
    status: std.http.Status,
    extra_headers: []const Header,
    json_body: []const u8,
    keep_alive: bool,
) !void {
    try writeResponseImpl(writer, status, extra_headers, "application/json", json_body, keep_alive);
}

fn writeResponseImpl(
    writer: *Io.Writer,
    status: std.http.Status,
    extra_headers: []const Header,
    default_content_type: ?[]const u8,
    body: []const u8,
    keep_alive: bool,
) !void {
    const code: u16 = @intFromEnum(status);
    try writer.print("HTTP/1.1 {d} {s}\r\n", .{ code, statusText(status) });

    var has_content_type = false;
    var has_content_length = false;
    var has_connection = false;
    for (extra_headers) |h| {
        if (!isValidHeaderName(h.name) or !isSafeHeaderValue(h.value)) continue;
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) has_content_type = true;
        if (std.ascii.eqlIgnoreCase(h.name, "content-length")) has_content_length = true;
        if (std.ascii.eqlIgnoreCase(h.name, "connection")) has_connection = true;
        try writer.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    if (!has_content_type) {
        if (default_content_type) |ct| {
            try writer.print("Content-Type: {s}\r\n", .{ct});
        }
    }
    if (!has_content_length) {
        try writer.print("Content-Length: {d}\r\n", .{body.len});
    }
    if (!has_connection) {
        try writer.writeAll(if (keep_alive) "Connection: keep-alive\r\n" else "Connection: close\r\n");
    }
    try writer.writeAll("\r\n");
    if (body.len > 0) {
        try writer.writeAll(body);
    }
    try writer.flush();
}

/// Writes a single HTTP/1.1 chunked-transfer frame and flushes immediately.
pub fn writeChunkedFrame(writer: *Io.Writer, data: []const u8) !void {
    if (data.len == 0) return;
    try writer.print("{x}\r\n{s}\r\n", .{ data.len, data });
    try writer.flush();
}

/// Writes the terminating zero-length HTTP/1.1 chunk and flushes.
pub fn writeChunkedEnd(writer: *Io.Writer) !void {
    try writer.writeAll("0\r\n\r\n");
    try writer.flush();
}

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

/// Begins a chunked `text/event-stream` SSE response and flushes the HTTP headers immediately.
pub fn beginSseStream(req: *std.http.Server.Request, body_buf: []u8) !std.http.BodyWriter {
    if (req.server.reader.state == .received_head) {
        req.head.expect = null;
    }
    var bw = try req.respondStreaming(body_buf, .{
        .respond_options = .{
            .status = .ok,
            .keep_alive = false,
            .transfer_encoding = .none,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-cache" },
                .{ .name = "x-accel-buffering", .value = "no" },
                .{ .name = "transfer-encoding", .value = "chunked" },
            },
        },
    });
    try bw.flush();
    return bw;
}

/// Writes one complete HTTP/1.1 chunk on an SSE `BodyWriter` and flushes it immediately.
pub fn writeSseChunk(bw: *std.http.BodyWriter, data: []const u8) !void {
    if (data.len == 0) return;
    try bw.writer.print("{x}\r\n{s}\r\n", .{ data.len, data });
    try bw.writer.flush();
    try bw.flush();
}

/// Terminates a chunked SSE `BodyWriter` cleanly with `0\r\n\r\n`.
pub fn endSseStream(bw: *std.http.BodyWriter) !void {
    if (bw.isEliding()) return;
    try bw.writer.writeAll("0\r\n\r\n");
    try bw.writer.flush();
    try bw.flush();
}

// =============================================================================
// Shared Socket Lifecycle Helpers (TCP_NODELAY, SO_RCVTIMEO, AF_UNIX 0600 Bind, Wakeup)
// =============================================================================

var g_umask_mutex: Io.Mutex = .init;

/// Disables Nagle's algorithm (`TCP_NODELAY`) on a TCP socket (best-effort no-op on non-TCP/non-POSIX).
pub fn setTcpNoDelay(fd: std.posix.socket_t) void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    const one: c_int = 1;
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
}

/// Applies `SO_RCVTIMEO` on a socket (best-effort; cross-platform across macOS and Linux).
pub fn setSocketRecvTimeout(fd: std.posix.socket_t, timeout_s: f64) void {
    if (timeout_s <= 0) return;
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    const clamped = @min(timeout_s, 3600.0);
    const total_us: i64 = @intFromFloat(@max(1000.0, clamped * 1_000_000.0));
    const tv: std.posix.timeval = .{
        .sec = @intCast(@divTrunc(total_us, 1_000_000)),
        .usec = @intCast(@mod(total_us, 1_000_000)),
    };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
}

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
/// directory, unlinking any stale socket, clamping umask to `0177` under a mutex, and enforcing `chmod 0600`).
pub fn bindUnixSocket0600(io: Io, socket_path: []const u8, kernel_backlog: u31) !Io.net.Server {
    if (std.fs.path.dirname(socket_path)) |parent| {
        if (parent.len > 0) try store.ensureDir(io, parent);
    }
    store.deleteFileAuto(io, socket_path);

    const ua = try Io.net.UnixAddress.init(socket_path);
    var net_srv = blk: {
        g_umask_mutex.lockUncancelable(io);
        defer g_umask_mutex.unlock(io);
        const old_umask = setProcessUmask(0o177);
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

test "http_server: findHeader, target splitting, query decoding, statusText, header validation" {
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

    try std.testing.expectEqualStrings("OK", statusText(.ok));
    try std.testing.expectEqualStrings("Not Found", statusText(.not_found));
    try std.testing.expectEqualStrings("Payload Too Large", statusText(.payload_too_large));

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

test "http_server: readRequestFromReader parses Content-Length, chunked body, and enforces caps" {
    const gpa = std.testing.allocator;

    // 1. Content-Length POST request
    {
        const raw =
            "POST /mcp?x=1 HTTP/1.1\r\n" ++
            "Host: localhost\r\n" ++
            "Content-Type: application/json\r\n" ++
            "Content-Length: 13\r\n" ++
            "\r\n" ++
            "{\"ping\":true}";
        var r = Io.Reader.fixed(raw);
        var req = try readRequestFromReader(gpa, &r, .{});
        defer req.deinit(gpa);

        try std.testing.expectEqual(std.http.Method.POST, req.method);
        try std.testing.expectEqualStrings("/mcp", req.path);
        try std.testing.expectEqualStrings("x=1", req.query);
        try std.testing.expect(req.keep_alive);
        try std.testing.expectEqualStrings("application/json", req.header("content-type").?);
        try std.testing.expectEqualStrings("{\"ping\":true}", req.body);
    }

    // 2. Chunked Transfer-Encoding request with chunk extension & trailer
    {
        const raw =
            "POST /sessions HTTP/1.1\r\n" ++
            "Host: localhost\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "Connection: close\r\n" ++
            "\r\n" ++
            "5;ext=1\r\nhello\r\n" ++
            "6\r\n world\r\n" ++
            "0\r\nX-Trailer: ok\r\n\r\n";
        var r = Io.Reader.fixed(raw);
        var req = try readRequestFromReader(gpa, &r, .{});
        defer req.deinit(gpa);

        try std.testing.expectEqual(std.http.Method.POST, req.method);
        try std.testing.expect(!req.keep_alive);
        try std.testing.expectEqualStrings("hello world", req.body);
    }

    // 3. Body limit rejection (PayloadTooLarge) and header limit rejection (HeadersTooLarge)
    {
        const raw =
            "POST /big HTTP/1.1\r\n" ++
            "Content-Length: 100\r\n\r\n" ++
            "0123456789";
        var r = Io.Reader.fixed(raw);
        try std.testing.expectError(error.PayloadTooLarge, readRequestFromReader(gpa, &r, .{ .max_body_bytes = 16 }));
    }
    {
        const raw =
            "GET /a HTTP/1.1\r\n" ++
            "X-Long: 0123456789abcdef0123456789abcdef\r\n\r\n";
        var r = Io.Reader.fixed(raw);
        try std.testing.expectError(error.HeadersTooLarge, readRequestFromReader(gpa, &r, .{ .max_header_bytes = 24 }));
    }
}

test "http_server: readRequestFromFd and writeJsonResponse round-trip over pipe/socket" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Verify writeJsonResponse formatting
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try writeJsonResponse(
            &out.writer,
            .created,
            &.{.{ .name = "Mcp-Session-Id", .value = "sid-42" }},
            "{\"ok\":true}",
            false,
        );
        const text = out.written();
        try std.testing.expect(std.mem.startsWith(u8, text, "HTTP/1.1 201 Created\r\n"));
        try std.testing.expect(std.mem.indexOf(u8, text, "Content-Type: application/json\r\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Mcp-Session-Id: sid-42\r\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Content-Length: 11\r\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Connection: close\r\n") != null);
        try std.testing.expect(std.mem.endsWith(u8, text, "\r\n\r\n{\"ok\":true}"));
    }

    // Verify readRequestFromFd over real loopback TCP socket
    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();

    const ClientSender = struct {
        io: Io,
        port: u16,

        fn run(ctx: *@This()) !void {
            const addr: Io.net.IpAddress = .{ .ip4 = .loopback(ctx.port) };
            const conn = try addr.connect(ctx.io, .{ .mode = .stream });
            defer conn.close(ctx.io);
            try writeAllStream(
                ctx.io,
                conn,
                "PUT /sessions/s1/config HTTP/1.1\r\n" ++
                    "Authorization: Bearer sec\r\n" ++
                    "Content-Length: 15\r\n\r\n" ++
                    "{\"model\":\"v2\"} ",
            );
        }
    };

    var sender = ClientSender{ .io = io, .port = port };
    var fut = try io.concurrent(ClientSender.run, .{&sender});

    const accepted = try srv.accept(io);
    defer accepted.close(io);
    setTcpNoDelay(accepted.socket.handle);
    setSocketRecvTimeout(accepted.socket.handle, 5.0);
    var parsed = try readRequestFromFd(gpa, accepted.socket.handle, .{});
    defer parsed.deinit(gpa);
    try fut.await(io);

    try std.testing.expectEqual(std.http.Method.PUT, parsed.method);
    try std.testing.expectEqualStrings("/sessions/s1/config", parsed.path);
    try std.testing.expectEqualStrings("Bearer sec", parsed.header("authorization").?);
    try std.testing.expectEqualStrings("{\"model\":\"v2\"} ", parsed.body);
}

test "http_server: H4 smuggling guards (CL+TE, whitespace before colon, strict CL/TE/chunk framing, trailer cap)" {
    const gpa = std.testing.allocator;

    // 1. Reject both Content-Length and Transfer-Encoding (either order)
    {
        const cl_then_te =
            "POST / HTTP/1.1\r\n" ++
            "Host: localhost\r\n" ++
            "Content-Length: 5\r\n" ++
            "Transfer-Encoding: chunked\r\n\r\n";
        try std.testing.expectError(error.BadRequest, parseRequestHead(gpa, cl_then_te, DEFAULT_MAX_HEADERS));

        const te_then_cl =
            "POST / HTTP/1.1\r\n" ++
            "Host: localhost\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "Content-Length: 5\r\n\r\n";
        try std.testing.expectError(error.BadRequest, parseRequestHead(gpa, te_then_cl, DEFAULT_MAX_HEADERS));
    }

    // 2. Reject whitespace before colon or inside header name (RFC 9112 §5.1)
    {
        const sp_before_colon =
            "POST / HTTP/1.1\r\n" ++
            "Content-Length : 5\r\n\r\n";
        try std.testing.expectError(error.InvalidHeader, parseRequestHead(gpa, sp_before_colon, DEFAULT_MAX_HEADERS));

        const tab_before_colon =
            "POST / HTTP/1.1\r\n" ++
            "Transfer-Encoding\t: chunked\r\n\r\n";
        try std.testing.expectError(error.InvalidHeader, parseRequestHead(gpa, tab_before_colon, DEFAULT_MAX_HEADERS));

        const leading_ws =
            "POST / HTTP/1.1\r\n" ++
            " Host: localhost\r\n\r\n";
        try std.testing.expectError(error.InvalidHeader, parseRequestHead(gpa, leading_ws, DEFAULT_MAX_HEADERS));
    }

    // 3. Reject signed, underscored, empty, or non-digit Content-Length
    for ([_][]const u8{ "+5", "-5", "1_0", "", "0x10", "5a" }) |bad_cl| {
        const raw = try std.fmt.allocPrint(gpa, "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: {s}\r\n\r\n", .{bad_cl});
        defer gpa.free(raw);
        try std.testing.expectError(error.InvalidContentLength, parseRequestHead(gpa, raw, DEFAULT_MAX_HEADERS));
    }

    // 4. Transfer-Encoding must be exact case-insensitive "chunked" token (no stacking or substrings)
    for ([_][]const u8{ "chunked, identity", "identity, chunked", "xchunked", "chunkedx", "gzip", "" }) |bad_te| {
        const raw = try std.fmt.allocPrint(gpa, "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: {s}\r\n\r\n", .{bad_te});
        defer gpa.free(raw);
        try std.testing.expectError(error.BadRequest, parseRequestHead(gpa, raw, DEFAULT_MAX_HEADERS));
    }
    // Duplicate Transfer-Encoding headers rejected
    {
        const dup_te =
            "POST / HTTP/1.1\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "Transfer-Encoding: chunked\r\n\r\n";
        try std.testing.expectError(error.BadRequest, parseRequestHead(gpa, dup_te, DEFAULT_MAX_HEADERS));
    }
    // Exact case-insensitive "Chunked" with OWS accepted
    {
        const ok_te =
            "POST / HTTP/1.1\r\n" ++
            "Transfer-Encoding: \t Chunked \r\n\r\n";
        const parsed = try parseRequestHead(gpa, ok_te, DEFAULT_MAX_HEADERS);
        defer gpa.free(parsed.headers);
        try std.testing.expect(parsed.chunked);
    }

    // 5. Reject signed/underscored/prefixed chunk sizes in readChunkedBody
    for ([_][]const u8{ "+5\r\nhello\r\n0\r\n\r\n", "-1\r\n0\r\n\r\n", "1_0\r\n0123456789abcdef\r\n0\r\n\r\n", "0x5\r\nhello\r\n0\r\n\r\n" }) |bad_chunk| {
        var r = Io.Reader.fixed(bad_chunk);
        try std.testing.expectError(error.InvalidChunkedEncoding, readChunkedBody(gpa, &r, DEFAULT_MAX_BODY_BYTES));
    }

    // 6. Require strict \r\n after chunk payload (reject X\n, bare \n, \rX)
    for ([_][]const u8{ "5\r\nhelloX\n0\r\n\r\n", "5\r\nhello\n0\r\n\r\n", "5\r\nhello\rX0\r\n\r\n" }) |bad_crlf| {
        var r = Io.Reader.fixed(bad_crlf);
        try std.testing.expectError(error.InvalidChunkedEncoding, readChunkedBody(gpa, &r, DEFAULT_MAX_BODY_BYTES));
    }

    // 7. Enforce MAX_CHUNK_TRAILER_BYTES (16 KiB) cap on chunk trailers
    {
        var big_trailer: std.ArrayList(u8) = .empty;
        defer big_trailer.deinit(gpa);
        try big_trailer.appendSlice(gpa, "1\r\na\r\n0\r\n");
        var i: usize = 0;
        while (i < 600) : (i += 1) {
            // Each line is 32 bytes; 600 * 32 = 19200 > 16384
            try big_trailer.appendSlice(gpa, "X-Pad: 0123456789abcdefghijklm\r\n");
        }
        try big_trailer.appendSlice(gpa, "\r\n");
        var r = Io.Reader.fixed(big_trailer.items);
        try std.testing.expectError(error.InvalidChunkedEncoding, readChunkedBody(gpa, &r, DEFAULT_MAX_BODY_BYTES));
    }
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
