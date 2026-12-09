const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const pmod = core.providers.mod;

const store = @import("../store.zig");
const http = @import("../http.zig");
const ws = @import("../ws.zig");
const engine_plugin = @import("../engine_plugin.zig");
const config = @import("config.zig");
const runner = @import("../runner.zig");

const Value = json_util.Value;

pub const NoNetSocketGuard = struct {
    pub fn reset(_: *@This(), _: Io) void {}
    pub fn abort(_: *@This(), _: Io) void {}
};
pub const NetSocketGuard = if (build_options.enable_net) http.SocketGuard else NoNetSocketGuard;
pub const NetWsClientPtr = if (build_options.enable_net) ?*ws.WsClient else ?*anyopaque;

pub const TransportContext = struct {
    session_dir: []const u8,
    environ_map: ?*const std.process.Environ.Map = null,
    sink: ?config.EventSink = null,
    control: ?*runner.RunControl = null,
};

pub const PersistentWs = if (build_options.enable_net) struct {
    client: ?ws.WsClient = null,
    url: []u8 = &.{},
    headers_hash: [32]u8 = @splat(0),

    pub fn init() @This() {
        return .{};
    }

    pub fn deinit(self: *@This(), allocator: Allocator) void {
        self.close(allocator);
    }

    pub fn close(self: *@This(), allocator: Allocator) void {
        if (self.client) |*c| {
            c.deinit();
            self.client = null;
        }
        if (self.url.len > 0) {
            allocator.free(self.url);
            self.url = &.{};
        }
        self.headers_hash = @splat(0);
    }

    pub fn matches(self: *const @This(), url: []const u8, headers_hash: [32]u8) bool {
        return self.client != null and
            std.mem.eql(u8, self.url, url) and
            std.mem.eql(u8, &self.headers_hash, &headers_hash);
    }
} else struct {
    pub fn init() @This() {
        return .{};
    }
    pub fn deinit(_: *@This(), _: Allocator) void {}
    pub fn close(_: *@This(), _: Allocator) void {}
};

pub fn hashHeaders(headers: []const pmod.Header) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (headers) |h| {
        var lens: [16]u8 = undefined;
        std.mem.writeInt(u64, lens[0..8], h.name.len, .little);
        std.mem.writeInt(u64, lens[8..16], h.value.len, .little);
        hasher.update(&lens);
        hasher.update(h.name);
        hasher.update(h.value);
    }
    return hasher.finalResult();
}

const SseStreamBridge = struct {
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    trace_dir: []const u8,
    sess: *harness.Session,
    sink: ?config.EventSink,
    control: ?*runner.RunControl,
    persist_mode: store.PersistMode,
    log_handles: ?*config.SessionLogHandles,

    fn onChunk(ctx_ptr: *anyopaque, chunk: []const u8) anyerror!void {
        const self: *SseStreamBridge = @ptrCast(@alignCast(ctx_ptr));
        if (self.control) |c| {
            if (c.isCancelled()) {
                self.sess.cancel();
                return error.Cancelled;
            }
            try c.drainSteers(self.sess, null);
        }
        try self.sess.feedSseChunk(chunk, store.nowMs(self.io));
        if (self.sess.pending_events.items.len > 0 or
            self.sess.pending_journal.items.len > 0 or
            self.sess.trace.pending_blobs.items.len > 0 or
            self.sess.trace.pending_requests.items.len > 0)
        {
            try config.flushEventsAndLogs(
                self.allocator,
                self.io,
                self.session_dir,
                self.trace_dir,
                self.sess,
                self.sink,
                self.persist_mode,
                self.log_handles,
            );
        }
    }
};

