#!/usr/bin/env python3
"""Zero-dependency SQLite FTS5 memory indexer & searcher for `handz` sessions.

Inspired by Hatchery's "The Bitter Lesson for Agent Memory": keep immutable raw
event logs (`log/journal.jsonl` + `log/outputs/*.txt`) as the source of truth
and query them at read time with SQLite + FTS5 BM25 instead of lossy write-time
summaries.

Modes:
  1. Hook mode (default): reads a `post_turn` JSON payload from stdin, tails the
     session's `journal.jsonl` from its saved byte offset, indexes new events
     into SQLite FTS5, and exits 0 quietly.
  2. Backfill mode (`--backfill [SESSIONS_DIR]`): incrementally indexes all
     existing sessions under `$HANDZ_HOME/sessions` (or a custom directory).
  3. Query mode (`--query "<fts5 query>" [--cwd SUBSTR] [--limit N]`): runs a
     BM25-ranked FTS5 search with highlighted snippets.

Database path precedence:
  1. `--db PATH`
  2. `$HANDZ_MEMORY_DB`
  3. `$HANDZ_HOME/memory.db` (or `~/.handz/memory.db`)
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sqlite3
import stat
import sys
import time
from pathlib import Path
from typing import Any
from urllib.parse import quote

INDEXED_KINDS = frozenset({"user", "assistant", "tool_call", "tool_result"})
MAX_OUTPUT_BYTES = 512 * 1024  # 512 KiB max plain-text tool output indexed per call
BINARY_PROBE_BYTES = 8192
PREFIX_HASH_BYTES = 512
SCHEMA_VERSION = 2

# Strip ANSI CSI, OSC, and 2-byte ESC control sequences from raw tool outputs.
ANSI_ESCAPE_RE = re.compile(
    r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\^_])"
)

# Strip leading `<context>...</context>` blocks injected on Turn 0 of older
# sessions so tens of kilobytes of AGENTS.md never pollute FTS5 search hits.
_CONTEXT_STRUCTURED_RE = re.compile(
    r"\A\s*<context>\s*<environment>.*?"
    r"</(?:environment|user_instructions|project_instructions|skills|mcp_servers)>"
    r"\s*</context>[ \t]*(?:\r?\n)*",
    re.DOTALL,
)
_CONTEXT_GENERIC_RE = re.compile(
    r"\A\s*<context>.*?</context>[ \t]*(?:\r?\n)*",
    re.DOTALL,
)

SCHEMA_OBJECTS = (
    "cursors",
    "events",
    "events_fts",
    "events_ai",
    "events_ad",
    "events_au",
)

SCHEMA_STATEMENTS = (
    """
    CREATE TABLE IF NOT EXISTS cursors (
        session_id TEXT PRIMARY KEY,
        journal_path TEXT,
        byte_offset INTEGER NOT NULL,
        file_dev INTEGER,
        file_ino INTEGER,
        prefix_len INTEGER NOT NULL DEFAULT 0,
        prefix_sha256 TEXT,
        updated_at REAL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        session_id TEXT NOT NULL,
        cwd TEXT,
        turn INTEGER,
        ts REAL,
        kind TEXT NOT NULL,
        tool TEXT,
        output_path TEXT,
        text TEXT NOT NULL
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_events_session_turn ON events(session_id, turn)",
    "CREATE INDEX IF NOT EXISTS idx_events_cwd ON events(cwd)",
    "CREATE INDEX IF NOT EXISTS idx_events_kind_ts ON events(kind, ts)",
    """
    CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(
        session_id UNINDEXED,
        cwd UNINDEXED,
        kind UNINDEXED,
        output_path UNINDEXED,
        text,
        content='events',
        content_rowid='id',
        tokenize='porter unicode61'
    )
    """,
    """
    CREATE TRIGGER IF NOT EXISTS events_ai AFTER INSERT ON events BEGIN
        INSERT INTO events_fts(rowid, session_id, cwd, kind, output_path, text)
        VALUES (new.id, new.session_id, new.cwd, new.kind, new.output_path, new.text);
    END
    """,
    """
    CREATE TRIGGER IF NOT EXISTS events_ad AFTER DELETE ON events BEGIN
        INSERT INTO events_fts(events_fts, rowid, session_id, cwd, kind, output_path, text)
        VALUES ('delete', old.id, old.session_id, old.cwd, old.kind, old.output_path, old.text);
    END
    """,
    """
    CREATE TRIGGER IF NOT EXISTS events_au AFTER UPDATE ON events BEGIN
        INSERT INTO events_fts(events_fts, rowid, session_id, cwd, kind, output_path, text)
        VALUES ('delete', old.id, old.session_id, old.cwd, old.kind, old.output_path, old.text);
        INSERT INTO events_fts(rowid, session_id, cwd, kind, output_path, text)
        VALUES (new.id, new.session_id, new.cwd, new.kind, new.output_path, new.text);
    END
    """,
)


