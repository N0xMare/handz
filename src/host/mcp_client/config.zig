const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");
const native = @import("native");
const http_server = @import("../http_server.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
pub const Value = json_util.Value;
const store = native.store;

pub const PROTOCOL_VERSION = "2025-06-18";
pub const CLIENT_NAME = "handz";
pub const CLIENT_VERSION = core.version;
pub const DEFAULT_TIMEOUT_S: f64 = 120.0;
pub const DAEMON_IDLE_S: f64 = 300.0;
pub const MAX_TOOLS_PAGES: usize = 50;
pub const MAX_CONCURRENT_CLIENTS: usize = 32;
pub const DEFAULT_BATCH_CONCURRENCY: usize = 8;
pub const MAX_BATCH_CONCURRENCY: usize = 32;

pub const MAX_PENDING_SLOTS: usize = 64;
pub const MAX_PENDING_SERVER_REPLIES: usize = 64;
pub const MAX_ERR_TAIL_BYTES: usize = 2048;
pub const MAX_LINE_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_HTTP_BODY_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_SOCKET_RESP_BYTES: usize = 64 * 1024 * 1024;

// =============================================================================
// Validation, ${VAR} Expansion & Server Configuration
// =============================================================================

/// Validates MCP server names against `[A-Za-z0-9][A-Za-z0-9_.-]*`.
pub fn isValidServerName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') {
            return false;
        }
    }
    return true;
}

fn isEnvVarStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isEnvVarCont(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isValidEnvVarName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!isEnvVarStart(name[0])) return false;
    for (name[1..]) |c| {
        if (!isEnvVarCont(c)) return false;
    }
    return true;
}

/// Expands `${VAR}` placeholders using `environ_map` (matching `\$\{([A-Za-z_][A-Za-z0-9_]*)\}`).
/// Unset variables expand to empty string; malformed `${...}` sequences are preserved verbatim.
pub fn expandEnvVars(
    allocator: Allocator,
    input: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '$' and i + 2 < input.len and input[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, input, i + 2, '}')) |close_idx| {
                const var_name = input[i + 2 .. close_idx];
                if (isValidEnvVarName(var_name)) {
                    if (environ_map) |em| {
                        if (em.get(var_name)) |val| {
                            try out.appendSlice(allocator, val);
                        }
                    }
                    i = close_idx + 1;
                    continue;
                }
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

pub const KV = struct {
    key: []u8,
    value: []u8,

    pub fn deinit(self: *KV, allocator: Allocator) void {
        allocator.free(self.key);
        allocator.free(self.value);
    }
};

pub const RawKV = struct {
    key: []const u8,
    value: []const u8,
};

pub fn parseKvArg(raw: []const u8) ?RawKV {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return null;
    if (eq == 0) return null;
    return .{ .key = raw[0..eq], .value = raw[eq + 1 ..] };
}

pub fn parseTimeout(s: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, s) catch return null;
    if (!std.math.isFinite(v) or v <= 0) return null;
    return v;
}

