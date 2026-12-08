const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const native = @import("native");
const config = @import("config.zig");
const transport = @import("transport.zig");
const mux_mod = @import("mux.zig");
const daemon = @import("daemon.zig");
const batch = @import("batch.zig");
const signal_guard = @import("../signal_guard.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const Value = config.Value;
const store = native.store;
const ServerSpec = config.ServerSpec;
const NamedServer = config.NamedServer;
const RawKV = config.RawKV;
const McpClient = transport.McpClient;
const DaemonMux = mux_mod.DaemonMux;
const PersistentClient = daemon.PersistentClient;

// =============================================================================
// Public CLI Entry Point (`hz mcp ...`)
// =============================================================================

pub fn cmdMcp(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    signal_guard.ignoreSigPipeExecSafe();

    if (args.len > 0 and (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help"))) {
        printMcpUsage(io);
        return 0;
    }

    const action = if (args.len == 0) "list" else args[0];
    const sub_args = if (args.len > 1) args[1..] else &[_][]const u8{};

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    if (std.mem.eql(u8, action, "list")) {
        return cmdList(allocator, io, home, sub_args);
    }
    if (std.mem.eql(u8, action, "add")) {
        return cmdAdd(allocator, io, home, sub_args);
    }
    if (std.mem.eql(u8, action, "remove") or std.mem.eql(u8, action, "rm")) {
        return cmdRemove(allocator, io, home, sub_args);
    }
    if (std.mem.eql(u8, action, "tools")) {
        return cmdTools(allocator, io, home, environ_map, sub_args);
    }
    if (std.mem.eql(u8, action, "call")) {
        return cmdCall(allocator, io, home, environ_map, sub_args);
    }
    if (std.mem.eql(u8, action, "socket")) {
        return cmdSocket(allocator, io, home, environ_map, sub_args);
    }
    if (std.mem.eql(u8, action, "batch")) {
        return cmdBatch(allocator, io, home, environ_map, sub_args);
    }
    if (std.mem.eql(u8, action, "_daemon")) {
        return cmdDaemon(allocator, io, home, environ_map, sub_args);
    }

    const msg = try std.fmt.allocPrint(allocator, "Unknown mcp subcommand '{s}'. Run `hz mcp --help` for usage.\n", .{action});
    defer allocator.free(msg);
    config.writeStderr(io, msg);
    return 2;
}

fn printMcpUsage(io: Io) void {
    config.writeStdout(io,
        \\Usage:
        \\  hz mcp [list]                                   List configured MCP servers
        \\  hz mcp add NAME [options] [-- COMMAND [ARGS]]   Add or replace an MCP server
        \\  hz mcp remove NAME                              Remove an MCP server
        \\  hz mcp tools SERVER [TOOL] [--json] [--timeout S]
        \\  hz mcp call SERVER TOOL [JSON_ARGS | -] [--timeout S]
        \\  hz mcp socket SERVER [--timeout S]              Ensure warm AF_UNIX daemon and print socket path
        \\  hz mcp batch SERVER [--concurrency N] [--timeout S] [--no-daemon]
        \\                                                  Stream NDJSON tool calls in parallel from stdin
        \\
        \\Options for `add`:
        \\  --url URL          Streamable HTTP server URL
        \\  --header K=V       HTTP header (repeatable; supports ${VAR} expansion)
        \\  --env K=V          Stdio environment variable (repeatable; supports ${VAR})
        \\  --cwd DIR          Working directory for stdio server
        \\  --persistent       Keep stdio server warm behind an AF_UNIX daemon
        \\
    );
}

// =============================================================================
// Subcommand Implementations
// =============================================================================

/// Loads the existing `config.json` root object for read-modify-write under `config.lock`.
/// Returns `null` (after emitting a stderr error) if an existing non-empty `config.json`
/// contains invalid JSON or a non-object root, preventing accidental loss of user settings.
fn loadConfigRootForWrite(aa: Allocator, io: Io, home: []const u8) !?json_util.ObjectMap {
    const raw = (try store.loadSettingsRaw(aa, io, home)) orelse return .empty;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .empty;

    const parsed = json_util.parseLeaky(aa, trimmed) catch |err| {
        const msg = try std.fmt.allocPrint(aa, "config.json is not valid JSON ({s}); refusing to overwrite.\n", .{@errorName(err)});
        config.writeStderr(io, msg);
        return null;
    };
    if (parsed != .object) {
        config.writeStderr(io, "config.json root must be a JSON object; refusing to overwrite.\n");
        return null;
    }
    return parsed.object;
}

fn cmdList(allocator: Allocator, io: Io, home: []const u8, args: []const []const u8) !u8 {
    if (args.len > 0) {
        const msg = try std.fmt.allocPrint(allocator, "Unexpected argument '{s}'. Usage: hz mcp [list]\n", .{args[0]});
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return 2;
    }
    const servers = try config.loadConfiguredServers(allocator, io, home);
    defer config.freeNamedServers(allocator, servers);

    if (servers.len == 0) {
        config.writeStdout(
            io,
            "No MCP servers. Add one with `hz mcp add NAME -- COMMAND [ARGS...]` or `hz mcp add NAME --url URL`.\n",
        );
        return 0;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (servers) |*s| {
        const desc = try s.spec.describeAlloc(allocator);
        defer allocator.free(desc);
        const tag = if (s.spec.persistent and s.spec.url == null) " (persistent)" else "";
        const line = try std.fmt.allocPrint(allocator, "{s}  {s}{s}\n", .{ s.name, desc, tag });
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    }
    config.writeStdout(io, out.items);
    return 0;
}

fn cmdAdd(allocator: Allocator, io: Io, home: []const u8, args: []const []const u8) !u8 {
    var name_opt: ?[]const u8 = null;
    var url_opt: ?[]const u8 = null;
    var cwd_opt: ?[]const u8 = null;
    var persistent = false;
    var env_pairs: std.ArrayList(RawKV) = .empty;
    defer env_pairs.deinit(allocator);
    var header_pairs: std.ArrayList(RawKV) = .empty;
    defer header_pairs.deinit(allocator);
    var cmd_argv: []const []const u8 = &.{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            cmd_argv = args[i + 1 ..];
            break;
        } else if (std.mem.eql(u8, a, "--url")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--url requires a value.\n");
                return 2;
            }
            i += 1;
            url_opt = args[i];
        } else if (std.mem.startsWith(u8, a, "--url=")) {
            url_opt = a["--url=".len..];
        } else if (std.mem.eql(u8, a, "--cwd")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--cwd requires a value.\n");
                return 2;
            }
            i += 1;
            cwd_opt = args[i];
        } else if (std.mem.startsWith(u8, a, "--cwd=")) {
            cwd_opt = a["--cwd=".len..];
        } else if (std.mem.eql(u8, a, "--header")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--header requires NAME=VALUE.\n");
                return 2;
            }
            i += 1;
            const kv = config.parseKvArg(args[i]) orelse {
                const msg = try std.fmt.allocPrint(allocator, "'{s}' is not NAME=VALUE.\n", .{args[i]});
                defer allocator.free(msg);
                config.writeStderr(io, msg);
                return 2;
            };
            try header_pairs.append(allocator, kv);
        } else if (std.mem.startsWith(u8, a, "--header=")) {
            const raw_kv = a["--header=".len..];
            const kv = config.parseKvArg(raw_kv) orelse {
                const msg = try std.fmt.allocPrint(allocator, "'{s}' is not NAME=VALUE.\n", .{raw_kv});
                defer allocator.free(msg);
                config.writeStderr(io, msg);
                return 2;
            };
            try header_pairs.append(allocator, kv);
        } else if (std.mem.eql(u8, a, "--env")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--env requires NAME=VALUE.\n");
                return 2;
            }
            i += 1;
            const kv = config.parseKvArg(args[i]) orelse {
                const msg = try std.fmt.allocPrint(allocator, "'{s}' is not NAME=VALUE.\n", .{args[i]});
                defer allocator.free(msg);
                config.writeStderr(io, msg);
                return 2;
            };
            try env_pairs.append(allocator, kv);
        } else if (std.mem.startsWith(u8, a, "--env=")) {
            const raw_kv = a["--env=".len..];
            const kv = config.parseKvArg(raw_kv) orelse {
                const msg = try std.fmt.allocPrint(allocator, "'{s}' is not NAME=VALUE.\n", .{raw_kv});
                defer allocator.free(msg);
                config.writeStderr(io, msg);
                return 2;
            };
            try env_pairs.append(allocator, kv);
        } else if (std.mem.eql(u8, a, "--persistent")) {
            persistent = true;
        } else if (!std.mem.startsWith(u8, a, "-") and name_opt == null) {
            name_opt = a;
        } else {
            const msg = try std.fmt.allocPrint(allocator, "Unexpected argument '{s}'.\n", .{a});
            defer allocator.free(msg);
            config.writeStderr(io, msg);
            return 2;
        }
    }

    const name = name_opt orelse {
        config.writeStderr(io, "Usage: hz mcp add NAME [--url URL | -- COMMAND [ARGS...]]\n");
        return 2;
    };

    if (!config.isValidServerName(name)) {
        config.writeStderr(io, "A server's name is letters, digits, `_`, `.` and `-`.\n");
        return 2;
    }

    const has_url = url_opt != null and url_opt.?.len > 0;
    const has_cmd = cmd_argv.len > 0;
    if (has_url == has_cmd) {
        config.writeStderr(io, "Give either --url URL or, after `--`, the command that starts the server.\n");
        return 2;
    }

    // Lock config.lock, read config.json, update mcp_servers[name], write atomically.
    const lock_path = try std.fmt.allocPrint(allocator, "{s}/config.lock", .{std.mem.trimEnd(u8, home, "/")});
    defer allocator.free(lock_path);
    var lk = try store.FileLock.acquire(io, lock_path);
    defer lk.release();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var root_obj = (try loadConfigRootForWrite(aa, io, home)) orelse return 1;

    var servers_obj: json_util.ObjectMap = .empty;
    if (root_obj.get("mcp_servers")) |existing| {
        if (existing == .object) servers_obj = existing.object;
    }

    var spec_obj: json_util.ObjectMap = .empty;
    if (has_url) {
        try json_util.putString(aa, &spec_obj, "url", url_opt.?);
        if (header_pairs.items.len > 0) {
            var hdrs_obj: json_util.ObjectMap = .empty;
            for (header_pairs.items) |kv| {
                try json_util.putString(aa, &hdrs_obj, kv.key, kv.value);
            }
            try json_util.putValue(aa, &spec_obj, "headers", .{ .object = hdrs_obj });
        }
    } else {
        try json_util.putString(aa, &spec_obj, "command", cmd_argv[0]);
        var args_arr = json_util.Array.init(aa);
        for (cmd_argv[1..]) |ca| {
            try args_arr.append(.{ .string = try aa.dupe(u8, ca) });
        }
        try json_util.putValue(aa, &spec_obj, "args", .{ .array = args_arr });
        if (cwd_opt) |c| {
            if (c.len > 0) try json_util.putString(aa, &spec_obj, "cwd", c);
        }
        if (env_pairs.items.len > 0) {
            var env_obj: json_util.ObjectMap = .empty;
            for (env_pairs.items) |kv| {
                try json_util.putString(aa, &env_obj, kv.key, kv.value);
            }
            try json_util.putValue(aa, &spec_obj, "env", .{ .object = env_obj });
        }
        if (persistent) {
            try json_util.putBool(aa, &spec_obj, "persistent", true);
        }
    }

    try json_util.putValue(aa, &servers_obj, name, .{ .object = spec_obj });
    try json_util.putValue(aa, &root_obj, "mcp_servers", .{ .object = servers_obj });

    const encoded = try json_util.stringifyPretty(aa, Value{ .object = root_obj });
    const with_nl = try std.fmt.allocPrint(aa, "{s}\n", .{encoded});
    const cfg_path = try store.settingsPath(allocator, home);
    defer allocator.free(cfg_path);
    try store.writeFileAtomic(allocator, io, cfg_path, with_nl, false);

    // Format confirmation summary
    var desc_buf: std.ArrayList(u8) = .empty;
    defer desc_buf.deinit(allocator);
    if (has_url) {
        try desc_buf.appendSlice(allocator, url_opt.?);
    } else {
        for (cmd_argv, 0..) |tok, idx| {
            if (idx > 0) try desc_buf.append(allocator, ' ');
            try desc_buf.appendSlice(allocator, tok);
        }
    }

    const msg = try std.fmt.allocPrint(
        allocator,
        "Added {s}: {s}\nNew sessions are told about it; `hz mcp tools {s}` checks that it answers.\n",
        .{ name, desc_buf.items, name },
    );
    defer allocator.free(msg);
    config.writeStdout(io, msg);
    return 0;
}

