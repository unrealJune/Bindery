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
Compares the server's books with the device's.

@param held    table id → { sha256 = …, path = … } for what this device has
@param listed  array of books as `/client/v1/books` returns them
@return { download = { {book=…, file=…, reason="new"|"updated"} … }, remove = { id … }, kept = n, skipped = n }
]]
function Shelf.plan(held, listed)
    local plan = { download = {}, remove = {}, kept = 0, skipped = 0 }
    local seen = {}

    for _, book in ipairs(listed or {}) do
        local file = Shelf.epub(book)
        if file and book.id then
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

return Shelf
