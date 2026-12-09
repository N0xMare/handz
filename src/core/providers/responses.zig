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

/// Item types whose `id` is stripped before sending with `store: false`
/// (prevents upstream pooled-connection rejections of IDs minted on another connection).
pub const UNSENT_ID = [_][]const u8{ "message", "reasoning", "function_call" };

fn isUnsentIdType(t: ?[]const u8) bool {
    const s = t orelse return false;
    for (UNSENT_ID) |name| {
        if (std.mem.eql(u8, s, name)) return true;
    }
    return false;
}

fn hasEncryptedContent(it: Value) bool {
    if (it != .object) return false;
    const ec = it.object.get("encrypted_content") orelse return false;
    return switch (ec) {
        .string => |s| s.len > 0,
        else => false,
    };
}

/// Build a Responses user message item: `{"type":"message","role":"user","content":parts}`.
pub fn user(allocator: Allocator, parts: []const Value) Allocator.Error!Value {
    var content = json_util.Array.init(allocator);
    try content.ensureTotalCapacity(parts.len);
    for (parts) |part| {
        try content.append(try json_util.clone(allocator, part));
    }
    var obj: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &obj, "type", "message");
    try json_util.putString(allocator, &obj, "role", "user");
    try json_util.putValue(allocator, &obj, "content", .{ .array = content });
    return .{ .object = obj };
}

/// Build a Responses developer note item:
/// `{"type":"message","role":"developer","content":[{"type":"input_text","text":text}]}`.
pub fn note(allocator: Allocator, text: []const u8) Allocator.Error!Value {
    var part: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &part, "type", "input_text");
    try json_util.putString(allocator, &part, "text", text);

    var content = json_util.Array.init(allocator);
    try content.append(.{ .object = part });

    var obj: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &obj, "type", "message");
    try json_util.putString(allocator, &obj, "role", "developer");
    try json_util.putValue(allocator, &obj, "content", .{ .array = content });
    return .{ .object = obj };
}

/// Append a Responses developer note item to `items`.
pub fn addNote(allocator: Allocator, items: *std.ArrayList(Value), text: []const u8) Allocator.Error!void {
    try items.append(allocator, try note(allocator, text));
}

/// Build a Responses tool result item:
/// `{"type":"function_call_output","call_id":call_id,"output":output}`.
pub fn toolResult(allocator: Allocator, call_id: []const u8, output: []const u8) Allocator.Error!Value {
    var obj: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &obj, "type", "function_call_output");
    try json_util.putString(allocator, &obj, "call_id", call_id);
    try json_util.putString(allocator, &obj, "output", output);
    return .{ .object = obj };
}

/// Return `call_id`s of `function_call` items that do not have a matching `function_call_output`.
pub fn openCalls(allocator: Allocator, items: []const Value) Allocator.Error![][]u8 {
    var answered: std.StringHashMapUnmanaged(void) = .empty;
    defer answered.deinit(allocator);

    for (items) |it| {
        const t = json_util.getString(it, "type") orelse continue;
        if (std.mem.eql(u8, t, "function_call_output")) {
            if (json_util.getString(it, "call_id")) |cid| {
                try answered.put(allocator, cid, {});
            }
        }
    }

    var res: std.ArrayList([]u8) = .empty;
    errdefer {
        for (res.items) |s| allocator.free(s);
        res.deinit(allocator);
    }

    for (items) |it| {
        const t = json_util.getString(it, "type") orelse continue;
        if (std.mem.eql(u8, t, "function_call")) {
            if (json_util.getString(it, "call_id")) |cid| {
                if (!answered.contains(cid)) {
                    const dup = try allocator.dupe(u8, cid);
                    errdefer allocator.free(dup);
                    try res.append(allocator, dup);
                }
            }
        }
    }

    return res.toOwnedSlice(allocator);
}

/// Insert synthetic `function_call_output` items for unanswered calls immediately after the run
/// of `function_call`/`function_call_output` items each call belongs to. Matches `Responses.pair_calls`.
pub fn pairCalls(allocator: Allocator, items: *std.ArrayList(Value), text: []const u8) Allocator.Error!usize {
    var have: std.StringHashMapUnmanaged(void) = .empty;
    defer have.deinit(allocator);

    for (items.items) |it| {
        const t = json_util.getString(it, "type") orelse continue;
        if (std.mem.eql(u8, t, "function_call_output")) {
            if (json_util.getString(it, "call_id")) |cid| {
                try have.put(allocator, cid, {});
            }
        }
    }

    var has_missing = false;
    for (items.items) |it| {
        const t = json_util.getString(it, "type") orelse continue;
        if (std.mem.eql(u8, t, "function_call")) {
            if (json_util.getString(it, "call_id")) |cid| {
                if (!have.contains(cid)) {
                    has_missing = true;
                    break;
                }
            }
        }
    }
    if (!has_missing) return 0;

    var out: std.ArrayList(Value) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, items.items.len);

    var pending: std.ArrayList([]const u8) = .empty;
    defer pending.deinit(allocator);

    var added: usize = 0;

    for (items.items) |it| {
        const t = json_util.getString(it, "type");
        const is_call = t != null and std.mem.eql(u8, t.?, "function_call");
        const is_out = t != null and std.mem.eql(u8, t.?, "function_call_output");

        if (pending.items.len > 0 and !is_call and !is_out) {
            for (pending.items) |cid| {
                try out.append(allocator, try toolResult(allocator, cid, text));
                added += 1;
            }
            pending.clearRetainingCapacity();
        }

        try out.append(allocator, it);

        if (is_call) {
            if (json_util.getString(it, "call_id")) |cid| {
                if (!have.contains(cid)) {
                    try pending.append(allocator, cid);
                }
            }
        }
    }

    if (pending.items.len > 0) {
        for (pending.items) |cid| {
            try out.append(allocator, try toolResult(allocator, cid, text));
            added += 1;
        }
    }

    items.deinit(allocator);
    items.* = out;
    return added;
}

fn stripImagePartsInArray(allocator: Allocator, arr: *json_util.Array) Allocator.Error!usize {
    var removed: usize = 0;
    for (arr.items) |*part| {
        if (part.* != .object) continue;
        const t = json_util.getString(part.*, "type") orelse continue;
        if (transcript.isImagePartType(t)) {
            removed += 1;
            var rep: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &rep, "type", "input_text");
            try json_util.putString(allocator, &rep, "text", transcript.IMAGE_REMOVED);
            part.* = .{ .object = rep };
        }
    }
    return removed;
}

/// Replace every image content part (`input_image`, `image`, `image_url`) in `items` (including
/// inside `function_call_output.output` arrays) with `{"type":"input_text","text":IMAGE_REMOVED}`.
pub fn stripImages(allocator: Allocator, items: *std.ArrayList(Value)) Allocator.Error!usize {
    var removed: usize = 0;
    for (items.items) |*it| {
        if (it.* != .object) continue;
        if (it.object.getPtr("content")) |c_ptr| {
            if (c_ptr.* == .array) {
                removed += try stripImagePartsInArray(allocator, &c_ptr.array);
            }
        }
        if (std.mem.eql(u8, json_util.getString(it.*, "type") orelse "", "function_call_output")) {
            if (it.object.getPtr("output")) |o_ptr| {
                if (o_ptr.* == .array) {
                    removed += try stripImagePartsInArray(allocator, &o_ptr.array);
                }
            }
        }
    }
    return removed;
}

/// Stage-1 observation masking for a single Responses `function_call_output` item.
/// Replaces large string `output` (>= `min_chars` and not already evicted) in-place with an
/// evicted stub referencing the full persisted output path if available. Returns characters saved.
pub fn maskToolOutputItem(
    allocator: Allocator,
    item: *Value,
    min_chars: usize,
    lookup: mod.OutputPathLookup,
) Allocator.Error!usize {
    if (item.* != .object) return 0;
    const t = json_util.getString(item.*, "type") orelse return 0;
    if (!std.mem.eql(u8, t, "function_call_output")) return 0;
    const out_ptr = item.object.getPtr("output") orelse return 0;
    if (out_ptr.* != .string) return 0;
    const orig = out_ptr.string;
    if (orig.len < min_chars or std.mem.startsWith(u8, orig, mod.EVICTED_PREFIX)) return 0;

    const call_id = json_util.getString(item.*, "call_id") orelse "";
    const output_path = if (call_id.len > 0) lookup.lookup(call_id) else null;
    const evicted = try mod.formatEvictedOutput(allocator, orig.len, output_path);
    if (evicted.len >= orig.len) {
        allocator.free(evicted);
        return 0;
    }
    out_ptr.* = .{ .string = evicted };
    return orig.len - evicted.len;
}

/// Remove every `reasoning` item from `items` in place. Returns count removed.
pub fn stripReasoning(items: *std.ArrayList(Value)) usize {
    var write_idx: usize = 0;
    var removed: usize = 0;
    for (items.items) |it| {
        const t = json_util.getString(it, "type");
        if (t != null and std.mem.eql(u8, t.?, "reasoning")) {
            removed += 1;
            continue;
        }
        items.items[write_idx] = it;
        write_idx += 1;
    }
    items.shrinkRetainingCapacity(write_idx);
    return removed;
}

/// Return cloned items that are valid to send with `store: false`: drops `reasoning` items
/// without a non-empty string `encrypted_content`.
pub fn sendable(allocator: Allocator, items: []const Value) Allocator.Error!json_util.Array {
    var out = json_util.Array.init(allocator);
    errdefer out.deinit();
    try out.ensureTotalCapacity(items.len);
    for (items) |it| {
        if (isUnsendableReasoning(it)) continue;
        try out.append(try json_util.clone(allocator, it));
    }
    return out;
}

fn isUnsendableReasoning(it: Value) bool {
    if (it != .object) return false;
    const t = json_util.getString(it, "type") orelse return false;
    return std.mem.eql(u8, t, "reasoning") and !hasEncryptedContent(it);
}

fn extractAuthorityHost(url: []const u8) []const u8 {
    if (std.mem.indexOf(u8, url, "://") != null) {
        return errors.urlHost(url);
    }
    if (std.mem.startsWith(u8, url, "//")) {
        return errors.urlHost(url[2..]);
    }
    return "";
}

/// Matches `^gpt-(?:[6-9]|\d{2,})(?:[.\-]|$)` case-insensitively on the model slug.
fn isGpt6OrHigher(slug: []const u8) bool {
    if (slug.len < 5) return false;
    if (!std.ascii.eqlIgnoreCase(slug[0..4], "gpt-")) return false;
    var i: usize = 4;
    while (i < slug.len and std.ascii.isDigit(slug[i])) : (i += 1) {}
    const digits = slug[4..i];
    if (digits.len == 0) return false;
    if (digits.len == 1 and (digits[0] < '6' or digits[0] > '9')) return false;
    return i == slug.len or slug[i] == '.' or slug[i] == '-';
}

/// Whether this call should use WebSocket mid-turn steering (`response.steer`):
/// - `off`, non-steerable interface, or `ws_off` -> false
/// - `on` -> true
/// - `auto` -> GPT-6+ at `api.openai.com`
pub fn steerable(ctx: mod.RequestContext, interface_steerable: bool, ws_off: bool) bool {
    if (ctx.mid_turn_steering == .off or !interface_steerable or ws_off) return false;
    if (ctx.mid_turn_steering == .on) return true;
    const host = extractAuthorityHost(ctx.api_base);
    if (!std.ascii.eqlIgnoreCase(host, "api.openai.com")) return false;
    const slug = if (std.mem.lastIndexOfScalar(u8, ctx.model, '/')) |idx|
        ctx.model[idx + 1 ..]
    else
        ctx.model;
    return isGpt6OrHigher(slug);
}

fn partsNeedImageMaterialization(parts: []const Value) bool {
    for (parts) |p| {
        if (common.isPathImagePart(p, .responses)) return true;
    }
    return false;
}

fn itemNeedsImageMaterialization(it: Value) bool {
    if (it != .object) return false;
    if (json_util.getArray(it, "content")) |parts| {
        if (partsNeedImageMaterialization(parts)) return true;
    }
    if (std.mem.eql(u8, json_util.getString(it, "type") orelse "", "function_call_output")) {
        if (json_util.getArray(it, "output")) |parts| {
            if (partsNeedImageMaterialization(parts)) return true;
        }
    }
    return false;
}

fn materializeImagePart(
    allocator: Allocator,
    part: Value,
    ctx: mod.RequestContext,
    all_blobs_immutable: *bool,
) Allocator.Error!Value {
    switch (common.loadLocalImageFromPart(allocator, part, ctx.image_loader_ctx, ctx.image_loader_fn, all_blobs_immutable)) {
        .ok => |img| {
            const data_url = try common.formatDataUrl(allocator, img.media_type, img.base64_data);
            var out: json_util.ObjectMap = .empty;
            try json_util.putString(allocator, &out, "type", "input_image");
            try out.put(allocator, try allocator.dupe(u8, "image_url"), .{ .string = data_url });
            const detail = json_util.getString(part, "detail") orelse "auto";
            try json_util.putString(allocator, &out, "detail", detail);
            return .{ .object = out };
        },
        .unavailable => |reason| return common.unavailableImagePart(allocator, "input_text", reason, null),
    }
}

fn materializeParts(
    allocator: Allocator,
    parts: []const Value,
    ctx: mod.RequestContext,
    all_blobs_immutable: *bool,
) Allocator.Error!json_util.Array {
    var out = json_util.Array.init(allocator);
    try out.ensureTotalCapacity(parts.len);
    for (parts) |p| {
        if (common.isPathImagePart(p, .responses)) {
            try out.append(try materializeImagePart(allocator, p, ctx, all_blobs_immutable));
        } else {
            try out.append(try json_util.clone(allocator, p));
        }
    }
    return out;
}

