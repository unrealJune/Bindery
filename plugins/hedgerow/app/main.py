"""Hedgerow's HTTP surface: the plugin protocol as a supplement, plus a sandboxed UI.

Hedgerow downloads nothing. It is a *supplement* (PLUGIN-PROTOCOL.md §3.9): Bindery fetches
the serial through whichever plugin reads its site, uploads that plugin's EPUB here, and
Hedgerow merges in whatever the Discord bot has ingested for the same work, returning one
ordered book. The bot, the store, and the merge logic each live in their own module; this
file is the plumbing that connects them to HTTP.
"""

from __future__ import annotations

import asyncio
import contextlib
import hmac
import json
import logging
import os
from typing import Any, AsyncIterator, Dict, List, Optional

from fastapi import Depends, FastAPI, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from pydantic import BaseModel, Field

from . import merge, notify, supplement, ui, urls
from .discord_bot import BotManager, _split_channels
from .jobs import JobStore
from .manifest import ADMIN_ACTIONS, VERSION, build_manifest, is_admin_path
from .store import Store

logging.basicConfig(
    level=os.environ.get("BINDERY_LOG_LEVEL", "INFO").upper(),
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)
log = logging.getLogger("bindery.hedgerow")

TOKEN = os.environ.get("BINDERY_PLUGIN_TOKEN") or None
# The largest base accepted for supplementing (protocol §3.9 lets a plugin set its own cap).
MAX_BASE_BYTES = int(os.environ.get("HEDGEROW_MAX_BASE_BYTES", str(256 * 1024 * 1024)))

STATIC_DIR = os.path.join(os.path.dirname(__file__), "static")

store = Store()
jobs = JobStore()
notifier = notify.Notifier(store)
bot = BotManager(store, notifier)


# ---------------------------------------------------------------- app


@contextlib.asynccontextmanager
async def lifespan(app: FastAPI):
    if not TOKEN:
        log.warning("BINDERY_PLUGIN_TOKEN is unset: accepting unauthenticated requests. "
                    "This is for local development only.")
    jobs.sweep_orphans()  # per-job scratch only; durable data/ is never swept

    # Before anything can ingest: a parser change moves chapter keys, and the stored ones
    # have to move with it or every chapter is re-ingested as a duplicate.
    rewritten = store.reindex_chapters(merge.chapter_key, merge.parse_number,
                                       version=merge.KEY_VERSION)
    if rewritten:
        log.info("reindexed %d chapter(s) onto parser keys v%s", rewritten, merge.KEY_VERSION)

    await bot.start_from_persisted()  # revives a previously configured bot; a no-op without one
    reaper = asyncio.create_task(jobs.reap_forever())
    try:
        yield
    finally:
        reaper.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await reaper
        await bot.stop()


app = FastAPI(
    title="Bindery plugin: Hedgerow",
    version=VERSION,
    lifespan=lifespan,
    docs_url=None,
    redoc_url=None,
    openapi_url=None,
)


@app.middleware("http")
async def learn_notify_endpoint(request: Request, call_next):
    """Pick up the change-notification endpoint Bindery advertises (protocol 3.7).

    Read from every request because the bot needs it at a moment when no request is in
    flight, and because a host restart mints a fresh token — re-reading is what keeps the
    plugin current without any handshake. Absent headers mean the host accepts no
    notifications, which is simply the pre-3.7 behaviour and needs no handling.
    """
    with contextlib.suppress(Exception):
        notifier.remember(request.headers.get("x-bindery-notify"),
                          request.headers.get("x-bindery-notify-token"))
    return await call_next(request)


def error_body(code: str, message: str, retryable: bool = False) -> dict:
    return {"error": {"code": code, "message": message, "retryable": retryable}}


@app.exception_handler(RequestValidationError)
async def on_validation_error(_: Request, exc: RequestValidationError) -> JSONResponse:
    detail = "; ".join(
        f"{'.'.join(str(part) for part in err.get('loc', [])[1:])}: {err.get('msg')}"
        for err in exc.errors()
    )
    return JSONResponse(status_code=422, content=error_body("internal", detail or "invalid request body"))


@app.exception_handler(HTTPException)
async def on_http_error(_: Request, exc: HTTPException) -> Response:
    if exc.status_code == 204:
        return Response(status_code=204)
    code = {401: "auth_required", 404: "not_found", 429: "rate_limited"}.get(exc.status_code, "internal")
    return JSONResponse(status_code=exc.status_code, content=error_body(code, str(exc.detail)))


