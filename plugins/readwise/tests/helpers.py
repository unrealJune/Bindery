"""A shared page of the real shape with made-up contents, and a fetcher that never dials out."""

import json

from app.fetch import FetchError, Response

ID = "01abcdefghjkmnpqrstvwxyz00"
URL = f"https://readwise.io/reader/shared/{ID}"
PNG = b"\x89PNG\r\n\x1a\n" + b"\0" * 16
JPEG = b"\xff\xd8\xff\xe0" + b"\0" * 16

CONTENT = (
    '<div><h1>One</h1><p onclick="x()">Tides <em>turn</em> &amp; turn.'
    '<a class="footnote-anchor" href="#footnote-1" id="footnote-anchor-1">1</a></p>'
    '<script>alert(1)</script><a href="javascript:alert(1)">odd</a> <a href="/more">more</a> <a href="#gone">gone</a>'
    '<figure><picture><source srcset="x"/><img src="https://img.invalid/a.png" alt="A"/></picture></figure>'
    '<img src="https://img.invalid/missing.png"/>'
    '<div><a href="#footnote-anchor-1" id="footnote-1">1</a><p>A note.</p></div></div>'
)


def document(**changes):
    return {
        "id": ID, "url": "https://blog.invalid/tides", "tags": {}, "title": "On Tides", "author": "A. Writer",
        "summary": "About tides.", "category": "article", "children": [], "language": "en",
        "saved_at": 1798492743998, "image_url": "https://img.invalid/cover.jpg", "site_name": "blog.invalid",
        "published_date": 1511222400000, "readingPosition": {"scrollDepth": 0.2}, "updated": 1798524054307,
        **changes,
    }


def page(doc=None, content=CONTENT, **changes):
    data = {"category": "article", "documents": {ID: doc or document()}, "document_id": ID,
            "saver_name": "Sam Sharer", "source_content": content, **changes}
    # Escaped as Django's json_script does, so a "</script>" in an article cannot end the block.
    block = json.dumps(data).replace("&", "\\u0026").replace("<", "\\u003C").replace(">", "\\u003E")
    return ("<!DOCTYPE html><html><head><script>var a = 1;</script></head><body>"
            f'<script id="data_for_js" type="application/json">{block}</script></body></html>')


class FakeFetcher:
    def __init__(self, responses):
        self.responses = responses
        self.asked = []

    def get(self, url, **_):
        self.asked.append(url)
        if url not in self.responses:
            raise FetchError("not_found", "no such page")
        body = self.responses[url]
        return Response(url=url, status=200, body=body.encode() if isinstance(body, str) else body)
