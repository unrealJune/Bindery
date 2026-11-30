"""Reading back what Discord posted while the bot was away.

Discord pushes a message once, to a connected bot; a restart or an outage loses it for good.
So on every (re)connect, and hourly, the bot reads each watched channel's history since the
last message it handled. These pin that it resumes from that marker, that it is idempotent
against the live handler, and that it only ingests — an old URL post never rebinds a channel
that setup has since pointed elsewhere. Fakes stand in for discord.py; no network.
Stdlib only. Run from `plugins/hedgerow`:

    python -m unittest discover -s tests -t .
"""

from __future__ import annotations

import asyncio
import datetime
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

os.environ.setdefault("BINDERY_PLUGIN_WORKDIR", tempfile.mkdtemp(prefix="hedgerow-tests-"))

from app import discord_bot, epub  # noqa: E402
from app.discord_bot import BotManager, SETTING_LAST_MESSAGE  # noqa: E402
from app.store import Store  # noqa: E402

CHANNEL = "111"


class FakeAttachment:
    def __init__(self, filename, data):
        self.filename = filename
        self._data = data

    async def read(self):
        return self._data


class FakeMessage:
    def __init__(self, id, channel, content="", attachments=()):
        self.id = id
        self.channel = channel
        self.content = content
        self.attachments = list(attachments)
        self.message_snapshots = []
        self.created_at = datetime.datetime(2026, 11, 30, tzinfo=datetime.timezone.utc)


class FakeChannel:
    def __init__(self, id):
        self.id = int(id)
        self.messages = []  # oldest first
        self.asked = []

    def history(self, *, after=None, oldest_first=None, limit=None):
        self.asked.append((getattr(after, "id", None), oldest_first, limit))
        chosen = [m for m in self.messages if after is None or m.id > after.id]
        if after is None:
            chosen = list(reversed(chosen))  # discord.py: newest first without `after`
        chosen = chosen[:limit] if limit else chosen

        async def gen():
            for message in chosen:
                yield message
        return gen()


class FakeClient:
    def __init__(self, *channels):
        self._channels = {c.id: c for c in channels}

    def get_channel(self, id):
        return self._channels.get(id)

    async def fetch_channel(self, id):
        return self._channels.get(id)


def epub_bytes(directory, name, titles):
    path = os.path.join(directory, name)
    epub.build_epub(path, title="Maidens of the Fall", author="Hedge",
                    chapters=[epub.ParsedChapter(title=t, body_html=f"<p>{t}</p>") for t in titles])
    with open(path, "rb") as handle:
        return handle.read()


class CatchUpTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.store = Store(os.path.join(self.dir, "test.db"))
        self.bot = BotManager(self.store)
        self.bot._channels = {CHANNEL}
        self.work = self.store.create_work(title="Maidens of the Fall")
        self.store.bind_channel(CHANNEL, self.work.id)
        self.channel = FakeChannel(CHANNEL)
        self.client = FakeClient(self.channel)

    def _post(self, id, titles=None, content=""):
        attachments = [FakeAttachment(f"m{id}.epub", epub_bytes(self.dir, f"m{id}.epub", titles))] if titles else []
        message = FakeMessage(id, self.channel, content, attachments)
        self.channel.messages.append(message)
        return message

    def _catch_up(self):
        return asyncio.run(self.bot.catch_up(self.client))

    def _chapters(self):
        return sorted(c.title for c in self.store.list_chapters(self.work.id))

    def test_a_post_missed_while_away_is_ingested_and_the_marker_moves(self):
        live = self._post(10, ["Chapter 1"])
        asyncio.run(self.bot._handle(live))
        self.assertEqual("10", self.store.get_setting(SETTING_LAST_MESSAGE + CHANNEL))

        self._post(11, ["Chapter 2"])  # posted while the bot was down
        self.assertEqual(1, self._catch_up())

        self.assertEqual(["Chapter 1", "Chapter 2"], self._chapters())
        self.assertEqual("11", self.store.get_setting(SETTING_LAST_MESSAGE + CHANNEL))
        self.assertEqual((10, True, discord_bot.CATCH_UP_LIMIT), self.channel.asked[-1])

    def test_nothing_new_reads_nothing(self):
        asyncio.run(self.bot._handle(self._post(10, ["Chapter 1"])))
        self.assertEqual(0, self._catch_up())

    def test_the_first_catch_up_reads_recent_history_oldest_first(self):
        self._post(5, ["Chapter 1"])
        self._post(6, ["Chapter 2"])
        self._catch_up()
        self.assertEqual(["Chapter 1", "Chapter 2"], self._chapters())
        self.assertEqual("6", self.store.get_setting(SETTING_LAST_MESSAGE + CHANNEL))

    def test_a_message_seen_live_and_again_adds_nothing_twice(self):
        message = self._post(10, ["Chapter 1"])
        asyncio.run(self.bot._handle(message))
        self.store.set_setting(SETTING_LAST_MESSAGE + CHANNEL, "9")  # a race: marker behind
        self._catch_up()
        self.assertEqual(["Chapter 1"], self._chapters())
        # The live read is in the fetch log once; the catch-up's re-read added nothing.
        self.assertEqual(1, len(self.store.unreported_ingests(self.work.id)))

    def test_an_old_url_post_never_rebinds_a_channel(self):
        other = self.store.create_work(title="Something Else")
        self.store.bind_channel(CHANNEL, other.id)  # setup moved the channel
        self._post(12, content="https://hungryshedgerow.net/old-toc/")
        self._catch_up()
        self.assertEqual(other.id, self.store.work_for_channel(CHANNEL))

    def test_an_unwatched_channel_is_left_alone(self):
        self.bot._channels = {"222"}
        self._post(10, ["Chapter 1"])
        self.assertEqual(0, self._catch_up())
        self.assertEqual([], self._chapters())


if __name__ == "__main__":
    unittest.main()
