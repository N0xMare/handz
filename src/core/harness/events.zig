const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const pmod = @import("../providers/mod.zig");
const config = @import("config.zig");

pub const EditPoint = enum {
    between_turns,
    before_call,
    mid_turn,

    pub fn label(self: EditPoint) []const u8 {
        return switch (self) {
            .between_turns => "between turns",
            .before_call => "before the call",
            .mid_turn => "mid-turn",
        };
    }
};

pub const RetryLayer = enum {
    request,
    stream,
    connection,
    empty,

    pub fn toString(self: RetryLayer) []const u8 {
        return switch (self) {
            .request => "request",
            .stream => "stream",
            .connection => "connection",
            .empty => "empty",
        };
    }
};

pub const NetworkErrorKind = enum {
    connection_refused,
    dns_error,
    timeout,
    tls_cert_error,
    connection_reset,
    other,
};

pub const EventKind = enum {
    model_call,
    stream_text_delta,
    stream_reasoning_delta,
    stream_reasoning_added,
    stream_reasoning_done,
    tool_start,
    tool_end,
    transcript_edit,
    retry,
    transport_fallback,
    compaction_start,
    compaction,
    compaction_failed,
    delivered,
    log,
};

pub const HarnessEvent = struct {
    kind: EventKind,
    turn: u64 = 0,
    text: []u8 = &.{},
    tool_name: []u8 = &.{},
    tool_args_json: []u8 = &.{},
    tool_call_id: []u8 = &.{},
    tool_index: u32 = 0,
    wait_ms: u64 = 0,
    attempt: u32 = 0,
    max_retries: ?u32 = null,
    status_code: ?u16 = null,
    layer: ?RetryLayer = null,
    items_before: usize = 0,
    items_after: usize = 0,
    tokens_before: ?u64 = null,
    tokens_after_est: ?u64 = null,
    steered: bool = false,

    pub fn deinit(self: *HarnessEvent, allocator: Allocator) void {
        if (self.text.len > 0) allocator.free(self.text);
        if (self.tool_name.len > 0) allocator.free(self.tool_name);
        if (self.tool_args_json.len > 0) allocator.free(self.tool_args_json);
        if (self.tool_call_id.len > 0) allocator.free(self.tool_call_id);
    }
};

pub const Action = union(enum) {
    idle,
    check_transcript_edit: EditPoint,
    need_auth_refresh,
    http_request: struct {
        url: []const u8,
        headers: []const pmod.Header,
        body_json: []const u8,
        is_stream: bool,
        use_ws: bool,
        ws_create_frame: ?[]const u8,
        idle_timeout_ms: u64,
        request_num: u64,
        is_compaction: bool,
    },
    tool_exec: struct {
        call_id: []const u8,
        tool_index: u32,
        tool_count: u32,
        name: []const u8,
        command: []const u8,
        description: ?[]const u8,
        timeout_s: u32,
        args_json: []const u8,
        is_builtin_bash: bool,
    },
    sleep: struct {
        wait_ms: u64,
        reason: []const u8,
        layer: RetryLayer,
        attempt: u32,
        max_retries: ?u32,
    },
    persist: struct {
        save_transcript: bool,
        save_last_good: bool,
        save_meta: bool,
    },
    done: struct {
        status: config.SessionStatus,
        summary: []const u8,
    },
};

/// Formats one JSONL journal entry with millisecond timestamp, turn number, kind, and optional JSON object fields.
pub fn formatJournalLine(
    allocator: Allocator,
    now_ms: i64,
    turn: u64,
    kind: []const u8,
    fields_json_obj: []const u8,
) Allocator.Error![]u8 {
    const neg = now_ms < 0;
    const abs_ms: u64 = @abs(now_ms);
    const secs: u64 = abs_ms / 1000;
    const frac_ms: u64 = abs_ms % 1000;
    const sign: []const u8 = if (neg) "-" else "";
    const inner = std.mem.trim(u8, fields_json_obj, " \t\r\n");
    return if (inner.len > 2 and inner[0] == '{' and inner[inner.len - 1] == '}')
        std.fmt.allocPrint(
            allocator,
            "{{\"ts\":{s}{d}.{d:0>3},\"turn\":{d},\"kind\":\"{s}\",{s}}}\n",
            .{ sign, secs, frac_ms, turn, kind, inner[1 .. inner.len - 1] },
        )
    else
        std.fmt.allocPrint(
            allocator,
            "{{\"ts\":{s}{d}.{d:0>3},\"turn\":{d},\"kind\":\"{s}\"}}\n",
            .{ sign, secs, frac_ms, turn, kind },
        );
}

/// Formats a JSONL journal error entry with a JSON-escaped `"error"` field.
pub fn formatJournalErrorLine(
    allocator: Allocator,
    now_ms: i64,
    turn: u64,
    kind: []const u8,
    err_text: []const u8,
) Allocator.Error![]u8 {
    var aa = std.heap.ArenaAllocator.init(allocator);
    defer aa.deinit();
    var jo: json_util.ObjectMap = .empty;
    try json_util.putString(aa.allocator(), &jo, "error", err_text);
    const js = try json_util.stringify(aa.allocator(), json_util.Value{ .object = jo });
    return formatJournalLine(allocator, now_ms, turn, kind, js);
}

test "harness/events: formatJournalLine and formatJournalErrorLine" {
    const gpa = std.testing.allocator;

    const l1 = try formatJournalLine(gpa, 12345, 3, "user", "{\"text\":\"hi\"}");
    defer gpa.free(l1);
    try std.testing.expectEqualStrings("{\"ts\":12.345,\"turn\":3,\"kind\":\"user\",\"text\":\"hi\"}\n", l1);

    const l2 = try formatJournalLine(gpa, -50, 0, "refusal", "{}");
    defer gpa.free(l2);
    try std.testing.expectEqualStrings("{\"ts\":-0.050,\"turn\":0,\"kind\":\"refusal\"}\n", l2);

    const l3 = try formatJournalErrorLine(gpa, 1000, 1, "compaction_failed", "bad \"quote\"\nline2");
    defer gpa.free(l3);
    try std.testing.expectEqualStrings("{\"ts\":1.000,\"turn\":1,\"kind\":\"compaction_failed\",\"error\":\"bad \\\"quote\\\"\\nline2\"}\n", l3);
}
