const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const errors = @import("errors.zig");
const meter = @import("meter.zig");
const output_mod = @import("output.zig");
const prompt_mod = @import("prompt.zig");
const transcript_mod = @import("transcript.zig");
const calltrace_mod = @import("calltrace.zig");
const compaction_mod = @import("compaction.zig");
const pmod = @import("providers/mod.zig");
const responses = @import("providers/responses.zig");
const root = @import("root.zig");

pub const config = @import("harness/config.zig");
pub const events = @import("harness/events.zig");
pub const provider_dispatch = @import("harness/provider_dispatch.zig");

pub const Value = json_util.Value;

/// Upper bound on internal state-machine transitions per `Session.step()` invocation.
pub const MAX_INTERNAL_STEPS: u16 = 64;
pub const MAX_BACKOFF_SHIFT: u6 = 20;
pub const MAX_CONN_BACKOFF_SHIFT: u6 = 4;
pub const MAX_CONN_RETRY_CAP_MS: u64 = 60_000;
pub const MAX_RETRY_AFTER_MS: u64 = 86_400_000;
pub const MAX_RETRY_BASE_MS = config.MAX_RETRY_BASE_MS;

pub const AccountMapping = config.AccountMapping;
pub const AuthMode = config.AuthMode;
pub const WsMode = config.WsMode;
pub const SessionStatus = config.SessionStatus;
pub const SessionConfig = config.SessionConfig;
pub const ToolSpec = config.ToolSpec;
pub const ToolsMode = config.ToolsMode;
pub const MAX_CUSTOM_TOOLS = config.MAX_CUSTOM_TOOLS;
pub const applySessionConfigJson = config.applySessionConfigJson;

pub const EditPoint = events.EditPoint;
pub const RetryLayer = events.RetryLayer;
pub const NetworkErrorKind = events.NetworkErrorKind;
pub const EventKind = events.EventKind;
pub const HarnessEvent = events.HarnessEvent;
pub const Action = events.Action;
pub const writeEventJson = events.writeEventJson;

const StreamUnion = provider_dispatch.StreamUnion;

fn clampI64(v: u64) i64 {
    return @intCast(@min(v, @as(u64, std.math.maxInt(i64))));
}

fn retryAfterToMs(ra_s: f64) u64 {
    if (std.math.isNan(ra_s) or ra_s <= 0.0) return 0;
    if (!std.math.isFinite(ra_s)) return MAX_RETRY_AFTER_MS;
    const ms_f = @round(ra_s * 1000.0);
    const max_f: f64 = @floatFromInt(MAX_RETRY_AFTER_MS);
    if (!std.math.isFinite(ms_f) or ms_f >= max_f) return MAX_RETRY_AFTER_MS;
    if (ms_f <= 0.0) return 0;
    return @intFromFloat(ms_f);
}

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
    is_builtin_bash: bool = false,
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

