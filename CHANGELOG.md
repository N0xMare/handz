# Changelog

All notable changes to `handz` (`hz`) are documented in this file.

## [0.0.3] - 2026-12-09

Grok Premium/Ultra OAuth support, granular compile-time OAuth stripping, unified remote-compatible ChatGPT OAuth, stricter typo-proof CLI ergonomics, and compact MCP status polling (**1.26 MiB** stripped macOS ARM64 / **1.60 MiB** static Linux x86_64).

### Breaking / Behavioral Changes
- **Typo-proof CLI (`-p` / `--prompt` required):** Bare positional text is no longer treated as a task prompt (preventing typos like `hz help` or `hz stats` from launching unintended LLM + `bash` runs). Use `hz -p "TASK"` / `--prompt "TASK"` (or `-p -` for stdin); `hz help [subcommand]` prints usage and unknown commands fail closed with exit code `2`.
- **Explicit `hz login <service>` & `hz logout <service|--all>`:** Bare `hz login` and bare `hz logout` now print help instead of implicitly targeting ChatGPT. Flag-only `hz login` without a service or `--key-env` fails closed with exit code `2`.
- **Unified remote-compatible ChatGPT OAuth (`hz login chatgpt`):** Replaced the local loopback HTTP server (`CallbackServer`), OS browser spawner (`openBrowser`), `--port`, and `--no-browser` with a single remote-compatible paste-URL flow over stdin that works identically locally and over SSH/Tailscale/Docker.
- **Removed redundant surfaces & flags:** Deleted `hz rpc` (`src/host/rpc.zig`, −942 LOC) and `hz run` (use `hz --session DIR`), dropped `--print`, `--no-ws` (use `--ws off`), `--fork-session` (use `--fork`), `--max-output-tokens` (use `--max-tokens`), and CLI `--steerable`, and replaced `-Dno-oauth` with granular `-Doauth=all|chatgpt|grok|none`.
- **Compact `hz_status` in `hz mcp-serve`:** Returns compact `last_event` (or `null`) alongside live `usage` by default and omits `recent_events` unless `include_events: true` is passed, cutting agent polling token burn.

### New Capabilities
- **xAI Grok Premium/Ultra OAuth & `grok-4.7-build-fast` preset:** Added native RFC 8628 device-code OAuth (`hz login grok`, `hz logout grok`, `--auth grok`, reactive `401` refresh, rotated-token recovery, isolated in `~/.handz/auth.json` without touching `~/.grok/auth.json`) and the `grok`/`xai` preset on `openai-responses` defaulting to `grok-4.7-build-fast` (`256k` context, 2× tiered pricing above `200k`, `high` reasoning effort, proxy routing to `cli-chat-proxy.grok.com/v1/responses`, `HANDZ_GROK_CLIENT_VERSION`, and `response.reasoning_text.delta`/`.done` streaming).
- **Granular compile-time OAuth (`-Doauth=all|chatgpt|grok|none`):** Compile out unused OAuth flows independently (auto-disabled whenever `responses` or `net` is off), producing sub-1 MiB stripped single-provider CLIs on macOS ARM64 (`975 KiB` Anthropic, `992 KiB` Grok).
- **Zero-config ergonomics & cleaner `hz status`:** Single-credential auto-detect selects the sole configured compiled-in service when unconfigured; first `hz login` auto-saves default settings; `hz status` now prints grouped `Default:`, `OAuth:`, `API Keys:`, `Paths:`, and `Build:` sections and supports `--help`.
- **Non-TTY quiet CLI stderr:** Auto-suppresses live scrollback progress chatter on stderr when stderr is not a TTY (keeping stdout cleanly the final answer, fatal errors on stderr, and `--json` unchanged).

### Security & Reliability Fixes
- **Fail-closed explicit OAuth origin confinement (`InvalidOAuthEndpoint`):** Both `--auth auto` and explicit `--auth chatgpt` / `--auth grok` reject cross-provider, untrusted remote, non-443, userinfo, query/fragment, and non-loopback plaintext endpoints (loopback allowed only for local mocks). Hardened `expires_in` bounds against float-to-int overflow, issuer URL scheme validation, RFC 8628 poll clamping + 5xx retries, and mutex-joined async refresh worker threads.
- **Streaming stdout/stderr writers (`.initStreaming`):** Fixed `Io.File.Writer` positional offset-0 overwrites when stdout/stderr is redirected to a regular file across all CLI/daemon/tool writers.
- **ACP & CI stability:** Synced `hz acp` `--help` and strict validation for `--provider`, `--auth`, `--effort`, and `--shell-mode`; fixed `TranscriptStatCache` racy-clean test determinism under slow CI `fsync` and `seams_e2e.py` shell-builtin measurement.