def resolve_handz_home() -> Path:
    env_home = os.environ.get("HANDZ_HOME", "").strip()
    if env_home:
        return Path(env_home).expanduser()
    return Path.home() / ".handz"


def resolve_db_path(cli_db: str | None) -> Path:
    if cli_db:
        return Path(cli_db).expanduser()
    env_db = os.environ.get("HANDZ_MEMORY_DB", "").strip()
    if env_db:
        return Path(env_db).expanduser()
    return resolve_handz_home() / "memory.db"


def _rollback_quietly(conn: sqlite3.Connection) -> None:
    if conn.in_transaction:
        try:
            conn.execute("ROLLBACK;")
        except sqlite3.Error:
            pass


def open_db_rw(db_path: Path) -> sqlite3.Connection:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(db_path), timeout=5.0, isolation_level=None)
    conn.execute("PRAGMA busy_timeout=5000;")
    mode_row = conn.execute("PRAGMA journal_mode;").fetchone()
    if not mode_row or str(mode_row[0]).lower() != "wal":
        conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA synchronous=NORMAL;")

    ver_row = conn.execute("PRAGMA user_version;").fetchone()
    schema_version = int(ver_row[0]) if ver_row else 0
    placeholders = ",".join("?" for _ in SCHEMA_OBJECTS)
    existing = {
        row[0]
        for row in conn.execute(
            f"SELECT name FROM sqlite_master WHERE name IN ({placeholders})",
            SCHEMA_OBJECTS,
        )
    }
    if schema_version != SCHEMA_VERSION or len(existing) < len(SCHEMA_OBJECTS):
        conn.execute("BEGIN IMMEDIATE;")
        try:
            if schema_version != SCHEMA_VERSION:
                conn.execute("DROP TRIGGER IF EXISTS events_ai;")
                conn.execute("DROP TRIGGER IF EXISTS events_ad;")
                conn.execute("DROP TRIGGER IF EXISTS events_au;")
                conn.execute("DROP TABLE IF EXISTS events_fts;")
                conn.execute("DROP TABLE IF EXISTS events;")
                conn.execute("DROP TABLE IF EXISTS cursors;")
            for stmt in SCHEMA_STATEMENTS:
                conn.execute(stmt)
            conn.execute(f"PRAGMA user_version = {SCHEMA_VERSION};")
            conn.execute("COMMIT;")
        except Exception:
            _rollback_quietly(conn)
            conn.close()
            raise
    return conn


def open_db_ro(db_path: Path) -> sqlite3.Connection:
    uri = f"file:{quote(str(db_path.resolve()), safe='/')}?mode=ro"
    conn = sqlite3.connect(uri, uri=True, timeout=5.0)
    conn.execute("PRAGMA busy_timeout=5000;")
    return conn


