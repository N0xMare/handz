const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const meter = @import("../meter.zig");
const prompt = @import("../prompt.zig");
const transcript = @import("../transcript.zig");

const root = @import("../root.zig");

pub const Value = json_util.Value;
pub const default_user_agent = "handz/" ++ root.version;

pub const enabled_provider_count: u8 =
    @as(u8, @intFromBool(build_options.enable_responses)) +
    @as(u8, @intFromBool(build_options.enable_anthropic)) +
    @as(u8, @intFromBool(build_options.enable_chat));

pub fn defaultEnabledProvider() ProviderKind {
    if (comptime build_options.enable_responses) return .openai_responses;
    if (comptime build_options.enable_chat) return .openai_chat;
    if (comptime build_options.enable_anthropic) return .anthropic;
    return .openai_responses;
}

pub const ProviderKind = enum {
    openai_responses,
    anthropic,
    openai_chat,

    pub fn isEnabled(self: ProviderKind) bool {
        return switch (self) {
            .openai_responses => build_options.enable_responses,
            .anthropic => build_options.enable_anthropic,
            .openai_chat => build_options.enable_chat,
        };
    }

    pub fn fromString(s: []const u8) ?ProviderKind {
        if (std.mem.eql(u8, s, "openai-responses") or std.mem.eql(u8, s, "responses")) return .openai_responses;
        if (std.mem.eql(u8, s, "anthropic")) return .anthropic;
        if (std.mem.eql(u8, s, "openai-chat") or std.mem.eql(u8, s, "chat")) return .openai_chat;
        return null;
    }

    pub fn toString(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai_responses => "openai-responses",
            .anthropic => "anthropic",
            .openai_chat => "openai-chat",
        };
    }

    pub fn defaultApiBase(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai_responses => "https://api.openai.com/v1",
            .anthropic => "https://api.anthropic.com",
            .openai_chat => "",
        };
    }

    pub fn defaultApiKeyEnv(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai_responses => "OPENAI_API_KEY",
            .anthropic => "ANTHROPIC_API_KEY",
            .openai_chat => "OPENAI_API_KEY",
        };
    }

    pub fn formatName(self: ProviderKind) []const u8 {
        return switch (self) {
            .openai_responses => "OpenAI Responses",
            .anthropic => "Anthropic Messages",
            .openai_chat => "Chat Completions",
        };
    }
};

pub const Header = struct {
    name: []u8,
    value: []u8,

    pub fn deinit(self: Header, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

pub const ToolCall = struct {
    call_id: []u8,
    name: []u8,
    arguments: []u8,
    invalid: ?[]u8 = null,

    pub fn deinit(self: ToolCall, allocator: Allocator) void {
        allocator.free(self.call_id);
        allocator.free(self.name);
        allocator.free(self.arguments);
        if (self.invalid) |inv| allocator.free(inv);
    }
};

pub const ResponseStatus = enum {
    completed,
    incomplete,
};

pub const ModelResponse = struct {
    arena: std.heap.ArenaAllocator,
    output: Value,
    usage: meter.Usage = .{},
    model: ?[]const u8 = null,
    status: ResponseStatus = .completed,
    stop_reason: ?[]const u8 = null,
    incomplete_details: ?Value = null,
    refusal: ?Value = null,
    input_transformations: ?Value = null,
    steered: []const []const u8 = &.{},

    pub fn deinit(self: *ModelResponse) void {
        self.arena.deinit();
    }
};

pub const StreamEvent = struct {
    kind: []const u8,
    delta: ?[]const u8 = null,
    raw_json: ?[]const u8 = null,
};

pub const StreamCallback = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, ev: StreamEvent) anyerror!void,

    pub fn emit(self: StreamCallback, ev: StreamEvent) !void {
        try self.func(self.ctx, ev);
    }
};

pub const StreamError = error{
    StreamFailure,
    StreamInterrupted,
    InvalidJson,
    OutOfMemory,
};

pub const StreamFailureInfo = struct {
    code: ?[]u8 = null,
    body: []u8,
    retry_after_s: ?f64 = null,

    pub fn deinit(self: *StreamFailureInfo, allocator: Allocator) void {
        if (self.code) |c| allocator.free(c);
        allocator.free(self.body);
    }
};

