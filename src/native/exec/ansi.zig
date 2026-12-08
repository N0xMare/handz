const std = @import("std");
const Allocator = std.mem.Allocator;

/// Returns `true` if `input` contains an ASCII ESC (`0x1b`) byte.
pub fn hasAnsi(input: []const u8) bool {
    return std.mem.indexOfScalar(u8, input, 0x1b) != null;
}

/// Fast single-pass ANSI escape sequence stripper supporting:
/// - CSI sequences (`ESC [ <params> <intermediates> <final>`)
/// - OSC sequences (`ESC ] ... BEL` or `ESC ] ... ESC \`)
/// - DCS / SOS / PM / APC string sequences (`ESC P/X/^/_ ... ESC \`)
/// - 3-byte charset / G0-G3 designation sequences (`ESC ( X`, `ESC ) X`, etc.)
/// - 2-byte ESC sequences (`ESC <0x20..0x7E>`)
///
/// Fast-paths plain text with zero extra scanning via SIMD `indexOfScalar`.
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
        // CSI: ESC [ <parameter bytes 0x30..0x3F>* <intermediate bytes 0x20..0x2F>* <final byte 0x40..0x7E>
        '[' => {
            i += 1;
            while (i < input.len and input[i] >= 0x30 and input[i] <= 0x3f) : (i += 1) {}
            while (i < input.len and input[i] >= 0x20 and input[i] <= 0x2f) : (i += 1) {}
            if (i < input.len and input[i] >= 0x40 and input[i] <= 0x7e) {
                i += 1;
            }
            return i;
        },
        // OSC: ESC ] ... (BEL | ST)
        ']' => {
            i += 1;
            while (i < input.len) : (i += 1) {
                const ch = input[i];
                if (ch == 0x07) return i + 1;
                if (ch == 0x1b and i + 1 < input.len and input[i + 1] == '\\') return i + 2;
            }
            return input.len;
        },
        // DCS / SOS / PM / APC: ESC P/X/^/_ ... (ST | BEL)
        'P', 'X', '^', '_' => {
            i += 1;
            while (i < input.len) : (i += 1) {
                const ch = input[i];
                if (ch == 0x07) return i + 1;
                if (ch == 0x1b and i + 1 < input.len and input[i + 1] == '\\') return i + 2;
            }
            return input.len;
        },
        // 3-byte charset / DEC private sequences (e.g. ESC ( B, ESC # 8)
        '(', ')', '*', '+', '-', '.', '/', '#' => {
            i += 1;
            if (i < input.len) i += 1;
            return i;
        },
        // Standard 2-byte ESC sequence (e.g. ESC 7, ESC 8, ESC M, ESC c) or unknown control byte
        else => return if (lead >= 0x20 and lead <= 0x7e) i + 1 else i,
    }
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

    // Truncated sequences at EOF never panic or read out of bounds.
    const trunc1 = try stripAnsi(gpa, "abc\x1b");
    defer gpa.free(trunc1);
    try std.testing.expectEqualStrings("abc", trunc1);

    const trunc2 = try stripAnsi(gpa, "abc\x1b[31;1");
    defer gpa.free(trunc2);
    try std.testing.expectEqualStrings("abc", trunc2);

    const trunc3 = try stripAnsi(gpa, "abc\x1b]0;unterminated");
    defer gpa.free(trunc3);
    try std.testing.expectEqualStrings("abc", trunc3);
}
