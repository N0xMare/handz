const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const net_util = @import("net_util.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const setTcpNoDelay = net_util.setTcpNoDelay;

pub const Header = core.providers.mod.Header;

/// RFC 6455 Section 1.3 WebSocket handshake GUID.
pub const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

const max_handshake_header_bytes: usize = 64 * 1024;
const max_handshake_err_body_bytes: usize = 1024 * 1024;
const max_frame_payload_bytes: usize = 128 * 1024 * 1024;
const max_message_bytes: usize = 128 * 1024 * 1024;
const max_frames_per_message: u32 = 4096;

const is_posix_sockets = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

const tls_min_buf_len: usize = if (build_options.enable_tls) std.crypto.tls.Client.min_buffer_len else 0;
const plain_read_buf_len: usize = 8192;
const plain_write_buf_len: usize = 4096;
const tls_read_buf_len: usize = if (build_options.enable_tls) tls_min_buf_len + 8192 else 0;
const tls_nested_read_buf_len: usize = if (build_options.enable_tls) tls_min_buf_len * 2 + 1024 else 0;
const tls_write_buf_len: usize = if (build_options.enable_tls) 4096 else 0;

const closed_bit: u32 = 0x8000_0000;

/// HTTP error returned when the WebSocket upgrade (or proxy CONNECT) did not succeed.
pub const HandshakeFailure = struct {
    status: u16,
    body: []u8,
    retry_after: ?[]u8 = null,

    pub fn deinit(self: *HandshakeFailure, allocator: Allocator) void {
        allocator.free(self.body);
        if (self.retry_after) |ra| allocator.free(ra);
        self.* = undefined;
    }
};

pub const ConnectOptions = struct {
    headers: []const Header = &.{},
    environ_map: ?*const std.process.Environ.Map = null,
    handshake_err_out: ?*?HandshakeFailure = null,
    /// Optional callback invoked as soon as the TCP socket is connected (before TLS/WS handshake)
    /// so a caller (e.g. a SocketGuard) can track or abort the connection while in flight.
    on_socket_ctx: ?*anyopaque = null,
    on_socket_fn: ?*const fn (ctx: ?*anyopaque, fd: std.posix.fd_t) void = null,
    /// Optional cleanup callback invoked BEFORE the socket fd is closed on any connect error,
    /// ensuring an external `SocketGuard` never retains a closed/recycled fd.
    on_socket_clear_fn: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Optional connect/handshake timeout in milliseconds (0 = none).
    connect_timeout_ms: u32 = 0,
};

pub const WakeupCallback = struct {
    ctx: ?*anyopaque,
    func: *const fn (ctx: ?*anyopaque, client: *WsClient) anyerror!void,
};

pub const WsError = error{
    InvalidUrl,
    UnsupportedScheme,
    HandshakeFailed,
    InvalidHandshake,
    Closed,
    ProtocolError,
    FrameTooLarge,
    TlsInitializationFailed,
    CertificateBundleLoadFailure,
    TlsDisabled,
    NetworkDisabled,
};

/// RFC 6455 WebSocket client over TCP, pure-Zig TLS 1.2/1.3 (`std.crypto.tls.Client`),
/// and HTTP/HTTPS `CONNECT` proxy.
///
/// `sendText` and `close` are thread-safe so another thread can send live `response.steer`
/// frames or abort the connection while a reader thread blocks inside `recvText`.
pub const WsClient = struct {
    state: *State,

    const State = struct {
        allocator: Allocator,
        io: Io,
        deadline_io: net_util.DeadlineIo,
        stream: Io.net.Stream,
        stream_reader: Io.net.Stream.Reader,
        stream_writer: Io.net.Stream.Writer,
        stream_read_buf: []u8,
        stream_write_buf: []u8,

        proxy_tls: if (build_options.enable_tls) ?std.crypto.tls.Client else void = if (build_options.enable_tls) null else {},
        proxy_tls_read_buf: []u8 = &.{},
        proxy_tls_write_buf: []u8 = &.{},

        target_tls: if (build_options.enable_tls) ?std.crypto.tls.Client else void = if (build_options.enable_tls) null else {},
        target_tls_read_buf: []u8 = &.{},
        target_tls_write_buf: []u8 = &.{},

        send_mutex: Io.Mutex = .init,
        /// Bit 31 (`closed_bit`) is set once `close()` runs.
        /// Low 31 bits count active fd users (initial 1 = open handle, +1 per in-flight
        /// `recvText` or `sendFrame`). The socket fd is closed exactly once when the refcount
        /// drops to 0, allowing `close()` to call `shutdown(.both)` lock-free without ever
        /// blocking on `send_mutex` and without risking `EBADF` while a reader or writer is
        /// still inside a syscall.
        fd_state: std.atomic.Value(u32) = .init(1),

        fn activeReader(self: *State) *Io.Reader {
            if (comptime build_options.enable_tls) {
                if (self.target_tls) |*t| return &t.reader;
                if (self.proxy_tls) |*p| return &p.reader;
            }
            return &self.stream_reader.interface;
        }

        fn activeWriter(self: *State) *Io.Writer {
            if (comptime build_options.enable_tls) {
                if (self.target_tls) |*t| return &t.writer;
                if (self.proxy_tls) |*p| return &p.writer;
            }
            return &self.stream_writer.interface;
        }

        fn flushWriter(self: *State) Io.Writer.Error!void {
            if (comptime build_options.enable_tls) {
                if (self.target_tls) |*t| {
                    try t.writer.flush();
                }
                if (self.proxy_tls) |*p| {
                    // Ensure `stream_writer` is completely empty before `proxy_tls.writer.flush()`
                    // encrypts up to `tls_min_buf_len` bytes into `stream_writer` (sized 2 * tls_min_buf_len
                    // when nested TLS is active).
                    try self.stream_writer.interface.flush();
                    try p.writer.flush();
                }
            }
            try self.stream_writer.interface.flush();
        }

        fn isClosed(self: *const State) bool {
            return (self.fd_state.load(.acquire) & closed_bit) != 0;
        }

        fn acquireFd(self: *State) bool {
            var cur = self.fd_state.load(.acquire);
            while (true) {
                if ((cur & closed_bit) != 0) return false;
                if (self.fd_state.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire)) |actual| {
                    cur = actual;
                } else {
                    return true;
                }
            }
        }

        fn releaseFd(self: *State) void {
            const prev = self.fd_state.fetchSub(1, .acq_rel);
            const remaining = (prev - 1) & ~closed_bit;
            if (remaining == 0) {
                self.stream.close(self.io);
            }
        }

        fn close(self: *State) void {
            const prev = self.fd_state.fetchOr(closed_bit, .acq_rel);
            if ((prev & closed_bit) != 0) return;

            // Refcount is still >= 1 (this open handle's ref), so `self.stream` is guaranteed open.
            // Shut down lock-free (WITHOUT acquiring `send_mutex`) so a blocked `sendFrame()` or
            // `recvText()` syscall unblocks immediately with no deadlock.
            self.stream.shutdown(self.io, .both) catch {};

            // Drop the open handle's ref. If no reader or writer is active, close now; otherwise
            // the last unblocked reader/writer closes `self.stream` as soon as its syscall returns.
            self.releaseFd();
        }

        fn destroy(self: *State) void {
            self.close();
            const alloc = self.allocator;
            if (comptime build_options.enable_tls) {
                if (self.target_tls_write_buf.len > 0) alloc.free(self.target_tls_write_buf);
                if (self.target_tls_read_buf.len > 0) alloc.free(self.target_tls_read_buf);
                if (self.proxy_tls_write_buf.len > 0) alloc.free(self.proxy_tls_write_buf);
                if (self.proxy_tls_read_buf.len > 0) alloc.free(self.proxy_tls_read_buf);
            }
            if (self.stream_write_buf.len > 0) alloc.free(self.stream_write_buf);
            if (self.stream_read_buf.len > 0) alloc.free(self.stream_read_buf);
            alloc.destroy(self);
        }
    };

    /// Open a WebSocket connection (direct or via HTTP/HTTPS CONNECT proxy, plain or TLS)
    /// and complete the RFC 6455 HTTP/1.1 Upgrade handshake.
    pub fn connect(
        allocator: Allocator,
        io: Io,
        url: []const u8,
        options: ConnectOptions,
    ) !WsClient {
        if (comptime !build_options.enable_net) return error.NetworkDisabled;
        if (options.handshake_err_out) |out| {
            out.* = null;
        }

        var parsed = try parseWsUrl(url);
        const target_host = parsed.host();
        const target_port = parsed.port;
        const target_secure = parsed.secure;

        const proxy_url = resolveProxyUrl(options.environ_map, parsed.scheme, target_host, target_port);
        var parsed_proxy: ?ParsedProxy = null;
        if (proxy_url) |purl| {
            parsed_proxy = try parseProxyUrl(purl);
        }

        const proxy_secure = if (parsed_proxy) |p| p.secure else false;
        if (comptime !build_options.enable_tls) {
            if (target_secure or proxy_secure) return error.TlsDisabled;
        }

        const state = state_blk: {
            const stream = if (parsed_proxy) |*p|
                try connectTcp(io, p.host(), p.port, options.connect_timeout_ms)
            else
                try connectTcp(io, target_host, target_port, options.connect_timeout_ms);
            errdefer stream.close(io);

            if (options.on_socket_fn) |cb| {
                cb(options.on_socket_ctx, stream.socket.handle);
            }
            errdefer if (options.on_socket_clear_fn) |clear_cb| {
                clear_cb(options.on_socket_ctx);
            };

            // Allocate heap state with stable addresses for Io.net.Stream.Reader/Writer, DeadlineIo, and tls.Client(s).
            const s_read_len: usize = if (proxy_secure or target_secure) tls_min_buf_len else plain_read_buf_len;
            const s_write_len: usize = if (proxy_secure and target_secure)
                tls_min_buf_len * 2
            else if (proxy_secure or target_secure)
                tls_min_buf_len
            else
                plain_write_buf_len;

            const s_read_buf = try allocator.alloc(u8, s_read_len);
            errdefer allocator.free(s_read_buf);
            const s_write_buf = try allocator.alloc(u8, s_write_len);
            errdefer allocator.free(s_write_buf);

            const st = try allocator.create(State);
            st.* = .{
                .allocator = allocator,
                .io = io,
                .deadline_io = net_util.DeadlineIo.init(io, options.connect_timeout_ms),
                .stream = stream,
                .stream_reader = undefined,
                .stream_writer = undefined,
                .stream_read_buf = s_read_buf,
                .stream_write_buf = s_write_buf,
            };
            const stream_io = st.deadline_io.io();
            st.stream_reader = stream.reader(stream_io, s_read_buf);
            st.stream_writer = stream.writer(stream_io, s_write_buf);
            break :state_blk st;
        };
        errdefer state.destroy();
        errdefer if (options.on_socket_clear_fn) |clear_cb| {
            clear_cb(options.on_socket_ctx);
        };

        return finishConnect(state, &parsed, if (parsed_proxy) |*p| p else null, options);
    }

    fn finishConnect(
        state: *State,
        target: *const ParsedUrl,
        proxy: ?*const ParsedProxy,
        options: ConnectOptions,
    ) !WsClient {
        const allocator = state.allocator;
        const io = state.io;
        const target_host = target.host();
        const target_port = target.port;

        // 1. Proxy tunnel (CONNECT) if configured.
        if (proxy) |p| {
            if (p.secure) {
                if (comptime build_options.enable_tls) {
                    const ca_cache = net_util.sharedCaBundleCache();
                    const ca_alloc = net_util.sharedCaAllocator();
                    const now = try ca_cache.ensureLoaded(ca_alloc, io);
                    const read_len: usize = if (target.secure) tls_nested_read_buf_len else tls_read_buf_len;
                    const write_len: usize = if (target.secure) tls_min_buf_len else tls_write_buf_len;

                    state.proxy_tls_read_buf = try allocator.alloc(u8, read_len);
                    state.proxy_tls_write_buf = try allocator.alloc(u8, write_len);

                    var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
                    io.random(&entropy);

                    state.proxy_tls = std.crypto.tls.Client.init(
                        &state.stream_reader.interface,
                        &state.stream_writer.interface,
                        .{
                            .host = .{ .explicit = p.host() },
                            .ca = .{ .bundle = .{
                                .gpa = ca_alloc,
                                .io = io,
                                .lock = &ca_cache.rwlock,
                                .bundle = &ca_cache.bundle,
                            } },
                            .read_buffer = state.proxy_tls_read_buf,
                            .write_buffer = state.proxy_tls_write_buf,
                            .entropy = &entropy,
                            .realtime_now = now,
                            .allow_truncation_attacks = true,
                        },
                    ) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        else => return error.TlsInitializationFailed,
                    };
                } else {
                    return error.TlsDisabled;
                }
            }

            try sendConnectTunnel(state, target_host, target_port, target.is_ipv6, p, options.handshake_err_out);
        }

        // 2. Target TLS handshake if `wss://` or `https://`.
        if (target.secure) {
            if (comptime build_options.enable_tls) {
                const ca_cache = net_util.sharedCaBundleCache();
                const ca_alloc = net_util.sharedCaAllocator();
                const now = try ca_cache.ensureLoaded(ca_alloc, io);
                state.target_tls_read_buf = try allocator.alloc(u8, tls_read_buf_len);
                state.target_tls_write_buf = try allocator.alloc(u8, tls_write_buf_len);

                const underlying_reader: *Io.Reader = if (state.proxy_tls) |*pt|
                    &pt.reader
                else
                    &state.stream_reader.interface;
                const underlying_writer: *Io.Writer = if (state.proxy_tls) |*pt|
                    &pt.writer
                else
                    &state.stream_writer.interface;

                var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
                io.random(&entropy);

                state.target_tls = std.crypto.tls.Client.init(
                    underlying_reader,
                    underlying_writer,
                    .{
                        .host = .{ .explicit = target_host },
                        .ca = .{ .bundle = .{
                            .gpa = ca_alloc,
                            .io = io,
                            .lock = &ca_cache.rwlock,
                            .bundle = &ca_cache.bundle,
                        } },
                        .read_buffer = state.target_tls_read_buf,
                        .write_buffer = state.target_tls_write_buf,
                        .entropy = &entropy,
                        .realtime_now = now,
                        .allow_truncation_attacks = true,
                    },
                ) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => return error.TlsInitializationFailed,
                };
            } else {
                return error.TlsDisabled;
            }
        }

        // 3. RFC 6455 HTTP/1.1 WebSocket Upgrade handshake.
        try performWebSocketHandshake(state, target, options.headers, options.handshake_err_out);

        // Clear any connect/handshake deadline before returning the live socket.
        state.deadline_io.reset(0);

        return .{ .state = state };
    }

    /// Underlying socket handle (`std.posix.fd_t`) so a caller / `SocketGuard` can track or abort it.
    pub fn socketHandle(self: *const WsClient) std.posix.fd_t {
        return self.state.stream.socket.handle;
    }

    /// Returns true if decrypted plaintext, a complete buffered TLS record, or a pending
    /// `close_notify` is already resident in user-space buffers (so `poll()` on the socket fd
    /// must be skipped to avoid stalling on an empty kernel recv buffer).
    pub fn hasBufferedReadData(self: *const WsClient) bool {
        const state = self.state;
        if (state.activeReader().buffered().len > 0) return true;
        if (comptime build_options.enable_tls) {
            if (state.target_tls) |*t| {
                if (t.received_close_notify) return true;
                if (state.proxy_tls) |*pt| {
                    if (pt.received_close_notify) return true;
                    if (hasCompleteTlsRecord(pt.reader.buffered())) return true;
                    return hasCompleteTlsRecord(state.stream_reader.interface.buffered());
                }
                return hasCompleteTlsRecord(state.stream_reader.interface.buffered());
            }
            if (state.proxy_tls) |*pt| {
                if (pt.received_close_notify) return true;
                return hasCompleteTlsRecord(state.stream_reader.interface.buffered());
            }
        }
        return false;
    }

    /// Idempotent, thread-safe shutdown + close of the underlying socket.
    /// Safe to call from another thread while `recvText` is blocked; calling `close`
    /// shuts down both directions and wakes the blocked reader cleanly with `error.Closed`.
    pub fn close(self: *WsClient) void {
        self.state.close();
    }

    /// Close the connection (if not already closed) and free all internal buffers and TLS state.
    /// Must only be called after any concurrent threads using `WsClient` have exited.
    pub fn deinit(self: *WsClient) void {
        self.state.destroy();
        self.* = undefined;
    }

    /// Masked RFC 6455 text frame send (`opcode = 0x1`, `FIN = 1`).
    /// For `wss://`, callers MUST serialize `sendText` and `recvText*` onto one I/O owner thread
    /// (e.g. via `recvTextWakeable` + wakeup pipe) to prevent concurrent TLS 1.3 `KeyUpdate` races.
    pub fn sendText(self: *WsClient, payload: []const u8) !void {
        try self.sendFrame(0x1, payload);
    }

    /// Send a masked RFC 6455 text frame bounded by `timeout_ms` (0 = no write timeout).
    pub fn sendTextWithTimeout(self: *WsClient, payload: []const u8, timeout_ms: u32) !void {
        if (timeout_ms > 0) {
            self.state.deadline_io.reset(timeout_ms);
            defer self.state.deadline_io.reset(0);
            try self.sendFrame(0x1, payload);
            return;
        }
        try self.sendFrame(0x1, payload);
    }

    /// Send a masked RFC 6455 frame with `FIN = 1` and the given `opcode`.
    /// On any partial write/flush failure, closes the socket immediately so mid-frame state
    /// cannot corrupt subsequent writes or pongs.
    fn sendFrame(self: *WsClient, opcode: u4, payload: []const u8) !void {
        const state = self.state;
        const io = state.io;

        var hdr: [14]u8 = undefined;
        hdr[0] = 0x80 | @as(u8, opcode);
        var hdr_len: usize = 2;
        if (payload.len < 126) {
            hdr[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len < 65536) {
            hdr[1] = 0x80 | 126;
            std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
            hdr_len = 4;
        } else {
            hdr[1] = 0x80 | 127;
            std.mem.writeInt(u64, hdr[2..10], @intCast(payload.len), .big);
            hdr_len = 10;
        }

        var mask: [4]u8 = undefined;
        io.random(&mask);
        @memcpy(hdr[hdr_len..][0..4], &mask);
        hdr_len += 4;

        if (!state.acquireFd()) return error.Closed;
        defer state.releaseFd();

        try state.send_mutex.lock(io);
        defer state.send_mutex.unlock(io);

        if (state.isClosed()) return error.Closed;

        const w = state.activeWriter();
        w.writeAll(hdr[0..hdr_len]) catch {
            state.close();
            return error.Closed;
        };

        // Stream masked payload in stack chunks (8192 is a multiple of 4 so mask alignment resets cleanly).
        var chunk_buf: [8192]u8 = undefined;
        var off: usize = 0;
        while (off < payload.len) {
            const n = @min(chunk_buf.len, payload.len - off);
            maskBytes(chunk_buf[0..n], payload[off .. off + n], mask);
            w.writeAll(chunk_buf[0..n]) catch {
                state.close();
                return error.Closed;
            };
            off += n;
        }

        state.flushWriter() catch {
            state.close();
            return error.Closed;
        };
    }

    /// Receive the next complete RFC 6455 text message, reassembling fragmented continuation frames.
    /// Automatically replies with `pong` (`0xA`) to incoming `ping` (`0x9`) frames, ignores `pong` (`0xA`)
    /// frames, skips binary messages, and returns `error.Closed` on `close` (`0x8`), EOF, or `close()`.
    pub fn recvText(self: *WsClient, allocator: Allocator) ![]u8 {
        return self.recvTextWakeable(allocator, null, 0, null);
    }

    /// Single-threaded wakeable receive with optional `wakeup_fd` (for live steering / cancellation
    /// without cross-thread TLS writes) and per-frame `idle_timeout_ms` (0 = none).
    /// Always drains already-buffered TLS/stream bytes before calling `poll()`.
    pub fn recvTextWakeable(
        self: *WsClient,
        allocator: Allocator,
        wakeup_fd: ?std.posix.fd_t,
        idle_timeout_ms: u32,
        on_wakeup: ?WakeupCallback,
    ) ![]u8 {
        var message: std.ArrayList(u8) = .empty;
        errdefer message.deinit(allocator);
        _ = try self.recvTextWakeableInto(allocator, &message, wakeup_fd, idle_timeout_ms, on_wakeup);
        return message.toOwnedSlice(allocator);
    }

    /// Zero-per-frame-allocation variant of `recvTextWakeable` that reuses caller-owned `out_buf`
    /// across frames and returns a borrowed slice (`out_buf.items`) valid until the next call.
    pub fn recvTextWakeableInto(
        self: *WsClient,
        allocator: Allocator,
        out_buf: *std.ArrayList(u8),
        wakeup_fd: ?std.posix.fd_t,
        idle_timeout_ms: u32,
        on_wakeup: ?WakeupCallback,
    ) ![]const u8 {
        const state = self.state;
        if (!state.acquireFd()) return error.Closed;
        defer state.releaseFd();

        var deadline_ns: ?i96 = if (idle_timeout_ms > 0)
            Io.Clock.awake.now(state.io).nanoseconds + @as(i96, idle_timeout_ms) * std.time.ns_per_ms
        else
            null;
        if (idle_timeout_ms > 0) {
            state.deadline_io.setDeadlineNs(deadline_ns);
        }
        defer if (idle_timeout_ms > 0) state.deadline_io.setDeadlineNs(null);

        out_buf.clearRetainingCapacity();
        errdefer out_buf.clearRetainingCapacity();

        var in_fragment = false;
        var msg_opcode: u4 = 0;
        var frame_count: u32 = 0;

        while (true) {
            var head2: [2]u8 = undefined;
            try self.readExactWakeable(&head2, wakeup_fd, idle_timeout_ms, &deadline_ns, on_wakeup);

            // RFC 6455 Section 5.2: RSV1-3 MUST be 0 when no extensions are negotiated.
            if ((head2[0] & 0x70) != 0) return error.ProtocolError;

            const fin = (head2[0] & 0x80) != 0;
            const op: u4 = @truncate(head2[0] & 0x0F);
            const masked = (head2[1] & 0x80) != 0;
            var payload_len: u64 = head2[1] & 0x7F;

            if (payload_len == 126) {
                var ext2: [2]u8 = undefined;
                try self.readExactWakeable(&ext2, wakeup_fd, idle_timeout_ms, &deadline_ns, on_wakeup);
                payload_len = std.mem.readInt(u16, &ext2, .big);
            } else if (payload_len == 127) {
                var ext8: [8]u8 = undefined;
                try self.readExactWakeable(&ext8, wakeup_fd, idle_timeout_ms, &deadline_ns, on_wakeup);
                payload_len = std.mem.readInt(u64, &ext8, .big);
                if ((payload_len & (@as(u64, 1) << 63)) != 0) return error.ProtocolError;
            }

            var mask_key: [4]u8 = undefined;
            if (masked) {
                try self.readExactWakeable(&mask_key, wakeup_fd, idle_timeout_ms, &deadline_ns, on_wakeup);
            }

            // Control frames (0x8..0xF) may be interleaved between fragments and MUST NOT be fragmented.
            if (op >= 0x8) {
                if (!fin or payload_len > 125) return error.ProtocolError;
                const ctrl_len: usize = @intCast(payload_len);
                var ctrl_buf: [125]u8 = undefined;
                const ctrl = ctrl_buf[0..ctrl_len];
                if (ctrl_len > 0) {
                    try self.readExactWakeable(ctrl, wakeup_fd, idle_timeout_ms, &deadline_ns, on_wakeup);
                    if (masked) unmaskInPlace(ctrl, mask_key);
                }

                frame_count += 1;
                if (frame_count > max_frames_per_message) return error.ProtocolError;

                switch (op) {
                    0x9 => {
                        // Ping: reply with Pong carrying identical payload and continue reading.
                        try self.sendFrame(0xA, ctrl);
                        continue;
                    },
                    0xA => {
                        // Pong: ignore and continue reading.
                        continue;
                    },
                    0x8 => {
                        // Close frame.
                        return error.Closed;
                    },
                    else => return error.ProtocolError,
                }
            }

            // Data frames: 0x0 (continuation), 0x1 (text), 0x2 (binary).
            if (payload_len > max_frame_payload_bytes) return error.FrameTooLarge;
            const frame_len: usize = @intCast(payload_len);

            switch (op) {
                0x1, 0x2 => {
                    if (in_fragment) return error.ProtocolError;
                    msg_opcode = op;
                    in_fragment = !fin;
                },
                0x0 => {
                    if (!in_fragment) return error.ProtocolError;
                    if (fin) in_fragment = false;
                },
                else => return error.ProtocolError,
            }

            frame_count += 1;
            if (frame_count > max_frames_per_message) return error.ProtocolError;

            if (msg_opcode == 0x1) {
                if (frame_len > max_message_bytes -| out_buf.items.len) return error.FrameTooLarge;
                const start = out_buf.items.len;
                try out_buf.resize(allocator, start + frame_len);
                const dest = out_buf.items[start..];
                if (frame_len > 0) {
                    try self.readExactWakeable(dest, wakeup_fd, idle_timeout_ms, &deadline_ns, on_wakeup);
                    if (masked) unmaskInPlace(dest, mask_key);
                }
                if (fin) {
                    return out_buf.items;
                }
            } else {
                // Binary frame: discard payload and keep waiting for next text frame.
                var discard_buf: [4096]u8 = undefined;
                var rem = frame_len;
                while (rem > 0) {
                    const n = @min(discard_buf.len, rem);
                    try self.readExactWakeable(discard_buf[0..n], wakeup_fd, idle_timeout_ms, &deadline_ns, on_wakeup);
                    rem -= n;
                }
            }
        }
    }

    fn refreshDeadline(state: *State, idle_timeout_ms: u32, deadline_ns: *?i96) void {
        if (idle_timeout_ms == 0) return;
        const now_ns = Io.Clock.awake.now(state.io).nanoseconds;
        const new_dl = now_ns + @as(i96, idle_timeout_ms) * std.time.ns_per_ms;
        deadline_ns.* = new_dl;
        state.deadline_io.setDeadlineNs(new_dl);
    }

    const PollWakeResult = enum { socket_ready, wakeup_ready, timed_out };

    fn pollForReadOrWakeup(
        self: *WsClient,
        wakeup_fd: ?std.posix.fd_t,
        deadline_ns_opt: ?i96,
    ) PollWakeResult {
        if (comptime !is_posix_sockets) return .socket_ready;
        if (wakeup_fd == null and deadline_ns_opt == null) return .socket_ready;

        const state = self.state;
        const sock_fd = state.stream.socket.handle;

        while (true) {
            if (state.isClosed()) return .socket_ready;
            var poll_ms: i32 = -1;
            if (deadline_ns_opt) |deadline_ns| {
                const now_ns = Io.Clock.awake.now(state.io).nanoseconds;
                if (now_ns >= deadline_ns) return .timed_out;
                const rem_ns = deadline_ns - now_ns;
                const rem_ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                poll_ms = @intCast(@min(rem_ms, @as(i96, std.math.maxInt(i32))));
            }

            if (wakeup_fd) |wfd| {
                var pfds = [_]std.posix.pollfd{
                    .{ .fd = sock_fd, .events = std.posix.POLL.IN, .revents = 0 },
                    .{ .fd = wfd, .events = std.posix.POLL.IN, .revents = 0 },
                };
                const rc = std.posix.poll(&pfds, poll_ms) catch return .socket_ready;
                if (rc == 0) {
                    if (deadline_ns_opt) |deadline_ns| {
                        if (Io.Clock.awake.now(state.io).nanoseconds >= deadline_ns) return .timed_out;
                    }
                    continue;
                }
                if ((pfds[1].revents & std.posix.POLL.IN) != 0) return .wakeup_ready;
                if ((pfds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                    return .socket_ready;
                }
                if ((pfds[1].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                    return .wakeup_ready;
                }
            } else {
                var pfds = [_]std.posix.pollfd{
                    .{ .fd = sock_fd, .events = std.posix.POLL.IN, .revents = 0 },
                };
                const rc = std.posix.poll(&pfds, poll_ms) catch return .socket_ready;
                if (rc == 0) {
                    if (deadline_ns_opt) |deadline_ns| {
                        if (Io.Clock.awake.now(state.io).nanoseconds >= deadline_ns) return .timed_out;
                    }
                    continue;
                }
                return .socket_ready;
            }
        }
    }

    fn readExactWakeable(
        self: *WsClient,
        buf: []u8,
        wakeup_fd: ?std.posix.fd_t,
        idle_timeout_ms: u32,
        deadline_ns: *?i96,
        on_wakeup: ?WakeupCallback,
    ) anyerror!void {
        if (buf.len == 0) return;
        const state = self.state;
        const r = state.activeReader();
        var off: usize = 0;

        while (off < buf.len) {
            const avail = r.buffered();
            if (avail.len > 0) {
                const n = @min(avail.len, buf.len - off);
                @memcpy(buf[off .. off + n], avail[0..n]);
                r.toss(n);
                off += n;
                continue;
            }

            // CRITICAL: Only poll the kernel socket when NO plaintext or complete TLS record
            // is already resident in user-space buffers.
            if (!self.hasBufferedReadData()) {
                switch (self.pollForReadOrWakeup(wakeup_fd, deadline_ns.*)) {
                    .wakeup_ready => {
                        if (on_wakeup) |cb| {
                            try cb.func(cb.ctx, self);
                        }
                        if (state.isClosed()) return error.Closed;
                        continue;
                    },
                    .timed_out => return error.ConnectionTimedOut,
                    .socket_ready => {},
                }
            }

            if (state.isClosed()) return error.Closed;

            // Perform a single underlying read / TLS record decrypt so post-handshake TLS
            // records (e.g. NewSessionTicket / KeyUpdate) return control cleanly to the poll loop.
            r.fillMore() catch |err| return mapReadError(state, err);
            if (idle_timeout_ms > 0) refreshDeadline(state, idle_timeout_ms, deadline_ns);
        }
    }
};

fn hasCompleteTlsRecord(buf: []const u8) bool {
    if (comptime !build_options.enable_tls) return false;
    if (buf.len < 5) return false;
    const record_len = std.mem.readInt(u16, buf[3..5], .big);
    if (record_len > std.crypto.tls.max_ciphertext_len) return true;
    return buf.len >= 5 + @as(usize, record_len);
}

fn mapReadError(state: *const WsClient.State, err: Io.Reader.Error) anyerror {
    return switch (err) {
        error.EndOfStream => error.Closed,
        error.ReadFailed => {
            if (state.isClosed()) return error.Closed;
            if (comptime build_options.enable_tls) {
                if (state.target_tls) |*t| {
                    if (t.read_err) |te| {
                        return if (te == error.TlsConnectionTruncated) error.Closed else te;
                    }
                }
                if (state.proxy_tls) |*p| {
                    if (p.read_err) |pe| {
                        return if (pe == error.TlsConnectionTruncated) error.Closed else pe;
                    }
                }
            }
            if (state.stream_reader.err) |se| switch (se) {
                error.ConnectionTimedOut => return error.ConnectionTimedOut,
                error.ConnectionResetByPeer,
                error.SocketUnconnected,
                => return error.Closed,
                else => return se,
            };
            return error.Closed;
        },
    };
}

/// Compute `Sec-WebSocket-Accept = Base64(SHA-1(key + WS_GUID))` per RFC 6455 Section 1.3.
pub fn computeAcceptKey(sec_ws_key: []const u8, out_buf: *[28]u8) []const u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(sec_ws_key);
    sha.update(WS_GUID);
    const digest = sha.finalResult();
    return std.base64.standard.Encoder.encode(out_buf, &digest);
}

// ============================================================================
// URL & Proxy Resolution
// ============================================================================

const ParsedUrl = struct {
    scheme: []const u8,
    secure: bool,
    host_buf: [Io.net.HostName.max_len + 2]u8 = undefined,
    host_len: usize = 0,
    port: u16,
    explicit_port: bool,
    is_ipv6: bool,
    path: []const u8,
    query: ?[]const u8,

    fn host(self: *const ParsedUrl) []const u8 {
        return self.host_buf[0..self.host_len];
    }
};

fn parseWsUrl(url: []const u8) WsError!ParsedUrl {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;
    const secure = if (std.ascii.eqlIgnoreCase(uri.scheme, "wss") or std.ascii.eqlIgnoreCase(uri.scheme, "https"))
        true
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "ws") or std.ascii.eqlIgnoreCase(uri.scheme, "http"))
        false
    else
        return error.UnsupportedScheme;

    const host_comp = uri.host orelse return error.InvalidUrl;
    var tmp_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const raw_host = host_comp.toRaw(&tmp_buf) catch return error.InvalidUrl;
    const stripped = stripIpv6Brackets(raw_host);
    if (stripped.host.len == 0 or stripped.host.len > tmp_buf.len) return error.InvalidUrl;

    const default_port: u16 = if (secure) 443 else 80;
    const raw_path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    const query_str: ?[]const u8 = if (uri.query) |q| switch (q) {
        .raw => |s| if (s.len > 0) s else null,
        .percent_encoded => |s| if (s.len > 0) s else null,
    } else null;

    var out: ParsedUrl = .{
        .scheme = uri.scheme,
        .secure = secure,
        .port = uri.port orelse default_port,
        .explicit_port = uri.port != null,
        .is_ipv6 = stripped.is_ipv6,
        .path = if (raw_path.len == 0) "/" else raw_path,
        .query = query_str,
    };
    @memcpy(out.host_buf[0..stripped.host.len], stripped.host);
    out.host_len = stripped.host.len;
    return out;
}

