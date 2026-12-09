const std = @import("std");
const Allocator = std.mem.Allocator;

pub const MAX_SSE_LINE_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_SSE_DATA_BYTES: usize = 32 * 1024 * 1024;

pub const ParseError = error{
    LineTooLong,
    DataTooLong,
};

pub const Event = struct {
    event: ?[]const u8,
    data: []const u8,
};

/// Chunk-safe incremental Server-Sent Events (SSE) parser.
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
    bom_state: enum(u2) { start, seen_ef, seen_ef_bb, done } = .start,
    max_line_bytes: usize = MAX_SSE_LINE_BYTES,
    max_data_bytes: usize = MAX_SSE_DATA_BYTES,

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
        self.bom_state = .start;
    }

    pub fn feed(
        self: *Parser,
        chunk: []const u8,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), Event) anyerror!void,
    ) !void {
        std.debug.assert(self.line_buf.items.len <= self.max_line_bytes);
        std.debug.assert(self.data_buf.items.len <= self.max_data_bytes);
        defer {
            std.debug.assert(self.line_buf.items.len <= self.max_line_bytes);
            std.debug.assert(self.data_buf.items.len <= self.max_data_bytes);
        }
        if (chunk.len == 0) return;

        var i: usize = 0;
        while (self.bom_state != .done and i < chunk.len) {
            const b = chunk[i];
            switch (self.bom_state) {
                .start => {
                    if (b == 0xEF) {
                        self.bom_state = .seen_ef;
                        i += 1;
                    } else {
                        self.bom_state = .done;
                    }
                },
                .seen_ef => {
                    if (b == 0xBB) {
                        self.bom_state = .seen_ef_bb;
                        i += 1;
                    } else {
                        self.bom_state = .done;
                        if (1 > self.max_line_bytes) {
                            self.reset();
                            return error.LineTooLong;
                        }
                        try self.line_buf.append(self.allocator, 0xEF);
                    }
                },
                .seen_ef_bb => {
                    if (b == 0xBF) {
                        self.bom_state = .done;
                        i += 1;
                    } else {
                        self.bom_state = .done;
                        if (2 > self.max_line_bytes) {
                            self.reset();
                            return error.LineTooLong;
                        }
                        try self.line_buf.appendSlice(self.allocator, &.{ 0xEF, 0xBB });
                    }
                },
                .done => unreachable,
            }
        }
        if (i >= chunk.len) return;

        if (self.pending_cr) {
            self.pending_cr = false;
            if (chunk[i] == '\n') {
                i += 1;
            }
        }
        while (i < chunk.len) {
            if (std.mem.indexOfAnyPos(u8, chunk, i, "\r\n")) |nl_pos| {
                const seg = chunk[i..nl_pos];
                const delim = chunk[nl_pos];
                if (self.line_buf.items.len == 0) {
                    if (seg.len > self.max_line_bytes) {
                        self.reset();
                        return error.LineTooLong;
                    }
                    try self.processLineSlice(seg, ctx, callback);
                } else {
                    if (seg.len > self.max_line_bytes - self.line_buf.items.len) {
                        self.reset();
                        return error.LineTooLong;
                    }
                    if (seg.len > 0) {
                        try self.line_buf.appendSlice(self.allocator, seg);
                    }
                    try self.processLine(ctx, callback);
                }
                if (delim == '\r') {
                    if (nl_pos + 1 < chunk.len) {
                        i = if (chunk[nl_pos + 1] == '\n') nl_pos + 2 else nl_pos + 1;
                    } else {
                        self.pending_cr = true;
                        i = chunk.len;
                    }
                } else {
                    i = nl_pos + 1;
                }
            } else {
                const tail = chunk[i..];
                if (tail.len > self.max_line_bytes - self.line_buf.items.len) {
                    self.reset();
                    return error.LineTooLong;
                }
                try self.line_buf.appendSlice(self.allocator, tail);
                break;
            }
        }
    }

    pub fn finish(
        self: *Parser,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), Event) anyerror!void,
    ) !void {
        std.debug.assert(self.line_buf.items.len <= self.max_line_bytes);
        std.debug.assert(self.data_buf.items.len <= self.max_data_bytes);
        defer {
            std.debug.assert(self.line_buf.items.len <= self.max_line_bytes);
            std.debug.assert(self.data_buf.items.len <= self.max_data_bytes);
        }
        switch (self.bom_state) {
            .seen_ef => {
                self.bom_state = .done;
                if (1 > self.max_line_bytes) {
                    self.reset();
                    return error.LineTooLong;
                }
                try self.line_buf.append(self.allocator, 0xEF);
            },
            .seen_ef_bb => {
                self.bom_state = .done;
                if (2 > self.max_line_bytes) {
                    self.reset();
                    return error.LineTooLong;
                }
                try self.line_buf.appendSlice(self.allocator, &.{ 0xEF, 0xBB });
            },
            .start, .done => {
                self.bom_state = .done;
            },
        }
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
        defer self.line_buf.clearRetainingCapacity();
        try self.processLineSlice(self.line_buf.items, ctx, callback);
    }

    fn processLineSlice(
        self: *Parser,
        line: []const u8,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), Event) anyerror!void,
    ) !void {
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
            const extra_nl: usize = if (self.has_data) 1 else 0;
            const avail = self.max_data_bytes - self.data_buf.items.len;
            if (extra_nl > avail or value.len > avail - extra_nl) {
                self.reset();
                return error.DataTooLong;
            }
            if (self.has_data) {
                try self.data_buf.append(self.allocator, '\n');
            }
            try self.data_buf.appendSlice(self.allocator, value);
            self.has_data = true;
            std.debug.assert(self.data_buf.items.len <= self.max_data_bytes);
        }
    }

    fn flushEvent(
        self: *Parser,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), Event) anyerror!void,
    ) !void {
        defer {
            self.event_name.clearRetainingCapacity();
            self.has_event_name = false;
            self.data_buf.clearRetainingCapacity();
            self.has_data = false;
            std.debug.assert(self.event_name.items.len == 0 and !self.has_event_name);
            std.debug.assert(self.data_buf.items.len == 0 and !self.has_data);
        }
        if (self.has_data) {
            const ev = Event{
                .event = if (self.has_event_name) self.event_name.items else null,
                .data = self.data_buf.items,
            };
            try callback(ctx, ev);
        }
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

    var col2 = Collector{ .alloc = gpa };
    defer {
        for (col2.items.items) |it| {
            if (it.event) |e| gpa.free(e);
            gpa.free(it.data);
        }
        col2.items.deinit(gpa);
    }
    p.reset();
    try p.feed(stream, &col2, Collector.onEvent);
    try p.finish(&col2, Collector.onEvent);
    try std.testing.expectEqual(@as(usize, 3), col2.items.items.len);
    try std.testing.expectEqualStrings("{\"delta\":\"he\"}", col2.items.items[0].data);
    try std.testing.expectEqualStrings("line1\nline2", col2.items.items[1].data);
    try std.testing.expectEqualStrings("[DONE]", col2.items.items[2].data);
}

