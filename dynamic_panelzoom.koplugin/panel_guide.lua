--[[
PanelGuide: full-screen guide to panel view's tap areas and gestures, drawn over the faded
screen. Shown the first time panel view opens, and from the "Panel view" menu.

It only draws what it is given; main.lua (showGuide) maps the settings to these fields.
Any tap (or the Back and page-turn buttons) closes it.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Screen = require("device").screen
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

-- Tap areas as fractions of the screen. Keep in step with PanelViewer (setupTouchZones, onTap).
local SIDE_W = 0.3
local CORNER_W, CORNER_H = 0.15, 0.1

local ARROWS_Y = 0.28 -- height of the arrows; the area labels sit just above them
local FADE = 0.8      -- how much white covers the screen behind the guide

local BLACK = Blitbuffer.COLOR_BLACK

local PanelGuide = InputContainer:extend{
    name = "PanelGuide",
    next_on_right = true,       -- which side moves to the next panel
    progress_enabled = false,   -- top-right tap: drawn as optional when off
    quick_menu_enabled = true,  -- bottom-right tap: left out when off
    spread_enabled = true,
    rotation_enabled = false,
}

function PanelGuide:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
    if Device:hasKeys() then
        local group = Device.input.group
        self.key_events = {
            Close = { { group.Back }, { group.PgFwd }, { group.PgBack } },
        }
    end

    -- All text is laid out here, so paintTo only has to draw it
    self.texts = {}
    self:_layoutAreaLabels(sw, sh)
    self:_layoutHelp(sw, sh)
end

function PanelGuide:_text(text, size, bold, width)
    return TextBoxWidget:new{
        text = text,
        face = Font:getFace("cfont", size),
        bold = bold,
        alignment = "center",
        width = math.floor(width),
    }
end

function PanelGuide:_place(widget, x, y)
    table.insert(self.texts, { widget = widget, x = math.floor(x), y = math.floor(y) })
end

-- The names of the three columns and the two corners
function PanelGuide:_layoutAreaLabels(sw, sh)
    local pad = Screen:scaleBySize(6)
    local function column(text, x, w)
        local label = self:_text(text, 20, true, w - 2 * pad)
        self:_place(label, x + pad, sh * ARROWS_Y - Screen:scaleBySize(14) - label:getSize().h)
    end
    local next_text, previous_text = _("Next panel"), _("Previous panel")
    column(self.next_on_right and previous_text or next_text, 0, sw * SIDE_W)
    column(_("Close panel view"), sw * SIDE_W, sw * (1 - 2 * SIDE_W))
    column(self.next_on_right and next_text or previous_text, sw * (1 - SIDE_W), sw * SIDE_W)

    local inset = Screen:scaleBySize(3)
    local function corner(text, y)
        local label = self:_text(text, 13, false, sw * CORNER_W - 2 * inset)
        self:_place(label, sw * (1 - CORNER_W) + inset, y + (sh * CORNER_H - label:getSize().h) / 2)
    end
    corner(self.progress_enabled and _("Page progress") or _("Page progress (optional)"), 0)
    if self.quick_menu_enabled then
        corner(_("Quick menu"), sh * (1 - CORNER_H))
    end
end

-- The help text, in the middle column below the arrows
function PanelGuide:_layoutHelp(sw, sh)
    local lines = { _("Anywhere on the screen:"), _("Hold: zoom in") }
    if self.spread_enabled then
        table.insert(lines, _("Spread two fingers: zoom into that area"))
    end
    if self.rotation_enabled then
        table.insert(lines, _("Tap with two fingers: rotate the panel"))
    end
    if not self.progress_enabled then
        table.insert(lines, "\n" .. _("Page progress can be turned on in Gestures"))
    end
    table.insert(lines, "\n" .. _("See this guide again: Panel view → How to use panel view"))

    local pad = Screen:scaleBySize(10)
    local x, w = sw * SIDE_W + pad, sw * (1 - 2 * SIDE_W) - 2 * pad
    local top = sh * ARROWS_Y + Screen:scaleBySize(24)
    local bottom = sh - Screen:scaleBySize(16)

    -- Use a smaller font if the text doesn't fit (small or landscape screens)
    local help, close
    for size = 16, 10, -2 do
        if help then
            help:free()
            close:free()
        end
        help = self:_text(table.concat(lines, "\n"), size, false, w)
        close = self:_text(_("Tap anywhere to close this guide"), size, true, w)
        if top + help:getSize().h + pad + close:getSize().h <= bottom then break end
    end
    self:_place(help, x, top)
    self:_place(close, x, bottom - close:getSize().h)
end

-- Double-headed arrow from x0 to x1
local function drawArrow(bb, x0, x1, y, line)
    local head = Screen:scaleBySize(8)
    bb:paintRect(x0, y, x1 - x0, line, BLACK)
    for i = 0, head do
        bb:paintRect(x0 + i, y - i, 1, 2 * i + line, BLACK)
        bb:paintRect(x1 - 1 - i, y - i, 1, 2 * i + line, BLACK)
    end
end

-- The two inner edges of a right-hand corner area; its other edges are the screen's
local function drawCorner(bb, x, y, w, h, at_top, line, dashed)
    local dash = dashed and Screen:scaleBySize(6) or math.max(w, h)
    local edge_y = at_top and y + h - line or y
    for dx = 0, w - 1, 2 * dash do
        bb:paintRect(x + dx, edge_y, math.min(dash, w - dx), line, BLACK)
    end
    for dy = 0, h - 1, 2 * dash do
        bb:paintRect(x, y + dy, line, math.min(dash, h - dy), BLACK)
    end
end

function PanelGuide:_draw(bb)
    local sw, sh = self.dimen.w, self.dimen.h
    local line = Screen:scaleBySize(2)
    bb:lightenRect(0, 0, sw, sh, FADE)

    -- The three columns run the full height of the screen
    local left, right = math.floor(sw * SIDE_W), math.floor(sw * (1 - SIDE_W))
    bb:paintBorder(0, 0, sw, sh, line, BLACK)
    bb:paintRect(left, 0, line, sh, BLACK)
    bb:paintRect(right, 0, line, sh, BLACK)
    local arrows_y = math.floor(sh * ARROWS_Y)
    drawArrow(bb, line, left, arrows_y, line)
    drawArrow(bb, left + line, right, arrows_y, line)
    drawArrow(bb, right + line, sw - line, arrows_y, line)

    local corner_w, corner_h = math.floor(sw * CORNER_W), math.floor(sh * CORNER_H)
    drawCorner(bb, sw - corner_w, 0, corner_w, corner_h, true, line, not self.progress_enabled)
    if self.quick_menu_enabled then
        drawCorner(bb, sw - corner_w, sh - corner_h, corner_w, corner_h, false, line)
    end

    for _i, text in ipairs(self.texts) do
        text.widget:paintTo(bb, text.x, text.y)
    end
end

function PanelGuide:paintTo(bb)
    -- Fade the screen only once: repaints reuse the result, or each one would fade it further
    if self.image then
        bb:blitFrom(self.image)
    else
        self:_draw(bb)
        self.image = bb:copy()
    end
end

function PanelGuide:onTap()
    return self:onClose()
end

function PanelGuide:onClose()
    UIManager:close(self, "full")
    return true
end

function PanelGuide:onCloseWidget()
    if self.image then
        self.image:free()
        self.image = nil
    end
    for _i, text in ipairs(self.texts) do
        text.widget:free()
    end
end

function PanelGuide:onShow()
    UIManager:setDirty(self, "full")
    return true
end

return PanelGuide
