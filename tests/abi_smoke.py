#!/usr/bin/env python3
"""Cross-platform C ABI, WASM32-freestanding, and WASM32-WASI smoke tests.

Verifies real external consumers against built artifacts:
  1. Real C consumer compiled via `cc` against `include/handz.h` + `zig-out/lib/libhandz.{dylib,so}`
  2. Real WASM consumer executed via `node` (`WebAssembly.instantiate`) on `zig-out/wasm/handz.wasm`
  3. WASI instantiation check via `wasmtime` on `zig-out/wasi/handz-wasi.wasm` (skipped if `wasmtime` absent)

Build prerequisites:
  zig build clib wasm wasi -Doptimize=ReleaseSmall
"""

import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
INCLUDE_DIR = ROOT / "include"
LIB_DIR = ROOT / "zig-out" / "lib"
LIB_EXT = ".dylib" if sys.platform == "darwin" else ".so"
SHARED_LIB = LIB_DIR / f"libhandz{LIB_EXT}"
WASM_PATH = ROOT / "zig-out" / "wasm" / "handz.wasm"
WASI_PATH = ROOT / "zig-out" / "wasi" / "handz-wasi.wasm"


C_TEST_SOURCE = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "handz.h"

#define CHECK(cond, msg)                                                          \
    do {                                                                          \
        if (!(cond)) {                                                            \
            fprintf(stderr, "FAIL (%s:%d): %s\n", __FILE__, __LINE__, (msg));     \
            return 1;                                                             \
        }                                                                         \
    } while (0)

static char* step_alloc(hz_session_t* sess, int32_t* out_len) {
    int32_t probe = hz_step(sess, NULL, 0);
    if (probe >= 0) {
        fprintf(stderr, "Expected negative size probe from hz_step(NULL, 0), got %d\n", probe);
        return NULL;
    }
    size_t need = (size_t)(-probe);
    char* buf = (char*)malloc(need + 1);
    if (!buf) return NULL;
    int32_t n = hz_step(sess, buf, need);
    if (n != (int32_t)need) {
        fprintf(stderr, "Expected %zu bytes from hz_step, got %d\n", need, n);
        free(buf);
        return NULL;
    }
    buf[need] = '\0';
    if (out_len) *out_len = n;
    return buf;
}

static char* get_transcript_alloc(hz_session_t* sess) {
    int32_t probe = hz_get_transcript(sess, NULL, 0);
    if (probe >= 0) return NULL;
    size_t need = (size_t)(-probe);
    char* buf = (char*)malloc(need + 1);
    if (!buf) return NULL;
    if (hz_get_transcript(sess, buf, need) != (int32_t)need) {
        free(buf);
        return NULL;
    }
    buf[need] = '\0';
    return buf;
}

static char* get_meta_alloc(hz_session_t* sess) {
    int32_t probe = hz_get_meta(sess, NULL, 0);
    if (probe >= 0) return NULL;
    size_t need = (size_t)(-probe);
    char* buf = (char*)malloc(need + 1);
    if (!buf) return NULL;
    if (hz_get_meta(sess, buf, need) != (int32_t)need) {
        free(buf);
        return NULL;
    }
    buf[need] = '\0';
    return buf;
}

