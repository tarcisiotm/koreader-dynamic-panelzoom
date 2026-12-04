--[[
PanelDebugOverlay: full-screen view of the whole page with the detected panels drawn on it.

Each panel is outlined (black and white, so it shows on light and dark pages) and labelled
with its reading-order number. A header line shows how the page was analysed.
Tap anywhere (or press Back) to close it and continue reading.

Used while the gutter-based panel detector is experimental, to check its results on the device.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Screen = require("device").screen
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

local PanelDebugOverlay = InputContainer:extend{
    name = "PanelDebugOverlay",
    covers_fullscreen = true,
    document = nil,  -- KOReader document
    pageno = nil,
    panels = nil,    -- ordered list of normalised { x, y, w, h }
    info = nil,      -- debug-info table from GutterPanelDetector (plus `detector`)
    on_close = nil,  -- optional callback
}

local function isFullPage(p)
    return p.x <= 0.001 and p.y <= 0.001 and p.w >= 0.999 and p.h >= 0.999
end

function PanelDebugOverlay:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
    if Device:hasKeys() then
        self.key_events = {
            Close = { { Device.input.group.Back } },
        }
    end

    self.header = TextWidget:new{
        text = self:_headerText(),
        face = Font:getFace("smallinfofont"),
        max_width = sw - Screen:scaleBySize(16),
    }
    self.header_h = self.header:getSize().h + Screen:scaleBySize(8)

    self:_renderPage(sw, sh - self.header_h)
end

function PanelDebugOverlay:_headerText()
    local info = self.info or {}
    local parts = {}
    if not self.info then
        -- Panels came from before the gutter detector was enabled (or from an older analysis)
        table.insert(parts, "no detection info")
    else
        table.insert(parts, info.detector or "gutter")
    end
    if info.cached then
        table.insert(parts, "cached")
    end
    if info.is_colour ~= nil then
        table.insert(parts, info.is_colour and "colour" or "gray")
    end
    if info.bg then
        local bg = "bg " .. info.bg
        if info.border_trusted == false then
            bg = bg .. " (border not trusted)"
        elseif info.inverted then
            bg = bg .. " (dark)"
        end
        table.insert(parts, bg)
    end
    local real, full = 0, 0
    for _, p in ipairs(self.panels or {}) do
        if isFullPage(p) then full = full + 1 else real = real + 1 end
    end
    local count = string.format("%d panels", real)
    if full > 0 and real > 0 then
        count = count .. " + full page"
    end
    table.insert(parts, count)
    if info.total_ms then
        table.insert(parts, string.format("%.0f ms", info.total_ms))
    end
    return table.concat(parts, " · ")
end

function PanelDebugOverlay:_renderPage(max_w, max_h)
    local dims = self.document:getNativePageDimensions(self.pageno)
    if not dims then return end
    local zoom = math.min(max_w / dims.w, max_h / dims.h)

    local tile
    local info = debug.getinfo(self.document.renderPage, "u")
    if info and info.nparams and info.nparams >= 8 then
        tile = self.document:renderPage(self.pageno, nil, zoom, 0, 1.0, 1.0, false)
    else
        tile = self.document:renderPage(self.pageno, nil, zoom, 0, 1.0, false)
    end
    if not tile or not tile.bb then
        logger.warn("PanelDebugOverlay: could not render the page")
        return
    end

    -- The tile belongs to KOReader's cache: draw on our own copy
    local image = tile.bb:copy()
    local iw, ih = image:getWidth(), image:getHeight()

    local outer = Screen:scaleBySize(4)
    local inner = Screen:scaleBySize(2)
    local face = Font:getFace("cfont", 22)
    local pad = Screen:scaleBySize(4)

    -- Separators found by the detector: gutter chains and bridges across art
    local is_colour = image:getType() == Blitbuffer.TYPE_BBRGB32
    local chain_colour = is_colour and Blitbuffer.ColorRGB32(0, 170, 255, 255) or Blitbuffer.COLOR_GRAY
    local bridge_colour = is_colour and Blitbuffer.ColorRGB32(255, 0, 200, 255) or Blitbuffer.COLOR_BLACK
    local function drawSegment(seg, size, colour)
        local x0, y0 = seg[1] * iw, seg[2] * ih
        local x1, y1 = seg[3] * iw, seg[4] * ih
        local steps = math.max(1, math.floor(math.max(math.abs(x1 - x0), math.abs(y1 - y0))))
        local half = math.floor(size / 2)
        for k = 0, steps do
            local x = math.max(0, math.min(iw - size, math.floor(x0 + (x1 - x0) * k / steps) - half))
            local y = math.max(0, math.min(ih - size, math.floor(y0 + (y1 - y0) * k / steps) - half))
            image:paintRect(x, y, size, size, colour)
        end
    end
    local sep_info = self.info or {}
    for _, seg in ipairs(sep_info.separator_chains or {}) do
        drawSegment(seg, Screen:scaleBySize(3), chain_colour)
    end
    for _, seg in ipairs(sep_info.separator_bridges or {}) do
        drawSegment(seg, Screen:scaleBySize(5), bridge_colour)
    end

    -- Number only the real panels; full-page entries (display full page before/after)
    -- are not drawn and are mentioned in the header instead
    local index = 0
    for _, p in ipairs(self.panels or {}) do
        if not isFullPage(p) then
            index = index + 1
            local x = math.floor(p.x * iw)
            local y = math.floor(p.y * ih)
            local w = math.max(1, math.floor(p.w * iw))
            local h = math.max(1, math.floor(p.h * ih))
            image:paintBorder(x, y, w, h, outer, Blitbuffer.COLOR_BLACK)
            if w > 2 * outer and h > 2 * outer then
                image:paintBorder(x + outer, y + outer, w - 2 * outer, h - 2 * outer, inner, Blitbuffer.COLOR_WHITE)
            end

            local label = TextWidget:new{
                text = tostring(index),
                face = face,
                bold = true,
                fgcolor = Blitbuffer.COLOR_WHITE,
            }
            local size = label:getSize()
            local lx, ly = x + outer + inner, y + outer + inner
            image:paintRect(lx, ly, size.w + 2 * pad, size.h, Blitbuffer.COLOR_BLACK)
            label:paintTo(image, lx + pad, ly)
            if label.free then label:free() end
        end
    end

    self.image = image
    self.image_x = math.floor((max_w - iw) / 2)
    self.image_y = self.header_h + math.floor((max_h - ih) / 2)
end

function PanelDebugOverlay:paintTo(bb, x, y)
    bb:paintRect(x, y, self.dimen.w, self.dimen.h, Blitbuffer.COLOR_WHITE)
    self.header:paintTo(bb, x + Screen:scaleBySize(8), y + Screen:scaleBySize(4))
    if self.image then
        bb:blitFrom(self.image, x + self.image_x, y + self.image_y, 0, 0, self.image:getWidth(), self.image:getHeight())
    end
end

function PanelDebugOverlay:onTap()
    self:onClose()
    return true
end

function PanelDebugOverlay:onClose()
    UIManager:close(self, "full")
    if self.on_close then self.on_close() end
    return true
end

function PanelDebugOverlay:onCloseWidget()
    if self.image then
        self.image:free()
        self.image = nil
    end
    if self.header and self.header.free then
        self.header:free()
    end
end

function PanelDebugOverlay:onShow()
    UIManager:setDirty(self, "full")
    return true
end

return PanelDebugOverlay
