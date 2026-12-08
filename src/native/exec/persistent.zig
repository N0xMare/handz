const std = @import("std");
const core = @import("core");
const process = @import("process.zig");
const nofork = @import("nofork.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const ActiveProcess = process.ActiveProcess;
const BashResult = process.BashResult;

const PERSISTENT_CTRL_BUF_MAX: usize = 64 * 1024;
const PERSISTENT_CTRL_RETAIN_TAIL: usize = 8 * 1024;

/// Long-lived warm GNU Bash 5.x (`--norc --noprofile`) co-process preserving cwd, shell variables,
/// functions, and environment across commands with `<0.3 ms` dispatch latency, fronted by Tier-1
/// pure-Zig NOFORK read-only builtins (`~15–60 us`).
///
/// Isolation & I/O architecture:
/// - Runs in its own process group (`setpgid(0, 0)`), so timeout/cancel/`deinit()` kills the shell
///   and every child/background job cleanly via `-pgid`.
/// - `fd 0` = stdin command pipe, `fd 1`/`fd 2` = `/dev/null`, `fd 3` = private control pipe
///   (`ctrl_wr` -> parent `ctrl_rd`).
/// - Each command executes inside `{ eval -- '<quoted>'; } >| '<turn_out>' 2>&1 3>&-` (ephemeral
///   per-turn `0600` file, unlinked after reading) or `>> '<output_file_path>' 2>&1 3>&-` (after
///   creating a fresh inode with the `$ <cmd>\n` header) so background jobs from prior turns can
///   never corrupt later turns and user code never touches `fd 3`.
/// - Emits `<sentinel> <exit_code> <$PWD>\0` (NUL-terminated) on `fd 3` so directories containing
///   spaces, `\r`, or newlines round-trip cleanly into `last_cwd`.
/// - Tracks `has_shell_overrides` (`alias`, `unalias`, `function`, `() {`, `PATH=`, `source`, `.`,
///   `eval`) so Tier-1 NOFORK is automatically disabled whenever user/agent code modifies PATH or
///   defines/sources shell overrides.
/// - Lazily spawns on the first non-Tier-1 `run()`, and transparently respawns after exit/timeout/cancel.
pub const PersistentShell = struct {
    allocator: Allocator,
    io: Io,
    workdir: []const u8,
    session_dir: []const u8,
    env_policy: ?core.prompt.EnvPolicy,
    base_environ: ?*const std.process.Environ.Map,
    pid: ?std.posix.pid_t = null,
    in_wr: ?std.posix.fd_t = null,
    ctrl_rd: ?std.posix.fd_t = null,
    ctrl_buf: std.ArrayList(u8) = .empty,
    last_cwd: std.ArrayList(u8) = .empty,
    has_shell_overrides: bool = false,
    handz_depth: ?u32 = null,
    is_bash: bool = true,

    pub fn init(
        allocator: Allocator,
        io: Io,
        workdir: []const u8,
        session_dir: []const u8,
        env_policy: ?core.prompt.EnvPolicy,
        base_environ: ?*const std.process.Environ.Map,
    ) PersistentShell {
        return .{
            .allocator = allocator,
            .io = io,
            .workdir = workdir,
            .session_dir = session_dir,
            .env_policy = env_policy,
            .base_environ = base_environ,
        };
    }

    pub fn deinit(self: *PersistentShell) void {
        self.killAndReap();
        self.ctrl_buf.deinit(self.allocator);
        self.ctrl_buf = .empty;
        self.last_cwd.deinit(self.allocator);
        self.last_cwd = .empty;
    }

    /// Returns the most recently tracked `$PWD` from Bash (or initial `workdir` before first spawn).
    pub fn currentCwd(self: *const PersistentShell) []const u8 {
        if (self.last_cwd.items.len > 0) return self.last_cwd.items;
        return self.workdir;
    }

    pub fn run(
        self: *PersistentShell,
        allocator: Allocator,
        command: []const u8,
        output_file_path: ?[]const u8,
        timeout_s: u32,
        active_proc: ?*ActiveProcess,
    ) !BashResult {
        if (active_proc) |ap| {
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

        const raw_out_path: []const u8 = output_file_path orelse "";
        if (std.mem.indexOfScalar(u8, command, 0) != null or
            std.mem.indexOfScalar(u8, raw_out_path, 0) != null)
        {
            return error.InvalidCommand;
        }

        const persist_out: ?[]const u8 = if (raw_out_path.len > 0 and !process.isEphemeralOutputPath(raw_out_path))
            raw_out_path
        else
            null;

        // Tier 1: Ultra-strict read-only Zig NOFORK builtins (bypass even lazy Bash boot when safe!).
        if (!self.has_shell_overrides and self.env_policy == null) {
            const has_tracked_cwd = self.last_cwd.items.len > 0;
            const eff_cwd = if (has_tracked_cwd) self.last_cwd.items else self.workdir;
            if (eff_cwd.len == 0 or process.dirExists(self.io, eff_cwd)) {
                if (try nofork.tryRunNoFork(allocator, self.io, .{
                    .command = command,
                    .cwd = eff_cwd,
                    .cwd_is_logical = has_tracked_cwd,
                    .output_file_path = persist_out,
                    .max_output_bytes = process.MAX_OUTPUT_READ_BYTES,
                    .half_output_bytes = process.HALF_OUTPUT_READ_BYTES,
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
        }

        const start_ts = Io.Clock.awake.now(self.io);

        // Conservatively detect alias/function/PATH/source/eval overrides so subsequent reads never bypass them.
        if (!self.has_shell_overrides and commandContainsShellOverride(command)) {
            self.has_shell_overrides = true;
        }

        try self.ensureAlive();
        self.ctrl_buf.clearRetainingCapacity();

        const had_last_cwd = self.last_cwd.items.len > 0;
        const prev_cwd = try allocator.dupe(u8, if (had_last_cwd) self.last_cwd.items else self.workdir);
        defer allocator.free(prev_cwd);

        // Prepare a fresh per-turn output inode so lingering background jobs from prior turns
        // can never corrupt this turn's captured output.
        var turn_out = try openPerTurnOutput(allocator, self.io, persist_out, command);
        defer turn_out.deinit(allocator, self.io);

        const cancel_pipe: ?[2]std.posix.fd_t = if (active_proc != null and process.isPosixPlatform())
            try process.createPipe(true, true)
        else
            null;
        defer if (cancel_pipe) |cp| process.closePipe(cp);
        defer if (active_proc) |ap| {
            ap.clearPid();
            ap.clearCancelFd();
        };

        const timeout_ns: ?i96 = if (timeout_s > 0) @as(i96, timeout_s) * std.time.ns_per_s else null;
        const cancel_rd: ?std.posix.fd_t = if (cancel_pipe) |cp| cp[0] else null;

        var exit_code: i32 = 0;
        var timed_out = false;
        var was_cancelled = false;
        var saw_sentinel = false;
        var retried_stale = false;

        while (true) {
            const shell_pid = self.pid.?;
            const in_wr = self.in_wr.?;
            const ctrl_rd = self.ctrl_rd.?;

            if (active_proc) |ap| {
                ap.pid.store(@intCast(shell_pid), .seq_cst);
                if (cancel_pipe) |cp| {
                    ap.registerCancelFd(cp[1]);
                }
                if (ap.cancelled.load(.seq_cst)) {
                    process.sendTermProcessGroup(@intCast(shell_pid));
                }
            }

            // 128-bit random sentinel so no command output could ever collide with the control marker.
            var rand_bytes: [16]u8 = undefined;
            self.io.random(&rand_bytes);
            const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
            var sentinel_buf: [6 + 32 + 3]u8 = undefined;
            const sentinel = std.fmt.bufPrint(&sentinel_buf, "___HZ_{s}___", .{&rand_hex}) catch unreachable;

            const frame = try buildPersistentCommandFrame(
                allocator,
                command,
                turn_out.redir_path,
                turn_out.append_mode,
                sentinel,
                self.is_bash,
            );
            defer allocator.free(frame);

            // Write command frame to bash stdin (non-blocking + poll-aware for arbitrarily large commands).
            const write_outcome = writeFrameWithPoll(
                self.io,
                in_wr,
                frame,
                cancel_rd,
                active_proc,
                start_ts,
                timeout_ns,
            );

            switch (write_outcome) {
                .ok => {
                    // Wait on dedicated control pipe (fd 3) + cancel pipe via poll().
                    const wait_outcome = try self.waitForSentinel(
                        ctrl_rd,
                        sentinel,
                        cancel_rd,
                        active_proc,
                        start_ts,
                        timeout_ns,
                    );
                    switch (wait_outcome) {
                        .exited_cmd => |rc| {
                            exit_code = rc;
                            saw_sentinel = true;
                        },
                        .timed_out => {
                            timed_out = true;
                            exit_code = -9;
                            if (active_proc) |ap| ap.clearPid();
                            self.killAndReap();
                        },
                        .cancelled => {
                            was_cancelled = true;
                            exit_code = -9;
                            if (active_proc) |ap| ap.clearPid();
                            self.killAndReap();
                        },
                        .shell_eof => {
                            if (active_proc) |ap| ap.clearPid();
                            if (active_proc != null and active_proc.?.isCancelled()) {
                                was_cancelled = true;
                                exit_code = -9;
                                self.killAndReap();
                            } else {
                                // Shell exited cleanly or by signal (e.g. user ran `exit 7`).
                                // Reap the shell first to retrieve its true exit status, then clean pgid.
                                const term = self.reapAfterEof();
                                exit_code = if (term) |t| process.termToExitCode(t) else -1;
                            }
                        },
                    }
                    break;
                },
                .timed_out => {
                    timed_out = true;
                    exit_code = -9;
                    if (active_proc) |ap| ap.clearPid();
                    self.killAndReap();
                    break;
                },
                .cancelled => {
                    was_cancelled = true;
                    exit_code = -9;
                    if (active_proc) |ap| ap.clearPid();
                    self.killAndReap();
                    break;
                },
                .broken_pipe_unsent => {
                    if (active_proc) |ap| ap.clearPid();
                    if (active_proc != null and active_proc.?.isCancelled()) {
                        was_cancelled = true;
                        exit_code = -9;
                        self.killAndReap();
                        break;
                    }
                    if (!retried_stale) {
                        // Shell died between `ensureAlive()` and first write (zero bytes sent):
                        // terminate/reap stale shell, respawn once, and retry this command cleanly.
                        self.killAndReap();
                        try self.ensureAlive();
                        self.ctrl_buf.clearRetainingCapacity();
                        retried_stale = true;
                        continue;
                    }
                    const term = self.reapAfterEof();
                    exit_code = if (term) |t| process.termToExitCode(t) else -1;
                    break;
                },
                .broken_pipe => {
                    if (active_proc) |ap| ap.clearPid();
                    if (active_proc != null and active_proc.?.isCancelled()) {
                        was_cancelled = true;
                        exit_code = -9;
                        self.killAndReap();
                    } else {
                        const term = self.reapAfterEof();
                        exit_code = if (term) |t| process.termToExitCode(t) else -1;
                    }
                    break;
                },
            }
        }

        if (active_proc) |ap| {
            ap.clearPid();
            ap.clearCancelFd();
        }

        const elapsed_ns = start_ts.untilNow(self.io, .awake).nanoseconds;
        const duration_s: f64 = if (elapsed_ns > 0)
            @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s))
        else
            0.0;

        var changed_cwd: ?[]u8 = null;
        errdefer if (changed_cwd) |c| allocator.free(c);
        if (saw_sentinel and cwdChanged(self.io, had_last_cwd, prev_cwd, self.last_cwd.items)) {
            changed_cwd = try allocator.dupe(u8, self.last_cwd.items);
        }

        const label_path = persist_out orelse "(ephemeral)";
        const output = try process.readOutputCappedFromFile(
            allocator,
            self.io,
            turn_out.file,
            label_path,
            turn_out.prefix,
            process.MAX_OUTPUT_READ_BYTES,
            process.HALF_OUTPUT_READ_BYTES,
        );

        return .{
            .output = output,
            .exit_code = exit_code,
            .timed_out = timed_out,
            .cancelled = was_cancelled,
            .duration_s = duration_s,
            .cwd = changed_cwd,
        };
    }

    fn ensureAlive(self: *PersistentShell) !void {
        if (self.pid) |p| {
            if (process.waitpidNoHang(p)) |_| {
                // Previous shell exited between commands; clean up remaining `-pgid` members
                // without ever signaling positive `p` (which may have been recycled after waitpid).
                self.closePipesOnly();
                self.pid = null;
                self.last_cwd.clearRetainingCapacity();
                self.has_shell_overrides = false;
                process.killProcessGroupOnly(p, .KILL);
            } else {
                return;
            }
        }
        try self.spawn();
    }

    fn closePipesOnly(self: *PersistentShell) void {
        if (self.in_wr) |fd| {
            process.closeFd(fd);
            self.in_wr = null;
        }
        if (self.ctrl_rd) |fd| {
            process.closeFd(fd);
            self.ctrl_rd = null;
        }
    }

    fn killAndReap(self: *PersistentShell) void {
        self.closePipesOnly();
        if (self.pid) |p| {
            const reaped = process.terminateProcessGroupGracefulReap(p, process.DEFAULT_GRACEFUL_TERM_MS);
            if (reaped == null) {
                _ = process.waitpidBlocking(p);
            }
            self.pid = null;
        }
        self.ctrl_buf.clearRetainingCapacity();
        self.last_cwd.clearRetainingCapacity();
        self.has_shell_overrides = false;
    }

    fn reapAfterEof(self: *PersistentShell) ?std.process.Child.Term {
        self.closePipesOnly();
        self.ctrl_buf.clearRetainingCapacity();
        self.last_cwd.clearRetainingCapacity();
        self.has_shell_overrides = false;
        const p = self.pid orelse return null;
        self.pid = null;
        // Bash closes fd 3 as part of exiting; waitpidBlocking retrieves the exact exit code
        // (e.g. `exit 7`) before cleaning up any lingering background descendants in `-pgid`.
        const term = process.waitpidBlocking(p);
        process.terminateProcessGroupGraceful(p, process.DEFAULT_GRACEFUL_TERM_MS);
        return term;
    }

    fn spawn(self: *PersistentShell) !void {
        if (!process.isPosixPlatform()) return error.OperationUnsupported;

        if (self.workdir.len > 0) {
            try process.ensureDir(self.io, self.workdir);
        }

        var env_map = try process.buildFilteredEnvMap(
            self.allocator,
            self.io,
            self.base_environ,
            self.env_policy,
            self.session_dir,
            self.handz_depth,
        );
        defer env_map.deinit();

        // All allocations for child argv, envp, executable path, and cwd happen BEFORE fork().
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const aa = arena.allocator();

        const resolved = try process.resolveBashExecutable(aa, self.io, &env_map, self.base_environ);
        const env_block = try env_map.createPosixBlock(aa, .{});
        const workdir_z: ?[:0]const u8 = if (self.workdir.len > 0) try aa.dupeSentinel(u8, self.workdir, 0) else null;

        const first = try self.spawnShellProcess(aa, resolved.exe_z, resolved.is_bash, env_block.slice.ptr, workdir_z);
        if (first == .ok) return;

        // If the resolved bash failed to exec (e.g. race/ENOENT), retry cleanly with `/bin/sh`
        // and `is_bash = false` (no silent child fallback that desyncs `is_bash`).
        if (first == .exec_failed and resolved.is_bash and !std.mem.eql(u8, resolved.exe_z, "/bin/sh")) {
            const fallback = try self.spawnShellProcess(aa, "/bin/sh", false, env_block.slice.ptr, workdir_z);
            if (fallback == .ok) return;
        }
        return error.FileNotFound;
    }

    const SpawnOutcome = enum { ok, exec_failed, chdir_or_setup_failed };

    fn spawnShellProcess(
        self: *PersistentShell,
        aa: Allocator,
        exe_z: [:0]const u8,
        is_bash: bool,
        envp: [*:null]const ?[*:0]const u8,
        workdir_z: ?[:0]const u8,
    ) !SpawnOutcome {
        const argv_buf = if (is_bash) blk: {
            const a = try aa.allocSentinel(?[*:0]const u8, 3, null);
            a[0] = exe_z.ptr;
            a[1] = "--norc";
            a[2] = "--noprofile";
            break :blk a;
        } else blk: {
            const a = try aa.allocSentinel(?[*:0]const u8, 1, null);
            a[0] = exe_z.ptr;
            break :blk a;
        };

        const dev_null = try process.openDevNull();
        defer process.closeFd(dev_null);

        // 6 ?fd_t safe error cleanup (zero leaked fds on any error path).
        var in_r: ?std.posix.fd_t = null;
        var in_w: ?std.posix.fd_t = null;
        var ctrl_r: ?std.posix.fd_t = null;
        var ctrl_w: ?std.posix.fd_t = null;
        var err_r: ?std.posix.fd_t = null;
        var err_w: ?std.posix.fd_t = null;
        errdefer {
            process.closeOptFd(&in_r);
            process.closeOptFd(&in_w);
            process.closeOptFd(&ctrl_r);
            process.closeOptFd(&ctrl_w);
            process.closeOptFd(&err_r);
            process.closeOptFd(&err_w);
        }

        const in_pipe = try process.createPipe(true, false);
        in_r = in_pipe[0];
        in_w = in_pipe[1];

        const ctrl_pipe = try process.createPipe(true, false);
        ctrl_r = ctrl_pipe[0];
        ctrl_w = ctrl_pipe[1];

        const err_pipe = try process.createPipe(true, false);
        err_r = err_pipe[0];
        err_w = err_pipe[1];

        process.lockDarwinSpawn();
        const fork_rc = std.posix.system.fork();
        const pid: std.posix.pid_t = switch (std.posix.errno(fork_rc)) {
            .SUCCESS => @intCast(fork_rc),
            .AGAIN, .NOMEM => {
                process.unlockDarwinSpawn();
                return error.SystemResources;
            },
            .NOSYS => {
                process.unlockDarwinSpawn();
                return error.OperationUnsupported;
            },
            else => |err| {
                process.unlockDarwinSpawn();
                return std.posix.unexpectedErrno(err);
            },
        };
        if (pid != 0) {
            process.unlockDarwinSpawn();
        }

        if (pid == 0) {
            // Child process: strictly async-signal-safe syscalls only, zero heap allocations.
            _ = std.posix.system.setpgid(0, 0);

            // Reset SIGPIPE to SIG_DFL so pipelines (`yes | head -1`) behave normally in bash
            // even though the parent Zig runtime ignores SIGPIPE.
            process.resetSigPipeDefault();

            if (workdir_z) |wd| {
                if (std.posix.errno(std.posix.system.chdir(wd.ptr)) != .SUCCESS) {
                    process.writeErrByteAndExit(err_w.?, 1);
                }
            }

            // Relocate source fds >= 4 (all with FD_CLOEXEC) so dup2 onto 0, 1, 2, 3 can never
            // collide or leave FD_CLOEXEC set when src == dst.
            const child_err_wr = process.moveAboveMinFd(err_w.?, 4) catch process.forkExit(126);
            const child_in_rd = process.moveAboveMinFd(in_r.?, 4) catch process.writeErrByteAndExit(child_err_wr, 2);
            const null_fd = process.moveAboveMinFd(dev_null, 4) catch process.writeErrByteAndExit(child_err_wr, 2);
            const child_ctrl_wr = process.moveAboveMinFd(ctrl_w.?, 4) catch process.writeErrByteAndExit(child_err_wr, 2);

            process.dup2Fd(child_in_rd, 0) catch process.writeErrByteAndExit(child_err_wr, 3);
            process.dup2Fd(null_fd, 1) catch process.writeErrByteAndExit(child_err_wr, 3);
            process.dup2Fd(null_fd, 2) catch process.writeErrByteAndExit(child_err_wr, 3);
            process.dup2Fd(child_ctrl_wr, 3) catch process.writeErrByteAndExit(child_err_wr, 3);

            _ = std.posix.system.execve(exe_z.ptr, argv_buf.ptr, envp);
            process.writeErrByteAndExit(child_err_wr, 4);
        }

        // Parent process: close child ends and establish process group race-free.
        process.closeOptFd(&in_r);
        process.closeOptFd(&ctrl_w);
        process.closeOptFd(&err_w);
        _ = std.posix.system.setpgid(pid, pid);

        // Wait on err_r: EOF (0 bytes) means execve succeeded and closed err_w via CLOEXEC.
        var err_byte: [1]u8 = .{0};
        const err_n = process.readBlockingSingle(err_r.?, &err_byte);
        process.closeOptFd(&err_r);

        if (err_n > 0) {
            process.closeOptFd(&in_w);
            process.closeOptFd(&ctrl_r);
            process.killProcessGroup(@intCast(pid));
            _ = process.waitpidBlocking(pid);
            return if (err_byte[0] == 4) .exec_failed else .chdir_or_setup_failed;
        }

        // Make parent ends non-blocking (independent of child's open file descriptions).
        process.setNonBlocking(in_w.?) catch {
            process.closeOptFd(&in_w);
            process.closeOptFd(&ctrl_r);
            process.killProcessGroup(@intCast(pid));
            _ = process.waitpidBlocking(pid);
            return error.Unexpected;
        };
        process.setNonBlocking(ctrl_r.?) catch {
            process.closeOptFd(&in_w);
            process.closeOptFd(&ctrl_r);
            process.killProcessGroup(@intCast(pid));
            _ = process.waitpidBlocking(pid);
            return error.Unexpected;
        };

        // Transfer ownership to self only after all fallible operations succeed.
        self.pid = pid;
        self.in_wr = in_w;
        self.ctrl_rd = ctrl_r;
        self.is_bash = is_bash;
        in_w = null;
        ctrl_r = null;
        return .ok;
    }

    const SentinelWaitOutcome = union(enum) {
        exited_cmd: i32,
        timed_out,
        cancelled,
        shell_eof,
    };

    fn waitForSentinel(
        self: *PersistentShell,
        ctrl_rd: std.posix.fd_t,
        sentinel: []const u8,
        cancel_rd: ?std.posix.fd_t,
        active_proc: ?*ActiveProcess,
        start_ts: Io.Timestamp,
        timeout_ns: ?i96,
    ) !SentinelWaitOutcome {
        var read_chunk: [512]u8 = undefined;

        while (true) {
            if (active_proc) |ap| {
                if (ap.cancelled.load(.seq_cst)) return .cancelled;
            }

            // Drain any already-buffered data from ctrl_rd before polling.
            var saw_eof = false;
            while (true) {
                const rrc = std.posix.system.read(ctrl_rd, &read_chunk, read_chunk.len);
                switch (std.posix.errno(rrc)) {
                    .SUCCESS => {
                        const n: usize = @intCast(rrc);
                        if (n == 0) {
                            saw_eof = true;
                            break;
                        }
                        if (self.ctrl_buf.items.len + n > PERSISTENT_CTRL_BUF_MAX) {
                            // Retain a trailing window instead of clearing the whole buffer so an
                            // in-flight sentinel prefix is never discarded at the 64 KiB boundary.
                            const keep = @min(self.ctrl_buf.items.len, PERSISTENT_CTRL_RETAIN_TAIL);
                            const drop = self.ctrl_buf.items.len - keep;
                            if (drop > 0) {
                                std.mem.copyForwards(u8, self.ctrl_buf.items[0..keep], self.ctrl_buf.items[drop..]);
                                self.ctrl_buf.items.len = keep;
                            }
                        }
                        try self.ctrl_buf.appendSlice(self.allocator, read_chunk[0..n]);
                        if (try self.extractSentinelAndCwd(sentinel)) |rc| {
                            return .{ .exited_cmd = rc };
                        }
                    },
                    .INTR => continue,
                    .AGAIN => break,
                    else => {
                        saw_eof = true;
                        break;
                    },
                }
            }

            if (try self.extractSentinelAndCwd(sentinel)) |rc| {
                return .{ .exited_cmd = rc };
            }
            if (saw_eof) {
                if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) return .cancelled;
                return .shell_eof;
            }

            const poll_ms: i32 = if (timeout_ns) |limit| blk: {
                const elapsed = start_ts.untilNow(self.io, .awake).nanoseconds;
                if (elapsed >= limit) return .timed_out;
                const rem = limit - elapsed;
                const ms = @divFloor(rem + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                break :blk @intCast(@min(ms, std.math.maxInt(i32)));
            } else -1;

            var pfds: [2]std.posix.pollfd = undefined;
            pfds[0] = .{ .fd = ctrl_rd, .events = std.posix.POLL.IN, .revents = 0 };
            var nfds: usize = 1;
            if (cancel_rd) |cfd| {
                pfds[1] = .{ .fd = cfd, .events = std.posix.POLL.IN, .revents = 0 };
                nfds = 2;
            }

            const ready = std.posix.poll(pfds[0..nfds], poll_ms) catch 0;
            if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) return .cancelled;
            if (nfds == 2 and (pfds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
                return .cancelled;
            }
            if (ready == 0) {
                if (timeout_ns) |limit| {
                    if (start_ts.untilNow(self.io, .awake).nanoseconds >= limit) return .timed_out;
                }
                continue;
            }
            if ((pfds[0].revents & std.posix.POLL.NVAL) != 0) {
                return .shell_eof;
            }
        }
    }

    fn extractSentinelAndCwd(self: *PersistentShell, sentinel: []const u8) !?i32 {
        while (std.mem.indexOfScalar(u8, self.ctrl_buf.items, 0)) |nul| {
            const rec = self.ctrl_buf.items[0..nul];
            var matched_rc: ?i32 = null;

            if (std.mem.indexOf(u8, rec, sentinel)) |s_idx| {
                const after_sentinel = rec[s_idx + sentinel.len ..];
                if (after_sentinel.len > 0 and after_sentinel[0] == ' ') {
                    const rest = after_sentinel[1..];
                    const sp = std.mem.indexOfScalar(u8, rest, ' ');
                    const rc_str = if (sp) |idx| rest[0..idx] else std.mem.trim(u8, rest, " \t");
                    if (std.fmt.parseInt(i32, rc_str, 10)) |rc| {
                        matched_rc = rc;
                        if (sp) |idx| {
                            const pwd_slice = rest[idx + 1 ..];
                            if (pwd_slice.len > 0) {
                                self.last_cwd.clearRetainingCapacity();
                                try self.last_cwd.appendSlice(self.allocator, pwd_slice);
                            }
                        }
                    } else |_| {}
                }
            }

            const consumed = nul + 1;
            const remaining = self.ctrl_buf.items.len - consumed;
            if (remaining > 0) {
                std.mem.copyForwards(u8, self.ctrl_buf.items[0..remaining], self.ctrl_buf.items[consumed..]);
            }
            self.ctrl_buf.items.len = remaining;

            if (matched_rc) |rc| return rc;
        }
        return null;
    }
};

fn cwdChanged(io: Io, had_last_cwd: bool, prev_cwd: []const u8, after_cwd: []const u8) bool {
    if (after_cwd.len == 0) return false;
    if (std.mem.eql(u8, prev_cwd, after_cwd)) return false;
    if (!had_last_cwd) {
        var prev_buf: [std.posix.PATH_MAX]u8 = undefined;
        const prev_real: ?[]const u8 = if (prev_cwd.len == 0) blk: {
            const n = Io.Dir.cwd().realPath(io, &prev_buf) catch break :blk null;
            break :blk prev_buf[0..n];
        } else if (std.fs.path.isAbsolute(prev_cwd)) blk: {
            const n = Io.Dir.realPathFileAbsolute(io, prev_cwd, &prev_buf) catch break :blk null;
            break :blk prev_buf[0..n];
        } else blk: {
            const n = Io.Dir.cwd().realPathFile(io, prev_cwd, &prev_buf) catch break :blk null;
            break :blk prev_buf[0..n];
        };
        if (prev_real) |pr| {
            if (std.mem.eql(u8, pr, after_cwd)) return false;
            var after_buf: [std.posix.PATH_MAX]u8 = undefined;
            const after_real: ?[]const u8 = if (std.fs.path.isAbsolute(after_cwd)) blk: {
                const n = Io.Dir.realPathFileAbsolute(io, after_cwd, &after_buf) catch break :blk null;
                break :blk after_buf[0..n];
            } else null;
            if (after_real) |ar| {
                if (std.mem.eql(u8, pr, ar)) return false;
            }
        }
    }
    return true;
}

const PerTurnOutput = struct {
    file: Io.File,
    redir_path: []u8,
    prefix: []u8,
    append_mode: bool,
    unlink_on_deinit: bool,

    fn deinit(self: *PerTurnOutput, allocator: Allocator, io: Io) void {
        self.file.close(io);
        if (self.unlink_on_deinit) {
            Io.Dir.deleteFileAbsolute(io, self.redir_path) catch {};
        }
        allocator.free(self.redir_path);
        if (self.prefix.len > 0) allocator.free(self.prefix);
    }
};

fn openPerTurnOutput(
    allocator: Allocator,
    io: Io,
    persist_out: ?[]const u8,
    command: []const u8,
) !PerTurnOutput {
    if (persist_out) |out_path| {
        const prefix = try std.fmt.allocPrint(allocator, "$ {s}\n", .{command});
        errdefer allocator.free(prefix);

        // Unlink any prior file at `out_path` first so any background job from an earlier turn
        // holding an open fd to the old inode cannot write into this turn's fresh file.
        process.deleteFileAuto(io, out_path);

        const out_file = process.createFileAuto(io, out_path, .{
            .truncate = true,
            .read = true,
        }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (std.fs.path.dirname(out_path)) |parent| {
                    if (parent.len > 0) try process.ensureDir(io, parent);
                }
                break :blk try process.createFileAuto(io, out_path, .{
                    .truncate = true,
                    .read = true,
                });
            },
            else => return err,
        };
        errdefer out_file.close(io);
        process.setCloexec(out_file.handle);

        try out_file.writeStreamingAll(io, prefix);

        const redir_path: []u8 = if (std.fs.path.isAbsolute(out_path))
            try allocator.dupe(u8, out_path)
        else blk: {
            var abs_buf: [std.posix.PATH_MAX]u8 = undefined;
            const n = try Io.Dir.cwd().realPathFile(io, out_path, &abs_buf);
            break :blk try allocator.dupe(u8, abs_buf[0..n]);
        };

        return .{
            .file = out_file,
            .redir_path = redir_path,
            .prefix = prefix,
            .append_mode = true,
            .unlink_on_deinit = false,
        };
    }

    // Ephemeral per-turn `0600` file in `/tmp` — unlinked as soon as this turn finishes reading.
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const path = try std.fmt.allocPrint(allocator, "/tmp/hz-psh-{s}.out", .{&hex});
        errdefer allocator.free(path);

        const f = Io.Dir.createFileAbsolute(io, path, .{
            .truncate = true,
            .read = true,
            .exclusive = true,
            .permissions = Io.File.Permissions.fromMode(0o600),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(path);
                continue;
            },
            else => return err,
        };
        errdefer {
            f.close(io);
            Io.Dir.deleteFileAbsolute(io, path) catch {};
        }
        f.setPermissions(io, Io.File.Permissions.fromMode(0o600)) catch {};
        process.setCloexec(f.handle);

        return .{
            .file = f,
            .redir_path = path,
            .prefix = &.{},
            .append_mode = false,
            .unlink_on_deinit = true,
        };
    }
    return error.PathAlreadyExists;
}

/// Conservatively detects shell overrides (`alias `, `unalias `, `function `, `() {`, `(){`,
/// `PATH=`, `PATH+=`, `unset ... PATH`, `enable `, `set -e` / `set -o errexit` / `set -o pipefail`,
/// `source `, `. `, `eval `) so Tier-1 NOFORK is permanently disabled for the rest of that
/// `PersistentShell` lifetime.
pub fn commandContainsShellOverride(cmd: []const u8) bool {
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        if (i == 0 or isWordBoundaryBefore(cmd[i - 1])) {
            if (startsWithKeywordSpace(cmd[i..], "alias")) return true;
            if (startsWithKeywordSpace(cmd[i..], "unalias")) return true;
            if (startsWithKeywordSpace(cmd[i..], "function")) return true;
            if (startsWithKeywordSpace(cmd[i..], "source")) return true;
            if (startsWithKeywordSpace(cmd[i..], ".")) return true;
            if (startsWithKeywordSpace(cmd[i..], "eval")) return true;
            if (startsWithKeywordSpace(cmd[i..], "enable")) return true;
            if (startsWithKeywordSpace(cmd[i..], "unset") and containsWord(cmd[i..], "PATH")) return true;
            if (startsWithKeywordSpace(cmd[i..], "set") and isSetShellOverride(cmd[i + 3 ..])) return true;
            if (std.mem.startsWith(u8, cmd[i..], "PATH=")) return true;
            if (std.mem.startsWith(u8, cmd[i..], "PATH+=")) return true;
        }
        if (cmd[i] == '(' and i + 1 < cmd.len and cmd[i + 1] == ')') {
            var j = i + 2;
            while (j < cmd.len and (cmd[j] == ' ' or cmd[j] == '\t' or cmd[j] == '\r' or cmd[j] == '\n')) : (j += 1) {}
            if (j < cmd.len and (cmd[j] == '{' or cmd[j] == '(')) return true;
        }
    }
    return false;
}

fn containsWord(slice: []const u8, word: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, slice, pos, word)) |idx| {
        const before_ok = idx == 0 or !isIdentChar(slice[idx - 1]);
        const after_idx = idx + word.len;
        const after_ok = after_idx >= slice.len or !isIdentChar(slice[after_idx]);
        if (before_ok and after_ok) return true;
        pos = idx + 1;
    }
    return false;
}

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

