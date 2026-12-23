const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const harness = @import("harness.zig");
const meter = @import("meter.zig");
const json_util = @import("json_util.zig");
const calltrace_mod = @import("calltrace.zig");
const pmod = @import("providers/mod.zig");
const responses = @import("providers/responses.zig");
const anthropic = @import("providers/anthropic.zig");
const chat = @import("providers/chat.zig");
const prompt_mod = @import("prompt.zig");
const compaction_mod = @import("compaction.zig");

const Session = harness.Session;
const SessionStatus = harness.SessionStatus;
const WsMode = harness.WsMode;
const EventKind = harness.EventKind;
const RetryLayer = harness.RetryLayer;
const MAX_BACKOFF_SHIFT = harness.MAX_BACKOFF_SHIFT;
const MAX_CONN_RETRY_CAP_MS = harness.MAX_CONN_RETRY_CAP_MS;
const MAX_RETRY_AFTER_MS = harness.MAX_RETRY_AFTER_MS;

test "harness full ReAct loop with bash tool, status line, and final reply" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6-astra",
        .stream = true,
        .ws_mode = .off,
        .retry_delay_base_ms = 1,
    }, 1000);
    defer sess.deinit();

    try sess.submit("Say hello via bash", null, 1000);
    var disk: ?[]u8 = null;
    defer if (disk) |d| gpa.free(d);

    var req_idx: usize = 0;
    var steps: usize = 0;
    while (steps < 40) : (steps += 1) {
        const act = try sess.step(1000 + @as(i64, @intCast(steps)) * 100);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptDisk(disk, 1000),
            .persist => |p| {
                if (p.save_transcript) {
                    const raw = try sess.transcript.serialize(gpa);
                    if (disk) |old| gpa.free(old);
                    disk = raw;
                    try sess.transcript.markSaved(raw, p.save_last_good);
                }
            },
            .http_request => {
                req_idx += 1;
                if (req_idx == 1) {
                    const sse1 =
                        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"r1\",\"encrypted_content\":\"enc1\"}}\n\n" ++
                        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"fc1\",\"call_id\":\"call_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\",\\\"description\\\":\\\"Print hi\\\"}\"}}\n\n" ++
                        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":500,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":20}}}\n\n";
                    try sess.feedSseChunk(sse1, 1200);
                    try sess.feedSseEof(null, 1300);
                } else {
                    const sse2 =
                        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Done: hi\"}\n\n" ++
                        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done: hi\"}]}}\n\n" ++
                        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":650,\"input_tokens_details\":{\"cached_tokens\":400},\"output_tokens\":10}}}\n\n";
                    try sess.feedSseChunk(sse2, 1500);
                    try sess.feedSseEof(null, 1600);
                }
            },
            .tool_exec => |t| {
                try std.testing.expectEqualStrings("echo hi", t.command);
                try sess.feedToolResult(t.call_id, "hi\n", 0, false, 0.1, "/tmp/t001_c1.txt", 1400);
            },
            .done => |d| {
                try std.testing.expectEqual(SessionStatus.done, d.status);
                try std.testing.expectEqualStrings("Done: hi", d.summary);
                try std.testing.expectEqual(@as(u64, 2), sess.meta.model_calls);
                try std.testing.expectEqual(@as(u64, 1), sess.meta.bash_calls);
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(steps < 40);
}

test "harness recovery ladder: edited transcript rollback, 3x empty reply guard, refusal hard stop, and 5xx retry" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    {
        var sess = try Session.init(gpa, .{ .stream = false, .retry_delay_base_ms = 1 }, 0);
        defer sess.deinit();
        try sess.submit("hello", null, 0);

        var disk: ?[]u8 = null;
        defer if (disk) |d| gpa.free(d);
        var injected_bad_edit = false;
        var calls: usize = 0;

        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => |when| {
                    if (when == .before_call and !injected_bad_edit) {
                        injected_bad_edit = true;
                        try sess.feedTranscriptDisk("{\"items\":[{\"type\":\"broken_item\"}]}\n", 100);
                    } else {
                        try sess.feedTranscriptDisk(disk, 100);
                    }
                },
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        if (disk) |old| gpa.free(old);
                        disk = raw;
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => {
                    calls += 1;
                    if (calls == 1) {
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad item\"}}", 200);
                    } else {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"recovered!\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}", 300);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("recovered!", d.summary);
                    try std.testing.expectEqual(@as(usize, 2), calls);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
    }

    {
        var sess = try Session.init(gpa, .{ .stream = false, .retry_delay_base_ms = 1 }, 0);
        defer sess.deinit();
        try sess.submit("hello", null, 0);
        var calls: usize = 0;
        for (0..40) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 100),
                .persist => {},
                .sleep => sess.feedSleepDone(),
                .http_request => {
                    calls += 1;
                    try sess.feedHttpResponse(200, null, "{\"id\":\"r\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}", 200);
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.@"error", d.status);
                    try std.testing.expectEqual(@as(usize, 3), calls);
                    try std.testing.expect(std.mem.indexOf(u8, d.summary, "3 consecutive responses") != null);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
    }

    if (comptime build_options.enable_anthropic) {
        var sess = try Session.init(gpa, .{ .provider = .anthropic, .model = "claude-opus-5-5", .stream = false }, 0);
        defer sess.deinit();
        try sess.submit("do bad thing", null, 0);
        for (0..20) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 100),
                .persist => {},
                .http_request => {
                    try sess.feedHttpResponse(200, null, "{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"bash\",\"input\":{\"command\":\"rm -rf /\"}}],\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\"},\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}", 200);
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.stopped_refusal, d.status);
                    try std.testing.expect(std.mem.indexOf(u8, d.summary, "cyber") != null);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
    }

    if (comptime build_options.enable_anthropic) {
        var sess = try Session.init(gpa, .{ .provider = .anthropic, .model = "claude-opus-5-5", .stream = false, .reasoning_effort = "xhigh" }, 0);
        defer sess.deinit();
        try sess.submit("hi", null, 0);
        var calls: usize = 0;
        for (0..20) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 100),
                .persist => {},
                .http_request => {
                    calls += 1;
                    try sess.feedHttpResponse(400, null, "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"output_config.effort: unsupported value xhigh\"}}", 200);
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.@"error", d.status);
                    try std.testing.expectEqual(@as(usize, 1), calls);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
    }

    if (comptime build_options.enable_anthropic) {
        var sess = try Session.init(gpa, .{ .provider = .anthropic, .model = "claude-opus-5-5", .stream = false, .retry_delay_base_ms = 1 }, 0);
        defer sess.deinit();
        try sess.submit("hi", null, 0);
        var calls: usize = 0;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 100),
                .persist => {},
                .sleep => sess.feedSleepDone(),
                .http_request => {
                    calls += 1;
                    if (calls == 1) {
                        try sess.feedHttpResponse(529, null, "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}", 200);
                    } else {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}", 300);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqual(@as(usize, 2), calls);
                    try std.testing.expectEqual(@as(u64, 1), sess.meta.throttle_waits);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
    }
}

test "harness WS mid-turn steering, Anthropic rolling cache points, compaction, repair/strip, and prompt invariance" {
    if (comptime !(build_options.enable_responses and build_options.enable_anthropic and build_options.enable_chat)) return;
    const gpa = std.testing.allocator;

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .api_base = "https://api.openai.com/v1",
            .steerable = true,
            .stream = true,
        }, 0);
        defer sess.deinit();
        try sess.submit("start", null, 0);

        var done_ok = false;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 100),
                .persist => {},
                .http_request => |req| {
                    try std.testing.expect(req.use_ws);
                    try std.testing.expect(req.ws_create_frame != null);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.created\",\"response\":{\"id\":\"resp1\",\"status\":\"in_progress\"}}", 120);
                    const steer_frame = (try sess.queueSteer("change direction", null)).?;
                    defer gpa.free(steer_frame);
                    try std.testing.expect(std.mem.indexOf(u8, steer_frame, "response.steer") != null);
                    try std.testing.expect(std.mem.indexOf(u8, steer_frame, "resp1") != null);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.steer.accepted\"}", 130);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"part1 \"}]}}", 140);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":100,\"output_tokens\":5}}}", 150);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.created\",\"response\":{\"id\":\"resp2\",\"status\":\"in_progress\"}}", 160);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m2\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"part2\"}]}}", 170);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":120,\"output_tokens\":6}}}", 180);
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("part1 part2", d.summary);
                    try std.testing.expectEqual(@as(usize, 0), sess.inbox.items.len);
                    try std.testing.expectEqual(@as(u64, 2), sess.meta.model_calls);
                    done_ok = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(done_ok);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .stream = false,
            .token = "sk-ant-test",
        }, 0);
        defer sess.deinit();
        try sess.submit("turn1", null, 0);

        var req_count: usize = 0;
        var saw_cache_point = false;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 100),
                .persist => {},
                .http_request => |req| {
                    req_count += 1;
                    if (req_count == 1) {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"bash\",\"input\":{\"command\":\"echo ok\",\"description\":\"ok\"}}],\"stop_reason\":\"tool_use\",\"usage\":{\"input_tokens\":100,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":50,\"output_tokens\":10}}", 200);
                    } else {
                        if (std.mem.indexOf(u8, req.body_json, "\"cache_control\":{\"type\":\"ephemeral\"}") != null) {
                            saw_cache_point = true;
                        }
                        try sess.feedHttpResponse(200, null, "{\"id\":\"m2\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"all good\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":100,\"cache_read_input_tokens\":850,\"cache_creation_input_tokens\":50,\"output_tokens\":10}}", 300);
                    }
                },
                .tool_exec => |t| {
                    try sess.feedToolResult(t.call_id, "ok\n", 0, false, 0.1, null, 250);
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expect(saw_cache_point);
                    try std.testing.expectEqual(@as(usize, 2), sess.request_ends_len);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .retry_delay_base_ms = 1,
        }, 0);
        defer sess.deinit();

        const seed = try json_util.parse(gpa,
            \\[
            \\ {"type":"message","role":"user","content":[{"type":"input_text","text":"look"},{"type":"input_image","image_url":"data:image/png;base64,AAAA"}]},
            \\ {"type":"reasoning","id":"r1","encrypted_content":"bad_enc"},
            \\ {"type":"function_call","call_id":"orphan_1","name":"bash","arguments":"{\"command\":\"true\"}"}
            \\]
        );
        defer seed.deinit();
        for (seed.value.array.items) |it| try sess.transcript.appendClone(it);
        try sess.submit("continue", null, 0);

        var step_n: usize = 0;
        var calls: usize = 0;
        while (step_n < 40) : (step_n += 1) {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 100),
                .persist => {},
                .http_request => {
                    calls += 1;
                    if (calls == 1) {
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"message\":\"No tool output found for function call orphan_1\"}}", 200);
                    } else if (calls == 2) {
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"message\":\"Invalid image data in request\"}}", 300);
                    } else if (calls == 3) {
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"message\":\"Invalid encrypted reasoning payload\"}}", 400);
                    } else {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"r_ok\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"recovered all 3\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}", 500);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("recovered all 3", d.summary);
                    try std.testing.expectEqual(@as(usize, 4), calls);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(step_n < 40);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .compaction = .{ .enabled = true, .threshold_tokens = 100_000, .keep_recent_tokens = 5 },
        }, 0);
        defer sess.deinit();

        const big = try gpa.alloc(u8, 800);
        defer gpa.free(big);
        @memset(big, 'x');
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        var p1: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &p1, "type", "input_text");
        try json_util.putString(aa, &p1, "text", big);
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = p1 }}));
        const a1 = try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}]}");
        try sess.transcript.appendClone(a1);
        try sess.submit("next", null, 0);

        var disk: ?[]u8 = null;
        defer if (disk) |d| gpa.free(d);
        var saw_compaction_req = false;
        var reached_done = false;
        var calls: usize = 0;
        for (0..40) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(disk, 100),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        if (disk) |old| gpa.free(old);
                        disk = raw;
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    calls += 1;
                    if (calls == 1) {
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Prompt is too long\"}}", 200);
                    } else if (req.is_compaction) {
                        saw_compaction_req = true;
                        try sess.feedHttpResponse(200, null, "{\"id\":\"cs\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"## Goal\\nShort summary\"}]}],\"usage\":{\"input_tokens\":50,\"output_tokens\":10}}", 300);
                    } else {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"r2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"after compact\"}]}],\"usage\":{\"input_tokens\":30,\"output_tokens\":5}}", 400);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expect(saw_compaction_req);
                    try std.testing.expectEqualStrings("after compact", d.summary);
                    reached_done = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(reached_done);
    }

    {
        var headless = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .interactive = false,
            .transcript_path = "/tmp/tr.json",
        }, 0);
        defer headless.deinit();
        var interactive = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .interactive = true,
            .transcript_path = "/tmp/tr.json",
        }, 0);
        defer interactive.deinit();
        try std.testing.expectEqualStrings(headless.rendered_prompt, interactive.rendered_prompt);
        try std.testing.expect(std.mem.indexOf(u8, headless.rendered_prompt, "hz attach <path>") != null);
        try std.testing.expect(std.mem.indexOf(u8, headless.rendered_prompt, "a follow-up message may continue the session.") != null);
    }

    {
        var sess = try Session.init(gpa, .{ .provider = .openai_responses, .model = "gpt-6-astra", .interactive = true }, 0);
        defer sess.deinit();
        try sess.submit("long task", null, 10);
        var saw_http = false;
        var saw_persist_after_cancel = false;
        var finished = false;
        for (0..20) |_| {
            if (saw_http) sess.cancel(); // repeatedly asserted, matching native runner loop
            const act = try sess.step(20);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 20),
                .persist => {
                    if (saw_http) saw_persist_after_cancel = true;
                },
                .http_request => {
                    saw_http = true;
                    sess.cancel();
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.interrupted, d.status);
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_http);
        try std.testing.expect(saw_persist_after_cancel);
        try std.testing.expect(finished);
    }
}

test "harness TigerStyle invariants: max_cost formatting, journal integer ts, exit duration, and concurrent edit during compaction" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .max_cost_usd = 0.5,
        }, 0);
        defer sess.deinit();
        sess.meta.cost = .{ .known = 0.75 };
        try sess.submit("go", null, -500);

        var done_msg: ?[]u8 = null;
        defer if (done_msg) |m| gpa.free(m);
        for (0..15) |_| {
            const act = try sess.step(1005);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 1005),
                .persist => {},
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.stopped_max_cost, d.status);
                    done_msg = try gpa.dupe(u8, d.summary);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(done_msg != null);
        try std.testing.expectEqualStrings("max_cost_usd=0.5 reached", done_msg.?);

        try std.testing.expect(sess.pending_journal.items.len >= 2);
        try std.testing.expect(std.mem.startsWith(u8, sess.pending_journal.items[0], "{\"ts\":1.005,"));
        try sess.appendJournal(-500, "test_neg", "{}");
        const last_j = sess.pending_journal.items[sess.pending_journal.items.len - 1];
        try std.testing.expect(std.mem.startsWith(u8, last_j, "{\"ts\":-0.500,"));
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
        }, 0);
        defer sess.deinit();
        try sess.submit("run tool", null, 0);

        var req_n: usize = 0;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(null, 100),
                .persist => {},
                .http_request => {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"c1","name":"bash","arguments":"{\"command\":\"echo a\"}"},
                            \\ {"type":"function_call","id":"fc2","call_id":"c2","name":"bash","arguments":"{\"command\":\"true\"}"}
                            \\],"usage":{"input_tokens":10,"output_tokens":5}}
                        , 150);
                    } else {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}
                            \\],"usage":{"input_tokens":20,"output_tokens":5}}
                        , 300);
                    }
                },
                .tool_exec => |t| {
                    if (std.mem.eql(u8, t.call_id, "c1")) {
                        try sess.feedToolResult(t.call_id, "hello\n", 0, false, 1.25, null, 200);
                    } else {
                        try sess.feedToolResult(t.call_id, "", 7, false, -0.0, null, 250);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        const tr_json = try sess.transcript.serialize(gpa);
        defer gpa.free(tr_json);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "hello\\n[exit 0, 1.3s]") != null);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "[exit 7, 0.0s]") != null);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .compaction = .{ .enabled = true, .threshold_tokens = 100_000, .keep_recent_tokens = 5 },
        }, 0);
        defer sess.deinit();

        const big = try gpa.alloc(u8, 800);
        defer gpa.free(big);
        @memset(big, 'y');
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        var p1: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &p1, "type", "input_text");
        try json_util.putString(aa, &p1, "text", big);
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = p1 }}));
        const a1 = try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}");
        try sess.transcript.appendClone(a1);
        try sess.submit("next", null, 0);

        var disk: ?[]u8 = null;
        defer if (disk) |d| gpa.free(d);
        var saw_compaction_req = false;
        var saw_concurrent_check = false;
        var calls: usize = 0;

        for (0..40) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => {
                    if (saw_compaction_req and !saw_concurrent_check) {
                        saw_concurrent_check = true;
                        try sess.feedTranscriptDisk("{\"items\":[{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"user edited\"}]}]}\n", 310);
                    } else {
                        try sess.feedTranscriptDisk(disk, 100);
                    }
                },
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        if (disk) |old| gpa.free(old);
                        disk = raw;
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    calls += 1;
                    if (calls == 1) {
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Prompt is too long\"}}", 200);
                    } else if (req.is_compaction) {
                        saw_compaction_req = true;
                        try sess.feedHttpResponse(200, null, "{\"id\":\"cs\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"## Goal\\nSummary\"}]}],\"usage\":{\"input_tokens\":50,\"output_tokens\":10}}", 300);
                    } else {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"r2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"kept edit\"}]}],\"usage\":{\"input_tokens\":30,\"output_tokens\":5}}", 400);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("kept edit", d.summary);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_compaction_req);
        try std.testing.expect(saw_concurrent_check);
        var saw_abort = false;
        for (sess.pending_events.items) |ev| {
            if (ev.kind == .compaction_failed) saw_abort = true;
        }
        try std.testing.expect(saw_abort);
    }
}

