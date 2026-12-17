--[[--
Bindery's place in ZenOS, when that is the interface: its settings, and its setup guide.

ZenOS has no call for adding a settings section, so this adds one to what it builds. All of
it is looked up, never assumed: a ZenOS that has moved things leaves Bindery in KOReader's
own menu, where it is without ZenOS.
]]

local UIManager = require("ui/uimanager")

local Zen = {}

local SETTINGS = "modules/settings/zen_settings"
local joined = false

local function withBindery(settings, item)
    local build = settings.build
    settings.build = function(...)
        local built = build(...)
        pcall(function()
            local items = built.sub_item_table
            local at = #items + 1
            for index, other in ipairs(items) do
                if other._zen_settings_root == "library" then at = index + 1 end
            end
            local entry = item()
            pcall(function()
                require("common/ui/icon_menu_item").decorate(entry, require("common/inline_icon_map").settings_library)
            end)
            table.insert(items, at, entry)
        end)
        return built
    end
    return settings
end

--- Adds what `item()` returns to ZenOS's settings. True when it is there.
function Zen.join(item)
    if joined then return true end
    local loaded = package.loaded[SETTINGS]
    if type(loaded) == "table" and type(loaded.build) == "function" then
        withBindery(loaded, item)
        joined = true
        return true
    end

    -- ZenOS loads its settings only when they are opened, and so does this.
    local path = package.searchpath(SETTINGS, package.path)
    local chunk = path and loadfile(path)
    if not chunk then return false end
    package.preload[SETTINGS] = function(...)
        local settings = chunk(...)
        if type(settings) == "table" and type(settings.build) == "function" then withBindery(settings, item) end
        return settings
    end
    joined = true
    return true
end

--- What ZenOS is showing someone for the first time: "guide", "tour", or nil.
function Zen.welcoming(ui)
    for _, window in ipairs(UIManager._window_stack or {}) do
        local widget = window.widget
        if type(widget) == "table" and type(widget.pages) == "table" and type(widget.on_close) == "function" then
            return "guide"
        end
    end
    local zen = ui and (ui.zenos or ui.zen_ui)
    local meta = zen and type(zen.config) == "table" and zen.config._meta
    if type(meta) == "table" and meta.quickstart_menu_tour_pending == true then return "tour" end
end

return Zen
