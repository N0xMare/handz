const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const sse = @import("../sse.zig");
const meter = @import("../meter.zig");
const transcript = @import("../transcript.zig");
const calltrace = @import("../calltrace.zig");
const mod = @import("mod.zig");
const common = @import("common.zig");
const claude_costume = if (build_options.enable_claude_oauth) @import("claude_costume.zig") else struct {};

pub const Value = json_util.Value;

pub const MAX_TOKENS: u64 = 128_000;
pub const OLD_MAX_TOKENS: u64 = 64_000;
pub const CACHE_BREAKPOINTS: usize = 4;
pub const MAX_CONTENT_BLOCKS: usize = 4096;
pub const ANTHROPIC_VERSION = "2023-06-01";

pub const CUT_OFF_TOOL_CALL_REASON = "the response was cut off before this call was complete; it was not run";

/// Models that take mid-conversation system messages; newer generations (6..9, 10+) also match in `takesSystem`.
pub const SYSTEM_MESSAGES = [_][]const u8{
    "claude-opus-5-6",
    "claude-opus-5-5",
    "claude-opus-5",
    "claude-opus-4-8",
    "claude-sonnet-5-6",
    "claude-sonnet-5-5",
    "claude-haiku-5-5",
    "claude-fable-5-2",
    "claude-fable-5-1",
    "claude-fable-5",
    "claude-mythos",
};

/// Older Claude models without adaptive thinking (`thinking: {type: "adaptive"}` / `output_config`).
pub const NO_ADAPTIVE_THINKING = [_][]const u8{
    "claude-haiku-4-5",
    "claude-sonnet-4-5",
    "claude-opus-4-5",
    "claude-opus-4-1",
    "claude-opus-4-0",
    "claude-sonnet-4-0",
    "claude-3",
};

/// The Claude model name inside a gateway's (`my-gateway-claude-opus-5-5` -> `claude-opus-5-5`).
pub fn claudeName(model: []const u8) []const u8 {
    if (common.indexOfIgnoreCase(model, "claude-")) |idx| {
        return model[idx..];
    }
    return model;
}

fn wireClaudeModel(allocator: Allocator, dep: []const u8) ![]const u8 {
    const idx = common.indexOfIgnoreCase(dep, "claude-") orelse return dep;
    const end = std.mem.indexOfScalarPos(u8, dep, idx, '@') orelse dep.len;
    if (std.mem.indexOfScalar(u8, dep[idx..end], '.') == null) return dep;
    const out = try allocator.dupe(u8, dep);
    for (out[idx..end]) |*ch| {
        if (ch.* == '.') ch.* = '-';
    }
    return out;
}

fn normalizeClaudeSlug(name: []const u8, buf: *[128]u8) []const u8 {
    if (common.startsWithIgnoreCase(name, "claude-") and
        std.mem.indexOfScalar(u8, name, '.') != null)
    {
        const n = @min(name.len, buf.len);
        for (name[0..n], 0..) |ch, i| {
            buf[i] = if (ch == '.') '-' else ch;
        }
        return buf[0..n];
    }
    return name;
}

/// Whether the model accepts mid-conversation `system` messages.
/// Matches `SYSTEM_MESSAGES` prefixes plus `^claude-(?:opus|sonnet|haiku|fable)-(?:[6-9]|\d{2,})`.
pub fn takesSystem(model: []const u8) bool {
    var norm_buf: [128]u8 = undefined;
    const name = normalizeClaudeSlug(claudeName(model), &norm_buf);
    for (SYSTEM_MESSAGES) |prefix| {
        if (common.startsWithIgnoreCase(name, prefix)) return true;
    }
    if (!common.startsWithIgnoreCase(name, "claude-")) return false;
    const after_claude = name["claude-".len..];
    const families = [_][]const u8{ "opus-", "sonnet-", "haiku-", "fable-" };
    for (families) |fam| {
        if (common.startsWithIgnoreCase(after_claude, fam)) {
            const ver = after_claude[fam.len..];
            var digits: usize = 0;
            while (digits < ver.len and std.ascii.isDigit(ver[digits])) : (digits += 1) {}
            if (digits >= 2) return true;
            if (digits == 1 and ver[0] >= '6' and ver[0] <= '9') return true;
            return false;
        }
    }
    return false;
}

pub fn isOldNoAdaptiveThinking(model: []const u8) bool {
    var norm_buf: [128]u8 = undefined;
    const name = normalizeClaudeSlug(claudeName(model), &norm_buf);
    for (NO_ADAPTIVE_THINKING) |prefix| {
        if (common.startsWithIgnoreCase(name, prefix)) return true;
    }
    return false;
}

pub fn user(allocator: Allocator, parts: []const Value) !Value {
    var content = json_util.Array.init(allocator);
    try content.ensureTotalCapacity(parts.len);
    for (parts) |p| {
        if (p == .object) {
            const t = json_util.getString(p, "type") orelse "";
            if (std.mem.eql(u8, t, "input_image")) {
                if (json_util.getString(p, "image_url")) |url| {
                    if (mod.parseDataUrl(url)) |du| {
                        var src: json_util.ObjectMap = .empty;
                        try json_util.putString(allocator, &src, "type", "base64");
                        try json_util.putString(allocator, &src, "media_type", du.media_type);
                        try json_util.putString(allocator, &src, "data", du.base64_data);

                        var blk: json_util.ObjectMap = .empty;
                        try json_util.putString(allocator, &blk, "type", "image");
                        try json_util.putValue(allocator, &blk, "source", .{ .object = src });
                        try content.append(.{ .object = blk });
                        continue;
                    }
                }
                if (p.object.contains("path")) {
                    try content.append(try json_util.clone(allocator, p));
                    continue;
                }
            } else if (std.mem.eql(u8, t, "image") or (std.mem.eql(u8, t, "image_url") and p.object.contains("path"))) {
                try content.append(try json_util.clone(allocator, p));
                continue;
            }
        }
        var blk: json_util.ObjectMap = .empty;
        try json_util.putString(allocator, &blk, "type", "text");
        try json_util.putString(allocator, &blk, "text", json_util.getString(p, "text") orelse "");
        try content.append(.{ .object = blk });
    }
    var msg: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &msg, "role", "user");
    try json_util.putValue(allocator, &msg, "content", .{ .array = content });
    return .{ .object = msg };
}

pub fn note(allocator: Allocator, text: []const u8) !Value {
    var blk: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &blk, "type", "text");
    try json_util.putString(allocator, &blk, "text", text);

    var content = json_util.Array.init(allocator);
    try content.append(.{ .object = blk });

    var msg: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &msg, "role", "user");
    try json_util.putValue(allocator, &msg, "content", .{ .array = content });
    return .{ .object = msg };
}

/// Appends a harness note to `items`:
/// - If `takesSystem(model)` and the trailing message is `system` with string content, merges with `"\n"`.
/// - Else if `takesSystem(model)` and the trailing message is `user`, appends `{"role":"system","content":text}`.
/// - Otherwise appends `note(allocator, text)`.
pub fn addNote(allocator: Allocator, items: *std.ArrayList(Value), model: []const u8, text: []const u8) !void {
    const system = takesSystem(model);
    if (system and items.items.len > 0) {
        const last = &items.items[items.items.len - 1];
        if (last.* == .object) {
            const role = json_util.getString(last.*, "role") orelse "";
            if (std.mem.eql(u8, role, "system")) {
                if (last.object.getPtr("content")) |c_ptr| {
                    if (c_ptr.* == .string) {
                        const merged = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ c_ptr.string, text });
                        c_ptr.* = .{ .string = merged };
                        return;
                    }
                }
            } else if (std.mem.eql(u8, role, "user")) {
                var msg: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &msg, "role", "system");
                try json_util.putString(allocator, &msg, "content", text);
                try items.append(allocator, .{ .object = msg });
                return;
            }
        }
    }
    try items.append(allocator, try note(allocator, text));
}

pub fn toolResultBlock(allocator: Allocator, call_id: []const u8, output: []const u8, is_error: bool) !Value {
    var blk: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &blk, "type", "tool_result");
    try json_util.putString(allocator, &blk, "tool_use_id", call_id);
    try json_util.putString(allocator, &blk, "content", output);
    if (is_error) {
        try json_util.putBool(allocator, &blk, "is_error", true);
    }
    return .{ .object = blk };
}

pub fn toolResultWithError(allocator: Allocator, call_id: []const u8, output: []const u8, is_error: bool) !Value {
    var content = json_util.Array.init(allocator);
    try content.append(try toolResultBlock(allocator, call_id, output, is_error));

    var msg: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &msg, "role", "user");
    try json_util.putValue(allocator, &msg, "content", .{ .array = content });
    return .{ .object = msg };
}

pub fn toolResult(allocator: Allocator, call_id: []const u8, output: []const u8) !Value {
    return toolResultWithError(allocator, call_id, output, false);
}

pub fn isToolResultOnlyUserMessage(item: Value) bool {
    if (item != .object) return false;
    const role = json_util.getString(item, "role") orelse return false;
    if (!std.mem.eql(u8, role, "user")) return false;
    const blocks = json_util.getArray(item, "content") orelse return false;
    if (blocks.len == 0) return false;
    for (blocks) |b| {
        if (b != .object) return false;
        if (!std.mem.eql(u8, json_util.getString(b, "type") orelse "", "tool_result")) return false;
    }
    return true;
}

/// Appends a `tool_result` block to `items`, coalescing into the trailing message when it is
/// already a `tool_result`-only `user` message (preventing consecutive `user` turns on parallel calls).
pub fn appendToolResult(
    allocator: Allocator,
    items: *std.ArrayList(Value),
    call_id: []const u8,
    output: []const u8,
    is_error: bool,
) !void {
    if (items.items.len > 0 and isToolResultOnlyUserMessage(items.items[items.items.len - 1])) {
        const last = &items.items[items.items.len - 1];
        const c_ptr = last.object.getPtr("content").?;
        try c_ptr.array.append(try toolResultBlock(allocator, call_id, output, is_error));
        return;
    }
    try items.append(allocator, try toolResultWithError(allocator, call_id, output, is_error));
}

pub fn openCalls(allocator: Allocator, items: []const Value) ![][]u8 {
    var answered = std.StringHashMap(void).init(allocator);
    defer answered.deinit();

    for (items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (!std.mem.eql(u8, role, "user")) continue;
        const blocks = json_util.getArray(it, "content") orelse continue;
        for (blocks) |b| {
            if (b != .object) continue;
            const t = json_util.getString(b, "type") orelse continue;
            if (!std.mem.eql(u8, t, "tool_result")) continue;
            if (json_util.getString(b, "tool_use_id")) |tid| {
                try answered.put(tid, {});
            }
        }
    }

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }

    for (items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (!std.mem.eql(u8, role, "assistant")) continue;
        const blocks = json_util.getArray(it, "content") orelse continue;
        for (blocks) |b| {
            if (b != .object) continue;
            const t = json_util.getString(b, "type") orelse continue;
            if (!std.mem.eql(u8, t, "tool_use")) continue;
            if (json_util.getString(b, "id")) |id| {
                if (!answered.contains(id)) {
                    try out.append(allocator, try allocator.dupe(u8, id));
                }
            }
        }
    }

    return out.toOwnedSlice(allocator);
}

/// Pairs any open `tool_use` calls by inserting an error `tool_result` user message immediately after
/// each assistant message containing unanswered calls. Returns the number of synthetic results inserted.
pub fn pairCalls(allocator: Allocator, items: *std.ArrayList(Value), text: []const u8) !usize {
    const open = try openCalls(allocator, items.items);
    defer {
        for (open) |s| allocator.free(s);
        allocator.free(open);
    }
    if (open.len == 0) return 0;

    var missing = std.StringHashMap(void).init(allocator);
    defer missing.deinit();
    for (open) |id| try missing.put(id, {});

    var added: usize = 0;
    var i: usize = 0;
    while (i < items.items.len) : (i += 1) {
        const it = items.items[i];
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        if (!std.mem.eql(u8, role, "assistant")) continue;
        const content = json_util.getArray(it, "content") orelse continue;

        var blocks = json_util.Array.init(allocator);
        for (content) |b| {
            if (b != .object) continue;
            const t = json_util.getString(b, "type") orelse continue;
            if (!std.mem.eql(u8, t, "tool_use")) continue;
            const id = json_util.getString(b, "id") orelse continue;
            if (!missing.contains(id)) continue;

            var tr: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &tr, "type", "tool_result");
            try json_util.putString(allocator, &tr, "tool_use_id", id);
            try json_util.putString(allocator, &tr, "content", text);
            try json_util.putBool(allocator, &tr, "is_error", true);
            try blocks.append(.{ .object = tr });
        }

        if (blocks.items.len > 0) {
            var msg: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &msg, "role", "user");
            try json_util.putValue(allocator, &msg, "content", .{ .array = blocks });
            try items.insert(allocator, i + 1, .{ .object = msg });
            added += blocks.items.len;
            i += 1;
        } else {
            blocks.deinit();
        }
    }
    return added;
}

/// Replaces top-level `image` blocks and `image` blocks nested inside `tool_result.content` with
/// `transcript.IMAGE_REMOVED` text blocks in-place. Returns the count of images replaced.
pub fn stripImages(allocator: Allocator, items: *std.ArrayList(Value)) !usize {
    var removed: usize = 0;
    for (items.items) |*it| {
        if (it.* != .object) continue;
        if (it.object.getPtr("content")) |c_ptr| {
            if (c_ptr.* == .array) {
                const before = removed;
                const cleaned = try stripImagesFromBlocks(allocator, c_ptr.array.items, &removed);
                if (removed > before) {
                    c_ptr.* = .{ .array = cleaned };
                } else {
                    cleaned.deinit();
                }
            }
        }
    }
    return removed;
}

/// Stage-1 observation masking for an Anthropic user message containing `tool_result` blocks.
/// Replaces large string `tool_result.content` (>= `min_chars` and not already evicted) in-place
/// with an evicted stub referencing the full persisted output path if available. Returns total chars saved.
pub fn maskToolOutputItem(
    allocator: Allocator,
    item: *Value,
    min_chars: usize,
    lookup: mod.OutputPathLookup,
) Allocator.Error!usize {
    if (item.* != .object) return 0;
    const role = json_util.getString(item.*, "role") orelse return 0;
    if (!std.mem.eql(u8, role, "user")) return 0;
    const c_ptr = item.object.getPtr("content") orelse return 0;
    if (c_ptr.* != .array) return 0;

    var saved: usize = 0;
    for (c_ptr.array.items) |*blk| {
        if (blk.* != .object) continue;
        const bt = json_util.getString(blk.*, "type") orelse continue;
        if (!std.mem.eql(u8, bt, "tool_result")) continue;
        const bc_ptr = blk.object.getPtr("content") orelse continue;
        if (bc_ptr.* != .string) continue;
        const orig = bc_ptr.string;
        if (orig.len < min_chars or std.mem.startsWith(u8, orig, mod.EVICTED_PREFIX)) continue;

        const call_id = json_util.getString(blk.*, "tool_use_id") orelse "";
        const output_path = if (call_id.len > 0) lookup.lookup(call_id) else null;
        const evicted = try mod.formatEvictedOutput(allocator, orig.len, output_path);
        if (evicted.len >= orig.len) {
            allocator.free(evicted);
            continue;
        }
        bc_ptr.* = .{ .string = evicted };
        saved += orig.len - evicted.len;
    }
    return saved;
}

fn stripImagesFromBlocks(allocator: Allocator, blocks: []const Value, removed: *usize) Allocator.Error!json_util.Array {
    return stripImagesFromBlocksDepth(allocator, blocks, removed, 0);
}

fn stripImagesFromBlocksDepth(
    allocator: Allocator,
    blocks: []const Value,
    removed: *usize,
    depth: u16,
) Allocator.Error!json_util.Array {
    var out = json_util.Array.init(allocator);
    if (depth >= json_util.MAX_JSON_DEPTH) return out;
    try out.ensureTotalCapacity(blocks.len);
    for (blocks) |b| {
        if (b == .object) {
            const t = json_util.getString(b, "type") orelse "";
            if (transcript.isImagePartType(t)) {
                removed.* += 1;
                var repl: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &repl, "type", "text");
                try json_util.putString(allocator, &repl, "text", transcript.IMAGE_REMOVED);
                try out.append(.{ .object = repl });
                continue;
            }
            if (std.mem.eql(u8, t, "tool_result")) {
                if (b.object.get("content")) |sub| {
                    if (sub == .array) {
                        const before = removed.*;
                        const cleaned_sub = try stripImagesFromBlocksDepth(allocator, sub.array.items, removed, depth + 1);
                        if (removed.* > before) {
                            const updated = try cloneObjectReplacingField(allocator, b.object, "content", .{ .array = cleaned_sub });
                            try out.append(.{ .object = updated });
                            continue;
                        } else {
                            cleaned_sub.deinit();
                        }
                    }
                }
            }
        }
        try out.append(b);
    }
    return out;
}

fn isThinkingBlock(b: Value) bool {
    if (b != .object) return false;
    const t = json_util.getString(b, "type") orelse return false;
    return std.mem.eql(u8, t, "thinking") or std.mem.eql(u8, t, "redacted_thinking");
}

pub fn stripReasoning(items: *std.ArrayList(Value)) usize {
    var removed: usize = 0;
    for (items.items) |*it| {
        if (it.* != .object) continue;
        const role = json_util.getString(it.*, "role") orelse continue;
        if (!std.mem.eql(u8, role, "assistant")) continue;
        if (it.object.getPtr("content")) |c_ptr| {
            if (c_ptr.* == .array) {
                var write_idx: usize = 0;
                for (c_ptr.array.items) |b| {
                    if (isThinkingBlock(b)) {
                        removed += 1;
                    } else {
                        c_ptr.array.items[write_idx] = b;
                        write_idx += 1;
                    }
                }
                c_ptr.array.shrinkRetainingCapacity(write_idx);
            }
        }
    }
    return removed;
}

fn isSendableBlock(b: Value) bool {
    if (b != .object) return true;
    const kind = json_util.getString(b, "type") orelse return true;
    if (std.mem.eql(u8, kind, "thinking")) {
        const sig = json_util.getString(b, "signature") orelse return false;
        return sig.len > 0;
    }
    if (std.mem.eql(u8, kind, "redacted_thinking")) {
        const data = json_util.getString(b, "data") orelse return false;
        return data.len > 0;
    }
    if (std.mem.eql(u8, kind, "text")) {
        const txt = json_util.getString(b, "text") orelse return false;
        return txt.len > 0;
    }
    return true;
}

