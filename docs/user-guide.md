# `handz` User Guide

This guide covers building `hz`, authenticating providers (cloud and local GPU), everyday CLI workflows, live `transcript.json` editing, host surfaces (`serve`, `acp`, `mcp-serve`, `mcp`, `rpc`), lifecycle hooks, and co-located `EnginePlugin` setups.

---

## 1. Building `hz`

Requires **Zig 0.17.1** (zero external dependencies).

```sh
# Recommended daily driver (maximum speed, stripped)
zig build -Doptimize=ReleaseFast
./zig-out/bin/hz --version

# Smallest full binary
zig build -Doptimize=ReleaseSmall

# Local GPU only (HTTP / AF_UNIX, no TLS, no OAuth, CLI only — ~825 KiB)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=chat -Dno-tls=true -Dno-oauth=true

# Dedicated ACP editor binary (CLI + ACP only, no daemon/MCP)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli,acp

# Zero-network co-located GPU binary for dlopen EnginePlugin (~726 KiB on Linux glibc)
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli -Dproviders=chat -Dno-net=true -Dlink-libc=true

# Zero-network air-gapped ACP/RPC editor/orchestrator binary with dlopen EnginePlugin
zig build -Doptimize=ReleaseSmall -Dsurfaces=cli,acp,rpc -Dproviders=chat -Dno-net=true -Dlink-libc=true
```

---

## 2. Authentication & Providers

All credentials are stored in `~/.handz/auth.json` (mode `0600`). Environment variables always take precedence over saved keys, and you can isolate state anywhere via `$HANDZ_HOME`.

### Built-In Cloud Providers

```sh
hz login                      # ChatGPT / Codex OAuth 2.0 + PKCE (default)
hz login openai               # Saves OPENAI_API_KEY     (openai-responses)
hz login anthropic            # Saves ANTHROPIC_API_KEY  (anthropic)
hz login cerebras             # Saves CEREBRAS_API_KEY   (openai-chat -> api.cerebras.ai)
hz login openrouter           # Saves OPENROUTER_API_KEY (openai-chat -> openrouter.ai)
hz login gemini               # Saves GEMINI_API_KEY     (openai-chat -> generativelanguage.googleapis.com)

hz login cerebras --default   # Save key AND set Cerebras as default provider
hz status                     # Inspect active credentials and default provider
hz logout cerebras            # Remove saved key
```

### Provider Usage Examples

```sh
# Cerebras wafer-scale inference (default: qwen-3.8-27b; also supports gpt-oss-120b)
hz -p "fix failing tests" --provider cerebras --effort xhigh
hz -p "fix failing tests" --provider cerebras --model gpt-oss-120b --effort medium --max-tokens 8192

# OpenAI Responses (default --ws auto uses persistent WebSocket with HTTP SSE fallback)
hz -p "audit error handling" --provider openai --model gpt-6.2-sol --effort medium --speed ultrafast

# Anthropic Messages API
hz -p "add unit tests" --provider anthropic --model claude-opus-5-5 --effort high

# Self-hosted OpenAI-compatible servers (qwengine, SGLang, llama-server, vLLM) — no login needed
hz -p "refactor parser" \
  --provider openai-chat \
  --model qwen4-35b-a3b \
  --api-base http://127.0.0.1:8004/v1 \
  --auth none \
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

```sh
# Scrollback interactive-style output (streams progress to stderr, final answer to stdout)
hz "find and fix the race condition in worker.py"

# Headless / pipeable mode
hz -p "summarize test failures"
git diff | hz -p - --json

# Session continuation, resuming, and forking
hz -c "now add regression tests"
hz --resume <id-prefix> "continue"
hz --resume <id-prefix> --fork "try an alternative approach"
hz sessions list
hz sessions rm <id>

