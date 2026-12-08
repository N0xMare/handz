# handz (`hz`) — Agent Instructions

## Overview
Zero-dependency, pure **Zig 0.17.1 (`std`-only)** implementation of the FreeHand coding-agent harness core as a reusable library (native Zig, C ABI, `wasm32-freestanding`, `wasm32-wasi`), plus the `hz` native binary hosting a scrollback CLI, HTTP+SSE/`AF_UNIX` agent daemon, ACP server, MCP delegation server, lean MCP client, and stdio NDJSON RPC.

## Architecture (3 Strict Layers)
1. `src/core/` — **100% Sans-IO**. Never import `std.Io`, sockets, filesystems, or child processes here. Must compile cleanly to `wasm32-freestanding` and `wasm32-wasi`.
2. `src/native/` — POSIX + `std` adapters (HTTP/TLS/`AF_UNIX`, RFC 6455 WS, ChatGPT OAuth PKCE & `auth.json`, POSIX `bash` runner with `pgid: 0` + hooks, atomic filesystem store, optional `dlopen` `hz_engine_*` plugin seam, sans-IO runner loop).
3. `src/host/` — Single `hz` binary wrapping thin protocol adapters (`main.zig`, `cli.zig`, `server.zig`, `acp.zig`, `mcp_serve.zig`, `mcp_client.zig`, `rpc.zig`).

## Hard Invariants
- **Zig 0.17.1 `std` ONLY** — zero external packages or C/Python/SQLite/CUDA dependencies.
- **Exact model-facing FreeHand parity:** 7-line `prompt.md`, strictly singular `bash` tool, provider-native editable `transcript.json` preserving unknown vendor fields, objective `[harness]` turn meter, all recovery notes & recovery ladder.
- **Project instructions:** Read `AGENTS.md` only (never `CLAUDE.md`).
- **Isolated state:** `~/.handz` (`$HANDZ_HOME`, `$HANDZ_SESSION`).
- **Self-contained tests:** Integration suites (`tests/`) run against local stdlib mock servers (`tests/mock_providers.py`) with zero external paths or dependencies.

## Build & Verify
```sh
zig build test          # All unit tests (core, abi, native, host)
zig build sim           # Deterministic VOPR-lite fault-injection simulator (tools/sim.zig)
zig build all           # Native hz, libhandz, wasm32-freestanding, wasm32-wasi, x86_64-linux-none
zig build wasm -Doptimize=ReleaseSmall
zig build linux -Doptimize=ReleaseSmall
zig build -Doptimize=ReleaseSmall -Dcli-only=true
```