fn cmdRemove(allocator: Allocator, io: Io, home: []const u8, args: []const []const u8) !u8 {
    if (args.len != 1 or args[0].len == 0) {
        config.writeStderr(io, "Usage: hz mcp remove NAME\n");
        return 2;
    }
    const name = args[0];

    const lock_path = try std.fmt.allocPrint(allocator, "{s}/config.lock", .{std.mem.trimEnd(u8, home, "/")});
    defer allocator.free(lock_path);
    var lk = try store.FileLock.acquire(io, lock_path);
    defer lk.release();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var root_obj = (try loadConfigRootForWrite(aa, io, home)) orelse return 1;

    var servers_obj: json_util.ObjectMap = .empty;
    if (root_obj.get("mcp_servers")) |existing| {
        if (existing == .object) servers_obj = existing.object;
    }

    if (!servers_obj.contains(name)) {
        const msg = try std.fmt.allocPrint(allocator, "No MCP server is called '{s}'.\n", .{name});
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return 1;
    }

    var next_servers: json_util.ObjectMap = .empty;
    var it = servers_obj.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, name)) continue;
        try next_servers.put(aa, e.key_ptr.*, e.value_ptr.*);
    }
    try json_util.putValue(aa, &root_obj, "mcp_servers", .{ .object = next_servers });

    const encoded = try json_util.stringifyPretty(aa, Value{ .object = root_obj });
    const with_nl = try std.fmt.allocPrint(aa, "{s}\n", .{encoded});
    const cfg_path = try store.settingsPath(allocator, home);
    defer allocator.free(cfg_path);
    try store.writeFileAtomic(allocator, io, cfg_path, with_nl, false);

    const msg = try std.fmt.allocPrint(allocator, "Removed {s}.\n", .{name});
    defer allocator.free(msg);
    config.writeStdout(io, msg);
    return 0;
}

