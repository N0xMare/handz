const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const harness = core.harness;
const json_util = core.json_util;
const pmod = core.providers.mod;

const Allocator = std.mem.Allocator;

var test_allocator_override: ?Allocator = null;

fn abiAllocator() Allocator {
    if (builtin.is_test) {
        if (test_allocator_override) |a| return a;
        return std.testing.allocator;
    }
    if (builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64) {
        return std.heap.wasm_allocator;
    }
    return std.heap.smp_allocator;
}

const Handle = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    session: harness.Session,
    now_ms: i64 = 0,
    pending_step_json: ?[]u8 = null,
    pending_batch_json: ?[]u8 = null,
    pending_events_json: ?[]u8 = null,
    pending_journal_json: ?[]u8 = null,
    pending_ws_frames: std.ArrayListUnmanaged([]u8) = .empty,
    owned_auth_token: ?[]u8 = null,
    owned_auth_kind: ?[]u8 = null,

    fn clearPendingStep(self: *Handle) void {
        if (self.pending_step_json) |buf| {
            self.allocator.free(buf);
            self.pending_step_json = null;
        }
    }

    fn clearPendingBatch(self: *Handle) void {
        if (self.pending_batch_json) |buf| {
            self.allocator.free(buf);
            self.pending_batch_json = null;
        }
    }

    fn clearPendingEvents(self: *Handle) void {
        if (self.pending_events_json) |buf| {
            self.allocator.free(buf);
            self.pending_events_json = null;
        }
    }

    fn clearPendingJournal(self: *Handle) void {
        if (self.pending_journal_json) |buf| {
            self.allocator.free(buf);
            self.pending_journal_json = null;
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
            harness.applySessionConfigJson(aa, &cfg, parsed) catch {
                h.arena.deinit();
                gpa.destroy(h);
                return null;
            };
            if (json_util.getInt(parsed, "now_ms")) |i| h.now_ms = i;
        }
    }

    h.session = harness.Session.init(gpa, cfg, h.now_ms) catch {
        h.arena.deinit();
        gpa.destroy(h);
        return null;
    };
    // C/WASM ABI does not expose calltrace streams; disable encoding so `trace.seen` never grows unboundedly.
    h.session.trace.enabled = false;
    return @ptrCast(h);
}

pub export fn hz_destroy(sess_ptr: ?*anyopaque) void {
    const ptr = sess_ptr orelse return;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    const gpa = h.allocator;
    h.clearPendingStep();
    h.clearPendingBatch();
    h.clearPendingEvents();
    h.clearPendingJournal();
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
    h.clearPendingBatch();
    h.clearPendingWsFrames();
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
            h.session.cancelLastPendingSteer();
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
    h.clearPendingBatch();
    h.clearPendingWsFrames();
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
    if (force == 0 and !h.session.cfg.compaction.isEnabled()) return 0;
    const started = h.session.triggerProactiveCompaction(h.now_ms) catch return -2;
    if (started) {
        h.clearPendingStep();
        h.clearPendingBatch();
        h.clearPendingWsFrames();
    }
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
    h.clearPendingBatch();
    h.clearPendingWsFrames();
    h.session.stopWith(st, summary, h.now_ms) catch return -2;
    return 0;
}

fn writeStrField(w: *std.Io.Writer, key: []const u8, val: []const u8) std.Io.Writer.Error!void {
    try w.writeAll(",\"");
    try w.writeAll(key);
    try w.writeAll("\":");
    try json_util.writeJsonString(w, val);
}

fn writeIntField(w: *std.Io.Writer, key: []const u8, val: i64) std.Io.Writer.Error!void {
    try w.writeAll(",\"");
    try w.writeAll(key);
    try w.writeAll("\":");
    try w.print("{d}", .{val});
}

fn writeBoolField(w: *std.Io.Writer, key: []const u8, val: bool) std.Io.Writer.Error!void {
    try w.writeAll(",\"");
    try w.writeAll(key);
    try w.writeAll(if (val) "\":true" else "\":false");
}

fn writeToolCallPayload(
    w: *std.Io.Writer,
    include_action: bool,
    call_id: []const u8,
    tool_index: u32,
    tool_count: u32,
    name: []const u8,
    is_builtin_bash: bool,
    command: []const u8,
    description: ?[]const u8,
    timeout_s: u32,
    args_json: []const u8,
) std.Io.Writer.Error!void {
    if (include_action) {
        try w.writeAll("{\"action\":\"tool_exec\"");
        try writeStrField(w, "call_id", call_id);
    } else {
        try w.writeAll("{\"call_id\":");
        try json_util.writeJsonString(w, call_id);
    }
    try writeIntField(w, "tool_index", tool_index);
    try writeIntField(w, "tool_count", tool_count);
    try writeStrField(w, "name", name);
    try writeBoolField(w, "is_builtin_bash", is_builtin_bash);
    if (is_builtin_bash) {
        try writeStrField(w, "command", command);
        if (description) |d| try writeStrField(w, "description", d);
        try writeIntField(w, "timeout_s", timeout_s);
    }
    try writeStrField(w, "args_json", args_json);
    try w.writeByte('}');
}

fn writeActionJson(w: *std.Io.Writer, act: harness.Action) std.Io.Writer.Error!void {
    switch (act) {
        .idle => try w.writeAll("{\"action\":\"idle\"}"),
        .check_transcript_edit => |when| {
            try w.writeAll("{\"action\":\"check_transcript_edit\"");
            try writeStrField(w, "when", when.label());
            try w.writeByte('}');
        },
        .need_auth_refresh => try w.writeAll("{\"action\":\"need_auth_refresh\"}"),
        .http_request => |req| {
            try w.writeAll("{\"action\":\"http_request\"");
            try writeStrField(w, "url", req.url);
            try writeStrField(w, "body", req.body_json);
            try writeBoolField(w, "stream", req.is_stream);
            try writeBoolField(w, "use_ws", req.use_ws);
            if (req.ws_create_frame) |f| {
                try writeStrField(w, "ws_create_frame", f);
            }
            try writeIntField(w, "idle_timeout_ms", clampI64(req.idle_timeout_ms));
            try writeIntField(w, "request_num", clampI64(req.request_num));
            try writeBoolField(w, "is_compaction", req.is_compaction);
            try w.writeAll(",\"headers\":{");
            for (req.headers, 0..) |hdr, i| {
                if (i > 0) try w.writeByte(',');
                try json_util.writeJsonString(w, hdr.name);
                try w.writeByte(':');
                try json_util.writeJsonString(w, hdr.value);
            }
            try w.writeAll("}}");
        },
        .tool_exec => |t| {
            try writeToolCallPayload(
                w,
                true,
                t.call_id,
                t.tool_index,
                t.tool_count,
                t.name,
                t.is_builtin_bash,
                t.command,
                t.description,
                t.timeout_s,
                t.args_json,
            );
        },
        .sleep => |sl| {
            try w.writeAll("{\"action\":\"sleep\"");
            try writeIntField(w, "wait_ms", clampI64(sl.wait_ms));
            try writeStrField(w, "reason", sl.reason);
            try writeStrField(w, "layer", sl.layer.toString());
            try writeIntField(w, "attempt", sl.attempt);
            if (sl.max_retries) |mr| try writeIntField(w, "max_retries", mr);
            try w.writeByte('}');
        },
        .persist => |p| {
            try w.writeAll("{\"action\":\"persist\"");
            try writeBoolField(w, "save_transcript", p.save_transcript);
            try writeBoolField(w, "save_last_good", p.save_last_good);
            try writeBoolField(w, "save_meta", p.save_meta);
            try w.writeByte('}');
        },
        .done => |d| {
            try w.writeAll("{\"action\":\"done\"");
            try writeStrField(w, "status", d.status.toString());
            try writeStrField(w, "summary", d.summary);
            try w.writeByte('}');
        },
    }
}

