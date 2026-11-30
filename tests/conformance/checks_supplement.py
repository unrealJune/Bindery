"""Supplement conformance checks — docs/PLUGIN-PROTOCOL.md section 3.9.

Everything here is gated on `capabilities.supplement`. A supplement is handed a book another
plugin fetched, so the suite plays the host: it uploads a base, asks for the supplement, and
reads the same NDJSON stream a download answers with.

With `supplement.setup`, the status and setup endpoints are checked for shape and for the
rules that keep them safe: a book never set up is never registered, and a member cannot set
one up.

Without `--supplement-url` only the contract's edges are exercised — the manifest, the upload,
and that a work the plugin cannot know is declined with `unchanged`. With it (and optionally
`--supplement-base`, a real EPUB to upload), the suite runs one supplement end to end and
retrieves what came back.
"""

from __future__ import annotations

import hashlib
import io
import re
import uuid
import zipfile

from checks_protocol import NONSENSE_URL, stream_job
from harness import Ctx, Fail, check, expect, expect_error_body, expect_status, expect_type, read_ndjson


def _supplementing(ctx: Ctx) -> bool:
    return bool(ctx.caps.get("supplement"))


def tiny_epub(title: str = "Conformance Base") -> bytes:
    """A structurally valid single-chapter EPUB 3, to stand in for a primary's output."""
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr(zipfile.ZipInfo("mimetype"), "application/epub+zip", zipfile.ZIP_STORED)
        zf.writestr("META-INF/container.xml",
                    '<?xml version="1.0"?><container version="1.0" '
                    'xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>'
                    '<rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>'
                    '</rootfiles></container>')
        zf.writestr("OEBPS/content.opf",
                    '<?xml version="1.0" encoding="utf-8"?>'
                    '<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">'
                    '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
                    f'<dc:identifier id="id">urn:uuid:{uuid.uuid4()}</dc:identifier>'
                    f'<dc:title>{title}</dc:title><dc:language>en</dc:language></metadata>'
                    '<manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>'
                    '<item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest>'
                    '<spine><itemref idref="c1"/></spine></package>')
        zf.writestr("OEBPS/nav.xhtml",
                    '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">'
                    '<body><nav epub:type="toc"><ol><li><a href="c1.xhtml">Chapter 1</a></li></ol></nav>'
                    '</body></html>')
        zf.writestr("OEBPS/c1.xhtml",
                    '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter 1</title></head>'
                    '<body><h1>Chapter 1</h1><p>Conformance base.</p></body></html>')
    return buffer.getvalue()


def _upload(ctx: Ctx, job_id: str, data: bytes):
    return ctx.client.request(
        "PUT", f"/bindery/v1/supplement/{job_id}/base", body=data,
        headers={"Content-Type": "application/epub+zip", "X-Bindery-Job-Id": job_id}, timeout=60)


def _request(ctx: Ctx, job_id: str, url: str, data: bytes, metadata: dict) -> dict:
    return {
        "jobId": job_id,
        "url": url,
        "config": ctx.args.config,
        "options": {"update": False, "formats": ["epub"]},
        "primary": "conformance",
        "base": {"filename": "base.epub", "format": "epub", "bytes": len(data),
                 "sha256": hashlib.sha256(data).hexdigest()},
        "metadata": metadata,
    }


def _cleanup(ctx: Ctx, job_id: str) -> None:
    resp = ctx.client.request("DELETE", f"/bindery/v1/jobs/{job_id}", timeout=15)
    expect_status(resp, 204)


@check("supplement.manifest", group="supplement")
def supplement_manifest(ctx: Ctx) -> None:
    """A supplement's `supplement.matches` are strings that compile; the block needs the capability."""
    block = ctx.manifest.get("supplement")
    if not _supplementing(ctx):
        if block is not None:
            ctx.note("manifest has a 'supplement' block but not capabilities.supplement — the host ignores it")
        return
    if block is None:
        ctx.note("capabilities.supplement with no 'supplement' block: applied only where a person turns it on")
        return
    expect_type(block, dict, "supplement")
    matches = block.get("matches", [])
    expect_type(matches, list, "supplement.matches")
    for pattern in matches:
        expect_type(pattern, str, "supplement.matches entry")
        expect(len(pattern) <= 512, f"supplement.matches entry is longer than 512 characters: {pattern[:40]}…")
        try:
            re.compile(pattern)
        except re.error as err:
            raise Fail(f"supplement.matches entry {pattern!r} does not compile: {err}")
    if "setup" in block:
        expect_type(block["setup"], bool, "supplement.setup")
    if not matches:
        ctx.note("supplement.matches is empty: applied only where a person turns it on")
    if ctx.manifest.get("matches") or ctx.caps.get("probe"):
        ctx.note("also claims downloads (matches/probe) — fine, but a supplement-only plugin should not")


