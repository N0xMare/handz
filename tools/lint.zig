//! Static repository invariant linter for `handz`.
//!
//! Pure Zig 0.17.1 (`std`-only) executable invoked via `zig build lint` and `zig build check`.
//! Enforces high-signal structural invariants with zero comment-tax:
//!   1. `src/core/` sans-IO boundary (forbids OS I/O, sockets, fs, process, threads, C interop,
//!      and `std.heap.page_allocator`; allows pure in-memory `std.Io.Writer` / `std.Io.Reader`).
//!   2. Forbidden patterns in non-test `src/`: `SO_RCVTIMEO`, `SO_SNDTIMEO`, `SO.RCVTIMEO`,
//!      `SO.SNDTIMEO`, `CLAUDE.md`, `std.debug.print`, and `@panic`.
//!   3. Version parity: `build.zig.zon` `.version` is valid semver and appears in `CHANGELOG.md`
//!      as `## [<version>]`.
//!   4. Relative Markdown link integrity across all repository `.md` files.

const std = @import("std");
const Allocator = std.mem.Allocator;

const MAX_FILE_BYTES: usize = 8 * 1024 * 1024;

const FORBIDDEN_CORE_STD_MODULES: []const []const u8 = &.{
    "posix",
    "os",
    "fs",
    "net",
    "http",
    "Thread",
    "process",
    "c",
    "DynLib",
};

const SKIP_DIRS: []const []const u8 = &.{
    ".git",
    ".zig-cache",
    "zig-out",
    "dist",
    "stage",
    "node_modules",
    "__pycache__",
};

const Violation = struct {
    path: []const u8,
    line: usize,
    rule: []const u8,
    message: []const u8,
};

const LintContext = struct {
    arena: Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    violations: std.ArrayList(Violation) = .empty,
    zig_files_checked: usize = 0,
    md_files_checked: usize = 0,
    md_links_checked: usize = 0,

    fn addViolation(
        self: *LintContext,
        path: []const u8,
        line: usize,
        rule: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const msg = try std.fmt.allocPrint(self.arena, fmt, args);
        try self.violations.append(self.arena, .{
            .path = try self.arena.dupe(u8, path),
            .line = line,
            .rule = rule,
            .message = msg,
        });
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    const argv = try init.minimal.args.toSlice(arena);
    const args = if (argv.len > 1) argv[1..] else &.{};

    var out_buf: [4096]u8 = undefined;
    var stdout_w: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    var err_buf: [4096]u8 = undefined;
    var stderr_w: std.Io.File.Writer = .initStreaming(.stderr(), io, &err_buf);

    var root_path: []const u8 = ".";
    var quiet = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            try stdout_w.interface.writeAll(
                \\Usage: hz-lint [--root DIR] [--quiet]
                \\  --root DIR   Repository root directory (default: .)
                \\  --quiet      Suppress summary line on success
                \\
            );
            try stdout_w.interface.flush();
            return 0;
        } else if (std.mem.eql(u8, a, "--quiet") or std.mem.eql(u8, a, "-q")) {
            quiet = true;
        } else if (std.mem.eql(u8, a, "--root") and i + 1 < args.len) {
            i += 1;
            root_path = args[i];
        } else {
            try stderr_w.interface.print("hz-lint: unknown argument '{s}'\n", .{a});
            try stderr_w.interface.flush();
            return 2;
        }
    }

    var root_dir = try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    defer root_dir.close(io);

    var ctx = LintContext{
        .arena = arena,
        .io = io,
        .root_dir = root_dir,
    };

    try checkZigSources(&ctx);
    try checkVersionParity(&ctx);
    try checkMarkdownLinks(&ctx);

    if (ctx.violations.items.len > 0) {
        for (ctx.violations.items) |v| {
            if (v.line > 0) {
                try stderr_w.interface.print("{s}:{d}: [{s}] {s}\n", .{ v.path, v.line, v.rule, v.message });
            } else {
                try stderr_w.interface.print("{s}: [{s}] {s}\n", .{ v.path, v.rule, v.message });
            }
        }
        try stderr_w.interface.print(
            "hz-lint FAIL: {d} violation(s) ({d} zig files, {d} md files, {d} links checked)\n",
            .{ ctx.violations.items.len, ctx.zig_files_checked, ctx.md_files_checked, ctx.md_links_checked },
        );
        try stderr_w.interface.flush();
        return 1;
    }

    if (!quiet) {
        try stdout_w.interface.print(
            "hz-lint PASS: {d} zig files, {d} md files, {d} relative links checked (0 violations)\n",
            .{ ctx.zig_files_checked, ctx.md_files_checked, ctx.md_links_checked },
        );
        try stdout_w.interface.flush();
    }
    return 0;
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn shouldSkipDir(name: []const u8) bool {
    for (SKIP_DIRS) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

fn collectFiles(
    arena: Allocator,
    io: std.Io,
    base_dir: std.Io.Dir,
    prefix: []const u8,
    ext: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var walker = try base_dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) {
            if (shouldSkipDir(entry.basename)) continue;
            try walker.enter(io, entry);
            continue;
        }
        if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ext)) {
            const rel = if (prefix.len > 0)
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, entry.path })
            else
                try arena.dupe(u8, entry.path);
            try out.append(arena, rel);
        }
    }
    std.mem.sort([]const u8, out.items, {}, lessThanStr);
}