pub const ServerSpec = struct {
    url: ?[]u8 = null,
    command: ?[]u8 = null,
    args: [][]u8 = &.{},
    cwd: ?[]u8 = null,
    env: []KV = &.{},
    headers: []KV = &.{},
    persistent: bool = false,

    pub fn deinit(self: *ServerSpec, allocator: Allocator) void {
        if (self.url) |u| allocator.free(u);
        if (self.command) |c| allocator.free(c);
        for (self.args) |a| allocator.free(a);
        if (self.args.len > 0) allocator.free(self.args);
        if (self.cwd) |c| allocator.free(c);
        for (self.env) |*kv| kv.deinit(allocator);
        if (self.env.len > 0) allocator.free(self.env);
        for (self.headers) |*kv| kv.deinit(allocator);
        if (self.headers.len > 0) allocator.free(self.headers);
        self.* = .{};
    }

    pub fn fromJsonValue(allocator: Allocator, val: Value) !?ServerSpec {
        if (val != .object) return null;

        const url_raw = json_util.getString(val, "url");
        const cmd_raw = json_util.getString(val, "command");
        const has_url = url_raw != null and url_raw.?.len > 0;
        const has_cmd = cmd_raw != null and cmd_raw.?.len > 0;
        if (!has_url and !has_cmd) return null;

        var spec: ServerSpec = .{};
        errdefer spec.deinit(allocator);

        if (has_url) spec.url = try allocator.dupe(u8, url_raw.?);
        if (has_cmd) spec.command = try allocator.dupe(u8, cmd_raw.?);
        if (json_util.getString(val, "cwd")) |cwd| {
            if (cwd.len > 0) spec.cwd = try allocator.dupe(u8, cwd);
        }
        spec.persistent = json_util.getBool(val, "persistent") orelse false;

        if (json_util.getArray(val, "args")) |arr| {
            var list: std.ArrayList([]u8) = .empty;
            errdefer {
                for (list.items) |it| allocator.free(it);
                list.deinit(allocator);
            }
            for (arr) |item| {
                try list.append(allocator, try valueToStringAlloc(allocator, item));
            }
            spec.args = try list.toOwnedSlice(allocator);
        }

        if (json_util.getObject(val, "env")) |obj| {
            spec.env = try parseKvMap(allocator, obj);
        }
        if (json_util.getObject(val, "headers")) |obj| {
            spec.headers = try parseKvMap(allocator, obj);
        }

        return spec;
    }

    pub fn describeAlloc(self: *const ServerSpec, allocator: Allocator) ![]u8 {
        if (self.url) |u| return allocator.dupe(u8, u);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (self.command) |c| {
            try out.appendSlice(allocator, c);
        }
        for (self.args) |a| {
            if (out.items.len > 0) try out.append(allocator, ' ');
            try out.appendSlice(allocator, a);
        }
        return out.toOwnedSlice(allocator);
    }
};

pub const NamedServer = struct {
    name: []u8,
    spec: ServerSpec,

    pub fn deinit(self: *NamedServer, allocator: Allocator) void {
        allocator.free(self.name);
        self.spec.deinit(allocator);
    }
};

fn valueToStringAlloc(allocator: Allocator, val: Value) ![]u8 {
    return switch (val) {
        .string => |s| allocator.dupe(u8, s),
        .integer => |i| std.fmt.allocPrint(allocator, "{d}", .{i}),
        .float => |f| std.fmt.allocPrint(allocator, "{d}", .{f}),
        .number_string => |s| allocator.dupe(u8, s),
        .bool => |b| allocator.dupe(u8, if (b) "true" else "false"),
        .null => allocator.dupe(u8, ""),
        else => json_util.stringify(allocator, val),
    };
}

fn parseKvMap(allocator: Allocator, obj: json_util.ObjectMap) ![]KV {
    var list: std.ArrayList(KV) = .empty;
    errdefer {
        for (list.items) |*kv| kv.deinit(allocator);
        list.deinit(allocator);
    }
    var it = obj.iterator();
    while (it.next()) |e| {
        try list.append(allocator, .{
            .key = try allocator.dupe(u8, e.key_ptr.*),
            .value = try valueToStringAlloc(allocator, e.value_ptr.*),
        });
    }
    return list.toOwnedSlice(allocator);
}

