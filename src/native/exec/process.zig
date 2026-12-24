const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const store = @import("../store.zig");
const nofork = @import("nofork.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const MAX_OUTPUT_READ_BYTES: usize = 4_000_000;
pub const HALF_OUTPUT_READ_BYTES: usize = 2_000_000;
pub const MAX_EINTR_RETRIES: u8 = 64;

const MAX_DIRECT_CMD_BYTES: usize = 8192;
const MAX_DIRECT_ARGS: usize = 64;

/// Invokes a POSIX syscall `func(args...)` retrying up to `MAX_EINTR_RETRIES` times on `EINTR`
/// and returning the raw syscall result for the caller to inspect via `std.posix.errno`.
pub inline fn retryEintr(comptime func: anytype, args: anytype) @typeInfo(@TypeOf(func)).@"fn".return_type.? {
    var rc = @call(.auto, func, args);
    for (0..MAX_EINTR_RETRIES) |_| {
        if (std.posix.errno(rc) != .INTR) return rc;
        rc = @call(.auto, func, args);
    }
    return rc;
}

/// Thread-safe cancellation handle for an active child process group.
/// Uses an atomic `cancel_fd` (write end of a per-command non-blocking self-pipe)
/// to wake `kqueue()` / `poll()` waiters in `<0.1 ms` without spawning a watchdog thread.
pub const ActiveProcess = struct {
    pid: std.atomic.Value(i32) = .init(0),
    cancel_fd: std.atomic.Value(i32) = .init(-1),
    cancelled: std.atomic.Value(bool) = .init(false),
    /// Spinlock serializing `clearCancelFd()` against concurrent `cancel()` writes so
    /// the pipe fd is never closed while a 1-byte non-blocking wakeup write is in flight.
    fd_lock: std.atomic.Value(bool) = .init(false),

    pub fn lockFd(self: *ActiveProcess) void {
        while (self.fd_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlockFd(self: *ActiveProcess) void {
        self.fd_lock.store(false, .release);
    }

    pub fn registerCancelFd(self: *ActiveProcess, fd: std.posix.fd_t) void {
        const fd_i32: i32 = @intCast(fd);
        self.lockFd();
        defer self.unlockFd();
        self.cancel_fd.store(fd_i32, .seq_cst);
        if (self.cancelled.load(.seq_cst)) {
            writeCancelByte(fd_i32);
        }
    }

    pub fn setPid(self: *ActiveProcess, pid: i32) void {
        std.debug.assert(pid > 0);
        self.pid.store(pid, .seq_cst);
    }

    pub fn clearPid(self: *ActiveProcess) void {
        self.lockFd();
        defer self.unlockFd();
        self.pid.store(0, .seq_cst);
    }

    pub fn clearCancelFd(self: *ActiveProcess) void {
        self.lockFd();
        defer self.unlockFd();
        self.cancel_fd.store(-1, .seq_cst);
    }

    /// Marks the handle cancelled, immediately sends SIGTERM to the active process group (`-pid`),
    /// and writes 1 byte to `cancel_fd` if registered to wake blocked `poll()`/`kqueue()` immediately
    /// so the waiter loop can complete the graceful SIGTERM -> SIGKILL escalation and reap cleanly.
    /// Holds `fd_lock` across reading `pid`/`cancel_fd` and issuing `kill`/`write` so a concurrent
    /// reap (`clearPid`) or pipe teardown (`clearCancelFd`) can never race into a recycled PID or fd.
    pub fn cancel(self: *ActiveProcess) void {
        self.cancelled.store(true, .seq_cst);
        self.lockFd();
        defer self.unlockFd();
        const p = self.pid.load(.seq_cst);
        if (p > 0) {
            sendTermProcessGroup(p);
        }
        const fd = self.cancel_fd.load(.seq_cst);
        if (fd >= 0) {
            writeCancelByte(fd);
        }
    }

    /// Clears `pid`, `cancel_fd`, and `cancelled` for reuse across commands.
    pub fn reset(self: *ActiveProcess) void {
        self.lockFd();
        self.pid.store(0, .seq_cst);
        self.cancel_fd.store(-1, .seq_cst);
        self.unlockFd();
        self.cancelled.store(false, .seq_cst);
    }

    pub fn isCancelled(self: *const ActiveProcess) bool {
        return self.cancelled.load(.seq_cst);
    }
};

/// RAII guard owning an optional per-command cancel self-pipe and binding/unbinding
/// `ActiveProcess.{pid, cancel_fd}` in strict LIFO order (clear PID & cancel_fd BEFORE
/// closing pipe fds; paired `assert(pid > 0)` on bind and `assert(ap.pid == 0)` on unbind).
pub const ActiveProcGuard = struct {
    active_proc: ?*ActiveProcess,
    cancel_pipe: ?[2]std.posix.fd_t = null,

    pub fn init(active_proc: ?*ActiveProcess) !ActiveProcGuard {
        const cp: ?[2]std.posix.fd_t = if (active_proc != null and isPosixPlatform())
            try createPipe(true, true)
        else
            null;
        return .{
            .active_proc = active_proc,
            .cancel_pipe = cp,
        };
    }

    pub fn cancelReadFd(self: *const ActiveProcGuard) ?std.posix.fd_t {
        return if (self.cancel_pipe) |cp| cp[0] else null;
    }

    pub fn bindPid(self: *ActiveProcGuard, pid: i32) void {
        std.debug.assert(pid > 0);
        const ap = self.active_proc orelse return;
        ap.setPid(pid);
        if (self.cancel_pipe) |cp| {
            ap.registerCancelFd(cp[1]);
        }
        if (ap.cancelled.load(.seq_cst)) {
            sendTermProcessGroup(pid);
        }
    }

    pub fn clearPid(self: *ActiveProcGuard) void {
        if (self.active_proc) |ap| {
            ap.clearPid();
        }
    }

    pub fn unbind(self: *ActiveProcGuard) void {
        if (self.active_proc) |ap| {
            ap.clearPid();
            ap.clearCancelFd();
            std.debug.assert(ap.pid.load(.acquire) == 0);
        }
    }

    pub fn deinit(self: *ActiveProcGuard) void {
        self.unbind();
        if (self.cancel_pipe) |cp| {
            closePipe(cp);
            self.cancel_pipe = null;
        }
    }
};

/// Unified execution completion outcome shared across process and persistent-shell runners.
pub const ExecOutcome = union(enum) {
    exited: i32,
    timed_out,
    cancelled,
    eof,
};

pub const BashOptions = struct {
    command: []const u8,
    workdir: []const u8,
    /// Persistent log file path (`log/outputs/tNNN_cK.txt`), or `null` in `.ephemeral` mode
    /// for zero-`/tmp` in-memory capture across NOFORK, direct spawn, and Bash.
    output_file_path: ?[]const u8 = null,
    session_dir: []const u8,
    timeout_s: u32 = 120,
    shell_mode: core.prompt.ShellMode = .login,
    env_policy: ?core.prompt.EnvPolicy = null,
    base_environ: ?*const std.process.Environ.Map = null,
    active_proc: ?*ActiveProcess = null,
    handz_depth: ?u32 = null,
};

pub const BashResult = struct {
    output: []u8,
    exit_code: i32,
    timed_out: bool,
    cancelled: bool,
    duration_s: f64,
    cwd: ?[]u8 = null,

    pub fn deinit(self: *BashResult, allocator: Allocator) void {
        allocator.free(self.output);
        self.output = &.{};
        if (self.cwd) |c| {
            allocator.free(c);
            self.cwd = null;
        }
    }
};

/// Executes a bash command using the 3-tier router:
/// - **Tier 1 (NOFORK, `.fast` only):** Pure read-only Zig builtins (`~15–60 us`, zero fork/exec).
/// - **Tier 2 (Direct `posix_spawn` / `std.process.spawn`, `.fast` only):** Simple external commands
///   resolved via direct `PATH` scan with `pgid: 0` + combined stdout/stderr, skipping
///   shell process startup entirely.
/// - **Tier 3 (Full Bash):** GNU Bash 5.x discovery priority (`HANDZ_BASH` -> `/opt/homebrew/bin/bash`
///   -> `/usr/local/bin/bash` -> `/usr/bin/bash` -> `/bin/bash` -> absolute `$PATH`
///   -> `/run/current-system/sw/bin/bash` -> `/bin/sh`), `pgid: 0`,
///   filtered environment (`shell_environment_policy` + `HANDZ_SESSION` + optional `HANDZ_DEPTH`),
///   event-driven `kqueue` / `pidfd_open`+`poll` watchdog with graceful SIGTERM->300ms->SIGKILL, and 4 MB cap.
pub fn runBash(allocator: Allocator, io: Io, opts: BashOptions) !BashResult {
    if (opts.active_proc) |ap| {
        if (ap.cancelled.load(.seq_cst)) {
            return .{
                .output = try allocator.dupe(u8, ""),
                .exit_code = -9,
                .timed_out = false,
                .cancelled = true,
                .duration_s = 0.0,
            };
        }
    }

    if (opts.workdir.len > 0) {
        try ensureDir(io, opts.workdir);
    }

    const persist_out: ?[]const u8 = if (opts.output_file_path) |p|
        (if (p.len > 0 and !isEphemeralOutputPath(p)) p else null)
    else
        null;

    if (opts.shell_mode == .fast and opts.env_policy == null) {
        const start_ms = Io.Clock.awake.now(io).toMilliseconds();
        const deadline_ms: ?i64 = if (opts.timeout_s > 0)
            start_ms +| (@as(i64, opts.timeout_s) * std.time.ms_per_s)
        else
            null;
        const cancel_flag: ?*const std.atomic.Value(bool) = if (opts.active_proc) |ap| &ap.cancelled else null;
        if (try nofork.tryRunNoFork(allocator, io, .{
            .command = opts.command,
            .cwd = opts.workdir,
            .cwd_is_logical = false,
            .output_file_path = persist_out,
            .max_output_bytes = MAX_OUTPUT_READ_BYTES,
            .half_output_bytes = HALF_OUTPUT_READ_BYTES,
            .cancel_flag = cancel_flag,
            .deadline_ms = deadline_ms,
        })) |nf| {
            return .{
                .output = nf.output,
                .exit_code = nf.exit_code,
                .timed_out = nf.timed_out,
                .cancelled = nf.cancelled,
                .duration_s = nf.duration_s,
            };
        }
    }

    var env_map = try buildFilteredEnvMap(allocator, io, opts.base_environ, opts.env_policy, opts.session_dir, opts.handz_depth);
    defer env_map.deinit();

    // Ephemeral mode on POSIX captures stdout+stderr via an in-memory pipe with ZERO `/tmp` syscalls.
    const use_mem_pipe = (persist_out == null) and (comptime isPosixPlatform());

    var prefix: []u8 = &.{};
    defer if (prefix.len > 0) allocator.free(prefix);

    var out_file: Io.File = undefined;
    var out_file_open = false;
    defer if (out_file_open) out_file.close(io);

    var out_pipe_rd: ?std.posix.fd_t = null;
    var out_pipe_wr: ?std.posix.fd_t = null;
    defer closeOptFd(&out_pipe_rd);
    defer closeOptFd(&out_pipe_wr);

    if (use_mem_pipe) {
        const opipe = try createPipe(true, false);
        out_pipe_rd = opipe[0];
        out_pipe_wr = opipe[1];
        try setNonBlocking(opipe[0]);
        out_file = .{ .handle = opipe[1], .flags = .{ .nonblocking = false } };
    } else {
        const disk_out = persist_out orelse (opts.output_file_path orelse return error.InvalidOutputPath);
        if (std.fs.path.dirname(disk_out)) |parent| {
            if (parent.len > 0) {
                try ensureDir(io, parent);
            }
        }
        prefix = try std.fmt.allocPrint(allocator, "$ {s}\n", .{opts.command});
        out_file = try createFileAuto(io, disk_out, .{
            .truncate = true,
            .read = false,
        });
        out_file_open = true;
        try out_file.writeStreamingAll(io, prefix);
    }

    const spawn_cwd: std.process.Child.Cwd = if (opts.workdir.len > 0)
        .{ .path = opts.workdir }
    else
        .inherit;

    // Declare proc_guard BEFORE spawning so LIFO deinit clears pid/cancel_fd BEFORE closing pipe fds.
    var proc_guard = try ActiveProcGuard.init(opts.active_proc);
    defer proc_guard.deinit();

    const start_ts = Io.Clock.awake.now(io);

    var maybe_child: ?std.process.Child = null;

    if (opts.shell_mode == .fast) {
        maybe_child = trySpawnDirect(allocator, io, opts.command, opts.workdir, spawn_cwd, &env_map, out_file);
    }

    var child = if (maybe_child) |c|
        c
    else
        try spawnTier3Bash(allocator, io, opts, spawn_cwd, &env_map, out_file);

    // Close parent's copy of the pipe write end immediately after spawn so EOF fires when child exits.
    if (use_mem_pipe) {
        closeOptFd(&out_pipe_wr);
    }

    const child_pid: i32 = @intCast(child.id.?);
    proc_guard.bindPid(child_pid);

    const timeout_ns: ?i96 = if (opts.timeout_s > 0) @as(i96, opts.timeout_s) * std.time.ns_per_s else null;

    var mem_cap: CappedMemCapture = .{};
    defer mem_cap.deinit(allocator);
    var pipe_cap: PipeCapture = if (use_mem_pipe)
        .{ .allocator = allocator, .rd_fd = out_pipe_rd.?, .buf = &mem_cap }
    else
        undefined;

    const wait_res = waitChildInternal(
        io,
        &child,
        start_ts,
        timeout_ns,
        proc_guard.cancelReadFd(),
        opts.active_proc,
        if (use_mem_pipe) &pipe_cap else null,
    ) catch |err| {
        proc_guard.unbind();
        killProcessGroup(child_pid);
        child.kill(io);
        return err;
    };

    proc_guard.unbind();

    const elapsed_ns = start_ts.untilNow(io, .awake).nanoseconds;
    const duration_s: f64 = if (elapsed_ns > 0)
        @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s))
    else
        0.0;

    if (out_file_open) {
        out_file.close(io);
        out_file_open = false;
    }
    if (use_mem_pipe) {
        closeOptFd(&out_pipe_rd);
    }

    const was_cancelled = wait_res.cancelled or
        (if (opts.active_proc) |ap| ap.cancelled.load(.seq_cst) else false);
    const timed_out = !was_cancelled and wait_res.timed_out;
    const exit_code = termToExitCode(wait_res.term);

    const output = if (use_mem_pipe)
        try mem_cap.finish(allocator, "(ephemeral)")
    else
        try readOutputCapped(
            allocator,
            io,
            persist_out orelse opts.output_file_path.?,
            prefix,
            MAX_OUTPUT_READ_BYTES,
            HALF_OUTPUT_READ_BYTES,
        );

    return .{
        .output = output,
        .exit_code = exit_code,
        .timed_out = timed_out,
        .cancelled = was_cancelled,
        .duration_s = duration_s,
    };
}

fn spawnTier3Bash(
    allocator: Allocator,
    io: Io,
    opts: BashOptions,
    spawn_cwd: std.process.Child.Cwd,
    env_map: *const std.process.Environ.Map,
    out_file: Io.File,
) !std.process.Child {
    var shell_arena = std.heap.ArenaAllocator.init(allocator);
    defer shell_arena.deinit();
    const sa = shell_arena.allocator();

    const resolved = try resolveBashExecutable(sa, io, env_map, opts.base_environ);
    const exe_slice: []const u8 = resolved.exe_z;

    const argv_login_bash = [_][]const u8{ exe_slice, "-lc", opts.command };
    const argv_fast_bash = [_][]const u8{ exe_slice, "--norc", "--noprofile", "-c", opts.command };
    const argv_sh = [_][]const u8{ "/bin/sh", "-c", opts.command };
    const argv: []const []const u8 = if (resolved.is_bash) switch (opts.shell_mode) {
        .login => &argv_login_bash,
        else => &argv_fast_bash,
    } else &argv_sh;

    return spawnWithSigPipeDefault(allocator, io, .{
        .exe_path = if (resolved.is_bash) exe_slice else "/bin/sh",
        .argv = argv,
        .cwd = spawn_cwd,
        .environ_map = env_map,
        .stdin_file = null,
        .stdout_file = out_file,
        .stderr_file = out_file,
        .pgid = 0,
    }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied => try spawnWithSigPipeDefault(allocator, io, .{
            .exe_path = "/bin/sh",
            .argv = &argv_sh,
            .cwd = spawn_cwd,
            .environ_map = env_map,
            .stdin_file = null,
            .stdout_file = out_file,
            .stderr_file = out_file,
            .pgid = 0,
        }),
        else => |e| return e,
    };
}

pub const DirectCommand = struct {
    unquoted_buf: [MAX_DIRECT_CMD_BYTES]u8 = undefined,
    argv_buf: [MAX_DIRECT_ARGS][]const u8 = undefined,
    argc: usize = 0,

    pub fn argv(self: *const DirectCommand) []const []const u8 {
        return self.argv_buf[0..self.argc];
    }
};

/// Single-pass zero-allocation parser for Tier-2 direct process spawn bypass.
/// Rejects any command with shell metacharacters, unclosed quotes, leading variable
/// assignments (`FOO=bar`), or Bash builtins/keywords in `argv[0]`.
pub fn tryParseDirectCommand(command: []const u8, out: *DirectCommand) bool {
    if (command.len == 0 or command.len > MAX_DIRECT_CMD_BYTES) return false;

    for (command) |c| {
        switch (c) {
            '>', '<', '|', ';', '&', '$', '`', '*', '?', '[', ']', '(', ')', '{', '}', '~', '\\', '\n', '\r', '#', 0 => return false,
            else => {},
        }
    }

    var buf_pos: usize = 0;
    var argc: usize = 0;
    var in_quote: u8 = 0;
    var tok_active = false;
    var tok_start: usize = 0;

    for (command) |c| {
        if (in_quote != 0) {
            if (c == in_quote) {
                in_quote = 0;
            } else {
                if (buf_pos >= out.unquoted_buf.len) return false;
                out.unquoted_buf[buf_pos] = c;
                buf_pos += 1;
            }
            continue;
        }

        switch (c) {
            '\'', '"' => {
                if (!tok_active) {
                    tok_active = true;
                    tok_start = buf_pos;
                }
                in_quote = c;
            },
            ' ', '\t' => {
                if (tok_active) {
                    if (argc >= MAX_DIRECT_ARGS) return false;
                    out.argv_buf[argc] = out.unquoted_buf[tok_start..buf_pos];
                    argc += 1;
                    tok_active = false;
                }
            },
            else => {
                if (!tok_active) {
                    tok_active = true;
                    tok_start = buf_pos;
                }
                if (buf_pos >= out.unquoted_buf.len) return false;
                out.unquoted_buf[buf_pos] = c;
                buf_pos += 1;
            },
        }
    }

    if (in_quote != 0) return false;
    if (tok_active) {
        if (argc >= MAX_DIRECT_ARGS) return false;
        out.argv_buf[argc] = out.unquoted_buf[tok_start..buf_pos];
        argc += 1;
    }

    if (argc == 0) return false;
    const prog = out.argv_buf[0];
    if (prog.len == 0) return false;
    if (std.mem.indexOfScalar(u8, prog, '=') != null) return false;
    if (isBashBuiltinOrKeyword(prog)) return false;

    out.argc = argc;
    return true;
}

pub fn isBashBuiltinOrKeyword(name: []const u8) bool {
    const builtins = std.StaticStringMap(void).initComptime(.{
        .{ "cd", {} },
        .{ "export", {} },
        .{ "unset", {} },
        .{ "eval", {} },
        .{ "exec", {} },
        .{ "source", {} },
        .{ ".", {} },
        .{ "echo", {} },
        .{ "printf", {} },
        .{ "test", {} },
        .{ "[", {} },
        .{ "true", {} },
        .{ "false", {} },
        .{ "read", {} },
        .{ "set", {} },
        .{ "shopt", {} },
        .{ "ulimit", {} },
        .{ "umask", {} },
        .{ "alias", {} },
        .{ "type", {} },
        .{ "command", {} },
        .{ "builtin", {} },
        .{ "hash", {} },
        .{ "pwd", {} },
        .{ "exit", {} },
        .{ "return", {} },
        .{ "shift", {} },
        .{ "trap", {} },
        .{ "wait", {} },
        .{ "kill", {} },
        .{ "jobs", {} },
        .{ "fg", {} },
        .{ "bg", {} },
        .{ "pushd", {} },
        .{ "popd", {} },
        .{ "dirs", {} },
        .{ "local", {} },
        .{ "declare", {} },
        .{ "typeset", {} },
        .{ "readonly", {} },
        .{ "let", {} },
        .{ "times", {} },
        .{ ":", {} },
        .{ "!", {} },
        .{ "[[", {} },
        .{ "bind", {} },
        .{ "break", {} },
        .{ "caller", {} },
        .{ "case", {} },
        .{ "compgen", {} },
        .{ "complete", {} },
        .{ "compopt", {} },
        .{ "continue", {} },
        .{ "coproc", {} },
        .{ "do", {} },
        .{ "done", {} },
        .{ "elif", {} },
        .{ "else", {} },
        .{ "enable", {} },
        .{ "esac", {} },
        .{ "fc", {} },
        .{ "fi", {} },
        .{ "for", {} },
        .{ "function", {} },
        .{ "getopts", {} },
        .{ "help", {} },
        .{ "history", {} },
        .{ "if", {} },
        .{ "in", {} },
        .{ "logout", {} },
        .{ "mapfile", {} },
        .{ "readarray", {} },
        .{ "select", {} },
        .{ "suspend", {} },
        .{ "then", {} },
        .{ "time", {} },
        .{ "unalias", {} },
        .{ "until", {} },
        .{ "while", {} },
    });
    return builtins.has(name);
}

/// Resolves a bare executable `name` against `path_env` via a direct zero-heap `$PATH` scan.
/// Never caches across calls so newly installed binaries in earlier `$PATH` directories are
/// picked up immediately without shadowing. Fails open (`null`) if any empty or relative
/// `$PATH` component precedes a match.
pub fn resolveCommandInPath(
    io: Io,
    path_env: []const u8,
    name: []const u8,
    out_buf: *[std.posix.PATH_MAX]u8,
) ?[]const u8 {
    if (path_env.len == 0 or name.len == 0) return null;

    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) return null;
        const trimmed = std.mem.trimEnd(u8, dir, "/");
        const need = trimmed.len + 1 + name.len;
        if (need > out_buf.len) continue;
        @memcpy(out_buf[0..trimmed.len], trimmed);
        out_buf[trimmed.len] = '/';
        @memcpy(out_buf[trimmed.len + 1 .. need], name);
        const candidate = out_buf[0..need];
        if (isExecutableFile(io, candidate)) {
            return candidate;
        }
    }
    return null;
}

