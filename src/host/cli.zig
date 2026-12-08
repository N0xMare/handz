const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const native = @import("native");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const pmod = core.providers.mod;
const store = native.store;
const auth = native.auth;
const runner = native.runner;

pub const Value = json_util.Value;

pub const HeaderKV = struct {
    name: []const u8,
    value: []const u8,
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
    engine_plugin: ?[]const u8 = null,
    engine_config: ?[]const u8 = null,
    no_stream: bool = false,
    no_project_instructions: bool = false,
    steerable: bool = false,
    headers: []const HeaderKV = &.{},
};

pub const RunFlags = struct {
    task: ?[]const u8 = null,
    as_json: bool = false,
    cont: bool = false,
    resume_id: ?[]const u8 = null,
    resume_latest: bool = false,
    fork: bool = false,
    session_dir: ?[]const u8 = null,
    overrides: CliOverrides = .{},
};

pub fn writeBuildProfile(w: *Io.Writer) !void {
    try w.writeAll("Build: providers=");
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
        build_options.enable_mcp_serve and build_options.enable_mcp_client and build_options.enable_rpc);
    if (all_surfaces) {
        try w.writeAll("all");
    } else {
        try w.writeAll("cli");
        if (comptime build_options.enable_serve) try w.writeAll(",serve");
        if (comptime build_options.enable_acp) try w.writeAll(",acp");
        if (comptime build_options.enable_mcp_serve) try w.writeAll(",mcp-serve");
        if (comptime build_options.enable_mcp_client) try w.writeAll(",mcp");
        if (comptime build_options.enable_rpc) try w.writeAll(",rpc");
    }
    try w.print(
        " net={s} tls={s} oauth={s}\n",
        .{
            if (build_options.enable_net) "on" else "off",
            if (build_options.enable_tls) "on" else "off",
            if (build_options.enable_oauth) "on" else "off",
        },
    );
}

pub fn printUsage(w: *Io.Writer) !void {
    try w.writeAll(
        \\hz - handz minimal coding-agent harness (Zig 0.17.1)
        \\
        \\Usage:
        \\  hz "TASK" [options]            Run a task in scrollback CLI mode
        \\  hz -p "TASK" [options]         Headless run (`-p -` reads task from stdin)
        \\  hz run [--session DIR]         Run existing session dir (or $HANDZ_SESSION)
        \\  hz login [service] [options]   Sign in with ChatGPT (default) or save API key
        \\                                  Services: chatgpt, openai, anthropic, openrouter, gemini, cerebras
        \\  hz logout [service]            Revoke ChatGPT token or remove saved API key
        \\  hz status                      Show active sign-in, API keys, and default provider
        \\  hz sessions [list|rm ID]       Manage sessions under ~/.handz/sessions
        \\  hz trace [ID] [--request N | --verify]   Inspect/verify isolated call traces
        \\
    );
    if (comptime build_options.enable_mcp_client) {
        try w.writeAll("  hz mcp [list|add|remove|tools|call]      Lean MCP client\n");
    }
    if (comptime build_options.enable_serve) {
        try w.writeAll("  hz serve [options]             Multi-session HTTP+SSE / AF_UNIX agent daemon\n");
    }
    if (comptime build_options.enable_acp) {
        try w.writeAll("  hz acp                         Agent Client Protocol (JSON-RPC 2.0 over stdio)\n");
    }
    if (comptime build_options.enable_mcp_serve) {
        try w.writeAll("  hz mcp-serve [options]         MCP delegation server (stdio / Streamable HTTP)\n");
    }
    if (comptime build_options.enable_rpc) {
        try w.writeAll("  hz rpc                         Bidirectional NDJSON stdio RPC\n");
    }
    if (comptime !build_options.cli_only) {
        try w.writeByte('\n');
    }
    try w.writeAll(
        \\
        \\Options:
        \\  -p, --print TASK                Run TASK headless (stderr progress, stdout answer)
        \\  --json                          Emit NDJSON events on stdout
        \\  -c, --continue                  Continue most recent session in current directory
        \\  --resume [ID]                   Resume session by ID prefix (or latest here)
        \\  --fork                          Fork resumed session before continuing
        \\  --session DIR                   Run directly in a session directory
        \\  --model MODEL                   Override model slug
        \\  --effort LEVEL                  Reasoning effort (low|medium|high|xhigh|max)
        \\  --speed MODE                    Inference speed (standard|fast|ultrafast; maps to OpenAI service_tier or Anthropic speed)
        \\  --service-tier TIER             OpenAI service tier (default|flex|priority|ultrafast|scale)
        \\  --provider NAME                 openai-responses | anthropic | openai-chat | openrouter | gemini | cerebras
        \\  --api-base URL                  API base URL (http://, https://, unix:///path.sock)
        \\  --api-key-env VAR               Environment variable holding API key
        \\  --auth MODE                     auto | chatgpt | api_key | none
        \\  --shell-mode MODE               login | fast | persistent
        \\  --persist MODE                  Persistence mode (durable|fast|ephemeral)
        \\  --ws MODE                       WebSocket transport mode (auto|on|off)
        \\  --no-ws                         Disable WebSocket transport (same as --ws off)
        \\  --parallel-tools N              Max parallel tool executions per turn (1..8)
        \\  --max-tokens N                  Cap output tokens per turn (`max_completion_tokens` / `max_tokens`)
        \\  --engine-plugin PATH            Load C-ABI local inference engine plugin (.dylib/.so)
        \\  --engine-config JSON            JSON config passed to --engine-plugin
        \\  --header "Name: Value"          Add extra HTTP header (repeatable)
        \\  --no-stream                     Disable response streaming
        \\  --steerable                     Enable live WebSocket steering (openai-responses)
        \\  --no-project-instructions       Skip project AGENTS.md and project skills
        \\  --version                       Print version
        \\  -h, --help                      Show this help
        \\
        \\
    );
    try writeBuildProfile(w);
}

fn writeStdout(io: Io, text: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .init(.stdout(), io, &buf);
    w.interface.writeAll(text) catch return;
    w.interface.flush() catch {};
}

fn writeStderr(io: Io, text: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.writeAll(text) catch return;
    w.interface.flush() catch {};
}

fn readStdinAll(allocator: Allocator, io: Io) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const f = Io.File.stdin();
    var tmp: [4096]u8 = undefined;
    while (true) {
        var slices = [_][]u8{&tmp};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0) break;
        try out.appendSlice(allocator, tmp[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

fn readStdinLine(allocator: Allocator, io: Io) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const f = Io.File.stdin();
    var ch: [1]u8 = undefined;
    while (true) {
        var slices = [_][]u8{&ch};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0 or ch[0] == '\n') break;
        if (ch[0] != '\r') try out.append(allocator, ch[0]);
    }
    return out.toOwnedSlice(allocator);
}

// ---- NDJSON & Scrollback Event Sinks ----

const JsonEventSink = struct {
    allocator: Allocator,
    io: Io,

    fn emitJsonLine(self: *JsonEventSink, obj: json_util.ObjectMap) void {
        const line = json_util.stringify(self.allocator, Value{ .object = obj }) catch return;
        defer self.allocator.free(line);
        var buf: [4096]u8 = undefined;
        var w: Io.File.Writer = .init(.stdout(), self.io, &buf);
        w.interface.writeAll(line) catch return;
        w.interface.writeByte('\n') catch return;
        w.interface.flush() catch {};
    }

    fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
        const self: *JsonEventSink = @ptrCast(@alignCast(ctx_ptr));
        var aa = std.heap.ArenaAllocator.init(self.allocator);
        defer aa.deinit();
        const a = aa.allocator();

        var o: json_util.ObjectMap = .empty;
        switch (ev.kind) {
            .stream_text_delta => {
                json_util.putString(a, &o, "type", "text") catch return;
                json_util.putString(a, &o, "delta", ev.text) catch return;
            },
            .stream_reasoning_delta => {
                json_util.putString(a, &o, "type", "reasoning") catch return;
                json_util.putString(a, &o, "delta", ev.text) catch return;
            },
            .model_call => {
                json_util.putString(a, &o, "type", "model_call") catch return;
                json_util.putInt(a, &o, "turn", @intCast(ev.turn)) catch return;
            },
            .tool_start => {
                json_util.putString(a, &o, "type", "tool_start") catch return;
                json_util.putString(a, &o, "name", ev.tool_name) catch return;
                if (json_util.parseLeaky(a, ev.tool_args_json)) |av| {
                    json_util.putValue(a, &o, "args", av) catch return;
                } else |_| {
                    json_util.putString(a, &o, "args", ev.tool_args_json) catch return;
                }
            },
            .tool_end => {
                json_util.putString(a, &o, "type", "tool_end") catch return;
                json_util.putString(a, &o, "name", ev.tool_name) catch return;
                json_util.putString(a, &o, "result", ev.text) catch return;
            },
            .transcript_edit => {
                json_util.putString(a, &o, "type", "context_edit") catch return;
                json_util.putString(a, &o, "when", ev.text) catch return;
                json_util.putInt(a, &o, "before", @intCast(ev.items_before)) catch return;
                json_util.putInt(a, &o, "after", @intCast(ev.items_after)) catch return;
            },
            .retry => {
                json_util.putString(a, &o, "type", "retry") catch return;
                json_util.putString(a, &o, "reason", ev.text) catch return;
                json_util.putInt(a, &o, "attempt", ev.attempt) catch return;
                json_util.putFloat(a, &o, "wait_s", @as(f64, @floatFromInt(ev.wait_ms)) / 1000.0) catch return;
                if (ev.layer) |l| json_util.putString(a, &o, "layer", l.toString()) catch return;
            },
            .transport_fallback => {
                json_util.putString(a, &o, "type", "transport_fallback") catch return;
                json_util.putString(a, &o, "detail", ev.text) catch return;
            },
            .compaction_start => {
                json_util.putString(a, &o, "type", "compaction_start") catch return;
                if (ev.tokens_before) |tb| json_util.putInt(a, &o, "tokens_before", @intCast(tb)) catch return;
                json_util.putString(a, &o, "reason", ev.text) catch return;
            },
            .compaction => {
                json_util.putString(a, &o, "type", "compaction") catch return;
                if (ev.tokens_before) |tb| json_util.putInt(a, &o, "tokens_before", @intCast(tb)) catch return;
                if (ev.tokens_after_est) |ta| json_util.putInt(a, &o, "estimated_tokens_after", @intCast(ta)) catch return;
            },
            .compaction_failed => {
                json_util.putString(a, &o, "type", "compaction_failed") catch return;
                json_util.putString(a, &o, "error", ev.text) catch return;
            },
            else => return,
        }
        self.emitJsonLine(o);
    }
};

