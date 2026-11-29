import asyncio
import hashlib
import io
import json
import socket
import sys
import tempfile
import unittest
import uuid
import zipfile
from pathlib import Path
from unittest.mock import patch

from aiohttp import ClientSession, DummyCookieJar, web
from aiohttp.test_utils import TestClient, TestServer
from app import archive
from app.main import API, Plugin
from app.manifest import MIRRORS, RECORD

BASE = "https://" + MIRRORS[0]
KEY = "fictional-test-key"
PDF = b"%PDF-1.4\n% Bindery test fixture\n%%EOF\n"
MD5 = hashlib.md5(PDF).hexdigest()
RECORD_URL = f"{BASE}/md5/{MD5}"
SUITE = Path(__file__).resolve().parents[3] / "tests/conformance/run.py"


class Routing(unittest.TestCase):
    def test_only_exact_record_urls(self):
        self.assertTrue(RECORD.fullmatch(f"http://www.annas-archive.org/md5/{MD5.upper()}/?lang=en"))
        for url in (RECORD_URL + "0", RECORD_URL + "/download", BASE + "/search?q=x",
                    f"{BASE}.example/md5/{MD5}", f"{BASE}@example.net/md5/{MD5}", "file:///md5/" + MD5):
            with self.subTest(url=url):
                self.assertIsNone(RECORD.fullmatch(url))

    def test_cdn_connections_cannot_target_internal_services(self):
        for address in ("127.0.0.1", "169.254.169.254", "10.1.2.3", "::1", "::ffff:127.0.0.1"):
            with self.subTest(address=address), self.assertRaises(OSError):
                archive.public_socket((socket.AF_INET, socket.SOCK_STREAM, 0, "", (address, 443)))


class PluginTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        # Map only these two destinations onto a loopback HTTP fixture. No test URLs,
        # credentials, or switches to disable TLS/address checks in the shipped service.
        self.requests = []
        self.api_data = {"download_url": "https://cdn.example/book?signature=temporary"}
        self.api_status = 200
        self.file = PDF
        self.html = f"""
        <div class="flex pt-3">
          <a href="/md5/{MD5}"><img src="cover"></a>
          <div class="text-gray-500">irrelevant/source/path</div>
          <a class="js-vim-focus" href="/md5/{MD5}">A &amp; B</a>
          <a href="/search"><span class="icon-[mdi--user-edit]"></span>A. Reader</a>
          <div class="font-semibold text-sm">English [en] · PDF · 1MB · 1900</div>
        </div><a href="/md5/{MD5}">duplicate</a><a href="/md5/bad">bad</a>"""
        self.block_file = False
        self.started, self.stopped = asyncio.Event(), asyncio.Event()
        upstream = web.Application()
        upstream.router.add_route("*", "/{path:.*}", self.respond)
        server = TestServer(upstream)
        await server.start_server()
        self.addAsyncCleanup(server.close)

        async def loopback(req, handler):
            if req.url.host not in (MIRRORS[0], "cdn.example"):
                raise AssertionError(f"Unexpected destination {req.url.host}")
            self.requests.append((req.url.host, req.url.path, dict(req.url.query), dict(req.headers)))
            req.url = server.make_url(req.url.raw_path_qs)
            return await handler(req)

        def client():
            return ClientSession(middlewares=[loopback], cookie_jar=DummyCookieJar())

        self.enterContext(patch.object(archive, "session", client))
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.plugin = Plugin(tmp, "host-token")
        self.host = TestClient(TestServer(self.plugin.app()), headers={"Authorization": "Bearer host-token"})
        await self.host.start_server()
        self.addAsyncCleanup(self.host.close)

    async def respond(self, req):
        if req.path == "/account/":
            self.assertEqual((await req.post()).get("key"), KEY)
            resp = web.Response(status=302)
            resp.set_cookie("aa_account_id2", "test-session")
            return resp
        if req.path == "/search":
            self.assertEqual(req.query.getall("ext"), ["epub", "pdf"])
            return web.Response(text=self.html)
        if req.path == "/dyn/api/fast_download.json":
            self.assertEqual(req.query.get("key"), KEY)
            return web.json_response(self.api_data, status=self.api_status)
        if req.path == "/book":
            if self.block_file:
                resp = web.StreamResponse()
                await resp.prepare(req)
                await resp.write(b"%PDF-")
                self.started.set()
                try:
                    await asyncio.Future()
                finally:
                    self.stopped.set()
            return web.Response(body=self.file, headers={"Content-Disposition": 'attachment; filename="A & B.pdf"'})
        raise web.HTTPNotFound()

    async def download(self, *, url=RECORD_URL, key=KEY, **options):
        job_id = str(uuid.uuid4())
        resp = await self.host.post(API + "/download", json={
            "jobId": job_id, "url": url, "config": {"api_key": key}, "options": options})
        events = [json.loads(line) for line in (await resp.text()).splitlines()]
        self.assertEqual([e["event"] for e in events].count("result"), 1)
        self.assertEqual(events[-1]["event"], "result")
        return job_id, events[-1]

    async def test_signed_search_to_intake_artifact_and_cleanup(self):
        resp = await self.host.post(API + "/actions/search", json={
            "input": {"q": "A & B"}, "config": {"api_key": KEY}})
        item, = (await resp.json())["output"]["items"]
        self.assertEqual(item, {"url": RECORD_URL, "title": "A & B", "subtitle": "A. Reader · English [en] · PDF · 1MB"})
        self.assertEqual(self.requests[-1][2]["q"], "A & B")
        self.assertIn("aa_account_id2", self.requests[-1][3]["Cookie"])
        self.assertEqual([r[1] for r in self.requests], ["/account/", "/search"])
        self.assertTrue((await (await self.host.post(API + "/probe", json={"url": item["url"]})).json())["supported"])
        job_id, result = await self.download(url=item["url"].replace(MIRRORS[0], "annas-archive.org"))
        self.assertEqual(result["metadata"], {"title": "A & B", "sourceId": f"annas-archive:{MD5}", "sourceUrl": RECORD_URL})
        self.assertEqual(result["artifacts"][0]["filename"], "A & B.pdf")
        self.assertEqual(result["artifacts"][0]["sha256"], hashlib.sha256(PDF).hexdigest())
        host, _, query, headers = self.requests[-1]
        self.assertEqual((host, query), ("cdn.example", {"signature": "temporary"}))
        self.assertNotIn("Cookie", headers)
        self.assertNotIn("Authorization", headers)
        path = f"{API}/artifacts/{job_id}/book"
        self.assertEqual(await (await self.host.get(path)).read(), PDF)
        self.assertEqual((await self.host.head(path)).content_type, "application/pdf")
        self.assertEqual((await self.host.delete(f"{API}/jobs/{job_id}")).status, 204)
        self.assertEqual((await self.host.get(path)).status, 404)
        self.assertEqual(list(self.plugin.root.iterdir()), [])

    async def test_epub_type_comes_from_file_not_filename(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as epub:
            epub.writestr("mimetype", "application/epub+zip")
        self.file = buf.getvalue()
        _, result = await self.download(url=f"{BASE}/md5/{hashlib.md5(self.file).hexdigest()}")
        artifact, = result["artifacts"]
        self.assertEqual((artifact["filename"], artifact["contentType"]), ("A & B.epub", "application/epub+zip"))

    async def test_immutable_refresh_and_missing_key_do_not_spend_quota(self):
        _, unchanged = await self.download(key="", update=True, knownSourceId=f"annas-archive:{MD5}",
                                           knownUpdated="2026-01-01T00:00:00Z")
        self.assertEqual(unchanged["status"], "unchanged")
        _, refresh = await self.download(key="", update=True, knownSourceId=f"annas-archive:{MD5}")
        self.assertEqual(refresh["error"]["code"], "auth_required")  # files currently from a different source
        _, wrong_url = await self.download(url="https://example.net/md5/" + MD5)
        self.assertEqual(wrong_url["error"]["code"], "unsupported_url")
        self.assertEqual(self.requests, [])

    async def test_upstream_errors_are_classified_and_secrets_not_echoed(self):
        for status, data, code in (
            (200, {"error": f"Invalid secret key: {KEY}"}, "auth_required"),
            (403, {"error": "Daily download limit reached"}, "rate_limited"),
            (200, {"error": "Invalid path_index"}, "not_found"),
            (503, {}, "network"),
            (200, {"download_url": "http://cdn.example/book"}, "parse"),
        ):
            with self.subTest(code=code):
                self.api_status, self.api_data = status, data
                _, result = await self.download()
                self.assertEqual(result["error"]["code"], code)
                self.assertEqual(result["error"]["retryable"], code in {"network", "rate_limited"})
                self.assertNotIn(KEY, str(result))
        self.assertEqual({r[1] for r in self.requests}, {"/dyn/api/fast_download.json"})

    async def test_failed_or_oversized_download_never_exposes_partial_file(self):
        for file in (b"<html>Login</html>", PDF + b"mismatch", PDF * 10):
            with self.subTest(size=len(file)), patch.object(archive, "MAX_BOOK", 100):
                self.file = file
                job_id, result = await self.download()
                self.assertEqual(result["error"]["code"], "parse")
                self.assertEqual((await self.host.get(f"{API}/artifacts/{job_id}/book")).status, 404)
                self.assertEqual(list(self.plugin.root.iterdir()), [])

    async def test_empty_search_distinguished_from_unreadable_response(self):
        for html, status in (("<p>No results found</p>", "ok"), ("<title>Just a moment</title>", "error")):
            self.html = html
            resp = await self.host.post(API + "/actions/search", json={"input": {"q": "absent"}})
            parsed = await resp.json()
            self.assertEqual(parsed["status"], status)
            if status == "ok":
                self.assertEqual(parsed["output"]["items"], [])
        self.assertEqual([r[1] for r in self.requests], ["/search", "/search"])

    async def test_cancel_and_disconnect_abort_inflight_transfer(self):
        self.block_file = True
        for disconnect in (False, True):
            self.started.clear()
            self.stopped.clear()
            job_id = str(uuid.uuid4())
            stream = await self.host.post(API + "/download", json={
                "jobId": job_id, "url": RECORD_URL, "config": {"api_key": KEY}})
            await asyncio.wait_for(self.started.wait(), 2)
            if disconnect:
                stream.close()
            else:
                self.assertEqual((await self.host.delete(f"{API}/jobs/{job_id}")).status, 204)
                result = json.loads((await stream.text()).splitlines()[-1])
                self.assertEqual(result["error"]["code"], "cancelled")
            await asyncio.wait_for(self.stopped.wait(), 2)
            self.assertEqual(list(self.plugin.root.iterdir()), [])

    async def test_black_box_protocol_including_real_download(self):
        proc = await asyncio.create_subprocess_exec(
            sys.executable, str(SUITE), "--base-url", str(self.host.make_url("/")).rstrip("/"),
            "--token", "host-token", "--download-url", RECORD_URL, "--config", f"api_key={KEY}",
            "--action-input", "search:q=Fixture", "--no-color",
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
        output, _ = await proc.communicate()
        self.assertEqual(proc.returncode, 0, output.decode())
        for check in ("download.real", "artifacts.retrievable", "actions.invoke", "jobs.delete-removes-artifacts"):
            self.assertIn(f"PASS  {check}", output.decode())
