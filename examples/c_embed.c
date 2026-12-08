/*
 * Minimal C11 example embedding the sans-IO `libhandz` C ABI (`include/handz.h`).
 *
 * Build & run (from the repository root):
 *   zig build clib -Doptimize=ReleaseSmall
 *   # macOS / Linux (static link, zero runtime library path needed):
 *   cc -std=c11 -Wall -Wextra -Iinclude examples/c_embed.c zig-out/lib/libhandz.a -lpthread -o /tmp/c_embed
 *   /tmp/c_embed
 *   # Or dynamic link:
 *   cc -std=c11 -Wall -Wextra -Iinclude examples/c_embed.c -Lzig-out/lib -lhandz -Wl,-rpath,zig-out/lib -o /tmp/c_embed
 *   /tmp/c_embed
 */

#include "handz.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Step the sans-IO state machine, growing the caller-owned buffer if needed. */
static int32_t step_json(hz_session_t *sess, char **buf, size_t *cap) {
    for (;;) {
        int32_t n = hz_step(sess, *buf, *cap);
        if (n >= 0) {
            if ((size_t)n >= *cap) {
                size_t next_cap = (size_t)n + 1;
                char *grown = (char *)realloc(*buf, next_cap);
                if (!grown) return -1;
                *buf = grown;
                *cap = next_cap;
            }
            (*buf)[n] = '\0';
            return n;
        }
        /* Negative return value encodes -required_len when out_cap is too small. */
        if (n < -3) {
            size_t need = (size_t)(-n) + 1;
            char *grown = (char *)realloc(*buf, need);
            if (!grown) return -1;
            *buf = grown;
            *cap = need;
            continue;
        }
        return n;
    }
}

/* Tiny helper to extract a simple JSON string field (sufficient for this demo). */
static int extract_json_string(const char *json, const char *key, char *out, size_t out_cap) {
    char pattern[128];
    int plen = snprintf(pattern, sizeof(pattern), "\"%s\":\"", key);
    if (plen <= 0 || (size_t)plen >= sizeof(pattern)) return 0;

    const char *p = strstr(json, pattern);
    if (!p) return 0;
    p += plen;

    size_t i = 0;
    while (*p && *p != '"' && i + 1 < out_cap) {
        if (*p == '\\' && p[1]) p++;
        out[i++] = *p++;
    }
    out[i] = '\0';
    return 1;
}

int main(void) {
    printf("libhandz version: %.*s\n", (int)hz_version_len(), hz_version_ptr());

    const char *cfg =
        "{\"provider\":\"openai-responses\",\"model\":\"gpt-6-astra\",\"stream\":false}";
    hz_session_t *sess = hz_create(cfg, strlen(cfg));
    if (!sess) {
        fprintf(stderr, "hz_create failed\n");
        return 1;
    }

    int64_t now_ms = 1000;
    hz_set_now_ms(sess, now_ms);

    const char *task = "Run a quick bash check and report back.";
    if (hz_submit(sess, task, strlen(task)) != 0) {
        fprintf(stderr, "hz_submit failed\n");
        hz_destroy(sess);
        return 1;
    }

    size_t cap = 16384;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        hz_destroy(sess);
        return 1;
    }

    int turn = 0;
    int finished = 0;

    for (int iter = 0; iter < 32; iter++) {
        int32_t n = step_json(sess, &buf, &cap);
        if (n < 0) {
            fprintf(stderr, "hz_step error: %d\n", n);
            break;
        }

        char action[64] = {0};
        if (!extract_json_string(buf, "action", action, sizeof(action))) {
            fprintf(stderr, "unexpected action payload: %s\n", buf);
            break;
        }
        printf("[step %d] action=%s\n", iter, action);

        if (strcmp(action, "check_transcript_edit") == 0) {
            /* In-memory host: report no external disk modification. */
            hz_feed_transcript_disk(sess, NULL, 0);
        } else if (strcmp(action, "persist") == 0) {
            /* A durable host would save hz_get_transcript() / hz_get_meta() here. */
        } else if (strcmp(action, "http_request") == 0) {
            turn++;
            now_ms += 250;
            hz_set_now_ms(sess, now_ms);

            /*
             * A real host performs the HTTP/SSE request described by `url`,
             * `headers`, and `body` in `buf`. Here we feed two scripted
             * OpenAI Responses JSON replies to demonstrate a complete tool loop.
             */
            const char *resp = (turn == 1)
                ? "{\"id\":\"resp_1\",\"status\":\"completed\",\"model\":\"gpt-6-astra\","
                  "\"output\":[{\"type\":\"function_call\",\"id\":\"fc_1\","
                  "\"call_id\":\"call_bash_1\",\"name\":\"bash\","
                  "\"arguments\":\"{\\\"command\\\":\\\"echo hello from libhandz\\\","
                  "\\\"description\\\":\\\"Print greeting\\\"}\"}],"
                  "\"usage\":{\"input_tokens\":120,\"output_tokens\":24}}"
                : "{\"id\":\"resp_2\",\"status\":\"completed\",\"model\":\"gpt-6-astra\","
                  "\"output\":[{\"type\":\"message\",\"id\":\"msg_2\",\"role\":\"assistant\","
                  "\"status\":\"completed\",\"content\":[{\"type\":\"output_text\","
                  "\"text\":\"Greeting printed cleanly from embedded libhandz.\",\"annotations\":[]}]}],"
                  "\"usage\":{\"input_tokens\":165,\"output_tokens\":14}}";

            if (hz_feed_http_response(sess, 200, NULL, 0, resp, strlen(resp)) != 0) {
                fprintf(stderr, "hz_feed_http_response failed\n");
                break;
            }
        } else if (strcmp(action, "tool_exec") == 0) {
            char call_id[128] = {0};
            char command[256] = {0};
            extract_json_string(buf, "call_id", call_id, sizeof(call_id));
            extract_json_string(buf, "command", command, sizeof(command));
            printf("  -> executing bash (%s): %s\n", call_id, command);

            now_ms += 50;
            hz_set_now_ms(sess, now_ms);

            /* Feed sandboxed command output back into the state machine. */
            const char *tool_out = "hello from libhandz\n";
            if (hz_feed_tool_result(sess, call_id, strlen(call_id),
                                    tool_out, strlen(tool_out), 0, 0) != 0) {
                fprintf(stderr, "hz_feed_tool_result failed\n");
                break;
            }
        } else if (strcmp(action, "sleep") == 0) {
            now_ms += 100;
            hz_set_now_ms(sess, now_ms);
            hz_feed_sleep_done(sess);
        } else if (strcmp(action, "done") == 0) {
            printf("done payload: %s\n", buf);
            int32_t mlen = hz_get_meta(sess, buf, cap - 1);
            if (mlen > 0) {
                buf[mlen] = '\0';
                printf("session meta: %s\n", buf);
            }
            finished = 1;
            break;
        } else if (strcmp(action, "idle") == 0) {
            break;
        }
    }

    free(buf);
    hz_destroy(sess);
    return finished ? 0 : 1;
}
