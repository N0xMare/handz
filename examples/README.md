# `handz` Examples

Five self-contained, zero-dependency demos showing how to embed, extend, or compose `handz` across C11, freestanding WebAssembly, `AF_UNIX` lifecycle hooks, zero-fork MCP CodeMode scripting, and raw-log cross-session SQLite FTS5 memory.

| Example | Language | Demonstrates |
| --- | --- | --- |
| [c_embed.c](c_embed.c) | C11 | Embedding `libhandz` (`include/handz.h`) directly in C via the sans-IO `hz_step` / `hz_feed_*` state machine. |
| [wasm_host.mjs](wasm_host.mjs) | Node.js (zero npm deps) | Instantiating freestanding `handz.wasm` with `{}` host imports and driving a session purely over WASM linear memory. |
| [sys1_router.py](sys1_router.py) | Python stdlib | Zero-fork `AF_UNIX` HTTP/1.1 "System-1" sidecar handling all 4 lifecycle hooks (`pre_turn`, `pre_bash`, `post_bash`, `post_turn`). |
| [codemode_mcp.py](codemode_mcp.py) | Python stdlib | Resolving a warm `0600` `AF_UNIX` MCP daemon once via `hz mcp socket` and multiplexing concurrent NDJSON tool calls with zero subprocess forks. |
| [sqlite-memory-hook/](sqlite-memory-hook/README.md) | Python stdlib (`sqlite3` FTS5) | External raw-log memory indexer & BM25 searcher ([index_memory.py](sqlite-memory-hook/index_memory.py)) inspired by Hatchery's *"The Bitter Lesson for Agent Memory"*. Consumes `session_dir`, `journal_path`, and `outputs_dir` from the `post_turn` hook payload to incrementally tail `log/journal.jsonl` + `log/outputs/tNNN_cK.txt` into `~/.handz/memory.db`, with `--backfill` and `--query` CLI modes. |

## Running the Examples

Run from the repository root:

```sh
# 1. C11 static embedding
zig build clib -Doptimize=ReleaseSmall
cc -std=c11 -Wall -Wextra -Iinclude examples/c_embed.c zig-out/lib/libhandz.a -lpthread -lm -o /tmp/c_embed
/tmp/c_embed

# 2. Freestanding WebAssembly host (Node.js)
zig build wasm -Doptimize=ReleaseSmall
node examples/wasm_host.mjs

# 3. AF_UNIX System-1 hook sidecar (wire socket into ~/.handz/config.json per docstring)
python3 examples/sys1_router.py /tmp/hz-sys1.sock

# 4. Zero-fork CodeMode MCP client
zig build -Doptimize=ReleaseFast
./zig-out/bin/hz mcp add demo --persistent -- ./zig-out/bin/hz mcp-serve
python3 examples/codemode_mcp.py demo

# 5. Cross-session SQLite FTS5 memory hook (wire into ~/.handz/config.json `hooks.post_turn`)
python3 examples/sqlite-memory-hook/index_memory.py --backfill
python3 examples/sqlite-memory-hook/index_memory.py --query "compaction OR overflow" --limit 10
```

### `post_turn` Hook Payload for Raw-Log Indexers

Both `on_session_start` and `post_turn` hooks receive `session`, `session_dir`, `journal_path`, `outputs_dir` (nullable under `--persist ephemeral`), and `cwd` (plus `status`, `turn`, and `summary` on `post_turn`). See [sqlite-memory-hook/README.md](sqlite-memory-hook/README.md) for `~/.handz/config.json` wiring, direct `sqlite3 -readonly` BM25 queries, and an optional `AGENTS.md` one-liner.
