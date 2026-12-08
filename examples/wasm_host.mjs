#!/usr/bin/env node
/**
 * Minimal Node.js host driving the freestanding `zig-out/wasm/handz.wasm` core.
 *
 * Zero host imports and zero npm dependencies — pure WebAssembly linear memory.
 *
 * Build & run (from the repository root):
 *   zig build wasm -Doptimize=ReleaseSmall
 *   node examples/wasm_host.mjs
 */

import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const encoder = new TextEncoder();
const decoder = new TextDecoder();

class HandzWasm {
  constructor(instance) {
    this.exports = instance.exports;
  }

  static async load(wasmPath) {
    const bytes = fs.readFileSync(wasmPath);
    const { instance } = await WebAssembly.instantiate(bytes, {});
    return new HandzWasm(instance);
  }

  memoryU8() {
    return new Uint8Array(this.exports.memory.buffer);
  }

  version() {
    const ptr = this.exports.hz_version_ptr();
    const len = this.exports.hz_version_len();
    return decoder.decode(this.memoryU8().subarray(ptr, ptr + len));
  }

  withUtf8(text, fn) {
    if (text == null) return fn(0, 0);
    const bytes = encoder.encode(text);
    const ptr = bytes.length > 0 ? this.exports.hz_alloc(bytes.length) : 0;
    if (bytes.length > 0 && ptr === 0) throw new Error("hz_alloc failed");
    try {
      if (bytes.length > 0) {
        this.memoryU8().set(bytes, ptr);
      }
      return fn(ptr, bytes.length);
    } finally {
      if (ptr !== 0) this.exports.hz_free(ptr, bytes.length);
    }
  }

  readOutString(invoke) {
    let cap = 16384;
    for (let attempt = 0; attempt < 4; attempt++) {
      const ptr = this.exports.hz_alloc(cap);
      if (ptr === 0) throw new Error("hz_alloc failed");
      try {
        const rc = invoke(ptr, cap);
        if (rc >= 0) {
          return decoder.decode(this.memoryU8().subarray(ptr, ptr + rc));
        }
        if (rc < -3) {
          cap = -rc;
          continue;
        }
        throw new Error(`WASM call failed with code ${rc}`);
      } finally {
        this.exports.hz_free(ptr, cap);
      }
    }
    throw new Error("Output buffer growth exceeded retries");
  }

  create(config) {
    const json = JSON.stringify(config);
    const handle = this.withUtf8(json, (ptr, len) => this.exports.hz_create(ptr, len));
    if (handle === 0) throw new Error("hz_create returned null");
    return handle;
  }

  destroy(sess) {
    this.exports.hz_destroy(sess);
  }

  setNowMs(sess, ms) {
    this.exports.hz_set_now_ms(sess, BigInt(ms));
  }

  submit(sess, text) {
    const rc = this.withUtf8(text, (ptr, len) => this.exports.hz_submit(sess, ptr, len));
    if (rc !== 0) throw new Error(`hz_submit failed: ${rc}`);
  }

  step(sess) {
    return JSON.parse(this.readOutString((ptr, cap) => this.exports.hz_step(sess, ptr, cap)));
  }

  feedTranscriptDisk(sess, data = null) {
    const rc = this.withUtf8(data, (ptr, len) => this.exports.hz_feed_transcript_disk(sess, ptr, len));
    if (rc !== 0) throw new Error(`hz_feed_transcript_disk failed: ${rc}`);
  }

  feedSseChunk(sess, chunk) {
    const rc = this.withUtf8(chunk, (ptr, len) => this.exports.hz_feed_sse_chunk(sess, ptr, len));
    if (rc !== 0) throw new Error(`hz_feed_sse_chunk failed: ${rc}`);
  }

  feedSseEof(sess) {
    const rc = this.exports.hz_feed_sse_eof(sess);
    if (rc !== 0) throw new Error(`hz_feed_sse_eof failed: ${rc}`);
  }

  feedToolResult(sess, callId, output, exitCode = 0, timedOut = false) {
    const rc = this.withUtf8(callId, (cidPtr, cidLen) =>
      this.withUtf8(output, (outPtr, outLen) =>
        this.exports.hz_feed_tool_result(sess, cidPtr, cidLen, outPtr, outLen, exitCode, timedOut ? 1 : 0)
      )
    );
    if (rc !== 0) throw new Error(`hz_feed_tool_result failed: ${rc}`);
  }

  feedSleepDone(sess) {
    this.exports.hz_feed_sleep_done(sess);
  }

  drainEvents(sess) {
    const probe = this.exports.hz_drain_events(sess, 0, 0);
    if (probe === 0) return [];
    if (probe >= -3) throw new Error(`hz_drain_events failed with code ${probe}`);
    const need = -probe;
    const ptr = this.exports.hz_alloc(need);
    if (ptr === 0) throw new Error("hz_alloc failed");
    try {
      const n = this.exports.hz_drain_events(sess, ptr, need);
      if (n !== need) throw new Error(`hz_drain_events returned ${n}, expected ${need}`);
      return JSON.parse(decoder.decode(this.memoryU8().subarray(ptr, ptr + n)));
    } finally {
      this.exports.hz_free(ptr, need);
    }
  }