pub fn executeHttpRequest(
    allocator: Allocator,
    io: Io,
    transport: *http.SessionTransport,
    tctx: TransportContext,
    sess: *harness.Session,
    guard: *http.SocketGuard,
    url: []const u8,
    headers: []const pmod.Header,
    body_json: []const u8,
    is_stream: bool,
    idle_timeout_ms: u32,
    trace_dir: []const u8,
    persist_mode: store.PersistMode,
    log_handles: ?*config.SessionLogHandles,
) !void {
    if (tctx.control) |c| {
        if (c.isCancelled()) {
            transport.resetConnections();
            sess.cancel();
            return;
        }
    }
    guard.reset(io);
    if (tctx.control) |c| {
        if (c.isCancelled()) {
            transport.resetConnections();
            sess.cancel();
            return;
        }
    }

    var bridge = SseStreamBridge{
        .allocator = allocator,
        .io = io,
        .session_dir = tctx.session_dir,
        .trace_dir = trace_dir,
        .sess = sess,
        .sink = tctx.sink,
        .control = tctx.control,
        .persist_mode = persist_mode,
        .log_handles = log_handles,
    };
    const cb = http.ChunkCallback{
        .ctx = @ptrCast(&bridge),
        .func = SseStreamBridge.onChunk,
    };

    const res = transport.postWithTimeout(
        url,
        headers,
        body_json,
        is_stream,
        guard,
        if (is_stream) cb else null,
        idle_timeout_ms,
    );
    if (res) |resp_val| {
        var resp = resp_val;
        defer resp.deinit(allocator);
        if (resp.streamed) {
            try sess.feedSseEof(resp.retry_after, store.nowMs(io));
        } else {
            try sess.feedHttpResponse(resp.status, resp.retry_after, resp.body, store.nowMs(io));
        }
    } else |err| {
        if (err == error.Cancelled or (tctx.control != null and tctx.control.?.isCancelled())) {
            transport.resetConnections();
            sess.cancel();
            return;
        }
        if (err == error.TlsDisabled or err == error.NetworkDisabled) {
            return err;
        }
        const nk = http.classifyNetworkError(err);
        try sess.feedNetworkError(nk, @errorName(err), store.nowMs(io));
    }
}

pub const ExtractedEngineParams = struct {
    prompt: []const u8,
    messages_json: []const u8,
    tools_json: []const u8,
    max_tokens: u32,
    temperature: f32,
};

fn applyMaxTokensAndTempFromObj(obj: Value, max_tokens: *u32, temperature: *f32) void {
    if (obj != .object) return;
    if (json_util.getInt(obj, "max_output_tokens") orelse
        json_util.getInt(obj, "max_completion_tokens") orelse
        json_util.getInt(obj, "max_tokens")) |mt|
    {
        if (mt > 0) {
            max_tokens.* = @intCast(@min(@as(u64, @intCast(mt)), std.math.maxInt(u32)));
        }
    }
    if (json_util.getFloat(obj, "temperature")) |temp| {
        if (std.math.isFinite(temp)) {
            temperature.* = @floatCast(temp);
        }
    }
}

fn joinWireItemsJsonArray(aa: Allocator, items: []const []const u8) Allocator.Error![]const u8 {
    if (items.len == 0) return "[]";
    var total: usize = 2 + (items.len - 1);
    for (items) |it| total += it.len;
    const buf = try aa.alloc(u8, total);
    var pos: usize = 0;
    buf[pos] = '[';
    pos += 1;
    for (items, 0..) |it, idx| {
        if (idx > 0) {
            buf[pos] = ',';
            pos += 1;
        }
        @memcpy(buf[pos .. pos + it.len], it);
        pos += it.len;
    }
    buf[pos] = ']';
    return buf;
}

