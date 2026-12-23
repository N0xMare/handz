"""Self-contained zero-dependency Python stdlib mock servers for handz integration tests.

Provides scripted stand-ins for:
  - OpenAI Responses API over HTTP SSE/JSON (`FakeResponses`)
  - OpenAI Responses API over RFC 6455 WebSocket + HTTP SSE fallback (`FakeResponsesWS`)
  - Anthropic Messages API over HTTP SSE (`FakeAnthropic`)
  - OpenAI-compatible Chat Completions API over HTTP SSE/JSON (`FakeChat`)
  - OAuth 2.0 / OIDC token & refresh endpoint (`FakeAuth`)
  - Codex device-code OAuth + JSON refresh (`FakeCodexAuth`)
  - Claude paste-PKCE OAuth + JSON refresh (`FakeClaudeAuth`)
"""
from __future__ import annotations

import base64
import hashlib
import json
import queue
import struct
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

# Fast poll interval so idle fake servers shut down cleanly without stalling tests.
SERVER_POLL_INTERVAL = 0.02

# RFC 6455 WebSocket handshake GUID.
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

# Exact verbatim 7-line system prompt matching `src/core/prompt.zig` (`PROMPT_MD`).
PROMPT_REF = (
    "You are a coding agent. You run inside a minimal framework: one loop that sends this conversation to you, "
    "executes the tools you call, and appends their results. Nothing else is decided for you. How you approach the "
    "task, how you use your context, and so on are all yours to manage. We do not restrict how you complete the "
    "task; your goal is to complete it as efficiently and accurately as possible, giving it your best effort.\n"
    "\n"
    "Tool: bash.\n"
    "\n"
    "Your editable context is stored in {transcript_path}. The framework writes it after every turn. You can edit "
    "it to remove, shorten or reorganize anything; if the file changes, your version is what gets sent next. "
    "Unchanged prefixes are cached across turns; editing an earlier item invalidates the cache from that point "
    "forward. To view an image, run `hz attach <path>` via bash; you will see it on the next turn.\n"
    "\n"
    "After each turn the framework appends one line with the turn number, the current context size, tokens and cost "
    "so far, and elapsed time. When the task is done, reply without calling a tool: that reply ends the task, so say "
    "what was produced and where.\n"
)


class _QuietThreadingHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def send_json(
    handler: BaseHTTPRequestHandler,
    status: int,
    payload: Any,
    headers: dict[str, str] | None = None,
) -> None:
    data = json.dumps(payload).encode("utf-8")
    handler.send_response(status)
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(data)))
    for k, v in (headers or {}).items():
        handler.send_header(k, v)
    handler.end_headers()
    handler.wfile.write(data)


def stream_events(resp: dict[str, Any]):
    """Yield the Responses API SSE event sequence for *resp*.

    The terminal `response.completed` event carries usage with an empty `output`
    list so clients must assemble output items from `response.output_item.done`.
    """
    yield {
        "type": "response.created",
        "response": {"id": resp["id"], "status": "in_progress", "output": []},
    }
    for i, item in enumerate(resp["output"]):
        yield {
            "type": "response.output_item.added",
            "output_index": i,
            "item": {**item, "status": "in_progress"},
        }
        if item.get("type") == "message":
            for part in item.get("content", []):
                yield {
                    "type": "response.output_text.delta",
                    "output_index": i,
                    "delta": part.get("text", ""),
                }
        yield {
            "type": "response.output_item.done",
            "output_index": i,
            "item": item,
        }
    yield {"type": "response.completed", "response": {**resp, "output": []}}


def send_sse(
    handler: BaseHTTPRequestHandler,
    events: Any,
    content_type: str | None = "text/event-stream",
) -> None:
    handler.send_response(200)
    if content_type:
        handler.send_header("Content-Type", content_type)
    handler.end_headers()
    for ev in events:
        handler.wfile.write(f"event: {ev['type']}\ndata: {json.dumps(ev)}\n\n".encode("utf-8"))
    handler.wfile.flush()


def _send_named_sse(
    handler: BaseHTTPRequestHandler,
    events: Any,
    content_type: str = "text/event-stream",
) -> None:
    handler.send_response(200)
    handler.send_header("Content-Type", content_type)
    handler.end_headers()
    for name, payload in events:
        prefix = f"event: {name}\n" if name else ""
        body = payload if isinstance(payload, str) else json.dumps(payload)
        handler.wfile.write(f"{prefix}data: {body}\n\n".encode("utf-8"))
    handler.wfile.flush()


# ---------------------------------------------------------------------------
# Item constructors (OpenAI Responses & Anthropic Messages)
# ---------------------------------------------------------------------------


def call(name: str, k: int, **args: Any) -> dict[str, Any]:
    """Build an OpenAI Responses `function_call` output item."""
    return {
        "type": "function_call",
        "id": f"fc_{name}_{k}",
        "call_id": f"call_{name}_{k}",
        "name": name,
        "arguments": json.dumps(args),
    }


