const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn hasAnsi(input: []const u8) bool {
    return std.mem.indexOfScalar(u8, input, 0x1b) != null;
}

/// Strips CSI, OSC, DCS/SOS/PM/APC, 3-byte charset, and 2-byte ESC sequences.
pub fn stripAnsi(allocator: Allocator, input: []const u8) ![]u8 {
    const first_esc = std.mem.indexOfScalar(u8, input, 0x1b) orelse {
        return allocator.dupe(u8, input);
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    var next_esc: ?usize = first_esc;
    while (next_esc) |esc_pos| {
        if (esc_pos > i) {
            try out.appendSlice(allocator, input[i..esc_pos]);
        }
        i = skipEscapeSequence(input, esc_pos);
        if (i >= input.len) break;
        next_esc = std.mem.indexOfScalarPos(u8, input, i, 0x1b);
    }
    if (i < input.len) {
        try out.appendSlice(allocator, input[i..]);
    }

    return out.toOwnedSlice(allocator);
}

fn skipEscapeSequence(input: []const u8, esc_pos: usize) usize {
    var i = esc_pos + 1;
    if (i >= input.len) return input.len;

    const lead = input[i];
    switch (lead) {
        '[' => {
            i += 1;
            while (i < input.len and input[i] >= 0x30 and input[i] <= 0x3f) : (i += 1) {}
            while (i < input.len and input[i] >= 0x20 and input[i] <= 0x2f) : (i += 1) {}
            if (i < input.len and input[i] >= 0x40 and input[i] <= 0x7e) {
                i += 1;
            }
            return i;
        },
        // Bound OSC/DCS/SOS/PM/APC to 4096 bytes and one line; unterminated sequences
        // skip only the 2-byte introducer so trailing stdout/errors are never swallowed.
        ']', 'P', 'X', '^', '_' => {
            const payload_start = esc_pos + 2;
            const scan_end = @min(input.len, payload_start +| 4096);
            i = payload_start;
            while (i < scan_end) : (i += 1) {
                const ch = input[i];
                if (ch == '\n') return payload_start;
                if (ch == 0x07) return i + 1;
                if (ch == 0x1b and i + 1 < input.len and input[i + 1] == '\\') return i + 2;
            }
            return payload_start;
        },
        '(', ')', '*', '+', '-', '.', '/', '#' => {
            i += 1;
            if (i < input.len) i += 1;
            return i;
        },
        else => return if (lead >= 0x20 and lead <= 0x7e) i + 1 else i,
    }
}

fn validUtf8MultiByteLen(bytes: []const u8, i: usize) ?usize {
    const b0 = bytes[i];
    if (b0 >= 0xC2 and b0 <= 0xDF) {
        if (i + 1 >= bytes.len) return null;
        return if ((bytes[i + 1] & 0xC0) == 0x80) 2 else null;
    }
    if (b0 >= 0xE0 and b0 <= 0xEF) {
        if (i + 2 >= bytes.len) return null;
        const b1 = bytes[i + 1];
        const b2 = bytes[i + 2];
        if ((b2 & 0xC0) != 0x80) return null;
        if (b0 == 0xE0) return if (b1 >= 0xA0 and b1 <= 0xBF) 3 else null;
        if (b0 == 0xED) return if (b1 >= 0x80 and b1 <= 0x9F) 3 else null;
        return if ((b1 & 0xC0) == 0x80) 3 else null;
    }
    if (b0 >= 0xF0 and b0 <= 0xF4) {
        if (i + 3 >= bytes.len) return null;
        const b1 = bytes[i + 1];
        const b2 = bytes[i + 2];
        const b3 = bytes[i + 3];
        if ((b2 & 0xC0) != 0x80 or (b3 & 0xC0) != 0x80) return null;
        if (b0 == 0xF0) return if (b1 >= 0x90 and b1 <= 0xBF) 4 else null;
        if (b0 == 0xF4) return if (b1 >= 0x80 and b1 <= 0x8F) 4 else null;
        return if ((b1 & 0xC0) == 0x80) 4 else null;
    }
    return null;
}

/// Samples up to 8 KiB: true on any NUL byte or >30% non-printable control / invalid UTF-8 bytes.
pub fn isBinaryOutput(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    const sample_len: usize = @min(bytes.len, 8192);
    const sample = bytes[0..sample_len];

    if (std.mem.indexOfScalar(u8, sample, 0x00) != null) return true;

    var bad: usize = 0;
    var i: usize = 0;
    while (i < sample_len) {
        const b = sample[i];
        if (b < 0x80) {
            if (b < 0x20 and b != '\t' and b != '\n' and b != '\r' and
                b != 0x1b and b != 0x07 and b != 0x08 and b != 0x0c)
            {
                bad += 1;
            }
            i += 1;
        } else if (validUtf8MultiByteLen(bytes, i)) |seq_len| {
            i += seq_len;
        } else {
            bad += 1;
            i += 1;
        }
    }

    return bad * 10 > sample_len * 3;
}

/// Normalizes CRLF (`\r\n` -> `\n`) and collapses bare `\r` progress-bar/spinner overwrites on each
/// line by retaining only the last non-empty `\r`-delimited segment.
pub fn collapseCarriageReturns(allocator: Allocator, input: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, input, '\r') == null) {
        return allocator.dupe(u8, input);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var pos: usize = 0;
    while (pos < input.len) {
        const nl_opt = std.mem.indexOfScalarPos(u8, input, pos, '\n');
        const line_end = nl_opt orelse input.len;
        const has_nl = nl_opt != null;

        var line = input[pos..line_end];
        if (has_nl and line.len > 0 and line[line.len - 1] == '\r') {
            line = line[0 .. line.len - 1];
        }

        if (std.mem.indexOfScalar(u8, line, '\r') != null) {
            var last_non_empty: []const u8 = "";
            var segs = std.mem.splitScalar(u8, line, '\r');
            while (segs.next()) |seg| {
                if (seg.len > 0) last_non_empty = seg;
            }
            try out.appendSlice(allocator, last_non_empty);
        } else {
            try out.appendSlice(allocator, line);
        }

        if (has_nl) {
            try out.append(allocator, '\n');
            pos = line_end + 1;
        } else {
            break;
        }
    }

    return out.toOwnedSlice(allocator);
}

