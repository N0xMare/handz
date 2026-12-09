#!/usr/bin/env python3
"""Runtime & syntax smoke tests for all Python examples in `examples/`.

Exercises:
  1. Python syntax compilation (`py_compile`) for all Python example scripts.
  2. `examples/sqlite-memory-hook/index_memory.py`: CLI `--backfill` (idempotent),
     `--query` with `--cwd` filter, and stdin `post_turn` hook mode.
  3. `examples/sys1_router.py`: live AF_UNIX HTTP/1.1 sidecar (`/health`, `/route`
     fast + smart escalation, `/guard` block/rewrite/allow, `/triage`, `/verify`).
  4. `examples/codemode_mcp.py`: real end-to-end runtime smoke against `hz mcp add`
     + persistent `hz mcp socket` AF_UNIX daemon (tool listing + parallel tool calls + `--stop`).

Build prerequisite for test 4:
  zig build -Doptimize=ReleaseSmall   (or set HZ_BIN=/path/to/hz)
"""
from __future__ import annotations

import http.client
import json
import os
import py_compile
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]
EXAMPLES_DIR = REPO_ROOT / "examples"
INDEX_MEMORY = EXAMPLES_DIR / "sqlite-memory-hook" / "index_memory.py"
SYS1_ROUTER = EXAMPLES_DIR / "sys1_router.py"
CODEMODE_MCP = EXAMPLES_DIR / "codemode_mcp.py"

ASYNC_MCP_SERVER_PY = r"""
import asyncio, json, sys

async def handle(line):
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method", "")
    if method == "initialize":
        resp = {
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "protocolVersion": "2025-06-18",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "smoke-cm", "version": "1.0"},
            },
        }
    elif method == "notifications/initialized":
        return
    elif method == "tools/list":
        resp = {
            "jsonrpc": "2.0",
            "id": mid,
            "result": {
                "tools": [
                    {
                        "name": "slow_echo",
                        "description": "Echoes v after 40ms",
                        "inputSchema": {"type": "object"},
                    }
                ]
            },
        }
    elif method == "tools/call":
        args = (msg.get("params") or {}).get("arguments") or {}
        await asyncio.sleep(0.04)
        resp = {
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"content": [{"type": "text", "text": f"cm:{args.get('v')}"}]},
        }
    else:
        resp = {"jsonrpc": "2.0", "id": mid, "result": {}}
    sys.stdout.write(json.dumps(resp) + "\n")
    sys.stdout.flush()

async def main():
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    protocol = asyncio.StreamReaderProtocol(reader)
    await loop.connect_read_pipe(lambda: protocol, sys.stdin)
    tasks = set()
    while True:
        raw = await reader.readline()
        if not raw:
            break
        line = raw.decode("utf-8").strip()
        if not line:
            continue
        t = asyncio.create_task(handle(line))
        tasks.add(t)
        t.add_done_callback(tasks.discard)
    if tasks:
        await asyncio.gather(*tasks)

asyncio.run(main())
"""


def find_hz_bin() -> Path:
    env_bin = os.environ.get("HZ_BIN")
    if env_bin:
        return Path(env_bin)
    return REPO_ROOT / "zig-out" / "bin" / "hz"


def test_python_examples_syntax() -> None:
    print("  [1/4] Python examples syntax check (py_compile) ...", flush=True)
    for script in (CODEMODE_MCP, SYS1_ROUTER, INDEX_MEMORY):
        assert script.is_file(), f"missing example script: {script}"
        py_compile.compile(str(script), doraise=True)