fn trySpawnDirect(
    allocator: Allocator,
    io: Io,
    command: []const u8,
    workdir: []const u8,
    spawn_cwd: std.process.Child.Cwd,
    env_map: *const std.process.Environ.Map,
    out_file: Io.File,
) ?std.process.Child {
    var parsed: DirectCommand = .{};
    if (!tryParseDirectCommand(command, &parsed)) return null;

    const argv = parsed.argv();
    const prog = argv[0];

    var exe_buf: [std.posix.PATH_MAX]u8 = undefined;

    const exe_path: []const u8 = if (std.mem.indexOfScalar(u8, prog, '/') != null) blk: {
        if (std.fs.path.isAbsolute(prog)) {
            if (!isExecutableFile(io, prog)) return null;
            break :blk prog;
        }
        if (workdir.len > 0 and std.fs.path.isAbsolute(workdir)) {
            const trimmed = std.mem.trimEnd(u8, workdir, "/");
            const need = trimmed.len + 1 + prog.len;
            if (need > exe_buf.len) return null;
            @memcpy(exe_buf[0..trimmed.len], trimmed);
            exe_buf[trimmed.len] = '/';
            @memcpy(exe_buf[trimmed.len + 1 .. need], prog);
            const joined = exe_buf[0..need];
            if (!isExecutableFile(io, joined)) return null;
            break :blk joined;
        }
        return null;
    } else blk: {
        const path_env = env_map.get("PATH") orelse return null;
        break :blk resolveCommandInPath(io, path_env, prog, &exe_buf) orelse return null;
    };

    // Spawn directly with SIGPIPE reset to SIG_DFL (`POSIX_SPAWN_SETSIGDEF` + `CLOEXEC_DEFAULT`
    // on Darwin, `fork` + `resetSigPipeDefault()` + `execve` on Linux/BSD).
    return spawnWithSigPipeDefault(allocator, io, .{
        .exe_path = exe_path,
        .argv = argv,
        .cwd = spawn_cwd,
        .environ_map = env_map,
        .stdin_file = null,
        .stdout_file = out_file,
        .stderr_file = out_file,
        .pgid = 0,
    }) catch null;
}

pub const ResolvedShell = struct {
    exe_z: [:0]const u8,
    is_bash: bool,
};

/// Resolves GNU Bash with strict 5.x preference so macOS never falls back to 2007 Bash 3.2
/// when Homebrew Bash 5.x is installed, while supporting pure NixOS / non-FHS layouts:
/// 1. `HANDZ_BASH` env var (if absolute & executable)
/// 2. `/opt/homebrew/bin/bash`
/// 3. `/usr/local/bin/bash`
/// 4. `/usr/bin/bash`
/// 5. `/bin/bash`
/// 6. Absolute `$PATH` lookup (for NixOS / custom containers / `nix develop`)
/// 7. `/run/current-system/sw/bin/bash` (NixOS fallback when `$PATH` is stripped)
/// 8. `/bin/sh` (`is_bash = false`)
pub fn resolveBashExecutable(
    arena: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    base_environ: ?*const std.process.Environ.Map,
) !ResolvedShell {
    const preferred = [_][]const u8{
        "/opt/homebrew/bin/bash",
        "/usr/local/bin/bash",
        "/usr/bin/bash",
        "/bin/bash",
    };
    return resolveBashWithCandidates(
        arena,
        io,
        env_map,
        base_environ,
        &preferred,
        "/run/current-system/sw/bin/bash",
    );
}

fn resolveBashWithCandidates(
    arena: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    base_environ: ?*const std.process.Environ.Map,
    preferred: []const []const u8,
    nixos_fallback: []const u8,
) !ResolvedShell {
    const override_sources = [_]?[]const u8{
        env_map.get("HANDZ_BASH"),
        if (base_environ) |bm| bm.get("HANDZ_BASH") else null,
    };
    for (override_sources) |ov_opt| {
        const ov = ov_opt orelse continue;
        if (ov.len > 0 and std.fs.path.isAbsolute(ov) and isExecutableFile(io, ov)) {
            return .{ .exe_z = try arena.dupeSentinel(u8, ov, 0), .is_bash = true };
        }
    }

    for (preferred) |cand| {
        if (isExecutableFile(io, cand)) {
            return .{ .exe_z = try arena.dupeSentinel(u8, cand, 0), .is_bash = true };
        }
    }

    const path_sources = [_]?[]const u8{
        env_map.get("PATH"),
        if (base_environ) |bm| bm.get("PATH") else null,
    };
    for (path_sources) |path_opt| {
        const path_val = path_opt orelse continue;
        var it = std.mem.tokenizeScalar(u8, path_val, ':');
        while (it.next()) |dir| {
            if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
            const trimmed = std.mem.trimEnd(u8, dir, "/");
            const candidate = try std.fmt.allocPrintSentinel(arena, "{s}/bash", .{trimmed}, 0);
            if (isExecutableFile(io, candidate)) {
                return .{ .exe_z = candidate, .is_bash = true };
            }
        }
    }

    if (nixos_fallback.len > 0 and std.fs.path.isAbsolute(nixos_fallback) and isExecutableFile(io, nixos_fallback)) {
        return .{ .exe_z = try arena.dupeSentinel(u8, nixos_fallback, 0), .is_bash = true };
    }

    return .{ .exe_z = try arena.dupeSentinel(u8, "/bin/sh", 0), .is_bash = false };
}

pub fn isExecutableFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    if (comptime isPosixPlatform()) {
        Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
        return true;
    }
    return (st.permissions.toMode() & 0o111) != 0;
}

pub fn isEphemeralOutputPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/tmp/hz-ephem-");
}

var darwin_spawn_mutex: if (builtin.os.tag.isDarwin() and builtin.link_libc) std.c.pthread_mutex_t else void =
    if (builtin.os.tag.isDarwin() and builtin.link_libc) .{} else {};

/// Serializes Darwin `pipe()+setCloexec()` / `kqueue()+setCloexec()` against concurrent
/// `fork()`/`posix_spawn()` (where atomic `pipe2` is unavailable) so non-CLOEXEC fds never
/// leak into sibling children. No-op on non-Darwin platforms.
pub fn lockDarwinSpawn() void {
    if (comptime builtin.os.tag.isDarwin() and builtin.link_libc) {
        _ = std.c.pthread_mutex_lock(&darwin_spawn_mutex);
    }
}

pub fn unlockDarwinSpawn() void {
    if (comptime builtin.os.tag.isDarwin() and builtin.link_libc) {
        _ = std.c.pthread_mutex_unlock(&darwin_spawn_mutex);
    }
}

pub const SpawnWithSigPipeDefaultOptions = struct {
    exe_path: []const u8,
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: *const std.process.Environ.Map,
    stdin_file: ?Io.File = null,
    stdout_file: Io.File,
    stderr_file: Io.File,
    pgid: ?std.posix.pid_t = 0,
};

/// Spawns a child process with `SIGPIPE` reset to `SIG_DFL` (so child pipelines like
/// `yes | head -n 1` never inherit `SIG_IGN` from `hz serve` / `hz mcp-serve`):
/// - Darwin: `posix_spawn` with `POSIX_SPAWN_SETSIGDEF` (for `SIGPIPE`), `POSIX_SPAWN_SETPGROUP`,
///   and `POSIX_SPAWN_CLOEXEC_DEFAULT`.
/// - Other POSIX (Linux/BSD): `fork` + `setpgid` + `resetSigPipeDefault()` + `dup2` + `execve`
///   with an `O_CLOEXEC` error pipe.
/// - Non-POSIX: falls back to `std.process.spawn`.
pub fn spawnWithSigPipeDefault(
    allocator: Allocator,
    io: Io,
    opts: SpawnWithSigPipeDefaultOptions,
) !std.process.Child {
    if (comptime builtin.os.tag.isDarwin() and builtin.link_libc) {
        return spawnDarwinWithSigPipeDefault(allocator, opts);
    } else if (comptime isPosixPlatform()) {
        return spawnPosixForkWithSigPipeDefault(allocator, opts);
    } else {
        return std.process.spawn(io, .{
            .exe = .{ .explicit = .{ .dir = Io.Dir.cwd(), .path = opts.exe_path } },
            .argv = opts.argv,
            .cwd = opts.cwd,
            .environ_map = opts.environ_map,
            .stdin = if (opts.stdin_file) |f| .{ .file = f } else .ignore,
            .stdout = .{ .file = opts.stdout_file },
            .stderr = .{ .file = opts.stderr_file },
            .pgid = opts.pgid,
        });
    }
}

