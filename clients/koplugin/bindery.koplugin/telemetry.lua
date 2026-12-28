--[[--
A small on-device record of what costs battery: sleeping, waking, Wi-Fi, syncing.

One flat JSON object per line in a file that is capped and rotated, so it can be read on
the device, copied off it, or — later — sent somewhere. Nothing here uses the network.

The format and the summary are pure and run under plain LuaJIT (`spec/run.lua`); the
device's battery and Wi-Fi are read through a `probe` the plugin supplies.
]]

local Telemetry = {}
Telemetry.__index = Telemetry

local MAX_BYTES = 512 * 1024

local function quote(text)
    return '"' .. tostring(text):gsub('[%c"\\]', function(char)
        if char == '"' then return '\\"' end
        if char == "\\" then return "\\\\" end
        return string.format("\\u%04x", char:byte())
    end) .. '"'
end

--- One flat table as a JSON object. Keys are sorted so lines compare and diff cleanly.
function Telemetry.encode(fields)
    local keys = {}
    for key in pairs(fields) do keys[#keys + 1] = tostring(key) end
    table.sort(keys)

    local parts = {}
    for _, key in ipairs(keys) do
        local value = fields[key]
        local kind = type(value)
        if kind == "number" and value == value and value ~= math.huge and value ~= -math.huge then
            parts[#parts + 1] = quote(key) .. ":" .. (value % 1 == 0 and string.format("%d", value) or string.format("%.3f", value))
        elseif kind == "boolean" then
            parts[#parts + 1] = quote(key) .. ":" .. tostring(value)
        elseif kind == "string" then
            parts[#parts + 1] = quote(key) .. ":" .. quote(value)
        end
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

--- The reverse of `encode`, for the flat objects it writes. Returns nil for anything else.
function Telemetry.decode(line)
    if type(line) ~= "string" or not line:match("^%s*{.*}%s*$") then return nil end
    local fields, position = {}, line:find("{", 1, true) + 1

    while true do
        local key_start, key_end, key = line:find('^%s*"([^"]*)"%s*:%s*', position)
        if not key_start then break end
        position = key_end + 1

        local char = line:sub(position, position)
        if char == '"' then
            local chars, index = {}, position + 1
            while index <= #line do
                local c = line:sub(index, index)
                if c == "\\" then
                    local nextc = line:sub(index + 1, index + 1)
                    if nextc == "u" then
                        chars[#chars + 1] = string.char(tonumber(line:sub(index + 2, index + 5), 16) % 256)
                        index = index + 6
                    else
                        chars[#chars + 1] = nextc
                        index = index + 2
                    end
                elseif c == '"' then
                    break
                else
                    chars[#chars + 1] = c
                    index = index + 1
                end
            end
            fields[key] = table.concat(chars)
            position = index + 1
        else
            local literal = line:match("^[^,}]+", position)
            if not literal then return nil end
            position = position + #literal
            literal = literal:gsub("%s+$", "")
            if literal == "true" then fields[key] = true
            elseif literal == "false" then fields[key] = false
            else fields[key] = tonumber(literal) end
        end

        local comma = line:match("^%s*,", position)
        if not comma then break end
        position = position + #comma
    end

    return fields
end

--[[--
@param options.path   where the lines go
@param options.probe  function returning { battery = 0–100, charging = bool, wifi = bool }
@param options.clock  function returning seconds since the epoch (default os.time)
]]
function Telemetry.new(options)
    return setmetatable({
        path = options.path,
        probe = options.probe or function() return {} end,
        clock = options.clock or os.time,
        enabled = options.enabled ~= false,
    }, Telemetry)
end

--- Appends one event, stamped with the time and the device's state.
function Telemetry:record(event, fields)
    if not self.enabled or not self.path then return end

    local line = { event = event, t = self.clock() }
    local ok, state = pcall(self.probe)
    if ok and type(state) == "table" then
        for key, value in pairs(state) do line[key] = value end
    end
    for key, value in pairs(fields or {}) do line[key] = value end

    local handle = io.open(self.path, "a")
    if not handle then return end
    handle:write(Telemetry.encode(line), "\n")
    local size = handle:seek("end")
    handle:close()

    if size and size > MAX_BYTES then
        os.remove(self.path .. ".1")
        os.rename(self.path, self.path .. ".1")
    end
end

--- Every recorded event, oldest first, across the rotated file and the current one.
function Telemetry:events()
    local events = {}
    for _, path in ipairs{ self.path .. ".1", self.path } do
        local handle = io.open(path, "r")
        if handle then
            for line in handle:lines() do
                local event = Telemetry.decode(line)
                if event and event.event and event.t then events[#events + 1] = event end
            end
            handle:close()
        end
    end
    return events
end

function Telemetry:clear()
    os.remove(self.path)
    os.remove(self.path .. ".1")
end

--[[--
How busy the processor was between two readings of the first line of /proc/stat, as a
percentage, or nil when it cannot be told. A reader that is only being read idles; a high
figure with nothing happening is something running away with the battery.
]]
function Telemetry.busy(before, after)
    local function totals(line)
        if type(line) ~= "string" or not line:match("^cpu%s") then return nil end
        local values = {}
        for number in line:gmatch("%d+") do values[#values + 1] = tonumber(number) end
        if #values < 4 then return nil end
        local all = 0
        for _, value in ipairs(values) do all = all + value end
        -- idle is the fourth figure, time waiting for the disk the fifth
        return all, values[4] + (values[5] or 0)
    end
    local all_before, idle_before = totals(before)
    local all_after, idle_after = totals(after)
    if not all_before or not all_after or all_after <= all_before then return nil end
    local idle = (idle_after - idle_before) / (all_after - all_before)
    return math.floor((1 - math.max(0, math.min(1, idle))) * 100 + 0.5)
end

--[[--
What the events say about where the battery went.

Time is split into asleep (suspend → resume) and awake (resume or start → suspend). A
stretch counts toward the drain figures only when the battery was read at both ends and
the device was not charging at either — a charging stretch says nothing about drain.
]]
function Telemetry.summarize(events)
    local summary = {
        asleep_seconds = 0, asleep_drain = 0, asleep_measured = 0,
        awake_seconds = 0, awake_drain = 0, awake_measured = 0,
        syncs = 0, sync_seconds = 0, sync_failures = 0, books_downloaded = 0, bytes_downloaded = 0,
        positions_sent = 0, wifi_connects = 0,
        first = events[1] and events[1].t, last = events[#events] and events[#events].t,
    }

    local function stretch(kind, from, to)
        local seconds = to.t - from.t
        if seconds <= 0 then return end
        summary[kind .. "_seconds"] = summary[kind .. "_seconds"] + seconds
        if type(from.battery) == "number" and type(to.battery) == "number"
            and not from.charging and not to.charging and to.battery <= from.battery then
            summary[kind .. "_drain"] = summary[kind .. "_drain"] + (from.battery - to.battery)
            summary[kind .. "_measured"] = summary[kind .. "_measured"] + seconds
        end
    end

    local mark -- the last suspend, resume or start
    for _, event in ipairs(events) do
        local name = event.event
        if name == "suspend" then
            if mark and mark.event ~= "suspend" then stretch("awake", mark, event) end
            mark = event
        elseif name == "resume" then
            if mark and mark.event == "suspend" then stretch("asleep", mark, event) end
            mark = event
        elseif name == "start" then
            -- KOReader restarted: whatever came before is not a stretch that can be measured.
            mark = event
        elseif name == "sync" then
            summary.syncs = summary.syncs + 1
            summary.sync_seconds = summary.sync_seconds + (event.seconds or 0)
            summary.books_downloaded = summary.books_downloaded + (event.downloaded or 0)
            summary.bytes_downloaded = summary.bytes_downloaded + (event.bytes or 0)
            if event.ok == false then summary.sync_failures = summary.sync_failures + 1 end
        elseif name == "position_sent" then
            summary.positions_sent = summary.positions_sent + 1
        elseif name == "wifi_connected" then
            summary.wifi_connects = summary.wifi_connects + 1
        end
    end

    local function rate(drain, seconds)
        return seconds > 0 and drain / (seconds / 3600) or nil
    end
    summary.asleep_percent_per_hour = rate(summary.asleep_drain, summary.asleep_measured)
    summary.awake_percent_per_hour = rate(summary.awake_drain, summary.awake_measured)
    return summary
end

local function attribute(key, value)
    local kind = type(value)
    if kind == "boolean" then
        return '{"key":' .. quote(key) .. ',"value":{"boolValue":' .. tostring(value) .. "}}"
    elseif kind == "number" and value == value and value ~= math.huge and value ~= -math.huge then
        if value % 1 == 0 then
            -- OTLP's JSON carries 64-bit integers as strings.
            return '{"key":' .. quote(key) .. ',"value":{"intValue":"' .. string.format("%d", value) .. '"}}'
        end
        return '{"key":' .. quote(key) .. ',"value":{"doubleValue":' .. string.format("%.3f", value) .. "}}"
    elseif kind == "string" then
        return '{"key":' .. quote(key) .. ',"value":{"stringValue":' .. quote(value) .. "}}"
    end
end

local function attributes(fields, skip)
    local keys = {}
    for key in pairs(fields) do
        if not (skip and skip[key]) then keys[#keys + 1] = tostring(key) end
    end
    table.sort(keys)
    local parts = {}
    for _, key in ipairs(keys) do
        parts[#parts + 1] = attribute(key, fields[key])
    end
    return "[" .. table.concat(parts, ",") .. "]"
end

--[[--
Events as the body of an OTLP/HTTP logs request (`POST {collector}/v1/logs`, JSON).

Each event is one log record: its name is the body, its fields are attributes. `resource`
says what is sending — a service name, a version, a device model, an install id — and
must not say who: no token, no account, nothing about what is being read.
]]
function Telemetry.otlp(events, resource, scope)
    local records = {}
    for _, event in ipairs(events) do
        records[#records + 1] = string.format(
            '{"timeUnixNano":"%d000000000","severityNumber":9,"severityText":"INFO","body":{"stringValue":%s},"attributes":%s}',
            event.t, quote(event.event), attributes(event, { t = true }))
    end
    return '{"resourceLogs":[{"resource":{"attributes":' .. attributes(resource or {}) .. '},'
        .. '"scopeLogs":[{"scope":{"name":' .. quote(scope or "bindery") .. '},"logRecords":[' .. table.concat(records, ",") .. "]}]}]}"
end

--- The events after `cursor` (a time and a count of events already sent at that time),
-- at most `limit`, and the cursor to store once they have been accepted.
function Telemetry.batch(events, cursor, limit)
    local after_t, sent_at_t = cursor and cursor.t or 0, cursor and cursor.n or 0
    local batch, seen_at_t = {}, 0
    local last_t, last_n = after_t, sent_at_t

    for _, event in ipairs(events) do
        if event.t > after_t then
            batch[#batch + 1] = event
        elseif event.t == after_t then
            seen_at_t = seen_at_t + 1
            if seen_at_t > sent_at_t then batch[#batch + 1] = event end
        end
        if #batch >= (limit or 500) then break end
    end

    for _, event in ipairs(batch) do
        if event.t == last_t then last_n = last_n + 1 else last_t, last_n = event.t, 1 end
    end
    return batch, { t = last_t, n = last_n }
end

local function hours(seconds)
    return string.format("%.1f h", seconds / 3600)
end

--- The summary as a few lines a person can read on the device.
function Telemetry.describe(summary)
    if not summary.first then return "Nothing recorded yet." end

    local lines = {
        "Since " .. os.date("%d %b %H:%M", summary.first),
        "",
        "Asleep " .. hours(summary.asleep_seconds) .. (summary.asleep_percent_per_hour
            and string.format(": %.2f%% battery per hour", summary.asleep_percent_per_hour) or ""),
        "Awake " .. hours(summary.awake_seconds) .. (summary.awake_percent_per_hour
            and string.format(": %.2f%% battery per hour", summary.awake_percent_per_hour) or ""),
        "",
        string.format("%d syncs, %d s in all, %d failed", summary.syncs, summary.sync_seconds, summary.sync_failures),
        string.format("%d books downloaded, %.1f MB", summary.books_downloaded, summary.bytes_downloaded / 1048576),
        string.format("%d positions sent, %d Wi-Fi connections", summary.positions_sent, summary.wifi_connects),
    }
    return table.concat(lines, "\n")
end

return Telemetry
