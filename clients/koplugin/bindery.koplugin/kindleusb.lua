--[[--
USB file transfer on a Kindle without leaving for the stock interface.

KOReader lives on the very partition a Kindle hands to a computer, so it freezes the
system's storage daemon (volumd) for as long as it runs: plugging in only charges. To
share the drive, KOReader has to be gone from it — but only for as long as the computer
has it. So: KOReader exits with a code of its own (86, the one its Kobo port uses), the
launcher script — which runs from /var/tmp, off the partition — runs `usbmode.sh`, which
lets volumd export the drive, waits for the eject or the unplug, and the launcher's own
restart loop starts KOReader again. The stock interface is never started.

The launcher is KOReader's, not ours, and an update replaces it; the few lines that
make it call the helper are put back whenever they are missing (`patchLauncher`, pure).

Also here, because it is the same launcher's business: KOReader is started with the stock
interface stopped, and it does not always stay stopped. Stopped while still starting, it
takes X down, X is restarted, and that starts the interface again underneath KOReader,
where it stays — Java and a dozen services, for as long as the device is up. On this
Voyage that was about 18% of the battery an hour awake instead of 2%.
`frameworkAction` says when to stop it again.
]]

local KindleUsb = {}

KindleUsb.EXIT_CODE = 86
KindleUsb.HELPER = "/var/tmp/bindery-usb.sh"
KindleUsb.RUNNING_LAUNCHER = "/var/tmp/koreader.sh"
-- 1 while a computer (not a wall charger) is on the other end of the cable.
KindleUsb.CONNECTED = "/sys/devices/platform/fsl-usb2-udc/gadget/connected"

local MARK = "# bindery-usb"
-- The two lines of KOReader's launcher that run it and keep its exit code.
local ANCHOR = '    ./reader.lua "$@" >>crash.log 2>&1\n    RETURN_VALUE=$?\n'
local HOOK = [[
    # bindery-usb: KOReader left so that a computer can have the drive (exit code 86).
    # Nothing of ours may stay on /mnt/us meanwhile: step off it, hand over, start again.
    if [ "${RETURN_VALUE}" -eq 86 ] && [ -x /var/tmp/bindery-usb.sh ]; then
        cd / && /var/tmp/bindery-usb.sh >>/var/tmp/bindery-usb.log 2>&1
        # Back on the drive: start again. If it never came back, leave the ordinary way,
        # which starts the stock interface rather than leaving a dead screen.
        if cd "${KOREADER_DIR}"; then RETURN_VALUE=85; else RETURN_VALUE=0; fi
    fi
]]

--- Whether a launcher's text already calls the helper.
function KindleUsb.isPatched(text)
    return type(text) == "string" and text:find(MARK, 1, true) ~= nil
end

--[[--
The launcher's text with the call to the helper added after KOReader returns.
@return text, changed   or nil when this is not a launcher this knows how to change
]]
function KindleUsb.patchLauncher(text)
    if type(text) ~= "string" then return nil end
    if KindleUsb.isPatched(text) then return text, false end
    local _, last = text:find(ANCHOR, 1, true)
    if not last then return nil end
    return text:sub(1, last) .. HOOK .. text:sub(last + 1), true
end

