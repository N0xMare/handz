# `handz` User Guide

This guide covers installing and building `hz`, authenticating providers (cloud and local GPU), everyday CLI workflows & budget flags, honest cost metering, the 2-stage virtual memory pager, `hz attach` multimodal images, live `transcript.json` editing, host surfaces (`serve`, `acp`, `mcp-serve`, `mcp`), lifecycle hooks, cross-session SQLite FTS5 memory, and co-located `EnginePlugin` setups. For the execution threat model, host hardening, and vulnerability reporting, see **[SECURITY.md](../SECURITY.md)**.

---

## 1. Installing & Building `hz`

### Verified Installer (`install.sh`)

`install.sh` downloads the matching release tarball for macOS (`arm64`, `x86_64`) or Linux (`x86_64`, `aarch64`), verifies it fail-closed against `SHA256SUMS.txt`, and installs `hz` atomically into `~/.local/bin`:

```sh
# Latest release (Linux defaults to static binary; installs to ~/.local/bin)
curl -fsSL https://raw.githubusercontent.com/N0xMare/handz/main/install.sh | sh

# Linux dynamic glibc binary (pinned to glibc 2.28; required for --engine-plugin dlopen)
curl -fsSL https://raw.githubusercontent.com/N0xMare/handz/main/install.sh | sh -s -- --gnu

# Pin a version and custom install directory (env equivalents: HANDZ_VERSION, HANDZ_FLAVOR, HANDZ_INSTALL_DIR)
curl -fsSL https://raw.githubusercontent.com/N0xMare/handz/main/install.sh | sh -s -- --version v0.0.4 --dir /usr/local/bin
```

Pass `HANDZ_BASE_URL` to install from an air-gapped mirror serving release tarballs and `SHA256SUMS.txt` (requires `--version` / `HANDZ_VERSION`).

### Nix / NixOS (`flake.nix`)

Because `handz` has zero external Zig dependencies (`build.zig.zon`), the root `flake.nix` builds a pure, unwrapped native `hz` binary across `x86_64-linux`, `aarch64-linux`, and `aarch64-darwin` with a single `nixpkgs` input (using `pkgs.zig` `0.17.1` directly when available, or the pinned official `ziglang.org` `0.17.1` tarball otherwise; Intel macOS users on `nixpkgs-26.05-darwin` can also consume `overlays.default`):

```sh
# Run without installing or add to your Nix profile
nix run github:N0xMare/handz -- --version
nix profile add github:N0xMare/handz

# Enter contributor devShell (Zig 0.17.1, Python, Node 22, Wasmtime, shellcheck)
nix develop
```

In a NixOS or Home Manager flake, compose `overlays.default` (or `packages.${system}.default`) with `.override` to select any compile-time profile (pass `linkLibc = true` on NixOS for `--engine-plugin` `dlopen`, which automatically applies `autoPatchelfHook`):

```nix
# Example: minimal Claude-only CLI build in NixOS / Home Manager
(handz.packages.${system}.default.override {
  optimize = "ReleaseSmall";
  surfaces = "cli";
  providers = "anthropic";
  oauth = "claude";
})
```

On pure NixOS (no `/bin/bash`), `handz` automatically resolves symlinked `bash` from absolute `$PATH` entries and falls back to `/run/current-system/sw/bin/bash` before `/bin/sh`.

### Building from Source

Requires **Zig 0.17.1** (zero external dependencies).

```sh
# Recommended daily driver (maximum speed, stripped)
zig build -Doptimize=ReleaseFast
./zig-out/bin/hz --version

# Smallest full binary
zig build -Doptimize=ReleaseSmall

# Local GPU only (HTTP / AF_UNIX, no TLS, no OAuth, CLI only)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=chat -Dno-tls=true -Doauth=none

# Dedicated ACP editor binary (CLI + ACP only, no daemon/MCP)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli,acp

# Zero-network co-located GPU binary for dlopen EnginePlugin (Linux glibc)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=chat -Dno-net=true -Dlink-libc=true

# Zero-network air-gapped ACP editor binary with dlopen EnginePlugin
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli,acp -Dproviders=chat -Dno-net=true -Dlink-libc=true

# Zero-network local-GPU MCP subagent binary with dlopen EnginePlugin
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli,mcp-serve -Dproviders=chat -Dno-net=true -Dlink-libc=true
```

### Build Only What You Use

Strip unused providers, host surfaces, and OAuth flows at compile time via `-Dproviders=all|responses|anthropic|chat|none`, `-Dsurfaces=all|cli,...`, `-Doauth=all|chatgpt|grok|codex|claude|none`, `-Dno-tls=true`, and `-Dno-net=true`. ChatGPT/Grok/Codex OAuth auto-disable whenever `responses` or `net` is off; Claude OAuth auto-disables whenever `anthropic` or `net` is off:

| Profile | Build Command (`ReleaseSmall`) | Included Stack |
| --- | --- | --- |
| **Anthropic-only** | `zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=anthropic` | CLI + Anthropic Messages + TLS + Claude OAuth PKCE |
| **Claude-only** | `zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=anthropic -Doauth=claude` | CLI + Anthropic Messages + TLS + Claude OAuth PKCE |
| **ChatGPT-only** | `zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=responses -Doauth=chatgpt` | CLI + OpenAI Responses + TLS + ChatGPT OAuth PKCE |
| **Codex-only** | `zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=responses -Doauth=codex` | CLI + Codex Responses + TLS + Codex device-code OAuth |
| **Grok-only** | `zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=responses -Doauth=grok` | CLI + xAI Grok Responses + TLS + Grok device-code OAuth |
| **Local-GPU-only** | `zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=chat -Dno-tls=true -Doauth=none` | CLI + OpenAI Chat over HTTP/`AF_UNIX` (add `-Dno-net=true -Dlink-libc=true` for zero-network `EnginePlugin`) |

