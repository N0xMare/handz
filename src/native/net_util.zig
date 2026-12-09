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

pub fn isValidHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c == ':' or c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

pub fn isValidHeaderValue(value: []const u8) bool {
    for (value) |c| {
        if (c == '\r' or c == '\n' or c == 0) return false;
    }
    return true;
}

pub fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

/// Converts a timeout in seconds (`f64`) to clamped milliseconds (`u32`), returning `0`
/// for non-positive or non-finite values. Positive values clamp to `[1, 3_600_000]` ms.
pub fn timeoutSecondsToMs(timeout_s: f64) u32 {
    if (!std.math.isFinite(timeout_s) or timeout_s <= 0.0) return 0;
    const clamped = @min(timeout_s, 3600.0);
    const ms_f = @max(1.0, @round(clamped * 1000.0));
    return @intFromFloat(ms_f);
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

test "setTcpNoDelay configures TCP sockets safely and ignores AF_UNIX" {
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

    try fut.await(io);

    // 2. AF_UNIX socket ignores TCP_NODELAY gracefully without panicking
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

/// Type-safe, zero-thread, poll-based I/O deadline & cancellation wrapper around any `std.Io`.
///
/// Covers TCP connect (`netConnectIp`), `AF_UNIX` connect (`netConnectUnix`), TLS handshakes,
/// proxy `CONNECT` tunnels, and socket reads/writes (`operate`) without kernel `SO_RCVTIMEO` /
/// `SO_SNDTIMEO` (where `EAGAIN` trips `errnoBug` in Zig 0.17.1 `Io.Threaded`), and generates
/// static type-safe forwarders for every remaining `Io.VTable` entry at comptime.
pub const DeadlineIo = struct {
    orig_io: Io,
    deadline_ns: ?i96,
    hooks: SocketHooks = .{},
    timed_out: bool = false,

    pub const SocketHooks = struct {
        ctx: ?*anyopaque = null,
        track: ?*const fn (?*anyopaque, std.posix.fd_t) error{Cancelled}!void = null,
        clear_if_fd: ?*const fn (?*anyopaque, std.posix.fd_t) void = null,
        is_aborted: ?*const fn (?*anyopaque) bool = null,
    };

    const vtable: Io.VTable = buildVTable();

    pub fn init(orig_io: Io, timeout_ms: u32) DeadlineIo {
        return initWithHooks(orig_io, timeout_ms, .{});
    }

    pub fn initWithHooks(orig_io: Io, timeout_ms: u32, hooks: SocketHooks) DeadlineIo {
        const deadline_ns: ?i96 = if (timeout_ms == 0)
            null
        else
            Io.Clock.awake.now(orig_io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;
        return .{
            .orig_io = orig_io,
            .deadline_ns = deadline_ns,
            .hooks = hooks,
            .timed_out = false,
        };
    }

    /// Refreshes the deadline to `now + timeout_ms` (or disables the deadline when `timeout_ms == 0`).
    pub fn reset(self: *DeadlineIo, timeout_ms: u32) void {
        self.timed_out = false;
        if (timeout_ms == 0) {
            self.deadline_ns = null;
            return;
        }
        const now_ns = Io.Clock.awake.now(self.orig_io).nanoseconds;
        self.deadline_ns = now_ns + @as(i96, timeout_ms) * std.time.ns_per_ms;
    }

    /// Sets an already-computed monotonic deadline (nanoseconds) without an extra `clock_gettime`.
    pub fn setDeadlineNs(self: *DeadlineIo, deadline_ns: ?i96) void {
        self.timed_out = false;
        self.deadline_ns = deadline_ns;
    }

    pub fn io(self: *const DeadlineIo) Io {
        return .{
            .userdata = @ptrCast(@constCast(self)),
            .vtable = &vtable,
        };
    }

    fn isAborted(self: *const DeadlineIo) bool {
        if (self.hooks.is_aborted) |cb| return cb(self.hooks.ctx);
        return false;
    }

    const WaitOutcome = enum { ready, timed_out, cancelled };

    fn waitReady(
        orig_io: Io,
        fd: Io.net.Socket.Handle,
        events: i16,
        deadline_ns_opt: ?i96,
        hooks: SocketHooks,
        cancel_slice_ms: i32,
    ) WaitOutcome {
        if (comptime !is_posix_sockets) return .ready;
        if (deadline_ns_opt == null and hooks.is_aborted == null) return .ready;
        while (true) {
            if (hooks.is_aborted) |cb| {
                if (cb(hooks.ctx)) return .cancelled;
            }
            var poll_ms: i32 = cancel_slice_ms;
            if (deadline_ns_opt) |deadline_ns| {
                const now_ns = Io.Clock.awake.now(orig_io).nanoseconds;
                if (now_ns >= deadline_ns) return .timed_out;
                const rem_ns = deadline_ns - now_ns;
                const rem_ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                const rem_i32: i32 = @intCast(@min(rem_ms, @as(i96, std.math.maxInt(i32))));
                poll_ms = if (hooks.is_aborted != null) @min(rem_i32, cancel_slice_ms) else rem_i32;
            }
            var pfd = [_]std.posix.pollfd{.{
                .fd = fd,
                .events = events,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, poll_ms) catch return .ready;
            if (rc == 0) {
                if (hooks.is_aborted) |cb| {
                    if (cb(hooks.ctx)) return .cancelled;
                }
                if (deadline_ns_opt) |deadline_ns| {
                    if (Io.Clock.awake.now(orig_io).nanoseconds >= deadline_ns) return .timed_out;
                }
                continue;
            }
            if (hooks.is_aborted) |cb| {
                if (cb(hooks.ctx)) return .cancelled;
            }
            return .ready;
        }
    }

    fn setFdNonBlocking(fd: std.posix.fd_t, nonblock: bool) bool {
        if (comptime !is_posix_sockets) return false;
        const zero_arg: if (builtin.link_libc) c_int else usize = 0;
        const get_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, zero_arg);
        if (std.posix.errno(get_rc) != .SUCCESS) return false;
        const cur_u32: u32 = @intCast(get_rc);
        var flags: std.posix.O = @bitCast(cur_u32);
        flags.NONBLOCK = nonblock;
        const new_u32: u32 = @bitCast(flags);
        const set_arg: if (builtin.link_libc) c_int else usize = if (builtin.link_libc) @bitCast(new_u32) else new_u32;
        return std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFL, set_arg)) == .SUCCESS;
    }

    fn setFdCloexec(fd: std.posix.fd_t) void {
        if (comptime !is_posix_sockets) return;
        const arg: if (builtin.link_libc) c_int else usize = @intCast(std.posix.FD_CLOEXEC);
        _ = std.posix.system.fcntl(fd, std.posix.F.SETFD, arg);
    }

    const PosixAddr = extern union {
        any: std.posix.sockaddr,
        in: std.posix.sockaddr.in,
        in6: std.posix.sockaddr.in6,
    };

    const PosixUnixAddr = extern union {
        any: std.posix.sockaddr,
        un: std.posix.sockaddr.un,
    };

    fn mapIpConnectErrno(e: std.posix.E) Io.net.IpAddress.ConnectError {
        return switch (e) {
            .ADDRNOTAVAIL => error.AddressUnavailable,
            .AFNOSUPPORT => error.AddressFamilyUnsupported,
            .AGAIN, .INPROGRESS => error.WouldBlock,
            .ALREADY => error.ConnectionPending,
            .CONNREFUSED => error.ConnectionRefused,
            .CONNRESET => error.ConnectionResetByPeer,
            .HOSTUNREACH => error.HostUnreachable,
            .NETUNREACH => error.NetworkUnreachable,
            .TIMEDOUT => error.Timeout,
            .ACCES, .PERM => error.AccessDenied,
            .NETDOWN => error.NetworkDown,
            .NOBUFS, .NOMEM => error.SystemResources,
            else => error.Unexpected,
        };
    }

    fn mapUnixConnectErrno(e: std.posix.E) Io.net.UnixAddress.ConnectError {
        return switch (e) {
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .AGAIN, .INPROGRESS, .TIMEDOUT => error.WouldBlock,
            .CONNREFUSED => error.ConnectionRefused,
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotDir,
            .LOOP => error.SymLinkLoop,
            .ROFS => error.ReadOnlyFileSystem,
            .NETDOWN => error.NetworkDown,
            .AFNOSUPPORT => error.AddressFamilyUnsupported,
            .NOBUFS, .NOMEM => error.SystemResources,
            else => error.Unexpected,
        };
    }

    fn openNonBlockingSocket(family: std.posix.sa_family_t, sock_type: u32, proto: u32) !std.posix.fd_t {
        const use_sock_flags = comptime (!builtin.os.tag.isDarwin() and @hasDecl(std.posix.SOCK, "CLOEXEC") and @hasDecl(std.posix.SOCK, "NONBLOCK"));
        const flags: u32 = sock_type | (if (use_sock_flags) (std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK) else 0);
        const fd: std.posix.fd_t = while (true) {
            const rc = std.posix.system.socket(family, flags, proto);
            switch (std.posix.errno(rc)) {
                .SUCCESS => break @intCast(rc),
                .INTR => continue,
                .AFNOSUPPORT => return error.AddressFamilyUnsupported,
                .MFILE => return error.ProcessFdQuotaExceeded,
                .NFILE => return error.SystemFdQuotaExceeded,
                .NOBUFS, .NOMEM => return error.SystemResources,
                .PROTONOSUPPORT => return error.ProtocolUnsupportedByAddressFamily,
                .PROTOTYPE => return error.SocketModeUnsupported,
                .INVAL => return error.ProtocolUnsupportedBySystem,
                else => return error.Unexpected,
            }
        };
        errdefer _ = std.posix.system.close(fd);
        if (comptime !use_sock_flags) {
            setFdCloexec(fd);
            if (!setFdNonBlocking(fd, true)) return error.Unexpected;
        }
        return fd;
    }

    fn readSocketError(fd: std.posix.fd_t) std.posix.E {
        var so_err: c_int = 0;
        var so_len: std.posix.socklen_t = @sizeOf(c_int);
        const rc = std.posix.system.getsockopt(
            fd,
            std.posix.SOL.SOCKET,
            std.posix.SO.ERROR,
            std.mem.asBytes(&so_err).ptr,
            &so_len,
        );
        if (std.posix.errno(rc) != .SUCCESS) return .INVAL;
        if (so_err == 0) return .SUCCESS;
        return @fromBackingInt(@intCast(so_err));
    }

    fn netConnectIp(
        userdata: ?*anyopaque,
        address: *const Io.net.IpAddress,
        options: Io.net.IpAddress.ConnectOptions,
    ) Io.net.IpAddress.ConnectError!Io.net.Socket {
        const self: *DeadlineIo = @ptrCast(@alignCast(userdata.?));
        if (comptime !is_posix_sockets) {
            return self.orig_io.vtable.netConnectIp(self.orig_io.userdata, address, options);
        }
        if (self.deadline_ns == null and self.hooks.track == null and self.hooks.is_aborted == null) {
            return self.orig_io.vtable.netConnectIp(self.orig_io.userdata, address, options);
        }
        if (self.isAborted()) return error.Canceled;

        const family: std.posix.sa_family_t = switch (address.*) {
            .ip4 => std.posix.AF.INET,
            .ip6 => std.posix.AF.INET6,
        };
        const sock_type: u32 = switch (options.mode) {
            .stream => std.posix.SOCK.STREAM,
            .dgram => std.posix.SOCK.DGRAM,
            .seqpacket => std.posix.SOCK.SEQPACKET,
            .raw => std.posix.SOCK.RAW,
            .rdm => if (@hasDecl(std.posix.SOCK, "RDM")) std.posix.SOCK.RDM else return error.OptionUnsupported,
        };
        const proto: u32 = if (options.protocol) |p| @backingInt(p) else 0;
        const fd = try openNonBlockingSocket(family, sock_type, proto);
        var tracked = false;
        errdefer {
            if (tracked) {
                if (self.hooks.clear_if_fd) |clear_fn| clear_fn(self.hooks.ctx, fd);
            }
            _ = std.posix.system.close(fd);
        }

        if (self.hooks.track) |track_fn| {
            track_fn(self.hooks.ctx, fd) catch return error.Canceled;
            tracked = true;
        }

        var storage: PosixAddr = undefined;
        const addr_len: std.posix.socklen_t = switch (address.*) {
            .ip4 => |ip4| blk: {
                const raw_addr: *align(1) const u32 = @ptrCast(&ip4.bytes);
                storage.in = .{
                    .port = std.mem.nativeToBig(u16, ip4.port),
                    .addr = raw_addr.*,
                };
                break :blk @sizeOf(std.posix.sockaddr.in);
            },
            .ip6 => |*ip6| blk: {
                storage.in6 = .{
                    .port = std.mem.nativeToBig(u16, ip6.port),
                    .flowinfo = ip6.flow,
                    .addr = ip6.bytes,
                    .scope_id = ip6.interface.index,
                };
                break :blk @sizeOf(std.posix.sockaddr.in6);
            },
        };

        const rc = std.posix.system.connect(fd, &storage.any, addr_len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            .INPROGRESS, .AGAIN, .INTR => {
                switch (waitReady(self.orig_io, fd, std.posix.POLL.OUT, self.deadline_ns, self.hooks, 50)) {
                    .ready => {},
                    .cancelled => return error.Canceled,
                    .timed_out => {
                        self.timed_out = true;
                        return error.Timeout;
                    },
                }
                const so_e = readSocketError(fd);
                if (so_e != .SUCCESS) return mapIpConnectErrno(so_e);
            },
            else => |e| return mapIpConnectErrno(e),
        }

        if (!setFdNonBlocking(fd, false)) return error.Unexpected;

        var local_storage: PosixAddr = undefined;
        var local_len: std.posix.socklen_t = @sizeOf(PosixAddr);
        const gn_rc = std.posix.system.getsockname(fd, &local_storage.any, &local_len);
        const local_addr: Io.net.IpAddress = if (std.posix.errno(gn_rc) == .SUCCESS) switch (local_storage.any.family) {
            std.posix.AF.INET => blk: {
                const bytes_ptr: *const [4]u8 = @ptrCast(&local_storage.in.addr);
                break :blk .{ .ip4 = .{
                    .port = std.mem.bigToNative(u16, local_storage.in.port),
                    .bytes = bytes_ptr.*,
                } };
            },
            std.posix.AF.INET6 => .{ .ip6 = .{
                .port = std.mem.bigToNative(u16, local_storage.in6.port),
                .bytes = local_storage.in6.addr,
                .flow = local_storage.in6.flowinfo,
                .interface = .{ .index = local_storage.in6.scope_id },
            } },
            else => .{ .ip4 = .loopback(0) },
        } else .{ .ip4 = .loopback(0) };

        return .{ .handle = fd, .address = local_addr };
    }

    fn netConnectUnix(
        userdata: ?*anyopaque,
        address: *const Io.net.UnixAddress,
    ) Io.net.UnixAddress.ConnectError!Io.net.Socket.Handle {
        const self: *DeadlineIo = @ptrCast(@alignCast(userdata.?));
        if (comptime !is_posix_sockets) {
            return self.orig_io.vtable.netConnectUnix(self.orig_io.userdata, address);
        }
        if (self.deadline_ns == null and self.hooks.track == null and self.hooks.is_aborted == null) {
            return self.orig_io.vtable.netConnectUnix(self.orig_io.userdata, address);
        }
        if (self.isAborted()) return error.Canceled;

        const fd = openNonBlockingSocket(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0) catch |err| switch (err) {
            error.ProtocolUnsupportedByAddressFamily => return error.AddressFamilyUnsupported,
            else => |e| return e,
        };
        var tracked = false;
        errdefer {
            if (tracked) {
                if (self.hooks.clear_if_fd) |clear_fn| clear_fn(self.hooks.ctx, fd);
            }
            _ = std.posix.system.close(fd);
        }

        if (self.hooks.track) |track_fn| {
            track_fn(self.hooks.ctx, fd) catch return error.Canceled;
            tracked = true;
        }

        var storage: PosixUnixAddr = .{ .un = std.mem.zeroes(std.posix.sockaddr.un) };
        storage.un.family = std.posix.AF.UNIX;
        var path_len = address.path.len;
        if (path_len > storage.un.path.len) return error.FileNotFound;
        @memcpy(storage.un.path[0..path_len], address.path);
        if (storage.un.path.len - path_len > 0) {
            storage.un.path[path_len] = 0;
            path_len += 1;
        }
        const addr_len: std.posix.socklen_t = @intCast(@offsetOf(std.posix.sockaddr.un, "path") + path_len);
        if (@hasField(std.posix.sockaddr.un, "len")) {
            storage.un.len = @intCast(addr_len);
        }

        const rc = std.posix.system.connect(fd, &storage.any, addr_len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            .INPROGRESS, .AGAIN, .INTR => {
                switch (waitReady(self.orig_io, fd, std.posix.POLL.OUT, self.deadline_ns, self.hooks, 50)) {
                    .ready => {},
                    .cancelled => return error.Canceled,
                    .timed_out => {
                        self.timed_out = true;
                        return error.WouldBlock;
                    },
                }
                const so_e = readSocketError(fd);
                if (so_e != .SUCCESS) return mapUnixConnectErrno(so_e);
            },
            else => |e| return mapUnixConnectErrno(e),
        }

        if (!setFdNonBlocking(fd, false)) return error.Unexpected;
        return fd;
    }

    fn netClose(userdata: ?*anyopaque, sockets: []const Io.net.Socket) void {
        const self: *DeadlineIo = @ptrCast(@alignCast(userdata.?));
        if (self.hooks.clear_if_fd) |clear_fn| {
            for (sockets) |s| clear_fn(self.hooks.ctx, s.handle);
        }
        self.orig_io.vtable.netClose(self.orig_io.userdata, sockets);
    }

    fn isAgainErrno(e: std.posix.E) bool {
        if (e == .AGAIN) return true;
        if (comptime @hasField(std.posix.E, "WOULDBLOCK")) {
            if (e == .WOULDBLOCK) return true;
        }
        return false;
    }

    /// Non-blocking `MSG.DONTWAIT` fast path for `.net_read`: when bytes are already queued
    /// in the kernel socket buffer, completes the read in 1 syscall (skipping `clock_gettime` +
    /// `poll` + blocking `recvmsg`). On `EAGAIN`/`EWOULDBLOCK`, returns `null` so `operate`
    /// falls through to `waitReady` + `orig_io.vtable.operate` without ever exposing `EAGAIN`
    /// to `std.Io.Threaded` or mutating `O_NONBLOCK` on shared keep-alive sockets.
    fn tryFastNetRead(
        self: *DeadlineIo,
        fd: Io.net.Socket.Handle,
        data: [][]u8,
        control: []u8,
    ) Io.Cancelable!?Io.Operation.NetRead.Result {
        if (comptime !is_posix_sockets or !@hasDecl(std.posix.MSG, "DONTWAIT")) return null;
        if (control.len > 0) return null;

        var iovecs_buf: [8]std.posix.iovec = undefined;
        var iov_len: usize = 0;
        for (data) |buf| {
            if (buf.len == 0) continue;
            if (iov_len < iovecs_buf.len) {
                iovecs_buf[iov_len] = .{ .base = buf.ptr, .len = buf.len };
                iov_len += 1;
            } else {
                break;
            }
        }
        if (iov_len == 0) return null;

        const flags: u32 = std.posix.MSG.DONTWAIT;
        while (true) {
            if (self.isAborted()) return error.Canceled;
            const rc = if (iov_len == 1)
                std.posix.system.recvfrom(fd, @ptrCast(iovecs_buf[0].base), iovecs_buf[0].len, flags, null, null)
            else blk: {
                var msg: std.posix.msghdr = .{
                    .name = null,
                    .namelen = 0,
                    .iov = &iovecs_buf,
                    .iovlen = @intCast(iov_len),
                    .control = null,
                    .controllen = 0,
                    .flags = 0,
                };
                break :blk std.posix.system.recvmsg(fd, &msg, flags);
            };
            const e = std.posix.errno(rc);
            switch (e) {
                .SUCCESS => return @as(Io.Operation.NetRead.Result, .{ .data_len = @intCast(rc) }),
                .INTR => continue,
                .CONNRESET => return if (self.isAborted()) error.Canceled else @as(Io.Operation.NetRead.Result, error.ConnectionResetByPeer),
                .NOTCONN, .PIPE => return if (self.isAborted()) error.Canceled else @as(Io.Operation.NetRead.Result, error.SocketUnconnected),
                .TIMEDOUT => return if (self.isAborted()) error.Canceled else @as(Io.Operation.NetRead.Result, error.ConnectionTimedOut),
                .NETDOWN => return if (self.isAborted()) error.Canceled else @as(Io.Operation.NetRead.Result, error.NetworkDown),
                .NOBUFS, .NOMEM => return if (self.isAborted()) error.Canceled else @as(Io.Operation.NetRead.Result, error.SystemResources),
                .ACCES => return if (self.isAborted()) error.Canceled else @as(Io.Operation.NetRead.Result, error.AccessDenied),
                else => {
                    if (self.isAborted()) return error.Canceled;
                    if (isAgainErrno(e)) return null;
                    return null;
                },
            }
        }
    }

    fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const self: *DeadlineIo = @ptrCast(@alignCast(userdata.?));
        if (comptime is_posix_sockets) {
            switch (op) {
                .net_read => |o| {
                    if (try self.tryFastNetRead(o.socket_handle, o.data, o.control)) |fast_res| {
                        return .{ .net_read = fast_res };
                    }
                    switch (waitReady(self.orig_io, o.socket_handle, std.posix.POLL.IN, self.deadline_ns, self.hooks, 250)) {
                        .ready => {},
                        .cancelled => return error.Canceled,
                        .timed_out => {
                            self.timed_out = true;
                            return .{ .net_read = error.ConnectionTimedOut };
                        },
                    }
                },
                .net_write => |o| {
                    switch (waitReady(self.orig_io, o.socket_handle, std.posix.POLL.OUT, self.deadline_ns, self.hooks, 250)) {
                        .ready => {},
                        .cancelled => return error.Canceled,
                        .timed_out => {
                            self.timed_out = true;
                            return .{ .net_write = error.ConnectionTimedOut };
                        },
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
            } else if (std.mem.eql(u8, field_name, "netConnectIp")) {
                @field(vt, field_name) = netConnectIp;
            } else if (std.mem.eql(u8, field_name, "netConnectUnix")) {
                @field(vt, field_name) = netConnectUnix;
            } else if (std.mem.eql(u8, field_name, "netClose")) {
                @field(vt, field_name) = netClose;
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

test "DeadlineIo MSG_DONTWAIT fast-path reads buffered data cleanly, times out on empty socket, and handles EOF" {
    if (comptime !is_posix_sockets) return;
    const io = std.testing.io;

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
    var accepted_open = true;
    defer if (accepted_open) accepted.close(io);

    // Pre-buffer payload in the kernel recv buffer before reading through DeadlineIo.
    var wbuf: [64]u8 = undefined;
    var sw = accepted.writer(io, &wbuf);
    try sw.interface.writeAll("hello-fast-path!");
    try sw.interface.flush();
    io.sleep(.fromMilliseconds(5), .awake) catch {};

    var dl = DeadlineIo.init(io, 500);
    var rbuf: [8]u8 = undefined;
    var sr = client.reader(dl.io(), &rbuf);

    // 1. Fast-path read (both single-iovec and multi-iovec readSliceAll) succeeds without timeout.
    var got: [16]u8 = undefined;
    try sr.interface.readSliceAll(&got);
    try std.testing.expectEqualStrings("hello-fast-path!", &got);
    try std.testing.expect(!dl.timed_out);

    // 2. Socket is now empty -> MSG_DONTWAIT gets EAGAIN -> falls through to waitReady and times out cleanly.
    dl.reset(45);
    try std.testing.expectError(error.ReadFailed, sr.interface.takeByte());
    try std.testing.expectEqual(error.ConnectionTimedOut, sr.err.?);
    try std.testing.expect(dl.timed_out);

    // 3. Peer closes -> fast-path recv returns 0 -> clean EndOfStream without timeout.
    accepted.close(io);
    accepted_open = false;
    io.sleep(.fromMilliseconds(5), .awake) catch {};
    dl.reset(500);
    sr = client.reader(dl.io(), &rbuf);
    try std.testing.expectError(error.EndOfStream, sr.interface.takeByte());
    try std.testing.expect(!dl.timed_out);
}
