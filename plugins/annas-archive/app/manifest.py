import re

NAME = "annas-archive"
VERSION = "0.2.0"
MIRRORS = ("annas-archive.gd", "annas-archive.gl", "annas-archive.pk")
# Old bookmarks can identify a record, but are never credential destinations.
RECORD_HOSTS = (*MIRRORS, "annas-archive.org", "annas-archive.li", "annas-archive.se")
RECORD = re.compile(
    r"^https?://(?:www\.)?(?:" + "|".join(re.escape(h) for h in RECORD_HOSTS)
    + r")/md5/([a-f0-9]{32})/?(?:[?#][^\s]*)?$", re.IGNORECASE | re.ASCII)
FORMATS = {"epub": "application/epub+zip", "pdf": "application/pdf"}

MANIFEST = {
    "protocolVersion": 1, "name": NAME, "version": VERSION, "displayName": "Anna's Archive",
    "description": ("Search for EPUBs and PDFs and fetch a selected edition, with its cover, "
                    "using your fast-download key."),
    "homepage": f"https://{MIRRORS[0]}", "matches": [RECORD.pattern], "formats": list(FORMATS),
    "capabilities": {"probe": True, "update": True, "metadata": True, "cover": True, "cancel": True},
    "config": [
        {"key": "mirror", "label": "Archive mirror", "type": "select", "default": MIRRORS[0],
         "help": "Queries and account keys go only to this mirror, regardless of the pasted URL.",
         "options": [{"value": m, "label": m} for m in MIRRORS]},
        {"key": "api_key", "label": "Anna's Archive account secret key", "type": "secret", "scope": "user",
         "help": "Used for signed-in search and member fast downloads. Never shared with other readers."},
    ],
    "actions": [{"name": "search", "label": "Search Anna's Archive", "search": True,
                 "input": [{"key": "q", "label": "Title, author, or ISBN", "type": "string", "required": True}],
                 "output": {"kind": "list", "itemAction": "download"}}],
    "ui": {"mode": "declarative"},
}