See [docs/benchmarks.md](benchmarks.md) for verified binary, library, and WASM sizes across all compile-time profiles.

---

## 2. Authentication & Providers

Environment variables are the fastest way to authenticate and always take precedence over saved credentials. You can also store credentials in `~/.handz/auth.json` (mode `0600`) via `hz login`, or isolate all state anywhere via `$HANDZ_HOME`.

### 1:1 Provider & Auth Lanes

`hz login <lane>`, `hz logout <lane>`, and `--provider <lane>` map 1-for-1: **company names** default to API-key auth, while **product names** default to their OAuth subscription lanes.

| Lane | Kind | Default Auth | Wire / Endpoint | Default Model |
| --- | --- | --- | --- | --- |
| `openai` | Company (API key) | `api_key` (`OPENAI_API_KEY`) | `openai-responses` (`https://api.openai.com/v1`) | `gpt-6.2-sol` |
| `xai` | Company (API key) | `api_key` (`XAI_API_KEY`) | `openai-responses` (`https://api.x.ai/v1`) | `grok-4.7-build-fast` |
| `anthropic` | Company (API key) | `api_key` (`ANTHROPIC_API_KEY`) | `anthropic` (`https://api.anthropic.com`) | `claude-opus-5-6` (`medium`) |
| `openrouter` | Company (API key) | `api_key` (`OPENROUTER_API_KEY`) | `openai-chat` (`https://openrouter.ai/api/v1`) | `anthropic/claude-opus-5.6` |
| `gemini` | Company (API key) | `api_key` (`GEMINI_API_KEY`) | `openai-chat` (`https://generativelanguage.googleapis.com/v1beta/openai`) | `gemini-4-neon` |
| `cerebras` | Company (API key) | `api_key` (`CEREBRAS_API_KEY`) | `openai-chat` (`https://api.cerebras.ai/v1`) | `qwen-3.8-27b` |
| `chatgpt` | Product (OAuth) | `chatgpt` (PKCE paste-URL) | `openai-responses` (`https://api.openai.com/v1`) | `gpt-6.2-sol` |
| `codex` | Product (OAuth) | `codex` (device code) | `openai-responses` (`https://chatgpt.com/backend-api/codex`) | `gpt-6.2-sol` |
| `grok` | Product (OAuth) | `grok` (RFC 8628 device code) | `openai-responses` (`https://cli-chat-proxy.grok.com/v1`) | `grok-4.7-build-fast` |
| `claude` | Product (OAuth) | `claude` (PKCE paste `code#state`) | `anthropic` (`https://api.anthropic.com`) | `claude-opus-5-6` (`medium`) |

### Environment Variables (Recommended First Step)

```sh
export OPENAI_API_KEY="sk-..."          # --provider openai     (default model: gpt-6.2-sol)
export ANTHROPIC_API_KEY="sk-ant-..."   # --provider anthropic  (default model: claude-opus-5-6, medium effort)
export XAI_API_KEY="xai-..."            # --provider xai        (default model: grok-4.7-build-fast)
export CEREBRAS_API_KEY="csk-..."       # --provider cerebras   (default model: qwen-3.8-27b)
export OPENROUTER_API_KEY="sk-or-..."   # --provider openrouter (default model: anthropic/claude-opus-5.6)
export GEMINI_API_KEY="..."             # --provider gemini     (default model: gemini-4-neon)
```

**Zero-config auto-detect & first-login default:** When `~/.handz/config.json` has no saved default provider and neither `--provider` nor `HANDZ_PROVIDER` is passed, having a single configured credential (one exported API key, one saved API key, or one OAuth login) automatically selects that provider and its default model. Your first successful `hz login` also saves that service as the default provider automatically (subsequent logins require `--default` to change an existing default).

Override defaults globally in `~/.handz/config.json` or per shell with `HANDZ_PROVIDER`, `HANDZ_MODEL`, `HANDZ_API_BASE`, `HANDZ_API_KEY_ENV`, `HANDZ_SHELL_MODE`, and `HANDZ_GROK_CLIENT_VERSION`.

### Saved Keys & OAuth (`hz login <service>`)

`hz login` and `hz logout` require an explicit service (running bare `hz login` or `hz logout` prints subcommand usage and exits `0`). When prompting for an API key on an interactive terminal, `hz login <service>` disables POSIX TTY echo so secrets are never printed to screen or scrollback, and writes `~/.handz/auth.json` atomically with `0600` permissions:

```sh
hz login chatgpt              # Sign in with ChatGPT OAuth 2.0 + PKCE paste-URL flow (https://api.openai.com/v1)
hz login codex                # Codex device-code OAuth (prints verification URL and one-time code)
hz login grok                 # Grok Premium / Ultra RFC 8628 device-code OAuth (https://auth.x.ai)
hz login claude               # Claude subscription PKCE paste-code OAuth (https://api.anthropic.com)
hz login openai               # Saves OPENAI_API_KEY     (--provider openai)
hz login xai                  # Saves XAI_API_KEY        (--provider xai)
hz login anthropic            # Saves ANTHROPIC_API_KEY  (--provider anthropic)
hz login cerebras             # Saves CEREBRAS_API_KEY   (--provider cerebras)
hz login openrouter           # Saves OPENROUTER_API_KEY (--provider openrouter)
hz login gemini               # Saves GEMINI_API_KEY     (--provider gemini)

hz login cerebras --default   # Save key AND switch default provider in ~/.handz/config.json
hz status                     # Grouped Default / OAuth / API Keys / Paths / Build overview (`hz status --help`)
hz logout chatgpt             # Sign out of ChatGPT OAuth (revokes refresh token)
hz logout codex               # Sign out of Codex OAuth (revokes refresh token)
hz logout grok                # Clear Grok OAuth session
hz logout claude              # Clear Claude OAuth session (`hz logout --all` clears every lane)
```

- **Unified remote ChatGPT OAuth (`hz login chatgpt`):** Sign in with ChatGPT against `https://api.openai.com/v1` (`--provider chatgpt`; `--provider openai` uses `OPENAI_API_KEY`). Works identically on laptops, SSH hosts, and containers with no local loopback port or browser-launch flags required. `hz login chatgpt` prints the authorize URL (`redirect_uri=http://127.0.0.1:1455/auth/callback`) on stdout; open it in any browser, sign in, and paste the redirected `http://127.0.0.1:1455/auth/callback?code=...&state=...&client_id=...` URL from your browser's address bar back into stdin (even if the browser shows a connection-refused page, the URL in the address bar has the code). ChatGPT tokens are separate from Codex.
- **Codex device-code OAuth (`hz login codex`):** Prints the Codex verification URL and one-time code, then polls until approved. Inference uses `POST https://chatgpt.com/backend-api/codex/responses` with the Codex Bearer token and `chatgpt-account-id`. Tokens live only in the isolated `codex` object of `~/.handz/auth.json` (never `~/.codex/auth.json`) and are never interchangeable with Sign in with ChatGPT tokens. Select with `--provider codex` (never falls back to `OPENAI_API_KEY`); `hz logout codex` revokes the refresh token remotely.
- **Grok device-code OAuth (`hz login grok`):** Requests a device code from `https://auth.x.ai`, prints the verification URL and user code, and polls until approved — keeping Grok credentials isolated in `~/.handz/auth.json` (never touching `~/.grok/auth.json`). Select with `--provider grok` (never falls back to `XAI_API_KEY`; use `--provider xai` for API-key billing).
- **Claude subscription OAuth (`hz login claude`):** Prints the Claude authorize URL; paste the returned `code#state` or callback URL (CSRF `state` is verified in constant time). Tokens live only in the isolated `claude` object of `~/.handz/auth.json` (never `~/.claude` or Claude Code Keychain). Select with `--provider claude` (never falls back to `ANTHROPIC_API_KEY`; use `--provider anthropic` for API-key billing). Inference keeps the handz prompt and tools, and adds the Claude Code Messages dialect in front of that prompt. `hz logout claude` clears the local tokens.
- **Origin pinning (`--auth auto|chatgpt|grok|codex|claude|api_key|none`):** Under `--auth auto`, OAuth tokens are strictly origin-pinned to their official `https://` endpoints (never sent to loopback), and explicit `--auth chatgpt|grok|codex|claude` (or `--provider chatgpt|grok|codex|claude`) fail closed on cross-provider, untrusted remote, or non-loopback plaintext URLs (permitting only the matching official origin or loopback mocks). Auto on `https://api.anthropic.com` prefers `ANTHROPIC_API_KEY` when present, otherwise a Claude login.
- **Grouped `hz status`:** Prints clean `Default:`, `OAuth:` (`chatgpt`, `grok`, `codex`, `claude`), `API Keys:`, `Paths:`, and `Build:` sections (exits `0` if at least one credential is active, `1` otherwise; run `hz status --help` for usage).

### Built-In Model Registry & Defaults

The OpenAI / ChatGPT / Codex lanes default to **`gpt-6.2-sol`** (`1,050,000` context window, tiered pricing above `272,000` tokens), the Anthropic / Claude lanes default to **`claude-opus-5-6`** (`medium` reasoning effort, `1,000,000` context window), and the xAI / Grok lanes (`--provider xai` / `--provider grok`) default to **`grok-4.7-build-fast`** (`high` reasoning effort, `256,000` context window). `handz`'s unified built-in `ModelSpec` registry (`src/core/meter.zig`) provides automatic context windows, tiered/flat cost metering, and 3-rule compaction thresholds for:

- **OpenAI:** `gpt-6.2-sol` (default), `gpt-6.3-astra`, `gpt-6.2-astra`, `gpt-6.1-sol`, `gpt-6.1-terra`, `gpt-6-{astra,sol,luna}`, `gpt-5.6-{sol,terra,luna}`, `gpt-5.4`, `gpt-5.2`, `gpt-5`, `gpt-5-mini`, `gpt-4.1`, `o3`, and `o4-mini`.
- **xAI Grok:** `grok-4.7-build-fast` (default, `256k` ctx, `200k` pricing cliff), `grok-4.7` (`256k` ctx, `200k` pricing cliff), `grok-4.6`, `grok-4.5`, and `grok-4` (`256k` ctx).
- **Anthropic:** `claude-opus-5-6` (default, `medium` effort), `claude-sonnet-5-6`, `claude-opus-5-5`, `claude-fable-5*`, `claude-opus-4-5..5-6`, `claude-sonnet-4-5..5-6`, and `claude-haiku-4-5`/`5-5` (with automatic dotted-slug normalization such as `anthropic/claude-sonnet-4.6`, `claude-opus-5.6`).
- **Gemini, Qwen & Open-Weight Cloud/Local:** `gemini-4-*`, `gemini-3.8-flash`, `gemini-3.1-pro-preview`, `gemini-2.5-*`, `qwen4-max`, `qwen4-35b-a3b` (`262,144` ctx), `qwen3.8-{max,flash}`, `qwen-3.8-27b` (`131,072` ctx on `cerebras.ai`), `gpt-oss-120b`, `deepseek-*`, `kimi-*`, `glm-*`, `minimax-*`, `mistral-large-4`, and `devstral-2512`.