def bash(k: int, command: str, **extra: Any) -> dict[str, Any]:
    """Build an OpenAI Responses `bash` function_call output item."""
    args: dict[str, Any] = {"command": command}
    args.update(extra)
    return call("bash", k, **args)


def say(text_val: str) -> dict[str, Any]:
    """Build an OpenAI Responses assistant `message` output item."""
    return {
        "type": "message",
        "id": "msg1",
        "role": "assistant",
        "status": "completed",
        "content": [{"type": "output_text", "text": text_val, "annotations": []}],
    }


def thinking(text_val: str, signature: str) -> dict[str, Any]:
    """Build an Anthropic `thinking` content block."""
    return {"type": "thinking", "thinking": text_val, "signature": signature}


def text(text_val: str) -> dict[str, Any]:
    """Build an Anthropic `text` content block."""
    return {"type": "text", "text": text_val}


def tool_use(name: str, n: int, **inp: Any) -> dict[str, Any]:
    """Build an Anthropic `tool_use` content block."""
    return {"type": "tool_use", "id": f"toolu_{name}_{n}", "name": name, "input": inp}


# ---------------------------------------------------------------------------
# Wire-request image extraction helpers
# ---------------------------------------------------------------------------


def extract_responses_images(req: dict[str, Any]) -> list[str]:
    """Collect all `input_image` URLs sent in a Responses API request `input` list."""
    urls: list[str] = []
    for item in req.get("input", []):
        if not isinstance(item, dict):
            continue
        content = item.get("content")
        if isinstance(content, list):
            for part in content:
                if isinstance(part, dict) and part.get("type") == "input_image":
                    url = part.get("image_url")
                    if isinstance(url, str):
                        urls.append(url)
    return urls


def extract_anthropic_images(req: dict[str, Any]) -> list[dict[str, Any]]:
    """Collect all `image` content block `source` dicts sent in an Anthropic Messages request."""
    sources: list[dict[str, Any]] = []
    for msg in req.get("messages", []):
        if not isinstance(msg, dict):
            continue
        content = msg.get("content")
        if isinstance(content, list):
            for block in content:
                if isinstance(block, dict) and block.get("type") == "image":
                    src = block.get("source")
                    if isinstance(src, dict):
                        sources.append(src)
    return sources


def extract_chat_images(req: dict[str, Any]) -> list[str]:
    """Collect all `image_url` URLs sent in an OpenAI Chat Completions request `messages` list."""
    urls: list[str] = []
    for msg in req.get("messages", []):
        if not isinstance(msg, dict):
            continue
        content = msg.get("content")
        if isinstance(content, list):
            for part in content:
                if isinstance(part, dict) and part.get("type") == "image_url":
                    iu = part.get("image_url")
                    if isinstance(iu, dict) and isinstance(iu.get("url"), str):
                        urls.append(iu["url"])
                    elif isinstance(iu, str):
                        urls.append(iu)
    return urls


# ---------------------------------------------------------------------------
# OpenAI Responses HTTP SSE / JSON mock server
# ---------------------------------------------------------------------------


class FakeResponses:
    """Scripted OpenAI Responses API server.

    Each script entry is one of:
      - list of output items
      - dict `{"output": [...], "usage": {...}, "include_reasoning": bool}`
      - `("error", status, payload[, headers])`
      - `("sse_events", events)` (raw Responses SSE event dicts streamed directly)
      - callable `(body) -> entry`
    Streams SSE when `body.get("stream")` is truthy, otherwise returns JSON.
    """

    def __init__(self, script: list[Any], usage: dict[str, Any] | None = None) -> None:
        self.script = list(script)
        self.default_usage = usage
        self.requests: list[dict[str, Any]] = []
        self.paths: list[str] = []
        self.headers: list[dict[str, str]] = []
        self._lock = threading.Lock()
        srv = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a: Any) -> None:
                pass

            def do_POST(self) -> None:
                n = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(n))
                with srv._lock:
                    k = len(srv.requests)
                    srv.requests.append(body)
                    srv.paths.append(self.path)
                    srv.headers.append(dict(self.headers))
                if k >= len(srv.script):
                    entry: Any = [say("script exhausted")]
                else:
                    entry = srv.script[k]
                    if callable(entry):
                        entry = entry(body)
                try:
                    if isinstance(entry, tuple) and entry and entry[0] == "error":
                        hdrs = entry[3] if len(entry) > 3 else None
                        send_json(self, entry[1], entry[2], headers=hdrs)
                        return
                    if isinstance(entry, tuple) and entry and entry[0] == "sse_events":
                        send_sse(self, entry[1])
                        return
                    include_reasoning = True
                    usage_override: dict[str, Any] | None = None
                    if isinstance(entry, dict):
                        output = list(entry.get("output", []))
                        usage_override = entry.get("usage")
                        include_reasoning = bool(entry.get("include_reasoning", True))
                    else:
                        output = list(entry)
                    prefix = (
                        [
                            {
                                "type": "reasoning",
                                "id": f"rs{k}",
                                "summary": [],
                                "encrypted_content": f"enc{k}",
                            }
                        ]
                        if include_reasoning
                        else []
                    )
                    full_output = prefix + output
                    if usage_override is not None:
                        u = dict(usage_override)
                    elif srv.default_usage is not None:
                        u = dict(srv.default_usage)
                    else:
                        u = {
                            "input_tokens": 1000 + k,
                            "input_tokens_details": {"cached_tokens": 900},
                            "output_tokens": 50,
                            "output_tokens_details": {"reasoning_tokens": 20},
                        }
                    resp = {
                        "id": f"resp{k}",
                        "status": "completed",
                        "model": "fake",
                        "output": full_output,
                        "usage": u,
                    }
                    if body.get("stream"):
                        send_sse(self, stream_events(resp))
                    else:
                        send_json(self, 200, resp)
                except (BrokenPipeError, ConnectionResetError):
                    pass

        self.httpd = _QuietThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self._thread = threading.Thread(
            target=self.httpd.serve_forever,
            kwargs={"poll_interval": SERVER_POLL_INTERVAL},
            daemon=True,
        )
        self._thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