def strip_context_prefix(text: str) -> str:
    """Remove any leading `<context>...</context>` block from Turn 0 user text."""
    if not text.lstrip().startswith("<context>"):
        return text
    match = _CONTEXT_STRUCTURED_RE.match(text)
    if match:
        return text[match.end() :]
    match = _CONTEXT_GENERIC_RE.match(text)
    if match:
        return text[match.end() :]
    return text


def format_tool_call_text(raw_args: Any, tool: str | None) -> str:
    parsed: Any = raw_args
    if isinstance(raw_args, str):
        stripped = raw_args.strip()
        if not stripped:
            return tool or ""
        try:
            parsed = json.loads(stripped)
        except json.JSONDecodeError:
            return stripped

    if isinstance(parsed, dict):
        parts: list[str] = []
        desc = parsed.get("description")
        cmd = parsed.get("command")
        if isinstance(desc, str) and desc.strip():
            parts.append(desc.strip())
        if isinstance(cmd, str) and cmd.strip():
            parts.append(f"$ {cmd.strip()}")
        extras = {
            k: v
            for k, v in parsed.items()
            if k not in ("command", "description", "timeout_s")
        }
        if extras:
            parts.append(json.dumps(extras, ensure_ascii=False))
        if parts:
            return "\n".join(parts)
        return json.dumps(parsed, ensure_ascii=False)

    if parsed is None:
        return tool or ""
    return str(parsed).strip()


def resolve_output_path(
    raw_output: Any,
    session_dir: Path | None,
    outputs_dir: Path | None,
) -> Path | None:
    _ = session_dir  # Strictly confined to outputs_dir; never resolve outside outputs_dir.
    if not isinstance(raw_output, str) or outputs_dir is None:
        return None
    raw = raw_output.strip()
    if not raw or "\x00" in raw:
        return None
    try:
        outputs_root = outputs_dir.resolve()
        raw_path = Path(raw)
        candidate = raw_path if raw_path.is_absolute() else (outputs_root / raw_path)
        resolved = candidate.resolve()
    except (OSError, ValueError):
        return None
    if not resolved.is_relative_to(outputs_root) or resolved == outputs_root:
        return None
    return resolved


def read_output_file(path: Path) -> str:
    """Read up to 512 KiB of a regular plain-text tool output file, stripping ANSI escapes."""
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(path), flags)
    except OSError:
        return ""

    chunks: list[bytes] = []
    remaining = MAX_OUTPUT_BYTES + 1
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return ""
        while remaining > 0:
            chunk = os.read(fd, min(remaining, 65536))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
    except OSError:
        return ""
    finally:
        try:
            os.close(fd)
        except OSError:
            pass

    raw = b"".join(chunks)
    truncated = len(raw) > MAX_OUTPUT_BYTES
    if truncated:
        raw = raw[:MAX_OUTPUT_BYTES]
    if not raw:
        return ""
    if b"\x00" in raw[:BINARY_PROBE_BYTES]:
        return "[binary output omitted]"

    text = raw.decode("utf-8", errors="replace").replace("\x00", "")
    text = ANSI_ESCAPE_RE.sub("", text)
    text = text.replace("\r\n", "\n").replace("\r", "\n").strip()
    if truncated:
        suffix = "…[truncated at 512 KiB]"
        text = f"{text}\n{suffix}" if text else suffix
    return text


def _as_optional_int(val: Any) -> int | None:
    if isinstance(val, int) and not isinstance(val, bool):
        return val
    return None


def _as_optional_float(val: Any) -> float | None:
    if isinstance(val, (int, float)) and not isinstance(val, bool):
        return float(val)
    return None


