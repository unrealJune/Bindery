"""Durable state, in SQLite, on the plugin's own private volume.

Unlike the FanFicFare plugin — whose scratch is disposable — Hedgerow has to remember
things across restarts: which channel is bound to which work, every chapter it has ingested
and *which source supplied it first*, and any manual ordering the user has imposed. That
lives here, under `data/`, next to but never mixed with the per-job scratch under `jobs/`.

This is the plugin's own volume. It is not shared with the host, so the one rule still
holds: artifacts still travel to Bindery over HTTP, and nothing here is a shared mount.
"""

from __future__ import annotations

import json
import os
import sqlite3
import threading
import time
from dataclasses import dataclass
from typing import Iterable, List, Optional

from . import urls as urls_module

WORKDIR = os.environ.get("BINDERY_PLUGIN_WORKDIR") or "/work"
DATA_DIR = os.path.join(WORKDIR, "data")
DB_PATH = os.path.join(DATA_DIR, "hedgerow.db")

# Stored verbatim on every chapter so first-seen precedence can be shown in the UI and never
# silently rewritten. 'base' is the book Bindery fetched through another plugin and handed
# over to supplement (protocol 3.9); 'royalroad' is what the old built-in FanFicFare scrape
# ingested, kept so those chapters still say where they came from.
SOURCE_BASE = "base"
SOURCE_ROYALROAD = "royalroad"
SOURCE_DISCORD = "discord"

# Which parser version the stored `chapter_key` values were computed with. See
# `reindex_chapters`.
SETTING_KEY_VERSION = "chapter_key_version"

SCHEMA = """
CREATE TABLE IF NOT EXISTS settings (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS works (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    source_url    TEXT UNIQUE,          -- the Royal Road fiction URL, when known
    hedgerow_url  TEXT,                 -- the hungryshedgerow.net mirror, when known
    source_id     TEXT,                 -- stable identity, e.g. rr:12345
    title         TEXT NOT NULL DEFAULT 'Untitled',
    author        TEXT NOT NULL DEFAULT '',
    created       REAL NOT NULL
);

-- Further URLs a work is known by: the ones Bindery has handed it over as, and any an admin
-- linked by hand. Stored normalized (urls.normalize), so two spellings are one row.
CREATE TABLE IF NOT EXISTS work_urls (
    url     TEXT PRIMARY KEY,
    work_id INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS channel_bindings (
    channel_id TEXT PRIMARY KEY,
    work_id    INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    bound_at   REAL NOT NULL
);

CREATE TABLE IF NOT EXISTS chapters (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    work_id       INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    chapter_key   TEXT NOT NULL,        -- identity for first-seen dedup
    source        TEXT NOT NULL,        -- source that FIRST supplied this chapter
    title         TEXT NOT NULL,
    arc           INTEGER,              -- parsed 'arc' of arc.part, when present
    part          INTEGER,              -- parsed 'part' of arc.part, when present
    published     TEXT,                 -- RFC3339, from Royal Road, when present
    discord_ts    REAL,                 -- Discord message timestamp, when present
    pinned_number REAL,                 -- manual explicit number, overrides parsing
    manual_order  INTEGER,              -- manual drag-and-drop rank, overrides everything
    body_html     TEXT NOT NULL DEFAULT '',
    first_seen    REAL NOT NULL,
    UNIQUE(work_id, chapter_key)
);

-- Each Discord EPUB the bot read for a work, so the next supplement can say in the book's
-- fetch log what arrived and what it added. `reported` is set once a supplement has.
CREATE TABLE IF NOT EXISTS ingests (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    work_id    INTEGER NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    filename   TEXT NOT NULL DEFAULT '',
    discord_ts REAL,
    received   REAL NOT NULL,
    chapters   INTEGER NOT NULL DEFAULT 0,   -- chapters in the file
    added      TEXT NOT NULL DEFAULT '[]',   -- JSON: titles of the chapters it added
    reported   REAL
);
"""