async def require_token(request: Request) -> None:
    """Bearer check on /bindery/v1 only. /healthz stays open for liveness probes."""
    if not TOKEN:
        return
    header = request.headers.get("authorization", "")
    prefix = "Bearer "
    if not header.startswith(prefix) or not hmac.compare_digest(header[len(prefix):], TOKEN):
        raise HTTPException(status_code=401, detail="missing or invalid bearer token")


# ---------------------------------------------------------------- models


class DownloadOptions(BaseModel):
    update: bool = False
    knownSourceId: Optional[str] = None
    knownUpdated: Optional[str] = None
    formats: List[str] = Field(default_factory=list)


class DownloadRequest(BaseModel):
    jobId: str = Field(min_length=1)
    url: str = Field(min_length=1)
    config: Dict[str, Any] = Field(default_factory=dict)
    options: DownloadOptions = Field(default_factory=DownloadOptions)


class SupplementBase(BaseModel):
    filename: str = ""
    format: str = "epub"
    bytes: Optional[int] = None
    sha256: Optional[str] = None


class SupplementRequest(BaseModel):
    jobId: str = Field(min_length=1)
    url: str = Field(min_length=1)
    config: Dict[str, Any] = Field(default_factory=dict)
    options: DownloadOptions = Field(default_factory=DownloadOptions)
    primary: str = ""
    base: SupplementBase = Field(default_factory=SupplementBase)
    metadata: Dict[str, Any] = Field(default_factory=dict)


class ActionRequest(BaseModel):
    action: Optional[str] = None
    input: Dict[str, Any] = Field(default_factory=dict)
    config: Dict[str, Any] = Field(default_factory=dict)


# ---------------------------------------------------------------- protocol endpoints


@app.get("/healthz")
async def healthz() -> dict:
    # Cheap and network-free by contract: report liveness and the bot's last-known state.
    return {"status": "ok", "version": VERSION, "discord": bot.status()["status"]}


@app.get("/bindery/v1/manifest", dependencies=[Depends(require_token)])
async def manifest() -> dict:
    return build_manifest()


@app.post("/bindery/v1/download", dependencies=[Depends(require_token)])
async def download(body: DownloadRequest) -> StreamingResponse:
    """Required by the protocol, and never routed here: Hedgerow claims no downloads.

    Reached only if someone picks Hedgerow by hand as a book's downloader. Say so plainly,
    and point at what does fetch the serial.
    """
    async def stream() -> AsyncIterator[bytes]:
        yield _event({"event": "result", "status": "error", "error": {
            "code": "unsupported_url",
            "message": "Hedgerow does not download books; it adds Discord chapters to a book "
                       "another plugin fetched. Download the serial through the plugin that "
                       "reads its site (WordPress serials for hungryshedgerow.net).",
            "retryable": False}})

    return StreamingResponse(stream(), media_type="application/x-ndjson",
                             headers={"Cache-Control": "no-store"})


@app.put("/bindery/v1/supplement/{job_id}/base", status_code=204, dependencies=[Depends(require_token)])
async def supplement_base(job_id: str, request: Request) -> Response:
    """Protocol §3.9: the primary's book, uploaded raw. Capped while reading, not by trust."""
    try:
        job = await jobs.open(job_id)
    except ValueError:
        raise HTTPException(status_code=404, detail="unusable job id")
    path = os.path.join(job.workdir, "in", "base.epub")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    total = 0
    with open(path, "wb") as handle:
        async for chunk in request.stream():
            total += len(chunk)
            if total > MAX_BASE_BYTES:
                handle.close()
                os.unlink(path)
                return JSONResponse(status_code=413, content=error_body(
                    "internal", f"base is larger than {MAX_BASE_BYTES} bytes"))
            handle.write(chunk)
    with open(path, "rb") as handle:
        if handle.read(2) != b"PK":
            os.unlink(path)
            return JSONResponse(status_code=415, content=error_body("internal", "base is not an EPUB"))
    return Response(status_code=204)


@app.post("/bindery/v1/supplement", dependencies=[Depends(require_token)])
async def supplement_book(body: SupplementRequest, request: Request) -> Response:
    job = await jobs.get(body.jobId)
    base = os.path.join(job.workdir, "in", "base.epub") if job else None
    if base is None or not os.path.exists(base):
        return JSONResponse(status_code=409, content=error_body("internal", "no base was uploaded for this job"))
    await _apply_bot_config(body.config)
    return StreamingResponse(
        run_supplement(body, job, base, request),
        media_type="application/x-ndjson",
        headers={"Cache-Control": "no-store", "X-Accel-Buffering": "no"},
    )


