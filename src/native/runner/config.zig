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
pub const CALLTRACE_MAX_LINE_BYTES: usize = 64 * 1024 * 1024;

pub fn warnRunner(io: Io, context: []const u8, err: anyerror) void {
    var buf: [256]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(.stderr(), io, &buf);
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
    /// True only when `.state/transcript.last_good.json` on disk has been synced with
    /// `SyncMode.full` (or loaded from pre-existing durable storage).
    last_good_synced: bool = false,
    /// Set when an external edit, compaction, or rollback occurred since the last on-disk
    /// `.state/transcript.last_good.json` write so the next clean persist flushes it promptly.
    needs_last_good_flush: bool = false,
    last_seen_transcript_edits: u64 = 0,
    last_seen_bulk_edit_gen: u64 = 0,

    pub fn initFromTranscript(tr: *const core.transcript.Transcript) PersistState {
        var ps: PersistState = .{
            .last_seen_bulk_edit_gen = tr.bulk_edit_generation,
        };
        if (tr.last_good_json) |lg| {
            ps.last_good_sha = json_util.sha256Hex(lg);
            ps.has_last_good_sha = true;
            ps.last_good_synced = true;
        }
        return ps;
    }
};

pub fn statSigIsRacyClean(io: Io, cur: store.FileStatSig) bool {
    const coarse_ts = (@rem(cur.mtime_ns, std.time.ns_per_s) == 0) or
        (@rem(cur.ctime_ns, std.time.ns_per_s) == 0);
    const window_ns: u96 = if (coarse_ts) std.time.ns_per_s else RACY_CLEAN_WINDOW_NS;
    const now_ns: i96 = Io.Clock.real.now(io).nanoseconds;
    if (@abs(now_ns - cur.mtime_ns) < window_ns) return false;
    if (@abs(now_ns - cur.ctime_ns) < window_ns) return false;
    return true;
}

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
        return statSigIsRacyClean(io, cur);
    }

    pub fn isUnchanged(self: *const TranscriptStatCache, io: Io, tr_path: []const u8) bool {
        const cur = store.statFileSig(io, tr_path) orelse return false;
        return self.sigIsUnchanged(io, cur);
    }
};

fn fileNeedsLeadingNewline(io: Io, path: []const u8) bool {
    const f = store.openFileAuto(io, path, .{ .mode = .read_only }) catch return false;
    defer f.close(io);
    const st = f.stat(io) catch return false;
    if (st.size == 0) return false;
    var last_byte: [1]u8 = undefined;
    const n = f.readPositionalAll(io, &last_byte, st.size - 1) catch return false;
    return n == 1 and last_byte[0] != '\n';
}

