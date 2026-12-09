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

pub const GenerateParams = extern struct {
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

pub const FnVersion = *const fn () callconv(.c) [*:0]const u8;
pub const FnCreate = *const fn (config_json_ptr: [*]const u8, config_json_len: usize) callconv(.c) ?HzEngineHandle;
pub const FnDestroy = *const fn (handle: HzEngineHandle) callconv(.c) void;
pub const FnGenerate = *const fn (handle: HzEngineHandle, params: *const GenerateParams, out: *GenerateResult) callconv(.c) c_int;
pub const FnFreeResult = *const fn (handle: HzEngineHandle, out: *GenerateResult) callconv(.c) void;
pub const FnCancel = *const fn (handle: HzEngineHandle) callconv(.c) void;

pub const EnginePlugin = struct {
    lib: std.DynLib,
    version_fn: FnVersion,
    create_fn: FnCreate,
    destroy_fn: FnDestroy,
    generate_fn: FnGenerate,
    free_result_fn: ?FnFreeResult,
    cancel_fn: ?FnCancel,

    pub const LoadError = error{
        UnsupportedPlatform,
        StaticBuildCannotDlopen,
        LibraryLoadFailed,
        MissingSymbol,
    };

    pub fn load(path: []const u8) LoadError!EnginePlugin {
        if (comptime builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64) {
            return error.UnsupportedPlatform;
        }
        if (comptime builtin.os.tag == .linux and (!builtin.link_libc or (builtin.abi == .musl and builtin.link_mode == .static))) {
            return error.StaticBuildCannotDlopen;
        } else {
            var lib = std.DynLib.open(path) catch return error.LibraryLoadFailed;
            errdefer lib.close();

            const version_fn = lib.lookup(FnVersion, "hz_engine_version") orelse return error.MissingSymbol;
            const create_fn = lib.lookup(FnCreate, "hz_engine_create") orelse return error.MissingSymbol;
            const destroy_fn = lib.lookup(FnDestroy, "hz_engine_destroy") orelse return error.MissingSymbol;
            const generate_fn = lib.lookup(FnGenerate, "hz_engine_generate") orelse return error.MissingSymbol;

            return .{
                .lib = lib,
                .version_fn = version_fn,
                .create_fn = create_fn,
                .destroy_fn = destroy_fn,
                .generate_fn = generate_fn,
                .free_result_fn = lib.lookup(FnFreeResult, "hz_engine_free_result"),
                .cancel_fn = lib.lookup(FnCancel, "hz_engine_cancel"),
            };
        }
    }

    pub fn close(self: *EnginePlugin) void {
        self.lib.close();
    }

    pub fn version(self: *const EnginePlugin) []const u8 {
        return std.mem.span(self.version_fn());
    }
};

/// Long-lived loaded engine plugin instance shareable across sessions (e.g. inside `hz serve`).
/// Serializes `generate_fn` calls with a cancelable wait (`acquireGenerate` / `releaseGenerate`)
/// while `cancel()` remains strictly lock-free so `RunControl.cancel()` never deadlocks waiting
/// on an in-flight generation.
pub const SharedEngine = struct {
    plugin: EnginePlugin,
    handle: HzEngineHandle,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    busy: bool = false,

    pub fn init(path: []const u8, config_json: []const u8) !SharedEngine {
        var plugin = try EnginePlugin.load(path);
        errdefer plugin.close();
        const handle = plugin.create_fn(config_json.ptr, config_json.len) orelse return error.EngineCreateFailed;
        return .{
            .plugin = plugin,
            .handle = handle,
        };
    }

    pub fn deinit(self: *SharedEngine) void {
        self.plugin.destroy_fn(self.handle);
        self.plugin.close();
    }

    /// Acquires exclusive `generate_fn` access while allowing a waiting caller to abort
    /// promptly if `is_cancelled_fn(cancel_ctx)` becomes true.
    pub fn acquireGenerate(
        self: *SharedEngine,
        io: std.Io,
        cancel_ctx: ?*anyopaque,
        is_cancelled_fn: ?*const fn (?*anyopaque) bool,
    ) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.busy) {
            if (is_cancelled_fn) |cb| {
                if (cb(cancel_ctx)) return false;
            }
            self.cond.waitTimeout(io, &self.mutex, .{
                .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake },
            }) catch {};
        }
        if (is_cancelled_fn) |cb| {
            if (cb(cancel_ctx)) return false;
        }
        self.busy = true;
        return true;
    }

    pub fn releaseGenerate(self: *SharedEngine, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.busy = false;
        self.mutex.unlock(io);
        self.cond.signal(io);
    }

    pub fn wakeWaiters(self: *SharedEngine, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        self.mutex.unlock(io);
        self.cond.broadcast(io);
    }

    pub fn cancel(self: *SharedEngine) void {
        if (self.plugin.cancel_fn) |cf| {
            cf(self.handle);
        }
    }

    pub fn version(self: *const SharedEngine) []const u8 {
        return self.plugin.version();
    }
};

test "engine_plugin cleanly reports missing library path or static build guard" {
    const expected_err: EnginePlugin.LoadError = if (comptime builtin.os.tag == .linux and (!builtin.link_libc or (builtin.abi == .musl and builtin.link_mode == .static)))
        error.StaticBuildCannotDlopen
    else
        error.LibraryLoadFailed;
    try std.testing.expectError(expected_err, EnginePlugin.load("/nonexistent/libqwengine_hz.so"));
    try std.testing.expectError(expected_err, SharedEngine.init("/nonexistent/libqwengine_hz.so", "{}"));
}