const ParsedProxy = struct {
    secure: bool,
    host_buf: [Io.net.HostName.max_len + 2]u8 = undefined,
    host_len: usize = 0,
    port: u16,
    user: ?std.Uri.Component,
    password: ?std.Uri.Component,

    fn host(self: *const ParsedProxy) []const u8 {
        return self.host_buf[0..self.host_len];
    }
};

fn parseProxyUrl(proxy_url: []const u8) WsError!ParsedProxy {
    const uri = std.Uri.parse(proxy_url) catch return error.InvalidUrl;
    const secure = if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
        true
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "http"))
        false
    else
        return error.UnsupportedScheme;

    const host_comp = uri.host orelse return error.InvalidUrl;
    var tmp_buf: [Io.net.HostName.max_len + 2]u8 = undefined;
    const raw_host = host_comp.toRaw(&tmp_buf) catch return error.InvalidUrl;
    const stripped = stripIpv6Brackets(raw_host);
    if (stripped.host.len == 0 or stripped.host.len > tmp_buf.len) return error.InvalidUrl;

    var out: ParsedProxy = .{
        .secure = secure,
        .port = uri.port orelse (if (secure) @as(u16, 443) else @as(u16, 8080)),
        .user = uri.user,
        .password = uri.password,
    };
    @memcpy(out.host_buf[0..stripped.host.len], stripped.host);
    out.host_len = stripped.host.len;
    return out;
}

