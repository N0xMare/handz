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

pub const GenerateParams = extern struct {
    prompt_ptr: [*]const u8,
    prompt_len: usize,
    messages_json_ptr: [*]const u8,
    messages_json_len: usize,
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

const EngineState = struct {
    call_count: std.atomic.Value(u32) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
    delay_ms: u32 = 0,
    use_responses_format: bool = false,
};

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

export fn hz_engine_version() callconv(.c) [*:0]const u8 {
    return "mock-engine-plugin/0.1.0";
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
                    if (parsed.value.object.get("provider")) |pv| {
                        if (pv == .string and std.ascii.eqlIgnoreCase(pv.string, "openai-responses")) {
                            state.use_responses_format = true;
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

export fn hz_engine_cancel(handle_opt: ?*anyopaque) callconv(.c) void {
    const handle = handle_opt orelse return;
    const state: *EngineState = @ptrCast(@alignCast(handle));
    state.cancelled.store(true, .seq_cst);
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

    // Clear any stale cancel flag left over from an earlier completed request so a late
    // cancel never poisons the next unrelated session on a shared engine.
    state.cancelled.store(false, .seq_cst);

    if (state.delay_ms > 0) {
        var remaining: u32 = state.delay_ms;
        while (remaining > 0) {
            if (state.cancelled.swap(false, .seq_cst)) {
                out.status = -2;
                return -2;
            }
            const slice: u32 = @min(remaining, 5);
            sleepMs(slice);
            remaining -= slice;
        }
        if (state.cancelled.swap(false, .seq_cst)) {
            out.status = -2;
            return -2;
        }
    }

    const messages_json: []const u8 = if (params.messages_json_len > 0)
        params.messages_json_ptr[0..params.messages_json_len]
    else
        "";

    const is_responses = state.use_responses_format or
        std.mem.indexOf(u8, messages_json, "\"input_text\"") != null or
        std.mem.indexOf(u8, messages_json, "\"function_call_output\"") != null;

    const prev_calls = state.call_count.fetchAdd(1, .seq_cst);
    const has_tool_output = std.mem.indexOf(u8, messages_json, "PLUGIN_OK") != null or
        std.mem.indexOf(u8, messages_json, "\"role\":\"tool\"") != null or
        std.mem.indexOf(u8, messages_json, "\"function_call_output\"") != null;
    const is_first_turn = (prev_calls == 0) and !has_tool_output;

    if (is_first_turn) {
        if (params.on_token) |cb| {
            const reasoning = "Checking with bash...";
            if (cb(params.user_data, reasoning.ptr, reasoning.len, 1) != 0) {
                out.status = -2;
                return -2;
            }
        }

        const resp_json = if (is_responses)
            "{\"id\":\"resp-mock-1\",\"status\":\"completed\",\"model\":\"mock-engine\",\"output\":[{\"type\":\"function_call\",\"id\":\"fc_mock_1\",\"call_id\":\"call_mock_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo PLUGIN_OK\\\",\\\"description\\\":\\\"Run echo PLUGIN_OK\\\"}\"}],\"usage\":{\"input_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":10},\"output_tokens\":20}}"
        else
            "{\"id\":\"chatcmpl-mock-1\",\"object\":\"chat.completion\",\"model\":\"mock-engine\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"Checking with bash...\",\"tool_calls\":[{\"id\":\"call_mock_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo PLUGIN_OK\\\",\\\"description\\\":\\\"Run echo PLUGIN_OK\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20,\"prompt_tokens_details\":{\"cached_tokens\":10}}}";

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
        return 0;
    }

    if (params.on_token) |cb| {
        const chunks = [_][]const u8{ "Mock ", "plugin ", "complete." };
        for (chunks) |ch| {
            if (state.cancelled.swap(false, .seq_cst)) {
                out.status = -2;
                return -2;
            }
            if (cb(params.user_data, ch.ptr, ch.len, 0) != 0) {
                out.status = -2;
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
