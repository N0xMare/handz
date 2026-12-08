const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const cli = @import("cli.zig");

pub const panic = if (!builtin.is_test and builtin.mode != .debug)
    std.debug.simple_panic
else
    std.debug.FullPanic(std.debug.defaultPanic);

fn disabledSurface(io: std.Io, cmd: []const u8) !u8 {
    var buf: [256]u8 = undefined;
    var w: std.Io.File.Writer = .init(.stderr(), io, &buf);
    try w.interface.print("hz: subcommand '{s}' is disabled in this build (rebuild with `-Dsurfaces=all` or include '{s}').\n", .{ cmd, cmd });
    try w.interface.flush();
    return 2;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const environ_map = init.environ_map;

    const argv = try init.minimal.args.toSlice(arena);
    const args = if (argv.len > 1) argv[1..] else &.{};

    if (args.len == 0) {
        var buf: [2048]u8 = undefined;
        var w: std.Io.File.Writer = .init(.stdout(), io, &buf);
        try cli.printUsage(&w.interface);
        try w.interface.flush();
        return 0;
    }

    // Check top-level subcommands first
    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        var buf: [128]u8 = undefined;
        var w: std.Io.File.Writer = .init(.stdout(), io, &buf);
        try w.interface.print("hz {s}\n", .{core.version});
        try w.interface.flush();
        return 0;
    }
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        var buf: [4096]u8 = undefined;
        var w: std.Io.File.Writer = .init(.stdout(), io, &buf);
        try cli.printUsage(&w.interface);
        try w.interface.flush();
        return 0;
    }
    if (std.mem.eql(u8, cmd, "login")) {
        return try cli.cmdLogin(gpa, io, environ_map, args[1..]);
    }
    if (std.mem.eql(u8, cmd, "logout")) {
        return try cli.cmdLogout(gpa, io, environ_map, args[1..]);
    }
    if (std.mem.eql(u8, cmd, "status")) {
        return try cli.cmdStatus(gpa, io, environ_map);
    }
    if (std.mem.eql(u8, cmd, "sessions")) {
        return try cli.cmdSessions(gpa, io, environ_map, args[1..]);
    }
    if (std.mem.eql(u8, cmd, "trace")) {
        return try cli.cmdTrace(gpa, io, environ_map, args[1..]);
    }
    if (std.mem.eql(u8, cmd, "serve")) {
        if (comptime !build_options.enable_serve) return try disabledSurface(io, cmd);
        return try @import("server.zig").cmdServe(gpa, io, environ_map, args[1..]);
    }
    if (std.mem.eql(u8, cmd, "acp")) {
        if (comptime !build_options.enable_acp) return try disabledSurface(io, cmd);
        return try @import("acp.zig").cmdAcp(gpa, io, environ_map, args[1..]);
    }
    if (std.mem.eql(u8, cmd, "mcp-serve")) {
        if (comptime !build_options.enable_mcp_serve) return try disabledSurface(io, cmd);
        return try @import("mcp_serve.zig").cmdMcpServe(gpa, io, environ_map, args[1..]);
    }
    if (std.mem.eql(u8, cmd, "mcp")) {
        if (comptime !build_options.enable_mcp_client) return try disabledSurface(io, cmd);
        return try @import("mcp_client.zig").cmdMcp(gpa, io, environ_map, args[1..]);
    }
    if (std.mem.eql(u8, cmd, "rpc")) {
        if (comptime !build_options.enable_rpc) return try disabledSurface(io, cmd);
        return try @import("rpc.zig").cmdRpc(gpa, io, environ_map);
    }
    if (std.mem.eql(u8, cmd, "run")) {
        var flags = try parseRunFlags(arena, args[1..]);
        if (flags.session_dir == null) {
            flags.session_dir = environ_map.get("HANDZ_SESSION");
        }
        if (flags.session_dir == null) {
            var buf: [256]u8 = undefined;
            var w: std.Io.File.Writer = .init(.stderr(), io, &buf);
            try w.interface.writeAll("hz run requires --session DIR or $HANDZ_SESSION.\n");
            try w.interface.flush();
            return 2;
        }
        return try cli.cmdRunTask(gpa, io, environ_map, flags);
    }

    // Default: task execution (`hz "task"` or `hz -p "task"`)
    const flags = try parseRunFlags(arena, args);
    return try cli.cmdRunTask(gpa, io, environ_map, flags);
}