fn encodeActionJson(allocator: Allocator, act: harness.Action) Allocator.Error![]u8 {
    const est: usize = switch (act) {
        .http_request => |req| req.body_json.len +| 256,
        .tool_exec => |t| t.command.len +| t.args_json.len +| 160,
        .done => |d| d.summary.len +| 96,
        else => 128,
    };
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, est);
    errdefer out.deinit();
    writeActionJson(&out.writer, act) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

pub export fn hz_step(sess_ptr: ?*anyopaque, out_ptr: ?[*]u8, out_cap: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));

    if (h.pending_step_json) |cached| {
        std.debug.assert(cached.len <= @as(usize, std.math.maxInt(i32)));
        if (cached.len > @as(usize, std.math.maxInt(i32))) {
            h.allocator.free(cached);
            h.pending_step_json = null;
            return -3;
        }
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
    // The C/WASM ABI does not expose a calltrace drain; discard pending blobs/requests
    // after each step so long-running sessions never accumulate unbounded trace RAM.
    h.session.trace.clearPending();

    const encoded = encodeActionJson(h.allocator, act) catch {
        h.session.restoreUnemittedAction(act);
        return -3;
    };
    if (encoded.len > @as(usize, std.math.maxInt(i32))) {
        h.allocator.free(encoded);
        h.session.restoreUnemittedAction(act);
        return -3;
    }
    if (out_ptr == null or out_cap < encoded.len) {
        h.pending_step_json = encoded;
        return -@as(i32, @intCast(encoded.len));
    }
    @memcpy(out_ptr.?[0..encoded.len], encoded);
    const written: i32 = @intCast(encoded.len);
    h.allocator.free(encoded);
    return written;
}

