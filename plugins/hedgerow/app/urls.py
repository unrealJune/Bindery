"""Which URLs name a work Hedgerow tracks, and how two spellings of one are told apart.

Pure and offline. Hedgerow used to scrape Royal Road through FanFicFare, and leaned on
FanFicFare's adapter table to normalize URLs. It downloads nothing now — the base book comes
from whichever plugin Bindery routes the work to, and Hedgerow is handed it as a supplement
(PLUGIN-PROTOCOL.md §3.9) — so normalizing is this module's job, and it must give the same
answer FanFicFare did for the Royal Road URLs already stored as work keys.
"""

from __future__ import annotations

import re
import urllib.parse
from typing import Iterable, List, Optional

# Royal Road fiction and chapter URLs, and the author's own mirror.
ROYALROAD_RE = re.compile(r"^https?://(www\.)?royalroad\.com/fiction/(\d+)", re.I)
HEDGEROW_RE = re.compile(r"^https?://(www\.)?hungryshedgerow\.net([/?#]|$)", re.I)

# Anywhere in a chat message: a Royal Road fiction or a mirror page, posted to bind a channel.
IN_TEXT_RE = re.compile(
    r"https?://(?:www\.)?(?:royalroad\.com/fiction/\d+|hungryshedgerow\.net)[^\s<>()]*", re.I)


def is_royalroad(url: str) -> bool:
    return bool(ROYALROAD_RE.match(url or ""))


def is_hedgerow(url: str) -> bool:
    return bool(HEDGEROW_RE.match(url or ""))


def claims(url: str) -> bool:
    return is_royalroad(url) or is_hedgerow(url)


def royalroad_key(url: str) -> Optional[str]:
    """The canonical fiction URL — `https://www.royalroad.com/fiction/<id>`, no slug.

    The exact form FanFicFare's adapter produced, which is what every Royal Road work
    already in the store is keyed by. A chapter link and a slugged link are the same work.
    """
    match = ROYALROAD_RE.match(url or "")
    return f"https://www.royalroad.com/fiction/{match.group(2)}" if match else None


def normalize(url: str) -> str:
    """One spelling per page, for matching rather than fetching.

    Royal Road collapses to its fiction key. Anything else keeps its path but loses what
    does not change the page it names: scheme, `www.`, case of the host, a trailing slash,
    a fragment, and a default port.
    """
    text = (url or "").strip()
    key = royalroad_key(text)
    if key:
        return key
    try:
        parts = urllib.parse.urlsplit(text)
    except ValueError:
        return text
    host = (parts.hostname or "").lower()
    if host.startswith("www."):
        host = host[4:]
    if not host:
        return text
    path = parts.path.rstrip("/")
    query = f"?{parts.query}" if parts.query else ""
    return f"https://{host}{path}{query}"


def all_normalized(urls: Iterable[Optional[str]]) -> List[str]:
    """Distinct normalized forms of the URLs given, skipping blanks, in order."""
    seen: List[str] = []
    for url in urls:
        if url and url.strip():
            key = normalize(url)
            if key not in seen:
                seen.append(key)
    return seen
