const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const http_server = @import("http_server.zig");
const signal_guard = @import("signal_guard.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const pmod = core.providers.mod;
const store = native.store;
const auth = native.auth;
const runner = native.runner;

pub const Value = json_util.Value;

pub const UsageJson = struct {
    turns: i64,
    model_calls: i64,
    tool_calls: i64,
    input_tokens: i64,
    cached_tokens: i64,
    cache_write_tokens: i64,
    output_tokens: i64,
    reasoning_tokens: i64,
    /// JSON number when known, explicit JSON `null` otherwise (`json_util.writeAny` omits `?f64` nulls).
    cost_usd: Value,
};

fn clampI64(v: u64) i64 {
    return @intCast(@min(v, @as(u64, std.math.maxInt(i64))));
}

/// Zero-DOM usage projection matching `core.meter.Meta.toUsageObject` field-for-field.
pub fn usageJson(meta: core.meter.Meta) UsageJson {
    return .{
        .turns = clampI64(meta.turn),
        .model_calls = clampI64(meta.model_calls),
        .tool_calls = clampI64(meta.tool_calls),
        .input_tokens = clampI64(meta.input_tokens),
        .cached_tokens = clampI64(meta.cached_tokens),
        .cache_write_tokens = clampI64(meta.cache_write_tokens),
        .output_tokens = clampI64(meta.output_tokens),
        .reasoning_tokens = clampI64(meta.reasoning_tokens),
        .cost_usd = if (meta.knownCost()) |c| .{ .float = c } else .null,
    };
}

pub const HeaderKV = struct {
    name: []const u8,
    value: []const u8,
};

fn nonEmptyStr(obj: Value, key: []const u8) ?[]const u8 {
    const s = json_util.getString(obj, key) orelse return null;
    return if (s.len > 0) s else null;
}

fn positiveFloat(obj: Value, key: []const u8) ?f64 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return switch (v) {
        .float => |f| if (std.math.isFinite(f) and f > 0.0) f else null,
        .integer => |n| if (n > 0) @floatFromInt(n) else null,
        else => null,
    };
}

fn positiveU64(obj: Value, key: []const u8) ?u64 {
    const n = json_util.getInt(obj, key) orelse return null;
    return if (n > 0) @intCast(n) else null;
}

fn positiveClampedU32(obj: Value, key: []const u8, min_val: i64, max_val: i64) ?u32 {
    const n = json_util.getInt(obj, key) orelse return null;
    return if (n > 0) @intCast(std.math.clamp(n, min_val, max_val)) else null;
}

/// Strings are borrowed until `dupe`; only owned copies need `deinit`.
pub const TurnOverrides = struct {
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    speed: ?[]const u8 = null,
    service_tier: ?[]const u8 = null,
    shell_mode: ?core.prompt.ShellMode = null,
    ws_mode: ?harness.WsMode = null,
    persist_mode: ?store.PersistMode = null,
    parallel_tools: ?u8 = null,
    max_turns: ?u64 = null,
    max_cost_usd: ?f64 = null,
    bash_timeout_s: ?u32 = null,
    compaction_mode: ?core.compaction.CompactionMode = null,
    compaction_threshold: ?u64 = null,
    provider_override: ?pmod.ProviderKind = null,
    api_base: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    auth_mode: ?harness.AuthMode = null,
    max_output_tokens: ?u64 = null,
    stream: ?bool = null,
    context_window: ?u64 = null,
    raw_output: ?bool = null,

    const string_fields = .{ "model", "effort", "speed", "service_tier", "api_base", "api_key_env" };

    pub fn parseJson(obj: Value) TurnOverrides {
        var overrides: CliOverrides = .{};
        overrides.applyJson(obj);
        return fromCli(overrides);
    }

    pub fn fromCli(overrides: CliOverrides) TurnOverrides {
        return .{
            .model = overrides.model,
            .effort = overrides.effort,
            .speed = overrides.speed,
            .service_tier = overrides.service_tier,
            .shell_mode = if (overrides.shell_mode) |sm| core.prompt.ShellMode.fromString(sm) else null,
            .ws_mode = if (overrides.ws_mode) |wm| harness.WsMode.fromString(wm) else null,
            .persist_mode = if (overrides.persist_mode) |pm| store.PersistMode.fromString(pm) else null,
            .parallel_tools = overrides.parallel_tools,
            .max_turns = overrides.max_turns,
            .max_cost_usd = overrides.max_cost_usd,
            .bash_timeout_s = overrides.bash_timeout_s,
            .compaction_mode = overrides.compaction_mode,
            .compaction_threshold = overrides.compaction_threshold,
            .max_output_tokens = overrides.max_output_tokens,
            .stream = overrides.stream,
            .context_window = overrides.context_window,
            .raw_output = overrides.raw_output,
        };
    }

    pub fn dupe(self: TurnOverrides, allocator: Allocator) !TurnOverrides {
        var out = self;
        inline for (string_fields) |name| @field(out, name) = null;
        errdefer out.deinit(allocator);
        inline for (string_fields) |name| {
            if (@field(self, name)) |v| @field(out, name) = try allocator.dupe(u8, v);
        }
        return out;
    }

    pub fn deinit(self: *TurnOverrides, allocator: Allocator) void {
        inline for (string_fields) |name| {
            if (@field(self, name)) |v| allocator.free(v);
        }
        self.* = .{};
    }

    pub fn applyToRunOptions(self: *const TurnOverrides, opts: *runner.RunOptions) void {
        opts.model_override = self.model;
        opts.effort_override = self.effort;
        opts.persist_mode_override = self.persist_mode;
        opts.ws_mode_override = self.ws_mode;
        opts.shell_mode_override = self.shell_mode;
        opts.parallel_tools_override = self.parallel_tools;
        opts.speed_override = self.speed;
        opts.service_tier_override = self.service_tier;
        opts.max_turns_override = self.max_turns;
        opts.max_cost_override = self.max_cost_usd;
        opts.bash_timeout_override = self.bash_timeout_s;
        opts.compaction_mode_override = self.compaction_mode;
        opts.compaction_threshold_override = self.compaction_threshold;
        opts.provider_override = self.provider_override;
        if (self.api_base) |v| opts.api_base_override = v;
        if (self.api_key_env) |v| opts.api_key_env_override = v;
        if (self.auth_mode) |v| opts.auth_mode_override = v;
        opts.max_output_tokens_override = self.max_output_tokens;
        opts.stream_override = self.stream;
        opts.context_window_override = self.context_window;
        opts.raw_output_override = self.raw_output;
    }

    /// Resolves a per-turn `"provider"` override (preset or wire name) against an existing session's
    /// endpoint config so `hz serve`, `hz mcp-serve`, and `hz acp` apply full 1:1 lane defaults
    /// (`api_base`, `api_key_env`, `auth_mode`, default `model`) identically to CLI `--resume`.
    /// Returned borrowed slices remain valid until `dupe`.
    pub fn applyResumeProviderJson(
        self: *TurnOverrides,
        allocator: Allocator,
        io: Io,
        session_dir: []const u8,
        obj: Value,
    ) error{ OutOfMemory, UnknownProvider }!void {
        if (obj != .object) return;
        const pv = obj.object.get("provider") orelse return;
        const raw_prov = switch (pv) {
            .null => return,
            .string => |s| blk: {
                const trimmed = std.mem.trim(u8, s, " \t\r\n");
                if (trimmed.len == 0) return;
                break :blk trimmed;
            },
            else => return error.UnknownProvider,
        };
        const req_api_base = nonEmptyStr(obj, "api_base") orelse self.api_base;
        const req_key_env = nonEmptyStr(obj, "api_key_env") orelse self.api_key_env;
        const req_auth: ?[]const u8 = if (nonEmptyStr(obj, "auth")) |a|
            (parseAuthModeValue(a) orelse a)
        else if (self.auth_mode) |am|
            am.toString()
        else
            null;
        var ep = readExistingSessionEndpoint(allocator, io, session_dir);
        defer ep.deinit(allocator);
        var resolved = try resolveResumeOverrides(allocator, .{
            .provider = raw_prov,
            .model = self.model,
            .api_base = req_api_base,
            .api_key_env = req_key_env,
            .auth_mode = req_auth,
        }, ep.provider, ep.api_base);
        defer resolved.deinit(allocator);
        self.provider_override = resolved.provider_override;
        if (resolved.model_override) |m| self.model = m;
        if (resolved.api_base_override) |ab| self.api_base = ab;
        if (resolved.api_key_env_override) |ake| self.api_key_env = ake;
        if (resolved.auth_mode_override) |am| self.auth_mode = am;
    }
};

pub const CliOverrides = struct {
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    speed: ?[]const u8 = null,
    service_tier: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    api_base: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    auth_mode: ?[]const u8 = null,
    shell_mode: ?[]const u8 = null,
    persist_mode: ?[]const u8 = null,
    ws_mode: ?[]const u8 = null,
    parallel_tools: ?u8 = null,
    max_output_tokens: ?u64 = null,
    max_turns: ?u64 = null,
    max_cost_usd: ?f64 = null,
    bash_timeout_s: ?u32 = null,
    context_window: ?u64 = null,
    compaction_mode: ?core.compaction.CompactionMode = null,
    compaction_threshold: ?u64 = null,
    raw_output: ?bool = null,
    engine_plugin: ?[]const u8 = null,
    engine_config: ?[]const u8 = null,
    stream: ?bool = null,
    no_project_instructions: bool = false,
    steerable: bool = false,
    headers: []const HeaderKV = &.{},

    /// Merges non-empty override fields from a JSON object (`hz serve`, `hz acp`,
    /// `hz mcp-serve`) onto `self` without clobbering unset defaults.
    /// Returned string slices borrow from `obj`.
    pub fn applyJson(self: *CliOverrides, obj: Value) void {
        if (obj != .object) return;
        if (nonEmptyStr(obj, "model")) |v| self.model = v;
        if (nonEmptyStr(obj, "effort") orelse nonEmptyStr(obj, "reasoning_effort")) |v| self.effort = v;
        if (nonEmptyStr(obj, "speed")) |v| self.speed = v;
        if (nonEmptyStr(obj, "service_tier")) |v| self.service_tier = v;
        if (nonEmptyStr(obj, "provider")) |v| self.provider = v;
        if (nonEmptyStr(obj, "api_base")) |v| self.api_base = v;
        if (nonEmptyStr(obj, "api_key_env")) |v| self.api_key_env = v;
        if (nonEmptyStr(obj, "auth")) |v| self.auth_mode = v;
        if (nonEmptyStr(obj, "shell_mode")) |v| self.shell_mode = v;
        if (nonEmptyStr(obj, "persist_mode") orelse nonEmptyStr(obj, "persist")) |v| self.persist_mode = v;
        if (nonEmptyStr(obj, "ws_mode")) |v| self.ws_mode = v;
        if (json_util.getInt(obj, "parallel_tools")) |pt| {
            self.parallel_tools = @intCast(std.math.clamp(pt, 1, 8));
        }
        if (positiveU64(obj, "max_output_tokens")) |n| self.max_output_tokens = n;
        if (positiveU64(obj, "max_turns")) |n| self.max_turns = n;
        if (positiveFloat(obj, "max_cost") orelse positiveFloat(obj, "max_cost_usd")) |c| {
            self.max_cost_usd = c;
        }
        if (positiveClampedU32(obj, "bash_timeout_s", 1, 86400)) |n| self.bash_timeout_s = n;
        if (positiveU64(obj, "context_window")) |n| self.context_window = n;
        if (nonEmptyStr(obj, "compaction")) |v| {
            if (core.compaction.CompactionMode.fromString(v)) |cm| self.compaction_mode = cm;
        }
        if (positiveU64(obj, "compaction_threshold")) |n| self.compaction_threshold = n;
        if (json_util.getBool(obj, "raw_output")) |b| self.raw_output = b;
        if (nonEmptyStr(obj, "engine_plugin")) |v| self.engine_plugin = v;
        if (nonEmptyStr(obj, "engine_config")) |v| self.engine_config = v;
        if (json_util.getBool(obj, "stream")) |b| self.stream = b;
        if (json_util.getBool(obj, "no_project_instructions")) |b| self.no_project_instructions = b;
        if (json_util.getBool(obj, "steerable")) |b| self.steerable = b;
    }
};

pub const RunFlags = struct {
    task: ?[]const u8 = null,
    as_json: bool = false,
    cont: bool = false,
    resume_id: ?[]const u8 = null,
    resume_latest: bool = false,
    fork: bool = false,
    session_dir: ?[]const u8 = null,
    show_help: bool = false,
    overrides: CliOverrides = .{},
};

fn oauthProfileLabel(comptime chatgpt: bool, comptime grok: bool, comptime codex: bool, comptime claude: bool) []const u8 {
    if (chatgpt and grok and codex and claude) return "all";
    if (!chatgpt and !grok and !codex and !claude) return "none";
    comptime var label: []const u8 = "";
    inline for (.{
        .{ chatgpt, "chatgpt" },
        .{ grok, "grok" },
        .{ codex, "codex" },
        .{ claude, "claude" },
    }) |entry| {
        if (entry[0]) {
            label = if (label.len == 0) entry[1] else label ++ "," ++ entry[1];
        }
    }
    return label;
}

fn writeBuildProfileFields(w: *Io.Writer) !void {
    try w.writeAll("providers=");
    var any = false;
    if (comptime build_options.enable_responses) {
        try w.writeAll("responses");
        any = true;
    }
    if (comptime build_options.enable_anthropic) {
        if (any) try w.writeByte(',');
        try w.writeAll("anthropic");
        any = true;
    }
    if (comptime build_options.enable_chat) {
        if (any) try w.writeByte(',');
        try w.writeAll("chat");
        any = true;
    }
    if (!any) try w.writeAll("none");
    try w.writeAll(" surfaces=");
    const all_surfaces = comptime (build_options.enable_serve and build_options.enable_acp and
        build_options.enable_mcp_serve and build_options.enable_mcp_client);
    if (all_surfaces) {
        try w.writeAll("all");
    } else {
        try w.writeAll("cli");
        if (comptime build_options.enable_serve) try w.writeAll(",serve");
        if (comptime build_options.enable_acp) try w.writeAll(",acp");
        if (comptime build_options.enable_mcp_serve) try w.writeAll(",mcp-serve");
        if (comptime build_options.enable_mcp_client) try w.writeAll(",mcp");
    }
    const oauth_label: []const u8 = comptime oauthProfileLabel(
        build_options.enable_chatgpt_oauth,
        build_options.enable_grok_oauth,
        build_options.enable_codex_oauth,
        build_options.enable_claude_oauth,
    );
    try w.print(
        " net={s} tls={s} oauth={s}\n",
        .{
            if (build_options.enable_net) "on" else "off",
            if (build_options.enable_tls) "on" else "off",
            oauth_label,
        },
    );
}

pub fn writeBuildProfile(w: *Io.Writer) !void {
    try w.writeAll("Build: ");
    try writeBuildProfileFields(w);
}

pub fn printUsage(w: *Io.Writer) !void {
    try w.writeAll(
        \\hz - handz minimal coding-agent harness (Zig 0.17.1)
        \\
        \\Usage:
        \\  hz -p "TASK" [options]         Run a task (`-p -` reads prompt from stdin)
        \\  hz --session DIR [options]     Run existing session dir (optional `-p` follow-up)
        \\  hz help [SUBCOMMAND]           Show top-level or subcommand help
        \\  hz login <service> [options]   Sign in with OAuth (chatgpt, grok, codex, claude) or save an API key
        \\                                  Services: chatgpt, grok, codex, claude, openai, xai, anthropic, openrouter, gemini, cerebras
        \\  hz logout <service|--all>      Sign out of OAuth or remove saved API key(s)
        \\  hz status                      Show default provider, active sign-ins, and API keys
        \\  hz sessions [list|rm ID]       Manage sessions under ~/.handz/sessions
        \\  hz trace [ID] [--request N | --verify]   Inspect/verify isolated call traces
        \\  hz attach <path> [--session DIR]         Attach an image to the active session for next turn
        \\
    );
    if (comptime build_options.enable_mcp_client) {
        try w.writeAll("  hz mcp [list|add|remove|tools|call|socket|batch]  Lean MCP client\n");
    }
    if (comptime build_options.enable_serve) {
        try w.writeAll("  hz serve [options]             Multi-session HTTP+SSE / AF_UNIX agent daemon\n");
    }
    if (comptime build_options.enable_acp) {
        try w.writeAll("  hz acp                         Agent Client Protocol (JSON-RPC 2.0 over stdio)\n");
    }
    if (comptime build_options.enable_mcp_serve) {
        if (comptime build_options.enable_net) {
            try w.writeAll("  hz mcp-serve [options]         MCP delegation server (stdio / Streamable HTTP)\n");
        } else {
            try w.writeAll("  hz mcp-serve [options]         MCP delegation server (stdio)\n");
        }
    }
    try w.writeAll(
        \\
        \\Options:
        \\  -p, --prompt TASK               Task prompt to run (`-p -` reads prompt from stdin)
        \\  --json                          Emit NDJSON events on stdout
        \\  -c, --continue                  Continue most recent session in current directory
        \\  --resume [ID]                   Resume session by ID prefix or latest here
        \\  --fork                          Fork resumed session before continuing
        \\  --session DIR                   Run directly in a session directory
        \\  --model MODEL                   Override model slug
        \\  --effort LEVEL                  Reasoning effort (low|medium|high|xhigh|max|off)
        \\  --speed MODE                    Inference speed (standard|fast|ultrafast; maps to OpenAI service_tier or Anthropic speed)
        \\  --service-tier TIER             OpenAI service tier (default|flex|priority|ultrafast|scale)
        \\  --provider NAME                 openai-responses | anthropic | openai-chat | openai | chatgpt | codex | claude | xai | grok | openrouter | gemini | cerebras
        \\  --api-base URL                  API base URL (http://, https://, unix:///path.sock)
        \\  --api-key-env VAR               Environment variable holding API key
        \\  --auth MODE                     auto | chatgpt | grok | codex | claude | api_key | none
        \\  --shell-mode MODE               fast | login | persistent (default: fast)
        \\  --persist MODE                  Persistence mode (durable|fast|ephemeral)
        \\  --ws MODE                       WebSocket transport mode (auto|on|off)
        \\  --parallel-tools N              Max parallel tool executions per turn (1..8)
        \\  --max-tokens N                  Cap output tokens per turn (`max_completion_tokens` / `max_tokens`)
        \\  --max-turns N                   Cap turns per run
        \\  --max-cost USD                  Cap session spend in USD
        \\  --bash-timeout SECS             Default bash tool timeout in seconds (1..86400)
        \\  --context-window N              Override model context window (tokens)
        \\  --compaction MODE               Context compaction mode (auto|mask_only|summarize|off)
        \\  --compaction-threshold N        Override compaction trigger threshold (tokens)
        \\  --raw-output                    Preserve raw ANSI/CR bytes in tool output
        \\  --engine-plugin PATH            Load C-ABI local inference engine plugin (.dylib/.so)
        \\  --engine-config JSON            JSON config passed to --engine-plugin
        \\  --header "Name: Value"          Add extra HTTP header (repeatable)
        \\  --no-stream                     Disable response streaming
        \\  --no-project-instructions       Skip project AGENTS.md and project skills
        \\  -V, --version                   Print version
        \\  -h, --help                      Show this help
        \\
        \\
    );
    try writeBuildProfile(w);
}

const writeStdout = http_server.writeStdoutBestEffort;
const writeStderr = http_server.writeStderrBestEffort;

const MAX_STDIN_TASK_BYTES: usize = 4 * 1024 * 1024;
const MAX_STDIN_LINE_BYTES: usize = 64 * 1024;
const MAX_EINTR_RETRIES: u8 = 64;

fn readStdinAll(allocator: Allocator, io: Io) ![]u8 {
    return store.readStreamingBounded(allocator, io, Io.File.stdin(), MAX_STDIN_TASK_BYTES);
}

const is_posix_tty = builtin.os.tag != .windows and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

fn readLineFromFile(allocator: Allocator, io: Io, f: Io.File) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var ch: [1]u8 = undefined;
    while (true) {
        var slices = [_][]u8{&ch};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0 or ch[0] == '\n') break;
        if (ch[0] != '\r') {
            if (out.items.len >= MAX_STDIN_LINE_BYTES) return error.StreamTooLong;
            try out.append(allocator, ch[0]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn readStdinLine(allocator: Allocator, io: Io) ![]u8 {
    return readLineFromFile(allocator, io, Io.File.stdin());
}

const TtyTermios = if (builtin.os.tag == .linux) std.os.linux.termios else std.posix.termios;

/// Direct kernel `TCGETS` on Linux avoids Zig 0.17.1's `std.posix.termios` (44 B) vs
/// glibc `struct termios` (60 B) stack buffer overflow when `builtin.link_libc == true`.
fn ttyGetAttr(fd: std.posix.fd_t) !TtyTermios {
    if (comptime builtin.os.tag == .linux) {
        var term: std.os.linux.termios = undefined;
        for (0..MAX_EINTR_RETRIES) |_| {
            const rc = std.os.linux.tcgetattr(fd, &term);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return term,
                .INTR => continue,
                else => return error.NotATerminal,
            }
        }
        return error.NotATerminal;
    } else {
        return std.posix.tcgetattr(fd);
    }
}

/// Async-signal-safe `tcsetattr(fd, TCSANOW, term)` without calling `unexpectedErrno`.
fn ttySetAttrRaw(fd: std.posix.fd_t, term: *const TtyTermios) bool {
    if (comptime builtin.os.tag == .linux) {
        for (0..MAX_EINTR_RETRIES) |_| {
            const rc = std.os.linux.tcsetattr(fd, .NOW, term);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return true,
                .INTR => continue,
                else => return false,
            }
        }
        return false;
    } else {
        for (0..MAX_EINTR_RETRIES) |_| {
            const rc = std.posix.system.tcsetattr(fd, .NOW, term);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return true,
                .INTR => continue,
                else => return false,
            }
        }
        return false;
    }
}

fn ttySetAttr(fd: std.posix.fd_t, term: TtyTermios) !void {
    if (!ttySetAttrRaw(fd, &term)) return error.NotATerminal;
}

fn raiseRaw(sig: std.posix.SIG) void {
    if (comptime builtin.link_libc) {
        _ = std.posix.system.raise(sig);
    } else if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.tkill(std.os.linux.gettid(), sig);
    }
}

// Async-signal-safe TTY restore state so pressing Ctrl-C or receiving SIGTERM
// during `hz login` never leaves ECHO disabled.
var g_tty_restore_active: std.atomic.Value(bool) = .init(false);
var g_tty_restore_fd: std.posix.fd_t = -1;
var g_tty_restore_termios: TtyTermios = undefined;
var g_tty_prev_sigint: std.posix.Sigaction = undefined;
var g_tty_prev_sigterm: std.posix.Sigaction = undefined;
var g_tty_has_prev_sigint: std.atomic.Value(bool) = .init(false);
var g_tty_has_prev_sigterm: std.atomic.Value(bool) = .init(false);

fn ttySigIntHandler(sig: std.posix.SIG) callconv(.c) void {
    const saved_errno = if (comptime builtin.link_libc) std.c._errno().* else {};
    defer if (comptime builtin.link_libc) {
        std.c._errno().* = saved_errno;
    };

    if (g_tty_restore_active.swap(false, .acq_rel)) {
        const fd = g_tty_restore_fd;
        if (fd >= 0) {
            _ = ttySetAttrRaw(fd, &g_tty_restore_termios);
            const nl = "\n";
            _ = std.posix.system.write(std.posix.STDERR_FILENO, nl.ptr, nl.len);
        }
    }

    const dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    if (sig == std.posix.SIG.INT and g_tty_has_prev_sigint.load(.acquire)) {
        std.posix.sigaction(std.posix.SIG.INT, &g_tty_prev_sigint, null);
    } else if (sig == std.posix.SIG.TERM and g_tty_has_prev_sigterm.load(.acquire)) {
        std.posix.sigaction(std.posix.SIG.TERM, &g_tty_prev_sigterm, null);
    } else {
        std.posix.sigaction(sig, &dfl, null);
    }
    raiseRaw(sig);
}

fn readSecretLineFromFile(allocator: Allocator, io: Io, f: Io.File) ![]u8 {
    if (comptime is_posix_tty) {
        if (f.isTty(io) catch false) {
            if (ttyGetAttr(f.handle)) |orig_termios| {
                var no_echo = orig_termios;
                no_echo.lflag.ECHO = false;
                const echo_disabled: bool = blk: {
                    ttySetAttr(f.handle, no_echo) catch break :blk false;
                    break :blk true;
                };
                var installed_sigint = false;
                var installed_sigterm = false;
                if (echo_disabled) {
                    g_tty_restore_fd = f.handle;
                    g_tty_restore_termios = orig_termios;
                    g_tty_restore_active.store(true, .release);

                    const act: std.posix.Sigaction = .{
                        .handler = .{ .handler = ttySigIntHandler },
                        .mask = std.posix.sigemptyset(),
                        .flags = 0,
                    };

                    var cur_int: std.posix.Sigaction = undefined;
                    std.posix.sigaction(std.posix.SIG.INT, null, &cur_int);
                    if (cur_int.handler.handler != std.posix.SIG.IGN) {
                        g_tty_prev_sigint = cur_int;
                        g_tty_has_prev_sigint.store(true, .release);
                        std.posix.sigaction(std.posix.SIG.INT, &act, null);
                        installed_sigint = true;
                    }

                    var cur_term: std.posix.Sigaction = undefined;
                    std.posix.sigaction(std.posix.SIG.TERM, null, &cur_term);
                    if (cur_term.handler.handler != std.posix.SIG.IGN) {
                        g_tty_prev_sigterm = cur_term;
                        g_tty_has_prev_sigterm.store(true, .release);
                        std.posix.sigaction(std.posix.SIG.TERM, &act, null);
                        installed_sigterm = true;
                    }
                }
                defer if (echo_disabled) {
                    const was_active = g_tty_restore_active.swap(false, .acq_rel);
                    if (installed_sigint) {
                        std.posix.sigaction(std.posix.SIG.INT, &g_tty_prev_sigint, null);
                        g_tty_has_prev_sigint.store(false, .release);
                    }
                    if (installed_sigterm) {
                        std.posix.sigaction(std.posix.SIG.TERM, &g_tty_prev_sigterm, null);
                        g_tty_has_prev_sigterm.store(false, .release);
                    }
                    if (was_active) {
                        _ = ttySetAttrRaw(f.handle, &orig_termios);
                        writeStderr(io, "\n");
                    }
                };
                return readLineFromFile(allocator, io, f);
            } else |_| {}
        }
    }
    return readLineFromFile(allocator, io, f);
}