/// Lazily opened persistent append handles for `journal.jsonl`, `blobs.jsonl`, and `requests.jsonl`
/// (zero open/stat/close syscalls per flush; completely unused in `.ephemeral` mode).
/// Guards against torn previous tails by inserting a leading `\n` when an existing non-empty
/// JSONL file does not end with `\n` on open.
pub const SessionLogHandles = struct {
    journal: store.AppendHandle = .{},
    blobs: store.AppendHandle = .{},
    requests: store.AppendHandle = .{},
    warned_journal: bool = false,
    warned_blobs: bool = false,
    warned_requests: bool = false,
    needs_nl_journal: bool = false,
    needs_nl_blobs: bool = false,
    needs_nl_requests: bool = false,

    pub fn close(self: *SessionLogHandles, io: Io) void {
        self.journal.close(io);
        self.blobs.close(io);
        self.requests.close(io);
        self.needs_nl_journal = false;
        self.needs_nl_blobs = false;
        self.needs_nl_requests = false;
    }

    pub fn sync(self: *SessionLogHandles, io: Io) !void {
        try self.journal.sync(io);
        try self.blobs.sync(io);
        try self.requests.sync(io);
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
        needs_nl: *bool,
        allocator: Allocator,
        io: Io,
        base_dir: []const u8,
        rel_path: []const u8,
        label: []const u8,
        data: []const u8,
    ) bool {
        if (data.len == 0 or base_dir.len == 0) return true;
        if (handle.file == null) {
            const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_dir, rel_path }) catch |err| {
                warnOnce(io, warned, "failed to allocate", label, err);
                return false;
            };
            defer allocator.free(path);
            const need_nl = fileNeedsLeadingNewline(io, path);
            handle.* = store.AppendHandle.open(io, path) catch |err| {
                warnOnce(io, warned, "failed to open", label, err);
                return false;
            };
            needs_nl.* = need_nl;
        }
        if (needs_nl.*) {
            if (data[0] != '\n') {
                handle.append(io, "\n") catch |err| {
                    handle.close(io);
                    warnOnce(io, warned, "failed to append", label, err);
                    return false;
                };
            }
            needs_nl.* = false;
        }
        handle.append(io, data) catch |err| {
            // Close on failure so a subsequent retry reopens and checks for a torn partial line.
            handle.close(io);
            needs_nl.* = false;
            warnOnce(io, warned, "failed to append", label, err);
            return false;
        };
        warned.* = false;
        return true;
    }

    pub fn appendJournal(self: *SessionLogHandles, allocator: Allocator, io: Io, session_dir: []const u8, data: []const u8) bool {
        return appendLineToHandle(&self.journal, &self.warned_journal, &self.needs_nl_journal, allocator, io, session_dir, "log/journal.jsonl", "log/journal.jsonl", data);
    }

    pub fn appendBlobs(self: *SessionLogHandles, allocator: Allocator, io: Io, trace_dir: []const u8, data: []const u8) bool {
        return appendLineToHandle(&self.blobs, &self.warned_blobs, &self.needs_nl_blobs, allocator, io, trace_dir, "blobs.jsonl", "trace/blobs.jsonl", data);
    }

    pub fn appendRequests(self: *SessionLogHandles, allocator: Allocator, io: Io, trace_dir: []const u8, data: []const u8) bool {
        return appendLineToHandle(&self.requests, &self.warned_requests, &self.needs_nl_requests, allocator, io, trace_dir, "requests.jsonl", "trace/requests.jsonl", data);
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
    /// Unmodified `config.json` baseline (before per-turn CLI overrides), used by `WarmSession`
    /// to restore defaults cleanly when a subsequent turn omits an override.
    base_scfg: harness.SessionConfig = .{},
    base_parallel_tools: u8 = 1,
    base_persist_mode: store.PersistMode = .durable,
    env_policy: ?core.prompt.EnvPolicy,
    extra: RunnerConfigExtra,
    has_config_file: bool = false,
    config_stat: ?store.FileStatSig = null,
    config_sha: [32]u8 = @splat(0),
    has_prompt_file: bool = false,
    prompt_stat: ?store.FileStatSig = null,
    prompt_sha: [32]u8 = @splat(0),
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
    stream_override: ?bool = null,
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

/// Non-authoritative pre-lock peek used solely to decide whether to skip `SessionLock` for
/// explicitly `.ephemeral` sessions. Always returns `false` on missing, unreadable, or corrupt
/// `config.json` so the authoritative `loadSessionConfig` under `SessionLock` fails closed.
pub fn peekConfigIsEphemeral(allocator: Allocator, io: Io, session_dir: []const u8) bool {
    const cfg_path = std.fmt.allocPrint(allocator, "{s}/config.json", .{session_dir}) catch return false;
    defer allocator.free(cfg_path);
    const raw = store.readFileAllocAuto(allocator, io, cfg_path, 4 * 1024 * 1024) catch return false;
    defer allocator.free(raw);
    var parsed = json_util.parse(allocator, raw) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    if (json_util.getString(parsed.value, "persist_mode")) |s| {
        return store.PersistMode.fromString(s) == .ephemeral;
    }
    return json_util.getBool(parsed.value, "ephemeral") orelse false;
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
    if (v != .object) return error.InvalidSessionConfig;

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
        if (s.len > 0) {
            extra.engine_plugin_path = try aa.dupe(u8, s);
            cfg.is_engine_plugin = true;
        }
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
        // Defer final `model_overrides` resolution until after CLI model overrides are applied.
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
        .user_name = try ca.dupe(u8, resolveUserName(opts.environ_map)),
    };

    var env_policy: ?core.prompt.EnvPolicy = null;
    var extra: RunnerConfigExtra = .{};
    var has_config_file = false;
    var config_stat: ?store.FileStatSig = null;
    var config_sha: [32]u8 = @splat(0);

    const cfg_path = try std.fmt.allocPrint(ca, "{s}/config.json", .{opts.session_dir});
    if (store.readFileWithStatSig(ca, io, cfg_path, 4 * 1024 * 1024)) |cfg_res| {
        has_config_file = true;
        config_stat = cfg_res.stat;
        config_sha = json_util.sha256Bytes(cfg_res.bytes);
        const v = json_util.parseLeaky(ca, cfg_res.bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSessionConfig,
        };
        if (v != .object) return error.InvalidSessionConfig;
        try applyConfigFile(ca, &scfg, &env_policy, &extra, v);
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.StreamTooLong => return error.InvalidSessionConfig,
        else => return err,
    }

    // Runtime execution options always own interactive/steerable/transcript_path.
    scfg.interactive = opts.interactive;
    scfg.steerable = opts.steerable;
    scfg.transcript_path = tr_path;

    // Cross-provider resume is unsupported; fail closed if resuming an existing session with a different provider.
    if (has_config_file) {
        if (opts.provider_override) |po| {
            if (po != scfg.provider) return error.ProviderSwitchNotSupported;
        }
    } else if (opts.provider_override) |po| {
        scfg.provider = po;
    }

    // Snapshot unmodified config.json baseline before per-turn CLI / env overrides.
    const base_scfg = scfg;
    const base_parallel_tools = extra.parallel_tools;
    const base_persist_mode = extra.persist_mode;

    if (opts.environ_map) |em| {
        if (em.get("HANDZ_GROK_CLIENT_VERSION")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) scfg.grok_client_version = trimmed;
        }
    }

    if (has_config_file and opts.provider_override != null) {
        if (opts.api_base_override) |ab| {
            const old_clean = std.mem.trimEnd(u8, scfg.effectiveApiBase(), "/");
            const new_clean = std.mem.trimEnd(u8, ab, "/");
            if (!std.ascii.eqlIgnoreCase(old_clean, new_clean)) {
                extra.endpoint_switched = true;
            }
        }
        if (opts.auth_mode_override) |am| {
            if (am != scfg.auth_mode) extra.endpoint_switched = true;
        }
        if (opts.api_key_env_override) |ake| {
            const want_env: ?[]const u8 = if (ake.len > 0) ake else null;
            const changed = if (scfg.api_key_env) |old_env|
                (if (want_env) |w| !std.mem.eql(u8, old_env, w) else true)
            else
                want_env != null;
            if (changed) extra.endpoint_switched = true;
        }
    }

    if (opts.model_override) |m| scfg.model = try ca.dupe(u8, m);
    if (opts.api_base_override) |ab| scfg.api_base = try ca.dupe(u8, ab);
    if (opts.api_key_env_override) |ake| {
        scfg.api_key_env = if (ake.len > 0) try ca.dupe(u8, ake) else null;
    }
    if (opts.auth_mode_override) |am| scfg.auth_mode = am;
    if (opts.effort_override) |e| scfg.reasoning_effort = try ca.dupe(u8, e);
    if (opts.ws_mode_override) |wm| scfg.ws_mode = wm;
    if (opts.shell_mode_override) |sm| scfg.shell_mode = sm;
    if (opts.speed_override) |sp| scfg.speed = try ca.dupe(u8, sp);
    if (opts.service_tier_override) |st| scfg.service_tier = try ca.dupe(u8, st);
    if (opts.parallel_tools_override) |pt| extra.parallel_tools = clampParallelTools(pt);
    if (opts.engine_plugin_path) |ep| {
        if (ep.len > 0) {
            extra.engine_plugin_path = try ca.dupe(u8, ep);
            scfg.is_engine_plugin = true;
        }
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
    if (opts.stream_override) |stream| scfg.stream = stream;
    if (opts.max_output_tokens_override) |mot| {
        if (mot > 0) scfg.max_output_tokens = mot;
    }
    if (opts.extra_headers_override) |hdrs| {
        scfg.extra_headers = try mergeExtraHeaders(ca, scfg.extra_headers, hdrs);
    }

    // Resolve `compaction` AFTER model overrides so `model_overrides` matches the effective model.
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

    var has_prompt_file = false;
    var prompt_stat: ?store.FileStatSig = null;
    var prompt_sha: [32]u8 = @splat(0);
    const prompt_path = try std.fmt.allocPrint(ca, "{s}/prompt.md", .{opts.session_dir});
    if (store.readFileWithStatSig(ca, io, prompt_path, 1024 * 1024)) |p_res| {
        scfg.prompt_template = p_res.bytes;
        has_prompt_file = true;
        prompt_stat = p_res.stat;
        prompt_sha = json_util.sha256Bytes(p_res.bytes);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    return .{
        .scfg = scfg,
        .base_scfg = base_scfg,
        .base_parallel_tools = base_parallel_tools,
        .base_persist_mode = base_persist_mode,
        .env_policy = env_policy,
        .extra = extra,
        .has_config_file = has_config_file,
        .config_stat = config_stat,
        .config_sha = config_sha,
        .has_prompt_file = has_prompt_file,
        .prompt_stat = prompt_stat,
        .prompt_sha = prompt_sha,
    };
}

/// Updates same-provider endpoint/model fields inside `<session_dir>/config.json` atomically
/// using `SyncMode.full` on `.durable` sessions while preserving unrelated keys.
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
        const v = json_util.parseLeaky(aa, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSessionConfig,
        };
        if (v != .object) return error.InvalidSessionConfig;
        obj = v.object;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.StreamTooLong => return error.InvalidSessionConfig,
        else => return err,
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
    const sync_mode: store.SyncMode = if (persist_mode == .durable) .full else .none;
    try store.writeFileAtomicSync(allocator, io, cfg_path, content, false, sync_mode);
}

