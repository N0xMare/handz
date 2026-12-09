const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const mod = @import("mod.zig");

pub const Value = json_util.Value;
pub const OTHER_URL_IMAGE = "[harness] an image that was not inline data was left out when the transcript changed format";

/// Converts transcript items between `openai-responses`, `anthropic`, and `openai-chat`
/// by pivoting through the canonical Responses item representation.
pub fn convert(allocator: Allocator, items: []const Value, src: mod.ProviderKind, dst: mod.ProviderKind) !json_util.Array {
    if (!src.isEnabled() or !dst.isEnabled()) return error.ProviderDisabled;
    if (src == dst) {
        var out = json_util.Array.init(allocator);
        try out.ensureTotalCapacity(items.len);
        for (items) |it| try out.append(try json_util.clone(allocator, it));
        return out;
    }

    var mid = switch (src) {
        .openai_responses => if (comptime build_options.enable_responses) blk: {
            var arr = json_util.Array.init(allocator);
            try arr.ensureTotalCapacity(items.len);
            for (items) |it| try arr.append(try json_util.clone(allocator, it));
            break :blk arr;
        } else return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            try anthropicToResponses(allocator, items)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            try chatToResponses(allocator, items)
        else
            return error.ProviderDisabled,
    };
    defer mid.deinit();

    return switch (dst) {
        .openai_responses => if (comptime build_options.enable_responses) blk: {
            var res = json_util.Array.init(allocator);
            try res.ensureTotalCapacity(mid.items.len);
            for (mid.items) |it| try res.append(try json_util.clone(allocator, it));
            break :blk res;
        } else return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            try responsesToAnthropic(allocator, mid.items)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            try responsesToChat(allocator, mid.items)
        else
            return error.ProviderDisabled,
    };
}

fn isValidAnthropicId(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Sanitizes tool call IDs to Anthropic's `^[a-zA-Z0-9_-]{1,64}$` constraint with collision-safe mapping.
pub fn anthropicId(
    allocator: Allocator,
    raw: []const u8,
    mapping: *std.StringHashMap([]const u8),
    used: *std.StringHashMap(void),
) ![]const u8 {
    if (mapping.get(raw)) |existing| return existing;
    if (isValidAnthropicId(raw) and !used.contains(raw)) {
        const dup = try allocator.dupe(u8, raw);
        try mapping.put(try allocator.dupe(u8, raw), dup);
        try used.put(dup, {});
        return dup;
    }
    var stem_buf: [48]u8 = undefined;
    var stem_len: usize = 0;
    for (raw) |c| {
        if (stem_len >= 48) break;
        stem_buf[stem_len] = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_';
        stem_len += 1;
    }
    const trimmed = std.mem.trim(u8, stem_buf[0..stem_len], "_");
    const stem = if (trimmed.len > 0) trimmed else "call";
    const h = json_util.sha256Hex(raw);
    const full = try std.fmt.allocPrint(allocator, "{s}_{s}", .{ stem, h[0..12] });
    const cand = if (full.len > 64) full[0..64] else full;
    std.debug.assert(isValidAnthropicId(cand));
    try mapping.put(try allocator.dupe(u8, raw), cand);
    try used.put(cand, {});
    return cand;
}

fn assertValidConvertedItems(dst: mod.ProviderKind, items: []const Value) void {
    if (comptime std.debug.runtime_safety) {
        for (items) |it| {
            std.debug.assert(it == .object);
            switch (dst) {
                .openai_responses => {
                    const t = json_util.getString(it, "type") orelse unreachable;
                    const valid_t = std.mem.eql(u8, t, "message") or
                        std.mem.eql(u8, t, "function_call") or
                        std.mem.eql(u8, t, "function_call_output");
                    std.debug.assert(valid_t);
                    if (std.mem.eql(u8, t, "message")) {
                        const role = json_util.getString(it, "role") orelse unreachable;
                        std.debug.assert(std.mem.eql(u8, role, "user") or
                            std.mem.eql(u8, role, "assistant") or
                            std.mem.eql(u8, role, "developer") or
                            std.mem.eql(u8, role, "system"));
                    }
                },
                .anthropic => {
                    const role = json_util.getString(it, "role") orelse unreachable;
                    std.debug.assert(std.mem.eql(u8, role, "system") or
                        std.mem.eql(u8, role, "user") or
                        std.mem.eql(u8, role, "assistant"));
                    std.debug.assert(it.object.contains("content"));
                },
                .openai_chat => {
                    const role = json_util.getString(it, "role") orelse unreachable;
                    std.debug.assert(std.mem.eql(u8, role, "user") or
                        std.mem.eql(u8, role, "assistant") or
                        std.mem.eql(u8, role, "tool"));
                    std.debug.assert(it.object.contains("content"));
                },
            }
        }
    }
}

fn clonePathImagePart(allocator: Allocator, src: Value) !?Value {
    if (src != .object) return null;
    const path = json_util.getString(src, "path") orelse return null;
    if (path.len == 0) return null;
    var obj: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &obj, "type", "image");
    try json_util.putString(allocator, &obj, "path", path);
    if (json_util.getBool(src, "immutable")) |imm| {
        try json_util.putBool(allocator, &obj, "immutable", imm);
    }
    if (json_util.getString(src, "detail")) |det| {
        try json_util.putString(allocator, &obj, "detail", det);
    }
    if (src.object.get("cache_control")) |cc| {
        try json_util.putValue(allocator, &obj, "cache_control", try json_util.clone(allocator, cc));
    }
    return .{ .object = obj };
}

