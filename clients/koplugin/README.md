# Bindery for KOReader

A KOReader plugin that makes an e-ink reader a Bindery device: pair once, and the
person's shelf downloads to a folder, stays up to date, and the reading position,
highlights and notes follow them between this reader and their other devices. It speaks the same contract as every other
client, [`docs/CLIENT-API.md`](../../docs/CLIENT-API.md).

It is a plugin, not a fork. KOReader does the reading — rendering, fonts, gestures, the
Kindle's frontlight and sleep — and updates on its own schedule; this adds one thing to it.
It sits happily under [ZenOS](https://github.com/xZenLabs/zen-os) (formerly Zen UI), whose
Library then shows the Bindery folder as the shelf.

## What it does

- **Pairing.** On first start it offers to pair. Type the server address and a device
  token from Bindery's feed tokens page — or avoid the e-ink keyboard: put a file named
  `bindery.pair` containing the `bindery://pair?…` link in the reader's documents folder
  (over USB, or with Quick Share via [kindshare](https://github.com/unrealJune/kindshare))
  and it pairs from that and deletes the file.
- **Choosing books.** Once paired, the shelf is shown as a list to tick, and nothing is
  downloaded until it has been. *Choose books for this device* opens it again: unticking a
  book takes it off the device and leaves it in Bindery. Books added to the shelf later stay
  in Bindery unless *Download books added later, too* is ticked. A device paired before
  there was a choice keeps getting everything until one is made.
- **The shelf.** Books are kept in a `Bindery` folder, which becomes KOReader's home
  folder. A book whose file changed is replaced, a book taken off the shelf is removed. Only
  EPUBs are fetched, in a process of their own, so the device can be used meanwhile;
  *Stop downloading* leaves the rest for the next sync.
- **Setup waits its turn.** Pairing and choosing books start after ZenOS's own guide and
  tour are over, and pick up where they were after a restart.
- **Settings where the interface is.** With ZenOS, Bindery is a section of ZenOS's settings.
  Without it, it is in KOReader's tools menu. ZenOS has no call for adding a section, so
  `zen.lua` adds to what it builds (written against 4.4.2); if that cannot be found, the menu is
  in KOReader's tools as before.
- **Reading position.** Opening a Bindery book moves to wherever another device left off,
  if that is newer. Closing the book, sleeping the device, and every ten minutes of reading
  record this device's place.
- **Highlights and notes, both ways.** A passage marked here, its note and its colour reach
  the person's other devices, and theirs are drawn here, as ordinary KOReader highlights:
  everything KOReader does with a highlight works on them. Highlights made before the
  plugin could do this are sent too. They are found by their words
  (`docs/CLIENT-API.md` §5.2), so a serial that gains a chapter keeps them in place; one
  whose passage the author rewrote stays in Bindery but is not shown here. KOReader's nine
  colours become Bindery's five (orange and gray are yellow, olive is green, cyan is blue),
  and Bindery's pink is KOReader's red. Reflowable books only. Deleting one deletes it
  everywhere; losing the book's KOReader settings does not, and they come back.
- **Only Bindery.** Setup ends by offering to make Bindery the device's whole library: KOReader
  opens on the shelf and stays in it, and its other ways of getting books or syncing a
  place (OPDS, Calibre, cloud storage, news, Wallabag, KOSync) are switched off. *Only
  Bindery on this device* in the menu undoes it, putting back exactly what it changed.
- **Reading done elsewhere shows on Home (with ZenOS).** If ZenOS is installed, the plugin
  registers as one of its book sources: a book read on the phone shows as being read, with
  its percentage, in Home's reading list and on its cover, before it is ever opened here.
- **Offline first.** A place read with no network is kept with the time it was read and
  sent when the device is next online. The server keeps whichever reading is newest by
  that time, so a phone that read further in between is not overruled — the reader moves
  to the phone's place instead.
- **Hand off to a phone.** *Hand off to phone (QR code)* shows this device's place as a QR
  code (`docs/CLIENT-API.md` §4.6). Scanning it with a phone that has the Bindery app
  opens the book there, with neither device needing a network; the phone then carries the
  place to the server.
- **The open book is never swapped.** A new version of the book being read, or its
  removal, waits until the book is closed.
- **Telemetry, on the device only.** Sleep, wake, Wi-Fi, syncs and positions are recorded
  with the battery level to `bindery-telemetry.jsonl` in KOReader's data folder (capped at
  about 1 MB). *Battery and sync report* turns it into battery drain per hour asleep and
  awake and what syncing cost. It can be turned off or cleared.
- **Wi-Fi comes on only when it is worth it, and goes off again.** With Wi-Fi off, the
  plugin turns it on briefly at moments the device is awake anyway — to send a place
  that is waiting (after closing a book or waking the device, at most every half hour;
  hourly during a long read, since a book can stay open for weeks), to ask for a newer
  place when woken inside a book (every two hours), a few times a day to check for new
  books, and hourly on the charger — then turns it off as soon as the sync is done, or
  after 45 seconds if no connection comes. Never below 15% battery off the charger, and
  repeated failures back off up to a day. It never wakes a sleeping device. The rule is
  one pure function, `policy.lua`. It does this silently: KOReader's "Scanning for
  networks…" and "Connecting to…" messages are for connections someone asked for, and the
  status bar's Wi-Fi icon shows the rest; *Turn Wi-Fi on to sync* sets it to when useful, only
  while charging, or never.
- **USB without leaving (Kindle).** Plugged into a computer, it offers to share the
  Kindle's files; *USB file transfer* in the menu does the same. KOReader steps aside —
  it lives on the drive a Kindle hands over, so it cannot stay — the computer gets the
  drive as usual, and ejecting or unplugging brings KOReader straight back. The Kindle's
  own interface is never started. It works by adding a few lines to KOReader's launcher
  (`kindleusb.lua` says which, and puts them back after a KOReader update); the first
  time, KOReader has to be left and opened once more for them to take effect.
- **The Kindle's interface stays stopped.** Started with it stopped (as ZenOS's launcher
  does), KOReader can still end up with it running underneath — Java and a dozen
  services — if it was stopped while still starting. The plugin notices, a minute after
  starting and after each wake, and stops it again. On a Voyage that was the difference
  between about 18% and about 2% of the battery per hour awake.
- **Amazon's transfer service is stopped while reading (Kindle).** `tmd` talks to the
  Kindle's interface; left running with that interface stopped it has been found using the
  whole processor, about 200 mA against 16. The plugin stops it at start and starts it
  again when KOReader's launcher exits (`kindlequiet.sh`).
- **A position is never sent inside a page turn.** It goes once the page has been still
  for a few seconds; the request used to hold the turn for as long as the server took.
- **Telemetry records how busy the processor was** between events (`busy`, a percentage),
  so a process running away with the battery shows in the report.
- **Telemetry can go to your collector.** If the Bindery server names an OpenTelemetry
  collector (`bindery.clientTelemetryOtlp` in the chart, `docs/CLIENT-API.md` §3.1), the
  recorded events are sent to it as OTLP logs under `service.name=bindery-koreader`,
  riding along with a sync that is happening anyway. They carry a random install id and
  the device model — never the token, the account, or anything about what is read. It can
  be turned off on the device.

## Install

Needs a device already running KOReader (on a Kindle: jailbroken, with KOReader installed).

1. Copy the `bindery.koplugin` folder into KOReader's `plugins` directory
   (Kindle: `/mnt/us/koreader/plugins/`).
2. Restart KOReader.
3. Optional, alongside it: `zenos.koplugin` for the interface, and kindshare's
   `kindleap.koplugin` for receiving files over Quick Share.

The server must be reachable from the reader with a feed token and nothing else in the
way: a host that puts a sign-in page in front of `/client/v1` will not work.

## Layout

| File | What it is |
|---|---|
| `bindery.koplugin/main.lua` | The plugin: pairing, the menu, when to sync, when to send a position |
| `bindery.koplugin/binderyapi.lua` | The client API over KOReader's sockets |
| `bindery.koplugin/shelf.lua` | What belongs on this device, and what a sync must download and remove. Pure |
| `bindery.koplugin/downloader.lua` | One download in a process of its own |
| `bindery.koplugin/zen.lua` | Bindery's section in ZenOS's settings, and knowing when its guide is showing |
| `bindery.koplugin/locator.lua` | KOReader's xpointer and pages ↔ the API's locator. Pure |
| `bindery.koplugin/highlights.lua` | KOReader's annotations ↔ the API's highlights: what was made, changed or deleted on which side. Pure |
| `bindery.koplugin/annotator.lua` | The open book's annotations: describing one in words, and finding words in the book |
| `bindery.koplugin/telemetry.lua` | The battery and sync record, its summary, and its OTLP form. Pure |
| `bindery.koplugin/policy.lua` | When Wi-Fi may be turned on to sync. Pure |
| `bindery.koplugin/kindleusb.lua` | Kindle only: the launcher change behind USB file transfer, and when to stop the Kindle's own interface again. Its decisions are pure |
| `bindery.koplugin/usbmode.sh` | Kindle only: run by the launcher while KOReader is away, hands the drive to the computer and takes it back |
| `spec/run.lua` | Tests for the pure parts |

```bash
cd clients/koplugin && luajit spec/run.lua
```

## Not here yet

- Downloads are checked by size, not by SHA-256.
- No cover or shelf view of its own: the folder is browsed with KOReader's (or ZenOS's)
  file browser, so a book not yet downloaded is not shown at all.
