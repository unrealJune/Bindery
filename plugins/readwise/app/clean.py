"""Turning a shared article's HTML into XHTML for the EPUB.

Reader has already stripped the site's furniture, so this is only the allowlist: every
element and attribute is known-safe and emitted as well-formed XHTML, renamed to something
that is, or unwrapped. No script, event handler, or `javascript:` URL survives in any form.

Links within the article are kept when their target is, so footnotes work in both directions.

Images are not fetched here. `serialize` writes each `<img>` as `src="images/<hash>"`, and
`resolve_images` points those at real files once it is known which downloads succeeded.
"""

from __future__ import annotations

import hashlib
import html as html_module
import re
from typing import Dict, FrozenSet, List, Optional
from urllib.parse import unquote, urljoin

from .dom import Node, squash
from .fetch import split

DROP = frozenset({
    "script", "style", "noscript", "template", "iframe", "object", "embed", "form", "input",
    "button", "select", "textarea", "svg", "math", "canvas", "video", "audio", "nav",
    "link", "meta", "head", "title", "map", "area", "source", "track", "dialog",
})

ALLOWED = frozenset({
    "p", "br", "hr", "em", "i", "strong", "b", "u", "s", "del", "ins", "sub", "sup", "small",
    "span", "div", "blockquote", "pre", "code", "kbd", "samp", "var", "h3", "h4", "h5", "h6",
    "ul", "ol", "li", "dl", "dt", "dd", "table", "thead", "tbody", "tfoot", "tr", "th", "td",
    "caption", "img", "a", "figure", "figcaption", "abbr", "cite", "q", "mark", "ruby", "rt",
    "rp", "bdi", "bdo", "time", "address",
})

# The article's title is the document's h2, so its own top-level headings start below that.
RENAME = {
    "h1": "h3", "h2": "h3", "center": "div", "font": "span", "details": "div", "summary": "p",
    "article": "div", "section": "div", "main": "div", "header": "div", "footer": "div",
    "aside": "div", "big": "span", "tt": "code", "strike": "s", "dfn": "i", "hgroup": "div",
}

VOID_OUT = frozenset({"br", "hr", "img"})

_XML_INVALID = re.compile("[\x00-\x08\x0b\x0c\x0e-\x1f\ud800-\udfff\ufffe\uffff]")
_XML_ID = re.compile(r"[A-Za-z_][A-Za-z0-9_.-]*")
_LANGUAGE = re.compile(r"[A-Za-z]{2,3}(?:-[A-Za-z0-9]{1,8})*")


def image_src(img: Node, base_url: str) -> Optional[str]:
    """The image's URL, or None for `data:` URIs and one-pixel trackers."""
    if img.get("width") in ("0", "1") or img.get("height") in ("0", "1"):
        return None
    return absolute(base_url, img.get("src") or img.get("data-src"))


def image_urls(content: Node, base_url: str) -> List[str]:
    found = (image_src(img, base_url) for img in content.find_all(lambda n: n.tag == "img"))
    return list(dict.fromkeys(url for url in found if url))


def image_token(url: str) -> str:
    return hashlib.sha256(url.encode("utf-8", "replace")).hexdigest()[:20]


def absolute(base_url: str, url: str) -> Optional[str]:
    try:
        joined = urljoin(base_url, (url or "").strip())
    except ValueError:
        return None
    parts = split(joined)
    return joined if parts is not None and parts.scheme in ("http", "https") and parts.hostname else None


def serialize(content: Node, base_url: str, embed_images: bool = True) -> str:
    return _Writer(content, base_url, embed_images).run()


class _Writer:
    def __init__(self, content: Node, base_url: str, embed_images: bool):
        self.content = content
        self.base_url = base_url
        self.embed_images = embed_images
        self.out: List[str] = []
        self.unused_ids = set(_link_targets(content))
        self.targets: FrozenSet[str] = frozenset(self.unused_ids)

    def run(self) -> str:
        self._children(self.content)
        return "".join(self.out).strip()

    def _children(self, node: Node) -> None:
        for child in node.children:
            if isinstance(child, str):
                self.out.append(html_module.escape(_XML_INVALID.sub("", child), quote=False))
            else:
                self._element(child)

    def _element(self, node: Node) -> None:
        if node.tag in DROP:
            return
        tag = RENAME.get(node.tag, node.tag)
        if tag not in ALLOWED:  # an unknown wrapper, like <picture>: keep what is inside
            self._children(node)
            return
        attrs = self._attrs(node, tag)
        if tag == "img" and "src" not in attrs:
            return
        if tag == "a" and "href" not in attrs:
            if "id" not in attrs:  # a link to nowhere usable is just its words
                self._children(node)
                return
            tag = "span"
        rendered = "".join(
            f' {name}="{html_module.escape(_XML_INVALID.sub("", value), quote=True)}"' for name, value in attrs.items())
        if tag in VOID_OUT:
            self.out.append(f"<{tag}{rendered}/>")
            return
        self.out.append(f"<{tag}{rendered}>")
        self._children(node)
        self.out.append(f"</{tag}>")

    def _attrs(self, node: Node, tag: str) -> Dict[str, str]:
        attrs: Dict[str, str] = {}
        if tag == "img":
            url = image_src(node, self.base_url)
            if url and self.embed_images:
                attrs["src"] = f"images/{image_token(url)}"
                attrs["alt"] = squash(node.get("alt"))
            return attrs
        if node.get("id") in self.unused_ids:  # an XML id appears once
            self.unused_ids.discard(node.get("id"))
            attrs["id"] = node.get("id")
        if tag == "a":
            href = node.get("href").strip()
            fragment = unquote(href[1:]) if href.startswith("#") else None
            if fragment is None:
                href = absolute(self.base_url, href) if href else None
            elif fragment in self.targets:
                href = f"#{fragment}"
            else:
                href = None
            if href:
                attrs["href"] = href
        if tag in ("td", "th"):
            attrs.update((n, node.get(n)) for n in ("colspan", "rowspan") if re.fullmatch(r"[0-9]+", node.get(n)))
        if tag == "ol" and re.fullmatch(r"-?[0-9]+", node.get("start")):
            attrs["start"] = node.get("start")
        if node.get("dir") in ("ltr", "rtl", "auto"):
            attrs["dir"] = node.get("dir")
        if _LANGUAGE.fullmatch(node.get("lang")):
            attrs["lang"] = attrs["xml:lang"] = node.get("lang")
        return attrs


def _link_targets(content: Node) -> List[str]:
    """Ids that something in the article links to and that will still be there to land on."""
    wanted = {unquote(a.get("href").strip()[1:]) for a in content.find_all(lambda n: n.tag == "a")
              if a.get("href").strip().startswith("#")}
    return [node.get("id") for node in content.elements()
            if node.get("id") in wanted and _XML_ID.fullmatch(node.get("id"))
            and RENAME.get(node.tag, node.tag) in ALLOWED - {"img"}
            and not any(above.tag in DROP for above in node.ancestors())]


def resolve_images(body: str, available: Dict[str, str]) -> str:
    """Point placeholders at real files, and drop images whose download failed.

    `available` maps token -> filename (with extension) under `images/`.
    """
    def replace(match: re.Match) -> str:
        token = match.group(1)
        name = available.get(token)
        return match.group(0).replace(f'"images/{token}"', f'"images/{name}"') if name else ""

    return re.sub(r'<img src="images/([0-9a-f]{20})"[^>]*/>', replace, body)