# ---------------------------------------------------------------------------
# Base HTTP POST mock server for Anthropic & Chat Completions
# ---------------------------------------------------------------------------


class _PostMockServer:
    def __init__(self, respond: Any) -> None:
        self.requests: list[dict[str, Any]] = []
        self.headers: list[dict[str, str]] = []
        self.paths: list[str] = []
        self._lock = threading.Lock()
        srv = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a: Any) -> None:
                pass

            def do_POST(self) -> None:
                n = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(n))
                with srv._lock:
                    k = len(srv.requests)
                    srv.requests.append(body)
                    srv.headers.append({hk.lower(): hv for hk, hv in self.headers.items()})
                    srv.paths.append(self.path)
                respond(self, k, body)

        self.httpd = _QuietThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self._thread = threading.Thread(
            target=self.httpd.serve_forever,
            kwargs={"poll_interval": SERVER_POLL_INTERVAL},
            daemon=True,
        )
        self._thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


# ---------------------------------------------------------------------------
# Anthropic Messages API mock server
# ---------------------------------------------------------------------------


class FakeAnthropic(_PostMockServer):
    """Scripted Anthropic Messages API server.

    Each script entry is one of:
      - list of content blocks
      - dict `{"blocks": [...], "stop_reason": ..., "stop_details": ..., "usage": {...}, "output_tokens": int}`
      - `(blocks, stop_reason[, stop_details])`
      - `("error", status, payload[, headers])`
      - `("cut", blocks)` (clean early stream cutoff with no signatures or message_stop)
      - callable `(body) -> entry`
    """

    def __init__(self, script: list[Any], usage: dict[str, int] | None = None) -> None:
        self.script = list(script)
        self.usage = usage or {
            "input_tokens": 100,
            "cache_creation_input_tokens": 50,
            "cache_read_input_tokens": 850,
        }

        def respond(handler: BaseHTTPRequestHandler, k: int, body: dict[str, Any]) -> None:
            entry = self.script[k] if k < len(self.script) else [text("script exhausted")]
            if callable(entry):
                entry = entry(body)
            if isinstance(entry, tuple) and entry and entry[0] == "error":
                hdrs = entry[3] if len(entry) > 3 else None
                send_json(handler, entry[1], entry[2], headers=hdrs)
                return
            if isinstance(entry, tuple) and entry and entry[0] == "cut":
                partial = [
                    ev
                    for ev in self.events(entry[1], "end_turn", body.get("model"))
                    if ev[0] not in ("message_delta", "message_stop")
                    and (ev[1].get("delta") or {}).get("type") != "signature_delta"
                ]
                _send_named_sse(handler, partial)
                return
            entry_usage: dict[str, int] | None = None
            output_tokens = 40
            if isinstance(entry, dict):
                blocks = list(entry.get("blocks", []))
                stop = entry.get("stop_reason")
                details = entry.get("stop_details")
                entry_usage = entry.get("usage")
                output_tokens = int(entry.get("output_tokens", 40))
            elif isinstance(entry, tuple):
                blocks, stop, details = (tuple(entry) + (None,))[:3]
            else:
                blocks, stop, details = entry, None, None
            stop = stop or ("tool_use" if any(b["type"] == "tool_use" for b in blocks) else "end_turn")
            _send_named_sse(
                handler,
                self.events(
                    blocks,
                    stop,
                    body.get("model"),
                    details,
                    usage_override=entry_usage,
                    output_tokens=output_tokens,
                ),
            )

        super().__init__(respond)

    def events(
        self,
        blocks: list[dict[str, Any]],
        stop: str,
        model: str | None,
        details: dict[str, Any] | None = None,
        usage_override: dict[str, int] | None = None,
        output_tokens: int = 40,
    ):
        u = dict(usage_override) if usage_override is not None else dict(self.usage)
        yield (
            "message_start",
            {
                "type": "message_start",
                "message": {
                    "id": "msg_1",
                    "type": "message",
                    "role": "assistant",
                    "model": model,
                    "content": [],
                    "stop_reason": None,
                    "stop_sequence": None,
                    "usage": {**u, "output_tokens": 1},
                },
            },
        )
        for i, b in enumerate(blocks):
            btype = b["type"]
            if btype == "text":
                yield (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": i,
                        "content_block": {"type": "text", "text": ""},
                    },
                )
                yield (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": i,
                        "delta": {"type": "text_delta", "text": b["text"]},
                    },
                )
            elif btype == "thinking":
                yield (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": i,
                        "content_block": {"type": "thinking", "thinking": "", "signature": ""},
                    },
                )
                yield (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": i,
                        "delta": {"type": "thinking_delta", "thinking": b["thinking"]},
                    },
                )
                yield (
                    "content_block_delta",
                    {
                        "type": "content_block_delta",
                        "index": i,
                        "delta": {"type": "signature_delta", "signature": b["signature"]},
                    },
                )
            elif btype == "tool_use":
                yield (
                    "content_block_start",
                    {
                        "type": "content_block_start",
                        "index": i,
                        "content_block": {
                            "type": "tool_use",
                            "id": b["id"],
                            "name": b["name"],
                            "input": {},
                        },
                    },
                )
                raw = json.dumps(b["input"])
                mid = len(raw) // 2
                for piece in (raw[:mid], raw[mid:]):
                    yield (
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": i,
                            "delta": {"type": "input_json_delta", "partial_json": piece},
                        },
                    )
            yield ("content_block_stop", {"type": "content_block_stop", "index": i})
        delta: dict[str, Any] = {"stop_reason": stop, "stop_sequence": None}
        if details:
            delta["stop_details"] = details
        yield (
            "message_delta",
            {"type": "message_delta", "delta": delta, "usage": {"output_tokens": output_tokens}},
        )
        yield ("message_stop", {"type": "message_stop"})


