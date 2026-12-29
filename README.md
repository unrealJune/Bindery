# Bindery

A small self-hosted service that serves an **OPDS catalog** and acquires books through
**downloader plugins**.

> **Status: alpha.** The host, the OPDS feeds, the plugin protocol, the reference plugin,
> the web UI and the deployment artifacts all exist and are tested. Expect rough edges, not
> missing floors. See [`PLAN.md`](PLAN.md) for the roadmap and
> [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for what was actually built.

---

## What it does

- Serves your library as an OPDS 1.2 and OPDS 2.0 catalog, so any ereader app can browse
  and download from it — KOReader, Moon+ Reader, Thorium, Aldiko.
- Acquires new books by handing a URL to whichever plugin claims it.
- Ships as a Docker image and a Helm chart.

The first plugin wraps [FanFicFare](https://github.com/JimmXinu/FanFicFare): paste an AO3
or FFN link, get an EPUB in your catalog.

Web serials that live on their author's own **WordPress** site — *Worm*, *Sunspot*, *Maidens
of the Fall* — are covered by the [WordPress serials plugin](plugins/wpserial/): paste the
serial's landing page, table of contents, or any chapter, and it follows the table of
contents and "Next Chapter" links into one EPUB, password-protected chapters included. No
Royal Road (or its Cloudflare wall) in the way.

Articles someone shared from **Readwise Reader** are covered by the
[Readwise shared links plugin](plugins/readwise/): paste the `readwise.io/reader/shared/…`
link and get the article as an EPUB, tagged `Readwise` plus any tags it had in Reader.

The optional [Anna's Archive plugin](plugins/annas-archive/) adds EPUB and PDF results to
**Search** and accepts `/md5/` record links in **Intake**. Each reader sets their own
member fast-download key in **Settings**. See the plugin guide to enable it in Compose
or Helm; existing installations don't send search terms to the archive by default.

## Your public library, too

Plugins can also speak **library circulation**: search your public library, place holds on
physical books, and keep track of holds and loans. The
[BiblioCommons plugin](plugins/bibliocommons/) covers Seattle Public Library, KCLS, and any
other library whose catalog runs on BiblioCommons.

- **Every card is its own person's.** Each signed-in person connects their own library cards;
  PINs are encrypted and nobody else can see, search with, or be mailed about them.
- **Physical and digital are never blurred.** Search filters on them first, and every result
  and hold says which it is — a copy at a branch, or a licence in OverDrive/Libby or hoopla.
- **Bindery tracks the lifecycle** — queued, on its way, ready on the shelf, picked up,
  due, overdue — from what the library reports, and emails you when something needs you: a
  hold is ready, a pickup deadline is close, a loan is due.
- **Notifications are a host service**, shared by every plugin. Plugins report state; only
  Bindery decides to send a message. Downloads use it too.

Details: [`docs/CIRCULATION.md`](docs/CIRCULATION.md) and protocol §3.8.

## A reader of its own

OPDS gets your library into any ereader app. For a phone, there is also a native one:
[Bindery for Android](clients/android/) keeps your shelf downloaded, pulls new chapters of
the serials you follow as they arrive, reads offline, and keeps your place in step across
devices. Issue a token under **Readers** on the phone and tap the pairing link.

It is built on the [Bindery Client API](docs/CLIENT-API.md) — a small, versioned JSON
contract (`/client/v1`, with an [OpenAPI description](docs/client-api.openapi.yaml)) made for
syncing clients: one cheap request to ask whether anything changed, a content hash for
every file, and reading positions that any EPUB reader can resolve. Anything that can speak
it can be a Bindery reader.

## The idea

**A plugin is a container that speaks HTTP.** Not a shared library, not a subprocess, not a
directory you mount. A plugin is a service that describes itself over an endpoint, and
Bindery talks to it over the network.

That one decision buys most of what makes this pleasant:

- **Bindery's image contains no Python.** It's a clean `aspnet` base. A downloader's
  dependency tree lives in the downloader's image.
- **Plugins version independently.** Fanfic sites break constantly and FanFicFare updates
  constantly. That's a tag bump in `values.yaml`, not a Bindery rebuild.
- **Installing a plugin is a Helm values entry.** No plugin volume, no naming convention,
  no discovery magic.
- **Plugins are isolated.** Per-plugin resource limits, network policy, and restart
  behaviour. A wedged downloader doesn't take the catalog down with it.
- **Plugins can be written in anything** that can serve HTTP in a container.

```yaml
plugins:
  - name: fanficfare
    enabled: true
    mode: sidecar                 # or: service
    image: ghcr.io/OWNER/bindery-plugin-fanficfare:0.1.0
    port: 8080
    configSecret: fanficfare-creds
```

## Plugins can bring their own UI

A plugin isn't limited to returning files — it can contribute a real interface to Bindery,
with its own JavaScript, CSS, and interactions.

The rule that makes it safe isn't a filter, it's a boundary: **a plugin's interface runs in
an iframe with an opaque origin**, sandboxed without `allow-same-origin`. It cannot read
your session cookie, reach Bindery's DOM, or call Bindery's API, and `connect-src 'none'`
means it has no network of its own either. Everything it needs from the host crosses one
small, typed `postMessage` bridge that scopes every request to the plugin's own mount point
and attaches the CSRF token on the plugin's behalf.

So a plugin can ship a drag-and-drop editor if it wants to, and the browser — not a
sanitizer — is what keeps it away from your library.

Full contract: [`docs/PLUGIN-UI.md`](docs/PLUGIN-UI.md).

## Writing a plugin

Serve six endpoints and you're a plugin:

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/healthz` | liveness |
| `GET` | `/bindery/v1/manifest` | what you are, what URLs you claim, what config you need |
| `POST` | `/bindery/v1/probe` | optional — do you handle this URL? |
| `POST` | `/bindery/v1/download` | do the work; stream NDJSON progress events |
| `GET` | `/bindery/v1/artifacts/{jobId}/{artifactId}` | hand back the file |
| `DELETE` | `/bindery/v1/jobs/{jobId}` | cancel and clean up |

`POST /download` streams progress as it works, and finishes with a result event:

```jsonc
{"event":"progress","percent":40,"message":"chapter 4/10"}
{"event":"result","status":"ok",
 "artifacts":[{"id":"a1","filename":"story.epub","format":"epub","primary":true}],
 "metadata":{"title":"…","authors":["…"],"sourceId":"ao3:12345","chapters":10}}
```

The contract is normative and versioned in [`docs/PLUGIN-PROTOCOL.md`](docs/PLUGIN-PROTOCOL.md).
`tests/conformance/` will run against any plugin image — no Bindery required — so you can
prove a plugin works standalone.

## Stack

ASP.NET Core 10 (C#) for the host, F# for the core domain and OPDS serialization, Razor Pages
+ htmx for the UI, SQLite via EF Core for the index. No Node build step. The files on disk
are the source of truth; the database is a rebuildable index.

## Auth

OIDC (generic — Entra, Authentik, Keycloak, Dex) for the web UI. Separate long-lived feed
tokens for OPDS, because ereader apps can't do an OAuth redirect.

## Several people, one install

Everyone who signs in gets their own **shelf**, **e-readers**, **reading progress**,
**download history**, and **library cards**. Nobody sees anyone else's. Files are stored
once: if two people download the same story, it is filed once and appears on both shelves,
and withdrawing it only takes it off yours — the files go when the last person lets go.

**Admins** manage what is shared: plugins and their installation settings, library
rescans, and plugin screens marked admin-only. Set `Bindery:Auth:AdminClaim` (default
`groups`) and `Bindery:Auth:AdminValues` to say who. Group membership is read when someone
signs in, so taking a person out of the admin group applies at their next sign-in. With no values, the first person who
ever signed in is the admin — which is what an install from before shelves already meant,
and everything already in the library lands on that person's shelf. Personal plugin
settings — an AO3 login, say — are each person's own, under **Settings → plugin → Your settings**.

**Search** looks across your shelf, your connected library catalogs, and plugins that
offer keyword search. Results stay labeled by source: open a shelf book, download a
plugin result, place a physical hold, or open a library's digital lending app. A failed
provider does not hide the other results. Library copy-type filters affect library
results only. Plugins without keyword search, including FanFicFare, still accept URLs
through **Intake**; Hedgerow can search the titles and authors of already-ingested works.

A **supplement** plugin adds to a book another plugin downloaded: Hedgerow merges Discord
advance copies into a serial fetched by the WordPress serials plugin. It applies by itself to
the books it recognises; the book page's **Supplements** section turns one on or off per book.

## Running it

The quickest look, with a plugin alongside it:

```bash
docker compose -f deploy/docker-compose.yml up --build
```

Bindery is then on <http://localhost:8080>, with authentication switched off — which is
fine on your own machine and nowhere else. Add a URL on the home page and watch it become
a book; point an ereader at `http://localhost:8080/opds`.

On Kubernetes:

```bash
helm install bindery deploy/helm/bindery \
  --set bindery.auth.authority=https://id.example.com \
  --set bindery.auth.clientId=bindery \
  --set bindery.oidc.clientSecret.existingSecret=bindery-oidc
```

Installing a plugin is an entry in `values.plugins` — `mode: sidecar` for one that should
live and die with the host, `mode: service` for one that deserves its own Deployment. See
[`deploy/helm/bindery/README.md`](deploy/helm/bindery/README.md).

## Development

```bash
dotnet build Bindery.sln
dotnet test  Bindery.sln                 # unit tests + host integration tests
helm lint     deploy/helm/bindery
helm template deploy/helm/bindery

python tests/conformance/run.py --base-url http://localhost:8080   # any plugin image
```

Running the host straight from the checkout, without containers:

```bash
Bindery__Auth__Mode=None dotnet run --project src/Bindery.Host
```

Requires a stable .NET 10 SDK; the repo targets the supported `net10.0` LTS line.
`global.json` keeps local builds on .NET 10, matching CI and the Docker images.

Dependabot updates allowed by `.github/dependabot.yml` are automatically squash-merged
after required CI checks pass: `build-test`, `plugin-conformance`, `hedgerow-conformance`,
`bibliocommons-conformance`, `wpserial-conformance`, `readwise-conformance`, and
`annas-archive-conformance`. Keep these checks required in the `main` branch protection rule; enabling auto-merge alone does not gate merges on CI.
After a tested Dependabot head merges, automation dispatches main's CI and image
publication workflows explicitly, since bot-token merges do not trigger push workflows.

See [`CLAUDE.md`](CLAUDE.md) for conventions and the constraints that are easy to violate
by accident, and [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for how the pieces fit.

## License

TBD.
