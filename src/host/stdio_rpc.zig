//! Bounded NDJSON stdio reader and mutex-serialized line writer shared by
//! `hz rpc` (`rpc.zig`) and `hz mcp-serve` (`mcp_serve.zig`).

const std = @import("std");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Default maximum NDJSON line length (16 MiB), bounding memory on malformed or hostile stdin.
pub const MAX_LINE_BYTES: usize = 16 * 1024 * 1024;

pub const ReadLineResult = union(enum) {
    /// Complete line with trailing `\n` (and optional preceding `\r`) stripped.
    /// Slice borrows from caller's `buf` until the next `readLineBounded` call.
    line: []const u8,
    /// Clean end-of-stream with no unread bytes remaining.
    eof,
    /// Line exceeded `max_bytes`; all remaining bytes through `\n` (or EOF) were drained
    /// cleanly so framing remains aligned for the next line.
    too_long,
};

pub const ReadLineError = error{
    ReadFailed,
    OutOfMemory,
};

/// Reads one bounded `\n`-delimited line from `reader` into `buf` (cleared on entry),
/// stripping a trailing `\r` in CRLF sequences.
///
/// Lines exceeding `max_bytes` are rejected without unbounded allocation: all bytes up to
/// and including the terminating `\n` (or EOF) are drained and `.too_long` is returned so
/// subsequent calls stay framed on the next line.
pub fn readLineBounded(
    allocator: Allocator,
    reader: *Io.Reader,
    buf: *std.ArrayList(u8),
    max_bytes: usize,
) ReadLineError!ReadLineResult {
    buf.clearRetainingCapacity();

    var oversized = false;
    var saw_any = false;

    while (true) {
        const avail = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                if (oversized or buf.items.len > max_bytes) {
                    buf.clearRetainingCapacity();
                    return .too_long;
                }
                if (!saw_any) return .eof;
                return .{ .line = buf.items };
            },
            error.ReadFailed => return error.ReadFailed,
        };
        saw_any = true;

        if (std.mem.indexOfScalar(u8, avail, '\n')) |nl| {
            const seg_raw = avail[0..nl];
            if (!oversized) {
                var seg = seg_raw;
                if (seg.len > 0 and seg[seg.len - 1] == '\r') {
                    seg = seg[0 .. seg.len - 1];
                } else if (seg.len == 0 and buf.items.len > 0 and buf.items[buf.items.len - 1] == '\r') {
                    buf.items.len -= 1;
                }

                if (buf.items.len > max_bytes or seg.len > max_bytes - buf.items.len) {
                    oversized = true;
                    buf.clearRetainingCapacity();
                } else if (seg.len > 0) {
                    try buf.appendSlice(allocator, seg);
                }
            }
            reader.toss(nl + 1);

            if (oversized) {
                buf.clearRetainingCapacity();
                return .too_long;
            }
            return .{ .line = buf.items };
        }

        if (!oversized) {
            if (buf.items.len <= max_bytes and avail.len <= max_bytes - buf.items.len) {
                try buf.appendSlice(allocator, avail);
            } else if (buf.items.len <= max_bytes and
                avail.len > 0 and
                avail[avail.len - 1] == '\r' and
                avail.len - 1 == max_bytes - buf.items.len)
            {
                // Preserve a single trailing '\r' at index `max_bytes` in case the next byte is '\n'.
                try buf.appendSlice(allocator, avail);
            } else {
                oversized = true;
                buf.clearRetainingCapacity();
            }
        }
        reader.toss(avail.len);
    }
}

/// Writes `json_line` followed by `'\n'` atomically under `mutex` to `file_opt`
/// (defaulting to `Io.File.stdout()` when `null`) and flushes immediately.
pub fn writeLineLocked(
    io: Io,
    mutex: *Io.Mutex,
    file_opt: ?Io.File,
    json_line: []const u8,
) !void {
    try mutex.lock(io);
    defer mutex.unlock(io);

    const f = file_opt orelse Io.File.stdout();
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(f, io, &buf);
    try w.interface.writeAll(json_line);
    try w.interface.writeByte('\n');
    try w.interface.flush();
}