test "sse parser enforces max_line_bytes and max_data_bytes bounds cleanly" {
    const gpa = std.testing.allocator;
    const Sink = struct {
        count: usize = 0,
        fn onEvent(self: *@This(), _: Event) !void {
            self.count += 1;
        }
    };
    var sink = Sink{};

    var p = Parser.init(gpa);
    defer p.deinit();
    p.max_line_bytes = 16;
    p.max_data_bytes = 24;

    try std.testing.expectError(error.LineTooLong, p.feed("data: 0123456789abcdef\n", &sink, Sink.onEvent));
    try p.feed("data: 12345", &sink, Sink.onEvent);
    try std.testing.expectError(error.LineTooLong, p.feed("67890abcdef", &sink, Sink.onEvent));

    try p.feed("data: 0123456789\n", &sink, Sink.onEvent);
    try p.feed("data: 0123456789\n", &sink, Sink.onEvent);
    try std.testing.expectError(error.DataTooLong, p.feed("data: 0123456789\n", &sink, Sink.onEvent));
    try std.testing.expectEqual(@as(usize, 0), sink.count);
}

test "sse parser preserves CRLF across 0-byte chunk, strips split leading UTF-8 BOM, and clears buffers on callback error" {
    const gpa = std.testing.allocator;
    const Rec = struct { event: ?[]u8, data: []u8 };
    const Col = struct {
        alloc: Allocator,
        fail_first: bool = false,
        items: std.ArrayList(Rec) = .empty,

        fn onEvent(self: *@This(), ev: Event) !void {
            if (self.fail_first) {
                self.fail_first = false;
                return error.CallbackBoom;
            }
            try self.items.append(self.alloc, .{
                .event = if (ev.event) |e| try self.alloc.dupe(u8, e) else null,
                .data = try self.alloc.dupe(u8, ev.data),
            });
        }

        fn deinit(self: *@This()) void {
            for (self.items.items) |it| {
                if (it.event) |e| self.alloc.free(e);
                self.alloc.free(it.data);
            }
            self.items.deinit(self.alloc);
        }
    };

    {
        var col = Col{ .alloc = gpa };
        defer col.deinit();
        var p = Parser.init(gpa);
        defer p.deinit();
        try p.feed("event: msg\r", &col, Col.onEvent);
        try p.feed("", &col, Col.onEvent);
        try p.feed("\ndata: hello\r", &col, Col.onEvent);
        try p.feed("", &col, Col.onEvent);
        try p.feed("\n\r\n", &col, Col.onEvent);
        try std.testing.expectEqual(@as(usize, 1), col.items.items.len);
        try std.testing.expectEqualStrings("msg", col.items.items[0].event.?);
        try std.testing.expectEqualStrings("hello", col.items.items[0].data);
    }

    {
        var col = Col{ .alloc = gpa };
        defer col.deinit();
        var p = Parser.init(gpa);
        defer p.deinit();
        const with_bom = "\xEF\xBB\xBFdata: bom_ok\n\n";
        for (with_bom) |b| {
            try p.feed(&.{b}, &col, Col.onEvent);
            try p.feed("", &col, Col.onEvent);
        }
        try std.testing.expectEqual(@as(usize, 1), col.items.items.len);
        try std.testing.expectEqualStrings("bom_ok", col.items.items[0].data);
    }

    {
        var col = Col{ .alloc = gpa, .fail_first = true };
        defer col.deinit();
        var p = Parser.init(gpa);
        defer p.deinit();
        try std.testing.expectError(error.CallbackBoom, p.feed("event: first\ndata: boom\n\n", &col, Col.onEvent));
        try p.feed("data: second\n\n", &col, Col.onEvent);
        try std.testing.expectEqual(@as(usize, 1), col.items.items.len);
        try std.testing.expect(col.items.items[0].event == null);
        try std.testing.expectEqualStrings("second", col.items.items[0].data);
    }
}