fn responsesPartsFromBlocks(allocator: Allocator, blocks: []const Value) !json_util.Array {
    var out = json_util.Array.init(allocator);
    for (blocks) |b| {
        if (b != .object) continue;
        const t = json_util.getString(b, "type") orelse continue;
        if ((std.mem.eql(u8, t, "text") or std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text"))) {
            if (json_util.getString(b, "text")) |txt| {
                if (txt.len > 0) {
                    var obj: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &obj, "type", "input_text");
                    try json_util.putString(allocator, &obj, "text", txt);
                    try out.append(.{ .object = obj });
                }
            }
        } else if (std.mem.eql(u8, t, "image")) {
            if (b.object.get("source")) |src| {
                if (src == .object and std.mem.eql(u8, json_util.getString(src, "type") orelse "", "base64")) {
                    const mt = json_util.getString(src, "media_type") orelse "";
                    const data = json_util.getString(src, "data") orelse "";
                    const url = try std.fmt.allocPrint(allocator, "data:{s};base64,{s}", .{ mt, data });
                    var obj: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &obj, "type", "input_image");
                    try json_util.putString(allocator, &obj, "image_url", url);
                    try out.append(.{ .object = obj });
                    continue;
                }
            }
            if (try clonePathImagePart(allocator, b)) |img_part| {
                try out.append(img_part);
                continue;
            }
            var obj: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &obj, "type", "input_text");
            try json_util.putString(allocator, &obj, "text", OTHER_URL_IMAGE);
            try out.append(.{ .object = obj });
        } else if (std.mem.eql(u8, t, "image_url")) {
            var emitted = false;
            if (b.object.get("image_url")) |iu| {
                const url = if (iu == .string) iu.string else if (iu == .object) (json_util.getString(iu, "url") orelse "") else "";
                if (url.len > 0) {
                    var obj: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &obj, "type", "input_image");
                    try json_util.putString(allocator, &obj, "image_url", url);
                    try out.append(.{ .object = obj });
                    emitted = true;
                }
            }
            if (!emitted) {
                if (try clonePathImagePart(allocator, b)) |img_part| {
                    try out.append(img_part);
                }
            }
        } else if (std.mem.eql(u8, t, "input_image")) {
            var emitted = false;
            if (json_util.getString(b, "image_url")) |url| {
                if (url.len > 0) {
                    var obj: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &obj, "type", "input_image");
                    try json_util.putString(allocator, &obj, "image_url", url);
                    try out.append(.{ .object = obj });
                    emitted = true;
                }
            }
            if (!emitted) {
                if (try clonePathImagePart(allocator, b)) |img_part| {
                    try out.append(img_part);
                }
            }
        }
    }
    return out;
}

