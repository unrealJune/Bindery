"""The manifest. Every shared link has one shape, so `matches` says it all: no `probe`."""

from __future__ import annotations

VERSION = "0.1.0"

MATCHES = [r"^https?://(www\.)?readwise\.io/reader/shared/[0-9a-z]+/?([?#]|$)"]

CONFIG = [
    {
        "key": "embed_images",
        "label": "Include images",
        "type": "bool",
        "default": "true",
        "help": "Download an article's images (and its cover) into the book.",
    },
]


def build_manifest() -> dict:
    return {
        "protocolVersion": 1,
        "name": "readwise",
        "displayName": "Readwise shared links",
        "version": VERSION,
        "homepage": "https://readwise.io/read",
        "description": "Binds an article someone shared from Readwise Reader into an EPUB, "
                       "with its tags.",
        "priority": 100,
        "matches": MATCHES,
        "formats": ["epub"],
        "capabilities": {
            "probe": False,
            "update": True,
            "metadata": True,
            "cover": True,
            "cancel": True,
        },
        "config": CONFIG,
        "actions": [],
        "ui": {"mode": "declarative"},
    }
