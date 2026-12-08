//! Deterministic VOPR-lite Fault-Injection Simulator for `handz` core harness.
//!
//! Exercises the 100% Sans-IO `core.harness.Session` across thousands of deterministic seeds,
//! all 3 providers + WebSocket mid-turn steering, chunk-boundary SSE splitting, HTTP/WS/network
//! fault injection, compaction, external transcript edits, auth refresh, tool timeouts/truncation,
//! mid-turn cancellation, leak detection (`std.heap.DebugAllocator`), and bit-for-bit determinism.
//!
//! This file is ONLY built by `zig build sim` (`hz-sim`) and is never imported by `src/core/root.zig`
//! or any shipped `hz` / C ABI / WASM artifact.

const std = @import("std");
const build_options = @import("build_options");
const core = @import("core");
const Allocator = std.mem.Allocator;
const json_util = core.json_util;
const harness = core.harness;
const pmod = core.providers.mod;
const responses = core.providers.responses;
const anthropic = core.providers.anthropic;
const chat = core.providers.chat;

const MAX_SIM_STEPS: usize = 512;
const DETERMINISM_CHECK_COUNT: usize = 50;

const TransportMode = enum(u8) {
    responses_sse = 0,
    responses_ws = 1,
    anthropic_sse = 2,
    chat_http = 3,
};

const SimStats = struct {
    calls: u64 = 0,
    tools: u64 = 0,
    faults: u64 = 0,
    masks: u64 = 0,
    compactions: u64 = 0,
    attachments: u64 = 0,
    edits: u64 = 0,
    steers: u64 = 0,
    cancels: u64 = 0,
    api_switches: u64 = 0,
    wire_checks: u64 = 0,
    trace_verified: u64 = 0,
    ladder_recoveries: u64 = 0,

    fn add(self: *SimStats, other: SimStats) void {
        self.calls += other.calls;
        self.tools += other.tools;
        self.faults += other.faults;
        self.masks += other.masks;
        self.compactions += other.compactions;
        self.attachments += other.attachments;
        self.edits += other.edits;
        self.steers += other.steers;
        self.cancels += other.cancels;
        self.api_switches += other.api_switches;
        self.wire_checks += other.wire_checks;
        self.trace_verified += other.trace_verified;
        self.ladder_recoveries += other.ladder_recoveries;
    }
};

const SeedSummary = struct {
    status: harness.SessionStatus,
    turn: u64,
    model_calls: u64,
    transcript_sha: [64]u8,
    steps: usize,
    stats: SimStats,
};

const SimOptions = struct {
    seeds: u64 = 2000,
    start: u64 = 1,
    single_seed: bool = false,
    verbose: bool = false,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    const argv = try init.minimal.args.toSlice(arena);
    const args = if (argv.len > 1) argv[1..] else &.{};

    var out_buf: [4096]u8 = undefined;
    var stdout_w: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var stderr_w: std.Io.File.Writer = .init(.stderr(), io, &err_buf);

    const opts = parseArgs(args, &stdout_w.interface, &stderr_w.interface) catch |err| switch (err) {
        error.HelpRequested => {
            try stdout_w.interface.flush();
            return 0;
        },
        else => {
            try stderr_w.interface.flush();
            return 2;
        },
    };

    const t0_ms = std.Io.Clock.real.now(io).toMilliseconds();
    var total_stats = SimStats{};

    var idx: u64 = 0;
    while (idx < opts.seeds) : (idx += 1) {
        const seed = opts.start + idx;
        const first = runSeed(seed, opts.verbose, if (opts.verbose) &stdout_w.interface else null) catch |err| {
            stdout_w.interface.flush() catch {};
            try stderr_w.interface.print(
                "VOPR sim FAIL on seed {d}: {s}\nReproduce: zig build sim -- --seed {d} --verbose\n",
                .{ seed, @errorName(err), seed },
            );
            try stderr_w.interface.flush();
            return 1;
        };

        // Determinism invariant: re-run first 50 seeds (or explicit --seed) and verify bit-for-bit identity.
        if (idx < DETERMINISM_CHECK_COUNT or opts.single_seed) {
            const second = runSeed(seed, false, null) catch |err| {
                try stderr_w.interface.print(
                    "VOPR sim FAIL (determinism replay) on seed {d}: {s}\nReproduce: zig build sim -- --seed {d} --verbose\n",
                    .{ seed, @errorName(err), seed },
                );
                try stderr_w.interface.flush();
                return 1;
            };
            if (first.status != second.status or
                first.turn != second.turn or
                first.model_calls != second.model_calls or
                !std.mem.eql(u8, &first.transcript_sha, &second.transcript_sha))
            {
                try stderr_w.interface.print(
                    "VOPR sim FAIL (non-determinism) on seed {d}:\n" ++
                        "  run1: status={s} turn={d} model_calls={d} sha={s}\n" ++
                        "  run2: status={s} turn={d} model_calls={d} sha={s}\n" ++
                        "Reproduce: zig build sim -- --seed {d} --verbose\n",
                    .{
                        seed,
                        first.status.toString(),
                        first.turn,
                        first.model_calls,
                        &first.transcript_sha,
                        second.status.toString(),
                        second.turn,
                        second.model_calls,
                        &second.transcript_sha,
                        seed,
                    },
                );
                try stderr_w.interface.flush();
                return 1;
            }
        }

        total_stats.add(first.stats);
        if (opts.verbose) {
            try stdout_w.interface.print(
                "  seed={d} OK status={s} steps={d} turns={d} calls={d} tools={d} faults={d} masks={d} compactions={d} attachments={d} edits={d} steers={d} cancels={d} sha={s}\n",
                .{
                    seed,
                    first.status.toString(),
                    first.steps,
                    first.turn,
                    first.stats.calls,
                    first.stats.tools,
                    first.stats.faults,
                    first.stats.masks,
                    first.stats.compactions,
                    first.stats.attachments,
                    first.stats.edits,
                    first.stats.steers,
                    first.stats.cancels,
                    first.transcript_sha[0..12],
                },
            );
            try stdout_w.interface.flush();
        }
    }

    const elapsed_ms = @max(@as(i64, 0), std.Io.Clock.real.now(io).toMilliseconds() - t0_ms);
    try stdout_w.interface.print(
        "VOPR sim PASS: {d} seeds | calls={d} tools={d} faults={d} masks={d} compactions={d} attachments={d} edits={d} steers={d} cancels={d} switches={d} wire_ok={d} trace_ok={d} ladder={d} | {d}ms\n",
        .{
            opts.seeds,
            total_stats.calls,
            total_stats.tools,
            total_stats.faults,
            total_stats.masks,
            total_stats.compactions,
            total_stats.attachments,
            total_stats.edits,
            total_stats.steers,
            total_stats.cancels,
            total_stats.api_switches,
            total_stats.wire_checks,
            total_stats.trace_verified,
            total_stats.ladder_recoveries,
            elapsed_ms,
        },
    );
    try stdout_w.interface.flush();
    return 0;
}

fn parseArgs(args: []const []const u8, out: *std.Io.Writer, err_out: *std.Io.Writer) !SimOptions {
    var opts = SimOptions{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            try out.writeAll(
                \\Usage: hz-sim [options]
                \\  --seeds N    Number of seeds to run (default: 2000)
                \\  --seed S     Run one specific u64 seed (reproduction)
                \\  --start S    Starting seed offset (default: 1)
                \\  --verbose    Print per-seed traces and results
                \\
            );
            return error.HelpRequested;
        } else if (std.mem.eql(u8, a, "--verbose") or std.mem.eql(u8, a, "-v")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, a, "--seeds") and i + 1 < args.len) {
            i += 1;
            opts.seeds = std.fmt.parseInt(u64, args[i], 10) catch {
                try err_out.print("hz-sim: invalid --seeds value '{s}'\n", .{args[i]});
                return error.InvalidArgs;
            };
        } else if (std.mem.eql(u8, a, "--seed") and i + 1 < args.len) {
            i += 1;
            opts.start = std.fmt.parseInt(u64, args[i], 10) catch {
                try err_out.print("hz-sim: invalid --seed value '{s}'\n", .{args[i]});
                return error.InvalidArgs;
            };
            opts.seeds = 1;
            opts.single_seed = true;
        } else if (std.mem.eql(u8, a, "--start") and i + 1 < args.len) {
            i += 1;
            opts.start = std.fmt.parseInt(u64, args[i], 10) catch {
                try err_out.print("hz-sim: invalid --start value '{s}'\n", .{args[i]});
                return error.InvalidArgs;
            };
        } else {
            try err_out.print("hz-sim: unknown or incomplete option '{s}'\n", .{a});
            return error.InvalidArgs;
        }
    }
    return opts;
}

fn runSeed(seed: u64, verbose: bool, log_w: ?*std.Io.Writer) !SeedSummary {
    var debug_alloc: std.heap.DebugAllocator(.{}) = .init;
    const summary = runSeedWithAllocator(debug_alloc.allocator(), seed, verbose, log_w) catch |err| {
        _ = debug_alloc.deinit();
        return err;
    };
    if (debug_alloc.deinit() != .ok) {
        return error.MemoryLeak;
    }
    return summary;
}

fn simImageLoader(_: *anyopaque, _: Allocator, path: []const u8) pmod.ImageLoadResult {
    if (std.mem.endsWith(u8, path, ".missing")) {
        return .{ .unavailable = "simulated missing image blob" };
    }
    return .{ .ok = .{
        .media_type = "image/png",
        .base64_data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=",
    } };
}