/// Filters transcript items for wire transmission without mutating the input:
/// drops `thinking` without a non-empty `signature`, `redacted_thinking` without non-empty `data`,
/// empty `text` blocks, and messages left with empty content.
pub fn sendable(allocator: Allocator, items: []const Value) !json_util.Array {
    var out = json_util.Array.init(allocator);
    try out.ensureTotalCapacity(items.len);

    for (items) |m| {
        if (m != .object) continue;
        const c = m.object.get("content") orelse continue;
        if (c == .array) {
            var kept = json_util.Array.init(allocator);
            for (c.array.items) |b| {
                if (isSendableBlock(b)) {
                    try kept.append(try json_util.clone(allocator, b));
                }
            }
            if (kept.items.len == 0) {
                kept.deinit();
                continue;
            }
            const cloned_msg = try cloneObjectReplacingField(allocator, m.object, "content", .{ .array = kept });
            try out.append(.{ .object = cloned_msg });
        } else {
            if (!common.isTruthy(c)) continue;
            try out.append(try json_util.clone(allocator, m));
        }
    }
    return out;
}

pub const validImageSource = common.validImageSource;

fn materializeImageBlockTracked(
    allocator: Allocator,
    block: Value,
    ctx: mod.RequestContext,
    all_blobs_immutable: *bool,
) Allocator.Error!Value {
    if (validImageSource(block.object.get("source"))) {
        return json_util.clone(allocator, block);
    }
    const cc = block.object.get("cache_control");
    switch (common.loadLocalImageFromPart(
        allocator,
        block,
        ctx.image_loader_ctx,
        ctx.image_loader_fn,
        all_blobs_immutable,
    )) {
        .ok => |img| {
            var src: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &src, "type", "base64");
            try json_util.putString(allocator, &src, "media_type", img.media_type);
            try json_util.putString(allocator, &src, "data", img.base64_data);

            var out: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &out, "type", "image");
            try json_util.putValue(allocator, &out, "source", .{ .object = src });
            if (cc) |cval| {
                try json_util.putValue(allocator, &out, "cache_control", try json_util.clone(allocator, cval));
            }
            return .{ .object = out };
        },
        .unavailable => |reason| return common.unavailableImagePart(allocator, "text", reason, cc),
    }
}

fn materializeBlocksTracked(
    allocator: Allocator,
    blocks: []const Value,
    ctx: mod.RequestContext,
    all_blobs_immutable: *bool,
) Allocator.Error!json_util.Array {
    return materializeBlocksDepthTracked(allocator, blocks, ctx, 0, all_blobs_immutable);
}

fn materializeBlocksDepthTracked(
    allocator: Allocator,
    blocks: []const Value,
    ctx: mod.RequestContext,
    depth: u16,
    all_blobs_immutable: *bool,
) Allocator.Error!json_util.Array {
    var out = json_util.Array.init(allocator);
    if (depth >= json_util.MAX_JSON_DEPTH) {
        all_blobs_immutable.* = false;
        return out;
    }
    try out.ensureTotalCapacity(blocks.len);
    for (blocks) |b| {
        if (b == .object) {
            const t = json_util.getString(b, "type") orelse "";
            if (std.mem.eql(u8, t, "image") or common.isPathImagePart(b, .anthropic)) {
                try out.append(try materializeImageBlockTracked(allocator, b, ctx, all_blobs_immutable));
                continue;
            }
            if (std.mem.eql(u8, t, "tool_result")) {
                if (b.object.get("content")) |sub| {
                    if (sub == .array) {
                        const sub_mat = try materializeBlocksDepthTracked(allocator, sub.array.items, ctx, depth + 1, all_blobs_immutable);
                        const updated = try cloneObjectReplacingField(allocator, b.object, "content", .{ .array = sub_mat });
                        try out.append(.{ .object = updated });
                        continue;
                    }
                }
            }
        }
        try out.append(try json_util.clone(allocator, b));
    }
    return out;
}

fn materializeImagesTracked(
    allocator: Allocator,
    items: []const Value,
    ctx: mod.RequestContext,
    all_blobs_immutable: *bool,
) Allocator.Error!json_util.Array {
    var out = json_util.Array.init(allocator);
    try out.ensureTotalCapacity(items.len);
    for (items) |m| {
        if (m == .object) {
            if (m.object.get("content")) |c| {
                if (c == .array) {
                    const mat = try materializeBlocksTracked(allocator, c.array.items, ctx, all_blobs_immutable);
                    const cloned_msg = try cloneObjectReplacingField(allocator, m.object, "content", .{ .array = mat });
                    try out.append(.{ .object = cloned_msg });
                    continue;
                }
            }
        }
        try out.append(try json_util.clone(allocator, m));
    }
    return out;
}

/// Resolves local `{"type":"image","path":"..."}` (and path-backed `input_image`/`image_url`) blocks
/// on the wire via `ctx.image_loader_fn`, preserving `cache_control` and recursing into `tool_result.content`.
/// Never mutates `items`.
pub fn materializeImages(allocator: Allocator, items: []const Value, ctx: mod.RequestContext) !json_util.Array {
    var all_blobs_immutable = true;
    return materializeImagesTracked(allocator, items, ctx, &all_blobs_immutable);
}

fn isCacheableMessage(m: Value) bool {
    if (m != .object) return false;
    const role = json_util.getString(m, "role") orelse return false;
    if (!std.mem.eql(u8, role, "user") and !std.mem.eql(u8, role, "assistant")) return false;
    const blocks = json_util.getArray(m, "content") orelse return false;
    if (blocks.len == 0) return false;
    const last = blocks[blocks.len - 1];
    if (last != .object) return false;
    if (last.object.contains("cache_control")) return false;
    const t = json_util.getString(last, "type") orelse "";
    if (std.mem.eql(u8, t, "thinking") or std.mem.eql(u8, t, "redacted_thinking")) return false;
    if (std.mem.eql(u8, t, "text")) {
        const txt = json_util.getString(last, "text") orelse return false;
        if (txt.len == 0) return false;
    }
    return true;
}

fn selectCachePoints(
    allocator: Allocator,
    ends: []const usize,
    len: usize,
    used: usize,
    ctx: anytype,
    comptime isCacheableFn: fn (@TypeOf(ctx), usize) bool,
) Allocator.Error![]usize {
    const budget: usize = if (CACHE_BREAKPOINTS - 1 > used) (CACHE_BREAKPOINTS - 1) - used else 0;
    if (budget == 0 or len < 2 or ends.len == 0) {
        return allocator.alloc(usize, 0);
    }

    const sorted_ends = try allocator.dupe(usize, ends);
    defer allocator.free(sorted_ends);
    std.sort.heap(usize, sorted_ends, {}, std.sort.desc(usize));

    var points: std.ArrayList(usize) = .empty;
    errdefer points.deinit(allocator);

    for (sorted_ends, 0..) |end, e_idx| {
        if (e_idx > 0 and end == sorted_ends[e_idx - 1]) continue;
        if (points.items.len >= budget) break;
        if (end == 0) continue;

        var idx: isize = @intCast(@min(end - 1, len - 2));
        while (idx >= 0 and !isCacheableFn(ctx, @intCast(idx))) : (idx -= 1) {}
        if (idx >= 0) {
            const u_idx: usize = @intCast(idx);
            var exists = false;
            for (points.items) |p| {
                if (p == u_idx) {
                    exists = true;
                    break;
                }
            }
            if (!exists) {
                try points.append(allocator, u_idx);
            }
        }
    }

    std.sort.heap(usize, points.items, {}, std.sort.asc(usize));
    std.debug.assert(points.items.len <= CACHE_BREAKPOINTS);
    if (comptime std.debug.runtime_safety) {
        for (points.items, 0..) |p, idx_p| {
            std.debug.assert(p < len);
            if (idx_p > 0) std.debug.assert(points.items[idx_p - 1] < p);
        }
    }
    return points.toOwnedSlice(allocator);
}

/// Computes rolling explicit prompt-cache breakpoint indices (ascending) across recent turn boundaries.
/// Respects `CACHE_BREAKPOINTS` (4 total including the top-level automatic breakpoint and any existing `cache_control`
/// blocks in `messages`), skips non-cacheable messages (`system`, `thinking`/`redacted_thinking`/empty-text tails),
/// and never marks the final message.
pub fn cachePoints(allocator: Allocator, ends: []const usize, messages: []const Value) ![]usize {
    var used: usize = 0;
    for (messages) |m| {
        if (json_util.getArray(m, "content")) |blocks| {
            for (blocks) |b| {
                if (b == .object and b.object.contains("cache_control")) {
                    used += 1;
                }
            }
        }
    }
    const Ctx = struct {
        messages: []const Value,
        fn check(self: @This(), i: usize) bool {
            return isCacheableMessage(self.messages[i]);
        }
    };
    return selectCachePoints(allocator, ends, messages.len, used, Ctx{ .messages = messages }, Ctx.check);
}

pub fn convertTools(allocator: Allocator, specs: Value) !Value {
    var out = json_util.Array.init(allocator);
    if (specs != .array) return .{ .array = out };
    try out.ensureTotalCapacity(specs.array.items.len);
    for (specs.array.items) |t| {
        if (t != .object) continue;
        var obj: json_util.ObjectMap = .empty;
        try json_util.putString(allocator, &obj, "name", json_util.getString(t, "name") orelse "");
        try json_util.putString(allocator, &obj, "description", json_util.getString(t, "description") orelse "");
        const schema = try common.normalizeToolParameters(allocator, t.object.get("parameters"));
        try json_util.putValue(allocator, &obj, "input_schema", schema);
        try json_util.putBool(allocator, &obj, "eager_input_streaming", true);
        try out.append(.{ .object = obj });
    }
    return .{ .array = out };
}

const SentMeta = struct {
    orig_idx: usize,
    is_system: bool,
    needs_image_materialization: bool,
    all_blocks_sendable: bool,
    cc_count: usize,
    tail_cacheable: bool,
};

fn blocksNeedsImageMaterializationDepth(blocks: []const Value, depth: u16) bool {
    if (depth >= json_util.MAX_JSON_DEPTH) return true;
    for (blocks) |b| {
        if (b != .object) continue;
        const t = json_util.getString(b, "type") orelse "";
        if (common.isPathImagePart(b, .anthropic)) return true;
        if (std.mem.eql(u8, t, "tool_result")) {
            if (b.object.get("content")) |sub| {
                if (sub == .array and blocksNeedsImageMaterializationDepth(sub.array.items, depth + 1)) {
                    return true;
                }
            }
        }
    }
    return false;
}

fn keepSystemAt(sent: []const SentMeta, i: usize, system: bool, items: []const Value) bool {
    const next_is_assistant = (i + 1 < sent.len) and
        std.mem.eql(u8, json_util.getString(items[sent[i + 1].orig_idx], "role") orelse "", "assistant");
    return system and (i + 1 == sent.len or next_is_assistant);
}

fn isCacheableSent(sent: []const SentMeta, i: usize, system: bool, items: []const Value) bool {
    const meta = sent[i];
    if (!meta.tail_cacheable) return false;
    if (meta.is_system) {
        return !keepSystemAt(sent, i, system, items);
    }
    const role = json_util.getString(items[meta.orig_idx], "role") orelse return false;
    return std.mem.eql(u8, role, "user") or std.mem.eql(u8, role, "assistant");
}

fn cachePointsFromMeta(
    allocator: Allocator,
    ends: []const usize,
    sent: []const SentMeta,
    system: bool,
    items: []const Value,
) Allocator.Error![]usize {
    var used: usize = 0;
    for (sent) |meta| used += meta.cc_count;

    const Ctx = struct {
        sent: []const SentMeta,
        system: bool,
        items: []const Value,
        fn check(self: @This(), i: usize) bool {
            return isCacheableSent(self.sent, i, self.system, self.items);
        }
    };
    return selectCachePoints(
        allocator,
        ends,
        sent.len,
        used,
        Ctx{ .sent = sent, .system = system, .items = items },
        Ctx.check,
    );
}

fn stringifySendableMessage(allocator: Allocator, m: Value, force_user_role: bool) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    writeSendableMessage(&out.writer, m, force_user_role) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeSendableMessage(writer: *std.Io.Writer, m: Value, force_user_role: bool) std.Io.Writer.Error!void {
    try writer.writeByte('{');
    var it = m.object.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| : (idx += 1) {
        if (idx > 0) try writer.writeByte(',');
        try json_util.writeJsonString(writer, entry.key_ptr.*);
        try writer.writeByte(':');
        if (force_user_role and std.mem.eql(u8, entry.key_ptr.*, "role")) {
            try json_util.writeJsonString(writer, "user");
        } else if (std.mem.eql(u8, entry.key_ptr.*, "content") and entry.value_ptr.* == .array) {
            try writer.writeByte('[');
            var b_idx: usize = 0;
            for (entry.value_ptr.*.array.items) |b| {
                if (!isSendableBlock(b)) continue;
                if (b_idx > 0) try writer.writeByte(',');
                try json_util.writeJsonValue(writer, b, false, 0, 2);
                b_idx += 1;
            }
            try writer.writeByte(']');
        } else {
            try json_util.writeJsonValue(writer, entry.value_ptr.*, false, 0, 1);
        }
    }
    try writer.writeByte('}');
}

fn isCachePoint(points: []const usize, idx: usize) bool {
    for (points) |p| {
        if (p == idx) return true;
    }
    return false;
}

fn addCacheControl(ta: Allocator, msg: *Value) Allocator.Error!void {
    if (msg.* != .object) return;
    if (msg.object.getPtr("content")) |c_ptr| {
        if (c_ptr.* == .array and c_ptr.array.items.len > 0) {
            const last = &c_ptr.array.items[c_ptr.array.items.len - 1];
            if (last.* == .object) {
                var cc: json_util.ObjectMap = .empty;
                try json_util.putString(ta, &cc, "type", "ephemeral");
                try json_util.putValue(ta, &last.object, "cache_control", .{ .object = cc });
            }
        }
    }
}

fn addCacheControlToWireJson(gpa: Allocator, aa: Allocator, wire_json: []const u8) Allocator.Error![]u8 {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();
    var parsed = json_util.parseLeaky(ta, wire_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return aa.dupe(u8, wire_json),
    };
    try addCacheControl(ta, &parsed);
    return json_util.stringify(aa, parsed);
}

const DynamicWireResult = struct {
    unmarked: []u8,
    marked: ?[]u8,
    all_blobs_immutable: bool = true,
};

/// Materializes a single message once in a scratch arena so temporary DOM/image buffers are
/// freed immediately and dynamic images are loaded at most once even when both unmarked and
/// cache-marked JSON are needed.
fn serializeDynamicWireMessage(
    gpa: Allocator,
    unmarked_alloc: Allocator,
    marked_alloc: Allocator,
    m: Value,
    ctx: mod.RequestContext,
    force_user_role: bool,
    want_unmarked: bool,
    want_marked: bool,
) Allocator.Error!DynamicWireResult {
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const ta = tmp.allocator();

    const one = try sendable(ta, &.{m});
    std.debug.assert(one.items.len == 1);
    var all_blobs_immutable = true;
    var mat = try materializeImagesTracked(ta, one.items, ctx, &all_blobs_immutable);
    var msg = &mat.items[0];
    if (force_user_role and msg.* == .object) {
        try json_util.putString(ta, &msg.object, "role", "user");
    }
    const unmarked: []u8 = if (want_unmarked) try json_util.stringify(unmarked_alloc, msg.*) else &.{};
    errdefer if (want_unmarked and unmarked.len > 0) unmarked_alloc.free(unmarked);
    const marked: ?[]u8 = if (want_marked) blk: {
        try addCacheControl(ta, msg);
        break :blk try json_util.stringify(marked_alloc, msg.*);
    } else null;
    return .{
        .unmarked = unmarked,
        .marked = marked,
        .all_blobs_immutable = all_blobs_immutable,
    };
}

const PreparedMessages = struct {
    wire_message_count: usize,
    points: []usize,
    unmarked_items: []const []const u8 = &.{},
    unmarked_digests: []const [32]u8 = &.{},
    stable_prefix_count: usize = 0,
    wire_slices: []const []const u8 = &.{},
    messages_val: Value,
    dom_messages: json_util.Array,
};

