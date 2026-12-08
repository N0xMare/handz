const std = @import("std");
const core = @import("core");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const harness = core.harness;
const pmod = core.providers.mod;

const store = @import("../store.zig");

pub const Value = json_util.Value;

pub const MAX_PARALLEL_TOOLS: u8 = 8;

/// Git-style racy-clean guard window: any file modified within the last 10 ms falls back to
/// full SHA-256 verification so rapid same-tick same-length in-place edits are never missed.
pub const RACY_CLEAN_WINDOW_NS: u96 = 10 * std.time.ns_per_ms;

pub const REHYDRATE_CHUNK_BYTES: usize = 16 * 1024;
pub const REHYDRATE_MAX_LINE_BYTES: usize = 1024 * 1024;

pub fn warnRunner(io: Io, context: []const u8, err: anyerror) void {
    var buf: [256]u8 = undefined;
    var w: Io.File.Writer = .init(.stderr(), io, &buf);
    w.interface.print("hz warning: {s}: {s}\n", .{ context, @errorName(err) }) catch return;
    w.interface.flush() catch {};
}

pub const EventSink = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, ev: *const harness.HarnessEvent) void,

    pub fn emit(self: EventSink, ev: *const harness.HarnessEvent) void {
        self.func(self.ctx, ev);
    }
};

pub const PersistState = struct {
    last_good_sha: [64]u8 = @splat(0),
    has_last_good_sha: bool = false,
    /// Set when an external edit, compaction, or rollback occurred since the last on-disk
    /// `.state/transcript.last_good.json` write so the next clean persist flushes it promptly.
    needs_last_good_flush: bool = false,
    last_seen_transcript_edits: u64 = 0,
    last_seen_prefix_gen: u64 = 0,

    pub fn initFromTranscript(tr: *const core.transcript.Transcript) PersistState {
        var ps: PersistState = .{
            .last_seen_prefix_gen = tr.prefix_generation,
        };
        if (tr.last_good_json) |lg| {
            ps.last_good_sha = json_util.sha256Hex(lg);
            ps.has_last_good_sha = true;
        }
        return ps;
    }
};

/// O(1) stat-signature cache avoiding redundant full reads & SHA-256 hashes of `transcript.json`
/// when unchanged since our last write or read (guarded by `ctime_ns` + racy-clean window; uses
/// 1 s window on coarse whole-second filesystems and 10 ms on nanosecond filesystems).
pub const TranscriptStatCache = struct {
    last_stat: ?store.FileStatSig = null,

    pub fn update(self: *TranscriptStatCache, io: Io, tr_path: []const u8) void {
        self.last_stat = store.statFileSig(io, tr_path);
    }

    pub fn updateSig(self: *TranscriptStatCache, sig: ?store.FileStatSig) void {
        self.last_stat = sig;
    }

    /// Exact stat-signature match WITHOUT the racy-clean window. Strictly safe ONLY when
    /// transitioning directly from our own `persistSessionFiles` atomic rename with no
    /// intervening tool execution, network wait, sleep, or hook execution.
    pub fn sigMatchesExact(self: *const TranscriptStatCache, cur: store.FileStatSig) bool {
        const prev = self.last_stat orelse return false;
        return prev.eql(cur);
    }

    pub fn sigIsUnchanged(self: *const TranscriptStatCache, io: Io, cur: store.FileStatSig) bool {
        const prev = self.last_stat orelse return false;
        if (!prev.eql(cur)) return false;
        const coarse_ts = (@rem(cur.mtime_ns, std.time.ns_per_s) == 0) or
            (@rem(cur.ctime_ns, std.time.ns_per_s) == 0);
        const window_ns: u96 = if (coarse_ts) std.time.ns_per_s else RACY_CLEAN_WINDOW_NS;
        const now_ns: i96 = Io.Clock.real.now(io).nanoseconds;
        if (@abs(now_ns - cur.mtime_ns) < window_ns) return false;
        if (@abs(now_ns - cur.ctime_ns) < window_ns) return false;
        return true;
    }

    pub fn isUnchanged(self: *const TranscriptStatCache, io: Io, tr_path: []const u8) bool {
        const cur = store.statFileSig(io, tr_path) orelse return false;
        return self.sigIsUnchanged(io, cur);
    }
};