fn runSeedWithAllocator(
    gpa: Allocator,
    seed: u64,
    verbose: bool,
    log_w: ?*std.Io.Writer,
) !SeedSummary {
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var now_ms: i64 = 1_700_000_000_000;
    var img_loader_ctx: u8 = 0;

    const enabled_modes = comptime blk: {
        var modes: [4]TransportMode = undefined;
        var n: usize = 0;
        if (build_options.enable_responses) {
            modes[n] = .responses_sse;
            n += 1;
            modes[n] = .responses_ws;
            n += 1;
        }
        if (build_options.enable_anthropic) {
            modes[n] = .anthropic_sse;
            n += 1;
        }
        if (build_options.enable_chat) {
            modes[n] = .chat_http;
            n += 1;
        }
        break :blk modes[0..n].*;
    };
    if (comptime enabled_modes.len == 0) return error.ProviderDisabled;
    const mode: TransportMode = enabled_modes[rng.uintLessThan(usize, enabled_modes.len)];
    const compaction_enabled = rng.boolean();
    const unbounded_conn = rng.boolean();
    const is_ephemeral = rng.uintLessThan(u8, 100) < 15;

    var cfg = harness.SessionConfig{
        .request_max_retries = 2 + rng.uintLessThan(u32, 3),
        .stream_max_retries = 2 + rng.uintLessThan(u32, 3),
        .unbounded_connection_retries = unbounded_conn,
        .retry_budget_s = if (unbounded_conn) 12.0 else null,
        .retry_delay_base_ms = 10,
        .connection_retry_base_ms = 40,
        .interactive = rng.boolean(),
        .progress_updates = rng.uintLessThan(u8, 5) == 0,
        .keep_reasoning_items = rng.boolean(),
        .raw_output = rng.uintLessThan(u8, 100) < 12,
        .ephemeral = is_ephemeral,
        .log_dir = if (is_ephemeral) "/tmp/sim_ephemeral_unused" else "/tmp/sim_log",
        .max_turns = if (rng.uintLessThan(u8, 100) < 60) 3 + rng.uintLessThan(u64, 6) else null,
        .max_turns_explicit = rng.uintLessThan(u8, 100) < 30,
        .max_cost_usd = if (rng.uintLessThan(u8, 100) < 22)
            0.0005 + @as(f64, @floatFromInt(rng.uintLessThan(u32, 35))) * 0.0002
        else
            null,
        .image_loader_ctx = @ptrCast(&img_loader_ctx),
        .image_loader_fn = simImageLoader,
    };

    switch (mode) {
        .responses_sse => {
            cfg.provider = .openai_responses;
            cfg.model = if (rng.boolean()) "gpt-6-astra" else "gpt-6.1-sol";
            cfg.api_base = "https://api.openai.com/v1";
            cfg.stream = rng.uintLessThan(u8, 100) < 88;
            cfg.steerable = false;
        },
        .responses_ws => {
            cfg.provider = .openai_responses;
            cfg.model = "gpt-6.2-sol";
            cfg.api_base = "https://api.openai.com/v1";
            cfg.stream = true;
            cfg.steerable = true;
        },
        .anthropic_sse => {
            cfg.provider = .anthropic;
            cfg.model = if (rng.boolean()) "claude-opus-5-5" else "claude-sonnet-5";
            cfg.api_base = "https://api.anthropic.com";
            cfg.stream = rng.uintLessThan(u8, 100) < 88;
            cfg.steerable = false;
        },
        .chat_http => {
            cfg.provider = .openai_chat;
            const chat_host = pickChatHostAndModel(rng);
            cfg.api_base = chat_host.api_base;
            cfg.model = chat_host.model;
            cfg.stream = rng.uintLessThan(u8, 100) < 70;
            cfg.steerable = false;
        },
    }

    // Exercise ChatGPT OAuth 401 refresh path on ~45% of OpenAI Responses seeds.
    if (cfg.provider == .openai_responses and rng.uintLessThan(u8, 100) < 45) {
        cfg.auth_mode = .chatgpt;
        cfg.auth_kind = "chatgpt";
        cfg.token = "sim-chatgpt-tok-initial";
    } else {
        cfg.auth_mode = .api_key;
        cfg.auth_kind = "api_key";
        cfg.token = "sk-sim-test-key";
    }

    if (compaction_enabled) {
        const cm_roll = rng.uintLessThan(u8, 100);
        const cm_mode: core.compaction.CompactionMode = if (cm_roll < 60)
            .auto
        else if (cm_roll < 80)
            .mask_only
        else
            .summarize;
        cfg.context_window = 4096;
        cfg.compaction = .{
            .mode = cm_mode,
            .enabled = true,
            .threshold_tokens = 240 + rng.uintLessThan(u64, 200),
            .reserve_tokens = 512,
            .keep_recent_tokens = 20 + rng.uintLessThan(u64, 60),
            .mask_min_chars = 512,
        };
    } else {
        cfg.compaction = .{ .mode = .off, .enabled = false };
    }

    if (verbose) {
        if (log_w) |w| {
            try w.print(
                "[seed {d}] mode={s} model={s} stream={} auth={s} compact={} max_turns={?d}\n",
                .{ seed, @tagName(mode), cfg.model, cfg.stream, cfg.auth_kind, compaction_enabled, cfg.max_turns },
            );
        }
    }

    var sess = try harness.Session.init(gpa, cfg, now_ms);
    defer sess.deinit();

    // Virtual filesystem state for transcript.json, last_good_json, and calltrace logs.
    var disk_bytes: ?[]u8 = null;
    defer if (disk_bytes) |d| gpa.free(d);
    var sim_last_good: ?[]u8 = null;
    defer if (sim_last_good) |lg| gpa.free(lg);
    var trace_blobs_buf: std.ArrayList(u8) = .empty;
    defer trace_blobs_buf.deinit(gpa);
    var trace_reqs_buf: std.ArrayList(u8) = .empty;
    defer trace_reqs_buf.deinit(gpa);

    // Submit initial task (occasionally larger when compaction is enabled so compaction triggers often).
    if (compaction_enabled and rng.uintLessThan(u8, 100) < 65) {
        const big_prompt = try buildSyntheticBlock(gpa, "Initial task context: inspect repository modules and verify tests. ", 920);
        defer gpa.free(big_prompt);
        try sess.submit(big_prompt, null, now_ms);
    } else {
        try sess.submit("Inspect repo and run tests.", null, now_ms);
    }

    var stats = SimStats{};
    const turn_budget: u32 = 2 + rng.uintLessThan(u32, 6); // 2..7 simulated turns
    var successful_turns: u32 = 0;
    var fault_streak: u32 = 0;
    var edits_injected: u32 = 0;
    var expect_reject_bad_edit = false;
    var expect_unpaired_400 = false;
    var injected_orphan = false;
    var injected_image_400 = false;
    var injected_reasoning_400 = false;
    var switched_api = false;
    var exercised_overrides = false;
    var exercised_proactive_compact = false;
    var just_finished_compaction_req = false;
    var call_seq: u64 = 0;

    var steps: usize = 0;
    var reached_terminal = false;

    while (steps < MAX_SIM_STEPS) : (steps += 1) {
        const act = try sess.step(now_ms);
        try drainSessionOutputs(gpa, &sess, &stats, &trace_blobs_buf, &trace_reqs_buf);

        switch (act) {
            .idle => {
                reached_terminal = true;
                break;
            },
            .done => {
                // Exercise cross-provider switchApi() + follow-up turn on interactive `.replied` sessions!
                if (comptime pmod.enabled_provider_count >= 2) {
                    if (sess.status == .replied and !switched_api and steps < MAX_SIM_STEPS / 2 and rng.uintLessThan(u8, 100) < 42) {
                        const next_target = pickAlternateProviderTarget(sess.cfg.provider, rng);
                        sess.cfg.api_base = next_target.api_base;
                        try sess.switchApi(next_target.model, next_target.provider, now_ms);
                        const conv_raw = try sess.transcript.serialize(gpa);
                        if (disk_bytes) |old| gpa.free(old);
                        disk_bytes = conv_raw;
                        try sess.transcript.markSaved(conv_raw, false);
                        if (sim_last_good) |old| {
                            gpa.free(old);
                            sim_last_good = null;
                        }
                        try sess.submit("Continue verifying after API switch.", null, now_ms);
                        switched_api = true;
                        stats.api_switches += 1;
                        try drainSessionOutputs(gpa, &sess, &stats, &trace_blobs_buf, &trace_reqs_buf);
                        continue;
                    }
                }
                reached_terminal = true;
                break;
            },

            .persist => |p| {
                if (p.save_transcript) {
                    const raw = try sess.transcript.serialize(gpa);
                    errdefer gpa.free(raw);
                    try validateTranscriptJson(gpa, raw);

                    if (disk_bytes) |old| gpa.free(old);
                    disk_bytes = raw;
                    try sess.transcript.markSaved(raw, p.save_last_good);

                    if (p.save_last_good and !sess.transcript.hasPendingEdit()) {
                        if (sim_last_good) |old| gpa.free(old);
                        sim_last_good = try gpa.dupe(u8, raw);
                    }
                }
                if (p.save_meta) {
                    const meta_raw = try sess.serializeMetaJson(gpa, now_ms);
                    defer gpa.free(meta_raw);
                    var mp = try json_util.parse(gpa, meta_raw);
                    defer mp.deinit();
                    if (mp.value != .object) return error.InvalidMetaJson;
                }
            },

            .check_transcript_edit => |when| {
                now_ms += 5;
                if (just_finished_compaction_req and disk_bytes != null) {
                    just_finished_compaction_req = false;
                    if (rng.uintLessThan(u8, 100) < 25) {
                        // (d) Concurrent external edit while compaction summary was running!
                        const base = try validBaseTranscriptForEdit(gpa, disk_bytes, sim_last_good, &sess);
                        defer gpa.free(base);
                        const edited = try mutateTranscriptAppendUser(gpa, base, sess.cfg.provider, "concurrent edit during compaction");
                        gpa.free(disk_bytes.?);
                        disk_bytes = edited;
                        stats.faults += 1;
                        edits_injected += 1;
                    }
                    try sess.feedTranscriptDisk(disk_bytes, now_ms);
                } else if (disk_bytes != null and edits_injected < 3) {
                    const roll = rng.uintLessThan(u8, 100);
                    if (roll < 72) {
                        // (a) No change (exercise both feedTranscriptUnchanged fast path and disk byte hash check)
                        if (rng.boolean()) {
                            try sess.feedTranscriptUnchanged(now_ms);
                        } else {
                            try sess.feedTranscriptDisk(disk_bytes, now_ms);
                        }
                    } else if (roll < 86) {
                        // (b) Valid external edit (modify/append safe user text or inject API-rejected item)
                        edits_injected += 1;
                        const base = try validBaseTranscriptForEdit(gpa, disk_bytes, sim_last_good, &sess);
                        defer gpa.free(base);
                        if (when != .between_turns and sim_last_good != null and rng.uintLessThan(u8, 100) < 35) {
                            const bad_item = try mutateTranscriptAppendBrokenItem(gpa, base);
                            gpa.free(disk_bytes.?);
                            disk_bytes = bad_item;
                            expect_reject_bad_edit = true;
                        } else {
                            const edited = try mutateTranscriptValidUserEdit(gpa, base, sess.cfg.provider, rng, edits_injected);
                            gpa.free(disk_bytes.?);
                            disk_bytes = edited;
                        }
                        try sess.feedTranscriptDisk(disk_bytes, now_ms);
                    } else if (roll < 95) {
                        // (c) Corrupt JSON syntax -> harness keeps previous transcript & notes error
                        edits_injected += 1;
                        stats.faults += 1;
                        const corrupt = try gpa.dupe(u8, "{\"items\": [ {\"type\":\"truncated");
                        gpa.free(disk_bytes.?);
                        disk_bytes = corrupt;
                        try sess.feedTranscriptDisk(disk_bytes, now_ms);
                    } else {
                        // Invalid schema (`items` not an array) or temporarily missing disk read
                        edits_injected += 1;
                        stats.faults += 1;
                        if (rng.boolean()) {
                            const bad_schema = try gpa.dupe(u8, "{\"items\": 12345}\n");
                            gpa.free(disk_bytes.?);
                            disk_bytes = bad_schema;
                            try sess.feedTranscriptDisk(disk_bytes, now_ms);
                        } else {
                            try sess.feedTranscriptDisk(null, now_ms);
                        }
                    }
                } else {
                    if (disk_bytes != null and rng.boolean()) {
                        try sess.feedTranscriptUnchanged(now_ms);
                    } else {
                        try sess.feedTranscriptDisk(disk_bytes, now_ms);
                    }
                }

                // Occasionally exercise turn overrides, harness notes, proactive compaction, or unpaired-call 400 setup
                if (when == .before_call and !sess.compaction.active) {
                    if (!exercised_overrides and rng.uintLessThan(u8, 100) < 10) {
                        exercised_overrides = true;
                        try sess.applyTurnOverrides(null, if (rng.boolean()) "medium" else "low", null, null);
                        try sess.injectHarnessNote("[sim] focus on invariants");
                    } else if (!exercised_proactive_compact and
                        sess.cfg.compaction.isEnabled() and
                        sess.cfg.compaction.mode != .mask_only and
                        sess.transcript.items.items.len >= 4 and
                        rng.uintLessThan(u8, 100) < 8)
                    {
                        exercised_proactive_compact = true;
                        _ = try sess.triggerProactiveCompaction(now_ms);
                    } else if (!injected_orphan and
                        !sess.transcript.hasPendingEdit() and
                        !sess.cfg.compaction.isEnabled() and
                        sess.cfg.max_cost_usd == null and
                        successful_turns >= 1 and
                        steps + 30 < MAX_SIM_STEPS and
                        rng.uintLessThan(u8, 100) < 25)
                    {
                        // Simulate a pre-existing unpaired tool call (without edited_pending) to exercise Step 4 pairCalls!
                        injected_orphan = true;
                        try appendOrphanToolCallToTranscript(gpa, &sess);
                        const orphan_raw = try sess.transcript.serialize(gpa);
                        if (disk_bytes) |old| gpa.free(old);
                        disk_bytes = orphan_raw;
                        try sess.transcript.markSaved(orphan_raw, false);
                        expect_unpaired_400 = true;
                    } else if (successful_turns >= 2 and rng.uintLessThan(u8, 100) < 2) {
                        try sess.stopWith(.stopped_max_turns, "sim policy stopWith", now_ms);
                    }
                }
            },

            .need_auth_refresh => {
                now_ms += 40;
                stats.faults += 1;
                const roll = rng.uintLessThan(u8, 100);
                if (roll < 65) {
                    sess.feedAuthRefreshed("sim-chatgpt-tok-refreshed", "chatgpt");
                } else if (roll < 85) {
                    try sess.feedAuthError("transient oauth refresh timeout", false, now_ms);
                } else {
                    try sess.feedAuthError("refresh token expired; login required", true, now_ms);
                }
            },

            .sleep => |sl| {
                now_ms += @intCast(sl.wait_ms);
                if (rng.uintLessThan(u8, 100) < 5) {
                    sess.cancel();
                    stats.cancels += 1;
                } else {
                    sess.feedSleepDone();
                }
            },

            .http_request => |req| {
                now_ms += 25 + @as(i64, @intCast(rng.uintLessThan(u32, 120)));
                stats.calls += 1;
                call_seq += 1;

                // Verify outgoing request body is valid JSON object.
                {
                    var bp = try json_util.parse(gpa, req.body_json);
                    defer bp.deinit();
                    if (bp.value != .object) return error.InvalidRequestBody;
                }
                if (req.use_ws) {
                    const cf = req.ws_create_frame orelse return error.MissingWsCreateFrame;
                    var cp = try json_util.parse(gpa, cf);
                    defer cp.deinit();
                    if (cp.value != .object) return error.InvalidWsCreateFrame;
                    if (!std.mem.eql(u8, json_util.getString(cp.value, "type") orelse "", "response.create")) {
                        return error.InvalidWsCreateFrame;
                    }
                }

                // Differential WireCache oracle: cross-check cached buildRequest against an uncached
                // rebuild from a freshly serialized/parsed Transcript (catches stale cache entries!).
                if (!req.is_compaction) {
                    try verifyWireCacheOracle(gpa, &sess, req.body_json);
                    stats.wire_checks += 1;
                }

                if (req.is_compaction and sess.cfg.compaction.mode == .mask_only) {
                    return error.UnexpectedSummaryInMaskOnlyMode;
                }

                if (expect_unpaired_400 and !req.is_compaction and !sess.transcript.edited_pending) {
                    stats.faults += 1;
                    const body = switch (sess.cfg.provider) {
                        .anthropic => "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"`tool_use` ids were found without `tool_result` blocks immediately after\"}}",
                        .openai_chat => "{\"error\":{\"message\":\"An assistant message with 'tool_calls' must be followed by tool messages responding to each 'tool_call_id'.\"}}",
                        .openai_responses => "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"No tool output found for function call sim_orphan\"}}",
                    };
                    if (req.use_ws) {
                        // Fall back to HTTP SSE while keeping `expect_unpaired_400 = true` for the HTTP call.
                        try sess.feedWsHandshakeError(400, null, body, now_ms);
                    } else {
                        expect_unpaired_400 = false;
                        stats.ladder_recoveries += 1;
                        try sess.feedHttpResponse(400, null, body, now_ms);
                    }
                } else if (expect_reject_bad_edit and !req.is_compaction and sess.transcript.edited_pending) {
                    expect_reject_bad_edit = false;
                    stats.faults += 1;
                    if (req.use_ws) {
                        const fail_frame =
                            "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"invalid_request_error\"," ++
                            "\"message\":\"no tool call found for function call output\"}}}";
                        try feedWsAndFree(gpa, &sess, fail_frame, now_ms);
                    } else {
                        try sess.feedHttpResponse(
                            400,
                            null,
                            "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad edited item in transcript\"}}",
                            now_ms,
                        );
                    }
                } else if (!req.is_compaction and !req.use_ws and !sess.transcript.edited_pending and
                    !injected_image_400 and transcriptHasImages(sess.transcript.items.items) and rng.uintLessThan(u8, 100) < 35)
                {
                    // Step 5 image-strip recovery (also runs if compacted_pending == true -> fuzzes P0 #3!)
                    injected_image_400 = true;
                    stats.faults += 1;
                    stats.ladder_recoveries += 1;
                    try sess.feedHttpResponse(
                        400,
                        null,
                        "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Could not process image: invalid image data\"}}",
                        now_ms,
                    );
                } else if (!req.is_compaction and !req.use_ws and !sess.transcript.edited_pending and
                    !injected_reasoning_400 and transcriptHasReasoning(sess.transcript.items.items) and rng.uintLessThan(u8, 100) < 25)
                {
                    // Step 6 reasoning-strip recovery (also runs if compacted_pending == true -> fuzzes P0 #3!)
                    injected_reasoning_400 = true;
                    stats.faults += 1;
                    stats.ladder_recoveries += 1;
                    try sess.feedHttpResponse(
                        400,
                        null,
                        "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Invalid thinking signature in reasoning item\"}}",
                        now_ms,
                    );
                } else if (req.is_compaction) {
                    try handleCompactionRequest(
                        gpa,
                        &sess,
                        sess.cfg.provider,
                        sess.cfg.model,
                        req.is_stream,
                        rng,
                        &now_ms,
                        &fault_streak,
                        &just_finished_compaction_req,
                        &stats,
                        call_seq,
                    );
                } else if (req.use_ws) {
                    try handleWsRequest(
                        gpa,
                        &sess,
                        sess.cfg.model,
                        rng,
                        &now_ms,
                        &fault_streak,
                        &successful_turns,
                        turn_budget,
                        compaction_enabled,
                        &stats,
                        call_seq,
                    );
                } else {
                    try handleHttpRequest(
                        gpa,
                        &sess,
                        sess.cfg.provider,
                        sess.cfg.model,
                        req.is_stream,
                        rng,
                        &now_ms,
                        &fault_streak,
                        &successful_turns,
                        turn_budget,
                        compaction_enabled,
                        &stats,
                        call_seq,
                    );
                }
            },

            .tool_exec => |t| {
                now_ms += 15 + @as(i64, @intCast(rng.uintLessThan(u32, 200)));
                stats.tools += 1;
                const roll = rng.uintLessThan(u8, 100);
                if (roll < 7) {
                    // Mid-tool cancellation -> next step() must close ALL open tool calls cleanly!
                    sess.cancel();
                    stats.cancels += 1;
                } else if (roll < 15) {
                    try sess.feedToolRawResult(t.call_id, "[hook] command blocked by simulator policy");
                } else if (roll < 25) {
                    // Huge output (~30 KB) exercising tail-biased 24 KB truncation + Stage-1 output path masking
                    const huge = try buildSyntheticBlock(gpa, "0123456789abcdef-sim-log-line\n", 30_000);
                    defer gpa.free(huge);
                    try sess.feedToolResultWithCwd(t.call_id, huge, 0, false, 0.4, "/tmp/sim_log/outputs/sim_huge_out.txt", null, now_ms);
                } else if (roll < 33) {
                    // Binary output guard (PNG header with NUL bytes)
                    const bin_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01";
                    try sess.feedToolResultWithCwd(t.call_id, bin_png, 0, false, 0.1, "/tmp/sim_log/outputs/sim_bin.dat", null, now_ms);
                } else if (roll < 42) {
                    // ANSI color + CR spinner output with persistent cwd change footer
                    const ansi_cr = "\x1b[2K\r\x1b[33m50%\x1b[0m\x1b[2K\r\x1b[32m100% built\x1b[0m\r\n";
                    try sess.feedToolResultWithCwd(t.call_id, ansi_cr, 0, false, 0.3, null, "/tmp/sim_sub", now_ms);
                } else if (roll < 50) {
                    // Immutable image attachment queued during tool execution (preserves tool_call/tool_result adjacency)
                    const blob_path = if (rng.uintLessThan(u8, 5) == 0) "/tmp/sim_blobs/img.missing" else "/tmp/sim_blobs/img.png";
                    try sess.queueAttachedImage(blob_path, "charts/view \"1\".png");
                    stats.attachments += 1;
                    try sess.feedToolResultWithCwd(t.call_id, "attached image\n", 0, false, 0.1, null, null, now_ms);
                } else if (roll < 58) {
                    try sess.feedToolResultWithCwd(t.call_id, "partial stdout before hang\n", 124, true, @floatFromInt(t.timeout_s), null, "/tmp/sim_sub", now_ms);
                } else if (roll < 70) {
                    try sess.feedToolResult(t.call_id, "stderr: non-zero exit from simulated command\n", 1 + @as(i32, rng.uintLessThan(u8, 2)), false, 0.2, null, now_ms);
                } else {
                    if (compaction_enabled) {
                        const medium = try buildSyntheticBlock(gpa, "test pass module_alpha ok; verified invariants.\n", 1_400);
                        defer gpa.free(medium);
                        const out_p: ?[]const u8 = if (rng.boolean()) "/tmp/sim_log/outputs/sim_med.txt" else null;
                        try sess.feedToolResultWithCwd(t.call_id, medium, 0, false, 0.1, out_p, null, now_ms);
                    } else {
                        const msg = try std.fmt.allocPrint(gpa, "ok: ran '{s}'\n", .{t.command});
                        defer gpa.free(msg);
                        try sess.feedToolResult(t.call_id, msg, 0, false, 0.1, null, now_ms);
                    }
                }
            },
        }
        try drainSessionOutputs(gpa, &sess, &stats, &trace_blobs_buf, &trace_reqs_buf);
    }

    // ---- Post-run invariants checked on EVERY seed ----

    // 1. Must terminate cleanly within MAX_SIM_STEPS.
    if (!reached_terminal) {
        return error.SimExceededMaxSteps;
    }

    // 2. Final transcript serializes cleanly, is valid UTF-8, and parses back as valid JSON with "items" array.
    const final_json = try sess.transcript.serialize(gpa);
    defer gpa.free(final_json);
    if (!std.unicode.utf8ValidateSlice(final_json)) {
        return error.InvalidUtf8Transcript;
    }
    try validateTranscriptJson(gpa, final_json);
    if (sess.cfg.ephemeral) {
        if (std.mem.indexOf(u8, final_json, "[Immutable raw log:") != null or
            std.mem.indexOf(u8, final_json, "/tmp/sim_log/outputs/") != null or
            std.mem.indexOf(u8, final_json, "/tmp/sim_ephemeral_unused") != null)
        {
            return error.EphemeralPathLeaked;
        }
    }
    const transcript_sha = json_util.sha256Hex(final_json);

    // 3. Verify ZERO unpaired tool calls BEFORE repairToolPairs() so bugs in markInterrupted()
    //    or turn completion are never masked, and confirm repairToolPairs() is a no-op (added == 0).
    //    (If an intentional simulated pre-existing orphan remained because the turn ended before
    //    reaching the 400 recovery, e.g. cancelled before HTTP, markInterrupted already paired it.)
    {
        const open_before = try providerOpenCalls(gpa, sess.cfg.provider, sess.transcript.items.items);
        defer {
            for (open_before) |cid| gpa.free(cid);
            gpa.free(open_before);
        }
        if (open_before.len != 0) {
            return error.UnpairedToolCallsBeforeRepair;
        }
    }
    const repaired_count = try sess.repairToolPairs(now_ms);
    if (repaired_count != 0) {
        return error.UnexpectedToolPairRepair;
    }

    // Re-serialize after repair to ensure post-repair transcript is valid JSON too.
    const repaired_json = try sess.transcript.serialize(gpa);
    defer gpa.free(repaired_json);
    try validateTranscriptJson(gpa, repaired_json);

    try drainSessionOutputs(gpa, &sess, &stats, &trace_blobs_buf, &trace_reqs_buf);

    // 4. Calltrace replay oracle: rebuild every recorded request and verify SHA-256 matches wire bytes!
    if (trace_reqs_buf.items.len > 0) {
        var reader = try core.calltrace.TraceReader.parse(gpa, trace_blobs_buf.items, trace_reqs_buf.items);
        defer reader.deinit();
        for (reader.requests.keys()) |req_n| {
            const ok = try reader.verify(gpa, req_n);
            if (!ok) return error.CalltraceVerifyFailed;
            stats.trace_verified += 1;
        }
    }

    return .{
        .status = sess.status,
        .turn = sess.meta.turn,
        .model_calls = sess.meta.model_calls,
        .transcript_sha = transcript_sha,
        .steps = steps,
        .stats = stats,
    };
}