def extract_event(
    entry: dict[str, Any],
    *,
    session_id: str,
    cwd: str | None,
    session_dir: Path | None,
    outputs_dir: Path | None,
) -> tuple[str, str | None, int | None, float | None, str, str | None, str | None, str] | None:
    """Convert one parsed `journal.jsonl` record into an `events` row tuple."""
    kind = entry.get("kind")
    if not isinstance(kind, str) or kind not in INDEXED_KINDS:
        return None

    turn = _as_optional_int(entry.get("turn"))
    ts = _as_optional_float(entry.get("ts"))
    raw_tool = entry.get("tool")
    tool = raw_tool.strip() if isinstance(raw_tool, str) and raw_tool.strip() else None

    if kind == "user":
        raw_text = entry.get("text")
        if not isinstance(raw_text, str):
            return None
        text = strip_context_prefix(raw_text).strip()
        if not text:
            return None
        return (session_id, cwd, turn, ts, kind, None, None, text)

    if kind == "assistant":
        raw_text = entry.get("text")
        if not isinstance(raw_text, str):
            return None
        text = raw_text.strip()
        if not text:
            return None
        return (session_id, cwd, turn, ts, kind, None, None, text)

    if kind == "tool_call":
        text = format_tool_call_text(entry.get("args"), tool)
        if not text:
            return None
        return (session_id, cwd, turn, ts, kind, tool, None, text)

    # kind == "tool_result"
    out_path_obj = resolve_output_path(entry.get("output"), session_dir, outputs_dir)
    output_path = str(out_path_obj) if out_path_obj is not None else None

    body = read_output_file(out_path_obj) if out_path_obj is not None else None
    if not body:
        inline_text = entry.get("text")
        if isinstance(inline_text, str) and inline_text.strip():
            body = ANSI_ESCAPE_RE.sub("", inline_text).replace("\r\n", "\n").strip()

    exit_code = _as_optional_int(entry.get("exit_code"))
    killed = bool(entry.get("killed"))
    duration_s = _as_optional_float(entry.get("duration_s"))

    meta_parts: list[str] = []
    if killed:
        meta_parts.append("killed")
    if exit_code is not None:
        meta_parts.append(f"exit {exit_code}")
    if duration_s is not None:
        meta_parts.append(f"{duration_s:g}s")
    meta = f"[{', '.join(meta_parts)}]" if meta_parts else ""

    if body and meta:
        text = f"{body}\n{meta}"
    elif body:
        text = body
    elif meta:
        text = f"{tool or 'tool'} {meta}"
    else:
        return None

    return (session_id, cwd, turn, ts, kind, tool, output_path, text)


def _sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _cursor_matches_identity(
    row: tuple[Any, ...],
    *,
    cur_dev: int,
    cur_ino: int,
    head_bytes: bytes,
) -> bool:
    saved_offset = int(row[0])
    saved_dev = row[1]
    saved_ino = row[2]
    saved_plen = int(row[3]) if row[3] is not None else 0
    saved_phash = row[4]

    if saved_dev != cur_dev or saved_ino != cur_ino:
        return False
    if saved_offset == 0:
        return True
    if not isinstance(saved_phash, str) or len(head_bytes) < saved_plen:
        return False
    return _sha256_hex(head_bytes[:saved_plen]) == saved_phash


