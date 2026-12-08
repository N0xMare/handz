const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const http = @import("../http.zig");
const process = @import("process.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json_util = core.json_util;
const Header = core.providers.mod.Header;

pub const HookTransport = if (build_options.enable_net) http.SessionTransport else struct {};
pub const HookSocketGuard = if (build_options.enable_net) http.SocketGuard else struct {};

pub const HookRunContext = struct {
    active_proc: ?*process.ActiveProcess = null,
    socket_guard: ?*HookSocketGuard = null,
    base_environ: ?*const std.process.Environ.Map = null,
    cancel_ctx: ?*anyopaque = null,
    is_cancelled_fn: ?*const fn (?*anyopaque) bool = null,

    pub fn isCancelled(self: HookRunContext) bool {
        if (self.is_cancelled_fn) |f| {
            if (f(self.cancel_ctx)) return true;
        }
        if (self.active_proc) |ap| {
            if (ap.isCancelled()) return true;
        }
        return false;
    }
};

pub const HOOK_MAX_STREAM_BYTES: usize = 64 * 1024;
pub const HOOK_MAX_REASON_CHARS: usize = 1000;
pub const DEFAULT_HOOK_TIMEOUT_S: u32 = 15;
pub const MIN_HOOK_TIMEOUT_S: u32 = 1;
pub const MAX_HOOK_TIMEOUT_S: u32 = 120;
pub const DEFAULT_HOOK_TIMEOUT_MS: u32 = DEFAULT_HOOK_TIMEOUT_S * 1000;
pub const MIN_HOOK_TIMEOUT_MS: u32 = 50;
pub const MAX_HOOK_TIMEOUT_MS: u32 = MAX_HOOK_TIMEOUT_S * 1000;

// ---------------------------------------------------------------------------
// Lifecycle Hooks (`~/.handz/config.json` -> `hooks`)
// Dual-Transport (`command` OR `url` / `AF_UNIX`) + Structured JSON Directives
// ---------------------------------------------------------------------------

pub const HookEvent = enum {
    on_session_start,
    pre_turn,
    pre_bash,
    post_bash,
    post_turn,

    pub fn asStr(self: HookEvent) []const u8 {
        return @tagName(self);
    }
};

pub const HookErrorPolicy = enum {
    allow,
    block,
};

pub const HookSpec = struct {
    command: ?[]const u8 = null,
    url: ?[]const u8 = null,
    headers: []Header = &.{},
    timeout_ms: u32 = DEFAULT_HOOK_TIMEOUT_MS,
    on_error: ?HookErrorPolicy = null,

    pub fn effectiveErrorPolicy(self: HookSpec, event: HookEvent) HookErrorPolicy {
        if (self.on_error) |p| return p;
        return if (event == .pre_bash) .block else .allow;
    }
};

pub const HookDecisionKind = enum {
    noop,
    allow,
    block,
    rewrite,
    replace,
    compact,
    stop,
    @"continue",
};

pub const HookDecision = struct {
    kind: HookDecisionKind = .noop,
    compact_requested: bool = false,
    continue_requested: bool = false,
    reason: ?[]u8 = null,
    command: ?[]u8 = null,
    output: ?[]u8 = null,
    message: ?[]u8 = null,
    note: ?[]u8 = null,
    model: ?[]u8 = null,
    effort: ?[]u8 = null,
    speed: ?[]u8 = null,
    service_tier: ?[]u8 = null,

    pub fn deinit(self: *HookDecision, allocator: Allocator) void {
        if (self.reason) |v| allocator.free(v);
        if (self.command) |v| allocator.free(v);
        if (self.output) |v| allocator.free(v);
        if (self.message) |v| allocator.free(v);
        if (self.note) |v| allocator.free(v);
        if (self.model) |v| allocator.free(v);
        if (self.effort) |v| allocator.free(v);
        if (self.speed) |v| allocator.free(v);
        if (self.service_tier) |v| allocator.free(v);
        self.* = .{};
    }
};

pub const HookConfig = struct {
    on_session_start: []HookSpec = &.{},
    pre_turn: []HookSpec = &.{},
    pre_bash: []HookSpec = &.{},
    post_bash: []HookSpec = &.{},
    post_turn: []HookSpec = &.{},

    pub fn deinit(self: *HookConfig, allocator: Allocator) void {
        freeHookSlice(allocator, self.on_session_start);
        freeHookSlice(allocator, self.pre_turn);
        freeHookSlice(allocator, self.pre_bash);
        freeHookSlice(allocator, self.post_bash);
        freeHookSlice(allocator, self.post_turn);
        self.* = .{};
    }

    pub fn specsFor(self: *const HookConfig, event: HookEvent) []const HookSpec {
        return switch (event) {
            .on_session_start => self.on_session_start,
            .pre_turn => self.pre_turn,
            .pre_bash => self.pre_bash,
            .post_bash => self.post_bash,
            .post_turn => self.post_turn,
        };
    }

    /// Parses the `hooks` object from a parsed `~/.handz/config.json` JSON value.
    pub fn parseFromConfigValue(allocator: Allocator, root: json_util.Value) !HookConfig {
        if (root != .object) return error.InvalidHookConfig;
        const hooks_val = root.object.get("hooks") orelse return .{};
        if (hooks_val == .null) return .{};
        if (hooks_val != .object) return error.InvalidHookConfig;
        const hooks_obj = hooks_val.object;

        var cfg: HookConfig = .{};
        errdefer cfg.deinit(allocator);

        cfg.on_session_start = try parseHookList(allocator, hooks_obj.get("on_session_start"));
        cfg.pre_turn = try parseHookList(allocator, hooks_obj.get("pre_turn"));
        cfg.pre_bash = try parseHookList(allocator, hooks_obj.get("pre_bash"));
        cfg.post_bash = try parseHookList(allocator, hooks_obj.get("post_bash"));
        cfg.post_turn = try parseHookList(allocator, hooks_obj.get("post_turn"));

        return cfg;
    }

    /// Parses `hooks` from raw `config.json` text (propagates parse errors so malformed
    /// `config.json` fails closed instead of silently dropping security hooks).
    pub fn parseFromConfigJson(allocator: Allocator, raw_json: []const u8) !HookConfig {
        var parsed = try json_util.parse(allocator, raw_json);
        defer parsed.deinit();
        return parseFromConfigValue(allocator, parsed.value);
    }

    /// Loads `hooks` from `<home_dir>/config.json`.
    /// Returns an empty `HookConfig` ONLY when `config.json` does not exist (`error.FileNotFound`);
    /// propagates read and parse errors so security hooks are never silently dropped.
    pub fn loadFromHome(allocator: Allocator, io: Io, home_dir: []const u8) !HookConfig {
        const cfg_path = try std.fmt.allocPrint(allocator, "{s}/config.json", .{std.mem.trimEnd(u8, home_dir, "/")});
        defer allocator.free(cfg_path);

        const raw = process.readFileUpTo(allocator, io, cfg_path, 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer allocator.free(raw);
        return parseFromConfigJson(allocator, raw);
    }
};

fn freeHookSpec(allocator: Allocator, s: HookSpec) void {
    if (s.command) |cmd| allocator.free(cmd);
    if (s.url) |u| allocator.free(u);
    if (s.headers.len > 0) {
        for (s.headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(s.headers);
    }
}

fn freeHookSlice(allocator: Allocator, specs: []HookSpec) void {
    if (specs.len == 0) return;
    for (specs) |s| {
        freeHookSpec(allocator, s);
    }
    allocator.free(specs);
}

fn parseHookList(allocator: Allocator, val_opt: ?json_util.Value) ![]HookSpec {
    const val = val_opt orelse return &.{};
    var out: std.ArrayList(HookSpec) = .empty;
    errdefer {
        for (out.items) |s| freeHookSpec(allocator, s);
        out.deinit(allocator);
    }

    switch (val) {
        .string, .object => {
            if (try parseHookItem(allocator, val)) |spec| {
                try out.append(allocator, spec);
            }
        },
        .array => |arr| {
            for (arr.items) |item| {
                if (try parseHookItem(allocator, item)) |spec| {
                    try out.append(allocator, spec);
                }
            }
        },
        else => {},
    }

    return out.toOwnedSlice(allocator);
}

fn parseHookItem(allocator: Allocator, item: json_util.Value) !?HookSpec {
    switch (item) {
        .string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) return null;
            return .{
                .command = try allocator.dupe(u8, trimmed),
                .timeout_ms = DEFAULT_HOOK_TIMEOUT_MS,
            };
        },
        .object => |obj| {
            var cmd_owned: ?[]u8 = null;
            errdefer if (cmd_owned) |c| allocator.free(c);
            if (obj.get("command")) |cmd_val| {
                if (cmd_val == .string) {
                    const trimmed = std.mem.trim(u8, cmd_val.string, " \t\r\n");
                    if (trimmed.len > 0) {
                        cmd_owned = try allocator.dupe(u8, trimmed);
                    }
                }
            }

            var url_owned: ?[]u8 = null;
            errdefer if (url_owned) |u| allocator.free(u);
            if (obj.get("url")) |url_val| {
                if (url_val == .string) {
                    const trimmed = std.mem.trim(u8, url_val.string, " \t\r\n");
                    if (trimmed.len > 0) {
                        url_owned = try allocator.dupe(u8, trimmed);
                    }
                }
            }

            if (cmd_owned == null and url_owned == null) return null;

            var headers_list: std.ArrayList(Header) = .empty;
            errdefer {
                for (headers_list.items) |h| {
                    allocator.free(h.name);
                    allocator.free(h.value);
                }
                headers_list.deinit(allocator);
            }
            if (obj.get("headers")) |hdr_val| {
                if (hdr_val == .object) {
                    var it = hdr_val.object.iterator();
                    while (it.next()) |entry| {
                        if (entry.value_ptr.* != .string) continue;
                        const k = std.mem.trim(u8, entry.key_ptr.*, " \t\r\n");
                        if (k.len == 0) continue;
                        const k_dup = try allocator.dupe(u8, k);
                        errdefer allocator.free(k_dup);
                        const v_dup = try allocator.dupe(u8, entry.value_ptr.string);
                        errdefer allocator.free(v_dup);
                        try headers_list.append(allocator, .{ .name = k_dup, .value = v_dup });
                    }
                }
            }

            const timeout_ms = parseHookTimeoutMs(obj.get("timeout_ms"), obj.get("timeout_s"));
            const on_error = parseHookErrorPolicy(obj.get("on_error"));

            return .{
                .command = cmd_owned,
                .url = url_owned,
                .headers = try headers_list.toOwnedSlice(allocator),
                .timeout_ms = timeout_ms,
                .on_error = on_error,
            };
        },
        else => return null,
    }
}

fn parseHookTimeoutMs(ms_opt: ?json_util.Value, s_opt: ?json_util.Value) u32 {
    if (ms_opt) |val| {
        const raw_f: f64 = switch (val) {
            .integer => |i| @floatFromInt(i),
            .float => |f| if (std.math.isFinite(f)) f else return DEFAULT_HOOK_TIMEOUT_MS,
            else => return DEFAULT_HOOK_TIMEOUT_MS,
        };
        const clamped = std.math.clamp(
            raw_f,
            @as(f64, @floatFromInt(MIN_HOOK_TIMEOUT_MS)),
            @as(f64, @floatFromInt(MAX_HOOK_TIMEOUT_MS)),
        );
        return @intFromFloat(@round(clamped));
    }
    if (s_opt) |val| {
        const raw_f: f64 = switch (val) {
            .integer => |i| @floatFromInt(i),
            .float => |f| if (std.math.isFinite(f)) f else return DEFAULT_HOOK_TIMEOUT_MS,
            else => return DEFAULT_HOOK_TIMEOUT_MS,
        };
        const clamped = std.math.clamp(
            raw_f * 1000.0,
            @as(f64, @floatFromInt(MIN_HOOK_TIMEOUT_MS)),
            @as(f64, @floatFromInt(MAX_HOOK_TIMEOUT_MS)),
        );
        return @intFromFloat(@round(clamped));
    }
    return DEFAULT_HOOK_TIMEOUT_MS;
}

fn parseHookErrorPolicy(val_opt: ?json_util.Value) ?HookErrorPolicy {
    const val = val_opt orelse return null;
    if (val != .string) return null;
    const s = std.mem.trim(u8, val.string, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(s, "allow")) return .allow;
    if (std.ascii.eqlIgnoreCase(s, "block")) return .block;
    return null;
}

/// Expands `${VAR}` placeholders using `environ_map` (missing variables expand to empty string;
/// malformed `${...` sequences are preserved verbatim).
pub fn expandEnvVars(
    allocator: Allocator,
    input: []const u8,
    environ_map: ?*const std.process.Environ.Map,
) ![]u8 {
    if (std.mem.indexOf(u8, input, "${") == null) {
        return allocator.dupe(u8, input);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);

    var i: usize = 0;
    while (i < input.len) {
        if (i + 2 < input.len and input[i] == '$' and input[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, input, i + 2, '}')) |close| {
                const name = input[i + 2 .. close];
                if (isValidEnvVarName(name)) {
                    if (environ_map) |em| {
                        if (em.get(name)) |val| {
                            try out.appendSlice(allocator, val);
                        }
                    }
                    i = close + 1;
                    continue;
                }
            }
        }
        try out.append(allocator, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn isValidEnvVarName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name, 0..) |ch, idx| {
        const is_alpha = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or ch == '_';
        const is_digit = ch >= '0' and ch <= '9';
        if (idx == 0 and !is_alpha) return false;
        if (!is_alpha and !is_digit) return false;
    }
    return true;
}

/// Runs all hook specs for `event` using dual-transport (`command` or `url` / `AF_UNIX`) and
/// returns a merged structured `HookDecision`.
///
/// - `command` specs run temp-file-isolated `bash -c` (`0600`, `pgid: 0`, event-driven timeout),
///   parsing stdout JSON when exit == 0 and stdout starts with `{`, or treating non-zero exit on
///   `pre_bash` (or `on_error == .block`) as `.block`.
/// - `url` specs POST `{"event":"...",...}` via `transport_opt` (or one-shot `http.Transport`),
///   supporting `http://`, `https://`, and `unix:///path.sock:/route`, parsing 2xx JSON into
///   `HookDecision`, and applying `spec.effectiveErrorPolicy(event)` on non-2xx/timeout/network error.
/// - Chains hooks in order, short-circuiting immediately on `.block` or `.stop` and merging routing
///   overrides (`model`/`effort`/`speed`/`service_tier`), notes, rewrites, replacements, and messages.
pub fn runHookEventStructured(
    allocator: Allocator,
    io: Io,
    specs: []const HookSpec,
    event: HookEvent,
    payload_json_obj: []const u8,
    workdir: ?[]const u8,
    transport_opt: ?*HookTransport,
) !HookDecision {
    return runHookEventStructuredWithContext(
        allocator,
        io,
        specs,
        event,
        payload_json_obj,
        workdir,
        transport_opt,
        .{},
    );
}

pub fn runHookEventStructuredWithContext(
    allocator: Allocator,
    io: Io,
    specs: []const HookSpec,
    event: HookEvent,
    payload_json_obj: []const u8,
    workdir: ?[]const u8,
    transport_opt: ?*HookTransport,
    run_ctx: HookRunContext,
) !HookDecision {
    var combined: HookDecision = .{};
    errdefer combined.deinit(allocator);
    if (specs.len == 0) return combined;

    const base_env: ?*const std.process.Environ.Map = run_ctx.base_environ orelse (if (comptime build_options.enable_net)
        (if (transport_opt) |t| t.environ_map else null)
    else
        null);

    var current_payload = try allocator.dupe(u8, payload_json_obj);
    defer allocator.free(current_payload);

    for (specs) |spec| {
        if (run_ctx.isCancelled()) return combined;

        const body = try buildHookPayloadJson(allocator, event, current_payload);
        defer allocator.free(body);

        const policy = spec.effectiveErrorPolicy(event);
        const treat_nonzero_as_block = (event == .pre_bash) or (policy == .block);

        var step = if (spec.url != null)
            try runUrlHookSingle(allocator, io, spec, body, policy, transport_opt, base_env, run_ctx)
        else if (spec.command != null)
            try runCommandHookSingle(allocator, io, spec, body, workdir, policy, treat_nonzero_as_block, base_env, run_ctx)
        else
            HookDecision{};
        defer step.deinit(allocator);

        if (run_ctx.isCancelled()) return combined;

        // Merge dynamic overrides (later hook wins).
        replaceOwnedOpt(allocator, &combined.model, &step.model);
        replaceOwnedOpt(allocator, &combined.effort, &step.effort);
        replaceOwnedOpt(allocator, &combined.speed, &step.speed);
        replaceOwnedOpt(allocator, &combined.service_tier, &step.service_tier);

        // Concatenate harness notes across hooks cleanly.
        if (step.note) |new_note| {
            if (combined.note) |existing| {
                const joined = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ existing, new_note });
                allocator.free(existing);
                combined.note = joined;
            } else {
                combined.note = new_note;
                step.note = null;
            }
        }

        if (step.reason != null) {
            replaceOwnedOpt(allocator, &combined.reason, &step.reason);
        }

        if (step.command != null) {
            replaceOwnedOpt(allocator, &combined.command, &step.command);
            if (event == .pre_bash) {
                if (combined.command) |new_cmd| {
                    const updated = try updateJsonObjectStringField(allocator, current_payload, "command", new_cmd);
                    allocator.free(current_payload);
                    current_payload = updated;
                }
            }
        }

        if (step.output != null) {
            replaceOwnedOpt(allocator, &combined.output, &step.output);
        }

        if (step.message != null) {
            replaceOwnedOpt(allocator, &combined.message, &step.message);
        }

        if (step.compact_requested or step.kind == .compact) {
            combined.compact_requested = true;
        }
        if (step.continue_requested or step.kind == .@"continue") {
            combined.continue_requested = true;
        }

        switch (step.kind) {
            .block, .stop => {
                combined.kind = step.kind;
                return combined;
            },
            .rewrite, .replace => {
                combined.kind = step.kind;
            },
            .compact, .@"continue" => {
                // Preserve higher-precedence `.rewrite` / `.replace` while retaining
                // `compact_requested` / `continue_requested` flags.
                if (combined.kind != .rewrite and combined.kind != .replace) {
                    combined.kind = step.kind;
                }
            },
            .allow => {
                if (combined.kind == .noop) {
                    combined.kind = .allow;
                }
            },
            .noop => {},
        }
    }

    return combined;
}

