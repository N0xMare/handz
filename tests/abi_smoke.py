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
import re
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


def read_zon_version() -> str:
    zon_text = (ROOT / "build.zig.zon").read_text(encoding="utf-8")
    m = re.search(r'\.version\s*=\s*"([^"]+)"', zon_text)
    if not m:
        raise RuntimeError(f"Could not parse .version from {ROOT / 'build.zig.zon'}")
    return m.group(1)


EXPECTED_VERSION = read_zon_version()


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

int main(int argc, char** argv) {
    CHECK(argc >= 2 && argv[1] != NULL && argv[1][0] != '\0', "expected version argument");
    const char* expected_ver = argv[1];
    size_t expected_vlen = strlen(expected_ver);

    /* Version & allocator sanity */
    size_t vlen = hz_version_len();
    const char* vptr = hz_version_ptr();
    CHECK(vlen == expected_vlen && vptr != NULL && memcmp(vptr, expected_ver, expected_vlen) == 0,
          "version must match build.zig.zon");
    void* mem = hz_alloc(64);
    CHECK(mem != NULL, "hz_alloc(64) must succeed");
    memset(mem, 0x42, 64);
    hz_free(mem, 64);
    hz_free(NULL, 0);

    /* Null handle safety */
    CHECK(hz_step(NULL, NULL, 0) == -1, "hz_step(NULL) must return -1");
    CHECK(hz_feed_transcript_unchanged(NULL) == -1, "hz_feed_transcript_unchanged(NULL) == -1");
    CHECK(hz_mark_saved(NULL, NULL, 0, true) == -1, "hz_mark_saved(NULL) == -1");
    CHECK(hz_apply_turn_overrides(NULL, "{}", 2) == -1, "hz_apply_turn_overrides(NULL) == -1");
    CHECK(hz_inject_note(NULL, "hi", 2) == -1, "hz_inject_note(NULL) == -1");
    CHECK(hz_trigger_compaction(NULL, 1) == -1, "hz_trigger_compaction(NULL) == -1");
    CHECK(hz_stop_with(NULL, "done", 4, NULL, 0) == -1, "hz_stop_with(NULL) == -1");
    CHECK(hz_feed_ws_event(NULL, "{}", 2) == -1, "hz_feed_ws_event(NULL) == -1");
    CHECK(hz_feed_ws_handshake_error(NULL, 426, NULL, 0, (uint64_t)1000) == -1,
          "hz_feed_ws_handshake_error(NULL) == -1");
    CHECK(hz_take_ws_frame(NULL, NULL, 0) == -1, "hz_take_ws_frame(NULL) == -1");
    CHECK(hz_feed_auth_refreshed(NULL, NULL, 0, NULL, 0) == -1, "hz_feed_auth_refreshed(NULL) == -1");
    CHECK(hz_feed_auth_error(NULL, NULL, 0) == -1, "hz_feed_auth_error(NULL) == -1");
    CHECK(hz_feed_auth_error_ex(NULL, NULL, 0, false, (uint64_t)1000) == -1,
          "hz_feed_auth_error_ex(NULL) == -1");
    CHECK(hz_drain_events(NULL, NULL, 0) == -1, "hz_drain_events(NULL) == -1");
    CHECK(hz_drain_journal(NULL, NULL, 0) == -1, "hz_drain_journal(NULL) == -1");
    CHECK(hz_feed_tool_output(NULL, NULL, 0, NULL, 0, false, 0) == -1,
          "hz_feed_tool_output(NULL) == -1");
    CHECK(hz_begin_tool_batch(NULL, 4, NULL, 0) == -1, "hz_begin_tool_batch(NULL) == -1");
    {
        const char* bad_cfg = "{\"provider\":\"not_a_provider\"}";
        CHECK(hz_create(bad_cfg, strlen(bad_cfg)) == NULL, "unknown provider must fail closed");
        const char* bad_tools = "{\"tools\":[{\"name\":\"bad.tool\"}]}";
        CHECK(hz_create(bad_tools, strlen(bad_tools)) == NULL, "invalid tool name must fail closed");
    }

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

    /* Session 6: persist + hz_mark_saved + hz_feed_transcript_disk (no duplication + HTTP 400 rollback) */
    const char* cfg6 =
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\","
        "\"stream\":false,\"ws_mode\":\"off\",\"now_ms\":2000}";
    hz_session_t* s6 = hz_create(cfg6, strlen(cfg6));
    CHECK(s6 != NULL, "hz_create(cfg6) failed");
    CHECK(hz_mark_saved(s6, NULL, 4, true) == -1, "hz_mark_saved(NULL, nonzero) must return -1");
    CHECK(hz_submit(s6, "persist once", 12) == 0, "hz_submit(s6 turn 1) failed");

    char* s6_disk = NULL;
    int s6_t1_done = 0;
    for (int i = 0; i < 24; ++i) {
        char* act = step_alloc(s6, NULL);
        CHECK(act != NULL, "s6 t1 step_alloc failed");
        if (strstr(act, "\"action\":\"persist\"") != NULL) {
            bool save_good = strstr(act, "\"save_last_good\":true") != NULL;
            char* tr = get_transcript_alloc(s6);
            CHECK(tr != NULL, "s6 t1 get_transcript_alloc failed");
            CHECK(hz_mark_saved(s6, (const uint8_t*)tr, strlen(tr), save_good) == 0,
                  "s6 t1 hz_mark_saved failed");
            free(s6_disk);
            s6_disk = tr;
        } else if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            if (s6_disk != NULL) {
                int32_t before_probe = hz_get_transcript(s6, NULL, 0);
                CHECK(before_probe < 0, "s6 t1 before_probe failed");
                CHECK(hz_feed_transcript_disk(s6, s6_disk, strlen(s6_disk)) == 0,
                      "s6 t1 hz_feed_transcript_disk failed");
                int32_t after_probe = hz_get_transcript(s6, NULL, 0);
                CHECK(after_probe == before_probe,
                      "s6 t1 feeding saved disk transcript duplicated items");
            } else {
                CHECK(hz_feed_transcript_unchanged(s6) == 0, "s6 t1 unchanged failed");
            }
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            const char* r1 =
                "{\"id\":\"r6_1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\","
                "\"output\":[{\"type\":\"message\",\"role\":\"assistant\","
                "\"content\":[{\"type\":\"output_text\",\"text\":\"reply one\"}]}],"
                "\"usage\":{\"input_tokens\":20,\"output_tokens\":4}}";
            CHECK(hz_feed_http_response(s6, 200, NULL, 0, r1, strlen(r1)) == 0, "s6 t1 resp failed");
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"summary\":\"reply one\"") != NULL, "s6 t1 unexpected summary");
            s6_t1_done = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(s6_t1_done == 1 && s6_disk != NULL, "s6 turn 1 did not complete");
    /* Verify "persist once" appears exactly once in saved transcript */
    {
        const char* first_occ = strstr(s6_disk, "persist once");
        CHECK(first_occ != NULL, "s6_disk missing persist once");
        CHECK(strstr(first_occ + 12, "persist once") == NULL, "s6_disk duplicated persist once");
    }

    /* Turn 2: feed a corrupted disk edit -> HTTP 400 -> verify rollback to last_good saved by hz_mark_saved */
    CHECK(hz_submit(s6, "turn two", 8) == 0, "hz_submit(s6 turn 2) failed");
    int s6_injected_bad = 0;
    int s6_t2_http = 0;
    int s6_t2_done = 0;
    for (int i = 0; i < 32; ++i) {
        char* act = step_alloc(s6, NULL);
        CHECK(act != NULL, "s6 t2 step_alloc failed");
        if (strstr(act, "\"action\":\"persist\"") != NULL) {
            bool save_good = strstr(act, "\"save_last_good\":true") != NULL;
            char* tr = get_transcript_alloc(s6);
            CHECK(tr != NULL, "s6 t2 get_transcript_alloc failed");
            CHECK(hz_mark_saved(s6, (const uint8_t*)tr, strlen(tr), save_good) == 0,
                  "s6 t2 hz_mark_saved failed");
            free(s6_disk);
            s6_disk = tr;
        } else if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            if (!s6_injected_bad && strstr(act, "\"when\":\"before the call\"") != NULL) {
                const char* bad_disk =
                    "{\"items\":[{\"type\":\"message\",\"role\":\"user\","
                    "\"content\":[{\"type\":\"input_text\",\"text\":\"CORRUPT_EDIT_MARKER\"}]}]}";
                CHECK(hz_feed_transcript_disk(s6, bad_disk, strlen(bad_disk)) == 0,
                      "s6 t2 feed bad_disk failed");
                s6_injected_bad = 1;
            } else {
                CHECK(hz_feed_transcript_disk(s6, s6_disk, strlen(s6_disk)) == 0,
                      "s6 t2 feed saved disk failed");
            }
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            s6_t2_http++;
            if (s6_t2_http == 1) {
                CHECK(strstr(act, "CORRUPT_EDIT_MARKER") != NULL,
                      "s6 t2 first request should carry edited transcript");
                const char* e400 = "{\"error\":{\"message\":\"invalid message format\"}}";
                CHECK(hz_feed_http_response(s6, 400, NULL, 0, e400, strlen(e400)) == 0,
                      "s6 t2 feed 400 failed");
            } else {
                CHECK(strstr(act, "CORRUPT_EDIT_MARKER") == NULL,
                      "s6 t2 rolled-back request must not contain CORRUPT_EDIT_MARKER");
                CHECK(strstr(act, "the last accepted transcript was restored") != NULL,
                      "s6 t2 rolled-back request missing restore note");
                CHECK(strstr(act, "reply one") != NULL,
                      "s6 t2 rolled-back request missing last_good reply one");
                const char* r2 =
                    "{\"id\":\"r6_2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\","
                    "\"output\":[{\"type\":\"message\",\"role\":\"assistant\","
                    "\"content\":[{\"type\":\"output_text\",\"text\":\"recovered after rollback\"}]}],"
                    "\"usage\":{\"input_tokens\":30,\"output_tokens\":5}}";
                CHECK(hz_feed_http_response(s6, 200, NULL, 0, r2, strlen(r2)) == 0,
                      "s6 t2 recovery resp failed");
            }
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"status\":\"done\"") != NULL, "s6 t2 expected status=done");
            CHECK(strstr(act, "\"summary\":\"recovered after rollback\"") != NULL,
                  "s6 t2 unexpected recovery summary");
            s6_t2_done = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(s6_t2_done == 1 && s6_t2_http == 2, "s6 rollback flow did not complete cleanly");

    /* Session 7: Anthropic Messages provider smoke (tool_use + final text) */
    const char* cfg7 =
        "{\"provider\":\"anthropic\",\"model\":\"claude-opus-4-6\","
        "\"stream\":false,\"now_ms\":3000}";
    hz_session_t* s7 = hz_create(cfg7, strlen(cfg7));
    CHECK(s7 != NULL, "hz_create(cfg7 anthropic) failed");
    CHECK(hz_submit(s7, "run anth tool", 13) == 0, "hz_submit(s7) failed");
    int s7_http = 0;
    int s7_tool = 0;
    int s7_done = 0;
    for (int i = 0; i < 24; ++i) {
        char* act = step_alloc(s7, NULL);
        CHECK(act != NULL, "s7 step_alloc failed");
        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s7) == 0, "s7 unchanged failed");
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            s7_http++;
            CHECK(strstr(act, "/messages") != NULL, "s7 expected /messages URL");
            if (s7_http == 1) {
                const char* ar1 =
                    "{\"id\":\"msg_a1\",\"type\":\"message\",\"role\":\"assistant\","
                    "\"model\":\"claude-opus-4-6\",\"stop_reason\":\"tool_use\","
                    "\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_c_1\",\"name\":\"bash\","
                    "\"input\":{\"command\":\"echo anth\"}}],"
                    "\"usage\":{\"input_tokens\":50,\"output_tokens\":12}}";
                CHECK(hz_feed_http_response(s7, 200, NULL, 0, ar1, strlen(ar1)) == 0, "s7 ar1 failed");
            } else {
                CHECK(strstr(act, "anth\\\\n[exit 0") != NULL, "s7 missing tool output");
                const char* ar2 =
                    "{\"id\":\"msg_a2\",\"type\":\"message\",\"role\":\"assistant\","
                    "\"model\":\"claude-opus-4-6\",\"stop_reason\":\"end_turn\","
                    "\"content\":[{\"type\":\"text\",\"text\":\"anthropic c ok\"}],"
                    "\"usage\":{\"input_tokens\":75,\"output_tokens\":7}}";
                CHECK(hz_feed_http_response(s7, 200, NULL, 0, ar2, strlen(ar2)) == 0, "s7 ar2 failed");
            }
        } else if (strstr(act, "\"action\":\"tool_exec\"") != NULL) {
            s7_tool++;
            CHECK(strstr(act, "\"call_id\":\"toolu_c_1\"") != NULL, "s7 wrong call_id");
            CHECK(hz_feed_tool_result(s7, "toolu_c_1", 9, "anth\n", 5, 0, 0) == 0,
                  "s7 tool_result failed");
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"summary\":\"anthropic c ok\"") != NULL, "s7 wrong summary");
            s7_done = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(s7_done == 1 && s7_http == 2 && s7_tool == 1, "s7 anthropic smoke failed");

    /* Session 8: OpenAI Chat Completions provider smoke (tool_calls + final text) */
    const char* cfg8 =
        "{\"provider\":\"openai-chat\",\"model\":\"qwen4\","
        "\"api_base\":\"http://127.0.0.1:9999/v1\",\"stream\":false,\"now_ms\":4000}";
    hz_session_t* s8 = hz_create(cfg8, strlen(cfg8));
    CHECK(s8 != NULL, "hz_create(cfg8 chat) failed");
    CHECK(hz_submit(s8, "run chat tool", 13) == 0, "hz_submit(s8) failed");
    int s8_http = 0;
    int s8_tool = 0;
    int s8_done = 0;
    for (int i = 0; i < 24; ++i) {
        char* act = step_alloc(s8, NULL);
        CHECK(act != NULL, "s8 step_alloc failed");
        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s8) == 0, "s8 unchanged failed");
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            s8_http++;
            CHECK(strstr(act, "/chat/completions") != NULL, "s8 expected /chat/completions URL");
            if (s8_http == 1) {
                const char* cr1 =
                    "{\"model\":\"qwen4\",\"usage\":{\"prompt_tokens\":40,\"completion_tokens\":10},"
                    "\"choices\":[{\"index\":0,\"finish_reason\":\"tool_calls\","
                    "\"message\":{\"role\":\"assistant\",\"content\":null,"
                    "\"tool_calls\":[{\"id\":\"call_chat_c1\",\"type\":\"function\","
                    "\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo chat\\\"}\"}}]}}]}";
                CHECK(hz_feed_http_response(s8, 200, NULL, 0, cr1, strlen(cr1)) == 0, "s8 cr1 failed");
            } else {
                CHECK(strstr(act, "chat\\\\n[exit 0") != NULL, "s8 missing tool output");
                const char* cr2 =
                    "{\"model\":\"qwen4\",\"usage\":{\"prompt_tokens\":60,\"completion_tokens\":6},"
                    "\"choices\":[{\"index\":0,\"finish_reason\":\"stop\","
                    "\"message\":{\"role\":\"assistant\",\"content\":\"chat c ok\"}}]}";
                CHECK(hz_feed_http_response(s8, 200, NULL, 0, cr2, strlen(cr2)) == 0, "s8 cr2 failed");
            }
        } else if (strstr(act, "\"action\":\"tool_exec\"") != NULL) {
            s8_tool++;
            CHECK(strstr(act, "\"call_id\":\"call_chat_c1\"") != NULL, "s8 wrong call_id");
            CHECK(hz_feed_tool_result(s8, "call_chat_c1", 12, "chat\n", 5, 0, 0) == 0,
                  "s8 tool_result failed");
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"summary\":\"chat c ok\"") != NULL, "s8 wrong summary");
            s8_done = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(s8_done == 1 && s8_http == 2 && s8_tool == 1, "s8 chat smoke failed");

    /* Session 9: hz_feed_ws_handshake_error (426 -> HTTP fallback) & hz_feed_auth_error_ex (transient sleep) */
    const char* cfg9 =
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6.2-sol\","
        "\"stream\":true,\"ws_mode\":\"on\",\"auth_kind\":\"chatgpt\","
        "\"token\":\"tok_old\",\"retry_delay_base_ms\":1,\"now_ms\":5000}";
    hz_session_t* s9 = hz_create(cfg9, strlen(cfg9));
    CHECK(s9 != NULL, "hz_create(cfg9) failed");
    CHECK(hz_submit(s9, "ws+auth", 7) == 0, "hz_submit(s9) failed");
    int s9_saw_ws = 0;
    int s9_saw_http_fb = 0;
    int s9_auth_prompts = 0;
    int s9_saw_sleep = 0;
    for (int i = 0; i < 24; ++i) {
        char* act = step_alloc(s9, NULL);
        CHECK(act != NULL, "s9 step_alloc failed");
        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s9) == 0, "s9 unchanged failed");
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            if (!s9_saw_ws) {
                CHECK(strstr(act, "\"use_ws\":true") != NULL, "s9 expected initial WS request");
                s9_saw_ws = 1;
                const char* refuse = "upgrade refused";
                CHECK(hz_feed_ws_handshake_error(s9, 426, (const uint8_t*)refuse, strlen(refuse), (uint64_t)5100) == 0,
                      "s9 hz_feed_ws_handshake_error failed");
            } else {
                CHECK(strstr(act, "\"use_ws\":false") != NULL, "s9 expected HTTP fallback after 426");
                s9_saw_http_fb = 1;
                const char* e401 = "{\"error\":{\"message\":\"expired\"}}";
                CHECK(hz_feed_http_response(s9, 401, NULL, 0, e401, strlen(e401)) == 0, "s9 401 failed");
            }
        } else if (strstr(act, "\"action\":\"need_auth_refresh\"") != NULL) {
            s9_auth_prompts++;
            if (s9_auth_prompts == 1) {
                const char* msg = "transient refresh timeout";
                CHECK(hz_feed_auth_error_ex(s9, (const uint8_t*)msg, strlen(msg), false, (uint64_t)5200) == 0,
                      "s9 hz_feed_auth_error_ex(need_login=false) failed");
            } else {
                free(act);
                break;
            }
        } else if (strstr(act, "\"action\":\"sleep\"") != NULL) {
            s9_saw_sleep = 1;
            CHECK(hz_feed_sleep_done(s9) == 0, "s9 sleep_done failed");
        }
        free(act);
    }
    CHECK(s9_saw_ws == 1 && s9_saw_http_fb == 1 && s9_saw_sleep == 1 && s9_auth_prompts == 2,
          "s9 ws handshake fallback + transient auth retry failed");

    /* Session 10: Custom non-bash tools + system_prompt + hz_begin_tool_batch + hz_feed_tool_output (is_error=false/true) */
    const char* cfg10 =
        "{\"provider\":\"anthropic\",\"model\":\"claude-opus-5-5\",\"stream\":false,\"now_ms\":6000,"
        "\"system_prompt\":\"Custom C tools prompt.\","
        "\"tools\":["
        "{\"name\":\"get_weather\",\"description\":\"Weather\",\"parameters\":{\"type\":\"object\",\"properties\":{\"city\":{\"type\":\"string\"}}}},"
        "{\"name\":\"lookup_db\",\"description\":\"DB\",\"parameters\":{\"type\":\"object\",\"properties\":{\"id\":{\"type\":\"integer\"}}}}"
        "]}";
    hz_session_t* s10 = hz_create(cfg10, strlen(cfg10));
    CHECK(s10 != NULL, "hz_create(cfg10 custom tools) failed");
    CHECK(hz_begin_tool_batch(s10, 4, NULL, 0) == 0, "s10 idle hz_begin_tool_batch must be 0");
    CHECK(hz_submit(s10, "weather and db", 14) == 0, "hz_submit(s10) failed");
    int s10_http = 0;
    int s10_batch = 0;
    int s10_done = 0;
    for (int i = 0; i < 24; ++i) {
        char* act = step_alloc(s10, NULL);
        CHECK(act != NULL, "s10 step_alloc failed");
        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s10) == 0, "s10 unchanged failed");
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            s10_http++;
            if (s10_http == 1) {
                CHECK(strstr(act, "Custom C tools prompt.") != NULL, "s10 missing system_prompt");
                CHECK(strstr(act, "get_weather") != NULL && strstr(act, "lookup_db") != NULL,
                      "s10 missing custom tools on wire");
                const char* r1 =
                    "{\"id\":\"m10_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\","
                    "\"stop_reason\":\"tool_use\",\"content\":["
                    "{\"type\":\"tool_use\",\"id\":\"tu_c10_1\",\"name\":\"get_weather\",\"input\":{\"city\":\"Paris\"}},"
                    "{\"type\":\"tool_use\",\"id\":\"tu_c10_2\",\"name\":\"lookup_db\",\"input\":{\"id\":42}}"
                    "],\"usage\":{\"input_tokens\":50,\"output_tokens\":20}}";
                CHECK(hz_feed_http_response(s10, 200, NULL, 0, r1, strlen(r1)) == 0, "s10 r1 failed");
            } else {
                CHECK(strstr(act, "21C clear") != NULL, "s10 missing weather output");
                CHECK(strstr(act, "not found") != NULL, "s10 missing db error output");
                CHECK(strstr(act, "\\\"is_error\\\":true") != NULL, "s10 missing is_error:true on wire");
                const char* r2 =
                    "{\"id\":\"m10_2\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\","
                    "\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"custom c ok\"}],"
                    "\"usage\":{\"input_tokens\":90,\"output_tokens\":8}}";
                CHECK(hz_feed_http_response(s10, 200, NULL, 0, r2, strlen(r2)) == 0, "s10 r2 failed");
            }
        } else if (strstr(act, "\"action\":\"tool_exec\"") != NULL) {
            CHECK(strstr(act, "\"is_builtin_bash\":false") != NULL, "s10 expected is_builtin_bash=false");
            CHECK(strstr(act, "\"command\":") == NULL, "s10 custom tool_exec must omit command");
            int32_t bprobe = hz_begin_tool_batch(s10, 8, NULL, 0);
            CHECK(bprobe < 0, "s10 expected negative batch probe");
            size_t bneed = (size_t)(-bprobe);
            char* bbuf = (char*)malloc(bneed + 1);
            CHECK(bbuf != NULL, "s10 bbuf alloc failed");
            CHECK(hz_begin_tool_batch(s10, 8, bbuf, bneed) == (int32_t)bneed, "s10 batch read failed");
            bbuf[bneed] = '\0';
            CHECK(strstr(bbuf, "\"name\":\"get_weather\"") != NULL &&
                      strstr(bbuf, "\"name\":\"lookup_db\"") != NULL,
                  "s10 batch missing both custom tools");
            free(bbuf);
            s10_batch++;
            CHECK(hz_feed_tool_output(s10, "tu_c10_1", 8, "21C clear", 9, false, 6100) == 0,
                  "s10 feed tool 1 failed");
            CHECK(hz_feed_tool_output(s10, "tu_c10_2", 8, "not found", 9, true, 6200) == 0,
                  "s10 feed tool 2 failed");
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"summary\":\"custom c ok\"") != NULL, "s10 wrong summary");
            s10_done = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(s10_done == 1 && s10_http == 2 && s10_batch == 1, "s10 custom tools flow failed");
    char* meta10 = get_meta_alloc(s10);
    CHECK(meta10 != NULL && strstr(meta10, "\"bash_calls\": 0") != NULL &&
              strstr(meta10, "\"tool_calls\": 2") != NULL,
          "s10 meta must have tool_calls=2 and bash_calls=0");

    /* Session 11: Zero-tool mode on Anthropic with parallel_tool_calls=false omits tools & tool_choice */
    const char* cfg11 =
        "{\"provider\":\"anthropic\",\"model\":\"claude-opus-5-5\",\"stream\":false,"
        "\"parallel_tool_calls\":false,\"tools\":[],\"now_ms\":7000}";
    hz_session_t* s11 = hz_create(cfg11, strlen(cfg11));
    CHECK(s11 != NULL, "hz_create(cfg11 zero tools) failed");
    CHECK(hz_submit(s11, "plain text only", 15) == 0, "hz_submit(s11) failed");
    int s11_done = 0;
    for (int i = 0; i < 16; ++i) {
        char* act = step_alloc(s11, NULL);
        CHECK(act != NULL, "s11 step_alloc failed");
        if (strstr(act, "\"action\":\"check_transcript_edit\"") != NULL) {
            CHECK(hz_feed_transcript_unchanged(s11) == 0, "s11 unchanged failed");
        } else if (strstr(act, "\"action\":\"http_request\"") != NULL) {
            CHECK(strstr(act, "\\\"tools\\\":") == NULL, "s11 zero-tool Anthropic must omit tools");
            CHECK(strstr(act, "\\\"tool_choice\\\":") == NULL, "s11 zero-tool Anthropic must omit tool_choice");
            const char* r =
                "{\"id\":\"m11\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\","
                "\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"zero tools c ok\"}],"
                "\"usage\":{\"input_tokens\":20,\"output_tokens\":5}}";
            CHECK(hz_feed_http_response(s11, 200, NULL, 0, r, strlen(r)) == 0, "s11 resp failed");
        } else if (strstr(act, "\"action\":\"done\"") != NULL) {
            CHECK(strstr(act, "\"summary\":\"zero tools c ok\"") != NULL, "s11 wrong summary");
            s11_done = 1;
            free(act);
            break;
        }
        free(act);
    }
    CHECK(s11_done == 1, "s11 zero-tool flow failed");

    /* Emit JSON payload so Python harness also parses transcript, meta & streamed events */
    printf("{\"version\":\"%.*s\",\"transcript\":%s,\"meta1\":%s,\"meta2\":%s,"
           "\"stream_events\":%s,\"journal_ok\":true,\"mark_saved_rollback_ok\":true,"
           "\"anthropic_ok\":true,\"chat_ok\":true,\"ws_auth_ex_ok\":true,"
           "\"custom_tools_ok\":true,\"zero_tools_ok\":true}\n",
           (int)vlen, vptr, tr1, meta1, meta2, s5_delta_events);

    free(meta10);
    free(s6_disk);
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
    hz_destroy(s6);
    hz_destroy(s7);
    hz_destroy(s8);
    hz_destroy(s9);
    hz_destroy(s10);
    hz_destroy(s11);
    return 0;
}
"""


NODE_WASM_SCRIPT = r"""
const fs = require('fs');
const assert = require('assert');

