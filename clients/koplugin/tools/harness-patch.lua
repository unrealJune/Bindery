-- Test harness: runs the steps in $KO_HARNESS inside KOReader.
local path = os.getenv("KO_HARNESS")
if not path then return end
local UIManager = require("ui/uimanager")
local Device = require("device")
local logger = require("logger")
local shots = os.getenv("KO_SHOTS") or "."
local H = {}
function H.shot(name) UIManager:forceRePaint(); Device.screen:shot(shots .. "/" .. name .. ".png"); logger.info("HARNESS shot", name) end
function H.log(...) logger.info("HARNESS", ...) end
function H.at(seconds, fn)
    UIManager:scheduleIn(seconds, function()
        local ok, err = xpcall(fn, debug.traceback)
        if not ok then logger.err("HARNESS step failed:", err) end
    end)
end
function H.quit(seconds) H.at(seconds, function() UIManager:quit(0) end) end
local chunk, err = loadfile(path)
if not chunk then logger.err("HARNESS cannot load", err) return end
chunk(H)
