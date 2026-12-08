const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ansi = @import("ansi.zig");

const MAX_CMD_BYTES: usize = 4096;
const MAX_STAGE_TOKENS: usize = 16;
const MAX_NOFORK_RAW_BYTES: usize = 16 * 1024 * 1024;
const STREAM_CHUNK_BYTES: usize = 64 * 1024;

pub const NoForkOptions = struct {
    command: []const u8,
    cwd: []const u8,
    /// When `true`, `cwd` came directly from Bash's `$PWD` (preserving logical symlinks for `pwd`/`pwd -L`).
    /// When `false`, `pwd` resolves physical realpath to match fresh Bash startup `getcwd()`.
    cwd_is_logical: bool = false,
    /// When non-null and non-empty, writes `"$ <command>\n"` + full raw output to this file.
    output_file_path: ?[]const u8 = null,
    max_output_bytes: usize = 4_000_000,
    half_output_bytes: usize = 2_000_000,
    strip_ansi: bool = false,
};

pub const NoForkResult = struct {
    output: []u8,
    exit_code: i32,
    duration_s: f64,

    pub fn deinit(self: *NoForkResult, allocator: Allocator) void {
        allocator.free(self.output);
        self.output = &.{};
    }
};

pub const CommandKind = union(enum) {
    pwd: struct {
        physical: bool,
    },
    cat: struct {
        number_lines: bool,
        files: []const []const u8,
    },
    head: struct {
        lines: usize,
        file: []const u8,
    },
    tail: struct {
        lines: usize,
        file: []const u8,
    },
    wc_lines: struct {
        files: []const []const u8,
        show_filename: bool,
    },
    sed_range: struct {
        start_line: usize,
        end_line: usize,
        file: []const u8,
        number_lines: bool,
    },
    ls: struct {
        show_all: bool,
        dir_path: ?[]const u8,
    },
};

/// Stack-backed zero-allocation parsed representation of a Tier-1 read-only command.
pub const ParsedCommand = struct {
    unquoted_buf: [MAX_CMD_BYTES]u8 = undefined,
    stage0_tokens: [MAX_STAGE_TOKENS][]const u8 = undefined,
    stage1_tokens: [MAX_STAGE_TOKENS][]const u8 = undefined,
    kind: CommandKind = undefined,
};

/// Single-pass zero-allocation classifier + argv splitter.
/// Ironclad fail-open rule: returns `false` on ANY shell metacharacter, unclosed quote,
/// unsupported flag, >1 pipe, or non-whitelisted command/pipeline.
pub fn classify(command: []const u8, out: *ParsedCommand) bool {
    if (command.len == 0 or command.len > MAX_CMD_BYTES) return false;

    // 1. Ironclad single-pass metacharacter rejection.
    for (command) |c| {
        switch (c) {
            '>', '<', ';', '&', '$', '`', '*', '?', '[', ']', '(', ')', '{', '}', '~', '\\', '\n', '\r', '=', '#', 0 => return false,
            else => {},
        }
    }

    // 2. Single-pass quote-aware tokenizer with at most one unquoted '|'.
    var buf_pos: usize = 0;
    var s0_len: usize = 0;
    var s1_len: usize = 0;
    var saw_pipe = false;

    var in_quote: u8 = 0;
    var tok_active = false;
    var tok_start: usize = 0;

    for (command) |c| {
        if (in_quote != 0) {
            if (c == in_quote) {
                in_quote = 0;
            } else {
                // Reject literal '|' inside quotes too for maximum strictness.
                if (c == '|') return false;
                if (buf_pos >= out.unquoted_buf.len) return false;
                out.unquoted_buf[buf_pos] = c;
                buf_pos += 1;
            }
            continue;
        }

        switch (c) {
            '\'', '"' => {
                if (!tok_active) {
                    tok_active = true;
                    tok_start = buf_pos;
                }
                in_quote = c;
            },
            ' ', '\t' => {
                if (tok_active) {
                    if (!pushToken(out, saw_pipe, &s0_len, &s1_len, out.unquoted_buf[tok_start..buf_pos])) return false;
                    tok_active = false;
                }
            },
            '|' => {
                if (tok_active) {
                    if (!pushToken(out, saw_pipe, &s0_len, &s1_len, out.unquoted_buf[tok_start..buf_pos])) return false;
                    tok_active = false;
                }
                if (saw_pipe or s0_len == 0) return false;
                saw_pipe = true;
            },
            else => {
                if (!tok_active) {
                    tok_active = true;
                    tok_start = buf_pos;
                }
                if (buf_pos >= out.unquoted_buf.len) return false;
                out.unquoted_buf[buf_pos] = c;
                buf_pos += 1;
            },
        }
    }

    if (in_quote != 0) return false;
    if (tok_active) {
        if (!pushToken(out, saw_pipe, &s0_len, &s1_len, out.unquoted_buf[tok_start..buf_pos])) return false;
    }

    if (s0_len == 0) return false;
    const s0 = out.stage0_tokens[0..s0_len];

    if (saw_pipe) {
        if (s1_len == 0) return false;
        const s1 = out.stage1_tokens[0..s1_len];
        out.kind = classifyPipeline(s0, s1) orelse return false;
        return true;
    }

    out.kind = classifySingle(s0) orelse return false;
    return true;
}

fn pushToken(
    out: *ParsedCommand,
    saw_pipe: bool,
    s0_len: *usize,
    s1_len: *usize,
    tok: []const u8,
) bool {
    if (!saw_pipe) {
        if (s0_len.* >= MAX_STAGE_TOKENS) return false;
        out.stage0_tokens[s0_len.*] = tok;
        s0_len.* += 1;
    } else {
        if (s1_len.* >= MAX_STAGE_TOKENS) return false;
        out.stage1_tokens[s1_len.*] = tok;
        s1_len.* += 1;
    }
    return true;
}