fn anthropicPartsFromContent(allocator: Allocator, content: ?Value) !json_util.Array {
    var out = json_util.Array.init(allocator);
    const c = content orelse return out;
    if (c == .string) {
        if (c.string.len > 0) {
            var obj: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &obj, "type", "text");
            try json_util.putString(allocator, &obj, "text", c.string);
            try out.append(.{ .object = obj });
        }
        return out;
    }
    if (c != .array) return out;
    for (c.array.items) |p| {
        if (p != .object) continue;
        const t = json_util.getString(p, "type") orelse continue;
        if (std.mem.eql(u8, t, "input_text") or std.mem.eql(u8, t, "output_text") or std.mem.eql(u8, t, "text")) {
            if (json_util.getString(p, "text")) |txt| {
                if (txt.len > 0) {
                    var obj: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &obj, "type", "text");
                    try json_util.putString(allocator, &obj, "text", txt);
                    try out.append(.{ .object = obj });
                }
            }
        } else if (std.mem.eql(u8, t, "refusal")) {
            if (json_util.getString(p, "refusal")) |txt| {
                if (txt.len > 0) {
                    var obj: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &obj, "type", "text");
                    try json_util.putString(allocator, &obj, "text", txt);
                    try out.append(.{ .object = obj });
                }
            }
        } else if (std.mem.eql(u8, t, "image")) {
            if (p.object.get("source")) |src| {
                if (src == .object) {
                    const st = json_util.getString(src, "type") orelse "";
                    if (std.mem.eql(u8, st, "base64") or std.mem.eql(u8, st, "url")) {
                        try out.append(try json_util.clone(allocator, p));
                        continue;
                    }
                }
            }
            if (try clonePathImagePart(allocator, p)) |img_part| {
                try out.append(img_part);
                continue;
            }
            var obj: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &obj, "type", "text");
            try json_util.putString(allocator, &obj, "text", OTHER_URL_IMAGE);
            try out.append(.{ .object = obj });
        } else if (std.mem.eql(u8, t, "input_image") or std.mem.eql(u8, t, "image_url")) {
            const raw_url = blk: {
                if (p.object.get("image_url")) |iu| {
                    if (iu == .string) break :blk iu.string;
                    if (iu == .object) break :blk json_util.getString(iu, "url") orelse "";
                }
                break :blk "";
            };
            if (mod.parseDataUrl(raw_url)) |du| {
                var src: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &src, "type", "base64");
                try json_util.putString(allocator, &src, "media_type", du.media_type);
                try json_util.putString(allocator, &src, "data", du.base64_data);
                var obj: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &obj, "type", "image");
                try json_util.putValue(allocator, &obj, "source", .{ .object = src });
                try out.append(.{ .object = obj });
            } else if (raw_url.len == 0) {
                if (try clonePathImagePart(allocator, p)) |img_part| {
                    try out.append(img_part);
                } else {
                    var obj: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &obj, "type", "text");
                    try json_util.putString(allocator, &obj, "text", OTHER_URL_IMAGE);
                    try out.append(.{ .object = obj });
                }
            } else {
                var obj: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &obj, "type", "text");
                try json_util.putString(allocator, &obj, "text", OTHER_URL_IMAGE);
                try out.append(.{ .object = obj });
            }
        }
    }
    return out;
}

pub fn responsesToAnthropic(allocator: Allocator, items: []const Value) !json_util.Array {
    var out = json_util.Array.init(allocator);
    var id_map = std.StringHashMap([]const u8).init(allocator);
    defer id_map.deinit();
    var used = std.StringHashMap(void).init(allocator);
    defer used.deinit();

    for (items) |it| {
        if (it != .object) continue;
        const t = json_util.getString(it, "type") orelse "";
        const role = json_util.getString(it, "role") orelse "";

        if (std.mem.eql(u8, t, "function_call")) {
            const args_raw = json_util.getString(it, "arguments") orelse "{}";
            const parsed_inp: Value = blk: {
                const v = json_util.parseLeaky(allocator, args_raw) catch break :blk json_util.newObject();
                break :blk if (v == .object) v else json_util.newObject();
            };
            const cid = try anthropicId(allocator, json_util.getString(it, "call_id") orelse "", &id_map, &used);
            var blk_obj: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &blk_obj, "type", "tool_use");
            try json_util.putString(allocator, &blk_obj, "id", cid);
            try json_util.putString(allocator, &blk_obj, "name", json_util.getString(it, "name") orelse "");
            try json_util.putValue(allocator, &blk_obj, "input", parsed_inp);
            try pushAnthropicMsg(allocator, &out, "assistant", &.{.{ .object = blk_obj }});
        } else if (std.mem.eql(u8, t, "function_call_output")) {
            const cid = try anthropicId(allocator, json_util.getString(it, "call_id") orelse "", &id_map, &used);
            var blk_obj: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &blk_obj, "type", "tool_result");
            try json_util.putString(allocator, &blk_obj, "tool_use_id", cid);
            if (it.object.get("output")) |o| {
                if (o == .string) {
                    try json_util.putString(allocator, &blk_obj, "content", o.string);
                } else {
                    const parts = try anthropicPartsFromContent(allocator, o);
                    if (parts.items.len > 0) {
                        try json_util.putValue(allocator, &blk_obj, "content", .{ .array = parts });
                    } else {
                        try json_util.putString(allocator, &blk_obj, "content", "");
                    }
                }
            } else {
                try json_util.putString(allocator, &blk_obj, "content", "");
            }
            try pushAnthropicMsg(allocator, &out, "user", &.{.{ .object = blk_obj }});
        } else if (std.mem.eql(u8, t, "reasoning")) {
            continue;
        } else if (std.mem.eql(u8, role, "developer") or std.mem.eql(u8, role, "system")) {
            const txt = try json_util.extractPlainText(allocator, it.object.get("content") orelse .null);
            var msg: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &msg, "role", "system");
            try json_util.putString(allocator, &msg, "content", txt);
            try out.append(.{ .object = msg });
        } else if (std.mem.eql(u8, role, "user") or std.mem.eql(u8, role, "assistant")) {
            const parts = try anthropicPartsFromContent(allocator, it.object.get("content"));
            try pushAnthropicMsg(allocator, &out, role, parts.items);
        }
    }
    assertValidConvertedItems(.anthropic, out.items);
    return out;
}

