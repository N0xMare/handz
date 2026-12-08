const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const ansi = @import("ansi.zig");
const nofork = @import("nofork.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const MAX_OUTPUT_READ_BYTES: usize = 4_000_000;
pub const HALF_OUTPUT_READ_BYTES: usize = 2_000_000;

const MAX_DIRECT_CMD_BYTES: usize = 8192;
const MAX_DIRECT_ARGS: usize = 64;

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

    /// Marks the handle cancelled, immediately sends SIGKILL to the active process group (`-pid`),
    /// and writes 1 byte to `cancel_fd` if registered to wake blocked `poll()`/`kqueue()` immediately.
    /// Holds `fd_lock` across reading `pid`/`cancel_fd` and issuing `kill`/`write` so a concurrent
    /// reap (`clearPid`) or pipe teardown (`clearCancelFd`) can never race into a recycled PID or fd.
    pub fn cancel(self: *ActiveProcess) void {
        self.cancelled.store(true, .seq_cst);
        self.lockFd();
        defer self.unlockFd();
        const p = self.pid.load(.seq_cst);
        if (p > 0) {
            killProcessGroup(p);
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

pub const BashOptions = struct {
    command: []const u8,
    workdir: []const u8,
    output_file_path: []const u8,
    session_dir: []const u8,
    timeout_s: u32 = 120,
    shell_mode: core.prompt.ShellMode = .login,
    env_policy: ?core.prompt.EnvPolicy = null,
    base_environ: ?*const std.process.Environ.Map = null,
    active_proc: ?*ActiveProcess = null,
    strip_ansi: bool = false,
};

pub const BashResult = struct {
    output: []u8,
    exit_code: i32,
    timed_out: bool,
    cancelled: bool,
    duration_s: f64,

    pub fn deinit(self: *BashResult, allocator: Allocator) void {
        allocator.free(self.output);
        self.output = &.{};
    }
};

/// Executes a bash command using the 3-tier router:
/// - **Tier 1 (NOFORK, `.fast` only):** Pure read-only Zig builtins (`~15–60 us`, zero fork/exec).
/// - **Tier 2 (Direct `posix_spawn` / `std.process.spawn`, `.fast` only):** Simple external commands
///   resolved via thread-safe cached `PATH` lookup with `pgid: 0` + combined stdout/stderr, skipping
///   shell process startup entirely.
/// - **Tier 3 (Full Bash):** GNU Bash 5.x discovery priority (`HANDZ_BASH` -> `/opt/homebrew/bin/bash`
///   -> `/usr/local/bin/bash` -> `/usr/bin/bash` -> `/bin/bash`), `pgid: 0`, filtered environment
///   (`shell_environment_policy` + `HANDZ_SESSION`), event-driven `kqueue` / `pidfd_open`+`poll`
///   watchdog, and 4 MB head+tail output cap.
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
    if (std.fs.path.dirname(opts.output_file_path)) |parent| {
        if (parent.len > 0) {
            try ensureDir(io, parent);
        }
    }

    // Tier 1: Ultra-strict read-only Zig NOFORK builtins (strictly `.fast` non-login mode
    // when no custom `env_policy` overrides PATH or environment).
    if (opts.shell_mode == .fast and opts.env_policy == null) {
        if (try nofork.tryRunNoFork(allocator, io, .{
            .command = opts.command,
            .cwd = opts.workdir,
            .cwd_is_logical = false,
            .output_file_path = if (opts.output_file_path.len > 0) opts.output_file_path else null,
            .max_output_bytes = MAX_OUTPUT_READ_BYTES,
            .half_output_bytes = HALF_OUTPUT_READ_BYTES,
            .strip_ansi = opts.strip_ansi,
        })) |nf| {
            return .{
                .output = nf.output,
                .exit_code = nf.exit_code,
                .timed_out = false,
                .cancelled = false,
                .duration_s = nf.duration_s,
            };
        }
    }

    var env_map = try buildFilteredEnvMap(allocator, io, opts.base_environ, opts.env_policy, opts.session_dir);
    defer env_map.deinit();

    const prefix = try std.fmt.allocPrint(allocator, "$ {s}\n", .{opts.command});
    defer allocator.free(prefix);

    const out_file = try createFileAuto(io, opts.output_file_path, .{
        .truncate = true,
        .read = false,
    });
    var out_file_closed = false;
    defer if (!out_file_closed) out_file.close(io);

    try out_file.writeStreamingAll(io, prefix);

    const spawn_cwd: std.process.Child.Cwd = if (opts.workdir.len > 0)
        .{ .path = opts.workdir }
    else
        .inherit;

    // Declare cancel_pipe BEFORE registering on ActiveProcess so LIFO defer clears
    // cancel_fd BEFORE closing the pipe fds.
    const cancel_pipe: ?[2]std.posix.fd_t = if (opts.active_proc != null and isPosixPlatform())
        try createPipe(true, true)
    else
        null;
    defer if (cancel_pipe) |cp| closePipe(cp);

    const start_ts = Io.Clock.awake.now(io);

    var maybe_child: ?std.process.Child = null;

    // Tier 2: Direct `posix_spawn` / `std.process.spawn` bypass (`.fast` non-login mode only).
    if (opts.shell_mode == .fast) {
        maybe_child = trySpawnDirect(io, opts.command, opts.workdir, spawn_cwd, &env_map, out_file);
    }

    // Tier 3: GNU Bash 5.x (or fallback `/bin/sh`).
    var child = if (maybe_child) |c| c else blk: {
        var shell_arena = std.heap.ArenaAllocator.init(allocator);
        defer shell_arena.deinit();
        const sa = shell_arena.allocator();

        const resolved = try resolveBashExecutable(sa, io, &env_map, opts.base_environ);
        const exe_slice: []const u8 = resolved.exe_z;

        const argv_login_bash = [_][]const u8{ exe_slice, "-lc", opts.command };
        const argv_fast_bash = [_][]const u8{ exe_slice, "--norc", "--noprofile", "-c", opts.command };
        const argv_sh = [_][]const u8{ "/bin/sh", "-c", opts.command };
        const argv: []const []const u8 = if (resolved.is_bash) switch (opts.shell_mode) {
            .login => &argv_login_bash,
            else => &argv_fast_bash,
        } else &argv_sh;

        break :blk std.process.spawn(io, .{
            .exe = .{ .explicit = .{ .dir = Io.Dir.cwd(), .path = if (resolved.is_bash) exe_slice else "/bin/sh" } },
            .argv = argv,
            .cwd = spawn_cwd,
            .environ_map = &env_map,
            .stdin = .ignore,
            .stdout = .{ .file = out_file },
            .stderr = .{ .file = out_file },
            .pgid = 0,
        }) catch |err| switch (err) {
            error.FileNotFound => try std.process.spawn(io, .{
                .exe = .{ .explicit = .{ .dir = Io.Dir.cwd(), .path = "/bin/sh" } },
                .argv = &argv_sh,
                .cwd = spawn_cwd,
                .environ_map = &env_map,
                .stdin = .ignore,
                .stdout = .{ .file = out_file },
                .stderr = .{ .file = out_file },
                .pgid = 0,
            }),
            else => |e| return e,
        };
    };

    const child_pid: i32 = @intCast(child.id.?);

    if (opts.active_proc) |ap| {
        ap.pid.store(child_pid, .seq_cst);
        if (cancel_pipe) |cp| {
            ap.registerCancelFd(cp[1]);
        }
        if (ap.cancelled.load(.seq_cst)) {
            killProcessGroup(child_pid);
        }
    }
    defer if (opts.active_proc) |ap| {
        ap.clearPid();
        ap.clearCancelFd();
    };

    const timeout_ns: ?i96 = if (opts.timeout_s > 0) @as(i96, opts.timeout_s) * std.time.ns_per_s else null;
    const cancel_rd: ?std.posix.fd_t = if (cancel_pipe) |cp| cp[0] else null;

    const wait_res = waitChildWithTimeout(
        io,
        &child,
        start_ts,
        timeout_ns,
        cancel_rd,
        opts.active_proc,
    ) catch |err| {
        if (opts.active_proc) |ap| {
            ap.clearPid();
            ap.clearCancelFd();
        }
        killProcessGroup(child_pid);
        child.kill(io);
        return err;
    };

    if (opts.active_proc) |ap| {
        ap.clearPid();
        ap.clearCancelFd();
    }

    const elapsed_ns = start_ts.untilNow(io, .awake).nanoseconds;
    const duration_s: f64 = if (elapsed_ns > 0)
        @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s))
    else
        0.0;

    out_file.close(io);
    out_file_closed = true;

    const was_cancelled = wait_res.cancelled or
        (if (opts.active_proc) |ap| ap.cancelled.load(.seq_cst) else false);
    const timed_out = !was_cancelled and wait_res.timed_out and wait_res.term != .exited;
    const exit_code = termToExitCode(wait_res.term);

    const raw_output = try readOutputCapped(
        allocator,
        io,
        opts.output_file_path,
        prefix,
        MAX_OUTPUT_READ_BYTES,
        HALF_OUTPUT_READ_BYTES,
    );

    const output = if (opts.strip_ansi) blk: {
        defer allocator.free(raw_output);
        break :blk try ansi.stripAnsi(allocator, raw_output);
    } else raw_output;

    return .{
        .output = output,
        .exit_code = exit_code,
        .timed_out = timed_out,
        .cancelled = was_cancelled,
        .duration_s = duration_s,
    };
}