test "harness WsMode, turn overrides, transcript unchanged, notes, stream delta, proactive compaction, and parallel bash batch" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    try std.testing.expectEqual(WsMode.on, WsMode.fromString("on"));
    try std.testing.expectEqual(WsMode.on, WsMode.fromString("TRUE"));
    try std.testing.expectEqual(WsMode.off, WsMode.fromString("off"));
    try std.testing.expectEqual(WsMode.off, WsMode.fromString("False"));
    try std.testing.expectEqual(WsMode.auto, WsMode.fromString("auto"));
    try std.testing.expectEqual(WsMode.auto, WsMode.fromString("anything"));

    {
        var s_auto_oai = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .api_base = "https://api.openai.com/v1",
            .stream = true,
            .steerable = false,
            .ws_mode = .auto,
        }, 0);
        defer s_auto_oai.deinit();
        try s_auto_oai.submit("hi", null, 0);
        var saw_ws = false;
        for (0..10) |_| {
            const act = try s_auto_oai.step(10);
            switch (act) {
                .check_transcript_edit => try s_auto_oai.feedTranscriptUnchanged(10),
                .persist => {},
                .http_request => |req| {
                    saw_ws = req.use_ws;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_ws);

        var s_auto_local = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .api_base = "http://127.0.0.1:9999/v1",
            .stream = true,
            .steerable = false,
            .ws_mode = .auto,
        }, 0);
        defer s_auto_local.deinit();
        try s_auto_local.submit("hi", null, 0);
        var local_ws = true;
        for (0..10) |_| {
            const act = try s_auto_local.step(10);
            switch (act) {
                .check_transcript_edit => try s_auto_local.feedTranscriptUnchanged(10),
                .persist => {},
                .http_request => |req| {
                    local_ws = req.use_ws;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(!local_ws);

        var s_on_local = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-5",
            .api_base = "http://127.0.0.1:9999/v1",
            .stream = true,
            .steerable = false,
            .ws_mode = .on,
        }, 0);
        defer s_on_local.deinit();
        try s_on_local.submit("hi", null, 0);
        var forced_ws = false;
        for (0..10) |_| {
            const act = try s_on_local.step(10);
            switch (act) {
                .check_transcript_edit => try s_on_local.feedTranscriptUnchanged(10),
                .persist => {},
                .http_request => |req| {
                    forced_ws = req.use_ws;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(forced_ws);

        var s_off = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .api_base = "https://api.openai.com/v1",
            .stream = true,
            .steerable = true,
            .mid_turn_steering = .on,
            .ws_mode = .off,
        }, 0);
        defer s_off.deinit();
        try s_off.submit("hi", null, 0);
        var off_ws = true;
        for (0..10) |_| {
            const act = try s_off.step(10);
            switch (act) {
                .check_transcript_edit => try s_off.feedTranscriptUnchanged(10),
                .persist => {},
                .http_request => |req| {
                    off_ws = req.use_ws;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(!off_ws);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
        }, 0);
        defer sess.deinit();

        try sess.applyTurnOverrides("gpt-6.1-sol", "low", "fast", "priority");
        try std.testing.expectEqualStrings("gpt-6.1-sol", sess.cfg.model);
        try std.testing.expectEqualStrings("low", sess.cfg.reasoning_effort.?);
        try std.testing.expectEqualStrings("fast", sess.cfg.speed.?);
        try std.testing.expectEqualStrings("priority", sess.cfg.service_tier.?);

        try sess.applyTurnOverrides("gpt-6-astra", "high", "standard", "");
        try std.testing.expectEqualStrings("gpt-6-astra", sess.cfg.model);
        try std.testing.expectEqualStrings("high", sess.cfg.reasoning_effort.?);
        try std.testing.expectEqualStrings("standard", sess.cfg.speed.?);
        try std.testing.expect(sess.cfg.service_tier == null);

        try sess.injectHarnessNote("");
        try std.testing.expectEqual(@as(usize, 0), sess.notes.items.len);
        try sess.injectHarnessNote("[hook] keep answers brief");
        try std.testing.expectEqual(@as(usize, 1), sess.notes.items.len);
        try std.testing.expectEqualStrings("[hook] keep answers brief", sess.notes.items[0]);

        try sess.emitStreamDelta("", false);
        try sess.emitStreamDelta("hello ", false);
        try sess.emitStreamDelta("thinking...", true);
        try std.testing.expectEqual(@as(usize, 2), sess.pending_events.items.len);
        try std.testing.expectEqual(EventKind.stream_text_delta, sess.pending_events.items[0].kind);
        try std.testing.expectEqualStrings("hello ", sess.pending_events.items[0].text);
        try std.testing.expectEqual(EventKind.stream_reasoning_delta, sess.pending_events.items[1].kind);
        try std.testing.expectEqualStrings("thinking...", sess.pending_events.items[1].text);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .compaction = .{ .enabled = false, .threshold_tokens = 1_000_000, .keep_recent_tokens = 5 },
        }, 0);
        defer sess.deinit();

        const big = try gpa.alloc(u8, 600);
        defer gpa.free(big);
        @memset(big, 'z');
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        var p1: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &p1, "type", "input_text");
        try json_util.putString(aa, &p1, "text", big);
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = p1 }}));
        const a1 = try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"long assistant turn output\"}]}");
        try sess.transcript.appendClone(a1);
        try sess.submit("next", null, 0);

        var saw_normal = false;
        var saw_proactive_compaction = false;
        var finished = false;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        defer gpa.free(raw);
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    if (!saw_normal and !req.is_compaction) {
                        saw_normal = true;
                        try std.testing.expect(try sess.triggerProactiveCompaction(150));
                        try std.testing.expect(!(try sess.triggerProactiveCompaction(151)));
                    } else if (req.is_compaction) {
                        saw_proactive_compaction = true;
                        try sess.feedHttpResponse(200, null, "{\"id\":\"cs\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"## Goal\\nCompacted\"}]}],\"usage\":{\"input_tokens\":40,\"output_tokens\":10}}", 200);
                    } else {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"r2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"proactive ok\"}]}],\"usage\":{\"input_tokens\":30,\"output_tokens\":5}}", 300);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("proactive ok", d.summary);
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_proactive_compaction);
        try std.testing.expect(finished);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
        }, 0);
        defer sess.deinit();
        try sess.submit("run three bash commands", null, 0);

        var req_n: usize = 0;
        var batch_ran = false;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"c1","name":"bash","arguments":"{\"command\":\"echo 1\",\"description\":\"One\"}"},
                            \\ {"type":"function_call","id":"fc2","call_id":"c2","name":"bash","arguments":"{\"command\":\"echo 2\",\"description\":\"Two\"}"},
                            \\ {"type":"function_call","id":"fc3","call_id":"c3","name":"bash","arguments":"{\"command\":\"echo 3\",\"description\":\"Three\"}"},
                            \\ {"type":"function_call","id":"fc4","call_id":"c4","name":"other","arguments":"{}"}
                            \\],"usage":{"input_tokens":10,"output_tokens":5}}
                        , 150);
                        try std.testing.expectEqual(@as(usize, 3), sess.peekExecutableBashCount(8));
                        try std.testing.expectEqual(@as(usize, 2), sess.peekExecutableBashCount(2));
                    } else {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"batch done"}]}
                            \\],"usage":{"input_tokens":20,"output_tokens":5}}
                        , 300);
                    }
                },
                .tool_exec => {
                    const avail = sess.peekExecutableBashCount(4);
                    try std.testing.expectEqual(@as(usize, 3), avail);
                    const batch = try sess.beginParallelBashBatch(avail, 200);
                    try std.testing.expectEqual(@as(usize, 3), batch.len);
                    try std.testing.expectEqualStrings("c1", batch[0].call_id);
                    try std.testing.expectEqualStrings("echo 1", batch[0].command);
                    try std.testing.expectEqualStrings("c2", batch[1].call_id);
                    try std.testing.expectEqualStrings("c3", batch[2].call_id);

                    try sess.feedToolResult(batch[0].call_id, "1\n", 0, false, 0.1, null, 210);
                    try sess.feedToolRawResult(batch[1].call_id, "bash: blocked by hook: nope");
                    try sess.feedToolResult(batch[2].call_id, "3\n", 0, false, 0.2, null, 220);
                    batch_ran = true;
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("batch done", d.summary);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(batch_ran);
        try std.testing.expectEqual(@as(u64, 4), sess.meta.tool_calls);
        try std.testing.expectEqual(@as(u64, 2), sess.meta.bash_calls);

        var tool_starts: usize = 0;
        var tool_ends: usize = 0;
        for (sess.pending_events.items) |ev| {
            if (ev.kind == .tool_start) tool_starts += 1;
            if (ev.kind == .tool_end) tool_ends += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), tool_starts);
        try std.testing.expectEqual(@as(usize, 4), tool_ends);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .compaction = .{ .enabled = false, .threshold_tokens = 1_000_000, .keep_recent_tokens = 5 },
        }, 100);
        defer sess.deinit();

        try std.testing.expect(sess.cfg.context_window != null);
        try sess.applyTurnOverrides("custom-unknown-local-model", null, null, null);
        try std.testing.expectEqualStrings("custom-unknown-local-model", sess.cfg.model);
        try std.testing.expect(sess.cfg.context_window == null);

        try sess.applyTurnOverrides("gpt-6-astra", null, null, null);
        try std.testing.expect(sess.cfg.context_window != null);

        const big = try gpa.alloc(u8, 600);
        defer gpa.free(big);
        @memset(big, 'q');
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        var p1: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &p1, "type", "input_text");
        try json_util.putString(aa, &p1, "text", big);
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = p1 }}));
        const a1 = try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"prior turn\"}]}");
        try sess.transcript.appendClone(a1);
        try sess.submit("after compact", null, 200);

        var triggered = false;
        var saw_comp = false;
        var saw_model_call_after_comp = false;
        var saw_note_in_final_req = false;
        for (0..30) |_| {
            if (!triggered and sess.phase == .before_call_check_edit and !sess.persist_save_transcript and !sess.persist_save_meta) {
                triggered = true;
                try sess.injectHarnessNote("[pre_turn] keep concise");
                try std.testing.expect(try sess.triggerProactiveCompaction(250));
                try std.testing.expectEqual(@as(usize, 0), sess.notes.items.len);
            }
            const act = try sess.step(300);
            for (sess.pending_events.items) |ev| {
                if (ev.kind == .model_call and saw_comp) saw_model_call_after_comp = true;
            }
            sess.clearEvents();
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(300),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        defer gpa.free(raw);
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    if (req.is_compaction) {
                        saw_comp = true;
                        try sess.feedHttpResponse(200, null, "{\"id\":\"c1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"## Summary\\nShort\"}]}],\"usage\":{\"input_tokens\":40,\"output_tokens\":8}}", 350);
                    } else {
                        if (std.mem.indexOf(u8, req.body_json, "[pre_turn] keep concise") != null) {
                            saw_note_in_final_req = true;
                        }
                        try sess.feedHttpResponse(200, null, "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":30,\"output_tokens\":5}}", 400);
                    }
                },
                .done => break,
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_comp);
        try std.testing.expect(saw_model_call_after_comp);
        try std.testing.expect(saw_note_in_final_req);

        try sess.stopWith(.done, "stopped by policy", 500);
        try std.testing.expectEqual(SessionStatus.done, sess.status);
        try std.testing.expectEqualStrings("stopped by policy", sess.finish_summary);
        const meta_json = try sess.serializeMetaJson(gpa, 500);
        defer gpa.free(meta_json);
        try std.testing.expect(std.mem.indexOf(u8, meta_json, "\"stopped by policy\"") != null);
        var saw_finish_journal = false;
        for (sess.pending_journal.items) |line| {
            if (std.mem.indexOf(u8, line, "\"kind\":\"finish\"") != null and
                std.mem.indexOf(u8, line, "stopped by policy") != null)
            {
                saw_finish_journal = true;
            }
        }
        try std.testing.expect(saw_finish_journal);
    }
}

test "harness fast wire cache calltrace SHA verification across all 3 providers and recovery invalidations" {
    if (comptime !(build_options.enable_responses and build_options.enable_anthropic and build_options.enable_chat)) return;
    const gpa = std.testing.allocator;

    const verifyTrace = struct {
        fn check(alloc: Allocator, enc: *const calltrace_mod.TraceEncoder, expected_reqs: u64) !void {
            var blobs_buf: std.ArrayList(u8) = .empty;
            defer blobs_buf.deinit(alloc);
            for (enc.pending_blobs.items) |l| try blobs_buf.appendSlice(alloc, l);
            var reqs_buf: std.ArrayList(u8) = .empty;
            defer reqs_buf.deinit(alloc);
            for (enc.pending_requests.items) |l| try reqs_buf.appendSlice(alloc, l);
            var reader = try calltrace_mod.TraceReader.parse(alloc, blobs_buf.items, reqs_buf.items);
            defer reader.deinit();
            try std.testing.expectEqual(expected_reqs, enc.n);
            var n: u64 = 1;
            while (n <= expected_reqs) : (n += 1) {
                try std.testing.expect(try reader.verify(alloc, n));
            }
        }
    }.check;

    {
        var sess = try Session.init(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .stream = false,
            .token = "sk-ant-test",
        }, 0);
        defer sess.deinit();
        try sess.submit("turn1", null, 0);

        var req_n: usize = 0;
        for (0..50) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"m1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"t1\",\"signature\":\"sig1\"},{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"bash\",\"input\":{\"command\":\"echo 1\"}}],\"stop_reason\":\"tool_use\",\"usage\":{\"input_tokens\":100,\"output_tokens\":10}}", 200);
                    } else if (req_n == 2) {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"m2\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"tool_use\",\"id\":\"tu_2\",\"name\":\"bash\",\"input\":{\"command\":\"echo 2\"}}],\"stop_reason\":\"tool_use\",\"usage\":{\"input_tokens\":200,\"output_tokens\":10}}", 300);
                    } else {
                        try sess.feedHttpResponse(200, null, "{\"id\":\"m3\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"done3\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":300,\"output_tokens\":10}}", 400);
                    }
                },
                .tool_exec => |t| try sess.feedToolResult(t.call_id, "ok\n", 0, false, 0.1, null, 250),
                .done => break,
                else => return error.UnexpectedAction,
            }
        }
        try verifyTrace(gpa, &sess.trace, 3);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_chat,
            .model = "anthropic/claude-opus-5-5",
            .api_base = "https://openrouter.ai/api/v1",
            .stream = false,
        }, 0);
        defer sess.deinit();
        try sess.submit("chat turn1", null, 0);

        var req_n: usize = 0;
        for (0..40) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null, "{\"model\":\"anthropic/claude-opus-5-5\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":10}}", 200);
                    } else {
                        try sess.feedHttpResponse(200, null, "{\"model\":\"anthropic/claude-opus-5-5\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"all set\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":200,\"completion_tokens\":10}}", 300);
                    }
                },
                .tool_exec => |t| try sess.feedToolResult(t.call_id, "hi\n", 0, false, 0.1, null, 250),
                .done => break,
                else => return error.UnexpectedAction,
            }
        }
        try verifyTrace(gpa, &sess.trace, 2);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .retry_delay_base_ms = 1,
        }, 0);
        defer sess.deinit();

        const seed = try json_util.parse(gpa,
            \\[
            \\ {"type":"message","role":"user","content":[{"type":"input_text","text":"see"},{"type":"input_image","image_url":"data:image/png;base64,AAAA"}]},
            \\ {"type":"reasoning","id":"r1","encrypted_content":"bad_enc"}
            \\]
        );
        defer seed.deinit();
        for (seed.value.array.items) |it| try sess.transcript.appendClone(it);
        try sess.submit("go", null, 0);

        var calls: usize = 0;
        for (0..40) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => |req| {
                    calls += 1;
                    if (calls == 1) {
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "data:image/png;base64,AAAA") != null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "bad_enc") != null);
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"message\":\"Invalid image data in request\"}}", 200);
                    } else if (calls == 2) {
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "data:image/png;base64,AAAA") == null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "bad_enc") != null);
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"message\":\"Invalid encrypted reasoning payload\"}}", 300);
                    } else {
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "data:image/png;base64,AAAA") == null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "bad_enc") == null);
                        try sess.feedHttpResponse(200, null, "{\"id\":\"r_ok\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"clean\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}", 400);
                    }
                },
                .done => break,
                else => return error.UnexpectedAction,
            }
        }
        try verifyTrace(gpa, &sess.trace, 3);
    }
}

test "harness provider build profile gates disabled providers and runs enabled chat provider" {
    const gpa = std.testing.allocator;

    if (comptime !build_options.enable_responses) {
        try std.testing.expectError(error.ProviderDisabled, Session.init(gpa, .{ .provider = .openai_responses }, 0));
    }
    if (comptime !build_options.enable_anthropic) {
        try std.testing.expectError(error.ProviderDisabled, Session.init(gpa, .{ .provider = .anthropic }, 0));
    }
    if (comptime !build_options.enable_chat) {
        try std.testing.expectError(error.ProviderDisabled, Session.init(gpa, .{ .provider = .openai_chat }, 0));
    }

    if (comptime build_options.enable_chat) {
        var sess = try Session.init(gpa, .{
            .provider = .openai_chat,
            .model = "local-model",
            .api_base = "http://127.0.0.1:8004/v1",
            .stream = false,
        }, 0);
        defer sess.deinit();
        try sess.submit("hello chat", null, 0);

        var finished = false;
        for (0..12) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => {
                    const resp =
                        \\{"id":"c1","object":"chat.completion","model":"local-model","choices":[{"index":0,"message":{"role":"assistant","content":"chat ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":10,"completion_tokens":4}}
                    ;
                    try sess.feedHttpResponse(200, null, resp, 200);
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("chat ok", d.summary);
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(finished);
    }
}

test "harness saturating backoff arithmetic never overflows for max u64 retry bases" {
    if (comptime pmod.enabled_provider_count == 0) return;
    const gpa = std.testing.allocator;

    var sess = try Session.init(gpa, .{
        .provider = pmod.defaultEnabledProvider(),
        .model = "gpt-6-astra",
        .stream = false,
        .request_max_retries = 0,
        .unbounded_connection_retries = true,
        .retry_delay_base_ms = std.math.maxInt(u64),
        .connection_retry_base_ms = std.math.maxInt(u64),
    }, 42);
    defer sess.deinit();

    const d0 = sess.backoffDelayMs(0);
    const d_max = sess.backoffDelayMs(MAX_BACKOFF_SHIFT + 10);
    try std.testing.expect(d0 > 0);
    try std.testing.expect(d_max > 0);

    try sess.submit("hi", null, 0);
    var saw_conn_sleep = false;
    for (0..15) |_| {
        const act = try sess.step(100);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
            .persist => {},
            .http_request => {
                try sess.feedNetworkError(.connection_refused, "refused", 150);
            },
            .sleep => |sl| {
                try std.testing.expectEqual(RetryLayer.connection, sl.layer);
                try std.testing.expectEqual(MAX_CONN_RETRY_CAP_MS, sl.wait_ms);
                saw_conn_sleep = true;
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(saw_conn_sleep);
}

test "harness Stage-1 zero-LLM observation masking (Responses, Chat harness note preservation, and ephemeral)" {
    if (comptime !(build_options.enable_responses and build_options.enable_chat)) return;
    const gpa = std.testing.allocator;

    const big_out = try gpa.alloc(u8, 2400);
    defer gpa.free(big_out);
    @memset(big_out, 'x');
    const hot_out = try gpa.alloc(u8, 480);
    defer gpa.free(hot_out);
    @memset(hot_out, 'h');

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .compaction = .{
                .mode = .auto,
                .threshold_tokens = 1200,
                .keep_recent_tokens = 100,
                .mask_min_chars = 500,
            },
        }, 0);
        defer sess.deinit();
        try sess.submit("start", null, 0);

        var req_n: usize = 0;
        var saw_mask_event = false;
        var saw_mask_journal = false;
        var saw_compaction_req = false;
        var saw_evicted_with_path = false;
        var saw_hot_intact = false;
        var finished = false;

        for (0..50) |_| {
            const act = try sess.step(100);
            for (sess.pending_events.items) |ev| {
                if (ev.kind == .compaction and std.mem.eql(u8, ev.text, "mask")) saw_mask_event = true;
            }
            for (sess.pending_journal.items) |line| {
                if (std.mem.indexOf(u8, line, "\"kind\":\"observation_mask\"") != null) saw_mask_journal = true;
            }
            sess.clearEvents();
            sess.clearJournal();
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        defer gpa.free(raw);
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    if (req.is_compaction) saw_compaction_req = true;
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"call_old","name":"bash","arguments":"{\"command\":\"cat big.log\"}"}
                            \\],"usage":{"input_tokens":300,"output_tokens":10}}
                        , 200);
                    } else if (req_n == 2) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc2","call_id":"call_hot","name":"bash","arguments":"{\"command\":\"echo recent\"}"}
                            \\],"usage":{"input_tokens":1050,"output_tokens":10}}
                        , 300);
                    } else {
                        if (std.mem.indexOf(u8, req.body_json, "[output evicted from context;") != null and
                            std.mem.indexOf(u8, req.body_json, "/tmp/sess/outputs/call_old.txt") != null)
                        {
                            saw_evicted_with_path = true;
                        }
                        if (std.mem.indexOf(u8, req.body_json, hot_out) != null) {
                            saw_hot_intact = true;
                        }
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r3","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"masked ok"}]}
                            \\],"usage":{"input_tokens":500,"output_tokens":10}}
                        , 400);
                    }
                },
                .tool_exec => |t| {
                    if (std.mem.eql(u8, t.call_id, "call_old")) {
                        try sess.feedToolResult(t.call_id, big_out, 0, false, 0.2, "/tmp/sess/outputs/call_old.txt", 250);
                    } else {
                        try sess.feedToolResult(t.call_id, hot_out, 0, false, 0.1, "/tmp/sess/outputs/call_hot.txt", 350);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(finished);
        try std.testing.expect(saw_mask_event);
        try std.testing.expect(saw_mask_journal);
        try std.testing.expect(!saw_compaction_req);
        try std.testing.expect(saw_evicted_with_path);
        try std.testing.expect(saw_hot_intact);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_chat,
            .model = "local-model",
            .api_base = "http://127.0.0.1:8004/v1",
            .stream = false,
            .status_line = true,
            .compaction = .{
                .mode = .mask_only,
                .threshold_tokens = 1200,
                .keep_recent_tokens = 100,
                .mask_min_chars = 500,
            },
        }, 0);
        defer sess.deinit();
        try sess.submit("start chat", null, 0);

        var req_n: usize = 0;
        var saw_compaction_req = false;
        var saw_preserved_harness_note = false;
        var finished = false;

        for (0..50) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        defer gpa.free(raw);
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    if (req.is_compaction) saw_compaction_req = true;
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"c1","model":"local-model","choices":[{"message":{"role":"assistant","content":"","tool_calls":[{"id":"c_chat_1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"cat big\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":300,"completion_tokens":10}}
                        , 200);
                    } else if (req_n == 2) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"c2","model":"local-model","choices":[{"message":{"role":"assistant","content":"","tool_calls":[{"id":"c_chat_2","type":"function","function":{"name":"bash","arguments":"{\"command\":\"echo hot\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":1120,"completion_tokens":10}}
                        , 300);
                    } else {
                        if (std.mem.indexOf(u8, req.body_json, "[output evicted from context;") != null and
                            std.mem.indexOf(u8, req.body_json, "/tmp/chat/c1.txt]\\n[harness] turn 1") != null)
                        {
                            saw_preserved_harness_note = true;
                        }
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"c3","model":"local-model","choices":[{"message":{"role":"assistant","content":"chat masked ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":500,"completion_tokens":10}}
                        , 400);
                    }
                },
                .tool_exec => |t| {
                    if (std.mem.eql(u8, t.call_id, "c_chat_1")) {
                        try sess.feedToolResult(t.call_id, big_out, 0, false, 0.2, "/tmp/chat/c1.txt", 250);
                    } else {
                        try sess.feedToolResult(t.call_id, hot_out, 0, false, 0.1, "/tmp/chat/c2.txt", 350);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(finished);
        try std.testing.expect(!saw_compaction_req);
        try std.testing.expect(saw_preserved_harness_note);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .ephemeral = true,
            .compaction = .{
                .mode = .mask_only,
                .threshold_tokens = 1200,
                .keep_recent_tokens = 100,
                .mask_min_chars = 500,
            },
        }, 0);
        defer sess.deinit();
        try sess.submit("start eph", null, 0);

        var req_n: usize = 0;
        var saw_evicted_without_path = false;
        var finished = false;

        for (0..50) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        defer gpa.free(raw);
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"eph_old","name":"bash","arguments":"{\"command\":\"cat big\"}"}
                            \\],"usage":{"input_tokens":300,"output_tokens":10}}
                        , 200);
                    } else if (req_n == 2) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc2","call_id":"eph_hot","name":"bash","arguments":"{\"command\":\"echo hot\"}"}
                            \\],"usage":{"input_tokens":1050,"output_tokens":10}}
                        , 300);
                    } else {
                        try std.testing.expectEqual(@as(usize, 0), sess.tool_output_paths.count());
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "[output evicted from context;") != null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "/tmp/dangling.txt") == null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "full output:") == null);
                        saw_evicted_without_path = true;
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r3","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"eph ok"}]}
                            \\],"usage":{"input_tokens":450,"output_tokens":10}}
                        , 400);
                    }
                },
                .tool_exec => |t| {
                    if (std.mem.eql(u8, t.call_id, "eph_old")) {
                        try sess.feedToolResult(t.call_id, big_out, 0, false, 0.2, "/tmp/dangling.txt", 250);
                    } else {
                        try sess.feedToolResult(t.call_id, hot_out, 0, false, 0.1, "/tmp/dangling2.txt", 350);
                    }
                },
                .done => {
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(finished);
        try std.testing.expect(saw_evicted_without_path);
    }
}