fn isAllToolResultBlocks(blocks: []const Value) bool {
    if (blocks.len == 0) return false;
    for (blocks) |b| {
        if (b != .object) return false;
        if (!std.mem.eql(u8, json_util.getString(b, "type") orelse "", "tool_result")) return false;
    }
    return true;
}

fn pushAnthropicMsg(allocator: Allocator, out: *json_util.Array, role: []const u8, blocks: []const Value) !void {
    if (blocks.len == 0) return;
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.* == .object) {
            const last_role = json_util.getString(last.*, "role") orelse "";
            const merge_assistant = std.mem.eql(u8, role, "assistant") and std.mem.eql(u8, last_role, "assistant");
            const merge_tool_results = std.mem.eql(u8, role, "user") and std.mem.eql(u8, last_role, "user") and isAllToolResultBlocks(blocks);
            if (merge_assistant or merge_tool_results) {
                if (last.object.getPtr("content")) |c_ptr| {
                    if (c_ptr.* == .array and (merge_assistant or isAllToolResultBlocks(c_ptr.array.items))) {
                        for (blocks) |b| try c_ptr.array.append(b);
                        return;
                    }
                }
            }
        }
    }
    var arr = json_util.Array.init(allocator);
    for (blocks) |b| try arr.append(b);
    var msg: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &msg, "role", role);
    try json_util.putValue(allocator, &msg, "content", .{ .array = arr });
    try out.append(.{ .object = msg });
}

pub fn anthropicToResponses(allocator: Allocator, items: []const Value) !json_util.Array {
    var out = json_util.Array.init(allocator);
    for (items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        const c = it.object.get("content") orelse .null;

        if (std.mem.eql(u8, role, "system")) {
            const txt = try json_util.extractPlainText(allocator, c);
            var part: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &part, "type", "input_text");
            try json_util.putString(allocator, &part, "text", txt);
            var carr = json_util.Array.init(allocator);
            try carr.append(.{ .object = part });
            var msg: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &msg, "type", "message");
            try json_util.putString(allocator, &msg, "role", "developer");
            try json_util.putValue(allocator, &msg, "content", .{ .array = carr });
            try out.append(.{ .object = msg });
            continue;
        }

        var blocks = json_util.Array.init(allocator);
        if (c == .string) {
            var tb: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &tb, "type", "text");
            try json_util.putString(allocator, &tb, "text", c.string);
            try blocks.append(.{ .object = tb });
        } else if (c == .array) {
            for (c.array.items) |b| if (b == .object) try blocks.append(b);
        }

        if (std.mem.eql(u8, role, "assistant")) {
            var texts = json_util.Array.init(allocator);
            for (blocks.items) |b| {
                const bt = json_util.getString(b, "type") orelse continue;
                if (std.mem.eql(u8, bt, "text")) {
                    if (json_util.getString(b, "text")) |txt| {
                        if (txt.len > 0) {
                            var part: json_util.ObjectMap = .empty;
                            try json_util.putString(allocator, &part, "type", "output_text");
                            try json_util.putString(allocator, &part, "text", txt);
                            try texts.append(.{ .object = part });
                        }
                    }
                } else if (std.mem.eql(u8, bt, "tool_use")) {
                    if (texts.items.len > 0) {
                        var msg: json_util.ObjectMap = .empty;
                        try json_util.putString(allocator, &msg, "type", "message");
                        try json_util.putString(allocator, &msg, "role", "assistant");
                        try json_util.putValue(allocator, &msg, "content", .{ .array = texts });
                        try out.append(.{ .object = msg });
                        texts = json_util.Array.init(allocator);
                    }
                    const inp_val = b.object.get("input") orelse json_util.newObject();
                    const args_str = try json_util.stringify(allocator, inp_val);
                    var fc: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &fc, "type", "function_call");
                    try json_util.putString(allocator, &fc, "call_id", json_util.getString(b, "id") orelse "");
                    try json_util.putString(allocator, &fc, "name", json_util.getString(b, "name") orelse "");
                    try json_util.putString(allocator, &fc, "arguments", args_str);
                    try out.append(.{ .object = fc });
                }
            }
            if (texts.items.len > 0) {
                var msg: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &msg, "type", "message");
                try json_util.putString(allocator, &msg, "role", "assistant");
                try json_util.putValue(allocator, &msg, "content", .{ .array = texts });
                try out.append(.{ .object = msg });
            }
        } else if (std.mem.eql(u8, role, "user")) {
            var parts = json_util.Array.init(allocator);
            for (blocks.items) |b| {
                const bt = json_util.getString(b, "type") orelse continue;
                if (std.mem.eql(u8, bt, "tool_result")) {
                    const rc = b.object.get("content") orelse .null;
                    const sub = if (rc == .array) try responsesPartsFromBlocks(allocator, rc.array.items) else json_util.Array.init(allocator);
                    const txt = if (rc == .string) rc.string else try json_util.extractPlainText(allocator, rc);

                    var fco: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &fco, "type", "function_call_output");
                    try json_util.putString(allocator, &fco, "call_id", json_util.getString(b, "tool_use_id") orelse "");
                    try json_util.putString(allocator, &fco, "output", txt);
                    try out.append(.{ .object = fco });

                    for (sub.items) |sp| {
                        const st = json_util.getString(sp, "type") orelse "";
                        if (std.mem.eql(u8, st, "input_image") or std.mem.eql(u8, st, "image")) {
                            try parts.append(sp);
                        }
                    }
                } else {
                    const one = try responsesPartsFromBlocks(allocator, &.{b});
                    for (one.items) |p| try parts.append(p);
                }
            }
            if (parts.items.len > 0) {
                var umsg: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &umsg, "type", "message");
                try json_util.putString(allocator, &umsg, "role", "user");
                try json_util.putValue(allocator, &umsg, "content", .{ .array = parts });
                try out.append(.{ .object = umsg });
            }
        }
    }
    assertValidConvertedItems(.openai_responses, out.items);
    return out;
}