const ScrollbackSink = struct {
    io: Io,
    in_text: bool = false,

    fn onEvent(ctx_ptr: *anyopaque, ev: *const harness.HarnessEvent) void {
        const self: *ScrollbackSink = @ptrCast(@alignCast(ctx_ptr));
        var buf: [4096]u8 = undefined;
        var w: Io.File.Writer = .init(.stderr(), self.io, &buf);
        switch (ev.kind) {
            .stream_text_delta => {
                self.in_text = true;
                w.interface.writeAll(ev.text) catch return;
                w.interface.flush() catch {};
            },
            .tool_start => {
                if (self.in_text) {
                    w.interface.writeByte('\n') catch {};
                    self.in_text = false;
                }
                w.interface.print("▸ {s} {s}\n", .{ ev.tool_name, ev.tool_args_json[0..@min(ev.tool_args_json.len, 160)] }) catch {};
                w.interface.flush() catch {};
            },
            .transcript_edit => {
                if (self.in_text) {
                    w.interface.writeByte('\n') catch {};
                    self.in_text = false;
                }
                w.interface.print("↺ context edited ({s}: {d} -> {d} items)\n", .{ ev.text, ev.items_before, ev.items_after }) catch {};
                w.interface.flush() catch {};
            },
            .retry => {
                if (self.in_text) {
                    w.interface.writeByte('\n') catch {};
                    self.in_text = false;
                }
                w.interface.print("… retrying ({s}, attempt {d}, wait {d}ms)\n", .{ ev.text, ev.attempt, ev.wait_ms }) catch {};
                w.interface.flush() catch {};
            },
            .transport_fallback => {
                if (self.in_text) {
                    w.interface.writeByte('\n') catch {};
                    self.in_text = false;
                }
                w.interface.print("! falling back to HTTP SSE: {s}\n", .{ev.text}) catch {};
                w.interface.flush() catch {};
            },
            else => {},
        }
    }
};

