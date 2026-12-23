const std = @import("std");
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip_opt = b.option(bool, "strip", "Strip debug symbols (defaults to true for non-Debug native and WASM/WASI builds)");
    const strip = strip_opt orelse (optimize != .debug);
    const cli_only = b.option(bool, "cli-only", "Shorthand for -Dsurfaces=cli (build CLI-only hz without serve/acp/mcp surfaces)") orelse false;
    const surfaces_opt = b.option([]const u8, "surfaces", "Enabled host surfaces: 'all' (default), 'cli', or comma-separated subset of cli,serve,acp,mcp-serve,mcp");
    const providers_opt = b.option([]const u8, "providers", "Enabled model providers: 'all' (default), 'none', or comma-separated subset of responses,anthropic,chat") orelse "all";
    const oauth_opt = b.option([]const u8, "oauth", "Enabled OAuth login providers: 'all' (default), 'none', or comma-separated subset of chatgpt,grok,codex,claude") orelse "all";
    const no_tls = b.option(bool, "no-tls", "Disable TLS/X.509 (https:// and wss://); keep http:// and unix://") orelse false;
    const no_net = b.option(bool, "no-net", "Disable all networking (TCP/HTTP/TLS/WS/DNS/OAuth/network servers); local EnginePlugin + bash + optional stdio acp / mcp-serve") orelse false;
    const link_libc = b.option(bool, "link-libc", "Dynamically link libc (required on Linux for --engine-plugin dlopen)") orelse false;
    const test_filters = b.option([]const []const u8, "test-filter", "Filter unit tests by name substring (repeatable)") orelse &.{};

    const providers = parseProvidersOption(b, providers_opt);
    const oauth = parseOauthOption(b, oauth_opt);
    const enable_net = !no_net;
    const enable_tls = !no_tls and enable_net;
    const enable_chatgpt_oauth = oauth.chatgpt and enable_net and providers.responses;
    const enable_grok_oauth = oauth.grok and enable_net and providers.responses;
    const enable_codex_oauth = oauth.codex and enable_net and providers.responses;
    const enable_claude_oauth = oauth.claude and enable_net and providers.anthropic;
    const enable_oauth = enable_chatgpt_oauth or enable_grok_oauth or enable_codex_oauth or enable_claude_oauth;

    const raw_surfaces: SurfaceFlags = if (surfaces_opt) |so|
        parseSurfacesOption(b, so)
    else if (cli_only or no_net)
        .{}
    else
        .{ .serve = true, .acp = true, .mcp_serve = true, .mcp_client = true };

    // Network-bound surfaces (serve, mcp) require `enable_net`; pure-stdio surfaces
    // (`acp`, `mcp-serve`) work cleanly even under `-Dno-net=true` alongside `--engine-plugin`.
    const surfaces = SurfaceFlags{
        .serve = raw_surfaces.serve and !cli_only and enable_net,
        .acp = raw_surfaces.acp and !cli_only,
        .mcp_serve = raw_surfaces.mcp_serve and !cli_only,
        .mcp_client = raw_surfaces.mcp_client and !cli_only and enable_net,
    };
    const effective_cli_only = !(surfaces.serve or surfaces.acp or surfaces.mcp_serve or surfaces.mcp_client);

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", manifest.version);
    build_options.addOption(bool, "cli_only", effective_cli_only);
    build_options.addOption(bool, "enable_serve", surfaces.serve);
    build_options.addOption(bool, "enable_acp", surfaces.acp);
    build_options.addOption(bool, "enable_mcp_serve", surfaces.mcp_serve);
    build_options.addOption(bool, "enable_mcp_client", surfaces.mcp_client);
    build_options.addOption(bool, "enable_responses", providers.responses);
    build_options.addOption(bool, "enable_anthropic", providers.anthropic);
    build_options.addOption(bool, "enable_chat", providers.chat);
    build_options.addOption(bool, "enable_oauth", enable_oauth);
    build_options.addOption(bool, "enable_chatgpt_oauth", enable_chatgpt_oauth);
    build_options.addOption(bool, "enable_grok_oauth", enable_grok_oauth);
    build_options.addOption(bool, "enable_codex_oauth", enable_codex_oauth);
    build_options.addOption(bool, "enable_claude_oauth", enable_claude_oauth);
    build_options.addOption(bool, "enable_tls", enable_tls);
    build_options.addOption(bool, "enable_net", enable_net);
    const build_options_mod = build_options.createModule();

    // -------------------------------------------------------------------------
    // Layer 1: 100% Sans-IO core Zig library (compiles to native + wasm32)
    // Exported for downstream Zig users with default unwind tables intact.
    // -------------------------------------------------------------------------
    const core_mod = b.addModule("handz", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
        },
    });

    // Private executable modules omit unwind tables in non-Debug builds (`hz` uses
    // `simple_panic`), while C ABI libraries (`libhandz.{dylib,a}`) and the exported
    // `handz` Zig module keep unwind tables & frame pointers intact for FFI/profiling.
    const exe_unwind_tables: ?std.builtin.UnwindTables = if (optimize != .debug) .none else null;

    const exe_core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = exe_unwind_tables,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
        },
    });

    // -------------------------------------------------------------------------
    // Layer 2: Native POSIX + Zig std adapters
    // -------------------------------------------------------------------------
    const native_mod = b.createModule(.{
        .root_source_file = b.path("src/native/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = exe_unwind_tables,
        .link_libc = if (link_libc) true else null,
        .imports = &.{
            .{ .name = "core", .module = exe_core_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });

    // -------------------------------------------------------------------------
    // Layer 3: Single lightweight CLI / daemon / ACP / MCP binary (`hz`)
    // -------------------------------------------------------------------------
    const host_mod = b.createModule(.{
        .root_source_file = b.path("src/host/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = exe_unwind_tables,
        .link_libc = if (link_libc) true else null,
        .imports = &.{
            .{ .name = "core", .module = exe_core_mod },
            .{ .name = "native", .module = native_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "hz",
        .root_module = host_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the hz CLI");
    run_step.dependOn(&run_cmd.step);

    // -------------------------------------------------------------------------
    // C ABI libraries (shared + static)
    // -------------------------------------------------------------------------
    const abi_mod = addAbiModules(b, .{
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .pic = true,
        .build_options_mod = build_options_mod,
    });

    const dylib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "handz",
        .root_module = abi_mod,
    });
    const static_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "handz",
        .root_module = abi_mod,
    });
    const install_dylib = b.addInstallArtifact(dylib, .{});
    const install_static = b.addInstallArtifact(static_lib, .{});
    const install_header = b.addInstallFileWithDir(b.path("include/handz.h"), .header, "handz.h");

    const clib_step = b.step("clib", "Build C ABI shared & static libraries + header");
    clib_step.dependOn(&install_dylib.step);
    clib_step.dependOn(&install_static.step);
    clib_step.dependOn(&install_header.step);

    const lib_step = b.step("lib", "Build C ABI shared & static libraries + header (alias for clib)");
    lib_step.dependOn(clib_step);

    // -------------------------------------------------------------------------
    // WASM32 Freestanding (ReleaseSmall by default if debug not explicitly requested)
    // -------------------------------------------------------------------------
    const wasm_optimize: std.lang.Optimize = if (optimize == .debug) .small else optimize;
    const wasm_strip = strip_opt orelse (wasm_optimize != .debug);
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_abi_mod = addAbiModules(b, .{
        .target = wasm_target,
        .optimize = wasm_optimize,
        .strip = wasm_strip,
        .single_threaded = true,
        .build_options_mod = build_options_mod,
    });
    const wasm_exe = b.addExecutable(.{
        .name = "handz",
        .root_module = wasm_abi_mod,
    });
    wasm_exe.entry = .disabled;
    wasm_exe.rdynamic = true;
    const install_wasm = b.addInstallArtifact(wasm_exe, .{
        .dest_dir = .{ .override = .{ .custom = "wasm" } },
    });
    const wasm_step = b.step("wasm", "Build wasm32-freestanding core module");
    wasm_step.dependOn(&install_wasm.step);

    // -------------------------------------------------------------------------
    // WASM32 WASI
    // -------------------------------------------------------------------------
    const wasi_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });
    const wasi_abi_mod = addAbiModules(b, .{
        .target = wasi_target,
        .optimize = wasm_optimize,
        .strip = wasm_strip,
        .single_threaded = true,
        .build_options_mod = build_options_mod,
    });
    const wasi_exe = b.addExecutable(.{
        .name = "handz-wasi",
        .root_module = wasi_abi_mod,
    });
    wasi_exe.entry = .disabled;
    wasi_exe.rdynamic = true;
    const install_wasi = b.addInstallArtifact(wasi_exe, .{
        .dest_dir = .{ .override = .{ .custom = "wasi" } },
    });
    const wasi_step = b.step("wasi", "Build wasm32-wasi core module");
    wasi_step.dependOn(&install_wasi.step);

    // -------------------------------------------------------------------------
    // Cross-compiled Linux targets:
    //   static  x86_64-linux-none  / aarch64-linux-none
    //   dynamic x86_64-linux-gnu   / aarch64-linux-gnu (glibc 2.28, EnginePlugin dlopen-capable)
    // -------------------------------------------------------------------------
    const linux_none_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .none,
    });
    const linux_none_exe = addHzExecutable(b, linux_none_target, optimize, strip, false, build_options_mod);
    const install_linux_none = b.addInstallArtifact(linux_none_exe, .{
        .dest_dir = .{ .override = .{ .custom = "linux-x86_64" } },
    });
    const linux_step = b.step("linux", "Cross-compile static x86_64-linux-none hz binary (zig-out/linux-x86_64/hz)");
    linux_step.dependOn(&install_linux_none.step);

    const linux_gnu_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 28, .patch = 0 },
    });
    const linux_gnu_exe = addHzExecutable(b, linux_gnu_target, optimize, strip, true, build_options_mod);
    const install_linux_gnu = b.addInstallArtifact(linux_gnu_exe, .{
        .dest_dir = .{ .override = .{ .custom = "linux-x86_64-gnu" } },
    });
    const linux_gnu_step = b.step("linux-gnu", "Cross-compile dynamic x86_64-linux-gnu (glibc 2.28) hz binary (EnginePlugin dlopen; zig-out/linux-x86_64-gnu/hz)");
    linux_gnu_step.dependOn(&install_linux_gnu.step);

    const linux_arm64_none_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .none,
    });
    const linux_arm64_none_exe = addHzExecutable(b, linux_arm64_none_target, optimize, strip, false, build_options_mod);
    const install_linux_arm64_none = b.addInstallArtifact(linux_arm64_none_exe, .{
        .dest_dir = .{ .override = .{ .custom = "linux-aarch64-none" } },
    });
    const linux_arm64_step = b.step("linux-arm64", "Cross-compile static aarch64-linux-none hz binary (zig-out/linux-aarch64-none/hz)");
    linux_arm64_step.dependOn(&install_linux_arm64_none.step);

    const linux_arm64_gnu_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 28, .patch = 0 },
    });
    const linux_arm64_gnu_exe = addHzExecutable(b, linux_arm64_gnu_target, optimize, strip, true, build_options_mod);
    const install_linux_arm64_gnu = b.addInstallArtifact(linux_arm64_gnu_exe, .{
        .dest_dir = .{ .override = .{ .custom = "linux-aarch64-gnu" } },
    });
    const linux_arm64_gnu_step = b.step("linux-arm64-gnu", "Cross-compile dynamic aarch64-linux-gnu (glibc 2.28) hz binary (EnginePlugin dlopen; zig-out/linux-aarch64-gnu/hz)");
    linux_arm64_gnu_step.dependOn(&install_linux_arm64_gnu.step);

    // -------------------------------------------------------------------------
    // Cross-compiled macOS Intel target (`x86_64-macos`)
    // -------------------------------------------------------------------------
    const macos_x86_64_target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .macos,
    });
    const macos_x86_64_exe = addHzExecutable(b, macos_x86_64_target, optimize, strip, false, build_options_mod);
    const install_macos_x86_64 = b.addInstallArtifact(macos_x86_64_exe, .{
        .dest_dir = .{ .override = .{ .custom = "macos-x86_64" } },
    });
    const macos_x86_64_step = b.step("macos-x86_64", "Cross-compile x86_64-macos hz binary (zig-out/macos-x86_64/hz)");
    macos_x86_64_step.dependOn(&install_macos_x86_64.step);

    // -------------------------------------------------------------------------
    // Cross-compiled Linux ARM64 C ABI libraries (`aarch64-linux-gnu`)
    // -------------------------------------------------------------------------
    const linux_arm64_abi_mod = addAbiModules(b, .{
        .target = linux_arm64_gnu_target,
        .optimize = optimize,
        .strip = strip,
        .pic = true,
        .build_options_mod = build_options_mod,
    });
    const linux_arm64_dylib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "handz",
        .root_module = linux_arm64_abi_mod,
    });
    const linux_arm64_static = b.addLibrary(.{
        .linkage = .static,
        .name = "handz",
        .root_module = linux_arm64_abi_mod,
    });
    const install_linux_arm64_dylib = b.addInstallArtifact(linux_arm64_dylib, .{
        .dest_dir = .{ .override = .{ .custom = "lib-linux-aarch64" } },
    });
    const install_linux_arm64_static = b.addInstallArtifact(linux_arm64_static, .{
        .dest_dir = .{ .override = .{ .custom = "lib-linux-aarch64" } },
    });
    const install_linux_arm64_header = b.addInstallFileWithDir(
        b.path("include/handz.h"),
        .{ .custom = "lib-linux-aarch64/include" },
        "handz.h",
    );
    const lib_linux_arm64_step = b.step("lib-linux-arm64", "Cross-compile aarch64-linux-gnu C ABI shared & static libraries + header (zig-out/lib-linux-aarch64/)");
    lib_linux_arm64_step.dependOn(&install_linux_arm64_dylib.step);
    lib_linux_arm64_step.dependOn(&install_linux_arm64_static.step);
    lib_linux_arm64_step.dependOn(&install_linux_arm64_header.step);

    // Build-all convenience step (native targets + WASM/WASI; cross-compile Linux via `zig build linux`)
    const all_step = b.step("all", "Build native hz, C ABI libs, wasm32-freestanding, and wasm32-wasi");
    all_step.dependOn(b.getInstallStep());
    all_step.dependOn(clib_step);
    all_step.dependOn(wasm_step);
    all_step.dependOn(wasi_step);

    // -------------------------------------------------------------------------
    // Format checks (`zig build fmt` / `zig build fmt-check`)
    // -------------------------------------------------------------------------
    const fmt_paths: []const std.Build.LazyPath = &.{
        b.path("src"),
        b.path("tools"),
        b.path("tests"),
        b.path("build.zig"),
        b.path("build.zig.zon"),
    };
    const fmt_step = b.step("fmt", "Format Zig source files in place");
    fmt_step.dependOn(&b.addFmt(.{ .paths = fmt_paths }).step);

    const fmt_check_step = b.step("fmt-check", "Check Zig source formatting");
    fmt_check_step.dependOn(&b.addFmt(.{ .paths = fmt_paths, .check = true }).step);

    // -------------------------------------------------------------------------
    // Unit tests across all 3 layers (supports repeatable -Dtest-filter=...)
    // -------------------------------------------------------------------------
    const core_tests = b.addTest(.{ .root_module = core_mod, .filters = test_filters });
    const abi_tests = b.addTest(.{ .root_module = abi_mod, .filters = test_filters });
    const native_tests = b.addTest(.{ .root_module = native_mod, .filters = test_filters });
    const host_tests = b.addTest(.{ .root_module = host_mod, .filters = test_filters });

    const test_step = b.step("test", "Run unit tests for core, abi, native, and host");
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    test_step.dependOn(&b.addRunArtifact(abi_tests).step);
    test_step.dependOn(&b.addRunArtifact(native_tests).step);
    test_step.dependOn(&b.addRunArtifact(host_tests).step);

    // -------------------------------------------------------------------------
    // Deterministic VOPR-lite Fault-Injection Simulator (`zig build sim` / `sim-smoke`)
    // -------------------------------------------------------------------------
    const sim_mod = b.createModule(.{
        .root_source_file = b.path("tools/sim.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "core", .module = core_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    const sim_exe = b.addExecutable(.{
        .name = "hz-sim",
        .root_module = sim_mod,
    });
    const run_sim = b.addRunArtifact(sim_exe);
    run_sim.addPassthruArgs();
    const sim_step = b.step("sim", "Run deterministic VOPR-lite fault-injection simulator");
    sim_step.dependOn(&run_sim.step);

    // Fast 500-seed smoke target pinned to ReleaseSafe when default Debug is requested (~64x faster)
    const sim_smoke_optimize: std.lang.Optimize = if (optimize == .debug) .safe else optimize;
    const sim_smoke_strip = strip_opt orelse (sim_smoke_optimize != .debug);
    const sim_smoke_core_mod = if (optimize == .debug) b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = sim_smoke_optimize,
        .strip = sim_smoke_strip,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
        },
    }) else core_mod;
    const sim_smoke_mod = b.createModule(.{
        .root_source_file = b.path("tools/sim.zig"),
        .target = target,
        .optimize = sim_smoke_optimize,
        .strip = sim_smoke_strip,
        .imports = &.{
            .{ .name = "core", .module = sim_smoke_core_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    const sim_smoke_exe = b.addExecutable(.{
        .name = "hz-sim",
        .root_module = sim_smoke_mod,
    });
    const run_sim_smoke = b.addRunArtifact(sim_smoke_exe);
    run_sim_smoke.addArgs(&.{ "--seeds", "500" });
    const sim_smoke_step = b.step("sim-smoke", "Run fast 500-seed ReleaseSafe VOPR smoke check");
    sim_smoke_step.dependOn(&run_sim_smoke.step);

    // -------------------------------------------------------------------------
    // Static repository invariant linter (`zig build lint`)
    // -------------------------------------------------------------------------
    const lint_mod = b.createModule(.{
        .root_source_file = b.path("tools/lint.zig"),
        .target = b.graph.host,
        .optimize = .debug,
    });
    const lint_exe = b.addExecutable(.{
        .name = "hz-lint",
        .root_module = lint_mod,
    });
    const run_lint = b.addRunArtifact(lint_exe);
    run_lint.setCwd(b.path("."));
    run_lint.addPassthruArgs();
    const lint_step = b.step("lint", "Run static repo invariant checks (sans-IO, forbidden patterns, version, markdown links)");
    lint_step.dependOn(&run_lint.step);

    // -------------------------------------------------------------------------
    // Single-command contributor verification gate (`zig build check`)
    // -------------------------------------------------------------------------
    const check_step = b.step("check", "Run fmt-check, lint, unit tests, and 500-seed VOPR smoke");
    check_step.dependOn(fmt_check_step);
    check_step.dependOn(lint_step);
    check_step.dependOn(test_step);
    check_step.dependOn(sim_smoke_step);

    // -------------------------------------------------------------------------
    // Test-only Mock C-ABI Engine Plugin (`zig build mock-plugin`)
    // Never compiled into `hz`, `libhandz`, or `handz.wasm`.
    // -------------------------------------------------------------------------
    const mock_plugin_mod = b.createModule(.{
        .root_source_file = b.path("tests/mock_engine_plugin.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const mock_plugin_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "mock_engine_plugin",
        .root_module = mock_plugin_mod,
    });
    const install_mock_plugin = b.addInstallArtifact(mock_plugin_lib, .{
        .dest_dir = .{ .override = .{ .custom = "test-plugins" } },
    });
    const mock_plugin_step = b.step("mock-plugin", "Build test-only mock C-ABI engine plugin into zig-out/test-plugins/");
    mock_plugin_step.dependOn(&install_mock_plugin.step);
}

const SurfaceFlags = struct {
    serve: bool = false,
    acp: bool = false,
    mcp_serve: bool = false,
    mcp_client: bool = false,
};

fn parseSurfacesOption(b: *std.Build, raw: []const u8) SurfaceFlags {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        @panic("Invalid -Dsurfaces value '': expected 'all', 'cli', or comma-separated subset of: cli, serve, acp, mcp-serve, mcp");
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "all")) {
        return .{ .serve = true, .acp = true, .mcp_serve = true, .mcp_client = true };
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "cli") or std.ascii.eqlIgnoreCase(trimmed, "none")) {
        return .{};
    }

    var flags: SurfaceFlags = .{};
    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |part| {
        const tok = std.mem.trim(u8, part, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(tok, "cli")) {
            // CLI core is always included.
        } else if (std.ascii.eqlIgnoreCase(tok, "serve") or std.ascii.eqlIgnoreCase(tok, "daemon")) {
            flags.serve = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "acp")) {
            flags.acp = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "mcp-serve") or std.ascii.eqlIgnoreCase(tok, "mcp_serve")) {
            flags.mcp_serve = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "mcp") or std.ascii.eqlIgnoreCase(tok, "mcp-client") or std.ascii.eqlIgnoreCase(tok, "mcp_client")) {
            flags.mcp_client = true;
        } else {
            @panic(b.fmt("Unknown -Dsurfaces token '{s}'. Expected 'all', 'cli', or comma-separated subset of: cli, serve, acp, mcp-serve, mcp", .{tok}));
        }
    }
    return flags;
}

