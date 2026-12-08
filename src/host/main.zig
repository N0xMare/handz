const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const cli = @import("cli.zig");
pub const signal_guard = @import("signal_guard.zig");
pub const stdio_rpc = @import("stdio_rpc.zig");

pub const panic = if (!builtin.is_test and builtin.mode != .debug)
    std.debug.simple_panic
else
    std.debug.FullPanic(std.debug.defaultPanic);

// Disable Zig's default 256 KiB per-thread TLS signal stack (`__thread_bss` / `.tbss`):
// `signal_guard.zig` does not use `SA_ONSTACK`, saving ~16+ MiB in `hz serve` at 64 conns.
pub const std_options: std.Options = .{
    .signal_stack_size = null,
};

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
    if (std.mem.eql(u8, cmd, "attach")) {
        return try cli.cmdAttach(gpa, io, environ_map, args[1..]);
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
        var parse_err_msg: ?[]const u8 = null;
        var flags = parseRunFlagsDetailed(arena, args[1..], &parse_err_msg) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            try printParseError(io, parse_err_msg orelse @errorName(err));
            return 2;
        };
        if (flags.show_help) {
            var buf: [4096]u8 = undefined;
            var w: std.Io.File.Writer = .init(.stdout(), io, &buf);
            try cli.printUsage(&w.interface);
            try w.interface.flush();
            return 0;
        }
        if (flags.session_dir == null) {
            if (environ_map.get("HANDZ_SESSION")) |v| {
                if (v.len > 0) flags.session_dir = v;
            }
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
    var parse_err_msg: ?[]const u8 = null;
    const flags = parseRunFlagsDetailed(arena, args, &parse_err_msg) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try printParseError(io, parse_err_msg orelse @errorName(err));
        return 2;
    };
    if (flags.show_help) {
        var buf: [4096]u8 = undefined;
        var w: std.Io.File.Writer = .init(.stdout(), io, &buf);
        try cli.printUsage(&w.interface);
        try w.interface.flush();
        return 0;
    }
    return try cli.cmdRunTask(gpa, io, environ_map, flags);
}

const ParseRunFlagsError = error{
    UnknownFlag,
    MissingValue,
    InvalidValue,
    UnexpectedPositional,
    OutOfMemory,
};

fn printParseError(io: std.Io, msg: []const u8) !void {
    var buf: [512]u8 = undefined;
    var w: std.Io.File.Writer = .init(.stderr(), io, &buf);
    try w.interface.print("hz: {s}\nRun `hz --help` for usage.\n", .{msg});
    try w.interface.flush();
}

fn failParse(
    arena: std.mem.Allocator,
    err_msg_out: ?*?[]const u8,
    err: ParseRunFlagsError,
    comptime fmt: []const u8,
    fmt_args: anytype,
) ParseRunFlagsError {
    if (err_msg_out) |out| {
        if (std.fmt.allocPrint(arena, fmt, fmt_args)) |s| {
            out.* = s;
        } else |_| {
            out.* = null;
        }
    }
    return err;
}

fn requireFlagValue(
    arena: std.mem.Allocator,
    args: []const []const u8,
    i: *usize,
    flag: []const u8,
    err_msg_out: ?*?[]const u8,
) ParseRunFlagsError![]const u8 {
    if (i.* + 1 >= args.len) {
        return failParse(arena, err_msg_out, error.MissingValue, "option '{s}' requires a value", .{flag});
    }
    i.* += 1;
    return args[i.*];
}

fn parseEffortValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "off")) return "off";
    if (std.ascii.eqlIgnoreCase(raw, "low")) return "low";
    if (std.ascii.eqlIgnoreCase(raw, "medium")) return "medium";
    if (std.ascii.eqlIgnoreCase(raw, "high")) return "high";
    if (std.ascii.eqlIgnoreCase(raw, "xhigh")) return "xhigh";
    if (std.ascii.eqlIgnoreCase(raw, "max")) return "max";
    return null;
}

fn parseAuthValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "auto")) return "auto";
    if (std.ascii.eqlIgnoreCase(raw, "chatgpt")) return "chatgpt";
    if (std.ascii.eqlIgnoreCase(raw, "api_key") or std.ascii.eqlIgnoreCase(raw, "api-key")) return "api_key";
    if (std.ascii.eqlIgnoreCase(raw, "none")) return "none";
    return null;
}