pub fn loadConfiguredServers(allocator: Allocator, io: Io, home: []const u8) ![]NamedServer {
    const raw = (try store.loadSettingsRaw(allocator, io, home)) orelse return allocator.alloc(NamedServer, 0);
    defer allocator.free(raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return allocator.alloc(NamedServer, 0);

    var parsed = json_util.parse(allocator, trimmed) catch |err| {
        var wbuf: [256]u8 = undefined;
        if (std.fmt.bufPrint(&wbuf, "hz mcp: warning: failed to parse config.json ({s})\n", .{@errorName(err)})) |msg| {
            writeStderr(io, msg);
        } else |_| {}
        return allocator.alloc(NamedServer, 0);
    };
    defer parsed.deinit();

    const ms = json_util.getObject(parsed.value, "mcp_servers") orelse return allocator.alloc(NamedServer, 0);
    var out: std.ArrayList(NamedServer) = .empty;
    errdefer {
        for (out.items) |*s| s.deinit(allocator);
        out.deinit(allocator);
    }

    var it = ms.iterator();
    while (it.next()) |e| {
        if (try ServerSpec.fromJsonValue(allocator, e.value_ptr.*)) |spec| {
            try out.append(allocator, .{
                .name = try allocator.dupe(u8, e.key_ptr.*),
                .spec = spec,
            });
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeNamedServers(allocator: Allocator, servers: []NamedServer) void {
    for (servers) |*s| s.deinit(allocator);
    allocator.free(servers);
}

pub fn findServer(servers: []const NamedServer, name: []const u8) ?*const ServerSpec {
    for (servers) |*s| {
        if (std.mem.eql(u8, s.name, name)) return &s.spec;
    }
    return null;
}

// =============================================================================
// Tool Result Formatting & JSON-RPC Wire Helpers
// =============================================================================

/// Formats an MCP `tools/call` result object into clean human/model-readable text.
/// Handles `text`, `[image (mime)]`, `[audio (mime)]`, `resource.text`, `resource_link`,
/// and falls back to pretty-printed `structuredContent` when `content` yields no items.
pub fn formatToolResult(allocator: Allocator, result: Value) ![]u8 {
    var parts: std.ArrayList([]u8) = .empty;
    defer {
        for (parts.items) |p| allocator.free(p);
        parts.deinit(allocator);
    }

    if (json_util.getArray(result, "content")) |content| {
        for (content) |part| {
            if (part != .object) continue;
            const kind = json_util.getString(part, "type") orelse "";
            if (std.mem.eql(u8, kind, "text")) {
                try parts.append(allocator, try allocator.dupe(u8, json_util.getString(part, "text") orelse ""));
            } else if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "audio")) {
                const mime = json_util.getString(part, "mimeType") orelse "application/octet-stream";
                try parts.append(allocator, try std.fmt.allocPrint(allocator, "[{s} ({s})]", .{ kind, mime }));
            } else if (std.mem.eql(u8, kind, "resource")) {
                if (json_util.getObject(part, "resource")) |res_obj| {
                    const res_val = Value{ .object = res_obj };
                    if (json_util.getString(res_val, "text")) |rtxt| {
                        try parts.append(allocator, try allocator.dupe(u8, rtxt));
                    } else if (json_util.getString(res_val, "uri")) |uri| {
                        try parts.append(allocator, try std.fmt.allocPrint(allocator, "[resource {s}]", .{uri}));
                    } else {
                        try parts.append(allocator, try allocator.dupe(u8, "[resource]"));
                    }
                } else {
                    try parts.append(allocator, try json_util.stringify(allocator, part));
                }
            } else if (std.mem.eql(u8, kind, "resource_link")) {
                if (json_util.getString(part, "uri")) |uri| {
                    try parts.append(allocator, try std.fmt.allocPrint(allocator, "[resource {s}]", .{uri}));
                } else {
                    try parts.append(allocator, try allocator.dupe(u8, "[resource]"));
                }
            } else {
                try parts.append(allocator, try json_util.stringify(allocator, part));
            }
        }
    }

    if (parts.items.len == 0 and result == .object) {
        if (result.object.get("structuredContent")) |sc| {
            if (sc != .null) {
                try parts.append(allocator, try json_util.stringifyPretty(allocator, sc));
            }
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parts.items, 0..) |p, idx| {
        if (idx > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, p);
    }
    return out.toOwnedSlice(allocator);
}

pub fn encodeJsonRpcRequest(allocator: Allocator, id: i64, method: []const u8, params: ?Value) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var w = &out.writer;

    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{id});
    try std.json.Stringify.value(method, .{}, w);
    if (params) |p| {
        try w.writeAll(",\"params\":");
        try std.json.Stringify.value(p, .{}, w);
    }
    try w.writeByte('}');
    return out.toOwnedSlice();
}

pub fn encodeServerReply(allocator: Allocator, id_val: Value, is_ping: bool) ![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var w = &out.writer;

    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id_val, .{}, w);
    if (is_ping) {
        try w.writeAll(",\"result\":{}}");
    } else {
        try w.writeAll(",\"error\":{\"code\":-32601,\"message\":\"not supported by this client\"}}");
    }
    return out.toOwnedSlice();
}

