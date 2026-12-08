const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const is_posix_sockets = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

/// Disables Nagle's algorithm (`TCP_NODELAY = 1`) on connected TCP sockets to avoid
/// Linux's 40 ms Nagle + Delayed-ACK stall on persistent HTTP/1.1 keep-alive and
/// WebSocket frame writes. Gracefully ignores errors (e.g. `AF_UNIX` or non-TCP sockets).
pub fn setTcpNoDelay(fd: std.posix.fd_t) void {
    if (comptime !is_posix_sockets) return;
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

fn makeSocketTimeval(timeout_ms: u32) std.posix.timeval {
    return .{
        .sec = @intCast(timeout_ms / 1000),
        .usec = @intCast((timeout_ms % 1000) * 1000),
    };
}

/// Converts a timeout in seconds (`f64`) to clamped milliseconds (`u32`), returning `0`
/// for non-positive or non-finite values. Positive values clamp to `[1, 3_600_000]` ms.
pub fn timeoutSecondsToMs(timeout_s: f64) u32 {
    if (!std.math.isFinite(timeout_s) or timeout_s <= 0.0) return 0;
    const clamped = @min(timeout_s, 3600.0);
    const ms_f = @max(1.0, @round(clamped * 1000.0));
    return @intFromFloat(ms_f);
}

/// Applies `SO_RCVTIMEO` on a socket (best-effort; no-op when `timeout_ms == 0` or non-POSIX).
pub fn setSocketRecvTimeout(fd: std.posix.fd_t, timeout_ms: u32) void {
    if (timeout_ms == 0) return;
    if (comptime !is_posix_sockets) return;
    const tv = makeSocketTimeval(timeout_ms);
    const opt = std.mem.asBytes(&tv);
    _ = std.posix.system.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        opt.ptr,
        @intCast(opt.len),
    );
}

/// Applies both `SO_RCVTIMEO` and `SO_SNDTIMEO` on a socket (best-effort; no-op when
/// `timeout_ms == 0` or non-POSIX).
pub fn setSocketTimeout(fd: std.posix.fd_t, timeout_ms: u32) void {
    if (timeout_ms == 0) return;
    if (comptime !is_posix_sockets) return;
    const tv = makeSocketTimeval(timeout_ms);
    const opt = std.mem.asBytes(&tv);
    _ = std.posix.system.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        opt.ptr,
        @intCast(opt.len),
    );
    _ = std.posix.system.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        opt.ptr,
        @intCast(opt.len),
    );
}

/// Resets both `SO_RCVTIMEO` and `SO_SNDTIMEO` back to infinite (`0`) so a pooled
/// keep-alive socket does not retain a previous per-request timeout.
pub fn clearSocketTimeout(fd: std.posix.fd_t) void {
    if (comptime !is_posix_sockets) return;
    const tv: std.posix.timeval = .{ .sec = 0, .usec = 0 };
    const opt = std.mem.asBytes(&tv);
    _ = std.posix.system.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        opt.ptr,
        @intCast(opt.len),
    );
    _ = std.posix.system.setsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.SNDTIMEO,
        opt.ptr,
        @intCast(opt.len),
    );
}

/// Returns true if `host` refers to a loopback address:
/// - `"localhost"` (case-insensitive, with optional trailing `.`)
/// - `"::1"`, `"[::1]"`, `"0:0:0:0:0:0:0:1"`
/// - Any valid IPv4 address in the RFC 1122 `127.0.0.0/8` block (`127.x.y.z`, each octet `0..255`).
pub fn isLoopbackHost(host: []const u8) bool {
    var h = std.mem.trim(u8, host, " \t");
    if (h.len == 0) return false;
    if (h.len >= 2 and h[0] == '[' and h[h.len - 1] == ']') {
        h = h[1 .. h.len - 1];
        if (h.len == 0) return false;
    }

    const without_dot = std.mem.trimEnd(u8, h, ".");
    if (std.ascii.eqlIgnoreCase(without_dot, "localhost")) return true;
    if (std.mem.eql(u8, h, "::1") or std.mem.eql(u8, h, "0:0:0:0:0:0:0:1")) return true;

    // RFC 1122 127.0.0.0/8 IPv4 loopback block (strict 4 decimal octets 0..255).
    if (std.mem.startsWith(u8, h, "127.")) {
        var octets: usize = 0;
        var it = std.mem.splitScalar(u8, h, '.');
        while (it.next()) |part| {
            if (part.len == 0 or part.len > 3) return false;
            for (part) |c| {
                if (!std.ascii.isDigit(c)) return false;
            }
            _ = std.fmt.parseInt(u8, part, 10) catch return false;
            octets += 1;
        }
        return octets == 4;
    }
    return false;
}