@check("supplement.base-upload", group="supplement", requires=_supplementing)
def supplement_base_upload(ctx: Ctx) -> None:
    """PUT /supplement/{jobId}/base accepts an EPUB with 204, and DELETE /jobs releases it."""
    job_id = str(uuid.uuid4())
    resp = _upload(ctx, job_id, tiny_epub())
    expect_status(resp, 204, 200)
    _cleanup(ctx, job_id)


@check("supplement.rejects-malformed", group="supplement", requires=_supplementing)
def supplement_rejects_malformed(ctx: Ctx) -> None:
    """POST /supplement without a jobId is rejected before the stream starts."""
    resp = ctx.client.request("POST", "/bindery/v1/supplement", json_body={"url": NONSENSE_URL}, timeout=15)
    expect_status(resp, 400, 422)
    expect_error_body(resp, "malformed supplement")


@check("supplement.missing-base", group="supplement", requires=_supplementing)
def supplement_missing_base(ctx: Ctx) -> None:
    """A supplement for a job with no uploaded base is a 409, or an error result — never 'ok'."""
    job_id = str(uuid.uuid4())
    payload = _request(ctx, job_id, NONSENSE_URL, b"", {"title": "Nobody Uploaded This"})
    status, _, fp = ctx.client.stream("POST", "/bindery/v1/supplement", json_body=payload, timeout=30)
    try:
        if status == 409:
            return
        expect(status == 200, f"expected 409 or a 200 stream, got {status}")
        results = [e for e in read_ndjson(fp) if e.get("event") == "result"]
    finally:
        fp.close()
    expect(len(results) == 1, f"exactly one 'result' event is required, got {len(results)}")
    expect(results[0].get("status") == "error",
           f"no base was uploaded, so 'ok'/'unchanged' make no sense; got {results[0].get('status')!r}")


@check("supplement.declines-unknown", group="supplement", requires=_supplementing)
def supplement_declines_unknown(ctx: Ctx) -> None:
    """A work the plugin cannot know is answered 'unchanged' over a well-formed stream."""
    job_id = str(uuid.uuid4())
    data = tiny_epub()
    expect_status(_upload(ctx, job_id, data), 204, 200)
    try:
        metadata = {"title": "Conformance Base", "sourceUrl": NONSENSE_URL, "sourceId": "conformance:0"}
        _, result = stream_job(ctx, "/bindery/v1/supplement", _request(ctx, job_id, NONSENSE_URL, data, metadata),
                               timeout=60, what="supplement")
        if result["status"] == "ok":
            raise Fail(f"supplemented {NONSENSE_URL}, a work it cannot hold — it would rewrite every book it matches")
        if result["status"] == "error":
            ctx.note("declined an unknown work with an error; 'unchanged' is the expected answer and files the base untouched")
    finally:
        _cleanup(ctx, job_id)


@check("supplement.real", group="supplement",
       requires=lambda ctx: _supplementing(ctx) and bool(getattr(ctx.args, "supplement_url", None)))
def supplement_real(ctx: Ctx) -> None:
    """A supplement of --supplement-url streams a result, and anything it returns is retrievable."""
    job_id = str(uuid.uuid4())
    path = getattr(ctx.args, "supplement_base", None)
    if path:
        with open(path, "rb") as handle:
            data = handle.read()
    else:
        data = tiny_epub()
    url = ctx.args.supplement_url
    expect_status(_upload(ctx, job_id, data), 204, 200)
    try:
        metadata = {"title": "Conformance Base", "sourceUrl": url}
        _, result = stream_job(ctx, "/bindery/v1/supplement", _request(ctx, job_id, url, data, metadata),
                               timeout=ctx.args.download_timeout, what="supplement")
        if result["status"] == "error":
            raise Fail(f"supplement failed: {result['error'].get('code')}: {result['error'].get('message')}")
        if result["status"] == "unchanged":
            ctx.note("the plugin had nothing to add to that work")
            return
        for artifact in result["artifacts"]:
            resp = ctx.client.request("GET", f"/bindery/v1/artifacts/{job_id}/{artifact['id']}",
                                      timeout=60, max_bytes=600 * 1024 * 1024)
            expect_status(resp, 200)
            if artifact.get("sha256"):
                expect(hashlib.sha256(resp.body).hexdigest() == artifact["sha256"],
                       f"artifact {artifact['id']!r} does not match its declared sha256")
    finally:
        _cleanup(ctx, job_id)


