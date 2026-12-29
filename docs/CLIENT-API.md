# Bindery Client API

**Version 1.3 — normative.** Machine-readable form: [`client-api.openapi.yaml`](client-api.openapi.yaml).
Change this document before changing code, the same as the plugin protocol.

This is the contract between a Bindery server and a *native reading app*: something that
keeps a person's shelf on a device, reads it offline, and keeps it current. The Android app
in `clients/android/` is the first client; the contract is written so that the second one —
on any platform — needs nothing from the first.

It is not OPDS. OPDS (`/opds`) remains the interface for ereaders that browse a catalog and
fetch a file. This API exists because a syncing client needs four things OPDS does not
give it: a cheap answer to "has anything changed?", a content hash per file so it knows
*what* changed, and reading positions and highlights that follow a person across devices.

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

A device token can read the shelf, download its files, and read and write the person's
reading positions and highlights. It cannot change the library, start downloads, or see settings. That boundary
is the same one OPDS has, on purpose: a credential a phone holds should cost one
revocation to lose.

There is one exception, and a person has to grant it: a token obtained by **signing in**
(§2.2) can also **add books** (§7). It still cannot remove or edit one, act on another
person's shelf, or see settings. A token issued under *Readers* never can, and neither can
one issued before this existed.

### 2.1 Pairing

For a client that cannot sign in (§2.2), or has not learned to. The Android app only signs in.

Such a client needs two values: the server's base URL and a token. They can be typed, or
delivered together by a link the *Readers* page renders after issuing a token:

```
bindery://pair?server=https%3A%2F%2Fbooks.example.com&token=<token>
```

It registers the `bindery` scheme, and on receiving such a link must show the server
address and ask the person before trusting it. The first request after pairing is
`GET /client/v1/`.

### 2.2 Signing in

A client that can open a web browser does not need the person to carry a token to it. This
is OAuth's authorization-code flow with PKCE, with Bindery as the authorization server:
the person signs in to Bindery however that server is set up, and the client never sees
their identity provider or needs to be registered with it. These two paths are relative to
the server URL, not to `/client/v1`.

1. The client makes a random `verifier` (43–128 characters of `A–Z a–z 0–9 - _`) and a random
   `state`, keeps both, and opens this page **in the person's browser**, not in a web view:

   ```
   {server}/connect?name=Pixel%209&challenge=<BASE64URL(SHA256(verifier))>&state=<state>
   ```

2. The person signs in if they are not already, sees the device's name and what it will be
   able to do, and chooses to connect it. The browser is sent to

   ```
   bindery://signin?code=<code>&state=<state>
   ```

   The return address is fixed; it is not a parameter. A client must ignore a link whose
   `state` is not the one it is waiting for.

3. The client exchanges the code, which works once and for two minutes:

   ```
   POST {server}/connect/token
   { "code": "<code>", "verifier": "<verifier>" }
   ```

   `200` with `{"token": "<token>"}`, a device token like any other: listed and revocable
   under *Readers*. `400` `invalid_code` for a code that is unknown, used, expired, or not this
   verifier's; start again.

A server older than 1.3 has no `/connect`, and pairing with a token (§2.1) is the only way in.

## 3. Resources

### 3.1 `GET /` — the server and the session

```jsonc
{
  "api":     { "version": "1.3" },
  "server":  { "name": "Bindery", "version": "0.9.0" },
  "account": { "displayName": "Sam" },          // null when the server has no name for them
  "device":  { "id": "6f1d…", "name": "Pixel", "canAddBooks": true }, // the token making the request
  "capabilities": ["progress", "highlights", "ingest"],
  "telemetry": { "otlp": "https://otlp.example.com" }  // absent unless the operator set one
}
```

`capabilities` names optional parts of this contract the server implements. A client must
not call an optional endpoint whose capability is absent.

`device.canAddBooks` says whether *this token* may use `ingest` (§7). When the capability is
there and this is `false` or absent, the way to get it is to sign in (§2.2).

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

