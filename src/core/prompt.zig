const std = @import("std");
const Allocator = std.mem.Allocator;
const json_util = @import("json_util.zig");
const output_mod = @import("output.zig");

pub const utf8FloorBoundary = output_mod.utf8FloorBoundary;
pub const utf8CeilBoundary = output_mod.utf8CeilBoundary;

const PROMPT_PREFIX =
    "You are a coding agent. You run inside a minimal framework: one loop that sends this conversation to you, executes the tools you call, and appends their results. Nothing else is decided for you. How you approach the task, how you use your context, and so on are all yours to manage. We do not restrict how you complete the task; your goal is to complete it as efficiently and accurately as possible, giving it your best effort.\n" ++
    "\n" ++
    "Tool: bash.\n" ++
    "\n";

const PROMPT_DURABLE_CONTEXT_NOTE =
    "Your editable context is stored in {transcript_path}. The framework writes it after every turn. You can edit it to remove, shorten or reorganize anything; if the file changes, your version is what gets sent next. Unchanged prefixes are cached across turns; editing an earlier item invalidates the cache from that point forward. ";

const PROMPT_SUFFIX =
    "To view an image, run `hz attach <path>` via bash; you will see it on the next turn.\n" ++
    "\n" ++
    "After each turn the framework appends one line with the turn number, the current context size, tokens and cost so far, and elapsed time. When the task is done, reply without calling a tool: that reply ends the task, so say what was produced and where.\n";

/// Durable system prompt (references editable `{transcript_path}`).
pub const PROMPT_MD = PROMPT_PREFIX ++ PROMPT_DURABLE_CONTEXT_NOTE ++ PROMPT_SUFFIX;

/// Ephemeral system prompt (omits `{transcript_path}` editing instructions when no transcript file is persisted).
pub const PROMPT_MD_EPHEMERAL = PROMPT_PREFIX ++ PROMPT_SUFFIX;

pub const INTERACTIVE_NOTE =
    "\nThis is an interactive session with a person. A reply without a tool call ends your turn and is " ++
    "shown to them; their next message continues the session.\n";

pub const PROGRESS_PROMPT =
    "\n## Progress updates\n" ++
    "Before your first tool call, state in one sentence what you are about to do. While working, give short updates at\n" ++
    "key moments: when you find something, change direction, or hit a blocker. Brief is good; silent is not. One sentence\n" ++
    "per update is almost always enough. Use the person's language.\n" ++
    "Share useful findings, decisions and next steps, not your internal deliberation. Group related operations into one\n" ++
    "update rather than narrating each tool call. Do not invent progress or repeat an update when nothing has changed.\n" ++
    "Before a lengthy operation, briefly say what you are doing and why. If work remains, include your update with the\n" ++
    "next tool call in the same response: a reply without a tool call ends your turn. Finish with the result, not a promise\n" ++
    "to keep working.\n";

pub const PROGRESS_REMINDER =
    "[harness] The user hasn't heard from you in a while. As you continue, keep them updated when there's " ++
    "something to tell: a finding, a change of plan, or a blocker. One short sentence is enough; don't " ++
    "narrate internal deliberation or invent progress. If work remains, include the update with your next " ++
    "tool call in the same response.";

pub const SILENT_RESPONSES: u32 = 5;
pub const SILENT_MS: i64 = 60_000;
pub const MAX_REMINDERS: u32 = 3;

pub const ProgressReminder = struct {
    since_ms: i64,
    silent: u32 = 0,
    sent: u32 = 0,

    pub fn init(now_ms: i64) ProgressReminder {
        return .{ .since_ms = now_ms };
    }

    pub fn observe(self: *ProgressReminder, text: []const u8, now_ms: i64) void {
        if (std.mem.trim(u8, text, " \t\r\n").len > 0) {
            self.since_ms = now_ms;
            self.silent = 0;
            self.sent = 0;
        } else {
            self.silent += 1;
        }
    }

    pub fn note(self: *ProgressReminder, now_ms: i64) ?[]const u8 {
        if (self.silent == 0 or self.sent >= MAX_REMINDERS) return null;
        if (self.silent < SILENT_RESPONSES and (now_ms - self.since_ms) < SILENT_MS) return null;
        self.sent += 1;
        self.silent = 0;
        self.since_ms = now_ms;
        return PROGRESS_REMINDER;
    }
};

