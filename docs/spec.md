# `handz` Technical Specification & Architecture

`handz` (`hz`) is a pure Zig **0.17.1 (`std`-only)** implementation of the [FreeHand](https://github.com/microsoft/FreeHand) minimal coding-agent harness ([paper](https://arxiv.org/abs/2612.02442)), engineered with three strict isolation layers and five performance/composability seams for local 1k–5k tok/s GPUs, wafer-scale remote APIs, and embedded/WASM runtimes.

---

## 1. Three Strict Layers

### Layer 1: `src/core/` — 100% Sans-IO Harness Core

Zero OS, network, filesystem, or process imports. Compiles cleanly to `wasm32-freestanding`, `wasm32-wasi`, C shared/static libraries, and native targets.

- **Exact FreeHand model-facing contract (`prompt.zig`, `harness.zig`, `transcript.zig`):**
  - Verbatim 7-line `PROMPT_MD`, strictly singular `bash` tool (`command`, `timeout_s`, `description`), `<context>` block loading `AGENTS.md`-only project instructions (never `CLAUDE.md`).
  - Provider-native editable `transcript.json` preserving unknown vendor fields (Anthropic `thinking` signatures, OpenAI `encrypted_content`, Gemini `thought_signature`, OpenRouter `reasoning_details`).
  - SHA-256 disk-edit detection at turn boundaries (`between_turns`, `before_call`, `mid_turn`), mid-turn tail merge, and `transcript.last_good.json` rollback on rejected edits.
  - Objective `[harness]` turn meter, 400 recovery ladder (unpaired tool-call repair, image strip, reasoning strip, context overflow), 2-tier retry backoff (`Retry-After` + quota codes `rate_limit_exceeded`, `rate_limit_error`, `request_quota_exceeded`, `token_quota_exceeded`), refusal & 3× empty-reply guards, steering FIFO, opt-in rolling compaction (off by default), and isolated content-addressed sibling `calltrace`.
- **Providers (`src/core/providers/`):**
  - `openai-responses` (`responses.zig`): SSE/JSON + WebSocket `response.steer` live mid-turn steering (`wss://` with automatic HTTP SSE fallback on 404/refusal).
  - `anthropic` (`anthropic.zig`): Raw HTTP/SSE Messages API (`POST /v1/messages`, `x-api-key`, `anthropic-version: 2023-06-01`, rolling 4 `cache_control` wire breakpoints, no `anthropic-beta`, zero SDK).
  - `openai-chat` (`chat.zig`):
    - Multi-vendor reasoning & tool quirks for Cerebras, OpenRouter, Google Gemini, DeepSeek, Kimi, Qwen (including hyphenated `qwen-3*` / `qwen-4*`), GLM, MiniMax, and Mistral, plus self-hosted OpenAI-compatible servers (`qwengine`, SGLang, llama-server, vLLM) over `http://127.0.0.1` or `unix:///path/to.sock`.
    - **Cerebras wire parity:** Remaps assistant `reasoning_content` → `reasoning` and drops `reasoning_details` (avoiding `wrong_api_format` 400s), uses `max_completion_tokens`, and maps `reasoning_effort` per model (`qwen*`: `off` → `"none"`, `xhigh`/`max` → `"high"`; `gpt-oss*`: omitted on `off`, `xhigh`/`max` → `"high"`; non-reasoning models omitted).
    - **KV-cache-preserving note folding:** `chat.addNote()` folds `[harness]` notes into the trailing `role: "tool"` message content instead of appending a synthetic `role: "user"` turn — preserving `last_user_idx` KV-cache prefix reuse on Qwen/DeepSeek/Kimi/GLM/local Jinja templates and avoiding Mistral's synthetic assistant bridge.
- **DOM-free per-turn JSON hot path (`transcript.zig`, `json_util.zig`, `providers/`):**
  - Append-only pre-serialized `WireCache` (tagged per wire mode, including `.chat_reasoning_key_reasoning`) + `raw_items` linear `memcpy` assembly for wire payloads, `transcript.json`, and `calltrace` blobs.
  - Zero-allocation `std.json.Scanner` streaming SSE delta fast paths across all 3 providers, falling back seamlessly to full JSON parsing for tool calls, usage, errors, and vendor metadata.
- **Host-aware 4-tier metering (`meter.zig`):**
  1. Explicit `pricing_override` from `config.json`
  2. Server-reported `usage.reported_cost_usd` (e.g. OpenRouter exact billed cost)
  3. `(host_suffix, model)` override table (`HOST_PRICING` / `HOST_CONTEXT_WINDOWS`, disambiguating identical open-weight slugs across silicon/stacks such as Cerebras vs. Groq)
  4. Global `BUILTIN_PRICING` / `BUILTIN_CONTEXT_WINDOWS` slug fallback
- **Flat C & WASM ABI (`abi.zig` + `include/handz.h`):**
  - Full core parity: `hz_session_new/free`, `hz_step`, `hz_feed_http_response`, `hz_feed_sse_chunk/eof`, `hz_feed_tool_result`, `hz_feed_transcript_disk`, `hz_feed_transcript_unchanged`, `hz_apply_turn_overrides`, `hz_inject_note`, `hz_trigger_compaction`, `hz_stop_with`, `hz_feed_ws_event`, `hz_take_ws_frame`, `hz_feed_auth_refreshed`, `hz_feed_auth_error`.

---

### Layer 2: `src/native/` — Native POSIX + Zig `std` Adapters

- **`http.zig`:** Session-scoped persistent HTTP/1.1 keep-alive pool (`SessionTransport`) with `TCP_NODELAY`, pure-Zig TLS 1.2/1.3 (compile-time optional via `-Dno-tls=true`), HTTP/HTTPS proxy with `NO_PROXY` / `127.0.0.0/8` bypass, native `AF_UNIX` (`unix://` / `http+unix://`) HTTP+SSE with chunked decoding, `Retry-After` + `x-ratelimit-reset-*` header extraction, transparent idle keep-alive recovery, and mutex-guarded `SocketGuard` for instant cancellation.
- **`ws.zig`:** RFC 6455 WebSocket client (`TCP_NODELAY`) over TCP, pure-Zig TLS 1.2/1.3, and HTTP/HTTPS `CONNECT` proxy with thread-safe live `response.steer` sending and persistent cross-turn reuse.
- **`auth.zig`:** Native OpenAI ChatGPT/Codex OAuth 2.0 + PKCE (compile-time optional via `-Dno-oauth=true`) with `flock`-guarded refresh token rotation, two-tier async background refresh (`60 s` sync / `600 s` async with `30 s` failure cooldown), `0600` atomic `auth.json`, saved API keys (`openai`, `anthropic`, `openrouter`, `gemini`, `cerebras`), and `planSigns` domain guarding so ChatGPT tokens never auto-send to custom `api_base` URLs.
- **`exec/` (`exec.zig`, `process.zig`, `persistent.zig`, `nofork.zig`, `ansi.zig`, `hooks.zig`) — 3-Tier POSIX Bash Router:**
  - *Tier 1 (NOFORK):* Strict read-only Zig builtins (`pwd`, `cat [-n]`, `head -n`, `tail -n`, `wc -l`, `sed -n 'A,Bp'`, `nl -ba | sed -n`, `cat [-n] | sed -n`, `ls [-1|-a]`) with `O_NONBLOCK` + `fstat` FIFO/`/proc` safety and instant fail-open fallback (`~39 µs`). Automatically disabled for the lifetime of a shell if `commandContainsShellOverride` detects `alias`, `function`, `PATH=`, `source`, `.`, or `eval`.
  - *Tier 2 (Direct Spawn):* Direct `argv` spawn bypass via cached absolute `PATH` lookup for clean single-binary commands in `--shell-mode fast` / `--parallel-tools N`.
  - *Tier 3 (Persistent Shell):* Warm GNU Bash 5.x (`HANDZ_BASH` → `/opt/homebrew/bin/bash` → `/usr/local/bin/bash` → `/usr/bin/bash` → `/bin/bash`, with clean `/bin/sh` / `dash` POSIX fallback) using NUL-terminated `fd 3` `$?`/`$PWD` framing, isolated per-turn output inodes, `kqueue`/`pidfd_open`+`poll` watchdog, `-pgid` kill/respawn, optional single-pass ANSI stripper, and `shell_environment_policy`.
  - *Lifecycle Hooks (`hooks.zig`):* Dual-transport `command` or zero-fork `http://`/`https://`/`unix://` JSON decision hooks (`on_session_start`, `pre_turn`, `pre_bash`, `post_bash`, `post_turn`) supporting `proceed`, `block`, `rewrite`, `replace`, `continue`, and model/effort routing.
- **`store.zig`:** Isolated `~/.handz` (`$HANDZ_HOME`, `$HANDZ_SESSION`), atomic writes, `flock` session/config locks, `FileStatSig` (`ctime_ns` + 10 ms racy-clean guard) for $O(1)$ transcript stat caching, `O_APPEND` session-persistent `AppendHandle` log descriptors, `--persist durable|fast|ephemeral`, `AGENTS.md`-only discovery, skills discovery, sibling `trace/<id>/`.
- **`engine_plugin.zig` (Seam 5):** Optional `std.DynLib` C-ABI seam (`--engine-plugin`, `--engine-config`, daemon-shared `SharedEngine`) for zero-HTTP co-located inference engines.
  - Exported C symbols: `hz_engine_version`, `hz_engine_create`, `hz_engine_destroy`, `hz_engine_generate`, `hz_engine_free_result`, `hz_engine_cancel`.
  - `SharedEngine` serializes `generate()` via a mutex while keeping `cancel()` strictly lock-free so `RunControl.cancel()` never deadlocks against an active CUDA-graph decode.
  - *Fast-streaming cancel contract:* On engines generating ≥1,000 tok/s, the plugin's token sink must abort generation immediately (e.g. throwing an internal cancel sentinel caught around `run()`) when `hz_engine_cancel()` sets its atomic flag or `on_token` returns non-zero — rather than silently returning and waiting for an event queue to drain.
  - Compatible with `-Dno-net=true` zero-network builds (requires dynamic libc on Linux: `zig build linux-gnu` or `-Dlink-libc=true`).
- **`runner.zig`:** Sans-IO driver loop with default `--ws auto`, $O(1)$ stat-cached transcript checks, persistent log handles, bounded `--parallel-tools 1..8` execution in deterministic `call_id` order, structured System-1 hook routing, co-located `EnginePlugin` dispatch, and thread-safe `RunControl` for instant cancellation and live steering.

---

### Layer 3: `src/host/` — Single `hz` Binary Surfaces

- **`http_server.zig`:** Shared hardened HTTP/1.1 framing (RFC 9112 smuggling & chunked guards, `TCP_NODELAY`, `SO_RCVTIMEO`, mutex-guarded `0600` `AF_UNIX` bind) used by `server.zig` and `mcp_serve.zig`.
- **`cli.zig` / `main.zig`:** Interactive scrollback & headless CLI (`-p`, `--json`, `-c`, `--resume`, `--fork`, `--session`, `run`, `login`, `logout`, `status`, `sessions`, `trace`).
- **`server.zig` (`hz serve`):** Multi-session HTTP+SSE and `AF_UNIX` (`0600`) daemon (`GET /health`, `POST/GET /sessions`, `POST /sessions/<id>/turns`, `PATCH /sessions/<id>/config`, `GET /sessions/<id>/events` SSE, `POST /sessions/<id>/steer`, `POST /sessions/<id>/cancel`, `GET /sessions/<id>/transcript`, constant-time SHA-256 `--token` auth, shared `--engine-plugin`).
- **`acp.zig` (`hz acp`):** Agent Client Protocol JSON-RPC 2.0 over stdio (`initialize`, `session/new`, `session/load`, `session/prompt`, `session/cancel`, `session/update`).
- **`mcp_serve.zig` (`hz mcp-serve`):** Agent-to-agent MCP delegation server (stdio or `--http` Streamable HTTP) exposing `hz_run`, `hz_start`, `hz_status`, `hz_steer`, `hz_cancel`.
- **`mcp_client/` (`hz mcp`):** Pure-Zig MCP client (`list`, `add`, `remove`, `tools`, `call`, `socket`, `batch --concurrency N`) over stdio, Streamable HTTP, and concurrent JSON-RPC `id`-multiplexed `0600` `AF_UNIX` warm daemon for zero-fork CodeMode scripts, preserving unexpanded `${VAR}` secret references on disk.
- **`rpc.zig` (`hz rpc`):** Bidirectional NDJSON stdio RPC (`ping`, `create`, `configure`, `submit`, `steer`, `cancel`, `status`, `shutdown`).

---

## 2. Orthogonal Compile-Time Build Profiles

All features are enabled by default; unused providers, host surfaces, and network stacks are eliminated at comptime (`-Dcli-only=true` is kept as shorthand for `-Dsurfaces=cli`):

```sh
zig build -Doptimize=ReleaseSmall                                                                   # Full (1.46 MiB macOS / 1.58 MiB static Linux)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli                                                    # CLI only (1.22 MiB / 1.31 MiB)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli,acp -Dproviders=chat -Dno-tls=true -Dno-oauth=true # Local GPU editor agent (ACP + CLI)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=chat -Dno-tls=true -Dno-oauth=true     # Local GPU HTTP/AF_UNIX (792 KiB / 825 KiB)
zig build -Doptimize=ReleaseSmall -Dproviders=responses -Dno-net=true                               # Zero-network static CLI (683 KiB / 707 KiB)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli,acp,rpc -Dproviders=chat -Dno-net=true -Dlink-libc=true # Zero-network stdio ACP/RPC + dlopen EnginePlugin
zig build wasm -Doptimize=ReleaseSmall -Dproviders=responses                                        # Single-provider WASM (294 KiB / 118 KiB gz)
zig build linux-gnu -Doptimize=ReleaseFast                                                          # Dynamic x86_64-linux-gnu for CUDA/libc plugins
```

---

## 3. Verification Architecture

- **Unit tests (`zig build test`):** 164 tests across `src/core/` (52), `src/core/abi.zig` (5), `src/native/` (66), and `src/host/` (41), verified across 5 build profiles on macOS and Linux.
- **VOPR-lite simulator (`zig build sim -Doptimize=ReleaseSafe -- --seeds 10000`):** 10,000 deterministic seeded scenarios injecting HTTP/SSE/WS faults, truncations, transcript edits, compactions, steers, and cancels under `DebugAllocator` leak detection, verifying bounded termination, pre-repair open-call invariants, and bit-for-bit replay determinism (`~9.7 s`).
- **Self-contained integration suites (`tests/`):**
  - `tests/wire_conformance.py` — 6 suites against mock OpenAI Responses (SSE + WS + 404 fallback), Anthropic, OpenAI Chat (tool-folded notes, vendor metadata), FakeAuth OAuth refresh, `AGENTS.md`-only loading, and blocking hooks.
  - `tests/host_surfaces_e2e.py` — 5 suites covering `hz serve`, `hz acp`, `hz mcp-serve`, `hz mcp`, and `hz rpc`.
  - `tests/seams_e2e.py` — 5 suites validating all 5 performance/composability seams including live `dlopen` `EnginePlugin` streaming and cancellation.
  - `tests/abi_smoke.py` — C11 (`-Wall -Wextra -Wpedantic -Werror`), Node.js `handz.wasm`, and Wasmtime `handz-wasi.wasm` smoke tests.