/// Returns the non-empty `no_proxy` or `NO_PROXY` value from `environ_map` (or `""`).
pub fn getNoProxyEnv(environ_map: *const std.process.Environ.Map) []const u8 {
    if (environ_map.get("no_proxy")) |v| {
        const trimmed = std.mem.trim(u8, v, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    if (environ_map.get("NO_PROXY")) |v| {
        const trimmed = std.mem.trim(u8, v, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    return "";
}

/// Returns true if `(host, port)` should bypass HTTP(S)/WebSocket proxies due to being
/// a loopback address or matching a comma-separated `no_proxy_env` rule:
/// - `*` (bypass all hosts)
/// - `localhost` / loopback (`127.0.0.0/8`, `::1`, `[::1]`)
/// - Exact host (`example.com`, `[2001:db8::1]`, `2001:db8::1`)
/// - Domain suffix (`.example.com`, `*.example.com`, or `example.com` matching subdomains on `.` boundary)
/// - Optional `:port` suffix (`host:9000`, `.domain:9000`, `*.domain:9000`, `[::1]:9000`).
pub fn shouldBypassProxy(host: []const u8, port: u16, no_proxy_env: []const u8) bool {
    var clean_host = std.mem.trim(u8, host, " \t");
    if (clean_host.len == 0) return false;
    if (isLoopbackHost(clean_host)) return true;
    if (no_proxy_env.len == 0) return false;

    if (clean_host.len >= 2 and clean_host[0] == '[' and clean_host[clean_host.len - 1] == ']') {
        clean_host = clean_host[1 .. clean_host.len - 1];
    }
    clean_host = std.mem.trimEnd(u8, clean_host, ".");
    if (clean_host.len == 0) return false;

    var it = std.mem.splitScalar(u8, no_proxy_env, ',');
    while (it.next()) |raw_entry| {
        const entry = std.mem.trim(u8, raw_entry, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;

        var entry_host = entry;
        var entry_port: ?u16 = null;

        if (entry[0] == '[') {
            const close_idx = std.mem.indexOfScalar(u8, entry, ']') orelse continue;
            entry_host = entry[1..close_idx];
            if (close_idx + 1 < entry.len) {
                if (entry[close_idx + 1] != ':') continue;
                entry_port = std.fmt.parseInt(u16, entry[close_idx + 2 ..], 10) catch continue;
            }
        } else if (std.mem.indexOfScalar(u8, entry, ':')) |first_colon| {
            // Only parse `:port` when there is a single colon (not an unbracketed IPv6 literal).
            if (std.mem.lastIndexOfScalar(u8, entry, ':') == first_colon) {
                entry_port = std.fmt.parseInt(u16, entry[first_colon + 1 ..], 10) catch continue;
                entry_host = entry[0..first_colon];
            }
        }

        if (entry_port) |ep| {
            if (port == 0 or ep != port) continue;
        }

        if (std.mem.startsWith(u8, entry_host, "*.")) {
            entry_host = entry_host[2..];
        } else if (std.mem.startsWith(u8, entry_host, ".")) {
            entry_host = entry_host[1..];
        }
        entry_host = std.mem.trimEnd(u8, entry_host, ".");
        if (entry_host.len == 0) continue;

        if (std.ascii.eqlIgnoreCase(clean_host, entry_host)) return true;
        if (clean_host.len > entry_host.len and
            std.ascii.endsWithIgnoreCase(clean_host, entry_host) and
            clean_host[clean_host.len - entry_host.len - 1] == '.')
        {
            return true;
        }
    }
    return false;
}

/// Convenience wrapper reading `no_proxy` / `NO_PROXY` from `environ_map`.
pub fn shouldBypassProxyFromEnv(
    host: []const u8,
    port: u16,
    environ_map: ?*const std.process.Environ.Map,
) bool {
    const no_proxy = if (environ_map) |em| getNoProxyEnv(em) else "";
    return shouldBypassProxy(host, port, no_proxy);
}

/// Thread-safe, lazy cache for the OS root CA certificate bundle (`std.crypto.Certificate.Bundle`).
/// Scans the host OS trust store at most once so repeated HTTPS and WSS connections avoid
/// per-connection keychain/filesystem rescans.
pub const CaBundleCache = struct {
    rwlock: if (build_options.enable_tls) Io.RwLock else void = if (build_options.enable_tls) .init else {},
    bundle: if (build_options.enable_tls) std.crypto.Certificate.Bundle else void = if (build_options.enable_tls) .empty else {},
    loaded: std.atomic.Value(bool) = .init(false),
    rescan_count: std.atomic.Value(usize) = .init(0),

    pub fn init() CaBundleCache {
        return .{};
    }

    pub fn deinit(self: *CaBundleCache, allocator: Allocator) void {
        if (comptime build_options.enable_tls) {
            if (self.loaded.load(.acquire)) {
                self.bundle.deinit(allocator);
                self.bundle = .empty;
                self.loaded.store(false, .release);
            }
        }
    }

    pub fn isLoaded(self: *const CaBundleCache) bool {
        return self.loaded.load(.acquire);
    }

    pub fn rescanCount(self: *const CaBundleCache) usize {
        return self.rescan_count.load(.acquire);
    }

    /// Ensures the OS root CA store has been scanned once and returns the current wall-clock
    /// timestamp for TLS certificate validity checks.
    pub fn ensureLoaded(self: *CaBundleCache, allocator: Allocator, io: Io) !Io.Timestamp {
        if (comptime !build_options.enable_tls) return error.TlsDisabled;
        const now = Io.Clock.real.now(io);
        if (self.loaded.load(.acquire)) return now;

        try self.rwlock.lock(io);
        defer self.rwlock.unlock(io);
        if (self.loaded.load(.acquire)) return now;

        var fresh: std.crypto.Certificate.Bundle = .empty;
        errdefer fresh.deinit(allocator);
        fresh.rescan(allocator, io, now) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.CertificateBundleLoadFailure,
        };
        std.mem.swap(std.crypto.Certificate.Bundle, &self.bundle, &fresh);
        fresh.deinit(allocator);
        _ = self.rescan_count.fetchAdd(1, .acq_rel);
        self.loaded.store(true, .release);
        return now;
    }

    /// Populates a `std.http.Client`'s `ca_bundle` and `now` from this cache when `client.now == null`,
    /// cloning the in-memory DER bytes + subject index instead of rescanning OS trust stores.
    pub fn populateHttpClient(
        self: *CaBundleCache,
        cache_allocator: Allocator,
        client: anytype,
    ) !void {
        if (comptime !build_options.enable_tls) return error.TlsDisabled;
        if (client.now != null) return;

        const now = try self.ensureLoaded(cache_allocator, client.io);
        var cloned = blk: {
            try self.rwlock.lockShared(client.io);
            defer self.rwlock.unlockShared(client.io);
            break :blk try cloneCertBundle(client.allocator, &self.bundle);
        };
        errdefer cloned.deinit(client.allocator);

        try client.ca_bundle_lock.lock(client.io);
        defer client.ca_bundle_lock.unlock(client.io);
        if (client.now != null) {
            cloned.deinit(client.allocator);
            return;
        }
        std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &cloned);
        cloned.deinit(client.allocator);
        client.now = now;
    }
};

fn cloneCertBundle(
    allocator: Allocator,
    src: *const std.crypto.Certificate.Bundle,
) Allocator.Error!std.crypto.Certificate.Bundle {
    var dst: std.crypto.Certificate.Bundle = .empty;
    errdefer dst.deinit(allocator);
    dst.bytes = try src.bytes.clone(allocator);
    const MapCtx = @FieldType(@TypeOf(src.map).Managed, "ctx");
    dst.map = try src.map.cloneContext(allocator, @as(MapCtx, .{ .cb = &dst }));
    return dst;
}

var g_ca_bundle_cache: CaBundleCache = .{};

/// Process-wide lazily-populated OS CA bundle cache (allocated via `sharedCaAllocator()`).
/// Safe for concurrent use across `http.Transport`, `http.SessionTransport`, and `ws.WsClient`.
pub fn sharedCaBundleCache() *CaBundleCache {
    return &g_ca_bundle_cache;
}

/// Allocator paired with `sharedCaBundleCache()` (must be passed as `.gpa` to `tls.Client`
/// when sharing `sharedCaBundleCache().bundle`).
pub fn sharedCaAllocator() Allocator {
    return std.heap.smp_allocator;
}

// =============================================================================
// Unit Tests
// =============================================================================

test "isLoopbackHost covers localhost, IPv6 ::1, full 127.0.0.0/8, and rejects invalid/non-loopback" {
    // Positive cases
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(isLoopbackHost("LOCALHOST"));
    try std.testing.expect(isLoopbackHost("LOCALHOST."));
    try std.testing.expect(isLoopbackHost("  localhost  "));
    try std.testing.expect(isLoopbackHost("::1"));
    try std.testing.expect(isLoopbackHost("[::1]"));
    try std.testing.expect(isLoopbackHost("0:0:0:0:0:0:0:1"));
    try std.testing.expect(isLoopbackHost("[0:0:0:0:0:0:0:1]"));
    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(isLoopbackHost("127.0.0.0"));
    try std.testing.expect(isLoopbackHost("127.0.0.2"));
    try std.testing.expect(isLoopbackHost("127.1.2.3"));
    try std.testing.expect(isLoopbackHost("127.255.255.254"));
    try std.testing.expect(isLoopbackHost("127.255.255.255"));

    // Negative cases
    try std.testing.expect(!isLoopbackHost(""));
    try std.testing.expect(!isLoopbackHost("   "));
    try std.testing.expect(!isLoopbackHost("[]"));
    try std.testing.expect(!isLoopbackHost("127.0.0.256"));
    try std.testing.expect(!isLoopbackHost("127.0.0"));
    try std.testing.expect(!isLoopbackHost("127.0.0.1.2"));
    try std.testing.expect(!isLoopbackHost("127.-1.0.1"));
    try std.testing.expect(!isLoopbackHost("127.+1.0.1"));
    try std.testing.expect(!isLoopbackHost("127.a.0.1"));
    try std.testing.expect(!isLoopbackHost("127.0.0.1.evil.com"));
    try std.testing.expect(!isLoopbackHost("128.0.0.1"));
    try std.testing.expect(!isLoopbackHost("10.0.0.1"));
    try std.testing.expect(!isLoopbackHost("api.openai.com"));
    try std.testing.expect(!isLoopbackHost("localhost.evil.com"));
    try std.testing.expect(!isLoopbackHost("::2"));
}

test "shouldBypassProxy handles loopback, *, exact host, .domain, *.domain, :port, and IPv6" {
    // Always bypass loopback even with empty NO_PROXY
    try std.testing.expect(shouldBypassProxy("127.0.0.1", 80, ""));
    try std.testing.expect(shouldBypassProxy("127.0.0.2", 443, ""));
    try std.testing.expect(shouldBypassProxy("localhost", 8080, ""));
    try std.testing.expect(shouldBypassProxy("[::1]", 443, ""));
    try std.testing.expect(!shouldBypassProxy("api.openai.com", 443, ""));
    try std.testing.expect(!shouldBypassProxy("", 80, ""));

    // Wildcard '*'
    try std.testing.expect(shouldBypassProxy("api.openai.com", 443, "*"));
    try std.testing.expect(shouldBypassProxy("api.openai.com", 443, "foo.bar, * ,baz.qux"));

    // Exact, .domain, *.domain, and :port
    const rules = "exact.corp, .internal.corp, *.local, api.port.example:9000, *.svc.io:8443, [2001:db8::1]:9443, 2001:db8::2, bad.port:notanum";
    try std.testing.expect(shouldBypassProxy("exact.corp", 443, rules));
    try std.testing.expect(shouldBypassProxy("EXACT.CORP.", 80, rules));
    try std.testing.expect(shouldBypassProxy("sub.exact.corp", 443, rules));
    try std.testing.expect(!shouldBypassProxy("notexact.corp", 443, rules));

    try std.testing.expect(shouldBypassProxy("internal.corp", 443, rules));
    try std.testing.expect(shouldBypassProxy("a.b.internal.corp", 443, rules));
    try std.testing.expect(!shouldBypassProxy("notinternal.corp", 443, rules));

    try std.testing.expect(shouldBypassProxy("dev.local", 80, rules));
    try std.testing.expect(shouldBypassProxy("local", 80, rules));
    try std.testing.expect(!shouldBypassProxy("notlocal", 80, rules));

    // Port-scoped rules
    try std.testing.expect(shouldBypassProxy("api.port.example", 9000, rules));
    try std.testing.expect(!shouldBypassProxy("api.port.example", 8080, rules));
    try std.testing.expect(!shouldBypassProxy("api.port.example", 0, rules));
    try std.testing.expect(shouldBypassProxy("foo.svc.io", 8443, rules));
    try std.testing.expect(!shouldBypassProxy("foo.svc.io", 443, rules));

    // IPv6 rules (bracketed with port and unbracketed without port)
    try std.testing.expect(shouldBypassProxy("2001:db8::1", 9443, rules));
    try std.testing.expect(shouldBypassProxy("[2001:db8::1]", 9443, rules));
    try std.testing.expect(!shouldBypassProxy("2001:db8::1", 443, rules));
    try std.testing.expect(shouldBypassProxy("2001:db8::2", 443, rules));

    // Malformed port rule is ignored rather than matching all ports
    try std.testing.expect(!shouldBypassProxy("bad.port", 80, rules));

    // Environment map helper prefers non-empty no_proxy / NO_PROXY
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("NO_PROXY", ".corp.net, gateway.test:7777");
    try std.testing.expect(shouldBypassProxyFromEnv("svc.corp.net", 443, &env));
    try std.testing.expect(shouldBypassProxyFromEnv("gateway.test", 7777, &env));
    try std.testing.expect(!shouldBypassProxyFromEnv("gateway.test", 443, &env));
    try std.testing.expect(!shouldBypassProxyFromEnv("api.openai.com", 443, &env));
    try std.testing.expect(shouldBypassProxyFromEnv("127.0.42.9", 443, &env));
}

test "timeoutSecondsToMs clamps properly" {
    try std.testing.expectEqual(@as(u32, 0), timeoutSecondsToMs(0.0));
    try std.testing.expectEqual(@as(u32, 0), timeoutSecondsToMs(-5.0));
    try std.testing.expectEqual(@as(u32, 0), timeoutSecondsToMs(std.math.nan(f64)));
    try std.testing.expectEqual(@as(u32, 0), timeoutSecondsToMs(std.math.inf(f64)));
    try std.testing.expectEqual(@as(u32, 1), timeoutSecondsToMs(0.0001));
    try std.testing.expectEqual(@as(u32, 5000), timeoutSecondsToMs(5.0));
    try std.testing.expectEqual(@as(u32, 3_600_000), timeoutSecondsToMs(99999.0));
}

test "setTcpNoDelay, setSocketRecvTimeout, and setSocketTimeout configure TCP sockets safely" {
    if (comptime !build_options.enable_net or !is_posix_sockets) return;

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

    const connect_addr: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try connect_addr.connect(io, .{ .mode = .stream, .protocol = .tcp, .timeout = .none });
    defer stream.close(io);
    const fd = stream.socket.handle;

    // 1. TCP_NODELAY
    setTcpNoDelay(fd);
    {
        var val: c_int = 0;
        var len: std.posix.socklen_t = @sizeOf(c_int);
        const rc = std.posix.system.getsockopt(
            fd,
            std.posix.IPPROTO.TCP,
            std.posix.TCP.NODELAY,
            std.mem.asBytes(&val).ptr,
            &len,
        );
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
        try std.testing.expect(val != 0);
    }

    // 2. SO_RCVTIMEO only
    setSocketRecvTimeout(fd, 0); // no-op
    setSocketRecvTimeout(fd, 1250);
    {
        var tv: std.posix.timeval = .{ .sec = 0, .usec = 0 };
        var len: std.posix.socklen_t = @sizeOf(std.posix.timeval);
        const rc = std.posix.system.getsockopt(
            fd,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            std.mem.asBytes(&tv).ptr,
            &len,
        );
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
        try std.testing.expectEqual(@as(i64, 1), @as(i64, @intCast(tv.sec)));
        try std.testing.expect(tv.usec >= 200_000 and tv.usec <= 300_000);
    }

    // 3. SO_RCVTIMEO + SO_SNDTIMEO
    setSocketTimeout(fd, 2500);
    {
        var tv_r: std.posix.timeval = .{ .sec = 0, .usec = 0 };
        var len_r: std.posix.socklen_t = @sizeOf(std.posix.timeval);
        const rc_r = std.posix.system.getsockopt(
            fd,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            std.mem.asBytes(&tv_r).ptr,
            &len_r,
        );
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc_r));
        try std.testing.expectEqual(@as(i64, 2), @as(i64, @intCast(tv_r.sec)));

        var tv_s: std.posix.timeval = .{ .sec = 0, .usec = 0 };
        var len_s: std.posix.socklen_t = @sizeOf(std.posix.timeval);
        const rc_s = std.posix.system.getsockopt(
            fd,
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDTIMEO,
            std.mem.asBytes(&tv_s).ptr,
            &len_s,
        );
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc_s));
        try std.testing.expectEqual(@as(i64, 2), @as(i64, @intCast(tv_s.sec)));
    }

    try fut.await(io);

    // 4. AF_UNIX socket ignores TCP_NODELAY gracefully without panicking
    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const sock_path = try std.fmt.allocPrint(alloc, "/tmp/hz-netutil-test-{s}.sock", .{&hex});
    defer alloc.free(sock_path);
    Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

    const ua = try Io.net.UnixAddress.init(sock_path);
    var userver = try ua.listen(io, .{});
    defer userver.deinit(io);
    setTcpNoDelay(userver.socket.handle);
    setSocketTimeout(userver.socket.handle, 500);
}