For unlisted or custom-hosted models, pass `--context-window N` or configure custom `"pricing"` in `~/.handz/config.json`.

### Provider Usage Examples

```sh
# Product OAuth lanes (require matching `hz login <lane>`)
hz -p "audit error handling" --provider chatgpt
hz -p "fix failing tests" --provider codex
hz -p "fix failing tests" --provider grok
hz -p "audit error handling" --provider claude
# Override x-grok-client-version header (default: 1.0.106) if xAI raises its minimum CLI version:
HANDZ_GROK_CLIENT_VERSION=1.0.199 hz -p "fix failing tests" --provider grok

# Company API-key lanes (use matching `*_API_KEY` env var or `hz login <lane>`)
hz -p "audit error handling" --provider openai --model gpt-6.2-sol --effort medium --speed ultrafast
hz -p "fix failing tests" --provider xai
hz -p "add unit tests" --provider anthropic --model claude-opus-5-6 --effort high
hz -p "fix failing tests" --provider cerebras --effort xhigh
hz -p "fix failing tests" --provider cerebras --model gpt-oss-120b --effort medium --max-tokens 8192

# Self-hosted OpenAI-compatible servers (qwengine, SGLang, llama-server, vLLM) — no login needed
hz -p "refactor parser" \
  --provider openai-chat \
  --model qwen4-35b-a3b \
  --api-base http://127.0.0.1:8004/v1 \
  --auth none \
  --context-window 131072 \
  --shell-mode persistent

# Same over native AF_UNIX socket (zero TCP loopback overhead)
hz -p "refactor parser" \
  --provider openai-chat \
  --model qwen4-35b-a3b \
  --api-base unix:///tmp/qwengine.sock \
  --auth none \
  --shell-mode persistent
```

---

## 3. Everyday CLI Workflows

Running a task always uses `-p "TASK"` (or `--prompt "TASK"`, or `-p -` to read from stdin). On an interactive terminal (TTY stderr), live scrollback progress streams to stderr while the final answer goes to stdout; when stderr is not a TTY (pipes, scripts, CI), live scrollback progress chatter is suppressed while fatal errors still go to stderr, final answers still go to stdout, and `--json` NDJSON output is unchanged.

```sh
# Run a task with `-p` / `--prompt` and explicit turn & cost budgets
hz -p "find and fix the race condition in worker.py"
hz --prompt "summarize test failures" --max-turns 15 --max-cost 0.50
git diff | hz -p - --json
hz help

# Session continuation, resuming, same-provider model switching, and forking
hz -c -p "now add regression tests"
hz --resume <id-prefix> -p "continue"
hz --resume <id-prefix> --model gpt-6.2-sol -p "continue with a stronger model"  # Same-provider model switch
hz --resume <id-prefix> --fork -p "try an alternative approach"
hz sessions list
hz sessions rm <id>

# Attach an image to the active session (also called by the agent via bash)
hz attach screenshot.png                        # Uses $HANDZ_SESSION inside a run
hz attach screenshot.png --session /path/to/dir # Explicit target session directory

# Inspect & verify isolated content-addressed call traces
hz trace <id>
hz trace <id> --request 3
hz trace <id> --verify
```

### Key Runtime Flags