fn stripIpv6Brackets(raw_host: []const u8) struct { host: []const u8, is_ipv6: bool } {
    if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']') {
        return .{ .host = raw_host[1 .. raw_host.len - 1], .is_ipv6 = true };
    }
    return .{
        .host = raw_host,
        .is_ipv6 = std.mem.indexOfScalar(u8, raw_host, ':') != null,
    };
}

/// Format `host:port` (or `[ipv6]:port` for IPv6 literals) for HTTP `CONNECT` authority.
pub fn formatAuthority(buf: []u8, host: []const u8, port: u16) ![]const u8 {
    if (std.mem.indexOfScalar(u8, host, ':') != null) {
        return std.fmt.bufPrint(buf, "[{s}]:{d}", .{ host, port });
    }
    return std.fmt.bufPrint(buf, "{s}:{d}", .{ host, port });
}

/// Return true if `host` (and optional `port`) should bypass proxies due to loopback or `NO_PROXY`/`no_proxy`.
pub fn isProxyBypassed(environ_map: ?*const std.process.Environ.Map, host: []const u8, port: u16) bool {
    if (host.len == 0) return true;
    return net_util.shouldBypassProxyFromEnv(host, port, environ_map);
}

/// Resolve the HTTP(S) proxy URL for `(scheme, host, port)` from `environ_map`,
/// respecting loopback and `NO_PROXY`/`no_proxy` bypass rules.
pub fn resolveProxyUrl(
    environ_map: ?*const std.process.Environ.Map,
    scheme: []const u8,
    host: []const u8,
    port: u16,
) ?[]const u8 {
    if (isProxyBypassed(environ_map, host, port)) return null;
    const em = environ_map orelse return null;

    const is_secure = std.ascii.eqlIgnoreCase(scheme, "wss") or std.ascii.eqlIgnoreCase(scheme, "https");
    const proxy = if (is_secure)
        getNonEmptyEnv(em, &.{ "https_proxy", "HTTPS_PROXY", "http_proxy", "HTTP_PROXY" })
    else
        getNonEmptyEnv(em, &.{ "http_proxy", "HTTP_PROXY" });

    const url = proxy orelse return null;
    if (startsWithIgnoreCase(url, "http://") or startsWithIgnoreCase(url, "https://")) {
        return url;
    }
    return null;
}