fn classifySingle(argv: []const []const u8) ?CommandKind {
    const cmd = argv[0];
    if (std.mem.eql(u8, cmd, "pwd")) {
        if (argv.len == 1) return .{ .pwd = .{ .physical = false } };
        if (argv.len == 2) {
            if (std.mem.eql(u8, argv[1], "-L")) return .{ .pwd = .{ .physical = false } };
            if (std.mem.eql(u8, argv[1], "-P")) return .{ .pwd = .{ .physical = true } };
        }
        return null;
    }

    if (std.mem.eql(u8, cmd, "cat")) {
        if (argv.len < 2) return null;
        var number_lines = false;
        var file_start: usize = 1;
        if (std.mem.eql(u8, argv[1], "-n")) {
            number_lines = true;
            file_start = 2;
        }
        if (file_start >= argv.len) return null;
        for (argv[file_start..]) |f| {
            if (!isSafePathArg(f)) return null;
        }
        return .{ .cat = .{ .number_lines = number_lines, .files = argv[file_start..] } };
    }

    if (std.mem.eql(u8, cmd, "head")) {
        const parsed = parseHeadOrTail(argv, true) orelse return null;
        return .{ .head = .{ .lines = parsed.lines, .file = parsed.file.? } };
    }

    if (std.mem.eql(u8, cmd, "tail")) {
        const parsed = parseHeadOrTail(argv, true) orelse return null;
        return .{ .tail = .{ .lines = parsed.lines, .file = parsed.file.? } };
    }

    if (std.mem.eql(u8, cmd, "wc")) {
        if (argv.len < 3) return null;
        if (!std.mem.eql(u8, argv[1], "-l")) return null;
        for (argv[2..]) |f| {
            if (!isSafePathArg(f)) return null;
        }
        return .{ .wc_lines = .{ .files = argv[2..], .show_filename = true } };
    }

    if (std.mem.eql(u8, cmd, "sed")) {
        if (argv.len != 4) return null;
        if (!std.mem.eql(u8, argv[1], "-n")) return null;
        const range = parseSedRangeExpr(argv[2]) orelse return null;
        if (!isSafePathArg(argv[3])) return null;
        return .{ .sed_range = .{
            .start_line = range.start,
            .end_line = range.end,
            .file = argv[3],
            .number_lines = false,
        } };
    }

    if (std.mem.eql(u8, cmd, "ls")) {
        var show_all = false;
        var dir_path: ?[]const u8 = null;
        for (argv[1..]) |arg| {
            if (arg.len == 0) return null;
            if (arg[0] == '-') {
                if (dir_path != null) return null;
                if (std.mem.eql(u8, arg, "-1")) {
                    // 1 entry per line (already default when non-tty)
                } else if (std.mem.eql(u8, arg, "-a") or std.mem.eql(u8, arg, "-1a") or std.mem.eql(u8, arg, "-a1")) {
                    show_all = true;
                } else {
                    return null;
                }
            } else {
                if (dir_path != null) return null;
                dir_path = arg;
            }
        }
        return .{ .ls = .{ .show_all = show_all, .dir_path = dir_path } };
    }

    return null;
}

fn classifyPipeline(s0: []const []const u8, s1: []const []const u8) ?CommandKind {
    // 1. `nl -ba <file> | sed -n '<A>,<B>p'` or `nl -ba <file> | sed -n '<A>p'`
    if (s0.len == 3 and std.mem.eql(u8, s0[0], "nl") and std.mem.eql(u8, s0[1], "-ba") and isSafePathArg(s0[2])) {
        if (s1.len == 3 and std.mem.eql(u8, s1[0], "sed") and std.mem.eql(u8, s1[1], "-n")) {
            const range = parseSedRangeExpr(s1[2]) orelse return null;
            return .{ .sed_range = .{
                .start_line = range.start,
                .end_line = range.end,
                .file = s0[2],
                .number_lines = true,
            } };
        }
        return null;
    }

    // 2. `cat -n <file> | sed -n '<A>,<B>p'` or `cat -n <file> | sed -n '<A>p'`
    if (s0.len == 3 and std.mem.eql(u8, s0[0], "cat") and std.mem.eql(u8, s0[1], "-n") and isSafePathArg(s0[2])) {
        if (s1.len == 3 and std.mem.eql(u8, s1[0], "sed") and std.mem.eql(u8, s1[1], "-n")) {
            const range = parseSedRangeExpr(s1[2]) orelse return null;
            return .{ .sed_range = .{
                .start_line = range.start,
                .end_line = range.end,
                .file = s0[2],
                .number_lines = true,
            } };
        }
        return null;
    }

    // 3. `cat <file> | head ...`, `cat <file> | tail ...`, `cat <file> | wc -l`
    if (s0.len == 2 and std.mem.eql(u8, s0[0], "cat") and isSafePathArg(s0[1])) {
        const file = s0[1];
        if (std.mem.eql(u8, s1[0], "head")) {
            const parsed = parseHeadOrTail(s1, false) orelse return null;
            return .{ .head = .{ .lines = parsed.lines, .file = file } };
        }
        if (std.mem.eql(u8, s1[0], "tail")) {
            const parsed = parseHeadOrTail(s1, false) orelse return null;
            return .{ .tail = .{ .lines = parsed.lines, .file = file } };
        }
        if (s1.len == 2 and std.mem.eql(u8, s1[0], "wc") and std.mem.eql(u8, s1[1], "-l")) {
            return .{ .wc_lines = .{ .files = s0[1..2], .show_filename = false } };
        }
    }

    return null;
}

const HeadTailParsed = struct {
    lines: usize,
    file: ?[]const u8,
};

fn parseHeadOrTail(argv: []const []const u8, require_file: bool) ?HeadTailParsed {
    // Forms:
    //   cmd [<file>]
    //   cmd -n <K> [<file>]
    //   cmd -n<K> [<file>]
    //   cmd -<K> [<file>]
    var lines: usize = 10;
    var idx: usize = 1;

    if (idx < argv.len and argv[idx].len > 0 and argv[idx][0] == '-') {
        const flag = argv[idx];
        if (std.mem.eql(u8, flag, "-n")) {
            if (idx + 1 >= argv.len) return null;
            lines = parsePositiveUsize(argv[idx + 1]) orelse return null;
            idx += 2;
        } else if (flag.len > 2 and flag[1] == 'n') {
            lines = parsePositiveUsize(flag[2..]) orelse return null;
            idx += 1;
        } else if (flag.len >= 2 and flag[1] >= '0' and flag[1] <= '9') {
            lines = parsePositiveUsize(flag[1..]) orelse return null;
            idx += 1;
        } else {
            return null;
        }
    }

    if (require_file) {
        if (idx + 1 != argv.len) return null;
        if (!isSafePathArg(argv[idx])) return null;
        return .{ .lines = lines, .file = argv[idx] };
    } else {
        if (idx != argv.len) return null;
        return .{ .lines = lines, .file = null };
    }
}