local function read(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
end

local function write(path, text)
    local file = io.open(path, "wb")
    if not file then return false end
    file:write(text)
    file:close()
    return true
end

--- Puts the call into KOReader's launcher if it is not there. It takes effect the next
-- time KOReader is started from outside, since the running launcher is a copy.
-- @return "ready" | "patched" | "unknown_launcher" | "failed"
function KindleUsb.install(koreader_dir)
    local path = koreader_dir .. "/koreader.sh"
    local patched, changed = KindleUsb.patchLauncher(read(path))
    if not patched then return "unknown_launcher" end
    if not changed then return "ready" end
    -- Whole file to a neighbour first: a launcher cut short would not start anything.
    if not write(path .. ".bindery-new", patched) then return "failed" end
    if not os.rename(path .. ".bindery-new", path) then
        os.remove(path .. ".bindery-new")
        return "failed"
    end
    return "patched"
end

--- The launcher that is running now knows the helper: leaving with 86 comes back.
function KindleUsb.ready()
    return KindleUsb.isPatched(read(KindleUsb.RUNNING_LAUNCHER))
end

--- A computer is connected, as far as the USB controller can tell.
function KindleUsb.computerConnected()
    local state = read(KindleUsb.CONNECTED)
    return state ~= nil and state:match("^%s*1") ~= nil
end

-- The stock interface under KOReader ------------------------------------------------

local function field(text, n)
    local i = 0
    for word in text:gmatch("%S+") do
        i = i + 1
        if i == n then return word end
    end
end

--- Whether a launcher command line asked for the stock interface to be stopped.
function KindleUsb.wantsFrameworkStopped(cmdline)
    return type(cmdline) == "string" and cmdline:find("--framework_stop", 1, true) ~= nil
end

--[[--
Seconds a process has been running, from its /proc/<pid>/stat and /proc/uptime.
The command name in stat may hold spaces, so fields are counted after its closing bracket.
]]
function KindleUsb.processAge(stat, uptime, ticks_per_second)
    local rest = type(stat) == "string" and stat:match("^.*%)%s+(.*)$")
    local started = rest and tonumber(field(rest, 20)) -- starttime is field 22 of the whole line
    local up = type(uptime) == "string" and tonumber(field(uptime, 1))
    if not started or not up then return nil end
    return up - started / (ticks_per_second or 100)
end

-- Stopping the stock interface while it is still starting takes X down with it, and X
-- coming back starts the interface again: wait until it has settled.
KindleUsb.FRAMEWORK_SETTLED_AFTER = 120

--[[--
What to do about the stock interface's Java process, given what is known.
@param wanted_stopped  KOReader was started with --framework_stop
@param age             seconds the process has run, or nil when it is not running
@return "leave" | "wait" | "stop"
]]
function KindleUsb.frameworkAction(wanted_stopped, age)
    if not wanted_stopped or not age then return "leave" end
    if age < KindleUsb.FRAMEWORK_SETTLED_AFTER then return "wait" end
    return "stop"
end

--- The process that started KOReader: its pid and its command line.
function KindleUsb.launcher()
    local own = read("/proc/self/stat")
    local pid = own and field(own:match("^.*%)%s+(.*)$") or "", 2)
    local cmdline = pid and read("/proc/" .. pid .. "/cmdline")
    if cmdline then cmdline = cmdline:gsub("%z", " ") end
    return pid, cmdline
end

--- Looks at the device and says what `frameworkAction` makes of it.
function KindleUsb.checkFramework()
    local _, cmdline = KindleUsb.launcher()
    local wanted = KindleUsb.wantsFrameworkStopped(cmdline)
    if not wanted then return "leave" end
    local pipe = io.popen("pidof cvm 2>/dev/null")
    local pid = pipe and pipe:read("*l")
    if pipe then pipe:close() end
    pid = pid and pid:match("%d+")
    local age = pid and KindleUsb.processAge(read("/proc/" .. pid .. "/stat"), read("/proc/uptime"))
    return KindleUsb.frameworkAction(wanted, pid and (age or KindleUsb.FRAMEWORK_SETTLED_AFTER))
end

--- Stops the stock interface the way KOReader's launcher does. Returns at once.
function KindleUsb.stopFramework()
    return os.execute("(stop lab126_gui >/dev/null 2>&1 &)") == 0
end

-- Amazon's services with nothing to do ---------------------------------------------

-- tmd moves Amazon's own downloads and talks to the interface. Left alone with the
-- interface stopped it has been found spinning, at about 200 mA on a Voyage against 16
-- without it. KOReader's launcher stops it when the interface is left running; nothing
-- does when it is not. The other services that launcher stops were measured and cost
-- nothing, so they are left alone.
KindleUsb.IDLE_JOBS = { "tmd" }
KindleUsb.QUIET_HELPER = "/var/tmp/bindery-quiet.sh"

--- The command that stops those services until the launcher `launcher_pid` is gone.
function KindleUsb.quietCommand(launcher_pid, jobs)
    local pid = tonumber(launcher_pid)
    if not pid or pid <= 1 or pid ~= math.floor(pid) then return nil end
    local words = {}
    for _, job in ipairs(jobs or KindleUsb.IDLE_JOBS) do
        if type(job) == "string" and job:match("^[%w_%-]+$") then words[#words + 1] = job end
    end
    if #words == 0 then return nil end
    return string.format("%s %d %s >/dev/null 2>&1", KindleUsb.QUIET_HELPER, pid, table.concat(words, " "))
end

--- Stops them, if KOReader was started with the interface stopped. Returns whether it did.
function KindleUsb.quietServices(plugin_dir)
    local pid, cmdline = KindleUsb.launcher()
    if not KindleUsb.wantsFrameworkStopped(cmdline) then return false end
    local command = KindleUsb.quietCommand(pid)
    local helper = read(plugin_dir .. "/kindlequiet.sh")
    if not command or not helper or not write(KindleUsb.QUIET_HELPER, helper) then return false end
    os.execute("chmod 755 " .. KindleUsb.QUIET_HELPER)
    return os.execute(command) == 0
end

--- Copies the helper off the partition, where it can run while the computer has it.
function KindleUsb.stage(plugin_dir)
    local helper = read(plugin_dir .. "/usbmode.sh")
    if not helper or not write(KindleUsb.HELPER, helper) then return false end
    return os.execute("chmod 755 " .. KindleUsb.HELPER) == 0
end

return KindleUsb