fn getNonEmptyEnv(em: *const std.process.Environ.Map, names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        if (em.get(name)) |val| {
            const trimmed = std.mem.trim(u8, val, " \t");
            if (trimmed.len > 0) return trimmed;
        }
    }
    return null;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn connectTcp(io: Io, host: []const u8, port: u16, timeout_ms: u32) !Io.net.Stream {
    const use_dl = (comptime is_posix_sockets) and timeout_ms > 0;
    var dl: net_util.DeadlineIo = if (use_dl) net_util.DeadlineIo.init(io, timeout_ms) else undefined;
    const dial_io: Io = if (use_dl) dl.io() else io;
    const stream = if (Io.net.IpAddress.resolve(dial_io, host, port)) |ip_addr|
        ip_addr.connect(dial_io, .{ .mode = .stream, .protocol = .tcp, .timeout = .none }) catch |err| {
            if (use_dl and dl.timed_out) return error.ConnectionTimedOut;
            return err;
        }
    else |_| blk: {
        const host_name = Io.net.HostName.init(host) catch return error.InvalidUrl;
        break :blk host_name.connect(dial_io, port, .{ .mode = .stream, .protocol = .tcp, .timeout = .none }) catch |err| {
            if (use_dl and dl.timed_out) return error.ConnectionTimedOut;
            return err;
        };
    };
    setTcpNoDelay(stream.socket.handle);
    return stream;
}

// ============================================================================
// HTTP CONNECT Proxy Tunnel & RFC 6455 Upgrade Handshake
// ============================================================================

fn sendConnectTunnel(
    state: *WsClient.State,
    target_host: []const u8,
    target_port: u16,
    target_is_ipv6: bool,
    proxy: *const ParsedProxy,
    handshake_err_out: ?*?HandshakeFailure,
) !void {
    const allocator = state.allocator;

    var auth_buf: [Io.net.HostName.max_len + 16]u8 = undefined;
    const authority = if (target_is_ipv6)
        try std.fmt.bufPrint(&auth_buf, "[{s}]:{d}", .{ target_host, target_port })
    else
        try std.fmt.bufPrint(&auth_buf, "{s}:{d}", .{ target_host, target_port });

    var req_buf: Io.Writer.Allocating = .init(allocator);
    defer req_buf.deinit();
    const rw = &req_buf.writer;

    try rw.print("CONNECT {s} HTTP/1.1\r\nHost: {s}\r\n", .{ authority, authority });

    if (proxy.user != null or proxy.password != null) {
        var cred_buf: Io.Writer.Allocating = .init(allocator);
        defer cred_buf.deinit();
        if (proxy.user) |u| try u.formatRaw(&cred_buf.writer);
        try cred_buf.writer.writeByte(':');
        if (proxy.password) |pw| try pw.formatRaw(&cred_buf.writer);

        const raw_creds = cred_buf.written();
        const b64_len = std.base64.standard.Encoder.calcSize(raw_creds.len);
        const b64_buf = try allocator.alloc(u8, b64_len);
        defer allocator.free(b64_buf);
        const encoded = std.base64.standard.Encoder.encode(b64_buf, raw_creds);
        try rw.print("Proxy-Authorization: Basic {s}\r\n", .{encoded});
    }
    try rw.writeAll("\r\n");

    const w = state.activeWriter();
    w.writeAll(req_buf.written()) catch return error.Closed;
    state.flushWriter() catch return error.Closed;

    // Read 1 byte at a time until `\r\n\r\n` so zero tunnel payload bytes are over-read.
    var resp_head: std.ArrayList(u8) = .empty;
    defer resp_head.deinit(allocator);

    const stream_io = state.deadline_io.io();
    while (!std.mem.endsWith(u8, resp_head.items, "\r\n\r\n")) {
        const byte: u8 = if (comptime build_options.enable_tls) blk: {
            if (state.proxy_tls) |*pt| {
                break :blk pt.reader.takeByte() catch |err| return mapReadError(state, err);
            }
            var one: [1]u8 = undefined;
            var vecs = [_][]u8{&one};
            const n = state.stream.read(stream_io, &vecs) catch |err| {
                if (err == error.ConnectionTimedOut) return error.ConnectionTimedOut;
                return error.Closed;
            };
            if (n == 0) return error.Closed;
            break :blk one[0];
        } else blk: {
            var one: [1]u8 = undefined;
            var vecs = [_][]u8{&one};
            const n = state.stream.read(stream_io, &vecs) catch |err| {
                if (err == error.ConnectionTimedOut) return error.ConnectionTimedOut;
                return error.Closed;
            };
            if (n == 0) return error.Closed;
            break :blk one[0];
        };
        try resp_head.append(allocator, byte);
        if (resp_head.items.len > max_handshake_header_bytes) {
            return error.Closed;
        }
    }

    const head_bytes = resp_head.items[0 .. resp_head.items.len - 4];
    const first_line_end = std.mem.indexOf(u8, head_bytes, "\r\n") orelse head_bytes.len;
    const first_line = head_bytes[0..first_line_end];
    const status = parseHttpStatusCode(first_line);

    if (status != 200) {
        if (handshake_err_out) |out| {
            var retry_after: ?[]u8 = null;
            errdefer if (retry_after) |ra| allocator.free(ra);

            if (first_line_end + 2 <= head_bytes.len) {
                var lines = std.mem.splitSequence(u8, head_bytes[first_line_end + 2 ..], "\r\n");
                while (lines.next()) |line| {
                    const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                    const name = std.mem.trim(u8, line[0..colon], " \t");
                    const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                    if (std.ascii.eqlIgnoreCase(name, "retry-after") and val.len > 0 and retry_after == null) {
                        retry_after = try allocator.dupe(u8, val);
                    }
                }
            }

            const body = try allocator.dupe(u8, first_line);
            out.* = .{
                .status = if (status != 0) status else 502,
                .body = body,
                .retry_after = retry_after,
            };
        }
        return error.HandshakeFailed;
    }
}

fn isValidWsHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c == ':' or c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

fn isValidWsHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

