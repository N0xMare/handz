# handz (`hz`) — Agent Instructions

## Overview
Zero-dependency, pure **Zig 0.17.1 (`std`-only)** coding-agent harness — based loosely on Microsoft's FreeHand design and evolved natively for KV-cache efficiency, virtual-memory context paging, and ultra-fast inference — packaged as a reusable sans-IO library (native Zig, C ABI, `wasm32-freestanding`, `wasm32-wasi`), plus the `hz` native binary hosting a scrollback CLI, HTTP+SSE/`AF_UNIX` agent daemon, ACP server, MCP delegation server, lean MCP client, and stdio NDJSON RPC.

## Architecture (3 Strict Layers)
1. `src/core/` — **100% Sans-IO**. Never take an `std.Io` runtime handle or use sockets, filesystems, or child processes here (pure in-memory `std.Io.Writer` is allowed). Must compile cleanly to `wasm32-freestanding` and `wasm32-wasi`.
2. `src/native/` — POSIX + `std` adapters (HTTP/TLS/`AF_UNIX`, RFC 6455 WS, ChatGPT OAuth PKCE & `auth.json`, POSIX `bash` runner with `pgid: 0` + hooks, atomic filesystem store, optional `dlopen` `hz_engine_*` plugin seam, sans-IO runner loop).
3. `src/host/` — Single `hz` binary wrapping thin protocol adapters (`main.zig`, `cli.zig`, `server.zig`, `acp.zig`, `mcp_serve.zig`, `mcp_client.zig`, `rpc.zig`).

## Hard Invariants
- **Zig 0.17.1 `std` ONLY** — zero external packages or C/Python/SQLite/CUDA dependencies.
- **Native `handz` model-facing contract:** Concise KV-cache-aware minimal prompt (omitting `transcript.json` editing instructions in `--persist ephemeral` mode), strictly singular `bash` tool (`command` + optional `timeout_s`, zero UI-only `description` field), editable provider-native `transcript.json` preserving unknown vendor fields with SHA-256 edit detection & rollback, budget-aware `[harness]` turn meter with `% cached` telemetry, and full 400 recovery ladder.
- **Virtual-memory context, attachments & portability:** 2-stage virtual-memory pager (Stage-1 zero-LLM observation masking to lossless `log/outputs/` pointers + Stage-2 pointer-backed summarization), pure tool-output hygiene pipeline, immutable content-addressed `hz attach` image blobs (`.state/blobs/<sha256>.<ext>`), and seamless cross-provider `--resume` (converting `transcript.json` & atomically updating `config.json`).
- **Project instructions:** Read `AGENTS.md` only (never `CLAUDE.md`) and strip Turn 0 `<context>` boilerplate from `log/journal.jsonl`.
- **Isolated state:** `~/.handz` (`$HANDZ_HOME`, `$HANDZ_SESSION`).
- **Self-contained tests:** Integration suites (`tests/`) run against local stdlib mock servers (`tests/mock_providers.py`) with zero external paths or dependencies.

## Build & Verify
```sh
zig build check         # Format check, lint, unit tests, and 500-seed VOPR smoke
zig build test          # All unit tests (core, abi, native, host)
zig build sim           # Deterministic VOPR-lite fault-injection simulator (tools/sim.zig)
zig build all           # Native hz, libhandz, wasm32-freestanding, wasm32-wasi
zig build wasm -Doptimize=ReleaseSmall
zig build linux -Doptimize=ReleaseSmall
zig build -Doptimize=ReleaseSmall -Dcli-only=true
```