const SedRange = struct {
    start: usize,
    end: usize,
};

fn parseSedRangeExpr(expr: []const u8) ?SedRange {
    if (expr.len < 2 or expr[expr.len - 1] != 'p') return null;
    const body = expr[0 .. expr.len - 1];
    if (std.mem.indexOfScalar(u8, body, ',')) |comma| {
        const a = parsePositiveUsize(body[0..comma]) orelse return null;
        const b = parsePositiveUsize(body[comma + 1 ..]) orelse return null;
        if (b < a) return null;
        return .{ .start = a, .end = b };
    }
    const a = parsePositiveUsize(body) orelse return null;
    return .{ .start = a, .end = a };
}

fn parsePositiveUsize(s: []const u8) ?usize {
    if (s.len == 0) return null;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return null;
    }
    const v = std.fmt.parseInt(usize, s, 10) catch return null;
    if (v == 0) return null;
    return v;
}

fn isSafePathArg(s: []const u8) bool {
    return s.len > 0 and s[0] != '-';
}

/// Attempts to execute `opts.command` purely in-process in Zig without `fork`/`exec`.
/// Returns `null` (fail-open) if the command is not whitelisted OR if any file/dir lookup
/// fails (so Bash produces 100% authentic OS error text and exit codes).
pub fn tryRunNoFork(allocator: Allocator, io: Io, opts: NoForkOptions) !?NoForkResult {
    var parsed: ParsedCommand = .{};
    if (!classify(opts.command, &parsed)) return null;

    const start_ts = Io.Clock.awake.now(io);

    const raw_opt: ?[]u8 = switch (parsed.kind) {
        .pwd => |p| try execPwd(allocator, io, opts.cwd, opts.cwd_is_logical, p.physical),
        .cat => |c| try execCat(allocator, io, opts.cwd, c.number_lines, c.files),
        .head => |h| try execHead(allocator, io, opts.cwd, h.lines, h.file),
        .tail => |t| try execTail(allocator, io, opts.cwd, t.lines, t.file),
        .wc_lines => |w| try execWcLines(allocator, io, opts.cwd, w.files, w.show_filename),
        .sed_range => |s| try execSedRange(allocator, io, opts.cwd, s.start_line, s.end_line, s.file, s.number_lines),
        .ls => |l| try execLs(allocator, io, opts.cwd, l.show_all, l.dir_path),
    };

    const raw = raw_opt orelse return null;
    defer allocator.free(raw);

    // If caller requested persistent output file logging, write "$ <cmd>\n" + full raw output.
    if (opts.output_file_path) |out_path| {
        if (out_path.len > 0) {
            try writeOutputLogFile(allocator, io, out_path, opts.command, raw);
        }
    }

    const capped = try capSanitizeAndStrip(
        allocator,
        raw,
        opts.output_file_path,
        opts.max_output_bytes,
        opts.half_output_bytes,
        opts.strip_ansi,
    );

    const elapsed_ns = start_ts.untilNow(io, .awake).nanoseconds;
    const duration_s: f64 = if (elapsed_ns > 0)
        @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, @floatFromInt(std.time.ns_per_s))
    else
        0.0;

    return .{
        .output = capped,
        .exit_code = 0,
        .duration_s = duration_s,
    };
}

// ---------------------------------------------------------------------------
// Builtin Implementations
// ---------------------------------------------------------------------------

fn execPwd(allocator: Allocator, io: Io, cwd: []const u8, cwd_is_logical: bool, physical: bool) !?[]u8 {
    if (!physical and cwd_is_logical and cwd.len > 0 and std.fs.path.isAbsolute(cwd)) {
        const out = try allocator.alloc(u8, cwd.len + 1);
        @memcpy(out[0..cwd.len], cwd);
        out[cwd.len] = '\n';
        return out;
    }

    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const resolved_len: usize = if (cwd.len == 0) blk: {
        break :blk Io.Dir.cwd().realPath(io, &path_buf) catch return null;
    } else if (std.fs.path.isAbsolute(cwd)) blk: {
        break :blk Io.Dir.realPathFileAbsolute(io, cwd, &path_buf) catch return null;
    } else blk: {
        break :blk Io.Dir.cwd().realPathFile(io, cwd, &path_buf) catch return null;
    };

    const out = try allocator.alloc(u8, resolved_len + 1);
    @memcpy(out[0..resolved_len], path_buf[0..resolved_len]);
    out[resolved_len] = '\n';
    return out;
}

const OpenedRegularFile = struct {
    file: Io.File,
    size: u64,
};

fn resolvePathInto(buf: *[std.posix.PATH_MAX]u8, cwd: []const u8, path: []const u8) ?[]const u8 {
    if (path.len == 0) return null;
    if (std.fs.path.isAbsolute(path) or cwd.len == 0) {
        if (path.len > buf.len) return null;
        @memcpy(buf[0..path.len], path);
        return buf[0..path.len];
    }
    const trimmed_cwd = std.mem.trimEnd(u8, cwd, "/");
    const need = trimmed_cwd.len + 1 + path.len;
    if (need > buf.len) return null;
    @memcpy(buf[0..trimmed_cwd.len], trimmed_cwd);
    buf[trimmed_cwd.len] = '/';
    @memcpy(buf[trimmed_cwd.len + 1 .. need], path);
    return buf[0..need];
}

fn isPosixPlatform() bool {
    return builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;
}

fn isVirtualPseudoPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/proc/") or std.mem.startsWith(u8, path, "/sys/");
}