pub export fn hz_feed_transcript_disk(sess_ptr: ?*anyopaque, data_ptr: ?[*]const u8, data_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (data_ptr == null and data_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    const slice: ?[]const u8 = if (data_ptr) |p| p[0..data_len] else null;
    h.session.feedTranscriptDisk(slice, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_transcript_unchanged(sess_ptr: ?*anyopaque) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    h.session.feedTranscriptUnchanged(h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_mark_saved(
    sess_ptr: ?*anyopaque,
    raw_ptr: ?[*]const u8,
    raw_len: usize,
    is_good: bool,
) i32 {
    const ptr = sess_ptr orelse return -1;
    if (raw_ptr == null and raw_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    const raw = if (raw_ptr) |p| p[0..raw_len] else "";
    h.session.transcript.markSaved(raw, is_good) catch return -3;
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
    h.clearPendingBatch();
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
    h.clearPendingBatch();
    const chunk = if (chunk_ptr) |p| p[0..chunk_len] else "";
    h.session.feedSseChunk(chunk, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_sse_eof(sess_ptr: ?*anyopaque) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    h.session.feedSseEof(null, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_ws_event(sess_ptr: ?*anyopaque, json_ptr: ?[*]const u8, json_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (json_ptr == null or json_len == 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    const raw = json_ptr.?[0..json_len];
    const maybe_frames = h.session.feedWsTextFrame(raw, h.now_ms) catch {
        if (h.session.active_stream != .ws) h.clearPendingWsFrames();
        return -2;
    };
    if (maybe_frames) |frames| {
        defer h.allocator.free(frames);
        h.pending_ws_frames.ensureUnusedCapacity(h.allocator, frames.len) catch {
            for (frames) |f| h.allocator.free(f);
            if (h.session.active_stream != .ws) h.clearPendingWsFrames();
            return -2;
        };
        for (frames) |f| {
            h.pending_ws_frames.appendAssumeCapacity(f);
        }
    }
    if (h.session.active_stream != .ws) {
        h.clearPendingWsFrames();
    }
    return 0;
}

pub export fn hz_feed_ws_handshake_error(
    sess_ptr: ?*anyopaque,
    status: u16,
    body_ptr: ?[*]const u8,
    body_len: usize,
    now_ms: u64,
) i32 {
    const ptr = sess_ptr orelse return -1;
    if (body_ptr == null and body_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    h.clearPendingWsFrames();
    const body = if (body_ptr) |p| p[0..body_len] else "";
    h.session.feedWsHandshakeError(status, null, body, clampI64(now_ms)) catch return -2;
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
    h.clearPendingBatch();
    h.session.feedAuthRefreshed(if (new_tok_owned) |t| t else null, kind_slice);
    return 0;
}

pub export fn hz_feed_auth_error(sess_ptr: ?*anyopaque, msg_ptr: ?[*]const u8, msg_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (msg_ptr == null and msg_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    const msg = if (msg_ptr) |p| p[0..msg_len] else "";
    h.session.feedAuthError(msg, true, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_auth_error_ex(
    sess_ptr: ?*anyopaque,
    msg_ptr: ?[*]const u8,
    msg_len: usize,
    need_login: bool,
    now_ms: u64,
) i32 {
    const ptr = sess_ptr orelse return -1;
    if (msg_ptr == null and msg_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    const msg = if (msg_ptr) |p| p[0..msg_len] else "";
    h.session.feedAuthError(msg, need_login, clampI64(now_ms)) catch return -2;
    return 0;
}

pub export fn hz_feed_network_error(sess_ptr: ?*anyopaque, kind: i32, msg_ptr: ?[*]const u8, msg_len: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    if (msg_ptr == null and msg_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    h.clearPendingWsFrames();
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
    h.clearPendingBatch();
    h.session.feedSleepDone();
    return 0;
}

fn encodeToolBatchJson(
    allocator: Allocator,
    batch: []const harness.PendingToolCall,
    base_idx: usize,
    total_calls: u32,
) Allocator.Error![]u8 {
    var est: usize = 2 +| (batch.len *| 96);
    for (batch) |c| {
        est = est +| c.call_id.len +| c.name.len +| c.command.len +| c.arguments.len;
    }
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, est);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeByte('[') catch return error.OutOfMemory;
    for (batch, 0..) |c, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        writeToolCallPayload(
            w,
            false,
            c.call_id,
            @intCast(base_idx + i + 1),
            total_calls,
            c.name,
            c.is_builtin_bash,
            c.command,
            c.description,
            c.timeout_s,
            c.arguments,
        ) catch return error.OutOfMemory;
    }
    w.writeByte(']') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

pub export fn hz_begin_tool_batch(
    sess_ptr: ?*anyopaque,
    max_count: u32,
    out_ptr: ?[*]u8,
    out_cap: usize,
) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));

    if (h.pending_batch_json) |cached| {
        std.debug.assert(cached.len <= @as(usize, std.math.maxInt(i32)));
        if (cached.len > @as(usize, std.math.maxInt(i32))) {
            h.allocator.free(cached);
            h.pending_batch_json = null;
            return -3;
        }
        if (out_ptr == null or out_cap < cached.len) {
            return -@as(i32, @intCast(cached.len));
        }
        @memcpy(out_ptr.?[0..cached.len], cached);
        const written: i32 = @intCast(cached.len);
        h.allocator.free(cached);
        h.pending_batch_json = null;
        return written;
    }

    if (max_count == 0) return 0;
    const avail = h.session.peekExecutableToolCount(max_count);
    if (avail == 0) return 0;

    const base_idx = h.session.next_call_idx;
    const total_calls: u32 = @intCast(h.session.pending_calls.items.len);
    const batch = h.session.beginParallelToolBatch(avail, h.now_ms) catch return -2;
    if (batch.len == 0) return 0;

    h.clearPendingStep();

    const encoded = encodeToolBatchJson(h.allocator, batch, base_idx, total_calls) catch return -3;
    if (encoded.len > @as(usize, std.math.maxInt(i32))) {
        h.allocator.free(encoded);
        return -3;
    }
    if (out_ptr == null or out_cap < encoded.len) {
        h.pending_batch_json = encoded;
        return -@as(i32, @intCast(encoded.len));
    }
    @memcpy(out_ptr.?[0..encoded.len], encoded);
    const written: i32 = @intCast(encoded.len);
    h.allocator.free(encoded);
    return written;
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
    h.clearPendingBatch();
    const cid = if (call_id_ptr) |p| p[0..call_id_len] else "";
    const out = if (output_ptr) |p| p[0..output_len] else "";
    h.session.feedToolResult(cid, out, exit_code, timed_out != 0, 0.0, null, h.now_ms) catch return -2;
    return 0;
}

pub export fn hz_feed_tool_output(
    sess_ptr: ?*anyopaque,
    call_id_ptr: ?[*]const u8,
    call_id_len: usize,
    output_ptr: ?[*]const u8,
    output_len: usize,
    is_error: bool,
    now_ms: i64,
) i32 {
    const ptr = sess_ptr orelse return -1;
    if (call_id_ptr == null and call_id_len > 0) return -1;
    if (output_ptr == null and output_len > 0) return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));
    h.clearPendingStep();
    h.clearPendingBatch();
    const cid = if (call_id_ptr) |p| p[0..call_id_len] else "";
    const out = if (output_ptr) |p| p[0..output_len] else "";
    h.session.feedToolOutput(cid, out, is_error, null, now_ms) catch return -2;
    return 0;
}

fn writeEventsJson(w: *std.Io.Writer, pending: []const harness.HarnessEvent) std.Io.Writer.Error!void {
    try w.writeByte('[');
    for (pending, 0..) |ev, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"kind\":");
        try json_util.writeJsonString(w, @tagName(ev.kind));
        try writeIntField(w, "turn", clampI64(ev.turn));
        if (ev.text.len > 0) try writeStrField(w, "text", ev.text);
        if (ev.tool_name.len > 0) try writeStrField(w, "tool_name", ev.tool_name);
        if (ev.tool_args_json.len > 0) try writeStrField(w, "tool_args_json", ev.tool_args_json);
        if (ev.tool_call_id.len > 0) try writeStrField(w, "call_id", ev.tool_call_id);
        if (ev.tool_index > 0) try writeIntField(w, "tool_index", ev.tool_index);
        if (ev.wait_ms > 0) try writeIntField(w, "wait_ms", clampI64(ev.wait_ms));
        if (ev.attempt > 0) try writeIntField(w, "attempt", ev.attempt);
        if (ev.max_retries) |mr| try writeIntField(w, "max_retries", mr);
        if (ev.status_code) |sc| try writeIntField(w, "status_code", sc);
        if (ev.layer) |l| try writeStrField(w, "layer", l.toString());
        if (ev.items_before > 0 or ev.items_after > 0) {
            try writeIntField(w, "items_before", clampI64(@intCast(ev.items_before)));
            try writeIntField(w, "items_after", clampI64(@intCast(ev.items_after)));
        }
        if (ev.tokens_before) |tb| try writeIntField(w, "tokens_before", clampI64(tb));
        if (ev.tokens_after_est) |ta| try writeIntField(w, "tokens_after_est", clampI64(ta));
        if (ev.steered or ev.kind == .delivered) try writeBoolField(w, "steered", ev.steered);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn encodeEventsJson(allocator: Allocator, pending: []const harness.HarnessEvent) Allocator.Error![]u8 {
    var est: usize = 2 +| (pending.len *| 48);
    for (pending) |ev| {
        est = est +| ev.text.len +| ev.tool_args_json.len;
    }
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, est);
    errdefer out.deinit();
    writeEventsJson(&out.writer, pending) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

pub export fn hz_drain_events(sess_ptr: ?*anyopaque, out_ptr: ?[*]u8, out_cap: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));

    if (h.pending_events_json) |cached| {
        std.debug.assert(cached.len <= @as(usize, std.math.maxInt(i32)));
        if (cached.len > @as(usize, std.math.maxInt(i32))) return -3;
        if (out_ptr == null or out_cap < cached.len) {
            return -@as(i32, @intCast(cached.len));
        }
        @memcpy(out_ptr.?[0..cached.len], cached);
        const written: i32 = @intCast(cached.len);
        h.allocator.free(cached);
        h.pending_events_json = null;
        return written;
    }

    const pending = h.session.pending_events.items;
    if (pending.len == 0) return 0;

    const encoded = encodeEventsJson(h.allocator, pending) catch return -3;
    if (encoded.len > @as(usize, std.math.maxInt(i32))) {
        h.allocator.free(encoded);
        return -3;
    }
    if (out_ptr == null or out_cap < encoded.len) {
        h.pending_events_json = encoded;
        h.session.clearEvents();
        return -@as(i32, @intCast(encoded.len));
    }
    @memcpy(out_ptr.?[0..encoded.len], encoded);
    const written: i32 = @intCast(encoded.len);
    h.allocator.free(encoded);
    h.session.clearEvents();
    return written;
}

pub export fn hz_drain_journal(sess_ptr: ?*anyopaque, out_ptr: ?[*]u8, out_cap: usize) i32 {
    const ptr = sess_ptr orelse return -1;
    const h: *Handle = @ptrCast(@alignCast(ptr));

    if (h.pending_journal_json) |cached| {
        std.debug.assert(cached.len <= @as(usize, std.math.maxInt(i32)));
        if (cached.len > @as(usize, std.math.maxInt(i32))) return -3;
        if (out_ptr == null or out_cap < cached.len) {
            return -@as(i32, @intCast(cached.len));
        }
        @memcpy(out_ptr.?[0..cached.len], cached);
        const written: i32 = @intCast(cached.len);
        h.allocator.free(cached);
        h.pending_journal_json = null;
        return written;
    }

    const lines = h.session.pending_journal.items;
    if (lines.len == 0) return 0;

    var total: usize = 0;
    for (lines) |l| {
        const add = std.mem.trimEnd(u8, l, "\r\n").len + 1;
        if (add > @as(usize, std.math.maxInt(i32)) -| total) return -3;
        total += add;
    }
    if (total > @as(usize, std.math.maxInt(i32))) return -3;

    if (out_ptr != null and out_cap >= total) {
        var pos: usize = 0;
        for (lines) |l| {
            const clean = std.mem.trimEnd(u8, l, "\r\n");
            @memcpy(out_ptr.?[pos .. pos + clean.len], clean);
            pos += clean.len;
            out_ptr.?[pos] = '\n';
            pos += 1;
        }
        h.session.clearJournal();
        return @intCast(total);
    }

    const joined = h.allocator.alloc(u8, total) catch return -3;
    var pos: usize = 0;
    for (lines) |l| {
        const clean = std.mem.trimEnd(u8, l, "\r\n");
        @memcpy(joined[pos .. pos + clean.len], clean);
        pos += clean.len;
        joined[pos] = '\n';
        pos += 1;
    }
    h.pending_journal_json = joined;
    h.session.clearJournal();
    return -@as(i32, @intCast(total));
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
    std.debug.assert(src.len <= @as(usize, std.math.maxInt(i32)));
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
    try std.testing.expectEqualStrings("0.0.1", core.version);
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
    try std.testing.expectEqual(@as(i32, -1), hz_drain_events(null, null, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_drain_journal(null, null, 0));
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

    // 1b. Malformed WS server JSON routes cleanly through stream retry (returns 0 -> sleep action)
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","api_base":"http://127.0.0.1:9999/v1","stream":true,"ws_mode":"on","retry_delay_base_ms":1}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "ws bad".ptr, 6));

        var buf: [32768]u8 = undefined;
        var saw_retry_sleep = false;
        for (0..15) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_ws_event(s, "{bad".ptr, 4));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"sleep\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, slice, "could not be read") != null);
                saw_retry_sleep = true;
                break;
            }
        }
        try std.testing.expect(saw_retry_sleep);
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

test "C ABI config JSON parses raw_output, ephemeral, log_dir, max_turns_explicit, and compaction modes" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    // 1. ephemeral + raw_output + max_turns_explicit + compaction mode mask_only
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"ephemeral":true,"raw_output":true,"log_dir":"/tmp/abi_log","max_turns":1000,"max_turns_explicit":true,"compaction":{"mode":"mask_only","mask_min_chars":512}}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);

        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "run color".ptr, 9));

        var buf: [32768]u8 = undefined;
        var req_n: usize = 0;
        var saw_ephemeral_prompt = false;
        var saw_raw_ansi = false;
        var saw_explicit_turn_cap = false;
        var finished = false;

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
                req_n += 1;
                const body = json_util.getString(parsed.value, "body").?;
                if (req_n == 1) {
                    // Ephemeral prompt omits transcript.json editing instructions
                    try std.testing.expect(std.mem.indexOf(u8, body, "transcript.json") == null);
                    try std.testing.expect(std.mem.indexOf(u8, body, "hz attach <path>") != null);
                    saw_ephemeral_prompt = true;
                    const resp1 =
                        \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                        \\ {"type":"function_call","id":"fc1","call_id":"call_raw_1","name":"bash","arguments":"{\"command\":\"color\"}"}
                        \\],"usage":{"input_tokens":100,"output_tokens":10}}
                    ;
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp1.ptr, resp1.len));
                } else {
                    if (std.mem.indexOf(u8, body, "\\u001b[31mred\\u001b[0m") != null) {
                        saw_raw_ansi = true;
                    }
                    if (std.mem.indexOf(u8, body, "[harness] turn 1/1000") != null) {
                        saw_explicit_turn_cap = true;
                    }
                    const resp2 =
                        \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                        \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"abi new cfg ok"}]}
                        \\],"usage":{"input_tokens":150,"output_tokens":8}}
                    ;
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp2.ptr, resp2.len));
                }
            } else if (std.mem.eql(u8, act, "tool_exec")) {
                const cid = json_util.getString(parsed.value, "call_id").?;
                const out = "\x1b[31mred\x1b[0m\n";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_tool_result(s, cid.ptr, cid.len, out.ptr, out.len, 0, 0));
            } else if (std.mem.eql(u8, act, "done")) {
                finished = true;
                break;
            }
        }
        try std.testing.expect(saw_ephemeral_prompt);
        try std.testing.expect(saw_raw_ansi);
        try std.testing.expect(saw_explicit_turn_cap);
        try std.testing.expect(finished);
    }

    // 2. compaction mode "off" disables force=0 trigger
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6-astra","stream":false,"compaction":{"mode":"off"}}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_trigger_compaction(s, 0));
    }

    // 3. Non-positive max_cost_usd (0 and negative) are rejected so session proceeds to http_request
    for ([_][]const u8{
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"stream\":false,\"max_cost_usd\":0}",
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"stream\":false,\"max_cost_usd\":-2.5}",
    }) |cfg| {
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "hi".ptr, 2));
        var buf: [16384]u8 = undefined;
        var saw_http = false;
        for (0..10) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                saw_http = true;
                break;
            }
        }
        try std.testing.expect(saw_http);
    }

    // 4. Unified config JSON pricing (USD per 1M tokens) flows into cost_usd accounting
    {
        const cfg =
            \\{"provider":"openai-responses","model":"custom-local-model","stream":false,"pricing":{"input":10.0,"cached_input":2.0,"output":20.0}}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "hi".ptr, 2));

        var buf: [16384]u8 = undefined;
        var finished = false;
        for (0..15) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                const resp = "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"custom-local-model\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":1000000,\"output_tokens\":500000}}";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp.ptr, resp.len));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
                finished = true;
                break;
            }
        }
        try std.testing.expect(finished);
        const mn = hz_get_meta(s, &buf, buf.len);
        try std.testing.expect(mn > 0);
        var mp = try json_util.parse(gpa, buf[0..@intCast(mn)]);
        defer mp.deinit();
        // 1M * $10/M + 0.5M * $20/M = $20.0
        try std.testing.expectApproxEqAbs(@as(f64, 20.0), json_util.getFloat(mp.value, "cost_usd").?, 1e-6);
    }
}

