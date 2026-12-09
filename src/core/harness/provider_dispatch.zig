const std = @import("std");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const json_util = @import("../json_util.zig");
const transcript_mod = @import("../transcript.zig");
const pmod = @import("../providers/mod.zig");
const responses = @import("../providers/responses.zig");
const anthropic = @import("../providers/anthropic.zig");
const chat = @import("../providers/chat.zig");

pub const Value = json_util.Value;

pub const DisabledStream = struct {
    pub fn deinit(_: *@This()) void {}
};

pub const StreamUnion = union(enum) {
    none,
    responses: if (build_options.enable_responses) responses.StreamAssembler else DisabledStream,
    anthropic: if (build_options.enable_anthropic) anthropic.StreamAssembler else DisabledStream,
    chat: if (build_options.enable_chat) chat.StreamAssembler else DisabledStream,
    ws: if (build_options.enable_responses) responses.WsChain else DisabledStream,

    pub fn deinit(self: *StreamUnion) void {
        switch (self.*) {
            .none => {},
            .responses => |*s| if (comptime build_options.enable_responses) s.deinit(),
            .anthropic => |*s| if (comptime build_options.enable_anthropic) s.deinit(),
            .chat => |*s| if (comptime build_options.enable_chat) s.deinit(),
            .ws => |*w| if (comptime build_options.enable_responses) w.deinit(),
        }
        self.* = .none;
    }

    pub fn initStream(provider: pmod.ProviderKind, gpa: Allocator) !StreamUnion {
        return switch (provider) {
            .openai_responses => if (comptime build_options.enable_responses)
                .{ .responses = responses.StreamAssembler.init(gpa) }
            else
                return error.ProviderDisabled,
            .anthropic => if (comptime build_options.enable_anthropic)
                .{ .anthropic = anthropic.StreamAssembler.init(gpa) }
            else
                return error.ProviderDisabled,
            .openai_chat => if (comptime build_options.enable_chat)
                .{ .chat = chat.StreamAssembler.init(gpa, null) }
            else
                return error.ProviderDisabled,
        };
    }

    pub fn feedChunk(self: *StreamUnion, chunk: []const u8, cb: pmod.StreamCallback) anyerror!void {
        switch (self.*) {
            .responses => |*s| if (comptime build_options.enable_responses) try s.feed(chunk, cb),
            .anthropic => |*s| if (comptime build_options.enable_anthropic) try s.feed(chunk, cb),
            .chat => |*s| if (comptime build_options.enable_chat) {
                s.callback = cb;
                try s.feed(chunk);
            },
            else => {},
        }
    }

    pub fn finish(self: *StreamUnion, cb: pmod.StreamCallback) anyerror!?pmod.ModelResponse {
        return switch (self.*) {
            .responses => |*s| if (comptime build_options.enable_responses) try s.finish(cb) else null,
            .anthropic => |*s| if (comptime build_options.enable_anthropic) try s.finish(cb) else null,
            .chat => |*s| if (comptime build_options.enable_chat) blk: {
                s.callback = cb;
                break :blk try s.finish();
            } else null,
            else => null,
        };
    }

    pub fn takeFailureInfo(self: *StreamUnion) ?pmod.StreamFailureInfo {
        return switch (self.*) {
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
};

pub fn user(provider: pmod.ProviderKind, allocator: Allocator, parts: []const Value) !Value {
    return switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses) try responses.user(allocator, parts) else return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic) try anthropic.user(allocator, parts) else return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat) try chat.user(allocator, parts) else return error.ProviderDisabled,
    };
}

pub fn toolResult(provider: pmod.ProviderKind, allocator: Allocator, call_id: []const u8, output: []const u8) !Value {
    return switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses) try responses.toolResult(allocator, call_id, output) else return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic) try anthropic.toolResult(allocator, call_id, output) else return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat) try chat.toolResult(allocator, call_id, output) else return error.ProviderDisabled,
    };
}

/// Appends a tool result directly onto `tr.items`, coalescing consecutive Anthropic `tool_result`
/// blocks into a single `user` message and invalidating the mutated trailing transcript slot
/// (`raw_items`, `item_chars`, `wire_cache`, and `append_only_count`).
pub fn appendToolResult(
    provider: pmod.ProviderKind,
    tr: *transcript_mod.Transcript,
    call_id: []const u8,
    output: []const u8,
    is_error: bool,
) !void {
    const aa = tr.allocator();
    const prev_len = tr.items.items.len;
    switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            try tr.appendOwned(try responses.toolResult(aa, call_id, output))
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic) {
            try anthropic.appendToolResult(aa, &tr.items, call_id, output, is_error);
            if (tr.items.items.len > prev_len) {
                if (tr.append_only_count == prev_len) {
                    tr.append_only_count = tr.items.items.len;
                }
                tr.generation +%= 1;
            } else if (prev_len > 0) {
                tr.invalidateItem(prev_len - 1);
            }
            tr.assertValidItems();
        } else return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            try tr.appendOwned(try chat.toolResult(aa, call_id, output))
        else
            return error.ProviderDisabled,
    }
}

pub fn digest(provider: pmod.ProviderKind, gpa: Allocator, resp: *const pmod.ModelResponse, keep_reasoning: bool) !pmod.DigestResult {
    return switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses) try responses.digest(gpa, resp, keep_reasoning) else return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic) try anthropic.digest(gpa, resp, keep_reasoning) else return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat) try chat.digest(gpa, resp, keep_reasoning) else return error.ProviderDisabled,
    };
}

