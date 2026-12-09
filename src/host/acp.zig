const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const cli = @import("cli.zig");
const signal_guard = @import("signal_guard.zig");
const stdio_rpc = @import("stdio_rpc.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const store = native.store;
const runner = native.runner;

pub const Value = json_util.Value;

/// Standard JSON-RPC 2.0 error codes.
pub const ERR_PARSE: i64 = -32700;
pub const ERR_INVALID_REQUEST: i64 = -32600;
pub const ERR_METHOD_NOT_FOUND: i64 = -32601;
pub const ERR_INVALID_PARAMS: i64 = -32602;
pub const ERR_INTERNAL: i64 = -32603;

const MAX_LINE_BYTES: usize = 64 * 1024 * 1024;
const ACP_PROTOCOL_VERSION: i64 = 1;

pub fn statusToStopReason(status: harness.SessionStatus) []const u8 {
    return switch (status) {
        .done, .replied, .idle, .running => "end_turn",
        .interrupted => "cancelled",
        .stopped_refusal => "refusal",
        .context_full, .stopped_max_turns, .stopped_max_cost, .stopped_usage_limit => "max_tokens",
        .@"error" => "end_turn",
    };
}

pub const ParsedPrompt = struct {
    text: []u8,
    images_json: ?[]u8,

    pub fn deinit(self: *ParsedPrompt, allocator: Allocator) void {
        allocator.free(self.text);
        if (self.images_json) |im| allocator.free(im);
    }
};

/// Parses an ACP `prompt` array of content blocks (`text`, `image`, `resource`, `resource_link`)
/// into concatenated prompt text and an optional Responses-style `input_image` JSON array string.
pub fn parsePromptBlocks(allocator: Allocator, blocks: []const Value) !ParsedPrompt {
    var text_buf: std.ArrayList(u8) = .empty;
    errdefer text_buf.deinit(allocator);

    var img_arena = std.heap.ArenaAllocator.init(allocator);
    defer img_arena.deinit();
    const ia = img_arena.allocator();
    var images = json_util.Array.init(ia);

    var prev_was_resource = false;

    for (blocks) |block| {
        if (block != .object) continue;
        const btype = json_util.getString(block, "type") orelse continue;

        if (std.mem.eql(u8, btype, "text")) {
            const txt = json_util.getString(block, "text") orelse continue;
            if (prev_was_resource and text_buf.items.len > 0 and text_buf.items[text_buf.items.len - 1] != '\n') {
                try text_buf.append(allocator, '\n');
            }
            try text_buf.appendSlice(allocator, txt);
            prev_was_resource = false;
        } else if (std.mem.eql(u8, btype, "resource")) {
            const res = block.object.get("resource") orelse continue;
            if (res != .object) continue;
            const res_text = json_util.getString(res, "text") orelse continue;
            const uri = json_util.getString(res, "uri") orelse "";

            if (text_buf.items.len > 0 and text_buf.items[text_buf.items.len - 1] != '\n') {
                try text_buf.append(allocator, '\n');
            }
            if (uri.len > 0) {
                try text_buf.print(allocator, "<resource uri=\"{s}\">\n{s}", .{ uri, res_text });
            } else {
                try text_buf.print(allocator, "<resource>\n{s}", .{res_text});
            }
            if (res_text.len == 0 or res_text[res_text.len - 1] != '\n') {
                try text_buf.append(allocator, '\n');
            }
            try text_buf.appendSlice(allocator, "</resource>\n");
            prev_was_resource = true;
        } else if (std.mem.eql(u8, btype, "resource_link")) {
            const uri = json_util.getString(block, "uri") orelse continue;
            if (text_buf.items.len > 0 and text_buf.items[text_buf.items.len - 1] != '\n') {
                try text_buf.append(allocator, '\n');
            }
            if (json_util.getString(block, "name")) |name| {
                if (name.len > 0) {
                    try text_buf.print(allocator, "[resource: {s} ({s})]\n", .{ name, uri });
                    prev_was_resource = true;
                    continue;
                }
            }
            try text_buf.print(allocator, "[resource: {s}]\n", .{uri});
            prev_was_resource = true;
        } else if (std.mem.eql(u8, btype, "image")) {
            const data = json_util.getString(block, "data");
            const uri = json_util.getString(block, "uri");
            const image_url: []const u8 = blk: {
                if (data) |d| {
                    if (d.len > 0) {
                        if (std.mem.startsWith(u8, d, "data:")) {
                            break :blk d;
                        }
                        const mime = json_util.getString(block, "mimeType") orelse "image/png";
                        break :blk try std.fmt.allocPrint(ia, "data:{s};base64,{s}", .{ mime, d });
                    }
                }
                if (uri) |u| {
                    if (u.len > 0) break :blk u;
                }
                continue;
            };

            var img_obj: json_util.ObjectMap = .empty;
            try json_util.putString(ia, &img_obj, "type", "input_image");
            try json_util.putString(ia, &img_obj, "image_url", image_url);
            try json_util.putString(ia, &img_obj, "detail", "auto");
            try images.append(.{ .object = img_obj });
        }
    }

    const images_json: ?[]u8 = if (images.items.len > 0)
        try json_util.stringify(allocator, Value{ .array = images })
    else
        null;
    errdefer if (images_json) |im| allocator.free(im);

    return .{
        .text = try text_buf.toOwnedSlice(allocator),
        .images_json = images_json,
    };
}

const AcpSession = struct {
    id: []u8,
    dir: []u8,
    cwd: []u8,
    shell_mode: core.prompt.ShellMode,
    include_project: bool,
    steerable: bool,
    needs_context: bool,
    control: runner.RunControl,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(false),
    worker_mutex: Io.Mutex = .init,
    worker: ?std.Thread = null,

    fn joinWorker(self: *AcpSession, io: Io) void {
        self.worker_mutex.lockUncancelable(io);
        const w_opt = self.worker;
        self.worker = null;
        self.worker_mutex.unlock(io);
        if (w_opt) |w| {
            w.join();
        }
    }

    fn cancelAndJoin(self: *AcpSession, io: Io) void {
        self.cancel_requested.store(true, .seq_cst);
        self.control.cancel();
        self.joinWorker(io);
    }

    fn deinit(self: *AcpSession, allocator: Allocator, io: Io) void {
        self.cancelAndJoin(io);
        self.control.deinit();
        allocator.free(self.id);
        allocator.free(self.dir);
        allocator.free(self.cwd);
    }
};

/// Agent Client Protocol (ACP) JSON-RPC 2.0 server over NDJSON streams.
/// Accepts arbitrary `*Io.Reader` and `*Io.Writer` for both real stdio (`hz acp`) and in-memory testing.
pub const AcpServer = struct {
    allocator: Allocator,
    io: Io,
    home: []u8,
    environ_map: ?*const std.process.Environ.Map,
    writer: *Io.Writer,
    write_mutex: Io.Mutex = .init,
    write_failed: std.atomic.Value(bool) = .init(false),
    sessions_mutex: Io.Mutex = .init,
    sessions: std.StringHashMap(*AcpSession),
    default_overrides: cli.CliOverrides,
    shared_engine: ?*native.engine_plugin.SharedEngine = null,
    owns_shared_engine: bool = false,
    shared_engine_path: ?[]u8 = null,
    shared_engine_config: ?[]u8 = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        home: []const u8,
        environ_map: ?*const std.process.Environ.Map,
        writer: *Io.Writer,
        default_overrides: cli.CliOverrides,
    ) !AcpServer {
        return .{
            .allocator = allocator,
            .io = io,
            .home = try allocator.dupe(u8, home),
            .environ_map = environ_map,
            .writer = writer,
            .sessions = std.StringHashMap(*AcpSession).init(allocator),
            .default_overrides = default_overrides,
        };
    }

    /// Loads one shared C-ABI engine plugin instance owned by this `AcpServer` so all
    /// session turns reuse the same loaded engine handle without re-`dlopen`ing per session.
    pub fn loadSharedEngine(self: *AcpServer, plugin_path: []const u8, config_json: ?[]const u8) !void {
        const path_dup = try self.allocator.dupe(u8, plugin_path);
        errdefer self.allocator.free(path_dup);

        const cfg_dup: ?[]u8 = if (config_json) |c| try self.allocator.dupe(u8, c) else null;
        errdefer if (cfg_dup) |c| self.allocator.free(c);

        const eng_ptr = try self.allocator.create(native.engine_plugin.SharedEngine);
        errdefer self.allocator.destroy(eng_ptr);
        eng_ptr.* = try native.engine_plugin.SharedEngine.init(plugin_path, config_json orelse "{}");

        self.unloadOwnedSharedEngine();
        self.shared_engine = eng_ptr;
        self.owns_shared_engine = true;
        self.shared_engine_path = path_dup;
        self.shared_engine_config = cfg_dup;
    }

    fn unloadOwnedSharedEngine(self: *AcpServer) void {
        if (self.owns_shared_engine) {
            if (self.shared_engine) |eng| {
                self.shared_engine = null;
                eng.deinit();
                self.allocator.destroy(eng);
            }
            self.owns_shared_engine = false;
        }
        if (self.shared_engine_path) |p| {
            self.allocator.free(p);
            self.shared_engine_path = null;
        }
        if (self.shared_engine_config) |c| {
            self.allocator.free(c);
            self.shared_engine_config = null;
        }
    }

    /// Cancels all active sessions and any shared engine without joining threads.
    /// Safe to invoke from the signal watcher thread.
    pub fn cancelAll(self: *AcpServer) void {
        {
            self.sessions_mutex.lockUncancelable(self.io);
            defer self.sessions_mutex.unlock(self.io);
            var it = self.sessions.valueIterator();
            while (it.next()) |sp| {
                sp.*.cancel_requested.store(true, .seq_cst);
                sp.*.control.cancel();
            }
        }
        // Cancel any shared engine after sessions are marked cancelled so in-flight generations unwind immediately.
        if (self.shared_engine) |eng| {
            eng.cancel();
        }
    }

    /// Zero-allocation bounded join loop matching `DaemonHub.joinAllWorkers()` so OOM can never skip joins.
    fn joinAllWorkers(self: *AcpServer) void {
        self.sessions_mutex.lockUncancelable(self.io);
        const max_sessions = self.sessions.count();
        self.sessions_mutex.unlock(self.io);

        var next_worker: ?std.Thread = null;
        for (0..max_sessions + 1) |_| {
            next_worker = null;
            {
                self.sessions_mutex.lockUncancelable(self.io);
                defer self.sessions_mutex.unlock(self.io);
                var it = self.sessions.valueIterator();
                while (it.next()) |sp| {
                    const s = sp.*;
                    s.worker_mutex.lockUncancelable(self.io);
                    if (s.worker) |w| {
                        next_worker = w;
                        s.worker = null;
                        s.worker_mutex.unlock(self.io);
                        break;
                    }
                    s.worker_mutex.unlock(self.io);
                }
            }
            if (next_worker) |w| {
                w.join();
            } else {
                break;
            }
        }
        std.debug.assert(next_worker == null);
    }

    /// Cancels and joins all active session worker threads. Safe to call multiple times.
    pub fn shutdown(self: *AcpServer) void {
        self.cancelAll();
        self.joinAllWorkers();
    }

    /// Waits for all active session worker threads to complete without cancelling them.
    pub fn waitAll(self: *AcpServer) void {
        self.joinAllWorkers();
    }

    pub fn deinit(self: *AcpServer) void {
        self.shutdown();
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            e.value_ptr.*.deinit(self.allocator, self.io);
            self.allocator.destroy(e.value_ptr.*);
            self.allocator.free(e.key_ptr.*);
        }
        self.sessions.deinit();
        self.unloadOwnedSharedEngine();
        self.allocator.free(self.home);
    }

    /// Reads NDJSON JSON-RPC 2.0 messages from `reader` until EOF, cancelling and joining
    /// any active worker threads cleanly on exit.
    pub fn serve(self: *AcpServer, reader: *Io.Reader) !void {
        try self.serveInterruptible(reader, null, null);
    }

    pub fn serveInterruptible(
        self: *AcpServer,
        reader: *Io.Reader,
        stdin_fd: ?std.posix.fd_t,
        stop: ?*const stdio_rpc.StopWakeup,
    ) !void {
        defer self.shutdown();

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(self.allocator);

        while (!self.write_failed.load(.acquire)) {
            if (stop) |st| {
                if (st.isStopped()) break;
            }
            switch (try stdio_rpc.readLineBoundedInterruptible(self.allocator, reader, &line_buf, MAX_LINE_BYTES, stdin_fd, stop)) {
                .line => |line| try self.handleLine(line),
                .too_long => try self.emitError(.null, ERR_INVALID_REQUEST, "JSON-RPC line exceeds maximum size"),
                .eof => break,
            }
        }
    }

    /// Dispatches a single NDJSON JSON-RPC 2.0 message line.
    pub fn handleLine(self: *AcpServer, line: []const u8) !void {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return;

        var parsed = json_util.parse(self.allocator, trimmed) catch {
            try self.emitError(.null, ERR_PARSE, "Parse error");
            return;
        };
        defer parsed.deinit();

        if (parsed.value != .object) {
            try self.emitError(.null, ERR_INVALID_REQUEST, "Invalid Request");
            return;
        }

        const id_val = parsed.value.object.get("id");
        const method = json_util.getString(parsed.value, "method") orelse {
            try self.emitError(id_val orelse .null, ERR_INVALID_REQUEST, "Invalid Request: missing method");
            return;
        };

        const params_raw = parsed.value.object.get("params");
        const params: ?Value = if (params_raw) |pv| switch (pv) {
            .null => null,
            .object => pv,
            else => {
                if (id_val) |iv| {
                    try self.emitError(iv, ERR_INVALID_PARAMS, "Invalid params: expected object");
                }
                return;
            },
        } else null;

        if (std.mem.eql(u8, method, "initialize")) {
            try self.handleInitialize(id_val);
        } else if (std.mem.eql(u8, method, "session/new")) {
            try self.handleSessionNew(id_val, params);
        } else if (std.mem.eql(u8, method, "session/load")) {
            try self.handleSessionLoad(id_val, params);
        } else if (std.mem.eql(u8, method, "session/prompt")) {
            try self.handleSessionPrompt(id_val, params);
        } else if (std.mem.eql(u8, method, "session/cancel")) {
            try self.handleSessionCancel(id_val, params);
        } else {
            // Per JSON-RPC 2.0, only respond to unknown methods when `id` is present (requests, not notifications).
            if (id_val) |iv| {
                try self.emitError(iv, ERR_METHOD_NOT_FOUND, "Method not found");
            }
        }
    }

    fn handleInitialize(self: *AcpServer, id_val: ?Value) !void {
        const iv = id_val orelse return;

        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var prompt_caps: json_util.ObjectMap = .empty;
        try json_util.putBool(a, &prompt_caps, "image", true);
        try json_util.putBool(a, &prompt_caps, "audio", false);
        try json_util.putBool(a, &prompt_caps, "embeddedContext", true);

        var agent_caps: json_util.ObjectMap = .empty;
        try json_util.putBool(a, &agent_caps, "loadSession", true);
        try json_util.putValue(a, &agent_caps, "promptCapabilities", .{ .object = prompt_caps });

        var agent_info: json_util.ObjectMap = .empty;
        try json_util.putString(a, &agent_info, "name", "handz");
        try json_util.putString(a, &agent_info, "title", "Handz (hz)");
        try json_util.putString(a, &agent_info, "version", core.version);

        var res: json_util.ObjectMap = .empty;
        try json_util.putInt(a, &res, "protocolVersion", ACP_PROTOCOL_VERSION);
        try json_util.putValue(a, &res, "agentCapabilities", .{ .object = agent_caps });
        try json_util.putValue(a, &res, "agentInfo", .{ .object = agent_info });
        try json_util.putValue(a, &res, "authMethods", .{ .array = json_util.Array.init(a) });

        try self.emitResult(iv, .{ .object = res });
    }

    fn handleSessionNew(self: *AcpServer, id_val: ?Value, params: ?Value) !void {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd: []const u8 = blk: {
            if (params) |p| {
                if (json_util.getString(p, "cwd")) |c| {
                    if (c.len > 0) break :blk c;
                }
            }
            const n = std.process.currentPath(self.io, &cwd_buf) catch {
                break :blk ".";
            };
            break :blk cwd_buf[0..n];
        };

        var overrides = self.default_overrides;
        if (params) |p| overrides.applyJson(p);

        if (self.shared_engine != null) {
            if (overrides.provider == null) {
                overrides.provider = if (comptime build_options.enable_chat)
                    "openai-chat"
                else
                    core.providers.mod.defaultEnabledProvider().toString();
            }
            if (overrides.auth_mode == null) {
                overrides.auth_mode = "none";
            }
            if (overrides.engine_plugin == null) {
                overrides.engine_plugin = self.shared_engine_path;
            }
            if (overrides.engine_config == null) {
                overrides.engine_config = self.shared_engine_config;
            }
        }

        const cfg_json = cli.buildSessionConfigJson(
            self.allocator,
            self.io,
            self.home,
            cwd,
            self.environ_map,
            overrides,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (id_val) |iv| try self.emitError(iv, ERR_INTERNAL, @errorName(err));
            return;
        };
        defer self.allocator.free(cfg_json);

        // Determine effective shell_mode from generated config.json for `<context>` metadata.
        const effective_shell_mode = store.parseShellModeFromConfigJson(self.allocator, cfg_json);

        const sdir = store.createSessionDir(self.allocator, self.io, self.home, cwd, true, cfg_json) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (id_val) |iv| try self.emitError(iv, ERR_INTERNAL, @errorName(err));
            return;
        };
        errdefer self.allocator.free(sdir);

        const sid = try self.allocator.dupe(u8, std.fs.path.basename(std.mem.trimEnd(u8, sdir, "/")));
        errdefer self.allocator.free(sid);

        const cwd_copy = try self.allocator.dupe(u8, cwd);
        errdefer self.allocator.free(cwd_copy);

        const sess = try self.allocator.create(AcpSession);
        errdefer self.allocator.destroy(sess);
        sess.* = .{
            .id = sid,
            .dir = sdir,
            .cwd = cwd_copy,
            .shell_mode = effective_shell_mode,
            .include_project = !overrides.no_project_instructions,
            .steerable = overrides.steerable,
            .needs_context = true,
            .control = runner.RunControl.init(self.allocator, self.io),
        };

        const key = try self.allocator.dupe(u8, sid);
        errdefer self.allocator.free(key);

        try self.sessions_mutex.lock(self.io);
        errdefer self.sessions_mutex.unlock(self.io);
        try self.sessions.put(key, sess);
        self.sessions_mutex.unlock(self.io);

        if (id_val) |iv| {
            var aa = std.heap.ArenaAllocator.init(self.allocator);
            defer aa.deinit();
            var res: json_util.ObjectMap = .empty;
            try json_util.putString(aa.allocator(), &res, "sessionId", sid);
            try self.emitResult(iv, .{ .object = res });
        }
    }

    fn handleSessionLoad(self: *AcpServer, id_val: ?Value, params: ?Value) !void {
        const p = params orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Missing params");
            return;
        };
        const req_sid = json_util.getString(p, "sessionId") orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Missing 'sessionId'");
            return;
        };
        if (req_sid.len == 0) {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Empty 'sessionId'");
            return;
        }

        const resolved_dir = try resolveSessionDirOnDisk(self.allocator, self.io, self.home, req_sid) orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Session not found");
            return;
        };
        errdefer self.allocator.free(resolved_dir);

        const canonical_id = std.fs.path.basename(std.mem.trimEnd(u8, resolved_dir, "/"));

        // If already registered in memory, keep the existing instance cleanly.
        try self.sessions_mutex.lock(self.io);
        const already_loaded = self.sessions.contains(canonical_id);
        self.sessions_mutex.unlock(self.io);

        if (already_loaded) {
            self.allocator.free(resolved_dir);
        } else {
            const meta = try readSessionDiskInfo(self.allocator, self.io, resolved_dir, json_util.getString(p, "cwd"));
            defer self.allocator.free(meta.cwd);

            const tr_path = try std.fmt.allocPrint(self.allocator, "{s}/transcript.json", .{resolved_dir});
            defer self.allocator.free(tr_path);
            const has_transcript = store.fileExists(self.io, tr_path);

            const sid_copy = try self.allocator.dupe(u8, canonical_id);
            errdefer self.allocator.free(sid_copy);
            const cwd_copy = try self.allocator.dupe(u8, meta.cwd);
            errdefer self.allocator.free(cwd_copy);

            const sess = try self.allocator.create(AcpSession);
            errdefer self.allocator.destroy(sess);
            sess.* = .{
                .id = sid_copy,
                .dir = resolved_dir,
                .cwd = cwd_copy,
                .shell_mode = meta.shell_mode,
                .include_project = !self.default_overrides.no_project_instructions,
                .steerable = self.default_overrides.steerable,
                .needs_context = !has_transcript,
                .control = runner.RunControl.init(self.allocator, self.io),
            };

            const key = try self.allocator.dupe(u8, canonical_id);
            errdefer self.allocator.free(key);

            try self.sessions_mutex.lock(self.io);
            errdefer self.sessions_mutex.unlock(self.io);
            try self.sessions.put(key, sess);
            self.sessions_mutex.unlock(self.io);
        }

        if (id_val) |iv| {
            const empty_obj: json_util.ObjectMap = .empty;
            try self.emitResult(iv, .{ .object = empty_obj });
        }
    }

    const WorkerCtx = struct {
        server: *AcpServer,
        session: *AcpSession,
        client_session_id: []u8,
        id_json: ?[]u8,
        text: []u8,
        images_json: ?[]u8,
    };

    const SinkBridge = struct {
        server: *AcpServer,
        session: *AcpSession,
        session_id: []const u8,
        streamed_any_text: bool = false,

        fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
            const self: *SinkBridge = @ptrCast(@alignCast(ctx_ptr));

            // Re-assert cancellation if `session/cancel` arrived during runner startup before `ctrl.reset()`.
            if (self.session.cancel_requested.load(.seq_cst)) {
                self.session.control.cancel();
            }

            var aa = std.heap.ArenaAllocator.init(self.server.allocator);
            defer aa.deinit();
            const a = aa.allocator();

            var upd: json_util.ObjectMap = .empty;
            switch (ev.kind) {
                .stream_text_delta => {
                    if (ev.text.len == 0) return;
                    self.streamed_any_text = true;
                    json_util.putString(a, &upd, "sessionUpdate", "agent_message_chunk") catch return;
                    var content: json_util.ObjectMap = .empty;
                    json_util.putString(a, &content, "type", "text") catch return;
                    json_util.putString(a, &content, "text", ev.text) catch return;
                    json_util.putValue(a, &upd, "content", .{ .object = content }) catch return;
                },
                .stream_reasoning_delta => {
                    if (ev.text.len == 0) return;
                    json_util.putString(a, &upd, "sessionUpdate", "agent_thought_chunk") catch return;
                    var content: json_util.ObjectMap = .empty;
                    json_util.putString(a, &content, "type", "text") catch return;
                    json_util.putString(a, &content, "text", ev.text) catch return;
                    json_util.putValue(a, &upd, "content", .{ .object = content }) catch return;
                },
                .tool_start => {
                    const parsed_tool = extractToolTitleAndInput(a, ev.tool_args_json);
                    json_util.putString(a, &upd, "sessionUpdate", "tool_call") catch return;
                    json_util.putString(a, &upd, "toolCallId", ev.tool_call_id) catch return;
                    json_util.putString(a, &upd, "title", parsed_tool.title) catch return;
                    json_util.putString(a, &upd, "name", ev.tool_name) catch return;
                    json_util.putString(a, &upd, "kind", "execute") catch return;
                    json_util.putString(a, &upd, "status", "in_progress") catch return;
                    json_util.putValue(a, &upd, "rawInput", parsed_tool.raw_input) catch return;
                },
                .tool_end => {
                    json_util.putString(a, &upd, "sessionUpdate", "tool_call_update") catch return;
                    json_util.putString(a, &upd, "toolCallId", ev.tool_call_id) catch return;
                    json_util.putString(a, &upd, "status", "completed") catch return;

                    var raw_out: json_util.ObjectMap = .empty;
                    json_util.putString(a, &raw_out, "output", ev.text) catch return;
                    json_util.putValue(a, &upd, "rawOutput", .{ .object = raw_out }) catch return;

                    var inner_text: json_util.ObjectMap = .empty;
                    json_util.putString(a, &inner_text, "type", "text") catch return;
                    json_util.putString(a, &inner_text, "text", ev.text) catch return;

                    var block: json_util.ObjectMap = .empty;
                    json_util.putString(a, &block, "type", "content") catch return;
                    json_util.putValue(a, &block, "content", .{ .object = inner_text }) catch return;

                    var content_arr = json_util.Array.init(a);
                    content_arr.append(.{ .object = block }) catch return;
                    json_util.putValue(a, &upd, "content", .{ .array = content_arr }) catch return;
                },
                else => return,
            }

            self.server.emitSessionUpdate(self.session_id, upd);
        }
    };

    fn workerMain(wctx: *WorkerCtx) void {
        const srv = wctx.server;
        const sess = wctx.session;
        defer {
            srv.allocator.free(wctx.client_session_id);
            if (wctx.id_json) |ij| srv.allocator.free(ij);
            srv.allocator.free(wctx.text);
            if (wctx.images_json) |im| srv.allocator.free(im);
            srv.allocator.destroy(wctx);
            sess.running.store(false, .seq_cst);
        }

        // If `session/cancel` beat the worker thread before `runSession` even started, short-circuit immediately.
        if (sess.cancel_requested.load(.seq_cst)) {
            srv.emitPromptStopReason(wctx.id_json, "cancelled");
            return;
        }

        var bridge = SinkBridge{
            .server = srv,
            .session = sess,
            .session_id = wctx.client_session_id,
        };
        const sink = runner.EventSink{ .ctx = @ptrCast(&bridge), .func = SinkBridge.onEvent };

        const res = runner.runSession(srv.allocator, srv.io, .{
            .session_dir = sess.dir,
            .home_dir = srv.home,
            .environ_map = srv.environ_map,
            .message = wctx.text,
            .images_json = wctx.images_json,
            .interactive = true,
            .steerable = sess.steerable,
            .sink = sink,
            .control = &sess.control,
            .shared_engine = srv.shared_engine,
        });

        if (res) |out_val| {
            var out = out_val;
            defer out.deinit(srv.allocator);

            if (out.status == .interrupted or sess.cancel_requested.load(.seq_cst)) {
                srv.emitPromptStopReason(wctx.id_json, "cancelled");
                return;
            }
            if (out.status == .@"error") {
                const msg = if (out.summary.len > 0) out.summary else "Session execution failed";
                srv.emitPromptError(wctx.id_json, ERR_INTERNAL, msg);
                return;
            }

            // If streaming was disabled (`stream: false`), emit the final reply text as an agent_message_chunk.
            if (!bridge.streamed_any_text and out.summary.len > 0 and (out.status == .done or out.status == .replied)) {
                var aa = std.heap.ArenaAllocator.init(srv.allocator);
                defer aa.deinit();
                const a = aa.allocator();
                var upd: json_util.ObjectMap = .empty;
                var content: json_util.ObjectMap = .empty;
                if (json_util.putString(a, &upd, "sessionUpdate", "agent_message_chunk")) |_| {
                    if (json_util.putString(a, &content, "type", "text")) |_| {
                        if (json_util.putString(a, &content, "text", out.summary)) |_| {
                            if (json_util.putValue(a, &upd, "content", .{ .object = content })) |_| {
                                srv.emitSessionUpdate(wctx.client_session_id, upd);
                            } else |_| {}
                        } else |_| {}
                    } else |_| {}
                } else |_| {}
            }

            srv.emitPromptStopReason(wctx.id_json, statusToStopReason(out.status));
        } else |err| {
            if (sess.cancel_requested.load(.seq_cst) or sess.control.isCancelled()) {
                srv.emitPromptStopReason(wctx.id_json, "cancelled");
                return;
            }
            srv.emitPromptError(wctx.id_json, ERR_INTERNAL, @errorName(err));
        }
    }

    fn handleSessionPrompt(self: *AcpServer, id_val: ?Value, params: ?Value) !void {
        const p = params orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Missing params");
            return;
        };
        const req_sid = json_util.getString(p, "sessionId") orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Missing 'sessionId'");
            return;
        };
        const prompt_blocks = json_util.getArray(p, "prompt") orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Missing or invalid 'prompt' array");
            return;
        };

        const sess = self.findLoadedSession(req_sid) orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Unknown sessionId");
            return;
        };

        if (sess.running.cmpxchgStrong(false, true, .seq_cst, .seq_cst) != null) {
            if (id_val) |iv| try self.emitError(iv, ERR_INTERNAL, "Session is already running a prompt");
            return;
        }
        errdefer sess.running.store(false, .seq_cst);

        // Join any completed previous worker thread handle before spawning a new one.
        sess.joinWorker(self.io);

        var parsed_prompt = try parsePromptBlocks(self.allocator, prompt_blocks);
        errdefer parsed_prompt.deinit(self.allocator);

        // Prepend `<context>` block (`AGENTS.md` + skills + MCP servers) on the very first prompt of a new session.
        var final_text: []u8 = undefined;
        if (sess.needs_context) {
            const ctx_block = store.buildContextBlockForSession(self.allocator, self.io, .{
                .home = self.home,
                .cwd = sess.cwd,
                .shell_mode = sess.shell_mode,
                .include_project = sess.include_project,
                .environ_map = self.environ_map,
            }) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                break :blk try self.allocator.dupe(u8, "");
            };
            defer self.allocator.free(ctx_block);

            final_text = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ ctx_block, parsed_prompt.text });
            self.allocator.free(parsed_prompt.text);
            parsed_prompt.text = final_text;
        } else {
            final_text = parsed_prompt.text;
        }

        const id_json: ?[]u8 = if (id_val) |iv| try json_util.stringify(self.allocator, iv) else null;
        errdefer if (id_json) |ij| self.allocator.free(ij);

        const client_sid = try self.allocator.dupe(u8, req_sid);
        errdefer self.allocator.free(client_sid);

        const wctx = try self.allocator.create(WorkerCtx);
        errdefer self.allocator.destroy(wctx);
        wctx.* = .{
            .server = self,
            .session = sess,
            .client_session_id = client_sid,
            .id_json = id_json,
            .text = final_text,
            .images_json = parsed_prompt.images_json,
        };

        sess.cancel_requested.store(false, .seq_cst);
        sess.control.reset();

        sess.worker_mutex.lockUncancelable(self.io);
        defer sess.worker_mutex.unlock(self.io);
        sess.worker = try std.Thread.spawn(.{}, workerMain, .{wctx});
        // Ownership of `wctx`, `final_text`, `images_json`, `id_json`, and `client_sid` now belongs to workerMain.
        sess.needs_context = false;
    }

    fn handleSessionCancel(self: *AcpServer, id_val: ?Value, params: ?Value) !void {
        const p = params orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Missing params");
            return;
        };
        const req_sid = json_util.getString(p, "sessionId") orelse {
            if (id_val) |iv| try self.emitError(iv, ERR_INVALID_PARAMS, "Missing 'sessionId'");
            return;
        };

        if (self.findLoadedSession(req_sid)) |sess| {
            sess.cancel_requested.store(true, .seq_cst);
            sess.control.cancel();
        }

        // `session/cancel` is normally a notification (no `id`), so no reply is sent.
        if (id_val) |iv| {
            const empty_obj: json_util.ObjectMap = .empty;
            try self.emitResult(iv, .{ .object = empty_obj });
        }
    }

    fn findLoadedSession(self: *AcpServer, sid: []const u8) ?*AcpSession {
        if (sid.len == 0) return null;
        self.sessions_mutex.lockUncancelable(self.io);
        defer self.sessions_mutex.unlock(self.io);

        if (self.sessions.get(sid)) |exact| return exact;

        var match: ?*AcpSession = null;
        var count: usize = 0;
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            if (std.mem.startsWith(u8, e.key_ptr.*, sid)) {
                count += 1;
                if (count == 1) {
                    match = e.value_ptr.*;
                } else {
                    return null;
                }
            }
        }
        return match;
    }

    // ---- Thread-safe NDJSON JSON-RPC 2.0 emission ----

    fn emitJsonLine(self: *AcpServer, line: []const u8) void {
        if (self.write_failed.load(.acquire)) return;
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.write_failed.load(.acquire)) return;

        var bufs = [_][]const u8{ line, "\n" };
        self.writer.writeVecAll(&bufs) catch {
            self.write_failed.store(true, .release);
            return;
        };
        self.writer.flush() catch {
            self.write_failed.store(true, .release);
            return;
        };
    }

    fn emitResult(self: *AcpServer, id_val: Value, result: Value) !void {
        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var o: json_util.ObjectMap = .empty;
        try json_util.putString(a, &o, "jsonrpc", "2.0");
        try json_util.putValue(a, &o, "id", id_val);
        try json_util.putValue(a, &o, "result", result);

        const encoded = try json_util.stringify(a, Value{ .object = o });
        self.emitJsonLine(encoded);
    }

    fn emitError(self: *AcpServer, id_val: Value, code: i64, message: []const u8) !void {
        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var err_obj: json_util.ObjectMap = .empty;
        try json_util.putInt(a, &err_obj, "code", code);
        try json_util.putString(a, &err_obj, "message", message);

        var o: json_util.ObjectMap = .empty;
        try json_util.putString(a, &o, "jsonrpc", "2.0");
        try json_util.putValue(a, &o, "id", id_val);
        try json_util.putValue(a, &o, "error", .{ .object = err_obj });

        const encoded = try json_util.stringify(a, Value{ .object = o });
        self.emitJsonLine(encoded);
    }

    fn emitSessionUpdate(self: *AcpServer, session_id: []const u8, update_obj: json_util.ObjectMap) void {
        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var params_obj: json_util.ObjectMap = .empty;
        json_util.putString(a, &params_obj, "sessionId", session_id) catch return;
        json_util.putValue(a, &params_obj, "update", .{ .object = update_obj }) catch return;

        var msg: json_util.ObjectMap = .empty;
        json_util.putString(a, &msg, "jsonrpc", "2.0") catch return;
        json_util.putString(a, &msg, "method", "session/update") catch return;
        json_util.putValue(a, &msg, "params", .{ .object = params_obj }) catch return;

        const encoded = json_util.stringify(a, Value{ .object = msg }) catch return;
        self.emitJsonLine(encoded);
    }

    fn emitPromptStopReason(self: *AcpServer, id_json: ?[]const u8, stop_reason: []const u8) void {
        const ij = id_json orelse return;
        var stack_buf: [512]u8 = undefined;
        if (std.fmt.bufPrint(
            &stack_buf,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"stopReason\":\"{s}\"}}}}",
            .{ ij, stop_reason },
        )) |line| {
            self.emitJsonLine(line);
            return;
        } else |_| {}

        if (std.fmt.allocPrint(
            self.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"stopReason\":\"{s}\"}}}}",
            .{ ij, stop_reason },
        )) |line| {
            defer self.allocator.free(line);
            self.emitJsonLine(line);
        } else |_| {
            self.emitJsonLine("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Out of memory\"}}");
        }
    }

    fn emitPromptError(self: *AcpServer, id_json: ?[]const u8, code: i64, message: []const u8) void {
        const ij = id_json orelse return;
        const built: ?[]u8 = blk: {
            var aa = std.heap.ArenaAllocator.init(self.allocator);
            defer aa.deinit();
            const a = aa.allocator();
            const id_val = json_util.parseLeaky(a, ij) catch break :blk null;
            var err_obj: json_util.ObjectMap = .empty;
            json_util.putInt(a, &err_obj, "code", code) catch break :blk null;
            json_util.putString(a, &err_obj, "message", message) catch break :blk null;
            var o: json_util.ObjectMap = .empty;
            json_util.putString(a, &o, "jsonrpc", "2.0") catch break :blk null;
            json_util.putValue(a, &o, "id", id_val) catch break :blk null;
            json_util.putValue(a, &o, "error", .{ .object = err_obj }) catch break :blk null;
            break :blk json_util.stringify(self.allocator, Value{ .object = o }) catch null;
        };
        if (built) |line| {
            defer self.allocator.free(line);
            self.emitJsonLine(line);
            return;
        }
        var stack_buf: [512]u8 = undefined;
        if (std.fmt.bufPrint(
            &stack_buf,
            "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"Out of memory\"}}}}",
            .{ ij, code },
        )) |line| {
            self.emitJsonLine(line);
        } else |_| {
            self.emitJsonLine("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Out of memory\"}}");
        }
    }
};