fn prepareWireMessagesFast(
    gpa: Allocator,
    aa: Allocator,
    ctx: mod.RequestContext,
    system: bool,
) Allocator.Error!PreparedMessages {
    const wc = ctx.wire_cache.?;
    const wire_tag: transcript.WireCacheTag = if (system) .anthropic_system else .anthropic_plain;
    try wc.prepare(wire_tag, ctx.items.len);

    var sent: std.ArrayList(SentMeta) = .empty;
    try sent.ensureTotalCapacity(aa, ctx.items.len);

    for (ctx.items, 0..) |m, orig_idx| {
        if (m != .object) continue;
        const c = m.object.get("content") orelse continue;
        const role = json_util.getString(m, "role") orelse "";
        const is_system = std.mem.eql(u8, role, "system");

        if (c == .array) {
            var kept_count: usize = 0;
            var cc_count: usize = 0;
            var last_sendable: ?Value = null;
            for (c.array.items) |b| {
                if (isSendableBlock(b)) {
                    kept_count += 1;
                    last_sendable = b;
                    if (b == .object and b.object.contains("cache_control")) {
                        cc_count += 1;
                    }
                }
            }
            if (kept_count == 0) continue;
            const last = last_sendable.?;
            const tail_cacheable = blk: {
                if (last != .object) break :blk false;
                if (last.object.contains("cache_control")) break :blk false;
                const t = json_util.getString(last, "type") orelse "";
                if (std.mem.eql(u8, t, "thinking") or std.mem.eql(u8, t, "redacted_thinking")) break :blk false;
                break :blk true;
            };
            const needs_mat = blocksNeedsImageMaterializationDepth(c.array.items, 0);
            try sent.append(aa, .{
                .orig_idx = orig_idx,
                .is_system = is_system,
                .needs_image_materialization = needs_mat,
                .all_blocks_sendable = kept_count == c.array.items.len,
                .cc_count = cc_count,
                .tail_cacheable = tail_cacheable,
            });
        } else {
            if (!common.isTruthy(c)) continue;
            try sent.append(aa, .{
                .orig_idx = orig_idx,
                .is_system = is_system,
                .needs_image_materialization = false,
                .all_blocks_sendable = true,
                .cc_count = 0,
                .tail_cacheable = false,
            });
        }
    }

    const wire_message_count = sent.items.len;
    const points = try cachePointsFromMeta(aa, ctx.request_ends, sent.items, system, ctx.items);

    var wire = try common.WireItemList.init(aa, wire_message_count);
    const marked_buf: ?[][]const u8 = if (points.len > 0) try aa.alloc([]const u8, wire_message_count) else null;

    for (sent.items, 0..) |meta, msg_idx| {
        const orig_idx = meta.orig_idx;
        const is_cp = points.len > 0 and isCachePoint(points, msg_idx);
        const force_user = meta.is_system and !keepSystemAt(sent.items, msg_idx, system, ctx.items);
        const expected_variant: u8 = if (force_user) 1 else 0;
        // Cache non-final `role: "system"` items (wire role is fixed once another message follows);
        // keep only a trailing `role: "system"` item dynamic so appending a later message cannot read stale role.
        const can_cache_item = !meta.is_system or (msg_idx + 1 < sent.items.len);

        if (can_cache_item) {
            const cached_match: ?transcript.WireEntry = if (wc.entries.items[orig_idx]) |c|
                (if (c.variant == expected_variant) c else null)
            else
                null;

            if (cached_match) |cached| {
                wire.appendHit(cached.bytes, cached.sha256);
                if (marked_buf) |mb| {
                    if (is_cp) {
                        if (meta.needs_image_materialization) {
                            mb[msg_idx] = try addCacheControlToWireJson(gpa, aa, cached.bytes);
                        } else {
                            const res = try serializeDynamicWireMessage(gpa, aa, aa, ctx.items[orig_idx], ctx, force_user, false, true);
                            mb[msg_idx] = res.marked.?;
                        }
                    } else {
                        mb[msg_idx] = cached.bytes;
                    }
                }
            } else if (meta.needs_image_materialization) {
                const res = try serializeDynamicWireMessage(gpa, wc.gpa, aa, ctx.items[orig_idx], ctx, force_user, true, is_cp);
                if (res.all_blobs_immutable) {
                    const entry = wc.putVariant(orig_idx, res.unmarked, expected_variant);
                    wire.appendMiss(entry.bytes, entry.sha256);
                    if (marked_buf) |mb| {
                        mb[msg_idx] = res.marked orelse entry.bytes;
                    }
                } else {
                    defer wc.gpa.free(res.unmarked);
                    wc.invalidateItem(orig_idx);
                    const unm_aa = try aa.dupe(u8, res.unmarked);
                    wire.appendUncached(unm_aa);
                    if (marked_buf) |mb| {
                        mb[msg_idx] = res.marked orelse unm_aa;
                    }
                }
            } else {
                const raw_bytes = if (!force_user and meta.all_blocks_sendable)
                    try json_util.stringify(wc.gpa, ctx.items[orig_idx])
                else
                    try stringifySendableMessage(wc.gpa, ctx.items[orig_idx], force_user);
                const entry = wc.putVariant(orig_idx, raw_bytes, expected_variant);
                wire.appendMiss(entry.bytes, entry.sha256);
                if (marked_buf) |mb| {
                    if (is_cp) {
                        const res = try serializeDynamicWireMessage(gpa, aa, aa, ctx.items[orig_idx], ctx, force_user, false, true);
                        mb[msg_idx] = res.marked.?;
                    } else {
                        mb[msg_idx] = entry.bytes;
                    }
                }
            }
        } else {
            const res = try serializeDynamicWireMessage(gpa, aa, aa, ctx.items[orig_idx], ctx, force_user, true, is_cp);
            wire.appendUncached(res.unmarked);
            if (marked_buf) |mb| {
                mb[msg_idx] = res.marked orelse res.unmarked;
            }
        }
    }

    const unmarked_items = wire.itemsSlice();
    const unmarked_digests = wire.digestsSlice();
    const wire_slices = marked_buf orelse unmarked_items;
    std.debug.assert(unmarked_items.len == unmarked_digests.len);
    std.debug.assert(unmarked_items.len == wire_message_count);
    std.debug.assert(wire_slices.len == wire_message_count);
    std.debug.assert(wire.stable_prefix_count <= wire_message_count);
    return .{
        .wire_message_count = wire_message_count,
        .points = points,
        .unmarked_items = unmarked_items,
        .unmarked_digests = unmarked_digests,
        .stable_prefix_count = wire.stable_prefix_count,
        .wire_slices = wire_slices,
        .messages_val = .{ .string = "<items>" },
        .dom_messages = json_util.Array.init(aa),
    };
}

fn prepareWireMessagesDom(
    aa: Allocator,
    ctx: mod.RequestContext,
    system: bool,
) !PreparedMessages {
    const sendable_items = try sendable(aa, ctx.items);
    const dom_messages = try materializeImages(aa, sendable_items.items, ctx);

    // Mid-conversation system messages may only end the list or immediately precede an assistant message,
    // and only on models that accept them. Everywhere else, emit as `role: "user"` on the wire only.
    for (dom_messages.items, 0..) |*m, i| {
        if (m.* != .object) continue;
        const role = json_util.getString(m.*, "role") orelse continue;
        if (!std.mem.eql(u8, role, "system")) continue;
        const next_is_assistant = (i + 1 < dom_messages.items.len) and
            std.mem.eql(u8, json_util.getString(dom_messages.items[i + 1], "role") orelse "", "assistant");
        const keep_system = system and (i + 1 == dom_messages.items.len or next_is_assistant);
        if (!keep_system) {
            try json_util.putString(aa, &m.object, "role", "user");
        }
    }
    const points = try cachePoints(aa, ctx.request_ends, dom_messages.items);
    return .{
        .wire_message_count = dom_messages.items.len,
        .points = points,
        .messages_val = .{ .array = dom_messages },
        .dom_messages = dom_messages,
    };
}

fn buildRequestBodyParams(
    aa: Allocator,
    ctx: mod.RequestContext,
    old: bool,
    max_tokens: u64,
    use_cached_tools: bool,
    messages_val: Value,
) !json_util.ObjectMap {
    const dep = try meter.deployment(aa, ctx.model, ctx.accounts);
    const wire_model = try wireClaudeModel(aa, dep);

    var cc_top: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &cc_top, "type", "ephemeral");

    var params: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &params, "model", wire_model);
    try json_util.putInt(aa, &params, "max_tokens", @intCast(@min(max_tokens, @as(u64, std.math.maxInt(i64)))));
    try json_util.putString(aa, &params, "system", ctx.system_prompt);
    try json_util.putValue(aa, &params, "messages", messages_val);
    var has_tools = false;
    if (use_cached_tools) {
        try json_util.putString(aa, &params, "tools", "<tools>");
        has_tools = true;
    } else {
        const wire_tools = try convertTools(aa, ctx.tools_spec);
        if (wire_tools.array.items.len > 0) {
            try json_util.putValue(aa, &params, "tools", wire_tools);
            has_tools = true;
        }
    }
    try json_util.putValue(aa, &params, "cache_control", .{ .object = cc_top });
    try json_util.putBool(aa, &params, "stream", ctx.stream);

    if (!old) {
        var thinking_obj: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &thinking_obj, "type", "adaptive");
        if (ctx.reasoning_summary) |rs| {
            if (rs.len > 0) try json_util.putString(aa, &thinking_obj, "display", "summarized");
        }
        try json_util.putValue(aa, &params, "thinking", .{ .object = thinking_obj });

        const effort = if (ctx.reasoning_effort) |e| (if (e.len > 0) e else "medium") else "medium";
        var output_cfg: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &output_cfg, "effort", effort);
        try json_util.putValue(aa, &params, "output_config", .{ .object = output_cfg });
    }
    if (ctx.speed) |sp| {
        if (sp.len > 0) try json_util.putString(aa, &params, "speed", sp);
    }
    if (!ctx.parallel_tool_calls and has_tools) {
        var tc: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &tc, "type", "auto");
        try json_util.putBool(aa, &tc, "disable_parallel_tool_use", true);
        try json_util.putValue(aa, &params, "tool_choice", .{ .object = tc });
    }

    return params;
}

/// Builds an Anthropic Messages HTTP request (`POST .../v1/messages`).
/// Applies mid-conversation `system` placement on the wire only, sets explicit cache breakpoints,
/// and uses `ctx.wire_cache` when available (emitting `trace_frame`/`wire_items` instead of `trace_body`).
pub fn buildRequest(gpa: Allocator, ctx: mod.RequestContext) !mod.BuiltRequest {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const aa = arena.allocator();

    const old = isOldNoAdaptiveThinking(ctx.model);
    const default_max = if (old) OLD_MAX_TOKENS else MAX_TOKENS;
    const max_tokens: u64 = if (ctx.max_output_tokens) |m| (if (m > 0) m else default_max) else default_max;
    const system = takesSystem(ctx.model);
    const extra_overrides_messages = common.extraOverridesKey(ctx.request_extra, "messages");
    const use_fast = ctx.wire_cache != null and !extra_overrides_messages;

    const prep = if (use_fast)
        try prepareWireMessagesFast(gpa, aa, ctx, system)
    else
        try prepareWireMessagesDom(aa, ctx, system);

    const extra_overrides_tools = common.extraOverridesKey(ctx.request_extra, "tools");
    const use_cached_tools = use_fast and !extra_overrides_tools and
        ctx.cached_tools_json != null and !common.isEmptyJsonArray(ctx.cached_tools_json.?);
    const use_claude_plan = (comptime build_options.enable_claude_oauth) and ctx.is_claude_plan;
    var params = try buildRequestBodyParams(aa, ctx, old, max_tokens, use_cached_tools, prep.messages_val);
    if (comptime build_options.enable_claude_oauth) {
        if (use_claude_plan) {
            try claude_costume.applySystemAndMetadata(aa, &params, ctx);
        }
    }
    try common.applyRequestExtra(aa, &params, ctx.request_extra);

    var points = prep.points;
    var wire_message_count = prep.wire_message_count;
    if (extra_overrides_messages) {
        points = &.{};
        if (json_util.getArray(.{ .object = params }, "messages")) |override_msgs| {
            wire_message_count = override_msgs.len;
        }
    }

    const effective_stream = json_util.getBool(.{ .object = params }, "stream") orelse ctx.stream;
    const effective_system = json_util.getString(.{ .object = params }, "system") orelse try aa.dupe(u8, ctx.system_prompt);
    const tools_json: ?[]const u8 = if (use_cached_tools)
        try aa.dupe(u8, ctx.cached_tools_json.?)
    else if (params.get("tools")) |tv|
        try json_util.stringify(aa, tv)
    else
        null;

    const trace_body: Value = if (use_fast) .null else Value{ .object = params };
    const trace_frame: Value = if (use_fast) Value{ .object = params } else .null;
    const can_skip_body = ctx.skip_body_json and use_fast and !use_claude_plan;

    const body_json: []const u8 = if (can_skip_body)
        ""
    else if (use_fast)
        try json_util.stringifyObjectWithRawArrayAndField(
            aa,
            params,
            "messages",
            prep.wire_slices,
            if (tools_json != null) "tools" else null,
            tools_json,
        )
    else if (points.len > 0 and !extra_overrides_messages) blk: {
        const marked = try calltrace.markCachePoints(aa, prep.dom_messages.items, points);
        // Preserve exact field order of `params` so `calltrace.TraceReader.verify` matches wire SHA bit-for-bit.
        var wire_obj: json_util.ObjectMap = .empty;
        try wire_obj.ensureTotalCapacity(aa, params.count());
        var it = params.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, "messages")) {
                try wire_obj.put(aa, entry.key_ptr.*, marked);
            } else {
                try wire_obj.put(aa, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
        break :blk try json_util.stringify(aa, Value{ .object = wire_obj });
    } else try json_util.stringify(aa, trace_body);

    if (comptime build_options.enable_claude_oauth) {
        if (use_claude_plan and body_json.len > 0 and !common.extraOverridesKey(ctx.request_extra, "system")) {
            const attested = @constCast(body_json);
            try claude_costume.attestCch(attested);
            claude_costume.patchAttestedSystem(&params, attested);
        }
    }

    const raw_base = if (ctx.api_base.len > 0) ctx.api_base else mod.ProviderKind.anthropic.defaultApiBase();
    const base = std.mem.trimEnd(u8, raw_base, "/");
    const path_url = if (std.mem.endsWith(u8, base, "/v1"))
        try std.fmt.allocPrint(aa, "{s}/messages", .{base})
    else
        try std.fmt.allocPrint(aa, "{s}/v1/messages", .{base});
    const url = if (comptime build_options.enable_claude_oauth) blk: {
        if (use_claude_plan) {
            break :blk try std.fmt.allocPrint(aa, "{s}?{s}", .{ path_url, claude_costume.MESSAGES_QUERY });
        }
        break :blk path_url;
    } else path_url;

    const max_provider_hdrs: usize = if (build_options.enable_claude_oauth) 1 + claude_costume.PROVIDER_HEADER_COUNT else 1;
    var provider_hdrs: [max_provider_hdrs]common.HeaderKV = undefined;
    provider_hdrs[0] = .{ .name = "anthropic-version", .value = ANTHROPIC_VERSION };
    const provider_hdr_len: usize = if (comptime build_options.enable_claude_oauth) blk: {
        if (use_claude_plan) {
            claude_costume.fillHeaders(ctx, provider_hdrs[1..max_provider_hdrs]);
            break :blk max_provider_hdrs;
        }
        break :blk 1;
    } else 1;
    const headers_slice = try common.buildBaseHeaders(
        aa,
        ctx,
        if (use_claude_plan) .bearer else .x_api_key,
        provider_hdrs[0..provider_hdr_len],
    );

    std.debug.assert(can_skip_body or body_json.len > 0);
    if (use_fast) {
        std.debug.assert(prep.unmarked_items.len == prep.unmarked_digests.len);
        std.debug.assert(prep.unmarked_items.len == wire_message_count);
    }

    return .{
        .arena = arena,
        .url = url,
        .headers = headers_slice,
        .body_json = body_json,
        .trace_body = trace_body,
        .trace_frame = trace_frame,
        .wire_items = prep.unmarked_items,
        .wire_digests = prep.unmarked_digests,
        .stable_prefix_count = prep.stable_prefix_count,
        .tools_json = tools_json,
        .system_prompt = effective_system,
        .trace_key = "messages",
        .cache_points = points,
        .wire_message_count = wire_message_count,
        .stream = effective_stream,
    };
}

pub fn cleanBlock(allocator: Allocator, block: Value) !Value {
    if (block != .object) return json_util.clone(allocator, block);
    var out: json_util.ObjectMap = .empty;
    try out.ensureTotalCapacity(allocator, block.object.count());
    var it = block.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .null) continue;
        try out.put(
            allocator,
            try allocator.dupe(u8, entry.key_ptr.*),
            try json_util.clone(allocator, entry.value_ptr.*),
        );
    }
    return .{ .object = out };
}

/// Digests a `ModelResponse` into transcript items (`[{"role":"assistant","content":blocks}]` if non-empty),
/// extracted `tool_use` calls (marked invalid when `stop_reason` is `"max_tokens"` or `"refusal"`), and reply text.
pub fn digest(gpa: Allocator, resp: *const mod.ModelResponse, keep_reasoning: bool) !mod.DigestResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var blocks = json_util.Array.init(aa);
    if (resp.output == .array) {
        try blocks.ensureTotalCapacity(resp.output.array.items.len);
        for (resp.output.array.items) |b| {
            if (!keep_reasoning and isThinkingBlock(b)) continue;
            try blocks.append(try cleanBlock(aa, b));
        }
    }

    var reply_buf: std.ArrayList(u8) = .empty;
    var calls_list: std.ArrayList(mod.ToolCall) = .empty;
    const cut = if (resp.stop_reason) |sr|
        (std.mem.eql(u8, sr, "max_tokens") or std.mem.eql(u8, sr, "refusal"))
    else
        false;

    for (blocks.items) |b| {
        if (b != .object) continue;
        const t = json_util.getString(b, "type") orelse continue;
        if (std.mem.eql(u8, t, "text")) {
            if (json_util.getString(b, "text")) |txt| {
                try reply_buf.appendSlice(aa, txt);
            }
        } else if (std.mem.eql(u8, t, "tool_use")) {
            const cid = try aa.dupe(u8, json_util.getString(b, "id") orelse "");
            const name = try aa.dupe(u8, json_util.getString(b, "name") orelse "");
            const args_json = if (b.object.get("input")) |inp|
                try json_util.stringify(aa, inp)
            else
                try aa.dupe(u8, "null");
            const invalid_msg: ?[]u8 = if (cut) try aa.dupe(u8, CUT_OFF_TOOL_CALL_REASON) else null;
            try calls_list.append(aa, .{
                .call_id = cid,
                .name = name,
                .arguments = args_json,
                .invalid = invalid_msg,
            });
        }
    }

    var new_items: []Value = &.{};
    if (blocks.items.len > 0) {
        var msg: json_util.ObjectMap = .empty;
        try json_util.putString(aa, &msg, "role", "assistant");
        try json_util.putValue(aa, &msg, "content", .{ .array = blocks });
        const slice = try aa.alloc(Value, 1);
        slice[0] = .{ .object = msg };
        new_items = slice;
    }

    const calls_slice = try calls_list.toOwnedSlice(aa);
    const reply_slice = try reply_buf.toOwnedSlice(aa);
    return .{
        .arena = arena,
        .new_items = new_items,
        .calls = calls_slice,
        .reply_text = reply_slice,
    };
}

const FastDeltaKind = enum { none, text_delta, thinking_delta, signature_delta, input_json_delta };
const FastContentBlockDelta = struct {
    index: usize,
    kind: FastDeltaKind,
    text: []const u8,
};