fn replaceOwnedOpt(allocator: Allocator, dst: *?[]u8, src: *?[]u8) void {
    if (src.*) |val| {
        if (dst.*) |old| allocator.free(old);
        dst.* = val;
        src.* = null;
    }
}

fn createExclusiveHookFile(io: Io, path: []const u8) !Io.File {
    return process.createFileAuto(io, path, .{
        .truncate = true,
        .read = false,
        .exclusive = true,
        .permissions = Io.File.Permissions.fromMode(0o600),
    });
}

fn runCommandHookSingle(
    allocator: Allocator,
    io: Io,
    spec: HookSpec,
    body: []const u8,
    cwd: ?[]const u8,
    error_policy: HookErrorPolicy,
    nonzero_blocks: bool,
    base_environ: ?*const std.process.Environ.Map,
    run_ctx: HookRunContext,
) !HookDecision {
    const cmd = spec.command orelse return .{};
    if (run_ctx.isCancelled()) return .{};

    var stdin_path: []u8 = &.{};
    var stdout_path: []u8 = &.{};
    var stderr_path: []u8 = &.{};
    var stdout_file_opt: ?Io.File = null;
    var stderr_file_opt: ?Io.File = null;
    defer {
        if (stdout_file_opt) |f| f.close(io);
        if (stderr_file_opt) |f| f.close(io);
        if (stdin_path.len > 0) {
            process.deleteFileAuto(io, stdin_path);
            allocator.free(stdin_path);
        }
        if (stdout_path.len > 0) {
            process.deleteFileAuto(io, stdout_path);
            allocator.free(stdout_path);
        }
        if (stderr_path.len > 0) {
            process.deleteFileAuto(io, stderr_path);
            allocator.free(stderr_path);
        }
    }

    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        var rand_bytes: [8]u8 = undefined;
        io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);

        const in_p = try std.fmt.allocPrint(allocator, "/tmp/hz-hook-{s}.in", .{&rand_hex});
        errdefer allocator.free(in_p);
        const out_p = try std.fmt.allocPrint(allocator, "/tmp/hz-hook-{s}.out", .{&rand_hex});
        errdefer allocator.free(out_p);
        const err_p = try std.fmt.allocPrint(allocator, "/tmp/hz-hook-{s}.err", .{&rand_hex});
        errdefer allocator.free(err_p);

        const in_w = createExclusiveHookFile(io, in_p) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(err_p);
                allocator.free(out_p);
                allocator.free(in_p);
                continue;
            },
            else => {
                allocator.free(err_p);
                allocator.free(out_p);
                allocator.free(in_p);
                return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
            },
        };
        const out_f = createExclusiveHookFile(io, out_p) catch |err| {
            in_w.close(io);
            process.deleteFileAuto(io, in_p);
            allocator.free(err_p);
            allocator.free(out_p);
            allocator.free(in_p);
            if (err == error.PathAlreadyExists) continue;
            return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
        };
        const err_f = createExclusiveHookFile(io, err_p) catch |err| {
            out_f.close(io);
            in_w.close(io);
            process.deleteFileAuto(io, out_p);
            process.deleteFileAuto(io, in_p);
            allocator.free(err_p);
            allocator.free(out_p);
            allocator.free(in_p);
            if (err == error.PathAlreadyExists) continue;
            return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
        };

        stdin_path = in_p;
        stdout_path = out_p;
        stderr_path = err_p;
        stdout_file_opt = out_f;
        stderr_file_opt = err_f;

        defer in_w.close(io);
        in_w.writeStreamingAll(io, body) catch |err| {
            return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
        };
        break;
    } else {
        return applyHookErrorPolicy(allocator, error_policy, "hook could not run (PathAlreadyExists)", .{});
    }

    const stdin_file = process.openFileAuto(io, stdin_path, .{ .mode = .read_only }) catch |err| {
        return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
    };
    var stdin_closed = false;
    defer if (!stdin_closed) stdin_file.close(io);

    const stdout_file = stdout_file_opt.?;
    const stderr_file = stderr_file_opt.?;

    const spawn_cwd: std.process.Child.Cwd = blk: {
        if (cwd) |d| {
            if (d.len > 0 and process.dirExists(io, d)) {
                break :blk .{ .path = d };
            }
        }
        break :blk .inherit;
    };

    const timeout_ms = std.math.clamp(spec.timeout_ms, MIN_HOOK_TIMEOUT_MS, MAX_HOOK_TIMEOUT_MS);
    const start_ts = Io.Clock.awake.now(io);

    var shell_arena = std.heap.ArenaAllocator.init(allocator);
    defer shell_arena.deinit();
    var fallback_env = std.process.Environ.Map.init(allocator);
    defer fallback_env.deinit();
    const needs_fallback = if (base_environ) |bm|
        (bm.get("HANDZ_BASH") == null and bm.get("PATH") == null)
    else
        true;
    if (needs_fallback) {
        process.populateFallbackEnvMap(allocator, io, &fallback_env) catch |err| {
            if (err == error.OutOfMemory) return err;
            return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
        };
    }
    const env_map_ptr: *const std.process.Environ.Map = base_environ orelse &fallback_env;
    const extra_env_ptr: ?*const std.process.Environ.Map = if (base_environ != null and needs_fallback) &fallback_env else null;
    const resolved = process.resolveBashExecutable(shell_arena.allocator(), io, env_map_ptr, extra_env_ptr) catch process.ResolvedShell{
        .exe_z = "/bin/sh",
        .is_bash = false,
    };

    const cancel_pipe: ?[2]std.posix.fd_t = if (run_ctx.active_proc != null and process.isPosixPlatform())
        process.createPipe(true, true) catch |err| {
            return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
        }
    else
        null;
    defer if (cancel_pipe) |cp| process.closePipe(cp);

    const exe_slice: []const u8 = resolved.exe_z;
    const argv_bash = [_][]const u8{ exe_slice, "-c", cmd };
    const argv_bin_sh = [_][]const u8{ "/bin/sh", "-c", cmd };

    var child = process.spawnWithSigPipeDefault(allocator, io, .{
        .exe_path = exe_slice,
        .argv = &argv_bash,
        .cwd = spawn_cwd,
        .environ_map = env_map_ptr,
        .stdin_file = stdin_file,
        .stdout_file = stdout_file,
        .stderr_file = stderr_file,
        .pgid = 0,
    }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied => process.spawnWithSigPipeDefault(allocator, io, .{
            .exe_path = "/bin/sh",
            .argv = &argv_bin_sh,
            .cwd = spawn_cwd,
            .environ_map = env_map_ptr,
            .stdin_file = stdin_file,
            .stdout_file = stdout_file,
            .stderr_file = stderr_file,
            .pgid = 0,
        }) catch |err2| {
            if (err2 == error.OutOfMemory) return err2;
            return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err2});
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
        },
    };

    const child_pid: i32 = @intCast(child.id.?);
    if (run_ctx.active_proc) |ap| {
        ap.pid.store(child_pid, .seq_cst);
        if (cancel_pipe) |cp| {
            ap.registerCancelFd(cp[1]);
        }
        if (ap.cancelled.load(.seq_cst)) {
            process.sendTermProcessGroup(child_pid);
        }
    }
    defer if (run_ctx.active_proc) |ap| {
        ap.clearPid();
        ap.clearCancelFd();
    };

    const timeout_ns: i96 = @as(i96, timeout_ms) * std.time.ns_per_ms;
    const cancel_rd: ?std.posix.fd_t = if (cancel_pipe) |cp| cp[0] else null;

    const wait_res = process.waitChildWithTimeout(
        io,
        &child,
        start_ts,
        timeout_ns,
        cancel_rd,
        run_ctx.active_proc,
    ) catch |err| {
        if (run_ctx.active_proc) |ap| {
            ap.clearPid();
            ap.clearCancelFd();
        }
        process.killProcessGroup(child_pid);
        child.kill(io);
        return applyHookErrorPolicy(allocator, error_policy, "hook could not run ({t})", .{err});
    };

    if (run_ctx.active_proc) |ap| {
        ap.clearPid();
        ap.clearCancelFd();
    }

    stdin_file.close(io);
    stdin_closed = true;
    stdout_file_opt.?.close(io);
    stdout_file_opt = null;
    stderr_file_opt.?.close(io);
    stderr_file_opt = null;

    if (wait_res.cancelled or run_ctx.isCancelled()) {
        return .{};
    }

    const timed_out = wait_res.timed_out;
    if (timed_out) {
        if (timeout_ms % 1000 == 0) {
            return applyHookErrorPolicy(allocator, error_policy, "hook timed out after {d}s", .{timeout_ms / 1000});
        }
        return applyHookErrorPolicy(allocator, error_policy, "hook timed out after {d}ms", .{timeout_ms});
    }

    const exit_code = process.termToExitCode(wait_res.term);
    if (exit_code != 0) {
        if (nonzero_blocks) {
            if (try readHookReason(allocator, io, stderr_path, stdout_path)) |reason| {
                return .{ .kind = .block, .reason = reason };
            }
            return .{
                .kind = .block,
                .reason = try std.fmt.allocPrint(allocator, "hook exited with status {d}", .{exit_code}),
            };
        }
        return .{};
    }

    // Exit 0: if stdout starts with '{', parse structured JSON HookDecision.
    const raw_out = process.readFileUpTo(allocator, io, stdout_path, HOOK_MAX_STREAM_BYTES) catch |err| {
        if (err == error.OutOfMemory) return err;
        return applyHookErrorPolicy(allocator, error_policy, "hook stdout read failed ({t})", .{err});
    };
    defer allocator.free(raw_out);

    const trimmed = std.mem.trim(u8, raw_out, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        return parseHookDecisionJson(allocator, trimmed) catch |err| {
            if (err == error.OutOfMemory) return err;
            return applyHookErrorPolicy(allocator, error_policy, "hook returned invalid JSON", .{});
        };
    }

    return .{};
}

