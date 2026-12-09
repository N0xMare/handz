#ifndef HANDZ_H
#define HANDZ_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct hz_session hz_session_t;
typedef hz_session_t HzSession;

/*
 * ABI return-value & buffer-probing conventions:
 * - Status functions return 0 on success (or 1/0 for hz_trigger_compaction),
 *   -1 on invalid arguments/JSON, -2 on session or allocation error (-3 on OOM
 *   for hz_mark_saved).
 * - Buffer-writing functions (hz_step, hz_take_ws_frame, hz_begin_tool_batch,
 *   hz_drain_events, hz_drain_journal, hz_get_transcript, hz_get_meta) write
 *   non-NUL-terminated UTF-8 bytes into out_buf[0..out_cap] and return:
 *     >0             bytes written
 *      0             nothing pending (queue/batch empty)
 *     -1             NULL session
 *     -2             session or allocation error
 *     -3             encoding error or payload exceeds INT32_MAX bytes
 *     -required_len  out_buf is NULL or out_cap < required_len (all encoded
 *                    JSON/NDJSON payloads are >3 bytes, so n < -3 signals a
 *                    buffer-too-small probe).
 *   State-advancing and draining calls cache/retain the payload on -required_len
 *   so retrying with >= required_len bytes returns the exact same bytes without
 *   advancing state twice or losing items.
 */

const char* hz_version_ptr(void);
size_t hz_version_len(void);

void* hz_alloc(size_t size);
void hz_free(void* ptr, size_t size);

/*
 * Creates a sans-IO session configured from an optional SessionConfig JSON
 * object (see src/core/harness/config.zig, plus optional "now_ms", "tools",
 * and "system_prompt"). Pass (NULL, 0) for defaults. Returns NULL on invalid
 * JSON/config (including invalid tool or compaction specs) or OOM.
 */
hz_session_t* hz_create(const char* config_json, size_t config_len);
void hz_destroy(hz_session_t* sess);
void hz_set_now_ms(hz_session_t* sess, int64_t now_ms);

int32_t hz_submit(hz_session_t* sess, const char* text, size_t text_len);
/*
 * Queues a steering message while a turn is active. On an active Responses
 * WebSocket stream, any resulting outbound response.steer frame is queued for
 * retrieval via hz_take_ws_frame.
 */
int32_t hz_steer(hz_session_t* sess, const char* text, size_t text_len);
void hz_cancel(hz_session_t* sess);

/*
 * Applies owned per-turn overrides from a JSON object with optional string (or
 * null to clear effort/speed/service_tier) fields:
 *   "model", "reasoning_effort" (or "effort"), "speed", "service_tier".
 */
int32_t hz_apply_turn_overrides(hz_session_t* sess, const char* json_ptr, size_t json_len);

/* Queues a harness note flushed before the next model call (empty is a no-op). */
int32_t hz_inject_note(hz_session_t* sess, const char* text_ptr, size_t text_len);

/*
 * Proactively triggers context compaction.
 * When force == 0, checks compaction enablement (mode != "off" && enabled;
 * returns 0 if disabled). When force != 0, triggers compaction even if disabled
 * or below token thresholds.
 * Returns 1 if started, 0 if not started (already active, disabled without
 * force, or history too small), -1 on invalid args, -2 on error.
 */
int32_t hz_trigger_compaction(hz_session_t* sess, int32_t force);

/*
 * Transitions the session into a terminal status ("done", "replied",
 * "stopped_max_turns", "stopped_max_cost", "stopped_refusal",
 * "stopped_usage_limit", "context_full", "interrupted", or "error") with a summary.
 */
int32_t hz_stop_with(
    hz_session_t* sess,
    const char* status_ptr,
    size_t status_len,
    const char* summary_ptr,
    size_t summary_len);

/* Advances the sans-IO state machine and writes a JSON-encoded Action. */
int32_t hz_step(hz_session_t* sess, char* out_buf, size_t out_cap);

int32_t hz_feed_transcript_disk(hz_session_t* sess, const char* data, size_t data_len);

/* Fast path for check_transcript_edit when transcript.json is unchanged on disk. */
int32_t hz_feed_transcript_unchanged(hz_session_t* sess);

/*
 * Records that the host persisted raw_ptr[0..raw_len] as transcript.json,
 * updating the saved SHA-256, item count, byte length, and (when is_good is
 * true and no edit/compaction is pending) the HTTP 400 rollback snapshot.
 * Call after handling a "persist" action. Returns 0, -1 invalid args, -3 OOM.
 */
int32_t hz_mark_saved(HzSession* sess, const uint8_t* raw_ptr, size_t raw_len, bool is_good);