test "C ABI hz_drain_events, hz_drain_journal probe-and-cache semantics, and trace cleanup" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    // 1. Streaming SSE chunk produces immediate stream_text_delta via hz_drain_events,
    //    journal entries drain as NDJSON via hz_drain_journal, and trace blobs never accumulate across hz_step.
    {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6.2-sol","stream":true,"ws_mode":"off","now_ms":1000}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);

        try std.testing.expectEqual(@as(i32, 0), hz_drain_events(s, null, 0));
        try std.testing.expectEqual(@as(i32, 0), hz_drain_journal(s, null, 0));

        const task = "stream hello";
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, task.ptr, task.len));

        var buf: [32768]u8 = undefined;
        var saw_delta = false;
        var saw_journal = false;
        var finished = false;

        for (0..25) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            // Verify hz_step cleared pending calltrace blobs & requests
            const h: *Handle = @ptrCast(@alignCast(s));
            try std.testing.expectEqual(@as(usize, 0), h.session.trace.pending_blobs.items.len);
            try std.testing.expectEqual(@as(usize, 0), h.session.trace.pending_requests.items.len);

            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                // Drain model_call event first so only SSE delta events remain
                const pre_ev = hz_drain_events(s, &buf, buf.len);
                try std.testing.expect(pre_ev > 0);
                try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(pre_ev)], "\"kind\":\"model_call\"") != null);
                try std.testing.expectEqual(@as(i32, 0), hz_drain_events(s, &buf, buf.len));

                // Feed incremental SSE text delta chunk -> immediately visible in hz_drain_events
                const sse_chunk =
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hel\"}\n\n" ++
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"lo!\"}\n\n";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_sse_chunk(s, sse_chunk.ptr, sse_chunk.len));

                // Probe with (NULL, 0) and undersized buffer -> exact same -required_len without losing events
                const ev_probe = hz_drain_events(s, null, 0);
                try std.testing.expect(ev_probe < 0);
                var tiny: [4]u8 = undefined;
                try std.testing.expectEqual(ev_probe, hz_drain_events(s, &tiny, tiny.len));

                const ev_need: usize = @intCast(-ev_probe);
                const ev_buf = try gpa.alloc(u8, ev_need);
                defer gpa.free(ev_buf);
                try std.testing.expectEqual(@as(i32, @intCast(ev_need)), hz_drain_events(s, ev_buf.ptr, ev_buf.len));
                // Subsequent call returns 0
                try std.testing.expectEqual(@as(i32, 0), hz_drain_events(s, &buf, buf.len));

                var ev_parsed = try json_util.parse(gpa, ev_buf);
                defer ev_parsed.deinit();
                try std.testing.expect(ev_parsed.value == .array);
                try std.testing.expectEqual(@as(usize, 2), ev_parsed.value.array.items.len);
                const ev0 = ev_parsed.value.array.items[0];
                const ev1 = ev_parsed.value.array.items[1];
                try std.testing.expectEqualStrings("stream_text_delta", json_util.getString(ev0, "kind").?);
                try std.testing.expectEqualStrings("Hel", json_util.getString(ev0, "text").?);
                try std.testing.expectEqual(@as(i64, 1), json_util.getInt(ev0, "turn").?);
                // Compactness: unused optional fields omitted
                try std.testing.expect(!ev0.object.contains("call_id"));
                try std.testing.expect(!ev0.object.contains("tool_name"));
                try std.testing.expectEqualStrings("stream_text_delta", json_util.getString(ev1, "kind").?);
                try std.testing.expectEqualStrings("lo!", json_util.getString(ev1, "text").?);
                saw_delta = true;

                // Complete SSE stream
                const sse_done =
                    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello!\"}]}}\n\n" ++
                    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6.2-sol\",\"output\":[],\"usage\":{\"input_tokens\":30,\"output_tokens\":4}}}\n\n";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_sse_chunk(s, sse_done.ptr, sse_done.len));
                try std.testing.expectEqual(@as(i32, 0), hz_feed_sse_eof(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
                finished = true;
                break;
            }
        }
        try std.testing.expect(saw_delta);
        try std.testing.expect(finished);

        // Drain accumulated NDJSON journal entries with size probe -> undersized probe -> exact read -> 0
        const j_probe = hz_drain_journal(s, null, 0);
        try std.testing.expect(j_probe < 0);
        var j_tiny: [4]u8 = undefined;
        try std.testing.expectEqual(j_probe, hz_drain_journal(s, &j_tiny, j_tiny.len));

        const j_need: usize = @intCast(-j_probe);
        const j_buf = try gpa.alloc(u8, j_need);
        defer gpa.free(j_buf);
        try std.testing.expectEqual(@as(i32, @intCast(j_need)), hz_drain_journal(s, j_buf.ptr, j_buf.len));
        try std.testing.expectEqual(@as(i32, 0), hz_drain_journal(s, &buf, buf.len));

        // Verify valid NDJSON with trailing newline and expected entry kinds
        try std.testing.expect(j_buf[j_buf.len - 1] == '\n');
        var line_count: usize = 0;
        var saw_user = false;
        var saw_model = false;
        var saw_finish = false;
        var it = std.mem.splitScalar(u8, j_buf[0 .. j_buf.len - 1], '\n');
        while (it.next()) |line| {
            try std.testing.expect(line.len > 0);
            var lp = try json_util.parse(gpa, line);
            defer lp.deinit();
            const k = json_util.getString(lp.value, "kind").?;
            if (std.mem.eql(u8, k, "user")) saw_user = true;
            if (std.mem.eql(u8, k, "model_call")) saw_model = true;
            if (std.mem.eql(u8, k, "finish")) saw_finish = true;
            line_count += 1;
        }
        try std.testing.expect(line_count >= 3);
        try std.testing.expect(saw_user and saw_model and saw_finish);
        saw_journal = true;
        try std.testing.expect(saw_journal);
    }

    // 2. Unread cached pending_events_json & pending_journal_json are freed cleanly on hz_destroy (zero leaks)
    {
        const cfg = "{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\",\"stream\":false}";
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "leak test".ptr, 9));

        var buf: [16384]u8 = undefined;
        for (0..10) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                break;
            }
        }
        // Populate both pending caches via size probes, then destroy without reading
        try std.testing.expect(hz_drain_events(s, null, 0) < 0);
        try std.testing.expect(hz_drain_journal(s, null, 0) < 0);
    }
}