fn performWebSocketHandshake(
    state: *WsClient.State,
    target: *const ParsedUrl,
    headers: []const Header,
    handshake_err_out: ?*?HandshakeFailure,
) !void {
    const allocator = state.allocator;
    const io = state.io;

    for (headers) |h| {
        if (!isValidWsHeaderName(h.name) or !isValidWsHeaderValue(h.value)) {
            return error.InvalidHandshake;
        }
    }

    var raw_key: [16]u8 = undefined;
    io.random(&raw_key);
    var key_buf: [std.base64.standard.Encoder.calcSize(16)]u8 = undefined;
    const sec_ws_key = std.base64.standard.Encoder.encode(&key_buf, &raw_key);

    var req_buf: Io.Writer.Allocating = .init(allocator);
    defer req_buf.deinit();
    const rw = &req_buf.writer;

    if (target.query) |q| {
        try rw.print("GET {s}?{s} HTTP/1.1\r\n", .{ target.path, q });
    } else {
        try rw.print("GET {s} HTTP/1.1\r\n", .{target.path});
    }

    const host = target.host();
    if (target.explicit_port) {
        if (target.is_ipv6) {
            try rw.print("Host: [{s}]:{d}\r\n", .{ host, target.port });
        } else {
            try rw.print("Host: {s}:{d}\r\n", .{ host, target.port });
        }
    } else if (target.is_ipv6) {
        try rw.print("Host: [{s}]\r\n", .{host});
    } else {
        try rw.print("Host: {s}\r\n", .{host});
    }

    try rw.print(
        "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n",
        .{sec_ws_key},
    );

    for (headers) |h| {
        try rw.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    try rw.writeAll("\r\n");

    const w = state.activeWriter();
    w.writeAll(req_buf.written()) catch return error.Closed;
    state.flushWriter() catch return error.Closed;

    // Read HTTP response header block up to `\r\n\r\n`. Because `r` is buffered, `takeByte()`
    // stops cleanly at the exact header boundary, leaving body/frame bytes in `r`'s buffer.
    const r = state.activeReader();
    var resp_head: std.ArrayList(u8) = .empty;
    defer resp_head.deinit(allocator);

    while (!std.mem.endsWith(u8, resp_head.items, "\r\n\r\n")) {
        const b = r.takeByte() catch |err| return mapReadError(state, err);
        try resp_head.append(allocator, b);
        if (resp_head.items.len > max_handshake_header_bytes) {
            return error.InvalidHandshake;
        }
    }

    const head_bytes = resp_head.items[0 .. resp_head.items.len - 4];
    const first_line_end = std.mem.indexOf(u8, head_bytes, "\r\n") orelse head_bytes.len;
    const first_line = head_bytes[0..first_line_end];
    const status = parseHttpStatusCode(first_line);

    var sec_accept: ?[]const u8 = null;
    var content_length: ?usize = null;
    var is_chunked = false;
    var connection_close = false;
    var retry_after_hdr: ?[]const u8 = null;

    if (first_line_end + 2 <= head_bytes.len) {
        var lines = std.mem.splitSequence(u8, head_bytes[first_line_end + 2 ..], "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
                sec_accept = val;
            } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                if (std.fmt.parseInt(u64, val, 10)) |cl| {
                    content_length = @intCast(@min(cl, max_handshake_err_body_bytes));
                } else |_| {}
            } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                if (core.errors.containsIgnoreCase(val, "chunked")) {
                    is_chunked = true;
                }
            } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
                if (core.errors.containsIgnoreCase(val, "close")) {
                    connection_close = true;
                }
            } else if (std.ascii.eqlIgnoreCase(name, "retry-after") and val.len > 0) {
                retry_after_hdr = val;
            }
        }
    }

    if (status != 101) {
        if (handshake_err_out) |out| {
            const body = try readHandshakeErrorBody(allocator, r, content_length, is_chunked, connection_close);
            errdefer allocator.free(body);
            const ra: ?[]u8 = if (retry_after_hdr) |v| try allocator.dupe(u8, v) else null;
            out.* = .{
                .status = status,
                .body = body,
                .retry_after = ra,
            };
        }
        return error.HandshakeFailed;
    }

    var expected_accept_buf: [28]u8 = undefined;
    const expected_accept = computeAcceptKey(sec_ws_key, &expected_accept_buf);
    if (sec_accept == null or !std.mem.eql(u8, sec_accept.?, expected_accept)) {
        return error.InvalidHandshake;
    }
}

fn readHandshakeLine(allocator: Allocator, r: *Io.Reader, out: *std.ArrayList(u8)) !bool {
    out.clearRetainingCapacity();
    while (out.items.len < 8192) {
        const b = r.takeByte() catch return false;
        if (b == '\n') {
            if (out.items.len > 0 and out.items[out.items.len - 1] == '\r') {
                out.items.len -= 1;
            }
            return true;
        }
        try out.append(allocator, b);
    }
    return false;
}

fn readHandshakeErrorBody(
    allocator: Allocator,
    r: *Io.Reader,
    content_length: ?usize,
    is_chunked: bool,
    connection_close: bool,
) ![]u8 {
    if (is_chunked) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        while (true) {
            if (!try readHandshakeLine(allocator, r, &line)) break;
            const raw_sz = if (std.mem.indexOfScalar(u8, line.items, ';')) |semi| line.items[0..semi] else line.items;
            const sz_str = std.mem.trim(u8, raw_sz, " \t");
            const chunk_sz = std.fmt.parseInt(usize, sz_str, 16) catch break;
            if (chunk_sz == 0) break;
            var rem = chunk_sz;
            while (rem > 0) {
                var tmp: [4096]u8 = undefined;
                const want = @min(tmp.len, rem);
                const got = r.readSliceShort(tmp[0..want]) catch break;
                if (got == 0) {
                    rem = 0;
                    break;
                }
                const space = max_handshake_err_body_bytes -| out.items.len;
                const keep = @min(got, space);
                if (keep > 0) try out.appendSlice(allocator, tmp[0..keep]);
                rem -= got;
            }
            if (!try readHandshakeLine(allocator, r, &line)) break;
            if (out.items.len >= max_handshake_err_body_bytes) break;
        }
        return out.toOwnedSlice(allocator);
    }
    if (content_length) |want| {
        if (want == 0) return allocator.dupe(u8, "");
        const buf = try allocator.alloc(u8, want);
        errdefer allocator.free(buf);
        const got = r.readSliceShort(buf) catch return allocator.dupe(u8, "");
        if (got == want) return buf;
        const shrunk = try allocator.dupe(u8, buf[0..got]);
        allocator.free(buf);
        return shrunk;
    }
    if (connection_close) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        while (out.items.len < max_handshake_err_body_bytes) {
            const avail = r.peekGreedy(1) catch break;
            const keep = @min(avail.len, max_handshake_err_body_bytes - out.items.len);
            try out.appendSlice(allocator, avail[0..keep]);
            r.toss(keep);
        }
        return out.toOwnedSlice(allocator);
    }
    // No Content-Length or Connection: close: capture any already-buffered bytes without blocking.
    const buffered = r.buffered();
    const take_len = @min(buffered.len, max_handshake_err_body_bytes);
    const out = try allocator.dupe(u8, buffered[0..take_len]);
    r.toss(take_len);
    return out;
}

fn parseHttpStatusCode(status_line: []const u8) u16 {
    var it = std.mem.tokenizeAny(u8, status_line, " \t");
    _ = it.next() orelse return 0; // HTTP/1.1
    const code_str = it.next() orelse return 0;
    return std.fmt.parseInt(u16, code_str, 10) catch 0;
}

// ============================================================================
// RFC 6455 XOR Masking Helpers
// ============================================================================

fn maskBytes(dest: []u8, src: []const u8, mask: [4]u8) void {
    std.debug.assert(dest.len == src.len);
    const mask32: u32 = @bitCast(mask);
    var i: usize = 0;
    while (i + 4 <= src.len) : (i += 4) {
        const word: u32 = @bitCast(src[i..][0..4].*);
        dest[i..][0..4].* = @bitCast(word ^ mask32);
    }
    while (i < src.len) : (i += 1) {
        dest[i] = src[i] ^ mask[i & 3];
    }
}

fn unmaskInPlace(data: []u8, mask: [4]u8) void {
    const mask32: u32 = @bitCast(mask);
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        const word: u32 = @bitCast(data[i..][0..4].*);
        data[i..][0..4].* = @bitCast(word ^ mask32);
    }
    while (i < data.len) : (i += 1) {
        data[i] ^= mask[i & 3];
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

const TestFrame = struct {
    fin: bool,
    opcode: u4,
    masked: bool,
    payload: []u8,

    fn deinit(self: *TestFrame, allocator: Allocator) void {
        allocator.free(self.payload);
        self.* = undefined;
    }
};

fn testReadHttpRequestHead(allocator: Allocator, r: *Io.Reader) ![]u8 {
    var head: std.ArrayList(u8) = .empty;
    errdefer head.deinit(allocator);
    while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) {
        const b = try r.takeByte();
        try head.append(allocator, b);
    }
    return head.toOwnedSlice(allocator);
}

fn testExtractHeader(head: []const u8, want_name: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, head, "\r\n");
    var lines = std.mem.splitSequence(u8, trimmed, "\r\n");
    _ = lines.next(); // request line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, want_name)) return val;
    }
    return null;
}

fn testServerHandshake(allocator: Allocator, r: *Io.Reader, w: *Io.Writer) ![]u8 {
    const req = try testReadHttpRequestHead(allocator, r);
    errdefer allocator.free(req);

    const key = testExtractHeader(req, "Sec-WebSocket-Key") orelse return error.MissingKey;
    var accept_buf: [28]u8 = undefined;
    const accept = computeAcceptKey(key, &accept_buf);

    try w.print(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
        .{accept},
    );
    try w.flush();
    return req;
}

fn testServerReadFrame(allocator: Allocator, r: *Io.Reader) !TestFrame {
    var h2: [2]u8 = undefined;
    try r.readSliceAll(&h2);
    const fin = (h2[0] & 0x80) != 0;
    const opcode: u4 = @truncate(h2[0] & 0x0F);
    const masked = (h2[1] & 0x80) != 0;
    var len: u64 = h2[1] & 0x7F;
    if (len == 126) {
        var b2: [2]u8 = undefined;
        try r.readSliceAll(&b2);
        len = std.mem.readInt(u16, &b2, .big);
    } else if (len == 127) {
        var b8: [8]u8 = undefined;
        try r.readSliceAll(&b8);
        len = std.mem.readInt(u64, &b8, .big);
    }
    var mask: [4]u8 = undefined;
    if (masked) try r.readSliceAll(&mask);

    const payload = try allocator.alloc(u8, @intCast(len));
    errdefer allocator.free(payload);
    if (payload.len > 0) {
        try r.readSliceAll(payload);
        if (masked) unmaskInPlace(payload, mask);
    }
    return .{
        .fin = fin,
        .opcode = opcode,
        .masked = masked,
        .payload = payload,
    };
}

fn testServerWriteFrame(w: *Io.Writer, fin: bool, opcode: u4, payload: []const u8) !void {
    var hdr: [10]u8 = undefined;
    hdr[0] = (@as(u8, if (fin) 0x80 else 0x00)) | @as(u8, opcode);
    var hdr_len: usize = 2;
    if (payload.len < 126) {
        hdr[1] = @intCast(payload.len);
    } else if (payload.len < 65536) {
        hdr[1] = 126;
        std.mem.writeInt(u16, hdr[2..4], @intCast(payload.len), .big);
        hdr_len = 4;
    } else {
        hdr[1] = 127;
        std.mem.writeInt(u64, hdr[2..10], @intCast(payload.len), .big);
        hdr_len = 10;
    }
    try w.writeAll(hdr[0..hdr_len]);
    if (payload.len > 0) try w.writeAll(payload);
    try w.flush();
}