- No in-app scanner on Android: the QR code is scanned with the phone's camera, which
  must offer to open `bindery://` links.
- It does not wake the device or its Wi-Fi to sync; a Kindle asleep stays asleep.
- Pairing by a short code shown on the reader would need a new endpoint in the client API.

## The lean build

`tools/lean.sh <unpacked koreader folder> [extra plugin folders…]` turns a stock KOReader
into the Bindery reader. It installs this plugin, removes every bundled plugin except the
seven a reading-only device needs (covers, gestures, statistics, sleep and standby,
frontlight schedules), and marks the build so pairing makes Bindery the whole library
without asking. KOReader's own code is not edited, so a newer KOReader goes through the
same script. Pass ZenOS's and kindshare's plugin folders as extras to include them.

Measured in KOReader's macOS emulator (v2026.07.2 nightly), opening the same book:

| | Plugins started per book opened | Lua memory after opening |
| --- | --- | --- |
| Stock KOReader + this plugin | 33 | about 10.2 MB |
| *Only Bindery* switched on | 26 | about 9.6 MB |
| Lean build | 7 | about 8.2 MB |

Those are counts and memory, not battery: what the lean build saves on a Kindle is for
the telemetry to show.

## Running it without a Kindle

KOReader's macOS and Linux builds run the plugin as it is. With `KO_HOME` pointing at an
empty folder (so nothing of yours is touched), `SDL_VIDEODRIVER=dummy` for no window, and
`tools/harness-patch.lua` copied to `$KO_HOME/patches/2-harness.lua`, a Lua script named
by `KO_HARNESS` can drive it — pair, open a book, take screenshots, quit:

```lua
local H = ...
H.at(6, function() H.shot("shelf") end)   -- seconds after start; saved under $KO_SHOTS
H.quit(8)
```

A local server for it to talk to: `Bindery__Auth__Mode=None dotnet run --project
src/Bindery.Host`, and a `bindery.pair` file in `$KO_HOME` holding a pairing link.