test "C ABI P0/P1 fixes: hz_mark_saved prevents duplication & enables rollback, hz_feed_ws_handshake_error, hz_feed_auth_error_ex, pending_ws_frames clear, config validation, and FailingAllocator OOM atomicity" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    // 1. Config validation rejects unknown provider and invalid compaction
    {
        const bad_prov = "{\"provider\":\"not_a_provider\"}";
        try std.testing.expect(hz_create(bad_prov.ptr, bad_prov.len) == null);
        const bad_comp = "{\"provider\":\"openai-responses\",\"compaction\":{\"mode\":\"typo\"}}";
        try std.testing.expect(hz_create(bad_comp.ptr, bad_comp.len) == null);
    }

    // 2. hz_mark_saved prevents 2^N duplication on persist + feed_transcript_disk and enables 400 rollback
    {
        try std.testing.expectEqual(@as(i32, -1), hz_mark_saved(null, null, 0, true));
        const cfg = "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"stream\":false,\"ws_mode\":\"off\"}";
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, -1), hz_mark_saved(s, null, 4, true));
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "persist test".ptr, 12));

        var buf: [32768]u8 = undefined;
        var disk: ?[]u8 = null;
        defer if (disk) |d| gpa.free(d);
        var injected_bad = false;
        var calls: usize = 0;
        var finished = false;

        for (0..30) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"persist\"") != null) {
                const save_good = std.mem.indexOf(u8, slice, "\"save_last_good\":true") != null;
                const tr_probe = hz_get_transcript(s, null, 0);
                try std.testing.expect(tr_probe < 0);
                const tr_buf = try gpa.alloc(u8, @intCast(-tr_probe));
                try std.testing.expectEqual(-tr_probe, hz_get_transcript(s, tr_buf.ptr, tr_buf.len));
                try std.testing.expectEqual(@as(i32, 0), hz_mark_saved(s, tr_buf.ptr, tr_buf.len, save_good));
                if (disk) |old| gpa.free(old);
                disk = tr_buf;
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                if (disk != null and !injected_bad and std.mem.indexOf(u8, slice, "\"when\":\"before the call\"") != null) {
                    // First verify feeding identical saved disk bytes does NOT duplicate items!
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_disk(s, disk.?.ptr, disk.?.len));
                    const tr_len_after = hz_get_transcript(s, null, 0);
                    try std.testing.expectEqual(-@as(i32, @intCast(disk.?.len)), tr_len_after);
                } else if (disk) |d| {
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_disk(s, d.ptr, d.len));
                } else {
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_disk(s, null, 0));
                }
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                calls += 1;
                if (calls == 1 and !injected_bad) {
                    injected_bad = true;
                    const ok_resp = "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done ok\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":3}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, ok_resp.ptr, ok_resp.len));
                }
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"done\"") != null) {
                finished = true;
                break;
            }
        }
        try std.testing.expect(finished);
        // Verify last_good_json was populated by hz_mark_saved
        const h: *Handle = @ptrCast(@alignCast(s));
        try std.testing.expect(h.session.transcript.last_good_json != null);
    }

    // 3. hz_feed_ws_handshake_error falls back to HTTP and clears stale pending_ws_frames
    {
        try std.testing.expectEqual(@as(i32, -1), hz_feed_ws_handshake_error(null, 403, null, 0, 1000));
        const cfg = "{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\",\"stream\":true,\"ws_mode\":\"on\"}";
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "ws hs".ptr, 5));

        var buf: [32768]u8 = undefined;
        var saw_ws = false;
        var saw_http_fallback = false;
        for (0..16) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                if (!saw_ws) {
                    try std.testing.expect(std.mem.indexOf(u8, slice, "\"use_ws\":true") != null);
                    saw_ws = true;
                    // Queue a live WS frame then fail handshake/network -> stale frame MUST be cleared!
                    const ev = "{\"type\":\"response.created\",\"response\":{\"id\":\"r_old\",\"status\":\"in_progress\"}}";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_ws_event(s, ev.ptr, ev.len));
                    try std.testing.expectEqual(@as(i32, 0), hz_steer(s, "stale-frame".ptr, 11));
                    try std.testing.expect(hz_take_ws_frame(s, null, 0) < 0);

                    const body = "upgrade refused";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_ws_handshake_error(s, 426, body.ptr, body.len, 1200));
                    try std.testing.expectEqual(@as(i32, 0), hz_take_ws_frame(s, null, 0));
                } else {
                    try std.testing.expect(std.mem.indexOf(u8, slice, "\"use_ws\":false") != null);
                    saw_http_fallback = true;
                    break;
                }
            }
        }
        try std.testing.expect(saw_ws and saw_http_fallback);
    }

    // 4. hz_feed_auth_error_ex(..., need_login=false, ...) sleeps and re-enters need_auth_refresh
    {
        try std.testing.expectEqual(@as(i32, -1), hz_feed_auth_error_ex(null, null, 0, false, 1000));
        const cfg = "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"stream\":false,\"auth_kind\":\"chatgpt\",\"token\":\"old\",\"retry_delay_base_ms\":1}";
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "auth".ptr, 4));

        var buf: [16384]u8 = undefined;
        var auth_prompts: usize = 0;
        var saw_sleep = false;
        for (0..16) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                const e401 = "{\"error\":{\"message\":\"expired\"}}";
                try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 401, null, 0, e401.ptr, e401.len));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"need_auth_refresh\"") != null) {
                auth_prompts += 1;
                if (auth_prompts == 1) {
                    const msg = "temp timeout";
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_auth_error_ex(s, msg.ptr, msg.len, false, 1200));
                } else {
                    break;
                }
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"sleep\"") != null) {
                saw_sleep = true;
                try std.testing.expectEqual(@as(i32, 0), hz_feed_sleep_done(s));
            }
        }
        try std.testing.expect(saw_sleep);
        try std.testing.expectEqual(@as(usize, 2), auth_prompts);
    }

    // 5. FailingAllocator OOM atomicity for hz_drain_events, hz_drain_journal, and hz_step
    {
        var fa = std.testing.FailingAllocator.init(gpa, .{});
        test_allocator_override = fa.allocator();
        defer test_allocator_override = null;

        const cfg = "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"stream\":false,\"ws_mode\":\"off\"}";
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer {
            fa.fail_index = std.math.maxInt(usize);
            fa.resize_fail_index = std.math.maxInt(usize);
            hz_destroy(s);
        }

        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "oom abi".ptr, 7));

        // Step past submit_check_edit so a `.persist` action AND a journal entry are pending
        var buf: [16384]u8 = undefined;
        const n1 = hz_step(s, &buf, buf.len);
        try std.testing.expect(n1 > 0);
        try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));

        // Force OOM during hz_step on `.persist` (encode/dupe fails -> -3), then verify retry STILL yields `.persist`!
        fa.fail_index = fa.alloc_index;
        try std.testing.expectEqual(@as(i32, -3), hz_step(s, null, 0));
        fa.fail_index = std.math.maxInt(usize);

        const n_persist = hz_step(s, &buf, buf.len);
        try std.testing.expect(n_persist > 0);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n_persist)], "\"action\":\"persist\"") != null);

        // Force OOM during hz_drain_journal (probe alloc fails -> -3), then verify journal is NOT lost!
        fa.fail_index = fa.alloc_index;
        try std.testing.expectEqual(@as(i32, -3), hz_drain_journal(s, null, 0));
        fa.fail_index = std.math.maxInt(usize);

        const j_len = hz_drain_journal(s, &buf, buf.len);
        try std.testing.expect(j_len > 0);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(j_len)], "\"kind\":\"user\"") != null);

        // Advance to model_call so an event is queued, then force OOM during hz_drain_events -> events NOT lost!
        const n_chk = hz_step(s, &buf, buf.len);
        try std.testing.expect(n_chk > 0);
        try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
        const n_http = hz_step(s, &buf, buf.len);
        try std.testing.expect(n_http > 0);

        fa.fail_index = fa.alloc_index;
        try std.testing.expectEqual(@as(i32, -3), hz_drain_events(s, null, 0));
        fa.fail_index = std.math.maxInt(usize);

        const ev_len = hz_drain_events(s, &buf, buf.len);
        try std.testing.expect(ev_len > 0);
        try std.testing.expect(std.mem.indexOf(u8, buf[0..@intCast(ev_len)], "\"kind\":\"model_call\"") != null);
    }
}