// ---- Helpers ----

const ToolTitleAndInput = struct {
    title: []const u8,
    raw_input: Value,
};

fn extractToolTitleAndInput(a: Allocator, raw_args: []const u8) ToolTitleAndInput {
    const default_title = "Run bash command";
    if (json_util.parseLeaky(a, raw_args)) |parsed| {
        const title = blk: {
            if (json_util.getString(parsed, "description")) |d| {
                const trimmed = std.mem.trim(u8, d, " \t\r\n");
                if (trimmed.len > 0) break :blk trimmed;
            }
            break :blk default_title;
        };
        return .{ .title = title, .raw_input = parsed };
    } else |_| {
        var fallback: json_util.ObjectMap = .empty;
        json_util.putString(a, &fallback, "raw", raw_args) catch {};
        return .{ .title = default_title, .raw_input = .{ .object = fallback } };
    }
}

fn resolveSessionDirOnDisk(allocator: Allocator, io: Io, home: []const u8, session_id: []const u8) !?[]u8 {
    if (session_id.len == 0) return null;
    // Reject path separators or traversal segments.
    if (std.mem.indexOfAny(u8, session_id, "/\\") != null or std.mem.eql(u8, session_id, ".") or std.mem.eql(u8, session_id, "..")) {
        return null;
    }

    // Check exact session directory first so an exact ID still resolves even if another ID shares its prefix.
    const sroot = try store.sessionsDir(allocator, home);
    defer allocator.free(sroot);

    const exact_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ sroot, session_id });
    const exact_sj = try std.fmt.allocPrint(allocator, "{s}/session.json", .{exact_dir});
    defer allocator.free(exact_sj);
    const exact_cfg = try std.fmt.allocPrint(allocator, "{s}/config.json", .{exact_dir});
    defer allocator.free(exact_cfg);

    if (store.fileExists(io, exact_sj) or store.fileExists(io, exact_cfg)) {
        return exact_dir;
    }
    allocator.free(exact_dir);

    return try store.findSessionByPrefix(allocator, io, home, session_id);
}

