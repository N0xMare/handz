const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const meter = @import("../meter.zig");
const prompt_mod = @import("../prompt.zig");
const compaction_mod = @import("../compaction.zig");
const pmod = @import("../providers/mod.zig");

pub const Value = json_util.Value;
pub const AccountMapping = meter.AccountMapping;
pub const ToolSpec = prompt_mod.ToolSpec;
pub const ToolsMode = prompt_mod.ToolsMode;
pub const MAX_CUSTOM_TOOLS = prompt_mod.MAX_CUSTOM_TOOLS;
pub const MAX_RETRY_BASE_MS: i64 = 3_600_000;

pub const AuthMode = enum {
    auto,
    chatgpt,
    grok,
    codex,
    claude,
    api_key,
    none,

    pub fn fromString(s: []const u8) AuthMode {
        if (std.ascii.eqlIgnoreCase(s, "chatgpt")) return .chatgpt;
        if (std.ascii.eqlIgnoreCase(s, "grok")) return .grok;
        if (std.ascii.eqlIgnoreCase(s, "codex")) return .codex;
        if (std.ascii.eqlIgnoreCase(s, "claude")) return .claude;
        if (std.ascii.eqlIgnoreCase(s, "api_key")) return .api_key;
        if (std.ascii.eqlIgnoreCase(s, "none")) return .none;
        return .auto;
    }

    pub fn toString(self: AuthMode) []const u8 {
        return switch (self) {
            .auto => "auto",
            .chatgpt => "chatgpt",
            .grok => "grok",
            .codex => "codex",
            .claude => "claude",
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

pub const ConfigError = Allocator.Error || error{
    UnknownProvider,
    InvalidCompactionConfig,
    InvalidToolsConfig,
};

pub const SessionConfig = struct {
    provider: pmod.ProviderKind = pmod.defaultEnabledProvider(),
    model: []const u8 = "gpt-6.2-sol",
    api_base: []const u8 = "",
    api_key_env: ?[]const u8 = null,
    auth_mode: AuthMode = .auto,
    stream: bool = true,
    is_chatgpt_plan: bool = false,
    is_grok_plan: bool = false,
    is_codex_plan: bool = false,
    is_claude_plan: bool = false,
    chatgpt_account_id: ?[]const u8 = null,
    claude_account_uuid: ?[]const u8 = null,
    claude_device_id: ?[]const u8 = null,
    grok_client_version: ?[]const u8 = null,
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
    shell_mode: prompt_mod.ShellMode = .fast,
    tool_output_max_chars: usize = 24_000,
    raw_output: bool = false,
    ephemeral: bool = false,
    log_dir: ?[]const u8 = null,
    status_line: bool = true,
    max_turns: ?u64 = 1000,
    max_turns_explicit: bool = false,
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
    /// Optional explicit system prompt override (takes precedence over `prompt_template` when non-null,
    /// including `""` for an empty system prompt; JSON key `"system_prompt"`).
    system_prompt: ?[]const u8 = null,
    /// `null` = built-in single `bash` tool (default, 100% byte-identical).
    /// `&.{}` = zero tools (text-only replies).
    /// non-empty = custom tools dispatched via `.tool_exec`.
    tools: ?[]const prompt_mod.ToolSpec = null,
    user_agent: []const u8 = pmod.default_user_agent,
    accounts: []const meter.AccountMapping = &.{},
    extra_headers: []const pmod.Header = &.{},
    token: ?[]const u8 = null,
    auth_kind: []const u8 = "none",
    retry_delay_base_ms: u64 = 200,
    connection_retry_base_ms: u64 = 5000,
    /// Optional image materializer hook for local image paths.
    image_loader_ctx: ?*anyopaque = null,
    image_loader_fn: ?*const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8) pmod.ImageLoadResult = null,
    /// When true (and calltrace is disabled), skips building unused HTTP `body_json` on
    /// `BuiltRequest` while still populating `wire_items`, `wire_digests`, `stable_prefix_count`,
    /// `tools_json`, and `system_prompt` (for `EnginePlugin` and WebSocket hosts).
    skip_body_json: bool = false,
    /// True when requests are served in-process by a local `EnginePlugin` rather than a billed API.
    is_engine_plugin: bool = false,

    pub fn requestExtra(self: *const SessionConfig, arena: Allocator) Allocator.Error!?Value {
        const json = self.request_extra_json orelse return null;
        const extra = json_util.parseLeaky(arena, json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return if (extra == .object) extra else null;
    }

    pub fn effectiveApiBase(self: *const SessionConfig) []const u8 {
        return if (self.api_base.len > 0) self.api_base else self.provider.defaultApiBase();
    }

    pub fn effectiveApiKeyEnv(self: *const SessionConfig) []const u8 {
        if (self.api_key_env) |k| {
            if (k.len > 0) return k;
        }
        return self.provider.defaultApiKeyEnv();
    }

    pub fn toolsMode(self: *const SessionConfig) prompt_mod.ToolsMode {
        const specs = self.tools orelse return .default_bash;
        return if (specs.len == 0) .none else .custom;
    }

    pub fn hasBuiltinBashTool(self: *const SessionConfig) bool {
        const specs = self.tools orelse return true;
        for (specs) |spec| {
            if (spec.is_builtin_bash) return true;
        }
        return false;
    }
};

fn nonNegFiniteFloat(val: Value, key: []const u8) ?f64 {
    const f = json_util.getFloat(val, key) orelse return null;
    if (!std.math.isFinite(f) or f < 0.0) return null;
    return f;
}

fn parseRateTier(val: Value, scale: f64) meter.RateTier {
    const inp = (nonNegFiniteFloat(val, "input") orelse 0.0) * scale;
    const cached = (nonNegFiniteFloat(val, "cached_input") orelse 0.0) * scale;
    const write = if (nonNegFiniteFloat(val, "cache_write")) |w| w * scale else inp;
    const outp = (nonNegFiniteFloat(val, "output") orelse 0.0) * scale;
    return .{
        .input = inp,
        .cached_input = cached,
        .cache_write = write,
        .output = outp,
    };
}

fn parsePricingObject(val: Value, scale: f64) ?meter.ModelPricing {
    if (val != .object) return null;
    const std_tier = parseRateTier(val, scale);
    const long_tier: ?meter.RateTier = if (val.object.get("long")) |lv|
        (if (lv == .object) parseRateTier(lv, scale) else null)
    else
        null;
    const long_above: u64 = if (json_util.getInt(val, "long_above")) |la|
        (if (la > 0) @intCast(la) else meter.LONG_CONTEXT_ABOVE)
    else
        meter.LONG_CONTEXT_ABOVE;
    return .{
        .standard = std_tier,
        .long = long_tier,
        .long_above = long_above,
    };
}

fn applyOptStringField(aa: Allocator, obj: json_util.ObjectMap, key: []const u8, dst: *?[]const u8) Allocator.Error!void {
    const v = obj.get(key) orelse return;
    switch (v) {
        .string => |s| dst.* = try aa.dupe(u8, s),
        .null => dst.* = null,
        else => {},
    }
}

/// Applies JSON configuration fields onto `cfg`, duplicating owned slices/tables into `aa`.
/// Shared by both the C/WASM ABI (`abi.zig`) and native CLI config loading (`runner.zig`).
///
/// Pricing override keys:
/// - `"pricing"` / `"pricing_per_million"`: USD per 1M tokens (divided by `1e6`, matching `docs/user-guide.md`).
/// - `"pricing_per_token"`: raw USD per token (backwards compatibility).
pub fn applySessionConfigJson(aa: Allocator, cfg: *SessionConfig, val: Value) ConfigError!void {
    if (val != .object) return;
    const obj = val.object;

    if (obj.get("provider")) |pv| {
        if (pv != .string) return error.UnknownProvider;
        cfg.provider = pmod.ProviderKind.fromString(pv.string) orelse return error.UnknownProvider;
    }
    if (json_util.getString(val, "model")) |s| cfg.model = try aa.dupe(u8, s);
    if (json_util.getString(val, "api_base")) |s| cfg.api_base = try aa.dupe(u8, s);
    try applyOptStringField(aa, obj, "api_key_env", &cfg.api_key_env);
    try applyOptStringField(aa, obj, "token", &cfg.token);

    if (json_util.getString(val, "auth") orelse json_util.getString(val, "auth_mode")) |s| {
        cfg.auth_mode = AuthMode.fromString(s);
    }
    if (json_util.getString(val, "auth_kind")) |s| cfg.auth_kind = try aa.dupe(u8, s);

    if (json_util.getBool(val, "stream")) |b| cfg.stream = b;
    if (json_util.getBool(val, "is_chatgpt_plan")) |b| cfg.is_chatgpt_plan = b;
    if (json_util.getBool(val, "is_grok_plan")) |b| cfg.is_grok_plan = b;
    if (json_util.getBool(val, "is_codex_plan")) |b| cfg.is_codex_plan = b;
    if (json_util.getBool(val, "is_claude_plan")) |b| cfg.is_claude_plan = b;
    try applyOptStringField(aa, obj, "chatgpt_account_id", &cfg.chatgpt_account_id);
    try applyOptStringField(aa, obj, "claude_account_uuid", &cfg.claude_account_uuid);
    try applyOptStringField(aa, obj, "claude_device_id", &cfg.claude_device_id);
    if (json_util.getBool(val, "is_engine_plugin")) |b| cfg.is_engine_plugin = b;
    try applyOptStringField(aa, obj, "grok_client_version", &cfg.grok_client_version);
    if (json_util.getBool(val, "prompt_cache_key")) |b| cfg.prompt_cache_key = b;

    if (obj.contains("reasoning_effort")) {
        try applyOptStringField(aa, obj, "reasoning_effort", &cfg.reasoning_effort);
    } else if (obj.contains("effort")) {
        try applyOptStringField(aa, obj, "effort", &cfg.reasoning_effort);
    }
    try applyOptStringField(aa, obj, "reasoning_summary", &cfg.reasoning_summary);
    try applyOptStringField(aa, obj, "service_tier", &cfg.service_tier);
    try applyOptStringField(aa, obj, "speed", &cfg.speed);

    if (json_util.getString(val, "ws_mode")) |s| {
        cfg.ws_mode = WsMode.fromString(s);
    } else if (json_util.getBool(val, "ws_mode")) |b| {
        cfg.ws_mode = if (b) .on else .off;
    }

    if (json_util.getBool(val, "progress_updates")) |b| cfg.progress_updates = b;
    if (obj.get("max_output_tokens")) |mot_v| {
        if (mot_v == .null) {
            cfg.max_output_tokens = null;
        } else if (json_util.getInt(val, "max_output_tokens")) |i| {
            if (i > 0) cfg.max_output_tokens = @intCast(i);
        }
    }
    if (json_util.getBool(val, "parallel_tool_calls")) |b| cfg.parallel_tool_calls = b;
    if (json_util.getBool(val, "keep_reasoning_items")) |b| cfg.keep_reasoning_items = b;
    if (json_util.getString(val, "workdir")) |s| cfg.workdir = try aa.dupe(u8, s);

    if (json_util.getInt(val, "bash_timeout_s")) |i| {
        if (i > 0 and i <= 86_400) {
            cfg.bash_timeout_s = @intCast(i);
        }
    }
    if (json_util.getString(val, "shell_mode")) |s| cfg.shell_mode = prompt_mod.ShellMode.fromString(s);

    if (json_util.getInt(val, "tool_output_max_chars")) |i| {
        if (i >= 0 and @as(u64, @intCast(i)) <= std.math.maxInt(usize)) {
            cfg.tool_output_max_chars = @intCast(i);
        }
    }
    if (json_util.getBool(val, "raw_output")) |b| cfg.raw_output = b;
    if (json_util.getBool(val, "ephemeral")) |b| cfg.ephemeral = b;
    if (obj.get("log_dir")) |ldv| {
        switch (ldv) {
            .string => |s| cfg.log_dir = if (s.len > 0) try aa.dupe(u8, s) else null,
            .null => cfg.log_dir = null,
            else => {},
        }
    }
    if (json_util.getBool(val, "status_line")) |b| cfg.status_line = b;

    if (obj.get("max_turns")) |mtv| {
        switch (mtv) {
            .null => {
                cfg.max_turns = null;
                cfg.max_turns_explicit = true;
            },
            .integer => |i| {
                cfg.max_turns = if (i > 0) @intCast(i) else null;
                cfg.max_turns_explicit = true;
            },
            .float => {
                if (json_util.getInt(val, "max_turns")) |i| {
                    cfg.max_turns = if (i > 0) @intCast(i) else null;
                    cfg.max_turns_explicit = true;
                }
            },
            else => {},
        }
    }
    if (json_util.getBool(val, "max_turns_explicit")) |b| cfg.max_turns_explicit = b;

    if (obj.get("max_cost_usd")) |mcv| {
        if (mcv == .null) {
            cfg.max_cost_usd = null;
        } else if (json_util.getFloat(val, "max_cost_usd")) |f| {
            if (std.math.isFinite(f) and f > 0.0) cfg.max_cost_usd = f;
        }
    }

    if (obj.get("pricing_per_token")) |pv| {
        if (parsePricingObject(pv, 1.0)) |p| cfg.pricing_override = p;
    }
    if (obj.get("pricing_per_million")) |pv| {
        if (parsePricingObject(pv, 1.0 / 1_000_000.0)) |p| cfg.pricing_override = p;
    }
    if (obj.get("pricing")) |pv| {
        if (parsePricingObject(pv, 1.0 / 1_000_000.0)) |p| cfg.pricing_override = p;
    }

    if (obj.get("context_window")) |cwv| {
        if (cwv == .null) {
            cfg.context_window = null;
        } else if (json_util.getInt(val, "context_window")) |i| {
            if (i > 0) cfg.context_window = @intCast(i);
        }
    }

    if (json_util.getString(val, "send_reasoning")) |s| {
        cfg.send_reasoning = pmod.SendReasoningMode.fromString(s);
    } else if (json_util.getBool(val, "send_reasoning")) |b| {
        cfg.send_reasoning = if (b) .on else .off;
    }

    if (json_util.getString(val, "mid_turn_steering")) |s| {
        cfg.mid_turn_steering = pmod.MidTurnSteering.fromString(s);
    } else if (json_util.getBool(val, "mid_turn_steering")) |b| {
        cfg.mid_turn_steering = if (b) .on else .off;
    }

    if (obj.get("retry_budget_s")) |rbv| {
        if (rbv == .null) {
            cfg.retry_budget_s = null;
        } else if (json_util.getFloat(val, "retry_budget_s")) |f| {
            if (std.math.isFinite(f) and f >= 0.0) cfg.retry_budget_s = f;
        }
    }

    if (json_util.getInt(val, "request_max_retries")) |i| {
        if (i >= 0) {
            cfg.request_max_retries = @intCast(@min(@as(u64, @intCast(i)), std.math.maxInt(u32)));
        }
    }
    if (json_util.getInt(val, "stream_max_retries")) |i| {
        if (i >= 0) {
            cfg.stream_max_retries = @intCast(@min(@as(u64, @intCast(i)), std.math.maxInt(u32)));
        }
    }
    if (json_util.getBool(val, "unbounded_connection_retries")) |b| cfg.unbounded_connection_retries = b;
    if (json_util.getInt(val, "stream_idle_timeout_ms")) |i| {
        if (i > 0) cfg.stream_idle_timeout_ms = @intCast(i);
    }
    if (json_util.getBool(val, "interactive")) |b| cfg.interactive = b;
    if (json_util.getBool(val, "steerable")) |b| cfg.steerable = b;
    if (json_util.getString(val, "transcript_path")) |s| cfg.transcript_path = try aa.dupe(u8, s);
    if (json_util.getString(val, "user_name")) |s| cfg.user_name = try aa.dupe(u8, s);
    if (json_util.getString(val, "session_id")) |s| cfg.session_id = try aa.dupe(u8, s);
    if (json_util.getString(val, "prompt_template")) |s| cfg.prompt_template = try aa.dupe(u8, s);
    try applyOptStringField(aa, obj, "system_prompt", &cfg.system_prompt);
    if (json_util.getString(val, "user_agent")) |s| cfg.user_agent = try aa.dupe(u8, s);

    if (json_util.getInt(val, "retry_delay_base_ms")) |i| {
        if (i >= 0) {
            cfg.retry_delay_base_ms = @intCast(std.math.clamp(i, @as(i64, 1), MAX_RETRY_BASE_MS));
        }
    }
    if (json_util.getInt(val, "connection_retry_base_ms")) |i| {
        if (i >= 0) {
            cfg.connection_retry_base_ms = @intCast(std.math.clamp(i, @as(i64, 1), MAX_RETRY_BASE_MS));
        }
    }

    if (obj.get("accounts")) |av| {
        if (av == .object) {
            var accs: std.ArrayList(meter.AccountMapping) = .empty;
            try accs.ensureTotalCapacity(aa, av.object.count());
            var it = av.object.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* == .string) {
                    try accs.append(aa, .{
                        .prefix = try aa.dupe(u8, e.key_ptr.*),
                        .account = try aa.dupe(u8, e.value_ptr.string),
                    });
                }
            }
            cfg.accounts = accs.items;
        }
    }

    if (obj.get("extra_headers")) |hv| {
        if (hv == .object) {
            var hdrs: std.ArrayList(pmod.Header) = .empty;
            try hdrs.ensureTotalCapacity(aa, hv.object.count());
            var it = hv.object.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* == .string) {
                    try hdrs.append(aa, .{
                        .name = try aa.dupe(u8, e.key_ptr.*),
                        .value = try aa.dupe(u8, e.value_ptr.string),
                    });
                }
            }
            cfg.extra_headers = hdrs.items;
        }
    }

    if (obj.get("request_extra")) |re| {
        if (re == .null) {
            cfg.request_extra_json = null;
        } else if (re == .object) {
            cfg.request_extra_json = try json_util.stringify(aa, re);
        }
    }

    if (obj.get("compaction")) |comp_v| {
        if (comp_v != .null) {
            cfg.compaction = try compaction_mod.parseSettings(comp_v, cfg.provider.toString(), cfg.model);
        }
    }

    if (obj.get("tools")) |tv| {
        try applyToolsConfigJson(aa, cfg, tv);
    }
}