## [0.0.2] - 2026-12-09

Hardening, durability, performance, and simplicity release of `handz` (`hz`), battle-tested across multi-provider live dogfooding (`136/136` byte-identical KV-prefix traces, up to 94 continuous turns with live 2-stage auto-compaction) and 10,000-seed VOPR fault injection on macOS and Linux.

### Breaking / Behavioral Changes
- **Provider-bound sessions:** Removed cross-provider `--resume` and `src/core/providers/convert.zig` (`-857` LOC). Resuming or patching an existing session with a different provider now fails closed (`ProviderSwitchNotSupported`) across CLI, `hz serve`, `hz rpc`, `hz acp`, and `hz mcp-serve`. Same-provider `--model` switching remains supported and now resets overflow compaction flags and strips incompatible reasoning items automatically.
- **Per-item `EnginePlugin` C ABI:** Replaced flat `messages_json_ptr`/`messages_json_len` with structured `WireItem{json_ptr, json_len, sha256[32]}` plus `items_ptr`, `item_count`, `stable_prefix_count`, `prompt_sha256[32]`, and `session_id_ptr`/`len`, skipping unused HTTP body serialization on plugin turns.
- **Unified system prompt:** Removed `INTERACTIVE_NOTE` and unified `PROMPT_SUFFIX` so system prompts stay 100% byte-identical across headless and multi-turn resumes (preventing Anthropic 400 errors and KV-cache invalidation on resume).

### New Capabilities & Performance
- **Generic custom-tool seam (sans-IO core + C/WASM ABI):** Opt-in `ToolSpec` definitions and `feedToolOutput` / `hz_feed_tool_output` in `core` and C/WASM ABI while keeping the native `hz` binary on the single `bash` tool.
- **Warm daemon sessions (`WarmSession` + `WarmPool`):** Full stat-gated in-memory `harness.Session` reuse (`16 MiB` cap, validated on `config.json`, `prompt.md`, `transcript.json`, and `.state/meta.json` stat signatures plus incremental journal offset and structural-override isolation), paired with an exclusive-lease `WarmPool` in `hz mcp-serve`.
- **Hot-path speed & binary size cuts:** O(delta) SHA-256 midstate hashing, compact `[32]u8` digests in `WireCache` and `calltrace`, zero-DOM `json_util.writeAny` / `writeEventJson` emitters across all host surfaces, static-kind seq-on-insert SSE ring + batch drain, shared fast-scanner object-key step, zero-copy capped file reads & UTF-8 sanitization, and removal of dead `std.compress.zstd` (`0` `zstd` symbols, **1.26 MiB** stripped macOS ARM64 / **1.54 MiB** static Linux x86_64 `hz`, **761 KiB** `-Dno-net`).
- **Live MCP telemetry & runtime overrides:** Exposed full runtime override fields on `hz_run` / `hz_start` and added live mid-turn `UsageSink` token/cost reporting in `hz_status`.

### Correctness, Durability & Security Hardening
- **Crash-proof `--persist durable`:** Turn-boundary `fsync(2)` + final `F_FULLFSYNC` (macOS, with `ENOTSUP` fallback to `fsync`) and `fdatasync(2)` on logs; `save_meta` refreshed on every transcript write (`transcript_sha` offline-edit detection); torn-tail `\n` guard and pending journal/trace line retention across append failures; crash-safe deferred deletion of `attachments.drain.*.jsonl` after transcript persist.
- **Transport, exec & daemon safety:** Reclassified `error.TlsAlert` and TLS record errors as stale keep-alive connection resets for transparent retry; RFC 3986 redirect resolution via `std.Uri.resolveInPlace`; fast-fail deterministic policy rejections; `</dev/null` stdin isolation in `PersistentShell`; cancel/deadline enforcement in NOFORK builtins; end-to-end absolute send+wait deadlines & partial-frame poisoning in `hz mcp` mux; `BoundUnixListener` exclusive `0600` `.lock` + `(dev, ino)`-verified unlink; loopback `Host`/`Origin` `403 forbidden_origin` CSRF guard on unauthenticated `hz serve` and `hz mcp-serve --http`.
- **Session & lifecycle fixes:** Disarmed `CachedSessionState` `errdefer` double-free on cold restore errors; `forkSession` source locking, `log/outputs/` copy/rewrite, fresh `session_id`, and `transcript_sha` update; `removeSession` active-lock check & error propagation; `auth.waitForAsyncRefresh()` on exit; SQLite FTS5 memory hook v2 schema keyed by `(dev, ino, prefix_sha256)`.