## 5. Highlights and notes (capability `highlights`)

A highlight is a passage a person marked, with an optional note. Highlights belong to the
person, not the device: every device of theirs reads and writes the same set, and nobody
else sees them.

### 5.1 The `Highlight` object

```jsonc
{
  "id": "5b7f0c1e-…",                  // a UUID the creating client picks
  "bookId": "0b0c7c1e-…",
  "text": "The passage, exactly as selected.",
  "note": "What the person wrote",     // or null
  "color": "yellow",                   // yellow | green | blue | pink | purple
  "before": "up to 64 characters of the text just before it",   // or null
  "after": "up to 64 characters of the text just after it",     // or null
  "locator": { /* Locator (§4.1) of where the passage starts */ },
  "chapter": "Chapter 12",             // the chapter's title, for display; or null
  "createdAt":  "2026-12-11T22:14:03Z",
  "modifiedAt": "2026-12-12T08:01:40Z",
  "deleted": false
}
```

A deleted highlight is a tombstone: `deleted` is `true`, `text` is empty, and `note`,
`before`, `after` and `chapter` are null. Only its id, book and times still mean anything.

### 5.2 Finding the passage in the book

**The words are the anchor; the locator is a hint.** A serial's file is replaced whenever it
gains a chapter, and engines count characters differently, so no offset is sent. To draw a
highlight, a client:

1. Compares text with **all white space and the characters U+00AD, U+200B, U+200C, U+200D
   and U+FEFF removed** from both sides, case-sensitively. Engines disagree about white
   space between paragraphs and about hyphenation; they agree about everything else.
2. Looks for `text` in the spine item the locator resolves to (§4.1). If it occurs more than
   once, takes the occurrence whose surroundings share the most characters with the end of
   `before` and the start of `after`, and then the one nearest `locator.progression`.
3. If it is not there, may look in the book's other spine items the same way.
4. If it is nowhere, the author changed the passage. The highlight is **kept and listed**
   with its text and note, only not drawn. A client must never delete a highlight because it
   could not find it.

Between blocks (paragraphs, list items), `text` carries a line break. `text` and `note` are
plain text, never HTML, and a client must display them as such.

### 5.3 `GET /highlights` — what has changed

Query: `since` (an opaque cursor, omitted the first time), `size` (default 200, maximum 500).

```jsonc
{
  "items": [ /* Highlight, oldest change first; tombstones included when `since` is given */ ],
  "cursor": "1797035643112",
  "more": false
}
```

Store `cursor` once the items are stored, and send it as `since` next time; while `more` is
true, ask again at once. A highlight changed twice between requests appears once, as it is
now. A cursor the server does not recognise is answered as if none was sent.

Every highlight of the person's is listed, including those for a book no longer on their
shelf. A client shows the ones for books it has and keeps the rest, so that a book put back
on the shelf has its highlights again.

### 5.4 `POST /highlights` — creating, editing, deleting

```jsonc
{
  "items": [
    {
      "id": "5b7f0c1e-…", "bookId": "0b0c7c1e-…",
      "text": "…", "note": null, "color": "yellow",
      "before": "…", "after": "…", "chapter": "…",
      "locator": { /* Locator */ },
      "createdAt": "2026-12-11T22:14:03Z", "modifiedAt": "2026-12-11T22:14:03Z"
    },
    { "id": "9c22…", "deleted": true, "modifiedAt": "2026-12-12T08:05:00Z" }
  ]
}
```

At most 200 items. Every item is a whole highlight or a deletion; there is no partial edit.
The answer is `200` with one result per item, in order, and one bad item does not stop the
others:

```jsonc
{
  "results": [
    { "id": "5b7f0c1e-…", "status": "stored", "highlight": { /* as the server now has it */ } },
    { "id": "9c22…", "status": "not_found" }
  ]
}
```