fn materializeItemForWire(
    allocator: Allocator,
    it: Value,
    strip_id: bool,
    ctx: mod.RequestContext,
    all_blobs_immutable: *bool,
) Allocator.Error!Value {
    if (it != .object) return json_util.clone(allocator, it);
    var out: json_util.ObjectMap = .empty;
    try out.ensureTotalCapacity(allocator, it.object.count());
    const is_fco = std.mem.eql(u8, json_util.getString(it, "type") orelse "", "function_call_output");
    var map_it = it.object.iterator();
    while (map_it.next()) |entry| {
        const k = entry.key_ptr.*;
        if (strip_id and std.mem.eql(u8, k, "id")) continue;
        const v = entry.value_ptr.*;
        if ((std.mem.eql(u8, k, "content") or (is_fco and std.mem.eql(u8, k, "output"))) and v == .array) {
            const mat_arr = try materializeParts(allocator, v.array.items, ctx, all_blobs_immutable);
            try out.put(allocator, try allocator.dupe(u8, k), .{ .array = mat_arr });
        } else {
            try out.put(allocator, try allocator.dupe(u8, k), try json_util.clone(allocator, v));
        }
    }
    return .{ .object = out };
}

const PreparedMessages = struct {
    wire_message_count: usize,
    wire_slices: []const []const u8 = &.{},
    wire_hashes: []const [64]u8 = &.{},
    input_val: Value,
};

fn prepareWireMessagesFast(gpa: Allocator, aa: Allocator, ctx: mod.RequestContext) Allocator.Error!PreparedMessages {
    const wc = ctx.wire_cache.?;
    try wc.prepare(.responses, ctx.items.len);
    const slices_buf = try aa.alloc([]const u8, ctx.items.len);
    const hashes_buf = try aa.alloc([64]u8, ctx.items.len);
    var wire_count: usize = 0;

    for (ctx.items, 0..) |it, i| {
        if (wc.entries.items[i]) |cached| {
            if (cached.bytes.len > 0) {
                slices_buf[wire_count] = cached.bytes;
                hashes_buf[wire_count] = cached.sha256;
                wire_count += 1;
            }
            continue;
        }

        if (isUnsendableReasoning(it)) {
            _ = wc.putSkipped(i);
            continue;
        }

        const should_strip_id = it == .object and isUnsentIdType(json_util.getString(it, "type")) and it.object.contains("id");
        if (itemNeedsImageMaterialization(it)) {
            var item_tmp = std.heap.ArenaAllocator.init(gpa);
            defer item_tmp.deinit();
            var all_blobs_immutable = true;
            const mat_val = try materializeItemForWire(item_tmp.allocator(), it, should_strip_id, ctx, &all_blobs_immutable);
            if (all_blobs_immutable) {
                const raw_bytes = try json_util.stringify(wc.gpa, mat_val);
                const entry = wc.put(i, raw_bytes);
                slices_buf[wire_count] = entry.bytes;
                hashes_buf[wire_count] = entry.sha256;
                wire_count += 1;
            } else {
                const raw_bytes = try json_util.stringify(aa, mat_val);
                slices_buf[wire_count] = raw_bytes;
                hashes_buf[wire_count] = json_util.sha256Hex(raw_bytes);
                wire_count += 1;
            }
        } else {
            const raw_bytes = if (should_strip_id)
                try json_util.stringifyObjectExcludingKey(wc.gpa, it.object, "id")
            else
                try json_util.stringify(wc.gpa, it);
            const entry = wc.put(i, raw_bytes);
            if (entry.bytes.len > 0) {
                slices_buf[wire_count] = entry.bytes;
                hashes_buf[wire_count] = entry.sha256;
                wire_count += 1;
            }
        }
    }

    const wire_slices = slices_buf[0..wire_count];
    const wire_hashes = hashes_buf[0..wire_count];
    std.debug.assert(wire_slices.len == wire_hashes.len);
    std.debug.assert(wire_slices.len == wire_count);
    return .{
        .wire_message_count = wire_count,
        .wire_slices = wire_slices,
        .wire_hashes = wire_hashes,
        .input_val = .{ .string = "<items>" },
    };
}

fn prepareWireMessagesDom(aa: Allocator, ctx: mod.RequestContext) Allocator.Error!PreparedMessages {
    // Filter unsendable reasoning, strip `id` on message/reasoning/function_call (store=false),
    // and materialize any local path-based image parts.
    var wire_items = json_util.Array.init(aa);
    try wire_items.ensureTotalCapacity(ctx.items.len);
    for (ctx.items) |it| {
        if (isUnsendableReasoning(it)) continue;
        const should_strip_id = it == .object and isUnsentIdType(json_util.getString(it, "type")) and it.object.contains("id");
        if (itemNeedsImageMaterialization(it)) {
            var all_blobs_immutable = true;
            try wire_items.append(try materializeItemForWire(aa, it, should_strip_id, ctx, &all_blobs_immutable));
        } else if (should_strip_id) {
            var filtered: json_util.ObjectMap = .empty;
            try filtered.ensureTotalCapacity(aa, it.object.count() - 1);
            var map_it = it.object.iterator();
            while (map_it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, "id")) continue;
                try filtered.put(
                    aa,
                    try aa.dupe(u8, entry.key_ptr.*),
                    try json_util.clone(aa, entry.value_ptr.*),
                );
            }
            try wire_items.append(.{ .object = filtered });
        } else {
            try wire_items.append(try json_util.clone(aa, it));
        }
    }
    return .{
        .wire_message_count = wire_items.items.len,
        .input_val = .{ .array = wire_items },
    };
}

fn buildRequestBodyParams(
    aa: Allocator,
    ctx: mod.RequestContext,
    want_stream: bool,
    use_cached_tools: bool,
    input_val: Value,
) !json_util.ObjectMap {
    const dep = try meter.deployment(aa, ctx.model, ctx.accounts);
    const effort = common.nonEmpty(ctx.reasoning_effort) orelse "medium";

    var reasoning_obj: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &reasoning_obj, "effort", effort);
    if (common.nonEmpty(ctx.reasoning_summary)) |summary| {
        try json_util.putString(aa, &reasoning_obj, "summary", summary);
    }

    var include_arr = json_util.Array.init(aa);
    try include_arr.append(.{ .string = try aa.dupe(u8, "reasoning.encrypted_content") });

    var body_obj: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &body_obj, "model", dep);
    try json_util.putString(aa, &body_obj, "instructions", ctx.system_prompt);
    try json_util.putValue(aa, &body_obj, "input", input_val);
    if (use_cached_tools) {
        try json_util.putString(aa, &body_obj, "tools", "<tools>");
    } else {
        try json_util.putValue(aa, &body_obj, "tools", try json_util.clone(aa, ctx.tools_spec));
    }
    try json_util.putBool(aa, &body_obj, "parallel_tool_calls", ctx.parallel_tool_calls);
    try json_util.putValue(aa, &body_obj, "reasoning", .{ .object = reasoning_obj });
    try json_util.putBool(aa, &body_obj, "store", false);
    try json_util.putValue(aa, &body_obj, "include", .{ .array = include_arr });
    try json_util.putBool(aa, &body_obj, "stream", want_stream);

    const effective_tier: ?[]const u8 = if (ctx.service_tier) |st|
        (if (std.ascii.eqlIgnoreCase(st, "fast")) "priority" else st)
    else if (common.nonEmpty(ctx.speed)) |sp|
        (if (std.ascii.eqlIgnoreCase(sp, "fast"))
            "priority"
        else if (std.ascii.eqlIgnoreCase(sp, "standard"))
            "default"
        else
            sp)
    else
        null;
    if (effective_tier) |st| {
        try json_util.putString(aa, &body_obj, "service_tier", st);
    }
    if (ctx.prompt_cache_key) {
        try json_util.putString(aa, &body_obj, "prompt_cache_key", ctx.session_id);
    }
    if (ctx.max_output_tokens) |mot| {
        if (mot > 0 and !ctx.is_chatgpt_plan) {
            try json_util.putInt(aa, &body_obj, "max_output_tokens", @intCast(@min(mot, @as(u64, std.math.maxInt(i64)))));
        }
    }

    try common.applyRequestExtra(aa, &body_obj, ctx.request_extra);
    return body_obj;
}

/// Builds an OpenAI Responses API HTTP request (URL, headers, wire JSON body, and trace metadata).
pub fn buildRequest(gpa: Allocator, ctx: mod.RequestContext) !mod.BuiltRequest {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const aa = arena.allocator();

    const want_stream = ctx.stream or ctx.is_chatgpt_plan;
    const use_fast = ctx.wire_cache != null and !common.extraOverridesKey(ctx.request_extra, "input");
    const prep = if (use_fast)
        try prepareWireMessagesFast(gpa, aa, ctx)
    else
        try prepareWireMessagesDom(aa, ctx);

    const extra_overrides_tools = common.extraOverridesKey(ctx.request_extra, "tools");
    const use_cached_tools = use_fast and !extra_overrides_tools and ctx.cached_tools_json != null;
    const body_obj = try buildRequestBodyParams(aa, ctx, want_stream, use_cached_tools, prep.input_val);

    const body_val: Value = .{ .object = body_obj };
    const effective_stream = json_util.getBool(body_val, "stream") orelse want_stream;
    const tools_json: ?[]const u8 = if (use_cached_tools)
        try aa.dupe(u8, ctx.cached_tools_json.?)
    else if (body_obj.get("tools")) |tv|
        try json_util.stringify(aa, tv)
    else
        null;
    const wire_sys_prompt = json_util.getString(body_val, "instructions") orelse try aa.dupe(u8, ctx.system_prompt);
    const trace_body: Value = if (use_fast) .null else body_val;
    const trace_frame: Value = if (use_fast) body_val else .null;
    const body_json = if (use_fast)
        try json_util.stringifyObjectWithRawArrayAndField(
            aa,
            body_obj,
            "input",
            prep.wire_slices,
            if (tools_json != null) "tools" else null,
            tools_json,
        )
    else
        try json_util.stringify(aa, trace_body);

    var uuid36: [36]u8 = undefined;
    var extra_hdr_buf: [1]common.HeaderKV = undefined;
    const provider_headers: []const common.HeaderKV = if (ctx.prompt_cache_key) blk: {
        uuid36 = json_util.formatUuid36(ctx.session_id);
        extra_hdr_buf[0] = .{ .name = "session_id", .value = &uuid36 };
        break :blk extra_hdr_buf[0..1];
    } else &.{};
    const headers_slice = try common.buildBaseHeaders(aa, ctx, .bearer, provider_headers);

    const base = std.mem.trimEnd(u8, ctx.api_base, "/");
    const url = try std.fmt.allocPrint(aa, "{s}/responses", .{base});

    std.debug.assert(body_json.len > 0);
    if (use_fast) {
        std.debug.assert(prep.wire_slices.len == prep.wire_hashes.len);
        std.debug.assert(prep.wire_slices.len == prep.wire_message_count);
    }

    return .{
        .arena = arena,
        .url = url,
        .headers = headers_slice,
        .body_json = body_json,
        .trace_body = trace_body,
        .trace_frame = trace_frame,
        .wire_items_json = prep.wire_slices,
        .wire_item_hashes = prep.wire_hashes,
        .tools_json = tools_json,
        .system_prompt = wire_sys_prompt,
        .trace_key = "input",
        .cache_points = &.{},
        .wire_message_count = prep.wire_message_count,
        .stream = effective_stream,
    };
}

fn appendOutputText(allocator: Allocator, out: *std.ArrayList(u8), content: ?Value) Allocator.Error!void {
    const c = content orelse return;
    switch (c) {
        .string => |s| try out.appendSlice(allocator, s),
        .array => |arr| {
            for (arr.items) |part| {
                if (part != .object) continue;
                const pt = json_util.getString(part, "type") orelse continue;
                if (std.mem.eql(u8, pt, "text") or std.mem.eql(u8, pt, "output_text")) {
                    if (json_util.getString(part, "text")) |txt| {
                        try out.appendSlice(allocator, txt);
                    }
                }
            }
        },
        else => {},
    }
}

fn copySelectedKeys(allocator: Allocator, src: json_util.ObjectMap, keys: []const []const u8) Allocator.Error!Value {
    var obj: json_util.ObjectMap = .empty;
    for (keys) |k| {
        if (src.get(k)) |v| {
            try obj.put(allocator, try allocator.dupe(u8, k), try json_util.clone(allocator, v));
        }
    }
    return .{ .object = obj };
}

/// Digests a normalized `ModelResponse` into transcript items to append, tool calls, and reply text.
pub fn digest(gpa: Allocator, resp: *const mod.ModelResponse, keep_reasoning: bool) Allocator.Error!mod.DigestResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var kept: std.ArrayList(Value) = .empty;
    var calls: std.ArrayList(mod.ToolCall) = .empty;
    var reply_buf: std.ArrayList(u8) = .empty;

    const reasoning_keys = [_][]const u8{ "type", "id", "summary", "encrypted_content", "content" };
    const call_keys = [_][]const u8{ "type", "id", "call_id", "name", "arguments" };

    if (resp.output == .array) {
        for (resp.output.array.items) |it| {
            if (it != .object) {
                try kept.append(aa, try json_util.clone(aa, it));
                continue;
            }
            const t = json_util.getString(it, "type");
            if (t != null and std.mem.eql(u8, t.?, "reasoning")) {
                if (keep_reasoning and hasEncryptedContent(it)) {
                    try kept.append(aa, try copySelectedKeys(aa, it.object, &reasoning_keys));
                }
            } else if (t != null and std.mem.eql(u8, t.?, "message")) {
                const role = json_util.getString(it, "role");
                if (role != null and std.mem.eql(u8, role.?, "user")) {
                    // Steered in mid-turn: keep the person's message as-is.
                    try kept.append(aa, try json_util.clone(aa, it));
                } else {
                    var msg: json_util.ObjectMap = .empty;
                    try json_util.putString(aa, &msg, "type", "message");
                    if (it.object.get("role")) |rv| {
                        try json_util.putValue(aa, &msg, "role", try json_util.clone(aa, rv));
                    } else {
                        try json_util.putString(aa, &msg, "role", "assistant");
                    }
                    if (it.object.get("id")) |idv| {
                        try json_util.putValue(aa, &msg, "id", try json_util.clone(aa, idv));
                    } else {
                        try json_util.putValue(aa, &msg, "id", .null);
                    }
                    if (it.object.get("content")) |cv| {
                        try json_util.putValue(aa, &msg, "content", try json_util.clone(aa, cv));
                    } else {
                        try json_util.putValue(aa, &msg, "content", .{ .array = json_util.Array.init(aa) });
                    }
                    try kept.append(aa, .{ .object = msg });
                    try appendOutputText(aa, &reply_buf, it.object.get("content"));
                }
            } else if (t != null and std.mem.eql(u8, t.?, "function_call")) {
                try kept.append(aa, try copySelectedKeys(aa, it.object, &call_keys));
                const raw_args = common.nonEmpty(json_util.getString(it, "arguments")) orelse "{}";
                try calls.append(aa, .{
                    .call_id = try aa.dupe(u8, json_util.getString(it, "call_id") orelse ""),
                    .name = try aa.dupe(u8, json_util.getString(it, "name") orelse ""),
                    .arguments = try aa.dupe(u8, raw_args),
                    .invalid = null,
                });
            } else {
                try kept.append(aa, try json_util.clone(aa, it));
            }
        }
    }

    const new_items_slice = try kept.toOwnedSlice(aa);
    const calls_slice = try calls.toOwnedSlice(aa);
    const reply_slice = try reply_buf.toOwnedSlice(aa);
    return .{
        .arena = arena,
        .new_items = new_items_slice,
        .calls = calls_slice,
        .reply_text = reply_slice,
    };
}

