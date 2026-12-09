const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const harness = @import("harness.zig");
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

// ---- Exhaustive Sans-IO Harness Tests --------------------------------------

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

    // 1. Edited transcript rejected with 400 -> rolls back to last_good and retries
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

    // 2. 3 consecutive empty replies fail with error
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

    // 3. Refusal stops turn immediately without executing tool calls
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

    // 4. Effort error fast-fails without stripping reasoning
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

    // 5. HTTP 529 -> request retry -> succeeds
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

test "harness WS mid-turn steering, Anthropic rolling cache points, compaction, repair/strip, and switchApi" {
    if (comptime !(build_options.enable_responses and build_options.enable_anthropic and build_options.enable_chat)) return;
    const gpa = std.testing.allocator;

    // 1. Responses WebSocket mid-turn steering splices user message and removes it from inbox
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
                    // Response 1 created
                    _ = try sess.feedWsTextFrame("{\"type\":\"response.created\",\"response\":{\"id\":\"resp1\",\"status\":\"in_progress\"}}", 120);
                    // User queues steer mid-turn -> returns response.steer frame
                    const steer_frame = (try sess.queueSteer("change direction", null)).?;
                    defer gpa.free(steer_frame);
                    try std.testing.expect(std.mem.indexOf(u8, steer_frame, "response.steer") != null);
                    try std.testing.expect(std.mem.indexOf(u8, steer_frame, "resp1") != null);
                    // Server accepts steer, finishes resp1, continues in resp2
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

    // 2. Anthropic rolling cache breakpoints tracked across turns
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

    // 3. Recovery ladder: unpaired tool call repair + image strip + reasoning strip
    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
            .retry_delay_base_ms = 1,
        }, 0);
        defer sess.deinit();

        // Seed transcript with an unpaired call, an image, and a reasoning item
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

    // 4. Overflow compaction triggers isolated summary call and shrinks transcript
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

    // 5. Cross-provider switchApi updates format & prompt
    {
        var sess = try Session.init(gpa, .{ .provider = .openai_responses, .model = "gpt-6-astra" }, 0);
        defer sess.deinit();
        const u = try json_util.parse(gpa, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hi\"}]}");
        defer u.deinit();
        try sess.transcript.appendClone(u.value);
        try sess.switchApi("claude-opus-5-5", .anthropic, 200);
        try std.testing.expectEqual(pmod.ProviderKind.anthropic, sess.cfg.provider);
        try std.testing.expect(std.mem.indexOf(u8, sess.rendered_prompt, "hz attach <path>") != null);
        const anth_content = json_util.getArray(sess.transcript.items.items[0], "content").?;
        try std.testing.expectEqualStrings("text", json_util.getString(anth_content[0], "type").?);

        var custom = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .prompt_template = "Edit transcript at {transcript_path}",
            .transcript_path = "/tmp/custom_tr.json",
        }, 0);
        defer custom.deinit();
        try std.testing.expect(std.mem.indexOf(u8, custom.rendered_prompt, "/tmp/custom_tr.json") != null);
        try custom.switchApi("claude-opus-5-5", .anthropic, 200);
        try std.testing.expect(std.mem.indexOf(u8, custom.rendered_prompt, "/tmp/custom_tr.json") != null);
    }

    // 6. Mid-request cancel() transitions cleanly through persist -> done(.interrupted) without looping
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

    // 1. max_cost_usd stop formatting & integer journal timestamps (including negative now_ms)
    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .max_cost_usd = 0.5,
        }, 0);
        defer sess.deinit();
        sess.meta.cost_usd = 0.75;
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

        // Verify journal timestamps use exact 3-decimal integer formatting
        try std.testing.expect(sess.pending_journal.items.len >= 2);
        try std.testing.expect(std.mem.startsWith(u8, sess.pending_journal.items[0], "{\"ts\":1.005,"));
        try sess.appendJournal(-500, "test_neg", "{}");
        const last_j = sess.pending_journal.items[sess.pending_journal.items.len - 1];
        try std.testing.expect(std.mem.startsWith(u8, last_j, "{\"ts\":-0.500,"));
    }

    // 2. [exit N, X.Ys] fixed-point formatting in tool results (with body and empty body)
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

    // 3. Compaction explicitly yields check_transcript_edit before replacing items and aborts on concurrent edit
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
                        // Simulate user editing transcript.json while summary was running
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
        // Verify compaction_failed event was emitted because of the concurrent edit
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

    // 1. WsMode.fromString & shouldUseWebsocket decision table
    try std.testing.expectEqual(WsMode.on, WsMode.fromString("on"));
    try std.testing.expectEqual(WsMode.on, WsMode.fromString("TRUE"));
    try std.testing.expectEqual(WsMode.off, WsMode.fromString("off"));
    try std.testing.expectEqual(WsMode.off, WsMode.fromString("False"));
    try std.testing.expectEqual(WsMode.auto, WsMode.fromString("auto"));
    try std.testing.expectEqual(WsMode.auto, WsMode.fromString("anything"));

    {
        // auto + api.openai.com + GPT-6+ -> WS even when steerable == false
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

        // auto + 127.0.0.1 + steerable == false -> stays HTTP SSE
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

        // ws_mode == .on + 127.0.0.1 -> forces WS on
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

        // ws_mode == .off overrides even steerable + mid_turn_steering == .on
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

    // 2. applyTurnOverrides (overwrite + clear + deinit leak-free), injectHarnessNote, emitStreamDelta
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

        // Overwrite with new values and clear service_tier (must not leak earlier buffers)
        try sess.applyTurnOverrides("gpt-6-astra", "high", "standard", "");
        try std.testing.expectEqualStrings("gpt-6-astra", sess.cfg.model);
        try std.testing.expectEqualStrings("high", sess.cfg.reasoning_effort.?);
        try std.testing.expectEqualStrings("standard", sess.cfg.speed.?);
        try std.testing.expect(sess.cfg.service_tier == null);

        // injectHarnessNote ignores empty strings and appends non-empty owned note
        try sess.injectHarnessNote("");
        try std.testing.expectEqual(@as(usize, 0), sess.notes.items.len);
        try sess.injectHarnessNote("[hook] keep answers brief");
        try std.testing.expectEqual(@as(usize, 1), sess.notes.items.len);
        try std.testing.expectEqualStrings("[hook] keep answers brief", sess.notes.items[0]);

        // emitStreamDelta emits text and reasoning deltas and ignores empty slices
        try sess.emitStreamDelta("", false);
        try sess.emitStreamDelta("hello ", false);
        try sess.emitStreamDelta("thinking...", true);
        try std.testing.expectEqual(@as(usize, 2), sess.pending_events.items.len);
        try std.testing.expectEqual(EventKind.stream_text_delta, sess.pending_events.items[0].kind);
        try std.testing.expectEqualStrings("hello ", sess.pending_events.items[0].text);
        try std.testing.expectEqual(EventKind.stream_reasoning_delta, sess.pending_events.items[1].kind);
        try std.testing.expectEqualStrings("thinking...", sess.pending_events.items[1].text);
    }

    // 3. triggerProactiveCompaction forces compaction even below threshold and when enabled == false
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

        // Step to initial http_request (normal turn), then trigger proactive compaction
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
                        // Second trigger while active is a no-op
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

    // 4. peekExecutableBashCount + beginParallelBashBatch (both pre-step and inside .tool_exec without duplicates)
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
                        // Pre-step peek sees 3 valid bash calls (stops before "other")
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
                    // Inside .tool_exec (call 0 already started by step()), beginParallelBashBatch must NOT double-count call 0!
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
        // 3 bash calls + 1 unknown ("other") call = 4 total tool calls (no duplicate count on c1!)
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

    // 5. Audit fixes: unknown-model applyTurnOverrides clears context_window, stopWith records terminal
    //    meta/journal, and pre_turn proactive compaction flushes notes + preserves model_call visibility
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

        // Pre-turn proactive compaction with pending note preserves note and emits model_call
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

        // stopWith records status, finish_summary, and finish journal event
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

    // 1. Anthropic multi-turn with rolling cache breakpoints + trailing system status notes -> every request SHA verifies!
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

    // 2. Chat multi-turn with OpenRouter Anthropic cache -> every request SHA verifies!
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

    // 3. Responses multi-turn with image_strip + reasoning_strip invalidating cache -> every request SHA verifies and no stale bytes sent!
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

    // Direct backoffDelayMs with max u64 and max shift saturates cleanly without overflow/UB
    const d0 = sess.backoffDelayMs(0);
    const d_max = sess.backoffDelayMs(MAX_BACKOFF_SHIFT + 10);
    try std.testing.expect(d0 > 0);
    try std.testing.expect(d_max > 0);

    // Unbounded connection retry saturating shift caps at MAX_CONN_RETRY_CAP_MS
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

    // 1. Responses (.mode = .auto): Stage 1 masks old tool output below 3/4 trigger with zero LLM compaction call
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

    // 2. Chat (.mode = .mask_only): Stage 1 preserves trailing `[harness]` status note folded onto `role: "tool"`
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

    // 3. Ephemeral session: Stage 1 masking never emits dangling output file paths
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

    // 1. Stage 1 masks old tool output but prose keeps context > 3/4 trigger -> Stage 2 adds pointer footer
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

    // 2. Ephemeral session omits journal/outputs pointer footer inside <summary>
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

    // Verify tool_call/tool_result adjacency: both function_call_output items precede the attached image user item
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

    // 1. Default hygiene mode (raw_output = false)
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

    // 2. raw_output = true preserves ANSI codes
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
    if (comptime !(build_options.enable_responses and build_options.enable_anthropic)) return;
    const gpa = std.testing.allocator;

    // 1. Budget-aware status line with explicit max_turns, max_cost_usd, and per-turn (% cached)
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

    // 2. Null cached_tokens telemetry & unknown model omit (% cached) and cost
    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "local-unknown-model",
            .stream = false,
            .max_cost_usd = 5.0,
        }, 0);
        defer sess.deinit();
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

    // 3. Ephemeral prompt omits transcript.json editing paragraph (on init and after switchApi)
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

        try sess.switchApi("claude-opus-5-5", .anthropic, 100);
        try std.testing.expect(std.mem.indexOf(u8, sess.rendered_prompt, "transcript") == null);
        try std.testing.expect(std.mem.indexOf(u8, sess.rendered_prompt, "hz attach <path>") != null);
    }

    // 4. Turn 0 <context> stripped from journal.jsonl `user` entry while preserved verbatim in transcript.json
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

        // Journal user entry has only the user prompt, not <context>
        var saw_clean_user_journal = false;
        for (sess.pending_journal.items) |line| {
            if (std.mem.indexOf(u8, line, "\"kind\":\"user\"") != null) {
                try std.testing.expect(std.mem.indexOf(u8, line, "\"text\":\"fix the build\"") != null);
                try std.testing.expect(std.mem.indexOf(u8, line, "<context>") == null);
                saw_clean_user_journal = true;
            }
        }
        try std.testing.expect(saw_clean_user_journal);

        // Transcript preserves the full <context> block verbatim
        const tr_json = try sess.transcript.serialize(gpa);
        defer gpa.free(tr_json);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "<context>") != null);
        try std.testing.expect(std.mem.indexOf(u8, tr_json, "fix the build") != null);

        // 5. UTF-8 safe truncation on finishWith and fallbackHttp (4-byte emoji straddling 2000-byte cap)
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

    // 1. Finding #7: providerAddNote preserves append_only_count & PrefixStamp on append, invalidates last item on fold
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

        // Subsequent append + stampPrefix keeps the exact same prefix_generation!
        try sess.transcript.appendClone(try responses.user(aa, &.{.{ .object = p1 }}));
        const stamp2 = sess.transcript.stampPrefix();
        try std.testing.expectEqual(stamp1.prefix_generation, stamp2.prefix_generation);
        try std.testing.expect(sess.transcript.isPrefixUnchanged(stamp1));
        try std.testing.expect(sess.transcript.isPrefixUnchanged(stamp2));
    }
    {
        // Chat fold onto trailing `role: "tool"` calls invalidateItem(prev_len - 1)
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
        // Populate raw/char/wire caches for both items
        const raw0 = try sess.transcript.serialize(gpa);
        gpa.free(raw0);
        _ = try sess.transcript.estimateItemsCached(0);
        try sess.transcript.wire_cache.prepare(.chat_no_reasoning, 2);
        _ = sess.transcript.wire_cache.put(0, try gpa.dupe(u8, "{}"));
        _ = sess.transcript.wire_cache.put(1, try gpa.dupe(u8, "{}"));

        try sess.providerAddNote("[harness] turn 1");
        try std.testing.expectEqual(@as(usize, 2), sess.transcript.items.items.len);
        // Item 0 stays cached and prefix_before_tool stays valid; item 1 was invalidated
        try std.testing.expect(sess.transcript.isPrefixUnchanged(prefix_before_tool));
        try std.testing.expect(!sess.transcript.isPrefixUnchanged(stamp_with_tool));
        try std.testing.expect(sess.transcript.wire_cache.entries.items[0] != null);
        try std.testing.expect(sess.transcript.wire_cache.entries.items[1] == null);
    }

    // 2. Findings #8 & #9: Stage-1 masking does NOT set edited_pending, and overflow retries once whenever chars_saved > 0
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
                        // Anchor checkpoint to a low token count (50) so `tokens_after_est > before`!
                        var cp = try sess.buildUsageCheckpoint();
                        cp.tokens = 50;
                        sess.compaction_checkpoint = cp;
                        try sess.feedHttpResponse(400, null, "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Prompt is too long\"}}", 200);
                        // Finding #8: Stage-1 masking MUST NOT set edited_pending!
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

    // 3. Finding #16: stripLeadingContextBlock preserves user prompts containing `\n</context>\n\nmore text`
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

    // 4. Finding #18: serializeMetaJson writes last_cached_tokens when non-null (including 0) and omits when null
    {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .stream = false,
        }, 0);
        defer sess.deinit();

        // null -> omitted
        sess.meta.last_cached_tokens = null;
        const m_null = try sess.serializeMetaJson(gpa, 100);
        defer gpa.free(m_null);
        try std.testing.expect(std.mem.indexOf(u8, m_null, "last_cached_tokens") == null);

        // 0 -> written as 0
        sess.meta.last_cached_tokens = 0;
        const m_zero = try sess.serializeMetaJson(gpa, 100);
        defer gpa.free(m_zero);
        var p_zero = try json_util.parse(gpa, m_zero);
        defer p_zero.deinit();
        try std.testing.expectEqual(@as(?i64, 0), json_util.getInt(p_zero.value, "last_cached_tokens"));

        // 420 -> written as 420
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

    // 1. Tier 1 (HTTP 500) with Retry-After: 1e30 clamps to MAX_RETRY_AFTER_MS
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

    // 2. Tier 2 (HTTP 429) with Retry-After: 1e30 clamps to MAX_RETRY_AFTER_MS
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

    // First checkpoint populates cache once; repeat call hits without rebuilding.
    const cp1 = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 1), sess.tools_stats_rebuilds);
    const cp1_again = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 1), sess.tools_stats_rebuilds);
    try std.testing.expectEqualStrings(&cp1.request_sha, &cp1_again.request_sha);

    // Stepping into http_request runs maybeCompactOrMask, buildUsageCheckpoint, and buildAndStartModelRequest
    // — all must hit the existing cache without rebuilding!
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

    // Changing model invalidates cache and changes request_sha.
    try sess.applyTurnOverrides("gpt-5.4", null, null, null);
    const cp_model = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), sess.tools_stats_rebuilds);
    try std.testing.expect(!std.mem.eql(u8, &cp1.request_sha, &cp_model.request_sha));
    _ = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 2), sess.tools_stats_rebuilds);

    // Changing bash_timeout_s invalidates cache and changes request_sha.
    sess.cfg.bash_timeout_s = 300;
    const cp_timeout = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(@as(u64, 3), sess.tools_stats_rebuilds);
    try std.testing.expect(!std.mem.eql(u8, &cp_model.request_sha, &cp_timeout.request_sha));

    // Changing provider invalidates cache and changes request_sha.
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

    // Calling rerenderPrompt() invalidates cache automatically even if prompt content stays identical.
    const rebuilds_before_rerender = sess.tools_stats_rebuilds;
    try sess.rerenderPrompt();
    try std.testing.expect(sess.tools_stats_cache == null);
    _ = try sess.buildUsageCheckpoint();
    try std.testing.expectEqual(rebuilds_before_rerender + 1, sess.tools_stats_rebuilds);
}