fn applyToolsConfigJson(aa: Allocator, cfg: *SessionConfig, tv: Value) ConfigError!void {
    switch (tv) {
        .null => {
            cfg.tools = null;
            return;
        },
        .array => |arr| {
            if (arr.items.len > prompt_mod.MAX_CUSTOM_TOOLS) return error.InvalidToolsConfig;
            if (arr.items.len == 0) {
                cfg.tools = &.{};
                return;
            }
            var specs: std.ArrayList(prompt_mod.ToolSpec) = .empty;
            try specs.ensureTotalCapacity(aa, arr.items.len);
            for (arr.items) |entry| {
                if (entry != .object) return error.InvalidToolsConfig;
                const name_v = entry.object.get("name") orelse return error.InvalidToolsConfig;
                if (name_v != .string) return error.InvalidToolsConfig;

                const desc: []const u8 = if (entry.object.get("description")) |dv| switch (dv) {
                    .string => |s| try aa.dupe(u8, s),
                    .null => "",
                    else => return error.InvalidToolsConfig,
                } else "";

                const params_json: []const u8 = if (entry.object.get("parameters")) |pv| switch (pv) {
                    .object => blk: {
                        if (json_util.exceedsMaxDepth(pv, json_util.MAX_JSON_DEPTH)) return error.InvalidToolsConfig;
                        if (pv.object.get("type")) |type_v| {
                            if (type_v != .string or !std.mem.eql(u8, type_v.string, "object")) {
                                return error.InvalidToolsConfig;
                            }
                        }
                        break :blk try json_util.stringify(aa, pv);
                    },
                    .null => "",
                    else => return error.InvalidToolsConfig,
                } else if (entry.object.get("parameters_json")) |pjv| switch (pjv) {
                    .string => |s| try aa.dupe(u8, s),
                    .null => "",
                    else => return error.InvalidToolsConfig,
                } else "";

                specs.appendAssumeCapacity(.{
                    .name = try aa.dupe(u8, name_v.string),
                    .description = desc,
                    .parameters_json = params_json,
                    .is_builtin_bash = false,
                });
            }
            prompt_mod.validateToolSpecs(specs.items) catch return error.InvalidToolsConfig;
            cfg.tools = specs.items;
        },
        else => return error.InvalidToolsConfig,
    }
}