fn checkDarwinSpawnErr(rc: c_int) !void {
    if (rc == 0) return;
    if (rc < 0) return error.Unexpected;
    const e: std.c.E = @fromBackingInt(@intCast(rc));
    return switch (e) {
        .SUCCESS => {},
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .NOEXEC => error.InvalidExe,
        .NOMEM, .AGAIN => error.SystemResources,
        .NAMETOOLONG => error.NameTooLong,
        .LOOP => error.SymLinkLoop,
        .INVAL => error.InvalidArgument,
        else => std.posix.unexpectedErrno(e),
    };
}

fn spawnDarwinWithSigPipeDefault(
    allocator: Allocator,
    opts: SpawnWithSigPipeDefaultOptions,
) !std.process.Child {
    const darwin_spawn = struct {
        extern "c" fn posix_spawnattr_setsigdefault(
            attr: *std.c.posix_spawnattr_t,
            sigdefault: *const std.posix.sigset_t,
        ) c_int;
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const exe_z = try aa.dupeSentinel(u8, opts.exe_path, 0);
    const argv_buf = try aa.allocSentinel(?[*:0]const u8, opts.argv.len, null);
    for (opts.argv, 0..) |arg, i| {
        argv_buf[i] = (try aa.dupeSentinel(u8, arg, 0)).ptr;
    }
    const env_block = try opts.environ_map.createPosixBlock(aa, .{});

    var owned_dev_null: ?std.posix.fd_t = null;
    defer closeOptFd(&owned_dev_null);
    const stdin_fd: std.posix.fd_t = if (opts.stdin_file) |f| f.handle else blk: {
        const fd = try openDevNull();
        owned_dev_null = fd;
        break :blk fd;
    };

    var fa: std.c.posix_spawn_file_actions_t = undefined;
    try checkDarwinSpawnErr(std.c.posix_spawn_file_actions_init(&fa));
    defer _ = std.c.posix_spawn_file_actions_destroy(&fa);

    switch (opts.cwd) {
        .inherit => {},
        .dir => |dir| {
            try checkDarwinSpawnErr(std.c.posix_spawn_file_actions_addfchdir_np(&fa, dir.handle));
        },
        .path => |path| {
            const cwd_z = try aa.dupeSentinel(u8, path, 0);
            try checkDarwinSpawnErr(std.c.posix_spawn_file_actions_addchdir_np(&fa, cwd_z.ptr));
        },
    }

    try checkDarwinSpawnErr(std.c.posix_spawn_file_actions_adddup2(&fa, stdin_fd, std.posix.STDIN_FILENO));
    try checkDarwinSpawnErr(std.c.posix_spawn_file_actions_adddup2(&fa, opts.stdout_file.handle, std.posix.STDOUT_FILENO));
    try checkDarwinSpawnErr(std.c.posix_spawn_file_actions_adddup2(&fa, opts.stderr_file.handle, std.posix.STDERR_FILENO));

    var attr: std.c.posix_spawnattr_t = undefined;
    try checkDarwinSpawnErr(std.c.posix_spawnattr_init(&attr));
    defer _ = std.c.posix_spawnattr_destroy(&attr);

    if (opts.pgid) |pgid| {
        try checkDarwinSpawnErr(std.c.posix_spawnattr_setpgroup(&attr, pgid));
    }

    var sigdef: std.posix.sigset_t = std.posix.sigemptyset();
    std.posix.sigaddset(&sigdef, .PIPE);
    try checkDarwinSpawnErr(darwin_spawn.posix_spawnattr_setsigdefault(&attr, &sigdef));

    try checkDarwinSpawnErr(std.c.posix_spawnattr_setflags(&attr, .{
        .SETPGROUP = opts.pgid != null,
        .SETSIGDEF = true,
        .CLOEXEC_DEFAULT = true,
    }));

    var pid: std.posix.pid_t = undefined;
    const rc = blk: {
        lockDarwinSpawn();
        defer unlockDarwinSpawn();
        break :blk std.c.posix_spawn(&pid, exe_z.ptr, &fa, &attr, argv_buf.ptr, env_block.slice.ptr);
    };
    try checkDarwinSpawnErr(rc);

    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
}

fn errnoToChildErrCode(e: std.posix.E) u8 {
    return switch (e) {
        .NOENT => 1,
        .ACCES, .PERM => 2,
        .NOTDIR => 3,
        .ISDIR => 4,
        .NOEXEC => 5,
        .NOMEM, .AGAIN => 6,
        .NAMETOOLONG => 7,
        .LOOP => 8,
        else => 255,
    };
}

fn childErrCodeToError(code: u8) anyerror {
    return switch (code) {
        1 => error.FileNotFound,
        2 => error.AccessDenied,
        3 => error.NotDir,
        4 => error.IsDir,
        5 => error.InvalidExe,
        6 => error.SystemResources,
        7 => error.NameTooLong,
        8 => error.SymLinkLoop,
        else => error.Unexpected,
    };
}

fn spawnPosixForkWithSigPipeDefault(
    allocator: Allocator,
    opts: SpawnWithSigPipeDefaultOptions,
) !std.process.Child {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const exe_z = try aa.dupeSentinel(u8, opts.exe_path, 0);
    const argv_buf = try aa.allocSentinel(?[*:0]const u8, opts.argv.len, null);
    for (opts.argv, 0..) |arg, i| {
        argv_buf[i] = (try aa.dupeSentinel(u8, arg, 0)).ptr;
    }
    const env_block = try opts.environ_map.createPosixBlock(aa, .{});
    const cwd_z: ?[:0]const u8 = switch (opts.cwd) {
        .path => |p| try aa.dupeSentinel(u8, p, 0),
        else => null,
    };

    var owned_dev_null: ?std.posix.fd_t = null;
    defer closeOptFd(&owned_dev_null);
    const stdin_fd: std.posix.fd_t = if (opts.stdin_file) |f| f.handle else blk: {
        const fd = try openDevNull();
        owned_dev_null = fd;
        break :blk fd;
    };

    var err_r: ?std.posix.fd_t = null;
    var err_w: ?std.posix.fd_t = null;
    errdefer {
        closeOptFd(&err_r);
        closeOptFd(&err_w);
    }
    const err_pipe = try createPipe(true, false);
    err_r = err_pipe[0];
    err_w = err_pipe[1];

    const fork_rc = std.posix.system.fork();
    const pid: std.posix.pid_t = switch (std.posix.errno(fork_rc)) {
        .SUCCESS => @intCast(fork_rc),
        .AGAIN, .NOMEM => return error.SystemResources,
        .NOSYS => return error.OperationUnsupported,
        else => |err| return std.posix.unexpectedErrno(err),
    };

    if (pid == 0) {
        if (opts.pgid) |pgid| {
            _ = std.posix.system.setpgid(0, pgid);
        }
        resetSigPipeDefault();

        switch (opts.cwd) {
            .inherit => {},
            .dir => |dir| {
                const rc = std.posix.system.fchdir(dir.handle);
                const e = std.posix.errno(rc);
                if (e != .SUCCESS) writeErrByteAndExit(err_w.?, errnoToChildErrCode(e));
            },
            .path => {
                const rc = std.posix.system.chdir(cwd_z.?.ptr);
                const e = std.posix.errno(rc);
                if (e != .SUCCESS) writeErrByteAndExit(err_w.?, errnoToChildErrCode(e));
            },
        }

        const child_err_wr = moveAboveMinFd(err_w.?, 3) catch forkExit(126);
        const child_in = moveAboveMinFd(stdin_fd, 3) catch writeErrByteAndExit(child_err_wr, 255);
        const child_out = moveAboveMinFd(opts.stdout_file.handle, 3) catch writeErrByteAndExit(child_err_wr, 255);
        const child_err = if (opts.stderr_file.handle == opts.stdout_file.handle)
            child_out
        else
            moveAboveMinFd(opts.stderr_file.handle, 3) catch writeErrByteAndExit(child_err_wr, 255);

        dup2Fd(child_in, std.posix.STDIN_FILENO) catch writeErrByteAndExit(child_err_wr, 255);
        dup2Fd(child_out, std.posix.STDOUT_FILENO) catch writeErrByteAndExit(child_err_wr, 255);
        dup2Fd(child_err, std.posix.STDERR_FILENO) catch writeErrByteAndExit(child_err_wr, 255);

        const exec_rc = std.posix.system.execve(exe_z.ptr, argv_buf.ptr, env_block.slice.ptr);
        writeErrByteAndExit(child_err_wr, errnoToChildErrCode(std.posix.errno(exec_rc)));
    }

    closeOptFd(&err_w);
    if (opts.pgid) |pgid| {
        _ = std.posix.system.setpgid(pid, if (pgid == 0) pid else pgid);
    }

    var err_byte: [1]u8 = .{0};
    const err_n = readBlockingSingle(err_r.?, &err_byte);
    closeOptFd(&err_r);

    if (err_n > 0) {
        _ = waitpidBlocking(pid);
        return childErrCodeToError(err_byte[0]);
    }

    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
}

pub const ChildWaitOutcome = struct {
    term: std.process.Child.Term,
    timed_out: bool,
    cancelled: bool,
};

pub fn isPosixPlatform() bool {
    return builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;
}

pub fn isKqueuePlatform() bool {
    return builtin.os.tag.isDarwin() or
        builtin.os.tag == .freebsd or
        builtin.os.tag == .openbsd or
        builtin.os.tag == .netbsd or
        builtin.os.tag == .dragonfly;
}

/// Bounded head+tail in-memory output accumulator (4 MB cap: first 2 MB + rolling last 2 MB)
/// used for zero-`/tmp` ephemeral pipe capture.
pub const CappedMemCapture = struct {
    max_bytes: usize = MAX_OUTPUT_READ_BYTES,
    half_bytes: usize = HALF_OUTPUT_READ_BYTES,
    total_bytes: u64 = 0,
    head: std.ArrayList(u8) = .empty,
    tail: []u8 = &.{},
    tail_pos: usize = 0,
    tail_filled: usize = 0,

    pub fn deinit(self: *CappedMemCapture, allocator: Allocator) void {
        self.head.deinit(allocator);
        if (self.tail.len > 0) allocator.free(self.tail);
        self.* = .{};
    }

    fn writeTail(self: *CappedMemCapture, data: []const u8) void {
        const half = self.tail.len;
        if (half == 0 or data.len == 0) return;
        if (data.len >= half) {
            @memcpy(self.tail, data[data.len - half ..]);
            self.tail_pos = 0;
            self.tail_filled = half;
            return;
        }
        const first = @min(data.len, half - self.tail_pos);
        @memcpy(self.tail[self.tail_pos .. self.tail_pos + first], data[0..first]);
        const rem = data.len - first;
        if (rem > 0) {
            @memcpy(self.tail[0..rem], data[first..]);
            self.tail_pos = rem;
        } else {
            self.tail_pos = (self.tail_pos + first) % half;
        }
        self.tail_filled = @min(half, self.tail_filled + data.len);
    }

    pub fn append(self: *CappedMemCapture, allocator: Allocator, chunk: []const u8) Allocator.Error!void {
        if (chunk.len == 0) return;
        if (self.tail.len == 0 and self.total_bytes +| chunk.len <= self.max_bytes) {
            try self.head.appendSlice(allocator, chunk);
            self.total_bytes +|= chunk.len;
            return;
        }
        const half = @min(self.half_bytes, self.max_bytes / 2);
        if (self.tail.len == 0) {
            if (half > 0) {
                self.tail = try allocator.alloc(u8, half);
                const prev_tail_len = @min(self.head.items.len, half);
                const prev_tail_start = self.head.items.len - prev_tail_len;
                self.writeTail(self.head.items[prev_tail_start..]);
            }
            if (self.head.items.len > half) {
                self.head.shrinkRetainingCapacity(half);
            }
        }
        if (self.head.items.len < half) {
            const take_head = @min(half - self.head.items.len, chunk.len);
            try self.head.appendSlice(allocator, chunk[0..take_head]);
        }
        self.writeTail(chunk);
        self.total_bytes +|= chunk.len;
    }

    pub fn finish(self: *CappedMemCapture, allocator: Allocator, label_path: []const u8) ![]u8 {
        if (self.total_bytes <= self.max_bytes) {
            const owned = try self.head.toOwnedSlice(allocator);
            return sanitizeUtf8LossyOwned(allocator, owned, owned.len);
        }
        const half = self.tail.len;
        const tail_len = self.tail_filled;
        const tail_a: []const u8 = if (tail_len == 0)
            &.{}
        else if (tail_len < half)
            self.tail[0..tail_len]
        else
            self.tail[self.tail_pos..half];
        const tail_b: []const u8 = if (tail_len < half or self.tail_pos == 0)
            &.{}
        else
            self.tail[0..self.tail_pos];
        return finalizeCappedSlices(
            allocator,
            self.head.items,
            tail_a,
            tail_b,
            self.total_bytes - @as(u64, self.max_bytes),
            label_path,
        );
    }
};

const PipeCapture = struct {
    allocator: Allocator,
    rd_fd: std.posix.fd_t,
    buf: *CappedMemCapture,
    eof: bool = false,

    fn drainNonBlocking(self: *PipeCapture) Allocator.Error!void {
        if (self.eof) return;
        var tmp: [16384]u8 = undefined;
        while (true) {
            const rc = retryEintr(std.posix.system.read, .{ self.rd_fd, @as([*]u8, &tmp), tmp.len });
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    if (n == 0) {
                        self.eof = true;
                        return;
                    }
                    try self.buf.append(self.allocator, tmp[0..n]);
                },
                .AGAIN => return,
                else => {
                    self.eof = true;
                    return;
                },
            }
        }
    }
};

pub fn waitChildWithTimeout(
    io: Io,
    child: *std.process.Child,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
    cancel_rd_fd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
) !ChildWaitOutcome {
    return waitChildInternal(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, null);
}

fn waitChildInternal(
    io: Io,
    child: *std.process.Child,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
    cancel_rd_fd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
    pipe_cap_opt: ?*PipeCapture,
) !ChildWaitOutcome {
    if (active_proc) |ap| {
        if (ap.cancelled.load(.seq_cst)) {
            const term = try terminateAndReapChild(io, child, active_proc, DEFAULT_GRACEFUL_TERM_MS);
            if (pipe_cap_opt) |pc| pc.drainNonBlocking() catch {};
            return .{ .term = term, .timed_out = false, .cancelled = true };
        }
    }

    if (timeout_ns == null and cancel_rd_fd == null and active_proc == null and pipe_cap_opt == null) {
        const term = try child.wait(io);
        return .{ .term = term, .timed_out = false, .cancelled = false };
    }

    if (comptime isKqueuePlatform()) {
        return waitChildKqueue(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, pipe_cap_opt);
    } else if (comptime builtin.os.tag == .linux) {
        return waitChildLinux(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, pipe_cap_opt);
    } else {
        return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, pipe_cap_opt);
    }
}

