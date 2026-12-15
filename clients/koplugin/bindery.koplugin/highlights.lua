--[[--
Highlights and notes: what KOReader's annotations and Bindery's highlights
(docs/CLIENT-API.md §5) have to say to each other.

KOReader keeps annotations in the book's own settings file. Beside them this keeps `links`:
which annotation is which Bindery highlight, and how it read when the two last agreed.
Having the links in the same file as the annotations is what makes a deletion safe to
believe: if the file is lost both go, and the highlights come back from the server instead
of being taken for deleted.

Pure: no KOReader, no I/O. `spec/run.lua` runs it under plain LuaJIT.
]]

local Highlights = {}

Highlights.MAX_TEXT = 8191
Highlights.CONTEXT = 64

-- ------------------------------------------------------------ text

--- Text as passages are compared (§5.2): no white space, and none of the invisible
-- characters that engines keep or drop as they please. Works on UTF-8 bytes; no pattern
-- here can match inside another character.
function Highlights.squeeze(text)
    return (tostring(text or "")
        :gsub("[%s%z\28-\31]", "")
        :gsub("\194[\133\160\173]", "")             -- next line, no-break space, soft hyphen
        :gsub("\225\154\128", "")                   -- ogham space
        :gsub("\226\128[\128-\141\168\169\175]", "") -- U+2000–200D, 2028, 2029, 202F
        :gsub("\226\129\159", "")                   -- U+205F
        :gsub("\227\128\128", "")                   -- ideographic space
        :gsub("\239\187\191", ""))                  -- U+FEFF
end

--- Characters, not bytes.
function Highlights.length(text)
    local _, count = tostring(text):gsub("[^\128-\191]", "")
    return count
end

function Highlights.firstChars(text, count)
    local at, seen = 1, 0
    while at <= #text do
        local byte = text:byte(at)
        if byte < 128 or byte > 191 then
            seen = seen + 1
            if seen > count then return text:sub(1, at - 1) end
        end
        at = at + 1
    end
    return text
end

function Highlights.lastChars(text, count)
    local at, seen = #text, 0
    while at >= 1 do
        local byte = text:byte(at)
        if byte < 128 or byte > 191 then
            seen = seen + 1
            if seen == count then return text:sub(at) end
        end
        at = at - 1
    end
    return text
end

--- What follows the first `count` squeezed bytes of `text`, as it was written.
function Highlights.after(text, count)
    local low, high = 0, #text
    while low < high do
        local middle = math.floor((low + high) / 2)
        if #Highlights.squeeze(text:sub(1, middle)) >= count then high = middle else low = middle + 1 end
    end
    return text:sub(low + 1)
end

local function sharedEnd(a, b)
    local shared = 0
    while shared < #a and shared < #b and a:byte(#a - shared) == b:byte(#b - shared) do shared = shared + 1 end
    return shared
end

local function sharedStart(a, b)
    local shared = 0
    while shared < #a and shared < #b and a:byte(shared + 1) == b:byte(shared + 1) do shared = shared + 1 end
    return shared
end

