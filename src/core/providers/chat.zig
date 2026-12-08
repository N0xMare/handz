const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const sse = @import("../sse.zig");
const meter = @import("../meter.zig");
const transcript = @import("../transcript.zig");
const errors = @import("../errors.zig");
const mod = @import("mod.zig");
const common = @import("common.zig");

pub const Value = json_util.Value;

pub const IMAGE_NOT_SENT_MSG = "[harness] image not sent: missing or invalid image URL or source.";

const INTERLEAVED_HOSTS = [_][]const u8{
    "deepseek.com",
    "moonshot.ai",
    "moonshot.cn",
    "kimi.ai",
    "kimi.com",
    "bigmodel.cn",
    "z.ai",
    "minimax.io",
    "minimax.cn",
    "minimaxi.com",
    "aliyuncs.com",
    "qwencloud.com",
    "cerebras.ai",
};

const FILL_EMPTY_HOSTS = [_][]const u8{
    "deepseek.com",
    "moonshot.ai",
    "moonshot.cn",
    "kimi.ai",
    "kimi.com",
    "bigmodel.cn",
    "z.ai",
};

const MISTRAL_MODELS = [_][]const u8{
    "mistral",
    "codestral",
    "devstral",
    "ministral",
    "pixtral",
};

const REASONING_KEYS = [_][]const u8{
    "reasoning_content",
    "reasoning",
    "reasoning_details",
};

pub const ChatTarget = struct {
    host: []const u8,
    raw: []const u8,
    slug: []const u8,
};

pub const ReasoningPolicy = struct {
    send: bool,
    fill_empty: bool,
};

/// Extracts `(host, raw_model, slug)` from `api_base` and `model` for vendor-specific Chat Completions dispatch.
pub fn chatTarget(api_base: []const u8, model: []const u8) ChatTarget {
    const host = errors.urlHost(api_base);
    const after_slash = if (std.mem.lastIndexOfScalar(u8, model, '/')) |idx| model[idx + 1 ..] else model;
    const slug = if (std.mem.indexOfScalar(u8, after_slash, '@')) |idx| after_slash[0..idx] else after_slash;
    return .{ .host = host, .raw = model, .slug = slug };
}

const startsWithIgnoreCase = common.startsWithIgnoreCase;
const startsWithAnyIgnoreCase = common.startsWithAnyIgnoreCase;
const isTruthy = common.isTruthy;

fn hostMatchesSuffix(host: []const u8, suffix: []const u8) bool {
    if (host.len < suffix.len or suffix.len == 0) return false;
    if (!std.ascii.eqlIgnoreCase(host[host.len - suffix.len ..], suffix)) return false;
    return host.len == suffix.len or host[host.len - suffix.len - 1] == '.';
}

fn hostMatchesAnySuffix(host: []const u8, suffixes: []const []const u8) bool {
    for (suffixes) |s| {
        if (hostMatchesSuffix(host, s)) return true;
    }
    return false;
}

fn isReasoningKey(key: []const u8) bool {
    for (REASONING_KEYS) |rk| {
        if (std.mem.eql(u8, key, rk)) return true;
    }
    return false;
}

/// Deterministic ASCII matcher for models that preserve interleaved reasoning content:
/// `^(?:deepseek-(?:reasoner|r\d|v3\.2|v[4-9]|flash)|kimi-k[2-9]|glm-(?:4\.[5-9]|[5-9])|minimax-m[2-9]|qwen[3-9]|qwq)`
fn matchesInterleavedSlug(slug: []const u8) bool {
    if (startsWithIgnoreCase(slug, "deepseek-")) {
        const rest = slug["deepseek-".len..];
        if (startsWithIgnoreCase(rest, "reasoner")) return true;
        if (startsWithIgnoreCase(rest, "flash")) return true;
        if (startsWithIgnoreCase(rest, "v3.2")) return true;
        if (rest.len >= 2 and (rest[0] == 'r' or rest[0] == 'R') and std.ascii.isDigit(rest[1])) return true;
        if (rest.len >= 2 and (rest[0] == 'v' or rest[0] == 'V') and rest[1] >= '4' and rest[1] <= '9') return true;
        return false;
    }
    if (startsWithIgnoreCase(slug, "kimi-k")) {
        const rest = slug["kimi-k".len..];
        return rest.len >= 1 and rest[0] >= '2' and rest[0] <= '9';
    }
    if (startsWithIgnoreCase(slug, "glm-")) {
        const rest = slug["glm-".len..];
        if (rest.len >= 3 and rest[0] == '4' and rest[1] == '.' and rest[2] >= '5' and rest[2] <= '9') return true;
        if (rest.len >= 1 and rest[0] >= '5' and rest[0] <= '9') return true;
        return false;
    }
    if (startsWithIgnoreCase(slug, "minimax-m")) {
        const rest = slug["minimax-m".len..];
        return rest.len >= 1 and rest[0] >= '2' and rest[0] <= '9';
    }
    if (startsWithIgnoreCase(slug, "qwen")) {
        const after = slug["qwen".len..];
        const rest = if (after.len > 0 and after[0] == '-') after[1..] else after;
        return rest.len >= 1 and rest[0] >= '3' and rest[0] <= '9';
    }
    if (startsWithIgnoreCase(slug, "qwq")) return true;
    return false;
}

/// Deterministic ASCII matcher for models that require empty `reasoning_content` on tool-call turns:
/// `^(?:deepseek-(?:reasoner|r\d|v[4-9])|kimi-k[2-9]|glm-)`
fn matchesFillEmptySlug(slug: []const u8) bool {
    if (startsWithIgnoreCase(slug, "deepseek-")) {
        const rest = slug["deepseek-".len..];
        if (startsWithIgnoreCase(rest, "reasoner")) return true;
        if (rest.len >= 2 and (rest[0] == 'r' or rest[0] == 'R') and std.ascii.isDigit(rest[1])) return true;
        if (rest.len >= 2 and (rest[0] == 'v' or rest[0] == 'V') and rest[1] >= '4' and rest[1] <= '9') return true;
        return false;
    }
    if (startsWithIgnoreCase(slug, "kimi-k")) {
        const rest = slug["kimi-k".len..];
        return rest.len >= 1 and rest[0] >= '2' and rest[0] <= '9';
    }
    if (startsWithIgnoreCase(slug, "glm-")) return true;
    return false;
}

/// Determines `(send_reasoning, fill_empty_on_tool_calls)` for a Chat Completions host and model slug.
pub fn chatSendsReasoning(
    setting: mod.SendReasoningMode,
    host: []const u8,
    slug: []const u8,
    items: []const Value,
) ReasoningPolicy {
    if (setting == .off) {
        return .{ .send = false, .fill_empty = false };
    }
    const fill_empty = hostMatchesAnySuffix(host, &FILL_EMPTY_HOSTS) or
        matchesFillEmptySlug(slug);
    if (setting == .on) {
        return .{ .send = true, .fill_empty = fill_empty };
    }
    if (hostMatchesSuffix(host, "openrouter.ai") or
        hostMatchesAnySuffix(host, &INTERLEAVED_HOSTS) or
        matchesInterleavedSlug(slug))
    {
        return .{ .send = true, .fill_empty = fill_empty };
    }
    for (items) |it| {
        if (it == .object and isTruthy(it.object.get("reasoning_details"))) {
            return .{ .send = true, .fill_empty = fill_empty };
        }
    }
    return .{ .send = false, .fill_empty = fill_empty };
}

/// Maps `reasoning_effort` to vendor-native Chat Completions request fields.
pub fn chatEffortFields(
    allocator: Allocator,
    effort: ?[]const u8,
    host: []const u8,
    slug: []const u8,
) Allocator.Error!json_util.ObjectMap {
    var out: json_util.ObjectMap = .empty;
    errdefer out.deinit(allocator);

    const eff = effort orelse return out;
    if (eff.len == 0) return out;
    const off = std.mem.eql(u8, eff, "none") or std.mem.eql(u8, eff, "off");

    if (hostMatchesSuffix(host, "openrouter.ai")) {
        var r: json_util.ObjectMap = .empty;
        try json_util.putString(allocator, &r, "effort", if (off) "none" else eff);
        try json_util.putValue(allocator, &out, "reasoning", .{ .object = r });
        return out;
    }

    if (hostMatchesSuffix(host, "deepseek.com") or
        startsWithAnyIgnoreCase(slug, &.{ "deepseek-reasoner", "deepseek-v3.2", "deepseek-v4" }))
    {
        var th: json_util.ObjectMap = .empty;
        try json_util.putString(allocator, &th, "type", if (off) "disabled" else "enabled");
        try json_util.putValue(allocator, &out, "thinking", .{ .object = th });
        if (!off and startsWithAnyIgnoreCase(slug, &.{ "deepseek-v4", "deepseek-flash" })) {
            try json_util.putString(allocator, &out, "reasoning_effort", eff);
        }
        return out;
    }

    if (hostMatchesAnySuffix(host, &.{ "moonshot.ai", "moonshot.cn", "kimi.ai", "kimi.com" }) or
        startsWithAnyIgnoreCase(slug, &.{ "kimi-k2", "kimi-k3" }))
    {
        if (startsWithIgnoreCase(slug, "kimi-k3")) {
            if (!off) try json_util.putString(allocator, &out, "reasoning_effort", eff);
            return out;
        }
        if (startsWithIgnoreCase(slug, "kimi-k2.7")) {
            var th: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &th, "type", "enabled");
            try json_util.putValue(allocator, &out, "thinking", .{ .object = th });
            return out;
        }
        if (startsWithAnyIgnoreCase(slug, &.{ "kimi-k2.5", "kimi-k2.6" })) {
            var th: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &th, "type", if (off) "disabled" else "enabled");
            try json_util.putValue(allocator, &out, "thinking", .{ .object = th });
            return out;
        }
        return out;
    }

    if (hostMatchesAnySuffix(host, &.{ "bigmodel.cn", "z.ai" }) or
        startsWithAnyIgnoreCase(slug, &.{ "glm-4.5", "glm-4.6", "glm-4.7", "glm-5" }))
    {
        if (startsWithIgnoreCase(slug, "glm-5.3")) {
            var th: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &th, "type", "enabled");
            try json_util.putValue(allocator, &out, "thinking", .{ .object = th });
            if (!off) {
                try json_util.putString(allocator, &out, "reasoning_effort", eff);
            }
            return out;
        }
        var th: json_util.ObjectMap = .empty;
        try json_util.putString(allocator, &th, "type", if (off) "disabled" else "enabled");
        try json_util.putValue(allocator, &out, "thinking", .{ .object = th });
        return out;
    }

    if (hostMatchesAnySuffix(host, &.{ "minimax.io", "minimax.cn", "minimaxi.com" }) or
        startsWithAnyIgnoreCase(slug, &.{ "minimax-m2", "minimax-m3" }))
    {
        if (startsWithIgnoreCase(slug, "minimax-m3.1")) {
            return out; // MiniMax-M3.1-Flash always thinks; disabled/none -> 400
        }
        if (startsWithIgnoreCase(slug, "minimax-m3")) {
            var th: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &th, "type", if (off) "disabled" else "adaptive");
            try json_util.putValue(allocator, &out, "thinking", .{ .object = th });
            return out;
        }
        return out; // MiniMax-M2.x always thinks
    }

    if (hostMatchesAnySuffix(host, &.{ "aliyuncs.com", "qwencloud.com" })) {
        if (off) {
            try json_util.putBool(allocator, &out, "enable_thinking", false);
            return out;
        }
        try json_util.putBool(allocator, &out, "enable_thinking", true);
        if (startsWithAnyIgnoreCase(slug, &.{ "qwen3.8", "qwen4" })) {
            try json_util.putString(allocator, &out, "reasoning_effort", eff);
        }
        return out;
    }

    if (hostMatchesSuffix(host, "mistral.ai") or
        startsWithAnyIgnoreCase(slug, &.{ "mistral-large-4", "mistral-medium-26", "mistral-medium-3" }))
    {
        if (startsWithIgnoreCase(slug, "mistral-large-4")) {
            if (!off) try json_util.putString(allocator, &out, "reasoning_effort", eff);
            return out;
        }
        if (startsWithAnyIgnoreCase(slug, &.{ "mistral-medium-26", "mistral-medium-3" })) {
            try json_util.putString(allocator, &out, "reasoning_effort", if (off) "none" else eff);
            return out;
        }
        return out;
    }

    if (hostMatchesSuffix(host, "cerebras.ai")) {
        if (startsWithIgnoreCase(slug, "gpt-oss")) {
            if (off) return out; // gpt-oss-120b always reasons; supports low|medium|high
            const clamped = if (std.mem.eql(u8, eff, "xhigh") or std.mem.eql(u8, eff, "max")) "high" else eff;
            try json_util.putString(allocator, &out, "reasoning_effort", clamped);
            return out;
        }
        if (startsWithIgnoreCase(slug, "qwen")) {
            const mapped = if (off)
                "none"
            else if (std.mem.eql(u8, eff, "xhigh") or std.mem.eql(u8, eff, "max"))
                "high"
            else
                eff;
            try json_util.putString(allocator, &out, "reasoning_effort", mapped);
            return out;
        }
        return out;
    }

    if (hostMatchesSuffix(host, "groq.com") and startsWithAnyIgnoreCase(slug, &.{ "gpt-oss", "qwen3" })) {
        if (off) {
            if (startsWithIgnoreCase(slug, "qwen3")) {
                try json_util.putString(allocator, &out, "reasoning_effort", "none");
            }
            return out;
        }
        try json_util.putString(allocator, &out, "reasoning_effort", eff);
        return out;
    }

    if (hostMatchesSuffix(host, "generativelanguage.googleapis.com") or
        startsWithAnyIgnoreCase(slug, &.{
            "gemini-2.5",
            "gemini-3",
            "gemini-4",
            "o1",
            "o3",
            "o4",
            "gpt-5",
            "gpt-6",
            "grok-3-mini",
            "grok-4",
            "qwen3",
            "qwen-3",
            "qwen4",
            "qwen-4",
        }))
    {
        if (off and hostMatchesSuffix(host, "generativelanguage.googleapis.com")) {
            return out;
        }
        try json_util.putString(allocator, &out, "reasoning_effort", eff);
        return out;
    }

    return out;
}

/// Deterministic 9-character alphanumeric tool call ID for Mistral with SHA-256 collision loop.
/// Keys and values stored in `mapping` are allocated with `allocator`.
pub fn mistralToolId(
    allocator: Allocator,
    raw: []const u8,
    mapping: *std.StringHashMap([]u8),
) Allocator.Error![]const u8 {
    if (mapping.get(raw)) |existing| return existing;

    var clean_buf: [9]u8 = undefined;
    var clean_len: usize = 0;
    for (raw) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            clean_buf[clean_len] = ch;
            clean_len += 1;
            if (clean_len == 9) break;
        }
    }

    const digest_hex = json_util.sha256Hex(raw);
    var cand_buf: [9]u8 = undefined;
    if (clean_len >= 9) {
        @memcpy(&cand_buf, &clean_buf);
    } else {
        @memcpy(cand_buf[0..clean_len], clean_buf[0..clean_len]);
        @memcpy(cand_buf[clean_len..9], digest_hex[0 .. 9 - clean_len]);
    }

    while (mappingContainsValue(mapping, &cand_buf)) {
        var next_input: [10]u8 = undefined;
        @memcpy(next_input[0..9], &cand_buf);
        next_input[9] = 'x';
        const next_hex = json_util.sha256Hex(&next_input);
        @memcpy(&cand_buf, next_hex[0..9]);
    }

    const owned_key = try allocator.dupe(u8, raw);
    errdefer allocator.free(owned_key);
    const owned_val = try allocator.dupe(u8, &cand_buf);
    errdefer allocator.free(owned_val);
    try mapping.put(owned_key, owned_val);
    return owned_val;
}

fn mappingContainsValue(mapping: *const std.StringHashMap([]u8), cand: []const u8) bool {
    var it = mapping.valueIterator();
    while (it.next()) |val_ptr| {
        if (std.mem.eql(u8, val_ptr.*, cand)) return true;
    }
    return false;
}

/// OpenRouter forwards Anthropic `cache_control` breakpoints on `anthropic/*` / `claude-*` models.
/// Marks index 0 and last index (if `len > 1`) in-place on the wire messages array.
pub fn markOpenRouterAnthropicCache(allocator: Allocator, messages: *json_util.Array) Allocator.Error!void {
    if (messages.items.len == 0) return;

    var targets_buf: [2]usize = undefined;
    var target_count: usize = 1;
    targets_buf[0] = 0;
    if (messages.items.len > 1) {
        targets_buf[1] = messages.items.len - 1;
        target_count = 2;
    }

    for (targets_buf[0..target_count]) |idx| {
        const msg = &messages.items[idx];
        if (msg.* != .object) continue;
        const c_ptr = msg.object.getPtr("content") orelse continue;
        switch (c_ptr.*) {
            .string => |s| {
                if (s.len == 0) continue;
                var cc: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &cc, "type", "ephemeral");
                var block: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &block, "type", "text");
                try json_util.putString(allocator, &block, "text", s);
                try json_util.putValue(allocator, &block, "cache_control", .{ .object = cc });
                var blocks = json_util.Array.init(allocator);
                try blocks.append(.{ .object = block });
                c_ptr.* = .{ .array = blocks };
            },
            .array => |*arr| {
                if (arr.items.len == 0) continue;
                const last = &arr.items[arr.items.len - 1];
                if (last.* == .object and !last.object.contains("cache_control")) {
                    var cc: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &cc, "type", "ephemeral");
                    try json_util.putValue(allocator, &last.object, "cache_control", .{ .object = cc });
                }
            },
            else => {},
        }
    }
}

/// Builds a Chat Completions user message from Responses-style parts (`input_text` / `input_image`).
/// Uses bare string content when all parts are `input_text`, otherwise a list of `text` and `image_url` parts.
pub fn user(allocator: Allocator, parts: []const Value) Allocator.Error!Value {
    var all_input_text = true;
    for (parts) |p| {
        if (p != .object) {
            all_input_text = false;
            break;
        }
        const t = json_util.getString(p, "type") orelse {
            all_input_text = false;
            break;
        };
        if (!std.mem.eql(u8, t, "input_text")) {
            all_input_text = false;
            break;
        }
    }

    var msg: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &msg, "role", "user");

    if (all_input_text) {
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(allocator);
        for (parts) |p| {
            if (json_util.getString(p, "text")) |txt| {
                try joined.appendSlice(allocator, txt);
            }
        }
        try json_util.putString(allocator, &msg, "content", joined.items);
        return .{ .object = msg };
    }

    var content = json_util.Array.init(allocator);
    try content.ensureTotalCapacity(parts.len);
    for (parts) |p| {
        const t = if (p == .object) json_util.getString(p, "type") else null;
        if (t != null and std.mem.eql(u8, t.?, "input_image")) {
            if (p.object.get("image_url")) |v| {
                var iu: json_util.ObjectMap = .empty;
                try json_util.putValue(allocator, &iu, "url", try json_util.clone(allocator, v));
                var block: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &block, "type", "image_url");
                try json_util.putValue(allocator, &block, "image_url", .{ .object = iu });
                try content.append(.{ .object = block });
            } else if (p.object.contains("path")) {
                try content.append(try json_util.clone(allocator, p));
            } else {
                var iu: json_util.ObjectMap = .empty;
                try json_util.putValue(allocator, &iu, "url", .null);
                var block: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &block, "type", "image_url");
                try json_util.putValue(allocator, &block, "image_url", .{ .object = iu });
                try content.append(.{ .object = block });
            }
        } else if (t != null and (std.mem.eql(u8, t.?, "image") or (std.mem.eql(u8, t.?, "image_url") and p.object.contains("path")))) {
            try content.append(try json_util.clone(allocator, p));
        } else {
            var block: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &block, "type", "text");
            try json_util.putString(allocator, &block, "text", if (p == .object) (json_util.getString(p, "text") orelse "") else "");
            try content.append(.{ .object = block });
        }
    }
    try json_util.putValue(allocator, &msg, "content", .{ .array = content });
    return .{ .object = msg };
}

