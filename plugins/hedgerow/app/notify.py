"""Telling Bindery a source moved (protocol 3.7).

Everything else this plugin does happens because Bindery asked. This is the one thing it
says on its own, and only because Discord gives it information no poll could have found: the
author posts an advance copy at an arbitrary moment, and without a nudge the merged book
waits for the next scheduled sweep.

Three properties keep it from becoming a liability:

- **It carries nothing.** A source URL and a reason string. Chapters still travel the normal
  way, when Bindery comes to collect them.
- **It is best-effort.** Every failure is swallowed after a log line. The host's update
  schedule is the backstop, so a notification that never lands costs latency, never
  correctness — which is exactly why it is safe to never retry.
- **It is debounced.** A forwarded batch of five EPUBs is one notification, not five.
"""

from __future__ import annotations

import asyncio
import json
import logging
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from time import time
from typing import Optional

log = logging.getLogger("bindery.hedgerow")

SETTING_NOTIFY_URL = "notify_url"
SETTING_NOTIFY_TOKEN = "notify_token"

# Collapse a burst of arrivals into one call. Comfortably longer than the gap between
# messages in a batch of forwarded EPUBs, comfortably shorter than any update interval.
DEBOUNCE_SECONDS = 20.0

# A hint Bindery declines for timing is sent again when it says, this many times at most and
# never sooner than asked or later than the cap — so a chapter that lands during an update
# reaches the book minutes later, not at the next scheduled pass.
MAX_RETRIES = 6
MAX_RETRY_SECONDS = 600.0

_TIMEOUT = 10.0


def target_url(work) -> Optional[str]:
    """The URL to name a work by in a notification (protocol 3.7).

    The one Bindery filed the book under, once a supplement has told us; until then the
    work's own URL, which Bindery may not know yet.
    """
    if work is None:
        return None
    return work.bindery_url or work.source_url or work.hedgerow_url or None


@dataclass(frozen=True)
class Outcome:
    """What became of one notification: whether Bindery queued an update, and its words."""

    accepted: bool
    message: str
    at: float = field(default_factory=time)
    # Seconds Bindery asked us to wait before sending the same hint again (protocol 3.7):
    # it declined for timing only — an update is running, or one just ran.
    retry_after: Optional[float] = None