const JsonEventSink = struct {
    allocator: Allocator,
    io: Io,
    out_w: ?*Io.Writer = null,

    fn emitAny(self: *JsonEventSink, val: anytype) void {
        if (self.out_w) |w| {
            json_util.writeAny(w, val) catch return;
            w.writeByte('\n') catch return;
            w.flush() catch {};
            return;
        }
        var buf: [4096]u8 = undefined;
        var w: Io.File.Writer = .initStreaming(.stdout(), self.io, &buf);
        json_util.writeAny(&w.interface, val) catch return;
        w.interface.writeByte('\n') catch return;
        w.interface.flush() catch {};
    }

    fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
        const self: *JsonEventSink = @ptrCast(@alignCast(ctx_ptr));
        switch (ev.kind) {
            .stream_text_delta => self.emitAny(.{ .type = "text", .delta = ev.text }),
            .stream_reasoning_delta => self.emitAny(.{ .type = "reasoning", .delta = ev.text }),
            .model_call => self.emitAny(.{ .type = "model_call", .turn = ev.turn }),
            .tool_start => {
                if (json_util.parse(self.allocator, ev.tool_args_json)) |parsed_val| {
                    var parsed = parsed_val;
                    defer parsed.deinit();
                    self.emitAny(.{ .type = "tool_start", .name = ev.tool_name, .args = parsed.value });
                } else |_| {
                    self.emitAny(.{ .type = "tool_start", .name = ev.tool_name, .args = ev.tool_args_json });
                }
            },
            .tool_end => self.emitAny(.{ .type = "tool_end", .name = ev.tool_name, .result = ev.text }),
            .transcript_edit => self.emitAny(.{
                .type = "context_edit",
                .when = ev.text,
                .before = ev.items_before,
                .after = ev.items_after,
            }),
            .retry => self.emitAny(.{
                .type = "retry",
                .reason = ev.text,
                .attempt = ev.attempt,
                .wait_s = @as(f64, @floatFromInt(ev.wait_ms)) / 1000.0,
                .layer = if (ev.layer) |l| @as(?[]const u8, l.toString()) else null,
            }),
            .transport_fallback => self.emitAny(.{ .type = "transport_fallback", .detail = ev.text }),
            .compaction_start => self.emitAny(.{
                .type = "compaction_start",
                .tokens_before = ev.tokens_before,
                .reason = ev.text,
            }),
            .compaction => self.emitAny(.{
                .type = "compaction",
                .tokens_before = ev.tokens_before,
                .estimated_tokens_after = ev.tokens_after_est,
            }),
            .compaction_failed => self.emitAny(.{ .type = "compaction_failed", .@"error" = ev.text }),
            else => {},
        }
    }
};

fn isStderrTty(io: Io) bool {
    return Io.File.stderr().isTty(io) catch false;
}

const ScrollbackSink = struct {
    io: Io,
    is_tty: bool,
    err_w: ?*Io.Writer = null,
    in_text: bool = false,

    fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
        const self: *ScrollbackSink = @ptrCast(@alignCast(ctx_ptr));
        if (!self.is_tty) return;
        var buf: [4096]u8 = undefined;
        var fw: Io.File.Writer = if (self.err_w == null) .initStreaming(.stderr(), self.io, &buf) else undefined;
        const w: *Io.Writer = self.err_w orelse &fw.interface;
        switch (ev.kind) {
            .stream_text_delta => {
                self.in_text = true;
                w.writeAll(ev.text) catch return;
                w.flush() catch {};
            },
            .tool_start => {
                if (self.in_text) {
                    w.writeByte('\n') catch {};
                    self.in_text = false;
                }
                const preview_end = core.prompt.utf8FloorBoundary(ev.tool_args_json, 160);
                w.print("▸ {s} {s}\n", .{ ev.tool_name, ev.tool_args_json[0..preview_end] }) catch {};
                w.flush() catch {};
            },
            .transcript_edit => {
                if (self.in_text) {
                    w.writeByte('\n') catch {};
                    self.in_text = false;
                }
                w.print("↺ context edited ({s}: {d} -> {d} items)\n", .{ ev.text, ev.items_before, ev.items_after }) catch {};
                w.flush() catch {};
            },
            .retry => {
                if (self.in_text) {
                    w.writeByte('\n') catch {};
                    self.in_text = false;
                }
                w.print("… retrying ({s}, attempt {d}, wait {d}ms)\n", .{ ev.text, ev.attempt, ev.wait_ms }) catch {};
                w.flush() catch {};
            },
            .transport_fallback => {
                if (self.in_text) {
                    w.writeByte('\n') catch {};
                    self.in_text = false;
                }
                w.print("! falling back to HTTP SSE: {s}\n", .{ev.text}) catch {};
                w.flush() catch {};
            },
            else => {},
        }
    }
};

fn parseProviderKind(raw: []const u8) ?pmod.ProviderKind {
    if (pmod.ProviderKind.fromString(raw)) |pk| return pk;
    if (std.ascii.eqlIgnoreCase(raw, "openai-responses") or std.ascii.eqlIgnoreCase(raw, "responses")) return .openai_responses;
    if (std.ascii.eqlIgnoreCase(raw, "anthropic")) return .anthropic;
    if (std.ascii.eqlIgnoreCase(raw, "openai-chat") or std.ascii.eqlIgnoreCase(raw, "chat")) return .openai_chat;
    return null;
}

pub fn resolveProviderKind(raw: []const u8) ?pmod.ProviderKind {
    if (store.findServicePreset(raw)) |preset| return preset.provider;
    return parseProviderKind(raw);
}

pub fn parseJsonProviderOverride(obj: Value) error{UnknownProvider}!?pmod.ProviderKind {
    if (obj != .object) return null;
    const pv = obj.object.get("provider") orelse return null;
    return switch (pv) {
        .null => null,
        .string => |s| blk: {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            break :blk resolveProviderKind(trimmed) orelse error.UnknownProvider;
        },
        else => error.UnknownProvider,
    };
}

pub fn isKnownProviderName(raw: []const u8) bool {
    return resolveProviderKind(raw) != null;
}

fn defaultModelForProvider(prov: pmod.ProviderKind) []const u8 {
    return switch (prov) {
        .openai_responses => store.findServicePreset("openai").?.default_model,
        .anthropic => store.findServicePreset("anthropic").?.default_model,
        .openai_chat => store.findServicePreset("openai").?.default_model,
    };
}

pub const ResolvedResumeOverrides = struct {
    provider_override: ?pmod.ProviderKind = null,
    model_override: ?[]const u8 = null,
    api_base_override: ?[]const u8 = null,
    api_key_env_override: ?[]const u8 = null,
    auth_mode_override: ?harness.AuthMode = null,
    extra_headers: []pmod.Header = &.{},

    pub fn deinit(self: *ResolvedResumeOverrides, allocator: Allocator) void {
        for (self.extra_headers) |h| h.deinit(allocator);
        if (self.extra_headers.len > 0) allocator.free(self.extra_headers);
        self.extra_headers = &.{};
    }

    pub fn extraHeadersSlice(self: *const ResolvedResumeOverrides) ?[]const pmod.Header {
        return if (self.extra_headers.len > 0) self.extra_headers else null;
    }
};

/// Resolves CLI override flags for resuming an existing session (`--resume`, `-c`, `--session`).
/// Preserves existing provider/model when `--provider` is omitted; resolves service presets
/// (`openai`, `chatgpt`, `codex`, `claude`, `xai`, `grok`, `anthropic`, `openrouter`, `gemini`/`google`, `cerebras`) or wire provider
/// names (`openai-responses`, `anthropic`, `openai-chat`) when `--provider` is passed.
pub fn resolveResumeOverrides(
    allocator: Allocator,
    overrides: CliOverrides,
    existing_provider: ?pmod.ProviderKind,
    existing_api_base: ?[]const u8,
) (Allocator.Error || error{UnknownProvider})!ResolvedResumeOverrides {
    var out: ResolvedResumeOverrides = .{
        .model_override = overrides.model,
        .api_base_override = overrides.api_base,
        .api_key_env_override = overrides.api_key_env,
        .auth_mode_override = if (overrides.auth_mode) |am| harness.AuthMode.fromString(am) else null,
    };

    if (overrides.provider) |raw_prov| {
        if (store.findServicePreset(raw_prov)) |preset| {
            out.provider_override = preset.provider;

            const switching_provider = blk: {
                const ep = existing_provider orelse break :blk true;
                if (ep != preset.provider) break :blk true;
                const effective_existing_base = existing_api_base orelse ep.defaultApiBase();
                const eb_clean = std.mem.trimEnd(u8, effective_existing_base, "/");
                const pb_clean = std.mem.trimEnd(u8, preset.api_base, "/");
                if (!std.ascii.eqlIgnoreCase(eb_clean, pb_clean)) break :blk true;
                break :blk false;
            };

            if (out.api_base_override == null) out.api_base_override = preset.api_base;
            if (out.api_key_env_override == null) out.api_key_env_override = preset.api_key_env;
            if (out.model_override == null and switching_provider) out.model_override = preset.default_model;
            if (out.auth_mode_override == null) out.auth_mode_override = preset.default_auth;
        } else if (parseProviderKind(raw_prov)) |pk| {
            out.provider_override = pk;
        } else {
            return error.UnknownProvider;
        }
    }

    if (overrides.headers.len > 0) {
        var hdr_list: std.ArrayList(pmod.Header) = .empty;
        errdefer {
            for (hdr_list.items) |h| h.deinit(allocator);
            hdr_list.deinit(allocator);
        }
        for (overrides.headers) |h| {
            const k = std.mem.trim(u8, h.name, " \t");
            const v = std.mem.trim(u8, h.value, " \t");
            if (k.len == 0) continue;
            try hdr_list.ensureUnusedCapacity(allocator, 1);
            const name_owned = try allocator.dupe(u8, k);
            errdefer allocator.free(name_owned);
            const val_owned = try allocator.dupe(u8, v);
            hdr_list.appendAssumeCapacity(.{ .name = name_owned, .value = val_owned });
        }
        out.extra_headers = try hdr_list.toOwnedSlice(allocator);
    }

    return out;
}

pub const ExistingSessionEndpoint = struct {
    provider: ?pmod.ProviderKind = null,
    api_base: ?[]u8 = null,

    pub fn deinit(self: *ExistingSessionEndpoint, allocator: Allocator) void {
        if (self.api_base) |ab| allocator.free(ab);
        self.* = .{};
    }
};

pub fn readExistingSessionEndpoint(allocator: Allocator, io: Io, session_dir: []const u8) ExistingSessionEndpoint {
    const cfg_path = std.fmt.allocPrint(allocator, "{s}/config.json", .{session_dir}) catch return .{};
    defer allocator.free(cfg_path);
    const raw = store.readFileAllocAuto(allocator, io, cfg_path, 4 * 1024 * 1024) catch return .{};
    defer allocator.free(raw);
    var parsed = json_util.parse(allocator, raw) catch return .{};
    defer parsed.deinit();

    var out: ExistingSessionEndpoint = .{};
    if (json_util.getString(parsed.value, "provider")) |p_str| {
        out.provider = resolveProviderKind(p_str);
    }
    if (json_util.getString(parsed.value, "api_base")) |ab| {
        if (ab.len > 0) {
            out.api_base = allocator.dupe(u8, ab) catch null;
        }
    }
    return out;
}

const SavedConfigEndpoint = struct {
    provider: ?pmod.ProviderKind = null,
    api_base: ?[]const u8 = null,
};

fn loadGlobalDefaults(a: Allocator, io: Io, home: []const u8, cfg: *json_util.ObjectMap) !SavedConfigEndpoint {
    var saved: SavedConfigEndpoint = .{};
    const raw = (try store.loadSettingsRaw(a, io, home)) orelse return saved;
    const v = json_util.parseLeaky(a, raw) catch return saved;
    if (v != .object) return saved;

    if (json_util.getString(v, "provider")) |sp| {
        saved.provider = resolveProviderKind(sp);
    }
    if (json_util.getString(v, "api_base")) |ab| {
        if (ab.len > 0) saved.api_base = ab;
    }
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "hooks") or std.mem.eql(u8, e.key_ptr.*, "mcp_servers")) continue;
        try cfg.put(a, e.key_ptr.*, e.value_ptr.*);
    }
    return saved;
}

fn applyEnvAndCliOverrides(
    a: Allocator,
    cfg: *json_util.ObjectMap,
    environ_map: ?*const std.process.Environ.Map,
    overrides: CliOverrides,
) !void {
    if (environ_map) |em| {
        if (em.get("HANDZ_PROVIDER")) |v| if (v.len > 0) try json_util.putString(a, cfg, "provider", v);
        if (em.get("HANDZ_MODEL")) |v| if (v.len > 0) try json_util.putString(a, cfg, "model", v);
        if (em.get("HANDZ_API_BASE")) |v| if (v.len > 0) try json_util.putString(a, cfg, "api_base", v);
        if (em.get("HANDZ_API_KEY_ENV")) |v| if (v.len > 0) try json_util.putString(a, cfg, "api_key_env", v);
        if (em.get("HANDZ_SHELL_MODE")) |v| if (v.len > 0) try json_util.putString(a, cfg, "shell_mode", v);
    }

    if (overrides.provider) |p| try json_util.putString(a, cfg, "provider", p);
    if (overrides.model) |m| try json_util.putString(a, cfg, "model", m);
    if (overrides.api_base) |u| try json_util.putString(a, cfg, "api_base", u);
    if (overrides.api_key_env) |k| try json_util.putString(a, cfg, "api_key_env", k);
    if (overrides.effort) |e| try json_util.putString(a, cfg, "reasoning_effort", e);
    if (overrides.speed) |sp| try json_util.putString(a, cfg, "speed", sp);
    if (overrides.service_tier) |st| try json_util.putString(a, cfg, "service_tier", st);
    if (overrides.auth_mode) |am| try json_util.putString(a, cfg, "auth", am);
    if (overrides.shell_mode) |sm| try json_util.putString(a, cfg, "shell_mode", sm);
    if (overrides.persist_mode) |pm| try json_util.putString(a, cfg, "persist_mode", pm);
    if (overrides.ws_mode) |wm| try json_util.putString(a, cfg, "ws_mode", wm);
    if (overrides.parallel_tools) |pt| try json_util.putInt(a, cfg, "parallel_tools", @intCast(std.math.clamp(pt, 1, 8)));
    if (overrides.max_output_tokens) |mt| if (mt > 0) try json_util.putInt(a, cfg, "max_output_tokens", @intCast(@min(mt, @as(u64, std.math.maxInt(i64)))));
    if (overrides.max_turns) |mt| if (mt > 0) try json_util.putInt(a, cfg, "max_turns", @intCast(@min(mt, @as(u64, std.math.maxInt(i64)))));
    if (overrides.max_cost_usd) |mc| if (std.math.isFinite(mc) and mc > 0.0) try json_util.putFloat(a, cfg, "max_cost_usd", mc);
    if (overrides.bash_timeout_s) |bt| try json_util.putInt(a, cfg, "bash_timeout_s", @intCast(std.math.clamp(bt, 1, 86_400)));
    if (overrides.context_window) |cw| if (cw > 0) try json_util.putInt(a, cfg, "context_window", @intCast(@min(cw, @as(u64, std.math.maxInt(i64)))));
    if (overrides.compaction_mode != null or overrides.compaction_threshold != null) {
        var comp_obj: json_util.ObjectMap = if (cfg.get("compaction")) |cv| (if (cv == .object) cv.object else .empty) else .empty;
        if (overrides.compaction_mode) |cm| {
            try json_util.putString(a, &comp_obj, "mode", cm.toString());
            try json_util.putBool(a, &comp_obj, "enabled", cm != .off);
        }
        if (overrides.compaction_threshold) |ct| {
            if (ct > 0) try json_util.putInt(a, &comp_obj, "threshold_tokens", @intCast(@min(ct, @as(u64, std.math.maxInt(i64)))));
        }
        try json_util.putValue(a, cfg, "compaction", .{ .object = comp_obj });
    }
    if (overrides.raw_output) |b| try json_util.putBool(a, cfg, "raw_output", b);
    if (overrides.engine_plugin) |ep| try json_util.putString(a, cfg, "engine_plugin", ep);
    if (overrides.engine_config) |ec| try json_util.putString(a, cfg, "engine_config", ec);
    if (overrides.stream) |b| try json_util.putBool(a, cfg, "stream", b);

    // When `--engine-plugin` is passed and `--provider`/`--auth` weren't explicitly set,
    // default to `openai-chat` (or the build's enabled provider) and `none`.
    if (overrides.engine_plugin != null) {
        const default_plugin_prov = if (comptime build_options.enable_chat)
            "openai-chat"
        else
            pmod.defaultEnabledProvider().toString();
        if (overrides.provider == null) try json_util.putString(a, cfg, "provider", default_plugin_prov);
        if (overrides.auth_mode == null) try json_util.putString(a, cfg, "auth", "none");
    }
}

fn hasNonEmptyEnv(environ_map: ?*const std.process.Environ.Map, key: []const u8) bool {
    const em = environ_map orelse return false;
    const v = em.get(key) orelse return false;
    return v.len > 0;
}

fn explicitAuthMode(cfg: json_util.ObjectMap) ?[]const u8 {
    const v = cfg.get("auth") orelse cfg.get("auth_mode") orelse return null;
    if (v != .string or v.string.len == 0) return null;
    return v.string;
}

fn hasCredentialForEnv(astore: auth.AuthStore, env_name: []const u8) bool {
    if (hasNonEmptyEnv(astore.environ_map, env_name)) return true;
    const saved = (astore.getSavedApiKey(env_name) catch null) orelse return false;
    astore.allocator.free(saved);
    return true;
}

fn detectSingleCredentialPreset(astore: auth.AuthStore) ?[]const u8 {
    var matched: ?[]const u8 = null;
    for (store.SERVICE_PRESETS) |p| {
        const available: bool = switch (p.default_auth) {
            .chatgpt => build_options.enable_responses and
                (if (comptime build_options.enable_chatgpt_oauth) astore.hasChatGptLogin() else false),
            .grok => build_options.enable_responses and
                (if (comptime build_options.enable_grok_oauth) astore.hasGrokLogin() else false),
            .codex => build_options.enable_responses and
                (if (comptime build_options.enable_codex_oauth) astore.hasCodexLogin() else false),
            .claude => build_options.enable_anthropic and
                (if (comptime build_options.enable_claude_oauth) astore.hasClaudeLogin() else false),
            .api_key => p.provider.isEnabled() and p.api_key_env.len > 0 and hasCredentialForEnv(astore, p.api_key_env),
            .auto, .none => false,
        };

        if (available) {
            if (matched != null) return null;
            matched = p.name;
        }
    }
    return matched;
}

fn resolveEndpointDefaults(
    a: Allocator,
    io: Io,
    home: []const u8,
    cfg: *json_util.ObjectMap,
    environ_map: ?*const std.process.Environ.Map,
    overrides: CliOverrides,
    saved: SavedConfigEndpoint,
) !void {
    const default_prov_name = pmod.defaultEnabledProvider().toString();
    const has_explicit_provider = overrides.provider != null or hasNonEmptyEnv(environ_map, "HANDZ_PROVIDER");
    const has_explicit_api_base = overrides.api_base != null or hasNonEmptyEnv(environ_map, "HANDZ_API_BASE");
    const has_explicit_key_env = overrides.api_key_env != null or hasNonEmptyEnv(environ_map, "HANDZ_API_KEY_ENV");
    const has_explicit_model = overrides.model != null or hasNonEmptyEnv(environ_map, "HANDZ_MODEL");
    const has_explicit_auth = overrides.auth_mode != null;
    const has_explicit_effort = overrides.effort != null;

    const auth_str = explicitAuthMode(cfg.*);
    const auth_is_grok = auth_str != null and std.ascii.eqlIgnoreCase(auth_str.?, "grok");
    const auth_is_chatgpt = auth_str != null and std.ascii.eqlIgnoreCase(auth_str.?, "chatgpt");
    const auth_is_codex = auth_str != null and std.ascii.eqlIgnoreCase(auth_str.?, "codex");
    const auth_is_claude = auth_str != null and std.ascii.eqlIgnoreCase(auth_str.?, "claude");
    const auth_is_none = auth_str != null and std.ascii.eqlIgnoreCase(auth_str.?, "none");

    const auth_lane_preset: ?[]const u8 = if (has_explicit_auth and
        !has_explicit_provider and
        !has_explicit_api_base and
        !has_explicit_key_env and
        overrides.engine_plugin == null and
        !cfg.contains("engine_plugin"))
    blk: {
        if (auth_is_grok) break :blk "grok";
        if (auth_is_chatgpt) break :blk "chatgpt";
        if (auth_is_codex) break :blk "codex";
        if (auth_is_claude) break :blk "claude";
        break :blk null;
    } else null;

    const auto_prov: ?[]const u8 = if (!cfg.contains("provider") and
        saved.api_base == null and
        !has_explicit_key_env and
        overrides.engine_plugin == null and
        !cfg.contains("engine_plugin"))
    blk: {
        if (auth_is_grok) break :blk "grok";
        if (auth_is_chatgpt) break :blk "chatgpt";
        if (auth_is_codex) break :blk "codex";
        if (auth_is_claude) break :blk "claude";
        if (auth_is_none) break :blk null;
        break :blk detectSingleCredentialPreset(auth.AuthStore.init(a, io, home, environ_map));
    } else null;

    const raw_prov = auth_lane_preset orelse if (cfg.get("provider")) |v|
        (if (v == .string) v.string else default_prov_name)
    else
        (auto_prov orelse default_prov_name);
    const preset = store.findServicePreset(raw_prov);
    const effective_explicit_provider = has_explicit_provider or auth_lane_preset != null;

    const prov: pmod.ProviderKind = if (preset) |p|
        p.provider
    else
        parseProviderKind(raw_prov) orelse return error.UnknownProvider;
    try json_util.putString(a, cfg, "provider", prov.toString());

    const switched_from_saved = blk: {
        if (!effective_explicit_provider) break :blk false;
        if (preset) |p| {
            const sp = saved.provider orelse break :blk true;
            if (sp != p.provider) break :blk true;
            const effective_saved_base = saved.api_base orelse sp.defaultApiBase();
            const sb_clean = std.mem.trimEnd(u8, effective_saved_base, "/");
            const pb_clean = std.mem.trimEnd(u8, p.api_base, "/");
            if (!std.ascii.eqlIgnoreCase(sb_clean, pb_clean)) break :blk true;
            break :blk false;
        }
        if (saved.provider != null and saved.provider.? != prov) break :blk true;
        if (has_explicit_api_base) {
            if (cfg.get("api_base")) |abv| {
                if (abv == .string and abv.string.len > 0) {
                    const effective_saved_base = saved.api_base orelse
                        (if (saved.provider) |sp| sp.defaultApiBase() else "");
                    if (effective_saved_base.len > 0 and !std.ascii.eqlIgnoreCase(
                        std.mem.trimEnd(u8, effective_saved_base, "/"),
                        std.mem.trimEnd(u8, abv.string, "/"),
                    )) break :blk true;
                }
            }
        }
        break :blk false;
    };

    if (!cfg.contains("api_base") or (switched_from_saved and !has_explicit_api_base)) {
        if (preset) |p| {
            try json_util.putString(a, cfg, "api_base", p.api_base);
        } else if (prov.defaultApiBase().len > 0) {
            try json_util.putString(a, cfg, "api_base", prov.defaultApiBase());
        } else if (switched_from_saved) {
            _ = cfg.orderedRemove("api_base");
        }
    }
    if (preset) |p| {
        if (!has_explicit_key_env and (effective_explicit_provider or auto_prov != null or !cfg.contains("api_key_env"))) {
            if (p.api_key_env.len > 0) {
                try json_util.putString(a, cfg, "api_key_env", p.api_key_env);
            } else {
                _ = cfg.orderedRemove("api_key_env");
            }
        }
    } else if (!cfg.contains("api_key_env") or (switched_from_saved and !has_explicit_key_env)) {
        try json_util.putString(a, cfg, "api_key_env", prov.defaultApiKeyEnv());
    }
    if (!cfg.contains("model") or (switched_from_saved and !has_explicit_model)) {
        const def_model = if (preset) |p| p.default_model else defaultModelForProvider(prov);
        try json_util.putString(a, cfg, "model", def_model);
    }
    if (overrides.auth_mode == null and overrides.engine_plugin == null and !cfg.contains("engine_plugin")) {
        if (preset) |p| {
            if (has_explicit_provider or auto_prov != null or (!cfg.contains("auth") and !cfg.contains("auth_mode"))) {
                try json_util.putString(a, cfg, "auth", p.default_auth.toString());
                _ = cfg.orderedRemove("auth_mode");
            }
        } else if (switched_from_saved) {
            _ = cfg.orderedRemove("auth");
            _ = cfg.orderedRemove("auth_mode");
        }
    }
    const def_effort: []const u8 = if (preset) |p| (p.default_effort orelse "high") else "high";
    if (!cfg.contains("reasoning_effort") or (switched_from_saved and !has_explicit_effort)) {
        try json_util.putString(a, cfg, "reasoning_effort", def_effort);
    }
}

pub fn buildSessionConfigJson(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    cwd: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    overrides: CliOverrides,
) ![]u8 {
    var aa = std.heap.ArenaAllocator.init(allocator);
    defer aa.deinit();
    const a = aa.allocator();

    var cfg: json_util.ObjectMap = .empty;
    const saved = try loadGlobalDefaults(a, io, home, &cfg);
    try applyEnvAndCliOverrides(a, &cfg, environ_map, overrides);
    try resolveEndpointDefaults(a, io, home, &cfg, environ_map, overrides, saved);
    try json_util.putString(a, &cfg, "workdir", cwd);

    if (overrides.headers.len > 0) {
        var hdrs: json_util.ObjectMap = if (cfg.get("extra_headers")) |ev|
            (if (ev == .object) ev.object else .empty)
        else
            .empty;
        for (overrides.headers) |h| try json_util.putString(a, &hdrs, h.name, h.value);
        try json_util.putValue(a, &cfg, "extra_headers", .{ .object = hdrs });
    }

    const encoded = try json_util.stringifyPretty(allocator, Value{ .object = cfg });
    defer allocator.free(encoded);
    return std.fmt.allocPrint(allocator, "{s}\n", .{encoded});
}

pub fn parsePersistModeFromConfigJson(allocator: Allocator, cfg_json: []const u8) store.PersistMode {
    if (json_util.parse(allocator, cfg_json)) |p_val| {
        var p = p_val;
        defer p.deinit();
        if (json_util.getString(p.value, "persist_mode")) |pm| {
            return store.PersistMode.fromString(pm);
        }
    } else |_| {}
    return .durable;
}

pub fn parseAuthModeValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "auto")) return "auto";
    if (std.ascii.eqlIgnoreCase(raw, "chatgpt")) return "chatgpt";
    if (std.ascii.eqlIgnoreCase(raw, "grok")) return "grok";
    if (std.ascii.eqlIgnoreCase(raw, "codex")) return "codex";
    if (std.ascii.eqlIgnoreCase(raw, "claude")) return "claude";
    if (std.ascii.eqlIgnoreCase(raw, "api_key") or std.ascii.eqlIgnoreCase(raw, "api-key")) return "api_key";
    if (std.ascii.eqlIgnoreCase(raw, "none")) return "none";
    return null;
}

pub fn parseShellModeValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "fast")) return "fast";
    if (std.ascii.eqlIgnoreCase(raw, "login")) return "login";
    if (std.ascii.eqlIgnoreCase(raw, "persistent")) return "persistent";
    return null;
}

pub fn parsePersistModeValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "durable")) return "durable";
    if (std.ascii.eqlIgnoreCase(raw, "fast")) return "fast";
    if (std.ascii.eqlIgnoreCase(raw, "ephemeral")) return "ephemeral";
    return null;
}