fn parseRunFlags(arena: std.mem.Allocator, args: []const []const u8) !cli.RunFlags {
    var flags = cli.RunFlags{};
    var headers: std.ArrayList(cli.HeaderKV) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--print")) and i + 1 < args.len) {
            i += 1;
            flags.task = args[i];
        } else if (std.mem.eql(u8, a, "--json")) {
            flags.as_json = true;
        } else if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--continue")) {
            flags.cont = true;
        } else if (std.mem.eql(u8, a, "--resume")) {
            if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                i += 1;
                flags.resume_id = args[i];
            } else {
                flags.resume_latest = true;
            }
        } else if (std.mem.eql(u8, a, "--fork") or std.mem.eql(u8, a, "--fork-session")) {
            flags.fork = true;
        } else if (std.mem.eql(u8, a, "--session") and i + 1 < args.len) {
            i += 1;
            flags.session_dir = args[i];
        } else if (std.mem.eql(u8, a, "--model") and i + 1 < args.len) {
            i += 1;
            flags.overrides.model = args[i];
        } else if (std.mem.eql(u8, a, "--effort") and i + 1 < args.len) {
            i += 1;
            flags.overrides.effort = args[i];
        } else if (std.mem.eql(u8, a, "--speed") and i + 1 < args.len) {
            i += 1;
            flags.overrides.speed = args[i];
        } else if (std.mem.eql(u8, a, "--service-tier") and i + 1 < args.len) {
            i += 1;
            flags.overrides.service_tier = args[i];
        } else if (std.mem.eql(u8, a, "--provider") and i + 1 < args.len) {
            i += 1;
            flags.overrides.provider = args[i];
        } else if (std.mem.eql(u8, a, "--api-base") and i + 1 < args.len) {
            i += 1;
            flags.overrides.api_base = args[i];
        } else if (std.mem.eql(u8, a, "--api-key-env") and i + 1 < args.len) {
            i += 1;
            flags.overrides.api_key_env = args[i];
        } else if (std.mem.eql(u8, a, "--auth") and i + 1 < args.len) {
            i += 1;
            flags.overrides.auth_mode = args[i];
        } else if (std.mem.eql(u8, a, "--shell-mode") and i + 1 < args.len) {
            i += 1;
            flags.overrides.shell_mode = args[i];
        } else if (std.mem.eql(u8, a, "--persist") and i + 1 < args.len) {
            i += 1;
            flags.overrides.persist_mode = args[i];
        } else if (std.mem.eql(u8, a, "--ws") and i + 1 < args.len) {
            i += 1;
            flags.overrides.ws_mode = args[i];
        } else if (std.mem.eql(u8, a, "--no-ws")) {
            flags.overrides.ws_mode = "off";
        } else if (std.mem.eql(u8, a, "--parallel-tools") and i + 1 < args.len) {
            i += 1;
            const parsed = std.fmt.parseInt(u32, args[i], 10) catch 1;
            flags.overrides.parallel_tools = @intCast(std.math.clamp(parsed, 1, 8));
        } else if ((std.mem.eql(u8, a, "--max-tokens") or std.mem.eql(u8, a, "--max-output-tokens")) and i + 1 < args.len) {
            i += 1;
            if (std.fmt.parseInt(u64, args[i], 10)) |parsed| {
                if (parsed > 0) flags.overrides.max_output_tokens = parsed;
            } else |_| {}
        } else if (std.mem.eql(u8, a, "--engine-plugin") and i + 1 < args.len) {
            i += 1;
            flags.overrides.engine_plugin = args[i];
        } else if (std.mem.eql(u8, a, "--engine-config") and i + 1 < args.len) {
            i += 1;
            flags.overrides.engine_config = args[i];
        } else if (std.mem.eql(u8, a, "--no-stream")) {
            flags.overrides.no_stream = true;
        } else if (std.mem.eql(u8, a, "--steerable")) {
            flags.overrides.steerable = true;
        } else if (std.mem.eql(u8, a, "--no-project-instructions")) {
            flags.overrides.no_project_instructions = true;
        } else if (std.mem.eql(u8, a, "--header") and i + 1 < args.len) {
            i += 1;
            const raw = args[i];
            if (std.mem.indexOfScalar(u8, raw, ':')) |colon| {
                const k = std.mem.trim(u8, raw[0..colon], " \t");
                const v = std.mem.trim(u8, raw[colon + 1 ..], " \t");
                if (k.len > 0) try headers.append(arena, .{ .name = k, .value = v });
            }
        } else if (!std.mem.startsWith(u8, a, "-") and flags.task == null) {
            flags.task = a;
        }
    }
    flags.overrides.headers = headers.items;
    return flags;
}

