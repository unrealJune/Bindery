"""The one HTTP client: urllib, retries, and the mapping of failures onto protocol error codes.

The WordPress serials plugin's client without its cookies, passwords, and politeness delay: a
shared article is one page load, and its images come from wherever the author put them.
Synchronous on purpose; a download runs in a worker thread (see `main.py`).
"""

from __future__ import annotations

import http.client
import logging
import re
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from typing import Callable, Dict, Optional

log = logging.getLogger("bindery.readwise")

USER_AGENT = (
    "Mozilla/5.0 (compatible; Bindery-Readwise/0.1; +https://github.com/OWNER/bindery) "
    "self-hosted ebook binder"
)
TIMEOUT = 30.0
MAX_PAGE = 16 * 1024 * 1024
ATTEMPTS = 3
MAX_RETRY_AFTER = 60.0


class FetchError(Exception):
    """A failure fetching a page, already classified into a protocol error code."""

    def __init__(self, code: str, message: str, retryable: Optional[bool] = None, status: int = 0):
        super().__init__(message)
        self.code = code
        self.message = message
        self.status = status
        self.retry_after: Optional[float] = None
        self.retryable = code in ("network", "rate_limited", "internal") if retryable is None else retryable


class Cancelled(Exception):
    """The job was cancelled; unwind without producing a result."""


@dataclass
class Response:
    url: str
    status: int
    body: bytes
    headers: Dict[str, str] = field(default_factory=dict)

    @property
    def text(self) -> str:
        return self.body.decode("utf-8", errors="replace")


def split(url: str) -> Optional[urllib.parse.SplitResult]:
    """`urlsplit` that answers None instead of raising. Article markup contains things
    like `http://[broken` and `:99999`, and one bad href must not lose the book."""
    try:
        parts = urllib.parse.urlsplit((url or "").strip())
        parts.port  # noqa: B018 - raises ValueError for an out-of-range or non-numeric port
        return parts
    except (ValueError, TypeError, AttributeError):
        return None


def to_uri(url: str) -> str:
    """Percent-encode an IRI: articles link images by whatever name the author gave the file,
    and `http.client` accepts only ASCII."""
    parts = split(url)
    if parts is None:
        return url
    try:
        host = (parts.hostname or "").encode("idna").decode("ascii")
    except UnicodeError:
        host = parts.hostname or ""
    netloc = host + (f":{parts.port}" if parts.port else "")
    safe = "/%:@!$&'()*+,;=~-._"
    return urllib.parse.urlunsplit((
        parts.scheme, netloc,
        urllib.parse.quote(parts.path, safe=safe),
        urllib.parse.quote(parts.query, safe=safe + "?"),
        "",
    ))


class Fetcher:
    def __init__(self, *, cancelled: Optional[Callable[[], bool]] = None,
                 sleep: Callable[[float], None] = time.sleep):
        self._cancelled = cancelled or (lambda: False)
        self._sleep = sleep

    def get(self, url: str, *, accept: str = "text/html,application/xhtml+xml;q=0.9,*/*;q=0.5",
            max_bytes: int = MAX_PAGE, attempts: int = ATTEMPTS) -> Response:
        parts = split(url)
        if parts is None or parts.scheme not in ("http", "https") or not parts.hostname:
            raise FetchError("unsupported_url", f"not an http(s) URL: {url[:200]}", retryable=False)
        attempt = 0
        while True:
            if self._cancelled():
                raise Cancelled()
            attempt += 1
            try:
                return self._once(url, accept, max_bytes)
            except FetchError as exc:
                if not exc.retryable or attempt >= attempts:
                    raise
                wait = exc.retry_after or 2.0 ** attempt
                log.info("retrying %s in %.0fs after %s", _short(url), wait, exc.code)
                self._wait(min(wait, MAX_RETRY_AFTER))

    def _once(self, url: str, accept: str, max_bytes: int) -> Response:
        headers = {
            "User-Agent": USER_AGENT,
            "Accept": accept,
            "Accept-Language": "en;q=0.9, *;q=0.5",
        }
        request = urllib.request.Request(to_uri(url), headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=TIMEOUT) as resp:
                body = resp.read(max_bytes + 1)
                if len(body) > max_bytes:
                    raise FetchError("parse", f"response from {_short(url)} exceeds {max_bytes} bytes",
                                     retryable=False)
                return Response(url=resp.geturl(), status=resp.status, body=body,
                                headers={k.lower(): v for k, v in resp.headers.items()})
        except urllib.error.HTTPError as exc:
            raise _classify_http(exc, url) from None
        except (urllib.error.URLError, http.client.HTTPException, OSError) as exc:
            reason = getattr(exc, "reason", exc)
            raise FetchError("network", f"could not reach {_short(url)}: {reason}") from None

    def _wait(self, seconds: float) -> None:
        # Sleep in slices so a cancelled job stops promptly even mid-backoff.
        deadline = time.monotonic() + seconds
        while True:
            if self._cancelled():
                raise Cancelled()
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            self._sleep(min(remaining, 0.5))


def _classify_http(exc: urllib.error.HTTPError, url: str) -> FetchError:
    status = exc.code
    headers = {k.lower(): v for k, v in (exc.headers or {}).items()}
    try:
        snippet = exc.read(4096).decode("utf-8", "replace")
    except Exception:  # the body is advisory only
        snippet = ""
    if status in (404, 410):
        return FetchError("not_found", f"{_short(url)} does not exist ({status})", status=status)
    if _is_challenge(status, headers, snippet):
        return FetchError(
            "network",
            f"{_short(url)} answered with a bot challenge (HTTP {status}); this site cannot be "
            "fetched without a browser",
            retryable=False, status=status)
    if status == 429 or status == 503:
        error = FetchError("rate_limited", f"{_short(url)} is throttling requests ({status})", status=status)
        retry_after = headers.get("retry-after", "")
        if retry_after.isdigit():
            error.retry_after = float(retry_after)
        return error
    if status in (401, 403):
        return FetchError("auth_required", f"{_short(url)} refused access ({status})", status=status)
    if status >= 500:
        return FetchError("network", f"{_short(url)} failed upstream ({status})", status=status)
    return FetchError("internal", f"{_short(url)} answered HTTP {status}", status=status)


def _is_challenge(status: int, headers: Dict[str, str], body: str) -> bool:
    if status not in (403, 429, 503):
        return False
    if headers.get("cf-mitigated") == "challenge":
        return True
    server = headers.get("server", "").lower()
    return "cloudflare" in server and ("Just a moment" in body or "challenge-platform" in body)


def _short(url: str) -> str:
    return url if len(url) <= 120 else url[:117] + "..."
