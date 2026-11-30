"""Discord activity in the book's fetch log.

The bot reads EPUBs whenever the author posts, long before Bindery asks for anything, so
nothing it does reaches the job log on its own. It records what it read; the next supplement
run says so as `log` events, which Bindery files under the job. These pin that each EPUB is
reported exactly once, that a file adding nothing is still reported, and that the lines stay
single-line. Stdlib only. Run from `plugins/hedgerow`:

    python -m unittest discover -s tests -t .
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

os.environ.setdefault("BINDERY_PLUGIN_WORKDIR", tempfile.mkdtemp(prefix="hedgerow-tests-"))

from app import epub, supplement  # noqa: E402
from app.discord_bot import BotManager  # noqa: E402
from app.store import Store  # noqa: E402

MIRROR_TOC = "https://hungryshedgerow.net/table-of-contents/"
POSTED = 1764454440.0  # 2025-11-29 22:14 UTC


def epub_bytes(directory: str, name: str, titles) -> bytes:
    path = os.path.join(directory, name)
    epub.build_epub(path, title="Maidens of the Fall", author="Hedge",
                    chapters=[epub.ParsedChapter(title=t, body_html=f"<p>{t}</p>") for t in titles])
    with open(path, "rb") as handle:
        return handle.read()


class FetchLogTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.store = Store(os.path.join(self.dir, "test.db"))
        self.bot = BotManager(self.store)
        self.work = self.store.work_for_url(MIRROR_TOC)
        self.out = os.path.join(self.dir, "out", "merged.epub")

    def _base(self, titles):
        path = os.path.join(self.dir, "base.epub")
        epub.build_epub(path, title="Maidens of the Fall", author="Hedge",
                        chapters=[epub.ParsedChapter(title=t, body_html="<p>site</p>") for t in titles])
        return path

    def _supplement(self, base_titles):
        return supplement.apply(self.store, self._base(base_titles), self.out, url=MIRROR_TOC,
                                metadata={"sourceUrl": MIRROR_TOC})

    def test_an_epub_the_bot_read_is_reported_by_the_next_supplement_once(self):
        data = epub_bytes(self.dir, "arc6.epub", ["Chapter 3", "Chapter 4"])
        self.bot._ingest_epub(self.work.id, data, POSTED, filename="Arc 6 advance.epub")

        result = self._supplement(["Chapter 1", "Chapter 2"])
        lines = [supplement.describe_ingest(i) for i in result.ingests]
        self.assertEqual(
            ["Discord: Arc 6 advance.epub posted 2025-11-29 22:14 UTC added 2 chapter(s): "
             "Chapter 3; Chapter 4"], lines)
        self.assertEqual(2, result.discord_chapters)

        self.store.mark_ingests_reported([i.id for i in result.ingests])
        self.assertEqual([], self._supplement(["Chapter 1", "Chapter 2"]).ingests)

    def test_a_run_that_never_reported_leaves_them_for_the_next(self):
        self.bot._ingest_epub(self.work.id, epub_bytes(self.dir, "a.epub", ["Chapter 3"]), POSTED,
                              filename="a.epub")
        self._supplement(["Chapter 1"])  # failed after: nothing marked
        self.assertEqual(1, len(self._supplement(["Chapter 1"]).ingests))

    def test_an_epub_that_added_nothing_still_says_it_arrived(self):
        data = epub_bytes(self.dir, "dup.epub", ["Chapter 1"])
        self.bot._ingest_epub(self.work.id, data, POSTED, filename="dup.epub")
        self.bot._ingest_epub(self.work.id, data, POSTED, filename="dup.epub")

        lines = [supplement.describe_ingest(i) for i in self._supplement(["Chapter 1"]).ingests]
        self.assertEqual(2, len(lines))
        self.assertTrue(lines[1].endswith("added nothing (all 1 chapter(s) were already held)"), lines[1])

    def test_lines_are_single_line_and_long_batches_are_summarised(self):
        ingest = supplement.Ingest(id=1, work_id=1, filename="evil\nname.epub", discord_ts=POSTED,
                                   received=POSTED, chapters=8,
                                   added=[f"Chapter {n}\r\nX" for n in range(8)])
        line = supplement.describe_ingest(ingest)
        self.assertNotIn("\n", line)
        self.assertNotIn("\r", line)
        self.assertIn("evil name.epub", line)
        self.assertTrue(line.endswith("; and 3 more"), line)

    def test_forgetting_a_work_forgets_its_ingests(self):
        self.bot._ingest_epub(self.work.id, epub_bytes(self.dir, "a.epub", ["Chapter 3"]), POSTED)
        self.store.delete_work(self.work.id)
        self.assertEqual([], self.store.unreported_ingests(self.work.id))


if __name__ == "__main__":
    unittest.main()