/// Opens `path` with `O_RDONLY | O_NONBLOCK | O_CLOEXEC` first (eliminating stat-before-open
/// FIFO TOCTOU), then `fstat`s the opened descriptor to verify it is a regular file (`S_ISREG`).
/// Fails open cleanly on FIFOs/devices/dirs/missing paths and on zero-size virtual pseudo-files
/// (such as Linux `/proc/*` and `/sys/*`, even via symlinks) via a 1-byte `read()` probe.
fn openRegularFile(io: Io, cwd: []const u8, path: []const u8) ?OpenedRegularFile {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const full = resolvePathInto(&path_buf, cwd, path) orelse return null;

    if (isVirtualPseudoPath(full)) return null;

    if (comptime isPosixPlatform()) {
        const fd = std.posix.openat(
            std.posix.AT.FDCWD,
            full,
            .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true },
            0,
        ) catch return null;

        const f: Io.File = .{
            .handle = fd,
            .flags = .{ .nonblocking = true },
        };

        const st = f.stat(io) catch {
            f.close(io);
            return null;
        };
        if (st.kind != .file) {
            f.close(io);
            return null;
        }

        if (st.size == 0) {
            var probe: [1]u8 = undefined;
            while (true) {
                const rrc = std.posix.system.read(fd, &probe, 1);
                switch (std.posix.errno(rrc)) {
                    .SUCCESS => {
                        const n: usize = @intCast(rrc);
                        if (n > 0) {
                            // Zero-size regular pseudo-file with generated content (e.g. symlink to /proc/*).
                            f.close(io);
                            return null;
                        }
                        break; // Genuine 0-byte empty regular file.
                    },
                    .INTR => continue,
                    else => {
                        f.close(io);
                        return null;
                    },
                }
            }
        }
        return .{ .file = f, .size = st.size };
    } else {
        const f = (if (std.fs.path.isAbsolute(full))
            Io.Dir.openFileAbsolute(io, full, .{ .mode = .read_only })
        else
            Io.Dir.cwd().openFile(io, full, .{ .mode = .read_only })) catch return null;

        const st = f.stat(io) catch {
            f.close(io);
            return null;
        };
        if (st.kind != .file) {
            f.close(io);
            return null;
        }
        return .{ .file = f, .size = st.size };
    }
}

fn execCat(
    allocator: Allocator,
    io: Io,
    cwd: []const u8,
    number_lines: bool,
    files: []const []const u8,
) !?[]u8 {
    // Pre-open and verify all files so partial reads never occur if a later file fails to open.
    var opened: [MAX_STAGE_TOKENS]OpenedRegularFile = undefined;
    var opened_count: usize = 0;
    defer for (opened[0..opened_count]) |of| of.file.close(io);

    var total_size: u64 = 0;
    for (files) |f| {
        const of = openRegularFile(io, cwd, f) orelse return null;
        opened[opened_count] = of;
        opened_count += 1;
        total_size +|= of.size;
        if (total_size > MAX_NOFORK_RAW_BYTES) return null;
    }

    if (!number_lines) {
        const out = try allocator.alloc(u8, @intCast(total_size));
        errdefer allocator.free(out);
        var pos: usize = 0;
        for (opened[0..opened_count]) |of| {
            const want: usize = @intCast(of.size);
            if (want == 0) continue;
            const n = of.file.readPositionalAll(io, out[pos .. pos + want], 0) catch return null;
            pos += n;
        }
        if (pos == out.len) return out;
        return try allocator.realloc(out, pos);
    }

    // `cat -n`: 6-char right-aligned 1-based line numbers + '\t' + line.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, @intCast(@min(total_size + total_size / 8 + 64, MAX_NOFORK_RAW_BYTES)));

    var chunk: [STREAM_CHUNK_BYTES]u8 = undefined;
    var num_buf: [32]u8 = undefined;
    var line_no: usize = 1;
    var at_line_start = true;

    for (opened[0..opened_count], 0..) |of, file_idx| {
        var offset: u64 = 0;
        var file_had_bytes = false;
        var file_ended_nl = true;
        while (offset < of.size) {
            const want: usize = @intCast(@min(@as(u64, chunk.len), of.size - offset));
            const n = of.file.readPositionalAll(io, chunk[0..want], offset) catch return null;
            if (n == 0) break;
            offset += n;
            file_had_bytes = true;
            file_ended_nl = (chunk[n - 1] == '\n');

            var i: usize = 0;
            while (i < n) {
                if (at_line_start) {
                    const hdr = std.fmt.bufPrint(&num_buf, "{d: >6}\t", .{line_no}) catch return null;
                    if (out.items.len + hdr.len > MAX_NOFORK_RAW_BYTES) return null;
                    try out.appendSlice(allocator, hdr);
                    line_no += 1;
                    at_line_start = false;
                }
                if (std.mem.indexOfScalarPos(u8, chunk[0..n], i, '\n')) |nl| {
                    const seg = chunk[i .. nl + 1];
                    if (out.items.len + seg.len > MAX_NOFORK_RAW_BYTES) return null;
                    try out.appendSlice(allocator, seg);
                    at_line_start = true;
                    i = nl + 1;
                } else {
                    const seg = chunk[i..n];
                    if (out.items.len + seg.len > MAX_NOFORK_RAW_BYTES) return null;
                    try out.appendSlice(allocator, seg);
                    i = n;
                }
            }
        }
        // Fail open if a non-final file lacked a trailing newline (BSD vs GNU `cat -n` diverge there).
        if (file_had_bytes and !file_ended_nl and file_idx + 1 < opened_count) {
            return null;
        }
    }

    return try out.toOwnedSlice(allocator);
}