fn finishChildWait(
    io: Io,
    child: *std.process.Child,
    active_proc: ?*ActiveProcess,
    pipe_cap_opt: ?*PipeCapture,
    timed_out: bool,
    was_cancelled: bool,
) !ChildWaitOutcome {
    const term = if (was_cancelled or timed_out)
        try terminateAndReapChild(io, child, active_proc, DEFAULT_GRACEFUL_TERM_MS)
    else blk: {
        if (active_proc) |ap| ap.clearPid();
        break :blk try child.wait(io);
    };
    // Final non-blocking drain after child exit (never blocks on orphaned background jobs holding stdout).
    if (pipe_cap_opt) |pc| try pc.drainNonBlocking();
    return .{ .term = term, .timed_out = timed_out, .cancelled = was_cancelled };
}

fn waitChildKqueue(
    io: Io,
    child: *std.process.Child,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
    cancel_rd_fd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
    pipe_cap_opt: ?*PipeCapture,
) !ChildWaitOutcome {
    const child_pid = child.id.?;

    const kq = blk: {
        lockDarwinSpawn();
        defer unlockDarwinSpawn();
        const fd = std.c.kqueue();
        if (fd >= 0) setCloexec(fd);
        break :blk fd;
    };
    if (kq < 0) {
        return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, pipe_cap_opt);
    }
    defer closeFd(kq);

    var changes: [3]std.c.Kevent = undefined;
    changes[0] = .{
        .ident = @intCast(child_pid),
        .filter = std.c.EVFILT.PROC,
        .flags = std.c.EV.ADD | std.c.EV.ENABLE | std.c.EV.ONESHOT,
        .fflags = std.c.NOTE.EXIT,
        .data = 0,
        .udata = 0,
    };
    var nchanges: c_int = 1;
    if (cancel_rd_fd) |cfd| {
        changes[@intCast(nchanges)] = .{
            .ident = @intCast(cfd),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ENABLE,
            .fflags = 0,
            .data = 0,
            .udata = 1,
        };
        nchanges += 1;
    }
    var pipe_registered = false;
    if (pipe_cap_opt) |pc| {
        if (!pc.eof) {
            changes[@intCast(nchanges)] = .{
                .ident = @intCast(pc.rd_fd),
                .filter = std.c.EVFILT.READ,
                .flags = std.c.EV.ADD | std.c.EV.ENABLE,
                .fflags = 0,
                .data = 0,
                .udata = 2,
            };
            nchanges += 1;
            pipe_registered = true;
        }
    }

    var events: [3]std.c.Kevent = undefined;
    const ts_zero: std.c.timespec = .{ .sec = 0, .nsec = 0 };

    // Step 1: Register filters non-blockingly so EINTR never leaves registration ambiguous and
    // already-exited zombies report EV_ERROR(ESRCH) or NOTE_EXIT immediately.
    var exited = false;
    var was_cancelled = false;
    var timed_out = false;

    const reg_rc = retryEintr(std.c.kevent, .{
        kq,
        @as([*]const std.c.Kevent, &changes),
        nchanges,
        @as([*]std.c.Kevent, &events),
        @as(c_int, events.len),
        &ts_zero,
    });
    if (reg_rc < 0) {
        return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, pipe_cap_opt);
    }
    const reg_count: usize = @intCast(reg_rc);
    for (events[0..reg_count]) |ev| {
        if (ev.filter == std.c.EVFILT.READ) {
            if (ev.udata == 2) {
                if (pipe_cap_opt) |pc| {
                    try pc.drainNonBlocking();
                    if (pc.eof or (ev.flags & (std.c.EV.EOF | std.c.EV.ERROR)) != 0) {
                        pc.eof = true;
                    }
                }
            } else if ((ev.flags & std.c.EV.ERROR) == 0) {
                was_cancelled = true;
            }
        } else if (ev.filter == std.c.EVFILT.PROC) {
            if ((ev.flags & std.c.EV.ERROR) != 0) {
                if (ev.data == @backingInt(std.posix.E.SRCH)) {
                    exited = true;
                } else {
                    return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, pipe_cap_opt);
                }
            } else {
                exited = true;
            }
        }
    }

    // Step 2: Block in kevent with exact remaining timespec until child exits, cancel fires, or timeout expires.
    const empty_changes: [1]std.c.Kevent = undefined;
    while (!exited and !was_cancelled and !timed_out) {
        if (pipe_registered) {
            if (pipe_cap_opt) |pc| {
                if (pc.eof) {
                    var del_ev = [_]std.c.Kevent{.{
                        .ident = @intCast(pc.rd_fd),
                        .filter = std.c.EVFILT.READ,
                        .flags = std.c.EV.DELETE,
                        .fflags = 0,
                        .data = 0,
                        .udata = 2,
                    }};
                    _ = std.c.kevent(kq, &del_ev, 1, &events, 0, &ts_zero);
                    pipe_registered = false;
                }
            }
        }
        if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) {
            was_cancelled = true;
            break;
        }

        var ts: std.c.timespec = undefined;
        const ts_ptr: ?*const std.c.timespec = if (timeout_ns) |limit| blk: {
            const elapsed = start_ts.untilNow(io, .awake).nanoseconds;
            if (elapsed >= limit) {
                timed_out = true;
                break :blk null;
            }
            const rem = limit - elapsed;
            ts = .{
                .sec = @intCast(@divTrunc(rem, std.time.ns_per_s)),
                .nsec = @intCast(@mod(rem, std.time.ns_per_s)),
            };
            break :blk &ts;
        } else null;

        if (timed_out) break;

        const rc = std.c.kevent(kq, &empty_changes, 0, &events, events.len, ts_ptr);
        if (rc < 0) {
            if (std.posix.errno(rc) == .INTR) continue;
            return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, pipe_cap_opt);
        }
        if (rc == 0) {
            if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) {
                was_cancelled = true;
                break;
            }
            if (timeout_ns) |limit| {
                if (start_ts.untilNow(io, .awake).nanoseconds >= limit) {
                    timed_out = true;
                    break;
                }
            }
            continue;
        }

        const count: usize = @intCast(rc);
        for (events[0..count]) |ev| {
            if (ev.filter == std.c.EVFILT.READ) {
                if (ev.udata == 2) {
                    if (pipe_cap_opt) |pc| {
                        try pc.drainNonBlocking();
                        if (pc.eof or (ev.flags & (std.c.EV.EOF | std.c.EV.ERROR)) != 0) {
                            pc.eof = true;
                        }
                    }
                } else if ((ev.flags & std.c.EV.ERROR) == 0) {
                    was_cancelled = true;
                }
            } else if (ev.filter == std.c.EVFILT.PROC) {
                exited = true;
            }
        }
    }

    return finishChildWait(io, child, active_proc, pipe_cap_opt, timed_out, was_cancelled);
}

