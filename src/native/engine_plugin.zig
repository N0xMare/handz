const std = @import("std");
const builtin = @import("builtin");

/// Optional C-ABI `dlopen` seam for zero-HTTP, token-native local GPU inference engines
/// (e.g. a co-located Blackwell `sm_120` `qwengine` shared library).
/// Zero compile-time CUDA/C++ dependencies in `handz`.
pub const HzEngineHandle = *anyopaque;

pub const TokenCallback = *const fn (
    user_data: ?*anyopaque,
    text_ptr: ?[*]const u8,
    text_len: usize,
    is_reasoning: u8,
) callconv(.c) c_int;

pub const WireItem = extern struct {
    json_ptr: [*]const u8,
    json_len: usize,
    sha256: [32]u8,
};

pub const ENGINE_ABI_VERSION: u32 = 2;
pub const MAX_CONCURRENT_LIMIT: u32 = 1024;

pub const GenerateParams = extern struct {
    request_id: u64,
    session_id_ptr: [*]const u8,
    session_id_len: usize,
    prompt_ptr: [*]const u8,
    prompt_len: usize,
    prompt_sha256: [32]u8,
    items_ptr: ?[*]const WireItem,
    item_count: usize,
    stable_prefix_count: usize,
    tools_json_ptr: [*]const u8,
    tools_json_len: usize,
    max_tokens: u32,
    temperature: f32,
    on_token: ?TokenCallback,
    user_data: ?*anyopaque,
};

pub const GenerateResult = extern struct {
    status: c_int,
    prompt_tokens: u64,
    cached_tokens: u64,
    output_tokens: u64,
    response_json_ptr: ?[*]const u8,
    response_json_len: usize,
};

pub const FnAbiVersion = *const fn () callconv(.c) u32;
pub const FnVersion = *const fn () callconv(.c) [*:0]const u8;
pub const FnCreate = *const fn (config_json_ptr: [*]const u8, config_json_len: usize) callconv(.c) ?HzEngineHandle;
pub const FnDestroy = *const fn (handle: HzEngineHandle) callconv(.c) void;
pub const FnGenerate = *const fn (handle: HzEngineHandle, params: *const GenerateParams, out: *GenerateResult) callconv(.c) c_int;
pub const FnFreeResult = *const fn (handle: HzEngineHandle, out: *GenerateResult) callconv(.c) void;
/// Cancels an in-flight generation (`request_id > 0` targets one request; `request_id == 0` cancels all).
pub const FnCancel = *const fn (handle: HzEngineHandle, request_id: u64) callconv(.c) void;
/// Optional concurrency query returning max simultaneous `hz_engine_generate` calls (`0` or absent => `1`; clamped to `1..1024`).
pub const FnMaxConcurrent = *const fn (handle: HzEngineHandle) callconv(.c) u32;
/// Optional session-end hook allowing the engine to release per-session KV cache pages.
pub const FnSessionEnd = *const fn (handle: HzEngineHandle, session_id_ptr: [*]const u8, session_id_len: usize) callconv(.c) void;

