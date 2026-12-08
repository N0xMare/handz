const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const errors = @import("errors.zig");
const meter = @import("meter.zig");
const prompt_mod = @import("prompt.zig");
const transcript_mod = @import("transcript.zig");
const calltrace_mod = @import("calltrace.zig");
const compaction_mod = @import("compaction.zig");
const pmod = @import("providers/mod.zig");
const responses = @import("providers/responses.zig");
const anthropic = @import("providers/anthropic.zig");
const chat = @import("providers/chat.zig");
const convert = @import("providers/convert.zig");

pub const Value = json_util.Value;

/// Upper bound on internal state-machine transitions per `Session.step()` invocation.
pub const MAX_INTERNAL_STEPS: u16 = 64;
pub const MAX_BACKOFF_SHIFT: u6 = 20;
pub const MAX_CONN_BACKOFF_SHIFT: u6 = 4;
pub const MAX_CONN_RETRY_CAP_MS: u64 = 60_000;

comptime {
    std.debug.assert(MAX_INTERNAL_STEPS >= 16 and MAX_INTERNAL_STEPS <= 512);
    std.debug.assert(json_util.MAX_JSON_DEPTH >= 16);

    const defaults = SessionConfig{};
    std.debug.assert(defaults.request_max_retries <= 100);
    std.debug.assert(defaults.stream_max_retries <= 100);
    std.debug.assert(defaults.bash_timeout_s >= 1 and defaults.bash_timeout_s <= 86_400);
    std.debug.assert(defaults.tool_output_max_chars > 0);
    std.debug.assert(defaults.retry_delay_base_ms > 0);
    std.debug.assert(defaults.connection_retry_base_ms > 0);

    // Verify exponential backoff schedules are monotonically non-decreasing.
    var prev_req: u64 = 0;
    for (0..@as(usize, MAX_BACKOFF_SHIFT) + 1) |s| {
        const cur = defaults.retry_delay_base_ms *| (@as(u64, 1) << @intCast(s));
        std.debug.assert(cur >= prev_req);
        prev_req = cur;
    }
    var prev_conn: u64 = 0;
    for (0..8) |i| {
        const shift: u6 = @intCast(@min(i, MAX_CONN_BACKOFF_SHIFT));
        const cur = @min(defaults.connection_retry_base_ms <<| shift, MAX_CONN_RETRY_CAP_MS);
        std.debug.assert(cur >= prev_conn and cur <= MAX_CONN_RETRY_CAP_MS);
        prev_conn = cur;
    }
}

pub const AuthMode = enum {
    auto,
    chatgpt,
    api_key,
    none,

    pub fn fromString(s: []const u8) AuthMode {
        if (std.ascii.eqlIgnoreCase(s, "chatgpt")) return .chatgpt;
        if (std.ascii.eqlIgnoreCase(s, "api_key")) return .api_key;
        if (std.ascii.eqlIgnoreCase(s, "none")) return .none;
        return .auto;
    }

    pub fn toString(self: AuthMode) []const u8 {
        return switch (self) {
            .auto => "auto",
            .chatgpt => "chatgpt",
            .api_key => "api_key",
            .none => "none",
        };
    }
};

pub const WsMode = enum {
    auto,
    on,
    off,

    pub fn fromString(s: []const u8) WsMode {
        if (std.ascii.eqlIgnoreCase(s, "on") or std.ascii.eqlIgnoreCase(s, "true")) return .on;
        if (std.ascii.eqlIgnoreCase(s, "off") or std.ascii.eqlIgnoreCase(s, "false")) return .off;
        return .auto;
    }

    pub fn toString(self: WsMode) []const u8 {
        return switch (self) {
            .auto => "auto",
            .on => "on",
            .off => "off",
        };
    }
};

pub const SessionStatus = enum {
    idle,
    running,
    done,
    replied,
    stopped_max_turns,
    stopped_max_cost,
    stopped_refusal,
    stopped_usage_limit,
    context_full,
    interrupted,
    @"error",

    pub fn toString(self: SessionStatus) []const u8 {
        return switch (self) {
            .idle => "idle",
            .running => "running",
            .done => "done",
            .replied => "replied",
            .stopped_max_turns => "stopped_max_turns",
            .stopped_max_cost => "stopped_max_cost",
            .stopped_refusal => "stopped_refusal",
            .stopped_usage_limit => "stopped_usage_limit",
            .context_full => "context_full",
            .interrupted => "interrupted",
            .@"error" => "error",
        };
    }

    pub fn isErrorExit(self: SessionStatus) bool {
        return self == .@"error" or self == .stopped_usage_limit;
    }
};

pub const SessionConfig = struct {
    provider: pmod.ProviderKind = pmod.defaultEnabledProvider(),
    model: []const u8 = "gpt-6-astra",
    api_base: []const u8 = "https://api.openai.com/v1",
    api_key_env: ?[]const u8 = "OPENAI_API_KEY",
    auth_mode: AuthMode = .auto,
    stream: bool = true,
    is_chatgpt_plan: bool = false,
    prompt_cache_key: bool = true,
    reasoning_effort: ?[]const u8 = "high",
    reasoning_summary: ?[]const u8 = null,
    service_tier: ?[]const u8 = null,
    speed: ?[]const u8 = null,
    progress_updates: bool = false,
    max_output_tokens: ?u64 = null,
    parallel_tool_calls: bool = true,
    keep_reasoning_items: bool = true,
    compaction: compaction_mod.Settings = .{},
    workdir: []const u8 = ".",
    bash_timeout_s: u32 = 120,
    shell_mode: prompt_mod.ShellMode = .login,
    tool_output_max_chars: usize = 40_000,
    status_line: bool = true,
    max_turns: ?u64 = 1000,
    max_cost_usd: ?f64 = null,
    pricing_override: ?meter.ModelPricing = null,
    context_window: ?u64 = null,
    send_reasoning: pmod.SendReasoningMode = .auto,
    mid_turn_steering: pmod.MidTurnSteering = .auto,
    request_extra_json: ?[]const u8 = null,
    retry_budget_s: ?f64 = null,
    request_max_retries: u32 = 4,
    stream_max_retries: u32 = 5,
    unbounded_connection_retries: bool = true,
    stream_idle_timeout_ms: u64 = 300_000,
    interactive: bool = false,
    steerable: bool = false,
    ws_mode: WsMode = .auto,
    transcript_path: []const u8 = "transcript.json",
    user_name: []const u8 = "root",
    session_id: []const u8 = "00000000000040008000000000000001",
    prompt_template: []const u8 = prompt_mod.PROMPT_MD,
    user_agent: []const u8 = "handz/0.1.0",
    accounts: []const meter.AccountMapping = &.{},
    extra_headers: []const pmod.Header = &.{},
    token: ?[]const u8 = null,
    auth_kind: []const u8 = "none",
    retry_delay_base_ms: u64 = 200,
    connection_retry_base_ms: u64 = 5000,
    /// Optional image materializer hook for Anthropic local image paths.
    image_loader_ctx: ?*anyopaque = null,
    image_loader_fn: ?*const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8) pmod.ImageLoadResult = null,
};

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
        name: []const u8,
        command: []const u8,
        description: ?[]const u8,
        timeout_s: u32,
        args_json: []const u8,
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
        status: SessionStatus,
        summary: []const u8,
    },
};

const QueuedMessage = struct {
    text: []u8,
    images_json: []u8, // JSON array string (empty or `[]` when text-only)

    fn deinit(self: *QueuedMessage, allocator: Allocator) void {
        allocator.free(self.text);
        if (self.images_json.len > 0) allocator.free(self.images_json);
    }

    fn hasImages(self: QueuedMessage) bool {
        return self.images_json.len > 2;
    }
};

pub const PendingToolCall = struct {
    call_id: []u8,
    name: []u8,
    arguments: []u8,
    invalid: ?[]u8,
    command: []u8,
    description: ?[]u8,
    timeout_s: u32,
    immediate_error: ?[]u8,

    fn deinit(self: *PendingToolCall, allocator: Allocator) void {
        allocator.free(self.call_id);
        allocator.free(self.name);
        allocator.free(self.arguments);
        if (self.invalid) |v| allocator.free(v);
        if (self.command.len > 0) allocator.free(self.command);
        if (self.description) |v| allocator.free(v);
        if (self.immediate_error) |v| allocator.free(v);
    }
};

pub const PendingCall = PendingToolCall;

const DisabledStream = struct {
    fn deinit(_: *@This()) void {}
};

const StreamUnion = union(enum) {
    none,
    responses: if (build_options.enable_responses) responses.StreamAssembler else DisabledStream,
    anthropic: if (build_options.enable_anthropic) anthropic.StreamAssembler else DisabledStream,
    chat: if (build_options.enable_chat) chat.StreamAssembler else DisabledStream,
    ws: if (build_options.enable_responses) responses.WsChain else DisabledStream,

    fn deinit(self: *StreamUnion) void {
        switch (self.*) {
            .none => {},
            .responses => |*s| if (comptime build_options.enable_responses) s.deinit(),
            .anthropic => |*s| if (comptime build_options.enable_anthropic) s.deinit(),
            .chat => |*s| if (comptime build_options.enable_chat) s.deinit(),
            .ws => |*w| if (comptime build_options.enable_responses) w.deinit(),
        }
        self.* = .none;
    }
};

const CompactionState = struct {
    active: bool = false,
    force: bool = false,
    need_before_call_finish: bool = false,
    tokens_before: u64 = 0,
    original_sha: [64]u8 = @splat(0),
    stage: u8 = 0, // 0 = history, 1 = prefix (if split)
    has_split_prefix: bool = false,
    history_prompt: ?[]u8 = null,
    prefix_prompt: ?[]u8 = null,
    parts: std.ArrayList([]u8) = .empty,
    kept_cut: usize = 0,
    saved_last_context: u64 = 0,
    saved_context_est: ?u64 = null,
    original_items_count: usize = 0,

    fn reset(self: *CompactionState, allocator: Allocator) void {
        self.active = false;
        self.force = false;
        self.need_before_call_finish = false;
        self.stage = 0;
        self.has_split_prefix = false;
        if (self.history_prompt) |p| allocator.free(p);
        self.history_prompt = null;
        if (self.prefix_prompt) |p| allocator.free(p);
        self.prefix_prompt = null;
        for (self.parts.items) |part| allocator.free(part);
        self.parts.clearRetainingCapacity();
    }

    fn deinit(self: *CompactionState, allocator: Allocator) void {
        self.reset(allocator);
        self.parts.deinit(allocator);
    }
};

const Phase = enum {
    idle,
    submit_check_edit,
    turn_start,
    before_call_check_edit,
    prepare_call,
    awaiting_auth_refresh,
    awaiting_http,
    awaiting_sleep,
    executing_tools,
    mid_turn_check_edit,
    finish_turn_persist,
    compaction_check_concurrent_edit,
    done,
};

const ModelCallFailure = struct {
    status: u16,
    code: ?[]u8 = null,
    body: []u8,
    retry_after_s: ?f64 = null,
    is_network: bool = false,
    net_kind: NetworkErrorKind = .other,
    is_stream_interrupted: bool = false,
    is_stream_failure: bool = false,
    is_json_decode: bool = false,
    response_started: bool = false,
    error_type: []const u8 = "ModelError",

    fn deinit(self: *ModelCallFailure, allocator: Allocator) void {
        if (self.code) |c| allocator.free(c);
        allocator.free(self.body);
    }
};