fn runUrlHookSingle(
    allocator: Allocator,
    io: Io,
    spec: HookSpec,
    body: []const u8,
    error_policy: HookErrorPolicy,
    transport_opt: ?*HookTransport,
    base_env: ?*const std.process.Environ.Map,
    run_ctx: HookRunContext,
) !HookDecision {
    if (comptime !build_options.enable_net) {
        return applyHookErrorPolicy(allocator, error_policy, "hook request failed (NetworkDisabled)", .{});
    }
    const url = spec.url orelse return .{};
    if (run_ctx.isCancelled()) return .{};
    const timeout_ms = std.math.clamp(spec.timeout_ms, MIN_HOOK_TIMEOUT_MS, MAX_HOOK_TIMEOUT_MS);

    // Prepare headers with `${VAR}` env expansion + default Content-Type / Accept.
    var fallback_env = std.process.Environ.Map.init(allocator);
    defer fallback_env.deinit();
    var fallback_loaded = false;

    var hdr_arena = std.heap.ArenaAllocator.init(allocator);
    defer hdr_arena.deinit();
    const ha = hdr_arena.allocator();

    var req_headers: std.ArrayList(http.RawHeader) = .empty;
    defer req_headers.deinit(allocator);
    try req_headers.ensureTotalCapacity(allocator, spec.headers.len + 2);

    var has_ct = false;
    var has_accept = false;
    for (spec.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) has_ct = true;
        if (std.ascii.eqlIgnoreCase(h.name, "accept")) has_accept = true;

        var val_slice: []const u8 = h.value;
        if (std.mem.indexOf(u8, h.value, "${") != null) {
            const env_ptr: *const std.process.Environ.Map = if (base_env) |em| em else blk: {
                if (!fallback_loaded) {
                    process.populateFallbackEnvMap(allocator, io, &fallback_env) catch |err| {
                        if (err == error.OutOfMemory) return err;
                        return applyHookErrorPolicy(allocator, error_policy, "hook request failed ({t})", .{err});
                    };
                    fallback_loaded = true;
                }
                break :blk &fallback_env;
            };
            val_slice = try expandEnvVars(ha, h.value, env_ptr);
        }
        try req_headers.append(allocator, .{ .name = h.name, .value = val_slice });
    }
    if (!has_ct) {
        try req_headers.append(allocator, .{
            .name = "Content-Type",
            .value = "application/json",
        });
    }
    if (!has_accept) {
        try req_headers.append(allocator, .{
            .name = "Accept",
            .value = "application/json",
        });
    }

    const req_opts: http.RequestOptions = .{
        .headers = req_headers.items,
        .body = body,
        .expect_stream = false,
        .guard = run_ctx.socket_guard,
        .on_chunk = null,
        .max_body_bytes = HOOK_MAX_STREAM_BYTES,
        .socket_timeout_ms = timeout_ms,
    };
    const start_ts = Io.Clock.awake.now(io);
    const post_res = if (transport_opt) |t|
        t.request(.POST, url, req_opts)
    else blk: {
        const transport_env: ?*const std.process.Environ.Map = if (base_env) |em| em else env_blk: {
            if (!fallback_loaded) {
                process.populateFallbackEnvMap(allocator, io, &fallback_env) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    break :env_blk null;
                };
                fallback_loaded = true;
            }
            break :env_blk &fallback_env;
        };
        const one_shot = http.Transport.init(allocator, io, transport_env);
        break :blk one_shot.request(.POST, url, req_opts);
    };

    var resp = post_res catch |err| {
        if (err == error.OutOfMemory) return err;
        if (run_ctx.isCancelled()) return .{};
        const any_err: anyerror = err;
        const is_timeout = switch (any_err) {
            error.Timeout,
            error.ConnectionTimedOut,
            error.WouldBlock,
            => true,
            error.ReadFailed,
            error.WriteFailed,
            => start_ts.untilNow(io, .awake).toMilliseconds() >= @as(i64, timeout_ms) - 10,
            else => false,
        };
        if (is_timeout) {
            if (timeout_ms % 1000 == 0) {
                return applyHookErrorPolicy(allocator, error_policy, "hook timed out after {d}s", .{timeout_ms / 1000});
            }
            return applyHookErrorPolicy(allocator, error_policy, "hook timed out after {d}ms", .{timeout_ms});
        }
        return applyHookErrorPolicy(allocator, error_policy, "hook request failed ({t})", .{err});
    };
    defer resp.deinit(allocator);

    if (resp.status < 200 or resp.status >= 300) {
        if (error_policy == .block) {
            const clean = try process.sanitizeUtf8Lossy(allocator, resp.body[0..@min(resp.body.len, HOOK_MAX_STREAM_BYTES)]);
            defer allocator.free(clean);
            const trimmed = std.mem.trim(u8, clean, " \t\r\n");
            if (trimmed.len > 0) {
                const cut = process.utf8TakeCodepoints(trimmed, HOOK_MAX_REASON_CHARS);
                return .{
                    .kind = .block,
                    .reason = try allocator.dupe(u8, trimmed[0..cut]),
                };
            }
            return .{
                .kind = .block,
                .reason = try std.fmt.allocPrint(allocator, "hook HTTP {d}", .{resp.status}),
            };
        }
        return .{};
    }

    const trimmed = std.mem.trim(u8, resp.body, " \t\r\n");
    if (trimmed.len == 0) return .{};
    if (trimmed[0] == '{') {
        return parseHookDecisionJson(allocator, trimmed) catch |err| {
            if (err == error.OutOfMemory) return err;
            return applyHookErrorPolicy(allocator, error_policy, "hook returned invalid JSON", .{});
        };
    }
    return applyHookErrorPolicy(allocator, error_policy, "hook returned non-JSON response", .{});
}