def test_sqlite_memory_hook_cli() -> None:
    print("  [2/4] examples/sqlite-memory-hook/index_memory.py backfill, query & hook smoke ...", flush=True)
    with tempfile.TemporaryDirectory(prefix="hz-ex-mem-") as td:
        root = Path(td)
        sess = root / "sessions" / "20261208-000000-ci0001"
        (sess / "log" / "outputs").mkdir(parents=True)
        (sess / "session.json").write_text(json.dumps({"cwd": "/tmp/ci-proj"}), encoding="utf-8")
        (sess / "log" / "outputs" / "t001_c1.txt").write_text("CI_FTS5_NEEDLE_777\n", encoding="utf-8")
        (sess / "log" / "journal.jsonl").write_text(
            json.dumps({"turn": 0, "ts": 1700000000.0, "kind": "user", "text": "check ci backfill"}) + "\n"
            + json.dumps(
                {
                    "turn": 1,
                    "ts": 1700000001.0,
                    "kind": "tool_result",
                    "tool": "bash",
                    "output": "t001_c1.txt",
                    "exit_code": 0,
                }
            )
            + "\n",
            encoding="utf-8",
        )
        db = root / "memory.db"

        r1 = subprocess.run(
            [sys.executable, str(INDEX_MEMORY), "--backfill", str(root / "sessions"), "--db", str(db)],
            capture_output=True,
            text=True,
            check=True,
            timeout=20,
        )
        assert "+2 event(s)" in r1.stdout, r1.stdout

        r2 = subprocess.run(
            [sys.executable, str(INDEX_MEMORY), "--backfill", str(root / "sessions"), "--db", str(db)],
            capture_output=True,
            text=True,
            check=True,
            timeout=20,
        )
        assert "+0 event(s)" in r2.stdout, r2.stdout

        rq = subprocess.run(
            [
                sys.executable,
                str(INDEX_MEMORY),
                "--query",
                "CI_FTS5_NEEDLE_777",
                "--cwd",
                "ci-proj",
                "--db",
                str(db),
            ],
            capture_output=True,
            text=True,
            check=True,
            timeout=20,
        )
        assert "20261208-000000-ci0001" in rq.stdout and "CI_FTS5_NEEDLE_777" in rq.stdout, rq.stdout

        # Append one assistant entry and exercise stdin `post_turn` hook mode.
        with open(sess / "log" / "journal.jsonl", "a", encoding="utf-8") as fh:
            fh.write(
                json.dumps(
                    {
                        "turn": 2,
                        "ts": 1700000002.0,
                        "kind": "assistant",
                        "text": "HOOK_MODE_MARKER_991",
                    }
                )
                + "\n"
            )
        hook_payload = json.dumps(
            {
                "event": "post_turn",
                "session": "20261208-000000-ci0001",
                "session_dir": str(sess),
                "journal_path": str(sess / "log" / "journal.jsonl"),
                "outputs_dir": str(sess / "log" / "outputs"),
                "cwd": "/tmp/ci-proj",
            }
        )
        rh = subprocess.run(
            [sys.executable, str(INDEX_MEMORY), "--db", str(db)],
            input=hook_payload,
            capture_output=True,
            text=True,
            check=True,
            timeout=20,
        )
        assert rh.returncode == 0
        rq2 = subprocess.run(
            [sys.executable, str(INDEX_MEMORY), "--query", "HOOK_MODE_MARKER_991", "--db", str(db)],
            capture_output=True,
            text=True,
            check=True,
            timeout=20,
        )
        assert "HOOK_MODE_MARKER_991" in rq2.stdout, rq2.stdout


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = 5.0) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def request_unix_json(sock_path: Path, method: str, path: str, body: dict[str, Any] | None = None) -> tuple[int, dict[str, Any]]:
    conn = UnixHTTPConnection(str(sock_path), timeout=5.0)
    try:
        headers = {"Connection": "close"}
        raw = None
        if body is not None:
            raw = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
            headers["Content-Length"] = str(len(raw))
        conn.request(method, path, body=raw, headers=headers)
        resp = conn.getresponse()
        data = json.loads(resp.read().decode("utf-8"))
        return resp.status, data
    finally:
        conn.close()