pub fn responsesToChat(allocator: Allocator, items: []const Value) !json_util.Array {
    var out = json_util.Array.init(allocator);
    for (items) |it| {
        if (it != .object) continue;
        const t = json_util.getString(it, "type") orelse "";
        const role = json_util.getString(it, "role") orelse "";

        if (std.mem.eql(u8, t, "reasoning")) continue;
        if (std.mem.eql(u8, t, "function_call")) {
            var fn_obj: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &fn_obj, "name", json_util.getString(it, "name") orelse "");
            try json_util.putString(allocator, &fn_obj, "arguments", json_util.getString(it, "arguments") orelse "{}");
            var tc: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &tc, "id", json_util.getString(it, "call_id") orelse "");
            try json_util.putString(allocator, &tc, "type", "function");
            try json_util.putValue(allocator, &tc, "function", .{ .object = fn_obj });

            if (out.items.len > 0 and std.mem.eql(u8, json_util.getString(out.items[out.items.len - 1], "role") orelse "", "assistant")) {
                const last = &out.items[out.items.len - 1].object;
                if (last.getPtr("tool_calls")) |tcs| {
                    if (tcs.* == .array) {
                        try tcs.array.append(.{ .object = tc });
                        continue;
                    }
                }
                var arr = json_util.Array.init(allocator);
                try arr.append(.{ .object = tc });
                try json_util.putValue(allocator, last, "tool_calls", .{ .array = arr });
            } else {
                var arr = json_util.Array.init(allocator);
                try arr.append(.{ .object = tc });
                var msg: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &msg, "role", "assistant");
                try json_util.putString(allocator, &msg, "content", "");
                try json_util.putValue(allocator, &msg, "tool_calls", .{ .array = arr });
                try out.append(.{ .object = msg });
            }
        } else if (std.mem.eql(u8, t, "function_call_output")) {
            const o = it.object.get("output") orelse .null;
            const txt = if (o == .string) o.string else try json_util.extractPlainText(allocator, o);
            var msg: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &msg, "role", "tool");
            try json_util.putString(allocator, &msg, "tool_call_id", json_util.getString(it, "call_id") orelse "");
            try json_util.putString(allocator, &msg, "content", txt);
            try out.append(.{ .object = msg });
        } else if (std.mem.eql(u8, role, "developer") or std.mem.eql(u8, role, "system")) {
            const txt = try json_util.extractPlainText(allocator, it.object.get("content") orelse .null);
            var msg: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &msg, "role", "user");
            try json_util.putString(allocator, &msg, "content", txt);
            try out.append(.{ .object = msg });
        } else if (std.mem.eql(u8, role, "user")) {
            const c = it.object.get("content") orelse .null;
            if (c == .string) {
                var msg: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &msg, "role", "user");
                try json_util.putString(allocator, &msg, "content", c.string);
                try out.append(.{ .object = msg });
            } else if (c == .array) {
                const rparts = try responsesPartsFromBlocks(allocator, c.array.items);
                var all_text = true;
                for (rparts.items) |p| {
                    if (!std.mem.eql(u8, json_util.getString(p, "type") orelse "", "input_text")) {
                        all_text = false;
                        break;
                    }
                }
                var msg: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &msg, "role", "user");
                if (all_text) {
                    const txt = try json_util.extractPlainText(allocator, .{ .array = rparts });
                    try json_util.putString(allocator, &msg, "content", txt);
                } else {
                    var cparts = json_util.Array.init(allocator);
                    for (rparts.items) |p| {
                        const pt = json_util.getString(p, "type") orelse "";
                        if (std.mem.eql(u8, pt, "input_image")) {
                            if (json_util.getString(p, "image_url")) |u| {
                                if (u.len > 0) {
                                    var iu: json_util.ObjectMap = .empty;
                                    try json_util.putString(allocator, &iu, "url", u);
                                    var block: json_util.ObjectMap = .empty;
                                    try json_util.putString(allocator, &block, "type", "image_url");
                                    try json_util.putValue(allocator, &block, "image_url", .{ .object = iu });
                                    try cparts.append(.{ .object = block });
                                    continue;
                                }
                            }
                            if (try clonePathImagePart(allocator, p)) |img_part| {
                                try cparts.append(img_part);
                                continue;
                            }
                        } else if (std.mem.eql(u8, pt, "image")) {
                            if (try clonePathImagePart(allocator, p)) |img_part| {
                                try cparts.append(img_part);
                                continue;
                            }
                        } else {
                            var block: json_util.ObjectMap = .empty;
                            try json_util.putString(allocator, &block, "type", "text");
                            try json_util.putString(allocator, &block, "text", json_util.getString(p, "text") orelse "");
                            try cparts.append(.{ .object = block });
                        }
                    }
                    try json_util.putValue(allocator, &msg, "content", .{ .array = cparts });
                }
                try out.append(.{ .object = msg });
            }
        } else if (std.mem.eql(u8, role, "assistant")) {
            const txt = try json_util.extractPlainText(allocator, it.object.get("content") orelse .null);
            if (txt.len > 0) {
                if (out.items.len > 0 and
                    std.mem.eql(u8, json_util.getString(out.items[out.items.len - 1], "role") orelse "", "assistant"))
                {
                    const prev = json_util.getString(out.items[out.items.len - 1], "content") orelse "";
                    const joined = if (prev.len > 0)
                        try std.fmt.allocPrint(allocator, "{s}{s}", .{ prev, txt })
                    else
                        txt;
                    try json_util.putString(allocator, &out.items[out.items.len - 1].object, "content", joined);
                } else {
                    var msg: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &msg, "role", "assistant");
                    try json_util.putString(allocator, &msg, "content", txt);
                    try out.append(.{ .object = msg });
                }
            }
        }
    }
    assertValidConvertedItems(.openai_chat, out.items);
    return out;
}