pub fn note(allocator: Allocator, text: []const u8) Allocator.Error!Value {
    var msg: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &msg, "role", "user");
    try json_util.putString(allocator, &msg, "content", text);
    return .{ .object = msg };
}

/// Appends a harness note to `items`.
/// When the trailing item is a `role: "tool"` result with string content, folds `text` into
/// that tool message (`"\n"`) instead of appending a synthetic `role: "user"` turn. This
/// preserves `last_user_idx` KV-cache prefix reuse on Qwen/DeepSeek/Kimi/GLM/local Jinja chat
/// templates (which strip earlier `<think>` blocks prior to `last_user_idx`), avoids Mistral's
/// synthetic assistant bridge, and eliminates a wasted role-header turn.
pub fn addNote(allocator: Allocator, items: *std.ArrayList(Value), text: []const u8) Allocator.Error!void {
    if (items.items.len > 0) {
        const last = &items.items[items.items.len - 1];
        if (last.* == .object) {
            const role = json_util.getString(last.*, "role") orelse "";
            if (std.mem.eql(u8, role, "tool")) {
                if (last.object.getPtr("content")) |c_ptr| {
                    if (c_ptr.* == .string) {
                        const merged = if (c_ptr.string.len > 0)
                            try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ c_ptr.string, text })
                        else
                            try allocator.dupe(u8, text);
                        c_ptr.* = .{ .string = merged };
                        return;
                    }
                }
            }
        }
    }
    try items.append(allocator, try note(allocator, text));
}

pub fn toolResult(allocator: Allocator, call_id: []const u8, output: []const u8) Allocator.Error!Value {
    var msg: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &msg, "role", "tool");
    try json_util.putString(allocator, &msg, "tool_call_id", call_id);
    try json_util.putString(allocator, &msg, "content", output);
    return .{ .object = msg };
}

/// Returns tool call IDs emitted by assistant messages that do not yet have a matching `role: "tool"` result.
/// Caller owns both each returned slice and the outer slice.
pub fn openCalls(allocator: Allocator, items: []const Value) Allocator.Error![][]u8 {
    var answered = std.StringHashMap(void).init(allocator);
    defer answered.deinit();

    for (items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (std.mem.eql(u8, role, "tool")) {
            if (json_util.getString(it, "tool_call_id")) |tid| {
                try answered.put(tid, {});
            }
        }
    }

    var open: std.ArrayList([]u8) = .empty;
    errdefer {
        for (open.items) |s| allocator.free(s);
        open.deinit(allocator);
    }

    for (items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (!std.mem.eql(u8, role, "assistant")) continue;
        const tcs = json_util.getArray(it, "tool_calls") orelse continue;
        for (tcs) |c| {
            if (c != .object) continue;
            const cid = json_util.getString(c, "id") orelse continue;
            if (!answered.contains(cid)) {
                try open.append(allocator, try allocator.dupe(u8, cid));
            }
        }
    }
    return open.toOwnedSlice(allocator);
}

/// Inserts missing `role: "tool"` messages immediately after their originating `assistant` message.
/// Returns the number of synthetic tool result messages inserted.
pub fn pairCalls(allocator: Allocator, items: *std.ArrayList(Value), text: []const u8) Allocator.Error!usize {
    var answered = std.StringHashMap(void).init(allocator);
    defer answered.deinit();

    for (items.items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (std.mem.eql(u8, role, "tool")) {
            if (json_util.getString(it, "tool_call_id")) |tid| {
                try answered.put(tid, {});
            }
        }
    }

    var missing = std.StringHashMap(void).init(allocator);
    defer missing.deinit();
    for (items.items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (!std.mem.eql(u8, role, "assistant")) continue;
        const tcs = json_util.getArray(it, "tool_calls") orelse continue;
        for (tcs) |c| {
            if (c != .object) continue;
            const cid = json_util.getString(c, "id") orelse continue;
            if (!answered.contains(cid)) {
                try missing.put(cid, {});
            }
        }
    }
    if (missing.count() == 0) return 0;

    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, items.items.len + missing.count());

    var added: usize = 0;
    for (items.items) |it| {
        try out.append(allocator, it);
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (!std.mem.eql(u8, role, "assistant")) continue;
        const tcs = json_util.getArray(it, "tool_calls") orelse continue;
        for (tcs) |c| {
            if (c != .object) continue;
            const cid = json_util.getString(c, "id") orelse continue;
            if (missing.contains(cid)) {
                try out.append(allocator, try toolResult(allocator, cid, text));
                added += 1;
            }
        }
    }

    items.deinit(allocator);
    items.* = out;
    return added;
}

/// Replaces `image_url`, `input_image`, and `image` blocks inside list-typed message contents with `IMAGE_REMOVED`.
pub fn stripImages(allocator: Allocator, items: *std.ArrayList(Value)) Allocator.Error!usize {
    var removed: usize = 0;
    for (items.items) |*it| {
        if (it.* != .object) continue;
        const c_ptr = it.object.getPtr("content") orelse continue;
        if (c_ptr.* != .array) continue;
        for (c_ptr.array.items) |*part| {
            if (part.* == .object and transcript.isImagePartType(json_util.getString(part.*, "type"))) {
                removed += 1;
                var replacement: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &replacement, "type", "text");
                try json_util.putString(allocator, &replacement, "text", transcript.IMAGE_REMOVED);
                part.* = .{ .object = replacement };
            }
        }
    }
    return removed;
}

/// Deletes `reasoning_content`, `reasoning`, and `reasoning_details` fields from transcript items in place.
pub fn stripReasoning(items: *std.ArrayList(Value)) usize {
    var removed: usize = 0;
    for (items.items) |*it| {
        if (it.* != .object) continue;
        for (REASONING_KEYS) |key| {
            if (it.object.orderedRemove(key)) {
                removed += 1;
            }
        }
    }
    return removed;
}

/// Stage-1 observation masking for a Chat Completions `role: "tool"` message.
/// Preserves ONLY contiguous trailing lines beginning with `[harness]` (folded onto the tool
/// content by `addNote`), while replacing the tool output body (>= `min_chars` and not already
/// evicted) with an evicted stub when it actually shrinks the body. Returns characters saved.
pub fn maskToolOutputItem(
    allocator: Allocator,
    item: *Value,
    min_chars: usize,
    lookup: mod.OutputPathLookup,
) Allocator.Error!usize {
    if (item.* != .object) return 0;
    const role = json_util.getString(item.*, "role") orelse return 0;
    if (!std.mem.eql(u8, role, "tool")) return 0;
    const c_ptr = item.object.getPtr("content") orelse return 0;
    if (c_ptr.* != .string) return 0;

    const full = c_ptr.string;

    // Peel ONLY contiguous trailing lines that begin with `[harness]`
    var split_at: usize = full.len;
    while (split_at > 0) {
        const line_start = if (std.mem.lastIndexOfScalar(u8, full[0..split_at], '\n')) |nl| nl + 1 else 0;
        const line = full[line_start..split_at];
        if (std.mem.startsWith(u8, line, "[harness]")) {
            split_at = if (line_start > 0) line_start - 1 else 0; // include preceding '\n' in tail
        } else {
            break;
        }
    }
    const body = full[0..split_at];
    const harness_tail = full[split_at..];

    if (body.len == 0 or body.len < min_chars or std.mem.startsWith(u8, body, mod.EVICTED_PREFIX)) return 0;

    const call_id = json_util.getString(item.*, "tool_call_id") orelse "";
    const output_path = if (call_id.len > 0) lookup.lookup(call_id) else null;
    const evicted = try mod.formatEvictedOutput(allocator, body.len, output_path);
    if (evicted.len >= body.len) {
        allocator.free(evicted);
        return 0;
    }
    const evicted_len = evicted.len;
    if (harness_tail.len > 0) {
        defer allocator.free(evicted);
        const combined = try std.fmt.allocPrint(allocator, "{s}{s}", .{ evicted, harness_tail });
        c_ptr.* = .{ .string = combined };
    } else {
        c_ptr.* = .{ .string = evicted };
    }
    return body.len - evicted_len;
}

fn isValidDetail(d: []const u8) bool {
    return std.mem.eql(u8, d, "auto") or std.mem.eql(u8, d, "low") or std.mem.eql(u8, d, "high");
}

fn normalizeImageBlockWithLoader(
    allocator: Allocator,
    block: Value,
    loader_ctx: ?*anyopaque,
    loader_fn: ?*const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8) mod.ImageLoadResult,
    all_blobs_immutable: ?*bool,
) Allocator.Error!Value {
    if (block != .object) return json_util.clone(allocator, block);
    const kind = json_util.getString(block, "type") orelse return json_util.clone(allocator, block);
    if (!transcript.isImagePartType(kind)) return json_util.clone(allocator, block);

    var raw: ?Value = block.object.get("image_url");
    if (std.mem.eql(u8, kind, "image_url") and raw != null and raw.? == .object) {
        if (json_util.getString(raw.?, "url")) |u| {
            if (u.len > 0) return json_util.clone(allocator, block);
        }
    }

    const cache_control = block.object.get("cache_control");
    var detail: ?[]const u8 = json_util.getString(block, "detail");

    var synthesized_url: ?[]u8 = null;
    defer if (synthesized_url) |su| allocator.free(su);
    var resolved_url: ?[]const u8 = null;

    if (std.mem.eql(u8, kind, "image")) {
        raw = null;
        const source_opt = block.object.get("source");
        if (common.validImageSource(source_opt)) {
            const src = source_opt.?;
            if (std.mem.eql(u8, json_util.getString(src, "type").?, "url")) {
                resolved_url = json_util.getString(src, "url").?;
            } else {
                synthesized_url = try common.formatDataUrl(
                    allocator,
                    json_util.getString(src, "media_type").?,
                    json_util.getString(src, "data").?,
                );
                resolved_url = synthesized_url;
            }
        }
    } else {
        // Models sometimes paste an entire image block into its own image_url field.
        while (raw != null and raw.? == .object) {
            const r = raw.?;
            if (r.object.get("detail")) |d| {
                detail = if (d == .string) d.string else null;
            }
            if (json_util.getString(r, "url")) |u| {
                if (u.len > 0) {
                    resolved_url = u;
                    break;
                }
            }
            raw = r.object.get("image_url");
        }
        if (resolved_url == null and raw != null and raw.? == .string and raw.?.string.len > 0) {
            resolved_url = raw.?.string;
        }
    }

    if (resolved_url == null and block.object.contains("path")) {
        switch (common.loadLocalImageFromPart(allocator, block, loader_ctx, loader_fn, all_blobs_immutable)) {
            .ok => |img| {
                synthesized_url = try common.formatDataUrl(allocator, img.media_type, img.base64_data);
                resolved_url = synthesized_url;
            },
            .unavailable => |reason| return common.unavailableImagePart(allocator, "text", reason, cache_control),
        }
    }

    if (resolved_url) |u| {
        if (u.len > 0) {
            var url_obj: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &url_obj, "url", u);
            if (detail) |d| {
                if (isValidDetail(d)) {
                    try json_util.putString(allocator, &url_obj, "detail", d);
                }
            }
            var out: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &out, "type", "image_url");
            try json_util.putValue(allocator, &out, "image_url", .{ .object = url_obj });
            if (cache_control) |cc| {
                try json_util.putValue(allocator, &out, "cache_control", try json_util.clone(allocator, cc));
            }
            return .{ .object = out };
        }
    }

    var fallback: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &fallback, "type", "text");
    try json_util.putString(allocator, &fallback, "text", IMAGE_NOT_SENT_MSG);
    if (cache_control) |cc| {
        try json_util.putValue(allocator, &fallback, "cache_control", try json_util.clone(allocator, cc));
    }
    return .{ .object = fallback };
}

fn normalizeImagesWithLoader(
    allocator: Allocator,
    items: []const Value,
    loader_ctx: ?*anyopaque,
    loader_fn: ?*const fn (ctx: *anyopaque, allocator: Allocator, path: []const u8) mod.ImageLoadResult,
    all_blobs_immutable: ?*bool,
) Allocator.Error!json_util.Array {
    var out = json_util.Array.init(allocator);
    errdefer out.deinit();
    try out.ensureTotalCapacity(items.len);

    for (items) |m| {
        if (m == .object) {
            if (m.object.get("content")) |c| {
                if (c == .array) {
                    var msg_obj: json_util.ObjectMap = .empty;
                    try msg_obj.ensureTotalCapacity(allocator, m.object.count());
                    var it = m.object.iterator();
                    while (it.next()) |entry| {
                        const k = try allocator.dupe(u8, entry.key_ptr.*);
                        if (std.mem.eql(u8, entry.key_ptr.*, "content")) {
                            var new_content = json_util.Array.init(allocator);
                            try new_content.ensureTotalCapacity(c.array.items.len);
                            for (c.array.items) |blk| {
                                try new_content.append(try normalizeImageBlockWithLoader(allocator, blk, loader_ctx, loader_fn, all_blobs_immutable));
                            }
                            try msg_obj.put(allocator, k, .{ .array = new_content });
                        } else {
                            try msg_obj.put(allocator, k, try json_util.clone(allocator, entry.value_ptr.*));
                        }
                    }
                    try out.append(.{ .object = msg_obj });
                    continue;
                }
            }
        }
        try out.append(try json_util.clone(allocator, m));
    }
    return out;
}

/// Repairs nested/wrapped `image_url`, `input_image`, and Anthropic `image` blocks on the wire
/// while leaving the editable transcript items completely untouched.
pub fn normalizeImages(allocator: Allocator, items: []const Value) Allocator.Error!json_util.Array {
    return normalizeImagesWithLoader(allocator, items, null, null, null);
}

/// Converts Responses-shaped tool specs into Chat Completions `tools` array.
pub fn convertTools(allocator: Allocator, tools_spec: Value) Allocator.Error!json_util.Array {
    var out = json_util.Array.init(allocator);
    errdefer out.deinit();
    if (tools_spec != .array) return out;
    try out.ensureTotalCapacity(tools_spec.array.items.len);
    for (tools_spec.array.items) |t| {
        if (t != .object) continue;
        var fn_obj: json_util.ObjectMap = .empty;
        try json_util.putString(allocator, &fn_obj, "name", json_util.getString(t, "name") orelse "");
        try json_util.putString(allocator, &fn_obj, "description", json_util.getString(t, "description") orelse "");
        const params = if (t.object.get("parameters")) |p| try json_util.clone(allocator, p) else json_util.newObject();
        try json_util.putValue(allocator, &fn_obj, "parameters", params);

        var wrapper: json_util.ObjectMap = .empty;
        try json_util.putString(allocator, &wrapper, "type", "function");
        try json_util.putValue(allocator, &wrapper, "function", .{ .object = fn_obj });
        try out.append(.{ .object = wrapper });
    }
    return out;
}

fn itemNeedsImageNorm(it: Value) bool {
    if (it != .object) return false;
    const c = it.object.get("content") orelse return false;
    if (c != .array) return false;
    for (c.array.items) |blk| {
        if (blk == .object and transcript.isImagePartType(json_util.getString(blk, "type"))) {
            return true;
        }
    }
    return false;
}

/// Transforms a single transcript item into its Chat wire `Value` (allocated in `ta`),
/// returning `null` if the item should be omitted (empty/cut-off assistant reply).
/// Shared by both the `WireCache` fast path and the DOM slow path (including Mistral ID remapping).
fn transformOneChatItem(
    ta: Allocator,
    raw_it: Value,
    ctx: mod.RequestContext,
    send_reasoning: bool,
    fill_empty: bool,
    use_reasoning_key: bool,
    mistral_id_map: ?*std.StringHashMap([]u8),
    always_clone: bool,
    all_blobs_immutable: ?*bool,
) Allocator.Error!?Value {
    var it = raw_it;
    var owned_clone = false;
    if (itemNeedsImageNorm(raw_it)) {
        const norm = try normalizeImagesWithLoader(ta, &.{raw_it}, ctx.image_loader_ctx, ctx.image_loader_fn, all_blobs_immutable);
        it = norm.items[0];
        owned_clone = true;
    }

    if (it != .object) return if (always_clone and !owned_clone) try json_util.clone(ta, it) else it;
    const role = json_util.getString(it, "role") orelse "";

    if (std.mem.eql(u8, role, "assistant")) {
        var has_drop_key = false;
        if (!send_reasoning) {
            for (REASONING_KEYS) |rk| {
                if (it.object.contains(rk)) {
                    has_drop_key = true;
                    break;
                }
            }
        } else if (use_reasoning_key) {
            if (it.object.contains("reasoning_content") or it.object.contains("reasoning_details")) {
                has_drop_key = true;
            }
        }
        const has_reasoning = send_reasoning and (isTruthy(it.object.get("reasoning_content")) or
            isTruthy(it.object.get("reasoning")) or
            isTruthy(it.object.get("reasoning_details")));
        const has_content = isTruthy(it.object.get("content"));
        const has_tool_calls = isTruthy(it.object.get("tool_calls"));
        if (!has_content and !has_tool_calls and !has_reasoning) {
            return null;
        }
        const need_empty_content = it.object.get("content") == null or it.object.get("content").? == .null;
        const need_fill_rc = send_reasoning and !use_reasoning_key and fill_empty and has_tool_calls and !it.object.contains("reasoning_content");
        const need_mistral_ids = mistral_id_map != null and has_tool_calls;

        if (has_drop_key or need_empty_content or need_fill_rc or need_mistral_ids or (always_clone and !owned_clone)) {
            var m: json_util.ObjectMap = .empty;
            try m.ensureTotalCapacity(ta, it.object.count() + 2);
            var oit = it.object.iterator();
            while (oit.next()) |entry| {
                if (!send_reasoning and isReasoningKey(entry.key_ptr.*)) continue;
                if (send_reasoning and use_reasoning_key and
                    (std.mem.eql(u8, entry.key_ptr.*, "reasoning_content") or std.mem.eql(u8, entry.key_ptr.*, "reasoning_details")))
                {
                    continue;
                }
                const k = if (owned_clone) entry.key_ptr.* else try ta.dupe(u8, entry.key_ptr.*);
                const v = if (owned_clone) entry.value_ptr.* else try json_util.clone(ta, entry.value_ptr.*);
                try m.put(ta, k, v);
            }
            if (send_reasoning and use_reasoning_key and !m.contains("reasoning")) {
                if (it.object.get("reasoning_content")) |rc| {
                    if (isTruthy(rc)) {
                        try json_util.putValue(ta, &m, "reasoning", if (owned_clone) rc else try json_util.clone(ta, rc));
                    }
                }
            }
            if (need_empty_content) {
                try json_util.putString(ta, &m, "content", "");
            }
            if (need_fill_rc) {
                const fallback_r = if (m.get("reasoning")) |rv| (if (rv == .string) rv.string else "") else "";
                try json_util.putString(ta, &m, "reasoning_content", fallback_r);
            }
            if (need_mistral_ids) {
                const id_map = mistral_id_map.?;
                if (m.getPtr("tool_calls")) |tcs_ptr| {
                    if (tcs_ptr.* == .array) {
                        for (tcs_ptr.array.items) |*tc| {
                            if (tc.* != .object) continue;
                            const raw_id = json_util.getString(tc.*, "id") orelse "";
                            const mapped = try mistralToolId(ta, raw_id, id_map);
                            try json_util.putString(ta, &tc.object, "id", mapped);
                        }
                    }
                }
            }
            return .{ .object = m };
        }
        return it;
    }

    if (std.mem.eql(u8, role, "tool")) {
        const c_val = it.object.get("content") orelse .null;
        if (c_val != .string or mistral_id_map != null or (always_clone and !owned_clone)) {
            var m = if (owned_clone) it.object else (try json_util.clone(ta, it)).object;
            if (mistral_id_map) |id_map| {
                const raw_id = json_util.getString(it, "tool_call_id") orelse "";
                const mapped = try mistralToolId(ta, raw_id, id_map);
                try json_util.putString(ta, &m, "tool_call_id", mapped);
            }
            if (c_val != .string) {
                const plain = try json_util.extractPlainText(ta, c_val);
                try json_util.putString(ta, &m, "content", plain);
            }
            return .{ .object = m };
        }
        return it;
    }

    return if (always_clone and !owned_clone) try json_util.clone(ta, it) else it;
}