/// Zero-allocation `std.json.Scanner` fast path for Anthropic `content_block_delta` SSE chunks.
/// Falls back cleanly to full `json_util.parse` on errors, lifecycle events, unknown delta types,
/// oversized escaped payloads, or malformed JSON.
fn tryScanFastContentBlockDelta(raw: []const u8, sse_event: ?[]const u8, text_buf: []u8) ?FastContentBlockDelta {
    if (sse_event != null and std.mem.eql(u8, sse_event.?, "error")) return null;

    var fba_buf: [json_util.SCANNER_STACK_BYTES]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    var scanner = std.json.Scanner.initCompleteInput(fba.allocator(), raw);

    const first = scanner.next() catch return null;
    if (first != .object_begin) return null;

    var ev_type: ?[]const u8 = null;
    var index_opt: ?i64 = null;
    var saw_delta = false;
    var dkind: FastDeltaKind = .none;
    var val_field: FastDeltaKind = .none;
    var val_slice: []const u8 = "";

    var outer_fields: usize = 0;
    while (common.nextFastObjectKey(&scanner, &outer_fields) catch return null) |key| {
        if (std.mem.eql(u8, key, "error")) {
            return null;
        } else if (std.mem.eql(u8, key, "type")) {
            const t = json_util.scanSimpleKey(&scanner) orelse return null;
            if (!std.mem.eql(u8, t, "content_block_delta")) return null;
            ev_type = t;
        } else if (std.mem.eql(u8, key, "index")) {
            const idx = json_util.scanInt(&scanner) orelse return null;
            if (idx < 0 or @as(u64, @intCast(idx)) >= MAX_CONTENT_BLOCKS) return null;
            index_opt = idx;
        } else if (std.mem.eql(u8, key, "delta")) {
            const d_open = scanner.next() catch return null;
            if (d_open != .object_begin) return null;
            saw_delta = true;
            dkind = .none;
            val_field = .none;
            val_slice = "";
            var inner_fields: usize = 0;
            while (common.nextFastObjectKey(&scanner, &inner_fields) catch return null) |dkey| {
                if (std.mem.eql(u8, dkey, "type")) {
                    const dt = json_util.scanSimpleKey(&scanner) orelse return null;
                    if (std.mem.eql(u8, dt, "text_delta")) {
                        dkind = .text_delta;
                    } else if (std.mem.eql(u8, dt, "thinking_delta")) {
                        dkind = .thinking_delta;
                    } else if (std.mem.eql(u8, dt, "signature_delta")) {
                        dkind = .signature_delta;
                    } else if (std.mem.eql(u8, dt, "input_json_delta")) {
                        dkind = .input_json_delta;
                    } else {
                        return null;
                    }
                } else {
                    const field_kind: FastDeltaKind = if (std.mem.eql(u8, dkey, "text"))
                        .text_delta
                    else if (std.mem.eql(u8, dkey, "thinking"))
                        .thinking_delta
                    else if (std.mem.eql(u8, dkey, "signature"))
                        .signature_delta
                    else if (std.mem.eql(u8, dkey, "partial_json"))
                        .input_json_delta
                    else
                        .none;

                    if (field_kind != .none) {
                        if (val_field != .none) return null;
                        const vp = scanner.peekNextTokenType() catch return null;
                        if (vp == .string) {
                            val_slice = json_util.scanStringInto(&scanner, text_buf) orelse return null;
                        } else if (vp == .null) {
                            _ = scanner.next() catch return null;
                            val_slice = "";
                        } else {
                            return null;
                        }
                        val_field = field_kind;
                    } else {
                        scanner.skipValue() catch return null;
                    }
                }
            }
        } else {
            scanner.skipValue() catch return null;
        }
    }

    const end_tok = scanner.next() catch return null;
    if (end_tok != .end_of_document) return null;

    const resolved_type = ev_type orelse sse_event orelse return null;
    if (!std.mem.eql(u8, resolved_type, "content_block_delta")) return null;
    if (!saw_delta or dkind == .none) return null;
    const idx = index_opt orelse return null;
    if (val_field != .none and val_field != dkind) return null;

    return .{
        .index = @intCast(idx),
        .kind = dkind,
        .text = if (val_field == dkind) val_slice else "",
    };
}

/// Raw Sans-IO SSE stream assembler for the Anthropic Messages API.
pub const StreamAssembler = struct {
    const BlockState = struct {
        present: bool = false,
        kind: []const u8 = "",
        base: Value = .null,
        text_buf: std.ArrayList(u8) = .empty,
        thinking_buf: std.ArrayList(u8) = .empty,
        signature_buf: std.ArrayList(u8) = .empty,
        input_json_buf: std.ArrayList(u8) = .empty,
        has_input_json_delta: bool = false,

        fn deinit(self: *BlockState, gpa: Allocator) void {
            self.text_buf.deinit(gpa);
            self.thinking_buf.deinit(gpa);
            self.signature_buf.deinit(gpa);
            self.input_json_buf.deinit(gpa);
        }
    };

    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    parser: sse.Parser,
    model: ?[]const u8 = null,
    stop_reason: ?[]const u8 = null,
    stop_details: ?Value = null,
    input_transformations: ?Value = null,
    usage: meter.Usage = .{},
    blocks: std.ArrayList(BlockState) = .empty,
    failure_info: ?mod.StreamFailureInfo = null,
    done: bool = false,
    failed: bool = false,

    pub fn init(gpa: Allocator) StreamAssembler {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .parser = sse.Parser.init(gpa),
        };
    }

    pub fn deinit(self: *StreamAssembler) void {
        self.parser.deinit();
        for (self.blocks.items) |*b| b.deinit(self.gpa);
        self.blocks.deinit(self.gpa);
        if (self.failure_info) |*f| {
            f.deinit(self.gpa);
            self.failure_info = null;
        }
        self.arena.deinit();
    }

    pub fn isDone(self: *const StreamAssembler) bool {
        return self.done or self.failed;
    }

    const FeedCtx = struct {
        self: *StreamAssembler,
        cb: ?mod.StreamCallback,
    };

    pub fn feed(self: *StreamAssembler, chunk: []const u8, cb: ?mod.StreamCallback) !void {
        if (self.failed) return error.StreamFailure;
        if (self.done) return;
        var ctx = FeedCtx{ .self = self, .cb = cb };
        try self.parser.feed(chunk, &ctx, onSseEvent);
    }

    pub fn finish(self: *StreamAssembler, cb: ?mod.StreamCallback) mod.StreamError!mod.ModelResponse {
        if (!self.done and !self.failed) {
            var ctx = FeedCtx{ .self = self, .cb = cb };
            self.parser.finish(&ctx, onSseEvent) catch |err| switch (err) {
                error.StreamFailure => return error.StreamFailure,
                error.StreamInterrupted => return error.StreamInterrupted,
                error.InvalidJson => return error.InvalidJson,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.StreamInterrupted,
            };
        }
        if (self.failed or self.failure_info != null) return error.StreamFailure;
        const stop = self.stop_reason orelse return error.StreamInterrupted;
        if (stop.len == 0) return error.StreamInterrupted;

        var resp_arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer resp_arena.deinit();
        const ra = resp_arena.allocator();

        var out_blocks = json_util.Array.init(ra);
        try out_blocks.ensureTotalCapacity(self.blocks.items.len);
        for (self.blocks.items) |*b| {
            if (!b.present) continue;
            try out_blocks.append(try finalizeBlock(ra, b));
        }

        return buildModelResponse(
            &resp_arena,
            .{ .array = out_blocks },
            self.model,
            stop,
            self.stop_details,
            self.input_transformations,
            self.usage,
        );
    }

    fn applyBlockDelta(
        self: *StreamAssembler,
        cb: ?mod.StreamCallback,
        idx_u64: u64,
        kind: FastDeltaKind,
        text: []const u8,
        raw: []const u8,
    ) anyerror!void {
        const slot: ?*BlockState = if (idx_u64 < self.blocks.items.len and self.blocks.items[@intCast(idx_u64)].present)
            &self.blocks.items[@intCast(idx_u64)]
        else
            null;
        switch (kind) {
            .text_delta => {
                if (slot) |s| try s.text_buf.appendSlice(self.gpa, text);
                if (cb) |c| {
                    try c.emit(.{ .kind = "response.output_text.delta", .delta = text, .raw_json = raw });
                }
            },
            .thinking_delta => {
                if (slot) |s| try s.thinking_buf.appendSlice(self.gpa, text);
                if (cb) |c| {
                    try c.emit(.{ .kind = "response.reasoning_summary_text.delta", .delta = text, .raw_json = raw });
                }
            },
            .signature_delta => {
                if (slot) |s| try s.signature_buf.appendSlice(self.gpa, text);
            },
            .input_json_delta => {
                if (slot) |s| {
                    s.has_input_json_delta = true;
                    try s.input_json_buf.appendSlice(self.gpa, text);
                }
            },
            .none => unreachable,
        }
    }

    fn onMessageStart(self: *StreamAssembler, aa: Allocator, payload: Value) Allocator.Error!void {
        const msg = payload.object.get("message") orelse return;
        if (msg != .object) return;
        if (json_util.getString(msg, "model")) |m| {
            self.model = try aa.dupe(u8, m);
        }
        if (json_util.getString(msg, "stop_reason")) |sr| {
            if (sr.len > 0) self.stop_reason = try aa.dupe(u8, sr);
        }
        if (msg.object.get("stop_details")) |sd| {
            if (common.isTruthy(sd)) self.stop_details = try json_util.clone(aa, sd);
        }
        if (msg.object.get("input_transformations")) |itf| {
            if (itf != .null) self.input_transformations = try json_util.clone(aa, itf);
        }
        self.usage = parseMessageUsage(msg);
    }

    fn onContentBlockStart(self: *StreamAssembler, aa: Allocator, payload: Value, cb: ?mod.StreamCallback, raw: []const u8) anyerror!void {
        const idx_i = json_util.getInt(payload, "index") orelse return;
        if (idx_i < 0 or @as(u64, @intCast(idx_i)) >= MAX_CONTENT_BLOCKS) return;
        const idx: usize = @intCast(idx_i);
        const cb_val = payload.object.get("content_block") orelse return;
        if (cb_val != .object) return;

        while (self.blocks.items.len <= idx) {
            try self.blocks.append(self.gpa, .{});
        }
        var slot = &self.blocks.items[idx];
        slot.deinit(self.gpa);
        slot.* = .{};
        slot.present = true;
        slot.base = try json_util.clone(aa, cb_val);
        slot.kind = json_util.getString(slot.base, "type") orelse "";

        if (std.mem.eql(u8, slot.kind, "text")) {
            if (json_util.getString(cb_val, "text")) |t| {
                try slot.text_buf.appendSlice(self.gpa, t);
            }
        } else if (std.mem.eql(u8, slot.kind, "thinking")) {
            if (json_util.getString(cb_val, "thinking")) |t| {
                try slot.thinking_buf.appendSlice(self.gpa, t);
            }
            if (json_util.getString(cb_val, "signature")) |s| {
                try slot.signature_buf.appendSlice(self.gpa, s);
            }
            if (cb) |c| {
                try c.emit(.{ .kind = "response.reasoning_summary_part.added", .raw_json = raw });
            }
        }
    }

    fn onContentBlockDelta(self: *StreamAssembler, payload: Value, cb: ?mod.StreamCallback, raw: []const u8) anyerror!void {
        const idx_i = json_util.getInt(payload, "index") orelse return;
        if (idx_i < 0) return;
        const delta = payload.object.get("delta") orelse return;
        if (delta != .object) return;
        const dtype = json_util.getString(delta, "type") orelse "";

        const parsed_delta: struct { kind: FastDeltaKind, text: []const u8 } = if (std.mem.eql(u8, dtype, "text_delta"))
            .{ .kind = .text_delta, .text = json_util.getString(delta, "text") orelse "" }
        else if (std.mem.eql(u8, dtype, "thinking_delta"))
            .{ .kind = .thinking_delta, .text = json_util.getString(delta, "thinking") orelse "" }
        else if (std.mem.eql(u8, dtype, "signature_delta"))
            .{ .kind = .signature_delta, .text = json_util.getString(delta, "signature") orelse "" }
        else if (std.mem.eql(u8, dtype, "input_json_delta"))
            .{ .kind = .input_json_delta, .text = json_util.getString(delta, "partial_json") orelse "" }
        else
            return;

        try self.applyBlockDelta(cb, @intCast(idx_i), parsed_delta.kind, parsed_delta.text, raw);
    }

    fn onMessageDelta(self: *StreamAssembler, aa: Allocator, payload: Value) Allocator.Error!void {
        if (payload.object.get("delta")) |delta| {
            if (delta == .object) {
                if (json_util.getString(delta, "stop_reason")) |sr| {
                    if (sr.len > 0) self.stop_reason = try aa.dupe(u8, sr);
                }
                if (delta.object.get("stop_details")) |sd| {
                    if (common.isTruthy(sd)) self.stop_details = try json_util.clone(aa, sd);
                }
                if (delta.object.get("input_transformations")) |itf| {
                    if (itf != .null) self.input_transformations = try json_util.clone(aa, itf);
                }
            }
        }
        if (payload.object.get("input_transformations")) |itf| {
            if (itf != .null) self.input_transformations = try json_util.clone(aa, itf);
        }
        if (payload.object.get("usage")) |u| mergeUsage(&self.usage, u);
    }

    fn onSseEvent(ctx: *FeedCtx, ev: sse.Event) anyerror!void {
        const self = ctx.self;
        if (self.failed) return error.StreamFailure;
        if (self.done) return;

        const raw = std.mem.trim(u8, ev.data, " \t\r\n");
        if (raw.len == 0 or std.mem.eql(u8, raw, "[DONE]")) return;

        var text_buf: [2048]u8 = undefined;
        if (tryScanFastContentBlockDelta(raw, ev.event, &text_buf)) |fast| {
            try self.applyBlockDelta(ctx.cb, fast.index, fast.kind, fast.text, raw);
            return;
        }

        var parsed = json_util.parse(self.gpa, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (ev.event != null and std.mem.eql(u8, ev.event.?, "error")) {
                    try self.recordRawFailure(null, raw);
                    return error.StreamFailure;
                }
                return;
            },
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;

        const payload = parsed.value;
        const ev_type = json_util.getString(payload, "type") orelse ev.event orelse "";

        if (std.mem.eql(u8, ev_type, "error") or
            (ev.event != null and std.mem.eql(u8, ev.event.?, "error")) or
            (payload.object.get("error") != null and payload.object.get("error").? != .null))
        {
            try self.recordFailure(payload, raw);
            return error.StreamFailure;
        }
        if (std.mem.eql(u8, ev_type, "ping")) return;

        const aa = self.arena.allocator();
        if (std.mem.eql(u8, ev_type, "message_start")) {
            try self.onMessageStart(aa, payload);
        } else if (std.mem.eql(u8, ev_type, "content_block_start")) {
            try self.onContentBlockStart(aa, payload, ctx.cb, raw);
        } else if (std.mem.eql(u8, ev_type, "content_block_delta")) {
            try self.onContentBlockDelta(payload, ctx.cb, raw);
        } else if (std.mem.eql(u8, ev_type, "content_block_stop")) {
            const idx_i = json_util.getInt(payload, "index") orelse return;
            if (idx_i < 0) return;
            const idx_u64: u64 = @intCast(idx_i);
            const kind: []const u8 = if (idx_u64 < self.blocks.items.len and self.blocks.items[@intCast(idx_u64)].present)
                self.blocks.items[@intCast(idx_u64)].kind
            else
                "";
            if (ctx.cb) |cb| {
                const ev_kind = if (std.mem.eql(u8, kind, "thinking"))
                    "response.reasoning_summary_part.done"
                else
                    "response.output_item.done";
                try cb.emit(.{ .kind = ev_kind, .raw_json = raw });
            }
        } else if (std.mem.eql(u8, ev_type, "message_delta")) {
            try self.onMessageDelta(aa, payload);
        } else if (std.mem.eql(u8, ev_type, "message_stop")) {
            self.done = true;
            if (ctx.cb) |cb| {
                try cb.emit(.{ .kind = "response.completed", .raw_json = raw });
            }
        }
    }

    fn recordFailure(self: *StreamAssembler, payload: Value, raw: []const u8) Allocator.Error!void {
        const err_obj = if (payload.object.get("error")) |e| (if (e == .object) e else payload) else payload;
        const code_opt = json_util.getString(err_obj, "code") orelse json_util.getString(err_obj, "type");
        try self.recordRawFailure(code_opt, raw);
    }

    fn recordRawFailure(self: *StreamAssembler, code_opt: ?[]const u8, raw: []const u8) Allocator.Error!void {
        if (self.failure_info) |*old| old.deinit(self.gpa);
        self.failure_info = .{
            .code = if (code_opt) |c| try self.gpa.dupe(u8, c) else null,
            .body = try self.gpa.dupe(u8, raw),
            .retry_after_s = mod.extractRetryAfterMs(self.gpa, raw),
        };
        self.failed = true;
        self.done = true;
    }

    fn finalizeBlock(ra: Allocator, b: *const BlockState) Allocator.Error!Value {
        var obj = if (b.base == .object)
            (try json_util.clone(ra, b.base)).object
        else
            json_util.ObjectMap.empty;

        if (std.mem.eql(u8, b.kind, "text")) {
            try json_util.putString(ra, &obj, "text", b.text_buf.items);
        } else if (std.mem.eql(u8, b.kind, "thinking")) {
            try json_util.putString(ra, &obj, "thinking", b.thinking_buf.items);
            if (b.signature_buf.items.len > 0 or obj.contains("signature")) {
                try json_util.putString(ra, &obj, "signature", b.signature_buf.items);
            }
        } else if (std.mem.eql(u8, b.kind, "tool_use")) {
            if (b.has_input_json_delta) {
                const trimmed = std.mem.trim(u8, b.input_json_buf.items, " \t\r\n");
                if (trimmed.len > 0) {
                    if (json_util.parseLeaky(ra, trimmed)) |parsed_inp| {
                        try json_util.putValue(ra, &obj, "input", parsed_inp);
                    } else |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            // Truncated partial JSON (e.g., max_tokens): keep initial/empty object so digest flags it cut off.
                            if (!obj.contains("input") or obj.get("input").? == .null) {
                                try json_util.putValue(ra, &obj, "input", json_util.newObject());
                            }
                        },
                    }
                } else if (!obj.contains("input") or obj.get("input").? == .null) {
                    try json_util.putValue(ra, &obj, "input", json_util.newObject());
                }
            } else if (!obj.contains("input") or obj.get("input").? == .null) {
                try json_util.putValue(ra, &obj, "input", json_util.newObject());
            }
        }
        return .{ .object = obj };
    }
};