| `status` | Meaning | The client should |
|---|---|---|
| `stored` | Written, or already exactly so | mark it as sent |
| `superseded` | The server's version is newer | replace its own with `highlight` |
| `not_found` | The book is not on the shelf, or there is nothing here to delete | for a deletion, stop sending it; otherwise **keep it unsent** and send it again with a later sync |
| `invalid` | `message` says why | stop sending it as it is |

- **The newest `modifiedAt` wins**, for edits and deletions alike. `modifiedAt` is when the
  person made the change, not when it was sent. One in the future is clamped to now, and one
  omitted is the time of the request.
- **Sending is idempotent.** A request that timed out can be sent again unchanged.
- **The server's `bookId` stands.** When two books are merged their highlights move to the
  surviving book; an edit sent with the old `bookId` changes the highlight and not its book.
- **Refused is not discarded.** A highlight answered `not_found` may exist nowhere but on the
  device. The book can come back: one removed from the server and filed again from the same
  source has the same `bookId` as before. A client must not mark such a highlight as sent,
  and must not send it twice in one sync.
- **A new highlight for a book that was merged into another** is stored on the surviving book
  when the person holds it, and the answer's `highlight` says which.
- **Nothing written is lost to a later change.** The server keeps the words an edit, a
  deletion or a `superseded` answer replaced, for their owner to bring back on the web.
  Bringing one back is an ordinary change, and devices hear of it as one (§5.3).
- **Before forgetting a server** (unpairing, or pairing with another), a client sends what is
  waiting, and says so if some highlights could not be sent.
- Limits: `text` 1–8191 characters, `note` 8191, `before` and `after` 64 (longer is trimmed
  on the side away from the passage), `chapter` 300 (trimmed).
- `400` for a body that is not a list of items, or has more than 200.
- **A proxy in front of the server must let this `POST` through.** One that admits only
  `GET` and the position `PUT` answers it with its own `404`, and highlights then never leave
  the device. A client that gets `404` here while `GET /highlights` answers is behind such a
  proxy, not talking to an older server, and should say so.

## 6. How a client stays current

This is the loop the contract is designed around. It is guidance, not a requirement.

1. `GET /library` with `If-None-Match`. `304` → skip to step 4.
2. Walk `GET /books`, restarting if `revision` changes between pages.
3. For each book: new or changed `revision` → store the record, refetch the cover. File
   `sha256` differs from the local copy → download, verify, replace atomically, and tell
   the person the book has new content. Books no longer listed → remove.
4. Push positions changed locally since the last sync, then `GET /progress` and adopt any
   position whose `readAt` is newer than the local one.
5. Push highlights changed locally (§5.4), then follow `GET /highlights` from the stored
   cursor (§5.3). A highlight changed here and not yet accepted is never overwritten by one
   that arrives.

Reading must never wait on any of this. Everything a client needs to open a book is the
file it already has.

## 7. Adding books (capability `ingest`)

### 7.1 `POST /ingest`

Asks the server to fetch a web address and put the book on the caller's shelf. It is what a
share sheet calls.

```jsonc
{ "url": "https://example.com/story/1" }
```

| Status | `error` | Meaning |
|---|---|---|
| `202` | | Accepted. The body is `{"id": "<uuid>"}`, naming the download. The same address sent again while it is still being fetched is the same download. |
| `400` | `not_accepted` | Not a web address, or nothing installed can fetch it. `message` says which. |
| `403` | `not_allowed` | This token may not add books. Offer to sign in (§2.2). **Not** a reason to stop syncing: the token is still good for everything else. |

`202` means accepted, not finished: a long serial takes minutes, and a fetch can still fail.
The book arrives the way every book does, through §6.

A proxy that admits only the paths and methods a client used before 1.3 must also let
through this `POST` and the two `/connect` paths.

## 8. Changes

- **1.0** — first version.
- **1.1** — the position handoff link (§4.6), and `telemetry` on the session (§3.1).
- **1.2** — highlights and notes (§5).
- **1.3** — signing in (§2.2), and adding books (§7) for a device that did.