| Flag | Values | When to Use |
| --- | --- | --- |
| `-p`, `--prompt` | `TASK` or `-` | Required to run a task (`-p -` reads the task prompt from stdin). |
| `--shell-mode` | `fast` (default), `login`, `persistent` | `fast` runs `bash --norc --noprofile -c` fronted by Tier-1 NOFORK (`~39 µs`) and direct `$PATH` spawn (safe with `--parallel-tools`); `login` runs `bash -lc`; `persistent` keeps a warm GNU Bash co-process preserving cwd/env and emitting `[exit N, X.Xs, cwd=/path]` when cwd changes. |
| `--parallel-tools` | `1..8` | Runs multi-call turns concurrently in deterministic `call_id` order (active in `fast` / `login` modes). |
| `--persist` | `durable` (default), `fast`, `ephemeral` | `durable` writes full `transcript.json`, `log/journal.jsonl`, `log/outputs/`, and `calltrace` with turn-boundary `fsync`, final flush / `auth.json` / switched `config.json` `F_FULLFSYNC` on macOS (falling back to `fsync` on Linux/`ENOTSUP`), and final log `fdatasync`; `fast` skips `fsync`/`F_FULLFSYNC` while staying `SIGKILL`-safe via atomic temp-file rename; `ephemeral` omits `transcript.json` editing instructions, writes nothing under `~/.handz`, still supports `hz attach`, and deletes its private `/tmp/hz-ephemeral-*` dir on exit/signal. |
| `--effort` | `off`, `low`, `medium`, `high`, `xhigh`, `max` | Mapped automatically to vendor-native reasoning fields. |
| `--max-tokens` | positive integer | Caps per-turn output tokens (`max_completion_tokens` / `max_tokens` / `max_output_tokens`). |
| `--max-turns` | positive integer | Caps turns per run (displayed in the turn meter as `turn X/N` or `turn X (Y/N this run)` on resumed sessions). |
| `--max-cost` | positive USD float | Caps total metered session spend in USD (displayed as `$X.XX/$Y.YY` in the turn meter). Fails cleanly on unmetered runs (OAuth, local inference, `ultrafast`/`scale`) unless `"pricing"` is configured. |
| `--bash-timeout` | `1..86400` (default `120`) | Sets the default `bash` tool timeout in seconds and advertises it in the `bash` tool schema. |
| `--context-window` | positive integer | Overrides the model's context window (tokens) for both the turn meter and automatic compaction trigger (useful for self-hosted local models). |
| `--compaction` | `auto` (default), `mask_only`, `summarize`, `off` | Controls the 2-stage virtual memory pager (see Section 4). |
| `--compaction-threshold` | positive integer | Overrides the automatic 3-rule compaction trigger threshold (tokens). |
| `--raw-output` | flag | Preserves raw ANSI escape codes and `\r` progress bytes in tool output (binary guard and 25%/75% truncation still apply). |
| `--ws` | `auto` (default), `on`, `off` | Controls OpenAI Responses WebSocket transport (use `--ws off` to disable; `auto` falls back to HTTP SSE on 404). |
| `--no-project-instructions` | flag | Skips loading `AGENTS.md` and project skills. |
| `--json` | flag | Emits newline-delimited JSON events (`session`, `model_call`, `text`, `reasoning`, `tool_start`, `tool_end`, `context_edit`, `retry`, `transport_fallback`, `compaction_start`, `compaction`, `compaction_failed`, `result`). |

### Strict CLI Validation

`hz` validates CLI arguments strictly: running a task requires `-p` / `--prompt` (bare positional arguments such as `hz "task"` or `hz foo` fail closed with exit code **`2`**; `hz help` prints top-level usage and exits `0`). Unknown options, missing or out-of-range option values, invalid enum values, and unexpected positional arguments also fail closed immediately with exit code **`2`**. Prompts starting with `-` work directly after `-p`, and subcommands like `hz attach` accept `--` to terminate option parsing:

```sh
hz --max-turns 10 -p "- check why negative flags failed"
hz attach -- -weird-screenshot.png
```

### Resuming Sessions & Same-Provider `--model` Switching

Each session is bound to one wire provider (`openai-responses`, `anthropic`, or `openai-chat`). Passing a different `--provider` alongside `--resume`, `-c`, or `--session` fails closed without modifying disk state — start a new session to use another provider.

Switching `--model` on the **same provider** (or switching endpoints within `openai-chat`, such as `--provider cerebras` or `--api-base`) works seamlessly: `handz` re-resolves the model's context window and compaction thresholds (including `compaction.model_overrides`) and automatically strips incompatible reasoning items. The system prompt is unified and invariant across headless (`hz -p`) and interactive/daemon/MCP drivers, so resuming a headless session interactively (or vice versa) never mutates the system prompt or invalidates the prefix KV cache. Combine with `--fork` to keep the original session untouched.

### Signals & Nested `hz -p` Composition

- **Clean `SIGINT` / `SIGTERM` cancellation:** Pressing `Ctrl-C` (`SIGINT`) or sending `SIGTERM` triggers async-signal-safe cancellation (`130` / `143` exit code), sends `SIGTERM` → `300 ms` grace → `SIGKILL` to the active `bash` process group (`-pgid`) so zero orphan grandchildren survive, and cleans up `/tmp/hz-ephemeral-*` directories.
- **Recursion guard for nested subagents:** An agent can safely delegate subtasks via `hz -p "..."` inside `bash`. `handz` automatically propagates `HANDZ_DEPTH` into child shells and refuses to start once `HANDZ_DEPTH >= HANDZ_MAX_DEPTH` (default `3`, configurable `1..16`, failing closed with exit code `2`).

---

## 4. Context Management, Virtual Memory Pager & Live `transcript.json`

Each durable session lives in `~/.handz/sessions/<id>/` with `config.json`, `session.json`, `prompt.md`, `transcript.json`, `log/journal.jsonl`, `log/outputs/tNNN_cK.txt`, `log/result.md`, `.state/meta.json`, `.state/blobs/<sha256>.<ext>`, and sibling call traces in `~/.handz/trace/<id>/`.

- **Budget-aware turn meter with `% cached`:** After each turn, `handz` appends a single factual meter line, e.g.:
  ```text
  [harness] turn 18/20 | context 18,240 / 131,072 (94% cached) | total in 52,100 out 2,140 | $0.06/$1.00 | 0.4 min
  ```
  Endpoints that report cache telemetry show exact per-turn cache hit percentages (including `(0% cached)` when a real prefix bust happens); endpoints without cache telemetry omit the `(% cached)` tag.
