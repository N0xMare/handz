# Changelog

All notable changes to `handz` (`hz`) are documented in this file.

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
