"""Reading a `readwise.io/reader/shared/<id>` page.

The page carries everything its own script needs in one JSON block, `#data_for_js`: the
article's HTML (`source_content`) and the sharer's Reader record for it (`documents`). That
block is read rather than the rendered markup, which holds less.

The record is the sharer's own, so it also has things that are theirs and not the article's:
their name, how far they read, when they opened it. None of that goes into the book.
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Any, List, Optional

from .dom import squash

TAG = "Readwise"  # on every book from here, whatever tags Reader had
MAX_TAG = 100

_URL = re.compile(r"^https?://(?:www\.)?readwise\.io/reader/shared/([0-9a-z]+)/?(?:[?#]|$)", re.I)
_DATA = re.compile(r"""<script\b[^>]*\bid=["']data_for_js["'][^>]*>(.*?)</script>""", re.S | re.I)
# What XML (and so an EPUB) cannot hold; JSON escapes can smuggle any of it in.
_UNPRINTABLE = re.compile("[\x00-\x08\x0b\x0c\x0e-\x1f\ud800-\udfff\ufffe\uffff]")
_EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)


class SharedError(Exception):
    """The page cannot become a book. Carries a protocol error code; never retryable."""

    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


@dataclass
class Article:
    id: str
    title: str
    content: str
    author: Optional[str] = None
    summary: Optional[str] = None
    language: Optional[str] = None
    site_name: Optional[str] = None
    original_url: Optional[str] = None
    image_url: Optional[str] = None
    published: Optional[str] = None
    updated: Optional[str] = None
    tags: List[str] = field(default_factory=list)

    @property
    def source_id(self) -> str:
        return f"readwise:{self.id}"

    @property
    def source_url(self) -> str:
        """The shared link, not the original: it is what this plugin can read again."""
        return source_url(self.id)


def shared_id(url: str) -> Optional[str]:
    match = _URL.match((url or "").strip())
    return match.group(1).lower() if match else None


def source_url(document_id: str) -> str:
    return f"https://readwise.io/reader/shared/{document_id}"


def parse(page: str, document_id: str) -> Article:
    match = _DATA.search(page or "")
    if not match:
        raise SharedError("parse", "the page has no article data; Readwise may have changed its shared pages")
    try:
        data = json.loads(match.group(1))
        document = data["documents"][data.get("document_id") or document_id]
        if not isinstance(document, dict):
            raise TypeError("document is not an object")
    except (ValueError, KeyError, TypeError, AttributeError) as exc:
        raise SharedError("parse", f"the page's article data could not be read ({type(exc).__name__})") from None

    content = data.get("source_content")
    if not isinstance(content, str) or not content.strip():
        category = _text(document.get("category")) or _text(data.get("category")) or "document"
        raise SharedError("unsupported_url", f"this shared {category} has no article text to make a book from")

    return Article(
        id=document_id,
        title=_text(document.get("title")) or "Untitled",
        content=content,
        author=_text(document.get("author")),
        # `generated_summary` is Reader's machine-written one: better than nothing, only.
        summary=_text(document.get("summary")) or _text(document.get("generated_summary")),
        language=_text(document.get("language")),
        site_name=_text(document.get("site_name")),
        original_url=_http(document.get("url")) or _http(data.get("source_url")),
        image_url=_http(document.get("image_url")),
        published=timestamp(document.get("published_date")),
        updated=_updated(document),
        tags=tags(document.get("tags")),
    )


def tags(value: Any) -> List[str]:
    """`Readwise`, then the document's own tags.

    Reader keys tags by a normalized name and keeps the one the person typed in `name`. A
    plain list, or a value that is not an object, is read too rather than losing the tags.
    """
    if isinstance(value, dict):
        found = [(tag.get("name") if isinstance(tag, dict) else None) or key for key, tag in value.items()]
    elif isinstance(value, list):
        found = [tag.get("name") if isinstance(tag, dict) else tag for tag in value]
    else:
        found = []
    result, seen = [], set()
    for name in [TAG, *found]:
        name = (_text(name) or "")[:MAX_TAG].strip()
        if name and name.casefold() not in seen:
            seen.add(name.casefold())
            result.append(name)
    return result


def _updated(document: dict) -> Optional[str]:
    """When what the book holds last changed: the copy was saved, or a tag was added.

    Not the document's own `updated`, which moves every time the sharer scrolls.
    """
    stamps = [document.get("saved_at")]
    if isinstance(document.get("tags"), dict):
        stamps += [tag.get("created") for tag in document["tags"].values() if isinstance(tag, dict)]
    return max(filter(None, map(timestamp, stamps)), default=None)


def timestamp(value: Any) -> Optional[str]:
    """RFC 3339 in UTC, to the second, from Reader's epoch milliseconds or an ISO string."""
    try:
        if isinstance(value, bool) or value is None:
            return None
        if isinstance(value, (int, float)):
            stamp = _EPOCH + timedelta(milliseconds=value)
        else:
            stamp = datetime.fromisoformat(str(value).strip().replace("Z", "+00:00"))
            stamp = (stamp if stamp.tzinfo else stamp.replace(tzinfo=timezone.utc)).astimezone(timezone.utc)
    except (ValueError, OverflowError):
        return None
    return stamp.isoformat(timespec="seconds").replace("+00:00", "Z")


def is_unchanged(article: Article, known_updated: Optional[str]) -> bool:
    known = timestamp(known_updated)
    return known is not None and article.updated is not None and article.updated <= known


def _text(value: Any) -> Optional[str]:
    return (squash(_UNPRINTABLE.sub("", value)) or None) if isinstance(value, str) else None


def _http(value: Any) -> Optional[str]:
    value = _text(value) or ""
    return value if re.match(r"^https?://[^/\s]", value, re.I) else None