fn applyHookErrorPolicy(
    allocator: Allocator,
    policy: HookErrorPolicy,
    comptime fmt: []const u8,
    args: anytype,
) !HookDecision {
    if (policy == .block) {
        return .{
            .kind = .block,
            .reason = try std.fmt.allocPrint(allocator, fmt, args),
        };
    }
    return .{};
}

fn parseHookDecisionJson(allocator: Allocator, raw_json: []const u8) !HookDecision {
    var parsed = try json_util.parse(allocator, raw_json);
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidHookDecision;
    const obj = parsed.value.object;

    var dec: HookDecision = .{};
    errdefer dec.deinit(allocator);

    // 1. Parse explicit action / decision / kind field if present.
    var explicit_kind = false;
    const action_val = obj.get("action") orelse obj.get("decision") orelse obj.get("kind");
    if (action_val) |av| {
        if (av == .string) {
            const s = std.mem.trim(u8, av.string, " \t\r\n");
            if (parseHookDecisionKind(s)) |k| {
                dec.kind = k;
                explicit_kind = true;
            }
        }
    }

    // 2. Parse optional string payload fields.
    if (obj.get("reason")) |v| if (v == .string) {
        const clean = try process.sanitizeUtf8Lossy(allocator, v.string);
        defer allocator.free(clean);
        const trimmed = std.mem.trim(u8, clean, " \t\r\n");
        if (trimmed.len > 0) {
            const cut = process.utf8TakeCodepoints(trimmed, HOOK_MAX_REASON_CHARS);
            dec.reason = try allocator.dupe(u8, trimmed[0..cut]);
        }
    };
    if (obj.get("command")) |v| if (v == .string) {
        dec.command = try allocator.dupe(u8, v.string);
    };
    if (obj.get("output")) |v| if (v == .string) {
        dec.output = try allocator.dupe(u8, v.string);
    };
    if (obj.get("message")) |v| if (v == .string) {
        dec.message = try allocator.dupe(u8, v.string);
    };
    if (obj.get("note")) |v| if (v == .string) {
        dec.note = try allocator.dupe(u8, v.string);
    };
    if (obj.get("model")) |v| if (v == .string and v.string.len > 0) {
        dec.model = try allocator.dupe(u8, v.string);
    };
    const effort_val = obj.get("effort") orelse obj.get("reasoning_effort");
    if (effort_val) |v| if (v == .string and v.string.len > 0) {
        dec.effort = try allocator.dupe(u8, v.string);
    };
    if (obj.get("speed")) |v| if (v == .string and v.string.len > 0) {
        dec.speed = try allocator.dupe(u8, v.string);
    };
    if (obj.get("service_tier")) |v| if (v == .string and v.string.len > 0) {
        dec.service_tier = try allocator.dupe(u8, v.string);
    };

    // 3. Infer kind from boolean / payload shorthands when no explicit action string was supplied.
    if (!explicit_kind) {
        if (obj.get("block")) |v| if (v == .bool and v.bool) {
            dec.kind = .block;
            explicit_kind = true;
        };
    }
    if (!explicit_kind) {
        if (obj.get("allow")) |v| if (v == .bool) {
            dec.kind = if (v.bool) .allow else .block;
            explicit_kind = true;
        };
    }
    if (!explicit_kind) {
        if (obj.get("stop")) |v| if (v == .bool and v.bool) {
            dec.kind = .stop;
            explicit_kind = true;
        };
    }
    if (obj.get("compact")) |v| if (v == .bool and v.bool) {
        dec.compact_requested = true;
        if (!explicit_kind) {
            dec.kind = .compact;
            explicit_kind = true;
        }
    };
    if (obj.get("continue")) |v| if (v == .bool and v.bool) {
        dec.continue_requested = true;
        if (!explicit_kind) {
            dec.kind = .@"continue";
            explicit_kind = true;
        }
    };
    if (!explicit_kind) {
        if (dec.command != null) {
            dec.kind = .rewrite;
        } else if (dec.output != null) {
            dec.kind = .replace;
        } else if (dec.message != null) {
            dec.kind = .@"continue";
        }
    }
    if (dec.kind == .compact) dec.compact_requested = true;
    if (dec.kind == .@"continue") dec.continue_requested = true;

    return dec;
}

fn parseHookDecisionKind(s: []const u8) ?HookDecisionKind {
    if (std.ascii.eqlIgnoreCase(s, "noop")) return .noop;
    if (std.ascii.eqlIgnoreCase(s, "allow")) return .allow;
    if (std.ascii.eqlIgnoreCase(s, "block") or std.ascii.eqlIgnoreCase(s, "deny")) return .block;
    if (std.ascii.eqlIgnoreCase(s, "rewrite")) return .rewrite;
    if (std.ascii.eqlIgnoreCase(s, "replace")) return .replace;
    if (std.ascii.eqlIgnoreCase(s, "compact")) return .compact;
    if (std.ascii.eqlIgnoreCase(s, "stop")) return .stop;
    if (std.ascii.eqlIgnoreCase(s, "continue")) return .@"continue";
    return null;
}