const SessionDiskInfo = struct {
    cwd: []u8,
    shell_mode: core.prompt.ShellMode,
};

fn readSessionDiskInfo(allocator: Allocator, io: Io, session_dir: []const u8, fallback_cwd: ?[]const u8) !SessionDiskInfo {
    var cwd_owned: ?[]u8 = null;
    var shell_mode: core.prompt.ShellMode = .fast;

    if (std.fmt.allocPrint(allocator, "{s}/session.json", .{session_dir})) |sj_path| {
        defer allocator.free(sj_path);
        if (store.readFileAllocAuto(allocator, io, sj_path, 256 * 1024)) |raw| {
            defer allocator.free(raw);
            if (json_util.parse(allocator, raw)) |p_val| {
                var p = p_val;
                defer p.deinit();
                if (json_util.getString(p.value, "cwd")) |c| {
                    if (c.len > 0) cwd_owned = allocator.dupe(u8, c) catch null;
                }
            } else |_| {}
        } else |_| {}
    } else |_| {}

    if (std.fmt.allocPrint(allocator, "{s}/config.json", .{session_dir})) |cfg_path| {
        defer allocator.free(cfg_path);
        if (store.readFileAllocAuto(allocator, io, cfg_path, 256 * 1024)) |raw| {
            defer allocator.free(raw);
            if (json_util.parse(allocator, raw)) |p_val| {
                var p = p_val;
                defer p.deinit();
                if (cwd_owned == null) {
                    if (json_util.getString(p.value, "workdir")) |wd| {
                        if (wd.len > 0) cwd_owned = allocator.dupe(u8, wd) catch null;
                    }
                }
                if (json_util.getString(p.value, "shell_mode")) |sm| {
                    shell_mode = core.prompt.ShellMode.fromString(sm);
                }
            } else |_| {}
        } else |_| {}
    } else |_| {}

    if (cwd_owned == null) {
        if (fallback_cwd) |fc| {
            if (fc.len > 0) cwd_owned = allocator.dupe(u8, fc) catch null;
        }
    }
    if (cwd_owned == null) {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.process.currentPath(io, &cwd_buf)) |n| {
            cwd_owned = allocator.dupe(u8, cwd_buf[0..n]) catch null;
        } else |_| {}
    }

    return .{
        .cwd = cwd_owned orelse try allocator.dupe(u8, "."),
        .shell_mode = shell_mode,
    };
}