// ---- Session Config Builder ----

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

    // Load global defaults from `~/.handz/config.json`
    if (try store.loadSettingsRaw(a, io, home)) |raw| {
        if (json_util.parseLeaky(a, raw)) |v| {
            if (v == .object) {
                var it = v.object.iterator();
                while (it.next()) |e| {
                    // Copy session-relevant settings (skip hooks/mcp_servers)
                    if (std.mem.eql(u8, e.key_ptr.*, "hooks") or std.mem.eql(u8, e.key_ptr.*, "mcp_servers")) continue;
                    try cfg.put(a, e.key_ptr.*, e.value_ptr.*);
                }
            }
        } else |_| {}
    }

    // Environment overrides (`HANDZ_PROVIDER`, `HANDZ_MODEL`, `HANDZ_API_BASE`, `HANDZ_API_KEY_ENV`)
    if (environ_map) |em| {
        if (em.get("HANDZ_PROVIDER")) |v| if (v.len > 0) try json_util.putString(a, &cfg, "provider", v);
        if (em.get("HANDZ_MODEL")) |v| if (v.len > 0) try json_util.putString(a, &cfg, "model", v);
        if (em.get("HANDZ_API_BASE")) |v| if (v.len > 0) try json_util.putString(a, &cfg, "api_base", v);
        if (em.get("HANDZ_API_KEY_ENV")) |v| if (v.len > 0) try json_util.putString(a, &cfg, "api_key_env", v);
        if (em.get("HANDZ_SHELL_MODE")) |v| if (v.len > 0) try json_util.putString(a, &cfg, "shell_mode", v);
    }

    // CLI flag overrides
    if (overrides.provider) |p| try json_util.putString(a, &cfg, "provider", p);
    if (overrides.model) |m| try json_util.putString(a, &cfg, "model", m);
    if (overrides.api_base) |u| try json_util.putString(a, &cfg, "api_base", u);
    if (overrides.api_key_env) |k| try json_util.putString(a, &cfg, "api_key_env", k);
    if (overrides.effort) |e| try json_util.putString(a, &cfg, "reasoning_effort", e);
    if (overrides.speed) |sp| try json_util.putString(a, &cfg, "speed", sp);
    if (overrides.service_tier) |st| try json_util.putString(a, &cfg, "service_tier", st);
    if (overrides.auth_mode) |am| try json_util.putString(a, &cfg, "auth", am);
    if (overrides.shell_mode) |sm| try json_util.putString(a, &cfg, "shell_mode", sm);
    if (overrides.persist_mode) |pm| try json_util.putString(a, &cfg, "persist_mode", pm);
    if (overrides.ws_mode) |wm| try json_util.putString(a, &cfg, "ws_mode", wm);
    if (overrides.parallel_tools) |pt| try json_util.putInt(a, &cfg, "parallel_tools", @intCast(std.math.clamp(pt, 1, 8)));
    if (overrides.max_output_tokens) |mt| if (mt > 0) try json_util.putInt(a, &cfg, "max_output_tokens", @intCast(mt));
    if (overrides.engine_plugin) |ep| try json_util.putString(a, &cfg, "engine_plugin", ep);
    if (overrides.engine_config) |ec| try json_util.putString(a, &cfg, "engine_config", ec);
    if (overrides.no_stream) try json_util.putBool(a, &cfg, "stream", false);

    // When `--engine-plugin` is passed and `--provider`/`--auth` weren't explicitly set,
    // default to `openai-chat` (or the build's enabled provider) and `none` so local plugins
    // work out of the box with zero auth errors.
    if (overrides.engine_plugin != null) {
        const default_plugin_prov = if (comptime build_options.enable_chat)
            "openai-chat"
        else
            pmod.defaultEnabledProvider().toString();
        if (overrides.provider == null) try json_util.putString(a, &cfg, "provider", default_plugin_prov);
        if (overrides.auth_mode == null) try json_util.putString(a, &cfg, "auth", "none");
    }

    // Resolve friendly provider presets (`openrouter`, `gemini`/`google`, `cerebras`, `openai`)
    const default_prov_name = pmod.defaultEnabledProvider().toString();
    const raw_prov = if (cfg.get("provider")) |v| (if (v == .string) v.string else default_prov_name) else default_prov_name;
    const is_openrouter = std.ascii.eqlIgnoreCase(raw_prov, "openrouter");
    const is_gemini = std.ascii.eqlIgnoreCase(raw_prov, "gemini") or std.ascii.eqlIgnoreCase(raw_prov, "google");
    const is_cerebras = std.ascii.eqlIgnoreCase(raw_prov, "cerebras");
    const is_openai_alias = std.ascii.eqlIgnoreCase(raw_prov, "openai");
    const is_chat_preset = is_openrouter or is_gemini or is_cerebras;

    const explicit_preset_override = overrides.provider != null and is_chat_preset;
    const has_explicit_api_base = overrides.api_base != null or
        (if (environ_map) |em| (if (em.get("HANDZ_API_BASE")) |v| v.len > 0 else false) else false);
    const has_explicit_key_env = overrides.api_key_env != null or
        (if (environ_map) |em| (if (em.get("HANDZ_API_KEY_ENV")) |v| v.len > 0 else false) else false);
    const has_explicit_model = overrides.model != null or
        (if (environ_map) |em| (if (em.get("HANDZ_MODEL")) |v| v.len > 0 else false) else false);

    const prov: pmod.ProviderKind = if (is_chat_preset)
        .openai_chat
    else if (is_openai_alias)
        .openai_responses
    else
        pmod.ProviderKind.fromString(raw_prov) orelse pmod.defaultEnabledProvider();
    try json_util.putString(a, &cfg, "provider", prov.toString());

    if (!cfg.contains("api_base") or (explicit_preset_override and !has_explicit_api_base)) {
        if (is_openrouter) {
            try json_util.putString(a, &cfg, "api_base", "https://openrouter.ai/api/v1");
        } else if (is_gemini) {
            try json_util.putString(a, &cfg, "api_base", "https://generativelanguage.googleapis.com/v1beta/openai");
        } else if (is_cerebras) {
            try json_util.putString(a, &cfg, "api_base", "https://api.cerebras.ai/v1");
        } else if (prov.defaultApiBase().len > 0) {
            try json_util.putString(a, &cfg, "api_base", prov.defaultApiBase());
        }
    }
    if (!cfg.contains("api_key_env") or (explicit_preset_override and !has_explicit_key_env)) {
        if (is_openrouter) {
            try json_util.putString(a, &cfg, "api_key_env", "OPENROUTER_API_KEY");
        } else if (is_gemini) {
            try json_util.putString(a, &cfg, "api_key_env", "GEMINI_API_KEY");
        } else if (is_cerebras) {
            try json_util.putString(a, &cfg, "api_key_env", "CEREBRAS_API_KEY");
        } else {
            try json_util.putString(a, &cfg, "api_key_env", prov.defaultApiKeyEnv());
        }
    }
    if (!cfg.contains("model") or (explicit_preset_override and !has_explicit_model)) {
        const def_model = if (is_openrouter)
            "anthropic/claude-sonnet-4.6"
        else if (is_gemini)
            "gemini-2.5-pro"
        else if (is_cerebras)
            "qwen-3.8-27b"
        else switch (prov) {
            .openai_responses => "gpt-6.1-sol",
            .anthropic => "claude-opus-5-5",
            .openai_chat => "gpt-6.1-sol",
        };
        try json_util.putString(a, &cfg, "model", def_model);
    }
    if (!cfg.contains("reasoning_effort")) {
        try json_util.putString(a, &cfg, "reasoning_effort", "high");
    }
    try json_util.putString(a, &cfg, "workdir", cwd);

    if (overrides.headers.len > 0) {
        var hdrs: json_util.ObjectMap = if (cfg.get("extra_headers")) |ev|
            (if (ev == .object) ev.object else .empty)
        else
            .empty;
        for (overrides.headers) |h| {
            try json_util.putString(a, &hdrs, h.name, h.value);
        }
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

pub fn readSessionPersistMode(allocator: Allocator, io: Io, session_dir: []const u8) store.PersistMode {
    const cfg_path = std.fmt.allocPrint(allocator, "{s}/config.json", .{session_dir}) catch return .durable;
    defer allocator.free(cfg_path);
    const raw = store.readFileAllocAuto(allocator, io, cfg_path, 4 * 1024 * 1024) catch return .durable;
    defer allocator.free(raw);
    return parsePersistModeFromConfigJson(allocator, raw);
}

fn parseShellModeFromConfigJson(allocator: Allocator, cfg_json: []const u8) core.prompt.ShellMode {
    if (json_util.parse(allocator, cfg_json)) |p_val| {
        var p = p_val;
        defer p.deinit();
        if (json_util.getString(p.value, "shell_mode")) |sm| {
            return core.prompt.ShellMode.fromString(sm);
        }
    } else |_| {}
    return .login;
}

/// Reads `<session_dir>/config.json`, merges allowed safe fields (`model`, `reasoning_effort`/`effort`,
/// `speed`, `service_tier`, `shell_mode`, `ws_mode`, `persist_mode`, `parallel_tools`), writes
/// `<session_dir>/config.json` atomically, and returns the updated config JSON string.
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
        const norm: []const u8 = if (std.ascii.eqlIgnoreCase(smv.string, "login"))
            "login"
        else if (std.ascii.eqlIgnoreCase(smv.string, "fast"))
            "fast"
        else if (std.ascii.eqlIgnoreCase(smv.string, "persistent"))
            "persistent"
        else
            return error.InvalidConfigValue;
        try json_util.putString(a, &cfg, "shell_mode", norm);
    }
    if (patch.object.get("ws_mode")) |wmv| {
        if (wmv != .string) return error.InvalidConfigValue;
        const norm: []const u8 = if (std.ascii.eqlIgnoreCase(wmv.string, "auto"))
            "auto"
        else if (std.ascii.eqlIgnoreCase(wmv.string, "on") or std.ascii.eqlIgnoreCase(wmv.string, "true"))
            "on"
        else if (std.ascii.eqlIgnoreCase(wmv.string, "off") or std.ascii.eqlIgnoreCase(wmv.string, "false"))
            "off"
        else
            return error.InvalidConfigValue;
        try json_util.putString(a, &cfg, "ws_mode", norm);
    }
    if (patch.object.get("persist_mode")) |pmv| {
        if (pmv != .string) return error.InvalidConfigValue;
        const norm: []const u8 = if (std.ascii.eqlIgnoreCase(pmv.string, "durable"))
            "durable"
        else if (std.ascii.eqlIgnoreCase(pmv.string, "fast"))
            "fast"
        else if (std.ascii.eqlIgnoreCase(pmv.string, "ephemeral"))
            "ephemeral"
        else
            return error.InvalidConfigValue;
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

// ---- Subcommand Handlers ----

pub fn cmdRunTask(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    flags: RunFlags,
) !u8 {
    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];

    // Direct session directory mode (`hz run` or `--session DIR`)
    if (flags.session_dir) |sdir| {
        return runExistingSessionDir(
            allocator,
            io,
            home,
            environ_map,
            sdir,
            flags.task,
            flags.task != null,
            flags.task != null,
            flags.as_json,
            flags.overrides,
        );
    }

    var task_owned: ?[]u8 = null;
    defer if (task_owned) |t| allocator.free(t);

    if (flags.task) |t| {
        if (std.mem.eql(u8, std.mem.trim(u8, t, " \t\r\n"), "-")) {
            task_owned = try readStdinAll(allocator, io);
        } else {
            task_owned = try allocator.dupe(u8, t);
        }
    }
    const task_trimmed = if (task_owned) |t| std.mem.trim(u8, t, " \t\r\n") else "";
    if (task_trimmed.len == 0) {
        writeStderr(io, "No task given. Pass a task (`hz \"...\"`, `hz -p \"...\"`, or `hz -p -`), or run `hz --help`.\n");
        return 2;
    }

    // Resolve resumed session if `-c` / `--resume`
    var resumed_dir: ?[]u8 = null;
    defer if (resumed_dir) |d| allocator.free(d);

    if (flags.resume_id) |prefix| {
        resumed_dir = try store.findSessionByPrefix(allocator, io, home, prefix);
        if (resumed_dir == null) {
            const msg = try std.fmt.allocPrint(allocator, "No unique session matches '{s}' (see `hz sessions --all`).\n", .{prefix});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return 2;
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

    if (resumed_dir) |rdir| {
        if (flags.fork) {
            const forked = try store.forkSession(allocator, io, home, rdir);
            allocator.free(rdir);
            resumed_dir = forked;
        }
        return runExistingSessionDir(
            allocator,
            io,
            home,
            environ_map,
            resumed_dir.?,
            task_trimmed,
            true,
            true,
            flags.as_json,
            flags.overrides,
        );
    }

    // Build session config JSON
    const cfg_json = try buildSessionConfigJson(allocator, io, home, cwd, environ_map, flags.overrides);
    defer allocator.free(cfg_json);

    const effective_persist = if (flags.overrides.persist_mode) |pm|
        store.PersistMode.fromString(pm)
    else
        parsePersistModeFromConfigJson(allocator, cfg_json);

    // Collect configured MCP server names for `<context>`
    var mcp_names: std.ArrayList([]u8) = .empty;
    defer {
        for (mcp_names.items) |n| allocator.free(n);
        mcp_names.deinit(allocator);
    }
    if (try store.loadSettingsRaw(allocator, io, home)) |sraw| {
        defer allocator.free(sraw);
        if (json_util.parse(allocator, sraw)) |sp_val| {
            var sp = sp_val;
            defer sp.deinit();
            if (json_util.getObject(sp.value, "mcp_servers")) |ms| {
                var it = ms.iterator();
                while (it.next()) |e| {
                    if (e.value_ptr.* == .object) try mcp_names.append(allocator, try allocator.dupe(u8, e.key_ptr.*));
                }
            }
        } else |_| {}
    }
    const mcp_slices = try allocator.alloc([]const u8, mcp_names.items.len);
    defer allocator.free(mcp_slices);
    for (mcp_names.items, 0..) |n, idx| mcp_slices[idx] = n;

    const sm = if (flags.overrides.shell_mode) |s|
        core.prompt.ShellMode.fromString(s)
    else
        parseShellModeFromConfigJson(allocator, cfg_json);
    const ctx_block = try store.buildContextBlockForCwd(
        allocator,
        io,
        home,
        cwd,
        sm,
        !flags.overrides.no_project_instructions,
        environ_map,
        mcp_slices,
    );
    defer allocator.free(ctx_block);

    const full_task = try std.fmt.allocPrint(allocator, "{s}{s}\n", .{ ctx_block, task_trimmed });
    defer allocator.free(full_task);

    // Ephemeral mode: NEVER create a session directory under `~/.handz/sessions` or `~/.handz/trace`.
    // Stage only a temporary `/tmp/hz-ephemeral-<rand>/config.json` so `runner.runSession` reads
    // all resolved provider/auth/model settings, then delete it immediately after the run.
    if (effective_persist == .ephemeral) {
        var r: [6]u8 = undefined;
        io.random(&r);
        const hex = std.fmt.bytesToHex(r, .lower);
        const tmp_sdir = try std.fmt.allocPrint(allocator, "/tmp/hz-ephemeral-{s}", .{&hex});
        defer {
            store.deleteTreeAuto(io, tmp_sdir);
            allocator.free(tmp_sdir);
        }
        const tmp_trace = store.traceDir(allocator, tmp_sdir) catch null;
        defer if (tmp_trace) |td| {
            store.deleteTreeAuto(io, td);
            allocator.free(td);
        };
        try Io.Dir.createDirAbsolute(io, tmp_sdir, Io.File.Permissions.fromMode(0o700));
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
            flags.as_json,
            eph_overrides,
        );
    }

    // Create a persistent session directory under `~/.handz/sessions/<id>`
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
        flags.as_json,
        flags.overrides,
    );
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
    as_json: bool,
    overrides: CliOverrides,
) !u8 {
    var json_sink = JsonEventSink{ .allocator = allocator, .io = io };
    var scroll_sink = ScrollbackSink{ .io = io };

    const sink = if (as_json)
        runner.EventSink{ .ctx = @ptrCast(&json_sink), .func = JsonEventSink.onEvent }
    else
        runner.EventSink{ .ctx = @ptrCast(&scroll_sink), .func = ScrollbackSink.onEvent };

    if (as_json) {
        var aa = std.heap.ArenaAllocator.init(allocator);
        defer aa.deinit();
        var o: json_util.ObjectMap = .empty;
        try json_util.putString(aa.allocator(), &o, "type", "session");
        try json_util.putInt(aa.allocator(), &o, "schema", 1);
        try json_util.putString(aa.allocator(), &o, "id", std.fs.path.basename(std.mem.trimEnd(u8, sdir, "/")));
        try json_util.putString(aa.allocator(), &o, "path", sdir);
        try json_util.putString(aa.allocator(), &o, "version", core.version);
        try json_util.putBool(aa.allocator(), &o, "resumed", resumed);
        json_sink.emitJsonLine(o);
    }

    const explicit_persist_mode: ?store.PersistMode = if (overrides.persist_mode) |pm|
        store.PersistMode.fromString(pm)
    else
        null;
    const ws_mode_override: ?harness.WsMode = if (overrides.ws_mode) |wm|
        harness.WsMode.fromString(wm)
    else
        null;
    const shell_mode_override: ?core.prompt.ShellMode = if (overrides.shell_mode) |sm|
        core.prompt.ShellMode.fromString(sm)
    else
        null;

    var outcome = runner.runSession(allocator, io, .{
        .session_dir = sdir,
        .home_dir = home,
        .environ_map = environ_map,
        .message = message,
        .interactive = interactive,
        .steerable = overrides.steerable,
        .sink = sink,
        .model_override = overrides.model,
        .effort_override = overrides.effort,
        .persist_mode_override = explicit_persist_mode,
        .ws_mode_override = ws_mode_override,
        .shell_mode_override = shell_mode_override,
        .parallel_tools_override = overrides.parallel_tools,
        .speed_override = overrides.speed,
        .service_tier_override = overrides.service_tier,
        .engine_plugin_path = overrides.engine_plugin,
        .engine_config_json = overrides.engine_config,
        .shared_engine = null,
    }) catch |err| {
        const ename = @errorName(err);
        const detail: []const u8 = if (std.mem.eql(u8, ename, "ProviderDisabled"))
            "selected provider is disabled in this build (run `hz --help` to see enabled providers)"
        else if (std.mem.eql(u8, ename, "TlsDisabled"))
            "TLS (https:// / wss://) is disabled in this build (-Dno-tls=true); use http://, unix://, or --engine-plugin"
        else if (std.mem.eql(u8, ename, "NetworkDisabled"))
            "networking is disabled in this build (-Dno-net=true); pass --engine-plugin PATH to run locally"
        else if (std.mem.eql(u8, ename, "OAuthDisabled"))
            "ChatGPT OAuth is disabled in this build (-Dno-oauth=true); use --auth api_key or --auth none"
        else if (std.mem.eql(u8, ename, "StaticBuildCannotDlopen"))
            "--engine-plugin requires a dynamically linked libc build on Linux (build with `zig build -Dlink-libc=true` or `zig build linux-gnu`)"
        else
            ename;
        const msg = try std.fmt.allocPrint(allocator, "hz error: {s}\n", .{detail});
        defer allocator.free(msg);
        writeStderr(io, msg);
        return 1;
    };
    defer outcome.deinit(allocator);

    const rc: u8 = if (outcome.status.isErrorExit()) 1 else 0;

    if (as_json) {
        var aa = std.heap.ArenaAllocator.init(allocator);
        defer aa.deinit();
        const a = aa.allocator();
        var u: json_util.ObjectMap = .empty;
        try json_util.putInt(a, &u, "model_calls", @intCast(outcome.meta.model_calls));
        try json_util.putInt(a, &u, "tool_calls", @intCast(outcome.meta.tool_calls));
        try json_util.putInt(a, &u, "input_tokens", @intCast(outcome.meta.input_tokens));
        try json_util.putInt(a, &u, "cached_tokens", @intCast(outcome.meta.cached_tokens));
        try json_util.putInt(a, &u, "cache_write_tokens", @intCast(outcome.meta.cache_write_tokens));
        try json_util.putInt(a, &u, "output_tokens", @intCast(outcome.meta.output_tokens));
        try json_util.putFloat(a, &u, "cost_usd", outcome.meta.cost_usd);

        var o: json_util.ObjectMap = .empty;
        try json_util.putString(a, &o, "type", "result");
        try json_util.putString(a, &o, "status", outcome.status.toString());
        try json_util.putString(a, &o, "summary", outcome.summary);
        try json_util.putString(a, &o, "session", outcome.session_dir);
        try json_util.putString(a, &o, "model", outcome.model);
        try json_util.putValue(a, &o, "usage", .{ .object = u });
        json_sink.emitJsonLine(o);
        return rc;
    }

    if (scroll_sink.in_text) {
        writeStderr(io, "\n");
    }
    const footer = try std.fmt.allocPrint(
        allocator,
        "· {s} · {d} calls · {d} in / {d} out · ${d:.2} · session {s}\n",
        .{ outcome.status.toString(), outcome.meta.model_calls, outcome.meta.input_tokens, outcome.meta.output_tokens, outcome.meta.cost_usd, outcome.session_dir },
    );
    defer allocator.free(footer);
    writeStderr(io, footer);

    if (outcome.summary.len > 0) {
        const line = try std.fmt.allocPrint(allocator, "{s}\n", .{outcome.summary});
        defer allocator.free(line);
        if (rc == 0) {
            writeStdout(io, line);
        } else {
            writeStderr(io, line);
        }
    }
    return rc;
}