test "fuzz sse parser handles arbitrary byte chunks within bounds" {
    const Context = struct {
        fn seed(comptime data: []const u8) []const u8 {
            const encoded = comptime blk: {
                var out: [4 + data.len]u8 = undefined;
                std.mem.writeInt(u32, out[0..4], @intCast(data.len), .little);
                @memcpy(out[4..], data);
                break :blk out;
            };
            return &encoded;
        }

        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            const gpa = std.testing.allocator;
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];

            const Sink = struct {
                max_data: usize,
                fn onEvent(self: *@This(), ev: Event) !void {
                    try std.testing.expect(ev.data.len <= self.max_data);
                }
            };

            {
                var p = Parser.init(gpa);
                defer p.deinit();
                var sink = Sink{ .max_data = p.max_data_bytes };
                p.feed(input, &sink, Sink.onEvent) catch |err| switch (err) {
                    error.LineTooLong, error.DataTooLong => {},
                    else => return err,
                };
                p.finish(&sink, Sink.onEvent) catch |err| switch (err) {
                    error.LineTooLong, error.DataTooLong => {},
                    else => return err,
                };
                try std.testing.expect(p.line_buf.items.len <= p.max_line_bytes);
                try std.testing.expect(p.data_buf.items.len <= p.max_data_bytes);
            }

            {
                var p = Parser.init(gpa);
                defer p.deinit();
                p.max_line_bytes = 32;
                p.max_data_bytes = 64;
                var sink = Sink{ .max_data = p.max_data_bytes };
                const stride: usize = if (input.len > 0) 1 + (input[0] & 7) else 1;
                var pos: usize = 0;
                while (pos < input.len) {
                    const end = @min(pos + stride, input.len);
                    p.feed(input[pos..end], &sink, Sink.onEvent) catch |err| switch (err) {
                        error.LineTooLong, error.DataTooLong => {},
                        else => return err,
                    };
                    p.feed("", &sink, Sink.onEvent) catch |err| switch (err) {
                        error.LineTooLong, error.DataTooLong => {},
                        else => return err,
                    };
                    try std.testing.expect(p.line_buf.items.len <= p.max_line_bytes);
                    try std.testing.expect(p.data_buf.items.len <= p.max_data_bytes);
                    pos = end;
                }
                p.finish(&sink, Sink.onEvent) catch |err| switch (err) {
                    error.LineTooLong, error.DataTooLong => {},
                    else => return err,
                };
                try std.testing.expect(p.line_buf.items.len <= p.max_line_bytes);
                try std.testing.expect(p.data_buf.items.len <= p.max_data_bytes);
            }
        }
    };

    try std.testing.fuzz(Context{}, Context.testOne, .{
        .corpus = &.{
            Context.seed(""),
            Context.seed(": comment\r\nevent: msg\r\ndata: hello\r\ndata: world\r\n\r\n"),
            Context.seed("\xEF\xBB\xBFdata: bom\n\n"),
            Context.seed("\xEF\xBBnotbom\n"),
            Context.seed("data: 0123456789abcdefghijklmnopqrstuvwxyz0123456789\n\n"),
            Context.seed("data: 0123456789abcdef\ndata: 0123456789abcdef\ndata: 0123456789abcdef\ndata: 0123456789abcdef\n\n"),
            Context.seed("\r\r\n:\n:x\r\nevent\ndata\ndata:\r"),
        },
    });
}