pub const AcpCliOptions = struct {
    overrides: cli.CliOverrides = .{},
    show_help: bool = false,
};

pub const ParseAcpArgsError = error{
    UnknownFlag,
    MissingValue,
    InvalidValue,
    OutOfMemory,
};

pub fn parseAcpArgs(arena: Allocator, args: []const []const u8) ParseAcpArgsError!AcpCliOptions {
    var overrides = cli.CliOverrides{};
    var headers: std.ArrayList(cli.HeaderKV) = .empty;
    var show_help = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            show_help = true;
        } else if (std.mem.eql(u8, a, "--model")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            overrides.model = args[i];
        } else if (std.mem.eql(u8, a, "--effort")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            overrides.effort = args[i];
        } else if (std.mem.eql(u8, a, "--provider")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            if (!cli.isKnownProviderName(args[i])) return error.InvalidValue;
            overrides.provider = args[i];
        } else if (std.mem.eql(u8, a, "--api-base")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            overrides.api_base = args[i];
        } else if (std.mem.eql(u8, a, "--api-key-env")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            overrides.api_key_env = args[i];
        } else if (std.mem.eql(u8, a, "--auth")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            overrides.auth_mode = args[i];
        } else if (std.mem.eql(u8, a, "--shell-mode")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            overrides.shell_mode = args[i];
        } else if (std.mem.eql(u8, a, "--engine-plugin")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            if (args[i].len == 0) return error.InvalidValue;
            overrides.engine_plugin = args[i];
        } else if (std.mem.startsWith(u8, a, "--engine-plugin=")) {
            const v = a["--engine-plugin=".len..];
            if (v.len == 0) return error.InvalidValue;
            overrides.engine_plugin = v;
        } else if (std.mem.eql(u8, a, "--engine-config")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            overrides.engine_config = args[i];
        } else if (std.mem.startsWith(u8, a, "--engine-config=")) {
            const v = a["--engine-config=".len..];
            if (v.len == 0) return error.InvalidValue;
            overrides.engine_config = v;
        } else if (std.mem.eql(u8, a, "--no-stream")) {
            overrides.no_stream = true;
        } else if (std.mem.eql(u8, a, "--steerable")) {
            overrides.steerable = true;
        } else if (std.mem.eql(u8, a, "--no-project-instructions")) {
            overrides.no_project_instructions = true;
        } else if (std.mem.eql(u8, a, "--header")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            const raw = args[i];
            const colon = std.mem.indexOfScalar(u8, raw, ':') orelse return error.InvalidValue;
            const k = std.mem.trim(u8, raw[0..colon], " \t");
            const v = std.mem.trim(u8, raw[colon + 1 ..], " \t");
            if (k.len == 0) return error.InvalidValue;
            try headers.append(arena, .{ .name = k, .value = v });
        } else {
            return error.UnknownFlag;
        }
    }
    overrides.headers = headers.items;
    return .{ .overrides = overrides, .show_help = show_help };
}

