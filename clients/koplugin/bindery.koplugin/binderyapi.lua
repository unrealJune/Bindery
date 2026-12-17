--[[--
The Bindery client API (docs/CLIENT-API.md) over KOReader's sockets.

Every call returns `value` on success or `nil, problem` — where problem is a table
`{ kind = "network"|"unauthorized"|"not_found"|"server", message = … }` — and never raises.
]]

local JSON = require("json")
local http = require("socket.http")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")

local Api = {}
Api.__index = Api

local QUICK = { 5, 15 }
local FILE = { 15, 600 }

--- `https://host/base/` → `https://host/base`; a bare host gets https.
function Api.normalize(server)
    server = tostring(server or ""):gsub("^%s+", ""):gsub("%s+$", ""):gsub("/+$", "")
    if server == "" then return nil end
    if not server:match("^https?://") then server = "https://" .. server end
    if not server:match("^https?://[^/%s]+") then return nil end
    return server
end

local function unescape(text)
    return (tostring(text):gsub("+", " "):gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

--- Reads `bindery://pair?server=…&token=…` (docs/CLIENT-API.md §2.1). Returns server, token or nil.
function Api.parsePairingLink(link)
    local query = tostring(link or ""):match("^%s*bindery://pair%?(%S+)")
    if not query then return nil end
    local values = {}
    for key, value in query:gmatch("([^&=]+)=([^&]*)") do
        values[key] = unescape(value)
    end
    local server = Api.normalize(values.server)
    if server and values.token and values.token ~= "" then
        return server, values.token
    end
end

function Api.new(server, token)
    return setmetatable({ server = Api.normalize(server), token = token }, Api)
end

local function problem(code, body)
    if code == 401 or code == 403 then
        return { kind = "unauthorized", message = "The server no longer accepts this device's token." }
    elseif code == 404 then
        return { kind = "not_found", message = "The server does not have that." }
    end
    local detail = type(body) == "table" and body.message or nil
    return { kind = "server", message = detail or ("The server answered " .. tostring(code) .. ".") }
end

--- JSON's null arrives as a marker value, not as nil. Left in, it reads as "present"
-- everywhere and cannot be saved to a settings file. This takes every one out.
function Api.withoutNulls(value)
    if type(value) == "table" then
        for key, member in pairs(value) do
            if type(member) == "function" or type(member) == "userdata" or member == JSON.null then
                value[key] = nil
            elseif type(member) == "table" then
                Api.withoutNulls(member)
            end
        end
        return value
    end
    if type(value) == "function" or type(value) == "userdata" then return nil end
    return value
end

--- One request. `options`: body (table, sent as JSON), headers, sink, timeouts.
-- Returns code, decoded body (or nil), response headers — or nil, problem.
function Api:request(method, path, options)
    options = options or {}
    if not self.server then
        return nil, { kind = "network", message = "No server address." }
    end

    local headers = {
        ["Authorization"] = "Bearer " .. tostring(self.token),
        ["Accept"] = "application/json, */*",
        ["User-Agent"] = socketutil.USER_AGENT,
    }
    for name, value in pairs(options.headers or {}) do headers[name] = value end

    local payload
    if options.body then
        payload = JSON.encode(options.body)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#payload)
    end

    local chunks = {}
    local timeouts = options.timeouts or QUICK
    socketutil:set_timeout(timeouts[1], timeouts[2])
    local ok, code, response_headers = pcall(function()
        return socket.skip(1, http.request{
            url = self.server .. path,
            method = method,
            headers = headers,
            source = payload and ltn12.source.string(payload) or nil,
            sink = options.sink or ltn12.sink.table(chunks),
        })
    end)
    socketutil:reset_timeout()

    if not ok or type(code) ~= "number" then
        return nil, { kind = "network", message = "Could not reach the server (" .. tostring(code) .. ")." }
    end

    local body
    if not options.sink and #chunks > 0 then
        local decoded_ok, decoded = pcall(JSON.decode, table.concat(chunks))
        if decoded_ok then decoded = Api.withoutNulls(decoded) end
        if decoded_ok then body = decoded end
    end
    return code, body, response_headers or {}
end

local function get(self, path)
    local code, body = self:request("GET", path)
    if not code then return nil, body end
    if code ~= 200 or type(body) ~= "table" then return nil, problem(code, body) end
    return body
end

--- Who and what this token is (§3.1).
function Api:session()
    return get(self, "/client/v1/")
end

--- The shelf's revision, or `false` when it is still `known` (§3.2).
function Api:library(known)
    local code, body = self:request("GET", "/client/v1/library", {
        headers = known and { ["If-None-Match"] = '"' .. known .. '"' } or nil,
    })
    if not code then return nil, body end
    if code == 304 then return false end
    if code ~= 200 or type(body) ~= "table" then return nil, problem(code, body) end
    return body
end

--- Every book on the shelf, walking the pages (§3.3).
function Api:books()
    local all, page = {}, 0
    while true do
        local body, why = get(self, "/client/v1/books?page=" .. page .. "&size=200")
        if not body then return nil, why end
        for _, book in ipairs(body.items or {}) do table.insert(all, book) end
        page = page + 1
        if page >= (body.pageCount or 1) or #(body.items or {}) == 0 then break end
    end
    return all
end

--- Streams a file link into `partial`, a temporary, so a cut connection never leaves half
-- a book where a whole one was. Returns the size written. `Api.place` finishes the job.
function Api:fetch(href, partial, expected_size)
    local handle, open_error = io.open(partial, "wb")
    if not handle then
        return nil, { kind = "server", message = "Could not write to " .. partial .. " (" .. tostring(open_error) .. ")." }
    end

    local code, why = self:request("GET", href, { sink = ltn12.sink.file(handle), timeouts = FILE })
    -- ltn12's file sink closes the handle at the end of the stream, but not when the
    -- request fails before it gets there.
    pcall(function() handle:close() end)

    if not code then os.remove(partial); return nil, why end
    if code ~= 200 then os.remove(partial); return nil, problem(code) end

    local written = io.open(partial, "rb")
    local size = written and written:seek("end") or 0
    if written then written:close() end
    if size == 0 or (expected_size and expected_size > 0 and size ~= expected_size) then
        os.remove(partial)
        return nil, { kind = "network", message = "The download was cut short." }
    end
    return size
end

--- Puts a fetched file where the book belongs.
function Api.place(partial, path)
    os.remove(path)
    local renamed, rename_error = os.rename(partial, path)
    if not renamed then
        os.remove(partial)
        return nil, { kind = "server", message = "Could not save " .. path .. " (" .. tostring(rename_error) .. ")." }
    end
    return true
end

--- The newest position for a book among this person's devices, or `false` when there is none (§4.4).
function Api:position(book_id)
    local code, body = self:request("GET", "/client/v1/books/" .. book_id .. "/progress")
    if not code then return nil, body end
    if code == 404 then return false end
    if code ~= 200 or type(body) ~= "table" then return nil, problem(code, body) end
    return body
end

--- The newest position of every book on the shelf that has one (§4.3).
function Api:positions()
    local code, body = self:request("GET", "/client/v1/progress")
    if not code then return nil, body end
    if code ~= 200 or type(body) ~= "table" or type(body.items) ~= "table" then return nil, problem(code, body) end
    return body.items
end

--- Posts a ready-made JSON body to another host, with no credential: this is for the
-- telemetry collector, which is not Bindery and must never see the device token.
function Api.post(url, payload)
    local chunks = {}
    socketutil:set_timeout(QUICK[1], QUICK[2])
    local ok, code = pcall(function()
        return socket.skip(1, http.request{
            url = url,
            method = "POST",
            headers = {
                ["Content-Type"] = "application/json",
                ["Content-Length"] = tostring(#payload),
                ["User-Agent"] = socketutil.USER_AGENT,
            },
            source = ltn12.source.string(payload),
            sink = ltn12.sink.table(chunks),
        })
    end)
    socketutil:reset_timeout()
    return ok and type(code) == "number" and code >= 200 and code < 300
end

--- Records where this device is in a book (§4.5).
function Api:record(book_id, locator, read_at)
    local code, body = self:request("PUT", "/client/v1/books/" .. book_id .. "/progress", {
        body = { locator = locator, readAt = read_at },
    })
    if not code then return nil, body end
    if code ~= 200 then return nil, problem(code, body) end
    return body or true
end

--- The person's highlights changed since `cursor`, one page (§5.3).
function Api:highlights(cursor)
    local query = "/client/v1/highlights?size=200"
    if cursor then query = query .. "&since=" .. tostring(cursor):gsub("[^%w%-%._~]", function(char) return string.format("%%%02X", char:byte()) end) end
    return get(self, query)
end

--- Creates, changes and deletes highlights (§5.4). Returns one result per item.
function Api:sendHighlights(items)
    local code, body = self:request("POST", "/client/v1/highlights", { body = { items = items } })
    if not code then return nil, body end
    if code ~= 200 or type(body) ~= "table" or type(body.results) ~= "table" then return nil, problem(code, body) end
    return body.results
end

return Api
