#!/usr/bin/env python3
"""Wire-level conformance integration test suite driving the compiled `hz` native binary
directly against the self-contained local mock provider servers (`tests/mock_providers.py`).
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

TESTS_DIR = Path(__file__).resolve().parent
if str(TESTS_DIR) not in sys.path:
    sys.path.insert(0, str(TESTS_DIR))

import mock_providers as mp  # noqa: E402

HZ = Path(__file__).resolve().parents[1] / "zig-out" / "bin" / "hz"
PROMPT_REF = mp.PROMPT_REF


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


def base_env(home: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if not k.startswith("FREEHAND")}
    env["HANDZ_HOME"] = str(home)
    if extra:
        env.update(extra)
    return env


def test_openai_responses_sse_tools_edit_trace_and_agents_md() -> None:
    print("  [1/6] OpenAI Responses SSE + bash + mid-turn transcript edit + trace verify + AGENTS.md-only ...")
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
            [mp.call("bash", 1, command=edit_cmd, description="Create hello.txt and compact transcript")],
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
        assert hdr0["user-agent"] == "handz/0.1.0"
        assert hdr0["x-custom"] == "ok"

        # Exact prompt parity & single bash tool
        req0 = srv.requests[0]
        assert [t["name"] for t in req0["tools"]] == ["bash"]
        assert "To view an image, add it as an input_image part to " in req0["instructions"]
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

        # Verify trace rebuilds bit-for-bit!
        tr = run_hz(["trace", "--verify"], env=base_env(home), cwd=work)
        assert tr.returncode == 0, tr.stderr
        assert "2 of 2 requests rebuild identically" in tr.stdout

        # Test `-c` continuation + `--fork`
        srv2 = mp.FakeResponses([[mp.say("Continued cleanly.")]])
        try:
            # Update session config api_base to srv2 (normally same server) via session dir
            sess_path = Path(events[0]["path"])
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
    print("  [2/6] Anthropic raw HTTP/SSE + thinking + rolling cache_control + 529/429/cut retry + refusal ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-ant-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        # Script: 529 overloaded -> 429 rate_limit -> cut stream -> thinking+bash -> text reply
        srv = mp.FakeAnthropic([
            ("error", 529, {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}),
            ("error", 429, {"type": "error", "error": {"type": "rate_limit_error", "message": "slow down"}}),
            ("cut", [mp.thinking("partial", "ignored")]),
            [mp.thinking("Plan first.", "sig-xyz"), mp.tool_use("bash", 1, command="echo ant-ok", description="Print ant-ok")],
            [mp.text("Anthropic done.")],
        ])
        try:
            sdir = root / "sess"
            sdir.mkdir()
            (sdir / "prompt.md").write_text(PROMPT_REF, encoding="utf-8")
            (sdir / "task.md").write_text("Run echo ant-ok\n", encoding="utf-8")
            (sdir / "config.json").write_text(json.dumps({
                "provider": "anthropic",
                "model": "claude-opus-5-5",
                "api_base": srv.url,
                "api_key_env": "HZ_TEST_ANT_KEY",
                "workdir": str(work),
                "retry_delay_base_ms": 5,
            }))
            res = run_hz(
                ["run", "--session", str(sdir)],
                env=base_env(home, {"HZ_TEST_ANT_KEY": "sk-ant-wire-test"}),
                cwd=work,
            )
            assert res.returncode == 0, f"hz anthropic failed: {res.stderr}\n{res.stdout}"
        finally:
            srv.close()

        assert res.stdout.strip() == "Anthropic done."
        assert len(srv.requests) == 5
        assert srv.paths[0] == "/v1/messages"
        hdr0 = srv.headers[0]
        assert hdr0["x-api-key"] == "sk-ant-wire-test"
        assert hdr0["anthropic-version"] == "2023-06-01"
        assert "anthropic-beta" not in hdr0

        body0 = srv.requests[0]
        assert body0["model"] == "claude-opus-5-5" and body0["max_tokens"] == 128000 and body0["stream"] is True
        assert body0["thinking"] == {"type": "adaptive"}
        assert body0["output_config"] == {"effort": "high"}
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
        srv_ref = mp.FakeAnthropic([
            ([mp.tool_use("bash", 1, command="touch should_not_exist")], "refusal", {"type": "refusal", "category": "cyber"}),
        ])
        try:
            sdir2 = root / "sess_ref"
            sdir2.mkdir()
            (sdir2 / "prompt.md").write_text(PROMPT_REF, encoding="utf-8")
            (sdir2 / "task.md").write_text("hi\n", encoding="utf-8")
            (sdir2 / "config.json").write_text(json.dumps({
                "provider": "anthropic",
                "model": "claude-opus-5-5",
                "api_base": srv_ref.url,
                "api_key_env": "HZ_TEST_ANT_KEY",
                "workdir": str(work),
            }))
            res2 = run_hz(["run", "--session", str(sdir2)], env=base_env(home, {"HZ_TEST_ANT_KEY": "sk-ant-wire-test"}), cwd=work)
            assert res2.returncode == 0
        finally:
            srv_ref.close()
        assert not (work / "should_not_exist").exists()
        m2 = json.loads((sdir2 / ".state" / "meta.json").read_text())
        assert m2["status"] == "stopped_refusal"


def test_chat_completions_sse_vendor_fields_and_fast_shell_mode() -> None:
    print("  [3/6] OpenAI Chat Completions SSE + Gemini thought_signature + OpenRouter reasoning_details + fast shell ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-chat-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        srv = mp.FakeChat([
            {
                "reasoning": "check fast shell",
                "reasoning_details": [{"index": 0, "type": "reasoning.text", "text": "detail-1"}],
                "tool_calls": [("bash", {"command": "echo fast-ok", "description": "Print fast-ok"}, {"extra_content": {"google": {"thought_signature": "gem-sig-1"}}})],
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
    print("  [4/6] OpenAI Responses WebSocket mode + HTTP fallback on 404 ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-ws-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()

        # 1. Live WebSocket call with tool execution
        ws_srv = mp.FakeResponsesWS([
            [mp.call("bash", 1, command="echo ws-ok", description="Echo ws-ok")],
            [mp.say("WS finished.")],
        ])
        try:
            sdir = root / "sess_ws"
            sdir.mkdir()
            (sdir / "prompt.md").write_text(PROMPT_REF, encoding="utf-8")
            (sdir / "task.md").write_text("Run ws echo\n", encoding="utf-8")
            (sdir / "config.json").write_text(json.dumps({
                "provider": "openai-responses",
                "model": "gpt-6-astra",
                "api_base": ws_srv.url + "/v1",
                "auth": "none",
                "mid_turn_steering": "on",
                "workdir": str(work),
            }))
            res = run_hz(["run", "--session", str(sdir), "--steerable"], env=base_env(home), cwd=work)
            assert res.returncode == 0, f"hz ws failed: {res.stderr}"
        finally:
            ws_srv.close()

        assert res.stdout.strip() == "WS finished."
        assert len(ws_srv.creates) == 2 and len(ws_srv.http) == 0

        # 2. WS handshake refused (404) -> automatic HTTP SSE fallback!
        ws_refuse = mp.FakeResponsesWS([[mp.say("HTTP fallback worked.")]], refuse=404)
        try:
            sdir2 = root / "sess_ws_fb"
            sdir2.mkdir()
            (sdir2 / "prompt.md").write_text(PROMPT_REF, encoding="utf-8")
            (sdir2 / "task.md").write_text("Fallback test\n", encoding="utf-8")
            (sdir2 / "config.json").write_text(json.dumps({
                "provider": "openai-responses",
                "model": "gpt-6-astra",
                "api_base": ws_refuse.url + "/v1",
                "auth": "none",
                "mid_turn_steering": "on",
                "workdir": str(work),
            }))
            res2 = run_hz(["run", "--session", str(sdir2), "--steerable"], env=base_env(home), cwd=work)
            assert res2.returncode == 0, f"hz ws fallback failed: {res2.stderr}"
        finally:
            ws_refuse.close()

        assert res2.stdout.strip() == "HTTP fallback worked."
        assert len(ws_refuse.http) == 1


def test_auth_login_keys_and_chatgpt_refresh() -> None:
    print("  [5/6] Saved API keys (login/status/logout) + ChatGPT OAuth refresh against FakeAuth ...")
    with tempfile.TemporaryDirectory(prefix="hz-wire-auth-") as td:
        root = Path(td)
        home = root / "home"
        work = root / "work"
        work.mkdir()
        env = base_env(home)

        # Save OpenRouter and Cerebras keys, verify status, remove keys
        r1 = run_hz(["login", "openrouter"], env=env, cwd=work, stdin_text="sk-or-test-123\n")
        assert r1.returncode == 0, r1.stderr
        r_cb = run_hz(["login", "cerebras"], env=env, cwd=work, stdin_text="csk-test-456\n")
        assert r_cb.returncode == 0, r_cb.stderr
        st = run_hz(["status"], env=env, cwd=work)
        assert st.returncode == 0 and "OPENROUTER_API_KEY: saved" in st.stdout
        assert "CEREBRAS_API_KEY: saved" in st.stdout
        r2 = run_hz(["logout", "openrouter"], env=env, cwd=work)
        assert r2.returncode == 0
        r_cb_out = run_hz(["logout", "cerebras"], env=env, cwd=work)
        assert r_cb_out.returncode == 0

        # Test ChatGPT token auto-refresh against local FakeAuth
        auth_srv = mp.FakeAuth(rotate_refresh_tokens=True)
        resp_srv = mp.FakeResponses([[mp.say("authed ok")]])
        try:
            mp.signed_in_store(home, access="expired-tok", expires_in=-60.0)
            sdir = root / "sess_auth"
            sdir.mkdir()
            (sdir / "prompt.md").write_text(PROMPT_REF, encoding="utf-8")
            (sdir / "task.md").write_text("auth check\n", encoding="utf-8")
            (sdir / "config.json").write_text(json.dumps({
                "provider": "openai-responses",
                "model": "gpt-6-astra",
                "api_base": resp_srv.url + "/v1",
                "auth": "chatgpt",
                "workdir": str(work),
            }))
            r3 = run_hz(["run", "--session", str(sdir)], env=base_env(home, {"HANDZ_AUTH_BASE": auth_srv.url}), cwd=work)
            assert r3.returncode == 0, f"hz chatgpt refresh failed: {r3.stderr}"
        finally:
            auth_srv.close()
            resp_srv.close()

        assert r3.stdout.strip() == "authed ok"
        assert len(auth_srv.forms) == 1 and auth_srv.forms[0]["grant_type"] == "refresh_token"
        hdrs = {k.lower(): v for k, v in resp_srv.headers[0].items()}
        assert hdrs["authorization"] == "Bearer access-1"
        saved_auth = json.loads((home / "auth.json").read_text())
        assert saved_auth["accounts"]["user-1"]["refresh_token"] == "refresh-1"


def test_hooks_pre_bash_blocking() -> None:
    print("  [6/6] Lifecycle hooks: pre_bash blocks forbidden command and returns reason to model ...")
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
            [mp.call("bash", 1, command="echo forbidden_cmd > nope.txt", description="Forbidden test")],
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
    print(f"ALL 6 WIRE CONFORMANCE SUITES PASSED in {time.monotonic() - t0:.2f}s!")