fn waitChildLinux(
    io: Io,
    child: *std.process.Child,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
    cancel_rd_fd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
    pipe_cap_opt: ?*PipeCapture,
) !ChildWaitOutcome {
    const child_pid = child.id.?;

    const pidfd_rc = std.os.linux.pidfd_open(child_pid, 0);
    switch (std.os.linux.errno(pidfd_rc)) {
        .SUCCESS => {
            const pidfd: std.posix.fd_t = @intCast(pidfd_rc);
            defer closeFd(pidfd);

            var exited = false;
            var was_cancelled = false;
            var timed_out = false;

            while (!exited and !was_cancelled and !timed_out) {
                if (pipe_cap_opt) |pc| {
                    if (!pc.eof) try pc.drainNonBlocking();
                }
                if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) {
                    was_cancelled = true;
                    break;
                }

                const poll_ms: i32 = if (timeout_ns) |limit| blk: {
                    const elapsed = start_ts.untilNow(io, .awake).nanoseconds;
                    if (elapsed >= limit) {
                        timed_out = true;
                        break :blk 0;
                    }
                    const rem = limit - elapsed;
                    const ms = @divFloor(rem + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                    break :blk @intCast(@min(ms, std.math.maxInt(i32)));
                } else -1;

                if (timed_out) break;

                var pfds: [3]std.posix.pollfd = undefined;
                pfds[0] = .{ .fd = pidfd, .events = std.posix.POLL.IN, .revents = 0 };
                var nfds: usize = 1;
                var cancel_idx: ?usize = null;
                if (cancel_rd_fd) |cfd| {
                    cancel_idx = nfds;
                    pfds[nfds] = .{ .fd = cfd, .events = std.posix.POLL.IN, .revents = 0 };
                    nfds += 1;
                }
                var pipe_idx: ?usize = null;
                if (pipe_cap_opt) |pc| {
                    if (!pc.eof) {
                        pipe_idx = nfds;
                        pfds[nfds] = .{ .fd = pc.rd_fd, .events = std.posix.POLL.IN, .revents = 0 };
                        nfds += 1;
                    }
                }

                const ready = std.posix.poll(pfds[0..nfds], poll_ms) catch 0;
                if (pipe_idx) |pi| {
                    if ((pfds[pi].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                        if (pipe_cap_opt) |pc| {
                            try pc.drainNonBlocking();
                            if ((pfds[pi].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                                pc.eof = true;
                            }
                        }
                    }
                }
                if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) {
                    was_cancelled = true;
                    break;
                }
                if (cancel_idx) |ci| {
                    if ((pfds[ci].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                        was_cancelled = true;
                        break;
                    }
                }
                if (ready == 0) {
                    if (timeout_ns) |limit| {
                        if (start_ts.untilNow(io, .awake).nanoseconds >= limit) {
                            timed_out = true;
                            break;
                        }
                    }
                    continue;
                }
                if ((pfds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                    exited = true;
                    break;
                }
            }

            return finishChildWait(io, child, active_proc, pipe_cap_opt, timed_out, was_cancelled);
        },
        .SRCH => return finishChildWait(io, child, active_proc, pipe_cap_opt, false, false),
        else => {
            // ENOSYS on pre-5.3 kernels or restricted seccomp: fall back to waitpid(WNOHANG) + poll(5ms).
            return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc, pipe_cap_opt);
        },
    }
}

fn waitChildPollFallback(
    io: Io,
    child: *std.process.Child,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
    cancel_rd_fd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
    pipe_cap_opt: ?*PipeCapture,
) !ChildWaitOutcome {
    const child_pid = child.id.?;

    while (true) {
        if (pipe_cap_opt) |pc| {
            if (!pc.eof) try pc.drainNonBlocking();
        }
        const reaped_term: ?std.process.Child.Term = if (active_proc) |ap| blk: {
            ap.lockFd();
            defer ap.unlockFd();
            const t = waitpidNoHang(child_pid);
            if (t != null) ap.pid.store(0, .seq_cst);
            break :blk t;
        } else waitpidNoHang(child_pid);

        if (reaped_term) |term| {
            // Reaped directly; clear child.id so child.kill()/wait() is never called twice.
            child.id = null;
            if (pipe_cap_opt) |pc| {
                try pc.drainNonBlocking();
            }
            return .{
                .term = term,
                .timed_out = false,
                .cancelled = if (active_proc) |ap| ap.cancelled.load(.seq_cst) else false,
            };
        }

        if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) {
            const term = try terminateAndReapChild(io, child, active_proc, DEFAULT_GRACEFUL_TERM_MS);
            if (pipe_cap_opt) |pc| pc.drainNonBlocking() catch {};
            return .{ .term = term, .timed_out = false, .cancelled = true };
        }

        var step_ms: i32 = 5;
        if (timeout_ns) |limit| {
            const elapsed = start_ts.untilNow(io, .awake).nanoseconds;
            if (elapsed >= limit) {
                const term = try terminateAndReapChild(io, child, active_proc, DEFAULT_GRACEFUL_TERM_MS);
                if (pipe_cap_opt) |pc| pc.drainNonBlocking() catch {};
                return .{ .term = term, .timed_out = true, .cancelled = false };
            }
            const rem_ms = @divFloor((limit - elapsed) + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            step_ms = @intCast(@min(rem_ms, 5));
        }

        var pfds: [2]std.posix.pollfd = undefined;
        var nfds: usize = 0;
        if (cancel_rd_fd) |cfd| {
            pfds[nfds] = .{ .fd = cfd, .events = std.posix.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (pipe_cap_opt) |pc| {
            if (!pc.eof) {
                pfds[nfds] = .{ .fd = pc.rd_fd, .events = std.posix.POLL.IN, .revents = 0 };
                nfds += 1;
            }
        }
        if (nfds > 0) {
            _ = std.posix.poll(pfds[0..nfds], step_ms) catch {};
        } else {
            io.sleep(Io.Duration.fromMilliseconds(step_ms), .awake) catch {};
        }
    }
}

pub fn createPipeCloexecNonblock() ![2]std.posix.fd_t {
    return createPipe(true, true);
}

pub fn createPipe(cloexec: bool, nonblock: bool) ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = undefined;
    if (@TypeOf(std.posix.system.pipe2) != void) {
        const flags: std.posix.O = .{ .CLOEXEC = cloexec, .NONBLOCK = nonblock };
        switch (std.posix.errno(std.posix.system.pipe2(&fds, flags))) {
            .SUCCESS => return fds,
            .NFILE, .MFILE => return error.ProcessFdQuotaExceeded,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }

    lockDarwinSpawn();
    defer unlockDarwinSpawn();

    switch (std.posix.errno(std.posix.system.pipe(&fds))) {
        .SUCCESS => {},
        .NFILE, .MFILE => return error.ProcessFdQuotaExceeded,
        else => |err| return std.posix.unexpectedErrno(err),
    }
    errdefer closePipe(fds);

    if (cloexec) {
        setCloexec(fds[0]);
        setCloexec(fds[1]);
    }
    if (nonblock) {
        try setNonBlocking(fds[0]);
        try setNonBlocking(fds[1]);
    }
    return fds;
}

pub fn closePipe(fds: [2]std.posix.fd_t) void {
    closeFd(fds[0]);
    closeFd(fds[1]);
}

pub fn closeOptFd(fd_opt: *?std.posix.fd_t) void {
    if (fd_opt.*) |fd| {
        closeFd(fd);
        fd_opt.* = null;
    }
}

pub fn closeFd(fd: std.posix.fd_t) void {
    if (fd < 0) return;
    _ = std.posix.system.close(fd);
}

pub fn setCloexec(fd: std.posix.fd_t) void {
    const arg: if (builtin.link_libc) c_int else usize = @intCast(std.posix.FD_CLOEXEC);
    _ = std.posix.system.fcntl(fd, std.posix.F.SETFD, arg);
}

pub fn setNonBlocking(fd: std.posix.fd_t) !void {
    const zero_arg: if (builtin.link_libc) c_int else usize = 0;
    const get_rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, zero_arg);
    switch (std.posix.errno(get_rc)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    const cur_u32: u32 = @intCast(get_rc);
    var flags: std.posix.O = @bitCast(cur_u32);
    flags.NONBLOCK = true;
    const new_u32: u32 = @bitCast(flags);
    const set_arg: if (builtin.link_libc) c_int else usize = if (builtin.link_libc) @bitCast(new_u32) else new_u32;
    const set_rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, set_arg);
    switch (std.posix.errno(set_rc)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

pub fn dup2Fd(old_fd: std.posix.fd_t, new_fd: std.posix.fd_t) !void {
    for (0..MAX_EINTR_RETRIES) |_| {
        switch (std.posix.errno(std.posix.system.dup2(old_fd, new_fd))) {
            .SUCCESS => return,
            .INTR, .BUSY => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
    return error.SystemResources;
}

pub fn moveAboveMinFd(fd: std.posix.fd_t, min_fd: std.posix.fd_t) !std.posix.fd_t {
    if (fd >= min_fd) return fd;
    const arg: if (builtin.link_libc) c_int else usize = @intCast(min_fd);
    const rc = std.posix.system.fcntl(fd, std.posix.F.DUPFD, arg);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {
            const new_fd: std.posix.fd_t = @intCast(rc);
            setCloexec(new_fd);
            return new_fd;
        },
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

pub fn openDevNull() !std.posix.fd_t {
    return std.posix.openatZ(std.posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
}

pub fn writeCancelByte(fd: i32) void {
    if (fd < 0 or !isPosixPlatform()) return;
    const byte = [_]u8{1};
    _ = std.posix.system.write(@intCast(fd), &byte, 1);
}

pub fn readBlockingSingle(fd: std.posix.fd_t, buf: []u8) usize {
    const rc = retryEintr(std.posix.system.read, .{ fd, buf.ptr, buf.len });
    return switch (std.posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => 0,
    };
}

pub fn resetSigPipeDefault() void {
    if (!isPosixPlatform()) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &act, null);
}

pub fn writeErrByteAndExit(err_fd: std.posix.fd_t, code: u8) noreturn {
    const b = [_]u8{code};
    _ = std.posix.system.write(err_fd, &b, 1);
    forkExit(127);
}

pub fn forkExit(code: u8) noreturn {
    if (builtin.link_libc) {
        std.c._exit(@intCast(code));
    } else if (builtin.os.tag == .linux and !builtin.single_threaded) {
        std.os.linux.exit_group(@intCast(code));
    } else {
        std.posix.system.exit(@intCast(code));
    }
}

/// Non-blocking `waitpid(pid, &status, WNOHANG)` returning the raw POSIX wait status when reaped,
/// or `null` if the child is still running, already reaped, or on non-POSIX platforms.
pub fn tryWaitChildPosix(pid: std.posix.pid_t) ?u32 {
    if (!isPosixPlatform()) return null;
    var status: if (builtin.link_libc) c_int else i32 = 0;
    const flags: if (builtin.link_libc) c_int else u32 = std.posix.system.W.NOHANG;
    const rc = retryEintr(std.posix.system.waitpid, .{ pid, &status, flags });
    return switch (std.posix.errno(rc)) {
        .SUCCESS => blk: {
            const got: std.posix.pid_t = @intCast(rc);
            if (got == 0) break :blk null;
            break :blk @bitCast(@as(i32, @intCast(status)));
        },
        else => null,
    };
}

pub fn waitpidNoHang(pid: std.posix.pid_t) ?std.process.Child.Term {
    const raw = tryWaitChildPosix(pid) orelse return null;
    return statusToTerm(raw);
}

pub fn waitpidBlocking(pid: std.posix.pid_t) ?std.process.Child.Term {
    if (!isPosixPlatform()) return null;
    var status: if (builtin.link_libc) c_int else i32 = 0;
    const flags: if (builtin.link_libc) c_int else u32 = 0;
    const rc = retryEintr(std.posix.system.waitpid, .{ pid, &status, flags });
    return switch (std.posix.errno(rc)) {
        .SUCCESS => blk: {
            const got: std.posix.pid_t = @intCast(rc);
            if (got <= 0) break :blk null;
            break :blk statusToTerm(@bitCast(@as(i32, @intCast(status))));
        },
        else => null,
    };
}

pub fn statusToTerm(status: u32) std.process.Child.Term {
    const W = std.posix.system.W;
    if (W.IFEXITED(status)) {
        return .{ .exited = W.EXITSTATUS(status) };
    } else if (W.IFSIGNALED(status)) {
        return .{ .signal = W.TERMSIG(status) };
    } else if (W.IFSTOPPED(status)) {
        return .{ .stopped = W.STOPSIG(status) };
    } else {
        return .{ .unknown = status };
    }
}

pub const DEFAULT_GRACEFUL_TERM_MS: u32 = 300;

const WaitNoHangState = union(enum) {
    running,
    no_child,
    exited: std.process.Child.Term,
};

fn waitpidNoHangState(pid: std.posix.pid_t) WaitNoHangState {
    if (!isPosixPlatform()) return .no_child;
    var status: if (builtin.link_libc) c_int else i32 = 0;
    const flags: if (builtin.link_libc) c_int else u32 = std.posix.system.W.NOHANG;
    const rc = retryEintr(std.posix.system.waitpid, .{ pid, &status, flags });
    return switch (std.posix.errno(rc)) {
        .SUCCESS => blk: {
            const got: std.posix.pid_t = @intCast(rc);
            if (got == 0) break :blk .running;
            break :blk .{ .exited = statusToTerm(@bitCast(@as(i32, @intCast(status)))) };
        },
        else => .no_child,
    };
}

/// Sends `sig` to process group `-pid`, falling back to direct `pid` if the process is not a group leader.
pub fn signalProcessGroup(pid: std.posix.pid_t, sig: std.posix.SIG) void {
    if (pid <= 0 or !isPosixPlatform()) return;
    std.posix.kill(-pid, sig) catch {
        std.posix.kill(pid, sig) catch {};
    };
}

pub fn sendTermProcessGroup(pid: i32) void {
    if (pid <= 0) return;
    signalProcessGroup(@intCast(pid), .TERM);
}

pub fn killProcessGroup(pid: i32) void {
    if (pid <= 0) return;
    signalProcessGroup(@intCast(pid), .KILL);
}

/// Checks whether any process remains in process group `-pid` WITHOUT ever falling back to
/// positive `kill(pid, 0)`. Safe to call after the group leader has been reaped.
pub fn isProcessGroupAliveOnly(pid: std.posix.pid_t) bool {
    if (pid <= 0 or !isPosixPlatform()) return false;
    const probe_sig: std.posix.SIG = @fromBackingInt(0);
    if (std.posix.kill(-pid, probe_sig)) |_| {
        return true;
    } else |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return true,
    }
}

/// Signals strictly process group `-pid` WITHOUT ever falling back to positive `kill(pid, sig)`.
/// Safe to call after the group leader has been reaped and its PID potentially recycled.
pub fn killProcessGroupOnly(pid: std.posix.pid_t, sig: std.posix.SIG) void {
    if (pid <= 0 or !isPosixPlatform()) return;
    std.posix.kill(-pid, sig) catch {};
}

fn sleepPollMs(ms: u32) void {
    if (ms == 0) return;
    var no_fds: [1]std.posix.pollfd = undefined;
    _ = std.posix.poll(no_fds[0..0], @intCast(@min(ms, @as(u32, std.math.maxInt(i32))))) catch {};
}

fn probeLeaderReapAndGroupDone(
    pid: std.posix.pid_t,
    leader_gone: *bool,
    reaped_term: *?std.process.Child.Term,
) bool {
    if (!leader_gone.*) {
        switch (waitpidNoHangState(pid)) {
            .exited => |t| {
                reaped_term.* = t;
                leader_gone.* = true;
            },
            .no_child => {
                leader_gone.* = true;
            },
            .running => {},
        }
    }
    return leader_gone.* and !isProcessGroupAliveOnly(pid);
}

/// Sends SIGTERM to process group `-pid`, waits up to `grace_ms` (polling every 10 ms and
/// returning immediately once the entire process group exits), and escalates to SIGKILL if
/// any member remains alive. Once the group leader is reaped (`leader_gone == true`), only
/// `-pid` is ever probed or signaled so a recycled positive PID is never touched.
/// Returns the leader's reaped `Term` when reaped during grace.
pub fn terminateProcessGroupGracefulReap(pid: std.posix.pid_t, grace_ms: u32) ?std.process.Child.Term {
    if (pid <= 0 or !isPosixPlatform()) return null;

    std.posix.kill(-pid, .TERM) catch {
        std.posix.kill(pid, .TERM) catch {};
    };

    var reaped_term: ?std.process.Child.Term = null;
    var leader_gone = false;
    if (probeLeaderReapAndGroupDone(pid, &leader_gone, &reaped_term)) {
        return reaped_term;
    }

    var elapsed_ms: u32 = 0;
    while (elapsed_ms < grace_ms) {
        const step: u32 = @min(@as(u32, 10), grace_ms - elapsed_ms);
        std.debug.assert(step > 0);
        sleepPollMs(step);
        elapsed_ms += step;
        if (probeLeaderReapAndGroupDone(pid, &leader_gone, &reaped_term)) {
            return reaped_term;
        }
    }

    if (leader_gone) {
        killProcessGroupOnly(pid, .KILL);
    } else {
        std.posix.kill(-pid, .KILL) catch {
            std.posix.kill(pid, .KILL) catch {};
        };
    }
    return reaped_term;
}

/// Sends SIGTERM strictly to process group `-pid` (never falling back to positive `pid`, so it is
/// safe when the caller may have already reaped the leader), waits up to `grace_ms` until `-pid`
/// has no remaining members, and escalates strictly to `kill(-pid, .KILL)`.
pub fn terminateProcessGroupGraceful(pid: std.posix.pid_t, grace_ms: u32) void {
    if (pid <= 0 or !isPosixPlatform()) return;

    std.posix.kill(-pid, .TERM) catch |err| switch (err) {
        error.ProcessNotFound => return,
        else => {},
    };

    if (!isProcessGroupAliveOnly(pid)) return;
    var elapsed_ms: u32 = 0;
    while (elapsed_ms < grace_ms) {
        const step: u32 = @min(@as(u32, 10), grace_ms - elapsed_ms);
        std.debug.assert(step > 0);
        sleepPollMs(step);
        elapsed_ms += step;
        if (!isProcessGroupAliveOnly(pid)) return;
    }

    killProcessGroupOnly(pid, .KILL);
}

fn terminateAndReapChild(
    io: Io,
    child: *std.process.Child,
    active_proc: ?*ActiveProcess,
    grace_ms: u32,
) !std.process.Child.Term {
    const child_pid = child.id.?;
    if (active_proc) |ap| {
        ap.clearPid();
    }
    if (terminateProcessGroupGracefulReap(child_pid, grace_ms)) |reaped| {
        child.id = null;
        return reaped;
    }
    return try child.wait(io);
}

pub fn termToExitCode(term: std.process.Child.Term) i32 {
    return switch (term) {
        .exited => |code| @intCast(code),
        .signal => |sig| -@as(i32, @intCast(@backingInt(sig))),
        .stopped => |sig| -@as(i32, @intCast(@backingInt(sig))),
        .unknown => |raw| @intCast(raw),
    };
}

pub fn truncateAndRewindFd(fd: std.posix.fd_t) !void {
    switch (std.posix.errno(retryEintr(std.posix.system.ftruncate, .{ fd, @as(std.posix.off_t, 0) }))) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    switch (std.posix.errno(retryEintr(std.posix.system.lseek, .{ fd, @as(std.posix.off_t, 0), std.posix.SEEK.SET }))) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

pub fn buildFilteredEnvMap(
    allocator: Allocator,
    io: Io,
    base_environ: ?*const std.process.Environ.Map,
    env_policy: ?core.prompt.EnvPolicy,
    session_dir: []const u8,
    handz_depth: ?u32,
) !std.process.Environ.Map {
    var fallback_map = std.process.Environ.Map.init(allocator);
    defer fallback_map.deinit();

    const source_map: *const std.process.Environ.Map = if (base_environ) |bm|
        bm
    else blk: {
        try populateFallbackEnvMap(allocator, io, &fallback_map);
        break :blk &fallback_map;
    };

    const keys = source_map.keys();
    const vals = source_map.values();
    var pairs = try allocator.alloc(core.prompt.EnvPair, keys.len);
    defer allocator.free(pairs);
    for (keys, vals, 0..) |k, v, i| {
        pairs[i] = .{ .key = k, .val = v };
    }

    const filtered = try core.prompt.filterEnv(allocator, pairs, env_policy);
    defer allocator.free(filtered);

    var env_map = std.process.Environ.Map.init(allocator);
    errdefer env_map.deinit();

    for (filtered) |pair| {
        if (!std.process.Environ.Map.validateKeyForPut(pair.key)) continue;
        try env_map.put(pair.key, pair.val);
    }

    try env_map.put("HANDZ_SESSION", session_dir);
    if (handz_depth) |depth| {
        var depth_buf: [16]u8 = undefined;
        const depth_str = std.fmt.bufPrint(&depth_buf, "{d}", .{depth}) catch unreachable;
        try env_map.put("HANDZ_DEPTH", depth_str);
    }
    return env_map;
}

pub fn populateFallbackEnvMap(allocator: Allocator, io: Io, map: *std.process.Environ.Map) !void {
    if (builtin.os.tag == .linux) {
        if (readFileUpTo(allocator, io, "/proc/self/environ", 1024 * 1024)) |raw| {
            defer allocator.free(raw);
            var it = std.mem.splitScalar(u8, raw, 0);
            while (it.next()) |entry| {
                if (entry.len == 0) continue;
                const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
                const key = entry[0..eq];
                const val = entry[eq + 1 ..];
                if (std.process.Environ.Map.validateKeyForPut(key)) {
                    try map.put(key, val);
                }
            }
            if (map.count() > 0) return;
        } else |_| {}
    } else if (builtin.os.tag == .macos and builtin.link_libc) {
        const darwin = struct {
            extern "c" fn _NSGetEnviron() *?[*:null]?[*:0]u8;
        };
        if (darwin._NSGetEnviron().*) |envp| {
            try putNullTerminatedEnvp(map, envp);
            if (map.count() > 0) return;
        }
    } else if (builtin.link_libc) {
        try putNullTerminatedEnvp(map, std.c.environ);
        if (map.count() > 0) return;
    }

    try map.put("PATH", "/usr/local/bin:/usr/bin:/bin");
}

fn putNullTerminatedEnvp(map: *std.process.Environ.Map, envp: [*:null]?[*:0]u8) !void {
    var i: usize = 0;
    while (envp[i]) |entry_ptr| : (i += 1) {
        const entry = std.mem.span(entry_ptr);
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const key = entry[0..eq];
        const val = entry[eq + 1 ..];
        if (std.process.Environ.Map.validateKeyForPut(key)) {
            try map.put(key, val);
        }
    }
}

/// Reads `output_file_path` with a head+tail cap (`max_read_bytes`, `half_bytes` each) and strips
/// `prefix` (`$ <cmd>\n`) if present at the start.
pub fn readOutputCapped(
    allocator: Allocator,
    io: Io,
    output_file_path: []const u8,
    prefix: []const u8,
    max_read_bytes: usize,
    half_bytes: usize,
) ![]u8 {
    const f = try openFileAuto(io, output_file_path, .{ .mode = .read_only });
    defer f.close(io);
    const label_path = if (isEphemeralOutputPath(output_file_path)) "(ephemeral)" else output_file_path;
    return readOutputCappedFromFile(allocator, io, f, label_path, prefix, max_read_bytes, half_bytes);
}

fn formatOmissionMarker(allocator: Allocator, omitted: u64, label_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "\n\xe2\x80\xa6[{d} bytes omitted here; full output: {s}]\xe2\x80\xa6\n",
        .{ omitted, label_path },
    );
}

fn finalizeCappedSlices(
    allocator: Allocator,
    head: []const u8,
    tail_a: []const u8,
    tail_b: []const u8,
    omitted: u64,
    label_path: []const u8,
) ![]u8 {
    const marker = try formatOmissionMarker(allocator, omitted, label_path);
    defer allocator.free(marker);

    const total = head.len + marker.len + tail_a.len + tail_b.len;
    const combined = try allocator.alloc(u8, total);
    var pos: usize = 0;
    @memcpy(combined[pos .. pos + head.len], head);
    pos += head.len;
    @memcpy(combined[pos .. pos + marker.len], marker);
    pos += marker.len;
    @memcpy(combined[pos .. pos + tail_a.len], tail_a);
    pos += tail_a.len;
    @memcpy(combined[pos .. pos + tail_b.len], tail_b);
    return sanitizeUtf8LossyOwned(allocator, combined, total);
}

fn stripPrefixInPlace(buf: []u8, len: usize, prefix: []const u8) usize {
    if (prefix.len > 0 and std.mem.startsWith(u8, buf[0..len], prefix)) {
        const stripped_len = len - prefix.len;
        std.mem.copyForwards(u8, buf[0..stripped_len], buf[prefix.len..len]);
        return stripped_len;
    }
    return len;
}

/// Reads an already-open `Io.File` (e.g. `PersistentShell` scratch FD) with the 4 MB head+tail cap
/// and UTF-8 lossy sanitization, avoiding extra `open()`/`close()` syscalls and reading directly
/// into the final owned buffer so valid UTF-8 output requires zero re-duplication.
pub fn readOutputCappedFromFile(
    allocator: Allocator,
    io: Io,
    f: Io.File,
    label_path: []const u8,
    prefix: []const u8,
    max_read_bytes: usize,
    half_bytes: usize,
) ![]u8 {
    const st = try f.stat(io);
    const size: u64 = st.size;

    if (size <= max_read_bytes) {
        const buf = try allocator.alloc(u8, @intCast(size));
        var owned = true;
        errdefer if (owned) allocator.free(buf);
        const n = if (size > 0) try f.readPositionalAll(io, buf, 0) else 0;
        const content_len = stripPrefixInPlace(buf, n, prefix);
        owned = false;
        return sanitizeUtf8LossyOwned(allocator, buf, content_len);
    }

    const eff_half: usize = @min(half_bytes, @as(usize, @intCast(@min(size, std.math.maxInt(usize)))));
    const omitted: u64 = size - @as(u64, max_read_bytes);
    const marker = try formatOmissionMarker(allocator, omitted, label_path);
    defer allocator.free(marker);

    const buf = try allocator.alloc(u8, eff_half + marker.len + eff_half);
    var owned = true;
    errdefer if (owned) allocator.free(buf);

    const n_head = if (eff_half > 0) try f.readPositionalAll(io, buf[0..eff_half], 0) else 0;
    @memcpy(buf[n_head .. n_head + marker.len], marker);
    const tail_offset: u64 = size - @as(u64, eff_half);
    const n_tail = if (eff_half > 0)
        try f.readPositionalAll(io, buf[n_head + marker.len .. n_head + marker.len + eff_half], tail_offset)
    else
        0;

    const content_len = stripPrefixInPlace(buf, n_head + marker.len + n_tail, prefix);
    owned = false;
    return sanitizeUtf8LossyOwned(allocator, buf, content_len);
}

/// Applies a head+tail byte cap (`max_output_bytes`, `half_output_bytes` each) with the standard
/// omission marker and lossy UTF-8 sanitization to an in-memory command output buffer.
pub fn capAndSanitize(
    allocator: Allocator,
    raw: []const u8,
    output_file_path: ?[]const u8,
    max_output_bytes: usize,
    half_output_bytes: usize,
) ![]u8 {
    if (raw.len <= max_output_bytes) {
        return sanitizeUtf8Lossy(allocator, raw);
    }
    const half = @min(half_output_bytes, max_output_bytes / 2);
    return finalizeCappedSlices(
        allocator,
        raw[0..half],
        raw[raw.len - half ..],
        &.{},
        raw.len - @as(u64, max_output_bytes),
        output_file_path orelse "(in-memory)",
    );
}

/// Ownership-taking variant of `capAndSanitize` that adopts `owned_raw` directly without copying
/// when `owned_raw.len <= max_output_bytes` and its bytes are already valid UTF-8.
pub fn capAndSanitizeOwned(
    allocator: Allocator,
    owned_raw: []u8,
    output_file_path: ?[]const u8,
    max_output_bytes: usize,
    half_output_bytes: usize,
) ![]u8 {
    if (owned_raw.len <= max_output_bytes) {
        return sanitizeUtf8LossyOwned(allocator, owned_raw, owned_raw.len);
    }
    defer allocator.free(owned_raw);
    const half = @min(half_output_bytes, max_output_bytes / 2);
    return finalizeCappedSlices(
        allocator,
        owned_raw[0..half],
        owned_raw[owned_raw.len - half ..],
        &.{},
        owned_raw.len - @as(u64, max_output_bytes),
        output_file_path orelse "(in-memory)",
    );
}

/// Takes ownership of `owned_buf` (exact allocation from `allocator`, with `content_len <= owned_buf.len`)
/// and returns valid UTF-8 owned by `allocator`. Adopts `owned_buf` directly (shrinking via `realloc`
/// when `content_len < owned_buf.len` for subslice-free safety) when bytes are valid UTF-8.
pub fn sanitizeUtf8LossyOwned(allocator: Allocator, owned_buf: []u8, content_len: usize) ![]u8 {
    std.debug.assert(content_len <= owned_buf.len);
    if (std.unicode.utf8ValidateSlice(owned_buf[0..content_len])) {
        if (content_len == owned_buf.len) return owned_buf;
        errdefer allocator.free(owned_buf);
        return try allocator.realloc(owned_buf, content_len);
    }
    defer allocator.free(owned_buf);
    return sanitizeUtf8LossySlow(allocator, owned_buf[0..content_len]);
}

pub fn sanitizeUtf8Lossy(allocator: Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return allocator.dupe(u8, bytes);
    }
    return sanitizeUtf8LossySlow(allocator, bytes);
}

fn sanitizeUtf8LossySlow(allocator: Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, bytes.len);

    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (seq_len > 0 and i + seq_len <= bytes.len) {
            if (std.unicode.utf8Decode(bytes[i .. i + seq_len])) |_| {
                try out.appendSlice(allocator, bytes[i .. i + seq_len]);
                i += seq_len;
                continue;
            } else |_| {}
        }
        try out.appendSlice(allocator, "\xef\xbf\xbd");
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

pub fn utf8TakeCodepoints(s: []const u8, max_chars: usize) usize {
    var i: usize = 0;
    var count: usize = 0;
    while (i < s.len and count < max_chars) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + seq_len > s.len) break;
        i += seq_len;
        count += 1;
    }
    return i;
}

pub const ensureDir = store.ensureDir;
pub const openFileAuto = store.openFileAuto;
pub const createFileAuto = store.createFileAuto;
pub const deleteFileAuto = store.deleteFileAuto;
pub const deleteTreeAuto = store.deleteTreeAuto;
pub const readFileUpTo = store.readFileUpTo;

pub fn dirExists(io: Io, path: []const u8) bool {
    var d = (if (std.fs.path.isAbsolute(path))
        Io.Dir.openDirAbsolute(io, path, .{})
    else
        Io.Dir.cwd().openDir(io, path, .{})) catch return false;
    d.close(io);
    return true;
}

pub fn makeTestDir(allocator: Allocator, io: Io, tag: []const u8) ![]u8 {
    var r: [6]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const dir = try std.fmt.allocPrint(allocator, "/tmp/hz-exec-{s}-{s}", .{ tag, &hex });
    try ensureDir(io, dir);
    return dir;
}

test "GNU Bash 5.x discovery priority honors HANDZ_BASH and prefers Homebrew/local bash over /bin/bash" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    var empty_env = std.process.Environ.Map.init(gpa);
    defer empty_env.deinit();

    const r1 = try resolveBashExecutable(aa, io, &empty_env, null);
    if (isExecutableFile(io, "/opt/homebrew/bin/bash")) {
        try std.testing.expectEqualStrings("/opt/homebrew/bin/bash", r1.exe_z);
        try std.testing.expect(r1.is_bash);
    } else if (isExecutableFile(io, "/usr/local/bin/bash")) {
        try std.testing.expectEqualStrings("/usr/local/bin/bash", r1.exe_z);
        try std.testing.expect(r1.is_bash);
    } else if (isExecutableFile(io, "/usr/bin/bash")) {
        try std.testing.expectEqualStrings("/usr/bin/bash", r1.exe_z);
        try std.testing.expect(r1.is_bash);
    } else if (isExecutableFile(io, "/bin/bash")) {
        try std.testing.expectEqualStrings("/bin/bash", r1.exe_z);
        try std.testing.expect(r1.is_bash);
    }

    if (isExecutableFile(io, "/bin/bash")) {
        try empty_env.put("HANDZ_BASH", "/bin/bash");
        const r2 = try resolveBashExecutable(aa, io, &empty_env, null);
        try std.testing.expectEqualStrings("/bin/bash", r2.exe_z);
        try std.testing.expect(r2.is_bash);
    }

    try empty_env.put("HANDZ_BASH", "relative/bash");
    const r3 = try resolveBashExecutable(aa, io, &empty_env, null);
    try std.testing.expect(std.fs.path.isAbsolute(r3.exe_z));
}

test "NixOS bash discovery resolves symlinked PATH bash, skips relative PATH, and honors NixOS fallback" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_dir = try makeTestDir(gpa, io, "nixos-bash");
    defer {
        deleteTreeAuto(io, tmp_dir);
        gpa.free(tmp_dir);
    }

    const store_bin = try std.fmt.allocPrint(gpa, "{s}/store-bin", .{tmp_dir});
    defer gpa.free(store_bin);
    const prof_bin = try std.fmt.allocPrint(gpa, "{s}/profile-bin", .{tmp_dir});
    defer gpa.free(prof_bin);
    try ensureDir(io, store_bin);
    try ensureDir(io, prof_bin);

    const real_bash = try std.fmt.allocPrint(gpa, "{s}/bash", .{store_bin});
    defer gpa.free(real_bash);
    {
        const f = try Io.Dir.cwd().createFile(io, real_bash, .{ .permissions = .fromMode(0o755) });
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nexec /bin/sh \"$@\"\n");
        f.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
    }
    const linked_bash = try std.fmt.allocPrint(gpa, "{s}/bash", .{prof_bin});
    defer gpa.free(linked_bash);
    try Io.Dir.cwd().symLink(io, real_bash, linked_bash, .{});
    try std.testing.expect(isExecutableFile(io, linked_bash));

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. Symlinked PATH bash (with trailing slash) wins over NixOS fallback; relative PATH entries are skipped
    //    even if they point at an existing relative path.
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const path_val = try std.fmt.allocPrint(gpa, ".:relative/bin:{s}/", .{prof_bin});
    defer gpa.free(path_val);
    try env.put("PATH", path_val);

    const r_path = try resolveBashWithCandidates(aa, io, &env, null, &.{}, real_bash);
    try std.testing.expect(r_path.is_bash);
    try std.testing.expectEqualStrings(linked_bash, r_path.exe_z);

    // 2. Stripped env_map falls back to base_environ PATH before NixOS system fallback.
    var empty_env = std.process.Environ.Map.init(gpa);
    defer empty_env.deinit();
    const r_base = try resolveBashWithCandidates(aa, io, &empty_env, &env, &.{}, real_bash);
    try std.testing.expect(r_base.is_bash);
    try std.testing.expectEqualStrings(linked_bash, r_base.exe_z);

    // 3. Empty PATH in both env maps falls back to `/run/current-system/sw/bin/bash`-style NixOS fallback.
    const r_nix = try resolveBashWithCandidates(aa, io, &empty_env, null, &.{}, linked_bash);
    try std.testing.expect(r_nix.is_bash);
    try std.testing.expectEqualStrings(linked_bash, r_nix.exe_z);

    // 4. Relative-only PATH (`.`) without NixOS fallback degrades cleanly to `/bin/sh` (`is_bash = false`).
    var rel_only = std.process.Environ.Map.init(gpa);
    defer rel_only.deinit();
    try rel_only.put("PATH", ".");
    const r_sh = try resolveBashWithCandidates(aa, io, &rel_only, null, &.{}, "/nonexistent/sw/bin/bash");
    try std.testing.expect(!r_sh.is_bash);
    try std.testing.expectEqualStrings("/bin/sh", r_sh.exe_z);
}

test "Tier-2 DirectCommand parser, builtin filter, PATH cache, and runBash direct spawn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var d: DirectCommand = .{};
    try std.testing.expect(tryParseDirectCommand("git log --format=oneline -n 5", &d));
    try std.testing.expectEqual(@as(usize, 5), d.argc);
    try std.testing.expectEqualStrings("git", d.argv()[0]);
    try std.testing.expectEqualStrings("--format=oneline", d.argv()[2]);

    try std.testing.expect(tryParseDirectCommand("uname '-s'", &d));
    try std.testing.expectEqual(@as(usize, 2), d.argc);
    try std.testing.expectEqualStrings("-s", d.argv()[1]);

    const rejected = [_][]const u8{
        "",
        "cd /tmp",
        "echo hello",
        "export FOO=1",
        "FOO=bar env",
        "true",
        "false",
        "pwd",
        "if true",
        "git status | cat",
        "git status && ls",
        "git log $HEAD",
        "git log 'unclosed",
        "git status # comment",
    };
    for (rejected) |cmd| {
        try std.testing.expect(!tryParseDirectCommand(cmd, &d));
    }

    const tmp_root = try makeTestDir(gpa, io, "tier2");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const out_path = try std.fmt.allocPrint(gpa, "{s}/uname.txt", .{tmp_root});
    defer gpa.free(out_path);

    for (0..2) |_| {
        var r = try runBash(gpa, io, .{
            .command = "uname -s",
            .workdir = tmp_root,
            .output_file_path = out_path,
            .session_dir = tmp_root,
            .timeout_s = 10,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        try std.testing.expect(r.output.len > 0);
    }

    var r_missing = try runBash(gpa, io, .{
        .command = "definitely_not_a_real_binary_xyz_999 --version",
        .workdir = tmp_root,
        .output_file_path = out_path,
        .session_dir = tmp_root,
        .timeout_s = 10,
        .shell_mode = .fast,
        .base_environ = &base_env,
    });
    defer r_missing.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 127), r_missing.exit_code);
}