fn parseShellModeValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "fast")) return "fast";
    if (std.ascii.eqlIgnoreCase(raw, "login")) return "login";
    if (std.ascii.eqlIgnoreCase(raw, "persistent")) return "persistent";
    return null;
}

fn parsePersistModeValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "durable")) return "durable";
    if (std.ascii.eqlIgnoreCase(raw, "fast")) return "fast";
    if (std.ascii.eqlIgnoreCase(raw, "ephemeral")) return "ephemeral";
    return null;
}

fn parseWsModeValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "auto")) return "auto";
    if (std.ascii.eqlIgnoreCase(raw, "on")) return "on";
    if (std.ascii.eqlIgnoreCase(raw, "off")) return "off";
    return null;
}

fn parseRunFlags(arena: std.mem.Allocator, args: []const []const u8) ParseRunFlagsError!cli.RunFlags {
    return parseRunFlagsDetailed(arena, args, null);
}

fn parseRunFlagsDetailed(
    arena: std.mem.Allocator,
    args: []const []const u8,
    err_msg_out: ?*?[]const u8,
) ParseRunFlagsError!cli.RunFlags {
    var flags = cli.RunFlags{};
    var headers: std.ArrayList(cli.HeaderKV) = .empty;
    var end_of_opts = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_of_opts and std.mem.eql(u8, a, "--")) {
            end_of_opts = true;
            continue;
        }
        if (!end_of_opts and std.mem.startsWith(u8, a, "-") and !std.mem.eql(u8, a, "-")) {
            if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                flags.show_help = true;
            } else if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--print")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                if (flags.task != null) {
                    return failParse(arena, err_msg_out, error.UnexpectedPositional, "option '{s}' conflicts with already-specified task", .{a});
                }
                flags.task = val;
            } else if (std.mem.eql(u8, a, "--json")) {
                flags.as_json = true;
            } else if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--continue")) {
                flags.cont = true;
            } else if (std.mem.eql(u8, a, "--resume")) {
                if (i + 1 < args.len and !std.mem.startsWith(u8, args[i + 1], "-")) {
                    if (args[i + 1].len == 0) {
                        return failParse(arena, err_msg_out, error.InvalidValue, "invalid --resume value '' (expected non-empty session ID)", .{});
                    }
                    i += 1;
                    flags.resume_id = args[i];
                } else {
                    flags.resume_latest = true;
                }
            } else if (std.mem.eql(u8, a, "--fork") or std.mem.eql(u8, a, "--fork-session")) {
                flags.fork = true;
            } else if (std.mem.eql(u8, a, "--session")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                if (val.len == 0) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "option '--session' requires a non-empty directory path", .{});
                }
                flags.session_dir = val;
            } else if (std.mem.eql(u8, a, "--model")) {
                flags.overrides.model = try requireFlagValue(arena, args, &i, a, err_msg_out);
            } else if (std.mem.eql(u8, a, "--effort")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                flags.overrides.effort = parseEffortValue(val) orelse
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --effort value '{s}' (expected off|low|medium|high|xhigh|max)", .{val});
            } else if (std.mem.eql(u8, a, "--speed")) {
                flags.overrides.speed = try requireFlagValue(arena, args, &i, a, err_msg_out);
            } else if (std.mem.eql(u8, a, "--service-tier")) {
                flags.overrides.service_tier = try requireFlagValue(arena, args, &i, a, err_msg_out);
            } else if (std.mem.eql(u8, a, "--provider")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                if (!cli.isKnownProviderName(val)) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "unknown --provider value '{s}' (expected openai-responses|anthropic|openai-chat|openai|openrouter|gemini|google|cerebras)", .{val});
                }
                flags.overrides.provider = val;
            } else if (std.mem.eql(u8, a, "--api-base")) {
                flags.overrides.api_base = try requireFlagValue(arena, args, &i, a, err_msg_out);
            } else if (std.mem.eql(u8, a, "--api-key-env")) {
                flags.overrides.api_key_env = try requireFlagValue(arena, args, &i, a, err_msg_out);
            } else if (std.mem.eql(u8, a, "--auth")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                flags.overrides.auth_mode = parseAuthValue(val) orelse
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --auth value '{s}' (expected auto|chatgpt|api_key|api-key|none)", .{val});
            } else if (std.mem.eql(u8, a, "--shell-mode")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                flags.overrides.shell_mode = parseShellModeValue(val) orelse
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --shell-mode value '{s}' (expected fast|login|persistent)", .{val});
            } else if (std.mem.eql(u8, a, "--persist")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                flags.overrides.persist_mode = parsePersistModeValue(val) orelse
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --persist value '{s}' (expected durable|fast|ephemeral)", .{val});
            } else if (std.mem.eql(u8, a, "--ws")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                flags.overrides.ws_mode = parseWsModeValue(val) orelse
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --ws value '{s}' (expected auto|on|off)", .{val});
            } else if (std.mem.eql(u8, a, "--no-ws")) {
                flags.overrides.ws_mode = "off";
            } else if (std.mem.eql(u8, a, "--parallel-tools")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                const parsed = std.fmt.parseInt(u32, val, 10) catch
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --parallel-tools value '{s}' (expected integer in 1..8)", .{val});
                if (parsed < 1 or parsed > 8) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --parallel-tools value '{s}' (expected integer in 1..8)", .{val});
                }
                flags.overrides.parallel_tools = @intCast(parsed);
            } else if (std.mem.eql(u8, a, "--max-tokens") or std.mem.eql(u8, a, "--max-output-tokens")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                const parsed = std.fmt.parseInt(u64, val, 10) catch
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid {s} value '{s}' (expected integer >= 1)", .{ a, val });
                if (parsed < 1) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid {s} value '{s}' (expected integer >= 1)", .{ a, val });
                }
                flags.overrides.max_output_tokens = @min(parsed, @as(u64, std.math.maxInt(i64)));
            } else if (std.mem.eql(u8, a, "--max-turns")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                const parsed = std.fmt.parseInt(u64, val, 10) catch
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --max-turns value '{s}' (expected integer >= 1)", .{val});
                if (parsed < 1) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --max-turns value '{s}' (expected integer >= 1)", .{val});
                }
                flags.overrides.max_turns = @min(parsed, @as(u64, std.math.maxInt(i64)));
            } else if (std.mem.eql(u8, a, "--max-cost")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                const parsed = std.fmt.parseFloat(f64, val) catch
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --max-cost value '{s}' (expected finite number > 0)", .{val});
                if (!std.math.isFinite(parsed) or parsed <= 0.0) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --max-cost value '{s}' (expected finite number > 0)", .{val});
                }
                flags.overrides.max_cost_usd = parsed;
            } else if (std.mem.eql(u8, a, "--bash-timeout")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                const parsed = std.fmt.parseInt(u64, val, 10) catch
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --bash-timeout value '{s}' (expected integer in 1..86400)", .{val});
                if (parsed < 1 or parsed > 86_400) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --bash-timeout value '{s}' (expected integer in 1..86400)", .{val});
                }
                flags.overrides.bash_timeout_s = @intCast(parsed);
            } else if (std.mem.eql(u8, a, "--context-window")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                const parsed = std.fmt.parseInt(u64, val, 10) catch
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --context-window value '{s}' (expected integer >= 1)", .{val});
                if (parsed < 1) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --context-window value '{s}' (expected integer >= 1)", .{val});
                }
                flags.overrides.context_window = @min(parsed, @as(u64, std.math.maxInt(i64)));
            } else if (std.mem.eql(u8, a, "--compaction")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                flags.overrides.compaction_mode = core.compaction.CompactionMode.fromString(val) orelse
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --compaction value '{s}' (expected auto|mask_only|mask-only|summarize|off)", .{val});
            } else if (std.mem.eql(u8, a, "--compaction-threshold")) {
                const val = try requireFlagValue(arena, args, &i, a, err_msg_out);
                const parsed = std.fmt.parseInt(u64, val, 10) catch
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --compaction-threshold value '{s}' (expected integer >= 1)", .{val});
                if (parsed < 1) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --compaction-threshold value '{s}' (expected integer >= 1)", .{val});
                }
                flags.overrides.compaction_threshold = @min(parsed, @as(u64, std.math.maxInt(i64)));
            } else if (std.mem.eql(u8, a, "--raw-output")) {
                flags.overrides.raw_output = true;
            } else if (std.mem.eql(u8, a, "--engine-plugin")) {
                flags.overrides.engine_plugin = try requireFlagValue(arena, args, &i, a, err_msg_out);
            } else if (std.mem.eql(u8, a, "--engine-config")) {
                flags.overrides.engine_config = try requireFlagValue(arena, args, &i, a, err_msg_out);
            } else if (std.mem.eql(u8, a, "--no-stream")) {
                flags.overrides.no_stream = true;
            } else if (std.mem.eql(u8, a, "--steerable")) {
                flags.overrides.steerable = true;
            } else if (std.mem.eql(u8, a, "--no-project-instructions")) {
                flags.overrides.no_project_instructions = true;
            } else if (std.mem.eql(u8, a, "--header")) {
                const raw = try requireFlagValue(arena, args, &i, a, err_msg_out);
                const colon = std.mem.indexOfScalar(u8, raw, ':') orelse
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --header value '{s}' (expected 'Name: Value')", .{raw});
                const k = std.mem.trim(u8, raw[0..colon], " \t");
                const v = std.mem.trim(u8, raw[colon + 1 ..], " \t");
                if (k.len == 0) {
                    return failParse(arena, err_msg_out, error.InvalidValue, "invalid --header value '{s}' (empty header name)", .{raw});
                }
                try headers.append(arena, .{ .name = k, .value = v });
            } else {
                return failParse(arena, err_msg_out, error.UnknownFlag, "unknown option '{s}'", .{a});
            }
        } else {
            if (flags.task != null) {
                return failParse(arena, err_msg_out, error.UnexpectedPositional, "unexpected positional argument '{s}' (task already specified)", .{a});
            }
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

test "cli flag parsing handles persist, ws, no-ws, parallel-tools bounds, engine-plugin, and persistent shell-mode" {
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
        "8",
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

    const low_argv = [_][]const u8{ "hi", "--parallel-tools", "1", "--ws", "auto" };
    const f_low = try parseRunFlags(arena.allocator(), &low_argv);
    try std.testing.expectEqual(@as(u8, 1), f_low.overrides.parallel_tools.?);
    try std.testing.expectEqualStrings("auto", f_low.overrides.ws_mode.?);

    // Out-of-range parallel-tools fails closed
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "hi", "--parallel-tools", "0" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "hi", "--parallel-tools", "9" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "hi", "--parallel-tools", "42" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "hi", "--parallel-tools", "abc" }));
}