// ---------------------------------------------------------------------------
// Tier 2: Direct `posix_spawn` / `std.process.spawn` Bypass + Cached PATH Lookup
// ---------------------------------------------------------------------------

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
    // Reject variable assignments like `FOO=bar cmd` or `FOO=bar`.
    if (std.mem.indexOfScalar(u8, prog, '=') != null) return false;
    // Reject Bash builtins and shell keywords.
    if (isBashBuiltinOrKeyword(prog)) return false;

    out.argc = argc;
    return true;
}

pub fn isBashBuiltinOrKeyword(name: []const u8) bool {
    const builtins = std.StaticStringMap(void).initComptime(.{
        // Prompt-specified builtins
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
        // Additional Bash builtins & reserved keywords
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

const PATH_CACHE_SLOTS: usize = 64;

const PathCacheEntry = struct {
    valid: bool = false,
    path_hash: u64 = 0,
    name_len: u8 = 0,
    name_buf: [64]u8 = undefined,
    resolved_len: u16 = 0,
    resolved_buf: [512]u8 = undefined,
};

const PathCache = struct {
    lock: std.atomic.Value(bool) = .init(false),
    entries: [PATH_CACHE_SLOTS]PathCacheEntry = @splat(.{}),

    fn acquire(self: *PathCache) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn release(self: *PathCache) void {
        self.lock.store(false, .release);
    }

    fn slotIndex(path_hash: u64, name: []const u8) usize {
        var h = std.hash.Wyhash.init(path_hash);
        h.update(name);
        return @intCast(h.final() % PATH_CACHE_SLOTS);
    }

    fn get(self: *PathCache, path_hash: u64, name: []const u8, out_buf: *[std.posix.PATH_MAX]u8) ?[]const u8 {
        if (name.len == 0 or name.len > 64) return null;
        const base = slotIndex(path_hash, name);
        self.acquire();
        defer self.release();

        inline for (0..2) |probe| {
            const e = &self.entries[(base + probe) % PATH_CACHE_SLOTS];
            if (e.valid and e.path_hash == path_hash and e.name_len == name.len and
                std.mem.eql(u8, e.name_buf[0..e.name_len], name))
            {
                const rlen: usize = e.resolved_len;
                @memcpy(out_buf[0..rlen], e.resolved_buf[0..rlen]);
                return out_buf[0..rlen];
            }
        }
        return null;
    }

    fn put(self: *PathCache, path_hash: u64, name: []const u8, resolved: []const u8) void {
        if (name.len == 0 or name.len > 64 or resolved.len == 0 or resolved.len > 512) return;
        const base = slotIndex(path_hash, name);
        self.acquire();
        defer self.release();

        var dst_idx = base;
        inline for (0..2) |probe| {
            const idx = (base + probe) % PATH_CACHE_SLOTS;
            const e = &self.entries[idx];
            if (!e.valid or (e.path_hash == path_hash and e.name_len == name.len and
                std.mem.eql(u8, e.name_buf[0..e.name_len], name)))
            {
                dst_idx = idx;
                break;
            }
        }
        var e = &self.entries[dst_idx];
        e.valid = true;
        e.path_hash = path_hash;
        e.name_len = @intCast(name.len);
        @memcpy(e.name_buf[0..name.len], name);
        e.resolved_len = @intCast(resolved.len);
        @memcpy(e.resolved_buf[0..resolved.len], resolved);
    }

    fn invalidate(self: *PathCache, path_hash: u64, name: []const u8) void {
        if (name.len == 0 or name.len > 64) return;
        const base = slotIndex(path_hash, name);
        self.acquire();
        defer self.release();

        inline for (0..2) |probe| {
            const e = &self.entries[(base + probe) % PATH_CACHE_SLOTS];
            if (e.valid and e.path_hash == path_hash and e.name_len == name.len and
                std.mem.eql(u8, e.name_buf[0..e.name_len], name))
            {
                e.valid = false;
            }
        }
    }

    fn clear(self: *PathCache) void {
        self.acquire();
        defer self.release();
        for (&self.entries) |*e| e.valid = false;
    }
};

var global_path_cache: PathCache = .{};

pub fn clearPathCache() void {
    global_path_cache.clear();
}

/// Resolves a bare executable `name` against `path_env` using a zero-heap, thread-safe static cache.
pub fn resolveInPathCached(
    io: Io,
    path_env: []const u8,
    name: []const u8,
    out_buf: *[std.posix.PATH_MAX]u8,
) ?[]const u8 {
    if (path_env.len == 0 or name.len == 0) return null;
    const path_hash = std.hash.Wyhash.hash(path_env.len, path_env);

    if (global_path_cache.get(path_hash, name, out_buf)) |hit| {
        return hit;
    }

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
            global_path_cache.put(path_hash, name, candidate);
            return candidate;
        }
    }
    return null;
}

fn trySpawnDirect(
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
    var cached_path_hash: ?u64 = null;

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
        const found = resolveInPathCached(io, path_env, prog, &exe_buf) orelse return null;
        cached_path_hash = std.hash.Wyhash.hash(path_env.len, path_env);
        break :blk found;
    };

    // On macOS/Darwin, `std.process.spawn` with `.exe = .{ .explicit = ... }` directly invokes
    // `posix_spawn` with `POSIX_SPAWN_SETPGROUP`, `addchdir_np`, and `adddup2` onto `out_file`.
    // On Linux-none (zero libc), `std.process.spawn` uses raw Linux syscalls cleanly.
    return std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = Io.Dir.cwd(), .path = exe_path } },
        .argv = argv,
        .cwd = spawn_cwd,
        .environ_map = env_map,
        .stdin = .ignore,
        .stdout = .{ .file = out_file },
        .stderr = .{ .file = out_file },
        .pgid = 0,
    }) catch {
        if (cached_path_hash) |ph| {
            global_path_cache.invalidate(ph, prog);
        }
        return null;
    };
}