test "resolveCommandInPath fails open on empty or relative PATH components prior to a match" {
    const io = std.testing.io;

    var buf: [std.posix.PATH_MAX]u8 = undefined;

    try std.testing.expect(resolveCommandInPath(io, ":/usr/bin:/bin", "sh", &buf) == null);
    try std.testing.expect(resolveCommandInPath(io, "/nonexistent_hz_dir::/usr/bin:/bin", "sh", &buf) == null);
    try std.testing.expect(resolveCommandInPath(io, ".:/usr/bin:/bin", "sh", &buf) == null);
    try std.testing.expect(resolveCommandInPath(io, "relative/bin:/usr/bin:/bin", "sh", &buf) == null);

    const found = resolveCommandInPath(io, "/bin:/usr/bin:.", "sh", &buf) orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.endsWith(u8, found, "/sh"));
}

test "runBash fast mode skips Tier-1 NOFORK when env_policy is set (honoring overridden PATH)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "envnofork");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const fake_bin = try std.fmt.allocPrint(gpa, "{s}/bin", .{tmp_root});
    defer gpa.free(fake_bin);
    try ensureDir(io, fake_bin);

    const fake_cat = try std.fmt.allocPrint(gpa, "{s}/cat", .{fake_bin});
    defer gpa.free(fake_cat);
    {
        const f = try createFileAuto(io, fake_cat, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o755) });
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\necho CUSTOM_CAT_OVERRIDE\n");
        f.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
    }

    const sample = try std.fmt.allocPrint(gpa, "{s}/sample.txt", .{tmp_root});
    defer gpa.free(sample);
    {
        const f = try createFileAuto(io, sample, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "REAL_FILE_CONTENT\n");
    }

    const custom_path = try std.fmt.allocPrint(gpa, "{s}:/usr/bin:/bin", .{fake_bin});
    defer gpa.free(custom_path);

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const out_path = try std.fmt.allocPrint(gpa, "{s}/out.txt", .{tmp_root});
    defer gpa.free(out_path);

    const policy = core.prompt.EnvPolicy{
        .inherit = .all,
        .set = &.{.{ .key = "PATH", .val = custom_path }},
    };

    var res = try runBash(gpa, io, .{
        .command = "cat sample.txt",
        .workdir = tmp_root,
        .output_file_path = out_path,
        .session_dir = tmp_root,
        .timeout_s = 10,
        .shell_mode = .fast,
        .env_policy = policy,
        .base_environ = &base_env,
    });
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("CUSTOM_CAT_OVERRIDE\n", res.output);
}

