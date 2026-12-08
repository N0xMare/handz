//! Shared POSIX async-signal-safe, errno-preserving, `SIG_IGN`-respecting,
//! zero-wakeup self-pipe `SIGINT`/`SIGTERM` guard for CLI, daemon, and MCP servers.

const std = @import("std");
const builtin = @import("builtin");
const native = @import("native");

const runner = native.runner;

pub const is_posix_signals = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

/// Standard POSIX shell exit code for a signal (`SIGINT` -> 130, `SIGTERM` -> 143, else `128 +| sig`).
pub fn signalExitCode(sig: u8) u8 {
    return switch (sig) {
        2 => 130,
        15 => 143,
        else => 128 +| sig,
    };
}

/// Ignores `SIGPIPE` process-wide so peer disconnects yield `EPIPE` instead of terminating the daemon.
pub fn ignoreSigPipe() void {
    if (comptime !is_posix_signals) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &act, null);
}

/// Callback invoked outside signal context (from the watcher thread or `waitForStop()`)
/// when `SIGINT` or `SIGTERM` arrives.
pub const SignalCallback = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, sig: u8) void,
};

pub const Options = struct {
    /// Optional `RunControl` cancelled automatically when a stop signal arrives.
    control: ?*runner.RunControl = null,
    /// Optional atomic flag set to `true` when a stop signal arrives.
    stop_flag: ?*std.atomic.Value(bool) = null,
    /// Optional callback invoked when a stop signal arrives.
    on_signal: ?SignalCallback = null,
    /// When `null` (default), spawns a zero-wakeup watcher thread whenever `control`,
    /// `stop_flag`, or `on_signal` is provided. Set to `false` when the caller will block
    /// in `waitForStop()` or poll `readFd()` directly.
    spawn_watcher: ?bool = null,
};

var g_signal_received: std.atomic.Value(u8) = .init(0);
var g_signal_pipe_w: std.atomic.Value(i32) = .init(-1);

