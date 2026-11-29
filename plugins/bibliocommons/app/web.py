"""A deliberately small HTTP client: urllib, a cookie jar, timeouts, and error classes.

Standard library on purpose, like Hedgerow's store: every module that touches the network
goes through here, so the parsers can be tested with no dependencies at all, and the image's
whole dependency tree is FastAPI and uvicorn.
"""

from __future__ import annotations

import contextlib
import http.cookiejar
import json
import socket
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from typing import Any, Iterator, Optional

USER_AGENT = "Mozilla/5.0 (compatible; Bindery-BiblioCommons/0.1; self-hosted library client)"
TIMEOUT = 20.0
MAX_BODY = 8 * 1024 * 1024
# One quiet retry for an idempotent GET that met a blip (a reset connection, a 502 from the
# library's load balancer). Never for a POST or DELETE: a repeated sign-in is a second failed
# attempt against the card if the first one was in fact evaluated.
GET_RETRY_PAUSE = 1.5
RETRY_STATUSES = (502, 503, 504)

# Codes the protocol defines. Anything else raised inside the plugin is an internal signal
# (below) and must be translated before it leaves.
PROTOCOL_CODES = frozenset({
    "unsupported_url", "not_found", "auth_required", "rate_limited", "network", "parse", "cancelled",
    "internal", "not_holdable", "already_held", "hold_limit", "account_blocked",
})

# The library answered 401/403 to a request made with a session. That says the *session* was
# refused — expired, revoked, or a bot check in front of the gateway — not that the card's
# PIN is wrong. Only the sign-in form rejecting the credentials can say that (account.login).
SESSION_REFUSED = "session_refused"

_local = threading.local()


@contextlib.contextmanager
def deadline(seconds: float) -> Iterator[None]:
    """Bounds every request made on this thread inside the block by one shared deadline.

    The caller's timeout (main.run) can only stop *waiting* for a worker thread; it cannot
    stop the thread. Without this, a slow library keeps a thread making request after request
    long after the host has given up and reported the call as failed.
    """
    previous = getattr(_local, "deadline", None)
    _local.deadline = time.monotonic() + seconds
    try:
        yield
    finally:
        _local.deadline = previous


def _remaining() -> Optional[float]:
    until = getattr(_local, "deadline", None)
    return None if until is None else until - time.monotonic()


class SiteError(Exception):
    """A failure talking to the library, already classified into a protocol error code."""

    def __init__(self, code: str, message: str, retryable: Optional[bool] = None, status: Optional[int] = None):
        super().__init__(message)
        self.code = code
        self.message = message
        self.retryable = code in ("network", "rate_limited", "internal") if retryable is None else retryable
        self.status = status

    def __str__(self) -> str:
        return f"{self.code}: {self.message}"