fn drainSessionOutputs(
    gpa: Allocator,
    sess: *harness.Session,
    stats: *SimStats,
    trace_blobs_buf: *std.ArrayList(u8),
    trace_reqs_buf: *std.ArrayList(u8),
) !void {
    for (sess.pending_events.items) |ev| {
        switch (ev.kind) {
            .compaction => {
                if (std.mem.eql(u8, ev.text, "mask")) {
                    stats.masks += 1;
                } else {
                    stats.compactions += 1;
                }
            },
            .transcript_edit => stats.edits += 1,
            else => {},
        }
    }
    for (sess.pending_journal.items) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        var parsed = try json_util.parse(gpa, trimmed);
        parsed.deinit();
    }
    for (sess.trace.pending_blobs.items) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        var parsed = try json_util.parse(gpa, trimmed);
        parsed.deinit();
        try trace_blobs_buf.appendSlice(gpa, line);
    }
    for (sess.trace.pending_requests.items) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        var parsed = try json_util.parse(gpa, trimmed);
        parsed.deinit();
        try trace_reqs_buf.appendSlice(gpa, line);
    }
    sess.clearEvents();
    sess.clearJournal();
    sess.trace.clearPending();
}

const HostModel = struct {
    api_base: []const u8,
    model: []const u8,
};

