#!/usr/bin/env python3
"""End-to-end integration test suite driving the compiled `hz` native binary
across all Phase 3 host surfaces against the local mock provider servers (`tests/mock_providers.py`):
  1. `hz serve` (TCP + AF_UNIX + parallel multi-session rollouts + live SSE + steer + history_truncated + bearer token + cancel)
  2. `hz acp` (real subprocess stdio JSON-RPC 2.0: initialize, session/new, session/prompt + bash, session/load, session/cancel)
  3. `hz mcp-serve` (stdio AND Streamable HTTP `--http`: initialize, tools/list, hz_run, hz_start -> hz_status -> hz_steer / hz_cancel)
  4. `hz mcp` (lean Zig MCP client driving real `hz mcp-serve` over stdio, persistent AF_UNIX daemon, and Streamable HTTP)
  5. `hz rpc` (bidirectional stdio NDJSON: ping, create, submit + bash + events, status, steer, cancel, shutdown)
"""
from __future__ import annotations

import http.client
import json
import os
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

import mock_providers as mp  # noqa: E402

HZ = Path(__file__).resolve().parents[1] / "zig-out" / "bin" / "hz"


def base_env(home: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("HANDZ_")}
    env["HANDZ_HOME"] = str(home)
    if extra:
        env.update(extra)
    return env


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def http_json_with_headers(
    method: str,
    url: str,
    body: dict | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 15.0,
) -> tuple[int, dict | str, dict[str, str]]:
    hdrs = dict(headers or {})
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        hdrs.setdefault("Content-Type", "application/json")
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            rhdrs = {k.lower(): v for k, v in resp.headers.items()}
            try:
                return resp.status, json.loads(raw), rhdrs
            except json.JSONDecodeError:
                return resp.status, raw, rhdrs
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        rhdrs = {k.lower(): v for k, v in e.headers.items()}
        try:
            return e.code, json.loads(raw), rhdrs
        except json.JSONDecodeError:
            return e.code, raw, rhdrs


def http_json(
    method: str,
    url: str,
    body: dict | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 15.0,
) -> tuple[int, dict | str]:
    st, payload, _ = http_json_with_headers(method, url, body=body, headers=headers, timeout=timeout)
    return st, payload


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = 10.0):
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._sock_path)


def wait_for_health(url: str, deadline: float = 10.0) -> None:
    end = time.time() + deadline
    while time.time() < end:
        try:
            st, body = http_json("GET", url, timeout=1.0)
            if st == 200 and isinstance(body, dict) and body.get("ok"):
                return
        except Exception:
            pass
        time.sleep(0.05)
    raise RuntimeError(f"Server did not become healthy at {url}")


def start_stalling_sse_server() -> tuple[socket.socket, int, threading.Event, threading.Event, threading.Thread]:
    """Minimal local HTTP server sending 1 partial Responses SSE chunk then stalling until client disconnects."""
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", 0))
    srv.listen(4)
    port = srv.getsockname()[1]
    got_req = threading.Event()
    stop_ev = threading.Event()

    def serve() -> None:
        srv.settimeout(0.2)
        while not stop_ev.is_set():
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(2.0)
                buf = b""
                while b"\r\n\r\n" not in buf:
                    try:
                        chunk = conn.recv(4096)
                    except socket.timeout:
                        break
                    if not chunk:
                        break
                    buf += chunk
                part = b'data: {"type":"response.output_text.delta","delta":"Working..."}\n\n'
                hdr = (
                    b"HTTP/1.1 200 OK\r\n"
                    b"Content-Type: text/event-stream\r\n"
                    b"Transfer-Encoding: chunked\r\n"
                    b"Connection: close\r\n\r\n"
                )
                try:
                    conn.sendall(hdr + f"{len(part):x}\r\n".encode() + part + b"\r\n")
                except OSError:
                    continue
                got_req.set()
                conn.settimeout(0.2)
                while not stop_ev.is_set():
                    try:
                        d = conn.recv(64)
                        if not d:
                            break
                    except socket.timeout:
                        continue
                    except OSError:
                        break

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    return srv, port, got_req, stop_ev, t