/// Lazily opened persistent append handles for `journal.jsonl`, `blobs.jsonl`, and `requests.jsonl`
/// (zero open/stat/close syscalls per flush; completely unused in `.ephemeral` mode).
pub const SessionLogHandles = struct {
    journal: store.AppendHandle = .{},
    blobs: store.AppendHandle = .{},
    requests: store.AppendHandle = .{},
    warned_journal: bool = false,
    warned_blobs: bool = false,
    warned_requests: bool = false,

    pub fn close(self: *SessionLogHandles, io: Io) void {
        self.journal.close(io);
        self.blobs.close(io);
        self.requests.close(io);
    }

    fn warnOnce(io: Io, warned: *bool, comptime action: []const u8, label: []const u8, err: anyerror) void {
        if (warned.*) return;
        warned.* = true;
        var msg_buf: [128]u8 = undefined;
        const ctx = std.fmt.bufPrint(&msg_buf, action ++ " {s}", .{label}) catch label;
        warnRunner(io, ctx, err);
    }

    fn appendLineToHandle(
        handle: *store.AppendHandle,
        warned: *bool,
        allocator: Allocator,
        io: Io,
        base_dir: []const u8,
        rel_path: []const u8,
        label: []const u8,
        data: []const u8,
    ) void {
        if (data.len == 0 or base_dir.len == 0) return;
        if (handle.file == null) {
            const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_dir, rel_path }) catch |err| {
                warnOnce(io, warned, "failed to allocate", label, err);
                return;
            };
            defer allocator.free(path);
            handle.* = store.AppendHandle.open(io, path) catch |err| {
                warnOnce(io, warned, "failed to open", label, err);
                return;
            };
        }
        handle.append(io, data) catch |err| {
            warnOnce(io, warned, "failed to append", label, err);
        };
    }

    pub fn appendJournal(self: *SessionLogHandles, allocator: Allocator, io: Io, session_dir: []const u8, data: []const u8) void {
        appendLineToHandle(&self.journal, &self.warned_journal, allocator, io, session_dir, "log/journal.jsonl", "log/journal.jsonl", data);
    }

    pub fn appendBlobs(self: *SessionLogHandles, allocator: Allocator, io: Io, trace_dir: []const u8, data: []const u8) void {
        appendLineToHandle(&self.blobs, &self.warned_blobs, allocator, io, trace_dir, "blobs.jsonl", "trace/blobs.jsonl", data);
    }

    pub fn appendRequests(self: *SessionLogHandles, allocator: Allocator, io: Io, trace_dir: []const u8, data: []const u8) void {
        appendLineToHandle(&self.requests, &self.warned_requests, allocator, io, trace_dir, "requests.jsonl", "trace/requests.jsonl", data);
    }
};

pub const SessionDirs = struct {
    out_dir: []u8,
    trace_dir: []u8,

    pub fn deinit(self: *SessionDirs, allocator: Allocator) void {
        allocator.free(self.out_dir);
        allocator.free(self.trace_dir);
    }
};

pub fn ensureSessionDirs(allocator: Allocator, io: Io, session_dir: []const u8) !SessionDirs {
    const log_dir = try std.fmt.allocPrint(allocator, "{s}/log", .{session_dir});
    defer allocator.free(log_dir);
    const out_dir = try std.fmt.allocPrint(allocator, "{s}/log/outputs", .{session_dir});
    errdefer allocator.free(out_dir);
    const state_dir = try std.fmt.allocPrint(allocator, "{s}/.state", .{session_dir});
    defer allocator.free(state_dir);
    const trace_dir = try store.traceDir(allocator, session_dir);
    errdefer allocator.free(trace_dir);

    try store.ensureDir(io, log_dir);
    try store.ensureDir(io, out_dir);
    try store.ensureDir(io, state_dir);
    try store.ensureDir(io, trace_dir);

    return .{
        .out_dir = out_dir,
        .trace_dir = trace_dir,
    };
}

pub const RunnerConfigExtra = struct {
    persist_mode: store.PersistMode = .durable,
    parallel_tools: u8 = 1,
    engine_plugin_path: ?[]const u8 = null,
    engine_config_json: ?[]const u8 = null,
    raw_compaction: ?Value = null,
    /// True when `--provider` stayed on the same wire format (e.g. `openrouter` -> `cerebras`
    /// both using `openai-chat`) but switched endpoint/service preset so `config.json` must persist.
    endpoint_switched: bool = false,
};

pub const LoadedSessionConfig = struct {
    scfg: harness.SessionConfig,
    env_policy: ?core.prompt.EnvPolicy,
    extra: RunnerConfigExtra,
};

pub const ConfigLoadOptions = struct {
    session_dir: []const u8,
    environ_map: ?*const std.process.Environ.Map = null,
    interactive: bool = false,
    steerable: bool = false,
    model_override: ?[]const u8 = null,
    effort_override: ?[]const u8 = null,
    persist_mode_override: ?store.PersistMode = null,
    ws_mode_override: ?harness.WsMode = null,
    shell_mode_override: ?core.prompt.ShellMode = null,
    parallel_tools_override: ?u8 = null,
    speed_override: ?[]const u8 = null,
    service_tier_override: ?[]const u8 = null,
    max_turns_override: ?u64 = null,
    max_cost_override: ?f64 = null,
    bash_timeout_override: ?u32 = null,
    context_window_override: ?u64 = null,
    compaction_mode_override: ?core.compaction.CompactionMode = null,
    compaction_threshold_override: ?u64 = null,
    raw_output_override: ?bool = null,
    engine_plugin_path: ?[]const u8 = null,
    engine_config_json: ?[]const u8 = null,
    provider_override: ?pmod.ProviderKind = null,
    api_base_override: ?[]const u8 = null,
    api_key_env_override: ?[]const u8 = null,
    auth_mode_override: ?harness.AuthMode = null,
    no_stream_override: ?bool = null,
    max_output_tokens_override: ?u64 = null,
    extra_headers_override: ?[]const pmod.Header = null,
};

pub fn clampParallelTools(n: u8) u8 {
    return std.math.clamp(n, 1, MAX_PARALLEL_TOOLS);
}

pub fn clampConfigInt(comptime T: type, val: i64, min_v: T, max_v: T) T {
    if (val <= 0) return min_v;
    const uval: u64 = @intCast(val);
    const clamped = std.math.clamp(uval, @as(u64, min_v), @as(u64, max_v));
    return @intCast(clamped);
}