pub fn setErrDetail(allocator: Allocator, err_detail: ?*?[]u8, msg: []const u8) void {
    const slot = err_detail orelse return;
    const dup = allocator.dupe(u8, msg) catch return;
    if (slot.*) |old| allocator.free(old);
    slot.* = dup;
}

pub fn setErrDetailOwned(allocator: Allocator, err_detail: ?*?[]u8, msg: []u8) void {
    const slot = err_detail orelse {
        allocator.free(msg);
        return;
    };
    if (slot.*) |old| allocator.free(old);
    slot.* = msg;
}

pub fn parseJsonRpcResult(allocator: Allocator, raw_json: []const u8, err_detail: ?*?[]u8) !std.json.Parsed(Value) {
    var msg = json_util.parse(allocator, raw_json) catch {
        setErrDetail(allocator, err_detail, "invalid JSON-RPC response from server");
        return error.McpProtocolError;
    };
    defer msg.deinit();

    if (msg.value != .object) {
        setErrDetail(allocator, err_detail, "JSON-RPC response was not an object");
        return error.McpProtocolError;
    }
    return extractJsonRpcResult(allocator, msg.value, err_detail);
}

pub fn extractJsonRpcResult(allocator: Allocator, msg_val: Value, err_detail: ?*?[]u8) !std.json.Parsed(Value) {
    if (msg_val.object.get("error")) |err_val| {
        if (err_val != .null) {
            const err_msg = if (err_val == .object and json_util.getString(err_val, "message") != null)
                try allocator.dupe(u8, json_util.getString(err_val, "message").?)
            else
                try json_util.stringify(allocator, err_val);
            setErrDetailOwned(allocator, err_detail, err_msg);
            return error.McpServerError;
        }
    }

    const res_val = msg_val.object.get("result") orelse json_util.newObject();
    const encoded = if (res_val == .object)
        try json_util.stringify(allocator, res_val)
    else
        try allocator.dupe(u8, "{}");
    defer allocator.free(encoded);

    return json_util.parse(allocator, encoded);
}

// =============================================================================
// Cross-Platform POSIX & I/O Helpers (aarch64-macos + x86_64-linux-none)
// =============================================================================

pub fn setSocketTimeout(fd: std.posix.socket_t, timeout_s: f64) void {
    if (timeout_s <= 0) return;
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    const clamped = @min(timeout_s, 3600.0);
    const total_us: i64 = @intFromFloat(@max(1000.0, clamped * 1_000_000.0));
    const tv: std.posix.timeval = .{
        .sec = @intCast(@divTrunc(total_us, 1_000_000)),
        .usec = @intCast(@mod(total_us, 1_000_000)),
    };
    // Best-effort socket timeout options; some socket types/platforms reject SO_RCVTIMEO/SO_SNDTIMEO.
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
}

pub fn getUid() u32 {
    if (builtin.link_libc) {
        return @intCast(std.c.getuid());
    } else if (builtin.os.tag == .linux) {
        return @intCast(std.os.linux.getuid());
    } else {
        return 0;
    }
}

