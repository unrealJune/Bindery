# Bindery for iPhone, iPad and Mac

A native EPUB reader for a Bindery server. It keeps your shelf on the device, reads it
offline, and keeps it current: when a serial you follow gains chapters, the new file is
there before you open it.

Swift and SwiftUI, one multiplatform target: the same app is a phone app, an iPad app with
a sidebar, and a real Mac app (AppKit-backed, not Catalyst) with its own reader windows and
Settings scene. It is drawn in Liquid Glass, and on iPhone a download shows in the Dynamic
Island and on the Lock Screen as a Live Activity.

It speaks the [Bindery Client API](../../docs/CLIENT-API.md) and nothing else, exactly as
the [Android reader](../android/README.md) does.

## What it does

- **Pairs with one server** by address and device token, typed or from the
  `bindery://pair` link the *Readers* page shows after issuing a token. The token lives in
  the Keychain.
- **Syncs the shelf.** One conditional request says whether anything changed; if it did,
  the app walks the shelf, downloads files whose hash differs, verifies them, and swaps
  them in atomically. Books that left the shelf leave the device.
- **Keeps up on its own.** A background app refresh on iOS, plus whenever the app opens,
  you pull down, or press ⌘R. New chapters raise a notification and a badge on the book.
- **Reads offline.** Opening a book touches only the file on the device.
- **Remembers where you were, everywhere.** Positions are pushed when you pause and pulled
  when you sync; opening a book another device has read further offers to jump there.
- **Highlights and notes.** Select a passage and choose Highlight or Add Note; tap one to
  change its color (yellow, green, blue, pink, purple) or note, or delete it. They are
  listed beside the contents, kept offline, and shared with the person's other devices. A
  passage the author has since rewritten is still listed, marked as no longer in the book.
- **Reads well.** Pages that curl like paper on iPhone and iPad (UIKit's own curl, as Apple
  Books has), slide, or scroll; light, sepia, dark and black themes; eleven typefaces
  including the ones Books offers; size, bold text, line, character, word and paragraph
  spacing, indent, margins, justification and hyphenation, each starting at the book's own;
  a nested table of contents and a search of the whole book; a quiet progress line that
  grows into a scrubber when held or slid along, clicking from step to step with the page
  following, and a back button after any jump; arrow keys, space and
  the scroll wheel on a Mac.
- **Keeps the screen on while you read**, and lets the phone lock three minutes after the
  last page turn, so a book left open doesn't run the battery down.
- **Diagnostics can go to your collector.** If the server names an OpenTelemetry collector
  (`bindery.clientTelemetryOtlp` in the chart, `docs/CLIENT-API.md` §3.1), the app sends it
  OTLP logs as `service.name=bindery-ios` or `bindery-mac`, riding along with a sync: what
  each stretch of reading took from the battery (iPhone and iPad), and what MetricKit reports
  — a day's processor, screen, memory and network use, and crashes, hangs and runaway
  processor use with the stack at fault. It carries a random install id and the device
  model, never the token, the account, or anything about what is read. *Settings → Share
  Diagnostics* turns it off and forgets what was noted.

It reads EPUB 2 and 3, and nothing else, on purpose.

## Building

Needs Xcode 27 or later. Minimum systems are iOS/iPadOS 26.1 and macOS 26.

```bash
cd clients/apple
(cd BinderyKit && swift test)   # EPUB parsing, sync, records — no simulator needed
Tools/build.sh mac              # unsigned Mac build into build/
Tools/build.sh ios              # iPhone simulator build
```

Or open `Bindery.xcodeproj` and run the `Bindery` scheme on any destination. To run on a
real device, set your team under *Signing & Capabilities* for both targets.

To try it without a Bindery server, there is a small stand-in that serves a dozen made-up
books over the Client API:

```bash
python3 Tools/mock-server.py --port 8099      # add --slow to watch downloads
# in the app: server http://localhost:8099, any token
```

A debug build also pairs itself when launched with `BINDERY_SERVER` and `BINDERY_TOKEN`
in its environment.

## How it is put together

```
BinderyKit/                 A Swift package with no UI in it; `swift test` covers it
  Wire.swift, BinderyAPI.swift   The wire types and HTTP client — a transcription of CLIENT-API.md
  Records.swift, Shelf.swift     What this device knows: books, positions, settings; one JSON file
  SyncEngine.swift               The sync loop (CLIENT-API.md §6). One at a time, whoever asks
  Highlights.swift               Highlights, and which chapter each is in by its words (§5.2)
  Zip.swift, XMLTree.swift, Epub.swift   EPUB parsing: spine, contents, locators
  Vault.swift                    The token (Keychain) and where files live
  Diagnostics.swift              What the app notices about itself, and sending it as OTLP logs
  Handoff.swift                  bindery://pair and bindery://position links
Bindery/                    The app
  Resources/marks.js             Finds and draws highlights; the same file as the Android app's
  AppModel.swift                 What the screens share: shelf, sync, pairing, what is open
  Views/                         Reading Now, Library, Search, book page, pairing, settings
  Reader/                        The reader: a WKWebView per chapter, paginated by reader.js
  DownloadIsland.swift           Starts and updates the Live Activity (iOS)
  Metrics.swift                  Takes MetricKit's reports
BinderyWidgets/             The widget extension that draws the Live Activity
Config/                     Info.plists and the Mac sandbox entitlements
Tools/                      build.sh, the mock server, the icon generator
```

Some choices worth knowing:

- **The shelf is a JSON file, not SwiftData.** It is a few hundred small records that are
  rebuilt from the server on demand; a file is easier to reason about and to test.
- **The reader never runs a book's script.** Chapters are served to the web view from the
  EPUB through a private scheme with `script-src 'none'`; the app's own `reader.js` is
  injected by the host. `reader.js` and `reader.css` began as copies of the Android ones
  and add wheel and keyboard handling.
- **Plain HTTP is allowed** (`NSAllowsArbitraryLoads`), because a self-hosted server on a
  home network often has no certificate. Use HTTPS when the server is reachable from
  outside.
- **Diagnostics are stamped with when they are sent**, and say when they happened in
  `occurred_at`. Loki drops lines over an hour older than the newest in their stream, and
  every device shares one; MetricKit's own reports are about the day before. In Grafana:
  `{service_name="bindery-ios"} |= "reading"`, with the fields as structured metadata.
- **The project file is written by hand** and uses folder references, so adding a Swift
  file to a folder is all it takes; there is no generator to run.