pub const EnginePlugin = struct {
    lib: std.DynLib,
    abi_version_fn: FnAbiVersion,
    version_fn: FnVersion,
    create_fn: FnCreate,
    destroy_fn: FnDestroy,
    generate_fn: FnGenerate,
    free_result_fn: ?FnFreeResult = null,
    cancel_fn: ?FnCancel = null,
    max_concurrent_fn: ?FnMaxConcurrent = null,
    session_end_fn: ?FnSessionEnd = null,

    pub const LoadError = error{
        UnsupportedPlatform,
        StaticBuildCannotDlopen,
        LibraryLoadFailed,
        MissingSymbol,
        IncompatibleAbiVersion,
    };

    fn validateAbiVersion(symbol: ?FnAbiVersion) error{IncompatibleAbiVersion}!FnAbiVersion {
        const abi_version_fn = symbol orelse return error.IncompatibleAbiVersion;
        if (abi_version_fn() != ENGINE_ABI_VERSION) return error.IncompatibleAbiVersion;
        return abi_version_fn;
    }

    pub fn load(path: []const u8) LoadError!EnginePlugin {
        if (comptime builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64) {
            return error.UnsupportedPlatform;
        }
        if (comptime builtin.os.tag == .linux and (!builtin.link_libc or (builtin.abi == .musl and builtin.link_mode == .static))) {
            return error.StaticBuildCannotDlopen;
        } else {
            var lib = std.DynLib.open(path) catch return error.LibraryLoadFailed;
            errdefer lib.close();

            const abi_version_fn = try validateAbiVersion(lib.lookup(FnAbiVersion, "hz_engine_abi_version"));
            const version_fn = lib.lookup(FnVersion, "hz_engine_version") orelse return error.MissingSymbol;
            const create_fn = lib.lookup(FnCreate, "hz_engine_create") orelse return error.MissingSymbol;
            const destroy_fn = lib.lookup(FnDestroy, "hz_engine_destroy") orelse return error.MissingSymbol;
            const generate_fn = lib.lookup(FnGenerate, "hz_engine_generate") orelse return error.MissingSymbol;

            return .{
                .lib = lib,
                .abi_version_fn = abi_version_fn,
                .version_fn = version_fn,
                .create_fn = create_fn,
                .destroy_fn = destroy_fn,
                .generate_fn = generate_fn,
                .free_result_fn = lib.lookup(FnFreeResult, "hz_engine_free_result"),
                .cancel_fn = lib.lookup(FnCancel, "hz_engine_cancel"),
                .max_concurrent_fn = lib.lookup(FnMaxConcurrent, "hz_engine_max_concurrent"),
                .session_end_fn = lib.lookup(FnSessionEnd, "hz_engine_session_end"),
            };
        }
    }

    pub fn close(self: *EnginePlugin) void {
        self.lib.close();
    }
};

/// The host must tear down all workers and warm sessions before destroying their shared engine.
pub const SharedEngine = struct {
    pub const InitError = EnginePlugin.LoadError || error{
        EngineCreateFailed,
        ConcurrentRequiresCancel,
    };

    plugin: EnginePlugin,
    handle: HzEngineHandle,
    max_concurrent: u32 = 1,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    in_flight: u32 = 0,
    closing: bool = false,
    next_request_id: u64 = 1,

    /// Queries and clamps `max_concurrent` (`1..MAX_CONCURRENT_LIMIT`). Fails closed with
    /// `error.ConcurrentRequiresCancel` when `max_concurrent > 1` without `cancel_fn`.
    pub fn validateMaxConcurrent(plugin: *const EnginePlugin, handle: HzEngineHandle) error{ConcurrentRequiresCancel}!u32 {
        const raw: u32 = if (plugin.max_concurrent_fn) |mf| mf(handle) else 1;
        const clamped: u32 = if (raw == 0) 1 else @min(raw, MAX_CONCURRENT_LIMIT);
        if (clamped > 1 and plugin.cancel_fn == null) {
            return error.ConcurrentRequiresCancel;
        }
        return clamped;
    }

    pub fn init(path: []const u8, config_json: []const u8) InitError!SharedEngine {
        var plugin = try EnginePlugin.load(path);
        errdefer plugin.close();
        const handle = plugin.create_fn(config_json.ptr, config_json.len) orelse return error.EngineCreateFailed;
        errdefer plugin.destroy_fn(handle);
        const max_conc = try validateMaxConcurrent(&plugin, handle);
        return .{
            .plugin = plugin,
            .handle = handle,
            .max_concurrent = max_conc,
        };
    }

    pub fn drainForShutdown(self: *SharedEngine, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.closing = true;
        self.mutex.unlock(io);

        self.cancelAllAndWake(io);

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.in_flight != 0) self.cond.waitUncancelable(io, &self.mutex);
    }

    pub fn deinit(self: *SharedEngine) void {
        self.drainForShutdown(std.Io.Threaded.global_single_threaded.io());
        std.debug.assert(self.in_flight == 0);
        self.plugin.destroy_fn(self.handle);
        self.plugin.close();
    }

    /// A caller setting `cancel_flag` must then call `wakeWaiters` under the same lock
    /// ordering as `RunControl.cancel`, so the wake cannot race past the flag check.
    pub fn acquireGenerate(self: *SharedEngine, io: std.Io, cancel_flag: ?*const std.atomic.Value(bool)) ?u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.closing or (cancel_flag != null and cancel_flag.?.load(.seq_cst))) return null;
            if (self.in_flight < self.max_concurrent) break;
            self.cond.waitUncancelable(io, &self.mutex);
        }
        self.in_flight += 1;
        const id = self.next_request_id;
        self.next_request_id +%= 1;
        if (self.next_request_id == 0) self.next_request_id = 1;
        return id;
    }

    pub fn releaseGenerate(self: *SharedEngine, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.debug.assert(self.in_flight > 0);
        self.in_flight -= 1;
        if (self.closing) self.cond.broadcast(io) else self.cond.signal(io);
    }

    pub fn wakeWaiters(self: *SharedEngine, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.cond.broadcast(io);
        self.mutex.unlock(io);
    }

    pub fn cancelRequest(self: *SharedEngine, request_id: u64) void {
        if (request_id == 0) return;
        if (self.plugin.cancel_fn) |cf| {
            cf(self.handle, request_id);
        }
    }

    pub fn cancelAll(self: *SharedEngine) void {
        if (self.plugin.cancel_fn) |cf| {
            cf(self.handle, 0);
        }
    }

    pub fn cancelAllAndWake(self: *SharedEngine, io: std.Io) void {
        self.cancelAll();
        self.wakeWaiters(io);
    }

    pub fn sessionEnd(self: *SharedEngine, session_id: []const u8) void {
        if (session_id.len == 0) return;
        if (self.plugin.session_end_fn) |sf| {
            sf(self.handle, session_id.ptr, session_id.len);
        }
    }
};