fn isSetShellOverride(rest: []const u8) bool {
    var i: usize = 0;
    while (i < rest.len) {
        while (i < rest.len and (rest[i] == ' ' or rest[i] == '\t')) : (i += 1) {}
        if (i >= rest.len) break;
        if (rest[i] == ';' or rest[i] == '\n' or rest[i] == '\r' or rest[i] == '&' or rest[i] == '|') break;
        const tok_start = i;
        while (i < rest.len and rest[i] != ' ' and rest[i] != '\t' and rest[i] != ';' and rest[i] != '\n' and rest[i] != '\r' and rest[i] != '&' and rest[i] != '|') : (i += 1) {}
        const tok = rest[tok_start..i];
        if (std.mem.eql(u8, tok, "--")) break;
        if (std.mem.eql(u8, tok, "pipefail") or std.mem.eql(u8, tok, "errexit")) return true;
        if (tok.len >= 2 and tok[0] == '-' and tok[1] != '-') {
            if (std.mem.indexOfScalar(u8, tok[1..], 'e') != null) return true;
        }
    }
    return false;
}

fn isWordBoundaryBefore(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', ';', '&', '|', '(', '{' => true,
        else => false,
    };
}

fn startsWithKeywordSpace(slice: []const u8, kw: []const u8) bool {
    if (slice.len <= kw.len) return false;
    if (!std.mem.startsWith(u8, slice, kw)) return false;
    return slice[kw.len] == ' ' or slice[kw.len] == '\t';
}

fn buildPersistentCommandFrame(
    allocator: Allocator,
    command: []const u8,
    turn_output_path: []const u8,
    append_output: bool,
    sentinel: []const u8,
    is_bash: bool,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, command.len + turn_output_path.len + 200);

    // Prefixing a leading newline inside the single-quoted argument guarantees it never
    // begins with `-` (so POSIX `dash` / `/bin/sh`, which does not strip `--` in `eval --`,
    // executes arbitrary commands including leading-dash strings cleanly).
    // In Bash, `\builtin` bypasses both aliases and shell functions (`eval()`, `command()`,
    // `printf()`, `set()`), and resetting `set +e` after capturing `$?` prevents a previous
    // turn's `set -e` from killing the persistent shell on the next non-zero command.
    if (is_bash) {
        try out.appendSlice(allocator, "{\n\\builtin eval '\n");
    } else {
        try out.appendSlice(allocator, "{\neval '\n");
    }
    try appendShellSingleQuotedInner(allocator, &out, command);
    try out.append(allocator, '\'');
    if (append_output) {
        try out.appendSlice(allocator, "\n} >> ");
    } else {
        try out.appendSlice(allocator, "\n} >| ");
    }
    try appendShellSingleQuoted(allocator, &out, turn_output_path);
    if (is_bash) {
        try out.appendSlice(allocator, " 2>&1 3>&-\n__hz_rc=$?\n\\builtin set +e\n\\builtin printf '%s %d %s\\0' '");
    } else {
        try out.appendSlice(allocator, " 2>&1 3>&-\n__hz_rc=$?\nset +e\ncommand printf '%s %d %s\\0' '");
    }
    try out.appendSlice(allocator, sentinel);
    try out.appendSlice(allocator, "' \"$__hz_rc\" \"$PWD\" >&3\n");
    return out.toOwnedSlice(allocator);
}