test "harness Stage-1 to Stage-2 pointer-backed compaction fallback and ephemeral pointer omission" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    const prose = try gpa.alloc(u8, 2000);
    defer gpa.free(prose);
    @memset(prose, 'p');
    const old_tool = try gpa.alloc(u8, 1600);
    defer gpa.free(old_tool);
    @memset(old_tool, 't');
    const asst_prose = try gpa.alloc(u8, 800);
    defer gpa.free(asst_prose);
    @memset(asst_prose, 'a');

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .log_dir = "/tmp/run/log",
            .ephemeral = false,
            .compaction = .{
                .mode = .auto,
                .threshold_tokens = 900,
                .keep_recent_tokens = 10,
                .mask_min_chars = 500,
            },
        }, 0);
        defer sess.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        var u_part: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &u_part, "type", "input_text");
        try json_util.putString(aa, &u_part, "text", prose);
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = u_part }}));

        const fc = try json_util.parseLeaky(aa, "{\"type\":\"function_call\",\"id\":\"fc1\",\"call_id\":\"c_s2_old\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"cat f\\\"}\"}");
        try sess.transcript.appendClone(fc);
        try sess.transcript.appendClone(try responses.toolResult(aa, "c_s2_old", old_tool));
        try sess.registerToolOutputPath("c_s2_old", "/tmp/run/log/outputs/c_s2_old.txt");

        var a_part: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &a_part, "type", "output_text");
        try json_util.putString(aa, &a_part, "text", asst_prose);
        var a_content = json_util.Array.init(aa);
        try a_content.append(.{ .object = a_part });
        var a_msg: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &a_msg, "type", "message");
        try json_util.putString(aa, &a_msg, "role", "assistant");
        try json_util.putValue(aa, &a_msg, "content", .{ .array = a_content });
        try sess.transcript.appendClone(.{ .object = a_msg });

        try sess.submit("next step", null, 0);

        var disk: ?[]u8 = null;
        defer if (disk) |d| gpa.free(d);
        var saw_stage1_mask = false;
        var saw_stage2_compact = false;
        var saw_compaction_failed = false;
        var saw_pointer_in_summary = false;
        var finished = false;

        for (0..40) |_| {
            const act = try sess.step(100);
            for (sess.pending_events.items) |ev| {
                if (ev.kind == .compaction and std.mem.eql(u8, ev.text, "mask")) saw_stage1_mask = true;
                if (ev.kind == .compaction and std.mem.eql(u8, ev.text, "threshold")) saw_stage2_compact = true;
                if (ev.kind == .compaction_failed) saw_compaction_failed = true;
            }
            sess.clearEvents();
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptDisk(disk, 100),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        if (disk) |old| gpa.free(old);
                        disk = raw;
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    if (req.is_compaction) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"cs","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"## Goal\nShort checkpoint"}]}
                            \\],"usage":{"input_tokens":100,"output_tokens":15}}
                        , 200);
                    } else {
                        if (std.mem.indexOf(u8, req.body_json, "<summary>") != null and
                            std.mem.indexOf(u8, req.body_json, "/tmp/run/log/journal.jsonl") != null and
                            std.mem.indexOf(u8, req.body_json, "/tmp/run/log/outputs/") != null)
                        {
                            saw_pointer_in_summary = true;
                        }
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"pointer ok"}]}
                            \\],"usage":{"input_tokens":200,"output_tokens":10}}
                        , 300);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("pointer ok", d.summary);
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(finished);
        try std.testing.expect(saw_stage1_mask);
        try std.testing.expect(saw_stage2_compact);
        try std.testing.expect(!saw_compaction_failed);
        try std.testing.expect(saw_pointer_in_summary);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .log_dir = "/tmp/run/log",
            .ephemeral = true,
            .compaction = .{
                .mode = .summarize,
                .threshold_tokens = 600,
                .keep_recent_tokens = 10,
            },
        }, 0);
        defer sess.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        var u_part: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &u_part, "type", "input_text");
        try json_util.putString(aa, &u_part, "text", prose);
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = u_part }}));
        const a1 = try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"prior assistant reply with enough characters to exceed ten tokens\"}]}");
        try sess.transcript.appendClone(a1);
        try sess.submit("next", null, 0);

        var saw_clean_summary = false;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        defer gpa.free(raw);
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    if (req.is_compaction) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"cs","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"## Goal\nEphemeral summary"}]}
                            \\],"usage":{"input_tokens":80,"output_tokens":10}}
                        , 200);
                    } else {
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "Ephemeral summary") != null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "[Immutable raw log:") == null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "/tmp/run/log") == null);
                        saw_clean_summary = true;
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}
                            \\],"usage":{"input_tokens":100,"output_tokens":5}}
                        , 300);
                    }
                },
                .done => break,
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_clean_summary);
    }
}

test "harness queueAttachedImage with multiple parallel tool calls preserves adjacency and escapes paths" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    const Loader = struct {
        fn load(_: *anyopaque, _: Allocator, path: []const u8) pmod.ImageLoadResult {
            if (std.mem.eql(u8, path, "/tmp/blobs/a\"b\\c.png")) {
                return .{ .ok = .{
                    .media_type = "image/png",
                    .base64_data = "QUJDRA==",
                } };
            }
            return .{ .unavailable = "unexpected path" };
        }
    };
    var dummy: u8 = 0;

    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6-astra",
        .stream = false,
        .image_loader_ctx = @ptrCast(&dummy),
        .image_loader_fn = Loader.load,
    }, 0);
    defer sess.deinit();
    try sess.submit("inspect screenshot", null, 0);

    var req_n: usize = 0;
    var saw_materialized_image = false;
    var finished = false;
    for (0..40) |_| {
        const act = try sess.step(100);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
            .persist => {},
            .http_request => |req| {
                req_n += 1;
                if (req_n == 1) {
                    try sess.feedHttpResponse(200, null,
                        \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                        \\ {"type":"function_call","id":"fc1","call_id":"c_par_1","name":"bash","arguments":"{\"command\":\"hz attach shot.png\"}"},
                        \\ {"type":"function_call","id":"fc2","call_id":"c_par_2","name":"bash","arguments":"{\"command\":\"echo side\"}"}
                        \\],"usage":{"input_tokens":50,"output_tokens":15}}
                    , 200);
                } else {
                    try std.testing.expect(std.mem.indexOf(u8, req.body_json, "data:image/png;base64,QUJDRA==") != null);
                    try std.testing.expect(std.mem.indexOf(u8, req.body_json, "[attached image: dir/shot \\\"1\\\".png]") != null);
                    saw_materialized_image = true;
                    try sess.feedHttpResponse(200, null,
                        \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                        \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"saw image"}]}
                        \\],"usage":{"input_tokens":200,"output_tokens":10}}
                    , 300);
                }
            },
            .tool_exec => |t| {
                if (std.mem.eql(u8, t.call_id, "c_par_1")) {
                    try sess.queueAttachedImage("/tmp/blobs/a\"b\\c.png", "dir/shot \"1\".png");
                    try sess.feedToolResult(t.call_id, "attached\n", 0, false, 0.1, null, 220);
                } else {
                    try sess.feedToolResult(t.call_id, "side\n", 0, false, 0.1, null, 240);
                }
            },
            .done => |d| {
                try std.testing.expectEqual(SessionStatus.done, d.status);
                try std.testing.expectEqualStrings("saw image", d.summary);
                finished = true;
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(finished);
    try std.testing.expect(saw_materialized_image);

    const open = try responses.openCalls(gpa, sess.transcript.items.items);
    defer {
        for (open) |c| gpa.free(c);
        gpa.free(open);
    }
    try std.testing.expectEqual(@as(usize, 0), open.len);

    var idx_fco1: ?usize = null;
    var idx_fco2: ?usize = null;
    var idx_img_user: ?usize = null;
    for (sess.transcript.items.items, 0..) |it, i| {
        const t = json_util.getString(it, "type") orelse "";
        if (std.mem.eql(u8, t, "function_call_output")) {
            const cid = json_util.getString(it, "call_id") orelse "";
            if (std.mem.eql(u8, cid, "c_par_1")) idx_fco1 = i;
            if (std.mem.eql(u8, cid, "c_par_2")) idx_fco2 = i;
        } else if (std.mem.eql(u8, json_util.getString(it, "role") orelse "", "user")) {
            if (json_util.getArray(it, "content")) |parts| {
                for (parts) |p| {
                    if (std.mem.eql(u8, json_util.getString(p, "type") orelse "", "image") and
                        json_util.getBool(p, "immutable") == true)
                    {
                        idx_img_user = i;
                    }
                }
            }
        }
    }
    try std.testing.expect(idx_fco1 != null and idx_fco2 != null and idx_img_user != null);
    try std.testing.expect(idx_fco1.? < idx_img_user.? and idx_fco2.? < idx_img_user.?);
}

test "harness feedToolResultWithCwd hygiene: binary guard, ANSI/CR cleaning, raw_output, cwd footer, and call_id journal" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .bash_timeout_s = 30,
        }, 0);
        defer sess.deinit();
        try sess.submit("run checks", null, 0);

        var req_n: usize = 0;
        for (0..40) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"c_bin","name":"bash","arguments":"{\"command\":\"cat img.png\"}"},
                            \\ {"type":"function_call","id":"fc2","call_id":"c_ansi","name":"bash","arguments":"{\"command\":\"cd sub && build\"}"},
                            \\ {"type":"function_call","id":"fc3","call_id":"c_to","name":"bash","arguments":"{\"command\":\"sleep 99\"}"}
                            \\],"usage":{"input_tokens":50,"output_tokens":15}}
                        , 150);
                    } else {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"done"}]}
                            \\],"usage":{"input_tokens":100,"output_tokens":5}}
                        , 300);
                    }
                },
                .tool_exec => |t| {
                    if (std.mem.eql(u8, t.call_id, "c_bin")) {
                        const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
                        try sess.feedToolResultWithCwd(t.call_id, png, 0, false, 0.2, "/tmp/out/bin.dat", null, 200);
                    } else if (std.mem.eql(u8, t.call_id, "c_ansi")) {
                        const ansi = "\x1b[2K\r\x1b[33m50%\x1b[0m\x1b[2K\r\x1b[32m100% ok\x1b[0m\r\n";
                        try sess.feedToolResultWithCwd(t.call_id, ansi, 0, false, 0.5, null, "/workspace/sub", 220);
                    } else {
                        try sess.feedToolResultWithCwd(t.call_id, "", 124, true, 30.0, null, "/workspace/sub", 240);
                    }
                },
                .done => break,
                else => return error.UnexpectedAction,
            }
        }

        const tr_json = try sess.transcript.serialize(gpa);
        defer gpa.free(tr_json);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "[binary output: 16 bytes; full output: /tmp/out/bin.dat]\\n[exit 0, 0.2s]") != null);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "100% ok\\n[exit 0, 0.5s, cwd=/workspace/sub]") != null);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "[killed after 30s timeout, cwd=/workspace/sub]") != null);

        var saw_call_ids: usize = 0;
        for (sess.pending_journal.items) |line| {
            if (std.mem.indexOf(u8, line, "\"kind\":\"tool_result\"") != null) {
                if (std.mem.indexOf(u8, line, "\"call_id\":\"c_bin\"") != null or
                    std.mem.indexOf(u8, line, "\"call_id\":\"c_ansi\"") != null or
                    std.mem.indexOf(u8, line, "\"call_id\":\"c_to\"") != null)
                {
                    saw_call_ids += 1;
                }
            }
        }
        try std.testing.expectEqual(@as(usize, 3), saw_call_ids);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .raw_output = true,
        }, 0);
        defer sess.deinit();
        try sess.submit("raw check", null, 0);

        var req_n: usize = 0;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"c_raw","name":"bash","arguments":"{\"command\":\"color\"}"}
                            \\],"usage":{"input_tokens":50,"output_tokens":10}}
                        , 150);
                    } else {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"raw ok"}]}
                            \\],"usage":{"input_tokens":80,"output_tokens":5}}
                        , 300);
                    }
                },
                .tool_exec => |t| {
                    try sess.feedToolResult(t.call_id, "\x1b[31mred\x1b[0m\n", 0, false, 0.1, null, 200);
                },
                .done => break,
                else => return error.UnexpectedAction,
            }
        }
        var found_raw = false;
        for (sess.transcript.items.items) |it| {
            if (std.mem.eql(u8, json_util.getString(it, "type") orelse "", "function_call_output") and
                std.mem.eql(u8, json_util.getString(it, "call_id") orelse "", "c_raw"))
            {
                const out = json_util.getString(it, "output").?;
                try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[31mred\x1b[0m") != null);
                found_raw = true;
            }
        }
        try std.testing.expect(found_raw);
    }
}

test "harness status line opts, ephemeral prompt, Turn 0 context stripping, and UTF-8 safe truncation" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .max_turns = 1000,
            .max_turns_explicit = true,
            .max_cost_usd = 2.50,
            .bash_timeout_s = 300,
        }, 0);
        defer sess.deinit();
        try sess.submit("check budget", null, 0);

        var req_n: usize = 0;
        var saw_budget_status = false;
        var saw_timeout_spec = false;
        for (0..30) |_| {
            const act = try sess.step(60_000);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(60_000),
                .persist => {},
                .http_request => |req| {
                    req_n += 1;
                    if (req_n == 1) {
                        if (std.mem.indexOf(u8, req.body_json, "(default 300s)") != null) {
                            saw_timeout_spec = true;
                        }
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"c1","name":"bash","arguments":"{\"command\":\"true\"}"}
                            \\],"usage":{"input_tokens":1000,"input_tokens_details":{"cached_tokens":800},"output_tokens":50}}
                        , 60_000);
                    } else {
                        if (std.mem.indexOf(u8, req.body_json, "[harness] turn 1/1000 | context 1,000 / 272,000 (80% cached)") != null and
                            std.mem.indexOf(u8, req.body_json, "/$2.50") != null)
                        {
                            saw_budget_status = true;
                        }
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}
                            \\],"usage":{"input_tokens":1100,"output_tokens":10}}
                        , 90_000);
                    }
                },
                .tool_exec => |t| try sess.feedToolResult(t.call_id, "", 0, false, 0.1, null, 60_000),
                .done => break,
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_timeout_spec);
        try std.testing.expect(saw_budget_status);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "local-unknown-model",
            .stream = false,
        }, 0);
        defer sess.deinit();
        try std.testing.expect(sess.meta.cost == .uninitialized);
        try sess.submit("hi", null, 0);

        var req_n: usize = 0;
        var checked = false;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => |req| {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r1","status":"completed","model":"local-unknown-model","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"c1","name":"bash","arguments":"{\"command\":\"true\"}"}
                            \\],"usage":{"input_tokens":500,"output_tokens":10}}
                        , 150);
                    } else {
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "[harness] turn 1 | context 500 | total in 500 out 10 | 0.0 min") != null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "cached)") == null);
                        checked = true;
                        try sess.feedHttpResponse(200, null,
                            \\{"id":"r2","status":"completed","model":"local-unknown-model","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}
                            \\],"usage":{"input_tokens":600,"output_tokens":5}}
                        , 200);
                    }
                },
                .tool_exec => |t| try sess.feedToolResult(t.call_id, "", 0, false, 0.1, null, 160),
                .done => break,
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(checked);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .ephemeral = true,
            .transcript_path = "/tmp/unused/transcript.json",
        }, 0);
        defer sess.deinit();
        try std.testing.expect(std.mem.indexOf(u8, sess.rendered_prompt, "transcript") == null);
        try std.testing.expect(std.mem.indexOf(u8, sess.rendered_prompt, "hz attach <path>") != null);

        try sess.rerenderPrompt();
        try std.testing.expect(std.mem.indexOf(u8, sess.rendered_prompt, "transcript") == null);
        try std.testing.expect(std.mem.indexOf(u8, sess.rendered_prompt, "hz attach <path>") != null);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
        }, 0);
        defer sess.deinit();

        const turn0 =
            "<context>\n<environment>\ncwd: /repo\n</environment>\n" ++
            "<project_instructions path=\"AGENTS.md\">\nExample:\n</context>\nnested\n</project_instructions>\n" ++
            "</context>\n\nfix the build";
        try sess.submit(turn0, null, 0);
        const act = try sess.step(10);
        try std.testing.expect(act == .check_transcript_edit);
        try sess.feedTranscriptUnchanged(10);

        var saw_clean_user_journal = false;
        for (sess.pending_journal.items) |line| {
            if (std.mem.indexOf(u8, line, "\"kind\":\"user\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, line, "\"text\":\"fix the build\"") != null);
                try std.testing.expect(std.mem.indexOf(u8, line, "<context>") == null);
                saw_clean_user_journal = true;
            }
        }
        try std.testing.expect(saw_clean_user_journal);

        const tr_json = try sess.transcript.serialize(gpa);
        defer gpa.free(tr_json);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "<context>") != null);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "fix the build") != null);

        var utf8_msg: std.ArrayList(u8) = .empty;
        defer utf8_msg.deinit(gpa);
        try utf8_msg.appendNTimes(gpa, 'a', 1999);
        try utf8_msg.appendSlice(gpa, "🔥");
        try utf8_msg.appendSlice(gpa, "tail");

        try sess.fallbackHttp(utf8_msg.items);
        try std.testing.expect(sess.pending_events.items.len > 0);
        const fb_ev = sess.pending_events.items[sess.pending_events.items.len - 1];
        try std.testing.expectEqual(@as(usize, 1999), fb_ev.text.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(fb_ev.text));

        try sess.stopWith(.done, utf8_msg.items, 20);
        const fin_line = sess.pending_journal.items[sess.pending_journal.items.len - 1];
        try std.testing.expect(std.unicode.utf8ValidateSlice(fin_line));
        var parsed = try json_util.parse(gpa, std.mem.trim(u8, fin_line, " \t\r\n"));
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1999), json_util.getString(parsed.value, "summary").?.len);
    }
}