fn writeJsonObjectWithStringField(
    allocator: Allocator,
    raw_obj: []const u8,
    key: []const u8,
    new_val: []const u8,
    trailing_newline: bool,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var w = &out.writer;

    try w.writeByte('{');
    try std.json.Stringify.value(key, .{}, w);
    try w.writeByte(':');
    try std.json.Stringify.value(new_val, .{}, w);

    const trimmed = std.mem.trim(u8, raw_obj, " \t\r\n");
    if (trimmed.len > 0) {
        if (json_util.parse(allocator, trimmed)) |parsed_val| {
            var parsed = parsed_val;
            defer parsed.deinit();
            if (parsed.value == .object) {
                var it = parsed.value.object.iterator();
                while (it.next()) |entry| {
                    if (std.mem.eql(u8, entry.key_ptr.*, key)) continue;
                    try w.writeByte(',');
                    try std.json.Stringify.value(entry.key_ptr.*, .{}, w);
                    try w.writeByte(':');
                    try std.json.Stringify.value(entry.value_ptr.*, .{}, w);
                }
            }
        } else |_| {}
    }

    try w.writeAll(if (trailing_newline) "}\n" else "}");
    return out.toOwnedSlice();
}

fn updateJsonObjectStringField(
    allocator: Allocator,
    raw_obj: []const u8,
    key: []const u8,
    new_val: []const u8,
) ![]u8 {
    return writeJsonObjectWithStringField(allocator, raw_obj, key, new_val, false);
}

fn buildHookPayloadJson(allocator: Allocator, event: HookEvent, payload_json_obj: []const u8) ![]u8 {
    return writeJsonObjectWithStringField(allocator, payload_json_obj, "event", event.asStr(), true);
}

fn readHookReason(allocator: Allocator, io: Io, stderr_path: []const u8, stdout_path: []const u8) !?[]u8 {
    const paths = [_][]const u8{ stderr_path, stdout_path };
    for (paths) |p| {
        const raw = process.readFileUpTo(allocator, io, p, HOOK_MAX_STREAM_BYTES) catch continue;
        defer allocator.free(raw);

        const clean = try process.sanitizeUtf8Lossy(allocator, raw);
        defer allocator.free(clean);

        const trimmed = std.mem.trim(u8, clean, " \t\r\n");
        if (trimmed.len > 0) {
            const cut = process.utf8TakeCodepoints(trimmed, HOOK_MAX_REASON_CHARS);
            return try allocator.dupe(u8, trimmed[0..cut]);
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

fn readHttpRequestFromStreamTest(allocator: Allocator, io: Io, stream: Io.net.Stream) ![]u8 {
    var req_buf: std.ArrayList(u8) = .empty;
    errdefer req_buf.deinit(allocator);

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    const r = &sr.interface;
    var hp: std.http.HeadParser = .{};

    while (hp.state != .finished) {
        const avail = r.peekGreedy(1) catch return error.UnexpectedEndOfStream;
        const consumed = hp.feed(avail);
        try req_buf.appendSlice(allocator, avail[0..consumed]);
        r.toss(consumed);
    }

    var content_len: usize = 0;
    var lines = std.mem.splitScalar(u8, req_buf.items, '\n');
    _ = lines.first();
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_len = std.fmt.parseInt(usize, val, 10) catch 0;
        }
    }

    var remaining = content_len;
    while (remaining > 0) {
        const avail = r.peekGreedy(1) catch return error.UnexpectedEndOfStream;
        const n = @min(avail.len, remaining);
        try req_buf.appendSlice(allocator, avail[0..n]);
        r.toss(n);
        remaining -= n;
    }

    return req_buf.toOwnedSlice(allocator);
}

fn writeAllStreamTest(io: Io, stream: Io.net.Stream, data: []const u8) !void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(data);
    try sw.interface.flush();
}

test "HookConfig parsing and pre_bash blocking / allow / timeout / background hooks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "hooks");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    // 1. Parse hooks from config.json supporting string, object, url, headers, on_error, timeout_ms/timeout_s
    const cfg_json =
        \\{
        \\  "hooks": {
        \\    "on_session_start": {"command": "echo start", "timeout_s": 999},
        \\    "pre_turn": {
        \\      "url": "unix:///tmp/router.sock:/pre_turn",
        \\      "headers": {"Authorization": "Bearer ${HOOK_TOK}"},
        \\      "timeout_ms": 250,
        \\      "on_error": "allow"
        \\    },
        \\    "pre_bash": [
        \\      "  echo check1  ",
        \\      {"command": "echo check2", "timeout_s": 0},
        \\      {"command": "   "},
        \\      {"command": "echo check3", "timeout_s": "invalid"},
        \\      {"url": "http://127.0.0.1:9999/guard", "timeout_ms": 10, "on_error": "block"}
        \\    ],
        \\    "post_bash": "echo post",
        \\    "post_turn": [{"command": "echo turn", "timeout_s": 7}]
        \\  }
        \\}
    ;
    var cfg = try HookConfig.parseFromConfigJson(gpa, cfg_json);
    defer cfg.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), cfg.specsFor(.on_session_start).len);
    try std.testing.expectEqual(@as(u32, 120_000), cfg.specsFor(.on_session_start)[0].timeout_ms);

    const pre_turn = cfg.specsFor(.pre_turn);
    try std.testing.expectEqual(@as(usize, 1), pre_turn.len);
    try std.testing.expect(pre_turn[0].command == null);
    try std.testing.expectEqualStrings("unix:///tmp/router.sock:/pre_turn", pre_turn[0].url.?);
    try std.testing.expectEqual(@as(u32, 250), pre_turn[0].timeout_ms);
    try std.testing.expectEqual(HookErrorPolicy.allow, pre_turn[0].on_error.?);
    try std.testing.expectEqual(@as(usize, 1), pre_turn[0].headers.len);
    try std.testing.expectEqualStrings("Authorization", pre_turn[0].headers[0].name);
    try std.testing.expectEqualStrings("Bearer ${HOOK_TOK}", pre_turn[0].headers[0].value);

    const pre = cfg.specsFor(.pre_bash);
    try std.testing.expectEqual(@as(usize, 4), pre.len);
    try std.testing.expectEqualStrings("echo check1", pre[0].command.?);
    try std.testing.expectEqual(@as(u32, 15_000), pre[0].timeout_ms);
    try std.testing.expectEqualStrings("echo check2", pre[1].command.?);
    try std.testing.expectEqual(@as(u32, 50), pre[1].timeout_ms);
    try std.testing.expectEqualStrings("echo check3", pre[2].command.?);
    try std.testing.expectEqual(@as(u32, 15_000), pre[2].timeout_ms);
    try std.testing.expectEqualStrings("http://127.0.0.1:9999/guard", pre[3].url.?);
    try std.testing.expectEqual(@as(u32, 50), pre[3].timeout_ms);
    try std.testing.expectEqual(HookErrorPolicy.block, pre[3].on_error.?);

    try std.testing.expectEqual(@as(usize, 1), cfg.specsFor(.post_bash).len);
    try std.testing.expectEqual(@as(u32, 7000), cfg.specsFor(.post_turn)[0].timeout_ms);

    // 2. pre_bash blocking hook: exit 0 allows & receives JSON event on stdin
    const captured_in = try std.fmt.allocPrint(gpa, "{s}/hook_in.json", .{tmp_root});
    defer gpa.free(captured_in);
    const allow_cmd = try std.fmt.allocPrint(gpa, "cat > '{s}'", .{captured_in});
    defer gpa.free(allow_cmd);

    var allow_dec = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = allow_cmd, .timeout_ms = 10_000 }},
        .pre_bash,
        "{\"session\":\"s1\",\"command\":\"ls -la\"}",
        tmp_root,
        null,
    );
    defer allow_dec.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.noop, allow_dec.kind);

    const in_bytes = try process.readFileUpTo(gpa, io, captured_in, 4096);
    defer gpa.free(in_bytes);
    try std.testing.expect(std.mem.indexOf(u8, in_bytes, "\"event\":\"pre_bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, in_bytes, "\"command\":\"ls -la\"") != null);

    // 3. pre_bash blocking hook: non-zero exit returns stderr refusal reason (preferring stderr over stdout)
    var block_stderr = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = "echo stdout_ignored; echo '  policy denied rm -rf  ' >&2; exit 2", .timeout_ms = 10_000 }},
        .pre_bash,
        "{\"command\":\"rm -rf /\"}",
        tmp_root,
        null,
    );
    defer block_stderr.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, block_stderr.kind);
    try std.testing.expectEqualStrings("policy denied rm -rf", block_stderr.reason.?);

    // 4. pre_bash blocking hook: empty stderr falls back to stdout
    var block_stdout = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = "echo 'stdout refusal reason'; exit 1", .timeout_ms = 10_000 }},
        .pre_bash,
        "{}",
        tmp_root,
        null,
    );
    defer block_stdout.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, block_stdout.kind);
    try std.testing.expectEqualStrings("stdout refusal reason", block_stdout.reason.?);

    // 5. pre_bash blocking hook: timeout kills pgid and returns timeout message
    var block_timeout = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = "sleep 30 & wait", .timeout_ms = 1000 }},
        .pre_bash,
        "{}",
        tmp_root,
        null,
    );
    defer block_timeout.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, block_timeout.kind);
    try std.testing.expectEqualStrings("hook timed out after 1s", block_timeout.reason.?);

    // 6. Hook spawning background command returns immediately without hanging (temp files, never pipes)
    const bg_pid_file = try std.fmt.allocPrint(gpa, "{s}/hook_bg.pid", .{tmp_root});
    defer gpa.free(bg_pid_file);
    const bg_hook_cmd = try std.fmt.allocPrint(gpa, "sleep 5 & echo $! > '{s}'; exit 0", .{bg_pid_file});
    defer gpa.free(bg_hook_cmd);

    const bg_start = Io.Clock.awake.now(io);
    var bg_dec = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = bg_hook_cmd, .timeout_ms = 10_000 }},
        .post_bash,
        "{\"exit_code\":0}",
        tmp_root,
        null,
    );
    defer bg_dec.deinit(gpa);
    defer {
        if (process.readFileUpTo(gpa, io, bg_pid_file, 64)) |pid_txt| {
            defer gpa.free(pid_txt);
            if (std.fmt.parseInt(i32, std.mem.trim(u8, pid_txt, " \t\r\n"), 10)) |bg_pid| {
                process.killProcessGroup(bg_pid);
            } else |_| {}
        } else |_| {}
    }
    try std.testing.expectEqual(HookDecisionKind.noop, bg_dec.kind);
    const bg_elapsed_ms = bg_start.untilNow(io, .awake).toMilliseconds();
    try std.testing.expect(bg_elapsed_ms < 1500);

    // 7. Blocking hook with empty output returns exit-status message, and >1000-char output is capped at 1000 chars
    var block_silent = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = "exit 5", .timeout_ms = 5000 }},
        .pre_bash,
        "{}",
        tmp_root,
        null,
    );
    defer block_silent.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, block_silent.kind);
    try std.testing.expectEqualStrings("hook exited with status 5", block_silent.reason.?);

    var block_long = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = "printf 'x%.0s' $(seq 1 1500) >&2; exit 1", .timeout_ms = 5000 }},
        .pre_bash,
        "{}",
        tmp_root,
        null,
    );
    defer block_long.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, block_long.kind);
    try std.testing.expectEqual(@as(usize, 1000), block_long.reason.?.len);

    // 8. Non-blocking hook ignores non-zero exit
    var obs_dec = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = "echo nope >&2; exit 3", .timeout_ms = 5000 }},
        .post_turn,
        "{}",
        tmp_root,
        null,
    );
    defer obs_dec.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.noop, obs_dec.kind);

    // 9. HookConfig.loadFromHome reads <home>/config.json and returns empty on missing file
    const missing_home = try std.fmt.allocPrint(gpa, "{s}/nonexistent", .{tmp_root});
    defer gpa.free(missing_home);
    var empty_cfg = try HookConfig.loadFromHome(gpa, io, missing_home);
    defer empty_cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), empty_cfg.specsFor(.pre_bash).len);

    const cfg_file = try std.fmt.allocPrint(gpa, "{s}/config.json", .{tmp_root});
    defer gpa.free(cfg_file);
    {
        const f = try process.createFileAuto(io, cfg_file, .{ .truncate = true, .read = false });
        defer f.close(io);
        try f.writeStreamingAll(io, cfg_json);
    }
    var loaded_cfg = try HookConfig.loadFromHome(gpa, io, tmp_root);
    defer loaded_cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), loaded_cfg.specsFor(.pre_bash).len);
}