/// Extracts `EnginePlugin` `GenerateParams` inputs directly from `BuiltRequest.{system_prompt,
/// wire_items_json, tools_json}` with zero JSON re-parsing on the hot path, falling back to
/// parsing `body_json` only when `wire_items_json` is empty and `body_json` is non-empty.
pub fn extractEngineParams(
    aa: Allocator,
    sess: *const harness.Session,
    built_req_opt: ?*const pmod.BuiltRequest,
    body_json: []const u8,
) !ExtractedEngineParams {
    var prompt: []const u8 = sess.rendered_prompt;
    var messages_json: []const u8 = "[]";
    var tools_json: []const u8 = "[]";
    var max_tokens: u32 = if (sess.cfg.max_output_tokens) |mt|
        @intCast(@min(mt, std.math.maxInt(u32)))
    else
        0;
    var temperature: f32 = 0.0;

    if (built_req_opt) |br| {
        if (br.system_prompt.len > 0) prompt = br.system_prompt;
        if (br.tools_json) |tj| tools_json = tj;
        if (br.trace_frame == .object) {
            applyMaxTokensAndTempFromObj(br.trace_frame, &max_tokens, &temperature);
        } else if (br.trace_body == .object) {
            applyMaxTokensAndTempFromObj(br.trace_body, &max_tokens, &temperature);
        }
        if (br.wire_items_json.len > 0) {
            messages_json = try joinWireItemsJsonArray(aa, br.wire_items_json);
            return .{
                .prompt = prompt,
                .messages_json = messages_json,
                .tools_json = tools_json,
                .max_tokens = max_tokens,
                .temperature = temperature,
            };
        }
    }

    const raw_body = if (built_req_opt) |br|
        (if (br.body_json.len > 0) br.body_json else body_json)
    else
        body_json;
    if (raw_body.len == 0) {
        return .{
            .prompt = prompt,
            .messages_json = messages_json,
            .tools_json = tools_json,
            .max_tokens = max_tokens,
            .temperature = temperature,
        };
    }
    messages_json = raw_body;

    if (json_util.parseLeaky(aa, raw_body)) |root| {
        if (root == .object) {
            if (root.object.get("instructions")) |iv| {
                if (iv == .string) prompt = iv.string;
            } else if (root.object.get("system")) |sv| {
                switch (sv) {
                    .string => |s| prompt = s,
                    .array => |arr| {
                        var joined: std.ArrayList(u8) = .empty;
                        for (arr.items) |part| {
                            if (json_util.getString(part, "text")) |t| {
                                if (joined.items.len > 0) try joined.append(aa, '\n');
                                try joined.appendSlice(aa, t);
                            }
                        }
                        if (joined.items.len > 0) prompt = joined.items;
                    },
                    else => {},
                }
            }

            if (root.object.get("input")) |inp| {
                if (json_util.stringify(aa, inp)) |s| {
                    messages_json = s;
                } else |_| {}
            } else if (root.object.get("messages")) |msgs| {
                if (json_util.stringify(aa, msgs)) |s| {
                    messages_json = s;
                } else |_| {}
            }

            if (root.object.get("tools")) |tv| {
                if (json_util.stringify(aa, tv)) |s| {
                    tools_json = s;
                } else |_| {}
            }

            applyMaxTokensAndTempFromObj(root, &max_tokens, &temperature);
        }
    } else |_| {}

    return .{
        .prompt = prompt,
        .messages_json = messages_json,
        .tools_json = tools_json,
        .max_tokens = max_tokens,
        .temperature = temperature,
    };
}

fn jsonGetU64(obj: Value, key: []const u8) u64 {
    const v = json_util.getInt(obj, key) orelse return 0;
    return if (v > 0) @intCast(v) else 0;
}

fn clampU64ToI64(v: u64) i64 {
    return @intCast(@min(v, @as(u64, std.math.maxInt(i64))));
}