fn checkZigSources(ctx: *LintContext) !void {
    var src_dir = try ctx.root_dir.openDir(ctx.io, "src", .{ .iterate = true });
    defer src_dir.close(ctx.io);

    var zig_files: std.ArrayList([]const u8) = .empty;
    try collectFiles(ctx.arena, ctx.io, src_dir, "src", ".zig", &zig_files);

    for (zig_files.items) |rel_path| {
        ctx.zig_files_checked += 1;
        const source = try ctx.root_dir.readFileAllocOptions(
            ctx.io,
            rel_path,
            ctx.arena,
            .limited(MAX_FILE_BYTES),
            .of(u8),
            0,
        );
        try checkSingleZigFile(ctx, rel_path, source);
    }
}

fn checkSingleZigFile(ctx: *LintContext, rel_path: []const u8, source: [:0]const u8) !void {
    var tree = try std.zig.Ast.parse(ctx.arena, source, .{ .mode = .zig });
    defer tree.deinit(ctx.arena);

    if (tree.errors.len > 0) {
        const loc = tree.tokenLocation(0, tree.errors[0].token);
        try ctx.addViolation(rel_path, loc.line + 1, "parse", "Zig AST parse error ({d} error(s))", .{tree.errors.len});
        return;
    }

    const tok_count = tree.tokens.len;
    const in_test = try ctx.arena.alloc(bool, tok_count);
    @memset(in_test, false);

    // Mask every token belonging to any `test "..."` declaration (root or nested inside containers).
    for (0..tree.nodes.len) |ni| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(ni));
        if (tree.nodeTag(node) == .test_decl) {
            const first = tree.firstToken(node);
            const last = @min(tree.lastToken(node), @as(u32, @intCast(tok_count - 1)));
            if (first <= last) {
                @memset(in_test[first .. last + 1], true);
            }
        }
    }

    const is_core = std.mem.startsWith(u8, rel_path, "src/core/");

    for (0..tok_count) |idx_usize| {
        const tok: std.zig.Ast.TokenIndex = @intCast(idx_usize);
        if (in_test[tok]) continue;

        const tag = tree.tokenTag(tok);
        if (tag == .doc_comment or tag == .container_doc_comment or tag == .eof) continue;

        const slice = tree.tokenSlice(tok);

        // Rule 1: `src/core/` sans-IO & layer boundary.
        if (is_core) {
            if (tag == .identifier and std.mem.eql(u8, slice, "std") and
                tok + 2 < tok_count and
                tree.tokenTag(tok + 1) == .period and
                tree.tokenTag(tok + 2) == .identifier)
            {
                const member = tree.tokenSlice(tok + 2);
                for (FORBIDDEN_CORE_STD_MODULES) |bad| {
                    if (std.mem.eql(u8, member, bad)) {
                        const loc = tree.tokenLocation(0, tok);
                        try ctx.addViolation(
                            rel_path,
                            loc.line + 1,
                            "sans-io",
                            "forbidden 'std.{s}' in sans-IO src/core/",
                            .{member},
                        );
                        break;
                    }
                }
                if (std.mem.eql(u8, member, "Io")) {
                    const allowed_io = tok + 4 < tok_count and
                        tree.tokenTag(tok + 3) == .period and
                        tree.tokenTag(tok + 4) == .identifier and
                        (std.mem.eql(u8, tree.tokenSlice(tok + 4), "Writer") or
                            std.mem.eql(u8, tree.tokenSlice(tok + 4), "Reader"));
                    if (!allowed_io) {
                        const loc = tree.tokenLocation(0, tok);
                        if (tok + 4 < tok_count and
                            tree.tokenTag(tok + 3) == .period and
                            tree.tokenTag(tok + 4) == .identifier)
                        {
                            try ctx.addViolation(
                                rel_path,
                                loc.line + 1,
                                "sans-io",
                                "forbidden 'std.Io.{s}' in sans-IO src/core/ (only pure std.Io.Writer/Reader allowed)",
                                .{tree.tokenSlice(tok + 4)},
                            );
                        } else {
                            try ctx.addViolation(
                                rel_path,
                                loc.line + 1,
                                "sans-io",
                                "forbidden runtime 'std.Io' handle in sans-IO src/core/ (only pure std.Io.Writer/Reader allowed)",
                                .{},
                            );
                        }
                    }
                }
                if (std.mem.eql(u8, member, "heap") and
                    tok + 4 < tok_count and
                    tree.tokenTag(tok + 3) == .period and
                    tree.tokenTag(tok + 4) == .identifier and
                    std.mem.eql(u8, tree.tokenSlice(tok + 4), "page_allocator"))
                {
                    const loc = tree.tokenLocation(0, tok);
                    try ctx.addViolation(
                        rel_path,
                        loc.line + 1,
                        "sans-io",
                        "forbidden 'std.heap.page_allocator' in sans-IO src/core/ (pass an explicit Allocator)",
                        .{},
                    );
                }
            }

            if (tag == .builtin and std.mem.eql(u8, slice, "@cImport")) {
                const loc = tree.tokenLocation(0, tok);
                try ctx.addViolation(rel_path, loc.line + 1, "sans-io", "forbidden '@cImport' in sans-IO src/core/", .{});
            }

            if (tag == .builtin and std.mem.eql(u8, slice, "@import") and
                tok + 2 < tok_count and
                tree.tokenTag(tok + 1) == .l_paren and
                tree.tokenTag(tok + 2) == .string_literal)
            {
                const mod_name = tree.tokenSlice(tok + 2);
                if (std.mem.eql(u8, mod_name, "\"native\"") or std.mem.eql(u8, mod_name, "\"host\"")) {
                    const loc = tree.tokenLocation(0, tok);
                    try ctx.addViolation(
                        rel_path,
                        loc.line + 1,
                        "sans-io",
                        "forbidden layer import '@import({s})' in src/core/",
                        .{mod_name},
                    );
                }
            }
        }

        // Rule 2: Forbidden patterns in all non-test `src/`.
        if (tag == .builtin and std.mem.eql(u8, slice, "@panic")) {
            const loc = tree.tokenLocation(0, tok);
            try ctx.addViolation(
                rel_path,
                loc.line + 1,
                "forbidden-pattern",
                "forbidden '@panic' in production src/ (return an error or use std.debug.assert)",
                .{},
            );
        }

        if (tag == .identifier and std.mem.eql(u8, slice, "std") and
            tok + 4 < tok_count and
            tree.tokenTag(tok + 1) == .period and
            tree.tokenTag(tok + 2) == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tok + 2), "debug") and
            tree.tokenTag(tok + 3) == .period and
            tree.tokenTag(tok + 4) == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tok + 4), "print"))
        {
            const loc = tree.tokenLocation(0, tok);
            try ctx.addViolation(
                rel_path,
                loc.line + 1,
                "forbidden-pattern",
                "forbidden 'std.debug.print' in production src/ (write to an explicit Io.Writer)",
                .{},
            );
        }

        if (tag == .identifier and
            (std.mem.eql(u8, slice, "SO_RCVTIMEO") or std.mem.eql(u8, slice, "SO_SNDTIMEO")))
        {
            const loc = tree.tokenLocation(0, tok);
            try ctx.addViolation(
                rel_path,
                loc.line + 1,
                "forbidden-pattern",
                "forbidden '{s}' in production src/ (use poll-based net_util.DeadlineIo)",
                .{slice},
            );
        }

        if (tag == .identifier and std.mem.eql(u8, slice, "SO") and
            tok + 2 < tok_count and
            tree.tokenTag(tok + 1) == .period and
            tree.tokenTag(tok + 2) == .identifier)
        {
            const opt = tree.tokenSlice(tok + 2);
            if (std.mem.eql(u8, opt, "RCVTIMEO") or std.mem.eql(u8, opt, "SNDTIMEO")) {
                const loc = tree.tokenLocation(0, tok);
                try ctx.addViolation(
                    rel_path,
                    loc.line + 1,
                    "forbidden-pattern",
                    "forbidden 'SO.{s}' in production src/ (use poll-based net_util.DeadlineIo)",
                    .{opt},
                );
            }
        }

        if (tag == .string_literal or tag == .multiline_string_literal_line) {
            if (containsIgnoreCase(slice, "claude.md")) {
                const loc = tree.tokenLocation(0, tok);
                try ctx.addViolation(
                    rel_path,
                    loc.line + 1,
                    "forbidden-pattern",
                    "forbidden 'CLAUDE.md' reference in production src/ (handz loads AGENTS.md only)",
                    .{},
                );
            }
            if ((std.mem.find(u8, slice, "SO_RCVTIMEO") != null or
                std.mem.find(u8, slice, "SO_SNDTIMEO") != null) and
                !isCompileErrorStringArg(&tree, tok))
            {
                const loc = tree.tokenLocation(0, tok);
                try ctx.addViolation(
                    rel_path,
                    loc.line + 1,
                    "forbidden-pattern",
                    "forbidden SO_RCVTIMEO/SO_SNDTIMEO literal in production src/",
                    .{},
                );
            }
        }
    }
}