const ProviderFlags = struct {
    responses: bool = false,
    anthropic: bool = false,
    chat: bool = false,
};

fn parseProvidersOption(b: *std.Build, raw: []const u8) ProviderFlags {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        @panic("Invalid -Dproviders value '': expected 'all', 'none', or comma-separated subset of: responses, anthropic, chat");
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "all")) {
        return .{ .responses = true, .anthropic = true, .chat = true };
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "none")) {
        return .{};
    }

    var flags: ProviderFlags = .{};
    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |part| {
        const tok = std.mem.trim(u8, part, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(tok, "responses") or std.ascii.eqlIgnoreCase(tok, "openai-responses")) {
            flags.responses = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "anthropic")) {
            flags.anthropic = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "chat") or std.ascii.eqlIgnoreCase(tok, "openai-chat")) {
            flags.chat = true;
        } else {
            @panic(b.fmt("Unknown -Dproviders token '{s}'. Expected 'all', 'none', or comma-separated subset of: responses, anthropic, chat", .{tok}));
        }
    }
    return flags;
}

const OauthFlags = struct {
    chatgpt: bool = false,
    grok: bool = false,
    codex: bool = false,
    claude: bool = false,
};

fn parseOauthOption(b: *std.Build, raw: []const u8) OauthFlags {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        @panic("Invalid -Doauth value '': expected 'all', 'none', or comma-separated subset of: chatgpt, grok, codex, claude");
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "all")) {
        return .{ .chatgpt = true, .grok = true, .codex = true, .claude = true };
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "none")) {
        return .{};
    }

    var flags: OauthFlags = .{};
    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |part| {
        const tok = std.mem.trim(u8, part, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(tok, "chatgpt")) {
            flags.chatgpt = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "grok")) {
            flags.grok = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "codex")) {
            flags.codex = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "claude")) {
            flags.claude = true;
        } else {
            @panic(b.fmt("Unknown -Doauth token '{s}'. Expected 'all', 'none', or comma-separated subset of: chatgpt, grok, codex, claude", .{tok}));
        }
    }
    return flags;
}

const AbiModuleOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    strip: bool,
    pic: ?bool = null,
    single_threaded: ?bool = null,
    build_options_mod: *std.Build.Module,
};

fn addAbiModules(b: *std.Build, opts: AbiModuleOptions) *std.Build.Module {
    const abi_core_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = opts.target,
        .optimize = opts.optimize,
        .strip = opts.strip,
        .pic = opts.pic,
        .single_threaded = opts.single_threaded,
        .imports = &.{
            .{ .name = "build_options", .module = opts.build_options_mod },
        },
    });
    return b.createModule(.{
        .root_source_file = b.path("src/core/abi.zig"),
        .target = opts.target,
        .optimize = opts.optimize,
        .strip = opts.strip,
        .pic = opts.pic,
        .single_threaded = opts.single_threaded,
        .imports = &.{
            .{ .name = "core", .module = abi_core_mod },
            .{ .name = "build_options", .module = opts.build_options_mod },
        },
    });
}

fn addHzExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    strip: bool,
    link_libc: bool,
    build_options_mod: *std.Build.Module,
) *std.Build.Step.Compile {
    const unwind_tables: ?std.builtin.UnwindTables = if (optimize != .debug) .none else null;
    const c_mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    const n_mod = b.createModule(.{
        .root_source_file = b.path("src/native/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = if (link_libc) true else null,
        .imports = &.{
            .{ .name = "core", .module = c_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    const h_mod = b.createModule(.{
        .root_source_file = b.path("src/host/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .link_libc = if (link_libc) true else null,
        .imports = &.{
            .{ .name = "core", .module = c_mod },
            .{ .name = "native", .module = n_mod },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    return b.addExecutable(.{
        .name = "hz",
        .root_module = h_mod,
    });
}