- **2-Stage Virtual Memory Pager (`--compaction auto`, on by default):**
  - *Automatic 3-rule trigger:* Derives a sensible trigger per model from `min(context_window, pricing_cliff)`, a flat-pricing mega-context soft cap (`400k` Claude / Gemini-4, `256k` catch-all), and headroom (`max(min(reserve_tokens, ceiling/4), ceiling/10)`): **`244,800`** on OpenAI GPT-5.6/6.x, **`360,000`** on flat 1M Claude/Gemini-4, **`83,616`** on Claude Haiku 5.5 (100k 5× cliff), **`114,688`** on Cerebras 131k, and automatically scales down to `24,576` / `12,288` on 32k / 16k local models.
  - *Stage 1 (Zero-LLM Observation Masking):* Replaces old large tool outputs (`>= 1,000` chars outside the hot tail) with 1-line lossless pointers (`[output evicted from context; N chars — full output: <session>/log/outputs/tNNN_cK.txt]`), costing zero LLM tokens and preserving folded `[harness]` notes on `openai-chat`.
  - *Stage 2 (Pointer-Backed Compaction Fallback):* In `auto` mode, fires only if masked context still exceeds 75% of the trigger (or on provider overflow). Embeds a pointer footer to immutable `log/journal.jsonl` and `log/outputs/` so the agent can retrieve exact earlier details via `rg`/`sed`.
  - Override per run with `--compaction mask_only|summarize|off` or `--compaction-threshold N`, or configure defaults / per-model rules in `~/.handz/config.json`:
    ```json
    {
      "compaction": {
        "mode": "auto",
        "reserve_tokens": 16384,
        "keep_recent_tokens": 20000,
        "mask_min_chars": 1000
      }
    }
    ```
- **Tool output hygiene:** Every `bash` result runs through a binary/non-UTF-8 guard → bounded ANSI strip → bare `\r` progress collapse → 25% head / 75% tail line-aligned truncation (`24,000` chars default). Raw untouched bytes are always preserved in `log/outputs/tNNN_cK.txt`. Pass `--raw-output` to keep raw ANSI/`\r` bytes.
- **Immutable image attachments (`hz attach <path>`):** Agents run `hz attach chart.png` via `bash` to inspect PNG, JPEG, GIF, or WEBP images (max 4 MB). `handz` validates magic bytes, stores a content-addressed `0600` copy in `.state/blobs/<sha256>.<ext>`, and delivers it on the next turn across all 3 providers (cached in `WireCache`). Deleting or overwriting the source file never busts the KV cache; works in `--persist ephemeral` mode too.
- **Live `transcript.json` editing:** Both you and the agent (via `bash`) can edit `transcript.json` between or during turns (keep in mind that editing earlier items invalidates prefix KV caching from that point forward). `handz` checks `FileStatSig` (O(1) stat) and SHA-256 before each model call, adopts valid edits, logs the diff in `calltrace`, and automatically rolls back to `transcript.last_good.json` if an edit causes a provider rejection.
- **Project instructions & custom pricing:** `handz` loads `AGENTS.md` (walking upward to git root, never reading `CLAUDE.md`) and strips `<context>...</context>` from Turn 0 `log/journal.jsonl`. Override cost metering in `config.json` via `"pricing": {"input": 0.35, "cached_input": 0.35, "output": 0.75}` (USD per 1M tokens — `"pricing_per_million"` is an alias, and optional `"cache_write"`, `"long"`, and `"long_above"` fields are supported) or legacy raw per-token `"pricing_per_token"`.

### Honest Cost Metering

`handz` reports USD cost only when it can be measured honestly — never fabricating `$0.00` or guessing subscription/custom-tier rates:

- **Unmetered lanes (`"cost_usd": null`):** OAuth subscriptions (`chatgpt`, `grok`, `codex`, `claude`) and local inference (`127.0.0.1`, `localhost`, `::1`, `0.0.0.0`, `unix://`, `--engine-plugin`) are unmetered by default (`"cost_usd": null` in JSON/status/meta; `$` omitted from the turn meter and CLI footer).
- **Direct API-key cloud metering:** Calls authenticated by API key on the five official `https://` cloud endpoints (`api.openai.com`, `api.anthropic.com`, `api.x.ai`, `api.cerebras.ai`, `generativelanguage.googleapis.com`) use built-in rates multiplied by the server-echoed billing tier/speed (`1×` standard/`default`, `2×` Anthropic `fast` / OpenAI `priority`, `0.5×` OpenAI `flex`, and unmetered / `"cost_usd": null` for `ultrafast`, `scale`, Anthropic `batch`, any unrecognized tier, or omitted `usage`). Custom remote gateways (e.g., OpenRouter) are metered whenever they return server-reported cost (`usage.reported_cost_usd`).
- **`--max-cost` enforcement:** Checked before every model call (including compaction continuations). Fails fast before Call 1 on provably unmetered lanes (OAuth, local inference, unpriced models on official hosts, recovered transcripts missing valid `.state/meta.json`) without erasing known historical spend, and halts after Call 1 if a remote gateway omits reported cost or echoes an unmetered tier — unless explicit `"pricing"` is configured in `~/.handz/config.json`.

---

## 5. Host Surfaces

> **Security note:** Both `hz serve` and `hz mcp-serve --http` enforce `MAX_CONCURRENT_CONNS = 64` (returning `503 Service Unavailable` when saturated), `30 s` receive timeouts, a loopback `Host`/`Origin` CSRF and DNS-rebinding `403` guard on unauthenticated loopback TCP binds, and fail closed with exit code **`2`** if bound to a non-loopback `--host` without `--token <SECRET>` (unless `--allow-unauthenticated` is explicitly passed). See [SECURITY.md](../SECURITY.md) for the full threat model and recommended sandboxing.