test "RFC 6455 Sec-WebSocket-Accept vector and authority/proxy helpers" {
    // RFC 6455 Section 1.3 exact example.
    var accept_buf: [28]u8 = undefined;
    const accept = computeAcceptKey("dGhlIHNhbXBsZSBub25jZQ==", &accept_buf);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", accept);

    // IPv4 vs IPv6 CONNECT authority formatting.
    var auth_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("api.openai.com:443", try formatAuthority(&auth_buf, "api.openai.com", 443));
    try std.testing.expectEqualStrings("[2001:db8::1]:443", try formatAuthority(&auth_buf, "2001:db8::1", 443));

    // Proxy environment lookup, NO_PROXY, and loopback bypass.
    const allocator = std.testing.allocator;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HTTP_PROXY", "http://proxy.corp:8080");
    try env.put("HTTPS_PROXY", "https://secproxy.corp:8443");
    try env.put("NO_PROXY", ".internal.corp, bypass.example:9000, *.local");

    // Loopback is always bypassed (including full 127.0.0.0/8).
    try std.testing.expect(resolveProxyUrl(&env, "wss", "127.0.0.1", 443) == null);
    try std.testing.expect(resolveProxyUrl(&env, "wss", "127.0.0.2", 443) == null);
    try std.testing.expect(resolveProxyUrl(&env, "wss", "127.255.255.254", 443) == null);
    try std.testing.expect(resolveProxyUrl(&env, "wss", "localhost", 443) == null);
    try std.testing.expect(resolveProxyUrl(&env, "wss", "::1", 443) == null);
    try std.testing.expect(resolveProxyUrl(&env, "wss", "[::1]", 443) == null);

    // NO_PROXY matches.
    try std.testing.expect(resolveProxyUrl(&env, "wss", "svc.internal.corp", 443) == null);
    try std.testing.expect(resolveProxyUrl(&env, "wss", "internal.corp", 443) == null);
    try std.testing.expect(resolveProxyUrl(&env, "ws", "bypass.example", 9000) == null);
    try std.testing.expectEqualStrings("http://proxy.corp:8080", resolveProxyUrl(&env, "ws", "bypass.example", 8080).?);
    try std.testing.expect(resolveProxyUrl(&env, "wss", "dev.local", 443) == null);

    // Scheme mapping (`https`/`wss` -> HTTPS_PROXY, `http`/`ws` -> HTTP_PROXY).
    try std.testing.expectEqualStrings("https://secproxy.corp:8443", resolveProxyUrl(&env, "wss", "api.openai.com", 443).?);
    try std.testing.expectEqualStrings("https://secproxy.corp:8443", resolveProxyUrl(&env, "https", "api.openai.com", 443).?);
    try std.testing.expectEqualStrings("http://proxy.corp:8080", resolveProxyUrl(&env, "ws", "api.openai.com", 80).?);
    try std.testing.expectEqualStrings("http://proxy.corp:8080", resolveProxyUrl(&env, "http", "api.openai.com", 80).?);
}

test "WebSocket handshake, custom headers, http->ws upgrade, and bidirectional text frames" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerCtx = struct {
        server: *Io.net.Server,
        io: Io,
        allocator: Allocator,

        fn run(ctx: @This()) !void {
            const conn = try ctx.server.accept(ctx.io);
            defer conn.close(ctx.io);

            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            const req = try testServerHandshake(ctx.allocator, &sr.interface, &sw.interface);
            defer ctx.allocator.free(req);

            try std.testing.expect(std.mem.startsWith(u8, req, "GET /v1/responses?mode=ws HTTP/1.1\r\n"));
            try std.testing.expectEqualStrings("Bearer tok-123", testExtractHeader(req, "Authorization").?);
            try std.testing.expectEqualStrings("websocket", testExtractHeader(req, "Upgrade").?);
            try std.testing.expectEqualStrings("13", testExtractHeader(req, "Sec-WebSocket-Version").?);

            var f1 = try testServerReadFrame(ctx.allocator, &sr.interface);
            defer f1.deinit(ctx.allocator);
            try std.testing.expect(f1.fin);
            try std.testing.expectEqual(@as(u4, 0x1), f1.opcode);
            try std.testing.expect(f1.masked); // RFC 6455 requires client frames to be masked.
            try std.testing.expectEqualStrings("{\"type\":\"response.create\"}", f1.payload);

            // Echo back an unmasked server text frame, then close frame.
            try testServerWriteFrame(&sw.interface, true, 0x1, "{\"type\":\"response.created\",\"id\":\"resp_1\"}");
            try testServerWriteFrame(&sw.interface, true, 0x8, &.{ 0x03, 0xe8 });
        }
    };

    var srv_future = try io.concurrent(ServerCtx.run, .{ServerCtx{
        .server = &server,
        .io = io,
        .allocator = allocator,
    }});

    // Use `http://` to verify automatic upgrade to `ws://`.
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1/responses?mode=ws", .{port});

    const hdrs = [_]Header{.{
        .name = @constCast("Authorization"),
        .value = @constCast("Bearer tok-123"),
    }};

    var ws = try WsClient.connect(allocator, io, url, .{ .headers = &hdrs });
    defer ws.deinit();

    // Verify socketHandle returns a valid fd with TCP_NODELAY enabled.
    try std.testing.expect(ws.socketHandle() >= 0);
    if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
        var val: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        const rc = std.posix.system.getsockopt(
            ws.socketHandle(),
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            std.mem.asBytes(&val).ptr,
            &len,
        );
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
        try std.testing.expect(val != 0);
    }

    try ws.sendText("{\"type\":\"response.create\"}");

    const msg = try ws.recvText(allocator);
    defer allocator.free(msg);
    try std.testing.expectEqualStrings("{\"type\":\"response.created\",\"id\":\"resp_1\"}", msg);

    // Server sent Close frame (0x8) -> recvText returns error.Closed.
    try std.testing.expectError(error.Closed, ws.recvText(allocator));

    try srv_future.await(io);
}

test "Fragmented server frames reassembly and interleaved server ping -> client pong" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerCtx = struct {
        server: *Io.net.Server,
        io: Io,
        allocator: Allocator,

        fn run(ctx: @This()) !void {
            const conn = try ctx.server.accept(ctx.io);
            defer conn.close(ctx.io);

            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            const req = try testServerHandshake(ctx.allocator, &sr.interface, &sw.interface);
            ctx.allocator.free(req);

            // Fragment 1: FIN=0, opcode=0x1
            try testServerWriteFrame(&sw.interface, false, 0x1, "{\"delta\":\"hel");
            // Unsolicited Pong (should be ignored cleanly mid-message).
            try testServerWriteFrame(&sw.interface, true, 0xA, "unsolicited");
            // Interleaved Ping mid-fragment: client must immediately reply with masked Pong.
            try testServerWriteFrame(&sw.interface, true, 0x9, "hb-42");

            // Verify client sent masked Pong with exact ping payload.
            var pong = try testServerReadFrame(ctx.allocator, &sr.interface);
            defer pong.deinit(ctx.allocator);
            try std.testing.expect(pong.fin);
            try std.testing.expectEqual(@as(u4, 0xA), pong.opcode);
            try std.testing.expect(pong.masked);
            try std.testing.expectEqualStrings("hb-42", pong.payload);

            // Fragment 2: FIN=0, opcode=0x0
            try testServerWriteFrame(&sw.interface, false, 0x0, "lo ");
            // Fragment 3: FIN=1, opcode=0x0
            try testServerWriteFrame(&sw.interface, true, 0x0, "world\"}");
        }
    };

    var srv_future = try io.concurrent(ServerCtx.run, .{ServerCtx{
        .server = &server,
        .io = io,
        .allocator = allocator,
    }});

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/stream", .{port});

    var ws = try WsClient.connect(allocator, io, url, .{});
    defer ws.deinit();

    const full = try ws.recvText(allocator);
    defer allocator.free(full);
    try std.testing.expectEqualStrings("{\"delta\":\"hello world\"}", full);

    try srv_future.await(io);
}

test "Large payloads (>126 bytes and >65536 bytes) in both directions" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const medium_len: usize = 513; // 16-bit extended length (>125, <65536)
    const large_len: usize = 70_003; // 64-bit extended length (>=65536)

    const ServerCtx = struct {
        server: *Io.net.Server,
        io: Io,
        allocator: Allocator,

        fn run(ctx: @This()) !void {
            const conn = try ctx.server.accept(ctx.io);
            defer conn.close(ctx.io);

            var rbuf: [8192]u8 = undefined;
            var wbuf: [8192]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            const req = try testServerHandshake(ctx.allocator, &sr.interface, &sw.interface);
            ctx.allocator.free(req);

            // Echo medium frame (16-bit length).
            var f_med = try testServerReadFrame(ctx.allocator, &sr.interface);
            defer f_med.deinit(ctx.allocator);
            try std.testing.expect(f_med.masked);
            try std.testing.expectEqual(medium_len, f_med.payload.len);
            try testServerWriteFrame(&sw.interface, true, 0x1, f_med.payload);

            // Echo large frame (64-bit length).
            var f_big = try testServerReadFrame(ctx.allocator, &sr.interface);
            defer f_big.deinit(ctx.allocator);
            try std.testing.expect(f_big.masked);
            try std.testing.expectEqual(large_len, f_big.payload.len);
            try testServerWriteFrame(&sw.interface, true, 0x1, f_big.payload);
        }
    };

    var srv_future = try io.concurrent(ServerCtx.run, .{ServerCtx{
        .server = &server,
        .io = io,
        .allocator = allocator,
    }});

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/big", .{port});

    var ws = try WsClient.connect(allocator, io, url, .{});
    defer ws.deinit();

    const medium = try allocator.alloc(u8, medium_len);
    defer allocator.free(medium);
    for (medium, 0..) |*c, i| c.* = @intCast('a' + (i % 26));

    try ws.sendText(medium);
    const med_back = try ws.recvText(allocator);
    defer allocator.free(med_back);
    try std.testing.expectEqualStrings(medium, med_back);

    const large = try allocator.alloc(u8, large_len);
    defer allocator.free(large);
    for (large, 0..) |*c, i| c.* = @intCast('A' + (i % 26));

    try ws.sendText(large);
    const big_back = try ws.recvText(allocator);
    defer allocator.free(big_back);
    try std.testing.expectEqualStrings(large, big_back);

    try srv_future.await(io);
}

test "Non-101 handshake refusal populates HandshakeFailure (status, Retry-After, body)" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const err_body = "{\"error\":{\"message\":\"rate limited\"}}";

    const ServerCtx = struct {
        server: *Io.net.Server,
        io: Io,
        allocator: Allocator,

        fn run(ctx: @This()) !void {
            const conn = try ctx.server.accept(ctx.io);
            defer conn.close(ctx.io);

            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            const req = try testReadHttpRequestHead(ctx.allocator, &sr.interface);
            ctx.allocator.free(req);

            try sw.interface.print(
                "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: {d}\r\n\r\n{s}",
                .{ err_body.len, err_body },
            );
            try sw.interface.flush();
        }
    };

    var srv_future = try io.concurrent(ServerCtx.run, .{ServerCtx{
        .server = &server,
        .io = io,
        .allocator = allocator,
    }});

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/v1/responses", .{port});

    var hs_err: ?HandshakeFailure = null;
    defer if (hs_err) |*e| e.deinit(allocator);

    try std.testing.expectError(error.HandshakeFailed, WsClient.connect(allocator, io, url, .{
        .handshake_err_out = &hs_err,
    }));

    try std.testing.expect(hs_err != null);
    try std.testing.expectEqual(@as(u16, 429), hs_err.?.status);
    try std.testing.expectEqualStrings("7", hs_err.?.retry_after.?);
    try std.testing.expectEqualStrings(err_body, hs_err.?.body);

    try srv_future.await(io);
}