class Notifier:
    """Debounced, best-effort delivery of change hints.

    The endpoint and token are learned from response headers on requests Bindery makes, then
    persisted — the bot is not serving a request when a file arrives, so it cannot read them
    from anywhere else at that moment. They are re-learned on every request, which is what
    makes a host restart (and the new token it mints) invisible here.
    """

    def __init__(self, store):
        self._store = store
        self._pending: dict[str, asyncio.Task] = {}
        self._last: dict[str, Outcome] = {}

    # ------------------------------------------------------------ configuration

    def remember(self, url: Optional[str], token: Optional[str]) -> None:
        """Record the endpoint Bindery advertised, if it changed."""
        url = (url or "").strip()
        token = (token or "").strip()

        if not url or not token:
            return

        if self._store.get_setting(SETTING_NOTIFY_URL) != url:
            self._store.set_setting(SETTING_NOTIFY_URL, url)
        if self._store.get_setting(SETTING_NOTIFY_TOKEN) != token:
            self._store.set_setting(SETTING_NOTIFY_TOKEN, token)

    def configured(self) -> bool:
        return bool(self._store.get_setting(SETTING_NOTIFY_URL)
                    and self._store.get_setting(SETTING_NOTIFY_TOKEN))

    # ------------------------------------------------------------ sending

    def schedule(self, source_url: Optional[str], reason: str = "new-chapters", *, book: Optional[str] = None) -> None:
        """Queue a notification, collapsing repeats for the same book or source.

        `book` is the id a setup gave (protocol 3.9): Bindery finds the book by it whatever
        URL it is fetched from, so it is sent whenever it is known.
        """
        key = book or source_url
        if not key or not self.configured():
            return

        existing = self._pending.get(key)
        if existing is not None and not existing.done():
            return  # a call for this source is already pending; it will cover this arrival

        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return  # no loop: nothing to schedule onto, and this is never worth raising for

        self._pending[key] = loop.create_task(
            self._after_debounce(key, source_url, reason, book), name="hedgerow-notify")

    async def _after_debounce(self, key: str, source_url: Optional[str], reason: str,
                              book: Optional[str] = None) -> None:
        try:
            await asyncio.sleep(DEBOUNCE_SECONDS)
            for _ in range(1 + MAX_RETRIES):
                outcome = await asyncio.to_thread(self.send_now, source_url, reason, book)
                if outcome.accepted or not outcome.retry_after:
                    break
                await asyncio.sleep(min(max(outcome.retry_after, 1.0), MAX_RETRY_SECONDS))
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            log.info("change notification not delivered (%s); the host's schedule will catch it",
                     type(exc).__name__)
            self._record(key, Outcome(False, f"could not reach Bindery ({type(exc).__name__})"))
        finally:
            self._pending.pop(key, None)

    def send_now(self, source_url: Optional[str], reason: str, book: Optional[str] = None) -> Outcome:
        """Deliver a hint now and say what Bindery answered. Never raises.

        The debounced path ends here, and the answer is remembered (`last`) and logged — it is
        the only window onto why a hint did or did not land. Synchronous; run it off the loop.
        """
        key = book or source_url
        if not key:
            return Outcome(False, "this work has no book id or URL Bindery could know it by")
        if not self.configured():
            return Outcome(False, "Bindery has not told Hedgerow where to send updates yet — "
                                  "it does on its next request to the plugin")
        try:
            return self._post(source_url, reason, book)
        except Exception as exc:
            return self._record(key, Outcome(False, f"could not reach Bindery ({type(exc).__name__})"))

    def last(self, source_url: str) -> Optional[Outcome]:
        """What Bindery said the last time it was told about this source, if this process knows."""
        return self._last.get(source_url)

    def _record(self, source_url: str, outcome: Outcome) -> Outcome:
        self._last[source_url] = outcome
        return outcome

    def _post(self, source_url: Optional[str], reason: str, book: Optional[str] = None) -> Outcome:
        url = self._store.get_setting(SETTING_NOTIFY_URL)
        token = self._store.get_setting(SETTING_NOTIFY_TOKEN)

        if not url or not token:
            return Outcome(False, "no notification endpoint is known")

        payload = {"plugin": "hedgerow", "sourceUrl": source_url, "reason": reason}
        if book:
            payload["book"] = book
        body = json.dumps(payload).encode("utf-8")
        source_url = book or source_url or ""

        request = urllib.request.Request(url, data=body, method="POST")
        request.add_header("Content-Type", "application/json")
        request.add_header("Authorization", f"Bearer {token}")  # never logged

        try:
            with urllib.request.urlopen(request, timeout=_TIMEOUT) as response:
                payload = json.loads(response.read() or b"{}")
            accepted = response.status == 202 or bool(payload.get("accepted"))
            retry_after = _seconds(payload.get("retryAfter")) if not accepted else None
            log.info("notified Bindery about %s: %s", source_url,
                     "queued" if accepted else f"declined ({payload.get('reason')})"
                     + (f", retrying in {retry_after:.0f}s" if retry_after else ""))
            return self._record(source_url, Outcome(
                accepted, "update queued" if accepted else str(payload.get("reason") or "declined"),
                retry_after=retry_after))
        except urllib.error.HTTPError as exc:
            # 401 means the host restarted and minted a new token; the next request Bindery
            # makes will re-advertise it, so there is nothing to do but drop this one.
            log.info("Bindery refused a change notification: HTTP %s", exc.code)
            return self._record(source_url, Outcome(False, (
                "Bindery did not recognise Hedgerow's notification token — it changes when "
                "Bindery restarts, and is re-learned on Bindery's next request")
                if exc.code == 401 else f"Bindery refused the notification (HTTP {exc.code})"))


def _seconds(value) -> Optional[float]:
    """A positive number of seconds from the host, or None for anything else."""
    try:
        seconds = float(value)
    except (TypeError, ValueError):
        return None
    return seconds if seconds > 0 else None