/// Builds a complete wire HTTP request (`url`, `headers`, `body_json`, `trace_body`) for Chat Completions.
pub fn buildRequest(gpa: Allocator, ctx: mod.RequestContext) Allocator.Error!mod.BuiltRequest {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const aa = arena.allocator();

    const target = chatTarget(ctx.api_base, ctx.model);
    const host = target.host;
    const raw = target.raw;
    const slug = target.slug;

    const policy = chatSendsReasoning(ctx.send_reasoning, host, slug, ctx.items);
    const send_reasoning = policy.send;
    const fill_empty = policy.fill_empty;
    const is_cerebras = hostMatchesSuffix(host, "cerebras.ai");
    const use_reasoning_key = is_cerebras;
    const mistral = hostMatchesSuffix(host, "mistral.ai") or startsWithAnyIgnoreCase(slug, &MISTRAL_MODELS);
    const openrouter_ant_cache = hostMatchesSuffix(host, "openrouter.ai") and
        (errors.containsIgnoreCase(raw, "anthropic/") or startsWithIgnoreCase(slug, "claude-"));

    const use_fast = ctx.wire_cache != null and !mistral and !common.extraOverridesKey(ctx.request_extra, "messages");

    var wire_message_count: usize = 0;
    var wire_slices: []const []const u8 = &.{};
    var wire_hashes: []const [64]u8 = &.{};
    var messages_val: Value = .{ .string = "<items>" };

    if (use_fast) {
        const wc = ctx.wire_cache.?;
        const wire_tag: transcript.WireCacheTag = if (!send_reasoning)
            .chat_no_reasoning
        else if (use_reasoning_key)
            .chat_reasoning_key_reasoning
        else if (fill_empty)
            .chat_reasoning_fill_empty
        else
            .chat_reasoning;
        try wc.prepare(wire_tag, ctx.items.len);

        const slices_buf = try aa.alloc([]const u8, ctx.items.len + 1);
        const hashes_buf = try aa.alloc([64]u8, ctx.items.len + 1);

        // Slot 0: system prompt (with OpenRouter Anthropic cache_control if applicable).
        {
            var sys_tmp = std.heap.ArenaAllocator.init(gpa);
            defer sys_tmp.deinit();
            const sta = sys_tmp.allocator();
            var sys_msg: json_util.ObjectMap = .empty;
            try json_util.putString(sta, &sys_msg, "role", "system");
            try json_util.putString(sta, &sys_msg, "content", ctx.system_prompt);
            var sys_arr = json_util.Array.init(sta);
            try sys_arr.append(.{ .object = sys_msg });
            if (openrouter_ant_cache) {
                try markOpenRouterAnthropicCache(sta, &sys_arr);
            }
            const sys_json = try json_util.stringify(aa, sys_arr.items[0]);
            slices_buf[0] = sys_json;
            hashes_buf[0] = json_util.sha256Hex(sys_json);
        }
        wire_message_count = 1;

        for (ctx.items, 0..) |it, i| {
            if (wc.entries.items[i]) |cached| {
                if (cached.bytes.len > 0) {
                    slices_buf[wire_message_count] = cached.bytes;
                    hashes_buf[wire_message_count] = cached.sha256;
                    wire_message_count += 1;
                }
                continue;
            }

            var item_tmp = std.heap.ArenaAllocator.init(gpa);
            defer item_tmp.deinit();
            var all_blobs_immutable = true;
            const transformed = try transformOneChatItem(
                item_tmp.allocator(),
                it,
                ctx,
                send_reasoning,
                fill_empty,
                use_reasoning_key,
                null,
                false,
                &all_blobs_immutable,
            );
            if (transformed) |val| {
                if (all_blobs_immutable) {
                    const raw_bytes = try json_util.stringify(wc.gpa, val);
                    const entry = wc.put(i, raw_bytes);
                    slices_buf[wire_message_count] = entry.bytes;
                    hashes_buf[wire_message_count] = entry.sha256;
                    wire_message_count += 1;
                } else {
                    const raw_bytes = try json_util.stringify(aa, val);
                    slices_buf[wire_message_count] = raw_bytes;
                    hashes_buf[wire_message_count] = json_util.sha256Hex(raw_bytes);
                    wire_message_count += 1;
                }
            } else {
                _ = wc.putSkipped(i);
            }
        }

        // OpenRouter Anthropic cache marks the final wire message in-place (leaving cache entry unmarked
        // and reusing already-materialized wire JSON without re-invoking image_loader_fn!).
        if (openrouter_ant_cache and wire_message_count > 1) {
            var last_tmp = std.heap.ArenaAllocator.init(gpa);
            defer last_tmp.deinit();
            const lta = last_tmp.allocator();
            const parsed_last = json_util.parseLeaky(lta, slices_buf[wire_message_count - 1]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (parsed_last) |pl| {
                var arr = json_util.Array.init(lta);
                try arr.append(pl);
                try markOpenRouterAnthropicCache(lta, &arr);
                const marked_json = try json_util.stringify(aa, arr.items[0]);
                slices_buf[wire_message_count - 1] = marked_json;
                hashes_buf[wire_message_count - 1] = json_util.sha256Hex(marked_json);
            }
        }

        wire_slices = slices_buf[0..wire_message_count];
        wire_hashes = hashes_buf[0..wire_message_count];
    } else {
        var id_map = std.StringHashMap([]u8).init(aa);
        var messages = json_util.Array.init(aa);

        var sys_msg: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &sys_msg, "role", "system");
        try json_util.putString(aa, &sys_msg, "content", ctx.system_prompt);
        try messages.append(.{ .object = sys_msg });

        for (ctx.items) |raw_it| {
            const val = (try transformOneChatItem(
                aa,
                raw_it,
                ctx,
                send_reasoning,
                fill_empty,
                use_reasoning_key,
                if (mistral) &id_map else null,
                true,
                null,
            )) orelse continue;

            if (mistral and val == .object and messages.items.len > 0) {
                const role = json_util.getString(val, "role") orelse "";
                if (std.mem.eql(u8, role, "user")) {
                    const prev_role = json_util.getString(messages.items[messages.items.len - 1], "role") orelse "";
                    if (std.mem.eql(u8, prev_role, "tool")) {
                        var bridge: json_util.ObjectMap = .empty;
                        try json_util.putString(aa, &bridge, "role", "assistant");
                        try json_util.putString(aa, &bridge, "content", "Done.");
                        try messages.append(.{ .object = bridge });
                    }
                }
            }
            try messages.append(val);
        }

        if (openrouter_ant_cache) {
            try markOpenRouterAnthropicCache(aa, &messages);
        }

        wire_message_count = messages.items.len;
        messages_val = .{ .array = messages };
    }

    const deployed_model = try meter.deployment(aa, ctx.model, ctx.accounts);
    const extra_overrides_tools = common.extraOverridesKey(ctx.request_extra, "tools");
    const use_cached_tools = use_fast and !extra_overrides_tools and ctx.cached_tools_json != null;

    var body: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &body, "model", deployed_model);
    try json_util.putValue(aa, &body, "messages", messages_val);
    if (use_cached_tools) {
        try json_util.putString(aa, &body, "tools", "<tools>");
    } else {
        const wire_tools = try convertTools(aa, ctx.tools_spec);
        try json_util.putValue(aa, &body, "tools", .{ .array = wire_tools });
    }
    try json_util.putBool(aa, &body, "stream", ctx.stream);

    if (ctx.stream and !ctx.no_stream_options) {
        var so: json_util.ObjectMap = .empty;
        try json_util.putBool(aa, &so, "include_usage", true);
        try json_util.putValue(aa, &body, "stream_options", .{ .object = so });
    }

    if (ctx.max_output_tokens) |mot| {
        if (mot > 0) {
            const max_key = if (is_cerebras or startsWithAnyIgnoreCase(slug, &.{ "o1", "o3", "o4", "gpt-5", "gpt-6" }))
                "max_completion_tokens"
            else
                "max_tokens";
            try json_util.putInt(aa, &body, max_key, @intCast(@min(mot, @as(u64, std.math.maxInt(i64)))));
        }
    }

    const effort_fields = try chatEffortFields(aa, ctx.reasoning_effort, host, slug);
    var eff_it = effort_fields.iterator();
    while (eff_it.next()) |entry| {
        try body.put(aa, entry.key_ptr.*, entry.value_ptr.*);
    }

    try common.applyRequestExtra(aa, &body, ctx.request_extra);

    const body_val: Value = .{ .object = body };
    const effective_stream = json_util.getBool(body_val, "stream") orelse ctx.stream;
    const tools_json: ?[]const u8 = if (use_cached_tools)
        try aa.dupe(u8, ctx.cached_tools_json.?)
    else if (body.get("tools")) |tv|
        try json_util.stringify(aa, tv)
    else
        null;
    const system_prompt = try aa.dupe(u8, ctx.system_prompt);
    const trace_body: Value = if (use_fast) .null else body_val;
    const trace_frame: Value = if (use_fast) body_val else .null;
    const body_json = if (use_fast)
        try json_util.stringifyObjectWithRawArrayAndField(
            aa,
            body,
            "messages",
            wire_slices,
            if (tools_json != null) "tools" else null,
            tools_json,
        )
    else
        try json_util.stringify(aa, body_val);

    var hdrs: std.ArrayList(mod.Header) = .empty;
    try common.upsertHeader(aa, &hdrs, "Content-Type", "application/json");
    try common.upsertHeader(aa, &hdrs, "User-Agent", ctx.user_agent);
    if (ctx.token) |tok| {
        if (tok.len > 0) {
            const auth_val = try std.fmt.allocPrint(aa, "Bearer {s}", .{tok});
            try common.upsertHeader(aa, &hdrs, "Authorization", auth_val);
        }
    }
    if (hostMatchesSuffix(host, "openrouter.ai")) {
        const uuid36 = json_util.formatUuid36(ctx.session_id);
        try common.upsertHeader(aa, &hdrs, "x-session-id", &uuid36);
    }
    for (ctx.extra_headers) |eh| {
        try common.upsertHeader(aa, &hdrs, eh.name, eh.value);
    }

    const trimmed_base = std.mem.trimEnd(u8, ctx.api_base, "/");
    const url = try std.fmt.allocPrint(aa, "{s}/chat/completions", .{trimmed_base});

    const headers_slice = try hdrs.toOwnedSlice(aa);
    return .{
        .arena = arena,
        .url = url,
        .headers = headers_slice,
        .body_json = body_json,
        .trace_body = trace_body,
        .trace_frame = trace_frame,
        .wire_items_json = wire_slices,
        .wire_item_hashes = wire_hashes,
        .tools_json = tools_json,
        .system_prompt = system_prompt,
        .trace_key = "messages",
        .cache_points = &.{},
        .wire_message_count = wire_message_count,
        .stream = effective_stream,
    };
}

fn extractReplyText(allocator: Allocator, content_opt: ?Value) Allocator.Error![]u8 {
    const content = content_opt orelse return allocator.dupe(u8, "");
    switch (content) {
        .string => |s| return allocator.dupe(u8, s),
        .array => |arr| {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            for (arr.items) |p| {
                if (p != .object) continue;
                const t = json_util.getString(p, "type") orelse continue;
                if (std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "output_text")) {
                    if (json_util.getString(p, "text")) |txt| {
                        try out.appendSlice(allocator, txt);
                    }
                }
            }
            return out.toOwnedSlice(allocator);
        },
        else => return allocator.dupe(u8, ""),
    }
}

/// Digests a normalized Chat `ModelResponse` into transcript items, tool calls, and reply text.
pub fn digest(gpa: Allocator, resp: *const mod.ModelResponse, keep_reasoning: bool) Allocator.Error!mod.DigestResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var msg: Value = if (resp.output == .object and resp.output.object.count() > 0)
        try json_util.clone(aa, resp.output)
    else blk: {
        var obj: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &obj, "role", "assistant");
        try json_util.putString(aa, &obj, "content", "");
        break :blk .{ .object = obj };
    };

    if (!keep_reasoning and msg == .object) {
        for (REASONING_KEYS) |k| {
            _ = msg.object.orderedRemove(k);
        }
    }

    var calls: std.ArrayList(mod.ToolCall) = .empty;
    if (json_util.getArray(msg, "tool_calls")) |tcs| {
        for (tcs) |c| {
            if (c != .object) continue;
            const cid = json_util.getString(c, "id") orelse "";
            const fn_val = c.object.get("function") orelse .null;
            const name = json_util.getString(fn_val, "name") orelse "";
            const raw_args = json_util.getString(fn_val, "arguments") orelse "";
            const args = if (raw_args.len > 0) raw_args else "{}";
            try calls.append(aa, .{
                .call_id = try aa.dupe(u8, cid),
                .name = try aa.dupe(u8, name),
                .arguments = try aa.dupe(u8, args),
                .invalid = null,
            });
        }
    }

    const reply_text = try extractReplyText(aa, if (msg == .object) msg.object.get("content") else null);
    const new_items = try aa.alloc(Value, 1);
    new_items[0] = msg;

    const calls_slice = try calls.toOwnedSlice(aa);
    return .{
        .arena = arena,
        .new_items = new_items,
        .calls = calls_slice,
        .reply_text = reply_text,
    };
}

/// Parses Chat Completions `usage` into `meter.Usage`, supporting OpenRouter/DeepSeek/OpenAI fields.
pub fn parseUsage(u_val: ?Value) meter.Usage {
    const u = u_val orelse return .{};
    if (u != .object) return .{};

    const prompt_details: Value = if (u.object.get("prompt_tokens_details")) |d|
        (if (d == .object) d else .null)
    else
        .null;
    const comp_details: Value = if (u.object.get("completion_tokens_details")) |d|
        (if (d == .object) d else .null)
    else
        .null;

    const cached_detail = common.getOptU64(prompt_details, "cached_tokens");
    const cached_hit = common.getOptU64(u, "prompt_cache_hit_tokens");
    const cached: ?u64 = if (cached_detail) |cd|
        (if (cd > 0) cd else (cached_hit orelse cd))
    else
        cached_hit;

    const written_detail = common.getU64(prompt_details, "cache_write_tokens");
    const written = if (written_detail > 0) written_detail else common.getU64(u, "cache_write_tokens");

    const cost: ?f64 = if (json_util.getFloat(u, "cost")) |c|
        (if (std.math.isFinite(c) and c >= 0.0) c else null)
    else
        null;

    return .{
        .input_tokens = common.getU64(u, "prompt_tokens"),
        .cached_tokens = cached,
        .cache_write_tokens = written,
        .output_tokens = common.getU64(u, "completion_tokens"),
        .reasoning_tokens = common.getU64(comp_details, "reasoning_tokens"),
        .reported_cost_usd = cost,
    };
}

fn buildStreamFailureInfo(gpa: Allocator, err_val: Value) Allocator.Error!mod.StreamFailureInfo {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();

    var err_obj_val: Value = undefined;
    if (err_val == .object) {
        err_obj_val = err_val;
    } else {
        var eo: json_util.ObjectMap = .empty;
        const msg = switch (err_val) {
            .string => |s| s,
            else => try json_util.stringify(sa, err_val),
        };
        try json_util.putString(sa, &eo, "message", msg);
        err_obj_val = .{ .object = eo };
    }

    var code: ?[]u8 = null;
    errdefer if (code) |c| gpa.free(c);

    if (err_obj_val == .object) {
        if (err_obj_val.object.get("code")) |cv| {
            switch (cv) {
                .string => |s| if (s.len > 0) {
                    code = try gpa.dupe(u8, s);
                },
                .integer => |i| {
                    code = try std.fmt.allocPrint(gpa, "{d}", .{i});
                },
                else => {},
            }
        }
        if (code == null) {
            if (json_util.getString(err_obj_val, "type")) |ts| {
                if (ts.len > 0) code = try gpa.dupe(u8, ts);
            }
        }
    }

    var wrapper: json_util.ObjectMap = .empty;
    try json_util.putValue(sa, &wrapper, "error", err_obj_val);
    const body = try json_util.stringify(gpa, Value{ .object = wrapper });
    errdefer gpa.free(body);

    const retry_after_s = mod.extractRetryAfterMs(gpa, body);
    return .{
        .code = code,
        .body = body,
        .retry_after_s = retry_after_s,
    };
}

/// Validates and parses a non-streamed HTTP 200 Chat Completions JSON reply (`check_json_reply` + `from_json`).
pub fn parseNonStreamJson(
    gpa: Allocator,
    raw: []const u8,
    failure_out: *?mod.StreamFailureInfo,
) mod.StreamError!mod.ModelResponse {
    failure_out.* = null;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const aa = arena.allocator();

    const parsed = json_util.parseLeaky(aa, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };

    if (parsed != .object) return error.StreamInterrupted;

    if (parsed.object.get("error")) |err_val| {
        if (isTruthy(err_val)) {
            failure_out.* = try buildStreamFailureInfo(gpa, err_val);
            return error.StreamFailure;
        }
    }

    const choices = json_util.getArray(parsed, "choices") orelse return error.StreamInterrupted;
    if (choices.len == 0) return error.StreamInterrupted;
    const choice = choices[0];
    if (choice != .object) return error.StreamInterrupted;
    const msg = choice.object.get("message") orelse return error.StreamInterrupted;
    if (msg != .object) return error.StreamInterrupted;
    const finish_val = choice.object.get("finish_reason") orelse return error.StreamInterrupted;
    if (finish_val == .null) return error.StreamInterrupted;

    var out: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &out, "role", "assistant");

    if (msg.object.get("content")) |c| {
        if (isTruthy(c)) {
            try json_util.putValue(aa, &out, "content", c);
        } else {
            try json_util.putString(aa, &out, "content", "");
        }
    } else {
        try json_util.putString(aa, &out, "content", "");
    }

    if (msg.object.get("tool_calls")) |tcs| {
        if (isTruthy(tcs)) {
            try json_util.putValue(aa, &out, "tool_calls", tcs);
        }
    }

    if (msg.object.get("reasoning_content")) |rc| {
        if (isTruthy(rc)) {
            try json_util.putValue(aa, &out, "reasoning_content", rc);
        } else if (msg.object.get("reasoning")) |r| {
            if (isTruthy(r)) try json_util.putValue(aa, &out, "reasoning_content", r);
        }
    } else if (msg.object.get("reasoning")) |r| {
        if (isTruthy(r)) try json_util.putValue(aa, &out, "reasoning_content", r);
    }

    if (msg.object.get("reasoning_details")) |rd| {
        if (isTruthy(rd)) {
            try json_util.putValue(aa, &out, "reasoning_details", rd);
        }
    }

    const finish_reason = if (finish_val == .string) finish_val.string else null;
    const is_length = finish_reason != null and std.mem.eql(u8, finish_reason.?, "length");
    const is_refusal = isTruthy(msg.object.get("refusal")) or
        (finish_reason != null and std.mem.eql(u8, finish_reason.?, "content_filter"));

    var refusal_val: ?Value = null;
    if (is_refusal) {
        var ro: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &ro, "type", "refusal");
        refusal_val = .{ .object = ro };
    }

    var incomplete_val: ?Value = null;
    if (is_length) {
        var io: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &io, "reason", "length");
        incomplete_val = .{ .object = io };
    }

    return .{
        .arena = arena,
        .output = .{ .object = out },
        .usage = parseUsage(parsed.object.get("usage")),
        .model = json_util.getString(parsed, "model"),
        .status = if (is_length) .incomplete else .completed,
        .stop_reason = finish_reason,
        .incomplete_details = incomplete_val,
        .refusal = refusal_val,
    };
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn scalarValueEql(a: Value, b: Value) bool {
    return switch (a) {
        .string => |sa| b == .string and std.mem.eql(u8, sa, b.string),
        .integer => |ia| b == .integer and ia == b.integer,
        .bool => |ba| b == .bool and ba == b.bool,
        else => false,
    };
}

