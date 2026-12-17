--[[--
What a sync has to do, worked out from what the server lists and what this device holds.

Pure: no KOReader, no I/O. `spec/run.lua` runs it under plain LuaJIT.
]]

local Shelf = {}

--- The EPUB among a book's files, or nil. Bindery may hold other formats; this reader wants one.
function Shelf.epub(book)
    for _, file in ipairs(book.files or {}) do
        if type(file.format) == "string" and file.format:lower() == "epub" then
            return file
        end
    end
end

local function clean(text, limit)
    text = tostring(text or "")
    -- FAT (every Kindle's user storage) refuses these, and a leading dot hides the file.
    text = text:gsub('[%c<>:"/\\|%?%*]', " "):gsub("%s+", " "):gsub("^[%s%.]+", ""):gsub("[%s%.]+$", "")
    if #text > limit then
        text = text:sub(1, limit)
        -- Never end in the middle of a UTF-8 sequence.
        while #text > 0 and text:byte(#text) >= 0x80 and text:byte(#text) < 0xC0 do
            text = text:sub(1, -2)
        end
        if #text > 0 and text:byte(#text) >= 0xC0 then
            text = text:sub(1, -2)
        end
        text = text:gsub("[%s%.]+$", "")
    end
    return text
end

--- A stable, readable file name. The id fragment keeps two books with one title apart,
-- and keeps the name the same when a title is corrected on the server.
function Shelf.filename(book)
    local title = clean(book.title, 80)
    if title == "" then title = "Untitled" end
    local author = clean(book.authors and book.authors[1], 40)
    local id = tostring(book.id or ""):gsub("[^%w]", ""):sub(1, 8)
    local name = author ~= "" and (title .. " - " .. author) or title
    return name .. " [" .. id .. "].epub"
end

--[[--
Whether a book belongs on this device.

@param choice       id -> true or false, for the books the person has decided about
@param held         the books on this device
@param only_chosen  true: a book nobody has decided about stays in Bindery, unless it is
                    already here. Otherwise everything on the shelf comes.
]]
function Shelf.wants(id, choice, held, only_chosen)
    local chosen = choice and choice[id]
    if chosen ~= nil then return chosen end
    return not only_chosen or (held ~= nil and held[id] ~= nil)
end

--- A file size for a person: "840 KB", "12 MB".
function Shelf.size(bytes)
    bytes = tonumber(bytes) or 0
    if bytes < 1000 * 1000 then return string.format("%d KB", math.max(1, math.ceil(bytes / 1000))) end
    if bytes < 10 * 1000 * 1000 then return string.format("%.1f MB", bytes / 1000 / 1000) end
    return string.format("%d MB", math.floor(bytes / 1000 / 1000 + 0.5))
end

--[[--
Compares the server's books with the device's.

@param held    table id → { sha256 = …, path = … } for what this device has
@param listed  array of books as `/client/v1/books` returns them
@param wanted  function(id) → whether the book belongs on this device; everything does without it
@return { download = { {book=…, file=…, reason="new"|"updated"} … }, remove = { id … }, kept = n, skipped = n }
]]
function Shelf.plan(held, listed, wanted)
    local plan = { download = {}, remove = {}, kept = 0, skipped = 0 }
    local seen = {}

    for _, book in ipairs(listed or {}) do
        local file = Shelf.epub(book)
        if file and book.id and wanted and not wanted(book.id) then
            plan.skipped = plan.skipped + 1 -- not seen, so a copy that is here is removed
        elseif file and book.id then
            seen[book.id] = true
            local have = held and held[book.id]
            if not have then
                table.insert(plan.download, { book = book, file = file, reason = "new" })
            elseif have.sha256 ~= file.sha256 then
                table.insert(plan.download, { book = book, file = file, reason = "updated" })
            else
                plan.kept = plan.kept + 1
            end
        else
            plan.skipped = plan.skipped + 1
        end
    end

    for id in pairs(held or {}) do
        if not seen[id] then
            table.insert(plan.remove, id)
        end
    end
    table.sort(plan.remove)

    return plan
end

--- Seconds since 1970 for an ISO 8601 UTC time ("2026-12-11T22:14:03Z"), or nil.
function Shelf.time(iso)
    if type(iso) ~= "string" then return nil end
    local y, m, d, H, M, S = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
    if not y then return nil end
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    -- Days from the civil date, without asking the device what time zone it is in.
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local doy = math.floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return (era * 146097 + doe - 719468) * 86400 + tonumber(H) * 3600 + tonumber(M) * 60 + tonumber(S)
end

Shelf.FINISHED = 0.99

--[[--
What the server knows about reading done on any of the person's devices, for the books
held here, keyed by where each book is on this device.

@param held       id -> { path = … }, the books on this device
@param positions  the items of `GET /progress` (docs/CLIENT-API.md §4.3)
@return by_path   path -> { percent = 0..1 or nil, time = seconds, finished = bool, mine = bool }
@return recent    { { file = path, time = seconds }, … } newest first
]]
function Shelf.readElsewhere(held, positions)
    local by_path, recent = {}, {}
    for _, position in ipairs(positions or {}) do
        local book = type(position) == "table" and held[position.bookId]
        local time = type(position) == "table" and Shelf.time(position.readAt)
        if book and book.path and time then
            local percent = type(position.percentage) == "number" and position.percentage
                or (type(position.locator) == "table" and type(position.locator.totalProgression) == "number"
                    and position.locator.totalProgression)
                or nil
            if percent then percent = math.max(0, math.min(1, percent)) end
            by_path[book.path] = {
                percent = percent, time = time,
                finished = percent ~= nil and percent >= Shelf.FINISHED,
                mine = position.mine == true,
            }
            recent[#recent + 1] = { file = book.path, time = time }
        end
    end
    table.sort(recent, function(a, b)
        if a.time ~= b.time then return a.time > b.time end
        return a.file < b.file
    end)
    return by_path, recent
end

--- KOReader plugins that are other ways of getting books onto the device or of syncing
-- where you are. With Bindery as the whole library they are only more menus.
Shelf.REDUNDANT_PLUGINS = { "opds", "kosync", "calibre", "cloudstorage", "newsdownloader", "wallabag", "movetoarchive", "hello" }

--[[--
The KOReader settings that make Bindery the whole library, and how to undo them.

@param current  { plugins_disabled = table or nil, lock_home_folder = …, start_with = … }
@return wanted  the same three settings as they should be
@return undo    what to put back: { plugins = { name = true for those this turned off }, lock_home_folder = …, start_with = … }
]]
function Shelf.focus(current)
    local disabled, turned_off = {}, {}
    for name, value in pairs(current.plugins_disabled or {}) do disabled[name] = value end
    for _, name in ipairs(Shelf.REDUNDANT_PLUGINS) do
        if not disabled[name] then
            disabled[name] = true
            turned_off[name] = true
        end
    end
    return { plugins_disabled = disabled, lock_home_folder = true, start_with = "filemanager" },
        { plugins = turned_off, lock_home_folder = current.lock_home_folder or false, start_with = current.start_with or false }
end

--- The settings after undoing `Shelf.focus`. Plugins the person had off already stay off.
function Shelf.unfocus(current, undo)
    local disabled = {}
    for name, value in pairs(current.plugins_disabled or {}) do
        if not (undo.plugins or {})[name] then disabled[name] = value end
    end
    return { plugins_disabled = disabled, lock_home_folder = undo.lock_home_folder or nil, start_with = undo.start_with or nil }
end

return Shelf