test "cli flag parsing handles budget, compaction, bash-timeout bounds, context-window, and raw-output flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const argv = [_][]const u8{
        "budget task",
        "--max-turns",
        "20",
        "--max-cost",
        "1.75",
        "--bash-timeout",
        "86400",
        "--context-window",
        "131072",
        "--compaction",
        "mask-only",
        "--compaction-threshold",
        "64000",
        "--raw-output",
    };
    const f = try parseRunFlags(arena.allocator(), &argv);
    try std.testing.expectEqualStrings("budget task", f.task.?);
    try std.testing.expectEqual(@as(?u64, 20), f.overrides.max_turns);
    try std.testing.expectApproxEqAbs(@as(f64, 1.75), f.overrides.max_cost_usd.?, 1e-9);
    try std.testing.expectEqual(@as(?u32, 86_400), f.overrides.bash_timeout_s);
    try std.testing.expectEqual(@as(?u64, 131_072), f.overrides.context_window);
    try std.testing.expectEqual(@as(?core.compaction.CompactionMode, .mask_only), f.overrides.compaction_mode);
    try std.testing.expectEqual(@as(?u64, 64_000), f.overrides.compaction_threshold);
    try std.testing.expect(f.overrides.raw_output);

    // Invalid / out-of-range numeric and compaction values fail closed
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--max-turns", "0" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--max-turns", "abc" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--max-cost", "0" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--max-cost", "-2.0" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--max-cost", "nan" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--max-cost", "inf" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--bash-timeout", "0" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--bash-timeout", "86401" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--bash-timeout", "nope" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--context-window", "0" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--compaction", "bogus" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--compaction-threshold", "0" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(arena.allocator(), &.{ "edge", "--max-tokens", "0" }));

    // Huge u64 values above maxInt(i64) clamp safely so downstream @intCast(i64) never panics
    const huge_argv = [_][]const u8{
        "huge",
        "--max-tokens",
        "18446744073709551615",
        "--max-turns",
        "18446744073709551615",
        "--context-window",
        "18446744073709551615",
        "--compaction-threshold",
        "18446744073709551615",
    };
    const f_huge = try parseRunFlags(arena.allocator(), &huge_argv);
    const max_i64_u64: u64 = @intCast(std.math.maxInt(i64));
    try std.testing.expectEqual(@as(?u64, max_i64_u64), f_huge.overrides.max_output_tokens);
    try std.testing.expectEqual(@as(?u64, max_i64_u64), f_huge.overrides.max_turns);
    try std.testing.expectEqual(@as(?u64, max_i64_u64), f_huge.overrides.context_window);
    try std.testing.expectEqual(@as(?u64, max_i64_u64), f_huge.overrides.compaction_threshold);
}