def index_session(
    conn: sqlite3.Connection,
    *,
    session_id: str,
    journal_path: Path,
    cwd: str | None = None,
    session_dir: Path | None = None,
    outputs_dir: Path | None = None,
) -> int:
    """Incrementally index complete lines from `journal_path` starting at saved byte_offset.

    Tracks `(st_dev, st_ino, prefix_len, prefix_sha256)` alongside `byte_offset` so replacing
    or overwriting a journal with a different same-length file triggers full reindexing.
    """
    try:
        with open(journal_path, "rb") as pre_fh:
            pre_st = os.fstat(pre_fh.fileno())
            pre_head = pre_fh.read(PREFIX_HASH_BYTES)
    except OSError:
        return 0

    # Fast read-only check before acquiring a SQLite write lock.
    pre_row = conn.execute(
        "SELECT byte_offset, file_dev, file_ino, prefix_len, prefix_sha256 "
        "FROM cursors WHERE session_id = ?",
        (session_id,),
    ).fetchone()
    if (
        pre_row is not None
        and int(pre_row[0]) == pre_st.st_size
        and _cursor_matches_identity(
            pre_row,
            cur_dev=pre_st.st_dev,
            cur_ino=pre_st.st_ino,
            head_bytes=pre_head,
        )
    ):
        return 0

    conn.execute("BEGIN IMMEDIATE;")
    try:
        row = conn.execute(
            "SELECT byte_offset, file_dev, file_ino, prefix_len, prefix_sha256 "
            "FROM cursors WHERE session_id = ?",
            (session_id,),
        ).fetchone()
        offset = int(row[0]) if row is not None else 0

        try:
            fh = open(journal_path, "rb")
        except OSError:
            conn.execute("COMMIT;")
            return 0

        with fh:
            st = os.fstat(fh.fileno())
            current_size = st.st_size
            cur_dev = st.st_dev
            cur_ino = st.st_ino
            head_bytes = fh.read(PREFIX_HASH_BYTES)

            identity_ok = row is not None and _cursor_matches_identity(
                row,
                cur_dev=cur_dev,
                cur_ino=cur_ino,
                head_bytes=head_bytes,
            )

            if row is not None and current_size == offset and identity_ok:
                conn.execute("COMMIT;")
                return 0

            reset = False
            if row is not None and (current_size < offset or not identity_ok):
                # Journal was truncated, replaced, or overwritten: drop stale events and re-index from byte 0.
                conn.execute("DELETE FROM events WHERE session_id = ?", (session_id,))
                offset = 0
                reset = True

            new_offset = offset
            rows_to_insert: list[tuple[Any, ...]] = []

            fh.seek(offset)
            while True:
                raw_line = fh.readline()
                if not raw_line:
                    break
                if not raw_line.endswith(b"\n"):
                    # Partial trailing line: leave cursor before it until complete.
                    break
                new_offset += len(raw_line)
                stripped = raw_line.strip()
                if not stripped:
                    continue
                try:
                    entry = json.loads(stripped.decode("utf-8", errors="replace"))
                except json.JSONDecodeError:
                    continue
                if not isinstance(entry, dict):
                    continue
                ev = extract_event(
                    entry,
                    session_id=session_id,
                    cwd=cwd,
                    session_dir=session_dir,
                    outputs_dir=outputs_dir,
                )
                if ev is not None:
                    rows_to_insert.append(ev)

            new_plen = min(new_offset, PREFIX_HASH_BYTES)
            if new_plen > len(head_bytes):
                fh.seek(0)
                head_bytes = fh.read(new_plen)
            new_phash = _sha256_hex(head_bytes[:new_plen])

        if rows_to_insert:
            conn.executemany(
                "INSERT INTO events(session_id, cwd, turn, ts, kind, tool, output_path, text) "
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                rows_to_insert,
            )

        if row is None or reset or new_offset != offset:
            conn.execute(
                "INSERT INTO cursors("
                "session_id, journal_path, byte_offset, file_dev, file_ino, prefix_len, prefix_sha256, updated_at"
                ") VALUES (?, ?, ?, ?, ?, ?, ?, ?) "
                "ON CONFLICT(session_id) DO UPDATE SET "
                "journal_path = excluded.journal_path, "
                "byte_offset = excluded.byte_offset, "
                "file_dev = excluded.file_dev, "
                "file_ino = excluded.file_ino, "
                "prefix_len = excluded.prefix_len, "
                "prefix_sha256 = excluded.prefix_sha256, "
                "updated_at = excluded.updated_at",
                (session_id, str(journal_path), new_offset, cur_dev, cur_ino, new_plen, new_phash, time.time()),
            )

        conn.execute("COMMIT;")
        return len(rows_to_insert)
    except Exception:
        _rollback_quietly(conn)
        raise