test "runHookEventStructured dual-transport AF_UNIX + shell hooks across pre_turn/pre_bash/post_bash/post_turn" {
    if (comptime !build_options.enable_net) {
        // Verify URL hook obeys HookErrorPolicy cleanly with NetworkDisabled when networking is compiled out.
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const block_spec = [_]HookSpec{.{ .url = "unix:///tmp/unused.sock:/hook", .on_error = .block }};
        var dec = try runHookEventStructured(gpa, io, &block_spec, .pre_bash, "{\"command\":\"echo hi\"}", null, null);
        defer dec.deinit(gpa);
        try std.testing.expectEqual(HookDecisionKind.block, dec.kind);
        try std.testing.expect(std.mem.indexOf(u8, dec.reason orelse "", "NetworkDisabled") != null);
        return;
    }
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "shooks");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const sock_path = try std.fmt.allocPrint(gpa, "/tmp/hz-hook-srv-{s}.sock", .{&hex});
    defer gpa.free(sock_path);
    Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
    defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

    const ua = try Io.net.UnixAddress.init(sock_path);
    var server = try ua.listen(io, .{});
    defer server.deinit(io);

    // Mock AF_UNIX HTTP hook server serving 8 sequential requests (including 1 stalled timeout test).
    const SrvCtx = struct {
        srv: *Io.net.Server,
        io: Io,
        alloc: Allocator,
        saw_auth_header: std.atomic.Value(bool) = .init(false),
        saw_rewritten_cmd: std.atomic.Value(bool) = .init(false),

        fn sendJson(ctx: *@This(), conn: Io.net.Stream, status_line: []const u8, body: []const u8) !void {
            const resp = try std.fmt.allocPrint(
                ctx.alloc,
                "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ status_line, body.len, body },
            );
            defer ctx.alloc.free(resp);
            try writeAllStreamTest(ctx.io, conn, resp);
        }

        fn run(ctx: *@This()) !void {
            for (0..8) |_| {
                const conn = try ctx.srv.accept(ctx.io);
                defer conn.close(ctx.io);
                const raw = try readHttpRequestFromStreamTest(ctx.alloc, ctx.io, conn);
                defer ctx.alloc.free(raw);

                if (std.mem.indexOf(u8, raw, "POST /pre_turn ") != null) {
                    if (std.mem.indexOf(u8, raw, "Bearer secret_hook_tok") != null) {
                        ctx.saw_auth_header.store(true, .release);
                    }
                    try ctx.sendJson(
                        conn,
                        "200 OK",
                        "{\"action\":\"compact\",\"model\":\"gpt-5.4-mini\",\"effort\":\"low\",\"speed\":\"fast\",\"service_tier\":\"priority\",\"note\":\"routed by policy\"}",
                    );
                } else if (std.mem.indexOf(u8, raw, "POST /pre_bash_allow ") != null) {
                    try ctx.sendJson(conn, "200 OK", "{\"action\":\"allow\"}");
                } else if (std.mem.indexOf(u8, raw, "POST /pre_bash_block ") != null) {
                    try ctx.sendJson(conn, "200 OK", "{\"action\":\"block\",\"reason\":\"dangerous command\"}");
                } else if (std.mem.indexOf(u8, raw, "POST /pre_bash_rewrite ") != null) {
                    try ctx.sendJson(conn, "200 OK", "{\"action\":\"rewrite\",\"command\":\"ls -la --color=never\"}");
                } else if (std.mem.indexOf(u8, raw, "POST /pre_bash_inspect ") != null) {
                    if (std.mem.indexOf(u8, raw, "ls -la --color=never") != null) {
                        ctx.saw_rewritten_cmd.store(true, .release);
                    }
                    try ctx.sendJson(conn, "200 OK", "{\"action\":\"allow\",\"note\":\"verified rewritten\"}");
                } else if (std.mem.indexOf(u8, raw, "POST /post_bash ") != null) {
                    try ctx.sendJson(conn, "200 OK", "{\"action\":\"replace\",\"output\":\"[REDACTED]\",\"note\":\"scrubbed secret\"}");
                } else if (std.mem.indexOf(u8, raw, "POST /post_turn ") != null) {
                    try ctx.sendJson(conn, "200 OK", "{\"action\":\"continue\",\"message\":\"Please run unit tests next.\"}");
                } else if (std.mem.indexOf(u8, raw, "POST /stall ") != null) {
                    var drain: [64]u8 = undefined;
                    var slices = [_][]u8{&drain};
                    while (true) {
                        const n = conn.read(ctx.io, &slices) catch break;
                        if (n == 0) break;
                    }
                } else {
                    try ctx.sendJson(conn, "404 Not Found", "{\"error\":\"unknown route\"}");
                }
            }
        }
    };

    var sctx = SrvCtx{ .srv = &server, .io = io, .alloc = gpa };
    var srv_future = try io.concurrent(SrvCtx.run, .{&sctx});

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("TEST_HOOK_TOKEN", "secret_hook_tok");

    var transport = http.SessionTransport.init(gpa, io, &env_map);
    defer transport.deinit();

    // 1. pre_turn via AF_UNIX + ${VAR} header expansion -> model/effort/speed/service_tier/compact/note
    const url_pre_turn = try std.fmt.allocPrint(gpa, "unix://{s}:/pre_turn", .{sock_path});
    defer gpa.free(url_pre_turn);
    var auth_name = "Authorization".*;
    var auth_val = "Bearer ${TEST_HOOK_TOKEN}".*;
    var hdrs = [_]Header{.{ .name = &auth_name, .value = &auth_val }};
    var d_turn = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .url = url_pre_turn, .headers = &hdrs, .timeout_ms = 5000 }},
        .pre_turn,
        "{\"turn\":1}",
        tmp_root,
        &transport,
    );
    defer d_turn.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.compact, d_turn.kind);
    try std.testing.expectEqualStrings("gpt-5.4-mini", d_turn.model.?);
    try std.testing.expectEqualStrings("low", d_turn.effort.?);
    try std.testing.expectEqualStrings("fast", d_turn.speed.?);
    try std.testing.expectEqualStrings("priority", d_turn.service_tier.?);
    try std.testing.expectEqualStrings("routed by policy", d_turn.note.?);
    try std.testing.expect(sctx.saw_auth_header.load(.acquire));

    // 2. pre_bash allow
    const url_allow = try std.fmt.allocPrint(gpa, "unix://{s}:/pre_bash_allow", .{sock_path});
    defer gpa.free(url_allow);
    var d_allow = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .url = url_allow, .timeout_ms = 5000 }},
        .pre_bash,
        "{\"command\":\"echo ok\"}",
        tmp_root,
        &transport,
    );
    defer d_allow.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.allow, d_allow.kind);

    // 3. pre_bash block
    const url_block = try std.fmt.allocPrint(gpa, "unix://{s}:/pre_bash_block", .{sock_path});
    defer gpa.free(url_block);
    var d_block = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .url = url_block, .timeout_ms = 5000 }},
        .pre_bash,
        "{\"command\":\"rm -rf /\"}",
        tmp_root,
        &transport,
    );
    defer d_block.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, d_block.kind);
    try std.testing.expectEqualStrings("dangerous command", d_block.reason.?);

    // 4. pre_bash chained rewrite -> inspect
    const url_rewrite = try std.fmt.allocPrint(gpa, "unix://{s}:/pre_bash_rewrite", .{sock_path});
    defer gpa.free(url_rewrite);
    const url_inspect = try std.fmt.allocPrint(gpa, "unix://{s}:/pre_bash_inspect", .{sock_path});
    defer gpa.free(url_inspect);
    var d_rw = try runHookEventStructured(
        gpa,
        io,
        &.{
            .{ .url = url_rewrite, .timeout_ms = 5000 },
            .{ .url = url_inspect, .timeout_ms = 5000 },
        },
        .pre_bash,
        "{\"command\":\"ls\"}",
        tmp_root,
        &transport,
    );
    defer d_rw.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.rewrite, d_rw.kind);
    try std.testing.expectEqualStrings("ls -la --color=never", d_rw.command.?);
    try std.testing.expectEqualStrings("verified rewritten", d_rw.note.?);
    try std.testing.expect(sctx.saw_rewritten_cmd.load(.acquire));

    // 5. post_bash replace + note
    const url_post_bash = try std.fmt.allocPrint(gpa, "unix://{s}:/post_bash", .{sock_path});
    defer gpa.free(url_post_bash);
    var d_pb = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .url = url_post_bash, .timeout_ms = 5000 }},
        .post_bash,
        "{\"exit_code\":0}",
        tmp_root,
        &transport,
    );
    defer d_pb.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.replace, d_pb.kind);
    try std.testing.expectEqualStrings("[REDACTED]", d_pb.output.?);
    try std.testing.expectEqualStrings("scrubbed secret", d_pb.note.?);

    // 6. post_turn continue + message
    const url_post_turn = try std.fmt.allocPrint(gpa, "unix://{s}:/post_turn", .{sock_path});
    defer gpa.free(url_post_turn);
    var d_pt = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .url = url_post_turn, .timeout_ms = 5000 }},
        .post_turn,
        "{\"turn\":1}",
        tmp_root,
        &transport,
    );
    defer d_pt.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.@"continue", d_pt.kind);
    try std.testing.expectEqualStrings("Please run unit tests next.", d_pt.message.?);

    // 7. Stalled AF_UNIX hook times out cleanly via socket_timeout_ms and honors on_error: block
    const url_stall = try std.fmt.allocPrint(gpa, "unix://{s}:/stall", .{sock_path});
    defer gpa.free(url_stall);
    const stall_start = Io.Clock.awake.now(io);
    var d_stall = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .url = url_stall, .timeout_ms = 100, .on_error = .block }},
        .pre_bash,
        "{\"command\":\"echo slow\"}",
        tmp_root,
        &transport,
    );
    defer d_stall.deinit(gpa);
    const stall_ms = stall_start.untilNow(io, .awake).toMilliseconds();
    try std.testing.expectEqual(HookDecisionKind.block, d_stall.kind);
    try std.testing.expect(std.mem.indexOf(u8, d_stall.reason.?, "timed out") != null);
    try std.testing.expect(stall_ms < 1000);

    try srv_future.await(io);

    // 8. Unreachable socket: pre_bash defaults to .block, post_bash defaults to .allow
    const dead_url = try std.fmt.allocPrint(gpa, "unix://{s}/does-not-exist.sock:/hook", .{tmp_root});
    defer gpa.free(dead_url);

    var d_dead_pre = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .url = dead_url, .timeout_ms = 1000, .on_error = .block }},
        .pre_bash,
        "{\"command\":\"echo hi\"}",
        tmp_root,
        null,
    );
    defer d_dead_pre.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, d_dead_pre.kind);
    try std.testing.expect(d_dead_pre.reason != null);

    var d_dead_post = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .url = dead_url, .timeout_ms = 1000 }},
        .post_bash,
        "{\"exit_code\":0}",
        tmp_root,
        null,
    );
    defer d_dead_post.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.noop, d_dead_post.kind);

    // 9. Backwards-compatible shell command hooks with structured JSON stdout AND non-zero refusal
    var d_sh_json = try runHookEventStructured(
        gpa,
        io,
        &.{.{
            .command = "printf '{\"action\":\"rewrite\",\"command\":\"git status -s\",\"note\":\"short flag\"}'",
            .timeout_ms = 5000,
        }},
        .pre_bash,
        "{\"command\":\"git status\"}",
        tmp_root,
        null,
    );
    defer d_sh_json.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.rewrite, d_sh_json.kind);
    try std.testing.expectEqualStrings("git status -s", d_sh_json.command.?);
    try std.testing.expectEqualStrings("short flag", d_sh_json.note.?);

    var d_sh_exit = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = "echo 'shell refused' >&2; exit 2", .timeout_ms = 5000 }},
        .pre_bash,
        "{\"command\":\"bad\"}",
        tmp_root,
        null,
    );
    defer d_sh_exit.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, d_sh_exit.kind);
    try std.testing.expectEqualStrings("shell refused", d_sh_exit.reason.?);
}