fn pickChatHostAndModel(rng: std.Random) HostModel {
    const hosts = [_]HostModel{
        .{ .api_base = "https://openrouter.ai/api/v1", .model = "qwen3.8-max" },
        .{ .api_base = "https://openrouter.ai/api/v1", .model = "anthropic/claude-opus-5-5" },
        .{ .api_base = "https://api.cerebras.ai/v1", .model = "qwen-3.8-27b" },
        .{ .api_base = "https://api.cerebras.ai/v1", .model = "gpt-oss-120b" },
        .{ .api_base = "https://api.mistral.ai/v1", .model = "mistral-large-4" },
        .{ .api_base = "https://api.mistral.ai/v1", .model = "devstral-small" },
        .{ .api_base = "https://generativelanguage.googleapis.com/v1beta/openai", .model = "gemini-4-neon" },
        .{ .api_base = "https://api.deepseek.com/v1", .model = "deepseek-v4-pro" },
    };
    return hosts[rng.uintLessThan(usize, hosts.len)];
}

const ProviderTarget = struct {
    provider: pmod.ProviderKind,
    api_base: []const u8,
    model: []const u8,
};

fn pickAlternateProviderTarget(cur: pmod.ProviderKind, rng: std.Random) ProviderTarget {
    var candidates: [3]pmod.ProviderKind = undefined;
    var n: usize = 0;
    if (build_options.enable_responses and cur != .openai_responses) {
        candidates[n] = .openai_responses;
        n += 1;
    }
    if (build_options.enable_anthropic and cur != .anthropic) {
        candidates[n] = .anthropic;
        n += 1;
    }
    if (build_options.enable_chat and cur != .openai_chat) {
        candidates[n] = .openai_chat;
        n += 1;
    }
    const chosen = candidates[rng.uintLessThan(usize, n)];
    return switch (chosen) {
        .openai_responses => .{
            .provider = .openai_responses,
            .api_base = "https://api.openai.com/v1",
            .model = "gpt-6.1-sol",
        },
        .anthropic => .{
            .provider = .anthropic,
            .api_base = "https://api.anthropic.com",
            .model = "claude-opus-5-5",
        },
        .openai_chat => blk: {
            const ch = pickChatHostAndModel(rng);
            break :blk .{
                .provider = .openai_chat,
                .api_base = ch.api_base,
                .model = ch.model,
            };
        },
    };
}

/// Differential WireCache oracle: rebuilds the wire HTTP body from scratch using a fresh
/// `Transcript` (serialized & re-parsed) with `wire_cache = null`, asserting byte-for-byte
/// identity against `Session`'s cached `buildRequest`.
fn verifyWireCacheOracle(gpa: Allocator, sess: *harness.Session, cached_body_json: []const u8) !void {
    const serialized = try sess.transcript.serialize(gpa);
    defer gpa.free(serialized);

    var parsed = try json_util.parse(gpa, serialized);
    defer parsed.deinit();
    const items_arr = json_util.getArray(parsed.value, "items") orelse return error.InvalidTranscriptItems;

    var fresh_tr = core.transcript.Transcript.init(gpa);
    defer fresh_tr.deinit();
    try fresh_tr.replaceItemsClone(items_arr);

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const tools_spec = try core.prompt.bashToolSpecsWithTimeout(
        aa,
        sess.cfg.user_name,
        sess.cfg.shell_mode,
        sess.cfg.bash_timeout_s,
    );

    const req_ctx = pmod.RequestContext{
        .provider = sess.cfg.provider,
        .model = sess.cfg.model,
        .api_base = sess.cfg.effectiveApiBase(),
        .system_prompt = sess.rendered_prompt,
        .tools_spec = tools_spec,
        .items = fresh_tr.items.items,
        .session_id = sess.cfg.session_id,
        .stream = sess.cfg.stream,
        .is_chatgpt_plan = sess.cfg.is_chatgpt_plan,
        .prompt_cache_key = sess.cfg.prompt_cache_key,
        .reasoning_effort = sess.cfg.reasoning_effort,
        .reasoning_summary = sess.cfg.reasoning_summary,
        .service_tier = sess.cfg.service_tier,
        .speed = sess.cfg.speed,
        .max_output_tokens = sess.cfg.max_output_tokens,
        .parallel_tool_calls = sess.cfg.parallel_tool_calls,
        .send_reasoning = sess.cfg.send_reasoning,
        .mid_turn_steering = sess.cfg.mid_turn_steering,
        .no_stream_options = sess.no_stream_options,
        .accounts = sess.cfg.accounts,
        .request_ends = sess.request_ends[0..sess.request_ends_len],
        .token = sess.cfg.token,
        .user_agent = sess.cfg.user_agent,
        .extra_headers = sess.cfg.extra_headers,
        .image_loader_ctx = sess.cfg.image_loader_ctx,
        .image_loader_fn = sess.cfg.image_loader_fn,
        .wire_cache = null,
    };

    var uncached = switch (sess.cfg.provider) {
        .openai_responses => if (comptime build_options.enable_responses)
            try core.providers.responses.buildRequest(gpa, req_ctx)
        else
            return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic)
            try core.providers.anthropic.buildRequest(gpa, req_ctx)
        else
            return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat)
            try core.providers.chat.buildRequest(gpa, req_ctx)
        else
            return error.ProviderDisabled,
    };
    defer uncached.deinit();

    if (!std.mem.eql(u8, uncached.body_json, cached_body_json)) {
        return error.WireCacheDivergence;
    }
}

fn transcriptHasImages(items: []const json_util.Value) bool {
    for (items) |it| {
        if (it != .object) continue;
        if (json_util.getArray(it, "content")) |parts| {
            for (parts) |p| {
                if (p == .object) {
                    if (json_util.getString(p, "type")) |t| {
                        if (core.transcript.isImagePartType(t)) return true;
                    }
                }
            }
        }
        if (json_util.getArray(it, "output")) |parts| {
            for (parts) |p| {
                if (p == .object) {
                    if (json_util.getString(p, "type")) |t| {
                        if (core.transcript.isImagePartType(t)) return true;
                    }
                }
            }
        }
    }
    return false;
}

fn transcriptHasReasoning(items: []const json_util.Value) bool {
    for (items) |it| {
        if (it != .object) continue;
        if (std.mem.eql(u8, json_util.getString(it, "type") orelse "", "reasoning")) return true;
        if (it.object.contains("reasoning_content") or it.object.contains("reasoning") or it.object.contains("reasoning_details")) return true;
        if (json_util.getArray(it, "content")) |parts| {
            for (parts) |p| {
                if (p == .object) {
                    const pt = json_util.getString(p, "type") orelse "";
                    if (std.mem.eql(u8, pt, "thinking") or std.mem.eql(u8, pt, "redacted_thinking")) return true;
                }
            }
        }
    }
    return false;
}