test "cli flag parsing fails closed on unknown flags, missing values, invalid enums, extra positionals, and supports -- escape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Unknown flags (typos like --modle) fail closed with descriptive error
    {
        var err_msg: ?[]const u8 = null;
        try std.testing.expectError(error.UnknownFlag, parseRunFlagsDetailed(a, &.{ "task", "--modle", "gpt-6.2-sol" }, &err_msg));
        try std.testing.expect(err_msg != null);
        try std.testing.expect(std.mem.indexOf(u8, err_msg.?, "--modle") != null);
    }
    try std.testing.expectError(error.UnknownFlag, parseRunFlags(a, &.{"-z"}));

    // 2. Missing required value at end of args for every value-taking flag
    const value_flags = [_][]const u8{
        "-p",
        "--print",
        "--model",
        "--provider",
        "--api-base",
        "--api-key-env",
        "--auth",
        "--effort",
        "--speed",
        "--service-tier",
        "--ws",
        "--shell-mode",
        "--persist",
        "--parallel-tools",
        "--max-turns",
        "--max-cost",
        "--bash-timeout",
        "--context-window",
        "--compaction",
        "--compaction-threshold",
        "--max-tokens",
        "--max-output-tokens",
        "--header",
        "--session",
        "--engine-plugin",
        "--engine-config",
    };
    for (value_flags) |vf| {
        var err_msg: ?[]const u8 = null;
        try std.testing.expectError(error.MissingValue, parseRunFlagsDetailed(a, &.{vf}, &err_msg));
        try std.testing.expect(err_msg != null);
        try std.testing.expect(std.mem.indexOf(u8, err_msg.?, vf) != null);
    }

    // 3. Invalid enum values fail closed
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--shell-mode", "bogus" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--persist", "bogus" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--ws", "bogus" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--auth", "bogus" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--effort", "bogus" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--header", "NoColonHere" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--header", ": empty-key" }));

    // 4. Valid enum aliases normalize cleanly (`--auth api-key` -> `"api_key"`, `--effort xhigh`)
    {
        const f = try parseRunFlags(a, &.{ "t", "--auth", "api-key", "--effort", "xhigh", "--compaction", "summarize" });
        try std.testing.expectEqualStrings("api_key", f.overrides.auth_mode.?);
        try std.testing.expectEqualStrings("xhigh", f.overrides.effort.?);
        try std.testing.expectEqual(@as(?core.compaction.CompactionMode, .summarize), f.overrides.compaction_mode);
    }

    // 5. `--` stops option parsing so tasks starting with `-` work cleanly
    {
        const f = try parseRunFlags(a, &.{ "--model", "m1", "--", "-leading-dash-task" });
        try std.testing.expectEqualStrings("m1", f.overrides.model.?);
        try std.testing.expectEqualStrings("-leading-dash-task", f.task.?);
    }
    {
        const f = try parseRunFlags(a, &.{ "--", "--modle" });
        try std.testing.expectEqualStrings("--modle", f.task.?);
    }

    // 6. Bare `-` and `-p -` still work for stdin task
    {
        const f1 = try parseRunFlags(a, &.{"-"});
        try std.testing.expectEqualStrings("-", f1.task.?);
        const f2 = try parseRunFlags(a, &.{ "-p", "-" });
        try std.testing.expectEqualStrings("-", f2.task.?);
    }

    // 7. `--resume` handles optional ID cleanly (with ID + positional task, or bare before flags/end)
    {
        const f1 = try parseRunFlags(a, &.{ "--resume", "20261208-xyz", "follow up" });
        try std.testing.expectEqualStrings("20261208-xyz", f1.resume_id.?);
        try std.testing.expect(!f1.resume_latest);
        try std.testing.expectEqualStrings("follow up", f1.task.?);

        const f2 = try parseRunFlags(a, &.{ "--resume", "-p", "latest task" });
        try std.testing.expect(f2.resume_id == null);
        try std.testing.expect(f2.resume_latest);
        try std.testing.expectEqualStrings("latest task", f2.task.?);

        const f3 = try parseRunFlags(a, &.{"--resume"});
        try std.testing.expect(f3.resume_id == null);
        try std.testing.expect(f3.resume_latest);

        const f4 = try parseRunFlags(a, &.{ "--resume", "--", "-dash-task" });
        try std.testing.expect(f4.resume_id == null);
        try std.testing.expect(f4.resume_latest);
        try std.testing.expectEqualStrings("-dash-task", f4.task.?);
    }

    // 8. Extra unexpected positional arguments and conflicting duplicate tasks fail closed
    try std.testing.expectError(error.UnexpectedPositional, parseRunFlags(a, &.{ "first", "second" }));
    try std.testing.expectError(error.UnexpectedPositional, parseRunFlags(a, &.{ "-p", "first", "second" }));
    try std.testing.expectError(error.UnexpectedPositional, parseRunFlags(a, &.{ "first", "-p", "second" }));
    try std.testing.expectError(error.UnexpectedPositional, parseRunFlags(a, &.{ "-p", "first", "-p", "second" }));
    try std.testing.expectError(error.UnexpectedPositional, parseRunFlags(a, &.{ "--", "-a", "-b" }));

    // 9. Unknown --provider fails closed during CLI flag parsing
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--provider", "anthropci" }));
    try std.testing.expectError(error.InvalidValue, parseRunFlags(a, &.{ "t", "--provider", "" }));
}

