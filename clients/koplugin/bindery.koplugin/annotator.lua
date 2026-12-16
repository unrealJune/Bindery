--[[--
The open book's annotations, read and written for `highlights.lua`.

KOReader addresses text with xpointers, which count nodes and change with the file;
Bindery's highlights are found by their words (docs/CLIENT-API.md §5.2). This is the only
part that knows both: it describes an annotation in words, and finds words in the book.
]]

local Event = require("ui/event")
local UIManager = require("ui/uimanager")

local Highlights = require("highlights")
local Locator = require("locator")

local Annotator = {}
Annotator.__index = Annotator

local MOST_HITS = 5000
-- Below this many characters, finding the same words in another chapter means nothing.
local DISTINCT = 20
local NEIGHBOURS = 3

--- For a reflowable book only: an EPUB opened as pages has no xpointers.
function Annotator.new(ui)
    if not ui or not ui.rolling or not ui.document or not ui.annotation then return nil end
    return setmetatable({ ui = ui, document = ui.document, chapters = {} }, Annotator)
end

function Annotator:list()
    return self.ui.annotation.annotations or {}
end

local function start(spine) return Locator.fragment(spine) .. ".0" end

--- A chapter's text as written, and squeezed.
function Annotator:chapter(spine)
    local held = self.chapters[spine]
    if held then return held.raw, held.squeezed end
    local raw
    if self.document:isXPointerInDocument(Locator.fragment(spine + 1)) then
        raw = self.document:getTextFromXPointers(start(spine), start(spine + 1))
    elseif self.document:isXPointerInDocument(Locator.fragment(spine)) then
        raw = self.document:getTextFromXPointer(Locator.fragment(spine))
    end
    raw = raw or ""
    -- One at a time: they are read in order, and a long book is many megabytes.
    self.chapters = { [spine] = { raw = raw, squeezed = Highlights.squeeze(raw) } }
    return raw, self.chapters[spine].squeezed
end

function Annotator:textBefore(spine, xpointer)
    return self.document:getTextFromXPointers(start(spine), xpointer) or ""
end