/// CLI entry point for `hz acp`: runs the ACP JSON-RPC 2.0 server over stdio.
pub fn cmdAcp(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    var arg_arena = std.heap.ArenaAllocator.init(allocator);
    defer arg_arena.deinit();

    const parsed_args = parseAcpArgs(arg_arena.allocator(), args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownFlag, error.MissingValue, error.InvalidValue => {
            var ebuf: [256]u8 = undefined;
            var ew: Io.File.Writer = .init(.stderr(), io, &ebuf);
            ew.interface.print("hz acp: invalid arguments ({s}). Run `hz acp --help`.\n", .{@errorName(err)}) catch {};
            ew.interface.flush() catch {};
            return 2;
        },
    };
    if (parsed_args.show_help) {
        var hbuf: [2048]u8 = undefined;
        var hw: Io.File.Writer = .initStreaming(.stdout(), io, &hbuf);
        try hw.interface.writeAll(
            \\Usage: hz acp [options]
            \\
            \\Runs the Agent Client Protocol (ACP) JSON-RPC 2.0 server over stdio
            \\for Zed, Neovim, JetBrains, and Toad.
            \\
            \\Options:
            \\  --model MODEL                   Default model slug
            \\  --effort LEVEL                  Default reasoning effort (off|low|medium|high|xhigh|max)
            \\  --provider NAME                 openai-responses | anthropic | openai-chat | openrouter | gemini | cerebras
            \\  --api-base URL                  Default API base URL
            \\  --api-key-env VAR               Default API key env var
            \\  --auth MODE                     auto | chatgpt | api_key | none
            \\  --shell-mode MODE               fast | login | persistent
            \\  --engine-plugin PATH            Load one shared C-ABI engine plugin (.dylib/.so)
            \\  --engine-config JSON            JSON config passed to --engine-plugin
            \\  --header "Name: Value"          Add extra HTTP header (repeatable)
            \\  --no-stream                     Disable response streaming
            \\  --steerable                     Enable live WebSocket steering
            \\  --no-project-instructions       Skip project AGENTS.md and project skills
            \\  -h, --help                      Show this help
            \\
        );
        try hw.interface.flush();
        return 0;
    }

    signal_guard.ignoreSigPipe();

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var out_buf: [8192]u8 = undefined;
    var stdout_w = Io.File.stdout().writerStreaming(io, &out_buf);
    var in_buf: [8192]u8 = undefined;
    const stdin_file = Io.File.stdin();
    var stdin_r = stdin_file.readerStreaming(io, &in_buf);

    var server = try AcpServer.init(
        allocator,
        io,
        home,
        environ_map,
        &stdout_w.interface,
        parsed_args.overrides,
    );
    defer server.deinit();

    if (parsed_args.overrides.engine_plugin) |ep_path| {
        server.loadSharedEngine(ep_path, parsed_args.overrides.engine_config) catch |err| {
            var ebuf: [512]u8 = undefined;
            var ew: Io.File.Writer = .init(.stderr(), io, &ebuf);
            const ename = @errorName(err);
            if (std.mem.eql(u8, ename, "StaticBuildCannotDlopen")) {
                ew.interface.writeAll("hz acp: --engine-plugin requires a dynamically linked libc build on Linux (build with `zig build -Dlink-libc=true` or `zig build linux-gnu`)\n") catch {};
            } else {
                ew.interface.print("hz acp: failed to load engine plugin '{s}' ({s})\n", .{ ep_path, ename }) catch {};
            }
            ew.interface.flush() catch {};
            return 1;
        };
    }

    var stop_wakeup = stdio_rpc.StopWakeup.init();
    defer stop_wakeup.deinit();

    const StopBridge = struct {
        server: *AcpServer,
        wakeup: *stdio_rpc.StopWakeup,

        fn onSignal(ctx: *anyopaque, _: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.server.cancelAll();
            self.wakeup.trigger();
        }
    };
    var bridge = StopBridge{ .server = &server, .wakeup = &stop_wakeup };
    var sig_guard = signal_guard.SignalGuard.init(.{
        .stop_flag = &stop_wakeup.stop_flag,
        .on_signal = .{
            .ctx = @ptrCast(&bridge),
            .func = StopBridge.onSignal,
        },
    });
    sig_guard.install();
    defer sig_guard.deinit();

    const stdin_fd: ?std.posix.fd_t = if (comptime stdio_rpc.is_posix_stdio) stdin_file.handle else null;
    try server.serveInterruptible(&stdin_r.interface, stdin_fd, &stop_wakeup);
    const sig = sig_guard.triggeredSignal();
    return if (sig != 0) signal_guard.signalExitCode(sig) else 0;
}