pub const ShellMode = enum {
    login,
    fast,
    persistent,

    pub fn label(self: ShellMode) []const u8 {
        return switch (self) {
            .login => "bash -lc",
            .fast => "bash --norc --noprofile -c",
            .persistent => "bash --norc --noprofile (persistent)",
        };
    }

    pub fn fromString(s: []const u8) ShellMode {
        if (std.ascii.eqlIgnoreCase(s, "login")) return .login;
        if (std.ascii.eqlIgnoreCase(s, "persistent")) return .persistent;
        if (std.ascii.eqlIgnoreCase(s, "fast")) return .fast;
        return .fast;
    }
};

pub const RenderPromptOpts = struct {
    template: []const u8 = PROMPT_MD,
    transcript_path: []const u8 = "transcript.json",
    interactive: bool = false,
    progress_updates: bool = false,
    ephemeral: bool = false,
};

pub fn renderPromptOpts(allocator: Allocator, opts: RenderPromptOpts) ![]u8 {
    if (opts.ephemeral and std.mem.eql(u8, opts.template, PROMPT_MD)) {
        // Slice `PROMPT_MD` directly so the duplicate `PROMPT_MD_EPHEMERAL` string is not linked into `.rodata`.
        const suffix_start = PROMPT_PREFIX.len + PROMPT_DURABLE_CONTEXT_NOTE.len;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, PROMPT_MD[0..PROMPT_PREFIX.len]);
        try out.appendSlice(allocator, PROMPT_MD[suffix_start..]);
        if (opts.interactive) {
            try out.appendSlice(allocator, INTERACTIVE_NOTE);
        }
        if (opts.progress_updates) {
            try out.appendSlice(allocator, PROGRESS_PROMPT);
        }
        return out.toOwnedSlice(allocator);
    }
    return renderPrompt(
        allocator,
        opts.template,
        opts.transcript_path,
        opts.interactive,
        opts.progress_updates,
    );
}

pub fn renderPrompt(
    allocator: Allocator,
    template: []const u8,
    transcript_path: []const u8,
    interactive: bool,
    progress_updates: bool,
) ![]u8 {
    const step1 = try replaceAll(allocator, template, "{transcript_path}", transcript_path);
    defer allocator.free(step1);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, step1);
    if (interactive and std.mem.indexOf(u8, step1, "interactive session with a person") == null) {
        try out.appendSlice(allocator, INTERACTIVE_NOTE);
    }
    if (progress_updates) {
        try out.appendSlice(allocator, PROGRESS_PROMPT);
    }
    return out.toOwnedSlice(allocator);
}

fn replaceAll(allocator: Allocator, haystack: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0) return allocator.dupe(u8, haystack);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, i, needle)) |pos| {
        try out.appendSlice(allocator, haystack[i..pos]);
        try out.appendSlice(allocator, replacement);
        i = pos + needle.len;
    }
    try out.appendSlice(allocator, haystack[i..]);
    return out.toOwnedSlice(allocator);
}

/// Minimal single-tool `bash` specification (Responses shape, adapted by Anthropic/Chat providers).
pub fn bashToolSpecs(allocator: Allocator, user: []const u8, shell_mode: ShellMode) !json_util.Value {
    return bashToolSpecsWithTimeout(allocator, user, shell_mode, 120);
}

