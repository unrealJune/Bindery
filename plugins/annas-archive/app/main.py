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
from dataclasses import dataclass, field
from pathlib import Path

import aiohttp
from aiohttp import web

from . import archive
from .archive import ArchiveError
from .manifest import MANIFEST, NAME, RECORD

API = "/bindery/v1"
ARTIFACTS = ("book", "cover")
log = logging.getLogger(f"bindery.{NAME}")


def failure(code, message, status):
    return web.json_response({"error": ArchiveError(code, message).error}, status=status)


def logged(exc):
    """An error's code and upstream HTTP status, never its key, query, or URL."""
    if isinstance(exc, ArchiveError):
        return f"{exc.error['code']} (HTTP {exc.status or '-'})"
    return type(exc).__name__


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
    stem: Path
    work: asyncio.Task | None = None
    artifacts: dict = field(default_factory=dict)
    expires: float | None = None

    def file(self, artifact_id):
        return self.stem.with_suffix(f".{artifact_id}")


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
            web.get(API + "/artifacts/{job}/{artifact}", self.artifact),
            web.delete(API + "/jobs/{job}", self.delete),
        ])
        app.cleanup_ctx.append(self.lifecycle)
        return app

    async def lifecycle(self, app):
        if not self.token:
            log.warning("No BINDERY_PLUGIN_TOKEN; unauthenticated local development only.")
        self.root.mkdir(parents=True, exist_ok=True)
        for artifact_id in ARTIFACTS:
            for path in self.root.glob(f"*.{artifact_id}"):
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
            for artifact_id in ARTIFACTS:
                job.file(artifact_id).unlink(missing_ok=True)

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
            log.warning("Search failed: %s", logged(exc))
        except (aiohttp.ClientError, TimeoutError) as exc:
            error = ArchiveError("network", "Could not reach the archive mirror.").error
            log.warning("Search failed: network %s", logged(exc))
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
        job = self.jobs[job_id] = Job(self.root / uuid.uuid4().hex)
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
                job.work = asyncio.create_task(self.acquire(data, job, progress, emit))
                result = await job.work
            except asyncio.CancelledError:
                if asyncio.current_task().cancelling():
                    raise  # disconnect; handler_cancellation stops the upstream request too
                raise ArchiveError("cancelled", "The download was cancelled.")
            if result["status"] == "ok":
                job.artifacts = {artifact["id"]: artifact for artifact in result["artifacts"]}
                job.expires = time.monotonic() + 30 * 60
            await emit(result)
            await stream.write_eof()
            keep = bool(job.artifacts)
        except ArchiveError as exc:
            (log.info if exc.error["code"] == "cancelled" else log.warning)("Download failed: %s", logged(exc))
            await emit({"event": "result", "status": "error", "error": exc.error})
        finally:
            if not keep and self.jobs.get(job_id) is job:
                self.discard(job_id)
        return stream

    async def acquire(self, data, job, progress, emit):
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
                result = await archive.fetch_book(client, base, md5, key, job.file("book"), progress)
                await self.describe(client, base, md5, key, job, result, progress, emit)
                return result
        except (aiohttp.ClientError, TimeoutError) as exc:
            log.info("Archive connection failed: %s", type(exc).__name__)
            raise ArchiveError("network", "The archive file could not be retrieved.") from None
        except ArchiveError:
            raise
        except Exception as exc:
            # Exception text can include the key or a signed URL. Never return or log either.
            log.error("Archive download failed: %s", type(exc).__name__)
            raise ArchiveError("internal", "Could not process the archive file.") from None

    async def describe(self, client, base, md5, key, job, result, progress, emit):
        """Lay the archive record's title, authors, description, and cover over a fetched book.

        Best effort: the file is already verified, so a missing record or cover only leaves
        the book filed under its file name, and never fails or retries the download.
        """
        async def skipped(what, exc):
            log.warning("Archive %s unavailable: %s", what, logged(exc))
            await emit({"event": "log", "level": "warn", "message": f"Filed without the archive's {what}."})

        await progress("Reading archive record")
        try:
            async with asyncio.timeout(30):
                metadata, cover = await archive.record(client, base, md5, key)
        except (ArchiveError, aiohttp.ClientError, TimeoutError, ValueError) as exc:
            return await skipped("title, authors, and cover", exc)
        result["metadata"].update(metadata)
        if not cover:
            return
        await progress("Fetching cover")
        try:
            async with asyncio.timeout(30):
                result["artifacts"].append(await archive.fetch_cover(client, cover, job.file("cover")))
        except (ArchiveError, aiohttp.ClientError, TimeoutError, OSError, ValueError) as exc:
            job.file("cover").unlink(missing_ok=True)
            await skipped("cover", exc)

    async def artifact(self, request):
        job = self.jobs.get(request.match_info["job"])
        artifact = job.artifacts.get(request.match_info["artifact"]) if job else None
        if not artifact:
            raise web.HTTPNotFound()
        return web.FileResponse(job.file(artifact["id"]), headers={"Content-Type": artifact["contentType"],
                                                                   "Cache-Control": "no-store"})

    async def delete(self, request):
        self.discard(request.match_info["job"])
        return web.Response(status=204)


if __name__ == "__main__":
    logging.basicConfig(
        level=os.environ.get("BINDERY_LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )
    plugin = Plugin(os.getenv("BINDERY_PLUGIN_WORKDIR") or tempfile.gettempdir(),
                    os.getenv("BINDERY_PLUGIN_TOKEN", ""))
    web.run_app(plugin.app(), host="0.0.0.0", port=int(os.getenv("BINDERY_PLUGIN_PORT", "8080")),
                handler_cancellation=True, access_log=None)