### Multi-Session Daemon (`hz serve`)

```sh
# Local AF_UNIX daemon (0600 permissions — recommended locally)
hz serve --socket ~/.handz/daemon.sock

# Loopback HTTP+SSE daemon with constant-time SHA-256 bearer token auth
hz serve --host 127.0.0.1 --port 8765 --token "$HZ_TOKEN"

# Non-loopback bind REQUIRES --token (or explicit --allow-unauthenticated on trusted networks)
hz serve --host 0.0.0.0 --port 8765 --token "$HZ_TOKEN"
```

Endpoints: `GET /health` (unauthenticated liveness probe), `POST /sessions`, `GET /sessions`, `GET /sessions/<id>`, `POST /sessions/<id>/turns` (`{"text": "...", "model": ..., "effort": ..., "speed": ..., "service_tier": ..., "max_turns": ..., "max_cost": ..., "max_output_tokens": ..., "bash_timeout_s": ..., "compaction": ..., "stream": ...}`), `PATCH/PUT /sessions/<id>/config`, `GET /sessions/<id>/events` (SSE), `POST /sessions/<id>/steer`, `POST /sessions/<id>/cancel`, `GET /sessions/<id>/transcript`.

- **Bounded SSE event window:** Each managed session retains up to **`4,096`** recent events in memory (`MAX_SESSION_EVENTS`). Subscribers can resume via `?since=<seq>` (or the `Last-Event-ID` header); if the requested sequence predates the oldest retained event, `hz serve` first emits an `event: history_truncated` SSE frame (`data: {"dropped_through":<N>,"next_seq":<N+1>}`) before streaming from the oldest retained sequence.
- **Warm session reuse & safe `AF_UNIX` sockets:** `hz serve` lazily attaches a stat-gated `WarmSession` to each managed session (keeping `harness.Session` / `WireCache`, HTTP/WS keep-alive, and `PersistentShell` warm across turns with a `5 min` idle TTL, invalidated cleanly on external disk edits or `PATCH/PUT /sessions/<id>/config`). `--socket` uses `BoundUnixListener` to acquire an exclusive `0600` `<socket>.lock` lifetime lock before unlinking stale paths (failing closed if a live daemon owns the path) and verifies the bound `(dev, ino)` before unlinking on shutdown.

### Editor Integration (`hz acp`)

Point Zed, Neovim, JetBrains, or Toad at `hz acp` as an Agent Client Protocol (JSON-RPC 2.0 over stdio) agent — zero custom TUI/GUI code required. For local co-located GPUs (including zero-network `-Dno-net=true -Dsurfaces=cli,acp -Dlink-libc=true` builds), pass `--engine-plugin <path>` (and optional `--engine-config <json>`) to load one shared in-process `EnginePlugin` reused across all ACP sessions and turns without re-`dlopen`ing:

```sh
hz acp --engine-plugin /path/to/libqwengine_hz.so --engine-config '{"ctx":131072,"greedy":true}'
```

### Agent-to-Agent Delegation (`hz mcp-serve`)

```sh
hz mcp-serve                                            # Stdio MCP server (16 MiB bounded NDJSON)
hz mcp-serve --engine-plugin /path/to/libqwengine_hz.so --engine-config '{"ctx":131072,"greedy":true}'
hz mcp-serve --http 127.0.0.1:8766                      # Loopback Streamable HTTP MCP server
hz mcp-serve --http 0.0.0.0:8766 --token "$HZ_TOKEN"    # Non-loopback HTTP (requires --token or --allow-unauthenticated)
```

Exposes `hz_run`, `hz_start`, `hz_status`, `hz_steer`, and `hz_cancel`:

- **In-process local-GPU MCP subagent (`--engine-plugin`):** `hz mcp-serve` supports `--engine-plugin <path> [--engine-config <json>]` in both stdio mode (including zero-network `-Dno-net=true -Dsurfaces=cli,mcp-serve -Dlink-libc=true` builds) and `--http` Streamable HTTP mode, loading one shared in-process `SharedEngine` reused across `hz_run` and `hz_start` calls without upstream provider HTTP overhead.
- **Runtime override schema fields:** Alongside `task`, `cwd`, `model`, `provider`, `api_base`, `effort`, `shell_mode`, `session_id`, `auth`, `api_key_env`, `stream`, `steerable`, and `no_project_instructions`, both `hz_run` and `hz_start` accept `speed` (`standard|fast|ultrafast`), `service_tier` (`default|flex|priority|ultrafast|scale`), `max_turns`, `max_cost`, `parallel_tools` (`1..8`), `compaction` (`auto|mask_only|summarize|off`), `persist_mode` (`durable|fast|ephemeral`), `ws_mode` (`auto|on|off`), `max_output_tokens`, and `bash_timeout_s`.
- **Compact `hz_status`, live usage & warm pooling:** By default, `hz_status` returns compact progress including live incremental `usage` counters (`turns`, `model_calls`, `tool_calls`, `input_tokens`, `cached_tokens`, `cache_write_tokens`, `output_tokens`, `reasoning_tokens`, nullable `cost_usd`) and `last_event` (the latest event object or `null`), omitting `recent_events` to keep polling responses small. Pass `"include_events": true` to return both `last_event` and the full `recent_events` array. Resumed `session_id` calls share a bounded exclusive-lease `WarmPool` (up to `16` warm `WarmSession`s, `10 min` idle TTL) to keep `harness.Session` / `WireCache` and connections hot without concurrent collisions.
- **HTTP hardening:** When `--token <SECRET>` is set, all HTTP endpoints except `GET /health` require `Authorization: Bearer <SECRET>` (constant-time SHA-256 comparison). Unauthenticated loopback HTTP binds enforce the `Host`/`Origin` `403` guard against DNS rebinding and cross-origin browser requests; non-loopback HTTP binds without `--token` fail closed with exit code `2` unless `--allow-unauthenticated` is passed.