# ---------------------------------------------------------------------------
# OpenAI-compatible Chat Completions mock server
# ---------------------------------------------------------------------------


class FakeChat(_PostMockServer):
    """Scripted OpenAI-compatible Chat Completions server.

    Each script entry is one of:
      - dict with optional `content`, `tool_calls` (`[(name, args[, extra])]`),
        `reasoning`, `reasoning_details`
      - `("error", status, payload)`
      - `("json", entry)`
      - callable `(body) -> entry`
    """

    def __init__(self, script: list[Any], usage: dict[str, Any] | None = None) -> None:
        self.script = list(script)

        def respond(handler: BaseHTTPRequestHandler, k: int, body: dict[str, Any]) -> None:
            entry = self.script[k] if k < len(self.script) else {"content": "script exhausted"}
            if callable(entry):
                entry = entry(body)
            if isinstance(entry, tuple) and entry and entry[0] == "error":
                hdrs = entry[3] if len(entry) > 3 else None
                send_json(handler, entry[1], entry[2], headers=hdrs)
                return
            entry_dict = entry[1] if (isinstance(entry, tuple) and entry and entry[0] == "json") else entry
            entry_usage = entry_dict.get("usage") if isinstance(entry_dict, dict) else None
            u = (
                dict(entry_usage)
                if entry_usage is not None
                else (
                    dict(usage)
                    if usage is not None
                    else {
                        "prompt_tokens": 1000 + k,
                        "completion_tokens": 30,
                        "prompt_tokens_details": {"cached_tokens": 800},
                        "completion_tokens_details": {"reasoning_tokens": 5},
                    }
                )
            )
            if isinstance(entry, tuple) and entry[0] == "json":
                e = entry[1]
                msg: dict[str, Any] = {"role": "assistant", "content": e.get("content")}
                if e.get("tool_calls"):
                    msg["tool_calls"] = [
                        {
                            "id": f"call_{k}_{n}",
                            "type": "function",
                            "function": {"name": t[0], "arguments": json.dumps(t[1])},
                            **(t[2] if len(t) > 2 else {}),
                        }
                        for n, t in enumerate(e["tool_calls"])
                    ]
                send_json(
                    handler,
                    200,
                    {
                        "model": body["model"],
                        "usage": u,
                        "choices": [
                            {
                                "index": 0,
                                "message": msg,
                                "finish_reason": "tool_calls" if e.get("tool_calls") else "stop",
                            }
                        ],
                    },
                )
                return

            chunks: list[dict[str, Any]] = []
            if entry.get("reasoning"):
                chunks.append(
                    {"choices": [{"index": 0, "delta": {"reasoning_content": entry["reasoning"]}}]}
                )
            if entry.get("reasoning_details"):
                chunks.append(
                    {
                        "choices": [
                            {"index": 0, "delta": {"reasoning_details": entry["reasoning_details"]}}
                        ]
                    }
                )
            if entry.get("content"):
                chunks.append(
                    {
                        "choices": [
                            {
                                "index": 0,
                                "delta": {"role": "assistant", "content": entry["content"]},
                            }
                        ]
                    }
                )
            for n, t in enumerate(entry.get("tool_calls") or []):
                name, args = t[0], t[1]
                extra = t[2] if len(t) > 2 else {}
                raw = json.dumps(args)
                chunks.append(
                    {
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {
                                            "index": n,
                                            "id": f"call_{k}_{n}",
                                            "type": "function",
                                            "function": {"name": name, "arguments": raw[:5]},
                                            **extra,
                                        }
                                    ]
                                },
                            }
                        ]
                    }
                )
                chunks.append(
                    {
                        "choices": [
                            {
                                "index": 0,
                                "delta": {
                                    "tool_calls": [
                                        {"index": n, "function": {"arguments": raw[5:]}}
                                    ]
                                },
                            }
                        ]
                    }
                )
            chunks.append(
                {
                    "choices": [
                        {
                            "index": 0,
                            "delta": {},
                            "finish_reason": "tool_calls" if entry.get("tool_calls") else "stop",
                        }
                    ]
                }
            )
            chunks.append({"choices": [], "usage": u, "model": body["model"]})
            _send_named_sse(handler, [(None, c) for c in chunks] + [(None, "[DONE]")])

        super().__init__(respond)