pub fn cmdLogin(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);
    const astore = auth.AuthStore.init(allocator, io, home, environ_map);

    var service: []const u8 = "chatgpt";
    var key_env_override: ?[]const u8 = null;
    var set_default = false;
    var new_account = false;
    var no_browser = false;
    var port: u16 = auth.DEFAULT_PORT;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            writeStdout(io,
                \\Usage: hz login [SERVICE] [options]
                \\
                \\Sign in with ChatGPT/Codex OAuth (default) or save a provider API key to
                \\~/.handz/auth.json (mode 0600).
                \\
                \\Supported services:
                \\  chatgpt       ChatGPT / Codex OAuth 2.0 + PKCE browser sign-in (default)
                \\  openai        Save OPENAI_API_KEY   (OpenAI Responses API)
                \\  anthropic     Save ANTHROPIC_API_KEY (Anthropic Messages API)
                \\  openrouter    Save OPENROUTER_API_KEY (OpenRouter Chat API)
                \\  gemini        Save GEMINI_API_KEY   (Google Gemini OpenAI-compatible API)
                \\  cerebras      Save CEREBRAS_API_KEY (Cerebras Inference Chat API)
                \\
                \\Self-hosted servers (qwengine, SGLang, llama-server, vLLM) need no login:
                \\  hz -p "task" --provider openai-chat --api-base http://127.0.0.1:8004/v1 --auth none
                \\
                \\Options:
                \\  --default             Set this provider as default in ~/.handz/config.json
                \\  --key-env NAME        Save an API key under a custom env variable name
                \\  --no-browser          Print the ChatGPT OAuth URL without opening a browser
                \\  --new-account         Force a fresh ChatGPT account prompt
                \\  --port PORT           Local OAuth callback port (default: 1455)
                \\  -h, --help            Show this help
                \\
            );
            return 0;
        } else if (std.mem.eql(u8, arg, "--key-env") and i + 1 < args.len) {
            i += 1;
            key_env_override = args[i];
        } else if (std.mem.eql(u8, arg, "--default")) {
            set_default = true;
        } else if (std.mem.eql(u8, arg, "--new-account")) {
            new_account = true;
        } else if (std.mem.eql(u8, arg, "--no-browser")) {
            no_browser = true;
        } else if (std.mem.eql(u8, arg, "--port") and i + 1 < args.len) {
            i += 1;
            port = std.fmt.parseInt(u16, args[i], 10) catch auth.DEFAULT_PORT;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            const msg = try std.fmt.allocPrint(allocator, "Unknown option for `hz login`: {s}\nRun `hz login --help` for usage.\n", .{arg});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return 2;
        } else {
            service = arg;
        }
    }

    if (key_env_override != null or !std.ascii.eqlIgnoreCase(service, "chatgpt")) {
        const preset = store.findServicePreset(service);
        const env_name = key_env_override orelse if (preset) |p| p.api_key_env else {
            const msg = try std.fmt.allocPrint(allocator, "Unknown service '{s}'. Use chatgpt, openai, anthropic, openrouter, gemini, cerebras, or --key-env NAME.\n", .{service});
            defer allocator.free(msg);
            writeStderr(io, msg);
            return 2;
        };
        const label = if (preset) |p| p.label else env_name;
        const prompt_txt = try std.fmt.allocPrint(allocator, "{s} API key: ", .{label});
        defer allocator.free(prompt_txt);
        writeStderr(io, prompt_txt);
        const key_raw = try readStdinLine(allocator, io);
        defer allocator.free(key_raw);
        const key = std.mem.trim(u8, key_raw, " \t\r\n");
        if (key.len == 0) {
            writeStderr(io, "No key given; nothing was saved.\n");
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
        writeStdout(io, saved_msg);

        if (set_default) {
            if (preset) |p| {
                try store.saveSetting(allocator, io, home, "provider", .{ .string = p.provider.toString() });
                try store.saveSetting(allocator, io, home, "api_base", .{ .string = p.api_base });
                try store.saveSetting(allocator, io, home, "api_key_env", .{ .string = p.api_key_env });
                try store.saveSetting(allocator, io, home, "model", .{ .string = p.default_model });
                const def_msg = try std.fmt.allocPrint(allocator, "Default provider set to {s} ({s}).\n", .{ p.label, p.default_model });
                defer allocator.free(def_msg);
                writeStdout(io, def_msg);
            }
        }
        return 0;
    }

    // ChatGPT / Codex OAuth PKCE browser sign-in
    var io_ctx = io;
    var res = astore.loginChatGpt(.{
        .port = port,
        .new_account = new_account,
        .no_browser = no_browser,
        .notify_ctx = @ptrCast(&io_ctx),
        .notify_fn = struct {
            fn notify(ctx_ptr: ?*anyopaque, msg: []const u8) void {
                const iop: *const Io = @ptrCast(@alignCast(ctx_ptr.?));
                writeStdout(iop.*, msg);
                writeStdout(iop.*, "\n");
            }
        }.notify,
    }) catch |err| {
        const detail: []const u8 = switch (err) {
            error.OAuthDisabled => if (!build_options.enable_net)
                "OAuth is disabled in this no-net build (-Dno-net=true)"
            else
                "OAuth is disabled in this build (-Dno-oauth=true); save an API key with `hz login <service>` or use `--auth none`",
            else => @errorName(err),
        };
        const msg = try std.fmt.allocPrint(allocator, "Sign-in failed: {s}\n", .{detail});
        defer allocator.free(msg);
        writeStderr(io, msg);
        return 1;
    };
    defer res.deinit(allocator);

    const who = res.email orelse res.subject;
    const ok_msg = try std.fmt.allocPrint(
        allocator,
        "Signed in with ChatGPT as {s}.\nUsing ChatGPT plan · Manage usage: {s}\n",
        .{ who, auth.USAGE_URL },
    );
    defer allocator.free(ok_msg);
    writeStdout(io, ok_msg);

    if (set_default) {
        try store.saveSetting(allocator, io, home, "provider", .{ .string = "openai-responses" });
        try store.saveSetting(allocator, io, home, "api_base", .{ .string = "https://api.openai.com/v1" });
    }
    return if (res.plan_usage) 0 else 1;
}

