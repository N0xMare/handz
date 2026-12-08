# handz (`hz`)

A lightweight agent harness in Zig designed for performance and simplicity based loosely on Microsoft's FreeHand harness design. [Research paper here](https://arxiv.org/abs/2612.02442).

Implemented in zero-dependency, pure **Zig 0.17.1 (`std`-only)** under the MIT license, and packaged both as a reusable sans-IO library (Zig module, C ABI `libhandz`, `wasm32-freestanding`, `wasm32-wasi`) and a single POSIX native binary (`hz`, macOS & Linux) hosting zero-UI-bloat surfaces.

## Highlights

- **Zero-tax minimal contract:** Concise KV-cache-aware prompt (omitting `transcript.json` editing text in `--persist ephemeral`), single `bash` tool (`command` + optional `timeout_s`, zero UI-only `description` field), editable `transcript.json` with SHA-256 edit detection & rollback, `AGENTS.md`-only instructions, and isolated content-addressed sibling `calltrace`.
- **2-Stage Virtual Memory Pager & budget-aware meter:** Unified `ModelSpec` table with automatic 3-rule compaction trigger (`--compaction auto|mask_only|summarize|off`): Stage-1 zero-LLM observation masking evicts old large outputs to 1-line lossless pointers (`log/outputs/tNNN_cK.txt`), falling back to Stage-2 pointer-backed summarization (`log/journal.jsonl` + `log/outputs/`). Turn meter tracks `--max-turns`, `--max-cost`, and per-turn `% cached` telemetry.
- **Multi-provider, zero SDKs:** Native `openai-responses` (SSE/JSON + `wss://` live steering), raw `anthropic` Messages API (rolling `cache_control` breakpoints), and `openai-chat` (Cerebras, OpenRouter, Gemini, DeepSeek, Kimi, Qwen, GLM, MiniMax, Mistral, plus local `qwengine`/SGLang/llama-server/vLLM over TCP or `AF_UNIX` with KV-cache-preserving tool-folded `[harness]` notes), plus cross-provider `--resume` (`--provider` on resume converts `transcript.json` & updates `config.json`).
- **1k–5k tok/s runtime, shell hygiene & multimodal blobs:** DOM-free `WireCache` + zero-alloc SSE scanner, `--shell-mode fast` default (`bash --norc --noprofile -c` + Tier-1 NOFORK `~39 µs` + direct `$PATH` spawn) alongside `login` and warm `persistent` Bash, pure output hygiene (binary guard, bounded ANSI strip, `\r` collapse, 25%/75% line-aligned truncation), signal-safe `SIGINT`/`SIGTERM` + PGID teardown (`HANDZ_DEPTH` nested `hz -p` guard), immutable `hz attach <path>` image blobs, and optional zero-HTTP `dlopen` `EnginePlugin` (`-Dno-net=true`).
- **Composable host surfaces in one binary (`-Dsurfaces=...`):** `hz` CLI, `hz serve` (HTTP+SSE / `AF_UNIX` daemon), `hz acp` (Zed/Neovim/JetBrains, supporting shared `--engine-plugin`), `hz mcp-serve`, `hz mcp` (CodeMode client + multiplexed `AF_UNIX` daemon), and `hz rpc` (NDJSON stdio). All five non-CLI surfaces combined add `247 KiB` on macOS (`304 KiB` static Linux).
- **Tiny footprint:** `759 KiB`–`1.69 MiB` stripped binaries (`1.55 MiB` macOS ARM64 / `1.49 MiB` static ARM64 Linux / `1.69 MiB` static x86_64 Linux full; `778 KiB` macOS / `809 KiB` glibc Linux zero-network chat), `432 KiB` (`169 KiB` gz) all-provider WASM (`311 KiB` / `124 KiB` gz single-provider), `2.05 ms` cold startup, `3.40 MiB` peak RSS (`VmHWM`).

See **[docs/spec.md](docs/spec.md)** for architecture and protocols, **[docs/user-guide.md](docs/user-guide.md)** for workflows and flags, **[docs/benchmarks.md](docs/benchmarks.md)** for live GPU/cloud traces, and **[SECURITY.md](SECURITY.md)** for the threat model and hardening controls.

## Install

- **Prebuilt binaries (GitHub Releases):** Download release tarballs for `macos-arm64`, `macos-x86_64`, `linux-x86_64-{static,gnu}`, `linux-aarch64-{static,gnu}`, `libhandz` (C ABI shared/static + `handz.h`), or `handz.wasm` / `handz-wasi.wasm`, verify integrity via `SHA256SUMS.txt` (`sha256sum -c SHA256SUMS.txt` or `shasum -a 256 -c SHA256SUMS.txt`), extract `hz`, and place it on your `$PATH`.
- **Build from source (Zig 0.17.1):**
  ```sh
  zig build -Doptimize=ReleaseFast                       # Native hz binary (zig-out/bin/hz)
  zig build test                                         # Unit tests across core, abi, native, and host
  zig build sim -Doptimize=ReleaseSafe -- --seeds 10000  # 10,000-seed VOPR-lite simulator
  zig build all -Doptimize=ReleaseSmall                  # Native hz, libhandz, wasm/wasi, x86_64-linux-none
  ```
- **Zig sans-IO library (`build.zig.zon`):** Fetch a release tarball with `zig fetch --save <release-tarball-url>` and import the exported `handz` module (`b.dependency("handz", .{}).module("handz")`) in your `build.zig`.

## Quick Start

Add `hz` to your `$PATH` (or `export PATH="$PWD/zig-out/bin:$PATH"`), authenticate with environment variables or `hz login`, and run:

```sh
# 1. Authenticate via environment variables (takes precedence over saved keys)
export OPENAI_API_KEY="sk-..."        # openai-responses (default model: gpt-6.2-sol)
export ANTHROPIC_API_KEY="sk-ant-..." # anthropic
export CEREBRAS_API_KEY="csk-..."     # cerebras (default model: qwen-3.8-27b)

# Or save keys to ~/.handz/auth.json (mode 0600; TTY no-echo prompt) or use ChatGPT OAuth PKCE:
hz login                              # ChatGPT/Codex OAuth PKCE (default)
hz login openai                       # Also supports: anthropic, cerebras, openrouter, gemini
hz status

# 2. Headless / scripted coding tasks with turn & cost budgets
hz -p "fix the failing tests" --max-turns 20 --max-cost 1.00
git diff | hz -p - --json
hz --resume <id> --provider anthropic "continue with regression tests"  # Cross-provider resume

# 3. Cerebras wafer-scale inference or local OpenAI-compatible GPU server (no login needed)
hz -p "fix the failing tests" --provider cerebras --effort xhigh
hz -p "refactor parser" \
  --provider openai-chat --model qwen4-35b-a3b \
  --api-base unix:///tmp/qwengine.sock --auth none --shell-mode persistent

# 4. Daemon, editor ACP, and MCP CodeMode surfaces
hz serve --socket ~/.handz/daemon.sock    # 0600 AF_UNIX daemon (or --host/--port + --token)
hz acp                                    # Supports --engine-plugin <path> for in-process inference
hz mcp-serve                              # Stdio or --http HOST:PORT [--token SECRET]
hz mcp socket myserver                    # Warm 0600 AF_UNIX multiplexed MCP bridge
```

## Snapshot Benchmarks

Full methodology, 6-surface live traces, effort sweeps, growing-context curves, and zero-network `EnginePlugin` numbers live in **[docs/benchmarks.md](docs/benchmarks.md)**.

| Metric | Measured Result |
| --- | --- |
| Binary size (`ReleaseSmall`, stripped) | **1.55 MiB** macOS ARM64 / **1.49 MiB** static ARM64 Linux / **1.69 MiB** static x86_64 Linux full; **778 KiB** macOS / **809 KiB** glibc Linux zero-network chat (`-Dno-net`) |
| WASM core (`handz.wasm`, `ReleaseSmall`) | **432 KiB** (**169 KiB** gz) all 3 providers / **311 KiB** (**124 KiB** gz) single-provider (`435 KiB` `handz-wasi.wasm`; see [docs/benchmarks.md](docs/benchmarks.md)) |
| Cold startup & peak RSS (Xeon 6960P Linux) | **2.05 ms** cold start (52.5× faster than Python stdlib); **3.40 MiB** own `VmHWM` (`1.63 MiB/agent` in `hz serve` at `B=8`) |
| 3-Tier Bash Router (`nl -ba \| sed -n`) | **39 µs** Tier-1 NOFORK / **122 µs** PersistentShell / `11,071 µs` cold bash (**284×**) |
| Live RTX PRO 6000 Blackwell (`qwengine` ~1,000 tok/s) | `-Dno-net` in-process `EnginePlugin` (`726 KiB` earlier baseline run; `809 KiB` current `0.0.1` glibc) passed 15/15 `minidb`; **0.56 ms** harness gap; **2.30–3.14 ms** mid-decode CUDA-graph cancel |
| Live multi-provider `0.0.1` (`minidb` 14-test suite) | `gpt-6.2-sol` (`7.26 s`, `74%` cached), Cerebras `qwen-3.8-27b` (`2.56 s`, `50%` cached), Anthropic `claude-haiku-5-5` (`10.73 s`, `81%` cached, `$0.0024`) & `claude-sonnet-5-5` (`10.73 s`, `81%` cached), plus live 3-way cross-provider `--resume` |

## Documentation & Verification

- **[docs/spec.md](docs/spec.md)** — Architecture, wire protocols, 2-stage virtual memory pager, output hygiene, `hz attach`, 3-Tier Bash Router, C/WASM ABI, Seam 5 `EnginePlugin`, build profiles.
- **[docs/user-guide.md](docs/user-guide.md)** — Install/build profiles, auth, CLI flags, virtual memory compaction, `hz attach`, live `transcript.json` editing, daemon/ACP/MCP/RPC, lifecycle hooks & memory indexing.
- **[docs/benchmarks.md](docs/benchmarks.md)** — Live RTX PRO 6000 Blackwell (`qwengine`) & Cerebras (`qwen-3.8-27b`, `gpt-oss-120b`) traces and 1k–5k tok/s bottleneck analysis.
- **[SECURITY.md](SECURITY.md)** — Execution threat model, host/network hardening (`--token`, `0600` `AF_UNIX`, `MAX_CONCURRENT_CONNS`), credential/blob confinement, and vulnerability reporting.
- **[CHANGELOG.md](CHANGELOG.md)** — Release history and `v0.0.1` summary.
- **[examples/README.md](examples/README.md)** — Runnable consumers (`c_embed.c`, `wasm_host.mjs`, `sys1_router.py`, `codemode_mcp.py`, `sqlite-memory-hook/`).

Verification suites (run in CI on both `macos-latest` and `ubuntu-latest`):
- `zig build test` (unit tests across compile-time provider, surface, networking, and libc profiles)
- `zig build sim -Doptimize=ReleaseSafe -- --seeds 10000` (10,000-seed deterministic VOPR-lite fault-injection simulator)
- `python3 tests/wire_conformance.py` (17 suites), `tests/host_surfaces_e2e.py`, `tests/seams_e2e.py`, `tests/abi_smoke.py`

## License

MIT — see [LICENSE](LICENSE).
