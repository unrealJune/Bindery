-- Plain LuaJIT tests for the plugin's pure parts:  luajit spec/run.lua  (from clients/koplugin)
package.path = "bindery.koplugin/?.lua;" .. package.path
local Shelf = require("shelf")
local Locator = require("locator")

local passed, failed = 0, 0
local function check(name, ok)
    if ok then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name) end
end
local function near(a, b) return math.abs(a - b) < 1e-9 end

local function book(id, sha, title, formats)
    local files = {}
    for _, format in ipairs(formats or { "epub" }) do
        table.insert(files, { format = format, sha256 = sha, sizeBytes = 10, href = "/client/v1/books/" .. id .. "/files/" .. format })
    end
    return { id = id, title = title or ("Book " .. id), authors = { "A. Writer" }, files = files }
end

-- shelf
do
    local plan = Shelf.plan({}, { book("a", "1"), book("b", "2") })
    check("everything is new on an empty device", #plan.download == 2 and plan.download[1].reason == "new" and #plan.remove == 0)

    plan = Shelf.plan({ a = { sha256 = "1" }, b = { sha256 = "2" } }, { book("a", "1"), book("b", "3") })
    check("a changed file is fetched again", #plan.download == 1 and plan.download[1].book.id == "b" and plan.download[1].reason == "updated")
    check("an unchanged file is left alone", plan.kept == 1)

    plan = Shelf.plan({ a = { sha256 = "1" }, gone = { sha256 = "9" } }, { book("a", "1") })
    check("a book off the shelf is removed", #plan.remove == 1 and plan.remove[1] == "gone" and #plan.download == 0)

    plan = Shelf.plan({}, { book("p", "1", "A PDF", { "pdf" }) })
    check("a book with no epub is skipped", #plan.download == 0 and plan.skipped == 1)

    plan = Shelf.plan({}, { book("m", "1", "Mixed", { "PDF", "EPUB" }) })
    check("the epub is found whatever its case", #plan.download == 1 and plan.download[1].file.format == "EPUB")

    check("nothing listed removes nothing held by mistake", #Shelf.plan(nil, nil).remove == 0)

    -- choosing what is kept on the device
    local two = { book("a", "1"), book("b", "2") }
    local function choosing(held, choice, only_chosen)
        return Shelf.plan(held, two, function(id) return Shelf.wants(id, choice, held, only_chosen) end)
    end
    check("a newly paired device downloads nothing by itself", #choosing({}, nil, true).download == 0)
    check("a device paired before there was a choice still gets everything", #choosing({}, nil, nil).download == 2)
    plan = choosing({}, { a = true, b = false }, true)
    check("only what was ticked arrives", #plan.download == 1 and plan.download[1].book.id == "a" and plan.skipped == 1)
    plan = choosing({ a = { sha256 = "1" }, b = { sha256 = "2" } }, { a = true, b = false }, true)
    check("unticking a book takes it off the device", #plan.remove == 1 and plan.remove[1] == "b" and plan.kept == 1)
    plan = choosing({ b = { sha256 = "old" } }, nil, true)
    check("a book already here is kept and updated", #plan.remove == 0 and #plan.download == 1 and plan.download[1].reason == "updated")
    check("a new book follows the rule for later ones", #choosing({}, { a = false }, false).download == 1 and #choosing({}, { a = false }, true).download == 0)
    check("sizes read like sizes", Shelf.size(0) == "1 KB" and Shelf.size(840000) == "840 KB" and Shelf.size(2340000) == "2.3 MB" and Shelf.size(12400000) == "12 MB")

    local name = Shelf.filename({ id = "6f1d2c3b-aaaa", title = 'What: a "day"/night?', authors = { "N. O. Body" } })
    check("file names lose what FAT refuses", name == "What a day night - N. O. Body [6f1d2c3b].epub")
    check("an untitled book still has a name", Shelf.filename({ id = "12345678" }) == "Untitled [12345678].epub")
    local long = Shelf.filename({ id = "abcdefgh", title = string.rep("é", 100), authors = {} })
    check("a long title is cut on a character boundary", #long < 120 and not long:find("\195%s") and long:match("%[abcdefgh%]%.epub$") ~= nil)
    check("a leading dot does not hide the file", Shelf.filename({ id = "1", title = "...hidden" }):sub(1, 1) == "h")
end

-- locator
do
    check("the spine index comes from the xpointer", Locator.spineOf("/body/DocFragment[12]/body/p[3]/text().45") == 11)
    check("a single-item book is spine 0", Locator.spineOf("/body/DocFragment/body/p[1]") == 0)
    check("anything else has no spine", Locator.spineOf("page 4") == nil and Locator.spineOf(nil) == nil)
    check("a spine item's xpointer round-trips", Locator.spineOf(Locator.fragment(7)) == 7)

    local locator = Locator.make(3, 25, 20, 30, 0.42)
    check("progression is the fraction of the chapter", locator.spineIndex == 3 and near(locator.progression, 0.5) and near(locator.totalProgression, 0.42))
    check("the page comes back", Locator.page(locator, 20, 30) == 25)
    check("another screen's page count scales", Locator.page(locator, 100, 140) == 120)
    check("the end of a chapter stays in it", Locator.page({ progression = 1 }, 20, 30) == 29)
    check("a one-page chapter is its page", Locator.page({ progression = 0.9 }, 5, 6) == 5)
    check("out-of-range input is clamped", near(Locator.make(0, 99, 1, 5, 7).progression, 1) and near(Locator.make(0, 0, 1, 5, -1).totalProgression, 0))

    check("this device's own position is not followed", not Locator.shouldFollow({ mine = true, locator = { totalProgression = 0.9 } }, 0.1))
    check("a different place elsewhere is followed", Locator.shouldFollow({ mine = false, locator = { totalProgression = 0.9 } }, 0.1))
    check("the same place is not", not Locator.shouldFollow({ mine = false, locator = { totalProgression = 0.101 } }, 0.1))
    check("a percentage-only position counts", Locator.shouldFollow({ mine = false, percentage = 0.5 }, 0.1))
    local link = Locator.handoff("6f1d-22", { spineIndex = 4, progression = 0.5, totalProgression = 0.123456 }, "2026-12-13T10:00:00Z", "June's Kindle")
    check("a handoff link carries the place", link == "bindery://position?book=6f1d-22&spine=4&p=0.5000&t=0.1235&at=2026-12-13T10%3A00%3A00Z&from=June%27s%20Kindle")
    check("a handoff link needs no device name", not Locator.handoff("a", { spineIndex = 0 }, "x"):find("from="))

    check("no position is not followed", not Locator.shouldFollow(nil, 0.1) and not Locator.shouldFollow({ mine = false }, 0.1))
end

-- api: the parts that need no network. KOReader's modules are stubbed; nothing is sent.
do
    for _, name in ipairs{ "json", "socket.http", "ltn12", "socket" } do package.preload[name] = function() return {} end end
    package.preload["socketutil"] = function() return { USER_AGENT = "test" } end
    local Api = require("binderyapi")

    check("a bare host gets https", Api.normalize("books.example.com") == "https://books.example.com")
    check("a trailing slash and spaces go", Api.normalize("  http://10.0.0.2:8080/bindery/ ") == "http://10.0.0.2:8080/bindery")
    check("nothing is not an address", Api.normalize("") == nil and Api.normalize(nil) == nil)

    local server, token = Api.parsePairingLink("bindery://pair?server=https%3A%2F%2Fbooks.example.com%2Fb&token=abc%2Bdef_-1\n")
    check("a pairing link gives the server and token", server == "https://books.example.com/b" and token == "abc+def_-1")
    check("a link without a token pairs nothing", Api.parsePairingLink("bindery://pair?server=https%3A%2F%2Fx.example") == nil)
    check("some other text is not a link", Api.parsePairingLink("https://books.example.com") == nil)
end

-- telemetry
do
    local Telemetry = require("telemetry")

    local line = Telemetry.encode({ event = "sync", t = 100, ok = true, seconds = 1.5, title = 'A "quoted"\\ name' })
    local back = Telemetry.decode(line)
    check("a line round-trips", back.event == "sync" and back.t == 100 and back.ok == true and near(back.seconds, 1.5) and back.title == 'A "quoted"\\ name')
    check("keys are written in order", line:find('"event"') < line:find('"ok"') and line:find('"ok"') < line:find('"t"'))
    check("something else is not an event", Telemetry.decode("not json") == nil and Telemetry.decode(nil) == nil)

    local path = os.tmpname()
    local now, battery = 1000, 80
    local telemetry = Telemetry.new{ path = path, clock = function() return now end,
        probe = function() return { battery = battery, charging = false, wifi = true } end }
    telemetry:record("start")
    now, battery = 1000 + 3600, 76; telemetry:record("suspend")
    now, battery = 1000 + 3600 * 11, 75; telemetry:record("resume")
    telemetry:record("sync", { seconds = 4, downloaded = 2, bytes = 2097152, ok = true })
    telemetry:record("sync", { seconds = 1, downloaded = 0, bytes = 0, ok = false })
    telemetry:record("position_sent")
    local events = telemetry:events()
    check("events are read back with the device's state", #events == 6 and events[2].battery == 76 and events[1].wifi == true)

    local summary = Telemetry.summarize(events)
    check("awake drain is per hour awake", near(summary.awake_percent_per_hour, 4) and summary.awake_seconds == 3600)
    check("asleep drain is per hour asleep", near(summary.asleep_percent_per_hour, 0.1) and summary.asleep_seconds == 36000)
    check("syncs are counted with their cost", summary.syncs == 2 and summary.sync_seconds == 5 and summary.sync_failures == 1
        and summary.books_downloaded == 2 and summary.bytes_downloaded == 2097152 and summary.positions_sent == 1)
    check("the summary reads as text", Telemetry.describe(summary):find("0.10%% battery per hour") ~= nil)

    local charging = Telemetry.summarize({
        { event = "suspend", t = 0, battery = 50, charging = false },
        { event = "resume", t = 7200, battery = 90, charging = true },
    })
    check("a stretch on the charger is time, not drain", charging.asleep_seconds == 7200 and charging.asleep_percent_per_hour == nil)

    local restarted = Telemetry.summarize({
        { event = "suspend", t = 0, battery = 50 }, { event = "start", t = 9000, battery = 40 }, { event = "suspend", t = 9600, battery = 39 },
    })
    check("a restart does not count as sleep", restarted.asleep_seconds == 0 and restarted.awake_seconds == 600)

    telemetry.enabled = false
    telemetry:record("ignored")
    check("nothing is written when it is off", #telemetry:events() == 6)
    telemetry:clear()
    check("clearing removes the record", #telemetry:events() == 0 and Telemetry.describe(Telemetry.summarize({})) == "Nothing recorded yet.")
end

-- otlp
do
    local Telemetry = require("telemetry")
    local body = Telemetry.otlp(
        { { event = "sync", t = 1700000000, seconds = 4, ok = true, battery = 71.5, result = "synced" } },
        { ["service.name"] = "bindery-koreader", ["device.id"] = "abc" })
    check("an event is a log record named for it", body:find('"timeUnixNano":"1700000000000000000"', 1, true) ~= nil
        and body:find('"body":{"stringValue":"sync"}', 1, true) ~= nil)
    check("fields become typed attributes", body:find('{"key":"seconds","value":{"intValue":"4"}}', 1, true) ~= nil
        and body:find('{"key":"ok","value":{"boolValue":true}}', 1, true) ~= nil
        and body:find('{"key":"battery","value":{"doubleValue":71.500}}', 1, true) ~= nil
        and body:find('{"key":"result","value":{"stringValue":"synced"}}', 1, true) ~= nil)
    check("the resource names the sender", body:find('"resource":{"attributes":[{"key":"device.id","value":{"stringValue":"abc"}},{"key":"service.name","value":{"stringValue":"bindery-koreader"}}]}', 1, true) ~= nil)
    check("the time is not repeated as an attribute", body:find('"key":"t"', 1, true) == nil)
    check("no events is still a well-formed request", Telemetry.otlp({}, {}):find('"logRecords":[]', 1, true) ~= nil)

    local events = { { event = "a", t = 10 }, { event = "b", t = 10 }, { event = "c", t = 11 }, { event = "d", t = 12 } }
    local batch, cursor = Telemetry.batch(events, nil, 2)
    check("a batch is the oldest unsent events", #batch == 2 and batch[1].event == "a" and cursor.t == 10 and cursor.n == 2)
    batch, cursor = Telemetry.batch(events, cursor, 2)
    check("the next batch carries on after it", #batch == 2 and batch[1].event == "c" and cursor.t == 12 and cursor.n == 1)
    batch = Telemetry.batch(events, cursor, 2)
    check("nothing is sent twice", #batch == 0)
    batch, cursor = Telemetry.batch(events, { t = 10, n = 1 }, 10)
    check("events sharing a second are not skipped", #batch == 3 and batch[1].event == "b")
end

-- policy
do
    local Policy = require("policy")
    local HOUR = 3600
    local function ask(overrides)
        local s = { mode = "smart", reason = "resume", now = 100 * HOUR, wifi_on = false, battery = 80, charging = false,
            pending = false, last_success = 99 * HOUR, last_attempt = 99 * HOUR, failures = 0 }
        for key, value in pairs(overrides or {}) do s[key] = value end
        s.last_success = s.last_success ~= false and s.last_success or nil
        s.last_attempt = s.last_attempt ~= false and s.last_attempt or nil
        local should, why = Policy.shouldConnect(s)
        return should, why
    end
    local function is(overrides, should, why)
        local got, got_why = ask(overrides)
        return got == should and got_why == why
    end

    check("off means off", is({ mode = "off", last_success = false, pending = true }, false, "off"))
    check("Wi-Fi already on is not this rule's business", is({ wifi_on = true, last_success = false }, false, "already_on"))
    check("a fresh shelf is left alone", is({}, false, "fresh"))
    check("a stale shelf is worth a connection on wake", is({ last_success = 90 * HOUR, last_attempt = 90 * HOUR }, true, "stale"))
    check("never synced counts as stale", is({ last_success = false, last_attempt = false }, true, "stale"))
    check("a low battery waits", is({ last_success = false, last_attempt = false, battery = 10 }, false, "low_battery"))
    check("a low battery on the charger does not", is({ last_success = false, last_attempt = false, battery = 10, charging = true }, true, "stale"))
    check("an unknown battery level is not treated as low", is({ last_success = false, last_attempt = false, battery = false }, true, "stale"))
    check("closing a book sends a waiting position", is({ reason = "book_closed", pending = true, last_attempt = 99.4 * HOUR }, true, "pending"))
    check("but not within half an hour of the last try", is({ reason = "book_closed", pending = true, last_attempt = 99.8 * HOUR }, false, "fresh"))
    check("closing a book with nothing to send costs nothing", is({ reason = "book_closed" }, false, "fresh"))
    check("on the charger the shelf is checked hourly", is({ reason = "charging", charging = true, last_success = 98.9 * HOUR, last_attempt = 98.9 * HOUR }, true, "stale"))
    check("on the charger a waiting position goes at once", is({ charging = true, pending = true, last_attempt = 99.99 * HOUR }, true, "pending"))
    check("charging-only mode does nothing off the charger", is({ mode = "charging", last_success = false, last_attempt = false, pending = true }, false, "not_charging"))
    check("charging-only mode works on it", is({ mode = "charging", charging = true, last_success = false, last_attempt = false }, true, "stale"))
    check("a long read sends its place hourly", is({ reason = "reading", in_book = true, pending = true, last_attempt = 98.9 * HOUR }, true, "pending"))
    check("but not more often", is({ reason = "reading", in_book = true, pending = true, last_attempt = 99.5 * HOUR }, false, "fresh"))
    check("waking inside a book sends a waiting place after half an hour", is({ in_book = true, pending = true, last_attempt = 99.4 * HOUR }, true, "pending"))
    check("waking inside a book asks for a newer place after two hours", is({ in_book = true, last_attempt = 97.9 * HOUR }, true, "pull"))
    check("an open book never triggers a shelf check", is({ reason = "reading", in_book = true, last_success = false, last_attempt = false }, false, "fresh"))
    check("failures back off", is({ last_success = false, last_attempt = 99.9 * HOUR, failures = 2 }, false, "backing_off"))
    check("and the backoff ends", is({ last_success = false, last_attempt = 99 * HOUR, failures = 2 }, true, "stale"))
    check("backoff doubles and is capped", Policy.backoff(0) == 0 and Policy.backoff(1) == 900 and Policy.backoff(2) == 1800 and Policy.backoff(20) == 24 * HOUR)
end

-- reading done elsewhere, and "only Bindery"
do
    local Shelf = require("shelf")
    check("an ISO time is read as UTC", Shelf.time("1970-01-01T00:00:00Z") == 0
        and Shelf.time("2026-12-11T22:14:03Z") == 1797027243 and Shelf.time("2024-02-29T12:00:00.5Z") == 1709208000)
    check("nonsense is not a time", Shelf.time("yesterday") == nil and Shelf.time(nil) == nil)

    local held = { a = { path = "/b/A.epub" }, b = { path = "/b/B.epub" }, c = {} }
    local by_path, recent = Shelf.readElsewhere(held, {
        { bookId = "a", readAt = "2026-12-10T10:00:00Z", percentage = 0.25, mine = false },
        { bookId = "b", readAt = "2026-12-11T10:00:00Z", locator = { totalProgression = 0.995 }, mine = true },
        { bookId = "c", readAt = "2026-12-12T10:00:00Z", percentage = 0.5 },
        { bookId = "gone", readAt = "2026-12-12T10:00:00Z", percentage = 0.5 },
        { bookId = "a" },
    })
    check("a position is known by the book's path", by_path["/b/A.epub"].percent == 0.25 and not by_path["/b/A.epub"].finished)
    check("the end of a book is finished", by_path["/b/B.epub"].finished and by_path["/b/B.epub"].mine)
    check("books not on this device are left out", #recent == 2)
    check("the newest reading is first", recent[1].file == "/b/B.epub" and recent[2].file == "/b/A.epub")
    check("no positions is nothing", next((Shelf.readElsewhere(held, nil))) == nil)

    local wanted, undo = Shelf.focus{ plugins_disabled = { opds = true, terminal = true }, start_with = "last" }
    check("focus turns off the other ways of getting books", wanted.plugins_disabled.kosync and wanted.plugins_disabled.calibre
        and wanted.plugins_disabled.terminal and wanted.lock_home_folder == true and wanted.start_with == "filemanager")
    check("it remembers only what it changed", undo.plugins.kosync and not undo.plugins.opds and undo.start_with == "last")
    local back = Shelf.unfocus(wanted, undo)
    check("undoing it leaves the person's own choices", back.plugins_disabled.opds and back.plugins_disabled.terminal
        and back.plugins_disabled.kosync == nil and back.start_with == "last" and back.lock_home_folder == nil)
end

-- nulls
do
    local Api = require("binderyapi")
    local null = function() end
    local cleaned = Api.withoutNulls{ device = { id = "x", name = null }, account = null, items = { { tags = null, title = "T" } } }
    check("a null member is absent", cleaned.device.id == "x" and cleaned.device.name == nil and cleaned.account == nil)
    check("nulls are removed at any depth", cleaned.items[1].title == "T" and cleaned.items[1].tags == nil)
    check("a bare null is nil", Api.withoutNulls(null) == nil and Api.withoutNulls("a") == "a")
end

do
    local Locator = require("locator")
    check("the engine's indexed root step is understood", Locator.spineOf("/body[1]/DocFragment[5]/body[1]/p[19]/text()[1].834") == 4
        and Locator.spineOf("/body[1]/DocFragment/body/p[2]") == 0 and Locator.spineOf("/body[2]/DocFragment[5]") == nil)
end

-- highlights
do
    local H = require("highlights")
    local T0 = os.time{ year = 2026, month = 12, day = 14, hour = 12, min = 0, sec = 0 }
    local ids = 0
    local function options(now)
        return {
            now = now or T0 + 100,
            uuid = function() ids = ids + 1; return "id-" .. ids end,
            describe = function(a)
                return { text = a.text, before = a.before, after = "x", chapter = a.chapter, locator = { spineIndex = 2, progression = 0.5, totalProgression = 0.1 } }
            end,
        }
    end
    local function mark(text, at, more)
        local a = { drawer = "lighten", pos0 = "/body/DocFragment[3]/p.1", pos1 = "/body/DocFragment[3]/p.9", text = text, color = "yellow", datetime = H.toLocal(T0 + (at or 0)) }
        for key, value in pairs(more or {}) do a[key] = value end
        return a
    end

    check("white space and invisible characters do not count", H.squeeze(" a\194\160b\194\173c\226\128\139d\227\128\128e\239\187\191\n\tf") == "abcdef")
    check("other characters survive squeezing", H.squeeze("“é” — 日本…") == "“é”—日本…")
    check("characters are counted, not bytes", H.length("é日a") == 3 and H.firstChars("é日a", 2) == "é日" and H.lastChars("é日a", 2) == "日a")
    check("what follows a passage is found by its squeezed length", H.after("ab cd\nef gh", 4) == "\nef gh")

    local from, to = H.match("onestorytwostorythree", { text = "story", before = "two ", after = "three" })
    check("the surroundings choose between repeats", from == 11 and to == 16)
    from = H.match("onestoryonestoryone", { text = "story", locator = { progression = 0.6 } })
    check("the place decides when the surroundings do not", from == 11)
    check("words that are not there are not found", H.match("abc", { text = "xyz" }) == nil and H.match("abc", { text = " " }) == nil)

    local needles = H.needles("one two three four five\nlast line here")
    check("searches stay within a paragraph", needles[1] == "one two three four five" and needles[2] == "one two three four" and needles[3] == "one")
    needles = H.needles("one two\nthe very last line here", true)
    check("the end is searched from the last paragraph", needles[1] == "the very last line here" and needles[2] == "very last line here" and needles[3] == "here")

    check("every Bindery colour comes back from KOReader as itself", (function()
        for _, color in ipairs{ "yellow", "green", "blue", "pink", "purple" } do
            if H.toBindery(H.toKOReader(color)) ~= color then return false end
        end
        return true
    end)())
    check("KOReader's other colours have a nearest one", H.toBindery("gray") == "yellow" and H.toBindery("olive") == "green" and H.toBindery("cyan") == "blue" and H.toBindery("red") == "pink" and H.toBindery("#123456") == "yellow")

    check("instants are read in any offset", H.instant("1970-01-02T00:00:00Z") == 86400 and H.instant("2026-12-15T04:50:27.5+00:00") == H.instant("2026-12-15T05:50:27.5+01:00")
        and H.iso(H.instant("2024-02-29T23:59:59Z")) == "2024-02-29T23:59:59Z")
    check("local times round-trip", H.fromLocal(H.toLocal(T0)) == T0)

    -- new, unchanged, edited, deleted
    local notes = { mark("a passage", 0, { note = "why" }), { page = "x", datetime = H.toLocal(T0) }, mark("pdf", 1, { pos0 = { x = 1 } }) }
    local links, items = {}, {}
    check("a new highlight is taken", H.collect("b", notes, links, items, options()) and items["id-1"].text == "a passage" and items["id-1"].note == "why"
        and items["id-1"].createdAt == H.iso(T0) and items["id-1"].dirty and items["id-2"] == nil)
    check("looking again changes nothing", not H.collect("b", notes, links, items, options()))
    local sent = H.outgoing(items, 10)
    check("what is sent carries no bookkeeping", #sent == 1 and sent[1].dirty == nil and sent[1].bookId == "b")
    H.settle(items, { { id = "id-1", status = "stored", highlight = { bookId = "b" } } })
    check("once stored it is not sent again", not H.waiting(items) and not H.collect("b", notes, links, items, options()))

    notes[1].color, notes[1].datetime_updated = "green", H.toLocal(T0 + 50)
    check("a colour change is an edit, when it was made", H.collect("b", notes, links, items, options()) and items["id-1"].color == "green" and items["id-1"].modifiedAt == H.iso(T0 + 50))
    H.settle(items, { { id = "id-1", status = "stored", highlight = { bookId = "b" } } })
    notes[1].color = "olive"
    check("a colour that means the same here is not", not H.collect("b", notes, links, items, options()))

    local removed = table.remove(notes, 1)
    check("deleting the annotation deletes the highlight", H.collect("b", notes, links, items, options()) and items["id-1"].deleted and items["id-1"].dirty and links["id-1"] == nil)
    H.settle(items, { { id = "id-1", status = "stored" } })
    check("a deletion the server has is forgotten", items["id-1"] == nil)

    -- a book that is not on the shelf: kept, and tried again next time
    items = { r = { id = "r", bookId = "b", text = "refused", dirty = true, modifiedAt = H.iso(T0) } }
    local refused = {}
    H.settle(items, { { id = "r", status = "not_found" } }, refused)
    check("what the server has no book for stays to be sent", items.r.dirty and #H.outgoing(items, 10) == 1)
    check("but only once in a sync", #H.outgoing(items, 10, refused) == 0)

    -- KOReader's own "reset settings" keeps the annotations and drops what links them
    items = { z = { id = "z", bookId = "b", text = "kept", color = "yellow", locator = {}, modifiedAt = H.iso(T0) } }
    links = {}
    check("resetting a book's settings neither deletes nor doubles", not H.collect("b", { mark("kept", 0) }, links, items, options())
        and links.z ~= nil and not items.z.deleted and not items.z.dirty)

    -- losing the book's settings file is not deleting
    items = { z = { id = "z", bookId = "b", text = "kept", color = "pink", locator = {}, modifiedAt = H.iso(T0) } }
    check("a lost settings file deletes nothing", not H.collect("b", {}, {}, items, options()) and #H.plan("b", {}, {}, items).add == 1)
    check("a passage known to be missing is not looked for again", #H.plan("b", {}, {}, items, { z = true }).add == 0)
    check("another book's highlights stay out of this one", #H.plan("c", {}, {}, items).add == 0)

    -- the same passage, marked twice
    links = {}
    items = { z = { id = "z", bookId = "b", text = "a pass\nage", before = "so ", note = "theirs", color = "yellow", locator = {}, modifiedAt = H.iso(T0 - 50) } }
    H.collect("b", { mark("a passage", 0, { before = "so " }) }, links, items, options())
    check("the same passage from elsewhere is joined, not doubled", links.z ~= nil and items.z.note == "theirs" and not items.z.dirty and next(items, "z") == nil)
    links = {}
    H.collect("b", { mark("a passage", 0, { before = "then " }) }, links, items, options())
    check("the same words somewhere else are another highlight", links.z == nil and next(links) ~= nil)

    -- changes from elsewhere
    local mine = mark("a passage")
    links = { z = { at = mine.datetime, text = "a passage", color = "yellow", modified = T0, known = true } }
    items = { z = { id = "z", bookId = "b", text = "a passage", note = "new", color = "pink", locator = {}, modifiedAt = H.iso(T0 + 60) } }
    check("an edit from elsewhere is not mistaken for one made here", not H.collect("b", { mine }, links, items, options()))
    local plan = H.plan("b", { mine }, links, items)
    check("it is brought here", #plan.update == 1 and plan.update[1].annotation == mine and #plan.add == 0)
    mine.note, mine.datetime_updated = "older", H.toLocal(T0 + 30)
    check("an older edit made here gives way", not H.collect("b", { mine }, links, items, options()) and #H.plan("b", { mine }, links, items).update == 1)
    mine.note, mine.datetime_updated = "newer", H.toLocal(T0 + 90)
    check("a newer one wins", H.collect("b", { mine }, links, items, options()) and items.z.note == "newer" and items.z.dirty)
    H.receive(items, { { id = "z", bookId = "b", deleted = true, modifiedAt = H.iso(T0 + 80) } })
    check("a newer change waiting here outlives an older deletion", items.z.note == "newer")
    H.receive(items, { { id = "Z", bookId = "b", deleted = true, modifiedAt = H.iso(T0 + 95) } })
    plan = H.plan("b", { mine }, links, items)
    check("a deletion from elsewhere removes the annotation", #plan.remove == 1 and plan.remove[1].id == "z" and not H.collect("b", { mine }, links, items, options(T0 + 92)))
    links.z = nil
    H.forget("b", links, items)
    check("and is then forgotten", items.z == nil)

    -- pairing again
    links = { a = { at = mine.datetime, text = "a passage", color = "yellow", modified = T0 }, }
    items = {}
    H.collect("b", { mine }, links, items, options())
    check("a highlight never sent before unpairing is sent after", links.a == nil and H.waiting(items))
    links = { a = { at = mine.datetime, text = "a passage", color = "yellow", modified = T0, known = true } }
    items = {}
    check("one the server knew and no longer lists is left alone", not H.collect("b", { mine }, links, items, options()) and next(items) == nil)

    check("every annotation made here keeps a time of its own", H.freeTime({ mark("a", 0), mark("b", 1) }, T0) == H.toLocal(T0 + 2))
end

-- telemetry: how busy the processor was
do
    local Telemetry = require("telemetry")
    local a = "cpu  100 0 100 800 0 0 0 0 0 0"
    check("an idle stretch reads as idle", Telemetry.busy(a, "cpu  100 0 100 1800 0 0 0 0 0 0") == 0)
    check("a runaway process reads as busy", Telemetry.busy(a, "cpu  100 1000 100 800 0 0 0 0 0 0") == 100)
    check("waiting for the disk is not being busy", Telemetry.busy(a, "cpu  150 0 150 1200 500 0 0 0 0 0") == 10)
    check("no earlier reading, or none at all, is not a figure", Telemetry.busy(nil, a) == nil and Telemetry.busy(a, a) == nil and Telemetry.busy(a, "junk") == nil)
end

-- kindleusb: the call added to KOReader's launcher
do
    local KindleUsb = require("kindleusb")
    local launcher = table.concat({
        "#!/bin/sh",
        "RETURN_VALUE=85",
        'while [ "${RETURN_VALUE}" -eq 85 ]; do',
        "    ko_update_check",
        "",
        '    ./reader.lua "$@" >>crash.log 2>&1',
        "    RETURN_VALUE=$?",
        "done",
        "exit ${RETURN_VALUE}",
        "",
    }, "\n")
    local patched, changed = KindleUsb.patchLauncher(launcher)
    check("the launcher gains the call", changed == true and KindleUsb.isPatched(patched))
    local run = patched:find("RETURN_VALUE=$?", 1, true)
    local hook = patched:find("/var/tmp/bindery-usb.sh", 1, true)
    local done = patched:find("\ndone\n", 1, true)
    check("the call sits inside the restart loop, after KOReader returns", run and hook and done and run < hook and hook < done)
    check("leaving for USB restarts KOReader", patched:find('-eq 86', 1, true) and patched:find("RETURN_VALUE=85; else RETURN_VALUE=0", 1, true))
    check("nothing else in the launcher changes", patched:gsub("    # bindery%-usb.-\n    fi\n", "") == launcher)
    local again, changed_again = KindleUsb.patchLauncher(patched)
    check("patching twice changes nothing", again == patched and changed_again == false)
    check("an unknown launcher is left alone", KindleUsb.patchLauncher("#!/bin/sh\nexec ./reader.lua\n") == nil)
    check("no launcher at all is left alone", KindleUsb.patchLauncher(nil) == nil)

    -- the stock interface coming back underneath
    check("a launcher asked to stop the interface is known", KindleUsb.wantsFrameworkStopped("/bin/sh /var/tmp/koreader.sh --framework_stop"))
    check("one that was not is left alone", not KindleUsb.wantsFrameworkStopped("/bin/sh /var/tmp/koreader.sh --kual") and not KindleUsb.wantsFrameworkStopped(nil))
    local stat = "32448 (cvm (x)) S 32010 32010 32010 0 -1 4202752 9 0 0 0 5 3 0 0 20 0 30 0 47815000 123 456"
    check("a process's age comes from its start and the uptime", near(KindleUsb.processAge(stat, "478250.00 400000.00"), 100))
    check("an unreadable process has no age", KindleUsb.processAge(nil, "1.0 1.0") == nil and KindleUsb.processAge("junk", "1.0") == nil)
    check("no interface running: nothing to do", KindleUsb.frameworkAction(true, nil) == "leave")
    check("one still starting is not stopped yet", KindleUsb.frameworkAction(true, 30) == "wait")
    check("one that has settled is stopped", KindleUsb.frameworkAction(true, 300) == "stop")
    check("one the person wanted running is left", KindleUsb.frameworkAction(false, 300) == "leave")

    -- Amazon's idle services
    check("the services are stopped until the launcher goes", KindleUsb.quietCommand("30139") == "/var/tmp/bindery-quiet.sh 30139 tmd >/dev/null 2>&1")
    check("only plain job names reach the shell", KindleUsb.quietCommand(42, { "tmd", "x; reboot", "$(id)", "rcm" }) == "/var/tmp/bindery-quiet.sh 42 tmd rcm >/dev/null 2>&1")
    check("no launcher, or init, is nothing to wait for", KindleUsb.quietCommand(nil) == nil and KindleUsb.quietCommand("1") == nil and KindleUsb.quietCommand("12; reboot") == nil)
    check("no jobs is no command", KindleUsb.quietCommand(42, {}) == nil)
end

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