test "harness P0/P1 fixes: compaction vs 400 ladder no-loop, transient OAuth retry, flushNotes OOM, provider default api_base, inbox drain, switchApi, refusal steer, call_id mismatch, cancelLastPendingSteer" {
    const gpa = std.testing.allocator;

    // 1. P0 #3: Threshold compaction -> HTTP 400 bad image runs Step 5 stripImages without reverting/looping;
    //    unrepairable HTTP 400 after compaction reverts ONCE via Step 6b and guards against re-compacting.
    if (comptime build_options.enable_responses) {
        // 1a. Compaction followed by image 400 -> strips image in compacted transcript, zero revert loop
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
            // Keep an attached image in the kept tail so it survives compaction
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

        // 1b. Compaction followed by unrepairable structural 400 -> Step 6b reverts ONCE and does NOT re-compact!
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

    // 2. P0 #4: Transient OAuth refresh error sleeps and re-enters .need_auth_refresh (NOT .prepare_call)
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

    // 3. P0 #5 (FailingAllocator OOM): flushNotes with multiple notes never UAFs/double-frees on OOM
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

            // Induce OOM at allocation offset `k` during flushNotes (first call inside triggerProactiveCompaction)
            fa.fail_index = fa.alloc_index + k;
            fa.resize_fail_index = fa.resize_index;
            if (sess.triggerProactiveCompaction(1000)) |_| {
                // Succeeded without hitting OOM; notes must now be flushed
                try std.testing.expectEqual(@as(usize, 0), sess.notes.items.len);
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                saw_oom = true;
                // Notes must still be intact (not freed/dangling) and flush cleanly once memory recovers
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

    // 4. P0 #6: Anthropic session without explicit api_base routes to api.anthropic.com and references ANTHROPIC_API_KEY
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

    // 5. P1 #12, #15, #16, P2 #25, #26, cancelLastPendingSteer, and saturating conn_retries
    if (comptime build_options.enable_responses) {
        // 5a. Mid-turn steer queued on non-WS reply without tool calls is NOT dropped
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

        // 5b. Late feedNetworkError after WS completion is ignored (doesn't clobber phase/ws_off);
        //     cancelLastPendingSteer rolls back pending WS steer; refusal does NOT consume steered message;
        //     mismatched call_id returns error.ToolCallIdMismatch; saturating conn_retries never panics.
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

                        // Complete with a tool call
                        _ = try sess.feedWsTextFrame(
                            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc1\",\"call_id\":\"cid_expected\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}",
                            1160,
                        );
                        _ = try sess.feedWsTextFrame(
                            "{\"type\":\"response.completed\",\"response\":{\"id\":\"r_ws1\",\"status\":\"completed\",\"model\":\"gpt-6.2-sol\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":3}}}",
                            1170,
                        );
                        // Late feedNetworkError after WS already moved to .executing_tools MUST be a no-op!
                        try sess.feedNetworkError(.connection_reset, "late close", 1180);
                        try std.testing.expect(!sess.ws_off);
                        break;
                    },
                    else => return error.UnexpectedAction,
                }
            }

            // Next step yields tool_exec; mismatched call_id MUST return error.ToolCallIdMismatch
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

            // stopWith clears active/pending/compaction cleanly; subsequent submit starts fresh
            try sess.stopWith(.stopped_max_turns, "halted", 1230);
            try sess.submit("after stop", null, 1240);
            try std.testing.expect(!sess.compaction.active);
            try std.testing.expectEqual(@as(usize, 0), sess.pending_calls.items.len);

            // Saturating conn_retries near maxInt(u32)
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
            // Now on HTTP with request_max_retries=0 and unbounded_connection_retries=true
            const http_a = try sess.step(1270);
            try std.testing.expect(http_a == .http_request);
            sess.conn_retries = std.math.maxInt(u32);
            try sess.feedNetworkError(.connection_reset, "down", 1280);
            try std.testing.expectEqual(std.math.maxInt(u32), sess.conn_retries);
            const sl_a = try sess.step(1290);
            try std.testing.expect(sl_a == .sleep);
            try std.testing.expectEqual(std.math.maxInt(u32), sl_a.sleep.attempt);
        }

        // 5c. WS chained response ending in refusal does NOT consume steered message from inbox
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

        // 5d. switchApi dupes new_model (no UAF), clears last_good_json, and resets ws_off / no_stream_options
        if (comptime build_options.enable_anthropic) {
            var sess = try Session.init(gpa, .{
                .provider = .openai_responses,
                .model = "gpt-6-astra",
            }, 1000);
            defer sess.deinit();
            const raw0 = try sess.transcript.serialize(gpa);
            defer gpa.free(raw0);
            try sess.transcript.markSaved(raw0, true);
            try std.testing.expect(sess.transcript.last_good_json != null);
            sess.ws_off = true;
            sess.no_stream_options = true;

            var model_buf: [15]u8 = "claude-opus-5-5".*;
            try sess.switchApi(&model_buf, .anthropic, 1050);
            @memset(&model_buf, 'X');
            try std.testing.expectEqualStrings("claude-opus-5-5", sess.cfg.model);
            try std.testing.expect(sess.transcript.last_good_json == null);
            try std.testing.expect(!sess.ws_off);
            try std.testing.expect(!sess.no_stream_options);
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

    // 1. Direct emitStreamDelta passes exact borrowed pointer with zero pending_events allocations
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

    // 2. SSE streaming uses StreamDeltaCallback while preserving reasoning summaries & calltrace verify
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
                // Zero stream_text_delta / stream_reasoning_delta queued in pending_events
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

    // Reasoning summary was still recorded to journal/calltrace!
    var saw_reasoning_journal = false;
    for (sess.pending_journal.items) |line| {
        if (std.mem.indexOf(u8, line, "\"kind\":\"reasoning\"") != null and
            std.mem.indexOf(u8, line, "plan A") != null)
        {
            saw_reasoning_journal = true;
        }
    }
    try std.testing.expect(saw_reasoning_journal);

    // Calltrace verifies bit-for-bit with cached provider_tools_json spliced via recordRequestFastWithRawTools
    var blobs_buf: std.ArrayList(u8) = .empty;
    defer blobs_buf.deinit(gpa);
    for (sess.trace.pending_blobs.items) |b| try blobs_buf.appendSlice(gpa, b);
    var reqs_buf: std.ArrayList(u8) = .empty;
    defer reqs_buf.deinit(gpa);
    for (sess.trace.pending_requests.items) |r| try reqs_buf.appendSlice(gpa, r);
    var reader = try calltrace_mod.TraceReader.parse(gpa, blobs_buf.items, reqs_buf.items);
    defer reader.deinit();
    try std.testing.expect(try reader.verify(gpa, 1));

    // 3. Clearing callback restores pending_events behavior
    sess.setStreamDeltaCallback(null);
    sess.clearEvents();
    try sess.emitStreamDelta("fallback", false);
    try std.testing.expectEqual(@as(usize, 1), sess.pending_events.items.len);
    try std.testing.expectEqual(EventKind.stream_text_delta, sess.pending_events.items[0].kind);
    try std.testing.expectEqualStrings("fallback", sess.pending_events.items[0].text);

    // 4. CachedModelSpec tracks overrides and switchApi
    try std.testing.expect(sess.cached_model_spec != null);
    try std.testing.expectEqualStrings("gpt-6-astra", sess.cached_model_spec.?.model);
    try sess.applyTurnOverrides("gpt-5.4", null, null, null);
    try std.testing.expectEqualStrings("gpt-5.4", sess.cached_model_spec.?.model);
    try std.testing.expectEqual(@as(?u64, 1_050_000), sess.cfg.context_window);
    if (comptime build_options.enable_anthropic) {
        try sess.switchApi("claude-opus-5-5", .anthropic, 1300);
        try std.testing.expectEqualStrings("claude-opus-5-5", sess.cached_model_spec.?.model);
        try std.testing.expectEqual(@as(?u64, 1_000_000), sess.cfg.context_window);
    }
}