pub fn utf8FloorBoundary(s: []const u8, idx: usize) usize {
    if (idx >= s.len) return s.len;
    var p = idx;
    while (p > 0 and (s[p] & 0xC0) == 0x80) : (p -= 1) {}
    std.debug.assert(p <= s.len);
    if (p > 0 and p < s.len) std.debug.assert((s[p] & 0xC0) != 0x80);
    return p;
}

pub fn utf8CeilBoundary(s: []const u8, idx: usize) usize {
    if (idx >= s.len) return s.len;
    var p = idx;
    while (p < s.len and (s[p] & 0xC0) == 0x80) : (p += 1) {}
    std.debug.assert(p <= s.len);
    if (p < s.len) std.debug.assert((s[p] & 0xC0) != 0x80);
    return p;
}

/// Tail-biased (25% head / 75% tail), line-aligned, UTF-8 safe truncation.
pub fn truncateTailBiased(
    allocator: Allocator,
    text: []const u8,
    limit: usize,
    full_path: ?[]const u8,
) ![]u8 {
    if (limit == 0 or text.len <= limit) {
        return allocator.dupe(u8, text);
    }

    const head_target = limit / 4;
    const tail_target = limit - head_target;

    var head_end = utf8FloorBoundary(text, head_target);
    if (!(head_end < text.len and text[head_end] == '\n')) {
        if (std.mem.lastIndexOfScalar(u8, text[0..head_end], '\n')) |last_nl| {
            if (last_nl >= head_target / 2) {
                head_end = last_nl;
            }
        }
    }

    var tail_start = utf8CeilBoundary(text, text.len - tail_target);
    if (tail_start > 0 and text[tail_start - 1] != '\n') {
        const search_end = @min(text.len, tail_start + tail_target / 2);
        if (std.mem.indexOfScalar(u8, text[tail_start..search_end], '\n')) |rel_nl| {
            tail_start = utf8CeilBoundary(text, tail_start + rel_nl + 1);
        }
    }

    if (head_end >= tail_start) {
        return allocator.dupe(u8, text);
    }

    std.debug.assert(head_end < tail_start and tail_start <= text.len);
    if (head_end > 0 and head_end < text.len) std.debug.assert((text[head_end] & 0xC0) != 0x80);
    if (tail_start < text.len) std.debug.assert((text[tail_start] & 0xC0) != 0x80);

    const removed = tail_start - head_end;
    if (full_path) |p| {
        return std.fmt.allocPrint(allocator, "{s}\n…[{d} chars truncated; full output: {s}]…\n{s}", .{
            text[0..head_end],
            removed,
            p,
            text[tail_start..],
        });
    }
    return std.fmt.allocPrint(allocator, "{s}\n…[{d} chars truncated]…\n{s}", .{
        text[0..head_end],
        removed,
        text[tail_start..],
    });
}