/// Parse Responses-shaped `usage` JSON into `meter.Usage`.
pub fn parseUsage(u_val: ?Value) meter.Usage {
    const u = u_val orelse return .{};
    if (u != .object) return .{};

    var usage = meter.Usage{
        .input_tokens = common.getU64(u, "input_tokens"),
        .output_tokens = common.getU64(u, "output_tokens"),
    };

    if (u.object.get("input_tokens_details")) |itd| {
        if (itd == .object) {
            usage.cached_tokens = common.getOptU64(itd, "cached_tokens");
            usage.cache_write_tokens = common.getU64(itd, "cache_write_tokens");
        }
    }
    if (u.object.get("output_tokens_details")) |otd| {
        if (otd == .object) {
            usage.reasoning_tokens = common.getU64(otd, "reasoning_tokens");
        }
    }
    if (json_util.getFloat(u, "cost_usd")) |cost| {
        if (std.math.isFinite(cost) and cost >= 0.0) {
            usage.reported_cost_usd = cost;
        }
    }
    return usage;
}

/// Sum two `meter.Usage` structs (used to accumulate WebSocket chain totals).
pub fn addUsage(a: meter.Usage, b: meter.Usage) meter.Usage {
    const cost: ?f64 = if (a.reported_cost_usd != null and b.reported_cost_usd != null) blk: {
        const s = a.reported_cost_usd.? + b.reported_cost_usd.?;
        break :blk if (std.math.isFinite(s) and s >= 0.0) s else null;
    } else a.reported_cost_usd orelse b.reported_cost_usd;

    const cached: ?u64 = if (a.cached_tokens == null and b.cached_tokens == null)
        null
    else
        (a.cached_tokens orelse 0) +| (b.cached_tokens orelse 0);

    return .{
        .input_tokens = a.input_tokens +| b.input_tokens,
        .cached_tokens = cached,
        .cache_write_tokens = a.cache_write_tokens +| b.cache_write_tokens,
        .output_tokens = a.output_tokens +| b.output_tokens,
        .reasoning_tokens = a.reasoning_tokens +| b.reasoning_tokens,
        .reported_cost_usd = cost,
    };
}

fn buildModelResponseFromObject(
    gpa: Allocator,
    resp_obj: Value,
    default_status: mod.ResponseStatus,
    override_output: ?[]const Value,
    steered_texts: []const []const u8,
) Allocator.Error!mod.ModelResponse {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var out_arr = json_util.Array.init(aa);
    if (override_output) |ovr| {
        try out_arr.ensureTotalCapacity(ovr.len);
        for (ovr) |it| {
            try out_arr.append(try json_util.clone(aa, it));
        }
    } else if (resp_obj == .object) {
        if (resp_obj.object.get("output")) |ov| {
            if (ov == .array) {
                try out_arr.ensureTotalCapacity(ov.array.items.len);
                for (ov.array.items) |it| {
                    try out_arr.append(try json_util.clone(aa, it));
                }
            }
        }
    }

    const status: mod.ResponseStatus = blk: {
        if (json_util.getString(resp_obj, "status")) |st| {
            if (std.mem.eql(u8, st, "incomplete")) break :blk .incomplete;
            if (std.mem.eql(u8, st, "completed")) break :blk .completed;
        }
        break :blk default_status;
    };

    const model_s: ?[]const u8 = if (json_util.getString(resp_obj, "model")) |m| try aa.dupe(u8, m) else null;
    const stop_reason: ?[]const u8 = if (json_util.getString(resp_obj, "stop_reason")) |sr| try aa.dupe(u8, sr) else null;

    const incomplete_details: ?Value = if (resp_obj == .object) blk: {
        const v = resp_obj.object.get("incomplete_details") orelse break :blk null;
        break :blk if (v != .null) try json_util.clone(aa, v) else null;
    } else null;

    const refusal: ?Value = if (resp_obj == .object) blk: {
        const v = resp_obj.object.get("refusal") orelse break :blk null;
        break :blk if (v != .null) try json_util.clone(aa, v) else null;
    } else null;

    const input_transformations: ?Value = if (resp_obj == .object) blk: {
        const v = resp_obj.object.get("input_transformations") orelse break :blk null;
        break :blk if (v != .null) try json_util.clone(aa, v) else null;
    } else null;

    var steered_slice: []const []const u8 = &.{};
    if (steered_texts.len > 0) {
        const buf = try aa.alloc([]const u8, steered_texts.len);
        for (steered_texts, 0..) |s, idx| {
            buf[idx] = try aa.dupe(u8, s);
        }
        steered_slice = buf;
    }

    const usage = if (resp_obj == .object) parseUsage(resp_obj.object.get("usage")) else meter.Usage{};

    return .{
        .arena = arena,
        .output = .{ .array = out_arr },
        .usage = usage,
        .model = model_s,
        .status = status,
        .stop_reason = stop_reason,
        .incomplete_details = incomplete_details,
        .refusal = refusal,
        .input_transformations = input_transformations,
        .steered = steered_slice,
    };
}

fn buildWrappedErrorFailure(gpa: Allocator, code: ?[]const u8, err_val: Value) Allocator.Error!mod.StreamFailureInfo {
    var tmp_arena = std.heap.ArenaAllocator.init(gpa);
    defer tmp_arena.deinit();
    const ta = tmp_arena.allocator();

    var wrapper: json_util.ObjectMap = .empty;
    if (err_val == .object) {
        try wrapper.put(ta, "error", err_val);
    } else {
        var msg_obj: json_util.ObjectMap = .empty;
        const msg_str = switch (err_val) {
            .string => |s| s,
            else => try json_util.stringify(ta, err_val),
        };
        try msg_obj.put(ta, "message", .{ .string = msg_str });
        try wrapper.put(ta, "error", .{ .object = msg_obj });
    }

    const body = try json_util.stringify(gpa, Value{ .object = wrapper });
    errdefer gpa.free(body);

    const code_dup: ?[]u8 = if (common.nonEmpty(code)) |c| try gpa.dupe(u8, c) else null;
    errdefer if (code_dup) |c| gpa.free(c);

    const retry_after = mod.extractRetryAfterMs(gpa, body);
    return .{
        .code = code_dup,
        .body = body,
        .retry_after_s = retry_after,
    };
}

fn buildRawErrorFailure(gpa: Allocator, code: ?[]const u8, raw_body: []const u8) Allocator.Error!mod.StreamFailureInfo {
    const body = try gpa.dupe(u8, raw_body);
    errdefer gpa.free(body);

    const code_dup: ?[]u8 = if (common.nonEmpty(code)) |c| try gpa.dupe(u8, c) else null;
    errdefer if (code_dup) |c| gpa.free(c);

    const retry_after = mod.extractRetryAfterMs(gpa, body);
    return .{
        .code = code_dup,
        .body = body,
        .retry_after_s = retry_after,
    };
}

fn extractResponseFailedInfo(gpa: Allocator, d: Value) Allocator.Error!mod.StreamFailureInfo {
    var err_val: Value = .{ .object = .empty };
    var code: ?[]const u8 = null;
    if (d == .object) {
        if (d.object.get("response")) |resp_v| {
            if (resp_v == .object) {
                if (resp_v.object.get("error")) |e| {
                    if (e == .object) {
                        err_val = e;
                        code = common.nonEmpty(json_util.getString(e, "code"));
                    } else if (common.isTruthy(e)) {
                        err_val = e;
                    }
                }
            }
        }
    }
    return buildWrappedErrorFailure(gpa, code, err_val);
}

fn extractErrorEventInfo(gpa: Allocator, d: Value, raw_json: []const u8) Allocator.Error!mod.StreamFailureInfo {
    var code: ?[]const u8 = common.nonEmpty(json_util.getString(d, "code"));
    if (code == null and d == .object) {
        if (d.object.get("error")) |e| {
            if (e == .object) {
                code = common.nonEmpty(json_util.getString(e, "code"));
            }
        }
    }
    return buildRawErrorFailure(gpa, code, raw_json);
}

/// Validates and parses a non-streamed HTTP 200 JSON Responses reply:
/// - invalid JSON -> `error.InvalidJson`
/// - non-object -> `error.StreamInterrupted`
/// - truthy `"error"` -> populates `failure_out` and returns `error.StreamFailure`
/// - requires `"status"` in `{"completed", "incomplete"}` and `"output"` (if present) to be a JSON array -> else `error.StreamInterrupted`
pub fn parseNonStreamJson(
    gpa: Allocator,
    raw: []const u8,
    failure_out: *?mod.StreamFailureInfo,
) mod.StreamError!mod.ModelResponse {
    failure_out.* = null;

    var parsed = json_util.parse(gpa, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return error.StreamInterrupted;
    }

    if (parsed.value.object.get("error")) |err_val| {
        if (common.isTruthy(err_val)) {
            const code: ?[]const u8 = if (err_val == .object)
                common.nonEmpty(json_util.getString(err_val, "code")) orelse common.nonEmpty(json_util.getString(err_val, "type"))
            else
                null;
            failure_out.* = try buildWrappedErrorFailure(gpa, code, err_val);
            return error.StreamFailure;
        }
    }

    const status_str = json_util.getString(parsed.value, "status") orelse return error.StreamInterrupted;
    const status: mod.ResponseStatus = if (std.mem.eql(u8, status_str, "completed"))
        .completed
    else if (std.mem.eql(u8, status_str, "incomplete"))
        .incomplete
    else
        return error.StreamInterrupted;

    if (parsed.value.object.get("output")) |out_val| {
        if (out_val != .array) return error.StreamInterrupted;
    }

    return try buildModelResponseFromObject(gpa, parsed.value, status, null, &.{});
}

const IndexedItem = struct {
    output_index: i64,
    seq: usize,
    item: Value,

    fn lessThan(_: void, a: IndexedItem, b: IndexedItem) bool {
        if (a.output_index != b.output_index) return a.output_index < b.output_index;
        return a.seq < b.seq;
    }
};

const FastDelta = struct {
    kind: []const u8,
    delta: ?[]const u8,
    item_id: ?[]const u8 = null,
    output_index: ?i64 = null,
    call_id: ?[]const u8 = null,
};

fn isHotDeltaType(t: []const u8) bool {
    return std.mem.eql(u8, t, "response.output_text.delta") or
        std.mem.eql(u8, t, "response.reasoning_summary_text.delta") or
        std.mem.eql(u8, t, "response.function_call_arguments.delta");
}

/// Zero-allocation `std.json.Scanner` fast-path for high-frequency Responses streaming deltas.
/// Returns `null` on any lifecycle/error/complex/oversized/malformed frame so the caller falls
/// back cleanly to full `json_util.parse`.
fn tryScanFastDelta(raw: []const u8, sse_event: ?[]const u8, delta_buf: []u8) ?FastDelta {
    var fba_buf: [json_util.SCANNER_STACK_BYTES]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    var scanner = std.json.Scanner.initCompleteInput(fba.allocator(), raw);

    const first = scanner.next() catch return null;
    if (first != .object_begin) return null;

    var kind_opt: ?[]const u8 = null;
    var delta_opt: ?[]const u8 = null;
    var item_id_opt: ?[]const u8 = null;
    var out_idx_opt: ?i64 = null;
    var call_id_opt: ?[]const u8 = null;

    var closed = false;
    for (0..common.MAX_FAST_SCAN_FIELDS + 1) |field_idx| {
        const peek = scanner.peekNextTokenType() catch return null;
        if (peek == .object_end) {
            _ = scanner.next() catch return null;
            closed = true;
            break;
        }
        if (field_idx >= common.MAX_FAST_SCAN_FIELDS) return null;
        const key = json_util.scanSimpleKey(&scanner) orelse return null;
        if (std.mem.eql(u8, key, "type")) {
            const vpeek = scanner.peekNextTokenType() catch return null;
            if (vpeek == .string) {
                const t = json_util.scanSimpleKey(&scanner) orelse return null;
                if (t.len > 0 and !isHotDeltaType(t)) return null;
                kind_opt = t;
            } else if (vpeek == .null) {
                _ = scanner.next() catch return null;
                kind_opt = null;
            } else {
                return null;
            }
        } else if (std.mem.eql(u8, key, "delta")) {
            const vpeek = scanner.peekNextTokenType() catch return null;
            if (vpeek == .string) {
                delta_opt = json_util.scanStringInto(&scanner, delta_buf) orelse return null;
            } else if (vpeek == .null) {
                _ = scanner.next() catch return null;
                delta_opt = null;
            } else {
                return null;
            }
        } else if (std.mem.eql(u8, key, "item_id")) {
            const vpeek = scanner.peekNextTokenType() catch return null;
            if (vpeek == .string) {
                item_id_opt = json_util.scanSimpleKey(&scanner) orelse return null;
            } else {
                scanner.skipValue() catch return null;
            }
        } else if (std.mem.eql(u8, key, "output_index")) {
            const vpeek = scanner.peekNextTokenType() catch return null;
            if (vpeek == .number) {
                out_idx_opt = json_util.scanInt(&scanner) orelse return null;
            } else {
                scanner.skipValue() catch return null;
            }
        } else if (std.mem.eql(u8, key, "call_id")) {
            const vpeek = scanner.peekNextTokenType() catch return null;
            if (vpeek == .string) {
                call_id_opt = json_util.scanSimpleKey(&scanner) orelse return null;
            } else {
                scanner.skipValue() catch return null;
            }
        } else {
            scanner.skipValue() catch return null;
        }
    }
    if (!closed) return null;

    const end_tok = scanner.next() catch return null;
    if (end_tok != .end_of_document) return null;

    const kind = common.nonEmpty(kind_opt) orelse common.nonEmpty(sse_event) orelse return null;
    if (!isHotDeltaType(kind)) return null;
    return .{
        .kind = kind,
        .delta = delta_opt,
        .item_id = item_id_opt,
        .output_index = out_idx_opt,
        .call_id = call_id_opt,
    };
}