pub fn parseNonStreamJson(
    gpa: Allocator,
    raw_json: []const u8,
    failure_out: *?mod.StreamFailureInfo,
) mod.StreamError!mod.ModelResponse {
    failure_out.* = null;

    var resp_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer resp_arena.deinit();
    const ra = resp_arena.allocator();

    const parsed = json_util.parseLeaky(ra, raw_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    if (parsed != .object) return error.StreamInterrupted;

    const top_type = json_util.getString(parsed, "type") orelse "";
    if (std.mem.eql(u8, top_type, "error") or
        (parsed.object.get("error") != null and parsed.object.get("error").? != .null))
    {
        const err_obj = if (parsed.object.get("error")) |e| (if (e == .object) e else parsed) else parsed;
        const code_opt = json_util.getString(err_obj, "code") orelse json_util.getString(err_obj, "type");
        failure_out.* = .{
            .code = if (code_opt) |c| try gpa.dupe(u8, c) else null,
            .body = try gpa.dupe(u8, raw_json),
            .retry_after_s = mod.extractRetryAfterMs(gpa, raw_json),
        };
        return error.StreamFailure;
    }

    const stop = json_util.getString(parsed, "stop_reason") orelse return error.StreamInterrupted;
    if (stop.len == 0) return error.StreamInterrupted;

    const output_val: Value = if (parsed.object.get("content")) |c|
        (if (c == .array) c else json_util.newArray(ra))
    else
        json_util.newArray(ra);

    const model_name = json_util.getString(parsed, "model");
    const stop_details: ?Value = if (parsed.object.get("stop_details")) |sd|
        (if (common.isTruthy(sd)) sd else null)
    else
        null;
    const input_tx: ?Value = if (parsed.object.get("input_transformations")) |itf|
        (if (itf != .null) itf else null)
    else
        null;

    return buildModelResponse(
        &resp_arena,
        output_val,
        model_name,
        stop,
        stop_details,
        input_tx,
        parseMessageUsage(parsed),
    );
}

fn parseMessageUsage(msg: Value) meter.Usage {
    var usage = meter.Usage{};
    if (msg.object.get("usage")) |u| mergeUsage(&usage, u);
    if (usage.billing_tier == null) usage.billing_tier = meter.classifyAnthropicSpeed(json_util.getString(msg, "speed"));
    return usage;
}

// Anthropic's input_tokens excludes cached reads/writes until the final response is assembled.
fn mergeUsage(usage: *meter.Usage, u: Value) void {
    if (u != .object) return;
    usage.has_usage = true;
    if (common.getOptU64(u, "output_tokens")) |v| usage.output_tokens = v;
    if (common.getOptU64(u, "input_tokens")) |v| {
        if (v > 0) usage.input_tokens = v;
    }
    if (common.getOptU64(u, "cache_read_input_tokens")) |v| {
        if (v > 0 or usage.cached_tokens == null) usage.cached_tokens = v;
    }
    if (common.getOptU64(u, "cache_creation_input_tokens")) |v| {
        if (v > 0) usage.cache_write_tokens = v;
    }
    if (json_util.getFloat(u, "cost_usd")) |c| {
        if (std.math.isFinite(c) and c >= 0.0) usage.reported_cost_usd = c;
    }
    usage.billing_tier = mergeBillingTier(usage.billing_tier, parseUsageBillingTier(u));
}

fn parseUsageBillingTier(u: Value) ?meter.BillingTier {
    if (u != .object) return null;
    if (json_util.getString(u, "service_tier")) |st| {
        const trimmed = std.mem.trim(u8, st, " \t\r\n");
        if (trimmed.len > 0 and !std.ascii.eqlIgnoreCase(trimmed, "standard")) {
            return .unmetered;
        }
    }
    return meter.classifyAnthropicSpeed(json_util.getString(u, "speed"));
}

fn mergeBillingTier(cur: ?meter.BillingTier, next: ?meter.BillingTier) ?meter.BillingTier {
    const n = next orelse return cur;
    if (cur) |c| {
        if (c == .unmetered or n == .unmetered) return .unmetered;
    }
    return n;
}

fn buildModelResponse(
    resp_arena: *std.heap.ArenaAllocator,
    output: Value,
    model: ?[]const u8,
    stop: []const u8,
    stop_details: ?Value,
    input_transformations: ?Value,
    raw_usage: meter.Usage,
) Allocator.Error!mod.ModelResponse {
    // Caller holds `errdefer resp_arena.deinit()`; we move `resp_arena.*` only after all allocations succeed.
    const ra = resp_arena.allocator();

    const is_incomplete = std.mem.eql(u8, stop, "max_tokens") or
        std.mem.eql(u8, stop, "model_context_window_exceeded");
    const is_refusal = std.mem.eql(u8, stop, "refusal");

    const incomplete_details: ?Value = if (is_incomplete or is_refusal) blk: {
        var det: json_util.ObjectMap = .empty;
        try json_util.putString(ra, &det, "reason", stop);
        if (stop_details) |sd| {
            try json_util.putValue(ra, &det, "stop_details", try json_util.clone(ra, sd));
        }
        break :blk .{ .object = det };
    } else null;

    const refusal_val: ?Value = if (is_refusal) blk: {
        if (stop_details) |sd| {
            break :blk try json_util.clone(ra, sd);
        }
        var rf: json_util.ObjectMap = .empty;
        try json_util.putString(ra, &rf, "type", "refusal");
        break :blk .{ .object = rf };
    } else null;

    const input_tx_val: ?Value = if (input_transformations) |itf|
        try json_util.clone(ra, itf)
    else
        null;

    const model_s: ?[]const u8 = if (model) |m| try ra.dupe(u8, m) else null;
    const stop_s = try ra.dupe(u8, stop);
    var usage = raw_usage;
    usage.input_tokens +|= usage.cachedTokensOrZero() +| usage.cache_write_tokens;
    return .{
        .arena = resp_arena.*,
        .output = output,
        .usage = usage,
        .model = model_s,
        .status = if (is_incomplete) .incomplete else .completed,
        .stop_reason = stop_s,
        .incomplete_details = incomplete_details,
        .refusal = refusal_val,
        .input_transformations = input_tx_val,
    };
}

fn cloneObjectReplacingField(
    allocator: Allocator,
    src: json_util.ObjectMap,
    field_key: []const u8,
    new_val: Value,
) Allocator.Error!json_util.ObjectMap {
    var out: json_util.ObjectMap = .empty;
    try out.ensureTotalCapacity(allocator, src.count());
    var replaced = false;
    var it = src.iterator();
    while (it.next()) |entry| {
        const k = try allocator.dupe(u8, entry.key_ptr.*);
        if (std.mem.eql(u8, entry.key_ptr.*, field_key)) {
            try out.put(allocator, k, new_val);
            replaced = true;
        } else {
            try out.put(allocator, k, try json_util.clone(allocator, entry.value_ptr.*));
        }
    }
    if (!replaced) {
        try out.put(allocator, try allocator.dupe(u8, field_key), new_val);
    }
    return out;
}

test "claudeName, takesSystem, and isOldNoAdaptiveThinking parity" {
    try std.testing.expectEqualStrings("claude-opus-5-5", claudeName("my-gateway-claude-opus-5-5"));
    try std.testing.expectEqualStrings("claude-opus-5-5", claudeName("claude-opus-5-5"));
    try std.testing.expectEqualStrings("other-model", claudeName("other-model"));

    try std.testing.expect(takesSystem("claude-opus-5-6"));
    try std.testing.expect(takesSystem("claude-opus-5-5"));
    try std.testing.expect(takesSystem("my-gateway-claude-opus-5-5"));
    try std.testing.expect(takesSystem("claude-opus-5"));
    try std.testing.expect(takesSystem("claude-opus-4-8"));
    try std.testing.expect(takesSystem("claude-sonnet-5-6"));
    try std.testing.expect(takesSystem("claude-sonnet-5-5"));
    try std.testing.expect(takesSystem("claude-haiku-5-5"));
    try std.testing.expect(takesSystem("claude-fable-5-2"));
    try std.testing.expect(takesSystem("claude-fable-5-1"));
    try std.testing.expect(takesSystem("claude-fable-5"));
    try std.testing.expect(takesSystem("claude-mythos"));

    try std.testing.expect(takesSystem("claude-opus-6"));
    try std.testing.expect(takesSystem("my-gw-claude-sonnet-6-5"));
    try std.testing.expect(takesSystem("claude-haiku-9"));
    try std.testing.expect(takesSystem("claude-fable-10"));
    try std.testing.expect(takesSystem("claude-opus-12-1"));

    try std.testing.expect(!takesSystem("claude-sonnet-5"));
    try std.testing.expect(!takesSystem("claude-opus-4-7"));
    try std.testing.expect(!takesSystem("claude-opus-4-6"));
    try std.testing.expect(!takesSystem("claude-haiku-4-5"));
    try std.testing.expect(!takesSystem("claude-3-5-sonnet"));
    try std.testing.expect(!takesSystem("gpt-6-astra"));

    try std.testing.expect(isOldNoAdaptiveThinking("claude-haiku-4-5"));
    try std.testing.expect(isOldNoAdaptiveThinking("gw-claude-sonnet-4-5"));
    try std.testing.expect(isOldNoAdaptiveThinking("claude-opus-4-5"));
    try std.testing.expect(isOldNoAdaptiveThinking("claude-opus-4-1"));
    try std.testing.expect(isOldNoAdaptiveThinking("claude-opus-4-0"));
    try std.testing.expect(isOldNoAdaptiveThinking("claude-sonnet-4-0"));
    try std.testing.expect(isOldNoAdaptiveThinking("claude-3-5-sonnet"));
    try std.testing.expect(!isOldNoAdaptiveThinking("claude-opus-4-6"));
    try std.testing.expect(!isOldNoAdaptiveThinking("claude-sonnet-4-6"));
    try std.testing.expect(!isOldNoAdaptiveThinking("claude-opus-5-5"));
    try std.testing.expect(!isOldNoAdaptiveThinking("claude-opus-5-6"));
    try std.testing.expect(!isOldNoAdaptiveThinking("claude-sonnet-5-6"));
}

test "transcript helpers: user, addNote, openCalls, pairCalls, stripImages, stripReasoning, sendable" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const parts = try json_util.parseLeaky(
        aa,
        "[{\"type\":\"input_text\",\"text\":\"look\"},{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,QUJD\"}]",
    );
    const umsg = try user(aa, parts.array.items);
    const umsg_json = try json_util.stringify(aa, umsg);
    try std.testing.expectEqualStrings(
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"QUJD\"}}]}",
        umsg_json,
    );

    var items: std.ArrayList(Value) = .empty;
    try items.append(aa, umsg);
    try items.append(aa, try json_util.parseLeaky(
        aa,
        "{\"role\":\"assistant\",\"content\":[" ++
            "{\"type\":\"thinking\",\"thinking\":\"x\",\"signature\":\"s\"}," ++
            "{\"type\":\"redacted_thinking\",\"data\":\"enc\"}," ++
            "{\"type\":\"tool_use\",\"id\":\"toolu_bash_1\",\"name\":\"bash\",\"input\":{\"command\":\"a\"}}," ++
            "{\"type\":\"tool_use\",\"id\":\"toolu_bash_2\",\"name\":\"bash\",\"input\":{\"command\":\"b\"}}]}",
    ));
    try items.append(aa, try toolResult(aa, "toolu_bash_1", "ok"));
    try items.append(aa, try json_util.parseLeaky(
        aa,
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"x\",\"content\":[{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"QUJD\"}}]}]}",
    ));

    const open = try openCalls(gpa, items.items);
    defer {
        for (open) |id| gpa.free(id);
        gpa.free(open);
    }
    try std.testing.expectEqual(@as(usize, 1), open.len);
    try std.testing.expectEqualStrings("toolu_bash_2", open[0]);

    const imgs_removed = try stripImages(aa, &items);
    try std.testing.expectEqual(@as(usize, 2), imgs_removed);
    var items_arr_view = json_util.Array.init(aa);
    try items_arr_view.appendSlice(items.items);
    const items_json = try json_util.stringify(aa, Value{ .array = items_arr_view });
    try std.testing.expect(std.mem.indexOf(u8, items_json, "\"type\":\"image\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, items_json, transcript.IMAGE_REMOVED) != null);

    const reasoning_removed = stripReasoning(&items);
    try std.testing.expectEqual(@as(usize, 2), reasoning_removed);
    const after_r = try json_util.stringify(aa, items.items[1]);
    try std.testing.expect(std.mem.indexOf(u8, after_r, "thinking") == null);

    var p_items: std.ArrayList(Value) = .empty;
    try p_items.append(aa, try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"go\"}"));
    try p_items.append(aa, try json_util.parseLeaky(
        aa,
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_bash_1\",\"name\":\"bash\",\"input\":{\"command\":\"a\"}}]}",
    ));
    try p_items.append(aa, try json_util.parseLeaky(aa, "{\"role\":\"system\",\"content\":\"status\"}"));

    try std.testing.expectEqual(@as(usize, 1), try pairCalls(aa, &p_items, "none"));
    try std.testing.expectEqual(@as(usize, 0), try pairCalls(aa, &p_items, "none"));
    const inserted = try json_util.stringify(aa, p_items.items[2]);
    try std.testing.expectEqualStrings(
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_bash_1\",\"content\":\"none\",\"is_error\":true}]}",
        inserted,
    );

    var o_notes: std.ArrayList(Value) = .empty;
    try o_notes.append(aa, try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"hi\"}"));
    try addNote(aa, &o_notes, "claude-opus-5-5", "one");
    try addNote(aa, &o_notes, "claude-opus-5-5", "two");
    try std.testing.expectEqual(@as(usize, 2), o_notes.items.len);
    try std.testing.expectEqualStrings("system", json_util.getString(o_notes.items[1], "role").?);
    try std.testing.expectEqualStrings("one\ntwo", json_util.getString(o_notes.items[1], "content").?);

    var s5_notes: std.ArrayList(Value) = .empty;
    try s5_notes.append(aa, try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":\"hi\"}"));
    try addNote(aa, &s5_notes, "claude-sonnet-5", "three");
    try std.testing.expectEqualStrings("user", json_util.getString(s5_notes.items[1], "role").?);
    const s5_last = try json_util.stringify(aa, s5_notes.items[1]);
    try std.testing.expectEqualStrings("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"three\"}]}", s5_last);

    const raw_send = try json_util.parseLeaky(
        aa,
        "[" ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hello\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"cut\"},{\"type\":\"redacted_thinking\",\"data\":\"\"},{\"type\":\"text\",\"text\":\"\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"ok\",\"signature\":\"sig-1\"},{\"type\":\"redacted_thinking\",\"data\":\"enc\"},{\"type\":\"text\",\"text\":\"\"},{\"type\":\"text\",\"text\":\"hi\"}]}," ++
            "{\"role\":\"user\",\"content\":\"\"}" ++
            "]",
    );
    const filtered = try sendable(aa, raw_send.array.items);
    try std.testing.expectEqual(@as(usize, 2), filtered.items.len);
    const kept_blocks = json_util.getArray(filtered.items[1], "content").?;
    try std.testing.expectEqual(@as(usize, 3), kept_blocks.len);
    try std.testing.expectEqualStrings("thinking", json_util.getString(kept_blocks[0], "type").?);
    try std.testing.expectEqualStrings("redacted_thinking", json_util.getString(kept_blocks[1], "type").?);
    try std.testing.expectEqualStrings("text", json_util.getString(kept_blocks[2], "type").?);
    try std.testing.expectEqualStrings("hi", json_util.getString(kept_blocks[2], "text").?);
}

test "materializeImages and validImageSource resolve local images, preserve cache_control, and never mutate input" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    try std.testing.expect(!validImageSource(null));
    try std.testing.expect(!validImageSource(try json_util.parseLeaky(aa, "{}")));
    try std.testing.expect(!validImageSource(try json_util.parseLeaky(aa, "{\"type\":\"base64\",\"media_type\":\"image/svg+xml\",\"data\":\"AA\"}")));
    try std.testing.expect(!validImageSource(try json_util.parseLeaky(aa, "{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"\"}")));
    try std.testing.expect(!validImageSource(try json_util.parseLeaky(aa, "{\"type\":\"url\",\"url\":\"\"}")));
    try std.testing.expect(validImageSource(try json_util.parseLeaky(aa, "{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"QUJD\"}")));
    try std.testing.expect(validImageSource(try json_util.parseLeaky(aa, "{\"type\":\"url\",\"url\":\"https://example.invalid/a.png\"}")));

    const Loader = struct {
        calls: usize = 0,
        fn load(ctx_ptr: *anyopaque, alloc: Allocator, path: []const u8) mod.ImageLoadResult {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.calls += 1;
            _ = alloc;
            if (std.mem.eql(u8, path, "ok.png")) {
                return .{ .ok = .{ .media_type = "image/png", .base64_data = "QUJD" } };
            }
            return .{ .unavailable = "'missing.png' does not exist or is not a regular file." };
        }
    };
    var loader = Loader{};

    const input_items = try json_util.parseLeaky(
        aa,
        "[" ++
            "{\"role\":\"user\",\"content\":[" ++
            "{\"type\":\"image\",\"path\":\"ok.png\",\"cache_control\":{\"type\":\"ephemeral\"}}," ++
            "{\"type\":\"image\",\"source\":{\"type\":\"url\",\"url\":\"https://example.invalid/native.png\"}}" ++
            "]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":[" ++
            "{\"type\":\"image\",\"path\":\"missing.png\",\"cache_control\":{\"type\":\"ephemeral\"}}," ++
            "{\"type\":\"image\",\"path\":\"bad\\u0000path\"}," ++
            "{\"type\":\"image\"}" ++
            "]}]}]",
    );
    const before_json = try json_util.stringify(aa, input_items);

    const ctx = mod.RequestContext{
        .provider = .anthropic,
        .model = "claude-opus-5-5",
        .api_base = mod.ProviderKind.anthropic.defaultApiBase(),
        .system_prompt = "sys",
        .tools_spec = json_util.newArray(aa),
        .items = input_items.array.items,
        .session_id = "s1",
        .image_loader_ctx = &loader,
        .image_loader_fn = Loader.load,
    };

    const mat = try materializeImages(aa, input_items.array.items, ctx);
    try std.testing.expectEqualStrings(before_json, try json_util.stringify(aa, input_items));
    try std.testing.expectEqual(@as(usize, 2), loader.calls);

    const msg0_blocks = json_util.getArray(mat.items[0], "content").?;
    try std.testing.expectEqualStrings("image", json_util.getString(msg0_blocks[0], "type").?);
    try std.testing.expect(msg0_blocks[0].object.get("path") == null);
    try std.testing.expect(msg0_blocks[0].object.get("cache_control") != null);
    const src0 = msg0_blocks[0].object.get("source").?;
    try std.testing.expectEqualStrings("base64", json_util.getString(src0, "type").?);
    try std.testing.expectEqualStrings("image/png", json_util.getString(src0, "media_type").?);
    try std.testing.expectEqualStrings("QUJD", json_util.getString(src0, "data").?);

    const tr_blocks = json_util.getArray(json_util.getArray(mat.items[1], "content").?[0], "content").?;
    try std.testing.expectEqualStrings("text", json_util.getString(tr_blocks[0], "type").?);
    try std.testing.expect(std.mem.startsWith(u8, json_util.getString(tr_blocks[0], "text").?, "[harness] image not sent:"));
    try std.testing.expect(tr_blocks[0].object.get("cache_control") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_util.getString(tr_blocks[1], "text").?, "NUL") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_util.getString(tr_blocks[2], "text").?, "no local image path") != null);
}

