--[[
SpreadViewer - Continuous Reading Mode: free pan/zoom over pages laid side by side.

Pages sit on one continuous horizontal strip, in reading order (LTR: page numbers grow to
the right; RTL: they grow to the left), with no gap, so two-page spreads join up. The user
can pan, swipe and pinch across page boundaries until they leave the mode.

Coordinates
  Strip units: every page is scaled to height 1, so page p is `aspect_p = w/h` wide.
  Slot s holds page start_page + s * dir (dir = +1 LTR, -1 RTL); slot 0 starts at x = 0.
  zoom = screen pixels per strip unit. "Strip pixels" = strip units * zoom.

Memory
  Only the viewport plus a margin is rendered, into ONE Blitbuffer we own (`_buf`).
  Each page piece comes from KOReader's tile cache, which frees tiles when it evicts them,
  so every piece is copied into `_buf` immediately and the tile reference is dropped
  before the next piece is rendered. The old `_buf` is freed when a new one replaces it.

Future: an `axis = "vertical"` layout (webtoons) would normalise pages to width 1 instead.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Screen = Device.screen
local UIManager = require("ui/uimanager")
local logger = require("logger")

-- Margins rendered around the viewport, in screens
local MARGIN_X = 0.5
local MARGIN_Y = 0.25
-- Max zoom, as a multiple of the page's native resolution
local MAX_NATIVE_SCALE = 4.0
-- How far a side tap / page key moves, in screens
local TAP_STEP = 0.9

local SpreadViewer = InputContainer:extend{
    name = "SpreadViewer",
    fullscreen = true,
    covers_fullscreen = true,

    document = nil,          -- KOReader document
    start_page = 1,
    reading_direction = "ltr",
    render_fn = nil,         -- function(pageno, rect, scale) -> cache-owned bb (copy it right away)
    doc_settings = nil,      -- { contrast = n, invert = bool }
    onMenuTap = nil,         -- bottom-right corner tap
    onLeave = nil,           -- Back key

    -- Internal state
    _slots = nil,            -- [s] = { page, x, w, dim }
    _min_slot = 0,
    _max_slot = 0,
    _left_end = false,       -- true once the first page in strip order is loaded
    _right_end = false,
    _buf = nil,
    _buf_px = nil,           -- { x, y, w, h } of _buf in strip pixels
    _buf_zoom = nil,
}

function SpreadViewer:init()
    self.screen_w = Screen:getWidth()
    self.screen_h = Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.screen_w, h = self.screen_h }
    self.dir = (self.reading_direction == "rtl") and -1 or 1
    self.page_count = self.document:getPageCount()

    self._slots = {}
    self._min_slot, self._max_slot = 0, 0
    self._left_end, self._right_end = false, false
    self._slots[0] = self:_makeSlot(self.start_page, 0)

    local first = self._slots[0]
    -- Start: current page fit to screen height, centred
    self.zoom = self.screen_h
    self.min_zoom = math.min(self.screen_h, self.screen_w / (2 * first.w))
    self.max_zoom = math.max(self.screen_h * 2, MAX_NATIVE_SCALE * first.dim.h)
    self.cx = first.w / 2
    self.cy = 0.5

    self:setupGestures()
    self:_moveTo(self.cx, self.cy)
    logger.info(string.format("SpreadViewer: opened at page %d (%s), zoom %.1f",
        self.start_page, self.reading_direction, self.zoom))
end

function SpreadViewer:setupGestures()
    local range = self.dimen
    self.ges_events = {
        Tap        = { GestureRange:new{ ges = "tap", range = range } },
        Pan        = { GestureRange:new{ ges = "pan", range = range } },
        PanRelease = { GestureRange:new{ ges = "pan_release", range = range } },
        Swipe      = { GestureRange:new{ ges = "swipe", range = range } },
        Spread     = { GestureRange:new{ ges = "spread", range = range } },
        Pinch      = { GestureRange:new{ ges = "pinch", range = range } },
    }
    if Device:hasKeys() then
        self.key_events = {
            KeyNext  = { { Device.input.group.PgFwd } },
            KeyPrev  = { { Device.input.group.PgBack } },
            KeyClose = { { Device.input.group.Back } },
        }
    end
    -- Same zone as the panel viewer's quick menu corner
    self:registerTouchZones({
        {
            id = "spreadviewer_quick_menu_tap",
            ges = "tap",
            screen_zone = { ratio_x = 0.85, ratio_y = 0.9, ratio_w = 0.15, ratio_h = 0.1 },
            handler = function()
                if self.onMenuTap then
                    self.onMenuTap()
                    return true
                end
                return false
            end,
        },
    })
end

----------------------------------------------------------------------------
-- Strip layout
----------------------------------------------------------------------------

function SpreadViewer:_makeSlot(page, x)
    local dim = self.document:getNativePageDimensions(page)
    if not dim or not dim.w or dim.w <= 0 or not dim.h or dim.h <= 0 then
        dim = { w = 700, h = 1000 } -- unreadable page: keep a placeholder of a typical shape
    end
    return { page = page, x = x, w = dim.w / dim.h, dim = dim }
end

local function validPage(self, page)
    return page >= 1 and page <= self.page_count
end

-- Loads slots until [x0, x1] is covered or the document ends
function SpreadViewer:_extendTo(x0, x1)
    while not self._right_end do
        local last = self._slots[self._max_slot]
        if last.x + last.w >= x1 then break end
        local page = last.page + self.dir
        if not validPage(self, page) then
            self._right_end = true
        else
            self._max_slot = self._max_slot + 1
            self._slots[self._max_slot] = self:_makeSlot(page, last.x + last.w)
        end
    end
    while not self._left_end do
        local first = self._slots[self._min_slot]
        if first.x <= x0 then break end
        local page = first.page - self.dir
        if not validPage(self, page) then
            self._left_end = true
        else
            local slot = self:_makeSlot(page, 0)
            slot.x = first.x - slot.w
            self._min_slot = self._min_slot - 1
            self._slots[self._min_slot] = slot
        end
    end
end

function SpreadViewer:_stripLeft()
    return self._slots[self._min_slot].x
end

function SpreadViewer:_stripRight()
    local last = self._slots[self._max_slot]
    return last.x + last.w
end

-- Page whose slot contains the view centre (nearest one at the strip ends)
function SpreadViewer:getCenterPage()
    for s = self._min_slot, self._max_slot do
        local slot = self._slots[s]
        if self.cx < slot.x + slot.w then
            return slot.page
        end
    end
    return self._slots[self._max_slot].page
end

----------------------------------------------------------------------------
-- View
----------------------------------------------------------------------------

-- Sets the view centre, loads pages around it, clamps to the strip, and re-renders if needed
function SpreadViewer:_moveTo(cx, cy)
    local vw = self.screen_w / self.zoom
    local vh = self.screen_h / self.zoom
    local mx = MARGIN_X * vw

    self:_extendTo(cx - vw / 2 - mx, cx + vw / 2 + mx)

    -- Horizontal clamp: stop at the document ends, centre if the strip is narrower than the view
    local left, right = self:_stripLeft(), self:_stripRight()
    if right - left <= vw and self._left_end and self._right_end then
        cx = (left + right) / 2
    else
        if self._left_end then cx = math.max(cx, left + vw / 2) end
        if self._right_end then cx = math.min(cx, right - vw / 2) end
    end
    -- Vertical clamp: page height is 1
    if vh >= 1 then
        cy = 0.5
    else
        cy = math.max(vh / 2, math.min(cy, 1 - vh / 2))
    end

    self.cx, self.cy = cx, cy
    self:_ensureBuffer()
end

-- Viewport origin in strip pixels
function SpreadViewer:_viewOrigin()
    return math.floor(self.cx * self.zoom - self.screen_w / 2 + 0.5),
           math.floor(self.cy * self.zoom - self.screen_h / 2 + 0.5)
end

function SpreadViewer:_ensureBuffer()
    local vx, vy = self:_viewOrigin()
    local b = self._buf_px
    if self._buf and self._buf_zoom == self.zoom and b then
        -- Visible part of the strip (the view may extend past the strip ends)
        local zoom = self.zoom
        local sx0 = math.max(vx, math.floor(self:_stripLeft() * zoom + 0.5))
        local sx1 = math.min(vx + self.screen_w, math.floor(self:_stripRight() * zoom + 0.5))
        local sy0 = math.max(vy, 0)
        local sy1 = math.min(vy + self.screen_h, math.floor(zoom))
        if sx0 >= b.x and sx1 <= b.x + b.w and sy0 >= b.y and sy1 <= b.y + b.h then
            return -- still covered
        end
    end
    self:_render()
end

-- Renders viewport + margins into a new owned buffer, then frees the old one
function SpreadViewer:_render()
    local zoom = self.zoom
    local vx, vy = self:_viewOrigin()
    local mx = math.floor(MARGIN_X * self.screen_w)
    local my = math.floor(MARGIN_Y * self.screen_h)

    local px0 = math.max(vx - mx, math.floor(self:_stripLeft() * zoom + 0.5))
    local px1 = math.min(vx + self.screen_w + mx, math.floor(self:_stripRight() * zoom + 0.5))
    local py0 = math.max(vy - my, 0)
    local py1 = math.min(vy + self.screen_h + my, math.floor(zoom))
    if px1 <= px0 or py1 <= py0 then return end

    local buf_w, buf_h = px1 - px0, py1 - py0
    local buf = nil

    for s = self._min_slot, self._max_slot do
        local slot = self._slots[s]
        local scale = zoom / slot.dim.h -- page-native units -> screen pixels
        local sx0 = math.floor(slot.x * zoom + 0.5)
        -- Clip to the real page width so we never draw past the page's edge
        local sx1 = math.min(math.floor((slot.x + slot.w) * zoom + 0.5),
                             sx0 + math.floor(slot.dim.w * scale))
        local ox0, ox1 = math.max(px0, sx0), math.min(px1, sx1)
        if ox1 > ox0 then
            local scaled_rect = Geom:new{ x = ox0 - sx0, y = py0, w = ox1 - ox0, h = py1 - py0 }
            local rect = {
                x = scaled_rect.x / scale, y = scaled_rect.y / scale,
                w = scaled_rect.w / scale, h = scaled_rect.h / scale,
                scaled_rect = scaled_rect,
            }
            local tile_bb = self.render_fn(slot.page, rect, scale)
            if tile_bb then
                if not buf then
                    buf = Blitbuffer.new(buf_w, buf_h, tile_bb:getType())
                    buf:fill(Blitbuffer.COLOR_WHITE)
                end
                -- Copy now: rendering the next piece may evict (and free) this tile
                buf:blitFrom(tile_bb, ox0 - px0, 0, 0, 0,
                    math.min(tile_bb:getWidth(), ox1 - ox0),
                    math.min(tile_bb:getHeight(), buf_h))
            else
                logger.warn(string.format("SpreadViewer: could not render page %d", slot.page))
            end
            tile_bb = nil -- luacheck: ignore (drop the cache reference)
        end
    end

    if not buf then return end

    local cfg = self.doc_settings or {}
    if cfg.contrast and cfg.contrast ~= 1.0 and buf.contrast then
        buf:contrast(cfg.contrast)
    end
    if cfg.invert and buf.invert then
        buf:invert()
    end

    if self._buf then self._buf:free() end
    self._buf = buf
    self._buf_px = { x = px0, y = py0, w = buf_w, h = buf_h }
    self._buf_zoom = zoom
    logger.info(string.format("SpreadViewer: rendered %dx%d at strip px (%d,%d), zoom %.1f, slots %d..%d",
        buf_w, buf_h, px0, py0, zoom, self._min_slot, self._max_slot))
end

function SpreadViewer:paintTo(bb, x, y)
    bb:paintRect(0, 0, self.screen_w, self.screen_h, Blitbuffer.COLOR_WHITE)
    local b = self._buf_px
    if not self._buf or not b then return end

    local vx, vy = self:_viewOrigin()
    local ix0, iy0 = math.max(vx, b.x), math.max(vy, b.y)
    local ix1 = math.min(vx + self.screen_w, b.x + b.w)
    local iy1 = math.min(vy + self.screen_h, b.y + b.h)
    if ix1 <= ix0 or iy1 <= iy0 then return end

    local dx, dy = ix0 - vx, iy0 - vy
    local ox, oy = ix0 - b.x, iy0 - b.y
    if Screen.sw_dithering then
        bb:ditherblitFrom(self._buf, dx, dy, ox, oy, ix1 - ix0, iy1 - iy0)
    else
        bb:blitFrom(self._buf, dx, dy, ox, oy, ix1 - ix0, iy1 - iy0)
    end
end

function SpreadViewer:refresh()
    UIManager:setDirty(self, function()
        return "ui", self.dimen, Screen.sw_dithering
    end)
end

-- Moves the view by (dx, dy) screen pixels
function SpreadViewer:panBy(dx, dy)
    self:_moveTo(self.cx + dx / self.zoom, self.cy + dy / self.zoom)
    self:refresh()
end

-- Multiplies the zoom by `factor`, keeping the strip point under (px, py) still
function SpreadViewer:zoomBy(factor, px, py)
    local new_zoom = math.max(self.min_zoom, math.min(self.max_zoom, self.zoom * factor))
    if new_zoom == self.zoom then return end
    px = px or self.screen_w / 2
    py = py or self.screen_h / 2
    local ox, oy = px - self.screen_w / 2, py - self.screen_h / 2
    local fx = self.cx + ox / self.zoom
    local fy = self.cy + oy / self.zoom
    self.zoom = new_zoom
    self:_moveTo(fx - ox / new_zoom, fy - oy / new_zoom)
    self:refresh()
end

-- Page under the view centre fits the screen height
function SpreadViewer:fitHeight()
    self.zoom = self.screen_h
    self:_moveTo(self.cx, 0.5)
    self:refresh()
end

-- The page under the view centre and its nearer neighbour fit the screen, centred on their join
function SpreadViewer:fitTwoPages()
    local center_s = self._min_slot
    for s = self._min_slot, self._max_slot do
        local slot = self._slots[s]
        center_s = s
        if self.cx < slot.x + slot.w then break end
    end
    local slot = self._slots[center_s]

    -- Make sure both neighbours are loaded, then pick the side the view centre is closer to
    self:_extendTo(slot.x - 1, slot.x + slot.w + 1)
    local left, right = self._slots[center_s - 1], self._slots[center_s + 1]
    local other
    if left and right then
        other = (self.cx >= slot.x + slot.w / 2) and right or left
    else
        other = left or right
    end

    if not other then
        -- Single-page document: fit the page
        self.zoom = math.min(self.screen_h, self.screen_w / slot.w)
        self.min_zoom = math.min(self.min_zoom, self.zoom)
        self:_moveTo(slot.x + slot.w / 2, 0.5)
    else
        self.zoom = math.min(self.screen_h, self.screen_w / (slot.w + other.w))
        self.min_zoom = math.min(self.min_zoom, self.zoom)
        local join = (other.x > slot.x) and other.x or slot.x
        self:_moveTo(join, 0.5)
    end
    self:refresh()
end

----------------------------------------------------------------------------
-- Gestures
----------------------------------------------------------------------------

function SpreadViewer:onTap(_, ges)
    if not ges or not ges.pos then return true end
    local x_pct = ges.pos.x / self.screen_w
    if x_pct < 0.3 then
        self:panBy(-TAP_STEP * self.screen_w, 0)
    elseif x_pct > 0.7 then
        self:panBy(TAP_STEP * self.screen_w, 0)
    end
    return true
end

-- Like ImageViewer: remember the drag, apply it once on release (one e-ink refresh per drag)
function SpreadViewer:onPan(_, ges)
    if ges and ges.relative then
        self._pan_dx, self._pan_dy = ges.relative.x, ges.relative.y
    end
    return true
end

function SpreadViewer:onPanRelease()
    if self._pan_dx then
        local dx, dy = self._pan_dx, self._pan_dy
        self._pan_dx, self._pan_dy = nil, nil
        -- Content follows the finger
        self:panBy(-dx, -dy)
    end
    return true
end

function SpreadViewer:onSwipe(_, ges)
    if not ges or not ges.direction then return true end
    local d = ges.distance or (0.8 * self.screen_w)
    local dx, dy = 0, 0
    local dir = ges.direction
    if dir:find("west") then dx = d elseif dir:find("east") then dx = -d end
    if dir:find("north") then dy = d elseif dir:find("south") then dy = -d end
    if dx ~= 0 or dy ~= 0 then self:panBy(dx, dy) end
    return true
end

-- Zoom factor from a pinch/spread gesture
function SpreadViewer:_gestureFactor(ges, spreading)
    local distance = math.abs(ges.distance or 0)
    if distance <= 0 then return 1 end
    local span = ges.span
    if span and span > 0 then
        -- span = finger distance at the end of the gesture
        if spreading and span > distance then return span / (span - distance) end
        if not spreading then return span / (span + distance) end
    end
    local ref = math.min(self.screen_w, self.screen_h) / 2
    return spreading and (ref + distance) / ref or ref / (ref + distance)
end

function SpreadViewer:onSpread(_, ges)
    if not ges then return true end
    local pos = ges.pos or {}
    self:zoomBy(self:_gestureFactor(ges, true), pos.x, pos.y)
    return true
end

function SpreadViewer:onPinch(_, ges)
    if not ges then return true end
    local pos = ges.pos or {}
    self:zoomBy(self:_gestureFactor(ges, false), pos.x, pos.y)
    return true
end

function SpreadViewer:onKeyNext()
    self:panBy(self.dir * TAP_STEP * self.screen_w, 0)
    return true
end

function SpreadViewer:onKeyPrev()
    self:panBy(-self.dir * TAP_STEP * self.screen_w, 0)
    return true
end

function SpreadViewer:onKeyClose()
    if self.onLeave then self.onLeave() end
    return true
end

----------------------------------------------------------------------------
-- Lifecycle
----------------------------------------------------------------------------

function SpreadViewer:freeResources()
    if self._buf then
        self._buf:free()
        self._buf = nil
    end
    self._buf_px = nil
    self._slots = {}
    self._min_slot, self._max_slot = 0, 0
end

function SpreadViewer:onCloseWidget()
    self:freeResources()
end

return SpreadViewer