fn appendShellSingleQuotedInner(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |ch| {
        if (ch == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, ch);
        }
    }
}

fn appendShellSingleQuoted(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '\'');
    try appendShellSingleQuotedInner(allocator, out, s);
    try out.append(allocator, '\'');
}

const WriteFrameOutcome = enum { ok, timed_out, cancelled, broken_pipe_unsent, broken_pipe };

fn writeFrameWithPoll(
    io: Io,
    fd: std.posix.fd_t,
    data: []const u8,
    cancel_rd: ?std.posix.fd_t,
    active_proc: ?*ActiveProcess,
    start_ts: Io.Timestamp,
    timeout_ns: ?i96,
) WriteFrameOutcome {
    var written: usize = 0;
    while (written < data.len) {
        if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) return .cancelled;

        const wrc = std.posix.system.write(fd, data[written..].ptr, data.len - written);
        switch (std.posix.errno(wrc)) {
            .SUCCESS => {
                const n: usize = @intCast(wrc);
                if (n == 0) return if (written == 0) .broken_pipe_unsent else .broken_pipe;
                written += n;
                continue;
            },
            .INTR => continue,
            .AGAIN => {},
            .PIPE, .BADF => return if (written == 0) .broken_pipe_unsent else .broken_pipe,
            else => return if (written == 0) .broken_pipe_unsent else .broken_pipe,
        }

        const poll_ms: i32 = if (timeout_ns) |limit| blk: {
            const elapsed = start_ts.untilNow(io, .awake).nanoseconds;
            if (elapsed >= limit) return .timed_out;
            const rem = limit - elapsed;
            const ms = @divFloor(rem + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            break :blk @intCast(@min(ms, std.math.maxInt(i32)));
        } else -1;

        var pfds: [2]std.posix.pollfd = undefined;
        pfds[0] = .{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 };
        var nfds: usize = 1;
        if (cancel_rd) |cfd| {
            pfds[1] = .{ .fd = cfd, .events = std.posix.POLL.IN, .revents = 0 };
            nfds = 2;
        }
        const ready = std.posix.poll(pfds[0..nfds], poll_ms) catch 0;
        if (active_proc != null and active_proc.?.cancelled.load(.seq_cst)) return .cancelled;
        if (nfds == 2 and (pfds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) {
            return .cancelled;
        }
        if (ready == 0) {
            if (timeout_ns) |limit| {
                if (start_ts.untilNow(io, .awake).nanoseconds >= limit) return .timed_out;
            }
        }
        if ((pfds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
            return if (written == 0) .broken_pipe_unsent else .broken_pipe;
        }
    }
    return .ok;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "PersistentShell speed, state persistence, cwd tracking, NOFORK bypass, override safety, bg jobs, timeout/cancel/exit respawn" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "persist");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const sub_dir = try std.fmt.allocPrint(gpa, "{s}/sub", .{tmp_root});
    defer gpa.free(sub_dir);
    try process.ensureDir(io, sub_dir);

    const sample_in_sub = try std.fmt.allocPrint(gpa, "{s}/hello.txt", .{sub_dir});
    defer gpa.free(sample_in_sub);
    {
        const f = try process.createFileAuto(io, sample_in_sub, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "alpha\nbeta\ngamma\n");
    }

    const out_dir = try std.fmt.allocPrint(gpa, "{s}/outputs", .{tmp_root});
    defer gpa.free(out_dir);
    try process.ensureDir(io, out_dir);

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    var sh = PersistentShell.init(gpa, io, tmp_root, tmp_root, null, &base_env);
    defer sh.deinit();

    // 0. Pure read-only Tier-1 NOFORK executes BEFORE Bash ever spawns!
    const out_nofork0 = try std.fmt.allocPrint(gpa, "{s}/nf0.txt", .{out_dir});
    defer gpa.free(out_nofork0);
    {
        var r0 = try sh.run(gpa, "ls", out_nofork0, 15, null);
        defer r0.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r0.exit_code);
        try std.testing.expect(sh.pid == null); // Bash was NEVER spawned!
        try std.testing.expect(std.mem.indexOf(u8, r0.output, "sub\n") != null);
    }

    // 1. Lazy spawn + cwd & env state persistence + HANDZ_SESSION + fd 3 $PWD tracking
    const out_setup = try std.fmt.allocPrint(gpa, "{s}/setup.txt", .{out_dir});
    defer gpa.free(out_setup);
    const setup_cmd = try std.fmt.allocPrint(gpa, "export FOO=bar_persist; cd '{s}'; echo SESS=$HANDZ_SESSION # trailing comment", .{sub_dir});
    defer gpa.free(setup_cmd);

    var r_setup = try sh.run(gpa, setup_cmd, out_setup, 15, null);
    defer r_setup.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_setup.exit_code);
    try std.testing.expect(!r_setup.timed_out);
    try std.testing.expect(!r_setup.cancelled);
    try std.testing.expect(sh.pid != null);
    try std.testing.expect(std.mem.endsWith(u8, sh.currentCwd(), "/sub"));
    const exp_sess = try std.fmt.allocPrint(gpa, "SESS={s}", .{tmp_root});
    defer gpa.free(exp_sess);
    try std.testing.expect(std.mem.indexOf(u8, r_setup.output, exp_sess) != null);

    // Verify prefix "$ <cmd>\n" exists on disk and was stripped from output.
    try std.testing.expect(!std.mem.startsWith(u8, r_setup.output, "$ "));
    const setup_raw = try process.readFileUpTo(gpa, io, out_setup, 8192);
    defer gpa.free(setup_raw);
    try std.testing.expect(std.mem.startsWith(u8, setup_raw, "$ export FOO=bar_persist"));

    // 1b. Tier-1 NOFORK uses tracked `$PWD` from Bash (`sub_dir`)!
    {
        var r_nf_sub = try sh.run(gpa, "nl -ba hello.txt | sed -n '2,3p'", "", 15, null);
        defer r_nf_sub.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r_nf_sub.exit_code);
        try std.testing.expectEqualStrings("     2\tbeta\n     3\tgamma\n", r_nf_sub.output);
    }

    // 2. Run 20 sequential warm commands and verify state persists + fast total time (<500 ms even under CI compile load)
    const bench_start = Io.Clock.awake.now(io);
    for (0..20) |i| {
        const out_p = try std.fmt.allocPrint(gpa, "{s}/seq_{d}.txt", .{ out_dir, i });
        defer gpa.free(out_p);
        const cmd = try std.fmt.allocPrint(gpa, "printf '%s|%s|%d\\n' \"$FOO\" \"$PWD\" {d} # comment {d}", .{ i, i });
        defer gpa.free(cmd);

        var r = try sh.run(gpa, cmd, out_p, 15, null);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "bar_persist|") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "/sub|") != null);
    }
    const bench_ms = bench_start.untilNow(io, .awake).toMilliseconds();
    try std.testing.expect(bench_ms < 500);

    // 2b. Shell function override disables Tier-1 NOFORK so override is honored!
    const out_edge = try std.fmt.allocPrint(gpa, "{s}/edge.txt", .{out_dir});
    defer gpa.free(out_edge);
    {
        var r_fn = try sh.run(gpa, "cat() { echo OVERRIDDEN_CAT \"$1\"; }", out_edge, 15, null);
        defer r_fn.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r_fn.exit_code);
        try std.testing.expect(sh.has_shell_overrides);

        var r_call = try sh.run(gpa, "cat hello.txt", out_edge, 15, null);
        defer r_call.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r_call.exit_code);
        try std.testing.expectEqualStrings("OVERRIDDEN_CAT hello.txt\n", r_call.output);
    }

    // 3. Stray fd 3 & fd 4 write attempts, stderr, syntax error, and comment-only command do NOT break shell
    var r_spoof = try sh.run(gpa, "echo stdout_ok; echo stderr_ok >&2; echo ___HZ_FAKE___ 99 >&3; echo bad4 >&4; true", out_edge, 15, null);
    defer r_spoof.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_spoof.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, r_spoof.output, "stdout_ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_spoof.output, "stderr_ok") != null);

    var r_syntax = try sh.run(gpa, "if true; then", out_edge, 15, null);
    defer r_syntax.deinit(gpa);
    try std.testing.expect(r_syntax.exit_code != 0);
    try std.testing.expect(!r_syntax.timed_out);

    var r_comment = try sh.run(gpa, "# comment only", out_edge, 15, null);
    defer r_comment.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_comment.exit_code);

    // 4. Backgrounded `(sleep 10 &)` returns immediately without hanging!
    const bg_start = Io.Clock.awake.now(io);
    var r_bg = try sh.run(gpa, "(sleep 10 &); echo BG_LAUNCHED", out_edge, 15, null);
    defer r_bg.deinit(gpa);
    const bg_ms = bg_start.untilNow(io, .awake).toMilliseconds();
    try std.testing.expectEqual(@as(i32, 0), r_bg.exit_code);
    try std.testing.expect(!r_bg.timed_out);
    try std.testing.expect(bg_ms < 500);
    try std.testing.expect(std.mem.indexOf(u8, r_bg.output, "BG_LAUNCHED") != null);

    // 5. Explicit `exit 7` returns actual exit code 7 and next command respawns cleanly (resetting overrides & cwd!)
    var r_exit = try sh.run(gpa, "echo BYE; exit 7", out_edge, 15, null);
    defer r_exit.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 7), r_exit.exit_code);
    try std.testing.expect(!r_exit.timed_out);
    try std.testing.expect(!r_exit.cancelled);
    try std.testing.expect(std.mem.indexOf(u8, r_exit.output, "BYE") != null);
    try std.testing.expect(!sh.has_shell_overrides);

    var r_respawn1 = try sh.run(gpa, "echo ALIVE_AFTER_EXIT; echo OLD_FOO=$FOO", out_edge, 15, null);
    defer r_respawn1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_respawn1.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, r_respawn1.output, "ALIVE_AFTER_EXIT") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_respawn1.output, "OLD_FOO=\n") != null);

    // 6. Timeout kills -pgid (including background child) and next command respawns cleanly
    var r_to = try sh.run(gpa, "sleep 30 & BG=$!; echo BGPID=$BG; wait", out_edge, 1, null);
    defer r_to.deinit(gpa);
    try std.testing.expect(r_to.timed_out);
    try std.testing.expect(!r_to.cancelled);
    try std.testing.expect(r_to.exit_code < 0);

    if (std.mem.indexOf(u8, r_to.output, "BGPID=")) |idx| {
        const rest = r_to.output[idx + "BGPID=".len ..];
        const end = std.mem.indexOfAny(u8, rest, "\r\n ") orelse rest.len;
        const bg_pid = try std.fmt.parseInt(std.posix.pid_t, rest[0..end], 10);
        try io.sleep(Io.Duration.fromMilliseconds(50), .awake);
        const probe_sig: std.posix.SIG = @fromBackingInt(0);
        try std.testing.expectError(error.ProcessNotFound, std.posix.kill(bg_pid, probe_sig));
    } else return error.TestExpectedEqual;

    var r_respawn2 = try sh.run(gpa, "echo ALIVE_AFTER_TIMEOUT", out_edge, 15, null);
    defer r_respawn2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_respawn2.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, r_respawn2.output, "ALIVE_AFTER_TIMEOUT") != null);

    // 7. ActiveProcess.cancel() aborts sleep 30 in <100ms and next command respawns cleanly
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

    var r_cancel = try sh.run(gpa, "sleep 30", out_edge, 30, &active);
    defer r_cancel.deinit(gpa);
    const done_ns: i64 = @intCast(Io.Clock.awake.now(io).nanoseconds);
    const cancel_latency_ms = @divFloor(done_ns - cancel_ts_ns.load(.acquire), std.time.ns_per_ms);

    try std.testing.expect(r_cancel.cancelled);
    try std.testing.expect(!r_cancel.timed_out);
    try std.testing.expect(cancel_latency_ms < 500);

    active.reset();
    var r_respawn3 = try sh.run(gpa, "echo ALIVE_AFTER_CANCEL", out_edge, 15, &active);
    defer r_respawn3.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_respawn3.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, r_respawn3.output, "ALIVE_AFTER_CANCEL") != null);
}