int main(void) {
    /* Version & allocator sanity */
    size_t vlen = hz_version_len();
    const char* vptr = hz_version_ptr();
    CHECK(vlen == 5 && vptr != NULL && memcmp(vptr, "0.0.1", 5) == 0, "version must be 0.0.1");
    void* mem = hz_alloc(64);
    CHECK(mem != NULL, "hz_alloc(64) must succeed");
    memset(mem, 0x42, 64);
    hz_free(mem, 64);
    hz_free(NULL, 0);

    /* Null handle safety */
    CHECK(hz_step(NULL, NULL, 0) == -1, "hz_step(NULL) must return -1");
    CHECK(hz_feed_transcript_unchanged(NULL) == -1, "hz_feed_transcript_unchanged(NULL) == -1");
    CHECK(hz_apply_turn_overrides(NULL, "{}", 2) == -1, "hz_apply_turn_overrides(NULL) == -1");
    CHECK(hz_inject_note(NULL, "hi", 2) == -1, "hz_inject_note(NULL) == -1");
    CHECK(hz_trigger_compaction(NULL, 1) == -1, "hz_trigger_compaction(NULL) == -1");
    CHECK(hz_stop_with(NULL, "done", 4, NULL, 0) == -1, "hz_stop_with(NULL) == -1");
    CHECK(hz_feed_ws_event(NULL, "{}", 2) == -1, "hz_feed_ws_event(NULL) == -1");
    CHECK(hz_take_ws_frame(NULL, NULL, 0) == -1, "hz_take_ws_frame(NULL) == -1");
    CHECK(hz_feed_auth_refreshed(NULL, NULL, 0, NULL, 0) == -1, "hz_feed_auth_refreshed(NULL) == -1");
    CHECK(hz_feed_auth_error(NULL, NULL, 0) == -1, "hz_feed_auth_error(NULL) == -1");
    CHECK(hz_drain_events(NULL, NULL, 0) == -1, "hz_drain_events(NULL) == -1");
    CHECK(hz_drain_journal(NULL, NULL, 0) == -1, "hz_drain_journal(NULL) == -1");

    /* Session 1: complete multi-turn flow with overrides, note, tool call, transcript & meta */
    const char* cfg1 =
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\","
        "\"stream\":false,\"ws_mode\":\"off\",\"shell_mode\":\"fast\","
        "\"speed\":\"standard\",\"now_ms\":1000}";
    hz_session_t* s1 = hz_create(cfg1, strlen(cfg1));
    CHECK(s1 != NULL, "hz_create(cfg1) failed");

    const char* prompt1 = "run echo hi";
    CHECK(hz_submit(s1, prompt1, strlen(prompt1)) == 0, "hz_submit failed");

    int http_calls = 0;
    int tool_calls = 0;
    int persist_count = 0;
    int unchanged_count = 0;
    int finished = 0;

    for (int step_i = 0; step_i < 32; ++step_i) {
        hz_set_now_ms(s1, 1000 + (int64_t)step_i * 100);
        char* act = step_alloc(s1, NULL);
        CHECK(act != NULL, "step_alloc failed");

        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s1) == 0, "hz_feed_transcript_unchanged failed");
            unchanged_count++;
            if (strstr(act, "\"when\":\"before the call\"") != NULL && http_calls == 0) {
                const char* ov = "{\"model\":\"gpt-6.1-sol\",\"effort\":\"low\",\"speed\":\"fast\"}";
                CHECK(hz_apply_turn_overrides(s1, ov, strlen(ov)) == 0, "hz_apply_turn_overrides failed");
                const char* note = "[c-smoke] keep replies concise";
                CHECK(hz_inject_note(s1, note, strlen(note)) == 0, "hz_inject_note failed");
            }
        } else if (strstr(act, "\"action\":\"persist\"") != NULL) {
            persist_count++;
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            http_calls++;
            CHECK(strstr(act, "\"use_ws\":false") != NULL, "expected use_ws=false");
            if (http_calls == 1) {
                /* Verify overridden model, effort, speed->service_tier, and injected note on wire */
                CHECK(strstr(act, "\\\"model\\\":\\\"gpt-6.1-sol\\\"") != NULL,
                      "overridden model missing on wire");
                CHECK(strstr(act, "\\\"effort\\\":\\\"low\\\"") != NULL,
                      "overridden effort missing on wire");
                CHECK(strstr(act, "\\\"service_tier\\\":\\\"priority\\\"") != NULL,
                      "overridden speed->service_tier missing on wire");
                CHECK(strstr(act, "[c-smoke] keep replies concise") != NULL,
                      "injected note missing on wire");

                const char* resp1 =
                    "{\"id\":\"r1\",\"status\":\"completed\",\"model\":\"gpt-6.1-sol\","
                    "\"output\":[{\"type\":\"function_call\",\"id\":\"fc1\","
                    "\"call_id\":\"call_c_1\",\"name\":\"bash\","
                    "\"arguments\":\"{\\\"command\\\":\\\"echo hi\\\"}\"}],"
                    "\"usage\":{\"input_tokens\":120,\"output_tokens\":18}}";
                CHECK(hz_feed_http_response(s1, 200, NULL, 0, resp1, strlen(resp1)) == 0,
                      "hz_feed_http_response(1) failed");
            } else {
                CHECK(strstr(act, "hi\\\\n[exit 0") != NULL,
                      "tool output missing in second http_request");
                const char* resp2 =
                    "{\"id\":\"r2\",\"status\":\"completed\",\"model\":\"gpt-6.1-sol\","
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\","
                    "\"content\":[{\"type\":\"output_text\",\"text\":\"final C reply: hi\"}]}],"
                    "\"usage\":{\"input_tokens\":160,\"output_tokens\":12}}";
                CHECK(hz_feed_http_response(s1, 200, NULL, 0, resp2, strlen(resp2)) == 0,
                      "hz_feed_http_response(2) failed");
            }
        } else if (strstr(act, "\"action\":\"tool_exec\"") != NULL) {
            tool_calls++;
            CHECK(strstr(act, "\"call_id\":\"call_c_1\"") != NULL, "wrong call_id");
            CHECK(strstr(act, "\"name\":\"bash\"") != NULL, "wrong tool name");
            CHECK(strstr(act, "\"command\":\"echo hi\"") != NULL, "wrong command");
            CHECK(strstr(act, "\"args_json\":") != NULL, "args_json missing");
            const char* cid = "call_c_1";
            const char* out = "hi\n";
            CHECK(hz_feed_tool_result(s1, cid, strlen(cid), out, strlen(out), 0, 0) == 0,
                  "hz_feed_tool_result failed");
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"status\":\"done\"") != NULL, "expected status=done");
            CHECK(strstr(act, "\"summary\":\"final C reply: hi\"") != NULL, "unexpected summary");
            finished = 1;
            free(act);
            break;
        } else {
            fprintf(stderr, "Unexpected action: %s\n", act);
            free(act);
            return 1;
        }
        free(act);
    }

    CHECK(finished == 1, "session 1 did not reach done");
    CHECK(http_calls == 2, "expected 2 http calls");
    CHECK(tool_calls == 1, "expected 1 tool call");
    CHECK(persist_count >= 1, "expected at least 1 persist action");
    CHECK(unchanged_count >= 3, "expected at least 3 check_transcript_edit actions");
    CHECK(hz_trigger_compaction(s1, 0) == 0, "force=0 compaction should be 0 when disabled");

    char* tr1 = get_transcript_alloc(s1);
    CHECK(tr1 != NULL, "hz_get_transcript failed");
    CHECK(strstr(tr1, "final C reply: hi") != NULL, "transcript missing final reply");
    CHECK(strstr(tr1, "call_c_1") != NULL, "transcript missing call_c_1");

    char* meta1 = get_meta_alloc(s1);
    CHECK(meta1 != NULL, "hz_get_meta failed");
    CHECK(strstr(meta1, "\"status\": \"done\"") != NULL, "meta missing status=done");
    CHECK(strstr(meta1, "\"model_calls\": 2") != NULL, "meta missing model_calls=2");
    CHECK(strstr(meta1, "\"bash_calls\": 1") != NULL, "meta missing bash_calls=1");

    /* Session 2: hz_stop_with */
    hz_session_t* s2 = hz_create(NULL, 0);
    CHECK(s2 != NULL, "hz_create(NULL, 0) failed");
    hz_set_now_ms(s2, 5000);
    CHECK(hz_submit(s2, "work", 4) == 0, "hz_submit(s2) failed");
    CHECK(hz_stop_with(s2, "running", 7, "bad", 3) == -1, "non-terminal status must be rejected");
    CHECK(hz_stop_with(s2, "stopped_max_turns", 17, "halted by C policy", 18) == 0,
          "hz_stop_with failed");

    char* s2_a1 = step_alloc(s2, NULL);
    CHECK(s2_a1 != NULL && strstr(s2_a1, "\"action\":\"persist\"") != NULL,
          "expected persist after hz_stop_with");
    free(s2_a1);

    char* s2_a2 = step_alloc(s2, NULL);
    CHECK(s2_a2 != NULL && strstr(s2_a2, "\"action\":\"done\"") != NULL &&
              strstr(s2_a2, "\"status\":\"stopped_max_turns\"") != NULL &&
              strstr(s2_a2, "\"summary\":\"halted by C policy\"") != NULL,
          "expected done with stopped_max_turns after hz_stop_with");
    free(s2_a2);

    char* meta2 = get_meta_alloc(s2);
    CHECK(meta2 != NULL && strstr(meta2, "\"status\": \"stopped_max_turns\"") != NULL &&
              strstr(meta2, "\"finish_summary\": \"halted by C policy\"") != NULL,
          "s2 meta mismatch");

    /* Session 3: WebSocket mode + hz_feed_ws_event */
    const char* cfg3 =
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\","
        "\"api_base\":\"http://127.0.0.1:9999/v1\",\"stream\":true,\"ws_mode\":\"on\"}";
    hz_session_t* s3 = hz_create(cfg3, strlen(cfg3));
    CHECK(s3 != NULL, "hz_create(cfg3) failed");
    CHECK(hz_submit(s3, "ws hi", 5) == 0, "hz_submit(s3) failed");
    int ws_done = 0;
    for (int i = 0; i < 20; ++i) {
        char* act = step_alloc(s3, NULL);
        CHECK(act != NULL, "s3 step_alloc failed");
        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s3) == 0, "s3 unchanged failed");
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            CHECK(strstr(act, "\"use_ws\":true") != NULL, "s3 expected use_ws=true");
            CHECK(strstr(act, "\"ws_create_frame\":") != NULL, "s3 expected ws_create_frame");
            const char* e1 = "{\"type\":\"response.created\",\"response\":{\"id\":\"w1\",\"status\":\"in_progress\"}}";
            const char* e2 = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ws ok\"}]}}";
            const char* e3 = "{\"type\":\"response.completed\",\"response\":{\"id\":\"w1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}";
            CHECK(hz_feed_ws_event(s3, e1, strlen(e1)) == 0, "ws e1 failed");
            CHECK(hz_feed_ws_event(s3, e2, strlen(e2)) == 0, "ws e2 failed");
            CHECK(hz_feed_ws_event(s3, e3, strlen(e3)) == 0, "ws e3 failed");
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"summary\":\"ws ok\"") != NULL, "s3 wrong summary");
            ws_done = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(ws_done == 1, "s3 ws flow did not complete");
    CHECK(hz_take_ws_frame(s3, NULL, 0) == 0, "s3 empty ws frame queue should return 0");

    /* Session 4: proactive compaction via hz_trigger_compaction(force=1) */
    const char* cfg4 =
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\","
        "\"stream\":false,\"compaction\":{\"enabled\":false,\"keep_recent_tokens\":5}}";
    hz_session_t* s4 = hz_create(cfg4, strlen(cfg4));
    CHECK(s4 != NULL, "hz_create(cfg4) failed");
    CHECK(hz_submit(s4, "next", 4) == 0, "hz_submit(s4) failed");
    const char* big_tr =
        "{\"items\":["
        "{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\""
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        "\"}]}"
        ",{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\""
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        "\"}]}"
        "]}";
    char* s4_first = step_alloc(s4, NULL);
    CHECK(s4_first != NULL && strstr(s4_first, "\"action\":\"check_transcript_edit\"") != NULL,
          "s4 expected initial check_transcript_edit");
    free(s4_first);
    CHECK(hz_feed_transcript_disk(s4, big_tr, strlen(big_tr)) == 0, "s4 seed disk failed");
    CHECK(hz_trigger_compaction(s4, 0) == 0, "s4 force=0 should return 0 when disabled");
    CHECK(hz_trigger_compaction(s4, 1) == 1, "s4 force=1 should start compaction");
    CHECK(hz_trigger_compaction(s4, 1) == 0, "s4 second trigger while active should return 0");
    int saw_comp_req = 0;
    for (int i = 0; i < 10; ++i) {
        char* act = step_alloc(s4, NULL);
        CHECK(act != NULL, "s4 step_alloc failed");
        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s4) == 0, "s4 unchanged failed");
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            CHECK(strstr(act, "\"is_compaction\":true") != NULL, "s4 expected is_compaction=true");
            saw_comp_req = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(saw_comp_req == 1, "s4 did not emit compaction http_request");

    /* Session 5: streaming SSE (`hz_feed_sse_chunk` + `hz_feed_sse_eof`), `hz_drain_events`, and `hz_drain_journal` */
    const char* cfg5 =
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\","
        "\"stream\":true,\"ws_mode\":\"off\",\"now_ms\":1000}";
    hz_session_t* s5 = hz_create(cfg5, strlen(cfg5));
    CHECK(s5 != NULL, "hz_create(cfg5) failed");
    CHECK(hz_drain_events(s5, NULL, 0) == 0, "s5 initial hz_drain_events must be 0");
    CHECK(hz_drain_journal(s5, NULL, 0) == 0, "s5 initial hz_drain_journal must be 0");
    CHECK(hz_submit(s5, "stream hello", 12) == 0, "hz_submit(s5) failed");

    char* s5_delta_events = NULL;
    int s5_done = 0;
    for (int i = 0; i < 25; ++i) {
        char* act = step_alloc(s5, NULL);
        CHECK(act != NULL, "s5 step_alloc failed");
        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s5) == 0, "s5 unchanged failed");
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            /* Drain pre-SSE events (model_call) first */
            int32_t pre_probe = hz_drain_events(s5, NULL, 0);
            CHECK(pre_probe < 0, "s5 expected pre-SSE model_call event");
            size_t pre_need = (size_t)(-pre_probe);
            char* pre_buf = (char*)malloc(pre_need + 1);
            CHECK(pre_buf != NULL, "s5 pre_buf alloc failed");
            CHECK(hz_drain_events(s5, pre_buf, pre_need) == (int32_t)pre_need, "s5 pre_buf drain failed");
            pre_buf[pre_need] = '\0';
            CHECK(strstr(pre_buf, "\"kind\":\"model_call\"") != NULL, "s5 missing model_call event");
            free(pre_buf);
            CHECK(hz_drain_events(s5, NULL, 0) == 0, "s5 events queue should be empty after pre-SSE drain");

            /* Feed incremental SSE deltas and immediately drain events via (NULL, 0) size probe */
            const char* sse_deltas =
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hel\"}\n\n"
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"lo!\"}\n\n";
            CHECK(hz_feed_sse_chunk(s5, sse_deltas, strlen(sse_deltas)) == 0, "s5 feed sse_deltas failed");

            int32_t ev_probe = hz_drain_events(s5, NULL, 0);
            CHECK(ev_probe < 0, "s5 expected negative size probe from hz_drain_events(NULL, 0)");
            char tiny[4];
            CHECK(hz_drain_events(s5, tiny, sizeof(tiny)) == ev_probe,
                  "s5 undersized hz_drain_events must return exact same -required_len");
            size_t ev_need = (size_t)(-ev_probe);
            s5_delta_events = (char*)malloc(ev_need + 1);
            CHECK(s5_delta_events != NULL, "s5_delta_events alloc failed");
            CHECK(hz_drain_events(s5, s5_delta_events, ev_need) == (int32_t)ev_need, "s5 drain events failed");
            s5_delta_events[ev_need] = '\0';
            CHECK(s5_delta_events[0] == '[', "s5 events payload must be a JSON array");
            CHECK(strstr(s5_delta_events, "\"kind\":\"stream_text_delta\"") != NULL,
                  "s5 missing stream_text_delta");
            CHECK(strstr(s5_delta_events, "\"text\":\"Hel\"") != NULL, "s5 missing Hel delta");
            CHECK(strstr(s5_delta_events, "\"text\":\"lo!\"") != NULL, "s5 missing lo! delta");
            CHECK(hz_drain_events(s5, NULL, 0) == 0, "s5 subsequent hz_drain_events must return 0");

            /* Complete SSE stream + EOF */
            const char* sse_done =
                "data: {\"type\":\"response.output_item.done\",\"output_index\":0,"
                "\"item\":{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\","
                "\"content\":[{\"type\":\"output_text\",\"text\":\"Hello!\"}]}}\n\n"
                "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\","
                "\"status\":\"completed\",\"model\":\"gpt-6.2-sol\",\"output\":[],"
                "\"usage\":{\"input_tokens\":30,\"output_tokens\":4}}}\n\n";
            CHECK(hz_feed_sse_chunk(s5, sse_done, strlen(sse_done)) == 0, "s5 feed sse_done failed");
            CHECK(hz_feed_sse_eof(s5) == 0, "s5 hz_feed_sse_eof failed");
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"summary\":\"Hello!\"") != NULL, "s5 unexpected summary");
            s5_done = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(s5_done == 1 && s5_delta_events != NULL, "s5 streaming session did not finish");

    /* Drain NDJSON journal via size probe -> undersized probe -> exact read -> 0 */
    int32_t j_probe = hz_drain_journal(s5, NULL, 0);
    CHECK(j_probe < 0, "s5 expected negative size probe from hz_drain_journal(NULL, 0)");
    char j_tiny[4];
    CHECK(hz_drain_journal(s5, j_tiny, sizeof(j_tiny)) == j_probe,
          "s5 undersized hz_drain_journal must return exact same -required_len");
    size_t j_need = (size_t)(-j_probe);
    char* j_buf = (char*)malloc(j_need + 1);
    CHECK(j_buf != NULL, "s5 j_buf alloc failed");
    CHECK(hz_drain_journal(s5, j_buf, j_need) == (int32_t)j_need, "s5 hz_drain_journal read failed");
    j_buf[j_need] = '\0';
    CHECK(j_need > 0 && j_buf[j_need - 1] == '\n', "s5 journal NDJSON must end with newline");
    CHECK(strstr(j_buf, "\"kind\":\"user\"") != NULL, "s5 journal missing user entry");
    CHECK(strstr(j_buf, "\"kind\":\"model_call\"") != NULL, "s5 journal missing model_call entry");
    CHECK(strstr(j_buf, "\"kind\":\"finish\"") != NULL, "s5 journal missing finish entry");
    CHECK(hz_drain_journal(s5, NULL, 0) == 0, "s5 subsequent hz_drain_journal must return 0");

    /* Emit JSON payload so Python harness also parses transcript, meta & streamed events */
    printf("{\"version\":\"%.*s\",\"transcript\":%s,\"meta1\":%s,\"meta2\":%s,"
           "\"stream_events\":%s,\"journal_ok\":true}\n",
           (int)vlen, vptr, tr1, meta1, meta2, s5_delta_events);

    free(j_buf);
    free(s5_delta_events);
    free(tr1);
    free(meta1);
    free(meta2);
    hz_destroy(s1);
    hz_destroy(s2);
    hz_destroy(s3);
    hz_destroy(s4);
    hz_destroy(s5);
    return 0;
}
"""


NODE_WASM_SCRIPT = r"""
const fs = require('fs');
const assert = require('assert');