pub fn drainPendingAttachmentsToSession(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    sess: *harness.Session,
    pending_drain_files: *std.ArrayList([]u8),
) !void {
    var drained = store.drainPendingAttachmentsExcluding(
        allocator,
        io,
        session_dir,
        pending_drain_files.items,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            warnRunner(io, "failed to drain pending attachments", err);
            return;
        },
    };
    defer drained.deinit(allocator);

    if (drained.items.len == 0) return;

    // Reserve drain-file tracking capacity BEFORE mutating `sess.inbox`, and roll back
    // partially queued inbox items on OOM so `.drain.*.jsonl` files stay intact for replay.
    try pending_drain_files.ensureUnusedCapacity(allocator, drained.drain_files.len);
    const inbox_start = sess.inbox.items.len;
    errdefer {
        while (sess.inbox.items.len > inbox_start) {
            const rem = sess.inbox.items[sess.inbox.items.len - 1];
            sess.inbox.items.len -= 1;
            sess.gpa.free(rem.text);
            if (rem.images_json.len > 0) sess.gpa.free(rem.images_json);
        }
    }

    for (drained.items) |att| {
        try sess.queueAttachedImage(att.blob_path, att.orig_path);
    }

    for (drained.drain_files) |p| {
        pending_drain_files.appendAssumeCapacity(p);
    }
    if (drained.drain_files.len > 0) allocator.free(drained.drain_files);
    drained.drain_files = &.{};
}

