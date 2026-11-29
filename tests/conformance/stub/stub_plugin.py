#!/usr/bin/env python3
"""A minimal, correct Bindery plugin.

It downloads nothing. It exists so the conformance suite can be tested against something
known-good, so the host has something to integration-test against, and so a plugin author
has a 400-line reference for what the protocol actually requires.

Standard library only.

    BINDERY_PLUGIN_TOKEN=dev BINDERY_PLUGIN_PORT=8080 python stub_plugin.py
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import html
import io
import json
import os
import re
import sys
import threading
import time
import uuid
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse

VERSION = "1.0.0"
TOKEN = os.environ.get("BINDERY_PLUGIN_TOKEN") or None
PORT = int(os.environ.get("BINDERY_PLUGIN_PORT", "8080"))
ARTIFACT_TTL_SECONDS = 15 * 60
MAX_BASE_BYTES = 64 * 1024 * 1024

SUPPORTED = re.compile(r"^https?://stub\.invalid/works/(\d+)$", re.I)
UPDATED_AT = "2026-08-01T00:00:00Z"

# Which UI tier to present. The suite's --self-test runs the stub twice, once per tier, so
# both sets of UI checks are exercised against something known-good.
UI_MODE = (os.environ.get("BINDERY_STUB_UI_MODE") or "fragment").strip().lower()

MANIFEST = {
    "protocolVersion": 1,
    "name": "stub",
    "displayName": "Conformance Stub",
    "version": VERSION,
    "homepage": "https://github.com/OWNER/bindery",
    "description": "A reference plugin that fabricates a small EPUB. Downloads nothing real.",
    "priority": -100,
    "matches": [r"^https?://stub\.invalid/works/\d+$"],
    "formats": ["epub"],
    "capabilities": {
        "probe": True,
        "update": True,
        "metadata": True,
        "cover": True,
        "cancel": True,
        "circulation": True,
        # Protocol 3.9. No patterns: the stub supplements only where it is turned on (or the
        # suite asks it to directly), so it never rewrites its own downloads by surprise.
        "supplement": True,
    },
    "supplement": {"matches": []},
    "config": [
        {"key": "author_name", "label": "Author to report", "type": "string",
         "default": "A. Stub", "help": "Written into the fabricated book's metadata."},
        {"key": "chapters", "label": "Chapters to fabricate", "type": "int",
         "default": "3", "min": 1, "max": 50},
        {"key": "slow", "label": "Emit progress slowly", "type": "bool", "default": "false"},
        {"key": "api_key", "label": "Pretend API key", "type": "secret",
         "help": "Never used. Present so the host's secret handling has something to hold."},
    ],
    "actions": [
        {"name": "echo", "label": "Echo", "description": "Returns what you typed.",
         "input": [{"key": "text", "label": "Text", "type": "string", "required": True}],
         "output": {"kind": "text"}},
        {"name": "search", "label": "Search", "description": "Fabricates a few results.", "search": True,
         "input": [{"key": "q", "label": "Query", "type": "string", "required": True}],
         "output": {"kind": "list", "itemAction": "download"}},
    ],
    # Protocol 3.8. A fabricated two-item catalog — one physical, one digital — so the suite's
    # circulation checks have something known-good to run against.
    "circulation": {
        "accountFields": [
            {"key": "library", "label": "Library", "type": "select", "required": True,
             "options": [{"value": "stubville", "label": "Stubville Public Library"}]},
            {"key": "card", "label": "Card number", "type": "string", "required": True},
            {"key": "pin", "label": "PIN", "type": "secret", "required": True},
        ],
        "mediums": ["physical", "digital"],
        "holdOperations": ["cancel", "suspend", "resume"],
    },
    "ui": {
        "mode": "fragment",
        "nav": [
            {"label": "Stub", "path": "/", "icon": "book"},
            {"label": "Stub search", "path": "/search", "icon": "search"},
        ],
    },
}

# jobId -> {"created": epoch, "artifacts": {artifactId: {...}}, "cancelled": bool}
JOBS: dict = {}
JOBS_LOCK = threading.Lock()

# accountId -> {holdId: hold}. A stub has no library behind it, so its "remote" state is here.
HOLDS: dict = {}
HOLDS_LOCK = threading.Lock()

CATALOG = [
    {"id": "stub-1", "title": "A Physical Stub", "authors": ["Stub, A."], "year": "2026",
     "url": "https://stub.invalid/record/stub-1", "medium": "physical", "format": "book",
     "formatLabel": "Book", "provider": None,
     "availability": {"status": "unavailable", "copies": 2, "availableCopies": 0, "holds": 3},
     "holdable": True, "borrowUrl": None},
    {"id": "stub-2", "title": "A Digital Stub", "authors": ["Stub, A."], "year": "2026",
     "url": "https://stub.invalid/record/stub-2", "medium": "digital", "format": "ebook",
     "formatLabel": "eBook", "provider": "StubDrive",
     "availability": {"status": "available", "copies": 1, "availableCopies": 1, "holds": 0},
     "holdable": False, "borrowUrl": "https://stub.invalid/borrow/stub-2"},
]

PNG_1PX = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)


# ---------------------------------------------------------------- fabrication


def build_epub(title: str, author: str, chapters: int) -> bytes:
    """A structurally valid minimal EPUB 3."""
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr(zipfile.ZipInfo("mimetype"), "application/epub+zip", zipfile.ZIP_STORED)
        zf.writestr(
            "META-INF/container.xml",
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
            '<rootfiles><rootfile full-path="OEBPS/content.opf" '
            'media-type="application/oebps-package+xml"/></rootfiles></container>',
        )
        items, spine, docs = [], [], []
        for index in range(1, chapters + 1):
            name = f"chapter{index}.xhtml"
            items.append(f'<item id="c{index}" href="{name}" media-type="application/xhtml+xml"/>')
            spine.append(f'<itemref idref="c{index}"/>')
            docs.append((name, f"Chapter {index}", f"The stub plugin fabricated chapter {index}."))
        opf = (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="pub-id">'
            '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
            f'<dc:identifier id="pub-id">urn:bindery:stub:{abs(hash(title)) % 10**8}</dc:identifier>'
            f"<dc:title>{html.escape(title)}</dc:title>"
            f"<dc:creator>{html.escape(author)}</dc:creator>"
            "<dc:language>en</dc:language>"
            f'<meta property="dcterms:modified">{UPDATED_AT}</meta>'
            "</metadata>"
            f'<manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" '
            f'properties="nav"/>{"".join(items)}</manifest>'
            f'<spine>{"".join(spine)}</spine></package>'
        )
        zf.writestr("OEBPS/content.opf", opf)
        nav_items = "".join(f'<li><a href="{name}">{html.escape(heading)}</a></li>' for name, heading, _ in docs)
        zf.writestr(
            "OEBPS/nav.xhtml",
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
            "<head><title>Contents</title></head><body>"
            f'<nav epub:type="toc"><ol>{nav_items}</ol></nav></body></html>',
        )
        for name, heading, body in docs:
            zf.writestr(
                f"OEBPS/{name}",
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<html xmlns="http://www.w3.org/1999/xhtml"><head>'
                f"<title>{html.escape(heading)}</title></head><body>"
                f"<h1>{html.escape(heading)}</h1><p>{html.escape(body)}</p></body></html>",
            )
    return buffer.getvalue()


def reap_expired() -> None:
    cutoff = time.time() - ARTIFACT_TTL_SECONDS
    with JOBS_LOCK:
        for job_id in [j for j, v in JOBS.items() if v["created"] < cutoff]:
            del JOBS[job_id]


# ---------------------------------------------------------------- UI fragments


def fragment_home(base: str, _query: dict) -> str:
    return (
        '<div class="bnd-card">'
        "<h2>Conformance stub</h2>"
        "<p class=\"bnd-muted\">This plugin fabricates a small EPUB so the rest of the system "
        "has something to carry. It ships no JavaScript and no CSS.</p>"
        f'<form hx-get="{html.escape(base)}/search" hx-target="#stub-results" class="bnd-row">'
        '<input class="bnd-input" type="text" name="q" placeholder="Search the void">'
        '<button class="bnd-btn bnd-btn-primary" type="submit">Search</button>'
        "</form>"
        '<div id="stub-results"></div>'
        f'<p><a href="{html.escape(base)}/search?q=hobbit">A prepared search</a></p>'
        "</div>"
    )


def fragment_search(base: str, query: dict) -> str:
    term = (query.get("q") or [""])[0]
    if not term:
        return (
            '<div class="bnd-card"><p class="bnd-muted">Type something to search for.</p>'
            f'<form hx-get="{html.escape(base)}/search" hx-target="#stub-results" class="bnd-row">'
            '<input class="bnd-input" type="text" name="q" placeholder="Search the void">'
            '<button class="bnd-btn bnd-btn-primary" type="submit">Search</button></form></div>'
        )
    rows = "".join(
        f'<li class="bnd-row"><span>{html.escape(term)} #{index}</span>'
        f'<a class="bnd-btn" href="https://stub.invalid/works/{index}">Open</a></li>'
        for index in range(1, 4)
    )
    return (
        f'<div class="bnd-card"><h3>Results for {html.escape(term)}</h3>'
        f'<ul class="bnd-list">{rows}</ul>'
        f'<p><a href="{html.escape(base)}/">Back</a></p></div>'
    )


UI_ROUTES = {
    "/": fragment_home,
    "": fragment_home,
    "/search": fragment_search,
}


# ---------------------------------------------------------------- sandboxed UI
#
# The other tier, in about sixty lines. A sandboxed plugin serves a whole document and may
# ship its own JavaScript, because the host gives it an opaque origin where that JavaScript
# has nothing to abuse. Note what the script does *not* do: call fetch. `connect-src 'none'`
# removes it, so talking to the host means the postMessage bridge — PLUGIN-UI.md §4.

SANDBOXED_APP_JS = """\
const pending = new Map();
let seq = 0;

