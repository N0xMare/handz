#!/usr/bin/env python3
"""Comprehensive end-to-end verification & performance proof across all 5 handz seams:
  1. Seam 1: O(1) per-turn I/O (100-turn growing-transcript benchmark: durable vs fast vs ephemeral)
  2. Seam 2: PersistentShell microbenchmark (n=50) + state persistence + --parallel-tools 4 concurrency
  3. Seam 3: Composable CodeMode MCP (hz mcp socket + hz mcp batch --concurrency 8 + 0-fork AF_UNIX script)
  4. Seam 4: Live AF_UNIX System-1 decision sidecar (pre_turn/pre_bash/post_bash/post_turn + hz serve overrides)
  5. Seam 5: Real dlopen EnginePlugin (libmock_engine_plugin.dylib streaming, bash tool, ephemeral, & cancel)
"""

import concurrent.futures
import http.client
import http.server
import json
import os
import pathlib
import re
import signal
import socket
import socketserver
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]
HZ = ROOT / "zig-out" / "bin" / "hz"
PLUGIN_EXT = ".dylib" if sys.platform == "darwin" else ".so"
MOCK_PLUGIN = ROOT / "zig-out" / "test-plugins" / f"libmock_engine_plugin{PLUGIN_EXT}"


def base_env(home: pathlib.Path, extra: dict | None = None) -> dict[str, str]:
    env = os.environ.copy()
    env["HANDZ_HOME"] = str(home)
    if extra:
        env.update(extra)
    return env