fn appendOrphanToolCallToTranscript(gpa: Allocator, sess: *harness.Session) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    const raw = switch (sess.cfg.provider) {
        .openai_responses => "{\"type\":\"function_call\",\"id\":\"fc_orphan\",\"call_id\":\"sim_orphan\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo orphan\\\"}\"}",
        .anthropic => "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_orphan\",\"name\":\"bash\",\"input\":{\"command\":\"echo orphan\"}}]}",
        .openai_chat => "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_orphan\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo orphan\\\"}\"}}]}",
    };
    const val = try json_util.parseLeaky(aa, raw);
    try sess.transcript.appendClone(val);
}

fn validBaseTranscriptForEdit(
    gpa: Allocator,
    disk_bytes: ?[]const u8,
    sim_last_good: ?[]const u8,
    sess: *harness.Session,
) ![]u8 {
    if (disk_bytes) |d| {
        if (isValidTranscriptJson(gpa, d)) return gpa.dupe(u8, d);
    }
    if (sim_last_good) |lg| {
        if (isValidTranscriptJson(gpa, lg)) return gpa.dupe(u8, lg);
    }
    return sess.transcript.serialize(gpa);
}

fn isValidTranscriptJson(gpa: Allocator, raw: []const u8) bool {
    validateTranscriptJson(gpa, raw) catch return false;
    return true;
}

fn validateTranscriptJson(gpa: Allocator, raw: []const u8) !void {
    var parsed = try json_util.parse(gpa, raw);
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTranscriptRoot;
    const items = parsed.value.object.get("items") orelse return error.MissingTranscriptItems;
    if (items != .array) return error.InvalidTranscriptItems;
}

fn providerOpenCalls(gpa: Allocator, provider: pmod.ProviderKind, items: []const json_util.Value) ![][]u8 {
    return switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses) responses.openCalls(gpa, items) else error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic) anthropic.openCalls(gpa, items) else error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat) chat.openCalls(gpa, items) else error.ProviderDisabled,
    };
}

fn buildSyntheticBlock(gpa: Allocator, pattern: []const u8, target_len: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.ensureTotalCapacity(gpa, target_len + pattern.len);
    while (buf.items.len < target_len) {
        try buf.appendSlice(gpa, pattern);
    }
    buf.shrinkRetainingCapacity(target_len);
    return buf.toOwnedSlice(gpa);
}

fn feedWsAndFree(gpa: Allocator, sess: *harness.Session, frame: []const u8, now_ms: i64) !void {
    if (try sess.feedWsTextFrame(frame, now_ms)) |out_frames| {
        defer {
            for (out_frames) |f| gpa.free(f);
            gpa.free(out_frames);
        }
    }
}

fn feedSseInRandomChunks(
    sess: *harness.Session,
    payload: []const u8,
    rng: std.Random,
    now_ms: *i64,
) !void {
    var offset: usize = 0;
    while (offset < payload.len) {
        const chunk_len = @min(payload.len - offset, 1 + @as(usize, rng.uintLessThan(u8, 37)));
        try sess.feedSseChunk(payload[offset .. offset + chunk_len], now_ms.*);
        offset += chunk_len;
        now_ms.* += 1;
        if (sess.phase != .awaiting_http) return;
    }
    if (sess.phase == .awaiting_http) {
        try sess.feedSseEof(null, now_ms.*);
    }
}

// ---- External transcript mutation helpers ----------------------------------

fn mutateTranscriptAppendUser(
    gpa: Allocator,
    raw: []const u8,
    provider: pmod.ProviderKind,
    text: []const u8,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    var parsed = try json_util.parseLeaky(aa, raw);
    if (parsed != .object) return gpa.dupe(u8, raw);
    const items_ptr = parsed.object.getPtr("items") orelse return gpa.dupe(u8, raw);
    if (items_ptr.* != .array) return gpa.dupe(u8, raw);

    var part: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &part, "type", "input_text");
    try json_util.putString(aa, &part, "text", text);
    const msg = switch (provider) {
        .openai_responses => if (comptime build_options.enable_responses) try responses.user(aa, &.{.{ .object = part }}) else return error.ProviderDisabled,
        .anthropic => if (comptime build_options.enable_anthropic) try anthropic.user(aa, &.{.{ .object = part }}) else return error.ProviderDisabled,
        .openai_chat => if (comptime build_options.enable_chat) try chat.user(aa, &.{.{ .object = part }}) else return error.ProviderDisabled,
    };
    try items_ptr.array.append(msg);
    return serializeWrapperWithNewline(gpa, parsed);
}

fn mutateTranscriptValidUserEdit(
    gpa: Allocator,
    raw: []const u8,
    provider: pmod.ProviderKind,
    rng: std.Random,
    edit_id: u32,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    var parsed = try json_util.parseLeaky(aa, raw);
    if (parsed != .object) return gpa.dupe(u8, raw);
    const items_ptr = parsed.object.getPtr("items") orelse return gpa.dupe(u8, raw);
    if (items_ptr.* != .array) return gpa.dupe(u8, raw);

    // Either modify an existing safe user text item or append a harmless user note item.
    if (rng.boolean() and items_ptr.array.items.len > 0) {
        for (items_ptr.array.items) |*it| {
            if (it.* != .object) continue;
            if (!std.mem.eql(u8, json_util.getString(it.*, "role") orelse "", "user")) continue;
            if (it.object.getPtr("content")) |c_ptr| {
                if (c_ptr.* == .string) {
                    const updated = try std.fmt.allocPrint(aa, "{s} [edited #{d}]", .{ c_ptr.string, edit_id });
                    c_ptr.* = .{ .string = updated };
                    return serializeWrapperWithNewline(gpa, parsed);
                } else if (c_ptr.* == .array and c_ptr.array.items.len == 1) {
                    const blk = &c_ptr.array.items[0];
                    if (blk.* == .object) {
                        const bt = json_util.getString(blk.*, "type") orelse "";
                        if (std.mem.eql(u8, bt, "input_text") or std.mem.eql(u8, bt, "text")) {
                            const old_txt = json_util.getString(blk.*, "text") orelse "";
                            const updated = try std.fmt.allocPrint(aa, "{s} [edited #{d}]", .{ old_txt, edit_id });
                            try json_util.putString(aa, &blk.object, "text", updated);
                            return serializeWrapperWithNewline(gpa, parsed);
                        }
                    }
                }
            }
        }
    }

    const note_text = try std.fmt.allocPrint(aa, "external edit note #{d}", .{edit_id});
    return mutateTranscriptAppendUser(gpa, raw, provider, note_text);
}

fn mutateTranscriptAppendBrokenItem(gpa: Allocator, raw: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();

    var parsed = try json_util.parseLeaky(aa, raw);
    if (parsed != .object) return gpa.dupe(u8, raw);
    const items_ptr = parsed.object.getPtr("items") orelse return gpa.dupe(u8, raw);
    if (items_ptr.* != .array) return gpa.dupe(u8, raw);

    var bad: json_util.ObjectMap = .empty;
    try json_util.putString(aa, &bad, "type", "broken_sim_item");
    try items_ptr.array.append(.{ .object = bad });
    return serializeWrapperWithNewline(gpa, parsed);
}

fn serializeWrapperWithNewline(gpa: Allocator, val: json_util.Value) ![]u8 {
    const body = try json_util.stringifyPretty(gpa, val);
    defer gpa.free(body);
    const out = try gpa.alloc(u8, body.len + 1);
    @memcpy(out[0..body.len], body);
    out[body.len] = '\n';
    return out;
}

// ---- Compaction request simulator ------------------------------------------

fn handleCompactionRequest(
    gpa: Allocator,
    sess: *harness.Session,
    provider: pmod.ProviderKind,
    model: []const u8,
    is_stream: bool,
    rng: std.Random,
    now_ms: *i64,
    fault_streak: *u32,
    just_finished_compaction_req: *bool,
    stats: *SimStats,
    call_seq: u64,
) !void {
    if (fault_streak.* < 2 and rng.uintLessThan(u8, 100) < 18) {
        fault_streak.* += 1;
        stats.faults += 1;
        const fkind = rng.uintLessThan(u8, 3);
        if (fkind == 0) {
            try sess.feedHttpResponse(503, null, "{\"error\":{\"message\":\"compaction backend busy\"}}", now_ms.*);
        } else if (fkind == 1) {
            try sess.feedNetworkError(.timeout, "compaction summary request timed out", now_ms.*);
        } else {
            // Empty summary triggers clean abortCompaction!
            try deliverTextReply(gpa, sess, provider, model, is_stream, "", false, false, rng, now_ms, call_seq, 40, 2);
        }
        return;
    }

    fault_streak.* = 0;
    const short_summary = "## Goal\nCompact checkpoint.\n## Progress\nContinuing.";
    try deliverTextReply(gpa, sess, provider, model, is_stream, short_summary, false, false, rng, now_ms, call_seq, 60, 12);
    just_finished_compaction_req.* = true;
}

// ---- Responses WebSocket request simulator ---------------------------------

