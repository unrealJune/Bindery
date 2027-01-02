# Bindery for Android

A native EPUB reader for a Bindery server. It keeps your shelf on the device, reads it
offline, and keeps it current: when a serial you follow gains chapters, the new file is
on the phone before you open it.

Kotlin, Jetpack Compose, Material 3 Expressive. It speaks the
[Bindery Client API](../../docs/CLIENT-API.md) and nothing else — no OPDS, no scraping of
the web interface — so the same contract can carry a client on any other platform.

## What it does

- **Signs in to one server** in your browser, the way you do on the web (CLIENT-API.md §2.2).
  Each device gets its own token, listed and revocable under *Readers*. A phone paired with
  a token before the app could sign in keeps syncing, but can't add books until it does.
- **Takes shared links.** *Add to Bindery* in any app's share sheet sends a link to the server
  to fetch.
- **Syncs the shelf.** One cheap conditional request says whether anything changed; if it
  did, the app walks the shelf, downloads files whose hash differs, verifies them, and swaps
  them in atomically. Books that left the shelf leave the device.
- **Keeps up on its own.** A background check (hourly, six-hourly, daily, or never), plus
  whenever the app opens or you pull down on the shelf. New chapters raise a notification
  and a badge on the book.
- **Reads offline.** Opening a book touches only the file on the device.
- **Remembers where you were, everywhere.** Positions are pushed when you pause and pulled
  when you sync; opening a book another device has read further offers to jump there.
  Positions KOReader pushed over OPDS are honoured too, as a percentage.
- **Highlights and notes.** Select a passage and choose Highlight or Add note (pages become
  a scroll while you select, so a passage can run over several); tap one to
  change its color (yellow, green, blue, pink, purple) or note, or delete it. They are
  listed beside the contents, kept offline, and shared with the person's other devices. A
  passage the author has since rewritten is still listed, marked as no longer in the book.
- **Reads well.** Paginated or scrolling; themes including one that follows the system's
  dynamic colour; typeface, size, bold text, line, character, word and paragraph spacing,
  first-line indent, margins, justification and hyphenation, each with a way back to the
  book's own; nested contents and a search of the whole book; a quiet page count you can
  hold and slide through the book, with a way back to where you were; volume-key page
  turns; a screen that stays on while you read, and may lock once no page has turned for
  three minutes.
- **Diagnostics can go to your collector.** If the server names an OpenTelemetry collector
  (`bindery.clientTelemetryOtlp` in the chart, `docs/CLIENT-API.md` §3.1), the app sends it
  OTLP logs as `service.name=bindery-android`, riding along with a sync: what each stretch of
  reading took from the battery, crashes with their stack, and Android's own word on other
  ways the app ended (not responding, out of memory, using too much). It carries a random
  install id and the device model, never the token, the account, or anything about what is
  read. *Settings → Share diagnostics* turns it off and forgets what was noted.

It reads EPUB 2 and 3. It does not read PDF, CBZ, or anything else, on purpose.

## Building

```bash
cd clients/android
./gradlew :app:assembleDebug        # app/build/outputs/apk/debug/app-debug.apk
./gradlew :app:testDebugUnitTest    # EPUB parsing, sync mapping — plain JVM tests
```

Needs JDK 17+ and the Android SDK with platform 37.2 (`sdkmanager "platforms;android-37.2"`).

To try it against a server on your own machine, run the host with authentication off and
point the emulator at the host loopback:

```bash
Bindery__Auth__Mode=None dotnet run --project src/Bindery.Host --urls http://0.0.0.0:8080
# in the app: sign in to http://10.0.2.2:8080
```

## How it is put together

```
app/src/main/java/app/bindery/
  data/Api.kt          The wire types and HTTP client — a transcription of CLIENT-API.md
  data/SignIn.kt       Signing in through the browser, and finding the link in shared text
  ShareActivity.kt     The share sheet's *Add to Bindery*
  data/Db.kt           Room: a book row (server's record + what this device knows), a position row
  data/Prefs.kt        Pairing, sync settings, reader settings; where files live
  sync/SyncEngine.kt   The sync loop (CLIENT-API.md §6). One at a time, whoever asks
  sync/SyncWorker.kt   The same loop from WorkManager, and the notifications
  epub/Epub.kt         EPUB parsing: spine, contents, locators. No Android types; JVM-tested
  epub/Passages.kt     Which chapter each highlight is in, by its words (CLIENT-API.md §5.2)
  ui/reader/           The reader: a WebView per chapter, paginated by reader.js
  ui/library, book, pair, settings
app/src/main/assets/reader/   reader.css, reader.js and marks.js, injected into every chapter
```

Things worth knowing before changing it:

- **`marks.js` is shared.** It finds highlights on the page and draws them, and is the same
  file as `clients/apple/Bindery/Resources/marks.js`. Change both; `node --test
  clients/marks.test.mjs` covers it and fails if they differ. Drawing uses the CSS Custom
  Highlight API, so a WebView older than 105 lists highlights without painting them.

- **The reader is a sandbox.** Chapters are served from the zip under a made-up origin
  (`reader.bindery.invalid`). Every other request is refused, and a content-security policy
  allows no script but the reader's own. A book is a document here, not an application.
- **Positions are fractions, not pages.** `spineIndex` + `progression` through that item
  (CLIENT-API.md §4.1). Pages depend on the screen and the font; a fraction means the same
  thing on a phone, a tablet, and a client that does not exist yet. Resolve a stored locator
  with `Epub.resolve`, which prefers the chapter's path so a position survives a serial
  growing.
- **Laying out is not reading.** `reader.js` reports progress with a `byReader` flag. Only
  a reader-caused move is saved, so merely opening a book never stamps its position as
  newer than the one another device holds.
- **A file is its hash.** `BookRow.needsDownload` is `localSha != remoteSha`. Nothing else
  — not dates, not revisions — decides whether to fetch.
- **Nothing blocks reading.** Sync failures are states on the shelf screen, never dialogs,
  and a revoked token stops syncing without touching what is already downloaded.

## Seeing the screens without a device

`ScreensTest` draws every screen with made-up books, light and dark, on the JVM:

```bash
./gradlew :app:testDebugUnitTest --tests "app.bindery.ScreensTest"
open app/build/screens
```

The design follows Material 3 Expressive: emphasized type for headings, connected button
groups for choices, segmented lists for settings, one hero per screen, and the shape
library for jackets of books that have no cover. Check a change here before a phone.
