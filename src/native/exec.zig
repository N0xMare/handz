const std = @import("std");
const core = @import("core");

pub const process = @import("exec/process.zig");
pub const persistent = @import("exec/persistent.zig");
pub const nofork = @import("exec/nofork.zig");
pub const hooks = @import("exec/hooks.zig");

// Process execution & 3-tier router re-exports
pub const MAX_OUTPUT_READ_BYTES = process.MAX_OUTPUT_READ_BYTES;
pub const HALF_OUTPUT_READ_BYTES = process.HALF_OUTPUT_READ_BYTES;
pub const ActiveProcess = process.ActiveProcess;
pub const BashOptions = process.BashOptions;
pub const BashResult = process.BashResult;
pub const runBash = process.runBash;
pub const readOutputCapped = process.readOutputCapped;
pub const resolveBashExecutable = process.resolveBashExecutable;
pub const resolveCommandInPath = process.resolveCommandInPath;
pub const terminateProcessGroupGraceful = process.terminateProcessGroupGraceful;

// Persistent warm Bash co-process re-exports
pub const PersistentShell = persistent.PersistentShell;

// Tier-1 NOFORK read-only builtins re-exports
pub const NoForkOptions = nofork.NoForkOptions;
pub const NoForkResult = nofork.NoForkResult;
pub const tryRunNoFork = nofork.tryRunNoFork;

// ANSI escape stripper re-exports (single source of truth in core.output)
pub const stripAnsi = core.output.stripAnsi;
pub const hasAnsi = core.output.hasAnsi;

// Dual-transport lifecycle hooks re-exports
pub const HOOK_MAX_STREAM_BYTES = hooks.HOOK_MAX_STREAM_BYTES;
pub const HOOK_MAX_REASON_CHARS = hooks.HOOK_MAX_REASON_CHARS;
pub const DEFAULT_HOOK_TIMEOUT_S = hooks.DEFAULT_HOOK_TIMEOUT_S;
pub const MIN_HOOK_TIMEOUT_S = hooks.MIN_HOOK_TIMEOUT_S;
pub const MAX_HOOK_TIMEOUT_S = hooks.MAX_HOOK_TIMEOUT_S;
pub const DEFAULT_HOOK_TIMEOUT_MS = hooks.DEFAULT_HOOK_TIMEOUT_MS;
pub const MIN_HOOK_TIMEOUT_MS = hooks.MIN_HOOK_TIMEOUT_MS;
pub const MAX_HOOK_TIMEOUT_MS = hooks.MAX_HOOK_TIMEOUT_MS;

pub const HookEvent = hooks.HookEvent;
pub const HookErrorPolicy = hooks.HookErrorPolicy;
pub const HookSpec = hooks.HookSpec;
pub const HookDecisionKind = hooks.HookDecisionKind;
pub const HookDecision = hooks.HookDecision;
pub const HookConfig = hooks.HookConfig;
pub const HookTransport = hooks.HookTransport;
pub const HookSocketGuard = hooks.HookSocketGuard;
pub const HookRunContext = hooks.HookRunContext;
pub const expandEnvVars = hooks.expandEnvVars;
pub const runHookEventStructured = hooks.runHookEventStructured;
pub const runHookEventStructuredWithContext = hooks.runHookEventStructuredWithContext;

