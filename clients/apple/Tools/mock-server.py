#!/usr/bin/env python3
"""A stand-in Bindery server for working on the app: the Client API (docs/CLIENT-API.md)
with a made-up shelf, and nothing else. Standard library only.

    python3 Tools/mock-server.py [--port 8099] [--slow]

Pair the app with http://localhost:8099 and any token ("revoked" is refused). --slow
trickles file downloads so the progress UI and the Dynamic Island can be seen.
POST /grow/<n> gives the nth book a new chapter, the way a serial does.
It is also the OpenTelemetry collector it names, and prints the diagnostics it is sent.
"""
import argparse, hashlib, io, json, struct, time, uuid, zipfile, zlib
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROSE = [
    "The rain had been falling on the bindery roof since before anyone could remember, and the presses had learned to keep time with it.",
    "She turned the page carefully. Somewhere below, a door opened onto the canal, and the smell of wet paper and glue came up the stairs.",
    "“You can't shelve a book that hasn't decided how it ends,” the old man said, not looking up from his stitching.",
    "By morning the fog had come in off the water and the whole street looked like a proof pulled too light.",
    "There were four hundred and twelve signatures drying on the racks, and every one of them belonged to a different story.",
    "He counted the chapters again. There was one more than yesterday, which was, he supposed, the trouble with serials.",
]

BOOKS = [
    ("The Lamplighter's Almanac", ["Imogen Vale"], ("Canal Street", 1), ["Fantasy", "Web serial"], 42, None),
    ("Salt and Circuitry", ["R. Okafor"], None, ["Science fiction"], 18, (0.13, 0.33, 0.42)),
    ("A Quiet Year in Hollowmere", ["Tess Marlowe", "J. Finch"], None, ["Cozy", "Fantasy"], 12, None),
    ("The Cartographer's Apprentice", ["Imogen Vale"], ("Canal Street", 2), ["Fantasy", "Web serial"], 27, None),
    ("Notes Toward a Better Engine", ["Dmitri Aalto"], None, ["Non-fiction"], 9, None),
    ("Nine Doors Down", ["Wren Castellan"], None, ["Mystery"], 21, None),
    ("Ember Protocol", ["K. Sato"], ("Ashfall", 1), ["Science fiction", "Web serial"], 64, None),
    ("The Orchard at the End of the Line", ["Mabel Quince"], None, ["Cozy"], 15, None),
    ("Understory", ["Halden Brooks"], None, ["Fantasy"], 30, None),
    ("What the Tide Keeps", ["Odalys Reyes"], None, ["Mystery", "Literary"], 24, (0.14, 0.24, 0.44)),
    ("Small Gods of the Night Bus", ["P. Lindqvist"], None, ["Fantasy", "Web serial"], 51, None),
    ("Marginalia", ["Tess Marlowe"], None, ["Literary"], 8, None),
]


def png(rgb, width=300, height=450):
    """A cover: a vertical gradient with a lighter band, as a PNG."""
    rows = bytearray()
    for y in range(height):
        shade = 1.25 - 0.6 * y / height
        band = 1.5 if height * 0.18 < y < height * 0.22 else 1.0
        pixel = bytes(min(255, int(c * 255 * shade * band)) for c in rgb)
        rows += b"\0" + pixel * width
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) \
        + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b"")