fn isCompileErrorStringArg(tree: *const std.zig.Ast, tok: std.zig.Ast.TokenIndex) bool {
    if (tok < 2) return false;
    return tree.tokenTag(tok - 1) == .l_paren and
        tree.tokenTag(tok - 2) == .builtin and
        std.mem.eql(u8, tree.tokenSlice(tok - 2), "@compileError");
}

fn containsIgnoreCase(haystack: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0 or haystack.len < needle_lower.len) return false;
    const last = haystack.len - needle_lower.len + 1;
    for (0..last) |start| {
        var matched = true;
        for (0..needle_lower.len) |k| {
            if (std.ascii.toLower(haystack[start + k]) != needle_lower[k]) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

fn checkVersionParity(ctx: *LintContext) !void {
    const zon_src = try ctx.root_dir.readFileAllocOptions(
        ctx.io,
        "build.zig.zon",
        ctx.arena,
        .limited(MAX_FILE_BYTES),
        .of(u8),
        0,
    );
    var tree = try std.zig.Ast.parse(ctx.arena, zon_src, .{ .mode = .zon });
    defer tree.deinit(ctx.arena);

    if (tree.errors.len > 0) {
        const loc = tree.tokenLocation(0, tree.errors[0].token);
        try ctx.addViolation("build.zig.zon", loc.line + 1, "version", "failed to parse build.zig.zon", .{});
        return;
    }

    var version_opt: ?[]const u8 = null;
    var version_line: usize = 0;
    const tok_count = tree.tokens.len;
    for (0..tok_count) |idx_usize| {
        const tok: std.zig.Ast.TokenIndex = @intCast(idx_usize);
        if (tok + 3 < tok_count and
            tree.tokenTag(tok) == .period and
            tree.tokenTag(tok + 1) == .identifier and
            std.mem.eql(u8, tree.tokenSlice(tok + 1), "version") and
            tree.tokenTag(tok + 2) == .equal and
            tree.tokenTag(tok + 3) == .string_literal)
        {
            const raw = tree.tokenSlice(tok + 3);
            if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') {
                version_opt = raw[1 .. raw.len - 1];
                version_line = tree.tokenLocation(0, tok + 3).line + 1;
                break;
            }
        }
    }

    const version = version_opt orelse {
        try ctx.addViolation("build.zig.zon", 0, "version", "missing .version string literal in build.zig.zon", .{});
        return;
    };

    if (!isValidSemver(version)) {
        try ctx.addViolation(
            "build.zig.zon",
            version_line,
            "version",
            "invalid semver .version '{s}' in build.zig.zon",
            .{version},
        );
        return;
    }

    const changelog = ctx.root_dir.readFileAlloc(
        ctx.io,
        "CHANGELOG.md",
        ctx.arena,
        .limited(MAX_FILE_BYTES),
    ) catch {
        try ctx.addViolation("CHANGELOG.md", 0, "version", "missing CHANGELOG.md", .{});
        return;
    };

    const heading_prefix = try std.fmt.allocPrint(ctx.arena, "## [{s}]", .{version});
    var found = false;
    var lines = std.mem.splitScalar(u8, changelog, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, heading_prefix)) {
            if (line.len == heading_prefix.len or line[heading_prefix.len] == ' ' or line[heading_prefix.len] == '\t') {
                found = true;
                break;
            }
        }
    }

    if (!found) {
        try ctx.addViolation(
            "CHANGELOG.md",
            0,
            "version",
            "expected heading '{s}' matching build.zig.zon .version '{s}'",
            .{ heading_prefix, version },
        );
    }
}