test "3-tier microbenchmark: Tier-1 NOFORK vs Tier-3 PersistentShell vs cold bash" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "bench");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const sample_path = try std.fmt.allocPrint(gpa, "{s}/sample.txt", .{tmp_root});
    defer gpa.free(sample_path);
    {
        const f = try process.createFileAuto(io, sample_path, .{ .truncate = true });
        defer f.close(io);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        for (1..101) |i| {
            const line = try std.fmt.allocPrint(gpa, "line {d:0>3}: the quick brown fox jumps over the lazy dog\n", .{i});
            defer gpa.free(line);
            try buf.appendSlice(gpa, line);
        }
        try f.writeStreamingAll(io, buf.items);
    }

    var base_env = try std.testing.environ.createMap(gpa);
    defer base_env.deinit();

    const iters: usize = 20;

    // 1. Tier-1 NOFORK (`nl -ba sample.txt | sed -n '20,30p'`)
    const t1_start = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        var r = (try nofork.tryRunNoFork(gpa, io, .{
            .command = "nl -ba sample.txt | sed -n '20,30p'",
            .cwd = tmp_root,
        })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "    20\tline 020:") != null);
    }
    const t1_us = @divFloor(t1_start.untilNow(io, .awake).nanoseconds, @as(i96, iters) * 1000);

    // 2. Tier-2 Direct `posix_spawn` bypass (`uname -s` in `.fast` mode)
    const t2_out = try std.fmt.allocPrint(gpa, "{s}/t2.txt", .{tmp_root});
    defer gpa.free(t2_out);
    // Warm up once
    {
        var warm2 = try runBash(gpa, io, .{
            .command = "uname -s",
            .workdir = tmp_root,
            .output_file_path = t2_out,
            .session_dir = tmp_root,
            .timeout_s = 10,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer warm2.deinit(gpa);
    }
    const t2_iters: usize = 10;
    const t2_start = std.Io.Clock.awake.now(io);
    for (0..t2_iters) |_| {
        var r = try runBash(gpa, io, .{
            .command = "uname -s",
            .workdir = tmp_root,
            .output_file_path = t2_out,
            .session_dir = tmp_root,
            .timeout_s = 10,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(i32, 0), r.exit_code);
    }
    const t2_us = @divFloor(t2_start.untilNow(io, .awake).nanoseconds, @as(i96, t2_iters) * 1000);

    // 3. Tier-3 PersistentShell warm command (forced through Bash co-process via `true;` prefix)
    var sh = PersistentShell.init(gpa, io, tmp_root, tmp_root, null, &base_env);
    defer sh.deinit();
    // Warm up co-process once
    {
        var warm = try sh.run(gpa, "true", "", 10, null);
        defer warm.deinit(gpa);
    }
    const t3_start = std.Io.Clock.awake.now(io);
    for (0..iters) |_| {
        var r = try sh.run(gpa, "true; printf 'ok\\n'", "", 10, null);
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("ok\n", r.output);
    }
    const t3_us = @divFloor(t3_start.untilNow(io, .awake).nanoseconds, @as(i96, iters) * 1000);

    // 4. Cold one-shot Bash (`shell_mode = .fast` forced through Bash via `true;`)
    const cold_out = try std.fmt.allocPrint(gpa, "{s}/cold.txt", .{tmp_root});
    defer gpa.free(cold_out);
    const cold_iters: usize = 5;
    const cold_start = std.Io.Clock.awake.now(io);
    for (0..cold_iters) |_| {
        var r = try runBash(gpa, io, .{
            .command = "true; nl -ba sample.txt | sed -n '20,30p'",
            .workdir = tmp_root,
            .output_file_path = cold_out,
            .session_dir = tmp_root,
            .timeout_s = 10,
            .shell_mode = .fast,
            .base_environ = &base_env,
        });
        defer r.deinit(gpa);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "    20\tline 020:") != null);
    }
    const cold_us = @divFloor(cold_start.untilNow(io, .awake).nanoseconds, @as(i96, cold_iters) * 1000);

    // Sanity ordering: Tier-1 NOFORK (zero fork/exec, ~40 us) is decisively faster than cold Bash,
    // even under noisy Debug-mode CI compilation contention. Tier-2 and Tier-3 are functionally
    // verified above (and timed in `tests/seams_e2e.py` under ReleaseFast).
    _ = t2_us;
    _ = t3_us;
    try std.testing.expect(t1_us < cold_us);
}

test {
    std.testing.refAllDecls(@This());
    _ = process;
    _ = persistent;
    _ = nofork;
    _ = hooks;
}