/// Binary guard -> ANSI strip before `\r` collapse (unless `raw_mode`) -> 25/75 tail-biased truncation.
pub fn sanitizeAndTruncate(
    allocator: Allocator,
    raw: []const u8,
    limit: usize,
    full_path: ?[]const u8,
    raw_mode: bool,
) ![]u8 {
    if (isBinaryOutput(raw)) {
        if (full_path) |p| {
            return std.fmt.allocPrint(allocator, "[binary output: {d} bytes; full output: {s}]", .{ raw.len, p });
        }
        return std.fmt.allocPrint(allocator, "[binary output: {d} bytes]", .{raw.len});
    }

    if (raw_mode) {
        return truncateTailBiased(allocator, raw, limit, full_path);
    }

    var owned_ansi: ?[]u8 = null;
    defer if (owned_ansi) |buf| allocator.free(buf);
    const after_ansi: []const u8 = if (hasAnsi(raw)) blk: {
        const cleaned = try stripAnsi(allocator, raw);
        owned_ansi = cleaned;
        break :blk cleaned;
    } else raw;

    var owned_cr: ?[]u8 = null;
    defer if (owned_cr) |buf| allocator.free(buf);
    const after_cr: []const u8 = if (std.mem.indexOfScalar(u8, after_ansi, '\r') != null) blk: {
        const collapsed = try collapseCarriageReturns(allocator, after_ansi);
        owned_cr = collapsed;
        break :blk collapsed;
    } else after_ansi;

    return truncateTailBiased(allocator, after_cr, limit, full_path);
}

test "stripAnsi plain text fast-path and CSI SGR/cursor codes" {
    const gpa = std.testing.allocator;

    const plain = try stripAnsi(gpa, "hello world 123\n");
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("hello world 123\n", plain);
    try std.testing.expect(!hasAnsi("hello world"));

    const sgr = "\x1b[1;31mERROR:\x1b[0m \x1b[38;2;10;20;30mrgb\x1b[0m \x1b[2K\x1b[1Gdone";
    try std.testing.expect(hasAnsi(sgr));
    const cleaned = try stripAnsi(gpa, sgr);
    defer gpa.free(cleaned);
    try std.testing.expectEqualStrings("ERROR: rgb done", cleaned);
}

