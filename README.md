# handz (`hz`)

A lightweight agent harness in Zig designed for speed, efficiency, and simplicity.

Built in zero-dependency, pure **Zig 0.17.1 (`std`-only)** under the MIT license, packaged both as a reusable sans-IO library (Zig module, C ABI `libhandz`, `wasm32-freestanding`, `wasm32-wasi`) and a single native binary (`hz` for macOS & Linux).

## Highlights

- **Minimal, KV-cache-friendly contract:** A concise, unified prompt (invariant across headless and interactive resume), a single `bash` tool, editable `transcript.json` sessions with tamper detection, `AGENTS.md` instructions, and isolated session call traces.
- **2-stage virtual memory & budget meter:** Automatically evicts old large tool outputs into lossless file pointers before falling back to pointer-backed summarization, while enforcing `--max-turns`, `--max-cost`, and reporting per-turn cache hit rate.
- **Multi-provider with zero SDKs:** Native wire support for OpenAI Responses (SSE + WebSocket live steering; OpenAI & xAI Grok), Anthropic Messages (rolling prompt caching), and OpenAI-compatible Chat endpoints (Cerebras, OpenRouter, Gemini, and local TCP/`AF_UNIX` inference servers) — with provider-bound sessions, zero-config single-credential auto-detect, and seamless same-provider `--model` switching on `--resume`.
- **Purpose-built for inference speeds exceeding 5k tok/s:** Fast shell execution (in-process NOFORK helpers, direct `$PATH` spawn, or warm persistent Bash), automatic terminal output hygiene, immutable `hz attach` image blobs, and an optional zero-HTTP `dlopen` per-item `EnginePlugin` seam for O(1) KV prefix reuse.
- **Composable surfaces in one binary:** Includes CLI, HTTP/SSE/`AF_UNIX` daemon (`hz serve`), editor ACP (`hz acp`), and MCP server & CodeMode client (`hz mcp-serve` / `hz mcp`) — with in-process `--engine-plugin` support on CLI, daemon, ACP, and `hz mcp-serve` (both stdio, including `-Dno-net=true`, and `--http`), plus compile-time flags to strip unused surfaces, providers, OAuth lanes (`-Doauth=all|chatgpt|grok|codex|claude|none`), TLS, or networking.
- **Tiny footprint:** `601 KiB`–`1.66 MiB` stripped native binaries (`761`–`918 KiB` self-hosted local-GPU), `336`–`465 KiB` WASM core (`138`–`186 KiB` gz; `452 KiB` under `-Doauth=none`), `2.05 ms` cold start, and `3.40 MiB` peak RSS.

See **[docs/spec.md](docs/spec.md)** for architecture and protocols, **[docs/user-guide.md](docs/user-guide.md)** for workflows and flags, **[docs/benchmarks.md](docs/benchmarks.md)** for live GPU/cloud traces, and **[SECURITY.md](SECURITY.md)** for the threat model and hardening controls.

## Install

- **Verified installer (macOS & Linux):**
  ```sh
  curl -fsSL https://raw.githubusercontent.com/N0xMare/handz/main/install.sh | sh
  ```
  Verifies `SHA256SUMS.txt` (fail-closed) and installs `hz` atomically to `~/.local/bin` (pass `sh -s -- --gnu` on Linux for dynamic glibc builds supporting `--engine-plugin` `dlopen`; see [docs/user-guide.md](docs/user-guide.md) for `--version` / `--dir`).
- **Nix / NixOS flake (`flake.nix`):**
  ```sh
  nix run github:N0xMare/handz -- --version              # Run directly (builds from source, zero Zig deps)
  nix profile add github:N0xMare/handz                   # Install hz into your Nix profile
  ```
  Exports `packages.default`, `apps.default`, `overlays.default`, `checks`, and `devShells.default` (`nix develop`); compose compile-time profiles directly via `.override { optimize = "ReleaseSmall"; surfaces = "cli"; providers = "anthropic"; oauth = "claude"; }` (see [docs/user-guide.md](docs/user-guide.md)).