pub fn bashToolSpecsWithTimeout(
    allocator: Allocator,
    user: []const u8,
    shell_mode: ShellMode,
    default_timeout_s: u32,
) !json_util.Value {
    const desc = try std.fmt.allocPrint(
        allocator,
        "Run a bash command ({s}) as {s} in the working directory. Returns combined stdout+stderr and the " ++
            "exit code; the process group is killed after timeout_s seconds (default {d}s). For a job that " ++
            "should keep running, start it detached and log to a file: nohup CMD > LOG 2>&1 &  then read LOG later.",
        .{ shell_mode.label(), user, default_timeout_s },
    );
    defer allocator.free(desc);

    var cmd_prop: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &cmd_prop, "type", "string");

    var timeout_prop: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &timeout_prop, "type", "integer");
    try json_util.putString(allocator, &timeout_prop, "description", "seconds before the command is killed");

    var props: json_util.ObjectMap = .empty;
    try json_util.putValue(allocator, &props, "command", .{ .object = cmd_prop });
    try json_util.putValue(allocator, &props, "timeout_s", .{ .object = timeout_prop });

    var req = json_util.Array.init(allocator);
    try req.append(.{ .string = try allocator.dupe(u8, "command") });

    var params: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &params, "type", "object");
    try json_util.putValue(allocator, &params, "properties", .{ .object = props });
    try json_util.putValue(allocator, &params, "required", .{ .array = req });
    try json_util.putBool(allocator, &params, "additionalProperties", false);

    var tool: json_util.ObjectMap = .empty;
    try json_util.putString(allocator, &tool, "type", "function");
    try json_util.putString(allocator, &tool, "name", "bash");
    try json_util.putString(allocator, &tool, "description", desc);
    try json_util.putValue(allocator, &tool, "parameters", .{ .object = params });

    var arr = json_util.Array.init(allocator);
    try arr.append(.{ .object = tool });
    return .{ .array = arr };
}

pub const FrontMatter = struct {
    name: ?[]u8 = null,
    description: ?[]u8 = null,

    pub fn deinit(self: *FrontMatter, allocator: Allocator) void {
        if (self.name) |n| allocator.free(n);
        if (self.description) |d| allocator.free(d);
    }
};

/// Parses YAML `---` frontmatter (`name` & `description`, supporting folded `>` / `|` indented continuations).
pub fn parseFrontMatter(allocator: Allocator, text: []const u8) !FrontMatter {
    var lines = std.mem.splitScalar(u8, text, '\n');
    const first = lines.next() orelse return .{};
    if (!std.mem.eql(u8, std.mem.trim(u8, first, " \t\r"), "---")) return .{};

    var name_buf: std.ArrayList(u8) = .empty;
    defer name_buf.deinit(allocator);
    var desc_buf: std.ArrayList(u8) = .empty;
    defer desc_buf.deinit(allocator);
    var has_name = false;
    var has_desc = false;
    var active: enum { none, name, description, other } = .none;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t"), "---")) break;

        if (active != .none and line.len > 0 and (line[0] == ' ' or line[0] == '\t')) {
            const piece = std.mem.trim(u8, line, " \t");
            if (piece.len > 0) {
                switch (active) {
                    .name => {
                        if (name_buf.items.len > 0) try name_buf.append(allocator, ' ');
                        try name_buf.appendSlice(allocator, piece);
                    },
                    .description => {
                        if (desc_buf.items.len > 0) try desc_buf.append(allocator, ' ');
                        try desc_buf.appendSlice(allocator, piece);
                    },
                    else => {},
                }
            }
            continue;
        }

        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        if (key.len == 0 or key[0] == '#') continue;
        var val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.mem.eql(u8, val, ">") or std.mem.eql(u8, val, "|") or
            std.mem.eql(u8, val, ">-") or std.mem.eql(u8, val, "|-"))
        {
            val = "";
        } else {
            val = std.mem.trim(u8, val, "\"'");
        }

        if (std.mem.eql(u8, key, "name")) {
            active = .name;
            has_name = true;
            name_buf.clearRetainingCapacity();
            try name_buf.appendSlice(allocator, val);
        } else if (std.mem.eql(u8, key, "description")) {
            active = .description;
            has_desc = true;
            desc_buf.clearRetainingCapacity();
            try desc_buf.appendSlice(allocator, val);
        } else {
            active = .other;
        }
    }

    return .{
        .name = if (has_name) try allocator.dupe(u8, std.mem.trim(u8, name_buf.items, " \t")) else null,
        .description = if (has_desc) try allocator.dupe(u8, std.mem.trim(u8, desc_buf.items, " \t")) else null,
    };
}