/// Thread-safe NDJSON line writer supporting either an `Io.File` (defaulting to stdout)
/// or an in-memory `std.ArrayList(u8)` buffer for unit tests.
pub const LockedLineWriter = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    out_file: ?Io.File = null,
    mem_buf: ?*std.ArrayList(u8) = null,
    mem_alloc: ?Allocator = null,

    pub fn writeLine(self: *LockedLineWriter, json_line: []const u8) !void {
        if (self.mem_buf) |mb| {
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            const alloc = self.mem_alloc orelse return;
            try mb.appendSlice(alloc, json_line);
            try mb.append(alloc, '\n');
            return;
        }
        try writeLineLocked(self.io, &self.mutex, self.out_file, json_line);
    }

    pub fn writeLineBestEffort(self: *LockedLineWriter, json_line: []const u8) void {
        self.writeLine(json_line) catch {
            // Intentional: stdout/pipe peer may have closed during shutdown.
        };
    }
};

// =============================================================================
// Unit Tests
// =============================================================================

test "readLineBounded handles LF, CRLF, empty lines, trailing EOF line, and clean EOF" {
    const gpa = std.testing.allocator;
    const input = "{\"id\":1}\n{\"id\":2}\r\n\n\r\n{\"id\":3}";
    var r = Io.Reader.fixed(input);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    switch (try readLineBounded(gpa, &r, &buf, 64)) {
        .line => |s| try std.testing.expectEqualStrings("{\"id\":1}", s),
        else => return error.TestUnexpectedResult,
    }
    switch (try readLineBounded(gpa, &r, &buf, 64)) {
        .line => |s| try std.testing.expectEqualStrings("{\"id\":2}", s),
        else => return error.TestUnexpectedResult,
    }
    switch (try readLineBounded(gpa, &r, &buf, 64)) {
        .line => |s| try std.testing.expectEqualStrings("", s),
        else => return error.TestUnexpectedResult,
    }
    switch (try readLineBounded(gpa, &r, &buf, 64)) {
        .line => |s| try std.testing.expectEqualStrings("", s),
        else => return error.TestUnexpectedResult,
    }
    switch (try readLineBounded(gpa, &r, &buf, 64)) {
        .line => |s| try std.testing.expectEqualStrings("{\"id\":3}", s),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(ReadLineResult.eof, try readLineBounded(gpa, &r, &buf, 64));
    try std.testing.expectEqual(ReadLineResult.eof, try readLineBounded(gpa, &r, &buf, 64));
}

test "readLineBounded rejects oversized lines and recovers framing on subsequent lines" {
    const gpa = std.testing.allocator;
    const input =
        "12345678\r\n" ++
        "0123456789abcdef0123456789abcdef\n" ++
        "{\"ok\":1}\n" ++
        "oversized-at-eof-without-newline";
    var r = Io.Reader.fixed(input);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    // Exact 8-byte payload with CRLF passes.
    switch (try readLineBounded(gpa, &r, &buf, 8)) {
        .line => |s| try std.testing.expectEqualStrings("12345678", s),
        else => return error.TestUnexpectedResult,
    }
    // 32-byte line is drained through '\n' and reported as .too_long without unbounded growth.
    try std.testing.expectEqual(ReadLineResult.too_long, try readLineBounded(gpa, &r, &buf, 8));
    try std.testing.expectEqual(@as(usize, 0), buf.items.len);

    // Next line framing is completely intact.
    switch (try readLineBounded(gpa, &r, &buf, 8)) {
        .line => |s| try std.testing.expectEqualStrings("{\"ok\":1}", s),
        else => return error.TestUnexpectedResult,
    }

    // Oversized final line without trailing '\n' also returns .too_long, followed by .eof.
    try std.testing.expectEqual(ReadLineResult.too_long, try readLineBounded(gpa, &r, &buf, 8));
    try std.testing.expectEqual(ReadLineResult.eof, try readLineBounded(gpa, &r, &buf, 8));
}

test "readLineBounded handles multi-chunk split CRLF boundary and oversized drain over POSIX pipe" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    const native = @import("native");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const fds = try native.exec.process.createPipe(true, false);
    const rf: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const wf: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer rf.close(io);

    // Write across small pipe chunks (with a tiny 4-byte reader buffer!) to force splits
    // right between '\r' and '\n' and across an oversized line > 16 bytes.
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try payload.appendSlice(gpa, "abcdefgh\r\n"); // exact 8 bytes + CRLF split across 4-byte reads
    for (0..64) |_| try payload.append(gpa, 'Z'); // 64 bytes > 8
    try payload.appendSlice(gpa, "\r\n");
    try payload.appendSlice(gpa, "{\"ok\":2}\n");

    const WriterCtx = struct {
        io: Io,
        f: Io.File,
        data: []const u8,

        fn run(ctx: *@This()) void {
            defer ctx.f.close(ctx.io);
            ctx.f.writeStreamingAll(ctx.io, ctx.data) catch {};
        }
    };
    var wctx = WriterCtx{ .io = io, .f = wf, .data = payload.items };
    const th = try std.Thread.spawn(.{}, WriterCtx.run, .{&wctx});
    defer th.join();

    var small_buf: [4]u8 = undefined;
    var fr = rf.readerStreaming(io, &small_buf);
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    switch (try readLineBounded(gpa, &fr.interface, &line_buf, 8)) {
        .line => |s| try std.testing.expectEqualStrings("abcdefgh", s),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(ReadLineResult.too_long, try readLineBounded(gpa, &fr.interface, &line_buf, 8));
    switch (try readLineBounded(gpa, &fr.interface, &line_buf, 8)) {
        .line => |s| try std.testing.expectEqualStrings("{\"ok\":2}", s),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(ReadLineResult.eof, try readLineBounded(gpa, &fr.interface, &line_buf, 8));
}

test "writeLineLocked and LockedLineWriter serialize concurrent NDJSON writes cleanly" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    const native = @import("native");
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. In-memory LockedLineWriter
    {
        var mem: std.ArrayList(u8) = .empty;
        defer mem.deinit(gpa);
        var w = LockedLineWriter{ .io = io, .mem_buf = &mem, .mem_alloc = gpa };
        try w.writeLine("{\"a\":1}");
        w.writeLineBestEffort("{\"b\":2}");
        try std.testing.expectEqualStrings("{\"a\":1}\n{\"b\":2}\n", mem.items);
    }

    // 2. Concurrent writeLineLocked into a real POSIX pipe
    const fds = try native.exec.process.createPipe(true, false);
    const rf: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const wf: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer rf.close(io);

    var mutex: Io.Mutex = .init;

    const Worker = struct {
        io: Io,
        mutex: *Io.Mutex,
        f: Io.File,
        line: []const u8,

        fn run(ctx: *@This()) void {
            for (0..8) |_| {
                writeLineLocked(ctx.io, ctx.mutex, ctx.f, ctx.line) catch return;
            }
        }
    };

    var w1 = Worker{ .io = io, .mutex = &mutex, .f = wf, .line = "{\"worker\":1,\"payload\":\"aaaaaaaaaaaa\"}" };
    var w2 = Worker{ .io = io, .mutex = &mutex, .f = wf, .line = "{\"worker\":2,\"payload\":\"bbbbbbbbbbbb\"}" };
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{&w1});
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{&w2});
    t1.join();
    t2.join();
    wf.close(io);

    var rbuf: [1024]u8 = undefined;
    var fr = rf.readerStreaming(io, &rbuf);
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    var c1: usize = 0;
    var c2: usize = 0;
    while (true) {
        switch (try readLineBounded(gpa, &fr.interface, &line_buf, 1024)) {
            .line => |s| {
                if (std.mem.eql(u8, s, w1.line)) {
                    c1 += 1;
                } else if (std.mem.eql(u8, s, w2.line)) {
                    c2 += 1;
                } else {
                    return error.TestUnexpectedResult;
                }
            },
            .eof => break,
            .too_long => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(@as(usize, 8), c1);
    try std.testing.expectEqual(@as(usize, 8), c2);
}
