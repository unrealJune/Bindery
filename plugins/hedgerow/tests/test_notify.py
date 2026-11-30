"""Asking Bindery for an update (protocol 3.7), and reporting what it said.

The bot's debounced hint and the "Update book in Bindery" button share one delivery path;
these pin that its answer comes back intact — it is the only way a person learns why a new
Discord chapter is not in their book yet. A loopback server stands in for Bindery. Stdlib
only. Run from `plugins/hedgerow`:

    python -m unittest discover -s tests -t .
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

os.environ.setdefault("BINDERY_PLUGIN_WORKDIR", tempfile.mkdtemp(prefix="hedgerow-tests-"))

from app import notify  # noqa: E402
from app.store import Store  # noqa: E402

RR = "https://www.royalroad.com/fiction/140087"


class FakeBindery(BaseHTTPRequestHandler):
    status = 202
    body = {"accepted": True}
    seen: list = []
    # Answers to give in order before falling back to status/body: (status, body) pairs.
    script: list = []

    def do_POST(self):  # noqa: N802 — http.server's naming
        length = int(self.headers.get("content-length") or 0)
        FakeBindery.seen.append((self.headers.get("authorization"), json.loads(self.rfile.read(length))))
        status, body = FakeBindery.script.pop(0) if FakeBindery.script else (FakeBindery.status, FakeBindery.body)
        payload = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass


class NotifyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), FakeBindery)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.server.server_port}/bindery/v1/notify"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.store = Store(os.path.join(self.tmp.name, "hedgerow.db"))
        self.notifier = notify.Notifier(self.store)
        FakeBindery.seen = []
        FakeBindery.script = []

    def tearDown(self):
        self.tmp.cleanup()

    def test_without_an_advertised_endpoint_it_says_so_instead_of_failing_quietly(self):
        outcome = self.notifier.send_now(RR, "test")
        self.assertFalse(outcome.accepted)
        self.assertIn("has not told Hedgerow", outcome.message)
        self.assertEqual([], FakeBindery.seen)

    def test_an_accepted_update_is_reported_and_remembered(self):
        FakeBindery.status, FakeBindery.body = 202, {"accepted": True}
        self.notifier.remember(self.url, "tok")

        outcome = self.notifier.send_now(RR, "update requested from Hedgerow")

        self.assertTrue(outcome.accepted)
        self.assertEqual(outcome, self.notifier.last(RR))
        auth, body = FakeBindery.seen[0]
        self.assertEqual("Bearer tok", auth)
        self.assertEqual({"plugin": "hedgerow", "sourceUrl": RR,
                          "reason": "update requested from Hedgerow"}, body)

    def test_a_declined_update_carries_bindery_s_reason(self):
        FakeBindery.status, FakeBindery.body = 200, {"accepted": False, "reason": "no filed book has that source"}
        self.notifier.remember(self.url, "tok")

        outcome = self.notifier.send_now(RR, "test")

        self.assertFalse(outcome.accepted)
        self.assertEqual("no filed book has that source", outcome.message)

    def test_a_decline_for_timing_says_when_to_come_back(self):
        FakeBindery.status, FakeBindery.body = 200, {"accepted": False, "reason": "an update for this book just ran",
                                                     "retryAfter": 42}
        self.notifier.remember(self.url, "tok")

        outcome = self.notifier.send_now(RR, "test", book="b-1")

        self.assertFalse(outcome.accepted)
        self.assertEqual(42, outcome.retry_after)
        self.assertEqual("b-1", FakeBindery.seen[0][1]["book"])

    def test_a_final_decline_has_no_retry(self):
        FakeBindery.status, FakeBindery.body = 200, {"accepted": False, "reason": "already queued"}
        self.notifier.remember(self.url, "tok")
        self.assertIsNone(self.notifier.send_now(RR, "test").retry_after)

    def test_a_scheduled_hint_is_sent_again_until_bindery_takes_it(self):
        import asyncio

        FakeBindery.script = [(200, {"accepted": False, "reason": "running", "retryAfter": 1}),
                              (202, {"accepted": True})]
        self.notifier.remember(self.url, "tok")
        original = notify.DEBOUNCE_SECONDS
        notify.DEBOUNCE_SECONDS = 0

        async def run():
            self.notifier.schedule(RR, "new chapters", book="b-1")
            await asyncio.gather(*self.notifier._pending.values())

        try:
            asyncio.run(run())
        finally:
            notify.DEBOUNCE_SECONDS = original

        self.assertEqual(2, len(FakeBindery.seen))
        self.assertTrue(self.notifier.last("b-1").accepted)

    def test_a_stale_token_is_explained(self):
        FakeBindery.status, FakeBindery.body = 401, {"error": {"code": "auth_required"}}
        self.notifier.remember(self.url, "old")

        outcome = self.notifier.send_now(RR, "test")

        self.assertFalse(outcome.accepted)
        self.assertIn("restarts", outcome.message)

    def test_an_unreachable_bindery_is_an_answer_not_an_exception(self):
        self.notifier.remember("http://127.0.0.1:1/bindery/v1/notify", "tok")
        outcome = self.notifier.send_now(RR, "test")
        self.assertFalse(outcome.accepted)
        self.assertIn("could not reach", outcome.message)

    def test_a_work_is_named_the_way_bindery_filed_it(self):
        work = self.store.get_or_create_work(source_url=RR)
        self.assertEqual(RR, notify.target_url(self.store.get_work(work.id)))
        self.store.set_bindery_url(work.id, "https://hungryshedgerow.net/table-of-contents/")
        self.assertEqual("https://hungryshedgerow.net/table-of-contents/",
                         notify.target_url(self.store.get_work(work.id)))
        self.assertIsNone(notify.target_url(None))


if __name__ == "__main__":
    unittest.main()
