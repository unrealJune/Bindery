"""The HTTP surface: the plugin protocol, nothing more.

The work itself is synchronous (`book.py`), so a download runs it on a worker thread and relays
its events onto the NDJSON stream. A client disconnect sets a flag the fetcher checks between
requests, which is how "disconnect means cancel" reaches that thread.
"""

from __future__ import annotations

import asyncio
import contextlib
import hmac
import json
import logging
import os
import threading
from typing import Any, AsyncIterator, Dict, List, Optional

from fastapi import Depends, FastAPI, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from pydantic import BaseModel, Field

from . import book
from .fetch import Cancelled, Fetcher, FetchError
from .jobs import JobStore
from .manifest import VERSION, build_manifest
from .shared import SharedError, is_unchanged

logging.basicConfig(
    level=os.environ.get("BINDERY_LOG_LEVEL", "INFO").upper(),
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)
log = logging.getLogger("bindery.readwise")

TOKEN = os.environ.get("BINDERY_PLUGIN_TOKEN") or None
jobs = JobStore()


@contextlib.asynccontextmanager
async def lifespan(app: FastAPI):
    if not TOKEN:
        log.warning("BINDERY_PLUGIN_TOKEN is unset: accepting unauthenticated requests. "
                    "This is for local development only.")
    jobs.sweep_orphans()
    reaper = asyncio.create_task(jobs.reap_forever())
    try:
        yield
    finally:
        reaper.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await reaper


app = FastAPI(title="Bindery plugin: Readwise shared links", version=VERSION, lifespan=lifespan,
              docs_url=None, redoc_url=None, openapi_url=None)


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


# ---------------------------------------------------------------- protocol endpoints


@app.get("/healthz")
async def healthz() -> dict:
    return {"status": "ok", "version": VERSION}


@app.get("/bindery/v1/manifest", dependencies=[Depends(require_token)])
async def manifest() -> dict:
    return build_manifest()


@app.post("/bindery/v1/download", dependencies=[Depends(require_token)])
async def download(body: DownloadRequest, request: Request) -> StreamingResponse:
    return StreamingResponse(
        run_download(body, request),
        media_type="application/x-ndjson",
        headers={"Cache-Control": "no-store", "X-Accel-Buffering": "no"},
    )


@app.api_route("/bindery/v1/artifacts/{job_id}/{artifact_id}", methods=["GET", "HEAD"],
               dependencies=[Depends(require_token)])
async def artifact(job_id: str, artifact_id: str):
    found = await jobs.artifact(job_id, artifact_id)
    if found is None or not os.path.exists(found.path):
        raise HTTPException(status_code=404, detail="unknown job or artifact")
    return FileResponse(found.path, media_type=found.content_type, filename=found.filename,
                        headers={"Cache-Control": "no-store"})


@app.delete("/bindery/v1/jobs/{job_id}", status_code=204, dependencies=[Depends(require_token)])
async def delete_job(job_id: str) -> Response:
    await jobs.discard(job_id)  # idempotent by contract: unknown is still 204
    return Response(status_code=204)


# ---------------------------------------------------------------- the download


def _event(payload: dict) -> bytes:
    return (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")


def _error(code: str, message: str, retryable: Optional[bool] = None) -> dict:
    if retryable is None:
        retryable = code in ("network", "rate_limited", "internal")
    return {"event": "result", "status": "error",
            "error": {"code": code, "message": message[:1000], "retryable": retryable}}


def _truthy(value: Any, default: bool = True) -> bool:
    if value is None or value == "":
        return default
    return str(value).strip().lower() in ("true", "1", "yes", "on")


async def run_download(body: DownloadRequest, request: Request) -> AsyncIterator[bytes]:
    job = await jobs.open(body.jobId)
    log.info("job %s: download %s", job.id, body.url)
    loop = asyncio.get_running_loop()
    queue: asyncio.Queue = asyncio.Queue()
    cancel = threading.Event()

    def emit(event: dict) -> None:
        loop.call_soon_threadsafe(queue.put_nowait, event)

    work = loop.run_in_executor(None, _download_sync, body, job, emit, cancel.is_set)
    relayed = 0
    try:
        while True:
            if work.done() and queue.empty():
                break
            try:
                event = await asyncio.wait_for(queue.get(), timeout=1.0)
            except asyncio.TimeoutError:
                if await request.is_disconnected():
                    raise asyncio.CancelledError()
                continue
            yield _event(event)
            relayed += 1
            if relayed % 25 == 0 and await request.is_disconnected():
                raise asyncio.CancelledError()
        yield _event(await work)
    except asyncio.CancelledError:
        log.info("job %s: cancelled by disconnect", job.id)
        cancel.set()
        await jobs.discard(job.id)
        raise
    except Exception as exc:  # never end the stream without a result
        log.exception("job %s: unhandled failure", job.id)
        cancel.set()
        yield _event(_error("internal", f"{type(exc).__name__}: {exc}"))


def _download_sync(body: DownloadRequest, job, emit, cancelled) -> dict:
    """Runs on a worker thread. Returns the terminal `result` event."""
    fetcher = Fetcher(cancelled=cancelled)
    out_dir = os.path.join(job.workdir, "out")
    try:
        emit({"event": "progress", "percent": 0, "message": "reading the shared page"})
        article = book.fetch_article(fetcher, body.url)
        if body.options.update and is_unchanged(article, body.options.knownUpdated):
            return {"event": "result", "status": "unchanged"}
        bound = book.bind(article, fetcher, out_dir, emit=emit,
                          embed_images=_truthy(body.config.get("embed_images")))
    except Cancelled:
        return _error("cancelled", "the job was cancelled", False)
    except SharedError as exc:
        return _error(exc.code, exc.message, False)
    except FetchError as exc:
        return _error(exc.code, exc.message, exc.retryable)

    artifacts = [jobs.add_artifact(job, "book", bound.path, filename=bound.filename, fmt="epub",
                                   content_type="application/epub+zip", kind="book", primary=True)]
    if bound.cover:
        data, media_type = bound.cover
        ext = book.IMAGE_TYPES[media_type]
        cover_path = os.path.join(out_dir, f"cover.{ext}")
        with open(cover_path, "wb") as handle:
            handle.write(data)
        artifacts.append(jobs.add_artifact(job, "cover", cover_path, filename=f"cover.{ext}", fmt=ext,
                                           content_type=media_type, kind="cover", primary=False))

    emit({"event": "progress", "percent": 100, "message": "done"})
    return {"event": "result", "status": "ok",
            "artifacts": [artifact.describe() for artifact in artifacts],
            "metadata": book.metadata(article)}
