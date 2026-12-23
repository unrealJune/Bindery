"""Account parsing and sign-in, against a fake browser.

Unlike ``test_catalog.py``, most of these shapes are **reconstructed**, not captured — no library
credentials were used to build this plugin (see the docstring of ``app/account.py``). What
these tests pin down is the plugin's *behaviour* around those shapes: that a partial account
is never reported as complete, that unknown statuses are reported conservatively, that a
failed sign-in is ``auth_required``, and that secrets never appear in anything returned.
When the real shapes are confirmed, the fixtures here are what should change.
"""

import json
import unittest
from unittest import mock

from app import account, libraries
from app.web import Response, SiteError

SPL = libraries.Library("seattle", "The Seattle Public Library")
LOGIN_PAGE = '<form id="login"><input name="authenticity_token" type="hidden" value="tok123" />' \
             '<input name="user_pin" type="password" /></form>'


class FakeBrowser:
    """Answers requests from a URL-substring table and records what was asked."""

    def __init__(self, routes, cookies=None):
        self.routes = routes
        self.cookies = dict(cookies or {})
        self.calls = []

    def cookie(self, name):
        return self.cookies.get(name)

    def request(self, method, url, **kwargs):
        self.calls.append((method, url, kwargs))
        for fragment, reply in self.routes:
            if fragment in url and (not isinstance(reply, tuple) or reply[0] == method):
                reply = reply[1] if isinstance(reply, tuple) else reply
                if callable(reply):
                    reply = reply(method, url, kwargs)
                if isinstance(reply, Exception):
                    raise reply
                return reply
        raise AssertionError(f"unexpected request {method} {url}")


def page(body, url="https://seattle.bibliocommons.com/user_dashboard"):
    return Response(200, url, body.encode("utf-8"))


def gateway(payload):
    return Response(200, "https://gateway", json.dumps(payload).encode("utf-8"))


STATE_ONE_ACCOUNT = ('<script>window.__STATE__={"entities":{"accounts":{"987654":{"id":987654,'
                     '"barcode":"1000012345678","libId":246}}}}</script>')

BIBS = {
    "S246C1": {"id": "S246C1", "briefInfo": {"title": "Dune", "authors": ["Herbert, Frank"], "format": "BK",
                                             "superFormats": ["BOOKS"]},
               "policy": {"materialType": "PHYSICAL", "provider": "ILS", "holdable": True}, "availability": {}},
    "S246C2": {"id": "S246C2", "briefInfo": {"title": "Dune Messiah", "format": "EBOOK",
                                             "superFormats": ["ELECTRONIC_FORMATS"]},
               "policy": {"materialType": "DIGITAL", "provider": "OverDriveAPI"}, "availability": {}},
}


def holds_payload(entries, pages=1):
    return {"holds": {"results": list(entries), "pagination": {"page": 1, "pages": pages}},
            "entities": {"holds": entries, "bibs": BIBS}}


def session_with(routes):
    browser = FakeBrowser(routes, {"bc_access_token": "tkn", "session_id": "sid"})
    return account.Session(library=SPL, browser=browser, account_id="42", fingerprint="f")