pub fn openCalls(provider: pmod.ProviderKind, allocator: Allocator, items: []const Value) ![][]u8 {
    return switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses) try responses.openCalls(allocator, items) else return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic) try anthropic.openCalls(allocator, items) else return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat) try chat.openCalls(allocator, items) else return error.ProviderDisabled,
    };
}

pub fn buildRequest(provider: pmod.ProviderKind, gpa: Allocator, req_ctx: pmod.RequestContext) !pmod.BuiltRequest {
    return switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            try responses.buildRequest(gpa, req_ctx)
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            try anthropic.buildRequest(gpa, req_ctx)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            try chat.buildRequest(gpa, req_ctx)
        else
            return error.ProviderDisabled,
    };
}

/// Converts and stringifies `tools_spec` into the provider's wire JSON representation
/// (allocated on `out_alloc`; temporary conversion DOM freed via `scratch_gpa`).
pub fn serializeTools(
    provider: pmod.ProviderKind,
    scratch_gpa: Allocator,
    out_alloc: Allocator,
    tools_spec: Value,
) ![]u8 {
    return switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            try json_util.stringify(out_alloc, tools_spec)
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic) blk: {
            var tmp = std.heap.ArenaAllocator.init(scratch_gpa);
            defer tmp.deinit();
            const converted = try anthropic.convertTools(tmp.allocator(), tools_spec);
            break :blk try json_util.stringify(out_alloc, converted);
        } else return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat) blk: {
            var tmp = std.heap.ArenaAllocator.init(scratch_gpa);
            defer tmp.deinit();
            const converted = try chat.convertTools(tmp.allocator(), tools_spec);
            break :blk try json_util.stringify(out_alloc, Value{ .array = converted });
        } else return error.ProviderDisabled,
    };
}

pub const ParseStreamError = pmod.StreamError || error{ProviderDisabled};

pub fn parseNonStreamJson(
    provider: pmod.ProviderKind,
    gpa: Allocator,
    body: []const u8,
    fail_info: *?pmod.StreamFailureInfo,
) ParseStreamError!pmod.ModelResponse {
    return switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            responses.parseNonStreamJson(gpa, body, fail_info)
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            anthropic.parseNonStreamJson(gpa, body, fail_info)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            chat.parseNonStreamJson(gpa, body, fail_info)
        else
            return error.ProviderDisabled,
    };
}

/// Appends or merges a harness note directly on `tr.items` in-place (zero transcript array copies).
pub fn addNote(
    provider: pmod.ProviderKind,
    tr: *transcript_mod.Transcript,
    model: []const u8,
    text: []const u8,
) !void {
    const aa = tr.allocator();
    const prev_len = tr.items.items.len;
    switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            try responses.addNote(aa, &tr.items, text)
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            try anthropic.addNote(aa, &tr.items, model, text)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            try chat.addNote(aa, &tr.items, text)
        else
            return error.ProviderDisabled,
    }
    if (tr.items.items.len > prev_len) {
        if (tr.append_only_count == prev_len) {
            tr.append_only_count = tr.items.items.len;
        }
        tr.generation +%= 1;
    } else if (prev_len > 0) {
        if (tr.items.items.len == prev_len) {
            tr.invalidateItem(prev_len - 1);
        } else {
            tr.invalidateFrom(tr.items.items.len);
        }
    }
    tr.assertValidItems();
}

/// Pairs unanswered tool calls directly on `tr.items` in-place (zero-copy when already paired).
pub fn pairCalls(provider: pmod.ProviderKind, tr: *transcript_mod.Transcript, text: []const u8) !usize {
    const aa = tr.allocator();
    const added = switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            try responses.pairCalls(aa, &tr.items, text)
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            try anthropic.pairCalls(aa, &tr.items, text)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            try chat.pairCalls(aa, &tr.items, text)
        else
            return error.ProviderDisabled,
    };
    if (added > 0) tr.invalidateCache();
    tr.assertValidItems();
    return added;
}

/// Strips image parts directly on `tr.items` in-place.
pub fn stripImages(provider: pmod.ProviderKind, tr: *transcript_mod.Transcript) !usize {
    const aa = tr.allocator();
    const removed = switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            try responses.stripImages(aa, &tr.items)
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            try anthropic.stripImages(aa, &tr.items)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            try chat.stripImages(aa, &tr.items)
        else
            return error.ProviderDisabled,
    };
    if (removed > 0) {
        tr.invalidateCache();
        try tr.compactArena();
    }
    tr.assertValidItems();
    return removed;
}

/// Strips reasoning items/blocks/fields directly on `tr.items` in-place.
pub fn stripReasoning(provider: pmod.ProviderKind, tr: *transcript_mod.Transcript) error{ProviderDisabled}!usize {
    const removed = switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            responses.stripReasoning(&tr.items)
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            anthropic.stripReasoning(&tr.items)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            chat.stripReasoning(&tr.items)
        else
            return error.ProviderDisabled,
    };
    if (removed > 0) {
        tr.invalidateCache();
        tr.compactArena() catch {};
    }
    tr.assertValidItems();
    return removed;
}