@dataclass
class Response:
    status: int
    url: str
    body: bytes
    headers: dict = field(default_factory=dict)

    @property
    def text(self) -> str:
        return self.body.decode("utf-8", errors="replace")

    def json(self) -> Any:
        try:
            return json.loads(self.body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise SiteError("parse", f"the library answered with something that is not JSON ({exc.__class__.__name__})")


class Browser:
    """One cookie jar, i.e. one signed-in (or anonymous) visitor."""

    def __init__(self) -> None:
        self.jar = http.cookiejar.CookieJar()
        self._opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))

    def cookie(self, name: str) -> Optional[str]:
        found = self._cookie(name)
        return found.value if found else None

    def cookie_expires(self, name: str) -> Optional[float]:
        """When the library said the cookie lapses (epoch seconds), or None for a session cookie."""
        found = self._cookie(name)
        return float(found.expires) if found and found.expires else None

    def _cookie(self, name: str):
        for cookie in self.jar:
            if cookie.name == name and (cookie.domain or "").endswith("bibliocommons.com"):
                return cookie
        return None

    def request(
        self,
        method: str,
        url: str,
        *,
        form: Optional[dict] = None,
        json_body: Any = None,
        headers: Optional[dict] = None,
        ok: tuple = (200,),
    ) -> Response:
        data = None
        sent = {"User-Agent": USER_AGENT, "Accept": "application/json, text/html;q=0.9"}
        if form is not None:
            data = urllib.parse.urlencode(form).encode("utf-8")
            sent["Content-Type"] = "application/x-www-form-urlencoded"
        elif json_body is not None:
            data = json.dumps(json_body).encode("utf-8")
            sent["Content-Type"] = "application/json"
        sent.update(headers or {})

        attempts = 2 if method == "GET" else 1
        for attempt in range(1, attempts + 1):
            try:
                response = self._send(urllib.request.Request(url, data=data, headers=sent, method=method))
            except SiteError as exc:
                if attempt < attempts and exc.code == "network" and _pause_allows(GET_RETRY_PAUSE):
                    continue
                raise
            if response.status in ok:
                return response
            if attempt < attempts and response.status in RETRY_STATUSES and _pause_allows(GET_RETRY_PAUSE):
                continue
            raise classify(response)
        raise AssertionError("unreachable")

    def _send(self, request: urllib.request.Request) -> Response:
        remaining = _remaining()
        if remaining is not None and remaining <= 0.5:
            raise SiteError("network", "the library took too long to answer")
        timeout = TIMEOUT if remaining is None else max(0.5, min(TIMEOUT, remaining))
        try:
            with self._opener.open(request, timeout=timeout) as reply:
                body = reply.read(MAX_BODY + 1)
                if len(body) > MAX_BODY:
                    raise SiteError("parse", "the library's response was implausibly large")
                return Response(reply.status, reply.geturl(), body, dict(reply.headers))
        except urllib.error.HTTPError as exc:
            return Response(exc.code, request.full_url, exc.read(64 * 1024) if exc.fp else b"", dict(exc.headers or {}))
        except (urllib.error.URLError, socket.timeout, TimeoutError, ConnectionError) as exc:
            reason = getattr(exc, "reason", exc)
            raise SiteError("network", f"could not reach the library ({reason})")


def _pause_allows(seconds: float) -> bool:
    """Sleeps before a retry, unless that would run past the call's deadline."""
    remaining = _remaining()
    if remaining is not None and remaining < seconds + 2:
        return False
    time.sleep(seconds)
    return True


def classify(response: Response) -> SiteError:
    error = {}
    try:
        body = json.loads(response.body.decode("utf-8")) if response.body else {}
        error = (body.get("error") if isinstance(body, dict) else None) or {}
    except (UnicodeDecodeError, json.JSONDecodeError):
        pass
    # The gateway answers 403 for a subdomain that is not (or no longer) a public BiblioCommons
    # catalog. That is a wrong library, not a wrong PIN, and must not be reported as one.
    if isinstance(error, dict) and error.get("code") == "not_available":
        return SiteError("not_found", "this library's catalog is not available through BiblioCommons", retryable=False)
    if response.status in (401, 403):
        # Not auth_required: see SESSION_REFUSED. The caller decides what a refusal means.
        return SiteError(SESSION_REFUSED, f"the library refused the request (HTTP {response.status})",
                         retryable=True, status=response.status)
    if response.status == 404:
        return SiteError("not_found", "the library has no such record", status=404)
    if response.status == 429:
        return SiteError("rate_limited", "the library is throttling requests", status=429)
    if response.status >= 500:
        return SiteError("network", f"the library returned HTTP {response.status}", status=response.status)
    detail = str(error.get("message") or "") if isinstance(error, dict) else ""
    return SiteError("internal", f"the library returned HTTP {response.status}{': ' + detail[:200] if detail else ''}",
                     retryable=False, status=response.status)


def to_protocol(exc: SiteError) -> SiteError:
    """The error as the protocol may carry it. An internal signal never leaves the plugin."""
    if exc.code in PROTOCOL_CODES:
        return exc
    if exc.code == SESSION_REFUSED:
        return SiteError("network", exc.message, retryable=True, status=exc.status)
    return SiteError("internal", exc.message, retryable=True, status=exc.status)