/// Linear-time accumulator for streamed indexed dicts (such as OpenRouter `reasoning_details`).
/// String concat fields (`text`, `summary`, `data`, `signature`) append into `gpa`-backed buffers
/// instead of `O(K^2)` arena reallocations, and are materialized into JSON once at `finish()`.
const StreamListSlot = struct {
    base: json_util.ObjectMap = .empty,
    text_buf: std.ArrayList(u8) = .empty,
    has_text: bool = false,
    summary_buf: std.ArrayList(u8) = .empty,
    has_summary: bool = false,
    data_buf: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    signature_buf: std.ArrayList(u8) = .empty,
    has_signature: bool = false,

    const FieldBuf = struct {
        buf: *std.ArrayList(u8),
        seen: *bool,
    };

    fn deinit(self: *StreamListSlot, gpa: Allocator) void {
        self.text_buf.deinit(gpa);
        self.summary_buf.deinit(gpa);
        self.data_buf.deinit(gpa);
        self.signature_buf.deinit(gpa);
    }

    fn fieldBuf(self: *StreamListSlot, key: []const u8) ?FieldBuf {
        if (std.mem.eql(u8, key, "text")) return .{ .buf = &self.text_buf, .seen = &self.has_text };
        if (std.mem.eql(u8, key, "summary")) return .{ .buf = &self.summary_buf, .seen = &self.has_summary };
        if (std.mem.eql(u8, key, "data")) return .{ .buf = &self.data_buf, .seen = &self.has_data };
        if (std.mem.eql(u8, key, "signature")) return .{ .buf = &self.signature_buf, .seen = &self.has_signature };
        return null;
    }

    fn applyItem(self: *StreamListSlot, gpa: Allocator, aa: Allocator, item: Value, is_initial: bool) Allocator.Error!void {
        if (item != .object) return;
        var it = item.object.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            if (self.fieldBuf(k)) |fb| {
                if (v == .string) {
                    try fb.buf.appendSlice(gpa, v.string);
                    fb.seen.* = true;
                    continue;
                } else if (v != .null) {
                    fb.buf.clearRetainingCapacity();
                    fb.seen.* = false;
                } else if (!is_initial) {
                    continue;
                }
            }
            if (!is_initial and v == .null) continue;
            if (self.base.get(k)) |prev| {
                if (scalarValueEql(prev, v)) continue;
            }
            try self.base.put(aa, try aa.dupe(u8, k), try json_util.clone(aa, v));
        }
    }

    fn toValue(self: *const StreamListSlot, ra: Allocator) Allocator.Error!Value {
        var out = (try json_util.clone(ra, Value{ .object = self.base })).object;
        if (self.has_text) try json_util.putString(ra, &out, "text", self.text_buf.items);
        if (self.has_summary) try json_util.putString(ra, &out, "summary", self.summary_buf.items);
        if (self.has_data) try json_util.putString(ra, &out, "data", self.data_buf.items);
        if (self.has_signature) try json_util.putString(ra, &out, "signature", self.signature_buf.items);
        return .{ .object = out };
    }
};

fn mergeStreamListSlots(
    gpa: Allocator,
    aa: Allocator,
    acc: *std.ArrayList(StreamListSlot),
    incoming: Value,
) Allocator.Error!void {
    if (incoming != .array) return;
    for (incoming.array.items) |item| {
        if (item != .object) continue;
        const idx_val = item.object.get("index");
        const matched_idx: ?usize = blk: {
            if (idx_val) |iv| {
                if (iv == .integer and iv.integer >= 0) {
                    const incoming_type = json_util.getString(item, "type");
                    for (acc.items, 0..) |*slot, pos| {
                        const slot_idx = slot.base.get("index") orelse continue;
                        if (slot_idx != .integer or slot_idx.integer != iv.integer) continue;
                        const existing_type = json_util.getString(.{ .object = slot.base }, "type");
                        if (optStrEql(existing_type, incoming_type)) {
                            break :blk pos;
                        }
                    }
                }
            }
            break :blk null;
        };

        if (matched_idx) |u_idx| {
            try acc.items[u_idx].applyItem(gpa, aa, item, false);
        } else {
            var slot = StreamListSlot{};
            errdefer slot.deinit(gpa);
            try slot.applyItem(gpa, aa, item, true);
            try acc.append(gpa, slot);
        }
    }
}

fn mergeJsonObjectBounded(
    aa: Allocator,
    dst: *json_util.ObjectMap,
    src: json_util.ObjectMap,
    depth: u16,
) Allocator.Error!void {
    var it = src.iterator();
    while (it.next()) |ve| {
        const k = ve.key_ptr.*;
        const v = ve.value_ptr.*;
        if (v == .object and depth < json_util.MAX_JSON_DEPTH) {
            if (dst.getPtr(k)) |existing| {
                if (existing.* == .object) {
                    try mergeJsonObjectBounded(aa, &existing.object, v.object, depth + 1);
                    continue;
                }
            }
        }
        try dst.put(aa, try aa.dupe(u8, k), try json_util.clone(aa, v));
    }
}

const FastToolCallDelta = struct {
    index: i64,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
};

const FastChatDelta = struct {
    model: ?[]const u8 = null,
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    tool_call: ?FastToolCallDelta = null,
};

/// Zero-allocation `std.json.Scanner` fast path for text, reasoning, and single tool-call
/// argument-delta Chat Completions SSE chunks (skipping vendor metadata such as OpenRouter
/// `native_finish_reason` and vLLM/SGLang `stop_reason`/`matched_stop`).
/// Falls back cleanly to full `json_util.parse` whenever `usage`, `finish_reason`, `refusal`,
/// `reasoning_details`, `error`, multiple choices/tool calls, extra tool-call fields (e.g.
/// Gemini `extra_content.google.thought_signature`), or oversized escapes appear.
fn tryScanFastChatDelta(
    raw: []const u8,
    content_buf: []u8,
    rc_buf: []u8,
    r_buf: []u8,
    args_buf: []u8,
) ?FastChatDelta {
    var fba_buf: [json_util.SCANNER_STACK_BYTES]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    var scanner = std.json.Scanner.initCompleteInput(fba.allocator(), raw);

    const first = scanner.next() catch return null;
    if (first != .object_begin) return null;

    var out = FastChatDelta{};
    var saw_choice = false;

    while (true) {
        const peek = scanner.peekNextTokenType() catch return null;
        if (peek == .object_end) {
            _ = scanner.next() catch return null;
            break;
        }
        const key = json_util.scanSimpleKey(&scanner) orelse return null;
        if (std.mem.eql(u8, key, "error") or std.mem.eql(u8, key, "usage")) {
            const vp = scanner.peekNextTokenType() catch return null;
            if (vp == .null) {
                _ = scanner.next() catch return null;
            } else {
                return null;
            }
        } else if (std.mem.eql(u8, key, "model")) {
            const vp = scanner.peekNextTokenType() catch return null;
            if (vp == .string) {
                out.model = json_util.scanSimpleKey(&scanner) orelse return null;
            } else if (vp == .null) {
                _ = scanner.next() catch return null;
            } else {
                return null;
            }
        } else if (std.mem.eql(u8, key, "choices")) {
            const arr_open = scanner.next() catch return null;
            if (arr_open != .array_begin) return null;
            const elem_peek = scanner.peekNextTokenType() catch return null;
            if (elem_peek != .object_begin) return null;
            _ = scanner.next() catch return null; // .object_begin
            saw_choice = true;

            while (true) {
                const cp = scanner.peekNextTokenType() catch return null;
                if (cp == .object_end) {
                    _ = scanner.next() catch return null;
                    break;
                }
                const ckey = json_util.scanSimpleKey(&scanner) orelse return null;
                if (std.mem.eql(u8, ckey, "finish_reason")) {
                    const vp = scanner.peekNextTokenType() catch return null;
                    if (vp == .null) {
                        _ = scanner.next() catch return null;
                    } else {
                        return null;
                    }
                } else if (std.mem.eql(u8, ckey, "delta")) {
                    const d_open = scanner.next() catch return null;
                    if (d_open != .object_begin) return null;
                    while (true) {
                        const dp = scanner.peekNextTokenType() catch return null;
                        if (dp == .object_end) {
                            _ = scanner.next() catch return null;
                            break;
                        }
                        const dkey = json_util.scanSimpleKey(&scanner) orelse return null;
                        if (std.mem.eql(u8, dkey, "content")) {
                            const vp = scanner.peekNextTokenType() catch return null;
                            if (vp == .string) {
                                out.content = json_util.scanStringInto(&scanner, content_buf) orelse return null;
                            } else if (vp == .null) {
                                _ = scanner.next() catch return null;
                                out.content = null;
                            } else {
                                return null;
                            }
                        } else if (std.mem.eql(u8, dkey, "reasoning_content")) {
                            const vp = scanner.peekNextTokenType() catch return null;
                            if (vp == .string) {
                                out.reasoning_content = json_util.scanStringInto(&scanner, rc_buf) orelse return null;
                            } else if (vp == .null) {
                                _ = scanner.next() catch return null;
                                out.reasoning_content = null;
                            } else {
                                return null;
                            }
                        } else if (std.mem.eql(u8, dkey, "reasoning")) {
                            const vp = scanner.peekNextTokenType() catch return null;
                            if (vp == .string) {
                                out.reasoning = json_util.scanStringInto(&scanner, r_buf) orelse return null;
                            } else if (vp == .null) {
                                _ = scanner.next() catch return null;
                                out.reasoning = null;
                            } else {
                                return null;
                            }
                        } else if (std.mem.eql(u8, dkey, "refusal") or
                            std.mem.eql(u8, dkey, "reasoning_details"))
                        {
                            const vp = scanner.peekNextTokenType() catch return null;
                            if (vp == .null) {
                                _ = scanner.next() catch return null;
                            } else {
                                return null;
                            }
                        } else if (std.mem.eql(u8, dkey, "tool_calls")) {
                            const vp = scanner.peekNextTokenType() catch return null;
                            if (vp == .null) {
                                _ = scanner.next() catch return null;
                            } else if (vp == .array_begin) {
                                if (out.tool_call != null) return null;
                                _ = scanner.next() catch return null; // .array_begin
                                const tc_peek = scanner.peekNextTokenType() catch return null;
                                if (tc_peek == .array_end) {
                                    _ = scanner.next() catch return null;
                                } else if (tc_peek == .object_begin) {
                                    _ = scanner.next() catch return null; // .object_begin
                                    var tc_idx: ?i64 = null;
                                    var tc_id: ?[]const u8 = null;
                                    var tc_name: ?[]const u8 = null;
                                    var tc_args: ?[]const u8 = null;
                                    var saw_fn = false;

                                    while (true) {
                                        const tp = scanner.peekNextTokenType() catch return null;
                                        if (tp == .object_end) {
                                            _ = scanner.next() catch return null;
                                            break;
                                        }
                                        const tkey = json_util.scanSimpleKey(&scanner) orelse return null;
                                        if (std.mem.eql(u8, tkey, "index")) {
                                            tc_idx = json_util.scanInt(&scanner) orelse return null;
                                        } else if (std.mem.eql(u8, tkey, "type")) {
                                            const tvp = scanner.peekNextTokenType() catch return null;
                                            if (tvp == .string or tvp == .null) {
                                                scanner.skipValue() catch return null;
                                            } else {
                                                return null;
                                            }
                                        } else if (std.mem.eql(u8, tkey, "id")) {
                                            const tvp = scanner.peekNextTokenType() catch return null;
                                            if (tvp == .string) {
                                                tc_id = json_util.scanSimpleKey(&scanner) orelse return null;
                                            } else if (tvp == .null) {
                                                _ = scanner.next() catch return null;
                                            } else {
                                                return null;
                                            }
                                        } else if (std.mem.eql(u8, tkey, "function")) {
                                            const fn_open = scanner.next() catch return null;
                                            if (fn_open != .object_begin) return null;
                                            saw_fn = true;
                                            while (true) {
                                                const fp = scanner.peekNextTokenType() catch return null;
                                                if (fp == .object_end) {
                                                    _ = scanner.next() catch return null;
                                                    break;
                                                }
                                                const fkey = json_util.scanSimpleKey(&scanner) orelse return null;
                                                if (std.mem.eql(u8, fkey, "arguments")) {
                                                    const fvp = scanner.peekNextTokenType() catch return null;
                                                    if (fvp == .string) {
                                                        tc_args = json_util.scanStringInto(&scanner, args_buf) orelse return null;
                                                    } else if (fvp == .null) {
                                                        _ = scanner.next() catch return null;
                                                        tc_args = null;
                                                    } else {
                                                        return null;
                                                    }
                                                } else if (std.mem.eql(u8, fkey, "name")) {
                                                    const fvp = scanner.peekNextTokenType() catch return null;
                                                    if (fvp == .string) {
                                                        tc_name = json_util.scanSimpleKey(&scanner) orelse return null;
                                                    } else if (fvp == .null) {
                                                        _ = scanner.next() catch return null;
                                                        tc_name = null;
                                                    } else {
                                                        return null;
                                                    }
                                                } else {
                                                    return null;
                                                }
                                            }
                                        } else {
                                            // Unknown tool-call field (e.g. `extra_content`) -> DOM fallback to preserve `slot.extra`.
                                            return null;
                                        }
                                    }

                                    const tc_arr_end = scanner.next() catch return null;
                                    if (tc_arr_end != .array_end) return null; // >1 tool call -> DOM fallback
                                    if (tc_idx == null or !saw_fn) return null;
                                    out.tool_call = .{
                                        .index = tc_idx.?,
                                        .id = tc_id,
                                        .name = tc_name,
                                        .arguments = tc_args,
                                    };
                                } else {
                                    return null;
                                }
                            } else {
                                return null;
                            }
                        } else {
                            // Unknown delta keys (e.g. `role`, vendor annotations) are ignored by the DOM path too.
                            scanner.skipValue() catch return null;
                        }
                    }
                } else {
                    // Unknown choice keys (e.g. `index`, `logprobs`, OpenRouter `native_finish_reason`, vLLM `stop_reason`/`matched_stop`).
                    scanner.skipValue() catch return null;
                }
            }

            const arr_end = scanner.next() catch return null;
            if (arr_end != .array_end) return null; // more than 1 choice -> fall back
        } else {
            scanner.skipValue() catch return null;
        }
    }

    const end_tok = scanner.next() catch return null;
    if (end_tok != .end_of_document) return null;
    if (!saw_choice) return null;
    return out;
}