fn handleWsRequest(
    gpa: Allocator,
    sess: *harness.Session,
    model: []const u8,
    rng: std.Random,
    now_ms: *i64,
    fault_streak: *u32,
    successful_turns: *u32,
    turn_budget: u32,
    compaction_enabled: bool,
    stats: *SimStats,
    call_seq: u64,
) !void {
    const roll = if (fault_streak.* >= 3) 90 else rng.uintLessThan(u8, 100);

    if (roll < 14) {
        // WS handshake error: 403/426 trigger HTTP fallback, 429/500 retry, 401 refreshes chatgpt auth!
        fault_streak.* += 1;
        stats.faults += 1;
        const codes = [_]u16{ 403, 426, 429, 500, 401 };
        const st = codes[rng.uintLessThan(usize, codes.len)];
        const ra: ?[]const u8 = if (st == 429 and rng.boolean()) "1" else null;
        const body = switch (st) {
            429 => "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"too many ws requests\"}}",
            401 => "{\"error\":{\"code\":\"invalid_api_key\",\"message\":\"token expired\"}}",
            else => "{\"error\":{\"message\":\"ws upgrade error\"}}",
        };
        try sess.feedWsHandshakeError(st, ra, body, now_ms.*);
        return;
    }

    if (roll < 20) {
        // Pre-stream WS connect failure -> immediate HTTP SSE fallback
        fault_streak.* += 1;
        stats.faults += 1;
        try sess.feedNetworkError(.connection_reset, "ws tcp connect reset", now_ms.*);
        return;
    }

    if (roll < 28) {
        // Mid-stream WS network drop after response.created
        fault_streak.* += 1;
        stats.faults += 1;
        const created = try std.fmt.allocPrint(gpa, "{{\"type\":\"response.created\",\"response\":{{\"id\":\"ws_r_{d}\",\"status\":\"in_progress\"}}}}", .{call_seq});
        defer gpa.free(created);
        try feedWsAndFree(gpa, sess, created, now_ms.*);
        try feedWsAndFree(gpa, sess, "{\"type\":\"response.output_text.delta\",\"delta\":\"partial...\"}", now_ms.*);
        try sess.feedNetworkError(.connection_reset, "ws connection dropped mid-stream", now_ms.*);
        return;
    }

    if (roll < 34) {
        // Mid-stream WS response.failed event
        fault_streak.* += 1;
        stats.faults += 1;
        const created = try std.fmt.allocPrint(gpa, "{{\"type\":\"response.created\",\"response\":{{\"id\":\"ws_f_{d}\",\"status\":\"in_progress\"}}}}", .{call_seq});
        defer gpa.free(created);
        try feedWsAndFree(gpa, sess, created, now_ms.*);
        try feedWsAndFree(gpa, sess, "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"server_error\",\"message\":\"transient ws failure\"}}}", now_ms.*);
        return;
    }

    if (roll < 39) {
        // Mid-stream cancel during WS response
        const created = try std.fmt.allocPrint(gpa, "{{\"type\":\"response.created\",\"response\":{{\"id\":\"ws_c_{d}\",\"status\":\"in_progress\"}}}}", .{call_seq});
        defer gpa.free(created);
        try feedWsAndFree(gpa, sess, created, now_ms.*);
        try feedWsAndFree(gpa, sess, "{\"type\":\"response.output_text.delta\",\"delta\":\"working...\"}", now_ms.*);
        sess.cancel();
        stats.cancels += 1;
        return;
    }

    // Valid WS turn (with or without mid-turn steering!)
    fault_streak.* = 0;
    const do_steer = roll < 62;
    const emit_tools = successful_turns.* < turn_budget and rng.uintLessThan(u8, 100) < 58;
    const in_toks: u64 = 180 + rng.uintLessThan(u64, 240);
    const out_toks: u64 = 20 + rng.uintLessThan(u64, 40);

    if (do_steer) {
        const early_steer = rng.boolean();
        const steer_text = try std.fmt.allocPrint(gpa, "steer note {d}", .{call_seq});
        defer gpa.free(steer_text);

        if (early_steer) {
            if (try sess.queueSteer(steer_text, null)) |sf| gpa.free(sf);
            stats.steers += 1;
        }

        const created1 = try std.fmt.allocPrint(gpa, "{{\"type\":\"response.created\",\"response\":{{\"id\":\"ws_s1_{d}\",\"status\":\"in_progress\"}}}}", .{call_seq});
        defer gpa.free(created1);
        try feedWsAndFree(gpa, sess, created1, now_ms.*);

        if (!early_steer) {
            const steer_frame = try sess.queueSteer(steer_text, null);
            if (steer_frame) |sf| {
                defer gpa.free(sf);
                if (std.mem.indexOf(u8, sf, "response.steer") == null) return error.InvalidSteerFrame;
            }
            stats.steers += 1;
        }

        const accept_steer = rng.uintLessThan(u8, 100) < 75;
        if (accept_steer) {
            try feedWsAndFree(gpa, sess, "{\"type\":\"response.steer.accepted\"}", now_ms.*);
            try feedWsAndFree(gpa, sess, "{\"type\":\"response.output_text.delta\",\"delta\":\"part1 \"}", now_ms.*);
            try feedWsAndFree(
                gpa,
                sess,
                "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m_s1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"part1 \"}]}}",
                now_ms.*,
            );
            const done1_kind = if (rng.boolean()) "response.incomplete" else "response.completed";
            const done1_status = if (std.mem.eql(u8, done1_kind, "response.incomplete")) "incomplete" else "completed";
            const done1 = try std.fmt.allocPrint(
                gpa,
                "{{\"type\":\"{s}\",\"response\":{{\"id\":\"ws_s1_{d}\",\"status\":\"{s}\",\"model\":\"{s}\",\"output\":[],\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d}}}}}}}",
                .{ done1_kind, call_seq, done1_status, model, in_toks, out_toks },
            );
            defer gpa.free(done1);
            try feedWsAndFree(gpa, sess, done1, now_ms.*);

            // Continuation response after steer
            const created2 = try std.fmt.allocPrint(gpa, "{{\"type\":\"response.created\",\"response\":{{\"id\":\"ws_s2_{d}\",\"status\":\"in_progress\"}}}}", .{call_seq});
            defer gpa.free(created2);
            try feedWsAndFree(gpa, sess, created2, now_ms.*);

            try emitWsResponseBodyAndComplete(gpa, sess, model, emit_tools, compaction_enabled, rng, now_ms, call_seq, in_toks + 40, out_toks);
        } else {
            // Steer rejected -> resp1 finishes cleanly and message stays queued in inbox!
            try feedWsAndFree(gpa, sess, "{\"type\":\"response.steer.failed\"}", now_ms.*);
            try emitWsResponseBodyAndComplete(gpa, sess, model, emit_tools, compaction_enabled, rng, now_ms, call_seq, in_toks, out_toks);
        }
    } else {
        const created = try std.fmt.allocPrint(gpa, "{{\"type\":\"response.created\",\"response\":{{\"id\":\"ws_n_{d}\",\"status\":\"in_progress\"}}}}", .{call_seq});
        defer gpa.free(created);
        try feedWsAndFree(gpa, sess, created, now_ms.*);
        try emitWsResponseBodyAndComplete(gpa, sess, model, emit_tools, compaction_enabled, rng, now_ms, call_seq, in_toks, out_toks);
    }

    successful_turns.* += 1;
}

fn emitWsResponseBodyAndComplete(
    gpa: Allocator,
    sess: *harness.Session,
    model: []const u8,
    emit_tools: bool,
    compaction_enabled: bool,
    rng: std.Random,
    now_ms: *i64,
    call_seq: u64,
    in_toks: u64,
    out_toks: u64,
) !void {
    if (emit_tools) {
        const n_calls: usize = 1 + rng.uintLessThan(usize, 3);
        for (0..n_calls) |j| {
            const fc = try std.fmt.allocPrint(
                gpa,
                "{{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{{\"type\":\"function_call\",\"id\":\"fc_{d}_{d}\",\"call_id\":\"sim_ws_{d}_{d}\",\"name\":\"bash\",\"arguments\":\"{{\\\"command\\\":\\\"echo ws_{d}_{d}\\\"}}\"}}}}",
                .{ j, call_seq, j, call_seq, j, call_seq, j },
            );
            defer gpa.free(fc);
            try feedWsAndFree(gpa, sess, fc, now_ms.*);
        }
    } else {
        const text = if (compaction_enabled)
            "Completed WS turn with verified checks and full analysis across modules."
        else
            "Done via WS.";
        try feedWsAndFree(gpa, sess, "{\"type\":\"response.output_text.delta\",\"delta\":\"Done\"}", now_ms.*);
        const msg = try std.fmt.allocPrint(
            gpa,
            "{{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{\"type\":\"message\",\"id\":\"m_{d}\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\"}}]}}}}",
            .{ call_seq, text },
        );
        defer gpa.free(msg);
        try feedWsAndFree(gpa, sess, msg, now_ms.*);
    }

    const done = try std.fmt.allocPrint(
        gpa,
        "{{\"type\":\"response.completed\",\"response\":{{\"id\":\"ws_done_{d}\",\"status\":\"completed\",\"model\":\"{s}\",\"output\":[],\"usage\":{{\"input_tokens\":{d},\"input_tokens_details\":{{\"cached_tokens\":{d}}},\"output_tokens\":{d}}}}}}}",
        .{ call_seq, model, in_toks, in_toks / 2, out_toks },
    );
    defer gpa.free(done);
    try feedWsAndFree(gpa, sess, done, now_ms.*);
}

// ---- HTTP (SSE + non-streaming JSON) request simulator ---------------------

fn handleHttpRequest(
    gpa: Allocator,
    sess: *harness.Session,
    provider: pmod.ProviderKind,
    model: []const u8,
    is_stream: bool,
    rng: std.Random,
    now_ms: *i64,
    fault_streak: *u32,
    successful_turns: *u32,
    turn_budget: u32,
    compaction_enabled: bool,
    stats: *SimStats,
    call_seq: u64,
) !void {
    const roll = if (fault_streak.* >= 3) 95 else rng.uintLessThan(u8, 100);

    if (roll < 7) {
        // HTTP 429 with numeric Retry-After, HTTP-date Retry-After, quota code, or missing header
        fault_streak.* += 1;
        stats.faults += 1;
        const ra_pick = rng.uintLessThan(u8, 4);
        const ra: ?[]const u8 = switch (ra_pick) {
            0 => "1",
            1 => "Tue, 14 Nov 2023 22:13:21 GMT",
            2 => "Thu, 01 Jan 1970 00:00:00 GMT",
            else => null,
        };
        const body = if (rng.uintLessThan(u8, 25) == 0)
            "{\"error\":{\"code\":\"" ++ core.errors.USAGE_LIMIT_CODE ++ "\",\"message\":\"plan usage limit reached\"}}"
        else if (provider == .anthropic)
            "{\"error\":{\"type\":\"rate_limit_error\",\"message\":\"rate limit exceeded\"}}"
        else
            "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"too many requests\"}}";
        try sess.feedHttpResponse(429, ra, body, now_ms.*);
        return;
    }

    if (roll < 15) {
        // HTTP 500 / 502 / 503 / 529
        fault_streak.* += 1;
        stats.faults += 1;
        const codes = [_]u16{ 500, 502, 503, 529 };
        const st = codes[rng.uintLessThan(usize, codes.len)];
        try sess.feedHttpResponse(st, null, "{\"error\":{\"type\":\"overloaded_error\",\"message\":\"upstream overloaded\"}}", now_ms.*);
        return;
    }

    if (roll < 20) {
        // HTTP 401 (triggers auth refresh for chatgpt auth_kind, terminal error for api_key)
        fault_streak.* += 1;
        stats.faults += 1;
        try sess.feedHttpResponse(401, null, "{\"error\":{\"code\":\"authentication_error\",\"message\":\"invalid or expired token\"}}", now_ms.*);
        return;
    }

    if (roll < 26) {
        // HTTP 400 context-length overflow -> triggers auto-compaction if enabled, or context_full!
        fault_streak.* += 1;
        stats.faults += 1;
        const body = if (rng.boolean())
            "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"context_length_exceeded: maximum context length reached\"}}"
        else
            "{\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 150000 tokens > 100000 maximum\"}}";
        try sess.feedHttpResponse(400, null, body, now_ms.*);
        return;
    }

    if (roll < 33) {
        // Network error (.timeout, .connection_reset, .dns_error, .connection_refused)
        fault_streak.* += 1;
        stats.faults += 1;
        const kinds = [_]harness.NetworkErrorKind{ .timeout, .connection_reset, .dns_error, .connection_refused };
        const nk = kinds[rng.uintLessThan(usize, kinds.len)];
        try sess.feedNetworkError(nk, "simulated transport failure", now_ms.*);
        return;
    }

    if (roll < 39 and is_stream) {
        // Truncated SSE: partial chunk + EOF before terminal event -> StreamInterrupted
        fault_streak.* += 1;
        stats.faults += 1;
        const partial = switch (provider) {
            .openai_responses => "data: {\"type\":\"response.output_text.delta\",\"delta\":\"cut off\"}\n\n",
            .anthropic => "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m_t\",\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":50,\"output_tokens\":1}}}\n\n",
            .openai_chat => "data: {\"id\":\"c_t\",\"model\":\"qwen3.8-max\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"cut\"},\"finish_reason\":null}]}\n\n",
        };
        try sess.feedSseChunk(partial, now_ms.*);
        if (sess.phase == .awaiting_http) {
            try sess.feedSseEof(null, now_ms.*);
        }
        return;
    }

    if (roll < 42 and !is_stream) {
        // Non-stream 200 with broken JSON -> unreadable retry
        fault_streak.* += 1;
        stats.faults += 1;
        try sess.feedHttpResponse(200, null, "{broken non-stream json", now_ms.*);
        return;
    }

    if (roll < 45 and is_stream) {
        // Mid-stream cancel()
        try sess.feedSseChunk(": keepalive\n\n", now_ms.*);
        sess.cancel();
        stats.cancels += 1;
        return;
    }

    if (roll < 47) {
        // Refusal hard-stop
        fault_streak.* = 0;
        try deliverRefusal(gpa, sess, provider, model, is_stream, rng, now_ms, call_seq);
        return;
    }

    if (roll < 50) {
        // Empty reply (exercises empty_replies retry guard!)
        fault_streak.* += 1;
        stats.faults += 1;
        try deliverTextReply(gpa, sess, provider, model, is_stream, "", false, false, rng, now_ms, call_seq, 50, 0);
        return;
    }

    // Valid provider-native response (optionally with malformed JSON lines interleaved in valid SSE!)
    fault_streak.* = 0;
    const interleave_malformed = is_stream and (roll < 58);
    if (interleave_malformed) stats.faults += 1;

    const emit_tools = successful_turns.* < turn_budget and rng.uintLessThan(u8, 100) < 62;
    const in_toks: u64 = 160 + rng.uintLessThan(u64, 300);
    const out_toks: u64 = 20 + rng.uintLessThan(u64, 60);

    if (emit_tools) {
        const n_calls: usize = 1 + rng.uintLessThan(usize, 3); // 1..3 parallel bash tool calls
        try deliverToolCalls(gpa, sess, provider, model, is_stream, n_calls, interleave_malformed, rng, now_ms, call_seq, in_toks, out_toks);
    } else {
        const reply_text = if (compaction_enabled)
            "Finished inspecting workspace and verified all checks cleanly."
        else
            "All checks passed.";
        try deliverTextReply(gpa, sess, provider, model, is_stream, reply_text, true, interleave_malformed, rng, now_ms, call_seq, in_toks, out_toks);
    }
    successful_turns.* += 1;
}