function request(method, path, body) {
  const id = String(++seq);
  parent.postMessage({ bindery: 1, type: "request", id, method, path, body }, "*");
  return new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
}

window.addEventListener("message", (event) => {
  const msg = event.data;
  if (!msg || msg.bindery !== 1) return;
  if (msg.type === "init") {
    document.documentElement.setAttribute("data-theme", msg.theme || "auto");
    document.getElementById("mount").textContent = "bridged to " + msg.plugin;
    return;
  }
  const entry = msg.id && pending.get(msg.id);
  if (!entry) return;
  pending.delete(msg.id);
  msg.type === "response" ? entry.resolve(msg) : entry.reject(new Error(msg.message));
});

new ResizeObserver(() => {
  parent.postMessage(
    { bindery: 1, type: "resize", height: document.documentElement.scrollHeight }, "*");
}).observe(document.documentElement);

parent.postMessage({ bindery: 1, type: "ready" }, "*");
"""


def sandboxed_document(title: str, body: str) -> str:
    return (
        '<!doctype html>\n<html lang="en">\n<head>\n'
        '<meta charset="utf-8">\n'
        '<meta name="viewport" content="width=device-width, initial-scale=1">\n'
        f'<title>{html.escape(title)}</title>\n'
        '<link rel="stylesheet" href="/css/bindery.css">\n'
        '</head>\n<body>\n'
        f'{body}\n'
        '<script src="app.js"></script>\n'
        '</body>\n</html>\n'
    )


def sandboxed_home(base: str, query: dict) -> str:
    return sandboxed_document(
        "Conformance Stub",
        '<main class="bnd-card"><h1>Conformance Stub</h1>'
        '<p id="mount">connecting…</p></main>',
    )


def sandboxed_search(base: str, query: dict) -> str:
    term = (query.get("q", [""])[0] or "").strip()
    return sandboxed_document(
        "Stub search",
        '<main class="bnd-card"><h1>Search</h1>'
        f"<p>You asked for {html.escape(term) or 'nothing'}.</p>"
        '<p id="mount">connecting…</p></main>',
    )


SANDBOXED_ROUTES = {
    "/": sandboxed_home,
    "": sandboxed_home,
    "/search": sandboxed_search,
}

if UI_MODE == "sandboxed":
    MANIFEST["ui"] = {
        "mode": "sandboxed",
        "entry": "/",
        "nav": [
            {"label": "Stub", "path": "/", "icon": "book"},
            {"label": "Stub search", "path": "/search", "icon": "search"},
        ],
    }


# ---------------------------------------------------------------- HTTP


class Handler(BaseHTTPRequestHandler):
    server_version = f"BinderyStub/{VERSION}"
    protocol_version = "HTTP/1.0"

    # -- plumbing

    def log_message(self, fmt, *args):  # noqa: A003
        sys.stderr.write(f"[stub] {self.address_string()} {fmt % args}\n")

    def _send(self, status: int, body: bytes = b"", content_type: str = "application/json",
              extra: dict | None = None) -> None:
        self.send_response(status)
        if body or content_type:
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, status: int, payload) -> None:
        self._send(status, json.dumps(payload).encode("utf-8"), "application/json")

    def _error(self, status: int, code: str, message: str, retryable: bool = False) -> None:
        self._json(status, {"error": {"code": code, "message": message, "retryable": retryable}})

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            return {}
        try:
            return json.loads(self.rfile.read(length).decode("utf-8"))
        except Exception:
            return None

    def _authorized(self) -> bool:
        if not TOKEN:
            return True
        header = self.headers.get("Authorization") or ""
        prefix = "Bearer "
        if not header.startswith(prefix):
            return False
        return hmac.compare_digest(header[len(prefix):], TOKEN)

    def _guard(self, path: str) -> bool:
        """Everything under /bindery/v1 needs the token. /healthz never does."""
        if not path.startswith("/bindery/v1"):
            return True
        if self._authorized():
            return True
        self._error(401, "auth_required", "missing or invalid bearer token")
        return False

    # -- routing

    def do_GET(self):  # noqa: N802
        parsed = urlparse(self.path)
        path, query = parsed.path, parse_qs(parsed.query)
        if not self._guard(path):
            return
        if path == "/healthz":
            return self._json(200, {"status": "ok", "version": VERSION})
        if path == "/bindery/v1/manifest":
            return self._json(200, MANIFEST)
        if path.startswith("/bindery/v1/artifacts/"):
            return self._artifact(path)
        if path.startswith("/bindery/v1/ui"):
            return self._ui(path, query)
        return self._error(404, "not_found", f"no route for GET {path}")

    def do_HEAD(self):  # noqa: N802
        self.do_GET()

    def do_POST(self):  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path
        if not self._guard(path):
            return
        if path == "/bindery/v1/probe":
            return self._probe()
        if path == "/bindery/v1/download":
            return self._download()
        if path == "/bindery/v1/supplement":
            return self._supplement()
        if path.startswith("/bindery/v1/actions/"):
            return self._action(unquote(path[len("/bindery/v1/actions/"):]))
        if path.startswith("/bindery/v1/ui"):
            return self._ui(path, parse_qs(parsed.query))
        if path.startswith("/bindery/v1/circulation/"):
            return self._circulation(path[len("/bindery/v1/circulation/"):])
        return self._error(404, "not_found", f"no route for POST {path}")

    def do_PUT(self):  # noqa: N802
        path = urlparse(self.path).path
        if not self._guard(path):
            return
        match = re.fullmatch(r"/bindery/v1/supplement/([A-Za-z0-9-]{1,64})/base", path)
        if not match:
            return self._error(404, "not_found", f"no route for PUT {path}")
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BASE_BYTES:
            return self._error(413, "internal", f"base is larger than {MAX_BASE_BYTES} bytes")
        data = self.rfile.read(length) if length > 0 else b""
        if not data.startswith(b"PK"):
            return self._error(415, "internal", "base is not an EPUB (zip) file")
        reap_expired()
        with JOBS_LOCK:
            job = JOBS.setdefault(match.group(1), {"created": time.time(), "artifacts": {}, "cancelled": False})
            job["base"] = data
        return self._send(204, b"", "")

    def do_DELETE(self):  # noqa: N802
        path = urlparse(self.path).path
        if not self._guard(path):
            return
        if path.startswith("/bindery/v1/jobs/"):
            job_id = path[len("/bindery/v1/jobs/"):]
            with JOBS_LOCK:
                job = JOBS.pop(job_id, None)
            if job is not None:
                job["cancelled"] = True
            return self._send(204, b"", "")
        return self._error(404, "not_found", f"no route for DELETE {path}")

    # -- endpoints

    def _probe(self):
        body = self._body()
        if body is None:
            return self._error(400, "internal", "request body is not valid JSON")
        url = body.get("url")
        if not isinstance(url, str) or not url:
            return self._error(422, "internal", "'url' is required")
        match = SUPPORTED.match(url)
        return self._json(200, {
            "supported": bool(match),
            "confidence": 1.0 if match else 0.0,
            "reason": f"stub work {match.group(1)}" if match else "not a stub.invalid work URL",
        })

    def _download(self):
        body = self._body()
        if body is None:
            return self._error(400, "internal", "request body is not valid JSON")
        url = body.get("url")
        if not isinstance(url, str) or not url:
            return self._error(422, "internal", "'url' is required")
        job_id = body.get("jobId") or str(uuid.uuid4())
        config = body.get("config") or {}
        options = body.get("options") or {}

        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()

        def emit(event: dict) -> bool:
            try:
                self.wfile.write((json.dumps(event) + "\n").encode("utf-8"))
                self.wfile.flush()
                return True
            except (BrokenPipeError, ConnectionResetError, OSError):
                return False  # the host hung up: cancellation

        match = SUPPORTED.match(url)
        if not match:
            emit({"event": "result", "status": "error", "error": {
                "code": "unsupported_url",
                "message": f"stub only handles https://stub.invalid/works/<id>, got {url}",
                "retryable": False}})
            return

        work_id = match.group(1)
        if options.get("update") and options.get("knownUpdated") == UPDATED_AT:
            emit({"event": "log", "level": "info", "message": "nothing new since knownUpdated"})
            emit({"event": "result", "status": "unchanged"})
            return

        chapters = _int(config.get("chapters"), 3, 1, 50)
        author = (config.get("author_name") or "A. Stub").strip() or "A. Stub"
        slow = str(config.get("slow", "")).lower() == "true"
        title = f"Stub Work {work_id}"

        if not emit({"event": "log", "level": "info", "message": f"fabricating {chapters} chapters"}):
            return
        for index in range(1, chapters + 1):
            if slow:
                time.sleep(0.2)
            if not emit({"event": "progress",
                         "percent": round(index * 90 / chapters, 1),
                         "message": f"chapter {index}/{chapters}"}):
                return  # disconnected: stop working, keep nothing

        epub = build_epub(title, author, chapters)
        artifacts = {
            "book": {"filename": f"{title}.epub", "format": "epub",
                     "contentType": "application/epub+zip", "kind": "book",
                     "primary": True, "data": epub},
            "cover": {"filename": "cover.png", "format": "png",
                      "contentType": "image/png", "kind": "cover",
                      "primary": False, "data": PNG_1PX},
        }
        reap_expired()
        with JOBS_LOCK:
            JOBS[job_id] = {"created": time.time(), "artifacts": artifacts, "cancelled": False}

        emit({"event": "progress", "percent": 100, "message": "packaging"})
        emit({"event": "result", "status": "ok",
              "artifacts": [
                  {"id": art_id, "filename": art["filename"], "format": art["format"],
                   "contentType": art["contentType"], "kind": art["kind"],
                   "primary": art["primary"], "bytes": len(art["data"]),
                   "sha256": hashlib.sha256(art["data"]).hexdigest()}
                  for art_id, art in artifacts.items()],
              "metadata": {
                  "title": title,
                  "authors": [author],
                  "series": "Stub Series",
                  "seriesIndex": int(work_id) if work_id.isdigit() else 1,
                  "summary": "Fabricated by the Bindery conformance stub. Contains no actual story.",
                  "language": "en",
                  "tags": ["Stub", "Test Fixture"],
                  "sourceId": f"stub:{work_id}",
                  "sourceUrl": url,
                  "publisher": "Bindery",
                  "chapters": chapters,
                  "published": "2026-01-01T00:00:00Z",
                  "updated": UPDATED_AT,
              }})

    def _supplement(self):
        """Protocol 3.9: add an afterword to stub works, decline everything else."""
        body = self._body()
        if body is None:
            return self._error(400, "internal", "request body is not valid JSON")
        job_id = body.get("jobId")
        if not isinstance(job_id, str) or not job_id:
            return self._error(422, "internal", "'jobId' is required")
        with JOBS_LOCK:
            job = JOBS.get(job_id)
            base = job.get("base") if job else None
        if base is None:
            return self._error(409, "internal", "no base was uploaded for this job")

        metadata = body.get("metadata") or {}
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()

        def emit(event: dict) -> None:
            self.wfile.write((json.dumps(event) + "\n").encode("utf-8"))
            self.wfile.flush()

        known = SUPPORTED.match(str(metadata.get("sourceUrl") or body.get("url") or ""))
        if not known:
            emit({"event": "log", "level": "info", "message": "not a stub work; nothing to add"})
            emit({"event": "result", "status": "unchanged"})
            return

        title = str(metadata.get("title") or "Stub Work")
        chapters = int(metadata.get("chapters") or 3) + 1
        authors = metadata.get("authors") or ["A. Stub"]
        epub = build_epub(title, authors[0], chapters)
        with JOBS_LOCK:
            JOBS[job_id]["artifacts"]["supplemented"] = {
                "filename": f"{title}.epub", "format": "epub", "contentType": "application/epub+zip",
                "kind": "book", "primary": True, "data": epub}
        emit({"event": "progress", "percent": 50, "message": f"adding an afterword to {len(base)} bytes"})
        emit({"event": "result", "status": "ok",
              "artifacts": [{"id": "supplemented", "filename": f"{title}.epub", "format": "epub",
                             "contentType": "application/epub+zip", "kind": "book", "primary": True,
                             "bytes": len(epub), "sha256": hashlib.sha256(epub).hexdigest()}],
              "metadata": {"title": title, "chapters": chapters, "tags": ["Supplemented"]}})

    def _artifact(self, path: str):
        rest = path[len("/bindery/v1/artifacts/"):]
        parts = rest.split("/")
        if len(parts) != 2 or not parts[0] or not parts[1]:
            return self._error(404, "not_found", "expected /artifacts/{jobId}/{artifactId}")
        job_id, artifact_id = parts
        if not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", artifact_id) or artifact_id in (".", ".."):
            return self._error(404, "not_found", "unknown artifact")
        reap_expired()
        with JOBS_LOCK:
            job = JOBS.get(job_id)
            artifact = job["artifacts"].get(artifact_id) if job else None
        if artifact is None:
            return self._error(404, "not_found", "unknown job or artifact")
        self._send(200, artifact["data"], artifact["contentType"], extra={
            "Content-Disposition": f'attachment; filename="{artifact["filename"]}"'
        })

    def _action(self, name: str):
        body = self._body()
        if body is None:
            return self._error(400, "internal", "request body is not valid JSON")
        payload = body.get("input") or {}
        if name == "echo":
            text = payload.get("text")
            if not isinstance(text, str) or not text:
                return self._json(200, {"status": "error", "error": {
                    "code": "internal", "message": "'text' is required", "retryable": False}})
            return self._json(200, {"status": "ok", "output": {"kind": "text", "text": text}})
        if name == "search":
            term = (payload.get("q") or "").strip()
            if not term:
                return self._json(200, {"status": "error", "error": {
                    "code": "internal", "message": "'q' is required", "retryable": False}})
            return self._json(200, {"status": "ok", "output": {
                "kind": "list",
                "items": [{"title": f"{term} #{i}",
                           "subtitle": "fabricated by the stub",
                           "url": f"https://stub.invalid/works/{i}"} for i in range(1, 4)]}})
        return self._error(404, "not_found", f"no action named {name!r}")

    def _circulation(self, route: str):
        body = self._body()
        if body is None:
            return self._error(400, "internal", "request body is not valid JSON")
        account = body.get("account")
        if not isinstance(account, dict) or not isinstance(account.get("id"), str):
            return self._error(422, "internal", "'account' with an 'id' is required")
        fields = account.get("fields") or {}

        def failure(code: str, message: str):
            return self._json(200, {"status": "error",
                                    "error": {"code": code, "message": message, "retryable": False}})

        if route == "search":
            medium = body.get("medium") or "any"
            if medium not in ("any", "physical", "digital"):
                return self._error(422, "internal", "'medium' must be any|physical|digital")
            items = [i for i in CATALOG if medium == "any" or i["medium"] == medium]
            return self._json(200, {"status": "ok", "total": len(items), "page": 1, "pages": 1,
                                    "items": items})

        # An unknown route is a 404 whatever the credentials: shape before authority.
        if route not in ("verify", "snapshot", "holds") and not re.fullmatch(
                r"holds/[^/]+/(cancel|suspend|resume)", route):
            return self._error(404, "not_found", f"no circulation route {route!r}")

        # Everything below acts on the account, so it needs credentials that "work".
        if fields.get("pin") in (None, "", "wrong"):
            return failure("auth_required", "the stub library refused that PIN")

        holds = HOLDS.setdefault(account["id"], {})
        if route == "verify":
            card = str(fields.get("card") or "")
            return self._json(200, {"status": "ok",
                                    "library": {"id": "stubville", "name": "Stubville Public Library"},
                                    "displayName": f"card ending {card[-4:]}" if card else "stub card",
                                    "pickupLocations": [{"id": "1", "name": "Main Branch"}]})
        if route == "snapshot":
            with HOLDS_LOCK:
                return self._json(200, {"status": "ok", "holds": list(holds.values()), "loans": []})
        if route == "holds":
            item = next((i for i in CATALOG if i["id"] == body.get("itemId")), None)
            if item is None:
                return failure("not_found", "no such item")
            if not item["holdable"]:
                return failure("not_holdable", "the stub cannot place holds on that item")
            with HOLDS_LOCK:
                if any(h["itemId"] == item["id"] for h in holds.values()):
                    return failure("already_held", "already on hold")
                hold = {"id": f"h-{uuid.uuid4().hex[:8]}", "itemId": item["id"], "title": item["title"],
                        "authors": item["authors"], "medium": item["medium"], "format": item["format"],
                        "state": "pending", "queuePosition": 4, "queueSize": 4,
                        "pickupLocation": {"id": "1", "name": "Main Branch"}}
                holds[hold["id"]] = hold
            return self._json(200, {"status": "ok", "hold": hold})
        match = re.fullmatch(r"holds/([^/]+)/(cancel|suspend|resume)", route)
        if match:
            hold_id, operation = match.groups()
            with HOLDS_LOCK:
                hold = holds.get(hold_id)
                if hold is None:
                    return failure("not_found", "no such hold")
                if operation == "cancel":
                    holds.pop(hold_id)
                    return self._json(200, {"status": "ok"})
                hold["state"] = "suspended" if operation == "suspend" else "pending"
                hold["suspendedUntil"] = body.get("until") if operation == "suspend" else None
            return self._json(200, {"status": "ok", "hold": hold})
        return self._error(404, "not_found", f"no circulation route {route!r}")

    def _ui(self, path: str, query: dict):
        base = self.headers.get("X-Bindery-Base") or "/plugins/stub/ui"
        route = path[len("/bindery/v1/ui"):] or "/"

        if UI_MODE == "sandboxed":
            if route == "/app.js":
                return self._send(200, SANDBOXED_APP_JS.encode("utf-8"), "text/javascript",
                                  extra={"Cache-Control": "no-store"})
            renderer = SANDBOXED_ROUTES.get(route)
            if renderer is None:
                return self._send(
                    404,
                    sandboxed_document("Not found", '<main class="bnd-card"><p>No such page.</p></main>')
                    .encode("utf-8"),
                    "text/html")
            return self._send(200, renderer(base.rstrip("/"), query).encode("utf-8"), "text/html",
                              extra={"Cache-Control": "no-store"})

        renderer = UI_ROUTES.get(route)
        if renderer is None:
            return self._send(404, b'<div class="bnd-card"><p>No such page.</p></div>', "text/html")
        fragment = renderer(base.rstrip("/"), query)
        self._send(200, fragment.encode("utf-8"), "text/html",
                   extra={"Cache-Control": "no-store"})


def _int(value, default: int, low: int, high: int) -> int:
    try:
        parsed = int(str(value))
    except (TypeError, ValueError):
        return default
    return max(low, min(high, parsed))


def main() -> int:
    if not TOKEN:
        sys.stderr.write("[stub] WARNING: BINDERY_PLUGIN_TOKEN is unset; accepting all requests\n")
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.daemon_threads = True
    sys.stderr.write(f"[stub] listening on :{PORT}\n")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