int32_t hz_feed_http_response(
    hz_session_t* sess,
    int32_t status,
    const char* retry_after,
    size_t retry_after_len,
    const char* body,
    size_t body_len);
int32_t hz_feed_sse_chunk(hz_session_t* sess, const char* chunk, size_t chunk_len);
int32_t hz_feed_sse_eof(hz_session_t* sess);

/*
 * Feeds a single JSON text frame received on an active Responses WebSocket
 * stream. Outbound frames (e.g. flushed response.steer) are queued for
 * hz_take_ws_frame; malformed server JSON routes through stream retry (returns 0).
 */
int32_t hz_feed_ws_event(hz_session_t* sess, const char* json_ptr, size_t json_len);

/*
 * Reports a WebSocket handshake refusal (non-101 HTTP status). Routes
 * 401/429/5xx through normal HTTP retry/auth handling and falls back to HTTP
 * SSE for other statuses (e.g. 403/404/426).
 */
int32_t hz_feed_ws_handshake_error(
    HzSession* sess,
    uint16_t status,
    const uint8_t* body_ptr,
    size_t body_len,
    uint64_t now_ms);

/* Pops the oldest queued outbound WebSocket frame (without popping on -required_len). */
int32_t hz_take_ws_frame(hz_session_t* sess, char* out_buf, size_t out_cap);

/*
 * Supplies a refreshed bearer token and auth kind (e.g. "chatgpt") after a
 * "need_auth_refresh" action. Pass (NULL, 0) for token to clear it; an empty
 * auth_kind preserves the current auth_kind.
 */
int32_t hz_feed_auth_refreshed(
    hz_session_t* sess,
    const char* token_ptr,
    size_t token_len,
    const char* auth_kind_ptr,
    size_t auth_kind_len);

/*
 * Reports a terminal authentication refresh failure after "need_auth_refresh"
 * (equivalent to hz_feed_auth_error_ex with need_login = true).
 */
int32_t hz_feed_auth_error(hz_session_t* sess, const char* msg_ptr, size_t msg_len);

/*
 * Reports an authentication refresh failure after "need_auth_refresh". When
 * need_login is true, transitions to terminal error status; when false,
 * schedules retry backoff sleep that re-enters "need_auth_refresh".
 */
int32_t hz_feed_auth_error_ex(
    HzSession* sess,
    const uint8_t* msg_ptr,
    size_t msg_len,
    bool need_login,
    uint64_t now_ms);

/*
 * Reports a network or socket error for an in-flight HTTP or WebSocket request.
 * kind values:
 *   1 = connection_refused, 2 = dns_error, 3 = timeout,
 *   4 = tls_cert_error, 5 = connection_reset, other (e.g. 0) = other.
 */
int32_t hz_feed_network_error(hz_session_t* sess, int32_t kind, const char* msg, size_t msg_len);
int32_t hz_feed_sleep_done(hz_session_t* sess);

/* Feeds execution output for a built-in bash tool call (appends exit-code trailer). */
int32_t hz_feed_tool_result(
    hz_session_t* sess,
    const char* call_id,
    size_t call_id_len,
    const char* output,
    size_t output_len,
    int32_t exit_code,
    int32_t timed_out);

/*
 * Feeds execution output for a custom/generic tool call without appending a
 * shell exit-code trailer or incrementing bash_calls. Runs standard output
 * hygiene/truncation, journals the exact tool name, and forwards is_error to
 * providers that support it (e.g. Anthropic tool_result.is_error).
 */
int32_t hz_feed_tool_output(
    hz_session_t* sess,
    const char* call_id_ptr,
    size_t call_id_len,
    const char* output_ptr,
    size_t output_len,
    bool is_error,
    int64_t now_ms);

/*
 * Claims up to max_count consecutive pending executable tool calls for parallel
 * host execution as a JSON array (cached on -required_len until read, fed,
 * cancelled, stopped, or destroyed).
 */
int32_t hz_begin_tool_batch(
    hz_session_t* sess,
    uint32_t max_count,
    char* out_buf,
    size_t out_cap);

/* Drains queued harness events as a JSON array. */
int32_t hz_drain_events(hz_session_t* sess, char* out_buf, size_t out_cap);

/* Drains queued NDJSON journal entries (each terminated with '\n'). */
int32_t hz_drain_journal(hz_session_t* sess, char* out_buf, size_t out_cap);

/* Serializes the current transcript / session metadata JSON. */
int32_t hz_get_transcript(hz_session_t* sess, char* out_buf, size_t out_cap);
int32_t hz_get_meta(hz_session_t* sess, char* out_buf, size_t out_cap);

#ifdef __cplusplus
}
#endif

#endif /* HANDZ_H */