/// Incremental Sans-IO Server-Sent Events (SSE) assembler for OpenAI Responses streams.
pub const StreamAssembler = struct {
    gpa: Allocator,
    parser: sse.Parser,
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(IndexedItem) = .empty,
    completed_response: ?Value = null,
    completed_status: mod.ResponseStatus = .completed,
    done: bool = false,
    failed: bool = false,
    failure_info: ?mod.StreamFailureInfo = null,

    pub fn init(gpa: Allocator) StreamAssembler {
        return .{
            .gpa = gpa,
            .parser = sse.Parser.init(gpa),
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *StreamAssembler) void {
        if (self.failure_info) |*fi| {
            fi.deinit(self.gpa);
            self.failure_info = null;
        }
        self.items.deinit(self.gpa);
        self.parser.deinit();
        self.arena.deinit();
    }

    pub fn isDone(self: *const StreamAssembler) bool {
        return self.done or self.failed or self.completed_response != null;
    }

    fn setFailure(self: *StreamAssembler, info: mod.StreamFailureInfo) void {
        if (self.failure_info) |*old| old.deinit(self.gpa);
        self.failure_info = info;
        self.failed = true;
        self.done = true;
    }

    const FeedCtx = struct {
        self: *StreamAssembler,
        cb: ?mod.StreamCallback,
    };

    fn onSseEvent(ctx: *FeedCtx, ev: sse.Event) anyerror!void {
        const self = ctx.self;
        if (self.failed) return error.StreamFailure;
        if (self.done) return;

        if (std.mem.eql(u8, std.mem.trim(u8, ev.data, " \t\r\n"), "[DONE]")) {
            self.done = true;
            return;
        }

        // Zero-alloc fast path for high-frequency token delta events.
        var delta_buf: [1024]u8 = undefined;
        if (tryScanFastDelta(ev.data, ev.event, &delta_buf)) |fast| {
            if (ctx.cb) |cb| {
                try cb.emit(.{
                    .kind = fast.kind,
                    .delta = fast.delta,
                    .raw_json = ev.data,
                });
            }
            return;
        }

        var parsed = json_util.parse(self.gpa, ev.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        defer parsed.deinit();

        if (parsed.value != .object) return;
        const d = parsed.value;

        const kind = common.nonEmpty(json_util.getString(d, "type")) orelse common.nonEmpty(ev.event) orelse "";
        if (ctx.cb) |cb| {
            try cb.emit(.{
                .kind = kind,
                .delta = json_util.getString(d, "delta"),
                .raw_json = ev.data,
            });
        }

        if (std.mem.eql(u8, kind, "response.output_item.done")) {
            if (d.object.get("item")) |item_val| {
                if (item_val == .object) {
                    const out_idx = json_util.getInt(d, "output_index") orelse @as(i64, @intCast(self.items.items.len));
                    const cloned = try json_util.clone(self.arena.allocator(), item_val);
                    try self.items.append(self.gpa, .{
                        .output_index = out_idx,
                        .seq = self.items.items.len,
                        .item = cloned,
                    });
                }
            }
        } else if (std.mem.eql(u8, kind, "response.completed") or std.mem.eql(u8, kind, "response.incomplete")) {
            const aa = self.arena.allocator();
            const resp_val: Value = if (d.object.get("response")) |rv|
                (if (rv == .object) try json_util.clone(aa, rv) else .{ .object = .empty })
            else
                .{ .object = .empty };
            self.completed_response = resp_val;
            self.completed_status = if (std.mem.eql(u8, kind, "response.incomplete")) .incomplete else .completed;
            self.done = true;
        } else if (std.mem.eql(u8, kind, "response.failed")) {
            const info = try extractResponseFailedInfo(self.gpa, d);
            self.setFailure(info);
            return error.StreamFailure;
        } else if (std.mem.eql(u8, kind, "error")) {
            const info = try extractErrorEventInfo(self.gpa, d, ev.data);
            self.setFailure(info);
            return error.StreamFailure;
        }
    }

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

        if (self.failed) return error.StreamFailure;
        const final_resp = self.completed_response orelse return error.StreamInterrupted;

        if (self.items.items.len > 0) {
            std.sort.heap(IndexedItem, self.items.items, {}, IndexedItem.lessThan);
            const sorted_vals = try self.gpa.alloc(Value, self.items.items.len);
            defer self.gpa.free(sorted_vals);
            for (self.items.items, 0..) |entry, i| {
                sorted_vals[i] = entry.item;
            }
            return try buildModelResponseFromObject(self.gpa, final_resp, self.completed_status, sorted_vals, &.{});
        }

        return try buildModelResponseFromObject(self.gpa, final_resp, self.completed_status, null, &.{});
    }
};

/// Result payload when a WebSocket response chain finishes cleanly.
pub const WsCompleted = struct {
    /// Merged `ModelResponse`: combined output (including spliced steered user messages),
    /// `steered` consumed user texts, and the final response's status, model, details, and usage.
    response: mod.ModelResponse,
    /// Per-response usages for all earlier responses in the chain before the final one
    /// (owned by `response.arena`).
    earlier_usages: []const meter.Usage,
    /// Accumulated sum of `earlier_usages` + `response.usage`.
    total_usage: meter.Usage,
};

pub const WsStep = union(enum) {
    keep_going,
    send_frames: [][]u8,
    completed: WsCompleted,
    failed: mod.StreamFailureInfo,

    pub fn deinit(self: *WsStep, allocator: Allocator) void {
        switch (self.*) {
            .keep_going => {},
            .send_frames => |frames| {
                for (frames) |f| allocator.free(f);
                allocator.free(frames);
            },
            .completed => |*c| c.response.deinit(),
            .failed => |*f| f.deinit(allocator),
        }
        self.* = .keep_going;
    }
};

/// Sans-IO state machine for OpenAI Responses WebSocket `response.create` + `response.steer` chaining.
pub const WsChain = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    current_id: ?[]u8 = null,
    pending: std.ArrayList([]u8) = .empty,
    accepted: std.ArrayList([]u8) = .empty,
    early: std.ArrayList([]u8) = .empty,
    open: bool = true,
    streaming: bool = true,

    /// Combined output across all responses in the chain + spliced steered user messages.
    output: std.ArrayList(Value) = .empty,
    /// Steered messages actually consumed by continuation responses.
    consumed: std.ArrayList([]u8) = .empty,
    /// Output items collected for the currently streaming response.
    items: std.ArrayList(IndexedItem) = .empty,

    has_last: bool = false,
    last_response: ?Value = null,
    last_status: mod.ResponseStatus = .completed,
    last_usage: meter.Usage = .{},
    last_had_calls: bool = false,
    earlier_usages: std.ArrayList(meter.Usage) = .empty,

    pub fn init(gpa: Allocator) WsChain {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *WsChain) void {
        if (self.current_id) |cid| self.gpa.free(cid);
        for (self.pending.items) |s| self.gpa.free(s);
        self.pending.deinit(self.gpa);
        for (self.accepted.items) |s| self.gpa.free(s);
        self.accepted.deinit(self.gpa);
        for (self.early.items) |s| self.gpa.free(s);
        self.early.deinit(self.gpa);
        for (self.consumed.items) |s| self.gpa.free(s);
        self.consumed.deinit(self.gpa);
        self.output.deinit(self.gpa);
        self.items.deinit(self.gpa);
        self.earlier_usages.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn isOpen(self: *const WsChain) bool {
        return self.open;
    }

    /// Build the initial WebSocket `response.create` JSON frame from a `BuiltRequest`
    /// by stripping `stream` and `background` and adding `"type":"response.create"`.
    pub fn buildCreateFrame(allocator: Allocator, built_req: *const mod.BuiltRequest) ![]u8 {
        var tmp = std.heap.ArenaAllocator.init(allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();

        if (built_req.trace_body != .object and built_req.trace_frame == .object) {
            var obj: json_util.ObjectMap = .empty;
            try obj.ensureTotalCapacity(ta, built_req.trace_frame.object.count() + 1);
            var it = built_req.trace_frame.object.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                if (std.mem.eql(u8, k, "stream") or std.mem.eql(u8, k, "background")) continue;
                try obj.put(ta, k, entry.value_ptr.*);
            }
            try obj.put(ta, "type", .{ .string = "response.create" });
            const raw_tools_key: ?[]const u8 = if (built_req.tools_json != null and
                obj.get("tools") != null and
                obj.get("tools").? == .string)
                "tools"
            else
                null;
            return json_util.stringifyObjectWithRawArrayAndField(
                allocator,
                obj,
                built_req.trace_key,
                built_req.wire_items_json,
                raw_tools_key,
                built_req.tools_json,
            );
        }

        const src_val: Value = if (built_req.trace_body == .object)
            built_req.trace_body
        else
            try json_util.parseLeaky(ta, built_req.body_json);

        var obj: json_util.ObjectMap = .empty;
        if (src_val == .object) {
            try obj.ensureTotalCapacity(ta, src_val.object.count() + 1);
            var it = src_val.object.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                if (std.mem.eql(u8, k, "stream") or std.mem.eql(u8, k, "background")) continue;
                try obj.put(ta, k, entry.value_ptr.*);
            }
        }
        try obj.put(ta, "type", .{ .string = "response.create" });
        return json_util.stringify(allocator, Value{ .object = obj });
    }

    fn makeSteerFrame(allocator: Allocator, previous_response_id: ?[]const u8, text: []const u8) Allocator.Error![]u8 {
        var tmp = std.heap.ArenaAllocator.init(allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();

        var obj: json_util.ObjectMap = .empty;
        try obj.put(ta, "type", .{ .string = "response.steer" });
        if (previous_response_id) |pid| {
            try obj.put(ta, "previous_response_id", .{ .string = pid });
        } else {
            try obj.put(ta, "previous_response_id", .null);
        }
        try obj.put(ta, "input", .{ .string = text });
        return json_util.stringify(allocator, Value{ .object = obj });
    }

    /// Queue a mid-turn steer message.
    /// - If the chain is closed, returns `null` without queuing.
    /// - If actively streaming with `current_id != null`, records in `pending` and returns the JSON `response.steer` frame to send.
    /// - Otherwise (before `response.created` or during an inter-response gap), buffers in `early` (to be flushed on `response.created`) and returns `null`.
    pub fn queueSteer(self: *WsChain, text: []const u8) Allocator.Error!?[]u8 {
        if (!self.open) return null;
        if (self.streaming and self.current_id != null) {
            const cid = self.current_id.?;
            const frame = try makeSteerFrame(self.gpa, cid, text);
            errdefer self.gpa.free(frame);
            const dup = try self.gpa.dupe(u8, text);
            errdefer self.gpa.free(dup);
            try self.pending.append(self.gpa, dup);
            return frame;
        } else {
            const dup = try self.gpa.dupe(u8, text);
            errdefer self.gpa.free(dup);
            try self.early.append(self.gpa, dup);
            return null;
        }
    }

    /// Roll back the most recently queued `pending` steer if writing its WS frame failed.
    pub fn cancelLastPendingSteer(self: *WsChain) void {
        if (self.pending.items.len > 0) {
            const last = self.pending.pop().?;
            self.gpa.free(last);
        }
    }

    fn buildCompleted(self: *WsChain) Allocator.Error!WsCompleted {
        const resp_obj = self.last_response orelse Value{ .object = .empty };
        var model_resp = try buildModelResponseFromObject(
            self.gpa,
            resp_obj,
            self.last_status,
            self.output.items,
            self.consumed.items,
        );
        errdefer model_resp.deinit();

        const ra = model_resp.arena.allocator();
        const earlier_slice = try ra.dupe(meter.Usage, self.earlier_usages.items);

        var total = meter.Usage{};
        for (earlier_slice) |u| {
            total = addUsage(total, u);
        }
        total = addUsage(total, model_resp.usage);

        return .{
            .response = model_resp,
            .earlier_usages = earlier_slice,
            .total_usage = total,
        };
    }

    fn assertInvariants(self: *const WsChain) void {
        std.debug.assert(self.output.items.len >= self.consumed.items.len);
        if (!self.open) std.debug.assert(!self.streaming);
    }

    fn onResponseCreated(
        self: *WsChain,
        d: Value,
        frames_to_send: *std.ArrayList([]u8),
    ) Allocator.Error!void {
        const aa = self.arena.allocator();
        if (self.current_id != null) {
            // Continuation response: splice all accepted steered texts as user messages.
            for (self.accepted.items) |text| {
                var part: json_util.ObjectMap = .empty;
                try json_util.putString(aa, &part, "type", "input_text");
                try json_util.putString(aa, &part, "text", text);
                const msg = try user(aa, &.{.{ .object = part }});
                const dup = try self.gpa.dupe(u8, text);
                errdefer self.gpa.free(dup);
                try self.output.ensureUnusedCapacity(self.gpa, 1);
                try self.consumed.ensureUnusedCapacity(self.gpa, 1);
                self.output.appendAssumeCapacity(msg);
                self.consumed.appendAssumeCapacity(dup);
            }
            for (self.accepted.items) |s| self.gpa.free(s);
            self.accepted.clearRetainingCapacity();
            std.debug.assert(self.accepted.items.len == 0);
        }

        if (self.current_id) |old_id| {
            self.gpa.free(old_id);
            self.current_id = null;
        }
        if (d.object.get("response")) |rv| {
            if (rv == .object) {
                if (json_util.getString(rv, "id")) |id_s| {
                    self.current_id = try self.gpa.dupe(u8, id_s);
                }
            }
        }

        // Flush any early steers buffered before response.created arrived.
        if (self.early.items.len > 0) {
            var flushed = self.early;
            self.early = .empty;
            defer {
                for (flushed.items) |s| self.gpa.free(s);
                flushed.deinit(self.gpa);
            }
            for (flushed.items) |text| {
                const frame = try makeSteerFrame(self.gpa, self.current_id, text);
                errdefer self.gpa.free(frame);
                const dup = try self.gpa.dupe(u8, text);
                errdefer self.gpa.free(dup);
                try frames_to_send.ensureUnusedCapacity(self.gpa, 1);
                try self.pending.ensureUnusedCapacity(self.gpa, 1);
                frames_to_send.appendAssumeCapacity(frame);
                self.pending.appendAssumeCapacity(dup);
            }
        }

        self.items.clearRetainingCapacity();
        self.streaming = true;
    }

    fn onResponseEnded(self: *WsChain, kind: []const u8, d: Value) Allocator.Error!void {
        const aa = self.arena.allocator();
        const resp_val: Value = if (d.object.get("response")) |rv|
            (if (rv == .object) try json_util.clone(aa, rv) else .{ .object = .empty })
        else
            .{ .object = .empty };

        var had_calls = false;
        if (self.items.items.len > 0) {
            std.sort.heap(IndexedItem, self.items.items, {}, IndexedItem.lessThan);
            for (self.items.items) |entry| {
                if (json_util.getString(entry.item, "type")) |t| {
                    if (std.mem.eql(u8, t, "function_call")) had_calls = true;
                }
                try self.output.append(self.gpa, entry.item);
            }
            self.items.clearRetainingCapacity();
        } else if (resp_val == .object) {
            if (resp_val.object.get("output")) |ov| {
                if (ov == .array) {
                    for (ov.array.items) |item| {
                        if (json_util.getString(item, "type")) |t| {
                            if (std.mem.eql(u8, t, "function_call")) had_calls = true;
                        }
                        try self.output.append(self.gpa, item);
                    }
                }
            }
        }

        const this_usage = if (resp_val == .object) parseUsage(resp_val.object.get("usage")) else meter.Usage{};
        if (self.has_last) {
            try self.earlier_usages.append(self.gpa, self.last_usage);
        }
        self.last_usage = this_usage;
        self.last_response = resp_val;
        self.last_status = if (std.mem.eql(u8, kind, "response.incomplete")) .incomplete else .completed;
        self.last_had_calls = had_calls;
        self.has_last = true;
        self.streaming = false;
    }

    fn maybeCompleteChain(self: *WsChain) Allocator.Error!?WsStep {
        if (self.last_had_calls or (self.pending.items.len == 0 and self.accepted.items.len == 0)) {
            if (self.current_id) |old_id| {
                self.gpa.free(old_id);
                self.current_id = null;
            }
            self.open = false;
            self.streaming = false;
            return .{ .completed = try self.buildCompleted() };
        }
        return null;
    }

    /// Process one JSON text frame received from the Responses WebSocket server.
    pub fn feedServerJson(self: *WsChain, raw_json: []const u8, cb: ?mod.StreamCallback) !WsStep {
        self.assertInvariants();
        defer self.assertInvariants();
        if (!self.open) return .keep_going;

        // Zero-alloc fast path for high-frequency token delta frames.
        var delta_buf: [1024]u8 = undefined;
        if (tryScanFastDelta(raw_json, null, &delta_buf)) |fast| {
            if (cb) |callback| {
                try callback.emit(.{
                    .kind = fast.kind,
                    .delta = fast.delta,
                    .raw_json = raw_json,
                });
            }
            return .keep_going;
        }

        var parsed = json_util.parse(self.gpa, raw_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        defer parsed.deinit();

        if (parsed.value != .object) return .keep_going;
        const d = parsed.value;
        const kind = json_util.getString(d, "type") orelse "";

        var ended = false;
        var frames_to_send: std.ArrayList([]u8) = .empty;
        errdefer {
            for (frames_to_send.items) |f| self.gpa.free(f);
            frames_to_send.deinit(self.gpa);
        }

        if (std.mem.eql(u8, kind, "response.steer.accepted")) {
            if (self.pending.items.len > 0) {
                const text = self.pending.orderedRemove(0);
                errdefer self.gpa.free(text);
                try self.accepted.append(self.gpa, text);
            }
        } else if (std.mem.eql(u8, kind, "response.steer.failed")) {
            if (self.pending.items.len > 0) {
                const text = self.pending.orderedRemove(0);
                self.gpa.free(text);
            }
        } else {
            if (std.mem.eql(u8, kind, "response.created")) {
                try self.onResponseCreated(d, &frames_to_send);
            }

            if (cb) |callback| {
                try callback.emit(.{
                    .kind = kind,
                    .delta = json_util.getString(d, "delta"),
                    .raw_json = raw_json,
                });
            }

            if (std.mem.eql(u8, kind, "response.output_item.done")) {
                if (d.object.get("item")) |item_val| {
                    if (item_val == .object) {
                        const out_idx = json_util.getInt(d, "output_index") orelse @as(i64, @intCast(self.items.items.len));
                        const cloned = try json_util.clone(self.arena.allocator(), item_val);
                        try self.items.append(self.gpa, .{
                            .output_index = out_idx,
                            .seq = self.items.items.len,
                            .item = cloned,
                        });
                    }
                }
            } else if (std.mem.eql(u8, kind, "response.completed") or std.mem.eql(u8, kind, "response.incomplete")) {
                try self.onResponseEnded(kind, d);
                ended = true;
            } else if (std.mem.eql(u8, kind, "response.failed")) {
                self.open = false;
                self.streaming = false;
                const info = try extractResponseFailedInfo(self.gpa, d);
                return .{ .failed = info };
            } else if (std.mem.eql(u8, kind, "error")) {
                self.open = false;
                self.streaming = false;
                const info = try extractErrorEventInfo(self.gpa, d, raw_json);
                return .{ .failed = info };
            }
        }

        if (!self.streaming and (ended or std.mem.startsWith(u8, kind, "response.steer."))) {
            if (try self.maybeCompleteChain()) |step| return step;
        }

        if (frames_to_send.items.len > 0) {
            return .{ .send_frames = try frames_to_send.toOwnedSlice(self.gpa) };
        }
        frames_to_send.deinit(self.gpa);
        return .keep_going;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "responses helpers: user, note, addNote, toolResult, openCalls, pairCalls, stripImages, stripReasoning, sendable" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // user + note + addNote + toolResult
    var items: std.ArrayList(Value) = .empty;

    var text_part: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &text_part, "type", "input_text");
    try json_util.putString(aa, &text_part, "text", "look at this");
    var img_part: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &img_part, "type", "input_image");
    try json_util.putString(aa, &img_part, "image_url", "data:image/png;base64,AAAA");

    try items.append(aa, try user(aa, &.{ .{ .object = text_part }, .{ .object = img_part } }));
    try addNote(aa, &items, "[harness] turn 1");

    try std.testing.expectEqual(@as(usize, 2), items.items.len);
    try std.testing.expectEqualStrings("user", json_util.getString(items.items[0], "role").?);
    try std.testing.expectEqualStrings("developer", json_util.getString(items.items[1], "role").?);

    // Add reasoning items (one with encrypted_content, one without) + two tool calls (one answered, one open) + msg + open call
    var r_good: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &r_good, "type", "reasoning");
    try json_util.putString(aa, &r_good, "id", "rs_1");
    try json_util.putString(aa, &r_good, "encrypted_content", "enc_xyz");
    try items.append(aa, .{ .object = r_good });

    var r_bad: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &r_bad, "type", "reasoning");
    try json_util.putString(aa, &r_bad, "encrypted_content", "");
    try items.append(aa, .{ .object = r_bad });

    var c1: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &c1, "type", "function_call");
    try json_util.putString(aa, &c1, "id", "fc_1");
    try json_util.putString(aa, &c1, "call_id", "call_1");
    try json_util.putString(aa, &c1, "name", "bash");
    try json_util.putString(aa, &c1, "arguments", "{\"command\":\"ls\"}");
    try items.append(aa, .{ .object = c1 });

    var c2: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &c2, "type", "function_call");
    try json_util.putString(aa, &c2, "call_id", "call_2");
    try json_util.putString(aa, &c2, "name", "bash");
    try json_util.putString(aa, &c2, "arguments", "{\"command\":\"pwd\"}");
    try items.append(aa, .{ .object = c2 });

    try items.append(aa, try toolResult(aa, "call_1", "file.txt"));
    try addNote(aa, &items, "[harness] after run");

    var c3: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &c3, "type", "function_call");
    try json_util.putString(aa, &c3, "call_id", "call_3");
    try json_util.putString(aa, &c3, "name", "bash");
    try json_util.putString(aa, &c3, "arguments", "{}");
    try items.append(aa, .{ .object = c3 });

    // sendable drops reasoning without non-empty encrypted_content
    const send_arr = try sendable(aa, items.items);
    try std.testing.expectEqual(items.items.len - 1, send_arr.items.len);

    // openCalls detects call_2 and call_3 (verified with testing GPA for leak safety)
    const open = try openCalls(gpa, items.items);
    defer {
        for (open) |s| gpa.free(s);
        gpa.free(open);
    }
    try std.testing.expectEqual(@as(usize, 2), open.len);
    try std.testing.expectEqualStrings("call_2", open[0]);
    try std.testing.expectEqualStrings("call_3", open[1]);

    // pairCalls places call_2 output right after call_1's output (before the developer note), and call_3 at the end
    const paired = try pairCalls(aa, &items, transcript.NO_RESULT);
    try std.testing.expectEqual(@as(usize, 2), paired);
    // Index 4=c1, 5=c2, 6=out(c1), 7=out(c2), 8=note, 9=c3, 10=out(c3)
    try std.testing.expectEqualStrings("function_call_output", json_util.getString(items.items[7], "type").?);
    try std.testing.expectEqualStrings("call_2", json_util.getString(items.items[7], "call_id").?);
    try std.testing.expectEqualStrings(transcript.NO_RESULT, json_util.getString(items.items[7], "output").?);
    try std.testing.expectEqualStrings("message", json_util.getString(items.items[8], "type").?);
    try std.testing.expectEqualStrings("call_3", json_util.getString(items.items[10], "call_id").?);

    const open_after = try openCalls(gpa, items.items);
    defer gpa.free(open_after);
    try std.testing.expectEqual(@as(usize, 0), open_after.len);

    // stripImages replaces input_image with input_text IMAGE_REMOVED
    const imgs_removed = try stripImages(aa, &items);
    try std.testing.expectEqual(@as(usize, 1), imgs_removed);
    const u_parts = json_util.getArray(items.items[0], "content").?;
    try std.testing.expectEqualStrings("input_text", json_util.getString(u_parts[1], "type").?);
    try std.testing.expectEqualStrings(transcript.IMAGE_REMOVED, json_util.getString(u_parts[1], "text").?);

    // stripReasoning removes both reasoning items
    const reas_removed = stripReasoning(&items);
    try std.testing.expectEqual(@as(usize, 2), reas_removed);
    try std.testing.expectEqual(@as(usize, 9), items.items.len);
}

