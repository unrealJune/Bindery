--[[--
Bindery for KOReader.

Pairs this device with a Bindery server (docs/CLIENT-API.md), keeps a folder of the
person's shelf in step with it — new books arrive, updated books are replaced, books
taken off the shelf go — and carries the reading position, highlights and notes between
devices.

Syncing happens when the device is online anyway, when asked for, and at the few moments
`policy.lua` says are worth turning Wi-Fi on for. What could not be sent waits.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local LuaSettings = require("luasettings")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local T = require("ffi/util").template
local _ = require("gettext")

local Annotator = require("annotator")
local Api = require("binderyapi")
local Downloader = require("downloader")
local Highlights = require("highlights")
local KindleUsb = require("kindleusb")
local Locator = require("locator")
local Policy = require("policy")
local Shelf = require("shelf")
local Telemetry = require("telemetry")
local Zen = require("zen")

local Bindery = WidgetContainer:extend{
    name = "bindery",
    settings_file = DataStorage:getSettingsDir() .. "/bindery.lua",
}

-- Shared by the file browser's instance and the reader's: one sync at a time, one store.
local store
local marks -- the person's highlights, in a file of their own: there can be thousands
local syncing = false
local stop_sync -- while books are arriving: stops that
local sync_again = false -- what should be here changed during a sync
local setup_waiting = false
local last_check = 0
local offered_pairing = false
local started_once = false
local window -- set while Wi-Fi is on because this plugin turned it on: { at = …, reason = … }

local UPLOAD_BATCH = 400
local SESSION_EVERY = 24 * 60 * 60

local PLUGIN_VERSION = "0.1.0"
local CHECK_EVERY = 15 * 60   -- seconds between unprompted "has anything changed?" requests
local PUSH_EVERY = 10 * 60    -- seconds between positions sent while reading
-- A position is sent once the page has been still this long, never inside a page turn:
-- the request holds the interface for as long as the server takes to answer.
local PUSH_SETTLE = 4

local function settings()
    if not store then
        store = LuaSettings:open(Bindery.settings_file)
    end
    return store
end

local function marked()
    if not marks then
        marks = LuaSettings:open(DataStorage:getSettingsDir() .. "/bindery-highlights.lua")
    end
    return marks
end

local function cpu_line()
    local file = io.open("/proc/stat", "r")
    if not file then return nil end
    local line = file:read("*l")
    file:close()
    return line
end

local telemetry
local last_cpu
local function record(event, fields)
    if not telemetry then
        telemetry = Telemetry.new{
            path = DataStorage:getDataDir() .. "/bindery-telemetry.jsonl",
            enabled = settings():nilOrTrue("telemetry"),
            probe = function()
                local power = Device:getPowerDevice()
                local cpu = cpu_line()
                local busy = Telemetry.busy(last_cpu, cpu)
                last_cpu = cpu
                return {
                    battery = power:getCapacity(),
                    charging = power:isCharging() and true or false,
                    wifi = NetworkMgr:isWifiOn() and true or false,
                    busy = busy, -- % of the processor used since the last event
                }
            end,
        }
    end
    telemetry:record(event, fields)
end

local function now_iso()
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function say(text, seconds)
    UIManager:show(InfoMessage:new{ text = text, timeout = seconds })
end

local function note(text)
    UIManager:show(Notification:new{ text = text })
end

--- The plugin as it is now: KOReader makes a new one each time a book is opened or closed,
-- and a download outlives several.
local function current()
    for _, name in ipairs{ "apps/reader/readerui", "apps/filemanager/filemanager" } do
        local ui = package.loaded[name] and package.loaded[name].instance
        if ui and ui.bindery then return ui.bindery end
    end
end

--- The file open in the reader, whichever instance of this plugin asks.
local function openFile()
    local ReaderUI = package.loaded["apps/reader/readerui"]
    local document = ReaderUI and ReaderUI.instance and ReaderUI.instance.document
    return document and document.file
end

-- ------------------------------------------------------------ pairing

function Bindery:pairing()
    local data = settings():readSetting("pairing")
    if type(data) == "table" and data.server and data.token then return data end
end

function Bindery:api()
    local pairing = self:pairing()
    return pairing and Api.new(pairing.server, pairing.token)
end

function Bindery:books()
    return settings():readSetting("books") or {}
end

function Bindery:defaultFolder()
    local home = G_reader_settings:readSetting("home_dir") or Device.home_dir or lfs.currentdir()
    return home:gsub("/+$", "") .. "/Bindery"
end

function Bindery:folder()
    return settings():readSetting("folder") or self:defaultFolder()
end

--- Tries a server and token; on success stores them and makes the shelf folder home.
function Bindery:pair(server, token, on_done)
    local api = Api.new(server, token)
    if not api.server or not token or token == "" then
        say(_("That does not look like a server address and a token."))
        return
    end

    NetworkMgr:runWhenOnline(function()
        local session, why = api:session()
        if not session then
            say(why.kind == "unauthorized" and _("The server did not accept that token.") or why.message)
            return
        end

        local folder = self:folder()
        util.makePath(folder)

        local store_ = settings()
        if not self:pairing() then
            -- Nothing arrives until the person has said what should.
            store_:saveSetting("only_chosen", true)
            store_:saveSetting("setup", "choose")
        end
        store_:saveSetting("pairing", {
            server = api.server,
            token = token,
            server_name = session.server and session.server.name or "Bindery",
            account = session.account and session.account.displayName,
            device = session.device and session.device.name,
            telemetry_otlp = type(session.telemetry) == "table" and session.telemetry.otlp or nil,
        })
        store_:saveSetting("session_checked", os.time())
        store_:saveSetting("folder", folder)
        if not store_:has("previous_home") then
            store_:saveSetting("previous_home", G_reader_settings:readSetting("home_dir") or false)
        end
        store_:delSetting("rejected")
        store_:flush()

        -- The shelf is where this device opens — starting now.
        G_reader_settings:saveSetting("home_dir", folder)
        local has_browser, FileManager = pcall(require, "apps/filemanager/filemanager")
        if has_browser and FileManager.instance and FileManager.instance.file_chooser then
            FileManager.instance.file_chooser:changeToPath(folder)
        end

        note(T(_("Paired with %1"), session.server and session.server.name or api.server))
        if on_done then on_done() end
        if store_:has("setup") then self:continueSetup() else self:sync(true) end
    end)
end

--[[--
What is left to ask after pairing, one thing at a time: which books, then whether Bindery
is the whole library (last, because that restarts KOReader and would cut downloads off).

Waits for ZenOS's own guide and tour to finish, and for a book to be closed. What is left
is remembered, so a restart in the middle picks up where it was.
]]
function Bindery:continueSetup(tour_waits)
    local step = settings():readSetting("setup")
    if not step or not self:pairing() or setup_waiting or syncing then return end
    if openFile() then return end -- the file browser asks again when the book is closed

    local welcoming = Zen.welcoming(self.ui)
    tour_waits = (tour_waits or 0) + (welcoming == "tour" and 1 or 0)
    if welcoming and tour_waits < 90 then -- a tour that never starts is not waited for
        setup_waiting = true
        UIManager:scheduleIn(2, function()
            setup_waiting = false
            local plugin = current()
            if plugin then plugin:continueSetup(tour_waits) end
        end)
        return
    end

    if step == "choose" then return self:chooseBooks() end

    settings():delSetting("setup")
    settings():flush()
    if self:lean() then
        -- A build with everything else taken out: there is nothing to ask.
        self:setFocus(true)
    elseif not self:focused() and not settings():isTrue("focus_asked") then
        settings():saveSetting("focus_asked", true)
        settings():flush()
        UIManager:show(ConfirmBox:new{
            text = _("Make Bindery this device's whole library?\n\nThe device will open on your Bindery shelf and stay there, and KOReader's other ways of getting books (OPDS, Calibre, cloud storage, news, progress sync) are switched off. You can undo this in Bindery's settings."),
            ok_text = _("Only Bindery"),
            cancel_text = _("Keep everything"),
            ok_callback = function()
                self:setFocus(true)
                self:askToRestart()
            end,
        })
    end
end

--- The books are chosen, or the question was closed: on to the next one.
function Bindery:chosen()
    if settings():readSetting("setup") == "choose" then
        settings():saveSetting("setup", "focus")
        settings():flush()
    end
end

function Bindery:unpair(remove_books)
    local store_ = settings()
    if remove_books then
        for _, held in pairs(self:books()) do
            if held.path then os.remove(held.path) end
        end
        store_:delSetting("books")
    end
    self:setFocus(false)
    local previous = store_:readSetting("previous_home")
    if previous then
        G_reader_settings:saveSetting("home_dir", previous)
    end
    for _, key in ipairs{ "pairing", "revision", "previous_home", "rejected", "last_sync", "pending", "session_checked", "positions", "focus_asked", "setup", "choice", "only_chosen" } do
        store_:delSetting(key)
    end
    store_:flush()
    for _, key in ipairs{ "items", "cursor" } do marked():delSetting(key) end
    marked():flush()
    elsewhere, recent_elsewhere = nil, nil
    self:refreshBrowser()
end

--- A pairing link left on the device — copied over USB, or sent with Quick Share — pairs
-- without typing a token on an e-ink keyboard. The file is removed once it has been read.
function Bindery:pairingFile()
    local folders = { DataStorage:getDataDir(), Device.home_dir, G_reader_settings:readSetting("home_dir") }
    for _, folder in pairs(folders) do
        for _, name in ipairs{ "bindery.pair", "bindery-pair.txt" } do
            local path = tostring(folder):gsub("/+$", "") .. "/" .. name
            local handle = io.open(path, "r")
            if handle then
                local text = handle:read("*a") or ""
                handle:close()
                local server, token = Api.parsePairingLink(text)
                if server then
                    os.remove(path)
                    return server, token
                end
            end
        end
    end
end

function Bindery:showPairing(touchmenu_instance)
    local pairing = self:pairing()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Pair with Bindery"),
        fields = {
            {
                description = _("Server address, or a whole pairing link"),
                text = pairing and pairing.server or "",
                hint = "https://books.example.com",
            },
            {
                description = _("Device token, from Bindery's feed tokens page"),
                text = "",
                hint = _("Token"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Pair"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        local server, token = Api.parsePairingLink(fields[1])
                        if not server then
                            server, token = fields[1], fields[2]
                        end
                        UIManager:close(dialog)
                        self:pair(server, token, function()
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- ------------------------------------------------------------ the shelf

function Bindery:refreshBrowser()
    local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
    if ok and FileManager.instance then
        FileManager.instance:onRefresh()
    end
end

function Bindery:rejected()
    settings():saveSetting("rejected", true)
    settings():flush()
    say(_("This device is no longer paired with Bindery, so nothing new will arrive. Your books still open. Pair again from the Bindery menu."))
end

function Bindery:wants(id)
    local store_ = settings()
    return Shelf.wants(id, store_:readSetting("choice"), self:books(), store_:isTrue("only_chosen"))
end

--- The whole shelf as a list to tick: which books are kept on this device.
function Bindery:chooseBooks()
    local api = self:api()
    if not api then return self:showPairing() end
    if not NetworkMgr:isOnline() then
        NetworkMgr:runWhenOnline(function() self:chooseBooks() end)
        return
    end

    local waiting = Notification:new{ text = _("Getting your shelf…") }
    UIManager:show(waiting)
    UIManager:forceRePaint()
    local listed, why = api:books()
    UIManager:close(waiting)
    if not listed then
        if why.kind == "unauthorized" then return self:rejected() end
        return say(why.message, 4)
    end

    local held, ticked, books = self:books(), {}, {}
    for _, book in ipairs(listed) do
        local file = Shelf.epub(book)
        if file and book.id then
            books[#books + 1] = { id = book.id, title = book.title, author = book.authors and book.authors[1], size = file.sizeBytes or 0 }
            ticked[book.id] = self:wants(book.id)
        end
    end
    if #books == 0 then
        self:chosen()
        say(_("There are no books on your Bindery shelf yet."), 4)
        return
    end

    local Menu = require("ui/widget/menu")
    local later = not settings():isTrue("only_chosen")
    local applied = false
    local menu

    local function mark(on) return on and "☑  " or "☐  " end
    local function totals()
        local arriving, leaving, bytes, all = 0, 0, 0, true
        for _, book in ipairs(books) do
            if ticked[book.id] and not held[book.id] then
                arriving, bytes = arriving + 1, bytes + book.size
            elseif held[book.id] and not ticked[book.id] then
                leaving = leaving + 1
            end
            all = all and ticked[book.id]
        end
        return arriving, leaving, bytes, all
    end
    local function rows()
        local arriving, leaving, bytes, all = totals()
        local action = _("Done")
        if arriving > 0 then
            action = T(arriving == 1 and _("Download 1 book (%2)") or _("Download %1 books (%2)"), arriving, Shelf.size(bytes))
        elseif leaving > 0 then
            action = T(leaving == 1 and _("Remove 1 book from this device") or _("Remove %1 books from this device"), leaving)
        end
        local items = {
            { text = action, bold = true, action = "apply" },
            { text = all and _("Select none") or _("Select all"), action = all and "none" or "all" },
            { text = mark(later) .. _("Download books added later, too"), action = "later" },
        }
        for index = 1, #books do -- not `_`: it is the translator below
            local book = books[index]
            items[#items + 1] = {
                text = mark(ticked[book.id]) .. (book.title or _("Untitled")) .. (book.author and " · " .. book.author or ""),
                mandatory = held[book.id] and _("on device") or Shelf.size(book.size),
                id = book.id,
            }
        end
        return items
    end
    local function apply()
        applied = true
        local choice = {}
        for _, book in ipairs(books) do choice[book.id] = ticked[book.id] and true or false end
        local store_ = settings()
        store_:saveSetting("choice", choice)
        store_:saveSetting("only_chosen", not later)
        store_:delSetting("revision") -- the shelf is the same; what this device wants of it is not
        self:chosen()
        store_:flush()
        UIManager:close(menu)
        if syncing then
            sync_again = true
            if stop_sync then stop_sync() end
        else
            self:sync(true)
        end
    end

    menu = Menu:new{
        title = _("Books on this device"),
        item_table = rows(),
        is_borderless = true,
        is_popout = false,
        covers_fullscreen = true,
        close_callback = function()
            if applied then return end
            UIManager:close(menu)
            if settings():readSetting("setup") == "choose" then
                self:chosen()
                note(_("Choose books any time in Bindery's settings"))
                self:continueSetup()
            end
        end,
    }
    function menu.onMenuSelect(_menu, item)
        if item.action == "apply" then
            local leaving = select(2, totals())
            if leaving == 0 then
                apply()
            else
                UIManager:show(ConfirmBox:new{
                    text = T(leaving == 1 and _("Remove 1 book from this device?\n\nIt stays in Bindery, with your place and highlights.")
                        or _("Remove %1 books from this device?\n\nThey stay in Bindery, with your place and highlights."), leaving),
                    ok_text = _("Remove"),
                    ok_callback = apply,
                })
            end
            return true
        elseif item.action == "later" then
            later = not later
        elseif item.action then
            for _, book in ipairs(books) do ticked[book.id] = item.action == "all" end
        elseif item.id then
            ticked[item.id] = not ticked[item.id]
        end
        menu.item_table = rows()
        menu:updateItems(nil, true)
        return true
    end
    UIManager:show(menu)
end

--[[--
Brings the folder in step with the server.

Books arrive in the background, one at a time: nothing waits for them.

@param interactive  true when the person asked: say what happened, and connect if needed.
]]
function Bindery:sync(interactive)
    local api = self:api()
    if not api then
        if interactive then self:showPairing() end
        return
    end
    if syncing then
        if interactive then note(_("Still syncing")) end
        return
    end
    if not NetworkMgr:isOnline() then
        if interactive then
            NetworkMgr:runWhenOnline(function() self:sync(true) end)
        end
        return
    end

    syncing = true
    last_check = os.time()
    local store_ = settings()
    local started = os.time()
    local fetched, failed, bytes = 0, 0, 0

    local function finish(message, outcome)
        syncing = false
        stop_sync = nil
        store_:flush()
        record("sync", {
            seconds = os.time() - started, downloaded = fetched, bytes = bytes,
            ok = failed == 0 and outcome ~= "failed", result = outcome or "synced", asked = interactive and true or false,
        })
        if message and interactive then note(message) end
        -- The person may have opened or closed a book since this began.
        local plugin = current() or self
        plugin:afterSync(api, outcome ~= "failed")
        if sync_again then
            sync_again = false
            UIManager:nextTick(function() plugin:sync(true) end)
        else
            plugin:continueSetup()
        end
    end

    local function fail(why)
        finish(nil, "failed")
        if why.kind == "unauthorized" then
            self:rejected()
        elseif interactive then
            say(why.message, 4)
        end
    end

    self:sendPending(api)

    local library, why = api:library(store_:readSetting("revision"))
    if library == nil then return fail(why) end
    store_:delSetting("rejected")
    if library == false then
        store_:saveSetting("last_sync", os.time())
        return finish(_("Your shelf is up to date"), "unchanged")
    end

    local listed
    listed, why = api:books()
    if not listed then return fail(why) end

    local held = self:books()
    local plan = Shelf.plan(held, listed, function(id) return self:wants(id) end)
    local folder = self:folder()
    util.makePath(folder)

    -- The book being read is left alone: taking a file out from under the reader is how
    -- a place gets lost. It is dealt with by the sync after the book is closed.
    local deferred = 0
    local function isOpen(book) return book ~= nil and book.path ~= nil and book.path == openFile() end

    for _, id in ipairs(plan.remove) do
        if isOpen(held[id]) then
            deferred = deferred + 1
        else
            if held[id].path then os.remove(held[id].path) end
            held[id] = nil
        end
    end

    local index = 0
    local stopped = false
    local stop_current

    local function done()
        store_:saveSetting("books", held)
        -- Only a complete pass is remembered as this revision: anything that failed
        -- is asked for again next time.
        if failed == 0 and deferred == 0 and not stopped then
            store_:saveSetting("revision", library.revision)
            store_:saveSetting("last_sync", os.time())
        end
        if fetched > 0 or #plan.remove > 0 then self:refreshBrowser() end

        if stopped then
            finish(_("Stopped. The rest will come with the next sync."), "stopped")
        elseif failed > 0 then
            if interactive then note(T(_("%1 of %2 books could not be downloaded. They will be tried again."), failed, #plan.download)) end
            finish()
        elseif fetched > 0 then
            note(T(fetched == 1 and _("1 book arrived from Bindery") or _("%1 books arrived from Bindery"), fetched))
            finish()
        else
            finish(_("Your shelf is up to date"))
        end
    end

    local function step()
        index = index + 1
        local item = plan.download[index]
        if not item or stopped then return done() end
        if isOpen(held[item.book.id]) then
            deferred = deferred + 1
            return UIManager:nextTick(step)
        end

        local path = folder .. "/" .. Shelf.filename(item.book)
        local partial = path .. ".part"
        stop_current = Downloader.fetch(api, item.file.href, partial, item.file.sizeBytes, function(size, problem)
            stop_current = nil
            local before = held[item.book.id]
            if size and isOpen(before) then
                -- Opened while its new version was on the way.
                os.remove(partial)
                deferred = deferred + 1
                return step()
            end
            if size then
                local placed
                placed, problem = Api.place(partial, path)
                if not placed then size = nil end
            end

            if size then
                if before and before.path and before.path ~= path then os.remove(before.path) end
                held[item.book.id] = {
                    path = path,
                    sha256 = item.file.sha256,
                    revision = item.book.revision,
                    title = item.book.title,
                }
                fetched = fetched + 1
                bytes = bytes + size
                store_:saveSetting("books", held)
                store_:flush()
            elseif problem.kind ~= "stopped" then
                failed = failed + 1
                logger.warn("Bindery: could not download", item.book.id, problem.message)
                if problem.kind == "unauthorized" then
                    finish(nil, "failed")
                    return self:rejected()
                end
            end
            step()
        end)
    end

    stop_sync = function()
        stopped = true
        if stop_current then stop_current() end
    end
    if interactive and #plan.download > 0 then
        note(T(#plan.download == 1 and _("Downloading 1 book in the background") or _("Downloading %1 books in the background"), #plan.download))
    end
    step()
end

--- What rides along with a sync, while the radio is up anyway: the server's current word
-- on telemetry, the telemetry itself, and switching Wi-Fi back off if this plugin is why
-- it is on.
function Bindery:afterSync(api, ok)
    local store_ = settings()

    if ok and os.time() - (store_:readSetting("session_checked") or 0) >= SESSION_EVERY then
        local session = api:session()
        local pairing = self:pairing()
        if session and pairing then
            pairing.telemetry_otlp = type(session.telemetry) == "table" and session.telemetry.otlp or nil
            pairing.server_name = session.server and session.server.name or pairing.server_name
            pairing.device = session.device and session.device.name or pairing.device
            store_:saveSetting("pairing", pairing)
            store_:saveSetting("session_checked", os.time())
        end
    end

    if ok then
        self:syncHighlights(api)
        self:refreshElsewhere(api)
        self:uploadTelemetry()
    end

    if window then self:closeWindow(ok) end
    store_:flush()
end

-- ------------------------------------------------------------ reading done elsewhere

local elsewhere, recent_elsewhere -- path -> what the server knows; newest first

function Bindery:elsewhere()
    if not elsewhere then
        elsewhere, recent_elsewhere = Shelf.readElsewhere(self:books(), settings():readSetting("positions"))
    end
    return elsewhere, recent_elsewhere
end

--- Asks where every book was last read, on any device, so the home screen can show a book
-- started on the phone as one being read. One small request, riding along with a sync.
function Bindery:refreshElsewhere(api)
    local positions = api:positions()
    if not positions then return end
    local kept = {}
    for _, position in ipairs(positions) do
        kept[#kept + 1] = {
            bookId = position.bookId, readAt = position.readAt, mine = position.mine,
            percentage = position.percentage or (type(position.locator) == "table" and position.locator.totalProgression) or nil,
        }
    end
    settings():saveSetting("positions", kept)
    elsewhere, recent_elsewhere = nil, nil
    local sources = self:zen()
    if sources then pcall(sources.statusChanged) end
end

--[[--
ZenOS, when it is installed, asks registered "book sources" what they know about a book.
Bindery answers for the books on its shelf: how far they were read on another device, and
which were read there lately, so Home's reading list is the person's and not the device's.
Without ZenOS this does nothing.
]]
function Bindery:zen()
    if self.zen_sources ~= nil then return self.zen_sources or nil end
    local ok, sources = pcall(require, "common/book_sources")
    if not ok or type(sources) ~= "table" or type(sources.register) ~= "function" then
        return nil -- not there, or not loaded yet: asked again next time
    end

    local plugin = self
    local function mine(path)
        local folder = plugin:folder()
        return type(path) == "string" and path:sub(1, #folder + 1) == folder .. "/"
    end
    local registered = pcall(sources.register, "bindery", {
        books = function() return {} end, -- they are files; ZenOS's own scan lists them
        owns = mine,
        status = function(path)
            if not mine(path) then return nil end
            local known = plugin:elsewhere()[path]
            if not known then return nil end
            return {
                status = known.finished and "complete" or "reading",
                percent_finished = known.percent,
                finished_at = known.finished and known.time or nil,
            }
        end,
        history = function()
            local _, recent = plugin:elsewhere()
            return recent
        end,
    })
    self.zen_sources = registered and sources or false
    return registered and sources or nil
end

-- ------------------------------------------------------------ only Bindery

--- True in a build made by tools/lean.sh, where Bindery is the only way to get books.
function Bindery:lean()
    return self.path ~= nil and lfs.attributes(self.path .. "/lean", "mode") == "file"
end

function Bindery:focused()
    return settings():has("focus_undo")
end

--- Makes Bindery the whole library (or stops): the shelf folder is where the device
-- opens and stays, and the other ways of getting books are switched off.
function Bindery:setFocus(on)
    local store_ = settings()
    local current = {
        plugins_disabled = G_reader_settings:readSetting("plugins_disabled"),
        lock_home_folder = G_reader_settings:readSetting("lock_home_folder"),
        start_with = G_reader_settings:readSetting("start_with"),
    }
    local wanted
    if on then
        if self:focused() then return end
        local undo
        wanted, undo = Shelf.focus(current)
        store_:saveSetting("focus_undo", undo)
    else
        local undo = store_:readSetting("focus_undo")
        if not undo then return end
        wanted = Shelf.unfocus(current, undo)
        store_:delSetting("focus_undo")
    end
    store_:flush()

    for _, key in ipairs{ "lock_home_folder", "start_with" } do
        if wanted[key] == nil then G_reader_settings:delSetting(key) else G_reader_settings:saveSetting(key, wanted[key]) end
    end
    G_reader_settings:saveSetting("plugins_disabled", wanted.plugins_disabled)
    G_reader_settings:flush()
    record("focus", { on = on and true or false })
end

function Bindery:askToRestart()
    if type(UIManager.askForRestart) == "function" then
        UIManager:askForRestart(_("KOReader needs to restart to finish this."))
    else
        say(_("Restart KOReader to finish this."), 4)
    end
end

--- Sends what has been recorded since the last upload to the collector the server
-- named (docs/CLIENT-API.md §3.1). Only ever called when already online.
function Bindery:uploadTelemetry()
    local store_ = settings()
    local pairing = self:pairing()
    local endpoint = pairing and pairing.telemetry_otlp
    if not endpoint or not telemetry or not store_:nilOrTrue("telemetry") or not store_:nilOrTrue("telemetry_upload") then
        return
    end

    local install = store_:readSetting("install_id")
    if not install then
        math.randomseed(os.time() + math.floor(os.clock() * 1000000))
        install = string.format("%08x%08x", math.random(0, 0x7fffffff), math.random(0, 0x7fffffff))
        store_:saveSetting("install_id", install)
    end

    local batch, cursor = Telemetry.batch(telemetry:events(), store_:readSetting("uploaded"), UPLOAD_BATCH)
    if #batch == 0 then return end

    -- What is sending, never who: no token, no account, nothing about what is being read.
    local body = Telemetry.otlp(batch, {
        ["service.name"] = "bindery-koreader",
        ["service.version"] = PLUGIN_VERSION,
        ["device.model.name"] = tostring(Device.model or "unknown"),
        ["device.id"] = install,
    }, "bindery.koplugin")

    if Api.post(endpoint:gsub("/+$", "") .. "/v1/logs", body) then
        store_:saveSetting("uploaded", cursor)
    end
end

-- ------------------------------------------------------------ turning Wi-Fi on to sync

function Bindery:wifiMode()
    return settings():readSetting("auto_wifi") or "smart"
end

--[[--
Turns Wi-Fi on without saying so. Nobody asked for this connection, so nobody is told about
it: the status bar's Wi-Fi icon is enough.

KOReader announces "Scanning for networks…" and "Connecting to…" in the middle of the
screen even when the connection is not interactive.
]]
local function connectQuietly(connected)
    if NetworkMgr._zen_nonblocking_wifi then
        -- ZenOS connects in the background, and in silence when told it is not interactive.
        return NetworkMgr:toggleWifiOn(connected, nil, false)
    end

    local show, close = UIManager.show, UIManager.close
    local unsaid = {}
    UIManager.show = function(manager, widget, ...)
        if getmetatable(widget) == InfoMessage then
            unsaid[widget] = true
            return
        end
        return show(manager, widget, ...)
    end
    UIManager.close = function(manager, widget, ...)
        if widget and unsaid[widget] then return end
        return close(manager, widget, ...)
    end
    local ok, problem = pcall(NetworkMgr.enableWifi, NetworkMgr, connected, false)
    UIManager.show, UIManager.close = show, close
    if not ok then logger.warn("Bindery: could not turn Wi-Fi on", problem) end
end

--[[--
Turns Wi-Fi on for a sync when `Policy` says it is worth it, and off again after.

Only ever called when the device is awake for some other reason — a book was closed, it
was woken, it was put on the charger. Nothing here wakes a sleeping device.
]]
function Bindery:autoSync(reason)
    if not self:pairing() or settings():isTrue("rejected") or syncing or window then return end

    local in_book = self.ui ~= nil and self.ui.document ~= nil and self:openBook() ~= nil

    if NetworkMgr:isOnline() then
        if in_book then return end -- already online: push and pull happen on their own
        return self:syncIfDue()
    end

    local store_ = settings()
    local power = Device:getPowerDevice()
    local pending = store_:readSetting("pending")
    local should, why = Policy.shouldConnect{
        mode = self:wifiMode(),
        reason = reason,
        in_book = in_book,
        now = os.time(),
        wifi_on = NetworkMgr:isWifiOn() and true or false,
        battery = power:getCapacity(),
        charging = power:isCharging() and true or false,
        pending = (type(pending) == "table" and next(pending) ~= nil) or Highlights.waiting(self:highlights()),
        last_success = store_:readSetting("last_sync"),
        last_attempt = store_:readSetting("auto_attempt"),
        failures = store_:readSetting("auto_failures") or 0,
    }
    if not should then return end

    window = { at = os.time(), reason = reason }
    local mine = window
    store_:saveSetting("auto_attempt", window.at)
    store_:flush()
    record("wifi_auto_on", { reason = reason, why = why })

    connectQuietly(function()
        if window ~= mine then return end
        if in_book then
            -- A book is open: exchange its position and nothing else. Downloads would
            -- hold up page turns, and the shelf can wait until the book is closed.
            self:pull(false)
            self:uploadTelemetry()
            return self:closeWindow(true)
        end
        last_check = 0
        self:sync(false)
        -- A sync that could not start (the connection is there but the internet is not)
        -- never reaches afterSync; the watchdog below closes the window instead.
    end)

    UIManager:scheduleIn(Policy.GIVE_UP_AFTER, function()
        if window == mine and not syncing then self:closeWindow(false) end
    end)
end

function Bindery:closeWindow(ok)
    local opened = window
    window = nil
    if not opened then return end

    local store_ = settings()
    store_:saveSetting("auto_failures", ok and 0 or ((store_:readSetting("auto_failures") or 0) + 1))
    record("wifi_auto_off", { seconds = os.time() - opened.at, ok = ok and true or false, reason = opened.reason })
    NetworkMgr:disableWifi(nil, false)
end

--- A quiet check, at most every CHECK_EVERY seconds, and only when already online.
function Bindery:syncIfDue()
    if self:pairing() and not settings():isTrue("rejected")
        and os.time() - last_check >= CHECK_EVERY and NetworkMgr:isOnline() then
        self:sync(false)
    end
end

-- ------------------------------------------------------------ reading positions

--- The id of the Bindery book open in this reader, or nil.
function Bindery:openBook()
    if not self.ui or not self.ui.document then return nil end
    local file = self.ui.document.file
    for id, held in pairs(self:books()) do
        if held.path == file then return id end
    end
end

--- Where the reader is, as a locator. Reflowable books only: that is what a locator is for.
function Bindery:place()
    local ui = self.ui
    if not ui or not ui.rolling or not ui.document then return nil end

    local xpointer = ui.rolling:getLastProgress()
    local total = ui.rolling:getLastPercent() or 0
    local spine = Locator.spineOf(xpointer)
    if not spine then
        return { spineIndex = 0, progression = 0, totalProgression = total }
    end

    local first, after = self:fragmentPages(spine)
    local page = ui.document:getCurrentPage() or first
    return Locator.make(spine, page, first, after, total)
end

--- The first page of a spine item and of the one after it, on this screen.
function Bindery:fragmentPages(spine)
    local document = self.ui.document
    local count = document:getPageCount() or 1

    local function page_of(index)
        local ok, page = pcall(document.getPageFromXPointer, document, Locator.fragment(index))
        if ok and type(page) == "number" and page >= 1 then return page end
    end

    local first = page_of(spine) or 1
    local after = page_of(spine + 1)
    if not after or after <= first then after = count + 1 end
    return first, after
end

function Bindery:sendPending(api)
    local pending = settings():readSetting("pending")
    if type(pending) ~= "table" then return end
    for id, entry in pairs(pending) do
        local sent, why = api:record(id, entry.locator, entry.read_at)
        if sent or (why and why.kind == "not_found") then
            pending[id] = nil
            if sent then record("position_sent") end
        elseif why and why.kind ~= "server" then
            break -- offline or refused: nothing else will get through either
        end
    end
    settings():saveSetting("pending", next(pending) and pending or nil)
end

--- Remembers where the reader is and sends it if the device is online. Never connects.
function Bindery:push()
    local id = self:openBook()
    local api = self:api()
    local locator = id and self:place()
    if not api or not locator then return end

    local pending = settings():readSetting("pending") or {}
    pending[id] = { locator = locator, read_at = now_iso() }
    settings():saveSetting("pending", pending)
    self.last_push = os.time()

    if NetworkMgr:isOnline() and not settings():isTrue("rejected") then
        self:sendPending(api)
    end
    settings():flush()
end

--- Moves to where another device left off, when that is newer than here.
function Bindery:pull(interactive)
    local id = self:openBook()
    local api = self:api()
    if not id or not api or not self.ui.rolling then return end
    if not NetworkMgr:isOnline() then
        if interactive then NetworkMgr:runWhenOnline(function() self:pull(true) end) end
        return
    end

    -- Send what this device read while it was offline first. The server keeps whichever
    -- reading is newest by when it happened, so if another device has read further since,
    -- that is what comes back below — and if not, this device's own place does.
    self:sendPending(api)
    self:syncHighlights(api)

    local remote, why = api:position(id)
    if remote == nil then
        if interactive then say(why.message, 3) end
        return
    end

    local here = self.ui.rolling:getLastPercent() or 0
    if remote == false or not Locator.shouldFollow(remote, here) then
        if interactive then note(_("Already at the newest position")) end
        return
    end

    local locator = remote.locator
    if type(locator) == "table" and type(locator.spineIndex) == "number" then
        local first, after = self:fragmentPages(locator.spineIndex)
        self.ui:handleEvent(Event:new("GotoPage", Locator.page(locator, first, after)))
    else
        self.ui:handleEvent(Event:new("GotoPercent", (remote.percentage or 0) * 100))
    end

    local device = remote.device and remote.device.name
    note(device and T(_("Moved to where you were on %1"), device) or _("Moved to where you left off"))
end

-- ------------------------------------------------------------ highlights and notes

local HIGHLIGHTS_AT_ONCE = 200 -- the API's limit on one request

function Bindery:highlights()
    local items = marked():readSetting("items")
    if type(items) ~= "table" then
        items = {}
        marked():saveSetting("items", items)
    end
    return items
end

--- What is known about the highlights of the open book, kept in its own settings file so
-- that it is never separated from the annotations it describes.
function Bindery:bookMarks()
    local state = self.ui.doc_settings:readSetting("bindery_highlights")
    if type(state) ~= "table" then state = {} end
    state.links = state.links or {}
    state.missing = state.missing or {}
    self.ui.doc_settings:saveSetting("bindery_highlights", state)
    return state
end

local function uuid()
    local bytes
    local source = io.open("/dev/urandom", "rb")
    if source then
        bytes = source:read(16)
        source:close()
    end
    if not bytes or #bytes < 16 then
        bytes = ""
        for _ = 1, 16 do bytes = bytes .. string.char(math.random(0, 255)) end
    end
    local b = { bytes:byte(1, 16) }
    b[7] = b[7] % 16 + 64
    b[9] = b[9] % 64 + 128
    return string.format("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x", unpack(b))
end

--- Takes what was highlighted, edited or deleted in the open book since the last look.
function Bindery:collectHighlights()
    local id = self:pairing() and self:openBook()
    local annotator = id and Annotator.new(self.ui)
    if not annotator then return end
    local changed = Highlights.collect(id, annotator:list(), self:bookMarks().links, self:highlights(), {
        now = os.time(),
        uuid = uuid,
        describe = function(annotation) return annotator:describe(annotation) end,
    })
    if changed then marked():flush() end
    return changed
end

--- Makes the open book show the highlights made on other devices.
function Bindery:showHighlights()
    if self.showing then return end
    local id = self:pairing() and self:openBook()
    local annotator = id and Annotator.new(self.ui)
    if not annotator then return end

    -- What was done here first: it may be newer than what is about to be shown.
    self:collectHighlights()

    local document = self.ui.document
    local items, state = self:highlights(), self:bookMarks()
    local links = state.links

    local function quietly(change, ...)
        self.applying = true
        local ok, result = pcall(change, annotator, ...)
        self.applying = false
        if not ok then logger.warn("Bindery: could not change a highlight", result) end
        return ok and result or nil
    end
    local function link(item, annotation)
        links[item.id] = {
            at = annotation.datetime, text = annotation.text, note = item.note, color = Highlights.toBindery(annotation.color),
            modified = Highlights.instant(item.modifiedAt), known = not item.dirty or nil,
        }
    end

    -- A new version of the file moves everything: each highlight is checked against the
    -- words it should cover, and looked for again if it no longer does.
    local held = self:books()[id]
    if state.file ~= held.sha256 then
        if state.file then
            for mark, annotation in pairs(Highlights.claim(annotator:list(), links)) do
                local item = items[mark]
                if item and not item.deleted and not annotator:holds(annotation, item.text) then
                    quietly(annotator.remove, annotation)
                    links[mark] = nil
                end
            end
        end
        state.file, state.missing = held.sha256, {}
    end

    local plan = Highlights.plan(id, annotator:list(), links, items, state.missing)
    for _, gone in ipairs(plan.remove) do
        quietly(annotator.remove, gone.annotation)
        links[gone.id] = nil
    end
    for _, change in ipairs(plan.update) do
        quietly(annotator.update, change.annotation, change.item)
        link(change.item, change.annotation)
    end
    Highlights.forget(id, links, items)
    if #plan.remove + #plan.update > 0 then annotator:redraw() end
    if #plan.add == 0 then return end

    -- One passage per turn of the event loop: each is a search through the book.
    self.showing = true
    local index, drawn = 0, 0
    local function step()
        index = index + 1
        local item = plan.add[index]
        if not item or self.ui.document ~= document or not self.ui.annotation then
            self.showing = nil
            if drawn > 0 and self.ui.document == document then annotator:redraw() end
            return
        end
        if items[item.id] == item and not item.deleted and not links[item.id] then
            local annotation = quietly(annotator.add, item)
            if annotation then
                link(item, annotation)
                drawn = drawn + 1
            else
                -- The author changed it. It stays in Bindery; this file has nowhere to show it.
                state.missing[item.id] = true
            end
        end
        UIManager:nextTick(step)
    end
    UIManager:nextTick(step)
end

--- Sends what is waiting, then takes in what changed. Quiet: it rides along with requests
-- that report their own problems, and a server without highlights just says 404.
function Bindery:syncHighlights(api)
    self:collectHighlights()
    local items = self:highlights()
    local store_ = marked()

    local refused = {}
    while true do
        local batch = Highlights.outgoing(items, HIGHLIGHTS_AT_ONCE, refused)
        if #batch == 0 then break end
        local results = api:sendHighlights(batch)
        if not results or #results == 0 then break end
        Highlights.settle(items, results, refused)
        if #batch < HIGHLIGHTS_AT_ONCE then break end
    end

    while true do
        local page = api:highlights(store_:readSetting("cursor"))
        if not page or not page.cursor then break end
        Highlights.receive(items, page.items)
        store_:saveSetting("cursor", page.cursor)
        if not page.more then break end
    end
    store_:flush()
    self:showHighlights()
end

--- A highlight was made, edited or deleted: send it soon, if that costs no connection.
function Bindery:onAnnotationsModified()
    if self.applying or not self:openBook() then return end
    if not self.send_highlights then
        self.send_highlights = function()
            if not self.ui.document then return end
            self:collectHighlights()
            local api = self:api()
            if api and NetworkMgr:isOnline() and not settings():isTrue("rejected") then self:syncHighlights(api) end
        end
    end
    UIManager:unschedule(self.send_highlights)
    UIManager:scheduleIn(5, self.send_highlights)
end

--- KOReader is about to write the book's settings, annotations among them: what is known
-- about those goes in the same write.
function Bindery:onSaveSettings()
    if self.ui.document then self:collectHighlights() end
end

-- ------------------------------------------------------------ KOReader's side

--- Shows this device's place as a QR code, for a phone to pick up with no network at all
-- (docs/CLIENT-API.md §4.6). The place is also queued, so it reaches the server whenever
-- this device is next online, whether or not anything scans the code.
function Bindery:handOff()
    local id = self:openBook()
    local locator = id and self:place()
    if not locator then
        say(_("Open a Bindery book first."))
        return
    end
    self:push()

    local pairing = self:pairing()
    local link = Locator.handoff(id, locator, now_iso(), pairing and pairing.device)
    local QRMessage = require("ui/widget/qrmessage")
    local Screen = Device.screen
    local side = math.floor(math.min(Screen:getWidth(), Screen:getHeight()) * 0.8)
    UIManager:show(QRMessage:new{ text = link, width = side, height = side })
    record("handoff_shown")
end

function Bindery:init()
    if not started_once then
        started_once = true
        record("start")
        -- KOReader's launcher is replaced by its updates: keep our call in it.
        if Device:isKindle() then
            local state = KindleUsb.install(lfs.currentdir())
            if state ~= "ready" then logger.info("Bindery: USB launcher hook:", state) end
            UIManager:scheduleIn(60, function() self:quietFramework() end)
            if KindleUsb.quietServices(self.path) then record("services_quieted") end
        end
    end
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)

    if self.ui.document then return end -- the reader: onReaderReady takes it from here

    -- The file browser: pair on first run, then keep the shelf fresh.
    UIManager:scheduleIn(2, function()
        self:joinZen()
        if self:pairing() then
            self:zen()
            if settings():has("setup") then self:continueSetup() else self:autoSync("browser") end
            return
        end
        self:offerPairing()
    end)
end

--- Pairs from a file left on the device, or asks — once ZenOS has finished introducing itself.
function Bindery:offerPairing(tour_waits)
    if self:pairing() or openFile() then return end
    local welcoming = Zen.welcoming(self.ui)
    tour_waits = (tour_waits or 0) + (welcoming == "tour" and 1 or 0)
    if welcoming and tour_waits < 90 then
        if setup_waiting then return end
        setup_waiting = true
        UIManager:scheduleIn(2, function()
            setup_waiting = false
            local plugin = current()
            if plugin then plugin:offerPairing(tour_waits) end
        end)
        return
    end
    local server, token = self:pairingFile()
    if server then
        self:pair(server, token)
    elseif not offered_pairing then
        offered_pairing = true
        UIManager:show(ConfirmBox:new{
            text = _("Pair this device with your Bindery server? Your shelf will download here and stay up to date."),
            ok_text = _("Pair"),
            cancel_text = _("Not now"),
            ok_callback = function() self:showPairing() end,
        })
    end
end

function Bindery:onDispatcherRegisterActions()
    Dispatcher:registerAction("bindery_sync", { category = "none", event = "BinderySync", title = _("Bindery: sync shelf"), general = true })
    Dispatcher:registerAction("bindery_handoff", { category = "none", event = "BinderyHandOff", title = _("Bindery: hand off to phone (QR)"), reader = true })
    Dispatcher:registerAction("bindery_pull", { category = "none", event = "BinderyPull", title = _("Bindery: go to newest position"), reader = true })
end

function Bindery:onBinderySync()
    self:sync(true)
    return true
end

function Bindery:onBinderyHandOff()
    self:handOff()
    return true
end

function Bindery:onBinderyPull()
    self:pull(true)
    return true
end

function Bindery:onReaderReady()
    if not self:openBook() then return end
    record("book_opened")
    -- After the reader has drawn its first page, so the jump is seen as one.
    UIManager:scheduleIn(1, function()
        self:showHighlights()
        self:pull(false)
    end)
end

function Bindery:onPageUpdate()
    if self.push_waiting then
        -- Still turning pages: keep waiting for one that stays.
        UIManager:unschedule(self.push_waiting)
        UIManager:scheduleIn(PUSH_SETTLE, self.push_waiting)
        return
    end
    if self.last_push and os.time() - self.last_push < PUSH_EVERY then return end
    if not self.last_push then
        self.last_push = os.time() -- opening a book is not reading it
        return
    end
    if not self:openBook() then return end
    self.last_push = os.time()
    self.push_waiting = function()
        self.push_waiting = nil
        if not self.ui.document or not self:openBook() then return end
        self:push()
        -- A book can stay open for weeks: do not wait for it to be closed.
        self:autoSync("reading")
    end
    UIManager:scheduleIn(PUSH_SETTLE, self.push_waiting)
end

function Bindery:cancelWaitingPush()
    if self.push_waiting then
        UIManager:unschedule(self.push_waiting)
        self.push_waiting = nil
    end
end

function Bindery:onCloseDocument()
    if self.send_highlights then UIManager:unschedule(self.send_highlights) end
    self:cancelWaitingPush() -- the close sends the place itself
    if self:openBook() then self:push() end
    record("book_closed")
    -- Anything that arrived for the shelf while reading — including a new version of
    -- this very book — is fetched once the file is no longer open.
    UIManager:scheduleIn(3, function()
        last_check = 0
        self:autoSync("book_closed")
    end)
end

function Bindery:onSuspend()
    self:cancelWaitingPush()
    if self.ui.document and self:openBook() then self:push() end
    record("suspend")
end

function Bindery:onResume()
    record("resume")
    UIManager:scheduleIn(60, function() self:quietFramework() end)
    -- Give Wi-Fi a moment to come back before deciding there is none.
    UIManager:scheduleIn(15, function()
        if self.ui.document and self:openBook() and NetworkMgr:isOnline() then
            self:pull(false)
        else
            self:autoSync("resume")
        end
    end)
end

--- Hands the drive to a computer: KOReader steps aside and comes back by itself.
function Bindery:usbTransfer()
    if not KindleUsb.ready() then
        say(_("USB file transfer needs KOReader to be started once more first: leave it completely (Exit, not Restart) and open it again."))
        return
    end
    if not KindleUsb.stage(self.path) then
        say(_("USB file transfer could not be prepared."))
        return
    end
    record("usb_mode")
    -- As KOReader's own USB mode does where it has one: close the book, then leave with
    -- the code the launcher takes as "hand the drive over and start me again".
    UIManager:broadcastEvent(Event:new("Close"))
    UIManager:quit(KindleUsb.EXIT_CODE)
end

--- Keeps the Kindle's own interface from running underneath KOReader (see kindleusb.lua).
function Bindery:quietFramework()
    if not Device:isKindle() then return end
    local action = KindleUsb.checkFramework()
    if action == "wait" then
        UIManager:scheduleIn(KindleUsb.FRAMEWORK_SETTLED_AFTER, function() self:quietFramework() end)
    elseif action == "stop" then
        record("framework_stopped_again")
        logger.info("Bindery: the Kindle interface was running under KOReader; stopping it")
        KindleUsb.stopFramework()
    end
end

function Bindery:offerUsbTransfer()
    if not Device:isKindle() or not KindleUsb.ready() or not KindleUsb.computerConnected() then return end
    UIManager:show(ConfirmBox:new{
        text = _("Connected to a computer.\n\nShare this Kindle's files over USB? Your book closes, and everything comes back when you eject the Kindle or unplug it."),
        ok_text = _("Share files"),
        cancel_text = _("Just charge"),
        ok_callback = function() self:usbTransfer() end,
    })
end

function Bindery:onCharging()
    record("charging")
    -- A computer takes a moment to show itself; a wall charger never does.
    UIManager:scheduleIn(3, function() self:offerUsbTransfer() end)
    -- On the charger is the one time a connection costs nothing that matters.
    UIManager:scheduleIn(5, function() self:autoSync("charging") end)
end

function Bindery:onNotCharging()
    record("not_charging")
end

function Bindery:onNetworkDisconnected()
    record("wifi_disconnected")
end

function Bindery:onNetworkConnected()
    record("wifi_connected")
    if self.ui.document then
        local api = self:api()
        if api then
            self:sendPending(api)
            self:syncHighlights(api)
            settings():flush()
        end
    else
        self:syncIfDue()
    end
end

function Bindery:status()
    local pairing = self:pairing()
    if not pairing then return _("Not paired") end
    if settings():isTrue("rejected") then return _("No longer paired: pair again") end

    local count = 0
    for _ in pairs(self:books()) do count = count + 1 end
    local last = settings():readSetting("last_sync")
    local when = last and os.date("%d %b %H:%M", last) or _("never")
    return T(_("%1 · %2 books · synced %3"), pairing.server_name or pairing.server, count, when)
end

function Bindery:joinZen()
    return Zen.join(function()
        return {
            text = _("Bindery"),
            sub_item_table_func = function() return (current() or self):settingsItems() end,
        }
    end)
end

--- ZenOS has loaded. Its settings can be opened without KOReader's menu ever being built.
function Bindery:onZenOSReady()
    self:joinZen()
end

--- Where the settings are: in ZenOS's when that is the interface, in KOReader's otherwise.
function Bindery:addToMainMenu(menu_items)
    if self:joinZen() then return end
    menu_items.bindery = {
        text = _("Bindery"),
        sorting_hint = "tools",
        sub_item_table_func = function() return self:settingsItems() end,
    }
end

function Bindery:settingsItems()
    return {
        {
            text_func = function() return self:status() end,
            keep_menu_open = true,
            callback = function() say(self:status() .. "\n\n" .. T(_("Books are kept in %1"), self:folder())) end,
            separator = true,
        },
        {
            text = _("Choose books for this device"),
            enabled_func = function() return self:pairing() ~= nil end,
            callback = function() self:chooseBooks() end,
        },
        {
            text_func = function() return stop_sync and _("Stop downloading") or _("Sync now") end,
            enabled_func = function() return self:pairing() ~= nil end,
            callback = function() if stop_sync then stop_sync() else self:sync(true) end end,
        },
        {
            text = _("Go to newest position"),
            enabled_func = function() return self.ui.document ~= nil and self:openBook() ~= nil end,
            callback = function() self:pull(true) end,
        },
        {
            text = _("Hand off to phone (QR code)"),
            enabled_func = function() return self.ui.document ~= nil and self:openBook() ~= nil end,
            callback = function() self:handOff() end,
            separator = true,
        },
        {
            text = _("USB file transfer"),
            help_text = _("Lets a connected computer see this Kindle's files without leaving for the Kindle's own interface. KOReader steps aside while the computer has the drive and comes back when you eject or unplug."),
            enabled_func = function() return Device:isKindle() end,
            callback = function() self:usbTransfer() end,
        },
        {
            text = _("Only Bindery on this device"),
            help_text = _("The device opens on your Bindery shelf and stays there, and KOReader's other ways of getting books (OPDS, Calibre, cloud storage, news, progress sync) are switched off. Turning this off puts them back as they were."),
            enabled_func = function() return self:pairing() ~= nil and not self:lean() end,
            checked_func = function() return self:focused() end,
            callback = function()
                self:setFocus(not self:focused())
                self:askToRestart()
            end,
        },
        {
            text = _("Turn Wi-Fi on to sync"),
            sub_item_table = {
                {
                    text = _("When useful"),
                    help_text = _("When Wi-Fi is off, turn it on briefly to send your place after closing a book, and to check for new books a few times a day while the device is in use. It is turned off again straight after, and never on a low battery."),
                    checked_func = function() return self:wifiMode() == "smart" end,
                    radio = true,
                    callback = function() settings():saveSetting("auto_wifi", "smart"); settings():flush() end,
                },
                {
                    text = _("Only while charging"),
                    checked_func = function() return self:wifiMode() == "charging" end,
                    radio = true,
                    callback = function() settings():saveSetting("auto_wifi", "charging"); settings():flush() end,
                },
                {
                    text = _("Never"),
                    checked_func = function() return self:wifiMode() == "off" end,
                    radio = true,
                    callback = function() settings():saveSetting("auto_wifi", "off"); settings():flush() end,
                },
            },
            separator = true,
        },
        {
            text = _("Battery and sync report"),
            keep_menu_open = true,
            callback = function()
                record("report_viewed")
                say(Telemetry.describe(Telemetry.summarize(telemetry:events())))
            end,
        },
        {
            text = _("Record battery and sync telemetry"),
            checked_func = function() return settings():nilOrTrue("telemetry") end,
            callback = function()
                local on = not settings():nilOrTrue("telemetry")
                settings():saveSetting("telemetry", on)
                settings():flush()
                if telemetry then telemetry.enabled = on end
            end,
        },
        {
            text = _("Send telemetry to your server's collector"),
            help_text = _("Battery level, sleep and wake, Wi-Fi and sync timings, sent when a sync happens anyway. Never your token, your account, or anything about what you read."),
            enabled_func = function()
                local pairing = self:pairing()
                return pairing ~= nil and pairing.telemetry_otlp ~= nil and settings():nilOrTrue("telemetry")
            end,
            checked_func = function()
                local pairing = self:pairing()
                return pairing ~= nil and pairing.telemetry_otlp ~= nil and settings():nilOrTrue("telemetry_upload")
            end,
            callback = function()
                settings():saveSetting("telemetry_upload", not settings():nilOrTrue("telemetry_upload"))
                settings():flush()
            end,
        },
        {
            text = _("Clear telemetry"),
            keep_menu_open = true,
            callback = function()
                record("cleared")
                telemetry:clear()
                settings():delSetting("uploaded")
                note(_("Telemetry cleared"))
            end,
            separator = true,
        },
        {
            text_func = function() return self:pairing() and _("Pair again") or _("Pair with a server") end,
            keep_menu_open = true,
            callback = function(touchmenu_instance) self:showPairing(touchmenu_instance) end,
        },
        {
            text = _("Unpair"),
            enabled_func = function() return self:pairing() ~= nil end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                UIManager:show(ConfirmBox:new{
                    text = _("Unpair this device from Bindery?\n\nYou can keep the books already downloaded, or remove them too."),
                    ok_text = _("Unpair, keep books"),
                    cancel_text = _("Cancel"),
                    ok_callback = function()
                        self:unpair(false)
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                    other_buttons = {{
                        {
                            text = _("Unpair and remove books"),
                            callback = function()
                                self:unpair(true)
                                if touchmenu_instance then touchmenu_instance:updateItems() end
                            end,
                        },
                    }},
                })
            end,
        },
    }
end

return Bindery
