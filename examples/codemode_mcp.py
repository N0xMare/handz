#!/usr/bin/env python3
"""Zero-fork direct AF_UNIX CodeMode client talking to `hz mcp socket <server>`.

Instead of spawning a new `hz mcp call` subprocess for every tool call, this
script resolves the persistent `0600` AF_UNIX socket once via `hz mcp socket`
and multiplexes concurrent NDJSON requests straight over the Unix domain socket.

Usage:
  # 1. Register a persistent MCP server once:
  hz mcp add demo --persistent -- hz mcp-serve

  # 2. List tools over AF_UNIX (zero extra forks):
  python3 examples/codemode_mcp.py demo

  # 3. Fan out parallel tool calls over AF_UNIX:
  python3 examples/codemode_mcp.py demo slow_echo '{"v":1}' '{"v":2}' '{"v":3}'

  # Or talk directly to an already-warmed socket path:
  python3 examples/codemode_mcp.py --socket /path/to/server.sock --tool slow_echo '{"v":1}'
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any


def find_hz_binary() -> str:
    env_bin = os.environ.get("HZ_BIN")
    if env_bin:
        return env_bin
    on_path = shutil.which("hz")
    if on_path:
        return on_path
    local = Path(__file__).resolve().parents[1] / "zig-out" / "bin" / "hz"
    if local.is_file():
        return str(local)
    raise RuntimeError("Could not locate `hz` binary (set HZ_BIN or build with `zig build`).")


def resolve_mcp_socket(server_name: str, *, hz_bin: str | None = None, timeout_s: float = 30.0) -> str:
    """Warm the persistent AF_UNIX daemon for *server_name* and return its socket path."""
    exe = hz_bin or find_hz_binary()
    proc = subprocess.run(
        [exe, "mcp", "socket", server_name, "--timeout", str(timeout_s)],
        capture_output=True,
        text=True,
        timeout=timeout_s + 5.0,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"`hz mcp socket {server_name}` failed: {proc.stderr.strip()}")
    return proc.stdout.strip()


class McpSocketClient:
    """Direct zero-fork AF_UNIX NDJSON client for a handz MCP daemon socket."""

    def __init__(self, sock_path: str, timeout_s: float = 60.0) -> None:
        self.sock_path = sock_path
        self.timeout_s = timeout_s

    def _roundtrip(self, payload: dict[str, Any]) -> dict[str, Any]:
        wire = (json.dumps(payload) + "\n").encode("utf-8")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(self.timeout_s)
            sock.connect(self.sock_path)
            sock.sendall(wire)
            sock.shutdown(socket.SHUT_WR)
            chunks: list[bytes] = []
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                chunks.append(data)
        resp = json.loads(b"".join(chunks).decode("utf-8"))
        if "error" in resp:
            raise RuntimeError(f"MCP daemon error: {resp['error']}")
        return resp

    def ping(self) -> bool:
        return bool(self._roundtrip({"op": "ping"}).get("ok"))

    def list_tools(self) -> list[dict[str, Any]]:
        return list(self._roundtrip({"op": "tools", "timeout": self.timeout_s}).get("tools", []))

    def call_tool(self, tool: str, arguments: dict[str, Any] | None = None) -> dict[str, Any]:
        resp = self._roundtrip(
            {
                "op": "call",
                "tool": tool,
                "arguments": arguments or {},
                "timeout": self.timeout_s,
            }
        )
        return dict(resp.get("result", {}))

    def call_many(
        self,
        calls: list[tuple[str, dict[str, Any]]],
        *,
        max_workers: int = 8,
    ) -> list[dict[str, Any]]:
        """Execute multiple tool calls concurrently over the multiplexed AF_UNIX daemon."""
        if not calls:
            return []
        workers = max(1, min(max_workers, len(calls)))
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            futs = [pool.submit(self.call_tool, name, args) for name, args in calls]
            return [f.result() for f in futs]

    def stop(self) -> None:
        self._roundtrip({"op": "stop"})


def main() -> None:
    parser = argparse.ArgumentParser(description="Zero-fork AF_UNIX client for `hz mcp socket`")
    parser.add_argument("server", nargs="?", help="Configured MCP server name (via `hz mcp add`)")
    parser.add_argument("tool", nargs="?", help="Optional tool name to call")
    parser.add_argument("args_json", nargs="*", help="One or more JSON object payloads for parallel calls")
    parser.add_argument("--socket", dest="sock_path", help="Use an existing AF_UNIX socket path directly")
    parser.add_argument("--tool", dest="tool_flag", help="Tool name (alternative to positional)")
    parser.add_argument("--concurrency", type=int, default=8, help="Max concurrent AF_UNIX calls")
    parser.add_argument("--stop", action="store_true", help="Stop the persistent daemon before exiting")
    args = parser.parse_args()

    tool_name = args.tool_flag or args.tool
    if args.sock_path:
        sock_path = args.sock_path
        # If --socket was used without positional server, shift positional args cleanly.
        if args.server and tool_name is None:
            tool_name = args.server
        elif args.server and args.tool_flag:
            args.args_json = [args.server, *([args.tool] if args.tool else []), *args.args_json]
    else:
        if not args.server:
            parser.error("Provide SERVER name or --socket PATH")
        sock_path = resolve_mcp_socket(args.server)

    client = McpSocketClient(sock_path)
    assert client.ping(), f"MCP daemon at {sock_path} did not answer ping"

    if not tool_name:
        tools = client.list_tools()
        print(f"Socket: {sock_path} ({len(tools)} tools)")
        for t in tools:
            first_line = (t.get("description") or "").splitlines()[0] if t.get("description") else ""
            print(f"  - {t['name']}: {first_line}")
    else:
        raw_payloads = args.args_json or ["{}"]
        batch = [(tool_name, json.loads(raw)) for raw in raw_payloads]
        t0 = time.perf_counter()
        results = client.call_many(batch, max_workers=args.concurrency)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        for idx, res in enumerate(results):
            print(json.dumps({"index": idx, "tool": tool_name, "result": res}))
        print(
            f"# {len(results)} zero-fork AF_UNIX call(s) completed in {elapsed_ms:.1f} ms",
            file=sys.stderr,
        )

    if args.stop:
        client.stop()


if __name__ == "__main__":
    main()