# ---------------------------------------------------------------------------
# Pure-stdlib RFC 6455 WebSocket Responses API mock server + HTTP fallback
# ---------------------------------------------------------------------------


def _read_exact(rfile: Any, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = rfile.read(n - len(buf))
        if not chunk:
            raise EOFError("unexpected EOF on WebSocket stream")
        buf.extend(chunk)
    return bytes(buf)


def _ws_encode_frame(payload: bytes, opcode: int = 0x1) -> bytes:
    n = len(payload)
    first = 0x80 | (opcode & 0x0F)
    if n < 126:
        header = struct.pack("!BB", first, n)
    elif n < 65536:
        header = struct.pack("!BBH", first, 126, n)
    else:
        header = struct.pack("!BBQ", first, 127, n)
    return header + payload


def _ws_encode_json(obj: Any) -> bytes:
    return _ws_encode_frame(json.dumps(obj).encode("utf-8"), opcode=0x1)


def _ws_read_frame(rfile: Any) -> tuple[int, bytes]:
    b1, b2 = _read_exact(rfile, 2)
    masked = (b2 & 0x80) != 0
    length = b2 & 0x7F
    if length == 126:
        length = struct.unpack("!H", _read_exact(rfile, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", _read_exact(rfile, 8))[0]
    mask = _read_exact(rfile, 4) if masked else None
    raw = _read_exact(rfile, length)
    if mask is not None:
        raw = bytes(b ^ mask[i % 4] for i, b in enumerate(raw))
    return b1 & 0x0F, raw


class FakeResponsesWS:
    """Scripted OpenAI Responses API server supporting RFC 6455 WebSocket mode and HTTP SSE fallback.

    Each script entry answers one `response.create` (or HTTP POST fallback):
      - a list of output items, or
      - `{"output": [...], "hold": True, "continue": [...] | None}` to wait for a
        mid-turn `response.steer`, emit `response.steer.accepted`, finish the active
        response, and optionally emit a continuation response.
    Set `refuse=404` (or any HTTP status code) to reject the WebSocket upgrade so
    the client exercises automatic HTTP SSE fallback.
    """

    def __init__(self, script: list[Any], refuse: int | None = None) -> None:
        self.script = list(script)
        self.creates: list[dict[str, Any]] = []
        self.steers: list[dict[str, Any]] = []
        self.http: list[dict[str, Any]] = []
        self.holding = threading.Event()
        self._lock = threading.Lock()
        srv = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a: Any) -> None:
                pass

            def _next_entry(self) -> Any:
                with srv._lock:
                    if srv.script:
                        return srv.script.pop(0)
                return [say("script exhausted")]

            def do_POST(self) -> None:
                n = int(self.headers.get("Content-Length") or 0)
                body = json.loads(self.rfile.read(n))
                with srv._lock:
                    srv.http.append(body)
                    req_num = len(srv.http)
                entry = self._next_entry()
                output = entry["output"] if isinstance(entry, dict) else entry
                resp = {
                    "id": f"http{req_num}",
                    "status": "completed",
                    "model": "fake",
                    "output": output,
                    "usage": {"input_tokens": 10, "output_tokens": 1},
                }
                data = "".join(f"data: {json.dumps(ev)}\n\n" for ev in stream_events(resp)).encode(
                    "utf-8"
                )
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                self.wfile.flush()

            def do_GET(self) -> None:
                if refuse is not None:
                    self.send_response(refuse)
                    self.send_header("Content-Length", "2")
                    self.end_headers()
                    self.wfile.write(b"no")
                    self.wfile.flush()
                    return

                ws_key = self.headers.get("Sec-WebSocket-Key", "")
                accept = base64.b64encode(
                    hashlib.sha1((ws_key + WS_GUID).encode("ascii")).digest()
                ).decode("ascii")
                self.send_response(101, "Switching Protocols")
                self.send_header("Upgrade", "websocket")
                self.send_header("Connection", "Upgrade")
                self.send_header("Sec-WebSocket-Accept", accept)
                self.end_headers()
                self.wfile.flush()

                inbox: queue.Queue[dict[str, Any] | None] = queue.Queue()
                write_lock = threading.Lock()

                def send_frame(frame: bytes) -> None:
                    with write_lock:
                        self.wfile.write(frame)
                        self.wfile.flush()

                def send_event(ev: dict[str, Any]) -> None:
                    send_frame(_ws_encode_json(ev))

                def reader() -> None:
                    try:
                        while True:
                            op, data = _ws_read_frame(self.rfile)
                            if op == 0x8:  # close
                                try:
                                    send_frame(_ws_encode_frame(b"", opcode=0x8))
                                except OSError:
                                    pass
                                inbox.put(None)
                                break
                            if op == 0x9:  # ping -> pong
                                send_frame(_ws_encode_frame(data, opcode=0xA))
                                continue
                            if op == 0x1:  # text
                                inbox.put(json.loads(data.decode("utf-8")))
                    except Exception:
                        inbox.put(None)

                threading.Thread(target=reader, daemon=True).start()

                k = 0
                try:
                    while True:
                        msg = inbox.get()
                        if msg is None or msg.get("type") != "response.create":
                            return
                        with srv._lock:
                            srv.creates.append(msg)
                        entry = self._next_entry()
                        spec = entry if isinstance(entry, dict) else {"output": entry}
                        k += 1
                        resp = {
                            "id": f"resp{k}",
                            "status": "completed",
                            "model": "fake",
                            "output": spec["output"],
                            "usage": {"input_tokens": 100, "output_tokens": 5},
                        }
                        events = list(stream_events(resp))
                        for ev in events[:-1]:
                            send_event(ev)
                        if not spec.get("hold"):
                            send_event(events[-1])
                            continue
                        srv.holding.set()
                        try:
                            steer = inbox.get(timeout=10)
                        except queue.Empty:
                            steer = None
                        finally:
                            srv.holding.clear()
                        if steer and steer.get("type") == "response.steer":
                            with srv._lock:
                                srv.steers.append(steer)
                            send_event(
                                {
                                    "type": "response.steer.accepted",
                                    "steer": {
                                        "id": "steer1",
                                        "previous_response_id": steer.get("previous_response_id"),
                                    },
                                }
                            )
                        send_event(events[-1])
                        if steer and spec.get("continue") is not None:
                            k += 1
                            nxt = {
                                "id": f"resp{k}",
                                "status": "completed",
                                "model": "fake",
                                "output": spec["continue"],
                                "usage": {"input_tokens": 120, "output_tokens": 3},
                            }
                            for ev in stream_events(nxt):
                                send_event(ev)
                except (OSError, EOFError):
                    pass

        self.httpd = _QuietThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self._thread = threading.Thread(
            target=self.httpd.serve_forever,
            kwargs={"poll_interval": SERVER_POLL_INTERVAL},
            daemon=True,
        )
        self._thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


# ---------------------------------------------------------------------------
# OAuth 2.0 / OIDC mock auth server + JWT & auth.json helpers
# ---------------------------------------------------------------------------


def fake_jwt(claims: dict[str, Any]) -> str:
    """Build an unsigned test JWT (`header.payload.sig`)."""
    def _b64url(obj: dict[str, Any]) -> str:
        raw = json.dumps(obj).encode("utf-8")
        return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")

    return f"{_b64url({'alg': 'none'})}.{_b64url(claims)}.sig"


class FakeAuth:
    """Mock OAuth/OIDC server supporting token exchange, refresh rotation, discovery, revocation, and models."""

    def __init__(
        self,
        scope: str = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
        rotate_refresh_tokens: bool = False,
        refresh_delay: float = 0.0,
    ) -> None:
        self.scope = scope
        self.forms: list[dict[str, str]] = []
        self.revoked: list[dict[str, str]] = []
        self.nonce: str | None = None
        self.client_id = "oaiapp_test"
        self.refresh_error: str | None = None
        self.issued = 0
        self.rotate_refresh_tokens = rotate_refresh_tokens
        self.refresh_delay = refresh_delay
        self.valid_refresh = "refresh-0"
        self._lock = threading.Lock()
        srv = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a: Any) -> None:
                pass

            def do_GET(self) -> None:
                if self.path == "/.well-known/openid-configuration":
                    send_json(self, 200, {"revocation_endpoint": srv.url + "/oauth/revoke"})
                elif self.path == "/v1/models":
                    send_json(
                        self,
                        200,
                        {
                            "models": [
                                {
                                    "slug": "gpt-6.1-sol",
                                    "display_name": "GPT-6.1 Sol",
                                    "visibility": "list",
                                },
                                {
                                    "slug": "internal-x",
                                    "display_name": "X",
                                    "visibility": "hide",
                                },
                            ]
                        },
                    )
                else:
                    send_json(self, 404, {"error": "not found"})

            def do_POST(self) -> None:
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n).decode("utf-8")
                form = {k: v[0] for k, v in urllib.parse.parse_qs(raw).items()}
                if self.path == "/oauth/revoke":
                    with srv._lock:
                        srv.revoked.append(form)
                    self.send_response(200)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return

                with srv._lock:
                    srv.forms.append(form)
                    if form.get("grant_type") == "refresh_token" and srv.refresh_error:
                        send_json(self, 400, {"error": srv.refresh_error})
                        return
                    if (
                        form.get("grant_type") == "refresh_token"
                        and srv.rotate_refresh_tokens
                        and form.get("refresh_token") != srv.valid_refresh
                    ):
                        send_json(self, 400, {"error": "refresh_token_reused"})
                        return
                    srv.issued += 1
                    issued = srv.issued
                    if srv.rotate_refresh_tokens:
                        srv.valid_refresh = f"refresh-{issued}"

                if form.get("grant_type") == "refresh_token" and srv.refresh_delay > 0:
                    time.sleep(srv.refresh_delay)

                send_json(
                    self,
                    200,
                    {
                        "access_token": f"access-{issued}",
                        "refresh_token": f"refresh-{issued}",
                        "id_token": fake_jwt(
                            {
                                "iss": srv.url,
                                "aud": srv.client_id,
                                "sub": "user-1",
                                "email": "dev@example.com",
                                "nonce": srv.nonce,
                                "exp": time.time() + 3600,
                            }
                        ),
                        "token_type": "Bearer",
                        "expires_in": 3600,
                        "scope": srv.scope,
                    },
                )

        self.httpd = _QuietThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self._thread = threading.Thread(
            target=self.httpd.serve_forever,
            kwargs={"poll_interval": SERVER_POLL_INTERVAL},
            daemon=True,
        )
        self._thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