test "cli flag parsing handles positional task, headers, resume, and shell-mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][]const u8{
        "fix tests",
        "--model",
        "qwen4",
        "--provider",
        "openai-chat",
        "--api-base",
        "unix:///tmp/qw.sock",
        "--shell-mode",
        "fast",
        "--header",
        "X-Colab-Token: abc123",
        "--json",
    };
    const f = try parseRunFlags(arena.allocator(), &argv);
    try std.testing.expectEqualStrings("fix tests", f.task.?);
    try std.testing.expectEqualStrings("qwen4", f.overrides.model.?);
    try std.testing.expectEqualStrings("unix:///tmp/qw.sock", f.overrides.api_base.?);
    try std.testing.expectEqualStrings("fast", f.overrides.shell_mode.?);
    try std.testing.expect(f.as_json);
    try std.testing.expectEqual(@as(usize, 1), f.overrides.headers.len);
    try std.testing.expectEqualStrings("X-Colab-Token", f.overrides.headers[0].name);
    try std.testing.expectEqualStrings("abc123", f.overrides.headers[0].value);
}

test "cli flag parsing handles persist, ws, no-ws, parallel-tools clamping, engine-plugin, and persistent shell-mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const argv = [_][]const u8{
        "-p",
        "run checks",
        "--persist",
        "ephemeral",
        "--ws",
        "on",
        "--no-ws",
        "--parallel-tools",
        "42",
        "--max-tokens",
        "8192",
        "--shell-mode",
        "persistent",
        "--engine-plugin",
        "/tmp/libmock_engine_plugin.dylib",
        "--engine-config",
        "{\"delay_ms\":10}",
    };
    const f = try parseRunFlags(arena.allocator(), &argv);
    try std.testing.expectEqualStrings("run checks", f.task.?);
    try std.testing.expectEqualStrings("ephemeral", f.overrides.persist_mode.?);
    try std.testing.expectEqualStrings("off", f.overrides.ws_mode.?);
    try std.testing.expectEqual(@as(u8, 8), f.overrides.parallel_tools.?);
    try std.testing.expectEqual(@as(u64, 8192), f.overrides.max_output_tokens.?);
    try std.testing.expectEqualStrings("persistent", f.overrides.shell_mode.?);
    try std.testing.expectEqualStrings("/tmp/libmock_engine_plugin.dylib", f.overrides.engine_plugin.?);
    try std.testing.expectEqualStrings("{\"delay_ms\":10}", f.overrides.engine_config.?);

    const low_argv = [_][]const u8{ "hi", "--parallel-tools", "0", "--ws", "auto" };
    const f_low = try parseRunFlags(arena.allocator(), &low_argv);
    try std.testing.expectEqual(@as(u8, 1), f_low.overrides.parallel_tools.?);
    try std.testing.expectEqualStrings("auto", f_low.overrides.ws_mode.?);
}

test {
    std.testing.refAllDecls(@This());
    _ = cli;
    if (comptime build_options.enable_rpc) _ = @import("rpc.zig");
    if (comptime build_options.enable_serve) _ = @import("server.zig");
    if (comptime build_options.enable_acp) _ = @import("acp.zig");
    if (comptime build_options.enable_mcp_serve) _ = @import("mcp_serve.zig");
    if (comptime build_options.enable_mcp_client) _ = @import("mcp_client.zig");
}