test "Phase 4 custom tool seam: default bash parity, zero-tool mode across all 3 providers, and invalid tool rejection" {
    const gpa = std.testing.allocator;

    // 1. Default `tools == null`: byte-identical prompt & bash tool schema, zero extra cache rebuilds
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

    // 2. Zero-tool mode (`tools: &.{}`) across Responses, Anthropic (`parallel_tool_calls=false`), and Chat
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
                    // Responses keeps `"tools": []`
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
                    // Anthropic MUST omit `"tools"` AND `"tool_choice"` when empty (even with parallel_tool_calls=false!)
                    try std.testing.expect(parsed.value.object.get("tools") == null);
                    try std.testing.expect(parsed.value.object.get("tool_choice") == null);
                    try std.testing.expectEqualStrings("Custom no-tool system.", json_util.getString(parsed.value, "system").?);

                    // Verify DOM slow path (`wire_cache = null`) matches fast path byte-for-byte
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

        // Fallback `{}` schema in anthropic.convertTools emits `{"type":"object","properties":{}}`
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
                    // Chat Completions MUST omit `"tools"` when empty
                    try std.testing.expect(parsed.value.object.get("tools") == null);

                    // Verify DOM slow path matches fast path byte-for-byte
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

        // Fallback `{}` schema in chat.convertTools emits `{"type":"object","properties":{}}`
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

    // 3. Invalid tool names / schemas rejected in Session.init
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

    // 4. Bash-free image rejection note when `!hasBuiltinBashTool()`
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

test "Phase 4 custom multi-tool parallel execution, is_error, Anthropic coalescing, WireCache coherence, markInterrupted, and switchApi" {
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

    // 1. Anthropic parallel custom tools + is_error + coalesced single user message + WireCache byte parity + journal/metrics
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
                        // Pre-step peek sees 2 executable custom tools (stops before unknown "nonexistent")
                        try std.testing.expectEqual(@as(usize, 2), sess.peekExecutableToolCount(8));
                        // Built-in bash peek sees 0!
                        try std.testing.expectEqual(@as(usize, 0), sess.peekExecutableBashCount(8));
                    } else {
                        // Verify req 2 coalesced ALL 3 tool_results (get_weather ok, lookup_db is_error=true, nonexistent unknown is_error=true)
                        // into a SINGLE Anthropic `role: "user"` message!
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

                        // Verify WireCache + Transcript.serialize + contextTokensFast coherence against DOM slow path!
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

                    // Out-of-order call_id must return error.ToolCallIdMismatch
                    try std.testing.expectError(error.ToolCallIdMismatch, sess.feedToolOutput("toolu_d2", "bad order", false, null, 1210));
                    // Feed with ANSI escape to verify output.zig hygiene runs & no [exit ...] trailer is added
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

        // Verify journal recorded exact tool names (`get_weather`, `lookup_db`) and `is_error`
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

    // 2. markInterrupted on Anthropic with 2 open parallel calls coalesces both into 1 user message with is_error=true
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
        // Next step triggers markInterrupted() -> persist -> done(.interrupted)
        _ = try sess.step(2200);
        try std.testing.expectEqual(SessionStatus.interrupted, sess.status);

        const items = sess.transcript.items.items;
        // [user, assistant(2 tool_use), user(2 coalesced tool_result with is_error=true)]
        try std.testing.expectEqual(@as(usize, 3), items.len);
        try std.testing.expect(anthropic.isToolResultOnlyUserMessage(items[2]));
        const tr_blocks = json_util.getArray(items[2], "content").?;
        try std.testing.expectEqual(@as(usize, 2), tr_blocks.len);
        try std.testing.expectEqual(@as(?bool, true), json_util.getBool(tr_blocks[0], "is_error"));
        try std.testing.expectEqual(@as(?bool, true), json_util.getBool(tr_blocks[1], "is_error"));
    }

    // 3. Cross-provider switchApi (Responses -> Anthropic -> Chat) with parallel custom tools coalesces tool_results
    if (comptime build_options.enable_responses and build_options.enable_anthropic and build_options.enable_chat) {
        var sess = try Session.init(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6.2-sol",
            .stream = false,
            .ws_mode = .off,
            .tools = &custom_tools,
        }, 3000);
        defer sess.deinit();

        try sess.submit("parallel custom switch", null, 3000);
        var req_n: usize = 0;
        for (0..32) |_| {
            const act = try sess.step(3100);
            switch (act) {
                .check_transcript_edit => try sess.feedTranscriptUnchanged(3100),
                .persist => {},
                .http_request => {
                    req_n += 1;
                    if (req_n == 1) {
                        const resp1 =
                            \\{"id":"r1","status":"completed","model":"gpt-6.2-sol","output":[
                            \\ {"type":"function_call","id":"fc1","call_id":"call_sw_1","name":"get_weather","arguments":"{\"city\":\"Tokyo\"}"},
                            \\ {"type":"function_call","id":"fc2","call_id":"call_sw_2","name":"lookup_db","arguments":"{\"id\":9}"}
                            \\],"usage":{"input_tokens":50,"output_tokens":20}}
                        ;
                        try sess.feedHttpResponse(200, null, resp1, 3150);
                    } else {
                        const resp2 =
                            \\{"id":"r2","status":"completed","model":"gpt-6.2-sol","output":[
                            \\ {"type":"message","role":"assistant","content":[{"type":"output_text","text":"switched ok"}]}
                            \\],"usage":{"input_tokens":90,"output_tokens":10}}
                        ;
                        try sess.feedHttpResponse(200, null, resp2, 3250);
                    }
                },
                .tool_exec => |t| {
                    try sess.feedToolOutput(t.call_id, if (std.mem.eql(u8, t.name, "get_weather")) "18C clear" else "row9", false, null, 3200);
                },
                .done => break,
                else => return error.UnexpectedAction,
            }
        }

        try sess.switchApi("claude-opus-5-5", .anthropic, 3300);
        // Converted Anthropic transcript MUST coalesce the 2 consecutive function_call_output items into ONE user message!
        var ant_tr_msgs: usize = 0;
        var ant_tr_blocks: usize = 0;
        for (sess.transcript.items.items) |it| {
            if (anthropic.isToolResultOnlyUserMessage(it)) {
                ant_tr_msgs += 1;
                ant_tr_blocks = json_util.getArray(it, "content").?.len;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), ant_tr_msgs);
        try std.testing.expectEqual(@as(usize, 2), ant_tr_blocks);

        // Switch to Chat and verify custom tool names preserved
        try sess.switchApi("qwen4", .openai_chat, 3400);
        const chat_raw = try sess.transcript.serialize(gpa);
        defer gpa.free(chat_raw);
        try std.testing.expect(std.mem.indexOf(u8, chat_raw, "\"get_weather\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, chat_raw, "\"lookup_db\"") != null);
    }

    // 4. Custom tool named "bash" (is_builtin_bash=false) bypasses bash arg/timeout validation,
    //    while builtinBashToolSpec composed with custom tool validates ONLY built-in bash!
    if (comptime build_options.enable_responses) {
        // 4a. Custom tool named "bash" with arbitrary non-bash args (`{"query":"hi"}`)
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

        // 4b. Composed [builtinBashToolSpec, get_weather] sets is_builtin_bash=true ONLY on bash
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

    // 5. compaction.buildPointerFooter omits bash copy when !hasBuiltinBashTool()
    {
        const no_bash_footer = try compaction_mod.buildPointerFooter(gpa, "/tmp/log", false);
        defer gpa.free(no_bash_footer);
        try std.testing.expect(std.mem.indexOf(u8, no_bash_footer, "bash") == null);
        try std.testing.expect(std.mem.indexOf(u8, no_bash_footer, "Full tool outputs") != null);
    }
}