fn streamJsonlFile(
    allocator: Allocator,
    io: Io,
    f: Io.File,
    start_offset: u64,
    end_offset_opt: ?u64,
    max_line_bytes: usize,
    ctx: anytype,
    comptime on_line: fn (@TypeOf(ctx), []const u8) anyerror!void,
) !u64 {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);
    var skip_oversized = false;
    var offset: u64 = start_offset;
    var chunk: [REHYDRATE_CHUNK_BYTES]u8 = undefined;

    while (true) {
        const n: usize = if (start_offset == 0)
            try store.readStreamingChunk(io, f, &chunk)
        else blk: {
            const end_off = end_offset_opt orelse break;
            if (offset >= end_off) break;
            const want: usize = @intCast(@min(@as(u64, chunk.len), end_off - offset));
            break :blk try f.readPositionalAll(io, chunk[0..want], offset);
        };
        if (n == 0) break;
        offset += n;

        var pos: usize = 0;
        while (pos < n) {
            if (std.mem.indexOfScalarPos(u8, chunk[0..n], pos, '\n')) |nl| {
                const seg = chunk[pos..nl];
                if (skip_oversized) {
                    skip_oversized = false;
                    line_buf.clearRetainingCapacity();
                } else if (line_buf.items.len == 0) {
                    if (seg.len <= max_line_bytes) {
                        try on_line(ctx, seg);
                    }
                } else if (seg.len <= max_line_bytes - line_buf.items.len) {
                    try line_buf.appendSlice(allocator, seg);
                    try on_line(ctx, line_buf.items);
                    line_buf.clearRetainingCapacity();
                } else {
                    line_buf.clearRetainingCapacity();
                }
                pos = nl + 1;
            } else {
                const seg = chunk[pos..n];
                if (!skip_oversized) {
                    if (seg.len <= max_line_bytes - line_buf.items.len) {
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
        try on_line(ctx, line_buf.items);
    }
    return offset;
}

fn processJournalLineForRehydrate(
    allocator: Allocator,
    raw_line: []const u8,
    sess: *harness.Session,
) !void {
    const line = std.mem.trim(u8, raw_line, " \t\r");
    if (line.len == 0) return;
    if (std.mem.indexOf(u8, line, "\"tool_result\"") == null) return;

    var parsed = json_util.parse(allocator, line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;

    const kind = json_util.getString(parsed.value, "kind") orelse return;
    if (!std.mem.eql(u8, kind, "tool_result")) return;

    const call_id = json_util.getString(parsed.value, "call_id") orelse return;
    const out_path = json_util.getString(parsed.value, "output") orelse return;
    if (call_id.len == 0 or out_path.len == 0) return;

    try sess.registerToolOutputPath(call_id, out_path);
}

/// Incrementally rehydrates `tool_output_paths` from `log/journal.jsonl` starting at `offset_io.*`.
/// Returns `false` if `journal.jsonl` shrank below `offset_io.*` (indicating external truncation).
pub fn rehydrateToolOutputPathsFromOffset(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    sess: *harness.Session,
    offset_io: *u64,
) !bool {
    const jpath = try std.fmt.allocPrint(allocator, "{s}/log/journal.jsonl", .{session_dir});
    defer allocator.free(jpath);

    const f = store.openFileAuto(io, jpath, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => return offset_io.* == 0,
        else => return true,
    };
    defer f.close(io);

    const st = f.stat(io) catch return true;
    if (st.size < offset_io.*) return false;
    if (st.size == offset_io.*) return true;

    const Ctx = struct { allocator: Allocator, sess: *harness.Session };
    const ctx = Ctx{ .allocator = allocator, .sess = sess };
    const end_off = streamJsonlFile(
        allocator,
        io,
        f,
        offset_io.*,
        st.size,
        REHYDRATE_MAX_LINE_BYTES,
        ctx,
        struct {
            fn handle(c: Ctx, line: []const u8) !void {
                try processJournalLineForRehydrate(c.allocator, line, c.sess);
            }
        }.handle,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    offset_io.* = end_off;
    return true;
}

pub fn rehydrateToolOutputPaths(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    sess: *harness.Session,
) !void {
    var off: u64 = 0;
    _ = try rehydrateToolOutputPathsFromOffset(allocator, io, session_dir, sess, &off);
}

pub const PriorMetaLoad = struct {
    value: ?Value = null,
    stat: ?store.FileStatSig = null,
    sha: [32]u8 = @splat(0),
};

pub fn loadPriorMetaAndSessionId(
    ca: Allocator,
    io: Io,
    session_dir: []const u8,
    persist_mode: store.PersistMode,
    scfg: *harness.SessionConfig,
) !PriorMetaLoad {
    var out: PriorMetaLoad = .{};
    if (persist_mode != .ephemeral) {
        const meta_path = try std.fmt.allocPrint(ca, "{s}/.state/meta.json", .{session_dir});
        if (store.readFileWithStatSig(ca, io, meta_path, 1024 * 1024)) |m_res| {
            out.stat = m_res.stat;
            out.sha = json_util.sha256Bytes(m_res.bytes);
            if (json_util.parseLeaky(ca, m_res.bytes)) |mv| {
                if (mv == .object) out.value = mv;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => warnRunner(io, "failed to parse .state/meta.json", err),
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.OutOfMemory => return error.OutOfMemory,
            else => warnRunner(io, "failed to read .state/meta.json", err),
        }
    }

    if (out.value) |pm| {
        if (json_util.getString(pm, "session_id")) |sid| {
            if (sid.len > 0) {
                scfg.session_id = sid;
                return out;
            }
        }
    }
    const fresh = store.generateUuidHex32(io);
    scfg.session_id = try ca.dupe(u8, &fresh);
    return out;
}

/// Streams `blobs.jsonl` and `requests.jsonl` line-by-line into `sess.trace` with an unlimited
/// total file size and a per-record cap (`CALLTRACE_MAX_LINE_BYTES`). Ignores `FileNotFound` and
/// propagates real I/O or OOM errors.
pub fn loadExistingCalltrace(allocator: Allocator, io: Io, trace_dir: []const u8, sess: *harness.Session) !void {
    const blobs_path = try std.fmt.allocPrint(allocator, "{s}/blobs.jsonl", .{trace_dir});
    defer allocator.free(blobs_path);
    if (store.openFileAuto(io, blobs_path, .{ .mode = .read_only })) |bf| {
        defer bf.close(io);
        _ = try streamJsonlFile(
            allocator,
            io,
            bf,
            0,
            null,
            CALLTRACE_MAX_LINE_BYTES,
            sess,
            struct {
                fn handle(s: *harness.Session, line: []const u8) !void {
                    try s.trace.loadBlobLine(line);
                }
            }.handle,
        );
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const reqs_path = try std.fmt.allocPrint(allocator, "{s}/requests.jsonl", .{trace_dir});
    defer allocator.free(reqs_path);
    if (store.openFileAuto(io, reqs_path, .{ .mode = .read_only })) |rf| {
        defer rf.close(io);
        _ = try streamJsonlFile(
            allocator,
            io,
            rf,
            0,
            null,
            CALLTRACE_MAX_LINE_BYTES,
            sess,
            struct {
                fn handle(s: *harness.Session, line: []const u8) !void {
                    try s.trace.loadRequestLine(line);
                }
            }.handle,
        );
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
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

pub const PersistOptions = struct {
    session_dir: []const u8,
    persist_state: *PersistState,
    save_transcript: bool = true,
    save_last_good: bool = true,
    save_meta: bool = true,
    persist_mode: store.PersistMode = .durable,
    is_final: bool = false,
    stat_cache: ?*TranscriptStatCache = null,
    log_handles: ?*SessionLogHandles = null,
};

pub fn persistSessionFiles(
    allocator: Allocator,
    io: Io,
    sess: *harness.Session,
    opts: PersistOptions,
) !void {
    const sync_mode: store.SyncMode = switch (opts.persist_mode) {
        .ephemeral => return,
        .fast => .none,
        .durable => if (opts.is_final) .full else .fsync,
    };

    if (opts.save_transcript) {
        const raw = try sess.transcript.serialize(sess.gpa);
        var raw_owned = true;
        errdefer if (raw_owned) sess.gpa.free(raw);

        const tr_path = try std.fmt.allocPrint(allocator, "{s}/transcript.json", .{opts.session_dir});
        defer allocator.free(tr_path);
        const written_sig = try store.writeFileAtomicWithStatSync(allocator, io, tr_path, raw, false, sync_mode);
        if (opts.stat_cache) |sc| sc.updateSig(written_sig);

        // Transfer ownership zero-copy into `sess.transcript` (infallible; eliminates extra copy + OOM UAF).
        sess.transcript.markSavedOwned(raw, opts.save_last_good);
        raw_owned = false;

        // Key lazy `last_good` flushes on `bulk_edit_generation` (NOT `prefix_generation`) so clean
        // mid-turn appends never rewrite `.state/transcript.last_good.json` every turn.
        if (sess.meta.transcript_edits != opts.persist_state.last_seen_transcript_edits or
            sess.transcript.hasPendingEdit() or
            sess.transcript.bulk_edit_generation != opts.persist_state.last_seen_bulk_edit_gen)
        {
            opts.persist_state.needs_last_good_flush = true;
            opts.persist_state.last_seen_transcript_edits = sess.meta.transcript_edits;
            opts.persist_state.last_seen_bulk_edit_gen = sess.transcript.bulk_edit_generation;
        }

        if (opts.save_last_good and !sess.transcript.hasPendingEdit()) {
            if (sess.transcript.last_good_json) |lg_bytes| {
                const sha = sess.transcript.saved_sha;
                const sha_changed = !opts.persist_state.has_last_good_sha or
                    !std.mem.eql(u8, &opts.persist_state.last_good_sha, &sha);
                const needs_final_sync = opts.is_final and opts.persist_mode == .durable and !opts.persist_state.last_good_synced;
                if (!sha_changed and !needs_final_sync) {
                    opts.persist_state.needs_last_good_flush = false;
                } else if (!opts.persist_state.has_last_good_sha or opts.is_final or opts.persist_state.needs_last_good_flush) {
                    const lg_path = try std.fmt.allocPrint(allocator, "{s}/.state/transcript.last_good.json", .{opts.session_dir});
                    defer allocator.free(lg_path);
                    try store.writeFileAtomicSync(allocator, io, lg_path, lg_bytes, false, sync_mode);
                    opts.persist_state.last_good_sha = sha;
                    opts.persist_state.has_last_good_sha = true;
                    opts.persist_state.last_good_synced = (sync_mode == .full);
                    opts.persist_state.needs_last_good_flush = false;
                }
            }
        }
    }
    if (opts.save_meta) {
        const meta_json = try sess.serializeMetaJson(allocator, store.nowMs(io));
        defer allocator.free(meta_json);
        const meta_path = try std.fmt.allocPrint(allocator, "{s}/.state/meta.json", .{opts.session_dir});
        defer allocator.free(meta_path);
        try store.writeFileAtomicSync(allocator, io, meta_path, meta_json, false, sync_mode);
    }
    if (opts.persist_mode == .durable and opts.is_final) {
        if (opts.log_handles) |lh| {
            try lh.sync(io);
        }
    }
}

pub const FlushOptions = struct {
    session_dir: []const u8,
    trace_dir: []const u8,
    sink: ?EventSink = null,
    persist_mode: store.PersistMode = .durable,
    log_handles: *SessionLogHandles,
};

fn clearOwnedLines(gpa: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |l| gpa.free(l);
    list.clearRetainingCapacity();
}

pub fn flushEventsAndLogs(
    allocator: Allocator,
    io: Io,
    sess: *harness.Session,
    opts: FlushOptions,
) !void {
    if (sess.pending_events.items.len > 0) {
        for (sess.pending_events.items) |*ev| {
            if (opts.sink) |s| s.emit(ev);
        }
        sess.clearEvents();
    }
    if (opts.persist_mode == .ephemeral) {
        sess.clearJournal();
        sess.trace.clearPending();
        return;
    }
    if (sess.pending_journal.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.pending_journal.items) |line| try buf.appendSlice(allocator, line);
        if (opts.log_handles.appendJournal(allocator, io, opts.session_dir, buf.items)) {
            sess.clearJournal();
        }
    }
    if (sess.trace.pending_blobs.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.trace.pending_blobs.items) |line| try buf.appendSlice(allocator, line);
        if (opts.log_handles.appendBlobs(allocator, io, opts.trace_dir, buf.items)) {
            clearOwnedLines(sess.trace.gpa, &sess.trace.pending_blobs);
        }
    }
    if (sess.trace.pending_blobs.items.len == 0 and sess.trace.pending_requests.items.len > 0) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (sess.trace.pending_requests.items) |line| try buf.appendSlice(allocator, line);
        if (opts.log_handles.appendRequests(allocator, io, opts.trace_dir, buf.items)) {
            clearOwnedLines(sess.trace.gpa, &sess.trace.pending_requests);
        }
    }
}

fn extractTranscriptItems(val: Value, allow_top_array: bool) ?[]const Value {
    const items_val: Value = switch (val) {
        .object => |o| o.get("items") orelse return null,
        .array => if (allow_top_array) val else return null,
        else => return null,
    };
    if (items_val != .array) return null;
    for (items_val.array.items) |entry| {
        if (entry != .object) return null;
    }
    return items_val.array.items;
}

/// Restores prior `meta.json`, `.state/transcript.last_good.json`, and `transcript.json` independently:
/// - Missing/corrupt `meta.json` never blocks transcript recovery.
/// - Invalid/wrong-shaped primary `transcript.json` falls back to validated `transcript.last_good.json`
///   or fails closed (`error.CorruptTranscript`) without overwriting disk files.
/// - Offline edits mismatching `meta.json`'s `transcript_sha` are adopted with `edited_pending = true`
///   while preserving `.state/transcript.last_good.json` as the rollback baseline.
pub fn loadPriorState(
    allocator: Allocator,
    io: Io,
    session_dir: []const u8,
    prior_meta: ?Value,
    sess: *harness.Session,
    stat_cache: ?*TranscriptStatCache,
) !bool {
    var recorded_sha: ?[64]u8 = null;
    if (prior_meta) |pm| {
        sess.restoreMetaJson(pm);
        if (json_util.getString(pm, "transcript_sha")) |sha| {
            if (json_util.digestFromHex(sha)) |digest| {
                recorded_sha = json_util.hexFromDigest(digest);
            }
        }
    }

    const lg_path = try std.fmt.allocPrint(allocator, "{s}/.state/transcript.last_good.json", .{session_dir});
    defer allocator.free(lg_path);
    const tr_path = try std.fmt.allocPrint(allocator, "{s}/transcript.json", .{session_dir});
    defer allocator.free(tr_path);

    // Read & validate `.state/transcript.last_good.json` (allocated on `sess.gpa` for zero-copy transfer).
    var lg_raw: ?[]u8 = null;
    var lg_existed_nonempty = false;
    defer if (lg_raw) |b| sess.gpa.free(b);
    if (store.readFileAllocAuto(sess.gpa, io, lg_path, 64 * 1024 * 1024)) |raw| {
        if (raw.len > 0) {
            lg_existed_nonempty = true;
            lg_raw = raw;
        } else {
            sess.gpa.free(raw);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var lg_parsed: ?std.json.Parsed(Value) = null;
    defer if (lg_parsed) |*p| p.deinit();
    var lg_items: ?[]const Value = null;
    if (lg_raw) |raw| {
        if (json_util.parse(allocator, raw)) |p| {
            if (extractTranscriptItems(p.value, false)) |items| {
                lg_parsed = p;
                lg_items = items;
            } else {
                var p_mut = p;
                p_mut.deinit();
                warnRunner(io, "ignoring wrong-shaped .state/transcript.last_good.json", error.CorruptTranscript);
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => warnRunner(io, "ignoring corrupt .state/transcript.last_good.json", err),
        }
    }

    const tr_res: ?store.FileBytesWithStat = store.readFileWithStatSig(allocator, io, tr_path, 64 * 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (tr_res) |r| allocator.free(r.bytes);

    if (tr_res == null) {
        if (lg_items) |items| {
            try sess.transcript.replaceItemsClone(items);
            if (sess.transcript.last_good_json) |old| sess.gpa.free(old);
            sess.transcript.last_good_json = lg_raw;
            lg_raw = null;
            sess.transcript.edited_pending = false;
            sess.transcript.compacted_pending = false;
            try sess.transcript.markSaved(sess.transcript.last_good_json.?, false);
            return true;
        }
        if (lg_existed_nonempty) return error.CorruptTranscript;
        return prior_meta != null;
    }

    const tr = tr_res.?;
    var tr_parsed: ?std.json.Parsed(Value) = null;
    defer if (tr_parsed) |*p| p.deinit();
    var tr_items: ?[]const Value = null;
    if (json_util.parse(allocator, tr.bytes)) |p| {
        if (extractTranscriptItems(p.value, true)) |items| {
            tr_parsed = p;
            tr_items = items;
        } else {
            var p_mut = p;
            p_mut.deinit();
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }

    if (tr_items == null) {
        // Primary `transcript.json` is corrupt or wrong-shaped: restore validated `last_good` or fail closed.
        const items = lg_items orelse return error.CorruptTranscript;
        try sess.transcript.replaceItemsClone(items);
        if (sess.transcript.last_good_json) |old| sess.gpa.free(old);
        sess.transcript.last_good_json = lg_raw;
        lg_raw = null;
        sess.transcript.edited_pending = false;
        sess.transcript.compacted_pending = false;
        try sess.transcript.markSaved(sess.transcript.last_good_json.?, false);
        return true;
    }

    // Install validated `last_good` rollback baseline before checking `transcript_sha`.
    if (lg_items != null) {
        if (sess.transcript.last_good_json) |old| sess.gpa.free(old);
        sess.transcript.last_good_json = lg_raw;
        lg_raw = null;
    }

    const loaded_sha = json_util.sha256Hex(tr.bytes);
    if (recorded_sha != null and !std.mem.eql(u8, &recorded_sha.?, &loaded_sha)) {
        // Offline edit detected: adopt candidate bytes with `edited_pending = true` while keeping
        // `.state/transcript.last_good.json` intact as the rollback baseline.
        if (lg_items) |baseline_items| {
            try sess.transcript.replaceItemsClone(baseline_items);
        }
        sess.transcript.saved_sha = recorded_sha.?;
        sess.transcript.has_saved_sha = true;
        sess.transcript.saved_len = sess.transcript.items.items.len;
        sess.transcript.saved_bytes = if (sess.transcript.last_good_json) |lg| lg.len else 0;

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const outcome = try sess.transcript.adoptDiskBytes(scratch.allocator(), tr.bytes);
        switch (outcome) {
            .adopted => |ad| {
                sess.meta.transcript_edits +|= 1;
                try sess.injectHarnessNote(ad.note);
            },
            .unchanged => {},
            .parse_error => return error.CorruptTranscript,
        }
        if (stat_cache) |sc| sc.updateSig(tr.stat);
        return true;
    }

    try sess.transcript.replaceItemsClone(tr_items.?);
    try sess.transcript.markSaved(tr.bytes, sess.transcript.last_good_json == null);
    if (stat_cache) |sc| sc.updateSig(tr.stat);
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
    const sync_mode: store.SyncMode = if (persist_mode == .durable) .full else .none;
    store.writeFileAtomicSync(allocator, io, res_path, res_md, false, sync_mode) catch |err| {
        warnRunner(io, "failed to write log/result.md", err);
    };
}