pub const InstructionFile = struct {
    path: []const u8,
    content: []const u8,
};

pub const SkillEntry = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
};

pub const ContextInput = struct {
    cwd: []const u8,
    os_name: []const u8,
    arch: []const u8,
    shell_name: []const u8,
    shell_mode: ShellMode = .login,
    date_ymd: []const u8,
    git_root: ?[]const u8 = null,
    user_instructions: ?InstructionFile = null,
    project_instructions: []const InstructionFile = &.{}, // AGENTS.md ONLY
    skills: []const SkillEntry = &.{},
    mcp_servers: []const []const u8 = &.{},
    mcp_command: []const u8 = "hz mcp",
    max_file_chars: usize = 40_000,
};

/// Builds the `<context>...</context>\n\n` prefix with environment metadata, instructions, skills, and MCP servers.
pub fn buildContextBlock(allocator: Allocator, input: ContextInput) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "<context>\n<environment>\n");
    try out.print(allocator, "cwd: {s}\nos: {s} ({s})\nshell: {s} (commands run in {s})\ndate: {s}", .{
        input.cwd,
        input.os_name,
        input.arch,
        input.shell_name,
        input.shell_mode.label(),
        input.date_ymd,
    });
    if (input.git_root) |gr| {
        try out.print(allocator, "\ngit repository: {s}", .{gr});
    }
    try out.appendSlice(allocator, "\n</environment>");

    if (input.user_instructions) |uf| {
        try appendInstructionTag(allocator, &out, "user_instructions", uf, input.max_file_chars);
    }
    for (input.project_instructions) |pf| {
        try appendInstructionTag(allocator, &out, "project_instructions", pf, input.max_file_chars);
    }

    if (input.skills.len > 0) {
        try out.appendSlice(
            allocator,
            "\n<skills>\nInstructions the person keeps for particular kinds of task, one file each. Read a file when your task matches its description.",
        );
        for (input.skills) |sk| {
            try out.print(allocator, "\n- {s}: {s} ({s})", .{ sk.name, sk.description, sk.path });
        }
        try out.appendSlice(allocator, "\n</skills>");
    }

    if (input.mcp_servers.len > 0) {
        try out.print(
            allocator,
            "\n<mcp_servers>\nMCP servers the person has set up, reached from bash: `{s} tools <server>` lists a server's tools, `{s} tools <server> <tool>` shows one with its input schema, and `{s} call <server> <tool> '<JSON arguments>'` calls it.",
            .{ input.mcp_command, input.mcp_command, input.mcp_command },
        );
        for (input.mcp_servers) |name| {
            try out.print(allocator, "\n- {s}", .{name});
        }
        try out.appendSlice(allocator, "\n</mcp_servers>");
    }

    try out.appendSlice(allocator, "\n</context>\n\n");
    return out.toOwnedSlice(allocator);
}

fn appendInstructionTag(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    tag: []const u8,
    file: InstructionFile,
    max_chars: usize,
) !void {
    try out.print(allocator, "\n<{s} path=\"{s}\">\n", .{ tag, file.path });
    const trimmed = std.mem.trim(u8, file.content, " \t\r\n");
    if (trimmed.len > max_chars) {
        const cut = utf8FloorBoundary(trimmed, max_chars);
        try out.appendSlice(allocator, trimmed[0..cut]);
        try out.print(allocator, "\n…[truncated; full file: {s}]", .{file.path});
    } else {
        try out.appendSlice(allocator, trimmed);
    }
    try out.print(allocator, "\n</{s}>", .{tag});
}

/// Tail-biased line-aligned truncation (`\n…[{removed} chars truncated{where}]…\n`), UTF-8 safe.
pub fn truncateMiddle(allocator: Allocator, text: []const u8, limit: usize, full_path: ?[]const u8) ![]u8 {
    return output_mod.truncateTailBiased(allocator, text, limit, full_path);
}

