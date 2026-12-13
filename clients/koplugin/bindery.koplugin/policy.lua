--[[--
When this device may turn Wi-Fi on by itself to sync, and turn it off again after.

Wi-Fi is the most expensive thing this plugin can do, so the rule is written down in one
place and is deliberately stingy: only at moments the device is awake anyway, only when
there is a reason, never on a low battery, and less and less often when it keeps failing.

Pure: no KOReader, no I/O. `spec/run.lua` runs it under plain LuaJIT.
]]

local Policy = {}

Policy.MODES = { "off", "charging", "smart" }

local MINUTE, HOUR = 60, 3600

Policy.LOW_BATTERY = 15
-- How stale the shelf may get before an awake device goes looking, by what prompted it.
Policy.SHELF_EVERY = { browser = 6 * HOUR, resume = 6 * HOUR, book_closed = 6 * HOUR, charging = 1 * HOUR }
-- A position waiting to be sent is worth a connection sooner than a shelf check is — and
-- a book can stay open for weeks, so closing it cannot be the only time one is sent.
Policy.PENDING_EVERY = { book_closed = 30 * MINUTE, resume = 30 * MINUTE, reading = 1 * HOUR, browser = 2 * HOUR, charging = 0 }
-- Picking the device back up inside a book: worth asking whether another device has read on.
Policy.PULL_EVERY = 2 * HOUR
Policy.BACKOFF = 15 * MINUTE
Policy.BACKOFF_MAX = 24 * HOUR
-- Longest Wi-Fi is held on waiting for a connection that is not coming.
Policy.GIVE_UP_AFTER = 45

--- Seconds to wait after `failures` failed attempts in a row before trying again.
function Policy.backoff(failures)
    if not failures or failures <= 0 then return 0 end
    return math.min(Policy.BACKOFF_MAX, Policy.BACKOFF * 2 ^ (failures - 1))
end

--[[--
@param s.mode          "off" | "charging" | "smart"
@param s.reason        "book_closed" | "resume" | "reading" | "browser" | "charging"
@param s.in_book       a book is open in the reader
@param s.now           seconds
@param s.wifi_on       Wi-Fi is already on (then there is nothing to decide)
@param s.battery       0–100, or nil when unknown
@param s.charging      on the charger
@param s.pending       a position is waiting to be sent
@param s.last_success  when the last sync finished, or nil
@param s.last_attempt  when Wi-Fi was last turned on for this, or nil
@param s.failures      attempts in a row that never got online
@return should, why    why is a short word for telemetry
]]
function Policy.shouldConnect(s)
    if s.mode ~= "smart" and s.mode ~= "charging" then return false, "off" end
    if s.wifi_on then return false, "already_on" end
    if s.mode == "charging" and not s.charging then return false, "not_charging" end
    if not s.charging and type(s.battery) == "number" and s.battery < Policy.LOW_BATTERY then
        return false, "low_battery"
    end

    local since_attempt = s.last_attempt and (s.now - s.last_attempt) or math.huge
    if since_attempt < Policy.backoff(s.failures) then return false, "backing_off" end

    local reason = s.charging and "charging" or s.reason
    local since_success = s.last_success and (s.now - s.last_success) or math.huge

    local pending_gap = Policy.PENDING_EVERY[reason]
    if s.pending and pending_gap and since_attempt >= pending_gap then return true, "pending" end

    if s.in_book and s.reason == "resume" and since_attempt >= Policy.PULL_EVERY then return true, "pull" end
    -- With a book open only its position is exchanged; the shelf waits until it is closed.
    if s.in_book then return false, "fresh" end

    local shelf_gap = Policy.SHELF_EVERY[reason]
    if shelf_gap and since_success >= shelf_gap and since_attempt >= math.min(shelf_gap, HOUR) then
        return true, "stale"
    end

    return false, "fresh"
end

return Policy