def test_serve_tcp_parallel_sse_auth_and_unix() -> None:
    print("  [1/6] `hz serve` TCP (auth, B=4 parallel rollouts, SSE, steer, history_truncated, cancel) + AF_UNIX (`0600`) ...")
    with tempfile.TemporaryDirectory(prefix="hz-e2e-serve-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        # Non-loopback bind without --token / --allow-unauthenticated must fail closed with rc == 2
        r_refuse = subprocess.run(
            [str(HZ), "serve", "--host", "0.0.0.0", "--port", "0"],
            cwd=str(work),
            env=base_env(home),
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert r_refuse.returncode == 2, (
            f"expected rc=2 for unauthenticated 0.0.0.0 serve, got {r_refuse.returncode}: {r_refuse.stderr}"
        )
        assert "--token" in r_refuse.stderr, f"expected --token hint in stderr: {r_refuse.stderr!r}"

        # FakeResponses serving 4 parallel sessions (each does 1 bash call + 1 final say => 8 responses total)
        fake_turns = []
        for i in range(4):
            fake_turns.append([mp.call("bash", i + 1, command=f"echo worker_{i} > w{i}.txt")])
            fake_turns.append([mp.say(f"done_{i}")])
        llm = mp.FakeResponses(fake_turns)

        port = pick_free_port()
        token = "secret-e2e-tok"
        proc = subprocess.Popen(
            [str(HZ), "serve", "--host", "127.0.0.1", "--port", str(port), "--token", token, "--json"],
            cwd=str(work),
            env=base_env(home),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        base = f"http://127.0.0.1:{port}"
        auth_hdr = {"Authorization": f"Bearer {token}"}
        try:
            wait_for_health(f"{base}/health")

            # Bearer auth check: 401 without token, 200 with token
            st_unauth, _ = http_json("GET", f"{base}/sessions")
            assert st_unauth == 401, f"expected 401 without bearer token, got {st_unauth}"
            st_ok, sess_list = http_json("GET", f"{base}/sessions", headers=auth_hdr)
            assert st_ok == 200 and isinstance(sess_list, dict), f"expected 200 sessions list: {st_ok} {sess_list}"

            # Launch B=4 parallel rollouts simultaneously!
            sids: list[str] = []
            for i in range(4):
                st, created = http_json(
                    "POST",
                    f"{base}/sessions",
                    body={
                        "cwd": str(work),
                        "provider": "openai-responses",
                        "model": "gpt-6-astra",
                        "api_base": llm.url + "/v1",
                        "auth": "none",
                        "shell_mode": "fast",
                    },
                    headers=auth_hdr,
                )
                assert st == 201 and isinstance(created, dict), f"create session {i} failed: {st} {created}"
                sids.append(created["id"])

            for i, sid in enumerate(sids):
                st, resp = http_json(
                    "POST",
                    f"{base}/sessions/{sid}/turns",
                    body={"text": f"Run worker {i}"},
                    headers=auth_hdr,
                )
                assert st == 202, f"turn {i} failed: {st} {resp}"

            # Stream /events SSE from all 4 sessions in parallel
            sse_bodies: dict[str, str] = {}

            def fetch_sse(sid: str) -> None:
                st, raw = http_json("GET", f"{base}/sessions/{sid}/events", headers=auth_hdr, timeout=20.0)
                assert st == 200 and isinstance(raw, str), f"SSE failed for {sid}: {st} {raw}"
                sse_bodies[sid] = raw

            threads = [threading.Thread(target=fetch_sse, args=(sid,)) for sid in sids]
            for t in threads:
                t.start()
            for t in threads:
                t.join(timeout=25.0)
                assert not t.is_alive(), "SSE reader thread timed out"

            for sid in sids:
                body = sse_bodies[sid]
                assert "event: turn_end\n" in body, f"missing turn_end in SSE: {body[:300]}"
                st, tr = http_json("GET", f"{base}/sessions/{sid}/transcript", headers=auth_hdr)
                assert st == 200 and isinstance(tr, dict) and len(tr.get("items", [])) >= 2

            # Verify all 4 files were created by parallel bash tool calls
            for i in range(4):
                assert (work / f"w{i}.txt").read_text().strip() == f"worker_{i}"

            # Mid-turn cancel check against stalling SSE server
            stall_srv, stall_port, got_req, stop_ev, stall_t = start_stalling_sse_server()
            try:
                st, cs = http_json(
                    "POST",
                    f"{base}/sessions",
                    body={
                        "cwd": str(work),
                        "provider": "openai-responses",
                        "model": "gpt-6-astra",
                        "api_base": f"http://127.0.0.1:{stall_port}/v1",
                        "auth": "none",
                    },
                    headers=auth_hdr,
                )
                assert st == 201 and isinstance(cs, dict)
                csid = cs["id"]
                st, _ = http_json("POST", f"{base}/sessions/{csid}/turns", body={"text": "stall"}, headers=auth_hdr)
                assert st == 202
                assert got_req.wait(timeout=10.0), "stall mock did not receive request"

                # Overlapping turn -> 409
                st_ov, _ = http_json("POST", f"{base}/sessions/{csid}/turns", body={"text": "overlap"}, headers=auth_hdr)
                assert st_ov == 409, f"expected 409 on overlap, got {st_ov}"

                # Cancel -> 200 and SSE ends with interrupted
                st_c, _ = http_json("POST", f"{base}/sessions/{csid}/cancel", body={}, headers=auth_hdr)
                assert st_c == 200
                st_e, sse_raw = http_json("GET", f"{base}/sessions/{csid}/events", headers=auth_hdr, timeout=10.0)
                assert st_e == 200 and isinstance(sse_raw, str)
                assert '"status":"interrupted"' in sse_raw, f"expected interrupted status, got: {sse_raw}"
            finally:
                stop_ev.set()
                stall_srv.close()
                stall_t.join(timeout=3.0)

            # Live WebSocket steering via POST /sessions/<id>/steer
            ws_srv = mp.FakeResponsesWS([
                {
                    "output": [mp.say("Serve initial draft.")],
                    "hold": True,
                    "continue": [mp.say("Serve steered final.")],
                }
            ])
            try:
                st, ws_sess = http_json(
                    "POST",
                    f"{base}/sessions",
                    body={
                        "cwd": str(work),
                        "provider": "openai-responses",
                        "model": "gpt-6-astra",
                        "api_base": ws_srv.url + "/v1",
                        "auth": "none",
                        "ws_mode": "on",
                        "steerable": True,
                        "shell_mode": "fast",
                    },
                    headers=auth_hdr,
                )
                assert st == 201 and isinstance(ws_sess, dict), f"create ws session failed: {st} {ws_sess}"
                ws_sid = ws_sess["id"]

                st, _ = http_json(
                    "POST",
                    f"{base}/sessions/{ws_sid}/turns",
                    body={"text": "Start steerable serve turn", "steerable": True},
                    headers=auth_hdr,
                )
                assert st == 202
                assert ws_srv.holding.wait(timeout=10.0), "serve WS mock never entered hold state"

                st_st, steer_resp = http_json(
                    "POST",
                    f"{base}/sessions/{ws_sid}/steer",
                    body={"text": "pivot via serve"},
                    headers=auth_hdr,
                )
                assert st_st == 200 and isinstance(steer_resp, dict) and steer_resp.get("ok") is True

                st_ev, steer_sse = http_json(
                    "GET",
                    f"{base}/sessions/{ws_sid}/events",
                    headers=auth_hdr,
                    timeout=15.0,
                )
                assert st_ev == 200 and isinstance(steer_sse, str)
                assert "event: delivered\n" in steer_sse, f"missing delivered SSE event: {steer_sse[:400]}"
                assert '"steered":true' in steer_sse and "pivot via serve" in steer_sse
                assert "Serve steered final." in steer_sse and "event: turn_end\n" in steer_sse
                assert len(ws_srv.steers) == 1
                assert ws_srv.steers[0]["previous_response_id"] == "resp1"
                assert ws_srv.steers[0]["input"] == "pivot via serve"
            finally:
                ws_srv.close()

            # Bounded SSE ring buffer eviction -> `event: history_truncated` on replay (`since=0&follow=0`)
            trunc_events = (
                [{"type": "response.created", "response": {"id": "resp_trunc", "status": "in_progress", "output": []}}]
                + [{"type": "response.output_text.delta", "output_index": 0, "delta": "."} for _ in range(4120)]
                + [
                    {"type": "response.output_item.done", "output_index": 0, "item": mp.say("Ring overflow complete.")},
                    {
                        "type": "response.completed",
                        "response": {
                            "id": "resp_trunc",
                            "status": "completed",
                            "model": "fake",
                            "output": [],
                            "usage": {"input_tokens": 50, "output_tokens": 4120},
                        },
                    },
                ]
            )
            trunc_srv = mp.FakeResponses([("sse_events", trunc_events)])
            try:
                st, ts = http_json(
                    "POST",
                    f"{base}/sessions",
                    body={
                        "cwd": str(work),
                        "provider": "openai-responses",
                        "model": "gpt-6-astra",
                        "api_base": trunc_srv.url + "/v1",
                        "auth": "none",
                    },
                    headers=auth_hdr,
                )
                assert st == 201 and isinstance(ts, dict)
                tsid = ts["id"]

                st, _ = http_json(
                    "POST",
                    f"{base}/sessions/{tsid}/turns",
                    body={"text": "Generate >4096 streaming deltas"},
                    headers=auth_hdr,
                )
                assert st == 202

                deadline = time.time() + 15.0
                while time.time() < deadline:
                    st_g, sinfo = http_json("GET", f"{base}/sessions/{tsid}", headers=auth_hdr)
                    assert st_g == 200 and isinstance(sinfo, dict)
                    if not sinfo.get("running") and sinfo.get("status") != "idle":
                        break
                    time.sleep(0.02)
                else:
                    raise AssertionError("history_truncated turn did not finish in time")

                st_tr, sse_trunc = http_json(
                    "GET",
                    f"{base}/sessions/{tsid}/events?since=0&follow=0",
                    headers=auth_hdr,
                    timeout=15.0,
                )
                assert st_tr == 200 and isinstance(sse_trunc, str)
                assert "event: history_truncated\n" in sse_trunc, f"missing history_truncated event: {sse_trunc[:300]}"
                trunc_payload: dict | None = None
                lines = sse_trunc.splitlines()
                for idx, line in enumerate(lines):
                    if line == "event: history_truncated" and idx + 1 < len(lines) and lines[idx + 1].startswith("data: "):
                        trunc_payload = json.loads(lines[idx + 1][len("data: "):])
                        break
                assert trunc_payload is not None
                assert trunc_payload["dropped_through"] > 0
                assert trunc_payload["next_seq"] == trunc_payload["dropped_through"] + 1
                assert "event: turn_end\n" in sse_trunc
            finally:
                trunc_srv.close()
        finally:
            llm.close()
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()

        # Also test AF_UNIX socket mode (`--socket`) + 0600 permissions + HTTP round-trip
        sock_path = f"/tmp/hz-e2e-serve-{os.getpid()}.sock"
        if os.path.exists(sock_path):
            os.unlink(sock_path)
        uproc = subprocess.Popen(
            [str(HZ), "serve", "--socket", sock_path],
            cwd=str(work),
            env=base_env(home),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            deadline = time.time() + 10.0
            while not os.path.exists(sock_path) and time.time() < deadline:
                time.sleep(0.05)
            assert os.path.exists(sock_path), "AF_UNIX socket not created"
            mode = stat.S_IMODE(os.stat(sock_path).st_mode)
            assert mode == 0o600, f"expected 0600 socket mode, got {oct(mode)}"

            conn = UnixHTTPConnection(sock_path)
            conn.request("GET", "/health")
            r = conn.getresponse()
            data = json.loads(r.read().decode("utf-8"))
            conn.close()
            assert r.status == 200 and data.get("ok") is True
        finally:
            uproc.send_signal(signal.SIGTERM)
            try:
                uproc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                uproc.kill()
                uproc.wait()
            if os.path.exists(sock_path):
                os.unlink(sock_path)


def test_acp_stdio_lifecycle_and_cancel() -> None:
    print("  [2/6] `hz acp` stdio JSON-RPC 2.0 (initialize, session/new, session/prompt + bash, session/load, session/cancel) ...")
    with tempfile.TemporaryDirectory(prefix="hz-e2e-acp-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        llm = mp.FakeResponses([
            [mp.call("bash", 1, command="echo acp_ok > acp.txt")],
            [mp.say("ACP task finished.")],
        ])
        proc = subprocess.Popen(
            [
                str(HZ), "acp",
                "--provider", "openai-responses",
                "--model", "gpt-6-astra",
                "--api-base", llm.url + "/v1",
                "--auth", "none",
                "--shell-mode", "fast",
            ],
            cwd=str(work),
            env=base_env(home),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert proc.stdin is not None and proc.stdout is not None

        def send(msg: dict) -> None:
            proc.stdin.write(json.dumps(msg) + "\n")
            proc.stdin.flush()

        def recv_until_id(req_id: int) -> tuple[dict, list[dict]]:
            notifs: list[dict] = []
            while True:
                line = proc.stdout.readline()
                assert line, f"ACP stdout closed before response id={req_id}; stderr={proc.stderr.read()}"
                obj = json.loads(line)
                if obj.get("id") == req_id:
                    return obj, notifs
                notifs.append(obj)

        try:
            send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}})
            r1, _ = recv_until_id(1)
            assert r1["result"]["protocolVersion"] == 1
            assert r1["result"]["agentInfo"]["name"] == "handz"

            send({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(work)}})
            r2, _ = recv_until_id(2)
            sid = r2["result"]["sessionId"]
            assert sid

            send({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": {"sessionId": sid, "prompt": [{"type": "text", "text": "Write acp.txt"}]},
            })
            r3, notifs = recv_until_id(3)
            assert r3["result"]["stopReason"] == "end_turn", f"unexpected ACP prompt result: {r3}"
            assert (work / "acp.txt").read_text().strip() == "acp_ok"

            update_kinds = [n["params"]["update"]["sessionUpdate"] for n in notifs if n.get("method") == "session/update"]
            assert "tool_call" in update_kinds, f"missing tool_call update: {update_kinds}"
            assert "tool_call_update" in update_kinds, f"missing tool_call_update: {update_kinds}"
            assert "agent_message_chunk" in update_kinds, f"missing agent_message_chunk: {update_kinds}"

            # session/load existing session
            send({"jsonrpc": "2.0", "id": 4, "method": "session/load", "params": {"sessionId": sid, "cwd": str(work)}})
            r4, _ = recv_until_id(4)
            assert "error" not in r4, f"session/load failed: {r4}"
        finally:
            llm.close()
            proc.stdin.close()
            proc.wait(timeout=5)

        # Also test mid-turn session/cancel over stdio
        stall_srv, stall_port, got_req, stop_ev, stall_t = start_stalling_sse_server()
        cproc = subprocess.Popen(
            [
                str(HZ), "acp",
                "--provider", "openai-responses",
                "--model", "gpt-6-astra",
                "--api-base", f"http://127.0.0.1:{stall_port}/v1",
                "--auth", "none",
            ],
            cwd=str(work),
            env=base_env(home),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert cproc.stdin is not None and cproc.stdout is not None
        try:
            def csend(m: dict) -> None:
                cproc.stdin.write(json.dumps(m) + "\n")
                cproc.stdin.flush()

            csend({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}})
            assert json.loads(cproc.stdout.readline())["id"] == 1
            csend({"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": str(work)}})
            csid = json.loads(cproc.stdout.readline())["result"]["sessionId"]

            csend({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "session/prompt",
                "params": {"sessionId": csid, "prompt": [{"type": "text", "text": "Wait forever"}]},
            })
            assert got_req.wait(timeout=10.0), "ACP cancel stall server never got request"
            csend({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": csid}})

            while True:
                obj = json.loads(cproc.stdout.readline())
                if obj.get("id") == 3:
                    assert obj["result"]["stopReason"] == "cancelled", f"expected cancelled, got {obj}"
                    break
        finally:
            stop_ev.set()
            stall_srv.close()
            stall_t.join(timeout=3.0)
            cproc.stdin.close()
            cproc.wait(timeout=5)


def test_mcp_serve_stdio_and_streamable_http() -> None:
    print("  [3/6] `hz mcp-serve` stdio + Streamable HTTP (`--http`, `hz_start`/`hz_status`/`hz_steer`/`hz_cancel`) ...")
    with tempfile.TemporaryDirectory(prefix="hz-e2e-mcpsrv-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        # Non-loopback HTTP bind without --token / --allow-unauthenticated must fail closed with rc == 2
        r_mcp_refuse = subprocess.run(
            [str(HZ), "mcp-serve", "--http", "0.0.0.0:0"],
            cwd=str(work),
            env=base_env(home),
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert r_mcp_refuse.returncode == 2, (
            f"expected rc=2 for unauthenticated 0.0.0.0 mcp-serve, got {r_mcp_refuse.returncode}: {r_mcp_refuse.stderr}"
        )
        assert "--token" in r_mcp_refuse.stderr, f"expected --token hint in stderr: {r_mcp_refuse.stderr!r}"

        # Authenticated Streamable HTTP (`--http 127.0.0.1:<port> --token SECRET`):
        # enforces Bearer auth (401 missing/wrong, 200 valid) and resists false-positive `"initialize"` params
        auth_port = pick_free_port()
        mcp_token = "SECRET"
        aproc = subprocess.Popen(
            [str(HZ), "mcp-serve", "--http", f"127.0.0.1:{auth_port}", "--token", mcp_token],
            cwd=str(work),
            env=base_env(home),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        abase = f"http://127.0.0.1:{auth_port}"
        mcp_auth_hdr = {"Authorization": f"Bearer {mcp_token}"}
        try:
            wait_for_health(f"{abase}/health")

            init_req = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}
            list_req = {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}
            fp_ping_req = {
                "jsonrpc": "2.0",
                "id": 3,
                "method": "ping",
                "params": {"note": '"method":"initialize"', "hint": "initialize"},
            }
            fp_list_req = {
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/list",
                "params": {"note": '"method":"initialize"', "hint": "initialize"},
            }

            # Missing or wrong Bearer token -> 401 (including false-positive "initialize" payload)
            st_no_auth, _, _ = http_json_with_headers("POST", f"{abase}/mcp", body=init_req)
            assert st_no_auth == 401, f"expected 401 without Authorization header, got {st_no_auth}"
            st_bad_auth, _, _ = http_json_with_headers(
                "POST", f"{abase}/mcp", body=list_req, headers={"Authorization": "Bearer WRONG"}
            )
            assert st_bad_auth == 401, f"expected 401 with wrong bearer token, got {st_bad_auth}"
            st_fp_unauth, _, _ = http_json_with_headers("POST", f"{abase}/mcp", body=fp_ping_req)
            assert st_fp_unauth == 401, f"expected 401 for unauthenticated false-positive payload, got {st_fp_unauth}"

            # Valid Bearer token -> 200 on initialize and tools/list
            st_init, r_init_a, hdr_init = http_json_with_headers(
                "POST", f"{abase}/mcp", body=init_req, headers=mcp_auth_hdr
            )
            assert st_init == 200 and isinstance(r_init_a, dict)
            assert r_init_a["result"]["serverInfo"]["name"] == "handz"
            sid_init = hdr_init.get("mcp-session-id", "")
            assert sid_init, f"missing Mcp-Session-Id on initialize: {hdr_init}"

            st_list, r_list_a, hdr_list = http_json_with_headers(
                "POST", f"{abase}/mcp", body=list_req, headers=mcp_auth_hdr
            )
            assert st_list == 200 and isinstance(r_list_a, dict)
            assert any(t["name"] == "hz_run" for t in r_list_a["result"]["tools"])
            sid_default = hdr_list.get("mcp-session-id", "")
            assert sid_default and sid_default != sid_init, (
                f"expected initialize to mint fresh UUID distinct from default session id: {sid_init!r} vs {sid_default!r}"
            )

            # False-positive JSON-RPC bodies containing "initialize" inside string parameters must NOT
            # mis-classify as initialize (keep default session id and return ping / tools/list responses)
            st_fp_p, r_fp_p, hdr_fp_p = http_json_with_headers(
                "POST", f"{abase}/mcp", body=fp_ping_req, headers=mcp_auth_hdr
            )
            assert st_fp_p == 200 and isinstance(r_fp_p, dict) and r_fp_p.get("result") == {}
            assert hdr_fp_p.get("mcp-session-id") == sid_default, (
                f"false-positive ping mis-classified as initialize: {hdr_fp_p.get('mcp-session-id')!r} != {sid_default!r}"
            )

            st_fp_l, r_fp_l, hdr_fp_l = http_json_with_headers(
                "POST", f"{abase}/mcp", body=fp_list_req, headers=mcp_auth_hdr
            )
            assert st_fp_l == 200 and isinstance(r_fp_l, dict)
            assert "tools" in r_fp_l.get("result", {}) and "serverInfo" not in r_fp_l.get("result", {})
            assert hdr_fp_l.get("mcp-session-id") == sid_default, (
                f"false-positive tools/list mis-classified as initialize: {hdr_fp_l.get('mcp-session-id')!r} != {sid_default!r}"
            )
        finally:
            aproc.send_signal(signal.SIGTERM)
            try:
                aproc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                aproc.kill()
                aproc.wait()

        llm = mp.FakeResponses([
            [mp.call("bash", 1, command="echo mcp_srv_ok > ms.txt")],
            [mp.say("MCP server completed task.")],
        ])
        proc = subprocess.Popen(
            [str(HZ), "mcp-serve"],
            cwd=str(work),
            env=base_env(home),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert proc.stdin is not None and proc.stdout is not None
        try:
            def call(m: dict) -> dict:
                proc.stdin.write(json.dumps(m) + "\n")
                proc.stdin.flush()
                line = proc.stdout.readline()
                assert line, f"mcp-serve stdout closed; stderr={proc.stderr.read()}"
                return json.loads(line)

            init_r = call({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
            assert init_r["result"]["serverInfo"]["name"] == "handz"
            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
            proc.stdin.flush()

            tl = call({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
            tool_names = {t["name"] for t in tl["result"]["tools"]}
            assert {"hz_run", "hz_start", "hz_status", "hz_steer", "hz_cancel"} <= tool_names

            run_r = call({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {
                    "name": "hz_run",
                    "arguments": {
                        "task": "Write ms.txt",
                        "cwd": str(work),
                        "provider": "openai-responses",
                        "model": "gpt-6-astra",
                        "api_base": llm.url + "/v1",
                        "auth": "none",
                        "shell_mode": "fast",
                    },
                },
            })
            res = run_r["result"]
            assert res.get("isError") is False, f"hz_run failed: {run_r}"
            assert "MCP server completed task." in res["content"][0]["text"]
            assert (work / "ms.txt").read_text().strip() == "mcp_srv_ok"
        finally:
            llm.close()
            proc.stdin.close()
            proc.wait(timeout=5)

        # Streamable HTTP (`--http`) with hz_start -> hz_status -> hz_cancel
        port = pick_free_port()
        stall_srv, stall_port, got_req, stop_ev, stall_t = start_stalling_sse_server()
        hproc = subprocess.Popen(
            [str(HZ), "mcp-serve", "--http", f"127.0.0.1:{port}"],
            cwd=str(work),
            env=base_env(home),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        base = f"http://127.0.0.1:{port}"
        try:
            wait_for_health(f"{base}/health")
            st, r_init = http_json("POST", f"{base}/mcp", body={"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
            assert st == 200 and isinstance(r_init, dict) and r_init["result"]["serverInfo"]["name"] == "handz"

            st, r_start = http_json(
                "POST",
                f"{base}/mcp",
                body={
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {
                        "name": "hz_start",
                        "arguments": {
                            "task": "long job",
                            "cwd": str(work),
                            "provider": "openai-responses",
                            "model": "gpt-6-astra",
                            "api_base": f"http://127.0.0.1:{stall_port}/v1",
                            "auth": "none",
                        },
                    },
                },
            )
            assert st == 200 and isinstance(r_start, dict)
            job_info = json.loads(r_start["result"]["content"][0]["text"])
            job_id = job_info["job_id"]
            assert got_req.wait(timeout=10.0)

            st, r_stat = http_json(
                "POST",
                f"{base}/mcp",
                body={"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "hz_status", "arguments": {"job_id": job_id}}},
            )
            assert st == 200 and isinstance(r_stat, dict)
            stat_obj = json.loads(r_stat["result"]["content"][0]["text"])
            assert stat_obj["status"] == "running" and stat_obj["done"] is False, f"unexpected status: {stat_obj}"

            st, r_can = http_json(
                "POST",
                f"{base}/mcp",
                body={"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "hz_cancel", "arguments": {"job_id": job_id}}},
            )
            assert st == 200 and isinstance(r_can, dict) and r_can["result"].get("isError") is False
        finally:
            stop_ev.set()
            stall_srv.close()
            stall_t.join(timeout=3.0)
            hproc.send_signal(signal.SIGTERM)
            try:
                hproc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                hproc.kill()
                hproc.wait()

        # Streamable HTTP (`--http`) live WebSocket steering via `hz_start` -> `hz_steer` -> `hz_status`
        home_steer = root / "home_steer"
        home_steer.mkdir()
        (home_steer / "config.json").write_text(json.dumps({"ws_mode": "on"}), encoding="utf-8")
        steer_port = pick_free_port()
        ws_srv = mp.FakeResponsesWS([
            {
                "output": [mp.say("MCP initial draft.")],
                "hold": True,
                "continue": [mp.say("MCP steered final.")],
            }
        ])
        sproc = subprocess.Popen(
            [str(HZ), "mcp-serve", "--http", f"127.0.0.1:{steer_port}"],
            cwd=str(work),
            env=base_env(home_steer),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        sbase = f"http://127.0.0.1:{steer_port}"
        try:
            wait_for_health(f"{sbase}/health")
            st, r_start = http_json(
                "POST",
                f"{sbase}/mcp",
                body={
                    "jsonrpc": "2.0",
                    "id": 10,
                    "method": "tools/call",
                    "params": {
                        "name": "hz_start",
                        "arguments": {
                            "task": "steerable mcp job",
                            "cwd": str(work),
                            "provider": "openai-responses",
                            "model": "gpt-6-astra",
                            "api_base": ws_srv.url + "/v1",
                            "auth": "none",
                            "steerable": True,
                        },
                    },
                },
            )
            assert st == 200 and isinstance(r_start, dict) and r_start["result"].get("isError") is False
            sjob_id = json.loads(r_start["result"]["content"][0]["text"])["job_id"]
            assert ws_srv.holding.wait(timeout=10.0), "MCP steer WS server never entered hold state"

            st, r_steer = http_json(
                "POST",
                f"{sbase}/mcp",
                body={
                    "jsonrpc": "2.0",
                    "id": 11,
                    "method": "tools/call",
                    "params": {"name": "hz_steer", "arguments": {"job_id": sjob_id, "text": "pivot via mcp"}},
                },
            )
            assert st == 200 and isinstance(r_steer, dict) and r_steer["result"].get("isError") is False
            steer_obj = json.loads(r_steer["result"]["content"][0]["text"])
            assert steer_obj == {"job_id": sjob_id, "steered": True}

            final_stat: dict = {}
            deadline = time.time() + 15.0
            while time.time() < deadline:
                st, r_stat = http_json(
                    "POST",
                    f"{sbase}/mcp",
                    body={"jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": {"name": "hz_status", "arguments": {"job_id": sjob_id}}},
                )
                assert st == 200 and isinstance(r_stat, dict)
                final_stat = json.loads(r_stat["result"]["content"][0]["text"])
                if final_stat.get("done"):
                    break
                time.sleep(0.02)
            assert final_stat.get("done") is True, f"MCP steered job did not finish: {final_stat}"
            assert final_stat.get("status") == "done", f"unexpected MCP steered status: {final_stat}"
            assert "MCP steered final." in final_stat.get("summary", "")
            assert len(ws_srv.steers) == 1
            assert ws_srv.steers[0]["previous_response_id"] == "resp1"
            assert ws_srv.steers[0]["input"] == "pivot via mcp"
        finally:
            ws_srv.close()
            sproc.send_signal(signal.SIGTERM)
            try:
                sproc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                sproc.kill()
                sproc.wait()


def test_mcp_client_driving_real_mcp_serve() -> None:
    print("  [4/6] `hz mcp` client -> real `hz mcp-serve` (stdio, persistent AF_UNIX daemon, Streamable HTTP) ...")
    with tempfile.TemporaryDirectory(prefix="hz-e2e-mcpcli-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()
        env = base_env(home)

        def run(args: list[str]) -> subprocess.CompletedProcess:
            return subprocess.run([str(HZ), *args], cwd=str(work), env=env, capture_output=True, text=True, timeout=20)

        # 1. Stdio MCP server (hz mcp-serve!)
        r = run(["mcp", "add", "local_hz", "--", str(HZ), "mcp-serve"])
        assert r.returncode == 0, f"mcp add failed: {r.stderr}"
        r = run(["mcp", "list"])
        assert r.returncode == 0 and "local_hz" in r.stdout

        r = run(["mcp", "tools", "local_hz", "--json"])
        assert r.returncode == 0, f"mcp tools failed: {r.stderr}"
        tools = json.loads(r.stdout)
        assert any(t["name"] == "hz_run" for t in tools)

        # Invoke real hz_run via `hz mcp call`!
        llm = mp.FakeResponses([
            [mp.call("bash", 1, command="echo via_mcp_client > cli_mcp.txt")],
            [mp.say("Delegated via hz mcp!")],
        ])
        try:
            call_args = json.dumps({
                "task": "Write cli_mcp.txt",
                "cwd": str(work),
                "provider": "openai-responses",
                "model": "gpt-6-astra",
                "api_base": llm.url + "/v1",
                "auth": "none",
                "shell_mode": "fast",
            })
            r = run(["mcp", "call", "local_hz", "hz_run", call_args])
            assert r.returncode == 0, f"mcp call failed: {r.stderr}\n{r.stdout}"
            assert "Delegated via hz mcp!" in r.stdout
            assert (work / "cli_mcp.txt").read_text().strip() == "via_mcp_client"
        finally:
            llm.close()

        # 2. Persistent AF_UNIX daemon (`--persistent`)
        r = run(["mcp", "add", "warm_hz", "--persistent", "--", str(HZ), "mcp-serve"])
        assert r.returncode == 0, f"mcp add --persistent failed: {r.stderr}"
        r1 = run(["mcp", "tools", "warm_hz"])
        assert r1.returncode == 0 and "hz_run" in r1.stdout, f"persistent tools #1 failed: {r1.stderr}"
        r2 = run(["mcp", "tools", "warm_hz", "hz_run"])
        assert r2.returncode == 0 and "task" in r2.stdout, f"persistent tools #2 failed: {r2.stderr}"

        # Clean up persistent daemon socket whether stored under home/mcp/ or /tmp/hz-mcp-* fallback
        sock_candidates: list[Path] = []
        mcp_dir = home / "mcp"
        if mcp_dir.is_dir():
            sock_candidates.extend(mcp_dir.glob("*.sock"))
        sock_candidates.extend(Path("/tmp").glob(f"hz-mcp-{os.getuid()}-*.sock"))
        for sp in sock_candidates:
            if not sp.exists():
                continue
            mode = stat.S_IMODE(os.stat(sp).st_mode)
            assert mode == 0o600, f"expected 0600 persistent mcp socket, got {oct(mode)}"
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                s.connect(str(sp))
                s.sendall(b'{"op":"stop"}\n')
                s.recv(256)
            except OSError:
                pass
            finally:
                s.close()

        # 3. Streamable HTTP MCP server (`hz mcp-serve --http`)
        port = pick_free_port()
        hproc = subprocess.Popen(
            [str(HZ), "mcp-serve", "--http", f"127.0.0.1:{port}"],
            cwd=str(work),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            wait_for_health(f"http://127.0.0.1:{port}/health")
            r = run(["mcp", "add", "http_hz", "--url", f"http://127.0.0.1:{port}/mcp"])
            assert r.returncode == 0, f"mcp add --url failed: {r.stderr}"
            r = run(["mcp", "tools", "http_hz", "--json"])
            assert r.returncode == 0, f"mcp tools http failed: {r.stderr}"
            htools = json.loads(r.stdout)
            assert any(t["name"] == "hz_start" for t in htools)

            r = run(["mcp", "remove", "http_hz"])
            assert r.returncode == 0
        finally:
            hproc.send_signal(signal.SIGTERM)
            try:
                hproc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                hproc.kill()
                hproc.wait()


def test_rpc_stdio_ndjson() -> None:
    print("  [5/6] `hz rpc` stdio NDJSON (ping, create, submit + bash + events, status, steer, cancel, shutdown) ...")
    with tempfile.TemporaryDirectory(prefix="hz-e2e-rpc-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        llm = mp.FakeResponses([
            [mp.call("bash", 1, command="echo rpc_ok > rpc.txt")],
            [mp.say("RPC turn finished.")],
        ])
        proc = subprocess.Popen(
            [str(HZ), "rpc"],
            cwd=str(work),
            env=base_env(home),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        assert proc.stdin is not None and proc.stdout is not None
        try:
            def send(obj: dict) -> None:
                proc.stdin.write(json.dumps(obj) + "\n")
                proc.stdin.flush()

            def recv_id(req_id: int) -> tuple[dict, list[dict]]:
                events: list[dict] = []
                while True:
                    line = proc.stdout.readline()
                    assert line, f"rpc stdout closed; stderr={proc.stderr.read()}"
                    obj = json.loads(line)
                    if obj.get("id") == req_id:
                        return obj, events
                    events.append(obj)

            send({"id": 1, "op": "ping"})
            r1, _ = recv_id(1)
            assert r1["ok"] is True and r1["pong"] is True

            send({
                "id": 2,
                "op": "create",
                "cwd": str(work),
                "provider": "openai-responses",
                "model": "gpt-6-astra",
                "api_base": llm.url + "/v1",
                "auth": "none",
                "shell_mode": "fast",
            })
            r2, _ = recv_id(2)
            assert r2["ok"] is True
            sid = r2["session_id"]

            send({"id": 3, "op": "submit", "session_id": sid, "text": "Write rpc.txt"})
            r3, evs = recv_id(3)
            assert r3["ok"] is True and r3["status"] == "replied", f"rpc submit failed: {r3}"
            assert "RPC turn finished." in r3["summary"]
            assert (work / "rpc.txt").read_text().strip() == "rpc_ok"
            ev_names = {e.get("event") for e in evs if e.get("type") == "event"}
            assert {"model_call", "tool_start", "tool_end", "stream_text_delta"} <= ev_names, f"missing rpc events: {ev_names}"

            send({"id": 4, "op": "status", "session_id": sid})
            r4, _ = recv_id(4)
            assert r4["ok"] is True and r4["running"] is False and r4["status"] == "replied"

            # Live WebSocket steer over `hz rpc`
            ws_srv = mp.FakeResponsesWS([
                {
                    "output": [mp.say("RPC initial draft.")],
                    "hold": True,
                    "continue": [mp.say("RPC steered final.")],
                }
            ])
            try:
                send({
                    "id": 10,
                    "op": "create",
                    "cwd": str(work),
                    "provider": "openai-responses",
                    "model": "gpt-6-astra",
                    "api_base": ws_srv.url + "/v1",
                    "auth": "none",
                    "ws_mode": "on",
                    "shell_mode": "fast",
                })
                r10, _ = recv_id(10)
                assert r10["ok"] is True
                ws_sid = r10["session_id"]

                send({"id": 11, "op": "submit", "session_id": ws_sid, "text": "Draft via rpc", "steerable": True})
                assert ws_srv.holding.wait(timeout=10.0), "RPC WS mock never entered hold state"

                send({"id": 12, "op": "steer", "session_id": ws_sid, "text": "pivot via rpc"})
                steer_replies: dict[int, dict] = {}
                steer_events: list[dict] = []
                while 11 not in steer_replies or 12 not in steer_replies:
                    line = proc.stdout.readline()
                    assert line, f"rpc stdout closed during steer; stderr={proc.stderr.read()}"
                    obj = json.loads(line)
                    if obj.get("id") in (11, 12):
                        steer_replies[obj["id"]] = obj
                    else:
                        steer_events.append(obj)
                assert steer_replies[12]["ok"] is True and steer_replies[12].get("steered") is True
                assert steer_replies[11]["ok"] is True and steer_replies[11]["status"] == "replied"
                assert "RPC steered final." in steer_replies[11]["summary"]
                assert any(e.get("event") == "delivered" and "pivot via rpc" in e.get("text", "") for e in steer_events)
                assert len(ws_srv.steers) == 1
                assert ws_srv.steers[0]["previous_response_id"] == "resp1"
                assert ws_srv.steers[0]["input"] == "pivot via rpc"
            finally:
                ws_srv.close()

            # Mid-turn cancel over `hz rpc`
            stall_srv, stall_port, got_req, stop_ev, stall_t = start_stalling_sse_server()
            try:
                send({
                    "id": 20,
                    "op": "create",
                    "cwd": str(work),
                    "provider": "openai-responses",
                    "model": "gpt-6-astra",
                    "api_base": f"http://127.0.0.1:{stall_port}/v1",
                    "auth": "none",
                })
                r20, _ = recv_id(20)
                assert r20["ok"] is True
                can_sid = r20["session_id"]

                send({"id": 21, "op": "submit", "session_id": can_sid, "text": "Wait forever"})
                assert got_req.wait(timeout=10.0), "RPC cancel stall server never got request"

                send({"id": 22, "op": "cancel", "session_id": can_sid})
                can_replies: dict[int, dict] = {}
                while 21 not in can_replies or 22 not in can_replies:
                    line = proc.stdout.readline()
                    assert line, f"rpc stdout closed during cancel; stderr={proc.stderr.read()}"
                    obj = json.loads(line)
                    if obj.get("id") in (21, 22):
                        can_replies[obj["id"]] = obj
                assert can_replies[22]["ok"] is True and can_replies[22].get("cancelled") is True
                assert can_replies[21]["ok"] is True and can_replies[21]["status"] == "interrupted"
            finally:
                stop_ev.set()
                stall_srv.close()
                stall_t.join(timeout=3.0)

            send({"id": 30, "op": "shutdown"})
            r30, _ = recv_id(30)
            assert r30["ok"] is True and r30["shutting_down"] is True
        finally:
            llm.close()
            proc.stdin.close()
            proc.wait(timeout=5)


def test_phase1_host_resilience_regressions() -> None:
    print(
        "  [6/6] Host resilience regressions (`hz serve` loopback Origin/Host 403 + SSE disconnect slot-reclaim + "
        "cwd filter + idle steer + `yes | head -n 1`, `hz mcp-serve` Origin/Host 403 + `hz_status` live/final usage + "
        "SIGINT/SIGTERM during `hz_run`, `hz mcp` daemon SIGPIPE & concurrent start) ..."
    )
    with tempfile.TemporaryDirectory(prefix="hz-e2e-p1-") as td:
        root = Path(td)
        home = root / "home"
        work_a = root / "work_a"
        work_b = root / "work_b"
        work_a.mkdir()
        work_b.mkdir()
        env = base_env(home)

        # (a) `hz serve`: SSE abrupt-disconnect >64 slot-reclaim, GET /sessions?cwd=..., idle steer 409,
        #     and `yes | head -n 1` child pipeline (proving SIGPIPE is not leaked as SIG_IGN to child bash).
        llm = mp.FakeResponses([
            [mp.call("bash", 1, command="yes | head -n 1")],
            [mp.say("pipeline ok")],
        ])
        port = pick_free_port()
        sproc = subprocess.Popen(
            [str(HZ), "serve", "--host", "127.0.0.1", "--port", str(port)],
            cwd=str(work_a),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        base = f"http://127.0.0.1:{port}"
        try:
            wait_for_health(f"{base}/health")

            # Unauthenticated loopback CSRF & DNS-rebinding guard:
            # reject non-loopback Origin and non-loopback Host with 403 forbidden_origin,
            # while allowing normal requests with Host: 127.0.0.1:<port> and no Origin.
            st_bad_origin, bad_origin_body = http_json(
                "GET",
                f"{base}/sessions",
                headers={"Origin": "https://evil.com"},
            )
            assert st_bad_origin == 403 and bad_origin_body == {"error": "forbidden_origin"}, (
                f"expected 403 forbidden_origin for Origin: https://evil.com on hz serve, got {st_bad_origin} {bad_origin_body}"
            )
            st_bad_origin_post, bad_origin_post_body = http_json(
                "POST",
                f"{base}/sessions",
                body={"cwd": str(work_a)},
                headers={"Origin": "https://evil.com"},
            )
            assert st_bad_origin_post == 403 and bad_origin_post_body == {"error": "forbidden_origin"}, (
                f"expected 403 forbidden_origin for POST with Origin: https://evil.com, got {st_bad_origin_post} {bad_origin_post_body}"
            )

            hconn = http.client.HTTPConnection("127.0.0.1", port, timeout=5.0)
            try:
                hconn.putrequest("GET", "/sessions", skip_host=True)
                hconn.putheader("Host", "evil.com:8765")
                hconn.putheader("Connection", "close")
                hconn.endheaders()
                hresp = hconn.getresponse()
                hbody_raw = hresp.read().decode("utf-8", errors="replace")
                assert hresp.status == 403 and json.loads(hbody_raw) == {"error": "forbidden_origin"}, (
                    f"expected 403 forbidden_origin for Host: evil.com:8765 on hz serve, got {hresp.status} {hbody_raw!r}"
                )
            finally:
                hconn.close()

            st_norm, norm_body = http_json(
                "GET",
                f"{base}/sessions",
                headers={"Host": f"127.0.0.1:{port}"},
            )
            assert st_norm == 200 and isinstance(norm_body, dict), (
                f"expected 200 for normal loopback request without Origin, got {st_norm} {norm_body}"
            )

            st_a, sa = http_json(
                "POST",
                f"{base}/sessions",
                body={
                    "cwd": str(work_a),
                    "provider": "openai-responses",
                    "model": "gpt-6-astra",
                    "api_base": llm.url + "/v1",
                    "auth": "none",
                    "shell_mode": "fast",
                },
            )
            assert st_a == 201 and isinstance(sa, dict), f"create session A failed: {st_a} {sa}"
            sid_a = sa["id"]

            st_b, sb = http_json(
                "POST",
                f"{base}/sessions",
                body={
                    "cwd": str(work_b),
                    "provider": "openai-responses",
                    "model": "gpt-6-astra",
                    "api_base": llm.url + "/v1",
                    "auth": "none",
                    "shell_mode": "fast",
                },
            )
            assert st_b == 201 and isinstance(sb, dict), f"create session B failed: {st_b} {sb}"
            sid_b = sb["id"]

            # GET /sessions?cwd=<work_a> must not re-add filtered-out in-memory session B
            q_cwd = urllib.parse.quote(str(work_a), safe="")
            st_f, flist = http_json("GET", f"{base}/sessions?cwd={q_cwd}")
            assert st_f == 200 and isinstance(flist, dict), f"filtered list failed: {st_f} {flist}"
            fids = {item["id"] for item in flist.get("sessions", [])}
            assert sid_a in fids and sid_b not in fids, (
                f"expected only {sid_a} for cwd={work_a}, got {fids}"
            )

            # POST /sessions/<id>/steer on idle session must fail with 409 Conflict
            st_idle_steer, _ = http_json("POST", f"{base}/sessions/{sid_a}/steer", body={"text": "idle"})
            assert st_idle_steer == 409, f"expected 409 on idle steer, got {st_idle_steer}"

            # Open and abruptly close 72 (> MAX_CONCURRENT_CONNS=64) SSE follow connections in 3 waves
            for wave in range(3):
                conns: list[socket.socket] = []
                try:
                    for _ in range(24):
                        c = socket.create_connection(("127.0.0.1", port), timeout=5.0)
                        c.settimeout(5.0)
                        c.sendall(
                            f"GET /sessions/{sid_a}/events?follow=1 HTTP/1.1\r\n"
                            f"Host: 127.0.0.1:{port}\r\n\r\n".encode("ascii")
                        )
                        hdr = b""
                        while b"\r\n\r\n" not in hdr:
                            chunk = c.recv(1024)
                            assert chunk, f"SSE header closed early in wave {wave}"
                            hdr += chunk
                        assert b"200 OK" in hdr, (
                            f"expected 200 OK on SSE connect in wave {wave}, got {hdr[:120]!r}"
                        )
                        conns.append(c)
                finally:
                    for c in conns:
                        try:
                            c.close()
                        except OSError:
                            pass
                time.sleep(0.6)

            # Server must still accept requests (slots were reclaimed, not wedged at 503)
            st_h, hbody = http_json("GET", f"{base}/health", timeout=5.0)
            assert st_h == 200 and isinstance(hbody, dict) and hbody.get("ok") is True, (
                f"health failed after 72 abrupt SSE disconnects: {st_h} {hbody}"
            )
            st_l, lbody = http_json("GET", f"{base}/sessions", timeout=5.0)
            assert st_l == 200 and isinstance(lbody, dict), f"sessions failed after SSE churn: {st_l} {lbody}"

            # `yes | head -n 1` child bash pipeline under `hz serve` must complete cleanly with exit 0
            st_t, _ = http_json("POST", f"{base}/sessions/{sid_a}/turns", body={"text": "run yes pipeline"})
            assert st_t == 202
            st_ev, ev_raw = http_json("GET", f"{base}/sessions/{sid_a}/events", timeout=15.0)
            assert st_ev == 200 and isinstance(ev_raw, str)
            assert "event: turn_end\n" in ev_raw and "pipeline ok" in ev_raw, (
                f"yes | head -n 1 turn under hz serve failed: {ev_raw[:400]}"
            )
            assert len(llm.requests) == 2, f"expected 2 LLM requests, got {len(llm.requests)}"
            req2_str = json.dumps(llm.requests[1])
            assert "y\\n[exit 0" in req2_str, f"expected clean exit 0 from `yes | head -n 1`, got: {req2_str[:400]}"
        finally:
            llm.close()
            sproc.send_signal(signal.SIGTERM)
            try:
                sproc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                sproc.kill()
                sproc.wait()

        # (b) SIGINT and SIGTERM during an active blocking `hz_run` on `hz mcp-serve --http`
        for sig in (signal.SIGINT, signal.SIGTERM):
            mport = pick_free_port()
            stall_srv, stall_port, got_req, stop_ev, stall_t = start_stalling_sse_server()
            mproc = subprocess.Popen(
                [str(HZ), "mcp-serve", "--http", f"127.0.0.1:{mport}"],
                cwd=str(work_a),
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            mbase = f"http://127.0.0.1:{mport}"
            req_done = threading.Event()

            def fire_hz_run() -> None:
                try:
                    http_json(
                        "POST",
                        f"{mbase}/mcp",
                        body={
                            "jsonrpc": "2.0",
                            "id": 99,
                            "method": "tools/call",
                            "params": {
                                "name": "hz_run",
                                "arguments": {
                                    "task": "stalled sync run",
                                    "cwd": str(work_a),
                                    "provider": "openai-responses",
                                    "model": "gpt-6-astra",
                                    "api_base": f"http://127.0.0.1:{stall_port}/v1",
                                    "auth": "none",
                                },
                            },
                        },
                        timeout=15.0,
                    )
                except Exception:
                    pass
                finally:
                    req_done.set()

            rt = threading.Thread(target=fire_hz_run, daemon=True)
            try:
                wait_for_health(f"{mbase}/health")
                rt.start()
                assert got_req.wait(timeout=10.0), f"stalling server never got hz_run request ({sig.name})"

                t_sig = time.monotonic()
                mproc.send_signal(sig)
                try:
                    mproc.wait(timeout=4.0)
                except subprocess.TimeoutExpired:
                    mproc.kill()
                    mproc.wait()
                    raise AssertionError(f"hz mcp-serve --http hung >4s on {sig.name} during active hz_run")
                elapsed = time.monotonic() - t_sig
                assert elapsed < 4.0, f"hz mcp-serve took too long ({elapsed:.2f}s) to exit on {sig.name}"
            finally:
                stop_ev.set()
                stall_srv.close()
                stall_t.join(timeout=3.0)
                rt.join(timeout=3.0)
                if mproc.poll() is None:
                    mproc.kill()
                    mproc.wait()

        # (c) `hz mcp` persistent daemon: concurrent start + SIGPIPE / abrupt client disconnect resilience
        mock_mcp = root / "mock_sigpipe_mcp.py"
        mock_mcp.write_text(
            "import json, sys, time\n"
            "for line in sys.stdin:\n"
            "    line = line.strip()\n"
            "    if not line:\n"
            "        continue\n"
            "    msg = json.loads(line)\n"
            "    mid = msg.get('id')\n"
            "    method = msg.get('method', '')\n"
            "    if mid is None:\n"
            "        continue\n"
            "    if method == 'initialize':\n"
            "        res = {'protocolVersion': '2025-06-18', 'capabilities': {'tools': {}}, "
            "'serverInfo': {'name': 'mock-sigpipe', 'version': '1.0'}}\n"
            "    elif method == 'tools/list':\n"
            "        res = {'tools': [{'name': 'slow_echo', 'description': 'Slow big echo', "
            "'inputSchema': {'type': 'object'}}]}\n"
            "    elif method == 'tools/call':\n"
            "        args = (msg.get('params') or {}).get('arguments') or {}\n"
            "        if not args.get('fast'):\n"
            "            time.sleep(0.25)\n"
            "            payload = 'X' * (64 * 1024)\n"
            "        else:\n"
            "            payload = 'fast-ok'\n"
            "        res = {'content': [{'type': 'text', 'text': payload}], 'isError': False}\n"
            "    else:\n"
            "        res = {}\n"
            "    sys.stdout.write(json.dumps({'jsonrpc': '2.0', 'id': mid, 'result': res}) + '\\n')\n"
            "    sys.stdout.flush()\n",
            encoding="utf-8",
        )

        def run_mcp(args: list[str]) -> subprocess.CompletedProcess:
            return subprocess.run(
                [str(HZ), *args], cwd=str(work_a), env=env, capture_output=True, text=True, timeout=20
            )

        r_bogus = run_mcp(["mcp", "list", "--bogus"])
        assert r_bogus.returncode == 2, f"expected rc=2 for `hz mcp list --bogus`, got {r_bogus.returncode}: {r_bogus.stderr}"

        before_tmp_socks = set(Path("/tmp").glob(f"hz-mcp-{os.getuid()}-*.sock"))
        r_add = run_mcp(["mcp", "add", "sigpipe_srv", "--persistent", "--", sys.executable, str(mock_mcp)])
        assert r_add.returncode == 0, f"mcp add sigpipe_srv failed: {r_add.stderr}"

        sock_path: Path | None = None
        try:
            # Concurrent start: 4 parallel `hz mcp tools` invocations against the fresh persistent server
            conc_results: list[subprocess.CompletedProcess | None] = [None] * 4

            def worker(idx: int) -> None:
                conc_results[idx] = run_mcp(["mcp", "tools", "sigpipe_srv", "--json"])

            wthreads = [threading.Thread(target=worker, args=(i,)) for i in range(4)]
            for wt in wthreads:
                wt.start()
            for wt in wthreads:
                wt.join(timeout=25.0)
                assert not wt.is_alive(), "concurrent hz mcp tools timed out"

            for idx, cr in enumerate(conc_results):
                assert cr is not None and cr.returncode == 0, (
                    f"concurrent mcp tools #{idx} failed: rc={cr.returncode if cr else None} stderr={cr.stderr if cr else None}"
                )
                tlist = json.loads(cr.stdout)
                assert any(t["name"] == "slow_echo" for t in tlist), f"missing slow_echo in worker #{idx}: {tlist}"

            # Locate the persistent daemon AF_UNIX socket
            mcp_dir = home / "mcp"
            candidates = list(mcp_dir.glob("*.sock")) if mcp_dir.is_dir() else []
            if not candidates:
                after_tmp_socks = set(Path("/tmp").glob(f"hz-mcp-{os.getuid()}-*.sock"))
                candidates = sorted(after_tmp_socks - before_tmp_socks)
            assert len(candidates) >= 1, f"could not locate persistent daemon socket in {mcp_dir} or /tmp"
            sock_path = candidates[0]
            st_sock = os.stat(sock_path)
            assert stat.S_IMODE(st_sock.st_mode) == 0o600
            orig_ino = st_sock.st_ino

            # Send 3 slow large-response calls directly over AF_UNIX and abruptly close before reading -> EPIPE/SIGPIPE
            for _ in range(3):
                cs = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                cs.connect(str(sock_path))
                cs.sendall(b'{"op":"call","tool":"slow_echo","args":{}}\n')
                cs.close()
            time.sleep(0.6)

            # Original daemon MUST still be alive (same inode) and serving requests cleanly
            r_after_tools = run_mcp(["mcp", "tools", "sigpipe_srv", "--json"])
            assert r_after_tools.returncode == 0, f"mcp tools failed after SIGPIPE churn: {r_after_tools.stderr}"
            r_after_call = run_mcp(["mcp", "call", "sigpipe_srv", "slow_echo", '{"fast":true}'])
            assert r_after_call.returncode == 0 and "fast-ok" in r_after_call.stdout, (
                f"mcp call failed after SIGPIPE churn: {r_after_call.stderr}\n{r_after_call.stdout}"
            )
            assert sock_path.exists() and os.stat(sock_path).st_ino == orig_ino, (
                "persistent MCP daemon died/respawned on client disconnect/SIGPIPE (socket inode changed)"
            )
        finally:
            if sock_path is not None and sock_path.exists():
                cs = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    cs.connect(str(sock_path))
                    cs.sendall(b'{"op":"stop"}\n')
                    cs.recv(256)
                except OSError:
                    pass
                finally:
                    cs.close()

        # (d) Unauthenticated loopback `hz mcp-serve --http`: reject Origin: https://evil.com (and Host: evil.com:8765)
        #     with 403 forbidden_origin, and verify `hz_status` reports populated live & final `usage` fields
        #     (input_tokens, cached_tokens, output_tokens, reasoning_tokens, cost_usd).
        uport = pick_free_port()
        turn2_entered = threading.Event()
        release_turn2 = threading.Event()
        turn1_usage = {
            "input_tokens": 1200,
            "input_tokens_details": {"cached_tokens": 300},
            "output_tokens": 80,
            "output_tokens_details": {"reasoning_tokens": 25},
        }
        turn2_usage = {
            "input_tokens": 1500,
            "input_tokens_details": {"cached_tokens": 900},
            "output_tokens": 40,
            "output_tokens_details": {"reasoning_tokens": 10},
        }

        def hold_turn2(_body: dict) -> dict:
            turn2_entered.set()
            release_turn2.wait(timeout=10.0)
            return {"output": [mp.say("Usage tracking complete.")], "usage": turn2_usage}

        usage_llm = mp.FakeResponses([
            {"output": [mp.call("bash", 1, command="echo usage_ok")], "usage": turn1_usage},
            hold_turn2,
        ])
        uproc = subprocess.Popen(
            [str(HZ), "mcp-serve", "--http", f"127.0.0.1:{uport}"],
            cwd=str(work_a),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        ubase = f"http://127.0.0.1:{uport}"
        try:
            wait_for_health(f"{ubase}/health")

            ping_req = {"jsonrpc": "2.0", "id": 1, "method": "ping"}
            st_mcp_origin, mcp_origin_body = http_json(
                "POST",
                f"{ubase}/mcp",
                body=ping_req,
                headers={"Origin": "https://evil.com"},
            )
            assert st_mcp_origin == 403 and mcp_origin_body == {"error": "forbidden_origin"}, (
                f"expected 403 forbidden_origin for Origin: https://evil.com on hz mcp-serve --http, "
                f"got {st_mcp_origin} {mcp_origin_body}"
            )

            mconn = http.client.HTTPConnection("127.0.0.1", uport, timeout=5.0)
            try:
                ping_bytes = json.dumps(ping_req).encode("utf-8")
                mconn.putrequest("POST", "/mcp", skip_host=True)
                mconn.putheader("Host", "evil.com:8765")
                mconn.putheader("Content-Type", "application/json")
                mconn.putheader("Content-Length", str(len(ping_bytes)))
                mconn.putheader("Connection", "close")
                mconn.endheaders(ping_bytes)
                mresp = mconn.getresponse()
                mbody_raw = mresp.read().decode("utf-8", errors="replace")
                assert mresp.status == 403 and json.loads(mbody_raw) == {"error": "forbidden_origin"}, (
                    f"expected 403 forbidden_origin for Host: evil.com:8765 on hz mcp-serve --http, "
                    f"got {mresp.status} {mbody_raw!r}"
                )
            finally:
                mconn.close()

            st_ping, r_ping = http_json("POST", f"{ubase}/mcp", body=ping_req)
            assert st_ping == 200 and isinstance(r_ping, dict) and r_ping.get("result") == {}, (
                f"expected 200 ping on loopback hz mcp-serve without Origin, got {st_ping} {r_ping}"
            )

            # Start async job and inspect `hz_status` both while running (after Turn 1) and after completion.
            st_start, r_start = http_json(
                "POST",
                f"{ubase}/mcp",
                body={
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": {
                        "name": "hz_start",
                        "arguments": {
                            "task": "check mcp status usage",
                            "cwd": str(work_a),
                            "provider": "openai-responses",
                            "model": "gpt-6-astra",
                            "api_base": usage_llm.url + "/v1",
                            "auth": "none",
                            "shell_mode": "fast",
                            "no_project_instructions": True,
                        },
                    },
                },
            )
            assert st_start == 200 and isinstance(r_start, dict) and r_start["result"].get("isError") is False, (
                f"hz_start failed: {st_start} {r_start}"
            )
            ujob_id = json.loads(r_start["result"]["content"][0]["text"])["job_id"]

            assert turn2_entered.wait(timeout=10.0), "usage_llm never reached Turn 2"

            # Live `hz_status` while Turn 2 is still in flight must already report Turn 1 usage!
            st_live, r_live = http_json(
                "POST",
                f"{ubase}/mcp",
                body={
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": {"name": "hz_status", "arguments": {"job_id": ujob_id}},
                },
            )
            assert st_live == 200 and isinstance(r_live, dict) and r_live["result"].get("isError") is False
            live_stat = json.loads(r_live["result"]["content"][0]["text"])
            assert live_stat["status"] == "running" and live_stat["done"] is False, (
                f"expected running status during Turn 2 hold: {live_stat}"
            )
            live_usage = live_stat.get("usage")
            assert isinstance(live_usage, dict), f"missing usage object in live hz_status: {live_stat}"
            assert live_usage["model_calls"] == 1, f"unexpected live model_calls: {live_usage}"
            assert live_usage["input_tokens"] == 1200, f"unexpected live input_tokens: {live_usage}"
            assert live_usage["cached_tokens"] == 300, f"unexpected live cached_tokens: {live_usage}"
            assert live_usage["output_tokens"] == 80, f"unexpected live output_tokens: {live_usage}"
            assert live_usage["reasoning_tokens"] == 25, f"unexpected live reasoning_tokens: {live_usage}"
            # gpt-6-astra: 900*10/1e6 + 300*1/1e6 + 80*50/1e6 = 0.0133
            assert live_usage["cost_usd"] > 0.0 and abs(live_usage["cost_usd"] - 0.0133) < 1e-6, (
                f"unexpected live cost_usd: {live_usage}"
            )

            release_turn2.set()

            final_stat: dict = {}
            deadline = time.time() + 15.0
            while time.time() < deadline:
                st_fin, r_fin = http_json(
                    "POST",
                    f"{ubase}/mcp",
                    body={
                        "jsonrpc": "2.0",
                        "id": 4,
                        "method": "tools/call",
                        "params": {"name": "hz_status", "arguments": {"job_id": ujob_id}},
                    },
                )
                assert st_fin == 200 and isinstance(r_fin, dict)
                final_stat = json.loads(r_fin["result"]["content"][0]["text"])
                if final_stat.get("done"):
                    break
                time.sleep(0.02)
            assert final_stat.get("done") is True and final_stat.get("status") == "done", (
                f"usage job did not complete cleanly: {final_stat}"
            )
            final_usage = final_stat.get("usage")
            assert isinstance(final_usage, dict), f"missing usage object in final hz_status: {final_stat}"
            assert final_usage["model_calls"] == 2, f"unexpected final model_calls: {final_usage}"
            assert final_usage["input_tokens"] == 2700, f"unexpected final input_tokens: {final_usage}"
            assert final_usage["cached_tokens"] == 1200, f"unexpected final cached_tokens: {final_usage}"
            assert final_usage["output_tokens"] == 120, f"unexpected final output_tokens: {final_usage}"
            assert final_usage["reasoning_tokens"] == 35, f"unexpected final reasoning_tokens: {final_usage}"
            # Turn 2: 600*10/1e6 + 900*1/1e6 + 40*50/1e6 = 0.0089; cumulative = 0.0222
            assert final_usage["cost_usd"] > 0.0 and abs(final_usage["cost_usd"] - 0.0222) < 1e-6, (
                f"unexpected final cost_usd: {final_usage}"
            )
        finally:
            release_turn2.set()
            usage_llm.close()
            uproc.send_signal(signal.SIGTERM)
            try:
                uproc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                uproc.kill()
                uproc.wait()


def main() -> None:
    if not HZ.exists():
        raise RuntimeError(f"Binary {HZ} not built; run `zig build` first.")
    print(f"Running Phase 3 host-surface E2E suite against {HZ}...")
    t0 = time.time()
    test_serve_tcp_parallel_sse_auth_and_unix()
    test_acp_stdio_lifecycle_and_cancel()
    test_mcp_serve_stdio_and_streamable_http()
    test_mcp_client_driving_real_mcp_serve()
    test_rpc_stdio_ndjson()
    test_phase1_host_resilience_regressions()
    print(f"ALL 6 HOST-SURFACE E2E SUITES PASSED in {time.time() - t0:.2f}s!")


if __name__ == "__main__":
    main()