/// Incremental SSE assembler for Chat Completions streams.
/// Feed raw HTTP body chunks via `feed()`, then call `finish()` at EOF to obtain a self-contained `ModelResponse`.
pub const StreamAssembler = struct {
    const CallSlot = struct {
        index: i64,
        id: ?[]const u8 = null,
        name: std.ArrayList(u8) = .empty,
        arguments: std.ArrayList(u8) = .empty,
        extra: json_util.ObjectMap = .empty,

        fn deinit(self: *CallSlot, gpa: Allocator) void {
            self.name.deinit(gpa);
            self.arguments.deinit(gpa);
        }
    };

    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    parser: sse.Parser,
    callback: ?mod.StreamCallback,

    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    reasoning_details: std.ArrayList(StreamListSlot) = .empty,
    calls: std.ArrayList(CallSlot) = .empty,

    model: ?[]const u8 = null,
    finish_reason: ?[]const u8 = null,
    usage: meter.Usage = .{},
    done: bool = false,
    failed: bool = false,
    started_reasoning: bool = false,
    refused: bool = false,
    failure: ?mod.StreamFailureInfo = null,

    pub fn init(gpa: Allocator, callback: ?mod.StreamCallback) StreamAssembler {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .parser = sse.Parser.init(gpa),
            .callback = callback,
        };
    }

    pub fn deinit(self: *StreamAssembler) void {
        if (self.failure) |*f| {
            f.deinit(self.gpa);
            self.failure = null;
        }
        self.parser.deinit();
        self.content.deinit(self.gpa);
        self.reasoning.deinit(self.gpa);
        for (self.reasoning_details.items) |*slot| slot.deinit(self.gpa);
        self.reasoning_details.deinit(self.gpa);
        for (self.calls.items) |*slot| slot.deinit(self.gpa);
        self.calls.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn isDone(self: *const StreamAssembler) bool {
        return self.done or self.failed;
    }

    /// Transfers ownership of any recorded `StreamFailureInfo` to the caller.
    pub fn takeFailure(self: *StreamAssembler) ?mod.StreamFailureInfo {
        const out = self.failure;
        self.failure = null;
        return out;
    }

    pub fn feed(self: *StreamAssembler, chunk: []const u8) anyerror!void {
        if (self.failed) return error.StreamFailure;
        if (self.done) return;
        try self.parser.feed(chunk, self, onSseEvent);
    }

    pub fn finish(self: *StreamAssembler) anyerror!mod.ModelResponse {
        if (!self.done and !self.failed) {
            try self.parser.finish(self, onSseEvent);
        }
        if (self.failed or self.failure != null) {
            return error.StreamFailure;
        }
        if (!self.done and self.finish_reason == null) {
            return error.StreamInterrupted;
        }

        if (self.started_reasoning) {
            try self.emitEvent(.{ .kind = "response.reasoning_summary_part.done" });
        }
        try self.emitEvent(.{ .kind = "response.output_item.done" });
        try self.emitEvent(.{ .kind = "response.completed" });

        var resp_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer resp_arena.deinit();
        const ra = resp_arena.allocator();

        var msg: json_util.ObjectMap = .empty;
        try json_util.putString(ra, &msg, "role", "assistant");

        if (self.content.items.len > 0) {
            try json_util.putString(ra, &msg, "content", self.content.items);
        } else if (self.calls.items.len > 0) {
            try json_util.putString(ra, &msg, "content", "");
        } else {
            try json_util.putValue(ra, &msg, "content", .null);
        }

        if (self.calls.items.len > 0) {
            const sorted = try ra.alloc(CallSlot, self.calls.items.len);
            @memcpy(sorted, self.calls.items);
            std.sort.heap(CallSlot, sorted, {}, struct {
                fn lessThan(_: void, a: CallSlot, b: CallSlot) bool {
                    return a.index < b.index;
                }
            }.lessThan);

            var tcs = json_util.Array.init(ra);
            try tcs.ensureTotalCapacity(sorted.len);
            for (sorted, 0..) |slot, n| {
                var tc_obj: json_util.ObjectMap = .empty;
                const call_id = if (slot.id) |id|
                    (if (id.len > 0) try ra.dupe(u8, id) else try std.fmt.allocPrint(ra, "call_{d}", .{n}))
                else
                    try std.fmt.allocPrint(ra, "call_{d}", .{n});
                try tc_obj.put(ra, try ra.dupe(u8, "id"), .{ .string = call_id });
                try json_util.putString(ra, &tc_obj, "type", "function");

                var fn_obj: json_util.ObjectMap = .empty;
                try json_util.putString(ra, &fn_obj, "name", slot.name.items);
                try json_util.putString(ra, &fn_obj, "arguments", slot.arguments.items);
                try json_util.putValue(ra, &tc_obj, "function", .{ .object = fn_obj });

                var eit = slot.extra.iterator();
                while (eit.next()) |entry| {
                    try tc_obj.put(ra, try ra.dupe(u8, entry.key_ptr.*), try json_util.clone(ra, entry.value_ptr.*));
                }
                try tcs.append(.{ .object = tc_obj });
            }
            try json_util.putValue(ra, &msg, "tool_calls", .{ .array = tcs });
        }

        if (self.reasoning.items.len > 0) {
            try json_util.putString(ra, &msg, "reasoning_content", self.reasoning.items);
        }
        if (self.reasoning_details.items.len > 0) {
            var rd_arr = json_util.Array.init(ra);
            try rd_arr.ensureTotalCapacity(self.reasoning_details.items.len);
            for (self.reasoning_details.items) |*slot| {
                try rd_arr.append(try slot.toValue(ra));
            }
            try json_util.putValue(ra, &msg, "reasoning_details", .{ .array = rd_arr });
        }

        const is_length = self.finish_reason != null and std.mem.eql(u8, self.finish_reason.?, "length");
        const is_refusal = self.refused or
            (self.finish_reason != null and std.mem.eql(u8, self.finish_reason.?, "content_filter"));

        var refusal_val: ?Value = null;
        if (is_refusal) {
            var ro: json_util.ObjectMap = .empty;
            try json_util.putString(ra, &ro, "type", "refusal");
            refusal_val = .{ .object = ro };
        }

        var incomplete_val: ?Value = null;
        if (is_length) {
            var io: json_util.ObjectMap = .empty;
            try json_util.putString(ra, &io, "reason", "length");
            incomplete_val = .{ .object = io };
        }

        const model_s: ?[]const u8 = if (self.model) |m| try ra.dupe(u8, m) else null;
        const stop_s: ?[]const u8 = if (self.finish_reason) |fr| try ra.dupe(u8, fr) else null;
        return .{
            .arena = resp_arena,
            .output = .{ .object = msg },
            .usage = self.usage,
            .model = model_s,
            .status = if (is_length) .incomplete else .completed,
            .stop_reason = stop_s,
            .incomplete_details = incomplete_val,
            .refusal = refusal_val,
        };
    }

    fn emitEvent(self: *StreamAssembler, ev: mod.StreamEvent) anyerror!void {
        if (self.callback) |cb| {
            try cb.emit(ev);
        }
    }

    fn findOrAddSlot(self: *StreamAssembler, idx: i64) Allocator.Error!*CallSlot {
        for (self.calls.items) |*slot| {
            if (slot.index == idx) return slot;
        }
        try self.calls.append(self.gpa, .{ .index = idx });
        return &self.calls.items[self.calls.items.len - 1];
    }

    fn onSseEvent(self: *StreamAssembler, ev: sse.Event) anyerror!void {
        if (self.failed) return error.StreamFailure;
        if (self.done) return;

        const trimmed = std.mem.trim(u8, ev.data, " \t\r\n");
        if (std.mem.eql(u8, trimmed, "[DONE]")) {
            self.done = true;
            return;
        }

        // Zero-alloc `std.json.Scanner` fast path for text, reasoning, and single tool-call deltas.
        var content_buf: [1024]u8 = undefined;
        var rc_buf: [1024]u8 = undefined;
        var r_buf: [1024]u8 = undefined;
        var args_buf: [1024]u8 = undefined;
        if (tryScanFastChatDelta(ev.data, &content_buf, &rc_buf, &r_buf, &args_buf)) |fast| {
            if (fast.model) |m| {
                if (m.len > 0 and (self.model == null or !std.mem.eql(u8, self.model.?, m))) {
                    self.model = try self.arena.allocator().dupe(u8, m);
                }
            }
            const reasoning_piece: ?[]const u8 = blk: {
                if (fast.reasoning_content) |rc| if (rc.len > 0) break :blk rc;
                if (fast.reasoning) |r| if (r.len > 0) break :blk r;
                break :blk null;
            };
            if (reasoning_piece) |piece| {
                if (!self.started_reasoning) {
                    self.started_reasoning = true;
                    try self.emitEvent(.{ .kind = "response.reasoning_summary_part.added" });
                }
                try self.reasoning.appendSlice(self.gpa, piece);
                try self.emitEvent(.{
                    .kind = "response.reasoning_summary_text.delta",
                    .delta = piece,
                });
            }
            if (fast.content) |piece| {
                if (piece.len > 0) {
                    try self.content.appendSlice(self.gpa, piece);
                    try self.emitEvent(.{
                        .kind = "response.output_text.delta",
                        .delta = piece,
                    });
                }
            }
            if (fast.tool_call) |tc| {
                const slot = try self.findOrAddSlot(tc.index);
                if (tc.id) |id_str| {
                    if (id_str.len > 0 and (slot.id == null or !std.mem.eql(u8, slot.id.?, id_str))) {
                        slot.id = try self.arena.allocator().dupe(u8, id_str);
                    }
                }
                if (tc.name) |n| {
                    if (n.len > 0) try slot.name.appendSlice(self.gpa, n);
                }
                if (tc.arguments) |a| {
                    if (a.len > 0) try slot.arguments.appendSlice(self.gpa, a);
                }
            }
            return;
        }

        var parsed = json_util.parse(self.gpa, ev.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return, // skip non-JSON SSE keepalive/status payloads
        };
        defer parsed.deinit();

        const chunk = parsed.value;
        if (chunk != .object) return;

        if (chunk.object.get("error")) |err_val| {
            if (isTruthy(err_val)) {
                if (self.failure) |*old| old.deinit(self.gpa);
                self.failure = try buildStreamFailureInfo(self.gpa, err_val);
                self.failed = true;
                self.done = true;
                return error.StreamFailure;
            }
        }

        const aa = self.arena.allocator();

        if (json_util.getString(chunk, "model")) |m| {
            if (m.len > 0 and (self.model == null or !std.mem.eql(u8, self.model.?, m))) {
                self.model = try aa.dupe(u8, m);
            }
        }

        if (chunk.object.get("usage")) |u_val| {
            if (isTruthy(u_val)) {
                self.usage = parseUsage(u_val);
            }
        }

        const choices = json_util.getArray(chunk, "choices") orelse return;
        for (choices) |choice| {
            if (choice != .object) continue;

            if (choice.object.get("delta")) |delta| {
                if (delta == .object) {
                    if (isTruthy(delta.object.get("refusal"))) {
                        self.refused = true;
                    }

                    if (delta.object.get("reasoning_details")) |rd| {
                        if (isTruthy(rd)) {
                            try mergeStreamListSlots(self.gpa, aa, &self.reasoning_details, rd);
                        }
                    }

                    const reasoning_piece: ?[]const u8 = blk: {
                        if (json_util.getString(delta, "reasoning_content")) |rc| {
                            if (rc.len > 0) break :blk rc;
                        }
                        if (json_util.getString(delta, "reasoning")) |r| {
                            if (r.len > 0) break :blk r;
                        }
                        break :blk null;
                    };
                    if (reasoning_piece) |piece| {
                        if (!self.started_reasoning) {
                            self.started_reasoning = true;
                            try self.emitEvent(.{ .kind = "response.reasoning_summary_part.added" });
                        }
                        try self.reasoning.appendSlice(self.gpa, piece);
                        try self.emitEvent(.{
                            .kind = "response.reasoning_summary_text.delta",
                            .delta = piece,
                        });
                    }

                    if (json_util.getString(delta, "content")) |piece| {
                        if (piece.len > 0) {
                            try self.content.appendSlice(self.gpa, piece);
                            try self.emitEvent(.{
                                .kind = "response.output_text.delta",
                                .delta = piece,
                            });
                        }
                    }

                    if (json_util.getArray(delta, "tool_calls")) |tcs| {
                        for (tcs) |tc| {
                            if (tc != .object) continue;
                            const idx = json_util.getInt(tc, "index") orelse @as(i64, @intCast(self.calls.items.len));
                            const slot = try self.findOrAddSlot(idx);

                            if (json_util.getString(tc, "id")) |id_str| {
                                if (id_str.len > 0 and (slot.id == null or !std.mem.eql(u8, slot.id.?, id_str))) {
                                    slot.id = try aa.dupe(u8, id_str);
                                }
                            }

                            if (tc.object.get("function")) |fn_val| {
                                if (fn_val == .object) {
                                    if (json_util.getString(fn_val, "name")) |n| {
                                        if (n.len > 0) try slot.name.appendSlice(self.gpa, n);
                                    }
                                    if (json_util.getString(fn_val, "arguments")) |a| {
                                        if (a.len > 0) try slot.arguments.appendSlice(self.gpa, a);
                                    }
                                }
                            }

                            // Preserve arbitrary vendor tool-call fields (e.g. Gemini `extra_content.google.thought_signature`).
                            var tcit = tc.object.iterator();
                            while (tcit.next()) |entry| {
                                const k = entry.key_ptr.*;
                                const v = entry.value_ptr.*;
                                if (v == .null) continue;
                                if (std.mem.eql(u8, k, "index") or
                                    std.mem.eql(u8, k, "id") or
                                    std.mem.eql(u8, k, "type") or
                                    std.mem.eql(u8, k, "function"))
                                {
                                    continue;
                                }
                                if (v == .object) {
                                    if (slot.extra.getPtr(k)) |existing| {
                                        if (existing.* == .object) {
                                            try mergeJsonObjectBounded(aa, &existing.object, v.object, 1);
                                            continue;
                                        }
                                    }
                                }
                                try slot.extra.put(aa, try aa.dupe(u8, k), try json_util.clone(aa, v));
                            }
                        }
                    }
                }
            }

            if (json_util.getString(choice, "finish_reason")) |fr| {
                if (fr.len > 0 and (self.finish_reason == null or !std.mem.eql(u8, self.finish_reason.?, fr))) {
                    self.finish_reason = try aa.dupe(u8, fr);
                }
            }
        }
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

fn testToolsSpec(allocator: Allocator) !Value {
    return json_util.parseLeaky(allocator,
        \\[{"type":"function","name":"bash","description":"run",
        \\  "parameters":{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}}]
    );
}

fn headerValue(headers: []const mod.Header, name: []const u8) ?[]const u8 {
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    }
    return null;
}

test "chat helpers: user, note, addNote, toolResult, openCalls, pairCalls, stripImages, stripReasoning" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // user() with all input_text collapses to bare string
    const text_parts = try json_util.parseLeaky(aa,
        \\[{"type":"input_text","text":"hello "},{"type":"input_text","text":"world"}]
    );
    const u_str = try user(aa, text_parts.array.items);
    try std.testing.expectEqualStrings("user", json_util.getString(u_str, "role").?);
    try std.testing.expectEqualStrings("hello world", json_util.getString(u_str, "content").?);

    // user() with input_image builds list of text and image_url objects
    const mm_parts = try json_util.parseLeaky(aa,
        \\[{"type":"input_text","text":"look"},{"type":"input_image","image_url":"data:image/png;base64,QUJD"}]
    );
    const u_mm = try user(aa, mm_parts.array.items);
    const mm_arr = json_util.getArray(u_mm, "content").?;
    try std.testing.expectEqual(@as(usize, 2), mm_arr.len);
    try std.testing.expectEqualStrings("text", json_util.getString(mm_arr[0], "type").?);
    try std.testing.expectEqualStrings("look", json_util.getString(mm_arr[0], "text").?);
    try std.testing.expectEqualStrings("image_url", json_util.getString(mm_arr[1], "type").?);
    try std.testing.expectEqualStrings(
        "data:image/png;base64,QUJD",
        json_util.getString(mm_arr[1].object.get("image_url").?, "url").?,
    );

    // note, addNote, toolResult, openCalls, pairCalls
    var items: std.ArrayList(Value) = .empty;
    try items.append(aa, u_mm);
    const asst = try json_util.parseLeaky(aa,
        \\{"role":"assistant","content":"","reasoning_content":"plan","reasoning":"r","reasoning_details":[{"type":"reasoning.text","text":"d"}],
        \\ "tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}},
        \\               {"id":"c2","type":"function","function":{"name":"bash","arguments":"{\"command\":\"pwd\"}"}}]}
    );
    try items.append(aa, asst);
    try items.append(aa, try toolResult(aa, "c1", "ok"));
    try addNote(aa, &items, "[harness] turn 1");

    const open = try openCalls(gpa, items.items);
    defer {
        for (open) |s| gpa.free(s);
        gpa.free(open);
    }
    try std.testing.expectEqual(@as(usize, 1), open.len);
    try std.testing.expectEqualStrings("c2", open[0]);

    const paired = try pairCalls(aa, &items, transcript.NO_RESULT);
    try std.testing.expectEqual(@as(usize, 1), paired);
    // addNote folded `[harness] turn 1` into trailing `role: "tool"` (c1), preserving KV prefix!
    try std.testing.expectEqual(@as(usize, 4), items.items.len);
    // Missing tool result for c2 inserted right after assistant at index 2
    try std.testing.expectEqualStrings("tool", json_util.getString(items.items[2], "role").?);
    try std.testing.expectEqualStrings("c2", json_util.getString(items.items[2], "tool_call_id").?);
    try std.testing.expectEqualStrings(transcript.NO_RESULT, json_util.getString(items.items[2], "content").?);
    // Existing c1 tool result now at index 3 with folded harness note
    try std.testing.expectEqualStrings("c1", json_util.getString(items.items[3], "tool_call_id").?);
    try std.testing.expectEqualStrings("ok\n[harness] turn 1", json_util.getString(items.items[3], "content").?);

    // addNote after non-tool message still appends a user message
    try addNote(aa, &items, "[harness] second note");
    try std.testing.expectEqual(@as(usize, 4), items.items.len);
    try std.testing.expectEqualStrings("ok\n[harness] turn 1\n[harness] second note", json_util.getString(items.items[3], "content").?);
    try items.append(aa, try json_util.parseLeaky(aa,
        \\{"role":"assistant","content":"done"}
    ));
    try addNote(aa, &items, "[harness] after reply");
    try std.testing.expectEqual(@as(usize, 6), items.items.len);
    try std.testing.expectEqualStrings("user", json_util.getString(items.items[5], "role").?);
    try std.testing.expectEqualStrings("[harness] after reply", json_util.getString(items.items[5], "content").?);

    // openCalls now empty
    const open_after = try openCalls(gpa, items.items);
    defer gpa.free(open_after);
    try std.testing.expectEqual(@as(usize, 0), open_after.len);

    // stripImages & stripReasoning
    const img_removed = try stripImages(aa, &items);
    try std.testing.expectEqual(@as(usize, 1), img_removed);
    const stripped_part = json_util.getArray(items.items[0], "content").?[1];
    try std.testing.expectEqualStrings("text", json_util.getString(stripped_part, "type").?);
    try std.testing.expectEqualStrings(transcript.IMAGE_REMOVED, json_util.getString(stripped_part, "text").?);

    const r_removed = stripReasoning(&items);
    try std.testing.expectEqual(@as(usize, 3), r_removed);
    try std.testing.expect(!items.items[1].object.contains("reasoning_content"));
    try std.testing.expect(!items.items[1].object.contains("reasoning"));
    try std.testing.expect(!items.items[1].object.contains("reasoning_details"));
}

test "chat normalizeImages repairs nested wrappers, input_image, anthropic image without mutating transcript" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const items = try json_util.parseLeaky(aa,
        \\[
        \\  {"role":"user","content":[
        \\    {"type":"image_url","image_url":{"url":"https://ok.example/a.png","detail":"high"}},
        \\    {"type":"image_url","image_url":{"type":"image_url","image_url":{"url":"https://nested.example/b.png","detail":"low"}}},
        \\    {"type":"input_image","image_url":"data:image/png;base64,QUJD","detail":"auto","cache_control":{"type":"ephemeral"}},
        \\    {"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"//8="}},
        \\    {"type":"image","source":{"type":"url","url":"https://ant.example/c.webp"}},
        \\    {"type":"image_url","image_url":{"url":""},"cache_control":{"type":"ephemeral"}},
        \\    {"type":"image","source":{"type":"base64","media_type":"text/plain","data":"abc"}}
        \\  ]}
        \\]
    );
    const before_json = try json_util.stringify(aa, items);

    const norm = try normalizeImages(aa, items.array.items);
    const blocks = json_util.getArray(norm.items[0], "content").?;
    try std.testing.expectEqual(@as(usize, 7), blocks.len);

    // 0: valid image_url preserved
    try std.testing.expectEqualStrings("https://ok.example/a.png", json_util.getString(blocks[0].object.get("image_url").?, "url").?);
    try std.testing.expectEqualStrings("high", json_util.getString(blocks[0].object.get("image_url").?, "detail").?);

    // 1: nested wrapper unwrapped + detail preserved
    try std.testing.expectEqualStrings("image_url", json_util.getString(blocks[1], "type").?);
    try std.testing.expectEqualStrings("https://nested.example/b.png", json_util.getString(blocks[1].object.get("image_url").?, "url").?);
    try std.testing.expectEqualStrings("low", json_util.getString(blocks[1].object.get("image_url").?, "detail").?);

    // 2: input_image converted + cache_control preserved
    try std.testing.expectEqualStrings("image_url", json_util.getString(blocks[2], "type").?);
    try std.testing.expectEqualStrings("data:image/png;base64,QUJD", json_util.getString(blocks[2].object.get("image_url").?, "url").?);
    try std.testing.expectEqualStrings("auto", json_util.getString(blocks[2].object.get("image_url").?, "detail").?);
    try std.testing.expectEqualStrings("ephemeral", json_util.getString(blocks[2].object.get("cache_control").?, "type").?);

    // 3: Anthropic base64 image -> data URL
    try std.testing.expectEqualStrings("image_url", json_util.getString(blocks[3], "type").?);
    try std.testing.expectEqualStrings("data:image/jpeg;base64,//8=", json_util.getString(blocks[3].object.get("image_url").?, "url").?);

    // 4: Anthropic URL image
    try std.testing.expectEqualStrings("image_url", json_util.getString(blocks[4], "type").?);
    try std.testing.expectEqualStrings("https://ant.example/c.webp", json_util.getString(blocks[4].object.get("image_url").?, "url").?);

    // 5: broken empty url -> fallback text with cache_control preserved
    try std.testing.expectEqualStrings("text", json_util.getString(blocks[5], "type").?);
    try std.testing.expectEqualStrings(IMAGE_NOT_SENT_MSG, json_util.getString(blocks[5], "text").?);
    try std.testing.expectEqualStrings("ephemeral", json_util.getString(blocks[5].object.get("cache_control").?, "type").?);

    // 6: invalid media_type -> fallback text
    try std.testing.expectEqualStrings("text", json_util.getString(blocks[6], "type").?);
    try std.testing.expectEqualStrings(IMAGE_NOT_SENT_MSG, json_util.getString(blocks[6], "text").?);

    // Original transcript untouched
    const after_json = try json_util.stringify(aa, items);
    try std.testing.expectEqualStrings(before_json, after_json);
}