--- What a highlight made here is, in words.
function Annotator:describe(annotation)
    local document = self.document
    local spine = Locator.spineOf(annotation.pos0)
    if not spine or not document:isXPointerInDocument(annotation.pos0) or not document:isXPointerInDocument(annotation.pos1) then
        return nil
    end

    -- KOReader lets the text of a highlight be rewritten. The book's own words are the
    -- anchor, so those are what is sent.
    local text = annotation.text
    if annotation.text_edited then text = document:getTextFromXPointers(annotation.pos0, annotation.pos1) or text end

    local raw, squeezed = self:chapter(spine)
    local before = self:textBefore(spine, annotation.pos0)
    local offset = #Highlights.squeeze(before)
    local after = Highlights.after(raw, offset + #Highlights.squeeze(text))
    local pages = document:getPageCount() or 1
    local page = document:getPageFromXPointer(annotation.pos0) or 1

    local function context(value) if Highlights.squeeze(value) ~= "" then return value end end
    return {
        text = text,
        before = context(Highlights.lastChars(before, Highlights.CONTEXT)),
        after = context(Highlights.firstChars(after, Highlights.CONTEXT)),
        chapter = annotation.chapter ~= "" and annotation.chapter or nil,
        locator = {
            spineIndex = spine,
            progression = #squeezed > 0 and math.min(1, offset / #squeezed) or 0,
            totalProgression = math.max(0, math.min(1, (page - 1) / math.max(1, pages))),
        },
    }
end

--- The xpointer with exactly `offset` squeezed bytes of its chapter before it.
function Annotator:at(spine, offset, needles, side)
    local document = self.document
    local function right(xpointer)
        return #Highlights.squeeze(self:textBefore(spine, xpointer)) == offset
    end
    for _, needle in ipairs(needles) do
        for _, hit in ipairs(document:findAllText(needle, false, 0, MOST_HITS, false) or {}) do
            if Locator.spineOf(hit[side]) == spine and right(hit[side]) then return hit[side] end
        end
    end

    -- The engine's search can miss words broken up by markup. Walk there instead.
    local here, low = start(spine), nil
    local guard = 0
    while here and guard < 200000 do
        local ahead = document:getNextVisibleChar(here)
        if not ahead or ahead == here or Locator.spineOf(ahead) ~= spine then return nil end
        here, guard = ahead, guard + 1
        -- Reading the text each step would be slow; every 64th is enough to know when to look.
        if low or guard % 64 == 0 then
            local count = #Highlights.squeeze(self:textBefore(spine, here))
            if count == offset and low then
                -- The start of a passage is its first character, not the space before it.
                while side == "start" do
                    local after = document:getNextVisibleChar(here)
                    if not after or after == here
                        or Highlights.squeeze(document:getTextFromXPointers(here, after)) ~= "" then break end
                    here = after
                end
                return here
            end
            if count >= offset then
                if low then return nil end
                here, low = self.walked or start(spine), true
            elseif not low then
                self.walked = here
            end
        end
    end
end

--- Where a highlight is in this file, or nil when its passage is no longer in it.
function Annotator:find(item)
    local first = item.locator and item.locator.spineIndex or 0
    local spines, seen = {}, {}
    local function consider(spine)
        if spine >= 0 and not seen[spine] and self.document:isXPointerInDocument(Locator.fragment(spine)) then
            seen[spine] = true
            spines[#spines + 1] = spine
        end
    end
    consider(first)

    if Highlights.length(Highlights.squeeze(item.text)) >= DISTINCT then
        -- A chapter added before it moves a passage by one; look there first.
        for away = 1, NEIGHBOURS do consider(first - away); consider(first + away) end
        -- Then wherever the engine finds its first words, nearest first.
        local others = {}
        local needle = Highlights.needles(item.text)[1]
        for _, hit in ipairs(needle and self.document:findAllText(needle, false, 0, MOST_HITS, false) or {}) do
            others[#others + 1] = Locator.spineOf(hit.start)
        end
        table.sort(others, function(a, b)
            local x, y = math.abs(a - first), math.abs(b - first)
            if x == y then return a < b end
            return x < y
        end)
        for _, spine in ipairs(others) do consider(spine) end
        -- Its search stops at markup, so last of all every chapter is read. This happens
        -- once for each version of the file: what is not found is remembered as missing.
        local count = 0
        while self.document:isXPointerInDocument(Locator.fragment(count)) do count = count + 1 end
        for away = NEIGHBOURS + 1, count do consider(first - away); consider(first + away) end
    end

    for _, spine in ipairs(spines) do
        local _, squeezed = self:chapter(spine)
        local from, to = Highlights.match(squeezed, item)
        if from then
            self.walked = nil
            local pos0 = self:at(spine, from, Highlights.needles(item.text), "start")
            self.walked = nil
            local pos1 = pos0 and self:at(spine, to, Highlights.needles(item.text, true), "end")
            if pos1 and Highlights.squeeze(self.document:getTextFromXPointers(pos0, pos1)) == Highlights.squeeze(item.text) then
                return pos0, pos1
            end
        end
    end
end

--- Whether an annotation still covers its own words in this file.
function Annotator:holds(annotation, text)
    local document = self.document
    return document:isXPointerInDocument(annotation.pos0) and document:isXPointerInDocument(annotation.pos1)
        and Highlights.squeeze(document:getTextFromXPointers(annotation.pos0, annotation.pos1)) == Highlights.squeeze(text)
end

--- Draws a highlight from another device. Returns the annotation, or nil if it is not here.
function Annotator:add(item)
    local pos0, pos1 = self:find(item)
    if not pos0 then return nil end
    local annotation = {
        page = pos0, pos0 = pos0, pos1 = pos1,
        text = item.text, note = item.note,
        color = Highlights.toKOReader(item.color),
        drawer = self.ui.view.highlight.saved_drawer or "lighten",
        datetime = Highlights.freeTime(self:list(), Highlights.instant(item.createdAt)),
        datetime_updated = Highlights.toLocal(Highlights.instant(item.modifiedAt)),
        chapter = item.chapter,
        epubcfi = self.document.getEPubCFIRangeFromXPointers and self.document:getEPubCFIRangeFromXPointers(pos0, pos1) or nil,
    }
    local index = self.ui.annotation:addItem(annotation)
    local event = { annotation, index_modified = index }
    event[item.note and "nb_notes_added" or "nb_highlights_added"] = 1
    self.ui:handleEvent(Event:new("AnnotationsModified", event))
    return annotation
end

function Annotator:update(annotation, item)
    local had_note = annotation.note ~= nil
    annotation.note = item.note
    if Highlights.toBindery(annotation.color) ~= item.color then
        annotation.color = Highlights.toKOReader(item.color)
    end
    local event = { annotation }
    if had_note ~= (item.note ~= nil) then
        event.nb_notes_added = item.note and 1 or -1
        event.nb_highlights_added = -event.nb_notes_added
    end
    self.ui:handleEvent(Event:new("AnnotationsModified", event))
    -- KOReader stamps the change as made now; it was made when it was made.
    annotation.datetime_updated = Highlights.toLocal(Highlights.instant(item.modifiedAt))
end

function Annotator:remove(annotation)
    for index, held in ipairs(self:list()) do
        if held == annotation then
            self.ui.bookmark:removeItemByIndex(index)
            return
        end
    end
end

function Annotator:redraw()
    UIManager:setDirty(self.ui, "ui")
end

return Annotator