- **Prebuilt binaries (GitHub Releases):** Download release tarballs for `macos-arm64`, `macos-x86_64`, `linux-x86_64-{static,gnu}`, `linux-aarch64-{static,gnu}`, `libhandz` (C ABI shared/static + `handz.h`), or `handz.wasm` / `handz-wasi.wasm`, verify integrity via `SHA256SUMS.txt` (`sha256sum -c SHA256SUMS.txt` or `shasum -a 256 -c SHA256SUMS.txt`), extract `hz`, and place it on your `$PATH`.
- **Build from source (Zig 0.17.1):**
  ```sh
  zig build -Doptimize=ReleaseFast                       # Native hz binary (zig-out/bin/hz)
  zig build check                                        # Format check, lint, unit tests, 500-seed VOPR smoke
  zig build test                                         # Unit tests across core, abi, native, and host
  zig build sim -Doptimize=ReleaseSafe -- --seeds 10000  # 10,000-seed VOPR-lite simulator
  zig build all -Doptimize=ReleaseSmall                  # Native hz, libhandz, wasm32-freestanding, wasm32-wasi
  ```
- **Zig sans-IO library (`build.zig.zon`):** Fetch a release tarball with `zig fetch --save <release-tarball-url>` and import the exported `handz` module (`b.dependency("handz", .{}).module("handz")`) in your `build.zig`.

## Quick Start

Add `hz` to your `$PATH` (or `export PATH="$PWD/zig-out/bin:$PATH"`), authenticate with environment variables or `hz login`, and run:

```sh
# 1. Authenticate via environment variables (company lanes default to API-key auth;
#    a single configured credential auto-detects its provider & default model)
export OPENAI_API_KEY="sk-..."        # openai           (default model: gpt-6.2-sol)
export ANTHROPIC_API_KEY="sk-ant-..." # anthropic        (default model: claude-opus-5-6, medium effort)
export XAI_API_KEY="xai-..."          # xai              (default model: grok-4.7-build-fast)
export CEREBRAS_API_KEY="csk-..."     # cerebras         (default model: qwen-3.8-27b)

# Or sign in with OAuth (product lanes) or save API keys (company lanes) in ~/.handz/auth.json (0600):
hz login chatgpt                      # Sign in with ChatGPT PKCE (prints authorize URL, paste callback URL)
hz login codex                        # Codex device-code OAuth (prints verification URL and one-time code)
hz login grok                         # Grok Premium/Ultra device-code OAuth (auth.x.ai)
hz login claude                       # Claude subscription PKCE (prints authorize URL, paste code#state or callback URL)
hz login xai                          # API keys: openai, xai, anthropic, cerebras, openrouter, gemini
hz status                             # Grouped Default / OAuth / API Keys / Paths / Build overview

# 2. Run coding tasks with `-p` / `--prompt` and turn/cost budgets (`hz help` prints usage)
hz -p "fix the failing tests" --max-turns 20 --max-cost 1.00
git diff | hz -p - --json
hz --resume <id> --model gpt-6.2-sol -p "continue with regression tests"  # Same-provider model switch

# 3. Cerebras wafer-scale inference or local OpenAI-compatible GPU server (no login needed)
hz -p "fix the failing tests" --provider cerebras --effort xhigh
hz -p "refactor parser" \
  --provider openai-chat --model qwen4-35b-a3b \
  --api-base unix:///tmp/qwengine.sock --auth none --shell-mode persistent

# 4. Daemon, editor ACP, and MCP CodeMode surfaces
hz serve --socket ~/.handz/daemon.sock    # 0600 AF_UNIX daemon (or --host/--port + --token)
hz acp                                    # Supports --engine-plugin <path> for in-process inference
hz mcp-serve                              # Stdio (including -Dno-net=true) or --http HOST:PORT [--token SECRET] (both support --engine-plugin)
hz mcp socket myserver                    # Warm 0600 AF_UNIX multiplexed MCP bridge
```

## Snapshot Benchmarks

Full methodology, live host-surface traces, effort sweeps, growing-context curves, and zero-network `EnginePlugin` numbers live in **[docs/benchmarks.md](docs/benchmarks.md)**.