/// Synthesizes or patches the provider-appropriate `"usage"` object on an `EnginePlugin`
/// JSON response when `result` supplies non-zero token counts and `resp_json` lacks `"usage"`
/// or reports zeros for those counters. Returns `resp_json` unchanged when no patch is needed.
pub fn patchEngineResponseUsage(
    aa: Allocator,
    provider: pmod.ProviderKind,
    resp_json: []const u8,
    result: engine_plugin.GenerateResult,
) Allocator.Error![]const u8 {
    if (result.prompt_tokens == 0 and result.cached_tokens == 0 and result.output_tokens == 0) {
        return resp_json;
    }

    var root = json_util.parseLeaky(aa, resp_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return resp_json,
    };
    if (root != .object) return resp_json;

    const existing_usage: ?Value = if (root.object.get("usage")) |uv|
        (if (uv == .object) uv else null)
    else
        null;

    var usage_obj: json_util.ObjectMap = if (existing_usage) |eu| eu.object else .empty;
    var patched = (existing_usage == null);

    switch (provider) {
        .openai_responses => {
            const cur_in = if (existing_usage) |eu| jsonGetU64(eu, "input_tokens") else 0;
            const cur_out = if (existing_usage) |eu| jsonGetU64(eu, "output_tokens") else 0;
            const cur_itd: ?Value = if (existing_usage) |eu|
                (if (eu.object.get("input_tokens_details")) |d| (if (d == .object) d else null) else null)
            else
                null;
            const cur_cached = if (cur_itd) |d| jsonGetU64(d, "cached_tokens") else 0;

            if (result.prompt_tokens > 0 and cur_in == 0) {
                try json_util.putInt(aa, &usage_obj, "input_tokens", clampU64ToI64(result.prompt_tokens));
                patched = true;
            }
            if (result.output_tokens > 0 and cur_out == 0) {
                try json_util.putInt(aa, &usage_obj, "output_tokens", clampU64ToI64(result.output_tokens));
                patched = true;
            }
            if (result.cached_tokens > 0 and cur_cached == 0) {
                var itd_obj: json_util.ObjectMap = if (cur_itd) |d| d.object else .empty;
                try json_util.putInt(aa, &itd_obj, "cached_tokens", clampU64ToI64(result.cached_tokens));
                try json_util.putValue(aa, &usage_obj, "input_tokens_details", .{ .object = itd_obj });
                patched = true;
            }
        },
        .openai_chat => {
            const cur_in = if (existing_usage) |eu| jsonGetU64(eu, "prompt_tokens") else 0;
            const cur_out = if (existing_usage) |eu| jsonGetU64(eu, "completion_tokens") else 0;
            const cur_ptd: ?Value = if (existing_usage) |eu|
                (if (eu.object.get("prompt_tokens_details")) |d| (if (d == .object) d else null) else null)
            else
                null;
            const cur_cached_detail = if (cur_ptd) |d| jsonGetU64(d, "cached_tokens") else 0;
            const cur_cached_hit = if (existing_usage) |eu| jsonGetU64(eu, "prompt_cache_hit_tokens") else 0;
            const cur_cached = @max(cur_cached_detail, cur_cached_hit);

            var eff_in = cur_in;
            var eff_out = cur_out;
            if (result.prompt_tokens > 0 and cur_in == 0) {
                try json_util.putInt(aa, &usage_obj, "prompt_tokens", clampU64ToI64(result.prompt_tokens));
                eff_in = result.prompt_tokens;
                patched = true;
            }
            if (result.output_tokens > 0 and cur_out == 0) {
                try json_util.putInt(aa, &usage_obj, "completion_tokens", clampU64ToI64(result.output_tokens));
                eff_out = result.output_tokens;
                patched = true;
            }
            if (result.cached_tokens > 0 and cur_cached == 0) {
                var ptd_obj: json_util.ObjectMap = if (cur_ptd) |d| d.object else .empty;
                try json_util.putInt(aa, &ptd_obj, "cached_tokens", clampU64ToI64(result.cached_tokens));
                try json_util.putValue(aa, &usage_obj, "prompt_tokens_details", .{ .object = ptd_obj });
                patched = true;
            }
            const cur_total = if (existing_usage) |eu| jsonGetU64(eu, "total_tokens") else 0;
            if (patched and cur_total == 0 and (eff_in > 0 or eff_out > 0)) {
                try json_util.putInt(aa, &usage_obj, "total_tokens", clampU64ToI64(eff_in +| eff_out));
            }
        },
        .anthropic => {
            const cur_raw_in = if (existing_usage) |eu| jsonGetU64(eu, "input_tokens") else 0;
            const cur_cache_read = if (existing_usage) |eu| jsonGetU64(eu, "cache_read_input_tokens") else 0;
            const cur_cache_write = if (existing_usage) |eu| jsonGetU64(eu, "cache_creation_input_tokens") else 0;
            const cur_total_in = cur_raw_in +| cur_cache_read +| cur_cache_write;
            const cur_out = if (existing_usage) |eu| jsonGetU64(eu, "output_tokens") else 0;

            if (result.prompt_tokens > 0 and cur_total_in == 0) {
                if (result.cached_tokens > 0) {
                    const uncached = result.prompt_tokens -| result.cached_tokens;
                    try json_util.putInt(aa, &usage_obj, "input_tokens", clampU64ToI64(uncached));
                    try json_util.putInt(aa, &usage_obj, "cache_read_input_tokens", clampU64ToI64(result.cached_tokens));
                } else {
                    try json_util.putInt(aa, &usage_obj, "input_tokens", clampU64ToI64(result.prompt_tokens));
                }
                patched = true;
            } else if (result.cached_tokens > 0 and cur_cache_read == 0) {
                try json_util.putInt(aa, &usage_obj, "cache_read_input_tokens", clampU64ToI64(result.cached_tokens));
                if (result.prompt_tokens > 0 and cur_raw_in == result.prompt_tokens and cur_raw_in >= result.cached_tokens) {
                    try json_util.putInt(aa, &usage_obj, "input_tokens", clampU64ToI64(cur_raw_in - result.cached_tokens));
                }
                patched = true;
            }
            if (result.output_tokens > 0 and cur_out == 0) {
                try json_util.putInt(aa, &usage_obj, "output_tokens", clampU64ToI64(result.output_tokens));
                patched = true;
            }
        },
    }

    if (!patched) return resp_json;
    try json_util.putValue(aa, &root.object, "usage", .{ .object = usage_obj });
    return json_util.stringify(aa, root);
}