// ---- Provider-native response builders (SSE & non-stream JSON) -------------

fn deliverTextReply(
    gpa: Allocator,
    sess: *harness.Session,
    provider: pmod.ProviderKind,
    model: []const u8,
    is_stream: bool,
    text: []const u8,
    include_reasoning: bool,
    interleave_malformed: bool,
    rng: std.Random,
    now_ms: *i64,
    call_seq: u64,
    in_toks: u64,
    out_toks: u64,
) !void {
    if (!is_stream) {
        const body = switch (provider) {
            .openai_responses => blk: {
                if (text.len == 0) {
                    break :blk try std.fmt.allocPrint(
                        gpa,
                        "{{\"id\":\"r_{d}\",\"status\":\"completed\",\"model\":\"{s}\",\"output\":[],\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d}}}}}",
                        .{ call_seq, model, in_toks, out_toks },
                    );
                }
                const esc = try json_util.stringify(gpa, text);
                defer gpa.free(esc);
                break :blk try std.fmt.allocPrint(
                    gpa,
                    "{{\"id\":\"r_{d}\",\"status\":\"completed\",\"model\":\"{s}\",\"output\":[{{\"type\":\"message\",\"id\":\"m_{d}\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":{s}}}]}}],\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d}}}}}",
                    .{ call_seq, model, call_seq, esc, in_toks, out_toks },
                );
            },
            .anthropic => blk: {
                if (text.len == 0) {
                    break :blk try std.fmt.allocPrint(
                        gpa,
                        "{{\"id\":\"m_{d}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"{s}\",\"content\":[],\"stop_reason\":\"end_turn\",\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d}}}}}",
                        .{ call_seq, model, in_toks, out_toks },
                    );
                }
                const esc = try json_util.stringify(gpa, text);
                defer gpa.free(esc);
                break :blk try std.fmt.allocPrint(
                    gpa,
                    "{{\"id\":\"m_{d}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"{s}\",\"content\":[{{\"type\":\"text\",\"text\":{s}}}],\"stop_reason\":\"end_turn\",\"usage\":{{\"input_tokens\":{d},\"cache_read_input_tokens\":{d},\"cache_creation_input_tokens\":20,\"output_tokens\":{d}}}}}",
                    .{ call_seq, model, esc, in_toks, in_toks / 2, out_toks },
                );
            },
            .openai_chat => blk: {
                const esc = try json_util.stringify(gpa, text);
                defer gpa.free(esc);
                break :blk try std.fmt.allocPrint(
                    gpa,
                    "{{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"message\":{{\"role\":\"assistant\",\"content\":{s}}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d}}}}}",
                    .{ call_seq, model, esc, in_toks, out_toks },
                );
            },
        };
        defer gpa.free(body);
        try sess.feedHttpResponse(200, null, body, now_ms.*);
        return;
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const esc = try json_util.stringify(gpa, text);
    defer gpa.free(esc);

    switch (provider) {
        .openai_responses => {
            if (include_reasoning) {
                try buf.appendSlice(gpa, "data: {\"type\":\"response.reasoning_summary_part.added\"}\n\n");
                try buf.appendSlice(gpa, "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"checking\"}\n\n");
                try buf.appendSlice(gpa, "data: {\"type\":\"response.reasoning_summary_part.done\"}\n\n");
                try buf.appendSlice(gpa, "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"enc_sim\"}}\n\n");
            }
            if (interleave_malformed) {
                try buf.appendSlice(gpa, ": keepalive\n\ndata: {malformed_json_line!!\n\n");
            }
            if (text.len > 0) {
                const mid = text.len / 2;
                const p1 = try json_util.stringify(gpa, text[0..mid]);
                defer gpa.free(p1);
                const p2 = try json_util.stringify(gpa, text[mid..]);
                defer gpa.free(p2);
                const d1 = try std.fmt.allocPrint(gpa, "data: {{\"type\":\"response.output_text.delta\",\"delta\":{s}}}\n\n", .{p1});
                defer gpa.free(d1);
                const d2 = try std.fmt.allocPrint(gpa, "data: {{\"type\":\"response.output_text.delta\",\"delta\":{s}}}\n\n", .{p2});
                defer gpa.free(d2);
                try buf.appendSlice(gpa, d1);
                try buf.appendSlice(gpa, d2);
                const item_ev = try std.fmt.allocPrint(
                    gpa,
                    "data: {{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{{\"type\":\"message\",\"id\":\"m_{d}\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":{s}}}]}}}}\n\n",
                    .{ call_seq, esc },
                );
                defer gpa.free(item_ev);
                try buf.appendSlice(gpa, item_ev);
            }
            const done_ev = try std.fmt.allocPrint(
                gpa,
                "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r_{d}\",\"status\":\"completed\",\"model\":\"{s}\",\"output\":[],\"usage\":{{\"input_tokens\":{d},\"input_tokens_details\":{{\"cached_tokens\":{d}}},\"output_tokens\":{d}}}}}}}\n\n",
                .{ call_seq, model, in_toks, in_toks / 2, out_toks },
            );
            defer gpa.free(done_ev);
            try buf.appendSlice(gpa, done_ev);
        },

        .anthropic => {
            const ms = try std.fmt.allocPrint(
                gpa,
                "event: message_start\ndata: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m_{d}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"{s}\",\"usage\":{{\"input_tokens\":{d},\"cache_read_input_tokens\":{d},\"cache_creation_input_tokens\":16,\"output_tokens\":1}}}}}}\n\n",
                .{ call_seq, model, in_toks, in_toks / 2 },
            );
            defer gpa.free(ms);
            try buf.appendSlice(gpa, ms);

            var blk_idx: usize = 0;
            if (include_reasoning) {
                try buf.appendSlice(gpa, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n");
                try buf.appendSlice(gpa, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"plan\"}}\n\n");
                try buf.appendSlice(gpa, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig_sim\"}}\n\n");
                try buf.appendSlice(gpa, "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n");
                blk_idx = 1;
            }
            if (interleave_malformed) {
                try buf.appendSlice(gpa, "event: ping\ndata: {\"type\":\"ping\"}\n\ndata: {not_json_keepalive\n\n");
            }
            if (text.len > 0) {
                const mid = text.len / 2;
                const p1 = try json_util.stringify(gpa, text[0..mid]);
                defer gpa.free(p1);
                const p2 = try json_util.stringify(gpa, text[mid..]);
                defer gpa.free(p2);
                const evs = try std.fmt.allocPrint(
                    gpa,
                    "event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n" ++
                        "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"text_delta\",\"text\":{s}}}}}\n\n" ++
                        "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"text_delta\",\"text\":{s}}}}}\n\n" ++
                        "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n",
                    .{ blk_idx, blk_idx, p1, blk_idx, p2, blk_idx },
                );
                defer gpa.free(evs);
                try buf.appendSlice(gpa, evs);
            }
            const md = try std.fmt.allocPrint(
                gpa,
                "event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"end_turn\"}},\"usage\":{{\"output_tokens\":{d}}}}}\n\n" ++
                    "event: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n",
                .{out_toks},
            );
            defer gpa.free(md);
            try buf.appendSlice(gpa, md);
        },

        .openai_chat => {
            if (include_reasoning) {
                const rc = try std.fmt.allocPrint(
                    gpa,
                    "data: {{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"reasoning_content\":\"analyzing\"}},\"finish_reason\":null}}]}}\n\n",
                    .{ call_seq, model },
                );
                defer gpa.free(rc);
                try buf.appendSlice(gpa, rc);
            }
            if (interleave_malformed) {
                try buf.appendSlice(gpa, ": openrouter processing\n\ndata: {malformed_chunk}\n\n");
            }
            if (text.len > 0) {
                const mid = text.len / 2;
                const p1 = try json_util.stringify(gpa, text[0..mid]);
                defer gpa.free(p1);
                const p2 = try json_util.stringify(gpa, text[mid..]);
                defer gpa.free(p2);
                const c1 = try std.fmt.allocPrint(
                    gpa,
                    "data: {{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{\"content\":{s}}},\"finish_reason\":null}}]}}\n\n" ++
                        "data: {{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{\"content\":{s}}},\"finish_reason\":null}}]}}\n\n",
                    .{ call_seq, model, p1, call_seq, model, p2 },
                );
                defer gpa.free(c1);
                try buf.appendSlice(gpa, c1);
            }
            const fin = try std.fmt.allocPrint(
                gpa,
                "data: {{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d},\"prompt_tokens_details\":{{\"cached_tokens\":{d}}}}}}}\n\n" ++
                    "data: [DONE]\n\n",
                .{ call_seq, model, in_toks, out_toks, in_toks / 2 },
            );
            defer gpa.free(fin);
            try buf.appendSlice(gpa, fin);
        },
    }

    try feedSseInRandomChunks(sess, buf.items, rng, now_ms);
}