def signed_in_store(
    home: Path,
    *,
    access: str = "access-0",
    expires_in: float = 3600.0,
    client_id: str = "oaiapp_test",
    plan: bool = True,
) -> Path:
    """Write a test `auth.json` representing an already signed-in account."""
    home.mkdir(parents=True, exist_ok=True)
    record = {
        "subject": "user-1",
        "email": "dev@example.com",
        "client_id": client_id,
        "access_token": access,
        "refresh_token": "refresh-0",
        "expires_at": time.time() + expires_in,
        "plan_usage": plan,
        "scopes": ["chatgpt.tokens.use.direct"] if plan else [],
    }
    auth_path = home / "auth.json"
    auth_path.write_text(
        json.dumps({"active": "user-1", "accounts": {"user-1": record}}),
        encoding="utf-8",
    )
    return auth_path


def _parse_oauth_body(raw: str) -> dict[str, Any]:
    s = raw.strip()
    if not s:
        return {}
    if s.startswith("{"):
        parsed = json.loads(s)
        return parsed if isinstance(parsed, dict) else {}
    return {k: v[0] for k, v in urllib.parse.parse_qs(s, keep_blank_values=True).items()}


class FakeCodexAuth:
    """Codex device-code login, JSON refresh, and revoke mock for `hz login codex`."""

    CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann"
    VERIFIER = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    ACCOUNT_ID = "acct-codex-1"

    def __init__(
        self,
        *,
        poll_responses: list[tuple[int, dict[str, Any]]] | None = None,
        revoke_status: int = 200,
        refresh_error: tuple[int, dict[str, Any]] | None = None,
    ) -> None:
        self.usercode_requests: list[dict[str, Any]] = []
        self.poll_requests: list[dict[str, Any]] = []
        self.poll_responses: list[tuple[int, dict[str, Any]]] = (
            list(poll_responses)
            if poll_responses is not None
            else [(403, {"error": "authorization_pending"})]
        )
        self.revoke_status = revoke_status
        self.refresh_error = refresh_error
        self.polls = 0
        self.exchanges: list[dict[str, Any]] = []
        self.refreshes: list[dict[str, Any]] = []
        self.revoked: list[dict[str, Any]] = []
        self.issued = 0
        self._lock = threading.Lock()
        digest = hashlib.sha256(self.VERIFIER.encode("ascii")).digest()
        self.challenge = base64.urlsafe_b64encode(digest).rstrip(b"=").decode("ascii")
        srv = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a: Any) -> None:
                pass

            def do_POST(self) -> None:
                path = urllib.parse.urlsplit(self.path).path
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n).decode("utf-8") if n > 0 else ""
                body = _parse_oauth_body(raw)

                if path == "/api/accounts/deviceauth/usercode":
                    with srv._lock:
                        srv.usercode_requests.append(body)
                    send_json(
                        self,
                        200,
                        {
                            "device_auth_id": "codex-device-1",
                            "user_code": "CODEX-4242",
                            "interval": "1",
                        },
                    )
                    return

                if path == "/api/accounts/deviceauth/token":
                    with srv._lock:
                        poll_idx = srv.polls
                        srv.polls += 1
                        srv.poll_requests.append(body)
                        err_reply = (
                            srv.poll_responses[poll_idx]
                            if poll_idx < len(srv.poll_responses)
                            else None
                        )
                    if err_reply is not None:
                        send_json(self, err_reply[0], err_reply[1])
                        return
                    send_json(
                        self,
                        200,
                        {
                            "authorization_code": "codex-auth-1",
                            "code_verifier": srv.VERIFIER,
                            "code_challenge": srv.challenge,
                        },
                    )
                    return

                if path == "/oauth/revoke":
                    with srv._lock:
                        srv.revoked.append(body)
                    if srv.revoke_status == 200:
                        self.send_response(200)
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                    else:
                        send_json(self, srv.revoke_status, {"error": "revoke_failed"})
                    return

                if path == "/oauth/token":
                    with srv._lock:
                        if body.get("grant_type") == "refresh_token":
                            srv.refreshes.append(body)
                            if srv.refresh_error is not None:
                                send_json(self, srv.refresh_error[0], srv.refresh_error[1])
                                return
                            srv.issued += 1
                            issued = srv.issued
                        else:
                            srv.exchanges.append(body)
                            srv.issued += 1
                            issued = srv.issued
                    send_json(
                        self,
                        200,
                        {
                            "access_token": f"codex-access-{issued}",
                            "refresh_token": f"codex-refresh-{issued}",
                            "id_token": fake_jwt(
                                {
                                    "sub": "codex-user-1",
                                    "email": "codex@example.com",
                                    "exp": int(time.time()) + 3600,
                                    "https://api.openai.com/auth": {
                                        "chatgpt_account_id": srv.ACCOUNT_ID,
                                    },
                                }
                            ),
                            "token_type": "Bearer",
                            "expires_in": 3600,
                        },
                    )
                    return

                send_json(self, 404, {"error": "not_found"})

        self.httpd = _QuietThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self._thread = threading.Thread(
            target=self.httpd.serve_forever,
            kwargs={"poll_interval": SERVER_POLL_INTERVAL},
            daemon=True,
        )
        self._thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