fn cmdTools(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    var server_opt: ?[]const u8 = null;
    var tool_opt: ?[]const u8 = null;
    var as_json = false;
    var timeout_s: f64 = config.DEFAULT_TIMEOUT_S;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, a, "--timeout")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--timeout requires seconds.\n");
                return 2;
            }
            i += 1;
            timeout_s = config.parseTimeout(args[i]) orelse {
                config.writeStderr(io, "Invalid --timeout value.\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, a, "--timeout=")) {
            timeout_s = config.parseTimeout(a["--timeout=".len..]) orelse {
                config.writeStderr(io, "Invalid --timeout value.\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, a, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "Unknown option '{s}'.\n", .{a});
            defer allocator.free(msg);
            config.writeStderr(io, msg);
            return 2;
        } else if (server_opt == null) {
            server_opt = a;
        } else if (tool_opt == null) {
            tool_opt = a;
        } else {
            config.writeStderr(io, "Usage: hz mcp tools SERVER [TOOL] [--json] [--timeout S]\n");
            return 2;
        }
    }

    const server_name = server_opt orelse {
        config.writeStderr(io, "Usage: hz mcp tools SERVER [TOOL] [--json] [--timeout S]\n");
        return 2;
    };

    const servers = try config.loadConfiguredServers(allocator, io, home);
    defer config.freeNamedServers(allocator, servers);

    const spec = config.findServer(servers, server_name) orelse {
        try printUnknownServerError(allocator, io, server_name, servers);
        return 2;
    };

    var err_detail: ?[]u8 = null;
    defer if (err_detail) |d| allocator.free(d);

    var tools_parsed = fetchToolsForSpec(allocator, io, home, server_name, spec, environ_map, timeout_s, &err_detail) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "{s}: {s}\n", .{ server_name, err_detail orelse @errorName(err) });
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return 1;
    };
    defer tools_parsed.deinit();

    const tools_slice: []const Value = if (tools_parsed.value == .array) tools_parsed.value.array.items else &.{};

    if (as_json) {
        const encoded = try json_util.stringifyPretty(allocator, tools_parsed.value);
        defer allocator.free(encoded);
        const with_nl = try std.fmt.allocPrint(allocator, "{s}\n", .{encoded});
        defer allocator.free(with_nl);
        config.writeStdout(io, with_nl);
        return 0;
    }

    if (tool_opt) |wanted_tool| {
        for (tools_slice) |t| {
            const tname = json_util.getString(t, "name") orelse continue;
            if (std.mem.eql(u8, tname, wanted_tool)) {
                const desc = std.mem.trim(u8, json_util.getString(t, "description") orelse "", " \t\r\n");
                const schema_val = if (t == .object) (t.object.get("inputSchema") orelse json_util.newObject()) else json_util.newObject();
                const schema_str = try json_util.stringifyPretty(allocator, schema_val);
                defer allocator.free(schema_str);
                const out = try std.fmt.allocPrint(allocator, "{s}\n{s}\n\nInput schema:\n{s}\n", .{ tname, desc, schema_str });
                defer allocator.free(out);
                config.writeStdout(io, out);
                return 0;
            }
        }
        var names_buf: std.ArrayList(u8) = .empty;
        defer names_buf.deinit(allocator);
        for (tools_slice, 0..) |t, idx| {
            const tname = json_util.getString(t, "name") orelse continue;
            if (idx > 0) try names_buf.appendSlice(allocator, ", ");
            try names_buf.appendSlice(allocator, tname);
        }
        const msg = try std.fmt.allocPrint(
            allocator,
            "{s} has no tool '{s}'; it has: {s}.\n",
            .{ server_name, wanted_tool, names_buf.items },
        );
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return 1;
    }

    if (tools_slice.len == 0) {
        const msg = try std.fmt.allocPrint(allocator, "{s} offers no tools.\n", .{server_name});
        defer allocator.free(msg);
        config.writeStdout(io, msg);
        return 0;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (tools_slice) |t| {
        const tname = json_util.getString(t, "name") orelse continue;
        const desc_trimmed = std.mem.trim(u8, json_util.getString(t, "description") orelse "", " \t\r\n");
        const first_line = if (std.mem.indexOfAny(u8, desc_trimmed, "\r\n")) |nl|
            desc_trimmed[0..nl]
        else
            desc_trimmed;
        const cap = config.utf8PrefixBytes(first_line, 160);
        const line = try std.fmt.allocPrint(allocator, "{s}  {s}\n", .{ tname, first_line[0..cap] });
        defer allocator.free(line);
        try out.appendSlice(allocator, line);
    }
    config.writeStdout(io, out.items);
    return 0;
}