pub fn cmdLogout(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);
    const astore = auth.AuthStore.init(allocator, io, home, environ_map);

    var service: []const u8 = "chatgpt";
    var key_env_override: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-h") or std.mem.eql(u8, args[i], "--help")) {
            writeStdout(io,
                \\Usage: hz logout [SERVICE] [--key-env NAME]
                \\
                \\Revoke ChatGPT OAuth sign-in (default) or remove a saved API key from ~/.handz/auth.json.
                \\Services: chatgpt, openai, anthropic, openrouter, gemini, cerebras
                \\
            );
            return 0;
        } else if (std.mem.eql(u8, args[i], "--key-env") and i + 1 < args.len) {
            i += 1;
            key_env_override = args[i];
        } else if (!std.mem.startsWith(u8, args[i], "-")) {
            service = args[i];
        }
    }

    if (key_env_override != null or !std.ascii.eqlIgnoreCase(service, "chatgpt")) {
        const preset = store.findServicePreset(service);
        const env_name = key_env_override orelse if (preset) |p| p.api_key_env else {
            writeStderr(io, "Unknown service.\n");
            return 2;
        };
        const removed = try astore.setApiKey(env_name, null);
        const msg = if (removed)
            try std.fmt.allocPrint(allocator, "Removed saved {s} API key.\n", .{env_name})
        else
            try std.fmt.allocPrint(allocator, "No saved {s} API key.\n", .{env_name});
        defer allocator.free(msg);
        writeStdout(io, msg);
        return 0;
    }

    const revoked = try astore.logoutChatGpt();
    if (revoked) {
        writeStdout(io, "Signed out; the refresh token was revoked.\n");
    } else {
        writeStdout(io, "Signed out locally (remote revocation could not be confirmed).\n");
    }
    return 0;
}