class FakeClaudeAuth:
    """Claude paste-PKCE login and JSON refresh mock for `hz login claude`."""

    CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    ACCOUNT_UUID = "acct-claude-1"
    REDIRECT = "https://platform.claude.com/oauth/code/callback"

    def __init__(self) -> None:
        self.exchanges: list[dict[str, Any]] = []
        self.refreshes: list[dict[str, Any]] = []
        self.issued = 0
        self._lock = threading.Lock()
        srv = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a: Any) -> None:
                pass

            def do_POST(self) -> None:
                path = urllib.parse.urlsplit(self.path).path
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n).decode("utf-8") if n > 0 else ""
                body = _parse_oauth_body(raw)
                if path != "/v1/oauth/token":
                    send_json(self, 404, {"error": "not_found"})
                    return
                with srv._lock:
                    if body.get("grant_type") == "refresh_token":
                        srv.refreshes.append(body)
                    else:
                        srv.exchanges.append(body)
                    srv.issued += 1
                    issued = srv.issued
                send_json(
                    self,
                    200,
                    {
                        "access_token": f"claude-access-{issued}",
                        "refresh_token": f"claude-refresh-{issued}",
                        "expires_in": 3600,
                        "token_type": "Bearer",
                        "account": {"uuid": srv.ACCOUNT_UUID},
                    },
                )

        self.httpd = _QuietThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}"
        self._thread = threading.Thread(
            target=self.httpd.serve_forever,
            kwargs={"poll_interval": SERVER_POLL_INTERVAL},
            daemon=True,
        )
        self._thread.start()

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