test "chat future model generations automatically get interleaved reasoning" {
    const future_slugs = [_][]const u8{
        "deepseek-v5-pro",
        "kimi-k4",
        "glm-6",
        "qwen5-max",
        "minimax-m4",
        "deepseek-reasoner",
        "deepseek-r2",
        "deepseek-v3.2",
        "deepseek-flash",
        "glm-4.5-air",
        "qwq-32b",
    };
    for (future_slugs) |slug| {
        const res = chatSendsReasoning(.auto, "proxy.local", slug, &.{});
        try std.testing.expect(res.send);
    }

    // Non-interleaved slugs on generic proxy
    for ([_][]const u8{ "deepseek-v3", "glm-4.4", "qwen2.5-coder", "gpt-4o", "llama-3.3-70b" }) |slug| {
        const res = chatSendsReasoning(.auto, "proxy.local", slug, &.{});
        try std.testing.expect(!res.send);
    }

    // fill_empty semantics
    try std.testing.expect(chatSendsReasoning(.auto, "proxy.local", "deepseek-v5-pro", &.{}).fill_empty);
    try std.testing.expect(chatSendsReasoning(.auto, "proxy.local", "kimi-k4", &.{}).fill_empty);
    try std.testing.expect(chatSendsReasoning(.auto, "proxy.local", "glm-6", &.{}).fill_empty);
    try std.testing.expect(!chatSendsReasoning(.auto, "proxy.local", "minimax-m4", &.{}).fill_empty);
    try std.testing.expect(!chatSendsReasoning(.auto, "proxy.local", "qwen5-max", &.{}).fill_empty);

    // OpenRouter auto-enables send_reasoning; .off disables both
    try std.testing.expect(chatSendsReasoning(.auto, "openrouter.ai", "gpt-4o", &.{}).send);
    const forced_off = chatSendsReasoning(.off, "api.deepseek.com", "deepseek-v4-pro", &.{});
    try std.testing.expect(!forced_off.send and !forced_off.fill_empty);
    const forced_on = chatSendsReasoning(.on, "127.0.0.1", "llama-3", &.{});
    try std.testing.expect(forced_on.send and !forced_on.fill_empty);

    // Existing reasoning_details in transcript forces interleaved under .auto
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const with_rd = try json_util.parseLeaky(arena.allocator(),
        \\[{"role":"assistant","content":"hi","reasoning_details":[{"type":"reasoning.text","text":"x"}]}]
    );
    try std.testing.expect(chatSendsReasoning(.auto, "proxy.local", "custom-model", with_rd.array.items).send);
}

test "chat preserves selected effort across all vendors and handles none/off" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    const tools_spec = try testToolsSpec(aa);

    const efforts = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };
    const cases = [_]struct { host: []const u8, model: []const u8 }{
        .{ .host = "https://openrouter.ai/api/v1", .model = "anthropic/claude-opus-5-5" },
        .{ .host = "https://api.deepseek.com/v1", .model = "deepseek-v4-pro" },
        .{ .host = "https://api.moonshot.ai/v1", .model = "kimi-k3.1-pro" },
        .{ .host = "https://api.z.ai/api/paas/v4", .model = "glm-5.3" },
        .{ .host = "https://dashscope.aliyuncs.com/compatible-mode/v1", .model = "qwen3.8-max" },
        .{ .host = "https://api.mistral.ai/v1", .model = "mistral-large-4" },
        .{ .host = "https://api.mistral.ai/v1", .model = "mistral-medium-3" },
        .{ .host = "https://api.groq.com/openai/v1", .model = "gpt-oss-120b" },
        .{ .host = "https://generativelanguage.googleapis.com/v1beta/openai", .model = "gemini-4-carbon" },
        .{ .host = "https://generativelanguage.googleapis.com/v1beta/openai", .model = "gemini-4-neon" },
        .{ .host = "https://gateway.invalid/v1", .model = "gpt-6-astra" },
        .{ .host = "https://gateway.invalid/v1", .model = "gemini-3-pro" },
    };

    for (cases) |c| {
        for (efforts) |eff| {
            var req = try buildRequest(gpa, .{
                .provider = .openai_chat,
                .model = c.model,
                .api_base = c.host,
                .system_prompt = "You are a test agent.",
                .tools_spec = tools_spec,
                .items = &.{},
                .session_id = "00000000000040008000000000000001",
                .reasoning_effort = eff,
            });
            defer req.deinit();

            const sent = if (errors.containsIgnoreCase(c.host, "openrouter.ai"))
                json_util.getString(req.trace_body.object.get("reasoning").?, "effort").?
            else
                json_util.getString(req.trace_body, "reasoning_effort").?;
            try std.testing.expectEqualStrings(eff, sent);
        }
    }

    // Verify off/none vendor quirks directly
    const or_off = try chatEffortFields(aa, "off", "openrouter.ai", "anthropic/claude-opus-5-5");
    try std.testing.expectEqualStrings("none", json_util.getString(or_off.get("reasoning").?, "effort").?);

    const ds_off = try chatEffortFields(aa, "none", "api.deepseek.com", "deepseek-v4-pro");
    try std.testing.expectEqualStrings("disabled", json_util.getString(ds_off.get("thinking").?, "type").?);
    try std.testing.expect(!ds_off.contains("reasoning_effort"));

    const k3_off = try chatEffortFields(aa, "off", "api.moonshot.ai", "kimi-k3.1-pro");
    try std.testing.expectEqual(@as(usize, 0), k3_off.count());
    const k27_off = try chatEffortFields(aa, "off", "api.moonshot.ai", "kimi-k2.7-code");
    try std.testing.expectEqualStrings("enabled", json_util.getString(k27_off.get("thinking").?, "type").?);
    const k26_off = try chatEffortFields(aa, "off", "api.moonshot.ai", "kimi-k2.6");
    try std.testing.expectEqualStrings("disabled", json_util.getString(k26_off.get("thinking").?, "type").?);

    const glm53_off = try chatEffortFields(aa, "off", "api.z.ai", "glm-5.3");
    try std.testing.expectEqualStrings("enabled", json_util.getString(glm53_off.get("thinking").?, "type").?);
    try std.testing.expect(!glm53_off.contains("reasoning_effort"));
    const glm5_off = try chatEffortFields(aa, "off", "api.z.ai", "glm-5");
    try std.testing.expectEqualStrings("disabled", json_util.getString(glm5_off.get("thinking").?, "type").?);

    const mm31 = try chatEffortFields(aa, "high", "api.minimax.io", "minimax-m3.1-flash");
    try std.testing.expectEqual(@as(usize, 0), mm31.count());
    const mm3_on = try chatEffortFields(aa, "high", "api.minimax.io", "minimax-m3");
    try std.testing.expectEqualStrings("adaptive", json_util.getString(mm3_on.get("thinking").?, "type").?);
    const mm3_off = try chatEffortFields(aa, "off", "api.minimax.io", "minimax-m3");
    try std.testing.expectEqualStrings("disabled", json_util.getString(mm3_off.get("thinking").?, "type").?);

    const qwen_off = try chatEffortFields(aa, "off", "dashscope.aliyuncs.com", "qwen3.8-max");
    try std.testing.expectEqual(@as(?bool, false), json_util.getBool(.{ .object = qwen_off }, "enable_thinking"));

    const ml4_off = try chatEffortFields(aa, "off", "api.mistral.ai", "mistral-large-4");
    try std.testing.expectEqual(@as(usize, 0), ml4_off.count());
    const mm3_mistral_off = try chatEffortFields(aa, "off", "api.mistral.ai", "mistral-medium-3");
    try std.testing.expectEqualStrings("none", json_util.getString(.{ .object = mm3_mistral_off }, "reasoning_effort").?);

    const groq_qwen_off = try chatEffortFields(aa, "off", "api.groq.com", "qwen3-32b");
    try std.testing.expectEqualStrings("none", json_util.getString(.{ .object = groq_qwen_off }, "reasoning_effort").?);
    const groq_oss_off = try chatEffortFields(aa, "off", "api.groq.com", "gpt-oss-120b");
    try std.testing.expectEqual(@as(usize, 0), groq_oss_off.count());

    const gem_off = try chatEffortFields(aa, "off", "generativelanguage.googleapis.com", "gemini-4-neon");
    try std.testing.expectEqual(@as(usize, 0), gem_off.count());
}

test "chat mistral normalizes 9-char tool IDs, handles collisions, and bridges tool to user turn" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const items = try json_util.parseLeaky(aa,
        \\[
        \\  {"role":"user","content":"hi"},
        \\  {"role":"assistant","content":"","tool_calls":[
        \\    {"id":"call_very_long_responses_id|with|pipes_123456","type":"function",
        \\     "function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]},
        \\  {"role":"tool","tool_call_id":"call_very_long_responses_id|with|pipes_123456","content":"ok"},
        \\  {"role":"user","content":"[harness] turn 1"}
        \\]
    );

    var req = try buildRequest(gpa, .{
        .provider = .openai_chat,
        .model = "mistral-large-4",
        .api_base = "https://api.mistral.ai/v1",
        .system_prompt = "You are a test agent.",
        .tools_spec = try testToolsSpec(aa),
        .items = items.array.items,
        .session_id = "00000000000040008000000000000001",
    });
    defer req.deinit();

    const msgs = json_util.getArray(req.trace_body, "messages").?;
    try std.testing.expectEqual(@as(usize, 6), msgs.len);
    const tc_id = json_util.getString(json_util.getArray(msgs[2], "tool_calls").?[0], "id").?;
    try std.testing.expectEqual(@as(usize, 9), tc_id.len);
    for (tc_id) |c| try std.testing.expect(std.ascii.isAlphanumeric(c));
    try std.testing.expectEqualStrings(tc_id, json_util.getString(msgs[3], "tool_call_id").?);

    // Bridge assistant("Done.") inserted between tool (index 3) and user (index 5)
    try std.testing.expectEqualStrings("assistant", json_util.getString(msgs[4], "role").?);
    try std.testing.expectEqualStrings("Done.", json_util.getString(msgs[4], "content").?);
    try std.testing.expectEqualStrings("user", json_util.getString(msgs[5], "role").?);

    // Deterministic collision test for mistralToolId
    var id_map = std.StringHashMap([]u8).init(aa);
    const id1 = try mistralToolId(aa, "call_12345_alpha", &id_map);
    const id2 = try mistralToolId(aa, "call_12345_beta", &id_map);
    const id2_again = try mistralToolId(aa, "call_12345_beta", &id_map);
    try std.testing.expectEqual(@as(usize, 9), id1.len);
    try std.testing.expectEqual(@as(usize, 9), id2.len);
    try std.testing.expect(!std.mem.eql(u8, id1, id2));
    try std.testing.expectEqualStrings(id2, id2_again);
}

test "chat buildRequest: request_extra override, openrouter anthropic cache, headers, max_completion_tokens, fill_empty" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    const tools_spec = try testToolsSpec(aa);

    // 1. request_extra always overrides vendor effort fields
    const extra = try json_util.parseLeaky(aa, "{\"reasoning_effort\":\"low\",\"temperature\":0.2}");
    var req_extra = try buildRequest(gpa, .{
        .provider = .openai_chat,
        .model = "qwen3.8-max",
        .api_base = "https://dashscope.aliyuncs.com/compatible-mode/v1/",
        .system_prompt = "sys",
        .tools_spec = tools_spec,
        .items = &.{},
        .session_id = "00000000000040008000000000000001",
        .reasoning_effort = "high",
        .request_extra = extra,
        .no_stream_options = true,
        .token = "sk-test",
    });
    defer req_extra.deinit();
    try std.testing.expectEqualStrings("https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions", req_extra.url);
    try std.testing.expectEqualStrings("low", json_util.getString(req_extra.trace_body, "reasoning_effort").?);
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(req_extra.trace_body, "enable_thinking"));
    try std.testing.expect(!req_extra.trace_body.object.contains("stream_options"));
    try std.testing.expectEqualStrings("Bearer sk-test", headerValue(req_extra.headers, "Authorization").?);

    // 2. OpenRouter + anthropic/* cache marking + x-session-id UUID header
    const or_items = try json_util.parseLeaky(aa, "[{\"role\":\"user\",\"content\":\"hello\"}]");
    var req_or = try buildRequest(gpa, .{
        .provider = .openai_chat,
        .model = "anthropic/claude-opus-5-5",
        .api_base = "https://openrouter.ai/api/v1",
        .system_prompt = "system prompt",
        .tools_spec = tools_spec,
        .items = or_items.array.items,
        .session_id = "00000000000040008000000000000001",
    });
    defer req_or.deinit();
    try std.testing.expectEqualStrings(
        "00000000-0000-4000-8000-000000000001",
        headerValue(req_or.headers, "x-session-id").?,
    );
    const or_msgs = json_util.getArray(req_or.trace_body, "messages").?;
    try std.testing.expectEqual(@as(usize, 2), or_msgs.len);
    const sys_c = json_util.getArray(or_msgs[0], "content").?;
    try std.testing.expectEqualStrings("ephemeral", json_util.getString(sys_c[0].object.get("cache_control").?, "type").?);
    const last_c = json_util.getArray(or_msgs[1], "content").?;
    try std.testing.expectEqualStrings("ephemeral", json_util.getString(last_c[0].object.get("cache_control").?, "type").?);

    // 3. DeepSeek fill_empty, empty assistant skip, null content -> "", tool array flattening, max_tokens
    const ds_items = try json_util.parseLeaky(aa,
        \\[
        \\  {"role":"user","content":"run"},
        \\  {"role":"assistant","content":null},
        \\  {"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{}"}}]},
        \\  {"role":"tool","tool_call_id":"c1","content":[{"type":"text","text":"line1\n"},{"type":"text","text":"line2"}]}
        \\]
    );
    var req_ds = try buildRequest(gpa, .{
        .provider = .openai_chat,
        .model = "deepseek-v4-pro",
        .api_base = "https://api.deepseek.com/v1",
        .system_prompt = "sys",
        .tools_spec = tools_spec,
        .items = ds_items.array.items,
        .session_id = "00000000000040008000000000000001",
        .max_output_tokens = 4096,
    });
    defer req_ds.deinit();
    const ds_msgs = json_util.getArray(req_ds.trace_body, "messages").?;
    // system + user + assistant(tool_calls) + tool (empty assistant skipped!)
    try std.testing.expectEqual(@as(usize, 4), ds_msgs.len);
    try std.testing.expectEqualStrings("", json_util.getString(ds_msgs[2], "content").?);
    try std.testing.expectEqualStrings("", json_util.getString(ds_msgs[2], "reasoning_content").?);
    try std.testing.expectEqualStrings("line1\nline2", json_util.getString(ds_msgs[3], "content").?);
    try std.testing.expectEqual(@as(?i64, 4096), json_util.getInt(req_ds.trace_body, "max_tokens"));

    // 4. GPT-6 uses max_completion_tokens + account deployment prefix
    var req_gpt = try buildRequest(gpa, .{
        .provider = .openai_chat,
        .model = "gw-gpt-6-astra",
        .api_base = "https://gateway.invalid/v1",
        .system_prompt = "sys",
        .tools_spec = tools_spec,
        .items = &.{},
        .session_id = "00000000000040008000000000000001",
        .max_output_tokens = 8192,
        .accounts = &.{.{ .prefix = "gw-", .account = "team-a" }},
    });
    defer req_gpt.deinit();
    try std.testing.expectEqualStrings("gw/gpt-6-astra@team-a", json_util.getString(req_gpt.trace_body, "model").?);
    try std.testing.expectEqual(@as(?i64, 8192), json_util.getInt(req_gpt.trace_body, "max_tokens"));

    var req_gpt5 = try buildRequest(gpa, .{
        .provider = .openai_chat,
        .model = "openai/gpt-5.6-sol",
        .api_base = "https://gateway.invalid/v1",
        .system_prompt = "sys",
        .tools_spec = tools_spec,
        .items = &.{},
        .session_id = "00000000000040008000000000000001",
        .max_output_tokens = 8192,
    });
    defer req_gpt5.deinit();
    try std.testing.expectEqual(@as(?i64, 8192), json_util.getInt(req_gpt5.trace_body, "max_completion_tokens"));
}

test "chat stream handles split tool args, gemini thought_signature, openrouter reasoning_details and cost" {
    const gpa = std.testing.allocator;

    const EventLog = struct {
        alloc: Allocator,
        kinds: std.ArrayList([]u8) = .empty,
        deltas: std.ArrayList(?[]u8) = .empty,

        fn deinit(self: *@This()) void {
            for (self.kinds.items) |k| self.alloc.free(k);
            self.kinds.deinit(self.alloc);
            for (self.deltas.items) |d| if (d) |s| self.alloc.free(s);
            self.deltas.deinit(self.alloc);
        }

        fn onEvent(ctx: *anyopaque, ev: mod.StreamEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.kinds.append(self.alloc, try self.alloc.dupe(u8, ev.kind));
            try self.deltas.append(self.alloc, if (ev.delta) |d| try self.alloc.dupe(u8, d) else null);
        }
    };

    var log = EventLog{ .alloc = gpa };
    defer log.deinit();

    const stream_data =
        ": keepalive comment\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"step 1 \"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"index\":0,\"type\":\"reasoning.text\",\"text\":\"partA\"}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"index\":0,\"type\":\"reasoning.text\",\"text\":\"partB\"}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_gem_1\",\"type\":\"function\",\"function\":{\"name\":\"ba\",\"arguments\":\"{\\\"com\"},\"extra_content\":{\"google\":{\"thought_signature\":\"sig-xyz\"}}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"sh\",\"arguments\":\"mand\\\": \\\"ls\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":1200,\"completion_tokens\":45,\"cost\":0.0042,\"prompt_tokens_details\":{\"cached_tokens\":900}}}\n\n" ++
        "data: [DONE]\n\n";

    var assembler = StreamAssembler.init(gpa, .{ .ctx = &log, .func = EventLog.onEvent });
    defer assembler.deinit();

    // Feed 1 byte at a time to stress SSE boundary splitting
    for (stream_data) |b| {
        try assembler.feed(&.{b});
    }
    var resp = try assembler.finish();
    defer resp.deinit();

    const msg = resp.output;
    try std.testing.expectEqualStrings("step 1 ", json_util.getString(msg, "reasoning_content").?);
    const rd = json_util.getArray(msg, "reasoning_details").?;
    try std.testing.expectEqual(@as(usize, 1), rd.len);
    try std.testing.expectEqualStrings("partApartB", json_util.getString(rd[0], "text").?);

    const tc = json_util.getArray(msg, "tool_calls").?[0];
    try std.testing.expectEqualStrings("call_gem_1", json_util.getString(tc, "id").?);
    try std.testing.expectEqualStrings("bash", json_util.getString(tc.object.get("function").?, "name").?);
    try std.testing.expectEqualStrings("{\"command\": \"ls\"}", json_util.getString(tc.object.get("function").?, "arguments").?);
    try std.testing.expectEqualStrings(
        "sig-xyz",
        json_util.getString(tc.object.get("extra_content").?.object.get("google").?, "thought_signature").?,
    );

    try std.testing.expectEqual(@as(u64, 1200), resp.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 900), resp.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 45), resp.usage.output_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0042), resp.usage.reported_cost_usd.?, 1e-9);
    try std.testing.expectEqual(mod.ResponseStatus.completed, resp.status);

    // Verify stream events relayed in order
    try std.testing.expectEqual(@as(usize, 5), log.kinds.items.len);
    try std.testing.expectEqualStrings("response.reasoning_summary_part.added", log.kinds.items[0]);
    try std.testing.expectEqualStrings("response.reasoning_summary_text.delta", log.kinds.items[1]);
    try std.testing.expectEqualStrings("step 1 ", log.deltas.items[1].?);
    try std.testing.expectEqualStrings("response.reasoning_summary_part.done", log.kinds.items[2]);
    try std.testing.expectEqualStrings("response.output_item.done", log.kinds.items[3]);
    try std.testing.expectEqualStrings("response.completed", log.kinds.items[4]);

    // Digest with keep_reasoning = true and false
    var d_keep = try digest(gpa, &resp, true);
    defer d_keep.deinit();
    try std.testing.expectEqual(@as(usize, 1), d_keep.new_items.len);
    try std.testing.expect(d_keep.new_items[0].object.contains("reasoning_content"));
    try std.testing.expectEqual(@as(usize, 1), d_keep.calls.len);
    try std.testing.expectEqualStrings("call_gem_1", d_keep.calls[0].call_id);
    try std.testing.expectEqualStrings("bash", d_keep.calls[0].name);
    try std.testing.expectEqualStrings("{\"command\": \"ls\"}", d_keep.calls[0].arguments);

    var d_strip = try digest(gpa, &resp, false);
    defer d_strip.deinit();
    try std.testing.expect(!d_strip.new_items[0].object.contains("reasoning_content"));
    try std.testing.expect(!d_strip.new_items[0].object.contains("reasoning_details"));
}