@app.api_route("/bindery/v1/artifacts/{job_id}/{artifact_id}", methods=["GET", "HEAD"],
               dependencies=[Depends(require_token)])
async def artifact(job_id: str, artifact_id: str):
    found = await jobs.artifact(job_id, artifact_id)
    if found is None or not os.path.exists(found.path):
        raise HTTPException(status_code=404, detail="unknown job or artifact")
    return FileResponse(
        found.path,
        media_type=found.content_type,
        filename=found.filename,
        headers={"Cache-Control": "no-store"},
    )


@app.delete("/bindery/v1/jobs/{job_id}", status_code=204, dependencies=[Depends(require_token)])
async def delete_job(job_id: str) -> Response:
    await jobs.discard(job_id)  # idempotent by contract: unknown is still 204
    return Response(status_code=204)


@app.post("/bindery/v1/actions/{action}", dependencies=[Depends(require_token)])
async def run_action(action: str, body: ActionRequest, request: Request) -> dict:
    if action == "search":
        query = str(body.input.get("q") or "").strip()
        if not query:
            raise HTTPException(status_code=422, detail="q is required")
        return _search(query)
    if action in ADMIN_ACTIONS and not _is_admin(request):
        return {"status": "error",
                "error": {"code": "internal", "message": "only an admin can run this action",
                          "retryable": False}}
    await _apply_bot_config(body.config)
    if action == "link":
        return _link(body)
    if action == "forget":
        return _forget(body)
    raise HTTPException(status_code=404, detail=f"no action named {action!r}")


# ---------------------------------------------------------------- the supplement