// ---- shell_environment_policy ----

pub const CORE_ENV = [_][]const u8{
    "HOME",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "LOGNAME",
    "PATH",
    "SHELL",
    "TERM",
    "TMPDIR",
    "USER",
    "TZ",
    "HANDZ_HOME",
    "HANDZ_SESSION",
    "HANDZ_MAX_DEPTH",
};

pub const DEFAULT_ENV_EXCLUDES = [_][]const u8{ "*KEY*", "*SECRET*", "*TOKEN*" };

pub const EnvPair = struct {
    key: []const u8,
    val: []const u8,
};

pub const EnvInherit = enum { all, core, none };

pub const EnvPolicy = struct {
    inherit: EnvInherit = .all,
    ignore_default_excludes: bool = true,
    exclude: []const []const u8 = &.{},
    include_only: []const []const u8 = &.{},
    set: []const EnvPair = &.{},
};

pub fn filterEnv(allocator: Allocator, env: []const EnvPair, policy_opt: ?EnvPolicy) ![]EnvPair {
    if (policy_opt == null) {
        const copy = try allocator.alloc(EnvPair, env.len);
        @memcpy(copy, env);
        return copy;
    }
    const policy = policy_opt.?;
    var out: std.ArrayList(EnvPair) = .empty;
    errdefer out.deinit(allocator);

    for (env) |pair| {
        const keep_base = switch (policy.inherit) {
            .all => true,
            .none => false,
            .core => isCoreEnv(pair.key),
        };
        if (!keep_base) continue;

        var excluded = false;
        if (!policy.ignore_default_excludes) {
            for (DEFAULT_ENV_EXCLUDES) |pat| {
                if (globMatchIgnoreCase(pair.key, pat)) {
                    excluded = true;
                    break;
                }
            }
        }
        if (!excluded) {
            for (policy.exclude) |pat| {
                if (globMatchIgnoreCase(pair.key, pat)) {
                    excluded = true;
                    break;
                }
            }
        }
        if (excluded) continue;

        if (policy.include_only.len > 0) {
            var matched = false;
            for (policy.include_only) |pat| {
                if (globMatchIgnoreCase(pair.key, pat)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        try out.append(allocator, pair);
    }

    for (policy.set) |override| {
        var replaced = false;
        for (out.items) |*item| {
            if (std.mem.eql(u8, item.key, override.key)) {
                item.val = override.val;
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            try out.append(allocator, override);
        }
    }

    return out.toOwnedSlice(allocator);
}

fn isCoreEnv(key: []const u8) bool {
    for (CORE_ENV) |k| {
        if (std.mem.eql(u8, key, k)) return true;
    }
    return false;
}

/// Simple fnmatch-style `*` and `?` case-insensitive glob matcher.
pub fn globMatchIgnoreCase(text: []const u8, pattern: []const u8) bool {
    var ti: usize = 0;
    var pi: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or std.ascii.toUpper(pattern[pi]) == std.ascii.toUpper(text[ti]))) {
            ti += 1;
            pi += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '*') : (pi += 1) {}
    return pi == pattern.len;
}

test "prompt rendering, bash schema, frontmatter, truncateMiddle, and filterEnv" {
    const gpa = std.testing.allocator;

    const rendered = try renderPrompt(gpa, PROMPT_MD, "/tmp/sess/transcript.json", true, true);
    defer gpa.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "/tmp/sess/transcript.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Unchanged prefixes are cached across turns") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "hz attach <path>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "interactive session with a person") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "## Progress updates") != null);

    const eph = try renderPromptOpts(gpa, .{ .ephemeral = true, .transcript_path = "/tmp/unused.json" });
    defer gpa.free(eph);
    try std.testing.expectEqualStrings(PROMPT_MD_EPHEMERAL, eph);
    try std.testing.expect(std.mem.indexOf(u8, eph, "transcript") == null);
    try std.testing.expect(std.mem.indexOf(u8, eph, "hz attach <path>") != null);

    const custom = try renderPrompt(gpa, "Use {transcript_path}", "/t.json", false, false);
    defer gpa.free(custom);
    try std.testing.expectEqualStrings("Use /t.json", custom);

    try std.testing.expectEqual(ShellMode.login, ShellMode.fromString("login"));
    try std.testing.expectEqual(ShellMode.fast, ShellMode.fromString("fast"));
    try std.testing.expectEqual(ShellMode.persistent, ShellMode.fromString("persistent"));
    try std.testing.expectEqual(ShellMode.persistent, ShellMode.fromString("PERSISTENT"));
    try std.testing.expectEqual(ShellMode.fast, ShellMode.fromString("other"));
    try std.testing.expectEqual(ShellMode.fast, ShellMode.fromString(""));
    try std.testing.expectEqualStrings("bash --norc --noprofile (persistent)", ShellMode.persistent.label());

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const tools = try bashToolSpecsWithTimeout(arena.allocator(), "alice", .fast, 300);
    const tools_json = try json_util.stringify(arena.allocator(), tools);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "bash --norc --noprofile -c") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "(default 300s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "config.json") == null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "\"required\":[\"command\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "\"properties\":{\"command\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "\"description\":{\"type\":\"string\"") == null);

    const def_tools = try bashToolSpecs(arena.allocator(), "bob", .login);
    const def_tools_json = try json_util.stringify(arena.allocator(), def_tools);
    try std.testing.expect(std.mem.indexOf(u8, def_tools_json, "(default 120s)") != null);

    var fm = try parseFrontMatter(gpa, "---\nname: zig-dev\ndescription: >\n  Build and test\n  Zig repos.\n---\nbody");
    defer fm.deinit(gpa);
    try std.testing.expectEqualStrings("zig-dev", fm.name.?);
    try std.testing.expectEqualStrings("Build and test Zig repos.", fm.description.?);

    const trunc = try truncateMiddle(gpa, "abcdefghij", 4, "/tmp/out.txt");
    defer gpa.free(trunc);
    try std.testing.expectEqualStrings("a\n…[6 chars truncated; full output: /tmp/out.txt]…\nhij", trunc);

    const env = [_]EnvPair{
        .{ .key = "PATH", .val = "/usr/bin" },
        .{ .key = "OPENAI_API_KEY", .val = "secret" },
        .{ .key = "FOO", .val = "bar" },
    };
    const filtered = try filterEnv(gpa, &env, .{
        .inherit = .all,
        .ignore_default_excludes = false,
        .set = &.{.{ .key = "ADDED", .val = "1" }},
    });
    defer gpa.free(filtered);
    try std.testing.expectEqual(@as(usize, 3), filtered.len);
    try std.testing.expectEqualStrings("PATH", filtered[0].key);
    try std.testing.expectEqualStrings("FOO", filtered[1].key);
    try std.testing.expectEqualStrings("ADDED", filtered[2].key);

    const core_env = [_]EnvPair{
        .{ .key = "PATH", .val = "/usr/bin" },
        .{ .key = "HANDZ_MAX_DEPTH", .val = "2" },
        .{ .key = "UNRELATED", .val = "drop" },
    };
    const core_filtered = try filterEnv(gpa, &core_env, .{ .inherit = .core });
    defer gpa.free(core_filtered);
    try std.testing.expectEqual(@as(usize, 2), core_filtered.len);
    try std.testing.expectEqualStrings("PATH", core_filtered[0].key);
    try std.testing.expectEqualStrings("HANDZ_MAX_DEPTH", core_filtered[1].key);

    var rem = ProgressReminder.init(0);
    for (0..4) |_| rem.observe("", 10_000);
    try std.testing.expect(rem.note(10_000) == null);
    rem.observe("", 10_000);
    try std.testing.expect(rem.note(10_000) != null);
    try std.testing.expect(rem.note(10_000) == null);
}