test "chat stream raises on mid-stream error or truncated EOF and maps length/refusal" {
    const gpa = std.testing.allocator;

    // 1. Mid-stream vendor error -> StreamFailure
    {
        var assembler = StreamAssembler.init(gpa, null);
        defer assembler.deinit();
        try std.testing.expectError(
            error.StreamFailure,
            assembler.feed("data: {\"error\":{\"code\":\"overloaded\",\"message\":\"busy\"}}\n\n"),
        );
        var info = assembler.takeFailure().?;
        defer info.deinit(gpa);
        try std.testing.expectEqualStrings("overloaded", info.code.?);
        try std.testing.expect(std.mem.indexOf(u8, info.body, "busy") != null);
    }

    // 2. Truncated EOF without [DONE] or finish_reason -> StreamInterrupted
    {
        var assembler = StreamAssembler.init(gpa, null);
        defer assembler.deinit();
        try assembler.feed("data: {\"choices\":[{\"delta\":{\"content\":\"half\"}}]}\n\n");
        try std.testing.expectError(error.StreamInterrupted, assembler.finish());
    }

    // 3. finish_reason == "length" -> incomplete
    {
        var assembler = StreamAssembler.init(gpa, null);
        defer assembler.deinit();
        try assembler.feed("data: {\"model\":\"deepseek-v4-pro\",\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":\"length\"}]}\n\n");
        var resp = try assembler.finish();
        defer resp.deinit();
        try std.testing.expectEqual(mod.ResponseStatus.incomplete, resp.status);
        try std.testing.expectEqualStrings("length", json_util.getString(resp.incomplete_details.?, "reason").?);
        try std.testing.expect(resp.refusal == null);
    }

    // 4. content_filter / refusal -> refusal object + output_text.delta relay + out-of-order tool_calls fallback IDs
    {
        const TextCollector = struct {
            alloc: Allocator,
            text: std.ArrayList(u8) = .empty,
            fn onEv(ctx: *anyopaque, ev: mod.StreamEvent) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (std.mem.eql(u8, ev.kind, "response.output_text.delta")) {
                    if (ev.delta) |d| try self.text.appendSlice(self.alloc, d);
                }
            }
        };
        var tc_log = TextCollector{ .alloc = gpa };
        defer tc_log.text.deinit(gpa);

        var assembler = StreamAssembler.init(gpa, .{ .ctx = &tc_log, .func = TextCollector.onEv });
        defer assembler.deinit();
        try assembler.feed(
            "data: {\"choices\":[{\"delta\":{\"content\":\"hi \",\"refusal\":\"nope\"}}]}\n\n" ++
                "data: {\"choices\":[{\"delta\":{\"content\":\"there\",\"tool_calls\":[" ++
                "{\"index\":1,\"function\":{\"name\":\"b\",\"arguments\":\"{}\"},\"vendor\":{\"k1\":\"v1\"}}," ++
                "{\"index\":0,\"function\":{\"name\":\"a\",\"arguments\":\"{}\"}}" ++
                "]}}]}\n\n" ++
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"vendor\":{\"k2\":\"v2\"}}]},\"finish_reason\":\"content_filter\"}]}\n\n",
        );
        var resp = try assembler.finish();
        defer resp.deinit();
        try std.testing.expectEqualStrings("hi there", tc_log.text.items);
        try std.testing.expect(resp.refusal != null);
        try std.testing.expectEqualStrings("refusal", json_util.getString(resp.refusal.?, "type").?);

        const tcs = json_util.getArray(resp.output, "tool_calls").?;
        try std.testing.expectEqual(@as(usize, 2), tcs.len);
        // Sorted by index: index 0 -> call_0 ("a"), index 1 -> call_1 ("b") with merged vendor dict
        try std.testing.expectEqualStrings("call_0", json_util.getString(tcs[0], "id").?);
        try std.testing.expectEqualStrings("a", json_util.getString(tcs[0].object.get("function").?, "name").?);
        try std.testing.expectEqualStrings("call_1", json_util.getString(tcs[1], "id").?);
        try std.testing.expectEqualStrings("b", json_util.getString(tcs[1].object.get("function").?, "name").?);
        try std.testing.expectEqualStrings("v1", json_util.getString(tcs[1].object.get("vendor").?, "k1").?);
        try std.testing.expectEqualStrings("v2", json_util.getString(tcs[1].object.get("vendor").?, "k2").?);
    }
}

test "chat parseNonStreamJson and parseUsage" {
    const gpa = std.testing.allocator;

    // Complete non-stream JSON reply
    var fail: ?mod.StreamFailureInfo = null;
    var resp = try parseNonStreamJson(
        gpa,
        \\{"model":"deepseek-v4-pro",
        \\ "choices":[{"message":{"role":"assistant","content":"done","reasoning":"thought"},
        \\             "finish_reason":"stop"}],
        \\ "usage":{"prompt_tokens":500,"prompt_cache_hit_tokens":300,"completion_tokens":40,
        \\          "prompt_tokens_details":{"cache_write_tokens":50},
        \\          "completion_tokens_details":{"reasoning_tokens":15},"cost":0.0015}}
    ,
        &fail,
    );
    defer resp.deinit();
    try std.testing.expect(fail == null);
    try std.testing.expectEqualStrings("deepseek-v4-pro", resp.model.?);
    try std.testing.expectEqualStrings("done", json_util.getString(resp.output, "content").?);
    try std.testing.expectEqualStrings("thought", json_util.getString(resp.output, "reasoning_content").?);
    try std.testing.expectEqual(@as(u64, 500), resp.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 300), resp.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 50), resp.usage.cache_write_tokens);
    try std.testing.expectEqual(@as(u64, 40), resp.usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 15), resp.usage.reasoning_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0015), resp.usage.reported_cost_usd.?, 1e-9);

    // Non-stream JSON with error body & retry_after_ms
    try std.testing.expectError(
        error.StreamFailure,
        parseNonStreamJson(
            gpa,
            "{\"error\":{\"type\":\"rate_limit\",\"message\":\"slow down\",\"retry_after_ms\":2500}}",
            &fail,
        ),
    );
    try std.testing.expect(fail != null);
    defer fail.?.deinit(gpa);
    try std.testing.expectEqualStrings("rate_limit", fail.?.code.?);
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), fail.?.retry_after_s.?, 1e-9);

    // Unfinished non-stream JSON (finish_reason null) -> StreamInterrupted
    var fail2: ?mod.StreamFailureInfo = null;
    try std.testing.expectError(
        error.StreamInterrupted,
        parseNonStreamJson(gpa, "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"x\"},\"finish_reason\":null}]}", &fail2),
    );

    // Invalid JSON -> InvalidJson
    try std.testing.expectError(
        error.InvalidJson,
        parseNonStreamJson(gpa, "{not json", &fail2),
    );
}

test "chat WireCache fast-path byte parity across reasoning modes, OpenRouter cache, request_extra, and zero-alloc SSE scanner" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    const tools_spec = try testToolsSpec(aa);

    var tr = transcript.Transcript.init(gpa);
    defer tr.deinit();

    const seed = try json_util.parseLeaky(aa,
        \\[
        \\ {"role":"user","content":[{"type":"text","text":"look"},{"type":"input_image","image_url":"data:image/png;base64,QUJD"}]},
        \\ {"role":"assistant","content":null},
        \\ {"role":"assistant","content":null,"reasoning":"plan","tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{}"}}]},
        \\ {"role":"tool","tool_call_id":"c1","content":[{"type":"text","text":"out1\n"},{"type":"text","text":"out2"}]},
        \\ {"role":"user","content":"done?"}
        \\]
    );
    for (seed.array.items) |it| try tr.appendClone(it);

    // 1. DeepSeek fill_empty + reasoning enabled vs send_reasoning = .off (tag switch invalidates cache automatically!)
    const ds_ctx = mod.RequestContext{
        .provider = .openai_chat,
        .model = "deepseek-v4-pro",
        .api_base = "https://api.deepseek.com/v1",
        .system_prompt = "sys",
        .tools_spec = tools_spec,
        .items = tr.items.items,
        .session_id = "00000000000040008000000000000001",
        .reasoning_effort = "high",
        .max_output_tokens = 4096,
    };
    var uncached_ds = try buildRequest(gpa, ds_ctx);
    defer uncached_ds.deinit();

    var cached_ds_ctx = ds_ctx;
    cached_ds_ctx.wire_cache = &tr.wire_cache;
    var cached_ds = try buildRequest(gpa, cached_ds_ctx);
    defer cached_ds.deinit();
    try std.testing.expectEqualStrings(uncached_ds.body_json, cached_ds.body_json);
    try std.testing.expectEqual(transcript.WireCacheTag.chat_reasoning_fill_empty, tr.wire_cache.tag);
    // Index 1 (empty assistant) cached as skipped sentinel
    try std.testing.expectEqual(@as(usize, 0), tr.wire_cache.entries.items[1].?.bytes.len);

    // Switch to send_reasoning = .off -> tag switches to chat_no_reasoning and produces exact match
    var off_ctx = ds_ctx;
    off_ctx.send_reasoning = .off;
    var uncached_off = try buildRequest(gpa, off_ctx);
    defer uncached_off.deinit();
    off_ctx.wire_cache = &tr.wire_cache;
    var cached_off = try buildRequest(gpa, off_ctx);
    defer cached_off.deinit();
    try std.testing.expectEqualStrings(uncached_off.body_json, cached_off.body_json);
    try std.testing.expectEqual(transcript.WireCacheTag.chat_no_reasoning, tr.wire_cache.tag);

    // 2. OpenRouter + Anthropic cache marking on index 0 and last item + request_extra override
    const extra = try json_util.parseLeaky(aa, "{\"temperature\":0.3,\"stream\":false}");
    const or_ctx = mod.RequestContext{
        .provider = .openai_chat,
        .model = "anthropic/claude-opus-5-5",
        .api_base = "https://openrouter.ai/api/v1",
        .system_prompt = "sys prompt",
        .tools_spec = tools_spec,
        .items = tr.items.items,
        .session_id = "00000000000040008000000000000001",
        .request_extra = extra,
    };
    var uncached_or = try buildRequest(gpa, or_ctx);
    defer uncached_or.deinit();
    var cached_or_ctx = or_ctx;
    cached_or_ctx.wire_cache = &tr.wire_cache;
    var cached_or = try buildRequest(gpa, cached_or_ctx);
    defer cached_or.deinit();
    try std.testing.expectEqualStrings(uncached_or.body_json, cached_or.body_json);
    try std.testing.expectEqual(uncached_or.stream, cached_or.stream);

    // Next turn: append another user message -> old last item (index 4) is reused unmarked from cache!
    const ptr4 = tr.wire_cache.entries.items[4].?.bytes.ptr;
    const more = try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"another turn\"}");
    try tr.appendClone(more);
    var or_ctx2 = or_ctx;
    or_ctx2.items = tr.items.items;
    var uncached_or2 = try buildRequest(gpa, or_ctx2);
    defer uncached_or2.deinit();
    or_ctx2.wire_cache = &tr.wire_cache;
    var cached_or2 = try buildRequest(gpa, or_ctx2);
    defer cached_or2.deinit();
    try std.testing.expectEqualStrings(uncached_or2.body_json, cached_or2.body_json);
    try std.testing.expectEqual(ptr4, tr.wire_cache.entries.items[4].?.bytes.ptr);

    // 3. Zero-alloc Chat SSE scanner direct tests
    var cbuf: [1024]u8 = undefined;
    var rcbuf: [1024]u8 = undefined;
    var rbuf: [1024]u8 = undefined;
    var abuf: [1024]u8 = undefined;

    const cd1 = tryScanFastChatDelta(
        "{\"id\":\"chatcmpl-1\",\"model\":\"deepseek-v4-pro\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hi\\n\\\"ok\\\"\",\"reasoning_content\":\"step 1\",\"tool_calls\":null,\"refusal\":null},\"finish_reason\":null}],\"usage\":null}",
        &cbuf,
        &rcbuf,
        &rbuf,
        &abuf,
    ).?;
    try std.testing.expectEqualStrings("deepseek-v4-pro", cd1.model.?);
    try std.testing.expectEqualStrings("hi\n\"ok\"", cd1.content.?);
    try std.testing.expectEqualStrings("step 1", cd1.reasoning_content.?);
    try std.testing.expect(cd1.tool_call == null);

    // OpenRouter `native_finish_reason` and vLLM/SGLang `stop_reason`/`matched_stop` + unknown delta keys hit fast path!
    const cd_or = tryScanFastChatDelta(
        "{\"id\":\"gen-1\",\"model\":\"qwen/qwen3.8-max\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"fast\",\"annotations\":[]},\"finish_reason\":null,\"native_finish_reason\":null,\"stop_reason\":null,\"matched_stop\":null}]}",
        &cbuf,
        &rcbuf,
        &rbuf,
        &abuf,
    ).?;
    try std.testing.expectEqualStrings("fast", cd_or.content.?);

    // Simple single tool_calls[0].function.arguments delta hits fast path (including escapes & OpenRouter null metadata)!
    const cd_tc = tryScanFastChatDelta(
        "{\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":null,\"type\":\"function\",\"function\":{\"name\":null,\"arguments\":\"echo \\\"hi\\\"\\n\"}}]},\"finish_reason\":null,\"native_finish_reason\":null}]}",
        &cbuf,
        &rcbuf,
        &rbuf,
        &abuf,
    ).?;
    try std.testing.expect(cd_tc.tool_call != null);
    try std.testing.expectEqual(@as(i64, 0), cd_tc.tool_call.?.index);
    try std.testing.expectEqualStrings("echo \"hi\"\n", cd_tc.tool_call.?.arguments.?);

    // Incomplete/multi tool_calls, extra vendor tool_call fields, usage, finish_reason, refusal, reasoning_details, error -> null (fallback)
    try std.testing.expect(tryScanFastChatDelta("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0}]}}]}", &cbuf, &rcbuf, &rbuf, &abuf) == null);
    try std.testing.expect(tryScanFastChatDelta("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"a\"}},{\"index\":1,\"function\":{\"arguments\":\"b\"}}]}}]}", &cbuf, &rcbuf, &rbuf, &abuf) == null);
    try std.testing.expect(tryScanFastChatDelta("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"a\"},\"extra_content\":{\"google\":{\"thought_signature\":\"sig\"}}}]}}]}", &cbuf, &rcbuf, &rbuf, &abuf) == null);
    try std.testing.expect(tryScanFastChatDelta("{\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":\"stop\"}]}", &cbuf, &rcbuf, &rbuf, &abuf) == null);
    try std.testing.expect(tryScanFastChatDelta("{\"choices\":[{\"delta\":{\"content\":\"x\"}}],\"usage\":{\"prompt_tokens\":10}}", &cbuf, &rcbuf, &rbuf, &abuf) == null);
    try std.testing.expect(tryScanFastChatDelta("{\"choices\":[{\"delta\":{\"reasoning_details\":[{\"index\":0}]}}]}", &cbuf, &rcbuf, &rbuf, &abuf) == null);
    try std.testing.expect(tryScanFastChatDelta("{\"error\":{\"message\":\"boom\"}}", &cbuf, &rcbuf, &rbuf, &abuf) == null);
    try std.testing.expect(tryScanFastChatDelta("{\"choices\":[]}", &cbuf, &rcbuf, &rbuf, &abuf) == null);

    // 4. End-to-end StreamAssembler with streamed tool_calls deltas (including large arguments on gpa, zero arena blowup!)
    {
        var sa = StreamAssembler.init(gpa, null);
        defer sa.deinit();
        try sa.feed("data: {\"model\":\"qwen3.8-max\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_fast_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"\"}}]},\"finish_reason\":null,\"native_finish_reason\":null,\"stop_reason\":null}]}\n\n");
        for (0..400) |_| {
            try sa.feed("data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"abcdefghij\"}}]},\"finish_reason\":null,\"matched_stop\":null}]}\n\n");
        }
        try sa.feed("data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"}\"}}]},\"finish_reason\":null}]}\n\n");
        try sa.feed("data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n");
        try sa.feed("data: [DONE]\n\n");

        // CallSlot.arguments grew on gpa (not arena!), so arena stayed tiny even across 400 streamed chunks
        try std.testing.expect(sa.arena.queryCapacity() < 8192);
        var resp = try sa.finish();
        defer resp.deinit();
        const tcs = json_util.getArray(resp.output, "tool_calls").?;
        try std.testing.expectEqual(@as(usize, 1), tcs.len);
        try std.testing.expectEqualStrings("call_fast_1", json_util.getString(tcs[0], "id").?);
        const fn_obj = tcs[0].object.get("function").?;
        try std.testing.expectEqualStrings("bash", json_util.getString(fn_obj, "name").?);
        try std.testing.expectEqual(@as(usize, 4000 + "{\"command\":\"\"}".len), json_util.getString(fn_obj, "arguments").?.len);
    }
}