test "responses steerable rules match GPT-6+ at api.openai.com and overrides" {
    var ctx = mod.RequestContext{
        .provider = .openai_responses,
        .model = "gpt-6.1-sol",
        .api_base = "https://api.openai.com/v1",
        .system_prompt = "sys",
        .tools_spec = .{ .array = json_util.Array.init(std.testing.allocator) },
        .items = &.{},
        .session_id = "00000000000040008000000000000001",
    };

    try std.testing.expect(!steerable(ctx, false, false)); // headless interface
    try std.testing.expect(steerable(ctx, true, false)); // GPT-6.1 at api.openai.com
    try std.testing.expect(!steerable(ctx, true, true)); // ws_off fallback

    ctx.model = "openai/gpt-7-astra";
    try std.testing.expect(steerable(ctx, true, false));
    ctx.model = "gpt-10";
    try std.testing.expect(steerable(ctx, true, false));
    ctx.model = "gpt-6";
    try std.testing.expect(steerable(ctx, true, false));
    ctx.model = "gpt-6o";
    try std.testing.expect(!steerable(ctx, true, false));
    ctx.model = "gpt-5.6-sol";
    try std.testing.expect(!steerable(ctx, true, false));
    ctx.model = "gpt-4o";
    try std.testing.expect(!steerable(ctx, true, false));

    // Non-OpenAI host: off under auto, on when explicitly enabled
    ctx.model = "gpt-6.1-sol";
    ctx.api_base = "http://localhost:4000/v1";
    try std.testing.expect(!steerable(ctx, true, false));
    ctx.mid_turn_steering = .on;
    try std.testing.expect(steerable(ctx, true, false));
    ctx.mid_turn_steering = .off;
    ctx.api_base = "https://api.openai.com/v1";
    try std.testing.expect(!steerable(ctx, true, false));
}