pub fn resolveUserName(environ_map: ?*const std.process.Environ.Map) []const u8 {
    if (environ_map) |em| {
        if (em.get("USER")) |u| if (u.len > 0) return u;
        if (em.get("LOGNAME")) |u| if (u.len > 0) return u;
    }
    return "root";
}

pub fn resolveCurrentDepth(environ_map: ?*const std.process.Environ.Map) u32 {
    const em = environ_map orelse return 0;
    const raw = em.get("HANDZ_DEPTH") orelse return 0;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return 0;
    return std.fmt.parseInt(u32, trimmed, 10) catch std.math.maxInt(u32);
}

/// Applies session `config.json` onto `cfg`, delegating ALL core `SessionConfig` fields
/// to `core.harness.applySessionConfigJson` and handling only native-runner-specific keys.
pub fn applyConfigFile(
    aa: Allocator,
    cfg: *harness.SessionConfig,
    env_policy: *?core.prompt.EnvPolicy,
    extra: *RunnerConfigExtra,
    v: Value,
) !void {
    if (v != .object) return;

    try harness.applySessionConfigJson(aa, cfg, v);

    if (json_util.getInt(v, "parallel_tools")) |i| {
        extra.parallel_tools = clampConfigInt(u8, i, 1, MAX_PARALLEL_TOOLS);
    }
    if (json_util.getString(v, "persist_mode")) |s| {
        extra.persist_mode = store.PersistMode.fromString(s);
    } else if (cfg.ephemeral) {
        extra.persist_mode = .ephemeral;
    }
    if (json_util.getString(v, "engine_plugin")) |s| {
        if (s.len > 0) extra.engine_plugin_path = try aa.dupe(u8, s);
    }
    if (v.object.get("engine_config")) |ecv| {
        switch (ecv) {
            .string => |s| extra.engine_config_json = try aa.dupe(u8, s),
            .object => {
                extra.engine_config_json = try json_util.stringify(aa, ecv);
            },
            else => {},
        }
    }
    if (v.object.get("compaction")) |cv| {
        // Defer final `model_overrides` resolution until after CLI model/provider overrides are applied.
        extra.raw_compaction = try json_util.clone(aa, cv);
    }

    if (v.object.get("shell_environment_policy")) |epv| {
        if (epv == .object) {
            var ep = core.prompt.EnvPolicy{};
            if (json_util.getString(epv, "inherit")) |inh| {
                if (std.ascii.eqlIgnoreCase(inh, "none"))
                    ep.inherit = .none
                else if (std.ascii.eqlIgnoreCase(inh, "core"))
                    ep.inherit = .core
                else
                    ep.inherit = .all;
            }
            if (json_util.getBool(epv, "ignore_default_excludes")) |b| ep.ignore_default_excludes = b;
            if (json_util.getArray(epv, "exclude")) |arr| {
                var ex: std.ArrayList([]const u8) = .empty;
                for (arr) |x| if (x == .string) try ex.append(aa, try aa.dupe(u8, x.string));
                ep.exclude = ex.items;
            }
            if (json_util.getArray(epv, "include_only")) |arr| {
                var inc: std.ArrayList([]const u8) = .empty;
                for (arr) |x| if (x == .string) try inc.append(aa, try aa.dupe(u8, x.string));
                ep.include_only = inc.items;
            }
            if (epv.object.get("set")) |sv| {
                if (sv == .object) {
                    var sets: std.ArrayList(core.prompt.EnvPair) = .empty;
                    var it = sv.object.iterator();
                    while (it.next()) |e| {
                        if (e.value_ptr.* == .string) {
                            try sets.append(aa, .{
                                .key = try aa.dupe(u8, e.key_ptr.*),
                                .val = try aa.dupe(u8, e.value_ptr.string),
                            });
                        }
                    }
                    ep.set = sets.items;
                }
            }
            env_policy.* = ep;
        }
    }
}