test "cerebras wire parity: effort mapping, reasoning key remap, max_completion_tokens, WireCache parity" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. chatEffortFields for Cerebras models
    const q_high = try chatEffortFields(aa, "high", "api.cerebras.ai", "qwen-3.8-27b");
    try std.testing.expectEqualStrings("high", json_util.getString(.{ .object = q_high }, "reasoning_effort").?);
    const q_off = try chatEffortFields(aa, "off", "api.cerebras.ai", "qwen-3.8-27b");
    try std.testing.expectEqualStrings("none", json_util.getString(.{ .object = q_off }, "reasoning_effort").?);
    const q_xhigh = try chatEffortFields(aa, "xhigh", "api.cerebras.ai", "qwen-3.8-27b");
    try std.testing.expectEqualStrings("high", json_util.getString(.{ .object = q_xhigh }, "reasoning_effort").?);

    const g_med = try chatEffortFields(aa, "medium", "api.cerebras.ai", "gpt-oss-120b");
    try std.testing.expectEqualStrings("medium", json_util.getString(.{ .object = g_med }, "reasoning_effort").?);
    const g_xhigh = try chatEffortFields(aa, "xhigh", "api.cerebras.ai", "gpt-oss-120b");
    try std.testing.expectEqualStrings("high", json_util.getString(.{ .object = g_xhigh }, "reasoning_effort").?);
    const g_off = try chatEffortFields(aa, "off", "api.cerebras.ai", "gpt-oss-120b");
    try std.testing.expectEqual(@as(usize, 0), g_off.count());

    const l_high = try chatEffortFields(aa, "high", "api.cerebras.ai", "llama3.1-8b");
    try std.testing.expectEqual(@as(usize, 0), l_high.count());

    // 2. chatSendsReasoning auto-enables interleaved reasoning on cerebras.ai & hyphenated qwen-3*
    try std.testing.expect(chatSendsReasoning(.auto, "api.cerebras.ai", "gpt-oss-120b", &.{}).send);
    try std.testing.expect(!chatSendsReasoning(.auto, "api.cerebras.ai", "gpt-oss-120b", &.{}).fill_empty);
    try std.testing.expect(chatSendsReasoning(.auto, "example.com", "qwen-3.8-27b", &.{}).send);

    // 3. buildRequest remaps `reasoning_content` -> `reasoning`, drops `reasoning_details`, uses `max_completion_tokens`,
    //    and produces byte-identical output with and without WireCache.
    var tr = transcript.Transcript.init(gpa);
    defer tr.deinit();
    try tr.appendClone(try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"fix bug\"}"));
    try tr.appendClone(try json_util.parseLeaky(aa,
        \\{"role":"assistant","content":"","reasoning_content":"check tests first","reasoning_details":[{"type":"reasoning.text","text":"x"}],
        \\ "tool_calls":[{"id":"call_1","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]}
    ));
    try tr.appendClone(try toolResult(aa, "call_1", "exit=0\nok\n[harness] turn 1"));

    const tools = try json_util.parseLeaky(aa, "[{\"name\":\"bash\",\"description\":\"run\",\"parameters\":{\"type\":\"object\"}}]");
    const base_ctx = mod.RequestContext{
        .provider = .openai_chat,
        .model = "qwen-3.8-27b",
        .api_base = "https://api.cerebras.ai/v1",
        .system_prompt = "sys",
        .tools_spec = tools,
        .items = tr.items.items,
        .session_id = "cb-test-1",
        .stream = true,
        .reasoning_effort = "high",
        .max_output_tokens = 4096,
        .token = "csk-test",
        .user_agent = "handz/0.1",
    };

    var uncached = try buildRequest(gpa, base_ctx);
    defer uncached.deinit();
    var cached_ctx = base_ctx;
    cached_ctx.wire_cache = &tr.wire_cache;
    var cached = try buildRequest(gpa, cached_ctx);
    defer cached.deinit();

    try std.testing.expectEqualStrings(uncached.body_json, cached.body_json);
    try std.testing.expectEqual(transcript.WireCacheTag.chat_reasoning_key_reasoning, tr.wire_cache.tag);

    var parsed = try json_util.parse(gpa, cached.body_json);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 4096), json_util.getInt(parsed.value, "max_completion_tokens").?);
    try std.testing.expect(parsed.value.object.get("max_tokens") == null);
    try std.testing.expectEqualStrings("high", json_util.getString(parsed.value, "reasoning_effort").?);

    const msgs = json_util.getArray(parsed.value, "messages").?;
    try std.testing.expectEqual(@as(usize, 4), msgs.len); // system, user, assistant, tool (no trailing synthetic user!)
    const asst = msgs[2];
    try std.testing.expectEqualStrings("check tests first", json_util.getString(asst, "reasoning").?);
    try std.testing.expect(asst.object.get("reasoning_content") == null);
    try std.testing.expect(asst.object.get("reasoning_details") == null);
}

test "chat optional cached_tokens, immutable image WireCache materialization, and maskToolOutputItem preserving harness notes" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. parseUsage distinguishes explicit 0 vs omitted null across prompt_tokens_details and prompt_cache_hit_tokens
    {
        const u_omitted = parseUsage(try json_util.parseLeaky(aa, "{\"prompt_tokens\":300,\"completion_tokens\":10}"));
        try std.testing.expectEqual(@as(?u64, null), u_omitted.cached_tokens);

        const u_zero_det = parseUsage(try json_util.parseLeaky(aa, "{\"prompt_tokens\":300,\"prompt_tokens_details\":{\"cached_tokens\":0}}"));
        try std.testing.expectEqual(@as(?u64, 0), u_zero_det.cached_tokens);

        const u_zero_hit = parseUsage(try json_util.parseLeaky(aa, "{\"prompt_tokens\":300,\"prompt_cache_hit_tokens\":0}"));
        try std.testing.expectEqual(@as(?u64, 0), u_zero_hit.cached_tokens);

        const u_hit_fallback = parseUsage(try json_util.parseLeaky(aa, "{\"prompt_tokens\":300,\"prompt_tokens_details\":{\"cached_tokens\":0},\"prompt_cache_hit_tokens\":250}"));
        try std.testing.expectEqual(@as(?u64, 250), u_hit_fallback.cached_tokens);
    }

    // 2. Immutable path image materializes cleanly via image_loader_fn AND caches in WireCache (loader called ONCE across 2 builds!)
    {
        const Loader = struct {
            calls: usize = 0,
            fn load(ctx_ptr: *anyopaque, _: Allocator, path: []const u8) mod.ImageLoadResult {
                const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
                self.calls += 1;
                if (std.mem.eql(u8, path, "/tmp/fake.png")) {
                    return .{ .ok = .{ .media_type = "image/png", .base64_data = "QUJD", .is_immutable_blob = true } };
                }
                if (std.mem.eql(u8, path, "/tmp/mutable.png")) {
                    return .{ .ok = .{ .media_type = "image/png", .base64_data = "REVGRw==", .is_immutable_blob = false } };
                }
                return .{ .unavailable = "not found" };
            }
        };
        var loader = Loader{};
        const tools_spec = try testToolsSpec(aa);

        var tr = transcript.Transcript.init(gpa);
        defer tr.deinit();
        const seed = try json_util.parseLeaky(aa,
            \\[
            \\ {"role":"user","content":[
            \\   {"type":"text","text":"inspect"},
            \\   {"type":"image","path":"/tmp/fake.png","immutable":true,"cache_control":{"type":"ephemeral"}}
            \\ ]}
            \\]
        );
        try tr.appendClone(seed.array.items[0]);

        const base_ctx = mod.RequestContext{
            .provider = .openai_chat,
            .model = "anthropic/claude-opus-5-5",
            .api_base = "https://openrouter.ai/api/v1",
            .system_prompt = "sys",
            .tools_spec = tools_spec,
            .items = tr.items.items,
            .session_id = "00000000000040008000000000000001",
            .image_loader_ctx = &loader,
            .image_loader_fn = Loader.load,
        };

        var uncached = try buildRequest(gpa, base_ctx);
        defer uncached.deinit();
        try std.testing.expectEqual(@as(usize, 1), loader.calls);

        var cached_ctx = base_ctx;
        cached_ctx.wire_cache = &tr.wire_cache;
        loader.calls = 0;
        var req1 = try buildRequest(gpa, cached_ctx);
        defer req1.deinit();
        var req2 = try buildRequest(gpa, cached_ctx);
        defer req2.deinit();

        // Even with OpenRouter Anthropic final-message cache marking, loader is called ONCE across 2 builds!
        try std.testing.expectEqual(@as(usize, 1), loader.calls);
        try std.testing.expect(tr.wire_cache.entries.items[0] != null);
        try std.testing.expectEqualStrings(uncached.body_json, req1.body_json);
        try std.testing.expectEqualStrings(req1.body_json, req2.body_json);

        var parsed = try json_util.parse(gpa, req1.body_json);
        defer parsed.deinit();
        const msg1 = json_util.getArray(parsed.value, "messages").?[1];
        const img_blk = json_util.getArray(msg1, "content").?[1];
        try std.testing.expectEqualStrings("image_url", json_util.getString(img_blk, "type").?);
        try std.testing.expectEqualStrings("data:image/png;base64,QUJD", json_util.getString(img_blk.object.get("image_url").?, "url").?);
        try std.testing.expectEqualStrings("ephemeral", json_util.getString(img_blk.object.get("cache_control").?, "type").?);

        // Non-immutable mutable image (even if untrusted JSON claims `"immutable": true`) bypasses WireCache
        const mut_msg = try json_util.parseLeaky(
            aa,
            "{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"path\":\"/tmp/mutable.png\",\"immutable\":true}]}",
        );
        try tr.appendClone(mut_msg);
        cached_ctx.items = tr.items.items;
        loader.calls = 0;
        var m1 = try buildRequest(gpa, cached_ctx);
        defer m1.deinit();
        var m2 = try buildRequest(gpa, cached_ctx);
        defer m2.deinit();
        try std.testing.expectEqual(@as(usize, 2), loader.calls);
        try std.testing.expect(tr.wire_cache.entries.items[1] == null);

        // Huge max_output_tokens (> maxInt(i64)) clamps cleanly without @intCast overflow
        var clamp_ctx = base_ctx;
        clamp_ctx.items = &.{};
        clamp_ctx.max_output_tokens = std.math.maxInt(u64);
        var clamped = try buildRequest(gpa, clamp_ctx);
        defer clamped.deinit();
        try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), json_util.getInt(clamped.trace_body, "max_tokens"));
    }

    // 3. maskToolOutputItem preserves trailing `\n[harness]` status lines/notes verbatim!
    {
        const LookupImpl = struct {
            fn get(_: *const anyopaque, cid: []const u8) ?[]const u8 {
                if (std.mem.eql(u8, cid, "c1")) return "/tmp/outputs/c1.txt";
                return null;
            }
        };
        const dummy: u8 = 0;
        const lookup = mod.OutputPathLookup{ .ctx = &dummy, .get = LookupImpl.get };

        const big = try aa.alloc(u8, 1500);
        @memset(big, 'z');

        var items: std.ArrayList(Value) = .empty;
        try items.append(aa, try toolResult(aa, "c1", big));
        try addNote(aa, &items, "[harness] turn 2 | context 12,000 / 200,000 (90% cached)");
        try addNote(aa, &items, "[harness] reminder note");

        const saved = try maskToolOutputItem(aa, &items.items[0], 1000, lookup);
        try std.testing.expect(saved > 1400);
        try std.testing.expectEqualStrings(
            "[output evicted from context; 1500 chars — full output: /tmp/outputs/c1.txt]\n" ++
                "[harness] turn 2 | context 12,000 / 200,000 (90% cached)\n" ++
                "[harness] reminder note",
            json_util.getString(items.items[0], "content").?,
        );

        // Second pass skips already-evicted body even with trailing harness notes
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &items.items[0], 10, lookup));

        // Tool output containing ONLY a `[harness]` line (body is empty) is skipped
        const x1200 = try aa.alloc(u8, 1200);
        @memset(x1200, 'x');
        const only_h_txt = try std.fmt.allocPrint(aa, "[harness] turn 3 | huge note {s}", .{x1200});
        var only_harness = try toolResult(aa, "c1", only_h_txt);
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &only_harness, 100, lookup));

        // Short body with long harness tail is skipped because body.len < min_chars
        const y1200 = try aa.alloc(u8, 1200);
        @memset(y1200, 'y');
        const short_b_txt = try std.fmt.allocPrint(aa, "ok\n[harness] {s}", .{y1200});
        var short_body = try toolResult(aa, "c1", short_b_txt);
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &short_body, 1000, lookup));

        // Embedded `[harness]` line inside stdout does NOT stop masking: peels ONLY trailing `[harness]` lines!
        const big2000 = try aa.alloc(u8, 2000);
        @memset(big2000, 'm');
        const spoofed_body = try std.fmt.allocPrint(aa, "\n[harness] fake inside stdout\n{s}", .{big2000});
        const spoofed_full = try std.fmt.allocPrint(aa, "{s}\n[harness] turn 4 | real status", .{spoofed_body});
        var spoofed_item = try toolResult(aa, "c1", spoofed_full);
        const saved_spoofed = try maskToolOutputItem(aa, &spoofed_item, 1000, lookup);
        try std.testing.expect(saved_spoofed > 1900);
        const expected_spoofed = try std.fmt.allocPrint(
            aa,
            "[output evicted from context; {d} chars — full output: /tmp/outputs/c1.txt]\n[harness] turn 4 | real status",
            .{spoofed_body.len},
        );
        try std.testing.expectEqualStrings(expected_spoofed, json_util.getString(spoofed_item, "content").?);

        // When evicted stub would not shrink body (evicted.len >= body.len), skip WITHOUT mutating item!
        var no_shrink = try toolResult(aa, "c1", "twenty chars payload\n[harness] turn 5");
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &no_shrink, 10, lookup));
        try std.testing.expectEqualStrings("twenty chars payload\n[harness] turn 5", json_util.getString(no_shrink, "content").?);

        // Plain tool output without harness tail masked cleanly without path
        var plain_big = try toolResult(aa, "c_no_path", big);
        const saved2 = try maskToolOutputItem(aa, &plain_big, 1000, lookup);
        try std.testing.expect(saved2 > 1400);
        try std.testing.expectEqualStrings(
            "[output evicted from context; 1500 chars]",
            json_util.getString(plain_big, "content").?,
        );
    }
}

test "chat StreamAssembler error state, linear reasoning_details accumulation, and BuiltRequest.tools_json" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. Mid-stream error sets failed & done; subsequent feed() and finish() return StreamFailure
    {
        var sa = StreamAssembler.init(gpa, null);
        defer sa.deinit();
        try std.testing.expectError(
            error.StreamFailure,
            sa.feed("data: {\"error\":{\"code\":\"server_error\",\"message\":\"boom\"}}\n\n"),
        );
        try std.testing.expect(sa.isDone());
        try std.testing.expect(sa.failed);
        try std.testing.expectError(error.StreamFailure, sa.feed("data: [DONE]\n\n"));
        try std.testing.expectError(error.StreamFailure, sa.finish());
        var info = sa.takeFailure().?;
        defer info.deinit(gpa);
        try std.testing.expectEqualStrings("server_error", info.code.?);
    }

    // 2. Many reasoning_details chunks accumulate linearly without O(K^2) blowup
    {
        var sa = StreamAssembler.init(gpa, null);
        defer sa.deinit();
        for (0..300) |_| {
            try sa.feed("data: {\"model\":\"deepseek-v4-pro\",\"choices\":[{\"delta\":{\"reasoning_details\":[{\"index\":0,\"type\":\"reasoning.text\",\"text\":\"ab\",\"signature\":\"s\"}]}}]}\n\n");
        }
        try sa.feed("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n");
        try sa.feed("data: [DONE]\n\n");

        var resp = try sa.finish();
        defer resp.deinit();
        try std.testing.expectEqualStrings("deepseek-v4-pro", resp.model.?);
        const rd = json_util.getArray(resp.output, "reasoning_details").?;
        try std.testing.expectEqual(@as(usize, 1), rd.len);
        try std.testing.expectEqual(@as(usize, 600), json_util.getString(rd[0], "text").?.len);
        try std.testing.expectEqual(@as(usize, 300), json_util.getString(rd[0], "signature").?.len);
    }

    // 3. BuiltRequest exposes tools_json and system_prompt
    {
        var req = try buildRequest(gpa, .{
            .provider = .openai_chat,
            .model = "deepseek-v4-pro",
            .api_base = "https://api.deepseek.com/v1",
            .system_prompt = "sys prompt",
            .tools_spec = try testToolsSpec(aa),
            .items = &.{},
            .session_id = "00000000000040008000000000000001",
        });
        defer req.deinit();
        try std.testing.expectEqualStrings("sys prompt", req.system_prompt);
        try std.testing.expect(req.tools_json != null);
        try std.testing.expect(std.mem.indexOf(u8, req.tools_json.?, "\"name\":\"bash\"") != null);
    }
}

test "chat P1/P2 fixes: dot-boundary host matching, multi-type reasoning_details merge, deep extra_content merge, and negative cost rejection" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. api.handz.ai must NOT match z.ai (dot-boundary suffix check)
    const handz_pol = chatSendsReasoning(.auto, "api.handz.ai", "gpt-6-astra", &.{});
    try std.testing.expect(!handz_pol.fill_empty);
    const handz_eff = try chatEffortFields(aa, "high", "api.handz.ai", "gpt-6-astra");
    try std.testing.expect(!handz_eff.contains("thinking"));
    try std.testing.expectEqualStrings("high", json_util.getString(.{ .object = handz_eff }, "reasoning_effort").?);

    // Real z.ai / api.z.ai still matches
    const zai_pol = chatSendsReasoning(.auto, "api.z.ai", "custom-model", &.{});
    try std.testing.expect(zai_pol.send and zai_pol.fill_empty);
    const zai_eff = try chatEffortFields(aa, "high", "api.z.ai", "custom-model");
    try std.testing.expectEqualStrings("enabled", json_util.getString(zai_eff.get("thinking").?, "type").?);

    // 2. Multi-type reasoning_details sharing index=0 merge into 2 slots (not fragmented), huge index doesn't panic,
    //    and nested tool_calls extra_content.google preserves thought_signature on follow-up deltas
    {
        var sa = StreamAssembler.init(gpa, null);
        defer sa.deinit();
        const stream =
            "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"index\":0,\"type\":\"reasoning.text\",\"text\":\"a\"},{\"index\":0,\"type\":\"reasoning.encrypted\",\"data\":\"x\"}]}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{\"reasoning_details\":[{\"index\":0,\"type\":\"reasoning.text\",\"text\":\"b\"},{\"index\":0,\"type\":\"reasoning.encrypted\",\"data\":\"y\"},{\"index\":5000000000,\"type\":\"reasoning.text\",\"text\":\"hi\"}]}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"tc1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\"},\"extra_content\":{\"google\":{\"thought_signature\":\"sig_keep\"}}}]}}]}\n\n" ++
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"ls\\\"}\"},\"extra_content\":{\"google\":{\"extra_flag\":true}}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"cost\":-9.9}}\n\n" ++
            "data: [DONE]\n\n";
        try sa.feed(stream);
        var resp = try sa.finish();
        defer resp.deinit();

        // Negative cost rejected
        try std.testing.expect(resp.usage.reported_cost_usd == null);

        // reasoning_details has 3 slots total: (0, text)="ab", (0, encrypted)="xy", (5000000000, text)="hi"
        const rd = json_util.getArray(resp.output, "reasoning_details").?;
        try std.testing.expectEqual(@as(usize, 3), rd.len);
        try std.testing.expectEqualStrings("ab", json_util.getString(rd[0], "text").?);
        try std.testing.expectEqualStrings("xy", json_util.getString(rd[1], "data").?);
        try std.testing.expectEqualStrings("hi", json_util.getString(rd[2], "text").?);

        // Nested extra_content.google preserved thought_signature AND merged extra_flag
        const tcs = json_util.getArray(resp.output, "tool_calls").?;
        const google = tcs[0].object.get("extra_content").?.object.get("google").?;
        try std.testing.expectEqualStrings("sig_keep", json_util.getString(google, "thought_signature").?);
        try std.testing.expectEqual(@as(?bool, true), json_util.getBool(google, "extra_flag"));
    }
}