def read_session_cwd(session_dir: Path) -> str | None:
    """Resolve `cwd` from `<session_dir>/session.json` (fallback: `config.json`)."""
    for filename, key in (("session.json", "cwd"), ("config.json", "workdir")):
        meta_path = session_dir / filename
        try:
            with open(meta_path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, json.JSONDecodeError):
            continue
        if isinstance(data, dict):
            val = data.get(key)
            if isinstance(val, str) and val.strip() and val.strip() != ".":
                return val.strip()
    return None


def run_hook_mode(db_path: Path) -> int:
    """Read a `post_turn` JSON payload from stdin, index new bytes, and exit 0 quietly."""
    try:
        raw = sys.stdin.read()
        if not raw.strip():
            return 0
        payload = json.loads(raw)
        if not isinstance(payload, dict):
            return 0

        raw_session = payload.get("session")
        raw_session_dir = payload.get("session_dir")
        raw_journal_path = payload.get("journal_path")
        raw_outputs_dir = payload.get("outputs_dir")
        raw_cwd = payload.get("cwd")

        session_dir: Path | None = None
        if isinstance(raw_session_dir, str) and raw_session_dir.strip():
            session_dir = Path(raw_session_dir.strip()).expanduser()
        elif isinstance(raw_session, str) and raw_session.strip():
            session_dir = resolve_handz_home() / "sessions" / raw_session.strip()

        journal_path: Path | None = None
        if isinstance(raw_journal_path, str) and raw_journal_path.strip():
            journal_path = Path(raw_journal_path.strip()).expanduser()
        elif session_dir is not None:
            journal_path = session_dir / "log" / "journal.jsonl"

        if journal_path is None or not journal_path.is_file():
            return 0

        if session_dir is None and journal_path.parent.name == "log":
            session_dir = journal_path.parent.parent

        if isinstance(raw_session, str) and raw_session.strip():
            session_id = raw_session.strip()
        elif session_dir is not None:
            session_id = session_dir.name
        else:
            session_id = journal_path.parent.name or "unknown"

        outputs_dir: Path | None = None
        if isinstance(raw_outputs_dir, str) and raw_outputs_dir.strip():
            outputs_dir = Path(raw_outputs_dir.strip()).expanduser()
        elif session_dir is not None:
            outputs_dir = session_dir / "log" / "outputs"
        else:
            outputs_dir = journal_path.parent / "outputs"

        cwd: str | None = None
        if isinstance(raw_cwd, str) and raw_cwd.strip():
            cwd = raw_cwd.strip()
        elif session_dir is not None:
            cwd = read_session_cwd(session_dir)

        conn = open_db_rw(db_path)
        try:
            index_session(
                conn,
                session_id=session_id,
                journal_path=journal_path,
                cwd=cwd,
                session_dir=session_dir,
                outputs_dir=outputs_dir,
            )
        finally:
            conn.close()
    except Exception as exc:
        if os.environ.get("HANDZ_MEMORY_DEBUG"):
            sys.stderr.write(f"[index_memory] {exc}\n")
    return 0


def run_backfill_mode(db_path: Path, sessions_dir_arg: str) -> int:
    """Scan all session directories and incrementally index new journal bytes."""
    explicit = bool(sessions_dir_arg)
    sessions_dir = (
        Path(sessions_dir_arg).expanduser()
        if explicit
        else resolve_handz_home() / "sessions"
    )
    if not sessions_dir.is_dir():
        sys.stderr.write(f"Sessions directory not found: {sessions_dir}\n")
        return 1 if explicit else 0

    conn = open_db_rw(db_path)
    sessions_seen = 0
    sessions_updated = 0
    total_events = 0
    try:
        for entry in sorted(sessions_dir.iterdir()):
            if not entry.is_dir():
                continue
            journal_path = entry / "log" / "journal.jsonl"
            if not journal_path.is_file():
                continue
            sessions_seen += 1
            added = index_session(
                conn,
                session_id=entry.name,
                journal_path=journal_path,
                cwd=read_session_cwd(entry),
                session_dir=entry,
                outputs_dir=entry / "log" / "outputs",
            )
            if added > 0:
                sessions_updated += 1
                total_events += added
    finally:
        conn.close()

    print(
        f"Indexed +{total_events} event(s) across "
        f"{sessions_updated}/{sessions_seen} session(s) -> {db_path}"
    )
    return 0