const EngineTokenCtx = struct {
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    trace_dir: []const u8,
    sess: *harness.Session,
    sink: ?config.EventSink,
    control: ?*runner.RunControl,
    persist_mode: store.PersistMode,
    log_handles: ?*config.SessionLogHandles,
    cancelled: bool = false,

    fn onToken(
        user_data: ?*anyopaque,
        text_ptr: ?[*]const u8,
        text_len: usize,
        is_reasoning: u8,
    ) callconv(.c) c_int {
        const ctx: *EngineTokenCtx = @ptrCast(@alignCast(user_data orelse return 0));
        if (ctx.control) |ctrl| {
            if (ctrl.isCancelled()) {
                ctx.cancelled = true;
                return 1;
            }
        }
        const ptr = text_ptr orelse return 0;
        if (text_len == 0) return 0;
        ctx.sess.emitStreamDelta(ptr[0..text_len], is_reasoning != 0) catch |err| {
            config.warnRunner(ctx.io, "failed to emit engine stream delta", err);
        };
        if (ctx.sess.pending_events.items.len > 0 or ctx.sess.pending_journal.items.len > 0) {
            config.flushEventsAndLogs(
                ctx.allocator,
                ctx.io,
                ctx.session_dir,
                ctx.trace_dir,
                ctx.sess,
                ctx.sink,
                ctx.persist_mode,
                ctx.log_handles,
            ) catch |err| {
                config.warnRunner(ctx.io, "failed to flush events/logs during engine streaming", err);
            };
        }
        if (ctx.control) |ctrl| {
            if (ctrl.isCancelled()) {
                ctx.cancelled = true;
                return 1;
            }
        }
        return 0;
    }
};

pub fn executeEnginePluginRequest(
    allocator: Allocator,
    io: Io,
    eng: *engine_plugin.SharedEngine,
    tctx_in: TransportContext,
    sess: *harness.Session,
    built_req_opt: ?*const pmod.BuiltRequest,
    body_json: []const u8,
    trace_dir: []const u8,
    persist_mode: store.PersistMode,
    log_handles: ?*config.SessionLogHandles,
) !void {
    if (tctx_in.control) |ctrl| {
        if (ctrl.isCancelled()) {
            sess.cancel();
            return;
        }
    }

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const extracted = try extractEngineParams(scratch.allocator(), sess, built_req_opt, body_json);

    var tctx = EngineTokenCtx{
        .allocator = allocator,
        .io = io,
        .session_dir = tctx_in.session_dir,
        .trace_dir = trace_dir,
        .sess = sess,
        .sink = tctx_in.sink,
        .control = tctx_in.control,
        .persist_mode = persist_mode,
        .log_handles = log_handles,
    };

    const params = engine_plugin.GenerateParams{
        .prompt_ptr = extracted.prompt.ptr,
        .prompt_len = extracted.prompt.len,
        .messages_json_ptr = extracted.messages_json.ptr,
        .messages_json_len = extracted.messages_json.len,
        .tools_json_ptr = extracted.tools_json.ptr,
        .tools_json_len = extracted.tools_json.len,
        .max_tokens = extracted.max_tokens,
        .temperature = extracted.temperature,
        .on_token = EngineTokenCtx.onToken,
        .user_data = @ptrCast(&tctx),
    };

    // Check cancellation before waiting on `SharedEngine`.
    if (tctx_in.control) |ctrl| {
        if (ctrl.isCancelled()) {
            sess.cancel();
            return;
        }
        ctrl.mutex.lockUncancelable(io);
        ctrl.waiting_engine = eng;
        ctrl.mutex.unlock(io);
    }
    defer if (tctx_in.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.waiting_engine = null;
        ctrl.mutex.unlock(io);
    };

    const CancelCheck = struct {
        fn check(ctx_ptr: ?*anyopaque) bool {
            const ctrl: *const runner.RunControl = @ptrCast(@alignCast(ctx_ptr orelse return false));
            return ctrl.isCancelled();
        }
    };

    // Serialize `generate_fn` per SharedEngine handle with cancelable condvar wait while keeping
    // `eng.cancel()` strictly lock-free.
    const acquired = eng.acquireGenerate(
        io,
        if (tctx_in.control) |ctrl| @ptrCast(ctrl) else null,
        if (tctx_in.control != null) CancelCheck.check else null,
    );
    if (tctx_in.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.waiting_engine = null;
        ctrl.mutex.unlock(io);
    }
    if (!acquired) {
        sess.cancel();
        return;
    }
    defer eng.releaseGenerate(io);

    // Re-check cancellation immediately after acquiring engine, and only register
    // `ctrl.active_engine` while owning the engine. LIFO defer clears `ctrl.active_engine`
    // under `ctrl.mutex` BEFORE `eng.releaseGenerate(io)` runs.
    if (tctx_in.control) |ctrl| {
        if (ctrl.isCancelled()) {
            sess.cancel();
            return;
        }
        ctrl.mutex.lockUncancelable(io);
        const cancelled = ctrl.isCancelled();
        if (!cancelled) {
            ctrl.active_engine = eng;
        }
        ctrl.mutex.unlock(io);
        if (cancelled) {
            sess.cancel();
            return;
        }
    }
    defer if (tctx_in.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.active_engine = null;
        ctrl.mutex.unlock(io);
    };

    var result = std.mem.zeroes(engine_plugin.GenerateResult);
    const call_rc = eng.plugin.generate_fn(eng.handle, &params, &result);
    defer if (result.response_json_ptr != null) {
        if (eng.plugin.free_result_fn) |free_fn| {
            free_fn(eng.handle, &result);
        }
    };

    // Clear active_engine immediately after generate_fn finishes (still holding `eng.mutex`).
    if (tctx_in.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.active_engine = null;
        ctrl.mutex.unlock(io);
    }

    if (tctx.cancelled or
        result.status == -2 or
        call_rc == -2 or
        (tctx_in.control != null and tctx_in.control.?.isCancelled()))
    {
        sess.cancel();
        return;
    }

    if (call_rc == 0 and result.status == 0 and result.response_json_ptr != null and result.response_json_len > 0) {
        const raw_resp_json = result.response_json_ptr.?[0..result.response_json_len];
        const resp_json = try patchEngineResponseUsage(scratch.allocator(), sess.cfg.provider, raw_resp_json, result);
        try sess.feedHttpResponse(200, null, resp_json, store.nowMs(io));
    } else {
        try sess.feedNetworkError(.other, "engine_plugin error", store.nowMs(io));
    }
}