test "responses buildRequest strips IDs, maps deployment, headers, chatgpt plan, and omits unencrypted reasoning" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const raw_items =
        \\[{"type":"message","role":"user","id":"msg_u1","content":[{"type":"input_text","text":"hi"}]},
        \\ {"type":"reasoning","id":"rs_1","encrypted_content":"enc1","summary":[]},
        \\ {"type":"reasoning","id":"rs_2","summary":[]},
        \\ {"type":"function_call","id":"fc_1","call_id":"c1","name":"bash","arguments":"{}"},
        \\ {"type":"function_call_output","id":"fco_keep","call_id":"c1","output":"ok"}]
    ;
    const parsed_items = try json_util.parseLeaky(aa, raw_items);
    const tools_val = try json_util.parseLeaky(aa, "[{\"type\":\"function\",\"name\":\"bash\"}]");

    const accounts = [_]meter.AccountMapping{
        .{ .prefix = "gw-", .account = "team-a" },
    };
    const extra_hdrs = [_]mod.Header{
        .{ .name = @constCast("X-Custom"), .value = @constCast("42") },
    };

    const ctx = mod.RequestContext{
        .provider = .openai_responses,
        .model = "gw-gpt-6-astra",
        .api_base = "https://api.openai.com/v1/",
        .system_prompt = "You are a coding agent.",
        .tools_spec = tools_val,
        .items = parsed_items.array.items,
        .session_id = "00000000000040008000000000000001",
        .stream = false,
        .is_chatgpt_plan = false,
        .prompt_cache_key = true,
        .reasoning_effort = "high",
        .reasoning_summary = "auto",
        .service_tier = "priority",
        .max_output_tokens = 4096,
        .parallel_tool_calls = true,
        .accounts = &accounts,
        .token = "sk-test-token",
        .user_agent = mod.default_user_agent,
        .extra_headers = &extra_hdrs,
    };

    var built = try buildRequest(gpa, ctx);
    defer built.deinit();

    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", built.url);
    try std.testing.expectEqualStrings("input", built.trace_key);
    try std.testing.expectEqual(@as(usize, 4), built.wire_message_count); // dropped unencrypted rs_2
    try std.testing.expect(!built.stream);

    // Check headers
    var saw_auth = false;
    var saw_sid = false;
    var saw_custom = false;
    for (built.headers) |h| {
        if (std.mem.eql(u8, h.name, "Authorization")) {
            try std.testing.expectEqualStrings("Bearer sk-test-token", h.value);
            saw_auth = true;
        } else if (std.mem.eql(u8, h.name, "session_id")) {
            try std.testing.expectEqualStrings("00000000-0000-4000-8000-000000000001", h.value);
            saw_sid = true;
        } else if (std.mem.eql(u8, h.name, "X-Custom")) {
            try std.testing.expectEqualStrings("42", h.value);
            saw_custom = true;
        }
    }
    try std.testing.expect(saw_auth and saw_sid and saw_custom);

    // Verify serialized JSON body
    var body_parsed = try json_util.parse(gpa, built.body_json);
    defer body_parsed.deinit();
    const b = body_parsed.value;
    try std.testing.expectEqualStrings("gw/gpt-6-astra@team-a", json_util.getString(b, "model").?);
    try std.testing.expectEqualStrings("You are a coding agent.", json_util.getString(b, "instructions").?);
    try std.testing.expectEqual(@as(?bool, false), json_util.getBool(b, "store"));
    try std.testing.expectEqual(@as(?bool, false), json_util.getBool(b, "stream"));
    try std.testing.expectEqualStrings("priority", json_util.getString(b, "service_tier").?);
    try std.testing.expectEqualStrings("00000000000040008000000000000001", json_util.getString(b, "prompt_cache_key").?);
    try std.testing.expectEqual(@as(?i64, 4096), json_util.getInt(b, "max_output_tokens"));

    const r_obj = b.object.get("reasoning").?;
    try std.testing.expectEqualStrings("high", json_util.getString(r_obj, "effort").?);
    try std.testing.expectEqualStrings("auto", json_util.getString(r_obj, "summary").?);

    const sent_in = json_util.getArray(b, "input").?;
    try std.testing.expectEqual(@as(usize, 4), sent_in.len);
    try std.testing.expect(!sent_in[0].object.contains("id")); // message id stripped
    try std.testing.expect(!sent_in[1].object.contains("id")); // reasoning id stripped
    try std.testing.expectEqualStrings("enc1", json_util.getString(sent_in[1], "encrypted_content").?);
    try std.testing.expect(!sent_in[2].object.contains("id")); // function_call id stripped
    try std.testing.expectEqualStrings("c1", json_util.getString(sent_in[2], "call_id").?);
    try std.testing.expectEqualStrings("fco_keep", json_util.getString(sent_in[3], "id").?); // function_call_output id kept

    // ChatGPT plan forces stream=true and omits max_output_tokens
    var plan_ctx = ctx;
    plan_ctx.is_chatgpt_plan = true;
    plan_ctx.stream = false;
    plan_ctx.prompt_cache_key = false;
    plan_ctx.reasoning_effort = null;
    var built_plan = try buildRequest(gpa, plan_ctx);
    defer built_plan.deinit();
    try std.testing.expect(built_plan.stream);

    var plan_parsed = try json_util.parse(gpa, built_plan.body_json);
    defer plan_parsed.deinit();
    try std.testing.expectEqual(@as(?bool, true), json_util.getBool(plan_parsed.value, "stream"));
    try std.testing.expect(!plan_parsed.value.object.contains("max_output_tokens"));
    try std.testing.expect(!plan_parsed.value.object.contains("prompt_cache_key"));
    try std.testing.expectEqualStrings("medium", json_util.getString(plan_parsed.value.object.get("reasoning").?, "effort").?);
}

test "responses digest preserves steered user messages, filters reasoning, extracts text and calls" {
    const gpa = std.testing.allocator;
    const raw =
        \\{
        \\  "status": "completed",
        \\  "model": "gpt-6-astra",
        \\  "output": [
        \\    {"type": "reasoning", "id": "rs1", "encrypted_content": "enc", "summary": [], "status": "completed"},
        \\    {"type": "reasoning", "id": "rs2", "summary": []},
        \\    {"type": "message", "role": "assistant", "id": "m1", "status": "completed", "content": [{"type": "output_text", "text": "Part 1. "}]},
        \\    {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "steered text"}]},
        \\    {"type": "message", "role": "assistant", "id": "m2", "content": [{"type": "text", "text": "Part 2."}]},
        \\    {"type": "function_call", "id": "fc1", "call_id": "call_1", "name": "bash", "arguments": "{\"command\":\"ls\"}", "status": "completed"},
        \\    {"type": "function_call", "call_id": "call_2", "name": "bash", "arguments": ""}
        \\  ],
        \\  "usage": {
        \\    "input_tokens": 1000,
        \\    "input_tokens_details": {"cached_tokens": 800, "cache_write_tokens": 50},
        \\    "output_tokens": 40,
        \\    "output_tokens_details": {"reasoning_tokens": 15}
        \\  }
        \\}
    ;

    var failure: ?mod.StreamFailureInfo = null;
    var resp = try parseNonStreamJson(gpa, raw, &failure);
    defer resp.deinit();
    try std.testing.expect(failure == null);
    try std.testing.expectEqual(@as(u64, 1000), resp.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 800), resp.usage.cached_tokens);
    try std.testing.expectEqual(@as(u64, 50), resp.usage.cache_write_tokens);
    try std.testing.expectEqual(@as(u64, 40), resp.usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 15), resp.usage.reasoning_tokens);

    var d1 = try digest(gpa, &resp, true);
    defer d1.deinit();
    try std.testing.expectEqual(@as(usize, 6), d1.new_items.len); // rs2 dropped
    try std.testing.expect(!d1.new_items[0].object.contains("status"));
    try std.testing.expectEqualStrings("user", json_util.getString(d1.new_items[2], "role").?);
    try std.testing.expectEqualStrings("Part 1. Part 2.", d1.reply_text);
    try std.testing.expectEqual(@as(usize, 2), d1.calls.len);
    try std.testing.expectEqualStrings("call_1", d1.calls[0].call_id);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", d1.calls[0].arguments);
    try std.testing.expectEqualStrings("call_2", d1.calls[1].call_id);
    try std.testing.expectEqualStrings("{}", d1.calls[1].arguments);

    var d2 = try digest(gpa, &resp, false);
    defer d2.deinit();
    try std.testing.expectEqual(@as(usize, 5), d2.new_items.len); // rs1 also dropped when keep_reasoning=false
}

test "responses parseNonStreamJson detects error, incomplete, unfinished, and invalid JSON" {
    const gpa = std.testing.allocator;

    // Top-level error object with retry_after_ms -> StreamFailure
    {
        var failure: ?mod.StreamFailureInfo = null;
        defer if (failure) |*f| f.deinit(gpa);
        const err_json = "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"busy\",\"retry_after_ms\":1500}}";
        try std.testing.expectError(error.StreamFailure, parseNonStreamJson(gpa, err_json, &failure));
        try std.testing.expect(failure != null);
        try std.testing.expectEqualStrings("rate_limit_exceeded", failure.?.code.?);
        try std.testing.expectApproxEqAbs(@as(f64, 1.5), failure.?.retry_after_s.?, 1e-9);
    }

    // Completed with `"error": null` succeeds
    {
        var failure: ?mod.StreamFailureInfo = null;
        var resp = try parseNonStreamJson(gpa, "{\"status\":\"completed\",\"error\":null,\"output\":[]}", &failure);
        defer resp.deinit();
        try std.testing.expectEqual(mod.ResponseStatus.completed, resp.status);
    }

    // Incomplete status succeeds and preserves incomplete_details
    {
        var failure: ?mod.StreamFailureInfo = null;
        var resp = try parseNonStreamJson(
            gpa,
            "{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[]}",
            &failure,
        );
        defer resp.deinit();
        try std.testing.expectEqual(mod.ResponseStatus.incomplete, resp.status);
        try std.testing.expectEqualStrings("max_output_tokens", json_util.getString(resp.incomplete_details.?, "reason").?);
    }

    // Unfinished status or non-list output -> StreamInterrupted
    {
        var failure: ?mod.StreamFailureInfo = null;
        try std.testing.expectError(error.StreamInterrupted, parseNonStreamJson(gpa, "{\"status\":\"in_progress\",\"output\":[]}", &failure));
        try std.testing.expectError(error.StreamInterrupted, parseNonStreamJson(gpa, "{\"status\":\"completed\",\"output\":\"bad\"}", &failure));
        try std.testing.expectError(error.StreamInterrupted, parseNonStreamJson(gpa, "[1,2,3]", &failure));
    }

    // Malformed JSON -> InvalidJson
    {
        var failure: ?mod.StreamFailureInfo = null;
        try std.testing.expectError(error.InvalidJson, parseNonStreamJson(gpa, "{broken", &failure));
    }
}

test "responses StreamAssembler handles split chunks, out-of-order output_index, failure with retry_after_ms, and truncation" {
    const gpa = std.testing.allocator;

    // 1. Happy path: 1-byte split chunks + out-of-order output_index + callbacks
    {
        const DeltaCollector = struct {
            alloc: Allocator,
            deltas: std.ArrayList(u8) = .empty,
            events: usize = 0,

            fn onEvent(ctx_ptr: *anyopaque, ev: mod.StreamEvent) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx_ptr));
                self.events += 1;
                if (ev.delta) |d| try self.deltas.appendSlice(self.alloc, d);
            }
        };
        var col = DeltaCollector{ .alloc = gpa };
        defer col.deltas.deinit(gpa);
        const cb = mod.StreamCallback{ .ctx = &col, .func = DeltaCollector.onEvent };

        const sse_payload =
            ": ping\r\n" ++
            "event: response.output_text.delta\r\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hel\"}\r\n\r\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"lo\"}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Hello\"}]}}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"r0\",\"encrypted_content\":\"enc0\"}}\n\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":500,\"output_tokens\":10}}}\n\n";

        var assembler = StreamAssembler.init(gpa);
        defer assembler.deinit();

        for (sse_payload) |byte| {
            try assembler.feed(&.{byte}, cb);
        }
        try std.testing.expect(assembler.isDone());
        var resp = try assembler.finish(cb);
        defer resp.deinit();

        try std.testing.expectEqualStrings("Hello", col.deltas.items);
        try std.testing.expectEqual(@as(usize, 5), col.events);
        try std.testing.expectEqual(mod.ResponseStatus.completed, resp.status);
        try std.testing.expectEqualStrings("gpt-6-astra", resp.model.?);
        try std.testing.expectEqual(@as(u64, 500), resp.usage.input_tokens);
        try std.testing.expectEqual(@as(usize, 2), resp.output.array.items.len);
        // Sorted by output_index: 0=reasoning, 1=message
        try std.testing.expectEqualStrings("reasoning", json_util.getString(resp.output.array.items[0], "type").?);
        try std.testing.expectEqualStrings("message", json_util.getString(resp.output.array.items[1], "type").?);
    }

    // 2. response.failed populates failure_info including retry_after_ms
    {
        const sse_fail =
            "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_overloaded\",\"message\":\"retry soon\",\"retry_after_ms\":2500}}}\n\n";
        var assembler = StreamAssembler.init(gpa);
        defer assembler.deinit();
        try std.testing.expectError(error.StreamFailure, assembler.feed(sse_fail, null));
        try std.testing.expect(assembler.failure_info != null);
        try std.testing.expectEqualStrings("server_overloaded", assembler.failure_info.?.code.?);
        try std.testing.expectApproxEqAbs(@as(f64, 2.5), assembler.failure_info.?.retry_after_s.?, 1e-9);
    }

    // 3. Truncated stream (ends before response.completed) -> StreamInterrupted
    {
        const sse_trunc =
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"half\"}\n\n" ++
            "data: [DONE]\n\n";
        var assembler = StreamAssembler.init(gpa);
        defer assembler.deinit();
        try assembler.feed(sse_trunc, null);
        try std.testing.expectError(error.StreamInterrupted, assembler.finish(null));
    }

    // 4. SSE `event: error` (without JSON `type`) + `response.incomplete`
    {
        const sse_err = "event: error\ndata: {\"code\":\"bad_gateway\",\"message\":\"down\",\"retry_after_ms\":500}\n\n";
        var assembler = StreamAssembler.init(gpa);
        defer assembler.deinit();
        try std.testing.expectError(error.StreamFailure, assembler.feed(sse_err, null));
        try std.testing.expectEqualStrings("bad_gateway", assembler.failure_info.?.code.?);
        try std.testing.expectApproxEqAbs(@as(f64, 0.5), assembler.failure_info.?.retry_after_s.?, 1e-9);
    }
    {
        const sse_inc =
            "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"cut\"}]}]}}\n\n";
        var assembler = StreamAssembler.init(gpa);
        defer assembler.deinit();
        try assembler.feed(sse_inc, null);
        var resp = try assembler.finish(null);
        defer resp.deinit();
        try std.testing.expectEqual(mod.ResponseStatus.incomplete, resp.status);
        try std.testing.expectEqualStrings("max_output_tokens", json_util.getString(resp.incomplete_details.?, "reason").?);
    }
}

