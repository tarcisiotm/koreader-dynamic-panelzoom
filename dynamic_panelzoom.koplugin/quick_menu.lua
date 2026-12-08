--[[
QuickMenu - A bar at the bottom of the screen, opened by tapping the bottom-right corner.

Top row:    clock + time, battery + percentage, wifi on/off (status only)
Bottom row: action buttons, passed in by the caller (for now one button:
            "Continuous Reading Mode" or "Leave Continuous Reading Mode")

Tapping outside the bar closes it.
]]

local BottomContainer = require("ui/widget/container/bottomcontainer")
local ButtonTable = require("ui/widget/buttontable")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Screen = Device.screen
local logger = require("logger")
local _ = require("gettext")

-- Same glyphs as KOReader's status bar (readerfooter.lua, symbol_prefix.icons).
-- That table is local to readerfooter, so the codepoints are copied here.
-- Private-use codepoints from KOReader's symbol font, written as UTF-8 byte escapes.
local ICON_CLOCK = "\226\140\154"            -- U+231A watch
local ICON_BATTERY_FALLBACK = "\238\158\144" -- U+E790 battery (used when powerd has no getBatterySymbol)
local ICON_WIFI_ON = "\238\178\168"          -- U+ECA8 wifi on
local ICON_WIFI_OFF = "\238\178\169"         -- U+ECA9 wifi off

local QuickMenu = InputContainer:extend{
    name = "DynamicPanelZoomQuickMenu",
    modal = true,
    -- Rows of buttons: { { { text = "...", callback = function() end }, ... }, ... }
    buttons = nil,
    -- Optional { page = n, total = n }: adds "page n/total (pct%)" to the status row
    page_info = nil,
}

local function getTimeText()
    local ok, datetime = pcall(require, "datetime")
    if ok and datetime and datetime.secondsToHour then
        return datetime.secondsToHour(os.time(), G_reader_settings:isTrue("twelve_hour_clock"))
    end
    return os.date("%H:%M")
end

local function getBatteryText()
    local ok, powerd = pcall(function() return Device:getPowerDevice() end)
    if not ok or not powerd or not powerd.getCapacity then return nil end
    local capacity = powerd:getCapacity()
    if not capacity then return nil end

    local symbol = ICON_BATTERY_FALLBACK
    if powerd.getBatterySymbol then
        local charged = powerd.isCharged and powerd:isCharged() or false
        local charging = powerd.isCharging and powerd:isCharging() or false
        local sym_ok, sym = pcall(powerd.getBatterySymbol, powerd, charged, charging, capacity)
        if sym_ok and sym then symbol = sym end
    end
    return string.format("%s %d%%", symbol, capacity)
end

local function getWifiText()
    if not (Device.hasWifiToggle and Device:hasWifiToggle()) then return nil end
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr or not NetworkMgr.isWifiOn then return nil end
    local on_ok, is_on = pcall(NetworkMgr.isWifiOn, NetworkMgr)
    if not on_ok then return nil end
    return is_on and ICON_WIFI_ON or ICON_WIFI_OFF
end

function QuickMenu:init()
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h }

    -- Status row
    local face = Font:getFace("ffont", 20)
    local status_row = HorizontalGroup:new{ align = "center" }
    local gap = Screen:scaleBySize(12)
    local function addItem(text)
        if not text then return end
        if #status_row > 0 then
            -- Black dot between items: time • battery • wifi
            table.insert(status_row, HorizontalSpan:new{ width = gap })
            table.insert(status_row, TextWidget:new{ text = "\226\128\162", face = face }) -- U+2022 bullet
            table.insert(status_row, HorizontalSpan:new{ width = gap })
        end
        table.insert(status_row, TextWidget:new{ text = text, face = face })
    end
    addItem(ICON_CLOCK .. " " .. getTimeText())
    addItem(getBatteryText())
    addItem(getWifiText())
    local info = self.page_info
    if info and info.page and info.total and info.total > 0 then
        addItem(string.format(_("page %d/%d (%d%%)"), info.page, info.total,
            math.floor(info.page / info.total * 100 + 0.5)))
    end

    local inner_w = screen_w - 2 * (Size.padding.large + Size.border.window)

    -- Button rows: wrap each callback so the bar closes before the action runs
    local rows = {}
    for _, buttons_row in ipairs(self.buttons or {}) do
        local row = {}
        for _, btn in ipairs(buttons_row) do
            local callback = btn.callback
            table.insert(row, {
                text = btn.text,
                callback = function()
                    self:dismiss()
                    if callback then callback() end
                end,
            })
        end
        if #row > 0 then table.insert(rows, row) end
    end
    local button_table = ButtonTable:new{
        width = inner_w,
        buttons = rows,
        zero_sep = true,
        show_parent = self,
    }

    self.frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = Size.border.window,
        radius = 0,
        padding = Size.padding.large,
        VerticalGroup:new{
            align = "center",
            CenterContainer:new{
                dimen = Geom:new{ w = inner_w, h = status_row:getSize().h },
                status_row,
            },
            VerticalSpan:new{ width = Size.padding.large },
            button_table,
        },
    }

    -- Area of the bar on screen (frame.dimen is only set after the first paint)
    local frame_size = self.frame:getSize()
    self.bar_region = Geom:new{ x = 0, y = screen_h - frame_size.h, w = screen_w, h = frame_size.h }

    self[1] = BottomContainer:new{
        dimen = Geom:new{ w = screen_w, h = screen_h },
        self.frame,
    }

    self.ges_events = {
        TapClose = {
            GestureRange:new{ ges = "tap", range = self.dimen },
        },
    }
    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back } },
        }
    end
end

function QuickMenu:onShow()
    UIManager:setDirty(self, function()
        return "ui", self.bar_region
    end)
    return true
end

function QuickMenu:onTapClose(_, ges)
    -- Taps on the buttons are handled by the ButtonTable before reaching us
    if ges and ges.pos and ges.pos:intersectWith(self.bar_region) then
        return true -- tap on the bar itself (status row): keep the menu open
    end
    self:dismiss()
    return true
end

function QuickMenu:onClose()
    self:dismiss()
    return true
end

function QuickMenu:dismiss()
    if self._closed then return end
    self._closed = true
    logger.info("QuickMenu: closing")
    UIManager:close(self, "ui", self.bar_region)
end

return QuickMenu