fn cmdCall(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    var server_opt: ?[]const u8 = null;
    var tool_opt: ?[]const u8 = null;
    var raw_args_opt: ?[]const u8 = null;
    var timeout_s: f64 = config.DEFAULT_TIMEOUT_S;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--timeout")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--timeout requires seconds.\n");
                return 2;
            }
            i += 1;
            timeout_s = config.parseTimeout(args[i]) orelse {
                config.writeStderr(io, "Invalid --timeout value.\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, a, "--timeout=")) {
            timeout_s = config.parseTimeout(a["--timeout=".len..]) orelse {
                config.writeStderr(io, "Invalid --timeout value.\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, a, "--")) {
            const msg = try std.fmt.allocPrint(allocator, "Unknown option '{s}'.\n", .{a});
            defer allocator.free(msg);
            config.writeStderr(io, msg);
            return 2;
        } else if (server_opt == null) {
            server_opt = a;
        } else if (tool_opt == null) {
            tool_opt = a;
        } else if (raw_args_opt == null) {
            raw_args_opt = a;
        } else {
            config.writeStderr(io, "Usage: hz mcp call SERVER TOOL [JSON_ARGS | -] [--timeout S]\n");
            return 2;
        }
    }

    const server_name = server_opt orelse {
        config.writeStderr(io, "Usage: hz mcp call SERVER TOOL [JSON_ARGS | -] [--timeout S]\n");
        return 2;
    };
    const tool_name = tool_opt orelse {
        config.writeStderr(io, "Usage: hz mcp call SERVER TOOL [JSON_ARGS | -] [--timeout S]\n");
        return 2;
    };

    const servers = try config.loadConfiguredServers(allocator, io, home);
    defer config.freeNamedServers(allocator, servers);

    const spec = config.findServer(servers, server_name) orelse {
        try printUnknownServerError(allocator, io, server_name, servers);
        return 2;
    };

    var owned_stdin: ?[]u8 = null;
    defer if (owned_stdin) |s| allocator.free(s);

    const args_text: []const u8 = if (raw_args_opt) |ra| blk: {
        if (std.mem.eql(u8, ra, "-")) {
            owned_stdin = config.readStdinAll(allocator, io) catch |err| switch (err) {
                error.StreamTooLong => {
                    config.writeStderr(io, "Arguments read from stdin exceeded maximum allowed size.\n");
                    return 2;
                },
                else => return err,
            };
            break :blk owned_stdin.?;
        }
        break :blk ra;
    } else "{}";

    const trimmed_args = std.mem.trim(u8, args_text, " \t\r\n");
    const parse_src = if (trimmed_args.len == 0) "{}" else trimmed_args;
    var parsed_args = json_util.parse(allocator, parse_src) catch {
        config.writeStderr(io, "The arguments are not valid JSON.\n");
        return 2;
    };
    defer parsed_args.deinit();

    if (parsed_args.value != .object) {
        config.writeStderr(io, "The arguments must be a JSON object, e.g. '{\"path\": \"README.md\"}'.\n");
        return 2;
    }

    var err_detail: ?[]u8 = null;
    defer if (err_detail) |d| allocator.free(d);

    var result_parsed = callToolForSpec(
        allocator,
        io,
        home,
        server_name,
        spec,
        environ_map,
        timeout_s,
        tool_name,
        parsed_args.value,
        &err_detail,
    ) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "{s}: {s}\n", .{ server_name, err_detail orelse @errorName(err) });
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return 1;
    };
    defer result_parsed.deinit();

    const formatted = try config.formatToolResult(allocator, result_parsed.value);
    defer allocator.free(formatted);
    const with_nl = try std.fmt.allocPrint(allocator, "{s}\n", .{formatted});
    defer allocator.free(with_nl);
    config.writeStdout(io, with_nl);

    const is_err = json_util.getBool(result_parsed.value, "isError") orelse false;
    return if (is_err) 1 else 0;
}