test "responses WsChain: create frame, early + mid-turn steer chaining, usage accumulation, and tool-call holdback" {
    const gpa = std.testing.allocator;

    // Verify buildCreateFrame strips stream & background and adds type=response.create
    {
        var req_arena = std.heap.ArenaAllocator.init(gpa);
        defer req_arena.deinit();
        const tools_val = try json_util.parseLeaky(req_arena.allocator(), "[]");
        var built = try buildRequest(gpa, .{
            .provider = .openai_responses,
            .model = "gpt-6.1-sol",
            .api_base = "https://api.openai.com/v1",
            .system_prompt = "sys",
            .tools_spec = tools_val,
            .items = &.{},
            .session_id = "00000000000040008000000000000001",
            .stream = true,
        });
        defer built.deinit();
        // Inject a `background` key into trace_body to confirm stripping
        try json_util.putBool(built.arena.allocator(), &built.trace_body.object, "background", true);

        const frame = try WsChain.buildCreateFrame(gpa, &built);
        defer gpa.free(frame);

        var parsed = try json_util.parse(gpa, frame);
        defer parsed.deinit();
        try std.testing.expectEqualStrings("response.create", json_util.getString(parsed.value, "type").?);
        try std.testing.expect(!parsed.value.object.contains("stream"));
        try std.testing.expect(!parsed.value.object.contains("background"));
    }

    // Scenario A: early steer flushed on response.created + second mid-turn steer -> chained continuation
    {
        var chain = WsChain.init(gpa);
        defer chain.deinit();

        // Steer queued BEFORE response.created -> buffered in `early`
        try std.testing.expect((try chain.queueSteer("early steer")) == null);

        // First response.created flushes early steer as a frame to send
        var step1 = try chain.feedServerJson("{\"type\":\"response.created\",\"response\":{\"id\":\"resp1\"}}", null);
        defer step1.deinit(gpa);
        try std.testing.expect(step1 == .send_frames);
        try std.testing.expectEqual(@as(usize, 1), step1.send_frames.len);
        var sf_parsed = try json_util.parse(gpa, step1.send_frames[0]);
        defer sf_parsed.deinit();
        try std.testing.expectEqualStrings("response.steer", json_util.getString(sf_parsed.value, "type").?);
        try std.testing.expectEqualStrings("resp1", json_util.getString(sf_parsed.value, "previous_response_id").?);
        try std.testing.expectEqualStrings("early steer", json_util.getString(sf_parsed.value, "input").?);

        // Server accepts early steer
        var step2 = try chain.feedServerJson("{\"type\":\"response.steer.accepted\"}", null);
        defer step2.deinit(gpa);
        try std.testing.expect(step2 == .keep_going);

        // First response outputs partial text and completes, but stays open because a steer was accepted!
        var step3 = try chain.feedServerJson(
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Half a poem.\"}]}}",
            null,
        );
        defer step3.deinit(gpa);
        try std.testing.expect(step3 == .keep_going);

        var step4 = try chain.feedServerJson(
            "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"model\":\"gpt-6.1-sol\",\"output\":[],\"usage\":{\"input_tokens\":100,\"output_tokens\":5}}}",
            null,
        );
        defer step4.deinit(gpa);
        try std.testing.expect(step4 == .keep_going);

        // Continuation response.created splices accepted steer as user message
        var step5 = try chain.feedServerJson("{\"type\":\"response.created\",\"response\":{\"id\":\"resp2\"}}", null);
        defer step5.deinit(gpa);
        try std.testing.expect(step5 == .keep_going);

        var step6 = try chain.feedServerJson(
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Steered.\"}]}}",
            null,
        );
        defer step6.deinit(gpa);
        try std.testing.expect(step6 == .keep_going);

        var step7 = try chain.feedServerJson(
            "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp2\",\"status\":\"completed\",\"model\":\"gpt-6.1-sol\",\"output\":[],\"usage\":{\"input_tokens\":120,\"output_tokens\":3}}}",
            null,
        );
        defer step7.deinit(gpa);
        try std.testing.expect(step7 == .completed);
        try std.testing.expect(!chain.isOpen());

        const done = step7.completed;
        try std.testing.expectEqual(@as(usize, 3), done.response.output.array.items.len);
        try std.testing.expectEqualStrings("assistant", json_util.getString(done.response.output.array.items[0], "role").?);
        try std.testing.expectEqualStrings("user", json_util.getString(done.response.output.array.items[1], "role").?);
        try std.testing.expectEqualStrings("assistant", json_util.getString(done.response.output.array.items[2], "role").?);

        try std.testing.expectEqual(@as(usize, 1), done.response.steered.len);
        try std.testing.expectEqualStrings("early steer", done.response.steered[0]);

        // Usage: last response is resp2 (120/3), earlier is [resp1 (100/5)], total is 220/8
        try std.testing.expectEqual(@as(u64, 120), done.response.usage.input_tokens);
        try std.testing.expectEqual(@as(u64, 3), done.response.usage.output_tokens);
        try std.testing.expectEqual(@as(usize, 1), done.earlier_usages.len);
        try std.testing.expectEqual(@as(u64, 100), done.earlier_usages[0].input_tokens);
        try std.testing.expectEqual(@as(u64, 220), done.total_usage.input_tokens);
        try std.testing.expectEqual(@as(u64, 8), done.total_usage.output_tokens);
    }

    // Scenario B: tool-call holdback — response ends in function_call, so accepted steer is NOT consumed
    {
        var chain = WsChain.init(gpa);
        defer chain.deinit();

        var s1 = try chain.feedServerJson("{\"type\":\"response.created\",\"response\":{\"id\":\"resp1\"}}", null);
        defer s1.deinit(gpa);

        const steer_frame = (try chain.queueSteer("also note this")).?;
        defer gpa.free(steer_frame);

        var s2 = try chain.feedServerJson("{\"type\":\"response.steer.accepted\"}", null);
        defer s2.deinit(gpa);

        var s3 = try chain.feedServerJson(
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}}",
            null,
        );
        defer s3.deinit(gpa);

        var s4 = try chain.feedServerJson(
            "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":50,\"output_tokens\":4}}}",
            null,
        );
        defer s4.deinit(gpa);
        try std.testing.expect(s4 == .completed);
        try std.testing.expectEqual(@as(usize, 1), s4.completed.response.output.array.items.len);
        try std.testing.expectEqualStrings("function_call", json_util.getString(s4.completed.response.output.array.items[0], "type").?);
        // Steer stays unconsumed so caller leaves it in inbox for the next turn!
        try std.testing.expectEqual(@as(usize, 0), s4.completed.response.steered.len);
    }

    // Scenario C: late steer rejected after response.completed unblocks completion
    {
        var chain = WsChain.init(gpa);
        defer chain.deinit();

        var s1 = try chain.feedServerJson("{\"type\":\"response.created\",\"response\":{\"id\":\"resp1\"}}", null);
        defer s1.deinit(gpa);

        const sf = (try chain.queueSteer("too late")).?;
        defer gpa.free(sf);

        var s2 = try chain.feedServerJson(
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}}",
            null,
        );
        defer s2.deinit(gpa);

        // Still waiting because steer is pending
        var s3 = try chain.feedServerJson(
            "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}",
            null,
        );
        defer s3.deinit(gpa);
        try std.testing.expect(s3 == .keep_going);

        // Steer fails -> chain finishes immediately with 0 consumed steers
        var s4 = try chain.feedServerJson("{\"type\":\"response.steer.failed\"}", null);
        defer s4.deinit(gpa);
        try std.testing.expect(s4 == .completed);
        try std.testing.expectEqual(@as(usize, 0), s4.completed.response.steered.len);
    }

    // Scenario D: response.failed returns .failed with retry_after_s
    {
        var chain = WsChain.init(gpa);
        defer chain.deinit();
        var s1 = try chain.feedServerJson(
            "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"rate_limit_exceeded\",\"retry_after_ms\":3000}}}",
            null,
        );
        defer s1.deinit(gpa);
        try std.testing.expect(s1 == .failed);
        try std.testing.expectEqualStrings("rate_limit_exceeded", s1.failed.code.?);
        try std.testing.expectApproxEqAbs(@as(f64, 3.0), s1.failed.retry_after_s.?, 1e-9);
        try std.testing.expect(!chain.isOpen());
    }
}

