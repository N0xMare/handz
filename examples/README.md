# `handz` Examples

Four self-contained, zero-dependency demos showing how to embed or compose `handz` across C11, freestanding WebAssembly, `AF_UNIX` lifecycle hooks, and zero-fork MCP CodeMode scripting.

| Example | Language | Demonstrates |
| --- | --- | --- |
| [c_embed.c](c_embed.c) | C11 | Embedding `libhandz` (`include/handz.h`) directly in C via the sans-IO `hz_step` / `hz_feed_*` state machine. |
| [wasm_host.mjs](wasm_host.mjs) | Node.js (zero npm deps) | Instantiating freestanding `handz.wasm` with `{}` host imports and driving a session purely over WASM linear memory. |
| [sys1_router.py](sys1_router.py) | Python stdlib | Zero-fork `AF_UNIX` HTTP/1.1 "System-1" sidecar handling all 4 lifecycle hooks (`pre_turn`, `pre_bash`, `post_bash`, `post_turn`). |
| [codemode_mcp.py](codemode_mcp.py) | Python stdlib | Resolving a warm `0600` `AF_UNIX` MCP daemon once via `hz mcp socket` and multiplexing concurrent NDJSON tool calls with zero subprocess forks. |

## Running the Examples

Run from the repository root:

```sh
# 1. C11 static embedding
zig build clib -Doptimize=ReleaseSmall
cc -std=c11 -Wall -Wextra -Iinclude examples/c_embed.c zig-out/lib/libhandz.a -lpthread -o /tmp/c_embed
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
```