test "Invalid Sec-WebSocket-Accept is rejected" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerCtx = struct {
        server: *Io.net.Server,
        io: Io,
        allocator: Allocator,

        fn run(ctx: @This()) !void {
            const conn = try ctx.server.accept(ctx.io);
            defer conn.close(ctx.io);

            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            const req = try testReadHttpRequestHead(ctx.allocator, &sr.interface);
            ctx.allocator.free(req);

            try sw.interface.writeAll(
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: WRONGACCEPTVALUE00000000000=\r\n\r\n",
            );
            try sw.interface.flush();
        }
    };

    var srv_future = try io.concurrent(ServerCtx.run, .{ServerCtx{
        .server = &server,
        .io = io,
        .allocator = allocator,
    }});

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/bad", .{port});

    try std.testing.expectError(error.InvalidHandshake, WsClient.connect(allocator, io, url, .{}));
    try srv_future.await(io);
}

test "HTTP CONNECT proxy tunnel with Basic auth and zero tunnel byte over-read" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var proxy_server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer proxy_server.deinit(io);
    const proxy_port = proxy_server.socket.address.getPort();

    const ProxyCtx = struct {
        server: *Io.net.Server,
        io: Io,
        allocator: Allocator,

        fn run(ctx: @This()) !void {
            const conn = try ctx.server.accept(ctx.io);
            defer conn.close(ctx.io);

            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            // 1. Validate CONNECT request + Basic Proxy-Authorization.
            const connect_req = try testReadHttpRequestHead(ctx.allocator, &sr.interface);
            defer ctx.allocator.free(connect_req);

            try std.testing.expect(std.mem.startsWith(u8, connect_req, "CONNECT upstream.example:8080 HTTP/1.1\r\n"));
            try std.testing.expectEqualStrings("upstream.example:8080", testExtractHeader(connect_req, "Host").?);

            // alice:s:ecret -> base64("alice:s:ecret") = "YWxpY2U6czplY3JldA=="
            try std.testing.expectEqualStrings(
                "Basic YWxpY2U6czplY3JldA==",
                testExtractHeader(connect_req, "Proxy-Authorization").?,
            );

            try sw.interface.writeAll("HTTP/1.1 200 Connection Established\r\n\r\n");
            try sw.interface.flush();

            // 2. Immediately act as the tunneled WebSocket server on the same TCP stream.
            const ws_req = try testServerHandshake(ctx.allocator, &sr.interface, &sw.interface);
            defer ctx.allocator.free(ws_req);
            try std.testing.expect(std.mem.startsWith(u8, ws_req, "GET /ws HTTP/1.1\r\n"));

            var f = try testServerReadFrame(ctx.allocator, &sr.interface);
            defer f.deinit(ctx.allocator);
            try std.testing.expectEqualStrings("via-proxy", f.payload);
            try testServerWriteFrame(&sw.interface, true, 0x1, "proxied-ok");
        }
    };

    var proxy_future = try io.concurrent(ProxyCtx.run, .{ProxyCtx{
        .server = &proxy_server,
        .io = io,
        .allocator = allocator,
    }});

    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    var proxy_url_buf: [128]u8 = undefined;
    const proxy_url = try std.fmt.bufPrint(&proxy_url_buf, "http://alice:s%3Aecret@127.0.0.1:{d}", .{proxy_port});
    try env.put("HTTP_PROXY", proxy_url);

    var ws = try WsClient.connect(allocator, io, "ws://upstream.example:8080/ws", .{
        .environ_map = &env,
    });
    defer ws.deinit();

    try ws.sendText("via-proxy");
    const reply = try ws.recvText(allocator);
    defer allocator.free(reply);
    try std.testing.expectEqualStrings("proxied-ok", reply);

    try proxy_future.await(io);
}

test "close() from another thread cleanly unblocks recvText and concurrent sendText is safe" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var server_done: std.atomic.Value(bool) = .init(false);

    const ServerCtx = struct {
        server: *Io.net.Server,
        io: Io,
        allocator: Allocator,
        done: *std.atomic.Value(bool),

        fn run(ctx: @This()) !void {
            const conn = try ctx.server.accept(ctx.io);
            defer conn.close(ctx.io);

            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            const req = try testServerHandshake(ctx.allocator, &sr.interface, &sw.interface);
            ctx.allocator.free(req);

            // Read the steered frame sent from the second client thread while client's reader blocks.
            var steer = try testServerReadFrame(ctx.allocator, &sr.interface);
            defer steer.deinit(ctx.allocator);
            try std.testing.expectEqualStrings("{\"type\":\"response.steer\"}", steer.payload);

            // Keep connection open (send nothing) until the client calls close() from another thread.
            while (!ctx.done.load(.acquire)) {
                var tmp: [1]u8 = undefined;
                var vecs = [_][]u8{&tmp};
                const n = conn.read(ctx.io, &vecs) catch break;
                if (n == 0) break;
            }
        }
    };

    var srv_future = try io.concurrent(ServerCtx.run, .{ServerCtx{
        .server = &server,
        .io = io,
        .allocator = allocator,
        .done = &server_done,
    }});

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/steer", .{port});

    var ws = try WsClient.connect(allocator, io, url, .{});
    defer ws.deinit();

    const CloserCtx = struct {
        ws: *WsClient,
        io: Io,

        fn run(ctx: @This()) !void {
            // Give main thread time to enter blocking recvText().
            try ctx.io.sleep(.fromMilliseconds(30), .awake);
            // Send a live steer frame from this thread while main thread is blocked in recvText().
            try ctx.ws.sendText("{\"type\":\"response.steer\"}");
            try ctx.io.sleep(.fromMilliseconds(30), .awake);
            // Now close from this thread; should unblock recvText() with error.Closed.
            ctx.ws.close();
            // Calling close() a second time must be idempotent.
            ctx.ws.close();
        }
    };

    var closer_future = try io.concurrent(CloserCtx.run, .{CloserCtx{
        .ws = &ws,
        .io = io,
    }});

    // Block in recvText until CloserCtx sends steer and calls ws.close().
    try std.testing.expectError(error.Closed, ws.recvText(allocator));

    try closer_future.await(io);
    // Subsequent sends/recvs on closed client return error.Closed immediately.
    try std.testing.expectError(error.Closed, ws.sendText("after-close"));
    try std.testing.expectError(error.Closed, ws.recvText(allocator));

    server_done.store(true, .release);
    try srv_future.await(io);
}

test "Pipelined 101 handshake + immediate WebSocket frame and proxy CONNECT 407 refusal" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. Server sends 101 headers + first WebSocket frame in one coalesced TCP write.
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try listen_addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();

        const Srv = struct {
            server: *Io.net.Server,
            io: Io,
            allocator: Allocator,

            fn run(ctx: @This()) !void {
                const conn = try ctx.server.accept(ctx.io);
                defer conn.close(ctx.io);

                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);

                const req = try testReadHttpRequestHead(ctx.allocator, &sr.interface);
                defer ctx.allocator.free(req);
                const key = testExtractHeader(req, "Sec-WebSocket-Key").?;
                var accept_buf: [28]u8 = undefined;
                const accept = computeAcceptKey(key, &accept_buf);

                // Write 101 headers + first WS frame in a single flush.
                const payload = "pipelined-hello";
                try sw.interface.print(
                    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
                    .{accept},
                );
                try sw.interface.writeAll(&.{ 0x81, @as(u8, payload.len) });
                try sw.interface.writeAll(payload);
                try sw.interface.flush();
            }
        };

        var fut = try io.concurrent(Srv.run, .{Srv{ .server = &server, .io = io, .allocator = allocator }});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/pipe", .{port});

        var ws = try WsClient.connect(allocator, io, url, .{});
        defer ws.deinit();

        const msg = try ws.recvText(allocator);
        defer allocator.free(msg);
        try std.testing.expectEqualStrings("pipelined-hello", msg);
        try fut.await(io);
    }

    // 2. Proxy CONNECT to IPv6 target returning 407 Proxy Authentication Required.
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var proxy = try listen_addr.listen(io, .{ .reuse_address = true });
        defer proxy.deinit(io);
        const proxy_port = proxy.socket.address.getPort();

        const Srv = struct {
            server: *Io.net.Server,
            io: Io,
            allocator: Allocator,

            fn run(ctx: @This()) !void {
                const conn = try ctx.server.accept(ctx.io);
                defer conn.close(ctx.io);

                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = conn.reader(ctx.io, &rbuf);
                var sw = conn.writer(ctx.io, &wbuf);

                const req = try testReadHttpRequestHead(ctx.allocator, &sr.interface);
                defer ctx.allocator.free(req);
                try std.testing.expect(std.mem.startsWith(u8, req, "CONNECT [2001:db8::1]:9443 HTTP/1.1\r\n"));
                try std.testing.expectEqualStrings("[2001:db8::1]:9443", testExtractHeader(req, "Host").?);

                try sw.interface.writeAll("HTTP/1.1 407 Proxy Authentication Required\r\n\r\n");
                try sw.interface.flush();
            }
        };

        var fut = try io.concurrent(Srv.run, .{Srv{ .server = &proxy, .io = io, .allocator = allocator }});

        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        var proxy_url_buf: [128]u8 = undefined;
        const proxy_url = try std.fmt.bufPrint(&proxy_url_buf, "http://127.0.0.1:{d}", .{proxy_port});
        try env.put("HTTP_PROXY", proxy_url);

        var hs_err: ?HandshakeFailure = null;
        defer if (hs_err) |*e| e.deinit(allocator);

        try std.testing.expectError(error.HandshakeFailed, WsClient.connect(allocator, io, "ws://[2001:db8::1]:9443/ws", .{
            .environ_map = &env,
            .handshake_err_out = &hs_err,
        }));
        try std.testing.expect(hs_err != null);
        try std.testing.expectEqual(@as(u16, 407), hs_err.?.status);
        try std.testing.expect(std.mem.indexOf(u8, hs_err.?.body, "407") != null);

        try fut.await(io);
    }

    // 3. When TLS is disabled, wss:// returns error.TlsDisabled immediately.
    if (comptime !build_options.enable_tls) {
        try std.testing.expectError(error.TlsDisabled, WsClient.connect(allocator, io, "wss://example.com/v1/responses", .{}));
    }
}