fn isWsCancelled(ctrl_opt: ?*runner.RunControl, guard: *const http.SocketGuard) bool {
    return guard.isAborted() or (ctrl_opt != null and ctrl_opt.?.isCancelled());
}

fn detachWsControl(io: Io, ctrl_opt: ?*runner.RunControl, guard: *http.SocketGuard) bool {
    guard.clear(io);
    if (ctrl_opt) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.ws_in_recv = false;
        ctrl.active_ws = null;
        const cancelled = ctrl.isCancelled();
        ctrl.mutex.unlock(io);
        return cancelled or guard.isAborted();
    }
    return guard.isAborted();
}

fn openFreshWsInto(
    allocator: Allocator,
    io: Io,
    pws: *PersistentWs,
    tctx: TransportContext,
    sess: *harness.Session,
    guard: *http.SocketGuard,
    url: []const u8,
    headers: []const pmod.Header,
    hhash: [32]u8,
    connect_timeout_ms: u32,
) !bool {
    if (isWsCancelled(tctx.control, guard)) {
        sess.cancel();
        return false;
    }

    var hs_fail: ?ws.HandshakeFailure = null;
    defer if (hs_fail) |*hf| hf.deinit(allocator);

    const TrackCtx = struct { guard: *http.SocketGuard, io: Io };
    var track_ctx = TrackCtx{ .guard = guard, .io = io };

    const client_res = ws.WsClient.connect(allocator, io, url, .{
        .headers = headers,
        .environ_map = tctx.environ_map,
        .handshake_err_out = &hs_fail,
        .on_socket_ctx = @ptrCast(&track_ctx),
        .on_socket_fn = struct {
            fn track(ctx_ptr: ?*anyopaque, fd: std.posix.fd_t) void {
                const tc: *TrackCtx = @ptrCast(@alignCast(ctx_ptr.?));
                // `track()` only errors on `error.Cancelled` and has already called `shutdown(fd)`;
                // `openFreshWsInto` checks `isWsCancelled()` immediately when connect returns.
                tc.guard.track(tc.io, fd) catch {};
            }
        }.track,
        .on_socket_clear_fn = struct {
            fn clear(ctx_ptr: ?*anyopaque) void {
                const tc: *TrackCtx = @ptrCast(@alignCast(ctx_ptr.?));
                tc.guard.clear(tc.io);
            }
        }.clear,
        .connect_timeout_ms = connect_timeout_ms,
    });

    var client = client_res catch |err| {
        guard.clear(io);
        if (err == error.TlsDisabled or err == error.NetworkDisabled) {
            return err;
        }
        if (err == error.HandshakeFailed) {
            if (hs_fail) |hf| {
                try sess.feedWsHandshakeError(hf.status, hf.retry_after, hf.body, store.nowMs(io));
                return false;
            }
        }
        if (isWsCancelled(tctx.control, guard)) {
            sess.cancel();
            return false;
        }
        try sess.feedNetworkError(http.classifyNetworkError(err), @errorName(err), store.nowMs(io));
        return false;
    };
    errdefer {
        guard.clear(io);
        client.deinit();
    }

    const url_dup = try allocator.dupe(u8, url);
    pws.client = client;
    pws.url = url_dup;
    pws.headers_hash = hhash;

    if (tctx.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        const cancelled = ctrl.isCancelled();
        if (!cancelled) {
            ctrl.active_ws = &pws.client.?;
        }
        ctrl.mutex.unlock(io);
        if (cancelled) {
            guard.clear(io);
            pws.close(allocator);
            sess.cancel();
            return false;
        }
    }
    return true;
}

