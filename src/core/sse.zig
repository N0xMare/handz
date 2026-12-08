const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Event = struct {
    event: ?[]const u8,
    data: []const u8,
};

/// Chunk-safe incremental Server-Sent Events (SSE) parser matching FreeHand's `iter_sse`.
/// Handles arbitrary chunk boundaries, `\r\n` and `\n` line endings, `:comments`,
/// `event:` fields, multi-line `data:` concatenation, and EOF flush.
pub const Parser = struct {
    allocator: Allocator,
    line_buf: std.ArrayList(u8) = .empty,
    event_name: std.ArrayList(u8) = .empty,
    has_event_name: bool = false,
    data_buf: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    pending_cr: bool = false,

    pub fn init(allocator: Allocator) Parser {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Parser) void {
        self.line_buf.deinit(self.allocator);
        self.event_name.deinit(self.allocator);
        self.data_buf.deinit(self.allocator);
    }

    pub fn reset(self: *Parser) void {
        self.line_buf.clearRetainingCapacity();
        self.event_name.clearRetainingCapacity();
        self.has_event_name = false;
        self.data_buf.clearRetainingCapacity();
        self.has_data = false;
        self.pending_cr = false;
    }

    pub fn feed(
        self: *Parser,
        chunk: []const u8,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), Event) anyerror!void,
    ) !void {
        var i: usize = 0;
        if (self.pending_cr) {
            self.pending_cr = false;
            if (chunk.len > 0 and chunk[0] == '\n') {
                i = 1;
            }
        }
        while (i < chunk.len) : (i += 1) {
            const c = chunk[i];
            if (c == '\r') {
                try self.processLine(ctx, callback);
                if (i + 1 < chunk.len) {
                    if (chunk[i + 1] == '\n') i += 1;
                } else {
                    self.pending_cr = true;
                }
            } else if (c == '\n') {
                try self.processLine(ctx, callback);
            } else {
                try self.line_buf.append(self.allocator, c);
            }
        }
    }

    pub fn finish(
        self: *Parser,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), Event) anyerror!void,
    ) !void {
        if (self.line_buf.items.len > 0) {
            try self.processLine(ctx, callback);
        }
        try self.flushEvent(ctx, callback);
    }

    fn processLine(
        self: *Parser,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), Event) anyerror!void,
    ) !void {
        const line = self.line_buf.items;
        defer self.line_buf.clearRetainingCapacity();

        if (line.len == 0) {
            try self.flushEvent(ctx, callback);
            return;
        }
        if (line[0] == ':') return;

        var field: []const u8 = line;
        var value: []const u8 = "";
        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            field = line[0..colon];
            value = line[colon + 1 ..];
            if (value.len > 0 and value[0] == ' ') {
                value = value[1..];
            }
        }

        if (std.mem.eql(u8, field, "event")) {
            self.event_name.clearRetainingCapacity();
            try self.event_name.appendSlice(self.allocator, value);
            self.has_event_name = true;
        } else if (std.mem.eql(u8, field, "data")) {
            if (self.has_data) {
                try self.data_buf.append(self.allocator, '\n');
            }
            try self.data_buf.appendSlice(self.allocator, value);
            self.has_data = true;
        }
    }

    fn flushEvent(
        self: *Parser,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), Event) anyerror!void,
    ) !void {
        if (self.has_data) {
            const ev = Event{
                .event = if (self.has_event_name) self.event_name.items else null,
                .data = self.data_buf.items,
            };
            try callback(ctx, ev);
        }
        self.event_name.clearRetainingCapacity();
        self.has_event_name = false;
        self.data_buf.clearRetainingCapacity();
        self.has_data = false;
    }
};

test "sse parser handles split chunks, crlf, comments, multiline data, and eof flush" {
    const gpa = std.testing.allocator;
    const Record = struct {
        event: ?[]u8,
        data: []u8,
    };
    const Collector = struct {
        alloc: Allocator,
        items: std.ArrayList(Record) = .empty,

        fn onEvent(self: *@This(), ev: Event) !void {
            try self.items.append(self.alloc, .{
                .event = if (ev.event) |e| try self.alloc.dupe(u8, e) else null,
                .data = try self.alloc.dupe(u8, ev.data),
            });
        }
    };

    var col = Collector{ .alloc = gpa };
    defer {
        for (col.items.items) |it| {
            if (it.event) |e| gpa.free(e);
            gpa.free(it.data);
        }
        col.items.deinit(gpa);
    }

    var p = Parser.init(gpa);
    defer p.deinit();

    const stream =
        ": keepalive\r\n" ++
        "event: response.output_text.delta\r\n" ++
        "data: {\"delta\":\"he\"}\r\n" ++
        "\r\n" ++
        "data: line1\n" ++
        "data: line2\n\n" ++
        "data: [DONE]";

    // Feed 1 byte at a time to stress chunk boundaries and CRLF splitting.
    for (stream) |byte| {
        try p.feed(&.{byte}, &col, Collector.onEvent);
    }
    try p.finish(&col, Collector.onEvent);

    try std.testing.expectEqual(@as(usize, 3), col.items.items.len);
    try std.testing.expectEqualStrings("response.output_text.delta", col.items.items[0].event.?);
    try std.testing.expectEqualStrings("{\"delta\":\"he\"}", col.items.items[0].data);
    try std.testing.expect(col.items.items[1].event == null);
    try std.testing.expectEqualStrings("line1\nline2", col.items.items[1].data);
    try std.testing.expectEqualStrings("[DONE]", col.items.items[2].data);
}