/// 100% Sans-IO FreeHand core coding-agent state machine.
pub const Session = struct {
    gpa: Allocator,
    cfg: SessionConfig,
    rendered_prompt: []u8,
    transcript: transcript_mod.Transcript,
    trace: calltrace_mod.TraceEncoder,
    meta: meter.Meta = .{},
    status: SessionStatus = .idle,
    finish_summary: []u8 = &.{},

    // Turn & loop state
    phase: Phase = .idle,
    start_turn: u64 = 0,
    cancelled: bool = false,
    empty_replies: u32 = 0,
    overflow_compacted: bool = false,
    context_est: ?u64 = null,
    ws_off: bool = false,
    no_stream_options: bool = false,
    progress_reminder: ?prompt_mod.ProgressReminder = null,

    // Rolling Anthropic cache breakpoints (last 3 wire message counts)
    request_ends: [3]usize = .{ 0, 0, 0 },
    request_ends_len: usize = 0,

    // Compaction baseline checkpoint
    compaction_checkpoint: ?compaction_mod.UsageCheckpoint = null,
    pending_checkpoint: ?compaction_mod.UsageCheckpoint = null,
    compaction: CompactionState = .{},

    // Notes & inbox
    notes: std.ArrayList([]u8) = .empty,
    inbox: std.ArrayList(QueuedMessage) = .empty,
    pending_submit_text: ?[]u8 = null,
    pending_submit_images: ?[]u8 = null,

    // Active HTTP/WS call state
    built_req: ?pmod.BuiltRequest = null,
    ws_create_frame: ?[]u8 = null,
    active_stream: StreamUnion = .none,
    active_req_num: ?u64 = null,
    active_req_start_ms: i64 = 0,
    active_response_started: bool = false,
    active_last_transport_ws: bool = false,
    active_summary_buf: std.ArrayList(u8) = .empty,
    pending_summaries: std.ArrayList([]u8) = .empty,

    // 2-tier retry counters for current model call
    req_retries: u32 = 0,
    stream_retries: u32 = 0,
    conn_retries: u32 = 0,
    unreadable_retries: u32 = 0,
    auth_refreshed: bool = false,
    retry_waited_s: f64 = 0.0,
    pending_sleep_ms: u64 = 0,
    pending_sleep_reason: []u8 = &.{},
    pending_sleep_layer: RetryLayer = .stream,
    pending_sleep_attempt: u32 = 0,
    pending_sleep_max: ?u32 = null,
    pending_sleep_is_empty: bool = false,

    // Tool execution queue for current turn
    pending_calls: std.ArrayList(PendingToolCall) = .empty,
    next_call_idx: usize = 0,
    started_call_idx: usize = 0,
    current_turn_reply: []u8 = &.{},
    current_turn_incomplete: bool = false,

    // Owned per-turn override strings (freed on overwrite and in deinit)
    override_model: ?[]u8 = null,
    override_effort: ?[]u8 = null,
    override_speed: ?[]u8 = null,
    override_service_tier: ?[]u8 = null,

    // Persistence & outbound queues (drained by host/runner)
    need_persist_after: Phase = .idle,
    persist_save_transcript: bool = false,
    persist_save_last_good: bool = false,
    persist_save_meta: bool = false,
    pending_events: std.ArrayList(HarnessEvent) = .empty,
    pending_journal: std.ArrayList([]u8) = .empty,

    // Deterministic PRNG state for retry jitter (0.9..1.1) — sans-IO!
    prng: std.Random.DefaultPrng,

    pub fn init(gpa: Allocator, cfg: SessionConfig, now_ms: i64) !Session {
        if (!cfg.provider.isEnabled()) return error.ProviderDisabled;
        const rendered = try prompt_mod.renderPrompt(
            gpa,
            cfg.prompt_template,
            cfg.transcript_path,
            cfg.provider.imagePartLabel(),
            cfg.interactive,
            cfg.progress_updates,
        );
        errdefer gpa.free(rendered);

        var s = Session{
            .gpa = gpa,
            .cfg = cfg,
            .rendered_prompt = rendered,
            .transcript = transcript_mod.Transcript.init(gpa),
            .trace = calltrace_mod.TraceEncoder.init(gpa),
            .meta = .{ .t0_ms = now_ms },
            .prng = std.Random.DefaultPrng.init(@bitCast(now_ms ^ 0x517cc1b727220a95)),
        };
        if (s.cfg.context_window == null) {
            s.cfg.context_window = meter.lookupContextWindowForHost(s.cfg.api_base, s.cfg.model);
        }
        return s;
    }

    pub fn deinit(self: *Session) void {
        self.gpa.free(self.rendered_prompt);
        self.transcript.deinit();
        self.trace.deinit();
        if (self.finish_summary.len > 0) self.gpa.free(self.finish_summary);
        self.compaction.deinit(self.gpa);
        for (self.notes.items) |n| self.gpa.free(n);
        self.notes.deinit(self.gpa);
        for (self.inbox.items) |*q| q.deinit(self.gpa);
        self.inbox.deinit(self.gpa);
        if (self.pending_submit_text) |t| self.gpa.free(t);
        if (self.pending_submit_images) |im| self.gpa.free(im);
        self.clearActiveRequest();
        self.active_summary_buf.deinit(self.gpa);
        for (self.pending_summaries.items) |ps| self.gpa.free(ps);
        self.pending_summaries.deinit(self.gpa);
        if (self.pending_sleep_reason.len > 0) self.gpa.free(self.pending_sleep_reason);
        self.clearPendingCalls();
        self.pending_calls.deinit(self.gpa);
        if (self.current_turn_reply.len > 0) self.gpa.free(self.current_turn_reply);
        if (self.override_model) |s| self.gpa.free(s);
        if (self.override_effort) |s| self.gpa.free(s);
        if (self.override_speed) |s| self.gpa.free(s);
        if (self.override_service_tier) |s| self.gpa.free(s);
        self.clearEvents();
        self.pending_events.deinit(self.gpa);
        self.clearJournal();
        self.pending_journal.deinit(self.gpa);
    }

    pub fn clearEvents(self: *Session) void {
        for (self.pending_events.items) |*ev| ev.deinit(self.gpa);
        self.pending_events.clearRetainingCapacity();
    }

    pub fn clearJournal(self: *Session) void {
        for (self.pending_journal.items) |l| self.gpa.free(l);
        self.pending_journal.clearRetainingCapacity();
    }

    fn clearPendingCalls(self: *Session) void {
        for (self.pending_calls.items) |*c| c.deinit(self.gpa);
        self.pending_calls.clearRetainingCapacity();
        self.next_call_idx = 0;
        self.started_call_idx = 0;
    }

    fn clearActiveRequest(self: *Session) void {
        if (self.built_req) |*br| {
            br.deinit();
            self.built_req = null;
        }
        if (self.ws_create_frame) |f| {
            self.gpa.free(f);
            self.ws_create_frame = null;
        }
        self.active_stream.deinit();
        self.active_req_num = null;
        self.active_response_started = false;
    }

    fn resetRetryCounters(self: *Session) void {
        self.req_retries = 0;
        self.stream_retries = 0;
        self.conn_retries = 0;
        self.unreadable_retries = 0;
        self.auth_refreshed = false;
        self.retry_waited_s = 0.0;
    }

    pub fn rerenderPrompt(self: *Session) !void {
        const next = try prompt_mod.renderPrompt(
            self.gpa,
            self.cfg.prompt_template,
            self.cfg.transcript_path,
            self.cfg.provider.imagePartLabel(),
            self.cfg.interactive,
            self.cfg.progress_updates,
        );
        self.gpa.free(self.rendered_prompt);
        self.rendered_prompt = next;
    }

    /// Submit a user prompt (or initial task) to run until completion / stop condition.
    pub fn submit(self: *Session, text: []const u8, images_json: ?[]const u8, now_ms: i64) !void {
        self.cancelled = false;
        self.status = .running;
        self.start_turn = self.meta.turn;
        self.empty_replies = 0;
        self.overflow_compacted = false;
        self.progress_reminder = if (self.cfg.progress_updates) prompt_mod.ProgressReminder.init(now_ms) else null;
        if (self.finish_summary.len > 0) {
            self.gpa.free(self.finish_summary);
            self.finish_summary = &.{};
        }
        if (self.pending_submit_text) |old| self.gpa.free(old);
        self.pending_submit_text = try self.gpa.dupe(u8, text);
        if (self.pending_submit_images) |old| self.gpa.free(old);
        self.pending_submit_images = if (images_json) |im| try self.gpa.dupe(u8, im) else null;
        self.phase = .submit_check_edit;
    }

    /// Resume a headless session whose `transcript.json` already contains items (no new user message).
    pub fn startHeadlessResume(self: *Session, now_ms: i64) !void {
        self.cancelled = false;
        self.status = .running;
        self.start_turn = self.meta.turn;
        self.empty_replies = 0;
        self.overflow_compacted = false;
        self.progress_reminder = if (self.cfg.progress_updates) prompt_mod.ProgressReminder.init(now_ms) else null;
        _ = try self.repairToolPairs(now_ms);
        self.phase = .turn_start;
    }

    /// Queue a message while the model is working. If a live WS call is active and no image
    /// message is waiting ahead of it, returns a `response.steer` JSON frame for immediate send!
    pub fn queueSteer(self: *Session, text: []const u8, images_json: ?[]const u8) !?[]u8 {
        try self.inbox.append(self.gpa, .{
            .text = try self.gpa.dupe(u8, text),
            .images_json = if (images_json) |im| try self.gpa.dupe(u8, im) else &.{},
        });
        for (self.inbox.items) |item| {
            if (item.hasImages()) return null;
        }
        if (comptime build_options.enable_responses) {
            if (self.active_stream == .ws) {
                return try self.active_stream.ws.queueSteer(text);
            }
        }
        return null;
    }

    pub fn unqueueSteer(self: *Session, text: []const u8) bool {
        var idx = self.inbox.items.len;
        while (idx > 0) {
            idx -= 1;
            if (std.mem.eql(u8, self.inbox.items[idx].text, text)) {
                if (self.active_stream == .ws and !self.inbox.items[idx].hasImages()) {
                    return false;
                }
                var removed = self.inbox.orderedRemove(idx);
                removed.deinit(self.gpa);
                return true;
            }
        }
        return false;
    }

    pub fn cancel(self: *Session) void {
        self.cancelled = true;
    }

    /// Transitions the session into a terminal status (e.g. when stopped externally by a
    /// `pre_turn` hook), updating `status`, `finish_summary`, and the terminal journal entry.
    pub fn stopWith(self: *Session, status: SessionStatus, summary: []const u8, now_ms: i64) !void {
        try self.finishWith(status, summary, now_ms);
    }

    /// Close any tool calls left without a result after user interruption (`Agent.interrupted`).
    pub fn markInterrupted(self: *Session, now_ms: i64) !void {
        self.clearActiveRequest();
        self.clearPendingCalls();
        self.compaction.reset(self.gpa);

        const open = try self.providerOpenCalls(self.gpa);
        defer {
            for (open) |cid| self.gpa.free(cid);
            self.gpa.free(open);
        }
        for (open) |cid| {
            const tr = try self.providerToolResult(self.transcript.allocator(), cid, "[interrupted by the user before this finished]");
            try self.transcript.appendOwned(tr);
        }
        try self.notes.append(self.gpa, try self.gpa.dupe(u8, "[harness] the user interrupted your previous turn."));
        try self.appendJournal(now_ms, "interrupt", "{}");
        self.status = .interrupted;
        self.cancelled = false;
        self.setFinishSummary("interrupted by the user") catch {};
        self.schedulePersist(.done, true, true, true);
        self.phase = .done;

        std.debug.assert(self.phase == .done);
        std.debug.assert(self.status == .interrupted);
        std.debug.assert(!self.cancelled);
        std.debug.assert(self.built_req == null);
        std.debug.assert(self.pending_calls.items.len == 0);
        std.debug.assert(!self.compaction.active);
        std.debug.assert(self.persist_save_transcript and self.persist_save_meta);
    }

    /// Switch provider/model between turns (`Agent.switch_api`).
    pub fn switchApi(self: *Session, new_model: []const u8, new_provider: pmod.ProviderKind, now_ms: i64) !void {
        const old_provider = self.cfg.provider;
        const old_model = self.cfg.model;
        if (!old_provider.isEnabled() or !new_provider.isEnabled()) return error.ProviderDisabled;
        const before_len = self.transcript.items.items.len;

        if (old_provider != new_provider) {
            if (comptime pmod.enabled_provider_count >= 2) {
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arena.deinit();
                const converted = try convert.convert(arena.allocator(), self.transcript.items.items, old_provider, new_provider);
                try self.transcript.replaceItemsClone(converted.items);
            } else {
                return error.ProviderDisabled;
            }
        }

        self.cfg.provider = new_provider;
        self.cfg.model = new_model;
        self.cfg.context_window = meter.lookupContextWindowForHost(self.cfg.api_base, new_model);
        try self.rerenderPrompt();
        self.request_ends_len = 0;
        self.transcript.edited_pending = false;

        if (before_len > 0) {
            const note = try std.fmt.allocPrint(
                self.gpa,
                "[harness] the person switched the model from {s} to {s}. {s} was converted to the {s} API format; earlier reasoning could not be carried over.",
                .{ old_model, new_model, self.cfg.transcript_path, new_provider.formatName() },
            );
            try self.notes.append(self.gpa, note);
            const jdata = try std.fmt.allocPrint(
                self.gpa,
                "{{\"model\":\"{s}\",\"before\":\"{s}\",\"after\":\"{s}\",\"items_before\":{d},\"items_after\":{d}}}",
                .{ new_model, old_provider.toString(), new_provider.toString(), before_len, self.transcript.items.items.len },
            );
            defer self.gpa.free(jdata);
            try self.appendJournal(now_ms, "api_switch", jdata);
        }
    }

    pub fn repairToolPairs(self: *Session, now_ms: i64) !usize {
        const added = try self.providerPairCalls(transcript_mod.NO_RESULT);
        if (added > 0) {
            const note = try std.fmt.allocPrint(
                self.gpa,
                "[harness] {d} tool call(s) had no result because the agent process stopped before they returned; each got an error result. Re-run them if still needed.",
                .{added},
            );
            try self.notes.append(self.gpa, note);
            const jdata = try std.fmt.allocPrint(self.gpa, "{{\"added\":{d}}}", .{added});
            defer self.gpa.free(jdata);
            try self.appendJournal(now_ms, "tool_result_repair", jdata);
        }
        return added;
    }

    /// Main Sans-IO step loop: call repeatedly until `.done` or `.idle`.
    pub fn step(self: *Session, now_ms: i64) !Action {
        if (self.cancelled and self.phase != .done and self.phase != .idle) {
            std.debug.assert(self.cancelled);
            try self.markInterrupted(now_ms);
        }

        var internal_steps: u16 = 0;
        while (internal_steps < MAX_INTERNAL_STEPS) : (internal_steps += 1) {
            if (self.drainPersistAction()) |act| return act;

            switch (self.phase) {
                .idle => return .idle,
                .done => {
                    std.debug.assert(!self.persist_save_transcript and !self.persist_save_meta);
                    std.debug.assert(self.status != .idle and self.status != .running);
                    return .{ .done = .{ .status = self.status, .summary = self.finish_summary } };
                },
                .submit_check_edit => return .{ .check_transcript_edit = .between_turns },
                .turn_start => if (try self.stepTurnStart(now_ms)) |act| return act,
                .before_call_check_edit => try self.stepBeforeCall(now_ms),
                .prepare_call => if (try self.stepPrepareCall(now_ms)) |act| return act,
                .awaiting_auth_refresh => {
                    std.debug.assert(self.auth_refreshed);
                    std.debug.assert(self.built_req == null);
                    return .need_auth_refresh;
                },
                .awaiting_http => return self.buildAwaitingHttpAction(),
                .awaiting_sleep => return self.buildAwaitingSleepAction(),
                .executing_tools => if (try self.stepExecutingTools(now_ms)) |act| return act,
                .mid_turn_check_edit => try self.stepMidTurnAfterEdit(now_ms),
                .finish_turn_persist => try self.stepFinishTurnPersist(now_ms),
                .compaction_check_concurrent_edit => {
                    std.debug.assert(self.compaction.active);
                    const act: Action = .{ .check_transcript_edit = .before_call };
                    std.debug.assert(act == .check_transcript_edit);
                    return act;
                },
            }
        }

        std.debug.assert(internal_steps < MAX_INTERNAL_STEPS);
        return .idle;
    }

    fn drainPersistAction(self: *Session) ?Action {
        if (!self.persist_save_transcript and !self.persist_save_meta) return null;
        std.debug.assert(!self.persist_save_last_good or self.persist_save_transcript);
        const act = Action{ .persist = .{
            .save_transcript = self.persist_save_transcript,
            .save_last_good = self.persist_save_last_good,
            .save_meta = self.persist_save_meta,
        } };
        self.persist_save_transcript = false;
        self.persist_save_last_good = false;
        self.persist_save_meta = false;
        return act;
    }

    fn stepTurnStart(self: *Session, now_ms: i64) !?Action {
        if (self.cancelled) {
            std.debug.assert(self.cancelled);
            try self.markInterrupted(now_ms);
            return null;
        }
        if (self.cfg.max_turns) |mt| {
            if (self.meta.turn - self.start_turn >= mt) {
                const msg = try std.fmt.allocPrint(self.gpa, "max_turns={d} reached", .{mt});
                defer self.gpa.free(msg);
                try self.finishWith(.stopped_max_turns, msg, now_ms);
                return null;
            }
        }
        if (self.cfg.max_cost_usd) |mc| {
            if (self.meta.cost_usd >= mc) {
                var cost_buf: [48]u8 = undefined;
                const msg = try std.fmt.allocPrint(self.gpa, "max_cost_usd={s} reached", .{json_util.formatCompactFloat(&cost_buf, mc)});
                defer self.gpa.free(msg);
                try self.finishWith(.stopped_max_cost, msg, now_ms);
                return null;
            }
        }
        self.phase = .before_call_check_edit;
        return .{ .check_transcript_edit = .before_call };
    }

    fn stepBeforeCall(self: *Session, now_ms: i64) !void {
        // Already checked by feedTranscriptDisk; flush notes & pending inbox
        try self.flushNotes();
        try self.drainInbox(now_ms);
        self.meta.turn += 1;

        // Proactive compaction already triggered externally (e.g. via hook)
        if (self.compaction.active) {
            self.compaction.original_items_count = self.transcript.items.items.len;
            self.compaction.need_before_call_finish = true;
            self.resetRetryCounters();
            self.phase = .prepare_call;
            return;
        }

        // Proactive threshold compaction (if enabled and not already compacted)
        if (self.cfg.compaction.enabled and !self.overflow_compacted) {
            if (try self.maybeBeginCompaction(false, now_ms)) {
                self.compaction.need_before_call_finish = true;
                self.resetRetryCounters();
                self.phase = .prepare_call;
                return;
            }
        }

        try self.finishBeforeCallSetup(now_ms);
    }

    fn finishBeforeCallSetup(self: *Session, now_ms: i64) !void {
        if (self.cfg.max_cost_usd) |mc| {
            if (self.meta.cost_usd >= mc) {
                var cost_buf: [48]u8 = undefined;
                const msg = try std.fmt.allocPrint(self.gpa, "max_cost_usd={s} reached", .{json_util.formatCompactFloat(&cost_buf, mc)});
                defer self.gpa.free(msg);
                try self.finishWith(.stopped_max_cost, msg, now_ms);
                return;
            }
        }

        if (self.progress_reminder) |*rem| {
            if (rem.note(now_ms)) |note_txt| {
                try self.providerAddNote(note_txt);
                const jdata = try std.fmt.allocPrint(self.gpa, "{{\"count\":{d}}}", .{rem.sent});
                defer self.gpa.free(jdata);
                try self.appendJournal(now_ms, "progress_reminder", jdata);
                self.schedulePersist(.prepare_call, true, !self.transcript.edited_pending, false);
            }
        }

        try self.emitEvent(.{ .kind = .model_call, .turn = self.meta.turn });
        if (self.cfg.compaction.enabled) {
            self.pending_checkpoint = try self.buildUsageCheckpoint();
        } else {
            self.pending_checkpoint = null;
        }
        self.resetRetryCounters();
        self.phase = .prepare_call;
    }

    fn stepPrepareCall(self: *Session, now_ms: i64) !?Action {
        if (self.cancelled) {
            std.debug.assert(self.cancelled);
            try self.markInterrupted(now_ms);
            return null;
        }
        return try self.buildAndStartModelRequest(now_ms);
    }

    fn buildAwaitingHttpAction(self: *const Session) Action {
        std.debug.assert(self.built_req != null);
        std.debug.assert(self.active_req_num != null);
        const br = &self.built_req.?;
        return .{ .http_request = .{
            .url = br.url,
            .headers = br.headers,
            .body_json = br.body_json,
            .is_stream = br.stream,
            .use_ws = self.active_last_transport_ws,
            .ws_create_frame = self.ws_create_frame,
            .idle_timeout_ms = self.cfg.stream_idle_timeout_ms,
            .request_num = self.active_req_num orelse 0,
            .is_compaction = self.compaction.active,
        } };
    }

    fn buildAwaitingSleepAction(self: *const Session) Action {
        std.debug.assert(self.built_req == null);
        return .{ .sleep = .{
            .wait_ms = self.pending_sleep_ms,
            .reason = self.pending_sleep_reason,
            .layer = self.pending_sleep_layer,
            .attempt = self.pending_sleep_attempt,
            .max_retries = self.pending_sleep_max,
        } };
    }

    fn markToolCallStarted(self: *Session, idx: usize, now_ms: i64) !void {
        if (idx < self.started_call_idx) return;
        const call = &self.pending_calls.items[idx];
        const tool_num: u32 = @intCast(idx + 1);
        self.meta.tool_calls += 1;

        {
            var aa_arena = std.heap.ArenaAllocator.init(self.gpa);
            defer aa_arena.deinit();
            var j_obj: json_util.ObjectMap = .empty;
            try json_util.putString(aa_arena.allocator(), &j_obj, "tool", call.name);
            try json_util.putString(aa_arena.allocator(), &j_obj, "args", call.arguments);
            const js = try json_util.stringify(aa_arena.allocator(), Value{ .object = j_obj });
            try self.appendJournal(now_ms, "tool_call", js);
        }

        try self.emitEvent(.{
            .kind = .tool_start,
            .turn = self.meta.turn,
            .tool_name = try self.gpa.dupe(u8, call.name),
            .tool_args_json = try self.gpa.dupe(u8, call.arguments),
            .tool_call_id = try self.gpa.dupe(u8, call.call_id),
            .tool_index = tool_num,
        });
        self.started_call_idx = idx + 1;
    }

    fn stepExecutingTools(self: *Session, now_ms: i64) !?Action {
        std.debug.assert(self.next_call_idx <= self.pending_calls.items.len);
        if (self.cancelled) {
            std.debug.assert(self.cancelled);
            try self.markInterrupted(now_ms);
            return null;
        }
        while (self.next_call_idx < self.pending_calls.items.len) {
            const idx = self.next_call_idx;
            const call = &self.pending_calls.items[idx];
            const tool_num: u32 = @intCast(idx + 1);
            try self.markToolCallStarted(idx, now_ms);

            if (call.immediate_error) |err_msg| {
                try self.recordToolResultInternal(call.call_id, call.name, err_msg);
                self.next_call_idx += 1;
                continue;
            }

            if (!std.mem.eql(u8, call.name, "bash")) {
                const unk = try std.fmt.allocPrint(self.gpa, "unknown tool {s}", .{call.name});
                defer self.gpa.free(unk);
                try self.recordToolResultInternal(call.call_id, call.name, unk);
                self.next_call_idx += 1;
                continue;
            }

            return .{ .tool_exec = .{
                .call_id = call.call_id,
                .tool_index = tool_num,
                .name = call.name,
                .command = call.command,
                .description = call.description,
                .timeout_s = call.timeout_s,
                .args_json = call.arguments,
            } };
        }
        self.phase = .mid_turn_check_edit;
        return .{ .check_transcript_edit = .mid_turn };
    }

    fn stepMidTurnAfterEdit(self: *Session, now_ms: i64) !void {
        // Already adopted by feedTranscriptDisk; flush notes + status line + persist
        try self.flushNotes();
        if (self.cfg.status_line) {
            const sline = try self.meta.formatStatusLine(self.gpa, self.cfg.context_window, now_ms);
            defer self.gpa.free(sline);
            try self.providerAddNote(sline);
            if (sline.len > 10) {
                const log_msg = try std.fmt.allocPrint(
                    self.gpa,
                    "{s} | {d} tool calls | {d} items",
                    .{ sline[10..], self.pending_calls.items.len, self.transcript.items.items.len },
                );
                try self.emitEvent(.{ .kind = .log, .turn = self.meta.turn, .text = log_msg });
            }
        }
        self.phase = .finish_turn_persist;
        self.schedulePersist(.finish_turn_persist, true, true, true);
    }

    fn stepFinishTurnPersist(self: *Session, now_ms: i64) !void {
        const had_calls = self.pending_calls.items.len > 0;
        const incomplete = self.current_turn_incomplete;
        self.clearPendingCalls();
        if (!had_calls and !incomplete) {
            const final_status: SessionStatus = if (self.cfg.interactive) .replied else .done;
            try self.finishWith(final_status, self.current_turn_reply, now_ms);
            return;
        }
        self.phase = .turn_start;
    }

    // ---- Host feed methods --------------------------------------------------

    /// Host feeds the current on-disk `transcript.json` bytes (or `null` if file missing/unreadable)
    /// in response to `.check_transcript_edit`.
    pub fn feedTranscriptDisk(self: *Session, disk_bytes: ?[]const u8, now_ms: i64) !void {
        const when: EditPoint = switch (self.phase) {
            .submit_check_edit => .between_turns,
            .before_call_check_edit => .before_call,
            .mid_turn_check_edit => .mid_turn,
            .compaction_check_concurrent_edit => .before_call,
            else => .before_call,
        };

        if (disk_bytes) |raw| {
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            const outcome = try self.transcript.adoptDiskBytes(scratch.allocator(), raw);
            switch (outcome) {
                .unchanged => {},
                .parse_error => |msg| {
                    try self.notes.append(self.gpa, try self.gpa.dupe(u8, msg));
                },
                .adopted => |ad| {
                    try self.trace.recordEdit(
                        self.meta.turn,
                        when.label(),
                        @as(f64, @floatFromInt(now_ms)) / 1000.0,
                        ad.old_items,
                        ad.new_items,
                    );
                    self.meta.transcript_edits += 1;
                    try self.notes.append(self.gpa, try self.gpa.dupe(u8, ad.note));

                    const t0 = self.context_est orelse self.meta.last_context_tokens;
                    const est = try transcript_mod.estimateTokens(self.gpa, t0, ad.old_items, ad.new_items);
                    self.context_est = est.est;

                    const viewed = if (when != .between_turns)
                        try transcript_mod.viewedImages(self.gpa, ad.old_items, ad.new_items)
                    else
                        null;
                    defer if (viewed) |v| self.gpa.free(v);

                    try self.emitEvent(.{
                        .kind = .transcript_edit,
                        .turn = self.meta.turn,
                        .text = try self.gpa.dupe(u8, when.label()),
                        .items_before = ad.items_before,
                        .items_after = ad.items_after,
                        .tokens_before = if (t0 > 0) t0 else null,
                        .tokens_after_est = est.est,
                    });

                    const jdata = try std.fmt.allocPrint(
                        self.gpa,
                        "{{\"when\":\"{s}\",\"items_before\":{d},\"items_after\":{d},\"tail\":{d},\"bytes_before\":{d},\"bytes_after\":{d},\"images_before\":{d},\"images_after\":{d}}}",
                        .{ when.label(), ad.items_before, ad.items_after, ad.tail_len, ad.bytes_before, ad.bytes_after, est.images_before, est.images_after },
                    );
                    defer self.gpa.free(jdata);
                    try self.appendJournal(now_ms, "transcript_edit", jdata);
                },
            }
        }

        if (self.phase == .submit_check_edit) {
            try self.flushNotes();
            const txt = self.pending_submit_text orelse "";
            const img_json = self.pending_submit_images;
            try self.appendUserMessage(txt, img_json);

            {
                var aa = std.heap.ArenaAllocator.init(self.gpa);
                defer aa.deinit();
                var jo: json_util.ObjectMap = .empty;
                try json_util.putString(aa.allocator(), &jo, "text", txt);
                const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
                try self.appendJournal(now_ms, "user", js);
            }

            if (self.pending_submit_text) |t| {
                self.gpa.free(t);
                self.pending_submit_text = null;
            }
            if (self.pending_submit_images) |im| {
                self.gpa.free(im);
                self.pending_submit_images = null;
            }
            self.schedulePersist(.turn_start, true, true, false);
            self.phase = .turn_start;
        } else if (self.phase == .compaction_check_concurrent_edit) {
            try self.finalizeCompaction(now_ms);
        }
    }

    /// Fast path when the host confirmed `transcript.json` has not changed on disk (e.g. via stat signature).
    pub fn feedTranscriptUnchanged(self: *Session, now_ms: i64) !void {
        try self.feedTranscriptDisk(null, now_ms);
    }

    /// Applies owned per-turn overrides to `SessionConfig` (freed on overwrite and in `Session.deinit`).
    pub fn applyTurnOverrides(
        self: *Session,
        model: ?[]const u8,
        effort: ?[]const u8,
        speed: ?[]const u8,
        service_tier: ?[]const u8,
    ) !void {
        if (model) |m| {
            if (m.len > 0) {
                const model_changed = !std.mem.eql(u8, self.cfg.model, m);
                const dup = try self.gpa.dupe(u8, m);
                if (self.override_model) |old| self.gpa.free(old);
                self.override_model = dup;
                self.cfg.model = dup;
                if (model_changed or self.cfg.context_window == null) {
                    self.cfg.context_window = meter.lookupContextWindowForHost(self.cfg.api_base, dup);
                }
            }
        }
        if (effort) |e| {
            if (e.len > 0) {
                const dup = try self.gpa.dupe(u8, e);
                if (self.override_effort) |old| self.gpa.free(old);
                self.override_effort = dup;
                self.cfg.reasoning_effort = dup;
            } else {
                if (self.override_effort) |old| self.gpa.free(old);
                self.override_effort = null;
                self.cfg.reasoning_effort = null;
            }
        }
        if (speed) |sp| {
            if (sp.len > 0) {
                const dup = try self.gpa.dupe(u8, sp);
                if (self.override_speed) |old| self.gpa.free(old);
                self.override_speed = dup;
                self.cfg.speed = dup;
            } else {
                if (self.override_speed) |old| self.gpa.free(old);
                self.override_speed = null;
                self.cfg.speed = null;
            }
        }
        if (service_tier) |st| {
            if (st.len > 0) {
                const dup = try self.gpa.dupe(u8, st);
                if (self.override_service_tier) |old| self.gpa.free(old);
                self.override_service_tier = dup;
                self.cfg.service_tier = dup;
            } else {
                if (self.override_service_tier) |old| self.gpa.free(old);
                self.override_service_tier = null;
                self.cfg.service_tier = null;
            }
        }
    }

    /// Appends an owned harness note to be flushed into the transcript before the next model call.
    pub fn injectHarnessNote(self: *Session, text: []const u8) !void {
        if (text.len == 0) return;
        try self.notes.append(self.gpa, try self.gpa.dupe(u8, text));
    }

    /// Proactively initiates context compaction even if below automatic token thresholds (e.g. hook-triggered).
    /// Returns `true` if compaction was started, `false` if already active or history is too small to compact.
    pub fn triggerProactiveCompaction(self: *Session, now_ms: i64) !bool {
        if (self.compaction.active) return false;
        try self.flushNotes();
        const started = try self.beginCompactionInternal(false, true, "proactive", now_ms);
        if (started and self.phase == .awaiting_http) {
            self.clearActiveRequest();
            self.resetRetryCounters();
            self.phase = .prepare_call;
        }
        return started;
    }

    /// Emits a text or reasoning stream delta event directly into `pending_events` (e.g. for EnginePlugin token callbacks).
    pub fn emitStreamDelta(self: *Session, text: []const u8, is_reasoning: bool) !void {
        if (text.len == 0) return;
        try self.emitEvent(.{
            .kind = if (is_reasoning) .stream_reasoning_delta else .stream_text_delta,
            .turn = self.meta.turn,
            .text = try self.gpa.dupe(u8, text),
        });
    }

    /// Counts consecutive valid `bash` tool calls starting at `next_call_idx`, capped at `max_n`.
    pub fn peekExecutableBashCount(self: *const Session, max_n: usize) usize {
        if (self.phase != .executing_tools or max_n == 0) return 0;
        var count: usize = 0;
        var idx = self.next_call_idx;
        while (idx < self.pending_calls.items.len and count < max_n) : (idx += 1) {
            const call = &self.pending_calls.items[idx];
            if (call.immediate_error != null or !std.mem.eql(u8, call.name, "bash")) break;
            count += 1;
        }
        return count;
    }

    /// Marks up to `count` consecutive valid `bash` calls starting at `next_call_idx` as started
    /// (emitting `tool_call` journal entries, `tool_start` events, and incrementing `meta.tool_calls`
    /// without duplicating any call already started by `step()`). Returns the batch slice for concurrent
    /// execution; callers must feed results in order via `feedToolResult` / `feedToolRawResult`.
    pub fn beginParallelBashBatch(self: *Session, count: usize, now_ms: i64) ![]const PendingCall {
        if (self.phase != .executing_tools) return &.{};
        const avail = self.peekExecutableBashCount(count);
        if (avail == 0) return &.{};
        const start = self.next_call_idx;
        const end = start + avail;
        for (start..end) |idx| {
            try self.markToolCallStarted(idx, now_ms);
        }
        return self.pending_calls.items[start..end];
    }

    /// Decides whether the current Responses request should use WebSocket transport.
    pub fn shouldUseWebsocket(self: *const Session, req_ctx: pmod.RequestContext) bool {
        if (comptime !build_options.enable_responses) return false;
        if (self.cfg.ws_mode == .off or
            self.ws_off or
            self.cfg.provider != .openai_responses or
            !self.cfg.stream or
            self.compaction.active)
        {
            return false;
        }
        return switch (self.cfg.ws_mode) {
            .off => false,
            .on => true,
            .auto => blk: {
                if (self.cfg.steerable) {
                    break :blk responses.steerable(req_ctx, true, self.ws_off);
                }
                if (req_ctx.mid_turn_steering == .off) break :blk false;
                var auto_ctx = req_ctx;
                auto_ctx.mid_turn_steering = .auto;
                break :blk responses.steerable(auto_ctx, true, self.ws_off);
            },
        };
    }

    pub fn feedAuthRefreshed(self: *Session, new_token: ?[]const u8, auth_kind: []const u8) void {
        self.cfg.token = new_token;
        self.cfg.auth_kind = auth_kind;
        self.phase = .prepare_call;
    }

    pub fn feedAuthError(self: *Session, message: []const u8, need_login: bool, now_ms: i64) !void {
        const err_msg = if (message.len > 0) message else "authentication error";
        if (need_login) {
            try self.finishWith(.@"error", err_msg, now_ms);
            return;
        }
        const limit = @min(@as(u32, 100), self.cfg.stream_max_retries);
        if (self.stream_retries >= limit) {
            try self.finishWith(.@"error", err_msg, now_ms);
            return;
        }
        const wait_ms = self.backoffDelayMs(self.stream_retries);
        if (!self.canWaitBudget(wait_ms)) {
            try self.finishWith(.@"error", err_msg, now_ms);
            return;
        }
        const reason = try std.fmt.allocPrint(self.gpa, "sign-in refresh: {s}", .{err_msg});
        defer self.gpa.free(reason);
        try self.scheduleSleep(wait_ms, reason, .stream, self.stream_retries, limit, null, err_msg, false);
        self.stream_retries += 1;
    }

    pub fn feedSleepDone(self: *Session) void {
        self.retry_waited_s += @as(f64, @floatFromInt(self.pending_sleep_ms)) / 1000.0;
        if (self.pending_sleep_is_empty) {
            self.pending_sleep_is_empty = false;
            self.phase = .turn_start;
        } else {
            self.phase = .prepare_call;
        }
    }

    /// Feed HTTP status + headers + full body (non-streaming JSON reply or HTTP error >= 400).
    pub fn feedHttpResponse(
        self: *Session,
        status: u16,
        retry_after_header: ?[]const u8,
        body: []const u8,
        now_ms: i64,
    ) !void {
        self.active_response_started = true;
        const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
        const ts_s = @as(f64, @floatFromInt(now_ms)) / 1000.0;

        if (status >= 400) {
            const code = try errors.extractErrorCode(self.gpa, body);
            const ra = if (retry_after_header) |h| errors.parseRetryAfter(h, ts_s) else null;
            if (self.active_req_num) |n| {
                try self.trace.recordResponseErr(n, ts_s, latency_s, "HTTPStatusError", status, code, body);
            }
            var fail = ModelCallFailure{
                .status = status,
                .code = code,
                .body = try self.gpa.dupe(u8, body),
                .retry_after_s = ra,
                .error_type = "HTTPStatusError",
            };
            defer fail.deinit(self.gpa);
            try self.handleCallFailure(&fail, now_ms);
            return;
        }

        // HTTP 200 non-stream JSON response
        var fail_info: ?pmod.StreamFailureInfo = null;
        defer if (fail_info) |*fi| fi.deinit(self.gpa);

        const parsed_res = switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses)
                responses.parseNonStreamJson(self.gpa, body, &fail_info)
            else
                return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic)
                anthropic.parseNonStreamJson(self.gpa, body, &fail_info)
            else
                return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat)
                chat.parseNonStreamJson(self.gpa, body, &fail_info)
            else
                return error.ProviderDisabled,
        };
        if (parsed_res) |resp_val| {
            var resp = resp_val;
            defer resp.deinit();
            try self.handleModelResponse(&resp, &.{}, latency_s, now_ms);
        } else |err| {
            try self.handleStreamParseError(err, fail_info, retry_after_header, latency_s, now_ms);
        }
    }

    /// Feed incremental SSE bytes when HTTP 200 `text/event-stream` is streaming.
    pub fn feedSseChunk(self: *Session, chunk: []const u8, now_ms: i64) !void {
        self.active_response_started = true;
        const cb = pmod.StreamCallback{
            .ctx = @ptrCast(self),
            .func = onStreamEventTrampoline,
        };
        const feed_res: anyerror!void = switch (self.active_stream) {
            .responses => |*s| if (comptime build_options.enable_responses) s.feed(chunk, cb) else return,
            .anthropic => |*s| if (comptime build_options.enable_anthropic) s.feed(chunk, cb) else return,
            .chat => |*s| if (comptime build_options.enable_chat) blk: {
                s.callback = cb;
                break :blk s.feed(chunk);
            } else return,
            else => return,
        };
        if (feed_res) |_| {} else |err| {
            const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
            const fi = self.takeActiveStreamFailureInfo();
            defer if (fi) |*f| @constCast(f).deinit(self.gpa);
            const se: pmod.StreamError = switch (err) {
                error.StreamFailure => error.StreamFailure,
                error.StreamInterrupted => error.StreamInterrupted,
                error.InvalidJson => error.InvalidJson,
                error.OutOfMemory => error.OutOfMemory,
                else => error.StreamInterrupted,
            };
            try self.handleStreamParseError(se, fi, null, latency_s, now_ms);
        }
    }

    /// Signal EOF on an active SSE HTTP 200 response stream.
    pub fn feedSseEof(self: *Session, retry_after_header: ?[]const u8, now_ms: i64) !void {
        const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
        const cb = pmod.StreamCallback{
            .ctx = @ptrCast(self),
            .func = onStreamEventTrampoline,
        };
        const fin_res: anyerror!pmod.ModelResponse = switch (self.active_stream) {
            .responses => |*s| if (comptime build_options.enable_responses) s.finish(cb) else return,
            .anthropic => |*s| if (comptime build_options.enable_anthropic) s.finish(cb) else return,
            .chat => |*s| if (comptime build_options.enable_chat) blk: {
                s.callback = cb;
                break :blk s.finish();
            } else return,
            else => return,
        };
        if (fin_res) |resp_val| {
            var resp = resp_val;
            defer resp.deinit();
            try self.handleModelResponse(&resp, &.{}, latency_s, now_ms);
        } else |err| {
            const fi = self.takeActiveStreamFailureInfo();
            defer if (fi) |*f| @constCast(f).deinit(self.gpa);
            const se: pmod.StreamError = switch (err) {
                error.StreamFailure => error.StreamFailure,
                error.StreamInterrupted => error.StreamInterrupted,
                error.InvalidJson => error.InvalidJson,
                error.OutOfMemory => error.OutOfMemory,
                else => error.StreamInterrupted,
            };
            try self.handleStreamParseError(se, fi, retry_after_header, latency_s, now_ms);
        }
    }

    /// Feed a single server JSON text frame on an active Responses WebSocket connection.
    /// Returns optional outgoing WS frames to transmit (e.g. flushed early `response.steer` frames).
    pub fn feedWsTextFrame(self: *Session, raw_json: []const u8, now_ms: i64) !?[][]u8 {
        if (comptime !build_options.enable_responses) return null;
        self.active_response_started = true;
        if (self.active_stream != .ws) return null;
        const cb = pmod.StreamCallback{
            .ctx = @ptrCast(self),
            .func = onStreamEventTrampoline,
        };
        var ws_step = try self.active_stream.ws.feedServerJson(raw_json, cb);
        switch (ws_step) {
            .keep_going => return null,
            .send_frames => |frames| return frames,
            .completed => |*comp| {
                defer comp.response.deinit();
                const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
                try self.handleModelResponse(&comp.response, comp.earlier_usages, latency_s, now_ms);
                return null;
            },
            .failed => |*fi| {
                defer fi.deinit(self.gpa);
                const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
                try self.handleStreamParseError(error.StreamFailure, fi.*, null, latency_s, now_ms);
                return null;
            },
        }
    }

    /// Signal WebSocket handshake refusal (non-101 HTTP status) or pre-stream WS failure.
    pub fn feedWsHandshakeError(self: *Session, status: u16, retry_after_header: ?[]const u8, body: []const u8, now_ms: i64) !void {
        if (status == 401 or status == 429 or status >= 500) {
            try self.feedHttpResponse(status, retry_after_header, body, now_ms);
            return;
        }
        const detail = try std.fmt.allocPrint(self.gpa, "WebSocket mode refused (HTTP {d}).", .{status});
        defer self.gpa.free(detail);
        try self.fallbackHttp(detail);
        self.clearActiveRequest();
        self.phase = .prepare_call;
    }

    /// Signal network / socket error during request connect, WS connect, or streaming read.
    pub fn feedNetworkError(self: *Session, kind: NetworkErrorKind, message: []const u8, now_ms: i64) !void {
        const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
        const ts_s = @as(f64, @floatFromInt(now_ms)) / 1000.0;
        if (self.active_req_num) |n| {
            try self.trace.recordResponseErr(n, ts_s, latency_s, "NetworkError", null, null, message);
        }

        // Pre-stream WS connect failure immediately falls back to HTTP SSE (corporate proxies/firewalls).
        if (self.active_last_transport_ws and !self.active_response_started and !self.ws_off) {
            const detail = try std.fmt.allocPrint(self.gpa, "WebSocket connection failed ({s}).", .{message});
            defer self.gpa.free(detail);
            try self.fallbackHttp(detail);
            self.clearActiveRequest();
            self.phase = .prepare_call;
            return;
        }

        var fail = ModelCallFailure{
            .status = 0,
            .body = try self.gpa.dupe(u8, message),
            .is_network = true,
            .net_kind = kind,
            .is_stream_interrupted = self.active_response_started,
            .response_started = self.active_response_started,
            .error_type = if (self.active_response_started) "StreamInterrupted" else "NetworkError",
        };
        defer fail.deinit(self.gpa);
        try self.handleCallFailure(&fail, now_ms);
    }

    /// Feed execution result for the active `.tool_exec` action.
    pub fn feedToolResult(
        self: *Session,
        call_id: []const u8,
        output_text: []const u8,
        exit_code: i32,
        timed_out: bool,
        duration_s: f64,
        full_output_path: ?[]const u8,
        now_ms: i64,
    ) !void {
        if (self.phase != .executing_tools or self.next_call_idx >= self.pending_calls.items.len) return;
        const call = &self.pending_calls.items[self.next_call_idx];

        const shown = try prompt_mod.truncateMiddle(self.gpa, output_text, self.cfg.tool_output_max_chars, full_output_path);
        defer self.gpa.free(shown);
        const trimmed_shown = std.mem.trimEnd(u8, shown, "\n");
        const has_body = std.mem.trim(u8, shown, " \t\r\n").len > 0;

        var dur_buf: [32]u8 = undefined;
        const dur_s = json_util.formatFixed(&dur_buf, duration_s, 1);
        const formatted = if (timed_out)
            if (has_body)
                try std.fmt.allocPrint(self.gpa, "{s}\n[killed after {d}s timeout]", .{ trimmed_shown, call.timeout_s })
            else
                try std.fmt.allocPrint(self.gpa, "[killed after {d}s timeout]", .{call.timeout_s})
        else if (has_body)
            try std.fmt.allocPrint(self.gpa, "{s}\n[exit {d}, {s}s]", .{ trimmed_shown, exit_code, dur_s })
        else
            try std.fmt.allocPrint(self.gpa, "[exit {d}, {s}s]", .{ exit_code, dur_s });
        defer self.gpa.free(formatted);

        self.meta.bash_calls += 1;
        {
            var aa = std.heap.ArenaAllocator.init(self.gpa);
            defer aa.deinit();
            var jo: json_util.ObjectMap = .empty;
            try json_util.putString(aa.allocator(), &jo, "tool", "bash");
            try json_util.putInt(aa.allocator(), &jo, "exit_code", exit_code);
            try json_util.putBool(aa.allocator(), &jo, "killed", timed_out);
            try json_util.putFloat(aa.allocator(), &jo, "duration_s", meter.round1(duration_s));
            try json_util.putInt(aa.allocator(), &jo, "chars", @intCast(output_text.len));
            if (full_output_path) |p| try json_util.putString(aa.allocator(), &jo, "output", p);
            const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
            try self.appendJournal(now_ms, "tool_result", js);
        }

        try self.recordToolResultInternal(call_id, call.name, formatted);
        self.next_call_idx += 1;
    }

    /// Feed an explicit hook-blocked or tool-exception text result for the active `.tool_exec`.
    pub fn feedToolRawResult(self: *Session, call_id: []const u8, result_text: []const u8) !void {
        if (self.phase != .executing_tools or self.next_call_idx >= self.pending_calls.items.len) return;
        const call = &self.pending_calls.items[self.next_call_idx];
        try self.recordToolResultInternal(call_id, call.name, result_text);
        self.next_call_idx += 1;
    }

    // ---- Internal machinery -------------------------------------------------

    fn onStreamEventTrampoline(ctx_ptr: *anyopaque, ev: pmod.StreamEvent) anyerror!void {
        const self: *Session = @ptrCast(@alignCast(ctx_ptr));
        if (self.compaction.active) return;

        if (std.mem.eql(u8, ev.kind, "response.output_text.delta")) {
            if (ev.delta) |d| {
                try self.emitEvent(.{
                    .kind = .stream_text_delta,
                    .turn = self.meta.turn,
                    .text = try self.gpa.dupe(u8, d),
                });
            }
        } else if (std.mem.eql(u8, ev.kind, "response.reasoning_summary_part.added")) {
            try self.emitEvent(.{ .kind = .stream_reasoning_added, .turn = self.meta.turn });
        } else if (std.mem.eql(u8, ev.kind, "response.reasoning_summary_text.delta")) {
            if (ev.delta) |d| {
                try self.active_summary_buf.appendSlice(self.gpa, d);
                try self.emitEvent(.{
                    .kind = .stream_reasoning_delta,
                    .turn = self.meta.turn,
                    .text = try self.gpa.dupe(u8, d),
                });
            }
        } else if (std.mem.eql(u8, ev.kind, "response.reasoning_summary_part.done")) {
            if (self.active_summary_buf.items.len > 0) {
                const cap = @min(self.active_summary_buf.items.len, 20_000);
                try self.pending_summaries.append(self.gpa, try self.gpa.dupe(u8, self.active_summary_buf.items[0..cap]));
                self.active_summary_buf.clearRetainingCapacity();
            }
            try self.emitEvent(.{ .kind = .stream_reasoning_done, .turn = self.meta.turn });
        }
    }

    fn takeActiveStreamFailureInfo(self: *Session) ?pmod.StreamFailureInfo {
        return switch (self.active_stream) {
            .responses => |*s| if (comptime build_options.enable_responses) blk: {
                const fi = s.failure_info;
                s.failure_info = null;
                break :blk fi;
            } else null,
            .anthropic => |*s| if (comptime build_options.enable_anthropic) blk: {
                const fi = s.failure_info;
                s.failure_info = null;
                break :blk fi;
            } else null,
            .chat => |*s| if (comptime build_options.enable_chat) s.takeFailure() else null,
            else => null,
        };
    }

    fn buildAndStartModelRequest(self: *Session, now_ms: i64) !?Action {
        self.clearActiveRequest();
        self.active_summary_buf.clearRetainingCapacity();
        for (self.pending_summaries.items) |ps| self.gpa.free(ps);
        self.pending_summaries.clearRetainingCapacity();

        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const aa = scratch.allocator();

        var req_ctx = pmod.RequestContext{
            .provider = self.cfg.provider,
            .model = self.cfg.model,
            .api_base = if (self.cfg.api_base.len > 0) self.cfg.api_base else self.cfg.provider.defaultApiBase(),
            .system_prompt = self.rendered_prompt,
            .tools_spec = try prompt_mod.bashToolSpecs(aa, self.cfg.user_name, self.cfg.shell_mode),
            .items = self.transcript.items.items,
            .session_id = self.cfg.session_id,
            .stream = self.cfg.stream,
            .is_chatgpt_plan = self.cfg.is_chatgpt_plan,
            .prompt_cache_key = self.cfg.prompt_cache_key,
            .reasoning_effort = self.cfg.reasoning_effort,
            .reasoning_summary = self.cfg.reasoning_summary,
            .service_tier = self.cfg.service_tier,
            .speed = self.cfg.speed,
            .max_output_tokens = self.cfg.max_output_tokens,
            .parallel_tool_calls = self.cfg.parallel_tool_calls,
            .send_reasoning = self.cfg.send_reasoning,
            .mid_turn_steering = self.cfg.mid_turn_steering,
            .no_stream_options = self.no_stream_options,
            .accounts = self.cfg.accounts,
            .request_ends = self.request_ends[0..self.request_ends_len],
            .token = self.cfg.token,
            .user_agent = self.cfg.user_agent,
            .extra_headers = self.cfg.extra_headers,
            .image_loader_ctx = self.cfg.image_loader_ctx,
            .image_loader_fn = self.cfg.image_loader_fn,
            .wire_cache = &self.transcript.wire_cache,
        };

        if (self.cfg.request_extra_json) |ej| {
            if (json_util.parseLeaky(aa, ej)) |v| {
                req_ctx.request_extra = v;
            } else |_| {}
        }

        // Compaction summary request override (isolated prompt, no tools, no steering, capped max_output_tokens)
        var comp_items_arr: [1]Value = undefined;
        if (self.compaction.active) {
            const ptxt = if (self.compaction.stage == 0)
                (self.compaction.history_prompt orelse "")
            else
                (self.compaction.prefix_prompt orelse "");
            var part: json_util.ObjectMap = .empty;
            try json_util.putString(aa, &part, "type", "input_text");
            try json_util.putString(aa, &part, "text", ptxt);
            comp_items_arr[0] = try self.providerUser(aa, &.{.{ .object = part }});

            req_ctx.system_prompt = compaction_mod.SYSTEM;
            req_ctx.tools_spec = json_util.newArray(aa);
            req_ctx.items = &comp_items_arr;
            req_ctx.wire_cache = null;
            req_ctx.mid_turn_steering = .off;
            req_ctx.parallel_tool_calls = true;
            req_ctx.request_ends = &.{};

            var cap: u64 = self.cfg.max_output_tokens orelse 16_384;
            if (self.cfg.context_window) |w| {
                const used = compaction_mod.estimateItems(&comp_items_arr) + compaction_mod.estimateText(compaction_mod.SYSTEM) + 1024;
                if (w <= used or (w - used) < 256) {
                    const was_force = self.compaction.force;
                    const need_setup = self.compaction.need_before_call_finish;
                    try self.abortCompaction("not enough context space to generate a summary", now_ms);
                    if (was_force) {
                        const msg = try self.formatContextFull();
                        defer self.gpa.free(msg);
                        try self.finishWith(.context_full, msg, now_ms);
                    } else if (need_setup) {
                        try self.finishBeforeCallSetup(now_ms);
                    }
                    return null;
                }
                cap = @min(cap, w - used);
            }
            req_ctx.max_output_tokens = cap;

            // Strip forbidden keys from request_extra
            if (req_ctx.request_extra) |re| {
                if (re == .object) {
                    var clean: json_util.ObjectMap = .empty;
                    var it = re.object.iterator();
                    while (it.next()) |e| {
                        if (!isCompactionForbiddenExtraKey(e.key_ptr.*)) {
                            try clean.put(aa, e.key_ptr.*, e.value_ptr.*);
                        }
                    }
                    req_ctx.request_extra = .{ .object = clean };
                }
            }
        }

        const built = switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses)
                try responses.buildRequest(self.gpa, req_ctx)
            else
                return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic)
                try anthropic.buildRequest(self.gpa, req_ctx)
            else
                return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat)
                try chat.buildRequest(self.gpa, req_ctx)
            else
                return error.ProviderDisabled,
        };
        self.built_req = built;

        const use_ws = self.shouldUseWebsocket(req_ctx);
        self.active_last_transport_ws = use_ws;

        const ts_s = @as(f64, @floatFromInt(now_ms)) / 1000.0;
        const req_n = if (self.built_req.?.trace_body == .object)
            try self.trace.recordRequest(
                self.built_req.?.trace_body,
                self.built_req.?.trace_key,
                self.meta.turn,
                ts_s,
                self.built_req.?.cache_points,
                self.built_req.?.body_json,
            )
        else
            try self.recordRequestFast(&self.built_req.?, self.meta.turn, ts_s);
        self.active_req_num = req_n;
        self.active_req_start_ms = now_ms;
        self.active_response_started = false;

        if (use_ws) {
            if (comptime build_options.enable_responses) {
                self.ws_create_frame = try responses.WsChain.buildCreateFrame(self.gpa, &self.built_req.?);
                self.active_stream = .{ .ws = responses.WsChain.init(self.gpa) };
            } else {
                return error.ProviderDisabled;
            }
        } else if (self.built_req.?.stream) {
            self.active_stream = switch (self.cfg.provider) {
                .openai_responses => if (comptime build_options.enable_responses)
                    .{ .responses = responses.StreamAssembler.init(self.gpa) }
                else
                    return error.ProviderDisabled,
                .anthropic => if (comptime build_options.enable_anthropic)
                    .{ .anthropic = anthropic.StreamAssembler.init(self.gpa) }
                else
                    return error.ProviderDisabled,
                .openai_chat => if (comptime build_options.enable_chat)
                    .{ .chat = chat.StreamAssembler.init(self.gpa, null) }
                else
                    return error.ProviderDisabled,
            };
        } else {
            self.active_stream = .none;
        }

        self.phase = .awaiting_http;
        return .{ .http_request = .{
            .url = self.built_req.?.url,
            .headers = self.built_req.?.headers,
            .body_json = self.built_req.?.body_json,
            .is_stream = self.built_req.?.stream,
            .use_ws = use_ws,
            .ws_create_frame = self.ws_create_frame,
            .idle_timeout_ms = self.cfg.stream_idle_timeout_ms,
            .request_num = req_n,
            .is_compaction = self.compaction.active,
        } };
    }

    /// Records a request into `self.trace` using pre-serialized wire item bytes and cached SHA-256
    /// hashes from `BuiltRequest` (100% bit-for-bit parity with `TraceEncoder.recordRequest`,
    /// avoiding O(N) re-stringification and re-hashing of historical items on every turn).
    fn recordRequestFast(self: *Session, built: *const pmod.BuiltRequest, turn: u64, ts_s: f64) !u64 {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const aa = arena.allocator();

        const items_json = built.wire_items_json;
        const hashes = built.wire_item_hashes;
        std.debug.assert(items_json.len == hashes.len);

        for (items_json, hashes) |raw_item, h| {
            if (!self.trace.seen.contains(&h)) {
                const line = try std.fmt.allocPrint(self.gpa, "{{\"h\":\"{s}\",\"v\":{s}}}\n", .{ &h, raw_item });
                errdefer self.gpa.free(line);
                try self.trace.pending_blobs.append(self.gpa, line);
                errdefer _ = self.trace.pending_blobs.pop();
                const key = try self.gpa.dupe(u8, &h);
                errdefer self.gpa.free(key);
                try self.trace.seen.put(key, {});
            }
        }

        var keep: usize = 0;
        const max_keep = @min(hashes.len, self.trace.last.items.len);
        while (keep < max_keep and std.mem.eql(u8, &hashes[keep], &self.trace.last.items[keep])) : (keep += 1) {}

        const frame_hash = try self.trace.put(built.trace_frame);
        const wire_sha = json_util.sha256Hex(built.body_json);

        self.trace.n += 1;

        var add_arr = json_util.Array.init(aa);
        try add_arr.ensureTotalCapacity(hashes.len - keep);
        for (hashes[keep..]) |h| {
            try add_arr.append(.{ .string = try aa.dupe(u8, &h) });
        }

        var rec: json_util.ObjectMap = .empty;
        try json_util.putInt(aa, &rec, "n", @intCast(self.trace.n));
        try json_util.putString(aa, &rec, "kind", "request");
        try json_util.putFloat(aa, &rec, "ts", @round(ts_s * 1000.0) / 1000.0);
        try json_util.putInt(aa, &rec, "turn", @intCast(turn));
        try json_util.putString(aa, &rec, "frame", &frame_hash);
        try json_util.putString(aa, &rec, "key", built.trace_key);
        try json_util.putInt(aa, &rec, "keep", @intCast(keep));
        try json_util.putValue(aa, &rec, "add", .{ .array = add_arr });
        try json_util.putInt(aa, &rec, "items", @intCast(hashes.len));
        try json_util.putString(aa, &rec, "sha", &wire_sha);
        try json_util.putInt(aa, &rec, "bytes", @intCast(built.body_json.len));
        if (built.cache_points.len > 0) {
            var cp = json_util.Array.init(aa);
            try cp.ensureTotalCapacity(built.cache_points.len);
            for (built.cache_points) |p| try cp.append(.{ .integer = @intCast(p) });
            try json_util.putValue(aa, &rec, "cache_points", .{ .array = cp });
        }

        const rec_json = try json_util.stringify(self.gpa, Value{ .object = rec });
        defer self.gpa.free(rec_json);
        {
            const line = try std.fmt.allocPrint(self.gpa, "{s}\n", .{rec_json});
            errdefer self.gpa.free(line);
            try self.trace.pending_requests.append(self.gpa, line);
        }

        self.trace.last.clearRetainingCapacity();
        try self.trace.last.appendSlice(self.gpa, hashes);
        return self.trace.n;
    }

    fn isCompactionForbiddenExtraKey(k: []const u8) bool {
        const forbidden = [_][]const u8{
            "tools",       "tool_choice",           "parallel_tool_calls", "messages",
            "input",       "system",                "instructions",        "max_tokens",
            "max_completion_tokens", "max_output_tokens", "response_format", "text",
        };
        for (forbidden) |f| if (std.mem.eql(u8, k, f)) return true;
        return false;
    }

    fn handleStreamParseError(
        self: *Session,
        err: pmod.StreamError,
        fail_info: ?pmod.StreamFailureInfo,
        retry_after_header: ?[]const u8,
        latency_s: f64,
        now_ms: i64,
    ) !void {
        const ts_s = @as(f64, @floatFromInt(now_ms)) / 1000.0;
        switch (err) {
            error.StreamFailure => {
                const body = if (fail_info) |fi| fi.body else "{\"error\":{\"message\":\"stream failure\"}}";
                const code = if (fail_info) |fi| fi.code else null;
                var ra = if (fail_info) |fi| fi.retry_after_s else null;
                if (ra == null) {
                    if (retry_after_header) |h| ra = errors.parseRetryAfter(h, ts_s);
                }
                const st: u16 = if (code != null and std.mem.eql(u8, code.?, errors.USAGE_LIMIT_CODE)) 429 else 200;
                if (self.active_req_num) |n| {
                    try self.trace.recordResponseErr(n, ts_s, latency_s, "StreamFailure", st, code, body);
                }
                var fail = ModelCallFailure{
                    .status = st,
                    .code = if (code) |c| try self.gpa.dupe(u8, c) else null,
                    .body = try self.gpa.dupe(u8, body),
                    .retry_after_s = ra,
                    .is_stream_failure = true,
                    .error_type = "StreamFailure",
                };
                defer fail.deinit(self.gpa);
                try self.handleCallFailure(&fail, now_ms);
            },
            error.StreamInterrupted => {
                const msg = "the connection was cut before the reply was finished";
                if (self.active_req_num) |n| {
                    try self.trace.recordResponseErr(n, ts_s, latency_s, "StreamInterrupted", null, null, msg);
                }
                var fail = ModelCallFailure{
                    .status = 0,
                    .body = try self.gpa.dupe(u8, msg),
                    .is_stream_interrupted = true,
                    .response_started = true,
                    .error_type = "StreamInterrupted",
                };
                defer fail.deinit(self.gpa);
                try self.handleCallFailure(&fail, now_ms);
            },
            error.InvalidJson => {
                const msg = "the API returned a response that could not be parsed";
                if (self.active_req_num) |n| {
                    try self.trace.recordResponseErr(n, ts_s, latency_s, "JSONDecodeError", 200, null, msg);
                }
                var fail = ModelCallFailure{
                    .status = 200,
                    .body = try self.gpa.dupe(u8, msg),
                    .is_json_decode = true,
                    .error_type = "JSONDecodeError",
                };
                defer fail.deinit(self.gpa);
                try self.handleCallFailure(&fail, now_ms);
            },
            error.OutOfMemory => return error.OutOfMemory,
        }
    }

    /// Exact 2-tier retry engine + recovery ladder matching `agent.py:1153-1334` and `1713-1770`.
    fn handleCallFailure(self: *Session, fail: *const ModelCallFailure, now_ms: i64) !void {
        // Special Chat `stream_options` fallback on HTTP 400
        if (self.cfg.provider == .openai_chat and
            fail.status == 400 and
            !self.no_stream_options and
            self.cfg.stream and
            std.mem.indexOf(u8, fail.body, "stream_options") != null)
        {
            self.no_stream_options = true;
            self.clearActiveRequest();
            self.phase = .prepare_call;
            return;
        }

        // ChatGPT OAuth 401 -> single forced refresh
        if (fail.status == 401 and std.mem.eql(u8, self.cfg.auth_kind, "chatgpt") and !self.auth_refreshed) {
            self.auth_refreshed = true;
            self.clearActiveRequest();
            self.phase = .awaiting_auth_refresh;
            return;
        }

        const req_limit = @min(@as(u32, 100), self.cfg.request_max_retries);
        const stream_limit = @min(@as(u32, 100), self.cfg.stream_max_retries);

        // ---- TIER 1: Request retries (HTTP 5xx or pre-header network error) ----
        if (fail.status >= 500 and !errors.isNonRetryableCode(fail.code) and self.req_retries < req_limit) {
            const wait_ms = if (fail.retry_after_s) |ra| @as(u64, @intFromFloat(@round(ra * 1000.0))) else self.backoffDelayMs(self.req_retries);
            if (self.canWaitBudget(wait_ms)) {
                const detail = try errors.errorDetail(self.gpa, fail.body);
                defer self.gpa.free(detail);
                const reason = try std.fmt.allocPrint(self.gpa, "HTTP {d}", .{fail.status});
                defer self.gpa.free(reason);
                try self.scheduleSleep(wait_ms, reason, .request, self.req_retries, req_limit, fail.status, detail, false);
                self.req_retries += 1;
                return;
            }
            try self.onModelCallExhausted(fail, false, now_ms);
            return;
        }

        if (fail.is_network and !fail.response_started) {
            if (fail.net_kind == .tls_cert_error) {
                try self.onModelCallExhausted(fail, false, now_ms);
                return;
            }
            const local = fail.net_kind == .connection_refused and errors.isLocalHost(self.cfg.api_base);
            if (local and self.req_retries >= 2) {
                try self.onModelCallExhausted(fail, true, now_ms);
                return;
            }
            if (self.req_retries < req_limit) {
                const wait_ms = self.backoffDelayMs(self.req_retries);
                if (self.canWaitBudget(wait_ms)) {
                    const max_r: u32 = if (local) @min(req_limit, 2) else req_limit;
                    try self.scheduleSleep(wait_ms, fail.body, .request, self.req_retries, max_r, null, fail.body, false);
                    self.req_retries += 1;
                    return;
                }
                try self.onModelCallExhausted(fail, local, now_ms);
                return;
            }
            // Request retries exhausted -> fall through to Tier 2 (unbounded connection retries or stream retries)
            if (local) {
                try self.onModelCallExhausted(fail, true, now_ms);
                return;
            }
            if ((fail.net_kind == .connection_refused or fail.net_kind == .dns_error or fail.net_kind == .connection_reset) and
                self.cfg.unbounded_connection_retries)
            {
                const shift: u6 = @intCast(@min(self.conn_retries, MAX_CONN_BACKOFF_SHIFT));
                const wait_ms = @min(self.cfg.connection_retry_base_ms <<| shift, MAX_CONN_RETRY_CAP_MS);
                if (self.canWaitBudget(wait_ms)) {
                    try self.scheduleSleep(wait_ms, fail.body, .connection, self.conn_retries, null, null, fail.body, false);
                    self.conn_retries += 1;
                    return;
                }
                try self.onModelCallExhausted(fail, false, now_ms);
                return;
            }
        }

        // ---- TIER 2: Stream / outer retries ----
        var should_retry = false;
        var reason_buf: [128]u8 = undefined;
        var reason_slice: []const u8 = fail.body;
        var status_for_event: ?u16 = if (fail.status != 0) fail.status else null;

        if (fail.is_json_decode) {
            self.unreadable_retries += 1;
            if (self.unreadable_retries <= 1) {
                should_retry = true;
                reason_slice = "the response could not be read";
            }
        } else if (fail.is_stream_failure) {
            const non_ret = errors.isNonRetryableCode(fail.code) or
                errors.isImageInputError(fail.body) or
                (self.transcript.edited_pending and errors.rejectsTranscriptEdit(self.gpa, fail.status, fail.code, fail.body)) or
                ((fail.code != null and (std.mem.eql(u8, fail.code.?, "server_overloaded") or
                    std.mem.eql(u8, fail.code.?, "policy_capacity_unavailable"))) and fail.retry_after_s == null);
            if (!non_ret) {
                should_retry = true;
                reason_slice = std.fmt.bufPrint(&reason_buf, "the stream failed ({s})", .{fail.code orelse "error"}) catch "the stream failed";
            }
        } else if (fail.is_stream_interrupted or fail.is_network) {
            should_retry = true;
            reason_slice = fail.body;
            status_for_event = null;
        } else if (fail.status >= 400) {
            if (!errors.isNonRetryableCode(fail.code)) {
                const rate_limit = fail.code != null and
                    (std.mem.eql(u8, fail.code.?, "rate_limit_exceeded") or
                        std.mem.eql(u8, fail.code.?, "rate_limit_error") or
                        std.mem.eql(u8, fail.code.?, "request_quota_exceeded") or
                        std.mem.eql(u8, fail.code.?, "token_quota_exceeded"));
                if (fail.status == 408 or fail.status == 409 or
                    (fail.status == 429 and rate_limit) or
                    ((fail.status == 429 or fail.status >= 500) and fail.retry_after_s != null))
                {
                    should_retry = true;
                    reason_slice = std.fmt.bufPrint(&reason_buf, "HTTP {d}", .{fail.status}) catch "HTTP error";
                }
            }
        }

        if (should_retry) {
            if (self.stream_retries >= stream_limit) {
                // One-shot WS -> HTTP fallback when WS exhausts stream retries
                if (self.active_last_transport_ws and !self.ws_off) {
                    const detail = try errors.errorDetail(self.gpa, fail.body);
                    defer self.gpa.free(detail);
                    try self.fallbackHttp(detail);
                    self.stream_retries = 0;
                    self.req_retries = 0;
                    self.clearActiveRequest();
                    self.phase = .prepare_call;
                    return;
                }
                try self.onModelCallExhausted(fail, false, now_ms);
                return;
            }
            const wait_ms = if (fail.retry_after_s) |ra| @as(u64, @intFromFloat(@round(ra * 1000.0))) else self.backoffDelayMs(self.stream_retries);
            if (self.canWaitBudget(wait_ms)) {
                const detail = if (fail.status != 0) try errors.errorDetail(self.gpa, fail.body) else try self.gpa.dupe(u8, fail.body);
                defer self.gpa.free(detail);
                try self.scheduleSleep(wait_ms, reason_slice, .stream, self.stream_retries, stream_limit, status_for_event, detail, false);
                self.stream_retries += 1;
                return;
            }
        }

        try self.onModelCallExhausted(fail, false, now_ms);
    }

    /// Invoked once a model call has permanently failed; applies compaction failure handling or
    /// the exact FreeHand recovery ladder (`agent.py:1713-1770`).
    fn onModelCallExhausted(self: *Session, fail: *const ModelCallFailure, local_refused: bool, now_ms: i64) !void {
        self.clearActiveRequest();

        const failure_msg = if (local_refused)
            try std.fmt.allocPrint(
                self.gpa,
                "nothing is listening at {s} (the connection was refused). Start the local server or check api_base.",
                .{self.cfg.api_base},
            )
        else
            try errors.formatFailureText(self.gpa, .{
                .api_base = self.cfg.api_base,
                .model = self.cfg.model,
                .auth_kind = self.cfg.auth_kind,
                .api_key_env = self.cfg.api_key_env orelse self.cfg.provider.defaultApiKeyEnv(),
                .status = fail.status,
                .code = fail.code,
                .body = fail.body,
                .retried_s = self.retry_waited_s,
            });
        defer self.gpa.free(failure_msg);

        // If this failed inside a compaction summary call, keep original history and resume normal flow!
        if (self.compaction.active) {
            const was_force = self.compaction.force;
            const need_setup = self.compaction.need_before_call_finish;
            try self.abortCompaction(failure_msg, now_ms);
            if (was_force) {
                const msg = try self.formatContextFull();
                defer self.gpa.free(msg);
                try self.finishWith(.context_full, msg, now_ms);
            } else if (need_setup) {
                try self.finishBeforeCallSetup(now_ms);
            } else {
                self.resetRetryCounters();
                self.phase = .prepare_call;
            }
            return;
        }

        // 1. Effort validation error -> fast fail (never strip thinking or revert)
        if (errors.isEffortError(fail.status, fail.body)) {
            try self.finishWith(.@"error", failure_msg, now_ms);
            return;
        }

        // 2. Opt-in overflow compaction
        if (self.cfg.compaction.enabled and errors.isOverflowError(fail.status, fail.code, fail.body)) {
            if (!self.overflow_compacted and (try self.maybeBeginCompaction(true, now_ms))) {
                self.overflow_compacted = true;
                self.resetRetryCounters();
                self.phase = .prepare_call;
                return;
            }
            const msg = try self.formatContextFull();
            defer self.gpa.free(msg);
            try self.finishWith(.context_full, msg, now_ms);
            return;
        }

        // 3. Edited transcript rollback to last_good
        if (self.transcript.edited_pending and
            errors.rejectsTranscriptEdit(self.gpa, fail.status, fail.code, fail.body) and
            self.transcript.last_good_json != null)
        {
            if (try self.transcript.revertToLastGood()) {
                var rbuf: [32]u8 = undefined;
                const reason = if (fail.status == 400 or fail.status == 422)
                    std.fmt.bufPrint(&rbuf, "HTTP {d}", .{fail.status}) catch "HTTP error"
                else
                    "stream validation";
                const note = try std.fmt.allocPrint(
                    self.gpa,
                    "[harness] the API rejected your edited transcript ({s}); the last accepted transcript was restored. Error: {s}",
                    .{ reason, fail.body[0..@min(fail.body.len, 1500)] },
                );
                defer self.gpa.free(note);
                try self.providerAddNote(note);
                try self.appendJournalError(now_ms, "transcript_revert", fail.body[0..@min(fail.body.len, 1500)]);
                self.schedulePersist(.turn_start, true, true, true);
                self.phase = .turn_start;
                return;
            }
        }

        // 4. Unpaired tool call repair
        if (fail.status == 400 and errors.isUnpairedToolError(fail.body)) {
            if ((try self.repairToolPairs(now_ms)) > 0) {
                self.schedulePersist(.turn_start, true, true, true);
                self.phase = .turn_start;
                return;
            }
        }

        // 5. Image rejection recovery
        if (errors.isImageRejection(fail.status, fail.body)) {
            if ((try self.providerStripImages()) > 0) {
                if (fail.status == 400 or fail.status == 422) {
                    const note = try std.fmt.allocPrint(
                        self.gpa,
                        "[harness] the API rejected an attached image (HTTP {d}), so every image attached so far was removed from your transcript. Inspect such files with bash before viewing them. Error: {s}",
                        .{ fail.status, fail.body[0..@min(fail.body.len, 1000)] },
                    );
                    defer self.gpa.free(note);
                    try self.providerAddNote(note);
                }
                try self.appendJournalError(now_ms, "image_strip", fail.body[0..@min(fail.body.len, 1000)]);
                self.schedulePersist(.turn_start, true, true, true);
                self.phase = .turn_start;
                return;
            }
        }

        // 6. Reasoning / thinking signature rejection recovery
        if (errors.isReasoningRejection(fail.status, fail.body)) {
            if ((try self.providerStripReasoning()) > 0) {
                const note = try std.fmt.allocPrint(
                    self.gpa,
                    "[harness] the API rejected earlier reasoning items (HTTP 400), so they were removed from your transcript. Error: {s}",
                    .{fail.body[0..@min(fail.body.len, 1000)]},
                );
                defer self.gpa.free(note);
                try self.providerAddNote(note);
                try self.appendJournalError(now_ms, "reasoning_strip", fail.body[0..@min(fail.body.len, 1000)]);
                self.schedulePersist(.turn_start, true, true, true);
                self.phase = .turn_start;
                return;
            }
        }

        // 7. ChatGPT usage limit
        if (fail.code != null and std.mem.eql(u8, fail.code.?, errors.USAGE_LIMIT_CODE)) {
            const msg = "Usage limit reached on your ChatGPT plan (or on handz's share of it). Manage usage: " ++ errors.USAGE_URL;
            try self.finishWith(.stopped_usage_limit, msg, now_ms);
            return;
        }

        // 8. Context full
        if (errors.isContextFullError(fail.code, fail.body)) {
            const msg = try self.formatContextFull();
            defer self.gpa.free(msg);
            try self.finishWith(.context_full, msg, now_ms);
            return;
        }

        // 9. Terminal error
        try self.finishWith(.@"error", failure_msg, now_ms);
    }

    fn handleModelResponse(
        self: *Session,
        resp: *const pmod.ModelResponse,
        earlier_usages: []const meter.Usage,
        latency_s: f64,
        now_ms: i64,
    ) !void {
        const wire_msg_count = if (self.built_req) |br| br.wire_message_count else 0;
        try self.recordModelResponseTrace(resp, latency_s, now_ms);
        self.clearActiveRequest();

        const eff_api_base = if (self.cfg.api_base.len > 0) self.cfg.api_base else self.cfg.provider.defaultApiBase();
        for (earlier_usages) |eu| {
            _ = self.meta.accountForHost(eu, eff_api_base, self.cfg.model, self.cfg.pricing_override, 0.0);
        }
        const cost_opt = self.meta.accountForHost(resp.usage, eff_api_base, self.cfg.model, self.cfg.pricing_override, latency_s);
        self.context_est = null;
        try self.journalModelCall(resp, cost_opt, latency_s, now_ms);

        if (self.compaction.active) {
            try self.handleCompactionResponse(resp, now_ms);
            return;
        }

        // Main turn accepted!
        self.transcript.edited_pending = false;
        self.overflow_compacted = false;

        if (self.cfg.provider == .anthropic and wire_msg_count > 0) {
            self.pushRequestEnd(wire_msg_count);
        }
        if (self.pending_checkpoint) |cp| {
            var updated = cp;
            updated.tokens = self.meta.last_context_tokens;
            self.compaction_checkpoint = updated;
            self.pending_checkpoint = null;
        }
        if (resp.steered.len > 0) {
            try self.markSteeredConsumed(resp.steered, now_ms);
        }

        if (self.detectRefusal(resp)) |category| {
            try self.handleRefusalResponse(category, now_ms);
            return;
        }

        var d = try self.providerDigest(resp, self.cfg.keep_reasoning_items);
        defer d.deinit();

        const trimmed_reply = std.mem.trim(u8, d.reply_text, " \t\r\n");
        if (d.calls.len == 0 and trimmed_reply.len == 0 and resp.status != .incomplete) {
            try self.handleEmptyReply(d.new_items, now_ms);
            return;
        }

        try self.commitTurnOutput(resp, &d, now_ms);
    }

    fn recordModelResponseTrace(
        self: *Session,
        resp: *const pmod.ModelResponse,
        latency_s: f64,
        now_ms: i64,
    ) !void {
        const n = self.active_req_num orelse return;
        const ts_s = @as(f64, @floatFromInt(now_ms)) / 1000.0;
        var ua = std.heap.ArenaAllocator.init(self.gpa);
        defer ua.deinit();
        var uo: json_util.ObjectMap = .empty;
        try json_util.putInt(ua.allocator(), &uo, "input_tokens", @intCast(resp.usage.input_tokens));
        try json_util.putInt(ua.allocator(), &uo, "output_tokens", @intCast(resp.usage.output_tokens));
        try self.trace.recordResponseOk(
            n,
            ts_s,
            latency_s,
            if (resp.status == .incomplete) "incomplete" else "completed",
            resp.output,
            .{ .object = uo },
            resp.stop_reason,
            resp.refusal,
            resp.incomplete_details,
        );
        for (self.pending_summaries.items) |ps| {
            try self.trace.recordNote(n, "summary", ts_s, ps);
            var jo: json_util.ObjectMap = .empty;
            try json_util.putString(ua.allocator(), &jo, "text", ps);
            const js = try json_util.stringify(ua.allocator(), Value{ .object = jo });
            try self.appendJournal(now_ms, "reasoning", js);
        }
    }

    fn journalModelCall(
        self: *Session,
        resp: *const pmod.ModelResponse,
        cost_opt: ?f64,
        latency_s: f64,
        now_ms: i64,
    ) !void {
        var aa = std.heap.ArenaAllocator.init(self.gpa);
        defer aa.deinit();
        var jo: json_util.ObjectMap = .empty;
        try json_util.putString(aa.allocator(), &jo, "request_model", self.cfg.model);
        if (resp.model) |rm| try json_util.putString(aa.allocator(), &jo, "model", rm);
        if (self.compaction.active) try json_util.putString(aa.allocator(), &jo, "purpose", "compaction");
        try json_util.putString(aa.allocator(), &jo, "status", if (resp.status == .incomplete) "incomplete" else "completed");
        try json_util.putInt(aa.allocator(), &jo, "input_tokens", @intCast(resp.usage.input_tokens));
        try json_util.putInt(aa.allocator(), &jo, "cached_tokens", @intCast(resp.usage.cached_tokens));
        try json_util.putInt(aa.allocator(), &jo, "cache_write_tokens", @intCast(resp.usage.cache_write_tokens));
        try json_util.putInt(aa.allocator(), &jo, "output_tokens", @intCast(resp.usage.output_tokens));
        try json_util.putInt(aa.allocator(), &jo, "reasoning_tokens", @intCast(resp.usage.reasoning_tokens));
        if (cost_opt) |c| try json_util.putFloat(aa.allocator(), &jo, "cost_usd", c);
        try json_util.putFloat(aa.allocator(), &jo, "latency_s", meter.round1(latency_s));
        const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
        try self.appendJournal(now_ms, "model_call", js);
    }

    fn handleCompactionResponse(self: *Session, resp: *const pmod.ModelResponse, now_ms: i64) !void {
        std.debug.assert(self.compaction.active);
        const was_force = self.compaction.force;
        self.meta.last_context_tokens = self.compaction.saved_last_context;
        self.context_est = self.compaction.saved_context_est;

        var d = try self.providerDigest(resp, false);
        defer d.deinit();
        const refused = self.detectRefusal(resp) != null;
        const trimmed = std.mem.trim(u8, d.reply_text, " \t\r\n");
        if (resp.status != .completed or d.calls.len > 0 or trimmed.len == 0 or refused) {
            const need_setup = self.compaction.need_before_call_finish;
            try self.abortCompaction("the summary was empty, incomplete, refused, or contained tool calls", now_ms);
            if (was_force) {
                const msg = try self.formatContextFull();
                defer self.gpa.free(msg);
                try self.finishWith(.context_full, msg, now_ms);
            } else if (need_setup) {
                try self.finishBeforeCallSetup(now_ms);
            } else {
                self.resetRetryCounters();
                self.phase = .prepare_call;
            }
            return;
        }

        const part = if (self.compaction.stage == 1)
            try std.fmt.allocPrint(self.gpa, "## Current Task (Early Messages)\n{s}", .{trimmed})
        else
            try self.gpa.dupe(u8, trimmed);
        try self.compaction.parts.append(self.gpa, part);

        if (self.compaction.stage == 0 and self.compaction.has_split_prefix) {
            self.compaction.stage = 1;
            self.resetRetryCounters();
            self.phase = .prepare_call;
            return;
        }
        // Check for concurrent transcript edit before replacing items
        self.phase = .compaction_check_concurrent_edit;
    }

    fn handleRefusalResponse(self: *Session, category: []const u8, now_ms: i64) !void {
        const msg = if (category.len > 0)
            try std.fmt.allocPrint(
                self.gpa,
                "the model's safety classifier declined this turn ({s}); nothing from that response was kept or run",
                .{category},
            )
        else
            try self.gpa.dupe(u8, "the model's safety classifier declined this turn; nothing from that response was kept or run");
        defer self.gpa.free(msg);
        try self.appendJournal(now_ms, "refusal", "{}");
        try self.finishWith(.stopped_refusal, msg, now_ms);
    }

    fn handleEmptyReply(self: *Session, new_items: []const Value, now_ms: i64) !void {
        self.empty_replies += 1;
        // Preserve any steered user messages from WS chain
        for (new_items) |it| {
            if (std.mem.eql(u8, json_util.getString(it, "role") orelse "", "user")) {
                try self.transcript.appendClone(it);
            }
        }
        if (self.empty_replies >= 3) {
            try self.finishWith(
                .@"error",
                "the model returned no assistant text or tool calls in 3 consecutive responses; no final answer was received",
                now_ms,
            );
            return;
        }
        const log_msg = try std.fmt.allocPrint(
            self.gpa,
            "model returned no assistant text or tool calls; retrying in {d}ms ({d}/2)",
            .{ self.cfg.retry_delay_base_ms, self.empty_replies },
        );
        try self.emitEvent(.{ .kind = .log, .turn = self.meta.turn, .text = log_msg });
        try self.scheduleSleep(
            self.cfg.retry_delay_base_ms,
            "the model sent an empty reply",
            .empty,
            self.empty_replies - 1,
            2,
            null,
            "",
            true,
        );
        self.schedulePersist(.awaiting_sleep, true, true, true);
    }

    fn commitTurnOutput(self: *Session, resp: *const pmod.ModelResponse, d: *const pmod.DigestResult, now_ms: i64) !void {
        self.empty_replies = 0;
        if (self.progress_reminder) |*rem| {
            rem.observe(d.reply_text, now_ms);
        }

        for (d.new_items) |it| {
            try self.transcript.appendClone(it);
        }

        if (resp.status == .incomplete) {
            const det_json = if (resp.incomplete_details) |inc|
                try json_util.stringify(self.gpa, inc)
            else
                try self.gpa.dupe(u8, "null");
            defer self.gpa.free(det_json);
            const note = try std.fmt.allocPrint(self.gpa, "[harness] the model response was cut off: {s}", .{det_json});
            try self.notes.append(self.gpa, note);
        }

        if (d.reply_text.len > 0) {
            var aa = std.heap.ArenaAllocator.init(self.gpa);
            defer aa.deinit();
            var jo: json_util.ObjectMap = .empty;
            try json_util.putString(aa.allocator(), &jo, "text", d.reply_text);
            const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
            try self.appendJournal(now_ms, "assistant", js);
        }

        if (self.current_turn_reply.len > 0) self.gpa.free(self.current_turn_reply);
        self.current_turn_reply = try self.gpa.dupe(u8, d.reply_text);
        self.current_turn_incomplete = resp.status == .incomplete;

        self.clearPendingCalls();
        for (d.calls) |tc| {
            try self.enqueueToolCall(tc);
        }
        self.phase = .executing_tools;
        std.debug.assert(self.next_call_idx == 0);
        std.debug.assert(self.pending_calls.items.len == d.calls.len);
    }

    fn enqueueToolCall(self: *Session, tc: pmod.ToolCall) !void {
        var parsed_args: ?std.json.Parsed(Value) = null;
        defer if (parsed_args) |*p| p.deinit();

        var immediate_err: ?[]u8 = null;
        var cmd: []u8 = &.{};
        var desc: ?[]u8 = null;
        var timeout_s: u32 = self.cfg.bash_timeout_s;

        if (tc.invalid) |inv| {
            immediate_err = try self.gpa.dupe(u8, inv);
        } else {
            if (json_util.parse(self.gpa, if (tc.arguments.len > 0) tc.arguments else "{}")) |p| {
                parsed_args = p;
                if (try transcript_mod.invalidArguments(self.gpa, tc.name, p.value)) |inv_msg| {
                    immediate_err = inv_msg;
                } else if (std.mem.eql(u8, tc.name, "bash")) {
                    const tres = try transcript_mod.resolveBashTimeout(self.gpa, p.value, self.cfg.bash_timeout_s);
                    switch (tres) {
                        .ok => |t| {
                            timeout_s = t;
                            cmd = try self.gpa.dupe(u8, json_util.getString(p.value, "command") orelse "");
                            if (json_util.getString(p.value, "description")) |d| {
                                desc = try self.gpa.dupe(u8, d);
                            }
                        },
                        .err_msg => |em| immediate_err = em,
                    }
                }
            } else |err| {
                immediate_err = try std.fmt.allocPrint(self.gpa, "{s}: arguments are not valid JSON ({s})", .{ tc.name, @errorName(err) });
            }
        }

        try self.pending_calls.append(self.gpa, .{
            .call_id = try self.gpa.dupe(u8, tc.call_id),
            .name = try self.gpa.dupe(u8, tc.name),
            .arguments = try self.gpa.dupe(u8, tc.arguments),
            .invalid = if (tc.invalid) |v| try self.gpa.dupe(u8, v) else null,
            .command = cmd,
            .description = desc,
            .timeout_s = timeout_s,
            .immediate_error = immediate_err,
        });
    }

    fn recordToolResultInternal(self: *Session, call_id: []const u8, tool_name: []const u8, result_text: []const u8) !void {
        const item = try self.providerToolResult(self.transcript.allocator(), call_id, result_text);
        try self.transcript.appendOwned(item);
        try self.emitEvent(.{
            .kind = .tool_end,
            .turn = self.meta.turn,
            .tool_name = try self.gpa.dupe(u8, tool_name),
            .tool_call_id = try self.gpa.dupe(u8, call_id),
            .text = try self.gpa.dupe(u8, result_text),
        });
    }

    fn detectRefusal(self: *const Session, resp: *const pmod.ModelResponse) ?[]const u8 {
        _ = self;
        if (resp.refusal) |rf| {
            if (rf == .object) {
                return json_util.getString(rf, "category") orelse "";
            }
            return "";
        }
        if (resp.output == .array) {
            for (resp.output.array.items) |it| {
                if (it != .object) continue;
                if (!std.mem.eql(u8, json_util.getString(it, "type") orelse "", "message")) continue;
                if (json_util.getArray(it, "content")) |parts| {
                    for (parts) |p| {
                        if (std.mem.eql(u8, json_util.getString(p, "type") orelse "", "refusal")) {
                            return "";
                        }
                    }
                }
            }
        }
        return null;
    }

    fn maybeBeginCompaction(self: *Session, force: bool, now_ms: i64) !bool {
        if (!self.cfg.compaction.enabled) return false;
        return self.beginCompactionInternal(force, force, if (force) "overflow" else "threshold", now_ms);
    }

    fn beginCompactionInternal(
        self: *Session,
        is_overflow: bool,
        bypass_threshold: bool,
        reason_label: []const u8,
        now_ms: i64,
    ) !bool {
        const opts = self.cfg.compaction;

        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const tools = try prompt_mod.bashToolSpecs(scratch.allocator(), self.cfg.user_name, self.cfg.shell_mode);

        const before = try compaction_mod.contextTokens(
            self.gpa,
            self.compaction_checkpoint,
            self.transcript.items.items,
            self.cfg.model,
            self.cfg.provider.toString(),
            self.rendered_prompt,
            tools,
        );
        const limit = compaction_mod.threshold(self.cfg.context_window, opts);
        if (!bypass_threshold and (limit == null or before <= limit.?)) return false;

        var prep = (try compaction_mod.prepare(self.gpa, self.transcript.items.items, opts.keep_recent_tokens)) orelse return false;
        defer prep.deinit(self.gpa);

        self.compaction.reset(self.gpa);
        self.compaction.active = true;
        self.compaction.force = is_overflow;
        self.compaction.tokens_before = before;
        self.compaction.original_sha = self.transcript.saved_sha;
        self.compaction.kept_cut = prep.cut;
        self.compaction.saved_last_context = self.meta.last_context_tokens;
        self.compaction.saved_context_est = self.context_est;
        self.compaction.original_items_count = self.transcript.items.items.len;

        if (prep.history.len > 0 or prep.previous.len > 0) {
            self.compaction.history_prompt = try compaction_mod.buildSummaryPrompt(
                self.gpa,
                prep.history,
                self.cfg.provider,
                prep.previous,
                false,
            );
            self.compaction.stage = 0;
        } else {
            self.compaction.stage = 1;
        }
        if (prep.prefix.len > 0) {
            self.compaction.prefix_prompt = try compaction_mod.buildSummaryPrompt(
                self.gpa,
                prep.prefix,
                self.cfg.provider,
                "",
                true,
            );
            self.compaction.has_split_prefix = true;
        }

        try self.emitEvent(.{
            .kind = .compaction_start,
            .turn = self.meta.turn,
            .tokens_before = before,
            .text = try self.gpa.dupe(u8, reason_label),
        });
        _ = now_ms;
        return true;
    }

    fn finalizeCompaction(self: *Session, now_ms: i64) !void {
        const force = self.compaction.force;
        const need_setup = self.compaction.need_before_call_finish;
        const tokens_before = self.compaction.tokens_before;
        const old_count = self.compaction.original_items_count;
        const cut = @min(self.compaction.kept_cut, self.transcript.items.items.len);

        if (!std.mem.eql(u8, &self.transcript.saved_sha, &self.compaction.original_sha)) {
            try self.abortCompaction("the transcript changed while summarizing; kept the edit", now_ms);
            if (need_setup) {
                try self.finishBeforeCallSetup(now_ms);
            } else {
                self.resetRetryCounters();
                self.phase = .prepare_call;
            }
            return;
        }

        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(self.gpa);
        for (self.compaction.parts.items, 0..) |part, i| {
            if (i > 0) try joined.appendSlice(self.gpa, "\n\n");
            try joined.appendSlice(self.gpa, part);
        }

        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const aa = scratch.allocator();

        const summary_text = try std.fmt.allocPrint(aa, "{s}{s}{s}", .{
            compaction_mod.PREFIX,
            joined.items,
            compaction_mod.SUFFIX,
        });
        var part: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &part, "type", "input_text");
        try json_util.putString(aa, &part, "text", summary_text);
        const summary_msg = try self.providerUser(aa, &.{.{ .object = part }});

        var replacement: std.ArrayList(Value) = .empty;
        try replacement.append(aa, summary_msg);
        for (self.transcript.items.items[cut..]) |k| try replacement.append(aa, k);

        if (joined.items.len == 0 or compaction_mod.estimateItems(replacement.items) >= compaction_mod.estimateItems(self.transcript.items.items)) {
            try self.abortCompaction("the summary would not reduce the context", now_ms);
            if (force) {
                const msg = try self.formatContextFull();
                defer self.gpa.free(msg);
                try self.finishWith(.context_full, msg, now_ms);
            } else if (need_setup) {
                try self.finishBeforeCallSetup(now_ms);
            } else {
                self.resetRetryCounters();
                self.phase = .prepare_call;
            }
            return;
        }

        try self.trace.recordEdit(
            self.meta.turn,
            "compaction",
            @as(f64, @floatFromInt(now_ms)) / 1000.0,
            self.transcript.items.items,
            replacement.items,
        );

        try self.transcript.replaceItemsClone(replacement.items);
        self.request_ends_len = 0;
        self.compaction_checkpoint = null;
        const tools = try prompt_mod.bashToolSpecs(aa, self.cfg.user_name, self.cfg.shell_mode);
        self.context_est = try compaction_mod.contextTokens(
            self.gpa,
            null,
            self.transcript.items.items,
            self.cfg.model,
            self.cfg.provider.toString(),
            self.rendered_prompt,
            tools,
        );
        self.transcript.edited_pending = true;
        self.compaction.reset(self.gpa);

        try self.emitEvent(.{
            .kind = .compaction,
            .turn = self.meta.turn,
            .tokens_before = tokens_before,
            .tokens_after_est = self.context_est,
            .items_before = old_count,
            .items_after = self.transcript.items.items.len,
            .text = try self.gpa.dupe(u8, if (force) "overflow" else "threshold"),
        });

        self.schedulePersist(.prepare_call, true, false, true);
        if (need_setup) {
            try self.finishBeforeCallSetup(now_ms);
        } else {
            if (self.cfg.compaction.enabled) {
                self.pending_checkpoint = try self.buildUsageCheckpoint();
            } else {
                self.pending_checkpoint = null;
            }
            self.resetRetryCounters();
            self.phase = .prepare_call;
        }
    }

    fn abortCompaction(self: *Session, err_text: []const u8, now_ms: i64) !void {
        self.meta.last_context_tokens = self.compaction.saved_last_context;
        self.context_est = self.compaction.saved_context_est;
        self.compaction.reset(self.gpa);
        try self.emitEvent(.{
            .kind = .compaction_failed,
            .turn = self.meta.turn,
            .text = try self.gpa.dupe(u8, err_text),
        });
        try self.appendJournalError(now_ms, "compaction_failed", err_text);
    }

    fn buildUsageCheckpoint(self: *Session) !compaction_mod.UsageCheckpoint {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const tools = try prompt_mod.bashToolSpecs(scratch.allocator(), self.cfg.user_name, self.cfg.shell_mode);
        return .{
            .count = self.transcript.items.items.len,
            .prefix_sha = try compaction_mod.fingerprintItems(self.gpa, self.transcript.items.items),
            .request_sha = try compaction_mod.computeRequestFingerprint(
                self.gpa,
                self.cfg.model,
                self.cfg.provider.toString(),
                self.rendered_prompt,
                tools,
            ),
            .tokens = 0,
        };
    }

    fn pushRequestEnd(self: *Session, count: usize) void {
        if (self.request_ends_len < 3) {
            self.request_ends[self.request_ends_len] = count;
            self.request_ends_len += 1;
        } else {
            self.request_ends[0] = self.request_ends[1];
            self.request_ends[1] = self.request_ends[2];
            self.request_ends[2] = count;
        }
    }

    fn markSteeredConsumed(self: *Session, texts: []const []const u8, now_ms: i64) !void {
        for (texts) |t| {
            for (self.inbox.items, 0..) |item, i| {
                if (!item.hasImages() and std.mem.eql(u8, item.text, t)) {
                    var rem = self.inbox.orderedRemove(i);
                    rem.deinit(self.gpa);
                    break;
                }
            }
            try self.emitEvent(.{
                .kind = .delivered,
                .turn = self.meta.turn,
                .text = try self.gpa.dupe(u8, t),
                .steered = true,
            });
            var aa = std.heap.ArenaAllocator.init(self.gpa);
            defer aa.deinit();
            var jo: json_util.ObjectMap = .empty;
            try json_util.putString(aa.allocator(), &jo, "text", t);
            try json_util.putBool(aa.allocator(), &jo, "queued", true);
            try json_util.putBool(aa.allocator(), &jo, "steered", true);
            const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
            try self.appendJournal(now_ms, "user", js);
        }
    }

    fn drainInbox(self: *Session, now_ms: i64) !void {
        while (self.inbox.items.len > 0) {
            var q = self.inbox.orderedRemove(0);
            defer q.deinit(self.gpa);
            try self.appendUserMessage(q.text, if (q.hasImages()) q.images_json else null);
            try self.emitEvent(.{
                .kind = .delivered,
                .turn = self.meta.turn,
                .text = try self.gpa.dupe(u8, q.text),
                .steered = false,
            });
            var aa = std.heap.ArenaAllocator.init(self.gpa);
            defer aa.deinit();
            var jo: json_util.ObjectMap = .empty;
            try json_util.putString(aa.allocator(), &jo, "text", q.text);
            try json_util.putBool(aa.allocator(), &jo, "queued", true);
            const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
            try self.appendJournal(now_ms, "user", js);
        }
    }

    fn appendUserMessage(self: *Session, text: []const u8, images_json: ?[]const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const aa = scratch.allocator();

        var parts = json_util.Array.init(aa);
        var txt_part: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &txt_part, "type", "input_text");
        try json_util.putString(aa, &txt_part, "text", text);
        try parts.append(.{ .object = txt_part });

        if (images_json) |im_raw| {
            if (json_util.parseLeaky(aa, im_raw)) |v| {
                if (v == .array) {
                    for (v.array.items) |im| try parts.append(im);
                }
            } else |_| {}
        }

        const msg = try self.providerUser(aa, parts.items);
        try self.transcript.appendClone(msg);
    }

    fn flushNotes(self: *Session) !void {
        if (self.notes.items.len == 0) return;
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(self.gpa);
        for (self.notes.items, 0..) |n, i| {
            if (i > 0) try joined.append(self.gpa, '\n');
            try joined.appendSlice(self.gpa, n);
            self.gpa.free(n);
        }
        self.notes.clearRetainingCapacity();
        try self.providerAddNote(joined.items);
    }

    fn fallbackHttp(self: *Session, detail: []const u8) !void {
        self.ws_off = true;
        try self.emitEvent(.{
            .kind = .transport_fallback,
            .turn = self.meta.turn,
            .text = try self.gpa.dupe(u8, detail[0..@min(detail.len, 2000)]),
        });
    }

    fn backoffDelayMs(self: *Session, attempt: u32) u64 {
        const shift: u6 = @intCast(@min(attempt, MAX_BACKOFF_SHIFT));
        const scaled: u64 = self.cfg.retry_delay_base_ms *| (@as(u64, 1) << shift);
        const jitter = 0.9 + self.prng.random().float(f64) * 0.2;
        const jittered = @round(@as(f64, @floatFromInt(scaled)) * jitter);
        if (!std.math.isFinite(jittered) or jittered >= @as(f64, 0x1p64)) return std.math.maxInt(u64);
        if (jittered <= 0.0) return 0;
        return @intFromFloat(jittered);
    }

    fn canWaitBudget(self: *const Session, wait_ms: u64) bool {
        const budget = self.cfg.retry_budget_s orelse return true;
        return self.retry_waited_s + (@as(f64, @floatFromInt(wait_ms)) / 1000.0) <= budget;
    }

    fn scheduleSleep(
        self: *Session,
        wait_ms: u64,
        reason: []const u8,
        layer: RetryLayer,
        attempt: u32,
        max_retries: ?u32,
        status: ?u16,
        detail: []const u8,
        is_empty: bool,
    ) !void {
        self.clearActiveRequest();
        if (self.pending_sleep_reason.len > 0) self.gpa.free(self.pending_sleep_reason);
        self.pending_sleep_reason = try self.gpa.dupe(u8, reason);
        self.pending_sleep_ms = wait_ms;
        self.pending_sleep_layer = layer;
        self.pending_sleep_attempt = attempt + 1;
        self.pending_sleep_max = max_retries;
        self.pending_sleep_is_empty = is_empty;
        if (status) |st| {
            if (st == 429 or st >= 500) {
                self.meta.throttle_waits += 1;
                self.meta.throttle_wait_s += @as(f64, @floatFromInt(wait_ms)) / 1000.0;
            }
        }
        try self.emitEvent(.{
            .kind = .retry,
            .turn = self.meta.turn,
            .text = try self.gpa.dupe(u8, if (detail.len > 0) detail[0..@min(detail.len, 2000)] else reason),
            .wait_ms = wait_ms,
            .attempt = attempt + 1,
            .max_retries = max_retries,
            .status_code = status,
            .layer = layer,
        });
        self.phase = .awaiting_sleep;
    }

    fn schedulePersist(self: *Session, next_phase: Phase, tr: bool, lg: bool, meta: bool) void {
        std.debug.assert(tr or meta);
        if (lg) std.debug.assert(tr);
        std.debug.assert(next_phase != .idle);
        self.phase = next_phase;
        self.need_persist_after = next_phase;
        self.persist_save_transcript = self.persist_save_transcript or tr;
        self.persist_save_last_good = self.persist_save_last_good or lg;
        self.persist_save_meta = self.persist_save_meta or meta;
        std.debug.assert(self.persist_save_transcript or self.persist_save_meta);
        std.debug.assert(!self.persist_save_last_good or self.persist_save_transcript);
    }

    fn setFinishSummary(self: *Session, s: []const u8) !void {
        if (self.finish_summary.len > 0) self.gpa.free(self.finish_summary);
        self.finish_summary = try self.gpa.dupe(u8, s);
    }

    fn finishWith(self: *Session, st: SessionStatus, summary: []const u8, now_ms: i64) !void {
        std.debug.assert(st != .idle and st != .running);
        self.status = st;
        try self.setFinishSummary(summary);
        {
            var aa = std.heap.ArenaAllocator.init(self.gpa);
            defer aa.deinit();
            var jo: json_util.ObjectMap = .empty;
            try json_util.putString(aa.allocator(), &jo, "status", st.toString());
            try json_util.putString(aa.allocator(), &jo, "summary", summary[0..@min(summary.len, 2000)]);
            const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
            try self.appendJournal(now_ms, if (self.cfg.interactive) "turn_end" else "finish", js);
        }
        self.schedulePersist(.done, true, true, true);
        self.phase = .done;
        std.debug.assert(self.phase == .done);
        std.debug.assert(self.status == st);
        std.debug.assert(self.finish_summary.len > 0 or st == .done or st == .replied);
        std.debug.assert(self.persist_save_transcript and self.persist_save_meta);
    }

    fn formatContextFull(self: *const Session) ![]u8 {
        var last_buf: [32]u8 = undefined;
        const last_s = meter.formatCommas(&last_buf, self.meta.last_context_tokens);
        if (self.cfg.context_window) |w| {
            var win_buf: [32]u8 = undefined;
            const win_s = meter.formatCommas(&win_buf, w);
            return std.fmt.allocPrint(
                self.gpa,
                "the context no longer fits the model's window of {s} tokens (last request: {s} tokens before this turn)",
                .{ win_s, last_s },
            );
        }
        return std.fmt.allocPrint(
            self.gpa,
            "the context no longer fits the model's window tokens (last request: {s} tokens before this turn)",
            .{last_s},
        );
    }

    fn emitEvent(self: *Session, ev: HarnessEvent) !void {
        try self.pending_events.append(self.gpa, ev);
    }

    fn appendJournal(self: *Session, now_ms: i64, kind: []const u8, fields_json_obj: []const u8) !void {
        const neg = now_ms < 0;
        const abs_ms: u64 = @abs(now_ms);
        const secs: u64 = abs_ms / 1000;
        const frac_ms: u64 = abs_ms % 1000;
        const sign: []const u8 = if (neg) "-" else "";
        const inner = std.mem.trim(u8, fields_json_obj, " \t\r\n");
        const line = if (inner.len > 2 and inner[0] == '{' and inner[inner.len - 1] == '}')
            try std.fmt.allocPrint(
                self.gpa,
                "{{\"ts\":{s}{d}.{d:0>3},\"turn\":{d},\"kind\":\"{s}\",{s}}}\n",
                .{ sign, secs, frac_ms, self.meta.turn, kind, inner[1 .. inner.len - 1] },
            )
        else
            try std.fmt.allocPrint(
                self.gpa,
                "{{\"ts\":{s}{d}.{d:0>3},\"turn\":{d},\"kind\":\"{s}\"}}\n",
                .{ sign, secs, frac_ms, self.meta.turn, kind },
            );
        try self.pending_journal.append(self.gpa, line);
    }

    fn appendJournalError(self: *Session, now_ms: i64, kind: []const u8, err_text: []const u8) !void {
        var aa = std.heap.ArenaAllocator.init(self.gpa);
        defer aa.deinit();
        var jo: json_util.ObjectMap = .empty;
        try json_util.putString(aa.allocator(), &jo, "error", err_text);
        const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
        try self.appendJournal(now_ms, kind, js);
    }

    // ---- Provider dispatch helpers -----------------------------------------

    fn providerUser(self: *const Session, allocator: Allocator, parts: []const Value) !Value {
        return switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) try responses.user(allocator, parts) else return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic) try anthropic.user(allocator, parts) else return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat) try chat.user(allocator, parts) else return error.ProviderDisabled,
        };
    }

    fn providerAddNote(self: *Session, text: []const u8) !void {
        const aa = self.transcript.allocator();
        const prev_len = self.transcript.items.items.len;
        var managed = json_util.Array.init(aa);
        try managed.appendSlice(self.transcript.items.items);
        switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) try responses.addNote(aa, &managed, text) else return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic) try anthropic.addNote(aa, &managed, self.cfg.model, text) else return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat) try chat.addNote(aa, &managed, text) else return error.ProviderDisabled,
        }
        self.transcript.items.clearRetainingCapacity();
        try self.transcript.items.appendSlice(aa, managed.items);
        if (managed.items.len <= prev_len and prev_len > 0) {
            self.transcript.invalidateFrom(prev_len - 1);
        }
        self.transcript.assertValidItems();
    }

    fn providerToolResult(self: *const Session, allocator: Allocator, call_id: []const u8, output: []const u8) !Value {
        return switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) try responses.toolResult(allocator, call_id, output) else return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic) try anthropic.toolResult(allocator, call_id, output) else return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat) try chat.toolResult(allocator, call_id, output) else return error.ProviderDisabled,
        };
    }

    fn providerDigest(self: *const Session, resp: *const pmod.ModelResponse, keep_reasoning: bool) !pmod.DigestResult {
        return switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) try responses.digest(self.gpa, resp, keep_reasoning) else return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic) try anthropic.digest(self.gpa, resp, keep_reasoning) else return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat) try chat.digest(self.gpa, resp, keep_reasoning) else return error.ProviderDisabled,
        };
    }

    fn providerOpenCalls(self: *const Session, allocator: Allocator) ![][]u8 {
        return switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) try responses.openCalls(allocator, self.transcript.items.items) else return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic) try anthropic.openCalls(allocator, self.transcript.items.items) else return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat) try chat.openCalls(allocator, self.transcript.items.items) else return error.ProviderDisabled,
        };
    }

    fn providerPairCalls(self: *Session, text: []const u8) !usize {
        const aa = self.transcript.allocator();
        var managed = json_util.Array.init(aa);
        try managed.appendSlice(self.transcript.items.items);
        const added = switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) try responses.pairCalls(aa, &managed, text) else return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic) try anthropic.pairCalls(aa, &managed, text) else return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat) try chat.pairCalls(aa, &managed, text) else return error.ProviderDisabled,
        };
        self.transcript.items.clearRetainingCapacity();
        try self.transcript.items.appendSlice(aa, managed.items);
        if (added > 0) self.transcript.invalidateCache();
        self.transcript.assertValidItems();
        return added;
    }

    fn providerStripImages(self: *Session) !usize {
        const aa = self.transcript.allocator();
        var managed = json_util.Array.init(aa);
        try managed.appendSlice(self.transcript.items.items);
        const removed = switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) try responses.stripImages(aa, &managed) else return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic) try anthropic.stripImages(aa, &managed) else return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat) try chat.stripImages(aa, &managed) else return error.ProviderDisabled,
        };
        self.transcript.items.clearRetainingCapacity();
        try self.transcript.items.appendSlice(aa, managed.items);
        if (removed > 0) self.transcript.invalidateCache();
        self.transcript.assertValidItems();
        return removed;
    }

    fn providerStripReasoning(self: *Session) !usize {
        const aa = self.transcript.allocator();
        var managed = json_util.Array.init(aa);
        try managed.appendSlice(self.transcript.items.items);
        const removed = switch (self.cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) responses.stripReasoning(&managed) else return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic) try anthropic.stripReasoning(aa, &managed) else return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat) chat.stripReasoning(&managed) else return error.ProviderDisabled,
        };
        self.transcript.items.clearRetainingCapacity();
        try self.transcript.items.appendSlice(aa, managed.items);
        if (removed > 0) self.transcript.invalidateCache();
        self.transcript.assertValidItems();
        return removed;
    }

    pub fn serializeMetaJson(self: *const Session, allocator: Allocator, now_ms: i64) ![]u8 {
        var aa = std.heap.ArenaAllocator.init(allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var m: json_util.ObjectMap = .empty;
        try json_util.putInt(a, &m, "turn", @intCast(self.meta.turn));
        try json_util.putFloat(a, &m, "t0", @as(f64, @floatFromInt(self.meta.t0_ms)) / 1000.0);
        try json_util.putFloat(a, &m, "elapsed_s", meter.round1(@as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.meta.t0_ms))) / 1000.0));
        try json_util.putString(a, &m, "status", self.status.toString());
        if (self.finish_summary.len > 0) {
            try json_util.putString(a, &m, "finish_summary", self.finish_summary);
        } else {
            try json_util.putValue(a, &m, "finish_summary", .null);
        }
        try json_util.putInt(a, &m, "model_calls", @intCast(self.meta.model_calls));
        try json_util.putInt(a, &m, "input_tokens", @intCast(self.meta.input_tokens));
        try json_util.putInt(a, &m, "cached_tokens", @intCast(self.meta.cached_tokens));
        try json_util.putInt(a, &m, "cache_write_tokens", @intCast(self.meta.cache_write_tokens));
        try json_util.putInt(a, &m, "output_tokens", @intCast(self.meta.output_tokens));
        try json_util.putInt(a, &m, "reasoning_tokens", @intCast(self.meta.reasoning_tokens));
        try json_util.putFloat(a, &m, "cost_usd", self.meta.cost_usd);
        try json_util.putBool(a, &m, "cost_known", self.meta.cost_known);
        try json_util.putInt(a, &m, "last_context_tokens", @intCast(self.meta.last_context_tokens));
        try json_util.putFloat(a, &m, "model_latency_s", self.meta.model_latency_s);
        try json_util.putInt(a, &m, "throttle_waits", @intCast(self.meta.throttle_waits));
        try json_util.putFloat(a, &m, "throttle_wait_s", self.meta.throttle_wait_s);
        try json_util.putInt(a, &m, "tool_calls", @intCast(self.meta.tool_calls));
        try json_util.putInt(a, &m, "bash_calls", @intCast(self.meta.bash_calls));
        try json_util.putInt(a, &m, "transcript_edits", @intCast(self.meta.transcript_edits));
        try json_util.putBool(a, &m, "transcript_edit_pending", self.transcript.edited_pending);
        if (self.transcript.has_saved_sha) {
            try json_util.putString(a, &m, "transcript_sha", &self.transcript.saved_sha);
        } else {
            try json_util.putString(a, &m, "transcript_sha", "");
        }
        try json_util.putString(a, &m, "session_id", self.cfg.session_id);
        try json_util.putString(a, &m, "auth", self.cfg.auth_kind);
        try json_util.putString(a, &m, "version", "0.1.0");

        const body = try json_util.stringifyPretty(allocator, Value{ .object = m });
        defer allocator.free(body);
        const with_nl = try allocator.alloc(u8, body.len + 1);
        @memcpy(with_nl[0..body.len], body);
        with_nl[body.len] = '\n';
        return with_nl;
    }
};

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
        try std.testing.expect(std.mem.indexOf(u8, sess.rendered_prompt, "an image block") != null);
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