pub fn chatToResponses(allocator: Allocator, items: []const Value) !json_util.Array {
    var out = json_util.Array.init(allocator);
    for (items) |it| {
        if (it != .object) continue;
        const role = json_util.getString(it, "role") orelse continue;
        const c = it.object.get("content") orelse .null;

        if (std.mem.eql(u8, role, "system") or std.mem.eql(u8, role, "developer")) {
            const txt = try json_util.extractPlainText(allocator, c);
            var part: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &part, "type", "input_text");
            try json_util.putString(allocator, &part, "text", txt);
            var carr = json_util.Array.init(allocator);
            try carr.append(.{ .object = part });
            var msg: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &msg, "type", "message");
            try json_util.putString(allocator, &msg, "role", "developer");
            try json_util.putValue(allocator, &msg, "content", .{ .array = carr });
            try out.append(.{ .object = msg });
        } else if (std.mem.eql(u8, role, "user")) {
            var parts = json_util.Array.init(allocator);
            if (c == .string) {
                var part: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &part, "type", "input_text");
                try json_util.putString(allocator, &part, "text", c.string);
                try parts.append(.{ .object = part });
            } else if (c == .array) {
                parts = try responsesPartsFromBlocks(allocator, c.array.items);
            }
            if (parts.items.len > 0) {
                var msg: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &msg, "type", "message");
                try json_util.putString(allocator, &msg, "role", "user");
                try json_util.putValue(allocator, &msg, "content", .{ .array = parts });
                try out.append(.{ .object = msg });
            }
        } else if (std.mem.eql(u8, role, "assistant")) {
            const txt = try json_util.extractPlainText(allocator, c);
            if (txt.len > 0) {
                var part: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &part, "type", "output_text");
                try json_util.putString(allocator, &part, "text", txt);
                var carr = json_util.Array.init(allocator);
                try carr.append(.{ .object = part });
                var msg: json_util.ObjectMap = .empty;
                try json_util.putString(allocator, &msg, "type", "message");
                try json_util.putString(allocator, &msg, "role", "assistant");
                try json_util.putValue(allocator, &msg, "content", .{ .array = carr });
                try out.append(.{ .object = msg });
            }
            if (json_util.getArray(it, "tool_calls")) |tcs| {
                for (tcs) |tc| {
                    if (tc != .object) continue;
                    const fn_val = tc.object.get("function") orelse .null;
                    var fc: json_util.ObjectMap = .empty;
                    try json_util.putString(allocator, &fc, "type", "function_call");
                    try json_util.putString(allocator, &fc, "call_id", json_util.getString(tc, "id") orelse "");
                    try json_util.putString(allocator, &fc, "name", json_util.getString(fn_val, "name") orelse "");
                    try json_util.putString(allocator, &fc, "arguments", json_util.getString(fn_val, "arguments") orelse "{}");
                    try out.append(.{ .object = fc });
                }
            }
        } else if (std.mem.eql(u8, role, "tool")) {
            const txt = if (c == .string) c.string else try json_util.extractPlainText(allocator, c);
            var fco: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &fco, "type", "function_call_output");
            try json_util.putString(allocator, &fco, "call_id", json_util.getString(it, "tool_call_id") orelse "");
            try json_util.putString(allocator, &fco, "output", txt);
            try out.append(.{ .object = fco });
        }
    }
    assertValidConvertedItems(.openai_responses, out.items);
    return out;
}