test "cachePoints rolling 4-breakpoint logic respects existing cache_control and skips uncacheable blocks" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const msgs = try json_util.parseLeaky(
        aa,
        "[" ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"a\"}]}," ++
            "{\"role\":\"assistant\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"t\",\"signature\":\"s\"}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"b\"}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"c\"}]}" ++
            "]",
    );
    const pts = try cachePoints(gpa, &.{ 2, 3, 4 }, msgs.array.items);
    defer gpa.free(pts);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, pts);

    const msgs_cc = try json_util.parseLeaky(
        aa,
        "[" ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"a\",\"cache_control\":{\"type\":\"ephemeral\"}}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"b\",\"cache_control\":{\"type\":\"ephemeral\"}}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"c\"}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"d\"}]}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"e\"}]}" ++
            "]",
    );
    const pts_cc = try cachePoints(gpa, &.{ 3, 4, 5 }, msgs_cc.array.items);
    defer gpa.free(pts_cc);
    try std.testing.expectEqualSlices(usize, &.{3}, pts_cc);

    const empty_pts = try cachePoints(gpa, &.{0}, msgs.array.items[0..1]);
    defer gpa.free(empty_pts);
    try std.testing.expectEqual(@as(usize, 0), empty_pts.len);
}

test "buildRequest: mid-conv system placement, headers without anthropic-beta, old model, and calltrace verify" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const tools = try json_util.parseLeaky(
        aa,
        "[{\"type\":\"function\",\"name\":\"bash\",\"description\":\"run\",\"parameters\":{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}}]",
    );
    const items = try json_util.parseLeaky(
        aa,
        "[" ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}," ++
            "{\"role\":\"system\",\"content\":\"status\"}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"next\"}]}," ++
            "{\"role\":\"system\",\"content\":\"last\"}" ++
            "]",
    );

    const extra = [_]mod.Header{.{ .name = @constCast("X-Custom"), .value = @constCast("1") }};
    const accounts = [_]meter.AccountMapping{.{ .prefix = "gw-", .account = "team-a" }};
    var req = try buildRequest(gpa, .{
        .provider = .anthropic,
        .model = "gw-claude-opus-5-5",
        .api_base = "http://127.0.0.1:4000/v1/",
        .system_prompt = "You are a coding agent.",
        .tools_spec = tools,
        .items = items.array.items,
        .session_id = "sess1",
        .stream = true,
        .reasoning_effort = "high",
        .reasoning_summary = "auto",
        .parallel_tool_calls = false,
        .accounts = &accounts,
        .request_ends = &.{1},
        .token = "sk-ant-test",
        .extra_headers = &extra,
    });
    defer req.deinit();

    try std.testing.expectEqualStrings("http://127.0.0.1:4000/v1/messages", req.url);

    var saw_key = false;
    var saw_ver = false;
    var saw_custom = false;
    for (req.headers) |h| {
        try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "anthropic-beta"));
        if (std.mem.eql(u8, h.name, "x-api-key")) {
            try std.testing.expectEqualStrings("sk-ant-test", h.value);
            saw_key = true;
        } else if (std.mem.eql(u8, h.name, "anthropic-version")) {
            try std.testing.expectEqualStrings(ANTHROPIC_VERSION, h.value);
            saw_ver = true;
        } else if (std.mem.eql(u8, h.name, "X-Custom")) {
            try std.testing.expectEqualStrings("1", h.value);
            saw_custom = true;
        }
    }
    try std.testing.expect(saw_key and saw_ver and saw_custom);

    const wire = try json_util.parseLeaky(aa, req.body_json);
    try std.testing.expectEqualStrings("gw/claude-opus-5-5@team-a", json_util.getString(wire, "model").?);
    try std.testing.expectEqual(@as(?i64, MAX_TOKENS), json_util.getInt(wire, "max_tokens"));
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(wire, "stream"));
    try std.testing.expectEqualStrings("adaptive", json_util.getString(wire.object.get("thinking").?, "type").?);
    try std.testing.expectEqualStrings("summarized", json_util.getString(wire.object.get("thinking").?, "display").?);
    try std.testing.expectEqualStrings("high", json_util.getString(wire.object.get("output_config").?, "effort").?);
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(wire.object.get("tool_choice").?, "disable_parallel_tool_use"));
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(json_util.getArray(wire, "tools").?[0], "eager_input_streaming"));

    const wire_msgs = json_util.getArray(wire, "messages").?;
    try std.testing.expectEqualStrings("user", json_util.getString(wire_msgs[0], "role").?);
    try std.testing.expectEqualStrings("user", json_util.getString(wire_msgs[1], "role").?);
    try std.testing.expectEqualStrings("user", json_util.getString(wire_msgs[2], "role").?);
    try std.testing.expectEqualStrings("system", json_util.getString(wire_msgs[3], "role").?);
    try std.testing.expectEqualStrings("system", json_util.getString(items.array.items[1], "role").?);

    try std.testing.expectEqualSlices(usize, &.{0}, req.cache_points);
    const wire_m0_last = json_util.getArray(wire_msgs[0], "content").?[0];
    try std.testing.expect(wire_m0_last.object.contains("cache_control"));
    const trace_m0_last = json_util.getArray(json_util.getArray(req.trace_body, "messages").?[0], "content").?[0];
    try std.testing.expect(!trace_m0_last.object.contains("cache_control"));

    var enc = calltrace.TraceEncoder.init(gpa);
    defer enc.deinit();
    const n = try enc.recordRequest(req.trace_body, req.trace_key, 1, 100.0, req.cache_points, req.body_json);
    var blobs_buf: std.ArrayList(u8) = .empty;
    defer blobs_buf.deinit(gpa);
    for (enc.pending_blobs.items) |l| try blobs_buf.appendSlice(gpa, l);
    var reqs_buf: std.ArrayList(u8) = .empty;
    defer reqs_buf.deinit(gpa);
    for (enc.pending_requests.items) |l| try reqs_buf.appendSlice(gpa, l);
    var reader = try calltrace.TraceReader.parse(gpa, blobs_buf.items, reqs_buf.items);
    defer reader.deinit();
    try std.testing.expect(try reader.verify(gpa, n));

    var haiku_req = try buildRequest(gpa, .{
        .provider = .anthropic,
        .model = "claude-haiku-4-5",
        .api_base = "https://api.anthropic.com",
        .system_prompt = "sys",
        .tools_spec = tools,
        .items = items.array.items,
        .session_id = "sess2",
    });
    defer haiku_req.deinit();
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", haiku_req.url);
    const haiku_wire = try json_util.parseLeaky(aa, haiku_req.body_json);
    try std.testing.expectEqual(@as(?i64, OLD_MAX_TOKENS), json_util.getInt(haiku_wire, "max_tokens"));
    try std.testing.expect(haiku_wire.object.get("thinking") == null);
    try std.testing.expect(haiku_wire.object.get("output_config") == null);
    const haiku_msgs = json_util.getArray(haiku_wire, "messages").?;
    try std.testing.expectEqualStrings("user", json_util.getString(haiku_msgs[3], "role").?);

    var sonnet56_req = try buildRequest(gpa, .{
        .provider = .anthropic,
        .model = "claude-sonnet-5-6",
        .api_base = "https://api.anthropic.com",
        .system_prompt = "sys",
        .tools_spec = tools,
        .items = items.array.items,
        .session_id = "sess3",
        .reasoning_effort = "xhigh",
    });
    defer sonnet56_req.deinit();
    const sonnet56_wire = try json_util.parseLeaky(aa, sonnet56_req.body_json);
    try std.testing.expectEqualStrings("claude-sonnet-5-6", json_util.getString(sonnet56_wire, "model").?);
    var sonnet56_dot = try buildRequest(gpa, .{
        .provider = .anthropic,
        .model = "claude-sonnet-5.6",
        .api_base = "https://api.anthropic.com",
        .system_prompt = "sys",
        .tools_spec = tools,
        .items = items.array.items,
        .session_id = "sess3d",
    });
    defer sonnet56_dot.deinit();
    const sonnet56_dot_wire = try json_util.parseLeaky(aa, sonnet56_dot.body_json);
    try std.testing.expectEqualStrings("claude-sonnet-5-6", json_util.getString(sonnet56_dot_wire, "model").?);
    try std.testing.expectEqual(@as(?i64, MAX_TOKENS), json_util.getInt(sonnet56_wire, "max_tokens"));
    try std.testing.expectEqualStrings("adaptive", json_util.getString(sonnet56_wire.object.get("thinking").?, "type").?);
    try std.testing.expectEqualStrings("xhigh", json_util.getString(sonnet56_wire.object.get("output_config").?, "effort").?);
    const sonnet56_msgs = json_util.getArray(sonnet56_wire, "messages").?;
    try std.testing.expectEqualStrings("system", json_util.getString(sonnet56_msgs[3], "role").?);
}

test "StreamAssembler FakeAnthropic parity: thinking, signature, redacted_thinking, split tool_use JSON, events, usage, digest" {
    const gpa = std.testing.allocator;

    const Recorder = struct {
        alloc: Allocator,
        kinds: std.ArrayList([]u8) = .empty,
        text_deltas: std.ArrayList(u8) = .empty,
        thinking_deltas: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            for (self.kinds.items) |k| self.alloc.free(k);
            self.kinds.deinit(self.alloc);
            self.text_deltas.deinit(self.alloc);
            self.thinking_deltas.deinit(self.alloc);
        }

        fn onEvent(ctx: *anyopaque, ev: mod.StreamEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.kinds.append(self.alloc, try self.alloc.dupe(u8, ev.kind));
            if (std.mem.eql(u8, ev.kind, "response.output_text.delta")) {
                if (ev.delta) |d| try self.text_deltas.appendSlice(self.alloc, d);
            } else if (std.mem.eql(u8, ev.kind, "response.reasoning_summary_text.delta")) {
                if (ev.delta) |d| try self.thinking_deltas.appendSlice(self.alloc, d);
            }
        }
    };

    var rec = Recorder{ .alloc = gpa };
    defer rec.deinit();

    var assembler = StreamAssembler.init(gpa);
    defer assembler.deinit();
    const cb = mod.StreamCallback{ .ctx = &rec, .func = Recorder.onEvent };

    const sse_stream =
        "event: message_start\n" ++
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":100,\"cache_creation_input_tokens\":50,\"cache_read_input_tokens\":850,\"output_tokens\":1}}}\n\n" ++
        "event: ping\n" ++
        "data: {\"type\":\"ping\"}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Check the \"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"file first.\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig-abc\"}}\n\n" ++
        "event: content_block_stop\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"ErUBCk\"}}\n\n" ++
        "event: content_block_stop\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"text_delta\",\"text\":\"Running...\"}}\n\n" ++
        "event: content_block_stop\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n" ++
        "event: content_block_start\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_bash_1\",\"name\":\"bash\",\"input\":{}}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\": \"}}\n\n" ++
        "event: content_block_delta\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"echo hi\\\"}\"}}\n\n" ++
        "event: content_block_stop\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":3}\n\n" ++
        "event: message_delta\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":40},\"input_transformations\":[{\"type\":\"dropped\"}]}\n\n" ++
        "event: message_stop\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";

    var pos: usize = 0;
    while (pos < sse_stream.len) {
        const end = @min(pos + 7, sse_stream.len);
        try assembler.feed(sse_stream[pos..end], cb);
        pos = end;
    }
    try std.testing.expect(assembler.isDone());

    var resp = try assembler.finish(cb);
    defer resp.deinit();

    const expected_kinds = [_][]const u8{
        "response.reasoning_summary_part.added",
        "response.reasoning_summary_text.delta",
        "response.reasoning_summary_text.delta",
        "response.reasoning_summary_part.done",
        "response.output_item.done",
        "response.output_text.delta",
        "response.output_item.done",
        "response.output_item.done",
        "response.completed",
    };
    try std.testing.expectEqual(expected_kinds.len, rec.kinds.items.len);
    for (expected_kinds, 0..) |ek, i| {
        try std.testing.expectEqualStrings(ek, rec.kinds.items[i]);
    }
    try std.testing.expectEqualStrings("Check the file first.", rec.thinking_deltas.items);
    try std.testing.expectEqualStrings("Running...", rec.text_deltas.items);

    try std.testing.expectEqualStrings("claude-opus-5-5", resp.model.?);
    try std.testing.expectEqual(mod.ResponseStatus.completed, resp.status);
    try std.testing.expectEqualStrings("tool_use", resp.stop_reason.?);
    try std.testing.expect(resp.refusal == null);
    try std.testing.expect(resp.incomplete_details == null);
    try std.testing.expect(resp.input_transformations != null);
    try std.testing.expectEqual(@as(u64, 1000), resp.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 850), resp.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 50), resp.usage.cache_write_tokens);
    try std.testing.expectEqual(@as(u64, 40), resp.usage.output_tokens);

    var dig = try digest(gpa, &resp, true);
    defer dig.deinit();
    try std.testing.expectEqual(@as(usize, 1), dig.new_items.len);
    try std.testing.expectEqualStrings("Running...", dig.reply_text);
    try std.testing.expectEqual(@as(usize, 1), dig.calls.len);
    try std.testing.expectEqualStrings("toolu_bash_1", dig.calls[0].call_id);
    try std.testing.expectEqualStrings("bash", dig.calls[0].name);
    try std.testing.expectEqualStrings("{\"command\":\"echo hi\"}", dig.calls[0].arguments);
    try std.testing.expect(dig.calls[0].invalid == null);

    const blocks = json_util.getArray(dig.new_items[0], "content").?;
    try std.testing.expectEqual(@as(usize, 4), blocks.len);
    try std.testing.expectEqualStrings("Check the file first.", json_util.getString(blocks[0], "thinking").?);
    try std.testing.expectEqualStrings("sig-abc", json_util.getString(blocks[0], "signature").?);
    try std.testing.expectEqualStrings("ErUBCk", json_util.getString(blocks[1], "data").?);

    var dig_no_r = try digest(gpa, &resp, false);
    defer dig_no_r.deinit();
    try std.testing.expectEqual(@as(usize, 2), json_util.getArray(dig_no_r.new_items[0], "content").?.len);
}

test "StreamAssembler refusal, max_tokens cut-off, cut stream without stop_reason, SSE error, and non-stream JSON" {
    const gpa = std.testing.allocator;

    {
        var a = StreamAssembler.init(gpa);
        defer a.deinit();
        const s =
            "event: message_start\n" ++
            "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n" ++
            "event: content_block_start\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"bash\",\"input\":{}}}\n\n" ++
            "event: content_block_delta\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"rm\\\"}\"}}\n\n" ++
            "event: content_block_stop\n" ++
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
            "event: message_delta\n" ++
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\"}},\"usage\":{\"output_tokens\":5}}\n\n" ++
            "event: message_stop\n" ++
            "data: {\"type\":\"message_stop\"}\n\n";
        try a.feed(s, null);
        var resp = try a.finish(null);
        defer resp.deinit();
        try std.testing.expectEqual(mod.ResponseStatus.completed, resp.status);
        try std.testing.expectEqualStrings("cyber", json_util.getString(resp.refusal.?, "category").?);
        try std.testing.expectEqualStrings("refusal", json_util.getString(resp.incomplete_details.?, "reason").?);

        var dig = try digest(gpa, &resp, true);
        defer dig.deinit();
        try std.testing.expectEqual(@as(usize, 1), dig.calls.len);
        try std.testing.expectEqualStrings(CUT_OFF_TOOL_CALL_REASON, dig.calls[0].invalid.?);
    }

    {
        var a = StreamAssembler.init(gpa);
        defer a.deinit();
        const s =
            "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":5}}}\n\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t2\",\"name\":\"bash\",\"input\":{}}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\\\"trun\"}}\n\n" ++
            "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
            "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"},\"usage\":{\"output_tokens\":128000}}\n\n" ++
            "data: {\"type\":\"message_stop\"}\n\n";
        try a.feed(s, null);
        var resp = try a.finish(null);
        defer resp.deinit();
        try std.testing.expectEqual(mod.ResponseStatus.incomplete, resp.status);
        var dig = try digest(gpa, &resp, true);
        defer dig.deinit();
        try std.testing.expectEqualStrings(CUT_OFF_TOOL_CALL_REASON, dig.calls[0].invalid.?);
    }

    {
        var a = StreamAssembler.init(gpa);
        defer a.deinit();
        const cut =
            "event: message_start\n" ++
            "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10}}}\n\n" ++
            "event: content_block_start\n" ++
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}\n\n" ++
            "event: content_block_delta\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"half thought\"}}\n\n" ++
            "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"trunc";
        try a.feed(cut, null);
        try std.testing.expectError(error.StreamInterrupted, a.finish(null));
    }

    {
        var a = StreamAssembler.init(gpa);
        defer a.deinit();
        const err_ev =
            "event: error\n" ++
            "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\",\"retry_after_ms\":2500}}\n\n";
        try std.testing.expectError(error.StreamFailure, a.feed(err_ev, null));
        try std.testing.expect(a.isDone());
        try std.testing.expect(a.failure_info != null);
        try std.testing.expectEqualStrings("overloaded_error", a.failure_info.?.code.?);
        try std.testing.expectApproxEqAbs(@as(f64, 2.5), a.failure_info.?.retry_after_s.?, 1e-6);
    }

    {
        var fail_info: ?mod.StreamFailureInfo = null;
        defer if (fail_info) |*fi| fi.deinit(gpa);

        var ok_resp = try parseNonStreamJson(
            gpa,
            "{\"id\":\"msg_2\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\"," ++
                "\"content\":[{\"type\":\"text\",\"text\":\"hello\",\"citations\":null}]," ++
                "\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":20,\"cache_read_input_tokens\":80,\"cache_creation_input_tokens\":10,\"output_tokens\":7}}",
            &fail_info,
        );
        defer ok_resp.deinit();
        try std.testing.expect(fail_info == null);
        try std.testing.expectEqual(@as(u64, 110), ok_resp.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 80), ok_resp.usage.cached_tokens);
        try std.testing.expectEqual(@as(u64, 10), ok_resp.usage.cache_write_tokens);
        try std.testing.expectEqual(@as(u64, 7), ok_resp.usage.output_tokens);

        var dig = try digest(gpa, &ok_resp, true);
        defer dig.deinit();
        try std.testing.expectEqualStrings("hello", dig.reply_text);
        const blk0 = json_util.getArray(dig.new_items[0], "content").?[0];
        try std.testing.expect(!blk0.object.contains("citations"));

        var ref_resp = try parseNonStreamJson(
            gpa,
            "{\"type\":\"message\",\"model\":\"claude-opus-5-5\",\"content\":[],\"stop_reason\":\"refusal\",\"usage\":{}}",
            &fail_info,
        );
        defer ref_resp.deinit();
        try std.testing.expectEqualStrings("refusal", json_util.getString(ref_resp.refusal.?, "type").?);

        try std.testing.expectError(
            error.StreamInterrupted,
            parseNonStreamJson(gpa, "{\"type\":\"message\",\"content\":[],\"stop_reason\":null}", &fail_info),
        );
        try std.testing.expectError(
            error.StreamFailure,
            parseNonStreamJson(gpa, "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow\",\"retry_after_ms\":1500}}", &fail_info),
        );
        try std.testing.expect(fail_info != null);
        try std.testing.expectEqualStrings("rate_limit_error", fail_info.?.code.?);
        try std.testing.expectApproxEqAbs(@as(f64, 1.5), fail_info.?.retry_after_s.?, 1e-6);
    }

    {
        var deep_arena = std.heap.ArenaAllocator.init(gpa);
        defer deep_arena.deinit();
        const da = deep_arena.allocator();
        var inner_img: json_util.ObjectMap = .empty;
        try json_util.putString(da, &inner_img, "type", "image");
        try json_util.putString(da, &inner_img, "path", "/tmp/nonexistent.png");
        var cur: Value = .{ .object = inner_img };
        for (0..100) |_| {
            var arr = json_util.Array.init(da);
            try arr.append(cur);
            var tr: json_util.ObjectMap = .empty;
            try json_util.putString(da, &tr, "type", "tool_result");
            try json_util.putValue(da, &tr, "content", .{ .array = arr });
            cur = .{ .object = tr };
        }
        var msg_content = json_util.Array.init(da);
        try msg_content.append(cur);
        var msg: json_util.ObjectMap = .empty;
        try json_util.putString(da, &msg, "role", "user");
        try json_util.putValue(da, &msg, "content", .{ .array = msg_content });

        var items_arr: std.ArrayList(Value) = .empty;
        try items_arr.append(da, .{ .object = msg });
        const removed = try stripImages(da, &items_arr);
        try std.testing.expectEqual(@as(usize, 0), removed);

        const mat = try materializeImages(da, items_arr.items, .{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .api_base = mod.ProviderKind.anthropic.defaultApiBase(),
            .system_prompt = "",
            .tools_spec = json_util.newArray(da),
            .items = items_arr.items,
            .session_id = "00000000000040008000000000000001",
        });
        try std.testing.expectEqual(@as(usize, 1), mat.items.len);
    }
}