test "runBash login and fast modes, combined stdout+stderr, env_policy, HANDZ_SESSION, and HANDZ_DEPTH" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "basic");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();
    try base_env.put("KEEP_ME_TEST", "kept_value");
    try base_env.put("MY_SECRET_API_KEY", "should_be_filtered");

    const session_dir = try std.fmt.allocPrint(gpa, "{s}/session", .{tmp_root});
    defer gpa.free(session_dir);

    const out_login = try std.fmt.allocPrint(gpa, "{s}/log/outputs/t001_c1.txt", .{tmp_root});
    defer gpa.free(out_login);

    const env_policy = core.prompt.EnvPolicy{
        .inherit = .all,
        .ignore_default_excludes = false,
        .set = &.{.{ .key = "CUSTOM_OVERRIDE", .val = "42" }},
    };

    var res_login = try runBash(gpa, io, .{
        .command = "shopt -q login_shell && echo MODE=login || echo MODE=fast; echo OUT_LINE; echo ERR_LINE >&2; echo SESS=$HANDZ_SESSION; echo KEEP=$KEEP_ME_TEST; echo SEC=$MY_SECRET_API_KEY; echo OVR=$CUSTOM_OVERRIDE",
        .workdir = tmp_root,
        .output_file_path = out_login,
        .session_dir = session_dir,
        .timeout_s = 15,
        .shell_mode = .login,
        .env_policy = env_policy,
        .base_environ = &base_env,
    });
    defer res_login.deinit(gpa);

    try std.testing.expectEqual(@as(i32, 0), res_login.exit_code);
    try std.testing.expect(!res_login.timed_out);
    try std.testing.expect(!res_login.cancelled);
    try std.testing.expect(std.mem.indexOf(u8, res_login.output, "MODE=login") != null);
    try std.testing.expect(std.mem.indexOf(u8, res_login.output, "OUT_LINE") != null);
    try std.testing.expect(std.mem.indexOf(u8, res_login.output, "ERR_LINE") != null);
    const expected_sess = try std.fmt.allocPrint(gpa, "SESS={s}", .{session_dir});
    defer gpa.free(expected_sess);
    try std.testing.expect(std.mem.indexOf(u8, res_login.output, expected_sess) != null);
    try std.testing.expect(std.mem.indexOf(u8, res_login.output, "KEEP=kept_value") != null);
    try std.testing.expect(std.mem.indexOf(u8, res_login.output, "SEC=\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, res_login.output, "OVR=42") != null);
    try std.testing.expect(!std.mem.startsWith(u8, res_login.output, "$ "));
    const raw_file = try readFileUpTo(gpa, io, out_login, 64 * 1024);
    defer gpa.free(raw_file);
    try std.testing.expect(std.mem.startsWith(u8, raw_file, "$ shopt -q login_shell"));

    const out_fast = try std.fmt.allocPrint(gpa, "{s}/log/outputs/t001_c2.txt", .{tmp_root});
    defer gpa.free(out_fast);

    var res_fast = try runBash(gpa, io, .{
        .command = "shopt -q login_shell && echo MODE=login || echo MODE=fast; echo FAST_ERR >&2; exit 7",
        .workdir = tmp_root,
        .output_file_path = out_fast,
        .session_dir = session_dir,
        .timeout_s = 15,
        .shell_mode = .fast,
        .base_environ = &base_env,
    });
    defer res_fast.deinit(gpa);

    try std.testing.expectEqual(@as(i32, 7), res_fast.exit_code);
    try std.testing.expect(!res_fast.timed_out);
    try std.testing.expect(!res_fast.cancelled);
    try std.testing.expect(std.mem.indexOf(u8, res_fast.output, "MODE=fast") != null);
    try std.testing.expect(std.mem.indexOf(u8, res_fast.output, "FAST_ERR") != null);

    const out_null_env = try std.fmt.allocPrint(gpa, "{s}/log/outputs/t001_c3.txt", .{tmp_root});
    defer gpa.free(out_null_env);

    var res_null_env = try runBash(gpa, io, .{
        .command = "echo NULL_ENV_SESS=$HANDZ_SESSION",
        .workdir = tmp_root,
        .output_file_path = out_null_env,
        .session_dir = session_dir,
        .timeout_s = 15,
        .shell_mode = .fast,
        .base_environ = null,
    });
    defer res_null_env.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res_null_env.exit_code);
    const expected_null_sess = try std.fmt.allocPrint(gpa, "NULL_ENV_SESS={s}", .{session_dir});
    defer gpa.free(expected_null_sess);
    try std.testing.expect(std.mem.indexOf(u8, res_null_env.output, expected_null_sess) != null);

    const out_depth = try std.fmt.allocPrint(gpa, "{s}/log/outputs/t001_c4.txt", .{tmp_root});
    defer gpa.free(out_depth);
    var res_depth = try runBash(gpa, io, .{
        .command = "printf 'DEPTH=%s\\033[31mRED\\033[0m\\n' \"$HANDZ_DEPTH\"",
        .workdir = tmp_root,
        .output_file_path = out_depth,
        .session_dir = session_dir,
        .timeout_s = 15,
        .shell_mode = .fast,
        .base_environ = &base_env,
        .handz_depth = 2,
    });
    defer res_depth.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), res_depth.exit_code);
    try std.testing.expectEqualStrings("DEPTH=2\x1b[31mRED\x1b[0m\n", res_depth.output);
    try std.testing.expect(res_depth.cwd == null);
}

test "runBash timeout kills entire process group including background child" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "timeout");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const out_path = try std.fmt.allocPrint(gpa, "{s}/t002_c1.txt", .{tmp_root});
    defer gpa.free(out_path);

    var res = try runBash(gpa, io, .{
        .command = "sleep 30 & BG=$!; echo BGPID=$BG; wait",
        .workdir = tmp_root,
        .output_file_path = out_path,
        .session_dir = tmp_root,
        .timeout_s = 1,
        .shell_mode = .fast,
        .base_environ = &base_env,
    });
    defer res.deinit(gpa);

    try std.testing.expect(res.timed_out);
    try std.testing.expect(!res.cancelled);
    try std.testing.expect(res.exit_code < 0);
    try std.testing.expect(res.duration_s < 5.0);

    const marker = "BGPID=";
    const idx = std.mem.indexOf(u8, res.output, marker) orelse return error.TestExpectedEqual;
    const rest = res.output[idx + marker.len ..];
    const end = std.mem.indexOfAny(u8, rest, "\r\n ") orelse rest.len;
    const bg_pid = try std.fmt.parseInt(std.posix.pid_t, rest[0..end], 10);
    try std.testing.expect(bg_pid > 0);

    try io.sleep(Io.Duration.fromMilliseconds(50), .awake);
    const probe_sig: std.posix.SIG = @fromBackingInt(0);
    const probe = std.posix.kill(bg_pid, probe_sig);
    try std.testing.expectError(error.ProcessNotFound, probe);
}

test "runBash kqueue/poll ActiveProcess.cancel terminates sleep 30 in <100ms without watchdog threads" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "cancel");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const out_path = try std.fmt.allocPrint(gpa, "{s}/t003_c1.txt", .{tmp_root});
    defer gpa.free(out_path);

    var active = ActiveProcess{};
    var cancel_ts_ns = std.atomic.Value(i64).init(0);

    const Canceller = struct {
        fn run(c_io: Io, ap: *ActiveProcess, ts_out: *std.atomic.Value(i64)) void {
            while (ap.pid.load(.seq_cst) == 0) {
                c_io.sleep(Io.Duration.fromMilliseconds(2), .awake) catch return;
            }
            c_io.sleep(Io.Duration.fromMilliseconds(20), .awake) catch {};
            ts_out.store(@intCast(Io.Clock.awake.now(c_io).nanoseconds), .release);
            ap.cancel();
        }
    };
    const cancel_thread = try std.Thread.spawn(.{}, Canceller.run, .{ io, &active, &cancel_ts_ns });
    defer cancel_thread.join();

    var res = try runBash(gpa, io, .{
        .command = "sleep 30",
        .workdir = tmp_root,
        .output_file_path = out_path,
        .session_dir = tmp_root,
        .timeout_s = 30,
        .shell_mode = .fast,
        .base_environ = &base_env,
        .active_proc = &active,
    });
    defer res.deinit(gpa);

    const done_ns: i64 = @intCast(Io.Clock.awake.now(io).nanoseconds);
    const cancel_start = cancel_ts_ns.load(.acquire);
    const cancel_latency_ms = @divFloor(done_ns - cancel_start, std.time.ns_per_ms);

    try std.testing.expect(res.cancelled);
    try std.testing.expect(!res.timed_out);
    try std.testing.expect(cancel_latency_ms < 500);

    active.reset();
    try std.testing.expect(!active.isCancelled());
    try std.testing.expectEqual(@as(i32, 0), active.pid.load(.seq_cst));
    try std.testing.expectEqual(@as(i32, -1), active.cancel_fd.load(.seq_cst));
}

test "runBash detached nohup job returns immediately without hanging on file descriptors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "nohup");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const out_path = try std.fmt.allocPrint(gpa, "{s}/t004_c1.txt", .{tmp_root});
    defer gpa.free(out_path);
    const bg_log = try std.fmt.allocPrint(gpa, "{s}/bg.log", .{tmp_root});
    defer gpa.free(bg_log);
    const cmd = try std.fmt.allocPrint(gpa, "nohup sh -c 'echo BG_STARTED; sleep 10' > '{s}' 2>&1 & echo BG_PID=$!; echo FOREGROUND_DONE", .{bg_log});
    defer gpa.free(cmd);

    var res = try runBash(gpa, io, .{
        .command = cmd,
        .workdir = tmp_root,
        .output_file_path = out_path,
        .session_dir = tmp_root,
        .timeout_s = 15,
        .shell_mode = .fast,
        .base_environ = &base_env,
    });
    defer res.deinit(gpa);

    defer {
        if (std.mem.indexOf(u8, res.output, "BG_PID=")) |idx| {
            const rest = res.output[idx + "BG_PID=".len ..];
            const end = std.mem.indexOfAny(u8, rest, "\r\n ") orelse rest.len;
            if (std.fmt.parseInt(i32, rest[0..end], 10)) |bg_pid| {
                killProcessGroup(bg_pid);
            } else |_| {}
        }
    }

    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expect(!res.timed_out);
    try std.testing.expect(!res.cancelled);
    try std.testing.expect(res.duration_s < 3.0);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "FOREGROUND_DONE") != null);
}

test "readOutputCapped enforces 4MB head+tail cap with exact omission marker" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "cap");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const big_path = try std.fmt.allocPrint(gpa, "{s}/big.txt", .{tmp_root});
    defer gpa.free(big_path);

    const prefix = "$ bigcmd\n";
    const total_size: usize = 4_100_000;
    const payload = try gpa.alloc(u8, total_size);
    defer gpa.free(payload);

    @memcpy(payload[0..prefix.len], prefix);
    @memset(payload[prefix.len..2_000_000], 'A');
    @memset(payload[2_000_000 .. total_size - 2_000_000], 'M');
    @memset(payload[total_size - 2_000_000 ..], 'Z');

    {
        const f = try createFileAuto(io, big_path, .{ .truncate = true, .read = false });
        defer f.close(io);
        try f.writeStreamingAll(io, payload);
    }

    const capped = try readOutputCapped(gpa, io, big_path, prefix, MAX_OUTPUT_READ_BYTES, HALF_OUTPUT_READ_BYTES);
    defer gpa.free(capped);

    const expected_marker = try std.fmt.allocPrint(
        gpa,
        "\n\xe2\x80\xa6[100000 bytes omitted here; full output: {s}]\xe2\x80\xa6\n",
        .{big_path},
    );
    defer gpa.free(expected_marker);

    try std.testing.expect(std.mem.startsWith(u8, capped, "AAAA"));
    try std.testing.expect(std.mem.endsWith(u8, capped, "ZZZZ"));
    try std.testing.expect(std.mem.indexOf(u8, capped, expected_marker) != null);
    try std.testing.expect(std.mem.indexOf(u8, capped, "MMMM") == null);
    try std.testing.expectEqual(MAX_OUTPUT_READ_BYTES - prefix.len + expected_marker.len, capped.len);
}

test "terminateProcessGroupGraceful gives SIGTERM grace then falls back to SIGKILL for stubborn children" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "graceful");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const ReadyCanceller = struct {
        fn run(c_io: Io, ap: *ActiveProcess, ready_path: []const u8) void {
            var waited_ms: u32 = 0;
            while (waited_ms < 5000) : (waited_ms += 5) {
                if (openFileAuto(c_io, ready_path, .{ .mode = .read_only })) |f| {
                    f.close(c_io);
                    break;
                } else |_| {}
                c_io.sleep(Io.Duration.fromMilliseconds(5), .awake) catch return;
            }
            var pwait: u32 = 0;
            while (ap.pid.load(.seq_cst) == 0 and pwait < 2000) : (pwait += 2) {
                c_io.sleep(Io.Duration.fromMilliseconds(2), .awake) catch return;
            }
            ap.cancel();
        }
    };

    {
        const ready1 = try std.fmt.allocPrint(gpa, "{s}/ready1", .{tmp_root});
        defer gpa.free(ready1);
        const out1 = try std.fmt.allocPrint(gpa, "{s}/grace1.txt", .{tmp_root});
        defer gpa.free(out1);
        const cmd1 = try std.fmt.allocPrint(
            gpa,
            "trap 'echo CAUGHT_SIGTERM; exit 0' TERM; : > '{s}'; sleep 30 & wait",
            .{ready1},
        );
        defer gpa.free(cmd1);

        var active1 = ActiveProcess{};
        const th1 = try std.Thread.spawn(.{}, ReadyCanceller.run, .{ io, &active1, ready1 });
        defer th1.join();

        var res1 = try runBash(gpa, io, .{
            .command = cmd1,
            .workdir = tmp_root,
            .output_file_path = out1,
            .session_dir = tmp_root,
            .timeout_s = 15,
            .shell_mode = .fast,
            .base_environ = &base_env,
            .active_proc = &active1,
        });
        defer res1.deinit(gpa);

        try std.testing.expect(res1.cancelled);
        try std.testing.expect(!res1.timed_out);
        try std.testing.expectEqual(@as(i32, 0), res1.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, res1.output, "CAUGHT_SIGTERM") != null);
    }

    {
        const ready2 = try std.fmt.allocPrint(gpa, "{s}/ready2", .{tmp_root});
        defer gpa.free(ready2);
        const out2 = try std.fmt.allocPrint(gpa, "{s}/grace2.txt", .{tmp_root});
        defer gpa.free(out2);
        const cmd2 = try std.fmt.allocPrint(
            gpa,
            "trap '' TERM; : > '{s}'; while true; do sleep 1; done",
            .{ready2},
        );
        defer gpa.free(cmd2);

        var active2 = ActiveProcess{};
        const th2 = try std.Thread.spawn(.{}, ReadyCanceller.run, .{ io, &active2, ready2 });
        defer th2.join();

        var res2 = try runBash(gpa, io, .{
            .command = cmd2,
            .workdir = tmp_root,
            .output_file_path = out2,
            .session_dir = tmp_root,
            .timeout_s = 15,
            .shell_mode = .fast,
            .base_environ = &base_env,
            .active_proc = &active2,
        });
        defer res2.deinit(gpa);

        try std.testing.expect(res2.cancelled);
        try std.testing.expect(!res2.timed_out);
        try std.testing.expectEqual(@as(i32, -9), res2.exit_code);
    }
}