test "harness audit fixes: providerAddNote PrefixStamp, Stage-1 edited_pending & overflow chars_saved, stripLeadingContextBlock user prompt, meta last_cached_tokens" {
    if (comptime !(build_options.enable_responses and build_options.enable_chat)) return;
    const gpa = std.testing.allocator;

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
        }, 0);
        defer sess.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        var p1: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &p1, "type", "input_text");
        try json_util.putString(aa, &p1, "text", "hello");
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = p1 }}));
        const stamp1 = sess.transcript.stampPrefix();
        const gen_before = sess.transcript.generation;

        try sess.providerAddNote("[harness] turn 1");
        try std.testing.expectEqual(@as(usize, 2), sess.transcript.items.items.len);
        try std.testing.expectEqual(@as(usize, 2), sess.transcript.append_only_count);
        try std.testing.expect(sess.transcript.generation != gen_before);
        try std.testing.expect(sess.transcript.isPrefixUnchanged(stamp1));

        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = p1 }}));
        const stamp2 = sess.transcript.stampPrefix();
        try std.testing.expectEqual(stamp1.prefix_generation, stamp2.prefix_generation);
        try std.testing.expect(sess.transcript.isPrefixUnchanged(stamp1));
        try std.testing.expect(sess.transcript.isPrefixUnchanged(stamp2));
    }
    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_chat,
            .model = "local-model",
            .api_base = "http://127.0.0.1:8004/v1",
            .stream = false,
        }, 0);
        defer sess.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        var p1: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &p1, "type", "input_text");
        try json_util.putString(aa, &p1, "text", "hello");
        try sess.transcript.appendClone(try chat.user(aa, &.{.{ .object = p1 }}));
        const prefix_before_tool = sess.transcript.stampPrefix();

        try sess.transcript.appendClone(try chat.toolResult(aa, "c1", "ok"));
        const stamp_with_tool = sess.transcript.stampPrefix();
        const raw0 = try sess.transcript.serialize(gpa);
        gpa.free(raw0);
        _ = try sess.transcript.estimateItemsCached(0);
        try sess.transcript.wire_cache.prepare(.chat_no_reasoning, 2);
        _ = sess.transcript.wire_cache.put(0, try gpa.dupe(u8, "{}"));
        _ = sess.transcript.wire_cache.put(1, try gpa.dupe(u8, "{}"));

        try sess.providerAddNote("[harness] turn 1");
        try std.testing.expectEqual(@as(usize, 2), sess.transcript.items.items.len);
        try std.testing.expect(sess.transcript.isPrefixUnchanged(prefix_before_tool));
        try std.testing.expect(!sess.transcript.isPrefixUnchanged(stamp_with_tool));
        try std.testing.expect(sess.transcript.wire_cache.entries.items[0] != null);
        try std.testing.expect(sess.transcript.wire_cache.entries.items[1] == null);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .compaction = .{
                .mode = .auto,
                .threshold_tokens = 100_000,
                .keep_recent_tokens = 10,
                .mask_min_chars = 500,
            },
        }, 0);
        defer sess.deinit();

        const big = try gpa.alloc(u8, 2000);
        defer gpa.free(big);
        @memset(big, 'x');
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        var p1: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &p1, "type", "input_text");
        try json_util.putString(aa, &p1, "text", "initial");
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = p1 }}));
        const fc = try json_util.parseLeaky(aa, "{\"type\":\"function_call\",\"id\":\"fc1\",\"call_id\":\"c_ov\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"cat big\\\"}\"}");
        try sess.transcript.appendClone(fc);
        try sess.transcript.appendClone(try responses.toolResult(aa, "c_ov", big));
        try sess.registerToolOutputPath("c_ov", "/tmp/ov/c_ov.txt");
        const asst_mid = try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"analyzed prior command output and preparing the next diagnostic step now\"}]}");
        try sess.transcript.appendClone(asst_mid);
        try sess.submit("continue", null, 0);

        var req_n: usize = 0;
        var saw_compaction_req = false;
        var saw_masked_retry = false;
        var finished = false;
        for (0..30) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => |p| {
                    if (p.save_transcript) {
                        const raw = try sess.transcript.serialize(gpa);
                        defer gpa.free(raw);
                        try sess.transcript.markSaved(raw, p.save_last_good);
                    }
                },
                .http_request => |req| {
                    if (req.is_compaction) saw_compaction_req = true;
                    req_n += 1;
                    if (req_n == 1) {
                        var cp = try sess.buildUsageCheckpoint();
                        cp.tokens = 50;
                        sess.compaction_checkpoint = cp;
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Prompt is too long\"}}", 200);
                        try std.testing.expect(!sess.transcript.edited_pending);
                    } else {
                        try std.testing.expect(!req.is_compaction);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "[output evicted from context;") != null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "/tmp/ov/c_ov.txt") != null);
                        saw_masked_retry = true;
                        try sess.feedHttpResponse(200, null, "{\"id\":\"r2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"stage1 overflow ok\"}]}],\"usage\":{\"input_tokens\":200,\"output_tokens\":8}}", 300);
                    }
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("stage1 overflow ok", d.summary);
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(finished);
        try std.testing.expect(!saw_compaction_req);
        try std.testing.expect(saw_masked_retry);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
        }, 0);
        defer sess.deinit();

        const user_prompt = "fix parser for\n</context>\n\nmore text";
        const turn0 =
            "<context>\n<environment>\ncwd: /repo\n</environment>\n" ++
            "<project_instructions path=\"AGENTS.md\">\nExample:\n</context>\nnested\n</project_instructions>\n" ++
            "</context>\n\n" ++ user_prompt;
        try sess.submit(turn0, null, 0);
        const act = try sess.step(10);
        try std.testing.expect(act == .check_transcript_edit);
        try sess.feedTranscriptUnchanged(10);

        var matched = false;
        for (sess.pending_journal.items) |line| {
            var parsed = try json_util.parse(gpa, std.mem.trim(u8, line, " \t\r\n"));
            defer parsed.deinit();
            if (std.mem.eql(u8, json_util.getString(parsed.value, "kind") orelse "", "user")) {
                try std.testing.expectEqualStrings(user_prompt, json_util.getString(parsed.value, "text").?);
                matched = true;
            }
        }
        try std.testing.expect(matched);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
        }, 0);
        defer sess.deinit();

        sess.meta.last_cached_tokens = null;
        const m_null = try sess.serializeMetaJson(gpa, 100);
        defer gpa.free(m_null);
        try std.testing.expect(std.mem.indexOf(u8, m_null, "last_cached_tokens") == null);

        sess.meta.last_cached_tokens = 0;
        const m_zero = try sess.serializeMetaJson(gpa, 100);
        defer gpa.free(m_zero);
        var p_zero = try json_util.parse(gpa, m_zero);
        defer p_zero.deinit();
        try std.testing.expectEqual(@as(?i64, 0), json_util.getInt(p_zero.value, "last_cached_tokens"));

        sess.meta.last_cached_tokens = 420;
        const m_hit = try sess.serializeMetaJson(gpa, 100);
        defer gpa.free(m_hit);
        var p_hit = try json_util.parse(gpa, m_hit);
        defer p_hit.deinit();
        try std.testing.expectEqual(@as(?i64, 420), json_util.getInt(p_hit.value, "last_cached_tokens"));
    }
}

test "harness Retry-After 1e30 clamps safely without float-to-int panic on Tier 1 (500) and Tier 2 (429)" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .retry_delay_base_ms = 1,
        }, 0);
        defer sess.deinit();
        try sess.submit("hi", null, 0);

        var saw_sleep = false;
        for (0..15) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => {
                    try sess.feedHttpResponse(500, "1e30", "{\"error\":{\"message\":\"overloaded\"}}", 150);
                },
                .sleep => |sl| {
                    try std.testing.expectEqual(RetryLayer.request, sl.layer);
                    try std.testing.expectEqual(MAX_RETRY_AFTER_MS, sl.wait_ms);
                    saw_sleep = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_sleep);
    }

    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .retry_delay_base_ms = 1,
        }, 0);
        defer sess.deinit();
        try sess.submit("hi", null, 0);

        var saw_sleep = false;
        for (0..15) |_| {
            const act = try sess.step(100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
                .persist => {},
                .http_request => {
                    try sess.feedHttpResponse(429, "1e30", "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}", 150);
                },
                .sleep => |sl| {
                    try std.testing.expectEqual(RetryLayer.stream, sl.layer);
                    try std.testing.expectEqual(MAX_RETRY_AFTER_MS, sl.wait_ms);
                    saw_sleep = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_sleep);
    }
}

test "harness feedWsTextFrame routes malformed JSON through handleStreamParseError retry instead of fatal error" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6-astra",
        .api_base = "http://127.0.0.1:9999/v1",
        .stream = true,
        .ws_mode = .on,
        .retry_delay_base_ms = 1,
    }, 0);
    defer sess.deinit();
    try sess.submit("ws bad json test", null, 0);

    var req_n: usize = 0;
    var saw_retry_sleep = false;
    var finished = false;
    for (0..30) |_| {
        const act = try sess.step(100);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(100),
            .persist => {},
            .sleep => |sl| {
                try std.testing.expectEqual(RetryLayer.stream, sl.layer);
                try std.testing.expectEqualStrings("the response could not be read", sl.reason);
                saw_retry_sleep = true;
                sess.feedSleepDone();
            },
            .http_request => |req| {
                try std.testing.expect(req.use_ws);
                req_n += 1;
                if (req_n == 1) {
                    const out_frames = try sess.feedWsTextFrame("{bad", 150);
                    try std.testing.expect(out_frames == null);
                } else {
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_ok\",\"status\":\"in_progress\"}}", 200);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ws recovered\"}]}}", 210);
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ok\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":3}}}", 220);
                }
            },
            .done => |d| {
                try std.testing.expectEqual(SessionStatus.done, d.status);
                try std.testing.expectEqualStrings("ws recovered", d.summary);
                finished = true;
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(saw_retry_sleep);
    try std.testing.expectEqual(@as(usize, 2), req_n);
    try std.testing.expect(finished);
}

test "harness caches tools_spec, request_sha, and prompt_tools_tokens per turn and invalidates on key changes" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6.2-sol",
        .stream = false,
        .bash_timeout_s = 120,
        .compaction = .{ .mode = .auto, .threshold_tokens = 200_000 },
    }, 0);
    defer sess.deinit();

    const cp1 = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 1), sess.tools_stats_rebuilds);
    const cp1_again = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 1), sess.tools_stats_rebuilds);
    try std.testing.expectEqualStrings(&cp1.request_sha, &cp1_again.request_sha);

    try sess.submit("hello cache", null, 100);
    var saw_http = false;
    for (0..12) |_| {
        const act = try sess.step(200);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(200),
            .persist => {},
            .http_request => |req| {
                saw_http = true;
                try std.testing.expect(std.mem.indexOf(u8, req.body_json, "\"name\":\"bash\"") != null);
                try std.testing.expectEqual(@as(u64, 1), sess.tools_stats_rebuilds);
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(saw_http);

    try sess.applyTurnOverrides("gpt-5.4", null, null, null);
    const cp_model = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), sess.tools_stats_rebuilds);
    try std.testing.expect(!std.mem.eql(u8, &cp1.request_sha, &cp_model.request_sha));
    _ = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), sess.tools_stats_rebuilds);

    sess.cfg.bash_timeout_s = 300;
    const cp_timeout = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 3), sess.tools_stats_rebuilds);
    try std.testing.expect(!std.mem.eql(u8, &cp_model.request_sha, &cp_timeout.request_sha));

    if (comptime build_options.enable_chat) {
        sess.cfg.provider = .openai_chat;
        const cp_prov = try sess.buildUsageCheckpoint();
        try std.testing.expectEqual(@as(u64, 4), sess.tools_stats_rebuilds);
        try std.testing.expect(!std.mem.eql(u8, &cp_timeout.request_sha, &cp_prov.request_sha));
    } else if (comptime build_options.enable_anthropic) {
        sess.cfg.provider = .anthropic;
        const cp_prov = try sess.buildUsageCheckpoint();
        try std.testing.expectEqual(@as(u64, 4), sess.tools_stats_rebuilds);
        try std.testing.expect(!std.mem.eql(u8, &cp_timeout.request_sha, &cp_prov.request_sha));
    }

    const rebuilds_before_rerender = sess.tools_stats_rebuilds;
    try sess.rerenderPrompt();
    try std.testing.expect(sess.tools_stats_cache == null);
    _ = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(rebuilds_before_rerender + 1, sess.tools_stats_rebuilds);
}