const WsSendTarget = struct {
    url: []const u8,
    headers: []const pmod.Header,
    hhash: [32]u8,
    connect_timeout_ms: u32,
    create_frame: []const u8,
    idle_timeout_ms: u32,
};

fn reconnectAndSendStaleWs(
    allocator: Allocator,
    io: Io,
    pws: *PersistentWs,
    tctx: TransportContext,
    sess: *harness.Session,
    guard: *http.SocketGuard,
    target: WsSendTarget,
) !bool {
    if (detachWsControl(io, tctx.control, guard)) {
        sess.cancel();
        return false;
    }
    pws.close(allocator);
    if (!try openFreshWsInto(allocator, io, pws, tctx, sess, guard, target.url, target.headers, target.hhash, target.connect_timeout_ms)) {
        return false;
    }
    pws.client.?.sendTextWithTimeout(target.create_frame, target.idle_timeout_ms) catch |send_err| {
        if (isWsCancelled(tctx.control, guard)) {
            sess.cancel();
            return false;
        }
        try sess.feedNetworkError(http.classifyNetworkError(send_err), @errorName(send_err), store.nowMs(io));
        return false;
    };
    return true;
}

pub fn executeWsRequest(
    allocator: Allocator,
    io: Io,
    pws: *PersistentWs,
    tctx: TransportContext,
    sess: *harness.Session,
    guard: *http.SocketGuard,
    url: []const u8,
    headers: []const pmod.Header,
    create_frame: []const u8,
    idle_timeout_ms: u32,
    trace_dir: []const u8,
    persist_mode: store.PersistMode,
    log_handles: ?*config.SessionLogHandles,
) !void {
    if (tctx.control) |ctrl| {
        if (ctrl.isCancelled()) {
            pws.close(allocator);
            sess.cancel();
            return;
        }
    }
    guard.reset(io);
    if (tctx.control) |ctrl| {
        if (ctrl.isCancelled()) {
            pws.close(allocator);
            sess.cancel();
            return;
        }
    }

    var keep_ws = false;
    defer {
        _ = detachWsControl(io, tctx.control, guard);
        if (!keep_ws) {
            pws.close(allocator);
        }
    }

    const send_target: WsSendTarget = .{
        .url = url,
        .headers = headers,
        .hhash = hashHeaders(headers),
        .connect_timeout_ms = if (idle_timeout_ms > 0) @min(idle_timeout_ms, 30_000) else 0,
        .create_frame = create_frame,
        .idle_timeout_ms = idle_timeout_ms,
    };

    var reused = false;
    if (pws.matches(url, send_target.hhash)) {
        reused = true;
        guard.track(io, pws.client.?.socketHandle()) catch {
            sess.cancel();
            return;
        };
        if (tctx.control) |ctrl| {
            ctrl.mutex.lockUncancelable(io);
            const cancelled = ctrl.isCancelled();
            if (!cancelled) {
                ctrl.active_ws = &pws.client.?;
            }
            ctrl.mutex.unlock(io);
            if (cancelled) {
                sess.cancel();
                return;
            }
        }
    } else {
        pws.close(allocator);
        if (!try openFreshWsInto(allocator, io, pws, tctx, sess, guard, url, headers, send_target.hhash, send_target.connect_timeout_ms)) return;
    }

    if (pws.client.?.sendTextWithTimeout(create_frame, idle_timeout_ms)) |_| {} else |err| {
        if (isWsCancelled(tctx.control, guard)) {
            sess.cancel();
            return;
        }
        if (reused) {
            reused = false;
            if (!try reconnectAndSendStaleWs(allocator, io, pws, tctx, sess, guard, send_target)) return;
        } else {
            try sess.feedNetworkError(http.classifyNetworkError(err), @errorName(err), store.nowMs(io));
            return;
        }
    }

    // All WsClient reads AND writes (including live response.steer frames) run strictly on this
    // single runner thread via `recvTextWakeable` + RunControl's wakeup pipe, eliminating TLS 1.3
    // KeyUpdate cross-thread data races and mutex-held blocking send deadlocks.
    const wakeup_fd: ?std.posix.fd_t = if (tctx.control) |ctrl| ctrl.ensureWakeupFd() else null;
    const WsWakeupCtx = struct {
        ctrl: *runner.RunControl,
        sess: *harness.Session,

        fn onWake(ctx_ptr: ?*anyopaque, client: *ws.WsClient) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
            self.ctrl.drainWakeupPipe();
            if (self.ctrl.isCancelled()) return error.Cancelled;
            try self.ctrl.drainSteers(self.sess, client);
        }
    };
    var wake_ctx: WsWakeupCtx = undefined;
    const wake_cb: ?ws.WakeupCallback = if (tctx.control) |ctrl| blk: {
        wake_ctx = .{ .ctrl = ctrl, .sess = sess };
        break :blk .{ .ctx = @ptrCast(&wake_ctx), .func = WsWakeupCtx.onWake };
    } else null;

    var saw_server_event = false;
    var frame_buf: std.ArrayList(u8) = .empty;
    defer frame_buf.deinit(allocator);

    if (tctx.control) |ctrl| {
        ctrl.mutex.lockUncancelable(io);
        ctrl.ws_in_recv = true;
        ctrl.mutex.unlock(io);
    }

    while (sess.phase == .awaiting_http) {
        if (tctx.control) |ctrl| {
            if (ctrl.isCancelled()) {
                sess.cancel();
                return;
            }
            try ctrl.drainSteers(sess, &pws.client.?);
        }
        const frame = pws.client.?.recvTextWakeableInto(allocator, &frame_buf, wakeup_fd, idle_timeout_ms, wake_cb) catch |err| {
            if (err == error.Cancelled or isWsCancelled(tctx.control, guard)) {
                sess.cancel();
                return;
            }
            if (reused and !saw_server_event and err != error.ConnectionTimedOut) {
                reused = false;
                if (!try reconnectAndSendStaleWs(allocator, io, pws, tctx, sess, guard, send_target)) return;
                if (tctx.control) |ctrl| {
                    ctrl.mutex.lockUncancelable(io);
                    ctrl.ws_in_recv = true;
                    ctrl.mutex.unlock(io);
                }
                continue;
            }
            try sess.feedNetworkError(http.classifyNetworkError(err), @errorName(err), store.nowMs(io));
            return;
        };
        saw_server_event = true;

        // `feedWsTextFrame` routes malformed JSON (`InvalidJson`) into `handleStreamParseError`
        // and returns `null` after transitioning `sess.phase` out of `.awaiting_http`.
        if (try sess.feedWsTextFrame(frame, store.nowMs(io))) |out_frames| {
            defer {
                for (out_frames) |f| sess.gpa.free(f);
                sess.gpa.free(out_frames);
            }
            var send_failed = false;
            for (out_frames) |f| {
                if (send_failed) {
                    sess.cancelLastPendingSteer();
                    continue;
                }
                pws.client.?.sendTextWithTimeout(f, idle_timeout_ms) catch {
                    send_failed = true;
                    sess.cancelLastPendingSteer();
                };
            }
        }
        if (sess.pending_events.items.len > 0 or
            sess.pending_journal.items.len > 0 or
            sess.trace.pending_blobs.items.len > 0 or
            sess.trace.pending_requests.items.len > 0)
        {
            try config.flushEventsAndLogs(allocator, io, tctx.session_dir, trace_dir, sess, tctx.sink, persist_mode, log_handles);
        }
    }

    // Detach control handle & fd guard BEFORE checking cancel so a late concurrent `cancel()`
    // cannot close a WebSocket we decide to keep open for the next turn.
    if (detachWsControl(io, tctx.control, guard)) {
        sess.cancel();
        return;
    }
    if (!sess.cancelled and sess.phase == .executing_tools and pws.client != null) {
        keep_ws = true;
    }
}