class Snapshot(unittest.TestCase):
    def test_holds_and_loans_map_onto_protocol_states(self):
        session = session_with([
            ("/holds", gateway(holds_payload({
                "h1": {"holdsId": "h1", "metadataId": "S246C1", "status": "READY_FOR_PICKUP",
                       "pickupLocation": {"code": "3", "name": "Central Library"}, "pickupByDate": "2026-11-14"},
                "h2": {"holdsId": "h2", "metadataId": "S246C2", "status": "NOT_YET_AVAILABLE",
                       "holdsPosition": 4, "holdsCount": 31},
            }))),
            ("/checkouts", gateway({"checkouts": {"results": ["c1"], "pagination": {"pages": 1}},
                                    "entities": {"checkouts": {"c1": {"checkoutId": "c1", "metadataId": "S246C1",
                                                                      "dueDate": "2026-11-27", "status": "OUT"}},
                                                 "bibs": BIBS}})),
        ])

        result = account.snapshot(session)
        ready, queued = result["holds"]

        self.assertEqual(("ready", "physical", "Central Library", "2026-11-14"),
                         (ready["state"], ready["medium"], ready["pickupLocation"]["name"], ready["readyUntil"]))
        self.assertEqual(("pending", "digital", 4, 31),
                         (queued["state"], queued["medium"], queued["queuePosition"], queued["queueSize"]))
        self.assertEqual("Dune", ready["title"])
        self.assertEqual("https://seattle.bibliocommons.com/v2/record/S246C1", ready["url"])
        self.assertEqual({"id": "c1", "dueAt": "2026-11-27", "overdue": False, "itemId": "S246C1"},
                         {k: result["loans"][0][k] for k in ("id", "dueAt", "overdue", "itemId")})

    def test_the_session_travels_as_headers_and_the_account_id_as_a_query(self):
        session = session_with([("/holds", gateway(holds_payload({}))),
                                ("/checkouts", gateway({"checkouts": {"results": []}, "entities": {"checkouts": {}}}))])
        account.snapshot(session)

        method, url, kwargs = session.browser.calls[0]
        self.assertEqual("GET", method)
        self.assertIn("accountId=42", url)
        self.assertEqual("tkn", kwargs["headers"]["X-Access-Token"])

    def test_an_unknown_status_is_reported_as_still_queued(self):
        session = session_with([
            ("/holds", gateway(holds_payload({"h1": {"holdsId": "h1", "metadataId": "S246C1", "status": "LEVITATING"}}))),
            ("/checkouts", gateway({"checkouts": {"results": []}, "entities": {"checkouts": {}}})),
        ])
        with self.assertLogs("bindery.bibliocommons", "WARNING"):
            hold = account.snapshot(session)["holds"][0]
        self.assertEqual("pending", hold["state"])
        self.assertEqual("LEVITATING", hold["libraryStatus"])

    def test_a_listed_but_undescribed_hold_fails_the_whole_snapshot(self):
        payload = holds_payload({"h1": {"holdsId": "h1", "metadataId": "S246C1", "status": "IN_TRANSIT"}})
        payload["holds"]["results"].append("h-missing")
        session = session_with([("/holds", gateway(payload))])

        with self.assertRaises(SiteError) as caught:
            account.snapshot(session)
        self.assertEqual("parse", caught.exception.code)

    def test_every_page_is_read(self):
        def paged(method, url, kwargs):
            number = 1 if "page=1&" in url else 2
            return gateway({"holds": {"results": [f"h{number}"], "pagination": {"page": number, "pages": 2}},
                            "entities": {"holds": {f"h{number}": {"holdsId": f"h{number}", "metadataId": "S246C1",
                                                                  "status": "NOT_YET_AVAILABLE"}}, "bibs": BIBS}})
        session = session_with([("/holds", paged),
                                ("/checkouts", gateway({"checkouts": {"results": []}, "entities": {"checkouts": {}}}))])

        self.assertEqual(["h1", "h2"], [h["id"] for h in account.snapshot(session)["holds"]])

    def test_a_failed_page_is_an_error_not_a_shorter_list(self):
        def flaky(method, url, kwargs):
            if "page=1&" in url:
                return gateway({"holds": {"results": ["h1"], "pagination": {"pages": 2}},
                                "entities": {"holds": {"h1": {"holdsId": "h1", "metadataId": "S246C1",
                                                              "status": "NOT_YET_AVAILABLE"}}}})
            return SiteError("network", "page 2 timed out")
        session = session_with([("/holds", flaky)])

        with self.assertRaises(SiteError):
            account.snapshot(session)


class LiveShape(unittest.TestCase):
    def test_the_live_borrowing_envelope_is_paged(self):
        # Live gateway (Seattle, KCLS): the list is ``borrowing.<kind>.{items, pagination}``.
        # Ignoring it dropped the pagination, so page 2 would never have been read.
        def holds(number):
            return gateway({"entities": {"holds": {f"h{number}": {"holdsId": f"h{number}", "metadataId": "S246C1",
                                                                  "status": "ACTIVE"}}, "bibs": BIBS},
                            "borrowing": {"holds": {"items": [f"h{number}"],
                                                    "pagination": {"count": 2, "page": number, "limit": 1, "pages": 2}}}})
        # Checkouts first: its URL carries page=1 too. With the routes the other way round the
        # checkouts call was answered with a holds page, and only passed because a listing
        # that was not one used to read as "no loans".
        session = session_with([
            ("/checkouts", gateway({"entities": {"checkouts": {}}, "borrowing": {"checkouts": {
                "items": [], "pagination": {"count": 0, "page": 1, "limit": 50, "pages": 0}}}})),
            ("page=1", holds(1)), ("page=2", holds(2))])
        self.assertEqual(["h1", "h2"], [h["id"] for h in account.snapshot(session)["holds"]])