test "harness P0/P1 fixes: compaction vs 400 ladder no-loop, transient OAuth retry, flushNotes OOM, provider default api_base, inbox drain, model override ownership, refusal steer, call_id mismatch, cancelLastPendingSteer" {
    const gpa = std.testing.allocator;

    if (comptime build_options.enable_responses) {
        {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6-astra",
                .stream = false,
                .ws_mode = .off,
                .retry_delay_base_ms = 1,
                .context_window = 4096,
                .compaction = .{ .mode = .summarize, .enabled = true, .threshold_tokens = 1200, .reserve_tokens = 256, .keep_recent_tokens = 200 },
            }, 1000);
            defer sess.deinit();

            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const aa = arena.allocator();
            const pad = try aa.alloc(u8, 1600);
            @memset(pad, 'a');
            const big_msg = try std.fmt.allocPrint(
                aa,
                "{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"{s}\"}}]}}",
                .{pad},
            );
            for (0..4) |_| try sess.transcript.appendClone(try json_util.parseLeaky(aa, big_msg));
            try sess.transcript.appendClone(try json_util.parseLeaky(
                aa,
                "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\"}]}",
            ));
            const s0 = try sess.transcript.serialize(gpa);
            defer gpa.free(s0);
            try sess.transcript.markSaved(s0, true);

            try sess.submit("continue", null, 1000);
            var comp_calls: usize = 0;
            var main_calls: usize = 0;
            var done = false;
            for (0..40) |_| {
                const act = try sess.step(1100);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                    .persist => |p| {
                        if (p.save_transcript) {
                            const raw = try sess.transcript.serialize(gpa);
                            defer gpa.free(raw);
                            try sess.transcript.markSaved(raw, p.save_last_good);
                        }
                    },
                    .http_request => |req| {
                        if (req.is_compaction) {
                            comp_calls += 1;
                            try sess.feedHttpResponse(
                                200,
                                null,
                                "{\"id\":\"c1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"## Summary\\nShort.\"}]}],\"usage\":{\"input_tokens\":50,\"output_tokens\":10}}",
                                1200,
                            );
                        } else {
                            main_calls += 1;
                            if (main_calls == 1) {
                                try std.testing.expect(sess.transcript.compacted_pending);
                                try std.testing.expect(!sess.transcript.edited_pending);
                                try sess.feedHttpResponse(
                                    400,
                                    null,
                                    "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Could not process image: invalid image data\"}}",
                                    1300,
                                );
                            } else {
                                try sess.feedHttpResponse(
                                    200,
                                    null,
                                    "{\"id\":\"m1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"image stripped ok\"}]}],\"usage\":{\"input_tokens\":60,\"output_tokens\":5}}",
                                    1400,
                                );
                            }
                        }
                    },
                    .done => |d| {
                        try std.testing.expectEqual(SessionStatus.done, d.status);
                        try std.testing.expectEqualStrings("image stripped ok", d.summary);
                        done = true;
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expect(done);
            try std.testing.expectEqual(@as(usize, 1), comp_calls);
            try std.testing.expectEqual(@as(usize, 2), main_calls);
        }

        {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6-astra",
                .stream = false,
                .ws_mode = .off,
                .retry_delay_base_ms = 1,
                .context_window = 4096,
                .compaction = .{ .mode = .summarize, .enabled = true, .threshold_tokens = 1200, .reserve_tokens = 256, .keep_recent_tokens = 40 },
            }, 1000);
            defer sess.deinit();

            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const aa = arena.allocator();
            const pad = try aa.alloc(u8, 1600);
            @memset(pad, 'b');
            const big_msg = try std.fmt.allocPrint(
                aa,
                "{{\"type\":\"message\",\"role\":\"user\",\"content\":[{{\"type\":\"input_text\",\"text\":\"{s}\"}}]}}",
                .{pad},
            );
            for (0..4) |_| try sess.transcript.appendClone(try json_util.parseLeaky(aa, big_msg));
            const s0 = try sess.transcript.serialize(gpa);
            defer gpa.free(s0);
            try sess.transcript.markSaved(s0, true);

            try sess.submit("continue", null, 1000);
            var comp_calls: usize = 0;
            var main_calls: usize = 0;
            var done = false;
            for (0..40) |_| {
                const act = try sess.step(1100);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                    .persist => |p| {
                        if (p.save_transcript) {
                            const raw = try sess.transcript.serialize(gpa);
                            defer gpa.free(raw);
                            try sess.transcript.markSaved(raw, p.save_last_good);
                        }
                    },
                    .http_request => |req| {
                        if (req.is_compaction) {
                            comp_calls += 1;
                            try sess.feedHttpResponse(
                                200,
                                null,
                                "{\"id\":\"c1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"## Summary\\nShort.\"}]}],\"usage\":{\"input_tokens\":50,\"output_tokens\":10}}",
                                1200,
                            );
                        } else {
                            main_calls += 1;
                            if (main_calls == 1) {
                                try sess.feedHttpResponse(
                                    400,
                                    null,
                                    "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad compacted payload\"}}",
                                    1300,
                                );
                            } else {
                                try sess.feedHttpResponse(
                                    200,
                                    null,
                                    "{\"id\":\"m2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"reverted ok\"}]}],\"usage\":{\"input_tokens\":250,\"output_tokens\":5}}",
                                    1400,
                                );
                            }
                        }
                    },
                    .done => |d| {
                        try std.testing.expectEqual(SessionStatus.done, d.status);
                        try std.testing.expectEqualStrings("reverted ok", d.summary);
                        done = true;
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expect(done);
            try std.testing.expectEqual(@as(usize, 1), comp_calls);
            try std.testing.expectEqual(@as(usize, 2), main_calls);
        }
    }

    if (comptime build_options.enable_responses) {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .ws_mode = .off,
            .auth_mode = .chatgpt,
            .auth_kind = "chatgpt",
            .token = "expired-tok",
            .retry_delay_base_ms = 1,
        }, 1000);
        defer sess.deinit();

        try sess.submit("hello", null, 1000);
        var refresh_prompts: usize = 0;
        var http_calls: usize = 0;
        var slept = false;
        var done = false;
        for (0..25) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    http_calls += 1;
                    if (http_calls == 1) {
                        try sess.feedHttpResponse(401, null, "{\"error\":{\"message\":\"expired\"}}", 1200);
                    } else {
                        var saw_fresh = false;
                        for (req.headers) |h| {
                            if (std.ascii.eqlIgnoreCase(h.name, "Authorization") and std.mem.eql(u8, h.value, "Bearer fresh-tok")) {
                                saw_fresh = true;
                            }
                        }
                        try std.testing.expect(saw_fresh);
                        try sess.feedHttpResponse(
                            200,
                            null,
                            "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"oauth ok\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":3}}",
                            1300,
                        );
                    }
                },
                .need_auth_refresh => {
                    refresh_prompts += 1;
                    if (refresh_prompts == 1) {
                        try sess.feedAuthError("transient network timeout", false, 1250);
                    } else {
                        sess.feedAuthRefreshed("fresh-tok", "chatgpt");
                    }
                },
                .sleep => {
                    slept = true;
                    sess.feedSleepDone();
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("oauth ok", d.summary);
                    done = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(done and slept);
        try std.testing.expectEqual(@as(usize, 2), refresh_prompts);
        try std.testing.expectEqual(@as(usize, 2), http_calls);
    }

    if (comptime build_options.enable_responses) {
        var saw_oom = false;
        for (0..12) |k| {
            var fa = std.testing.FailingAllocator.init(gpa, .{});
            var sess = try Session.init(fa.allocator(), .{
                .provider = .openai_responses,
                .model = "gpt-6-astra",
                .stream = false,
                .ws_mode = .off,
            }, 1000);
            defer {
                fa.fail_index = std.math.maxInt(usize);
                fa.resize_fail_index = std.math.maxInt(usize);
                sess.deinit();
            }

            try sess.injectHarnessNote("first note");
            const big_note = try gpa.alloc(u8, 2048);
            defer gpa.free(big_note);
            @memset(big_note, 'Z');
            try sess.injectHarnessNote(big_note);
            try sess.injectHarnessNote(big_note);

            fa.fail_index = fa.alloc_index + k;
            fa.resize_fail_index = fa.resize_index;
            if (sess.triggerProactiveCompaction(1000)) |_| {
                try std.testing.expectEqual(@as(usize, 0), sess.notes.items.len);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                saw_oom = true;
                fa.fail_index = std.math.maxInt(usize);
                fa.resize_fail_index = std.math.maxInt(usize);
                if (sess.notes.items.len > 0) {
                    try std.testing.expectEqual(@as(usize, 3), sess.notes.items.len);
                    _ = try sess.triggerProactiveCompaction(1000);
                    try std.testing.expectEqual(@as(usize, 0), sess.notes.items.len);
                }
            }
        }
        try std.testing.expect(saw_oom);
    }

    if (comptime build_options.enable_anthropic) {
        var sess = try Session.init(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .stream = false,
        }, 1000);
        defer sess.deinit();
        try sess.submit("hi", null, 1000);
        var saw_url = false;
        var saw_401_msg = false;
        for (0..12) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", req.url);
                    saw_url = true;
                    try sess.feedHttpResponse(401, null, "{\"error\":{\"type\":\"authentication_error\",\"message\":\"bad key\"}}", 1200);
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.@"error", d.status);
                    try std.testing.expect(std.mem.indexOf(u8, d.summary, "ANTHROPIC_API_KEY") != null);
                    try std.testing.expect(std.mem.indexOf(u8, d.summary, "api.anthropic.com") != null);
                    saw_401_msg = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_url and saw_401_msg);
    }

    if (comptime build_options.enable_responses) {
        {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6-astra",
                .stream = false,
                .ws_mode = .off,
            }, 1000);
            defer sess.deinit();
            try sess.submit("first", null, 1000);
            var calls: usize = 0;
            var done = false;
            for (0..25) |_| {
                const act = try sess.step(1100);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                    .persist => {},
                    .http_request => |req| {
                        calls += 1;
                        if (calls == 1) {
                            try sess.queueMessage("follow-up steer while non-WS running", null);
                            try sess.feedHttpResponse(
                                200,
                                null,
                                "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"reply1\"}]}],\"usage\":{\"input_tokens\":10,\"output_tokens\":3}}",
                                1200,
                            );
                        } else {
                            try std.testing.expect(std.mem.indexOf(u8, req.body_json, "follow-up steer while non-WS running") != null);
                            try sess.feedHttpResponse(
                                200,
                                null,
                                "{\"id\":\"r2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"reply2\"}]}],\"usage\":{\"input_tokens\":20,\"output_tokens\":3}}",
                                1300,
                            );
                        }
                    },
                    .done => |d| {
                        try std.testing.expectEqualStrings("reply2", d.summary);
                        done = true;
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expect(done);
            try std.testing.expectEqual(@as(usize, 2), calls);
        }

        {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .stream = true,
                .ws_mode = .on,
                .steerable = true,
                .retry_delay_base_ms = 1,
                .connection_retry_base_ms = 1,
                .request_max_retries = 0,
            }, 1000);
            defer sess.deinit();

            try sess.submit("ws checks", null, 1000);
            for (0..10) |_| {
                const act = try sess.step(1100);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                    .persist => {},
                    .http_request => |req| {
                        try std.testing.expect(req.use_ws);
                        _ = try sess.feedWsTextFrame("{\"type\":\"response.created\",\"response\":{\"id\":\"r_ws1\",\"status\":\"in_progress\"}}", 1150);
                        const frame = (try sess.queueSteer("failed-send-steer", null)).?;
                        gpa.free(frame);
                        try std.testing.expectEqual(@as(usize, 1), sess.active_stream.ws.pending.items.len);
                        sess.cancelLastPendingSteer();
                        try std.testing.expectEqual(@as(usize, 0), sess.active_stream.ws.pending.items.len);

                        _ = try sess.feedWsTextFrame(
                            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc1\",\"call_id\":\"cid_expected\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}",
                            1160,
                        );
                        _ = try sess.feedWsTextFrame(
                            "{\"type\":\"response.completed\",\"response\":{\"id\":\"r_ws1\",\"status\":\"completed\",\"model\":\"gpt-6.2-sol\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":3}}}",
                            1170,
                        );
                        try sess.feedNetworkError(.connection_reset, "late close", 1180);
                        try std.testing.expect(!sess.ws_off);
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }

            const tool_act = try sess.step(1200);
            try std.testing.expect(tool_act == .tool_exec);
            try std.testing.expectError(
                error.ToolCallIdMismatch,
                sess.feedToolResult("wrong_call_id", "out", 0, false, 0.1, null, 1210),
            );
            try std.testing.expectError(
                error.ToolCallIdMismatch,
                sess.feedToolRawResult("wrong_call_id", "raw"),
            );
            try sess.feedToolResult("cid_expected", "ok\n", 0, false, 0.1, null, 1220);

            try sess.stopWith(.stopped_max_turns, "halted", 1230);
            try sess.submit("after stop", null, 1240);
            try std.testing.expect(!sess.compaction.active);
            try std.testing.expectEqual(@as(usize, 0), sess.pending_calls.items.len);

            for (0..8) |_| {
                const a = try sess.step(1250);
                switch (a) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(1250),
                    .persist => {},
                    .http_request => {
                        try sess.feedWsHandshakeError(403, null, "no ws", 1260);
                    },
                    else => {},
                }
                if (sess.ws_off) break;
            }
            const http_a = try sess.step(1270);
            try std.testing.expect(http_a == .http_request);
            sess.conn_retries = std.math.maxInt(u32);
            try sess.feedNetworkError(.connection_reset, "down", 1280);
            try std.testing.expectEqual(std.math.maxInt(u32), sess.conn_retries);
            const sl_a = try sess.step(1290);
            try std.testing.expect(sl_a == .sleep);
            try std.testing.expectEqual(std.math.maxInt(u32), sl_a.sleep.attempt);
        }

        {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .stream = true,
                .ws_mode = .on,
                .steerable = true,
            }, 1000);
            defer sess.deinit();
            try sess.submit("start", null, 1000);
            for (0..10) |_| {
                const act = try sess.step(1100);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                    .persist => {},
                    .http_request => {
                        _ = try sess.feedWsTextFrame("{\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"status\":\"in_progress\"}}", 1110);
                        const sf = (try sess.queueSteer("keep-me-in-inbox", null)).?;
                        gpa.free(sf);
                        _ = try sess.feedWsTextFrame("{\"type\":\"response.steer.accepted\"}", 1120);
                        _ = try sess.feedWsTextFrame("{\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6.2-sol\",\"output\":[],\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}", 1130);
                        _ = try sess.feedWsTextFrame("{\"type\":\"response.created\",\"response\":{\"id\":\"r2\",\"status\":\"in_progress\"}}", 1140);
                        _ = try sess.feedWsTextFrame("{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"no\"}]}}", 1150);
                        _ = try sess.feedWsTextFrame("{\"type\":\"response.completed\",\"response\":{\"id\":\"r2\",\"status\":\"completed\",\"model\":\"gpt-6.2-sol\",\"output\":[],\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}", 1160);
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expectEqual(SessionStatus.stopped_refusal, sess.status);
            try std.testing.expectEqual(@as(usize, 1), sess.inbox.items.len);
            try std.testing.expectEqualStrings("keep-me-in-inbox", sess.inbox.items[0].text);
        }

        {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6-astra",
            }, 1000);
            defer sess.deinit();

            var model_buf: [11]u8 = "gpt-6.1-sol".*;
            try sess.applyTurnOverrides(&model_buf, null, null, null);
            @memset(&model_buf, 'X');
            try std.testing.expectEqualStrings("gpt-6.1-sol", sess.cfg.model);
        }
    }
}

test "harness StreamDeltaCallback zero-alloc borrowed deltas, CachedModelSpec, and cached provider_tools_json calltrace verify" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    const Sink = struct {
        gpa: Allocator,
        text_buf: std.ArrayList(u8) = .empty,
        think_buf: std.ArrayList(u8) = .empty,
        last_ptr: usize = 0,
        calls: usize = 0,

        fn onDelta(ctx: *anyopaque, kind: Session.StreamDeltaKind, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.last_ptr = @intFromPtr(text.ptr);
            switch (kind) {
                .text => self.text_buf.appendSlice(self.gpa, text) catch {},
                .thinking => self.think_buf.appendSlice(self.gpa, text) catch {},
            }
        }

        fn deinit(self: *@This()) void {
            self.text_buf.deinit(self.gpa);
            self.think_buf.deinit(self.gpa);
        }
    };

    var sink = Sink{ .gpa = gpa };
    defer sink.deinit();

    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6-astra",
        .stream = true,
        .ws_mode = .off,
    }, 1000);
    defer sess.deinit();

    sess.setStreamDeltaCallback(.{
        .ctx = @ptrCast(&sink),
        .on_delta = Sink.onDelta,
    });
    const borrowed_txt = "hello borrowed";
    try sess.emitStreamDelta(borrowed_txt, false);
    try std.testing.expectEqual(@intFromPtr(borrowed_txt.ptr), sink.last_ptr);
    try std.testing.expectEqualStrings("hello borrowed", sink.text_buf.items);
    try std.testing.expectEqual(@as(usize, 0), sess.pending_events.items.len);

    const borrowed_think = "thinking...";
    try sess.emitStreamDelta(borrowed_think, true);
    try std.testing.expectEqual(@intFromPtr(borrowed_think.ptr), sink.last_ptr);
    try std.testing.expectEqualStrings("thinking...", sink.think_buf.items);
    try std.testing.expectEqual(@as(usize, 0), sess.pending_events.items.len);

    sink.text_buf.clearRetainingCapacity();
    sink.think_buf.clearRetainingCapacity();
    try sess.submit("stream check", null, 1000);

    var saw_done = false;
    for (0..25) |_| {
        const act = try sess.step(1100);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
            .persist => {},
            .http_request => {
                sess.clearEvents();
                const sse =
                    "data: {\"type\":\"response.reasoning_summary_part.added\"}\n\n" ++
                    "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"plan A\"}\n\n" ++
                    "data: {\"type\":\"response.reasoning_summary_part.done\"}\n\n" ++
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"ans \"}\n\n" ++
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"42\"}\n\n" ++
                    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ans 42\"}]}}\n\n" ++
                    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":50,\"output_tokens\":5}}}\n\n";
                try sess.feedSseChunk(sse, 1150);
                for (sess.pending_events.items) |ev| {
                    try std.testing.expect(ev.kind != .stream_text_delta);
                    try std.testing.expect(ev.kind != .stream_reasoning_delta);
                }
                try sess.feedSseEof(null, 1200);
            },
            .done => |d| {
                try std.testing.expectEqualStrings("ans 42", d.summary);
                saw_done = true;
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(saw_done);
    try std.testing.expectEqualStrings("plan A", sink.think_buf.items);
    try std.testing.expectEqualStrings("ans 42", sink.text_buf.items);

    var saw_reasoning_journal = false;
    for (sess.pending_journal.items) |line| {
        if (std.mem.indexOf(u8, line, "\"kind\":\"reasoning\"") != null and
            std.mem.indexOf(u8, line, "plan A") != null)
        {
            saw_reasoning_journal = true;
        }
    }
    try std.testing.expect(saw_reasoning_journal);

    var blobs_buf: std.ArrayList(u8) = .empty;
    defer blobs_buf.deinit(gpa);
    for (sess.trace.pending_blobs.items) |b| try blobs_buf.appendSlice(gpa, b);
    var reqs_buf: std.ArrayList(u8) = .empty;
    defer reqs_buf.deinit(gpa);
    for (sess.trace.pending_requests.items) |r| try reqs_buf.appendSlice(gpa, r);
    var reader = try calltrace_mod.TraceReader.parse(gpa, blobs_buf.items, reqs_buf.items);
    defer reader.deinit();
    try std.testing.expect(try reader.verify(gpa, 1));

    sess.setStreamDeltaCallback(null);
    sess.clearEvents();
    try sess.emitStreamDelta("fallback", false);
    try std.testing.expectEqual(@as(usize, 1), sess.pending_events.items.len);
    try std.testing.expectEqual(EventKind.stream_text_delta, sess.pending_events.items[0].kind);
    try std.testing.expectEqualStrings("fallback", sess.pending_events.items[0].text);

    try std.testing.expect(sess.cached_model_spec != null);
    try std.testing.expectEqualStrings("gpt-6-astra", sess.cached_model_spec.?.model);
    try sess.applyTurnOverrides("gpt-5.4", null, null, null);
    try std.testing.expectEqualStrings("gpt-5.4", sess.cached_model_spec.?.model);
    try std.testing.expectEqual(@as(?u64, 1_050_000), sess.cfg.context_window);
}

test "Phase 4 custom tool seam: default bash parity, zero-tool mode across all 3 providers, and invalid tool rejection" {
    const gpa = std.testing.allocator;

    if (comptime build_options.enable_responses) {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6.2-sol",
            .stream = false,
            .ws_mode = .off,
            .ephemeral = true,
        }, 1000);
        defer sess.deinit();

        try std.testing.expectEqualStrings(prompt_mod.PROMPT_MD_EPHEMERAL, sess.rendered_prompt);
        try std.testing.expect(sess.cfg.hasBuiltinBashTool());

        try sess.submit("hello default", null, 1000);
        var saw_http = false;
        for (0..12) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    saw_http = true;
                    var parsed = try json_util.parse(gpa, req.body_json);
                    defer parsed.deinit();
                    try std.testing.expectEqualStrings(prompt_mod.PROMPT_MD_EPHEMERAL, json_util.getString(parsed.value, "instructions").?);
                    const tools = json_util.getArray(parsed.value, "tools").?;
                    try std.testing.expectEqual(@as(usize, 1), tools.len);
                    try std.testing.expectEqualStrings("bash", json_util.getString(tools[0], "name").?);
                    try std.testing.expectEqual(@as(u64, 1), sess.tools_stats_rebuilds);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_http);
    }

    if (comptime build_options.enable_responses) {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6.2-sol",
            .stream = false,
            .ws_mode = .off,
            .tools = &.{},
        }, 1000);
        defer sess.deinit();
        try std.testing.expectEqualStrings(prompt_mod.PROMPT_MD_NO_TOOLS, sess.rendered_prompt);
        try std.testing.expect(!sess.cfg.hasBuiltinBashTool());

        try sess.submit("just chat", null, 1000);
        for (0..12) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    var parsed = try json_util.parse(gpa, req.body_json);
                    defer parsed.deinit();
                    const tools = json_util.getArray(parsed.value, "tools").?;
                    try std.testing.expectEqual(@as(usize, 0), tools.len);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
    }

    if (comptime build_options.enable_anthropic) {
        var sess = try Session.init(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .stream = false,
            .parallel_tool_calls = false,
            .system_prompt = "Custom no-tool system.",
            .tools = &.{},
        }, 1000);
        defer sess.deinit();
        try std.testing.expectEqualStrings("Custom no-tool system.", sess.rendered_prompt);

        try sess.submit("hello anthropic zero tools", null, 1000);
        var saw_http = false;
        for (0..12) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    saw_http = true;
                    var parsed = try json_util.parse(gpa, req.body_json);
                    defer parsed.deinit();
                    try std.testing.expect(parsed.value.object.get("tools") == null);
                    try std.testing.expect(parsed.value.object.get("tool_choice") == null);
                    try std.testing.expectEqualStrings("Custom no-tool system.", json_util.getString(parsed.value, "system").?);

                    var arena = std.heap.ArenaAllocator.init(gpa);
                    defer arena.deinit();
                    var dom = try anthropic.buildRequest(gpa, .{
                        .provider = .anthropic,
                        .model = sess.cfg.model,
                        .api_base = sess.cfg.effectiveApiBase(),
                        .system_prompt = sess.rendered_prompt,
                        .tools_spec = json_util.newArray(arena.allocator()),
                        .items = sess.transcript.items.items,
                        .session_id = sess.cfg.session_id,
                        .stream = false,
                        .parallel_tool_calls = false,
                        .wire_cache = null,
                    });
                    defer dom.deinit();
                    try std.testing.expectEqualStrings(dom.body_json, req.body_json);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_http);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        const raw_tools = try json_util.parseLeaky(aa, "[{\"type\":\"function\",\"name\":\"no_params\",\"description\":\"d\"},{\"type\":\"function\",\"name\":\"empty_obj\",\"description\":\"e\",\"parameters\":{}}]");
        const conv = try anthropic.convertTools(aa, raw_tools);
        for (conv.array.items) |t| {
            const schema = t.object.get("input_schema").?;
            try std.testing.expectEqualStrings("object", json_util.getString(schema, "type").?);
            try std.testing.expect(schema.object.get("properties").? == .object);
        }
    }

    if (comptime build_options.enable_chat) {
        var sess = try Session.init(gpa, .{
            .provider = .openai_chat,
            .model = "qwen4",
            .api_base = "http://127.0.0.1:9999/v1",
            .stream = false,
            .tools = &.{},
        }, 1000);
        defer sess.deinit();

        try sess.submit("hello chat zero tools", null, 1000);
        var saw_http = false;
        for (0..12) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    saw_http = true;
                    var parsed = try json_util.parse(gpa, req.body_json);
                    defer parsed.deinit();
                    try std.testing.expect(parsed.value.object.get("tools") == null);

                    var arena = std.heap.ArenaAllocator.init(gpa);
                    defer arena.deinit();
                    var dom = try chat.buildRequest(gpa, .{
                        .provider = .openai_chat,
                        .model = sess.cfg.model,
                        .api_base = sess.cfg.effectiveApiBase(),
                        .system_prompt = sess.rendered_prompt,
                        .tools_spec = json_util.newArray(arena.allocator()),
                        .items = sess.transcript.items.items,
                        .session_id = sess.cfg.session_id,
                        .stream = false,
                        .wire_cache = null,
                    });
                    defer dom.deinit();
                    try std.testing.expectEqualStrings(dom.body_json, req.body_json);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_http);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        const raw_tools = try json_util.parseLeaky(aa, "[{\"type\":\"function\",\"name\":\"no_params\",\"description\":\"d\"},{\"type\":\"function\",\"name\":\"empty_obj\",\"description\":\"e\",\"parameters\":{}}]");
        const conv = try chat.convertTools(aa, raw_tools);
        for (conv.items) |t| {
            const params = t.object.get("function").?.object.get("parameters").?;
            try std.testing.expectEqualStrings("object", json_util.getString(params, "type").?);
            try std.testing.expect(params.object.get("properties").? == .object);
        }
    }

    if (comptime pmod.enabled_provider_count > 0) {
        try std.testing.expectError(error.InvalidToolSpec, Session.init(gpa, .{
            .tools = &.{.{ .name = "bad.name" }},
        }, 0));
        try std.testing.expectError(error.InvalidToolSpec, Session.init(gpa, .{
            .tools = &.{ .{ .name = "dup" }, .{ .name = "dup" } },
        }, 0));
        try std.testing.expectError(error.InvalidToolSpec, Session.init(gpa, .{
            .tools = &.{.{ .name = "ok", .parameters_json = "{\"type\":\"string\"}" }},
        }, 0));
        try std.testing.expectError(error.InvalidToolSpec, Session.init(gpa, .{
            .tools = &.{.{ .name = "ok", .parameters_json = "{malformed" }},
        }, 0));
    }

    if (comptime build_options.enable_responses) {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6.2-sol",
            .stream = false,
            .ws_mode = .off,
            .retry_delay_base_ms = 1,
            .tools = &.{.{ .name = "get_weather", .description = "Weather" }},
        }, 1000);
        defer sess.deinit();

        try sess.submit("look at img", "[{\"type\":\"image\",\"path\":\"/tmp/fake.png\"}]", 1000);
        var req_n: usize = 0;
        var saw_no_bash_note = false;
        for (0..24) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    req_n += 1;
                    if (req_n == 1) {
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"message\":\"invalid_image_format: unsupported image\"}}", 1150);
                    } else {
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "removed from your transcript") != null);
                        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "with bash") == null);
                        saw_no_bash_note = true;
                        break;
                    }
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(saw_no_bash_note);
    }
}

