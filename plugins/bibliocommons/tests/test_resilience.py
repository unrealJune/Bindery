"""How the plugin behaves when the library misbehaves — stdlib only, no network.

In Nov 2026 two cards were parked for days because a library outage was reported to the host
as "wrong PIN" (``auth_required``), and the host stops syncing a card on that code so it does
not get locked. These tests pin the rule that replaced it: only the sign-in form showing
itself again is ``auth_required``. Every other failure is retryable, and logged — without the
card number or PIN.
"""

import io
import json
import logging
import threading
import time
import unittest
import urllib.error
from unittest import mock

from app import account, libraries, manifest, web
from app.web import SESSION_REFUSED, Response, SiteError

from tests.test_account import LOGIN_PAGE, SPL, STATE_ONE_ACCOUNT, FakeBrowser, gateway, page

CARD, PIN = "1000012345678", "8642"
LOGIN_URL = "https://seattle.bibliocommons.com/user/login?destination=%2Fuser_dashboard"


def signing_in(post_reply, cookies_after=None, get_reply=None):
    """A FakeBrowser whose sign-in GET serves the form and whose POST answers ``post_reply``."""
    def post(method, url, kwargs):
        browser.cookies.update(cookies_after or {})
        return post_reply(method, url, kwargs) if callable(post_reply) else post_reply

    browser = FakeBrowser([("/user/login", ("GET", get_reply or page(LOGIN_PAGE, LOGIN_URL))),
                           ("/user/login", ("POST", post))])
    browser.cookie_expires = lambda name: None
    return browser


def attempt(browser):
    with mock.patch.object(account, "Browser", return_value=browser):
        return account.login(SPL, CARD, PIN, "f")


class SignInOutcomes(unittest.TestCase):
    def assertRefusal(self, browser, code, retryable):
        with self.assertLogs("bindery.bibliocommons", level="WARNING") as logs:
            with self.assertRaises(SiteError) as caught:
                attempt(browser)
        self.assertEqual((code, retryable), (caught.exception.code, caught.exception.retryable))
        written = "\n".join(logs.output) + caught.exception.message
        self.assertNotIn(CARD, written)
        self.assertNotIn(PIN, written)

    def test_the_form_shown_again_is_the_only_wrong_pin(self):
        self.assertRefusal(signing_in(page(LOGIN_PAGE, LOGIN_URL)), "auth_required", False)

    def test_the_form_again_with_an_anonymous_session_cookie_is_still_a_wrong_pin(self):
        # Rails hands every visitor a session_id; it says nothing about being signed in.
        self.assertRefusal(signing_in(page(LOGIN_PAGE, LOGIN_URL), {"session_id": "anon"}), "auth_required", False)

    def test_an_error_page_without_a_session_is_retryable_not_a_wrong_pin(self):
        outage = page("<h1>We'll be right back</h1>", "https://seattle.bibliocommons.com/maintenance")
        self.assertRefusal(signing_in(outage), "network", True)

    def test_a_firewall_refusing_the_form_is_retryable_not_a_wrong_pin(self):
        blocked = SiteError(SESSION_REFUSED, "the library refused the request (HTTP 403)", status=403)
        self.assertRefusal(signing_in(blocked), "network", True)

    def test_a_firewall_refusing_the_sign_in_page_is_retryable(self):
        blocked = SiteError(SESSION_REFUSED, "the library refused the request (HTTP 403)", status=403)
        self.assertRefusal(signing_in(page(LOGIN_PAGE), get_reply=blocked), "network", True)

    def test_a_server_error_on_the_form_stays_a_network_error(self):
        self.assertRefusal(signing_in(SiteError("network", "the library returned HTTP 503", status=503)), "network", True)

    def test_a_good_sign_in_logs_the_library_and_never_the_card(self):
        browser = signing_in(page(STATE_ONE_ACCOUNT), {"bc_access_token": "tkn"})
        with self.assertLogs("bindery.bibliocommons", level="INFO") as logs:
            session = attempt(browser)
        self.assertEqual("987654", session.account_id)
        self.assertIn("seattle", logs.output[-1])
        self.assertNotIn(CARD, "\n".join(logs.output))