fn execHead(allocator: Allocator, io: Io, cwd: []const u8, max_lines: usize, file_path: []const u8) !?[]u8 {
    const of = openRegularFile(io, cwd, file_path) orelse return null;
    defer of.file.close(io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var chunk: [STREAM_CHUNK_BYTES]u8 = undefined;
    var offset: u64 = 0;
    var lines_seen: usize = 0;

    while (offset < of.size and lines_seen < max_lines) {
        const want: usize = @intCast(@min(@as(u64, chunk.len), of.size - offset));
        const n = of.file.readPositionalAll(io, chunk[0..want], offset) catch return null;
        if (n == 0) break;
        offset += n;

        var i: usize = 0;
        while (i < n and lines_seen < max_lines) {
            if (std.mem.indexOfScalarPos(u8, chunk[0..n], i, '\n')) |nl| {
                const seg = chunk[i .. nl + 1];
                if (out.items.len + seg.len > MAX_NOFORK_RAW_BYTES) return null;
                try out.appendSlice(allocator, seg);
                lines_seen += 1;
                i = nl + 1;
            } else {
                const seg = chunk[i..n];
                if (out.items.len + seg.len > MAX_NOFORK_RAW_BYTES) return null;
                try out.appendSlice(allocator, seg);
                i = n;
            }
        }
    }

    return try out.toOwnedSlice(allocator);
}

fn execTail(allocator: Allocator, io: Io, cwd: []const u8, max_lines: usize, file_path: []const u8) !?[]u8 {
    const of = openRegularFile(io, cwd, file_path) orelse return null;
    defer of.file.close(io);

    if (of.size == 0) return try allocator.dupe(u8, "");

    var chunk: [STREAM_CHUNK_BYTES]u8 = undefined;
    var scan_end: u64 = of.size;

    // Check if the last byte is '\n'; if so, start counting backwards strictly before it.
    var last_byte: [1]u8 = undefined;
    const ln = of.file.readPositionalAll(io, &last_byte, of.size - 1) catch return null;
    if (ln == 1 and last_byte[0] == '\n') {
        scan_end = of.size - 1;
    }

    var start_offset: u64 = 0;
    var found_newlines: usize = 0;
    var cursor: u64 = scan_end;

    outer: while (cursor > 0) {
        const step: usize = @intCast(@min(cursor, @as(u64, chunk.len)));
        const read_off = cursor - step;
        const n = of.file.readPositionalAll(io, chunk[0..step], read_off) catch return null;
        if (n == 0) break;

        var idx: usize = n;
        while (idx > 0) {
            idx -= 1;
            if (chunk[idx] == '\n') {
                found_newlines += 1;
                if (found_newlines == max_lines) {
                    start_offset = read_off + idx + 1;
                    break :outer;
                }
            }
        }
        cursor = read_off;
    }

    const out_len_u64 = of.size - start_offset;
    if (out_len_u64 > MAX_NOFORK_RAW_BYTES) return null;
    const out_len: usize = @intCast(out_len_u64);

    const out = try allocator.alloc(u8, out_len);
    errdefer allocator.free(out);
    if (out_len == 0) return out;
    const got = of.file.readPositionalAll(io, out, start_offset) catch return null;
    if (got == out.len) return out;
    return try allocator.realloc(out, got);
}

fn execWcLines(
    allocator: Allocator,
    io: Io,
    cwd: []const u8,
    files: []const []const u8,
    show_filename: bool,
) !?[]u8 {
    var counts: [MAX_STAGE_TOKENS]u64 = undefined;
    var total: u64 = 0;
    var chunk: [STREAM_CHUNK_BYTES]u8 = undefined;

    for (files, 0..) |file_path, idx| {
        const of = openRegularFile(io, cwd, file_path) orelse return null;
        defer of.file.close(io);

        var c: u64 = 0;
        var offset: u64 = 0;
        while (offset < of.size) {
            const want: usize = @intCast(@min(@as(u64, chunk.len), of.size - offset));
            const n = of.file.readPositionalAll(io, chunk[0..want], offset) catch return null;
            if (n == 0) break;
            offset += n;
            c += countNewlines(chunk[0..n]);
        }
        counts[idx] = c;
        total += c;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var line_buf: [64]u8 = undefined;

    if (!show_filename) {
        const line = std.fmt.bufPrint(&line_buf, "{d}\n", .{counts[0]}) catch return null;
        try out.appendSlice(allocator, line);
        return try out.toOwnedSlice(allocator);
    }

    if (files.len == 1) {
        const num = std.fmt.bufPrint(&line_buf, "{d} ", .{counts[0]}) catch return null;
        try out.appendSlice(allocator, num);
        try out.appendSlice(allocator, files[0]);
        try out.append(allocator, '\n');
        return try out.toOwnedSlice(allocator);
    }

    // Multi-file POSIX `wc -l`: right-aligned column width based on total + trailing `total` line.
    const total_str = std.fmt.bufPrint(&line_buf, "{d}", .{total}) catch return null;
    const width = total_str.len;
    var num_buf: [64]u8 = undefined;

    for (files, 0..) |file_path, idx| {
        const s = std.fmt.bufPrint(&num_buf, "{d}", .{counts[idx]}) catch return null;
        if (s.len < width) {
            try out.appendNTimes(allocator, ' ', width - s.len);
        }
        try out.appendSlice(allocator, s);
        try out.append(allocator, ' ');
        try out.appendSlice(allocator, file_path);
        try out.append(allocator, '\n');
    }
    try out.appendSlice(allocator, total_str);
    try out.appendSlice(allocator, " total\n");
    return try out.toOwnedSlice(allocator);
}

fn countNewlines(buf: []const u8) u64 {
    var total: u64 = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, buf, i, '\n')) |nl| {
        total += 1;
        i = nl + 1;
    }
    return total;
}

fn execSedRange(
    allocator: Allocator,
    io: Io,
    cwd: []const u8,
    start_line: usize,
    end_line: usize,
    file_path: []const u8,
    number_lines: bool,
) !?[]u8 {
    const of = openRegularFile(io, cwd, file_path) orelse return null;
    defer of.file.close(io);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var chunk: [STREAM_CHUNK_BYTES]u8 = undefined;
    var num_buf: [32]u8 = undefined;
    var offset: u64 = 0;
    var line_no: usize = 1;
    var at_line_start = true;

    while (offset < of.size and line_no <= end_line) {
        const want: usize = @intCast(@min(@as(u64, chunk.len), of.size - offset));
        const n = of.file.readPositionalAll(io, chunk[0..want], offset) catch return null;
        if (n == 0) break;
        offset += n;

        var i: usize = 0;
        while (i < n and line_no <= end_line) {
            const in_range = line_no >= start_line and line_no <= end_line;
            if (in_range and at_line_start and number_lines) {
                const hdr = std.fmt.bufPrint(&num_buf, "{d: >6}\t", .{line_no}) catch return null;
                if (out.items.len + hdr.len > MAX_NOFORK_RAW_BYTES) return null;
                try out.appendSlice(allocator, hdr);
                at_line_start = false;
            } else if (at_line_start) {
                at_line_start = false;
            }

            if (std.mem.indexOfScalarPos(u8, chunk[0..n], i, '\n')) |nl| {
                if (in_range) {
                    const seg = chunk[i .. nl + 1];
                    if (out.items.len + seg.len > MAX_NOFORK_RAW_BYTES) return null;
                    try out.appendSlice(allocator, seg);
                }
                line_no += 1;
                at_line_start = true;
                i = nl + 1;
            } else {
                if (in_range) {
                    const seg = chunk[i..n];
                    if (out.items.len + seg.len > MAX_NOFORK_RAW_BYTES) return null;
                    try out.appendSlice(allocator, seg);
                }
                i = n;
            }
        }
    }

    return try out.toOwnedSlice(allocator);
}