// ============================================================================
// Unit Tests
// ============================================================================

fn testReadHttpRequest(allocator: Allocator, io: Io, stream: Io.net.Stream) ![]u8 {
    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const r = &sr.interface;

    var req_buf: std.ArrayList(u8) = .empty;
    errdefer req_buf.deinit(allocator);
    var hp: std.http.HeadParser = .{};

    while (hp.state != .finished) {
        const avail = r.peekGreedy(1) catch break;
        const consumed = hp.feed(avail);
        try req_buf.appendSlice(allocator, avail[0..consumed]);
        r.toss(consumed);
    }

    var content_len: usize = 0;
    var lines = std.mem.splitScalar(u8, req_buf.items, '\n');
    _ = lines.first();
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_len = std.fmt.parseInt(usize, val, 10) catch 0;
        }
    }

    var remaining = content_len;
    while (remaining > 0) {
        const avail = r.peekGreedy(1) catch break;
        const n = @min(avail.len, remaining);
        try req_buf.appendSlice(allocator, avail[0..n]);
        r.toss(n);
        remaining -= n;
    }
    return req_buf.toOwnedSlice(allocator);
}

fn testWriteSseResponse(io: Io, stream: Io.net.Stream, chunks: []const []const u8) !void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    const w = &sw.interface;

    try w.writeAll(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/event-stream\r\n" ++
            "Transfer-Encoding: chunked\r\n" ++
            "Connection: close\r\n\r\n",
    );
    try w.flush();

    for (chunks) |chunk| {
        try w.print("{x}\r\n{s}\r\n", .{ chunk.len, chunk });
        try w.flush();
    }
    try w.writeAll("0\r\n\r\n");
    try w.flush();
}

test "acp initialize -> session/new -> session/prompt with bash tool call and exact session/update stream" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand: [4]u8 = undefined;
    io.random(&rand);
    const rh = std.fmt.bytesToHex(rand, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-acp-test-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    const home = try std.fmt.allocPrint(gpa, "{s}/home", .{tmp_root});
    defer gpa.free(home);
    const ws_dir = try std.fmt.allocPrint(gpa, "{s}/workspace", .{tmp_root});
    defer gpa.free(ws_dir);
    try store.ensureDir(io, home);
    try store.ensureDir(io, ws_dir);

    // Put AGENTS.md in workspace to verify first-prompt `<context>` injection.
    const agents_path = try std.fmt.allocPrint(gpa, "{s}/AGENTS.md", .{ws_dir});
    defer gpa.free(agents_path);
    try store.writeFileAtomic(gpa, io, agents_path, "# ACP Test Workspace\nAlways verify bash output.\n", false);

    // Start mock OpenAI Responses loopback server handling 2 turns:
    // Turn 1: reasoning delta + bash tool call (`echo acp_bash_ok`)
    // Turn 2: streamed final assistant text (`All done!`)
    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var http_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer http_srv.deinit(io);
    const port = http_srv.socket.address.getPort();

    const MockSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        req1_body: ?[]u8 = null,
        req2_body: ?[]u8 = null,

        fn run(self: *@This()) !void {
            // Request 1: emit thought delta + function_call(bash)
            {
                const conn = try self.srv.accept(self.io);
                defer conn.close(self.io);
                self.req1_body = try testReadHttpRequest(self.alloc, self.io, conn);

                const sse1 = [_][]const u8{
                    "data: {\"type\":\"response.reasoning_summary_part.added\",\"output_index\":0,\"summary_index\":0}\n\n",
                    "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"Checking workspace via bash.\"}\n\n",
                    "data: {\"type\":\"response.reasoning_summary_part.done\",\"output_index\":0,\"summary_index\":0}\n\n",
                    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_acp_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo acp_bash_ok\\\",\\\"description\\\":\\\"Echo ACP check\\\"}\"}}\n\n",
                    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":50,\"output_tokens\":20}}}\n\n",
                    "data: [DONE]\n\n",
                };
                try testWriteSseResponse(self.io, conn, &sse1);
            }

            // Request 2: emit assistant message chunks + completed
            {
                const conn = try self.srv.accept(self.io);
                defer conn.close(self.io);
                self.req2_body = try testReadHttpRequest(self.alloc, self.io, conn);

                const sse2 = [_][]const u8{
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"All \"}\n\n",
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"done!\"}\n\n",
                    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"msg_1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"All done!\"}]}}\n\n",
                    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":80,\"output_tokens\":10}}}\n\n",
                    "data: [DONE]\n\n",
                };
                try testWriteSseResponse(self.io, conn, &sse2);
            }
        }
    };

    var mock = MockSrv{ .srv = &http_srv, .io = io, .alloc = gpa };
    defer {
        if (mock.req1_body) |b| gpa.free(b);
        if (mock.req2_body) |b| gpa.free(b);
    }
    var srv_future = try io.concurrent(MockSrv.run, .{&mock});

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var acp = try AcpServer.init(gpa, io, home, null, &out.writer, .{});
    defer acp.deinit();

    // 1. initialize
    try acp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    // 2. malformed JSON -> -32700
    try acp.handleLine("{not valid json");
    // 3. unknown method with id -> -32601
    try acp.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"unknown/method\"}");
    // 4. unknown notification (no id) -> ignored silently
    try acp.handleLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");

    // 5. session/new
    const new_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/new\",\"params\":{{\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"model\":\"gpt-6.1-sol\",\"shell_mode\":\"fast\"}}}}",
        .{ ws_dir, port },
    );
    defer gpa.free(new_req);
    try acp.handleLine(new_req);

    // Parse initial 4 responses (initialize, parse error, method not found, session/new).
    var session_id: []u8 = &.{};
    defer if (session_id.len > 0) gpa.free(session_id);
    {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
        var line_count: usize = 0;

        // Line 0: initialize
        const l0 = it.next().?;
        line_count += 1;
        var p0 = try json_util.parse(gpa, l0);
        defer p0.deinit();
        try std.testing.expectEqualStrings("2.0", json_util.getString(p0.value, "jsonrpc").?);
        try std.testing.expectEqual(@as(i64, 1), json_util.getInt(p0.value, "id").?);
        const r0 = p0.value.object.get("result").?;
        try std.testing.expectEqual(@as(i64, 1), json_util.getInt(r0, "protocolVersion").?);
        const caps = r0.object.get("agentCapabilities").?;
        try std.testing.expectEqual(true, json_util.getBool(caps, "loadSession").?);
        const pcaps = caps.object.get("promptCapabilities").?;
        try std.testing.expectEqual(true, json_util.getBool(pcaps, "image").?);
        try std.testing.expectEqual(false, json_util.getBool(pcaps, "audio").?);
        try std.testing.expectEqual(true, json_util.getBool(pcaps, "embeddedContext").?);
        const info = r0.object.get("agentInfo").?;
        try std.testing.expectEqualStrings("handz", json_util.getString(info, "name").?);
        try std.testing.expectEqualStrings("Handz (hz)", json_util.getString(info, "title").?);
        try std.testing.expectEqualStrings(core.version, json_util.getString(info, "version").?);
        try std.testing.expectEqual(@as(usize, 0), json_util.getArray(r0, "authMethods").?.len);

        // Line 1: parse error (-32700)
        const l1 = it.next().?;
        line_count += 1;
        var p1 = try json_util.parse(gpa, l1);
        defer p1.deinit();
        try std.testing.expect(p1.value.object.get("id").? == .null);
        try std.testing.expectEqual(ERR_PARSE, json_util.getInt(p1.value.object.get("error").?, "code").?);

        // Line 2: unknown method (-32601)
        const l2 = it.next().?;
        line_count += 1;
        var p2 = try json_util.parse(gpa, l2);
        defer p2.deinit();
        try std.testing.expectEqual(@as(i64, 2), json_util.getInt(p2.value, "id").?);
        try std.testing.expectEqual(ERR_METHOD_NOT_FOUND, json_util.getInt(p2.value.object.get("error").?, "code").?);

        // Line 3: session/new (unknown notification emitted nothing)
        const l3 = it.next().?;
        line_count += 1;
        var p3 = try json_util.parse(gpa, l3);
        defer p3.deinit();
        try std.testing.expectEqual(@as(i64, 3), json_util.getInt(p3.value, "id").?);
        const r3 = p3.value.object.get("result").?;
        session_id = try gpa.dupe(u8, json_util.getString(r3, "sessionId").?);
        try std.testing.expect(session_id.len > 0);
        try std.testing.expect(it.next() == null);
        try std.testing.expectEqual(@as(usize, 4), line_count);
    }

    const before_prompt_len = out.written().len;

    // 6. session/prompt with text + embedded resource + image block
    const prompt_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"Run bash check\"}},{{\"type\":\"resource\",\"resource\":{{\"uri\":\"file:///demo.zig\",\"text\":\"const x = 42;\"}}}},{{\"type\":\"image\",\"data\":\"iVBORw0KGgo=\",\"mimeType\":\"image/png\"}}]}}}}",
        .{session_id},
    );
    defer gpa.free(prompt_req);
    try acp.handleLine(prompt_req);

    // Wait for background worker thread + mock HTTP server to finish.
    acp.waitAll();
    try srv_future.await(io);

    // Verify request 1 carried `<context>` with AGENTS.md, embedded resource, and `input_image`!
    try std.testing.expect(mock.req1_body != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req1_body.?, "<context>") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req1_body.?, "ACP Test Workspace") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req1_body.?, "file:///demo.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req1_body.?, "const x = 42;") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req1_body.?, "input_image") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req1_body.?, "data:image/png;base64,iVBORw0KGgo=") != null);

    // Verify request 2 carried real `bash` tool output!
    try std.testing.expect(mock.req2_body != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req2_body.?, "acp_bash_ok") != null);

    // Inspect all emitted ACP `session/update` notifications and final response!
    const prompt_output = std.mem.trimEnd(u8, out.written()[before_prompt_len..], "\n");
    var saw_thought = false;
    var saw_tool_call = false;
    var saw_tool_update = false;
    var saw_final_resp = false;
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(gpa);

    var lines = std.mem.splitScalar(u8, prompt_output, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try json_util.parse(gpa, line);
        defer parsed.deinit();

        try std.testing.expectEqualStrings("2.0", json_util.getString(parsed.value, "jsonrpc").?);
        if (json_util.getString(parsed.value, "method")) |m| {
            try std.testing.expectEqualStrings("session/update", m);
            const params = parsed.value.object.get("params").?;
            try std.testing.expectEqualStrings(session_id, json_util.getString(params, "sessionId").?);
            const upd = params.object.get("update").?;
            const kind = json_util.getString(upd, "sessionUpdate").?;

            if (std.mem.eql(u8, kind, "agent_thought_chunk")) {
                const content = upd.object.get("content").?;
                try std.testing.expectEqualStrings("text", json_util.getString(content, "type").?);
                try std.testing.expectEqualStrings("Checking workspace via bash.", json_util.getString(content, "text").?);
                saw_thought = true;
            } else if (std.mem.eql(u8, kind, "tool_call")) {
                try std.testing.expectEqualStrings("call_acp_1", json_util.getString(upd, "toolCallId").?);
                try std.testing.expectEqualStrings("Echo ACP check", json_util.getString(upd, "title").?);
                try std.testing.expectEqualStrings("bash", json_util.getString(upd, "name").?);
                try std.testing.expectEqualStrings("execute", json_util.getString(upd, "kind").?);
                try std.testing.expectEqualStrings("in_progress", json_util.getString(upd, "status").?);
                const raw_in = upd.object.get("rawInput").?;
                try std.testing.expectEqualStrings("echo acp_bash_ok", json_util.getString(raw_in, "command").?);
                saw_tool_call = true;
            } else if (std.mem.eql(u8, kind, "tool_call_update")) {
                try std.testing.expectEqualStrings("call_acp_1", json_util.getString(upd, "toolCallId").?);
                try std.testing.expectEqualStrings("completed", json_util.getString(upd, "status").?);
                const raw_out = upd.object.get("rawOutput").?;
                const out_txt = json_util.getString(raw_out, "output").?;
                try std.testing.expect(std.mem.indexOf(u8, out_txt, "acp_bash_ok") != null);
                const carr = json_util.getArray(upd, "content").?;
                try std.testing.expectEqual(@as(usize, 1), carr.len);
                try std.testing.expectEqualStrings("content", json_util.getString(carr[0], "type").?);
                const inner = carr[0].object.get("content").?;
                try std.testing.expectEqualStrings("text", json_util.getString(inner, "type").?);
                try std.testing.expect(std.mem.indexOf(u8, json_util.getString(inner, "text").?, "acp_bash_ok") != null);
                saw_tool_update = true;
            } else if (std.mem.eql(u8, kind, "agent_message_chunk")) {
                const content = upd.object.get("content").?;
                try std.testing.expectEqualStrings("text", json_util.getString(content, "type").?);
                try msg_buf.appendSlice(gpa, json_util.getString(content, "text").?);
            }
        } else {
            try std.testing.expectEqual(@as(i64, 4), json_util.getInt(parsed.value, "id").?);
            const res = parsed.value.object.get("result").?;
            try std.testing.expectEqualStrings("end_turn", json_util.getString(res, "stopReason").?);
            saw_final_resp = true;
        }
    }

    try std.testing.expect(saw_thought);
    try std.testing.expect(saw_tool_call);
    try std.testing.expect(saw_tool_update);
    try std.testing.expectEqualStrings("All done!", msg_buf.items);
    try std.testing.expect(saw_final_resp);
}

