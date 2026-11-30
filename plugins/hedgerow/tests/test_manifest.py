"""The admin/member split (PLUGIN-PROTOCOL.md §2.3, §5, §6).

Bindery refuses `ui.adminPaths` and `access: admin` actions to members before forwarding;
`main.py` checks the same list again. These pin the list itself: that it covers every
route that changes the shared store and none of the ones a member reads.
"""

import unittest

from app.manifest import ADMIN_ACTIONS, build_manifest, is_admin_path


class AdminSplitTests(unittest.TestCase):
    def test_every_mutating_route_is_an_admin_path(self):
        for route in ("sources", "/sources/", "api/order", "api/pin", "api/reset",
                      "api/work/delete", "api/binding/delete", "api/chapter/delete"):
            with self.subTest(route=route):
                self.assertTrue(is_admin_path(route))

    def test_what_a_member_reads_is_not(self):
        for route in ("", "/", "api/state", "api/chapters", "api/refresh", "app.js", "style.css", "sourcesx"):
            with self.subTest(route=route):
                self.assertFalse(is_admin_path(route))

    def test_the_manifest_declares_what_main_enforces(self):
        manifest = build_manifest()
        ui = manifest["ui"]

        self.assertTrue(all(is_admin_path(prefix) for prefix in ui["adminPaths"]))
        sources = next(entry for entry in ui["nav"] if entry["path"] == "/sources")
        self.assertEqual("admin", sources.get("access"))

        declared = {action["name"] for action in manifest["actions"] if action.get("access") == "admin"}
        self.assertEqual(ADMIN_ACTIONS, declared)



class SupplementManifestTests(unittest.TestCase):
    """Protocol §3.9: Hedgerow adds to books and claims none of them as downloads."""

    def test_it_claims_no_downloads(self):
        manifest = build_manifest()
        self.assertEqual([], manifest["matches"])
        self.assertFalse(manifest["capabilities"]["probe"])

    def test_it_supplements_the_mirror_and_never_royal_road(self):
        import re

        manifest = build_manifest()
        self.assertTrue(manifest["capabilities"]["supplement"])
        patterns = [re.compile(p, re.I) for p in manifest["supplement"]["matches"]]
        self.assertTrue(any(p.match("https://hungryshedgerow.net/table-of-contents/") for p in patterns))
        for url in ("https://www.royalroad.com/fiction/140087", "https://hungryshedgerow.net.evil/", "https://example.com/"):
            with self.subTest(url=url):
                self.assertFalse(any(p.match(url) for p in patterns))

    def test_the_old_scrape_action_is_gone(self):
        names = {action["name"] for action in build_manifest()["actions"]}
        self.assertNotIn("rescan", names)
        # Linking URLs by hand gave way to setting a book up from its page (§3.9 setup).
        self.assertNotIn("link", names)
        self.assertTrue(build_manifest()["supplement"]["setup"])

    def test_no_action_offers_a_download_hedgerow_cannot_make(self):
        # 'pending' listed works with a Download button that routed to a scrape Royal Road
        # blocks. Search stays: the Search page needs it, and it prefers the filed URL.
        actions = build_manifest()["actions"]
        self.assertNotIn("pending", {action["name"] for action in actions})
        downloads = [a["name"] for a in actions if a.get("output", {}).get("itemAction") == "download"]
        self.assertEqual(["search"], downloads)


if __name__ == "__main__":
    unittest.main()