fn cmdSocket(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    var server_opt: ?[]const u8 = null;
    var timeout_s: f64 = config.DEFAULT_TIMEOUT_S;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--timeout")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--timeout requires seconds.\n");
                return 2;
            }
            i += 1;
            timeout_s = config.parseTimeout(args[i]) orelse {
                config.writeStderr(io, "Invalid --timeout value.\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, a, "--timeout=")) {
            timeout_s = config.parseTimeout(a["--timeout=".len..]) orelse {
                config.writeStderr(io, "Invalid --timeout value.\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, a, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "Unknown option '{s}'.\n", .{a});
            defer allocator.free(msg);
            config.writeStderr(io, msg);
            return 2;
        } else if (server_opt == null) {
            server_opt = a;
        } else {
            config.writeStderr(io, "Usage: hz mcp socket SERVER [--timeout S]\n");
            return 2;
        }
    }

    const server_name = server_opt orelse {
        config.writeStderr(io, "Usage: hz mcp socket SERVER [--timeout S]\n");
        return 2;
    };

    const servers = try config.loadConfiguredServers(allocator, io, home);
    defer config.freeNamedServers(allocator, servers);

    const spec = config.findServer(servers, server_name) orelse {
        try printUnknownServerError(allocator, io, server_name, servers);
        return 2;
    };

    var pc = try PersistentClient.init(allocator, io, home, server_name, spec, environ_map, timeout_s);
    defer pc.deinit();

    pc.ensureDaemon() catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "{s}: {s}\n", .{ server_name, pc.last_error orelse @errorName(err) });
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return 1;
    };

    const line = try std.fmt.allocPrint(allocator, "{s}\n", .{pc.sock_path});
    defer allocator.free(line);
    config.writeStdout(io, line);
    return 0;
}

