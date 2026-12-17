--[[--
Fetches a file in a process of its own, so a slow download never holds up the screen.

KOReader is one thread: a request made in it freezes page turns, menus and whatever the
person is in the middle of until it is answered.
]]

local JSON = require("json")
local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")

local Downloader = {}

local POLL = 0.5
local GIVE_UP = 15 * 60 -- longer than the request's own limit: only for a process that hangs

--[[--
Downloads `href` into `partial`, then calls `done(size)` or `done(nil, problem)` from the
event loop. Returns a function that stops it; `done` is then called with kind "stopped".
]]
function Downloader.fetch(api, href, partial, expected_size, done)
    local pid, pipe = ffiutil.runInSubProcess(function(_, write_fd)
        local size, problem = api:fetch(href, partial, expected_size)
        ffiutil.writeToFD(write_fd, JSON.encode(size and { size = size }
            or { kind = problem.kind, message = problem.message }), true)
    end, true)

    if not pid then
        -- No room for another process: slower to live with, but the book still arrives.
        local size, problem = api:fetch(href, partial, expected_size)
        UIManager:nextTick(done, size, problem)
        return function() end
    end

    local stopped = false
    local waited = 0
    UIManager:preventStandby()

    local function poll()
        if not ffiutil.isSubProcessDone(pid) then
            waited = waited + POLL
            if waited >= GIVE_UP then ffiutil.terminateSubProcess(pid) end
            return UIManager:scheduleIn(POLL, poll)
        end
        UIManager:allowStandby()
        local ok, answer = pcall(JSON.decode, ffiutil.readAllFromFD(pipe))
        if not stopped and ok and type(answer) == "table" and answer.size then
            return done(answer.size)
        end
        os.remove(partial)
        if stopped then return done(nil, { kind = "stopped", message = "Stopped." }) end
        if ok and type(answer) == "table" and answer.kind then return done(nil, answer) end
        done(nil, { kind = "network", message = "The download did not finish." })
    end
    UIManager:scheduleIn(POLL, poll)

    return function()
        stopped = true
        ffiutil.terminateSubProcess(pid)
    end
end

return Downloader