class SessionLifetime(unittest.TestCase):
    def test_a_session_is_reused_for_hours_not_minutes(self):
        self.assertGreaterEqual(account.SESSION_TTL, 60 * 60)

    def test_the_librarys_cookie_expiry_wins_when_it_is_sooner(self):
        browser = signing_in(page(STATE_ONE_ACCOUNT), {"bc_access_token": "tkn"})
        browser.cookie_expires = lambda name: time.time() + 30 * 60 if name == "bc_access_token" else None
        with self.assertLogs("bindery.bibliocommons", level="INFO"):
            session = attempt(browser)
        self.assertAlmostEqual(25 * 60, session.lifetime, delta=5)

    def test_a_cached_session_is_marked_reused_and_signs_in_once(self):
        sessions, made = account.Sessions(), []

        def fake_login(library, card, pin, fingerprint):
            made.append(fingerprint)
            return account.Session(library=library, browser=None, account_id="1", fingerprint=fingerprint)

        with mock.patch.object(account, "login", side_effect=fake_login):
            first = sessions.get("acct", SPL, CARD, PIN)
            second = sessions.get("acct", SPL, CARD, PIN)
        self.assertIs(first, second)
        self.assertTrue(second.reused)
        self.assertEqual(1, len(made))

    def test_concurrent_requests_for_one_card_sign_in_once(self):
        sessions, made = account.Sessions(), []
        started = threading.Event()

        def slow_login(library, card, pin, fingerprint):
            made.append(fingerprint)
            started.set()
            time.sleep(0.2)
            return account.Session(library=library, browser=None, account_id="1", fingerprint=fingerprint)

        results = []
        with mock.patch.object(account, "login", side_effect=slow_login):
            threads = [threading.Thread(target=lambda: results.append(sessions.get("acct", SPL, CARD, PIN)))
                       for _ in range(3)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
        self.assertEqual(1, len(made))
        self.assertEqual(1, len({id(result) for result in results}))


class ReSigningIn(unittest.TestCase):
    """account.with_session: what a refused session means, and what it never means."""

    def setUp(self):
        self.sessions = account.Sessions()
        self.logins = 0

        def fake_login(library, card, pin, fingerprint):
            self.logins += 1
            return account.Session(library=library, browser=None, account_id="1", fingerprint=fingerprint)

        patcher = mock.patch.object(account, "login", side_effect=fake_login)
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_with(self, *outcomes):
        answers = list(outcomes)

        def fn(session):
            answer = answers.pop(0)
            if isinstance(answer, Exception):
                raise answer
            return answer

        return account.with_session(self.sessions, "acct", SPL, CARD, PIN, fn)

    def refused(self, status=401):
        return SiteError(SESSION_REFUSED, f"the library refused the request (HTTP {status})", status=status)

    def test_an_expired_reused_session_is_replaced_once(self):
        self.sessions.get("acct", SPL, CARD, PIN)  # cached from an earlier call
        self.assertEqual("snapshot", self.run_with(self.refused(), "snapshot"))
        self.assertEqual(2, self.logins)

    def test_a_brand_new_session_refused_is_retryable_and_does_not_sign_in_again(self):
        with self.assertRaises(SiteError) as caught:
            self.run_with(self.refused(403))
        self.assertEqual(("network", True), (caught.exception.code, caught.exception.retryable))
        self.assertEqual(1, self.logins)

    def test_a_refusal_right_after_signing_in_again_is_never_a_wrong_pin(self):
        self.sessions.get("acct", SPL, CARD, PIN)
        with self.assertRaises(SiteError) as caught:
            self.run_with(self.refused(), self.refused(403))
        self.assertEqual("network", caught.exception.code)
        self.assertIn("403", caught.exception.message)

    def test_other_errors_pass_through_untouched(self):
        with self.assertRaises(SiteError) as caught:
            self.run_with(SiteError("parse", "the library's holds list was not an object"))
        self.assertEqual("parse", caught.exception.code)


class CompleteOrError(unittest.TestCase):
    def snapshot_of(self, holds_body):
        browser = FakeBrowser([("/holds", gateway(holds_body)),
                               ("/checkouts", gateway({"checkouts": {"results": [], "pagination": {"pages": 1}},
                                                       "entities": {"checkouts": {}}}))],
                              {"bc_access_token": "tkn"})
        return account.snapshot(account.Session(library=SPL, browser=browser, account_id="42", fingerprint="f"))

    def test_a_body_that_is_not_a_listing_is_an_error_not_an_empty_account(self):
        for body in ({}, {"entities": {}}, {"error": {"message": "invalid_token"}}, {"borrowing": {}}):
            with self.subTest(body=body):
                with self.assertRaises(SiteError) as caught:
                    self.snapshot_of(body)
                self.assertEqual("parse", caught.exception.code)

    def test_a_real_empty_listing_is_an_empty_account(self):
        empty = {"entities": {"holds": {}}, "borrowing": {"holds": {"items": [], "pagination": {"pages": 0}}}}
        self.assertEqual([], self.snapshot_of(empty)["holds"])


class HoldOperations(unittest.TestCase):
    def test_every_advertised_operation_has_its_own_implementation(self):
        advertised = manifest.build_manifest()["circulation"]["holdOperations"]
        for operation in advertised:
            self.assertIn(operation, account.HOLD_OPERATIONS)
        for operation, perform in account.HOLD_OPERATIONS.items():
            if operation != "cancel":
                self.assertIsNot(account.cancel_hold, perform, f"{operation} must not cancel the hold")

    def test_the_card_number_is_stored_as_a_secret(self):
        fields = {f["key"]: f for f in manifest.build_manifest()["circulation"]["accountFields"]}
        self.assertEqual("secret", fields["card"]["type"])
        self.assertEqual("secret", fields["pin"]["type"])


class Transport(unittest.TestCase):
    """web.Browser: one retry for an idempotent read, a deadline for everything."""

    class Reply(io.BytesIO):
        def __init__(self, status, body=b"{}"):
            super().__init__(body)
            self.status = status
            self.headers = {}

        def geturl(self):
            return "https://gateway/holds"

        def __enter__(self):
            return self

        def __exit__(self, *exc):
            return False

    def http_error(self, status):
        return urllib.error.HTTPError("https://gateway/holds", status, "error", {}, io.BytesIO(b""))

    def browser(self, *answers):
        browser = web.Browser()
        browser._opener = mock.Mock()
        browser._opener.open.side_effect = list(answers)
        return browser

    def test_a_read_that_meets_a_502_is_tried_once_more(self):
        browser = self.browser(self.http_error(502), self.Reply(200, b'{"ok": true}'))
        with mock.patch.object(web.time, "sleep"):
            self.assertEqual({"ok": True}, browser.request("GET", "https://gateway/holds").json())
        self.assertEqual(2, browser._opener.open.call_count)

    def test_a_dropped_connection_on_a_read_is_tried_once_more(self):
        browser = self.browser(urllib.error.URLError("reset"), self.Reply(200))
        with mock.patch.object(web.time, "sleep"):
            browser.request("GET", "https://gateway/holds")
        self.assertEqual(2, browser._opener.open.call_count)

    def test_a_sign_in_post_is_never_repeated(self):
        browser = self.browser(self.http_error(502), self.Reply(200))
        with mock.patch.object(web.time, "sleep"), self.assertRaises(SiteError) as caught:
            browser.request("POST", "https://seattle.bibliocommons.com/user/login", form={"name": "x"})
        self.assertEqual("network", caught.exception.code)
        self.assertEqual(1, browser._opener.open.call_count)

    def test_nothing_is_sent_once_the_deadline_has_passed(self):
        browser = self.browser(self.Reply(200))
        with web.deadline(0.1):
            time.sleep(0.15)
            with self.assertRaises(SiteError) as caught:
                browser.request("GET", "https://gateway/holds")
        self.assertEqual("network", caught.exception.code)
        self.assertEqual(0, browser._opener.open.call_count)

    def test_each_request_waits_no_longer_than_the_time_left(self):
        browser = self.browser(self.Reply(200))
        with web.deadline(5):
            browser.request("GET", "https://gateway/holds")
        self.assertLessEqual(browser._opener.open.call_args.kwargs["timeout"], 5)

    def test_no_retry_when_the_deadline_leaves_no_room(self):
        browser = self.browser(self.http_error(503), self.Reply(200))
        with web.deadline(2), self.assertRaises(SiteError):
            browser.request("GET", "https://gateway/holds")
        self.assertEqual(1, browser._opener.open.call_count)


if __name__ == "__main__":
    unittest.main()