fn cmdBatch(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    var server_opt: ?[]const u8 = null;
    var concurrency: usize = config.DEFAULT_BATCH_CONCURRENCY;
    var timeout_s: f64 = config.DEFAULT_TIMEOUT_S;
    var use_daemon = true;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--concurrency")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--concurrency requires an integer.\n");
                return 2;
            }
            i += 1;
            const raw_n = std.fmt.parseInt(i64, args[i], 10) catch {
                config.writeStderr(io, "Invalid --concurrency value.\n");
                return 2;
            };
            concurrency = @intCast(std.math.clamp(raw_n, 1, @as(i64, @intCast(config.MAX_BATCH_CONCURRENCY))));
        } else if (std.mem.startsWith(u8, a, "--concurrency=")) {
            const raw_n = std.fmt.parseInt(i64, a["--concurrency=".len..], 10) catch {
                config.writeStderr(io, "Invalid --concurrency value.\n");
                return 2;
            };
            concurrency = @intCast(std.math.clamp(raw_n, 1, @as(i64, @intCast(config.MAX_BATCH_CONCURRENCY))));
        } else if (std.mem.eql(u8, a, "--timeout")) {
            if (i + 1 >= args.len) {
                config.writeStderr(io, "--timeout requires seconds.\n");
                return 2;
            }
            i += 1;
            timeout_s = config.parseTimeout(args[i]) orelse {
                config.writeStderr(io, "Invalid --timeout value.\n");
                return 2;
            };
        } else if (std.mem.startsWith(u8, a, "--timeout=")) {
            timeout_s = config.parseTimeout(a["--timeout=".len..]) orelse {
                config.writeStderr(io, "Invalid --timeout value.\n");
                return 2;
            };
        } else if (std.mem.eql(u8, a, "--no-daemon")) {
            use_daemon = false;
        } else if (std.mem.startsWith(u8, a, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "Unknown option '{s}'.\n", .{a});
            defer allocator.free(msg);
            config.writeStderr(io, msg);
            return 2;
        } else if (server_opt == null) {
            server_opt = a;
        } else {
            config.writeStderr(io, "Usage: hz mcp batch SERVER [--concurrency N] [--timeout S] [--no-daemon]\n");
            return 2;
        }
    }

    const server_name = server_opt orelse {
        config.writeStderr(io, "Usage: hz mcp batch SERVER [--concurrency N] [--timeout S] [--no-daemon]\n");
        return 2;
    };

    const servers = try config.loadConfiguredServers(allocator, io, home);
    defer config.freeNamedServers(allocator, servers);

    const spec = config.findServer(servers, server_name) orelse {
        try printUnknownServerError(allocator, io, server_name, servers);
        return 2;
    };

    const input_override: ?[]const u8 = if (builtin.is_test) config.test_stdin_data else null;

    if (use_daemon) {
        var pc = try PersistentClient.init(allocator, io, home, server_name, spec, environ_map, timeout_s);
        defer pc.deinit();

        pc.ensureDaemon() catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "{s}: {s}\n", .{ server_name, pc.last_error orelse @errorName(err) });
            defer allocator.free(msg);
            config.writeStderr(io, msg);
            return 1;
        };

        batch.runBatch(allocator, io, .{ .socket = pc.sock_path }, input_override, concurrency, timeout_s, null) catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "{s}: batch failed ({s})\n", .{ server_name, @errorName(err) });
            defer allocator.free(msg);
            config.writeStderr(io, msg);
            return 1;
        };
        return 0;
    }

    var err_detail: ?[]u8 = null;
    defer if (err_detail) |d| allocator.free(d);

    const mux = DaemonMux.create(allocator, io, server_name, spec, environ_map, timeout_s, &err_detail) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "{s}: {s}\n", .{ server_name, err_detail orelse @errorName(err) });
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return 1;
    };
    defer mux.destroy();

    batch.runBatch(allocator, io, .{ .direct = mux }, input_override, concurrency, timeout_s, null) catch |err| {
        const msg = try std.fmt.allocPrint(allocator, "{s}: batch failed ({s})\n", .{ server_name, @errorName(err) });
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return 1;
    };
    return 0;
}

fn cmdDaemon(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    var server_opt: ?[]const u8 = null;
    var idle_s: f64 = config.DAEMON_IDLE_S;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--idle") and i + 1 < args.len) {
            i += 1;
            idle_s = config.parseTimeout(args[i]) orelse config.DAEMON_IDLE_S;
        } else if (std.mem.startsWith(u8, a, "--idle=")) {
            idle_s = config.parseTimeout(a["--idle=".len..]) orelse config.DAEMON_IDLE_S;
        } else if (server_opt == null) {
            server_opt = a;
        }
    }

    const server_name = server_opt orelse {
        config.writeStderr(io, "Usage: hz mcp _daemon SERVER\n");
        return 2;
    };

    const servers = try config.loadConfiguredServers(allocator, io, home);
    defer config.freeNamedServers(allocator, servers);

    const spec = config.findServer(servers, server_name) orelse {
        try printUnknownServerError(allocator, io, server_name, servers);
        return 2;
    };
    if (spec.url == null and spec.command == null) {
        config.writeStderr(io, "Server configuration has neither url nor command.\n");
        return 2;
    }

    return daemon.serveDaemon(allocator, io, home, server_name, spec, environ_map, idle_s);
}

fn printUnknownServerError(allocator: Allocator, io: Io, name: []const u8, servers: []const NamedServer) !void {
    if (servers.len == 0) {
        const msg = try std.fmt.allocPrint(
            allocator,
            "No MCP server is called '{s}'; none is set up (`hz mcp add`).\n",
            .{name},
        );
        defer allocator.free(msg);
        config.writeStderr(io, msg);
        return;
    }
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(allocator);
    for (servers, 0..) |s, idx| {
        if (idx > 0) try list.appendSlice(allocator, ", ");
        try list.appendSlice(allocator, s.name);
    }
    const msg = try std.fmt.allocPrint(
        allocator,
        "No MCP server is called '{s}'; there are: {s}.\n",
        .{ name, list.items },
    );
    defer allocator.free(msg);
    config.writeStderr(io, msg);
}

fn fetchToolsForSpec(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    server_name: []const u8,
    spec: *const ServerSpec,
    environ_map: ?*const std.process.Environ.Map,
    timeout_s: f64,
    err_detail: *?[]u8,
) !std.json.Parsed(Value) {
    if (spec.persistent and spec.url == null) {
        var pc = try PersistentClient.init(allocator, io, home, server_name, spec, environ_map, timeout_s);
        defer pc.deinit();
        pc.ensureDaemon() catch |err| {
            if (pc.last_error) |e| err_detail.* = allocator.dupe(u8, e) catch null;
            return err;
        };
        return pc.listTools(allocator) catch |err| {
            if (pc.last_error) |e| err_detail.* = allocator.dupe(u8, e) catch null;
            return err;
        };
    }

    var client = McpClient.init(allocator, io, server_name, spec, environ_map, timeout_s) catch |err| {
        const desc = spec.describeAlloc(allocator) catch null;
        defer if (desc) |d| allocator.free(d);
        if (desc) |d| {
            err_detail.* = std.fmt.allocPrint(allocator, "could not start `{s}` ({s})", .{ d, @errorName(err) }) catch null;
        }
        return err;
    };
    defer client.deinit();
    client.initialize() catch |err| {
        if (client.last_error) |e| err_detail.* = allocator.dupe(u8, e) catch null;
        return err;
    };
    return client.listTools(allocator) catch |err| {
        if (client.last_error) |e| err_detail.* = allocator.dupe(u8, e) catch null;
        return err;
    };
}

