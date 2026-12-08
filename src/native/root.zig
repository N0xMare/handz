const std = @import("std");
const build_options = @import("build_options");
pub const core = @import("core");

pub const store = @import("store.zig");
pub const http = @import("http.zig");
pub const ws = @import("ws.zig");
pub const exec = @import("exec.zig");
pub const auth = @import("auth.zig");
pub const engine_plugin = @import("engine_plugin.zig");
pub const runner = @import("runner.zig");

pub fn nativeReady() bool {
    return core.version.len > 0;
}

test {
    _ = nativeReady;
    _ = store;
    if (comptime build_options.enable_net) {
        _ = http;
        _ = ws;
    }
    _ = exec;
    _ = auth;
    _ = engine_plugin;
    _ = runner;
}