fn isValidSemver(s: []const u8) bool {
    if (s.len == 0) return false;
    const core_end = std.mem.findAny(u8, s, "-+") orelse s.len;
    const core = s[0..core_end];

    var it = std.mem.splitScalar(u8, core, '.');
    var part_count: usize = 0;
    while (it.next()) |part| {
        part_count += 1;
        if (part.len == 0) return false;
        if (part.len > 1 and part[0] == '0') return false;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
    }
    if (part_count != 3) return false;

    if (core_end < s.len) {
        const suffix = s[core_end..];
        if (suffix.len < 2) return false;
        for (suffix[1..]) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '+')) return false;
        }
    }
    return true;
}

fn checkMarkdownLinks(ctx: *LintContext) !void {
    var md_files: std.ArrayList([]const u8) = .empty;
    try collectFiles(ctx.arena, ctx.io, ctx.root_dir, "", ".md", &md_files);

    for (md_files.items) |rel_path| {
        ctx.md_files_checked += 1;
        const content = try ctx.root_dir.readFileAlloc(
            ctx.io,
            rel_path,
            ctx.arena,
            .limited(MAX_FILE_BYTES),
        );
        try checkMarkdownFile(ctx, rel_path, content);
    }
}

fn checkMarkdownFile(ctx: *LintContext, rel_path: []const u8, content: []const u8) !void {
    const base_dir = std.Io.Dir.path.dirname(rel_path) orelse ".";

    var in_fence = false;
    var fence_char: u8 = 0;
    var fence_len: usize = 0;

    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");

        if (parseFenceMarker(trimmed)) |marker| {
            if (!in_fence) {
                in_fence = true;
                fence_char = marker.char;
                fence_len = marker.len;
                continue;
            } else if (marker.char == fence_char and marker.len >= fence_len and marker.rest_blank) {
                in_fence = false;
                continue;
            }
        }
        if (in_fence) continue;

        try scanMarkdownLineLinks(ctx, rel_path, base_dir, content, line, line_no);
    }
}