pub fn cmdStatus(allocator: Allocator, io: Io, environ_map: ?*const std.process.Environ.Map) !u8 {
    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);
    const astore = auth.AuthStore.init(allocator, io, home, environ_map);

    var any_cred = false;
    if (try astore.activeAccountSummary()) |acct_val| {
        var acct = acct_val;
        defer acct.deinit(allocator);
        if (acct.has_refresh) {
            any_cred = true;
            const line = try std.fmt.allocPrint(
                allocator,
                "Signed in with ChatGPT as {s} (plan_usage={any})\n",
                .{ acct.email orelse acct.subject, acct.plan_usage },
            );
            defer allocator.free(line);
            writeStdout(io, line);
        } else {
            writeStdout(io, "Not signed in with ChatGPT (`hz login`).\n");
        }
    } else {
        writeStdout(io, "Not signed in with ChatGPT (`hz login`).\n");
    }

    for (store.SERVICE_PRESETS) |p| {
        const from_env = if (environ_map) |em| (em.get(p.api_key_env) != null) else false;
        const saved = try astore.getSavedApiKey(p.api_key_env);
        defer if (saved) |s| allocator.free(s);
        if (from_env or saved != null) {
            any_cred = true;
            const src = if (from_env) "environment" else "saved";
            const line = try std.fmt.allocPrint(allocator, "API key {s}: {s}\n", .{ p.api_key_env, src });
            defer allocator.free(line);
            writeStdout(io, line);
        }
    }

    const ap = try astore.authPath(allocator);
    defer allocator.free(ap);
    const tail = try std.fmt.allocPrint(allocator, "Home: {s}\nCredentials: {s}\n", .{ home, ap });
    defer allocator.free(tail);
    writeStdout(io, tail);
    {
        var pbuf: [256]u8 = undefined;
        var pw: Io.File.Writer = .init(.stdout(), io, &pbuf);
        writeBuildProfile(&pw.interface) catch {};
        pw.interface.flush() catch {};
    }
    return if (any_cred) 0 else 1;
}