pub fn parseWsModeValue(raw: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(raw, "auto")) return "auto";
    if (std.ascii.eqlIgnoreCase(raw, "on")) return "on";
    if (std.ascii.eqlIgnoreCase(raw, "off")) return "off";
    return null;
}

/// Reads `<session_dir>/config.json`, merges allowed safe fields (`provider`, `model`,
/// `reasoning_effort`/`effort`, `speed`, `service_tier`, `shell_mode`, `ws_mode`, `persist_mode`,
/// `parallel_tools`, `max_output_tokens`/`max_tokens`), writes `<session_dir>/config.json`
/// atomically, and returns the updated config JSON string.
pub fn patchSessionConfigFile(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    patch: Value,
) ![]u8 {
    if (patch != .object) return error.InvalidConfigValue;

    var aa = std.heap.ArenaAllocator.init(allocator);
    defer aa.deinit();
    const a = aa.allocator();

    const cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{session_dir});
    var cfg: json_util.ObjectMap = .empty;
    if (store.readFileAllocAuto(a, io, cfg_path, 4 * 1024 * 1024)) |raw| {
        if (json_util.parseLeaky(a, raw)) |v| {
            if (v == .object) cfg = v.object;
        } else |_| {}
    } else |_| {}

    if (patch.object.get("provider")) |pv| {
        if (pv != .string) return error.InvalidConfigValue;
        const trimmed_prov = std.mem.trim(u8, pv.string, " \t\r\n");
        const want = resolveProviderKind(trimmed_prov) orelse return error.InvalidConfigValue;
        const cur: ?pmod.ProviderKind = if (json_util.getString(.{ .object = cfg }, "provider")) |cs|
            resolveProviderKind(cs)
        else
            pmod.defaultEnabledProvider();
        if (cur) |c| {
            if (c != want) return error.ProviderSwitchNotSupported;
        }
        if (store.findServicePreset(trimmed_prov)) |preset| {
            const switching_endpoint = blk: {
                const existing_base = nonEmptyStr(.{ .object = cfg }, "api_base") orelse
                    (if (cur) |c| c.defaultApiBase() else break :blk true);
                const eb_clean = std.mem.trimEnd(u8, existing_base, "/");
                const pb_clean = std.mem.trimEnd(u8, preset.api_base, "/");
                break :blk !std.ascii.eqlIgnoreCase(eb_clean, pb_clean);
            };
            try json_util.putString(a, &cfg, "api_base", preset.api_base);
            if (preset.api_key_env.len > 0) {
                try json_util.putString(a, &cfg, "api_key_env", preset.api_key_env);
            } else {
                _ = cfg.orderedRemove("api_key_env");
            }
            if (patch.object.get("model") == null and (switching_endpoint or nonEmptyStr(.{ .object = cfg }, "model") == null)) {
                try json_util.putString(a, &cfg, "model", preset.default_model);
            }
            try json_util.putString(a, &cfg, "auth", preset.default_auth.toString());
            _ = cfg.orderedRemove("auth_mode");
        }
    }
    if (patch.object.get("model")) |mv| {
        if (mv != .string or mv.string.len == 0) return error.InvalidConfigValue;
        try json_util.putString(a, &cfg, "model", mv.string);
    }
    if (patch.object.get("reasoning_effort") orelse patch.object.get("effort")) |ev| {
        switch (ev) {
            .string => |s| try json_util.putString(a, &cfg, "reasoning_effort", s),
            .null => try json_util.putValue(a, &cfg, "reasoning_effort", .null),
            else => return error.InvalidConfigValue,
        }
    }
    if (patch.object.get("speed")) |sv| {
        switch (sv) {
            .string => |s| try json_util.putString(a, &cfg, "speed", s),
            .null => try json_util.putValue(a, &cfg, "speed", .null),
            else => return error.InvalidConfigValue,
        }
    }
    if (patch.object.get("service_tier")) |stv| {
        switch (stv) {
            .string => |s| try json_util.putString(a, &cfg, "service_tier", s),
            .null => try json_util.putValue(a, &cfg, "service_tier", .null),
            else => return error.InvalidConfigValue,
        }
    }
    if (patch.object.get("shell_mode")) |smv| {
        if (smv != .string) return error.InvalidConfigValue;
        const norm = parseShellModeValue(smv.string) orelse return error.InvalidConfigValue;
        try json_util.putString(a, &cfg, "shell_mode", norm);
    }
    if (patch.object.get("ws_mode")) |wmv| {
        if (wmv != .string) return error.InvalidConfigValue;
        const norm = parseWsModeValue(wmv.string) orelse
            (if (std.ascii.eqlIgnoreCase(wmv.string, "true"))
                @as([]const u8, "on")
            else if (std.ascii.eqlIgnoreCase(wmv.string, "false"))
                @as([]const u8, "off")
            else
                return error.InvalidConfigValue);
        try json_util.putString(a, &cfg, "ws_mode", norm);
    }
    if (patch.object.get("persist_mode")) |pmv| {
        if (pmv != .string) return error.InvalidConfigValue;
        const norm = parsePersistModeValue(pmv.string) orelse return error.InvalidConfigValue;
        try json_util.putString(a, &cfg, "persist_mode", norm);
    }
    if (patch.object.get("parallel_tools")) |ptv| {
        if (ptv != .integer) return error.InvalidConfigValue;
        const clamped: i64 = std.math.clamp(ptv.integer, 1, 8);
        try json_util.putInt(a, &cfg, "parallel_tools", clamped);
    }
    if (patch.object.get("max_output_tokens") orelse patch.object.get("max_tokens")) |mtv| {
        switch (mtv) {
            .integer => |v| {
                if (v <= 0) return error.InvalidConfigValue;
                try json_util.putInt(a, &cfg, "max_output_tokens", v);
            },
            .null => try json_util.putValue(a, &cfg, "max_output_tokens", .null),
            else => return error.InvalidConfigValue,
        }
    }

    const pretty = try json_util.stringifyPretty(a, Value{ .object = cfg });
    const file_bytes = try std.fmt.allocPrint(a, "{s}\n", .{pretty});
    try store.writeFileAtomic(allocator, io, cfg_path, file_bytes, false);

    return json_util.stringify(allocator, Value{ .object = cfg });
}

pub const DEFAULT_MAX_DEPTH: u32 = 3;
pub const MIN_MAX_DEPTH: u32 = 1;
pub const MAX_MAX_DEPTH: u32 = 16;

pub const RecursionDepthInfo = struct {
    depth: u32,
    max_depth: u32,
    exceeded: bool,
};

pub fn checkRecursionDepth(environ_map: ?*const std.process.Environ.Map) RecursionDepthInfo {
    var depth: u32 = 0;
    var max_depth: u32 = DEFAULT_MAX_DEPTH;
    if (environ_map) |em| {
        if (em.get("HANDZ_DEPTH")) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r\n");
            if (t.len > 0) {
                depth = std.fmt.parseInt(u32, t, 10) catch std.math.maxInt(u32);
            }
        }
        if (em.get("HANDZ_MAX_DEPTH")) |raw| {
            const t = std.mem.trim(u8, raw, " \t\r\n");
            if (t.len > 0) {
                if (std.fmt.parseInt(u32, t, 10)) |parsed| {
                    max_depth = std.math.clamp(parsed, MIN_MAX_DEPTH, MAX_MAX_DEPTH);
                } else |_| {}
            }
        }
    }
    return .{
        .depth = depth,
        .max_depth = max_depth,
        .exceeded = depth >= max_depth,
    };
}

const ResumeLookup = union(enum) {
    none,
    found: []u8,
    error_exit: u8,
};

fn resolveResumedSessionDir(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    cwd: []const u8,
    flags: RunFlags,
) !ResumeLookup {
    var resumed_dir: ?[]u8 = null;
    errdefer if (resumed_dir) |d| allocator.free(d);

    if (flags.resume_id) |prefix| {
        resumed_dir = try store.findSessionByPrefix(allocator, io, home, prefix);
        if (resumed_dir == null) {
            const msg = try std.fmt.allocPrint(allocator, "No unique session matches '{s}' (see `hz sessions --all`).\n", .{prefix});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return .{ .error_exit = 2 };
        }
    } else if (flags.cont or flags.resume_latest) {
        const list = try store.listSessions(allocator, io, home, cwd);
        defer {
            for (list) |*s| s.deinit(allocator);
            allocator.free(list);
        }
        if (list.len > 0) {
            resumed_dir = try allocator.dupe(u8, list[0].path);
        } else {
            writeStderr(io, "No earlier session in this directory; starting a new one.\n");
        }
    }

    const rdir = resumed_dir orelse return .none;
    if (flags.fork) {
        const forked = store.forkSession(allocator, io, home, rdir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SessionBusy => {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "hz error: cannot fork session '{s}' while it is active (locked by another process)\n",
                    .{std.fs.path.basename(std.mem.trimEnd(u8, rdir, "/"))},
                );
                defer allocator.free(msg);
                writeStderr(io, msg);
                allocator.free(rdir);
                return .{ .error_exit = 1 };
            },
            else => {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "hz error: failed to fork session '{s}' ({s})\n",
                    .{ std.fs.path.basename(std.mem.trimEnd(u8, rdir, "/")), @errorName(err) },
                );
                defer allocator.free(msg);
                writeStderr(io, msg);
                allocator.free(rdir);
                return .{ .error_exit = 1 };
            },
        };
        allocator.free(rdir);
        return .{ .found = forked };
    }
    return .{ .found = rdir };
}

fn runEphemeralTask(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    cfg_json: []const u8,
    full_task: []const u8,
    flags: RunFlags,
) !u8 {
    var r: [6]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const tmp_sdir = try std.fmt.allocPrint(allocator, "/tmp/hz-ephemeral-{s}", .{&hex});
    defer allocator.free(tmp_sdir);
    try Io.Dir.createDirAbsolute(io, tmp_sdir, Io.File.Permissions.fromMode(0o700));
    defer store.deleteTreeAuto(io, tmp_sdir);
    const tmp_trace = store.traceDir(allocator, tmp_sdir) catch null;
    defer if (tmp_trace) |td| {
        store.deleteTreeAuto(io, td);
        allocator.free(td);
    };
    Io.Dir.cwd().setFilePermissions(io, tmp_sdir, Io.File.Permissions.fromMode(0o700), .{}) catch {};
    const cfg_path = try std.fmt.allocPrint(allocator, "{s}/config.json", .{tmp_sdir});
    defer allocator.free(cfg_path);
    try store.writeFileAtomicOpts(allocator, io, cfg_path, cfg_json, true, false);

    var eph_overrides = flags.overrides;
    eph_overrides.persist_mode = "ephemeral";
    return runExistingSessionDir(
        allocator,
        io,
        home,
        environ_map,
        tmp_sdir,
        full_task,
        false,
        false,
        false,
        flags.as_json,
        eph_overrides,
    );
}

pub fn cmdRunTask(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    flags: RunFlags,
) !u8 {
    const depth_info = checkRecursionDepth(environ_map);
    if (depth_info.exceeded) {
        var msg_buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &msg_buf,
            "hz error: max recursion depth ({d}) reached (HANDZ_DEPTH={d}, HANDZ_MAX_DEPTH={d})\n",
            .{ depth_info.max_depth, depth_info.depth, depth_info.max_depth },
        ) catch "hz error: max recursion depth reached\n";
        writeStderr(io, msg);
        return 2;
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    var task_owned: ?[]u8 = null;
    defer if (task_owned) |t| allocator.free(t);

    if (flags.task) |t| {
        if (std.mem.eql(u8, std.mem.trim(u8, t, " \t\r\n"), "-")) {
            task_owned = readStdinAll(allocator, io) catch |err| switch (err) {
                error.StreamTooLong => {
                    writeStderr(io, "hz error: stdin task exceeds maximum allowed size (4 MiB)\n");
                    return 2;
                },
                else => return err,
            };
        } else {
            task_owned = try allocator.dupe(u8, t);
        }
    }

    if (flags.session_dir) |sdir| {
        const msg_opt: ?[]const u8 = if (task_owned) |t| blk: {
            const trimmed = std.mem.trim(u8, t, " \t\r\n");
            if (trimmed.len == 0) {
                writeStderr(io, "hz: empty prompt; pass a non-empty -p \"TASK\" or omit -p to run the session's existing task.md\n");
                return 2;
            }
            break :blk trimmed;
        } else null;
        return runExistingSessionDir(
            allocator,
            io,
            home,
            environ_map,
            sdir,
            msg_opt,
            msg_opt != null,
            msg_opt != null,
            true,
            flags.as_json,
            flags.overrides,
        );
    }

    const task_trimmed = if (task_owned) |t| std.mem.trim(u8, t, " \t\r\n") else "";
    if (task_trimmed.len == 0) {
        writeStderr(io, "hz: missing prompt; pass -p \"TASK\" (or -p - for stdin)\n");
        return 2;
    }

    switch (try resolveResumedSessionDir(allocator, io, home, cwd, flags)) {
        .error_exit => |code| return code,
        .found => |rdir| {
            defer allocator.free(rdir);
            return runExistingSessionDir(
                allocator,
                io,
                home,
                environ_map,
                rdir,
                task_trimmed,
                true,
                true,
                true,
                flags.as_json,
                flags.overrides,
            );
        },
        .none => {},
    }

    const cfg_json = buildSessionConfigJson(allocator, io, home, cwd, environ_map, flags.overrides) catch |err| switch (err) {
        error.UnknownProvider => {
            const bad_prov = flags.overrides.provider orelse
                (if (environ_map) |em| em.get("HANDZ_PROVIDER") else null) orelse "";
            const msg = try std.fmt.allocPrint(
                allocator,
                "hz error: unknown provider '{s}' (expected openai-responses, anthropic, openai-chat, openai, chatgpt, codex, claude, xai, grok, openrouter, gemini, or cerebras)\n",
                .{bad_prov},
            );
            defer allocator.free(msg);
            writeStderr(io, msg);
            return 2;
        },
        else => return err,
    };
    defer allocator.free(cfg_json);

    const effective_persist = if (flags.overrides.persist_mode) |pm|
        store.PersistMode.fromString(pm)
    else
        parsePersistModeFromConfigJson(allocator, cfg_json);

    const explicit_shell_mode: ?core.prompt.ShellMode = if (flags.overrides.shell_mode) |s|
        core.prompt.ShellMode.fromString(s)
    else
        null;
    const ctx_block = try store.buildContextBlockForSession(allocator, io, .{
        .home = home,
        .cwd = cwd,
        .shell_mode = explicit_shell_mode,
        .config_json = cfg_json,
        .include_project = !flags.overrides.no_project_instructions,
        .include_mcp_servers = build_options.enable_mcp_client,
        .environ_map = environ_map,
    });
    defer allocator.free(ctx_block);

    const full_task = try std.fmt.allocPrint(allocator, "{s}{s}\n", .{ ctx_block, task_trimmed });
    defer allocator.free(full_task);

    if (effective_persist == .ephemeral) {
        return runEphemeralTask(allocator, io, home, environ_map, cfg_json, full_task, flags);
    }

    const sdir = try store.createSessionDir(allocator, io, home, cwd, false, cfg_json);
    defer allocator.free(sdir);

    const task_path = try std.fmt.allocPrint(allocator, "{s}/task.md", .{sdir});
    defer allocator.free(task_path);
    try store.writeFileAtomicOpts(allocator, io, task_path, full_task, false, effective_persist == .durable);

    return runExistingSessionDir(
        allocator,
        io,
        home,
        environ_map,
        sdir,
        null,
        false,
        false,
        false,
        flags.as_json,
        flags.overrides,
    );
}

pub fn describeRunnerError(err: anyerror) []const u8 {
    return switch (err) {
        error.ProviderSwitchNotSupported => "cannot switch provider on an existing session; start a new session or use the same provider",
        error.SessionBusy => "session is already locked by another active run",
        error.ProviderDisabled => "selected provider is disabled in this build (run `hz --help` to see enabled providers)",
        error.TlsDisabled => "TLS (https:// / wss://) is disabled in this build (-Dno-tls=true); use http://, unix://, or --engine-plugin",
        error.NetworkDisabled => "networking is disabled in this build (-Dno-net=true); pass --engine-plugin PATH to run locally",
        error.OAuthDisabled => "OAuth lane is disabled in this build (rebuild with -Doauth=chatgpt, -Doauth=grok, -Doauth=codex, -Doauth=claude, or -Doauth=all); use --auth api_key or --auth none",
        error.StaticBuildCannotDlopen => "--engine-plugin requires a dynamically linked libc build on Linux (build with `zig build -Dlink-libc=true` or `zig build linux-gnu`)",
        error.ConcurrentRequiresCancel => "engine plugin advertises max_concurrent > 1 without exporting hz_engine_cancel",
        error.IncompatibleAbiVersion => "incompatible engine plugin ABI version (expected v2)",
        error.LibraryLoadFailed => "failed to open engine plugin library",
        error.MissingSymbol => "engine plugin is missing a required symbol",
        error.EngineCreateFailed => "hz_engine_create failed",
        error.UnsupportedPlatform => "engine plugins are not supported on this platform",
        else => @errorName(err),
    };
}

pub fn loadSharedEngineOrReport(
    allocator: Allocator,
    io: Io,
    prefix: []const u8,
    path: []const u8,
    config_opt: ?[]const u8,
) ?native.engine_plugin.SharedEngine {
    return native.engine_plugin.SharedEngine.init(path, config_opt orelse "{}") catch |err| {
        const msg = std.fmt.allocPrint(allocator, "{s}: failed to load engine plugin '{s}' ({s})\n", .{ prefix, path, describeRunnerError(err) }) catch {
            writeStderr(io, "failed to load engine plugin\n");
            return null;
        };
        defer allocator.free(msg);
        writeStderr(io, msg);
        return null;
    };
}

fn emitOutcomeJson(json_sink: *JsonEventSink, outcome: *const runner.RunOutcome) void {
    json_sink.emitAny(.{
        .type = "result",
        .status = outcome.status.toString(),
        .summary = outcome.summary,
        .session = outcome.session_dir,
        .model = outcome.model,
        .usage = usageJson(outcome.meta),
    });
}

fn emitOutcomeHuman(allocator: Allocator, io: Io, outcome: *const runner.RunOutcome, in_text: bool, is_tty: bool, rc: u8) !void {
    try emitOutcomeHumanWithWriters(allocator, io, outcome, in_text, is_tty, rc, null, null);
}

fn emitOutcomeHumanWithWriters(
    allocator: Allocator,
    io: Io,
    outcome: *const runner.RunOutcome,
    in_text: bool,
    is_tty: bool,
    rc: u8,
    out_w: ?*Io.Writer,
    err_w: ?*Io.Writer,
) !void {
    if (in_text) writeOptStream(io, err_w, true, "\n");
    if (is_tty or rc != 0) {
        const footer = if (outcome.meta.knownCost()) |cost|
            try std.fmt.allocPrint(
                allocator,
                "· {s} · {d} calls · {d} in / {d} out · ${d:.2} · session {s}\n",
                .{ outcome.status.toString(), outcome.meta.model_calls, outcome.meta.input_tokens, outcome.meta.output_tokens, cost, outcome.session_dir },
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "· {s} · {d} calls · {d} in / {d} out · session {s}\n",
                .{ outcome.status.toString(), outcome.meta.model_calls, outcome.meta.input_tokens, outcome.meta.output_tokens, outcome.session_dir },
            );
        defer allocator.free(footer);
        writeOptStream(io, err_w, true, footer);
    }

    if (outcome.summary.len > 0) {
        const line = try std.fmt.allocPrint(allocator, "{s}\n", .{outcome.summary});
        defer allocator.free(line);
        if (rc == 0) writeOptStream(io, out_w, false, line) else writeOptStream(io, err_w, true, line);
    }
}

fn runExistingSessionDir(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    sdir: []const u8,
    message: ?[]const u8,
    interactive: bool,
    resumed: bool,
    existing_session: bool,
    as_json: bool,
    overrides: CliOverrides,
) !u8 {
    var resolved_overrides: ResolvedResumeOverrides = .{};
    defer resolved_overrides.deinit(allocator);

    if (existing_session) {
        var existing_ep = readExistingSessionEndpoint(allocator, io, sdir);
        defer existing_ep.deinit(allocator);
        resolved_overrides = resolveResumeOverrides(
            allocator,
            overrides,
            existing_ep.provider,
            existing_ep.api_base,
        ) catch |err| switch (err) {
            error.UnknownProvider => {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "hz error: unknown provider '{s}' (expected openai-responses, anthropic, openai-chat, openai, chatgpt, codex, claude, xai, grok, openrouter, gemini, or cerebras)\n",
                    .{overrides.provider orelse ""},
                );
                defer allocator.free(msg);
                writeStderr(io, msg);
                return 2;
            },
            else => return err,
        };
    }

    const stderr_tty = !as_json and isStderrTty(io);
    var json_sink = JsonEventSink{ .allocator = allocator, .io = io };
    var scroll_sink = ScrollbackSink{ .io = io, .is_tty = stderr_tty };
    const sink = if (as_json)
        runner.EventSink{ .ctx = @ptrCast(&json_sink), .func = JsonEventSink.onEvent }
    else
        runner.EventSink{ .ctx = @ptrCast(&scroll_sink), .func = ScrollbackSink.onEvent };

    if (as_json) {
        json_sink.emitAny(.{
            .type = "session",
            .schema = @as(u8, 1),
            .id = std.fs.path.basename(std.mem.trimEnd(u8, sdir, "/")),
            .path = sdir,
            .version = core.version,
            .resumed = resumed,
        });
    }

    var control = runner.RunControl.init(allocator, io);
    defer control.deinit();

    var sig_guard = signal_guard.SignalGuard.init(.{ .control = &control });
    sig_guard.install();
    defer sig_guard.deinit();

    var opts: runner.RunOptions = .{
        .session_dir = sdir,
        .home_dir = home,
        .environ_map = environ_map,
        .message = message,
        .interactive = interactive,
        .steerable = overrides.steerable,
        .sink = sink,
        .control = &control,
        .api_base_override = resolved_overrides.api_base_override,
        .api_key_env_override = resolved_overrides.api_key_env_override,
        .auth_mode_override = resolved_overrides.auth_mode_override,
        .extra_headers_override = resolved_overrides.extraHeadersSlice(),
        .engine_plugin_path = overrides.engine_plugin,
        .engine_config_json = overrides.engine_config,
    };
    var turn = TurnOverrides.fromCli(overrides);
    if (resolved_overrides.model_override) |model| turn.model = model;
    turn.provider_override = resolved_overrides.provider_override;
    turn.applyToRunOptions(&opts);
    var outcome = runner.runSession(allocator, io, opts) catch |err| {
        sig_guard.deinit();
        const sig = sig_guard.triggeredSignal();
        if (sig != 0) return signal_guard.signalExitCode(sig);
        const msg = try std.fmt.allocPrint(allocator, "hz error: {s}\n", .{describeRunnerError(err)});
        defer allocator.free(msg);
        writeStderr(io, msg);
        return 1;
    };
    defer outcome.deinit(allocator);

    sig_guard.deinit();
    const sig = sig_guard.triggeredSignal();
    const rc: u8 = if (sig != 0)
        signal_guard.signalExitCode(sig)
    else if (outcome.status.isErrorExit())
        1
    else
        0;

    if (as_json) {
        emitOutcomeJson(&json_sink, &outcome);
    } else {
        try emitOutcomeHuman(allocator, io, &outcome, scroll_sink.in_text, stderr_tty, rc);
    }
    return rc;
}

fn hasConfiguredGlobalProvider(allocator: Allocator, io: Io, home: []const u8) bool {
    const raw = (store.loadSettingsRaw(allocator, io, home) catch return false) orelse return false;
    defer allocator.free(raw);
    var parsed = json_util.parse(allocator, raw) catch return false;
    defer parsed.deinit();
    inline for (.{ "provider", "api_base", "model" }) |key| {
        if (json_util.getString(parsed.value, key)) |val| {
            if (std.mem.trim(u8, val, " \t\r\n").len > 0) return true;
        }
    }
    return false;
}

pub fn cmdLogin(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    return cmdLoginWithIo(allocator, io, environ_map, args, null, null, null);
}