### Verify Checksums
```sh
# Linux
sha256sum -c SHA256SUMS.txt
# macOS
shasum -a 256 -c SHA256SUMS.txt
```

## [0.0.1] - 2026-12-08

Initial public release of `handz` (`hz`), a zero-dependency, pure **Zig 0.17.1 (`std`-only)** coding-agent harness loosely based on Microsoft's FreeHand design.

### Core Harness & Architecture
- **3-layer sans-IO design:** Reusable `handz` Zig module, C ABI (`libhandz.dylib` / `libhandz.so` / `libhandz.a` + `include/handz.h` with streaming event/journal drains and opt-in custom `ToolSpec` batching), `wasm32-freestanding` (`handz.wasm`), `wasm32-wasi` (`handz-wasi.wasm`), and single native POSIX binary (`hz`).
- **Minimal KV-cache-aware contract:** Concise prompt, single `bash` tool (`command` + optional `timeout_s`), editable `transcript.json` with SHA-256 tamper detection and rollback, `AGENTS.md`-only instructions, and isolated content-addressed sibling `calltrace`.
- **2-Stage Virtual Memory Pager (`--compaction auto` default):** Stage-1 zero-LLM observation masking evicts large older tool outputs to lossless `log/outputs/tNNN_cK.txt` pointers; Stage-2 falls back to pointer-backed summarization (`log/journal.jsonl` + `log/outputs/`), driven by a unified `ModelSpec` 3-rule context/pricing threshold with `--max-turns`, `--max-cost`, and `% cached` telemetry.
- **Multi-provider zero-SDK wire support:** Native `openai-responses` (HTTP SSE + `wss://` live steering), `anthropic` Messages API (rolling `cache_control` breakpoints), and `openai-chat` (Cerebras, OpenRouter, Gemini, DeepSeek, Kimi, Qwen, GLM, MiniMax, Mistral, plus local TCP/`AF_UNIX` inference servers), with full cross-provider `--resume`.

### Runtime, Surfaces & Hardening
- **High-throughput shell & I/O runtime:** DOM-free `WireCache`, zero-alloc SSE scanner, `--shell-mode fast` default (Tier-1 NOFORK + direct `$PATH` spawn) alongside `login` and warm `persistent` Bash, pure output hygiene (binary guard, bounded ANSI strip, `\r` collapse, 25%/75% line-aligned truncation), and optional zero-HTTP `dlopen` `EnginePlugin` (`-Dno-net=true`).
- **Multimodal & external memory seams:** Immutable `hz attach <path>` image blobs (`0600` `.state/blobs/<sha256>.<ext>` via single-fd `O_NONBLOCK` + magic-byte validation) and external SQLite FTS5 memory hook example (`examples/sqlite-memory-hook/index_memory.py`).
- **Composable host surfaces (`-Dsurfaces=...`):** `hz` CLI, `hz serve` (HTTP+SSE / `0600` `AF_UNIX`), `hz acp` (with shared `--engine-plugin`), `hz mcp-serve` (stdio & HTTP), `hz mcp` (CodeMode + warm multiplexed `AF_UNIX` proxy), and `hz rpc` (NDJSON stdio).
- **Security & release packaging:** Fail-closed non-loopback `--token` / `--allow-unauthenticated` guards, constant-time bearer auth, `MAX_CONCURRENT_CONNS = 64`, poll-based `DeadlineIo` timeouts, POSIX TTY no-echo secret input, `HANDZ_DEPTH` nested recursion guard, and reproducible `ReleaseSmall` tarballs + `SHA256SUMS.txt` across macOS (`arm64`, `x86_64`), Linux (`x86_64`, `aarch64`, static & glibc), `libhandz`, and WASM/WASI.