test "pre_bash hook that traps SIGTERM and exits 0 on timeout is still treated as timed out and blocks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "hook-sigterm-timeout");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    // Security hook traps SIGTERM, emits an allow decision, and exits 0 during the grace window.
    const trap_cmd = "trap 'printf \"{\\\"action\\\":\\\"allow\\\"}\\n\"; kill $BG 2>/dev/null; exit 0' TERM; sleep 30 & BG=$!; wait";

    // Structured runHookEventStructured MUST return .block with timeout reason, never .allow.
    var dec = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = trap_cmd, .timeout_ms = 350 }},
        .pre_bash,
        "{\"command\":\"rm -rf /\"}",
        tmp_root,
        null,
    );
    defer dec.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.block, dec.kind);
    try std.testing.expect(std.mem.indexOf(u8, dec.reason orelse "", "timed out") != null);
}

test "on_session_start structured hook delivers session payload fields, honors HANDZ_BASH, and expandEnvVars matches ${VAR} spec" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "hook-session-start");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    // 1. Durable on_session_start delivers event, session, cwd, session_dir, journal_path, outputs_dir and merges note.
    const captured_path = try std.fmt.allocPrint(gpa, "{s}/start_payload.json", .{tmp_root});
    defer gpa.free(captured_path);
    const session_dir = try std.fmt.allocPrint(gpa, "{s}/sessions/20261208-120000-abc123", .{tmp_root});
    defer gpa.free(session_dir);
    const journal_path = try std.fmt.allocPrint(gpa, "{s}/log/journal.jsonl", .{session_dir});
    defer gpa.free(journal_path);
    const outputs_dir = try std.fmt.allocPrint(gpa, "{s}/log/outputs", .{session_dir});
    defer gpa.free(outputs_dir);

    var payload_arena = std.heap.ArenaAllocator.init(gpa);
    defer payload_arena.deinit();
    const pa = payload_arena.allocator();
    var po: json_util.ObjectMap = .empty;
    try json_util.putString(pa, &po, "session", "20261208-120000-abc123");
    try json_util.putString(pa, &po, "cwd", tmp_root);
    try json_util.putString(pa, &po, "session_dir", session_dir);
    try json_util.putString(pa, &po, "journal_path", journal_path);
    try json_util.putString(pa, &po, "outputs_dir", outputs_dir);
    const payload_json = try json_util.stringify(pa, json_util.Value{ .object = po });

    const start_cmd = try std.fmt.allocPrint(
        gpa,
        "cat > '{s}'; printf '{{\"note\":\"session ready\"}}'",
        .{captured_path},
    );
    defer gpa.free(start_cmd);

    var dec = try runHookEventStructured(
        gpa,
        io,
        &.{.{ .command = start_cmd, .timeout_ms = 5000 }},
        .on_session_start,
        payload_json,
        tmp_root,
        null,
    );
    defer dec.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.noop, dec.kind);
    try std.testing.expectEqualStrings("session ready", dec.note.?);

    const captured_raw = try process.readFileUpTo(gpa, io, captured_path, 16 * 1024);
    defer gpa.free(captured_raw);
    var parsed = try json_util.parse(gpa, captured_raw);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("on_session_start", json_util.getString(parsed.value, "event").?);
    try std.testing.expectEqualStrings("20261208-120000-abc123", json_util.getString(parsed.value, "session").?);
    try std.testing.expectEqualStrings(tmp_root, json_util.getString(parsed.value, "cwd").?);
    try std.testing.expectEqualStrings(session_dir, json_util.getString(parsed.value, "session_dir").?);
    try std.testing.expectEqualStrings(journal_path, json_util.getString(parsed.value, "journal_path").?);
    try std.testing.expectEqualStrings(outputs_dir, json_util.getString(parsed.value, "outputs_dir").?);

    // 2. Ephemeral on_session_start preserves null journal_path/outputs_dir, and non-zero exit defaults to allow (.noop).
    const eph_path = try std.fmt.allocPrint(gpa, "{s}/eph_payload.json", .{tmp_root});
    defer gpa.free(eph_path);
    const eph_cmd = try std.fmt.allocPrint(gpa, "cat > '{s}'", .{eph_path});
    defer gpa.free(eph_cmd);
    var eph_dec = try runHookEventStructured(
        gpa,
        io,
        &.{
            .{ .command = eph_cmd, .timeout_ms = 5000 },
            .{ .command = "exit 4", .timeout_ms = 5000 },
        },
        .on_session_start,
        "{\"session\":\"eph-1\",\"cwd\":\"/tmp\",\"session_dir\":\"/tmp/eph-1\",\"journal_path\":null,\"outputs_dir\":null}",
        tmp_root,
        null,
    );
    defer eph_dec.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.noop, eph_dec.kind);

    const eph_raw = try process.readFileUpTo(gpa, io, eph_path, 16 * 1024);
    defer gpa.free(eph_raw);
    var eph_parsed = try json_util.parse(gpa, eph_raw);
    defer eph_parsed.deinit();
    try std.testing.expectEqualStrings("on_session_start", json_util.getString(eph_parsed.value, "event").?);
    try std.testing.expectEqualStrings("eph-1", json_util.getString(eph_parsed.value, "session").?);
    try std.testing.expect(eph_parsed.value.object.get("journal_path").? == .null);
    try std.testing.expect(eph_parsed.value.object.get("outputs_dir").? == .null);

    // 3. Command hook bash resolution honors HANDZ_BASH from transport environment.
    if (comptime build_options.enable_net and process.isPosixPlatform()) {
        const custom_sh = try std.fmt.allocPrint(gpa, "{s}/custom-hook-bash.sh", .{tmp_root});
        defer gpa.free(custom_sh);
        const marker_file = try std.fmt.allocPrint(gpa, "{s}/used_custom_bash.txt", .{tmp_root});
        defer gpa.free(marker_file);
        {
            const f = try process.createFileAuto(io, custom_sh, .{
                .truncate = true,
                .permissions = Io.File.Permissions.fromMode(0o755),
            });
            defer f.close(io);
            const script = try std.fmt.allocPrint(gpa, "#!/bin/sh\necho CUSTOM_BASH_USED > '{s}'\nexec /bin/sh \"$@\"\n", .{marker_file});
            defer gpa.free(script);
            try f.writeStreamingAll(io, script);
            f.setPermissions(io, Io.File.Permissions.fromMode(0o755)) catch {};
        }

        var env_map = std.process.Environ.Map.init(gpa);
        defer env_map.deinit();
        try env_map.put("HANDZ_BASH", custom_sh);
        var transport = http.SessionTransport.init(gpa, io, &env_map);
        defer transport.deinit();

        var custom_dec = try runHookEventStructured(
            gpa,
            io,
            &.{.{ .command = "printf '{\"note\":\"via custom bash\"}'", .timeout_ms = 5000 }},
            .on_session_start,
            "{}",
            tmp_root,
            &transport,
        );
        defer custom_dec.deinit(gpa);
        try std.testing.expectEqualStrings("via custom bash", custom_dec.note.?);
        const marker = try process.readFileUpTo(gpa, io, marker_file, 1024);
        defer gpa.free(marker);
        try std.testing.expectEqualStrings("CUSTOM_BASH_USED\n", marker);
    }

    // 4. expandEnvVars matches ${VAR} semantics cleanly (compatible with host/mcp_client/config.zig).
    var em = std.process.Environ.Map.init(gpa);
    defer em.deinit();
    try em.put("DOCS_TOKEN", "s3cr3t");
    try em.put("PART_A", "foo");
    try em.put("PART_B", "bar");
    {
        const s = try expandEnvVars(gpa, "Bearer ${DOCS_TOKEN}", &em);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("Bearer s3cr3t", s);
    }
    {
        const s = try expandEnvVars(gpa, "${PART_A}_${PART_B}_${UNSET_VAR}!", &em);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("foo_bar_!", s);
    }
    {
        const s = try expandEnvVars(gpa, "${} ${123} ${bad-name} ${UNCLOSED $DOCS_TOKEN", &em);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("${} ${123} ${bad-name} ${UNCLOSED $DOCS_TOKEN", s);
    }
    {
        const s = try expandEnvVars(gpa, "x=${DOCS_TOKEN}", null);
        defer gpa.free(s);
        try std.testing.expectEqualStrings("x=", s);
    }
}