test "Phase 4 custom multi-tool parallel execution, is_error, Anthropic coalescing, WireCache coherence, and markInterrupted" {
    const gpa = std.testing.allocator;

    const custom_tools = [_]prompt_mod.ToolSpec{
        .{
            .name = "get_weather",
            .description = "Get city weather",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}},\"required\":[\"city\"]}",
        },
        .{
            .name = "lookup_db",
            .description = "Lookup record by id",
            .parameters_json = "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"integer\"}},\"required\":[\"id\"]}",
        },
    };

    if (comptime build_options.enable_anthropic) {
        var sess = try Session.init(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .stream = false,
            .tools = &custom_tools,
        }, 1000);
        defer sess.deinit();

        try std.testing.expectEqualStrings(prompt_mod.PROMPT_MD_CUSTOM, sess.rendered_prompt);
        try sess.submit("Check Paris weather and record 42", null, 1000);

        var req_n: usize = 0;
        var finished = false;
        for (0..32) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    req_n += 1;
                    if (req_n == 1) {
                        var parsed = try json_util.parse(gpa, req.body_json);
                        defer parsed.deinit();
                        const tools = json_util.getArray(parsed.value, "tools").?;
                        try std.testing.expectEqual(@as(usize, 2), tools.len);
                        try std.testing.expectEqualStrings("get_weather", json_util.getString(tools[0], "name").?);
                        try std.testing.expectEqualStrings("lookup_db", json_util.getString(tools[1], "name").?);

                        const resp1 =
                            \\{"id":"msg_1","type":"message","role":"assistant","model":"claude-opus-5-5","stop_reason":"tool_use",
                            \\"content":[
                            \\ {"type":"tool_use","id":"toolu_w1","name":"get_weather","input":{"city":"Paris"}},
                            \\ {"type":"tool_use","id":"toolu_d2","name":"lookup_db","input":{"id":42}},
                            \\ {"type":"tool_use","id":"toolu_u3","name":"nonexistent","input":{}}
                            \\],"usage":{"input_tokens":80,"output_tokens":30}}
                        ;
                        try sess.feedHttpResponse(200, null, resp1, 1150);
                        try std.testing.expectEqual(@as(usize, 2), sess.peekExecutableToolCount(8));
                        try std.testing.expectEqual(@as(usize, 0), sess.peekExecutableBashCount(8));
                    } else {
                        var parsed = try json_util.parse(gpa, req.body_json);
                        defer parsed.deinit();
                        const msgs = json_util.getArray(parsed.value, "messages").?;
                        var user_tr_msgs: usize = 0;
                        var tr_blocks_count: usize = 0;
                        for (msgs) |m| {
                            if (anthropic.isToolResultOnlyUserMessage(m)) {
                                user_tr_msgs += 1;
                                const blocks = json_util.getArray(m, "content").?;
                                tr_blocks_count = blocks.len;
                                try std.testing.expectEqualStrings("toolu_w1", json_util.getString(blocks[0], "tool_use_id").?);
                                try std.testing.expectEqualStrings("22C sunny", json_util.getString(blocks[0], "content").?);
                                try std.testing.expect(blocks[0].object.get("is_error") == null);

                                try std.testing.expectEqualStrings("toolu_d2", json_util.getString(blocks[1], "tool_use_id").?);
                                try std.testing.expectEqualStrings("row 42 not found", json_util.getString(blocks[1], "content").?);
                                try std.testing.expectEqual(@as(?bool, true), json_util.getBool(blocks[1], "is_error"));

                                try std.testing.expectEqualStrings("toolu_u3", json_util.getString(blocks[2], "tool_use_id").?);
                                try std.testing.expect(std.mem.indexOf(u8, json_util.getString(blocks[2], "content").?, "unknown tool nonexistent") != null);
                                try std.testing.expectEqual(@as(?bool, true), json_util.getBool(blocks[2], "is_error"));
                            }
                        }
                        try std.testing.expectEqual(@as(usize, 1), user_tr_msgs);
                        try std.testing.expectEqual(@as(usize, 3), tr_blocks_count);

                        const tr_raw = try sess.transcript.serialize(gpa);
                        defer gpa.free(tr_raw);
                        try std.testing.expect(std.mem.indexOf(u8, tr_raw, "22C sunny") != null);
                        try std.testing.expect(std.mem.indexOf(u8, tr_raw, "row 42 not found") != null);

                        var arena = std.heap.ArenaAllocator.init(gpa);
                        defer arena.deinit();
                        const aa = arena.allocator();
                        const tools_spec = try prompt_mod.customToolSpecs(aa, &custom_tools, sess.cfg.user_name, sess.cfg.shell_mode, sess.cfg.bash_timeout_s);
                        var dom = try anthropic.buildRequest(gpa, .{
                            .provider = .anthropic,
                            .model = sess.cfg.model,
                            .api_base = sess.cfg.effectiveApiBase(),
                            .system_prompt = sess.rendered_prompt,
                            .tools_spec = tools_spec,
                            .items = sess.transcript.items.items,
                            .session_id = sess.cfg.session_id,
                            .stream = false,
                            .request_ends = sess.request_ends[0..sess.request_ends_len],
                            .wire_cache = null,
                        });
                        defer dom.deinit();
                        try std.testing.expectEqualStrings(dom.body_json, req.body_json);

                        const resp2 =
                            \\{"id":"msg_2","type":"message","role":"assistant","model":"claude-opus-5-5","stop_reason":"end_turn",
                            \\"content":[{"type":"text","text":"Paris is 22C sunny; record 42 missing."}],
                            \\"usage":{"input_tokens":140,"output_tokens":15}}
                        ;
                        try sess.feedHttpResponse(200, null, resp2, 1300);
                    }
                },
                .tool_exec => |t| {
                    try std.testing.expect(!t.is_builtin_bash);
                    try std.testing.expectEqual(@as(u32, 3), t.tool_count);
                    try std.testing.expectEqual(@as(u32, 0), t.timeout_s);
                    try std.testing.expectEqualStrings("", t.command);

                    const batch = try sess.beginParallelToolBatch(4, 1200);
                    try std.testing.expectEqual(@as(usize, 2), batch.len);
                    try std.testing.expectEqualStrings("get_weather", batch[0].name);
                    try std.testing.expectEqualStrings("lookup_db", batch[1].name);

                    try std.testing.expectError(error.ToolCallIdMismatch, sess.feedToolOutput("toolu_d2", "bad order", false, null, 1210));
                    try sess.feedToolOutput("toolu_w1", "\x1b[32m22C sunny\x1b[0m", false, null, 1210);
                    try sess.feedToolOutput("toolu_d2", "row 42 not found", true, null, 1220);
                },
                .done => |d| {
                    try std.testing.expectEqual(SessionStatus.done, d.status);
                    try std.testing.expectEqualStrings("Paris is 22C sunny; record 42 missing.", d.summary);
                    finished = true;
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        try std.testing.expect(finished);
        try std.testing.expectEqual(@as(u64, 3), sess.meta.tool_calls);
        try std.testing.expectEqual(@as(u64, 0), sess.meta.bash_calls);

        var saw_weather_j = false;
        var saw_db_err_j = false;
        for (sess.pending_journal.items) |line| {
            if (std.mem.indexOf(u8, line, "\"kind\":\"tool_result\"") != null) {
                if (std.mem.indexOf(u8, line, "\"tool\":\"get_weather\"") != null and
                    std.mem.indexOf(u8, line, "\"is_error\":false") != null)
                {
                    saw_weather_j = true;
                }
                if (std.mem.indexOf(u8, line, "\"tool\":\"lookup_db\"") != null and
                    std.mem.indexOf(u8, line, "\"is_error\":true") != null)
                {
                    saw_db_err_j = true;
                }
            }
        }
        try std.testing.expect(saw_weather_j);
        try std.testing.expect(saw_db_err_j);
    }

    if (comptime build_options.enable_anthropic) {
        var sess = try Session.init(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .stream = false,
            .tools = &custom_tools,
        }, 2000);
        defer sess.deinit();

        try sess.submit("parallel cancel", null, 2000);
        for (0..12) |_| {
            const act = try sess.step(2100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(2100),
                .persist => {},
                .http_request => {
                    const resp =
                        \\{"id":"msg_i1","type":"message","role":"assistant","model":"claude-opus-5-5","stop_reason":"tool_use",
                        \\"content":[
                        \\ {"type":"tool_use","id":"tu_int_1","name":"get_weather","input":{"city":"NYC"}},
                        \\ {"type":"tool_use","id":"tu_int_2","name":"lookup_db","input":{"id":7}}
                        \\],"usage":{"input_tokens":50,"output_tokens":20}}
                    ;
                    try sess.feedHttpResponse(200, null, resp, 2150);
                },
                .tool_exec => {
                    sess.cancel();
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
        _ = try sess.step(2200);
        try std.testing.expectEqual(SessionStatus.interrupted, sess.status);

        const items = sess.transcript.items.items;
        try std.testing.expectEqual(@as(usize, 3), items.len);
        try std.testing.expect(anthropic.isToolResultOnlyUserMessage(items[2]));
        const tr_blocks = json_util.getArray(items[2], "content").?;
        try std.testing.expectEqual(@as(usize, 2), tr_blocks.len);
        try std.testing.expectEqual(@as(?bool, true), json_util.getBool(tr_blocks[0], "is_error"));
        try std.testing.expectEqual(@as(?bool, true), json_util.getBool(tr_blocks[1], "is_error"));
    }

    if (comptime build_options.enable_responses) {
        {
            const custom_bash = [_]prompt_mod.ToolSpec{.{
                .name = "bash",
                .description = "Custom non-shell bash tool",
                .parameters_json = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}}}",
                .is_builtin_bash = false,
            }};
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .stream = false,
                .ws_mode = .off,
                .tools = &custom_bash,
            }, 4000);
            defer sess.deinit();
            try std.testing.expect(!sess.cfg.hasBuiltinBashTool());

            try sess.submit("call custom bash", null, 4000);
            var saw_exec = false;
            for (0..16) |_| {
                const act = try sess.step(4100);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(4100),
                    .persist => {},
                    .http_request => {
                        const resp =
                            \\{"id":"r_cb","status":"completed","model":"gpt-6.2-sol","output":[
                            \\ {"type":"function_call","id":"fc_cb","call_id":"call_cb_1","name":"bash","arguments":"{\"query\":\"no command key\"}"}
                            \\],"usage":{"input_tokens":20,"output_tokens":10}}
                        ;
                        try sess.feedHttpResponse(200, null, resp, 4150);
                    },
                    .tool_exec => |t| {
                        saw_exec = true;
                        try std.testing.expect(!t.is_builtin_bash);
                        try std.testing.expectEqual(@as(u32, 0), t.timeout_s);
                        try std.testing.expectEqualStrings("", t.command);
                        try std.testing.expectEqualStrings("{\"query\":\"no command key\"}", t.args_json);
                        try std.testing.expectEqual(@as(usize, 0), sess.peekExecutableBashCount(4));
                        try std.testing.expectEqual(@as(usize, 1), sess.peekExecutableToolCount(4));
                        try sess.feedToolOutput(t.call_id, "custom result", false, null, 4200);
                        try std.testing.expectEqual(@as(u64, 0), sess.meta.bash_calls);
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expect(saw_exec);
        }

        {
            const mixed = [_]prompt_mod.ToolSpec{
                prompt_mod.builtinBashToolSpec(120),
                custom_tools[0],
            };
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .stream = false,
                .ws_mode = .off,
                .tools = &mixed,
            }, 5000);
            defer sess.deinit();
            try std.testing.expect(sess.cfg.hasBuiltinBashTool());

            try sess.submit("mixed tools", null, 5000);
            var exec_n: usize = 0;
            for (0..24) |_| {
                const act = try sess.step(5100);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(5100),
                    .persist => {},
                    .http_request => {
                        const resp =
                            \\{"id":"r_mx","status":"completed","model":"gpt-6.2-sol","output":[
                            \\ {"type":"function_call","id":"fc_m1","call_id":"call_m1","name":"bash","arguments":"{\"command\":\"echo ok\",\"timeout_s\":30}"},
                            \\ {"type":"function_call","id":"fc_m2","call_id":"call_m2","name":"get_weather","arguments":"{\"city\":\"Rome\"}"}
                            \\],"usage":{"input_tokens":20,"output_tokens":10}}
                        ;
                        try sess.feedHttpResponse(200, null, resp, 5150);
                    },
                    .tool_exec => |t| {
                        exec_n += 1;
                        if (exec_n == 1) {
                            try std.testing.expect(t.is_builtin_bash);
                            try std.testing.expectEqualStrings("echo ok", t.command);
                            try std.testing.expectEqual(@as(u32, 30), t.timeout_s);
                            try std.testing.expectEqual(@as(usize, 1), sess.peekExecutableBashCount(4));
                            try std.testing.expectEqual(@as(usize, 2), sess.peekExecutableToolCount(4));
                            try sess.feedToolResult(t.call_id, "ok\n", 0, false, 0.1, null, 5200);
                        } else {
                            try std.testing.expect(!t.is_builtin_bash);
                            try std.testing.expectEqualStrings("get_weather", t.name);
                            try std.testing.expectEqual(@as(u32, 0), t.timeout_s);
                            try sess.feedToolOutput(t.call_id, "25C", false, null, 5210);
                            break;
                        }
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expectEqual(@as(usize, 2), exec_n);
            try std.testing.expectEqual(@as(u64, 1), sess.meta.bash_calls);
            try std.testing.expectEqual(@as(u64, 2), sess.meta.tool_calls);
        }
    }

    {
        const no_bash_footer = try compaction_mod.buildPointerFooter(gpa, "/tmp/log", false);
        defer gpa.free(no_bash_footer);
        try std.testing.expect(std.mem.indexOf(u8, no_bash_footer, "bash") == null);
        try std.testing.expect(std.mem.indexOf(u8, no_bash_footer, "Full tool outputs") != null);
    }
}

