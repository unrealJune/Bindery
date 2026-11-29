"""The manifest.

Hedgerow is a supplement (PLUGIN-PROTOCOL.md §3.9): it claims no downloads — top-level
`matches` is empty and there is no probe — and instead names the books it adds to. Bindery
fetches the serial through whichever plugin reads its site and hands the result here.
"""

from __future__ import annotations

VERSION = "0.3.0"

# Books Hedgerow adds to automatically: Royal Road fiction pages and the author's own mirror.
# Anchored, www optional, and the domain must be followed by a path/query boundary so
# 'royalroad.com.evil' cannot match. Any other URL is the book page's "Always on" away.
SUPPLEMENT_MATCHES = [
    r"^https?://(www\.)?royalroad\.com/fiction/\d+[/?]?",
    r"^https?://(www\.)?hungryshedgerow\.net[/?]",
]

CONFIG = [
    {
        "key": "discord_token",
        "label": "Discord bot token",
        "type": "secret",
        "help": "Enables ingesting advance-copy EPUBs. The bot needs the MESSAGE CONTENT "
                "privileged intent. Without it Hedgerow has nothing to add.",
    },
    {
        "key": "discord_channels",
        "label": "Discord channel IDs",
        "type": "string",
        "help": "Comma-separated channel IDs to watch. A Royal Road or hungryshedgerow.net URL "
                "posted in a channel binds it to that work; EPUBs posted afterwards attach to it.",
        "placeholder": "112233445566778899, 998877665544332211",
    },
]

# Everything Hedgerow holds is shared: one store and one bot, from which every person's copy
# of the book is built. Changing any of it changes what everyone sees, so it is an admin's
# (PLUGIN-PROTOCOL.md §2.3). Members read; the host refuses these paths and the action to
# them before forwarding, and main.py checks X-Bindery-Role again behind it.
ADMIN_PATHS = [
    "/sources",
    "/api/order",
    "/api/pin",
    "/api/reset",
    "/api/work",
    "/api/binding",
    "/api/chapter",
]
ADMIN_ACTIONS = {"forget", "link"}


def is_admin_path(route: str) -> bool:
    """Whether a UI route sits under an admin path: the path itself or anything below it."""
    path = "/" + route.strip("/")
    return any(path == prefix or path.startswith(prefix + "/") for prefix in ADMIN_PATHS)

ACTIONS = [
    {
        "name": "search",
        "label": "Search ingested works",
        "description": "Find already-ingested works by title or author, without fetching from a site.",
        "search": True,
        "input": [{"key": "q", "label": "Query", "type": "string", "required": True}],
        "output": {"kind": "list", "itemAction": "download"},
    },
    {
        "name": "pending",
        "label": "Pending works",
        "description": "List works that have ingested chapters but have not been downloaded "
                       "into the library yet.",
        "input": [],
        "output": {"kind": "list", "itemAction": "download"},
    },
    {
        "name": "link",
        "label": "Link a URL to a work",
        "access": "admin",
        "description": "Tell Hedgerow that a book fetched from another URL is a work it tracks — "
                       "say, the mirror's table of contents for a work bound in Discord by its "
                       "Royal Road URL. Books are matched by URL, never by title.",
        "input": [
            {
                "key": "work",
                "label": "URL the work is tracked by",
                "type": "url",
                "required": True,
                "placeholder": "https://www.royalroad.com/fiction/12345",
            },
            {
                "key": "url",
                "label": "URL to link",
                "type": "url",
                "required": True,
                "placeholder": "https://hungryshedgerow.net/table-of-contents/",
            },
        ],
        "output": {"kind": "message"},
    },
    {
        "name": "forget",
        "label": "Forget a work",
        "access": "admin",
        "description": "Stop tracking a work: its ingested chapters and any channel bound "
                       "to it are deleted. A book already filed in the library is untouched.",
        "input": [
            {
                "key": "url",
                "label": "Royal Road or hungryshedgerow URL",
                "type": "url",
                "required": True,
                "placeholder": "https://www.royalroad.com/fiction/12345",
            }
        ],
        "output": {"kind": "message"},
    },
]

UI = {
    "mode": "sandboxed",
    "entry": "/",
    "nav": [
        {"label": "Chapters", "path": "/", "icon": "book"},
        {"label": "Sources", "path": "/sources", "icon": "settings", "section": "settings", "access": "admin"},
    ],
    "adminPaths": ADMIN_PATHS,
}


def build_manifest() -> dict:
    return {
        "protocolVersion": 1,
        "name": "hedgerow",
        "displayName": "Hedgerow",
        "version": VERSION,
        "homepage": "https://www.royalroad.com/",
        "description": "Adds Discord advance-copy chapters to a web serial another plugin "
                       "downloaded, merged into a single, correctly ordered book.",
        # Claims no downloads: the serial is fetched by whichever plugin reads its site.
        "priority": 0,
        "matches": [],
        "formats": ["epub"],
        "capabilities": {
            "probe": False,
            "update": False,
            "metadata": True,
            "cover": False,
            "cancel": True,
            # Protocol 3.9: handed the base book, returns it with the Discord chapters merged in.
            "supplement": True,
            # Protocol 3.7. Discord delivers chapters whenever the author posts, which no
            # amount of polling can predict, so this is the one plugin that genuinely has
            # something to say between requests.
            "notify": True,
        },
        "supplement": {"matches": SUPPLEMENT_MATCHES},
        "config": CONFIG,
        "actions": ACTIONS,
        "ui": UI,
    }
