--[[
PageRaster: a small, read-only RGB copy of one document page, used for panel detection.

The page is drawn at a low zoom (its long side becomes `max_dim` pixels), so the
analysis is fast and the memory use stays low (about 2 MB at 700 px).

Colour: on black and white e-readers KOReader renders pages in grayscale, which
loses the difference between a coloured gutter and art of the same brightness.
For MuPDF documents (PDF, CBZ, ...) we briefly turn colour rendering on for our own
draw, then restore it. Our draw never touches KOReader's tile cache.
If that fails (e.g. DjVu), we fall back to Document:renderPage, which may be grayscale.
]]

local Blitbuffer = require("ffi/blitbuffer")
local logger = require("logger")
local ffi = require("ffi")

local PageRaster = {}
PageRaster.__index = PageRaster

-- Draws the page ourselves into a new RGB32 buffer we own. Returns the buffer or nil.
local function drawColourPage(document, pageno, zoom, w, h)
    local mdoc = document._document
    if not (mdoc and mdoc.openPage and mdoc.setColorRendering) then return nil end

    local DrawContext = require("ffi/drawcontext")
    local was_colour = mdoc.color and true or false
    mdoc:setColorRendering(true)

    local ok, result = pcall(function()
        local page = mdoc:openPage(pageno)
        if not page then return nil end
        local dc = DrawContext.new()
        dc:setRotate(0)
        dc:setOffset(0, 0)
        dc:setZoom(zoom)
        local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
        local draw_ok, err = pcall(page.draw, page, dc, bb, 0, 0, document.render_mode)
        page:close()
        if not draw_ok then
            bb:free()
            error(err)
        end
        return bb
    end)

    -- Always restore the document's colour mode, even if drawing failed
    mdoc:setColorRendering(was_colour)

    if not ok then
        logger.warn("PageRaster: colour draw failed: " .. tostring(result))
        return nil
    end
    return result
end

-- Falls back to KOReader's normal render. The tile belongs to the tile cache: never free it.
local function renderCachedPage(document, pageno, zoom)
    local tile
    local info = debug.getinfo(document.renderPage, "u")
    if info and info.nparams and info.nparams >= 8 then
        tile = document:renderPage(pageno, nil, zoom, 0, 1.0, 1.0, false)
    else
        tile = document:renderPage(pageno, nil, zoom, 0, 1.0, false)
    end
    return tile and tile.bb
end

-- Copies a Blitbuffer into our own r/g/b byte arrays.
-- Returns r, g, b arrays (g and b are the same array as r for grayscale) and is_colour.
local function copyPixels(bb, w, h)
    local n = w * h
    local bbtype = bb:getType()

    if bbtype == Blitbuffer.TYPE_BB8 then
        local gray = ffi.new("uint8_t[?]", n)
        local src = ffi.cast("uint8_t*", bb.data)
        local stride = tonumber(bb.stride)
        for y = 0, h - 1 do
            ffi.copy(gray + y * w, src + y * stride, w)
        end
        return gray, gray, gray, false
    end

    local r = ffi.new("uint8_t[?]", n)
    local g = ffi.new("uint8_t[?]", n)
    local b = ffi.new("uint8_t[?]", n)
    local is_colour = false

    local bpp = (bbtype == Blitbuffer.TYPE_BBRGB32 and 4) or (bbtype == Blitbuffer.TYPE_BBRGB24 and 3) or nil
    if bpp then
        local src = ffi.cast("uint8_t*", bb.data)
        local stride = tonumber(bb.stride)
        for y = 0, h - 1 do
            local row = src + y * stride
            local base = y * w
            for x = 0, w - 1 do
                local p = row + x * bpp
                local pr, pg, pb = p[0], p[1], p[2]
                r[base + x], g[base + x], b[base + x] = pr, pg, pb
                if not is_colour and (math.abs(pr - pg) > 12 or math.abs(pg - pb) > 12) then
                    is_colour = true
                end
            end
        end
    else
        -- Unusual buffer type: slow but safe path through getPixel
        for y = 0, h - 1 do
            for x = 0, w - 1 do
                local c = bb:getPixel(x, y):getColorRGB32()
                local i = y * w + x
                r[i], g[i], b[i] = c.r, c.g, c.b
                if not is_colour and (math.abs(c.r - c.g) > 12 or math.abs(c.g - c.b) > 12) then
                    is_colour = true
                end
            end
        end
    end

    if not is_colour then
        -- Save memory: one channel is enough for a gray page
        return r, r, r, false
    end
    return r, g, b, true
end

--- Renders `pageno` so its long side is about `max_dim` pixels.
-- Returns a PageRaster { w, h, r, g, b, is_colour, source } or nil on failure.
-- `dump_path` (optional): also save the analysis image as a PNG there, for offline debugging.
function PageRaster.fromDocument(document, pageno, max_dim, dump_path)
    local dims = document:getNativePageDimensions(pageno)
    if not dims or dims.w <= 0 or dims.h <= 0 then return nil end

    local zoom = max_dim / math.max(dims.w, dims.h)
    local w = math.max(1, math.floor(dims.w * zoom))
    local h = math.max(1, math.floor(dims.h * zoom))

    local bb = drawColourPage(document, pageno, zoom, w, h)
    local owned = bb ~= nil
    local source = "colour-draw"
    if not bb then
        bb = renderCachedPage(document, pageno, zoom)
        source = "render-page"
        if not bb then return nil end
        w = bb:getWidth()
        h = bb:getHeight()
    end

    if dump_path and bb.writePNG then
        local ok, err = pcall(bb.writePNG, bb, dump_path)
        if ok then
            logger.info("PageRaster: saved analysis image to " .. dump_path)
        else
            logger.warn("PageRaster: could not save analysis image: " .. tostring(err))
        end
    end

    local r, g, b, is_colour = copyPixels(bb, w, h)
    if owned then bb:free() end

    return setmetatable({
        w = w,
        h = h,
        r = r,
        g = g,
        b = b,
        is_colour = is_colour,
        source = source,
    }, PageRaster)
end

--- Returns r, g, b at (x, y). Coordinates are not checked.
function PageRaster:get(x, y)
    local i = y * self.w + x
    return self.r[i], self.g[i], self.b[i]
end

--- Drops our pixel arrays so the GC can reclaim them right away.
function PageRaster:free()
    self.r, self.g, self.b = nil, nil, nil
end

return PageRaster
