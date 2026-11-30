# Bindery plugin: Hedgerow

Adds **Discord advance-copy chapters** to a web serial — *Maidens of the Fall*, at
hungryshedgerow.net — and returns one correctly ordered EPUB.

Hedgerow downloads nothing. It is a **supplement** (`docs/PLUGIN-PROTOCOL.md` §3.9): Bindery
fetches the serial through any downloader — the [WordPress serials plugin](../wpserial/README.md)
for hungryshedgerow.net, or another — and hands that plugin's EPUB to Hedgerow, which merges
in what its Discord bot has collected:

1. **The base**, downloaded by another plugin. Which one is ordinary routing, so it can be
   changed from Bindery's Routing menu like any other book's downloader.
2. **Discord**, where the author posts advance-copy EPUBs, often as *forwarded* messages. A
   bot ingests those attachments.

Chapters 1–5 might come from the site, chapter 6 from a forwarded EPUB, chapter 7 from the
site again; Hedgerow merges them into one book. Like every plugin it is a container that
speaks HTTP and shares no volume with the host — the base arrives over HTTP and the merged
book leaves the same way.

> **Before 0.3** Hedgerow scraped Royal Road itself. That scrape, and Royal Road, are gone;
> see [Moving from 0.2](#moving-from-02).

## Setting a book up

On a book's page in Bindery, **Built from** lists the base, then Hedgerow. **Set up
Hedgerow** there (admins only — it changes every person's copy) picks three things:

1. **Work** — one Hedgerow already has (a work with the same title is offered first, but
   only ever as a suggestion), or a new one for this book.
2. **Discord channel** — which watched channel feeds it. The field is Hedgerow's own
   (`status` declares it); Bindery renders it without knowing what it is.
3. **Base** — which downloader fetches the book. Any works.

**Save and update** registers the book with Hedgerow by Bindery's id for it (protocol §3.9
setup), turns Hedgerow on for the book, and updates it. From then on Hedgerow recognises the
book whatever URL its base comes from, so the URL a channel was bound by and the URL the
book is downloaded from no longer have to agree. A channel already feeding another work is
refused, not moved; so is a URL another work holds.

Bindery's **Search** page includes Hedgerow's already-ingested works, matched by title or
author. Choosing a result downloads it through the plugin that reads its site, and Hedgerow
supplements it on the way in.

## Running it

```bash
docker build -t bindery-plugin-hedgerow:dev plugins/hedgerow
docker run --rm -p 8080:8080 -e BINDERY_PLUGIN_TOKEN=dev \
  -v hedgerow-work:/work bindery-plugin-hedgerow:dev

curl -H 'Authorization: Bearer dev' localhost:8080/bindery/v1/manifest
```

Without Docker:

```bash
python -m venv .venv && . .venv/Scripts/activate    # PowerShell: .venv\Scripts\Activate.ps1
pip install -r plugins/hedgerow/requirements.txt
cd plugins/hedgerow
BINDERY_PLUGIN_TOKEN=dev uvicorn app.main:app --port 8080
```

The plugin **starts and serves `/healthz` with no configuration at all** — no token, no
Discord bot. In that state it has nothing to add, so every book it is handed goes back
untouched, which is the intended graceful degradation.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `BINDERY_PLUGIN_TOKEN` | unset | Shared bearer token. Unset means no auth — dev only, and it warns. |
| `BINDERY_PLUGIN_PORT` | `8080` | Listen port. |
| `BINDERY_PLUGIN_WORKDIR` | `/work` | Writable volume. Durable state lives in `data/`, scratch in `jobs/`. |
| `HEDGEROW_MAX_BASE_BYTES` | `268435456` | Largest base EPUB accepted for supplementing (`413` beyond). |
| `HEDGEROW_DISCORD_TOKEN` | unset | Boot-time bot token fallback (see below). |
| `HEDGEROW_DISCORD_CHANNELS` | unset | Boot-time channel-id fallback, comma-separated. |

Everything an admin configures — the bot token and channel IDs — is declared in
the manifest's `config` and rendered by Bindery. All of it is `install`-scoped (protocol
§4.1): there is one bot and one store, shared by everyone. The `HEDGEROW_DISCORD_*` variables exist
only so an operator can bring the bot up at first boot before any download has carried the
host-stored config in.

## Persistence

Unlike the FanFicFare plugin, whose `/work` is disposable, Hedgerow keeps **durable state**
in SQLite on its own private volume at `/work/data/hedgerow.db`: ingested chapter bodies,
which source supplied each chapter first, manual ordering overrides, and channel→work
bindings. This is the plugin's own volume, not a mount shared with the host, so the
no-shared-volume rule holds. Per-job scratch lives separately under `/work/jobs`, and the
job reaper only ever walks `jobs/` — it can never delete durable state.

## Configuring the Discord bot