fn deliverToolCalls(
    gpa: Allocator,
    sess: *harness.Session,
    provider: pmod.ProviderKind,
    model: []const u8,
    is_stream: bool,
    n_calls: usize,
    interleave_malformed: bool,
    rng: std.Random,
    now_ms: *i64,
    call_seq: u64,
    in_toks: u64,
    out_toks: u64,
) !void {
    if (!is_stream) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        switch (provider) {
            .openai_responses => {
                const head = try std.fmt.allocPrint(gpa, "{{\"id\":\"r_{d}\",\"status\":\"completed\",\"model\":\"{s}\",\"output\":[", .{ call_seq, model });
                defer gpa.free(head);
                try buf.appendSlice(gpa, head);
                for (0..n_calls) |j| {
                    if (j > 0) try buf.append(gpa, ',');
                    const item = try std.fmt.allocPrint(
                        gpa,
                        "{{\"type\":\"function_call\",\"id\":\"fc_{d}_{d}\",\"call_id\":\"sim_r_{d}_{d}\",\"name\":\"bash\",\"arguments\":\"{{\\\"command\\\":\\\"echo r_{d}_{d}\\\"}}\"}}",
                        .{ call_seq, j, call_seq, j, call_seq, j },
                    );
                    defer gpa.free(item);
                    try buf.appendSlice(gpa, item);
                }
                const tail = try std.fmt.allocPrint(gpa, "],\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d}}}}}", .{ in_toks, out_toks });
                defer gpa.free(tail);
                try buf.appendSlice(gpa, tail);
            },
            .anthropic => {
                const head = try std.fmt.allocPrint(gpa, "{{\"id\":\"m_{d}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"{s}\",\"content\":[", .{ call_seq, model });
                defer gpa.free(head);
                try buf.appendSlice(gpa, head);
                for (0..n_calls) |j| {
                    if (j > 0) try buf.append(gpa, ',');
                    const item = try std.fmt.allocPrint(
                        gpa,
                        "{{\"type\":\"tool_use\",\"id\":\"toolu_{d}_{d}\",\"name\":\"bash\",\"input\":{{\"command\":\"echo a_{d}_{d}\"}}}}",
                        .{ call_seq, j, call_seq, j },
                    );
                    defer gpa.free(item);
                    try buf.appendSlice(gpa, item);
                }
                const tail = try std.fmt.allocPrint(gpa, "],\"stop_reason\":\"tool_use\",\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d}}}}}", .{ in_toks, out_toks });
                defer gpa.free(tail);
                try buf.appendSlice(gpa, tail);
            },
            .openai_chat => {
                const head = try std.fmt.allocPrint(
                    gpa,
                    "{{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[",
                    .{ call_seq, model },
                );
                defer gpa.free(head);
                try buf.appendSlice(gpa, head);
                for (0..n_calls) |j| {
                    if (j > 0) try buf.append(gpa, ',');
                    const item = try std.fmt.allocPrint(
                        gpa,
                        "{{\"id\":\"call_{d}_{d}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":\"{{\\\"command\\\":\\\"echo c_{d}_{d}\\\"}}\"}}}}",
                        .{ call_seq, j, call_seq, j },
                    );
                    defer gpa.free(item);
                    try buf.appendSlice(gpa, item);
                }
                const tail = try std.fmt.allocPrint(
                    gpa,
                    "]}},\"finish_reason\":\"tool_calls\"}}],\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d}}}}}",
                    .{ in_toks, out_toks },
                );
                defer gpa.free(tail);
                try buf.appendSlice(gpa, tail);
            },
        }
        try sess.feedHttpResponse(200, null, buf.items, now_ms.*);
        return;
    }

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    switch (provider) {
        .openai_responses => {
            if (interleave_malformed) {
                try buf.appendSlice(gpa, "data: {bad_json_line\n\n");
            }
            for (0..n_calls) |j| {
                // Occasionally emit invalid bash arguments (missing `command`) to exercise invalidArguments()!
                const bad_args = (j == 0 and rng.uintLessThan(u8, 100) < 6);
                const item = if (bad_args)
                    try std.fmt.allocPrint(
                        gpa,
                        "data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{{\"type\":\"function_call\",\"id\":\"fc_{d}_{d}\",\"call_id\":\"sim_r_{d}_{d}\",\"name\":\"bash\",\"arguments\":\"{{}}\"}}}}\n\n",
                        .{ j, call_seq, j, call_seq, j },
                    )
                else
                    try std.fmt.allocPrint(
                        gpa,
                        "data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{{\"type\":\"function_call\",\"id\":\"fc_{d}_{d}\",\"call_id\":\"sim_r_{d}_{d}\",\"name\":\"bash\",\"arguments\":\"{{\\\"command\\\":\\\"echo r_{d}_{d}\\\"}}\"}}}}\n\n",
                        .{ j, call_seq, j, call_seq, j, call_seq, j },
                    );
                defer gpa.free(item);
                try buf.appendSlice(gpa, item);
            }
            const done = try std.fmt.allocPrint(
                gpa,
                "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r_{d}\",\"status\":\"completed\",\"model\":\"{s}\",\"output\":[],\"usage\":{{\"input_tokens\":{d},\"input_tokens_details\":{{\"cached_tokens\":{d}}},\"output_tokens\":{d}}}}}}}\n\n",
                .{ call_seq, model, in_toks, in_toks / 2, out_toks },
            );
            defer gpa.free(done);
            try buf.appendSlice(gpa, done);
        },

        .anthropic => {
            const ms = try std.fmt.allocPrint(
                gpa,
                "event: message_start\ndata: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m_{d}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"{s}\",\"usage\":{{\"input_tokens\":{d},\"cache_read_input_tokens\":{d},\"cache_creation_input_tokens\":12,\"output_tokens\":1}}}}}}\n\n",
                .{ call_seq, model, in_toks, in_toks / 2 },
            );
            defer gpa.free(ms);
            try buf.appendSlice(gpa, ms);

            if (interleave_malformed) {
                try buf.appendSlice(gpa, "data: {corrupt_anthropic_keepalive\n\n");
            }
            for (0..n_calls) |j| {
                const evs = try std.fmt.allocPrint(
                    gpa,
                    "event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"toolu_{d}_{d}\",\"name\":\"bash\",\"input\":{{}}}}}}\n\n" ++
                        "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"command\\\":\\\"echo \"}}}}\n\n" ++
                        "event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"a_{d}_{d}\\\"}}\"}}}}\n\n" ++
                        "event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n",
                    .{ j, call_seq, j, j, j, call_seq, j, j },
                );
                defer gpa.free(evs);
                try buf.appendSlice(gpa, evs);
            }
            const md = try std.fmt.allocPrint(
                gpa,
                "event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":{d}}}}}\n\n" ++
                    "event: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n",
                .{out_toks},
            );
            defer gpa.free(md);
            try buf.appendSlice(gpa, md);
        },

        .openai_chat => {
            if (interleave_malformed) {
                try buf.appendSlice(gpa, "data: {bad_chat_json\n\n");
            }
            for (0..n_calls) |j| {
                const c1 = try std.fmt.allocPrint(
                    gpa,
                    "data: {{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"id\":\"call_{d}_{d}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":\"{{\\\"command\\\":\\\"echo \"}}}}]}},\"finish_reason\":null}}]}}\n\n" ++
                        "data: {{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"function\":{{\"arguments\":\"c_{d}_{d}\\\"}}\"}}]}},\"finish_reason\":null}}]}}\n\n",
                    .{ call_seq, model, j, call_seq, j, call_seq, model, j, call_seq, j },
                );
                defer gpa.free(c1);
                try buf.appendSlice(gpa, c1);
            }
            const fin = try std.fmt.allocPrint(
                gpa,
                "data: {{\"id\":\"c_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"tool_calls\"}}],\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d}}}}}\n\n" ++
                    "data: [DONE]\n\n",
                .{ call_seq, model, in_toks, out_toks },
            );
            defer gpa.free(fin);
            try buf.appendSlice(gpa, fin);
        },
    }

    try feedSseInRandomChunks(sess, buf.items, rng, now_ms);
}

fn deliverRefusal(
    gpa: Allocator,
    sess: *harness.Session,
    provider: pmod.ProviderKind,
    model: []const u8,
    is_stream: bool,
    rng: std.Random,
    now_ms: *i64,
    call_seq: u64,
) !void {
    if (!is_stream) {
        const body = switch (provider) {
            .openai_responses => try std.fmt.allocPrint(
                gpa,
                "{{\"id\":\"rf_{d}\",\"status\":\"completed\",\"model\":\"{s}\",\"output\":[{{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{{\"type\":\"refusal\",\"refusal\":\"declined\"}}]}}],\"usage\":{{\"input_tokens\":40,\"output_tokens\":5}}}}",
                .{ call_seq, model },
            ),
            .anthropic => try std.fmt.allocPrint(
                gpa,
                "{{\"id\":\"rf_{d}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"{s}\",\"content\":[{{\"type\":\"text\",\"text\":\"no\"}}],\"stop_reason\":\"refusal\",\"stop_details\":{{\"type\":\"refusal\",\"category\":\"policy\"}},\"usage\":{{\"input_tokens\":40,\"output_tokens\":5}}}}",
                .{ call_seq, model },
            ),
            .openai_chat => try std.fmt.allocPrint(
                gpa,
                "{{\"id\":\"rf_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"refusal\":\"declined\"}},\"finish_reason\":\"content_filter\"}}],\"usage\":{{\"prompt_tokens\":40,\"completion_tokens\":5}}}}",
                .{ call_seq, model },
            ),
        };
        defer gpa.free(body);
        try sess.feedHttpResponse(200, null, body, now_ms.*);
        return;
    }

    const sse_body = switch (provider) {
        .openai_responses => try std.fmt.allocPrint(
            gpa,
            "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{{\"type\":\"refusal\",\"refusal\":\"declined\"}}]}}}}\n\n" ++
                "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"rf_{d}\",\"status\":\"completed\",\"model\":\"{s}\",\"output\":[],\"usage\":{{\"input_tokens\":40,\"output_tokens\":5}}}}}}\n\n",
            .{ call_seq, model },
        ),
        .anthropic => try std.fmt.allocPrint(
            gpa,
            "event: message_start\ndata: {{\"type\":\"message_start\",\"message\":{{\"id\":\"rf_{d}\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"{s}\",\"usage\":{{\"input_tokens\":40,\"output_tokens\":1}}}}}}\n\n" ++
                "event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"refusal\",\"stop_details\":{{\"type\":\"refusal\",\"category\":\"policy\"}}}},\"usage\":{{\"output_tokens\":5}}}}\n\n" ++
                "event: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n",
            .{ call_seq, model },
        ),
        .openai_chat => try std.fmt.allocPrint(
            gpa,
            "data: {{\"id\":\"rf_{d}\",\"model\":\"{s}\",\"choices\":[{{\"index\":0,\"delta\":{{\"refusal\":\"declined\"}},\"finish_reason\":\"content_filter\"}}],\"usage\":{{\"prompt_tokens\":40,\"completion_tokens\":5}}}}\n\n" ++
                "data: [DONE]\n\n",
            .{ call_seq, model },
        ),
    };
    defer gpa.free(sse_body);
    try feedSseInRandomChunks(sess, sse_body, rng, now_ms);
}