pub fn mergeExtraHeaders(
    ca: Allocator,
    base: []const pmod.Header,
    overrides: []const pmod.Header,
) Allocator.Error![]const pmod.Header {
    if (overrides.len == 0) return base;
    var merged: std.ArrayList(pmod.Header) = .empty;
    try merged.ensureTotalCapacity(ca, base.len + overrides.len);
    for (base) |h| {
        try merged.append(ca, .{
            .name = try ca.dupe(u8, h.name),
            .value = try ca.dupe(u8, h.value),
        });
    }
    for (overrides) |ov| {
        var replaced = false;
        for (merged.items) |*existing| {
            if (std.ascii.eqlIgnoreCase(existing.name, ov.name)) {
                existing.name = try ca.dupe(u8, ov.name);
                existing.value = try ca.dupe(u8, ov.value);
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            try merged.append(ca, .{
                .name = try ca.dupe(u8, ov.name),
                .value = try ca.dupe(u8, ov.value),
            });
        }
    }
    return merged.items;
}

/// Re-resolves `compaction` settings (including `model_overrides`) for `scfg`'s effective
/// `(provider, model)` and applies CLI mode/threshold overrides on top.
pub fn resolveCompactionSettings(
    io: Io,
    scfg: *harness.SessionConfig,
    raw_compaction: ?Value,
    mode_override: ?core.compaction.CompactionMode,
    threshold_override: ?u64,
) void {
    if (raw_compaction) |cv| {
        if (core.compaction.parseSettings(cv, scfg.provider.toString(), scfg.model)) |cs| {
            scfg.compaction = cs;
        } else |err| {
            warnRunner(io, "ignoring invalid compaction settings in config.json", err);
            scfg.compaction = .{};
        }
    } else {
        scfg.compaction = .{};
    }
    if (mode_override) |cm| {
        scfg.compaction.mode = cm;
        scfg.compaction.enabled = (cm != .off);
    }
    if (threshold_override) |ct| {
        if (ct > 0) scfg.compaction.threshold_tokens = ct;
    }
}

pub fn loadSessionConfig(ca: Allocator, io: Io, opts: ConfigLoadOptions) !LoadedSessionConfig {
    const tr_path = try std.fmt.allocPrint(ca, "{s}/transcript.json", .{opts.session_dir});
    var scfg = harness.SessionConfig{
        .interactive = opts.interactive,
        .steerable = opts.steerable,
        .transcript_path = tr_path,
        .user_name = resolveUserName(opts.environ_map),
    };

    var env_policy: ?core.prompt.EnvPolicy = null;
    var extra: RunnerConfigExtra = .{};
    const cfg_path = try std.fmt.allocPrint(ca, "{s}/config.json", .{opts.session_dir});
    if (store.readFileAllocAuto(ca, io, cfg_path, 4 * 1024 * 1024)) |cfg_raw| {
        if (json_util.parseLeaky(ca, cfg_raw)) |v| {
            try applyConfigFile(ca, &scfg, &env_policy, &extra, v);
        } else |err| {
            warnRunner(io, "failed to parse session config.json", err);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => warnRunner(io, "failed to read session config.json", err),
    }

    // Runtime execution options always own interactive/steerable/transcript_path.
    scfg.interactive = opts.interactive;
    scfg.steerable = opts.steerable;
    scfg.transcript_path = tr_path;

    const provider_switching = opts.provider_override != null and opts.provider_override.? != scfg.provider;

    if (opts.effort_override) |e| scfg.reasoning_effort = try ca.dupe(u8, e);
    if (opts.ws_mode_override) |wm| scfg.ws_mode = wm;
    if (opts.shell_mode_override) |sm| scfg.shell_mode = sm;
    if (opts.speed_override) |sp| scfg.speed = try ca.dupe(u8, sp);
    if (opts.service_tier_override) |st| scfg.service_tier = try ca.dupe(u8, st);
    if (opts.parallel_tools_override) |pt| extra.parallel_tools = clampParallelTools(pt);
    if (opts.engine_plugin_path) |ep| {
        if (ep.len > 0) extra.engine_plugin_path = try ca.dupe(u8, ep);
    }
    if (opts.engine_config_json) |ec| extra.engine_config_json = try ca.dupe(u8, ec);
    if (opts.persist_mode_override) |pm| extra.persist_mode = pm;
    if (opts.max_turns_override) |mt| {
        scfg.max_turns = if (mt > 0) mt else null;
        scfg.max_turns_explicit = true;
    }
    if (opts.max_cost_override) |mc| {
        if (std.math.isFinite(mc) and mc > 0.0) scfg.max_cost_usd = mc;
    }
    if (opts.bash_timeout_override) |bt| {
        scfg.bash_timeout_s = std.math.clamp(bt, 1, 86_400);
    }
    if (opts.context_window_override) |cw| {
        if (cw > 0) scfg.context_window = cw;
    }
    if (opts.raw_output_override) |ro| {
        scfg.raw_output = ro;
    }
    if (opts.no_stream_override) |ns| {
        scfg.stream = !ns;
    }
    if (opts.max_output_tokens_override) |mot| {
        if (mot > 0) scfg.max_output_tokens = mot;
    }
    if (opts.extra_headers_override) |hdrs| {
        scfg.extra_headers = try mergeExtraHeaders(ca, scfg.extra_headers, hdrs);
    }

    // When staying on the same provider, apply model/endpoint/auth overrides immediately.
    // When switching providers, defer them to `Session.switchApi` in `runSession` so the
    // prior transcript is loaded in its original provider format before conversion.
    if (!provider_switching) {
        if (opts.provider_override != null) {
            if (opts.api_base_override) |ab| {
                const old_clean = std.mem.trimEnd(u8, scfg.effectiveApiBase(), "/");
                const new_clean = std.mem.trimEnd(u8, ab, "/");
                if (!std.ascii.eqlIgnoreCase(old_clean, new_clean)) {
                    extra.endpoint_switched = true;
                }
            }
        }
        if (opts.model_override) |m| scfg.model = try ca.dupe(u8, m);
        if (opts.api_base_override) |ab| scfg.api_base = try ca.dupe(u8, ab);
        if (opts.api_key_env_override) |ake| {
            scfg.api_key_env = if (ake.len > 0) try ca.dupe(u8, ake) else null;
        }
        if (opts.auth_mode_override) |am| scfg.auth_mode = am;
    }

    // Resolve `compaction` AFTER model/provider overrides so `model_overrides` matches the effective model.
    resolveCompactionSettings(
        io,
        &scfg,
        extra.raw_compaction,
        opts.compaction_mode_override,
        opts.compaction_threshold_override,
    );

    scfg.ephemeral = (extra.persist_mode == .ephemeral);
    if (extra.persist_mode == .ephemeral) {
        scfg.log_dir = null;
    } else if (scfg.log_dir == null) {
        scfg.log_dir = try std.fmt.allocPrint(ca, "{s}/log", .{opts.session_dir});
    }
    if (scfg.context_window == null) {
        scfg.context_window = core.meter.lookupContextWindowForHost(scfg.effectiveApiBase(), scfg.model);
    }

    const prompt_path = try std.fmt.allocPrint(ca, "{s}/prompt.md", .{opts.session_dir});
    if (store.readFileAllocAuto(ca, io, prompt_path, 1024 * 1024)) |p_raw| {
        scfg.prompt_template = p_raw;
    } else |_| {}

    return .{
        .scfg = scfg,
        .env_policy = env_policy,
        .extra = extra,
    };
}

/// Updates `provider`, `model`, `api_base`, `api_key_env`, and `auth` (plus `auth_mode` if
/// already present) inside `<session_dir>/config.json` atomically while preserving unrelated keys.
pub fn persistSwitchedSessionConfig(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    scfg: *const harness.SessionConfig,
    persist_mode: store.PersistMode,
) !void {
    if (persist_mode == .ephemeral) return;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const cfg_path = try std.fmt.allocPrint(aa, "{s}/config.json", .{session_dir});
    var obj: json_util.ObjectMap = .empty;
    if (store.readFileAllocAuto(aa, io, cfg_path, 4 * 1024 * 1024)) |raw| {
        if (json_util.parseLeaky(aa, raw)) |v| {
            if (v == .object) obj = v.object;
        } else |err| {
            warnRunner(io, "failed to parse existing config.json during provider switch", err);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => warnRunner(io, "failed to read existing config.json during provider switch", err),
    }

    try json_util.putString(aa, &obj, "provider", scfg.provider.toString());
    try json_util.putString(aa, &obj, "model", scfg.model);
    try json_util.putString(aa, &obj, "api_base", scfg.effectiveApiBase());
    if (scfg.api_key_env) |ake| {
        try json_util.putString(aa, &obj, "api_key_env", ake);
    } else {
        try json_util.putValue(aa, &obj, "api_key_env", .null);
    }
    try json_util.putString(aa, &obj, "auth", scfg.auth_mode.toString());
    if (obj.contains("auth_mode")) {
        try json_util.putString(aa, &obj, "auth_mode", scfg.auth_mode.toString());
    }
    if (scfg.speed) |sp| {
        try json_util.putString(aa, &obj, "speed", sp);
    } else {
        _ = obj.swapRemove("speed");
    }
    if (scfg.service_tier) |st| {
        try json_util.putString(aa, &obj, "service_tier", st);
    } else {
        _ = obj.swapRemove("service_tier");
    }

    const pretty = try json_util.stringifyPretty(aa, Value{ .object = obj });
    const content = try std.fmt.allocPrint(aa, "{s}\n", .{pretty});
    try store.writeFileAtomicOpts(allocator, io, cfg_path, content, false, persist_mode == .durable);
}

/// Persists `<session_dir>/prompt.md` atomically after a provider switch.
pub fn persistPromptFile(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    rendered_prompt: []const u8,
    progress_updates: bool,
    persist_mode: store.PersistMode,
) !void {
    if (persist_mode == .ephemeral) return;

    const prompt_path = try std.fmt.allocPrint(allocator, "{s}/prompt.md", .{session_dir});
    defer allocator.free(prompt_path);

    // Avoid duplicating `PROGRESS_PROMPT` when the updated `prompt.md` is reloaded on subsequent resumes.
    const to_write = if (progress_updates and std.mem.endsWith(u8, rendered_prompt, core.prompt.PROGRESS_PROMPT))
        rendered_prompt[0 .. rendered_prompt.len - core.prompt.PROGRESS_PROMPT.len]
    else
        rendered_prompt;
    try store.writeFileAtomicOpts(allocator, io, prompt_path, to_write, false, persist_mode == .durable);
}

pub fn drainPendingAttachmentsToSession(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    sess: *harness.Session,
) !void {
    const pending = store.drainPendingAttachments(allocator, io, session_dir) catch |err| {
        warnRunner(io, "failed to drain pending attachments", err);
        return;
    };
    defer {
        for (pending) |*att| att.deinit(allocator);
        allocator.free(pending);
    }
    for (pending) |att| {
        try sess.queueAttachedImage(att.blob_path, att.orig_path);
    }
}

fn processJournalLineForRehydrate(
    allocator: Allocator,
    raw_line: []const u8,
    sess: *harness.Session,
) !void {
    const line = std.mem.trim(u8, raw_line, " \t\r");
    if (line.len == 0) return;
    if (std.mem.indexOf(u8, line, "\"tool_result\"") == null) return;

    var parsed = json_util.parse(allocator, line) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;

    const kind = json_util.getString(parsed.value, "kind") orelse return;
    if (!std.mem.eql(u8, kind, "tool_result")) return;

    const call_id = json_util.getString(parsed.value, "call_id") orelse return;
    const out_path = json_util.getString(parsed.value, "output") orelse return;
    if (call_id.len == 0 or out_path.len == 0) return;

    try sess.registerToolOutputPath(call_id, out_path);
}

pub fn rehydrateToolOutputPaths(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    sess: *harness.Session,
) !void {
    const jpath = try std.fmt.allocPrint(allocator, "{s}/log/journal.jsonl", .{session_dir});
    defer allocator.free(jpath);

    const f = store.openFileAuto(io, jpath, .{ .mode = .read_only }) catch return;
    defer f.close(io);

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);
    var skip_oversized = false;

    var chunk: [REHYDRATE_CHUNK_BYTES]u8 = undefined;
    while (true) {
        var slices = [_][]u8{&chunk};
        const n = f.readStreaming(io, &slices) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return,
        };
        if (n == 0) break;

        var pos: usize = 0;
        while (pos < n) {
            if (std.mem.indexOfScalarPos(u8, chunk[0..n], pos, '\n')) |nl| {
                const seg = chunk[pos..nl];
                if (skip_oversized) {
                    skip_oversized = false;
                    line_buf.clearRetainingCapacity();
                } else if (line_buf.items.len == 0) {
                    if (seg.len <= REHYDRATE_MAX_LINE_BYTES) {
                        try processJournalLineForRehydrate(allocator, seg, sess);
                    }
                } else if (seg.len <= REHYDRATE_MAX_LINE_BYTES - line_buf.items.len) {
                    try line_buf.appendSlice(allocator, seg);
                    try processJournalLineForRehydrate(allocator, line_buf.items, sess);
                    line_buf.clearRetainingCapacity();
                } else {
                    line_buf.clearRetainingCapacity();
                }
                pos = nl + 1;
            } else {
                const seg = chunk[pos..n];
                if (!skip_oversized) {
                    if (seg.len <= REHYDRATE_MAX_LINE_BYTES - line_buf.items.len) {
                        try line_buf.appendSlice(allocator, seg);
                    } else {
                        line_buf.clearRetainingCapacity();
                        skip_oversized = true;
                    }
                }
                pos = n;
            }
        }
    }

    if (!skip_oversized and line_buf.items.len > 0) {
        try processJournalLineForRehydrate(allocator, line_buf.items, sess);
    }
}

pub fn loadPriorMetaAndSessionId(
    ca: Allocator,
    io: Io,
    session_dir: []const u8,
    persist_mode: store.PersistMode,
    scfg: *harness.SessionConfig,
) !?Value {
    var prior_meta: ?Value = null;
    if (persist_mode != .ephemeral) {
        const meta_path = try std.fmt.allocPrint(ca, "{s}/.state/meta.json", .{session_dir});
        if (store.readFileAllocAuto(ca, io, meta_path, 1024 * 1024)) |m_raw| {
            if (json_util.parseLeaky(ca, m_raw)) |mv| {
                if (mv == .object) prior_meta = mv;
            } else |err| {
                warnRunner(io, "failed to parse .state/meta.json", err);
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => warnRunner(io, "failed to read .state/meta.json", err),
        }
    }

    if (prior_meta) |pm| {
        if (json_util.getString(pm, "session_id")) |sid| {
            if (sid.len > 0) {
                scfg.session_id = sid;
                return prior_meta;
            }
        }
    }
    const fresh = store.generateUuidHex32(io);
    scfg.session_id = try ca.dupe(u8, &fresh);
    return prior_meta;
}

pub fn loadExistingCalltrace(allocator: Allocator, io: Io, trace_dir: []const u8, sess: *harness.Session) !void {
    const blobs_path = try std.fmt.allocPrint(allocator, "{s}/blobs.jsonl", .{trace_dir});
    defer allocator.free(blobs_path);
    const reqs_path = try std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{trace_dir});
    defer allocator.free(reqs_path);
    const b_raw = store.readFileAllocAuto(allocator, io, blobs_path, 64 * 1024 * 1024) catch null;
    defer if (b_raw) |b| allocator.free(b);
    const r_raw = store.readFileAllocAuto(allocator, io, reqs_path, 64 * 1024 * 1024) catch null;
    defer if (r_raw) |r| allocator.free(r);
    if (b_raw != null or r_raw != null) {
        try sess.trace.loadExisting(b_raw orelse "", r_raw orelse "");
    }
}

pub fn checkTranscriptEdit(
    allocator: Allocator,
    io: Io,
    tr_path: []const u8,
    sess: *harness.Session,
    persist_mode: store.PersistMode,
    stat_cache: *TranscriptStatCache,
) !bool {
    return checkTranscriptEditWithTrust(allocator, io, tr_path, sess, persist_mode, stat_cache, false);
}

/// Checks whether `transcript.json` changed on disk. When `trust_recent_write` is `true`
/// (transitioning directly from our own atomic `persistSessionFiles` write into `.before_call`
/// with no intervening tool execution or idle wait), an exact `statFileSig` match skips reading
/// `transcript.json` back and recomputing SHA-256 even within `RACY_CLEAN_WINDOW_NS`.
pub fn checkTranscriptEditWithTrust(
    allocator: Allocator,
    io: Io,
    tr_path: []const u8,
    sess: *harness.Session,
    persist_mode: store.PersistMode,
    stat_cache: *TranscriptStatCache,
    trust_recent_write: bool,
) !bool {
    const now = store.nowMs(io);
    if (persist_mode == .ephemeral) {
        try sess.feedTranscriptUnchanged(now);
        return true;
    }
    if (stat_cache.last_stat != null) {
        if (store.statFileSig(io, tr_path)) |c| {
            const unchanged = if (trust_recent_write)
                stat_cache.sigMatchesExact(c)
            else
                stat_cache.sigIsUnchanged(io, c);
            if (unchanged) {
                try sess.feedTranscriptUnchanged(now);
                return true;
            }
        }
    }
    const disk_res: ?store.FileBytesWithStat = store.readFileWithStatSig(allocator, io, tr_path, 64 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (disk_res) |r| allocator.free(r.bytes);
    const disk_bytes: ?[]const u8 = if (disk_res) |r| r.bytes else null;
    try sess.feedTranscriptDisk(disk_bytes, now);
    stat_cache.updateSig(if (disk_res) |r| r.stat else null);
    return false;
}

pub fn persistSessionFiles(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    sess: *harness.Session,
    persist_state: *PersistState,
    save_transcript: bool,
    save_last_good: bool,
    save_meta: bool,
    persist_mode: store.PersistMode,
    is_final: bool,
    stat_cache: ?*TranscriptStatCache,
) !void {
    if (persist_mode == .ephemeral) return;
    const do_fsync = (persist_mode == .durable) and is_final;

    if (save_transcript) {
        const raw = try sess.transcript.serialize(allocator);
        defer allocator.free(raw);
        const tr_path = try std.fmt.allocPrint(allocator, "{s}/transcript.json", .{session_dir});
        defer allocator.free(tr_path);
        const written_sig = try store.writeFileAtomicWithStat(allocator, io, tr_path, raw, false, do_fsync);
        if (stat_cache) |sc| sc.updateSig(written_sig);
        try sess.transcript.markSaved(raw, save_last_good);

        if (sess.meta.transcript_edits != persist_state.last_seen_transcript_edits or
            sess.transcript.hasPendingEdit() or
            sess.transcript.prefix_generation != persist_state.last_seen_prefix_gen)
        {
            persist_state.needs_last_good_flush = true;
            persist_state.last_seen_transcript_edits = sess.meta.transcript_edits;
            persist_state.last_seen_prefix_gen = sess.transcript.prefix_generation;
        }

        // Reuse `sess.transcript.saved_sha` (zero redundant SHA-256) and write
        // `.state/transcript.last_good.json` lazily (initial persist, after edit/compaction/rollback,
        // or final persist) to eliminate the 2nd atomic disk write on clean mid-turn persists.
        if (save_last_good and !sess.transcript.hasPendingEdit()) {
            const sha = sess.transcript.saved_sha;
            const sha_changed = !persist_state.has_last_good_sha or !std.mem.eql(u8, &persist_state.last_good_sha, &sha);
            if (!sha_changed) {
                persist_state.needs_last_good_flush = false;
            } else if (!persist_state.has_last_good_sha or is_final or persist_state.needs_last_good_flush) {
                const lg_path = try std.fmt.allocPrint(allocator, "{s}/.state/transcript.last_good.json", .{session_dir});
                defer allocator.free(lg_path);
                try store.writeFileAtomicOpts(allocator, io, lg_path, raw, false, do_fsync);
                persist_state.last_good_sha = sha;
                persist_state.has_last_good_sha = true;
                persist_state.needs_last_good_flush = false;
            }
        }
    }
    if (save_meta) {
        const meta_json = try sess.serializeMetaJson(allocator, store.nowMs(io));
        defer allocator.free(meta_json);
        const meta_path = try std.fmt.allocPrint(allocator, "{s}/.state/meta.json", .{session_dir});
        defer allocator.free(meta_path);
        try store.writeFileAtomicOpts(allocator, io, meta_path, meta_json, false, do_fsync);
    }
}

pub fn flushEventsAndLogs(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    trace_dir: []const u8,
    sess: *harness.Session,
    sink: ?EventSink,
    persist_mode: store.PersistMode,
    log_handles: ?*SessionLogHandles,
) !void {
    if (sess.pending_events.items.len > 0) {
        for (sess.pending_events.items) |*ev| {
            if (sink) |s| s.emit(ev);
        }
        sess.clearEvents();
    }
    if (persist_mode == .ephemeral) {
        sess.clearJournal();
        sess.trace.clearPending();
        return;
    }
    if (sess.pending_journal.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.pending_journal.items) |line| try buf.appendSlice(allocator, line);
        if (log_handles) |lh| {
            lh.appendJournal(allocator, io, session_dir, buf.items);
        } else {
            const jpath = try std.fmt.allocPrint(allocator, "{s}/log/journal.jsonl", .{session_dir});
            defer allocator.free(jpath);
            store.appendFile(io, jpath, buf.items) catch |err| {
                warnRunner(io, "failed to append log/journal.jsonl", err);
            };
        }
        sess.clearJournal();
    }
    if (sess.trace.pending_blobs.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.trace.pending_blobs.items) |line| try buf.appendSlice(allocator, line);
        if (log_handles) |lh| {
            lh.appendBlobs(allocator, io, trace_dir, buf.items);
        } else if (trace_dir.len > 0) {
            const bpath = try std.fmt.allocPrint(allocator, "{s}/blobs.jsonl", .{trace_dir});
            defer allocator.free(bpath);
            store.appendFile(io, bpath, buf.items) catch |err| {
                warnRunner(io, "failed to append trace/blobs.jsonl", err);
            };
        }
    }
    if (sess.trace.pending_requests.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.trace.pending_requests.items) |line| try buf.appendSlice(allocator, line);
        if (log_handles) |lh| {
            lh.appendRequests(allocator, io, trace_dir, buf.items);
        } else if (trace_dir.len > 0) {
            const rpath = try std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{trace_dir});
            defer allocator.free(rpath);
            store.appendFile(io, rpath, buf.items) catch |err| {
                warnRunner(io, "failed to append trace/requests.jsonl", err);
            };
        }
    }
    sess.trace.clearPending();
}

