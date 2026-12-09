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

const char* hz_version_ptr(void);
size_t hz_version_len(void);

void* hz_alloc(size_t size);
void hz_free(void* ptr, size_t size);

/*
 * Creates a sans-IO session configured from an optional JSON object
 * (provider, model, api_base, api_key_env, token, auth/auth_mode, auth_kind,
 * stream, is_chatgpt_plan, prompt_cache_key, reasoning_effort/effort,
 * reasoning_summary, service_tier, speed, ws_mode, shell_mode, progress_updates,
 * max_output_tokens, parallel_tool_calls, keep_reasoning_items, workdir,
 * bash_timeout_s, tool_output_max_chars, raw_output, ephemeral, log_dir,
 * status_line, max_turns, max_turns_explicit, max_cost_usd, pricing,
 * pricing_per_million, pricing_per_token, context_window, send_reasoning,
 * mid_turn_steering, retry_budget_s, request_max_retries, stream_max_retries,
 * unbounded_connection_retries, stream_idle_timeout_ms, interactive, steerable,
 * transcript_path, user_name, session_id, prompt_template, system_prompt, tools,
 * user_agent, now_ms, retry_delay_base_ms, connection_retry_base_ms, accounts,
 * extra_headers, compaction, request_extra).
 * Pass (NULL, 0) for defaults. Returns NULL on invalid config (including invalid
 * tool specs) or allocation failure.
 */
hz_session_t* hz_create(const char* config_json, size_t config_len);
void hz_destroy(hz_session_t* sess);
void hz_set_now_ms(hz_session_t* sess, int64_t now_ms);

int32_t hz_submit(hz_session_t* sess, const char* text, size_t text_len);
/*
 * Queues a steering message while a turn is active. On an active Responses
 * WebSocket stream, any resulting outbound response.steer frame is queued for
 * retrieval via hz_take_ws_frame.
 * Returns 0 on success, -1 on invalid arguments, -2 on session error.
 */
int32_t hz_steer(hz_session_t* sess, const char* text, size_t text_len);
void hz_cancel(hz_session_t* sess);

/*
 * Applies owned per-turn overrides from a JSON object with optional string (or
 * null to clear effort/speed/service_tier) fields:
 *   "model", "reasoning_effort" (or "effort"), "speed", "service_tier".
 * Returns 0 on success, -1 on invalid arguments/JSON, -2 on session error.
 */
int32_t hz_apply_turn_overrides(hz_session_t* sess, const char* json_ptr, size_t json_len);

/*
 * Queues a harness developer note to be flushed before the next model call.
 * Empty notes are a no-op returning 0. Returns -1 on invalid args, -2 on error.
 */
int32_t hz_inject_note(hz_session_t* sess, const char* text_ptr, size_t text_len);

/*
 * Proactively triggers context compaction.
 * When force == 0, respects session config compaction.enabled (returns 0 if disabled).
 * When force != 0, triggers compaction even if disabled or below token thresholds.
 * Returns 1 if compaction started, 0 if not started (already active, disabled without
 * force, or history too small), -1 on invalid args, -2 on error.
 */
int32_t hz_trigger_compaction(hz_session_t* sess, int32_t force);

/*
 * Transitions the session into a terminal status ("done", "replied",
 * "stopped_max_turns", "stopped_max_cost", "stopped_refusal",
 * "stopped_usage_limit", "context_full", "interrupted", or "error") with a summary.
 * Returns 0 on success, -1 on invalid arguments/status, -2 on session error.
 */
int32_t hz_stop_with(
    hz_session_t* sess,
    const char* status_ptr,
    size_t status_len,
    const char* summary_ptr,
    size_t summary_len);

/*
 * Advances the sans-IO state machine and writes a JSON-encoded Action into out_buf.
 * Returns bytes written (>0), or -required_len if out_buf is NULL or out_cap is too
 * small (the encoded action is cached so retrying with a sufficient buffer returns
 * the exact same action without advancing state twice).
 * Returns -1 on NULL session, -2 on session error, -3 on encoding error.
 */
int32_t hz_step(hz_session_t* sess, char* out_buf, size_t out_cap);

int32_t hz_feed_transcript_disk(hz_session_t* sess, const char* data, size_t data_len);

/*
 * Fast path in response to check_transcript_edit when the host confirmed
 * transcript.json has not changed on disk (skips reading/parsing).
 * Returns 0 on success, -1 on NULL session, -2 on session error.
 */
int32_t hz_feed_transcript_unchanged(hz_session_t* sess);

/*
 * Records that the host has persisted `raw_ptr[0..raw_len]` as `transcript.json`.
 * Updates the saved SHA-256, item count, byte length, and (when `is_good` is true
 * and no edit/compaction is pending) the rollback snapshot used on HTTP 400 recovery.
 * Hosts MUST call this after handling a "persist" action so subsequent
 * hz_feed_transcript_disk calls do not re-adopt already-saved items.
 * Returns 0 on success, -1 on invalid arguments, -3 on OOM.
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
 * Feeds a single JSON text frame received on an active Responses WebSocket stream.
 * Any outbound WebSocket frames produced (e.g. flushed early response.steer frames)
 * are queued and can be popped via hz_take_ws_frame.
 * Malformed server JSON is routed through the session's stream retry handler (returning 0).
 * Returns 0 on success, -1 on invalid arguments, -2 on session error.
 */
int32_t hz_feed_ws_event(hz_session_t* sess, const char* json_ptr, size_t json_len);

/*
 * Reports a WebSocket handshake refusal (non-101 HTTP status) on an active
 * WebSocket request. Routes 401/429/5xx through the normal HTTP retry/auth
 * path and falls back to HTTP SSE for other statuses (e.g. 403/404/426).
 * Returns 0 on success, -1 on invalid arguments, -2 on session error.
 */