const FenceMarker = struct {
    char: u8,
    len: usize,
    rest_blank: bool,
};

fn parseFenceMarker(trimmed: []const u8) ?FenceMarker {
    if (trimmed.len < 3) return null;
    const ch = trimmed[0];
    if (ch != '`' and ch != '~') return null;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == ch) : (n += 1) {}
    if (n < 3) return null;
    const rest = std.mem.trim(u8, trimmed[n..], " \t");
    return .{ .char = ch, .len = n, .rest_blank = rest.len == 0 };
}

fn scanMarkdownLineLinks(
    ctx: *LintContext,
    rel_path: []const u8,
    base_dir: []const u8,
    full_content: []const u8,
    line: []const u8,
    line_no: usize,
) !void {
    var i: usize = 0;
    while (i < line.len) {
        // Skip inline code spans delimited by N backticks.
        if (line[i] == '`') {
            var ticks: usize = 0;
            while (i + ticks < line.len and line[i + ticks] == '`') : (ticks += 1) {}
            i += ticks;
            while (i < line.len) {
                if (line[i] == '`') {
                    var close_ticks: usize = 0;
                    while (i + close_ticks < line.len and line[i + close_ticks] == '`') : (close_ticks += 1) {}
                    i += close_ticks;
                    if (close_ticks == ticks) break;
                } else {
                    i += 1;
                }
            }
            continue;
        }

        if (line[i] == '\\' and i + 1 < line.len) {
            i += 2;
            continue;
        }

        if (line[i] != '[') {
            i += 1;
            continue;
        }

        // Scan balanced `[...]` label, skipping inline code spans inside labels.
        var j = i + 1;
        var bracket_depth: usize = 1;
        while (j < line.len and bracket_depth > 0) {
            if (line[j] == '\\' and j + 1 < line.len) {
                j += 2;
                continue;
            }
            if (line[j] == '`') {
                var ticks: usize = 0;
                while (j + ticks < line.len and line[j + ticks] == '`') : (ticks += 1) {}
                j += ticks;
                while (j < line.len) {
                    if (line[j] == '`') {
                        var close_ticks: usize = 0;
                        while (j + close_ticks < line.len and line[j + close_ticks] == '`') : (close_ticks += 1) {}
                        j += close_ticks;
                        if (close_ticks == ticks) break;
                    } else {
                        j += 1;
                    }
                }
                continue;
            }
            if (line[j] == '[') {
                bracket_depth += 1;
            } else if (line[j] == ']') {
                bracket_depth -= 1;
            }
            j += 1;
        }

        if (bracket_depth != 0 or j >= line.len or line[j] != '(') {
            i += 1;
            continue;
        }

        // Scan balanced `(...)` target.
        const dest_start = j + 1;
        var k = dest_start;
        var paren_depth: usize = 1;
        while (k < line.len and paren_depth > 0) {
            if (line[k] == '\\' and k + 1 < line.len) {
                k += 2;
                continue;
            }
            if (line[k] == '(') {
                paren_depth += 1;
            } else if (line[k] == ')') {
                paren_depth -= 1;
                if (paren_depth == 0) break;
            }
            k += 1;
        }

        if (paren_depth != 0) {
            i = j + 1;
            continue;
        }

        const raw_dest = std.mem.trim(u8, line[dest_start..k], " \t");
        try validateMarkdownTarget(ctx, rel_path, base_dir, full_content, raw_dest, line_no);
        i = k + 1;
    }
}

