const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const harness = core.harness;
const json_util = core.json_util;
const pmod = core.providers.mod;

const Allocator = std.mem.Allocator;

fn abiAllocator() Allocator {
    if (builtin.is_test) return std.testing.allocator;
    if (builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64) {
        return std.heap.wasm_allocator;
    }
    return std.heap.smp_allocator;
}

const MAX_RETRY_BASE_MS: i64 = 3_600_000;

const Handle = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    session: harness.Session,
    now_ms: i64 = 0,
    pending_step_json: ?[]u8 = null,
    pending_ws_frames: std.ArrayListUnmanaged([]u8) = .empty,
    owned_auth_token: ?[]u8 = null,
    owned_auth_kind: ?[]u8 = null,

    fn clearPendingStep(self: *Handle) void {
        if (self.pending_step_json) |buf| {
            self.allocator.free(buf);
            self.pending_step_json = null;
        }
    }

    fn clearPendingWsFrames(self: *Handle) void {
        for (self.pending_ws_frames.items) |f| self.allocator.free(f);
        self.pending_ws_frames.clearRetainingCapacity();
    }
};

fn clampI64(v: u64) i64 {
    return @intCast(@min(v, @as(u64, std.math.maxInt(i64))));
}

const OverrideField = union(enum) {
    absent,
    value: []const u8,
    invalid,
};

fn getOverrideField(obj: json_util.ObjectMap, key: []const u8) OverrideField {
    const v = obj.get(key) orelse return .absent;
    return switch (v) {
        .string => |s| .{ .value = s },
        .null => .{ .value = "" },
        else => .invalid,
    };
}

fn parseTerminalStatus(s: []const u8) ?harness.SessionStatus {
    if (std.mem.eql(u8, s, "done")) return .done;
    if (std.mem.eql(u8, s, "replied")) return .replied;
    if (std.mem.eql(u8, s, "stopped_max_turns")) return .stopped_max_turns;
    if (std.mem.eql(u8, s, "stopped_max_cost")) return .stopped_max_cost;
    if (std.mem.eql(u8, s, "stopped_refusal")) return .stopped_refusal;
    if (std.mem.eql(u8, s, "stopped_usage_limit")) return .stopped_usage_limit;
    if (std.mem.eql(u8, s, "context_full")) return .context_full;
    if (std.mem.eql(u8, s, "interrupted")) return .interrupted;
    if (std.mem.eql(u8, s, "error")) return .@"error";
    return null;
}

pub export fn hz_version_ptr() [*]const u8 {
    return core.version.ptr;
}

pub export fn hz_version_len() usize {
    return core.version.len;
}

pub export fn hz_alloc(size: usize) ?[*]u8 {
    if (size == 0) return null;
    const slice = abiAllocator().alloc(u8, size) catch return null;
    return slice.ptr;
}

pub export fn hz_free(ptr: ?[*]u8, size: usize) void {
    const p = ptr orelse return;
    if (size == 0) return;
    abiAllocator().free(p[0..size]);
}

pub export fn hz_create(config_ptr: ?[*]const u8, config_len: usize) ?*anyopaque {
    if (config_ptr == null and config_len > 0) return null;

    const gpa = abiAllocator();
    const h = gpa.create(Handle) catch return null;

    h.* = .{
        .allocator = gpa,
        .arena = std.heap.ArenaAllocator.init(gpa),
        .session = undefined,
        .now_ms = 0,
        .pending_step_json = null,
    };

    var cfg = harness.SessionConfig{};
    if (config_ptr) |cp| {
        if (config_len > 0) {
            const aa = h.arena.allocator();
            const parsed = json_util.parseLeaky(aa, cp[0..config_len]) catch {
                h.arena.deinit();
                gpa.destroy(h);
                return null;
            };
            if (parsed != .object) {
                h.arena.deinit();
                gpa.destroy(h);
                return null;
            }
            applyConfigJson(aa, &cfg, parsed, &h.now_ms);
        }
    }

    h.session = harness.Session.init(gpa, cfg, h.now_ms) catch {
        h.arena.deinit();
        gpa.destroy(h);
        return null;
    };
    return @ptrCast(h);
}