test "anthropic WireCache fast-path byte parity (rolling cache_control, system placement, local images) and zero-alloc SSE scanner" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const Loader = struct {
        calls: usize = 0,

        fn load(ctx_ptr: *anyopaque, _: Allocator, path: []const u8) mod.ImageLoadResult {
            const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
            self.calls += 1;
            if (std.mem.eql(u8, path, "img.png")) {
                return .{ .ok = .{ .media_type = "image/png", .base64_data = "QUJD" } };
            }
            return .{ .unavailable = "missing" };
        }
    };
    var loader = Loader{};

    const tools = try json_util.parseLeaky(
        aa,
        "[{\"type\":\"function\",\"name\":\"bash\",\"description\":\"run\",\"parameters\":{\"type\":\"object\"}}]",
    );
    var tr = transcript.Transcript.init(gpa);
    defer tr.deinit();

    const seed = try json_util.parseLeaky(aa,
        \\[
        \\ {"role":"user","content":[{"type":"text","text":"hello"}]},
        \\ {"role":"assistant","content":[{"type":"thinking","thinking":"unsig"},{"type":"thinking","thinking":"ok","signature":"sig1"},{"type":"text","text":""},{"type":"text","text":"hi"}]},
        \\ {"role":"system","content":"mid-status"},
        \\ {"role":"user","content":[{"type":"image","path":"img.png"},{"type":"text","text":"look"}]},
        \\ {"role":"system","content":"tail-status"}
        \\]
    );
    for (seed.array.items) |it| try tr.appendClone(it);

    const base_ctx = mod.RequestContext{
        .provider = .anthropic,
        .model = "claude-opus-5-5",
        .api_base = mod.ProviderKind.anthropic.defaultApiBase(),
        .system_prompt = "sys",
        .tools_spec = tools,
        .items = tr.items.items,
        .session_id = "s1",
        .request_ends = &.{ 1, 2, 4 },
        .image_loader_ctx = &loader,
        .image_loader_fn = Loader.load,
    };

    loader.calls = 0;
    var uncached = try buildRequest(gpa, base_ctx);
    defer uncached.deinit();
    try std.testing.expectEqual(@as(usize, 1), loader.calls);

    var cached_ctx = base_ctx;
    cached_ctx.wire_cache = &tr.wire_cache;
    loader.calls = 0;
    var cached = try buildRequest(gpa, cached_ctx);
    defer cached.deinit();
    try std.testing.expect(std.mem.indexOfScalar(usize, cached.cache_points, 3) != null);
    try std.testing.expectEqual(@as(usize, 1), loader.calls);
    try std.testing.expect(std.mem.indexOf(u8, cached.wire_items[3], "cache_control") == null);

    try std.testing.expectEqualStrings(uncached.body_json, cached.body_json);
    try std.testing.expectEqualSlices(usize, uncached.cache_points, cached.cache_points);
    try std.testing.expectEqual(uncached.wire_message_count, cached.wire_message_count);

    try std.testing.expect(tr.wire_cache.entries.items[0] != null);
    try std.testing.expect(tr.wire_cache.entries.items[1] != null);
    try std.testing.expect(tr.wire_cache.entries.items[2] != null);
    try std.testing.expect(tr.wire_cache.entries.items[3] == null);
    try std.testing.expect(tr.wire_cache.entries.items[4] == null);

    const ptr0 = tr.wire_cache.entries.items[0].?.bytes.ptr;
    const ptr2 = tr.wire_cache.entries.items[2].?.bytes.ptr;
    const next_u = try json_util.parseLeaky(aa, "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"turn 2\"}]}");
    try tr.appendClone(next_u);
    var ctx2 = base_ctx;
    ctx2.items = tr.items.items;
    ctx2.request_ends = &.{ 2, 4, 5 };

    loader.calls = 0;
    var uncached2 = try buildRequest(gpa, ctx2);
    defer uncached2.deinit();
    try std.testing.expectEqual(@as(usize, 1), loader.calls);
    ctx2.wire_cache = &tr.wire_cache;
    loader.calls = 0;
    var cached2 = try buildRequest(gpa, ctx2);
    defer cached2.deinit();
    try std.testing.expect(std.mem.indexOfScalar(usize, cached2.cache_points, 3) != null);
    try std.testing.expectEqual(@as(usize, 1), loader.calls);

    try std.testing.expectEqualStrings(uncached2.body_json, cached2.body_json);
    try std.testing.expectEqualSlices(usize, uncached2.cache_points, cached2.cache_points);
    try std.testing.expectEqual(ptr0, tr.wire_cache.entries.items[0].?.bytes.ptr);
    try std.testing.expectEqual(ptr2, tr.wire_cache.entries.items[2].?.bytes.ptr);
    try std.testing.expect(tr.wire_cache.entries.items[4] != null);

    tr.truncate(5);
    const next_asst = try json_util.parseLeaky(aa, "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}");
    try tr.appendClone(next_asst);
    var ctx3 = base_ctx;
    ctx3.items = tr.items.items;
    ctx3.request_ends = &.{ 2, 4, 5 };
    var uncached3 = try buildRequest(gpa, ctx3);
    defer uncached3.deinit();
    ctx3.wire_cache = &tr.wire_cache;
    var cached3 = try buildRequest(gpa, ctx3);
    defer cached3.deinit();
    try std.testing.expectEqualStrings(uncached3.body_json, cached3.body_json);
    try std.testing.expectEqual(@as(u8, 0), tr.wire_cache.entries.items[4].?.variant);

    var ctx_old = ctx3;
    ctx_old.model = "claude-haiku-4-5";
    ctx_old.wire_cache = null;
    var uncached_old = try buildRequest(gpa, ctx_old);
    defer uncached_old.deinit();
    ctx_old.wire_cache = &tr.wire_cache;
    var cached_old = try buildRequest(gpa, ctx_old);
    defer cached_old.deinit();
    try std.testing.expectEqualStrings(uncached_old.body_json, cached_old.body_json);
    try std.testing.expectEqual(transcript.WireCacheTag.anthropic_plain, tr.wire_cache.tag);

    {
        var tr_img_tail = transcript.Transcript.init(gpa);
        defer tr_img_tail.deinit();
        const tail_seed = try json_util.parseLeaky(aa,
            \\[
            \\ {"role":"user","content":[{"type":"text","text":"inspect"},{"type":"image","path":"img.png"}]},
            \\ {"role":"assistant","content":[{"type":"text","text":"done"}]}
            \\]
        );
        for (tail_seed.array.items) |it| try tr_img_tail.appendClone(it);

        const tail_ctx = mod.RequestContext{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .api_base = mod.ProviderKind.anthropic.defaultApiBase(),
            .system_prompt = "sys",
            .tools_spec = tools,
            .items = tr_img_tail.items.items,
            .session_id = "s2",
            .request_ends = &.{1},
            .image_loader_ctx = &loader,
            .image_loader_fn = Loader.load,
        };
        loader.calls = 0;
        var tail_uncached = try buildRequest(gpa, tail_ctx);
        defer tail_uncached.deinit();
        try std.testing.expectEqual(@as(usize, 1), loader.calls);

        var tail_cached_ctx = tail_ctx;
        tail_cached_ctx.wire_cache = &tr_img_tail.wire_cache;
        loader.calls = 0;
        var tail_cached = try buildRequest(gpa, tail_cached_ctx);
        defer tail_cached.deinit();
        try std.testing.expectEqualSlices(usize, &.{0}, tail_cached.cache_points);
        try std.testing.expectEqual(@as(usize, 1), loader.calls);
        try std.testing.expectEqualStrings(tail_uncached.body_json, tail_cached.body_json);
        try std.testing.expect(std.mem.indexOf(u8, tail_cached.wire_items[0], "cache_control") == null);
        try std.testing.expect(std.mem.indexOf(u8, tail_cached.body_json, "\"cache_control\":{\"type\":\"ephemeral\"}") != null);
    }

    var tbuf: [2048]u8 = undefined;
    const fd1 = tryScanFastContentBlockDelta(
        "{\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"text\":\"hi\\n\\\"you\\\"\",\"type\":\"text_delta\"}}",
        "content_block_delta",
        &tbuf,
    ).?;
    try std.testing.expectEqual(@as(usize, 2), fd1.index);
    try std.testing.expectEqual(FastDeltaKind.text_delta, fd1.kind);
    try std.testing.expectEqualStrings("hi\n\"you\"", fd1.text);

    const fd2 = tryScanFastContentBlockDelta(
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"plan\"}}",
        null,
        &tbuf,
    ).?;
    try std.testing.expectEqual(FastDeltaKind.thinking_delta, fd2.kind);
    try std.testing.expectEqualStrings("plan", fd2.text);

    const fd3 = tryScanFastContentBlockDelta(
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig_xyz\"}}",
        null,
        &tbuf,
    ).?;
    try std.testing.expectEqual(FastDeltaKind.signature_delta, fd3.kind);
    try std.testing.expectEqualStrings("sig_xyz", fd3.text);

    const fd4 = tryScanFastContentBlockDelta(
        "{\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"a\\\":1}\"}}",
        null,
        &tbuf,
    ).?;
    try std.testing.expectEqual(FastDeltaKind.input_json_delta, fd4.kind);
    try std.testing.expectEqualStrings("{\"a\":1}", fd4.text);

    try std.testing.expect(tryScanFastContentBlockDelta("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}", "error", &tbuf) == null);
    try std.testing.expect(tryScanFastContentBlockDelta("{\"type\":\"content_block_delta\",\"error\":{\"type\":\"overloaded\"},\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}", null, &tbuf) == null);
    try std.testing.expect(tryScanFastContentBlockDelta("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}", null, &tbuf) == null);
    try std.testing.expect(tryScanFastContentBlockDelta("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{", null, &tbuf) == null);
}

test "anthropic optional cached_tokens, immutable image WireCache caching, and maskToolOutputItem" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    {
        var fail: ?mod.StreamFailureInfo = null;
        var r_omitted = try parseNonStreamJson(
            gpa,
            "{\"type\":\"message\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":50,\"output_tokens\":5}}",
            &fail,
        );
        defer r_omitted.deinit();
        try std.testing.expectEqual(@as(?u64, null), r_omitted.usage.cached_tokens);
        try std.testing.expectEqual(@as(u64, 50), r_omitted.usage.input_tokens);

        var r_zero = try parseNonStreamJson(
            gpa,
            "{\"type\":\"message\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":50,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":10,\"output_tokens\":5}}",
            &fail,
        );
        defer r_zero.deinit();
        try std.testing.expectEqual(@as(?u64, 0), r_zero.usage.cached_tokens);
        try std.testing.expectEqual(@as(u64, 60), r_zero.usage.input_tokens);

        var sa = StreamAssembler.init(gpa);
        defer sa.deinit();
        try sa.feed(
            "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":40,\"cache_read_input_tokens\":0,\"output_tokens\":1}}}\n\n" ++
                "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n" ++
                "data: {\"type\":\"message_stop\"}\n\n",
            null,
        );
        var s_resp = try sa.finish(null);
        defer s_resp.deinit();
        try std.testing.expectEqual(@as(?u64, 0), s_resp.usage.cached_tokens);
        try std.testing.expectEqual(@as(u64, 40), s_resp.usage.input_tokens);
    }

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
                return .{ .unavailable = "missing" };
            }
        };
        var loader = Loader{};

        const tools = try json_util.parseLeaky(aa, "[{\"type\":\"function\",\"name\":\"bash\",\"description\":\"run\",\"parameters\":{\"type\":\"object\"}}]");
        var tr = transcript.Transcript.init(gpa);
        defer tr.deinit();

        const seed = try json_util.parseLeaky(aa,
            \\[
            \\ {"role":"user","content":[{"type":"text","text":"look"},{"type":"image","path":"/tmp/fake.png","immutable":true}]},
            \\ {"role":"assistant","content":[{"type":"text","text":"ok"}]}
            \\]
        );
        for (seed.array.items) |it| try tr.appendClone(it);

        const base_ctx = mod.RequestContext{
            .provider = .anthropic,
            .model = "claude-opus-5-5",
            .api_base = mod.ProviderKind.anthropic.defaultApiBase(),
            .system_prompt = "sys",
            .tools_spec = tools,
            .items = tr.items.items,
            .session_id = "s-imm",
            .request_ends = &.{1},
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

        try std.testing.expectEqual(@as(usize, 1), loader.calls);
        try std.testing.expect(tr.wire_cache.entries.items[0] != null);
        try std.testing.expectEqualStrings(uncached.body_json, req1.body_json);
        try std.testing.expectEqualStrings(req1.body_json, req2.body_json);
        try std.testing.expect(std.mem.indexOf(u8, req1.wire_items[0], "cache_control") == null);
        try std.testing.expectEqual(@as(usize, 0), req1.stable_prefix_count);
        try std.testing.expectEqual(@as(usize, 2), req2.stable_prefix_count);
        try std.testing.expect(std.mem.indexOf(u8, req1.body_json, "\"data\":\"QUJD\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, req1.body_json, "\"cache_control\":{\"type\":\"ephemeral\"}") != null);

        const fake_imm = try json_util.parseLeaky(
            aa,
            "{\"role\":\"user\",\"content\":[{\"type\":\"image\",\"path\":\"/tmp/mutable.png\",\"immutable\":true}]}",
        );
        try tr.appendClone(fake_imm);
        cached_ctx.items = tr.items.items;
        loader.calls = 0;
        var m1 = try buildRequest(gpa, cached_ctx);
        defer m1.deinit();
        var m2 = try buildRequest(gpa, cached_ctx);
        defer m2.deinit();
        try std.testing.expectEqual(@as(usize, 2), loader.calls);
        try std.testing.expect(tr.wire_cache.entries.items[2] == null);

        var clamp_ctx = base_ctx;
        clamp_ctx.items = &.{};
        clamp_ctx.request_ends = &.{};
        clamp_ctx.max_output_tokens = std.math.maxInt(u64);
        var clamped = try buildRequest(gpa, clamp_ctx);
        defer clamped.deinit();
        try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), json_util.getInt(clamped.trace_body, "max_tokens"));
    }

    {
        const LookupImpl = struct {
            fn get(_: *const anyopaque, cid: []const u8) ?[]const u8 {
                if (std.mem.eql(u8, cid, "tu_1")) return "/tmp/outputs/tu_1.txt";
                return null;
            }
        };
        const dummy: u8 = 0;
        const lookup = mod.OutputPathLookup{ .ctx = &dummy, .get = LookupImpl.get };

        const big = try aa.alloc(u8, 1200);
        @memset(big, 'y');

        var msg = try json_util.parseLeaky(
            aa,
            "{\"role\":\"user\",\"content\":[" ++
                "{\"type\":\"tool_result\",\"tool_use_id\":\"tu_1\",\"content\":\"\"}," ++
                "{\"type\":\"tool_result\",\"tool_use_id\":\"tu_2\",\"content\":\"small\"}," ++
                "{\"type\":\"tool_result\",\"tool_use_id\":\"tu_3\",\"content\":[{\"type\":\"text\",\"text\":\"arr\"}]}" ++
                "]}",
        );
        msg.object.getPtr("content").?.array.items[0].object.getPtr("content").?.* = .{ .string = big };

        const saved = try maskToolOutputItem(aa, &msg, 1000, lookup);
        try std.testing.expect(saved > 1100);
        const blocks = json_util.getArray(msg, "content").?;
        try std.testing.expectEqualStrings(
            "[output evicted from context; 1200 chars — full output: /tmp/outputs/tu_1.txt]",
            json_util.getString(blocks[0], "content").?,
        );
        try std.testing.expectEqualStrings("small", json_util.getString(blocks[1], "content").?);
        try std.testing.expect(blocks[2].object.get("content").? == .array);

        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &msg, 10, lookup));

        var no_shrink = try toolResult(aa, "tu_1", "twenty chars payload");
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &no_shrink, 10, lookup));
        try std.testing.expectEqualStrings(
            "twenty chars payload",
            json_util.getString(json_util.getArray(no_shrink, "content").?[0], "content").?,
        );
    }
}

