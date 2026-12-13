# Bindery Client API

**Version 1.0 — normative.** Machine-readable form: [`client-api.openapi.yaml`](client-api.openapi.yaml).
Change this document before changing code, the same as the plugin protocol.

This is the contract between a Bindery server and a *native reading app*: something that
keeps a person's shelf on a device, reads it offline, and keeps it current. The Android app
in `clients/android/` is the first client; the contract is written so that the second one —
on any platform — needs nothing from the first.

It is not OPDS. OPDS (`/opds`) remains the interface for ereaders that browse a catalog and
fetch a file. This API exists because a syncing client needs three things OPDS does not
give it: a cheap answer to "has anything changed?", a content hash per file so it knows
*what* changed, and reading positions that follow a person across devices.

---

## 1. Conventions

- **Base path:** `/client/v1`. Every path below is relative to it.
- **Format:** JSON, UTF-8, `camelCase` members. Timestamps are RFC 3339 in UTC. Ids are
  UUIDs in the dashed form.
- **Unknown members must be ignored**, by both sides. Adding a member is not a breaking
  change; removing or retyping one is.
- **Links are server-relative paths** (`"/client/v1/books/…/files/epub"`). A client resolves
  them against the server URL it was paired with, and should follow them rather than
  build paths itself.
- **Errors** are `{"error": "<code>", "message": "<for a person>"}` with a meaningful status.
  `404` means "not on your shelf" and deliberately does not distinguish "does not exist".

### 1.1 Versioning

`GET /client/v1/` reports `api.version` as `major.minor`. The major version is the `v1` in
the path; a breaking change gets a new path and both are served for a deprecation period.
Minor versions only add. A client should refuse to pair with a server whose major version
it does not know, and otherwise carry on.

## 2. Authentication

Every request carries a **device token** — the same per-device credential the web
interface issues under *Readers* for OPDS:

```
Authorization: Bearer <token>
```

A token stands for the person who issued it, is stored hashed, and is revocable on its own.
A revoked or unknown token gets `401`; a client should then stop syncing, keep what it has
downloaded readable, and ask to be paired again.

A device token can read the shelf, download its files, and read and write reading
positions. It cannot change the library, start downloads, or see settings. That boundary
is the same one OPDS has, on purpose: a credential a phone holds should cost one
revocation to lose.

### 2.1 Pairing

A client needs two values: the server's base URL and a token. They can be typed, or
delivered together by a link the *Readers* page renders after issuing a token:

```
bindery://pair?server=https%3A%2F%2Fbooks.example.com&token=<token>
```

A client registers the `bindery` scheme, and on receiving such a link must show the server
address and ask the person before trusting it. The first request after pairing is
`GET /client/v1/`.

## 3. Resources

### 3.1 `GET /` — the server and the session

```jsonc
{
  "api":     { "version": "1.1" },
  "server":  { "name": "Bindery", "version": "0.9.0" },
  "account": { "displayName": "Sam" },          // null when the server has no name for them
  "device":  { "id": "6f1d…", "name": "Pixel" }, // the token making the request
  "capabilities": ["progress"],
  "telemetry": { "otlp": "https://otlp.example.com" }  // absent unless the operator set one
}
```

`capabilities` names optional parts of this contract the server implements. A client must
not call an optional endpoint whose capability is absent.

`telemetry.otlp`, when present, is the base URL of an OpenTelemetry collector (OTLP over
HTTP: `/v1/logs`, `/v1/metrics`, `/v1/traces`) that the server's operator invites clients
to send their own diagnostics to — battery, sync timings, errors. It is an invitation, not
a requirement, and a client must let its owner decline. Whatever is sent goes to that
collector and not to Bindery, carries no credential, and must not include the device
token, the account, or what is being read: no titles, authors, or book ids.

### 3.2 `GET /library` — has anything changed?

```jsonc
{ "revision": "b1946ac92492d234", "bookCount": 214 }
```

`revision` is an opaque string that changes whenever the shelf does: a book added, removed,
re-downloaded, or re-described. It says nothing about reading positions.

The response carries the revision as an `ETag`; send `If-None-Match` and an unchanged shelf
answers `304` with no body. **This is the request a background sync makes**, and it is
cheap by design — poll it freely.

### 3.3 `GET /books` — the shelf

Query: `page` (0-based, default 0), `size` (default 100, maximum 500).

```jsonc
{
  "revision": "b1946ac92492d234",
  "total": 214,
  "page": 0,
  "pageCount": 3,
  "items": [ /* Book */ ]
}
```

Books are ordered by sort title, then id — a stable order. **`revision` is repeated on
every page**: if it differs from the previous page's, the shelf changed mid-walk and the
client must start again from page 0. A client that has walked every page under one
revision holds the whole shelf, and may delete local books that were not in it.

### 3.4 The `Book` object

```jsonc
{
  "id": "0b0c7c1e-…",
  "revision": "9a0364b9e99bb480",     // changes when anything below does
  "title": "Worm",
  "sortTitle": "Worm",
  "authors": ["Wildbow"],
  "series": { "name": "Parahumans", "index": 1.0 },   // or null
  "summary": "<p>…</p>",              // HTML or text, as the source gave it; or null
  "language": "en",                   // or null
  "tags": ["Web serial"],
  "chapters": 304,                    // or null
  "published": "2011-06-11T00:00:00Z",// or null
  "addedAt":   "2026-08-20T18:12:09Z",
  "updatedAt": "2026-12-06T04:00:11Z",
  "source": { "url": "https://…", "plugin": "wpserial" },   // or null; non-null means "followed"
  "cover": { "href": "/client/v1/books/0b0c…/cover" },      // or null
  "files": [
    {
      "format": "epub",
      "contentType": "application/epub+zip",
      "sizeBytes": 6291456,
      "sha256": "e3b0c442…",          // lowercase hex of the file's bytes
      "href": "/client/v1/books/0b0c…/files/epub"
    }
  ]
}
```

