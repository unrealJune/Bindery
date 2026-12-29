import tempfile
import unittest
import zipfile
from xml.etree import ElementTree

from app import book, shared

from .helpers import ID, JPEG, PNG, URL, FakeFetcher, page

IMAGES = {"https://img.invalid/a.png": PNG, "https://img.invalid/cover.jpg": JPEG}


class Binding(unittest.TestCase):
    def bind(self, html=None, **options):
        self.fetcher = FakeFetcher({URL + "/": html or page(), **IMAGES})
        self.events = []
        article = book.fetch_article(self.fetcher, URL + "?utm_source=share")
        with tempfile.TemporaryDirectory() as out:
            self.bound = book.bind(article, self.fetcher, out, emit=self.events.append, **options)
            with zipfile.ZipFile(self.bound.path) as epub:
                return {name: epub.read(name) for name in epub.namelist()}

    def test_everything_in_it_is_well_formed(self):
        files = self.bind()
        self.assertEqual("mimetype", next(iter(files)))
        for name, data in files.items():
            if name.endswith((".xhtml", ".opf", ".ncx", ".xml")):
                with self.subTest(name):
                    ElementTree.fromstring(data.replace(b"<!DOCTYPE html>", b""))

    def test_text_survives_and_script_does_not(self):
        text = self.bind()["OEBPS/chap0001.xhtml"].decode()
        self.assertIn("Tides <em>turn</em> &amp; turn.", text)
        self.assertIn("<h3>One</h3>", text)
        self.assertIn('<a href="https://blog.invalid/more">more</a>', text)
        self.assertIn(' gone<', text)
        for gone in ("alert", "onclick", "#gone"):
            self.assertNotIn(gone, text)

    def test_footnotes_link_both_ways(self):
        text = self.bind()["OEBPS/chap0001.xhtml"].decode()
        self.assertIn('<a id="footnote-anchor-1" href="#footnote-1">1</a>', text)
        self.assertIn('<a id="footnote-1" href="#footnote-anchor-1">1</a>', text)

    def test_byline_links_to_the_original_and_the_sharer_is_left_out(self):
        files = self.bind()
        self.assertIn('A. Writer · <a href="https://blog.invalid/tides">blog.invalid</a>',
                      files["OEBPS/chap0001.xhtml"].decode())
        self.assertFalse(any(b"Sharer" in data for data in files.values()))

    def test_images_are_embedded_and_a_missing_one_only_warns(self):
        files = self.bind()
        self.assertEqual([PNG], [data for name, data in files.items() if name.startswith("OEBPS/images/")])
        self.assertEqual(1, files["OEBPS/chap0001.xhtml"].count(b"<img"))
        self.assertEqual((JPEG, "image/jpeg"), self.bound.cover)
        self.assertEqual(["warn"], [e["level"] for e in self.events if e["event"] == "log"])

    def test_images_can_be_left_out(self):
        files = self.bind(embed_images=False)
        self.assertNotIn(b"<img", files["OEBPS/chap0001.xhtml"])
        self.assertEqual([URL + "/"], self.fetcher.asked)

    def test_metadata_follows_the_shared_link(self):
        metadata = book.metadata(shared.parse(page(), ID))
        self.assertEqual(URL, metadata["sourceUrl"])
        self.assertEqual(["Readwise"], metadata["tags"])

    def test_other_links_are_refused_before_any_request(self):
        fetcher = FakeFetcher({})
        with self.assertRaises(shared.SharedError):
            book.fetch_article(fetcher, "https://readwise.io/read")
        self.assertEqual([], fetcher.asked)


if __name__ == "__main__":
    unittest.main()
