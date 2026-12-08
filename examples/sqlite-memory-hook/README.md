# SQLite FTS5 Memory Hook for `handz`

A zero-dependency external memory index for `handz` sessions, inspired by Hatchery's *"The Bitter Lesson for Agent Memory"*: keep immutable raw logs (`log/journal.jsonl` + `log/outputs/*.txt`) as the source of truth and search them at query time with SQLite FTS5 BM25 instead of lossy write-time summaries.

- **Pure Python 3 stdlib** (`sqlite3`, `json`, `pathlib`, `argparse`) — zero pip packages.
- **Crash-proof & idempotent:** Tracks the exact `byte_offset` per session in `cursors`, advances only past complete `\n`-terminated lines, and commits events + cursor in one `BEGIN IMMEDIATE` transaction (with `WAL` mode + `busy_timeout=5000` for concurrent sessions).
- **Clean search index:** Indexes `user`, `assistant`, `tool_call`, and `tool_result` (including up to 512 KiB of each referenced plain-text tool output file), while stripping Turn 0 `<context>...</context>` prefixes so `AGENTS.md` never pollutes search hits.

---

## 1. Wire into `~/.handz/config.json`

Make the script executable (optional) and add it as a `post_turn` hook in `~/.handz/config.json`:

```json
{
  "hooks": {
    "post_turn": [
      {
        "command": "python3 /path/to/handz/examples/sqlite-memory-hook/index_memory.py",
        "timeout_s": 10
      }
    ]
  }
}
```

By default the database lives at `$HANDZ_HOME/memory.db` (or `~/.handz/memory.db`). Override it with `--db PATH` or `HANDZ_MEMORY_DB`. In hook mode, the script reads the `post_turn` JSON payload from `stdin`, tails only newly appended bytes, and exits `0` quietly without touching `handz` stdout.

---

## 2. Backfill Existing Sessions

Run `--backfill` once (or anytime — it is 100% idempotent) to index existing sessions under `~/.handz/sessions/`:

```sh
python3 examples/sqlite-memory-hook/index_memory.py --backfill

# Or point at a custom sessions directory / database file:
python3 examples/sqlite-memory-hook/index_memory.py --backfill /path/to/sessions --db /tmp/memory.db
```

Quick CLI search using BM25 ranking:

```sh
python3 examples/sqlite-memory-hook/index_memory.py --query "wire cache OR SSE" --cwd handz --limit 10
```

---

## 3. Query Directly via `sqlite3 -readonly`

Because `handz` agents have `bash`, they can query `~/.handz/memory.db` directly with raw SQL + FTS5 BM25 — no MCP server or extra tool required.

### Schema

- `cursors(session_id, journal_path, byte_offset, updated_at)`
- `events(id, session_id, cwd, turn, ts, kind, tool, output_path, text)`
- `events_fts(session_id, cwd, kind, output_path, text)` — external-content FTS5 (`porter unicode61`), synced via insert/delete/update triggers (`text` is column `4`).

### BM25 Full-Text Search with Snippets

```sh
sqlite3 -readonly -header -column ~/.handz/memory.db "
SELECT
  e.session_id,
  e.turn,
  e.kind,
  round(bm25(events_fts), 2) AS bm25,
  e.cwd,
  e.output_path,
  snippet(events_fts, 4, '[', ']', '…', 24) AS snippet
FROM events_fts
JOIN events e ON e.id = events_fts.rowid
WHERE events_fts MATCH 'compaction OR overflow'
ORDER BY bm25(events_fts)
LIMIT 15;
"
```

### Filter by Project (`cwd`) or Event Kind

```sh
sqlite3 -readonly -header -column ~/.handz/memory.db "
SELECT
  e.session_id,
  e.turn,
  e.kind,
  datetime(e.ts, 'unixepoch', 'localtime') AS at,
  snippet(events_fts, 4, '[', ']', '…', 20) AS snippet
FROM events_fts
JOIN events e ON e.id = events_fts.rowid
WHERE events_fts MATCH '\"rate_limit\" OR \"Retry-After\"'
  AND e.cwd LIKE '%handz%'
  AND e.kind IN ('tool_result', 'assistant')
ORDER BY bm25(events_fts)
LIMIT 10;
"
```

### Drill Down into Surrounding Turns (or Raw Output Files)

```sh
sqlite3 -readonly -line ~/.handz/memory.db "
SELECT turn, kind, tool, output_path, substr(text, 1, 600) AS text
FROM events
WHERE session_id = '20261208-043908-abcdef'
  AND turn BETWEEN 2 AND 5
ORDER BY id;
"
```

For any `tool_result` match, `output_path` points to the raw `log/outputs/tXXX_cY.txt` file on disk if you need the full untruncated command output.

### List Recently Indexed Sessions

```sh
sqlite3 -readonly -header -column ~/.handz/memory.db "
SELECT
  session_id,
  count(*) AS events,
  max(turn) AS turns,
  datetime(max(ts), 'unixepoch', 'localtime') AS last_seen,
  cwd
FROM events
GROUP BY session_id
ORDER BY max(ts) DESC
LIMIT 15;
"
```

---

## 4. Optional `AGENTS.md` One-Liner

To let `handz` know cross-session memory is available without bloating context, add one line to `~/.handz/AGENTS.md` (or a project `AGENTS.md`):

```markdown
Past `handz` sessions are indexed in `~/.handz/memory.db` (SQLite FTS5 table `events_fts` over `events(id, session_id, cwd, turn, ts, kind, tool, output_path, text)`); query it with `sqlite3 -readonly ~/.handz/memory.db` when cross-session recall helps.
```