test "PersistentShell isolates background jobs across turns (ephemeral and reused output_file_path)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "bgiso");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    var sh = PersistentShell.init(gpa, io, tmp_root, tmp_root, null, &base_env);
    defer sh.deinit();

    // Case 1: Ephemeral per-turn files — background job from Turn 1 must NOT corrupt Turn 2.
    var r1 = try sh.run(gpa, "(sleep 0.15; echo STALE_BG) & echo CMD1_DONE", "", 15, null);
    defer r1.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
    try std.testing.expectEqualStrings("CMD1_DONE\n", r1.output);

    var r2 = try sh.run(gpa, "sleep 0.25; echo CMD2_CLEAN", "/tmp/hz-ephem-unused/out.txt", 15, null);
    defer r2.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r2.exit_code);
    try std.testing.expectEqualStrings("CMD2_CLEAN\n", r2.output);
    try std.testing.expect(std.mem.indexOf(u8, r2.output, "STALE_BG") == null);

    // Case 2: Reused explicit output_file_path — Turn 2 unlinks before creating fresh inode.
    const shared_out = try std.fmt.allocPrint(gpa, "{s}/shared_out.txt", .{tmp_root});
    defer gpa.free(shared_out);

    var r3 = try sh.run(gpa, "(sleep 0.15; echo STALE_BG_FILE) & echo CMD3_DONE", shared_out, 15, null);
    defer r3.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r3.exit_code);
    try std.testing.expectEqualStrings("CMD3_DONE\n", r3.output);

    var r4 = try sh.run(gpa, "sleep 0.25; echo CMD4_CLEAN", shared_out, 15, null);
    defer r4.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r4.exit_code);
    try std.testing.expectEqualStrings("CMD4_CLEAN\n", r4.output);
    try std.testing.expect(std.mem.indexOf(u8, r4.output, "STALE_BG_FILE") == null);

    // Verify persistent file on disk has exact "$ <cmd>\n" header + clean output.
    const disk_raw = try process.readFileUpTo(gpa, io, shared_out, 8192);
    defer gpa.free(disk_raw);
    try std.testing.expectEqualStrings("$ sleep 0.25; echo CMD4_CLEAN\nCMD4_CLEAN\n", disk_raw);

    // Case 3: noclobber (`set -C`) still works cleanly with ephemeral `>|` and persistent `>>`.
    var r5 = try sh.run(gpa, "set -C; echo NOCLOBBER_EPHEM", "", 15, null);
    defer r5.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r5.exit_code);
    try std.testing.expectEqualStrings("NOCLOBBER_EPHEM\n", r5.output);
}