fn validateMarkdownTarget(
    ctx: *LintContext,
    rel_path: []const u8,
    base_dir: []const u8,
    full_content: []const u8,
    raw_dest: []const u8,
    line_no: usize,
) !void {
    if (raw_dest.len == 0) return;

    var dest = raw_dest;
    if (dest[0] == '<') {
        if (std.mem.findScalar(u8, dest, '>')) |gt| {
            dest = dest[1..gt];
        }
    } else if (std.mem.findAny(u8, dest, " \t")) |sp| {
        dest = dest[0..sp];
    }
    if (dest.len == 0) return;

    if (isExternalLink(dest)) return;

    const no_query = if (std.mem.findScalar(u8, dest, '?')) |q| dest[0..q] else dest;
    const hash_pos = std.mem.findScalar(u8, no_query, '#');
    const path_part = if (hash_pos) |h| no_query[0..h] else no_query;
    const frag_part = if (hash_pos) |h| no_query[h + 1 ..] else "";

    ctx.md_links_checked += 1;

    if (path_part.len == 0) {
        if (frag_part.len > 0 and !markdownHasHeadingSlug(ctx.arena, full_content, frag_part)) {
            try ctx.addViolation(
                rel_path,
                line_no,
                "markdown-link",
                "broken in-file anchor '#{s}'",
                .{frag_part},
            );
        }
        return;
    }

    const resolved = if (path_part[0] == '/')
        try std.Io.Dir.path.resolveAlloc(ctx.arena, &.{ ".", path_part[1..] })
    else
        try std.Io.Dir.path.resolveAlloc(ctx.arena, &.{ base_dir, path_part });

    if (std.mem.eql(u8, resolved, "..") or std.mem.startsWith(u8, resolved, "../")) {
        try ctx.addViolation(
            rel_path,
            line_no,
            "markdown-link",
            "relative link '{s}' escapes repository root",
            .{path_part},
        );
        return;
    }

    ctx.root_dir.access(ctx.io, resolved, .{}) catch {
        try ctx.addViolation(
            rel_path,
            line_no,
            "markdown-link",
            "broken relative link '{s}' (resolved to '{s}')",
            .{ path_part, resolved },
        );
    };
}

