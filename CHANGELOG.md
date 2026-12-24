# Changelog

All notable changes to `handz` (`hz`) are documented in this file.

## [0.0.5] - 2026-12-23

1:1 company/product provider & auth lanes, Codex device-code OAuth, Claude subscription paste-PKCE OAuth (`-Doauth=claude`), Claude Opus/Sonnet 5.6 defaults, modular `src/native/auth/`, native Nix / NixOS flake (`flake.nix`), and NixOS shell discovery (**1.32 MiB** stripped macOS ARM64 / **1.66 MiB** static Linux x86_64 / **1.23 MiB** `-Doauth=none`).

### Breaking / Behavioral Changes
- **1:1 Provider & Auth Lane Standardization:** Standardized `hz login <lane>`, `hz logout <lane>`, and `--provider <lane>` to map 1-for-1: company names (`openai`, `xai`, `anthropic`, `openrouter`, `gemini`, `cerebras`) default to API-key auth, while product names (`chatgpt`, `codex`, `grok`, `claude`) default to their OAuth subscription lanes. Removed the `--api-key` login flag and the old `claude` alias of the Anthropic API-key lane; OAuth tokens under `--auth auto` remain strictly origin-pinned to official `https://` endpoints.

### New Capabilities
- **Codex device-code OAuth (`hz login codex`):** Device-code login printing the verification URL and one-time code, polling until approval, and storing tokens strictly in the isolated `codex` object of `~/.handz/auth.json` (never touching `~/.codex/auth.json` and not interchangeable with Sign in with ChatGPT). Inference posts to `https://chatgpt.com/backend-api/codex/responses` with Bearer + `chatgpt-account-id`, `hz logout codex` validates the issuer and revokes refresh tokens remotely, and `-Doauth=codex` compiles the lane independently.
- **Claude subscription OAuth (`hz login claude`):** Paste-PKCE login requiring `code#state` or callback URL with strict host and constant-time CSRF `state` verification, storing tokens strictly in the isolated `claude` object of `~/.handz/auth.json` (never reading `~/.claude` or Claude Code Keychain). `--provider claude` posts Anthropic Messages with Bearer auth and the Claude Code dialect in front of the same handz prompt; `--provider anthropic` stays on `ANTHROPIC_API_KEY`. `-Doauth=claude` compiles the lane independently (stripping the dialect cleanly out of `-Doauth=none` and WASM `-Doauth=none` builds) and is gated on `anthropic` + `net`.
- **Claude Opus 5.6 and Sonnet 5.6 defaults:** Registered `claude-opus-5-6` and `claude-sonnet-5-6` with 1M context, official API pricing, adaptive thinking, mid-conversation `system` messages, and automatic dotted-slug normalization (`claude-opus-5.6`, `claude-sonnet-5.6`, preserving `@account.suffix` dots). Updated `anthropic` and `claude` preset defaults to `claude-opus-5-6` (`medium` effort) and `openrouter` to `anthropic/claude-opus-5.6`.
- **Native Nix / NixOS flake (`flake.nix`) & NixOS shell discovery:** Added a single-input (`nixpkgs`) `flake.nix` exporting `packages.default`, `apps.default`, `overlays.default` (`final.callPackage`), `checks` (`build`, `slim-profile`, `fmt-and-lint`), and `devShells.default` with full `.override` support for compile-time flags (`optimize`, `cpu` defaulting to `"baseline"`, `surfaces`, `providers`, `oauth`, `noTls`, `noNet`, `linkLibc`, `strip`, plus automatic Linux `glibc 2.28` target + `autoPatchelfHook` for `linkLibc = true`) and pinned `0.17.1` Zig fallback. Hardened `resolveBashExecutable` to require absolute `$PATH` entries and fall back to `/run/current-system/sw/bin/bash` when `$PATH` is stripped on NixOS.

### Architecture & Hardening
- **Modular `src/native/auth/` & sans-IO `page_allocator` lint:** Split OAuth lanes and credential storage cleanly into modular `src/native/auth/` files (`chatgpt`, `grok`, `codex`, `claude`) and extended `tools/lint.zig` to reject `std.heap.page_allocator` in sans-IO `src/core/`.

### Reliability, Security & Hygiene Fixes
- **Claude costume crash and JSON escaping:** Sized `ccVersionSuffix` for 3-byte BMP samples so non-ASCII first-user prompts no longer overflow the stack, escaped `metadata.user_id` fields through the JSON writer, and attested `cch` in place with a streaming XxHash64 digest.
- **Claude dialect override order & comptime stripping:** Applied Claude subscription headers and `system`/`metadata` before `--header` and `request_extra` (matching Responses), gated `claude_costume` cleanly on `build_options.enable_claude_oauth`, and stopped `wireClaudeModel` dot normalization at `@` for gateway `@account` deployments.
- **Claude OAuth, runner & CLI hardening:** Enforced strict URI host + `#fragment` + mandatory CSRF `state` verification in `parseClaudeAuthorizationInput`, float-to-int overflow bounds and non-empty `refresh_token` validation in `applyClaudeTokenResponse`, single-read atomic `(token, account_uuid, device_id)` resolution, lock-safe `device_id` persistence, race-free `logoutClaude`, `claudePlanSigns` API-key precedence, HTTP 401 `"claude"` sign-in guidance, accurate `NeedLogin` / `InvalidOAuthEndpoint` / `handleAuthRefresh` (propagating OOM, fail-fast on invalid endpoints, `creds.deinit` swap), `--auth <oauth>` preset resolution over saved global defaults, same-endpoint model preservation in `patchSessionConfigFile`, accurate slim-build `-Dproviders` vs `-Doauth` login diagnostics, `hz logout --all` concurrent Codex reporting, and full Claude OAuth unit + `FailingAllocator` OOM + E2E verification.