test "cross-provider conversion sanitizes Anthropic tool IDs and drops reasoning" {
    if (comptime !(build_options.enable_responses and build_options.enable_anthropic and build_options.enable_chat)) return;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const resp_items = try json_util.parseLeaky(aa,
        \\[{"type":"message","role":"user","content":[{"type":"input_text","text":"run ls"}]},
        \\ {"type":"reasoning","id":"r1","encrypted_content":"enc"},
        \\ {"type":"function_call","call_id":"fc|weird|id|with|pipes","name":"bash","arguments":"{\"command\":\"ls\"}"},
        \\ {"type":"function_call_output","call_id":"fc|weird|id|with|pipes","output":"a.txt"}]
    );

    const ant = try convert(aa, resp_items.array.items, .openai_responses, .anthropic);
    try std.testing.expectEqual(@as(usize, 3), ant.items.len);
    const tu = ant.items[1].object.get("content").?.array.items[0];
    const tr = ant.items[2].object.get("content").?.array.items[0];
    const tid = json_util.getString(tu, "id").?;
    try std.testing.expect(isValidAnthropicId(tid));
    try std.testing.expectEqualStrings(tid, json_util.getString(tr, "tool_use_id").?);

    // Round-trip Anthropic -> Chat
    const chat_msgs = try convert(aa, ant.items, .anthropic, .openai_chat);
    try std.testing.expectEqual(@as(usize, 3), chat_msgs.items.len);
    try std.testing.expectEqualStrings("tool", json_util.getString(chat_msgs.items[2], "role").?);
}