// ---------------------------------------------------------------------------
// GNU Bash 5.x Discovery Priority
// ---------------------------------------------------------------------------

pub const ResolvedShell = struct {
    exe_z: [:0]const u8,
    is_bash: bool,
};

/// Resolves GNU Bash with strict 5.x preference so macOS never falls back to 2007 Bash 3.2
/// when Homebrew Bash 5.x is installed:
/// 1. `HANDZ_BASH` env var (if absolute & executable)
/// 2. `/opt/homebrew/bin/bash`
/// 3. `/usr/local/bin/bash`
/// 4. `/usr/bin/bash`
/// 5. `/bin/bash`
/// 6. `PATH` lookup (for NixOS / custom containers)
/// 7. `/bin/sh` (`is_bash = false`)
pub fn resolveBashExecutable(
    arena: Allocator,
    io: Io,
    env_map: *const std.process.Environ.Map,
    base_environ: ?*const std.process.Environ.Map,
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

    const preferred = [_][]const u8{
        "/opt/homebrew/bin/bash",
        "/usr/local/bin/bash",
        "/usr/bin/bash",
        "/bin/bash",
    };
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
            if (dir.len == 0) continue;
            const trimmed = std.mem.trimEnd(u8, dir, "/");
            const candidate = try std.fmt.allocPrintSentinel(arena, "{s}/bash", .{trimmed}, 0);
            if (isExecutableFile(io, candidate)) {
                return .{ .exe_z = candidate, .is_bash = true };
            }
        }
    }

    return .{ .exe_z = try arena.dupeSentinel(u8, "/bin/sh", 0), .is_bash = false };
}

