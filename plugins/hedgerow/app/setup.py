"""Setting a Bindery book up with Hedgerow from the book's own page (protocol §3.9 setup).

Before this, a book was Hedgerow's only if one of its URLs happened to match a URL the work
was bound by in Discord, which is how the mirror's table of contents and the channel's posted
link ended up two strangers. Now Bindery asks, per book, what Hedgerow holds (`status`), and
an admin answers it once (`setup`): which work the book is, and which Discord channel feeds it.

Pure and synchronous against the store, so it is tested without HTTP. `channels` is the bot's
watched channels as (id, label) pairs; this module never talks to Discord.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Dict, List, Optional, Sequence, Tuple

from .store import Store, Work

FIELD_CHANNEL = "channel"
MAX_CANDIDATES = 10

Channels = Sequence[Tuple[str, str]]


class SetupError(Exception):
    """A refusal, carried to HTTP as the §7 envelope with this status."""

    def __init__(self, status: int, code: str, message: str):
        super().__init__(message)
        self.status = status
        self.code = code
        self.message = message


@dataclass
class Request:
    book: str
    urls: List[str]
    title: str = ""
    authors: Optional[List[str]] = None


def describe(store: Store, work: Work, channels: Channels) -> dict:
    """`{id, title, detail}` for a work — what the book page shows of it."""
    chapters = len(store.list_chapters(work.id))
    labels = dict(channels)
    parts = [f"{chapters} Discord chapter{'s' if chapters != 1 else ''}"]
    parts += [labels.get(channel, channel) for channel in store.channels_of(work.id)]
    return {"id": str(work.id), "title": _line(work.title or f"Work {work.id}"), "detail": _line(" · ".join(parts))}


def find(store: Store, book: str, urls: Sequence[str]) -> Optional[Work]:
    """The work a book is: set up for it by id, else named by one of its URLs."""
    return store.find_work_by_book(book) or store.find_work_by_urls(list(urls))


def status(store: Store, request: Request, channels: Channels) -> dict:
    work = find(store, request.book, request.urls)
    fields = _fields(channels)
    if work is not None:
        bound = store.channels_of(work.id)
        values = {FIELD_CHANNEL: bound[0]} if fields and bound else {}
        return {"registered": True, "work": describe(store, work, channels), "candidates": [],
                "fields": fields, "values": values}
    return {"registered": False, "work": None,
            "candidates": [describe(store, w, channels) for w in _candidates(store, request.title)],
            "fields": fields, "values": {}}


def setup(store: Store, request: Request, work_id: Optional[str], values: Dict[str, str],
          channels: Channels) -> dict:
    """Set the book up: attach it to `work_id` (None: a new work for it), bind its channel."""
    if work_id is None or work_id == "":
        work = None
    else:
        try:
            work = store.get_work(int(work_id))
        except (TypeError, ValueError):
            work = None
        if work is None:
            raise SetupError(404, "not_found", f"Hedgerow has no work {work_id}")

    channel = values.get(FIELD_CHANNEL)
    if channel:
        watched = {cid for cid, _ in channels}
        if channel not in watched:
            raise SetupError(422, "internal", "Hedgerow's bot doesn't watch that channel")
        owner = store.work_for_channel(channel)
        if owner is not None and (work is None or owner != work.id):
            taken = store.get_work(owner)
            name = taken.title if taken else f"work {owner}"
            raise SetupError(409, "internal",
                             f"That channel already feeds “{name}”. Unbind it on Hedgerow's Sources page first.")

    if work is None:
        authors = request.authors or []
        work = store.create_work(title=request.title, author=str(authors[0]) if authors else "")

    store.set_work_book(work.id, request.book)
    # URLs another work already holds stay with it: taking one would merge two works'
    # chapters behind someone's back. The book id is what identifies it from now on.
    store.add_urls(work.id, request.urls)

    if FIELD_CHANNEL in values:
        for bound in store.channels_of(work.id):
            if bound != channel:
                store.unbind_channel(bound)
        if channel:
            store.bind_channel(channel, work.id)

    return {"registered": True, "work": describe(store, store.get_work(work.id) or work, channels)}


def _fields(channels: Channels) -> List[dict]:
    """The setup form Bindery renders. No channels watched, nothing to choose between."""
    if not channels:
        return []
    return [{
        "key": FIELD_CHANNEL,
        "label": "Discord channel",
        "type": "select",
        "options": [{"value": "", "label": "None"}] + [{"value": cid, "label": label} for cid, label in channels],
    }]


def _candidates(store: Store, title: str) -> List[Work]:
    """Works the book might be, the same title first. Suggestions for a person — never a match."""
    wanted = (title or "").strip().casefold()
    works = [w for w in store.list_works() if not w.bindery_book]
    works.sort(key=lambda w: (w.title.strip().casefold() != wanted, w.title.casefold()))
    return works[:MAX_CANDIDATES]


def _line(text: str, limit: int = 200) -> str:
    collapsed = " ".join(str(text or "").split())
    return collapsed[:limit]