def run_query_mode(
    db_path: Path,
    query: str,
    *,
    cwd: str | None,
    kind: str | None,
    limit: int,
) -> int:
    """Run a BM25-ranked FTS5 query and print compact hits with snippets."""
    if not db_path.is_file():
        sys.stderr.write(f"Memory database not found: {db_path} (run --backfill first)\n")
        return 1

    conn = open_db_ro(db_path)
    try:
        rows = conn.execute(
            """
            SELECT
                e.session_id,
                e.turn,
                e.kind,
                bm25(events_fts) AS score,
                e.cwd,
                e.output_path,
                snippet(events_fts, 4, '[', ']', '…', 24) AS snip
            FROM events_fts
            JOIN events e ON e.id = events_fts.rowid
            WHERE events_fts MATCH ?
              AND (? IS NULL OR instr(lower(COALESCE(e.cwd, '')), lower(?)) > 0)
              AND (? IS NULL OR e.kind = ?)
            ORDER BY score
            LIMIT ?
            """,
            (query, cwd, cwd, kind, kind, max(1, limit)),
        ).fetchall()
    except sqlite3.OperationalError as exc:
        sys.stderr.write(
            f"FTS5 query error: {exc}\n"
            "Tip: wrap punctuation or paths in double quotes, e.g. --query '\"wire-cache\"'\n"
        )
        return 1
    finally:
        conn.close()

    for session_id, turn, ev_kind, score, ev_cwd, output_path, snip in rows:
        turn_str = f"t{turn}" if turn is not None else "t-"
        cwd_str = ev_cwd or "-"
        out_str = output_path or "-"
        clean_snip = " ".join((snip or "").split())
        print(f"[{session_id} | {turn_str} | {ev_kind} | {score:.2f} | {cwd_str} | {out_str}]")
        if clean_snip:
            print(f"  {clean_snip}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Zero-dependency SQLite FTS5 memory indexer & searcher for handz sessions. "
            "With no flags, reads a `post_turn` hook JSON payload from stdin."
        )
    )
    parser.add_argument(
        "--db",
        default=None,
        help=(
            "Path to SQLite database "
            "(default: $HANDZ_MEMORY_DB, $HANDZ_HOME/memory.db, or ~/.handz/memory.db)"
        ),
    )
    parser.add_argument(
        "--backfill",
        nargs="?",
        const="",
        default=None,
        metavar="SESSIONS_DIR",
        help=(
            "Incrementally index all existing sessions under SESSIONS_DIR "
            "(default: $HANDZ_HOME/sessions or ~/.handz/sessions)"
        ),
    )
    parser.add_argument(
        "--query",
        default=None,
        metavar="FTS5_QUERY",
        help="Run a BM25-ranked FTS5 search against the memory database",
    )
    parser.add_argument(
        "--cwd",
        default=None,
        metavar="SUBSTR",
        help="Filter --query hits to sessions whose cwd contains SUBSTR (case-insensitive)",
    )
    parser.add_argument(
        "--kind",
        choices=sorted(INDEXED_KINDS),
        default=None,
        help="Optional event kind filter for --query",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=20,
        help="Maximum number of --query hits to print (default: 20)",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    db_path = resolve_db_path(args.db)

    if args.backfill is None and args.query is None:
        return run_hook_mode(db_path)

    rc = 0
    if args.backfill is not None:
        rc = run_backfill_mode(db_path, args.backfill)
        if rc != 0:
            return rc

    if args.query is not None:
        rc = run_query_mode(
            db_path,
            args.query,
            cwd=args.cwd,
            kind=args.kind,
            limit=args.limit,
        )
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