test "anthropic request_extra, header dedup, tools_json, and MAX_CONTENT_BLOCKS DoS cap" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const tools = try json_util.parseLeaky(
        aa,
        "[{\"type\":\"function\",\"name\":\"bash\",\"description\":\"run\",\"parameters\":{\"type\":\"object\"}}]",
    );
    const items = try json_util.parseLeaky(
        aa,
        "[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}]",
    );
    const extra_body = try json_util.parseLeaky(
        aa,
        "{\"temperature\":0.2,\"metadata\":{\"user_id\":\"u1\"},\"stream\":false}",
    );
    const extra_hdrs = [_]mod.Header{
        .{ .name = @constCast("anthropic-version"), .value = @constCast("2099-01-01") },
        .{ .name = @constCast("user-agent"), .value = @constCast("custom-agent/2") },
        .{ .name = @constCast("X-Trace"), .value = @constCast("ok") },
    };

    var tr = transcript.Transcript.init(gpa);
    defer tr.deinit();
    try tr.appendClone(items.array.items[0]);

    var req = try buildRequest(gpa, .{
        .provider = .anthropic,
        .model = "claude-opus-5-5",
        .api_base = mod.ProviderKind.anthropic.defaultApiBase(),
        .system_prompt = "sys prompt",
        .tools_spec = tools,
        .items = tr.items.items,
        .session_id = "s-extra",
        .stream = true,
        .token = "sk-ant",
        .extra_headers = &extra_hdrs,
        .request_extra = extra_body,
        .wire_cache = &tr.wire_cache,
    });
    defer req.deinit();

    try std.testing.expect(!req.stream);
    try std.testing.expectEqualStrings("sys prompt", req.system_prompt);
    try std.testing.expect(req.tools_json != null);
    try std.testing.expect(std.mem.indexOf(u8, req.tools_json.?, "\"eager_input_streaming\":true") != null);

    const parsed = try json_util.parseLeaky(aa, req.body_json);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), json_util.getFloat(parsed, "temperature").?, 1e-9);
    try std.testing.expectEqualStrings("u1", json_util.getString(parsed.object.get("metadata").?, "user_id").?);
    try std.testing.expectEqual(@as(?bool, false), json_util.getBool(parsed, "stream"));

    var av_count: usize = 0;
    var ua_count: usize = 0;
    for (req.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "anthropic-version")) {
            av_count += 1;
            try std.testing.expectEqualStrings("2099-01-01", h.value);
        }
        if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
            ua_count += 1;
            try std.testing.expectEqualStrings("custom-agent/2", h.value);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), av_count);
    try std.testing.expectEqual(@as(usize, 1), ua_count);

    var sa = StreamAssembler.init(gpa);
    defer sa.deinit();
    const evil_stream =
        "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":5}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":99999999,\"content_block\":{\"type\":\"text\",\"text\":\"dos\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":4096,\"content_block\":{\"type\":\"text\",\"text\":\"edge\"}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"ok\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":99999999,\"delta\":{\"type\":\"text_delta\",\"text\":\"ignored\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    try sa.feed(evil_stream, null);
    try std.testing.expectEqual(@as(usize, 1), sa.blocks.items.len);
    var resp = try sa.finish(null);
    defer resp.deinit();
    try std.testing.expectEqual(@as(usize, 1), resp.output.array.items.len);
    try std.testing.expectEqualStrings("ok", json_util.getString(resp.output.array.items[0], "text").?);
}

test "anthropic P1 fixes: dotted Claude slug normalization, >u32 SSE index safety, and saturating usage" {
    const gpa = std.testing.allocator;

    try std.testing.expect(isOldNoAdaptiveThinking("claude-haiku-4.5"));
    try std.testing.expect(isOldNoAdaptiveThinking("claude-sonnet-4.5"));
    try std.testing.expect(isOldNoAdaptiveThinking("my-gw-claude-opus-4.5"));
    try std.testing.expect(!isOldNoAdaptiveThinking("claude-opus-5.5"));
    try std.testing.expect(takesSystem("claude-sonnet-5.5"));
    try std.testing.expect(takesSystem("claude-opus-5.5"));
    try std.testing.expect(takesSystem("claude-haiku-5.5"));
    try std.testing.expect(takesSystem("claude-opus-5.6"));
    try std.testing.expect(takesSystem("claude-sonnet-5.6"));

    var sa = StreamAssembler.init(gpa);
    defer sa.deinit();
    const s =
        "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5.5\",\"usage\":{\"input_tokens\":9223372036854775807,\"cache_creation_input_tokens\":500,\"cache_read_input_tokens\":500}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":5000000000,\"content_block\":{\"type\":\"text\",\"text\":\"drop\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":5000000000,\"delta\":{\"type\":\"text_delta\",\"text\":\"drop\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":5000000000}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"ok\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
    try sa.feed(s, null);
    var resp = try sa.finish(null);
    defer resp.deinit();
    try std.testing.expectEqual(@as(usize, 1), resp.output.array.items.len);
    try std.testing.expect(resp.usage.input_tokens >= @as(u64, std.math.maxInt(i64)));
}

test "anthropic parses speed and service_tier across non-stream and merged SSE usage" {
    const gpa = std.testing.allocator;

    // Non-streaming JSON
    {
        var fail: ?mod.StreamFailureInfo = null;
        defer if (fail) |*fi| fi.deinit(gpa);

        var r_fast = try parseNonStreamJson(
            gpa,
            "{\"type\":\"message\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":50,\"output_tokens\":10,\"service_tier\":\"standard\",\"speed\":\"fast\"}}",
            &fail,
        );
        defer r_fast.deinit();
        try std.testing.expect(r_fast.usage.has_usage);
        try std.testing.expectEqual(@as(?meter.BillingTier, .fast_2x), r_fast.usage.billing_tier);

        var r_std_speed = try parseNonStreamJson(
            gpa,
            "{\"type\":\"message\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":50,\"output_tokens\":10,\"speed\":\"standard\"}}",
            &fail,
        );
        defer r_std_speed.deinit();
        try std.testing.expectEqual(@as(?meter.BillingTier, .standard), r_std_speed.usage.billing_tier);

        // service_tier="standard" alone does not override caller speed (leaves billing_tier null).
        var r_std_tier = try parseNonStreamJson(
            gpa,
            "{\"type\":\"message\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":50,\"output_tokens\":10,\"service_tier\":\"standard\"}}",
            &fail,
        );
        defer r_std_tier.deinit();
        try std.testing.expectEqual(@as(?meter.BillingTier, null), r_std_tier.usage.billing_tier);

        // Non-standard service_tier (e.g. "batch") marks unmetered even if speed="fast" is present.
        var r_batch = try parseNonStreamJson(
            gpa,
            "{\"type\":\"message\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":50,\"output_tokens\":10,\"service_tier\":\"batch\",\"speed\":\"fast\"}}",
            &fail,
        );
        defer r_batch.deinit();
        try std.testing.expectEqual(@as(?meter.BillingTier, .unmetered), r_batch.usage.billing_tier);

        var r_unk_speed = try parseNonStreamJson(
            gpa,
            "{\"type\":\"message\",\"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\",\"usage\":{\"input_tokens\":50,\"output_tokens\":10,\"speed\":\"ultrafast\"}}",
            &fail,
        );
        defer r_unk_speed.deinit();
        try std.testing.expectEqual(@as(?meter.BillingTier, .unmetered), r_unk_speed.usage.billing_tier);
    }

    // Streaming: message_start sets speed="fast", message_delta omits speed -> preserved!
    {
        var sa = StreamAssembler.init(gpa);
        defer sa.deinit();
        try sa.feed(
            "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":40,\"output_tokens\":1,\"speed\":\"fast\"}}}\n\n" ++
                "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":10}}\n\n" ++
                "data: {\"type\":\"message_stop\"}\n\n",
            null,
        );
        var resp = try sa.finish(null);
        defer resp.deinit();
        try std.testing.expectEqual(@as(?meter.BillingTier, .fast_2x), resp.usage.billing_tier);
    }

    // Streaming: message_start omits speed, message_delta sets speed="fast" -> picked up!
    {
        var sa = StreamAssembler.init(gpa);
        defer sa.deinit();
        try sa.feed(
            "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":40,\"output_tokens\":1}}}\n\n" ++
                "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":10,\"speed\":\"fast\"}}\n\n" ++
                "data: {\"type\":\"message_stop\"}\n\n",
            null,
        );
        var resp = try sa.finish(null);
        defer resp.deinit();
        try std.testing.expectEqual(@as(?meter.BillingTier, .fast_2x), resp.usage.billing_tier);
    }

    // Streaming: message_start has service_tier="batch" (.unmetered), message_delta has speed="standard" -> stays .unmetered!
    {
        var sa = StreamAssembler.init(gpa);
        defer sa.deinit();
        try sa.feed(
            "data: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":40,\"service_tier\":\"batch\"}}}\n\n" ++
                "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":10,\"speed\":\"standard\"}}\n\n" ++
                "data: {\"type\":\"message_stop\"}\n\n",
            null,
        );
        var resp = try sa.finish(null);
        defer resp.deinit();
        try std.testing.expectEqual(@as(?meter.BillingTier, .unmetered), resp.usage.billing_tier);
    }
}

test "anthropic streaming recognizes usage in start or delta, including explicit zero" {
    const start = "data: {\"type\":\"message_start\",\"message\":{}}\n\n";
    const delta = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n";
    for ([_][]const u8{
        start ++ delta,
        "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":0}}}\n\n" ++ delta,
        start ++ "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":0}}\n\n",
    }, 0..) |events, i| {
        var sa = StreamAssembler.init(std.testing.allocator);
        defer sa.deinit();
        try sa.feed(events, null);
        try sa.feed("data: {\"type\":\"message_stop\"}\n\n", null);
        var resp = try sa.finish(null);
        defer resp.deinit();
        try std.testing.expectEqual(i != 0, resp.usage.has_usage);
    }
}

test "buildRequest: claude plan costume, bearer, attested cch, and API-key path stays unchanged" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const tools = try json_util.parseLeaky(aa, "[]");
    const items = try json_util.parseLeaky(aa, "[{\"role\":\"user\",\"content\":\"日本語の文章です。これはテスト用の長い文です。\"}]");
    if (comptime build_options.enable_claude_oauth) {
        var req = try buildRequest(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-6",
            .api_base = "https://api.anthropic.com",
            .system_prompt = "You are a coding agent.",
            .tools_spec = tools,
            .items = items.array.items,
            .session_id = "sess\"claude",
            .stream = true,
            .is_claude_plan = true,
            .claude_account_uuid = "acct-1",
            .claude_device_id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            .token = "oauth-claude",
        });
        defer req.deinit();

        try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages?beta=true", req.url);
        var saw_bearer = false;
        var saw_beta = false;
        var saw_ua = false;
        for (req.headers) |h| {
            try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "x-api-key"));
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                try std.testing.expectEqualStrings("Bearer oauth-claude", h.value);
                saw_bearer = true;
            } else if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
                try std.testing.expect(std.mem.indexOf(u8, h.value, "oauth-2025-04-20") != null);
                saw_beta = true;
            } else if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                try std.testing.expectEqualStrings(claude_costume.USER_AGENT, h.value);
                saw_ua = true;
            }
        }
        try std.testing.expect(saw_bearer and saw_beta and saw_ua);
        try std.testing.expect(std.mem.indexOf(u8, req.body_json, "cch=00000") == null);
        try std.testing.expect(claude_costume.cchMatchesBody(req.body_json));
        const wire = try json_util.parseLeaky(aa, req.body_json);
        const system = json_util.getArray(wire, "system").?;
        try std.testing.expectEqual(@as(usize, 3), system.len);
        try std.testing.expect(std.mem.indexOf(u8, json_util.getString(system[0], "text").?, "x-anthropic-billing-header:") != null);
        try std.testing.expect(std.mem.indexOf(u8, json_util.getString(system[0], "text").?, "cc_version=2.1.354.e07;") != null);
        try std.testing.expectEqualStrings(claude_costume.IDENTITY, json_util.getString(system[1], "text").?);
        try std.testing.expectEqualStrings("You are a coding agent.", json_util.getString(system[2], "text").?);
        const meta = wire.object.get("metadata").?;
        const user_id = try json_util.parseLeaky(aa, json_util.getString(meta, "user_id").?);
        try std.testing.expectEqualStrings("acct-1", json_util.getString(user_id, "account_uuid").?);
        try std.testing.expectEqualStrings("sess\"claude", json_util.getString(user_id, "session_id").?);

        const extra_body = try json_util.parseLeaky(aa, "{\"system\":\"override-system\",\"metadata\":{\"user_id\":\"override-user\"}}");
        const extra_hdrs = [_]mod.Header{
            .{ .name = @constCast("User-Agent"), .value = @constCast("custom-agent/2") },
            .{ .name = @constCast("anthropic-beta"), .value = @constCast("custom-beta") },
            .{ .name = @constCast("Accept"), .value = @constCast("application/custom") },
        };
        var override_req = try buildRequest(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-6",
            .api_base = "https://api.anthropic.com",
            .system_prompt = "You are a coding agent.",
            .tools_spec = tools,
            .items = items.array.items,
            .session_id = "sess-override",
            .stream = true,
            .is_claude_plan = true,
            .claude_account_uuid = "acct-1",
            .claude_device_id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            .token = "oauth-claude",
            .extra_headers = &extra_hdrs,
            .request_extra = extra_body,
        });
        defer override_req.deinit();
        const override_wire = try json_util.parseLeaky(aa, override_req.body_json);
        try std.testing.expectEqualStrings("override-system", json_util.getString(override_wire, "system").?);
        try std.testing.expectEqualStrings("override-user", json_util.getString(override_wire.object.get("metadata").?, "user_id").?);
        try std.testing.expect(std.mem.indexOf(u8, override_req.body_json, "x-anthropic-billing-header:") == null);

        // Overriding `system` skips cch attestation so billing markers inside messages are never mutated or rejected.
        const billing_msg_items = try json_util.parseLeaky(aa, "[{\"role\":\"user\",\"content\":\"check x-anthropic-billing-header: cch=00000\"}]");
        var billing_msg_req = try buildRequest(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-6",
            .api_base = "https://api.anthropic.com",
            .system_prompt = "You are a coding agent.",
            .tools_spec = tools,
            .items = billing_msg_items.array.items,
            .session_id = "sess-override-msg",
            .stream = true,
            .is_claude_plan = true,
            .claude_account_uuid = "acct-1",
            .claude_device_id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            .token = "oauth-claude",
            .request_extra = extra_body,
        });
        defer billing_msg_req.deinit();
        try std.testing.expect(std.mem.indexOf(u8, billing_msg_req.body_json, "check x-anthropic-billing-header: cch=00000") != null);
        var saw_ua_override = false;
        var saw_beta_override = false;
        var saw_accept_override = false;
        var saw_app = false;
        for (override_req.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) {
                try std.testing.expectEqualStrings("custom-agent/2", h.value);
                saw_ua_override = true;
            } else if (std.ascii.eqlIgnoreCase(h.name, "anthropic-beta")) {
                try std.testing.expectEqualStrings("custom-beta", h.value);
                saw_beta_override = true;
            } else if (std.ascii.eqlIgnoreCase(h.name, "accept")) {
                try std.testing.expectEqualStrings("application/custom", h.value);
                saw_accept_override = true;
            } else if (std.ascii.eqlIgnoreCase(h.name, "x-app")) {
                try std.testing.expectEqualStrings("cli", h.value);
                saw_app = true;
            }
        }
        try std.testing.expect(saw_ua_override and saw_beta_override and saw_accept_override and saw_app);
    } else {
        var disabled_req = try buildRequest(gpa, .{
            .provider = .anthropic,
            .model = "claude-opus-5-6",
            .api_base = "https://api.anthropic.com",
            .system_prompt = "You are a coding agent.",
            .tools_spec = tools,
            .items = items.array.items,
            .session_id = "sess-disabled",
            .stream = true,
            .is_claude_plan = true,
            .claude_account_uuid = "acct-1",
            .claude_device_id = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            .token = "oauth-claude",
        });
        defer disabled_req.deinit();

        try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", disabled_req.url);
        var saw_api_key = false;
        for (disabled_req.headers) |h| {
            try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "authorization"));
            try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "anthropic-beta"));
            try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "x-app"));
            if (std.ascii.eqlIgnoreCase(h.name, "x-api-key")) {
                try std.testing.expectEqualStrings("oauth-claude", h.value);
                saw_api_key = true;
            }
        }
        try std.testing.expect(saw_api_key);
        const disabled_wire = try json_util.parseLeaky(aa, disabled_req.body_json);
        try std.testing.expectEqualStrings("You are a coding agent.", json_util.getString(disabled_wire, "system").?);
        try std.testing.expect(disabled_wire.object.get("metadata") == null);
    }

    var api_req = try buildRequest(gpa, .{
        .provider = .anthropic,
        .model = "claude-opus-5-6",
        .api_base = "https://api.anthropic.com",
        .system_prompt = "You are a coding agent.",
        .tools_spec = tools,
        .items = items.array.items,
        .session_id = "sess-api",
        .stream = true,
        .token = "sk-ant-test",
    });
    defer api_req.deinit();
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", api_req.url);
    const api_wire = try json_util.parseLeaky(aa, api_req.body_json);
    try std.testing.expectEqualStrings("You are a coding agent.", json_util.getString(api_wire, "system").?);
}

test "anthropic wireClaudeModel normalizes Claude dots without touching @account suffixes" {
    const gpa = std.testing.allocator;

    const bare = try wireClaudeModel(gpa, "claude-opus-5.6");
    defer gpa.free(bare);
    try std.testing.expectEqualStrings("claude-opus-5-6", bare);

    const gw = try wireClaudeModel(gpa, "gw/claude-opus-5.6@team.prod");
    defer gpa.free(gw);
    try std.testing.expectEqualStrings("gw/claude-opus-5-6@team.prod", gw);

    var no_alloc = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const unchanged_in = "gw/claude-opus-5-6@team.prod";
    const unchanged = try wireClaudeModel(no_alloc.allocator(), unchanged_in);
    try std.testing.expectEqual(unchanged_in.ptr, unchanged.ptr);
    try std.testing.expectEqualStrings(unchanged_in, unchanged);
    try std.testing.expectEqual(@as(usize, 0), no_alloc.alloc_index);
}