fn callToolForSpec(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    server_name: []const u8,
    spec: *const ServerSpec,
    environ_map: ?*const std.process.Environ.Map,
    timeout_s: f64,
    tool_name: []const u8,
    arguments: Value,
    err_detail: *?[]u8,
) !std.json.Parsed(Value) {
    if (spec.persistent and spec.url == null) {
        var pc = try PersistentClient.init(allocator, io, home, server_name, spec, environ_map, timeout_s);
        defer pc.deinit();
        pc.ensureDaemon() catch |err| {
            if (pc.last_error) |e| err_detail.* = allocator.dupe(u8, e) catch null;
            return err;
        };
        return pc.callTool(allocator, tool_name, arguments) catch |err| {
            if (pc.last_error) |e| err_detail.* = allocator.dupe(u8, e) catch null;
            return err;
        };
    }

    var client = McpClient.init(allocator, io, server_name, spec, environ_map, timeout_s) catch |err| {
        const desc = spec.describeAlloc(allocator) catch null;
        defer if (desc) |d| allocator.free(d);
        if (desc) |d| {
            err_detail.* = std.fmt.allocPrint(allocator, "could not start `{s}` ({s})", .{ d, @errorName(err) }) catch null;
        }
        return err;
    };
    defer client.deinit();
    client.initialize() catch |err| {
        if (client.last_error) |e| err_detail.* = allocator.dupe(u8, e) catch null;
        return err;
    };
    return client.callTool(allocator, tool_name, arguments) catch |err| {
        if (client.last_error) |e| err_detail.* = allocator.dupe(u8, e) catch null;
        return err;
    };
}

// =============================================================================
// Unit Tests
// =============================================================================

test "cmdMcp add/remove persists unexpanded ${VAR} atomically in config.json" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-cfg-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("HANDZ_HOME", tmp_home);
    try env_map.put("MY_SECRET", "super-secret-value");

    // Pre-populate another setting to ensure add/remove preserves unrelated keys
    try store.saveSetting(gpa, io, tmp_home, "model", .{ .string = "gpt-test" });

    // Invalid names rejected
    try std.testing.expectEqual(@as(u8, 2), try cmdMcp(gpa, io, &env_map, &.{ "add", "-bad", "--url", "https://example.com/mcp" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcp(gpa, io, &env_map, &.{ "add", ".bad", "--url", "https://example.com/mcp" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcp(gpa, io, &env_map, &.{ "add", "bad/name", "--url", "https://example.com/mcp" }));

    // Add stdio server with --env and --persistent
    const rc1 = try cmdMcp(gpa, io, &env_map, &.{
        "add",
        "local_files",
        "--env",
        "API_TOKEN=${MY_SECRET}",
        "--persistent",
        "--",
        "/bin/sh",
        "-c",
        "cat",
    });
    try std.testing.expectEqual(@as(u8, 0), rc1);

    // Add HTTP server with --header
    const rc2 = try cmdMcp(gpa, io, &env_map, &.{
        "add",
        "remote.docs",
        "--url",
        "https://example.com/mcp",
        "--header",
        "Authorization=Bearer ${MY_SECRET}",
    });
    try std.testing.expectEqual(@as(u8, 0), rc2);

    // Verify raw config.json never expanded ${MY_SECRET} and preserved unrelated settings
    const raw = (try store.loadSettingsRaw(gpa, io, tmp_home)).?;
    defer gpa.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, "${MY_SECRET}") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "super-secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\"model\": \"gpt-test\"") != null);

    // Verify loaded servers
    const servers = try config.loadConfiguredServers(gpa, io, tmp_home);
    defer config.freeNamedServers(gpa, servers);
    try std.testing.expectEqual(@as(usize, 2), servers.len);
    const local_spec = config.findServer(servers, "local_files").?;
    try std.testing.expect(local_spec.persistent);
    try std.testing.expectEqualStrings("/bin/sh", local_spec.command.?);

    // Remove one server and check missing remove returns 1
    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{ "remove", "local_files" }));
    try std.testing.expectEqual(@as(u8, 1), try cmdMcp(gpa, io, &env_map, &.{ "remove", "local_files" }));
}