| Metric | Measured Result |
| --- | --- |
| Binary size (`ReleaseSmall`, stripped) | **1.32 MiB** macOS ARM64 (`1.52 MiB` raw; `1.23 MiB` `-Doauth=none`) / **1.66 MiB** static x86_64 Linux / **1.34 MiB** static ARM64 Linux full; **761 KiB** macOS / **918 KiB** Linux self-hosted local-GPU; **681 KiB** macOS (`601 KiB` `-Dproviders=none`) / **821 KiB** Linux zero-network CLI (`761 KiB` macOS `-Dno-net` CLI+MCP+ACP) |
| WASM core (`handz.wasm`, `ReleaseSmall`) | **465 KiB** (**186 KiB** gz) all 3 providers (**452 KiB** / **181 KiB** gz under `-Doauth=none`) / **336–345 KiB** (**138–141 KiB** gz) single-provider (`468 KiB` / `455 KiB` `handz-wasi.wasm`; see [docs/benchmarks.md](docs/benchmarks.md)) |
| Cold startup & peak RSS (Xeon 6960P Linux) | **2.05 ms** cold start (52.5× faster than Python stdlib); **3.40 MiB** own `VmHWM` (`1.63 MiB/agent` in `hz serve` at `B=8`) |
| 3-Tier Bash Router (`nl -ba \| sed -n`) | **39 µs** Tier-1 NOFORK / **122 µs** PersistentShell / `11,071 µs` cold bash (**284×**) |
| Live RTX PRO 6000 Blackwell (`qwengine` ~1,000 tok/s) | `-Dno-net` in-process `EnginePlugin` passed 15/15 `minidb`; **0.56 ms** harness gap; **2.30–3.14 ms** mid-decode CUDA-graph cancel |
| Live multi-provider `minidb` (14-test suite, `HEAD`) | Cerebras `qwen-3.8-27b` (`4.61 s`, `2,452 tok/s` decode), Anthropic `claude-opus-5-5` fast (`7.94 s`, `408 tok/s`), OpenAI `gpt-6.2-sol` ultrafast (`10.17 s`, `371 tok/s`), Anthropic `claude-sonnet-5-5` (`13.67 s`, `199 tok/s`), xAI Grok `grok-4.7-build-fast` OAuth (`27.09 s`, `208–282 tok/s`) — all **14/14** & **23/23** byte-identical traces |

## Documentation & Verification

- **[docs/spec.md](docs/spec.md)** — Architecture, wire protocols, 2-stage virtual memory pager, output hygiene, `hz attach`, 3-Tier Bash Router, C/WASM ABI, Seam 5 `EnginePlugin`, build profiles.
- **[docs/user-guide.md](docs/user-guide.md)** — Install/build profiles, auth, CLI flags, virtual memory compaction, `hz attach`, live `transcript.json` editing, daemon/ACP/MCP, lifecycle hooks & memory indexing.
- **[docs/benchmarks.md](docs/benchmarks.md)** — Live RTX PRO 6000 Blackwell (`qwengine`) & Cerebras (`qwen-3.8-27b`, `gpt-oss-120b`) traces and high-throughput bottleneck analysis.
- **[SECURITY.md](SECURITY.md)** — Execution threat model, host/network hardening (`--token`, loopback `Host`/`Origin` `403` guard, `0600` `AF_UNIX` lifetime locking, `MAX_CONCURRENT_CONNS`), credential/blob confinement, and vulnerability reporting.
- **[CHANGELOG.md](CHANGELOG.md)** — Release history and changelog.
- **[examples/README.md](examples/README.md)** — Runnable consumers (`c_embed.c`, `wasm_host.mjs`, `sys1_router.py`, `codemode_mcp.py`, `sqlite-memory-hook/`).

Verification suites (run in CI on both `macos-latest` and `ubuntu-latest`):
- `zig build check` (`fmt-check`, `lint`, `test`, `sim-smoke`) & `zig build test` across compile-time provider, surface, networking, and libc profiles
- `zig build sim -Doptimize=ReleaseSafe -- --seeds 10000` (10,000-seed deterministic VOPR-lite fault-injection simulator)
- `python3 tests/wire_conformance.py` (20 suites), `tests/host_surfaces_e2e.py` (5 suites), `tests/seams_e2e.py` (5 suites), `tests/abi_smoke.py`, `tests/examples_smoke.py`, `tests/install_sh_test.py` (10 suites)

## References

`handz` draws inspiration from and builds on ideas from:

- **[Microsoft FreeHand](https://github.com/microsoft/FreeHand)** — Original minimal coding-agent harness reference implementation.
- **[FreeHand Research Paper](https://arxiv.org/abs/2612.02442)** — Design philosophy and evaluation behind minimal, editable-transcript agent harnesses.
- **[The Bitter Lesson for Agent Memory](https://hatchery.build/blog/the-bitter-lesson-for-agent-memory)** (Hatchery) — Observation masking, pointer-backed compaction, and simple file-backed agent memory.
- **[Pi](https://github.com/earendil-works/pi)** — Minimalist agent harness design, composability, and low-overhead ergonomics.

## License

MIT — see [LICENSE](LICENSE).