test "CaBundleCache lazily scans once across concurrent callers and populates std.http.Client" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var cache = CaBundleCache.init();
    defer cache.deinit(alloc);

    if (comptime !build_options.enable_tls) {
        try std.testing.expectError(error.TlsDisabled, cache.ensureLoaded(alloc, io));
        return;
    }

    try std.testing.expect(!cache.isLoaded());
    try std.testing.expectEqual(@as(usize, 0), cache.rescanCount());

    // Concurrent first load must only scan OS root certs once.
    const LoaderCtx = struct {
        cache: *CaBundleCache,
        alloc: Allocator,
        io: Io,
        fn run(ctx: *@This()) !void {
            _ = try ctx.cache.ensureLoaded(ctx.alloc, ctx.io);
        }
    };
    var lctx = LoaderCtx{ .cache = &cache, .alloc = alloc, .io = io };
    var f1 = try io.concurrent(LoaderCtx.run, .{&lctx});
    var f2 = try io.concurrent(LoaderCtx.run, .{&lctx});
    _ = try cache.ensureLoaded(alloc, io);
    try f1.await(io);
    try f2.await(io);

    try std.testing.expect(cache.isLoaded());
    try std.testing.expectEqual(@as(usize, 1), cache.rescanCount());

    // Subsequent call reuses cache without rescanning.
    _ = try cache.ensureLoaded(alloc, io);
    try std.testing.expectEqual(@as(usize, 1), cache.rescanCount());

    // Populating a fresh std.http.Client clones cached bundle cleanly without rescanning.
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    try cache.populateHttpClient(alloc, &client);
    try std.testing.expect(client.now != null);
    try std.testing.expectEqual(cache.bundle.bytes.items.len, client.ca_bundle.bytes.items.len);
    try std.testing.expectEqual(cache.bundle.map.size, client.ca_bundle.map.size);
    try std.testing.expectEqual(@as(usize, 1), cache.rescanCount());
}