test "cmdMcp end-to-end tools and call exit codes (0 on ok, 1 on isError, 2 on invalid JSON)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-mcp-e2e-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    const srv_script =
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18"}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"ok_tool","description":"Succeeds","inputSchema":{"type":"object"}},{"name":"err_tool","description":"Fails"}]}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/call"'*'"name":"ok_tool"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"all good"}],"isError":false}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/call"'*'"name":"err_tool"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"bad input"}],"isError":true}}\n' "$id"
        \\      ;;
        \\  esac
        \\done
    ;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();
    try env_map.put("HANDZ_HOME", tmp_home);

    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{ "add", "e2e", "--", "/bin/sh", "-c", srv_script }));
    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{ "tools", "e2e" }));
    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{ "tools", "e2e", "ok_tool" }));
    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{ "tools", "e2e", "--json" }));
    try std.testing.expectEqual(@as(u8, 1), try cmdMcp(gpa, io, &env_map, &.{ "tools", "e2e", "missing_tool" }));
    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{ "call", "e2e", "ok_tool", "{}" }));
    try std.testing.expectEqual(@as(u8, 1), try cmdMcp(gpa, io, &env_map, &.{ "call", "e2e", "err_tool", "{}" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcp(gpa, io, &env_map, &.{ "call", "e2e", "ok_tool", "not-json" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcp(gpa, io, &env_map, &.{ "call", "e2e", "ok_tool", "[1,2]" }));
}

test "hz mcp socket warms 0600 AF_UNIX daemon, prints socket path, and serves direct sockCall" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_home = try std.fmt.allocPrint(gpa, "/tmp/hz-sock-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_home);
        gpa.free(tmp_home);
    }

    const greet_script =
        \\while IFS= read -r line; do
        \\  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18"}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/list"'*)
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"greet","description":"Greet caller"}]}}\n' "$id"
        \\      ;;
        \\    *'"method":"tools/call"'*)
        \\      who=$(printf '%s' "$line" | sed -n 's/.*"who":"\([^"]*\)".*/\1/p')
        \\      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"hello:%s"}]}}\n' "$id" "$who"
        \\      ;;
        \\  esac
        \\done
    ;

    var env_map = try std.testing.environ.createMap(gpa);
    defer env_map.deinit();
    try env_map.put("HANDZ_HOME", tmp_home);

    // Non-persistent stdio server — `hz mcp socket` must still warm an AF_UNIX daemon for it.
    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{
        "add", "sock_srv", "--", "/bin/sh", "-c", greet_script,
    }));

    const SpawnerState = struct {
        alloc: Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
        thread: ?std.Thread = null,
        spawn_count: usize = 0,
        srv_name_buf: [64]u8 = undefined,
        srv_name_len: usize = 0,

        fn daemonMain(self: *@This()) void {
            const sname = self.srv_name_buf[0..self.srv_name_len];
            _ = cmdMcp(self.alloc, self.io, self.env, &.{ "_daemon", sname, "--idle", "15" }) catch {};
        }

        fn spawn(ctx_ptr: ?*anyopaque, srv_name: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            @memcpy(self.srv_name_buf[0..srv_name.len], srv_name);
            self.srv_name_len = srv_name.len;
            self.spawn_count += 1;
            self.thread = try std.Thread.spawn(.{}, daemonMain, .{self});
        }
    };

    var spawner = SpawnerState{
        .alloc = gpa,
        .io = io,
        .env = &env_map,
    };

    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(gpa);
    var stderr_buf: std.ArrayList(u8) = .empty;
    defer stderr_buf.deinit(gpa);

    config.test_stdout_buf = &stdout_buf;
    config.test_stderr_buf = &stderr_buf;
    config.test_io_alloc = gpa;
    config.test_daemon_spawner = SpawnerState.spawn;
    config.test_daemon_spawner_ctx = &spawner;
    defer {
        config.test_stdout_buf = null;
        config.test_stderr_buf = null;
        config.test_io_alloc = null;
        config.test_daemon_spawner = null;
        config.test_daemon_spawner_ctx = null;
    }

    var sock_path_owned: ?[]u8 = null;
    defer {
        if (sock_path_owned) |sp| {
            if (daemon.sockCall(gpa, io, sp, "{\"op\":\"stop\"}", 2.0, null)) |r_val| {
                var r = r_val;
                r.deinit();
            } else |_| {}
            gpa.free(sp);
        }
        if (spawner.thread) |th| th.join();
    }

    // CLI argument validation checks
    try std.testing.expectEqual(@as(u8, 2), try cmdMcp(gpa, io, &env_map, &.{"socket"}));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcp(gpa, io, &env_map, &.{ "socket", "unknown_srv" }));
    try std.testing.expectEqual(@as(u8, 2), try cmdMcp(gpa, io, &env_map, &.{ "socket", "sock_srv", "--timeout", "bad" }));

    // Cold `hz mcp socket` warms the daemon and prints its 0600 AF_UNIX path
    stdout_buf.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{ "socket", "sock_srv", "--timeout", "10" }));
    try std.testing.expectEqual(@as(usize, 1), spawner.spawn_count);

    const printed_path = std.mem.trim(u8, stdout_buf.items, " \t\r\n");
    try std.testing.expect(printed_path.len > 0);
    sock_path_owned = try gpa.dupe(u8, printed_path);

    // Verify 0600 permissions on printed AF_UNIX socket
    const st = try Io.Dir.cwd().statFile(io, printed_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);

    // Direct CodeMode `sockCall` against the printed socket succeeds (accepting `"args"` alias)
    {
        var call_resp = try daemon.sockCall(
            gpa,
            io,
            printed_path,
            "{\"op\":\"call\",\"tool\":\"greet\",\"args\":{\"who\":\"codemode\"}}",
            5.0,
            null,
        );
        defer call_resp.deinit();
        const res_val = call_resp.value.object.get("result").?;
        const txt = try config.formatToolResult(gpa, res_val);
        defer gpa.free(txt);
        try std.testing.expectEqualStrings("hello:codemode", txt);
    }

    // Second `hz mcp socket` reuses the warm daemon without spawning a second one
    stdout_buf.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), try cmdMcp(gpa, io, &env_map, &.{ "socket", "sock_srv" }));
    try std.testing.expectEqual(@as(usize, 1), spawner.spawn_count);
    try std.testing.expectEqualStrings(printed_path, std.mem.trim(u8, stdout_buf.items, " \t\r\n"));
}