fn applyConfigJson(aa: Allocator, cfg: *harness.SessionConfig, v: json_util.Value, now_ms: *i64) void {
    if (v != .object) return;
    if (json_util.getString(v, "provider")) |s| {
        if (pmod.ProviderKind.fromString(s)) |pk| cfg.provider = pk;
    }
    if (json_util.getString(v, "model")) |s| cfg.model = s;
    if (json_util.getString(v, "api_base")) |s| cfg.api_base = s;
    if (json_util.getString(v, "api_key_env")) |s| cfg.api_key_env = s;
    if (json_util.getString(v, "token")) |s| cfg.token = s;
    if (json_util.getString(v, "auth") orelse json_util.getString(v, "auth_mode")) |s| {
        cfg.auth_mode = harness.AuthMode.fromString(s);
    }
    if (json_util.getString(v, "auth_kind")) |s| cfg.auth_kind = s;
    if (json_util.getBool(v, "stream")) |b| cfg.stream = b;
    if (json_util.getBool(v, "is_chatgpt_plan")) |b| cfg.is_chatgpt_plan = b;
    if (json_util.getBool(v, "prompt_cache_key")) |b| cfg.prompt_cache_key = b;
    if (json_util.getString(v, "reasoning_effort") orelse json_util.getString(v, "effort")) |s| {
        cfg.reasoning_effort = s;
    }
    if (json_util.getString(v, "reasoning_summary")) |s| cfg.reasoning_summary = s;
    if (json_util.getString(v, "service_tier")) |s| cfg.service_tier = s;
    if (json_util.getString(v, "speed")) |s| cfg.speed = s;
    if (json_util.getString(v, "ws_mode")) |s| {
        cfg.ws_mode = harness.WsMode.fromString(s);
    } else if (json_util.getBool(v, "ws_mode")) |b| {
        cfg.ws_mode = if (b) .on else .off;
    }
    if (json_util.getBool(v, "progress_updates")) |b| cfg.progress_updates = b;
    if (json_util.getInt(v, "max_output_tokens")) |i| if (i > 0) {
        cfg.max_output_tokens = @intCast(i);
    };
    if (json_util.getBool(v, "parallel_tool_calls")) |b| cfg.parallel_tool_calls = b;
    if (json_util.getBool(v, "keep_reasoning_items")) |b| cfg.keep_reasoning_items = b;
    if (json_util.getString(v, "workdir")) |s| cfg.workdir = s;
    if (json_util.getInt(v, "bash_timeout_s")) |i| if (i > 0 and i <= 86_400) {
        cfg.bash_timeout_s = @intCast(i);
    };
    if (json_util.getString(v, "shell_mode")) |s| cfg.shell_mode = core.prompt.ShellMode.fromString(s);
    if (json_util.getInt(v, "tool_output_max_chars")) |i| if (i > 0 and i <= std.math.maxInt(usize)) {
        cfg.tool_output_max_chars = @intCast(i);
    };
    if (json_util.getBool(v, "status_line")) |b| cfg.status_line = b;
    if (json_util.getInt(v, "max_turns")) |i| if (i > 0) {
        cfg.max_turns = @intCast(i);
    };
    if (json_util.getFloat(v, "max_cost_usd")) |f| if (std.math.isFinite(f) and f >= 0.0) {
        cfg.max_cost_usd = f;
    };
    if (json_util.getInt(v, "context_window")) |i| if (i > 0) {
        cfg.context_window = @intCast(i);
    };
    if (json_util.getString(v, "send_reasoning")) |s| {
        cfg.send_reasoning = pmod.SendReasoningMode.fromString(s);
    }
    if (json_util.getString(v, "mid_turn_steering")) |s| {
        cfg.mid_turn_steering = pmod.MidTurnSteering.fromString(s);
    }
    if (json_util.getFloat(v, "retry_budget_s")) |f| if (std.math.isFinite(f) and f >= 0.0) {
        cfg.retry_budget_s = f;
    };
    if (json_util.getInt(v, "request_max_retries")) |i| if (i >= 0 and i <= std.math.maxInt(u32)) {
        cfg.request_max_retries = @intCast(i);
    };
    if (json_util.getInt(v, "stream_max_retries")) |i| if (i >= 0 and i <= std.math.maxInt(u32)) {
        cfg.stream_max_retries = @intCast(i);
    };
    if (json_util.getBool(v, "unbounded_connection_retries")) |b| cfg.unbounded_connection_retries = b;
    if (json_util.getInt(v, "stream_idle_timeout_ms")) |i| if (i > 0) {
        cfg.stream_idle_timeout_ms = @intCast(i);
    };
    if (json_util.getBool(v, "interactive")) |b| cfg.interactive = b;
    if (json_util.getBool(v, "steerable")) |b| cfg.steerable = b;
    if (json_util.getString(v, "transcript_path")) |s| cfg.transcript_path = s;
    if (json_util.getString(v, "user_name")) |s| cfg.user_name = s;
    if (json_util.getString(v, "session_id")) |s| cfg.session_id = s;
    if (json_util.getString(v, "prompt_template")) |s| cfg.prompt_template = s;
    if (json_util.getString(v, "user_agent")) |s| cfg.user_agent = s;
    if (json_util.getInt(v, "now_ms")) |i| now_ms.* = i;
    if (json_util.getInt(v, "retry_delay_base_ms")) |i| if (i >= 0) {
        cfg.retry_delay_base_ms = @intCast(std.math.clamp(i, @as(i64, 1), MAX_RETRY_BASE_MS));
    };
    if (json_util.getInt(v, "connection_retry_base_ms")) |i| if (i >= 0) {
        cfg.connection_retry_base_ms = @intCast(std.math.clamp(i, @as(i64, 1), MAX_RETRY_BASE_MS));
    };
    if (v.object.get("compaction")) |comp_v| {
        if (core.compaction.parseSettings(comp_v, cfg.provider.toString(), cfg.model)) |cs| {
            cfg.compaction = cs;
        } else |_| {}
    }
    if (v.object.get("request_extra")) |re| {
        if (json_util.stringify(aa, re)) |s| {
            cfg.request_extra_json = s;
        } else |_| {}
    }
}

pub export fn hz_destroy(sess_ptr: ?*anyopaque) void {
    const ptr = sess_ptr orelse return;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    const gpa = h.allocator;
    h.clearPendingStep();
    h.clearPendingWsFrames();
    h.pending_ws_frames.deinit(gpa);
    h.session.deinit();
    if (h.owned_auth_token) |t| gpa.free(t);
    if (h.owned_auth_kind) |k| gpa.free(k);
    h.arena.deinit();
    gpa.destroy(h);
}

pub export fn hz_set_now_ms(sess_ptr: ?*anyopaque, now_ms: i64) void {
    const ptr = sess_ptr orelse return;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.now_ms = now_ms;
}