--[[--
Where a highlight's words are in a chapter (§5.2).

@param chapter    the chapter's text, squeezed
@param highlight  with `text`, `before`, `after` and `locator`
@return how many bytes of the squeezed chapter come before the passage and before its end,
        or nil when the words are not there
]]
function Highlights.match(chapter, highlight)
    local words = Highlights.squeeze(highlight.text)
    if words == "" then return nil end
    local before, after = Highlights.squeeze(highlight.before), Highlights.squeeze(highlight.after)
    local hint = (highlight.locator and highlight.locator.progression or 0) * #chapter

    local best, best_score, best_distance
    local from = chapter:find(words, 1, true)
    while from do
        local score = sharedEnd(chapter:sub(math.max(1, from - #before), from - 1), before)
            + sharedStart(chapter:sub(from + #words, from + #words + #after - 1), after)
        local distance = math.abs(from - 1 - hint)
        if not best or score > best_score or (score == best_score and distance < best_distance) then
            best, best_score, best_distance = from, score, distance
        end
        from = chapter:find(words, from + 1, true)
    end
    if best then return best - 1, best - 1 + #words end
end

--- What to search for to find one end of a passage, most telling first. The engine's
-- search stops at the end of a paragraph, so this stays within one.
function Highlights.needles(text, at_end)
    local lines = {}
    for line in tostring(text):gmatch("[^\r\n]+") do
        if Highlights.squeeze(line) ~= "" then lines[#lines + 1] = line end
    end
    local line = at_end and lines[#lines] or lines[1]
    if not line then return {} end

    local words = {}
    for word in line:gmatch("%S+") do words[#words + 1] = word end
    local needles, seen = {}, {}
    for _, count in ipairs{ 12, 4, 1 } do
        local first = at_end and math.max(1, #words - count + 1) or 1
        local last = at_end and #words or math.min(#words, count)
        local needle = table.concat(words, " ", first, last)
        if needle ~= "" and not seen[needle] then
            seen[needle] = true
            needles[#needles + 1] = needle
        end
    end
    return needles
end

-- ------------------------------------------------------------ colours

-- KOReader has nine colours and Bindery five. Each of theirs has a nearest one of ours;
-- KOReader has no pink, so red stands for it in both directions.
local TO_BINDERY = {
    yellow = "yellow", orange = "yellow", gray = "yellow",
    green = "green", olive = "green",
    blue = "blue", cyan = "blue",
    red = "pink", purple = "purple",
}
local TO_KOREADER = { yellow = "yellow", green = "green", blue = "blue", pink = "red", purple = "purple" }

function Highlights.toBindery(color) return TO_BINDERY[color] or "yellow" end
function Highlights.toKOReader(color) return TO_KOREADER[color] or "yellow" end

-- ------------------------------------------------------------ times

--- Seconds since 1970 of an RFC 3339 instant.
function Highlights.instant(text)
    local y, mo, d, h, mi, s, rest = tostring(text or ""):match("^(%d+)-(%d+)-(%d+)[Tt ](%d+):(%d+):(%d+)(.*)$")
    if not y then return 0 end
    y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
    -- Days since 1970, counting years from March so that a leap day is the year's last.
    local year = mo <= 2 and y - 1 or y
    local days = 365 * year + math.floor(year / 4) - math.floor(year / 100) + math.floor(year / 400)
        + math.floor((153 * ((mo + 9) % 12) + 2) / 5) + d - 1 - 719468
    local seconds = days * 86400 + h * 3600 + mi * 60 + s
    local fraction = rest:match("^(%.%d+)")
    if fraction then seconds = seconds + tonumber("0" .. fraction) end
    local sign, zh, zm = rest:match("([+-])(%d%d):?(%d%d)$")
    if sign then seconds = seconds - (sign == "-" and -1 or 1) * (zh * 3600 + zm * 60) end
    return seconds
end

function Highlights.iso(seconds)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(seconds))
end

--- KOReader dates annotations in the device's local time.
function Highlights.fromLocal(text)
    local y, mo, d, h, mi, s = tostring(text or ""):match("^(%d+)-(%d+)-(%d+) (%d+):(%d+):(%d+)")
    if not y then return nil end
    return os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(s) }
end

function Highlights.toLocal(seconds)
    return os.date("%Y-%m-%d %H:%M:%S", math.floor(seconds))
end

-- ------------------------------------------------------------ this book's annotations

local function present(text)
    if text ~= nil and text ~= "" then return text end
end

local function sameWords(a, b)
    return a == b or Highlights.squeeze(a) == Highlights.squeeze(b)
end

--- A highlight, as opposed to a page bookmark or a mark on a PDF.
local function isHighlight(annotation)
    return annotation.drawer ~= nil and type(annotation.pos0) == "string" and present(annotation.text) ~= nil
end

local function snapshot(annotation, modified, known)
    return {
        at = annotation.datetime, text = annotation.text, note = present(annotation.note),
        color = Highlights.toBindery(annotation.color), modified = modified, known = known,
    }
end

--- When the person made the change being looked at, as near as KOReader can say.
local function changedAt(annotation, link, now)
    local when = Highlights.fromLocal(annotation.datetime_updated)
    if when and when > (link.modified or 0) and when <= now then return when end
    return now
end

--- Which annotation is which highlight. Two can share a creation time, to the second;
-- then the words decide.
function Highlights.claim(annotations, links)
    local by_time, held, claimed = {}, {}, {}
    for _, annotation in ipairs(annotations) do
        if isHighlight(annotation) and annotation.datetime then
            local list = by_time[annotation.datetime] or {}
            by_time[annotation.datetime] = list
            list[#list + 1] = annotation
        end
    end
    for _, exact in ipairs{ true, false } do
        for id, link in pairs(links) do
            if not held[id] then
                for _, annotation in ipairs(by_time[link.at] or {}) do
                    if not claimed[annotation] and (not exact or sameWords(annotation.text, link.text)) then
                        held[id], claimed[annotation] = annotation, true
                        break
                    end
                end
            end
        end
    end
    return held, claimed
end

--[[--
Takes what was done in KOReader into `items`, ready to be sent: new highlights, edited
ones, and deletions.

@param book         the Bindery book id
@param annotations  KOReader's list for the open book
@param links        id → snapshot, kept with those annotations; changed in place
@param items        id → highlight as the server has it, plus `dirty`; changed in place
@param options      `now` (seconds), `uuid()`, and `describe(annotation)` returning the
                    parts only the document knows: text, before, after, locator, chapter
@return whether anything in `items` changed
]]
function Highlights.collect(book, annotations, links, items, options)
    local now, changed = options.now, false
    local held, claimed = Highlights.claim(annotations, links)

    for id, link in pairs(links) do
        local item = items[id]
        if item and not item.dirty then link.known = true end
        if held[id] and not item and not link.known then
            -- Made here and never sent before the device was unpaired: start again with it.
            links[id], claimed[held[id]], held[id] = nil, nil, nil
        elseif not held[id] then
            links[id] = nil
            if item and not item.deleted then
                items[id] = { id = id, bookId = item.bookId, deleted = true, modifiedAt = Highlights.iso(now), dirty = true }
                changed = true
            end
        end
    end

    for _, annotation in ipairs(annotations) do
        if isHighlight(annotation) and not claimed[annotation] and Highlights.length(annotation.text) <= Highlights.MAX_TEXT then
            local told = options.describe(annotation)
            if told then
                -- The same passage marked on another device, or a link that was lost.
                local twin
                for id, item in pairs(items) do
                    if item.bookId == book and not item.deleted and not links[id] and not held[id]
                        and sameWords(item.text, told.text) and sameWords(item.before, told.before) then
                        twin = id
                        break
                    end
                end
                if twin then
                    local item = items[twin]
                    links[twin] = snapshot(annotation, Highlights.instant(item.modifiedAt), not item.dirty)
                    -- Only a note it lacks is worth telling the other one; for the rest,
                    -- the one that was there first stands.
                    if not item.note then links[twin].note = nil end
                    held[twin] = annotation
                else
                    local id = options.uuid()
                    local made = Highlights.fromLocal(annotation.datetime) or now
                    local modified = math.max(made, Highlights.fromLocal(annotation.datetime_updated) or 0)
                    items[id] = {
                        id = id, bookId = book, text = told.text, note = present(annotation.note),
                        color = Highlights.toBindery(annotation.color), before = told.before, after = told.after,
                        locator = told.locator, chapter = told.chapter,
                        createdAt = Highlights.iso(made), modifiedAt = Highlights.iso(modified), dirty = true,
                    }
                    links[id] = snapshot(annotation, modified)
                    held[id] = annotation
                    changed = true
                end
                claimed[annotation] = true
            end
        end
    end

    for id, annotation in pairs(held) do
        local link, item = links[id], items[id]
        local color, words = Highlights.toBindery(annotation.color), sameWords(annotation.text, link.text)
        if item and not (words and present(annotation.note) == link.note and color == link.color) then
            local when = changedAt(annotation, link, now)
            -- The newest change wins (§5.4). When that is the server's, `plan` brings it here.
            if when > Highlights.instant(item.modifiedAt) then
                if item.deleted or not words then
                    local told = options.describe(annotation) or {}
                    item.text, item.before, item.after = told.text or annotation.text, told.before, told.after
                    item.locator, item.chapter = told.locator or item.locator, told.chapter or item.chapter
                    item.createdAt = item.createdAt or Highlights.iso(Highlights.fromLocal(annotation.datetime) or now)
                    item.deleted = nil
                end
                item.note, item.color = present(annotation.note), color
                item.modifiedAt, item.dirty = Highlights.iso(when), true
                links[id] = snapshot(annotation, when, link.known)
                changed = true
            end
        end
    end
    return changed
end

--[[--
What has to change in KOReader for this book to show what `items` says.

@param missing  ids whose passage was looked for in this very file and is not there
@return { add = { item… }, update = { { annotation, item }… }, remove = { { annotation, id }… } }
]]
function Highlights.plan(book, annotations, links, items, missing)
    local held = Highlights.claim(annotations, links)
    local plan = { add = {}, update = {}, remove = {} }
    for id, item in pairs(items) do
        local annotation, link = held[id], links[id]
        if item.deleted then
            if annotation then plan.remove[#plan.remove + 1] = { annotation = annotation, id = id } end
        elseif annotation then
            if not sameWords(item.text, link.text) then
                plan.remove[#plan.remove + 1] = { annotation = annotation, id = id }
                plan.add[#plan.add + 1] = item
            elseif present(item.note) ~= present(annotation.note) or item.color ~= Highlights.toBindery(annotation.color) then
                plan.update[#plan.update + 1] = { annotation = annotation, item = item }
            end
        elseif item.bookId == book and not (missing and missing[id]) then
            plan.add[#plan.add + 1] = item
        end
    end
    table.sort(plan.add, function(a, b)
        local x, y = a.locator and a.locator.totalProgression or 0, b.locator and b.locator.totalProgression or 0
        if x == y then return a.id < b.id end
        return x < y
    end)
    return plan
end

--- A creation time no other annotation has: it is what links go by.
function Highlights.freeTime(annotations, seconds)
    local taken = {}
    for _, annotation in ipairs(annotations) do taken[annotation.datetime or ""] = true end
    while taken[Highlights.toLocal(seconds)] do seconds = seconds + 1 end
    return Highlights.toLocal(seconds)
end

-- ------------------------------------------------------------ the server's side

--- Everything waiting to be sent, as the API takes it, at most `limit` at a time.
-- @param refused ids the server has already refused in this sync
function Highlights.outgoing(items, limit, refused)
    local out = {}
    for id, item in pairs(items) do
        if item.dirty and not (refused and refused[id]) then
            if item.deleted then
                out[#out + 1] = { id = id, deleted = true, modifiedAt = item.modifiedAt }
            else
                out[#out + 1] = {
                    id = id, bookId = item.bookId, text = item.text, note = item.note, color = item.color,
                    before = item.before, after = item.after, locator = item.locator, chapter = item.chapter,
                    createdAt = item.createdAt, modifiedAt = item.modifiedAt,
                }
            end
            if #out == limit then break end
        end
    end
    return out
end

--- Takes the server's word on what was sent (§5.4). What it refuses because the book is not
-- on the shelf is noted in `refused` and stays to be sent: the book may come back, and until
-- then this is the only copy.
function Highlights.settle(items, results, refused)
    for _, result in ipairs(results or {}) do
        local id = type(result.id) == "string" and result.id:lower()
        local item = id and items[id]
        if item then
            if result.status == "superseded" and type(result.highlight) == "table" then
                result.highlight.id = id
                items[id] = result.highlight
            elseif item.deleted then
                items[id] = nil
            elseif result.status == "not_found" then
                if refused then refused[id] = true end
            else
                if result.status == "stored" and type(result.highlight) == "table" then
                    item.bookId = result.highlight.bookId or item.bookId
                end
                item.dirty = nil
            end
        end
    end
end

--- Takes in what changed on the server (§5.3), keeping a newer change waiting here.
function Highlights.receive(items, incoming)
    for _, theirs in ipairs(incoming or {}) do
        if type(theirs.id) == "string" then
            local id = theirs.id:lower()
            local ours = items[id]
            if not (ours and ours.dirty and Highlights.instant(ours.modifiedAt) >= Highlights.instant(theirs.modifiedAt)) then
                if not theirs.deleted then
                    theirs.id, theirs.deleted = id, nil
                    items[id] = theirs
                elseif ours then
                    -- Kept until the book is next opened: its annotation goes then.
                    items[id] = { id = id, bookId = theirs.bookId or ours.bookId, deleted = true, modifiedAt = theirs.modifiedAt }
                end
            end
        end
    end
end

--- Forgets deletions of this book's highlights that have been carried out here.
function Highlights.forget(book, links, items)
    for id, item in pairs(items) do
        if item.deleted and not item.dirty and item.bookId == book and not links[id] then items[id] = nil end
    end
end

function Highlights.waiting(items)
    for _, item in pairs(items) do
        if item.dirty then return true end
    end
    return false
end

return Highlights