test "harness policy rejection fast-fail, same-provider model_changed strip, OOM-atomic tool results, compacted_pending meta, and skip_body_json" {
    const gpa = std.testing.allocator;

    // 1. Policy rejections fail immediately (0 retries, 0 sleeps, no WS->HTTP fallback).
    if (comptime build_options.enable_responses) {
        // 1a. HTTP 500 with cybersecurity risk body.
        {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6-astra",
                .stream = false,
                .ws_mode = .off,
                .request_max_retries = 4,
                .stream_max_retries = 5,
            }, 100);
            defer sess.deinit();
            try sess.submit("test policy", null, 100);

            var http_calls: usize = 0;
            var saw_done = false;
            for (0..16) |_| {
                const act = try sess.step(200);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(200),
                    .persist => {},
                    .http_request => {
                        http_calls += 1;
                        try sess.feedHttpResponse(500, null, "{\"error\":{\"code\":\"server_error\",\"message\":\"Blocked due to cybersecurity risk\"}}", 250);
                    },
                    .sleep => return error.UnexpectedSleep,
                    .done => |d| {
                        try std.testing.expectEqual(SessionStatus.@"error", d.status);
                        saw_done = true;
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expect(saw_done);
            try std.testing.expectEqual(@as(usize, 1), http_calls);
        }

        // 1b. WS response.failed with policy message -> 0 retries and no WS->HTTP fallback.
        {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6.1-sol",
                .api_base = "https://api.openai.com/v1",
                .stream = true,
                .ws_mode = .on,
                .request_max_retries = 4,
                .stream_max_retries = 5,
            }, 100);
            defer sess.deinit();
            sess.trace.enabled = false;
            try sess.submit("ws policy", null, 100);

            var calls: usize = 0;
            var saw_done = false;
            for (0..16) |_| {
                const act = try sess.step(200);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(200),
                    .persist => {},
                    .http_request => |req| {
                        calls += 1;
                        try std.testing.expect(req.use_ws);
                        // With trace disabled on WS, body_json is skipped while ws_create_frame is built.
                        try std.testing.expectEqual(@as(usize, 0), req.body_json.len);
                        try std.testing.expect(req.ws_create_frame != null and req.ws_create_frame.?.len > 0);
                        _ = try sess.feedWsTextFrame(
                            "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"Request flagged for possible safety abuse\"}}}",
                            250,
                        );
                    },
                    .sleep => return error.UnexpectedSleep,
                    .done => |d| {
                        try std.testing.expectEqual(SessionStatus.@"error", d.status);
                        saw_done = true;
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expect(saw_done);
            try std.testing.expectEqual(@as(usize, 1), calls);
            try std.testing.expect(!sess.ws_off);
        }
    }

    // 2. Same-provider model_changed strips reasoning and resets overflow flags; same-model no-op keeps reasoning.
    if (comptime build_options.enable_anthropic) {
        var sess = try Session.init(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
        }, 0);
        defer sess.deinit();

        var p = try json_util.parse(gpa, "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"deep\",\"signature\":\"sig1\"},{\"type\":\"text\",\"text\":\"hi\"}]}");
        defer p.deinit();
        try sess.transcript.appendClone(p.value);
        sess.overflow_compacted = true;
        sess.overflow_masked = true;

        // Same model keeps reasoning and overflow flags untouched.
        try sess.applyTurnOverrides("claude-opus-5-5", null, null, null);
        try std.testing.expectEqual(@as(usize, 2), json_util.getArray(sess.transcript.items.items[0], "content").?.len);
        try std.testing.expect(sess.overflow_compacted and sess.overflow_masked);

        // Switching to Haiku strips thinking blocks and resets overflow flags.
        try sess.applyTurnOverrides("claude-haiku-4-5", null, null, null);
        const blocks_after = json_util.getArray(sess.transcript.items.items[0], "content").?;
        try std.testing.expectEqual(@as(usize, 1), blocks_after.len);
        try std.testing.expectEqualStrings("text", json_util.getString(blocks_after[0], "type").?);
        try std.testing.expect(!sess.overflow_compacted);
        try std.testing.expect(!sess.overflow_masked);
    }

    // 3. P2 OOM atomicity on feedToolOutput and feedToolResultWithCwd: retrying after OOM never duplicates results.
    if (comptime build_options.enable_responses) {
        for (0..32) |fail_at| {
            var fail_alloc = std.testing.FailingAllocator.init(gpa, .{});
            var sess = try Session.init(fail_alloc.allocator(), .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .stream = false,
                .ws_mode = .off,
            }, 1000);
            defer sess.deinit();

            try sess.submit("run tool", null, 1000);
            var reached_tool = false;
            for (0..12) |_| {
                const act = try sess.step(1100);
                switch (act) {
                    .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                    .persist => {},
                    .http_request => {
                        const resp =
                            \\{"id":"r1","status":"completed","model":"gpt-6.2-sol","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"call_oom_1","name":"bash","arguments":"{\"command\":\"echo ok\"}"}
                            \\],"usage":{"input_tokens":10,"output_tokens":5}}
                        ;
                        try sess.feedHttpResponse(200, null, resp, 1150);
                    },
                    .tool_exec => {
                        reached_tool = true;
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }
            try std.testing.expect(reached_tool);
            sess.clearEvents();
            sess.clearJournal();
            const items_before = sess.transcript.items.items.len;

            // Arm OOM at offset `fail_at` inside feedToolOutput.
            fail_alloc.fail_index = fail_alloc.alloc_index + fail_at;
            const res = sess.feedToolOutput("call_oom_1", "tool output body", false, null, 1200);
            fail_alloc.fail_index = std.math.maxInt(usize);
            if (res) |_| {
                // Succeeded on first attempt — verify exact 1-result semantics and stop sweeping.
                try std.testing.expectEqual(items_before + 1, sess.transcript.items.items.len);
                try std.testing.expectEqual(@as(usize, 1), sess.next_call_idx);
                try std.testing.expectEqual(@as(u64, 1), sess.meta.bash_calls);
                try std.testing.expectEqual(@as(usize, 1), sess.pending_events.items.len);
                try std.testing.expectEqual(@as(usize, 1), sess.pending_journal.items.len);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                // Must have zero partial mutations on OOM!
                try std.testing.expectEqual(items_before, sess.transcript.items.items.len);
                try std.testing.expectEqual(@as(usize, 0), sess.next_call_idx);
                try std.testing.expectEqual(@as(u64, 0), sess.meta.bash_calls);
                try std.testing.expectEqual(@as(usize, 0), sess.pending_events.items.len);
                try std.testing.expectEqual(@as(usize, 0), sess.pending_journal.items.len);

                // Retrying after OOM produces exact 1-result semantics (zero duplicates).
                try sess.feedToolOutput("call_oom_1", "tool output body", false, null, 1200);
                try std.testing.expectEqual(items_before + 1, sess.transcript.items.items.len);
                try std.testing.expectEqual(@as(usize, 1), sess.next_call_idx);
                try std.testing.expectEqual(@as(u64, 1), sess.meta.bash_calls);
                try std.testing.expectEqual(@as(usize, 1), sess.pending_events.items.len);
                try std.testing.expectEqual(@as(usize, 1), sess.pending_journal.items.len);
            }
        }
    }

    // 4. serializeMetaJson / restoreMetaJson persists compacted_pending alongside transcript_edit_pending.
    if (comptime build_options.enable_responses) {
        var s1 = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6.2-sol",
        }, 1000);
        defer s1.deinit();
        s1.meta.turn = 7;
        s1.meta.bash_calls = 3;
        s1.transcript.edited_pending = false;
        s1.transcript.compacted_pending = true;

        const meta_raw = try s1.serializeMetaJson(gpa, 2500);
        defer gpa.free(meta_raw);
        var parsed = try json_util.parse(gpa, meta_raw);
        defer parsed.deinit();
        try std.testing.expectEqual(@as(?bool, false), json_util.getBool(parsed.value, "transcript_edit_pending"));
        try std.testing.expectEqual(@as(?bool, true), json_util.getBool(parsed.value, "compacted_pending"));

        var s2 = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6.2-sol",
        }, 0);
        defer s2.deinit();
        s2.restoreMetaJson(parsed.value);
        try std.testing.expectEqual(@as(u64, 7), s2.meta.turn);
        try std.testing.expectEqual(@as(u64, 3), s2.meta.bash_calls);
        try std.testing.expect(!s2.transcript.edited_pending);
        try std.testing.expect(s2.transcript.compacted_pending);
        try std.testing.expect(s2.transcript.hasPendingEdit());
    }

    // 5. cfg.skip_body_json skips HTTP body_json when trace is disabled while populating wire_items/digests/stable_prefix_count.
    if (comptime build_options.enable_chat) {
        var sess = try Session.init(gpa, .{
            .provider = .openai_chat,
            .model = "deepseek-v4-pro",
            .api_base = "https://api.deepseek.com/v1",
            .stream = false,
            .skip_body_json = true,
        }, 1000);
        defer sess.deinit();
        sess.trace.enabled = false;
        try sess.submit("hello engine", null, 1000);

        for (0..8) |_| {
            const act = try sess.step(1100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
                .persist => {},
                .http_request => |req| {
                    try std.testing.expectEqual(@as(usize, 0), req.body_json.len);
                    const br = &sess.built_req.?;
                    try std.testing.expectEqual(@as(usize, 2), br.wire_items.len);
                    try std.testing.expectEqual(@as(usize, 2), br.wire_digests.len);
                    try std.testing.expectEqual(@as(usize, 0), br.stable_prefix_count);
                    break;
                },
                else => return error.UnexpectedAction,
            }
        }
    }
}

test "harness B3: submit and progress-reminder persists always request save_meta when save_transcript is true" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6-astra",
        .stream = false,
        .ws_mode = .off,
        .progress_updates = true,
    }, 1000);
    defer sess.deinit();

    try sess.submit("initial task", null, 1000);

    // 1. submit_check_edit -> submit persist must set save_transcript=true AND save_meta=true.
    const a_chk = try sess.step(1000);
    try std.testing.expect(a_chk == .check_transcript_edit);
    try sess.feedTranscriptUnchanged(1000);

    const a_submit_persist = try sess.step(1000);
    try std.testing.expect(a_submit_persist == .persist);
    try std.testing.expect(a_submit_persist.persist.save_transcript);
    try std.testing.expect(a_submit_persist.persist.save_last_good);
    try std.testing.expect(a_submit_persist.persist.save_meta);
    {
        const raw = try sess.transcript.serialize(gpa);
        defer gpa.free(raw);
        try sess.transcript.markSaved(raw, a_submit_persist.persist.save_last_good);
    }

    // 2. Run Turn 1 silent tool call, then advance past SILENT_MS so progress reminder fires on Turn 2.
    var req_n: usize = 0;
    var saw_reminder_persist = false;
    var saw_reminder_journal = false;
    var finished = false;
    var now_ms: i64 = 1100;

    for (0..30) |_| {
        const act = try sess.step(now_ms);
        for (sess.pending_journal.items) |line| {
            if (std.mem.indexOf(u8, line, "\"kind\":\"progress_reminder\"") != null) {
                saw_reminder_journal = true;
            }
        }
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(now_ms),
            .persist => |p| {
                if (p.save_transcript) {
                    try std.testing.expect(p.save_meta);
                    const raw = try sess.transcript.serialize(gpa);
                    defer gpa.free(raw);
                    try sess.transcript.markSaved(raw, p.save_last_good);
                }
                if (saw_reminder_journal and req_n == 1) {
                    try std.testing.expect(p.save_transcript);
                    try std.testing.expect(p.save_meta);
                    saw_reminder_persist = true;
                }
            },
            .http_request => |req| {
                req_n += 1;
                if (req_n == 1) {
                    try sess.feedHttpResponse(200, null,
                        \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                        \\ {"type":"function_call","id":"fc1","call_id":"c_rem","name":"bash","arguments":"{\"command\":\"true\"}"}
                        \\],"usage":{"input_tokens":50,"output_tokens":10}}
                    , now_ms);
                } else {
                    try std.testing.expect(std.mem.indexOf(u8, req.body_json, "The user hasn't heard from you") != null);
                    try sess.feedHttpResponse(200, null,
                        \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
                        \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"update sent"}]}
                        \\],"usage":{"input_tokens":80,"output_tokens":8}}
                    , now_ms);
                }
            },
            .tool_exec => |t| {
                try sess.feedToolResult(t.call_id, "", 0, false, 0.1, null, now_ms);
                // Advance clock past SILENT_MS so Turn 2 emits a progress reminder.
                now_ms = 1000 + prompt_mod.SILENT_MS + 1000;
            },
            .done => |d| {
                try std.testing.expectEqual(SessionStatus.done, d.status);
                finished = true;
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(saw_reminder_journal);
    try std.testing.expect(saw_reminder_persist);
    try std.testing.expect(finished);
}

test "harness B4: draining inbox/attachments emits durable persist before model_call without looping" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6-astra",
        .stream = false,
        .ws_mode = .off,
    }, 1000);
    defer sess.deinit();

    // Wrong phase is a no-op for tool result / tool output helpers.
    try sess.feedToolResult("ignored", "out", 0, false, 0.1, "/tmp/ignored.txt", 1000);
    try sess.feedToolOutput("ignored", "out", false, "/tmp/ignored.txt", 1000);
    try std.testing.expectEqual(@as(usize, 0), sess.tool_output_paths.count());

    try sess.submit("run tool", null, 1000);

    // Advance through Turn 1 tool execution and mid-turn persist up to Turn 2's before_call check.
    var reached_turn2_check = false;
    for (0..20) |_| {
        const act = try sess.step(1100);
        switch (act) {
            .check_transcript_edit => |when| {
                if (when == .before_call and sess.meta.turn == 1) {
                    try sess.feedTranscriptUnchanged(2000);
                    reached_turn2_check = true;
                    break;
                }
                try sess.feedTranscriptUnchanged(1100);
            },
            .persist => |p| {
                if (p.save_transcript) {
                    try std.testing.expect(p.save_meta);
                    const raw = try sess.transcript.serialize(gpa);
                    defer gpa.free(raw);
                    try sess.transcript.markSaved(raw, p.save_last_good);
                }
            },
            .http_request => {
                try sess.feedHttpResponse(200, null,
                    \\{"id":"r1","status":"completed","model":"gpt-6-astra","output":[
                    \\ {"type":"function_call","id":"fc1","call_id":"c_b4","name":"bash","arguments":"{\"command\":\"hz attach shot.png\"}"}
                    \\],"usage":{"input_tokens":50,"output_tokens":10}}
                , 1200);
            },
            .tool_exec => |t| {
                try sess.queueAttachedImage("/tmp/blobs/shot.png", "shot.png");
                try sess.queueMessage("queued follow-up", null);
                // Empty full_output_path must never be registered in tool_output_paths.
                try sess.feedToolResult(t.call_id, "attached\n", 0, false, 0.1, "", 1300);
                try std.testing.expectEqual(@as(usize, 0), sess.tool_output_paths.count());
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(reached_turn2_check);
    try std.testing.expectEqual(@as(usize, 2), sess.inbox.items.len);

    // Next step drains inbox and MUST emit .persist (save_transcript=true, save_meta=true) BEFORE .model_call.
    sess.clearEvents();
    const act_persist = try sess.step(2000);
    try std.testing.expect(act_persist == .persist);
    try std.testing.expect(act_persist.persist.save_transcript);
    try std.testing.expect(act_persist.persist.save_last_good);
    try std.testing.expect(act_persist.persist.save_meta);
    try std.testing.expectEqual(@as(usize, 0), sess.inbox.items.len);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.turn);
    for (sess.pending_events.items) |ev| {
        try std.testing.expect(ev.kind != .model_call);
    }

    const tr_raw = try sess.transcript.serialize(gpa);
    defer gpa.free(tr_raw);
    try std.testing.expect(std.mem.indexOf(u8, tr_raw, "[attached image: shot.png]") != null);
    try std.testing.expect(std.mem.indexOf(u8, tr_raw, "queued follow-up") != null);
    try sess.transcript.markSaved(tr_raw, act_persist.persist.save_last_good);

    // Resuming after .persist must proceed straight to .http_request with zero loop and emit .model_call.
    sess.clearEvents();
    const act_http = try sess.step(2000);
    try std.testing.expect(act_http == .http_request);
    try std.testing.expectEqual(@as(u64, 2), sess.meta.turn);
    try std.testing.expect(std.mem.indexOf(u8, act_http.http_request.body_json, "queued follow-up") != null);
    var saw_model_call = false;
    for (sess.pending_events.items) |ev| {
        if (ev.kind == .model_call) saw_model_call = true;
    }
    try std.testing.expect(saw_model_call);

    try sess.feedHttpResponse(200, null,
        \\{"id":"r2","status":"completed","model":"gpt-6-astra","output":[
        \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"all done"}]}
        \\],"usage":{"input_tokens":100,"output_tokens":5}}
    , 2100);
    var finished = false;
    for (0..10) |_| {
        const act = try sess.step(2200);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(2200),
            .persist => |p| {
                if (p.save_transcript) try std.testing.expect(p.save_meta);
            },
            .done => |d| {
                try std.testing.expectEqual(SessionStatus.done, d.status);
                try std.testing.expectEqualStrings("all done", d.summary);
                finished = true;
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(finished);
}

test "harness Grok plan forwards headers, stays HTTP SSE, streams reasoning_text, and refreshes on 401" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;

    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "grok-4.7-build-fast",
        .api_base = "http://127.0.0.1:9999/v1",
        .stream = true,
        .ws_mode = .auto,
        .steerable = true,
        .auth_mode = .grok,
        .auth_kind = "grok",
        .is_grok_plan = true,
        .grok_client_version = "1.0.210",
        .token = "stale-grok-tok",
        .retry_delay_base_ms = 1,
    }, 1000);
    defer sess.deinit();

    try std.testing.expectEqual(@as(?u64, 256_000), sess.cfg.context_window);
    try sess.submit("think and answer", null, 1000);

    var http_calls: usize = 0;
    var refreshes: usize = 0;
    var saw_reasoning_delta = false;
    var saw_reasoning_done = false;
    var saw_done = false;
    for (0..30) |_| {
        const act = try sess.step(1100);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
            .persist => {},
            .need_auth_refresh => {
                refreshes += 1;
                sess.feedAuthRefreshed("fresh-grok-tok", "grok");
            },
            .http_request => |req| {
                http_calls += 1;
                try std.testing.expect(!req.use_ws);
                var saw_ver = false;
                var saw_tok_auth = false;
                var saw_auth = false;
                for (req.headers) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "x-grok-client-version") and std.mem.eql(u8, h.value, "1.0.210")) {
                        saw_ver = true;
                    } else if (std.ascii.eqlIgnoreCase(h.name, "X-XAI-Token-Auth") and std.mem.eql(u8, h.value, "xai-grok-cli")) {
                        saw_tok_auth = true;
                    } else if (std.ascii.eqlIgnoreCase(h.name, "Authorization")) {
                        const want = if (http_calls == 1) "Bearer stale-grok-tok" else "Bearer fresh-grok-tok";
                        if (std.mem.eql(u8, h.value, want)) saw_auth = true;
                    }
                }
                try std.testing.expect(saw_ver and saw_tok_auth and saw_auth);

                if (http_calls == 1) {
                    try sess.feedHttpResponse(401, null, "{\"error\":{\"message\":\"expired\"}}", 1200);
                } else {
                    sess.clearEvents();
                    const sse_data =
                        "data: {\"type\":\"response.reasoning_text.delta\",\"delta\":\"checking \"}\n\n" ++
                        "data: {\"type\":\"response.reasoning_text.delta\",\"delta\":\"code\"}\n\n" ++
                        "data: {\"type\":\"response.reasoning_text.done\",\"text\":\"checking code\"}\n\n" ++
                        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"ready\"}\n\n" ++
                        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ready\"}]}}\n\n" ++
                        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"grok-4.7-build-fast\",\"output\":[],\"usage\":{\"input_tokens\":50,\"output_tokens\":5}}}\n\n";
                    try sess.feedSseChunk(sse_data, 1250);
                    for (sess.pending_events.items) |ev| {
                        if (ev.kind == .stream_reasoning_delta and std.mem.eql(u8, ev.text, "checking ")) {
                            saw_reasoning_delta = true;
                        } else if (ev.kind == .stream_reasoning_done) {
                            saw_reasoning_done = true;
                        }
                    }
                    try sess.feedSseEof(null, 1300);
                }
            },
            .done => |d| {
                try std.testing.expectEqual(SessionStatus.done, d.status);
                try std.testing.expectEqualStrings("ready", d.summary);
                saw_done = true;
                break;
            },
            else => return error.UnexpectedAction,
        }
    }
    try std.testing.expect(saw_done and saw_reasoning_delta and saw_reasoning_done);
    try std.testing.expectEqual(@as(usize, 1), refreshes);
    try std.testing.expectEqual(@as(usize, 2), http_calls);

    var saw_journal_reasoning = false;
    for (sess.pending_journal.items) |line| {
        if (std.mem.indexOf(u8, line, "\"kind\":\"reasoning\"") != null and
            std.mem.indexOf(u8, line, "checking code") != null)
        {
            saw_journal_reasoning = true;
        }
    }
    try std.testing.expect(saw_journal_reasoning);
}

fn nextAction(sess: *Session) !harness.Action {
    for (0..16) |_| {
        const act = try sess.step(1100);
        switch (act) {
            .check_transcript_edit => try sess.feedTranscriptUnchanged(1100),
            .persist => {},
            else => return act,
        }
    }
    return error.DidNotFinish;
}

fn driveCalls(sess: *Session, replies: []const []const u8, expected: SessionStatus) !void {
    var calls: usize = 0;
    for (0..16) |_| {
        switch (try nextAction(sess)) {
            .http_request => {
                if (calls == replies.len) return error.UnexpectedHttpRequest;
                try sess.feedHttpResponse(200, null, replies[calls], 1200);
                calls += 1;
            },
            .tool_exec => |t| try sess.feedToolResult(t.call_id, "ok", 0, false, 0.1, null, 1250),
            .done => |d| {
                try std.testing.expectEqual(expected, d.status);
                try std.testing.expectEqual(replies.len, calls);
                return;
            },
            else => return error.UnexpectedAction,
        }
    }
    return error.DidNotFinish;
}

fn expectCallCost(cfg: harness.SessionConfig, body: []const u8, expected: ?f64) !void {
    var sess = try Session.init(std.testing.allocator, cfg, 1000);
    defer sess.deinit();
    try std.testing.expect(sess.meta.cost == .uninitialized);
    try sess.submit("go", null, 1000);
    try driveCalls(&sess, &.{body}, if (expected == null and cfg.max_cost_usd != null) .@"error" else .done);
    if (expected) |cost| {
        try std.testing.expectApproxEqAbs(cost, sess.meta.knownCost().?, 1e-9);
    } else {
        try std.testing.expect(sess.meta.cost == .unknown);
    }
}

fn expectRejected(sess: *Session, reason: []const u8) !void {
    try sess.submit("go", null, 1000);
    try driveCalls(sess, &.{}, .@"error");
    try std.testing.expect(std.mem.indexOf(u8, sess.finish_summary, reason) != null);
}

