# `handz` Benchmarks & Bottleneck Analysis

This document consolidates `handz` (`hz`) measurements across five complementary layers (organized into Sections 1–8):

1. **Binary, WASM & Memory Footprint (§1)** across compile-time build profiles (`aarch64-macos`, `x86_64-linux`, & `aarch64-linux`).
2. **Core 5-Seam Runtime Microbenchmarks (§2)** (`WireCache`, 3-Tier Bash Router, parallel tools, CodeMode MCP, mock `EnginePlugin`, 10k-seed VOPR simulator).
3. **Live Cloud Head-to-Head (§3)** (`gpt-6.2-sol`, `medium` + `ultrafast`) comparing `handz` vs. Python `FreeHand` vs. `Codex CLI`.
4. **Ultra-Fast Inference Stress Tests — 1k–3k tok/s (§4–§7):** Local RTX PRO 6000 Blackwell (`qwengine` + zero-network `-Dno-net` `libqwengine_hz.so` `EnginePlugin`, §4), reasoning effort sweep & KV-cache prefix invariant (§5), remote Cerebras wafer-scale (`qwen-3.8-27b`, `gpt-oss-120b`) & host surfaces (§6), and the resulting 1k–5k tok/s growing-context bottleneck curve (§7).
5. **Design Evolution — Minimal Baseline (`4a483e4`) vs. Current `handz` (§8):** Controlled harness overhead, output hygiene, signal/PGID teardown, and live multi-provider E2E comparison.

---

## 1. Binary, WASM & Footprint Overview

### Compile-Time Profile Size Matrix (`0.0.3` / `0.0.2` Baseline, `ReleaseSmall`, Zig `0.17.1`, stripped)

| Profile / Artifact | `aarch64-macos` (stripped / raw) | `x86_64-linux` (`-Dstrip=true`) | `aarch64-linux` (`-Dstrip=true`) |
| --- | ---: | ---: | ---: |
| Full `hz` (all 3 providers, all host surfaces, TLS, WS, `-Doauth=all`; `0.0.2` baseline) | **1.28 MiB** (`1,345,656 B`) / `1.47 MiB` raw; `x86_64`: **1.64 MiB** (`1,721,459 B`) | **1.60 MiB** static (`1,681,864 B`) / **1.61 MiB** glibc (`1,691,808 B`) | **1.30 MiB** static (`1,367,016 B`) / **1.30 MiB** glibc (`1,364,720 B`) |
| `-Dsurfaces=cli` (`-Dcli-only=true`, all 3 providers + TLS + `-Doauth=all`) | **1.08 MiB** (`1,130,872 B`) / `1.23 MiB` raw | **1.33 MiB** static (`1,394,944 B`) | — |
| Grok-only CLI (`-Dsurfaces=cli -Dproviders=responses -Doauth=grok`) | **992 KiB** (`1,015,288 B`) / `1.10 MiB` raw | **1.20 MiB** static (`1,253,808 B`) | — |
| ChatGPT-only CLI (`-Dsurfaces=cli -Dproviders=responses -Doauth=chatgpt`) | **1,008 KiB** (`1,031,784 B`) / `1.12 MiB` raw | **1.21 MiB** static (`1,267,976 B`) | — |
| Anthropic-only CLI (`-Dsurfaces=cli -Dproviders=anthropic`; Claude OAuth on unless `-Doauth=none`) | **975 KiB** (`998,744 B`) / `1.08 MiB` raw | **1.17 MiB** static (`1,225,536 B`) | — |
| Local GPU HTTP/`AF_UNIX` (`-Dsurfaces=cli -Dproviders=chat -Dno-tls -Doauth=none`) | **750 KiB** (`767,544 B`) / `856 KiB` raw | **898 KiB** static (`919,184 B`) | — |
| Stdio IDE Chat `EnginePlugin` (`0.0.2` historical `-Dsurfaces=cli,acp,rpc -Dproviders=chat -Dno-net`; `rpc` removed in `0.0.3`, use `-Dsurfaces=cli,acp`) | **717 KiB** (`734,408 B`) / `821 KiB` raw | **862 KiB** static (`882,464 B`) | — |
| Zero-Network Chat `EnginePlugin` (`-Dsurfaces=cli -Dproviders=chat -Dno-net`) | **669 KiB** (`684,872 B`) / `763 KiB` raw | **802 KiB** static (`821,320 B`) / **801 KiB** glibc (`819,928 B`) | — |
| Zero-Network Responses `EnginePlugin` (`-Dsurfaces=cli -Dproviders=responses -Dno-net`) | **669 KiB** (`684,872 B`) / `761 KiB` raw | **790 KiB** static (`809,320 B`) | — |
| `libhandz.{dylib,so}` (C ABI shared, PIE-safe) | **456 KiB** (`466,592 B`) | **466 KiB** (`477,200 B`) | **414 KiB** (`423,440 B`) |
| `handz.wasm` (all 3 providers + full streaming ABI) | **439 KiB** (`449,248 B`) / **176 KiB** gz | **439 KiB** (`449,248 B`) | — |
| `handz.wasm` single-provider (`responses` / `anthropic` / `chat`) | **324 KiB** (`133 KiB` gz) / **325 KiB** (`134 KiB` gz) / **334 KiB** (`137 KiB` gz) | — | — |
| `handz-wasi.wasm` (`wasm32-wasi`, all 3 providers) | **442 KiB** (`452,504 B`) / **178 KiB** gz | **442 KiB** (`452,504 B`) | — |