def epub(title, author, chapters):
    out = io.BytesIO()
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("mimetype", "application/epub+zip", zipfile.ZIP_STORED)
        z.writestr("META-INF/container.xml", '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
                   '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
        items, refs, nav = "", "", ""
        for n in range(1, chapters + 1):
            body = "".join(f"<p>{PROSE[(n * 7 + k * 3) % len(PROSE)]} {PROSE[(n + k) % len(PROSE)]}</p>" for k in range(18 + (n * 5) % 14))
            link = f'<p><a href="ch{n + 1:03}.xhtml">On to the next chapter</a> · <a href="https://example.com/">The author’s site</a></p>' if n < chapters else ""
            z.writestr(f"OEBPS/ch{n:03}.xhtml", f'<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter {n}</title>'
                       f'<style>h1{{font-size:1.6em;margin:2em 0 1em}} p{{margin:0;text-indent:1.4em}} h1+p{{text-indent:0}}</style></head>'
                       f'<body><h1 id="top">Chapter {n}</h1>{body}{link}</body></html>')
            items += f'<item id="c{n}" href="ch{n:03}.xhtml" media-type="application/xhtml+xml"/>'
            refs += f'<itemref idref="c{n}"/>'
            # Books longer than ten chapters come in parts, so the contents nest.
            entry = f'<li><a href="ch{n:03}.xhtml">Chapter {n}</a></li>'
            if chapters > 10:
                if n % 5 == 1:
                    nav += f'<li><a href="ch{n:03}.xhtml">Part {n // 5 + 1}</a><ol>'
                nav += entry
                if n % 5 == 0 or n == chapters:
                    nav += '</ol></li>'
            else:
                nav += entry
        z.writestr("OEBPS/nav.xhtml", '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body>'
                   f'<nav epub:type="toc"><ol>{nav}</ol></nav></body></html>')
        z.writestr("OEBPS/content.opf", '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
                   f'<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>{title}</dc:title><dc:creator>{author}</dc:creator></metadata>'
                   f'<manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>{items}</manifest><spine>{refs}</spine></package>')
    return out.getvalue()


class Shelf:
    def __init__(self):
        now = datetime.now(timezone.utc)
        self.books, self.positions, self.highlights, self.change = [], {}, {}, 0
        for n, (title, authors, series, tags, chapters, colour) in enumerate(BOOKS):
            book = {"id": str(uuid.uuid5(uuid.NAMESPACE_URL, title)), "title": title, "authors": authors, "series": series, "tags": tags,
                    "chapters": chapters, "cover": png(colour) if colour else None,
                    "added": now - timedelta(days=3 * n + 1), "updated": now - timedelta(hours=7 * n + 2)}
            book["file"] = epub(title, authors[0], chapters)
            self.books.append(book)
        # Someone has been reading the second book on a tablet.
        self.positions[self.books[1]["id"]] = {"locator": {"href": "OEBPS/ch009.xhtml", "spineIndex": 8, "progression": 0.4, "totalProgression": 0.47},
                                               "readAt": stamp(now - timedelta(minutes=30)), "device": {"id": "tablet", "name": "iPad"}}

    def grow(self, index):
        book = self.books[index % len(self.books)]
        book["chapters"] += 1
        book["file"] = epub(book["title"], book["authors"][0], book["chapters"])
        book["updated"] = datetime.now(timezone.utc)
        return book

    def revision(self):
        return hashlib.sha256("".join(self.book_revision(b) for b in self.books).encode()).hexdigest()[:16]

    @staticmethod
    def book_revision(book):
        return hashlib.sha256(book["file"]).hexdigest()[:16]

    def dto(self, book):
        base = f"/client/v1/books/{book['id']}"
        return {"id": book["id"], "revision": self.book_revision(book), "title": book["title"], "sortTitle": book["title"].removeprefix("The ").removeprefix("A "),
                "authors": book["authors"], "series": {"name": book["series"][0], "index": book["series"][1]} if book["series"] else None,
                "summary": f"<p>{PROSE[len(book['title']) % len(PROSE)]}</p><p>{PROSE[(len(book['title']) + 2) % len(PROSE)]} <em>{book['chapters']} chapters so far.</em></p>",
                "language": "en", "tags": book["tags"], "chapters": book["chapters"], "published": None,
                "addedAt": stamp(book["added"]), "updatedAt": stamp(book["updated"]),
                "source": {"url": "https://example.com/serial", "plugin": "wpserial"} if "Web serial" in book["tags"] else None,
                "cover": {"href": base + "/cover"} if book["cover"] else None,
                "files": [{"format": "epub", "contentType": "application/epub+zip", "sizeBytes": len(book["file"]),
                           "sha256": hashlib.sha256(book["file"]).hexdigest(), "href": base + "/files/epub"}]}


def stamp(moment):
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


class Handler(BaseHTTPRequestHandler):
    shelf, slow = None, False
    protocol_version = "HTTP/1.1"

    def reply(self, status, body=b"", content_type="application/json", headers=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.slow and content_type == "application/epub+zip":
            step = max(1, len(body) // 40)
            for at in range(0, len(body), step):
                self.wfile.write(body[at:at + step]); self.wfile.flush(); time.sleep(0.08)
        else:
            self.wfile.write(body)

    def book(self, ident):
        return next((b for b in self.shelf.books if b["id"] == ident), None)

    def position(self, book_id):
        held = self.shelf.positions.get(book_id)
        if not held:
            return None
        return {"bookId": book_id, "locator": held["locator"], "percentage": held["locator"]["totalProgression"], "readAt": held["readAt"],
                "device": held["device"], "mine": held["device"]["id"] == "this"}

    def authorized(self):
        token = self.headers.get("Authorization", "")
        if not token.startswith("Bearer ") or token == "Bearer revoked":
            self.reply(401, {"error": "unauthorized", "message": "Pair this device again."})
            return False
        return True

    def do_GET(self):
        path, _, query = self.path.partition("?")
        parts = path.strip("/").split("/")
        if parts[:2] != ["client", "v1"] or not self.authorized():
            return None if parts[:2] == ["client", "v1"] else self.reply(404, {"error": "not_found", "message": "No such thing."})
        rest = parts[2:]
        if rest in ([], [""]):
            return self.reply(200, {"api": {"version": "1.2"}, "server": {"name": "Mock Bindery", "version": "0.0"}, "account": {"displayName": "Robin"},
                                    "device": {"id": "this", "name": "Simulator"}, "capabilities": ["progress", "highlights"],
                                    "telemetry": {"otlp": f"http://{self.headers.get('Host')}"}})
        if rest == ["library"]:
            revision = self.shelf.revision()
            if self.headers.get("If-None-Match") == f'"{revision}"':
                return self.reply(304, headers={"ETag": f'"{revision}"'})
            return self.reply(200, {"revision": revision, "bookCount": len(self.shelf.books)}, headers={"ETag": f'"{revision}"'})
        if rest == ["books"]:
            params = dict(p.split("=") for p in query.split("&") if "=" in p)
            page, size = int(params.get("page", 0)), min(500, int(params.get("size", 100)))
            items = sorted(self.shelf.books, key=lambda b: b["title"])
            return self.reply(200, {"revision": self.shelf.revision(), "total": len(items), "page": page, "pageCount": max(1, -(-len(items) // size)),
                                    "items": [self.shelf.dto(b) for b in items[page * size:(page + 1) * size]]})
        if rest == ["highlights"]:
            since = dict(p.split("=") for p in query.split("&") if "=" in p).get("since")
            items = sorted((h for h in self.shelf.highlights.values() if h[0] > int(since or 0) and (since or not h[1]["deleted"])), key=lambda h: h[0])
            return self.reply(200, {"items": [h[1] for h in items], "cursor": str(self.shelf.change), "more": False})
        if rest == ["progress"]:
            return self.reply(200, {"items": [self.position(i) for i in self.shelf.positions]})
        if len(rest) >= 2 and rest[0] == "books" and (book := self.book(rest[1])):
            if len(rest) == 2:
                return self.reply(200, self.shelf.dto(book))
            if rest[2:] == ["cover"] and book["cover"]:
                return self.reply(200, book["cover"], "image/png")
            if rest[2:] == ["files", "epub"]:
                return self.reply(200, book["file"], "application/epub+zip")
            if rest[2:] == ["progress"] and (position := self.position(book["id"])):
                return self.reply(200, position)
        self.reply(404, {"error": "not_found", "message": "Not on your shelf."})

    def do_PUT(self):
        parts = self.path.strip("/").split("/")
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        if not self.authorized():
            return
        if len(parts) == 5 and parts[:3] == ["client", "v1", "books"] and parts[4] == "progress" and self.book(parts[3]):
            held = self.shelf.positions.get(parts[3])
            if "locator" not in body:
                return self.reply(400, {"error": "bad_request", "message": "A locator is required."})
            if not held or body.get("readAt", "") >= held["readAt"]:
                self.shelf.positions[parts[3]] = {"locator": body["locator"], "readAt": body.get("readAt") or stamp(datetime.now(timezone.utc)),
                                                  "device": {"id": "this", "name": "Simulator"}}
            return self.reply(200, self.position(parts[3]))
        self.reply(404, {"error": "not_found", "message": "Not on your shelf."})

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        parts = self.path.strip("/").split("/")
        if parts == ["client", "v1", "highlights"]:
            return self.authorized() and self.reply(200, {"results": [self.highlight(item) for item in json.loads(body)["items"]]})
        if parts == ["v1", "logs"]:
            for sent in json.loads(body)["resourceLogs"]:
                flat = lambda attributes: {a["key"]: next(iter(a["value"].values())) for a in attributes}
                print("from", flat(sent["resource"]["attributes"]), "with credential" if self.headers.get("Authorization") else "")
                for record in (r for scope in sent["scopeLogs"] for r in scope["logRecords"]):
                    print("  ", record["body"]["stringValue"], flat(record["attributes"]), flush=True)
            return self.reply(200, {})
        if len(parts) == 2 and parts[0] == "grow" and parts[1].isdigit():
            book = self.shelf.grow(int(parts[1]))
            return self.reply(200, {"title": book["title"], "chapters": book["chapters"]})
        self.reply(404, {"error": "not_found", "message": "No such thing."})

    def highlight(self, item):
        held = self.shelf.highlights.get(item["id"])
        if held and held[1]["modifiedAt"] > item["modifiedAt"]:
            return {"id": item["id"], "status": "superseded", "highlight": held[1]}
        if item.get("deleted"):
            if not held:
                return {"id": item["id"], "status": "not_found"}
            item = held[1] | {"deleted": True, "text": "", "note": None, "modifiedAt": item["modifiedAt"]}
        self.shelf.change += 1
        stored = {"note": None, "before": None, "after": None, "chapter": None, "deleted": False} | item
        self.shelf.highlights[item["id"]] = (self.shelf.change, stored)
        return {"id": item["id"], "status": "stored", "highlight": stored}

    def log_message(self, format, *args):
        print(self.command, self.path, args[1] if len(args) > 1 else "")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--port", type=int, default=8099)
    parser.add_argument("--slow", action="store_true")
    args = parser.parse_args()
    Handler.shelf, Handler.slow = Shelf(), args.slow
    print(f"Mock Bindery on http://localhost:{args.port} — pair with any token")
    ThreadingHTTPServer(("0.0.0.0", args.port), Handler).serve_forever()