int32_t hz_feed_ws_handshake_error(
    HzSession* sess,
    uint16_t status,
    const uint8_t* body_ptr,
    size_t body_len,
    uint64_t now_ms);

/*
 * Pops the oldest queued outbound WebSocket frame (e.g. response.steer produced by
 * hz_steer or hz_feed_ws_event) into out_buf.
 * Returns 0 if the outbound queue is empty, >0 bytes written when popped, or
 * -required_len without popping if out_buf is NULL or out_cap is too small.
 * Returns -1 on NULL session, -3 if the frame exceeds INT32_MAX bytes.
 */
int32_t hz_take_ws_frame(hz_session_t* sess, char* out_buf, size_t out_cap);

/*
 * Supplies a refreshed bearer token and auth kind (e.g. "chatgpt") in response
 * to a "need_auth_refresh" action from hz_step, advancing the session to retry
 * the model request. Pass (NULL, 0) for token to clear it; passing an empty
 * auth_kind preserves the current auth_kind.
 * Returns 0 on success, -1 on invalid arguments, -2 on allocation failure.
 */
int32_t hz_feed_auth_refreshed(
    hz_session_t* sess,
    const char* token_ptr,
    size_t token_len,
    const char* auth_kind_ptr,
    size_t auth_kind_len);

/*
 * Reports an authentication refresh failure in response to a "need_auth_refresh"
 * action, transitioning the session to terminal error status with the provided
 * message (or a default message when empty).
 * Returns 0 on success, -1 on invalid arguments, -2 on session error.
 */
int32_t hz_feed_auth_error(hz_session_t* sess, const char* msg_ptr, size_t msg_len);

/*
 * Reports an authentication refresh failure in response to a "need_auth_refresh"
 * action. When `need_login` is true, transitions to terminal error status; when
 * false, schedules a retry backoff sleep that re-enters "need_auth_refresh".
 * Returns 0 on success, -1 on invalid arguments, -2 on session error.
 */
int32_t hz_feed_auth_error_ex(
    HzSession* sess,
    const uint8_t* msg_ptr,
    size_t msg_len,
    bool need_login,
    uint64_t now_ms);

/*
 * Reports a network or socket error for an in-flight HTTP or WebSocket request.
 * `kind` enum values:
 *   1 = connection_refused
 *   2 = dns_error
 *   3 = timeout
 *   4 = tls_cert_error
 *   5 = connection_reset
 *   other (e.g. 0) = other
 * Returns 0 on success, -1 on invalid arguments, -2 on session error.
 */
int32_t hz_feed_network_error(hz_session_t* sess, int32_t kind, const char* msg, size_t msg_len);
int32_t hz_feed_sleep_done(hz_session_t* sess);
int32_t hz_feed_tool_result(
    hz_session_t* sess,
    const char* call_id,
    size_t call_id_len,
    const char* output,
    size_t output_len,
    int32_t exit_code,
    int32_t timed_out);

/*
 * Feeds execution output for a custom (or generic) tool call without appending
 * a shell exit-code trailer or incrementing bash_calls. Runs standard output
 * hygiene/truncation, records exact tool name in the journal, and forwards
 * `is_error` to providers that support it (e.g. Anthropic `tool_result.is_error`).
 * Returns 0 on success, -1 on invalid arguments, -2 on session error (including call_id mismatch).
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
 * Claims up to `max_count` consecutive executable tool calls starting at the
 * current pending tool index for parallel host execution (emitting tool_start
 * events and journal entries without duplicating any call already started by hz_step).
 * Writes a JSON array of tool call objects into out_buf.
 * Returns 0 if no executable tool calls are pending, >0 bytes written when claimed,
 * or -required_len if out_buf is NULL or out_cap is too small (cached until read,
 * fed, cancelled, or destroyed).
 * Returns -1 on NULL session, -2 on session error, -3 on encoding error.
 */
int32_t hz_begin_tool_batch(
    hz_session_t* sess,
    uint32_t max_count,
    char* out_buf,
    size_t out_cap);

/*
 * Drains queued harness events (e.g. stream_text_delta, stream_reasoning_delta,
 * tool_start, tool_end, retry, compaction, log) as a JSON array into out_buf.
 * Returns 0 if no events are queued, >0 bytes written when drained, or
 * -required_len if out_buf is NULL or out_cap is too small (the serialized
 * batch is cached so retrying with a sufficient buffer returns the exact same
 * bytes without losing events).
 * Returns -1 on NULL session, -2 on session error, -3 on encoding error.
 */
int32_t hz_drain_events(hz_session_t* sess, char* out_buf, size_t out_cap);

/*
 * Drains queued NDJSON journal entries (newline-delimited JSON objects with a
 * trailing '\n') into out_buf.
 * Returns 0 if no journal entries are queued, >0 bytes written when drained, or
 * -required_len if out_buf is NULL or out_cap is too small (the serialized
 * batch is cached so retrying with a sufficient buffer returns the exact same
 * bytes without losing entries).
 * Returns -1 on NULL session, -2 on session error, -3 on encoding error.
 */
int32_t hz_drain_journal(hz_session_t* sess, char* out_buf, size_t out_cap);

/*
 * Serializes the current transcript / session metadata JSON into out_buf.
 * Returns bytes written (>0), or -required_len if out_buf is NULL or out_cap is too small.
 */
int32_t hz_get_transcript(hz_session_t* sess, char* out_buf, size_t out_cap);
int32_t hz_get_meta(hz_session_t* sess, char* out_buf, size_t out_cap);

#ifdef __cplusplus
}
#endif

#endif /* HANDZ_H */
