# Bindery for KOReader

A KOReader plugin that makes an e-ink reader a Bindery device: pair once, and the
person's shelf downloads to a folder, stays up to date, and the reading position follows
them between this reader and the Android app. It speaks the same contract as every other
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
- **The shelf.** Books are kept in a `Bindery` folder, which becomes KOReader's home
  folder. New books arrive, a book whose file changed is replaced, a book taken off the
  shelf is removed. Only EPUBs are fetched.
- **Reading position.** Opening a Bindery book moves to wherever another device left off,
  if that is newer. Closing the book, sleeping the device, and every ten minutes of reading
  record this device's place.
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
  one pure function, `policy.lua`; *Turn Wi-Fi on to sync* sets it to when useful, only
  while charging, or never.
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
| `bindery.koplugin/shelf.lua` | What a sync must download and remove. Pure |
| `bindery.koplugin/locator.lua` | KOReader's xpointer and pages ↔ the API's locator. Pure |
| `bindery.koplugin/telemetry.lua` | The battery and sync record, its summary, and its OTLP form. Pure |
| `bindery.koplugin/policy.lua` | When Wi-Fi may be turned on to sync. Pure |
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