const wasmPath = process.argv[2];
const enc = new TextEncoder();
const dec = new TextDecoder();

async function main() {
    const bytes = fs.readFileSync(wasmPath);
    const { instance } = await WebAssembly.instantiate(bytes, {});
    const ex = instance.exports;
    const mem = ex.memory;

    function readStr(ptr, len) {
        return dec.decode(new Uint8Array(mem.buffer, ptr, len));
    }

    function withBytes(str, fn) {
        const encoded = enc.encode(str);
        if (encoded.length === 0) return fn(0, 0);
        const ptr = ex.hz_alloc(encoded.length);
        assert(ptr !== 0, 'hz_alloc returned 0');
        try {
            new Uint8Array(mem.buffer, ptr, encoded.length).set(encoded);
            return fn(ptr, encoded.length);
        } finally {
            ex.hz_free(ptr, encoded.length);
        }
    }

    function readSized(callFn) {
        const probe = callFn(0, 0);
        assert(probe < 0, `expected negative required length, got ${probe}`);
        const need = -probe;
        const ptr = ex.hz_alloc(need);
        assert(ptr !== 0, 'hz_alloc for output returned 0');
        try {
            const n = callFn(ptr, need);
            assert.strictEqual(n, need, `expected ${need} bytes, got ${n}`);
            return readStr(ptr, n);
        } finally {
            ex.hz_free(ptr, need);
        }
    }

    // Version check
    const version = readStr(ex.hz_version_ptr(), ex.hz_version_len());
    assert.strictEqual(version, '0.0.1', `unexpected version: ${version}`);

    // Null handle checks
    assert.strictEqual(ex.hz_step(0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_transcript_unchanged(0), -1);
    assert.strictEqual(ex.hz_trigger_compaction(0, 1), -1);
    assert.strictEqual(ex.hz_stop_with(0, 0, 0, 0, 0), -1);
    assert.strictEqual(ex.hz_take_ws_frame(0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_auth_refreshed(0, 0, 0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_auth_error(0, 0, 0), -1);
    assert.strictEqual(ex.hz_drain_events(0, 0, 0), -1);
    assert.strictEqual(ex.hz_drain_journal(0, 0, 0), -1);

    // Session 1: full multi-turn + overrides + note + tool_exec + transcript + meta
    const cfg1 = JSON.stringify({
        provider: 'openai-responses',
        model: 'gpt-6-astra',
        stream: false,
        ws_mode: 'off',
        shell_mode: 'persistent',
        speed: 'standard',
        now_ms: 1000,
    });
    const s1 = withBytes(cfg1, (p, n) => ex.hz_create(p, n));
    assert(s1 !== 0, 'hz_create failed');

    assert.strictEqual(withBytes('run echo hi', (p, n) => ex.hz_submit(s1, p, n)), 0);

    let httpCalls = 0;
    let toolCalls = 0;
    let persistCount = 0;
    let unchangedCount = 0;
    let finished = false;

    for (let i = 0; i < 32; i++) {
        ex.hz_set_now_ms(s1, BigInt(1000 + i * 100));
        const raw = readSized((p, cap) => ex.hz_step(s1, p, cap));
        const act = JSON.parse(raw);

        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s1), 0);
            unchangedCount++;
            if (act.when === 'before the call' && httpCalls === 0) {
                const ov = JSON.stringify({ model: 'gpt-6.1-sol', effort: 'low', speed: 'fast' });
                assert.strictEqual(withBytes(ov, (p, n) => ex.hz_apply_turn_overrides(s1, p, n)), 0);
                assert.strictEqual(
                    withBytes('[wasm-smoke] obey policy', (p, n) => ex.hz_inject_note(s1, p, n)),
                    0
                );
            }
        } else if (act.action === 'persist') {
            persistCount++;
        } else if (act.action === 'http_request') {
            httpCalls++;
            assert.strictEqual(act.use_ws, false);
            assert.strictEqual(act.is_compaction, false);
            const wireBody = JSON.parse(act.body);
            if (httpCalls === 1) {
                assert.strictEqual(wireBody.model, 'gpt-6.1-sol');
                assert.strictEqual(wireBody.reasoning.effort, 'low');
                assert.strictEqual(wireBody.service_tier, 'priority');
                const inputStr = JSON.stringify(wireBody.input);
                assert(inputStr.includes('[wasm-smoke] obey policy'), 'injected note missing on wire');

                const resp1 = JSON.stringify({
                    id: 'r1',
                    status: 'completed',
                    model: 'gpt-6.1-sol',
                    output: [{
                        type: 'function_call',
                        id: 'fc1',
                        call_id: 'call_wasm_1',
                        name: 'bash',
                        arguments: JSON.stringify({ command: 'echo hi' }),
                    }],
                    usage: { input_tokens: 120, output_tokens: 18 },
                });
                assert.strictEqual(
                    withBytes(resp1, (p, n) => ex.hz_feed_http_response(s1, 200, 0, 0, p, n)),
                    0
                );
            } else {
                const inputStr = JSON.stringify(wireBody.input);
                assert(inputStr.includes('hi\\n[exit 0'), 'tool output missing on 2nd wire request');
                const resp2 = JSON.stringify({
                    id: 'r2',
                    status: 'completed',
                    model: 'gpt-6.1-sol',
                    output: [{
                        type: 'message',
                        role: 'assistant',
                        content: [{ type: 'output_text', text: 'final WASM reply: hi' }],
                    }],
                    usage: { input_tokens: 160, output_tokens: 12 },
                });
                assert.strictEqual(
                    withBytes(resp2, (p, n) => ex.hz_feed_http_response(s1, 200, 0, 0, p, n)),
                    0
                );
            }
        } else if (act.action === 'tool_exec') {
            toolCalls++;
            assert.strictEqual(act.call_id, 'call_wasm_1');
            assert.strictEqual(act.name, 'bash');
            assert.strictEqual(act.command, 'echo hi');
            assert(typeof act.args_json === 'string' && act.args_json.includes('echo hi'));
            const rc = withBytes(act.call_id, (cp, cn) =>
                withBytes('hi\n', (op, on) => ex.hz_feed_tool_result(s1, cp, cn, op, on, 0, 0))
            );
            assert.strictEqual(rc, 0);
        } else if (act.action === 'done') {
            assert.strictEqual(act.status, 'done');
            assert.strictEqual(act.summary, 'final WASM reply: hi');
            finished = true;
            break;
        } else {
            throw new Error(`Unexpected action: ${raw}`);
        }
    }

    assert(finished, 'WASM session 1 did not finish');
    assert.strictEqual(httpCalls, 2);
    assert.strictEqual(toolCalls, 1);
    assert(persistCount >= 1);
    assert(unchangedCount >= 3);
    assert.strictEqual(ex.hz_trigger_compaction(s1, 0), 0);

    const transcript = JSON.parse(readSized((p, cap) => ex.hz_get_transcript(s1, p, cap)));
    assert(Array.isArray(transcript.items) && transcript.items.length >= 4);
    assert(JSON.stringify(transcript).includes('final WASM reply: hi'));
    assert(JSON.stringify(transcript).includes('call_wasm_1'));

    const meta1 = JSON.parse(readSized((p, cap) => ex.hz_get_meta(s1, p, cap)));
    assert.strictEqual(meta1.status, 'done');
    assert.strictEqual(meta1.finish_summary, 'final WASM reply: hi');
    assert.strictEqual(meta1.model_calls, 2);
    assert.strictEqual(meta1.bash_calls, 1);
    ex.hz_destroy(s1);

    // Session 2: hz_stop_with
    const s2 = ex.hz_create(0, 0);
    assert(s2 !== 0);
    ex.hz_set_now_ms(s2, 5000n);
    assert.strictEqual(withBytes('work', (p, n) => ex.hz_submit(s2, p, n)), 0);
    assert.strictEqual(
        withBytes('idle', (sp, sn) => withBytes('bad', (mp, mn) => ex.hz_stop_with(s2, sp, sn, mp, mn))),
        -1
    );
    assert.strictEqual(
        withBytes('stopped_max_cost', (sp, sn) =>
            withBytes('halted by WASM policy', (mp, mn) => ex.hz_stop_with(s2, sp, sn, mp, mn))
        ),
        0
    );
    const s2Persist = JSON.parse(readSized((p, cap) => ex.hz_step(s2, p, cap)));
    assert.strictEqual(s2Persist.action, 'persist');
    const s2Done = JSON.parse(readSized((p, cap) => ex.hz_step(s2, p, cap)));
    assert.strictEqual(s2Done.action, 'done');
    assert.strictEqual(s2Done.status, 'stopped_max_cost');
    assert.strictEqual(s2Done.summary, 'halted by WASM policy');
    const meta2 = JSON.parse(readSized((p, cap) => ex.hz_get_meta(s2, p, cap)));
    assert.strictEqual(meta2.status, 'stopped_max_cost');
    assert.strictEqual(meta2.finish_summary, 'halted by WASM policy');
    ex.hz_destroy(s2);

    // Session 3: WebSocket mode + hz_feed_ws_event
    const cfg3 = JSON.stringify({
        provider: 'openai-responses',
        model: 'gpt-6-astra',
        api_base: 'http://127.0.0.1:9999/v1',
        stream: true,
        ws_mode: 'on',
    });
    const s3 = withBytes(cfg3, (p, n) => ex.hz_create(p, n));
    assert(s3 !== 0);
    assert.strictEqual(withBytes('ws hi', (p, n) => ex.hz_submit(s3, p, n)), 0);
    let wsDone = false;
    for (let i = 0; i < 20; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s3, p, cap)));
        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s3), 0);
        } else if (act.action === 'http_request') {
            assert.strictEqual(act.use_ws, true);
            assert(typeof act.ws_create_frame === 'string' && act.ws_create_frame.includes('response.create'));
            const events = [
                { type: 'response.created', response: { id: 'w1', status: 'in_progress' } },
                {
                    type: 'response.output_item.done',
                    output_index: 0,
                    item: { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'wasm ws ok' }] },
                },
                {
                    type: 'response.completed',
                    response: { id: 'w1', status: 'completed', model: 'gpt-6-astra', output: [], usage: { input_tokens: 12, output_tokens: 3 } },
                },
            ];
            for (const ev of events) {
                assert.strictEqual(withBytes(JSON.stringify(ev), (p, n) => ex.hz_feed_ws_event(s3, p, n)), 0);
            }
        } else if (act.action === 'done') {
            assert.strictEqual(act.summary, 'wasm ws ok');
            wsDone = true;
            break;
        }
    }
    assert(wsDone, 'WASM WS session did not finish');
    assert.strictEqual(ex.hz_take_ws_frame(s3, 0, 0), 0);
    ex.hz_destroy(s3);

    // Session 4: proactive compaction via hz_trigger_compaction(force=1)
    const cfg4 = JSON.stringify({
        provider: 'openai-responses',
        model: 'gpt-6-astra',
        stream: false,
        compaction: { enabled: false, keep_recent_tokens: 5 },
    });
    const s4 = withBytes(cfg4, (p, n) => ex.hz_create(p, n));
    assert(s4 !== 0);
    assert.strictEqual(withBytes('next', (p, n) => ex.hz_submit(s4, p, n)), 0);
    const s4First = JSON.parse(readSized((p, cap) => ex.hz_step(s4, p, cap)));
    assert.strictEqual(s4First.action, 'check_transcript_edit');
    const bigTr = JSON.stringify({
        items: [
            { type: 'message', role: 'user', content: [{ type: 'input_text', text: 'a'.repeat(320) }] },
            { type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'b'.repeat(200) }] },
        ],
    });
    assert.strictEqual(withBytes(bigTr, (p, n) => ex.hz_feed_transcript_disk(s4, p, n)), 0);
    assert.strictEqual(ex.hz_trigger_compaction(s4, 0), 0);
    assert.strictEqual(ex.hz_trigger_compaction(s4, 1), 1);
    assert.strictEqual(ex.hz_trigger_compaction(s4, 1), 0);
    let sawCompReq = false;
    for (let i = 0; i < 10; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s4, p, cap)));
        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s4), 0);
        } else if (act.action === 'http_request') {
            assert.strictEqual(act.is_compaction, true);
            sawCompReq = true;
            break;
        }
    }
    assert(sawCompReq, 'WASM session 4 did not emit compaction http_request');
    ex.hz_destroy(s4);

    // Session 5: streaming SSE (hz_feed_sse_chunk + hz_feed_sse_eof) + hz_drain_events + hz_drain_journal
    const cfg5 = JSON.stringify({
        provider: 'openai-responses',
        model: 'gpt-6.2-sol',
        stream: true,
        ws_mode: 'off',
        now_ms: 1000,
    });
    const s5 = withBytes(cfg5, (p, n) => ex.hz_create(p, n));
    assert(s5 !== 0, 'hz_create(cfg5) failed');
    assert.strictEqual(ex.hz_drain_events(s5, 0, 0), 0);
    assert.strictEqual(ex.hz_drain_journal(s5, 0, 0), 0);
    assert.strictEqual(withBytes('stream hello', (p, n) => ex.hz_submit(s5, p, n)), 0);

    let streamDeltas = [];
    let s5Done = false;
    for (let i = 0; i < 25; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s5, p, cap)));
        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s5), 0);
        } else if (act.action === 'http_request') {
            // Drain pre-SSE model_call event first
            const preEvents = JSON.parse(readSized((p, cap) => ex.hz_drain_events(s5, p, cap)));
            assert(Array.isArray(preEvents) && preEvents.some((e) => e.kind === 'model_call'));
            assert.strictEqual(ex.hz_drain_events(s5, 0, 0), 0);

            // Feed incremental SSE text deltas -> immediately drain via (0, 0) probe
            const sseDeltas =
                'data: {"type":"response.output_text.delta","delta":"Hel"}\n\n' +
                'data: {"type":"response.output_text.delta","delta":"lo!"}\n\n';
            assert.strictEqual(withBytes(sseDeltas, (p, n) => ex.hz_feed_sse_chunk(s5, p, n)), 0);

            const evProbe = ex.hz_drain_events(s5, 0, 0);
            assert(evProbe < 0, `expected negative size probe from hz_drain_events, got ${evProbe}`);
            const tinyPtr = ex.hz_alloc(4);
            assert(tinyPtr !== 0);
            try {
                assert.strictEqual(ex.hz_drain_events(s5, tinyPtr, 4), evProbe);
            } finally {
                ex.hz_free(tinyPtr, 4);
            }
            const evJson = readSized((p, cap) => ex.hz_drain_events(s5, p, cap));
            const drainedEvs = JSON.parse(evJson);
            assert(Array.isArray(drainedEvs) && drainedEvs.length === 2);
            assert.strictEqual(drainedEvs[0].kind, 'stream_text_delta');
            assert.strictEqual(drainedEvs[0].text, 'Hel');
            assert.strictEqual(drainedEvs[1].kind, 'stream_text_delta');
            assert.strictEqual(drainedEvs[1].text, 'lo!');
            streamDeltas = drainedEvs.map((e) => e.text);
            assert.strictEqual(ex.hz_drain_events(s5, 0, 0), 0);

            // Finish SSE stream + EOF
            const sseDone =
                'data: {"type":"response.output_item.done","output_index":0,"item":{"type":"message","id":"m1","role":"assistant","content":[{"type":"output_text","text":"Hello!"}]}}\n\n' +
                'data: {"type":"response.completed","response":{"id":"r1","status":"completed","model":"gpt-6.2-sol","output":[],"usage":{"input_tokens":30,"output_tokens":4}}}\n\n';
            assert.strictEqual(withBytes(sseDone, (p, n) => ex.hz_feed_sse_chunk(s5, p, n)), 0);
            assert.strictEqual(ex.hz_feed_sse_eof(s5), 0);
        } else if (act.action === 'done') {
            assert.strictEqual(act.summary, 'Hello!');
            s5Done = true;
            break;
        }
    }
    assert(s5Done, 'WASM session 5 did not finish');

    const jProbe = ex.hz_drain_journal(s5, 0, 0);
    assert(jProbe < 0, `expected negative size probe from hz_drain_journal, got ${jProbe}`);
    const jTinyPtr = ex.hz_alloc(4);
    assert(jTinyPtr !== 0);
    try {
        assert.strictEqual(ex.hz_drain_journal(s5, jTinyPtr, 4), jProbe);
    } finally {
        ex.hz_free(jTinyPtr, 4);
    }
    const journalRaw = readSized((p, cap) => ex.hz_drain_journal(s5, p, cap));
    assert(journalRaw.endsWith('\n'), 'journal NDJSON must end with newline');
    const journalEntries = journalRaw.trimEnd().split('\n').map((l) => JSON.parse(l));
    const jKinds = new Set(journalEntries.map((e) => e.kind));
    assert(jKinds.has('user') && jKinds.has('model_call') && jKinds.has('finish'),
        `missing expected journal kinds: ${Array.from(jKinds)}`);
    assert.strictEqual(ex.hz_drain_journal(s5, 0, 0), 0);
    ex.hz_destroy(s5);

    console.log(JSON.stringify({
        version,
        wasm_bytes: bytes.length,
        transcript_items: transcript.items.length,
        meta1_status: meta1.status,
        meta2_status: meta2.status,
        stream_deltas: streamDeltas,
        journal_lines: journalEntries.length,
    }));
}