fn isExternalLink(dest: []const u8) bool {
    const prefixes: []const []const u8 = &.{
        "http://",
        "https://",
        "mailto:",
        "tel:",
        "data:",
        "javascript:",
        "ftp://",
        "//",
    };
    for (prefixes) |p| {
        if (dest.len >= p.len and std.ascii.eqlIgnoreCase(dest[0..p.len], p)) return true;
    }
    return false;
}

fn markdownHasHeadingSlug(arena: Allocator, content: []const u8, target_slug: []const u8) bool {
    var in_fence = false;
    var fence_char: u8 = 0;
    var fence_len: usize = 0;
    var slug_counts = std.StringHashMap(usize).init(arena);

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (parseFenceMarker(trimmed)) |marker| {
            if (!in_fence) {
                in_fence = true;
                fence_char = marker.char;
                fence_len = marker.len;
                continue;
            } else if (marker.char == fence_char and marker.len >= fence_len and marker.rest_blank) {
                in_fence = false;
                continue;
            }
        }
        if (in_fence) continue;

        if (trimmed.len < 2 or trimmed[0] != '#') continue;
        var hashes: usize = 0;
        while (hashes < trimmed.len and trimmed[hashes] == '#') : (hashes += 1) {}
        if (hashes == 0 or hashes > 6 or hashes >= trimmed.len or trimmed[hashes] != ' ') continue;

        const heading_text = std.mem.trim(u8, trimmed[hashes + 1 ..], " \t#");
        const base_slug = githubHeadingSlug(arena, heading_text) catch continue;
        const gop = slug_counts.getOrPut(base_slug) catch continue;
        const candidate = if (!gop.found_existing) blk: {
            gop.value_ptr.* = 0;
            break :blk base_slug;
        } else blk: {
            gop.value_ptr.* += 1;
            break :blk std.fmt.allocPrint(arena, "{s}-{d}", .{ base_slug, gop.value_ptr.* }) catch continue;
        };
        if (std.ascii.eqlIgnoreCase(candidate, target_slug)) return true;
    }
    return false;
}

fn githubHeadingSlug(arena: Allocator, heading: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (heading) |c| {
        if (std.ascii.isAlphanumeric(c)) {
            try buf.append(arena, std.ascii.toLower(c));
        } else if (c == ' ' or c == '-') {
            try buf.append(arena, '-');
        } else if (c == '_') {
            try buf.append(arena, '_');
        }
    }
    return buf.toOwnedSlice(arena);
}

test "sans-io forbids std.heap.page_allocator in non-test src/core only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var bad_ctx = LintContext{
        .arena = arena.allocator(),
        .io = std.testing.io,
        .root_dir = std.Io.Dir.cwd(),
    };
    try checkSingleZigFile(
        &bad_ctx,
        "src/core/bad.zig",
        "const std = @import(\"std\");\npub fn f() []u8 { return std.heap.page_allocator.alloc(u8, 1) catch unreachable; }\n",
    );
    try std.testing.expectEqual(@as(usize, 1), bad_ctx.violations.items.len);
    try std.testing.expectEqualStrings("sans-io", bad_ctx.violations.items[0].rule);
    try std.testing.expect(std.mem.find(u8, bad_ctx.violations.items[0].message, "std.heap.page_allocator") != null);

    var ok_ctx = LintContext{
        .arena = arena.allocator(),
        .io = std.testing.io,
        .root_dir = std.Io.Dir.cwd(),
    };
    try checkSingleZigFile(
        &ok_ctx,
        "src/core/ok.zig",
        "const std = @import(\"std\");\npub fn f(a: std.mem.Allocator) std.heap.ArenaAllocator { return std.heap.ArenaAllocator.init(a); }\ntest \"t\" { _ = std.heap.page_allocator; }\n",
    );
    try checkSingleZigFile(
        &ok_ctx,
        "src/native/ok.zig",
        "const std = @import(\"std\");\npub fn f() std.mem.Allocator { return std.heap.page_allocator; }\n",
    );
    try std.testing.expectEqual(@as(usize, 0), ok_ctx.violations.items.len);
}