test "stripAnsi OSC BEL, OSC ST hyperlinks, 2-byte ESC, charset, UTF-8, and truncated sequences" {
    const gpa = std.testing.allocator;

    const osc_bel = "\x1b]0;Window Title\x07ok";
    const c1 = try stripAnsi(gpa, osc_bel);
    defer gpa.free(c1);
    try std.testing.expectEqualStrings("ok", c1);

    const osc_st = "see \x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ café";
    const c2 = try stripAnsi(gpa, osc_st);
    defer gpa.free(c2);
    try std.testing.expectEqualStrings("see link café", c2);

    const two_byte = "\x1b7\x1bM\x1b(Bhello\x1b8";
    const c3 = try stripAnsi(gpa, two_byte);
    defer gpa.free(c3);
    try std.testing.expectEqualStrings("hello", c3);

    const dcs = "pre\x1bP1$r0m\x1b\\post";
    const c4 = try stripAnsi(gpa, dcs);
    defer gpa.free(c4);
    try std.testing.expectEqualStrings("prepost", c4);

    const trunc1 = try stripAnsi(gpa, "abc\x1b");
    defer gpa.free(trunc1);
    try std.testing.expectEqualStrings("abc", trunc1);

    const trunc2 = try stripAnsi(gpa, "abc\x1b[31;1");
    defer gpa.free(trunc2);
    try std.testing.expectEqualStrings("abc", trunc2);

    const trunc3 = try stripAnsi(gpa, "abc\x1b]0;unterminated");
    defer gpa.free(trunc3);
    try std.testing.expectEqualStrings("abc0;unterminated", trunc3);

    const unterminated_osc = try stripAnsi(gpa, "abc\x1b]0;unterminated\nREAL ERROR\n");
    defer gpa.free(unterminated_osc);
    try std.testing.expectEqualStrings("abc0;unterminated\nREAL ERROR\n", unterminated_osc);
    try std.testing.expect(std.mem.endsWith(u8, unterminated_osc, "REAL ERROR\n"));

    const unterminated_dcs = try stripAnsi(gpa, "pre\x1bPunterminated\nREAL ERROR\n");
    defer gpa.free(unterminated_dcs);
    try std.testing.expectEqualStrings("preunterminated\nREAL ERROR\n", unterminated_dcs);

    const long_body = try gpa.alloc(u8, 4100);
    defer gpa.free(long_body);
    @memset(long_body, 'a');
    const long_osc = try std.fmt.allocPrint(gpa, "x\x1b]{s}\x07tail", .{long_body});
    defer gpa.free(long_osc);
    const cleaned_long = try stripAnsi(gpa, long_osc);
    defer gpa.free(cleaned_long);
    try std.testing.expect(std.mem.startsWith(u8, cleaned_long, "xaaa"));
    try std.testing.expect(std.mem.endsWith(u8, cleaned_long, "\x07tail"));
}

test "isBinaryOutput detects NUL, PNG, WASM, and high control/invalid-UTF-8 ratios without false positives" {
    try std.testing.expect(!isBinaryOutput(""));
    try std.testing.expect(!isBinaryOutput("hello world\n\t\r\x1b[32mgreen\x1b[0m\x07\x08\x0c"));
    try std.testing.expect(!isBinaryOutput("日本語テスト café 🚀🔥✅\n"));

    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
    const wasm = "\x00asm\x01\x00\x00\x00";
    try std.testing.expect(isBinaryOutput(png));
    try std.testing.expect(isBinaryOutput(wasm));

    const bad_ratio = [_]u8{ 0x01, 0x02, 0xfe, 0xff, 'a', 'b', 'c', 'd', 'e', 'f' };
    try std.testing.expect(isBinaryOutput(&bad_ratio));

    const ok_ratio = [_]u8{ 0x01, 0x02, 0xff, 'a', 'b', 'c', 'd', 'e', 'f', 'g' };
    try std.testing.expect(!isBinaryOutput(&ok_ratio));

    const gpa = std.testing.allocator;
    const unit = "あ";
    const big_utf8 = try gpa.alloc(u8, unit.len * 3000);
    defer gpa.free(big_utf8);
    for (0..3000) |k| {
        @memcpy(big_utf8[k * 3 .. k * 3 + 3], unit);
    }
    try std.testing.expect(!isBinaryOutput(big_utf8));
}