main().catch((err) => {
    console.error(err);
    process.exit(1);
});
"""


def find_cc() -> str:
    cc = os.environ.get("CC") or shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
    if not cc:
        raise RuntimeError("No C compiler (cc/clang/gcc) found on PATH")
    return cc


def test_c_consumer() -> None:
    if not SHARED_LIB.exists():
        raise FileNotFoundError(
            f"Missing {SHARED_LIB}; run `zig build clib -Doptimize=ReleaseSmall` first"
        )
    cc = find_cc()
    with tempfile.TemporaryDirectory(prefix="handz_c_smoke_") as td:
        src = pathlib.Path(td) / "smoke.c"
        exe = pathlib.Path(td) / "smoke"
        src.write_text(C_TEST_SOURCE, encoding="utf-8")

        compile_cmd = [
            cc,
            "-std=c11",
            "-Wall",
            "-Wextra",
            "-Wpedantic",
            "-Werror",
            f"-I{INCLUDE_DIR}",
            str(src),
            f"-L{LIB_DIR}",
            f"-Wl,-rpath,{LIB_DIR}",
            "-lhandz",
            "-o",
            str(exe),
        ]
        comp = subprocess.run(compile_cmd, capture_output=True, text=True)
        if comp.returncode != 0:
            raise RuntimeError(
                f"C compile failed ({comp.returncode}):\nCMD: {' '.join(compile_cmd)}\n"
                f"STDOUT:\n{comp.stdout}\nSTDERR:\n{comp.stderr}"
            )

        res = subprocess.run([str(exe)], capture_output=True, text=True, timeout=30)
        if res.returncode != 0:
            raise RuntimeError(
                f"C smoke executable failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )

        payload = json.loads(res.stdout.strip())
        assert payload["version"] == "0.0.1", f"unexpected C ABI version: {payload['version']!r}"
        assert isinstance(payload["transcript"].get("items"), list), "invalid transcript JSON"
        assert payload["meta1"]["status"] == "done", f"unexpected meta1: {payload['meta1']}"
        assert payload["meta1"]["model_calls"] == 2
        assert payload["meta1"]["bash_calls"] == 1
        assert payload["meta2"]["status"] == "stopped_max_turns"
        assert payload["meta2"]["finish_summary"] == "halted by C policy"
        assert [e["text"] for e in payload["stream_events"] if e.get("kind") == "stream_text_delta"] == ["Hel", "lo!"]
        assert payload["journal_ok"] is True
        print(
            f"[PASS] C ABI consumer ({SHARED_LIB.name}, version={payload['version']}, "
            f"transcript_items={len(payload['transcript']['items'])})"
        )


def test_wasm_node_consumer() -> None:
    if not WASM_PATH.exists():
        raise FileNotFoundError(
            f"Missing {WASM_PATH}; run `zig build wasm -Doptimize=ReleaseSmall` first"
        )
    node = shutil.which("node")
    if not node:
        raise RuntimeError("node not found on PATH")

    with tempfile.TemporaryDirectory(prefix="handz_wasm_smoke_") as td:
        script = pathlib.Path(td) / "smoke.js"
        script.write_text(NODE_WASM_SCRIPT, encoding="utf-8")
        res = subprocess.run(
            [node, str(script), str(WASM_PATH)],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if res.returncode != 0:
            raise RuntimeError(
                f"Node WASM smoke failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )
        summary = json.loads(res.stdout.strip())
        assert summary["version"] == "0.0.1", f"unexpected WASM version: {summary['version']!r}"
        assert summary["meta1_status"] == "done"
        assert summary["meta2_status"] == "stopped_max_cost"
        assert summary["stream_deltas"] == ["Hel", "lo!"]
        assert summary["journal_lines"] >= 3
        kib = summary["wasm_bytes"] / 1024.0
        print(
            f"[PASS] WASM32-freestanding Node consumer ({WASM_PATH.name}, "
            f"{summary['wasm_bytes']} bytes / {kib:.1f} KiB, version={summary['version']})"
        )


def test_wasi_wasmtime() -> None:
    if not WASI_PATH.exists():
        raise FileNotFoundError(
            f"Missing {WASI_PATH}; run `zig build wasi -Doptimize=ReleaseSmall` first"
        )
    wasmtime = shutil.which("wasmtime")
    if not wasmtime:
        print(f"[SKIP] wasmtime not installed; skipped {WASI_PATH.name} instantiation check")
        return

    res = subprocess.run(
        [wasmtime, "run", "--invoke", "hz_version_len", str(WASI_PATH)],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res.returncode != 0:
        raise RuntimeError(
            f"wasmtime invoke hz_version_len failed ({res.returncode}):\n"
            f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    vlen = int(res.stdout.strip())
    assert vlen == len("0.0.1"), f"unexpected hz_version_len from wasmtime: {vlen}"

    res2 = subprocess.run(
        [wasmtime, "run", "--invoke", "hz_create", str(WASI_PATH), "0", "0"],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res2.returncode != 0:
        raise RuntimeError(
            f"wasmtime invoke hz_create failed ({res2.returncode}):\n"
            f"STDOUT:\n{res2.stdout}\nSTDERR:\n{res2.stderr}"
        )
    handle = int(res2.stdout.strip())
    assert handle > 0, f"expected non-zero session pointer from wasmtime hz_create, got {handle}"
    kib = WASI_PATH.stat().st_size / 1024.0
    print(
        f"[PASS] WASM32-WASI wasmtime instantiation ({WASI_PATH.name}, "
        f"{WASI_PATH.stat().st_size} bytes / {kib:.1f} KiB, hz_version_len={vlen}, handle={handle})"
    )


def main() -> int:
    test_c_consumer()
    test_wasm_node_consumer()
    test_wasi_wasmtime()
    print("ALL ABI SMOKE TESTS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