const LOGIN_HELP =
    \\Usage: hz login <SERVICE> [options]
    \\
    \\Sign in with OAuth (chatgpt, grok, codex, claude) or save a provider API key to
    \\~/.handz/auth.json (mode 0600).
    \\
    \\Supported services:
    \\  chatgpt       ChatGPT OAuth 2.0 + PKCE sign-in (paste redirect URL)
    \\  grok          Grok OAuth 2.0 device-code sign-in
    \\  codex         Codex device-code sign-in (prints verification URL and one-time code)
    \\  claude        Claude OAuth 2.0 + PKCE sign-in (paste code#state or callback URL)
    \\  openai        Save OPENAI_API_KEY     (OpenAI Responses API)
    \\  xai           Save XAI_API_KEY        (xAI Grok Responses API)
    \\  anthropic     Save ANTHROPIC_API_KEY  (Anthropic Messages API)
    \\  openrouter    Save OPENROUTER_API_KEY (OpenRouter Chat API)
    \\  gemini        Save GEMINI_API_KEY     (Google Gemini OpenAI-compatible API)
    \\  cerebras      Save CEREBRAS_API_KEY   (Cerebras Inference Chat API)
    \\
    \\Self-hosted servers (qwengine, SGLang, llama-server, vLLM) need no login:
    \\  hz -p "task" --provider openai-chat --api-base http://127.0.0.1:8004/v1 --auth none
    \\
    \\Options:
    \\  --default             Set this provider as default in ~/.handz/config.json
    \\  --key-env NAME        Save an API key under a custom env variable name
    \\  --new-account         Force a fresh ChatGPT account prompt
    \\  -h, --help            Show this help
    \\
;

fn saveDefaultPreset(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    preset: store.ServicePreset,
    out_w: ?*Io.Writer,
) !void {
    try store.saveSetting(allocator, io, home, "provider", .{ .string = preset.provider.toString() });
    try store.saveSetting(allocator, io, home, "api_base", .{ .string = preset.api_base });
    try store.saveSetting(
        allocator,
        io,
        home,
        "api_key_env",
        if (preset.api_key_env.len > 0) .{ .string = preset.api_key_env } else .null,
    );
    try store.saveSetting(allocator, io, home, "model", .{ .string = preset.default_model });
    try store.saveSetting(allocator, io, home, "auth", .{ .string = preset.default_auth.toString() });
    try store.saveSetting(allocator, io, home, "reasoning_effort", .{ .string = preset.default_effort orelse "high" });
    const def_msg = try std.fmt.allocPrint(allocator, "Default provider set to {s} ({s}).\n", .{ preset.label, preset.default_model });
    defer allocator.free(def_msg);
    writeOptStream(io, out_w, false, def_msg);
}

fn oauthDisabledDetail(
    comptime label: []const u8,
    comptime oauth_flag: []const u8,
    comptime prov_flag: []const u8,
    comptime enable_net: bool,
    comptime prov_enabled: bool,
    comptime api_hint: ?[]const u8,
) []const u8 {
    if (!enable_net) {
        return label ++ " OAuth is disabled in this no-net build (-Dno-net=true)";
    }
    const base = if (!prov_enabled)
        label ++ " OAuth is disabled in this build (provider '" ++ prov_flag ++ "' is compiled out; rebuild with -Dproviders=" ++ prov_flag ++ " or -Dproviders=all)"
    else
        label ++ " OAuth is disabled in this build (rebuild with -Doauth=" ++ oauth_flag ++ " or -Doauth=all)";
    return if (api_hint) |hint| base ++ hint else base;
}

fn cmdLoginWithIo(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
    in_file: ?Io.File,
    out_w: ?*Io.Writer,
    err_w: ?*Io.Writer,
) !u8 {
    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);
    const astore = auth.AuthStore.init(allocator, io, home, environ_map);

    var service_arg: ?[]const u8 = null;
    var key_env_override: ?[]const u8 = null;
    var set_default = false;
    var new_account = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            writeOptStream(io, out_w, false, LOGIN_HELP);
            return 0;
        } else if (std.mem.eql(u8, arg, "--key-env")) {
            if (i + 1 >= args.len or args[i + 1].len == 0) {
                writeOptStream(io, err_w, true, "hz login: --key-env requires a variable name\n");
                return 2;
            }
            i += 1;
            key_env_override = args[i];
        } else if (std.mem.eql(u8, arg, "--default")) {
            set_default = true;
        } else if (std.mem.eql(u8, arg, "--new-account")) {
            new_account = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "Unknown option for `hz login`: {s}\nRun `hz login --help` for usage.\n", .{arg});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        } else {
            if (service_arg != null) {
                const msg = try std.fmt.allocPrint(allocator, "hz login: unexpected positional argument '{s}' (service '{s}' already specified)\n", .{ arg, service_arg.? });
                defer allocator.free(msg);
                writeOptStream(io, err_w, true, msg);
                return 2;
            }
            service_arg = arg;
        }
    }

    if (service_arg == null and key_env_override == null) {
        if (args.len == 0) {
            writeOptStream(io, out_w, false, LOGIN_HELP);
            return 0;
        }
        writeOptStream(io, err_w, true, "hz login: missing service name (e.g. `hz login chatgpt`, `hz login grok`, `hz login codex`, `hz login claude`, `hz login openai`, or `--key-env NAME`)\nRun `hz login --help` for usage.\n");
        return 2;
    }

    const service: []const u8 = service_arg orelse "";
    const should_set_default = set_default or !hasConfiguredGlobalProvider(allocator, io, home);

    if (key_env_override == null and std.ascii.eqlIgnoreCase(service, "grok")) {
        const grok_disabled_detail = comptime oauthDisabledDetail(
            "Grok",
            "grok",
            "responses",
            build_options.enable_net,
            build_options.enable_responses,
            "; save an API key with `hz login xai`",
        );
        if (comptime !build_options.enable_grok_oauth) {
            const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{grok_disabled_detail});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        }

        var res = astore.loginGrokDeviceCode(false) catch |err| {
            const detail: []const u8 = switch (err) {
                error.OAuthDisabled => grok_disabled_detail,
                error.DeviceCodeExpired => "device code expired; run `hz login grok` again",
                error.LoginDenied => "authorization was denied",
                else => @errorName(err),
            };
            const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{detail});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        defer res.deinit(allocator);

        const ok_msg = if (res.email) |em|
            try std.fmt.allocPrint(allocator, "Signed in with Grok as {s}.\n", .{em})
        else
            try allocator.dupe(u8, "Signed in with Grok.\n");
        defer allocator.free(ok_msg);
        writeOptStream(io, out_w, false, ok_msg);

        if (should_set_default) {
            try saveDefaultPreset(allocator, io, home, store.findServicePreset("grok").?, out_w);
        }
        return 0;
    }

    if (key_env_override == null and std.ascii.eqlIgnoreCase(service, "codex")) {
        const codex_disabled_detail = comptime oauthDisabledDetail(
            "Codex",
            "codex",
            "responses",
            build_options.enable_net,
            build_options.enable_responses,
            null,
        );
        if (comptime !build_options.enable_codex_oauth) {
            const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{codex_disabled_detail});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        }
        var res = astore.loginCodexDeviceCode(false) catch |err| {
            const detail: []const u8 = switch (err) {
                error.OAuthDisabled => codex_disabled_detail,
                error.DeviceCodeExpired => "device code expired; run `hz login codex` again",
                error.LoginDenied => "authorization was denied",
                else => @errorName(err),
            };
            const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{detail});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        defer res.deinit(allocator);
        const ok_msg = if (res.email) |em|
            try std.fmt.allocPrint(allocator, "Signed in with Codex as {s}.\n", .{em})
        else
            try allocator.dupe(u8, "Signed in with Codex.\n");
        defer allocator.free(ok_msg);
        writeOptStream(io, out_w, false, ok_msg);
        if (should_set_default) {
            try saveDefaultPreset(allocator, io, home, store.findServicePreset("codex").?, out_w);
        }
        return 0;
    }

    if (key_env_override == null and std.ascii.eqlIgnoreCase(service, "claude")) {
        const claude_disabled_detail = comptime oauthDisabledDetail(
            "Claude",
            "claude",
            "anthropic",
            build_options.enable_net,
            build_options.enable_anthropic,
            "; save an API key with `hz login anthropic`",
        );
        if (comptime !build_options.enable_claude_oauth) {
            const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{claude_disabled_detail});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        }
        const NotifyCtx = struct {
            io: Io,
            out_w: ?*Io.Writer,

            fn notify(ctx_ptr: ?*anyopaque, msg: []const u8) void {
                const self: *const @This() = @ptrCast(@alignCast(ctx_ptr.?));
                writeOptStream(self.io, self.out_w, false, msg);
            }
        };
        var notify_ctx = NotifyCtx{ .io = io, .out_w = out_w };
        var res = astore.loginClaude(.{
            .in_file = in_file,
            .notify_ctx = @ptrCast(&notify_ctx),
            .notify_fn = NotifyCtx.notify,
        }) catch |err| {
            const detail: []const u8 = switch (err) {
                error.OAuthDisabled => claude_disabled_detail,
                else => @errorName(err),
            };
            const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{detail});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        defer res.deinit(allocator);
        const ok_msg = if (res.account_uuid) |uuid|
            try std.fmt.allocPrint(allocator, "Signed in with Claude ({s}).\n", .{uuid})
        else
            try allocator.dupe(u8, "Signed in with Claude.\n");
        defer allocator.free(ok_msg);
        writeOptStream(io, out_w, false, ok_msg);
        if (should_set_default) {
            try saveDefaultPreset(allocator, io, home, store.findServicePreset("claude").?, out_w);
        }
        return 0;
    }

    if (key_env_override == null and std.ascii.eqlIgnoreCase(service, "chatgpt")) {
        const chatgpt_disabled_detail = comptime oauthDisabledDetail(
            "ChatGPT",
            "chatgpt",
            "responses",
            build_options.enable_net,
            build_options.enable_responses,
            "; save an API key with `hz login <service>` or use `--auth none`",
        );
        if (comptime !build_options.enable_chatgpt_oauth) {
            const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{chatgpt_disabled_detail});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        }
        const NotifyCtx = struct {
            io: Io,
            out_w: ?*Io.Writer,

            fn notify(ctx_ptr: ?*anyopaque, msg: []const u8) void {
                const self: *const @This() = @ptrCast(@alignCast(ctx_ptr.?));
                writeOptStream(self.io, self.out_w, false, msg);
            }
        };
        var notify_ctx = NotifyCtx{ .io = io, .out_w = out_w };
        var res = astore.loginChatGpt(.{
            .new_account = new_account,
            .in_file = in_file,
            .notify_ctx = @ptrCast(&notify_ctx),
            .notify_fn = NotifyCtx.notify,
        }) catch |err| {
            const detail: []const u8 = switch (err) {
                error.OAuthDisabled => chatgpt_disabled_detail,
                else => @errorName(err),
            };
            const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{detail});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        defer res.deinit(allocator);

        const who = res.email orelse res.subject;
        if (res.plan_usage) {
            const ok_msg = try std.fmt.allocPrint(
                allocator,
                "Signed in with ChatGPT as {s}.\nUsing ChatGPT plan · Manage usage: {s}\n",
                .{ who, auth.USAGE_URL },
            );
            defer allocator.free(ok_msg);
            writeOptStream(io, out_w, false, ok_msg);
        } else {
            const warn_msg = try std.fmt.allocPrint(
                allocator,
                "Signed in as {s}, but this account does not have ChatGPT plan usage scope enabled.\n",
                .{who},
            );
            defer allocator.free(warn_msg);
            writeOptStream(io, err_w, true, warn_msg);
        }

        if (should_set_default and res.plan_usage) {
            try saveDefaultPreset(allocator, io, home, store.findServicePreset("chatgpt").?, out_w);
        }
        return if (res.plan_usage) 0 else 1;
    }

    const preset = if (service.len > 0) store.findServicePreset(service) else null;
    const env_name = key_env_override orelse blk: {
        if (preset) |p| {
            if (p.api_key_env.len > 0) break :blk p.api_key_env;
        }
        const msg = try std.fmt.allocPrint(allocator, "Unknown service '{s}'. Use chatgpt, grok, codex, claude, openai, xai, anthropic, openrouter, gemini, cerebras, or --key-env NAME.\n", .{service});
        defer allocator.free(msg);
        writeOptStream(io, err_w, true, msg);
        return 2;
    };
    const label = if (preset) |p| p.label else env_name;
    const prompt_txt = try std.fmt.allocPrint(allocator, "{s} API key: ", .{label});
    defer allocator.free(prompt_txt);
    writeOptStream(io, err_w, true, prompt_txt);
    const key_raw = try readSecretLineFromFile(allocator, io, in_file orelse Io.File.stdin());
    defer allocator.free(key_raw);
    const key = std.mem.trim(u8, key_raw, " \t\r\n");
    if (key.len == 0) {
        writeOptStream(io, err_w, true, "No key given; nothing was saved.\n");
        return 1;
    }
    _ = try astore.setApiKey(env_name, key);
    const ap = try astore.authPath(allocator);
    defer allocator.free(ap);
    const saved_msg = try std.fmt.allocPrint(
        allocator,
        "Saved {s} in {s} (mode 0600). Used when ${s} is unset in the environment.\n",
        .{ env_name, ap, env_name },
    );
    defer allocator.free(saved_msg);
    writeOptStream(io, out_w, false, saved_msg);

    if (should_set_default) {
        if (preset) |p| {
            if (p.api_key_env.len > 0) {
                try saveDefaultPreset(allocator, io, home, p, out_w);
                if (key_env_override) |ke| {
                    try store.saveSetting(allocator, io, home, "api_key_env", .{ .string = ke });
                }
            }
        }
    }
    return 0;
}

const LOGOUT_HELP =
    \\Usage: hz logout <SERVICE | --all> [--key-env NAME]
    \\
    \\Sign out of OAuth (chatgpt, grok, codex, claude) or remove saved API key(s) from ~/.handz/auth.json.
    \\Services: chatgpt, grok, codex, claude, openai, xai, anthropic, openrouter, gemini, cerebras
    \\
    \\Options:
    \\  --all            Sign out of all OAuth accounts and remove all saved API keys
    \\  --key-env NAME   Remove a saved API key by environment variable name
    \\  -h, --help       Show this help
    \\
;

pub fn cmdLogout(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    return cmdLogoutWithWriters(allocator, io, environ_map, args, null, null);
}

fn cmdLogoutWithWriters(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
    out_w: ?*Io.Writer,
    err_w: ?*Io.Writer,
) !u8 {
    var service: []const u8 = "";
    var has_service = false;
    var clear_all = false;
    var key_env_override: ?[]const u8 = null;
    var end_of_opts = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_of_opts and std.mem.eql(u8, a, "--")) {
            end_of_opts = true;
            continue;
        }
        if (!end_of_opts and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"))) {
            writeOptStream(io, out_w, false, LOGOUT_HELP);
            return 0;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--all")) {
            clear_all = true;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--key-env")) {
            if (i + 1 >= args.len or args[i + 1].len == 0) {
                writeOptStream(io, err_w, true, "hz logout: --key-env requires a variable name\n");
                return 2;
            }
            i += 1;
            key_env_override = args[i];
        } else if (!end_of_opts and std.mem.startsWith(u8, a, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "hz logout: unknown option '{s}'\nRun `hz logout --help` for usage.\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        } else if (!has_service) {
            service = a;
            has_service = true;
        } else {
            const msg = try std.fmt.allocPrint(allocator, "hz logout: unexpected argument '{s}'\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        }
    }

    if (!has_service and !clear_all and key_env_override == null) {
        writeOptStream(io, out_w, false, LOGOUT_HELP);
        return 0;
    }

    if (clear_all and (has_service or key_env_override != null)) {
        writeOptStream(io, err_w, true, "hz logout: --all cannot be combined with a service name or --key-env\n");
        return 2;
    }
    if (has_service and key_env_override != null) {
        writeOptStream(io, err_w, true, "hz logout: cannot combine a service name with --key-env\n");
        return 2;
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);
    const astore = auth.AuthStore.init(allocator, io, home, environ_map);

    if (clear_all) {
        var had_err = false;
        _ = astore.logoutChatGpt() catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to sign out ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            had_err = true;
            break :blk false;
        };
        _ = astore.logoutGrok() catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to sign out of Grok ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            had_err = true;
            break :blk false;
        };
        var codex_concurrent = false;
        if (astore.logoutCodex()) |res| {
            codex_concurrent = res.concurrent_change;
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to sign out of Codex ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            had_err = true;
        }
        _ = astore.logoutClaude() catch |err| blk: {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to sign out of Claude ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            had_err = true;
            break :blk false;
        };
        const saved_names = astore.listSavedApiKeyNames() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to read auth.json ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        defer {
            for (saved_names) |n| allocator.free(n);
            allocator.free(saved_names);
        }
        var removed_keys: usize = 0;
        for (saved_names) |env_name| {
            const removed = astore.setApiKey(env_name, null) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to update auth.json ({s})\n", .{@errorName(err)});
                defer allocator.free(msg);
                writeOptStream(io, err_w, true, msg);
                return 1;
            };
            if (removed) removed_keys += 1;
        }
        if (had_err) return 1;
        const msg = if (codex_concurrent)
            try std.fmt.allocPrint(
                allocator,
                "Signed out of ChatGPT, Grok, and Claude OAuth (a newer Codex sign-in appeared concurrently and was kept) and removed {d} saved API key(s).\n",
                .{removed_keys},
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "Signed out of ChatGPT, Grok, Codex, and Claude OAuth and removed {d} saved API key(s).\n",
                .{removed_keys},
            );
        defer allocator.free(msg);
        writeOptStream(io, out_w, false, msg);
        return 0;
    }

    if (key_env_override == null and std.ascii.eqlIgnoreCase(service, "grok")) {
        const removed = astore.logoutGrok() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to sign out of Grok ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        if (removed) {
            writeOptStream(io, out_w, false, "Signed out of Grok.\n");
        } else {
            writeOptStream(io, out_w, false, "Not signed in with Grok.\n");
        }
        return 0;
    }

    if (key_env_override == null and std.ascii.eqlIgnoreCase(service, "codex")) {
        const res = astore.logoutCodex() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to sign out of Codex ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        if (res.concurrent_change) {
            if (res.revoked) {
                writeOptStream(io, out_w, false, "Previous Codex token revoked; a newer Codex sign-in is still active.\n");
            } else {
                writeOptStream(io, out_w, false, "Codex sign-in changed concurrently; kept the newer sign-in.\n");
            }
        } else if (!res.removed) {
            writeOptStream(io, out_w, false, "Not signed in with Codex.\n");
        } else if (res.revoked) {
            writeOptStream(io, out_w, false, "Signed out of Codex; the refresh token was revoked.\n");
        } else {
            writeOptStream(io, out_w, false, "Signed out of Codex locally (remote revocation could not be confirmed).\n");
        }
        return 0;
    }

    if (key_env_override == null and std.ascii.eqlIgnoreCase(service, "claude")) {
        const removed = astore.logoutClaude() catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to sign out of Claude ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        if (removed) {
            writeOptStream(io, out_w, false, "Signed out of Claude.\n");
        } else {
            writeOptStream(io, out_w, false, "Not signed in with Claude.\n");
        }
        return 0;
    }

    if (key_env_override != null or !std.ascii.eqlIgnoreCase(service, "chatgpt")) {
        const preset = store.findServicePreset(service);
        const env_name = key_env_override orelse blk: {
            if (preset) |p| {
                if (p.api_key_env.len > 0) break :blk p.api_key_env;
            }
            writeOptStream(io, err_w, true, "Unknown service.\n");
            return 2;
        };
        const removed = astore.setApiKey(env_name, null) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to update auth.json ({s})\n", .{@errorName(err)});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        };
        const msg = if (removed)
            try std.fmt.allocPrint(allocator, "Removed saved {s} API key.\n", .{env_name})
        else
            try std.fmt.allocPrint(allocator, "No saved {s} API key.\n", .{env_name});
        defer allocator.free(msg);
        writeOptStream(io, out_w, false, msg);
        return 0;
    }

    const revoked = astore.logoutChatGpt() catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const msg = try std.fmt.allocPrint(allocator, "hz logout: failed to sign out ({s})\n", .{@errorName(err)});
        defer allocator.free(msg);
        writeOptStream(io, err_w, true, msg);
        return 1;
    };
    if (revoked) {
        writeOptStream(io, out_w, false, "Signed out; the refresh token was revoked.\n");
    } else {
        writeOptStream(io, out_w, false, "Signed out locally (remote revocation could not be confirmed).\n");
    }
    return 0;
}

const STATUS_HELP =
    \\Usage: hz status
    \\
    \\Show default provider, active OAuth sign-ins, configured API keys, paths, and build profile.
    \\Exits 0 if at least one credential is configured, 1 otherwise.
    \\
    \\Options:
    \\  -h, --help   Show this help
    \\
;

pub fn cmdStatus(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    return cmdStatusWithWriters(allocator, io, environ_map, args, null, null);
}