1. Create an application and bot at <https://discord.com/developers/applications>.
2. Under **Bot → Privileged Gateway Intents**, enable **MESSAGE CONTENT INTENT**. Hedgerow
   needs it to read a URL a user posts to bind a channel to a work. Without it
   the bot connects but sees empty message content.
3. Invite the bot to your server with permission to read the relevant channels.
4. In Bindery, set the plugin's **Discord bot token** and **Discord channel IDs** config.
   The token is stored encrypted by Bindery and sent to the plugin, which persists it to its
   own private volume so the always-on bot survives restarts. The token is never logged.

With no token, the bot stays dormant and Hedgerow hands every book back as it came.

## Reconciliation rules

- **Binding.** A channel is bound to a work by [setting a book up](#setting-a-book-up), or by
  posting a hungryshedgerow.net URL in it. EPUB attachments posted afterward attach to that
  work. URLs are normalized (`app/urls.py`) the same way a handed-over book is matched.
- **Recognising a book.** A book Bindery hands over is matched to a work by the book id it
  was set up with, else by URL — the job's URL, the downloading plugin's `sourceUrl`, or one
  a previous supplement learned — and never by title. A book that matches nothing is handed
  back untouched (`unchanged`).
- **Binding without a URL.** If an EPUB arrives in a channel with nothing bound, and the
  file *names its own source* — `dc:source`, or a `dc:identifier` that is a URL — the work
  is created and bound from that, no posted URL needed. A file that claims nothing is still
  ignored: a title is not an identity, and two serials sharing one would merge silently.
- **Catching up.** Discord pushes a message once, to a connected bot; anything posted
  during a restart or an outage is never delivered. So on every (re)connect, and every hour
  after, the bot reads each watched channel's history since the last message it handled
  (a marker per channel, kept in the store) and ingests the EPUBs it missed. It is
  idempotent against the live handler, and it never rebinds a channel from an old URL post.
- **Forwarded messages.** Both `message.attachments` and every
  `message_snapshots[*].attachments` are checked — forwarded advance copies live only in the
  snapshots.
- **Expiring CDN URLs.** Discord attachment URLs are signed and expire (~24h). Bytes are
  read on receipt and stored locally; a CDN URL is never persisted.
- **Ordering.** Each chapter's `arc.part` is read from its title and sorted numerically,
  falling back to publish date where one was recorded, then the Discord message timestamp. Labelled
  numbers win over unlabelled ones and a major label always supplies the arc, so
  `Maidens of the Fall, Arc 6, Zodiacal Light, Chapter 3` is **6.3** — not 3, which taking
  the last number in the title would give. `Zodiacal Light – 6.1`, `Chapter 7`, `Arc VI,
  Chapter 3`, and a bare `7` all still read correctly; `plugins/hedgerow/tests` pins the
  cases down.
- **Changing the parser is a migration.** `chapter_key` is derived from the parsed number, so
  a smarter parser moves keys that are already stored. `merge.KEY_VERSION` and
  `Store.reindex_chapters` rewrite them once at boot — without that, the next base handed
  over would match nothing and re-ingest the whole back catalogue as duplicates. Bump the
  version with any parsing change.
- **Precedence: first-seen wins.** Whichever source supplies a chapter first owns it; the
  same chapter later supplied by the other source is dropped, not merged over. This is
  enforced by a `UNIQUE(work_id, chapter_key)` clause in the store.
- **Manual reconciliation.** The plugin's own UI lets you drag chapters into order and pin
  explicit numbers, both of which override the automatic ordering.

## How a book is supplemented

1. **Bindery downloads the serial** through the plugin routing picks — wpserial for the
   mirror. Hedgerow is not involved and claims no downloads (`matches` is empty).
2. **Bindery uploads that EPUB here** (`PUT /bindery/v1/supplement/{jobId}/base`) and asks
   for the supplement, because the book was set up with Hedgerow (or its URL matches
   `supplement.matches`, the author's site).
3. **Recognise the work** by book id, then URL. No match: answer `unchanged`, and the base
   is filed as is.
4. **Ingest the base's chapters** with first-seen precedence (source `base`), so an advance
   copy that arrived first keeps its place.
5. **Reconcile** everything held for the work into one order and return the merged EPUB,
   carrying the base's cover. Bindery files it in place of the base. The book's identity —
   its source URL and id — stays the downloading plugin's.

On the book page, Hedgerow's row says what it actually holds for the book — asked through
`POST /bindery/v1/supplement/status` while the page renders — and **Settings** turns it off.

If Hedgerow cannot run for a book whose current files it built — its container is down, or
it fails — Bindery fails the update and keeps the files it has rather than filing the bare
base and silently dropping the Discord chapters. Turn Hedgerow **Off** for the book to file
the plain download on purpose.

## Telling Bindery something arrived

Discord delivers chapters whenever the author posts, which no polling interval can predict.
So after ingesting, the plugin POSTs a contentless hint to Bindery (protocol §3.7) naming
the book by the id it was set up with, and the URL Bindery filed it under.
Bindery accepts it for books Hedgerow supplemented, and the update it queues asks the
downloading plugin for a full copy rather than "anything new since…?", because the news is
Hedgerow's, not the site's. The endpoint and its
token are read from the `X-Bindery-Notify*` headers on requests Bindery makes and persisted,
because the bot is not serving a request when a file arrives.

It is debounced — a forwarded batch is one call, 20 seconds after the last file — and
best-effort. If Bindery declines it only for timing (an update of the book is running, or
one ran in the last minute) it answers with `retryAfter`, and Hedgerow sends the same hint
again then, up to six times. So a chapter posted to Discord is normally in the book within
a minute or two, even when it lands mid-update. Bindery's update schedule stays the backstop
for a hint that never arrives at all.

**Update now** on the book's page does the same without waiting: a person's update of a
supplemented book always asks for a full copy, so a new advance chapter lands even when the
site has nothing new.

### In the book's fetch log

The bot reads EPUBs whenever the author posts, so nothing it does is part of a Bindery job.
It keeps a note of each file instead — its name, when it was posted, and which chapters it
added — and the next supplement run writes those notes into that job's log, once each:

```
hedgerow: Discord: Arc 6 advance.epub posted 2026-11-29 22:14 UTC added 2 chapter(s): 6.4 …; 6.5 …
hedgerow: Discord: Arc 6 advance.epub posted 2026-11-29 22:20 UTC added nothing (all 2 chapter(s) were already held)
hedgerow: 0 new chapter(s) from the base, 14 from Discord, 212 in the merged book
```

A file that added nothing is still listed, since "did the bot see my post?" is the question
it answers. A run that fails before returning a book leaves its notes for the next one.
EPUBs posted to a channel bound to no work belong to no book, and stay in Hedgerow's own log.

## The actions

- **`search`** — Bindery's Search page includes ingested works; choosing one downloads it
  through the plugin that reads its site. (0.3.0's `pending` list is gone: its Download
  buttons pointed at a scrape Hedgerow no longer does.)
- (0.3's **`link`** gave way to [setting a book up](#setting-a-book-up) from its page.)
- **`forget`** — stop tracking a work: its ingested chapters and any channel bound to it are
  deleted. A book already filed in Bindery's library is **not** touched — the library is the
  host's, and a plugin reaching into it would be exactly the coupling the protocol prevents.
  Deleting the filed book is done from Bindery's own book page. Declared `access: "admin"`.

## The UI

`ui.mode: "sandboxed"` (see `docs/PLUGIN-UI.md`). Hedgerow ships a **complete HTML document**
with its own vanilla JavaScript and CSS, loaded into an opaque-origin iframe. Because the
frame's CSP sets `connect-src 'none'`, `fetch`/`XMLHttpRequest` are blocked; **all** host
communication goes through the `postMessage` bridge (`request`/`response`, `resize`, `ready`,
`notify`, `theme`). It links `/css/bindery.css` to inherit the host's `--bnd-*` design tokens
and follows the `theme` message.

Two screens:

- **Chapters** — every chapter with its source (downloaded base vs Discord EPUB), drag-and-drop
  reordering via the native HTML5 drag-and-drop API, and per-chapter number pinning. A *Clear
  overrides* button drops back to automatic ordering.
- **Sources** — the Discord bot's connection state, the channels it watches, the known
  works, and the channel→work bindings. Each work can be forgotten and each binding
  unbound from here; both are armed by a first click and performed by a second, because a
  blocking `confirm()` inside the frame would take the postMessage bridge down with it.

Even inside the sandbox, everything user-supplied is escaped before it reaches markup —
defense in depth, and the conformance suite checks reflection.

### Admins and members

What Hedgerow holds is shared — every person's copy of the book is built from the same
store — so changing it is an admin's job (protocol §2.3). A member sees **Chapters**
read-only: the order and the sources, with no handle, pin box, or *Clear overrides*. The
**Sources** screen, every mutating `/api/*` route, `forget`, and `supplement/setup` are an
admin's.

`ADMIN_PATHS` in `app/manifest.py` is the single list: it is the manifest's `ui.adminPaths`,
so Bindery refuses those paths to a member without forwarding them, and `main.py` checks
`X-Bindery-Role` against the same list as a second lock. `/api/state` says `canEdit` so the
frame knows which controls to draw, and leaves the bot and channel bindings out for members.

## Moving from 0.2

Hedgerow 0.2 downloaded Royal Road itself. Works, Discord chapters, bindings, and manual
ordering all carry over — the store is the same, and works stored under a Royal Road key
stay findable. Chapters the old scrape ingested show as downloaded. To switch a book:

1. Make sure the **WordPress serials** plugin is installed (it is in the default chart and
   compose file), and the book follows its hungryshedgerow.net URL (**Add a source** on the
   book's page, followed).
2. On the book's page, **Set up Hedgerow**, pick the existing work and its channel, and
   **Save and update**.