test "collapseCarriageReturns preserves CRLF and collapses bare CR spinners" {
    const gpa = std.testing.allocator;

    const plain = try collapseCarriageReturns(gpa, "no cr here\nline 2");
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("no cr here\nline 2", plain);

    const spinner = try collapseCarriageReturns(gpa, "10%\r50%\r100%\n");
    defer gpa.free(spinner);
    try std.testing.expectEqualStrings("100%\n", spinner);

    const crlf = try collapseCarriageReturns(gpa, "line1\r\nline2\r\n");
    defer gpa.free(crlf);
    try std.testing.expectEqualStrings("line1\nline2\n", crlf);

    const trailing_cr = try collapseCarriageReturns(gpa, "downloading 99%\r");
    defer gpa.free(trailing_cr);
    try std.testing.expectEqualStrings("downloading 99%", trailing_cr);

    const mixed = try collapseCarriageReturns(gpa, "header\r\nstep 1\rstep 2\rstep 3\r\nfooter");
    defer gpa.free(mixed);
    try std.testing.expectEqualStrings("header\nstep 3\nfooter", mixed);

    const all_empty = try collapseCarriageReturns(gpa, "\r\r\n");
    defer gpa.free(all_empty);
    try std.testing.expectEqualStrings("\n", all_empty);
}

test "sanitizeAndTruncate combines binary guard, ANSI-before-CR hygiene, raw mode, and 25/75 truncation" {
    const gpa = std.testing.allocator;

    const wasm = "\x00asm\x01\x00\x00\x00";
    const bin_with = try sanitizeAndTruncate(gpa, wasm, 100, "/tmp/out.bin", false);
    defer gpa.free(bin_with);
    try std.testing.expectEqualStrings("[binary output: 8 bytes; full output: /tmp/out.bin]", bin_with);

    const bin_no = try sanitizeAndTruncate(gpa, wasm, 100, null, true);
    defer gpa.free(bin_no);
    try std.testing.expectEqualStrings("[binary output: 8 bytes]", bin_no);

    const ansi_cr = "\x1b[2K\r\x1b[33m10%\x1b[0m\x1b[2K\r\x1b[32m100% done\x1b[0m\x1b[2K\r\nnext\r\n";
    const cleaned = try sanitizeAndTruncate(gpa, ansi_cr, 1000, null, false);
    defer gpa.free(cleaned);
    try std.testing.expectEqualStrings("100% done\nnext\n", cleaned);

    const raw_keep = try sanitizeAndTruncate(gpa, "\x1b[31mhi\x1b[0m\r\n", 1000, null, true);
    defer gpa.free(raw_keep);
    try std.testing.expectEqualStrings("\x1b[31mhi\x1b[0m\r\n", raw_keep);
}

test "truncateTailBiased 25/75 line alignment, huge minified line fallback, and UTF-8 boundary safety" {
    const gpa = std.testing.allocator;

    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    for (0..40) |i| {
        try lines.print(gpa, "line-{d:0>2}: payload-text\n", .{i});
    }
    const truncated = try truncateTailBiased(gpa, lines.items, 200, "/tmp/full.log");
    defer gpa.free(truncated);

    const marker = "\n…[";
    const marker_pos = std.mem.indexOf(u8, truncated, marker).?;
    const head_part = truncated[0..marker_pos];
    const after_marker_end = std.mem.indexOf(u8, truncated, "]…\n").? + "]…\n".len;
    const tail_part = truncated[after_marker_end..];

    try std.testing.expect(std.mem.startsWith(u8, head_part, "line-00: payload-text"));
    try std.testing.expect(std.mem.endsWith(u8, head_part, "payload-text"));
    try std.testing.expect(std.mem.startsWith(u8, tail_part, "line-"));
    try std.testing.expect(std.mem.endsWith(u8, tail_part, "line-39: payload-text\n"));
    try std.testing.expect(tail_part.len > head_part.len * 2);
    try std.testing.expect(std.mem.indexOf(u8, truncated, "full output: /tmp/full.log") != null);

    const huge = try gpa.alloc(u8, 50_000);
    defer gpa.free(huge);
    @memset(huge, 'x');
    const huge_trunc = try truncateTailBiased(gpa, huge, 400, null);
    defer gpa.free(huge_trunc);
    try std.testing.expectEqualStrings(
        "…[49600 chars truncated]…",
        huge_trunc[101 .. 101 + "…[49600 chars truncated]…".len],
    );

    const emoji = "🔥";
    const emojis = try gpa.alloc(u8, emoji.len * 30);
    defer gpa.free(emojis);
    for (0..30) |k| @memcpy(emojis[k * 4 .. k * 4 + 4], emoji);
    const e_trunc = try truncateTailBiased(gpa, emojis, 22, null);
    defer gpa.free(e_trunc);
    try std.testing.expect(std.unicode.utf8ValidateSlice(e_trunc));
}