test "acp session/load on existing session (exact, prefix, missing -> -32602) and serve(*Io.Reader)" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand: [4]u8 = undefined;
    io.random(&rand);
    const rh = std.fmt.bytesToHex(rand, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-acp-load-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    // Start mock OpenAI Responses loopback server for one follow-up prompt on the loaded session.
    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var http_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer http_srv.deinit(io);
    const port = http_srv.socket.address.getPort();

    const api_base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1", .{port});
    defer gpa.free(api_base);

    const cfg_json = try cli.buildSessionConfigJson(gpa, io, home, home, null, .{
        .provider = "openai-responses",
        .api_base = api_base,
        .model = "gpt-6.1-sol",
        .shell_mode = "fast",
    });
    defer gpa.free(cfg_json);

    // Create an existing session on disk with an existing transcript.json (simulating prior turns).
    const sdir = try store.createSessionDir(gpa, io, home, home, true, cfg_json);
    defer gpa.free(sdir);
    const existing_id = std.fs.path.basename(sdir);
    const tr_path = try std.fmt.allocPrint(gpa, "{s}/transcript.json", .{sdir});
    defer gpa.free(tr_path);
    try store.writeFileAtomic(
        gpa,
        io,
        tr_path,
        "{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hi\"}]},{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello\"}]}]}\n",
        false,
    );
    const meta_path = try std.fmt.allocPrint(gpa, "{s}/.state/meta.json", .{sdir});
    defer gpa.free(meta_path);
    try store.writeFileAtomic(gpa, io, meta_path, "{\"turn\":1,\"session_id\":\"00000000000040008000000000000002\"}\n", false);

    // 1. Test `serve(*Io.Reader)` with initialize + missing session/load (-32602) + prefix session/load ({}) + exact session/load ({})
    {
        const prefix = existing_id[0..@min(existing_id.len, 15)];
        const input_ndjson = try std.fmt.allocPrint(
            gpa,
            "{{\"jsonrpc\":\"2.0\",\"id\":\"init\",\"method\":\"initialize\"}}\n" ++
                "{{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"session/load\",\"params\":{{\"sessionId\":\"nonexistent-session\"}}}}\n" ++
                "{{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"session/load\",\"params\":{{\"sessionId\":\"{s}\"}}}}\n" ++
                "{{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"session/load\",\"params\":{{\"sessionId\":\"{s}\"}}}}\n",
            .{ prefix, existing_id },
        );
        defer gpa.free(input_ndjson);

        var reader = Io.Reader.fixed(input_ndjson);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();

        var acp = try AcpServer.init(gpa, io, home, null, &out.writer, .{});
        defer acp.deinit();
        try acp.serve(&reader);

        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
        // initialize
        var p0 = try json_util.parse(gpa, it.next().?);
        defer p0.deinit();
        try std.testing.expectEqualStrings("init", json_util.getString(p0.value, "id").?);
        try std.testing.expect(p0.value.object.get("result") != null);

        // missing session/load -> -32602
        var p1 = try json_util.parse(gpa, it.next().?);
        defer p1.deinit();
        try std.testing.expectEqual(@as(i64, 10), json_util.getInt(p1.value, "id").?);
        try std.testing.expectEqual(ERR_INVALID_PARAMS, json_util.getInt(p1.value.object.get("error").?, "code").?);

        // prefix session/load -> {}
        var p2 = try json_util.parse(gpa, it.next().?);
        defer p2.deinit();
        try std.testing.expectEqual(@as(i64, 11), json_util.getInt(p2.value, "id").?);
        try std.testing.expect(p2.value.object.get("result").? == .object);
        try std.testing.expectEqual(@as(usize, 0), p2.value.object.get("result").?.object.count());

        // exact session/load -> {}
        var p3 = try json_util.parse(gpa, it.next().?);
        defer p3.deinit();
        try std.testing.expectEqual(@as(i64, 12), json_util.getInt(p3.value, "id").?);
        try std.testing.expect(p3.value.object.get("result").? == .object);
        try std.testing.expectEqual(@as(usize, 0), p3.value.object.get("result").?.object.count());
        try std.testing.expect(it.next() == null);
    }

    // 2. Prompt the loaded session and verify it continues cleanly without re-prepending `<context>`.
    const MockLoadSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        req_body: ?[]u8 = null,

        fn run(self: *@This()) !void {
            const conn = try self.srv.accept(self.io);
            defer conn.close(self.io);
            self.req_body = try testReadHttpRequest(self.alloc, self.io, conn);
            const sse = [_][]const u8{
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Continued!\"}\n\n",
                "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"msg_2\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Continued!\"}]}}\n\n",
                "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_load\",\"status\":\"completed\",\"usage\":{\"input_tokens\":20,\"output_tokens\":5}}}\n\n",
                "data: [DONE]\n\n",
            };
            try testWriteSseResponse(self.io, conn, &sse);
        }
    };

    var mock = MockLoadSrv{ .srv = &http_srv, .io = io, .alloc = gpa };
    defer if (mock.req_body) |b| gpa.free(b);
    var fut = try io.concurrent(MockLoadSrv.run, .{&mock});

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var acp = try AcpServer.init(gpa, io, home, null, &out.writer, .{});
    defer acp.deinit();

    const load_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/load\",\"params\":{{\"sessionId\":\"{s}\"}}}}",
        .{existing_id},
    );
    defer gpa.free(load_req);
    try acp.handleLine(load_req);

    const prompt_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"follow up\"}}]}}}}",
        .{existing_id},
    );
    defer gpa.free(prompt_req);
    try acp.handleLine(prompt_req);

    acp.waitAll();
    try fut.await(io);

    try std.testing.expect(mock.req_body != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req_body.?, "follow up") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.req_body.?, "<context>") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"Continued!\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"stopReason\":\"end_turn\"") != null);
}

