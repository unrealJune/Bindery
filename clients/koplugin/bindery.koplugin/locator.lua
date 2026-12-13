--[[--
Turning this reader's place in an EPUB into the locator of docs/CLIENT-API.md §4.1, and back.

KOReader addresses reflowable text with an xpointer whose first step names the spine
item — `/body/DocFragment[12]/…` is the twelfth — and counts pages for this screen and
this font. A locator is the spine index plus fractions, so it survives both.

Pure: no KOReader, no I/O. `spec/run.lua` runs it under plain LuaJIT.
]]

local Locator = {}

local function clamp(value)
    if value ~= value then return 0 end -- NaN
    if value < 0 then return 0 end
    if value > 1 then return 1 end
    return value
end

--- Zero-based spine index of an xpointer, or nil when it does not name one.
function Locator.spineOf(xpointer)
    if type(xpointer) ~= "string" then return nil end
    -- The engine writes the root step with or without its index: /body/… or /body[1]/…
    local rest = xpointer:match("^/body%[1%](/DocFragment.*)$") or xpointer:match("^/body(/DocFragment.*)$")
    if not rest then return nil end
    local index = rest:match("^/DocFragment%[(%d+)%]")
    if index then return tonumber(index) - 1 end
    -- A book with a single spine item has no index on the step.
    if rest:match("^/DocFragment[/%.]") or rest == "/DocFragment" then return 0 end
    return nil
end

--- The xpointer of the start of a spine item.
function Locator.fragment(spine)
    return "/body/DocFragment[" .. (spine + 1) .. "]"
end

--[[--
@param spine       zero-based spine index
@param page        current page
@param first       first page of this spine item
@param after       first page of the next spine item (or the page count + 1)
@param total       how far through the whole book, 0–1
]]
function Locator.make(spine, page, first, after, total)
    local span = math.max(1, (after or first + 1) - first)
    return {
        spineIndex = spine,
        progression = clamp((page - first) / span),
        totalProgression = clamp(total or 0),
    }
end

--- The page a locator points at, given where its spine item starts and ends here.
function Locator.page(locator, first, after)
    local span = math.max(1, (after or first + 1) - first)
    local page = first + math.floor(clamp(locator.progression or 0) * span + 1e-6)
    return math.min(page, first + span - 1)
end

--- Whether a position from elsewhere is worth moving to: not this device's own, and not
-- the place the reader already is (half a percent is a page or so; less is noise).
function Locator.shouldFollow(remote, here)
    if type(remote) ~= "table" or remote.mine then return false end
    local there = remote.locator and remote.locator.totalProgression or remote.percentage
    if type(there) ~= "number" then return false end
    return math.abs(there - (here or 0)) > 0.005
end

local function escape(text)
    return (tostring(text):gsub("[^%w%-%._~]", function(char) return string.format("%%%02X", char:byte()) end))
end

--[[--
The handoff link of docs/CLIENT-API.md §4.6: a position small enough for a QR code, so
a device with no network can pass its place to one that has a camera.
]]
function Locator.handoff(book_id, locator, read_at, device)
    local link = string.format("bindery://position?book=%s&spine=%d&p=%.4f&t=%.4f&at=%s",
        escape(book_id), locator.spineIndex or 0, clamp(locator.progression or 0),
        clamp(locator.totalProgression or 0), escape(read_at))
    if device and device ~= "" then link = link .. "&from=" .. escape(device) end
    return link
end

return Locator
