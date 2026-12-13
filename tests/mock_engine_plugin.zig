const std = @import("std");
const builtin = @import("builtin");

/// Test-only mock C-ABI local inference engine plugin matching `src/native/engine_plugin.zig`.
/// Built exclusively via `zig build mock-plugin` into `zig-out/test-plugins/` and NEVER
/// linked into `hz`, `libhandz`, or `handz.wasm`.
const allocator = std.heap.page_allocator;

pub const TokenCallback = *const fn (
    user_data: ?*anyopaque,
    text_ptr: ?[*]const u8,
    text_len: usize,
    is_reasoning: u8,
) callconv(.c) c_int;

pub const WireItem = extern struct {
    json_ptr: [*]const u8,
    json_len: usize,
    sha256: [32]u8,
};

pub const GenerateParams = extern struct {
    request_id: u64,
    session_id_ptr: [*]const u8,
    session_id_len: usize,
    prompt_ptr: [*]const u8,
    prompt_len: usize,
    prompt_sha256: [32]u8,
    items_ptr: ?[*]const WireItem,
    item_count: usize,
    stable_prefix_count: usize,
    tools_json_ptr: [*]const u8,
    tools_json_len: usize,
    max_tokens: u32,
    temperature: f32,
    on_token: ?TokenCallback,
    user_data: ?*anyopaque,
};

pub const GenerateResult = extern struct {
    status: c_int,
    prompt_tokens: u64,
    cached_tokens: u64,
    output_tokens: u64,
    response_json_ptr: ?[*]const u8,
    response_json_len: usize,
};

const MAX_SLOTS: usize = 64;
const CANCEL_RING_LEN: usize = 64;
const MAX_TRACKED_SESSIONS: usize = 32;

const ActiveSlot = struct {
    request_id: u64 = 0,
    cancelled: std.atomic.Value(bool) = .init(false),
};

const SessionTrack = struct {
    id: [64]u8 = @splat(0),
    id_len: usize = 0,
    item0_sha256: [32]u8 = @splat(0),
    has_item0: bool = false,
};

const EngineState = struct {
    mutex: std.Io.Mutex = .init,
    slots: [MAX_SLOTS]ActiveSlot = @splat(.{}),
    pending_cancels: [CANCEL_RING_LEN]u64 = @splat(0),
    pending_cancel_head: usize = 0,
    sessions: [MAX_TRACKED_SESSIONS]SessionTrack = @splat(.{}),
    session_ring_head: usize = 0,

    call_count: std.atomic.Value(u32) = .init(0),
    active_count: u32 = 0,
    peak_concurrent: std.atomic.Value(u32) = .init(0),
    session_end_count: std.atomic.Value(u32) = .init(0),

    max_concurrent: u32 = 1,
    delay_ms: u32 = 0,
    skip_tool: bool = false,
    use_responses_format: bool = false,
    enter_log: [512]u8 = @splat(0),
    enter_log_len: usize = 0,
    session_end_log: [512]u8 = @splat(0),
    session_end_log_len: usize = 0,
    stats_log: [512]u8 = @splat(0),
    stats_log_len: usize = 0,
};

fn pluginIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sha256Bytes(data: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return digest;
}

fn sleepMs(ms: u32) void {
    if (ms == 0) return;
    const secs: isize = @intCast(ms / 1000);
    const nsecs: isize = @intCast((ms % 1000) * 1_000_000);
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        var req: std.os.linux.timespec = .{ .sec = secs, .nsec = nsecs };
        var rem: std.os.linux.timespec = undefined;
        _ = std.os.linux.nanosleep(&req, &rem);
    } else if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        var req: std.c.timespec = .{ .sec = secs, .nsec = nsecs };
        var rem: std.c.timespec = undefined;
        _ = std.c.nanosleep(&req, &rem);
    }
}

fn appendBytesToPath(path: []const u8, data: []const u8) void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    if (path.len == 0 or data.len == 0) return;
    const fd = std.posix.openat(
        std.posix.AT.FDCWD,
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
        0o644,
    ) catch return;
    defer _ = std.posix.system.close(fd);
    var written: usize = 0;
    while (written < data.len) {
        const rc = std.posix.system.write(fd, data[written..].ptr, data.len - written);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) break;
                written += n;
            },
            .INTR => continue,
            else => break,
        }
    }
}

fn appendLineToPath(path: []const u8, line: []const u8) void {
    if (path.len == 0) return;
    var stack_buf: [1024]u8 = undefined;
    if (line.len + 1 <= stack_buf.len) {
        @memcpy(stack_buf[0..line.len], line);
        stack_buf[line.len] = '\n';
        appendBytesToPath(path, stack_buf[0 .. line.len + 1]);
        return;
    }
    const heap_buf = allocator.alloc(u8, line.len + 1) catch return;
    defer allocator.free(heap_buf);
    @memcpy(heap_buf[0..line.len], line);
    heap_buf[line.len] = '\n';
    appendBytesToPath(path, heap_buf);
}