pub const DigestResult = struct {
    arena: std.heap.ArenaAllocator,
    new_items: []Value,
    calls: []ToolCall,
    reply_text: []const u8,

    pub fn deinit(self: *DigestResult) void {
        self.arena.deinit();
    }
};

pub const SendReasoningMode = enum {
    auto,
    on,
    off,

    pub fn fromString(s: []const u8) SendReasoningMode {
        if (std.ascii.eqlIgnoreCase(s, "true") or std.ascii.eqlIgnoreCase(s, "on") or std.ascii.eqlIgnoreCase(s, "always")) return .on;
        if (std.ascii.eqlIgnoreCase(s, "false") or std.ascii.eqlIgnoreCase(s, "off") or std.ascii.eqlIgnoreCase(s, "never")) return .off;
        return .auto;
    }
};

pub const MidTurnSteering = enum {
    auto,
    on,
    off,

    pub fn fromString(s: []const u8) MidTurnSteering {
        if (std.ascii.eqlIgnoreCase(s, "true") or std.ascii.eqlIgnoreCase(s, "on")) return .on;
        if (std.ascii.eqlIgnoreCase(s, "false") or std.ascii.eqlIgnoreCase(s, "off")) return .off;
        return .auto;
    }
};

pub const RequestContext = struct {
    provider: ProviderKind,
    model: []const u8,
    api_base: []const u8,
    system_prompt: []const u8,
    tools_spec: Value, // Responses-shaped tools array
    items: []const Value,
    session_id: []const u8,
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
    max_output_tokens: ?u64 = null,
    parallel_tool_calls: bool = true,
    send_reasoning: SendReasoningMode = .auto,
    mid_turn_steering: MidTurnSteering = .auto,
    no_stream_options: bool = false,
    request_extra: ?Value = null,
    accounts: []const meter.AccountMapping = &.{},
    request_ends: []const usize = &.{},
    token: ?[]const u8 = null,
    user_agent: []const u8 = default_user_agent,
    extra_headers: []const Header = &.{},
    /// Optional hook for resolving local image paths (`{"type":"image","path":"..."}`, etc.) on the wire.
    /// Returns base64-encoded image bytes + media_type, or unavailable reason string if unreadable.
    image_loader_ctx: ?*anyopaque = null,
    image_loader_fn: ?*const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8) ImageLoadResult = null,
    /// Optional append-only per-item wire JSON cache owned by `Transcript`.
    /// When non-null, providers assemble `body_json` via linear memcpy without cloning historical DOM items.
    wire_cache: ?*transcript.WireCache = null,
    /// Optional pre-serialized provider-native `tools` JSON array (e.g. from `Session`'s `CachedToolsStats`),
    /// avoiding per-turn `convertTools` and double JSON stringification when `request_extra` does not override `tools`.
    cached_tools_json: ?[]const u8 = null,
    /// When true (and the `wire_cache` fast path is active), skips assembling the HTTP `body_json`
    /// string (leaving `BuiltRequest.body_json` empty) while still populating `trace_frame`,
    /// `wire_items`, `wire_digests`, `stable_prefix_count`, `tools_json`, and `system_prompt`
    /// for WebSocket and `EnginePlugin` paths.
    skip_body_json: bool = false,
};

pub const ImageLoadResult = union(enum) {
    ok: struct {
        media_type: []const u8,
        base64_data: []const u8,
        is_immutable_blob: bool = false,
    },
    unavailable: []const u8,
};

pub const BuiltRequest = struct {
    arena: std.heap.ArenaAllocator,
    url: []const u8,
    headers: []Header,
    body_json: []const u8,
    /// Unmarked body value for calltrace (`cache_points` recorded separately for Anthropic).
    /// May be `.null` when the zero-DOM `wire_cache` fast path is used, in which case `trace_frame`,
    /// `wire_items`, and `wire_digests` carry the equivalent pre-serialized trace data.
    trace_body: Value,
    trace_frame: Value = .null,
    wire_items: []const []const u8 = &.{},
    wire_digests: []const [32]u8 = &.{},
    /// Number of leading entries in `wire_items` satisfied directly from `WireCache` without
    /// recomputation (O(1) prefix-stability signal for `EnginePlugin` and WebSocket hosts).
    stable_prefix_count: usize = 0,
    /// Pre-serialized provider-native `tools` JSON array and final wire system prompt
    /// (owned by `arena`), allowing zero-reparse extraction by local `EnginePlugin` hosts.
    tools_json: ?[]const u8 = null,
    system_prompt: []const u8 = "",
    trace_key: []const u8,
    cache_points: []const usize,
    wire_message_count: usize,
    stream: bool,

    pub fn deinit(self: *BuiltRequest) void {
        self.arena.deinit();
    }
};