pub const SignalGuard = if (is_posix_signals) struct {
    const Self = @This();

    const WatcherCtx = struct {
        read_fd: std.posix.fd_t,
        control: ?*runner.RunControl,
        stop_flag: ?*std.atomic.Value(bool),
        on_signal: ?SignalCallback,
        manual_stop: *std.atomic.Value(bool),

        fn dispatchSignal(self: *const WatcherCtx, sig: u8) void {
            if (self.stop_flag) |flag| {
                flag.store(true, .seq_cst);
            }
            if (self.control) |ctrl| {
                ctrl.cancel();
            }
            if (self.on_signal) |cb| {
                cb.func(cb.ctx, sig);
            }
        }

        fn waitAndDispatch(ctx: *WatcherCtx) u8 {
            if (ctx.read_fd < 0) return g_signal_received.load(.acquire);
            if (ctx.manual_stop.load(.acquire)) return g_signal_received.load(.acquire);

            var pfd = [_]std.posix.pollfd{.{
                .fd = ctx.read_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            while (true) {
                if (ctx.manual_stop.load(.acquire)) return g_signal_received.load(.acquire);
                const ready = std.posix.poll(&pfd, -1) catch {
                    const sig = g_signal_received.load(.acquire);
                    if (sig != 0) {
                        ctx.dispatchSignal(sig);
                        return sig;
                    }
                    return 0;
                };
                if (ready == 0) continue;
                if ((pfd[0].revents & std.posix.POLL.NVAL) != 0) {
                    const sig = g_signal_received.load(.acquire);
                    if (sig != 0) ctx.dispatchSignal(sig);
                    return sig;
                }

                var buf: [16]u8 = undefined;
                while (true) {
                    const rc = std.posix.system.read(ctx.read_fd, &buf, buf.len);
                    switch (std.posix.errno(rc)) {
                        .SUCCESS => {
                            const n: usize = @intCast(rc);
                            if (n == 0) {
                                const sig = g_signal_received.load(.acquire);
                                if (sig != 0) ctx.dispatchSignal(sig);
                                return sig;
                            }
                            var saw_done = false;
                            for (buf[0..n]) |b| {
                                if (b != 0) {
                                    ctx.dispatchSignal(b);
                                    return b;
                                }
                                saw_done = true;
                            }
                            if (saw_done) return 0;
                        },
                        .INTR => continue,
                        .AGAIN => break,
                        else => {
                            const sig = g_signal_received.load(.acquire);
                            if (sig != 0) ctx.dispatchSignal(sig);
                            return sig;
                        },
                    }
                }
                if ((pfd[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                    const sig = g_signal_received.load(.acquire);
                    if (sig != 0) ctx.dispatchSignal(sig);
                    return sig;
                }
            }
        }

        fn run(ctx: *WatcherCtx) void {
            _ = ctx.waitAndDispatch();
        }
    };

    /// Async-signal-safe, errno-preserving `SIGINT`/`SIGTERM` handler.
    pub fn handler(sig: std.posix.SIG) callconv(.c) void {
        const saved_errno = if (comptime builtin.link_libc) std.c._errno().* else {};
        defer if (comptime builtin.link_libc) {
            std.c._errno().* = saved_errno;
        };

        const sig_code: u8 = if (sig == std.posix.SIG.INT) 2 else if (sig == std.posix.SIG.TERM) 15 else 1;
        _ = g_signal_received.cmpxchgStrong(0, sig_code, .acq_rel, .acquire);
        const fd = g_signal_pipe_w.load(.acquire);
        if (fd >= 0) {
            const b = [_]u8{sig_code};
            _ = std.posix.system.write(@intCast(fd), &b, 1);
        }
    }

    options: Options = .{},
    pipe_fds: [2]std.posix.fd_t = .{ -1, -1 },
    manual_stop: std.atomic.Value(bool) = .init(false),
    watcher_ctx: WatcherCtx = undefined,
    watcher: ?std.Thread = null,
    old_int: std.posix.Sigaction = undefined,
    old_term: std.posix.Sigaction = undefined,
    installed_sigint: bool = false,
    installed_sigterm: bool = false,
    installed: bool = false,

    pub fn init(options: Options) Self {
        return .{ .options = options };
    }

    /// Installs `SIGINT` and `SIGTERM` handlers (preserving any pre-existing `SIG_IGN`
    /// disposition) backed by a non-blocking cloexec self-pipe.
    /// `self` must remain at a stable address from `install()` until `deinit()`.
    pub fn install(self: *Self) void {
        if (self.installed) return;
        g_signal_received.store(0, .seq_cst);
        self.manual_stop.store(false, .seq_cst);

        var cur_int: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.INT, null, &cur_int);
        const want_sigint = cur_int.handler.handler != std.posix.SIG.IGN;

        var cur_term: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.TERM, null, &cur_term);
        const want_sigterm = cur_term.handler.handler != std.posix.SIG.IGN;

        if (!want_sigint and !want_sigterm) return;

        const fds = native.exec.process.createPipe(true, true) catch return;
        self.pipe_fds = fds;
        g_signal_pipe_w.store(@intCast(fds[1]), .release);

        self.watcher_ctx = .{
            .read_fd = fds[0],
            .control = self.options.control,
            .stop_flag = self.options.stop_flag,
            .on_signal = self.options.on_signal,
            .manual_stop = &self.manual_stop,
        };

        const want_watcher = self.options.spawn_watcher orelse
            (self.options.control != null or self.options.stop_flag != null or self.options.on_signal != null);
        if (want_watcher) {
            self.watcher = std.Thread.spawn(.{}, WatcherCtx.run, .{&self.watcher_ctx}) catch {
                g_signal_pipe_w.store(-1, .seq_cst);
                native.exec.process.closePipe(fds);
                self.pipe_fds = .{ -1, -1 };
                return;
            };
        }

        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        if (want_sigint) {
            std.posix.sigaction(std.posix.SIG.INT, &act, &self.old_int);
            self.installed_sigint = true;
        }
        if (want_sigterm) {
            std.posix.sigaction(std.posix.SIG.TERM, &act, &self.old_term);
            self.installed_sigterm = true;
        }
        self.installed = true;
    }

    /// Restores previous signal dispositions, wakes and joins any watcher thread,
    /// and closes the self-pipe. Safe to call multiple times or when never installed.
    pub fn deinit(self: *Self) void {
        if (!self.installed) return;
        self.installed = false;

        if (self.installed_sigint) {
            std.posix.sigaction(std.posix.SIG.INT, &self.old_int, null);
            self.installed_sigint = false;
        }
        if (self.installed_sigterm) {
            std.posix.sigaction(std.posix.SIG.TERM, &self.old_term, null);
            self.installed_sigterm = false;
        }
        g_signal_pipe_w.store(-1, .seq_cst);

        self.writeDoneByte();
        if (self.watcher) |th| {
            th.join();
            self.watcher = null;
        }
        native.exec.process.closePipe(self.pipe_fds);
        self.pipe_fds = .{ -1, -1 };
    }

    /// Programmatically triggers stop and wakes any thread blocked in `waitForStop()`
    /// or `poll(readFd())` without invoking signal callbacks.
    pub fn requestStop(self: *Self) void {
        self.manual_stop.store(true, .seq_cst);
        self.writeDoneByte();
    }

    /// Returns `true` if a stop signal was received or `requestStop()` was called.
    pub fn stopRequested(self: *const Self) bool {
        return g_signal_received.load(.acquire) != 0 or self.manual_stop.load(.acquire);
    }

    /// Returns the first signal code received (`2` for `SIGINT`, `15` for `SIGTERM`), or `0` if none.
    pub fn triggeredSignal(_: *const Self) u8 {
        return g_signal_received.load(.acquire);
    }

    /// Returns the pollable non-blocking read end of the self-pipe when installed without
    /// a background watcher thread, or `null` otherwise.
    pub fn readFd(self: *const Self) ?std.posix.fd_t {
        if (!self.installed or self.watcher != null or self.pipe_fds[0] < 0) return null;
        return self.pipe_fds[0];
    }

    /// Blocks with zero idle wakeups until a stop signal arrives or `requestStop()` is called.
    /// Returns the signal code (`2`/`15`), or `0` when woken programmatically or not installed.
    pub fn waitForStop(self: *Self) u8 {
        if (!self.installed) return g_signal_received.load(.acquire);
        if (self.watcher) |th| {
            th.join();
            self.watcher = null;
            return g_signal_received.load(.acquire);
        }
        return self.watcher_ctx.waitAndDispatch();
    }

    fn writeDoneByte(self: *const Self) void {
        if (self.pipe_fds[1] < 0) return;
        const done_byte = [_]u8{0};
        while (true) {
            const rc = std.posix.system.write(self.pipe_fds[1], &done_byte, 1);
            if (std.posix.errno(rc) != .INTR) break;
        }
    }
} else struct {
    const Self = @This();

    manual_stop: std.atomic.Value(bool) = .init(false),

    pub fn init(_: Options) Self {
        return .{};
    }
    pub fn install(_: *Self) void {}
    pub fn deinit(_: *Self) void {}
    pub fn requestStop(self: *Self) void {
        self.manual_stop.store(true, .seq_cst);
    }
    pub fn stopRequested(self: *const Self) bool {
        return self.manual_stop.load(.acquire);
    }
    pub fn triggeredSignal(_: *const Self) u8 {
        return 0;
    }
    pub fn readFd(_: *const Self) ?i32 {
        return null;
    }
    pub fn waitForStop(_: *Self) u8 {
        return 0;
    }
};

// =============================================================================
// Unit Tests
// =============================================================================

test "signalExitCode maps SIGINT, SIGTERM, and generic signals" {
    try std.testing.expectEqual(@as(u8, 130), signalExitCode(2));
    try std.testing.expectEqual(@as(u8, 143), signalExitCode(15));
    try std.testing.expectEqual(@as(u8, 129), signalExitCode(1));
    try std.testing.expectEqual(@as(u8, 255), signalExitCode(200));
}

test "SignalGuard forwards SIGINT to RunControl, stop_flag, and callback without leaks or wakeups" {
    if (comptime !is_posix_signals) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Normal teardown without signal does not cancel or invoke callback.
    {
        var ctrl = runner.RunControl.init(gpa, io);
        defer ctrl.deinit();
        var flag = std.atomic.Value(bool).init(false);
        var cb_sig = std.atomic.Value(u8).init(0);
        const Cb = struct {
            fn onSig(ctx: *anyopaque, sig: u8) void {
                const out: *std.atomic.Value(u8) = @ptrCast(@alignCast(ctx));
                out.store(sig, .seq_cst);
            }
        };

        var guard = SignalGuard.init(.{
            .control = &ctrl,
            .stop_flag = &flag,
            .on_signal = .{ .ctx = @ptrCast(&cb_sig), .func = Cb.onSig },
        });
        guard.install();
        guard.deinit();

        try std.testing.expect(!ctrl.isCancelled());
        try std.testing.expect(!flag.load(.acquire));
        try std.testing.expectEqual(@as(u8, 0), cb_sig.load(.acquire));
        try std.testing.expect(!guard.stopRequested());
        try std.testing.expectEqual(@as(u8, 0), guard.triggeredSignal());
    }

    // 2. Simulated SIGINT wakes watcher -> cancels RunControl, sets stop_flag, invokes callback.
    {
        var ctrl = runner.RunControl.init(gpa, io);
        defer ctrl.deinit();
        var flag = std.atomic.Value(bool).init(false);
        var cb_sig = std.atomic.Value(u8).init(0);
        const Cb = struct {
            fn onSig(ctx: *anyopaque, sig: u8) void {
                const out: *std.atomic.Value(u8) = @ptrCast(@alignCast(ctx));
                out.store(sig, .seq_cst);
            }
        };

        var guard = SignalGuard.init(.{
            .control = &ctrl,
            .stop_flag = &flag,
            .on_signal = .{ .ctx = @ptrCast(&cb_sig), .func = Cb.onSig },
        });
        guard.install();
        defer guard.deinit();

        SignalGuard.handler(std.posix.SIG.INT);
        var waited: usize = 0;
        while (cb_sig.load(.acquire) == 0 and waited < 1000) : (waited += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        try std.testing.expect(ctrl.isCancelled());
        try std.testing.expect(flag.load(.acquire));
        try std.testing.expectEqual(@as(u8, 2), cb_sig.load(.acquire));
        try std.testing.expect(guard.stopRequested());
        try std.testing.expectEqual(@as(u8, 2), guard.triggeredSignal());
    }
}

test "SignalGuard waitForStop blocks with zero wakeups and unblocks on SIGTERM or requestStop" {
    if (comptime !is_posix_signals) return;
    const io = std.testing.io;

    // 1. waitForStop() unblocks on SIGTERM in no-watcher mode and exposes readFd().
    {
        var flag = std.atomic.Value(bool).init(false);
        var guard = SignalGuard.init(.{
            .stop_flag = &flag,
            .spawn_watcher = false,
        });
        guard.install();
        defer guard.deinit();

        try std.testing.expect(guard.readFd() != null);

        const Trigger = struct {
            io: std.Io,
            fn run(ctx: *@This()) void {
                ctx.io.sleep(.fromMilliseconds(15), .awake) catch {};
                SignalGuard.handler(std.posix.SIG.TERM);
            }
        };
        var trig = Trigger{ .io = io };
        const th = try std.Thread.spawn(.{}, Trigger.run, .{&trig});
        defer th.join();

        const sig = guard.waitForStop();
        try std.testing.expectEqual(@as(u8, 15), sig);
        try std.testing.expect(flag.load(.acquire));
        try std.testing.expect(guard.stopRequested());
        try std.testing.expectEqual(@as(u8, 15), guard.triggeredSignal());
    }

    // 2. requestStop() unblocks waitForStop() returning 0 with stopRequested() == true.
    {
        var guard = SignalGuard.init(.{ .spawn_watcher = false });
        guard.install();
        defer guard.deinit();

        const Stopper = struct {
            io: std.Io,
            guard: *SignalGuard,
            fn run(ctx: *@This()) void {
                ctx.io.sleep(.fromMilliseconds(15), .awake) catch {};
                ctx.guard.requestStop();
            }
        };
        var st = Stopper{ .io = io, .guard = &guard };
        const th = try std.Thread.spawn(.{}, Stopper.run, .{&st});
        defer th.join();

        const sig = guard.waitForStop();
        try std.testing.expectEqual(@as(u8, 0), sig);
        try std.testing.expect(guard.stopRequested());
        try std.testing.expectEqual(@as(u8, 0), guard.triggeredSignal());
    }
}

test "SignalGuard preserves pre-existing SIG_IGN and libc errno" {
    if (comptime !is_posix_signals) return;

    // 1. Preserve pre-existing SIG_IGN disposition on SIGINT without overwriting it.
    {
        var orig_int: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.INT, null, &orig_int);
        defer std.posix.sigaction(std.posix.SIG.INT, &orig_int, null);

        const ign_act: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &ign_act, null);

        var guard = SignalGuard.init(.{ .spawn_watcher = false });
        guard.install();
        defer guard.deinit();

        try std.testing.expect(!guard.installed_sigint);
        var cur_int: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.INT, null, &cur_int);
        try std.testing.expectEqual(std.posix.SIG.IGN, cur_int.handler.handler);
    }

    // 2. Preserve libc errno even when pipe write fails with EBADF.
    if (comptime builtin.link_libc) {
        const fds = try native.exec.process.createPipe(true, true);
        defer native.exec.process.closePipe(fds);
        // Point write target at the read end of the pipe so write() fails with EBADF (no SIGPIPE).
        g_signal_pipe_w.store(@intCast(fds[0]), .seq_cst);
        g_signal_received.store(0, .seq_cst);
        defer {
            g_signal_pipe_w.store(-1, .seq_cst);
            g_signal_received.store(0, .seq_cst);
        }
        const sentinel_errno: @TypeOf(std.c._errno().*) = 12345;
        const prev_errno = std.c._errno().*;
        defer std.c._errno().* = prev_errno;
        std.c._errno().* = sentinel_errno;
        SignalGuard.handler(std.posix.SIG.INT);
        try std.testing.expectEqual(sentinel_errno, std.c._errno().*);
    }
}