test "C ABI Phase 4 custom tools: hz_begin_tool_batch, hz_feed_tool_output, zero-tool mode, and invalid tools rejection" {
    const gpa = std.testing.allocator;

    // 1. Null / invalid argument checks for new exports
    try std.testing.expectEqual(@as(i32, -1), hz_feed_tool_output(null, null, 0, null, 0, false, 0));
    try std.testing.expectEqual(@as(i32, -1), hz_begin_tool_batch(null, 4, null, 0));

    // Invalid tool config fails closed in hz_create
    const bad_tools_cfg = "{\"tools\":[{\"name\":\"bad.dot\"}]}";
    try std.testing.expect(hz_create(bad_tools_cfg.ptr, bad_tools_cfg.len) == null);

    // 2. Custom non-bash tools on Anthropic: system_prompt, hz_begin_tool_batch (probe + clearPendingStep + read),
    //    hz_feed_tool_output (is_error=false/true + mismatch -> -2), coalesced tool_result, bash_calls==0
    if (comptime build_options.enable_anthropic) {
        const cfg =
            \\{"provider":"anthropic","model":"claude-opus-5-5","stream":false,"now_ms":1000,
            \\ "system_prompt":"Weather & DB assistant.",
            \\ "tools":[
            \\   {"name":"get_weather","description":"Weather","parameters":{"type":"object","properties":{"city":{"type":"string"}}}},
            \\   {"name":"lookup_db","description":"DB","parameters":{"type":"object","properties":{"id":{"type":"integer"}}}}
            \\ ]}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);

        // Bounds checks on live handle
        try std.testing.expectEqual(@as(i32, -1), hz_feed_tool_output(s, null, 3, null, 0, false, 1000));
        try std.testing.expectEqual(@as(i32, -1), hz_feed_tool_output(s, null, 0, null, 3, false, 1000));
        try std.testing.expectEqual(@as(i32, 0), hz_begin_tool_batch(s, 4, null, 0));

        const task = "weather + db";
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, task.ptr, task.len));

        var buf: [16384]u8 = undefined;
        var http_n: usize = 0;
        var saw_batch = false;
        var finished = false;
        for (0..32) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            var parsed = try json_util.parse(gpa, slice);
            defer parsed.deinit();
            const act = json_util.getString(parsed.value, "action").?;

            if (std.mem.eql(u8, act, "check_transcript_edit")) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.eql(u8, act, "http_request")) {
                http_n += 1;
                const body = json_util.getString(parsed.value, "body").?;
                if (http_n == 1) {
                    try std.testing.expect(std.mem.indexOf(u8, body, "Weather & DB assistant.") != null);
                    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"get_weather\"") != null);
                    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"lookup_db\"") != null);
                    const resp1 =
                        \\{"id":"m1","type":"message","role":"assistant","model":"claude-opus-5-5","stop_reason":"tool_use",
                        \\"content":[
                        \\ {"type":"tool_use","id":"tu_a1","name":"get_weather","input":{"city":"Oslo"}},
                        \\ {"type":"tool_use","id":"tu_a2","name":"lookup_db","input":{"id":99}}
                        \\],"usage":{"input_tokens":50,"output_tokens":20}}
                    ;
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp1.ptr, resp1.len));
                } else {
                    // Verify coalesced user tool_result + is_error:true on second call
                    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_use_id\":\"tu_a1\"") != null);
                    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_use_id\":\"tu_a2\"") != null);
                    try std.testing.expect(std.mem.indexOf(u8, body, "\"is_error\":true") != null);
                    const resp2 =
                        \\{"id":"m2","type":"message","role":"assistant","model":"claude-opus-5-5","stop_reason":"end_turn",
                        \\"content":[{"type":"text","text":"Oslo 5C; id 99 error."}],
                        \\"usage":{"input_tokens":90,"output_tokens":10}}
                    ;
                    try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp2.ptr, resp2.len));
                }
            } else if (std.mem.eql(u8, act, "tool_exec")) {
                // Custom tool_exec must set is_builtin_bash=false, tool_count=2, omit command/timeout_s
                try std.testing.expectEqual(@as(?bool, false), json_util.getBool(parsed.value, "is_builtin_bash"));
                try std.testing.expectEqual(@as(?i64, 2), json_util.getInt(parsed.value, "tool_count"));
                try std.testing.expect(parsed.value.object.get("command") == null);
                try std.testing.expect(parsed.value.object.get("timeout_s") == null);

                // Size probe + undersized retry + exact read of hz_begin_tool_batch
                const probe = hz_begin_tool_batch(s, 8, null, 0);
                try std.testing.expect(probe < 0);
                var tiny: [4]u8 = undefined;
                try std.testing.expectEqual(probe, hz_begin_tool_batch(s, 8, &tiny, tiny.len));
                const need: usize = @intCast(-probe);
                const batch_buf = try gpa.alloc(u8, need);
                defer gpa.free(batch_buf);
                try std.testing.expectEqual(@as(i32, @intCast(need)), hz_begin_tool_batch(s, 8, batch_buf.ptr, batch_buf.len));

                var batch_parsed = try json_util.parse(gpa, batch_buf);
                defer batch_parsed.deinit();
                try std.testing.expectEqual(@as(usize, 2), batch_parsed.value.array.items.len);
                try std.testing.expectEqualStrings("get_weather", json_util.getString(batch_parsed.value.array.items[0], "name").?);
                try std.testing.expectEqualStrings("lookup_db", json_util.getString(batch_parsed.value.array.items[1], "name").?);
                saw_batch = true;

                // Out-of-order call_id returns -2
                try std.testing.expectEqual(@as(i32, -2), hz_feed_tool_output(s, "tu_a2".ptr, 5, "err".ptr, 3, true, 1200));
                try std.testing.expectEqual(@as(i32, 0), hz_feed_tool_output(s, "tu_a1".ptr, 5, "5C cloudy".ptr, 9, false, 1210));
                try std.testing.expectEqual(@as(i32, 0), hz_feed_tool_output(s, "tu_a2".ptr, 5, "db timeout".ptr, 10, true, 1220));
            } else if (std.mem.eql(u8, act, "done")) {
                try std.testing.expectEqualStrings("Oslo 5C; id 99 error.", json_util.getString(parsed.value, "summary").?);
                finished = true;
                break;
            }
        }
        try std.testing.expect(saw_batch);
        try std.testing.expect(finished);

        const meta_len = hz_get_meta(s, &buf, buf.len);
        try std.testing.expect(meta_len > 0);
        const meta_slice = buf[0..@intCast(meta_len)];
        try std.testing.expect(std.mem.indexOf(u8, meta_slice, "\"bash_calls\": 0") != null);
        try std.testing.expect(std.mem.indexOf(u8, meta_slice, "\"tool_calls\": 2") != null);
    }

    // 3. Pending batch cache cleared cleanly on hz_cancel / hz_stop_with / hz_destroy & clearPendingStep in hz_begin_tool_batch
    if (comptime build_options.enable_responses) {
        const cfg =
            \\{"provider":"openai-responses","model":"gpt-6.2-sol","stream":false,"ws_mode":"off",
            \\ "tools":[{"name":"alpha"},{"name":"beta"}]}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "go".ptr, 2));

        var buf: [16384]u8 = undefined;
        for (0..12) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                const resp =
                    \\{"id":"r1","status":"completed","model":"gpt-6.2-sol","output":[
                    \\ {"type":"function_call","id":"fc1","call_id":"c1","name":"alpha","arguments":"{}"},
                    \\ {"type":"function_call","id":"fc2","call_id":"c2","name":"beta","arguments":"{}"}
                    \\],"usage":{"input_tokens":10,"output_tokens":5}}
                ;
                try std.testing.expectEqual(@as(i32, 0), hz_feed_http_response(s, 200, null, 0, resp.ptr, resp.len));
                break;
            }
        }
        // Probe hz_step(NULL, 0) so pending_step_json is populated, then call hz_begin_tool_batch -> MUST clear pending_step_json!
        try std.testing.expect(hz_step(s, null, 0) < 0);
        try std.testing.expect(hz_begin_tool_batch(s, 4, null, 0) < 0);
        // Cancel clears pending_batch_json cleanly (zero leaks on hz_destroy)
        hz_cancel(s);
    }

    // 4. Zero-tool mode via C ABI (`"tools":[]`, `"parallel_tool_calls":false`) on Anthropic omits tools & tool_choice
    if (comptime build_options.enable_anthropic) {
        const cfg =
            \\{"provider":"anthropic","model":"claude-opus-5-5","stream":false,"parallel_tool_calls":false,"tools":[]}
        ;
        const s = hz_create(cfg.ptr, cfg.len).?;
        defer hz_destroy(s);
        try std.testing.expectEqual(@as(i32, 0), hz_submit(s, "plain reply".ptr, 11));

        var buf: [16384]u8 = undefined;
        var saw_http = false;
        for (0..12) |_| {
            const n = hz_step(s, &buf, buf.len);
            try std.testing.expect(n > 0);
            const slice = buf[0..@intCast(n)];
            if (std.mem.indexOf(u8, slice, "\"action\":\"check_transcript_edit\"") != null) {
                try std.testing.expectEqual(@as(i32, 0), hz_feed_transcript_unchanged(s));
            } else if (std.mem.indexOf(u8, slice, "\"action\":\"http_request\"") != null) {
                var parsed = try json_util.parse(gpa, slice);
                defer parsed.deinit();
                const body = json_util.getString(parsed.value, "body").?;
                var body_doc = try json_util.parse(gpa, body);
                defer body_doc.deinit();
                try std.testing.expect(body_doc.value.object.get("tools") == null);
                try std.testing.expect(body_doc.value.object.get("tool_choice") == null);
                saw_http = true;
                break;
            }
        }
        try std.testing.expect(saw_http);
    }
}