pub fn loadPriorState(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    prior_meta: ?Value,
    sess: *harness.Session,
    stat_cache: ?*TranscriptStatCache,
) !bool {
    const pm = prior_meta orelse return false;
    if (json_util.getInt(pm, "turn")) |v| sess.meta.turn = @intCast(@max(0, v));
    if (json_util.getFloat(pm, "t0")) |v| {
        const ms = v * 1000.0;
        if (std.math.isFinite(ms) and
            ms >= @as(f64, @floatFromInt(std.math.minInt(i64))) and
            ms < @as(f64, @floatFromInt(std.math.maxInt(i64))))
        {
            sess.meta.t0_ms = @intFromFloat(ms);
        }
    }
    if (json_util.getInt(pm, "model_calls")) |v| sess.meta.model_calls = @intCast(@max(0, v));
    if (json_util.getInt(pm, "input_tokens")) |v| sess.meta.input_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "cached_tokens")) |v| sess.meta.cached_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "cache_write_tokens")) |v| sess.meta.cache_write_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "output_tokens")) |v| sess.meta.output_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "reasoning_tokens")) |v| sess.meta.reasoning_tokens = @intCast(@max(0, v));
    if (json_util.getFloat(pm, "cost_usd")) |v| sess.meta.cost_usd = v;
    if (json_util.getBool(pm, "cost_known")) |v| sess.meta.cost_known = v;
    if (json_util.getInt(pm, "last_context_tokens")) |v| sess.meta.last_context_tokens = @intCast(@max(0, v));
    if (json_util.getInt(pm, "last_cached_tokens")) |v| {
        if (v >= 0) sess.meta.last_cached_tokens = @intCast(v);
    }
    if (json_util.getFloat(pm, "model_latency_s")) |v| sess.meta.model_latency_s = v;
    if (json_util.getInt(pm, "throttle_waits")) |v| sess.meta.throttle_waits = @intCast(@max(0, v));
    if (json_util.getFloat(pm, "throttle_wait_s")) |v| sess.meta.throttle_wait_s = v;
    if (json_util.getInt(pm, "tool_calls")) |v| sess.meta.tool_calls = @intCast(@max(0, v));
    if (json_util.getInt(pm, "bash_calls")) |v| sess.meta.bash_calls = @intCast(@max(0, v));
    if (json_util.getInt(pm, "transcript_edits")) |v| sess.meta.transcript_edits = @intCast(@max(0, v));
    if (json_util.getBool(pm, "transcript_edit_pending")) |v| sess.transcript.edited_pending = v;

    const tr_path = try std.fmt.allocPrint(allocator, "{s}/transcript.json", .{session_dir});
    defer allocator.free(tr_path);
    const lg_path = try std.fmt.allocPrint(allocator, "{s}/.state/transcript.last_good.json", .{session_dir});
    defer allocator.free(lg_path);

    if (store.readFileAllocAuto(allocator, io, lg_path, 64 * 1024 * 1024)) |lg_raw| {
        if (lg_raw.len > 0) {
            sess.transcript.last_good_json = lg_raw;
        } else {
            allocator.free(lg_raw);
        }
    } else |_| {}

    if (store.readFileWithStatSig(allocator, io, tr_path, 64 * 1024 * 1024)) |read_res| {
        defer allocator.free(read_res.bytes);
        if (json_util.parse(allocator, read_res.bytes)) |p_val| {
            var p = p_val;
            defer p.deinit();
            if (p.value == .object) {
                if (json_util.getArray(p.value, "items")) |arr| {
                    try sess.transcript.replaceItemsClone(arr);
                    try sess.transcript.markSaved(read_res.bytes, false);
                    if (stat_cache) |sc| sc.updateSig(read_res.stat);
                    return true;
                }
            }
        } else |_| {
            _ = try sess.transcript.revertToLastGood();
        }
    } else |_| {}
    return true;
}

pub fn writeResultMarkdown(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    status: harness.SessionStatus,
    summary: []const u8,
    persist_mode: store.PersistMode,
) void {
    if (persist_mode == .ephemeral) return;
    const res_path = std.fmt.allocPrint(allocator, "{s}/log/result.md", .{session_dir}) catch |err| {
        warnRunner(io, "failed to allocate log/result.md path", err);
        return;
    };
    defer allocator.free(res_path);
    const res_md = std.fmt.allocPrint(allocator, "# {s}\n\n{s}\n", .{ status.toString(), summary }) catch |err| {
        warnRunner(io, "failed to format log/result.md", err);
        return;
    };
    defer allocator.free(res_md);
    store.writeFileAtomicOpts(allocator, io, res_path, res_md, false, persist_mode == .durable) catch |err| {
        warnRunner(io, "failed to write log/result.md", err);
    };
}
