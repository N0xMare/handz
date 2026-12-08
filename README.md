# handz (`hz`)

A lightweight agent harness in Zig based on Microsoft's [FreeHand](https://github.com/microsoft/FreeHand) harness design. Research paper [here](https://arxiv.org/abs/2612.02442).

It features one ReAct loop, an exact 7-line system prompt, a single `bash` tool, and an editable provider-native `transcript.json` — implemented in zero-dependency, pure **Zig 0.17.1 (`std`-only)** under the MIT license, and packaged both as a reusable sans-IO library (Zig module, C ABI `libhandz`, `wasm32-freestanding`, `wasm32-wasi`) and a single POSIX native binary (`hz`, macOS & Linux) hosting zero-UI-bloat surfaces.

## Highlights

- **Minimal by design:** Exact 7-line FreeHand prompt, single `bash` tool, editable `transcript.json` with SHA-256 edit detection & rollback, `AGENTS.md`-only project instructions, and isolated content-addressed sibling `calltrace`.
- **Multi-provider, zero SDKs:** Native `openai-responses` (SSE/JSON + `wss://` live steering), raw `anthropic` Messages API (rolling `cache_control` breakpoints), and `openai-chat` (Cerebras, OpenRouter, Gemini, DeepSeek, Kimi, Qwen, GLM, MiniMax, Mistral, plus self-hosted `qwengine`/SGLang/llama-server/vLLM over TCP or `AF_UNIX`).
- **Built for 1k–5k tok/s inference:** DOM-free `WireCache` + zero-alloc SSE scanner, 3-Tier POSIX Bash Router (Tier-1 NOFORK `~39 µs`, direct spawn, warm persistent Bash), `SessionTransport` TLS 1.3 keep-alive, KV-cache-preserving tool-folded `[harness]` notes, and optional zero-HTTP `dlopen` `EnginePlugin` (`-Dno-net=true`).
- **Composable host surfaces in one binary (or à la carte via `-Dsurfaces=...`):** `hz` CLI, `hz serve` (HTTP+SSE / `AF_UNIX` daemon), `hz acp` (Zed/Neovim/JetBrains), `hz mcp-serve`, `hz mcp` (CodeMode client + multiplexed `AF_UNIX` daemon), and `hz rpc` (NDJSON stdio). All five non-CLI surfaces combined add ~`240 KiB` total.
- **Tiny footprint:** `683 KiB`–`1.58 MiB` stripped binaries, `294 KiB`–`410 KiB` WASM (`118 KiB`–`161 KiB` gzip), `2.05 ms` cold startup, `3.40 MiB` peak RSS (`VmHWM`).

See **[docs/spec.md](docs/spec.md)** for full architecture and protocol specifications, **[docs/user-guide.md](docs/user-guide.md)** for workflows and surface integration, and **[docs/benchmarks.md](docs/benchmarks.md)** for live GPU and wafer-scale cloud traces.

## Quick Start

### Build & Test (Zig 0.17.1)

```sh
zig build -Doptimize=ReleaseFast            # Native hz binary (zig-out/bin/hz)
zig build test                              # 164 unit tests across core, abi, native, and host
zig build sim -Doptimize=ReleaseSafe -- --seeds 10000  # 10,000-seed VOPR-lite simulator
zig build all -Doptimize=ReleaseSmall       # Native hz, libhandz, wasm32-freestanding, wasm32-wasi, x86_64-linux-none
```

### Authenticate & Run

```sh
# ChatGPT/Codex OAuth PKCE (default) or save provider API keys (~/.handz/auth.json, mode 0600)
hz login
hz login openai
hz login anthropic
hz login cerebras
hz login openrouter
hz login gemini
hz status

# Headless / scripted coding task
hz -p "fix the failing tests"
git diff | hz -p - --json

# Cerebras Inference (qwen-3.8-27b default at ~1,850 tok/s, or --model gpt-oss-120b)
hz -p "fix the failing tests" --provider cerebras --effort xhigh
hz -p "fix the failing tests" --provider cerebras --model gpt-oss-120b --effort medium

# Local OpenAI-compatible GPU server over AF_UNIX or loopback (no login needed)
hz -p "refactor parser" \
  --provider openai-chat \
  --model qwen4-35b-a3b \
  --api-base unix:///tmp/qwengine.sock \
  --auth none \
  --shell-mode persistent

# Daemon, editor ACP, and MCP CodeMode surfaces
hz serve --socket ~/.handz/daemon.sock
hz acp
hz mcp-serve
hz mcp socket myserver
```

## Snapshot Benchmarks

Full methodology, 6-surface live traces, effort sweeps, growing-context curves, and zero-network `EnginePlugin` numbers live in **[docs/benchmarks.md](docs/benchmarks.md)**.

| Metric | Measured Result |
| --- | --- |
| Binary size (`ReleaseSmall`, stripped) | **1.46 MiB** macOS / **1.58 MiB** static Linux full; **825 KiB** local-GPU; **707 KiB** (`683 KiB` macOS) zero-network `-Dno-net` |
| WASM core (`handz.wasm`, `ReleaseSmall`) | **410 KiB** (**161 KiB** gz) all 3 providers; **294 KiB** (**118 KiB** gz) single-provider |
| Cold startup & peak RSS (Xeon 6960P Linux) | **2.05 ms** cold start (52.5× faster than Python stdlib); **3.40 MiB** own `VmHWM` (`1.63 MiB/agent` in `hz serve` at `B=8`) |
| 3-Tier Bash Router (`nl -ba \| sed -n`) | **39 µs** Tier-1 NOFORK / **122 µs** PersistentShell / `11,071 µs` cold bash (**284×**) |
| Live RTX PRO 6000 Blackwell (`qwengine` ~1,000 tok/s) | **726 KiB** `-Dno-net` in-process `EnginePlugin` passed 15/15 `minidb`; **0.56 ms** harness gap; **2.30–3.14 ms** mid-decode CUDA-graph cancel |
| Live Cerebras `qwen-3.8-27b` (`xhigh`, WAN HTTPS) | 15/15 multi-file `minidb` in **3.80 s** (`3,363` out tok, **1,531 tok/s** peak WAN turn, **2–9 ms** turn+tool gaps, **50–56%** KV cache reuse) |

## Documentation & Verification

- **[docs/spec.md](docs/spec.md)** — Architecture, wire protocols, DOM-free JSON hot path, 3-Tier Bash Router, C/WASM ABI, Seam 5 `EnginePlugin`, compile-time profiles.
- **[docs/user-guide.md](docs/user-guide.md)** — Installation profiles, auth, CLI workflows, live `transcript.json` editing, daemon/ACP/MCP/RPC usage, lifecycle hooks.
- **[docs/benchmarks.md](docs/benchmarks.md)** — Live RTX PRO 6000 Blackwell (`qwengine`) & Cerebras (`qwen-3.8-27b`, `gpt-oss-120b`) traces and 1k–5k tok/s bottleneck analysis.
- **[examples/README.md](examples/README.md)** — Runnable consumers (`c_embed.c`, `wasm_host.mjs`, `sys1_router.py`, `codemode_mcp.py`).

Verification suites (run in CI on both `macos-latest` and `ubuntu-latest`):
- `zig build test` (164 unit tests across 5 compile-time profiles)
- `zig build sim -Doptimize=ReleaseSafe -- --seeds 10000` (10,000-seed deterministic VOPR-lite fault-injection simulator)
- `python3 tests/wire_conformance.py`, `tests/host_surfaces_e2e.py`, `tests/seams_e2e.py`, `tests/abi_smoke.py`

## License

MIT — see [LICENSE](LICENSE).
