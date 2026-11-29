"""Bindery v1 HTTP service. One process owns the running jobs and their scratch files."""

import asyncio
import contextlib
import hmac
import json
import logging
import os
import tempfile
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

import aiohttp
from aiohttp import web

from . import archive
from .archive import ArchiveError
from .manifest import MANIFEST, NAME, RECORD

API = "/bindery/v1"
log = logging.getLogger(NAME)


def failure(code, message, status):
    return web.json_response({"error": ArchiveError(code, message).error}, status=status)


async def body(request, *strings):
    try:
        data = await request.json()
    except (ValueError, UnicodeError):
        raise web.HTTPBadRequest()
    if not isinstance(data, dict) or not all(isinstance(data.get(k), str) and data[k] for k in strings):
        raise web.HTTPBadRequest()
    for k in ("input", "options", "config"):
        if k in data and not isinstance(data[k], dict):
            raise web.HTTPBadRequest()
    if any(not isinstance(v, str) for v in data.get("config", {}).values()):
        raise web.HTTPBadRequest()
    return data


@dataclass
class Job:
    path: Path
    work: asyncio.Task | None = None
    artifact: dict | None = None
    expires: float | None = None


class Plugin:
    def __init__(self, workdir, token):
        self.root = Path(workdir) / "annas-archive-jobs"
        self.token = token.encode()
        self.jobs: dict[str, Job] = {}

    @web.middleware
    async def protocol(self, request, handler):
        if self.token and request.path.startswith(API + "/") and not hmac.compare_digest(
                request.headers.get("Authorization", "").encode(), b"Bearer " + self.token):
            return failure("auth_required", "Missing or invalid bearer token.", 401)
        try:
            return await handler(request)
        except web.HTTPException as exc:
            code = "not_found" if exc.status == 404 else "internal"
            return failure(code, exc.reason, exc.status)

    def app(self):
        app = web.Application(middlewares=[self.protocol])
        app.add_routes([
            web.get("/healthz", self.health),
            web.get(API + "/manifest", self.manifest),
            web.post(API + "/probe", self.probe),
            web.post(API + "/actions/search", self.search),
            web.post(API + "/download", self.download),
            web.get(API + "/artifacts/{job}/book", self.artifact),
            web.delete(API + "/jobs/{job}", self.delete),
        ])
        app.cleanup_ctx.append(self.lifecycle)
        return app

    async def lifecycle(self, app):
        if not self.token:
            log.warning("No BINDERY_PLUGIN_TOKEN; unauthenticated local development only.")
        self.root.mkdir(parents=True, exist_ok=True)
        for path in self.root.glob("*.book"):
            path.unlink()
        reaper = asyncio.create_task(self.reap())
        try:
            yield
        finally:
            reaper.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await reaper
            for job_id in list(self.jobs):
                self.discard(job_id)

    async def reap(self):
        while True:
            await asyncio.sleep(60)
            for job_id, job in list(self.jobs.items()):
                if job.expires is not None and job.expires <= time.monotonic():
                    self.discard(job_id)

    def discard(self, job_id):
        if job := self.jobs.pop(job_id, None):
            if job.work and not job.work.done():
                job.work.cancel()
            job.path.unlink(missing_ok=True)

    async def health(self, request):
        return web.json_response({"status": "ok"})

    async def manifest(self, request):
        return web.json_response(MANIFEST)

    async def probe(self, request):
        data = await body(request, "url")
        return web.json_response({"supported": bool(RECORD.fullmatch(data["url"]))})

    async def search(self, request):
        data = await body(request)
        query = data.get("input", {}).get("q")
        if not isinstance(query, str) or not 1 <= len(query.strip()) <= 500:
            raise web.HTTPBadRequest(reason="Enter a search term of 1 to 500 characters.")
        try:
            async with asyncio.timeout(25), archive.session() as client:
                items = await archive.search(client, data.get("config", {}), query.strip())
            return web.json_response({"status": "ok", "output": {"kind": "list", "items": items}})
        except ArchiveError as exc:
            error = exc.error
        except (aiohttp.ClientError, TimeoutError):
            error = ArchiveError("network", "Could not reach the archive mirror.").error
        return web.json_response({"status": "error", "error": error})

    async def download(self, request):
        data = await body(request, "url", "jobId")
        job_id = data["jobId"]
        try:
            uuid.UUID(job_id)
        except ValueError:
            raise web.HTTPBadRequest(reason="jobId must be a UUID.")
        if job_id in self.jobs:
            raise web.HTTPConflict(reason="This job already exists.")
        job = self.jobs[job_id] = Job(self.root / f"{uuid.uuid4().hex}.book")
        stream = web.StreamResponse(headers={"Content-Type": "application/x-ndjson", "Cache-Control": "no-store"})

        async def emit(event):
            await stream.write((json.dumps(event) + "\n").encode())

        async def progress(message):
            await emit({"event": "progress", "message": message})

        keep = False
        try:
            await stream.prepare(request)
            await progress("Checking archive record")
            try:
                if self.jobs.get(job_id) is not job:
                    raise ArchiveError("cancelled", "The download was cancelled.")
                job.work = asyncio.create_task(self.acquire(data, job, progress))
                result = await job.work
            except asyncio.CancelledError:
                if asyncio.current_task().cancelling():
                    raise  # disconnect; handler_cancellation stops the upstream request too
                raise ArchiveError("cancelled", "The download was cancelled.")
            if result["status"] == "ok":
                job.artifact = result["artifacts"][0]
                job.expires = time.monotonic() + 30 * 60
            await emit(result)
            await stream.write_eof()
            keep = job.artifact is not None
        except ArchiveError as exc:
            await emit({"event": "result", "status": "error", "error": exc.error})
        finally:
            if not keep and self.jobs.get(job_id) is job:
                self.discard(job_id)
        return stream

    async def acquire(self, data, job, progress):
        match = RECORD.fullmatch(data["url"])
        if not match:
            raise ArchiveError("unsupported_url", "Paste an Anna's Archive /md5/ record URL.")
        md5 = match[1].lower()
        options = data.get("options", {})
        if (options.get("update") is True and options.get("knownUpdated")
                and options.get("knownSourceId") == f"{NAME}:{md5}"):
            return {"event": "result", "status": "unchanged"}
        config = data.get("config", {})
        base = archive.origin(config)
        if not (key := config.get("api_key", "").strip()):
            raise ArchiveError("auth_required", "Set your Anna's Archive member key under Settings to download.")
        try:
            async with archive.session() as client:
                return await archive.fetch_book(client, base, md5, key, job.path, progress)
        except (aiohttp.ClientError, TimeoutError):
            raise ArchiveError("network", "The archive file could not be retrieved.") from None
        except ArchiveError:
            raise
        except Exception as exc:
            # Exception text can include the key or a signed URL. Never return or log either.
            log.error("Archive download failed: %s", type(exc).__name__)
            raise ArchiveError("internal", "Could not process the archive file.") from None

    async def artifact(self, request):
        job = self.jobs.get(request.match_info["job"])
        if not job or not job.artifact:
            raise web.HTTPNotFound()
        return web.FileResponse(job.path, headers={"Content-Type": job.artifact["contentType"],
                                                   "Cache-Control": "no-store"})

    async def delete(self, request):
        self.discard(request.match_info["job"])
        return web.Response(status=204)


if __name__ == "__main__":
    plugin = Plugin(os.getenv("BINDERY_PLUGIN_WORKDIR") or tempfile.gettempdir(),
                    os.getenv("BINDERY_PLUGIN_TOKEN", ""))
    web.run_app(plugin.app(), host="0.0.0.0", port=int(os.getenv("BINDERY_PLUGIN_PORT", "8080")),
                handler_cancellation=True, access_log=None)