test "close() does not deadlock when a writer is blocked inside sendFrame holding send_mutex" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    var server_done: std.atomic.Value(bool) = .init(false);

    const ServerCtx = struct {
        server: *Io.net.Server,
        io: Io,
        allocator: Allocator,
        done: *std.atomic.Value(bool),

        fn run(ctx: @This()) !void {
            const conn = try ctx.server.accept(ctx.io);
            defer conn.close(ctx.io);

            // Shrink receive buffer so client writes saturate TCP window quickly.
            if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
                const small: c_int = 4096;
                const opt = std.mem.asBytes(&small);
                _ = std.posix.system.setsockopt(conn.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, opt.ptr, @intCast(opt.len));
            }

            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = conn.reader(ctx.io, &rbuf);
            var sw = conn.writer(ctx.io, &wbuf);

            const req = try testServerHandshake(ctx.allocator, &sr.interface, &sw.interface);
            ctx.allocator.free(req);

            // Intentionally stop reading from `conn` so the client's `sendText()` fills kernel
            // socket buffers and blocks inside `sendFrame()` while holding `send_mutex`.
            while (!ctx.done.load(.acquire)) {
                ctx.io.sleep(.fromMilliseconds(5), .awake) catch break;
            }
        }
    };

    var srv_future = try io.concurrent(ServerCtx.run, .{ServerCtx{
        .server = &server,
        .io = io,
        .allocator = allocator,
        .done = &server_done,
    }});

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/backpressure", .{port});

    var ws = try WsClient.connect(allocator, io, url, .{});
    defer ws.deinit();

    if (comptime builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding) {
        const small: c_int = 4096;
        const opt = std.mem.asBytes(&small);
        _ = std.posix.system.setsockopt(ws.socketHandle(), std.posix.SOL.SOCKET, std.posix.SO.SNDBUF, opt.ptr, @intCast(opt.len));
    }

    const payload = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(payload);
    @memset(payload, 'x');

    var writer_started: std.atomic.Value(bool) = .init(false);
    var writer_err: ?anyerror = null;

    const WriterCtx = struct {
        ws: *WsClient,
        payload: []const u8,
        started: *std.atomic.Value(bool),
        err_out: *?anyerror,

        fn run(ctx: @This()) void {
            ctx.started.store(true, .release);
            while (true) {
                ctx.ws.sendText(ctx.payload) catch |err| {
                    ctx.err_out.* = err;
                    return;
                };
            }
        }
    };

    var writer_future = try io.concurrent(WriterCtx.run, .{WriterCtx{
        .ws = &ws,
        .payload = payload,
        .started = &writer_started,
        .err_out = &writer_err,
    }});

    while (!writer_started.load(.acquire)) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }

    // Wait until the writer is holding `send_mutex` (blocked in kernel sendmsg due to full TCP window).
    var spins: usize = 0;
    while (spins < 250) : (spins += 1) {
        if (!ws.state.send_mutex.tryLock()) {
            // Writer holds `send_mutex`; sleep briefly so it is stalled in the kernel write.
            io.sleep(.fromMilliseconds(15), .awake) catch {};
            break;
        }
        ws.state.send_mutex.unlock(io);
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }

    // Lock-free close() must NOT deadlock waiting on `send_mutex`; shutdown(.both) must
    // immediately unblock the stalled writer with `error.Closed`.
    ws.close();

    writer_future.await(io);
    try std.testing.expectEqual(@as(?anyerror, error.Closed), writer_err);
    try std.testing.expect(ws.state.isClosed());
    try std.testing.expectEqual(@as(u32, 0), ws.state.fd_state.load(.acquire) & ~closed_bit);

    server_done.store(true, .release);
    try srv_future.await(io);
}

test "WS rejects CRLF headers, rejects non-zero RSV bits, decodes chunked handshake errors, and wakes via wakeup_fd with idle timeout" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 1. CRLF injection in header value is rejected before sending.
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const AcceptClose = struct {
            srv: *Io.net.Server,
            io: Io,
            fn run(ctx: @This()) void {
                const c = ctx.srv.accept(ctx.io) catch return;
                c.close(ctx.io);
            }
        };
        var fut = try io.concurrent(AcceptClose.run, .{AcceptClose{ .srv = &srv, .io = io }});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/badhdr", .{port});
        const bad_hdrs = [_]Header{.{
            .name = @constCast("X-Evil"),
            .value = @constCast("ok\r\nInjected: yes"),
        }};
        try std.testing.expectError(error.InvalidHandshake, WsClient.connect(allocator, io, url, .{ .headers = &bad_hdrs }));
        fut.await(io);
    }

    // 2. Non-101 chunked handshake error body is decoded cleanly.
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const Srv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            fn run(ctx: @This()) !void {
                const c = try ctx.srv.accept(ctx.io);
                defer c.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = c.reader(ctx.io, &rbuf);
                var sw = c.writer(ctx.io, &wbuf);
                const req = try testReadHttpRequestHead(ctx.alloc, &sr.interface);
                ctx.alloc.free(req);
                try sw.interface.writeAll(
                    "HTTP/1.1 503 Service Unavailable\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
                );
                try sw.interface.flush();
            }
        };
        var fut = try io.concurrent(Srv.run, .{Srv{ .srv = &srv, .io = io, .alloc = allocator }});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/chunkerr", .{port});
        var hs_err: ?HandshakeFailure = null;
        defer if (hs_err) |*e| e.deinit(allocator);
        try std.testing.expectError(error.HandshakeFailed, WsClient.connect(allocator, io, url, .{ .handshake_err_out = &hs_err }));
        try std.testing.expect(hs_err != null);
        try std.testing.expectEqual(@as(u16, 503), hs_err.?.status);
        try std.testing.expectEqualStrings("hello world", hs_err.?.body);
        try fut.await(io);
    }

    // 3. Non-zero RSV1 bit on server frame returns error.ProtocolError.
    {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const Srv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            fn run(ctx: @This()) !void {
                const c = try ctx.srv.accept(ctx.io);
                defer c.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = c.reader(ctx.io, &rbuf);
                var sw = c.writer(ctx.io, &wbuf);
                const req = try testServerHandshake(ctx.alloc, &sr.interface, &sw.interface);
                ctx.alloc.free(req);
                // FIN=1, RSV1=1 (0x40), opcode=0x1 -> 0xC1, payload "hi"
                try sw.interface.writeAll(&.{ 0xC1, 0x02, 'h', 'i' });
                try sw.interface.flush();
            }
        };
        var fut = try io.concurrent(Srv.run, .{Srv{ .srv = &srv, .io = io, .alloc = allocator }});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/rsv", .{port});
        var ws = try WsClient.connect(allocator, io, url, .{});
        defer ws.deinit();
        try std.testing.expectError(error.ProtocolError, ws.recvText(allocator));
        try fut.await(io);
    }

    // 4. recvTextWakeable wakes on wakeup_fd to send steer on the single owner thread, then times out when idle.
    if (comptime is_posix_sockets) {
        const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var srv = try listen_addr.listen(io, .{ .reuse_address = true });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        var srv_stop: std.atomic.Value(bool) = .init(false);

        const Srv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,
            stop: *std.atomic.Value(bool),
            fn run(ctx: @This()) !void {
                const c = try ctx.srv.accept(ctx.io);
                defer c.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = c.reader(ctx.io, &rbuf);
                var sw = c.writer(ctx.io, &wbuf);
                const req = try testServerHandshake(ctx.alloc, &sr.interface, &sw.interface);
                ctx.alloc.free(req);

                // Expect steer frame driven by wakeup_fd callback on the client's single thread.
                var steer = try testServerReadFrame(ctx.alloc, &sr.interface);
                defer steer.deinit(ctx.alloc);
                try std.testing.expectEqualStrings("{\"type\":\"response.steer\"}", steer.payload);
                try testServerWriteFrame(&sw.interface, true, 0x1, "{\"ok\":true}");

                // Then stall so second recvTextWakeable hits idle timeout.
                while (!ctx.stop.load(.acquire)) {
                    ctx.io.sleep(.fromMilliseconds(5), .awake) catch break;
                }
            }
        };
        var fut = try io.concurrent(Srv.run, .{Srv{ .srv = &srv, .io = io, .alloc = allocator, .stop = &srv_stop }});

        var pipe_fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.posix.system.pipe(&pipe_fds)));
        defer {
            _ = std.posix.system.close(pipe_fds[0]);
            _ = std.posix.system.close(pipe_fds[1]);
        }

        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/wake", .{port});
        var ws = try WsClient.connect(allocator, io, url, .{});
        defer ws.deinit();

        const Waker = struct {
            wfd: std.posix.fd_t,
            io: Io,
            fn run(ctx: @This()) void {
                ctx.io.sleep(.fromMilliseconds(25), .awake) catch {};
                const b = [1]u8{'w'};
                _ = std.posix.system.write(ctx.wfd, &b, 1);
            }
        };
        var wfut = try io.concurrent(Waker.run, .{Waker{ .wfd = pipe_fds[1], .io = io }});

        const WakeCtx = struct {
            rfd: std.posix.fd_t,
            fired: bool = false,
            fn onWake(ctx_ptr: ?*anyopaque, client: *WsClient) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
                var tmp: [16]u8 = undefined;
                _ = std.posix.system.read(self.rfd, &tmp, tmp.len);
                self.fired = true;
                try client.sendText("{\"type\":\"response.steer\"}");
            }
        };
        var wctx = WakeCtx{ .rfd = pipe_fds[0] };
        const msg = try ws.recvTextWakeable(allocator, pipe_fds[0], 2000, .{
            .ctx = @ptrCast(&wctx),
            .func = WakeCtx.onWake,
        });
        defer allocator.free(msg);
        try std.testing.expect(wctx.fired);
        try std.testing.expectEqualStrings("{\"ok\":true}", msg);
        wfut.await(io);

        // Next call must hit idle_timeout_ms cleanly.
        try std.testing.expectError(error.ConnectionTimedOut, ws.recvTextWakeable(allocator, pipe_fds[0], 60, null));
        srv_stop.store(true, .release);
        try fut.await(io);
    }
}

test "recvTextWakeableInto reuses a single caller buffer across multiple frames" {
    if (comptime !build_options.enable_net or !is_posix_sockets) return;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const loopback = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var srv = try loopback.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();

    const Srv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        fn run(ctx: @This()) !void {
            const c = try ctx.srv.accept(ctx.io);
            defer c.close(ctx.io);
            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = c.reader(ctx.io, &rbuf);
            var sw = c.writer(ctx.io, &wbuf);
            const req = try testServerHandshake(ctx.alloc, &sr.interface, &sw.interface);
            ctx.alloc.free(req);

            // Frame 1: 64-byte payload, followed by Ping, followed by fragmented Frame 2, then Close.
            try testServerWriteFrame(&sw.interface, true, 0x1, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef");
            try testServerWriteFrame(&sw.interface, true, 0x9, "hb");
            var pong = try testServerReadFrame(ctx.alloc, &sr.interface);
            defer pong.deinit(ctx.alloc);
            try std.testing.expectEqual(@as(u4, 0xA), pong.opcode);
            try std.testing.expectEqualStrings("hb", pong.payload);

            try testServerWriteFrame(&sw.interface, false, 0x1, "part1-");
            try testServerWriteFrame(&sw.interface, true, 0x0, "part2");
            try testServerWriteFrame(&sw.interface, true, 0x8, "");
        }
    };
    var fut = try io.concurrent(Srv.run, .{Srv{ .srv = &srv, .io = io, .alloc = allocator }});

    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/reuse", .{port});
    var ws = try WsClient.connect(allocator, io, url, .{});
    defer ws.deinit();

    var frame_buf: std.ArrayList(u8) = .empty;
    defer frame_buf.deinit(allocator);
    try frame_buf.ensureTotalCapacity(allocator, 128);
    const initial_ptr = frame_buf.items.ptr;

    const m1 = try ws.recvTextWakeableInto(allocator, &frame_buf, null, 2000, null);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", m1);
    try std.testing.expectEqual(initial_ptr, frame_buf.items.ptr);

    const m2 = try ws.recvTextWakeableInto(allocator, &frame_buf, null, 2000, null);
    try std.testing.expectEqualStrings("part1-part2", m2);
    try std.testing.expectEqual(initial_ptr, frame_buf.items.ptr);

    try std.testing.expectError(error.Closed, ws.recvTextWakeableInto(allocator, &frame_buf, null, 2000, null));
    try std.testing.expectEqual(@as(usize, 0), frame_buf.items.len);
    try fut.await(io);
}