fn recordEntry(state: *const EngineState, request_id: u64, session_id: []const u8) void {
    if (state.enter_log_len == 0) return;
    const line = std.fmt.allocPrint(allocator, "{d}:{s}\n", .{ request_id, session_id }) catch return;
    defer allocator.free(line);
    appendBytesToPath(state.enter_log[0..state.enter_log_len], line);
}

fn recordStatsLine(state: *const EngineState, request_id: u64, session_id: []const u8, status: c_int) void {
    if (state.stats_log_len == 0) return;
    var buf: [512]u8 = undefined;
    const peak = state.peak_concurrent.load(.acquire);
    const sid_trunc = session_id[0..@min(session_id.len, 128)];
    const line = std.fmt.bufPrint(
        &buf,
        "{{\"request_id\":{d},\"session_id\":\"{s}\",\"status\":{d},\"peak_concurrent\":{d}}}\n",
        .{ request_id, sid_trunc, status, peak },
    ) catch return;
    appendBytesToPath(state.stats_log[0..state.stats_log_len], line);
}

pub export fn hz_engine_abi_version() callconv(.c) u32 {
    return 2;
}

export fn hz_engine_version() callconv(.c) [*:0]const u8 {
    return "mock-engine-plugin/0.2.0";
}

export fn hz_engine_create(config_ptr: ?[*]const u8, config_len: usize) callconv(.c) ?*anyopaque {
    const state = allocator.create(EngineState) catch return null;
    state.* = .{};

    if (config_ptr) |ptr| {
        if (config_len > 0) {
            const cfg_slice = ptr[0..config_len];
            if (std.json.parseFromSlice(std.json.Value, allocator, cfg_slice, .{})) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("delay_ms")) |dv| {
                        switch (dv) {
                            .integer => |i| if (i > 0) {
                                state.delay_ms = @intCast(@min(i, 60_000));
                            },
                            else => {},
                        }
                    }
                    if (parsed.value.object.get("max_concurrent")) |mv| {
                        switch (mv) {
                            .integer => |i| if (i > 0) {
                                state.max_concurrent = @intCast(@min(i, MAX_SLOTS));
                            },
                            else => {},
                        }
                    }
                    if (parsed.value.object.get("skip_tool")) |sv| {
                        if (sv == .bool) state.skip_tool = sv.bool;
                    }
                    if (parsed.value.object.get("provider")) |pv| {
                        if (pv == .string and std.ascii.eqlIgnoreCase(pv.string, "openai-responses")) {
                            state.use_responses_format = true;
                        }
                    }
                    inline for (.{ "enter_log", "session_end_log", "stats_log" }) |name| {
                        if (parsed.value.object.get(name)) |v| {
                            const path = &@field(state.*, name);
                            if (v == .string and v.string.len <= path.len) {
                                @memcpy(path[0..v.string.len], v.string);
                                @field(state.*, name ++ "_len") = v.string.len;
                            }
                        }
                    }
                }
            } else |_| {
                if (std.mem.indexOf(u8, cfg_slice, "openai-responses") != null) {
                    state.use_responses_format = true;
                }
            }
        }
    }

    return @ptrCast(state);
}

export fn hz_engine_destroy(handle_opt: ?*anyopaque) callconv(.c) void {
    const handle = handle_opt orelse return;
    const state: *EngineState = @ptrCast(@alignCast(handle));
    allocator.destroy(state);
}

export fn hz_engine_max_concurrent(handle_opt: ?*anyopaque) callconv(.c) u32 {
    const handle = handle_opt orelse return 1;
    const state: *EngineState = @ptrCast(@alignCast(handle));
    return state.max_concurrent;
}

export fn hz_engine_session_end(
    handle_opt: ?*anyopaque,
    session_id_ptr: ?[*]const u8,
    session_id_len: usize,
) callconv(.c) void {
    const handle = handle_opt orelse return;
    const state: *EngineState = @ptrCast(@alignCast(handle));
    const ptr = session_id_ptr orelse return;
    if (session_id_len == 0) return;
    const sid = ptr[0..session_id_len];
    _ = state.session_end_count.fetchAdd(1, .seq_cst);
    if (state.session_end_log_len > 0) {
        appendLineToPath(state.session_end_log[0..state.session_end_log_len], sid);
    }
}