const CompactionState = struct {
    active: bool = false,
    force: bool = false,
    stage1_masked: bool = false,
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
        self.stage1_masked = false;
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

const CachedToolsStats = struct {
    arena: std.heap.ArenaAllocator,
    provider: pmod.ProviderKind,
    model: []const u8,
    user_name: []const u8,
    shell_mode: prompt_mod.ShellMode,
    bash_timeout_s: u32,
    has_custom_tools: bool,
    tools_ptr: ?[*]const prompt_mod.ToolSpec,
    tools_len: usize,
    tools_generation: u64,
    prompt_generation: u64,
    rendered_prompt_ptr: [*]const u8,
    rendered_prompt_len: usize,
    tools_spec: Value,
    provider_tools_json: []const u8,
    request_sha: [64]u8,
    prompt_tools_tokens: u64,

    fn matches(self: *const CachedToolsStats, sess: *const Session) bool {
        if (sess.cfg.tools) |specs| {
            if (!self.has_custom_tools or
                self.tools_ptr != specs.ptr or
                self.tools_len != specs.len or
                self.tools_generation != sess.tools_generation)
            {
                return false;
            }
        } else {
            if (self.has_custom_tools) return false;
        }
        return self.provider == sess.cfg.provider and
            self.shell_mode == sess.cfg.shell_mode and
            self.bash_timeout_s == sess.cfg.bash_timeout_s and
            self.prompt_generation == sess.prompt_generation and
            self.rendered_prompt_ptr == sess.rendered_prompt.ptr and
            self.rendered_prompt_len == sess.rendered_prompt.len and
            std.mem.eql(u8, self.model, sess.cfg.model) and
            std.mem.eql(u8, self.user_name, sess.cfg.user_name);
    }

    fn deinit(self: *CachedToolsStats) void {
        self.arena.deinit();
    }
};

const CachedModelSpec = struct {
    model: []u8,
    api_base: []u8,
    spec: meter.ModelSpec,

    fn deinit(self: *CachedModelSpec, gpa: Allocator) void {
        gpa.free(self.model);
        gpa.free(self.api_base);
    }
};

/// 100% Sans-IO handz core coding-agent state machine.
pub const Session = struct {
    pub const StreamDeltaKind = enum { text, thinking };
    pub const StreamDeltaCallback = struct {
        ctx: *anyopaque,
        on_delta: *const fn (ctx: *anyopaque, kind: StreamDeltaKind, text: []const u8) void,
    };

    gpa: Allocator,
    cfg: SessionConfig,
    rendered_prompt: []u8,
    prompt_generation: u64 = 0,
    tools_generation: u64 = 0,
    tools_stats_cache: ?CachedToolsStats = null,
    tools_stats_rebuilds: u64 = 0,
    cached_model_spec: ?CachedModelSpec = null,
    stream_delta_cb: ?StreamDeltaCallback = null,
    transcript: transcript_mod.Transcript,
    trace: calltrace_mod.TraceEncoder,
    meta: meter.Meta = .{},
    status: SessionStatus = .idle,
    finish_summary: []u8 = &.{},

    phase: Phase = .idle,
    start_turn: u64 = 0,
    cancelled: bool = false,
    empty_replies: u32 = 0,
    overflow_compacted: bool = false,
    overflow_masked: bool = false,
    context_est: ?u64 = null,
    ws_off: bool = false,
    no_stream_options: bool = false,
    progress_reminder: ?prompt_mod.ProgressReminder = null,

    // Rolling Anthropic cache breakpoints (last 3 wire message counts)
    request_ends: [3]usize = .{ 0, 0, 0 },
    request_ends_len: usize = 0,

    compaction_checkpoint: ?compaction_mod.UsageCheckpoint = null,
    pending_checkpoint: ?compaction_mod.UsageCheckpoint = null,
    compaction: CompactionState = .{},
    tool_output_paths: std.StringHashMapUnmanaged([]u8) = .empty,

    notes: std.ArrayList([]u8) = .empty,
    inbox: std.ArrayList(QueuedMessage) = .empty,
    pending_submit_text: ?[]u8 = null,
    pending_submit_images: ?[]u8 = null,

    built_req: ?pmod.BuiltRequest = null,
    ws_create_frame: ?[]u8 = null,
    active_stream: StreamUnion = .none,
    active_billing: RequestBilling = .{},
    active_req_num: ?u64 = null,
    active_req_start_ms: i64 = 0,
    active_response_started: bool = false,
    active_last_transport_ws: bool = false,
    active_summary_buf: std.ArrayList(u8) = .empty,
    pending_summaries: std.ArrayList([]u8) = .empty,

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
    pending_sleep_next_phase: Phase = .prepare_call,

    pending_calls: std.ArrayList(PendingToolCall) = .empty,
    next_call_idx: usize = 0,
    started_call_idx: usize = 0,
    current_turn_reply: []u8 = &.{},
    current_turn_incomplete: bool = false,

    override_model: ?[]u8 = null,
    override_effort: ?[]u8 = null,
    override_speed: ?[]u8 = null,
    override_service_tier: ?[]u8 = null,

    persist_save_transcript: bool = false,
    persist_save_last_good: bool = false,
    persist_save_meta: bool = false,
    pending_events: std.ArrayList(HarnessEvent) = .empty,
    pending_journal: std.ArrayList([]u8) = .empty,

    prng: std.Random.DefaultPrng,

    fn renderConfiguredPrompt(gpa: Allocator, cfg: *const SessionConfig) ![]u8 {
        if (cfg.system_prompt) |sp| {
            return prompt_mod.renderPrompt(
                gpa,
                sp,
                cfg.transcript_path,
                cfg.progress_updates,
            );
        }
        return prompt_mod.renderPromptOpts(gpa, .{
            .template = cfg.prompt_template,
            .transcript_path = cfg.transcript_path,
            .progress_updates = cfg.progress_updates,
            .ephemeral = cfg.ephemeral,
            .tools_mode = cfg.toolsMode(),
        });
    }

    pub fn init(gpa: Allocator, cfg: SessionConfig, now_ms: i64) !Session {
        if (!cfg.provider.isEnabled()) return error.ProviderDisabled;
        if (cfg.tools) |specs| {
            try prompt_mod.validateToolSpecs(specs);
        }
        const rendered = try renderConfiguredPrompt(gpa, &cfg);

        var s = Session{
            .gpa = gpa,
            .cfg = cfg,
            .rendered_prompt = rendered,
            .transcript = transcript_mod.Transcript.init(gpa),
            .trace = calltrace_mod.TraceEncoder.init(gpa),
            .meta = .{ .t0_ms = now_ms },
            .prng = std.Random.DefaultPrng.init(@bitCast(now_ms ^ 0x517cc1b727220a95)),
        };
        errdefer s.deinit();
        if (s.cfg.context_window == null) {
            s.cfg.context_window = (try s.resolveModelSpec()).context_window;
        }
        return s;
    }

    pub fn isSubscriptionPlan(self: *const Session) bool {
        return self.cfg.is_chatgpt_plan or
            self.cfg.is_grok_plan or
            self.cfg.is_codex_plan or
            self.cfg.is_claude_plan or
            std.ascii.eqlIgnoreCase(self.cfg.auth_kind, "chatgpt") or
            std.ascii.eqlIgnoreCase(self.cfg.auth_kind, "grok") or
            std.ascii.eqlIgnoreCase(self.cfg.auth_kind, "codex") or
            std.ascii.eqlIgnoreCase(self.cfg.auth_kind, "claude");
    }

    pub fn markCostHistoryUnknown(self: *Session) void {
        self.meta.cost = .unknown;
    }

    const RequestBilling = struct {
        source: enum { subscription, plugin, local, official, gateway } = .gateway,
        pricing: ?meter.ModelPricing = null,
        tier: meter.BillingTier = .standard,

        fn provablyUnmeteredReason(self: RequestBilling) ?[]const u8 {
            return switch (self.source) {
                .subscription => "subscription plan is unmetered",
                .plugin => "local EnginePlugin is unmetered",
                .local => "local endpoint is unmetered",
                .official => if (self.pricing == null or self.tier == .unmetered) "no verified pricing for model/tier" else null,
                .gateway => null,
            };
        }
    };

    fn requestedBillingTier(self: *const Session, extra: ?Value) meter.BillingTier {
        const cfg = &self.cfg;
        if (extra) |v| {
            if (v.object.contains("service_tier")) {
                const tier = json_util.getString(v, "service_tier") orelse return .unmetered;
                if (cfg.provider != .anthropic) return meter.classifyOpenAiTier(tier) orelse .unmetered;
                if (!std.ascii.eqlIgnoreCase(tier, "standard")) return .unmetered;
            }
            if (v.object.contains("speed")) {
                const speed = json_util.getString(v, "speed") orelse return .unmetered;
                return (if (cfg.provider == .anthropic) meter.classifyAnthropicSpeed(speed) else meter.classifyOpenAiTier(speed)) orelse .unmetered;
            }
        }
        return switch (cfg.provider) {
            .openai_responses => if (comptime build_options.enable_responses) blk: {
                const is_xai = cfg.is_grok_plan or responses.isXaiEndpoint(cfg.effectiveApiBase());
                const tier = responses.resolveEffectiveServiceTier(cfg.service_tier, cfg.speed, is_xai);
                break :blk meter.classifyOpenAiTier(tier) orelse .standard;
            } else unreachable,
            .anthropic => meter.classifyAnthropicSpeed(cfg.speed) orelse .standard,
            .openai_chat => .standard,
        };
    }

    fn requestBilling(self: *Session, extra: ?Value) !RequestBilling {
        if (self.isSubscriptionPlan()) return .{ .source = .subscription };
        if (self.cfg.is_engine_plugin) return .{ .source = .plugin };
        const base = self.cfg.effectiveApiBase();
        if (errors.isLocalApiBase(base)) return .{ .source = .local };
        if (!meter.isOfficialCloudApiHost(base)) return .{};
        const pricing = blk: {
            if (extra) |v| {
                if (v.object.get("model")) |model| {
                    break :blk if (model == .string) meter.lookupPricingForHost(base, model.string) else null;
                }
            }
            break :blk (try self.resolveModelSpec()).pricing;
        };
        return .{ .source = .official, .pricing = pricing, .tier = self.requestedBillingTier(extra) };
    }

    fn accountUsage(self: *Session, usage: meter.Usage, latency_s: f64) ?f64 {
        const billing = self.active_billing;
        const allow_reported = switch (billing.source) {
            .subscription => false,
            .plugin, .local => (usage.reported_cost_usd orelse 0) > 0,
            .official, .gateway => true,
        };
        return self.meta.accountWithDefaultPricing(
            usage,
            billing.pricing,
            self.cfg.pricing_override,
            allow_reported,
            usage.billing_tier orelse billing.tier,
            latency_s,
        );
    }

    fn activeMaxCostUsd(self: *const Session) ?f64 {
        const mc = self.cfg.max_cost_usd orelse return null;
        if (!std.math.isFinite(mc) or mc <= 0.0) return null;
        return mc;
    }

    fn failUnmetered(self: *Session, reason: []const u8, now_ms: i64) !void {
        const msg = try std.fmt.allocPrint(self.gpa, "--max-cost cannot be enforced: {s}; configure \"pricing\" in config.json or omit --max-cost", .{reason});
        defer self.gpa.free(msg);
        try self.finishWith(.@"error", msg, now_ms);
    }

    fn checkMaxCostBeforeCall(self: *Session, now_ms: i64, billing: RequestBilling) !bool {
        const mc = self.activeMaxCostUsd() orelse return false;
        if (self.meta.cost == .unknown) {
            try self.failUnmetered("historical spend is unknown", now_ms);
            return true;
        }
        if ((self.meta.knownCost() orelse 0) >= mc) {
            var cost_buf: [48]u8 = undefined;
            const msg = try std.fmt.allocPrint(self.gpa, "max_cost_usd={s} reached", .{json_util.formatCompactFloat(&cost_buf, mc)});
            defer self.gpa.free(msg);
            try self.finishWith(.stopped_max_cost, msg, now_ms);
            return true;
        }
        if (self.cfg.pricing_override == null) {
            if (billing.provablyUnmeteredReason()) |reason| {
                try self.failUnmetered(reason, now_ms);
                return true;
            }
        }
        return false;
    }

    pub fn deinit(self: *Session) void {
        self.invalidateToolsStatsCache();
        if (self.cached_model_spec) |*c| c.deinit(self.gpa);
        self.gpa.free(self.rendered_prompt);
        self.transcript.deinit();
        self.trace.deinit();
        if (self.finish_summary.len > 0) self.gpa.free(self.finish_summary);
        self.compaction.deinit(self.gpa);
        {
            var it = self.tool_output_paths.iterator();
            while (it.next()) |entry| {
                self.gpa.free(entry.key_ptr.*);
                self.gpa.free(entry.value_ptr.*);
            }
            self.tool_output_paths.deinit(self.gpa);
        }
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

    /// Transfers ownership of all queued `HarnessEvent`s to the caller (allocated with `self.gpa`).
    /// Caller must call `ev.deinit(self.gpa)` on each element and free the returned slice when non-empty.
    pub fn drainEvents(self: *Session) Allocator.Error![]HarnessEvent {
        if (self.pending_events.items.len == 0) return &.{};
        return self.pending_events.toOwnedSlice(self.gpa);
    }

    pub fn clearJournal(self: *Session) void {
        for (self.pending_journal.items) |l| self.gpa.free(l);
        self.pending_journal.clearRetainingCapacity();
    }

    /// Transfers ownership of all queued NDJSON journal lines to the caller (allocated with `self.gpa`).
    /// Each line ends with `'\n'`. Caller must free each line and the returned slice when non-empty.
    pub fn drainJournalLines(self: *Session) Allocator.Error![][]u8 {
        if (self.pending_journal.items.len == 0) return &.{};
        return self.pending_journal.toOwnedSlice(self.gpa);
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
        if (comptime build_options.enable_responses) {
            if (self.active_stream == .ws) {
                // A successful chain transfers usage to WsCompleted. An abandoned chain
                // still owns every completed response, including the one awaiting a steer.
                const chain = &self.active_stream.ws;
                for (chain.earlier_usages.items) |u| _ = self.accountUsage(u, 0);
                if (chain.has_last) _ = self.accountUsage(chain.last_usage, 0);
            }
        }
        self.active_stream.deinit();
        self.active_req_num = null;
        self.active_response_started = false;
        self.active_last_transport_ws = false;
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
        const next = try renderConfiguredPrompt(self.gpa, &self.cfg);
        self.gpa.free(self.rendered_prompt);
        self.rendered_prompt = next;
        self.prompt_generation +%= 1;
        self.transcript.wire_cache.clear();
        self.invalidateToolsStatsCache();
    }

    pub fn invalidateToolsCache(self: *Session) void {
        self.tools_generation +%= 1;
        self.invalidateToolsStatsCache();
    }

    /// Associates a tool `call_id` with its persisted full output path for Stage-1 observation masking.
    /// Replaces any existing entry cleanly without leaking.
    pub fn registerToolOutputPath(self: *Session, call_id: []const u8, output_path: []const u8) !void {
        if (call_id.len == 0 or output_path.len == 0) return;
        const val_copy = try self.gpa.dupe(u8, output_path);
        errdefer self.gpa.free(val_copy);
        if (self.tool_output_paths.getEntry(call_id)) |entry| {
            self.gpa.free(entry.value_ptr.*);
            entry.value_ptr.* = val_copy;
            return;
        }
        const key_copy = try self.gpa.dupe(u8, call_id);
        errdefer self.gpa.free(key_copy);
        try self.tool_output_paths.put(self.gpa, key_copy, val_copy);
    }

    fn lookupToolOutputPath(ctx: *const anyopaque, call_id: []const u8) ?[]const u8 {
        const self: *const Session = @ptrCast(@alignCast(ctx));
        if (self.cfg.ephemeral) return null;
        return self.tool_output_paths.get(call_id);
    }

    fn outputPathLookup(self: *const Session) pmod.OutputPathLookup {
        return .{
            .ctx = @ptrCast(self),
            .get = lookupToolOutputPath,
        };
    }

    /// Submit a user prompt (or initial task) to run until completion / stop condition.
    pub fn submit(self: *Session, text: []const u8, images_json: ?[]const u8, now_ms: i64) !void {
        const next_text = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(next_text);
        const next_images: ?[]u8 = if (images_json) |im| try self.gpa.dupe(u8, im) else null;
        errdefer if (next_images) |im| self.gpa.free(im);

        self.clearActiveRequest();
        self.clearPendingCalls();
        self.compaction.reset(self.gpa);
        self.cancelled = false;
        self.status = .running;
        self.start_turn = self.meta.turn;
        self.empty_replies = 0;
        self.overflow_compacted = false;
        self.overflow_masked = false;
        self.pending_sleep_next_phase = .prepare_call;
        self.progress_reminder = if (self.cfg.progress_updates) prompt_mod.ProgressReminder.init(now_ms) else null;
        if (self.finish_summary.len > 0) {
            self.gpa.free(self.finish_summary);
            self.finish_summary = &.{};
        }
        if (self.pending_submit_text) |old| self.gpa.free(old);
        self.pending_submit_text = next_text;
        if (self.pending_submit_images) |old| self.gpa.free(old);
        self.pending_submit_images = next_images;
        self.phase = .submit_check_edit;
    }

    /// Resume a headless session whose `transcript.json` already contains items (no new user message).
    pub fn startHeadlessResume(self: *Session, now_ms: i64) !void {
        self.clearActiveRequest();
        self.clearPendingCalls();
        self.compaction.reset(self.gpa);
        self.cancelled = false;
        self.status = .running;
        self.start_turn = self.meta.turn;
        self.empty_replies = 0;
        self.overflow_compacted = false;
        self.overflow_masked = false;
        self.pending_sleep_next_phase = .prepare_call;
        self.progress_reminder = if (self.cfg.progress_updates) prompt_mod.ProgressReminder.init(now_ms) else null;
        _ = try self.repairToolPairs(now_ms);
        self.phase = .turn_start;
    }

    /// Queue a message into the session inbox to be drained right after all tool calls finish
    /// and right before the next model request (without attempting live WS mid-turn steering).
    pub fn queueMessage(self: *Session, text: []const u8, images_json: ?[]const u8) !void {
        const text_copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(text_copy);
        const images_copy: []u8 = if (images_json) |im| try self.gpa.dupe(u8, im) else &.{};
        errdefer if (images_copy.len > 0) self.gpa.free(images_copy);
        try self.inbox.append(self.gpa, .{
            .text = text_copy,
            .images_json = images_copy,
        });
    }

    /// Queue an immutable local image blob (e.g. from `hz attach <path>`) via `queueMessage`,
    /// guaranteeing valid `tool_call`/`tool_result` adjacency even with parallel bash tool calls.
    pub fn queueAttachedImage(self: *Session, blob_path: []const u8, orig_path: []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const aa = scratch.allocator();

        var img_obj: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &img_obj, "type", "image");
        try json_util.putString(aa, &img_obj, "path", blob_path);
        try json_util.putBool(aa, &img_obj, "immutable", true);

        var arr = json_util.Array.init(aa);
        try arr.append(.{ .object = img_obj });

        const images_json = try json_util.stringify(aa, Value{ .array = arr });
        const label = try std.fmt.allocPrint(aa, "[attached image: {s}]", .{orig_path});
        try self.queueMessage(label, images_json);
    }

    /// Queue a message while the model is working. If a live WS call is active and no image
    /// message is waiting ahead of it, returns a `response.steer` JSON frame for immediate send!
    pub fn queueSteer(self: *Session, text: []const u8, images_json: ?[]const u8) !?[]u8 {
        try self.queueMessage(text, images_json);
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

    /// Roll back the most recently queued pending WebSocket steer when writing its frame failed.
    pub fn cancelLastPendingSteer(self: *Session) void {
        if (comptime build_options.enable_responses) {
            if (self.cfg.provider == .openai_responses and self.active_stream == .ws) {
                self.active_stream.ws.cancelLastPendingSteer();
            }
        }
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

    /// Close any tool calls left without a result after user interruption.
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
            try self.providerAppendToolResult(cid, "[interrupted by the user before this finished]", true);
        }
        try self.notes.append(self.gpa, try self.gpa.dupe(u8, "[harness] the user interrupted your previous turn."));
        try self.appendJournal(now_ms, "interrupt", "{}");
        self.status = .interrupted;
        self.cancelled = false;
        try self.setFinishSummary("interrupted by the user");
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

    /// Restores state if a caller/ABI fails to serialize or deliver an `Action` returned by `step()`
    /// (for example on OOM while encoding the action JSON), so retrying `step()` emits the same action.
    pub fn restoreUnemittedAction(self: *Session, act: Action) void {
        switch (act) {
            .persist => |p| {
                self.persist_save_transcript = self.persist_save_transcript or p.save_transcript;
                self.persist_save_last_good = self.persist_save_last_good or p.save_last_good;
                self.persist_save_meta = self.persist_save_meta or p.save_meta;
            },
            .check_transcript_edit => |when| {
                switch (when) {
                    .before_call => if (self.phase == .before_call_check_edit) {
                        self.phase = .turn_start;
                    },
                    .mid_turn => if (self.phase == .mid_turn_check_edit) {
                        self.phase = .executing_tools;
                    },
                    .between_turns => {},
                }
            },
            else => {},
        }
    }

    fn drainPersistAction(self: *Session) ?Action {
        if (!self.persist_save_transcript and !self.persist_save_meta) return null;
        std.debug.assert(!self.persist_save_last_good or self.persist_save_transcript);
        std.debug.assert(!self.persist_save_transcript or self.persist_save_meta);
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
        if (self.activeMaxCostUsd() != null) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const extra = try self.cfg.requestExtra(arena.allocator());
            if (try self.checkMaxCostBeforeCall(now_ms, try self.requestBilling(extra))) return null;
        }
        self.phase = .before_call_check_edit;
        return .{ .check_transcript_edit = .before_call };
    }

    fn stepBeforeCall(self: *Session, now_ms: i64) !void {
        try self.flushNotes();
        if (try self.drainInbox(now_ms)) {
            self.schedulePersist(.before_call_check_edit, true, true, true);
            return;
        }
        self.meta.turn +|= 1;

        if (self.compaction.active) {
            self.compaction.original_items_count = self.transcript.items.items.len;
            self.compaction.original_sha = self.transcript.saved_sha;
            self.compaction.need_before_call_finish = true;
            self.resetRetryCounters();
            self.phase = .prepare_call;
            return;
        }

        var masked_this_turn = false;
        if (self.cfg.compaction.isEnabled() and !self.overflow_compacted) {
            switch (try self.maybeCompactOrMask(false, false, "threshold", now_ms)) {
                .none => {},
                .masked_ready => {
                    masked_this_turn = true;
                },
                .started_summary => {
                    self.compaction.need_before_call_finish = true;
                    self.resetRetryCounters();
                    self.phase = .prepare_call;
                    return;
                },
            }
        }

        try self.finishBeforeCallSetup(now_ms);
        if (masked_this_turn and self.phase == .prepare_call) {
            self.schedulePersist(.prepare_call, true, false, true);
        }
    }

    fn finishBeforeCallSetup(self: *Session, now_ms: i64) !void {
        if (self.progress_reminder) |*rem| {
            if (rem.note(now_ms)) |note_txt| {
                try self.providerAddNote(note_txt);
                const jdata = try std.fmt.allocPrint(self.gpa, "{{\"count\":{d}}}", .{rem.sent});
                defer self.gpa.free(jdata);
                try self.appendJournal(now_ms, "progress_reminder", jdata);
                self.schedulePersist(.prepare_call, true, !self.transcript.hasPendingEdit(), true);
            }
        }

        try self.emitEvent(.{ .kind = .model_call, .turn = self.meta.turn });
        if (self.cfg.compaction.isEnabled()) {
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
        self.clearActiveRequest();
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const aa = scratch.allocator();
        const extra = try self.cfg.requestExtra(aa);
        self.active_billing = try self.requestBilling(extra);
        if (try self.checkMaxCostBeforeCall(now_ms, self.active_billing)) return null;
        return try self.buildAndStartModelRequest(now_ms, aa, extra);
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

        const js = try json_util.stringifyAny(self.gpa, .{ .tool = call.name, .args = call.arguments });
        defer self.gpa.free(js);
        const jline = try events.formatJournalLine(self.gpa, now_ms, self.meta.turn, "tool_call", js);
        errdefer self.gpa.free(jline);

        const name_dup = try self.gpa.dupe(u8, call.name);
        errdefer self.gpa.free(name_dup);
        const args_dup = try self.gpa.dupe(u8, call.arguments);
        errdefer self.gpa.free(args_dup);
        const cid_dup = try self.gpa.dupe(u8, call.call_id);
        errdefer self.gpa.free(cid_dup);

        try self.pending_journal.ensureUnusedCapacity(self.gpa, 1);
        try self.pending_events.ensureUnusedCapacity(self.gpa, 1);

        self.meta.tool_calls +|= 1;
        self.pending_journal.appendAssumeCapacity(jline);
        self.pending_events.appendAssumeCapacity(.{
            .kind = .tool_start,
            .turn = self.meta.turn,
            .tool_name = name_dup,
            .tool_args_json = args_dup,
            .tool_call_id = cid_dup,
            .tool_index = tool_num,
        });
        self.started_call_idx = idx + 1;
    }

    const ToolLookup = union(enum) {
        unknown,
        builtin_bash,
        custom: *const prompt_mod.ToolSpec,
    };

    fn lookupTool(self: *const Session, name: []const u8) ToolLookup {
        if (self.cfg.tools) |specs| {
            for (specs) |*spec| {
                if (std.mem.eql(u8, spec.name, name)) {
                    return if (spec.is_builtin_bash) .builtin_bash else .{ .custom = spec };
                }
            }
            return .unknown;
        }
        return if (std.mem.eql(u8, name, "bash")) .builtin_bash else .unknown;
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
                try self.commitToolResult(call.call_id, call.name, err_msg, true, false, null);
                continue;
            }

            if (self.lookupTool(call.name) == .unknown) {
                const unk = try std.fmt.allocPrint(self.gpa, "unknown tool {s}", .{call.name});
                defer self.gpa.free(unk);
                try self.commitToolResult(call.call_id, call.name, unk, true, false, null);
                continue;
            }

            return .{ .tool_exec = .{
                .call_id = call.call_id,
                .tool_index = tool_num,
                .tool_count = @intCast(self.pending_calls.items.len),
                .name = call.name,
                .command = call.command,
                .description = call.description,
                .timeout_s = call.timeout_s,
                .args_json = call.arguments,
                .is_builtin_bash = call.is_builtin_bash,
            } };
        }
        self.phase = .mid_turn_check_edit;
        return .{ .check_transcript_edit = .mid_turn };
    }

    fn stepMidTurnAfterEdit(self: *Session, now_ms: i64) !void {
        try self.flushNotes();
        if (self.cfg.status_line) {
            const sline = try self.meta.formatStatusLineWithOpts(self.gpa, .{
                .context_window = self.cfg.context_window,
                .start_turn = self.start_turn,
                .max_turns = self.cfg.max_turns,
                .max_turns_explicit = self.cfg.max_turns_explicit,
                .max_cost_usd = self.cfg.max_cost_usd,
            }, now_ms);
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
        if (!had_calls and !incomplete and self.inbox.items.len == 0) {
            const final_status: SessionStatus = if (self.cfg.interactive) .replied else .done;
            try self.finishWith(final_status, self.current_turn_reply, now_ms);
            return;
        }
        self.phase = .turn_start;
    }

    /// Host feeds the current on-disk `transcript.json` bytes (or `null` if file missing/unreadable)
    /// in response to `.check_transcript_edit`.
    pub fn feedTranscriptDisk(self: *Session, disk_bytes: ?[]const u8, now_ms: i64) !void {
        const when: EditPoint = switch (self.phase) {
            .submit_check_edit => .between_turns,
            .before_call_check_edit => .before_call,
            .mid_turn_check_edit => .mid_turn,
            .compaction_check_concurrent_edit => .before_call,
            else => return,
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
                    self.meta.transcript_edits +|= 1;
                    try self.notes.append(self.gpa, try self.gpa.dupe(u8, ad.note));

                    const t0 = self.context_est orelse self.meta.last_context_tokens;
                    const est = try transcript_mod.estimateTokens(self.gpa, t0, ad.old_items, ad.new_items);
                    self.context_est = est.est;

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
                try json_util.putString(aa.allocator(), &jo, "text", stripLeadingContextBlock(txt));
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
            self.schedulePersist(.turn_start, true, true, true);
            self.phase = .turn_start;
        } else if (self.phase == .compaction_check_concurrent_edit) {
            try self.finalizeCompaction(now_ms);
        }
    }

    /// Fast path when the host confirmed `transcript.json` has not changed on disk (e.g. via stat signature).
    pub fn feedTranscriptUnchanged(self: *Session, now_ms: i64) !void {
        try self.feedTranscriptDisk(null, now_ms);
    }

    fn replaceOwnedOptionalStr(self: *Session, slot: *?[]u8, cfg_field: *?[]const u8, val: ?[]const u8) Allocator.Error!void {
        const s = val orelse return;
        if (s.len > 0) {
            const dup = try self.gpa.dupe(u8, s);
            if (slot.*) |old| self.gpa.free(old);
            slot.* = dup;
            cfg_field.* = dup;
        } else {
            if (slot.*) |old| self.gpa.free(old);
            slot.* = null;
            cfg_field.* = null;
        }
    }

    /// Applies owned per-turn overrides to `SessionConfig` (freed on overwrite and in `Session.deinit`).
    /// When `model` changes on the same provider, resets overflow compaction/masking flags and
    /// proactively strips incompatible reasoning items to avoid a wasted HTTP 400 round-trip.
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
                    self.cfg.context_window = (try self.resolveModelSpec()).context_window;
                }
                if (model_changed) {
                    self.overflow_compacted = false;
                    self.overflow_masked = false;
                    _ = try self.providerStripReasoning();
                }
            }
        }
        try self.replaceOwnedOptionalStr(&self.override_effort, &self.cfg.reasoning_effort, effort);
        try self.replaceOwnedOptionalStr(&self.override_speed, &self.cfg.speed, speed);
        try self.replaceOwnedOptionalStr(&self.override_service_tier, &self.cfg.service_tier, service_tier);
    }

    /// Appends an owned harness note to be flushed into the transcript before the next model call.
    pub fn injectHarnessNote(self: *Session, text: []const u8) !void {
        if (text.len == 0) return;
        try self.notes.append(self.gpa, try self.gpa.dupe(u8, text));
    }

    /// Proactively initiates Stage-2 context compaction even if below automatic token thresholds (e.g. hook-triggered).
    /// Returns `true` if compaction was started, `false` if already active or history is too small to compact.
    pub fn triggerProactiveCompaction(self: *Session, now_ms: i64) !bool {
        if (self.compaction.active) return false;
        try self.flushNotes();
        const opts = self.cfg.compaction;
        const spec = try self.resolveModelSpec();
        const stats = try self.computePromptAndToolsStats();
        const before = try compaction_mod.contextTokensFast(
            &self.transcript,
            self.compaction_checkpoint,
            stats.sha,
            stats.tokens,
        );
        const trigger = meter.effectiveCompactionThresholdForSpec(
            spec,
            self.cfg.context_window,
            opts.threshold_tokens,
            opts.reserve_tokens,
            self.cfg.pricing_override,
        );
        const eff_keep = meter.effectiveKeepRecent(opts.keep_recent_tokens, trigger);
        const started = try self.beginSummaryCompaction(false, "proactive", before, eff_keep, false, now_ms);
        if (started and self.phase == .awaiting_http) {
            self.clearActiveRequest();
            self.resetRetryCounters();
            self.phase = .prepare_call;
        }
        return started;
    }

    /// Installs or clears a zero-allocation borrowed-slice callback for streamed text and thinking deltas.
    /// When set, `emitStreamDelta` and SSE/WS delta events invoke `cb.on_delta` directly instead of
    /// heap-duplicating and appending `.stream_text_delta` / `.stream_reasoning_delta` to `pending_events`.
    pub fn setStreamDeltaCallback(self: *Session, cb: ?StreamDeltaCallback) void {
        self.stream_delta_cb = cb;
    }

    /// Emits a text or reasoning stream delta event (e.g. for EnginePlugin token callbacks).
    /// When `stream_delta_cb` is attached, forwards a borrowed slice directly with zero heap allocations.
    pub fn emitStreamDelta(self: *Session, text: []const u8, is_reasoning: bool) !void {
        if (text.len == 0) return;
        if (self.stream_delta_cb) |cb| {
            cb.on_delta(cb.ctx, if (is_reasoning) .thinking else .text, text);
            return;
        }
        try self.emitEvent(.{
            .kind = if (is_reasoning) .stream_reasoning_delta else .stream_text_delta,
            .turn = self.meta.turn,
            .text = try self.gpa.dupe(u8, text),
        });
    }

    fn peekExecutableCount(self: *const Session, max_n: usize, bash_only: bool) usize {
        if (self.phase != .executing_tools or max_n == 0) return 0;
        var count: usize = 0;
        var idx = self.next_call_idx;
        while (idx < self.pending_calls.items.len and count < max_n) : (idx += 1) {
            const call = &self.pending_calls.items[idx];
            if (call.immediate_error != null) break;
            if (bash_only) {
                if (!call.is_builtin_bash) break;
            } else if (self.lookupTool(call.name) == .unknown) break;
            count += 1;
        }
        return count;
    }

    fn beginParallelBatch(self: *Session, count: usize, bash_only: bool, now_ms: i64) ![]const PendingToolCall {
        if (self.phase != .executing_tools) return &.{};
        const avail = self.peekExecutableCount(count, bash_only);
        if (avail == 0) return &.{};
        const start = self.next_call_idx;
        const end = start + avail;
        for (start..end) |idx| {
            try self.markToolCallStarted(idx, now_ms);
        }
        return self.pending_calls.items[start..end];
    }

    /// Counts consecutive valid executable tool calls starting at `next_call_idx`, capped at `max_n`.
    pub fn peekExecutableToolCount(self: *const Session, max_n: usize) usize {
        return self.peekExecutableCount(max_n, false);
    }

    /// Marks up to `count` consecutive valid executable tool calls starting at `next_call_idx` as started
    /// (emitting `tool_call` journal entries, `tool_start` events, and incrementing `meta.tool_calls`
    /// without duplicating any call already started by `step()`). Returns the batch slice for concurrent
    /// execution; callers must feed results in order via `feedToolOutput` / `feedToolResult` / `feedToolRawResult`.
    pub fn beginParallelToolBatch(self: *Session, count: usize, now_ms: i64) ![]const PendingToolCall {
        return self.beginParallelBatch(count, false, now_ms);
    }

    /// Counts consecutive valid built-in `bash` tool calls starting at `next_call_idx`, capped at `max_n`.
    pub fn peekExecutableBashCount(self: *const Session, max_n: usize) usize {
        return self.peekExecutableCount(max_n, true);
    }

    /// Marks up to `count` consecutive valid built-in `bash` calls starting at `next_call_idx` as started
    /// (emitting `tool_call` journal entries, `tool_start` events, and incrementing `meta.tool_calls`
    /// without duplicating any call already started by `step()`). Returns the batch slice for concurrent
    /// execution; callers must feed results in order via `feedToolResult` / `feedToolRawResult`.
    pub fn beginParallelBashBatch(self: *Session, count: usize, now_ms: i64) ![]const PendingToolCall {
        return self.beginParallelBatch(count, true, now_ms);
    }

    /// Decides whether the current Responses request should use WebSocket transport.
    pub fn shouldUseWebsocket(self: *const Session, req_ctx: pmod.RequestContext) bool {
        if (comptime !build_options.enable_responses) return false;
        if (self.cfg.ws_mode == .off or
            self.ws_off or
            self.cfg.provider != .openai_responses or
            !self.cfg.stream or
            self.compaction.active or
            req_ctx.is_grok_plan or
            req_ctx.is_codex_plan or
            responses.isXaiEndpoint(req_ctx.api_base) or
            responses.isCodexEndpoint(req_ctx.api_base))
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
        if (self.phase == .awaiting_auth_refresh) {
            self.phase = .prepare_call;
        }
    }

    pub fn feedAuthError(self: *Session, message: []const u8, need_login: bool, now_ms: i64) !void {
        if (self.phase != .awaiting_auth_refresh) return;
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
        try self.scheduleSleep(wait_ms, reason, .stream, self.stream_retries, limit, null, err_msg, .awaiting_auth_refresh);
        self.stream_retries += 1;
    }

    pub fn feedSleepDone(self: *Session) void {
        if (self.phase != .awaiting_sleep) return;
        self.retry_waited_s += @as(f64, @floatFromInt(self.pending_sleep_ms)) / 1000.0;
        const next = self.pending_sleep_next_phase;
        self.pending_sleep_next_phase = .prepare_call;
        self.phase = next;
    }

    /// Feed HTTP status + headers + full body (non-streaming JSON reply or HTTP error >= 400).
    pub fn feedHttpResponse(
        self: *Session,
        status: u16,
        retry_after_header: ?[]const u8,
        body: []const u8,
        now_ms: i64,
    ) !void {
        if (self.phase != .awaiting_http) return;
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

        var fail_info: ?pmod.StreamFailureInfo = null;
        defer if (fail_info) |*fi| fi.deinit(self.gpa);

        const parsed_res = provider_dispatch.parseNonStreamJson(self.cfg.provider, self.gpa, body, &fail_info);
        if (parsed_res) |resp_val| {
            var resp = resp_val;
            defer resp.deinit();
            try self.handleModelResponse(&resp, &.{}, latency_s, now_ms);
        } else |err| switch (err) {
            error.ProviderDisabled => return error.ProviderDisabled,
            else => |se| try self.handleStreamParseError(se, fail_info, retry_after_header, latency_s, now_ms),
        }
    }

    pub fn feedSseChunk(self: *Session, chunk: []const u8, now_ms: i64) !void {
        if (self.phase != .awaiting_http) return;
        self.active_response_started = true;
        const cb = pmod.StreamCallback{
            .ctx = @ptrCast(self),
            .func = onStreamEventTrampoline,
        };
        self.active_stream.feedChunk(chunk, cb) catch |err| {
            const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
            const fi = self.active_stream.takeFailureInfo();
            defer if (fi) |*f| @constCast(f).deinit(self.gpa);
            const se: pmod.StreamError = switch (err) {
                error.StreamFailure => error.StreamFailure,
                error.StreamInterrupted => error.StreamInterrupted,
                error.InvalidJson => error.InvalidJson,
                error.OutOfMemory => error.OutOfMemory,
                else => error.StreamInterrupted,
            };
            try self.handleStreamParseError(se, fi, null, latency_s, now_ms);
        };
    }

    /// Signal EOF on an active SSE HTTP 200 response stream.
    pub fn feedSseEof(self: *Session, retry_after_header: ?[]const u8, now_ms: i64) !void {
        if (self.phase != .awaiting_http) return;
        const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
        const cb = pmod.StreamCallback{
            .ctx = @ptrCast(self),
            .func = onStreamEventTrampoline,
        };
        const fin_res = self.active_stream.finish(cb);
        if (fin_res) |maybe_resp| {
            if (maybe_resp) |resp_val| {
                var resp = resp_val;
                defer resp.deinit();
                try self.handleModelResponse(&resp, &.{}, latency_s, now_ms);
            }
        } else |err| {
            const fi = self.active_stream.takeFailureInfo();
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
    /// Malformed server JSON routes through `handleStreamParseError` (matching `feedSseChunk`) instead of
    /// propagating a fatal error.
    pub fn feedWsTextFrame(self: *Session, raw_json: []const u8, now_ms: i64) !?[][]u8 {
        if (comptime !build_options.enable_responses) return null;
        if (self.phase != .awaiting_http or self.active_stream != .ws) return null;
        self.active_response_started = true;
        const cb = pmod.StreamCallback{
            .ctx = @ptrCast(self),
            .func = onStreamEventTrampoline,
        };
        var ws_step = self.active_stream.ws.feedServerJson(raw_json, cb) catch |err| {
            const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
            const se: pmod.StreamError = switch (err) {
                error.StreamFailure => error.StreamFailure,
                error.StreamInterrupted => error.StreamInterrupted,
                error.InvalidJson => error.InvalidJson,
                error.OutOfMemory => return error.OutOfMemory,
                else => error.StreamInterrupted,
            };
            try self.handleStreamParseError(se, null, null, latency_s, now_ms);
            return null;
        };
        switch (ws_step) {
            .keep_going => return null,
            .send_frames => |frames| return frames,
            .completed => |*comp| {
                defer comp.response.deinit();
                const latency_s = @as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.active_req_start_ms))) / 1000.0;
                self.active_stream.deinit();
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
        if (self.phase != .awaiting_http) return;
        if (status == 401 or status == 429 or status >= 500 or errors.isPolicyRejection(null, body)) {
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
        if (self.phase != .awaiting_http) return;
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
        return self.feedToolResultWithCwd(
            call_id,
            output_text,
            exit_code,
            timed_out,
            duration_s,
            full_output_path,
            null,
            now_ms,
        );
    }

    const PreparedToolResult = struct {
        call: *const PendingToolCall,
        effective_full_path: ?[]const u8,
        shown: []u8,
    };

    fn prepareToolResult(self: *Session, call_id: []const u8, output_text: []const u8, full_output_path: ?[]const u8) !?PreparedToolResult {
        if (self.phase != .executing_tools or self.next_call_idx >= self.pending_calls.items.len) return null;
        const call = &self.pending_calls.items[self.next_call_idx];
        if (!std.mem.eql(u8, call_id, call.call_id)) return error.ToolCallIdMismatch;
        const eff_path: ?[]const u8 = if (!self.cfg.ephemeral and full_output_path != null and full_output_path.?.len > 0) full_output_path.? else null;
        if (eff_path) |p| try self.registerToolOutputPath(call_id, p);
        const shown = try output_mod.sanitizeAndTruncate(self.gpa, output_text, self.cfg.tool_output_max_chars, eff_path, self.cfg.raw_output);
        return .{ .call = call, .effective_full_path = eff_path, .shown = shown };
    }

    /// Feed execution result for the active `.tool_exec` action, with optional updated working directory
    /// (for persistent shell sessions) and full output hygiene (binary guard, ANSI/CR cleaning, 25/75 truncation).
    pub fn feedToolResultWithCwd(
        self: *Session,
        call_id: []const u8,
        output_text: []const u8,
        exit_code: i32,
        timed_out: bool,
        duration_s: f64,
        full_output_path: ?[]const u8,
        cwd_changed: ?[]const u8,
        now_ms: i64,
    ) !void {
        const prep = (try self.prepareToolResult(call_id, output_text, full_output_path)) orelse return;
        defer self.gpa.free(prep.shown);
        const call = prep.call;
        const trimmed_shown = std.mem.trimEnd(u8, prep.shown, "\n");
        const has_body = std.mem.trim(u8, prep.shown, " \t\r\n").len > 0;

        var dur_buf: [32]u8 = undefined;
        const dur_s = json_util.formatFixed(&dur_buf, duration_s, 1);
        const cwd_opt: ?[]const u8 = if (cwd_changed) |c| (if (c.len > 0) c else null) else null;

        const tail = if (timed_out)
            if (cwd_opt) |cwd|
                try std.fmt.allocPrint(self.gpa, "[killed after {d}s timeout, cwd={s}]", .{ call.timeout_s, cwd })
            else
                try std.fmt.allocPrint(self.gpa, "[killed after {d}s timeout]", .{call.timeout_s})
        else if (cwd_opt) |cwd|
            try std.fmt.allocPrint(self.gpa, "[exit {d}, {s}s, cwd={s}]", .{ exit_code, dur_s, cwd })
        else
            try std.fmt.allocPrint(self.gpa, "[exit {d}, {s}s]", .{ exit_code, dur_s });
        defer self.gpa.free(tail);

        const formatted = if (has_body)
            try std.fmt.allocPrint(self.gpa, "{s}\n{s}", .{ trimmed_shown, tail })
        else
            try self.gpa.dupe(u8, tail);
        defer self.gpa.free(formatted);

        const js = try json_util.stringifyAny(self.gpa, .{
            .tool = call.name,
            .call_id = call_id,
            .exit_code = exit_code,
            .killed = timed_out,
            .duration_s = meter.round1(duration_s),
            .chars = clampI64(@intCast(output_text.len)),
            .output = prep.effective_full_path,
        });
        defer self.gpa.free(js);
        const jline = try events.formatJournalLine(self.gpa, now_ms, self.meta.turn, "tool_result", js);
        try self.commitToolResult(call_id, call.name, formatted, false, call.is_builtin_bash, jline);
    }

    /// Feed execution output for a generic or custom `.tool_exec` call.
    /// Runs `output.zig` hygiene/truncation (binary guard, ANSI/CR clean unless `raw_output`,
    /// 25/75 truncation), omits shell exit-code trailers, records exact `tool: <name>` in
    /// `journal.jsonl`, increments `meta.bash_calls` only for built-in bash, and forwards
    /// `is_error` to providers that support it (e.g. Anthropic `tool_result.is_error`).
    pub fn feedToolOutput(
        self: *Session,
        call_id: []const u8,
        output_text: []const u8,
        is_error: bool,
        full_output_path: ?[]const u8,
        now_ms: i64,
    ) !void {
        const prep = (try self.prepareToolResult(call_id, output_text, full_output_path)) orelse return;
        defer self.gpa.free(prep.shown);
        const call = prep.call;

        const js = try json_util.stringifyAny(self.gpa, .{
            .tool = call.name,
            .call_id = call_id,
            .is_error = is_error,
            .chars = clampI64(@intCast(output_text.len)),
            .output = prep.effective_full_path,
        });
        defer self.gpa.free(js);
        const jline = try events.formatJournalLine(self.gpa, now_ms, self.meta.turn, "tool_result", js);
        try self.commitToolResult(call_id, call.name, prep.shown, is_error, call.is_builtin_bash, jline);
    }

    /// Feed an explicit hook-blocked or tool-exception text result for the active `.tool_exec`.
    pub fn feedToolRawResult(self: *Session, call_id: []const u8, result_text: []const u8) !void {
        if (self.phase != .executing_tools or self.next_call_idx >= self.pending_calls.items.len) return;
        const call = &self.pending_calls.items[self.next_call_idx];
        if (!std.mem.eql(u8, call_id, call.call_id)) return error.ToolCallIdMismatch;
        try self.commitToolResult(call_id, call.name, result_text, false, false, null);
    }

    fn onStreamEventTrampoline(ctx_ptr: *anyopaque, ev: pmod.StreamEvent) anyerror!void {
        const self: *Session = @ptrCast(@alignCast(ctx_ptr));
        if (self.compaction.active) return;

        if (std.mem.eql(u8, ev.kind, "response.output_text.delta")) {
            if (ev.delta) |d| {
                if (self.stream_delta_cb) |cb| {
                    if (d.len > 0) cb.on_delta(cb.ctx, .text, d);
                } else {
                    try self.emitEvent(.{
                        .kind = .stream_text_delta,
                        .turn = self.meta.turn,
                        .text = try self.gpa.dupe(u8, d),
                    });
                }
            }
        } else if (std.mem.eql(u8, ev.kind, "response.reasoning_summary_part.added")) {
            try self.emitEvent(.{ .kind = .stream_reasoning_added, .turn = self.meta.turn });
        } else if (std.mem.eql(u8, ev.kind, "response.reasoning_summary_text.delta") or
            std.mem.eql(u8, ev.kind, "response.reasoning_text.delta"))
        {
            if (ev.delta) |d| {
                try self.active_summary_buf.appendSlice(self.gpa, d);
                if (self.stream_delta_cb) |cb| {
                    if (d.len > 0) cb.on_delta(cb.ctx, .thinking, d);
                } else {
                    try self.emitEvent(.{
                        .kind = .stream_reasoning_delta,
                        .turn = self.meta.turn,
                        .text = try self.gpa.dupe(u8, d),
                    });
                }
            }
        } else if (std.mem.eql(u8, ev.kind, "response.reasoning_summary_part.done") or
            std.mem.eql(u8, ev.kind, "response.reasoning_text.done"))
        {
            if (self.active_summary_buf.items.len > 0) {
                const cap = prompt_mod.utf8FloorBoundary(self.active_summary_buf.items, 20_000);
                try self.pending_summaries.append(self.gpa, try self.gpa.dupe(u8, self.active_summary_buf.items[0..cap]));
                self.active_summary_buf.clearRetainingCapacity();
            }
            try self.emitEvent(.{ .kind = .stream_reasoning_done, .turn = self.meta.turn });
        }
    }

    fn applyCompactionRequestOverrides(
        self: *Session,
        aa: Allocator,
        req_ctx: *pmod.RequestContext,
        comp_items_arr: *[1]Value,
        now_ms: i64,
    ) !bool {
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
        req_ctx.items = comp_items_arr;
        req_ctx.wire_cache = null;
        req_ctx.mid_turn_steering = .off;
        req_ctx.parallel_tool_calls = true;
        req_ctx.request_ends = &.{};

        var cap: u64 = self.cfg.max_output_tokens orelse 16_384;
        if (self.cfg.context_window) |w| {
            const used = compaction_mod.estimateItems(comp_items_arr) + compaction_mod.estimateText(compaction_mod.SYSTEM) + 1024;
            if (w <= used or (w - used) < 256) {
                try self.abortCompactionAndResume("not enough context space to generate a summary", now_ms);
                return false;
            }
            cap = @min(cap, w - used);
        }
        req_ctx.max_output_tokens = cap;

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
        return true;
    }

    fn startRequestTransport(self: *Session, req_ctx: pmod.RequestContext, now_ms: i64) !Action {
        const use_ws = self.shouldUseWebsocket(req_ctx);
        self.active_last_transport_ws = use_ws;

        const ts_s = @as(f64, @floatFromInt(now_ms)) / 1000.0;
        const br = &self.built_req.?;
        const req_n = if (br.trace_body == .object)
            try self.trace.recordRequest(
                br.trace_body,
                br.trace_key,
                self.meta.turn,
                ts_s,
                br.cache_points,
                br.body_json,
            )
        else
            try self.trace.recordRequestFastWithRawTools(
                br.trace_frame,
                br.trace_key,
                br.wire_items,
                br.wire_digests,
                br.tools_json,
                self.meta.turn,
                ts_s,
                br.cache_points,
                br.body_json,
            );
        self.active_req_num = req_n;
        self.active_req_start_ms = now_ms;
        self.active_response_started = false;

        if (use_ws) {
            if (comptime build_options.enable_responses) {
                self.ws_create_frame = try responses.WsChain.buildCreateFrame(self.gpa, br);
                self.active_stream = .{ .ws = responses.WsChain.init(self.gpa) };
            } else {
                return error.ProviderDisabled;
            }
        } else if (br.stream) {
            self.active_stream = try StreamUnion.initStream(self.cfg.provider, self.gpa);
        } else {
            self.active_stream = .none;
        }

        self.phase = .awaiting_http;
        return .{ .http_request = .{
            .url = br.url,
            .headers = br.headers,
            .body_json = br.body_json,
            .is_stream = br.stream,
            .use_ws = use_ws,
            .ws_create_frame = self.ws_create_frame,
            .idle_timeout_ms = self.cfg.stream_idle_timeout_ms,
            .request_num = req_n,
            .is_compaction = self.compaction.active,
        } };
    }

    fn buildAndStartModelRequest(self: *Session, now_ms: i64, aa: Allocator, extra: ?Value) !?Action {
        self.active_summary_buf.clearRetainingCapacity();
        for (self.pending_summaries.items) |ps| self.gpa.free(ps);
        self.pending_summaries.clearRetainingCapacity();

        const tools_cache: ?*const CachedToolsStats = if (self.compaction.active)
            null
        else
            try self.ensureToolsStatsCache();
        const tools_spec = if (tools_cache) |c| c.tools_spec else json_util.newArray(aa);

        var req_ctx = pmod.RequestContext{
            .provider = self.cfg.provider,
            .model = self.cfg.model,
            .api_base = self.cfg.effectiveApiBase(),
            .system_prompt = self.rendered_prompt,
            .tools_spec = tools_spec,
            .cached_tools_json = if (tools_cache) |c| c.provider_tools_json else null,
            .items = self.transcript.items.items,
            .session_id = self.cfg.session_id,
            .stream = self.cfg.stream,
            .is_chatgpt_plan = self.cfg.is_chatgpt_plan,
            .is_grok_plan = self.cfg.is_grok_plan,
            .is_codex_plan = self.cfg.is_codex_plan,
            .is_claude_plan = self.cfg.is_claude_plan,
            .chatgpt_account_id = self.cfg.chatgpt_account_id,
            .claude_account_uuid = self.cfg.claude_account_uuid,
            .claude_device_id = self.cfg.claude_device_id,
            .grok_client_version = self.cfg.grok_client_version,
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
            .request_extra = extra,
        };

        var comp_items_arr: [1]Value = undefined;
        if (self.compaction.active) {
            if (!try self.applyCompactionRequestOverrides(aa, &req_ctx, &comp_items_arr, now_ms)) {
                return null;
            }
        }
        req_ctx.skip_body_json = !self.cfg.is_claude_plan and !self.trace.enabled and (self.cfg.skip_body_json or self.shouldUseWebsocket(req_ctx));

        self.built_req = try provider_dispatch.buildRequest(self.cfg.provider, self.gpa, req_ctx);
        return try self.startRequestTransport(req_ctx, now_ms);
    }

    fn isCompactionForbiddenExtraKey(k: []const u8) bool {
        const forbidden = [_][]const u8{
            "tools",                 "tool_choice",       "parallel_tool_calls", "messages",
            "input",                 "system",            "instructions",        "max_tokens",
            "max_completion_tokens", "max_output_tokens", "response_format",     "text",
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

    const Tier1Outcome = enum {
        handled,
        exhausted_local,
        exhausted_non_local,
        fallthrough,
    };

    fn tryTier1RequestRetry(self: *Session, fail: *const ModelCallFailure, req_limit: u32) !Tier1Outcome {
        if (errors.isPolicyRejection(fail.code, fail.body)) return .exhausted_non_local;
        if (fail.status >= 500 and !errors.isNonRetryableCode(fail.code) and self.req_retries < req_limit) {
            const wait_ms = if (fail.retry_after_s) |ra| retryAfterToMs(ra) else self.backoffDelayMs(self.req_retries);
            if (!self.canWaitBudget(wait_ms)) return .exhausted_non_local;
            const detail = try errors.errorDetail(self.gpa, fail.body);
            defer self.gpa.free(detail);
            const reason = try std.fmt.allocPrint(self.gpa, "HTTP {d}", .{fail.status});
            defer self.gpa.free(reason);
            try self.scheduleSleep(wait_ms, reason, .request, self.req_retries, req_limit, fail.status, detail, .prepare_call);
            self.req_retries += 1;
            return .handled;
        }

        if (fail.is_network and !fail.response_started) {
            if (fail.net_kind == .tls_cert_error) return .exhausted_non_local;
            const local = fail.net_kind == .connection_refused and errors.isLocalApiBase(self.cfg.effectiveApiBase());
            if (local and self.req_retries >= 2) return .exhausted_local;
            if (self.req_retries < req_limit) {
                const wait_ms = self.backoffDelayMs(self.req_retries);
                if (!self.canWaitBudget(wait_ms)) return if (local) .exhausted_local else .exhausted_non_local;
                const max_r: u32 = if (local) @min(req_limit, 2) else req_limit;
                try self.scheduleSleep(wait_ms, fail.body, .request, self.req_retries, max_r, null, fail.body, .prepare_call);
                self.req_retries += 1;
                return .handled;
            }
            if (local) return .exhausted_local;
            if ((fail.net_kind == .connection_refused or fail.net_kind == .dns_error or fail.net_kind == .connection_reset) and
                self.cfg.unbounded_connection_retries)
            {
                const shift: u6 = @intCast(@min(self.conn_retries, MAX_CONN_BACKOFF_SHIFT));
                const wait_ms = @min(self.cfg.connection_retry_base_ms <<| shift, MAX_CONN_RETRY_CAP_MS);
                if (!self.canWaitBudget(wait_ms)) return .exhausted_non_local;
                try self.scheduleSleep(wait_ms, fail.body, .connection, self.conn_retries, null, null, fail.body, .prepare_call);
                self.conn_retries +|= 1;
                return .handled;
            }
        }
        return .fallthrough;
    }

    fn tryTier2StreamRetry(self: *Session, fail: *const ModelCallFailure, stream_limit: u32) !bool {
        if (errors.isPolicyRejection(fail.code, fail.body)) return false;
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
                (self.transcript.hasPendingEdit() and errors.rejectsTranscriptEdit(self.gpa, fail.status, fail.code, fail.body)) or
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
        } else if (fail.status >= 400 and !errors.isNonRetryableCode(fail.code)) {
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

        if (!should_retry) return false;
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
                return true;
            }
            return false;
        }

        const wait_ms = if (fail.retry_after_s) |ra| retryAfterToMs(ra) else self.backoffDelayMs(self.stream_retries);
        if (!self.canWaitBudget(wait_ms)) return false;

        const detail = if (fail.status != 0) try errors.errorDetail(self.gpa, fail.body) else try self.gpa.dupe(u8, fail.body);
        defer self.gpa.free(detail);
        try self.scheduleSleep(wait_ms, reason_slice, .stream, self.stream_retries, stream_limit, status_for_event, detail, .prepare_call);
        self.stream_retries += 1;
        return true;
    }

    fn handleCallFailure(self: *Session, fail: *const ModelCallFailure, now_ms: i64) !void {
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

        if (fail.status == 401 and
            (std.mem.eql(u8, self.cfg.auth_kind, "chatgpt") or
                std.mem.eql(u8, self.cfg.auth_kind, "grok") or
                std.mem.eql(u8, self.cfg.auth_kind, "codex") or
                std.mem.eql(u8, self.cfg.auth_kind, "claude")) and
            !self.auth_refreshed)
        {
            self.auth_refreshed = true;
            self.clearActiveRequest();
            self.phase = .awaiting_auth_refresh;
            return;
        }

        const req_limit = @min(@as(u32, 100), self.cfg.request_max_retries);
        const stream_limit = @min(@as(u32, 100), self.cfg.stream_max_retries);

        switch (try self.tryTier1RequestRetry(fail, req_limit)) {
            .handled => return,
            .exhausted_local => {
                try self.onModelCallExhausted(fail, true, now_ms);
                return;
            },
            .exhausted_non_local => {
                try self.onModelCallExhausted(fail, false, now_ms);
                return;
            },
            .fallthrough => {},
        }

        if (try self.tryTier2StreamRetry(fail, stream_limit)) return;
        try self.onModelCallExhausted(fail, false, now_ms);
    }

    fn revertTranscriptWithNote(
        self: *Session,
        fail: *const ModelCallFailure,
        rejected_label: []const u8,
        restored_label: []const u8,
        journal_kind: []const u8,
        now_ms: i64,
    ) !bool {
        if (!try self.transcript.revertToLastGood()) return false;
        var rbuf: [32]u8 = undefined;
        const reason = if (fail.status == 400 or fail.status == 422)
            std.fmt.bufPrint(&rbuf, "HTTP {d}", .{fail.status}) catch "HTTP error"
        else
            "stream validation";
        const body_trunc = fail.body[0..prompt_mod.utf8FloorBoundary(fail.body, 1500)];
        const note = try std.fmt.allocPrint(
            self.gpa,
            "[harness] the API rejected {s} ({s}); {s} was restored. Error: {s}",
            .{ rejected_label, reason, restored_label, body_trunc },
        );
        defer self.gpa.free(note);
        try self.providerAddNote(note);
        try self.appendJournalError(now_ms, journal_kind, body_trunc);
        self.schedulePersist(.turn_start, true, true, true);
        self.phase = .turn_start;
        return true;
    }

    fn tryTranscriptRecovery(self: *Session, fail: *const ModelCallFailure, now_ms: i64) !bool {
        if (self.transcript.edited_pending and
            errors.rejectsTranscriptEdit(self.gpa, fail.status, fail.code, fail.body) and
            self.transcript.last_good_json != null)
        {
            if (try self.revertTranscriptWithNote(
                fail,
                "your edited transcript",
                "the last accepted transcript",
                "transcript_revert",
                now_ms,
            )) return true;
        }

        if (fail.status == 400 and errors.isUnpairedToolError(fail.body)) {
            if ((try self.repairToolPairs(now_ms)) > 0) {
                self.schedulePersist(.turn_start, true, !self.transcript.hasPendingEdit(), true);
                self.phase = .turn_start;
                return true;
            }
        }

        if (errors.isImageRejection(fail.status, fail.body)) {
            if ((try self.providerStripImages()) > 0) {
                const body_trunc = fail.body[0..prompt_mod.utf8FloorBoundary(fail.body, 1000)];
                if (fail.status == 400 or fail.status == 422) {
                    const note = if (self.cfg.hasBuiltinBashTool())
                        try std.fmt.allocPrint(
                            self.gpa,
                            "[harness] the API rejected an attached image (HTTP {d}), so every image attached so far was removed from your transcript. Inspect such files with bash before viewing them. Error: {s}",
                            .{ fail.status, body_trunc },
                        )
                    else
                        try std.fmt.allocPrint(
                            self.gpa,
                            "[harness] the API rejected an attached image (HTTP {d}), so every image attached so far was removed from your transcript. Error: {s}",
                            .{ fail.status, body_trunc },
                        );
                    defer self.gpa.free(note);
                    try self.providerAddNote(note);
                }
                try self.appendJournalError(now_ms, "image_strip", body_trunc);
                self.schedulePersist(.turn_start, true, !self.transcript.hasPendingEdit(), true);
                self.phase = .turn_start;
                return true;
            }
        }

        if (errors.isReasoningRejection(fail.status, fail.body)) {
            if ((try self.providerStripReasoning()) > 0) {
                const body_trunc = fail.body[0..prompt_mod.utf8FloorBoundary(fail.body, 1000)];
                const note = try std.fmt.allocPrint(
                    self.gpa,
                    "[harness] the API rejected earlier reasoning items (HTTP 400), so they were removed from your transcript. Error: {s}",
                    .{body_trunc},
                );
                defer self.gpa.free(note);
                try self.providerAddNote(note);
                try self.appendJournalError(now_ms, "reasoning_strip", body_trunc);
                self.schedulePersist(.turn_start, true, !self.transcript.hasPendingEdit(), true);
                self.phase = .turn_start;
                return true;
            }
        }

        // Compaction rollback runs after tool/image/reasoning repair so repairable items in the
        // kept tail are fixed without reverting compaction; marks overflow_compacted to avoid re-compacting.
        if (self.transcript.compacted_pending and
            errors.rejectsTranscriptEdit(self.gpa, fail.status, fail.code, fail.body) and
            self.transcript.last_good_json != null)
        {
            if (try self.revertTranscriptWithNote(
                fail,
                "the compacted transcript",
                "the pre-compaction transcript",
                "compaction_revert",
                now_ms,
            )) {
                self.overflow_compacted = true;
                return true;
            }
        }

        return false;
    }

    fn onModelCallExhausted(self: *Session, fail: *const ModelCallFailure, local_refused: bool, now_ms: i64) !void {
        self.clearActiveRequest();

        const eff_api_base = self.cfg.effectiveApiBase();
        const failure_msg = if (local_refused)
            try std.fmt.allocPrint(
                self.gpa,
                "nothing is listening at {s} (the connection was refused). Start the local server or check api_base.",
                .{eff_api_base},
            )
        else
            try errors.formatFailureText(self.gpa, .{
                .api_base = eff_api_base,
                .model = self.cfg.model,
                .auth_kind = self.cfg.auth_kind,
                .api_key_env = self.cfg.effectiveApiKeyEnv(),
                .status = fail.status,
                .code = fail.code,
                .body = fail.body,
                .retried_s = self.retry_waited_s,
            });
        defer self.gpa.free(failure_msg);

        if (self.compaction.active) {
            try self.abortCompactionAndResume(failure_msg, now_ms);
            return;
        }

        if (errors.isEffortError(fail.status, fail.body)) {
            try self.finishWith(.@"error", failure_msg, now_ms);
            return;
        }

        if (self.cfg.compaction.isEnabled() and errors.isOverflowError(fail.status, fail.code, fail.body)) {
            if (!self.overflow_compacted) {
                switch (try self.maybeCompactOrMask(true, true, "overflow", now_ms)) {
                    .started_summary => {
                        self.overflow_compacted = true;
                        self.resetRetryCounters();
                        self.phase = .prepare_call;
                        return;
                    },
                    .masked_ready => {
                        self.overflow_masked = true;
                        if (self.cfg.compaction.mode == .mask_only) {
                            self.overflow_compacted = true;
                        }
                        self.resetRetryCounters();
                        self.pending_checkpoint = try self.buildUsageCheckpoint();
                        self.schedulePersist(.prepare_call, true, false, true);
                        return;
                    },
                    .none => {},
                }
            }
            const msg = try self.formatContextFull();
            defer self.gpa.free(msg);
            try self.finishWith(.context_full, msg, now_ms);
            return;
        }

        if (try self.tryTranscriptRecovery(fail, now_ms)) return;

        if (fail.code != null and std.mem.eql(u8, fail.code.?, errors.USAGE_LIMIT_CODE)) {
            const msg = "Usage limit reached on your ChatGPT plan (or on handz's share of it). Manage usage: " ++ errors.USAGE_URL;
            try self.finishWith(.stopped_usage_limit, msg, now_ms);
            return;
        }

        if (errors.isContextFullError(fail.code, fail.body)) {
            const msg = try self.formatContextFull();
            defer self.gpa.free(msg);
            try self.finishWith(.context_full, msg, now_ms);
            return;
        }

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
        for (earlier_usages) |u| _ = self.accountUsage(u, 0);
        const cost_opt = self.accountUsage(resp.usage, latency_s);
        try self.recordModelResponseTrace(resp, latency_s, now_ms);
        self.clearActiveRequest();
        self.context_est = null;
        try self.journalModelCall(resp, cost_opt, latency_s, now_ms);

        if (self.activeMaxCostUsd() != null and self.meta.cost == .unknown) {
            if (self.compaction.active) {
                self.meta.last_context_tokens = self.compaction.saved_last_context;
                self.context_est = self.compaction.saved_context_est;
            }
            try self.failUnmetered("provider did not report cost and no verified pricing applies", now_ms);
            return;
        }

        if (self.compaction.active) {
            try self.handleCompactionResponse(resp, now_ms);
            return;
        }

        self.transcript.edited_pending = false;
        self.transcript.compacted_pending = false;
        self.overflow_compacted = false;
        self.overflow_masked = false;

        if (self.cfg.provider == .anthropic and wire_msg_count > 0) {
            self.pushRequestEnd(wire_msg_count);
        }
        if (self.pending_checkpoint) |cp| {
            var updated = cp;
            updated.tokens = self.meta.last_context_tokens;
            self.compaction_checkpoint = updated;
            self.pending_checkpoint = null;
        }

        if (self.detectRefusal(resp)) |category| {
            try self.handleRefusalResponse(category, now_ms);
            return;
        }

        if (resp.steered.len > 0) {
            try self.markSteeredConsumed(resp.steered, now_ms);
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
        try json_util.putInt(ua.allocator(), &uo, "input_tokens", clampI64(resp.usage.input_tokens));
        try json_util.putInt(ua.allocator(), &uo, "output_tokens", clampI64(resp.usage.output_tokens));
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
        try json_util.putInt(aa.allocator(), &jo, "input_tokens", clampI64(resp.usage.input_tokens));
        try json_util.putInt(aa.allocator(), &jo, "cached_tokens", clampI64(resp.usage.cachedTokensOrZero()));
        try json_util.putInt(aa.allocator(), &jo, "cache_write_tokens", clampI64(resp.usage.cache_write_tokens));
        try json_util.putInt(aa.allocator(), &jo, "output_tokens", clampI64(resp.usage.output_tokens));
        try json_util.putInt(aa.allocator(), &jo, "reasoning_tokens", clampI64(resp.usage.reasoning_tokens));
        if (cost_opt) |c| try json_util.putFloat(aa.allocator(), &jo, "cost_usd", meter.round6(c));
        try json_util.putFloat(aa.allocator(), &jo, "latency_s", meter.round1(latency_s));
        const js = try json_util.stringify(aa.allocator(), Value{ .object = jo });
        try self.appendJournal(now_ms, "model_call", js);
    }

    fn handleCompactionResponse(self: *Session, resp: *const pmod.ModelResponse, now_ms: i64) !void {
        std.debug.assert(self.compaction.active);
        self.meta.last_context_tokens = self.compaction.saved_last_context;
        self.context_est = self.compaction.saved_context_est;

        var d = try self.providerDigest(resp, false);
        defer d.deinit();
        const refused = self.detectRefusal(resp) != null;
        const trimmed = std.mem.trim(u8, d.reply_text, " \t\r\n");
        if (resp.status != .completed or d.calls.len > 0 or trimmed.len == 0 or refused) {
            try self.abortCompactionAndResume("the summary was empty, incomplete, refused, or contained tool calls", now_ms);
            return;
        }

        const part = if (self.compaction.stage == 1)
            try std.fmt.allocPrint(self.gpa, "## Current Task (Early Messages)\n{s}", .{trimmed})
        else
            try self.gpa.dupe(u8, trimmed);
        errdefer self.gpa.free(part);
        try self.compaction.parts.append(self.gpa, part);

        if (self.compaction.stage == 0 and self.compaction.has_split_prefix) {
            self.compaction.stage = 1;
            self.resetRetryCounters();
            self.phase = .prepare_call;
            return;
        }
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
            .turn_start,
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

        const reply_dup = try self.gpa.dupe(u8, d.reply_text);
        if (self.current_turn_reply.len > 0) self.gpa.free(self.current_turn_reply);
        self.current_turn_reply = reply_dup;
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

        const lookup = self.lookupTool(tc.name);
        const is_builtin_bash = (lookup == .builtin_bash);

        var immediate_err: ?[]u8 = null;
        errdefer if (immediate_err) |v| self.gpa.free(v);
        var cmd: []u8 = &.{};
        errdefer if (cmd.len > 0) self.gpa.free(cmd);
        var desc: ?[]u8 = null;
        errdefer if (desc) |v| self.gpa.free(v);
        var timeout_s: u32 = if (is_builtin_bash) self.cfg.bash_timeout_s else 0;

        if (tc.invalid) |inv| {
            immediate_err = try self.gpa.dupe(u8, inv);
        } else if (lookup == .unknown) {
            immediate_err = try std.fmt.allocPrint(self.gpa, "unknown tool {s}", .{tc.name});
        } else {
            if (json_util.parse(self.gpa, if (tc.arguments.len > 0) tc.arguments else "{}")) |p| {
                parsed_args = p;
                if (p.value != .object) {
                    immediate_err = try std.fmt.allocPrint(self.gpa, "{s}: arguments must be a JSON object; nothing was run", .{tc.name});
                } else if (is_builtin_bash) {
                    if (try transcript_mod.invalidArguments(self.gpa, tc.name, p.value)) |inv_msg| {
                        immediate_err = inv_msg;
                    } else {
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
                }
            } else |err| {
                immediate_err = try std.fmt.allocPrint(self.gpa, "{s}: arguments are not valid JSON ({s})", .{ tc.name, @errorName(err) });
            }
        }

        const call_id_dup = try self.gpa.dupe(u8, tc.call_id);
        errdefer self.gpa.free(call_id_dup);
        const name_dup = try self.gpa.dupe(u8, tc.name);
        errdefer self.gpa.free(name_dup);
        const args_dup = try self.gpa.dupe(u8, tc.arguments);
        errdefer self.gpa.free(args_dup);
        const inv_dup: ?[]u8 = if (tc.invalid) |v| try self.gpa.dupe(u8, v) else null;
        errdefer if (inv_dup) |v| self.gpa.free(v);

        try self.pending_calls.append(self.gpa, .{
            .call_id = call_id_dup,
            .name = name_dup,
            .arguments = args_dup,
            .invalid = inv_dup,
            .command = cmd,
            .description = desc,
            .timeout_s = timeout_s,
            .is_builtin_bash = is_builtin_bash,
            .immediate_error = immediate_err,
        });
    }

    /// Atomically commits a tool result so OOM never duplicates a transcript item, journal line,
    /// or event on retry: all event strings, journal line ownership, and ArrayList capacities are
    /// staged BEFORE mutating `self.transcript`, `meta.bash_calls`, or `next_call_idx`.
    fn commitToolResult(
        self: *Session,
        call_id: []const u8,
        tool_name: []const u8,
        result_text: []const u8,
        is_error: bool,
        count_bash_call: bool,
        journal_line_opt: ?[]u8,
    ) !void {
        var journal_line = journal_line_opt;
        errdefer if (journal_line) |jl| self.gpa.free(jl);

        const name_dup = try self.gpa.dupe(u8, tool_name);
        errdefer self.gpa.free(name_dup);
        const cid_dup = try self.gpa.dupe(u8, call_id);
        errdefer self.gpa.free(cid_dup);
        const txt_dup = try self.gpa.dupe(u8, result_text);
        errdefer self.gpa.free(txt_dup);

        try self.pending_events.ensureUnusedCapacity(self.gpa, 1);
        if (journal_line != null) {
            try self.pending_journal.ensureUnusedCapacity(self.gpa, 1);
        }

        try self.providerAppendToolResult(call_id, result_text, is_error);

        // Infallible commit tail:
        if (count_bash_call) self.meta.bash_calls +|= 1;
        if (journal_line) |jl| {
            self.pending_journal.appendAssumeCapacity(jl);
            journal_line = null;
        }
        self.pending_events.appendAssumeCapacity(.{
            .kind = .tool_end,
            .turn = self.meta.turn,
            .tool_name = name_dup,
            .tool_call_id = cid_dup,
            .text = txt_dup,
        });
        self.next_call_idx += 1;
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

    const PromptToolsStats = struct {
        sha: [64]u8,
        tokens: u64,
    };

    const CompactOrMaskOutcome = enum {
        none,
        masked_ready,
        started_summary,
    };

    fn resolveModelSpec(self: *Session) Allocator.Error!meter.ModelSpec {
        const api_base = self.cfg.effectiveApiBase();
        const model = self.cfg.model;
        if (self.cached_model_spec) |c| {
            if (std.mem.eql(u8, c.model, model) and std.mem.eql(u8, c.api_base, api_base)) {
                return c.spec;
            }
        }
        const model_copy = try self.gpa.dupe(u8, model);
        errdefer self.gpa.free(model_copy);
        const base_copy = try self.gpa.dupe(u8, api_base);
        errdefer self.gpa.free(base_copy);
        const spec = meter.lookupModelForHost(base_copy, model_copy);
        if (self.cached_model_spec) |*old| old.deinit(self.gpa);
        self.cached_model_spec = .{
            .model = model_copy,
            .api_base = base_copy,
            .spec = spec,
        };
        return spec;
    }

    fn invalidateToolsStatsCache(self: *Session) void {
        if (self.tools_stats_cache) |*c| {
            c.deinit();
            self.tools_stats_cache = null;
        }
    }

    fn ensureToolsStatsCache(self: *Session) !*const CachedToolsStats {
        if (self.tools_stats_cache) |*c| {
            if (c.matches(self)) return c;
        }

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const aa = arena.allocator();

        const tools = if (self.cfg.tools) |specs|
            try prompt_mod.customToolSpecs(
                aa,
                specs,
                self.cfg.user_name,
                self.cfg.shell_mode,
                self.cfg.bash_timeout_s,
            )
        else
            try prompt_mod.bashToolSpecsWithTimeout(
                aa,
                self.cfg.user_name,
                self.cfg.shell_mode,
                self.cfg.bash_timeout_s,
            );
        const provider_tools_json = try provider_dispatch.serializeTools(
            self.cfg.provider,
            self.gpa,
            aa,
            tools,
        );
        var sha_scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer sha_scratch.deinit();
        const sha = try compaction_mod.computeRequestFingerprint(
            sha_scratch.allocator(),
            self.cfg.model,
            self.cfg.provider.toString(),
            self.rendered_prompt,
            tools,
        );
        const tokens = compaction_mod.estimateText(self.rendered_prompt) + compaction_mod.estimateValue(tools);
        const model_copy = try aa.dupe(u8, self.cfg.model);
        const user_copy = try aa.dupe(u8, self.cfg.user_name);

        self.invalidateToolsStatsCache();
        self.tools_stats_cache = .{
            .arena = arena,
            .provider = self.cfg.provider,
            .model = model_copy,
            .user_name = user_copy,
            .shell_mode = self.cfg.shell_mode,
            .bash_timeout_s = self.cfg.bash_timeout_s,
            .has_custom_tools = self.cfg.tools != null,
            .tools_ptr = if (self.cfg.tools) |s| s.ptr else null,
            .tools_len = if (self.cfg.tools) |s| s.len else 0,
            .tools_generation = self.tools_generation,
            .prompt_generation = self.prompt_generation,
            .rendered_prompt_ptr = self.rendered_prompt.ptr,
            .rendered_prompt_len = self.rendered_prompt.len,
            .tools_spec = tools,
            .provider_tools_json = provider_tools_json,
            .request_sha = sha,
            .prompt_tools_tokens = tokens,
        };
        self.tools_stats_rebuilds += 1;
        return &self.tools_stats_cache.?;
    }

    fn computePromptAndToolsStats(self: *Session) !PromptToolsStats {
        const cached = try self.ensureToolsStatsCache();
        return .{
            .sha = cached.request_sha,
            .tokens = cached.prompt_tools_tokens,
        };
    }

    fn maybeCompactOrMask(
        self: *Session,
        is_overflow: bool,
        bypass_threshold: bool,
        reason_label: []const u8,
        now_ms: i64,
    ) !CompactOrMaskOutcome {
        const opts = self.cfg.compaction;
        if (!opts.isEnabled()) return .none;

        const spec = try self.resolveModelSpec();
        const stats = try self.computePromptAndToolsStats();
        const trigger = meter.effectiveCompactionThresholdForSpec(
            spec,
            self.cfg.context_window,
            opts.threshold_tokens,
            opts.reserve_tokens,
            self.cfg.pricing_override,
        );
        const before = try compaction_mod.contextTokensFast(
            &self.transcript,
            self.compaction_checkpoint,
            stats.sha,
            stats.tokens,
        );
        if (!bypass_threshold and before <= trigger) return .none;

        const eff_keep = meter.effectiveKeepRecent(opts.keep_recent_tokens, trigger);

        var masked_any = false;
        var tokens_for_stage2 = before;

        if (opts.mode == .auto or opts.mode == .mask_only) {
            if (!(is_overflow and self.overflow_masked)) {
                const mask_res = try compaction_mod.maskOldToolOutputs(
                    &self.transcript,
                    self.cfg.provider,
                    eff_keep,
                    opts.mask_min_chars,
                    self.outputPathLookup(),
                    stats.tokens,
                );
                if (mask_res.masked_count > 0) {
                    masked_any = true;
                    tokens_for_stage2 = mask_res.tokens_after_est;
                    self.compaction_checkpoint = null;
                    self.request_ends_len = 0;
                    self.context_est = mask_res.tokens_after_est;

                    try self.emitEvent(.{
                        .kind = .compaction,
                        .turn = self.meta.turn,
                        .tokens_before = before,
                        .tokens_after_est = mask_res.tokens_after_est,
                        .items_before = self.transcript.items.items.len,
                        .items_after = self.transcript.items.items.len,
                        .text = try self.gpa.dupe(u8, "mask"),
                    });
                    const jdata = try std.fmt.allocPrint(
                        self.gpa,
                        "{{\"masked\":{d},\"chars_saved\":{d},\"tokens_before\":{d},\"tokens_after_est\":{d}}}",
                        .{ mask_res.masked_count, mask_res.chars_saved, before, mask_res.tokens_after_est },
                    );
                    defer self.gpa.free(jdata);
                    try self.appendJournal(now_ms, "observation_mask", jdata);

                    if (opts.mode == .mask_only) {
                        return .masked_ready;
                    }
                    const mask_goal = (trigger / 4) * 3 + ((trigger % 4) * 3) / 4;
                    if (!is_overflow and mask_res.tokens_after_est <= mask_goal) {
                        return .masked_ready;
                    }
                    if (is_overflow and mask_res.chars_saved > 0) {
                        return .masked_ready;
                    }
                } else if (opts.mode == .mask_only) {
                    return .none;
                }
            } else if (opts.mode == .mask_only) {
                return .none;
            }
        }

        if (opts.mode != .auto and opts.mode != .summarize) {
            return if (masked_any and !is_overflow) .masked_ready else .none;
        }

        if (try self.beginSummaryCompaction(is_overflow, reason_label, tokens_for_stage2, eff_keep, masked_any, now_ms)) {
            return .started_summary;
        }
        return if (masked_any and !is_overflow) .masked_ready else .none;
    }

    fn beginSummaryCompaction(
        self: *Session,
        is_overflow: bool,
        reason_label: []const u8,
        before: u64,
        keep_tokens: u64,
        stage1_masked: bool,
        now_ms: i64,
    ) !bool {
        var prep = (try compaction_mod.prepare(self.gpa, self.transcript.items.items, keep_tokens)) orelse return false;
        defer prep.deinit(self.gpa);

        self.compaction.reset(self.gpa);
        self.compaction.active = true;
        self.compaction.force = is_overflow;
        self.compaction.stage1_masked = stage1_masked;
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

        const footer = try compaction_mod.buildPointerFooter(
            aa,
            if (self.cfg.ephemeral) null else self.cfg.log_dir,
            self.cfg.hasBuiltinBashTool(),
        );
        const summary_text = try std.fmt.allocPrint(aa, "{s}{s}{s}{s}", .{
            compaction_mod.PREFIX,
            joined.items,
            footer,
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
            try self.abortCompactionAndResume("the summary would not reduce the context", now_ms);
            return;
        }

        try self.trace.recordEdit(
            self.meta.turn,
            "compaction",
            @as(f64, @floatFromInt(now_ms)) / 1000.0,
            self.transcript.items.items,
            replacement.items,
        );

        try self.transcript.markCompacted(replacement.items);
        self.request_ends_len = 0;
        self.compaction_checkpoint = null;
        const stats = try self.computePromptAndToolsStats();
        self.context_est = try compaction_mod.contextTokensFast(
            &self.transcript,
            null,
            stats.sha,
            stats.tokens,
        );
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
            if (self.cfg.compaction.isEnabled()) {
                self.pending_checkpoint = try self.buildUsageCheckpoint();
            } else {
                self.pending_checkpoint = null;
            }
            self.resetRetryCounters();
            self.phase = .prepare_call;
        }
    }

    fn abortCompactionAndResume(self: *Session, err_text: []const u8, now_ms: i64) !void {
        const was_force = self.compaction.force;
        const was_stage1_masked = self.compaction.stage1_masked;
        const need_setup = self.compaction.need_before_call_finish;
        try self.abortCompaction(err_text, now_ms);
        if (was_force) {
            const msg = try self.formatContextFull();
            defer self.gpa.free(msg);
            try self.finishWith(.context_full, msg, now_ms);
        } else if (need_setup) {
            try self.finishBeforeCallSetup(now_ms);
            if (was_stage1_masked and self.phase == .prepare_call) {
                self.schedulePersist(.prepare_call, true, false, true);
            }
        } else {
            self.resetRetryCounters();
            self.phase = .prepare_call;
            if (was_stage1_masked) {
                self.schedulePersist(.prepare_call, true, false, true);
            }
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

    pub fn buildUsageCheckpoint(self: *Session) !compaction_mod.UsageCheckpoint {
        const stats = try self.computePromptAndToolsStats();
        return .{
            .count = self.transcript.items.items.len,
            .prefix_stamp = self.transcript.stampPrefix(),
            .request_sha = stats.sha,
            .tokens = 0,
        };
    }

    fn stripLeadingContextBlock(txt: []const u8) []const u8 {
        if (!std.mem.startsWith(u8, txt, "<context>\n")) return txt;
        const section_closers = [_][]const u8{
            "</environment>",
            "</user_instructions>",
            "</project_instructions>",
            "</skills>",
            "</mcp_servers>",
        };
        const close_marker = "\n</context>";
        var close_end: ?usize = null;
        var search_from: usize = "<context>".len;
        while (std.mem.indexOfPos(u8, txt, search_from, close_marker)) |idx| {
            const after = idx + close_marker.len;
            const valid_boundary = after == txt.len or txt[after] == '\n' or txt[after] == '\r';
            if (valid_boundary) {
                const before = txt[0..idx];
                for (section_closers) |closer| {
                    if (std.mem.endsWith(u8, before, closer)) {
                        close_end = after;
                        break;
                    }
                }
                if (close_end != null) break;
            }
            search_from = idx + 1;
        }
        const after_close = close_end orelse blk: {
            const idx = std.mem.indexOfPos(u8, txt, "<context>".len, close_marker) orelse return txt;
            break :blk idx + close_marker.len;
        };
        var i = after_close;
        while (i < txt.len and (txt[i] == ' ' or txt[i] == '\t' or txt[i] == '\r' or txt[i] == '\n')) : (i += 1) {}
        return txt[i..];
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

    fn drainInbox(self: *Session, now_ms: i64) !bool {
        if (self.inbox.items.len == 0) return false;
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
        return true;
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
        }
        try self.providerAddNote(joined.items);
        for (self.notes.items) |n| self.gpa.free(n);
        self.notes.clearRetainingCapacity();
    }

    pub fn fallbackHttp(self: *Session, detail: []const u8) !void {
        self.ws_off = true;
        try self.emitEvent(.{
            .kind = .transport_fallback,
            .turn = self.meta.turn,
            .text = try self.gpa.dupe(u8, detail[0..prompt_mod.utf8FloorBoundary(detail, 2000)]),
        });
    }

    pub fn backoffDelayMs(self: *Session, attempt: u32) u64 {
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
        next_phase: Phase,
    ) !void {
        self.clearActiveRequest();
        const next_reason = try self.gpa.dupe(u8, reason);
        errdefer self.gpa.free(next_reason);
        const ev_text = try self.gpa.dupe(u8, if (detail.len > 0) detail[0..prompt_mod.utf8FloorBoundary(detail, 2000)] else reason);
        errdefer self.gpa.free(ev_text);
        try self.emitEvent(.{
            .kind = .retry,
            .turn = self.meta.turn,
            .text = ev_text,
            .wait_ms = wait_ms,
            .attempt = attempt +| 1,
            .max_retries = max_retries,
            .status_code = status,
            .layer = layer,
        });
        if (self.pending_sleep_reason.len > 0) self.gpa.free(self.pending_sleep_reason);
        self.pending_sleep_reason = next_reason;
        self.pending_sleep_ms = wait_ms;
        self.pending_sleep_layer = layer;
        self.pending_sleep_attempt = attempt +| 1;
        self.pending_sleep_max = max_retries;
        self.pending_sleep_next_phase = next_phase;
        if (status) |st| {
            if (st == 429 or st >= 500) {
                self.meta.throttle_waits +|= 1;
                self.meta.throttle_wait_s += @as(f64, @floatFromInt(wait_ms)) / 1000.0;
            }
        }
        self.phase = .awaiting_sleep;
    }

    fn schedulePersist(self: *Session, next_phase: Phase, tr: bool, lg: bool, meta: bool) void {
        std.debug.assert(tr or meta);
        if (lg) std.debug.assert(tr);
        if (tr) std.debug.assert(meta);
        std.debug.assert(next_phase != .idle);
        self.phase = next_phase;
        self.persist_save_transcript = self.persist_save_transcript or tr;
        self.persist_save_last_good = self.persist_save_last_good or lg;
        self.persist_save_meta = self.persist_save_meta or meta;
        std.debug.assert(self.persist_save_transcript or self.persist_save_meta);
        std.debug.assert(!self.persist_save_last_good or self.persist_save_transcript);
        std.debug.assert(!self.persist_save_transcript or self.persist_save_meta);
    }

    fn setFinishSummary(self: *Session, s: []const u8) !void {
        const dup = try self.gpa.dupe(u8, s);
        if (self.finish_summary.len > 0) self.gpa.free(self.finish_summary);
        self.finish_summary = dup;
    }

    fn finishWith(self: *Session, st: SessionStatus, summary: []const u8, now_ms: i64) !void {
        std.debug.assert(st != .idle and st != .running);
        self.clearActiveRequest();
        self.clearPendingCalls();
        self.compaction.reset(self.gpa);
        self.status = st;
        try self.setFinishSummary(summary);
        {
            var aa = std.heap.ArenaAllocator.init(self.gpa);
            defer aa.deinit();
            var jo: json_util.ObjectMap = .empty;
            try json_util.putString(aa.allocator(), &jo, "status", st.toString());
            try json_util.putString(aa.allocator(), &jo, "summary", summary[0..prompt_mod.utf8FloorBoundary(summary, 2000)]);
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

    pub fn appendJournal(self: *Session, now_ms: i64, kind: []const u8, fields_json_obj: []const u8) !void {
        const line = try events.formatJournalLine(self.gpa, now_ms, self.meta.turn, kind, fields_json_obj);
        errdefer self.gpa.free(line);
        try self.pending_journal.append(self.gpa, line);
    }

    fn appendJournalError(self: *Session, now_ms: i64, kind: []const u8, err_text: []const u8) !void {
        const line = try events.formatJournalErrorLine(self.gpa, now_ms, self.meta.turn, kind, err_text);
        errdefer self.gpa.free(line);
        try self.pending_journal.append(self.gpa, line);
    }

    fn providerUser(self: *const Session, allocator: Allocator, parts: []const Value) !Value {
        return provider_dispatch.user(self.cfg.provider, allocator, parts);
    }

    pub fn providerAddNote(self: *Session, text: []const u8) !void {
        try provider_dispatch.addNote(self.cfg.provider, &self.transcript, self.cfg.model, text);
    }

    fn providerAppendToolResult(self: *Session, call_id: []const u8, output: []const u8, is_error: bool) !void {
        try provider_dispatch.appendToolResult(self.cfg.provider, &self.transcript, call_id, output, is_error);
    }

    fn providerDigest(self: *const Session, resp: *const pmod.ModelResponse, keep_reasoning: bool) !pmod.DigestResult {
        return provider_dispatch.digest(self.cfg.provider, self.gpa, resp, keep_reasoning);
    }

    fn providerOpenCalls(self: *const Session, allocator: Allocator) ![][]u8 {
        return provider_dispatch.openCalls(self.cfg.provider, allocator, self.transcript.items.items);
    }

    fn providerPairCalls(self: *Session, text: []const u8) !usize {
        return provider_dispatch.pairCalls(self.cfg.provider, &self.transcript, text);
    }

    fn providerStripImages(self: *Session) !usize {
        return provider_dispatch.stripImages(self.cfg.provider, &self.transcript);
    }

    fn providerStripReasoning(self: *Session) !usize {
        return provider_dispatch.stripReasoning(self.cfg.provider, &self.transcript);
    }

    pub fn serializeMetaJson(self: *const Session, allocator: Allocator, now_ms: i64) ![]u8 {
        var aa = std.heap.ArenaAllocator.init(allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var m: json_util.ObjectMap = .empty;
        try json_util.putInt(a, &m, "turn", clampI64(self.meta.turn));
        try json_util.putFloat(a, &m, "t0", @as(f64, @floatFromInt(self.meta.t0_ms)) / 1000.0);
        try json_util.putFloat(a, &m, "elapsed_s", meter.round1(@as(f64, @floatFromInt(@max(@as(i64, 0), now_ms - self.meta.t0_ms))) / 1000.0));
        try json_util.putString(a, &m, "status", self.status.toString());
        if (self.finish_summary.len > 0) {
            try json_util.putString(a, &m, "finish_summary", self.finish_summary);
        } else {
            try json_util.putValue(a, &m, "finish_summary", .null);
        }
        try self.meta.putUsageFields(a, &m);
        try json_util.putInt(a, &m, "last_context_tokens", clampI64(self.meta.last_context_tokens));
        if (self.meta.last_cached_tokens) |lct| {
            try json_util.putInt(a, &m, "last_cached_tokens", clampI64(lct));
        }
        try json_util.putFloat(a, &m, "model_latency_s", self.meta.model_latency_s);
        try json_util.putInt(a, &m, "throttle_waits", clampI64(self.meta.throttle_waits));
        try json_util.putFloat(a, &m, "throttle_wait_s", self.meta.throttle_wait_s);
        try json_util.putInt(a, &m, "bash_calls", clampI64(self.meta.bash_calls));
        try json_util.putInt(a, &m, "transcript_edits", clampI64(self.meta.transcript_edits));
        try json_util.putBool(a, &m, "transcript_edit_pending", self.transcript.edited_pending);
        try json_util.putBool(a, &m, "compacted_pending", self.transcript.compacted_pending);
        if (self.transcript.has_saved_sha) {
            try json_util.putString(a, &m, "transcript_sha", &self.transcript.saved_sha);
        } else {
            try json_util.putString(a, &m, "transcript_sha", "");
        }
        try json_util.putString(a, &m, "session_id", self.cfg.session_id);
        try json_util.putString(a, &m, "auth", self.cfg.auth_kind);
        try json_util.putString(a, &m, "version", root.version);

        const body = try json_util.stringifyPretty(allocator, Value{ .object = m });
        defer allocator.free(body);
        const with_nl = try allocator.alloc(u8, body.len + 1);
        @memcpy(with_nl[0..body.len], body);
        with_nl[body.len] = '\n';
        return with_nl;
    }

    /// Restores persisted `meta.json` counters and pending rollback flags (`transcript_edit_pending`,
    /// `compacted_pending`) onto `self` during cold session resume.
    pub fn restoreMetaJson(self: *Session, pm: Value) void {
        if (pm != .object) return;
        if (json_util.getInt(pm, "turn")) |v| self.meta.turn = @intCast(@max(0, v));
        if (json_util.getFloat(pm, "t0")) |v| {
            const ms = v * 1000.0;
            if (std.math.isFinite(ms) and
                ms >= @as(f64, @floatFromInt(std.math.minInt(i64))) and
                ms < @as(f64, @floatFromInt(std.math.maxInt(i64))))
            {
                self.meta.t0_ms = @intFromFloat(ms);
            }
        }
        if (json_util.getInt(pm, "model_calls")) |v| self.meta.model_calls = @intCast(@max(0, v));
        if (json_util.getInt(pm, "input_tokens")) |v| self.meta.input_tokens = @intCast(@max(0, v));
        if (json_util.getInt(pm, "cached_tokens")) |v| self.meta.cached_tokens = @intCast(@max(0, v));
        if (json_util.getInt(pm, "cache_write_tokens")) |v| self.meta.cache_write_tokens = @intCast(@max(0, v));
        if (json_util.getInt(pm, "output_tokens")) |v| self.meta.output_tokens = @intCast(@max(0, v));
        if (json_util.getInt(pm, "reasoning_tokens")) |v| self.meta.reasoning_tokens = @intCast(@max(0, v));
        self.meta.cost = if (json_util.getFloat(pm, "cost_usd")) |v|
            if (std.math.isFinite(v) and v >= 0) .{ .known = v } else .unknown
        else if (pm.object.contains("cost_usd") or self.meta.model_calls > 0 or self.transcript.items.items.len > 0)
            .unknown
        else
            .uninitialized;
        if (json_util.getInt(pm, "last_context_tokens")) |v| self.meta.last_context_tokens = @intCast(@max(0, v));
        if (json_util.getInt(pm, "last_cached_tokens")) |v| {
            if (v >= 0) self.meta.last_cached_tokens = @intCast(v);
        }
        if (json_util.getFloat(pm, "model_latency_s")) |v| self.meta.model_latency_s = v;
        if (json_util.getInt(pm, "throttle_waits")) |v| self.meta.throttle_waits = @intCast(@max(0, v));
        if (json_util.getFloat(pm, "throttle_wait_s")) |v| self.meta.throttle_wait_s = v;
        if (json_util.getInt(pm, "tool_calls")) |v| self.meta.tool_calls = @intCast(@max(0, v));
        if (json_util.getInt(pm, "bash_calls")) |v| self.meta.bash_calls = @intCast(@max(0, v));
        if (json_util.getInt(pm, "transcript_edits")) |v| self.meta.transcript_edits = @intCast(@max(0, v));
        if (json_util.getBool(pm, "transcript_edit_pending")) |v| self.transcript.edited_pending = v;
        if (json_util.getBool(pm, "compacted_pending")) |v| self.transcript.compacted_pending = v;
    }
};

test {
    _ = config;
    _ = events;
    _ = provider_dispatch;
    _ = @import("harness_test.zig");
}