pub export fn hz_submit(sess_ptr: ?*anyopaque, text_ptr: ?[*]const u8, text_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (text_ptr == null and text_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    const text = if (text_ptr) |p| p[0..text_len] else "";
    h.session.submit(text, null, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_steer(sess_ptr: ?*anyopaque, text_ptr: ?[*]const u8, text_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (text_ptr == null and text_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    const text = if (text_ptr) |p| p[0..text_len] else "";
    const maybe_frame = h.session.queueSteer(text, null) catch return -2;
    if (maybe_frame) |f| {
        h.pending_ws_frames.append(h.allocator, f) catch {
            h.allocator.free(f);
            return -2;
        };
    }
    return 0;
}

pub export fn hz_cancel(sess_ptr: ?*anyopaque) void {
    const ptr = sess_ptr orelse return;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.session.cancel();
}

pub export fn hz_apply_turn_overrides(sess_ptr: ?*anyopaque, json_ptr: ?[*]const u8, json_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (json_ptr == null or json_len == 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));

    var aa = std.heap.ArenaAllocator.init(h.allocator);
    defer aa.deinit();
    const parsed = json_util.parseLeaky(aa.allocator(), json_ptr.?[0..json_len]) catch return -1;
    if (parsed != .object) return -1;
    const obj = parsed.object;

    const model: ?[]const u8 = switch (getOverrideField(obj, "model")) {
        .absent => null,
        .value => |s| if (s.len > 0) s else null,
        .invalid => return -1,
    };

    const eff_field = blk: {
        const primary = getOverrideField(obj, "reasoning_effort");
        if (primary != .absent) break :blk primary;
        break :blk getOverrideField(obj, "effort");
    };
    const effort: ?[]const u8 = switch (eff_field) {
        .absent => null,
        .value => |s| s,
        .invalid => return -1,
    };

    const speed: ?[]const u8 = switch (getOverrideField(obj, "speed")) {
        .absent => null,
        .value => |s| s,
        .invalid => return -1,
    };

    const service_tier: ?[]const u8 = switch (getOverrideField(obj, "service_tier")) {
        .absent => null,
        .value => |s| s,
        .invalid => return -1,
    };

    h.session.applyTurnOverrides(model, effort, speed, service_tier) catch return -2;
    return 0;
}

pub export fn hz_inject_note(sess_ptr: ?*anyopaque, text_ptr: ?[*]const u8, text_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (text_ptr == null and text_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    const text = if (text_ptr) |p| p[0..text_len] else "";
    h.session.injectHarnessNote(text) catch return -2;
    return 0;
}

pub export fn hz_trigger_compaction(sess_ptr: ?*anyopaque, force: i32) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    if (force == 0 and !h.session.cfg.compaction.enabled) return 0;
    const started = h.session.triggerProactiveCompaction(h.now_ms) catch return -2;
    if (started) h.clearPendingStep();
    return if (started) 1 else 0;
}

pub export fn hz_stop_with(
    sess_ptr: ?*anyopaque,
    status_ptr: ?[*]const u8,
    status_len: usize,
    summary_ptr: ?[*]const u8,
    summary_len: usize,
) i32 {
    const ptr = sess_ptr orelse return -1;
    if (status_ptr == null or status_len == 0) return -1;
    if (summary_ptr == null and summary_len > 0) return -1;
    const st = parseTerminalStatus(status_ptr.?[0..status_len]) orelse return -1;

    const h: *Handle = @ptrCast(@alignCast(ptr));
    const raw_summary = if (summary_ptr) |p| p[0..summary_len] else "";
    const summary = if (raw_summary.len == 0 and st != .done and st != .replied)
        st.toString()
    else
        raw_summary;

    h.clearPendingStep();
    h.session.stopWith(st, summary, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_step(sess_ptr: ?*anyopaque, out_ptr: ?[*]u8, out_cap: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));

    if (h.pending_step_json) |cached| {
        if (out_ptr == null or out_cap < cached.len) {
            return -@as(i32, @intCast(cached.len));
        }
        @memcpy(out_ptr.?[0..cached.len], cached);
        const written: i32 = @intCast(cached.len);
        h.allocator.free(cached);
        h.pending_step_json = null;
        return written;
    }

    const act = h.session.step(h.now_ms) catch return -2;

    var aa = std.heap.ArenaAllocator.init(h.allocator);
    defer aa.deinit();
    const a = aa.allocator();

    var obj: json_util.ObjectMap = .empty;
    switch (act) {
        .idle => json_util.putString(a, &obj, "action", "idle") catch return -3,
        .check_transcript_edit => |when| {
            json_util.putString(a, &obj, "action", "check_transcript_edit") catch return -3;
            json_util.putString(a, &obj, "when", when.label()) catch return -3;
        },
        .need_auth_refresh => json_util.putString(a, &obj, "action", "need_auth_refresh") catch return -3,
        .http_request => |req| {
            json_util.putString(a, &obj, "action", "http_request") catch return -3;
            json_util.putString(a, &obj, "url", req.url) catch return -3;
            json_util.putString(a, &obj, "body", req.body_json) catch return -3;
            json_util.putBool(a, &obj, "stream", req.is_stream) catch return -3;
            json_util.putBool(a, &obj, "use_ws", req.use_ws) catch return -3;
            if (req.ws_create_frame) |f| {
                json_util.putString(a, &obj, "ws_create_frame", f) catch return -3;
            }
            json_util.putInt(a, &obj, "idle_timeout_ms", clampI64(req.idle_timeout_ms)) catch return -3;
            json_util.putInt(a, &obj, "request_num", clampI64(req.request_num)) catch return -3;
            json_util.putBool(a, &obj, "is_compaction", req.is_compaction) catch return -3;
            var hdrs: json_util.ObjectMap = .empty;
            for (req.headers) |hdr| {
                json_util.putString(a, &hdrs, hdr.name, hdr.value) catch return -3;
            }
            json_util.putValue(a, &obj, "headers", .{ .object = hdrs }) catch return -3;
        },
        .tool_exec => |t| {
            json_util.putString(a, &obj, "action", "tool_exec") catch return -3;
            json_util.putString(a, &obj, "call_id", t.call_id) catch return -3;
            json_util.putInt(a, &obj, "tool_index", t.tool_index) catch return -3;
            json_util.putString(a, &obj, "name", t.name) catch return -3;
            json_util.putString(a, &obj, "command", t.command) catch return -3;
            if (t.description) |d| json_util.putString(a, &obj, "description", d) catch return -3;
            json_util.putInt(a, &obj, "timeout_s", t.timeout_s) catch return -3;
            json_util.putString(a, &obj, "args_json", t.args_json) catch return -3;
        },
        .sleep => |sl| {
            json_util.putString(a, &obj, "action", "sleep") catch return -3;
            json_util.putInt(a, &obj, "wait_ms", clampI64(sl.wait_ms)) catch return -3;
            json_util.putString(a, &obj, "reason", sl.reason) catch return -3;
            json_util.putString(a, &obj, "layer", sl.layer.toString()) catch return -3;
            json_util.putInt(a, &obj, "attempt", sl.attempt) catch return -3;
            if (sl.max_retries) |mr| json_util.putInt(a, &obj, "max_retries", mr) catch return -3;
        },
        .persist => |p| {
            json_util.putString(a, &obj, "action", "persist") catch return -3;
            json_util.putBool(a, &obj, "save_transcript", p.save_transcript) catch return -3;
            json_util.putBool(a, &obj, "save_last_good", p.save_last_good) catch return -3;
            json_util.putBool(a, &obj, "save_meta", p.save_meta) catch return -3;
        },
        .done => |d| {
            json_util.putString(a, &obj, "action", "done") catch return -3;
            json_util.putString(a, &obj, "status", d.status.toString()) catch return -3;
            json_util.putString(a, &obj, "summary", d.summary) catch return -3;
        },
    }

    const encoded = json_util.stringify(a, json_util.Value{ .object = obj }) catch return -3;
    if (encoded.len > @as(usize, std.math.maxInt(i32))) return -3;
    if (out_ptr == null or out_cap < encoded.len) {
        h.pending_step_json = h.allocator.dupe(u8, encoded) catch return -3;
        return -@as(i32, @intCast(encoded.len));
    }
    @memcpy(out_ptr.?[0..encoded.len], encoded);
    return @intCast(encoded.len);
}

pub export fn hz_feed_transcript_disk(sess_ptr: ?*anyopaque, data_ptr: ?[*]const u8, data_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (data_ptr == null and data_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    const slice: ?[]const u8 = if (data_ptr) |p| p[0..data_len] else null;
    h.session.feedTranscriptDisk(slice, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_transcript_unchanged(sess_ptr: ?*anyopaque) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.session.feedTranscriptUnchanged(h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_http_response(
    sess_ptr: ?*anyopaque,
    status: i32,
    retry_after_ptr: ?[*]const u8,
    retry_after_len: usize,
    body_ptr: ?[*]const u8,
    body_len: usize,
) i32 {
    const ptr = sess_ptr orelse return -1;
    if (status < 0 or status > std.math.maxInt(u16)) return -1;
    if (retry_after_ptr == null and retry_after_len > 0) return -1;
    if (body_ptr == null and body_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    const ra: ?[]const u8 = if (retry_after_ptr != null and retry_after_len > 0) retry_after_ptr.?[0..retry_after_len] else null;
    const body = if (body_ptr) |p| p[0..body_len] else "";
    h.session.feedHttpResponse(@intCast(status), ra, body, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_sse_chunk(sess_ptr: ?*anyopaque, chunk_ptr: ?[*]const u8, chunk_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (chunk_ptr == null and chunk_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    const chunk = if (chunk_ptr) |p| p[0..chunk_len] else "";
    h.session.feedSseChunk(chunk, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_sse_eof(sess_ptr: ?*anyopaque) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.session.feedSseEof(null, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_ws_event(sess_ptr: ?*anyopaque, json_ptr: ?[*]const u8, json_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (json_ptr == null or json_len == 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    const raw = json_ptr.?[0..json_len];
    const maybe_frames = h.session.feedWsTextFrame(raw, h.now_ms) catch |err| switch (err) {
        error.InvalidJson => return -1,
        else => return -2,
    };
    if (maybe_frames) |frames| {
        defer h.allocator.free(frames);
        h.pending_ws_frames.ensureUnusedCapacity(h.allocator, frames.len) catch {
            for (frames) |f| h.allocator.free(f);
            return -2;
        };
        for (frames) |f| {
            h.pending_ws_frames.appendAssumeCapacity(f);
        }
    }
    return 0;
}

pub export fn hz_take_ws_frame(sess_ptr: ?*anyopaque, out_ptr: ?[*]u8, out_cap: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    if (h.pending_ws_frames.items.len == 0) return 0;
    const frame = h.pending_ws_frames.items[0];
    if (frame.len > @as(usize, std.math.maxInt(i32))) return -3;
    if (out_ptr == null or out_cap < frame.len) {
        return -@as(i32, @intCast(frame.len));
    }
    @memcpy(out_ptr.?[0..frame.len], frame);
    const written: i32 = @intCast(frame.len);
    _ = h.pending_ws_frames.orderedRemove(0);
    h.allocator.free(frame);
    return written;
}

pub export fn hz_feed_auth_refreshed(
    sess_ptr: ?*anyopaque,
    token_ptr: ?[*]const u8,
    token_len: usize,
    auth_kind_ptr: ?[*]const u8,
    auth_kind_len: usize,
) i32 {
    const ptr = sess_ptr orelse return -1;
    if (token_ptr == null and token_len > 0) return -1;
    if (auth_kind_ptr == null and auth_kind_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));

    const new_tok_owned: ?[]u8 = if (token_ptr != null and token_len > 0)
        h.allocator.dupe(u8, token_ptr.?[0..token_len]) catch return -2
    else
        null;

    const new_kind_owned: ?[]u8 = if (auth_kind_ptr != null and auth_kind_len > 0)
        h.allocator.dupe(u8, auth_kind_ptr.?[0..auth_kind_len]) catch {
            if (new_tok_owned) |t| h.allocator.free(t);
            return -2;
        }
    else
        null;

    if (h.owned_auth_token) |old| h.allocator.free(old);
    h.owned_auth_token = new_tok_owned;

    const kind_slice: []const u8 = if (new_kind_owned) |nk| blk: {
        if (h.owned_auth_kind) |old| h.allocator.free(old);
        h.owned_auth_kind = nk;
        break :blk nk;
    } else h.session.cfg.auth_kind;

    h.clearPendingStep();
    h.session.feedAuthRefreshed(if (new_tok_owned) |t| t else null, kind_slice);
    return 0;
}

pub export fn hz_feed_auth_error(sess_ptr: ?*anyopaque, msg_ptr: ?[*]const u8, msg_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (msg_ptr == null and msg_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    const msg = if (msg_ptr) |p| p[0..msg_len] else "";
    h.session.feedAuthError(msg, true, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_network_error(sess_ptr: ?*anyopaque, kind: i32, msg_ptr: ?[*]const u8, msg_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (msg_ptr == null and msg_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    const msg = if (msg_ptr) |p| p[0..msg_len] else "network error";
    const nk: harness.NetworkErrorKind = switch (kind) {
        1 => .connection_refused,
        2 => .dns_error,
        3 => .timeout,
        4 => .tls_cert_error,
        5 => .connection_reset,
        else => .other,
    };
    h.session.feedNetworkError(nk, msg, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_sleep_done(sess_ptr: ?*anyopaque) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.session.feedSleepDone();
    return 0;
}

pub export fn hz_feed_tool_result(
    sess_ptr: ?*anyopaque,
    call_id_ptr: ?[*]const u8,
    call_id_len: usize,
    output_ptr: ?[*]const u8,
    output_len: usize,
    exit_code: i32,
    timed_out: i32,
) i32 {
    const ptr = sess_ptr orelse return -1;
    if (call_id_ptr == null and call_id_len > 0) return -1;
    if (output_ptr == null and output_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    const cid = if (call_id_ptr) |p| p[0..call_id_len] else "";
    const out = if (output_ptr) |p| p[0..output_len] else "";
    h.session.feedToolResult(cid, out, exit_code, timed_out != 0, 0.0, null, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_get_transcript(sess_ptr: ?*anyopaque, out_ptr: ?[*]u8, out_cap: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    const raw = h.session.transcript.serialize(h.allocator) catch return -2;
    defer h.allocator.free(raw);
    return writeOut(raw, out_ptr, out_cap);
}

pub export fn hz_get_meta(sess_ptr: ?*anyopaque, out_ptr: ?[*]u8, out_cap: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    const raw = h.session.serializeMetaJson(h.allocator, h.now_ms) catch return -2;
    defer h.allocator.free(raw);
    return writeOut(raw, out_ptr, out_cap);
}

fn writeOut(src: []const u8, out_ptr: ?[*]u8, out_cap: usize) i32 {
    if (src.len > @as(usize, std.math.maxInt(i32))) return -3;
    if (out_ptr == null or out_cap < src.len) {
        return -@as(i32, @intCast(src.len)); // negative required length when buffer too small
    }
    @memcpy(out_ptr.?[0..src.len], src);
    return @intCast(src.len);
}

// ---- Unit Tests (run under std.testing.allocator -> zero leaks enforced) ----

test "C ABI end-to-end session lifecycle" {
    if (comptime !build_options.enable_responses) return;
    const cfg = "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"stream\":false}";
    const s = hz_create(cfg.ptr, cfg.len).?;
    defer hz_destroy(s);

    const task = "say ok";
    try std.testing.expectEqual(@as(i32, 0), hz_submit(s, task.ptr, task.len));

    var buf: [16384]u8 = undefined;
    // check_transcript_edit (between turns)
    var n = hz_step(s, &buf, buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "check_transcript_edit") != null);
    try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_disk(s, null, 0));

    // persist -> check_transcript_edit (before call) -> http_request -> done
    var finished = false;
    for (0..12) |_| {
        n = hz_step(s, &buf, buf.len);
        try std.testing.expect(n > 0);
        const slice = buf[0..@intCast(n)];
        if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
            _ = hz_feed_transcript_disk(s, null, 0);
        } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
            const resp = "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":50,\"output_tokens\":5}}";
            try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp.ptr, resp.len));
        } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
            try std.testing.expect(std.mem.indexOf(u8, slice, "\"summary\":\"ok\"") != null);
            finished = true;
            break;
        }
    }
    try std.testing.expect(finished);
}

test "C ABI null safety, bounds checking, and invalid input rejection" {
    // Version & allocator edge cases
    try std.testing.expect(hz_version_len() > 0);
    try std.testing.expectEqualStrings(core.version, hz_version_ptr()[0..hz_version_len()]);
    try std.testing.expect(hz_alloc(0) == null);
    const p = hz_alloc(32).?;
    hz_free(p, 32);
    hz_free(null, 32);
    hz_free(null, 0);

    // hz_create null/invalid config handling
    if (comptime pmod.enabled_provider_count == 0) {
        try std.testing.expect(hz_create(null, 0) == null);
        return;
    }
    const def_s = hz_create(null, 0).?;
    hz_destroy(def_s);
    try std.testing.expect(hz_create(null, 5) == null);
    try std.testing.expect(hz_create("{bad".ptr, 4) == null);
    try std.testing.expect(hz_create("[]".ptr, 2) == null);

    // Null session handle across every exported function
    hz_destroy(null);
    hz_set_now_ms(null, 123);
    hz_cancel(null);
    try std.testing.expectEqual(@as(i32, -1), hz_submit(null, "hi".ptr, 2));
    try std.testing.expectEqual(@as(i32, -1), hz_steer(null, "hi".ptr, 2));
    try std.testing.expectEqual(@as(i32, -1), hz_step(null, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_transcript_disk(null, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_transcript_unchanged(null));
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(null, "{}".ptr, 2));
    try std.testing.expectEqual(@as(i32, -1), hz_inject_note(null, "note".ptr, 4));
    try std.testing.expectEqual(@as(i32, -1), hz_trigger_compaction(null, 1));
    try std.testing.expectEqual(@as(i32, -1), hz_stop_with(null, "done".ptr, 4, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_http_response(null, 200, null, 0, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_sse_chunk(null, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_sse_eof(null));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_ws_event(null, "{}".ptr, 2));
    try std.testing.expectEqual(@as(i32, -1), hz_take_ws_frame(null, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_auth_refreshed(null, null, 0, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_auth_error(null, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_network_error(null, 1, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_sleep_done(null));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_tool_result(null, null, 0, null, 0, 0, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_get_transcript(null, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_get_meta(null, null, 0));

    // Bounds & validation checks on a live session
    const s = hz_create(null, 0).?;
    defer hz_destroy(s);

    try std.testing.expectEqual(@as(i32, -1), hz_submit(s, null, 3));
    try std.testing.expectEqual(@as(i32, -1), hz_steer(s, null, 3));
    try std.testing.expectEqual(@as(i32, -1), hz_inject_note(s, null, 3));
    try std.testing.expectEqual(@as(i32, 0), hz_inject_note(s, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_transcript_disk(s, null, 3));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_http_response(s, -1, null, 0, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_http_response(s, 70000, null, 0, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_http_response(s, 200, null, 2, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_http_response(s, 200, null, 0, null, 2));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_sse_chunk(s, null, 2));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_ws_event(s, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_ws_event(s, null, 4));
    try std.testing.expectEqual(@as(i32, 0), hz_take_ws_frame(s, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_auth_refreshed(s, null, 3, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_auth_refreshed(s, null, 0, null, 3));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_auth_error(s, null, 3));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_network_error(s, 1, null, 2));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_tool_result(s, null, 2, null, 0, 0, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_feed_tool_result(s, null, 0, null, 2, 0, 0));

    // hz_apply_turn_overrides validation
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(s, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(s, null, 5));
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(s, "{bad".ptr, 4));
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(s, "[]".ptr, 2));
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(s, "{\"model\":123}".ptr, 13));
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(s, "{\"effort\":true}".ptr, 15));
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(s, "{\"speed\":[]}".ptr, 12));
    try std.testing.expectEqual(@as(i32, -1), hz_apply_turn_overrides(s, "{\"service_tier\":{}}".ptr, 19));
    try std.testing.expectEqual(@as(i32, 0), hz_apply_turn_overrides(s, "{}".ptr, 2));

    // hz_stop_with validation (rejects non-terminal & unknown statuses)
    try std.testing.expectEqual(@as(i32, -1), hz_stop_with(s, null, 0, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_stop_with(s, "idle".ptr, 4, "x".ptr, 1));
    try std.testing.expectEqual(@as(i32, -1), hz_stop_with(s, "running".ptr, 7, "x".ptr, 1));
    try std.testing.expectEqual(@as(i32, -1), hz_stop_with(s, "unknown".ptr, 7, "x".ptr, 1));
    try std.testing.expectEqual(@as(i32, -1), hz_stop_with(s, "done".ptr, 4, null, 5));
    // Non-done status with empty summary safely defaults summary without hitting assertion
    try std.testing.expectEqual(@as(i32, 0), hz_stop_with(s, "interrupted".ptr, 11, null, 0));
}

test "C ABI Seam 1 & 4 parity: overrides, notes, unchanged fast-path, dynamic step sizing, tool loop, compaction, stop_with" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    // 1. Multi-turn flow with dynamic buffer probing, overrides, note injection, tool_exec, and transcript/meta getters
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"ws_mode":"off","speed":"standard","service_tier":"default","shell_mode":"persistent","now_ms":1000}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);

        const task = "run echo hello";
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, task.ptr, task.len));

        var saw_persist = false;
        var saw_http_1 = false;
        var saw_tool = false;
        var finished = false;
        var http_count: usize = 0;

        for (0..30) |i| {
            hz_set_now_ms(s, 1000 + @as(i64, @intCast(i)) * 100);
            // Probe exact size with NULL buffer first to verify pending_step_json caching never drops persist/check_transcript_edit!
            const probe = hz_step(s, null, 0);
            try std.testing.expect(probe < 0);
            const need: usize = @intCast(-probe);
            // Second small-buffer probe must return the exact same required length
            var tiny: [4]u8 = undefined;
            try std.testing.expectEqual(probe, hz_step(s, &tiny, tiny.len));

            const dyn = try gpa.alloc(u8, need);
            defer gpa.free(dyn);
            const got = hz_step(s, dyn.ptr, dyn.len);
            try std.testing.expectEqual(@as(i32, @intCast(need)), got);

            var parsed = try json_util.parse(gpa, dyn);
            defer parsed.deinit();
            const act = json_util.getString(parsed.value, "action").?;

            if (std.mem.eql(u8, act, "check_transcript_edit")) {
                const when = json_util.getString(parsed.value, "when").?;
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
                if (std.mem.eql(u8, when, "before the call") and http_count == 0) {
                    // Apply per-turn overrides (overwriting & clearing to verify leak-freedom) and inject a harness note
                    const ov1 = "{\"model\":\"gpt-6.1-sol\",\"effort\":\"low\",\"speed\":\"fast\",\"service_tier\":\"priority\"}";
                    try std.testing.expectEqual(@as(i32, 0), hz_apply_turn_overrides(s, ov1.ptr, ov1.len));
                    const ov2 = "{\"reasoning_effort\":\"medium\",\"service_tier\":null}";
                    try std.testing.expectEqual(@as(i32, 0), hz_apply_turn_overrides(s, ov2.ptr, ov2.len));
                    const note = "[policy] keep shell commands concise";
                    try std.testing.expectEqual(@as(i32, 0), hz_inject_note(s, note.ptr, note.len));
                }
            } else if (std.mem.eql(u8, act, "persist")) {
                saw_persist = true;
            } else if (std.mem.eql(u8, act, "http_request")) {
                http_count += 1;
                const body = json_util.getString(parsed.value, "body").?;
                try std.testing.expectEqual(false, json_util.getBool(parsed.value, "use_ws").?);
                try std.testing.expectEqual(false, json_util.getBool(parsed.value, "is_compaction").?);
                try std.testing.expect(json_util.getInt(parsed.value, "request_num").? >= 1);

                if (http_count == 1) {
                    saw_http_1 = true;
                    // Overridden model, reasoning.effort, service_tier (from speed=fast after clearing service_tier), and injected note on wire!
                    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-6.1-sol\"") != null);
                    try std.testing.expect(std.mem.indexOf(u8, body, "\"effort\":\"medium\"") != null);
                    try std.testing.expect(std.mem.indexOf(u8, body, "\"service_tier\":\"priority\"") != null);
                    try std.testing.expect(std.mem.indexOf(u8, body, "[policy] keep shell commands concise") != null);
                    const resp1 =
                        \\{"id":"r1","status":"completed","model":"gpt-6.1-sol","output":[
                        \\ {"type":"function_call","id":"fc1","call_id":"call_abi_1","name":"bash","arguments":"{\"command\":\"echo hello\",\"description\":\"say hello\"}"}
                        \\],"usage":{"input_tokens":100,"output_tokens":15}}
                    ;
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp1.ptr, resp1.len));
                } else {
                    const resp2 =
                        \\{"id":"r2","status":"completed","model":"gpt-6.1-sol","output":[
                        \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"all done: hello"}]}
                        \\],"usage":{"input_tokens":140,"output_tokens":12}}
                    ;
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp2.ptr, resp2.len));
                }
            } else if (std.mem.eql(u8, act, "tool_exec")) {
                saw_tool = true;
                const cid = json_util.getString(parsed.value, "call_id").?;
                try std.testing.expectEqualStrings("call_abi_1", cid);
                try std.testing.expectEqualStrings("echo hello", json_util.getString(parsed.value, "command").?);
                try std.testing.expect(json_util.getString(parsed.value, "args_json") != null);
                const out = "hello\n";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_tool_result(s, cid.ptr, cid.len, out.ptr, out.len, 0, 0));
            } else if (std.mem.eql(u8, act, "done")) {
                try std.testing.expectEqualStrings("done", json_util.getString(parsed.value, "status").?);
                try std.testing.expectEqualStrings("all done: hello", json_util.getString(parsed.value, "summary").?);
                finished = true;
                break;
            }
        }
        try std.testing.expect(saw_persist);
        try std.testing.expect(saw_http_1);
        try std.testing.expect(saw_tool);
        try std.testing.expect(finished);

        // Verify hz_get_transcript and hz_get_meta size-probe + full read
        const tr_need = -hz_get_transcript(s, null, 0);
        try std.testing.expect(tr_need > 10);
        const tr_buf = try gpa.alloc(u8, @intCast(tr_need));
        defer gpa.free(tr_buf);
        try std.testing.expectEqual(tr_need, hz_get_transcript(s, tr_buf.ptr, tr_buf.len));
        try std.testing.expect(std.mem.indexOf(u8, tr_buf, "all done: hello") != null);

        const meta_need = -hz_get_meta(s, null, 0);
        try std.testing.expect(meta_need > 10);
        const meta_buf = try gpa.alloc(u8, @intCast(meta_need));
        defer gpa.free(meta_buf);
        try std.testing.expectEqual(meta_need, hz_get_meta(s, meta_buf.ptr, meta_buf.len));
        try std.testing.expect(std.mem.indexOf(u8, meta_buf, "\"status\": \"done\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, meta_buf, "\"bash_calls\": 1") != null);
    }

    // 2. hz_trigger_compaction (force=0 respects enabled=false; force=1 compacts and sets is_compaction=true)
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"compaction":{"enabled":false,"threshold_tokens":1000000,"keep_recent_tokens":5}}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);

        // Seed a transcript large enough to compact via feedTranscriptDisk during submit
        const seed_tr =
            \\{"items":[
            \\  {"type":"message","role":"user","content":[{"type":"input_text","text":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]},
            \\  {"type":"message","role":"assistant","content":[{"type":"output_text","text":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]}
            \\]}
        ;
        const task = "next step";
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, task.ptr, task.len));

        var buf: [32768]u8 = undefined;
        // First step: check_transcript_edit (between turns) -> load seed_tr
        var n = hz_step(s, &buf, buf.len);
        try std.testing.expect(n > 0);
        try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_disk(s, seed_tr.ptr, seed_tr.len));

        // force=0 returns 0 because compaction.enabled == false
        try std.testing.expectEqual(@as(i32, 0), hz_trigger_compaction(s, 0));

        var triggered = false;
        var saw_compaction_http = false;
        var finished = false;
        for (0..30) |_| {
            n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                if (!triggered) {
                    triggered = true;
                    try std.testing.expectEqual(@as(i32, 1), hz_trigger_compaction(s, 1));
                    // Second call while active returns 0
                    try std.testing.expectEqual(@as(i32, 0), hz_trigger_compaction(s, 1));
                } else if (std.mem.indexOf(u8, slice, "\"is_compaction\":true") != null) {
                    saw_compaction_http = true;
                    const cresp = "{\"id\":\"cs\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"## Goal\\nShort\"}]}],\"usage\":{\"input_tokens\":40,\"output_tokens\":10}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, cresp.ptr, cresp.len));
                } else {
                    const r2 = "{\"id\":\"r2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"compacted ok\"}]}],\"usage\":{\"input_tokens\":30,\"output_tokens\":5}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, r2.ptr, r2.len));
                }
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"summary\":\"compacted ok\"") != null);
                finished = true;
                break;
            }
        }
        try std.testing.expect(saw_compaction_http);
        try std.testing.expect(finished);
    }

    // 3. hz_stop_with transitions cleanly to terminal status + meta + done action
    {
        const s = hz_create(null, 0).?;
        defer hz_destroy(s);
        hz_set_now_ms(s, 2500);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "work".ptr, 4));
        const st = "stopped_max_turns";
        const sum = "stopped by external policy";
        try std.testing.expectEqual(@as(i32, 0), hz_stop_with(s, st.ptr, st.len, sum.ptr, sum.len));

        var buf: [4096]u8 = undefined;
        // First step: persist
        var n = hz_step(s, &buf, buf.len);
        try std.testing.expect(n > 0);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "\"action\":\"persist\"") != null);
        // Second step: done
        n = hz_step(s, &buf, buf.len);
        try std.testing.expect(n > 0);
        const done_slice = buf[0..@intCast(n)];
        try std.testing.expect(std.mem.indexOf(u8, done_slice, "\"action\":\"done\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, done_slice, "\"status\":\"stopped_max_turns\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, done_slice, "\"summary\":\"stopped by external policy\"") != null);

        n = hz_get_meta(s, &buf, buf.len);
        try std.testing.expect(n > 0);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "\"status\": \"stopped_max_turns\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "\"finish_summary\": \"stopped by external policy\"") != null);
    }
}