fn execLs(
    allocator: Allocator,
    io: Io,
    cwd: []const u8,
    show_all: bool,
    dir_path_opt: ?[]const u8,
) !?[]u8 {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    const target_path: []const u8 = if (dir_path_opt) |dp|
        resolvePathInto(&path_buf, cwd, dp) orelse return null
    else if (cwd.len > 0)
        cwd
    else
        ".";

    var dir = (if (std.fs.path.isAbsolute(target_path))
        Io.Dir.openDirAbsolute(io, target_path, .{ .iterate = true })
    else
        Io.Dir.cwd().openDir(io, target_path, .{ .iterate = true })) catch return null;
    defer dir.close(io);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var names: std.ArrayList([]const u8) = .empty;
    var total_bytes: usize = 0;

    if (show_all) {
        try names.append(aa, ".");
        try names.append(aa, "..");
        total_bytes += 5;
    }

    var it = dir.iterateAssumeFirstIteration();
    while (it.next(io) catch return null) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) {
            continue;
        }
        if (!show_all and entry.name.len > 0 and entry.name[0] == '.') {
            continue;
        }
        const dup = try aa.dupe(u8, entry.name);
        try names.append(aa, dup);
        total_bytes += dup.len + 1;
        if (total_bytes > MAX_NOFORK_RAW_BYTES) return null;
    }

    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var out = try allocator.alloc(u8, total_bytes);
    var pos: usize = 0;
    for (names.items) |name| {
        @memcpy(out[pos .. pos + name.len], name);
        pos += name.len;
        out[pos] = '\n';
        pos += 1;
    }
    return out;
}

// ---------------------------------------------------------------------------
// Output Log Writer & Bounded Head+Tail Cap + UTF-8 Lossy Sanitization
// ---------------------------------------------------------------------------

fn writeOutputLogFile(allocator: Allocator, io: Io, path: []const u8, command: []const u8, raw: []const u8) !void {
    const prefix = try std.fmt.allocPrint(allocator, "$ {s}\n", .{command});
    defer allocator.free(prefix);

    const f = createFileAuto(io, path, .{ .truncate = true, .read = false }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (std.fs.path.dirname(path)) |parent| {
                if (parent.len > 0) try ensureDir(io, parent);
            }
            break :blk try createFileAuto(io, path, .{ .truncate = true, .read = false });
        },
        else => return err,
    };
    defer f.close(io);
    try f.writeStreamingAll(io, prefix);
    if (raw.len > 0) {
        try f.writeStreamingAll(io, raw);
    }
}

fn capSanitizeAndStrip(
    allocator: Allocator,
    raw: []const u8,
    output_file_path: ?[]const u8,
    max_output_bytes: usize,
    half_output_bytes: usize,
    strip_ansi_flag: bool,
) ![]u8 {
    var sanitized: []u8 = undefined;
    if (raw.len <= max_output_bytes) {
        sanitized = try sanitizeUtf8Lossy(allocator, raw);
    } else {
        const half = @min(half_output_bytes, max_output_bytes / 2);
        const omitted: u64 = raw.len - @as(u64, max_output_bytes);
        const label = output_file_path orelse "(in-memory)";
        const marker = try std.fmt.allocPrint(
            allocator,
            "\n\xe2\x80\xa6[{d} bytes omitted here; full output: {s}]\xe2\x80\xa6\n",
            .{ omitted, label },
        );
        defer allocator.free(marker);

        const combined = try allocator.alloc(u8, half + marker.len + half);
        defer allocator.free(combined);
        @memcpy(combined[0..half], raw[0..half]);
        @memcpy(combined[half .. half + marker.len], marker);
        @memcpy(combined[half + marker.len ..], raw[raw.len - half ..]);
        sanitized = try sanitizeUtf8Lossy(allocator, combined);
    }

    if (!strip_ansi_flag) return sanitized;
    defer allocator.free(sanitized);
    return ansi.stripAnsi(allocator, sanitized);
}

fn sanitizeUtf8Lossy(allocator: Allocator, bytes: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return allocator.dupe(u8, bytes);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, bytes.len);

    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (seq_len > 0 and i + seq_len <= bytes.len) {
            if (std.unicode.utf8Decode(bytes[i .. i + seq_len])) |_| {
                try out.appendSlice(allocator, bytes[i .. i + seq_len]);
                i += seq_len;
                continue;
            } else |_| {}
        }
        try out.appendSlice(allocator, "\xef\xbf\xbd");
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn ensureDir(io: Io, path: []const u8) !void {
    if (path.len == 0) return;
    var d = (if (std.fs.path.isAbsolute(path))
        Io.Dir.openDirAbsolute(io, path, .{})
    else
        Io.Dir.cwd().openDir(io, path, .{})) catch {
        try Io.Dir.cwd().createDirPath(io, path);
        return;
    };
    d.close(io);
}