fn nonEmptyTrimmedField(obj: Value, key: []const u8) ?[]const u8 {
    const raw = json_util.getString(obj, key) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

fn writeStatusDefaultLine(
    allocator: Allocator,
    io: Io,
    home: []const u8,
    astore: auth.AuthStore,
    out_w: ?*Io.Writer,
) !void {
    if (store.loadSettingsRaw(allocator, io, home) catch null) |raw| {
        defer allocator.free(raw);
        if (json_util.parse(allocator, raw)) |parsed_val| {
            var parsed = parsed_val;
            defer parsed.deinit();
            if (parsed.value == .object) {
                const prov = nonEmptyTrimmedField(parsed.value, "provider");
                const model = nonEmptyTrimmedField(parsed.value, "model");
                const effort = nonEmptyTrimmedField(parsed.value, "reasoning_effort") orelse
                    nonEmptyTrimmedField(parsed.value, "effort");
                const api_base = nonEmptyTrimmedField(parsed.value, "api_base");
                if (prov != null or model != null or api_base != null) {
                    var line_buf: Io.Writer.Allocating = .init(allocator);
                    defer line_buf.deinit();
                    try line_buf.writer.writeAll("Default:  ");
                    var count: usize = 0;
                    const parts = [_]?[]const u8{ prov, model, effort, api_base };
                    for (parts) |part_opt| {
                        if (part_opt) |part| {
                            if (count > 0) try line_buf.writer.writeAll(" · ");
                            try line_buf.writer.writeAll(part);
                            count += 1;
                        }
                    }
                    try line_buf.writer.writeAll(" (config.json)\n");
                    writeOptStream(io, out_w, false, line_buf.written());
                    return;
                }
            }
        } else |_| {}
    }

    if (detectSingleCredentialPreset(astore)) |preset_name| {
        if (store.findServicePreset(preset_name)) |preset| {
            const line = try std.fmt.allocPrint(allocator, "Default:  auto-detect: {s} ({s})\n", .{ preset.name, preset.default_model });
            defer allocator.free(line);
            writeOptStream(io, out_w, false, line);
            return;
        }
    }

    writeOptStream(io, out_w, false, "Default:  none configured\n");
}

fn writeStatusApiKeyRow(
    allocator: Allocator,
    io: Io,
    out_w: ?*Io.Writer,
    env_name: []const u8,
    src: []const u8,
) !void {
    const col_w: usize = 20;
    const pad: usize = if (env_name.len + 2 <= col_w) col_w - env_name.len else 2;
    const spaces: [20]u8 = @splat(' ');
    const line = try std.fmt.allocPrint(allocator, "  {s}{s}{s}\n", .{ env_name, spaces[0..pad], src });
    defer allocator.free(line);
    writeOptStream(io, out_w, false, line);
}

fn isPresetApiKeyEnv(env_name: []const u8) bool {
    for (store.SERVICE_PRESETS) |p| {
        if (p.api_key_env.len > 0 and std.mem.eql(u8, p.api_key_env, env_name)) return true;
    }
    return false;
}

fn cmdStatusWithWriters(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
    out_w: ?*Io.Writer,
    err_w: ?*Io.Writer,
) !u8 {
    for (args) |a| {
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            writeOptStream(io, out_w, false, STATUS_HELP);
            return 0;
        } else if (std.mem.startsWith(u8, a, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "hz status: unknown option '{s}'\nRun `hz status --help` for usage.\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        } else {
            const msg = try std.fmt.allocPrint(allocator, "hz status: unexpected argument '{s}'\nRun `hz status --help` for usage.\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        }
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);
    const astore = auth.AuthStore.init(allocator, io, home, environ_map);

    try writeStatusDefaultLine(allocator, io, home, astore, out_w);

    var any_cred = false;
    if (comptime (build_options.enable_chatgpt_oauth or build_options.enable_grok_oauth or build_options.enable_codex_oauth or build_options.enable_claude_oauth)) {
        writeOptStream(io, out_w, false, "OAuth:\n");
    }

    if (comptime build_options.enable_chatgpt_oauth) {
        if (try astore.activeAccountSummary()) |acct_val| {
            var acct = acct_val;
            defer acct.deinit(allocator);
            if (acct.has_refresh) {
                any_cred = true;
                const line = try std.fmt.allocPrint(
                    allocator,
                    "  chatgpt   signed in as {s} (plan_usage={any})\n",
                    .{ acct.email orelse acct.subject, acct.plan_usage },
                );
                defer allocator.free(line);
                writeOptStream(io, out_w, false, line);
            } else {
                writeOptStream(io, out_w, false, "  chatgpt   not signed in (`hz login chatgpt`)\n");
            }
        } else {
            writeOptStream(io, out_w, false, "  chatgpt   not signed in (`hz login chatgpt`)\n");
        }
    }

    if (comptime build_options.enable_grok_oauth) {
        if (try astore.grokStatus()) |gs_val| {
            var gs = gs_val;
            defer gs.deinit(allocator);
            if (gs.has_refresh or !gs.expired) any_cred = true;
            const state_str: []const u8 = if (!gs.expired)
                "active"
            else if (gs.has_refresh)
                "expired, refreshable"
            else
                "expired";
            const line = if (gs.email) |em|
                try std.fmt.allocPrint(allocator, "  grok      signed in as {s} ({s})\n", .{ em, state_str })
            else
                try std.fmt.allocPrint(allocator, "  grok      signed in ({s}, issuer={s})\n", .{ state_str, gs.issuer });
            defer allocator.free(line);
            writeOptStream(io, out_w, false, line);
        } else {
            writeOptStream(io, out_w, false, "  grok      not signed in (`hz login grok`)\n");
        }
    }

    if (comptime build_options.enable_codex_oauth) {
        if (try astore.codexStatus()) |cs_val| {
            var cs = cs_val;
            defer cs.deinit(allocator);
            if (cs.has_refresh or !cs.expired) any_cred = true;
            const state_str: []const u8 = if (!cs.expired)
                "active"
            else if (cs.has_refresh)
                "expired, refreshable"
            else
                "expired";
            const line = if (cs.email) |em|
                try std.fmt.allocPrint(allocator, "  codex     signed in as {s} ({s})\n", .{ em, state_str })
            else
                try std.fmt.allocPrint(allocator, "  codex     signed in ({s})\n", .{state_str});
            defer allocator.free(line);
            writeOptStream(io, out_w, false, line);
        } else {
            writeOptStream(io, out_w, false, "  codex     not signed in (`hz login codex`)\n");
        }
    }

    if (comptime build_options.enable_claude_oauth) {
        if (try astore.claudeStatus()) |cs_val| {
            var cs = cs_val;
            defer cs.deinit(allocator);
            if (cs.has_refresh or !cs.expired) any_cred = true;
            const state_str: []const u8 = if (!cs.expired)
                "active"
            else if (cs.has_refresh)
                "expired, refreshable"
            else
                "expired";
            const line = if (cs.account_uuid) |uuid|
                try std.fmt.allocPrint(allocator, "  claude    signed in as {s} ({s})\n", .{ uuid, state_str })
            else
                try std.fmt.allocPrint(allocator, "  claude    signed in ({s})\n", .{state_str});
            defer allocator.free(line);
            writeOptStream(io, out_w, false, line);
        } else {
            writeOptStream(io, out_w, false, "  claude    not signed in (`hz login claude`)\n");
        }
    }

    writeOptStream(io, out_w, false, "API Keys:\n");
    var any_api_key = false;
    for (store.SERVICE_PRESETS) |p| {
        if (p.api_key_env.len == 0) continue;
        const from_env = hasNonEmptyEnv(environ_map, p.api_key_env);
        const saved = try astore.getSavedApiKey(p.api_key_env);
        defer if (saved) |s| allocator.free(s);
        if (from_env or saved != null) {
            any_cred = true;
            any_api_key = true;
            const src = if (from_env) "environment" else "saved";
            try writeStatusApiKeyRow(allocator, io, out_w, p.api_key_env, src);
        }
    }
    const extra_saved = try astore.listSavedApiKeyNames();
    defer {
        for (extra_saved) |n| allocator.free(n);
        allocator.free(extra_saved);
    }
    for (extra_saved) |env_name| {
        if (isPresetApiKeyEnv(env_name)) continue;
        any_cred = true;
        any_api_key = true;
        const src = if (hasNonEmptyEnv(environ_map, env_name)) "environment" else "saved";
        try writeStatusApiKeyRow(allocator, io, out_w, env_name, src);
    }
    if (!any_api_key) {
        writeOptStream(io, out_w, false, "  (none)\n");
    }

    const ap = try astore.authPath(allocator);
    defer allocator.free(ap);
    const paths_line = try std.fmt.allocPrint(allocator, "Paths:    home={s}  auth={s}\n", .{ home, ap });
    defer allocator.free(paths_line);
    writeOptStream(io, out_w, false, paths_line);

    var pbuf: [256]u8 = undefined;
    var pw: Io.Writer = .fixed(&pbuf);
    pw.writeAll("Build:    ") catch {};
    writeBuildProfileFields(&pw) catch {};
    writeOptStream(io, out_w, false, pw.buffered());
    return if (any_cred) 0 else 1;
}

pub fn cmdSessions(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    return cmdSessionsWithWriters(allocator, io, environ_map, args, null, null);
}

fn cmdSessionsWithWriters(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
    out_w: ?*Io.Writer,
    err_w: ?*Io.Writer,
) !u8 {
    var action: []const u8 = "list";
    var has_action = false;
    var target_id: ?[]const u8 = null;
    var show_all = false;
    var limit: usize = 30;
    var end_of_opts = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_of_opts and std.mem.eql(u8, a, "--")) {
            end_of_opts = true;
            continue;
        }
        if (!end_of_opts and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"))) {
            writeOptStream(
                io,
                out_w,
                false,
                "Usage: hz sessions [list [--all] [--limit N] | rm <id-prefix>]\n\n" ++
                    "List or remove sessions stored under ~/.handz/sessions.\n",
            );
            return 0;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--all")) {
            show_all = true;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--limit")) {
            if (i + 1 >= args.len) {
                writeOptStream(io, err_w, true, "hz sessions: --limit requires a positive integer\n");
                return 2;
            }
            i += 1;
            const parsed = std.fmt.parseInt(usize, args[i], 10) catch {
                const msg = try std.fmt.allocPrint(allocator, "hz sessions: invalid --limit value '{s}' (expected positive integer)\n", .{args[i]});
                defer allocator.free(msg);
                writeOptStream(io, err_w, true, msg);
                return 2;
            };
            if (parsed == 0) {
                writeOptStream(io, err_w, true, "hz sessions: invalid --limit value '0' (expected positive integer)\n");
                return 2;
            }
            limit = parsed;
        } else if (!end_of_opts and std.mem.startsWith(u8, a, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "hz sessions: unknown option '{s}'\nRun `hz sessions --help` for usage.\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        } else if (!has_action) {
            if (std.mem.eql(u8, a, "list") or std.mem.eql(u8, a, "rm")) {
                action = a;
                has_action = true;
            } else {
                const msg = try std.fmt.allocPrint(allocator, "hz sessions: unknown subcommand '{s}' (expected 'list' or 'rm')\n", .{a});
                defer allocator.free(msg);
                writeOptStream(io, err_w, true, msg);
                return 2;
            }
        } else if (std.mem.eql(u8, action, "rm") and target_id == null) {
            target_id = a;
        } else {
            const msg = try std.fmt.allocPrint(allocator, "hz sessions: unexpected argument '{s}'\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        }
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    if (std.mem.eql(u8, action, "rm")) {
        const id = target_id orelse {
            writeOptStream(io, err_w, true, "Usage: hz sessions rm <session-id-prefix>\n");
            return 2;
        };
        const found = (try store.findSessionByPrefix(allocator, io, home, id)) orelse {
            writeOptStream(io, err_w, true, "No unique session matches that prefix.\n");
            return 1;
        };
        defer allocator.free(found);
        store.removeSession(allocator, io, found) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SessionActive => {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "hz sessions rm: session '{s}' is currently active (locked by another process)\n",
                    .{std.fs.path.basename(found)},
                );
                defer allocator.free(msg);
                writeOptStream(io, err_w, true, msg);
                return 1;
            },
            else => {
                const msg = try std.fmt.allocPrint(
                    allocator,
                    "hz sessions rm: failed to remove session '{s}' ({s})\n",
                    .{ std.fs.path.basename(found), @errorName(err) },
                );
                defer allocator.free(msg);
                writeOptStream(io, err_w, true, msg);
                return 1;
            },
        };
        const msg = try std.fmt.allocPrint(allocator, "Removed {s}\n", .{std.fs.path.basename(found)});
        defer allocator.free(msg);
        writeOptStream(io, out_w, false, msg);
        return 0;
    }

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const filter_cwd: ?[]const u8 = if (show_all) null else cwd_buf[0..cwd_len];

    const list = try store.listSessions(allocator, io, home, filter_cwd);
    defer {
        for (list) |*s| s.deinit(allocator);
        allocator.free(list);
    }

    if (list.len == 0) {
        writeOptStream(io, out_w, false, if (show_all) "No sessions yet.\n" else "No sessions in this directory (use `--all`).\n");
        return 0;
    }

    const n = @min(list.len, limit);
    for (list[0..n]) |s| {
        const line = try std.fmt.allocPrint(
            allocator,
            "{s}  {d:>4} calls  {d:>8} in  {s}  {s}\n",
            .{ s.id, s.model_calls, s.input_tokens, s.model, if (show_all) s.cwd else s.title },
        );
        defer allocator.free(line);
        writeOptStream(io, out_w, false, line);
    }
    return 0;
}

pub fn cmdTrace(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    return cmdTraceWithWriters(allocator, io, environ_map, args, null, null);
}

fn cmdTraceWithWriters(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
    out_w: ?*Io.Writer,
    err_w: ?*Io.Writer,
) !u8 {
    var target_id: ?[]const u8 = null;
    var req_num: ?u64 = null;
    var verify_flag = false;
    var end_of_opts = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_of_opts and std.mem.eql(u8, a, "--")) {
            end_of_opts = true;
            continue;
        }
        if (!end_of_opts and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"))) {
            writeOptStream(
                io,
                out_w,
                false,
                "Usage: hz trace [SESSION_ID] [--request N | --verify]\n\n" ++
                    "Inspect or verify content-addressed call traces in ~/.handz/trace/<id>/.\n",
            );
            return 0;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--verify")) {
            verify_flag = true;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--request")) {
            if (i + 1 >= args.len) {
                writeOptStream(io, err_w, true, "hz trace: --request requires a positive integer\n");
                return 2;
            }
            i += 1;
            const parsed = std.fmt.parseInt(u64, args[i], 10) catch {
                const msg = try std.fmt.allocPrint(allocator, "hz trace: invalid --request value '{s}' (expected positive integer)\n", .{args[i]});
                defer allocator.free(msg);
                writeOptStream(io, err_w, true, msg);
                return 2;
            };
            if (parsed == 0) {
                writeOptStream(io, err_w, true, "hz trace: invalid --request value '0' (expected positive integer)\n");
                return 2;
            }
            req_num = parsed;
        } else if (!end_of_opts and std.mem.startsWith(u8, a, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "hz trace: unknown option '{s}'\nRun `hz trace --help` for usage.\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        } else if (target_id == null) {
            target_id = a;
        } else {
            const msg = try std.fmt.allocPrint(allocator, "hz trace: unexpected argument '{s}'\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        }
    }

    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var sdir: ?[]u8 = null;
    defer if (sdir) |d| allocator.free(d);
    if (target_id) |id| {
        sdir = try store.findSessionByPrefix(allocator, io, home, id);
    } else {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.process.currentPath(io, &cwd_buf);
        const list = try store.listSessions(allocator, io, home, cwd_buf[0..cwd_len]);
        defer {
            for (list) |*s| s.deinit(allocator);
            allocator.free(list);
        }
        if (list.len > 0) sdir = try allocator.dupe(u8, list[0].path);
    }

    if (sdir == null) {
        writeOptStream(io, err_w, true, "No matching session found.\n");
        return 1;
    }

    const tdir = try store.traceDir(allocator, sdir.?);
    defer allocator.free(tdir);
    const bpath = try std.fmt.allocPrint(allocator, "{s}/blobs.jsonl", .{tdir});
    defer allocator.free(bpath);
    const rpath = try std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{tdir});
    defer allocator.free(rpath);

    const braw = store.readFileAllocAuto(allocator, io, bpath, 64 * 1024 * 1024) catch {
        writeOptStream(io, err_w, true, "No call trace found for this session.\n");
        return 1;
    };
    defer allocator.free(braw);
    const rraw = store.readFileAllocAuto(allocator, io, rpath, 64 * 1024 * 1024) catch "";
    defer if (rraw.len > 0) allocator.free(rraw);

    var reader = try core.calltrace.TraceReader.parse(allocator, braw, rraw);
    defer reader.deinit();

    if (req_num) |n| {
        var aa = std.heap.ArenaAllocator.init(allocator);
        defer aa.deinit();
        const body = (try reader.rebuildBody(aa.allocator(), n)) orelse {
            writeOptStream(io, err_w, true, "Request number not found.\n");
            return 1;
        };
        const pretty = try json_util.stringifyPretty(aa.allocator(), body);
        writeOptStream(io, out_w, false, pretty);
        writeOptStream(io, out_w, false, "\n");
        return 0;
    }

    if (verify_flag) {
        var ok_n: usize = 0;
        var bad_n: usize = 0;
        var it = reader.requests.iterator();
        while (it.next()) |e| {
            if (try reader.verify(allocator, e.key_ptr.*)) {
                ok_n += 1;
            } else {
                bad_n += 1;
            }
        }
        const msg = try std.fmt.allocPrint(allocator, "{d} of {d} requests rebuild identically.\n", .{ ok_n, ok_n + bad_n });
        defer allocator.free(msg);
        writeOptStream(io, out_w, false, msg);
        return if (bad_n == 0) 0 else 1;
    }

    const hdr = try std.fmt.allocPrint(
        allocator,
        "{s} · {d} requests ({d} failed) · {d} context edits\n   #  turn  items   new  outcome\n",
        .{ std.fs.path.basename(sdir.?), reader.requests.count(), reader.failed_count, reader.edit_count },
    );
    defer allocator.free(hdr);
    writeOptStream(io, out_w, false, hdr);

    var it = reader.requests.iterator();
    while (it.next()) |e| {
        const r = e.value_ptr.*;
        const outcome = reader.response_summary.get(r.n) orelse "no outcome";
        const row = try std.fmt.allocPrint(allocator, "{d:>4}  {d:>4}  {d:>5}  {d:>4}  {s}\n", .{
            r.n, r.turn, r.item_hashes.len, r.new_count, outcome,
        });
        defer allocator.free(row);
        writeOptStream(io, out_w, false, row);
    }
    return 0;
}

fn writeOptStream(io: Io, writer_opt: ?*Io.Writer, is_stderr: bool, text: []const u8) void {
    if (writer_opt) |w| {
        w.writeAll(text) catch return;
        w.flush() catch {};
        return;
    }
    if (is_stderr) {
        writeStderr(io, text);
    } else {
        writeStdout(io, text);
    }
}

pub fn cmdAttach(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    return cmdAttachWithWriters(allocator, io, environ_map, args, null, null);
}

fn cmdAttachWithWriters(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
    out_w: ?*Io.Writer,
    err_w: ?*Io.Writer,
) !u8 {
    var image_path_opt: ?[]const u8 = null;
    var session_opt: ?[]const u8 = null;
    var end_of_opts = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (!end_of_opts and std.mem.eql(u8, a, "--")) {
            end_of_opts = true;
            continue;
        }
        if (!end_of_opts and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"))) {
            writeOptStream(
                io,
                out_w,
                false,
                "Usage: hz attach <path> [--session DIR]\n\n" ++
                    "Copies an image (PNG, JPEG, GIF, WEBP) into the session's content-addressed\n" ++
                    "blob store and queues it to be sent to the model on the next turn.\n\n" ++
                    "Options:\n" ++
                    "  --session DIR   Target session directory (defaults to $HANDZ_SESSION)\n" ++
                    "  -h, --help      Show this help\n",
            );
            return 0;
        } else if (!end_of_opts and std.mem.eql(u8, a, "--session")) {
            if (i + 1 >= args.len) {
                writeOptStream(io, err_w, true, "hz attach: --session requires a directory path\n");
                return 2;
            }
            i += 1;
            if (args[i].len == 0) {
                writeOptStream(io, err_w, true, "hz attach: --session requires a non-empty directory path\n");
                return 2;
            }
            session_opt = args[i];
        } else if (!end_of_opts and std.mem.startsWith(u8, a, "--session=")) {
            const val = a["--session=".len..];
            if (val.len == 0) {
                writeOptStream(io, err_w, true, "hz attach: --session requires a non-empty directory path\n");
                return 2;
            }
            session_opt = val;
        } else if (!end_of_opts and std.mem.startsWith(u8, a, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "hz attach: unknown option '{s}'\n", .{a});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 2;
        } else if (image_path_opt == null) {
            image_path_opt = a;
        } else {
            writeOptStream(io, err_w, true, "Usage: hz attach <path> [--session DIR]\n");
            return 2;
        }
    }

    const image_path = image_path_opt orelse {
        writeOptStream(io, err_w, true, "Usage: hz attach <path> [--session DIR]\n");
        return 2;
    };

    const session_dir: []const u8 = blk: {
        if (session_opt) |s| {
            if (s.len > 0) break :blk s;
        }
        if (environ_map) |em| {
            if (em.get("HANDZ_SESSION")) |s| {
                if (s.len > 0) break :blk s;
            }
        }
        writeOptStream(io, err_w, true, "hz attach requires --session DIR or $HANDZ_SESSION.\n");
        return 2;
    };

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd: []const u8 = if (std.process.currentPath(io, &cwd_buf)) |n| cwd_buf[0..n] else |_| ".";

    var blob = store.storeAttachmentBlob(
        allocator,
        io,
        session_dir,
        image_path,
        cwd,
        store.DEFAULT_MAX_ATTACHMENT_BYTES,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.FileNotFound => {
            const msg = try std.fmt.allocPrint(allocator, "hz attach: file not found: {s}\n", .{image_path});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        },
        error.ImageTooLarge => {
            const msg = try std.fmt.allocPrint(
                allocator,
                "hz attach: image exceeds maximum size ({d} bytes): {s}\n",
                .{ store.DEFAULT_MAX_ATTACHMENT_BYTES, image_path },
            );
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        },
        error.UnsupportedImageFormat => {
            const msg = try std.fmt.allocPrint(
                allocator,
                "hz attach: unsupported image format (expected PNG, JPEG, GIF, or WEBP): {s}\n",
                .{image_path},
            );
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        },
        error.InvalidPath, error.InvalidImageFile => {
            const msg = try std.fmt.allocPrint(allocator, "hz attach: invalid image path: {s}\n", .{image_path});
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        },
        else => {
            const msg = try std.fmt.allocPrint(
                allocator,
                "hz attach: failed to attach image ({s}): {s}\n",
                .{ @errorName(err), image_path },
            );
            defer allocator.free(msg);
            writeOptStream(io, err_w, true, msg);
            return 1;
        },
    };
    defer blob.deinit(allocator);

    try store.enqueueAttachment(allocator, io, session_dir, blob.blob_path, image_path, blob.media_type);

    const kb: usize = if (blob.bytes_len == 0) 0 else @max(@as(usize, 1), (blob.bytes_len + 512) / 1024);
    const confirmation = if (blob.width != null and blob.height != null)
        try std.fmt.allocPrint(
            allocator,
            "attached {s} ({s}, {d} KB, {d}x{d}) — visible on next turn\n",
            .{ image_path, blob.media_type, kb, blob.width.?, blob.height.? },
        )
    else
        try std.fmt.allocPrint(
            allocator,
            "attached {s} ({s}, {d} KB) — visible on next turn\n",
            .{ image_path, blob.media_type, kb },
        );
    defer allocator.free(confirmation);
    writeOptStream(io, out_w, false, confirmation);
    return 0;
}

test "buildSessionConfigJson defaults provider=openai-chat and auth=none for engine_plugin and writes new overrides" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-cfg-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    const cfg1 = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{
        .engine_plugin = "/tmp/libmock_engine_plugin.dylib",
        .engine_config = "{\"delay_ms\":5}",
        .persist_mode = "ephemeral",
        .ws_mode = "off",
        .parallel_tools = 4,
    });
    defer gpa.free(cfg1);

    var p1 = try json_util.parse(gpa, cfg1);
    defer p1.deinit();
    const expected_plugin_prov = if (comptime build_options.enable_chat)
        "openai-chat"
    else
        pmod.defaultEnabledProvider().toString();
    try std.testing.expectEqualStrings(expected_plugin_prov, json_util.getString(p1.value, "provider").?);
    try std.testing.expectEqualStrings("none", json_util.getString(p1.value, "auth").?);
    try std.testing.expectEqualStrings("ephemeral", json_util.getString(p1.value, "persist_mode").?);
    try std.testing.expectEqualStrings("off", json_util.getString(p1.value, "ws_mode").?);
    try std.testing.expectEqual(@as(i64, 4), json_util.getInt(p1.value, "parallel_tools").?);
    try std.testing.expectEqualStrings("/tmp/libmock_engine_plugin.dylib", json_util.getString(p1.value, "engine_plugin").?);
    try std.testing.expectEqualStrings("{\"delay_ms\":5}", json_util.getString(p1.value, "engine_config").?);

    const cfg2 = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{
        .engine_plugin = "/tmp/libmock_engine_plugin.dylib",
        .provider = "openai-responses",
        .auth_mode = "api_key",
    });
    defer gpa.free(cfg2);

    var p2 = try json_util.parse(gpa, cfg2);
    defer p2.deinit();
    try std.testing.expectEqualStrings("openai-responses", json_util.getString(p2.value, "provider").?);
    try std.testing.expectEqualStrings("api_key", json_util.getString(p2.value, "auth").?);

    try store.saveSetting(gpa, io, home, "provider", .{ .string = "openai-responses" });
    try store.saveSetting(gpa, io, home, "api_base", .{ .string = "https://api.openai.com/v1" });
    try store.saveSetting(gpa, io, home, "api_key_env", .{ .string = "OPENAI_API_KEY" });
    try store.saveSetting(gpa, io, home, "model", .{ .string = "gpt-6.1-sol" });

    const cfg3 = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{
        .provider = "cerebras",
    });
    defer gpa.free(cfg3);
    var p3 = try json_util.parse(gpa, cfg3);
    defer p3.deinit();
    try std.testing.expectEqualStrings("openai-chat", json_util.getString(p3.value, "provider").?);
    try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", json_util.getString(p3.value, "api_base").?);
    try std.testing.expectEqualStrings("CEREBRAS_API_KEY", json_util.getString(p3.value, "api_key_env").?);
    try std.testing.expectEqualStrings("qwen-3.8-27b", json_util.getString(p3.value, "model").?);

    const cfg4 = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{
        .provider = "cerebras",
        .model = "gpt-oss-120b",
    });
    defer gpa.free(cfg4);
    var p4 = try json_util.parse(gpa, cfg4);
    defer p4.deinit();
    try std.testing.expectEqualStrings("gpt-oss-120b", json_util.getString(p4.value, "model").?);
    try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", json_util.getString(p4.value, "api_base").?);

    const cfg_or = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{ .provider = "openrouter" });
    defer gpa.free(cfg_or);
    var p_or = try json_util.parse(gpa, cfg_or);
    defer p_or.deinit();
    try std.testing.expectEqualStrings("openai-chat", json_util.getString(p_or.value, "provider").?);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/v1", json_util.getString(p_or.value, "api_base").?);
    try std.testing.expectEqualStrings("OPENROUTER_API_KEY", json_util.getString(p_or.value, "api_key_env").?);
    try std.testing.expectEqualStrings("anthropic/claude-opus-5.6", json_util.getString(p_or.value, "model").?);

    const cfg_gem = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{ .provider = "google" });
    defer gpa.free(cfg_gem);
    var p_gem = try json_util.parse(gpa, cfg_gem);
    defer p_gem.deinit();
    try std.testing.expectEqualStrings("openai-chat", json_util.getString(p_gem.value, "provider").?);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/openai", json_util.getString(p_gem.value, "api_base").?);
    try std.testing.expectEqualStrings("GEMINI_API_KEY", json_util.getString(p_gem.value, "api_key_env").?);
    try std.testing.expectEqualStrings("gemini-4-neon", json_util.getString(p_gem.value, "model").?);

    try store.saveSetting(gpa, io, home, "auth", .{ .string = "chatgpt" });
    const cfg_ant = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{ .provider = "anthropic" });
    defer gpa.free(cfg_ant);
    var p_ant = try json_util.parse(gpa, cfg_ant);
    defer p_ant.deinit();
    try std.testing.expectEqualStrings("anthropic", json_util.getString(p_ant.value, "provider").?);
    try std.testing.expectEqualStrings("https://api.anthropic.com", json_util.getString(p_ant.value, "api_base").?);
    try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", json_util.getString(p_ant.value, "api_key_env").?);
    try std.testing.expectEqualStrings("claude-opus-5-6", json_util.getString(p_ant.value, "model").?);
    try std.testing.expectEqualStrings("api_key", json_util.getString(p_ant.value, "auth").?);
    try std.testing.expectEqualStrings("medium", json_util.getString(p_ant.value, "reasoning_effort").?);

    const cfg_ant_none = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{ .provider = "anthropic", .auth_mode = "none" });
    defer gpa.free(cfg_ant_none);
    var p_ant_none = try json_util.parse(gpa, cfg_ant_none);
    defer p_ant_none.deinit();
    try std.testing.expectEqualStrings("none", json_util.getString(p_ant_none.value, "auth").?);

    const cfg_wire = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{ .provider = "openai-chat" });
    defer gpa.free(cfg_wire);
    var p_wire = try json_util.parse(gpa, cfg_wire);
    defer p_wire.deinit();
    try std.testing.expectEqualStrings("openai-chat", json_util.getString(p_wire.value, "provider").?);
    try std.testing.expect(json_util.getString(p_wire.value, "auth") == null);

    try std.testing.expectError(error.UnknownProvider, buildSessionConfigJson(gpa, io, home, "/tmp", null, .{ .provider = "anthropci" }));
    try std.testing.expectError(error.UnknownProvider, buildSessionConfigJson(gpa, io, home, "/tmp", null, .{ .provider = "claude-subscription" }));
}

test "patchSessionConfigFile merges allowed safe fields and ignores unsafe fields" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const sdir = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-patch-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, sdir);
        gpa.free(sdir);
    }
    try store.ensureDir(io, sdir);
    const cfg_path = try std.fmt.allocPrint(gpa, "{s}/config.json", .{sdir});
    defer gpa.free(cfg_path);
    try store.writeFileAtomic(gpa, io, cfg_path, "{\"provider\":\"openai-responses\",\"model\":\"old\",\"workdir\":\"/safe\",\"auth\":\"none\"}\n", false);

    var patch_parsed = try json_util.parse(
        gpa,
        "{\"provider\":\"openai-responses\",\"model\":\"new-m\",\"effort\":\"low\",\"speed\":\"fast\",\"service_tier\":\"priority\",\"shell_mode\":\"persistent\",\"ws_mode\":\"true\",\"persist_mode\":\"fast\",\"parallel_tools\":6,\"workdir\":\"/evil\",\"auth\":\"chatgpt\"}",
    );
    defer patch_parsed.deinit();

    const updated = try patchSessionConfigFile(gpa, io, sdir, patch_parsed.value);
    defer gpa.free(updated);

    var u = try json_util.parse(gpa, updated);
    defer u.deinit();
    try std.testing.expectEqualStrings("new-m", json_util.getString(u.value, "model").?);
    try std.testing.expectEqualStrings("low", json_util.getString(u.value, "reasoning_effort").?);
    try std.testing.expectEqualStrings("fast", json_util.getString(u.value, "speed").?);
    try std.testing.expectEqualStrings("priority", json_util.getString(u.value, "service_tier").?);
    try std.testing.expectEqualStrings("persistent", json_util.getString(u.value, "shell_mode").?);
    try std.testing.expectEqualStrings("on", json_util.getString(u.value, "ws_mode").?);
    try std.testing.expectEqualStrings("fast", json_util.getString(u.value, "persist_mode").?);
    try std.testing.expectEqual(@as(i64, 6), json_util.getInt(u.value, "parallel_tools").?);
    try std.testing.expectEqualStrings("/safe", json_util.getString(u.value, "workdir").?);
    try std.testing.expectEqualStrings("none", json_util.getString(u.value, "auth").?);

    // Preset `openai` applies `auth: "api_key"` even if unsafe `auth: "chatgpt"` is also passed in patch.
    var patch_oa_auth = try json_util.parse(gpa, "{\"provider\":\"openai\",\"auth\":\"chatgpt\"}");
    defer patch_oa_auth.deinit();
    const updated_oa_auth = try patchSessionConfigFile(gpa, io, sdir, patch_oa_auth.value);
    defer gpa.free(updated_oa_auth);
    var u_oa_auth = try json_util.parse(gpa, updated_oa_auth);
    defer u_oa_auth.deinit();
    try std.testing.expectEqualStrings("api_key", json_util.getString(u_oa_auth.value, "auth").?);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", json_util.getString(u_oa_auth.value, "api_key_env").?);

    var ws_false = try json_util.parse(gpa, "{\"ws_mode\":\"false\"}");
    defer ws_false.deinit();
    const updated_false = try patchSessionConfigFile(gpa, io, sdir, ws_false.value);
    defer gpa.free(updated_false);
    var u_false = try json_util.parse(gpa, updated_false);
    defer u_false.deinit();
    try std.testing.expectEqualStrings("off", json_util.getString(u_false.value, "ws_mode").?);

    var patch_chatgpt = try json_util.parse(gpa, "{\"provider\":\"chatgpt\"}");
    defer patch_chatgpt.deinit();
    const updated_cg = try patchSessionConfigFile(gpa, io, sdir, patch_chatgpt.value);
    defer gpa.free(updated_cg);
    var u_cg = try json_util.parse(gpa, updated_cg);
    defer u_cg.deinit();
    try std.testing.expectEqualStrings("chatgpt", json_util.getString(u_cg.value, "auth").?);
    try std.testing.expect(json_util.getString(u_cg.value, "api_key_env") == null);

    var patch_openai = try json_util.parse(gpa, "{\"provider\":\"openai\"}");
    defer patch_openai.deinit();
    const updated_oa = try patchSessionConfigFile(gpa, io, sdir, patch_openai.value);
    defer gpa.free(updated_oa);
    var u_oa = try json_util.parse(gpa, updated_oa);
    defer u_oa.deinit();
    try std.testing.expectEqualStrings("api_key", json_util.getString(u_oa.value, "auth").?);
    try std.testing.expectEqualStrings("OPENAI_API_KEY", json_util.getString(u_oa.value, "api_key_env").?);

    var bad = try json_util.parse(gpa, "{\"persist_mode\":\"bogus\"}");
    defer bad.deinit();
    try std.testing.expectError(error.InvalidConfigValue, patchSessionConfigFile(gpa, io, sdir, bad.value));

    var bad_prov = try json_util.parse(gpa, "{\"provider\":\"bogus\"}");
    defer bad_prov.deinit();
    try std.testing.expectError(error.InvalidConfigValue, patchSessionConfigFile(gpa, io, sdir, bad_prov.value));

    var switch_prov = try json_util.parse(gpa, "{\"provider\":\"cerebras\"}");
    defer switch_prov.deinit();
    try std.testing.expectError(error.ProviderSwitchNotSupported, patchSessionConfigFile(gpa, io, sdir, switch_prov.value));
}

