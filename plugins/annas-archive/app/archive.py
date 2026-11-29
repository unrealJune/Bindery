"""Anna's Archive search and member fast downloads. No slow links or external-library adapters."""

import hashlib
import ipaddress
import json
import re
import socket
import time
from pathlib import Path

import aiohttp
from bs4 import BeautifulSoup
from yarl import URL

from .manifest import FORMATS, MIRRORS, NAME, VERSION

MAX_BOOK = 512 * 1024 * 1024
MD5_PATH = re.compile(r"/md5/([0-9a-f]{32})/?", re.I | re.ASCII)


class ArchiveError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.error = {"code": code, "message": message,
                      "retryable": code in {"network", "rate_limited", "internal"}}


def origin(config):
    mirror = config.get("mirror") or MIRRORS[0]
    if mirror not in MIRRORS:
        raise ArchiveError("parse", "Select a supported Anna's Archive mirror in Settings.")
    return f"https://{mirror}"


def public_socket(addr_info):
    # Check the resolved address used for this connection, including CDN redirect hops.
    family, kind, proto, _, addr = addr_info
    ip = ipaddress.ip_address(addr[0])
    if not ip.is_global or ip.is_multicast:
        raise OSError("not a public download destination")
    return socket.socket(family, kind, proto)


def session():
    return aiohttp.ClientSession(
        connector=aiohttp.TCPConnector(socket_factory=public_socket),
        cookie_jar=aiohttp.DummyCookieJar(), headers={"User-Agent": f"Bindery/{NAME}/{VERSION}"},
        timeout=aiohttp.ClientTimeout(total=None, connect=10, sock_read=30))


def check_status(status):
    if status == 200:
        return
    if status == 429:
        raise ArchiveError("rate_limited", "Anna's Archive is rate limiting requests.")
    if status in (401, 403):
        raise ArchiveError("auth_required", "Access refused. Check your account key and mirror in Settings.")
    if status in (404, 410):
        raise ArchiveError("not_found", "The archive does not have this file.")
    if status >= 500 or status == 408:
        raise ArchiveError("network", f"The archive is unavailable (HTTP {status}).")
    raise ArchiveError("parse", f"Unexpected response from the archive (HTTP {status}).")


async def bounded_body(response, limit):
    body = bytearray()
    async for chunk in response.content.iter_chunked(64 * 1024):
        if len(body) + len(chunk) > limit:
            raise ArchiveError("parse", "The archive response was too large.")
        body.extend(chunk)
    return bytes(body)


def text(node):
    return " ".join(node.stripped_strings)[:500] if node else ""


def search_items(html, base):
    soup = BeautifulSoup(html, "html.parser")
    items = {}
    for link in soup.select('a[href^="/md5/"]'):
        match = MD5_PATH.fullmatch(link["href"])
        if not match:
            continue
        title = text(link.find("h3") or link)
        if not title:
            continue  # cover link, not the title
        card = link.find_parent(class_="pt-3") or link
        icon = card.select_one('[class*="mdi--user-edit"]')
        author = text(icon.find_parent("a") if icon else card.select_one(".italic"))
        detail = text(card.select_one("div.font-semibold.text-sm") or card.select_one(".text-gray-500"))
        # Language, file type and size distinguish editions; omit mirror paths and controls.
        detail = " · ".join(part.strip() for part in detail.split("·")[:3])
        url = f"{base}/md5/{match[1].lower()}"
        items.setdefault(url, {"url": url, "title": title,
                               "subtitle": " · ".join(filter(None, (author, detail)))})
        if len(items) == 20:
            break
    if not items and not re.search(r"\bno (?:search )?results\b", soup.get_text(" ", strip=True), re.I):
        raise ArchiveError("parse", "No readable records on the search page. The mirror may require sign-in or have changed.")
    return list(items.values())


async def search(client, config, query):
    base = origin(config)
    cookies = {}
    if key := config.get("api_key"):
        # A session for this search only. Never follow a login redirect or persist cookies.
        async with client.post(f"{base}/account/", data={"key": key}, allow_redirects=False) as response:
            if response.status not in (302, 303):
                check_status(response.status)
            cookies = {k: v.value for k, v in response.cookies.items() if k.startswith("aa_")}
            if not cookies:
                raise ArchiveError("auth_required", "The archive did not accept your account key for search.")
    params = [("q", query), ("acc", "aa_download"), *(("ext", fmt) for fmt in FORMATS)]
    async with client.get(f"{base}/search", params=params, cookies=cookies, allow_redirects=False) as response:
        check_status(response.status)
        html = await bounded_body(response, 4 * 1024 * 1024)
    return search_items(html.decode("utf-8", "replace"), base)