test "harness honest cost metering: unmetered plans/plugins/local endpoints emit null cost_usd and fail fast on max_cost_usd" {
    if (comptime !build_options.enable_responses and !build_options.enable_anthropic) return;
    const gpa = std.testing.allocator;

    const UnmeteredCase = struct {
        cfg: harness.SessionConfig,
        expect_reason: []const u8,
    };
    const cases = [_]UnmeteredCase{
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .stream = false,
                .ws_mode = .off,
                .auth_kind = "chatgpt",
                .is_chatgpt_plan = true,
            },
            .expect_reason = "subscription plan is unmetered",
        },
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "grok-4.7-build-fast",
                .api_base = responses.GROK_PROXY_API_BASE,
                .stream = false,
                .ws_mode = .off,
                .auth_kind = "grok",
                .is_grok_plan = true,
            },
            .expect_reason = "subscription plan is unmetered",
        },
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .api_base = responses.CODEX_API_BASE,
                .stream = false,
                .ws_mode = .off,
                .auth_kind = "codex",
                .is_codex_plan = true,
            },
            .expect_reason = "subscription plan is unmetered",
        },
        .{
            .cfg = .{
                .provider = .anthropic,
                .model = "claude-opus-5-5",
                .api_base = "https://api.anthropic.com",
                .stream = false,
                .ws_mode = .off,
                .auth_kind = "claude",
                .is_claude_plan = true,
            },
            .expect_reason = "subscription plan is unmetered",
        },
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .stream = false,
                .ws_mode = .off,
                .is_engine_plugin = true,
            },
            .expect_reason = "local EnginePlugin is unmetered",
        },
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .api_base = "http://127.0.0.1:8080/v1",
                .stream = false,
                .ws_mode = .off,
            },
            .expect_reason = "local endpoint is unmetered",
        },
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .api_base = "unix:///tmp/local-llm.sock",
                .stream = false,
                .ws_mode = .off,
            },
            .expect_reason = "local endpoint is unmetered",
        },
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "local-unknown-model",
                .stream = false,
                .ws_mode = .off,
            },
            .expect_reason = "no verified pricing for model/tier",
        },
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .service_tier = "ultrafast",
                .stream = false,
                .ws_mode = .off,
            },
            .expect_reason = "no verified pricing for model/tier",
        },
        .{
            .cfg = .{
                .provider = .openai_responses,
                .model = "gpt-6.2-sol",
                .service_tier = "scale",
                .stream = false,
                .ws_mode = .off,
            },
            .expect_reason = "no verified pricing for model/tier",
        },
    };

    const responses_body =
        \\{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"hi"}]}],"usage":{"input_tokens":10000,"output_tokens":500}}
    ;
    const anthropic_body =
        \\{"id":"m1","type":"message","role":"assistant","model":"claude-opus-5-5","content":[{"type":"text","text":"hi"}],"stop_reason":"end_turn","usage":{"input_tokens":10000,"output_tokens":500}}
    ;
    for (cases) |tc| {
        if (tc.cfg.provider == .openai_responses) {
            if (comptime !build_options.enable_responses) continue;
        } else if (tc.cfg.provider == .anthropic) {
            if (comptime !build_options.enable_anthropic) continue;
        }
        const body = if (tc.cfg.provider == .anthropic) anthropic_body else responses_body;
        var sess = try Session.init(gpa, tc.cfg, 1000);
        defer sess.deinit();
        try std.testing.expect(sess.meta.cost == .uninitialized);
        try sess.submit("hello", null, 1000);
        try driveCalls(&sess, &.{body}, .done);
        try std.testing.expect(sess.meta.cost == .unknown);
        const meta = try sess.serializeMetaJson(gpa, 1200);
        defer gpa.free(meta);
        var parsed = try json_util.parse(gpa, meta);
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.contains("cost_known"));
        try std.testing.expect(parsed.value.object.get("cost_usd").? == .null);
        var restored = try Session.init(gpa, .{ .provider = tc.cfg.provider, .model = tc.cfg.model }, 0);
        defer restored.deinit();
        restored.restoreMetaJson(parsed.value);
        try std.testing.expect(restored.meta.cost == .unknown);
        for (sess.pending_journal.items) |line| {
            if (std.mem.indexOf(u8, line, "\"kind\":\"model_call\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, line, "\"cost_usd\"") == null);
            }
        }
        var cfg = tc.cfg;
        cfg.max_cost_usd = 5;
        var guarded = try Session.init(gpa, cfg, 1000);
        defer guarded.deinit();
        try expectRejected(&guarded, tc.expect_reason);
        try std.testing.expect(guarded.meta.cost == .uninitialized);
    }
}

test "harness honest cost metering: Responses tier, echo, request_extra and exact zero usage" {
    if (comptime !build_options.enable_responses) return;
    const start = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]";
    const usage = ",\"usage\":{\"input_tokens\":1000000,\"output_tokens\":100000}}";
    const body = start ++ usage;
    var cfg = harness.SessionConfig{ .provider = .openai_responses, .model = "gpt-5", .stream = false };
    try expectCallCost(cfg, body, 2.25);
    try expectCallCost(cfg, start ++ ",\"service_tier\":\"priority\"" ++ usage, 4.50);
    cfg.speed = "fast";
    try expectCallCost(cfg, body, 4.50);
    cfg.service_tier = "flex";
    try expectCallCost(cfg, body, 1.125);
    cfg.service_tier = "priority";
    try expectCallCost(cfg, body, 4.50);
    try expectCallCost(cfg, start ++ ",\"service_tier\":\"default\"" ++ usage, 2.25);
    cfg.max_cost_usd = 10;
    try expectCallCost(cfg, start ++ ",\"service_tier\":\"scale\"" ++ usage, null);
    try expectCallCost(cfg, start ++ "}", null);
    try expectCallCost(cfg, start ++ ",\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}", 0);
    cfg.model = "unpriced";
    cfg.request_extra_json = "{\"model\":\"gpt-5\",\"service_tier\":\"flex\"}";
    try expectCallCost(cfg, body, 1.125);
    cfg.model = "gpt-5";
    for ([_][]const u8{ "{\"model\":false}", "{\"model\":\"unpriced\"}", "{\"service_tier\":null}", "{\"speed\":\"unknown\"}" }) |extra| {
        cfg.request_extra_json = extra;
        var sess = try Session.init(std.testing.allocator, cfg, 0);
        defer sess.deinit();
        try expectRejected(&sess, "no verified pricing");
    }
}

test "harness honest cost metering: xAI suppresses speed but honors explicit service tier and echo" {
    if (comptime !build_options.enable_responses) return;
    const body =
        \\{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}],"usage":{"input_tokens":100000,"output_tokens":10000}}
    ;
    var cfg = harness.SessionConfig{ .provider = .openai_responses, .model = "grok-4.7-build-fast", .api_base = responses.GROK_API_BASE, .speed = "fast", .stream = false };
    try expectCallCost(cfg, body, 0.52);
    cfg.service_tier = "priority";
    try expectCallCost(cfg, body, 1.04);
    try expectCallCost(cfg, "{\"service_tier\":\"default\"," ++ body[1..], 0.52);
}

test "harness honest cost metering: Anthropic speed, request_extra and echo" {
    if (comptime !build_options.enable_anthropic) return;
    const start = "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\"";
    const usage = start ++ ",\"usage\":{\"input_tokens\":1000000,\"output_tokens\":100000,";
    const body = usage ++ "\"service_tier\":\"standard\"}}";
    var cfg = harness.SessionConfig{ .provider = .anthropic, .model = "claude-opus-5-5", .stream = false, .max_cost_usd = 20 };
    try expectCallCost(cfg, body, 6);
    try expectCallCost(cfg, start ++ "}", null);
    try expectCallCost(cfg, usage ++ "\"speed\":\"fast\"}}", 12);
    cfg.speed = "fast";
    try expectCallCost(cfg, body, 12);
    try expectCallCost(cfg, usage ++ "\"speed\":\"standard\"}}", 6);
    cfg.request_extra_json = "{\"speed\":\"standard\"}";
    try expectCallCost(cfg, body, 6);
    cfg.speed = "ultrafast";
    cfg.request_extra_json = "{\"speed\":\"fast\"}";
    try expectCallCost(cfg, body, 12);
    cfg.request_extra_json = null;
    var sess = try Session.init(std.testing.allocator, cfg, 0);
    defer sess.deinit();
    try expectRejected(&sess, "no verified pricing for model/tier");
}

test "harness honest cost metering: Chat uses only wire service_tier and echo, missing stream usage fails closed" {
    if (comptime !build_options.enable_chat) return;
    const body =
        \\{"choices":[{"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1000000,"completion_tokens":100000}}
    ;
    var cfg = harness.SessionConfig{ .provider = .openai_chat, .api_base = "https://api.openai.com/v1", .model = "gpt-5", .service_tier = "priority", .stream = false, .max_cost_usd = 10 };
    try expectCallCost(cfg, body, 2.25);
    try expectCallCost(cfg, "{\"service_tier\":\"priority\"," ++ body[1..], 4.50);
    cfg.request_extra_json = "{\"service_tier\":\"flex\"}";
    try expectCallCost(cfg, body, 1.125);
    cfg.stream = true;
    var sess = try Session.init(std.testing.allocator, cfg, 1000);
    defer sess.deinit();
    try sess.submit("go", null, 1000);
    try std.testing.expect((try nextAction(&sess)) == .http_request);
    try sess.feedHttpResponse(400, null, "{\"error\":{\"message\":\"unsupported stream_options\"}}", 1110);
    const retry = try nextAction(&sess);
    try std.testing.expect(retry == .http_request);
    try std.testing.expect(std.mem.indexOf(u8, retry.http_request.body_json, "stream_options") == null);
    try sess.feedSseChunk("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n", 1150);
    try sess.feedSseEof(null, 1200);
    try driveCalls(&sess, &.{}, .@"error");
    try std.testing.expect(sess.meta.cost == .unknown);
    try std.testing.expectEqual(@as(u64, 1), sess.meta.model_calls);
}

test "harness honest cost metering: pricing_override enforces max-cost on unmetered sources" {
    if (comptime !build_options.enable_responses) return;
    const pricing = meter.ModelPricing{ .standard = .{ .input = 10e-6, .cached_input = 1e-6, .cache_write = 10e-6, .output = 20e-6 } };
    const body =
        \\{"status":"completed","output":[{"type":"function_call","id":"fc1","call_id":"c1","name":"bash","arguments":"{\"command\":\"true\"}"}],"usage":{"input_tokens":200000,"output_tokens":50000,"cost_usd":0}}
    ;
    for ([_]harness.SessionConfig{
        .{ .api_base = "http://127.0.0.1:8080/v1" },
        .{ .auth_kind = "chatgpt", .is_chatgpt_plan = true },
        .{ .is_engine_plugin = true },
        .{ .service_tier = "ultrafast" },
    }) |base| {
        var cfg = base;
        cfg.provider = .openai_responses;
        cfg.stream = false;
        cfg.pricing_override = pricing;
        cfg.max_cost_usd = 2;
        var sess = try Session.init(std.testing.allocator, cfg, 1000);
        defer sess.deinit();
        try sess.submit("run", null, 1000);
        try driveCalls(&sess, &.{body}, .stopped_max_cost);
        try std.testing.expectApproxEqAbs(@as(f64, 3.0), sess.meta.knownCost().?, 1e-9);
    }
}

test "harness honest cost metering: Chat gateway requires exact spend, guard prevents unpaired tools" {
    if (comptime !build_options.enable_chat) return;
    const gpa = std.testing.allocator;
    var cfg = harness.SessionConfig{ .provider = .openai_chat, .model = "anthropic/claude-opus-5-5", .api_base = "https://openrouter.ai/api/v1", .max_cost_usd = 0.05, .stream = false };
    var router = try Session.init(gpa, cfg, 1000);
    defer router.deinit();
    try router.submit("check openrouter", null, 1000);
    try driveCalls(&router, &.{
        "{\"model\":\"anthropic/claude-opus-5-5\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo 1\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":10,\"cost\":0.03}}",
        "{\"model\":\"anthropic/claude-opus-5-5\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo 2\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":10,\"cost\":0.03}}",
    }, .stopped_max_cost);
    try std.testing.expectApproxEqAbs(@as(f64, 0.06), router.meta.knownCost().?, 1e-9);

    cfg.api_base = "https://gateway.example.com/v1";
    cfg.model = "gpt-5";
    var sess = try Session.init(gpa, cfg, 1000);
    defer sess.deinit();
    try sess.submit("check gateway", null, 1000);
    try driveCalls(&sess, &.{"{\"model\":\"gpt-5\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":500,\"completion_tokens\":20}}"}, .@"error");
    try std.testing.expect(std.mem.indexOf(u8, sess.finish_summary, "provider did not report cost") != null);
    try std.testing.expect(sess.meta.cost == .unknown);
    const open_calls = try chat.openCalls(gpa, sess.transcript.items.items);
    defer {
        for (open_calls) |c| gpa.free(c);
        gpa.free(open_calls);
    }
    try std.testing.expectEqual(@as(usize, 0), open_calls.len);
}

test "harness stripLeadingContextBlock ignores nested closing tag inside mcp_servers" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    var sess = try Session.init(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6.2-sol",
        .stream = false,
    }, 1000);
    defer sess.deinit();

    const turn0 =
        "<context>\n<environment>\ncwd: /repo\n</environment>\n" ++
        "<mcp_servers>\nserver: demo\ndoc: literal\n</context>\ninside mcp\n</mcp_servers>\n" ++
        "</context>\n\ninspect mcp tools";
    try sess.submit(turn0, null, 1000);
    const act = try sess.step(1010);
    try std.testing.expect(act == .check_transcript_edit);
    try sess.feedTranscriptUnchanged(1010);

    var matched = false;
    for (sess.pending_journal.items) |line| {
        var parsed = try json_util.parse(gpa, std.mem.trim(u8, line, " \t\r\n"));
        defer parsed.deinit();
        if (std.mem.eql(u8, json_util.getString(parsed.value, "kind") orelse "", "user")) {
            try std.testing.expectEqualStrings("inspect mcp tools", json_util.getString(parsed.value, "text").?);
            matched = true;
        }
    }
    try std.testing.expect(matched);
}

test "harness honest cost metering: placeholder cost never meters OAuth or local engines" {
    if (comptime !build_options.enable_responses) return;
    const start = "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}],\"usage\":{\"input_tokens\":30,\"cost_usd\":";
    for ([_]harness.SessionConfig{
        .{ .auth_kind = "chatgpt" },
        .{ .auth_kind = "grok" },
        .{ .auth_kind = "codex" },
        .{ .is_engine_plugin = true },
        .{ .api_base = "http://localhost.:8000/v1" },
    }) |base| {
        var cfg = base;
        cfg.provider = .openai_responses;
        cfg.stream = false;
        cfg.model = "gpt-5";
        try expectCallCost(cfg, start ++ "0}}", null);
        try expectCallCost(cfg, start ++ "0.25}}", if (cfg.is_engine_plugin or cfg.api_base.len != 0) 0.25 else null);
    }
}

test "harness honest cost metering: rejected resume preserves known spend after model or OAuth changes" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    var sess = try Session.init(gpa, .{ .provider = .openai_responses, .model = "gpt-5", .max_cost_usd = 1 }, 0);
    defer sess.deinit();
    var meta = try json_util.parse(gpa, "{\"model_calls\":2,\"cost_usd\":0.25}");
    defer meta.deinit();
    sess.restoreMetaJson(meta.value);
    try sess.applyTurnOverrides("unpriced", null, null, null);
    try expectRejected(&sess, "no verified pricing");
    try std.testing.expectEqual(@as(?f64, 0.25), sess.meta.knownCost());
    sess.feedAuthRefreshed(null, "chatgpt");
    try expectRejected(&sess, "subscription plan");
    try std.testing.expectEqual(@as(?f64, 0.25), sess.meta.knownCost());
    const raw = try sess.serializeMetaJson(gpa, 1200);
    defer gpa.free(raw);
    var saved = try json_util.parse(gpa, raw);
    defer saved.deinit();
    try std.testing.expectEqual(@as(?f64, 0.25), json_util.getFloat(saved.value, "cost_usd"));
    sess.cfg.max_cost_usd = 0.25;
    try sess.submit("go", null, 1300);
    try driveCalls(&sess, &.{}, .stopped_max_cost);
}

test "harness honest cost metering: invalid or missing historical cost, recovered transcript without meta" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    var sess = try Session.init(gpa, .{ .model = "gpt-5", .max_cost_usd = 1 }, 0);
    defer sess.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    const empty = try json_util.parseLeaky(aa, "{\"model_calls\":0}");
    sess.restoreMetaJson(empty);
    try std.testing.expect(sess.meta.cost == .uninitialized);
    const raw = try sess.serializeMetaJson(aa, 0);
    const initial = try json_util.parseLeaky(aa, raw);
    try std.testing.expect(initial.object.get("cost_usd").? == .null);
    for ([_][]const u8{ "{\"cost_usd\":null}", "{\"cost_usd\":-1}", "{\"cost_usd\":\"1\"}", "{\"model_calls\":1}" }) |json| {
        sess.restoreMetaJson(try json_util.parseLeaky(aa, json));
        try std.testing.expect(sess.meta.cost == .unknown);
    }
    var invalid: json_util.ObjectMap = .empty;
    try json_util.putFloat(aa, &invalid, "cost_usd", std.math.inf(f64));
    sess.restoreMetaJson(.{ .object = invalid });
    try std.testing.expect(sess.meta.cost == .unknown);
    sess.restoreMetaJson(try json_util.parseLeaky(aa, "{\"model_calls\":0,\"cost_usd\":0}"));
    try std.testing.expectEqual(@as(?f64, 0), sess.meta.knownCost());
    try sess.providerAddNote("recovered transcript");
    sess.restoreMetaJson(empty);
    try std.testing.expect(sess.meta.cost == .unknown);
    sess.meta = .{};
    sess.markCostHistoryUnknown();
    try std.testing.expect(sess.meta.cost == .unknown);
    try expectRejected(&sess, "historical spend is unknown");
}

test "harness honest cost metering: interrupted and failed WsChain drain all completed steers once" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |cancel| {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-5",
            .ws_mode = .on,
            .steerable = true,
            .stream_max_retries = 0,
        }, 0);
        defer sess.deinit();
        try sess.submit("go", null, 1000);
        const req = try nextAction(&sess);
        try std.testing.expect(req == .http_request and req.http_request.use_ws);
        for ([_][]const u8{
            "{\"type\":\"response.created\",\"response\":{\"id\":\"r1\",\"service_tier\":\"priority\"}}",
            "{\"type\":\"response.created\",\"response\":{\"id\":\"r2\"}}",
        }) |created| {
            _ = try sess.feedWsTextFrame(created, 1110);
            const frame = (try sess.queueSteer("steer", null)).?;
            defer gpa.free(frame);
            _ = try sess.feedWsTextFrame("{\"type\":\"response.steer.accepted\"}", 1120);
            _ = try sess.feedWsTextFrame("{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":100000}}}", 1130);
        }
        _ = try sess.feedWsTextFrame("{\"type\":\"response.created\",\"response\":{\"id\":\"r3\"}}", 1140);
        if (cancel) {
            sess.cancel();
            try driveCalls(&sess, &.{}, .interrupted);
        } else {
            _ = try sess.feedWsTextFrame("{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"failed\"}}}", 1150);
        }
        try std.testing.expectEqual(@as(u64, 2), sess.meta.model_calls);
        try std.testing.expectEqual(@as(u64, 200000), sess.meta.input_tokens);
        try std.testing.expectApproxEqAbs(@as(f64, 0.375), sess.meta.knownCost().?, 1e-9);
        try sess.stopWith(.interrupted, "stop", 1200);
        try std.testing.expectEqual(@as(u64, 2), sess.meta.model_calls);
    }
}

test "harness honest cost metering: final dispatch gate stops split and overflow compaction continuations" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |overflow| {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-5",
            .stream = false,
            .max_cost_usd = 0.25,
            .compaction = .{ .mode = .summarize, .threshold_tokens = if (overflow) 100_000 else 100, .keep_recent_tokens = 1 },
        }, 0);
        defer sess.deinit();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const aa = arena.allocator();
        const text: [2000]u8 = @splat('x');
        var part: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &part, "type", "input_text");
        try json_util.putString(aa, &part, "text", &text);
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = part }}));
        try sess.transcript.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"new task\"}"));
        if (!overflow) {
            try sess.transcript.appendClone(try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"retained\"}]}"));
        }
        try sess.startHeadlessResume(1000);
        if (overflow) {
            const req = try nextAction(&sess);
            try std.testing.expect(req == .http_request and !req.http_request.is_compaction);
            try sess.feedHttpResponse(400, null, "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Prompt is too long\"}}", 1110);
        }
        const summary = try nextAction(&sess);
        try std.testing.expect(summary == .http_request and summary.http_request.is_compaction);
        try std.testing.expectEqual(!overflow, sess.compaction.has_split_prefix);
        try std.testing.expectEqual(overflow, sess.compaction.force);
        try sess.feedHttpResponse(200, null,
            \\{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"brief checkpoint"}]}],"usage":{"input_tokens":100,"cost_usd":0.25}}
        , 1200);
        try driveCalls(&sess, &.{}, .stopped_max_cost);
        try std.testing.expectEqual(@as(u64, 1), sess.meta.model_calls);
        try std.testing.expectEqual(@as(?f64, 0.25), sess.meta.knownCost());
    }
}
