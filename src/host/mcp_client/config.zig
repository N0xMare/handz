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
pub const MAX_SKIPPED_MESSAGES: usize = 10_000;
pub const MAX_HTTP_INBOX_ITEMS: usize = 256;
pub const MAX_HTTP_INBOX_BYTES: usize = 32 * 1024 * 1024;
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

/// Expands `${VAR}` placeholders using `environ_map` (delegated to `native.exec.hooks.expandEnvVars`).
pub const expandEnvVars = native.exec.hooks.expandEnvVars;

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
                try list.ensureUnusedCapacity(allocator, 1);
                const s = try valueToStringAlloc(allocator, item);
                list.appendAssumeCapacity(s);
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
        try list.ensureUnusedCapacity(allocator, 1);
        const k = try allocator.dupe(u8, e.key_ptr.*);
        errdefer allocator.free(k);
        const v = try valueToStringAlloc(allocator, e.value_ptr.*);
        list.appendAssumeCapacity(.{ .key = k, .value = v });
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
        if (try ServerSpec.fromJsonValue(allocator, e.value_ptr.*)) |spec_val| {
            var spec = spec_val;
            errdefer spec.deinit(allocator);
            try out.ensureUnusedCapacity(allocator, 1);
            const name_dup = try allocator.dupe(u8, e.key_ptr.*);
            out.appendAssumeCapacity(.{
                .name = name_dup,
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
            try parts.ensureUnusedCapacity(allocator, 1);
            const item_s: []u8 = if (std.mem.eql(u8, kind, "text"))
                try allocator.dupe(u8, json_util.getString(part, "text") orelse "")
            else if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "audio")) blk: {
                const mime = json_util.getString(part, "mimeType") orelse "application/octet-stream";
                break :blk try std.fmt.allocPrint(allocator, "[{s} ({s})]", .{ kind, mime });
            } else if (std.mem.eql(u8, kind, "resource")) blk: {
                if (json_util.getObject(part, "resource")) |res_obj| {
                    const res_val = Value{ .object = res_obj };
                    if (json_util.getString(res_val, "text")) |rtxt| {
                        break :blk try allocator.dupe(u8, rtxt);
                    } else if (json_util.getString(res_val, "uri")) |uri| {
                        break :blk try std.fmt.allocPrint(allocator, "[resource {s}]", .{uri});
                    } else {
                        break :blk try allocator.dupe(u8, "[resource]");
                    }
                } else {
                    break :blk try json_util.stringify(allocator, part);
                }
            } else if (std.mem.eql(u8, kind, "resource_link")) blk: {
                if (json_util.getString(part, "uri")) |uri| {
                    break :blk try std.fmt.allocPrint(allocator, "[resource {s}]", .{uri});
                } else {
                    break :blk try allocator.dupe(u8, "[resource]");
                }
            } else try json_util.stringify(allocator, part);
            parts.appendAssumeCapacity(item_s);
        }
    }

    if (parts.items.len == 0 and result == .object) {
        if (result.object.get("structuredContent")) |sc| {
            if (sc != .null) {
                try parts.ensureUnusedCapacity(allocator, 1);
                const s = try json_util.stringifyPretty(allocator, sc);
                parts.appendAssumeCapacity(s);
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
    errdefer msg.deinit();

    if (msg.value != .object) {
        setErrDetail(allocator, err_detail, "JSON-RPC response was not an object");
        return error.McpProtocolError;
    }
    return unwrapJsonRpcResult(allocator, &msg, err_detail);
}

/// Extracts `result` from an already-parsed JSON-RPC response object in-place without
/// stringifying and re-parsing. Transfers ownership of `msg.*` on success; on error the
/// caller still owns and must `deinit` `msg`.
pub fn unwrapJsonRpcResult(
    allocator: Allocator,
    msg: *std.json.Parsed(Value),
    err_detail: ?*?[]u8,
) !std.json.Parsed(Value) {
    if (msg.value.object.get("error")) |err_val| {
        if (err_val != .null) {
            const err_msg = if (err_val == .object and json_util.getString(err_val, "message") != null)
                try allocator.dupe(u8, json_util.getString(err_val, "message").?)
            else
                try json_util.stringify(allocator, err_val);
            setErrDetailOwned(allocator, err_detail, err_msg);
            return error.McpServerError;
        }
    }

    const res_val = msg.value.object.get("result") orelse json_util.newObject();
    var out = msg.*;
    out.value = if (res_val == .object) res_val else json_util.newObject();
    return out;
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

    const out_arena = try allocator.create(std.heap.ArenaAllocator);
    out_arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        out_arena.deinit();
        allocator.destroy(out_arena);
    }
    const res_val = msg_val.object.get("result") orelse json_util.newObject();
    const cloned = if (res_val == .object)
        try json_util.clone(out_arena.allocator(), res_val)
    else
        json_util.newObject();
    return .{
        .arena = out_arena,
        .value = cloned,
    };
}

// =============================================================================
// Cross-Platform POSIX & I/O Helpers (aarch64-macos + x86_64-linux-none)
// =============================================================================

pub fn getUid() u32 {
    if (builtin.link_libc) {
        return @intCast(std.c.getuid());
    } else if (builtin.os.tag == .linux) {
        return @intCast(std.os.linux.getuid());
    } else {
        return 0;
    }
}

pub const tryWaitChildPosix = native.exec.process.tryWaitChildPosix;

pub const killProcessGroup = native.exec.process.signalProcessGroup;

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

    try native.exec.process.populateFallbackEnvMap(allocator, io, &env_map);
    return env_map;
}

pub const startsWithIgnoreCase = core.json_util.startsWithIgnoreCase;
pub const utf8FloorBoundary = core.output.utf8FloorBoundary;
pub const utf8PrefixBytes = core.output.utf8FloorBoundary;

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
        if (out.items.len + n > MAX_LINE_BYTES) return error.StreamTooLong;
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
        var parsed = try json_util.parse(gpa,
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