def run_hz(
    args: list[str],
    *,
    env: dict[str, str],
    cwd: pathlib.Path,
    stdin_text: str | None = None,
    timeout: int = 60,
    hz_bin: pathlib.Path | None = None,
):
    return subprocess.run(
        [str(hz_bin or HZ), *args],
        cwd=str(cwd),
        env=env,
        input=stdin_text,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def is_static_elf(path: pathlib.Path) -> bool:
    """Returns True if `path` is a statically linked 64-bit ELF executable (no PT_INTERP)."""
    try:
        data = path.read_bytes()
    except OSError:
        return False
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2:
        return False
    endian = "<" if data[5] == 1 else ">"
    (e_phoff,) = struct.unpack_from(f"{endian}Q", data, 32)
    e_phentsize, e_phnum = struct.unpack_from(f"{endian}HH", data, 54)
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        if off + 4 > len(data):
            break
        (p_type,) = struct.unpack_from(f"{endian}I", data, off)
        if p_type == 3:  # PT_INTERP
            return False
    return True


def resolve_plugin_hz() -> pathlib.Path:
    env_bin = os.environ.get("HZ_PLUGIN_BIN")
    if env_bin:
        return pathlib.Path(env_bin)
    if sys.platform.startswith("linux"):
        arch_dir = "linux-aarch64-gnu" if os.uname().machine in ("aarch64", "arm64") else "linux-x86_64-gnu"
        gnu_bin = ROOT / "zig-out" / arch_dir / "hz"
        if gnu_bin.exists():
            return gnu_bin
    return HZ


class ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class UnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def start_chat_mock(handler_fn):
    """Starts a local OpenAI Chat Completions mock HTTP server."""
    state = {"calls": []}

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        disable_nagle_algorithm = True

        def log_message(self, fmt, *args):
            pass

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            body = json.loads(raw.decode("utf-8"))
            idx = len(state["calls"])
            state["calls"].append({"path": self.path, "headers": dict(self.headers), "body": body})
            resp_obj = handler_fn(idx, body)
            payload = json.dumps(resp_obj).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Connection", "keep-alive")
            self.end_headers()
            self.wfile.write(payload)

    srv = ThreadedHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv, f"http://127.0.0.1:{port}/v1", state


def chat_tool_reply(calls: list[tuple[str, str]]):
    return {
        "id": "chatcmpl-mock",
        "object": "chat.completion",
        "model": "mock-fast",
        "choices": [{
            "index": 0,
            "finish_reason": "tool_calls",
            "message": {
                "role": "assistant",
                "content": "",
                "tool_calls": [
                    {
                        "id": cid,
                        "type": "function",
                        "function": {"name": "bash", "arguments": json.dumps({"command": cmd})},
                    }
                    for cid, cmd in calls
                ],
            },
        }],
        "usage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120},
    }


def chat_final_reply(text: str):
    return {
        "id": "chatcmpl-mock",
        "object": "chat.completion",
        "model": "mock-fast",
        "choices": [{
            "index": 0,
            "finish_reason": "stop",
            "message": {"role": "assistant", "content": text},
        }],
        "usage": {"prompt_tokens": 100, "completion_tokens": 10, "total_tokens": 110},
    }


# ---------------------------------------------------------------------------
# Seam 1: 100-Turn Growing-Transcript Benchmark (durable vs fast vs ephemeral)
# ---------------------------------------------------------------------------
def test_seam1_100_turn_io():
    print("\n[1/5] Seam 1: 100-turn growing-transcript benchmark (durable vs fast vs ephemeral)...", flush=True)
    results = {}
    with tempfile.TemporaryDirectory(prefix="hz-seam1-") as td:
        root = pathlib.Path(td)
        # Generate ~4 KiB per tool turn -> ~450-500 KiB transcript.json by turn 100
        blob_line = "X" * 200
        payload_cmd = f"printf '%s\\n' '{blob_line}' '{blob_line}' '{blob_line}' '{blob_line}' '{blob_line}' '{blob_line}' '{blob_line}' '{blob_line}' '{blob_line}' '{blob_line}'"

        for mode in ("durable", "fast", "ephemeral"):
            n_turns = 100
            srv, base_url, state = start_chat_mock(
                lambda idx, body, n=n_turns: (
                    chat_tool_reply([(f"c_{idx}", payload_cmd)]) if idx < n - 1 else chat_final_reply("100 turns ok")
                )
            )
            try:
                home = root / f"home_{mode}"
                work = root / f"work_{mode}"
                home.mkdir()
                work.mkdir()
                t0 = time.perf_counter()
                res = run_hz(
                    [
                        "-p", "run 100 turns",
                        "--provider", "openai-chat",
                        "--api-base", base_url,
                        "--model", "mock-fast",
                        "--auth", "none",
                        "--no-stream",
                        "--shell-mode", "persistent",
                        "--persist", mode,
                    ],
                    env=base_env(home),
                    cwd=work,
                    timeout=90,
                )
                elapsed_s = time.perf_counter() - t0
                assert res.returncode == 0, f"{mode} failed: {res.stderr}\n{res.stdout}"
                assert "100 turns ok" in res.stdout, f"{mode} missing final reply: {res.stdout}"
                assert len(state["calls"]) == n_turns, f"expected {n_turns} calls, got {len(state['calls'])}"

                tr_size = 0
                if mode == "ephemeral":
                    sessions_exists = (home / "sessions").exists() and any((home / "sessions").iterdir())
                    trace_exists = (home / "trace").exists() and any((home / "trace").iterdir())
                    assert not sessions_exists, f"ephemeral created session files: {list((home/'sessions').rglob('*'))}"
                    assert not trace_exists, f"ephemeral created trace files: {list((home/'trace').rglob('*'))}"
                else:
                    tr_files = list((home / "sessions").rglob("transcript.json"))
                    assert len(tr_files) == 1
                    tr_size = tr_files[0].stat().st_size
                    assert tr_size > 200_000, f"expected >200 KiB transcript, got {tr_size}"

                ms_per_turn = (elapsed_s * 1000.0) / n_turns
                results[mode] = {"total_ms": round(elapsed_s * 1000, 1), "ms_per_turn": round(ms_per_turn, 2), "transcript_kb": round(tr_size / 1024, 1)}
                print(f"    persist={mode:9s} | 100 turns total={elapsed_s*1000:7.1f}ms ({ms_per_turn:5.2f} ms/turn) | transcript={tr_size/1024:5.1f} KiB", flush=True)
            finally:
                srv.shutdown()
                srv.server_close()

    assert results["ephemeral"]["total_ms"] < results["durable"]["total_ms"] + 500
    return results


# ---------------------------------------------------------------------------
# Seam 2: PersistentShell Microbenchmark (n=50) + State + --parallel-tools 4
# ---------------------------------------------------------------------------
def test_seam2_persistent_shell_and_parallel():
    print("\n[2/5] Seam 2: PersistentShell (n=50, state persistence) & --parallel-tools 4...", flush=True)
    metrics = {}
    with tempfile.TemporaryDirectory(prefix="hz-seam2-") as td:
        root = pathlib.Path(td)

        # A. 50-turn shell benchmark: fast vs persistent
        for smode in ("fast", "persistent"):
            captured_c0_result = {"content": ""}

            def make_handler(mode_name, cap):
                def handler(idx, body):
                    if idx == 0:
                        return chat_tool_reply([("c0", "export HZ_STATE_TOKEN=persisted_99 && mkdir -p sub && cd sub && pwd")])
                    if idx == 1:
                        c0_msgs = [
                            m for m in body["messages"]
                            if m.get("role") == "tool" and m.get("tool_call_id") == "c0"
                        ]
                        if c0_msgs:
                            cap["content"] = c0_msgs[-1].get("content", "")
                    if idx < 49:
                        return chat_tool_reply([(f"c{idx}", "v=ok; echo $v")])
                    if idx == 49:
                        return chat_tool_reply([("c49", 'echo "VAL=$HZ_STATE_TOKEN DIR=$(basename "$PWD")"')])
                    # Check last tool output on final turn (messages[-1] is the [harness] status line!)
                    tool_msgs = [m for m in body["messages"] if m.get("role") == "tool"]
                    last_msg = tool_msgs[-1]["content"] if tool_msgs else ""
                    return chat_final_reply(f"LAST={last_msg.splitlines()[0]}")
                return handler

            srv, base_url, _ = start_chat_mock(make_handler(smode, captured_c0_result))
            try:
                home = root / f"home_{smode}"
                work = root / f"work_{smode}"
                home.mkdir()
                work.mkdir()
                t0 = time.perf_counter()
                res = run_hz(
                    [
                        "-p", "shell bench",
                        "--provider", "openai-chat",
                        "--api-base", base_url,
                        "--model", "mock-fast",
                        "--auth", "none",
                        "--no-stream",
                        "--persist", "ephemeral",
                        "--shell-mode", smode,
                    ],
                    env=base_env(home),
                    cwd=work,
                    timeout=60,
                )
                elapsed_ms = (time.perf_counter() - t0) * 1000.0
                assert res.returncode == 0, f"{smode} failed: {res.stderr}"
                c0_wire = captured_c0_result["content"]
                if smode == "persistent":
                    assert "VAL=persisted_99 DIR=sub" in res.stdout, f"persistent shell lost state: {res.stdout}"
                    assert re.search(r"\[exit 0, [0-9.]+s, cwd=/[^\]]+/sub\]", c0_wire), (
                        f"persistent shell wire tool result after `cd sub` missing `[exit 0, ...s, cwd=/.../sub]` footer: {c0_wire!r}"
                    )
                else:
                    assert "VAL= " in res.stdout or "VAL= DIR=" in res.stdout, f"fast shell unexpectedly persisted: {res.stdout}"
                    assert ", cwd=/" not in c0_wire, f"fast shell unexpectedly emitted persistent cwd footer: {c0_wire!r}"
                metrics[f"shell_{smode}_50_ms"] = round(elapsed_ms, 1)
                metrics[f"shell_{smode}_ms_per_cmd"] = round(elapsed_ms / 50.0, 2)
                print(f"    shell-mode={smode:10s} | 50 cmds total={elapsed_ms:6.1f}ms ({elapsed_ms/50.0:5.2f} ms/cmd incl. HTTP+harness)", flush=True)
            finally:
                srv.shutdown()
                srv.server_close()

        assert metrics["shell_persistent_50_ms"] < metrics["shell_fast_50_ms"], (
            f"expected persistent shell faster than fast shell: {metrics}"
        )

        # B. --parallel-tools 4 vs 1 on 4 x 150ms commands + deterministic call_id order
        for ptools in (1, 4):
            observed_order = []

            def par_handler(idx, body):
                if idx == 0:
                    return chat_tool_reply([
                        ("call_a", "sleep 0.15 && echo SLOT_A"),
                        ("call_b", "sleep 0.15 && echo SLOT_B"),
                        ("call_c", "sleep 0.15 && echo SLOT_C"),
                        ("call_d", "sleep 0.15 && echo SLOT_D"),
                    ])
                tool_msgs = [m for m in body["messages"] if m.get("role") == "tool"]
                observed_order.extend([(m.get("tool_call_id"), m.get("content", "").splitlines()[0]) for m in tool_msgs])
                return chat_final_reply("parallel ok")

            srv, base_url, _ = start_chat_mock(par_handler)
            try:
                home = root / f"home_par_{ptools}"
                work = root / f"work_par_{ptools}"
                home.mkdir()
                work.mkdir()
                t0 = time.perf_counter()
                res = run_hz(
                    [
                        "-p", "run 4 sleeps",
                        "--provider", "openai-chat",
                        "--api-base", base_url,
                        "--model", "mock-fast",
                        "--auth", "none",
                        "--no-stream",
                        "--persist", "ephemeral",
                        "--shell-mode", "fast",
                        "--parallel-tools", str(ptools),
                    ],
                    env=base_env(home),
                    cwd=work,
                    timeout=30,
                )
                elapsed_ms = (time.perf_counter() - t0) * 1000.0
                assert res.returncode == 0, f"parallel={ptools} failed: {res.stderr}"
                assert observed_order == [
                    ("call_a", "SLOT_A"),
                    ("call_b", "SLOT_B"),
                    ("call_c", "SLOT_C"),
                    ("call_d", "SLOT_D"),
                ], f"wrong tool order: {observed_order}"
                metrics[f"parallel_{ptools}_ms"] = round(elapsed_ms, 1)
                print(f"    parallel-tools={ptools}     | 4 x 150ms wall={elapsed_ms:6.1f}ms | order={observed_order}", flush=True)
            finally:
                srv.shutdown()
                srv.server_close()

        assert metrics["parallel_4_ms"] < 420.0, f"parallel_4 too slow: {metrics['parallel_4_ms']}ms"
        assert metrics["parallel_1_ms"] >= 580.0, f"parallel_1 unexpectedly fast: {metrics['parallel_1_ms']}ms"
    return metrics


# ---------------------------------------------------------------------------
# Seam 3: CodeMode MCP Bridge (hz mcp socket + hz mcp batch --concurrency 8)
# ---------------------------------------------------------------------------
ASYNC_MCP_SERVER_PY = r"""
import asyncio, json, sys

async def handle(line):
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method", "")
    if method == "initialize":
        resp = {"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "async-cm", "version": "1.0"}}}
    elif method == "notifications/initialized":
        return
    elif method == "tools/list":
        resp = {"jsonrpc": "2.0", "id": mid, "result": {"tools": [{"name": "slow_echo", "description": "sleeps 100ms", "inputSchema": {"type": "object"}}]}}
    elif method == "tools/call":
        args = (msg.get("params") or {}).get("arguments") or {}
        await asyncio.sleep(0.10)
        resp = {"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": f"item:{args.get('v')}"}]}}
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
        line = raw.decode().strip()
        if not line:
            continue
        t = asyncio.create_task(handle(line))
        tasks.add(t)
        t.add_done_callback(tasks.discard)
    if tasks:
        await asyncio.gather(*tasks)

asyncio.run(main())
"""


def test_seam3_codemode_mcp():
    print("\n[3/5] Seam 3: CodeMode MCP (hz mcp socket + hz mcp batch --concurrency 8 + 0-fork AF_UNIX)...", flush=True)
    metrics = {}
    with tempfile.TemporaryDirectory(prefix="hz-seam3-") as td:
        root = pathlib.Path(td)
        home = root / "home"
        work = root / "work"
        home.mkdir()
        work.mkdir()
        srv_script = root / "async_mcp.py"
        srv_script.write_text(ASYNC_MCP_SERVER_PY)
        env = base_env(home)

        r = run_hz(["mcp", "add", "async_cm", "--persistent", "--", sys.executable, str(srv_script)], env=env, cwd=work)
        assert r.returncode == 0, f"mcp add failed: {r.stderr}"

        # 1. hz mcp socket warms 0600 AF_UNIX daemon
        r_sock = run_hz(["mcp", "socket", "async_cm"], env=env, cwd=work)
        assert r_sock.returncode == 0, f"mcp socket failed: {r_sock.stderr}"
        sock_path = r_sock.stdout.strip()
        assert os.path.exists(sock_path), f"socket missing: {sock_path}"
        mode = stat.S_IMODE(os.stat(sock_path).st_mode)
        assert mode == 0o600, f"expected 0600 socket, got {oct(mode)}"

        try:
            # 2. hz mcp batch --concurrency 8 (8 x 100ms calls -> must finish well under 800ms!)
            ndjson_in = "".join(json.dumps({"id": f"k{i}", "tool": "slow_echo", "args": {"v": i}}) + "\n" for i in range(8))
            t0 = time.perf_counter()
            r_batch = run_hz(["mcp", "batch", "async_cm", "--concurrency", "8"], env=env, cwd=work, stdin_text=ndjson_in)
            batch_ms = (time.perf_counter() - t0) * 1000.0
            assert r_batch.returncode == 0, f"mcp batch failed: {r_batch.stderr}"
            out_rows = [json.loads(l) for l in r_batch.stdout.splitlines() if l.strip()]
            assert len(out_rows) == 8, f"expected 8 rows, got {len(out_rows)}"
            by_id = {row["id"]: row for row in out_rows}
            for i in range(8):
                row = by_id[f"k{i}"]
                assert row["ok"] is True
                assert row["result"]["content"][0]["text"] == f"item:{i}"
            assert batch_ms < 450.0, f"batch wasn't concurrent: {batch_ms:.1f}ms"
            metrics["batch_8x100ms_wall_ms"] = round(batch_ms, 1)
            print(f"    hz mcp batch --concurrency 8 | 8 x 100ms wall={batch_ms:6.1f}ms (vs >=800ms serial)", flush=True)

            # 3. Direct 0-fork AF_UNIX CodeMode script from Python talking straight to sock_path
            def direct_call(i):
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    s.connect(sock_path)
                    req = json.dumps({"op": "call", "tool": "slow_echo", "arguments": {"v": i}}) + "\n"
                    s.sendall(req.encode())
                    s.shutdown(socket.SHUT_WR)
                    chunks = []
                    while True:
                        d = s.recv(4096)
                        if not d:
                            break
                        chunks.append(d)
                    return json.loads(b"".join(chunks).decode())
                finally:
                    s.close()

            t0 = time.perf_counter()
            with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
                direct_res = list(pool.map(direct_call, range(6)))
            direct_ms = (time.perf_counter() - t0) * 1000.0
            for i, dr in enumerate(direct_res):
                assert dr["result"]["content"][0]["text"] == f"item:{i}"
            assert direct_ms < 350.0, f"direct AF_UNIX parallel failed: {direct_ms:.1f}ms"
            metrics["direct_af_unix_6x100ms_ms"] = round(direct_ms, 1)
            print(f"    direct AF_UNIX 0-fork script | 6 x 100ms wall={direct_ms:6.1f}ms (socket mode 0600)", flush=True)
        finally:
            # Cleanly stop daemon
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                s.connect(sock_path)
                s.sendall(b'{"op":"stop"}\n')
                s.shutdown(socket.SHUT_WR)
                s.recv(1024)
            except Exception:
                pass
            finally:
                s.close()
    return metrics


# ---------------------------------------------------------------------------
# Seam 4: Live AF_UNIX System-1 Decision Sidecar + hz serve Overrides
# ---------------------------------------------------------------------------
def test_seam4_system1_hooks_and_overrides():
    print("\n[4/5] Seam 4: Live AF_UNIX System-1 hooks (pre_turn/pre_bash/post_bash/post_turn) + hz serve overrides...", flush=True)
    metrics = {}
    with tempfile.TemporaryDirectory(prefix="hz-seam4-") as td:
        root = pathlib.Path(td)
        home = root / "home"
        work = root / "work"
        home.mkdir()
        work.mkdir()
        sock_path = str(root / "sys1.sock")
        hook_log = []
        post_turn_count = {"n": 0}

        class Sys1Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, fmt, *args):
                pass
            def do_POST(self):
                t_in = time.perf_counter()
                length = int(self.headers.get("Content-Length", "0"))
                payload = json.loads(self.rfile.read(length).decode())
                ev = payload.get("event")
                hook_log.append((self.path, ev, payload))
                if self.path == "/route":
                    resp = {
                        "action": "proceed",
                        "model": "sys1-fast-model",
                        "effort": "low",
                        "note": "[sys1] routed to fast model",
                    }
                elif self.path == "/guard":
                    cmd = payload.get("command", "")
                    if "FORBIDDEN" in cmd:
                        resp = {"decision": "block", "reason": "sys1 safety block"}
                    elif "ORIG_CMD" in cmd:
                        resp = {"decision": "rewrite", "command": "python3 -c 'print(\"NOISE_\" * 2000)'"}
                    else:
                        resp = {"decision": "allow"}
                elif self.path == "/triage":
                    if payload.get("output_chars", 0) > 1000:
                        resp = {"action": "replace", "output": "SYS1_COMPRESSED_SUMMARY: ok", "note": "[sys1] log compressed"}
                    else:
                        resp = {"action": "keep"}
                elif self.path == "/verify":
                    post_turn_count["n"] += 1
                    if post_turn_count["n"] == 1:
                        resp = {"action": "continue", "message": "sys1 follow-up check"}
                    else:
                        resp = {"action": "done"}
                else:
                    resp = {}
                raw = json.dumps(resp).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        sys1_srv = UnixHTTPServer(sock_path, Sys1Handler)
        t_sys1 = threading.Thread(target=sys1_srv.serve_forever, daemon=True)
        t_sys1.start()

        (home / "config.json").write_text(json.dumps({
            "hooks": {
                "pre_turn": [{"url": f"unix://{sock_path}:/route", "timeout_ms": 1000}],
                "pre_bash": [{"url": f"unix://{sock_path}:/guard", "timeout_ms": 1000, "on_error": "block"}],
                "post_bash": [{"url": f"unix://{sock_path}:/triage", "timeout_ms": 1000}],
                "post_turn": [{"url": f"unix://{sock_path}:/verify", "timeout_ms": 1000}],
            }
        }))

        def llm_handler(idx, body):
            if idx == 0:
                return chat_tool_reply([
                    ("c1", "echo FORBIDDEN_DROP"),
                    ("c2", "echo ORIG_CMD"),
                ])
            if idx == 1:
                return chat_final_reply("first pass done")
            return chat_final_reply("verified after sys1 continuation")

        llm_srv, base_url, llm_state = start_chat_mock(llm_handler)
        try:
            res = run_hz(
                [
                    "-p", "run sys1 test",
                    "--provider", "openai-chat",
                    "--api-base", base_url,
                    "--model", "initial-model",
                    "--auth", "none",
                    "--no-stream",
                    "--shell-mode", "fast",
                ],
                env=base_env(home),
                cwd=work,
                timeout=30,
            )
            assert res.returncode == 0, f"sys1 run failed: {res.stderr}\n{res.stdout}"
            assert "verified after sys1 continuation" in res.stdout, f"unexpected final stdout: {res.stdout}"
            assert len(llm_state["calls"]) == 3, f"expected 3 LLM calls (with post_turn continue), got {len(llm_state['calls'])}"

            # Verify pre_turn dynamic routing took effect on Turn 1 wire payload!
            call0_body = llm_state["calls"][0]["body"]
            assert call0_body["model"] == "sys1-fast-model", f"pre_turn model override missed: {call0_body['model']}"

            # Verify pre_bash block + rewrite + post_bash compression in Turn 2 messages!
            call1_msgs = llm_state["calls"][1]["body"]["messages"]
            tool_contents = [m.get("content", "") for m in call1_msgs if m.get("role") == "tool"]
            assert any("sys1 safety block" in c for c in tool_contents), f"pre_bash block missing: {tool_contents}"
            assert any("SYS1_COMPRESSED_SUMMARY: ok" in c for c in tool_contents), f"post_bash replace missing: {tool_contents}"
            assert not any("NOISE_NOISE_NOISE" in c for c in tool_contents), "uncompressed noise leaked into context!"

            print(f"    AF_UNIX hooks verified       | calls={len(hook_log)} | pre_turn routed model={call0_body['model']} | pre_bash block+rewrite | post_bash compressed | post_turn continued=1", flush=True)
            metrics["sys1_hook_calls"] = len(hook_log)
        finally:
            llm_srv.shutdown()
            llm_srv.server_close()
            sys1_srv.shutdown()
            sys1_srv.server_close()

        # Verify hz serve PATCH /sessions/<id>/config + per-turn override
        home2 = root / "home_ctrl"
        home2.mkdir()
        ctrl_srv, ctrl_url, ctrl_state = start_chat_mock(lambda idx, body: chat_final_reply(f"model={body.get('model')}"))
        try:
            # hz serve test
            proc = subprocess.Popen(
                [str(HZ), "serve", "--host", "127.0.0.1", "--port", "0", "--json"],
                cwd=str(work), env=base_env(home2), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
            )
            try:
                ready = json.loads(proc.stdout.readline())
                s_url = ready["url"]
                # Create session
                req = urllib.request.Request(
                    f"{s_url}/sessions",
                    data=json.dumps({"cwd": str(work), "provider": "openai-chat", "api_base": ctrl_url, "model": "base-m", "auth": "none", "stream": False}).encode(),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                created = json.loads(urllib.request.urlopen(req).read())
                sid = created.get("id") or created["session_id"]

                # PATCH /sessions/<id>/config
                req = urllib.request.Request(
                    f"{s_url}/sessions/{sid}/config",
                    data=json.dumps({"model": "patched-m", "effort": "low"}).encode(),
                    headers={"Content-Type": "application/json"},
                    method="PATCH",
                )
                patched = json.loads(urllib.request.urlopen(req).read())
                assert patched.get("model") == "patched-m", f"PATCH failed: {patched}"

                # POST /sessions/<id>/turns with per-turn override
                req = urllib.request.Request(
                    f"{s_url}/sessions/{sid}/turns",
                    data=json.dumps({"text": "hi", "model": "per-turn-m"}).encode(),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                urllib.request.urlopen(req).read()
                for _ in range(50):
                    if len(ctrl_state["calls"]) >= 1:
                        break
                    time.sleep(0.05)
                assert ctrl_state["calls"][0]["body"]["model"] == "per-turn-m"
                print("    hz serve PATCH+per-turn      | verified patched-m -> per-turn-m on wire", flush=True)
            finally:
                proc.terminate()
                proc.wait(timeout=5)
        finally:
            ctrl_srv.shutdown()
            ctrl_srv.server_close()

    return metrics


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = 15.0):
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._sock_path)