pub fn tryWaitChildPosix(pid: std.posix.pid_t) ?u32 {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return null;
    var status: if (builtin.link_libc) c_int else i32 = 0;
    const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
    if (std.posix.errno(rc) != .SUCCESS) return null;
    if (rc == 0) return null;
    return @bitCast(status);
}

pub fn killProcessGroup(pid: std.posix.pid_t, sig: std.posix.SIG) void {
    if (pid <= 0) return;
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    std.posix.kill(-pid, sig) catch {
        // Fallback to direct pid signal; ignore ESRCH if process already exited.
        std.posix.kill(pid, sig) catch {};
    };
}

pub fn cloneOrFallbackEnv(
    allocator: Allocator,
    io: Io,
    base_environ: ?*const std.process.Environ.Map,
) !std.process.Environ.Map {
    var env_map = std.process.Environ.Map.init(allocator);
    errdefer env_map.deinit();

    if (base_environ) |bm| {
        const keys = bm.keys();
        const vals = bm.values();
        for (keys, vals) |k, v| {
            if (std.process.Environ.Map.validateKeyForPut(k)) {
                try env_map.put(k, v);
            }
        }
        return env_map;
    }

    if (builtin.os.tag == .linux) {
        if (store.readFileAllocAuto(allocator, io, "/proc/self/environ", 1024 * 1024)) |raw| {
            defer allocator.free(raw);
            var it = std.mem.splitScalar(u8, raw, 0);
            while (it.next()) |entry| {
                if (entry.len == 0) continue;
                const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
                const k = entry[0..eq];
                const v = entry[eq + 1 ..];
                if (std.process.Environ.Map.validateKeyForPut(k)) {
                    try env_map.put(k, v);
                }
            }
            if (env_map.count() > 0) return env_map;
        } else |_| {
            // /proc may be unmounted in minimal containers; fall back to default PATH below.
        }
    } else if (builtin.os.tag == .macos and builtin.link_libc) {
        const darwin = struct {
            extern "c" fn _NSGetEnviron() *?[*:null]?[*:0]u8;
        };
        if (darwin._NSGetEnviron().*) |envp| {
            var idx: usize = 0;
            while (envp[idx]) |ptr| : (idx += 1) {
                const entry = std.mem.span(ptr);
                const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
                const k = entry[0..eq];
                const v = entry[eq + 1 ..];
                if (std.process.Environ.Map.validateKeyForPut(k)) {
                    try env_map.put(k, v);
                }
            }
            if (env_map.count() > 0) return env_map;
        }
    } else if (builtin.link_libc) {
        var idx: usize = 0;
        while (std.c.environ[idx]) |ptr| : (idx += 1) {
            const entry = std.mem.span(ptr);
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
            const k = entry[0..eq];
            const v = entry[eq + 1 ..];
            if (std.process.Environ.Map.validateKeyForPut(k)) {
                try env_map.put(k, v);
            }
        }
        if (env_map.count() > 0) return env_map;
    }

    try env_map.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    return env_map;
}

pub fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

pub fn utf8PrefixBytes(s: []const u8, max_bytes: usize) usize {
    if (s.len <= max_bytes) return s.len;
    var i: usize = 0;
    while (i < s.len) {
        const step = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        if (i + step > max_bytes) break;
        i += step;
    }
    return i;
}

pub var test_stdout_buf: ?*std.ArrayList(u8) = null;
pub var test_stderr_buf: ?*std.ArrayList(u8) = null;
pub var test_io_alloc: ?Allocator = null;
pub var test_stdin_data: ?[]const u8 = null;
pub var test_daemon_spawner: ?*const fn (?*anyopaque, []const u8) anyerror!void = null;
pub var test_daemon_spawner_ctx: ?*anyopaque = null;