export fn hz_engine_cancel(handle_opt: ?*anyopaque, request_id: u64) callconv(.c) void {
    const handle = handle_opt orelse return;
    const state: *EngineState = @ptrCast(@alignCast(handle));
    const io = pluginIo();
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);

    if (request_id == 0) {
        for (&state.slots) |*slot| {
            if (slot.request_id != 0) {
                slot.cancelled.store(true, .seq_cst);
            }
        }
        return;
    }

    var matched = false;
    for (&state.slots) |*slot| {
        if (slot.request_id == request_id) {
            slot.cancelled.store(true, .seq_cst);
            matched = true;
        }
    }
    if (!matched) {
        state.pending_cancels[state.pending_cancel_head % CANCEL_RING_LEN] = request_id;
        state.pending_cancel_head +%= 1;
    }
}

fn verifyAndUpdateSessionTrack(
    state: *EngineState,
    io: std.Io,
    session_id: []const u8,
    has_tool_output: bool,
    stable_prefix_count: usize,
    items: []const WireItem,
) bool {
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);

    var found: ?*SessionTrack = null;
    if (session_id.len <= 64) {
        for (&state.sessions) |*tr| {
            if (tr.id_len == session_id.len and std.mem.eql(u8, tr.id[0..tr.id_len], session_id)) {
                found = tr;
                break;
            }
        }
    }
    if (found) |tr| {
        if (has_tool_output and tr.has_item0) {
            if (stable_prefix_count == 0 or items.len == 0 or
                !std.mem.eql(u8, &items[0].sha256, &tr.item0_sha256))
            {
                return false;
            }
        }
        if (items.len > 0) {
            tr.item0_sha256 = items[0].sha256;
            tr.has_item0 = true;
        } else {
            tr.has_item0 = false;
        }
        return true;
    }

    if (session_id.len <= 64) {
        const idx = state.session_ring_head % MAX_TRACKED_SESSIONS;
        state.session_ring_head +%= 1;
        const tr = &state.sessions[idx];
        @memcpy(tr.id[0..session_id.len], session_id);
        tr.id_len = session_id.len;
        if (items.len > 0) {
            tr.item0_sha256 = items[0].sha256;
            tr.has_item0 = true;
        } else {
            tr.has_item0 = false;
        }
    }
    return true;
}

