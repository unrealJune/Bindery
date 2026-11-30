"""Setting a Bindery book up with Hedgerow (PLUGIN-PROTOCOL.md §3.9 setup).

A book is recognised by the id it was set up with, whatever URL its base is fetched from —
the fix for a work bound in Discord by one page of the author's site and a book downloaded
from another. These pin the rules that keep setup safe: a book never set up is never
registered, a title is only ever a suggestion, and nothing is taken from another work.
Stdlib only. Run from `plugins/hedgerow`:

    python -m unittest discover -s tests -t .
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

os.environ.setdefault("BINDERY_PLUGIN_WORKDIR", tempfile.mkdtemp(prefix="hedgerow-tests-"))

from app import epub, merge, setup, supplement  # noqa: E402
from app.store import SOURCE_DISCORD, Store  # noqa: E402

BOOK = "31c54244-57ae-4dbd-80a6-5985a11eae61"
TOC = "https://hungryshedgerow.net/table-of-contents/"
POSTED = "https://hungryshedgerow.net/"
CHANNELS = [("111", "#maidens-advance"), ("222", "#general")]


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.store = Store(os.path.join(self.dir, "test.db"))
        # The work as Discord made it: bound by a page that is not the book's URL.
        self.work = self.store.work_for_url(POSTED)
        self.store.update_work(self.work.id, title="Maidens of the Fall")
        self.store.bind_channel("111", self.work.id)
        self._discord("Chapter 3")

    def _discord(self, title):
        arc, part = merge.parse_number(title)
        self.store.ingest_chapter(work_id=self.work.id, chapter_key=merge.chapter_key(title),
                                  source=SOURCE_DISCORD, title=title, body_html="<p>advance</p>",
                                  arc=arc, part=part, discord_ts=1.0)

    def _request(self, title="Maidens of the Fall"):
        return setup.Request(book=BOOK, urls=[TOC], title=title, authors=["Hedge"])

    def test_a_book_never_set_up_is_not_registered_and_the_work_is_only_suggested(self):
        answer = setup.status(self.store, self._request(), CHANNELS)

        self.assertFalse(answer["registered"])
        self.assertEqual([str(self.work.id)], [c["id"] for c in answer["candidates"]])
        self.assertIn("1 Discord chapter", answer["candidates"][0]["detail"])
        self.assertIn("#maidens-advance", answer["candidates"][0]["detail"])
        field = answer["fields"][0]
        self.assertEqual("select", field["type"])
        self.assertEqual(["", "111", "222"], [o["value"] for o in field["options"]])

    def test_the_same_title_is_suggested_first(self):
        other = self.store.create_work(title="Another Serial")
        answer = setup.status(self.store, self._request(), CHANNELS)
        self.assertEqual(str(self.work.id), answer["candidates"][0]["id"])
        self.assertIn(str(other.id), [c["id"] for c in answer["candidates"]])

    def test_setting_up_onto_a_work_registers_the_book_by_id(self):
        setup.setup(self.store, self._request(), str(self.work.id), {"channel": "111"}, CHANNELS)

        answer = setup.status(self.store, setup.Request(book=BOOK, urls=["https://elsewhere.invalid/"]), CHANNELS)
        self.assertTrue(answer["registered"])
        self.assertEqual(str(self.work.id), answer["work"]["id"])
        self.assertEqual({"channel": "111"}, answer["values"])

    def test_a_supplement_finds_the_book_by_id_whatever_url_it_came_from(self):
        setup.setup(self.store, self._request(), str(self.work.id), {}, CHANNELS)
        base = os.path.join(self.dir, "base.epub")
        epub.build_epub(base, title="Maidens of the Fall", author="Hedge",
                        chapters=[epub.ParsedChapter(title="Chapter 1", body_html="<p>site</p>")])

        result = supplement.apply(self.store, base, os.path.join(self.dir, "out.epub"),
                                  url="https://somewhere-new.invalid/maidens", metadata={}, book=BOOK)
        self.assertIsNotNone(result)
        self.assertEqual(2, result.total_chapters)

    def test_a_new_work_starts_empty_and_takes_the_channel_choice(self):
        answer = setup.setup(self.store, self._request(title="A Fresh Serial"), None, {"channel": "222"}, CHANNELS)
        new_id = int(answer["work"]["id"])
        self.assertNotEqual(self.work.id, new_id)
        self.assertEqual("A Fresh Serial", self.store.get_work(new_id).title)
        self.assertEqual(["222"], self.store.channels_of(new_id))

    def test_a_channel_feeding_another_work_is_refused_not_moved(self):
        with self.assertRaises(setup.SetupError) as refused:
            setup.setup(self.store, self._request(title="Other"), None, {"channel": "111"}, CHANNELS)
        self.assertEqual(409, refused.exception.status)
        self.assertIn("Maidens of the Fall", refused.exception.message)
        self.assertEqual(self.work.id, self.store.work_for_channel("111"))
        self.assertIsNone(self.store.find_work_by_book(BOOK))

    def test_a_channel_the_bot_does_not_watch_is_refused(self):
        with self.assertRaises(setup.SetupError) as refused:
            setup.setup(self.store, self._request(), str(self.work.id), {"channel": "999"}, CHANNELS)
        self.assertEqual(422, refused.exception.status)

    def test_an_unknown_work_is_a_404(self):
        for work in ("999", "not-a-number"):
            with self.subTest(work=work), self.assertRaises(setup.SetupError) as refused:
                setup.setup(self.store, self._request(), work, {}, CHANNELS)
            self.assertEqual(404, refused.exception.status)

    def test_a_url_another_work_holds_stays_with_it(self):
        other = self.store.work_for_url(TOC)
        setup.setup(self.store, self._request(), str(self.work.id), {}, CHANNELS)
        self.assertEqual(other.id, self.store.find_work_by_urls([TOC]).id)
        self.assertEqual(self.work.id, self.store.find_work_by_book(BOOK).id)

    def test_choosing_no_channel_unbinds_the_work(self):
        setup.setup(self.store, self._request(), str(self.work.id), {"channel": ""}, CHANNELS)
        self.assertEqual([], self.store.channels_of(self.work.id))

    def test_moving_a_book_to_another_work_lets_the_first_go(self):
        setup.setup(self.store, self._request(), str(self.work.id), {}, CHANNELS)
        other = self.store.create_work(title="Other")
        setup.setup(self.store, self._request(), str(other.id), {}, CHANNELS)
        self.assertEqual(other.id, self.store.find_work_by_book(BOOK).id)
        self.assertIsNone(self.store.get_work(self.work.id).bindery_book)

    def test_no_watched_channels_means_no_setup_field(self):
        self.assertEqual([], setup.status(self.store, self._request(), [])["fields"])


if __name__ == "__main__":
    unittest.main()