test "cli flag parsing handles cross-provider --resume flags cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const argv = [_][]const u8{
        "--resume",
        "20261208-abc",
        "--provider",
        "cerebras",
        "--api-base",
        "https://api.cerebras.ai/v1",
        "--api-key-env",
        "CEREBRAS_API_KEY",
        "--auth",
        "api_key",
        "--no-stream",
        "--max-tokens",
        "4096",
        "--header",
        "X-Resume-Trace: ok:1",
        "-p",
        "continue work",
    };
    const f = try parseRunFlags(arena.allocator(), &argv);
    try std.testing.expectEqualStrings("20261208-abc", f.resume_id.?);
    try std.testing.expect(!f.resume_latest);
    try std.testing.expectEqualStrings("continue work", f.task.?);
    try std.testing.expectEqualStrings("cerebras", f.overrides.provider.?);
    try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", f.overrides.api_base.?);
    try std.testing.expectEqualStrings("CEREBRAS_API_KEY", f.overrides.api_key_env.?);
    try std.testing.expectEqualStrings("api_key", f.overrides.auth_mode.?);
    try std.testing.expect(f.overrides.no_stream);
    try std.testing.expectEqual(@as(?u64, 4096), f.overrides.max_output_tokens);
    try std.testing.expectEqual(@as(usize, 1), f.overrides.headers.len);
    try std.testing.expectEqualStrings("X-Resume-Trace", f.overrides.headers[0].name);
    try std.testing.expectEqualStrings("ok:1", f.overrides.headers[0].value);
}

test {
    std.testing.refAllDecls(@This());
    _ = cli;
    _ = signal_guard;
    _ = stdio_rpc;
    if (comptime build_options.enable_rpc) _ = @import("rpc.zig");
    if (comptime build_options.enable_serve) _ = @import("server.zig");
    if (comptime build_options.enable_acp) _ = @import("acp.zig");
    if (comptime build_options.enable_mcp_serve) _ = @import("mcp_serve.zig");
    if (comptime build_options.enable_mcp_client) _ = @import("mcp_client.zig");
}