class SignIn(unittest.TestCase):
    def test_a_refused_pin_is_auth_required(self):
        browser = FakeBrowser([("/user/login", page(LOGIN_PAGE, "https://seattle.bibliocommons.com/user/login"))])
        with mock.patch.object(account, "Browser", return_value=browser):
            with self.assertRaises(SiteError) as caught:
                account.login(SPL, "1000012345678", "0000", "f")
        self.assertEqual("auth_required", caught.exception.code)
        self.assertNotIn("1000012345678", caught.exception.message)

    def test_a_good_sign_in_posts_the_form_and_finds_the_account(self):
        def post(method, url, kwargs):
            browser.cookies["bc_access_token"] = "tkn"
            return page(STATE_ONE_ACCOUNT)
        browser = FakeBrowser([("/user/login", ("GET", page(LOGIN_PAGE))), ("/user/login", ("POST", post))])

        with mock.patch.object(account, "Browser", return_value=browser):
            session = account.login(SPL, "1000012345678", "1234", "f")

        form = browser.calls[1][2]["form"]
        self.assertEqual(("tok123", "1000012345678", "1234"), (form["authenticity_token"], form["name"], form["user_pin"]))
        self.assertEqual("987654", session.account_id)

    def test_a_changed_pin_drops_the_cached_session(self):
        sessions = account.Sessions()
        made = []

        def fake_login(library, card, pin, fingerprint):
            made.append(pin)
            return account.Session(library=library, browser=None, account_id="1", fingerprint=fingerprint)

        with mock.patch.object(account, "login", side_effect=fake_login):
            sessions.get("acct", SPL, "1000", "1111")
            sessions.get("acct", SPL, "1000", "1111")
            sessions.get("acct", SPL, "1000", "2222")

        self.assertEqual(["1111", "2222"], made)

    def test_both_login_requests_ask_for_html(self):
        # With the client's default Accept (JSON first) the site answers with a JSON modal
        # fragment whose markup is escaped and has no form token. Verified against live Seattle.
        def post(method, url, kwargs):
            browser.cookies["bc_access_token"] = "tkn"
            return page(STATE_ONE_ACCOUNT)
        browser = FakeBrowser([("/user/login", ("GET", page(LOGIN_PAGE))), ("/user/login", ("POST", post))])

        with mock.patch.object(account, "Browser", return_value=browser):
            account.login(SPL, "1000012345678", "1234", "f")

        for _, _, kwargs in browser.calls:
            self.assertEqual("text/html", kwargs["headers"]["Accept"])

    def test_the_account_id_is_the_users_account_not_the_user_id(self):
        # Live Seattle: the user id and the account id are different numbers, and the gateway
        # answers 500 if given the user id. The legacy dashboard carries "user":{"id":...} only;
        # the /v2/ pages embed the state that lists the user's accounts.
        dashboard = '<script>var c={"user":{"id":111111,"name":"x"}};</script>'
        v2 = ('<script>{"auth":{"currentUserId":111111},"entities":{"users":{"111111":{"staff":false,'
              '"accounts":[222222],"loggedIn":true}},"accounts":{"222222":{"id":222222}}}}</script>')

        def post(method, url, kwargs):
            browser.cookies["bc_access_token"] = "tkn"
            return page(dashboard)
        browser = FakeBrowser([("/user/login", ("GET", page(LOGIN_PAGE))), ("/user/login", ("POST", post)),
                               ("/v2/holds", page(v2))])

        with mock.patch.object(account, "Browser", return_value=browser):
            session = account.login(SPL, "1000012345678", "1234", "f")

        self.assertEqual("222222", session.account_id)

    def _sign_in(self, state, card="1000012345678"):
        def post(method, url, kwargs):
            browser.cookies["bc_access_token"] = "tkn"
            return page(state)
        browser = FakeBrowser([("/user/login", ("GET", page(LOGIN_PAGE))), ("/user/login", ("POST", post))])
        with mock.patch.object(account, "Browser", return_value=browser):
            return account.login(SPL, card, "1234", "f")

    def test_the_account_is_the_one_whose_barcode_is_the_card(self):
        # Live KCLS: a user whose home library is Seattle also holds a KCLS account. The
        # first listed account is Seattle's; asking the KCLS gateway for it, or for the
        # Syndetics "accountId" below, answers 500.
        state = ('<script>{"syndeticsUnbound":{"isEnabled":true,"accountId":"4640"},'
                 '"entities":{"accounts":{"111111":{"id":111111,"barcode":"2000000000001","libId":246},'
                 '"222222":{"id":222222,"barcode":"1000012345678","libId":82}},'
                 '"users":{"9":{"accounts":[111111,222222]}}}}</script>')
        self.assertEqual("222222", self._sign_in(state).account_id)

    def test_the_syndetics_widget_id_is_never_an_account(self):
        state = '<script>{"syndeticsUnbound":{"isEnabled":true,"accountId":"4640","instanceId":""}}</script>'
        browser = FakeBrowser([("/user/login", ("GET", page(LOGIN_PAGE))),
                               ("/user/login", ("POST", lambda m, u, k: browser.cookies.update(bc_access_token="t") or page(state))),
                               ("/v2/holds", page(state))])
        with mock.patch.object(account, "Browser", return_value=browser):
            with self.assertRaises(SiteError) as caught:
                account.login(SPL, "1000012345678", "1234", "f")
        self.assertEqual("parse", caught.exception.code)

    def test_several_accounts_and_none_matching_is_ambiguous_not_a_guess(self):
        state = ('<script>{"accounts":{"1":{"id":1,"barcode":"2000000000001"},'
                 '"2":{"id":2,"barcode":"2000000000002"}}}</script>')
        browser = FakeBrowser([("/user/login", ("GET", page(LOGIN_PAGE))),
                               ("/user/login", ("POST", lambda m, u, k: browser.cookies.update(bc_access_token="t") or page(state))),
                               ("/v2/holds", page(state))])
        with mock.patch.object(account, "Browser", return_value=browser):
            with self.assertRaises(SiteError) as caught:
                account.login(SPL, "1000012345678", "1234", "f")
        self.assertEqual("parse", caught.exception.code)

    def test_no_account_anywhere_is_a_parse_error(self):
        def post(method, url, kwargs):
            browser.cookies["bc_access_token"] = "tkn"
            return page("<p>dashboard</p>")
        browser = FakeBrowser([("/user/login", ("GET", page(LOGIN_PAGE))), ("/user/login", ("POST", post)),
                               ("/v2/holds", page("<p>nothing</p>"))])
        with mock.patch.object(account, "Browser", return_value=browser):
            with self.assertRaises(SiteError) as caught:
                account.login(SPL, "1000012345678", "1234", "f")
        self.assertEqual("parse", caught.exception.code)