Two rules a client builds its sync on:

1. **A file is identified by its `sha256`.** If the hash a client holds differs from the
   one listed, the book was re-downloaded — a serial gained chapters — and the client
   should fetch the file again. If it matches, there is nothing to fetch, whatever else
   changed.
2. **`revision` covers the whole object.** A changed revision with unchanged file hashes
   means metadata only: refresh the record and the cover, leave the file.

`updatedAt` is the *work's* last update as its source reported it, and is for display. Do
not use it to decide what to fetch.

### 3.5 `GET /books/{id}`

One `Book`, or `404`.

### 3.6 `GET /books/{id}/files/{format}` and `GET /books/{id}/cover`

The bytes. Files answer `Range` requests and carry an `ETag` and `Last-Modified`, so an
interrupted download can resume with `If-Range`. A client should verify a completed file
against `sha256` before replacing the copy it has.

Covers are served as stored; there is no resizing. `404` when the book has none.

## 4. Reading positions (capability `progress`)

Positions are per person and per device token. Each device writes only its own row; a
read returns the **most recent** position across all of that person's devices, so picking
up a book on another device lands where they stopped. Nobody sees anyone else's.

### 4.1 The `Locator`

A position is a locator that any EPUB reader can produce and resolve:

```jsonc
{
  "href": "OEBPS/chapter-012.xhtml",  // the spine item's path inside the EPUB; optional
  "spineIndex": 12,                   // its 0-based position in the spine
  "progression": 0.37,                // 0–1 through that spine item
  "totalProgression": 0.041           // 0–1 through the whole book
}
```

Resolve it in this order: `href` if a spine item has that path (it survives chapters being
added before it); otherwise `spineIndex`; otherwise `totalProgression`. `progression` is a
fraction rather than a page or a character offset because pages depend on the screen and
the font, and offsets on the rendering engine.

### 4.2 The `Position` object

```jsonc
{
  "bookId": "0b0c7c1e-…",
  "locator": { /* Locator */ },       // null when another kind of reader wrote it — see below
  "percentage": 0.041,                // 0–1 through the book; null if unknown
  "readAt": "2026-12-11T22:14:03Z",   // when the person was actually there
  "device": { "id": "6f1d…", "name": "Pixel" },
  "mine": true                        // written by the token making this request
}
```

Positions pushed through the OPDS/kosync endpoint (KOReader) share the same store. Their
position string is that reader's own, so they are returned with `locator: null`; a client
can still offer `percentage`.

### 4.3 `GET /progress`

`{"items": [ /* Position */ ]}` — the most recent position for every book on the shelf
that has one. One request brings a device's "continue reading" list up to date.

### 4.4 `GET /books/{id}/progress`

The most recent `Position` for the book, or `404` when nobody's device has one.

### 4.5 `PUT /books/{id}/progress`

```jsonc
{
  "locator": { "href": "…", "spineIndex": 12, "progression": 0.37, "totalProgression": 0.041 },
  "readAt": "2026-12-11T22:14:03Z"
}
```

Stores this device's position and answers with the book's most recent `Position` — which
is the one just written unless another device was there later.

- **`readAt` is when the reading happened, not when the request was made.** A phone that
  was offline for a day sends the time the page was turned, so it does not overrule a
  tablet that was read since. Omitted, it is the time of the request. A `readAt` in the
  future is clamped to now.
- A device's own row only moves forward in time: a `PUT` with a `readAt` older than what
  that device already stored is accepted and ignored, so retries and reordering are safe.
- `percentage` is taken from `locator.totalProgression`.
- `400` for a locator that is missing, out of range, or longer than 400 characters of
  `href`; `404` for a book not on the shelf.

**Conflict rule, in full:** newest `readAt` wins. There is no merge and no history.

### 4.6 Handing a position to another device

A device with no network can still pass its place to one that has a camera. It shows a
QR code of a link, and the device that scans it opens the book there:

```
bindery://position?book={id}&spine={spineIndex}&p={progression}&t={totalProgression}&at={readAt}&from={device name}
```

- `book`, `spine`, `p`, `t` and `at` are the book's id and the members of a `Locator` and
  its `readAt` (§4.1, §4.5), percent-encoded. `from` is optional and is only for telling
  the person where the place came from.
- The link carries no credential and nothing is sent to the server by showing it. It is
  between two devices of one person: the receiver ignores a `book` that is not on its own
  shelf, and a position older than the one it already holds.
- The receiver adopts the position as its own reading, with the link's `at` as `readAt`,
  and pushes it like any other (§4.5). That is how a place reaches the server on behalf of
  a device that is offline; when that device is next online it sends the same reading
  itself, which changes nothing.

## 5. How a client stays current

This is the loop the contract is designed around. It is guidance, not a requirement.

1. `GET /library` with `If-None-Match`. `304` → skip to step 4.
2. Walk `GET /books`, restarting if `revision` changes between pages.
3. For each book: new or changed `revision` → store the record, refetch the cover. File
   `sha256` differs from the local copy → download, verify, replace atomically, and tell
   the person the book has new content. Books no longer listed → remove.
4. Push positions changed locally since the last sync, then `GET /progress` and adopt any
   position whose `readAt` is newer than the local one.

Reading must never wait on any of this. Everything a client needs to open a book is the
file it already has.

## 6. Changes

- **1.0** — first version.
- **1.1** — the position handoff link (§4.6), and `telemetry` on the session (§3.1).