test "C ABI WebSocket events, retry sleep fields, and need_auth_refresh encoding" {
    if (comptime !build_options.enable_responses) return;
    // 1. WebSocket mode + ws_create_frame + early steer + hz_feed_ws_event
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","api_base":"http://127.0.0.1:9999/v1","stream":true,"ws_mode":"on"}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "ws hello".ptr, 8));

        var buf: [32768]u8 = undefined;
        var saw_ws_req = false;
        var finished = false;
        for (0..20) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                saw_ws_req = true;
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"use_ws\":true") != null);
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"ws_create_frame\":") != null);

                // Invalid WS JSON returns -1
                try std.testing.expectEqual(@as(i32, -1), hz_feed_ws_event(s, "{bad".ptr, 4));
                // Early steer before response.created exercises out_frames freeing inside hz_feed_ws_event
                try std.testing.expectEqual(@as(i32, 0), hz_steer(s, "focus".ptr, 5));
                const ws_events = [_][]const u8{
                    "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_ws_1\",\"status\":\"in_progress\"}}",
                    "{\"type\":\"response.steer.accepted\"}",
                    "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"part1 \"}]}}",
                    "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ws_1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":20,\"output_tokens\":4}}}",
                    "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_ws_2\",\"status\":\"in_progress\"}}",
                    "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m2\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ws reply\"}]}}",
                    "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ws_2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":25,\"output_tokens\":5}}}",
                };
                for (ws_events) |ev| {
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_ws_event(s, ev.ptr, ev.len));
                }
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"summary\":\"part1 ws reply\"") != null);
                finished = true;
                break;
            }
        }
        try std.testing.expect(saw_ws_req);
        try std.testing.expect(finished);
    }

    // 2. HTTP 500 -> sleep action includes attempt & max_retries; HTTP 401 chatgpt -> need_auth_refresh
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"auth_kind":"chatgpt","retry_delay_base_ms":1}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "hi".ptr, 2));

        var buf: [16384]u8 = undefined;
        var calls: usize = 0;
        var saw_sleep = false;
        var saw_auth_refresh = false;
        for (0..20) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                calls += 1;
                if (calls == 1) {
                    const err500 = "{\"error\":{\"message\":\"boom\"}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 500, null, 0, err500.ptr, err500.len));
                } else {
                    const err401 = "{\"error\":{\"message\":\"expired\"}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 401, null, 0, err401.ptr, err401.len));
                }
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"sleep\"") != null) {
                saw_sleep = true;
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"attempt\":1") != null);
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"max_retries\":4") != null);
                try std.testing.expectEqual(@as(i32, 0), hz_feed_sleep_done(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"need_auth_refresh\"") != null) {
                saw_auth_refresh = true;
                break;
            }
        }
        try std.testing.expect(saw_sleep);
        try std.testing.expect(saw_auth_refresh);
    }
}