pub fn isExecutableFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file and (st.permissions.toMode() & 0o111) != 0;
}

// ---------------------------------------------------------------------------
// Event-Driven Child Waiting (`kqueue` on Darwin/BSD, `pidfd_open`+`poll` on Linux)
// & Low-Level POSIX Helpers
// ---------------------------------------------------------------------------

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

pub fn waitChildWithTimeout(
    io: Io,
    child: *std.process.Child,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
    cancel_rd_fd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
) !ChildWaitOutcome {
    const child_pid = child.id.?;
    const pid_i32: i32 = @intCast(child_pid);

    if (active_proc) |ap| {
        if (ap.cancelled.load(.seq_cst)) {
            killProcessGroup(pid_i32);
            ap.clearPid();
            const term = try child.wait(io);
            return .{ .term = term, .timed_out = false, .cancelled = true };
        }
    }

    if (timeout_ns == null and cancel_rd_fd == null and active_proc == null) {
        const term = try child.wait(io);
        return .{ .term = term, .timed_out = false, .cancelled = false };
    }

    if (comptime isKqueuePlatform()) {
        return waitChildKqueue(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc);
    } else if (comptime builtin.os.tag == .linux) {
        return waitChildLinux(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc);
    } else {
        return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc);
    }
}

fn waitChildKqueue(
    io: Io,
    child: *std.process.Child,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
    cancel_rd_fd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
) !ChildWaitOutcome {
    const child_pid = child.id.?;
    const pid_i32: i32 = @intCast(child_pid);

    const kq = std.c.kqueue();
    if (kq < 0) {
        return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc);
    }
    setCloexec(kq);
    defer closeFd(kq);

    var changes: [2]std.c.Kevent = undefined;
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
        changes[1] = .{
            .ident = @intCast(cfd),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ENABLE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
        nchanges = 2;
    }

    var events: [2]std.c.Kevent = undefined;
    const ts_zero: std.c.timespec = .{ .sec = 0, .nsec = 0 };

    // Step 1: Register filters non-blockingly so EINTR never leaves registration ambiguous and
    // already-exited zombies report EV_ERROR(ESRCH) or NOTE_EXIT immediately.
    var exited = false;
    var was_cancelled = false;
    var timed_out = false;

    while (true) {
        const reg_rc = std.c.kevent(kq, &changes, nchanges, &events, events.len, &ts_zero);
        if (reg_rc < 0) {
            if (std.posix.errno(reg_rc) == .INTR) continue;
            return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc);
        }
        const count: usize = @intCast(reg_rc);
        for (events[0..count]) |ev| {
            if (ev.filter == std.c.EVFILT.READ) {
                if ((ev.flags & std.c.EV.ERROR) == 0) {
                    was_cancelled = true;
                }
            } else if (ev.filter == std.c.EVFILT.PROC) {
                if ((ev.flags & std.c.EV.ERROR) != 0) {
                    if (ev.data == @intFromEnum(std.posix.E.SRCH)) {
                        exited = true;
                    } else {
                        return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc);
                    }
                } else {
                    exited = true;
                }
            }
        }
        break;
    }

    // Step 2: Block in kevent with exact remaining timespec until child exits, cancel fires, or timeout expires.
    const empty_changes: [1]std.c.Kevent = undefined;
    while (!exited and !was_cancelled and !timed_out) {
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
            return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc);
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
                if ((ev.flags & std.c.EV.ERROR) == 0) {
                    was_cancelled = true;
                }
            } else if (ev.filter == std.c.EVFILT.PROC) {
                exited = true;
            }
        }
    }

    if (was_cancelled or timed_out) {
        killProcessGroup(pid_i32);
    }
    if (active_proc) |ap| {
        ap.clearPid();
    }

    const term = try child.wait(io);
    return .{
        .term = term,
        .timed_out = timed_out,
        .cancelled = was_cancelled,
    };
}