# Inspect & verify isolated content-addressed call traces
hz trace <id>
hz trace <id> --request 3
hz trace <id> --verify
```

### Key Runtime Flags

| Flag | Values | When to Use |
| --- | --- | --- |
| `--shell-mode` | `login` (default), `fast`, `persistent` | Use `persistent` for fastest sequential bash + Tier-1 NOFORK (`~39 µs`); use `fast` with `--parallel-tools 4` for concurrent stateless bash calls. |
| `--parallel-tools` | `1..8` | Runs multi-call turns concurrently in deterministic `call_id` order (active in `fast` / `login` modes). |
| `--persist` | `durable` (default), `fast`, `ephemeral` | `durable` writes full `transcript.json` + journal + calltrace; `ephemeral` runs 100% in-memory for maximum batch throughput. |
| `--effort` | `off`, `low`, `medium`, `high`, `xhigh`, `max` | Mapped automatically to vendor-native reasoning fields. |
| `--max-tokens` | positive integer | Caps per-turn output tokens (`max_completion_tokens` on Cerebras / OpenAI reasoning models; useful for tight TPM buckets). |
| `--ws` / `--no-ws` | `auto` (default), `on`, `off` | Controls OpenAI Responses WebSocket transport (falls back to HTTP SSE on 404). |
| `--no-project-instructions` | flag | Skips loading `AGENTS.md` and project skills. |
| `--json` | flag | Emits newline-delimited JSON events (`text`, `reasoning`, `tool_start`, `tool_end`, `retry`, `result`). |

---

## 4. Context Management & Live `transcript.json` Editing

Each durable session lives in `~/.handz/sessions/<id>/` with `config.json`, `transcript.json`, `events.jsonl`, and sibling trace logs in `~/.handz/trace/<id>/`:

- **Live transcript editing:** Both you and the agent (via `bash`) can edit `transcript.json` directly between or during turns. `handz` checks `FileStatSig` ($O(1)$ stat) and SHA-256 before each model call, adopts valid edits, logs the diff in `calltrace`, and automatically rolls back to `transcript.last_good.json` if an edit causes a provider rejection.
- **Project instructions:** `handz` loads `AGENTS.md` (walking upward to git root) and never reads `CLAUDE.md`.
- **Optional rolling compaction:** Off by default; enable in `~/.handz/config.json` or session `config.json` via `"compaction": {"enabled": true, "reserve_tokens": 16000}`.
- **Custom pricing override:** Override cost metering per session in `config.json` via `"pricing": {"input": 0.35, "cached_input": 0.35, "output": 0.75}` (USD per 1M tokens).

---

## 5. Host Surfaces

### Multi-Session Daemon (`hz serve`)

```sh
# Local AF_UNIX daemon (0600 permissions)
hz serve --socket ~/.handz/daemon.sock

# Loopback HTTP+SSE daemon with bearer token auth
hz serve --host 127.0.0.1 --port 8765 --token "$HZ_TOKEN"
```

Endpoints: `GET /health`, `POST /sessions`, `GET /sessions`, `GET /sessions/<id>`, `POST /sessions/<id>/turns` (`{"text": "..."}`), `PATCH /sessions/<id>/config`, `GET /sessions/<id>/events` (SSE), `POST /sessions/<id>/steer`, `POST /sessions/<id>/cancel`, `GET /sessions/<id>/transcript`.

### Editor Integration (`hz acp`)

Point Zed, Neovim, JetBrains, or Toad at `hz acp` as an Agent Client Protocol (JSON-RPC 2.0 over stdio) agent — zero custom TUI/GUI code required.

### Agent-to-Agent Delegation (`hz mcp-serve`)

```sh
hz mcp-serve                        # Stdio MCP server
hz mcp-serve --http 127.0.0.1:8766  # Streamable HTTP MCP server
```

Exposes `hz_run`, `hz_start`, `hz_status`, `hz_steer`, and `hz_cancel`.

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

### Stdio NDJSON RPC (`hz rpc`)

Send newline-delimited JSON commands (`ping`, `create`, `configure`, `submit`, `steer`, `cancel`, `status`, `shutdown`) on stdin and stream structured events on stdout.

---

## 6. Lifecycle Hooks & Co-Located `EnginePlugin`

### System-1 Lifecycle Hooks (`~/.handz/config.json`)

Hooks support shell commands or zero-fork HTTP / `AF_UNIX` JSON sidecars (`on_session_start`, `pre_turn`, `pre_bash`, `post_bash`, `post_turn`). See [examples/sys1_router.py](../examples/sys1_router.py) for a complete runnable `AF_UNIX` sidecar.

```json
{
  "hooks": {
    "pre_turn": [{ "url": "unix:///tmp/sys1.sock:/pre_turn", "timeout_s": 5 }],
    "post_bash": [{ "url": "unix:///tmp/sys1.sock:/post_bash", "timeout_s": 5 }]
  }
}
```

### Zero-HTTP Co-Located GPU Inference (`--engine-plugin`)

Load a C-ABI `hz_engine_*` shared library directly in-process (zero HTTP/TCP to the GPU):

```sh
# Standalone zero-network CLI invocation
hz --json --model qwen4-35b-a3b --shell-mode persistent \
  --engine-plugin /path/to/libqwengine_hz.so \
  --engine-config '{"ctx":131072,"greedy":true}' \
  "fix the failing tests"

# Share one in-process VRAM model across many concurrent sessions
hz serve --socket /tmp/hz-gpu.sock \
  --engine-plugin /path/to/libqwengine_hz.so \
  --engine-config '{"ctx":131072,"greedy":true}'
```