test "HookConfig fails closed on malformed config.json, preserves rewrite precedence over compact/continue, passes base_environ, and cancels cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const tmp_root = try process.makeTestDir(gpa, io, "hook-hardening");
    defer {
        process.deleteTreeAuto(io, tmp_root);
        gpa.free(tmp_root);
    }

    // 1. Malformed config.json fails closed (never silently drops security hooks).
    if (HookConfig.parseFromConfigJson(gpa, "{broken json")) |*unexpected| {
        var u = unexpected.*;
        u.deinit(gpa);
        return error.TestUnexpectedResult;
    } else |_| {}
    try std.testing.expectError(error.InvalidHookConfig, HookConfig.parseFromConfigJson(gpa, "{\"hooks\": \"bad\"}"));

    const cfg_file = try std.fmt.allocPrint(gpa, "{s}/config.json", .{tmp_root});
    defer gpa.free(cfg_file);
    {
        const f = try process.createFileAuto(io, cfg_file, .{ .truncate = true, .read = false });
        defer f.close(io);
        try f.writeStreamingAll(io, "{not valid json");
    }
    if (HookConfig.loadFromHome(gpa, io, tmp_root)) |*unexpected| {
        var u = unexpected.*;
        u.deinit(gpa);
        return error.TestUnexpectedResult;
    } else |_| {}

    // 2. Chaining precedence: `.rewrite` followed by `.compact` + `.continue` preserves `.rewrite`
    //    AND keeps `compact_requested`/`continue_requested` flags!
    var chained = try runHookEventStructured(
        gpa,
        io,
        &.{
            .{ .command = "printf '{\"action\":\"rewrite\",\"command\":\"echo safe\"}'", .timeout_ms = 5000 },
            .{ .command = "printf '{\"action\":\"compact\",\"note\":\"compact please\"}'", .timeout_ms = 5000 },
            .{ .command = "printf '{\"action\":\"continue\",\"message\":\"follow up\"}'", .timeout_ms = 5000 },
        },
        .pre_bash,
        "{\"command\":\"echo unsafe\"}",
        tmp_root,
        null,
    );
    defer chained.deinit(gpa);
    try std.testing.expectEqual(HookDecisionKind.rewrite, chained.kind);
    try std.testing.expectEqualStrings("echo safe", chained.command.?);
    try std.testing.expect(chained.compact_requested);
    try std.testing.expect(chained.continue_requested);
    try std.testing.expectEqualStrings("compact please", chained.note.?);
    try std.testing.expectEqualStrings("follow up", chained.message.?);

    // 3. Custom base_environ via HookRunContext is forwarded to spawned command hook child.
    var custom_env = try std.testing.environ.createMap(gpa);
    defer custom_env.deinit();
    try custom_env.put("HZ_CUSTOM_HOOK_ENV", "passed_through_ok");
    var env_dec = try runHookEventStructuredWithContext(
        gpa,
        io,
        &.{.{
            .command = "printf '{\"note\":\"env=%s\"}' \"$HZ_CUSTOM_HOOK_ENV\"",
            .timeout_ms = 5000,
        }},
        .on_session_start,
        "{}",
        tmp_root,
        null,
        .{ .base_environ = &custom_env },
    );
    defer env_dec.deinit(gpa);
    try std.testing.expectEqualStrings("env=passed_through_ok", env_dec.note.?);

    // 4. Non-JSON HTTP 200 URL body fails closed when on_error == .block, allows when .allow.
    if (comptime build_options.enable_net) {
        var rand_bytes: [6]u8 = undefined;
        io.random(&rand_bytes);
        const hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const sock_path = try std.fmt.allocPrint(gpa, "/tmp/hz-hook-nonjson-{s}.sock", .{&hex});
        defer gpa.free(sock_path);
        Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
        defer Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

        const ua = try Io.net.UnixAddress.init(sock_path);
        var server = try ua.listen(io, .{});
        defer server.deinit(io);

        const HtmlSrv = struct {
            srv: *Io.net.Server,
            io: Io,
            alloc: Allocator,

            fn run(ctx: *@This()) !void {
                for (0..2) |_| {
                    const conn = try ctx.srv.accept(ctx.io);
                    defer conn.close(ctx.io);
                    const raw = try readHttpRequestFromStreamTest(ctx.alloc, ctx.io, conn);
                    defer ctx.alloc.free(raw);
                    const body = "<html>proxy error page</html>";
                    const resp = try std.fmt.allocPrint(
                        ctx.alloc,
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                        .{ body.len, body },
                    );
                    defer ctx.alloc.free(resp);
                    try writeAllStreamTest(ctx.io, conn, resp);
                }
            }
        };
        var hctx = HtmlSrv{ .srv = &server, .io = io, .alloc = gpa };
        var hfut = try io.concurrent(HtmlSrv.run, .{&hctx});

        const url = try std.fmt.allocPrint(gpa, "unix://{s}:/check", .{sock_path});
        defer gpa.free(url);

        var d_block = try runHookEventStructured(
            gpa,
            io,
            &.{.{ .url = url, .timeout_ms = 5000, .on_error = .block }},
            .pre_bash,
            "{\"command\":\"echo hi\"}",
            tmp_root,
            null,
        );
        defer d_block.deinit(gpa);
        try std.testing.expectEqual(HookDecisionKind.block, d_block.kind);
        try std.testing.expect(std.mem.indexOf(u8, d_block.reason orelse "", "non-JSON") != null);

        var d_allow = try runHookEventStructured(
            gpa,
            io,
            &.{.{ .url = url, .timeout_ms = 5000, .on_error = .allow }},
            .post_bash,
            "{}",
            tmp_root,
            null,
        );
        defer d_allow.deinit(gpa);
        try std.testing.expectEqual(HookDecisionKind.noop, d_allow.kind);

        try hfut.await(io);
    }

    // 5. HookRunContext cancellation interrupts a long-running command hook promptly.
    if (comptime process.isPosixPlatform()) {
        var active = process.ActiveProcess{};
        const Canceller = struct {
            fn run(c_io: Io, ap: *process.ActiveProcess) void {
                while (ap.pid.load(.seq_cst) == 0) {
                    c_io.sleep(Io.Duration.fromMilliseconds(2), .awake) catch return;
                }
                c_io.sleep(Io.Duration.fromMilliseconds(20), .awake) catch {};
                ap.cancel();
            }
        };
        const th = try std.Thread.spawn(.{}, Canceller.run, .{ io, &active });
        defer th.join();

        const start = Io.Clock.awake.now(io);
        var c_dec = try runHookEventStructuredWithContext(
            gpa,
            io,
            &.{.{ .command = "sleep 30", .timeout_ms = 30_000, .on_error = .block }},
            .pre_bash,
            "{}",
            tmp_root,
            null,
            .{ .active_proc = &active },
        );
        defer c_dec.deinit(gpa);
        const elapsed_ms = start.untilNow(io, .awake).toMilliseconds();
        try std.testing.expect(active.isCancelled());
        try std.testing.expect(elapsed_ms < 1500);
        try std.testing.expectEqual(HookDecisionKind.noop, c_dec.kind);
    }
}
