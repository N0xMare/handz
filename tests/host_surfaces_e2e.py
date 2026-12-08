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
    print("  [1/5] `hz serve` TCP (auth, B=4 parallel rollouts, SSE, steer, history_truncated, cancel) + AF_UNIX (`0600`) ...")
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
    print("  [2/5] `hz acp` stdio JSON-RPC 2.0 (initialize, session/new, session/prompt + bash, session/load, session/cancel) ...")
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
    print("  [3/5] `hz mcp-serve` stdio + Streamable HTTP (`--http`, `hz_start`/`hz_status`/`hz_steer`/`hz_cancel`) ...")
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
    print("  [4/5] `hz mcp` client -> real `hz mcp-serve` (stdio, persistent AF_UNIX daemon, Streamable HTTP) ...")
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
    print("  [5/5] `hz rpc` stdio NDJSON (ping, create, submit + bash + events, status, steer, cancel, shutdown) ...")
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
    print(f"ALL 5 HOST-SURFACE E2E SUITES PASSED in {time.time() - t0:.2f}s!")


if __name__ == "__main__":
    main()