### Lean MCP Client & CodeMode Bridge (`hz mcp`)

```sh
hz mcp add docs -- /path/to/mcp-server
hz mcp list
hz mcp tools docs
hz mcp call docs search '{"query": "wire cache"}'

# Start a warm 0600 AF_UNIX multiplexed daemon for zero-fork CodeMode scripts
SOCK=$(hz mcp socket docs)
printf '{"tool":"search","args":{"query":"a"}}\n{"tool":"search","args":{"query":"b"}}\n' \
  | hz mcp batch docs --concurrency 8
```

---

## 6. Lifecycle Hooks, Cross-Session Memory & Co-Located `EnginePlugin`

### System-1 Lifecycle Hooks (`~/.handz/config.json`)

Hooks support shell commands or zero-fork HTTP / `AF_UNIX` JSON sidecars (`on_session_start`, `pre_turn`, `pre_bash`, `post_bash`, `post_turn`). Both `on_session_start` and `post_turn` payloads include `session_dir`, `journal_path`, and `outputs_dir` (nullable in `ephemeral` mode) alongside `session` and `cwd` (plus `status`, `turn`, and `summary` on `post_turn`). See [examples/sys1_router.py](../examples/sys1_router.py) for a complete runnable `AF_UNIX` sidecar.

Start the sidecar (`python3 examples/sys1_router.py /tmp/hz-sys1.sock`) and wire it into `~/.handz/config.json`:

```json
{
  "hooks": {
    "pre_turn":  [{ "url": "unix:///tmp/hz-sys1.sock:/route",  "timeout_ms": 1000 }],
    "pre_bash":  [{ "url": "unix:///tmp/hz-sys1.sock:/guard",  "timeout_ms": 1000, "on_error": "block" }],
    "post_bash": [{ "url": "unix:///tmp/hz-sys1.sock:/triage", "timeout_ms": 1000 }],
    "post_turn": [{ "url": "unix:///tmp/hz-sys1.sock:/verify", "timeout_ms": 1000 }]
  }
}
```

### Cross-Session SQLite FTS5 Memory (`examples/sqlite-memory-hook/`)

Keep immutable raw logs (`log/journal.jsonl` + `log/outputs/tNNN_cK.txt`) as your source of truth and search across sessions at query time via SQLite FTS5 BM25 — zero dependencies, zero lossy write-time memory extraction. Wire `examples/sqlite-memory-hook/index_memory.py` into `~/.handz/config.json`:

```json
{
  "hooks": {
    "post_turn": [
      {
        "command": "python3 /path/to/handz/examples/sqlite-memory-hook/index_memory.py",
        "timeout_s": 10
      }
    ]
  }
}
```

```sh
# Incrementally backfill existing sessions and search with BM25 snippets
python3 examples/sqlite-memory-hook/index_memory.py --backfill
python3 examples/sqlite-memory-hook/index_memory.py --query "compaction OR overflow" --limit 10
```

See [examples/sqlite-memory-hook/README.md](../examples/sqlite-memory-hook/README.md) for direct `sqlite3 -readonly` queries and an optional `AGENTS.md` one-liner.

### Zero-HTTP Co-Located GPU Inference (`--engine-plugin`)

Load a C-ABI `hz_engine_*` shared library directly in-process (zero HTTP/TCP to the GPU). `hz_engine_generate` uses a per-item `GenerateParams` ABI (`request_id`, `session_id_ptr`/`session_id_len`, `prompt_ptr`/`prompt_len`/`prompt_sha256[32]`, `items_ptr`/`item_count` of `WireItem{json_ptr, json_len, sha256[32]}`, and `stable_prefix_count` directly from `BuiltRequest`) with per-request `hz_engine_cancel(handle, request_id)` and optional `hz_engine_max_concurrent` / `hz_engine_session_end`, enabling O(delta) incremental tokenization and O(1) KV prefix reuse without full-body JSON re-serialization:

```sh
# Standalone zero-network CLI invocation
hz -p "fix the failing tests" --json --model qwen4-35b-a3b --shell-mode persistent \
  --engine-plugin /path/to/libqwengine_hz.so \
  --engine-config '{"ctx":131072,"greedy":true}'

# Share one in-process VRAM model across many concurrent daemon sessions
hz serve --socket /tmp/hz-gpu.sock \
  --engine-plugin /path/to/libqwengine_hz.so \
  --engine-config '{"ctx":131072,"greedy":true}'

# Share one in-process VRAM model across ACP editor sessions/turns (zero HTTP)
hz acp \
  --engine-plugin /path/to/libqwengine_hz.so \
  --engine-config '{"ctx":131072,"greedy":true}'

# Share one in-process VRAM model across MCP subagent delegations (stdio, including -Dno-net=true, or --http)
hz mcp-serve \
  --engine-plugin /path/to/libqwengine_hz.so \
  --engine-config '{"ctx":131072,"greedy":true}'
```
