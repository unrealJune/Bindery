"""Adding Discord's advance chapters to a book another plugin fetched (protocol §3.9).

Hedgerow is a supplement, not a downloader. Bindery routes the serial to whichever plugin
reads its site — the WordPress serials plugin for hungryshedgerow.net, or any other — and
hands that plugin's EPUB here. This module is what
happens next, and it is the same merge Hedgerow always did; only where the base comes from
changed:

1. Find the work the base belongs to: by the book id it was set up for, else by URL, and
   never by title.
2. Ingest the base's chapters with first-seen precedence, so an advance copy that arrived
   first keeps its place and the site's later copy of the same chapter is dropped.
3. Reconcile everything held for the work into one order and write the book.

Pure and synchronous, against the store and two file paths, so it is tested without the
HTTP layer.
"""

from __future__ import annotations

import logging
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import List, Optional

from . import epub, merge
from .store import SOURCE_BASE, SOURCE_DISCORD, Ingest, Store, Work

log = logging.getLogger("bindery.hedgerow")


@dataclass
class Result:
    work: Work
    new_chapters: int
    total_chapters: int
    # Discord EPUBs that arrived since a supplement last reported, and how many chapters of
    # the book Discord supplied — what the fetch log says about where the book came from.
    ingests: List[Ingest] = field(default_factory=list)
    discord_chapters: int = 0
    # RFC 3339, set only when a Discord chapter in the book is newer than the update the
    # primary reported. The site's own date knows nothing of an advance copy, so without
    # this a book that gained a chapter today still says it was updated weeks ago.
    updated: Optional[str] = None


def apply(store: Store, base_path: str, out_path: str, *, url: str, metadata: dict,
          book: Optional[str] = None) -> Optional[Result]:
    """Merge the base at `base_path` into its work and write the book to `out_path`.

    None when the base names no work Hedgerow tracks — the protocol's `unchanged`: Bindery
    files the base as it is. A work is recognised by the book id it was set up for (protocol
    3.9 setup), else by the job's URL, the primary's `sourceUrl`, or any URL it has learned.
    """
    source_url = (metadata.get("sourceUrl") or "").strip() or None
    work = store.find_work_by_book(book) or store.find_work_by_urls([url, source_url])
    if work is None:
        return None

    # The URLs Bindery knows this book by, so the next handover and every change hint find
    # it without anyone linking it again.
    store.add_urls(work.id, [url, source_url])
    store.set_bindery_url(work.id, source_url or url)

    authors = metadata.get("authors") or []
    store.update_work(work.id, title=(metadata.get("title") or "").strip() or None,
                      author=str(authors[0]).strip() if authors else None)

    new_count = 0
    for chapter in epub.read_chapters(base_path):
        arc, part = merge.parse_number(chapter.title)
        if store.ingest_chapter(
            work_id=work.id,
            chapter_key=merge.chapter_key(chapter.title),
            source=SOURCE_BASE,
            title=chapter.title,
            body_html=chapter.body_html,
            arc=arc, part=part,
        ):
            new_count += 1

    work = store.get_work(work.id) or work
    ordered = merge.order_chapters(store.list_chapters(work.id))
    if not ordered:
        return None

    epub.build_epub(
        out_path,
        title=work.title,
        author=work.author,
        chapters=[epub.ParsedChapter(title=c.title, body_html=store.chapter_body(c.id)) for c in ordered],
        source_id=work.source_id,
        cover=epub.extract_cover(base_path),
    )
    log.info("supplemented work %s: %d new chapter(s) from the base, %d in all",
             work.id, new_count, len(ordered))
    return Result(work=work, new_chapters=new_count, total_chapters=len(ordered),
                  ingests=store.unreported_ingests(work.id),
                  discord_chapters=sum(1 for c in ordered if c.source == SOURCE_DISCORD),
                  updated=_updated(ordered, metadata.get("updated")))


def _updated(chapters, primary_updated) -> Optional[str]:
    """When the newest Discord chapter arrived, if that is later than the primary's date.

    None leaves the primary's `updated` standing (protocol 3.9: what a supplement leaves out
    is kept), which is right whenever the site has caught up with Discord.
    """
    stamps = [c.discord_ts or c.first_seen for c in chapters if c.source == SOURCE_DISCORD]
    if not stamps:
        return None
    newest = datetime.fromtimestamp(max(stamps), tz=timezone.utc)

    try:
        known = datetime.fromisoformat(str(primary_updated).strip().replace("Z", "+00:00"))
        if known.tzinfo is None:
            known = known.replace(tzinfo=timezone.utc)
        if known >= newest:
            return None
    except ValueError:
        pass  # absent or unreadable: ours is the only date there is

    return newest.strftime("%Y-%m-%dT%H:%M:%SZ")


# A long forwarded batch is named in full in Hedgerow's UI; the log line stays readable.
_TITLES_SHOWN = 5


def describe_ingest(ingest: Ingest) -> str:
    """One fetch-log line for a Discord EPUB. Single-line: titles come from the file."""
    when = ingest.discord_ts or ingest.received
    stamp = datetime.fromtimestamp(when, tz=timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    name = _one_line(ingest.filename) or "an EPUB"
    head = f"Discord: {name} posted {stamp}"
    if not ingest.added:
        held = f"all {ingest.chapters} chapter(s) were already held" if ingest.chapters \
            else "it held no readable chapters"
        return f"{head} added nothing ({held})"
    titles = [_one_line(t) for t in ingest.added[:_TITLES_SHOWN]]
    more = len(ingest.added) - len(titles)
    listed = "; ".join(titles) + (f"; and {more} more" if more > 0 else "")
    return f"{head} added {len(ingest.added)} chapter(s): {listed}"


def _one_line(text: str) -> str:
    return " ".join(str(text or "").split())