test "responses WireCache fast-path byte parity, invalidation, WS create frame, and zero-alloc SSE delta scanner" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const tools_val = try json_util.parseLeaky(aa, "[{\"type\":\"function\",\"name\":\"bash\"}]");
    var tr = transcript.Transcript.init(gpa);
    defer tr.deinit();

    const seed = try json_util.parseLeaky(aa,
        \\[
        \\ {"type":"message","role":"user","id":"msg_u1","content":[{"type":"input_text","text":"hello\n\"world\""}]},
        \\ {"type":"reasoning","id":"rs_1","encrypted_content":"enc_opaque","summary":[]},
        \\ {"type":"reasoning","id":"rs_2","summary":[]},
        \\ {"type":"function_call","id":"fc_1","call_id":"c1","name":"bash","arguments":"{\"command\":\"ls\"}"},
        \\ {"type":"function_call_output","id":"fco_keep","call_id":"c1","output":"ok"}
        \\]
    );
    for (seed.array.items) |it| try tr.appendClone(it);

    const base_ctx = mod.RequestContext{
        .provider = .openai_responses,
        .model = "gpt-6-astra",
        .api_base = "https://api.openai.com/v1",
        .system_prompt = "sys prompt",
        .tools_spec = tools_val,
        .items = tr.items.items,
        .session_id = "00000000000040008000000000000001",
        .stream = true,
        .reasoning_effort = "high",
        .reasoning_summary = "auto",
        .service_tier = "fast",
        .max_output_tokens = 2048,
    };

    // Turn 1: cached fast-path matches uncached DOM byte-for-byte
    var uncached1 = try buildRequest(gpa, base_ctx);
    defer uncached1.deinit();

    var cached_ctx = base_ctx;
    cached_ctx.wire_cache = &tr.wire_cache;
    var cached1 = try buildRequest(gpa, cached_ctx);
    defer cached1.deinit();

    try std.testing.expectEqualStrings(uncached1.body_json, cached1.body_json);
    try std.testing.expectEqual(uncached1.wire_message_count, cached1.wire_message_count);
    try std.testing.expect(cached1.trace_body == .null);
    try std.testing.expect(cached1.trace_frame == .object);
    try std.testing.expectEqual(@as(usize, 4), cached1.wire_items_json.len);

    // WS response.create frame matches byte-for-byte
    const ws_uncached = try WsChain.buildCreateFrame(gpa, &uncached1);
    defer gpa.free(ws_uncached);
    const ws_cached = try WsChain.buildCreateFrame(gpa, &cached1);
    defer gpa.free(ws_cached);
    try std.testing.expectEqualStrings(ws_uncached, ws_cached);

    // Turn 2: append item -> earlier cached entry pointer stays intact (zero re-serialization!)
    const ptr0_before = tr.wire_cache.entries.items[0].?.bytes.ptr;
    const extra_item = try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"user\",\"id\":\"msg_u2\",\"content\":[{\"type\":\"input_text\",\"text\":\"next\"}]}");
    try tr.appendClone(extra_item);

    var ctx2 = base_ctx;
    ctx2.items = tr.items.items;
    var uncached2 = try buildRequest(gpa, ctx2);
    defer uncached2.deinit();
    ctx2.wire_cache = &tr.wire_cache;
    var cached2 = try buildRequest(gpa, ctx2);
    defer cached2.deinit();

    try std.testing.expectEqualStrings(uncached2.body_json, cached2.body_json);
    try std.testing.expectEqual(ptr0_before, tr.wire_cache.entries.items[0].?.bytes.ptr);

    // Invalidation clears cache so mutated items never serve stale bytes
    tr.invalidateCache();
    try std.testing.expectEqual(@as(usize, 0), tr.wire_cache.entries.items.len);

    // Zero-alloc scanner direct tests: all 3 hot delta types, escaped payloads, fallback on lifecycle/errors/malformed
    var buf: [1024]u8 = undefined;
    const d1 = tryScanFastDelta(
        "{\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\",\"output_index\":0,\"delta\":\"hello\\n\\\"world\\\"\\u2014\"}",
        null,
        &buf,
    ).?;
    try std.testing.expectEqualStrings("response.output_text.delta", d1.kind);
    try std.testing.expectEqualStrings("hello\n\"world\"\u{2014}", d1.delta.?);
    try std.testing.expectEqualStrings("msg_1", d1.item_id.?);
    try std.testing.expectEqual(@as(?i64, 0), d1.output_index);

    const d2 = tryScanFastDelta(
        "{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"thinking\",\"output_index\":1}",
        null,
        &buf,
    ).?;
    try std.testing.expectEqualStrings("response.reasoning_summary_text.delta", d2.kind);
    try std.testing.expectEqualStrings("thinking", d2.delta.?);

    const d3 = tryScanFastDelta(
        "{\"type\":\"response.function_call_arguments.delta\",\"call_id\":\"c1\",\"delta\":\"{\\\"cmd\\\":\\\"ls\\\"}\"}",
        null,
        &buf,
    ).?;
    try std.testing.expectEqualStrings("response.function_call_arguments.delta", d3.kind);
    try std.testing.expectEqualStrings("{\"cmd\":\"ls\"}", d3.delta.?);
    try std.testing.expectEqualStrings("c1", d3.call_id.?);

    // Lifecycle, error, non-hot, and malformed frames return null (falling through to full parser)
    try std.testing.expect(tryScanFastDelta("{\"type\":\"response.completed\",\"response\":{}}", null, &buf) == null);
    try std.testing.expect(tryScanFastDelta("{\"type\":\"response.failed\",\"response\":{}}", null, &buf) == null);
    try std.testing.expect(tryScanFastDelta("{\"type\":\"error\",\"code\":\"bad\"}", null, &buf) == null);
    try std.testing.expect(tryScanFastDelta("{\"type\":\"response.output_text.delta\",\"delta\":\"x\" trailing", null, &buf) == null);

    // Zero heap allocation verification during streaming delta events!
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var sa = StreamAssembler.init(gpa);
    defer sa.deinit();
    // Pre-allocate SSE parser buffers once, then swap to failing allocator to verify 0 allocs on delta feed
    try sa.parser.line_buf.ensureTotalCapacity(gpa, 512);
    try sa.parser.data_buf.ensureTotalCapacity(gpa, 512);
    try sa.parser.event_name.ensureTotalCapacity(gpa, 64);
    const saved_gpa = sa.gpa;
    sa.gpa = failing.allocator();
    defer sa.gpa = saved_gpa;

    const Counter = struct {
        n: usize = 0,
        fn onEv(p: *anyopaque, ev: mod.StreamEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(p));
            if (std.mem.eql(u8, ev.kind, "response.output_text.delta") and ev.delta != null) {
                self.n += ev.delta.?.len;
            }
        }
    };
    var ctr = Counter{};
    const cb = mod.StreamCallback{ .ctx = &ctr, .func = Counter.onEv };
    try sa.feed(
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"tok1 \"}\n\n" ++
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"tok2\\n\"}\n\n",
        cb,
    );
    try std.testing.expectEqual(@as(usize, 10), ctr.n);
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "responses parseUsage/addUsage optional cached_tokens, immutable image WireCache materialization, and maskToolOutputItem" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. parseUsage distinguishes explicit 0 vs omitted null; addUsage preserves null+null -> null
    {
        const u_omitted = parseUsage(try json_util.parseLeaky(aa, "{\"input_tokens\":500,\"output_tokens\":20}"));
        try std.testing.expectEqual(@as(?u64, null), u_omitted.cached_tokens);

        const u_zero = parseUsage(try json_util.parseLeaky(aa, "{\"input_tokens\":500,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens\":20}"));
        try std.testing.expectEqual(@as(?u64, 0), u_zero.cached_tokens);

        const u_hit = parseUsage(try json_util.parseLeaky(aa, "{\"input_tokens\":500,\"input_tokens_details\":{\"cached_tokens\":400},\"output_tokens\":20}"));
        try std.testing.expectEqual(@as(?u64, 400), u_hit.cached_tokens);

        try std.testing.expectEqual(@as(?u64, null), addUsage(u_omitted, u_omitted).cached_tokens);
        try std.testing.expectEqual(@as(?u64, 0), addUsage(u_omitted, u_zero).cached_tokens);
        try std.testing.expectEqual(@as(?u64, 400), addUsage(u_zero, u_hit).cached_tokens);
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
                if (std.mem.eql(u8, path, "/tmp/mutable.jpg")) {
                    return .{ .ok = .{ .media_type = "image/jpeg", .base64_data = "/9j/", .is_immutable_blob = false } };
                }
                return .{ .unavailable = "missing blob" };
            }
        };
        var loader = Loader{};

        const tools_val = try json_util.parseLeaky(aa, "[{\"type\":\"function\",\"name\":\"bash\"}]");
        var tr = transcript.Transcript.init(gpa);
        defer tr.deinit();

        const seed = try json_util.parseLeaky(aa,
            \\[
            \\ {"type":"message","role":"user","id":"m1","content":[
            \\   {"type":"input_text","text":"inspect"},
            \\   {"type":"image","path":"/tmp/fake.png","immutable":true}
            \\ ]},
            \\ {"type":"message","role":"user","content":[
            \\   {"type":"input_image","path":"/tmp/missing.png","immutable":true}
            \\ ]}
            \\]
        );
        for (seed.array.items) |it| try tr.appendClone(it);

        const base_ctx = mod.RequestContext{
            .provider = .openai_responses,
            .model = "gpt-6-astra",
            .api_base = "https://api.openai.com/v1",
            .system_prompt = "sys",
            .tools_spec = tools_val,
            .items = tr.items.items,
            .session_id = "00000000000040008000000000000001",
            .image_loader_ctx = &loader,
            .image_loader_fn = Loader.load,
        };

        var uncached = try buildRequest(gpa, base_ctx);
        defer uncached.deinit();
        try std.testing.expectEqual(@as(usize, 2), loader.calls);

        var cached_ctx = base_ctx;
        cached_ctx.wire_cache = &tr.wire_cache;
        loader.calls = 0;
        var cached1 = try buildRequest(gpa, cached_ctx);
        defer cached1.deinit();
        try std.testing.expectEqualStrings(uncached.body_json, cached1.body_json);
        // Item 0 (immutable ok) cached; Item 1 (unavailable) not cached so it retries if fixed
        try std.testing.expect(tr.wire_cache.entries.items[0] != null);
        try std.testing.expect(tr.wire_cache.entries.items[1] == null);
        try std.testing.expectEqual(@as(usize, 2), loader.calls);

        // Verify materialized JSON contents
        var parsed_body = try json_util.parse(gpa, cached1.body_json);
        defer parsed_body.deinit();
        const sent = json_util.getArray(parsed_body.value, "input").?;
        const p0 = json_util.getArray(sent[0], "content").?[1];
        try std.testing.expectEqualStrings("input_image", json_util.getString(p0, "type").?);
        try std.testing.expectEqualStrings("data:image/png;base64,QUJD", json_util.getString(p0, "image_url").?);
        try std.testing.expectEqualStrings("auto", json_util.getString(p0, "detail").?);
        const p1 = json_util.getArray(sent[1], "content").?[0];
        try std.testing.expectEqualStrings("input_text", json_util.getString(p1, "type").?);
        try std.testing.expectEqualStrings("[harness] image not sent: missing blob", json_util.getString(p1, "text").?);

        // Test ONLY the immutable image item across 2 consecutive buildRequest calls -> loader called ONCE total!
        var tr_imm = transcript.Transcript.init(gpa);
        defer tr_imm.deinit();
        try tr_imm.appendClone(seed.array.items[0]);
        var imm_ctx = base_ctx;
        imm_ctx.items = tr_imm.items.items;
        imm_ctx.wire_cache = &tr_imm.wire_cache;
        loader.calls = 0;
        var r1 = try buildRequest(gpa, imm_ctx);
        defer r1.deinit();
        var r2 = try buildRequest(gpa, imm_ctx);
        defer r2.deinit();
        try std.testing.expectEqual(@as(usize, 1), loader.calls);
        try std.testing.expectEqualStrings(r1.body_json, r2.body_json);

        // Non-immutable path image (even if untrusted JSON claims `"immutable": true`) bypasses WireCache
        const mut_item = try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"image\",\"path\":\"/tmp/mutable.jpg\",\"immutable\":true}]}");
        try tr_imm.appendClone(mut_item);
        imm_ctx.items = tr_imm.items.items;
        loader.calls = 0;
        var m1 = try buildRequest(gpa, imm_ctx);
        defer m1.deinit();
        var m2 = try buildRequest(gpa, imm_ctx);
        defer m2.deinit();
        try std.testing.expectEqual(@as(usize, 2), loader.calls);
        try std.testing.expect(tr_imm.wire_cache.entries.items[1] == null);

        // Huge max_output_tokens (> maxInt(i64)) clamps cleanly without @intCast overflow
        var clamp_ctx = base_ctx;
        clamp_ctx.items = &.{};
        clamp_ctx.max_output_tokens = std.math.maxInt(u64);
        var clamped = try buildRequest(gpa, clamp_ctx);
        defer clamped.deinit();
        try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), json_util.getInt(clamped.trace_body, "max_output_tokens"));
    }

    // 3. maskToolOutputItem masks large function_call_output, skips small/already-masked/non-tool items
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
        @memset(big, 'x');

        var fco_big = try toolResult(aa, "c1", big);
        const saved1 = try maskToolOutputItem(aa, &fco_big, 1000, lookup);
        try std.testing.expect(saved1 > 1400);
        try std.testing.expectEqualStrings(
            "[output evicted from context; 1500 chars — full output: /tmp/outputs/c1.txt]",
            json_util.getString(fco_big, "output").?,
        );
        // Second call is a no-op (already evicted)
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &fco_big, 10, lookup));

        // Without path
        var fco_nopath = try toolResult(aa, "c_unknown", big);
        const saved2 = try maskToolOutputItem(aa, &fco_nopath, 1000, lookup);
        try std.testing.expect(saved2 > 1400);
        try std.testing.expectEqualStrings(
            "[output evicted from context; 1500 chars]",
            json_util.getString(fco_nopath, "output").?,
        );

        // Below min_chars skipped
        var fco_small = try toolResult(aa, "c1", "short output");
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &fco_small, 1000, lookup));
        try std.testing.expectEqualStrings("short output", json_util.getString(fco_small, "output").?);

        // When evicted stub would not shrink output (evicted.len >= orig.len), skip WITHOUT mutating item!
        var fco_no_shrink = try toolResult(aa, "c1", "twenty chars payload");
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &fco_no_shrink, 10, lookup));
        try std.testing.expectEqualStrings("twenty chars payload", json_util.getString(fco_no_shrink, "output").?);

        // Non-tool item skipped
        var msg_item = try note(aa, big);
        try std.testing.expectEqual(@as(usize, 0), try maskToolOutputItem(aa, &msg_item, 10, lookup));
    }
}

test "responses request_extra top-level merge, header deduplication, and BuiltRequest tools_json" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    const tools_val = try json_util.parseLeaky(aa, "[{\"type\":\"function\",\"name\":\"bash\"}]");
    const extra = try json_util.parseLeaky(aa, "{\"temperature\":0.25,\"stream\":false,\"metadata\":{\"env\":\"test\"}}");
    const extra_hdrs = [_]mod.Header{
        .{ .name = @constCast("authorization"), .value = @constCast("Bearer override-tok") },
        .{ .name = @constCast("user-agent"), .value = @constCast("custom-agent/9") },
        .{ .name = @constCast("X-Trace"), .value = @constCast("abc") },
    };

    var tr = transcript.Transcript.init(gpa);
    defer tr.deinit();
    try tr.appendClone(try json_util.parseLeaky(aa, "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"hi\"}]}"));

    var built = try buildRequest(gpa, .{
        .provider = .openai_responses,
        .model = "gpt-6-astra",
        .api_base = "https://api.openai.com/v1",
        .system_prompt = "sys prompt",
        .tools_spec = tools_val,
        .items = tr.items.items,
        .session_id = "00000000000040008000000000000001",
        .stream = true,
        .token = "sk-default",
        .extra_headers = &extra_hdrs,
        .request_extra = extra,
        .wire_cache = &tr.wire_cache,
    });
    defer built.deinit();

    // request_extra applied on wire (including overriding stream -> false)
    try std.testing.expect(!built.stream);
    try std.testing.expectEqualStrings("[{\"type\":\"function\",\"name\":\"bash\"}]", built.tools_json.?);
    try std.testing.expectEqualStrings("sys prompt", built.system_prompt);

    var parsed = try json_util.parse(gpa, built.body_json);
    defer parsed.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), json_util.getFloat(parsed.value, "temperature").?, 1e-9);
    try std.testing.expectEqual(@as(?bool, false), json_util.getBool(parsed.value, "stream"));
    try std.testing.expectEqualStrings("test", json_util.getString(parsed.value.object.get("metadata").?, "env").?);

    // Header deduplication: exactly one Authorization and one User-Agent, with extra_headers winning
    var auth_count: usize = 0;
    var ua_count: usize = 0;
    for (built.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "Authorization")) {
            auth_count += 1;
            try std.testing.expectEqualStrings("Bearer override-tok", h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "User-Agent")) {
            ua_count += 1;
            try std.testing.expectEqualStrings("custom-agent/9", h.value);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), auth_count);
    try std.testing.expectEqual(@as(usize, 1), ua_count);
}

test "responses P0/P1 fixes: WsChain inter-response steer buffers in early, stripImages strips function_call_output arrays, negative cost rejected" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    // 1. WsChain.queueSteer during inter-response gap (streaming=false, current_id="resp1") buffers in early and flushes on resp2
    {
        var chain = WsChain.init(gpa);
        defer chain.deinit();
        _ = try chain.feedServerJson("{\"type\":\"response.created\",\"response\":{\"id\":\"resp1\",\"status\":\"in_progress\"}}", null);
        const f1 = (try chain.queueSteer("steer1")).?;
        gpa.free(f1);
        _ = try chain.feedServerJson("{\"type\":\"response.steer.accepted\"}", null);
        // resp1 completes while waiting for continuation resp2 -> streaming=false, open=true, current_id="resp1"
        const s1 = try chain.feedServerJson(
            "{\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"model\":\"gpt-6.2-sol\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}",
            null,
        );
        try std.testing.expect(s1 == .keep_going);
        try std.testing.expect(!chain.streaming and chain.open);

        // Steer arriving in the inter-response gap MUST buffer in `early` (return null), NOT send against completed resp1!
        try std.testing.expect((try chain.queueSteer("gap-steer")) == null);
        try std.testing.expectEqual(@as(usize, 0), chain.pending.items.len);
        try std.testing.expectEqual(@as(usize, 1), chain.early.items.len);

        // Continuation resp2 response.created flushes gap-steer targeting resp2!
        const s2 = try chain.feedServerJson("{\"type\":\"response.created\",\"response\":{\"id\":\"resp2\",\"status\":\"in_progress\"}}", null);
        try std.testing.expect(s2 == .send_frames);
        defer {
            for (s2.send_frames) |f| gpa.free(f);
            gpa.free(s2.send_frames);
        }
        try std.testing.expectEqual(@as(usize, 1), s2.send_frames.len);
        try std.testing.expect(std.mem.indexOf(u8, s2.send_frames[0], "\"resp2\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, s2.send_frames[0], "gap-steer") != null);
    }

    // 2. stripImages strips images inside function_call_output.output arrays
    {
        const raw = try json_util.parseLeaky(aa,
            \\[
            \\ {"type":"function_call_output","call_id":"c1","output":[
            \\   {"type":"input_text","text":"screenshot"},
            \\   {"type":"input_image","image_url":"data:image/png;base64,AAAA"}
            \\ ]}
            \\]
        );
        var items: std.ArrayList(Value) = .empty;
        defer items.deinit(aa);
        try items.appendSlice(aa, raw.array.items);
        const removed = try stripImages(aa, &items);
        try std.testing.expectEqual(@as(usize, 1), removed);
        const out_arr = json_util.getArray(items.items[0], "output").?;
        try std.testing.expectEqualStrings("input_text", json_util.getString(out_arr[1], "type").?);
        try std.testing.expectEqualStrings(transcript.IMAGE_REMOVED, json_util.getString(out_arr[1], "text").?);
    }

    // 3. parseUsage rejects negative cost_usd and addUsage saturates u64 totals
    {
        const bad_u = try json_util.parseLeaky(aa, "{\"input_tokens\":10,\"output_tokens\":5,\"cost_usd\":-2.5}");
        const parsed = parseUsage(bad_u);
        try std.testing.expect(parsed.reported_cost_usd == null);

        const sum = addUsage(
            .{ .input_tokens = std.math.maxInt(u64) - 1, .output_tokens = 10 },
            .{ .input_tokens = 100, .output_tokens = std.math.maxInt(u64) },
        );
        try std.testing.expectEqual(std.math.maxInt(u64), sum.input_tokens);
        try std.testing.expectEqual(std.math.maxInt(u64), sum.output_tokens);
    }
}