# ---------------------------------------------------------------- setup (§3.9)


def _setting_up(ctx: Ctx) -> bool:
    block = ctx.manifest.get("supplement")
    return _supplementing(ctx) and isinstance(block, dict) and block.get("setup") is True


FIELD_TYPES = {"string", "text", "bool", "int", "select", "url"}
NO_SUCH_BOOK = "00000000-0000-4000-8000-00000000c0de"


def _text(value, where: str) -> None:
    expect_type(value, str, where)
    expect(len(value) <= 200, f"{where} is longer than 200 characters")
    expect("\n" not in value and "\r" not in value, f"{where} must be single-line")


def _work(value, where: str) -> None:
    expect_type(value, dict, where)
    expect_type(value.get("id"), str, f"{where}.id")
    expect(0 < len(value["id"]) <= 128, f"{where}.id must be 1–128 characters")
    _text(value.get("title"), f"{where}.title")
    if value.get("detail") is not None:
        _text(value["detail"], f"{where}.detail")


def _status(ctx: Ctx, body: dict):
    return ctx.client.request("POST", "/bindery/v1/supplement/status", json_body=body, timeout=10,
                              headers={"X-Bindery-User": "conformance-member", "X-Bindery-Role": "member"})


@check("supplement.status", group="supplement", requires=_setting_up)
def supplement_status(ctx: Ctx) -> None:
    """status answers an unknown book with registered=false, candidates, and setup fields."""
    resp = _status(ctx, {"book": NO_SUCH_BOOK, "urls": [NONSENSE_URL], "title": "Conformance Base", "authors": []})
    expect_status(resp, 200)
    body = resp.json()
    expect_type(body, dict, "status response")
    expect(body.get("registered") is False,
           f"registered a book it was never set up for ({NONSENSE_URL}) — a title is never a match")
    candidates = body.get("candidates", [])
    expect_type(candidates, list, "candidates")
    expect(len(candidates) <= 10, f"at most 10 candidates, got {len(candidates)}")
    for index, candidate in enumerate(candidates):
        _work(candidate, f"candidates[{index}]")
    fields = body.get("fields", [])
    expect_type(fields, list, "fields")
    for index, field in enumerate(fields):
        expect_type(field, dict, f"fields[{index}]")
        expect(field.get("type") != "secret", f"fields[{index}] is a secret; setup fields are rendered back")
        if field.get("type") not in FIELD_TYPES:
            ctx.note(f"fields[{index}] has type {field.get('type')!r}, which the host will not render")
    expect_type(body.get("values", {}), dict, "values")


@check("supplement.status-malformed", group="supplement", requires=_setting_up)
def supplement_status_malformed(ctx: Ctx) -> None:
    """status without a urls array is rejected with an error envelope."""
    resp = _status(ctx, {"book": NO_SUCH_BOOK, "urls": "nope"})
    expect_status(resp, 400, 422)
    expect_error_body(resp, "malformed status")


@check("supplement.setup-admin-only", group="supplement", requires=_setting_up)
def supplement_setup_admin_only(ctx: Ctx) -> None:
    """setup changes every person's copy: a member is refused, and nothing is registered."""
    resp = ctx.client.request("POST", "/bindery/v1/supplement/setup",
                              json_body={"book": NO_SUCH_BOOK, "work": None, "urls": [NONSENSE_URL],
                                         "title": "Conformance Base", "values": {}},
                              headers={"X-Bindery-User": "conformance-member", "X-Bindery-Role": "member"},
                              timeout=10)
    if resp.status == 200:
        raise Fail("setup succeeded for a member — it changes what every person's book is built from")
    if resp.status != 403:
        ctx.note(f"a member's setup was refused with {resp.status}; 403 is expected")
    after = _status(ctx, {"book": NO_SUCH_BOOK, "urls": [NONSENSE_URL], "title": "Conformance Base"})
    expect(after.json().get("registered") is False, "the refused setup registered the book anyway")


@check("supplement.setup-unknown-work", group="supplement", requires=_setting_up)
def supplement_setup_unknown_work(ctx: Ctx) -> None:
    """setup onto a work the plugin does not hold is a 404 with the error envelope."""
    resp = ctx.client.request("POST", "/bindery/v1/supplement/setup",
                              json_body={"book": NO_SUCH_BOOK, "work": "conformance-no-such-work",
                                         "urls": [NONSENSE_URL], "title": "Conformance Base", "values": {}},
                              headers={"X-Bindery-User": "conformance-admin", "X-Bindery-Role": "admin"},
                              timeout=10)
    expect_status(resp, 404)
    expect_error_body(resp, "setup onto an unknown work")