pub fn cmdSessions(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var action: []const u8 = "list";
    var target_id: ?[]const u8 = null;
    var show_all = false;
    var limit: usize = 30;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            writeStdout(io,
                \\Usage: hz sessions [list [--all] [--limit N] | rm <id-prefix>]
                \\
                \\List or remove sessions stored under ~/.handz/sessions.
                \\
            );
            return 0;
        } else if (std.mem.eql(u8, a, "--all")) {
            show_all = true;
        } else if (std.mem.eql(u8, a, "--limit") and i + 1 < args.len) {
            i += 1;
            limit = std.fmt.parseInt(usize, args[i], 10) catch 30;
        } else if (std.mem.eql(u8, a, "list") or std.mem.eql(u8, a, "rm")) {
            action = a;
        } else if (!std.mem.startsWith(u8, a, "-")) {
            target_id = a;
        }
    }

    if (std.mem.eql(u8, action, "rm")) {
        const id = target_id orelse {
            writeStderr(io, "Usage: hz sessions rm <session-id-prefix>\n");
            return 2;
        };
        const found = (try store.findSessionByPrefix(allocator, io, home, id)) orelse {
            writeStderr(io, "No unique session matches that prefix.\n");
            return 1;
        };
        defer allocator.free(found);
        try store.removeSession(allocator, io, found);
        const msg = try std.fmt.allocPrint(allocator, "Removed {s}\n", .{std.fs.path.basename(found)});
        defer allocator.free(msg);
        writeStdout(io, msg);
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
        writeStdout(io, if (show_all) "No sessions yet.\n" else "No sessions in this directory (use `--all`).\n");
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
        writeStdout(io, line);
    }
    return 0;
}