test "cross-provider conversion preserves immutable path image blobs across Responses, Anthropic, and Chat" {
    if (comptime !(build_options.enable_responses and build_options.enable_anthropic and build_options.enable_chat)) return;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const resp_items = try json_util.parseLeaky(aa,
        \\[
        \\ {"type":"message","role":"user","content":[
        \\   {"type":"input_text","text":"check screenshot"},
        \\   {"type":"image","path":"/tmp/fake.png","immutable":true}
        \\ ]}
        \\]
    );

    // Responses -> Anthropic
    const ant = try convert(aa, resp_items.array.items, .openai_responses, .anthropic);
    const ant_parts = json_util.getArray(ant.items[0], "content").?;
    try std.testing.expectEqual(@as(usize, 2), ant_parts.len);
    try std.testing.expectEqualStrings("image", json_util.getString(ant_parts[1], "type").?);
    try std.testing.expectEqualStrings("/tmp/fake.png", json_util.getString(ant_parts[1], "path").?);
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(ant_parts[1], "immutable"));

    // Anthropic -> Chat
    const chat_msgs = try convert(aa, ant.items, .anthropic, .openai_chat);
    const chat_parts = json_util.getArray(chat_msgs.items[0], "content").?;
    try std.testing.expectEqual(@as(usize, 2), chat_parts.len);
    try std.testing.expectEqualStrings("image", json_util.getString(chat_parts[1], "type").?);
    try std.testing.expectEqualStrings("/tmp/fake.png", json_util.getString(chat_parts[1], "path").?);
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(chat_parts[1], "immutable"));

    // Chat -> Responses
    const back_resp = try convert(aa, chat_msgs.items, .openai_chat, .openai_responses);
    const resp_parts = json_util.getArray(back_resp.items[0], "content").?;
    try std.testing.expectEqual(@as(usize, 2), resp_parts.len);
    try std.testing.expectEqualStrings("image", json_util.getString(resp_parts[1], "type").?);
    try std.testing.expectEqualStrings("/tmp/fake.png", json_util.getString(resp_parts[1], "path").?);
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(resp_parts[1], "immutable"));

    // Responses -> Chat directly + Chat -> Anthropic directly
    const r2c = try convert(aa, resp_items.array.items, .openai_responses, .openai_chat);
    const c2a = try convert(aa, r2c.items, .openai_chat, .anthropic);
    const c2a_parts = json_util.getArray(c2a.items[0], "content").?;
    try std.testing.expectEqualStrings("/tmp/fake.png", json_util.getString(c2a_parts[1], "path").?);
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(c2a_parts[1], "immutable"));

    // Anthropic tool_result containing immutable path image survives Anthropic -> Responses
    const ant_tr = try json_util.parseLeaky(aa,
        \\[
        \\ {"role":"user","content":[
        \\   {"type":"tool_result","tool_use_id":"t1","content":[
        \\     {"type":"text","text":"screenshot saved"},
        \\     {"type":"image","path":"/tmp/tool.png","immutable":true}
        \\   ]}
        \\ ]}
        \\]
    );
    const tr_resp = try convert(aa, ant_tr.array.items, .anthropic, .openai_responses);
    try std.testing.expectEqual(@as(usize, 2), tr_resp.items.len);
    const tr_img = json_util.getArray(tr_resp.items[1], "content").?[0];
    try std.testing.expectEqualStrings("/tmp/tool.png", json_util.getString(tr_img, "path").?);
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(tr_img, "immutable"));
}

test "cross-provider conversion keeps Chat tool_calls merged and tool_result images after all tool messages" {
    if (comptime !(build_options.enable_responses and build_options.enable_anthropic and build_options.enable_chat)) return;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // Trigger (a) & (b): interleaved assistant [text1, tool_use(t1), text2, tool_use(t2)] +
    // user [tool_result(t1, [text, image]), tool_result(t2, text)] -> Anthropic -> Chat
    const ant_msgs = try json_util.parseLeaky(aa,
        \\[
        \\ {"role":"assistant","content":[
        \\   {"type":"text","text":"step1 "},
        \\   {"type":"tool_use","id":"tu1","name":"bash","input":{"command":"ls"}},
        \\   {"type":"text","text":"step2"},
        \\   {"type":"tool_use","id":"tu2","name":"bash","input":{"command":"pwd"}}
        \\ ]},
        \\ {"role":"user","content":[
        \\   {"type":"tool_result","tool_use_id":"tu1","content":[
        \\     {"type":"text","text":"out1"},
        \\     {"type":"image","path":"/tmp/t1.png","immutable":true}
        \\   ]},
        \\   {"type":"tool_result","tool_use_id":"tu2","content":"out2"}
        \\ ]}
        \\]
    );

    const chat_msgs = try convert(aa, ant_msgs.array.items, .anthropic, .openai_chat);
    // Must be: [assistant(content="step1 step2", tool_calls=[tu1, tu2]), tool(tu1), tool(tu2), user([img])]
    try std.testing.expectEqual(@as(usize, 4), chat_msgs.items.len);
    try std.testing.expectEqualStrings("assistant", json_util.getString(chat_msgs.items[0], "role").?);
    try std.testing.expectEqualStrings("step1 step2", json_util.getString(chat_msgs.items[0], "content").?);
    const tcs = json_util.getArray(chat_msgs.items[0], "tool_calls").?;
    try std.testing.expectEqual(@as(usize, 2), tcs.len);
    try std.testing.expectEqualStrings("tool", json_util.getString(chat_msgs.items[1], "role").?);
    try std.testing.expectEqualStrings("tu1", json_util.getString(chat_msgs.items[1], "tool_call_id").?);
    try std.testing.expectEqualStrings("tool", json_util.getString(chat_msgs.items[2], "role").?);
    try std.testing.expectEqualStrings("tu2", json_util.getString(chat_msgs.items[2], "tool_call_id").?);
    try std.testing.expectEqualStrings("user", json_util.getString(chat_msgs.items[3], "role").?);
    const user_parts = json_util.getArray(chat_msgs.items[3], "content").?;
    try std.testing.expectEqual(@as(usize, 1), user_parts.len);
    try std.testing.expectEqualStrings("/tmp/t1.png", json_util.getString(user_parts[0], "path").?);
}