pub const DataUrl = struct {
    media_type: []const u8,
    base64_data: []const u8,
};

pub fn parseDataUrl(url: []const u8) ?DataUrl {
    if (!std.mem.startsWith(u8, url, "data:")) return null;
    const sep = std.mem.indexOf(u8, url, ";base64,") orelse return null;
    return .{
        .media_type = url[5..sep],
        .base64_data = url[sep + 8 ..],
    };
}

pub const EVICTED_PREFIX = "[output evicted from context;";

/// Provider-agnostic callback used during Stage-1 tool output masking to resolve a tool `call_id`
/// to its full on-disk output file path (if persisted).
pub const OutputPathLookup = struct {
    ctx: *const anyopaque = &empty_ctx,
    get: *const fn (ctx: *const anyopaque, call_id: []const u8) ?[]const u8 = emptyGet,

    const empty_ctx: u8 = 0;

    fn emptyGet(_: *const anyopaque, _: []const u8) ?[]const u8 {
        return null;
    }

    pub const none: OutputPathLookup = .{};

    pub fn lookup(self: OutputPathLookup, call_id: []const u8) ?[]const u8 {
        return self.get(self.ctx, call_id);
    }
};

pub fn formatEvictedOutput(allocator: Allocator, orig_chars: usize, output_path: ?[]const u8) Allocator.Error![]u8 {
    if (output_path) |p| {
        if (p.len > 0) {
            return std.fmt.allocPrint(allocator, "[output evicted from context; {d} chars — full output: {s}]", .{ orig_chars, p });
        }
    }
    return std.fmt.allocPrint(allocator, "[output evicted from context; {d} chars]", .{orig_chars});
}

pub fn extractRetryAfterMs(allocator: Allocator, body: []const u8) ?f64 {
    var parsed = json_util.parse(allocator, body) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const err_obj = if (parsed.value.object.get("error")) |e| (if (e == .object) e else parsed.value) else parsed.value;
    const ms = json_util.getFloat(err_obj, "retry_after_ms") orelse return null;
    if (!std.math.isFinite(ms)) return null;
    return @max(0.0, ms / 1000.0);
}

test "provider kind conversions and data url parsing" {
    try std.testing.expectEqual(ProviderKind.openai_responses, ProviderKind.fromString("openai-responses").?);
    try std.testing.expectEqual(ProviderKind.anthropic, ProviderKind.fromString("anthropic").?);
    try std.testing.expect(ProviderKind.fromString("claude") == null);
    try std.testing.expectEqual(ProviderKind.openai_chat, ProviderKind.fromString("openai-chat").?);

    const du = parseDataUrl("data:image/png;base64,QUJD").?;
    try std.testing.expectEqualStrings("image/png", du.media_type);
    try std.testing.expectEqualStrings("QUJD", du.base64_data);
    try std.testing.expect(parseDataUrl("https://example.com/a.png") == null);

    const gpa = std.testing.allocator;
    const with_path = try formatEvictedOutput(gpa, 4200, "/tmp/outputs/c1.txt");
    defer gpa.free(with_path);
    try std.testing.expectEqualStrings(
        "[output evicted from context; 4200 chars — full output: /tmp/outputs/c1.txt]",
        with_path,
    );
    try std.testing.expect(std.mem.startsWith(u8, with_path, EVICTED_PREFIX));

    const no_path = try formatEvictedOutput(gpa, 4200, null);
    defer gpa.free(no_path);
    try std.testing.expectEqualStrings("[output evicted from context; 4200 chars]", no_path);
    try std.testing.expect(OutputPathLookup.none.lookup("c1") == null);
}