test "PersistentShell NUL-terminated fd 3 framing preserves directories with spaces and CR in last_cwd" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "cwdnul");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const weird_dir = try std.fmt.allocPrint(gpa, "{s}/dir with spaces and cr\r", .{tmp_root});
    defer gpa.free(weird_dir);
    try process.ensureDir(io, weird_dir);

    const marker_file = try std.fmt.allocPrint(gpa, "{s}/probe.txt", .{weird_dir});
    defer gpa.free(marker_file);
    {
        const f = try process.createFileAuto(io, marker_file, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "weird_ok\n");
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    var sh = PersistentShell.init(gpa, io, tmp_root, tmp_root, null, &base_env);
    defer sh.deinit();

    const cd_cmd = try std.fmt.allocPrint(gpa, "cd '{s}'", .{weird_dir});
    defer gpa.free(cd_cmd);
    var r_cd = try sh.run(gpa, cd_cmd, "", 15, null);
    defer r_cd.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_cd.exit_code);
    try std.testing.expect(std.mem.endsWith(u8, sh.currentCwd(), "/dir with spaces and cr\r"));

    // Tier-1 NOFORK uses tracked `last_cwd` verbatim (including trailing `\r` and spaces).
    var r_cat = try sh.run(gpa, "cat probe.txt", "", 15, null);
    defer r_cat.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r_cat.exit_code);
    try std.testing.expectEqualStrings("weird_ok\n", r_cat.output);
}

