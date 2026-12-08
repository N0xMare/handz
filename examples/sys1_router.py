#!/usr/bin/env python3
"""Minimal zero-dependency AF_UNIX System-1 decision sidecar for handz hooks.

Handles all four structured System-1 lifecycle hooks over HTTP/1.1 on an AF_UNIX
socket (zero fork overhead per hook):
  - POST /route   (`pre_turn`):  dynamic model/effort routing & context notes
  - POST /guard   (`pre_bash`):  command allow / block / rewrite policy gate
  - POST /triage  (`post_bash`): verbose tool output compression / summarization
  - POST /verify  (`post_turn`): completion gate or automatic continuation trigger

Run the sidecar:
  python3 examples/sys1_router.py /tmp/hz-sys1.sock

Wire it into `~/.handz/config.json`:
  {
    "hooks": {
      "pre_turn":  [{"url": "unix:///tmp/hz-sys1.sock:/route",  "timeout_ms": 1000}],
      "pre_bash":  [{"url": "unix:///tmp/hz-sys1.sock:/guard",  "timeout_ms": 1000, "on_error": "block"}],
      "post_bash": [{"url": "unix:///tmp/hz-sys1.sock:/triage", "timeout_ms": 1000}],
      "post_turn": [{"url": "unix:///tmp/hz-sys1.sock:/verify", "timeout_ms": 1000}]
    }
  }
"""
from __future__ import annotations

import argparse
import http.server
import json
import os
import re
import signal
import socketserver
import sys
from typing import Any

# Commands blocked unconditionally by the pre_bash safety guard.
BLOCKED_PATTERNS = (
    re.compile(r"\brm\s+-[a-zA-Z]*r[a-zA-Z]*f[a-zA-Z]*\s+/(?:\s|$)"),
    re.compile(r"\bgit\s+push\s+.*--force(?:-with-lease)?\b"),
    re.compile(r":\(\)\s*\{\s*:\|:\s*&\s*\}\s*;:"),
)


class ThreadedUnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True


def make_handler(fast_model: str, smart_model: str, verbose: bool) -> type[http.server.BaseHTTPRequestHandler]:
    class Sys1Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: Any) -> None:
            if verbose:
                sys.stderr.write(f"[sys1] {fmt % args}\n")

        def _send_json(self, status: int, body: dict[str, Any]) -> None:
            raw = json.dumps(body).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            if self.path == "/health":
                self._send_json(200, {"ok": True})
                return
            self._send_json(404, {"error": "not found"})

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            payload: dict[str, Any] = json.loads(raw.decode("utf-8"))

            if self.path == "/route":
                resp = handle_pre_turn(payload, fast_model=fast_model, smart_model=smart_model)
            elif self.path == "/guard":
                resp = handle_pre_bash(payload)
            elif self.path == "/triage":
                resp = handle_post_bash(payload)
            elif self.path == "/verify":
                resp = handle_post_turn(payload)
            else:
                self._send_json(404, {"error": f"unknown hook path: {self.path}"})
                return

            if verbose:
                sys.stderr.write(f"[sys1] {self.path} -> {json.dumps(resp)}\n")
            self._send_json(200, resp)

    return Sys1Handler


def handle_pre_turn(payload: dict[str, Any], *, fast_model: str, smart_model: str) -> dict[str, Any]:
    """Route turns dynamically based on context size and previous tool exit code."""
    turn = int(payload.get("turn") or 1)
    context_tokens = int(payload.get("context_tokens") or 0)
    last_exit = payload.get("last_tool_exit")

    # Escalate to a stronger model/effort when recovering from a failed command
    # or when context grows large; otherwise stay fast and cheap.
    if (last_exit is not None and last_exit != 0) or context_tokens > 80_000:
        return {
            "action": "proceed",
            "model": smart_model,
            "effort": "high",
            "note": f"[sys1] turn {turn}: escalated to {smart_model} (last_exit={last_exit}, ctx={context_tokens})",
        }
    return {
        "action": "proceed",
        "model": fast_model,
        "effort": "low",
    }


def handle_pre_bash(payload: dict[str, Any]) -> dict[str, Any]:
    """Inspect bash commands before execution: allow, block, or rewrite."""
    command = str(payload.get("command") or "")

    for pat in BLOCKED_PATTERNS:
        if pat.search(command):
            return {
                "decision": "block",
                "reason": f"blocked by sys1 policy ({pat.pattern})",
            }

    # Example rewrite: prevent interactive git pagers from hanging non-TTY runs.
    stripped = command.lstrip()
    if stripped.startswith("git ") and "--no-pager" not in stripped:
        return {
            "decision": "rewrite",
            "command": command.replace("git ", "git --no-pager ", 1),
        }

    return {"decision": "allow"}


def handle_post_bash(payload: dict[str, Any]) -> dict[str, Any]:
    """Compress excessively verbose successful command output before it enters context."""
    exit_code = int(payload.get("exit_code") or 0)
    output_chars = int(payload.get("output_chars") or 0)
    output_file = payload.get("output_file")

    if exit_code == 0 and output_chars > 12_000:
        head = str(payload.get("output_head") or "")[:400].strip()
        tail = str(payload.get("output_tail") or "")[-400:].strip()
        where = f" (full output: {output_file})" if output_file else ""
        summary = f"{head}\n...[sys1 compressed {output_chars} chars{where}]...\n{tail}"
        return {
            "action": "replace",
            "output": summary,
            "note": f"[sys1] compressed {output_chars}-char bash output",
        }

    return {"action": "keep"}


def handle_post_turn(payload: dict[str, Any]) -> dict[str, Any]:
    """Verify completion at turn end (return `continue` + `message` to request another pass)."""
    status = str(payload.get("status") or "")
    summary = str(payload.get("summary") or "").strip()

    # Example verification gate: if the model replied with an empty summary on
    # turn 1, ask it to confirm what was produced before finishing.
    if status == "done" and not summary and int(payload.get("turn") or 0) <= 1:
        return {
            "action": "continue",
            "message": "Please briefly state what changed and how you verified it.",
        }

    return {"action": "done"}


def main() -> None:
    parser = argparse.ArgumentParser(description="handz AF_UNIX System-1 decision sidecar")
    parser.add_argument("socket", nargs="?", default="/tmp/hz-sys1.sock", help="AF_UNIX socket path")
    parser.add_argument("--fast-model", default="gpt-6-astra", help="Model for routine turns")
    parser.add_argument("--smart-model", default="gpt-6-astra", help="Model for escalated turns")
    parser.add_argument("--quiet", action="store_true", help="Suppress request logs")
    args = parser.parse_args()

    sock_path = args.socket
    if os.path.exists(sock_path):
        os.unlink(sock_path)

    server = ThreadedUnixHTTPServer(sock_path, make_handler(args.fast_model, args.smart_model, not args.quiet))
    os.chmod(sock_path, 0o600)

    def _shutdown(_signum: int, _frame: Any) -> None:
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    if not args.quiet:
        sys.stderr.write(f"[sys1] listening on unix://{sock_path} (mode 0600)\n")
        sys.stderr.flush()

    try:
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        if os.path.exists(sock_path):
            os.unlink(sock_path)


if __name__ == "__main__":
    main()