fn createFileAuto(io: Io, path: []const u8, flags: Io.Dir.CreateFileOptions) !Io.File {
    if (std.fs.path.isAbsolute(path)) {
        return Io.Dir.createFileAbsolute(io, path, flags);
    }
    return Io.Dir.cwd().createFile(io, path, flags);
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "nofork classifier rejects all metacharacters, unclosed quotes, bad flags, and non-whitelisted pipes" {
    var p: ParsedCommand = .{};

    // Whitelisted single commands
    try std.testing.expect(classify("pwd", &p));
    try std.testing.expect(classify("pwd -P", &p));
    try std.testing.expect(classify("pwd -L", &p));
    try std.testing.expect(classify("cat foo.txt bar.txt", &p));
    try std.testing.expect(classify("cat -n 'my file.txt'", &p));
    try std.testing.expect(classify("head foo.txt", &p));
    try std.testing.expect(classify("head -n 20 foo.txt", &p));
    try std.testing.expect(classify("head -n20 foo.txt", &p));
    try std.testing.expect(classify("head -20 foo.txt", &p));
    try std.testing.expect(classify("tail foo.txt", &p));
    try std.testing.expect(classify("tail -n 15 foo.txt", &p));
    try std.testing.expect(classify("tail -n15 foo.txt", &p));
    try std.testing.expect(classify("tail -15 foo.txt", &p));
    try std.testing.expect(classify("wc -l foo.txt bar.txt", &p));
    try std.testing.expect(classify("sed -n '1,50p' src/main.zig", &p));
    try std.testing.expect(classify("sed -n 42p src/main.zig", &p));
    try std.testing.expect(classify("ls", &p));
    try std.testing.expect(classify("ls -1", &p));
    try std.testing.expect(classify("ls -a", &p));
    try std.testing.expect(classify("ls -1a src", &p));
    try std.testing.expect(classify("ls -a1 src", &p));

    // Whitelisted 2-stage pipelines
    try std.testing.expect(classify("nl -ba src/main.zig | sed -n '10,30p'", &p));
    try std.testing.expect(classify("nl -ba src/main.zig | sed -n '10p'", &p));
    try std.testing.expect(classify("cat -n src/main.zig | sed -n '1,20p'", &p));
    try std.testing.expect(classify("cat src/main.zig | head -n 10", &p));
    try std.testing.expect(classify("cat src/main.zig | tail -5", &p));
    try std.testing.expect(classify("cat src/main.zig | wc -l", &p));

    // Ironclad fail-open rejections
    const rejected = [_][]const u8{
        "",
        "   ",
        "cat foo.txt > out.txt",
        "cat < foo.txt",
        "cat foo.txt; ls",
        "cat foo.txt &",
        "cat $FILE",
        "cat `echo foo`",
        "cat *.zig",
        "cat foo?.txt",
        "cat [ab].txt",
        "(pwd)",
        "{ pwd; }",
        "ls ~",
        "cat foo\\ bar",
        "pwd\nls",
        "FOO=1 pwd",
        "pwd # comment",
        "cat 'unclosed.txt",
        "cat \"unclosed.txt",
        "cat",
        "cat -",
        "cat -b foo.txt",
        "head -c 10 foo.txt",
        "head -n -5 foo.txt",
        "head -n 0 foo.txt",
        "head foo.txt bar.txt",
        "tail -f foo.txt",
        "tail -n +5 foo.txt",
        "tail -c 10 foo.txt",
        "tail foo.txt bar.txt",
        "wc -c foo.txt",
        "wc -l",
        "sed -n '1,$p' foo.txt",
        "sed -n '/foo/p' foo.txt",
        "sed -n '10,5p' foo.txt",
        "sed -i '1p' foo.txt",
        "ls -la",
        "ls -l",
        "ls a b",
        "cat a | head -n 5 | tail -n 2",
        "cat a | grep foo",
        "echo hello",
        "git status",
    };
    for (rejected) |cmd| {
        try std.testing.expect(!classify(cmd, &p));
    }
}

test "nofork executes pwd, cat, head, tail, wc -l, sed -n, 2-stage pipelines, ls, and fails open on missing file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_b: [6]u8 = undefined;
    io.random(&rand_b);
    const hex = std.fmt.bytesToHex(rand_b, .lower);
    const tmp = try std.fmt.allocPrint(gpa, "/tmp/hz-nofork-{s}", .{&hex});
    defer {
        if (std.fs.path.dirname(tmp)) |parent| {
            if (Io.Dir.openDirAbsolute(io, parent, .{})) |d_val| {
                var d = d_val;
                defer d.close(io);
                d.deleteTree(io, std.fs.path.basename(tmp)) catch {};
            } else |_| {}
        }
        gpa.free(tmp);
    }
    try ensureDir(io, tmp);

    // Create sample files
    const a_path = try std.fmt.allocPrint(gpa, "{s}/alpha.txt", .{tmp});
    defer gpa.free(a_path);
    {
        const f = try createFileAuto(io, a_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "line1\n\nline3\nline4\nline5\n");
    }
    const b_path = try std.fmt.allocPrint(gpa, "{s}/beta.txt", .{tmp});
    defer gpa.free(b_path);
    {
        const f = try createFileAuto(io, b_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "one\ntwo");
    }
    const hidden_path = try std.fmt.allocPrint(gpa, "{s}/.secret", .{tmp});
    defer gpa.free(hidden_path);
    {
        const f = try createFileAuto(io, hidden_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "shh\n");
    }

    // 1. pwd (logical vs physical)
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "pwd", .cwd = tmp, .cwd_is_logical = true })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        const exp = try std.fmt.allocPrint(gpa, "{s}\n", .{tmp});
        defer gpa.free(exp);
        try std.testing.expectEqualStrings(exp, r.output);
    }

    // 2. cat + cat -n + output_file_path write
    const out_log = try std.fmt.allocPrint(gpa, "{s}/out.log", .{tmp});
    defer gpa.free(out_log);
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "cat -n alpha.txt", .cwd = tmp, .output_file_path = out_log })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings(
            "     1\tline1\n     2\t\n     3\tline3\n     4\tline4\n     5\tline5\n",
            r.output,
        );
    }

    // 3. head / tail
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "head -n 2 alpha.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("line1\n\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "tail -2 alpha.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("line4\nline5\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "tail -n 1 beta.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("two", r.output);
    }

    // 4. wc -l (single, multi, piped)
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "wc -l alpha.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("5 alpha.txt\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "wc -l alpha.txt beta.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("5 alpha.txt\n1 beta.txt\n6 total\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "cat alpha.txt | wc -l", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("5\n", r.output);
    }

    // 5. sed -n + 2-stage nl -ba | sed -n + cat -n | sed -n
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "sed -n '2,4p' alpha.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("\nline3\nline4\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "nl -ba alpha.txt | sed -n '3,4p'", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("     3\tline3\n     4\tline4\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "cat -n alpha.txt | sed -n '4p'", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("     4\tline4\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "cat alpha.txt | head -n 3", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("line1\n\nline3\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "cat alpha.txt | tail -n 2", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("line4\nline5\n", r.output);
    }

    // 6. ls & ls -a
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "ls", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("alpha.txt\nbeta.txt\nout.log\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "ls -1a", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings(".\n..\n.secret\nalpha.txt\nbeta.txt\nout.log\n", r.output);
    }

    // 7. Missing file fails open (returns null so Bash emits authentic stderr)
    const missing = try tryRunNoFork(gpa, io, .{ .command = "cat does_not_exist.txt", .cwd = tmp });
    try std.testing.expect(missing == null);

    // 8. ANSI stripping works when enabled
    const ansi_path = try std.fmt.allocPrint(gpa, "{s}/ansi.txt", .{tmp});
    defer gpa.free(ansi_path);
    {
        const f = try createFileAuto(io, ansi_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "\x1b[32mgreen\x1b[0m\n");
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "cat ansi.txt", .cwd = tmp, .strip_ansi = true })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("green\n", r.output);
    }

    // 9. Head+tail truncation cap + full raw output logged to output_file_path
    const cap_in = try std.fmt.allocPrint(gpa, "{s}/cap_in.txt", .{tmp});
    defer gpa.free(cap_in);
    {
        const f = try createFileAuto(io, cap_in, .{ .truncate = true });
        defer f.close(io);
        var buf: [500]u8 = undefined;
        @memset(buf[0..100], 'A');
        @memset(buf[100..400], 'M');
        @memset(buf[400..500], 'Z');
        try f.writeStreamingAll(io, &buf);
    }
    const cap_log = try std.fmt.allocPrint(gpa, "{s}/cap.log", .{tmp});
    defer gpa.free(cap_log);
    {
        var r = (try tryRunNoFork(gpa, io, .{
            .command = "cat cap_in.txt",
            .cwd = tmp,
            .output_file_path = cap_log,
            .max_output_bytes = 200,
            .half_output_bytes = 100,
        })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expect(std.mem.startsWith(u8, r.output, "AAAA"));
        try std.testing.expect(std.mem.endsWith(u8, r.output, "ZZZZ"));
        try std.testing.expect(std.mem.indexOf(u8, r.output, "300 bytes omitted here") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "MMMM") == null);
    }

    // 10. Multi-file cat, shorthand head/tail flags, and pwd -P
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "cat alpha.txt beta.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("line1\n\nline3\nline4\nline5\none\ntwo", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "head -n2 alpha.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("line1\n\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "tail -n1 alpha.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("line5\n", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "pwd -P", .cwd = tmp, .cwd_is_logical = true })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expect(std.mem.endsWith(u8, r.output, "\n"));
        try std.testing.expect(std.mem.indexOf(u8, r.output, "hz-nofork-") != null);
    }
}