test "buildSessionConfigJson writes budget/compaction/raw-output overrides and defaults shell_mode to fast" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-budget-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    const cfg = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{
        .max_turns = 25,
        .max_cost_usd = 1.5,
        .bash_timeout_s = 60,
        .context_window = 131_072,
        .compaction_mode = .mask_only,
        .compaction_threshold = 48_000,
        .raw_output = true,
    });
    defer gpa.free(cfg);

    try std.testing.expectEqual(core.prompt.ShellMode.fast, store.parseShellModeFromConfigJson(gpa, cfg));

    var p = try json_util.parse(gpa, cfg);
    defer p.deinit();
    try std.testing.expectEqual(@as(i64, 25), json_util.getInt(p.value, "max_turns").?);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), json_util.getFloat(p.value, "max_cost_usd").?, 1e-9);
    try std.testing.expectEqual(@as(i64, 60), json_util.getInt(p.value, "bash_timeout_s").?);
    try std.testing.expectEqual(@as(i64, 131_072), json_util.getInt(p.value, "context_window").?);
    try std.testing.expectEqual(true, json_util.getBool(p.value, "raw_output").?);

    const comp = p.value.object.get("compaction").?;
    try std.testing.expectEqualStrings("mask_only", json_util.getString(comp, "mode").?);
    try std.testing.expectEqual(true, json_util.getBool(comp, "enabled").?);
    try std.testing.expectEqual(@as(i64, 48_000), json_util.getInt(comp, "threshold_tokens").?);

    const cfg_huge = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{
        .max_output_tokens = std.math.maxInt(u64),
        .max_turns = std.math.maxInt(u64),
        .context_window = std.math.maxInt(u64),
        .compaction_threshold = std.math.maxInt(u64),
    });
    defer gpa.free(cfg_huge);
    var p_huge = try json_util.parse(gpa, cfg_huge);
    defer p_huge.deinit();
    try std.testing.expectEqual(std.math.maxInt(i64), json_util.getInt(p_huge.value, "max_output_tokens").?);
    try std.testing.expectEqual(std.math.maxInt(i64), json_util.getInt(p_huge.value, "max_turns").?);
    try std.testing.expectEqual(std.math.maxInt(i64), json_util.getInt(p_huge.value, "context_window").?);
    const comp_huge = p_huge.value.object.get("compaction").?;
    try std.testing.expectEqual(std.math.maxInt(i64), json_util.getInt(comp_huge, "threshold_tokens").?);
}

test "cmdAttach stores PNG blob, queues attachment, prints confirmation, and handles errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const tmp_root = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-attach-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }
    const sess_dir = try std.fmt.allocPrint(gpa, "{s}/sess", .{tmp_root});
    defer gpa.free(sess_dir);
    try store.ensureDir(io, sess_dir);

    const png_bytes = [_]u8{
        0x89, 'P',  'N',  'G',  0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x00, 0x20, // width = 32
        0x00, 0x00, 0x00, 0x10, // height = 16
        0x08, 0x02, 0x00, 0x00,
        0x00,
    };
    const img_path = try std.fmt.allocPrint(gpa, "{s}/shot.png", .{tmp_root});
    defer gpa.free(img_path);
    const txt_path = try std.fmt.allocPrint(gpa, "{s}/note.txt", .{tmp_root});
    defer gpa.free(txt_path);
    try store.writeFileAtomicOpts(gpa, io, img_path, &png_bytes, false, false);
    try store.writeFileAtomicOpts(gpa, io, txt_path, "not an image\n", false, false);

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        var empty_env = std.process.Environ.Map.init(gpa);
        defer empty_env.deinit();
        const rc = try cmdAttachWithWriters(gpa, io, &empty_env, &.{img_path}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "HANDZ_SESSION") != null);
    }

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("HANDZ_SESSION", sess_dir);
        const rc = try cmdAttachWithWriters(gpa, io, &env, &.{img_path}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "attached ") != null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "image/png") != null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "32x16") != null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "visible on next turn") != null);

        var drained = try store.drainPendingAttachments(gpa, io, sess_dir);
        defer drained.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), drained.items.len);
        try std.testing.expectEqualStrings(img_path, drained.items[0].orig_path);
        try std.testing.expectEqualStrings("image/png", drained.items[0].media_type);
        try std.testing.expect(store.fileExists(io, drained.items[0].blob_path));
        drained.commitDrainFiles(gpa, io);
    }

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdAttachWithWriters(gpa, io, null, &.{ txt_path, "--session", sess_dir }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "unsupported image format") != null);
    }

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const missing = try std.fmt.allocPrint(gpa, "{s}/does-not-exist.png", .{tmp_root});
        defer gpa.free(missing);
        const rc = try cmdAttachWithWriters(gpa, io, null, &.{ missing, "--session", sess_dir }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "file not found") != null);
    }

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdAttachWithWriters(gpa, io, null, &.{ img_path, "--session" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expectEqualStrings("hz attach: --session requires a directory path\n", err_buf.written());
    }

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("HANDZ_SESSION", sess_dir);
        const rc = try cmdAttachWithWriters(gpa, io, &env, &.{ img_path, "--session=" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expectEqualStrings("hz attach: --session requires a non-empty directory path\n", err_buf.written());
    }

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdAttachWithWriters(gpa, io, null, &.{ "--session", sess_dir, "--", "-leading-dash.png" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "file not found: -leading-dash.png") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdAttachWithWriters(gpa, io, null, &.{ "--session", sess_dir, "--", "-h" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "file not found: -h") != null);
    }
}

test "HANDZ_DEPTH recursion guard enforces max depth, clamps HANDZ_MAX_DEPTH, and SignalGuard cancels RunControl" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const d0 = checkRecursionDepth(&env);
    try std.testing.expectEqual(@as(u32, 0), d0.depth);
    try std.testing.expectEqual(@as(u32, 3), d0.max_depth);
    try std.testing.expect(!d0.exceeded);

    try env.put("HANDZ_DEPTH", "2");
    try std.testing.expect(!checkRecursionDepth(&env).exceeded);

    try env.put("HANDZ_DEPTH", "3");
    const d3 = checkRecursionDepth(&env);
    try std.testing.expect(d3.exceeded);
    try std.testing.expectEqual(@as(u32, 3), d3.depth);
    try std.testing.expectEqual(@as(u32, 3), d3.max_depth);

    const rc = try cmdRunTask(gpa, io, &env, .{ .task = "nested task" });
    try std.testing.expectEqual(@as(u8, 2), rc);

    try env.put("HANDZ_MAX_DEPTH", "0");
    try std.testing.expectEqual(@as(u32, 1), checkRecursionDepth(&env).max_depth);
    try env.put("HANDZ_MAX_DEPTH", "99");
    const d_high = checkRecursionDepth(&env);
    try std.testing.expectEqual(@as(u32, 16), d_high.max_depth);
    try std.testing.expect(!d_high.exceeded);

    try env.put("HANDZ_DEPTH", "not-a-number");
    const d_bad = checkRecursionDepth(&env);
    try std.testing.expectEqual(std.math.maxInt(u32), d_bad.depth);
    try std.testing.expect(d_bad.exceeded);

    try env.put("HANDZ_DEPTH", "99999999999999999999");
    const d_ovf = checkRecursionDepth(&env);
    try std.testing.expectEqual(std.math.maxInt(u32), d_ovf.depth);
    try std.testing.expect(d_ovf.exceeded);

    try env.put("HANDZ_DEPTH", "-1");
    const d_neg = checkRecursionDepth(&env);
    try std.testing.expectEqual(std.math.maxInt(u32), d_neg.depth);
    try std.testing.expect(d_neg.exceeded);

    if (comptime signal_guard.is_posix_signals) {
        var ctrl = runner.RunControl.init(gpa, io);
        defer ctrl.deinit();
        var guard = signal_guard.SignalGuard.init(.{ .control = &ctrl });
        guard.install();
        defer guard.deinit();

        signal_guard.SignalGuard.handler(std.posix.SIG.INT);
        var waited: usize = 0;
        while (!ctrl.isCancelled() and waited < 1000) : (waited += 1) {
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        try std.testing.expect(ctrl.isCancelled());
        try std.testing.expectEqual(@as(u8, 2), guard.triggeredSignal());
        try std.testing.expectEqual(@as(u8, 130), signal_guard.signalExitCode(guard.triggeredSignal()));
        try std.testing.expectEqual(@as(u8, 143), signal_guard.signalExitCode(15));
    }
}

test "resolveResumeOverrides handles cross-provider presets, wire names, preserved sessions, and headers without leaks" {
    const gpa = std.testing.allocator;

    {
        const hdrs = [_]HeaderKV{
            .{ .name = " X-Trace ", .value = " abc123 " },
            .{ .name = "   ", .value = "ignored" },
            .{ .name = "X-Mode", .value = "resume" },
        };
        var r = try resolveResumeOverrides(gpa, .{
            .headers = &hdrs,
        }, .anthropic, "https://api.anthropic.com");
        defer r.deinit(gpa);

        try std.testing.expect(r.provider_override == null);
        try std.testing.expect(r.model_override == null);
        try std.testing.expect(r.api_base_override == null);
        try std.testing.expect(r.api_key_env_override == null);
        try std.testing.expect(r.auth_mode_override == null);
        const hslice = r.extraHeadersSlice().?;
        try std.testing.expectEqual(@as(usize, 2), hslice.len);
        try std.testing.expectEqualStrings("X-Trace", hslice[0].name);
        try std.testing.expectEqualStrings("abc123", hslice[0].value);
        try std.testing.expectEqualStrings("X-Mode", hslice[1].name);
        try std.testing.expectEqualStrings("resume", hslice[1].value);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "cerebras",
        }, .openai_responses, "https://api.openai.com/v1");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_chat), r.provider_override);
        try std.testing.expectEqualStrings("qwen-3.8-27b", r.model_override.?);
        try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", r.api_base_override.?);
        try std.testing.expectEqualStrings("CEREBRAS_API_KEY", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .api_key), r.auth_mode_override);
        try std.testing.expect(r.extraHeadersSlice() == null);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "cerebras",
        }, .openai_chat, "https://openrouter.ai/api/v1");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_chat), r.provider_override);
        try std.testing.expectEqualStrings("qwen-3.8-27b", r.model_override.?);
        try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", r.api_base_override.?);
        try std.testing.expectEqualStrings("CEREBRAS_API_KEY", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .api_key), r.auth_mode_override);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "anthropic",
        }, .anthropic, "https://api.anthropic.com");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .anthropic), r.provider_override);
        try std.testing.expect(r.model_override == null);
        try std.testing.expectEqualStrings("https://api.anthropic.com", r.api_base_override.?);
        try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .api_key), r.auth_mode_override);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "openai",
        }, .anthropic, "https://api.anthropic.com");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), r.provider_override);
        try std.testing.expectEqualStrings("gpt-6.2-sol", r.model_override.?);
        try std.testing.expectEqualStrings("https://api.openai.com/v1", r.api_base_override.?);
        try std.testing.expectEqualStrings("OPENAI_API_KEY", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .api_key), r.auth_mode_override);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "chatgpt",
        }, .openai_responses, "https://api.openai.com/v1");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), r.provider_override);
        try std.testing.expect(r.model_override == null);
        try std.testing.expectEqualStrings("https://api.openai.com/v1", r.api_base_override.?);
        try std.testing.expectEqualStrings("", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .chatgpt), r.auth_mode_override);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "codex",
        }, .openai_responses, "https://api.openai.com/v1");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), r.provider_override);
        try std.testing.expectEqualStrings("gpt-6.2-sol", r.model_override.?);
        try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", r.api_base_override.?);
        try std.testing.expectEqualStrings("", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .codex), r.auth_mode_override);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "claude",
        }, .anthropic, "https://api.anthropic.com");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .anthropic), r.provider_override);
        try std.testing.expect(r.model_override == null);
        try std.testing.expectEqualStrings("https://api.anthropic.com", r.api_base_override.?);
        try std.testing.expectEqualStrings("", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .claude), r.auth_mode_override);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "grok",
        }, .openai_responses, "https://api.x.ai/v1");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), r.provider_override);
        try std.testing.expect(r.model_override == null);
        try std.testing.expectEqualStrings("https://api.x.ai/v1", r.api_base_override.?);
        try std.testing.expectEqualStrings("", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .grok), r.auth_mode_override);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "xai",
        }, .openai_responses, "https://api.x.ai/v1");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), r.provider_override);
        try std.testing.expect(r.model_override == null);
        try std.testing.expectEqualStrings("https://api.x.ai/v1", r.api_base_override.?);
        try std.testing.expectEqualStrings("XAI_API_KEY", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .api_key), r.auth_mode_override);
    }

    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "gemini",
            .model = "gemini-2.5-flash",
            .api_base = "http://127.0.0.1:8080/v1",
            .api_key_env = "CUSTOM_GEM_KEY",
            .auth_mode = "none",
        }, .openai_responses, "https://api.openai.com/v1");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_chat), r.provider_override);
        try std.testing.expectEqualStrings("gemini-2.5-flash", r.model_override.?);
        try std.testing.expectEqualStrings("http://127.0.0.1:8080/v1", r.api_base_override.?);
        try std.testing.expectEqualStrings("CUSTOM_GEM_KEY", r.api_key_env_override.?);
        try std.testing.expectEqual(@as(?harness.AuthMode, .none), r.auth_mode_override);
    }
    {
        var r = try resolveResumeOverrides(gpa, .{
            .provider = "openai-chat",
            .api_base = "http://127.0.0.1:8004/v1",
            .auth_mode = "none",
        }, .anthropic, "https://api.anthropic.com");
        defer r.deinit(gpa);

        try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_chat), r.provider_override);
        try std.testing.expect(r.model_override == null);
        try std.testing.expectEqualStrings("http://127.0.0.1:8004/v1", r.api_base_override.?);
        try std.testing.expect(r.api_key_env_override == null);
        try std.testing.expectEqual(@as(?harness.AuthMode, .none), r.auth_mode_override);
    }

    try std.testing.expectError(
        error.UnknownProvider,
        resolveResumeOverrides(gpa, .{ .provider = "not-a-provider" }, .openai_responses, null),
    );
    try std.testing.expectError(
        error.UnknownProvider,
        resolveResumeOverrides(gpa, .{ .provider = "claude-subscription" }, .anthropic, null),
    );
}

test "printUsage documents -p/--prompt, hz help, explicit login/logout, effort=off, and drops rpc/run/redundant flags" {
    const gpa = std.testing.allocator;
    var buf: Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try printUsage(&buf.writer);
    const help = buf.written();

    try std.testing.expect(std.mem.indexOf(u8, help, "-p, --prompt TASK") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "hz help [SUBCOMMAND]") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "hz login <service>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "Sign in with OAuth (chatgpt, grok, codex, claude) or save an API key") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "openai | chatgpt | codex | claude | xai | grok | openrouter | gemini | cerebras") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "auto | chatgpt | grok | codex | claude | api_key | none") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "claude-subscription") == null);
    try std.testing.expect(std.mem.indexOf(u8, help, "hz logout <service|--all>") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "low|medium|high|xhigh|max|off") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "--resume [ID]") != null);
    try std.testing.expect(std.mem.indexOf(u8, help, "cross-provider with --provider") == null);
    try std.testing.expect(std.mem.indexOf(u8, help, "hz run") == null);
    try std.testing.expect(std.mem.indexOf(u8, help, "hz rpc") == null);
    try std.testing.expect(std.mem.indexOf(u8, help, "--print") == null);
    try std.testing.expect(std.mem.indexOf(u8, help, "--no-ws") == null);
    try std.testing.expect(std.mem.indexOf(u8, help, "--steerable") == null);
    try std.testing.expect(std.mem.indexOf(u8, help, "--fork-session") == null);
    try std.testing.expect(std.mem.indexOf(u8, help, "--max-output-tokens") == null);
    if (comptime build_options.enable_mcp_client) {
        try std.testing.expect(std.mem.indexOf(u8, help, "hz mcp [list|add|remove|tools|call|socket|batch]") != null);
    }
}

test "writeBuildProfile accurately formats oauth= across all compile-time OAuth flags" {
    try std.testing.expectEqualStrings("all", oauthProfileLabel(true, true, true, true));
    try std.testing.expectEqualStrings("none", oauthProfileLabel(false, false, false, false));
    try std.testing.expectEqualStrings("chatgpt", oauthProfileLabel(true, false, false, false));
    try std.testing.expectEqualStrings("grok", oauthProfileLabel(false, true, false, false));
    try std.testing.expectEqualStrings("codex", oauthProfileLabel(false, false, true, false));
    try std.testing.expectEqualStrings("claude", oauthProfileLabel(false, false, false, true));
    try std.testing.expectEqualStrings("chatgpt,grok", oauthProfileLabel(true, true, false, false));
    try std.testing.expectEqualStrings("chatgpt,codex", oauthProfileLabel(true, false, true, false));
    try std.testing.expectEqualStrings("chatgpt,claude", oauthProfileLabel(true, false, false, true));
    try std.testing.expectEqualStrings("grok,codex", oauthProfileLabel(false, true, true, false));
    try std.testing.expectEqualStrings("grok,claude", oauthProfileLabel(false, true, false, true));
    try std.testing.expectEqualStrings("codex,claude", oauthProfileLabel(false, false, true, true));
    try std.testing.expectEqualStrings("chatgpt,grok,codex", oauthProfileLabel(true, true, true, false));
    try std.testing.expectEqualStrings("chatgpt,grok,claude", oauthProfileLabel(true, true, false, true));
    try std.testing.expectEqualStrings("chatgpt,codex,claude", oauthProfileLabel(true, false, true, true));
    try std.testing.expectEqualStrings("grok,codex,claude", oauthProfileLabel(false, true, true, true));

    const gpa = std.testing.allocator;
    var buf: Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try writeBuildProfile(&buf.writer);
    const expected_label = comptime oauthProfileLabel(
        build_options.enable_chatgpt_oauth,
        build_options.enable_grok_oauth,
        build_options.enable_codex_oauth,
        build_options.enable_claude_oauth,
    );
    const needle = try std.fmt.allocPrint(gpa, " oauth={s}\n", .{expected_label});
    defer gpa.free(needle);
    try std.testing.expect(std.mem.startsWith(u8, buf.written(), "Build: providers="));
    try std.testing.expect(std.mem.endsWith(u8, buf.written(), needle));
}

test "JsonEventSink emits zero-DOM NDJSON events and truthful CLI errors for ProviderSwitch, logout, rm, fork" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Direct zero-DOM JsonEventSink wire format check.
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var jsink = JsonEventSink{ .allocator = gpa, .io = io, .out_w = &out_buf.writer };

    const evs = [_]harness.HarnessEvent{
        .{ .kind = .stream_text_delta, .turn = 1, .text = @constCast("hi\n\"world\"") },
        .{ .kind = .stream_reasoning_delta, .turn = 1, .text = @constCast("thinking") },
        .{ .kind = .model_call, .turn = 2 },
        .{ .kind = .tool_start, .turn = 2, .tool_name = @constCast("bash"), .tool_args_json = @constCast("{\"command\":\"ls\"}") },
        .{ .kind = .tool_start, .turn = 2, .tool_name = @constCast("bash"), .tool_args_json = @constCast("not-json") },
        .{ .kind = .tool_end, .turn = 2, .tool_name = @constCast("bash"), .text = @constCast("ok") },
        .{ .kind = .retry, .turn = 2, .text = @constCast("429"), .attempt = 1, .wait_ms = 500, .layer = .request },
        .{ .kind = .compaction, .turn = 2, .tokens_before = 1000, .tokens_after_est = 300 },
    };
    for (&evs) |*e| JsonEventSink.onEvent(@ptrCast(&jsink), e);

    const outcome = runner.RunOutcome{
        .status = .done,
        .summary = @constCast("finished"),
        .meta = .{ .turn = 2, .model_calls = 2, .tool_calls = 1, .input_tokens = 120, .cached_tokens = 20, .output_tokens = 15, .cost = .{ .known = 0.0025 } },
        .model = @constCast("gpt-6-astra"),
        .session_dir = @constCast("/tmp/s1"),
    };
    emitOutcomeJson(&jsink, &outcome);

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out_buf.written(), "\n"), '\n');
    try std.testing.expectEqualStrings("{\"type\":\"text\",\"delta\":\"hi\\n\\\"world\\\"\"}", lines.next().?);
    try std.testing.expectEqualStrings("{\"type\":\"reasoning\",\"delta\":\"thinking\"}", lines.next().?);
    try std.testing.expectEqualStrings("{\"type\":\"model_call\",\"turn\":2}", lines.next().?);
    try std.testing.expectEqualStrings("{\"type\":\"tool_start\",\"name\":\"bash\",\"args\":{\"command\":\"ls\"}}", lines.next().?);
    try std.testing.expectEqualStrings("{\"type\":\"tool_start\",\"name\":\"bash\",\"args\":\"not-json\"}", lines.next().?);
    try std.testing.expectEqualStrings("{\"type\":\"tool_end\",\"name\":\"bash\",\"result\":\"ok\"}", lines.next().?);
    try std.testing.expectEqualStrings("{\"type\":\"retry\",\"reason\":\"429\",\"attempt\":1,\"wait_s\":0.5,\"layer\":\"request\"}", lines.next().?);
    try std.testing.expectEqualStrings("{\"type\":\"compaction\",\"tokens_before\":1000,\"estimated_tokens_after\":300}", lines.next().?);
    const res_line = lines.next().?;
    try std.testing.expect(lines.next() == null);
    var parsed_res = try json_util.parse(gpa, res_line);
    defer parsed_res.deinit();
    try std.testing.expectEqualStrings("result", json_util.getString(parsed_res.value, "type").?);
    try std.testing.expectEqual(@as(i64, 120), json_util.getInt(parsed_res.value.object.get("usage").?, "input_tokens").?);
    try std.testing.expectEqual(@as(i64, 20), json_util.getInt(parsed_res.value.object.get("usage").?, "cached_tokens").?);

    // 2. ProviderSwitchNotSupported message.
    try std.testing.expect(std.mem.indexOf(u8, describeRunnerError(error.ProviderSwitchNotSupported), "cannot switch provider") != null);

    // 3. Truthful errors on corrupt auth.json (logout), active session (sessions rm), and busy fork (--fork).
    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-truthful-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    const auth_path = try std.fmt.allocPrint(gpa, "{s}/auth.json", .{home});
    defer gpa.free(auth_path);
    try store.writeFileAtomic(gpa, io, auth_path, "{corrupt json", true);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HANDZ_HOME", home);

    {
        var lo_out: Io.Writer.Allocating = .init(gpa);
        defer lo_out.deinit();
        var lo_err: Io.Writer.Allocating = .init(gpa);
        defer lo_err.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, &env, &.{"chatgpt"}, &lo_out.writer, &lo_err.writer);
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expectEqual(@as(usize, 0), lo_out.written().len);
        try std.testing.expect(std.mem.indexOf(u8, lo_err.written(), "failed to sign out") != null);
    }

    const sdir = try store.createSessionDir(gpa, io, home, home, false, "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\"}\n");
    defer gpa.free(sdir);
    const sid = std.fs.path.basename(sdir);

    var lk = try store.SessionLock.acquire(gpa, io, sdir);
    defer lk.release();

    {
        var rm_out: Io.Writer.Allocating = .init(gpa);
        defer rm_out.deinit();
        var rm_err: Io.Writer.Allocating = .init(gpa);
        defer rm_err.deinit();
        const rc = try cmdSessionsWithWriters(gpa, io, &env, &.{ "rm", sid }, &rm_out.writer, &rm_err.writer);
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expectEqual(@as(usize, 0), rm_out.written().len);
        try std.testing.expect(std.mem.indexOf(u8, rm_err.written(), "currently active") != null);
        const cfg_path = try std.fmt.allocPrint(gpa, "{s}/config.json", .{sdir});
        defer gpa.free(cfg_path);
        try std.testing.expect(store.fileExists(io, cfg_path));
    }

    const fork_res = try resolveResumedSessionDir(gpa, io, home, home, .{ .resume_id = sid, .fork = true });
    switch (fork_res) {
        .error_exit => |code| try std.testing.expectEqual(@as(u8, 1), code),
        else => return error.TestUnexpectedResult,
    }
}

test "cmdLogout, cmdSessions, and cmdTrace fail closed with exit 2 on bad flags and missing/invalid values" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, null, &.{"--bogus"}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--bogus") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, null, &.{"--key-env"}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--key-env") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, null, &.{ "openai", "extra" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "unexpected argument") != null);
    }

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdSessionsWithWriters(gpa, io, null, &.{"--bogus"}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--bogus") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdSessionsWithWriters(gpa, io, null, &.{"--limit"}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--limit") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdSessionsWithWriters(gpa, io, null, &.{ "--limit", "abc" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "invalid --limit") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdSessionsWithWriters(gpa, io, null, &.{ "--limit", "0" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "invalid --limit") != null);
    }

    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdTraceWithWriters(gpa, io, null, &.{"--bogus"}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--bogus") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdTraceWithWriters(gpa, io, null, &.{"--request"}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--request") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdTraceWithWriters(gpa, io, null, &.{ "--request", "not-a-num" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "invalid --request") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdTraceWithWriters(gpa, io, null, &.{ "--request", "0" }, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "invalid --request") != null);
    }
}

test "readSecretLineFromFile handles non-TTY input cleanly without termios errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const tmp_path = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-secret-{s}.txt", .{&hex});
    defer {
        store.deleteFileAuto(io, tmp_path);
        gpa.free(tmp_path);
    }
    try store.writeFileAtomicOpts(gpa, io, tmp_path, "sk-test-secret-123\r\nsecond-line", false, false);

    const f = try store.openFileAuto(io, tmp_path, .{ .mode = .read_only });
    defer f.close(io);
    try std.testing.expect(!(f.isTty(io) catch true));

    const first = try readSecretLineFromFile(gpa, io, f);
    defer gpa.free(first);
    try std.testing.expectEqualStrings("sk-test-secret-123", first);

    const second = try readSecretLineFromFile(gpa, io, f);
    defer gpa.free(second);
    try std.testing.expectEqualStrings("second-line", second);
}

test "CliOverrides.applyJson merges host JSON overrides while preserving unset defaults" {
    const gpa = std.testing.allocator;
    var parsed = try json_util.parse(gpa,
        \\{
        \\  "model": "claude-sonnet-5-5",
        \\  "reasoning_effort": "high",
        \\  "speed": "fast",
        \\  "provider": "anthropic",
        \\  "shell_mode": "persistent",
        \\  "persist": "ephemeral",
        \\  "parallel_tools": 99,
        \\  "max_turns": 12,
        \\  "max_cost": 1.25,
        \\  "compaction": "mask_only",
        \\  "compaction_threshold": 50000,
        \\  "raw_output": true,
        \\  "stream": false,
        \\  "api_base": ""
        \\}
    );
    defer parsed.deinit();

    var ovr: CliOverrides = .{
        .api_base = "https://keep.example/v1",
        .steerable = true,
    };
    ovr.applyJson(parsed.value);

    try std.testing.expectEqualStrings("claude-sonnet-5-5", ovr.model.?);
    try std.testing.expectEqualStrings("high", ovr.effort.?);
    try std.testing.expectEqualStrings("fast", ovr.speed.?);
    try std.testing.expectEqualStrings("anthropic", ovr.provider.?);
    try std.testing.expectEqualStrings("persistent", ovr.shell_mode.?);
    try std.testing.expectEqualStrings("ephemeral", ovr.persist_mode.?);
    try std.testing.expectEqual(@as(?u8, 8), ovr.parallel_tools);
    try std.testing.expectEqual(@as(?u64, 12), ovr.max_turns);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), ovr.max_cost_usd.?, 1e-9);
    try std.testing.expectEqual(@as(?core.compaction.CompactionMode, .mask_only), ovr.compaction_mode);
    try std.testing.expectEqual(@as(?u64, 50000), ovr.compaction_threshold);
    try std.testing.expect(ovr.raw_output.?);
    try std.testing.expectEqual(@as(?bool, false), ovr.stream);
    try std.testing.expectEqualStrings("https://keep.example/v1", ovr.api_base.?);
    try std.testing.expect(ovr.steerable);
}