class FormToken(unittest.TestCase):
    def test_attribute_order_and_quote_style_do_not_matter(self):
        for markup in ('<input name="authenticity_token" type="hidden" value="a+b/c=" />',
                       "<input type='hidden' value='a+b/c=' name='authenticity_token'>"):
            self.assertEqual("a+b/c=", account.find_token(markup))

    def test_the_json_fragment_the_site_sends_for_a_json_accept_has_no_token(self):
        fragment = json.dumps({"html": '<input name="authenticity_token" value="x">'})
        self.assertIsNone(account.find_token(fragment))


class Holds(unittest.TestCase):
    def test_a_selected_pickup_branch_uses_the_web_clients_material_params(self):
        session = session_with([("/holds", gateway({"successCount": 1}))])

        account.place_hold(session, "S246C1307417", "3")

        method, url, kwargs = session.browser.calls[0]
        self.assertEqual(("POST", f"{SPL.gateway}/holds?locale=en-US"), (method, url))
        self.assertEqual({
            "metadataId": "S246C1307417",
            "materialType": "PHYSICAL",
            "accountId": 42,
            "enableSingleClickHolds": False,
            "materialParams": {"branchId": "3", "expiryDate": None, "errorMessageLocale": "en-US"},
        }, kwargs["json_body"])

    def test_no_selected_branch_uses_only_this_accounts_preferred_location(self):
        state = ('<script>{"entities":{"accounts":{'
                 '"11":{"preferredLocations":["OTHER"]},'
                 '"42":{"preferredLocations":["PREFERRED","SECOND"]}}}}</script>')
        session = session_with([("/v2/holds", page(state)), ("/holds", gateway({"successCount": 1}))])

        account.place_hold(session, "S246C1250801", None)

        body = session.browser.calls[-1][2]["json_body"]
        self.assertEqual("PREFERRED", body["materialParams"]["branchId"])

    def test_the_enabled_single_click_pickup_branch_takes_precedence(self):
        state = ('<script>{"accounts":{"42":{"preferredLocations":["PREFERRED"],'
                 '"singleClickHoldsSettings":{"enabled":true,"branchId":"SAVED"}}}}</script>')
        session = session_with([("/v2/holds", page(state)), ("/holds", gateway({"successCount": 1}))])

        account.place_hold(session, "S246C1250801", None)

        self.assertEqual("SAVED", session.browser.calls[-1][2]["json_body"]["materialParams"]["branchId"])

    def test_no_preferred_branch_uses_the_web_clients_empty_branch_code(self):
        session = session_with([
            ("/v2/holds", page('<script>{"accounts":{"42":{"preferredLocations":[]}}}</script>')),
            ("/holds", gateway({"successCount": 1})),
        ])

        account.place_hold(session, "S246C1250801", None)

        self.assertEqual("", session.browser.calls[-1][2]["json_body"]["materialParams"]["branchId"])

    def test_missing_account_settings_never_uses_another_cards_branch_or_places_a_hold(self):
        session = session_with([
            ("/v2/holds", page('<script>{"accounts":{"11":{"preferredLocations":["OTHER"]}}}</script>')),
        ])

        with self.assertRaises(SiteError) as caught:
            account.place_hold(session, "S246C1250801", None)

        self.assertEqual("parse", caught.exception.code)
        self.assertEqual(["GET"], [method for method, _, _ in session.browser.calls])

    def test_malformed_pickup_settings_never_place_a_hold(self):
        for settings in ({"preferredLocations": ""},
                         {"preferredLocations": [False]},
                         {"singleClickHoldsSettings": []},
                         {"singleClickHoldsSettings": {"enabled": True, "branchId": False}}):
            with self.subTest(settings=settings):
                state = json.dumps({"accounts": {"42": settings}})
                session = session_with([("/v2/holds", page(state))])

                with self.assertRaises(SiteError) as caught:
                    account.place_hold(session, "S246C1250801", None)

                self.assertEqual("parse", caught.exception.code)
                self.assertEqual(["GET"], [method for method, _, _ in session.browser.calls])

    def test_a_refusal_becomes_a_circulation_error_code(self):
        refusal = Response(409, "https://gateway", b'{"error":{"message":"You already have a hold on this title"}}')
        session = session_with([("/holds", refusal)])

        with self.assertRaises(SiteError) as caught:
            account.place_hold(session, "S246C1", "3")
        self.assertEqual("already_held", caught.exception.code)

        body = session.browser.calls[0][2]["json_body"]
        self.assertEqual({"metadataId": "S246C1", "materialType": "PHYSICAL", "accountId": 42},
                         {k: body[k] for k in ("metadataId", "materialType", "accountId")})
        self.assertEqual("3", body["materialParams"]["branchId"])


