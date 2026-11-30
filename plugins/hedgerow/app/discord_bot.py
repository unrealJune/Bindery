"""The Discord side: a bot that turns forwarded advance-copy EPUBs into ingested chapters.

It runs as an asyncio task inside the plugin's own event loop — not a second process — and
it is entirely optional. With no token configured the manager stays dormant, `/healthz`
still answers, and books are handed back exactly as they arrived. That graceful-degradation
property is a hard requirement, so every entry point here tolerates a missing library and a
missing token.

Two Discord specifics drive the shape of this file:

- **Forwarded messages** carry their real payload under `message_snapshots[]`, each snapshot
  with its own attachments. Both the message's own attachments and every snapshot's are
  checked, or forwarded EPUBs would be silently missed.
- **CDN attachment URLs are signed and expire** (~24h). The bytes are read on receipt and
  stored in the durable DB; a CDN URL is never persisted in the hope it still resolves later.
"""

from __future__ import annotations

import asyncio
import logging
import os
import re
import tempfile
import time
from typing import List, Optional, Set

from . import epub, merge, notify, urls
from .store import DATA_DIR, SOURCE_DISCORD, Store

log = logging.getLogger("bindery.hedgerow")

SETTING_TOKEN = "discord_token"
SETTING_CHANNELS = "discord_channels"
# Per channel, the newest message the bot has handled: where a catch-up resumes.
SETTING_LAST_MESSAGE = "last_message:"

# Discord only delivers messages while the bot is connected; anything posted during a
# restart or an outage is never pushed again. So on every (re)connect, and hourly after, the
# bot reads back what each watched channel received since the last message it handled.
CATCH_UP_SECONDS = 3600.0
# How far back a catch-up reads: per channel, and on the very first run (no marker yet).
CATCH_UP_LIMIT = 200
FIRST_CATCH_UP_LIMIT = 50

# A URL posted in a watched channel binds it to that work: a page on the author's site.
# Matched in free text, so a URL inside a sentence still counts.
_WORK_URL = urls.IN_TEXT_RE