test "grok/xai provider resolution and zero-config single-credential auto-detect" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(isKnownProviderName("grok"));
    try std.testing.expect(isKnownProviderName("xai"));
    try std.testing.expect(isKnownProviderName("chatgpt"));
    try std.testing.expect(isKnownProviderName("codex"));
    try std.testing.expect(isKnownProviderName("claude"));
    try std.testing.expect(!isKnownProviderName("claude-subscription"));
    try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), resolveProviderKind("grok"));
    try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), resolveProviderKind("xai"));
    try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), resolveProviderKind("chatgpt"));
    try std.testing.expectEqual(@as(?pmod.ProviderKind, .openai_responses), resolveProviderKind("codex"));

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-autodetect-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    const def_prov = pmod.defaultEnabledProvider().toString();

    // 0 credentials -> deterministic default provider.
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        const cfg = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{});
        defer gpa.free(cfg);
        var p = try json_util.parse(gpa, cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings(def_prov, json_util.getString(p.value, "provider").?);
    }

    // 1 credential: ANTHROPIC_API_KEY only -> anthropic (+ preserves explicit --api-base, skips under --auth none).
    if (comptime build_options.enable_anthropic) {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("ANTHROPIC_API_KEY", "sk-ant-only");

        const cfg = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{});
        defer gpa.free(cfg);
        var p = try json_util.parse(gpa, cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings("anthropic", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://api.anthropic.com", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", json_util.getString(p.value, "api_key_env").?);
        try std.testing.expectEqualStrings("claude-opus-5-6", json_util.getString(p.value, "model").?);
        try std.testing.expectEqualStrings("medium", json_util.getString(p.value, "reasoning_effort").?);

        // Explicit --api-base is preserved while still auto-detecting single credential.
        const cfg_base = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .api_base = "http://127.0.0.1:9999" });
        defer gpa.free(cfg_base);
        var pb = try json_util.parse(gpa, cfg_base);
        defer pb.deinit();
        try std.testing.expectEqualStrings("anthropic", json_util.getString(pb.value, "provider").?);
        try std.testing.expectEqualStrings("http://127.0.0.1:9999", json_util.getString(pb.value, "api_base").?);
        try std.testing.expectEqualStrings("claude-opus-5-6", json_util.getString(pb.value, "model").?);

        // Explicit --auth none disables credential-based auto-detect.
        const cfg_none = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{
            .api_base = "http://127.0.0.1:8004/v1",
            .auth_mode = "none",
        });
        defer gpa.free(cfg_none);
        var pn = try json_util.parse(gpa, cfg_none);
        defer pn.deinit();
        try std.testing.expectEqualStrings(def_prov, json_util.getString(pn.value, "provider").?);
    }

    // 1 credential: XAI_API_KEY only -> xai / grok-4.7-build-fast / auth=api_key.
    if (comptime build_options.enable_responses) {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("XAI_API_KEY", "xai-only");

        const cfg = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{});
        defer gpa.free(cfg);
        var p = try json_util.parse(gpa, cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings("openai-responses", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://api.x.ai/v1", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("XAI_API_KEY", json_util.getString(p.value, "api_key_env").?);
        try std.testing.expectEqualStrings("grok-4.7-build-fast", json_util.getString(p.value, "model").?);
        try std.testing.expectEqualStrings("api_key", json_util.getString(p.value, "auth").?);
    }

    // 1 credential: CEREBRAS_API_KEY only -> cerebras / qwen-3.8-27b.
    if (comptime build_options.enable_chat) {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("CEREBRAS_API_KEY", "csk-only");

        const cfg = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{});
        defer gpa.free(cfg);
        var p = try json_util.parse(gpa, cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings("openai-chat", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("CEREBRAS_API_KEY", json_util.getString(p.value, "api_key_env").?);
        try std.testing.expectEqualStrings("qwen-3.8-27b", json_util.getString(p.value, "model").?);
    }

    // 2+ credentials (ANTHROPIC_API_KEY + CEREBRAS_API_KEY) -> deterministic default provider.
    if (comptime build_options.enable_anthropic and build_options.enable_chat) {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("ANTHROPIC_API_KEY", "sk-ant-1");
        try env.put("CEREBRAS_API_KEY", "csk-2");

        const cfg = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{});
        defer gpa.free(cfg);
        var p = try json_util.parse(gpa, cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings(def_prov, json_util.getString(p.value, "provider").?);
    }

    // Explicit --provider always wins over single-credential auto-detect.
    if (comptime build_options.enable_anthropic and build_options.enable_chat) {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("ANTHROPIC_API_KEY", "sk-ant-only");

        const cfg = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .provider = "cerebras" });
        defer gpa.free(cfg);
        var p = try json_util.parse(gpa, cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings("openai-chat", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", json_util.getString(p.value, "api_base").?);
    }

    // Saved config.json provider always wins over single-credential auto-detect.
    if (comptime build_options.enable_anthropic and build_options.enable_chat) {
        try store.saveSetting(gpa, io, home, "provider", .{ .string = "cerebras" });
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("ANTHROPIC_API_KEY", "sk-ant-only");

        const cfg = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{});
        defer gpa.free(cfg);
        var p = try json_util.parse(gpa, cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings("openai-chat", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", json_util.getString(p.value, "api_base").?);
    }
}

test "cmdLogin first-login auto-default, subsequent login preservation, cmdStatus, and cmdLogout grok/xai/--all" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-login-flow-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HANDZ_HOME", home);

    // 1. First login (`hz login xai`) saves XAI_API_KEY and auto-defaults config.json with auth=api_key.
    {
        const key_path = try std.fmt.allocPrint(gpa, "{s}/k1.txt", .{home});
        defer gpa.free(key_path);
        try store.writeFileAtomicOpts(gpa, io, key_path, "xai-first-key\n", false, false);
        const kf = try store.openFileAuto(io, key_path, .{ .mode = .read_only });
        defer kf.close(io);

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLoginWithIo(gpa, io, &env, &.{"xai"}, kf, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "XAI_API_KEY") != null);

        const raw_cfg = (try store.loadSettingsRaw(gpa, io, home)).?;
        defer gpa.free(raw_cfg);
        var p = try json_util.parse(gpa, raw_cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings("openai-responses", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://api.x.ai/v1", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("XAI_API_KEY", json_util.getString(p.value, "api_key_env").?);
        try std.testing.expectEqualStrings("grok-4.7-build-fast", json_util.getString(p.value, "model").?);
        try std.testing.expectEqualStrings("api_key", json_util.getString(p.value, "auth").?);
        try std.testing.expectEqualStrings("high", json_util.getString(p.value, "reasoning_effort").?);
    }

    // Removed `--api-key` login flag and `claude-subscription` service fail closed with exit 2.
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 2), try cmdLoginWithIo(gpa, io, &env, &.{ "grok", "--api-key" }, null, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--api-key") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 2), try cmdLoginWithIo(gpa, io, &env, &.{"claude-subscription"}, null, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "Unknown service 'claude-subscription'") != null);
    }

    // 2. Subsequent login without `--default` saves ANTHROPIC_API_KEY without overwriting global provider.
    {
        const key_path = try std.fmt.allocPrint(gpa, "{s}/k2.txt", .{home});
        defer gpa.free(key_path);
        try store.writeFileAtomicOpts(gpa, io, key_path, "sk-ant-second\n", false, false);
        const kf = try store.openFileAuto(io, key_path, .{ .mode = .read_only });
        defer kf.close(io);

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLoginWithIo(gpa, io, &env, &.{"anthropic"}, kf, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);

        const raw_cfg = (try store.loadSettingsRaw(gpa, io, home)).?;
        defer gpa.free(raw_cfg);
        var p = try json_util.parse(gpa, raw_cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings("openai-responses", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("grok-4.7-build-fast", json_util.getString(p.value, "model").?);
    }

    // 3. Subsequent login WITH `--default` updates global config.json.
    {
        const key_path = try std.fmt.allocPrint(gpa, "{s}/k3.txt", .{home});
        defer gpa.free(key_path);
        try store.writeFileAtomicOpts(gpa, io, key_path, "sk-ant-third\n", false, false);
        const kf = try store.openFileAuto(io, key_path, .{ .mode = .read_only });
        defer kf.close(io);

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLoginWithIo(gpa, io, &env, &.{ "anthropic", "--default" }, kf, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);

        const raw_cfg = (try store.loadSettingsRaw(gpa, io, home)).?;
        defer gpa.free(raw_cfg);
        var p = try json_util.parse(gpa, raw_cfg);
        defer p.deinit();
        try std.testing.expectEqualStrings("anthropic", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("claude-opus-5-6", json_util.getString(p.value, "model").?);
        try std.testing.expectEqualStrings("medium", json_util.getString(p.value, "reasoning_effort").?);
    }

    // 4. `hz status` displays grouped Default/OAuth/API Keys/Paths/Build sections, and `hz logout --all` clears everything.
    {
        var st_out: Io.Writer.Allocating = .init(gpa);
        defer st_out.deinit();
        var st_err: Io.Writer.Allocating = .init(gpa);
        defer st_err.deinit();
        const rc = try cmdStatusWithWriters(gpa, io, &env, &.{}, &st_out.writer, &st_err.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expectEqual(@as(usize, 0), st_err.written().len);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "Default:  anthropic · claude-opus-5-6 · medium · https://api.anthropic.com (config.json)") != null);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "API Keys:\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "  XAI_API_KEY         saved\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "  ANTHROPIC_API_KEY   saved\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "Paths:    home=") != null);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "Build:    providers=") != null);
        const expected_oauth = "oauth=" ++ comptime oauthProfileLabel(
            build_options.enable_chatgpt_oauth,
            build_options.enable_grok_oauth,
            build_options.enable_codex_oauth,
            build_options.enable_claude_oauth,
        );
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), expected_oauth) != null);
    }

    // Seed a Grok OAuth entry in auth.json, verify `cmdStatus` shows it, then `hz logout grok` removes it,
    // and `hz logout --all` removes remaining saved API keys (including XAI_API_KEY).
    const astore = auth.AuthStore.init(gpa, io, home, &env);
    {
        const apath = try astore.authPath(gpa);
        defer gpa.free(apath);
        const future_exp = @as(f64, @floatFromInt(store.nowMs(io))) / 1000.0 + 3600.0;
        const seeded = try std.fmt.allocPrint(gpa,
            \\{{
            \\  "active": null,
            \\  "accounts": {{}},
            \\  "api_keys": {{
            \\    "XAI_API_KEY": "xai-first-key",
            \\    "ANTHROPIC_API_KEY": "sk-ant-third"
            \\  }},
            \\  "grok": {{
            \\    "issuer": "https://auth.x.ai",
            \\    "email": "dev@x.ai",
            \\    "access_token": "grok-at-1",
            \\    "refresh_token": "grok-rt-1",
            \\    "expires_at": {d:.1}
            \\  }}
            \\}}
            \\
        , .{future_exp});
        defer gpa.free(seeded);
        try store.writeFileAtomic(gpa, io, apath, seeded, true);
    }

    if (comptime build_options.enable_grok_oauth) {
        var st_out: Io.Writer.Allocating = .init(gpa);
        defer st_out.deinit();
        var st_err: Io.Writer.Allocating = .init(gpa);
        defer st_err.deinit();
        const rc = try cmdStatusWithWriters(gpa, io, &env, &.{}, &st_out.writer, &st_err.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "OAuth:\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "  grok      signed in as dev@x.ai (active)\n") != null);
    }

    {
        var lo_out: Io.Writer.Allocating = .init(gpa);
        defer lo_out.deinit();
        var lo_err: Io.Writer.Allocating = .init(gpa);
        defer lo_err.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, &env, &.{"grok"}, &lo_out.writer, &lo_err.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expect(std.mem.indexOf(u8, lo_out.written(), "Signed out of Grok.") != null);
        try std.testing.expect(!astore.hasGrokLogin());
        const xai_still = try astore.getSavedApiKey("XAI_API_KEY");
        defer if (xai_still) |k| gpa.free(k);
        try std.testing.expect(xai_still != null);
    }

    {
        var lo_out: Io.Writer.Allocating = .init(gpa);
        defer lo_out.deinit();
        var lo_err: Io.Writer.Allocating = .init(gpa);
        defer lo_err.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, &env, &.{"xai"}, &lo_out.writer, &lo_err.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expect(std.mem.indexOf(u8, lo_out.written(), "Removed saved XAI_API_KEY API key.") != null);
        try std.testing.expect((try astore.getSavedApiKey("XAI_API_KEY")) == null);
        const ant_still = try astore.getSavedApiKey("ANTHROPIC_API_KEY");
        defer if (ant_still) |k| gpa.free(k);
        try std.testing.expect(ant_still != null);
    }

    // Re-seed XAI_API_KEY + Grok OAuth to verify `--all` clears both OAuth and all saved API keys.
    _ = try astore.setApiKey("XAI_API_KEY", "xai-again");

    {
        var lo_out: Io.Writer.Allocating = .init(gpa);
        defer lo_out.deinit();
        var lo_err: Io.Writer.Allocating = .init(gpa);
        defer lo_err.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, &env, &.{"--all"}, &lo_out.writer, &lo_err.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expect((try astore.getSavedApiKey("XAI_API_KEY")) == null);
        try std.testing.expect((try astore.getSavedApiKey("ANTHROPIC_API_KEY")) == null);
        try std.testing.expect(!astore.hasGrokLogin());
    }

    if (comptime !build_options.enable_grok_oauth) {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLoginWithIo(gpa, io, &env, &.{"grok"}, null, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 1), rc);
        if (comptime !build_options.enable_net) {
            try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "-Dno-net=true") != null);
        } else if (comptime !build_options.enable_responses) {
            try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "-Dproviders=responses") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "-Doauth=grok") != null);
        }
    }

    {
        var st_out: Io.Writer.Allocating = .init(gpa);
        defer st_out.deinit();
        var st_err: Io.Writer.Allocating = .init(gpa);
        defer st_err.deinit();
        const rc = try cmdStatusWithWriters(gpa, io, &env, &.{}, &st_out.writer, &st_err.writer);
        try std.testing.expectEqual(@as(u8, 1), rc);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "API Keys:\n  (none)\n") != null);
    }

    // `--all` combined with a service fails closed with exit 2; `hz logout claude` reports not signed in; `hz logout codex` reports not signed in.
    {
        var lo_out: Io.Writer.Allocating = .init(gpa);
        defer lo_out.deinit();
        var lo_err: Io.Writer.Allocating = .init(gpa);
        defer lo_err.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, &env, &.{ "--all", "grok" }, &lo_out.writer, &lo_err.writer);
        try std.testing.expectEqual(@as(u8, 2), rc);
    }
    {
        var lo_out: Io.Writer.Allocating = .init(gpa);
        defer lo_out.deinit();
        var lo_err: Io.Writer.Allocating = .init(gpa);
        defer lo_err.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, &env, &.{"claude"}, &lo_out.writer, &lo_err.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expectEqualStrings("Not signed in with Claude.\n", lo_out.written());
    }
    {
        var lo_out: Io.Writer.Allocating = .init(gpa);
        defer lo_out.deinit();
        var lo_err: Io.Writer.Allocating = .init(gpa);
        defer lo_err.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, &env, &.{"codex"}, &lo_out.writer, &lo_err.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expectEqualStrings("Not signed in with Codex.\n", lo_out.written());
    }

    // OAuthDisabled message mentions `-Doauth=codex` and `-Doauth=claude`.
    try std.testing.expect(std.mem.indexOf(u8, describeRunnerError(error.OAuthDisabled), "-Doauth=codex") != null);
    try std.testing.expect(std.mem.indexOf(u8, describeRunnerError(error.OAuthDisabled), "-Doauth=claude") != null);
}

test "bare hz login/logout print help, removed login flags fail closed, hz status --help/auto-detect, and ScrollbackSink non-TTY quiet mode" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-ux-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HANDZ_HOME", home);

    // 1. Bare `hz login` prints help and exits 0 without touching auth.json.
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLoginWithIo(gpa, io, &env, &.{}, null, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expectEqual(@as(usize, 0), err_buf.written().len);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "Usage: hz login <SERVICE>") != null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "--no-browser") == null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "--port") == null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "--api-key") == null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "claude-subscription") == null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "claude") != null);
    }

    // 2. Removed `--no-browser` and `--port` flags fail closed with exit 2.
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 2), try cmdLoginWithIo(gpa, io, &env, &.{ "chatgpt", "--no-browser" }, null, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--no-browser") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 2), try cmdLoginWithIo(gpa, io, &env, &.{ "chatgpt", "--port", "1455" }, null, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--port") != null);
    }

    // 3. Bare `hz logout` prints help and exits 0 without touching auth.json.
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const rc = try cmdLogoutWithWriters(gpa, io, &env, &.{}, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqual(@as(u8, 0), rc);
        try std.testing.expectEqual(@as(usize, 0), err_buf.written().len);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "Usage: hz logout <SERVICE | --all>") != null);
    }

    // 4. `hz status --help` returns 0; unknown options/args return 2; empty home shows Default: none configured.
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 0), try cmdStatusWithWriters(gpa, io, &env, &.{"--help"}, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "Usage: hz status") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 2), try cmdStatusWithWriters(gpa, io, &env, &.{"--bogus"}, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "--bogus") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 2), try cmdStatusWithWriters(gpa, io, &env, &.{"extra"}, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "unexpected argument") != null);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 1), try cmdStatusWithWriters(gpa, io, &env, &.{}, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "Default:  none configured\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "API Keys:\n  (none)\n") != null);
    }

    // 5. `hz status` shows `Default:  auto-detect: ...` when a single env credential is present and config.json is absent.
    if (comptime build_options.enable_anthropic) {
        var env_one = std.process.Environ.Map.init(gpa);
        defer env_one.deinit();
        try env_one.put("HANDZ_HOME", home);
        try env_one.put("ANTHROPIC_API_KEY", "sk-ant-env");

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try std.testing.expectEqual(@as(u8, 0), try cmdStatusWithWriters(gpa, io, &env_one, &.{}, &out_buf.writer, &err_buf.writer));
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "Default:  auto-detect: anthropic (claude-opus-5-6)\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "  ANTHROPIC_API_KEY   environment\n") != null);
    }

    // 6. ScrollbackSink + emitOutcomeHumanWithWriters suppress stderr chatter when !is_tty while preserving stdout answer and fatal errors.
    {
        var err_quiet: Io.Writer.Allocating = .init(gpa);
        defer err_quiet.deinit();
        var sink_quiet = ScrollbackSink{ .io = io, .is_tty = false, .err_w = &err_quiet.writer };

        var err_tty: Io.Writer.Allocating = .init(gpa);
        defer err_tty.deinit();
        var sink_tty = ScrollbackSink{ .io = io, .is_tty = true, .err_w = &err_tty.writer };

        const evs = [_]harness.HarnessEvent{
            .{ .kind = .stream_text_delta, .turn = 1, .text = @constCast("streaming") },
            .{ .kind = .tool_start, .turn = 1, .tool_name = @constCast("bash"), .tool_args_json = @constCast("{\"command\":\"ls\"}") },
            .{ .kind = .retry, .turn = 1, .text = @constCast("429"), .attempt = 1, .wait_ms = 250 },
            .{ .kind = .transport_fallback, .turn = 1, .text = @constCast("ws closed") },
        };
        for (&evs) |*e| {
            ScrollbackSink.onEvent(@ptrCast(&sink_quiet), e);
            ScrollbackSink.onEvent(@ptrCast(&sink_tty), e);
        }
        try std.testing.expectEqual(@as(usize, 0), err_quiet.written().len);
        try std.testing.expect(!sink_quiet.in_text);
        try std.testing.expect(std.mem.indexOf(u8, err_tty.written(), "▸ bash") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_tty.written(), "retrying") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_tty.written(), "falling back") != null);

        const ok_out = runner.RunOutcome{
            .status = .done,
            .summary = @constCast("final answer"),
            .meta = .{ .turn = 1, .model_calls = 1, .input_tokens = 10, .output_tokens = 5, .cost = .{ .known = 0.01 } },
            .model = @constCast("m1"),
            .session_dir = @constCast("/tmp/s1"),
        };

        var q_stdout: Io.Writer.Allocating = .init(gpa);
        defer q_stdout.deinit();
        var q_stderr: Io.Writer.Allocating = .init(gpa);
        defer q_stderr.deinit();
        try emitOutcomeHumanWithWriters(gpa, io, &ok_out, false, false, 0, &q_stdout.writer, &q_stderr.writer);
        try std.testing.expectEqualStrings("final answer\n", q_stdout.written());
        try std.testing.expectEqual(@as(usize, 0), q_stderr.written().len);

        var err_stdout: Io.Writer.Allocating = .init(gpa);
        defer err_stdout.deinit();
        var err_stderr: Io.Writer.Allocating = .init(gpa);
        defer err_stderr.deinit();
        const fail_out = runner.RunOutcome{
            .status = .@"error",
            .summary = @constCast("fatal boom"),
            .meta = ok_out.meta,
            .model = ok_out.model,
            .session_dir = ok_out.session_dir,
        };
        try emitOutcomeHumanWithWriters(gpa, io, &fail_out, false, false, 1, &err_stdout.writer, &err_stderr.writer);
        try std.testing.expectEqual(@as(usize, 0), err_stdout.written().len);
        try std.testing.expect(std.mem.indexOf(u8, err_stderr.written(), "fatal boom\n") != null);

        var t_stdout: Io.Writer.Allocating = .init(gpa);
        defer t_stdout.deinit();
        var t_stderr: Io.Writer.Allocating = .init(gpa);
        defer t_stderr.deinit();
        try emitOutcomeHumanWithWriters(gpa, io, &ok_out, false, true, 0, &t_stdout.writer, &t_stderr.writer);
        try std.testing.expectEqualStrings("final answer\n", t_stdout.written());
        try std.testing.expect(std.mem.indexOf(u8, t_stderr.written(), "· done ·") != null);
    }
}

test "resolveEndpointDefaults maps explicit --auth grok/chatgpt/codex to matching 1:1 preset instead of single-credential auto-detect" {
    if (comptime !build_options.enable_responses) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqualStrings("claude", parseAuthModeValue("claude").?);

    const home = try std.fmt.allocPrint(gpa, "/tmp/handz-auth-preset-{d}", .{store.nowMs(io)});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    // Only OPENAI_API_KEY present, yet explicit `--auth grok` must resolve to Grok preset (never OpenAI).
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("HANDZ_HOME", home);
        try env.put("OPENAI_API_KEY", "sk-only-openai");

        var aa = std.heap.ArenaAllocator.init(gpa);
        defer aa.deinit();
        var cfg: json_util.ObjectMap = .empty;
        const ovr: CliOverrides = .{ .auth_mode = "grok" };
        try applyEnvAndCliOverrides(aa.allocator(), &cfg, &env, ovr);
        try resolveEndpointDefaults(aa.allocator(), io, home, &cfg, &env, ovr, .{});
        try std.testing.expectEqualStrings("openai-responses", json_util.getString(.{ .object = cfg }, "provider").?);
        try std.testing.expectEqualStrings("https://api.x.ai/v1", json_util.getString(.{ .object = cfg }, "api_base").?);
        try std.testing.expect(json_util.getString(.{ .object = cfg }, "api_key_env") == null);
        try std.testing.expectEqualStrings("grok-4.7-build-fast", json_util.getString(.{ .object = cfg }, "model").?);
        try std.testing.expectEqualStrings("grok", json_util.getString(.{ .object = cfg }, "auth").?);
    }

    // Only XAI_API_KEY present, yet explicit `--auth chatgpt` must resolve to ChatGPT preset (never Grok).
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("HANDZ_HOME", home);
        try env.put("XAI_API_KEY", "xai-only-key");

        var aa = std.heap.ArenaAllocator.init(gpa);
        defer aa.deinit();
        var cfg: json_util.ObjectMap = .empty;
        const ovr: CliOverrides = .{ .auth_mode = "chatgpt" };
        try applyEnvAndCliOverrides(aa.allocator(), &cfg, &env, ovr);
        try resolveEndpointDefaults(aa.allocator(), io, home, &cfg, &env, ovr, .{});
        try std.testing.expectEqualStrings("openai-responses", json_util.getString(.{ .object = cfg }, "provider").?);
        try std.testing.expectEqualStrings("https://api.openai.com/v1", json_util.getString(.{ .object = cfg }, "api_base").?);
        try std.testing.expect(json_util.getString(.{ .object = cfg }, "api_key_env") == null);
        try std.testing.expectEqualStrings("chatgpt", json_util.getString(.{ .object = cfg }, "auth").?);
    }

    if (comptime build_options.enable_codex_oauth) {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("HANDZ_HOME", home);
        try env.put("OPENAI_API_KEY", "sk-only-openai");

        var aa = std.heap.ArenaAllocator.init(gpa);
        defer aa.deinit();
        var cfg: json_util.ObjectMap = .empty;
        const ovr: CliOverrides = .{ .auth_mode = "codex" };
        try applyEnvAndCliOverrides(aa.allocator(), &cfg, &env, ovr);
        try resolveEndpointDefaults(aa.allocator(), io, home, &cfg, &env, ovr, .{});
        try std.testing.expectEqualStrings("openai-responses", json_util.getString(.{ .object = cfg }, "provider").?);
        try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", json_util.getString(.{ .object = cfg }, "api_base").?);
        try std.testing.expect(json_util.getString(.{ .object = cfg }, "api_key_env") == null);
        try std.testing.expectEqualStrings("gpt-6.2-sol", json_util.getString(.{ .object = cfg }, "model").?);
        try std.testing.expectEqualStrings("codex", json_util.getString(.{ .object = cfg }, "auth").?);
    }
}