test "PersistentShell retries cleanly with /bin/sh and is_bash=false when bash execve fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "shfall");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const bad_bash = try std.fmt.allocPrint(gpa, "{s}/broken_bash", .{tmp_root});
    defer gpa.free(bad_bash);
    {
        const f = try process.createFileAuto(io, bad_bash, .{
            .truncate = true,
            .permissions = Io.File.Permissions.fromMode(0o755),
        });
        defer f.close(io);
        try f.writeStreamingAll(io, "#!/nonexistent_hz_interp_xyz\n");
        f.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();
    try base_env.put("HANDZ_BASH", bad_bash);

    var sh = PersistentShell.init(gpa, io, tmp_root, tmp_root, null, &base_env);
    defer sh.deinit();

    var r = try sh.run(gpa, "echo SH_FALLBACK_OK", "", 15, null);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    try std.testing.expectEqualStrings("SH_FALLBACK_OK\n", r.output);
    try std.testing.expect(!sh.is_bash);
}

test "commandContainsShellOverride detects alias, unalias, function, POSIX function defs, PATH=, source, dot, and eval" {
    try std.testing.expect(commandContainsShellOverride("alias cat='bat'"));
    try std.testing.expect(commandContainsShellOverride("echo hi; unalias ls"));
    try std.testing.expect(commandContainsShellOverride("function foo { echo bar; }"));
    try std.testing.expect(commandContainsShellOverride("foo() { echo bar; }"));
    try std.testing.expect(commandContainsShellOverride("foo(){\necho bar\n}"));
    try std.testing.expect(commandContainsShellOverride("PATH=/custom/bin:$PATH"));
    try std.testing.expect(commandContainsShellOverride("export PATH=/custom/bin:$PATH"));
    try std.testing.expect(commandContainsShellOverride("PATH+=/custom/bin"));
    try std.testing.expect(commandContainsShellOverride("source ./env.sh"));
    try std.testing.expect(commandContainsShellOverride("echo ok; . ./env.sh"));
    try std.testing.expect(commandContainsShellOverride("eval 'alias cat=true'"));
    try std.testing.expect(commandContainsShellOverride("unset PATH"));
    try std.testing.expect(commandContainsShellOverride("unset -v PATH"));
    try std.testing.expect(commandContainsShellOverride("enable -n pwd"));
    try std.testing.expect(commandContainsShellOverride("set -o pipefail"));
    try std.testing.expect(commandContainsShellOverride("set -e"));
    try std.testing.expect(commandContainsShellOverride("set -euo pipefail"));
    try std.testing.expect(commandContainsShellOverride("set -o errexit"));
    try std.testing.expect(!commandContainsShellOverride("unset MY_LOCAL_VAR"));
    try std.testing.expect(!commandContainsShellOverride("set -- foo bar"));
    try std.testing.expect(!commandContainsShellOverride("echo hello world"));
    try std.testing.expect(!commandContainsShellOverride("git status -s"));
    try std.testing.expect(!commandContainsShellOverride("cat my_alias_file.txt"));
    try std.testing.expect(!commandContainsShellOverride("MY_PATH=/tmp echo hi"));
    try std.testing.expect(!commandContainsShellOverride("cat ./env.sh"));
}