/// Type-safe, zero-thread, poll-based I/O deadline wrapper around any `std.Io`.
///
/// Avoids setting kernel `SO_RCVTIMEO`/`SO_SNDTIMEO` directly on POSIX `Io.Threaded` sockets
/// (where `EAGAIN` from `recvmsg`/`sendmsg` trips `errnoBug` in Zig 0.17.1) and avoids copying
/// `orig_io.vtable` slots with mismatched `userdata` by generating static type-safe forwarders
/// for every `Io.VTable` entry at comptime.
pub const DeadlineIo = struct {
    orig_io: Io,
    deadline_ns: i96,

    const vtable: Io.VTable = buildVTable();

    pub fn init(orig_io: Io, timeout_ms: u32) DeadlineIo {
        const now_ns = Io.Clock.awake.now(orig_io).nanoseconds;
        return .{
            .orig_io = orig_io,
            .deadline_ns = now_ns + @as(i96, timeout_ms) * std.time.ns_per_ms,
        };
    }

    /// Refreshes the deadline to `now + timeout_ms` (e.g., per HTTP/1.1 keep-alive iteration).
    pub fn reset(self: *DeadlineIo, timeout_ms: u32) void {
        const now_ns = Io.Clock.awake.now(self.orig_io).nanoseconds;
        self.deadline_ns = now_ns + @as(i96, timeout_ms) * std.time.ns_per_ms;
    }

    pub fn io(self: *const DeadlineIo) Io {
        return .{
            .userdata = @ptrCast(@constCast(self)),
            .vtable = &vtable,
        };
    }

    fn waitReady(orig_io: Io, fd: Io.net.Socket.Handle, events: i16, deadline_ns: i96) bool {
        if (comptime !is_posix_sockets) return true;
        while (true) {
            const now_ns = Io.Clock.awake.now(orig_io).nanoseconds;
            if (now_ns >= deadline_ns) return false;
            const rem_ns = deadline_ns - now_ns;
            const rem_ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            const poll_ms: i32 = @intCast(@min(rem_ms, @as(i96, std.math.maxInt(i32))));
            var pfd = [_]std.posix.pollfd{.{
                .fd = fd,
                .events = events,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, poll_ms) catch return true;
            if (rc == 0) {
                if (Io.Clock.awake.now(orig_io).nanoseconds >= deadline_ns) return false;
                continue;
            }
            return true;
        }
    }

    fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const self: *const DeadlineIo = @ptrCast(@alignCast(userdata.?));
        if (comptime is_posix_sockets) {
            switch (op) {
                .net_read => |o| {
                    if (!waitReady(self.orig_io, o.socket_handle, std.posix.POLL.IN, self.deadline_ns)) {
                        return .{ .net_read = error.ConnectionTimedOut };
                    }
                },
                .net_write => |o| {
                    if (!waitReady(self.orig_io, o.socket_handle, std.posix.POLL.OUT, self.deadline_ns)) {
                        return .{ .net_write = error.ConnectionTimedOut };
                    }
                },
                else => {},
            }
        }
        return self.orig_io.vtable.operate(self.orig_io.userdata, op);
    }

    fn unsupportedNetWriteFile(
        _: ?*anyopaque,
        _: Io.net.Socket.Handle,
        _: []const u8,
        _: *Io.File.Reader,
        _: Io.Limit,
    ) Io.net.Stream.Writer.WriteFileError!usize {
        return error.Unimplemented;
    }

    fn makeForwarder(comptime field_name: []const u8, comptime FnPtr: type) FnPtr {
        const fn_info = @typeInfo(@typeInfo(FnPtr).pointer.child).@"fn";
        const R = fn_info.return_type.?;
        const P = fn_info.param_types;
        return switch (P.len) {
            1 => &struct {
                fn f(ud: ?*anyopaque) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata);
                }
            }.f,
            2 => &struct {
                fn f(ud: ?*anyopaque, a1: P[1].?) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata, a1);
                }
            }.f,
            3 => &struct {
                fn f(ud: ?*anyopaque, a1: P[1].?, a2: P[2].?) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata, a1, a2);
                }
            }.f,
            4 => &struct {
                fn f(ud: ?*anyopaque, a1: P[1].?, a2: P[2].?, a3: P[3].?) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata, a1, a2, a3);
                }
            }.f,
            5 => &struct {
                fn f(ud: ?*anyopaque, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata, a1, a2, a3, a4);
                }
            }.f,
            6 => &struct {
                fn f(ud: ?*anyopaque, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?, a5: P[5].?) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata, a1, a2, a3, a4, a5);
                }
            }.f,
            7 => &struct {
                fn f(ud: ?*anyopaque, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?, a5: P[5].?, a6: P[6].?) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata, a1, a2, a3, a4, a5, a6);
                }
            }.f,
            8 => &struct {
                fn f(ud: ?*anyopaque, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?, a5: P[5].?, a6: P[6].?, a7: P[7].?) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata, a1, a2, a3, a4, a5, a6, a7);
                }
            }.f,
            9 => &struct {
                fn f(ud: ?*anyopaque, a1: P[1].?, a2: P[2].?, a3: P[3].?, a4: P[4].?, a5: P[5].?, a6: P[6].?, a7: P[7].?, a8: P[8].?) R {
                    const self: *const DeadlineIo = @ptrCast(@alignCast(ud.?));
                    return @field(self.orig_io.vtable, field_name)(self.orig_io.userdata, a1, a2, a3, a4, a5, a6, a7, a8);
                }
            }.f,
            else => @compileError("DeadlineIo: unsupported Io.VTable parameter count for " ++ field_name),
        };
    }

    fn buildVTable() Io.VTable {
        var vt: Io.VTable = undefined;
        const si = @typeInfo(Io.VTable).@"struct";
        inline for (si.field_names, si.field_types) |field_name, FieldType| {
            if (std.mem.eql(u8, field_name, "operate")) {
                @field(vt, field_name) = operate;
            } else if (std.mem.eql(u8, field_name, "netWriteFile")) {
                @field(vt, field_name) = unsupportedNetWriteFile;
            } else {
                @field(vt, field_name) = makeForwarder(field_name, FieldType);
            }
        }
        return vt;
    }
};

test "DeadlineIo safely forwards non-operate vtable slots and times out blocked socket reads without panicking" {
    const io = std.testing.io;
    var dl = DeadlineIo.init(io, 60);
    const wrapped = dl.io();

    // Non-operate slot (`now`) must forward to `orig_io.userdata` cleanly without type confusion.
    const t0 = Io.Clock.awake.now(wrapped);
    try std.testing.expect(t0.nanoseconds >= 0);

    if (comptime !is_posix_sockets) return;

    const loopback = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var srv = try loopback.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    const port = srv.socket.address.getPort();

    var client = try (Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable).connect(io, .{
        .mode = .stream,
        .protocol = .tcp,
    });
    defer client.close(io);
    var accepted = try srv.accept(io);
    defer accepted.close(io);

    dl.reset(50);
    var rbuf: [64]u8 = undefined;
    var sr = client.reader(dl.io(), &rbuf);
    const res = sr.interface.takeByte();
    try std.testing.expectError(error.ReadFailed, res);
    try std.testing.expectEqual(error.ConnectionTimedOut, sr.err.?);
}