async def download_link(client, base, md5, key):
    params = {"md5": md5, "key": key, "path_index": "0", "domain_index": "0"}
    async with client.get(f"{base}/dyn/api/fast_download.json", params=params, allow_redirects=False) as response:
        body = await bounded_body(response, 64 * 1024)
        try:
            data = json.loads(body)
        except (ValueError, UnicodeError):
            data = None
        # Some mirrors report invalid credentials and exhausted quotas as JSON with HTTP 200.
        error = str(data.get("error") or "").lower() if isinstance(data, dict) else ""
        if "quota" in error or "limit" in error:
            raise ArchiveError("rate_limited", "Your archive fast-download quota has been reached.")
        if "key" in error or "member" in error:
            raise ArchiveError("auth_required", "Check your archive account key and fast-download membership.")
        if any(s in error for s in ("not_available", "not_found", "invalid_md5", "path_index", "domain_index")):
            raise ArchiveError("not_found", "This record has no member fast download.")
        check_status(response.status)
        if error or not isinstance(data, dict) or not isinstance(data.get("download_url"), str):
            raise ArchiveError("parse", "The archive did not return a fast-download link.")
        return data["download_url"]


def https_url(raw):
    try:
        url = URL(raw, encoded=True)
        if url.scheme == "https" and url.host and not url.user and url.password is None and url.port == 443:
            return url
    except ValueError:
        pass
    raise ArchiveError("parse", "The archive returned an invalid HTTPS download link.")


async def fetch_book(client, base, md5, key, path, progress):
    url = https_url(await download_link(client, base, md5, key))
    for _ in range(5):
        async with client.get(url, allow_redirects=False) as response:
            if response.status in (301, 302, 303, 307, 308) and "Location" in response.headers:
                url = https_url(str(url.join(URL(response.headers["Location"], encoded=True))))
                continue
            check_status(response.status)
            return await save_book(response, base, md5, path, progress)
    raise ArchiveError("parse", "Too many redirects retrieving the archive file.")


async def save_book(response, base, md5, path, progress):
    length = response.content_length or 0
    md5_hash, sha256 = hashlib.md5(usedforsecurity=False), hashlib.sha256()
    size, last_report = 0, time.monotonic()
    signature = bytearray()
    with path.open("xb") as file:
        if length > MAX_BOOK:
            raise ArchiveError("parse", "The file exceeds the 512 MiB artifact limit.")
        async for chunk in response.content.iter_chunked(128 * 1024):
            size += len(chunk)
            if size > MAX_BOOK:
                raise ArchiveError("parse", "The file exceeds the 512 MiB artifact limit.")
            if len(signature) < 128:
                signature.extend(chunk[:128 - len(signature)])
            file.write(chunk)
            md5_hash.update(chunk)
            sha256.update(chunk)
            if time.monotonic() - last_report >= 3:
                await progress(f"Received {size // 1024} KiB")
                last_report = time.monotonic()

    if signature.startswith(b"%PDF-"):
        fmt = "pdf"
    elif signature.startswith(b"PK\x03\x04") and b"mimetypeapplication/epub+zip" in signature:
        fmt = "epub"
    else:
        raise ArchiveError("parse", "Expected an EPUB or PDF; the archive returned another file type.")
    if md5_hash.hexdigest() != md5:
        raise ArchiveError("parse", "File contents do not match this archive record's MD5.")

    disposition = response.content_disposition
    # A signed path without a filename can end in a bearer token. Don't file it as a title.
    fallback = response.url.name if response.url.name.lower().endswith(f".{fmt}") else md5
    name = (disposition.filename if disposition else None) or fallback
    stem = Path(name.replace("\\", "/")).stem
    title = re.sub(r'[\x00-\x1f\x7f<>:"/\\|?*]', "_", stem).strip(" .")[:140] or md5
    artifact = {"id": "book", "kind": "book", "primary": True, "filename": f"{title}.{fmt}",
                "format": fmt, "contentType": FORMATS[fmt], "bytes": size, "sha256": sha256.hexdigest()}
    return {"event": "result", "status": "ok", "artifacts": [artifact],
            "metadata": {"title": title, "sourceId": f"{NAME}:{md5}", "sourceUrl": f"{base}/md5/{md5}"}}