class BotManager:
    """Owns the bot's lifecycle and reflects config changes without a restart.

    Config reaches a plugin per request, but a chat bot has to run continuously, so the last
    token and channel list are persisted in the store and reloaded at boot. Applying a new
    token tears the old client down and starts a fresh one; clearing it stops the bot.
    """

    def __init__(self, store: Store, notifier=None):
        self._store = store
        self._notifier = notifier
        self._token: Optional[str] = None
        self._channels: Set[str] = set()
        self._task: Optional[asyncio.Task] = None
        self._client = None
        self._sweeper: Optional[asyncio.Task] = None
        self._last_catch_up: Optional[float] = None
        self._status = "disabled"
        self._detail = "no bot token configured"
        self._user: Optional[str] = None

    # ------------------------------------------------------------ lifecycle

    async def start_from_persisted(self) -> None:
        """At boot, revive whatever was last configured — persisted value or env fallback."""
        token = self._store.get_setting(SETTING_TOKEN) or os.environ.get("HEDGEROW_DISCORD_TOKEN")
        channels = self._store.get_setting(SETTING_CHANNELS) or os.environ.get("HEDGEROW_DISCORD_CHANNELS", "")
        await self.apply_config(token, _split_channels(channels), persist=False)

    async def apply_config(self, token: Optional[str], channels, *, persist: bool = True) -> None:
        token = (token or "").strip() or None
        channel_set = {c.strip() for c in channels if str(c).strip()} if channels else set()

        if persist:
            self._store.set_setting(SETTING_TOKEN, token or "")
            self._store.set_setting(SETTING_CHANNELS, ",".join(sorted(channel_set)))

        # Channels can change hot; a token change means a new session.
        self._channels = channel_set
        if token == self._token and self._task and not self._task.done():
            return
        self._token = token
        await self._restart()

    async def _restart(self) -> None:
        await self.stop()
        if not self._token:
            self._status, self._detail = "disabled", "no bot token configured"
            return
        try:
            import discord  # noqa: F401  — imported lazily so a tokenless plugin needs no dep
        except Exception as exc:
            self._status, self._detail = "error", f"discord.py not installed: {exc}"
            log.warning("Discord bot requested but discord.py is unavailable: %s", exc)
            return
        self._status, self._detail = "connecting", "starting Discord client"
        self._task = asyncio.create_task(self._run(), name="hedgerow-discord")

    async def stop(self) -> None:
        if self._sweeper is not None:
            self._sweeper.cancel()
            with _suppress(asyncio.CancelledError):
                await self._sweeper
            self._sweeper = None
        if self._client is not None:
            with _suppress():
                await self._client.close()
            self._client = None
        if self._task is not None:
            self._task.cancel()
            with _suppress(asyncio.CancelledError):
                await self._task
            self._task = None

    # ------------------------------------------------------------ the bot

    async def _run(self) -> None:
        import discord

        intents = discord.Intents.default()
        intents.message_content = True  # privileged: required to read the work URLs people post
        client = discord.Client(intents=intents)
        self._client = client

        @client.event
        async def on_ready():
            self._status = "connected"
            self._user = str(client.user)
            self._detail = f"connected as {self._user}"
            log.info("Discord bot connected as %s", self._user)
            # on_ready fires again after every reconnect: the sweep restarts, so the first
            # thing it does is read back whatever was posted while the bot was away.
            if self._sweeper is not None:
                self._sweeper.cancel()
            self._sweeper = asyncio.create_task(self._sweep_forever(client), name="hedgerow-catch-up")

        @client.event
        async def on_message(message):
            with _suppress():
                await self._handle(message)

        try:
            await client.start(self._token)  # type: ignore[arg-type]
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            # Never leak the token, only the failure class.
            self._status, self._detail = "error", f"{type(exc).__name__}"
            log.warning("Discord bot stopped: %s", type(exc).__name__)

    # ------------------------------------------------------------ catching up

    async def _sweep_forever(self, client) -> None:
        while True:
            try:
                await self.catch_up(client)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                log.warning("Discord catch-up failed: %s", type(exc).__name__)
            await asyncio.sleep(CATCH_UP_SECONDS)

    async def catch_up(self, client) -> int:
        """Handle every message each watched channel got since the last one handled.

        Returns how many messages were read. Idempotent: chapters are keyed, so a message the
        live handler also saw adds nothing, and the fetch log only hears about files that
        added something. A catch-up never binds a channel from an old URL post — binding is
        setup's job — it only ingests EPUBs.
        """
        read = 0
        for channel_id in sorted(self._channels):
            channel = client.get_channel(int(channel_id))
            if channel is None:
                with _suppress():
                    channel = await client.fetch_channel(int(channel_id))
            if channel is None:
                continue
            last = self._store.get_setting(SETTING_LAST_MESSAGE + channel_id)
            if last:
                history = channel.history(after=_Snowflake(int(last)), oldest_first=True, limit=CATCH_UP_LIMIT)
                messages = [message async for message in history]
            else:
                messages = [message async for message in channel.history(limit=FIRST_CATCH_UP_LIMIT)]
                messages.reverse()  # newest-first without `after`; handle oldest first
            for message in messages:
                await self._handle(message, catching_up=True)
            read += len(messages)
        self._last_catch_up = time.time()
        if read:
            log.info("Discord catch-up read %d message(s)", read)
        return read

    def _remember(self, channel_id: str, message) -> None:
        """Move the channel's marker forward to this message, never back."""
        message_id = getattr(message, "id", None)
        if not isinstance(message_id, int):
            return
        key = SETTING_LAST_MESSAGE + channel_id
        current = self._store.get_setting(key)
        if not current or int(current) < message_id:
            self._store.set_setting(key, str(message_id))

    # ------------------------------------------------------------ messages

    async def _handle(self, message, *, catching_up: bool = False) -> None:
        channel_id = str(getattr(message.channel, "id", ""))
        if self._channels and channel_id not in self._channels:
            return
        try:
            await self._handle_watched(message, channel_id, catching_up)
        finally:
            self._remember(channel_id, message)

    async def _handle_watched(self, message, channel_id: str, catching_up: bool) -> None:
        # A posted work URL (re)binds this channel's current work — live only; see catch_up.
        match = None if catching_up else _WORK_URL.search(message.content or "")
        if match:
            # Keyed exactly as a handed-over book is matched (urls.normalize), so a bare
            # http:// link and the canonical form are one work, not two.
            work = self._store.work_for_url(match.group(0))
            self._store.bind_channel(channel_id, work.id)
            log.info("channel %s bound to work %s", channel_id, work.id)

        attachments = _all_attachments(message)
        if not attachments:
            return

        bound_id = self._store.work_for_channel(channel_id)

        ts = _timestamp(message)
        for attachment in attachments:
            if not str(getattr(attachment, "filename", "")).lower().endswith(".epub"):
                continue
            try:
                data = await attachment.read()  # bytes now — the CDN URL will expire
            except Exception as exc:
                log.warning("could not read attachment: %s", type(exc).__name__)
                continue

            work_id = bound_id
            if work_id is None:
                # Nothing bound yet. The EPUB may still name its own source, in which case
                # it can be associated without anyone posting a URL. Only an explicit claim
                # counts — see epub.read_source_url — so a file that says nothing about
                # itself is still ignored rather than guessed at.
                work_id = self._associate(channel_id, data)
                if work_id is None:
                    log.info("channel %s has an EPUB naming no source and no bound work; ignoring",
                             channel_id)
                    continue
                bound_id = work_id

            self._ingest_epub(work_id, data, ts, filename=str(getattr(attachment, "filename", "")),
                              record_empty=not catching_up)

    def _ingest_epub(self, work_id: int, data: bytes, discord_ts: float, *, filename: str = "",
                     record_empty: bool = True) -> None:
        tmp_dir = os.path.join(DATA_DIR, "incoming")
        os.makedirs(tmp_dir, exist_ok=True)
        added = 0
        added_titles: List[str] = []
        seen = 0
        with tempfile.NamedTemporaryFile(dir=tmp_dir, suffix=".epub", delete=False) as handle:
            handle.write(data)
            path = handle.name
        try:
            for chapter in epub.read_chapters(path):
                seen += 1
                arc, part = merge.parse_number(chapter.title)
                if self._store.ingest_chapter(
                    work_id=work_id,
                    chapter_key=merge.chapter_key(chapter.title),
                    source=SOURCE_DISCORD,
                    title=chapter.title,
                    body_html=chapter.body_html,
                    arc=arc, part=part, discord_ts=discord_ts,
                ):
                    added += 1
                    added_titles.append(chapter.title)
        finally:
            with _suppress():
                os.unlink(path)
        # Kept for the book's fetch log: the next supplement says what arrived, even when it
        # added nothing — "already had all three" answers "did the bot see my post?" too.
        # A catch-up re-reads messages the live handler may have seen; only what it actually
        # added is news then.
        if added or record_empty:
            self._store.record_ingest(work_id=work_id, filename=filename, discord_ts=discord_ts or None,
                                      chapters=seen, added=added_titles)
        if added:
            log.info("ingested %d new chapter(s) from a Discord EPUB into work %s", added, work_id)
            # The host cannot have known this arrived, so tell it (protocol 3.7). Debounced
            # and best-effort: if it never lands, the update schedule still gets there.
            work = self._store.get_work(work_id)
            url = notify.target_url(work)
            book = work.bindery_book if work else None
            if (url or book) and self._notifier is not None:
                self._notifier.schedule(url, reason=f"{added} new chapter(s) from Discord", book=book)

    def _associate(self, channel_id: str, data: bytes) -> Optional[int]:
        """Bind a channel from an EPUB that names its own source. None if it names none."""
        tmp_dir = os.path.join(DATA_DIR, "incoming")
        os.makedirs(tmp_dir, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=tmp_dir, suffix=".epub", delete=False) as handle:
            handle.write(data)
            path = handle.name
        try:
            claimed = epub.read_source_url(path)
        finally:
            with _suppress():
                os.unlink(path)

        if not claimed or not urls.claims(claimed):
            return None

        # Keyed exactly as a handed-over book is matched, for the same reason the posted-URL
        # path is: a work no supplement request can reach is a work that never merges.
        work = self._store.work_for_url(claimed)
        self._store.bind_channel(channel_id, work.id)
        log.info("channel %s auto-bound to work %s from an EPUB naming %s",
                 channel_id, work.id, claimed)
        return work.id

    # ------------------------------------------------------------ introspection

    def watched_channels(self) -> List[tuple]:
        """The watched channels as (id, label) for a setup form: `#name` once Discord has told
        the bot, else the bare id. Read from the client's cache, never fetched."""
        found = []
        for channel_id in sorted(self._channels):
            label = channel_id
            with _suppress():
                cached = self._client.get_channel(int(channel_id)) if self._client is not None else None
                if cached is not None and getattr(cached, "name", None):
                    label = f"#{cached.name}"
            found.append((channel_id, label))
        return found

    def status(self) -> dict:
        return {
            "status": self._status,
            "detail": self._detail,
            "user": self._user,
            "channels": sorted(self._channels),
            "lastCatchUp": self._last_catch_up,
        }


def _all_attachments(message) -> List:
    """Own attachments plus every forwarded snapshot's — forwarded EPUBs live only here."""
    found = list(getattr(message, "attachments", None) or [])
    for snapshot in getattr(message, "message_snapshots", None) or []:
        found.extend(getattr(snapshot, "attachments", None) or [])
        inner = getattr(snapshot, "message", None)
        if inner is not None:
            found.extend(getattr(inner, "attachments", None) or [])
    return found


def _timestamp(message) -> float:
    created = getattr(message, "created_at", None)
    try:
        return created.timestamp() if created else 0.0
    except Exception:
        return 0.0


def _split_channels(value: str) -> List[str]:
    return [part.strip() for part in re.split(r"[,\s]+", value or "") if part.strip()]


class _Snowflake:
    """What discord.py's history(after=...) wants: anything with an `id`. No import needed."""

    def __init__(self, id: int):
        self.id = id


class _suppress:
    """contextlib.suppress with a default of 'everything', for best-effort cleanup."""

    def __init__(self, *exceptions):
        self._exceptions = exceptions or (Exception,)

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        return exc_type is not None and issubclass(exc_type, self._exceptions)
