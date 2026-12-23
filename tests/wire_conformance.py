#!/usr/bin/env python3
"""Wire-level conformance integration test suite driving the compiled `hz` native binary
directly against the self-contained local mock provider servers (`tests/mock_providers.py`).
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import pty
import re
import shlex
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import urllib.request
import zlib
from http.server import BaseHTTPRequestHandler
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

import mock_providers as mp  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[1]
HZ = REPO_ROOT / "zig-out" / "bin" / "hz"
INDEX_MEMORY = REPO_ROOT / "examples" / "sqlite-memory-hook" / "index_memory.py"


def read_zon_version() -> str:
    zon_text = (REPO_ROOT / "build.zig.zon").read_text(encoding="utf-8")
    m = re.search(r'\.version\s*=\s*"([^"]+)"', zon_text)
    if not m:
        raise RuntimeError(f"Could not parse .version from {REPO_ROOT / 'build.zig.zon'}")
    return m.group(1)


EXPECTED_VERSION = read_zon_version()


def _make_1x1_png(rgba: tuple[int, int, int, int] = (255, 0, 0, 255)) -> bytes:
    """Construct a valid 1x1 8-bit RGBA PNG image using only stdlib struct + zlib."""
    def chunk(tag: bytes, data: bytes) -> bytes:
        return (
            struct.pack("!I", len(data))
            + tag
            + data
            + struct.pack("!I", zlib.crc32(tag + data) & 0xFFFFFFFF)
        )

    ihdr = struct.pack("!IIBBBBB", 1, 1, 8, 6, 0, 0, 0)
    idat = zlib.compress(b"\x00" + bytes(rgba))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def _extract_input_image_urls(req: dict) -> list[str]:
    """Collect all `input_image` URLs sent in a Responses API request `input` list."""
    return mp.extract_responses_images(req)


def run_hz(args: list[str], *, env: dict[str, str], cwd: Path, stdin_text: str | None = None, timeout: int = 30) -> subprocess.CompletedProcess:
    return subprocess.run(
        [str(HZ), *args],
        cwd=str(cwd),
        env=env,
        input=stdin_text,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def run_hz_with_stderr_pty(
    args: list[str],
    *,
    env: dict[str, str],
    cwd: Path,
    timeout: int = 30,
) -> tuple[int, str, str]:
    master_fd, slave_fd = pty.openpty()
    try:
        proc = subprocess.Popen(
            [str(HZ), *args],
            cwd=str(cwd),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=slave_fd,
        )
        os.close(slave_fd)
        slave_fd = -1
        err_chunks: list[bytes] = []

        def _drain_pty() -> None:
            while True:
                try:
                    data = os.read(master_fd, 4096)
                except OSError:
                    break
                if not data:
                    break
                err_chunks.append(data)

        reader = threading.Thread(target=_drain_pty, daemon=True)
        reader.start()
        out_bytes, _ = proc.communicate(timeout=timeout)
        reader.join(timeout=2.0)
        return (
            proc.returncode,
            out_bytes.decode("utf-8", errors="replace"),
            b"".join(err_chunks).decode("utf-8", errors="replace"),
        )
    finally:
        if slave_fd >= 0:
            os.close(slave_fd)
        os.close(master_fd)


def base_env(home: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith("HANDZ_")
    }
    env["HANDZ_HOME"] = str(home)
    hz_bin_dir = str(HZ.parent)
    cur_path = env.get("PATH", "")
    env["PATH"] = f"{hz_bin_dir}{os.pathsep}{cur_path}" if cur_path else hz_bin_dir
    if extra:
        env.update(extra)
    return env


def test_openai_responses_sse_tools_edit_trace_and_agents_md() -> None:
    print("  [1/20] OpenAI Responses SSE + bash + mid-turn transcript edit + trace verify + AGENTS.md-only ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-resp-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()
        (work / "AGENTS.md").write_text("Always use Zig 0.17.1.\n", encoding="utf-8")
        (work / "CLAUDE.md").write_text("SECRET_CLAUDE_SHOULD_NOT_LOAD\n", encoding="utf-8")

        # Turn 1: bash writes hello.txt and edits transcript.json mid-turn (adds a note item)
        # Turn 2: model replies with final summary
        edit_cmd = (
            "echo hello > hello.txt && "
            "python3 -c 'import json,os; p=os.environ[\"HANDZ_SESSION\"]+\"/transcript.json\"; "
            "d=json.load(open(p)); d[\"items\"].append({\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"[self-edited]\"}]}); "
            "json.dump(d,open(p,\"w\"))'"
        )
        srv = mp.FakeResponses([
            [mp.call("bash", 1, command=edit_cmd)],
            [mp.say("Created hello.txt cleanly.")],
        ])
        try:
            res = run_hz(
                ["-p", "-", "--json", "--provider", "openai-responses", "--model", "gpt-6-astra",
                 "--api-base", srv.url + "/v1", "--auth", "none", "--header", "X-Custom: ok"],
                env=base_env(home),
                cwd=work,
                stdin_text="Create hello.txt",
            )
            assert res.returncode == 0, f"hz failed: {res.stderr}\nstdout: {res.stdout}"
        finally:
            srv.close()

        assert (work / "hello.txt").read_text().strip() == "hello"
        assert len(srv.requests) == 2
        assert srv.paths == ["/v1/responses", "/v1/responses"]

        # Exact User-Agent & custom header
        hdr0 = {k.lower(): v for k, v in srv.headers[0].items()}
        assert hdr0["user-agent"] == f"handz/{EXPECTED_VERSION}"
        assert hdr0["x-custom"] == "ok"

        # Exact native handz prompt contract & single bash tool schema
        req0 = srv.requests[0]
        assert [t["name"] for t in req0["tools"]] == ["bash"]
        assert "To view an image, run `hz attach <path>` via bash" in req0["instructions"]
        assert "Unchanged prefixes are cached across turns" in req0["instructions"]
        bash_tool = req0["tools"][0]
        assert "description" not in bash_tool["parameters"]["properties"]
        assert bash_tool["parameters"]["required"] == ["command"]
        assert "config.json" not in bash_tool["description"]
        first_user = req0["input"][0]["content"][0]["text"]
        assert "Always use Zig 0.17.1." in first_user
        assert "SECRET_CLAUDE_SHOULD_NOT_LOAD" not in first_user

        # Mid-turn transcript edit was adopted & sent on turn 2, plus encrypted reasoning & status line!
        req1_json = json.dumps(srv.requests[1]["input"])
        assert "[self-edited]" in req1_json
        assert "enc0" in req1_json
        assert "[harness] turn 1" in req1_json

        # NDJSON events check
        events = [json.loads(line) for line in res.stdout.strip().splitlines()]
        types = [e["type"] for e in events]
        assert types[0] == "session" and types[-1] == "result"
        assert "tool_start" in types and "tool_end" in types and "context_edit" in types
        assert events[-1]["status"] == "done" and events[-1]["summary"] == "Created hello.txt cleanly."

        # Turn 0 journal.jsonl "user" entry stores clean task without <context>
        sess_path = Path(events[0]["path"])
        journal_entries = [
            json.loads(line)
            for line in (sess_path / "log" / "journal.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        user_entries = [e for e in journal_entries if e.get("kind") == "user"]
        assert len(user_entries) >= 1, f"expected Turn 0 user entry in journal: {journal_entries}"
        assert "Create hello.txt" in user_entries[0]["text"]
        assert "<context>" not in user_entries[0]["text"]

        # Verify trace rebuilds bit-for-bit!
        tr = run_hz(["trace", "--verify"], env=base_env(home), cwd=work)
        assert tr.returncode == 0, tr.stderr
        assert "2 of 2 requests rebuild identically" in tr.stdout

        # Test `-c` continuation + `--fork`
        srv2 = mp.FakeResponses([[mp.say("Continued cleanly.")]])
        try:
            # Update session config api_base to srv2 (normally same server) via session dir
            cfg = json.loads((sess_path / "config.json").read_text())
            cfg["api_base"] = srv2.url + "/v1"
            (sess_path / "config.json").write_text(json.dumps(cfg))

            cont = run_hz(["-p", "follow up", "-c", "--fork"], env=base_env(home), cwd=work)
            assert cont.returncode == 0, cont.stderr
            assert cont.stdout.strip() == "Continued cleanly."
            assert "follow up" in json.dumps(srv2.requests[0]["input"])
        finally:
            srv2.close()


def test_anthropic_raw_sse_cache_points_retry_cut_and_refusal() -> None:
    print("  [2/20] Anthropic raw HTTP/SSE + thinking + rolling cache_control + 529/429/cut retry + refusal ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-ant-") as td:
        root = Path(td)
        home = root / "home"
        home.mkdir()
        work = root / "work"
        work.mkdir()
        (home / "config.json").write_text(json.dumps({"retry_delay_base_ms": 5}), encoding="utf-8")

        # Script: 529 overloaded -> 429 rate_limit -> cut stream -> thinking+bash -> text reply
        srv = mp.FakeAnthropic([
            ("error", 529, {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}),
            ("error", 429, {"type": "error", "error": {"type": "rate_limit_error", "message": "slow down"}}),
            ("cut", [mp.thinking("partial", "ignored")]),
            [mp.thinking("Plan first.", "sig-xyz"), mp.tool_use("bash", 1, command="echo ant-ok")],
            [mp.text("Anthropic done.")],
        ])
        try:
            res = run_hz(
                ["-p", "Run echo ant-ok", "--provider", "anthropic", "--model", "claude-opus-5-5",
                 "--api-base", srv.url, "--api-key-env", "HZ_TEST_ANT_KEY", "--auth", "api_key"],
                env=base_env(home, {"HZ_TEST_ANT_KEY": "sk-ant-wire-test"}),
                cwd=work,
            )
            assert res.returncode == 0, f"hz anthropic failed: {res.stderr}\n{res.stdout}"
        finally:
            srv.close()

        assert res.stdout.strip() == "Anthropic done."
        sdirs = list((home / "sessions").iterdir())
        assert len(sdirs) == 1, f"expected 1 anthropic session dir, got {sdirs}"
        sdir = sdirs[0]
        assert len(srv.requests) == 5
        assert srv.paths[0] == "/v1/messages"
        hdr0 = srv.headers[0]
        assert hdr0["x-api-key"] == "sk-ant-wire-test"
        assert hdr0["anthropic-version"] == "2023-06-01"
        assert "anthropic-beta" not in hdr0

        body0 = srv.requests[0]
        assert body0["model"] == "claude-opus-5-5" and body0["max_tokens"] == 128000 and body0["stream"] is True
        assert body0["thinking"] == {"type": "adaptive"}
        assert body0["output_config"] == {"effort": "medium"}
        assert body0["cache_control"] == {"type": "ephemeral"}
        assert body0["tools"][0]["eager_input_streaming"] is True

        # Second logical turn (request index 4) carries thinking+signature verbatim, mid-conv system status,
        # and explicit rolling cache_control breakpoint on message 0 (NOT saved in transcript.json!)
        msgs2 = srv.requests[4]["messages"]
        assert msgs2[1]["content"][0] == {"type": "thinking", "thinking": "Plan first.", "signature": "sig-xyz"}
        assert msgs2[2]["content"][0]["type"] == "tool_result"
        assert "ant-ok" in msgs2[2]["content"][0]["content"]
        assert msgs2[3]["role"] == "system" and msgs2[3]["content"].startswith("[harness] turn 1")
        assert msgs2[0]["content"][-1]["cache_control"] == {"type": "ephemeral"}
        assert "cache_control" not in (sdir / "transcript.json").read_text()

        m = json.loads((sdir / ".state" / "meta.json").read_text())
        assert m["status"] == "done" and m["throttle_waits"] == 2

        # Refusal hard-stop check
        home_ref = root / "home_ref"
        srv_ref = mp.FakeAnthropic([
            ([mp.tool_use("bash", 1, command="touch should_not_exist")], "refusal", {"type": "refusal", "category": "cyber"}),
        ])
        try:
            res2 = run_hz(
                ["-p", "hi", "--provider", "anthropic", "--model", "claude-opus-5-5",
                 "--api-base", srv_ref.url, "--api-key-env", "HZ_TEST_ANT_KEY", "--auth", "api_key"],
                env=base_env(home_ref, {"HZ_TEST_ANT_KEY": "sk-ant-wire-test"}),
                cwd=work,
            )
            assert res2.returncode == 0, f"hz anthropic refusal run failed: {res2.stderr}\n{res2.stdout}"
        finally:
            srv_ref.close()
        assert not (work / "should_not_exist").exists()
        sdirs2 = list((home_ref / "sessions").iterdir())
        assert len(sdirs2) == 1, f"expected 1 refusal session dir, got {sdirs2}"
        m2 = json.loads((sdirs2[0] / ".state" / "meta.json").read_text())
        assert m2["status"] == "stopped_refusal"


def test_chat_completions_sse_vendor_fields_and_fast_shell_mode() -> None:
    print("  [3/20] OpenAI Chat Completions SSE + Gemini thought_signature + OpenRouter reasoning_details + fast shell ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-chat-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        srv = mp.FakeChat([
            {
                "reasoning": "check fast shell",
                "reasoning_details": [{"index": 0, "type": "reasoning.text", "text": "detail-1"}],
                "tool_calls": [("bash", {"command": "echo fast-ok"}, {"extra_content": {"google": {"thought_signature": "gem-sig-1"}}})],
            },
            {"content": "Chat completed."},
        ])
        try:
            res = run_hz(
                ["-p", "run fast echo", "--provider", "openai-chat", "--model", "google/gemini-4-neon",
                 "--api-base", srv.url + "/v1", "--auth", "none", "--shell-mode", "fast"],
                env=base_env(home),
                cwd=work,
            )
            assert res.returncode == 0, f"hz chat failed: {res.stderr}"
        finally:
            srv.close()

        assert res.stdout.strip() == "Chat completed."
        # Non-TTY stderr suppresses live scrollback progress chatter
        assert "▸ bash" not in res.stderr and "Chat completed." not in res.stderr, (
            f"unexpected live scrollback chatter on non-TTY stderr: {res.stderr!r}"
        )
        assert len(srv.requests) == 2
        assert "bash --norc --noprofile -c" in srv.requests[0]["tools"][0]["function"]["description"]
        # Second request retains Gemini thought_signature on assistant tool_calls
        # and folds `[harness]` status line into trailing `role: "tool"` (preserving KV prefix).
        msgs2 = srv.requests[1]["messages"]
        assistant_msg = msgs2[2]
        assert assistant_msg["tool_calls"][0]["extra_content"]["google"]["thought_signature"] == "gem-sig-1"
        assert assistant_msg["reasoning_details"][0]["text"] == "detail-1"
        assert len(msgs2) == 4 and msgs2[3]["role"] == "tool"
        assert "[harness] turn 1" in msgs2[3]["content"]


def test_responses_websocket_and_http_fallback() -> None:
    print("  [4/20] OpenAI Responses WebSocket mode + HTTP fallback on 404 ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-ws-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        # 1. Live WebSocket call with tool execution
        ws_srv = mp.FakeResponsesWS([
            [mp.call("bash", 1, command="echo ws-ok")],
            [mp.say("WS finished.")],
        ])
        try:
            res = run_hz(
                ["-p", "Run ws echo", "--provider", "openai-responses", "--model", "gpt-6-astra",
                 "--api-base", ws_srv.url + "/v1", "--auth", "none", "--ws", "on"],
                env=base_env(home),
                cwd=work,
            )
            assert res.returncode == 0, f"hz ws failed: {res.stderr}"
        finally:
            ws_srv.close()

        assert res.stdout.strip() == "WS finished."
        assert len(ws_srv.creates) == 2 and len(ws_srv.http) == 0

        # 2. WS handshake refused (404) -> automatic HTTP SSE fallback!
        ws_refuse = mp.FakeResponsesWS([[mp.say("HTTP fallback worked.")]], refuse=404)
        try:
            res2 = run_hz(
                ["-p", "Fallback test", "--provider", "openai-responses", "--model", "gpt-6-astra",
                 "--api-base", ws_refuse.url + "/v1", "--auth", "none", "--ws", "on"],
                env=base_env(root / "home_fb"),
                cwd=work,
            )
            assert res2.returncode == 0, f"hz ws fallback failed: {res2.stderr}"
        finally:
            ws_refuse.close()

        assert res2.stdout.strip() == "HTTP fallback worked."
        assert len(ws_refuse.http) == 1


def _clean_auth_env(home: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    env = base_env(home)
    for k in (
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "XAI_API_KEY",
        "OPENROUTER_API_KEY",
        "GEMINI_API_KEY",
        "CEREBRAS_API_KEY",
    ):
        env.pop(k, None)
    if extra:
        env.update(extra)
    return env


class _FakeGrokAuth:
    """Self-contained RFC 8628 device-code OAuth + refresh mock server for `hz login grok` E2E."""

    def __init__(self) -> None:
        self.device_requests: list[dict[str, str]] = []
        self.token_requests: list[dict[str, str]] = []
        self.refresh_requests: list[dict[str, str]] = []
        self.revoke_requests: list[dict[str, str]] = []
        self.device_polls = 0
        self.issued = 0
        self._lock = threading.Lock()
        srv = self

        def _parse_body(raw: str) -> dict[str, str]:
            s = raw.strip()
            if not s:
                return {}
            if s.startswith("{"):
                parsed = json.loads(s)
                if isinstance(parsed, dict):
                    return {str(k): str(v) for k, v in parsed.items() if v is not None}
                return {}
            return {k: v[0] for k, v in urllib.parse.parse_qs(s, keep_blank_values=True).items()}

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a) -> None:
                pass

            def do_GET(self) -> None:
                path = urllib.parse.urlsplit(self.path).path
                if path in ("/.well-known/openid-configuration", "/.well-known/oauth-authorization-server"):
                    mp.send_json(
                        self,
                        200,
                        {
                            "issuer": srv.url,
                            "device_authorization_endpoint": srv.url + "/oauth/device/code",
                            "token_endpoint": srv.url + "/oauth/token",
                            "revocation_endpoint": srv.url + "/oauth/revoke",
                            "userinfo_endpoint": srv.url + "/oauth/userinfo",
                        },
                    )
                elif path.endswith("/userinfo"):
                    mp.send_json(self, 200, {"sub": "grok-user-1", "email": "grok@example.com"})
                else:
                    mp.send_json(self, 404, {"error": "not_found"})

            def do_POST(self) -> None:
                path = urllib.parse.urlsplit(self.path).path
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n).decode("utf-8") if n > 0 else ""
                form = _parse_body(raw)

                if "device" in path and not path.endswith("/token"):
                    with srv._lock:
                        srv.device_requests.append(form)
                    mp.send_json(
                        self,
                        200,
                        {
                            "device_code": "grok-device-code-1",
                            "user_code": "GROK-4242",
                            "verification_uri": f"{srv.url}/activate",
                            "verification_uri_complete": f"{srv.url}/activate?user_code=GROK-4242",
                            "expires_in": 600,
                            "interval": 1,
                        },
                    )
                    return

                if path.endswith("/revoke"):
                    with srv._lock:
                        srv.revoke_requests.append(form)
                    self.send_response(200)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return

                if path.endswith("/token"):
                    with srv._lock:
                        srv.token_requests.append(form)
                        if form.get("grant_type") == "refresh_token":
                            srv.refresh_requests.append(form)
                            srv.issued += 1
                            issued = srv.issued
                        else:
                            srv.device_polls += 1
                            if srv.device_polls == 1:
                                mp.send_json(
                                    self,
                                    400,
                                    {
                                        "error": "authorization_pending",
                                        "error_description": "User has not yet authorized",
                                    },
                                )
                                return
                            srv.issued += 1
                            issued = srv.issued

                    mp.send_json(
                        self,
                        200,
                        {
                            "access_token": f"grok-access-{issued}",
                            "refresh_token": f"grok-refresh-{issued}",
                            "id_token": mp.fake_jwt(
                                {
                                    "iss": srv.url,
                                    "aud": form.get("client_id", "xai-grok-cli"),
                                    "sub": "grok-user-1",
                                    "email": "grok@example.com",
                                    "exp": int(time.time()) + 3600,
                                }
                            ),
                            "token_type": "Bearer",
                            "expires_in": 3600,
                            "scope": form.get("scope") or "openid profile email offline_access",
                        },
                    )
                    return

                mp.send_json(self, 404, {"error": "not_found"})

        self.httpd = mp._QuietThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self._thread = threading.Thread(
            target=self.httpd.serve_forever,
            kwargs={"poll_interval": mp.SERVER_POLL_INTERVAL},
            daemon=True,
        )
        self._thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


def test_auth_login_keys_and_chatgpt_refresh() -> None:
    print("  [5/20] Saved API keys + unified ChatGPT paste-URL & Grok RFC 8628 OAuth + status + auto-detect ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-auth-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()
        env = _clean_auth_env(home)

        # Bare `hz login` and `hz logout` print subcommand usage and exit 0; `hz status --help` exits 0
        r_login_bare = run_hz(["login"], env=env, cwd=work)
        assert r_login_bare.returncode == 0, f"bare `hz login` failed: {r_login_bare.stderr}"
        assert (
            "hz login" in r_login_bare.stdout
            and "chatgpt" in r_login_bare.stdout
            and "codex" in r_login_bare.stdout
            and "grok" in r_login_bare.stdout
            and "claude" in r_login_bare.stdout
        )
        assert "--api-key" not in r_login_bare.stdout

        r_logout_bare = run_hz(["logout"], env=env, cwd=work)
        assert r_logout_bare.returncode == 0, f"bare `hz logout` failed: {r_logout_bare.stderr}"
        assert "hz logout" in r_logout_bare.stdout and "--all" in r_logout_bare.stdout

        r_status_help = run_hz(["status", "--help"], env=env, cwd=work)
        assert r_status_help.returncode == 0, f"`hz status --help` failed: {r_status_help.stderr}"
        assert "hz status" in r_status_help.stdout

        # Removed login flags (`--no-browser`, `--port`, `--api-key`) fail closed with exit 2
        for bad_login in (
            ["login", "chatgpt", "--no-browser"],
            ["login", "chatgpt", "--port", "1455"],
            ["login", "grok", "--no-browser"],
            ["login", "grok", "--api-key"],
        ):
            r_bl = run_hz(bad_login, env=env, cwd=work)
            assert r_bl.returncode == 2, f"expected rc=2 for {bad_login}, got {r_bl.returncode}: {r_bl.stderr}"

        # Save OpenRouter, Cerebras, and xAI keys, verify grouped status, remove keys
        r1 = run_hz(["login", "openrouter"], env=env, cwd=work, stdin_text="sk-or-test-123\n")
        assert r1.returncode == 0, r1.stderr
        r_cb = run_hz(["login", "cerebras"], env=env, cwd=work, stdin_text="csk-test-456\n")
        assert r_cb.returncode == 0, r_cb.stderr
        r_xai = run_hz(["login", "xai"], env=env, cwd=work, stdin_text="xai-test-789\n")
        assert r_xai.returncode == 0, r_xai.stderr
        st = run_hz(["status"], env=env, cwd=work)
        assert st.returncode == 0, f"hz status failed:\n{st.stdout}\n{st.stderr}"
        for sec in ("Default:", "OAuth:", "API Keys:", "Paths:", "Build:"):
            assert sec in st.stdout, f"hz status missing section {sec!r}:\n{st.stdout}"
        for key_name in ("OPENROUTER_API_KEY", "CEREBRAS_API_KEY", "XAI_API_KEY"):
            assert any(key_name in ln and "saved" in ln for ln in st.stdout.splitlines()), (
                f"hz status missing saved {key_name}:\n{st.stdout}"
            )
        r2 = run_hz(["logout", "openrouter"], env=env, cwd=work)
        assert r2.returncode == 0
        r_cb_out = run_hz(["logout", "cerebras"], env=env, cwd=work)
        assert r_cb_out.returncode == 0
        r_xai_out = run_hz(["logout", "xai"], env=env, cwd=work)
        assert r_xai_out.returncode == 0

        # Unified remote ChatGPT OAuth paste-URL E2E (`hz login chatgpt` -> `status` -> refresh -> `logout chatgpt`)
        home_cgpt = root / "home_chatgpt"
        auth_srv = mp.FakeAuth(rotate_refresh_tokens=True)
        resp_srv = mp.FakeResponses([[mp.say("authed ok")]])
        cgpt_env = _clean_auth_env(home_cgpt, {"HANDZ_AUTH_BASE": auth_srv.url})
        login_proc: subprocess.Popen[str] | None = None
        try:
            login_proc = subprocess.Popen(
                [str(HZ), "login", "chatgpt"],
                cwd=str(work),
                env=cgpt_env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
            )
            assert login_proc.stdin is not None and login_proc.stdout is not None
            seen_lines: list[str] = []
            auth_url: str | None = None
            while True:
                line = login_proc.stdout.readline()
                if not line:
                    break
                seen_lines.append(line)
                m = re.search(r"https?://\S+/api/accounts/authorize\?\S+", line)
                if m:
                    auth_url = m.group(0)
                    break
            assert auth_url is not None, (
                f"hz login chatgpt did not print authorize URL on stdout:\nstdout={''.join(seen_lines)!r}\n"
                f"stderr={login_proc.stderr.read() if login_proc.stderr else ''!r}"
            )

            qs = urllib.parse.parse_qs(urllib.parse.urlsplit(auth_url).query, keep_blank_values=True)
            assert qs.get("redirect_uri") == ["http://127.0.0.1:1455/auth/callback"], f"unexpected redirect_uri: {qs}"
            assert qs.get("code_challenge_method") == ["S256"], f"missing S256 PKCE: {qs}"
            state = qs["state"][0]
            nonce = qs["nonce"][0]
            code_challenge = qs["code_challenge"][0]
            assert state and nonce and code_challenge

            auth_srv.nonce = nonce
            cb_qs = urllib.parse.urlencode({
                "code": "auth-code-e2e",
                "state": state,
                "client_id": auth_srv.client_id,
            })
            callback_url = f"http://127.0.0.1:1455/auth/callback?{cb_qs}"
            rest_out, err_out = login_proc.communicate(input=callback_url + "\n", timeout=15)
            full_out = "".join(seen_lines) + rest_out
            assert login_proc.returncode == 0, (
                f"hz login chatgpt failed (rc={login_proc.returncode}):\nstdout={full_out}\nstderr={err_out}"
            )
            assert "dev@example.com" in full_out, f"missing signed-in email in output: {full_out!r}"

            assert len(auth_srv.forms) == 1
            exch = auth_srv.forms[0]
            assert exch.get("grant_type") == "authorization_code"
            assert exch.get("code") == "auth-code-e2e"
            assert exch.get("client_id") == auth_srv.client_id
            assert exch.get("redirect_uri") == "http://127.0.0.1:1455/auth/callback"
            expected_cc = base64.urlsafe_b64encode(
                hashlib.sha256(exch["code_verifier"].encode("ascii")).digest()
            ).rstrip(b"=").decode("ascii")
            assert expected_cc == code_challenge, "PKCE S256 verifier mismatch"

            st_cgpt = run_hz(["status"], env=cgpt_env, cwd=work)
            assert st_cgpt.returncode == 0, f"hz status failed after ChatGPT login:\n{st_cgpt.stdout}\n{st_cgpt.stderr}"
            for sec in ("Default:", "OAuth:", "API Keys:", "Paths:", "Build:"):
                assert sec in st_cgpt.stdout, f"hz status missing section {sec!r}:\n{st_cgpt.stdout}"
            assert any("chatgpt" in ln.lower() and "dev@example.com" in ln for ln in st_cgpt.stdout.splitlines()), (
                f"hz status missing ChatGPT login:\n{st_cgpt.stdout}"
            )

            # Force expiry locally to exercise automatic token refresh + rotation
            auth_path = home_cgpt / "auth.json"
            auth_doc = json.loads(auth_path.read_text(encoding="utf-8"))
            auth_doc["accounts"]["user-1"]["access_token"] = "expired-tok"
            auth_doc["accounts"]["user-1"]["expires_at"] = time.time() - 60.0
            auth_path.write_text(json.dumps(auth_doc), encoding="utf-8")

            r3 = run_hz(
                ["-p", "auth check", "--provider", "chatgpt", "--model", "gpt-6-astra",
                 "--api-base", resp_srv.url + "/v1"],
                env=cgpt_env,
                cwd=work,
            )
            assert r3.returncode == 0, f"hz chatgpt refresh failed: {r3.stderr}\n{r3.stdout}"

            assert r3.stdout.strip() == "authed ok"
            assert len(auth_srv.forms) == 2 and auth_srv.forms[1]["grant_type"] == "refresh_token"
            hdrs = {k.lower(): v for k, v in resp_srv.headers[0].items()}
            assert hdrs["authorization"] == "Bearer access-2"
            saved_auth = json.loads(auth_path.read_text(encoding="utf-8"))
            assert saved_auth["accounts"]["user-1"]["refresh_token"] == "refresh-2"

            r_cout = run_hz(["logout", "chatgpt"], env=cgpt_env, cwd=work)
            assert r_cout.returncode == 0, f"hz logout chatgpt failed: {r_cout.stderr}"
            assert len(auth_srv.revoked) == 1 and auth_srv.revoked[0].get("token") == "refresh-2"

            st_cgpt_after = run_hz(["status"], env=cgpt_env, cwd=work)
            assert st_cgpt_after.returncode == 1, (
                f"expected status rc=1 after hz logout chatgpt, got {st_cgpt_after.returncode}: {st_cgpt_after.stdout}"
            )
        finally:
            if login_proc is not None and login_proc.poll() is None:
                login_proc.kill()
                login_proc.wait()
            auth_srv.close()
            resp_srv.close()

        # ---- Grok RFC 8628 device-code OAuth (`hz login grok` -> `status` -> proxy headers + reasoning + 401 refresh -> `logout grok`) ----
        home_grok = root / "home_grok"
        grok_auth = _FakeGrokAuth()
        grok_done_msg = mp.say("Grok OAuth recovered and answered.")
        grok_sse_events = [
            {"type": "response.created", "response": {"id": "resp_grok_1", "status": "in_progress", "output": []}},
            {"type": "response.reasoning_text.delta", "output_index": 0, "delta": "grok reasoning chunk"},
            {"type": "response.output_item.added", "output_index": 1, "item": {**grok_done_msg, "status": "in_progress"}},
            {"type": "response.output_text.delta", "output_index": 1, "delta": "Grok OAuth recovered and answered."},
            {"type": "response.output_item.done", "output_index": 1, "item": grok_done_msg},
            {
                "type": "response.completed",
                "response": {
                    "id": "resp_grok_1",
                    "status": "completed",
                    "model": "grok-4.7-build-fast",
                    "output": [],
                    "usage": {
                        "input_tokens": 120,
                        "input_tokens_details": {"cached_tokens": 40},
                        "output_tokens": 15,
                        "output_tokens_details": {"reasoning_tokens": 8},
                    },
                },
            },
        ]
        grok_resp_srv = mp.FakeResponses([
            ("error", 401, {"error": {"code": "invalid_api_key", "message": "grok token expired"}}),
            ("sse_events", grok_sse_events),
        ])
        grok_env = _clean_auth_env(
            home_grok,
            {
                "HANDZ_GROK_AUTH_ISSUER": grok_auth.url,
                "HANDZ_GROK_POLL_MS": "20",
                "HANDZ_GROK_CLIENT_VERSION": "1.0.199",
            },
        )
        try:
            r_glogin = run_hz(["login", "grok"], env=grok_env, cwd=work)
            assert r_glogin.returncode == 0, f"hz login grok failed: {r_glogin.stderr}\nstdout: {r_glogin.stdout}"
            assert len(grok_auth.device_requests) == 1, f"expected 1 device-code request, got {grok_auth.device_requests}"
            assert grok_auth.device_polls >= 2, (
                f"expected authorization_pending -> 200 (>=2 device polls), got {grok_auth.device_polls}"
            )
            assert any(f.get("device_code") == "grok-device-code-1" for f in grok_auth.token_requests), (
                f"expected device_code in token poll requests: {grok_auth.token_requests}"
            )
            assert "GROK-4242" in (r_glogin.stdout + r_glogin.stderr), (
                f"user_code not shown during hz login grok:\nstdout={r_glogin.stdout}\nstderr={r_glogin.stderr}"
            )

            st_grok = run_hz(["status"], env=grok_env, cwd=work)
            assert st_grok.returncode == 0, f"hz status failed after Grok login: {st_grok.stdout}\n{st_grok.stderr}"
            for sec in ("Default:", "OAuth:", "API Keys:", "Paths:", "Build:"):
                assert sec in st_grok.stdout, f"hz status missing section {sec!r}:\n{st_grok.stdout}"
            assert any("grok" in ln.lower() and "grok@example.com" in ln for ln in st_grok.stdout.splitlines()), (
                f"hz status did not report Grok OAuth login:\n{st_grok.stdout}"
            )

            r_grok = run_hz(
                [
                    "-p", "Verify Grok OAuth headers and reasoning",
                    "--json",
                    "--provider", "grok",
                    "--api-base", grok_resp_srv.url + "/v1",
                ],
                env=grok_env,
                cwd=work,
            )
            assert r_grok.returncode == 0, f"hz --provider grok failed: {r_grok.stderr}\nstdout: {r_grok.stdout}"

            r_gout = run_hz(["logout", "grok"], env=grok_env, cwd=work)
            assert r_gout.returncode == 0, f"hz logout grok failed: {r_gout.stderr}"
        finally:
            grok_resp_srv.close()
            grok_auth.close()

        assert len(grok_resp_srv.requests) == 2, (
            f"expected 2 Grok requests (401 -> refresh -> retry), got {len(grok_resp_srv.requests)}"
        )
        assert grok_resp_srv.requests[0]["model"] == "grok-4.7-build-fast", (
            f"unexpected default Grok model: {grok_resp_srv.requests[0].get('model')!r}"
        )
        gh0 = {k.lower(): v for k, v in grok_resp_srv.headers[0].items()}
        gh1 = {k.lower(): v for k, v in grok_resp_srv.headers[1].items()}
        assert gh0.get("authorization") == "Bearer grok-access-1", f"unexpected initial Grok bearer: {gh0}"
        assert gh1.get("authorization") == "Bearer grok-access-2", f"unexpected refreshed Grok bearer: {gh1}"
        for idx, gh in enumerate((gh0, gh1)):
            assert gh.get("x-xai-token-auth") == "xai-grok-cli", f"req {idx} missing X-XAI-Token-Auth: {gh}"
            assert gh.get("x-authenticateresponse") == "authenticate-response", (
                f"req {idx} missing x-authenticateresponse: {gh}"
            )
            assert gh.get("x-grok-client-version") == "1.0.199", f"req {idx} missing x-grok-client-version: {gh}"
            assert gh.get("x-grok-conv-id"), f"req {idx} missing x-grok-conv-id: {gh}"
        assert gh0["x-grok-conv-id"] == gh1["x-grok-conv-id"]

        assert len(grok_auth.refresh_requests) == 1, f"expected 1 Grok 401 refresh, got {grok_auth.refresh_requests}"
        assert grok_auth.refresh_requests[0].get("refresh_token") == "grok-refresh-1"

        grok_events = [json.loads(line) for line in r_grok.stdout.strip().splitlines()]
        reasoning_deltas = [e.get("delta", "") for e in grok_events if e.get("type") == "reasoning"]
        assert "grok reasoning chunk" in "".join(reasoning_deltas), (
            f"response.reasoning_text.delta not emitted as reasoning event: {grok_events}"
        )
        assert grok_events[-1]["type"] == "result" and grok_events[-1]["status"] == "done"
        assert grok_events[-1]["summary"] == "Grok OAuth recovered and answered."

        st_grok_after = run_hz(["status"], env=grok_env, cwd=work)
        assert st_grok_after.returncode == 1, (
            f"expected status rc=1 after hz logout grok, got {st_grok_after.returncode}: {st_grok_after.stdout}"
        )
        if (home_grok / "auth.json").is_file():
            auth_after = (home_grok / "auth.json").read_text(encoding="utf-8")
            assert "grok-access-2" not in auth_after and "grok-refresh-2" not in auth_after, (
                f"Grok tokens persisted after hz logout grok: {auth_after}"
            )

        # ---- Zero-config single-credential auto-detect (fresh HANDZ_HOME, no --provider/--model/--auth) ----
        home_auto_ant = root / "home_auto_ant"
        ant_auto_srv = mp.FakeAnthropic([[mp.text("Anthropic auto-detected.")]])
        try:
            r_auto_ant = run_hz(
                ["-p", "auto-detect anthropic", "--api-base", ant_auto_srv.url],
                env=_clean_auth_env(home_auto_ant, {"ANTHROPIC_API_KEY": "sk-ant-auto-only"}),
                cwd=work,
            )
            assert r_auto_ant.returncode == 0, (
                f"Anthropic single-credential auto-detect failed: {r_auto_ant.stderr}\n{r_auto_ant.stdout}"
            )
        finally:
            ant_auto_srv.close()
        assert r_auto_ant.stdout.strip() == "Anthropic auto-detected."
        assert len(ant_auto_srv.requests) == 1 and ant_auto_srv.paths == ["/v1/messages"]
        assert ant_auto_srv.headers[0]["x-api-key"] == "sk-ant-auto-only"
        assert ant_auto_srv.requests[0]["model"] == "claude-opus-5-6"
        assert ant_auto_srv.requests[0]["output_config"] == {"effort": "medium"}

        home_auto_xai = root / "home_auto_xai"
        xai_auto_srv = mp.FakeResponses([[mp.say("xAI auto-detected.")]])
        try:
            r_auto_xai = run_hz(
                ["-p", "auto-detect xai", "--api-base", xai_auto_srv.url + "/v1"],
                env=_clean_auth_env(home_auto_xai, {"XAI_API_KEY": "xai-auto-only"}),
                cwd=work,
            )
            assert r_auto_xai.returncode == 0, (
                f"xAI single-credential auto-detect failed: {r_auto_xai.stderr}\n{r_auto_xai.stdout}"
            )
        finally:
            xai_auto_srv.close()
        assert r_auto_xai.stdout.strip() == "xAI auto-detected."
        assert len(xai_auto_srv.requests) == 1 and xai_auto_srv.paths == ["/v1/responses"]
        xh = {k.lower(): v for k, v in xai_auto_srv.headers[0].items()}
        assert xh.get("authorization") == "Bearer xai-auto-only"
        assert xai_auto_srv.requests[0]["model"] == "grok-4.7-build-fast"


def test_hooks_pre_bash_blocking() -> None:
    print("  [6/20] Lifecycle hooks: pre_bash blocks forbidden command and returns reason to model ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-hooks-") as td:
        root = Path(td)
        home = root / "home"
        home.mkdir()
        work = root / "work"
        work.mkdir()

        hook_script = home / "block_rm.sh"
        hook_script.write_text("#!/bin/sh\ngrep -q 'forbidden_cmd' && { echo 'policy denied' >&2; exit 1; }\nexit 0\n")
        hook_script.chmod(0o755)
        (home / "config.json").write_text(json.dumps({"hooks": {"pre_bash": [str(hook_script)]}}))

        srv = mp.FakeResponses([
            [mp.call("bash", 1, command="echo forbidden_cmd > nope.txt")],
            [mp.say("Understood, blocked.")],
        ])
        try:
            res = run_hz(
                ["-p", "try blocked", "--provider", "openai-responses", "--model", "gpt-6-astra",
                 "--api-base", srv.url + "/v1", "--auth", "none"],
                env=base_env(home),
                cwd=work,
            )
            assert res.returncode == 0, res.stderr
        finally:
            srv.close()

        assert not (work / "nope.txt").exists()
        assert "bash: blocked by hook: policy denied" in json.dumps(srv.requests[1]["input"])


def test_attach_immutable_blob_and_ephemeral_mode() -> None:
    print("  [7/20] `hz attach` immutable blob + delete/overwrite KV stability + ephemeral mode cleanup ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-attach-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        png_bytes = _make_1x1_png((12, 34, 56, 255))
        expected_b64 = base64.b64encode(png_bytes).decode("ascii")
        expected_data_url = f"data:image/png;base64,{expected_b64}"
        expected_sha = hashlib.sha256(png_bytes).hexdigest()

        shot_path = work / "shot.png"
        shot_path.write_bytes(png_bytes)

        obs: dict[str, object] = {}

        def turn2_handler(_body: dict) -> list[dict]:
            obs["shot_exists_at_turn2"] = shot_path.exists()
            return [mp.call("bash", 2, command="printf 'OVERWRITTEN_NOT_PNG' > shot.png && echo turn2-ok")]

        def turn3_handler(_body: dict) -> list[dict]:
            obs["shot_bytes_at_turn3"] = shot_path.read_bytes() if shot_path.exists() else None
            return [mp.say("Immutable attachment verified across turns.")]

        srv = mp.FakeResponses([
            [mp.call("bash", 1, command="hz attach shot.png && rm -f shot.png")],
            turn2_handler,
            turn3_handler,
        ])
        try:
            res = run_hz(
                ["-p", "Attach and inspect shot.png", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv.url + "/v1", "--auth", "none"],
                env=base_env(home),
                cwd=work,
            )
            assert res.returncode == 0, f"hz attach test failed: {res.stderr}\nstdout: {res.stdout}"
        finally:
            srv.close()

        assert len(srv.requests) == 3, f"expected 3 requests, got {len(srv.requests)}"
        assert obs.get("shot_exists_at_turn2") is False, "original shot.png should have been deleted on Turn 1"
        assert obs.get("shot_bytes_at_turn3") == b"OVERWRITTEN_NOT_PNG", "shot.png should have been overwritten on Turn 2"

        # Turn 1 had no image; Turn 2 and Turn 3 both received exact original PNG base64 bytes
        assert _extract_input_image_urls(srv.requests[0]) == []
        assert _extract_input_image_urls(srv.requests[1]) == [expected_data_url]
        assert _extract_input_image_urls(srv.requests[2]) == [expected_data_url]

        events = [json.loads(line) for line in res.stdout.strip().splitlines()]
        sess_path = Path(events[0]["path"])
        blob_file = sess_path / ".state" / "blobs" / f"{expected_sha}.png"
        assert blob_file.is_file(), f"immutable blob missing: {blob_file}"
        assert blob_file.read_bytes() == png_bytes

        # Ephemeral mode: `hz attach` still works, prompt omits editable context note, and /tmp/hz-ephemeral-* is cleaned up
        home_eph = root / "home_eph"
        eph_img = work / "eph.png"
        eph_img.write_bytes(png_bytes)
        before_eph = set(Path("/tmp").glob("hz-ephemeral-*"))

        eph_srv = mp.FakeResponses([
            [mp.call("bash", 1, command="hz attach eph.png && rm -f eph.png")],
            [mp.say("Ephemeral attach done.")],
        ])
        try:
            res_eph = run_hz(
                ["-p", "Attach eph.png ephemerally", "--json", "--persist", "ephemeral",
                 "--provider", "openai-responses", "--model", "gpt-6-astra",
                 "--api-base", eph_srv.url + "/v1", "--auth", "none"],
                env=base_env(home_eph),
                cwd=work,
            )
            assert res_eph.returncode == 0, f"hz ephemeral attach failed: {res_eph.stderr}\nstdout: {res_eph.stdout}"
        finally:
            eph_srv.close()

        assert len(eph_srv.requests) == 2
        assert "Your editable context is stored in" not in eph_srv.requests[0]["instructions"]
        assert "To view an image, run `hz attach <path>` via bash" in eph_srv.requests[0]["instructions"]
        assert _extract_input_image_urls(eph_srv.requests[1]) == [expected_data_url]

        eph_events = [json.loads(line) for line in res_eph.stdout.strip().splitlines()]
        eph_sess_path = Path(eph_events[0]["path"])
        assert str(eph_sess_path).startswith("/tmp/hz-ephemeral-")
        assert not eph_sess_path.exists(), f"ephemeral temp dir was not cleaned up: {eph_sess_path}"
        after_eph = set(Path("/tmp").glob("hz-ephemeral-*"))
        assert after_eph - before_eph == set(), f"leaked ephemeral dirs: {after_eph - before_eph}"
        assert not (home_eph / "sessions").exists()


def test_virtual_memory_pager_sigint_depth_and_sqlite_hook() -> None:
    print("  [8/20] 2-Stage Virtual Memory Pager + HANDZ_DEPTH guard + SIGINT cancel + SQLite FTS5 hook E2E ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-p8-") as td:
        root = Path(td)

        # ---- 1. Stage 1 (Zero-LLM Masking) -> Stage 2 (Pointer-Backed Compaction) E2E ----
        # With --compaction-threshold 2200: eff_keep = 733 tok (~2932 chars), mask_goal = 1650 tok.
        # Turn 1 produces a 6,000-char output (t001_c1.txt) + a 3,100-char hot-tail output (t001_c2.txt).
        # Before Turn 2, Stage 1 evicts t001_c1.txt below mask_goal WITHOUT any LLM summary call.
        # Turn 2 produces 6,000 chars of unmaskable assistant text so Turn 3 escalates to Stage 2 summary
        # with pointer footer referencing log/journal.jsonl and log/outputs/.
        home_pager = root / "home_pager"
        work_pager = root / "work_pager"
        work_pager.mkdir()

        srv_pager = mp.FakeResponses([
            [
                mp.say("Inspecting logs: " + "t" * 300),
                mp.call("bash", 1, command="python3 -c 'print(\"A\" * 6000)'"),
                mp.call("bash", 2, command="python3 -c 'print(\"B\" * 3100)'"),
            ],
            [
                mp.say("Unmaskable synthesis: " + "N" * 6000),
                mp.call("bash", 3, command="echo step2-ok"),
            ],
            [mp.say("## Goal\nInspect build logs\n## Progress\nTurn 1 logs archived.")],
            [mp.say("Pager Stage 1 and Stage 2 complete.")],
        ])
        try:
            res_pager = run_hz(
                ["-p", "Inspect build logs", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv_pager.url + "/v1", "--auth", "none",
                 "--compaction", "auto", "--compaction-threshold", "2200"],
                env=base_env(home_pager),
                cwd=work_pager,
            )
            assert res_pager.returncode == 0, f"pager E2E failed: {res_pager.stderr}\nstdout: {res_pager.stdout}"
        finally:
            srv_pager.close()

        assert len(srv_pager.requests) == 4, (
            f"expected 4 requests (T1, T2 stage-1 masked, Stage-2 summary, T3 compacted), got {len(srv_pager.requests)}"
        )

        pager_events = [json.loads(line) for line in res_pager.stdout.strip().splitlines()]
        sess_pager = Path(pager_events[0]["path"])
        t1_out = sess_pager / "log" / "outputs" / "t001_c1.txt"
        assert t1_out.is_file(), f"missing persisted Turn 1 output: {t1_out}"
        assert ("A" * 6000) in t1_out.read_text(encoding="utf-8")

        # Request 1 (Turn 2): Stage-1 zero-LLM masking applied directly without any LLM summary call!
        req1 = srv_pager.requests[1]
        assert "context summarization assistant" not in req1["instructions"]
        assert [t["name"] for t in req1["tools"]] == ["bash"]
        req1_input_json = json.dumps(req1["input"])
        assert "[output evicted from context;" in req1_input_json
        assert "log/outputs/t001_c1.txt" in req1_input_json
        assert ("A" * 100) not in req1_input_json, "evicted 6000-char payload should not be resent"
        assert ("B" * 100) in req1_input_json, "hot-tail output should remain unmasked on Turn 2"

        # Request 2: Stage-2 LLM summary compaction call
        req2 = srv_pager.requests[2]
        assert "context summarization assistant" in req2["instructions"]
        assert req2["tools"] == []

        # Request 3 (Turn 3): Compacted pointer-backed summary pointing to immutable logs
        req3 = srv_pager.requests[3]
        assert "context summarization assistant" not in req3["instructions"]
        req3_first_json = json.dumps(req3["input"][0])
        assert "<summary>" in req3_first_json
        assert "Turn 1 logs archived." in req3_first_json
        assert "[Immutable raw log:" in req3_first_json
        assert "log/journal.jsonl" in req3_first_json
        assert "log/outputs/" in req3_first_json

        pager_journal = [
            json.loads(line)
            for line in (sess_pager / "log" / "journal.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert any(e.get("kind") == "observation_mask" for e in pager_journal)
        assert any(e.get("kind") == "model_call" and e.get("purpose") == "compaction" for e in pager_journal)

        # ---- 2. HANDZ_DEPTH recursion guard ----
        res_depth = run_hz(
            ["-p", "hi"],
            env=base_env(root / "home_depth", {"HANDZ_DEPTH": "3"}),
            cwd=work_pager,
        )
        assert res_depth.returncode == 2, f"expected exit 2 for HANDZ_DEPTH=3, got {res_depth.returncode}: {res_depth.stderr}"
        assert "max recursion depth" in res_depth.stderr.lower()

        # ---- 3. SIGINT clean cancellation + no orphan grandchild ----
        home_sig = root / "home_sig"
        work_sig = root / "work_sig"
        work_sig.mkdir()
        pid_file = work_sig / "sleep.pid"
        sleep_cmd = 'sleep 30 & pid=$!; echo "$pid" > sleep.pid.tmp && mv sleep.pid.tmp sleep.pid; wait "$pid"'

        srv_sig = mp.FakeResponses([
            [mp.call("bash", 1, command=sleep_cmd)],
            [mp.say("should never reach turn 2")],
        ])
        proc: subprocess.Popen[str] | None = None
        sleep_pid: int | None = None
        try:
            proc = subprocess.Popen(
                [
                    str(HZ), "-p", "sleep 30", "--provider", "openai-responses",
                    "--model", "gpt-6-astra", "--api-base", srv_sig.url + "/v1", "--auth", "none",
                ],
                cwd=str(work_sig),
                env=base_env(home_sig),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            wait_deadline = time.monotonic() + 10.0
            while not pid_file.is_file():
                assert proc.poll() is None, (
                    f"hz exited before sleep child started (rc={proc.returncode}): {proc.stderr.read() if proc.stderr else ''}"
                )
                assert time.monotonic() < wait_deadline, "timed out waiting for sleep 30 grandchild to start"
                time.sleep(0.02)

            sleep_pid = int(pid_file.read_text(encoding="utf-8").strip())
            os.kill(sleep_pid, 0)  # confirm grandchild is alive before SIGINT

            t_sig = time.monotonic()
            proc.send_signal(signal.SIGINT)
            _sig_out, sig_err = proc.communicate(timeout=5.0)
            sig_elapsed = time.monotonic() - t_sig

            assert proc.returncode == 130, f"expected exit 130 on SIGINT, got {proc.returncode}: {sig_err}"
            assert sig_elapsed <= 1.5, f"hz took {sig_elapsed:.2f}s to exit after SIGINT (limit 1.5s)"

            dead = False
            reap_deadline = time.monotonic() + 0.5
            while time.monotonic() < reap_deadline:
                try:
                    os.kill(sleep_pid, 0)
                except (ProcessLookupError, PermissionError):
                    dead = True
                    break
                time.sleep(0.02)
            assert dead, f"sleep 30 grandchild (pid={sleep_pid}) survived SIGINT as an orphan!"
        finally:
            if sleep_pid is not None:
                try:
                    os.kill(sleep_pid, signal.SIGKILL)
                except OSError:
                    pass
            if proc is not None and proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2.0)
            srv_sig.close()

        # ---- 4. External SQLite FTS5 post_turn hook E2E + path traversal / symlink / FIFO rejection ----
        assert INDEX_MEMORY.is_file(), f"missing memory hook script: {INDEX_MEMORY}"
        home_hook = root / "home_hook"
        home_hook.mkdir()
        work_hook = root / "work_hook"
        work_hook.mkdir()
        mem_db = root / "memory.db"

        (work_hook / "AGENTS.md").write_text("SECRET_AGENTS_BLOAT_MARKER_999\n", encoding="utf-8")
        hook_cmd = f"{shlex.quote(sys.executable)} {shlex.quote(str(INDEX_MEMORY))}"
        (home_hook / "config.json").write_text(
            json.dumps({"hooks": {"post_turn": [{"command": hook_cmd, "timeout_s": 10}]}}),
            encoding="utf-8",
        )

        srv_hook = mp.FakeResponses([
            [mp.call("bash", 1, command="python3 -c 'print(\"UNIQUE_OUTPUT_\" + str(4000 + 242)); print(\"second_line_\" + str(8000 + 888))'")],
            [mp.say("Memory hook indexing completed.")],
        ])
        try:
            res_hook = run_hz(
                ["-p", "Investigate memory hook alpha_task_77", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv_hook.url + "/v1", "--auth", "none"],
                env=base_env(home_hook, {"HANDZ_MEMORY_DB": str(mem_db)}),
                cwd=work_hook,
            )
            assert res_hook.returncode == 0, f"SQLite hook E2E failed: {res_hook.stderr}\nstdout: {res_hook.stdout}"
        finally:
            srv_hook.close()

        assert mem_db.is_file(), f"post_turn hook did not create memory.db at {mem_db}"
        hook_events = [json.loads(line) for line in res_hook.stdout.strip().splitlines()]
        sess_hook = Path(hook_events[0]["path"])

        conn = sqlite3.connect(str(mem_db))
        try:
            user_rows = conn.execute(
                "SELECT text FROM events WHERE session_id = ? AND kind = 'user'",
                (sess_hook.name,),
            ).fetchall()
            assert len(user_rows) == 1, f"expected 1 user row, got {user_rows}"
            assert "Investigate memory hook alpha_task_77" in user_rows[0][0]
            assert "<context>" not in user_rows[0][0]
            assert "SECRET_AGENTS_BLOAT_MARKER_999" not in user_rows[0][0]

            tool_rows = conn.execute(
                "SELECT output_path, text FROM events WHERE session_id = ? AND kind = 'tool_result'",
                (sess_hook.name,),
            ).fetchall()
            assert len(tool_rows) == 1, f"expected 1 tool_result row, got {tool_rows}"
            assert tool_rows[0][0] is not None and tool_rows[0][0].endswith("t001_c1.txt")
            assert "UNIQUE_OUTPUT_4242" in tool_rows[0][1]
            assert "second_line_8888" in tool_rows[0][1]

            asst_rows = conn.execute(
                "SELECT text FROM events WHERE session_id = ? AND kind = 'assistant'",
                (sess_hook.name,),
            ).fetchall()
            assert len(asst_rows) == 1 and "Memory hook indexing completed." in asst_rows[0][0]

            fts_hit = conn.execute(
                "SELECT count(*) FROM events_fts WHERE events_fts MATCH 'UNIQUE_OUTPUT_4242'"
            ).fetchone()[0]
            assert fts_hit == 1, f"expected 1 FTS5 hit from t001_c1.txt, got {fts_hit}"
            fts_task = conn.execute(
                "SELECT count(*) FROM events_fts WHERE events_fts MATCH 'alpha_task_77'"
            ).fetchone()[0]
            assert fts_task == 1, f"expected 1 FTS5 hit for Turn 0 user task, got {fts_task}"
            fts_bloat = conn.execute(
                "SELECT count(*) FROM events_fts WHERE events_fts MATCH 'SECRET_AGENTS_BLOAT_MARKER_999'"
            ).fetchone()[0]
            assert fts_bloat == 0
        finally:
            conn.close()

        # Inject path traversal (/etc/passwd, ../config.json), symlink escape, and FIFO into journal.jsonl
        outputs_dir = sess_hook / "log" / "outputs"
        (outputs_dir / "escape_link.txt").symlink_to("/etc/passwd")
        os.mkfifo(outputs_dir / "hang_fifo.txt")

        malicious_entries = [
            {"turn": 99, "ts": 1700000001.0, "kind": "tool_result", "tool": "bash", "output": "/etc/passwd", "exit_code": 0},
            {"turn": 99, "ts": 1700000002.0, "kind": "tool_result", "tool": "bash", "output": "../../config.json", "exit_code": 0},
            {"turn": 99, "ts": 1700000003.0, "kind": "tool_result", "tool": "bash", "output": "escape_link.txt", "exit_code": 0},
            {"turn": 99, "ts": 1700000004.0, "kind": "tool_result", "tool": "bash", "output": "hang_fifo.txt", "exit_code": 0},
        ]
        with open(sess_hook / "log" / "journal.jsonl", "a", encoding="utf-8") as jf:
            for rec in malicious_entries:
                jf.write(json.dumps(rec) + "\n")

        hook_payload = json.dumps({
            "event": "post_turn",
            "session": sess_hook.name,
            "session_dir": str(sess_hook),
            "journal_path": str(sess_hook / "log" / "journal.jsonl"),
            "outputs_dir": str(outputs_dir),
            "cwd": str(work_hook),
        })
        r_sec = subprocess.run(
            [sys.executable, str(INDEX_MEMORY), "--db", str(mem_db)],
            input=hook_payload,
            capture_output=True,
            text=True,
            timeout=5,
        )
        assert r_sec.returncode == 0, f"index_memory security run failed: {r_sec.stderr}"

        conn = sqlite3.connect(str(mem_db))
        try:
            t99_rows = conn.execute(
                "SELECT output_path, text FROM events WHERE session_id = ? AND turn = 99 AND kind = 'tool_result' ORDER BY id",
                (sess_hook.name,),
            ).fetchall()
            assert len(t99_rows) == 4, f"expected 4 turn-99 rows, got {t99_rows}"
            # First 3 (absolute /etc/passwd, ../ traversal, escaping symlink) must resolve to output_path=None
            for idx in range(3):
                assert t99_rows[idx][0] is None, f"malicious path was not rejected: {t99_rows[idx]}"
            for out_p, txt in t99_rows:
                assert txt == "bash [exit 0]", f"unexpected leaked file content indexed: {txt!r}"
                assert "root:" not in txt
                assert "openai-responses" not in txt
                assert out_p is None or "passwd" not in out_p
            leaked = conn.execute(
                "SELECT count(*) FROM events WHERE text LIKE '%root:%' OR output_path LIKE '%passwd%'"
            ).fetchone()[0]
            assert leaked == 0
        finally:
            conn.close()


def test_attach_anthropic_chat_and_resume_fork_confinement() -> None:
    print("  [9/20] `hz attach` on Anthropic (base64) & Chat (image_url) + `--resume --fork` blob confinement ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-attach-multi-") as td:
        root = Path(td)
        work = root / "work"
        work.mkdir()

        png_bytes = _make_1x1_png((77, 88, 99, 255))
        expected_b64 = base64.b64encode(png_bytes).decode("ascii")
        expected_data_url = f"data:image/png;base64,{expected_b64}"
        expected_sha = hashlib.sha256(png_bytes).hexdigest()

        # ---- 1. Anthropic `source.type="base64"` + `--resume --fork` blob preservation & confinement ----
        home_ant = root / "home_ant"
        ant_env = base_env(home_ant, {"HZ_TEST_ANT_KEY": "sk-ant-attach-test"})
        (work / "ant_shot.png").write_bytes(png_bytes)

        ant_srv = mp.FakeAnthropic([
            [mp.tool_use("bash", 1, command="hz attach ant_shot.png && rm -f ant_shot.png")],
            [mp.text("Anthropic attached image verified.")],
        ])
        try:
            res_ant = run_hz(
                ["-p", "Inspect ant_shot.png", "--json", "--provider", "anthropic",
                 "--model", "claude-opus-5-5", "--api-base", ant_srv.url,
                 "--api-key-env", "HZ_TEST_ANT_KEY", "--auth", "api_key"],
                env=ant_env,
                cwd=work,
            )
            assert res_ant.returncode == 0, f"anthropic attach failed: {res_ant.stderr}\n{res_ant.stdout}"
        finally:
            ant_srv.close()

        assert len(ant_srv.requests) == 2
        assert not (work / "ant_shot.png").exists()
        assert mp.extract_anthropic_images(ant_srv.requests[0]) == []
        ant_imgs = mp.extract_anthropic_images(ant_srv.requests[1])
        assert ant_imgs == [{"type": "base64", "media_type": "image/png", "data": expected_b64}], (
            f"unexpected Anthropic image blocks: {ant_imgs}"
        )

        ant_events = [json.loads(line) for line in res_ant.stdout.strip().splitlines()]
        ant_sid = ant_events[0]["id"]
        ant_sdir = Path(ant_events[0]["path"])
        assert (ant_sdir / ".state" / "blobs" / f"{expected_sha}.png").read_bytes() == png_bytes

        ant_fork_srv = mp.FakeAnthropic([[mp.text("Anthropic forked image verified.")]])
        try:
            res_ant_fork = run_hz(
                ["--resume", ant_sid, "--fork", "--json", "--api-base", ant_fork_srv.url,
                 "-p", "Confirm attached image survives fork"],
                env=ant_env,
                cwd=work,
            )
            assert res_ant_fork.returncode == 0, f"anthropic fork failed: {res_ant_fork.stderr}\n{res_ant_fork.stdout}"
        finally:
            ant_fork_srv.close()

        ant_fork_events = [json.loads(line) for line in res_ant_fork.stdout.strip().splitlines()]
        ant_fork_sdir = Path(ant_fork_events[0]["path"])
        assert ant_fork_sdir != ant_sdir
        fork_ant_blob = ant_fork_sdir / ".state" / "blobs" / f"{expected_sha}.png"
        assert fork_ant_blob.is_file() and fork_ant_blob.read_bytes() == png_bytes
        fork_ant_tr = (ant_fork_sdir / "transcript.json").read_text(encoding="utf-8")
        assert str(ant_sdir / ".state" / "blobs") not in fork_ant_tr, "fork transcript leaked source blob path"
        assert str((ant_sdir / ".state" / "blobs").resolve()) not in fork_ant_tr, "fork transcript leaked resolved blob path"
        assert mp.extract_anthropic_images(ant_fork_srv.requests[0]) == [
            {"type": "base64", "media_type": "image/png", "data": expected_b64}
        ]

        # ---- 2. OpenAI Chat `image_url` data URI + `--resume --fork` blob preservation & confinement ----
        home_chat = root / "home_chat"
        chat_env = base_env(home_chat)
        (work / "chat_shot.png").write_bytes(png_bytes)

        chat_srv = mp.FakeChat([
            {"tool_calls": [("bash", {"command": "hz attach chat_shot.png && rm -f chat_shot.png"})]},
            {"content": "Chat attached image verified."},
        ])
        try:
            res_chat = run_hz(
                ["-p", "Inspect chat_shot.png", "--json", "--provider", "openai-chat",
                 "--model", "gpt-6-sol", "--api-base", chat_srv.url + "/v1", "--auth", "none"],
                env=chat_env,
                cwd=work,
            )
            assert res_chat.returncode == 0, f"chat attach failed: {res_chat.stderr}\n{res_chat.stdout}"
        finally:
            chat_srv.close()

        assert len(chat_srv.requests) == 2
        assert not (work / "chat_shot.png").exists()
        assert mp.extract_chat_images(chat_srv.requests[0]) == []
        assert mp.extract_chat_images(chat_srv.requests[1]) == [expected_data_url]

        chat_events = [json.loads(line) for line in res_chat.stdout.strip().splitlines()]
        chat_sid = chat_events[0]["id"]
        chat_sdir = Path(chat_events[0]["path"])
        assert (chat_sdir / ".state" / "blobs" / f"{expected_sha}.png").read_bytes() == png_bytes

        chat_fork_srv = mp.FakeChat([{"content": "Chat forked image verified."}])
        try:
            res_chat_fork = run_hz(
                ["--resume", chat_sid, "--fork", "--json", "--api-base", chat_fork_srv.url + "/v1",
                 "-p", "Confirm attached image survives chat fork"],
                env=chat_env,
                cwd=work,
            )
            assert res_chat_fork.returncode == 0, f"chat fork failed: {res_chat_fork.stderr}\n{res_chat_fork.stdout}"
        finally:
            chat_fork_srv.close()

        chat_fork_events = [json.loads(line) for line in res_chat_fork.stdout.strip().splitlines()]
        chat_fork_sdir = Path(chat_fork_events[0]["path"])
        assert chat_fork_sdir != chat_sdir
        fork_chat_blob = chat_fork_sdir / ".state" / "blobs" / f"{expected_sha}.png"
        assert fork_chat_blob.is_file() and fork_chat_blob.read_bytes() == png_bytes
        fork_chat_tr = (chat_fork_sdir / "transcript.json").read_text(encoding="utf-8")
        assert str(chat_sdir / ".state" / "blobs") not in fork_chat_tr, "chat fork transcript leaked source blob path"
        assert str((chat_sdir / ".state" / "blobs").resolve()) not in fork_chat_tr, "chat fork transcript leaked resolved blob path"
        assert mp.extract_chat_images(chat_fork_srv.requests[0]) == [expected_data_url]


def test_virtual_memory_pager_anthropic_chat_resume_and_modes() -> None:
    print("  [10/20] 2-Stage Pager on Anthropic & Chat (folded [harness]) + resumed rehydration + compaction modes ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-pager-ext-") as td:
        root = Path(td)
        work = root / "work"
        work.mkdir()

        # ---- 1. Anthropic 2-Stage Pager (Stage-1 zero-LLM masking -> Stage-2 pointer-backed summary) ----
        # threshold=3000 => eff_keep=1000, mask_goal=2250.
        # Turn 1 (500 in): bash prints A*5200 (~1300 tok). Before T2: ~1860 <= 3000 (no mask yet).
        # Turn 2 (2000 in): bash prints B*4400 (~1100 tok). Before T3: ~3160 > 3000 -> masks t001_c1 (~1705 <= 2250).
        # Turn 3 (1800 in): unmaskable text N*9600 (~2405 tok) + echo step3-ok -> Before T4: ~4255 > 3000;
        #   Stage 1 masks t002_c1 but ~3065 > 2250 -> escalates to Stage-2 LLM summary (Req 3) -> T4 (Req 4).
        home_ant = root / "home_ant"
        ant_srv = mp.FakeAnthropic([
            {
                "blocks": [mp.tool_use("bash", 1, command="python3 -c 'print(\"A\" * 5200)'")],
                "usage": {"input_tokens": 500, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0},
            },
            {
                "blocks": [mp.tool_use("bash", 2, command="python3 -c 'print(\"B\" * 4400)'")],
                "usage": {"input_tokens": 2000, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0},
            },
            {
                "blocks": [
                    mp.text("Unmaskable synthesis: " + "N" * 9600),
                    mp.tool_use("bash", 3, command="echo step3-ok"),
                ],
                "usage": {"input_tokens": 1800, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0},
            },
            [mp.text("## Goal\nInspect Anthropic build logs\n## Progress\nEarlier outputs archived.")],
            [mp.text("Anthropic pager complete.")],
        ])
        try:
            res_ant = run_hz(
                ["-p", "Inspect Anthropic logs", "--json", "--provider", "anthropic",
                 "--model", "claude-opus-5-5", "--api-base", ant_srv.url,
                 "--api-key-env", "HZ_TEST_ANT_KEY", "--auth", "api_key",
                 "--compaction", "auto", "--compaction-threshold", "3000"],
                env=base_env(home_ant, {"HZ_TEST_ANT_KEY": "sk-ant-pager"}),
                cwd=work,
            )
            assert res_ant.returncode == 0, f"anthropic pager failed: {res_ant.stderr}\n{res_ant.stdout}"
        finally:
            ant_srv.close()

        assert len(ant_srv.requests) == 5, f"expected 5 Anthropic requests, got {len(ant_srv.requests)}"
        req2_ant = ant_srv.requests[2]
        assert "context summarization assistant" not in json.dumps(req2_ant.get("system", ""))
        req2_ant_json = json.dumps(req2_ant["messages"])
        assert "[output evicted from context;" in req2_ant_json
        assert "log/outputs/t001_c1.txt" in req2_ant_json
        assert ("A" * 100) not in req2_ant_json
        assert ("B" * 100) in req2_ant_json

        req3_ant = ant_srv.requests[3]
        assert "context summarization assistant" in json.dumps(req3_ant.get("system", ""))
        assert not req3_ant.get("tools"), f"Anthropic summary call must omit tools: {req3_ant.get('tools')}"

        req4_ant = ant_srv.requests[4]
        assert "context summarization assistant" not in json.dumps(req4_ant.get("system", ""))
        req4_ant_first = json.dumps(req4_ant["messages"][0])
        assert "<summary>" in req4_ant_first and "Earlier outputs archived." in req4_ant_first
        assert "[Immutable raw log:" in req4_ant_first
        assert "log/journal.jsonl" in req4_ant_first and "log/outputs/" in req4_ant_first

        ant_sdir = Path(json.loads(res_ant.stdout.splitlines()[0])["path"])
        ant_journal = [
            json.loads(line)
            for line in (ant_sdir / "log" / "journal.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert any(e.get("kind") == "observation_mask" for e in ant_journal)
        assert any(e.get("kind") == "model_call" and e.get("purpose") == "compaction" for e in ant_journal)

        # ---- 2. OpenAI Chat 2-Stage Pager + folded `[harness]` note preserved during Stage-1 masking ----
        home_chat = root / "home_chat"
        chat_srv = mp.FakeChat([
            {
                "tool_calls": [("bash", {"command": "python3 -c 'print(\"A\" * 5200)'"})],
                "usage": {"prompt_tokens": 500, "completion_tokens": 20},
            },
            {
                "tool_calls": [("bash", {"command": "python3 -c 'print(\"B\" * 4400)'"})],
                "usage": {"prompt_tokens": 2000, "completion_tokens": 20},
            },
            {
                "content": "Unmaskable synthesis: " + "N" * 9600,
                "tool_calls": [("bash", {"command": "echo step3-ok"})],
                "usage": {"prompt_tokens": 1800, "completion_tokens": 2500},
            },
            {"content": "## Goal\nInspect Chat build logs\n## Progress\nChat logs archived."},
            {"content": "Chat pager complete."},
        ])
        try:
            res_chat = run_hz(
                ["-p", "Inspect Chat logs", "--json", "--provider", "openai-chat",
                 "--model", "gpt-6-sol", "--api-base", chat_srv.url + "/v1", "--auth", "none",
                 "--compaction", "auto", "--compaction-threshold", "3000"],
                env=base_env(home_chat),
                cwd=work,
            )
            assert res_chat.returncode == 0, f"chat pager failed: {res_chat.stderr}\n{res_chat.stdout}"
        finally:
            chat_srv.close()

        assert len(chat_srv.requests) == 5, f"expected 5 Chat requests, got {len(chat_srv.requests)}"
        req2_chat = chat_srv.requests[2]
        assert "context summarization assistant" not in req2_chat["messages"][0]["content"]
        tool_msgs_t3 = [m for m in req2_chat["messages"] if m.get("role") == "tool"]
        assert len(tool_msgs_t3) == 2, f"expected 2 tool messages on Chat T3: {tool_msgs_t3}"
        masked_c1 = tool_msgs_t3[0]["content"]
        assert "[output evicted from context;" in masked_c1
        assert "log/outputs/t001_c1.txt" in masked_c1
        assert "[harness] turn 1" in masked_c1, f"Chat folded [harness] note lost during Stage-1 mask: {masked_c1!r}"
        assert ("A" * 100) not in masked_c1
        assert ("B" * 100) in tool_msgs_t3[1]["content"]

        req3_chat = chat_srv.requests[3]
        assert "context summarization assistant" in req3_chat["messages"][0]["content"]
        assert not req3_chat.get("tools"), f"Chat summary call must omit tools: {req3_chat.get('tools')}"

        req4_chat = chat_srv.requests[4]
        assert req4_chat["messages"][0]["role"] == "system"
        assert "context summarization assistant" not in req4_chat["messages"][0]["content"]
        req4_chat_first = json.dumps(req4_chat["messages"][1])
        assert "<summary>" in req4_chat_first and "Chat logs archived." in req4_chat_first
        assert "[Immutable raw log:" in req4_chat_first
        assert "log/journal.jsonl" in req4_chat_first and "log/outputs/" in req4_chat_first

        chat_sdir = Path(json.loads(res_chat.stdout.splitlines()[0])["path"])
        chat_journal = [
            json.loads(line)
            for line in (chat_sdir / "log" / "journal.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert any(e.get("kind") == "observation_mask" for e in chat_journal)
        assert any(e.get("kind") == "model_call" and e.get("purpose") == "compaction" for e in chat_journal)

        # ---- 3. Resumed-session `rehydrateToolOutputPaths` references pre-resume `log/outputs/t001_c1.txt` ----
        home_rehy = root / "home_rehy"
        rehy_env = base_env(home_rehy)
        srv_init = mp.FakeResponses([
            [mp.call("bash", 1, command="python3 -c 'print(\"R\" * 5200)'")],
            [mp.say("Initial durable run complete.")],
        ])
        try:
            r_init = run_hz(
                ["-p", "Produce large output", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv_init.url + "/v1", "--auth", "none",
                 "--compaction", "off"],
                env=rehy_env,
                cwd=work,
            )
            assert r_init.returncode == 0, f"rehydrate init failed: {r_init.stderr}"
        finally:
            srv_init.close()

        rehy_ev = json.loads(r_init.stdout.splitlines()[0])
        rehy_sid = rehy_ev["id"]
        rehy_sdir = Path(rehy_ev["path"])
        assert (rehy_sdir / "log" / "outputs" / "t001_c1.txt").is_file()

        srv_res = mp.FakeResponses([[mp.say("Resumed mask verified.")]])
        try:
            r_res = run_hz(
                ["--resume", rehy_sid, "--api-base", srv_res.url + "/v1",
                 "--compaction", "mask_only", "--compaction-threshold", "1500",
                 "-p", "Continue with recent hot-tail context: " + "H" * 2400],
                env=rehy_env,
                cwd=work,
            )
            assert r_res.returncode == 0, f"rehydrate resume failed: {r_res.stderr}"
        finally:
            srv_res.close()

        assert len(srv_res.requests) == 1
        res_wire = json.dumps(srv_res.requests[0]["input"])
        assert "[output evicted from context;" in res_wire
        assert "log/outputs/t001_c1.txt" in res_wire, f"rehydrated output path missing: {res_wire[:600]}"
        assert ("R" * 100) not in res_wire

        # ---- 4. Explicit `--compaction mask_only`, `--compaction summarize`, and `--compaction off` ----
        # 4a. mask_only: masks old tool outputs, NEVER makes a Stage-2 LLM summary call even when over threshold.
        home_mo = root / "home_mask_only"
        srv_mo = mp.FakeResponses([
            [
                mp.say("Gather logs: " + "t" * 300),
                mp.call("bash", 1, command="python3 -c 'print(\"A\" * 6000)'"),
                mp.call("bash", 2, command="python3 -c 'print(\"B\" * 3100)'"),
            ],
            [
                mp.say("Heavy unmaskable text: " + "M" * 6000),
                mp.call("bash", 3, command="echo mo-step2"),
            ],
            [mp.say("mask_only finished without summary.")],
        ])
        try:
            r_mo = run_hz(
                ["-p", "Test mask_only", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv_mo.url + "/v1", "--auth", "none",
                 "--compaction", "mask_only", "--compaction-threshold", "2200"],
                env=base_env(home_mo),
                cwd=work,
            )
            assert r_mo.returncode == 0, f"mask_only failed: {r_mo.stderr}"
        finally:
            srv_mo.close()

        assert len(srv_mo.requests) == 3, f"mask_only must not add summary request, got {len(srv_mo.requests)}"
        for r in srv_mo.requests:
            assert "context summarization assistant" not in r["instructions"]
        mo_req2_json = json.dumps(srv_mo.requests[2]["input"])
        assert "log/outputs/t001_c1.txt" in mo_req2_json and "log/outputs/t001_c2.txt" in mo_req2_json
        assert ("A" * 100) not in mo_req2_json and ("B" * 100) not in mo_req2_json
        mo_sdir = Path(json.loads(r_mo.stdout.splitlines()[0])["path"])
        mo_journal = [
            json.loads(line)
            for line in (mo_sdir / "log" / "journal.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert any(e.get("kind") == "observation_mask" for e in mo_journal)
        assert not any(e.get("kind") == "model_call" and e.get("purpose") == "compaction" for e in mo_journal)

        # 4b. summarize: skips Stage-1 masking completely and jumps directly to Stage-2 LLM summary.
        home_sum = root / "home_summarize"
        home_sum.mkdir(parents=True, exist_ok=True)
        (home_sum / "config.json").write_text(
            json.dumps({"compaction": {"keep_recent_tokens": 200}}),
            encoding="utf-8",
        )
        srv_sum = mp.FakeResponses([
            [
                mp.say("Step 1 logs: " + "t" * 200),
                mp.call("bash", 1, command="python3 -c 'print(\"A\" * 6000)'"),
            ],
            {
                "output": [
                    mp.say("Step 2 logs: " + "u" * 200),
                    mp.call("bash", 2, command="python3 -c 'print(\"B\" * 4000)'"),
                ],
                "usage": {"input_tokens": 2600, "output_tokens": 50},
            },
            [mp.say("## Goal\nDirect summarize\n## Progress\nSummarized directly.")],
            [mp.say("summarize mode finished.")],
        ])
        try:
            r_sum = run_hz(
                ["-p", "Test summarize", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv_sum.url + "/v1", "--auth", "none",
                 "--compaction", "summarize", "--compaction-threshold", "2800"],
                env=base_env(home_sum),
                cwd=work,
            )
            assert r_sum.returncode == 0, f"summarize mode failed: {r_sum.stderr}"
        finally:
            srv_sum.close()

        assert len(srv_sum.requests) == 4, f"expected 4 requests in summarize mode, got {len(srv_sum.requests)}"
        assert "context summarization assistant" in srv_sum.requests[2]["instructions"]
        assert srv_sum.requests[2]["tools"] == []
        req3_first = json.dumps(srv_sum.requests[3]["input"][0])
        assert "<summary>" in req3_first and "Immutable raw log:" in req3_first, req3_first[:400]
        sum_sdir = Path(json.loads(r_sum.stdout.splitlines()[0])["path"])
        sum_journal = [
            json.loads(line)
            for line in (sum_sdir / "log" / "journal.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert not any(e.get("kind") == "observation_mask" for e in sum_journal)
        assert any(e.get("kind") == "model_call" and e.get("purpose") == "compaction" for e in sum_journal)

        # 4c. off: performs neither Stage-1 masking nor Stage-2 summarization.
        home_off = root / "home_off"
        srv_off = mp.FakeResponses([
            [
                mp.say("Gather logs: " + "t" * 300),
                mp.call("bash", 1, command="python3 -c 'print(\"A\" * 6000)'"),
                mp.call("bash", 2, command="python3 -c 'print(\"B\" * 3100)'"),
            ],
            [mp.say("off mode finished.")],
        ])
        try:
            r_off = run_hz(
                ["-p", "Test off", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv_off.url + "/v1", "--auth", "none",
                 "--compaction", "off", "--compaction-threshold", "2200"],
                env=base_env(home_off),
                cwd=work,
            )
            assert r_off.returncode == 0, f"off mode failed: {r_off.stderr}"
        finally:
            srv_off.close()

        assert len(srv_off.requests) == 2
        off_req1_json = json.dumps(srv_off.requests[1]["input"])
        assert ("A" * 100) in off_req1_json and "[output evicted from context;" not in off_req1_json
        off_sdir = Path(json.loads(r_off.stdout.splitlines()[0])["path"])
        off_journal = [
            json.loads(line)
            for line in (off_sdir / "log" / "journal.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert not any(e.get("kind") == "observation_mask" for e in off_journal)
        assert not any(e.get("kind") == "model_call" and e.get("purpose") == "compaction" for e in off_journal)


def test_provider_bound_resume_and_same_provider_model_switch() -> None:
    print("  [11/20] Provider-bound `--resume` rejection + same-provider `--model` switch E2E ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-pbound-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()
        env = base_env(home, {"HZ_TEST_ANT_KEY": "sk-ant-pbound"})

        # 1. Start durable session on openai-responses (tool call + reply)
        resp_srv = mp.FakeResponses([
            [mp.call("bash", 1, command="echo step1-resp > bound.txt")],
            [mp.say("Responses step 1 done.")],
            [mp.call("bash", 2, command="echo step2-same >> bound.txt")],
            [mp.say("Same-provider model switch done.")],
        ])
        ant_srv = mp.FakeAnthropic([
            [mp.text("Anthropic should never be called.")],
        ])
        try:
            r1 = run_hz(
                ["-p", "Start provider-bound task", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", resp_srv.url + "/v1", "--auth", "none"],
                env=env,
                cwd=work,
            )
            assert r1.returncode == 0, f"step 1 failed: {r1.stderr}\n{r1.stdout}"

            ev1 = json.loads(r1.stdout.splitlines()[0])
            sid = ev1["id"]
            sdir = Path(ev1["path"])
            assert (work / "bound.txt").read_text(encoding="utf-8").strip() == "step1-resp"
            assert len(resp_srv.requests) == 2
            assert resp_srv.requests[0]["model"] == "gpt-6-astra"

            cfg_path = sdir / "config.json"
            tr_path = sdir / "transcript.json"
            orig_cfg_bytes = cfg_path.read_bytes()
            orig_tr_bytes = tr_path.read_bytes()
            orig_cfg = json.loads(orig_cfg_bytes.decode("utf-8"))
            assert orig_cfg["provider"] == "openai-responses"

            # 2. Cross-provider --resume to anthropic must fail closed without mutating session files or hitting network
            r_bad = run_hz(
                ["--resume", sid, "--provider", "anthropic", "--api-base", ant_srv.url,
                 "--api-key-env", "HZ_TEST_ANT_KEY", "--auth", "api_key", "-p", "try switch"],
                env=env,
                cwd=work,
            )
            assert r_bad.returncode != 0, (
                f"expected non-zero exit for cross-provider --resume, got 0\nstdout: {r_bad.stdout}\nstderr: {r_bad.stderr}"
            )
            assert "cannot switch provider" in r_bad.stderr.lower(), (
                f"expected 'cannot switch provider' in stderr, got: {r_bad.stderr!r}"
            )
            assert len(ant_srv.requests) == 0, f"cross-provider resume hit anthropic server: {len(ant_srv.requests)}"
            assert len(resp_srv.requests) == 2, f"unexpected responses requests during rejected resume: {len(resp_srv.requests)}"
            assert cfg_path.read_bytes() == orig_cfg_bytes, "config.json was modified on rejected cross-provider resume"
            assert tr_path.read_bytes() == orig_tr_bytes, "transcript.json was modified on rejected cross-provider resume"

            # 3. Same-provider --resume with --model override succeeds and sends new model on the wire
            r_same = run_hz(
                ["--resume", sid, "--model", "gpt-6.2-astra", "-p", "continue on gpt-6.2-astra"],
                env=env,
                cwd=work,
            )
            assert r_same.returncode == 0, f"same-provider model switch failed: {r_same.stderr}\n{r_same.stdout}"
        finally:
            ant_srv.close()
            resp_srv.close()

        assert r_same.stdout.strip() == "Same-provider model switch done."
        assert len(resp_srv.requests) == 4, f"expected 4 total responses requests, got {len(resp_srv.requests)}"
        assert resp_srv.requests[2]["model"] == "gpt-6.2-astra", (
            f"model override did not hit wire on turn 3: {resp_srv.requests[2].get('model')!r}"
        )
        assert resp_srv.requests[3]["model"] == "gpt-6.2-astra", (
            f"model override did not hit wire on turn 4: {resp_srv.requests[3].get('model')!r}"
        )
        req2_json = json.dumps(resp_srv.requests[2]["input"])
        assert "Responses step 1 done." in req2_json, "prior assistant reply missing after same-provider resume"
        assert "continue on gpt-6.2-astra" in req2_json, "follow-up prompt missing after same-provider resume"
        assert (work / "bound.txt").read_text(encoding="utf-8").splitlines() == ["step1-resp", "step2-same"]
        cfg_after = json.loads((sdir / "config.json").read_text(encoding="utf-8"))
        assert cfg_after["provider"] == "openai-responses"


def test_on_session_start_lifecycle_hook() -> None:
    print("  [12/20] `on_session_start` lifecycle hook payload & injected note E2E ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-start-hook-") as td:
        root = Path(td)
        home = root / "home"
        home.mkdir()
        work = root / "work"
        work.mkdir()
        captured_path = root / "start_payload.json"

        hook_py = root / "on_start.py"
        hook_py.write_text(
            "import json, sys\n"
            f"data = json.load(sys.stdin)\n"
            f"open({str(captured_path)!r}, 'w', encoding='utf-8').write(json.dumps(data))\n"
            "print(json.dumps({'note': '[session-start] injected policy context'}))\n",
            encoding="utf-8",
        )
        hook_cmd = f"{shlex.quote(sys.executable)} {shlex.quote(str(hook_py))}"
        (home / "config.json").write_text(
            json.dumps({"hooks": {"on_session_start": [{"command": hook_cmd, "timeout_s": 10}]}}),
            encoding="utf-8",
        )

        srv = mp.FakeResponses([[mp.say("Session start hook verified.")]])
        try:
            res = run_hz(
                ["-p", "Verify session start hook", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv.url + "/v1", "--auth", "none"],
                env=base_env(home),
                cwd=work,
            )
            assert res.returncode == 0, f"on_session_start hook failed: {res.stderr}\n{res.stdout}"
        finally:
            srv.close()

        assert captured_path.is_file(), "on_session_start hook did not run"
        payload = json.loads(captured_path.read_text(encoding="utf-8"))
        sess_ev = json.loads(res.stdout.splitlines()[0])
        sess_path = Path(sess_ev["path"])

        assert payload["event"] == "on_session_start"
        assert payload["session"] == sess_path.name
        assert Path(payload["cwd"]).resolve() == work.resolve()
        assert Path(payload["session_dir"]).resolve() == sess_path.resolve()
        assert Path(payload["journal_path"]).resolve() == (sess_path / "log" / "journal.jsonl").resolve()
        assert Path(payload["outputs_dir"]).resolve() == (sess_path / "log" / "outputs").resolve()
        assert "[session-start] injected policy context" in json.dumps(srv.requests[0]["input"])


def test_cli_budget_hygiene_timeout_and_sigterm() -> None:
    print("  [13/20] CLI flags (--max-turns, --max-cost, --context-window, --raw-output, --bash-timeout, SIGTERM) ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-flags-") as td:
        root = Path(td)
        work = root / "work"
        work.mkdir()

        # ---- 1. `--max-turns 2` + `--context-window 64000` ----
        srv_mt = mp.FakeResponses([
            [mp.call("bash", 1, command="echo turn1-ok")],
            [mp.call("bash", 2, command="echo turn2-ok")],
            [mp.say("should never reach turn 3")],
        ])
        try:
            r_mt = run_hz(
                ["-p", "Run capped turns", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv_mt.url + "/v1", "--auth", "none",
                 "--max-turns", "2", "--context-window", "64000"],
                env=base_env(root / "home_mt"),
                cwd=work,
            )
            assert r_mt.returncode == 0, f"--max-turns failed: {r_mt.stderr}\n{r_mt.stdout}"
        finally:
            srv_mt.close()

        assert len(srv_mt.requests) == 2, f"expected stop at 2 turns, got {len(srv_mt.requests)}"
        mt_req1 = json.dumps(srv_mt.requests[1]["input"])
        assert "[harness] turn 1/2" in mt_req1, f"missing turn 1/2 in status line: {mt_req1}"
        assert "/ 64,000" in mt_req1, f"missing 64,000 context window in status line: {mt_req1}"
        mt_events = [json.loads(line) for line in r_mt.stdout.strip().splitlines()]
        assert mt_events[-1]["type"] == "result" and mt_events[-1]["status"] == "stopped_max_turns"

        # ---- 2. `--max-cost 0.05` with USD-per-1M `pricing` in config.json ----
        # Per call: 40 uncached * 500 + 160 cached * 50 + 10 out * 1000 = 38,000 / 1e6 = $0.038 (~$0.04).
        # Turn 2 wire request shows `$0.04/$0.05`; after Turn 2 total is $0.076 >= $0.05 -> stopped_max_cost.
        home_cost = root / "home_cost"
        home_cost.mkdir()
        (home_cost / "config.json").write_text(
            json.dumps({"pricing": {"input": 500.0, "cached_input": 50.0, "output": 1000.0}}),
            encoding="utf-8",
        )
        cost_usage = {
            "input_tokens": 200,
            "input_tokens_details": {"cached_tokens": 160},
            "output_tokens": 10,
        }
        srv_cost = mp.FakeResponses([
            {"output": [mp.call("bash", 1, command="echo cost1")], "usage": cost_usage},
            {"output": [mp.call("bash", 2, command="echo cost2")], "usage": cost_usage},
            [mp.say("should never reach turn 3")],
        ])
        try:
            r_cost = run_hz(
                ["-p", "Run cost capped task", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv_cost.url + "/v1", "--auth", "none",
                 "--max-cost", "0.05"],
                env=base_env(home_cost),
                cwd=work,
            )
            assert r_cost.returncode == 0, f"--max-cost failed: {r_cost.stderr}\n{r_cost.stdout}"
        finally:
            srv_cost.close()

        assert len(srv_cost.requests) == 2, f"expected cost cap stop after 2 calls, got {len(srv_cost.requests)}"
        cost_req1 = json.dumps(srv_cost.requests[1]["input"])
        assert "$0.04/$0.05" in cost_req1, f"missing $0.04/$0.05 meter in status line: {cost_req1}"
        cost_events = [json.loads(line) for line in r_cost.stdout.strip().splitlines()]
        assert cost_events[-1]["type"] == "result" and cost_events[-1]["status"] == "stopped_max_cost"
        cost_sdir = Path(cost_events[0]["path"])
        cost_meta = json.loads((cost_sdir / ".state" / "meta.json").read_text())
        assert cost_meta["cost_usd"] >= 0.05 and abs(cost_meta["cost_usd"] - 0.076) < 1e-6

        # ---- 3. `--raw-output` preserves raw ANSI and `\r` bytes vs default stripping ----
        ansi_cmd = r"""python3 -c 'import sys; sys.stdout.write("\x1b[31mRED\x1b[0m\n10%\r100%\n")'"""
        for raw_flag in (False, True):
            srv_hyg = mp.FakeResponses([
                [mp.call("bash", 1, command=ansi_cmd)],
                [mp.say("hygiene checked")],
            ])
            try:
                args = [
                    "-p", "Check output hygiene", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "gpt-6-astra",
                    "--api-base", srv_hyg.url + "/v1", "--auth", "none",
                ]
                if raw_flag:
                    args.append("--raw-output")
                r_hyg = run_hz(args, env=base_env(root / f"home_hyg_{int(raw_flag)}"), cwd=work)
                assert r_hyg.returncode == 0, f"hygiene raw={raw_flag} failed: {r_hyg.stderr}"
            finally:
                srv_hyg.close()

            tool_outs = [
                it["output"]
                for it in srv_hyg.requests[1]["input"]
                if isinstance(it, dict) and it.get("type") == "function_call_output"
            ]
            assert len(tool_outs) == 1
            out_txt = tool_outs[0]
            if raw_flag:
                assert "\x1b[31mRED\x1b[0m" in out_txt, f"--raw-output stripped ANSI: {out_txt!r}"
                assert "10%\r100%" in out_txt, f"--raw-output stripped CR: {out_txt!r}"
            else:
                assert "RED" in out_txt and "100%" in out_txt
                assert "\x1b[31m" not in out_txt, f"default hygiene kept ANSI: {out_txt!r}"
                assert "10%\r" not in out_txt, f"default hygiene kept CR overwrite: {out_txt!r}"

        # ---- 4. `--bash-timeout 2`: schema says `(default 2s)` and kills `sleep 10` ----
        srv_to = mp.FakeResponses([
            [mp.call("bash", 1, command="sleep 10")],
            [mp.say("Timeout handled.")],
        ])
        try:
            r_to = run_hz(
                ["-p", "Test bash timeout", "--persist", "ephemeral",
                 "--provider", "openai-responses", "--model", "gpt-6-astra",
                 "--api-base", srv_to.url + "/v1", "--auth", "none",
                 "--bash-timeout", "2"],
                env=base_env(root / "home_to"),
                cwd=work,
            )
            assert r_to.returncode == 0, f"--bash-timeout failed: {r_to.stderr}"
        finally:
            srv_to.close()

        assert len(srv_to.requests) == 2
        assert "(default 2s)" in srv_to.requests[0]["tools"][0]["description"]
        assert "[killed after 2s timeout]" in json.dumps(srv_to.requests[1]["input"])

        # ---- 5. `SIGTERM` clean shutdown in `--persist ephemeral`: exit 143, ephemeral dir cleaned, no orphan ----
        work_term = root / "work_term"
        work_term.mkdir()
        pid_file = work_term / "sleep_term.pid"
        sleep_cmd = 'sleep 30 & pid=$!; echo "$pid" > sleep_term.pid.tmp && mv sleep_term.pid.tmp sleep_term.pid; wait "$pid"'
        srv_term = mp.FakeResponses([
            [mp.call("bash", 1, command=sleep_cmd)],
            [mp.say("should never reach turn 2")],
        ])
        proc: subprocess.Popen[str] | None = None
        sleep_pid: int | None = None
        try:
            proc = subprocess.Popen(
                [
                    str(HZ), "-p", "sleep 30 under SIGTERM", "--json", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "gpt-6-astra",
                    "--api-base", srv_term.url + "/v1", "--auth", "none",
                ],
                cwd=str(work_term),
                env=base_env(root / "home_term"),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            deadline = time.monotonic() + 10.0
            while not pid_file.is_file():
                assert proc.poll() is None, (
                    f"hz exited before sleep child started (rc={proc.returncode}): {proc.stderr.read() if proc.stderr else ''}"
                )
                assert time.monotonic() < deadline, "timed out waiting for SIGTERM sleep grandchild"
                time.sleep(0.02)

            sleep_pid = int(pid_file.read_text(encoding="utf-8").strip())
            os.kill(sleep_pid, 0)

            t_term = time.monotonic()
            proc.send_signal(signal.SIGTERM)
            term_out, term_err = proc.communicate(timeout=5.0)
            term_elapsed = time.monotonic() - t_term

            assert proc.returncode == 143, f"expected exit 143 on SIGTERM, got {proc.returncode}: {term_err}"
            assert term_elapsed <= 1.5, f"hz took {term_elapsed:.2f}s to exit after SIGTERM"

            term_lines = [line for line in term_out.splitlines() if line.strip()]
            assert term_lines, "expected initial JSON session event before SIGTERM"
            eph_path = Path(json.loads(term_lines[0])["path"])
            assert str(eph_path).startswith("/tmp/hz-ephemeral-")
            assert not eph_path.exists(), f"ephemeral dir leaked after SIGTERM: {eph_path}"

            dead = False
            reap_deadline = time.monotonic() + 0.5
            while time.monotonic() < reap_deadline:
                try:
                    os.kill(sleep_pid, 0)
                except (ProcessLookupError, PermissionError):
                    dead = True
                    break
                time.sleep(0.02)
            assert dead, f"sleep 30 grandchild (pid={sleep_pid}) survived SIGTERM as an orphan!"
        finally:
            if sleep_pid is not None:
                try:
                    os.kill(sleep_pid, signal.SIGKILL)
                except OSError:
                    pass
            if proc is not None and proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2.0)
            srv_term.close()


def test_ws_live_steer_and_reactive_401_oauth_refresh() -> None:
    print("  [14/20] Live WebSocket `response.steer` E2E + Reactive HTTP 401 OAuth refresh E2E ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-ws-401-") as td:
        root = Path(td)
        work = root / "work"
        work.mkdir()

        # ---- 1. Live WebSocket `response.steer` E2E via `hz serve` ----
        ws_srv = mp.FakeResponsesWS([
            {
                "output": [mp.say("Initial WS draft.")],
                "hold": True,
                "continue": [mp.say("Steered WS final.")],
            }
        ])
        serve_proc: subprocess.Popen[str] | None = None
        try:
            serve_proc = subprocess.Popen(
                [str(HZ), "serve", "--host", "127.0.0.1", "--port", "0", "--json"],
                cwd=str(work),
                env=base_env(root / "home_ws_steer"),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
            )
            assert serve_proc.stdout is not None
            ready_line = serve_proc.stdout.readline()
            assert ready_line, (
                f"hz serve exited before ready line; stderr={serve_proc.stderr.read() if serve_proc.stderr else ''}"
            )
            serve_url = json.loads(ready_line)["url"]

            def serve_req(method: str, path: str, body: dict | None = None, timeout: float = 15.0) -> tuple[int, str]:
                data = json.dumps(body).encode("utf-8") if body is not None else None
                headers = {"Content-Type": "application/json"} if data is not None else {}
                req = urllib.request.Request(f"{serve_url}{path}", data=data, headers=headers, method=method)
                with urllib.request.urlopen(req, timeout=timeout) as resp:
                    return resp.status, resp.read().decode("utf-8")

            st_create, raw_create = serve_req(
                "POST",
                "/sessions",
                {
                    "cwd": str(work),
                    "provider": "openai-responses",
                    "model": "gpt-6-astra",
                    "api_base": ws_srv.url + "/v1",
                    "auth": "none",
                    "ws_mode": "on",
                    "steerable": True,
                    "shell_mode": "fast",
                },
            )
            assert st_create == 201, f"POST /sessions failed: {st_create} {raw_create}"
            sid = json.loads(raw_create)["id"]

            st_turn, raw_turn = serve_req(
                "POST",
                f"/sessions/{sid}/turns",
                {"text": "Start draft", "steerable": True},
            )
            assert st_turn == 202, f"POST /sessions/{sid}/turns failed: {st_turn} {raw_turn}"
            assert ws_srv.holding.wait(timeout=10.0), "FakeResponsesWS never entered hold state"

            st_steer, raw_steer = serve_req(
                "POST",
                f"/sessions/{sid}/steer",
                {"text": "pivot to final"},
            )
            assert st_steer == 200, f"POST /sessions/{sid}/steer failed: {st_steer} {raw_steer}"
            assert json.loads(raw_steer).get("ok") is True

            st_ev, sse_raw = serve_req("GET", f"/sessions/{sid}/events", timeout=15.0)
            assert st_ev == 200, f"GET /sessions/{sid}/events failed: {st_ev} {sse_raw}"
            assert "event: delivered\n" in sse_raw, f"missing delivered SSE event: {sse_raw[:400]}"
            assert '"steered":true' in sse_raw and "pivot to final" in sse_raw
            assert "Steered WS final." in sse_raw and "event: turn_end\n" in sse_raw
            assert len(ws_srv.creates) == 1 and len(ws_srv.http) == 0
            assert len(ws_srv.steers) == 1
            assert ws_srv.steers[0]["type"] == "response.steer"
            assert ws_srv.steers[0]["previous_response_id"] == "resp1"
            assert ws_srv.steers[0]["input"] == "pivot to final"
        finally:
            ws_srv.close()
            if serve_proc is not None:
                serve_proc.send_signal(signal.SIGTERM)
                try:
                    serve_proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    serve_proc.kill()
                    serve_proc.wait()

        # ---- 2. Reactive mid-run HTTP 401 -> OAuth refresh -> retry E2E ----
        home_401 = root / "home_401"
        auth_srv = mp.FakeAuth(rotate_refresh_tokens=True)
        resp_srv = mp.FakeResponses([
            ("error", 401, {"error": {"code": "invalid_api_key", "message": "token revoked"}}),
            [mp.say("Recovered after reactive 401.")],
        ])
        try:
            # Token is NOT expired locally so initial call uses stale-but-unexpired and triggers reactive 401 refresh!
            mp.signed_in_store(home_401, access="stale-but-unexpired", expires_in=3600.0)
            r_401 = run_hz(
                ["-p", "Verify reactive 401 refresh", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", resp_srv.url + "/v1", "--auth", "chatgpt"],
                env=base_env(home_401, {"HANDZ_AUTH_BASE": auth_srv.url}),
                cwd=work,
            )
            assert r_401.returncode == 0, f"reactive 401 refresh failed: {r_401.stderr}\n{r_401.stdout}"
        finally:
            auth_srv.close()
            resp_srv.close()

        assert r_401.stdout.strip() == "Recovered after reactive 401."
        assert len(resp_srv.requests) == 2
        h0 = {k.lower(): v for k, v in resp_srv.headers[0].items()}
        h1 = {k.lower(): v for k, v in resp_srv.headers[1].items()}
        assert h0["authorization"] == "Bearer stale-but-unexpired"
        assert h1["authorization"] == "Bearer access-1"
        assert len(auth_srv.forms) == 1 and auth_srv.forms[0]["grant_type"] == "refresh_token"
        saved = json.loads((home_401 / "auth.json").read_text(encoding="utf-8"))
        assert saved["accounts"]["user-1"]["refresh_token"] == "refresh-1"


def test_sqlite_memory_hook_edge_cases() -> None:
    print("  [15/20] `index_memory.py` edge cases (partial line, truncation reset, >512 KiB cap, bad FTS5, ephemeral) ...")
    assert INDEX_MEMORY.is_file(), f"missing memory hook script: {INDEX_MEMORY}"
    with tempfile.TemporaryDirectory(prefix="hz-wire-mem-edge-") as td:
        root = Path(td)
        db = root / "edge_memory.db"
        sdir = root / "sess_edge"
        log_dir = sdir / "log"
        out_dir = log_dir / "outputs"
        out_dir.mkdir(parents=True)
        jpath = log_dir / "journal.jsonl"

        def run_indexer(payload: dict) -> subprocess.CompletedProcess:
            return subprocess.run(
                [sys.executable, str(INDEX_MEMORY), "--db", str(db)],
                input=json.dumps(payload),
                capture_output=True,
                text=True,
                timeout=10,
            )

        base_payload = {
            "event": "post_turn",
            "session": "sess_edge",
            "session_dir": str(sdir),
            "journal_path": str(jpath),
            "outputs_dir": str(out_dir),
            "cwd": str(root),
        }

        # 1. Partial non-`\n`-terminated trailing line cursor preservation
        line1 = json.dumps({"turn": 1, "ts": 1700000001.0, "kind": "user", "text": "COMPLETE_LINE_ONE"}) + "\n"
        part_a = '{"turn": 2, "ts": 1700000002.0, "kind": "user", "text": "SPLIT_LINE_'
        part_b = 'TWO"}\n'
        jpath.write_bytes(line1.encode("utf-8") + part_a.encode("utf-8"))

        r1 = run_indexer(base_payload)
        assert r1.returncode == 0, f"partial line run 1 failed: {r1.stderr}"

        conn = sqlite3.connect(str(db))
        try:
            rows1 = [r[0] for r in conn.execute("SELECT text FROM events WHERE session_id = 'sess_edge' ORDER BY id")]
            assert rows1 == ["COMPLETE_LINE_ONE"], f"unexpected rows after partial line: {rows1}"
            off1 = conn.execute("SELECT byte_offset FROM cursors WHERE session_id = 'sess_edge'").fetchone()[0]
            assert off1 == len(line1.encode("utf-8")), f"cursor should stay before partial line: {off1}"
        finally:
            conn.close()

        with open(jpath, "ab") as jf:
            jf.write(part_b.encode("utf-8"))
        r2 = run_indexer(base_payload)
        assert r2.returncode == 0, f"partial line run 2 failed: {r2.stderr}"

        conn = sqlite3.connect(str(db))
        try:
            rows2 = [r[0] for r in conn.execute("SELECT text FROM events WHERE session_id = 'sess_edge' ORDER BY id")]
            assert rows2 == ["COMPLETE_LINE_ONE", "SPLIT_LINE_TWO"], (
                f"expected exact 2 rows without skipping or duplicating: {rows2}"
            )
            off2 = conn.execute("SELECT byte_offset FROM cursors WHERE session_id = 'sess_edge'").fetchone()[0]
            assert off2 == jpath.stat().st_size
        finally:
            conn.close()

        # 2. Journal truncation/rewrite (`current_size < offset`) resets cursor cleanly
        rewritten = json.dumps({"turn": 1, "ts": 1700000010.0, "kind": "user", "text": "REWRITTEN_SHORT"}) + "\n"
        assert len(rewritten.encode("utf-8")) < off2
        jpath.write_bytes(rewritten.encode("utf-8"))
        r3 = run_indexer(base_payload)
        assert r3.returncode == 0, f"truncation reset run failed: {r3.stderr}"

        conn = sqlite3.connect(str(db))
        try:
            rows3 = [r[0] for r in conn.execute("SELECT text FROM events WHERE session_id = 'sess_edge' ORDER BY id")]
            assert rows3 == ["REWRITTEN_SHORT"], f"stale rows not cleared on journal truncation: {rows3}"
            off3 = conn.execute("SELECT byte_offset FROM cursors WHERE session_id = 'sess_edge'").fetchone()[0]
            assert off3 == len(rewritten.encode("utf-8"))
        finally:
            conn.close()

        # 3. `>512 KiB` output file truncation cap
        huge_payload = ("Z" * (520 * 1024)) + "\nTAIL_BEYOND_512K_MARKER\n"
        (out_dir / "huge.txt").write_text(huge_payload, encoding="utf-8")
        tool_line = json.dumps({
            "turn": 2,
            "ts": 1700000011.0,
            "kind": "tool_result",
            "tool": "bash",
            "output": "huge.txt",
            "exit_code": 0,
        }) + "\n"
        with open(jpath, "ab") as jf:
            jf.write(tool_line.encode("utf-8"))
        r4 = run_indexer(base_payload)
        assert r4.returncode == 0, f">512 KiB run failed: {r4.stderr}"

        conn = sqlite3.connect(str(db))
        try:
            huge_row = conn.execute(
                "SELECT text FROM events WHERE session_id = 'sess_edge' AND kind = 'tool_result'"
            ).fetchone()
            assert huge_row is not None
            huge_txt = huge_row[0]
            assert "…[truncated at 512 KiB]" in huge_txt
            assert "TAIL_BEYOND_512K_MARKER" not in huge_txt
            assert len(huge_txt.encode("utf-8")) <= (512 * 1024) + 128
            total_rows_before_eph = conn.execute("SELECT count(*) FROM events").fetchone()[0]
        finally:
            conn.close()

        # 4. Invalid FTS5 query returns non-zero exit code cleanly
        r_bad = subprocess.run(
            [sys.executable, str(INDEX_MEMORY), "--db", str(db), "--query", "(((unclosed"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert r_bad.returncode != 0, "expected non-zero exit code for invalid FTS5 query"
        assert "fts5" in r_bad.stderr.lower(), f"expected FTS5 error message on stderr: {r_bad.stderr!r}"

        # 5. Ephemeral `post_turn` (`journal_path: null`) exits 0 as clean no-op
        r_eph = run_indexer({
            "event": "post_turn",
            "session": "ephemeral-noop",
            "session_dir": None,
            "journal_path": None,
            "outputs_dir": None,
            "cwd": str(root),
        })
        assert r_eph.returncode == 0, f"ephemeral post_turn should exit 0: {r_eph.stderr}"
        conn = sqlite3.connect(str(db))
        try:
            total_rows_after_eph = conn.execute("SELECT count(*) FROM events").fetchone()[0]
            assert total_rows_after_eph == total_rows_before_eph
        finally:
            conn.close()


def test_unix_socket_model_endpoint_and_keep_alive() -> None:
    print("  [16/20] `AF_UNIX` model endpoint (`unix://<sock>`) + `SessionTransport` keep-alive connection reuse ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-unix-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        sock_path = f"/tmp/hz-wire-ka-{os.getpid()}.sock"
        if os.path.exists(sock_path):
            os.unlink(sock_path)

        accept_count = 0
        requests_seen: list[dict] = []
        paths_seen: list[str] = []
        headers_seen: list[dict[str, str]] = []
        srv_errors: list[str] = []
        lock = threading.Lock()
        stop_ev = threading.Event()

        def _chat_sse_bytes(chunks: list[dict]) -> bytes:
            parts = [f"data: {json.dumps(c)}\n\n" for c in chunks]
            parts.append("data: [DONE]\n\n")
            return "".join(parts).encode("utf-8")

        def _build_turn_body(req_idx: int, model: str) -> bytes:
            if req_idx == 0:
                cmd_args = json.dumps({"command": "echo unix-ka-ok > unix_ka.txt && echo unix-ka-ok"})
                chunks = [
                    {
                        "choices": [{
                            "index": 0,
                            "delta": {
                                "role": "assistant",
                                "tool_calls": [{
                                    "index": 0,
                                    "id": "call_unix_1",
                                    "type": "function",
                                    "function": {"name": "bash", "arguments": cmd_args},
                                }],
                            },
                        }],
                    },
                    {"choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                    {"choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": 20}, "model": model},
                ]
            else:
                chunks = [
                    {"choices": [{"index": 0, "delta": {"role": "assistant", "content": "Unix keep-alive done."}}]},
                    {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                    {"choices": [], "usage": {"prompt_tokens": 140, "completion_tokens": 12}, "model": model},
                ]
            return _chat_sse_bytes(chunks)

        def _handle_conn(conn: socket.socket) -> None:
            buf = bytearray()
            conn.settimeout(0.1)
            try:
                while not stop_ev.is_set():
                    while b"\r\n\r\n" not in buf:
                        try:
                            chunk = conn.recv(8192)
                        except socket.timeout:
                            if stop_ev.is_set():
                                return
                            continue
                        if not chunk:
                            return
                        buf.extend(chunk)

                    head_end = buf.index(b"\r\n\r\n")
                    head_bytes = bytes(buf[:head_end])
                    del buf[: head_end + 4]

                    lines = head_bytes.decode("iso-8859-1").split("\r\n")
                    req_parts = lines[0].split(" ")
                    req_path = req_parts[1] if len(req_parts) >= 2 else "/"
                    hdrs: dict[str, str] = {}
                    for ln in lines[1:]:
                        if ":" in ln:
                            k, v = ln.split(":", 1)
                            hdrs[k.strip().lower()] = v.strip()

                    content_len = int(hdrs.get("content-length", "0"))
                    while len(buf) < content_len:
                        try:
                            chunk = conn.recv(8192)
                        except socket.timeout:
                            if stop_ev.is_set():
                                return
                            continue
                        if not chunk:
                            return
                        buf.extend(chunk)

                    raw_body = bytes(buf[:content_len])
                    del buf[:content_len]
                    body_obj = json.loads(raw_body.decode("utf-8")) if raw_body else {}

                    with lock:
                        req_idx = len(requests_seen)
                        requests_seen.append(body_obj)
                        paths_seen.append(req_path)
                        headers_seen.append(hdrs)

                    sse_body = _build_turn_body(req_idx, body_obj.get("model", "qwen4-35b-a3b"))
                    resp = (
                        "HTTP/1.1 200 OK\r\n"
                        "Content-Type: text/event-stream\r\n"
                        f"Content-Length: {len(sse_body)}\r\n"
                        "Connection: keep-alive\r\n"
                        "\r\n"
                    ).encode("ascii") + sse_body
                    conn.sendall(resp)

                    if hdrs.get("connection", "").lower() == "close":
                        return
            except OSError as exc:
                if not stop_ev.is_set():
                    srv_errors.append(f"AF_UNIX conn error: {exc}")
            finally:
                conn.close()

        srv_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv_sock.bind(sock_path)
        srv_sock.listen(8)
        srv_sock.settimeout(0.05)
        conn_threads: list[threading.Thread] = []

        def _accept_loop() -> None:
            nonlocal accept_count
            while not stop_ev.is_set():
                try:
                    conn, _ = srv_sock.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                with lock:
                    accept_count += 1
                ct = threading.Thread(target=_handle_conn, args=(conn,), daemon=True)
                conn_threads.append(ct)
                ct.start()

        accept_thread = threading.Thread(target=_accept_loop, daemon=True)
        accept_thread.start()
        try:
            res = run_hz(
                [
                    "-p", "Create unix_ka.txt",
                    "--provider", "openai-chat",
                    "--model", "qwen4-35b-a3b",
                    "--api-base", f"unix://{sock_path}",
                    "--auth", "none",
                    "--shell-mode", "fast",
                ],
                env=base_env(home),
                cwd=work,
            )
            assert res.returncode == 0, f"hz AF_UNIX failed (rc={res.returncode}): {res.stderr}\nstdout: {res.stdout}"
        finally:
            stop_ev.set()
            srv_sock.close()
            accept_thread.join(timeout=3.0)
            for ct in conn_threads:
                ct.join(timeout=2.0)
            if os.path.exists(sock_path):
                os.unlink(sock_path)

        assert not srv_errors, f"AF_UNIX server errors: {srv_errors}"
        assert res.stdout.strip() == "Unix keep-alive done."
        assert (work / "unix_ka.txt").read_text(encoding="utf-8").strip() == "unix-ka-ok"
        assert len(requests_seen) == 2, f"expected 2 requests over AF_UNIX, got {len(requests_seen)}"
        assert accept_count == 1, f"expected SessionTransport AF_UNIX keep-alive reuse (accept_count == 1), got {accept_count}"
        assert paths_seen == ["/chat/completions", "/chat/completions"], f"unexpected AF_UNIX paths: {paths_seen}"
        assert requests_seen[0]["model"] == "qwen4-35b-a3b"
        assert headers_seen[0].get("connection", "").lower() == "keep-alive"
        assert "unix-ka-ok" in json.dumps(requests_seen[1]["messages"])


def test_cli_strict_flag_errors_and_subcommands() -> None:
    print("  [17/20] Strict CLI flag validation, corrupt session config, and `sessions`/`trace` subcommands ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-cli-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()
        env = base_env(home)

        # 0. `hz help` prints usage, exits 0, and creates no session
        r_help = run_hz(["help"], env=env, cwd=work)
        assert r_help.returncode == 0, f"expected rc=0 for `hz help`, got {r_help.returncode}: {r_help.stderr}"
        assert "Usage:" in r_help.stdout and "-p" in r_help.stdout, f"unexpected `hz help` stdout: {r_help.stdout!r}"
        assert not (home / "sessions").exists(), "`hz help` unexpectedly created a session directory"

        # 0b. Bare positional tasks and removed subcommands (`hz foo`, `hz "hi"`, `hz run`, `hz rpc`) fail closed with rc == 2
        for bare_args in (["foo"], ["hi"], ["run"], ["rpc"]):
            r_bare = run_hz(bare_args, env=env, cwd=work)
            assert r_bare.returncode == 2, (
                f"expected rc=2 for bare/removed {bare_args}, got {r_bare.returncode}: {r_bare.stderr}"
            )
            assert r_bare.stderr.strip(), f"expected error message on stderr for {bare_args}"
        assert not (home / "sessions").exists(), "rejected bare args unexpectedly created a session directory"

        # 0c. Removed flags (`--no-ws`, `--fork-session`, `--max-output-tokens`, `--steerable`, `--print`) fail closed with rc == 2
        for rem_args, flag_name in [
            (["--no-ws", "-p", "hi"], "--no-ws"),
            (["--fork-session", "-p", "hi"], "--fork-session"),
            (["--max-output-tokens", "1024", "-p", "hi"], "--max-output-tokens"),
            (["--steerable", "-p", "hi"], "--steerable"),
            (["--print", "hi"], "--print"),
        ]:
            r_rem = run_hz(rem_args, env=env, cwd=work)
            assert r_rem.returncode == 2, (
                f"expected rc=2 for removed flag {rem_args}, got {r_rem.returncode}: {r_rem.stderr}"
            )
            assert flag_name in r_rem.stderr, f"expected {flag_name} in stderr: {r_rem.stderr!r}"

        # 1. Unknown flag typo fails closed (NOT swallowed as task)
        r_typo = run_hz(["--modle", "gpt-6.2-sol", "-p", "fix bug"], env=env, cwd=work)
        assert r_typo.returncode == 2, f"expected rc=2 for --modle typo, got {r_typo.returncode}: {r_typo.stderr}"
        assert "--modle" in r_typo.stderr

        # 2. Missing value fails closed with rc == 2
        r_miss = run_hz(["--model"], env=env, cwd=work)
        assert r_miss.returncode == 2, f"expected rc=2 for missing --model value, got {r_miss.returncode}: {r_miss.stderr}"
        assert "--model" in r_miss.stderr

        # 3. Invalid numeric / enum / provider / removed auth values fail closed with rc == 2
        for bad_args, flag_name in [
            (["--max-turns", "abc", "-p", "hi"], "--max-turns"),
            (["--compaction", "bogus", "-p", "hi"], "--compaction"),
            (["--bash-timeout", "0", "-p", "hi"], "--bash-timeout"),
            (["--provider", "anthropci", "-p", "hi"], "--provider"),
            (["--provider", "claude-subscription", "-p", "hi"], "--provider"),
        ]:
            r_inv = run_hz(bad_args, env=env, cwd=work)
            assert r_inv.returncode == 2, (
                f"expected rc=2 for {bad_args}, got {r_inv.returncode}: {r_inv.stderr}"
            )
            assert flag_name in r_inv.stderr, f"expected {flag_name} in stderr: {r_inv.stderr!r}"

        # 3b. Empty HANDZ_SESSION env var must fail closed (not resolve to "")
        env_empty_sess = dict(env)
        env_empty_sess["HANDZ_SESSION"] = ""
        r_empty_sess = run_hz(["attach", "missing.png"], env=env_empty_sess, cwd=work)
        assert r_empty_sess.returncode == 2, (
            f"expected rc=2 for empty HANDZ_SESSION on `hz attach`, got {r_empty_sess.returncode}: {r_empty_sess.stderr}"
        )

        # 4. Corrupt config.json in --session <dir> exits cleanly with non-zero error status
        corrupt_dir = root / "corrupt_sess"
        corrupt_dir.mkdir()
        (corrupt_dir / "config.json").write_text("{corrupt json", encoding="utf-8")
        (corrupt_dir / "task.md").write_text("hi\n", encoding="utf-8")
        env_no_keys = _clean_auth_env(home)
        r_corrupt = run_hz(["--session", str(corrupt_dir), "-p", "hi"], env=env_no_keys, cwd=work)
        assert 0 < r_corrupt.returncode < 128, (
            f"expected clean non-zero exit for corrupt config.json, got {r_corrupt.returncode}: {r_corrupt.stderr}"
        )
        assert r_corrupt.stderr.strip(), "expected diagnostic error output on stderr for corrupt config.json"

        # 5. `hz --prompt`, `hz sessions list`, `hz --session DIR -p -`, `hz trace <id> --request 1`, `hz sessions --bogus`, `hz sessions rm <id>`
        srv = mp.FakeResponses([
            [mp.say("Subcommand check done.")],
            [mp.say("Stdin follow-up done.")],
        ])
        try:
            r_run = run_hz(
                ["--prompt", "subcommand probe", "--json", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", srv.url + "/v1", "--auth", "none"],
                env=env,
                cwd=work,
            )
            assert r_run.returncode == 0, f"setup session failed: {r_run.stderr}\n{r_run.stdout}"
            sid = json.loads(r_run.stdout.splitlines()[0])["id"]
            sess_dir = home / "sessions" / sid

            # Regression: `hz --session DIR -p -` must read the follow-up task from stdin (NOT literal "-")
            r_stdin = run_hz(
                ["--session", str(sess_dir), "-p", "-"],
                env=env,
                cwd=work,
                stdin_text="follow-up prompt from stdin\n",
            )
            assert r_stdin.returncode == 0, f"hz --session DIR -p - failed: {r_stdin.stderr}\n{r_stdin.stdout}"
            assert "Stdin follow-up done." in r_stdin.stdout
            assert len(srv.requests) == 2, f"expected 2 requests, got {len(srv.requests)}"
            req2_inputs = srv.requests[1].get("input", [])
            assert "follow-up prompt from stdin" in json.dumps(req2_inputs), (
                f"stdin prompt missing from request 2: {req2_inputs}"
            )
            assert not any(
                isinstance(it, dict)
                and it.get("role") == "user"
                and any(
                    isinstance(p, dict) and p.get("text") == "-"
                    for p in (it.get("content") if isinstance(it.get("content"), list) else [])
                )
                for it in req2_inputs
            ), f"literal '-' was sent instead of stdin text: {req2_inputs}"
        finally:
            srv.close()

        r_list = run_hz(["sessions", "list"], env=env, cwd=work)
        assert r_list.returncode == 0, f"hz sessions list failed: {r_list.stderr}"
        assert sid in r_list.stdout, f"session {sid} missing from `hz sessions list`: {r_list.stdout!r}"

        r_tr = run_hz(["trace", sid, "--request", "1"], env=env, cwd=work)
        assert r_tr.returncode == 0, f"hz trace --request 1 failed: {r_tr.stderr}"
        req1 = json.loads(r_tr.stdout)
        assert isinstance(req1, dict) and req1.get("model") == "gpt-6-astra"
        assert "subcommand probe" in json.dumps(req1)

        r_bad_sub = run_hz(["sessions", "--bogus"], env=env, cwd=work)
        assert r_bad_sub.returncode == 2, f"expected rc=2 for `hz sessions --bogus`, got {r_bad_sub.returncode}: {r_bad_sub.stderr}"
        assert "--bogus" in r_bad_sub.stderr

        r_rm = run_hz(["sessions", "rm", sid], env=env, cwd=work)
        assert r_rm.returncode == 0, f"hz sessions rm failed: {r_rm.stderr}"
        assert f"Removed {sid}" in r_rm.stdout
        assert not (home / "sessions" / sid).exists()

        r_list_after = run_hz(["sessions", "list"], env=env, cwd=work)
        assert r_list_after.returncode == 0
        assert sid not in r_list_after.stdout


def test_honest_cost_metering() -> None:
    print("  [18/20] Honest Cost Metering (unmetered local null, --max-cost fail-fast, explicit pricing, server cost_usd) ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-cost-") as td:
        root = Path(td)
        work = root / "work"
        work.mkdir()

        # 1. Local 127.0.0.1 mock without pricing: --json reports cost_usd=null, non-json TTY footer omits '$'.
        home_unm = root / "home_unmetered"
        home_unm.mkdir()
        srv_unm = mp.FakeResponses([
            [mp.say("Unmetered json ok.")],
            [mp.say("Unmetered human ok.")],
        ])
        try:
            r_json = run_hz(
                [
                    "-p", "check unmetered json", "--json", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "gpt-6-astra",
                    "--api-base", srv_unm.url + "/v1", "--auth", "none",
                ],
                env=base_env(home_unm),
                cwd=work,
            )
            assert r_json.returncode == 0, f"unmetered --json failed: {r_json.stderr}\n{r_json.stdout}"
            events = [json.loads(line) for line in r_json.stdout.splitlines() if line.strip()]
            res_ev = events[-1]
            assert res_ev["type"] == "result" and res_ev["status"] == "done"
            usage = res_ev.get("usage")
            assert isinstance(usage, dict) and "cost_usd" in usage and usage["cost_usd"] is None, (
                f"expected cost_usd=null for local unmetered endpoint, got: {res_ev}"
            )

            rc_h, out_h, err_h = run_hz_with_stderr_pty(
                [
                    "-p", "check unmetered human footer", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "gpt-6-astra",
                    "--api-base", srv_unm.url + "/v1", "--auth", "none",
                ],
                env=base_env(home_unm),
                cwd=work,
            )
            assert rc_h == 0, f"unmetered human run failed (rc={rc_h}): {err_h}\n{out_h}"
            assert "Unmetered human ok." in out_h
            assert "· done ·" in err_h, f"expected human footer on stderr PTY, got: {err_h!r}"
            assert "$" not in err_h, f"unmetered human footer must omit '$', got: {err_h!r}"
        finally:
            srv_unm.close()

        # 2. `--max-cost 1.00` against local 127.0.0.1 mock without pricing fails fast with 0 mock calls.
        srv_fail = mp.FakeResponses([[mp.say("should never be called")]])
        try:
            r_mc_fail = run_hz(
                [
                    "-p", "fail fast unmetered max-cost", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "gpt-6-astra",
                    "--api-base", srv_fail.url + "/v1", "--auth", "none",
                    "--max-cost", "1.00",
                ],
                env=base_env(home_unm),
                cwd=work,
            )
            assert r_mc_fail.returncode != 0, (
                f"expected non-zero exit for --max-cost on unmetered local endpoint, got 0\n"
                f"stdout={r_mc_fail.stdout}\nstderr={r_mc_fail.stderr}"
            )
            assert len(srv_fail.requests) == 0, (
                f"expected 0 HTTP calls on unmetered --max-cost fail-fast, got {len(srv_fail.requests)}"
            )
            assert "--max-cost" in (r_mc_fail.stderr + r_mc_fail.stdout), (
                f"expected '--max-cost' in error output, got stderr={r_mc_fail.stderr!r} stdout={r_mc_fail.stdout!r}"
            )
        finally:
            srv_fail.close()

        # 3. Explicit `"pricing"` in HANDZ_HOME/config.json: positive float matching rates, '$' footer, and stopped_max_cost.
        home_priced = root / "home_priced"
        home_priced.mkdir()
        (home_priced / "config.json").write_text(
            json.dumps({"pricing": {"input": 10.0, "cached_input": 1.0, "output": 50.0}}),
            encoding="utf-8",
        )
        # 900 plain * 10 + 300 cached * 1 + 80 out * 50 = 13,300 / 1e6 = $0.0133
        priced_usage = {
            "input_tokens": 1200,
            "input_tokens_details": {"cached_tokens": 300},
            "output_tokens": 80,
        }
        srv_priced = mp.FakeResponses([
            {"output": [mp.say("Priced json ok.")], "usage": priced_usage},
            {"output": [mp.say("Priced human ok.")], "usage": priced_usage},
            {"output": [mp.call("bash", 1, command="echo over-budget")], "usage": priced_usage},
            {"output": [mp.say("should never reach turn 2")], "usage": priced_usage},
        ])
        try:
            r_pjson = run_hz(
                [
                    "-p", "check priced json", "--json", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "gpt-6-astra",
                    "--api-base", srv_priced.url + "/v1", "--auth", "none",
                ],
                env=base_env(home_priced),
                cwd=work,
            )
            assert r_pjson.returncode == 0, f"priced --json failed: {r_pjson.stderr}\n{r_pjson.stdout}"
            pev = json.loads(r_pjson.stdout.strip().splitlines()[-1])
            assert pev["type"] == "result" and pev["status"] == "done"
            pcost = pev["usage"]["cost_usd"]
            assert isinstance(pcost, float) and pcost > 0.0 and abs(pcost - 0.0133) < 1e-6, (
                f"expected cost_usd ~= 0.0133 from explicit pricing, got: {pev}"
            )

            rc_ph, out_ph, err_ph = run_hz_with_stderr_pty(
                [
                    "-p", "check priced human footer", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "gpt-6-astra",
                    "--api-base", srv_priced.url + "/v1", "--auth", "none",
                ],
                env=base_env(home_priced),
                cwd=work,
            )
            assert rc_ph == 0, f"priced human run failed (rc={rc_ph}): {err_ph}\n{out_ph}"
            assert "Priced human ok." in out_ph
            assert "· done ·" in err_ph and "$" in err_ph, (
                f"expected '$' in metered human footer, got: {err_ph!r}"
            )

            calls_before_cap = len(srv_priced.requests)
            r_cap = run_hz(
                [
                    "-p", "check priced max-cost cap", "--json", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "gpt-6-astra",
                    "--api-base", srv_priced.url + "/v1", "--auth", "none",
                    "--max-cost", "0.0001",
                ],
                env=base_env(home_priced),
                cwd=work,
            )
            assert r_cap.returncode == 0, f"priced --max-cost failed: {r_cap.stderr}\n{r_cap.stdout}"
            cap_ev = json.loads(r_cap.stdout.strip().splitlines()[-1])
            assert cap_ev["type"] == "result" and cap_ev["status"] == "stopped_max_cost", (
                f"expected stopped_max_cost, got: {cap_ev}"
            )
            assert len(srv_priced.requests) == calls_before_cap + 1, (
                f"expected stop after 1 call once $0.0133 >= $0.0001, got {len(srv_priced.requests) - calls_before_cap} calls"
            )
        finally:
            srv_priced.close()

        # 4. Server-reported `usage.cost_usd: 0.042` is honored verbatim even on local 127.0.0.1 without pricing.
        home_srv_cost = root / "home_server_cost"
        home_srv_cost.mkdir()
        srv_exact = mp.FakeResponses([
            {
                "output": [mp.say("Server cost ok.")],
                "usage": {
                    "input_tokens": 500,
                    "output_tokens": 25,
                    "cost_usd": 0.042,
                },
            }
        ])
        try:
            r_exact = run_hz(
                [
                    "-p", "check server reported cost", "--json", "--persist", "ephemeral",
                    "--provider", "openai-responses", "--model", "custom-local-model",
                    "--api-base", srv_exact.url + "/v1", "--auth", "none",
                ],
                env=base_env(home_srv_cost),
                cwd=work,
            )
            assert r_exact.returncode == 0, f"server-reported cost run failed: {r_exact.stderr}\n{r_exact.stdout}"
            exact_ev = json.loads(r_exact.stdout.strip().splitlines()[-1])
            assert exact_ev["type"] == "result" and exact_ev["status"] == "done"
            assert exact_ev["usage"]["cost_usd"] == 0.042, (
                f"expected exact server-reported cost_usd=0.042, got: {exact_ev}"
            )
        finally:
            srv_exact.close()


def test_codex_oauth_and_1to1_lanes() -> None:
    print("  [19/20] Codex device-code OAuth + C1/C2 regressions + 1:1 lane separation + Claude 5.6 ...")
    uuid_re = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
    with tempfile.TemporaryDirectory(prefix="hz-wire-codex-lanes-") as td:
        root = Path(td)
        work = root / "work"
        work.mkdir()

        # ---- 1. Codex device-code login -> status -> proactive refresh + dialect/headers -> 401 -> logout ----
        home_codex = root / "home_codex"
        codex_auth = mp.FakeCodexAuth()
        codex_resp = mp.FakeResponses([
            [mp.say("codex authed")],
            ("error", 401, {"error": {"code": "invalid_api_key", "message": "codex token expired"}}),
            [mp.say("codex refreshed")],
        ])
        codex_env = _clean_auth_env(
            home_codex,
            {
                "HANDZ_CODEX_AUTH_BASE": codex_auth.url,
                "HANDZ_CODEX_POLL_MS": "20",
            },
        )
        try:
            r_login = run_hz(["login", "codex"], env=codex_env, cwd=work, timeout=20)
            assert r_login.returncode == 0, f"hz login codex failed: {r_login.stderr}\n{r_login.stdout}"
            shown = r_login.stdout + r_login.stderr
            assert "CODEX-4242" in shown, f"user_code not shown during hz login codex:\n{shown}"
            assert "https://auth.openai.com/codex/device" in shown, f"verification URL missing:\n{shown}"
            assert len(codex_auth.usercode_requests) == 1
            assert codex_auth.usercode_requests[0].get("client_id") == mp.FakeCodexAuth.CLIENT_ID
            assert codex_auth.polls >= 2, f"expected pending then approved polls, got {codex_auth.polls}"
            assert len(codex_auth.exchanges) == 1
            exch = codex_auth.exchanges[0]
            assert exch.get("grant_type") == "authorization_code"
            assert exch.get("code") == "codex-auth-1"
            assert exch.get("client_id") == mp.FakeCodexAuth.CLIENT_ID
            assert exch.get("code_verifier") == mp.FakeCodexAuth.VERIFIER
            expected_cc = base64.urlsafe_b64encode(
                hashlib.sha256(exch["code_verifier"].encode("ascii")).digest()
            ).rstrip(b"=").decode("ascii")
            assert expected_cc == codex_auth.challenge

            st = run_hz(["status"], env=codex_env, cwd=work)
            assert st.returncode == 0, f"hz status failed after Codex login:\n{st.stdout}\n{st.stderr}"
            assert any(
                "codex" in ln.lower() and "codex@example.com" in ln and "active" in ln.lower()
                for ln in st.stdout.splitlines()
            ), f"hz status missing active Codex login:\n{st.stdout}"
            assert any(
                ln.lstrip().lower().startswith("claude ") and "not signed in" in ln.lower()
                for ln in st.stdout.splitlines()
            ), f"hz status missing unsigned Claude OAuth line:\n{st.stdout}"

            auth_path = home_codex / "auth.json"
            auth_doc = json.loads(auth_path.read_text(encoding="utf-8"))
            assert "codex" in auth_doc and auth_doc["codex"]["account_id"] == mp.FakeCodexAuth.ACCOUNT_ID
            assert "accounts" not in auth_doc or not auth_doc.get("accounts")
            auth_doc["codex"]["access_token"] = "expired-codex"
            auth_doc["codex"]["expires_at"] = time.time() - 60.0
            auth_path.write_text(json.dumps(auth_doc), encoding="utf-8")

            r_run = run_hz(
                ["-p", "codex dialect check", "--provider", "codex",
                 "--api-base", codex_resp.url, "--max-tokens", "128"],
                env=codex_env,
                cwd=work,
            )
            assert r_run.returncode == 0, f"hz Codex run failed: {r_run.stderr}\n{r_run.stdout}"
            assert r_run.stdout.strip() == "codex authed"
            assert len(codex_auth.refreshes) == 1
            assert codex_auth.refreshes[0].get("grant_type") == "refresh_token"
            assert codex_auth.refreshes[0].get("client_id") == mp.FakeCodexAuth.CLIENT_ID
            req = codex_resp.requests[0]
            assert req.get("stream") is True
            assert "max_output_tokens" not in req
            assert isinstance(req.get("instructions"), str) and req["instructions"]
            hdrs = {k.lower(): v for k, v in codex_resp.headers[0].items()}
            assert hdrs.get("authorization") == "Bearer codex-access-2"
            assert hdrs.get("chatgpt-account-id") == mp.FakeCodexAuth.ACCOUNT_ID
            assert hdrs.get("originator") == "handz"
            assert uuid_re.match(hdrs.get("session_id", "")), (
                f"expected UUID session_id header, got: {hdrs}"
            )
            assert "session-id" not in hdrs, f"duplicate session-id header must not be sent: {hdrs}"

            r_401 = run_hz(
                ["-p", "codex 401 refresh", "--provider", "codex",
                 "--api-base", codex_resp.url],
                env=codex_env,
                cwd=work,
            )
            assert r_401.returncode == 0, f"hz Codex 401 refresh failed: {r_401.stderr}\n{r_401.stdout}"
            assert r_401.stdout.strip() == "codex refreshed"
            assert len(codex_auth.refreshes) == 2
            hdrs_401 = {k.lower(): v for k, v in codex_resp.headers[2].items()}
            assert hdrs_401.get("authorization") == "Bearer codex-access-3"
            assert hdrs_401.get("chatgpt-account-id") == mp.FakeCodexAuth.ACCOUNT_ID
            assert "session-id" not in hdrs_401

            r_out = run_hz(["logout", "codex"], env=codex_env, cwd=work)
            assert r_out.returncode == 0, f"hz logout codex failed: {r_out.stderr}"
            assert len(codex_auth.revoked) == 1
            assert codex_auth.revoked[0].get("token") == "codex-refresh-3"
            if auth_path.is_file():
                auth_after = json.loads(auth_path.read_text(encoding="utf-8"))
                assert "codex" not in auth_after, f"codex object remained after logout: {auth_after}"
            st_after = run_hz(["status"], env=codex_env, cwd=work)
            assert st_after.returncode == 1
        finally:
            codex_resp.close()
            codex_auth.close()

        # Codex device-code `access_denied` fails closed without storing credentials
        home_codex_denied = root / "home_codex_denied"
        denied_auth = mp.FakeCodexAuth(poll_responses=[(400, {"error": "access_denied"})])
        try:
            r_denied = run_hz(
                ["login", "codex"],
                env=_clean_auth_env(
                    home_codex_denied,
                    {"HANDZ_CODEX_AUTH_BASE": denied_auth.url, "HANDZ_CODEX_POLL_MS": "20"},
                ),
                cwd=work,
                timeout=15,
            )
            assert r_denied.returncode != 0, f"expected access_denied failure: {r_denied.stdout}"
            assert len(denied_auth.exchanges) == 0
            assert not (home_codex_denied / "auth.json").exists()
        finally:
            denied_auth.close()

        # ---- 2. C1 regression: ONLY Codex logged in + `--provider openai-responses --api-base <loopback> --auth auto` ----
        # MUST NOT send the Codex token to loopback (whether OPENAI_API_KEY is unset or set).
        home_c1 = root / "home_c1"
        home_c1.mkdir()
        (home_c1 / "auth.json").write_text(
            json.dumps({
                "codex": {
                    "access_token": "codex-secret-c1",
                    "refresh_token": "codex-rt-c1",
                    "expires_at": time.time() + 3600.0,
                    "account_id": mp.FakeCodexAuth.ACCOUNT_ID,
                }
            }),
            encoding="utf-8",
        )
        c1_unset_resp = mp.FakeResponses([[mp.say("local unauth ok")]])
        c1_key_resp = mp.FakeResponses([[mp.say("openai key used")]])
        try:
            r_c1_unset = run_hz(
                ["-p", "c1 loopback without key", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", c1_unset_resp.url + "/v1", "--auth", "auto"],
                env=_clean_auth_env(home_c1),
                cwd=work,
            )
            assert r_c1_unset.returncode == 0, (
                f"C1 loopback unauth server failed: stdout={r_c1_unset.stdout}\nstderr={r_c1_unset.stderr}"
            )
            assert len(c1_unset_resp.requests) == 1
            c1_unset_hdrs = {k.lower(): v for k, v in c1_unset_resp.headers[0].items()}
            assert "authorization" not in c1_unset_hdrs, (
                f"C1 regression: leaked Authorization header to loopback: {c1_unset_hdrs}"
            )
            assert "chatgpt-account-id" not in c1_unset_hdrs, (
                f"C1 regression: leaked chatgpt-account-id to loopback: {c1_unset_hdrs}"
            )
            assert "originator" not in c1_unset_hdrs, (
                f"C1 regression: leaked Codex originator header to loopback: {c1_unset_hdrs}"
            )
            assert "codex-secret-c1" not in json.dumps(c1_unset_hdrs), (
                f"C1 regression: Codex secret appeared in loopback headers: {c1_unset_hdrs}"
            )

            r_c1_key = run_hz(
                ["-p", "c1 loopback with key", "--provider", "openai-responses",
                 "--model", "gpt-6-astra", "--api-base", c1_key_resp.url + "/v1", "--auth", "auto"],
                env=_clean_auth_env(home_c1, {"OPENAI_API_KEY": "sk-openai-c1-key"}),
                cwd=work,
            )
            assert r_c1_key.returncode == 0, f"C1 loopback with OPENAI_API_KEY failed: {r_c1_key.stderr}\n{r_c1_key.stdout}"
            assert len(c1_key_resp.requests) == 1
            c1_hdrs = {k.lower(): v for k, v in c1_key_resp.headers[0].items()}
            assert c1_hdrs.get("authorization") == "Bearer sk-openai-c1-key", (
                f"C1 regression: expected OPENAI_API_KEY, got: {c1_hdrs}"
            )
            assert "chatgpt-account-id" not in c1_hdrs, f"C1 regression: leaked chatgpt-account-id: {c1_hdrs}"
        finally:
            c1_unset_resp.close()
            c1_key_resp.close()

        # ---- 3. C2 regression: `--provider codex` when NOT logged into Codex (with OPENAI_API_KEY set) ----
        # MUST fail with NeedLogin and MUST NOT send OPENAI_API_KEY.
        home_c2 = root / "home_c2"
        c2_resp = mp.FakeResponses([[mp.say("should never be called")]])
        try:
            r_c2 = run_hz(
                ["-p", "c2 must fail closed", "--provider", "codex", "--api-base", c2_resp.url],
                env=_clean_auth_env(home_c2, {"OPENAI_API_KEY": "sk-openai-must-not-use"}),
                cwd=work,
            )
            assert r_c2.returncode != 0, (
                f"C2 regression: --provider codex succeeded without Codex login:\n"
                f"stdout={r_c2.stdout}\nstderr={r_c2.stderr}"
            )
            assert len(c2_resp.requests) == 0, (
                f"C2 regression: --provider codex sent request with OPENAI_API_KEY: {c2_resp.headers}"
            )
            assert "login" in (r_c2.stderr + r_c2.stdout).lower(), (
                f"C2 regression: expected NeedLogin diagnostic, got stderr={r_c2.stderr!r} stdout={r_c2.stdout!r}"
            )
        finally:
            c2_resp.close()

        # ---- 4. 1:1 lane separation: OpenAI (API key) vs ChatGPT (OAuth) vs Codex (OAuth) ----
        home_both_gpt = root / "home_both_gpt"
        mp.signed_in_store(home_both_gpt, access="siwc-lane-access", expires_in=3600.0)
        both_doc = json.loads((home_both_gpt / "auth.json").read_text(encoding="utf-8"))
        both_doc["codex"] = {
            "access_token": "codex-lane-access",
            "refresh_token": "codex-lane-rt",
            "expires_at": time.time() + 3600.0,
            "account_id": mp.FakeCodexAuth.ACCOUNT_ID,
        }
        (home_both_gpt / "auth.json").write_text(json.dumps(both_doc), encoding="utf-8")
        gpt_lane_env = _clean_auth_env(home_both_gpt, {"OPENAI_API_KEY": "sk-openai-lane-key"})
        cgpt_lane_resp = mp.FakeResponses([[mp.say("chatgpt lane ok")]])
        codex_lane_resp = mp.FakeResponses([[mp.say("codex lane ok")]])
        openai_lane_resp = mp.FakeResponses([[mp.say("openai api lane ok")]])
        try:
            r_cgpt_lane = run_hz(
                ["-p", "chatgpt lane", "--provider", "chatgpt", "--api-base", cgpt_lane_resp.url + "/v1"],
                env=gpt_lane_env,
                cwd=work,
            )
            assert r_cgpt_lane.returncode == 0, f"--provider chatgpt failed: {r_cgpt_lane.stderr}\n{r_cgpt_lane.stdout}"
            cgpt_hdrs = {k.lower(): v for k, v in cgpt_lane_resp.headers[0].items()}
            assert cgpt_hdrs.get("authorization") == "Bearer siwc-lane-access", f"unexpected chatgpt headers: {cgpt_hdrs}"
            assert "chatgpt-account-id" not in cgpt_hdrs

            r_codex_lane = run_hz(
                ["-p", "codex lane", "--provider", "codex", "--api-base", codex_lane_resp.url, "--json"],
                env=gpt_lane_env,
                cwd=work,
            )
            assert r_codex_lane.returncode == 0, f"--provider codex failed: {r_codex_lane.stderr}\n{r_codex_lane.stdout}"
            cdx_events = [json.loads(ln) for ln in r_codex_lane.stdout.splitlines() if ln.strip()]
            cdx_res = next(e for e in cdx_events if e.get("type") == "result")
            assert "cost_usd" in cdx_res["usage"] and cdx_res["usage"]["cost_usd"] is None, (
                f"expected null cost_usd on Codex OAuth, got: {cdx_res}"
            )
            cdx_hdrs = {k.lower(): v for k, v in codex_lane_resp.headers[0].items()}
            assert cdx_hdrs.get("authorization") == "Bearer codex-lane-access", f"unexpected codex headers: {cdx_hdrs}"
            assert cdx_hdrs.get("chatgpt-account-id") == mp.FakeCodexAuth.ACCOUNT_ID
            assert cdx_hdrs.get("originator") == "handz"
            assert uuid_re.match(cdx_hdrs.get("session_id", ""))
            assert "session-id" not in cdx_hdrs

            r_codex_mc = run_hz(
                ["-p", "codex max cost fail-fast", "--provider", "codex", "--api-base", codex_lane_resp.url, "--max-cost", "0.50"],
                env=gpt_lane_env,
                cwd=work,
            )
            assert r_codex_mc.returncode != 0, f"expected --max-cost fail-fast on Codex OAuth: {r_codex_mc.stdout}\n{r_codex_mc.stderr}"
            assert len(codex_lane_resp.requests) == 1, "expected zero extra requests on Codex --max-cost fail-fast"

            r_oai_lane = run_hz(
                ["-p", "openai api lane", "--provider", "openai", "--api-base", openai_lane_resp.url + "/v1"],
                env=gpt_lane_env,
                cwd=work,
            )
            assert r_oai_lane.returncode == 0, f"--provider openai failed: {r_oai_lane.stderr}\n{r_oai_lane.stdout}"
            oai_hdrs = {k.lower(): v for k, v in openai_lane_resp.headers[0].items()}
            assert oai_hdrs.get("authorization") == "Bearer sk-openai-lane-key", f"unexpected openai headers: {oai_hdrs}"
            assert "chatgpt-account-id" not in oai_hdrs
        finally:
            cgpt_lane_resp.close()
            codex_lane_resp.close()
            openai_lane_resp.close()

        # Explicit --auth chatgpt must never send a Codex token.
        home_codex_pin = root / "home_codex_pin"
        home_codex_pin.mkdir()
        (home_codex_pin / "auth.json").write_text(
            json.dumps({
                "codex": {
                    "access_token": "codex-pin-access",
                    "refresh_token": "codex-pin-rt",
                    "expires_at": time.time() + 3600.0,
                    "account_id": mp.FakeCodexAuth.ACCOUNT_ID,
                }
            }),
            encoding="utf-8",
        )
        pin_resp = mp.FakeResponses([[mp.say("should not run")]])
        try:
            r_pin = run_hz(
                ["-p", "siwc must not use codex", "--provider", "openai-responses",
                 "--api-base", pin_resp.url + "/v1", "--auth", "chatgpt"],
                env=_clean_auth_env(home_codex_pin),
                cwd=work,
            )
            assert r_pin.returncode != 0, f"expected ChatGPT auth to fail without SIWC login:\n{r_pin.stdout}\n{r_pin.stderr}"
            assert len(pin_resp.requests) == 0
        finally:
            pin_resp.close()

        # ---- 5. 1:1 lane separation: xAI (API key) vs Grok (OAuth) ----
        home_xai_only = root / "home_xai_only"
        xai_only_env = _clean_auth_env(home_xai_only, {"XAI_API_KEY": "xai-lane-key"})
        xai_lane_resp = mp.FakeResponses([[mp.say("xai api lane ok")]])
        grok_need_login_resp = mp.FakeResponses([[mp.say("grok must not use xai key")]])
        try:
            r_xai_lane = run_hz(
                ["-p", "xai api lane", "--provider", "xai", "--api-base", xai_lane_resp.url + "/v1"],
                env=xai_only_env,
                cwd=work,
            )
            assert r_xai_lane.returncode == 0, f"--provider xai failed: {r_xai_lane.stderr}\n{r_xai_lane.stdout}"
            assert xai_lane_resp.requests[0]["model"] == "grok-4.7-build-fast"
            xai_hdrs = {k.lower(): v for k, v in xai_lane_resp.headers[0].items()}
            assert xai_hdrs.get("authorization") == "Bearer xai-lane-key"
            assert "x-xai-token-auth" not in xai_hdrs

            r_grok_missing = run_hz(
                ["-p", "grok requires oauth", "--provider", "grok", "--api-base", grok_need_login_resp.url + "/v1"],
                env=xai_only_env,
                cwd=work,
            )
            assert r_grok_missing.returncode != 0, (
                f"--provider grok silently used XAI_API_KEY without Grok OAuth:\n"
                f"stdout={r_grok_missing.stdout}\nstderr={r_grok_missing.stderr}"
            )
            assert len(grok_need_login_resp.requests) == 0
        finally:
            xai_lane_resp.close()
            grok_need_login_resp.close()

        home_xai_grok = root / "home_xai_grok"
        home_xai_grok.mkdir()
        (home_xai_grok / "auth.json").write_text(
            json.dumps({
                "grok": {
                    "access_token": "grok-lane-access",
                    "refresh_token": "grok-lane-rt",
                    "expires_at": int(time.time()) + 3600,
                    "email": "grok@example.com",
                    "issuer": "https://auth.x.ai",
                    "client_id": "b1a00492-073a-47ea-816f-4c329264a828",
                }
            }),
            encoding="utf-8",
        )
        xai_grok_env = _clean_auth_env(home_xai_grok, {"XAI_API_KEY": "xai-lane-key"})
        both_xai_resp = mp.FakeResponses([[mp.say("xai key wins on xai lane")]])
        both_grok_resp = mp.FakeResponses([[mp.say("grok oauth wins on grok lane")]])
        try:
            r_bx = run_hz(
                ["-p", "xai with both", "--provider", "xai", "--api-base", both_xai_resp.url + "/v1"],
                env=xai_grok_env,
                cwd=work,
            )
            assert r_bx.returncode == 0, f"--provider xai with both creds failed: {r_bx.stderr}\n{r_bx.stdout}"
            bxh = {k.lower(): v for k, v in both_xai_resp.headers[0].items()}
            assert bxh.get("authorization") == "Bearer xai-lane-key"
            assert "x-xai-token-auth" not in bxh

            r_bg = run_hz(
                ["-p", "grok with both", "--provider", "grok", "--api-base", both_grok_resp.url + "/v1"],
                env=xai_grok_env,
                cwd=work,
            )
            assert r_bg.returncode == 0, f"--provider grok with both creds failed: {r_bg.stderr}\n{r_bg.stdout}"
            bgh = {k.lower(): v for k, v in both_grok_resp.headers[0].items()}
            assert bgh.get("authorization") == "Bearer grok-lane-access"
            assert bgh.get("x-xai-token-auth") == "xai-grok-cli"
        finally:
            both_xai_resp.close()
            both_grok_resp.close()

        # ---- 6. Claude Opus 5.6 & Sonnet 5.6 (dashed + dotted slugs) on Anthropic API-key path ----
        for slug, tag in (("claude-opus-5-6", "opus56"), ("claude-sonnet-5.6", "sonnet56_dot")):
            home_ant56 = root / f"home_{tag}"
            ant56_srv = mp.FakeAnthropic([
                [mp.tool_use("bash", 1, command=f"echo {tag}-ok")],
                [mp.text(f"{tag} done.")],
            ])
            try:
                r_56 = run_hz(
                    ["-p", f"Check {slug}", "--provider", "anthropic", "--model", slug,
                     "--api-base", ant56_srv.url],
                    env=_clean_auth_env(home_ant56, {"ANTHROPIC_API_KEY": "sk-ant-56-key"}),
                    cwd=work,
                )
                assert r_56.returncode == 0, f"{slug} run failed: {r_56.stderr}\n{r_56.stdout}"
            finally:
                ant56_srv.close()

            assert r_56.stdout.strip() == f"{tag} done."
            assert ant56_srv.paths == ["/v1/messages", "/v1/messages"]
            h56 = ant56_srv.headers[0]
            assert h56.get("x-api-key") == "sk-ant-56-key"
            assert "authorization" not in h56
            b0 = ant56_srv.requests[0]
            assert b0["model"] == slug.replace(".", "-")
            assert b0["max_tokens"] == 128000
            assert b0["thinking"] == {"type": "adaptive"}
            assert b0["output_config"] == {"effort": "medium"}
            assert isinstance(b0.get("system"), str)
            msgs1 = ant56_srv.requests[1]["messages"]
            assert msgs1[3]["role"] == "system" and "/ 1,000,000" in msgs1[3]["content"], (
                f"expected mid-conv system status with 1M window for {slug}, got: {msgs1}"
            )


def _assert_claude_dialect(srv: Any, *, token: str, model: str, account: str, device: str) -> None:
    assert srv.paths[0] == "/v1/messages?beta=true", f"expected Claude beta path, got {srv.paths[0]!r}"
    hdrs = srv.headers[0]
    assert hdrs.get("authorization") == f"Bearer {token}"
    assert "x-api-key" not in hdrs
    assert hdrs.get("user-agent") == "claude-cli/2.1.354 (external, cli)"
    assert "oauth-2025-04-20" in hdrs.get("anthropic-beta", "")
    assert "per-turn-control-2026-07-01" in hdrs.get("anthropic-beta", "")
    body = srv.requests[0]
    assert body["model"] == model
    system = body.get("system")
    assert isinstance(system, list) and len(system) == 3, f"expected 3-block Claude system, got {system!r}"
    billing = system[0].get("text", "")
    assert billing.startswith("x-anthropic-billing-header:")
    assert "cch=00000" not in billing
    assert re.search(r"cch=[0-9a-f]{5}", billing), f"missing attested cch: {billing!r}"
    assert system[1].get("text") == "You are Claude Code, Anthropic's official CLI for Claude."
    assert isinstance(system[2].get("text"), str) and system[2]["text"].startswith("You are a coding agent.")
    user_id = json.loads(body["metadata"]["user_id"])
    assert user_id["account_uuid"] == account
    assert user_id["device_id"] == device
    assert user_id["session_id"]


def test_claude_oauth_and_1to1_lanes() -> None:
    print("  [20/20] Claude paste-PKCE OAuth + dialect + 1:1 lane separation + 5.6/fable models ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-claude-") as td:
        root = Path(td)
        work = root / "work"
        work.mkdir()

        home_claude = root / "home_claude"
        claude_auth = mp.FakeClaudeAuth()
        claude_srv = mp.FakeAnthropic([
            [mp.text("claude authed")],
            ("error", 401, {"type": "error", "error": {"type": "authentication_error", "message": "expired"}}),
            [mp.text("claude refreshed")],
        ])
        claude_env = _clean_auth_env(home_claude, {"HANDZ_CLAUDE_AUTH_BASE": claude_auth.url})
        login_proc: subprocess.Popen[str] | None = None
        try:
            login_proc = subprocess.Popen(
                [str(HZ), "login", "claude"],
                cwd=str(work),
                env=claude_env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
            )
            assert login_proc.stdin is not None and login_proc.stdout is not None
            seen_lines: list[str] = []
            auth_url: str | None = None
            while True:
                line = login_proc.stdout.readline()
                if not line:
                    break
                seen_lines.append(line)
                m = re.search(r"https?://\S+/cai/oauth/authorize\?\S+", line)
                if m:
                    auth_url = m.group(0)
                    break
            assert auth_url is not None, (
                f"hz login claude did not print authorize URL:\nstdout={''.join(seen_lines)!r}\n"
                f"stderr={login_proc.stderr.read() if login_proc.stderr else ''!r}"
            )
            qs = urllib.parse.parse_qs(urllib.parse.urlsplit(auth_url).query, keep_blank_values=True)
            assert qs.get("code") == ["true"]
            assert qs.get("client_id") == [mp.FakeClaudeAuth.CLIENT_ID]
            assert qs.get("redirect_uri") == [mp.FakeClaudeAuth.REDIRECT]
            assert qs.get("code_challenge_method") == ["S256"]
            state = qs["state"][0]
            code_challenge = qs["code_challenge"][0]
            rest_out, err_out = login_proc.communicate(input=f"claude-auth-code-16#{state}\n", timeout=15)
            full_out = "".join(seen_lines) + rest_out
            assert login_proc.returncode == 0, (
                f"hz login claude failed (rc={login_proc.returncode}):\nstdout={full_out}\nstderr={err_out}"
            )
            assert mp.FakeClaudeAuth.ACCOUNT_UUID in full_out
            assert len(claude_auth.exchanges) == 1
            exch = claude_auth.exchanges[0]
            assert exch.get("grant_type") == "authorization_code"
            assert exch.get("code") == "claude-auth-code-16"
            assert exch.get("client_id") == mp.FakeClaudeAuth.CLIENT_ID
            assert exch.get("redirect_uri") == mp.FakeClaudeAuth.REDIRECT
            assert exch.get("state") == state
            expected_cc = base64.urlsafe_b64encode(
                hashlib.sha256(exch["code_verifier"].encode("ascii")).digest()
            ).rstrip(b"=").decode("ascii")
            assert expected_cc == code_challenge, "Claude PKCE S256 verifier mismatch"

            st = run_hz(["status"], env=claude_env, cwd=work)
            assert st.returncode == 0, f"hz status failed after Claude login:\n{st.stdout}\n{st.stderr}"
            assert any(
                "claude" in ln.lower() and mp.FakeClaudeAuth.ACCOUNT_UUID in ln and "active" in ln.lower()
                for ln in st.stdout.splitlines()
            ), f"hz status missing active Claude login:\n{st.stdout}"

            auth_path = home_claude / "auth.json"
            auth_doc = json.loads(auth_path.read_text(encoding="utf-8"))
            assert "claude" in auth_doc
            device_id = auth_doc["claude"]["device_id"]
            assert re.fullmatch(r"[0-9a-f]{64}", device_id)
            assert auth_doc["claude"]["account_uuid"] == mp.FakeClaudeAuth.ACCOUNT_UUID
            assert "accounts" not in auth_doc or not auth_doc.get("accounts")
            auth_doc["claude"]["access_token"] = "expired-claude"
            auth_doc["claude"]["expires_at"] = time.time() - 60.0
            auth_path.write_text(json.dumps(auth_doc), encoding="utf-8")

            r_run = run_hz(
                ["-p", "claude dialect check", "--provider", "claude",
                 "--api-base", claude_srv.url, "--max-tokens", "128", "--json"],
                env=claude_env,
                cwd=work,
            )
            assert r_run.returncode == 0, f"hz Claude run failed: {r_run.stderr}\n{r_run.stdout}"
            cl_events = [json.loads(ln) for ln in r_run.stdout.splitlines() if ln.strip()]
            cl_res_ev = next(e for e in cl_events if e.get("type") == "result")
            assert cl_res_ev["summary"].strip() == "claude authed"
            assert "cost_usd" in cl_res_ev["usage"] and cl_res_ev["usage"]["cost_usd"] is None, (
                f"expected null cost_usd on Claude OAuth, got: {cl_res_ev}"
            )
            assert len(claude_auth.refreshes) == 1
            assert claude_auth.refreshes[0].get("grant_type") == "refresh_token"
            assert claude_auth.refreshes[0].get("client_id") == mp.FakeClaudeAuth.CLIENT_ID
            _assert_claude_dialect(
                claude_srv,
                token="claude-access-2",
                model="claude-opus-5-6",
                account=mp.FakeClaudeAuth.ACCOUNT_UUID,
                device=device_id,
            )
            assert claude_srv.requests[0]["output_config"] == {"effort": "medium"}

            cl_sid = Path(cl_res_ev["session"]).name
            r_verify = run_hz(["trace", cl_sid, "--verify"], env=claude_env, cwd=work)
            assert r_verify.returncode == 0, (
                f"hz trace --verify failed on Claude OAuth session:\nstdout={r_verify.stdout}\nstderr={r_verify.stderr}"
            )

            r_claude_mc = run_hz(
                ["-p", "claude max cost fail-fast", "--provider", "claude",
                 "--api-base", claude_srv.url, "--max-cost", "0.50"],
                env=claude_env,
                cwd=work,
            )
            assert r_claude_mc.returncode != 0, (
                f"expected --max-cost fail-fast on Claude OAuth:\n{r_claude_mc.stdout}\n{r_claude_mc.stderr}"
            )
            assert len(claude_srv.requests) == 1, "expected zero requests on Claude --max-cost fail-fast"

            r_401 = run_hz(
                ["-p", "claude 401 refresh", "--provider", "claude",
                 "--api-base", claude_srv.url, "--max-tokens", "128"],
                env=claude_env,
                cwd=work,
            )
            assert r_401.returncode == 0, f"hz Claude 401 refresh failed: {r_401.stderr}\n{r_401.stdout}"
            assert r_401.stdout.strip() == "claude refreshed"
            assert len(claude_auth.refreshes) == 2
            hdrs_401 = claude_srv.headers[2]
            assert hdrs_401.get("authorization") == "Bearer claude-access-3"

            r_out = run_hz(["logout", "claude"], env=claude_env, cwd=work)
            assert r_out.returncode == 0, f"hz logout claude failed: {r_out.stderr}"
            if auth_path.is_file():
                auth_after = json.loads(auth_path.read_text(encoding="utf-8"))
                assert "claude" not in auth_after, f"claude object remained after logout: {auth_after}"
            st_after = run_hz(["status"], env=claude_env, cwd=work)
            assert st_after.returncode == 1
        finally:
            if login_proc is not None and login_proc.poll() is None:
                login_proc.kill()
            claude_srv.close()
            claude_auth.close()

        # `--provider claude` never falls back to ANTHROPIC_API_KEY.
        home_need = root / "home_need"
        need_srv = mp.FakeAnthropic([[mp.text("should not run")]])
        try:
            r_need = run_hz(
                ["-p", "need login", "--provider", "claude", "--api-base", need_srv.url],
                env=_clean_auth_env(home_need, {"ANTHROPIC_API_KEY": "sk-ant-should-not-use"}),
                cwd=work,
            )
            assert r_need.returncode != 0
            shown = r_need.stdout + r_need.stderr
            assert "hz login claude" in shown, f"expected Claude NeedLogin, got:\n{shown}"
            assert need_srv.requests == []
        finally:
            need_srv.close()

        # Auto on loopback must not send a Claude OAuth token.
        home_pin = root / "home_pin"
        home_pin.mkdir()
        (home_pin / "auth.json").write_text(
            json.dumps({
                "claude": {
                    "access_token": "claude-secret-pin",
                    "refresh_token": "claude-rt-pin",
                    "expires_at": time.time() + 3600.0,
                    "account_uuid": "acct-pin",
                    "device_id": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                }
            }),
            encoding="utf-8",
        )
        pin_srv = mp.FakeAnthropic([[mp.text("loopback unauth ok")]])
        try:
            r_pin = run_hz(
                ["-p", "pin loopback", "--provider", "anthropic", "--api-base", pin_srv.url, "--auth", "auto"],
                env=_clean_auth_env(home_pin),
                cwd=work,
            )
            assert r_pin.returncode == 0, f"loopback auto run failed: {r_pin.stderr}\n{r_pin.stdout}"
            pin_h = pin_srv.headers[0]
            assert "authorization" not in pin_h
            assert "x-api-key" not in pin_h
        finally:
            pin_srv.close()

        # Both credentials: `--provider anthropic` uses the API key; `--provider claude` uses OAuth.
        home_both = root / "home_both"
        home_both.mkdir()
        (home_both / "auth.json").write_text(
            json.dumps({
                "claude": {
                    "access_token": "claude-lane-access",
                    "refresh_token": "claude-lane-rt",
                    "expires_at": time.time() + 3600.0,
                    "account_uuid": "acct-both",
                    "device_id": "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789",
                }
            }),
            encoding="utf-8",
        )
        both_env = _clean_auth_env(home_both, {"ANTHROPIC_API_KEY": "sk-ant-lane-key"})
        both_api = mp.FakeAnthropic([[mp.text("anthropic key wins")]])
        both_oauth = mp.FakeAnthropic([[mp.text("claude oauth wins")]])
        try:
            r_api = run_hz(
                ["-p", "anthropic with both", "--provider", "anthropic", "--api-base", both_api.url],
                env=both_env,
                cwd=work,
            )
            assert r_api.returncode == 0, f"--provider anthropic with both creds failed: {r_api.stderr}\n{r_api.stdout}"
            assert both_api.headers[0].get("x-api-key") == "sk-ant-lane-key"
            assert "authorization" not in both_api.headers[0]
            assert both_api.paths[0] == "/v1/messages"
            assert isinstance(both_api.requests[0].get("system"), str)

            r_oauth = run_hz(
                ["-p", "claude with both", "--provider", "claude", "--api-base", both_oauth.url],
                env=both_env,
                cwd=work,
            )
            assert r_oauth.returncode == 0, f"--provider claude with both creds failed: {r_oauth.stderr}\n{r_oauth.stdout}"
            _assert_claude_dialect(
                both_oauth,
                token="claude-lane-access",
                model="claude-opus-5-6",
                account="acct-both",
                device="abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789",
            )
            assert both_oauth.requests[0]["output_config"] == {"effort": "medium"}
        finally:
            both_api.close()
            both_oauth.close()

        # Final 401 failure on Claude OAuth reports Claude sign-in guidance (never $ANTHROPIC_API_KEY).
        home_401 = root / "home_401"
        home_401.mkdir()
        (home_401 / "auth.json").write_text(
            json.dumps({
                "claude": {
                    "access_token": "claude-401-access",
                    "refresh_token": "claude-401-rt",
                    "expires_at": time.time() + 3600.0,
                    "account_uuid": "acct-401",
                    "device_id": "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789",
                }
            }),
            encoding="utf-8",
        )
        err401_srv = mp.FakeAnthropic([
            ("error", 401, {"type": "error", "error": {"type": "authentication_error", "message": "revoked"}}),
            ("error", 401, {"type": "error", "error": {"type": "authentication_error", "message": "still revoked"}}),
        ])
        err401_auth = mp.FakeClaudeAuth()
        try:
            r_401_fail = run_hz(
                ["-p", "claude final 401", "--provider", "claude", "--api-base", err401_srv.url],
                env=_clean_auth_env(home_401, {"HANDZ_CLAUDE_AUTH_BASE": err401_auth.url}),
                cwd=work,
            )
            assert r_401_fail.returncode != 0
            shown_401 = r_401_fail.stdout + r_401_fail.stderr
            assert "Claude sign-in" in shown_401 and "hz login claude" in shown_401, (
                f"expected Claude 401 sign-in guidance, got:\n{shown_401}"
            )
            assert "ANTHROPIC_API_KEY" not in shown_401, f"unexpected API-key hint on Claude 401:\n{shown_401}"
        finally:
            err401_srv.close()
            err401_auth.close()

        # Bare stateless code paste without `#state` must fail closed on `hz login claude`.
        home_bare = root / "home_bare"
        bare_auth = mp.FakeClaudeAuth()
        try:
            r_bare = run_hz(
                ["login", "claude"],
                env=_clean_auth_env(home_bare, {"HANDZ_CLAUDE_AUTH_BASE": bare_auth.url}),
                cwd=work,
                stdin_text="bare-code-without-state-123456\n",
            )
            assert r_bare.returncode != 0, f"expected bare stateless code to fail closed: {r_bare.stdout}\n{r_bare.stderr}"
            assert bare_auth.exchanges == []
        finally:
            bare_auth.close()

        for slug in ("claude-opus-5-6", "claude-sonnet-5-6", "claude-fable-5-2", "claude-opus-5-5", "claude-opus-5.6"):
            model_srv = mp.FakeAnthropic([[mp.text(f"{slug} ok")]])
            try:
                r_model = run_hz(
                    ["-p", f"Check {slug}", "--provider", "claude", "--model", slug,
                     "--api-base", model_srv.url, "--max-tokens", "128"],
                    env=both_env,
                    cwd=work,
                )
                assert r_model.returncode == 0, f"{slug} Claude run failed: {r_model.stderr}\n{r_model.stdout}"
                assert r_model.stdout.strip() == f"{slug} ok"
                _assert_claude_dialect(
                    model_srv,
                    token="claude-lane-access",
                    model=slug.replace(".", "-"),
                    account="acct-both",
                    device="abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789",
                )
            finally:
                model_srv.close()


if __name__ == "__main__":
    assert HZ.is_file(), f"Build hz first: {HZ} not found"
    print(f"Running wire conformance suite against {HZ} ...")
    t0 = time.monotonic()
    test_openai_responses_sse_tools_edit_trace_and_agents_md()
    test_anthropic_raw_sse_cache_points_retry_cut_and_refusal()
    test_chat_completions_sse_vendor_fields_and_fast_shell_mode()
    test_responses_websocket_and_http_fallback()
    test_auth_login_keys_and_chatgpt_refresh()
    test_hooks_pre_bash_blocking()
    test_attach_immutable_blob_and_ephemeral_mode()
    test_virtual_memory_pager_sigint_depth_and_sqlite_hook()
    test_attach_anthropic_chat_and_resume_fork_confinement()
    test_virtual_memory_pager_anthropic_chat_resume_and_modes()
    test_provider_bound_resume_and_same_provider_model_switch()
    test_on_session_start_lifecycle_hook()
    test_cli_budget_hygiene_timeout_and_sigterm()
    test_ws_live_steer_and_reactive_401_oauth_refresh()
    test_sqlite_memory_hook_edge_cases()
    test_unix_socket_model_endpoint_and_keep_alive()
    test_cli_strict_flag_errors_and_subcommands()
    test_honest_cost_metering()
    test_codex_oauth_and_1to1_lanes()
    test_claude_oauth_and_1to1_lanes()
    print(f"ALL 20 WIRE CONFORMANCE SUITES PASSED in {time.monotonic() - t0:.2f}s!")