test "1:1 preset defaults, explicit --auth override, saved Codex default preservation, and single-credential auto-detect" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/handz-preset-lanes-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HANDZ_HOME", home);

    // 1. Every 1:1 preset selects its exact wire provider, api_base, api_key_env, and default auth mode.
    const cases = [_]struct {
        preset: []const u8,
        provider: []const u8,
        api_base: []const u8,
        api_key_env: ?[]const u8,
        auth: []const u8,
    }{
        .{ .preset = "openai", .provider = "openai-responses", .api_base = "https://api.openai.com/v1", .api_key_env = "OPENAI_API_KEY", .auth = "api_key" },
        .{ .preset = "chatgpt", .provider = "openai-responses", .api_base = "https://api.openai.com/v1", .api_key_env = null, .auth = "chatgpt" },
        .{ .preset = "codex", .provider = "openai-responses", .api_base = "https://chatgpt.com/backend-api/codex", .api_key_env = null, .auth = "codex" },
        .{ .preset = "xai", .provider = "openai-responses", .api_base = "https://api.x.ai/v1", .api_key_env = "XAI_API_KEY", .auth = "api_key" },
        .{ .preset = "grok", .provider = "openai-responses", .api_base = "https://api.x.ai/v1", .api_key_env = null, .auth = "grok" },
        .{ .preset = "anthropic", .provider = "anthropic", .api_base = "https://api.anthropic.com", .api_key_env = "ANTHROPIC_API_KEY", .auth = "api_key" },
        .{ .preset = "claude", .provider = "anthropic", .api_base = "https://api.anthropic.com", .api_key_env = null, .auth = "claude" },
    };
    for (cases) |c| {
        const cfg_json = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .provider = c.preset });
        defer gpa.free(cfg_json);
        var p = try json_util.parse(gpa, cfg_json);
        defer p.deinit();
        try std.testing.expectEqualStrings(c.provider, json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings(c.api_base, json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings(c.auth, json_util.getString(p.value, "auth").?);
        if (c.api_key_env) |expected_env| {
            try std.testing.expectEqualStrings(expected_env, json_util.getString(p.value, "api_key_env").?);
        } else {
            try std.testing.expect(json_util.getString(p.value, "api_key_env") == null);
        }
    }

    var preset_out: Io.Writer.Allocating = .init(gpa);
    defer preset_out.deinit();

    // 2. Switching between same-api_base presets (chatgpt <-> openai, grok <-> xai) updates both auth and api_key_env.
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("chatgpt").?, &preset_out.writer);
    {
        const cfg_oa = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .provider = "openai" });
        defer gpa.free(cfg_oa);
        var p = try json_util.parse(gpa, cfg_oa);
        defer p.deinit();
        try std.testing.expectEqualStrings("api_key", json_util.getString(p.value, "auth").?);
        try std.testing.expectEqualStrings("OPENAI_API_KEY", json_util.getString(p.value, "api_key_env").?);
    }
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("openai").?, &preset_out.writer);
    {
        const cfg_cg = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .provider = "chatgpt" });
        defer gpa.free(cfg_cg);
        var p = try json_util.parse(gpa, cfg_cg);
        defer p.deinit();
        try std.testing.expectEqualStrings("chatgpt", json_util.getString(p.value, "auth").?);
        try std.testing.expect(json_util.getString(p.value, "api_key_env") == null);
    }
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("grok").?, &preset_out.writer);
    {
        const cfg_xai = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .provider = "xai" });
        defer gpa.free(cfg_xai);
        var p = try json_util.parse(gpa, cfg_xai);
        defer p.deinit();
        try std.testing.expectEqualStrings("api_key", json_util.getString(p.value, "auth").?);
        try std.testing.expectEqualStrings("XAI_API_KEY", json_util.getString(p.value, "api_key_env").?);
    }
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("xai").?, &preset_out.writer);
    {
        const cfg_grok = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .provider = "grok" });
        defer gpa.free(cfg_grok);
        var p = try json_util.parse(gpa, cfg_grok);
        defer p.deinit();
        try std.testing.expectEqualStrings("grok", json_util.getString(p.value, "auth").?);
        try std.testing.expect(json_util.getString(p.value, "api_key_env") == null);
    }

    // 3. Explicit --auth always overrides preset default; wire provider + explicit --api-base clears stale saved auth;
    //    resume OAuth preset clears stale api_key_env; patchSessionConfigFile applies preset auth/api_key_env even with null keys.
    {
        const cfg_none = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .provider = "anthropic", .auth_mode = "none" });
        defer gpa.free(cfg_none);
        var p = try json_util.parse(gpa, cfg_none);
        defer p.deinit();
        try std.testing.expectEqualStrings("anthropic", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("none", json_util.getString(p.value, "auth").?);
    }
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("grok").?, &preset_out.writer);
    {
        const cfg_wire = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{
            .provider = "openai-responses",
            .api_base = "https://api.openai.com/v1",
        });
        defer gpa.free(cfg_wire);
        var p = try json_util.parse(gpa, cfg_wire);
        defer p.deinit();
        try std.testing.expectEqualStrings("https://api.openai.com/v1", json_util.getString(p.value, "api_base").?);
        try std.testing.expect(json_util.getString(p.value, "auth") == null);
        try std.testing.expectEqualStrings("OPENAI_API_KEY", json_util.getString(p.value, "api_key_env").?);
    }
    {
        var r_cg = try resolveResumeOverrides(gpa, .{ .provider = "chatgpt" }, .openai_responses, "https://api.x.ai/v1");
        defer r_cg.deinit(gpa);
        try std.testing.expectEqualStrings("", r_cg.api_key_env_override.?);
        try std.testing.expectEqual(harness.AuthMode.chatgpt, r_cg.auth_mode_override.?);
    }
    {
        const sdir = try std.fmt.allocPrint(gpa, "{s}/patch-sess", .{home});
        defer gpa.free(sdir);
        try store.ensureDir(io, sdir);
        const cfg_p = try std.fmt.allocPrint(gpa, "{s}/config.json", .{sdir});
        defer gpa.free(cfg_p);
        try store.writeFileAtomic(gpa, io, cfg_p,
            \\{"provider":"openai-responses","api_base":"https://api.x.ai/v1","api_key_env":"XAI_API_KEY","auth":"api_key","model":"grok-4.7-build-fast"}
        , false);
        var patch_doc = try json_util.parse(gpa, "{\"provider\":\"codex\",\"auth\":null,\"api_key_env\":null}");
        defer patch_doc.deinit();
        const patched = try patchSessionConfigFile(gpa, io, sdir, patch_doc.value);
        defer gpa.free(patched);
        var pp = try json_util.parse(gpa, patched);
        defer pp.deinit();
        try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", json_util.getString(pp.value, "api_base").?);
        try std.testing.expectEqualStrings("codex", json_util.getString(pp.value, "auth").?);
        try std.testing.expect(json_util.getString(pp.value, "api_key_env") == null);

        var rturn: TurnOverrides = .{};
        var req_doc = try json_util.parse(gpa, "{\"provider\":\"codex\"}");
        defer req_doc.deinit();
        try rturn.applyResumeProviderJson(gpa, io, sdir, req_doc.value);
        try std.testing.expectEqual(pmod.ProviderKind.openai_responses, rturn.provider_override.?);
        try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", rturn.api_base.?);
        try std.testing.expectEqualStrings("", rturn.api_key_env.?);
        try std.testing.expectEqual(harness.AuthMode.codex, rturn.auth_mode.?);
    }

    const auth_path = try std.fmt.allocPrint(gpa, "{s}/auth.json", .{home});
    defer gpa.free(auth_path);

    // 4. Saved Codex default persists auth="codex" and stays Codex even when ChatGPT login also exists.
    if (comptime build_options.enable_chatgpt_oauth and build_options.enable_codex_oauth) {
        try store.writeFileAtomic(gpa, io, auth_path,
            \\{"active":"user-1","accounts":{"user-1":{"subject":"user-1","email":"dev@example.com","access_token":"siwc-live","refresh_token":"siwc-rt","expires_at":4102444800,"plan_usage":true}},"codex":{"email":"codex@example.com","access_token":"codex-live","refresh_token":"codex-rt","expires_at":4102444800,"account_id":"acct-codex-1"}}
        , true);

        try saveDefaultPreset(gpa, io, home, store.findServicePreset("codex").?, &preset_out.writer);

        const cfg_saved = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{});
        defer gpa.free(cfg_saved);
        var p = try json_util.parse(gpa, cfg_saved);
        defer p.deinit();
        try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("codex", json_util.getString(p.value, "auth").?);
        try std.testing.expect(json_util.getString(p.value, "api_key_env") == null);

        // `hz status` displays Codex account state cleanly (`active`).
        var st_out: Io.Writer.Allocating = .init(gpa);
        defer st_out.deinit();
        var st_err: Io.Writer.Allocating = .init(gpa);
        defer st_err.deinit();
        const st_rc = try cmdStatusWithWriters(gpa, io, &env, &.{}, &st_out.writer, &st_err.writer);
        try std.testing.expectEqual(@as(u8, 0), st_rc);
        try std.testing.expect(std.mem.indexOf(u8, st_out.written(), "  codex     signed in as codex@example.com (active)\n") != null);

        // Both ChatGPT and Codex logins present -> detectSingleCredentialPreset returns null.
        const astore_both = auth.AuthStore.init(gpa, io, home, &env);
        try std.testing.expect(detectSingleCredentialPreset(astore_both) == null);
    }

    // 5. detectSingleCredentialPreset selects each individual preset when only that credential exists.
    store.deleteFileAuto(io, auth_path);

    if (comptime build_options.enable_responses) {
        if (comptime build_options.enable_codex_oauth) {
            try store.writeFileAtomic(gpa, io, auth_path,
                \\{"active":null,"accounts":{},"api_keys":{},"codex":{"access_token":"c","refresh_token":"r","expires_at":4102444800,"account_id":"acct-1"}}
            , true);
            try std.testing.expectEqualStrings("codex", detectSingleCredentialPreset(auth.AuthStore.init(gpa, io, home, &env)).?);
            store.deleteFileAuto(io, auth_path);
        }
        if (comptime build_options.enable_chatgpt_oauth) {
            try store.writeFileAtomic(gpa, io, auth_path,
                \\{"active":"u1","accounts":{"u1":{"subject":"u1","access_token":"a","refresh_token":"r","expires_at":4102444800,"plan_usage":true}},"api_keys":{}}
            , true);
            try std.testing.expectEqualStrings("chatgpt", detectSingleCredentialPreset(auth.AuthStore.init(gpa, io, home, &env)).?);
            store.deleteFileAuto(io, auth_path);
        }
        if (comptime build_options.enable_grok_oauth) {
            try store.writeFileAtomic(gpa, io, auth_path,
                \\{"active":null,"accounts":{},"api_keys":{},"grok":{"issuer":"https://auth.x.ai","access_token":"g","refresh_token":"r","expires_at":4102444800}}
            , true);
            try std.testing.expectEqualStrings("grok", detectSingleCredentialPreset(auth.AuthStore.init(gpa, io, home, &env)).?);
            store.deleteFileAuto(io, auth_path);
        }
        {
            var e_xai = std.process.Environ.Map.init(gpa);
            defer e_xai.deinit();
            try e_xai.put("XAI_API_KEY", "xai-k");
            try std.testing.expectEqualStrings("xai", detectSingleCredentialPreset(auth.AuthStore.init(gpa, io, home, &e_xai)).?);
        }
        {
            var e_oa = std.process.Environ.Map.init(gpa);
            defer e_oa.deinit();
            try e_oa.put("OPENAI_API_KEY", "oa-k");
            try std.testing.expectEqualStrings("openai", detectSingleCredentialPreset(auth.AuthStore.init(gpa, io, home, &e_oa)).?);
        }
    }
    if (comptime build_options.enable_anthropic) {
        var e_ant = std.process.Environ.Map.init(gpa);
        defer e_ant.deinit();
        try e_ant.put("ANTHROPIC_API_KEY", "ant-k");
        try std.testing.expectEqualStrings("anthropic", detectSingleCredentialPreset(auth.AuthStore.init(gpa, io, home, &e_ant)).?);
        if (comptime build_options.enable_claude_oauth) {
            try store.writeFileAtomic(gpa, io, auth_path,
                \\{"claude":{"access_token":"cl","refresh_token":"r","expires_at":4102444800,"account_uuid":"acct-1","device_id":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}}
            , true);
            try std.testing.expectEqualStrings("claude", detectSingleCredentialPreset(auth.AuthStore.init(gpa, io, home, &env)).?);
            store.deleteFileAuto(io, auth_path);
        }
    }
}

test "honest cost display omits dollar figure in footer and emits cost_usd null in JSON when cost is unknown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const metered = runner.RunOutcome{
        .status = .done,
        .summary = @constCast("metered answer"),
        .meta = .{
            .turn = 1,
            .model_calls = 2,
            .input_tokens = 120,
            .output_tokens = 45,
            .cost = .{ .known = 0.04 },
        },
        .model = @constCast("gpt-6.2-sol"),
        .session_dir = @constCast("/tmp/s-metered"),
    };
    const unmetered = runner.RunOutcome{
        .status = .done,
        .summary = @constCast("local gpu answer"),
        .meta = .{
            .turn = 1,
            .model_calls = 2,
            .input_tokens = 120,
            .output_tokens = 45,
            .cost = .unknown,
        },
        .model = @constCast("qwen3-local"),
        .session_dir = @constCast("/tmp/s-local"),
    };

    // Metered human footer shows formatted dollar cost; unmetered omits `$` entirely.
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try emitOutcomeHumanWithWriters(gpa, io, &metered, false, true, 0, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqualStrings("· done · 2 calls · 120 in / 45 out · $0.04 · session /tmp/s-metered\n", err_buf.written());
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        try emitOutcomeHumanWithWriters(gpa, io, &unmetered, false, true, 0, &out_buf.writer, &err_buf.writer);
        try std.testing.expectEqualStrings("· done · 2 calls · 120 in / 45 out · session /tmp/s-local\n", err_buf.written());
        try std.testing.expect(std.mem.indexOfScalar(u8, err_buf.written(), '$') == null);
    }

    // Metered `--json` emits float `cost_usd`; unmetered emits explicit `"cost_usd":null`.
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var sink: JsonEventSink = .{ .allocator = gpa, .io = io, .out_w = &out_buf.writer };
        emitOutcomeJson(&sink, &metered);
        var parsed = try json_util.parse(gpa, std.mem.trimEnd(u8, out_buf.written(), "\n"));
        defer parsed.deinit();
        const usage = parsed.value.object.get("usage").?;
        try std.testing.expectApproxEqAbs(@as(f64, 0.04), json_util.getFloat(usage, "cost_usd").?, 1e-9);
    }
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var sink: JsonEventSink = .{ .allocator = gpa, .io = io, .out_w = &out_buf.writer };
        emitOutcomeJson(&sink, &unmetered);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "\"cost_usd\":null") != null);
        var parsed = try json_util.parse(gpa, std.mem.trimEnd(u8, out_buf.written(), "\n"));
        defer parsed.deinit();
        const usage = parsed.value.object.get("usage").?;
        try std.testing.expectEqual(Value.null, usage.object.get("cost_usd").?);
    }
}

test "TurnOverrides shares create parsing and frees partially duplicated strings on OOM" {
    var parsed = try json_util.parse(std.testing.allocator,
        \\{"model":"","effort":"","reasoning_effort":"high","speed":"fast","service_tier":"priority","persist":"fast","stream":false,"max_output_tokens":2048,"max_turns":0,"max_cost":-1,"bash_timeout_s":100000}
    );
    defer parsed.deinit();
    var turn = TurnOverrides.parseJson(parsed.value);
    try std.testing.expect(turn.model == null);
    try std.testing.expectEqualStrings("high", turn.effort.?);
    try std.testing.expectEqual(store.PersistMode.fast, turn.persist_mode.?);
    try std.testing.expect(turn.max_turns == null and turn.max_cost_usd == null);
    try std.testing.expectEqual(@as(?u32, 86400), turn.bash_timeout_s);
    turn.model = "local";
    turn.api_base = "https://api.openai.com/v1";
    turn.api_key_env = "OPENAI_API_KEY";
    turn.auth_mode = .codex;
    const Check = struct {
        fn copy(allocator: Allocator, borrowed: TurnOverrides) !void {
            var owned = try borrowed.dupe(allocator);
            defer owned.deinit(allocator);
            inline for (TurnOverrides.string_fields) |name| {
                try std.testing.expectEqualStrings(@field(borrowed, name).?, @field(owned, name).?);
                try std.testing.expect(@field(borrowed, name).?.ptr != @field(owned, name).?.ptr);
            }
            var opts: runner.RunOptions = .{ .session_dir = ".", .home_dir = "." };
            owned.applyToRunOptions(&opts);
            try std.testing.expectEqual(@as(?bool, false), opts.stream_override);
            try std.testing.expectEqual(@as(?u64, 2048), opts.max_output_tokens_override);
            try std.testing.expectEqualStrings("https://api.openai.com/v1", opts.api_base_override.?);
            try std.testing.expectEqualStrings("OPENAI_API_KEY", opts.api_key_env_override.?);
            try std.testing.expectEqual(harness.AuthMode.codex, opts.auth_mode_override.?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.copy, .{turn});
}

test "resolveEndpointDefaults lets explicit --auth claude/codex override saved grok default while preserving explicit --api-base" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const home = try std.fmt.allocPrint(gpa, "/tmp/handz-auth-override-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, home);
        gpa.free(home);
    }
    try store.ensureDir(io, home);

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HANDZ_HOME", home);

    var preset_out: Io.Writer.Allocating = .init(gpa);
    defer preset_out.deinit();

    // saveDefaultPreset writes preset.default_effort ("medium" for anthropic/claude, "high" for openai/grok).
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("claude").?, &preset_out.writer);
    {
        const raw = (try store.loadSettingsRaw(gpa, io, home)).?;
        defer gpa.free(raw);
        var p = try json_util.parse(gpa, raw);
        defer p.deinit();
        try std.testing.expectEqualStrings("medium", json_util.getString(p.value, "reasoning_effort").?);
    }
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("openai").?, &preset_out.writer);
    {
        const raw = (try store.loadSettingsRaw(gpa, io, home)).?;
        defer gpa.free(raw);
        var p = try json_util.parse(gpa, raw);
        defer p.deinit();
        try std.testing.expectEqualStrings("high", json_util.getString(p.value, "reasoning_effort").?);
    }

    // Save grok as global default, then override with `--auth claude` and `--auth codex` without `--provider`.
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("grok").?, &preset_out.writer);
    {
        const cfg_claude = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .auth_mode = "claude" });
        defer gpa.free(cfg_claude);
        var p = try json_util.parse(gpa, cfg_claude);
        defer p.deinit();
        try std.testing.expectEqualStrings("anthropic", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://api.anthropic.com", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("claude-opus-5-6", json_util.getString(p.value, "model").?);
        try std.testing.expectEqualStrings("medium", json_util.getString(p.value, "reasoning_effort").?);
        try std.testing.expectEqualStrings("claude", json_util.getString(p.value, "auth").?);
        try std.testing.expect(json_util.getString(p.value, "api_key_env") == null);
    }
    {
        const cfg_codex = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .auth_mode = "codex" });
        defer gpa.free(cfg_codex);
        var p = try json_util.parse(gpa, cfg_codex);
        defer p.deinit();
        try std.testing.expectEqualStrings("openai-responses", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("gpt-6.2-sol", json_util.getString(p.value, "model").?);
        try std.testing.expectEqualStrings("high", json_util.getString(p.value, "reasoning_effort").?);
        try std.testing.expectEqualStrings("codex", json_util.getString(p.value, "auth").?);
        try std.testing.expect(json_util.getString(p.value, "api_key_env") == null);
    }
    {
        const cfg_effort = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{
            .auth_mode = "claude",
            .effort = "max",
        });
        defer gpa.free(cfg_effort);
        var p = try json_util.parse(gpa, cfg_effort);
        defer p.deinit();
        try std.testing.expectEqualStrings("anthropic", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("max", json_util.getString(p.value, "reasoning_effort").?);
    }
    {
        // Explicit `--api-base` stays untouched so runtime fails closed with InvalidOAuthEndpoint.
        const cfg_evil = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{
            .auth_mode = "claude",
            .api_base = "https://evil.example",
        });
        defer gpa.free(cfg_evil);
        var p = try json_util.parse(gpa, cfg_evil);
        defer p.deinit();
        try std.testing.expectEqualStrings("https://evil.example", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("claude", json_util.getString(p.value, "auth").?);
    }

    // Same-endpoint switch (`anthropic` API key -> `--auth claude`) clears `api_key_env` while preserving saved custom model.
    try saveDefaultPreset(gpa, io, home, store.findServicePreset("anthropic").?, &preset_out.writer);
    try store.saveSetting(gpa, io, home, "model", .{ .string = "claude-sonnet-5-6" });
    {
        const cfg_same = try buildSessionConfigJson(gpa, io, home, "/tmp", &env, .{ .auth_mode = "claude" });
        defer gpa.free(cfg_same);
        var p = try json_util.parse(gpa, cfg_same);
        defer p.deinit();
        try std.testing.expectEqualStrings("anthropic", json_util.getString(p.value, "provider").?);
        try std.testing.expectEqualStrings("https://api.anthropic.com", json_util.getString(p.value, "api_base").?);
        try std.testing.expectEqualStrings("claude-sonnet-5-6", json_util.getString(p.value, "model").?);
        try std.testing.expectEqualStrings("claude", json_util.getString(p.value, "auth").?);
        try std.testing.expect(json_util.getString(p.value, "api_key_env") == null);
    }
}

test "patchSessionConfigFile preserves model on same-endpoint preset switch and adopts preset default on cross-endpoint switch" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var r: [4]u8 = undefined;
    io.random(&r);
    const hex = std.fmt.bytesToHex(r, .lower);
    const sdir = try std.fmt.allocPrint(gpa, "/tmp/hz-cli-patch-endpoint-{s}", .{&hex});
    defer {
        store.deleteTreeAuto(io, sdir);
        gpa.free(sdir);
    }
    try store.ensureDir(io, sdir);
    const cfg_path = try std.fmt.allocPrint(gpa, "{s}/config.json", .{sdir});
    defer gpa.free(cfg_path);

    // 1. anthropic <-> claude (same endpoint, trailing slash ignored): preserves custom model.
    try store.writeFileAtomic(
        gpa,
        io,
        cfg_path,
        "{\"provider\":\"anthropic\",\"api_base\":\"https://api.anthropic.com/\",\"api_key_env\":\"ANTHROPIC_API_KEY\",\"auth\":\"api_key\",\"model\":\"claude-sonnet-5-6\"}\n",
        false,
    );
    {
        var patch = try json_util.parse(gpa, "{\"provider\":\"claude\"}");
        defer patch.deinit();
        const out = try patchSessionConfigFile(gpa, io, sdir, patch.value);
        defer gpa.free(out);
        var u = try json_util.parse(gpa, out);
        defer u.deinit();
        try std.testing.expectEqualStrings("claude-sonnet-5-6", json_util.getString(u.value, "model").?);
        try std.testing.expectEqualStrings("claude", json_util.getString(u.value, "auth").?);
        try std.testing.expect(json_util.getString(u.value, "api_key_env") == null);
    }
    {
        var patch = try json_util.parse(gpa, "{\"provider\":\"anthropic\"}");
        defer patch.deinit();
        const out = try patchSessionConfigFile(gpa, io, sdir, patch.value);
        defer gpa.free(out);
        var u = try json_util.parse(gpa, out);
        defer u.deinit();
        try std.testing.expectEqualStrings("claude-sonnet-5-6", json_util.getString(u.value, "model").?);
        try std.testing.expectEqualStrings("api_key", json_util.getString(u.value, "auth").?);
        try std.testing.expectEqualStrings("ANTHROPIC_API_KEY", json_util.getString(u.value, "api_key_env").?);
    }

    // 2. openai <-> chatgpt (same endpoint): preserves custom model.
    try store.writeFileAtomic(
        gpa,
        io,
        cfg_path,
        "{\"provider\":\"openai-responses\",\"api_base\":\"https://api.openai.com/v1\",\"api_key_env\":\"OPENAI_API_KEY\",\"auth\":\"api_key\",\"model\":\"gpt-6.2-custom\"}\n",
        false,
    );
    {
        var patch = try json_util.parse(gpa, "{\"provider\":\"chatgpt\"}");
        defer patch.deinit();
        const out = try patchSessionConfigFile(gpa, io, sdir, patch.value);
        defer gpa.free(out);
        var u = try json_util.parse(gpa, out);
        defer u.deinit();
        try std.testing.expectEqualStrings("gpt-6.2-custom", json_util.getString(u.value, "model").?);
        try std.testing.expectEqualStrings("chatgpt", json_util.getString(u.value, "auth").?);
        try std.testing.expect(json_util.getString(u.value, "api_key_env") == null);
    }
    {
        var patch = try json_util.parse(gpa, "{\"provider\":\"openai\"}");
        defer patch.deinit();
        const out = try patchSessionConfigFile(gpa, io, sdir, patch.value);
        defer gpa.free(out);
        var u = try json_util.parse(gpa, out);
        defer u.deinit();
        try std.testing.expectEqualStrings("gpt-6.2-custom", json_util.getString(u.value, "model").?);
        try std.testing.expectEqualStrings("api_key", json_util.getString(u.value, "auth").?);
        try std.testing.expectEqualStrings("OPENAI_API_KEY", json_util.getString(u.value, "api_key_env").?);
    }

    // 3. xai -> codex (cross-endpoint): adopts codex preset.default_model.
    try store.writeFileAtomic(
        gpa,
        io,
        cfg_path,
        "{\"provider\":\"openai-responses\",\"api_base\":\"https://api.x.ai/v1\",\"api_key_env\":\"XAI_API_KEY\",\"auth\":\"api_key\",\"model\":\"grok-4.7-build-fast\"}\n",
        false,
    );
    {
        var patch = try json_util.parse(gpa, "{\"provider\":\"codex\"}");
        defer patch.deinit();
        const out = try patchSessionConfigFile(gpa, io, sdir, patch.value);
        defer gpa.free(out);
        var u = try json_util.parse(gpa, out);
        defer u.deinit();
        try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex", json_util.getString(u.value, "api_base").?);
        try std.testing.expectEqualStrings("gpt-6.2-sol", json_util.getString(u.value, "model").?);
        try std.testing.expectEqualStrings("codex", json_util.getString(u.value, "auth").?);
        try std.testing.expect(json_util.getString(u.value, "api_key_env") == null);
    }

    // 4. Missing model on same-endpoint switch fills preset.default_model.
    try store.writeFileAtomic(
        gpa,
        io,
        cfg_path,
        "{\"provider\":\"anthropic\",\"api_base\":\"https://api.anthropic.com\"}\n",
        false,
    );
    {
        var patch = try json_util.parse(gpa, "{\"provider\":\"claude\"}");
        defer patch.deinit();
        const out = try patchSessionConfigFile(gpa, io, sdir, patch.value);
        defer gpa.free(out);
        var u = try json_util.parse(gpa, out);
        defer u.deinit();
        try std.testing.expectEqualStrings("claude-opus-5-6", json_util.getString(u.value, "model").?);
    }
}

test "oauthDisabledDetail cites compiled-out provider vs disabled oauth lane vs no-net" {
    const no_net = comptime oauthDisabledDetail("Grok", "grok", "responses", false, false, "; save an API key with `hz login xai`");
    try std.testing.expectEqualStrings("Grok OAuth is disabled in this no-net build (-Dno-net=true)", no_net);

    const no_resp = comptime oauthDisabledDetail("Codex", "codex", "responses", true, false, null);
    try std.testing.expect(std.mem.indexOf(u8, no_resp, "provider 'responses' is compiled out; rebuild with -Dproviders=responses or -Dproviders=all") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_resp, "-Doauth=") == null);

    const no_ant = comptime oauthDisabledDetail("Claude", "claude", "anthropic", true, false, "; save an API key with `hz login anthropic`");
    try std.testing.expect(std.mem.indexOf(u8, no_ant, "provider 'anthropic' is compiled out; rebuild with -Dproviders=anthropic or -Dproviders=all") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_ant, "hz login anthropic") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_ant, "-Doauth=") == null);

    const no_oauth_grok = comptime oauthDisabledDetail("Grok", "grok", "responses", true, true, "; save an API key with `hz login xai`");
    try std.testing.expect(std.mem.indexOf(u8, no_oauth_grok, "rebuild with -Doauth=grok or -Doauth=all") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_oauth_grok, "hz login xai") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_oauth_grok, "-Dproviders=") == null);

    const no_oauth_claude = comptime oauthDisabledDetail("Claude", "claude", "anthropic", true, true, "; save an API key with `hz login anthropic`");
    try std.testing.expect(std.mem.indexOf(u8, no_oauth_claude, "rebuild with -Doauth=claude or -Doauth=all") != null);
    try std.testing.expect(std.mem.indexOf(u8, no_oauth_claude, "-Dproviders=") == null);
}