@dataclass
class Work:
    id: int
    source_url: Optional[str]
    hedgerow_url: Optional[str]
    source_id: Optional[str]
    title: str
    author: str
    # The URL Bindery files the book under — what a change hint has to name (protocol 3.7).
    bindery_url: Optional[str] = None
    # The Bindery book this work was set up for (protocol 3.9 setup), by its opaque id. How a
    # handed-over book is recognised first, whatever URL it was fetched from.
    bindery_book: Optional[str] = None


@dataclass
class Ingest:
    id: int
    work_id: int
    filename: str
    discord_ts: Optional[float]
    received: float
    chapters: int
    added: list


@dataclass
class Chapter:
    id: int
    work_id: int
    chapter_key: str
    source: str
    title: str
    arc: Optional[int]
    part: Optional[int]
    published: Optional[str]
    discord_ts: Optional[float]
    pinned_number: Optional[float]
    manual_order: Optional[int]
    first_seen: float


class Store:
    """A thin, synchronous SQLite wrapper.

    Every call is short and I/O-bound against a local file, so it runs on whatever thread
    calls it under a single lock rather than dragging in an async driver. The lock is what
    lets the Discord bot's event loop and the request handlers share one connection safely.
    """

    def __init__(self, db_path: str = DB_PATH):
        os.makedirs(os.path.dirname(db_path), exist_ok=True)
        self._lock = threading.Lock()
        self._db = sqlite3.connect(db_path, check_same_thread=False)
        self._db.row_factory = sqlite3.Row
        self._db.execute("PRAGMA journal_mode=WAL")
        self._db.execute("PRAGMA foreign_keys=ON")
        with self._lock:
            self._db.executescript(SCHEMA)
            columns = {row["name"] for row in self._db.execute("PRAGMA table_info(works)")}
            if "bindery_url" not in columns:
                self._db.execute("ALTER TABLE works ADD COLUMN bindery_url TEXT")
            if "bindery_book" not in columns:
                self._db.execute("ALTER TABLE works ADD COLUMN bindery_book TEXT")
            self._db.commit()

    # ------------------------------------------------------------ settings

    def get_setting(self, key: str) -> Optional[str]:
        with self._lock:
            row = self._db.execute("SELECT value FROM settings WHERE key=?", (key,)).fetchone()
        return row["value"] if row else None

    def set_setting(self, key: str, value: str) -> None:
        with self._lock:
            self._db.execute(
                "INSERT INTO settings(key, value) VALUES(?, ?) "
                "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                (key, value),
            )
            self._db.commit()

    # ------------------------------------------------------------ works

    def get_or_create_work(
        self,
        *,
        source_url: Optional[str] = None,
        hedgerow_url: Optional[str] = None,
        source_id: Optional[str] = None,
        title: str = "Untitled",
        author: str = "",
    ) -> Work:
        with self._lock:
            row = None
            if source_url:
                row = self._db.execute(
                    "SELECT * FROM works WHERE source_url=?", (source_url,)
                ).fetchone()
            if row is None and hedgerow_url:
                row = self._db.execute(
                    "SELECT * FROM works WHERE hedgerow_url=?", (hedgerow_url,)
                ).fetchone()
            if row is None:
                cur = self._db.execute(
                    "INSERT INTO works(source_url, hedgerow_url, source_id, title, author, created) "
                    "VALUES(?, ?, ?, ?, ?, ?)",
                    (source_url, hedgerow_url, source_id, title, author, time.time()),
                )
                self._db.commit()
                row = self._db.execute("SELECT * FROM works WHERE id=?", (cur.lastrowid,)).fetchone()
            return _work(row)

    def update_work(self, work_id: int, *, title: Optional[str] = None,
                    author: Optional[str] = None, source_id: Optional[str] = None) -> None:
        sets, params = [], []
        if title:
            sets.append("title=?"); params.append(title)
        if author is not None:
            sets.append("author=?"); params.append(author)
        if source_id:
            sets.append("source_id=?"); params.append(source_id)
        if not sets:
            return
        params.append(work_id)
        with self._lock:
            self._db.execute(f"UPDATE works SET {', '.join(sets)} WHERE id=?", params)
            self._db.commit()

    def get_work(self, work_id: int) -> Optional[Work]:
        with self._lock:
            row = self._db.execute("SELECT * FROM works WHERE id=?", (work_id,)).fetchone()
        return _work(row) if row else None

    def list_works(self, query: str = "") -> list[Work]:
        with self._lock:
            rows = self._db.execute("SELECT * FROM works ORDER BY created").fetchall()
        term = query.strip().casefold()
        return [_work(r) for r in rows
                if not term or term in r["title"].casefold() or term in r["author"].casefold()]

    def find_work(self, *, source_url: Optional[str] = None,
                  hedgerow_url: Optional[str] = None) -> Optional[Work]:
        """An existing work by either of its URLs, without creating one."""
        with self._lock:
            row = None
            if source_url:
                row = self._db.execute(
                    "SELECT * FROM works WHERE source_url=?", (source_url,)
                ).fetchone()
            if row is None and hedgerow_url:
                row = self._db.execute(
                    "SELECT * FROM works WHERE hedgerow_url=?", (hedgerow_url,)
                ).fetchone()
        return _work(row) if row else None

    def find_work_by_urls(self, candidates: Iterable[Optional[str]]) -> Optional[Work]:
        """The work any of these URLs names — its mirror URL, a legacy key, or an alias.

        Compared normalized on both sides, so a stored mirror URL with a trailing slash and a
        handed-over one without are the same work. A title is never consulted: two serials can
        share one, and a supplement that guessed would rewrite the wrong book.
        """
        wanted = urls_module.all_normalized(candidates)
        if not wanted:
            return None
        with self._lock:
            for key in wanted:
                row = self._db.execute(
                    "SELECT works.* FROM work_urls JOIN works ON works.id = work_urls.work_id "
                    "WHERE work_urls.url=?", (key,)).fetchone()
                if row:
                    return _work(row)
            rows = self._db.execute("SELECT * FROM works ORDER BY id").fetchall()
        for key in wanted:
            for row in rows:
                known = [row["source_url"], row["hedgerow_url"], row["bindery_url"]]
                if key in urls_module.all_normalized(known):
                    return _work(row)
        return None

    def find_work_by_book(self, book: Optional[str]) -> Optional[Work]:
        """The work a Bindery book was set up for, by the book's id (protocol 3.9 setup)."""
        if not book:
            return None
        with self._lock:
            row = self._db.execute("SELECT * FROM works WHERE bindery_book=?", (book,)).fetchone()
        return _work(row) if row else None

    def set_work_book(self, work_id: int, book: str) -> None:
        """Set a work up for a Bindery book. A book is set up for one work: any other lets go.

        That is the book's own setup being changed by the admin who opened its page, not one
        work taking from another — the chapters stay with the work that ingested them.
        """
        with self._lock:
            self._db.execute("UPDATE works SET bindery_book=NULL WHERE bindery_book=? AND id<>?",
                             (book, work_id))
            self._db.execute("UPDATE works SET bindery_book=? WHERE id=?", (book, work_id))
            self._db.commit()

    def create_work(self, *, title: str, author: str = "") -> Work:
        """A new, empty work with no URL: one set up straight from a Bindery book."""
        with self._lock:
            cur = self._db.execute(
                "INSERT INTO works(source_url, hedgerow_url, source_id, title, author, created) "
                "VALUES(NULL, NULL, NULL, ?, ?, ?)",
                ((title or "Untitled").strip() or "Untitled", (author or "").strip(), time.time()),
            )
            self._db.commit()
            work_id = cur.lastrowid
        return self.get_work(int(work_id))  # type: ignore[return-value]

    def channels_of(self, work_id: int) -> list[str]:
        """The channels feeding a work, oldest binding first."""
        with self._lock:
            rows = self._db.execute(
                "SELECT channel_id FROM channel_bindings WHERE work_id=? ORDER BY bound_at",
                (work_id,)).fetchall()
        return [r["channel_id"] for r in rows]

    def work_for_url(self, url: str) -> Work:
        """The work a posted or claimed URL names, created if new.

        A mirror URL keys by itself; anything else is an alias of nothing yet, so it becomes a
        work of its own.
        """
        existing = self.find_work_by_urls([url])
        if existing:
            return existing
        if urls_module.is_hedgerow(url):
            return self.get_or_create_work(hedgerow_url=urls_module.normalize(url))
        work = self.get_or_create_work(hedgerow_url=None)
        self.add_urls(work.id, [url])
        return work

    def add_urls(self, work_id: int, candidates: Iterable[Optional[str]]) -> List[str]:
        """Record further URLs for a work. Returns the ones that were new.

        A URL already naming a *different* work is left with it — moving it would silently
        merge two works' chapters. That includes a work's own source and mirror columns, not
        only the alias table: a mirror URL a channel was bound by is that work's.
        """
        keys = [key for key in urls_module.all_normalized(candidates)
                if (owner := self.find_work_by_urls([key])) is None or owner.id == work_id]
        added = []
        with self._lock:
            for key in keys:
                cur = self._db.execute(
                    "INSERT INTO work_urls(url, work_id) VALUES(?, ?) ON CONFLICT(url) DO NOTHING",
                    (key, work_id))
                if cur.rowcount:
                    added.append(key)
            self._db.commit()
        return added

    def work_urls(self, work_id: int) -> List[str]:
        with self._lock:
            rows = self._db.execute(
                "SELECT url FROM work_urls WHERE work_id=? ORDER BY url", (work_id,)).fetchall()
        return [row["url"] for row in rows]

    def set_bindery_url(self, work_id: int, url: Optional[str]) -> None:
        if not url:
            return
        with self._lock:
            self._db.execute("UPDATE works SET bindery_url=? WHERE id=?", (url, work_id))
            self._db.commit()

    def delete_work(self, work_id: int) -> bool:
        """Forget a work entirely: its chapters and channel bindings go with it.

        `PRAGMA foreign_keys=ON` plus the ON DELETE CASCADE clauses in the schema are what
        make that one statement rather than three, and what stops a chapter surviving the
        work it belonged to. Nothing here reaches into Bindery: a book already filed in the
        library stays filed, because the library is not this plugin's to edit.
        """
        with self._lock:
            cur = self._db.execute("DELETE FROM works WHERE id=?", (work_id,))
            self._db.commit()
            return cur.rowcount > 0

    # ------------------------------------------------------------ ingests

    def record_ingest(self, *, work_id: int, filename: str, discord_ts: Optional[float],
                      chapters: int, added: list) -> None:
        """Note a Discord EPUB the bot read for a work, whether or not it added anything."""
        with self._lock:
            self._db.execute(
                "INSERT INTO ingests(work_id, filename, discord_ts, received, chapters, added) "
                "VALUES(?, ?, ?, ?, ?, ?)",
                (work_id, filename or "", discord_ts, time.time(), chapters,
                 json.dumps([str(t) for t in added], ensure_ascii=False)),
            )
            self._db.commit()

    def unreported_ingests(self, work_id: int) -> list[Ingest]:
        """The EPUBs no supplement has told Bindery about yet, oldest first."""
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM ingests WHERE work_id=? AND reported IS NULL ORDER BY received, id",
                (work_id,),
            ).fetchall()
        return [Ingest(id=r["id"], work_id=r["work_id"], filename=r["filename"],
                       discord_ts=r["discord_ts"], received=r["received"],
                       chapters=r["chapters"], added=_json_list(r["added"])) for r in rows]

    def mark_ingests_reported(self, ids: list[int]) -> None:
        if not ids:
            return
        with self._lock:
            self._db.executemany("UPDATE ingests SET reported=? WHERE id=?",
                                 [(time.time(), i) for i in ids])
            self._db.commit()

    # ------------------------------------------------------------ bindings

    def bind_channel(self, channel_id: str, work_id: int) -> None:
        with self._lock:
            self._db.execute(
                "INSERT INTO channel_bindings(channel_id, work_id, bound_at) VALUES(?, ?, ?) "
                "ON CONFLICT(channel_id) DO UPDATE SET work_id=excluded.work_id, bound_at=excluded.bound_at",
                (channel_id, work_id, time.time()),
            )
            self._db.commit()

    def work_for_channel(self, channel_id: str) -> Optional[int]:
        with self._lock:
            row = self._db.execute(
                "SELECT work_id FROM channel_bindings WHERE channel_id=?", (channel_id,)
            ).fetchone()
        return int(row["work_id"]) if row else None

    def unbind_channel(self, channel_id: str) -> bool:
        """Stop watching a channel's forwarded EPUBs. Chapters already ingested stay."""
        with self._lock:
            cur = self._db.execute("DELETE FROM channel_bindings WHERE channel_id=?", (channel_id,))
            self._db.commit()
            return cur.rowcount > 0

    def bindings(self) -> list[dict]:
        with self._lock:
            rows = self._db.execute(
                "SELECT b.channel_id, b.work_id, b.bound_at, w.title "
                "FROM channel_bindings b JOIN works w ON w.id = b.work_id ORDER BY b.bound_at"
            ).fetchall()
        return [dict(r) for r in rows]

    # ------------------------------------------------------------ chapters

    def ingest_chapter(
        self,
        *,
        work_id: int,
        chapter_key: str,
        source: str,
        title: str,
        body_html: str,
        arc: Optional[int] = None,
        part: Optional[int] = None,
        published: Optional[str] = None,
        discord_ts: Optional[float] = None,
    ) -> bool:
        """Insert a chapter, keeping first-seen precedence.

        The `UNIQUE(work_id, chapter_key)` clause plus `ON CONFLICT DO NOTHING` is the whole
        of the first-seen rule: whichever source supplies a chapter first owns it, and a
        later supply of the same chapter — from the other source — is dropped, not merged
        over. Returns True when this call was the one that inserted.
        """
        with self._lock:
            cur = self._db.execute(
                "INSERT INTO chapters(work_id, chapter_key, source, title, arc, part, "
                "published, discord_ts, body_html, first_seen) "
                "VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?) "
                "ON CONFLICT(work_id, chapter_key) DO NOTHING",
                (work_id, chapter_key, source, title, arc, part, published, discord_ts,
                 body_html, time.time()),
            )
            self._db.commit()
            return cur.rowcount > 0

    def list_chapters(self, work_id: int) -> list[Chapter]:
        with self._lock:
            rows = self._db.execute(
                "SELECT * FROM chapters WHERE work_id=?", (work_id,)
            ).fetchall()
        return [_chapter(r) for r in rows]

    def chapter_body(self, chapter_id: int) -> str:
        with self._lock:
            row = self._db.execute(
                "SELECT body_html FROM chapters WHERE id=?", (chapter_id,)
            ).fetchone()
        return row["body_html"] if row else ""

    def reindex_chapters(self, key_of, number_of, *, version: str) -> int:
        """Recompute every stored chapter's key and number after a parser change.

        The `chapter_key` a chapter was stored under is whatever the parser said at the time,
        and improving the parser silently changes that answer. Without this, the next scrape
        would find none of its keys and re-ingest the whole back catalogue as duplicates —
        which is exactly what the UNIQUE constraint was meant to prevent.

        Runs once per parser version, guarded by a setting, and keeps the earliest-seen row
        when a smarter parser collapses two rows onto one key. Returns rows rewritten.
        """
        if self.get_setting(SETTING_KEY_VERSION) == version:
            return 0

        with self._lock:
            rows = self._db.execute(
                "SELECT id, work_id, chapter_key, title FROM chapters "
                "ORDER BY work_id, first_seen, id"
            ).fetchall()

            try:
                # Park every row on a temporary, globally unique key before assigning the
                # real ones. Rewriting in place collides with UNIQUE(work_id, chapter_key)
                # the moment one row's new key is a key another row has not yet given up.
                self._db.execute("UPDATE chapters SET chapter_key = '#' || id")

                seen: dict[tuple[int, str], int] = {}
                rewritten = 0

                for row in rows:
                    work_id, chapter_id = int(row["work_id"]), int(row["id"])
                    key = key_of(row["title"])
                    arc, part = number_of(row["title"])

                    if (work_id, key) in seen:
                        # First-seen precedence again, one level up: two rows the old parser
                        # told apart are now one chapter, and the older row is the one that
                        # owns it.
                        self._db.execute("DELETE FROM chapters WHERE id=?", (chapter_id,))
                        continue

                    seen[(work_id, key)] = chapter_id

                    if key != row["chapter_key"]:
                        rewritten += 1

                    self._db.execute(
                        "UPDATE chapters SET chapter_key=?, arc=?, part=? WHERE id=?",
                        (key, arc, part, chapter_id),
                    )

                self._db.execute(
                    "INSERT INTO settings(key, value) VALUES(?, ?) "
                    "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                    (SETTING_KEY_VERSION, version),
                )
                self._db.commit()
            except Exception:
                # All or nothing. Half-parked keys would be worse than the old ones, and the
                # guard setting is written in the same transaction so a failure retries next
                # boot rather than being silently marked done.
                self._db.rollback()
                raise

        return rewritten

    def set_manual_order(self, work_id: int, ordered_ids: Iterable[int]) -> None:
        with self._lock:
            for rank, chapter_id in enumerate(ordered_ids):
                self._db.execute(
                    "UPDATE chapters SET manual_order=? WHERE id=? AND work_id=?",
                    (rank, int(chapter_id), work_id),
                )
            self._db.commit()

    def set_pin(self, work_id: int, chapter_id: int, number: Optional[float]) -> None:
        with self._lock:
            self._db.execute(
                "UPDATE chapters SET pinned_number=? WHERE id=? AND work_id=?",
                (number, chapter_id, work_id),
            )
            self._db.commit()

    def delete_chapter(self, work_id: int, chapter_id: int) -> bool:
        """Drop one ingested chapter, so the source that supplies it next owns it again."""
        with self._lock:
            cur = self._db.execute(
                "DELETE FROM chapters WHERE id=? AND work_id=?", (chapter_id, work_id)
            )
            self._db.commit()
            return cur.rowcount > 0

    def clear_overrides(self, work_id: int) -> None:
        with self._lock:
            self._db.execute(
                "UPDATE chapters SET manual_order=NULL, pinned_number=NULL WHERE work_id=?",
                (work_id,),
            )
            self._db.commit()


def _work(row: sqlite3.Row) -> Work:
    return Work(
        id=int(row["id"]),
        source_url=row["source_url"],
        hedgerow_url=row["hedgerow_url"],
        source_id=row["source_id"],
        title=row["title"],
        author=row["author"],
        bindery_url=row["bindery_url"] if "bindery_url" in row.keys() else None,
        bindery_book=row["bindery_book"] if "bindery_book" in row.keys() else None,
    )


def _chapter(row: sqlite3.Row) -> Chapter:
    return Chapter(
        id=int(row["id"]),
        work_id=int(row["work_id"]),
        chapter_key=row["chapter_key"],
        source=row["source"],
        title=row["title"],
        arc=row["arc"],
        part=row["part"],
        published=row["published"],
        discord_ts=row["discord_ts"],
        pinned_number=row["pinned_number"],
        manual_order=row["manual_order"],
        first_seen=row["first_seen"],
    )


def _json_list(raw: Optional[str]) -> list:
    try:
        value = json.loads(raw or "[]")
    except (TypeError, ValueError):
        return []
    return value if isinstance(value, list) else []