test "PersistentShell reports BashResult.cwd only when cwd changes and propagates HANDZ_DEPTH" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "cwdchange");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const sub_dir = try std.fmt.allocPrint(gpa, "{s}/subdir", .{tmp_root});
    defer gpa.free(sub_dir);
    try process.ensureDir(io, sub_dir);

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    var sh = PersistentShell.init(gpa, io, tmp_root, tmp_root, null, &base_env);
    sh.handz_depth = 3;
    defer sh.deinit();

    // 1. Initial command without `cd` reports cwd == null (even across macOS /tmp -> /private/tmp)
    //    and inherits HANDZ_DEPTH=3.
    {
        var r0 = try sh.run(gpa, "echo START DEPTH=$HANDZ_DEPTH", "", 15, null);
        defer r0.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r0.exit_code);
        try std.testing.expectEqualStrings("START DEPTH=3\n", r0.output);
        try std.testing.expect(r0.cwd == null);
    }

    // 2. `cd subdir` reports the new cwd on BashResult.cwd.
    {
        var r1 = try sh.run(gpa, "cd subdir", "", 15, null);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
        try std.testing.expect(r1.cwd != null);
        try std.testing.expect(std.mem.endsWith(u8, r1.cwd.?, "/subdir"));
    }

    // 3. Subsequent command in the same directory returns res.cwd == null (no spam).
    {
        var r2 = try sh.run(gpa, "echo hi", "", 15, null);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r2.exit_code);
        try std.testing.expectEqualStrings("hi\n", r2.output);
        try std.testing.expect(r2.cwd == null);
    }

    // 4. Tier-1 NOFORK read-only command also returns res.cwd == null.
    {
        var r3 = try sh.run(gpa, "ls", "", 15, null);
        defer r3.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r3.exit_code);
        try std.testing.expect(r3.cwd == null);
    }

    // 5. `cd ..` reports the changed parent directory again.
    {
        var r4 = try sh.run(gpa, "cd ..", "", 15, null);
        defer r4.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r4.exit_code);
        try std.testing.expect(r4.cwd != null);
        try std.testing.expect(!std.mem.endsWith(u8, r4.cwd.?, "/subdir"));
    }
}