pub fn writeStdout(io: Io, text: []const u8) void {
    if (builtin.is_test) {
        if (test_stdout_buf) |mb| {
            if (test_io_alloc) |a| mb.appendSlice(a, text) catch {};
        }
        return;
    }
    http_server.writeStdoutBestEffort(io, text);
}

pub fn writeStderr(io: Io, text: []const u8) void {
    if (builtin.is_test) {
        if (test_stderr_buf) |mb| {
            if (test_io_alloc) |a| mb.appendSlice(a, text) catch {};
        }
        return;
    }
    http_server.writeStderrBestEffort(io, text);
}

pub fn readStdinAll(allocator: Allocator, io: Io) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const f = Io.File.stdin();
    var tmp: [4096]u8 = undefined;
    while (true) {
        var slices = [_][]u8{&tmp};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0) break;
        try out.appendSlice(allocator, tmp[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

// =============================================================================
// Unit Tests
// =============================================================================

test "expandEnvVars, isValidServerName, and formatToolResult" {
    const gpa = std.testing.allocator;

    // Server name validation
    try std.testing.expect(isValidServerName("files"));
    try std.testing.expect(isValidServerName("a"));
    try std.testing.expect(isValidServerName("my_srv-1.2"));
    try std.testing.expect(isValidServerName("9lives"));
    try std.testing.expect(!isValidServerName(""));
    try std.testing.expect(!isValidServerName("-leading"));
    try std.testing.expect(!isValidServerName(".dot"));
    try std.testing.expect(!isValidServerName("_under"));
    try std.testing.expect(!isValidServerName("bad space"));
    try std.testing.expect(!isValidServerName("bad/slash"));
    try std.testing.expect(!isValidServerName("bad:colon"));

    // ${VAR} expansion
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("DOCS_TOKEN", "s3cr3t");
    try env_map.put("PART_A", "foo");
    try env_map.put("PART_B", "bar");

    {
        const s = try expandEnvVars(gpa, "Bearer ${DOCS_TOKEN}", &env_map);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("Bearer s3cr3t", s);
    }
    {
        const s = try expandEnvVars(gpa, "${PART_A}_${PART_B}_${UNSET_VAR}!", &env_map);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("foo_bar_!", s);
    }
    {
        // Malformed placeholders are preserved verbatim
        const s = try expandEnvVars(gpa, "${} ${123} ${bad-name} ${UNCLOSED $DOCS_TOKEN", &env_map);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("${} ${123} ${bad-name} ${UNCLOSED $DOCS_TOKEN", s);
    }
    {
        const s = try expandEnvVars(gpa, "x=${DOCS_TOKEN}", null);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("x=", s);
    }

    // formatToolResult covering text, image, resource.text, resource_link, and structuredContent
    {
        var parsed = try json_util.parse(
            gpa,
            \\{"content":[
            \\  {"type":"text","text":"line one"},
            \\  {"type":"image","mimeType":"image/png","data":"iVBORw=="},
            \\  {"type":"resource","resource":{"uri":"file:///a.txt","text":"embedded file"}},
            \\  {"type":"resource","resource":{"uri":"file:///b.bin"}},
            \\  {"type":"resource_link","uri":"https://example.com/spec"}
            \\]}
        );
        defer parsed.deinit();
        const formatted = try formatToolResult(gpa, parsed.value);
        defer gpa.free(formatted);
        try std.testing.expectEqualStrings(
            "line one\n[image (image/png)]\nembedded file\n[resource file:///b.bin]\n[resource https://example.com/spec]",
            formatted,
        );
    }
    {
        var parsed = try json_util.parse(gpa, "{\"structuredContent\":{\"count\":3,\"ok\":true}}");
        defer parsed.deinit();
        const formatted = try formatToolResult(gpa, parsed.value);
        defer gpa.free(formatted);
        try std.testing.expect(std.mem.indexOf(u8, formatted, "\"count\": 3") != null);
        try std.testing.expect(std.mem.indexOf(u8, formatted, "\"ok\": true") != null);
    }
}