## [0.0.4] - 2026-12-13

Concurrent continuous-batching `EnginePlugin` ABI v2, zero-network local-GPU `hz mcp-serve --engine-plugin`, honest nullable cost metering (`CostState`), `gpt-6.3-astra` support, verified single-command `install.sh`, and portable `glibc 2.28` Linux releases (**1.28 MiB** stripped macOS ARM64 / **1.61 MiB** static Linux x86_64 / **766 KiB** stripped `-Dno-net` CLI+MCP+ACP).

### Breaking / Behavioral Changes
- **`EnginePlugin` C ABI v2 (`hz_engine_abi_version` required):** Prepended `request_id: u64` to `GenerateParams`, unified cancellation to `hz_engine_cancel(handle, request_id: u64)` (`0` = cancel all; non-zero = targeted request cancel), and required `hz_engine_abi_version() -> u32 == 2` verified before `create_fn` so incompatible plugins fail closed with `IncompatibleAbiVersion`.
- **Honest nullable cost metering (`CostState`):** Replaced synthetic `$0.00` reporting with an explicit `CostState` tagged union (`.uninitialized | .known(f64) | .unknown`). OAuth subscriptions (`chatgpt`, `grok`), local inference (`127.0.0.1`, `localhost`, `::1`, `0.0.0.0`, `unix://`, `--engine-plugin`), omitted provider `usage`, and unverified/account-variable tiers (`ultrafast`, `scale`, Anthropic `batch`) serialize `"cost_usd": null` across CLI `--json`, `.state/meta.json`, `hz serve`, and `hz mcp-serve`, and omit `$` from footers and turn meters.
- **Strict `--max-cost` enforcement:** Enforced before every model dispatch (`stepPrepareCall`, including split compaction and overflow continuations). Fails fast on unmetered lanes (without mutating known historical spend), rejects recovered transcripts missing valid `.state/meta.json`, and halts before tool commit if Call 1 yields unknown cost unless explicit `"pricing"` is configured.

### New Capabilities
- **Concurrent continuous batching in `SharedEngine`:** Added optional `hz_engine_max_concurrent(handle) -> u32` (default `1`, fail-closed `ConcurrentRequiresCancel` if `> 1` without `hz_engine_cancel`), replaced the binary lock with an event-driven cancelable counting semaphore (`acquireGenerate`/`releaseGenerate`), and added optional `hz_engine_session_end(handle, session_id_ptr, session_id_len)` for eager KV-slot reclamation.
- **Zero-network local-GPU `hz mcp-serve --engine-plugin` (`-Dno-net=true`):** Enabled stdio `mcp-serve` under `-Dno-net=true` (extracting HTTP transport cleanly to `src/host/mcp_serve/http.zig`), wired `--engine-plugin` / `--engine-config` into both stdio and `--http` MCP server modes, and forwarded `max_turns`, `max_cost`, `max_output_tokens`, `bash_timeout_s`, `compaction`, and `stream` cleanly on resumed sessions via unified `TurnOverrides`.
- **Verified single-command installer (`install.sh`) & `glibc 2.28` pin:** Added pure POSIX `/bin/sh` `install.sh` (auto OS/arch detection, `-static` default + `--gnu` opt-in, rate-limit-free `/releases/latest` redirect resolution, fail-closed `SHA256SUMS.txt` verification, symlink/dir guards, pre-`mv` native `--version` check, atomic install, `shellcheck`-clean) and pinned `linux-gnu`, `linux-arm64-gnu`, and `lib-linux-arm64` to `glibc 2.28`.
- **Server-echoed billing-tier metering & `gpt-6.3-astra`:** Added `gpt-6.3-astra` (`1,050,000` ctx, tiered >272k) to `src/core/meter.zig`; parsed server-echoed `service_tier` (Responses & Chat Completions) and `usage.speed` (Anthropic) for exact `1×` standard, `2×` Anthropic `fast` / OpenAI `priority`, and `0.5×` OpenAI `flex` metering on official cloud API hosts (`api.openai.com`, `api.anthropic.com`, `api.x.ai`, `api.cerebras.ai`, `generativelanguage.googleapis.com`).

### Reliability, Security & Hygiene Fixes
- **Concurrency & lifecycle hardening:** Closed stack/`dlclose` cancel UAF window in `RunControl.cancel()`, removed stale ACP token-callback re-entrant `control.cancel()`, fixed `ManagedSession.requestCancel()` turn-generation race, ordered `hz serve` teardown strictly before `SharedEngine.deinit()`, guarded warm-pool evictions against resumed session reacquisition, single-sourced `JobManager.shared_engine`, and rejected `hz_run` / `hz_start` during MCP shutdown.
- **Accounting & streaming fixes:** Fixed missing-usage `$0.00` bypass, accounted completed `WsChain` `earlier_usages` on interrupt/failure, aligned metering with `request_extra` overrides, merged Chat Completions streaming usage chunks by field presence, retained Responses `response.created` `service_tier`, and unified strict `errors.isLoopbackHost` vs. `errors.isLocalHost`.
- **Turn-0 `<mcp_servers>` hygiene & tests:** Passed `include_mcp_servers` cleanly from host (removing the `native/store.zig` `build_options` layer leak), sorted/validated configured MCP servers deterministically, added deterministic `enter_log` synchronization in `tests/seams_e2e.py`, added `tests/install_sh_test.py` (10 suites) + `release.yml` real `dist/` installer verification, and expanded wire conformance to 18 suites.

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