export fn hz_engine_generate(
    handle_opt: ?*anyopaque,
    params_opt: ?*const GenerateParams,
    out_opt: ?*GenerateResult,
) callconv(.c) c_int {
    const out = out_opt orelse return -1;
    out.* = .{
        .status = -1,
        .prompt_tokens = 0,
        .cached_tokens = 0,
        .output_tokens = 0,
        .response_json_ptr = null,
        .response_json_len = 0,
    };

    const handle = handle_opt orelse return -1;
    const params = params_opt orelse return -1;
    const state: *EngineState = @ptrCast(@alignCast(handle));
    const io = pluginIo();

    if (params.request_id == 0 or params.session_id_len == 0) {
        out.status = -1;
        return -1;
    }
    const session_id = params.session_id_ptr[0..params.session_id_len];

    const slot = register: {
        state.mutex.lockUncancelable(io);
        defer state.mutex.unlock(io);
        for (&state.pending_cancels) |*pending_id| {
            if (pending_id.* == params.request_id) {
                pending_id.* = 0;
                out.status = -2;
                recordStatsLine(state, params.request_id, session_id, -2);
                return -2;
            }
        }
        for (&state.slots) |*sl| {
            if (sl.request_id == 0) {
                sl.request_id = params.request_id;
                sl.cancelled.store(false, .seq_cst);
                state.active_count += 1;
                _ = state.peak_concurrent.fetchMax(state.active_count, .release);
                recordEntry(state, params.request_id, session_id);
                break :register sl;
            }
        }
        return -1;
    };
    defer {
        state.mutex.lockUncancelable(io);
        state.active_count -= 1;
        slot.request_id = 0;
        slot.cancelled.store(false, .seq_cst);
        state.mutex.unlock(io);
    }

    if (state.delay_ms > 0) {
        var remaining: u32 = state.delay_ms;
        while (remaining > 0) {
            if (slot.cancelled.load(.seq_cst)) {
                out.status = -2;
                recordStatsLine(state, params.request_id, session_id, -2);
                return -2;
            }
            const slice: u32 = @min(remaining, 5);
            sleepMs(slice);
            remaining -= slice;
        }
        if (slot.cancelled.load(.seq_cst)) {
            out.status = -2;
            recordStatsLine(state, params.request_id, session_id, -2);
            return -2;
        }
    }

    const prompt_slice: []const u8 = if (params.prompt_len > 0) params.prompt_ptr[0..params.prompt_len] else "";
    if (!std.mem.eql(u8, &params.prompt_sha256, &sha256Bytes(prompt_slice))) {
        out.status = -1;
        return -1;
    }
    if (params.stable_prefix_count > params.item_count) {
        out.status = -1;
        return -1;
    }
    if (params.item_count > 0 and params.items_ptr == null) {
        out.status = -1;
        return -1;
    }

    const items: []const WireItem = if (params.item_count > 0)
        params.items_ptr.?[0..params.item_count]
    else
        &.{};

    var is_responses = state.use_responses_format;
    var has_tool_output = false;
    for (items) |it| {
        const raw = if (it.json_len > 0) it.json_ptr[0..it.json_len] else "";
        if (!std.mem.eql(u8, &it.sha256, &sha256Bytes(raw))) {
            out.status = -1;
            return -1;
        }
        if (std.mem.indexOf(u8, raw, "\"input_text\"") != null or
            std.mem.indexOf(u8, raw, "\"function_call_output\"") != null)
        {
            is_responses = true;
        }
        if (std.mem.indexOf(u8, raw, "PLUGIN_OK") != null or
            std.mem.indexOf(u8, raw, "\"role\":\"tool\"") != null or
            std.mem.indexOf(u8, raw, "\"function_call_output\"") != null)
        {
            has_tool_output = true;
        }
    }

    // Verify per-item prefix stability & SHA-256 continuity on turn 2 of the same session.
    if (!verifyAndUpdateSessionTrack(state, io, session_id, has_tool_output, params.stable_prefix_count, items)) {
        out.status = -1;
        return -1;
    }

    const prev_calls = state.call_count.fetchAdd(1, .seq_cst);
    const is_first_turn = !state.skip_tool and (prev_calls == 0) and !has_tool_output;

    if (is_first_turn) {
        if (params.on_token) |cb| {
            const reasoning = "Checking with bash...";
            if (cb(params.user_data, reasoning.ptr, reasoning.len, 1) != 0) {
                out.status = -2;
                recordStatsLine(state, params.request_id, session_id, -2);
                return -2;
            }
        }

        const resp_json = if (is_responses)
            "{\"id\":\"resp-mock-1\",\"status\":\"completed\",\"model\":\"mock-engine\",\"output\":[{\"type\":\"function_call\",\"id\":\"fc_mock_1\",\"call_id\":\"call_mock_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo PLUGIN_OK\\\"}\"}],\"usage\":{\"input_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":10},\"output_tokens\":20}}"
        else
            "{\"id\":\"chatcmpl-mock-1\",\"object\":\"chat.completion\",\"model\":\"mock-engine\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"Checking with bash...\",\"tool_calls\":[{\"id\":\"call_mock_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo PLUGIN_OK\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20,\"prompt_tokens_details\":{\"cached_tokens\":10}}}";

        const buf = allocator.dupe(u8, resp_json) catch {
            out.status = -1;
            return -1;
        };
        out.* = .{
            .status = 0,
            .prompt_tokens = 100,
            .cached_tokens = 10,
            .output_tokens = 20,
            .response_json_ptr = buf.ptr,
            .response_json_len = buf.len,
        };
        recordStatsLine(state, params.request_id, session_id, 0);
        return 0;
    }

    if (params.on_token) |cb| {
        const chunks = [_][]const u8{ "Mock ", "plugin ", "complete." };
        for (chunks) |ch| {
            if (slot.cancelled.load(.seq_cst)) {
                out.status = -2;
                recordStatsLine(state, params.request_id, session_id, -2);
                return -2;
            }
            if (cb(params.user_data, ch.ptr, ch.len, 0) != 0) {
                out.status = -2;
                recordStatsLine(state, params.request_id, session_id, -2);
                return -2;
            }
        }
    }

    const resp_json = if (is_responses)
        "{\"id\":\"resp-mock-2\",\"status\":\"completed\",\"model\":\"mock-engine\",\"output\":[{\"type\":\"message\",\"id\":\"msg_mock_2\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Mock plugin complete.\"}]}],\"usage\":{\"input_tokens\":140,\"input_tokens_details\":{\"cached_tokens\":80},\"output_tokens\":12}}"
    else
        "{\"id\":\"chatcmpl-mock-2\",\"object\":\"chat.completion\",\"model\":\"mock-engine\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"Mock plugin complete.\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":140,\"completion_tokens\":12,\"prompt_tokens_details\":{\"cached_tokens\":80}}}";

    const buf = allocator.dupe(u8, resp_json) catch {
        out.status = -1;
        return -1;
    };
    out.* = .{
        .status = 0,
        .prompt_tokens = 140,
        .cached_tokens = 80,
        .output_tokens = 12,
        .response_json_ptr = buf.ptr,
        .response_json_len = buf.len,
    };
    recordStatsLine(state, params.request_id, session_id, 0);
    return 0;
}

export fn hz_engine_free_result(_: ?*anyopaque, out_opt: ?*GenerateResult) callconv(.c) void {
    const out = out_opt orelse return;
    if (out.response_json_ptr) |ptr| {
        if (out.response_json_len > 0) {
            allocator.free(ptr[0..out.response_json_len]);
        }
        out.response_json_ptr = null;
        out.response_json_len = 0;
    }
}