test "applySessionConfigJson: full schema, bool/string modes, pricing per million & per token, max_turns_explicit" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    {
        var cfg = SessionConfig{};
        try std.testing.expectEqualStrings("gpt-6.2-sol", cfg.model);
        const doc = try json_util.parseLeaky(aa,
            \\{
            \\  "model": "qwen3.8-max",
            \\  "api_base": "https://example.invalid/v1",
            \\  "api_key_env": null,
            \\  "reasoning_effort": "medium",
            \\  "send_reasoning": false,
            \\  "mid_turn_steering": true,
            \\  "ws_mode": false,
            \\  "max_turns": 25,
            \\  "tool_output_max_chars": 0,
            \\  "raw_output": true,
            \\  "ephemeral": true,
            \\  "log_dir": "/tmp/hz-log",
            \\  "retry_delay_base_ms": 0,
            \\  "connection_retry_base_ms": 999999999,
            \\  "pricing": {"input": 0.35, "cached_input": 0.10, "output": 0.75, "long": {"input": 0.70, "cached_input": 0.20, "cache_write": 0.90, "output": 1.50}, "long_above": 200000},
            \\  "accounts": {"gw-": "team-a"},
            \\  "extra_headers": {"X-Custom": "42"},
            \\  "request_extra": {"temperature": 0.1},
            \\  "compaction": {"mode": "mask_only", "mask_min_chars": 512}
            \\}
        );
        try applySessionConfigJson(aa, &cfg, doc);

        try std.testing.expectEqualStrings("qwen3.8-max", cfg.model);
        try std.testing.expect(cfg.api_key_env == null);
        try std.testing.expectEqual(pmod.SendReasoningMode.off, cfg.send_reasoning);
        try std.testing.expectEqual(pmod.MidTurnSteering.on, cfg.mid_turn_steering);
        try std.testing.expectEqual(WsMode.off, cfg.ws_mode);
        try std.testing.expectEqual(@as(?u64, 25), cfg.max_turns);
        try std.testing.expect(cfg.max_turns_explicit);
        try std.testing.expectEqual(@as(usize, 0), cfg.tool_output_max_chars);
        try std.testing.expect(cfg.raw_output);
        try std.testing.expect(cfg.ephemeral);
        try std.testing.expectEqualStrings("/tmp/hz-log", cfg.log_dir.?);
        try std.testing.expectEqual(@as(u64, 1), cfg.retry_delay_base_ms);
        try std.testing.expectEqual(@as(u64, MAX_RETRY_BASE_MS), cfg.connection_retry_base_ms);
        try std.testing.expectEqual(@as(usize, 1), cfg.accounts.len);
        try std.testing.expectEqualStrings("gw-", cfg.accounts[0].prefix);
        try std.testing.expectEqualStrings("team-a", cfg.accounts[0].account);
        try std.testing.expectEqual(@as(usize, 1), cfg.extra_headers.len);
        try std.testing.expectEqualStrings("X-Custom", cfg.extra_headers[0].name);
        try std.testing.expectEqualStrings("42", cfg.extra_headers[0].value);
        try std.testing.expectEqualStrings("{\"temperature\":0.1}", cfg.request_extra_json.?);
        try std.testing.expectEqual(compaction_mod.CompactionMode.mask_only, cfg.compaction.mode);
        try std.testing.expectEqual(@as(usize, 512), cfg.compaction.mask_min_chars);

        const p = cfg.pricing_override.?;
        try std.testing.expectApproxEqAbs(@as(f64, 0.35e-6), p.standard.input, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 0.10e-6), p.standard.cached_input, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 0.35e-6), p.standard.cache_write, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 0.75e-6), p.standard.output, 1e-12);
        try std.testing.expectEqual(@as(u64, 200_000), p.long_above);
        const lp = p.long.?;
        try std.testing.expectApproxEqAbs(@as(f64, 0.70e-6), lp.input, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 0.90e-6), lp.cache_write, 1e-12);
    }

    {
        var cfg = SessionConfig{};
        const doc = try json_util.parseLeaky(aa,
            \\{"max_turns": 500, "max_turns_explicit": false, "send_reasoning": "on", "mid_turn_steering": "off", "pricing_per_token": {"input": 2e-6, "cached_input": 5e-7, "output": 8e-6}}
        );
        try applySessionConfigJson(aa, &cfg, doc);
        try std.testing.expectEqual(@as(?u64, 500), cfg.max_turns);
        try std.testing.expect(!cfg.max_turns_explicit);
        try std.testing.expectEqual(pmod.SendReasoningMode.on, cfg.send_reasoning);
        try std.testing.expectEqual(pmod.MidTurnSteering.off, cfg.mid_turn_steering);
        const p = cfg.pricing_override.?;
        try std.testing.expectApproxEqAbs(@as(f64, 2e-6), p.standard.input, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 5e-7), p.standard.cached_input, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 2e-6), p.standard.cache_write, 1e-12);
        try std.testing.expectApproxEqAbs(@as(f64, 8e-6), p.standard.output, 1e-12);
    }

    {
        var cfg = SessionConfig{};
        try std.testing.expectEqualStrings("", cfg.api_base);
        try std.testing.expect(cfg.api_key_env == null);

        const ant_doc = try json_util.parseLeaky(aa, "{\"provider\":\"anthropic\",\"model\":\"claude-opus-5-5\"}");
        try applySessionConfigJson(aa, &cfg, ant_doc);
        try std.testing.expectEqual(pmod.ProviderKind.anthropic, cfg.provider);
        try std.testing.expectEqualStrings("https://api.anthropic.com", cfg.effectiveApiBase());
        try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", cfg.effectiveApiKeyEnv());

        const bad_prov = try json_util.parseLeaky(aa, "{\"provider\":\"bogus_provider\"}");
        try std.testing.expectError(error.UnknownProvider, applySessionConfigJson(aa, &cfg, bad_prov));

        const bad_comp = try json_util.parseLeaky(aa, "{\"compaction\":{\"mode\":\"typo\"}}");
        try std.testing.expectError(error.InvalidCompactionConfig, applySessionConfigJson(aa, &cfg, bad_comp));
    }

    {
        var cfg = SessionConfig{};
        try std.testing.expect(cfg.tools == null);
        try std.testing.expectEqual(ToolsMode.default_bash, cfg.toolsMode());
        try std.testing.expect(cfg.hasBuiltinBashTool());

        const custom_doc = try json_util.parseLeaky(aa,
            \\{
            \\  "system_prompt": "You are a weather bot.",
            \\  "tools": [
            \\    {"name": "get_weather", "description": "Fetch weather", "parameters": {"type": "object", "properties": {"city": {"type": "string"}}}},
            \\    {"name": "lookup_db", "parameters_json": "{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"integer\"}}}"}
            \\  ]
            \\}
        );
        try applySessionConfigJson(aa, &cfg, custom_doc);
        try std.testing.expectEqualStrings("You are a weather bot.", cfg.system_prompt.?);
        try std.testing.expectEqual(ToolsMode.custom, cfg.toolsMode());
        try std.testing.expect(!cfg.hasBuiltinBashTool());
        try std.testing.expectEqual(@as(usize, 2), cfg.tools.?.len);
        try std.testing.expectEqualStrings("get_weather", cfg.tools.?[0].name);
        try std.testing.expect(!cfg.tools.?[0].is_builtin_bash);
        try std.testing.expectEqualStrings("lookup_db", cfg.tools.?[1].name);

        const zero_doc = try json_util.parseLeaky(aa, "{\"tools\":[],\"system_prompt\":\"\"}");
        try applySessionConfigJson(aa, &cfg, zero_doc);
        try std.testing.expectEqual(ToolsMode.none, cfg.toolsMode());
        try std.testing.expectEqual(@as(usize, 0), cfg.tools.?.len);
        try std.testing.expectEqualStrings("", cfg.system_prompt.?);

        const reset_doc = try json_util.parseLeaky(aa, "{\"tools\":null,\"system_prompt\":null}");
        try applySessionConfigJson(aa, &cfg, reset_doc);
        try std.testing.expect(cfg.tools == null);
        try std.testing.expect(cfg.system_prompt == null);
        try std.testing.expectEqual(ToolsMode.default_bash, cfg.toolsMode());

        const bad_cases = [_][]const u8{
            "{\"tools\":\"bash\"}",
            "{\"tools\":[123]}",
            "{\"tools\":[{\"name\":\"bad.dot\"}]}",
            "{\"tools\":[{\"name\":\"dup\"},{\"name\":\"dup\"}]}",
            "{\"tools\":[{\"name\":\"ok\",\"parameters\":{\"type\":\"array\"}}]}",
            "{\"tools\":[{\"name\":\"ok\",\"parameters\":\"not-obj\"}]}",
            "{\"tools\":[{\"name\":\"ok\",\"parameters_json\":\"{bad\"}]}",
        };
        for (bad_cases) |raw| {
            const bad_doc = try json_util.parseLeaky(aa, raw);
            try std.testing.expectError(error.InvalidToolsConfig, applySessionConfigJson(aa, &cfg, bad_doc));
        }
    }

    {
        try std.testing.expectEqual(AuthMode.grok, AuthMode.fromString("grok"));
        try std.testing.expectEqual(AuthMode.grok, AuthMode.fromString("GROK"));
        try std.testing.expectEqualStrings("grok", AuthMode.grok.toString());
        try std.testing.expectEqual(AuthMode.codex, AuthMode.fromString("codex"));
        try std.testing.expectEqualStrings("codex", AuthMode.codex.toString());
        try std.testing.expectEqual(AuthMode.claude, AuthMode.fromString("claude"));
        try std.testing.expectEqualStrings("claude", AuthMode.claude.toString());

        var cfg = SessionConfig{};
        try std.testing.expect(!cfg.is_grok_plan);
        try std.testing.expect(cfg.grok_client_version == null);

        const grok_doc = try json_util.parseLeaky(aa,
            \\{"auth": "grok", "is_grok_plan": true, "grok_client_version": "1.0.200"}
        );
        try applySessionConfigJson(aa, &cfg, grok_doc);
        try std.testing.expectEqual(AuthMode.grok, cfg.auth_mode);
        try std.testing.expect(cfg.is_grok_plan);
        try std.testing.expectEqualStrings("1.0.200", cfg.grok_client_version.?);

        const clear_doc = try json_util.parseLeaky(aa, "{\"is_grok_plan\": false, \"grok_client_version\": null}");
        try applySessionConfigJson(aa, &cfg, clear_doc);
        try std.testing.expect(!cfg.is_grok_plan);
        try std.testing.expect(cfg.grok_client_version == null);
    }
}