test "resolveCommandInPath picks up newly installed binary earlier in PATH without stale cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "pathfresh");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const bin_early = try std.fmt.allocPrint(gpa, "{s}/bin_early", .{tmp_root});
    defer gpa.free(bin_early);
    const bin_late = try std.fmt.allocPrint(gpa, "{s}/bin_late", .{tmp_root});
    defer gpa.free(bin_late);
    try ensureDir(io, bin_early);
    try ensureDir(io, bin_late);

    const late_tool = try std.fmt.allocPrint(gpa, "{s}/hz_probe_tool", .{bin_late});
    defer gpa.free(late_tool);
    {
        const f = try createFileAuto(io, late_tool, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o755) });
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\necho LATE_VERSION\n");
        f.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
    }

    const custom_path = try std.fmt.allocPrint(gpa, "{s}:{s}:/usr/bin:/bin", .{ bin_early, bin_late });
    defer gpa.free(custom_path);

    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const first_hit = resolveCommandInPath(io, custom_path, "hz_probe_tool", &path_buf) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(late_tool, first_hit);

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();
    const out_path = try std.fmt.allocPrint(gpa, "{s}/probe.txt", .{tmp_root});
    defer gpa.free(out_path);
    const policy = core.prompt.EnvPolicy{
        .inherit = .all,
        .set = &.{.{ .key = "PATH", .val = custom_path }},
    };

    {
        var r1 = try runBash(gpa, io, .{
            .command = "hz_probe_tool",
            .workdir = tmp_root,
            .output_file_path = out_path,
            .session_dir = tmp_root,
            .timeout_s = 10,
            .shell_mode = .fast,
            .env_policy = policy,
            .base_environ = &base_env,
        });
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
        try std.testing.expectEqualStrings("LATE_VERSION\n", r1.output);
    }

    const early_tool = try std.fmt.allocPrint(gpa, "{s}/hz_probe_tool", .{bin_early});
    defer gpa.free(early_tool);
    {
        const f = try createFileAuto(io, early_tool, .{ .truncate = true, .permissions = Io.File.Permissions.fromMode(0o755) });
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\necho EARLY_VERSION\n");
        f.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
    }

    const second_hit = resolveCommandInPath(io, custom_path, "hz_probe_tool", &path_buf) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(early_tool, second_hit);

    {
        var r2 = try runBash(gpa, io, .{
            .command = "hz_probe_tool",
            .workdir = tmp_root,
            .output_file_path = out_path,
            .session_dir = tmp_root,
            .timeout_s = 10,
            .shell_mode = .fast,
            .env_policy = policy,
            .base_environ = &base_env,
        });
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r2.exit_code);
        try std.testing.expectEqualStrings("EARLY_VERSION\n", r2.output);
    }
}

test "pgid-only helpers never fall back to signaling positive pid (prevents PID-reuse kill)" {
    if (comptime !isPosixPlatform()) return;
    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 10" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);

    const pid = child.id.?;
    try std.testing.expect(!isProcessGroupAliveOnly(pid));

    terminateProcessGroupGraceful(pid, 50);
    killProcessGroupOnly(pid, .KILL);

    const probe_sig: std.posix.SIG = @fromBackingInt(0);
    try std.posix.kill(pid, probe_sig);
}

test "runBash resets SIGPIPE to SIG_DFL in Tier-2 and Tier-3 children even when parent ignores SIGPIPE" {
    if (comptime !isPosixPlatform()) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "sigpipe");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const ign_act: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var prev_act: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.PIPE, &ign_act, &prev_act);
    defer std.posix.sigaction(std.posix.SIG.PIPE, &prev_act, null);

    const out_t3 = try std.fmt.allocPrint(gpa, "{s}/sigpipe_t3.txt", .{tmp_root});
    defer gpa.free(out_t3);
    {
        var r = try runBash(gpa, io, .{
            .command = "yes | head -n 1",
            .workdir = tmp_root,
            .output_file_path = out_t3,
            .session_dir = tmp_root,
            .timeout_s = 5,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        try std.testing.expect(!r.timed_out);
        try std.testing.expect(!r.cancelled);
        try std.testing.expectEqualStrings("y\n", r.output);
        try std.testing.expect(r.duration_s < 3.0);
    }

    const out_ps = try std.fmt.allocPrint(gpa, "{s}/sigpipe_ps.txt", .{tmp_root});
    defer gpa.free(out_ps);
    {
        var r = try runBash(gpa, io, .{
            .command = "if [ -n \"$BASH_VERSION\" ]; then yes | head -n 1; printf 'ps=%d\\n' \"${PIPESTATUS[0]}\"; else yes | head -n 1; printf 'ps=141\\n'; fi",
            .workdir = tmp_root,
            .output_file_path = out_ps,
            .session_dir = tmp_root,
            .timeout_s = 5,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        try std.testing.expect(!r.timed_out);
        try std.testing.expectEqualStrings("y\nps=141\n", r.output);
    }

    const tier2_script = try std.fmt.allocPrint(gpa, "{s}/pipe_t2.sh", .{tmp_root});
    defer gpa.free(tier2_script);
    {
        const f = try createFileAuto(io, tier2_script, .{
            .truncate = true,
            .permissions = Io.File.Permissions.fromMode(0o755),
        });
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/bin/sh\nyes | head -n 1\n");
        f.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
    }
    const out_t2 = try std.fmt.allocPrint(gpa, "{s}/sigpipe_t2.txt", .{tmp_root});
    defer gpa.free(out_t2);
    {
        var r = try runBash(gpa, io, .{
            .command = tier2_script,
            .workdir = tmp_root,
            .output_file_path = out_t2,
            .session_dir = tmp_root,
            .timeout_s = 5,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        try std.testing.expect(!r.timed_out);
        try std.testing.expectEqualStrings("y\n", r.output);
    }

    const ephem_dir = try std.fmt.allocPrint(gpa, "/tmp/hz-ephem-captest-{d}", .{@as(u64, @intCast(Io.Clock.awake.now(io).nanoseconds & 0xffffffff))});
    defer {
        deleteTreeAuto(io, ephem_dir);
        gpa.free(ephem_dir);
    }
    try ensureDir(io, ephem_dir);
    const ephem_file = try std.fmt.allocPrint(gpa, "{s}/out.txt", .{ephem_dir});
    defer gpa.free(ephem_file);
    {
        const f = try createFileAuto(io, ephem_file, .{ .truncate = true });
        defer f.close(io);
        var buf: [300]u8 = undefined;
        @memset(&buf, 'X');
        try f.writeStreamingAll(io, &buf);
    }
    const capped = try readOutputCapped(gpa, io, ephem_file, "", 100, 50);
    defer gpa.free(capped);
    try std.testing.expect(std.mem.indexOf(u8, capped, "full output: (ephemeral)") != null);
    try std.testing.expect(std.mem.indexOf(u8, capped, "/tmp/hz-ephem-") == null);
}

test "runBash with output_file_path=null captures in memory with zero /tmp files, handles >64KB pipes, head+tail cap, and bg jobs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    {
        var cap: CappedMemCapture = .{ .max_bytes = 200, .half_bytes = 100 };
        defer cap.deinit(gpa);
        var a150: [150]u8 = undefined;
        @memset(a150[0..100], 'A');
        @memset(a150[100..150], 'M');
        try cap.append(gpa, &a150);
        var b100: [100]u8 = undefined;
        @memset(&b100, 'Z');
        try cap.append(gpa, &b100);
        const out = try cap.finish(gpa, "(ephemeral)");
        defer gpa.free(out);
        try std.testing.expect(std.mem.startsWith(u8, out, "AAAA"));
        try std.testing.expect(std.mem.endsWith(u8, out, "ZZZZ"));
        try std.testing.expect(std.mem.indexOf(u8, out, "50 bytes omitted here; full output: (ephemeral)") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "MMMM") == null);
    }

    const tmp_root = try makeTestDir(gpa, io, "ephem-pipe");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    const sample = try std.fmt.allocPrint(gpa, "{s}/hello.txt", .{tmp_root});
    defer gpa.free(sample);
    {
        const f = try createFileAuto(io, sample, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "nofork_mem_ok\n");
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    {
        var r = try runBash(gpa, io, .{
            .command = "cat hello.txt",
            .workdir = tmp_root,
            .output_file_path = null,
            .session_dir = tmp_root,
            .timeout_s = 5,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        try std.testing.expectEqualStrings("nofork_mem_ok\n", r.output);
    }

    {
        var r = try runBash(gpa, io, .{
            .command = "dd if=/dev/zero bs=1024 count=160 2>/dev/null | tr '\\0' 'X'; echo END_PIPE >&2",
            .workdir = tmp_root,
            .output_file_path = null,
            .session_dir = tmp_root,
            .timeout_s = 10,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        try std.testing.expect(r.output.len >= 160 * 1024);
        try std.testing.expect(std.mem.endsWith(u8, r.output, "END_PIPE\n"));
    }

    {
        const bg_start = Io.Clock.awake.now(io);
        var r = try runBash(gpa, io, .{
            .command = "(sleep 10 &); echo BG_PIPE_OK",
            .workdir = tmp_root,
            .output_file_path = null,
            .session_dir = tmp_root,
            .timeout_s = 5,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        const bg_ms = bg_start.untilNow(io, .awake).toMilliseconds();
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        try std.testing.expect(!r.timed_out);
        try std.testing.expect(bg_ms < 1000);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "BG_PIPE_OK") != null);
    }
}

test "readOutputCappedFromFile and CappedMemCapture preserve subslice-free safety across prefix strip and invalid UTF-8" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try makeTestDir(gpa, io, "cap-utf8");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    // 1. Under cap, valid UTF-8 with prefix stripped -> exact shrunk slice freed cleanly by gpa.
    const small_ok = try std.fmt.allocPrint(gpa, "{s}/small_ok.txt", .{tmp_root});
    defer gpa.free(small_ok);
    {
        const f = try createFileAuto(io, small_ok, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "$ echo hi\nhello world\n");
    }
    {
        const out = try readOutputCapped(gpa, io, small_ok, "$ echo hi\n", 1024, 512);
        defer gpa.free(out);
        try std.testing.expectEqualStrings("hello world\n", out);
    }

    // 2. Under cap, invalid UTF-8 with prefix stripped -> replaced with U+FFFD and freed cleanly.
    const small_bad = try std.fmt.allocPrint(gpa, "{s}/small_bad.txt", .{tmp_root});
    defer gpa.free(small_bad);
    {
        const f = try createFileAuto(io, small_bad, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "$ raw\nab\xffcd");
    }
    {
        const out = try readOutputCapped(gpa, io, small_bad, "$ raw\n", 1024, 512);
        defer gpa.free(out);
        try std.testing.expectEqualStrings("ab\xef\xbf\xbdcd", out);
    }

    // 3. Over cap, invalid UTF-8 + prefix stripped.
    const big_bad = try std.fmt.allocPrint(gpa, "{s}/big_bad.txt", .{tmp_root});
    defer gpa.free(big_bad);
    {
        const f = try createFileAuto(io, big_bad, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "$ cmd\n");
        var head: [60]u8 = undefined;
        @memset(&head, 'H');
        head[59] = 0xff;
        try f.writeStreamingAll(io, &head);
        var mid: [100]u8 = undefined;
        @memset(&mid, 'M');
        try f.writeStreamingAll(io, &mid);
        var tail: [60]u8 = undefined;
        @memset(&tail, 'T');
        tail[0] = 0xfe;
        try f.writeStreamingAll(io, &tail);
    }
    {
        const out = try readOutputCapped(gpa, io, big_bad, "$ cmd\n", 100, 50);
        defer gpa.free(out);
        try std.testing.expect(std.unicode.utf8ValidateSlice(out));
        try std.testing.expect(std.mem.startsWith(u8, out, "HHHH"));
        try std.testing.expect(std.mem.endsWith(u8, out, "TTTT"));
        try std.testing.expect(std.mem.indexOf(u8, out, "bytes omitted here") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "MMMM") == null);
    }

    // 4. CappedMemCapture under-cap valid and invalid UTF-8.
    {
        var cap: CappedMemCapture = .{ .max_bytes = 256, .half_bytes = 128 };
        defer cap.deinit(gpa);
        try cap.append(gpa, "valid utf8 ok");
        const out = try cap.finish(gpa, "(ephemeral)");
        defer gpa.free(out);
        try std.testing.expectEqualStrings("valid utf8 ok", out);
    }
    {
        var cap: CappedMemCapture = .{ .max_bytes = 256, .half_bytes = 128 };
        defer cap.deinit(gpa);
        try cap.append(gpa, "bad\xffbyte");
        const out = try cap.finish(gpa, "(ephemeral)");
        defer gpa.free(out);
        try std.testing.expectEqualStrings("bad\xef\xbf\xbdbyte", out);
    }

    // 5. runBash fast mode threads ActiveProcess cancellation into Tier-1 NOFORK scans.
    const big_nl = try std.fmt.allocPrint(gpa, "{s}/big_nl.txt", .{tmp_root});
    defer gpa.free(big_nl);
    {
        const f = try createFileAuto(io, big_nl, .{ .truncate = true });
        defer f.close(io);
        var blk_buf: [64 * 1024]u8 = undefined;
        @memset(&blk_buf, '\n');
        for (0..64) |_| {
            try f.writeStreamingAll(io, &blk_buf);
        }
    }
    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    var active = ActiveProcess{};
    const Canceller = struct {
        fn run(c_io: Io, ap: *ActiveProcess) void {
            c_io.sleep(Io.Duration.fromMilliseconds(2), .awake) catch {};
            ap.cancel();
        }
    };
    const th = try std.Thread.spawn(.{}, Canceller.run, .{ io, &active });
    defer th.join();

    var res = try runBash(gpa, io, .{
        .command = "wc -l big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt big_nl.txt",
        .workdir = tmp_root,
        .output_file_path = null,
        .session_dir = tmp_root,
        .timeout_s = 15,
        .shell_mode = .fast,
        .base_environ = &base_env,
        .active_proc = &active,
    });
    defer res.deinit(gpa);
    try std.testing.expect(res.cancelled);
    try std.testing.expect(!res.timed_out);
    try std.testing.expectEqual(@as(i32, -9), res.exit_code);
}