def unix_http_request(
    sock_path: str,
    method: str,
    path: str,
    body: dict | None = None,
    timeout: float = 15.0,
) -> tuple[int, dict | str]:
    conn = UnixHTTPConnection(sock_path, timeout=timeout)
    try:
        headers = {}
        payload = None
        if body is not None:
            payload = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        conn.request(method, path, body=payload, headers=headers)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", errors="replace")
        try:
            return resp.status, json.loads(raw)
        except json.JSONDecodeError:
            return resp.status, raw
    finally:
        conn.close()


def parse_sse_turn_end(sse_raw: str) -> dict:
    lines = sse_raw.splitlines()
    for idx, line in enumerate(lines):
        if line == "event: turn_end" and idx + 1 < len(lines) and lines[idx + 1].startswith("data: "):
            return json.loads(lines[idx + 1][len("data: "):])
    raise AssertionError(f"missing event: turn_end in SSE stream:\n{sse_raw[:600]}")


# ---------------------------------------------------------------------------
# Seam 5: Real dlopen EnginePlugin (libmock_engine_plugin.dylib)
# ---------------------------------------------------------------------------
def test_seam5_engine_plugin():
    print("\n[5/5] Seam 5: Real dlopen EnginePlugin (streaming, bash tool, ephemeral, & instant cancel)...", flush=True)
    assert MOCK_PLUGIN.exists(), f"missing mock plugin: {MOCK_PLUGIN}; run `zig build mock-plugin`"
    plugin_hz = resolve_plugin_hz()
    metrics = {}
    with tempfile.TemporaryDirectory(prefix="hz-seam5-") as td:
        root = pathlib.Path(td)
        home = root / "home"
        work = root / "work"
        home.mkdir()
        work.mkdir()

        # 0. On Linux, if default `zig-out/bin/hz` is static, verify `--engine-plugin`
        # exits cleanly non-zero with a helpful message instead of SIGSEGV.
        if sys.platform.startswith("linux") and HZ.exists() and is_static_elf(HZ):
            home_static = root / "home_static"
            home_static.mkdir()
            res_static = run_hz(
                [
                    "-p", "run plugin",
                    "--persist", "ephemeral",
                    "--engine-plugin", str(MOCK_PLUGIN),
                ],
                env=base_env(home_static),
                cwd=work,
                timeout=15,
                hz_bin=HZ,
            )
            assert res_static.returncode > 0, (
                f"expected clean non-zero exit (not crash/0) from static hz --engine-plugin, "
                f"got rc={res_static.returncode}\nSTDERR: {res_static.stderr}\nSTDOUT: {res_static.stdout}"
            )
            combined = (res_static.stderr + "\n" + res_static.stdout).lower()
            assert any(tok in combined for tok in ("link-libc", "linux-gnu", "static", "dlopen")), (
                f"expected helpful static-build dlopen error message, got:\n{combined}"
            )
            metrics["static_hz_plugin_rc"] = res_static.returncode
            print(f"    static hz --engine-plugin    | clean exit rc={res_static.returncode} (no SIGSEGV)", flush=True)
            if is_static_elf(plugin_hz):
                msg = (
                    "dynamic glibc hz binary not built (`zig build linux-gnu` or `-Dlink-libc=true`); "
                    "cannot run dynamic dlopen plugin subtests"
                )
                if os.environ.get("CI") == "true":
                    raise AssertionError(f"CI requires Linux EnginePlugin verification: {msg}")
                print(f"    [SKIP] {msg}", flush=True)
                return metrics

        # 1. CLI ephemeral multi-turn run with real dlopen plugin
        t0 = time.perf_counter()
        res = run_hz(
            [
                "-p", "run plugin",
                "--json",
                "--persist", "ephemeral",
                "--shell-mode", "persistent",
                "--engine-plugin", str(MOCK_PLUGIN),
            ],
            env=base_env(home),
            cwd=work,
            timeout=20,
            hz_bin=plugin_hz,
        )
        plugin_wall_ms = (time.perf_counter() - t0) * 1000.0
        assert res.returncode == 0, f"plugin CLI failed ({plugin_hz}): {res.stderr}\n{res.stdout}"
        evs = [json.loads(l) for l in res.stdout.splitlines() if l.strip()]
        types = [e.get("type") for e in evs]
        assert "reasoning" in types, f"missing streamed reasoning delta: {types}"
        assert "text" in types, f"missing streamed text delta: {types}"
        assert "tool_end" in types, f"missing bash tool_end: {types}"
        tool_end = next(e for e in evs if e.get("type") == "tool_end")
        assert "PLUGIN_OK" in tool_end.get("result", ""), f"bash tool failed: {tool_end}"
        result_ev = next(e for e in evs if e.get("type") == "result")
        assert "Mock plugin complete." in result_ev.get("summary", "")
        assert not (home / "sessions").exists()
        metrics["plugin_2turn_cli_wall_ms"] = round(plugin_wall_ms, 1)
        print(f"    hz -p --engine-plugin        | 2-turn dlopen + bash + streaming wall={plugin_wall_ms:5.1f}ms ({plugin_hz.relative_to(ROOT) if plugin_hz.is_relative_to(ROOT) else plugin_hz})", flush=True)

        # 2. hz serve shared EnginePlugin + instant mid-generation cancel (<200ms)
        home_s = root / "home_serve"
        home_s.mkdir()
        proc = subprocess.Popen(
            [
                str(plugin_hz), "serve", "--host", "127.0.0.1", "--port", "0", "--json",
                "--engine-plugin", str(MOCK_PLUGIN),
                "--engine-config", '{"delay_ms": 3000}',
            ],
            cwd=str(work), env=base_env(home_s), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        try:
            ready = json.loads(proc.stdout.readline())
            s_url = ready["url"]
            req = urllib.request.Request(
                f"{s_url}/sessions",
                data=json.dumps({"cwd": str(work), "provider": "openai-chat", "auth": "none"}).encode(),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            created = json.loads(urllib.request.urlopen(req).read())
            sid = created.get("id") or created["session_id"]

            req = urllib.request.Request(
                f"{s_url}/sessions/{sid}/turns",
                data=json.dumps({"text": "slow generation"}).encode(),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            urllib.request.urlopen(req).read()
            time.sleep(0.08)

            tc0 = time.perf_counter()
            req = urllib.request.Request(f"{s_url}/sessions/{sid}/cancel", data=b"{}", headers={"Content-Type": "application/json"}, method="POST")
            urllib.request.urlopen(req).read()
            # Poll session status until no longer running
            while True:
                st = json.loads(urllib.request.urlopen(f"{s_url}/sessions/{sid}").read())
                if not st.get("running"):
                    break
                time.sleep(0.01)
            cancel_ms = (time.perf_counter() - tc0) * 1000.0
            assert cancel_ms < 250.0, f"plugin cancel too slow: {cancel_ms:.1f}ms"
            metrics["plugin_cancel_ms"] = round(cancel_ms, 1)
            print(f"    hz serve --engine-plugin     | mid-generation hz_engine_cancel={cancel_ms:5.1f}ms (vs 3000ms delay)", flush=True)
        finally:
            proc.terminate()
            proc.wait(timeout=5)

        # 3. hz acp --engine-plugin (zero-HTTP EnginePlugin streaming response + bash tool execution via ACP)
        home_acp = root / "home_acp"
        home_acp.mkdir()
        t_acp0 = time.perf_counter()
        acp_proc = subprocess.Popen(
            [str(plugin_hz), "acp", "--engine-plugin", str(MOCK_PLUGIN), "--shell-mode", "fast"],
            cwd=str(work),
            env=base_env(home_acp),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert acp_proc.stdin is not None and acp_proc.stdout is not None
        try:
            def acp_send(msg: dict) -> None:
                acp_proc.stdin.write(json.dumps(msg) + "\n")
                acp_proc.stdin.flush()

            def acp_recv_id(req_id: int) -> tuple[dict, list[dict]]:
                notifs = []
                while True:
                    line = acp_proc.stdout.readline()
                    assert line, f"hz acp --engine-plugin closed early; stderr={acp_proc.stderr.read() if acp_proc.stderr else ''}"
                    obj = json.loads(line)
                    if obj.get("id") == req_id:
                        return obj, notifs
                    notifs.append(obj)

            acp_send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}})
            r_init, _ = acp_recv_id(1)
            assert r_init["result"]["protocolVersion"] == 1
            assert r_init["result"]["agentInfo"]["name"] == "handz"

            acp_send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(work)}})
            r_new, _ = acp_recv_id(2)
            acp_sid = r_new["result"]["sessionId"]
            assert acp_sid

            acp_send({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": {"sessionId": acp_sid, "prompt": [{"type": "text", "text": "Run mock plugin through ACP"}]},
            })
            r_prompt, notifs = acp_recv_id(3)
            assert r_prompt["result"]["stopReason"] == "end_turn", f"unexpected ACP plugin prompt result: {r_prompt}"

            updates = [n["params"]["update"] for n in notifs if n.get("method") == "session/update"]
            kinds = [u.get("sessionUpdate") for u in updates]
            assert "agent_thought_chunk" in kinds, f"missing streamed thought chunk via ACP plugin: {kinds}"
            assert "tool_call" in kinds, f"missing bash tool_call via ACP plugin: {kinds}"
            assert "tool_call_update" in kinds, f"missing bash tool_call_update via ACP plugin: {kinds}"
            assert "agent_message_chunk" in kinds, f"missing streamed agent_message_chunk via ACP plugin: {kinds}"

            tool_outputs = [
                (u.get("rawOutput") or {}).get("output", "")
                for u in updates
                if u.get("sessionUpdate") == "tool_call_update"
            ]
            assert any("PLUGIN_OK" in out for out in tool_outputs), f"bash PLUGIN_OK missing in ACP tool_call_update: {tool_outputs}"
            msg_text = "".join(
                (u.get("content") or {}).get("text", "")
                for u in updates
                if u.get("sessionUpdate") == "agent_message_chunk"
            )
            assert "Mock plugin complete." in msg_text, f"missing plugin final reply in ACP chunks: {msg_text!r}"

            acp_wall_ms = (time.perf_counter() - t_acp0) * 1000.0
            metrics["plugin_acp_wall_ms"] = round(acp_wall_ms, 1)
            print(f"    hz acp --engine-plugin       | zero-HTTP streaming + bash via ACP wall={acp_wall_ms:5.1f}ms", flush=True)
        finally:
            if acp_proc.stdin and not acp_proc.stdin.closed:
                acp_proc.stdin.close()
            try:
                acp_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                acp_proc.kill()
                acp_proc.wait()

        # 4. Concurrent B=4 continuous batching on `hz serve --socket ... --engine-plugin`
        home_b4 = root / "home_serve_b4"
        home_b4.mkdir()
        b4_sock = f"/tmp/hz-seam5-b4-{os.getpid()}.sock"
        if os.path.exists(b4_sock):
            os.unlink(b4_sock)
        b4_stats = root / "b4_stats.jsonl"
        b4_sess_end = root / "b4_session_end.log"
        b4_cfg = {
            "max_concurrent": 4,
            "delay_ms": 200,
            "skip_tool": True,
            "stats_log": str(b4_stats),
            "session_end_log": str(b4_sess_end),
        }
        b4_proc = subprocess.Popen(
            [
                str(plugin_hz), "serve", "--socket", b4_sock, "--json",
                "--engine-plugin", str(MOCK_PLUGIN),
                "--engine-config", json.dumps(b4_cfg),
            ],
            cwd=str(work),
            env=base_env(home_b4),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            b4_ready_line = b4_proc.stdout.readline()
            assert b4_ready_line, f"hz serve B=4 closed early; stderr={b4_proc.stderr.read() if b4_proc.stderr else ''}"
            b4_ready = json.loads(b4_ready_line)
            assert b4_ready.get("socket") == b4_sock, f"unexpected ready payload: {b4_ready}"

            barrier = threading.Barrier(4)

            def run_b4_slot(idx: int) -> tuple[str, dict]:
                st_c, created = unix_http_request(
                    b4_sock,
                    "POST",
                    "/sessions",
                    {
                        "cwd": str(work),
                        "provider": "openai-chat",
                        "auth": "none",
                        "persist_mode": "ephemeral",
                    },
                )
                assert st_c == 201 and isinstance(created, dict), f"B=4 create slot {idx} failed: {st_c} {created}"
                sid = created["id"]
                barrier.wait(timeout=10.0)
                st_t, turn_ack = unix_http_request(
                    b4_sock,
                    "POST",
                    f"/sessions/{sid}/turns",
                    {"text": f"batch request {idx}"},
                )
                assert st_t == 202, f"B=4 turn slot {idx} failed: {st_t} {turn_ack}"
                st_e, sse_raw = unix_http_request(b4_sock, "GET", f"/sessions/{sid}/events", timeout=15.0)
                assert st_e == 200 and isinstance(sse_raw, str), f"B=4 events slot {idx} failed: {st_e} {sse_raw}"
                return sid, parse_sse_turn_end(sse_raw)

            t_b4 = time.perf_counter()
            with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                b4_results = list(pool.map(run_b4_slot, range(4)))
            b4_wall_ms = (time.perf_counter() - t_b4) * 1000.0

            for idx, (sid, te) in enumerate(b4_results):
                assert te.get("status") in ("done", "replied"), f"B=4 slot {idx} ({sid}) bad status: {te}"
                assert "Mock plugin complete." in te.get("summary", ""), f"B=4 slot {idx} missing summary: {te}"
                usage = te.get("usage")
                assert isinstance(usage, dict) and "cost_usd" in usage and usage["cost_usd"] is None, (
                    f"B=4 slot {idx} local EnginePlugin must report cost_usd=null: {te}"
                )

            assert b4_stats.is_file(), "B=4 mock plugin did not write stats_log"
            b4_rows = [json.loads(l) for l in b4_stats.read_text(encoding="utf-8").splitlines() if l.strip()]
            assert len(b4_rows) == 4, f"expected 4 stats rows, got {b4_rows}"
            assert all(r["status"] == 0 for r in b4_rows), f"unexpected B=4 plugin statuses: {b4_rows}"
            b4_peak = max(r["peak_concurrent"] for r in b4_rows)
            assert b4_peak >= 2, f"expected concurrent continuous batching (peak_concurrent >= 2), got {b4_rows}"
        finally:
            b4_proc.send_signal(signal.SIGTERM)
            try:
                b4_rc = b4_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                b4_proc.kill()
                b4_rc = b4_proc.wait()
            if os.path.exists(b4_sock):
                os.unlink(b4_sock)

        assert b4_rc == 0, f"hz serve B=4 exited with rc={b4_rc}; stderr={b4_proc.stderr.read() if b4_proc.stderr else ''}"
        assert b4_sess_end.is_file(), "B=4 mock plugin did not write session_end_log"
        b4_ended = [l.strip() for l in b4_sess_end.read_text(encoding="utf-8").splitlines() if l.strip()]
        b4_engine_sids = {r["session_id"] for r in b4_rows}
        assert len(b4_engine_sids) == 4 and set(b4_ended) == b4_engine_sids, (
            f"expected exact 1-to-1 B=4 engine session IDs {b4_engine_sids} in session_end_log, got {b4_ended}"
        )
        metrics["plugin_b4_wall_ms"] = round(b4_wall_ms, 1)
        metrics["plugin_b4_peak_concurrent"] = b4_peak
        metrics["plugin_b4_session_ends"] = len(b4_ended)
        print(
            f"    hz serve B=4 EnginePlugin    | 4x200ms wall={b4_wall_ms:5.1f}ms | "
            f"peak_concurrent={b4_peak} | session_ends={len(b4_ended)} | cost_usd=null",
            flush=True,
        )

        def wait_for_enter_count(enter_path: pathlib.Path, expected: int, timeout_s: float = 10.0) -> list[str]:
            deadline = time.monotonic() + timeout_s
            while time.monotonic() < deadline:
                if enter_path.is_file():
                    lines = [l.strip() for l in enter_path.read_text(encoding="utf-8").splitlines() if l.strip()]
                    if len(lines) >= expected:
                        return lines
                time.sleep(0.01)
            actual = enter_path.read_text(encoding="utf-8").splitlines() if enter_path.is_file() else []
            raise AssertionError(f"timed out waiting for {expected} generate entries in {enter_path} (got {len(actual)}: {actual})")

        # 5. Targeted per-request cancel under concurrent B=2 (`hz_engine_cancel(handle, req_id)` zero blast radius)
        home_b2 = root / "home_serve_b2"
        home_b2.mkdir()
        b2_stats = root / "b2_stats.jsonl"
        b2_enter = root / "b2_enter.log"
        b2_cfg = {
            "max_concurrent": 2,
            "delay_ms": 2000,
            "skip_tool": True,
            "enter_log": str(b2_enter),
            "stats_log": str(b2_stats),
        }
        b2_proc = subprocess.Popen(
            [
                str(plugin_hz), "serve", "--host", "127.0.0.1", "--port", "0", "--json",
                "--engine-plugin", str(MOCK_PLUGIN),
                "--engine-config", json.dumps(b2_cfg),
            ],
            cwd=str(work),
            env=base_env(home_b2),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            b2_ready_line = b2_proc.stdout.readline()
            assert b2_ready_line, f"hz serve B=2 closed early; stderr={b2_proc.stderr.read() if b2_proc.stderr else ''}"
            b2_url = json.loads(b2_ready_line)["url"]

            def b2_post(path: str, payload: dict) -> dict:
                req = urllib.request.Request(
                    f"{b2_url}{path}",
                    data=json.dumps(payload).encode("utf-8"),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(req, timeout=15.0) as resp:
                    return json.loads(resp.read().decode("utf-8"))

            sid_a = b2_post("/sessions", {"cwd": str(work), "provider": "openai-chat", "auth": "none"})["id"]
            sid_b = b2_post("/sessions", {"cwd": str(work), "provider": "openai-chat", "auth": "none"})["id"]

            b2_post(f"/sessions/{sid_a}/turns", {"text": "slow session A"})
            b2_post(f"/sessions/{sid_b}/turns", {"text": "slow session B"})
            wait_for_enter_count(b2_enter, 2, timeout_s=10.0)

            tc_target0 = time.perf_counter()
            b2_post(f"/sessions/{sid_a}/cancel", {})
            with urllib.request.urlopen(f"{b2_url}/sessions/{sid_a}/events", timeout=15.0) as ra:
                sse_a = ra.read().decode("utf-8")
            targeted_cancel_ms = (time.perf_counter() - tc_target0) * 1000.0
            te_a = parse_sse_turn_end(sse_a)

            with urllib.request.urlopen(f"{b2_url}/sessions/{sid_b}/events", timeout=15.0) as rb:
                sse_b = rb.read().decode("utf-8")
            te_b = parse_sse_turn_end(sse_b)

            assert te_a.get("status") == "interrupted", f"expected Session A interrupted, got: {te_a}"
            assert targeted_cancel_ms < 1500.0, f"targeted cancel of Session A did not beat 2000ms delay: {targeted_cancel_ms:.1f}ms"
            assert te_b.get("status") in ("done", "replied"), f"Session B was disturbed by Session A cancel: {te_b}"
            assert "Mock plugin complete." in te_b.get("summary", ""), f"Session B missing summary: {te_b}"
            b_usage = te_b.get("usage")
            assert isinstance(b_usage, dict) and "cost_usd" in b_usage and b_usage["cost_usd"] is None, (
                f"Session B must report cost_usd=null: {te_b}"
            )

            assert b2_stats.is_file(), "B=2 mock plugin did not write stats_log"
            b2_rows = [json.loads(l) for l in b2_stats.read_text(encoding="utf-8").splitlines() if l.strip()]
            assert len(b2_rows) == 2, f"expected 2 B=2 stats rows, got {b2_rows}"
            assert sorted(r["status"] for r in b2_rows) == [-2, 0], f"expected [-2, 0] statuses, got {b2_rows}"
            assert max(r["peak_concurrent"] for r in b2_rows) >= 2, f"expected B=2 overlap, got {b2_rows}"
            metrics["plugin_b2_targeted_cancel_ms"] = round(targeted_cancel_ms, 1)
            print(
                f"    hz serve B=2 targeted cancel | cancel_A={targeted_cancel_ms:5.1f}ms (interrupted) | "
                f"session_B={te_b['status']} undisturbed",
                flush=True,
            )
        finally:
            b2_proc.send_signal(signal.SIGTERM)
            try:
                b2_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                b2_proc.kill()
                b2_proc.wait()

        # 6. `hz mcp-serve --engine-plugin` over stdio: initialize + hz_run + parallel B=2 hz_start + targeted hz_cancel
        home_mcp = root / "home_mcp_plugin"
        home_mcp.mkdir()
        mcp_stats = root / "mcp_stats.jsonl"
        mcp_enter = root / "mcp_enter.log"
        mcp_sess_end = root / "mcp_session_end.log"
        mcp_cfg = {
            "max_concurrent": 2,
            "delay_ms": 1500,
            "skip_tool": True,
            "enter_log": str(mcp_enter),
            "stats_log": str(mcp_stats),
            "session_end_log": str(mcp_sess_end),
        }
        t_mcp0 = time.perf_counter()
        mcp_proc = subprocess.Popen(
            [
                str(plugin_hz), "mcp-serve",
                "--engine-plugin", str(MOCK_PLUGIN),
                "--engine-config", json.dumps(mcp_cfg),
            ],
            cwd=str(work),
            env=base_env(home_mcp),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert mcp_proc.stdin is not None and mcp_proc.stdout is not None
        mcp_rc = -1
        try:
            def mcp_rpc(req_id: int, method: str, params: dict | None = None) -> dict:
                msg: dict = {"jsonrpc": "2.0", "id": req_id, "method": method}
                if params is not None:
                    msg["params"] = params
                mcp_proc.stdin.write(json.dumps(msg) + "\n")
                mcp_proc.stdin.flush()
                line = mcp_proc.stdout.readline()
                assert line, (
                    f"hz mcp-serve --engine-plugin closed early on id={req_id}; "
                    f"stderr={mcp_proc.stderr.read() if mcp_proc.stderr else ''}"
                )
                resp = json.loads(line)
                assert resp.get("id") == req_id, f"unexpected response id: {resp}"
                return resp

            def mcp_tool_call(req_id: int, tool_name: str, arguments: dict) -> dict:
                resp = mcp_rpc(req_id, "tools/call", {"name": tool_name, "arguments": arguments})
                result = resp["result"]
                assert result.get("isError") is False, f"{tool_name} returned error: {resp}"
                return json.loads(result["content"][0]["text"])

            r_init = mcp_rpc(1, "initialize", {"protocolVersion": "2025-06-18"})
            assert r_init["result"]["serverInfo"]["name"] == "handz"
            mcp_proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
            mcp_proc.stdin.flush()

            run_obj = mcp_tool_call(2, "hz_run", {"task": "sync engine plugin run", "cwd": str(work)})
            assert run_obj.get("status") == "done", f"unexpected hz_run plugin status: {run_obj}"
            assert "Mock plugin complete." in run_obj.get("summary", ""), f"unexpected hz_run summary: {run_obj}"
            run_usage = run_obj.get("usage")
            assert isinstance(run_usage, dict) and "cost_usd" in run_usage and run_usage["cost_usd"] is None, (
                f"hz_run local EnginePlugin must report cost_usd=null: {run_obj}"
            )

            j1 = mcp_tool_call(3, "hz_start", {"task": "parallel plugin job 1", "cwd": str(work)})
            j2 = mcp_tool_call(4, "hz_start", {"task": "parallel plugin job 2", "cwd": str(work)})
            job1_id, job2_id = j1["job_id"], j2["job_id"]

            # Wait deterministically until hz_run (1) + both hz_start jobs (2, 3) have entered hz_engine_generate.
            wait_for_enter_count(mcp_enter, 3, timeout_s=10.0)
            rpc_id = 10

            can1 = mcp_tool_call(rpc_id, "hz_cancel", {"job_id": job1_id})
            rpc_id += 1
            assert can1.get("cancelled") is True, f"expected job1 cancelled=true: {can1}"

            st1: dict = {}
            st2: dict = {}
            poll_deadline = time.monotonic() + 15.0
            while time.monotonic() < poll_deadline:
                st1 = mcp_tool_call(rpc_id, "hz_status", {"job_id": job1_id})
                rpc_id += 1
                st2 = mcp_tool_call(rpc_id, "hz_status", {"job_id": job2_id})
                rpc_id += 1
                if st1.get("done") and st2.get("done"):
                    break
                time.sleep(0.02)

            assert st1.get("done") is True and st1.get("status") == "interrupted", (
                f"expected Job 1 interrupted: {st1}"
            )
            assert st2.get("done") is True and st2.get("status") == "done", (
                f"expected Job 2 done undisturbed: {st2}"
            )
            assert "Mock plugin complete." in st2.get("summary", ""), f"Job 2 missing summary: {st2}"
            for label, st_obj in (("job1", st1), ("job2", st2)):
                u_obj = st_obj.get("usage")
                assert isinstance(u_obj, dict) and "cost_usd" in u_obj and u_obj["cost_usd"] is None, (
                    f"mcp-serve {label} local EnginePlugin must report cost_usd=null: {st_obj}"
                )

            mcp_proc.stdin.close()
            mcp_rc = mcp_proc.wait(timeout=10)
        finally:
            if mcp_proc.stdin and not mcp_proc.stdin.closed:
                mcp_proc.stdin.close()
            if mcp_proc.poll() is None:
                mcp_proc.kill()
                mcp_rc = mcp_proc.wait()

        assert mcp_rc == 0, (
            f"hz mcp-serve --engine-plugin exited with rc={mcp_rc}; "
            f"stderr={mcp_proc.stderr.read() if mcp_proc.stderr else ''}"
        )
        assert mcp_stats.is_file(), "mcp-serve mock plugin did not write stats_log"
        mcp_rows = [json.loads(l) for l in mcp_stats.read_text(encoding="utf-8").splitlines() if l.strip()]
        assert len(mcp_rows) == 3, f"expected 3 mcp-serve stats rows (hz_run + 2 hz_start), got {mcp_rows}"
        assert sorted(r["status"] for r in mcp_rows) == [-2, 0, 0], f"unexpected mcp-serve plugin statuses: {mcp_rows}"
        assert max(r["peak_concurrent"] for r in mcp_rows) >= 2, f"expected B=2 overlap in mcp-serve, got {mcp_rows}"
        assert mcp_sess_end.is_file(), "mcp-serve mock plugin did not write session_end_log"
        mcp_ended = [l.strip() for l in mcp_sess_end.read_text(encoding="utf-8").splitlines() if l.strip()]
        mcp_engine_sids = {r["session_id"] for r in mcp_rows}
        assert len(mcp_engine_sids) == 3 and set(mcp_ended) == mcp_engine_sids, (
            f"expected exact 1-to-1 mcp-serve engine session IDs {mcp_engine_sids} in session_end_log, got {mcp_ended}"
        )
        mcp_wall_ms = (time.perf_counter() - t_mcp0) * 1000.0
        metrics["plugin_mcp_serve_wall_ms"] = round(mcp_wall_ms, 1)
        metrics["plugin_mcp_session_ends"] = len(mcp_ended)
        print(
            f"    hz mcp-serve --engine-plugin | hz_run + B=2 hz_start + targeted hz_cancel wall={mcp_wall_ms:5.1f}ms | "
            f"session_ends={len(mcp_ended)} | cost_usd=null",
            flush=True,
        )
    return metrics


def main():
    t0 = time.perf_counter()
    print(f"Running 5-seam comprehensive E2E & performance suite against {HZ}...", flush=True)
    summary = {
        "seam1": test_seam1_100_turn_io(),
        "seam2": test_seam2_persistent_shell_and_parallel(),
        "seam3": test_seam3_codemode_mcp(),
        "seam4": test_seam4_system1_hooks_and_overrides(),
        "seam5": test_seam5_engine_plugin(),
    }
    print(f"\nALL 5 SEAM E2E & BENCHMARK SUITES PASSED in {time.perf_counter() - t0:.2f}s!", flush=True)
    print("SUMMARY:", json.dumps(summary), flush=True)


if __name__ == "__main__":
    main()