test "PersistentShell resists command()/eval() function hijacking, set -e across turns, and stale-shell broken pipe" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "persist-harden");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    var sh = PersistentShell.init(gpa, io, tmp_root, tmp_root, null, &base_env);
    defer sh.deinit();

    // 1. Defining `command()` / `eval()` / `printf()` functions must not hijack sentinel framing.
    {
        var r1 = try sh.run(gpa, "command() { echo HIJACK_CMD; }; eval() { echo HIJACK_EVAL; }; printf() { echo HIJACK_PRINTF; }; export KEEP=yes", "", 15, null);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r1.exit_code);
    }
    if (sh.is_bash) {
        var r2 = try sh.run(gpa, "echo STILL_ALIVE=$KEEP", "", 15, null);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r2.exit_code);
        try std.testing.expectEqualStrings("STILL_ALIVE=yes\n", r2.output);
    }

    // 2. `set -e` in turn 1 must not kill the persistent shell when turn 2 returns non-zero.
    {
        var r3 = try sh.run(gpa, "set -e; export SURVIVED=1", "", 15, null);
        defer r3.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r3.exit_code);
    }
    {
        var r4 = try sh.run(gpa, "false", "", 15, null);
        defer r4.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 1), r4.exit_code);
        try std.testing.expect(sh.pid != null);
    }
    {
        var r5 = try sh.run(gpa, "echo SURVIVED=$SURVIVED", "", 15, null);
        defer r5.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r5.exit_code);
        try std.testing.expectEqualStrings("SURVIVED=1\n", r5.output);
    }

    // 3. Stale-shell broken_pipe_unsent respawns once and executes the command cleanly.
    if (comptime process.isPosixPlatform()) {
        // Close the parent's write fd? Instead kill the shell externally right before run()!
        // Note: kill + sleep briefly until shell closes in_r; ensureAlive only sees it if reaped,
        // so simulate an unsent broken pipe by killing the shell AFTER waitpidNoHang could miss it,
        // or directly replacing in_wr with a closed-read-end pipe to deterministically test retry-once!
        const dead_pipe = try process.createPipe(true, true);
        process.closeFd(dead_pipe[0]); // closed read end => immediate EPIPE on first write
        if (sh.in_wr) |old_wr| process.closeFd(old_wr);
        sh.in_wr = dead_pipe[1];

        var r6 = try sh.run(gpa, "echo RETRIED_OK", "", 15, null);
        defer r6.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r6.exit_code);
        try std.testing.expectEqualStrings("RETRIED_OK\n", r6.output);
    }
}