*In `0.0.3` (after dropping `hz rpc` and ChatGPT's loopback server), full `hz` dropped further to **1.26 MiB** stripped (`1,321,568 B` / `1.45 MiB` raw) on `aarch64-macos`. In `0.0.4` (adding concurrent continuous-batching `EnginePlugin` ABI v2, `-Dno-net` stdio `mcp-serve`, and explicit `CostState` honest cost metering), full `hz` measured **1.28 MiB** stripped (`1,345,600 B` / `1.47 MiB` raw) on `aarch64-macos`, **1.61 MiB** (`1,684,680 B`) static `x86_64-linux`, **1.30 MiB** (`1,368,056 B`) static `aarch64-linux`, **766 KiB** (`783,904 B`) stripped `-Dno-net` CLI+MCP+ACP on `aarch64-macos`, and **450 KiB** (`180 KiB` gz) `handz.wasm` / **453 KiB** (`181 KiB` gz) `handz-wasi.wasm`. In `0.0.5` (adding Codex device-code OAuth (`-Doauth=codex`), Claude paste-PKCE OAuth (`-Doauth=claude`), 1:1 provider/auth lanes, and native `flake.nix`), full `hz` measures **1.32 MiB** stripped (`1,387,248 B` / `1.52 MiB` raw; **1.23 MiB** / `1,288,736 B` under `-Doauth=none`) on `aarch64-macos`, **1.70 MiB** (`1,782,971 B`) on `x86_64-macos`, **1.66 MiB** (`1,740,840 B`) static `x86_64-linux`, **1.34 MiB** (`1,409,040 B`) static `aarch64-linux`, **761 KiB** (`779,680 B`) macOS / **918 KiB** (`940,032 B`) static Linux local-GPU (`chat -Dno-tls -Doauth=none`), **681 KiB** (`697,488 B`) macOS / **821 KiB** (`840,456 B`) static Linux zero-network Chat CLI (**761 KiB** / `779,568 B` macOS `-Dno-net` CLI+MCP+ACP; **601 KiB** / `615,392 B` `-Dproviders=none -Dno-net`), Anthropic/Claude CLI **1,018 KiB** (`1,042,384 B` stripped; **986 KiB** / `1,009,536 B` under `-Doauth=none`), Codex-only CLI **1,018 KiB** (`1,042,384 B` stripped), Grok-only CLI **1,002 KiB** (`1,025,968 B` stripped), and WASM cores **465 KiB** (`186 KiB` gz) `handz.wasm` / **468 KiB** (`188 KiB` gz) `handz-wasi.wasm` under `-Doauth=all`, stripping back to **452 KiB** (`181 KiB` gz) / **455 KiB** (`182 KiB` gz) under `-Doauth=none` (`336`–`345 KiB` single-provider under `-Doauth=none`). In the `0.0.2` baseline measurement above, all non-CLI host surfaces (`serve`, `acp`, `mcp-serve`, `mcp`, plus historical `rpc`) combined added `210 KiB` stripped on `aarch64-macos` (`280 KiB` on static `x86_64-linux`). On macOS ARM64, `strip -x` + ad-hoc `codesign` removes ~13% of Mach-O symbol metadata.*

### Cold Startup & True Own Process Peak RSS (`VmHWM`, Xeon 6960P Linux)

25-rep median cold startup and true own `/proc/<pid>/status` `VmHWM` during an 8-turn file-inspection loop (`nl -ba mod_XX.py | sed -n '12,18p'`):

| Binary / Runtime | Cold Startup | Own `VmHWM` | 8-Tool Total (ms) | Mean / Tool |
| --- | ---: | ---: | ---: | ---: |
| `hz` local-GPU `ReleaseFast` (`1.52 MiB`) | **2.05 ms** | 4.07 MiB | ~5.0 ms | **0.62 ms** |
| `hz` full `ReleaseFast` (`3.11 MiB`, `--shell-mode fast`, Tier-1 NOFORK) | **2.08 ms** | 5.57 MiB | **5.0 ms** | **0.62 ms** |
| `hz` local-GPU `ReleaseSmall` (`825 KiB` earlier baseline; `919 KiB` static in `0.0.1`, Tier-1 NOFORK) | **2.37 ms** | **3.40 MiB** | ~5.0 ms | **0.62 ms** |
| `hz` full (`--shell-mode login`, durable journal) | 2.08 ms | 5.90 MiB | 112.0 ms | 14.0 ms |
| `/bin/bash --norc -c true` / `/bin/bash -lc true` | 3.62 ms / 10.68 ms | — | — | — |
| Bare stdlib Python ReAct baseline (`bash -lc`) | **107.91 ms** (**52.5×**) | **18.07 MiB** (**5.3×**) | **124.0 ms** (**25×**) | 15.5 ms |

---

## 2. Core Architecture & 5-Seam Runtime Benchmarks (`ReleaseFast`)

Measured with `tests/seams_e2e.py` and unit microbenchmarks on Apple Silicon (`aarch64-macos`) and x86_64 Linux (`Linux 7.2.15`, `GNU bash 5.3.20`):

| Benchmark | `aarch64-macos` | `x86_64-linux` |
| --- | ---: | ---: |
| 100-turn growing transcript (`429.8 KiB`, DOM-free `WireCache`) — `ephemeral` / `fast` / `durable` | **2.66** / **4.33** / **4.13 ms/turn** | **1.66** / **3.40** / **3.76 ms/turn** |
| 50-cmd bash loop (`--shell-mode persistent` vs `fast`, incl. HTTP + harness) | **1.67 ms/cmd** (`83.3 ms`) vs `8.82 ms/cmd` | **0.72 ms/cmd** (`35.8 ms`) vs `1.18 ms/cmd` |
| 3-Tier Bash microbenchmark (`nl -ba \| sed -n`) — Tier-1 NOFORK / Tier-3 Persistent / Cold Bash | **39 µs** / **122 µs** / `11,071 µs` (**284×**) | — |
| Parallel tools (`--parallel-tools 4`, 4×150 ms, deterministic `call_id` order) | **232.6 ms** vs `806.8 ms` serial (**3.5×**) | **156.8 ms** vs `614.6 ms` serial (**3.9×**) |
| CodeMode MCP (`hz mcp batch --concurrency 8`, 8×100 ms / zero-fork `AF_UNIX` 6×100 ms) | **110.1 ms** / **110.1 ms** | **104.2 ms** / **104.7 ms** |
| Mock zero-HTTP `dlopen` `EnginePlugin` (CLI 2-turn / `hz acp` 2-turn / `hz serve` mid-gen cancel) | **53.1 ms** / **32.6 ms** / **15.4 ms** | **12.8 ms** / **2.3 ms** / **12.1 ms** |
| Deterministic 10,000-seed VOPR-lite simulator (`ReleaseSafe`, `DebugAllocator` leak check) | **7.72 s** (28.3K calls, 16.4K faults, 1.2K Stage-1 masks, 1.3K compactions, 961 attachments, 0 leaks) | **7.54 s** (`ReleaseSafe`, 0 leaks) |

---

## 3. Live Cloud Head-to-Head: `handz` vs. `FreeHand` vs. `Codex CLI` (`gpt-6.2-sol`, `ultrafast`)

Measured on Apple Silicon (`aarch64-macos`) on the canonical 6-test `ledger.py` bug-fix + feature task against live OpenAI `gpt-6.2-sol` (`reasoning_effort=medium`, `speed=ultrafast`, `time -l` physical footprint & CPU accounting):

| Harness & Transport | Pass | Wall Time | Startup → 1st API Call | Peak Physical Footprint | Max RSS (incl. child `unittest`) | Total CPU (`user+sys`) |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| **`handz` (`hz`, post-Scope-C `--ws auto` + `persistent`)** | **6/6** | **4.61 s** | ~15 ms *(1 ms gaps)* | **4.16 MiB** | ~22 MiB | ~0.25 s |
| **`handz` (`hz`, async OAuth + `--ws on` + `fast`)** | **6/6** | **5.24 s** | **17.2 ms** | **4.39 MiB** | 22.12 MiB | **0.28 s** |
| **`handz` (`hz`, async OAuth + HTTP SSE + `fast`)** | **6/6** | **7.47–9.14 s** | **14.3–16.2 ms** | **4.55–4.80 MiB** | 21.97–22.27 MiB | **0.27–0.34 s** |
| `FreeHand` (Python, `ultrafast`, 3 runs) | 6/6 | 9.88–11.97 s (`10.14 s` med) | 699–892 ms | 60.67–61.16 MiB (**14×**) | 75.92–76.38 MiB | 1.23–1.33 s (**5×**) |
| `Codex CLI` (bare & default cfg, 3 runs) | 6/6 | 9.37–11.05 s | — | 73.61–74.24 MiB (**17×**) | 162.28–165.23 MiB | 1.10–1.50 s (**5–6×**) |

**Key takeaways & methodology note:**
- Live cloud wall time naturally varies with the number of turns and tokens the LLM chooses to emit on a given sample. The **harness-controlled invariants** are peak physical footprint (**`4.16–4.39 MiB`** vs. `61.2 MiB` Python / `74.2 MiB` Codex), CPU time (**`~0.25–0.28 s`** vs. `1.2–1.5 s`), startup-to-first-API-call (**`14.3–17.2 ms`** vs. `699–892 ms` Python), and inter-turn harness gaps (**`1 ms`**).
- Adding two-tier async OAuth refresh (`60 s` sync / `600 s` background refresh) cut `handz`'s own cold-start-to-first-request latency from `457–898 ms` down to **`14.3–17.2 ms`** (~50× faster than Python startup).

---

## 4. Live Local Blackwell GPU (`RTX PRO 6000 S`, `qwengine` ~1,000 tok/s) & Zero-Network `-Dno-net` `EnginePlugin`

### Hardware & Raw Engine Baseline
- **GPU:** NVIDIA RTX PRO 6000 Blackwell Server Edition (96 GB VRAM, 600 W, driver `595.112.13`, CUDA `13.4`)
- **Host:** 36 vCPU Intel Xeon 6960P, 126 GB RAM, Linux x86_64
- **Engine:** [`satellitedown/qwengine`](https://github.com/satellitedown/qwengine) running `Qwen4-35B-A3B-NVFP4-Abliterated` + `Qwen4-35B-A3B-Dflash2` speculative decoding + 100% VRAM-resident `19.07 GiB` PLE table (`45.5 GiB` VRAM total at 256K ctx)
- **Raw `qwengine-bench` ceiling:** `coding-turn1` **943.6 tok/s** (`4.33` DFlash2 a/r); `pp4096+tg256` **16,589 tok/s** prefill / **742.3 tok/s** decode; `pp16384+tg256` **1,200.1 tok/s**; `pp32768+tg256` **1,282.9 tok/s**.

### Zero-Network In-Process `EnginePlugin` (`-Dno-net=true` + `libqwengine_hz.so`)

Compiled `qwengine` as `-fPIC` static libraries and linked a 40 MB Seam 5 C-ABI shared library (`libqwengine_hz.so`) exporting `hz_engine_*` directly into `handz` with **zero HTTP, zero TCP, and zero sockets to the GPU**:

- **Zero-network enforcement:** Running `hz-nonet-gnu-small` (`-Dsurfaces=cli -Dproviders=chat -Dno-net=true -Dlink-libc=true -Doptimize=ReleaseSmall`; **`726 KiB`** earlier baseline run, **`809 KiB`** current `0.0.1` glibc) without `--engine-plugin` fails immediately at startup (`networking is disabled in this build (-Dno-net=true)`).
- **Standalone zero-network `dlopen` (zero daemon, zero HTTP):**
  - `hz-nonet-gnu-small` (**726 KiB** earlier baseline; **809 KiB** current `0.0.1` glibc): passed **15/15 `minidb`** (`14,844 ms` incl. ~11 s 45 GiB VRAM load → `~3.9 s` active 5-turn coding loop, **`gaps = [0, 1, 1, 0] ms`**) and **6/6 `ledger.py`** (`14,559 ms` incl. load; **`1,566.0 ms`** pure C++ inference).
  - `hz-nonet-gnu-fast` (**1.30 MiB**): passed **6/6 `ledger.py`** (`12,929 ms` incl. load; **`1,313.1 ms`** pure C++ inference).
- **Shared in-process VRAM daemon (`hz serve --socket ... --engine-plugin libqwengine_hz.so`):** Loads 45 GiB VRAM **once** at boot (`12.78 s`, `1.67 GiB` host `VmHWM` incl. CUDA + `qwengine`), then serves multiple agents in-process with clean `SIGTERM` exit (`rc=0`):

| Warm Workload (`hz serve --engine-plugin`, `effort=off`) | Total Wall (ms) | C++ Engine (ms) | JSON `parse` (ms) | `prepare` Jinja+BPE (ms) | GPU `prefill` (ms) | GPU `decode` (ms) | JSON `ser` (ms) | Pass |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| `8turn_inspect` (10 turns, 9 NOFORK tools, ephemeral) | **1,302.9** | 1,220.4 | 3.84 | 104.75 | 429.29 | 594.30 | 1.42 | **YES** |
| `8turn_inspect` (10 turns, 9 NOFORK tools, durable) | **1,276.8** | 1,195.8 | 3.81 | 101.08 | 410.10 | 649.96 | 1.40 | **YES** |
| `ledger.py` (6 unit tests, ephemeral) | **1,334.6** | 1,140.8 | 1.42 | 32.22 | 241.42 | 853.88 | 0.60 | **YES** |
| `B=4` concurrent agents sharing 1 in-process GPU | **889.2** | — | — | — | — | — | — | **4/4** |

*(Journaled warm durable plugin run recorded `[0, 1, 0, 0, 0, 0, 0, 0, 36] ms` tool execution and `[0, 0, 1, 0, 1, 1, 1, 0, 1] ms` turn gaps — **`0.56 ms` mean harness gap**.)*

### Live Mid-Generation `hz_engine_cancel()` on ~1,000 tok/s Blackwell Decode

Three trials issuing `POST /sessions/<id>/cancel` over `AF_UNIX` 250 ms into a long generation:

| Trial | In-Process C++ Abort (`hz_engine_cancel` → `generate` return) | End-to-End (`POST /cancel` → `status="interrupted"`) | Chunks Emitted Before Abort |
| ---: | ---: | ---: | ---: |
| 1 | **3.14 ms** | **10.14 ms** | 30 |
| 2 | **3.07 ms** | **7.79 ms** | 31 |
| 3 | **2.30 ms** | **7.77 ms** | 31 |

> **Plugin Author Note (Fast-Streaming Cancel Semantics):** Engines whose streaming wait loop only polls a cancellation predicate when the output event queue drains (`st.events.empty()`) will never observe an empty queue at ≥1,000 tok/s (1 token/ms). When `hz_engine_cancel()` sets the atomic cancel flag (or `on_token` returns non-zero), the plugin's token sink must abort immediately (e.g. throw an internal cancel sentinel caught around `run()`) rather than returning silently. Fixing this in `libqwengine_hz.so` reduced live abort latency from `17,871 ms` (full 8,192-token exhaustion) to **`2.30–3.14 ms`**.

---

## 5. Reasoning Effort Sweep (`off` / `low` / `high` / `xhigh`) & KV-Cache Prefix Invariant

Running the 8-file, 15-test `minidb` benchmark across all 4 reasoning effort tiers on `qwengine-serve` surfaced a critical KV-cache interaction with Jinja chat templates:

| Effort | Legacy `role: "user"` `status_line` | Turns / Tools | Output (Reasoning) tok | Turn 2+ KV Reuse | Total Prefill | Total Decode | Wall (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `off` | `true` | 6 / 13 | 3,032 (0) | 73.6% | 600 ms | 3,445 ms | 4,514 |
| `off` | `false` | 7 / 7 | 2,023 (0) | **79.0%** | 684 ms | 2,640 ms | **4,031** |
| `low` | `true` | 4 / 3 | 1,680 (208) | 55.4% | 536 ms | 2,551 ms | **3,370** |
| `low` | `false` | 4 / 3 | 1,751 (254) | 55.2% | 523 ms | 2,756 ms | 3,627 |
| `high` | `true` | 6 / 7 | 3,800 (600) | 75.4% | 715 ms | 5,394 ms | 6,646 |
| `high` | `false` | 6 / 7 | 5,176 (1,719) | 74.8% | 757 ms | 7,846 ms | 9,103 |
| `xhigh` | `true` | 6 / 8 | 4,726 (1,081) | 75.0% | 742 ms | 6,911 ms | 8,191 |
| `xhigh` | `false` | 6 / 8 | 4,380 (1,240) | **81.4%** | **621 ms** | 6,782 ms | **8,024** |

- **Root cause:** Qwen4's `chat_template.jinja` strips `<think>` blocks from assistant turns *before* `last_user_idx`. Appending `[harness]` status lines as a synthetic `role: "user"` message after `role: "tool"` shifted `last_user_idx` every turn and invalidated the prior assistant reasoning KV prefix. At `xhigh` Turn 4, eliminating the extra `role: "user"` message raised KV reuse from `5,515 / 7,626` to **`7,386 / 7,387` (100.0% of all 2,018 prior completion tokens including 1,079 reasoning tokens)**, cutting Turn 4 GPU prefill from **`142 ms` → `50 ms` (2.8× faster)**.
- **Fix shipped in `handz`:** `src/core/providers/chat.zig` (`addNote`) now folds `[harness]` notes directly into trailing `role: "tool"` string content on `openai-chat`, preserving 100% KV-cache reuse with `status_line` enabled by default.

---

## 6. Live Wafer-Scale Cloud (`Cerebras` ~1,950–2,900 tok/s) & Host Surfaces

### Cerebras Cloud Inference (`https://api.cerebras.ai/v1`, WAN HTTPS from macOS)

Measured with `hz` `ReleaseFast` (`--provider cerebras --shell-mode persistent --persist durable`, warm TLS 1.3 keep-alive, tool-folded `[harness]` notes):

| Model & Effort | Workload | Pass | Total Wall | Active Compute (excl. 429) | Turns / Tools | Prompt Reuse (`cached_tokens`) | Output tok | Peak Turn WAN e2e (Est. Decode) |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| `qwen-3.8-27b` (`xhigh`) | Smoke (`cat`) | **YES** | **812.6 ms** | 812.6 ms | 2 / 1 | 0% (1st turn) | 109 | — |
| `qwen-3.8-27b` (`xhigh`) | `inspect8` (`SUM=636`) | **YES** | **1,538.9 ms** | 1,538.9 ms | 3 / 9 | 33.2% | 951 | — |
| `qwen-3.8-27b` (`xhigh`) | `ledger.py` (6 tests) | **YES** | **2,174.6 ms** | 2,174.6 ms | 4 / 5 | **50.7%** | 1,389 | — |
| `qwen-3.8-27b` (`xhigh`) | `minidb` (15 tests, run 1) | **YES** | **4,707.7 ms** | **4,707.7 ms** | 6 / 5 | **56.5%** | 4,754 | >1,000 tok/s full-session avg |
| `qwen-3.8-27b` (`xhigh`) | `minidb` (15 tests, traced) | **YES** | **3,796.4 ms** | **3,796.4 ms** | 5 / 6 | **49.5%** | 3,363 | **1,531 tok/s** (~1,950 decode) |
| `gpt-oss-120b` (`high`) | Smoke (`cat`) | **YES** | **715.6 ms** | 715.6 ms | 2 / 1 | 0% | 220 | — |
| `gpt-oss-120b` (`medium`) | `ledger.py` (6 tests, traced) | **YES** | 69.40 s *(1× 429)* | **2,960 ms** | 7 / 6 | **53.5%** | 2,129 | **1,669 tok/s** (~2,900 decode) |
| `gpt-oss-120b` (`high`) | `ledger.py` (6 tests) | **YES** | 71.41 s *(1× 429)* | ~5.0 s | 10 / 9 | **52.9%** | 4,347 | — |

Turn-to-turn gap *including* Tier-1 NOFORK bash execution, durable disk journal, calltrace, and wire serialization measured **`2.0–9.0 ms`** (`< 3%` of wall time on `qwen-3.8-27b`'s 3.80 s `minidb` run).

### Host Surfaces Verified Live Against Real `Qwen4-35B-A3B` (Blackwell, `0.0.1`/`0.0.2`)

| Surface / Topology | Result | Measured Latency / Memory |
| --- | --- | --- |
| `hz` CLI (local-GPU `ReleaseSmall`, HTTP loopback; `825 KiB` earlier baseline, `919 KiB` static in `0.0.1`) | Pass | `2.37 ms` startup, **`3.40 MiB` `VmHWM`**, `1,110.7 ms` 8-turn (`status_line=false`) |
| `hz` CLI (`-Dno-net`, in-process `libqwengine_hz.so`; `726 KiB` earlier baseline, `809 KiB` glibc in `0.0.1`) | **15/15 `minidb`, 6/6 `ledger`** | Zero HTTP/TCP; `gaps = [0, 1, 1, 0] ms` |
| `hz serve` (`AF_UNIX` → `qwengine-serve`) | **4/4 & 8/8** | `B=4`: `871.8 ms` (`8.09 MiB` HWM); `B=8`: `1,701.7 ms` (`13.01 MiB` HWM = **`1.63 MiB/agent`**) |
| `hz serve --engine-plugin` (in-process GPU, zero HTTP) | **4/4 + 3/3 cancel** | `B=4`: `889.2 ms`; live Blackwell cancel: **`2.30–3.14 ms`** C++ / **`7.77–10.14 ms`** e2e |
| `hz rpc` *(historical `0.0.1`/`0.0.2` NDJSON stdio; removed in `0.0.3`)* | **Pass** | `202.1 ms` live 2-turn tool loop |
| `hz acp` (Agent Client Protocol stdio) | **Pass** | `217.3 ms` live 2-turn tool loop |
| `hz mcp-serve` + `hz mcp socket` + `hz mcp batch --concurrency 2` | **Pass** | `483.1 ms` concurrent 2-agent delegation batch |
| Live `AF_UNIX` System-1 hooks (`pre_turn` + `post_bash`, 9 RPCs) | **15/15 `minidb`** | `5,495.5 ms` (`4–8 ms` hook round-trip) |

---

## 7. Growing-Context Bottleneck Curve (`962 → 14,704` Tokens): What Matters at 1k–5k tok/s

A 17-turn growing-context run on Blackwell (+859 new tokens/turn, `effort=off`, `status_line=false`) isolates where latency accumulates as context grows:

| Turn | Prompt (tok) | Reused (%) | GPU Prefill (859 new tok) | `ttft - prefill` (KV/setup) | Inter-Turn Gap (Jinja+BPE + `hz`) | GPU Decode (tok/s) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| T1 | 962 | 0.0% | 72 ms | 4 ms | — | 819 |
| T4 | 3,537 | 75.7% | 73 ms | 10 ms | 13 ms | 847 |
| T8 | 6,973 | 87.7% | 73 ms | 5 ms | 8 ms | 952 |
| T12 | 10,409 | 91.7% | 73 ms | **24 ms** | **27 ms** | 942 |
| T15 | 12,986 | 93.4% | 100 ms | **28 ms** | **35 ms** | 949 |
| T17 | 14,704 | 94.2% | 74 ms | **35 ms** | **39 ms** | 804 |

**Observed bottleneck hierarchy across local 1k tok/s GPUs and remote 2k–3k tok/s wafer-scale clouds (projected to 3k–5k tok/s):**
1. **Model decode & reasoning token count (`50–80%` of wall):** Even at 1,000–2,900 tok/s, output volume remains the largest wall-time driver.
2. **Co-located local GPU — Engine-side `O(prompt_tokens)` host work (`~4.8 ms / 1K prompt tokens`):** Full-history Jinja template rendering + BPE re-tokenization (`prepare_ms`) plus prefix-cache setup (`ttft - prefill`) hit **`74 ms/turn` at 14.7K tokens** — already equal to Blackwell's entire GPU prefill and **26× larger than JSON parsing (`3.8 ms`)**. At 3k–5k tok/s, **token-ID delta caching** (passing incremental token IDs via `prepare_tokens(std::vector<TokenId>)`) is the single highest-leverage co-located engine optimization.
3. **Remote wafer-scale cloud — WAN RTT + provider prefill (`~180–250 ms/turn`):** At 2k–3k tok/s, a 500–1,000 token turn decodes in 250–500 ms, making network RTT ~25–45% of wall time. Minimizing turn count (via parallel tool batching), keeping TLS 1.3 keep-alive warm, and preserving automatic KV prefix caching matter far more than shaving microseconds off local JSON parsing.
4. **Cold shell spawning without Tier-1 NOFORK:** `bash -lc` adds ~14–16 ms per read-only tool call (`124 ms` over 8 calls vs `5.0 ms` in `handz`).
5. **`handz` harness core (`<1%` of wall):** `2.05 ms` startup, `3.40–4.39 MiB` footprint, `0.56–1.0 ms` turn gaps, `0.62 ms` NOFORK tool execution, and `2.3–3.1 ms` in-process CUDA-graph cancel.

---

## 8. Design Evolution: Minimal Baseline (4a483e4) vs. Current handz

Controlled benchmarks (`aarch64-macos`, `ReleaseSmall`) and live multi-provider E2E verification comparing the earlier minimal baseline (`4a483e4`) against current `handz`:

### Controlled Harness Overhead, Hygiene & Signal Cleanup

| Dimension | Minimal Baseline (`4a483e4`) | Current `handz` | Delta |
| --- | ---: | ---: | ---: |
| Turn-1 static prompt + `bash` schema (durable) | `3,027 B` (~756 tok; `required: [command, description]`) | **`1,805 B`** (~451 tok; `required: [command]`) | **-40.4%** |
| Turn-1 static prompt + `bash` schema (ephemeral) | `3,027 B` (~756 tok) | **`1,381 B`** (~345 tok) | **-54.4%** |
| Default shell latency (15 × `cat sample.txt`) | `202.1 ms` (`13.48 ms/cmd`, `login`) | **`20.1 ms`** (`1.34 ms/cmd`, `fast` + NOFORK) | **10.1× faster** |
| Noisy ANSI + `\r` build output (400 progress frames + 120 colored lines + tail error) | `19,481 chars` (~4,870 tok, ANSI leaked) | **`2,489 chars`** (~622 tok, 0 ANSI, tail error preserved) | **-87.2%** |
| `SIGINT` during nested grandchild command | `exit=-2`, `grandchild_orphaned=True` | **`exit=130`**, `22.6 ms` cancel, **`grandchild_orphaned=False`** | Leak fixed |
| Full `ReleaseSmall` binary (`aarch64-macos`) | `1,536,272 B` (`1.46 MiB`) | `1,629,952 B` (`1.55 MiB`) | `+91.5 KiB` (`+6.1%`) |

### Live Multi-Provider `0.0.3` Cloud Benchmark (WAN HTTPS from macOS ARM64)

Apples-to-apples pure decode probe (`--effort low`, no tools, `--persist ephemeral`, identical ~120-line Python rate-limiter prompt) and full 4-module / 14-test `minidb` bug-fix suite (`hz` `ReleaseSmall`, all traces verified with `hz trace <id> --verify`):

| Provider & Model | Pure Decode (Visible / E2E, TTFT) | `minidb` Pass | `minidb` Wall | Calls / Tools | Input (Cached) | Output (Reason) | Est. Cost | Trace Verify |
| --- | --- | :---: | ---: | ---: | ---: | ---: | ---: | --- |
| **Cerebras `qwen-3.8-27b`** (`high`, persistent) | **2,452** / 1,305 tok/s (`0.42 s`) | **14/14** | **4.61 s** | 6 / 6 | `33,944` (**60.3%**) | 5,494 (2,538) | `$0.0418` | **6/6 identical** |
| **Anthropic `claude-opus-5-5`** (`medium`, `--speed fast`) | **408** / 357 tok/s (`0.55 s`) | **14/14** | **7.94 s** | 4 / 3 | `20,285` (**55.2%**) | 1,947 (0) | `$0.0866` | **4/4 identical** |
| **OpenAI `gpt-6.2-sol`** (`medium`, `ultrafast`, ChatGPT OAuth, WS) | **371** / 197 tok/s (`2.27 s`) | **14/14** | **10.17 s** | 5 / 4 | `31,144` (**38.6%**) | 2,324 (111) | `$0.0627` | **5/5 identical** |
| **Anthropic `claude-sonnet-5-5`** (`medium`) | **199** / 183 tok/s (`0.66 s`) | **14/14** | **13.67 s** | 4 / 3 | `19,292` (**56.3%**) | 1,507 (0) | `$0.0383` | **4/4 identical** |
| **xAI Grok `grok-4.7-build-fast`** (`medium`, Grok OAuth) | **208** / 165 tok/s (`2.03 s`)* | **14/14** | **27.09 s** | 4 / 3 | `28,059` (**20.5%**) | 4,365 (1,904) | `$0.1473` *(plan)* | **4/4 identical** |

*\*On longer sustained Zig code-generation runs (`2.5k–3.1k` visible tokens, `8k–59k` total output including reasoning), `grok-4.7-build-fast` sustained **271–282 tok/s** visible decode (**160–202 tok/s** all-in including reasoning) with **0.95–1.15 s** first-delta TTFT across `low`/`medium`/`high` efforts. Live Grok OAuth also passed `hz attach` PNG vision (`1.47 s`), `--parallel-tools 4` (`3.17 s`, 4 tools in 1 turn, `76.5%` cached), `--fork` (`0.85 s`, `68.5%` cached), 2-stage pager compaction (`93.4%` cached, 7/7 identical traces), and host surfaces (`hz mcp-serve`, `hz serve`, `hz acp`, plus historical `0.0.2` `hz rpc` WarmSession `90.6%`/`82.7%` cached).*

### Historical Multi-Provider `0.0.1` Verification (`minidb` 4-Module / 14-Test Suite, Pager & Vision)

| Scenario & Provider / Model | Pass | Wall | Turns / Tools | Final Context (Prompt Reuse) | Output tok | Est. Cost |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| OpenAI OAuth `gpt-6.2-sol` (`medium` + `ultrafast`) — 14-test `minidb` | **14/14** | **7.26 s** | 4 / 3 | `3,833` (**73.5% cached**) | 628 | `$0.0172` |
| Cerebras `qwen-3.8-27b` (`high`, `--shell-mode persistent`) — 14-test `minidb` | **14/14** | **2.56 s** | 4 / 3 | `6,126` (**50.1% cached**) | 2,038 | `$0.0149` |
| Anthropic `claude-haiku-5-5` (`medium`) — 14-test `minidb` | **14/14** | **10.73 s** | 4 / 3 | `9,435` (**81.1% cached**) | 2,116 | `$0.0024` |
| Anthropic `claude-sonnet-5-5` (`medium`) — 14-test `minidb` | **14/14** | **10.73 s** | 4 / 3 | `7,014` (**80.7% cached**) | 1,078 | `$0.0303` |
| OpenAI OAuth `gpt-6.2-sol` (`low` + `ultrafast`) — Live 2-Stage Virtual Memory Pager | **Exact marker** | 15.86 s | 5 / 4 | `5,647` (**90.7% cached**) | 1,352 | `$0.0357` |
| OpenAI OAuth `gpt-6.2-sol` (`--persist ephemeral`, `hz attach` vision) | **Pass (`"blue"`)** | **2.88 s** | 2 / 1 | Immutable blob survived `rm swatch.png` | 37 | `$0.0025` |
| *Historical `0.0.1` only — cross-provider `--resume` (removed in `0.0.2` in favor of provider-bound sessions):* `gpt-6.2-sol` → `claude-sonnet-5-5` → Cerebras `qwen-3.8-27b` | **4/4** | **12.36 s** | 8 / 5 | 3-format switch (superseded by same-provider `--model` switching in `0.0.2`) | 1,921 | `$0.0391` |

### Earlier Controlled Live Delta vs. `4a483e4` (`ledger.py` 5-Test Task)

| Provider & Model | Run | Pass | Wall | Turns | Final Context (Prompt Reuse) | Output tok | Est. Cost |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| Cerebras `qwen-3.8-27b` (`--effort high`) | Baseline `4a483e4` | 5/5 | 1.81 s | 3 | `4,615` | 1,364 | `$0.00988` |
| Cerebras `qwen-3.8-27b` (`--effort high`) | **Native `handz`** | **5/5** | 2.89 s | 4 | **`3,180 / 131,072` (`64% cached`)** | **1,214** | `$0.01060` |
| OpenAI OAuth `gpt-6.2-sol` (`--effort medium --speed ultrafast`) | Baseline `4a483e4` | 5/5 | 9.45 s | 5 | `5,632` (`in=16,534`) | 898 | `$0.03232` |
| OpenAI OAuth `gpt-6.2-sol` (`--effort medium --speed ultrafast`) | **Native `handz`** | **5/5** | **4.72 s** | **3** | **`2,651 / 1,050,000` (`67% cached`)** (`in=5,361`) | **384** | **`$0.01116`** |
| Anthropic `claude-haiku-4-5` (`--effort low`) | **Native `handz`** | **5/5** | 9.38 s | 5 | `4,136 / 200,000` (`0% cached`) | — | `$0.01985` |
| OpenAI OAuth `gpt-6.2-sol` (`--persist ephemeral`, `hz attach` vision) | **Native `handz`** | **Pass (`"red"`)** | **2.18 s** | 2 | Immutable `.state/blobs/<sha256>.png` survived `rm swatch.png` | — | — |