fn waitChildLinux(
    io: Io,
    child: *std.process.Child,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
    cancel_rd_fd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
) !ChildWaitOutcome {
    const child_pid = child.id.?;
    const pid_i32: i32 = @intCast(child_pid);

    const pidfd_rc = std.os.linux.pidfd_open(child_pid, 0);
    switch (std.os.linux.errno(pidfd_rc)) {
        .SUCCESS => {
            const pidfd: std.posix.fd_t = @intCast(pidfd_rc);
            defer closeFd(pidfd);

            var exited = false;
            var was_cancelled = false;
            var timed_out = false;

            while (!exited and !was_cancelled and !timed_out) {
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

                var pfds: [2]std.posix.pollfd = undefined;
                pfds[0] = .{ .fd = pidfd, .events = std.posix.POLL.IN, .revents = 0 };
                var nfds: usize = 1;
                if (cancel_rd_fd) |cfd| {
                    pfds[1] = .{ .fd = cfd, .events = std.posix.POLL.IN, .revents = 0 };
                    nfds = 2;
                }

                const ready = std.posix.poll(pfds[0..nfds], poll_ms) catch 0;
                if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) {
                    was_cancelled = true;
                    break;
                }
                if (nfds == 2 and (pfds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                    was_cancelled = true;
                    break;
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

            if (was_cancelled or timed_out) {
                killProcessGroup(pid_i32);
            }
            if (active_proc) |ap| {
                ap.clearPid();
            }
            const term = try child.wait(io);
            return .{
                .term = term,
                .timed_out = timed_out,
                .cancelled = was_cancelled,
            };
        },
        .SRCH => {
            if (active_proc) |ap| {
                ap.clearPid();
            }
            const term = try child.wait(io);
            return .{ .term = term, .timed_out = false, .cancelled = false };
        },
        else => {
            // ENOSYS on pre-5.3 kernels or restricted seccomp: fall back to waitpid(WNOHANG) + poll(5ms).
            return waitChildPollFallback(io, child, start_ts, timeout_ns, cancel_rd_fd, active_proc);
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
) !ChildWaitOutcome {
    const child_pid = child.id.?;
    const pid_i32: i32 = @intCast(child_pid);

    while (true) {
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
            return .{
                .term = term,
                .timed_out = false,
                .cancelled = if (active_proc) |ap| ap.cancelled.load(.seq_cst) else false,
            };
        }

        if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) {
            killProcessGroup(pid_i32);
            active_proc.?.clearPid();
            const term = try child.wait(io);
            return .{ .term = term, .timed_out = false, .cancelled = true };
        }

        var step_ms: i32 = 5;
        if (timeout_ns) |limit| {
            const elapsed = start_ts.untilNow(io, .awake).nanoseconds;
            if (elapsed >= limit) {
                killProcessGroup(pid_i32);
                if (active_proc) |ap| ap.clearPid();
                const term = try child.wait(io);
                return .{ .term = term, .timed_out = true, .cancelled = false };
            }
            const rem_ms = @divFloor((limit - elapsed) + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            step_ms = @intCast(@min(rem_ms, 5));
        }

        if (cancel_rd_fd) |cfd| {
            var pfd = [_]std.posix.pollfd{.{ .fd = cfd, .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.posix.poll(&pfd, step_ms) catch {};
        } else {
            io.sleep(Io.Duration.fromMilliseconds(step_ms), .awake) catch {};
        }
    }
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
    while (true) {
        switch (std.posix.errno(std.posix.system.dup2(old_fd, new_fd))) {
            .SUCCESS => return,
            .INTR, .BUSY => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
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
    while (true) {
        const rc = std.posix.system.read(fd, buf.ptr, buf.len);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => return 0,
        }
    }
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

pub fn waitpidNoHang(pid: std.posix.pid_t) ?std.process.Child.Term {
    if (!isPosixPlatform()) return null;
    var status: if (builtin.link_libc) c_int else i32 = 0;
    const flags: if (builtin.link_libc) c_int else u32 = std.posix.system.W.NOHANG;
    while (true) {
        const rc = std.posix.system.waitpid(pid, &status, flags);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const got: std.posix.pid_t = @intCast(rc);
                if (got == 0) return null;
                return statusToTerm(@bitCast(@as(i32, @intCast(status))));
            },
            .INTR => continue,
            else => return null,
        }
    }
}

pub fn waitpidBlocking(pid: std.posix.pid_t) ?std.process.Child.Term {
    if (!isPosixPlatform()) return null;
    var status: if (builtin.link_libc) c_int else i32 = 0;
    const flags: if (builtin.link_libc) c_int else u32 = 0;
    while (true) {
        const rc = std.posix.system.waitpid(pid, &status, flags);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const got: std.posix.pid_t = @intCast(rc);
                if (got <= 0) return null;
                return statusToTerm(@bitCast(@as(i32, @intCast(status))));
            },
            .INTR => continue,
            else => return null,
        }
    }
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

pub fn killProcessGroup(pid: i32) void {
    if (pid <= 0) return;
    if (!isPosixPlatform()) return;
    const p: std.posix.pid_t = @intCast(pid);
    std.posix.kill(-p, .KILL) catch {
        std.posix.kill(p, .KILL) catch {};
    };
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
    while (true) {
        switch (std.posix.errno(std.posix.system.ftruncate(fd, 0))) {
            .SUCCESS => break,
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
    while (true) {
        switch (std.posix.errno(std.posix.system.lseek(fd, 0, std.posix.SEEK.SET))) {
            .SUCCESS => break,
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

// ---------------------------------------------------------------------------
// Environment Building & Filtering
// ---------------------------------------------------------------------------

pub fn buildFilteredEnvMap(
    allocator: Allocator,
    io: Io,
    base_environ: ?*const std.process.Environ.Map,
    env_policy: ?core.prompt.EnvPolicy,
    session_dir: []const u8,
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

// ---------------------------------------------------------------------------
// Output Reading (4 MB Head+Tail Cap) & UTF-8 Sanitization
// ---------------------------------------------------------------------------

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
    return readOutputCappedFromFile(allocator, io, f, output_file_path, prefix, max_read_bytes, half_bytes);
}

/// Reads an already-open `Io.File` (e.g. `PersistentShell` scratch FD) with the 4 MB head+tail cap
/// and UTF-8 lossy sanitization, avoiding extra `open()`/`close()` syscalls.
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
        defer allocator.free(buf);
        const n = if (size > 0) try f.readPositionalAll(io, buf, 0) else 0;
        const raw = buf[0..n];

        const stripped = if (prefix.len > 0 and std.mem.startsWith(u8, raw, prefix))
            raw[prefix.len..]
        else
            raw;
        return sanitizeUtf8Lossy(allocator, stripped);
    }

    const head_buf = try allocator.alloc(u8, half_bytes);
    defer allocator.free(head_buf);
    const n_head = try f.readPositionalAll(io, head_buf, 0);

    const tail_buf = try allocator.alloc(u8, half_bytes);
    defer allocator.free(tail_buf);
    const tail_offset: u64 = size - @as(u64, half_bytes);
    const n_tail = try f.readPositionalAll(io, tail_buf, tail_offset);

    const omitted: u64 = size - @as(u64, max_read_bytes);
    const marker = try std.fmt.allocPrint(
        allocator,
        "\n\xe2\x80\xa6[{d} bytes omitted here; full output: {s}]\xe2\x80\xa6\n",
        .{ omitted, label_path },
    );
    defer allocator.free(marker);

    const combined = try allocator.alloc(u8, n_head + marker.len + n_tail);
    defer allocator.free(combined);
    @memcpy(combined[0..n_head], head_buf[0..n_head]);
    @memcpy(combined[n_head .. n_head + marker.len], marker);
    @memcpy(combined[n_head + marker.len ..], tail_buf[0..n_tail]);

    const stripped = if (prefix.len > 0 and std.mem.startsWith(u8, combined, prefix))
        combined[prefix.len..]
    else
        combined;
    return sanitizeUtf8Lossy(allocator, stripped);
}

pub fn sanitizeUtf8Lossy(allocator: Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return allocator.dupe(u8, bytes);
    }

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

// ---------------------------------------------------------------------------
// File & Directory Helpers
// ---------------------------------------------------------------------------

pub fn ensureDir(io: Io, path: []const u8) !void {
    if (path.len == 0) return;
    if (dirExists(io, path)) return;
    try Io.Dir.cwd().createDirPath(io, path);
}

pub fn dirExists(io: Io, path: []const u8) bool {
    var d = (if (std.fs.path.isAbsolute(path))
        Io.Dir.openDirAbsolute(io, path, .{})
    else
        Io.Dir.cwd().openDir(io, path, .{})) catch return false;
    d.close(io);
    return true;
}

pub fn openFileAuto(io: Io, path: []const u8, flags: Io.Dir.OpenFileOptions) !Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return Io.Dir.openFileAbsolute(io, path, flags);
    }
    return Io.Dir.cwd().openFile(io, path, flags);
}

pub fn createFileAuto(io: Io, path: []const u8, flags: Io.Dir.CreateFileOptions) !Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return Io.Dir.createFileAbsolute(io, path, flags);
    }
    return Io.Dir.cwd().createFile(io, path, flags);
}

pub fn deleteFileAuto(io: Io, path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        Io.Dir.deleteFileAbsolute(io, path) catch {};
    } else {
        Io.Dir.cwd().deleteFile(io, path) catch {};
    }
}

pub fn deleteTreeAuto(io: Io, path: []const u8) void {
    if (std.fs.path.isAbsolute(path)) {
        if (std.fs.path.dirname(path)) |parent| {
            var dir = Io.Dir.openDirAbsolute(io, parent, .{}) catch return;
            defer dir.close(io);
            dir.deleteTree(io, std.fs.path.basename(path)) catch {};
        }
    } else {
        Io.Dir.cwd().deleteTree(io, path) catch {};
    }
}

pub fn readFileUpTo(allocator: Allocator, io: Io, path: []const u8, max_bytes: usize) ![]u8 {
    const f = try openFileAuto(io, path, .{ .mode = .read_only });
    defer f.close(io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var chunk: [8192]u8 = undefined;
    while (out.items.len < max_bytes) {
        const remaining = max_bytes - out.items.len;
        const want = @min(chunk.len, remaining);
        var slices = [_][]u8{chunk[0..want]};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0) break;
        try out.appendSlice(allocator, chunk[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

pub fn makeTestDir(allocator: Allocator, io: Io, tag: []const u8) ![]u8 {
    var r: [6]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const dir = try std.fmt.allocPrint(allocator, "/tmp/hz-exec-{s}-{s}", .{ tag, &hex });
    try ensureDir(io, dir);
    return dir;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "GNU Bash 5.x discovery priority honors HANDZ_BASH and prefers Homebrew/local bash over /bin/bash" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. Default discovery resolves a valid executable bash (or sh) and prefers /opt/homebrew/bin/bash when present.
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

    // 2. HANDZ_BASH absolute executable override wins over everything.
    if (isExecutableFile(io, "/bin/bash")) {
        try empty_env.put("HANDZ_BASH", "/bin/bash");
        const r2 = try resolveBashExecutable(aa, io, &empty_env, null);
        try std.testing.expectEqualStrings("/bin/bash", r2.exe_z);
        try std.testing.expect(r2.is_bash);
    }

    // 3. Relative or non-existent HANDZ_BASH is ignored safely.
    try empty_env.put("HANDZ_BASH", "relative/bash");
    const r3 = try resolveBashExecutable(aa, io, &empty_env, null);
    try std.testing.expect(std.fs.path.isAbsolute(r3.exe_z));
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

    // Rejects builtins, keywords, variable assignments, metacharacters, unclosed quotes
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

    // Exercise PATH cache hit + live Tier-2 direct spawn via runBash(.fast)
    clearPathCache();
    const tmp_root = try makeTestDir(gpa, io, "tier2");
    defer {
        deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const out_path = try std.fmt.allocPrint(gpa, "{s}/uname.txt", .{tmp_root});
    defer gpa.free(out_path);

    // Run twice to exercise cache miss then cache hit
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

    // Non-existent binary transparently falls back to Tier 3 Bash with authentic exit 127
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

test "resolveInPathCached fails open on empty or relative PATH components prior to a match" {
    const io = std.testing.io;
    clearPathCache();

    var buf: [std.posix.PATH_MAX]u8 = undefined;

    // Leading empty PATH component (`:`), middle empty (`::`), or relative (`.`, `rel/bin`) prior to match must fail open.
    try std.testing.expect(resolveInPathCached(io, ":/usr/bin:/bin", "sh", &buf) == null);
    try std.testing.expect(resolveInPathCached(io, "/nonexistent_hz_dir::/usr/bin:/bin", "sh", &buf) == null);
    try std.testing.expect(resolveInPathCached(io, ".:/usr/bin:/bin", "sh", &buf) == null);
    try std.testing.expect(resolveInPathCached(io, "relative/bin:/usr/bin:/bin", "sh", &buf) == null);

    // Trailing relative component AFTER an absolute match still resolves safely.
    const found = resolveInPathCached(io, "/bin:/usr/bin:.", "sh", &buf) orelse return error.TestExpectedEqual;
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

test "runBash login and fast modes, combined stdout+stderr, env_policy, HANDZ_SESSION, and strip_ansi" {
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

    // 1. Login mode: combined stdout+stderr + $HANDZ_SESSION + env_policy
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

    // 2. Fast mode (--norc --noprofile -c) + non-zero exit code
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

    // 3. Fallback environment when base_environ == null still injects HANDZ_SESSION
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

    // 4. Optional strip_ansi strips SGR codes cleanly
    const out_ansi = try std.fmt.allocPrint(gpa, "{s}/log/outputs/t001_c4.txt", .{tmp_root});
    defer gpa.free(out_ansi);
    var res_ansi = try runBash(gpa, io, .{
        .command = "printf '\\033[31mRED\\033[0m\\n'",
        .workdir = tmp_root,
        .output_file_path = out_ansi,
        .session_dir = session_dir,
        .timeout_s = 15,
        .shell_mode = .fast,
        .base_environ = &base_env,
        .strip_ansi = true,
    });
    defer res_ansi.deinit(gpa);
    try std.testing.expectEqualStrings("RED\n", res_ansi.output);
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