test "C ABI hz_take_ws_frame, hz_feed_auth_refreshed, hz_feed_auth_error, and retry base clamping" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    // 1. hz_take_ws_frame pops queued outbound steer frames from both hz_feed_ws_event (early steer) and hz_steer (live steer)
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","api_base":"http://127.0.0.1:9999/v1","stream":true,"ws_mode":"on"}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_take_ws_frame(s, null, 0));
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "ws steer test".ptr, 13));

        var buf: [32768]u8 = undefined;
        var finished = false;
        for (0..20) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                // Early steer before response.created -> buffered internally until response.created
                try std.testing.expectEqual(@as(i32, 0), hz_steer(s, "early-steer".ptr, 11));
                try std.testing.expectEqual(@as(i32, 0), hz_take_ws_frame(s, null, 0));

                // response.created flushes early steer into pending_ws_frames
                const ev_created = "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_ws_a\",\"status\":\"in_progress\"}}";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_ws_event(s, ev_created.ptr, ev_created.len));

                // Live steer after response.created queues a second outbound frame via hz_steer
                try std.testing.expectEqual(@as(i32, 0), hz_steer(s, "live-steer".ptr, 10));

                // Probe size without popping (NULL buf + undersized buf both return exact -required_len)
                const probe1 = hz_take_ws_frame(s, null, 0);
                try std.testing.expect(probe1 < 0);
                var tiny: [4]u8 = undefined;
                try std.testing.expectEqual(probe1, hz_take_ws_frame(s, &tiny, tiny.len));

                const f1 = try gpa.alloc(u8, @intCast(-probe1));
                defer gpa.free(f1);
                try std.testing.expectEqual(-probe1, hz_take_ws_frame(s, f1.ptr, f1.len));
                try std.testing.expect(std.mem.indexOf(u8, f1, "\"response.steer\"") != null);
                try std.testing.expect(std.mem.indexOf(u8, f1, "early-steer") != null);
                try std.testing.expect(std.mem.indexOf(u8, f1, "resp_ws_a") != null);

                // Pop second frame (FIFO order)
                const probe2 = hz_take_ws_frame(s, null, 0);
                try std.testing.expect(probe2 < 0);
                const f2 = try gpa.alloc(u8, @intCast(-probe2));
                defer gpa.free(f2);
                try std.testing.expectEqual(-probe2, hz_take_ws_frame(s, f2.ptr, f2.len));
                try std.testing.expect(std.mem.indexOf(u8, f2, "\"response.steer\"") != null);
                try std.testing.expect(std.mem.indexOf(u8, f2, "live-steer") != null);

                // Queue is now empty
                try std.testing.expectEqual(@as(i32, 0), hz_take_ws_frame(s, &buf, buf.len));

                // Server accepts both steers, finishes resp_ws_a, and continues in resp_ws_b
                const evs = [_][]const u8{
                    "{\"type\":\"response.steer.accepted\"}",
                    "{\"type\":\"response.steer.accepted\"}",
                    "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"part1 \"}]}}",
                    "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ws_a\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}",
                    "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_ws_b\",\"status\":\"in_progress\"}}",
                    "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m2\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ws ok\"}]}}",
                    "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ws_b\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":12,\"output_tokens\":3}}}",
                };
                for (evs) |ev| try std.testing.expectEqual(@as(i32, 0), hz_feed_ws_event(s, ev.ptr, ev.len));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"summary\":\"part1 ws ok\"") != null);
                finished = true;
                break;
            }
        }
        try std.testing.expect(finished);
    }

    // 1b. Unpopped frames in pending_ws_frames are freed cleanly on hz_destroy (zero leaks)
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","api_base":"http://127.0.0.1:9999/v1","stream":true,"ws_mode":"on"}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "ws leak check".ptr, 13));

        var buf: [32768]u8 = undefined;
        var queued_unpopped = false;
        for (0..12) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                const ev_created = "{\"type\":\"response.created\",\"response\":{\"id\":\"resp_ws_leak\",\"status\":\"in_progress\"}}";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_ws_event(s, ev_created.ptr, ev_created.len));
                try std.testing.expectEqual(@as(i32, 0), hz_steer(s, "unpopped-steer".ptr, 14));
                try std.testing.expect(hz_take_ws_frame(s, null, 0) < 0);
                queued_unpopped = true;
                break;
            }
        }
        try std.testing.expect(queued_unpopped);
    }

    // 2. hz_feed_auth_refreshed copies token/auth_kind safely, retries HTTP request with new bearer token, and succeeds
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"auth_kind":"chatgpt","token":"stale-tok"}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "hi".ptr, 2));

        var buf: [16384]u8 = undefined;
        var calls: usize = 0;
        var refreshed = false;
        var finished = false;
        for (0..20) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                calls += 1;
                if (calls == 1) {
                    try std.testing.expect(std.mem.indexOf(u8, slice, "Bearer stale-tok") != null);
                    const err401 = "{\"error\":{\"message\":\"expired\"}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 401, null, 0, err401.ptr, err401.len));
                } else {
                    try std.testing.expect(std.mem.indexOf(u8, slice, "Bearer fresh-tok") != null);
                    const ok_resp = "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"refreshed ok\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, ok_resp.ptr, ok_resp.len));
                }
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"need_auth_refresh\"") != null) {
                refreshed = true;
                // Overwrite temporary stack buffers immediately after call to prove ownership duplication
                var tmp_tok: [9]u8 = "fresh-tok".*;
                var tmp_kind: [7]u8 = "chatgpt".*;
                try std.testing.expectEqual(@as(i32, 0), hz_feed_auth_refreshed(s, &tmp_tok, tmp_tok.len, &tmp_kind, tmp_kind.len));
                @memset(&tmp_tok, 'X');
                @memset(&tmp_kind, 'Y');
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"summary\":\"refreshed ok\"") != null);
                finished = true;
                break;
            }
        }
        try std.testing.expect(refreshed);
        try std.testing.expectEqual(@as(usize, 2), calls);
        try std.testing.expect(finished);
        // Exercise overwrite & clear paths of owned_auth_token / owned_auth_kind for leak freedom
        try std.testing.expectEqual(@as(i32, 0), hz_feed_auth_refreshed(s, "tok2".ptr, 4, "api_key".ptr, 7));
        try std.testing.expectEqual(@as(i32, 0), hz_feed_auth_refreshed(s, null, 0, null, 0));
    }

    // 3. hz_feed_auth_error cleanly exits need_auth_refresh into terminal error status
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"auth_kind":"chatgpt","token":"stale-tok"}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "hi".ptr, 2));

        var buf: [16384]u8 = undefined;
        var saw_auth_refresh = false;
        var saw_error_done = false;
        for (0..20) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                const err401 = "{\"error\":{\"message\":\"expired\"}}";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 401, null, 0, err401.ptr, err401.len));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"need_auth_refresh\"") != null) {
                saw_auth_refresh = true;
                const msg = "sign-in expired";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_auth_error(s, msg.ptr, msg.len));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"status\":\"error\"") != null);
                try std.testing.expect(std.mem.indexOf(u8, slice, "\"summary\":\"sign-in expired\"") != null);
                saw_error_done = true;
                break;
            }
        }
        try std.testing.expect(saw_auth_refresh);
        try std.testing.expect(saw_error_done);
    }

    // 4. Huge retry_delay_base_ms and connection_retry_base_ms are clamped to [1, 3_600_000] without overflow
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"retry_delay_base_ms":9223372036854775807,"connection_retry_base_ms":9223372036854775807,"request_max_retries":2}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "hi".ptr, 2));

        var buf: [16384]u8 = undefined;
        var sleep_count: usize = 0;
        var saw_conn_sleep = false;
        for (0..30) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            var parsed = try json_util.parse(gpa, slice);
            defer parsed.deinit();
            const act = json_util.getString(parsed.value, "action").?;
            if (std.mem.eql(u8, act, "check_transcript_edit")) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.eql(u8, act, "http_request")) {
                if (sleep_count < 2) {
                    const err500 = "{\"error\":{\"message\":\"boom\"}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 500, null, 0, err500.ptr, err500.len));
                } else {
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_network_error(s, 1, "refused".ptr, 7));
                }
            } else if (std.mem.eql(u8, act, "sleep")) {
                const wait_ms = json_util.getInt(parsed.value, "wait_ms").?;
                const layer = json_util.getString(parsed.value, "layer").?;
                if (std.mem.eql(u8, layer, "request")) {
                    sleep_count += 1;
                    if (sleep_count == 1) {
                        // Clamped base = 3_600_000 * 2^0 * [0.9..1.1]
                        try std.testing.expect(wait_ms >= 3_240_000 and wait_ms <= 3_960_000);
                    } else {
                        // Clamped base = 3_600_000 * 2^1 * [0.9..1.1]
                        try std.testing.expect(wait_ms >= 6_480_000 and wait_ms <= 7_920_000);
                    }
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_sleep_done(s));
                } else if (std.mem.eql(u8, layer, "connection")) {
                    try std.testing.expectEqual(@as(i64, harness.MAX_CONN_RETRY_CAP_MS), wait_ms);
                    saw_conn_sleep = true;
                    break;
                }
            }
        }
        try std.testing.expectEqual(@as(usize, 2), sleep_count);
        try std.testing.expect(saw_conn_sleep);
    }

    // 5. retry_delay_base_ms = 0 clamps to >= 1
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"retry_delay_base_ms":0}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "hi".ptr, 2));

        var buf: [16384]u8 = undefined;
        var saw_sleep = false;
        for (0..15) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            var parsed = try json_util.parse(gpa, slice);
            defer parsed.deinit();
            const act = json_util.getString(parsed.value, "action").?;
            if (std.mem.eql(u8, act, "check_transcript_edit")) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.eql(u8, act, "http_request")) {
                const err500 = "{\"error\":{\"message\":\"boom\"}}";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 500, null, 0, err500.ptr, err500.len));
            } else if (std.mem.eql(u8, act, "sleep")) {
                const wait_ms = json_util.getInt(parsed.value, "wait_ms").?;
                try std.testing.expectEqual(@as(i64, 1), wait_ms);
                saw_sleep = true;
                break;
            }
        }
        try std.testing.expect(saw_sleep);
    }
}