def test_sys1_router_af_unix() -> None:
    print("  [3/4] examples/sys1_router.py AF_UNIX sidecar smoke ...", flush=True)
    with tempfile.TemporaryDirectory(prefix="hz-sys1-", dir="/tmp") as td:
        sock_path = Path(td) / "sys1.sock"
        proc = subprocess.Popen(
            [
                sys.executable,
                str(SYS1_ROUTER),
                str(sock_path),
                "--fast-model",
                "gpt-fast-ci",
                "--smart-model",
                "gpt-smart-ci",
                "--quiet",
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    out, err = proc.communicate(timeout=2)
                    raise RuntimeError(f"sys1_router exited early ({proc.returncode}): {err}\n{out}")
                if sock_path.exists():
                    try:
                        st, data = request_unix_json(sock_path, "GET", "/health")
                        if st == 200 and data.get("ok") is True:
                            break
                    except OSError:
                        pass
                time.sleep(0.05)
            else:
                raise RuntimeError(f"sys1_router socket not ready at {sock_path}")

            st, health = request_unix_json(sock_path, "GET", "/health")
            assert st == 200 and health == {"ok": True}, (st, health)

            st, route_fast = request_unix_json(sock_path, "POST", "/route", {"turn": 1, "context_tokens": 1000})
            assert st == 200 and route_fast.get("action") == "proceed" and route_fast.get("model") == "gpt-fast-ci", (
                st,
                route_fast,
            )

            st, route_smart = request_unix_json(
                sock_path,
                "POST",
                "/route",
                {"turn": 2, "context_tokens": 90000, "last_tool_exit": 1},
            )
            assert st == 200 and route_smart.get("action") == "proceed" and route_smart.get("model") == "gpt-smart-ci", (
                st,
                route_smart,
            )

            st, guard_block = request_unix_json(sock_path, "POST", "/guard", {"command": "rm -rf /"})
            assert st == 200 and guard_block.get("decision") == "block", (st, guard_block)

            st, guard_rewrite = request_unix_json(sock_path, "POST", "/guard", {"command": "git status"})
            assert (
                st == 200
                and guard_rewrite.get("decision") == "rewrite"
                and "--no-pager" in str(guard_rewrite.get("command", ""))
            ), (st, guard_rewrite)

            st, guard_allow = request_unix_json(sock_path, "POST", "/guard", {"command": "echo ok"})
            assert st == 200 and guard_allow.get("decision") == "allow", (st, guard_allow)

            st, triage_replace = request_unix_json(
                sock_path,
                "POST",
                "/triage",
                {"exit_code": 0, "output_chars": 25000, "output_head": "HEAD", "output_tail": "TAIL"},
            )
            assert st == 200 and triage_replace.get("action") == "replace", (st, triage_replace)

            st, triage_keep = request_unix_json(sock_path, "POST", "/triage", {"exit_code": 0, "output_chars": 40})
            assert st == 200 and triage_keep.get("action") == "keep", (st, triage_keep)

            st, verify_cont = request_unix_json(sock_path, "POST", "/verify", {"status": "done", "summary": "", "turn": 1})
            assert st == 200 and verify_cont.get("action") == "continue", (st, verify_cont)

            st, verify_done = request_unix_json(
                sock_path,
                "POST",
                "/verify",
                {"status": "done", "summary": "All checks passed.", "turn": 2},
            )
            assert st == 200 and verify_done.get("action") == "done", (st, verify_done)
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)


def test_codemode_mcp_runtime() -> None:
    print("  [4/4] examples/codemode_mcp.py AF_UNIX runtime smoke ...", flush=True)
    hz_bin = find_hz_bin()
    if not hz_bin.is_file():
        raise FileNotFoundError(f"Missing hz binary at {hz_bin}; build with `zig build` or set HZ_BIN")

    with tempfile.TemporaryDirectory(prefix="hz-ex-cm-", dir="/tmp") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        home.mkdir()
        work.mkdir()

        srv_script = root / "async_mcp.py"
        srv_script.write_text(ASYNC_MCP_SERVER_PY, encoding="utf-8")

        env = os.environ.copy()
        env["HANDZ_HOME"] = str(home)
        env["HZ_BIN"] = str(hz_bin)

        r_add = subprocess.run(
            [str(hz_bin), "mcp", "add", "demo_cm", "--persistent", "--", sys.executable, str(srv_script)],
            cwd=str(work),
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        assert r_add.returncode == 0, f"hz mcp add failed: {r_add.stderr}\n{r_add.stdout}"

        sock_path: str | None = None
        try:
            # 1. Tool listing via server name (warms AF_UNIX socket via `hz mcp socket`)
            r_list = subprocess.run(
                [sys.executable, str(CODEMODE_MCP), "demo_cm"],
                cwd=str(work),
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            assert r_list.returncode == 0, f"codemode_mcp list failed: {r_list.stderr}\n{r_list.stdout}"
            assert "slow_echo" in r_list.stdout, f"expected slow_echo in tool list:\n{r_list.stdout}"
            for line in r_list.stdout.splitlines():
                if line.startswith("Socket: "):
                    sock_path = line[len("Socket: ") :].split(" (", 1)[0].strip()
                    break
            assert sock_path and os.path.exists(sock_path), f"could not parse socket path from:\n{r_list.stdout}"

            # 2. Parallel tool calls directly via `--socket` + `--tool` + `--stop`
            r_calls = subprocess.run(
                [
                    sys.executable,
                    str(CODEMODE_MCP),
                    "--socket",
                    sock_path,
                    "--tool",
                    "slow_echo",
                    '{"v":1}',
                    '{"v":2}',
                    '{"v":3}',
                    "--stop",
                ],
                cwd=str(work),
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            assert r_calls.returncode == 0, f"codemode_mcp calls failed: {r_calls.stderr}\n{r_calls.stdout}"
            rows = [json.loads(line) for line in r_calls.stdout.splitlines() if line.strip()]
            assert len(rows) == 3, f"expected 3 call results, got {rows}"
            texts = [row["result"]["content"][0]["text"] for row in rows]
            assert texts == ["cm:1", "cm:2", "cm:3"], f"unexpected codemode results: {texts}"
            sock_path = None  # already stopped via --stop
        finally:
            if sock_path and os.path.exists(sock_path):
                try:
                    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                        s.settimeout(2.0)
                        s.connect(sock_path)
                        s.sendall(b'{"op":"stop"}\n')
                        s.shutdown(socket.SHUT_WR)
                        s.recv(1024)
                except OSError:
                    pass


def main() -> int:
    t0 = time.perf_counter()
    print("Running handz Python examples smoke suite ...", flush=True)
    test_python_examples_syntax()
    test_sqlite_memory_hook_cli()
    test_sys1_router_af_unix()
    test_codemode_mcp_runtime()
    print(f"ALL PYTHON EXAMPLES SMOKE TESTS PASSED in {time.perf_counter() - t0:.2f}s!", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
