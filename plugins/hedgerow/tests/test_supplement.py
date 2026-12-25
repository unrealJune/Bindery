"""Hedgerow as a supplement (PLUGIN-PROTOCOL.md §3.9).

Bindery hands Hedgerow a book another plugin downloaded. These pin what happens to it: how
the work is recognised (by URL, never by title), that the base's chapters lose to an advance
copy that arrived first, and that the book comes back with the base's cover. Stdlib only, like
the rest of this suite. Run from `plugins/hedgerow`:

    python -m unittest discover -s tests -t .
"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

os.environ.setdefault("BINDERY_PLUGIN_WORKDIR", tempfile.mkdtemp(prefix="hedgerow-tests-"))

from app import epub, merge, supplement, urls  # noqa: E402
from app.store import SOURCE_BASE, SOURCE_DISCORD, Store  # noqa: E402

RR = "https://www.royalroad.com/fiction/140087"
MIRROR_TOC = "https://hungryshedgerow.net/table-of-contents/"
PNG = (b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f"
       b"\x15\xc4\x89\x00\x00\x00\rIDATx\x9cc\xf8\x0f\x04\x00\x09\xfb\x03\xfd\xe3U\xf2\x9c\x00\x00\x00"
       b"\x00IEND\xaeB`\x82")


def base_epub(directory: str, titles, *, cover: bool = True) -> str:
    """An EPUB shaped like a primary's output: a cover, then one document per chapter."""
    path = os.path.join(directory, "base.epub")
    chapters = [epub.ParsedChapter(title=t, body_html=f"<p>{t} text</p>") for t in titles]
    epub.build_epub(path, title="Maidens of the Fall", author="Hedge", chapters=chapters,
                    cover=("cover.png", "image/png", PNG) if cover else None)
    return path


class UrlTests(unittest.TestCase):
    def test_royal_road_collapses_to_the_key_fanficfare_used(self):
        """Every Royal Road work already stored is keyed this way; a new form would orphan them."""
        for url in ("http://royalroad.com/fiction/140087",
                    "https://www.royalroad.com/fiction/140087/maidens-of-the-fall",
                    "https://www.royalroad.com/fiction/140087/maidens/chapter/9/x"):
            with self.subTest(url=url):
                self.assertEqual(RR, urls.normalize(url))

    def test_other_urls_lose_only_what_does_not_change_the_page(self):
        self.assertEqual("https://hungryshedgerow.net/table-of-contents",
                         urls.normalize("http://www.HungryShedgerow.net/table-of-contents/#top"))
        self.assertNotEqual(urls.normalize("https://hungryshedgerow.net/a"),
                            urls.normalize("https://hungryshedgerow.net/b"))

    def test_a_posted_url_is_found_inside_a_sentence(self):
        text = "new arc! https://hungryshedgerow.net/arc-6/ and also <https://www.royalroad.com/fiction/1>"
        self.assertEqual("https://hungryshedgerow.net/arc-6/", urls.IN_TEXT_RE.search(text).group(0))

    def test_lookalike_hosts_are_not_claimed(self):
        self.assertFalse(urls.claims("https://royalroad.com.evil/fiction/1"))
        self.assertFalse(urls.claims("https://hungryshedgerow.net.evil/"))


class StoreUrlTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.store = Store(os.path.join(self.dir, "test.db"))

    def test_a_work_is_found_by_any_spelling_of_any_of_its_urls(self):
        # A work stored under a Royal Road key before Royal Road was dropped stays findable.
        work = self.store.get_or_create_work(source_url=RR)
        self.assertEqual(work.id, self.store.find_work_by_urls(["http://royalroad.com/fiction/140087/slug"]).id)

        self.store.add_urls(work.id, [MIRROR_TOC])
        self.assertEqual(work.id, self.store.find_work_by_urls(["http://hungryshedgerow.net/table-of-contents"]).id)

    def test_a_stored_mirror_url_matches_without_a_trailing_slash(self):
        """Mirror URLs bound before aliases existed are stored as posted."""
        work = self.store.get_or_create_work(hedgerow_url="https://hungryshedgerow.net/toc/")
        self.assertEqual(work.id, self.store.find_work_by_urls(["https://hungryshedgerow.net/toc"]).id)

    def test_an_alias_is_never_stolen_from_another_work(self):
        first = self.store.work_for_url(RR)
        second = self.store.work_for_url("https://www.royalroad.com/fiction/2")
        self.store.add_urls(first.id, [MIRROR_TOC])

        self.assertEqual([], self.store.add_urls(second.id, [MIRROR_TOC]))
        self.assertEqual(first.id, self.store.find_work_by_urls([MIRROR_TOC]).id)

    def test_unknown_urls_find_nothing(self):
        self.store.work_for_url(RR)
        self.assertIsNone(self.store.find_work_by_urls(["https://example.com/other", None, ""]))

    def test_forgetting_a_work_forgets_its_aliases(self):
        work = self.store.work_for_url(RR)
        self.store.add_urls(work.id, [MIRROR_TOC])
        self.store.delete_work(work.id)
        self.assertIsNone(self.store.find_work_by_urls([MIRROR_TOC]))


class SupplementTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.store = Store(os.path.join(self.dir, "test.db"))
        self.out = os.path.join(self.dir, "out", "merged.epub")

    def _discord(self, work_id: int, title: str, body: str = "<p>advance</p>") -> None:
        arc, part = merge.parse_number(title)
        self.store.ingest_chapter(work_id=work_id, chapter_key=merge.chapter_key(title),
                                  source=SOURCE_DISCORD, title=title, body_html=body,
                                  arc=arc, part=part, discord_ts=1.0)

    def test_a_work_hedgerow_does_not_track_is_declined(self):
        """`unchanged`: Bindery files the base untouched. Nothing is created for it."""
        base = base_epub(self.dir, ["Chapter 1"])
        result = supplement.apply(self.store, base, self.out,
                                  url="https://hungryshedgerow.net/toc/", metadata={"title": "Maidens of the Fall"})
        self.assertIsNone(result)
        self.assertEqual([], self.store.list_works())
        self.assertFalse(os.path.exists(self.out))

    def test_a_matching_title_is_not_a_match(self):
        """Two serials can share a title. Only a URL identifies a work."""
        self.store.work_for_url(RR)
        self.store.update_work(1, title="Maidens of the Fall")
        base = base_epub(self.dir, ["Chapter 1"])
        self.assertIsNone(supplement.apply(self.store, base, self.out,
                                           url="https://elsewhere.invalid/maidens",
                                           metadata={"title": "Maidens of the Fall"}))

    def test_discord_chapters_are_merged_into_the_base(self):
        work = self.store.work_for_url(MIRROR_TOC)
        self._discord(work.id, "Chapter 3")
        base = base_epub(self.dir, ["Chapter 1", "Chapter 2"])

        result = supplement.apply(self.store, base, self.out, url=MIRROR_TOC,
                                  metadata={"title": "Maidens of the Fall", "authors": ["Hedge"],
                                            "sourceUrl": MIRROR_TOC})

        self.assertIsNotNone(result)
        self.assertEqual(2, result.new_chapters)
        self.assertEqual(3, result.total_chapters)
        titles = [c.title for c in epub.read_chapters(self.out)]
        self.assertEqual(["Chapter 1", "Chapter 2", "Chapter 3"], titles)

    def _updated(self, primary_updated, discord_ts):
        work = self.store.work_for_url(MIRROR_TOC)
        self.store.ingest_chapter(work_id=work.id, chapter_key=merge.chapter_key("Chapter 2"),
                                  source=SOURCE_DISCORD, title="Chapter 2", body_html="<p>advance</p>",
                                  arc=None, part=2, discord_ts=discord_ts)
        metadata = {"title": "Maidens of the Fall", "sourceUrl": MIRROR_TOC}
        if primary_updated:
            metadata["updated"] = primary_updated
        return supplement.apply(self.store, base_epub(self.dir, ["Chapter 1"]), self.out,
                                url=MIRROR_TOC, metadata=metadata).updated

    def test_a_newer_discord_chapter_moves_the_updated_date(self):
        """The site's date knows nothing of an advance copy; the book changed when it arrived."""
        # 2026-12-19T02:53:22Z
        self.assertEqual("2026-12-19T02:53:22Z", self._updated("2026-11-30T04:00:00Z", 1797648802.0))

    def test_the_sites_date_stands_once_it_has_caught_up(self):
        self.assertIsNone(self._updated("2026-12-25T00:00:00+00:00", 1797648802.0))

    def test_a_discord_date_is_given_when_the_primary_has_none(self):
        self.assertEqual("2026-12-19T02:53:22Z", self._updated(None, 1797648802.0))

    def test_a_book_with_nothing_from_discord_states_no_date(self):
        self.store.work_for_url(MIRROR_TOC)
        result = supplement.apply(self.store, base_epub(self.dir, ["Chapter 1"]), self.out, url=MIRROR_TOC,
                                  metadata={"title": "Maidens of the Fall", "sourceUrl": MIRROR_TOC})
        self.assertIsNone(result.updated)

    def test_an_advance_copy_that_arrived_first_keeps_its_place(self):
        """First-seen wins: the site's later copy of a chapter Discord supplied is dropped."""
        work = self.store.work_for_url(MIRROR_TOC)
        self._discord(work.id, "Chapter 2", body="<p>the advance copy</p>")
        base = base_epub(self.dir, ["Chapter 1", "Chapter 2"])

        supplement.apply(self.store, base, self.out, url=MIRROR_TOC, metadata={"title": "M"})

        chapters = {c.title: c for c in self.store.list_chapters(work.id)}
        self.assertEqual(SOURCE_DISCORD, chapters["Chapter 2"].source)
        self.assertEqual(SOURCE_BASE, chapters["Chapter 1"].source)
        merged = {c.title: c.body_html for c in epub.read_chapters(self.out)}
        self.assertIn("the advance copy", merged["Chapter 2"])

    def test_handing_the_same_base_over_twice_adds_nothing_twice(self):
        work = self.store.work_for_url(MIRROR_TOC)
        base = base_epub(self.dir, ["Chapter 1"])
        supplement.apply(self.store, base, self.out, url=MIRROR_TOC, metadata={"title": "M"})
        again = supplement.apply(self.store, base, self.out, url=MIRROR_TOC, metadata={"title": "M"})
        self.assertEqual(0, again.new_chapters)
        self.assertEqual(1, len(self.store.list_chapters(work.id)))

    def test_a_linked_url_is_recognised(self):
        """A work bound in Discord by Royal Road, fetched from the mirror once someone links them."""
        work = self.store.work_for_url(RR)
        self._discord(work.id, "Chapter 9")
        base = base_epub(self.dir, ["Chapter 1"])
        self.assertIsNone(supplement.apply(self.store, base, self.out, url=MIRROR_TOC, metadata={"title": "M"}))

        self.store.add_urls(work.id, [MIRROR_TOC])
        result = supplement.apply(self.store, base, self.out, url=MIRROR_TOC, metadata={"title": "M"})
        self.assertEqual(work.id, result.work.id)
        self.assertEqual(2, result.total_chapters)

    def test_the_url_bindery_files_the_book_under_is_remembered(self):
        """It is what a change hint has to name (protocol §3.7)."""
        work = self.store.work_for_url(RR)
        base = base_epub(self.dir, ["Chapter 1"])
        supplement.apply(self.store, base, self.out, url=RR,
                         metadata={"title": "M", "sourceUrl": MIRROR_TOC})
        self.assertEqual(MIRROR_TOC, self.store.get_work(work.id).bindery_url)
        # And the primary's canonical URL now finds the work by itself.
        self.assertEqual(work.id, self.store.find_work_by_urls([MIRROR_TOC]).id)

    def test_the_base_cover_survives_the_rebuild(self):
        self.store.work_for_url(MIRROR_TOC)
        base = base_epub(self.dir, ["Chapter 1"])
        supplement.apply(self.store, base, self.out, url=MIRROR_TOC, metadata={"title": "M"})

        cover = epub.extract_cover(self.out)
        self.assertIsNotNone(cover)
        self.assertEqual(PNG, cover[2])
        with zipfile.ZipFile(self.out) as book:
            self.assertEqual("mimetype", book.namelist()[0])

    def test_the_primary_title_and_author_are_taken(self):
        work = self.store.work_for_url(MIRROR_TOC)
        base = base_epub(self.dir, ["Chapter 1"], cover=False)
        supplement.apply(self.store, base, self.out, url=MIRROR_TOC,
                         metadata={"title": "Maidens of the Fall", "authors": ["Hedge"]})
        work = self.store.get_work(work.id)
        self.assertEqual(("Maidens of the Fall", "Hedge"), (work.title, work.author))


if __name__ == "__main__":
    unittest.main()
