This repo is **handz (`hz`)**, a zero-dependency coding-agent harness written in pure Zig 0.17.1 (`std`-only) for speed, efficiency, and simplicity. It ships as a reusable 100% sans-IO core library (Zig module, C ABI, `wasm32-freestanding`, `wasm32-wasi`) and a single native `hz` binary hosting a scrollback CLI, HTTP+SSE/`AF_UNIX` daemon (`serve`), ACP server, MCP delegation server (`mcp-serve`), lean MCP client (`mcp`), and stdio NDJSON RPC (`rpc`). The codebase is split into three strict layers: `src/core/` (pure sans-IO state machine and wire codecs — never takes `std.Io` or touches sockets, filesystems, or child processes; pure in-memory `std.Io.Writer` is allowed), `src/native/` (POSIX + `std` transport, store, execution, auth, `EnginePlugin`, and runner adapters), and `src/host/` (thin CLI/daemon protocol surfaces). Persistent state lives under `~/.handz` (`$HANDZ_HOME`, `$HANDZ_SESSION`). Normative architecture and wire contracts live in `docs/spec.md`.

## Dev
Zig `0.17.1` (`std`-only; zero external packages or C/Python/SQLite/CUDA runtime dependencies). Work on `main` unless told otherwise; run `zig build check` before committing or pushing. Run `zig build --help` to see all build steps and profile flags (`-Dsurfaces`, `-Dproviders`, `-Doauth`, `-Dno-net`, `-Dno-tls`, `-Dlink-libc`).

```text
zig build check                           # Format check, static lint, unit tests, and 500-seed VOPR smoke
zig build                                 # Incremental build of native hz binary
zig build -Doptimize=ReleaseSmall         # Size-optimized release binary
zig build test [-Dtest-filter=NAME]       # All unit tests (core, abi, native, host) or filtered subset
zig build fmt / zig build fmt-check       # Format Zig sources or verify formatting
zig build lint                            # Static invariants (sans-IO boundary, forbidden patterns, version, links)
zig build sim                             # Deterministic VOPR fault-injection simulator (tools/sim.zig)
zig build all                             # Native hz, C ABI libs (libhandz), wasm32-freestanding, wasm32-wasi
python3 tools/bench.py                    # Size budgets, cold-start, and microbenchmarks
python3 tests/host_surfaces_e2e.py        # End-to-end host surface tests against local mock providers
python3 tests/seams_e2e.py                # End-to-end seam tests (WireCache, NOFORK, parallel, CodeMode, EnginePlugin)
python3 tests/abi_smoke.py                # C ABI and WASM/WASI host integration tests
```

## Rules

- Do not preserve backwards compatibility. Remove obsolete paths instead of adding compatibility layers, fallbacks, or migrations.
- Choose the simplest implementation that fully meets the current architecture and requirements. Avoid speculative abstractions, configuration, and indirection.
- Grow systems in layers: smallest working end-to-end slice first, then add capability on a system that already works. Never trade a working system for unfinished complexity.
- Keep the three layers (`core` / `native` / `host`) strictly separated and modular so parallel work has minimal coupling. Make implicit state machines explicit.
- Stay Zig 0.17.1 `std`-only and reuse existing in-tree modules (`core.json_util`, `native.store`, `host.http_server`, etc.). Never add external dependencies or reimplement helpers that already exist in `std` or the tree.
- Make architectural decisions for the long term. Do not accept stopgap tech debt meant to be replaced later.
- Keep core abstractions zero- or minimal-cost (value types, borrowed slices, direct writers, compile-time profile gates; avoid unnecessary heap copies and DOM round-trips on hot paths).
- Use comments sparingly for non-obvious invariants or tradeoffs only; omit comments where the code is self-evident. Keep `docs/` accurate, concise, and free of duplication with `AGENTS.md` or `README.md`.
- Test behavior, failure modes, OOM paths (`FailingAllocator`), crash recovery, and protocol edges comprehensively. Keep all tests deterministic and self-contained against local mocks (`tests/mock_providers.py`) with zero external network or path dependencies.
