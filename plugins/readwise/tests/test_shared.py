import re
import unittest

from app import shared
from app.manifest import MATCHES

from .helpers import ID, URL, document, page


class Urls(unittest.TestCase):
    def test_manifest_and_reader_agree_on_what_a_shared_link_is(self):
        for url, ours in [
            (URL, True), (URL + "/", True), (URL + "?utm_source=x", True), (URL.replace("https://", "http://www."), True),
            ("https://readwise.io/reader/shared/", False), ("https://readwise.io/read", False),
            (URL + "/extra", False), (f"https://readwise.io.evil.invalid/reader/shared/{ID}", False),
        ]:
            with self.subTest(url):
                self.assertEqual(ours, any(re.match(p, url, re.I) for p in MATCHES))
                self.assertEqual(ID if ours else None, shared.shared_id(url))


class Parsing(unittest.TestCase):
    def test_reads_the_record(self):
        article = shared.parse(page(), ID)
        self.assertEqual(("On Tides", "A. Writer", "About tides.", "en", "blog.invalid"),
                         (article.title, article.author, article.summary, article.language, article.site_name))
        self.assertEqual("https://blog.invalid/tides", article.original_url)
        self.assertEqual((f"readwise:{ID}", URL), (article.source_id, article.source_url))
        self.assertEqual("2017-11-21T00:00:00Z", article.published)

    def test_missing_fields_are_not_errors(self):
        article = shared.parse(page({"id": ID, "generated_summary": "Made up."}), ID)
        self.assertEqual(("Untitled", None, "Made up.", ["Readwise"]),
                         (article.title, article.author, article.summary, article.tags))

    def test_characters_xml_cannot_hold_are_dropped(self):
        self.assertEqual("On Tides", shared.parse(page(document(title="On\x00 Ti\ud83ddes")), ID).title)

    def test_no_text_is_unsupported_and_no_data_is_a_parse_error(self):
        for html, code in [(page(content=""), "unsupported_url"), (page(content=None), "unsupported_url"),
                           ("<html></html>", "parse"), (page(documents={}), "parse"), (page(documents=[]), "parse")]:
            with self.subTest(code), self.assertRaises(shared.SharedError) as raised:
                shared.parse(html, ID)
            self.assertEqual(code, raised.exception.code)


class Tags(unittest.TestCase):
    def test_readwise_comes_first_and_is_always_there(self):
        self.assertEqual(["Readwise"], shared.tags({}))
        self.assertEqual(["Readwise"], shared.tags(None))

    def test_the_typed_name_wins_over_the_key(self):
        self.assertEqual(["Readwise", "Sea Things", "plain"],
                         shared.tags({"seathings": {"name": "Sea  Things", "type": "manual"}, "plain": {}}))

    def test_lists_are_read_and_repeats_dropped(self):
        self.assertEqual(["Readwise", "sea"], shared.tags(["sea", {"name": "Sea"}, "readwise", "", 7]))


class Updates(unittest.TestCase):
    def test_the_sharer_reading_on_is_not_a_change(self):
        first = shared.parse(page(), ID)
        later = shared.parse(page(document(updated=1999999999999, readingPosition={"scrollDepth": 1})), ID)
        self.assertTrue(shared.is_unchanged(later, first.updated))
        self.assertTrue(shared.is_unchanged(later, first.updated.replace("Z", ".000+00:00")))

    def test_a_new_tag_or_a_new_copy_is(self):
        first = shared.parse(page(), ID)
        for change in ({"saved_at": 1798592743998}, {"tags": {"sea": {"name": "sea", "created": 1798592743998}}}):
            with self.subTest(change):
                self.assertFalse(shared.is_unchanged(shared.parse(page(document(**change)), ID), first.updated))

    def test_unknown_is_never_unchanged(self):
        self.assertFalse(shared.is_unchanged(shared.parse(page(), ID), None))
        self.assertFalse(shared.is_unchanged(shared.parse(page(document(saved_at=None)), ID), "2030-01-01T00:00:00Z"))


if __name__ == "__main__":
    unittest.main()