class CancelHold(unittest.TestCase):
    LISTED = {"7": {"holdsId": "h7", "metadataId": "S246C2"}, "8": {"holdsId": "h8", "metadataId": "S246C1"}}

    def cancel(self, reply, hold_id="h8"):
        self.session = session_with([
            ("/holds", ("GET", gateway(holds_payload(self.LISTED)))),
            ("/holds", ("DELETE", reply)),
        ])
        account.cancel_hold(self.session, hold_id)

    def test_the_body_is_the_web_clients_and_names_the_holds_own_bib(self):
        self.cancel(gateway({"failures": []}))

        method, url, kwargs = self.session.browser.calls[-1]
        self.assertEqual(("DELETE", f"{SPL.gateway}/holds?locale=en-US"), (method, url))
        self.assertEqual({"accountId": 42, "holdIds": ["h8"], "metadataIds": ["S246C1"]}, kwargs["json_body"])

    def test_an_empty_reply_is_a_success(self):
        self.cancel(Response(204, "https://gateway", b""))

    def test_a_200_that_lists_a_failure_is_a_refusal(self):
        for failure, expected in (
                ({"id": "h8", "errorResponseDTO": {"message": "Hold is in transit"}}, "Hold is in transit"),
                ({"id": "h8"}, "refused to cancel")):
            with self.subTest(failure=failure), self.assertRaises(SiteError) as caught:
                self.cancel(gateway({"failures": [failure]}))
            self.assertFalse(caught.exception.retryable)
            self.assertIn(expected, caught.exception.message)

    def test_a_hold_the_library_no_longer_lists_is_never_sent(self):
        with self.assertRaises(SiteError) as caught:
            self.cancel(gateway({}), hold_id="gone")
        self.assertEqual("not_found", caught.exception.code)
        self.assertEqual(["GET"], [method for method, _, _ in self.session.browser.calls])


if __name__ == "__main__":
    unittest.main()