test "fuzz output sanitizeAndTruncate pipeline on arbitrary bytes" {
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

        fn seedRepeat(comptime data: []const u8, comptime n: usize) []const u8 {
            const raw = comptime blk: {
                var out: [data.len * n]u8 = undefined;
                for (0..n) |i| @memcpy(out[i * data.len ..][0..data.len], data);
                break :blk out;
            };
            return seed(&raw);
        }

        fn testOne(_: @This(), smith: *std.testing.Smith) anyerror!void {
            const gpa = std.testing.allocator;
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];

            const is_bin = isBinaryOutput(input);

            const stripped = try stripAnsi(gpa, input);
            defer gpa.free(stripped);

            const collapsed = try collapseCarriageReturns(gpa, stripped);
            defer gpa.free(collapsed);
            if (std.unicode.utf8ValidateSlice(stripped)) {
                try std.testing.expect(std.unicode.utf8ValidateSlice(collapsed));
            }

            for ([_]usize{ 0, 1, 16, 64 }) |limit| {
                const clean = try sanitizeAndTruncate(gpa, input, limit, "/tmp/out.log", false);
                defer gpa.free(clean);
                const raw = try sanitizeAndTruncate(gpa, input, limit, null, true);
                defer gpa.free(raw);

                if (is_bin) {
                    try std.testing.expect(std.mem.startsWith(u8, clean, "[binary output: "));
                    try std.testing.expect(std.unicode.utf8ValidateSlice(clean));
                    try std.testing.expect(std.unicode.utf8ValidateSlice(raw));
                } else {
                    if (std.unicode.utf8ValidateSlice(input)) {
                        try std.testing.expect(std.unicode.utf8ValidateSlice(raw));
                    }
                    if (std.unicode.utf8ValidateSlice(stripped)) {
                        try std.testing.expect(std.unicode.utf8ValidateSlice(clean));
                    }
                }
            }

            if (std.unicode.utf8ValidateSlice(input)) {
                const direct_cr = try collapseCarriageReturns(gpa, input);
                defer gpa.free(direct_cr);
                try std.testing.expect(std.unicode.utf8ValidateSlice(direct_cr));

                const direct_trunc = try truncateTailBiased(gpa, input, 24, "/tmp/out.log");
                defer gpa.free(direct_trunc);
                try std.testing.expect(std.unicode.utf8ValidateSlice(direct_trunc));
            }

            for ([_]usize{ 0, input.len / 4, input.len / 2, input.len }) |idx| {
                const fl = utf8FloorBoundary(input, idx);
                const cl = utf8CeilBoundary(input, idx);
                try std.testing.expect(fl <= idx and idx <= cl and cl <= input.len);
            }
        }
    };

    try std.testing.fuzz(Context{}, Context.testOne, .{
        .corpus = &.{
            Context.seed(""),
            Context.seed("\x00asm\x01\x00\x00\x00"),
            Context.seed("\x01\x02\xfe\xffabcdef"),
            Context.seed("\x1b[2K\r\x1b[33m10%\x1b[0m\r\x1b[32m100% done\x1b[0m\r\nnext\r\n"),
            Context.seed("pre\x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\ \x1bP1$r0m\x1b\\ \x1b(B\x1b7ok\x1b"),
            Context.seed("abc\x1b]0;unterminated\nREAL ERROR\n"),
            Context.seedRepeat("🔥日本語テスト🚀café\n", 8),
            Context.seed("\x80\x80\x80\x80\x80\x80\x80\x80"),
            Context.seed("a\x1b(\xff\xfe\r\n\x1b[999999;1;2;3"),
        },
    });
}