fn testAbiVersion() callconv(.c) u32 {
    return ENGINE_ABI_VERSION;
}

test "EnginePlugin rejects missing and incompatible ABI version symbols" {
    const Old = struct {
        fn abiVersion() callconv(.c) u32 {
            return 1;
        }
    };
    try std.testing.expectError(error.IncompatibleAbiVersion, EnginePlugin.validateAbiVersion(null));
    try std.testing.expectError(error.IncompatibleAbiVersion, EnginePlugin.validateAbiVersion(Old.abiVersion));
    _ = try EnginePlugin.validateAbiVersion(testAbiVersion);
}

test "engine_plugin cleanly reports missing library path or static build guard" {
    const expected_err: EnginePlugin.LoadError = if (comptime builtin.os.tag == .linux and (!builtin.link_libc or (builtin.abi == .musl and builtin.link_mode == .static)))
        error.StaticBuildCannotDlopen
    else
        error.LibraryLoadFailed;
    try std.testing.expectError(expected_err, EnginePlugin.load("/nonexistent/libqwengine_hz.so"));
    try std.testing.expectError(expected_err, SharedEngine.init("/nonexistent/libqwengine_hz.so", "{}"));
}

test "SharedEngine validateMaxConcurrent clamps bounds and enforces fail-closed cancel requirement" {
    const Stub = struct {
        reported: u32 = 1,

        fn versionFn() callconv(.c) [*:0]const u8 {
            return "stub";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?HzEngineHandle {
            return null;
        }
        fn destroyFn(_: HzEngineHandle) callconv(.c) void {}
        fn generateFn(_: HzEngineHandle, _: *const GenerateParams, _: *GenerateResult) callconv(.c) c_int {
            return 0;
        }
        fn cancelFn(_: HzEngineHandle, _: u64) callconv(.c) void {}
        fn maxConcFn(h: HzEngineHandle) callconv(.c) u32 {
            const self: *@This() = @ptrCast(@alignCast(h));
            return self.reported;
        }
    };

    var st = Stub{};
    var plugin = EnginePlugin{
        .lib = undefined,
        .abi_version_fn = testAbiVersion,
        .version_fn = Stub.versionFn,
        .create_fn = Stub.createFn,
        .destroy_fn = Stub.destroyFn,
        .generate_fn = Stub.generateFn,
    };
    const handle: HzEngineHandle = @ptrCast(&st);

    // Absent max_concurrent_fn defaults to 1 even without cancel_fn.
    try std.testing.expectEqual(@as(u32, 1), try SharedEngine.validateMaxConcurrent(&plugin, handle));

    // Zero or 1 is allowed without cancel_fn and clamps 0 -> 1.
    plugin.max_concurrent_fn = Stub.maxConcFn;
    st.reported = 0;
    try std.testing.expectEqual(@as(u32, 1), try SharedEngine.validateMaxConcurrent(&plugin, handle));
    st.reported = 1;
    try std.testing.expectEqual(@as(u32, 1), try SharedEngine.validateMaxConcurrent(&plugin, handle));

    // >1 without cancel_fn MUST fail closed with error.ConcurrentRequiresCancel.
    st.reported = 4;
    try std.testing.expectError(error.ConcurrentRequiresCancel, SharedEngine.validateMaxConcurrent(&plugin, handle));

    // With cancel_fn present, valid concurrency is accepted and upper-clamped to 1024.
    plugin.cancel_fn = Stub.cancelFn;
    try std.testing.expectEqual(@as(u32, 4), try SharedEngine.validateMaxConcurrent(&plugin, handle));
    st.reported = 9999;
    try std.testing.expectEqual(MAX_CONCURRENT_LIMIT, try SharedEngine.validateMaxConcurrent(&plugin, handle));
}

test "SharedEngine semaphore concurrency, cancelable wait, targeted cancel vs cancelAll, sessionEnd, and shutdown drain" {
    const io = std.testing.io;

    const FakeState = struct {
        last_cancel_id: std.atomic.Value(u64) = .init(999),
        cancel_calls: std.atomic.Value(u32) = .init(0),
        cancel_all_seen: std.Io.Event = .unset,
        session_end_calls: std.atomic.Value(u32) = .init(0),
        last_ended_len: std.atomic.Value(usize) = .init(0),

        fn versionFn() callconv(.c) [*:0]const u8 {
            return "fake-concurrent";
        }
        fn createFn(_: [*]const u8, _: usize) callconv(.c) ?HzEngineHandle {
            return null;
        }
        fn destroyFn(_: HzEngineHandle) callconv(.c) void {}
        fn generateFn(_: HzEngineHandle, _: *const GenerateParams, _: *GenerateResult) callconv(.c) c_int {
            return 0;
        }
        fn cancelFn(h: HzEngineHandle, req_id: u64) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.last_cancel_id.store(req_id, .seq_cst);
            _ = self.cancel_calls.fetchAdd(1, .seq_cst);
            if (req_id == 0) self.cancel_all_seen.set(std.testing.io);
        }
        fn sessionEndFn(h: HzEngineHandle, _: [*]const u8, len: usize) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(h));
            self.last_ended_len.store(len, .seq_cst);
            _ = self.session_end_calls.fetchAdd(1, .seq_cst);
        }
    };

    var st = FakeState{};
    var eng = SharedEngine{
        .plugin = .{
            .lib = undefined,
            .abi_version_fn = testAbiVersion,
            .version_fn = FakeState.versionFn,
            .create_fn = FakeState.createFn,
            .destroy_fn = FakeState.destroyFn,
            .generate_fn = FakeState.generateFn,
            .cancel_fn = FakeState.cancelFn,
            .session_end_fn = FakeState.sessionEndFn,
        },
        .handle = @ptrCast(&st),
        .max_concurrent = 4,
    };

    // Acquire all 4 slots concurrently -> monotonic non-zero IDs 1..4.
    const id1 = eng.acquireGenerate(io, null).?;
    const id2 = eng.acquireGenerate(io, null).?;
    const id3 = eng.acquireGenerate(io, null).?;
    const id4 = eng.acquireGenerate(io, null).?;
    try std.testing.expectEqual(@as(u64, 1), id1);
    try std.testing.expectEqual(@as(u64, 2), id2);
    try std.testing.expectEqual(@as(u64, 3), id3);
    try std.testing.expectEqual(@as(u64, 4), id4);
    try std.testing.expectEqual(@as(u32, 4), eng.in_flight);

    // 5th caller blocks until cancelled via wakeWaiters().
    const WaitCtx = struct {
        eng: *SharedEngine,
        started: std.Io.Event = .unset,
        cancelled: std.atomic.Value(bool) = .init(false),
        result: ?u64 = null,

        fn run(ctx: *@This()) void {
            ctx.started.set(std.testing.io);
            ctx.result = ctx.eng.acquireGenerate(std.testing.io, &ctx.cancelled);
        }
    };
    var wctx = WaitCtx{ .eng = &eng };
    {
        const waiter_th = try std.Thread.spawn(.{}, WaitCtx.run, .{&wctx});
        defer waiter_th.join();
        defer {
            wctx.cancelled.store(true, .seq_cst);
            eng.wakeWaiters(io);
        }
        wctx.started.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch return error.TestTimeout;
    }
    try std.testing.expect(wctx.result == null);
    try std.testing.expectEqual(@as(u32, 4), eng.in_flight);

    // Targeted cancelRequest(0) is a no-op; cancelRequest(id3) passes exact ID; cancelAll passes 0.
    eng.cancelRequest(0);
    try std.testing.expectEqual(@as(u32, 0), st.cancel_calls.load(.seq_cst));
    eng.cancelRequest(id3);
    try std.testing.expectEqual(@as(u32, 1), st.cancel_calls.load(.seq_cst));
    try std.testing.expectEqual(id3, st.last_cancel_id.load(.seq_cst));
    try std.testing.expect(!st.cancel_all_seen.isSet());

    eng.sessionEnd("");
    try std.testing.expectEqual(@as(u32, 0), st.session_end_calls.load(.seq_cst));
    eng.sessionEnd("sess_alpha");
    try std.testing.expectEqual(@as(u32, 1), st.session_end_calls.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, "sess_alpha".len), st.last_ended_len.load(.seq_cst));

    eng.releaseGenerate(io);
    eng.releaseGenerate(io);
    try std.testing.expect(eng.acquireGenerate(io, &wctx.cancelled) == null);
    eng.next_request_id = std.math.maxInt(u64);
    try std.testing.expectEqual(std.math.maxInt(u64), eng.acquireGenerate(io, null).?);
    try std.testing.expectEqual(@as(u64, 1), eng.acquireGenerate(io, null).?);
    eng.releaseGenerate(io);
    eng.releaseGenerate(io);
    try std.testing.expectEqual(@as(u32, 2), eng.in_flight);

    const DrainHelper = struct {
        eng: *SharedEngine,
        st: *FakeState,
        io: std.Io,
        timed_out: bool = false,

        fn run(ctx: *@This()) void {
            ctx.st.cancel_all_seen.waitTimeout(ctx.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch {
                ctx.timed_out = true;
            };
            ctx.eng.releaseGenerate(ctx.io);
            ctx.eng.releaseGenerate(ctx.io);
        }
    };
    var dctx = DrainHelper{ .eng = &eng, .st = &st, .io = io };
    const drain_th = try std.Thread.spawn(.{}, DrainHelper.run, .{&dctx});
    eng.drainForShutdown(io);
    drain_th.join();
    if (dctx.timed_out) return error.TestTimeout;

    try std.testing.expect(eng.closing);
    try std.testing.expectEqual(@as(u32, 0), eng.in_flight);
    try std.testing.expect(st.cancel_all_seen.isSet());
    try std.testing.expectEqual(@as(u64, 0), st.last_cancel_id.load(.seq_cst));
    try std.testing.expect(eng.acquireGenerate(io, null) == null);
}