test "nofork fails open non-blockingly on FIFOs, devices, and /proc|/sys virtual files while handling empty regular files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var rand_b: [6]u8 = undefined;
    io.random(&rand_b);
    const hex = std.fmt.bytesToHex(rand_b, .lower);
    const tmp = try std.fmt.allocPrint(gpa, "/tmp/hz-nofork-special-{s}", .{&hex});
    defer {
        if (std.fs.path.dirname(tmp)) |parent| {
            if (Io.Dir.openDirAbsolute(io, parent, .{})) |d_val| {
                var d = d_val;
                defer d.close(io);
                d.deleteTree(io, std.fs.path.basename(tmp)) catch {};
            } else |_| {}
        }
        gpa.free(tmp);
    }
    try ensureDir(io, tmp);

    // 1. Genuine 0-byte empty regular file is handled in-process.
    const empty_path = try std.fmt.allocPrint(gpa, "{s}/empty.txt", .{tmp});
    defer gpa.free(empty_path);
    {
        const f = try createFileAuto(io, empty_path, .{ .truncate = true });
        f.close(io);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "cat empty.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("", r.output);
    }
    {
        var r = (try tryRunNoFork(gpa, io, .{ .command = "wc -l empty.txt", .cwd = tmp })) orelse return error.TestExpectedEqual;
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("0 empty.txt\n", r.output);
    }

    // 2. Non-regular files (/dev/null, directory) fail open cleanly.
    try std.testing.expect((try tryRunNoFork(gpa, io, .{ .command = "cat /dev/null", .cwd = tmp })) == null);
    try std.testing.expect((try tryRunNoFork(gpa, io, .{ .command = "cat .", .cwd = tmp })) == null);

    // 3. /proc/* and /sys/* virtual files fail open cleanly (absolute and relative from /proc).
    try std.testing.expect((try tryRunNoFork(gpa, io, .{ .command = "cat /proc/cpuinfo", .cwd = tmp })) == null);
    try std.testing.expect((try tryRunNoFork(gpa, io, .{ .command = "cat /sys/kernel/ostype", .cwd = tmp })) == null);
    try std.testing.expect((try tryRunNoFork(gpa, io, .{ .command = "cat cpuinfo", .cwd = "/proc" })) == null);

    if (comptime isPosixPlatform()) {
        // 4. Unopened FIFO MUST NOT block and MUST fail open cleanly (returns null immediately).
        const fifo_path = try std.fmt.allocPrint(gpa, "{s}/pipe.fifo", .{tmp});
        defer gpa.free(fifo_path);

        var mk_child = try std.process.spawn(io, .{
            .argv = &.{ "/bin/sh", "-c", "mkfifo \"$1\"", "--", fifo_path },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        const mk_term = try mk_child.wait(io);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, mk_term);

        const fifo_start = Io.Clock.awake.now(io);
        const fifo_res = try tryRunNoFork(gpa, io, .{ .command = "cat pipe.fifo", .cwd = tmp });
        const fifo_ms = fifo_start.untilNow(io, .awake).toMilliseconds();
        try std.testing.expect(fifo_res == null);
        try std.testing.expect(fifo_ms < 500);

        // 5. On Linux, a symlink to /proc/cpuinfo bypasses the `/proc/` prefix check and exercises
        //    the `st.size == 0` 1-byte `read()` probe, failing open cleanly to Bash.
        if (comptime builtin.os.tag == .linux) {
            const link_path = try std.fmt.allocPrint(gpa, "{s}/cpu_link", .{tmp});
            defer gpa.free(link_path);
            var ln_child = try std.process.spawn(io, .{
                .argv = &.{ "/bin/sh", "-c", "ln -s /proc/cpuinfo \"$1\"", "--", link_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            });
            _ = try ln_child.wait(io);
            try std.testing.expect((try tryRunNoFork(gpa, io, .{ .command = "cat cpu_link", .cwd = tmp })) == null);
        }
    }
}
