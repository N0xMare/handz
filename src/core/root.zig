const std = @import("std");
pub const build_options = @import("build_options");

pub const version = build_options.version;

pub const json_util = @import("json_util.zig");
pub const sse = @import("sse.zig");
pub const errors = @import("errors.zig");
pub const meter = @import("meter.zig");
pub const output = @import("output.zig");
pub const prompt = @import("prompt.zig");
pub const ToolSpec = prompt.ToolSpec;
pub const ToolsMode = prompt.ToolsMode;
pub const MAX_CUSTOM_TOOLS = prompt.MAX_CUSTOM_TOOLS;
pub const transcript = @import("transcript.zig");
pub const calltrace = @import("calltrace.zig");
pub const compaction = @import("compaction.zig");
pub const harness = @import("harness.zig");

pub const providers = struct {
    pub const mod = @import("providers/mod.zig");
    pub const common = @import("providers/common.zig");
    pub const responses = @import("providers/responses.zig");
    pub const anthropic = @import("providers/anthropic.zig");
    pub const claude_costume = if (build_options.enable_claude_oauth) @import("providers/claude_costume.zig") else struct {};
    pub const chat = @import("providers/chat.zig");
};

test {
    std.testing.refAllDecls(@This());
    _ = json_util;
    _ = sse;
    _ = errors;
    _ = meter;
    _ = output;
    _ = prompt;
    _ = transcript;
    _ = calltrace;
    _ = compaction;
    _ = harness;
    _ = providers.mod;
    _ = providers.common;
    if (comptime build_options.enable_responses) _ = providers.responses;
    if (comptime build_options.enable_anthropic) {
        _ = providers.anthropic;
        if (comptime build_options.enable_claude_oauth) _ = providers.claude_costume;
    }
    if (comptime build_options.enable_chat) _ = providers.chat;
}