pub fn cmdTrace(
    allocator: Allocator,
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    const home = try store.homeDir(allocator, environ_map);
    defer allocator.free(home);

    var target_id: ?[]const u8 = null;
    var req_num: ?u64 = null;
    var verify_flag = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            writeStdout(io,
                \\Usage: hz trace [SESSION_ID] [--request N | --verify]
                \\
                \\Inspect or verify content-addressed call traces in ~/.handz/trace/<id>/.
                \\
            );
            return 0;
        } else if (std.mem.eql(u8, a, "--verify")) {
            verify_flag = true;
        } else if (std.mem.eql(u8, a, "--request") and i + 1 < args.len) {
            i += 1;
            req_num = std.fmt.parseInt(u64, args[i], 10) catch null;
        } else if (!std.mem.startsWith(u8, a, "-")) {
            target_id = a;
        }
    }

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
        writeStderr(io, "No matching session found.\n");
        return 1;
    }

    const tdir = try store.traceDir(allocator, sdir.?);
    defer allocator.free(tdir);
    const bpath = try std.fmt.allocPrint(allocator, "{s}/blobs.jsonl", .{tdir});
    defer allocator.free(bpath);
    const rpath = try std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{tdir});
    defer allocator.free(rpath);

    const braw = store.readFileAllocAuto(allocator, io, bpath, 64 * 1024 * 1024) catch {
        writeStderr(io, "No call trace found for this session.\n");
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
            writeStderr(io, "Request number not found.\n");
            return 1;
        };
        const pretty = try json_util.stringifyPretty(aa.allocator(), body);
        writeStdout(io, pretty);
        writeStdout(io, "\n");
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
        writeStdout(io, msg);
        return if (bad_n == 0) 0 else 1;
    }

    const hdr = try std.fmt.allocPrint(
        allocator,
        "{s} · {d} requests ({d} failed) · {d} context edits\n   #  turn  items   new  outcome\n",
        .{ std.fs.path.basename(sdir.?), reader.requests.count(), reader.failed_count, reader.edit_count },
    );
    defer allocator.free(hdr);
    writeStdout(io, hdr);

    var it = reader.requests.iterator();
    while (it.next()) |e| {
        const r = e.value_ptr.*;
        const outcome = reader.response_summary.get(r.n) orelse "no outcome";
        const row = try std.fmt.allocPrint(allocator, "{d:>4}  {d:>4}  {d:>5}  {d:>4}  {s}\n", .{
            r.n, r.turn, r.item_hashes.len, r.new_count, outcome,
        });
        defer allocator.free(row);
        writeStdout(io, row);
    }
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

    // 1. --engine-plugin without --provider or --auth defaults to openai-chat + none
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

    // 2. Explicit --provider and --auth are preserved alongside --engine-plugin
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

    // 3. Friendly `--provider cerebras` resolves api_base, CEREBRAS_API_KEY, and qwen-3.8-27b even over saved OpenAI defaults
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

    // Explicit `--model gpt-oss-120b` is respected alongside `--provider cerebras`
    const cfg4 = try buildSessionConfigJson(gpa, io, home, "/tmp", null, .{
        .provider = "cerebras",
        .model = "gpt-oss-120b",
    });
    defer gpa.free(cfg4);
    var p4 = try json_util.parse(gpa, cfg4);
    defer p4.deinit();
    try std.testing.expectEqualStrings("gpt-oss-120b", json_util.getString(p4.value, "model").?);
    try std.testing.expectEqualStrings("https://api.cerebras.ai/v1", json_util.getString(p4.value, "api_base").?);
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
    try store.writeFileAtomic(gpa, io, cfg_path, "{\"model\":\"old\",\"workdir\":\"/safe\",\"auth\":\"none\"}\n", false);

    var patch_parsed = try json_util.parse(
        gpa,
        "{\"model\":\"new-m\",\"effort\":\"low\",\"speed\":\"fast\",\"service_tier\":\"priority\",\"shell_mode\":\"persistent\",\"ws_mode\":\"off\",\"persist_mode\":\"fast\",\"parallel_tools\":6,\"workdir\":\"/evil\",\"auth\":\"chatgpt\"}",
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
    try std.testing.expectEqualStrings("off", json_util.getString(u.value, "ws_mode").?);
    try std.testing.expectEqualStrings("fast", json_util.getString(u.value, "persist_mode").?);
    try std.testing.expectEqual(@as(i64, 6), json_util.getInt(u.value, "parallel_tools").?);
    // Unsafe fields MUST remain untouched
    try std.testing.expectEqualStrings("/safe", json_util.getString(u.value, "workdir").?);
    try std.testing.expectEqualStrings("none", json_util.getString(u.value, "auth").?);

    // Invalid enum value rejected
    var bad = try json_util.parse(gpa, "{\"persist_mode\":\"bogus\"}");
    defer bad.deinit();
    try std.testing.expectError(error.InvalidConfigValue, patchSessionConfigFile(gpa, io, sdir, bad.value));
}
