"""One shared link to one EPUB: fetch the page, fetch its images, bind."""

from __future__ import annotations

import html
import logging
import os
import re
from dataclasses import dataclass
from typing import Callable, Dict, List, Optional, Tuple

from . import clean, dom, epub, shared
from .fetch import FetchError

log = logging.getLogger("bindery.readwise")

IMAGE_TYPES = {"image/jpeg": "jpg", "image/png": "png", "image/gif": "gif", "image/webp": "webp"}

# Only what an EPUB can hold. Image CDNs pick a format from this, and offering AVIF gets AVIF.
IMAGE_ACCEPT = "image/jpeg,image/png,image/gif,image/webp;q=0.8"
MAX_IMAGE = 10 * 1024 * 1024

Image = Tuple[bytes, str]


@dataclass
class Bound:
    article: shared.Article
    path: str
    filename: str
    cover: Optional[Image]


def fetch_article(fetcher, url: str) -> shared.Article:
    document_id = shared.shared_id(url)
    if document_id is None:
        raise shared.SharedError("unsupported_url", "not a Readwise Reader shared link")
    # The trailing slash is Readwise's canonical form; without it every read is a redirect.
    return shared.parse(fetcher.get(shared.source_url(document_id) + "/").text, document_id)


def bind(article: shared.Article, fetcher, out_dir: str, *, embed_images: bool = True,
         emit: Callable[[dict], None] = lambda event: None) -> Bound:
    base_url = article.original_url or article.source_url
    content = dom.parse(article.content)
    body = clean.serialize(content, base_url, embed_images)

    images: Dict[str, Image] = {}
    available: Dict[str, str] = {}
    cover = None
    if embed_images:
        urls = clean.image_urls(content, base_url)
        for index, url in enumerate(urls, start=1):
            emit({"event": "progress", "percent": 10 + 80 * index / len(urls), "message": f"image {index}/{len(urls)}"})
            image = _image(fetcher, url)
            if image:
                token = clean.image_token(url)
                available[token] = f"{token}.{IMAGE_TYPES[image[1]]}"
                images[available[token]] = image
        if len(available) < len(urls):
            emit({"event": "log", "level": "warn",
                  "message": f"{len(urls) - len(available)} image(s) could not be fetched and were left out"})
        cover = _image(fetcher, article.image_url) if article.image_url else None

    body = _byline(article) + clean.resolve_images(body, available)
    path = os.path.join(out_dir, "book.epub")
    fallbacks = epub.build(
        path, title=article.title, authors=authors(article), language=article.language or "en",
        identifier=epub.stable_uuid(article.source_id),
        chapters=[epub.Chapter(title=article.title, body=body)], images=images, cover=cover,
        description=article.summary, source_url=base_url, publisher=article.site_name,
        published=article.published, modified=article.updated,
    )
    if fallbacks:
        emit({"event": "log", "level": "warn",
              "message": "the article's markup could not be kept; it was included as plain text"})
    return Bound(article, path, _filename(article.title), cover)


def authors(article: shared.Article) -> List[str]:
    return [article.author] if article.author else []


def metadata(article: shared.Article) -> dict:
    values = {
        "title": article.title,
        "authors": authors(article),
        "summary": article.summary,
        "language": article.language,
        "tags": article.tags,
        "sourceId": article.source_id,
        "sourceUrl": article.source_url,
        "publisher": article.site_name,
        "chapters": 1,
        "published": article.published,
        "updated": article.updated,
    }
    return {key: value for key, value in values.items() if value not in (None, "", [])}


def _byline(article: shared.Article) -> str:
    """Who wrote it and where, with the link home that the shared URL alone would lose."""
    parts = [html.escape(article.author)] if article.author else []
    if article.original_url:
        parts.append(f'<a href="{html.escape(article.original_url)}">'
                     f'{html.escape(article.site_name or "Original article")}</a>')
    return f'<p class="byline">{" · ".join(parts)}</p>\n' if parts else ""


def _image(fetcher, url: str) -> Optional[Image]:
    try:
        data = fetcher.get(url, accept=IMAGE_ACCEPT, max_bytes=MAX_IMAGE, attempts=2).body
    except FetchError as exc:
        log.info("image %s: %s", url, exc.code)
        return None
    media_type = _sniff(data)
    return (data, media_type) if media_type else None


def _sniff(data: bytes) -> Optional[str]:
    """By its bytes: hosts mislabel images, and a reader trusts what the EPUB declares."""
    if data.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if data.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    return None


def _filename(title: str) -> str:
    cleaned = re.sub(r'[\x00-\x1f<>:"/\\|?*]+', " ", title).strip(" .")
    return (cleaned[:150] or "article") + ".epub"