  getMeta(sess) {
    return JSON.parse(this.readOutString((ptr, cap) => this.exports.hz_get_meta(sess, ptr, cap)));
  }
}

function makeSseStream(events) {
  return events.map((ev) => `event: ${ev.type}\ndata: ${JSON.stringify(ev)}\n\n`).join("");
}

function flushEvents(hz, sess) {
  for (const ev of hz.drainEvents(sess)) {
    if (ev.kind === "stream_text_delta") {
      console.log(`  [event] stream_text_delta: ${JSON.stringify(ev.text)}`);
    } else if (ev.kind === "tool_start" || ev.kind === "tool_end") {
      console.log(`  [event] ${ev.kind} (${ev.tool_name ?? "tool"} ${ev.call_id ?? ""})`);
    } else {
      console.log(`  [event] ${ev.kind} (turn=${ev.turn})`);
    }
  }
}

async function main() {
  const here = path.dirname(fileURLToPath(import.meta.url));
  const wasmPath = process.argv[2] ?? path.resolve(here, "../zig-out/wasm/handz.wasm");
  const hz = await HandzWasm.load(wasmPath);

  console.log(`Loaded ${wasmPath} (handz v${hz.version()})`);

  let nowMs = 1_000;
  const sess = hz.create({
    provider: "openai-responses",
    model: "gpt-6-astra",
    api_base: "http://127.0.0.1:8080/v1", // custom endpoint uses HTTP SSE (use_ws: false)
    stream: true,
    now_ms: nowMs,
  });

  try {
    hz.submit(sess, "Inspect the host environment and summarize it.");

    let turn = 0;
    for (let i = 0; i < 32; i++) {
      const act = hz.step(sess);
      console.log(`[step ${i}] action=${act.action}`);
      flushEvents(hz, sess);

      if (act.action === "check_transcript_edit") {
        hz.feedTranscriptDisk(sess, null);
      } else if (act.action === "persist") {
        // Optional host persistence hook (hz.getTranscript / hz.getMeta).
      } else if (act.action === "http_request") {
        turn += 1;
        nowMs += 200;
        hz.setNowMs(sess, nowMs);

        // In production, call fetch(act.url, { method: "POST", headers: act.headers, body: act.body })
        // and stream each SSE chunk into hz.feedSseChunk(), draining live events via hz.drainEvents().
        const events =
          turn === 1
            ? [
                { type: "response.created", response: { id: "resp_w1", status: "in_progress", output: [] } },
                {
                  type: "response.output_item.done",
                  output_index: 0,
                  item: {
                    type: "function_call",
                    id: "fc_w1",
                    call_id: "call_wasm_1",
                    name: "bash",
                    arguments: JSON.stringify({ command: "uname -s" }),
                  },
                },
                {
                  type: "response.completed",
                  response: {
                    id: "resp_w1",
                    status: "completed",
                    model: "gpt-6-astra",
                    output: [],
                    usage: { input_tokens: 110, output_tokens: 22 },
                  },
                },
              ]
            : [
                { type: "response.created", response: { id: "resp_w2", status: "in_progress", output: [] } },
                { type: "response.output_text.delta", output_index: 0, delta: "Host OS detected via " },
                { type: "response.output_text.delta", output_index: 0, delta: "handz.wasm." },
                {
                  type: "response.output_item.done",
                  output_index: 0,
                  item: {
                    type: "message",
                    id: "msg_w2",
                    role: "assistant",
                    status: "completed",
                    content: [{ type: "output_text", text: "Host OS detected via handz.wasm.", annotations: [] }],
                  },
                },
                {
                  type: "response.completed",
                  response: {
                    id: "resp_w2",
                    status: "completed",
                    model: "gpt-6-astra",
                    output: [],
                    usage: { input_tokens: 150, output_tokens: 12 },
                  },
                },
              ];

        for (const ev of events) {
          hz.feedSseChunk(sess, makeSseStream([ev]));
          flushEvents(hz, sess);
        }
        hz.feedSseEof(sess);
        flushEvents(hz, sess);
      } else if (act.action === "tool_exec") {
        console.log(`  -> tool_exec (${act.call_id}): ${act.command}`);
        nowMs += 50;
        hz.setNowMs(sess, nowMs);
        hz.feedToolResult(sess, act.call_id, `${process.platform}\n`, 0, false);
        flushEvents(hz, sess);
      } else if (act.action === "sleep") {
        nowMs += act.wait_ms ?? 100;
        hz.setNowMs(sess, nowMs);
        hz.feedSleepDone(sess);
      } else if (act.action === "done") {
        console.log(`done: status=${act.status} summary=${JSON.stringify(act.summary)}`);
        console.log("meta:", JSON.stringify(hz.getMeta(sess)));
        return;
      } else if (act.action === "idle") {
        break;
      }
    }
    throw new Error("Session did not reach done state");
  } finally {
    hz.destroy(sess);
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