test "acp session/cancel mid-turn returns stopReason cancelled immediately" {
    if (comptime !(build_options.enable_net and build_options.enable_responses)) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand: [4]u8 = undefined;
    io.random(&rand);
    const rh = std.fmt.bytesToHex(rand, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-acp-cancel-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    // Mock loopback server that sends one SSE delta chunk and then stalls until released.
    const listen_addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var http_srv = try listen_addr.listen(io, .{ .reuse_address = true });
    defer http_srv.deinit(io);
    const port = http_srv.socket.address.getPort();

    const StallSrv = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        release: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) !void {
            const conn = try self.srv.accept(self.io);
            defer conn.close(self.io);
            const req = try testReadHttpRequest(self.alloc, self.io, conn);
            self.alloc.free(req);

            var wbuf: [1024]u8 = undefined;
            var sw = conn.writer(self.io, &wbuf);
            const w = &sw.interface;

            try w.writeAll(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: text/event-stream\r\n" ++
                    "Transfer-Encoding: chunked\r\n" ++
                    "Connection: close\r\n\r\n",
            );
            const chunk = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Streaming before cancel...\"}\n\n";
            try w.print("{x}\r\n{s}\r\n", .{ chunk.len, chunk });
            try w.flush();

            // Hold the stream open until the client finishes cancelling (up to 5s safety bound).
            var waited_ms: usize = 0;
            while (!self.release.load(.seq_cst) and waited_ms < 5000) : (waited_ms += 10) {
                self.io.sleep(.fromMilliseconds(10), .awake) catch {};
            }
        }
    };

    var stall = StallSrv{ .srv = &http_srv, .io = io, .alloc = gpa };
    var fut = try io.concurrent(StallSrv.run, .{&stall});
    defer {
        stall.release.store(true, .seq_cst);
        fut.await(io) catch {};
    }

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var acp = try AcpServer.init(gpa, io, home, null, &out.writer, .{});
    defer acp.deinit();

    const new_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{{\"cwd\":\"{s}\",\"provider\":\"openai-responses\",\"api_base\":\"http://127.0.0.1:{d}/v1\",\"model\":\"gpt-6.1-sol\",\"shell_mode\":\"fast\"}}}}",
        .{ home, port },
    );
    defer gpa.free(new_req);
    try acp.handleLine(new_req);

    // Extract sessionId
    var p_new = try json_util.parse(gpa, std.mem.trimEnd(u8, out.written(), "\n"));
    defer p_new.deinit();
    const sid = try gpa.dupe(u8, json_util.getString(p_new.value.object.get("result").?, "sessionId").?);
    defer gpa.free(sid);

    const before_prompt_len = out.written().len;

    // Launch turn on background worker thread.
    const prompt_req = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"long task\"}}]}}}}",
        .{sid},
    );
    defer gpa.free(prompt_req);
    try acp.handleLine(prompt_req);

    // Wait until the first streaming notification arrives, proving we are genuinely mid-turn!
    var saw_stream = false;
    var waited: usize = 0;
    while (waited < 3000) : (waited += 5) {
        try acp.write_mutex.lock(io);
        const found = std.mem.indexOf(u8, out.written()[before_prompt_len..], "Streaming before cancel...") != null;
        acp.write_mutex.unlock(io);
        if (found) {
            saw_stream = true;
            break;
        }
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(saw_stream);

    // Send `session/cancel` notification (no `id`).
    const cancel_notif = try std.fmt.allocPrint(
        gpa,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{{\"sessionId\":\"{s}\"}}}}",
        .{sid},
    );
    defer gpa.free(cancel_notif);
    try acp.handleLine(cancel_notif);

    // Worker must exit promptly with `stopReason: "cancelled"` matching original id=99.
    acp.waitAll();
    stall.release.store(true, .seq_cst);

    const tail = std.mem.trimEnd(u8, out.written()[before_prompt_len..], "\n");
    var saw_cancelled = false;
    var response_count: usize = 0;
    var it = std.mem.splitScalar(u8, tail, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try json_util.parse(gpa, line);
        defer parsed.deinit();
        if (parsed.value.object.get("method") == null) {
            response_count += 1;
            try std.testing.expectEqual(@as(i64, 99), json_util.getInt(parsed.value, "id").?);
            const res = parsed.value.object.get("result").?;
            try std.testing.expectEqualStrings("cancelled", json_util.getString(res, "stopReason").?);
            saw_cancelled = true;
        }
    }
    try std.testing.expect(saw_cancelled);
    try std.testing.expectEqual(@as(usize, 1), response_count);
}

test "acp parseAcpArgs parses --engine-plugin, --engine-config, and defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Defaults
    const def = try parseAcpArgs(a, &.{});
    try std.testing.expect(!def.show_help);
    try std.testing.expect(def.overrides.engine_plugin == null);
    try std.testing.expect(def.overrides.engine_config == null);

    // Space-separated flags
    const parsed = try parseAcpArgs(a, &.{
        "--model",
        "qwen3-local",
        "--effort",
        "off",
        "--provider",
        "openrouter",
        "--engine-plugin",
        "/tmp/libmock_engine_plugin.dylib",
        "--engine-config",
        "{\"delay_ms\":5,\"gpu\":0}",
    });
    try std.testing.expect(!parsed.show_help);
    try std.testing.expectEqualStrings("qwen3-local", parsed.overrides.model.?);
    try std.testing.expectEqualStrings("off", parsed.overrides.effort.?);
    try std.testing.expectEqualStrings("openrouter", parsed.overrides.provider.?);
    try std.testing.expectEqualStrings("/tmp/libmock_engine_plugin.dylib", parsed.overrides.engine_plugin.?);
    try std.testing.expectEqualStrings("{\"delay_ms\":5,\"gpu\":0}", parsed.overrides.engine_config.?);

    // `=`-separated flags and --help
    const eq_parsed = try parseAcpArgs(a, &.{
        "--engine-plugin=/opt/libqwengine.so",
        "--engine-config={\"threads\":8}",
        "--help",
    });
    try std.testing.expect(eq_parsed.show_help);
    try std.testing.expectEqualStrings("/opt/libqwengine.so", eq_parsed.overrides.engine_plugin.?);
    try std.testing.expectEqualStrings("{\"threads\":8}", eq_parsed.overrides.engine_config.?);

    // Fail closed on unknown flags, missing values, bad --header, and unknown --provider
    try std.testing.expectError(error.UnknownFlag, parseAcpArgs(a, &.{"--bogus"}));
    try std.testing.expectError(error.MissingValue, parseAcpArgs(a, &.{"--model"}));
    try std.testing.expectError(error.MissingValue, parseAcpArgs(a, &.{"--header"}));
    try std.testing.expectError(error.InvalidValue, parseAcpArgs(a, &.{ "--header", "NoColon" }));
    try std.testing.expectError(error.InvalidValue, parseAcpArgs(a, &.{ "--header", ": empty-key" }));
    try std.testing.expectError(error.InvalidValue, parseAcpArgs(a, &.{ "--provider", "bogus-prov" }));
}

test "acp: findLoadedSession rejects empty sessionId and emitPromptStopReason/Error preserve raw id on OOM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const rh = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-acp-hardening-{s}", .{&rh});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }

    var out_w: Io.Writer.Allocating = .init(gpa);
    defer out_w.deinit();

    var srv = try AcpServer.init(gpa, io, home, null, &out_w.writer, .{});
    defer srv.deinit();

    try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{}}");
    try std.testing.expect(srv.findLoadedSession("") == null);

    // Inject FailingAllocator for emitPromptStopReason / emitPromptError -> raw id preserved via stack fallback.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const orig_alloc = srv.allocator;
    srv.allocator = failing.allocator();
    defer srv.allocator = orig_alloc;

    out_w.clearRetainingCapacity();
    srv.emitPromptStopReason("\"req-42\"", "end_turn");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"req-42\",\"result\":{\"stopReason\":\"end_turn\"}}\n", out_w.written());

    out_w.clearRetainingCapacity();
    srv.emitPromptError("99", ERR_INTERNAL, "boom");
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":99,\"error\":{\"code\":-32603,\"message\":\"Out of memory\"}}\n", out_w.written());
}