const wasmPath = process.argv[2];
const expectedVersion = process.argv[3];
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
    assert.strictEqual(version, expectedVersion, `unexpected version: ${version}`);

    // Null handle checks
    assert.strictEqual(ex.hz_step(0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_transcript_unchanged(0), -1);
    assert.strictEqual(ex.hz_mark_saved(0, 0, 0, 1), -1);
    assert.strictEqual(ex.hz_trigger_compaction(0, 1), -1);
    assert.strictEqual(ex.hz_stop_with(0, 0, 0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_ws_handshake_error(0, 426, 0, 0, 1000n), -1);
    assert.strictEqual(ex.hz_take_ws_frame(0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_auth_refreshed(0, 0, 0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_auth_error(0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_auth_error_ex(0, 0, 0, 0, 1000n), -1);
    assert.strictEqual(ex.hz_drain_events(0, 0, 0), -1);
    assert.strictEqual(ex.hz_drain_journal(0, 0, 0), -1);
    assert.strictEqual(ex.hz_feed_tool_output(0, 0, 0, 0, 0, 0, 0n), -1);
    assert.strictEqual(ex.hz_begin_tool_batch(0, 4, 0, 0), -1);
    assert.strictEqual(withBytes(JSON.stringify({ provider: 'not_a_provider' }), (p, n) => ex.hz_create(p, n)), 0);
    assert.strictEqual(withBytes(JSON.stringify({ tools: [{ name: 'bad.tool' }] }), (p, n) => ex.hz_create(p, n)), 0);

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

    // Session 6: persist + hz_mark_saved + hz_feed_transcript_disk (no duplication + HTTP 400 rollback)
    const cfg6 = JSON.stringify({
        provider: 'openai-responses',
        model: 'gpt-6-astra',
        stream: false,
        ws_mode: 'off',
        now_ms: 2000,
    });
    const s6 = withBytes(cfg6, (p, n) => ex.hz_create(p, n));
    assert(s6 !== 0, 'hz_create(cfg6) failed');
    assert.strictEqual(ex.hz_mark_saved(s6, 0, 4, 1), -1);
    assert.strictEqual(withBytes('persist once', (p, n) => ex.hz_submit(s6, p, n)), 0);

    let s6Disk = null;
    let s6T1Done = false;
    for (let i = 0; i < 24; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s6, p, cap)));
        if (act.action === 'persist') {
            const tr = readSized((p, cap) => ex.hz_get_transcript(s6, p, cap));
            const saveGood = act.save_last_good ? 1 : 0;
            assert.strictEqual(withBytes(tr, (p, n) => ex.hz_mark_saved(s6, p, n, saveGood)), 0);
            s6Disk = tr;
        } else if (act.action === 'check_transcript_edit') {
            if (s6Disk !== null) {
                const trBefore = readSized((p, cap) => ex.hz_get_transcript(s6, p, cap));
                assert.strictEqual(withBytes(s6Disk, (p, n) => ex.hz_feed_transcript_disk(s6, p, n)), 0);
                const trAfter = readSized((p, cap) => ex.hz_get_transcript(s6, p, cap));
                assert.strictEqual(trAfter.length, trBefore.length, 'feeding saved disk transcript duplicated items');
            } else {
                assert.strictEqual(ex.hz_feed_transcript_unchanged(s6), 0);
            }
        } else if (act.action === 'http_request') {
            const resp = JSON.stringify({
                id: 'r6_1',
                status: 'completed',
                model: 'gpt-6-astra',
                output: [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'reply one' }] }],
                usage: { input_tokens: 20, output_tokens: 4 },
            });
            assert.strictEqual(withBytes(resp, (p, n) => ex.hz_feed_http_response(s6, 200, 0, 0, p, n)), 0);
        } else if (act.action === 'done') {
            assert.strictEqual(act.summary, 'reply one');
            s6T1Done = true;
            break;
        }
    }
    assert(s6T1Done && s6Disk !== null, 'WASM s6 turn 1 did not finish');
    const s6ParsedT1 = JSON.parse(s6Disk);
    const persistOnceCount = s6ParsedT1.items.filter((it) => JSON.stringify(it).includes('persist once')).length;
    assert.strictEqual(persistOnceCount, 1, `expected 'persist once' once after turn 1, got ${persistOnceCount}`);
    assert(s6ParsedT1.items.length >= 2 && s6ParsedT1.items.length <= 3,
        `expected 2-3 items after turn 1, got ${s6ParsedT1.items.length}`);

    // Turn 2: feed corrupted disk edit -> HTTP 400 -> verify rollback to last_good
    assert.strictEqual(withBytes('turn two', (p, n) => ex.hz_submit(s6, p, n)), 0);
    let s6InjectedBad = false;
    let s6T2Http = 0;
    let s6T2Done = false;
    for (let i = 0; i < 32; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s6, p, cap)));
        if (act.action === 'persist') {
            const tr = readSized((p, cap) => ex.hz_get_transcript(s6, p, cap));
            const saveGood = act.save_last_good ? 1 : 0;
            assert.strictEqual(withBytes(tr, (p, n) => ex.hz_mark_saved(s6, p, n, saveGood)), 0);
            s6Disk = tr;
        } else if (act.action === 'check_transcript_edit') {
            if (!s6InjectedBad && act.when === 'before the call') {
                const badDisk = JSON.stringify({
                    items: [{ type: 'message', role: 'user', content: [{ type: 'input_text', text: 'CORRUPT_EDIT_MARKER' }] }],
                });
                assert.strictEqual(withBytes(badDisk, (p, n) => ex.hz_feed_transcript_disk(s6, p, n)), 0);
                s6InjectedBad = true;
            } else {
                assert.strictEqual(withBytes(s6Disk, (p, n) => ex.hz_feed_transcript_disk(s6, p, n)), 0);
            }
        } else if (act.action === 'http_request') {
            s6T2Http++;
            if (s6T2Http === 1) {
                assert(act.body.includes('CORRUPT_EDIT_MARKER'), 'expected edited transcript on 1st call');
                const err400 = JSON.stringify({ error: { message: 'invalid message format' } });
                assert.strictEqual(withBytes(err400, (p, n) => ex.hz_feed_http_response(s6, 400, 0, 0, p, n)), 0);
            } else {
                assert(!act.body.includes('CORRUPT_EDIT_MARKER'), 'rolled-back call must not include bad edit');
                assert(act.body.includes('the last accepted transcript was restored'), 'missing restore note');
                assert(act.body.includes('reply one'), 'missing last_good item');
                const resp = JSON.stringify({
                    id: 'r6_2',
                    status: 'completed',
                    model: 'gpt-6-astra',
                    output: [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'recovered after rollback' }] }],
                    usage: { input_tokens: 30, output_tokens: 5 },
                });
                assert.strictEqual(withBytes(resp, (p, n) => ex.hz_feed_http_response(s6, 200, 0, 0, p, n)), 0);
            }
        } else if (act.action === 'done') {
            assert.strictEqual(act.status, 'done');
            assert.strictEqual(act.summary, 'recovered after rollback');
            s6T2Done = true;
            break;
        }
    }
    assert(s6T2Done && s6T2Http === 2, 'WASM s6 rollback did not complete');
    ex.hz_destroy(s6);

    // Session 7: Anthropic Messages provider smoke
    const cfg7 = JSON.stringify({
        provider: 'anthropic',
        model: 'claude-opus-4-6',
        stream: false,
        now_ms: 3000,
    });
    const s7 = withBytes(cfg7, (p, n) => ex.hz_create(p, n));
    assert(s7 !== 0, 'hz_create(cfg7 anthropic) failed');
    assert.strictEqual(withBytes('run anth tool', (p, n) => ex.hz_submit(s7, p, n)), 0);
    let s7Http = 0;
    let s7Tool = 0;
    let s7Done = false;
    for (let i = 0; i < 24; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s7, p, cap)));
        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s7), 0);
        } else if (act.action === 'http_request') {
            s7Http++;
            assert(act.url.includes('/messages'), `unexpected anthropic URL: ${act.url}`);
            if (s7Http === 1) {
                const ar1 = JSON.stringify({
                    id: 'msg_w1',
                    type: 'message',
                    role: 'assistant',
                    model: 'claude-opus-4-6',
                    stop_reason: 'tool_use',
                    content: [{ type: 'tool_use', id: 'toolu_w_1', name: 'bash', input: { command: 'echo anth' } }],
                    usage: { input_tokens: 50, output_tokens: 12 },
                });
                assert.strictEqual(withBytes(ar1, (p, n) => ex.hz_feed_http_response(s7, 200, 0, 0, p, n)), 0);
            } else {
                assert(act.body.includes('anth\\n[exit 0'), 'missing tool output in anthropic req 2');
                const ar2 = JSON.stringify({
                    id: 'msg_w2',
                    type: 'message',
                    role: 'assistant',
                    model: 'claude-opus-4-6',
                    stop_reason: 'end_turn',
                    content: [{ type: 'text', text: 'anthropic wasm ok' }],
                    usage: { input_tokens: 75, output_tokens: 7 },
                });
                assert.strictEqual(withBytes(ar2, (p, n) => ex.hz_feed_http_response(s7, 200, 0, 0, p, n)), 0);
            }
        } else if (act.action === 'tool_exec') {
            s7Tool++;
            assert.strictEqual(act.call_id, 'toolu_w_1');
            const rc = withBytes('toolu_w_1', (cp, cn) =>
                withBytes('anth\n', (op, on) => ex.hz_feed_tool_result(s7, cp, cn, op, on, 0, 0))
            );
            assert.strictEqual(rc, 0);
        } else if (act.action === 'done') {
            assert.strictEqual(act.summary, 'anthropic wasm ok');
            s7Done = true;
            break;
        }
    }
    assert(s7Done && s7Http === 2 && s7Tool === 1, 'WASM anthropic smoke failed');
    ex.hz_destroy(s7);

    // Session 8: OpenAI Chat Completions provider smoke
    const cfg8 = JSON.stringify({
        provider: 'openai-chat',
        model: 'qwen4',
        api_base: 'http://127.0.0.1:9999/v1',
        stream: false,
        now_ms: 4000,
    });
    const s8 = withBytes(cfg8, (p, n) => ex.hz_create(p, n));
    assert(s8 !== 0, 'hz_create(cfg8 chat) failed');
    assert.strictEqual(withBytes('run chat tool', (p, n) => ex.hz_submit(s8, p, n)), 0);
    let s8Http = 0;
    let s8Tool = 0;
    let s8Done = false;
    for (let i = 0; i < 24; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s8, p, cap)));
        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s8), 0);
        } else if (act.action === 'http_request') {
            s8Http++;
            assert(act.url.includes('/chat/completions'), `unexpected chat URL: ${act.url}`);
            if (s8Http === 1) {
                const cr1 = JSON.stringify({
                    model: 'qwen4',
                    usage: { prompt_tokens: 40, completion_tokens: 10 },
                    choices: [{
                        index: 0,
                        finish_reason: 'tool_calls',
                        message: {
                            role: 'assistant',
                            content: null,
                            tool_calls: [{
                                id: 'call_chat_w1',
                                type: 'function',
                                function: { name: 'bash', arguments: JSON.stringify({ command: 'echo chat' }) },
                            }],
                        },
                    }],
                });
                assert.strictEqual(withBytes(cr1, (p, n) => ex.hz_feed_http_response(s8, 200, 0, 0, p, n)), 0);
            } else {
                assert(act.body.includes('chat\\n[exit 0'), 'missing tool output in chat req 2');
                const cr2 = JSON.stringify({
                    model: 'qwen4',
                    usage: { prompt_tokens: 60, completion_tokens: 6 },
                    choices: [{ index: 0, finish_reason: 'stop', message: { role: 'assistant', content: 'chat wasm ok' } }],
                });
                assert.strictEqual(withBytes(cr2, (p, n) => ex.hz_feed_http_response(s8, 200, 0, 0, p, n)), 0);
            }
        } else if (act.action === 'tool_exec') {
            s8Tool++;
            assert.strictEqual(act.call_id, 'call_chat_w1');
            const rc = withBytes('call_chat_w1', (cp, cn) =>
                withBytes('chat\n', (op, on) => ex.hz_feed_tool_result(s8, cp, cn, op, on, 0, 0))
            );
            assert.strictEqual(rc, 0);
        } else if (act.action === 'done') {
            assert.strictEqual(act.summary, 'chat wasm ok');
            s8Done = true;
            break;
        }
    }
    assert(s8Done && s8Http === 2 && s8Tool === 1, 'WASM chat smoke failed');
    ex.hz_destroy(s8);

    // Session 9: hz_feed_ws_handshake_error + hz_feed_auth_error_ex(need_login=false)
    const cfg9 = JSON.stringify({
        provider: 'openai-responses',
        model: 'gpt-6.2-sol',
        stream: true,
        ws_mode: 'on',
        auth_kind: 'chatgpt',
        token: 'tok_old',
        retry_delay_base_ms: 1,
        now_ms: 5000,
    });
    const s9 = withBytes(cfg9, (p, n) => ex.hz_create(p, n));
    assert(s9 !== 0, 'hz_create(cfg9) failed');
    assert.strictEqual(withBytes('ws+auth', (p, n) => ex.hz_submit(s9, p, n)), 0);
    let s9SawWs = false;
    let s9SawHttpFb = false;
    let s9AuthPrompts = 0;
    let s9SawSleep = false;
    for (let i = 0; i < 24; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s9, p, cap)));
        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s9), 0);
        } else if (act.action === 'http_request') {
            if (!s9SawWs) {
                assert.strictEqual(act.use_ws, true);
                s9SawWs = true;
                assert.strictEqual(
                    withBytes('upgrade refused', (p, n) => ex.hz_feed_ws_handshake_error(s9, 426, p, n, 5100n)),
                    0
                );
            } else {
                assert.strictEqual(act.use_ws, false);
                s9SawHttpFb = true;
                const e401 = JSON.stringify({ error: { message: 'expired' } });
                assert.strictEqual(withBytes(e401, (p, n) => ex.hz_feed_http_response(s9, 401, 0, 0, p, n)), 0);
            }
        } else if (act.action === 'need_auth_refresh') {
            s9AuthPrompts++;
            if (s9AuthPrompts === 1) {
                assert.strictEqual(
                    withBytes('transient timeout', (p, n) => ex.hz_feed_auth_error_ex(s9, p, n, 0, 5200n)),
                    0
                );
            } else {
                break;
            }
        } else if (act.action === 'sleep') {
            s9SawSleep = true;
            assert.strictEqual(ex.hz_feed_sleep_done(s9), 0);
        }
    }
    assert(s9SawWs && s9SawHttpFb && s9SawSleep && s9AuthPrompts === 2, 'WASM s9 ws+auth_ex failed');
    ex.hz_destroy(s9);

    // Session 10: Custom non-bash tools + system_prompt + hz_begin_tool_batch + hz_feed_tool_output (is_error=0/1)
    const cfg10 = JSON.stringify({
        provider: 'anthropic',
        model: 'claude-opus-5-5',
        stream: false,
        now_ms: 6000,
        system_prompt: 'Custom WASM tools prompt.',
        tools: [
            { name: 'get_weather', description: 'Weather', parameters: { type: 'object', properties: { city: { type: 'string' } } } },
            { name: 'lookup_db', description: 'DB', parameters: { type: 'object', properties: { id: { type: 'integer' } } } },
        ],
    });
    const s10 = withBytes(cfg10, (p, n) => ex.hz_create(p, n));
    assert(s10 !== 0, 'hz_create(cfg10 custom tools) failed');
    assert.strictEqual(ex.hz_begin_tool_batch(s10, 4, 0, 0), 0);
    assert.strictEqual(withBytes('weather and db', (p, n) => ex.hz_submit(s10, p, n)), 0);
    let s10Http = 0;
    let s10Batch = 0;
    let s10Done = false;
    for (let i = 0; i < 24; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s10, p, cap)));
        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s10), 0);
        } else if (act.action === 'http_request') {
            s10Http++;
            const wireBody = JSON.parse(act.body);
            if (s10Http === 1) {
                assert.strictEqual(wireBody.system, 'Custom WASM tools prompt.');
                assert.deepStrictEqual(wireBody.tools.map((t) => t.name), ['get_weather', 'lookup_db']);
                const r1 = JSON.stringify({
                    id: 'm10_w1',
                    type: 'message',
                    role: 'assistant',
                    model: 'claude-opus-5-5',
                    stop_reason: 'tool_use',
                    content: [
                        { type: 'tool_use', id: 'tu_w10_1', name: 'get_weather', input: { city: 'Berlin' } },
                        { type: 'tool_use', id: 'tu_w10_2', name: 'lookup_db', input: { id: 7 } },
                    ],
                    usage: { input_tokens: 50, output_tokens: 20 },
                });
                assert.strictEqual(withBytes(r1, (p, n) => ex.hz_feed_http_response(s10, 200, 0, 0, p, n)), 0);
            } else {
                const trMsgs = wireBody.messages.filter(
                    (m) => m.role === 'user' && Array.isArray(m.content) && m.content.every((b) => b.type === 'tool_result')
                );
                assert.strictEqual(trMsgs.length, 1, 'expected coalesced single user tool_result message');
                assert.strictEqual(trMsgs[0].content.length, 2);
                assert.strictEqual(trMsgs[0].content[0].content, '19C windy');
                assert.strictEqual(trMsgs[0].content[0].is_error, undefined);
                assert.strictEqual(trMsgs[0].content[1].content, 'missing id 7');
                assert.strictEqual(trMsgs[0].content[1].is_error, true);
                const r2 = JSON.stringify({
                    id: 'm10_w2',
                    type: 'message',
                    role: 'assistant',
                    model: 'claude-opus-5-5',
                    stop_reason: 'end_turn',
                    content: [{ type: 'text', text: 'custom wasm ok' }],
                    usage: { input_tokens: 90, output_tokens: 8 },
                });
                assert.strictEqual(withBytes(r2, (p, n) => ex.hz_feed_http_response(s10, 200, 0, 0, p, n)), 0);
            }
        } else if (act.action === 'tool_exec') {
            assert.strictEqual(act.is_builtin_bash, false);
            assert.strictEqual(act.tool_count, 2);
            assert.strictEqual(act.command, undefined);
            const batch = JSON.parse(readSized((p, cap) => ex.hz_begin_tool_batch(s10, 8, p, cap)));
            assert.strictEqual(batch.length, 2);
            assert.strictEqual(batch[0].name, 'get_weather');
            assert.strictEqual(batch[1].name, 'lookup_db');
            s10Batch++;
            assert.strictEqual(
                withBytes('tu_w10_1', (cp, cn) =>
                    withBytes('19C windy', (op, on) => ex.hz_feed_tool_output(s10, cp, cn, op, on, 0, 6100n))
                ),
                0
            );
            assert.strictEqual(
                withBytes('tu_w10_2', (cp, cn) =>
                    withBytes('missing id 7', (op, on) => ex.hz_feed_tool_output(s10, cp, cn, op, on, 1, 6200n))
                ),
                0
            );
        } else if (act.action === 'done') {
            assert.strictEqual(act.summary, 'custom wasm ok');
            s10Done = true;
            break;
        }
    }
    assert(s10Done && s10Http === 2 && s10Batch === 1, 'WASM s10 custom tools failed');
    const meta10 = JSON.parse(readSized((p, cap) => ex.hz_get_meta(s10, p, cap)));
    assert.strictEqual(meta10.tool_calls, 2);
    assert.strictEqual(meta10.bash_calls, 0);
    ex.hz_destroy(s10);

    // Session 11: Zero-tool mode on Anthropic with parallel_tool_calls=false omits tools & tool_choice
    const cfg11 = JSON.stringify({
        provider: 'anthropic',
        model: 'claude-opus-5-5',
        stream: false,
        parallel_tool_calls: false,
        tools: [],
        now_ms: 7000,
    });
    const s11 = withBytes(cfg11, (p, n) => ex.hz_create(p, n));
    assert(s11 !== 0, 'hz_create(cfg11 zero tools) failed');
    assert.strictEqual(withBytes('plain reply', (p, n) => ex.hz_submit(s11, p, n)), 0);
    let s11Done = false;
    for (let i = 0; i < 16; i++) {
        const act = JSON.parse(readSized((p, cap) => ex.hz_step(s11, p, cap)));
        if (act.action === 'check_transcript_edit') {
            assert.strictEqual(ex.hz_feed_transcript_unchanged(s11), 0);
        } else if (act.action === 'http_request') {
            const wireBody = JSON.parse(act.body);
            assert.strictEqual(wireBody.tools, undefined, 'zero-tool Anthropic must omit tools');
            assert.strictEqual(wireBody.tool_choice, undefined, 'zero-tool Anthropic must omit tool_choice');
            const r = JSON.stringify({
                id: 'm11_w',
                type: 'message',
                role: 'assistant',
                model: 'claude-opus-5-5',
                stop_reason: 'end_turn',
                content: [{ type: 'text', text: 'zero tools wasm ok' }],
                usage: { input_tokens: 20, output_tokens: 5 },
            });
            assert.strictEqual(withBytes(r, (p, n) => ex.hz_feed_http_response(s11, 200, 0, 0, p, n)), 0);
        } else if (act.action === 'done') {
            assert.strictEqual(act.summary, 'zero tools wasm ok');
            s11Done = true;
            break;
        }
    }
    assert(s11Done, 'WASM s11 zero tools failed');
    ex.hz_destroy(s11);

    console.log(JSON.stringify({
        version,
        wasm_bytes: bytes.length,
        transcript_items: transcript.items.length,
        meta1_status: meta1.status,
        meta2_status: meta2.status,
        stream_deltas: streamDeltas,
        journal_lines: journalEntries.length,
        mark_saved_rollback_ok: true,
        anthropic_ok: true,
        chat_ok: true,
        ws_auth_ex_ok: true,
        custom_tools_ok: true,
        zero_tools_ok: true,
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

        res = subprocess.run([str(exe), EXPECTED_VERSION], capture_output=True, text=True, timeout=30)
        if res.returncode != 0:
            raise RuntimeError(
                f"C smoke executable failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )

        payload = json.loads(res.stdout.strip())
        assert payload["version"] == EXPECTED_VERSION, (
            f"unexpected C ABI version: {payload['version']!r} (expected {EXPECTED_VERSION!r})"
        )
        assert isinstance(payload["transcript"].get("items"), list), "invalid transcript JSON"
        assert payload["meta1"]["status"] == "done", f"unexpected meta1: {payload['meta1']}"
        assert payload["meta1"]["model_calls"] == 2
        assert payload["meta1"]["bash_calls"] == 1
        assert payload["meta2"]["status"] == "stopped_max_turns"
        assert payload["meta2"]["finish_summary"] == "halted by C policy"
        assert [e["text"] for e in payload["stream_events"] if e.get("kind") == "stream_text_delta"] == ["Hel", "lo!"]
        assert payload["journal_ok"] is True
        assert payload["mark_saved_rollback_ok"] is True
        assert payload["anthropic_ok"] is True
        assert payload["chat_ok"] is True
        assert payload["ws_auth_ex_ok"] is True
        assert payload["custom_tools_ok"] is True
        assert payload["zero_tools_ok"] is True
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
            [node, str(script), str(WASM_PATH), EXPECTED_VERSION],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if res.returncode != 0:
            raise RuntimeError(
                f"Node WASM smoke failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )
        summary = json.loads(res.stdout.strip())
        assert summary["version"] == EXPECTED_VERSION, (
            f"unexpected WASM version: {summary['version']!r} (expected {EXPECTED_VERSION!r})"
        )
        assert summary["meta1_status"] == "done"
        assert summary["meta2_status"] == "stopped_max_cost"
        assert summary["stream_deltas"] == ["Hel", "lo!"]
        assert summary["journal_lines"] >= 3
        assert summary["mark_saved_rollback_ok"] is True
        assert summary["anthropic_ok"] is True
        assert summary["chat_ok"] is True
        assert summary["ws_auth_ex_ok"] is True
        assert summary["custom_tools_ok"] is True
        assert summary["zero_tools_ok"] is True
        kib = summary["wasm_bytes"] / 1024.0
        print(
            f"[PASS] WASM32-freestanding Node consumer ({WASM_PATH.name}, "
            f"{summary['wasm_bytes']} bytes / {kib:.1f} KiB, version={summary['version']})"
        )


NODE_WASI_SCRIPT = r"""
const fs = require('fs');
const assert = require('assert');
const { WASI } = require('node:wasi');

const wasiPath = process.argv[2];
const expectedVersion = process.argv[3];
const enc = new TextEncoder();
const dec = new TextDecoder();

async function main() {
    const bytes = fs.readFileSync(wasiPath);
    const wasi = new WASI({ version: 'preview1' });
    const { instance } = await WebAssembly.instantiate(bytes, wasi.getImportObject());
    wasi.initialize(instance);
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
            assert.strictEqual(n, need);
            return readStr(ptr, n);
        } finally {
            ex.hz_free(ptr, need);
        }
    }

    const version = readStr(ex.hz_version_ptr(), ex.hz_version_len());
    assert.strictEqual(version, expectedVersion, `unexpected WASI version: ${version}`);

    const cfg = JSON.stringify({
        provider: 'openai-responses',
        model: 'gpt-6-astra',
        stream: false,
        ws_mode: 'off',
        now_ms: 1000,
    });
    const s = withBytes(cfg, (p, n) => ex.hz_create(p, n));
    assert(s !== 0, 'WASI hz_create failed');
    try {
        assert.strictEqual(withBytes('wasi lifecycle', (p, n) => ex.hz_submit(s, p, n)), 0);
        let disk = null;
        let done = false;
        let steps = 0;
        for (let i = 0; i < 24; i++) {
            const act = JSON.parse(readSized((p, cap) => ex.hz_step(s, p, cap)));
            steps++;
            if (act.action === 'persist') {
                const tr = readSized((p, cap) => ex.hz_get_transcript(s, p, cap));
                assert.strictEqual(
                    withBytes(tr, (p, n) => ex.hz_mark_saved(s, p, n, act.save_last_good ? 1 : 0)),
                    0
                );
                disk = tr;
            } else if (act.action === 'check_transcript_edit') {
                if (disk !== null) {
                    assert.strictEqual(withBytes(disk, (p, n) => ex.hz_feed_transcript_disk(s, p, n)), 0);
                } else {
                    assert.strictEqual(ex.hz_feed_transcript_unchanged(s), 0);
                }
            } else if (act.action === 'http_request') {
                const resp = JSON.stringify({
                    id: 'r_wasi',
                    status: 'completed',
                    model: 'gpt-6-astra',
                    output: [{ type: 'message', role: 'assistant', content: [{ type: 'output_text', text: 'wasi ok' }] }],
                    usage: { input_tokens: 15, output_tokens: 3 },
                });
                assert.strictEqual(withBytes(resp, (p, n) => ex.hz_feed_http_response(s, 200, 0, 0, p, n)), 0);
            } else if (act.action === 'done') {
                assert.strictEqual(act.status, 'done');
                assert.strictEqual(act.summary, 'wasi ok');
                done = true;
                break;
            }
        }
        assert(done, 'WASI session did not reach done');
        const meta = JSON.parse(readSized((p, cap) => ex.hz_get_meta(s, p, cap)));
        assert.strictEqual(meta.status, 'done');
        assert.strictEqual(meta.model_calls, 1);
        console.log(JSON.stringify({ version, steps, meta_status: meta.status }));
    } finally {
        ex.hz_destroy(s);
    }
}

main().catch((err) => {
    console.error(err);
    process.exit(1);
});
"""


def test_wasi_wasmtime() -> None:
    if not WASI_PATH.exists():
        raise FileNotFoundError(
            f"Missing {WASI_PATH}; run `zig build wasi -Doptimize=ReleaseSmall` first"
        )
    kib = WASI_PATH.stat().st_size / 1024.0

    # 1. Full create -> submit -> step -> persist/mark_saved -> http_response -> done -> destroy via node:wasi
    node = shutil.which("node")
    if not node and os.environ.get("CI") == "true":
        raise RuntimeError("node not found on PATH under CI=true; cannot verify WASI lifecycle")
    if node:
        with tempfile.TemporaryDirectory(prefix="handz_wasi_smoke_") as td:
            script = pathlib.Path(td) / "wasi_smoke.js"
            script.write_text(NODE_WASI_SCRIPT, encoding="utf-8")
            nres = subprocess.run(
                [node, str(script), str(WASI_PATH), EXPECTED_VERSION],
                capture_output=True,
                text=True,
                timeout=30,
            )
            if nres.returncode != 0:
                raise RuntimeError(
                    f"Node WASI lifecycle smoke failed ({nres.returncode}):\n"
                    f"STDOUT:\n{nres.stdout}\nSTDERR:\n{nres.stderr}"
                )
            nsum = json.loads(nres.stdout.strip())
            assert nsum["version"] == EXPECTED_VERSION, (
                f"unexpected WASI version: {nsum['version']!r} (expected {EXPECTED_VERSION!r})"
            )
            assert nsum["meta_status"] == "done"
            assert nsum["steps"] >= 4
            print(
                f"[PASS] WASM32-WASI lifecycle ({WASI_PATH.name}, "
                f"{WASI_PATH.stat().st_size} bytes / {kib:.1f} KiB, steps={nsum['steps']})"
            )

    # 2. Direct wasmtime CLI invocation checks (mandatory under CI=true)
    wasmtime = shutil.which("wasmtime")
    if not wasmtime:
        if os.environ.get("CI") == "true":
            raise RuntimeError(
                f"wasmtime not installed on PATH under CI=true; cannot verify {WASI_PATH.name}"
            )
        print(f"[SKIP] wasmtime not installed; skipped {WASI_PATH.name} wasmtime CLI check")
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
    assert vlen == len(EXPECTED_VERSION), (
        f"unexpected hz_version_len from wasmtime: {vlen} (expected {len(EXPECTED_VERSION)})"
    )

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

    res3 = subprocess.run(
        [wasmtime, "run", "--invoke", "hz_step", str(WASI_PATH), "0", "0", "0"],
        capture_output=True,
        text=True,
        timeout=30,
    )
    if res3.returncode != 0:
        raise RuntimeError(
            f"wasmtime invoke hz_step(NULL) failed ({res3.returncode}):\n"
            f"STDOUT:\n{res3.stdout}\nSTDERR:\n{res3.stderr}"
        )
    assert int(res3.stdout.strip()) == -1, f"expected -1 from hz_step(0, 0, 0), got {res3.stdout!r}"

    print(
        f"[PASS] WASM32-WASI wasmtime CLI ({WASI_PATH.name}, "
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