def _event(payload: dict) -> bytes:
    return (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")


async def run_supplement(body: SupplementRequest, job, base: str, request: Request) -> AsyncIterator[bytes]:
    log.info("job %s: supplement %s (base from %s)", job.id, body.url, body.primary or "unknown")
    try:
        yield _event({"event": "progress", "percent": 10, "message": "reconciling chapters"})
        out_path = os.path.join(job.workdir, "out", "merged.epub")
        # The merge is synchronous SQLite and zip work; off the event loop so the bot and the
        # UI stay responsive while a long serial is rebuilt.
        result = await asyncio.to_thread(
            supplement.apply, store, base, out_path, url=body.url, metadata=body.metadata)

        if await request.is_disconnected():
            raise asyncio.CancelledError()

        if result is None:
            yield _event({"event": "log", "level": "info",
                          "message": "not a work Hedgerow tracks — bind a Discord channel to it, "
                                     "or link its URL to a work with the 'link' action"})
            yield _event({"event": "result", "status": "unchanged"})
            return

        for ingest in result.ingests:
            yield _event({"event": "log", "level": "info",
                          "message": supplement.describe_ingest(ingest)})
        yield _event({"event": "log", "level": "info",
                      "message": f"{result.new_chapters} new chapter(s) from the base, "
                                 f"{result.discord_chapters} from Discord, "
                                 f"{result.total_chapters} in the merged book"})
        artifact = jobs.add_artifact(
            job, "book", out_path,
            filename=_filename(result.work.title),
            fmt="epub",
            content_type="application/epub+zip",
            kind="book",
            primary=True,
        )
        # Reported once the book is on its way back; a run that fails before here leaves them
        # for the next one to say.
        store.mark_ingests_reported([ingest.id for ingest in result.ingests])
        yield _event({"event": "progress", "percent": 100, "message": "done"})
        yield _event({"event": "result", "status": "ok",
                      "artifacts": [artifact.describe()],
                      "metadata": {"title": result.work.title or body.metadata.get("title") or "Untitled",
                                   "chapters": result.total_chapters}})
    except asyncio.CancelledError:
        log.info("job %s: cancelled by disconnect", job.id)
        await jobs.discard(job.id)
        raise
    except Exception as exc:  # never end the stream without a result
        log.exception("job %s: unhandled failure", job.id)
        yield _event({"event": "result", "status": "error",
                      "error": {"code": "internal", "message": f"{type(exc).__name__}: {exc}",
                                "retryable": True}})


def _filename(title: str) -> str:
    return f"{(title or 'serial').strip()}.epub"


# ---------------------------------------------------------------- actions


def _search(query: str) -> dict:
    items = []
    for work in store.list_works(query):
        count = len(store.list_chapters(work.id))
        url = work.bindery_url or work.hedgerow_url or work.source_url
        if count and url:
            items.append({
                "title": work.title or f"Work {work.id}",
                "subtitle": f"{count} chapter(s) ingested",
                "url": url,
            })
    return {"status": "ok", "output": {"kind": "list", "items": items}}


def _link(body: ActionRequest) -> dict:
    """Tie a further URL to a tracked work, so a book fetched from it is supplemented.

    The manual half of recognising a work. Hedgerow matches a handed-over book by URL alone,
    so a serial bound in Discord by its Royal Road URL and fetched from the author's mirror
    is two strangers until someone says they are one. A URL already naming another work is
    refused rather than moved: that would merge two works' chapters behind someone's back.
    """
    work_url = str(body.input.get("work") or "").strip()
    alias = str(body.input.get("url") or "").strip()
    if not work_url or not alias:
        return _action_error("not_found", "both the tracked work's URL and the URL to link are required")
    work = store.find_work_by_urls([work_url])
    if work is None:
        return _action_error("not_found", "no tracked work has that URL — bind it in Discord first")
    owner = store.find_work_by_urls([alias])
    if owner is not None and owner.id != work.id:
        return _action_error("internal", f"that URL already belongs to '{owner.title}'; forget one of them first")
    added = store.add_urls(work.id, [alias])
    title = work.title or f"Work {work.id}"
    message = (f"Linked {urls.normalize(alias)} to '{title}'. Download it, or refresh the book, to "
               "merge the Discord chapters in." if added else f"That URL already names '{title}'.")
    return {"status": "ok", "output": {"kind": "message", "level": "info", "message": message}}


def _action_error(code: str, message: str) -> dict:
    return {"status": "error", "error": {"code": code, "message": message, "retryable": False}}


def _forget(body: ActionRequest) -> dict:
    """Stop tracking a work: its chapters and any bound channel go with it.

    Deliberately does not touch Bindery. A book already filed in the library is the
    library's, and a plugin reaching back into it would be exactly the coupling the
    protocol exists to prevent — re-filing the URL afterwards starts the work from scratch.
    """
    url = str(body.input.get("url") or "").strip()
    work = _find_work(url)
    if work is None:
        return {"status": "error",
                "error": {"code": "not_found",
                          "message": "no tracked work has that URL",
                          "retryable": False}}
    chapters = len(store.list_chapters(work.id))
    title = work.title or f"Work {work.id}"
    store.delete_work(work.id)
    return {"status": "ok", "output": {
        "kind": "message", "level": "info",
        "message": f"Forgot '{title}' and its {chapters} ingested chapter(s). "
                   "Anything already filed in the library is untouched."}}


def _find_work(url: str):
    """The tracked work a URL names, without creating one."""
    return store.find_work_by_urls([url]) if url else None


async def _apply_bot_config(config: Dict[str, Any]) -> None:
    """Let host-stored config drive the always-on bot. Absent keys leave the bot untouched."""
    if "discord_token" not in config and "discord_channels" not in config:
        return
    token = config.get("discord_token")
    channels = _split_channels(str(config.get("discord_channels") or ""))
    with contextlib.suppress(Exception):
        await bot.apply_config(token, channels)


# ---------------------------------------------------------------- UI (sandboxed)


# Explicit routes are registered before the catch-all so they win the match. The chapters
# feed needs the ?work= query string, which a path catch-all would not expose cleanly.
@app.get("/bindery/v1/ui/api/state", dependencies=[Depends(require_token)])
async def ui_state(request: Request) -> Response:
    return _json(_ui_state(_is_admin(request)))


@app.get("/bindery/v1/ui/api/chapters", dependencies=[Depends(require_token)])
async def ui_chapters(work: Optional[int] = None) -> Response:
    return _json(_ui_chapters(work))


@app.get("/bindery/v1/ui/{path:path}", dependencies=[Depends(require_token)])
async def ui_get(path: str, request: Request) -> Response:
    route = path.strip("/")
    if _refused(route, request):
        return _document(ui.admin_only(), status=403)
    if route in ("", "sources"):
        return _document(ui.shell())
    if route == "app.js":
        return _static("app.js", "text/javascript; charset=utf-8")
    if route == "style.css":
        return _static("style.css", "text/css; charset=utf-8")
    raise HTTPException(status_code=404, detail="no such UI route")


@app.post("/bindery/v1/ui/{path:path}", dependencies=[Depends(require_token)])
async def ui_post(path: str, request: Request) -> Response:
    route = path.strip("/")
    if _refused(route, request):
        raise HTTPException(status_code=403, detail="only an admin can change this")
    payload = await _body_json(request)
    if route == "api/order":
        store.set_manual_order(int(payload["work"]), [int(i) for i in payload.get("order", [])])
        return _json({"ok": True})
    if route == "api/pin":
        number = payload.get("number")
        store.set_pin(int(payload["work"]), int(payload["chapter"]),
                      None if number is None else float(number))
        return _json({"ok": True})
    if route == "api/refresh":
        return _json(await _refresh(int(payload["work"])))
    if route == "api/reset":
        store.clear_overrides(int(payload["work"]))
        return _json({"ok": True})
    if route == "api/work/delete":
        return _json({"ok": store.delete_work(int(payload["work"]))})
    if route == "api/binding/delete":
        return _json({"ok": store.unbind_channel(str(payload["channel"]))})
    if route == "api/chapter/delete":
        return _json({"ok": store.delete_chapter(int(payload["work"]), int(payload["chapter"]))})
    raise HTTPException(status_code=404, detail="no such UI route")


async def _refresh(work_id: int) -> dict:
    """Ask Bindery to update the book this work supplements, now (protocol 3.7).

    The same hint the bot sends when a Discord EPUB lands, minus the debounce, for when that
    one never arrived or Bindery turned it down. Bindery still decides: it rate-limits, and
    it only refreshes a book Hedgerow has already supplemented. Its answer goes back to the
    person verbatim, because "why didn't my chapter show up" is exactly what they're asking.
    """
    work = store.get_work(work_id)
    if work is None:
        return {"ok": False, "message": "no such work"}
    outcome = await asyncio.to_thread(
        notifier.send_now, notify.target_url(work), "update requested from Hedgerow")
    return {"ok": outcome.accepted, "message": outcome.message}


def _last_notify(work) -> Optional[dict]:
    outcome = notifier.last(notify.target_url(work) or "")
    if outcome is None:
        return None
    return {"accepted": outcome.accepted, "message": outcome.message, "at": outcome.at}


def _ui_state(is_admin: bool) -> dict:
    works = [{
        "id": w.id, "title": w.title, "author": w.author,
        "source_url": w.source_url, "hedgerow_url": w.hedgerow_url,
        "bindery_url": w.bindery_url, "urls": store.work_urls(w.id),
        "chapters": len(store.list_chapters(w.id)),
        # Whether Bindery has filed this work with Hedgerow's chapters yet: until it has,
        # it knows no book to refresh and an update request is turned down.
        "filed": bool(w.bindery_url),
        "lastNotify": _last_notify(w),
    } for w in store.list_works()]
    if not is_admin:
        # The bot and its channels are the admin's configuration, not the reader's business.
        return {"works": works, "canEdit": False}
    return {"works": works, "bot": bot.status(), "bindings": store.bindings(), "canEdit": True}


def _is_admin(request: Request) -> bool:
    # Absent means nobody is acting, which is never an admin (PLUGIN-PROTOCOL.md §2.3).
    return (request.headers.get("x-bindery-role") or "").strip().lower() == "admin"


def _refused(route: str, request: Request) -> bool:
    """An admin path (the manifest's own list) asked for by anyone but an admin."""
    return is_admin_path(route) and not _is_admin(request)


def _ui_chapters(work_id: Optional[int]) -> dict:
    if work_id is None:
        return {"chapters": []}
    ordered = merge.order_chapters(store.list_chapters(work_id))
    chapters = [{
        "id": c.id,
        "title": c.title,
        "source": c.source,
        "number": merge.effective_number(c),
        "pinned": c.pinned_number,
    } for c in ordered]
    return {"work": work_id, "chapters": chapters}


async def _body_json(request: Request) -> dict:
    raw = await request.body()
    if not raw:
        return {}
    try:
        parsed = json.loads(raw.decode("utf-8"))
        return parsed if isinstance(parsed, dict) else {}
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise HTTPException(status_code=400, detail="expected a JSON object body")


def _document(html: str, status: int = 200) -> Response:
    return Response(content=html, status_code=status, media_type="text/html; charset=utf-8",
                    headers={"Cache-Control": "no-store"})


def _static(name: str, content_type: str) -> Response:
    path = os.path.join(STATIC_DIR, name)
    if not os.path.exists(path):
        raise HTTPException(status_code=404, detail="missing asset")
    with open(path, "r", encoding="utf-8") as handle:
        return Response(content=handle.read(), media_type=content_type,
                        headers={"Cache-Control": "no-store"})


def _json(payload: dict) -> Response:
    return JSONResponse(content=payload, headers={"Cache-Control": "no-store"})
