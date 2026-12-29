# CLAUDE.md

Guidance for Claude Code (and other agents) working in this repository.
Read `PLAN.md` for the architecture and roadmap. This file is about *how to work here*.

---

## What this is

Bindery serves an OPDS catalog and acquires books through downloader plugins.
ASP.NET Core 10 host (C#), F# core library, Razor Pages + htmx UI, SQLite via EF Core.

---

## The one rule that shapes everything

**A plugin is a container that speaks HTTP. It never runs in the host's address space.**

There is no `AssemblyLoadContext` loader, no subprocess spawning, no plugin directory to
mount, no `plugin.yaml` on disk. If you find yourself writing `Process.Start`,
`Assembly.LoadFrom`, or a filesystem scan for plugins, stop — that is a design that was
considered and explicitly rejected.

Corollaries that are easy to violate by accident:

- **The Bindery image must never contain Python, calibre, or any downloader dependency.**
  Base image stays `mcr.microsoft.com/dotnet/aspnet`. If a change adds `apt-get install
  python3` to the root `Dockerfile`, it is wrong.
- **No shared volume between host and plugin.** Artifacts move over HTTP via
  `GET /bindery/v1/artifacts/{jobId}/{artifactId}`. Do not reach for an RWX PVC.
- **Plugins are discovered from configuration, never by scanning.** The Helm chart renders
  a ConfigMap; the host reads it at boot.

## Repository layout

```
src/Bindery.Core/       F#  — domain types, OPDS 1.2/2.0 serialization, protocol DTOs
src/Bindery.Host/       C#  — ASP.NET Core: OPDS endpoints, JSON API, Razor UI, plugin client
tests/Bindery.Core.Tests/   F# unit tests
tests/conformance/          Python black-box suite any plugin image must pass
plugins/fanficfare/         Reference plugin: FastAPI service + Dockerfile
plugins/hedgerow/           Discord advance-copy supplement (§3.9; sandboxed UI, notify)
plugins/bibliocommons/      Library circulation (protocol §3.8): SPL, KCLS, any BiblioCommons
plugins/wpserial/           WordPress-hosted web serials: TOC + Next-link crawl, stdlib-only
plugins/readwise/           Articles shared from Readwise Reader; stdlib-only, no account needed
plugins/annas-archive/      Opt-in archive search and member downloads; per-person key
docs/CIRCULATION.md         Hold/loan lifecycle and the notification subsystem
deploy/helm/bindery/        Helm chart — also the plugin install mechanism
deploy/docker-compose.yml   Local dev, mirrors the chart's shape
docs/PLUGIN-PROTOCOL.md     Normative contract. Change this before changing code.
docs/CLIENT-API.md          Normative contract for native reading apps (`/client/v1`).
clients/android/            The Android reader: Kotlin, Compose, Material 3 Expressive
clients/apple/              The iPhone, iPad and Mac reader: one SwiftUI target + `BinderyKit`
clients/fastlane/           Signing lanes for internal mobile builds (`docs/MOBILE-BUILDS.md`)
scripts/ci/                 Wrappers that keep signing output off the public Actions log
```

### Which language goes where

F# (`Bindery.Core`) owns things that are *data with shape*: feed entry types, protocol
messages, metadata records, and their serialization. Discriminated unions and exhaustive
matching are why it exists.

C# (`Bindery.Host`) owns things that are *plumbing*: DI, hosting, EF Core, HTTP, auth,
background services, Razor.

When adding code, ask which of those two it is. Do not drift OPDS serialization into the
host, and do not drift DI wiring into the core.

## Build and test

```bash
dotnet build Bindery.sln
dotnet test  Bindery.sln
helm lint     deploy/helm/bindery
helm template deploy/helm/bindery          # renders sidecar containers from values.plugins
docker compose -f deploy/docker-compose.yml up --build
```

Plugin conformance (works against any plugin image, Bindery not required):

```bash
python tests/conformance/run.py --base-url http://localhost:8080
```

Hedgerow's chapter parser, store, and supplement merge are stdlib-only and unit tested
without the container:

```bash
cd plugins/hedgerow && python -m unittest discover -s tests -t .
```

The BiblioCommons plugin's catalog mapping is tested against captured live gateway responses,
also stdlib-only:

```bash
cd plugins/bibliocommons && python -m unittest discover -s tests -t .
```

The WordPress serials plugin's page reading, cleaning, and crawl are stdlib-only too, tested
against fixtures shaped like the real sites and a fake fetcher — no network:

```bash
cd plugins/wpserial && python -m unittest discover -s tests -t .
```

Its heuristics are theme-agnostic on purpose. Fix a site by improving what WordPress-generic
signal is read (`app/site.py`), not by adding a branch for that site's host name.

The Readwise shared-link plugin is stdlib-only as well, tested on synthetic pages. It is not the
host's Readwise highlight sync (below), and shares nothing with it:

```bash
cd plugins/readwise && python -m unittest discover -s tests -t .
```

## Conventions

- File-scoped namespaces, nullable enabled, `TreatWarningsAsErrors` off but keep it clean.
- Minimal APIs grouped in `Endpoints/*.cs` as extension methods; don't put logic in them.
- Every OPDS response's `Content-Type` matters —
  `application/atom+xml;profile=opds-catalog;kind=navigation` vs `kind=acquisition`. There
  are tests for this. They are not bureaucracy; ereaders genuinely break on it.
- Secrets (plugin site passwords, OIDC client secret, feed tokens) are encrypted at rest,
  never logged, and never rendered back into HTML in cleartext.
- Feed tokens are stored hashed. Compare in constant time.
- Library files on disk are the source of truth; SQLite is a rebuildable index. Never write
  a migration that makes the DB unrecoverable from a rescan.

## Protocol changes

`docs/PLUGIN-PROTOCOL.md` is normative and versioned (`protocolVersion` in the manifest).
The order is: update the spec → update the conformance suite → update `Bindery.Core` types →
update the host → update the reference plugin. Not the other way round.

Breaking the protocol means bumping `protocolVersion` and stating the migration in the spec.

## Client API changes

`docs/CLIENT-API.md` (and its machine-readable twin, `docs/client-api.openapi.yaml`) is the
contract between the host and native reading apps: `clients/android/` and `clients/apple/`. It is
normative in the same way as the plugin protocol: spec first, then `ClientApiTests`, then
the host (`Endpoints/ClientApiEndpoints.cs`), then the clients.

- **Additions are minor versions; anything else is a new `/client/vN`.** Clients ignore
  members they do not know, so adding one is safe. Renaming or retyping one is not.
- **It is a device's interface.** It lives under the catalog policy with OPDS, reads only
  the caller's shelf, and writes only the caller's reading position. Do not add an endpoint
  that changes the library; that is what a session and `/api` are for. The one exception is
  `POST /ingest`, for a token whose owner signed in on the device and agreed to it
  (`Identity.CanAddBooks`). It adds; nothing under `/client` removes or edits.
- **A file is identified by its `sha256`, a book by its `revision`.** Clients decide what
  to download from those and nothing else, so anything that changes a book's files or its
  record must change them (`ClientShelf`).
- **Positions are per device, read newest-wins per person** (`ReadProgressService`). They
  share the table with kosync pushes; do not give either a private copy.

```bash
cd clients/android && ./gradlew :app:testDebugUnitTest :app:assembleDebug
```

```bash
cd clients/apple && (cd BinderyKit && swift test) && Tools/build.sh   # needs Xcode 27+
```

```bash
node --test clients/marks.test.mjs                  # the highlight script both apps share
cd clients/koplugin && luajit spec/run.lua
```

The Apple client keeps everything that is not UI in the `BinderyKit` package so it can be
tested without a simulator; put wire types, sync and EPUB changes there, not in the app.

## Plugin UIs

Three tiers, declared by the plugin's manifest (`ui.mode`) — see `PLAN.md` §5 and
`docs/PLUGIN-UI.md`.

- `declarative` — Bindery renders forms and actions from the manifest schema. Plugin ships
  no HTML. Every plugin gets this for free.
- `sandboxed` — plugin serves a complete document into an iframe with an opaque origin.
  **Shipping in v1. This is the tier new plugins should use.**
- `fragment` — plugin serves HTML fragments, reverse-proxied and sanitized into Bindery's
  own origin. **Deprecated but fully supported**; the reference FanFicFare plugin uses it.

### `sandboxed` — plugin JavaScript is allowed, and that is the point

The isolation is what buys it, so do not erode the isolation:

1. **Never add `allow-same-origin` to the iframe.** That one token is the entire tier. With
   it, the plugin's document shares Bindery's origin and every guarantee here evaporates —
   it becomes a same-origin XSS surface with a friendlier name. There is a test asserting
   its absence; if it ever fails, treat it as a security incident, not a broken test.
2. **The proxy does not sanitize in this mode, deliberately.** Do not "helpfully" run
   fragments' sanitizer over a sandboxed document. Script surviving intact is the feature.
3. **`connect-src 'none'` is load-bearing.** It is what makes the postMessage bridge the
   *only* egress rather than the recommended one. Do not relax it to let a plugin call
   `fetch`; that is a request to reintroduce ambient authority.
4. **The bridge is now the security-critical surface** (`wwwroot/js/plugin-frame.js`). Keep
   it small, non-parsing, and allowlist-driven. Every `request` path is validated to sit
   under that plugin's own `/plugins/{name}/ui/` mount, normalized with `new URL` *before*
   the prefix check. Inbound messages are identified by `event.source`, never by
   `event.origin` — an opaque origin is the string `"null"` and several frames would all
   claim it.
5. **The CSRF token stays in the parent.** The frame is never given it, so a plugin cannot
   leak it and cannot get CSRF wrong.

### `fragment` — unchanged, still enforced

Everything that was true of this tier is still true, in roughly the order it breaks things:

1. **A fragment plugin ships no JavaScript.** No inline, no `<script src>`, no `on*`, no
   `javascript:`. It uses Bindery's htmx (`hx-*` passes the sanitizer) for interactivity.
   If a plugin needs its own JS, the answer is `sandboxed` — never a loosened allowlist.
2. **The sanitizer is security-critical.** Use the maintained `HtmlSanitizer` library. Do
   not hand-roll it, do not disable it "temporarily," do not add an allowlist entry without
   a test. The XSS vector suite in `tests/conformance/` is a merge gate.
3. **Bindery does not rewrite attributes.** Plugins build URLs from the `X-Bindery-Base`
   request header. If you catch yourself regexing `hx-get` values, stop.
4. **CSRF is Bindery's job, not the plugin's.** The proxy wraps fragments in a container
   carrying `hx-headers` with the antiforgery token. Plugins do nothing.
5. Proxy forwards `text/html` only, unbuffered (plugins may stream SSE), size- and
   time-capped, `no-store`. Plugin UI requires a session — feed tokens are OPDS-only.

## Development environment gotchas

- **Restricted-network sandboxes:** some environments block `nuget.org` and all Microsoft
  hosts. `NuGet.offline.config` (gitignored) points at the SDK's bundled
  `FSharp/library-packs` so framework-only projects still build. Anything with a
  `PackageReference` will not restore there — build those in CI.
- The repo targets `net10.0`, the supported LTS line. `global.json` selects a stable
  .NET 10 SDK; CI, Docker images, and framework-versioned packages must stay aligned.
- Docker may be unavailable (no daemon) in agent sandboxes. Validate Dockerfiles by
  inspection and let CI build them.

## People and shelves

Several people share one install. Files are shared; everything else is per person — see
`docs/ARCHITECTURE.md` "People and shelves".

- **Every catalog query filters by owner, through the shelf.** `CatalogService`,
  `ReadProgressService`, and `LibraryWriter` take the owner first; OPDS and the API pass
  `Identity.SubjectOf(user)`. Someone else's book is a 404, never a 403.
- **Jobs are scoped by `Person`** (`DownloadService` — `VisibleTo`/`ActionableBy`).
  Admins see all; others see their own plus unattended updates of books they hold.
- **Never call `ShelfService.AddAsync`/`RemoveAsync` while holding `ShelfService.HoldAsync`.**
  They take the same gate; it deadlocks.
- **Shelves live in the sidecar too** (`owners`). Change `ShelfEntries` only through
  `ShelfService`, which keeps both in step, or a rescan will undo you.
- **Admin-only is `AuthPolicies.Admin` / `Identity.IsAdmin`.** The role is derived per request
  by `BinderyClaimsTransformation`; never read it from a cookie or a header.
- **A user-scoped plugin value goes only to its owner's requests.** `PluginSettingsStore`
  takes the acting person on every read. Plugins get a pseudonym (`PluginPseudonyms`),
  never the OIDC subject, and the host always sets `X-Bindery-User`/`Role` itself.

## Circulation and notifications

Library circulation (protocol §3.8, `docs/CIRCULATION.md`) is per person like the rest, and
the strictest about it: a library card is a person's.

- **Every circulation query filters by owner.** `CirculationAccountStore` and
  `CirculationService` take the owner on every method. Do not add a lookup by id alone.
- **The lifecycle rules are `Bindery.Core.Circulation.reconcile`, a pure function.** Do not
  re-derive "collected" or "expired" in C#; change the F# and its tests.
- **Never reconcile a failed or partial snapshot.** Disappearance is evidence only from a
  complete one; otherwise every missing hold reads as "closed" and the person gets mail.
- **What a failed sync means is `Bindery.Core.Circulation.SyncHealth`** — retry when, stop
  when, tell the person when. Don't re-derive it in C#. A stopped account (`NeedsAttention`)
  is never sent to the library by anything until its owner acts: failed sign-ins lock cards.
- **`auth_required` from a circulation plugin means the library rejected the credentials**
  (protocol §3.8) — never an outage, a bot check, or a refused session. Reading anything else
  as a wrong PIN is how cards got parked for weeks.
- **Account secrets are sealed to their account** (`CirculationAccountStore`). Read and write
  them only through the store; never `Protect` an account's secrets by hand.
- **Plugins never send notifications.** They report state; the host decides. A new source of
  messages enqueues through `NotificationService.EnqueueAsync` and adds its categories to
  `NotificationCategories`. Message text is plain, and subjects are single-line — titles
  come from library data, and a newline in a mail header is header injection.

## Highlights and Readwise

- **Change highlights only through `HighlightService`.** It keeps the index and
  `bindery.highlights.json` in step; a row written past it is lost or undone by a rescan.
  Take `ShelfService`'s gate before its gate, never after.
- **Nothing a person wrote is lost to a change.** `HighlightService` adds it to
  `bindery.history.jsonl` first. Call `KeepBookAsync` before removing a book, and
  `RestoreAsync` after filing one that was not there.
- **A highlight refused with `not_found` stays unsent** in every client. It may exist nowhere else.
- **Every highlight and Readwise query filters by owner**, like circulation.
- **A highlight's words are its anchor** (`docs/CLIENT-API.md` §5.2). Never delete one
  because its passage could not be found.
- **There are five colors, in `Bindery.Core.Highlights.colors`.** Every client has its own
  list to match; adding one means all of them, and the spec first.
- **`marks.js` exists twice, byte for byte** (`clients/android`, `clients/apple`).
  `node --test clients/marks.test.mjs` fails when they differ.
- **Readwise is one way.** What to send and what an answer means is `Bindery.Core.Readwise`.
  The token is sealed to its owner; never log a request body, which is what someone reads.

## Supplements

A supplement (protocol §3.9) adds to a book another plugin downloaded; Hedgerow is one.

- **Which supplements run is `Bindery.Core.Routing.supplements`.** Per-book modes (`auto` /
  `on` / `off`) live in `BookSupplements` and the sidecar's `supplements`; change them only
  through `BookSources.SetSupplementModeAsync`, which writes both.
- **A supplement that shaped the current files and cannot run now fails the job.** Filing
  the bare base would silently strip what it added. Anywhere else, failing is a warning.
- **A supplement never changes a book's identity.** `Protocol.Supplement.overlay` keeps the
  primary's `sourceId`/`sourceUrl`; do not "fix" that in C#.
- **A supplement is never a downloader.** Its `supplement.matches` must not feed routing,
  and a supplement-only plugin stays out of routing menus (`PluginDescriptor.IsSupplementOnly`).

## Book identity and sources

A book has many sources and follows one (`docs/ARCHITECTURE.md`, "Sources, duplicates, and
merging").

- **"Same work" is `Bindery.Core.WorkIdentity`.** Do not re-derive duplicate rules in C#;
  change the F# and its tests.
- **Only a shared URL or source id is acted on automatically.** A title match is shown to a
  person, never merged on their behalf.
- **Never send `knownUpdated` for a source whose copy is not the book's current files.**

## Things not to do

- Don't add a NuGet dependency without a reason worth stating in the PR.
- Don't add a Node/npm build step. The UI is server-rendered on purpose; htmx is vendored.
- Don't implement the watch folder or read-progress sync yet — see `PLAN.md` §10. They're
  deferred deliberately, not forgotten. (The update scheduler *is* built now:
  `Downloads/UpdateScheduler.cs` plus the plugin-initiated hint of protocol §3.7.)
- Don't make the host aware of any specific plugin. There must be no `if (plugin ==
  "fanficfare")` anywhere in `src/`.
