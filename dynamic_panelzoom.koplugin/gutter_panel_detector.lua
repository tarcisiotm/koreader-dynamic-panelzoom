--[[
GutterPanelDetector: finds comic panels by detecting the gutters (the page background
between panels) instead of the ink.

Stages, all on a small PageRaster (see page_raster.lua):
  1. Estimate the background colour from the page border (works for white, black
     and coloured gutters). If no colour dominates the border (art bleeding off the
     page), assume white and flag the result as "border not trusted".
  2. Flood-fill from the page border through background-like pixels: that region is
     the gutter. Everything else is content. Light areas inside framed panels are not
     reached, so they stay part of their panel.
  3. Separators (gutter_separators.lua): find gutters inside groups of panels, including
     slightly tilted ones, and cut through art that crosses them. These lines are removed
     from the content, so panels joined by art come apart.
  4. Recursive XY-cut with a tolerance: a row/column counts as a gutter even if a
     little content crosses it (art popping out of a frame, balloon tails).
  5. Leaf split: inside each XY-cut leaf, erode the content a little and label
     connected components. With the separators in place, this splits layouts that are
     not made of straight cuts across the page.
  6. Drop boxes that are too small to be panels.

Output: a list of { x, y, w, h } boxes normalised to 0..1 (unsorted), plus a debug-info
table. Ordering and full-page entries are handled by the caller.
]]

local PageRaster = require("page_raster")
local GutterSeparators = require("gutter_separators")
local logger = require("logger")
local ffi = require("ffi")
local bit = require("bit")

local GutterPanelDetector = {
    max_dim = 700,          -- analysis size of the page's long side, in pixels
    bg_tolerance = 40,      -- max channel difference to the background colour (0-255)
    gutter_max_fill = 0.03, -- a line is a gutter if at most this fraction of it is content
    min_gap = 0.006,        -- minimum gutter thickness, as a fraction of the page size
    erosion = 1,            -- pixels eroded before the leaf split (breaks thin bridges)
    min_panel_side = 0.08,  -- minimum panel width and height, as a fraction of the page
    min_panel_area = 0.02,  -- minimum panel area, as a fraction of the page
    border_trust = 0.4,     -- the dominant border colour must cover this much of the border
    scan_crop_max = 0.06,   -- dark scanner bands up to this fraction of a side are painted as background
    scan_thin_restore = 1,  -- bands this thin (px) may be a panel frame at the page edge: when the page
                            -- isn't rotated, they are put back before the flood fill (0 = off)
    noise_window = 24,      -- border pixels this close to the background colour measure paper noise
    no_dark_second = true,  -- light page: never take a dark second background colour (black panels
                            -- bleeding off the edges; black gutters have their own cut)
    light_bands = 0.98,     -- dark border colour: a light band this full across the whole page means
                            -- the page is light (black panels bleed off the edges; 0 = off)
    fill_steps = 2,         -- XY-cut retries with gutter_max_fill x2, x3 ... (0 = off)
    absorb_gap = 0.02,      -- XY-cut pieces smaller than a panel join a neighbour this close (fraction of page)
    absorb_frame = 0.6,     -- ...unless the neighbour's facing edge line is at least this full (a frame)
    black_gutters = true,   -- on light pages, solid near-black bands crossing a region are gutters
    black_luma = 80,        -- a pixel is near-black below this brightness (0-255)
    black_fill = 0.9,       -- a line is part of a black band if this much of it is near-black
    black_max = 0.05,       -- max black band thickness, as a fraction of the page
    black_side = 0.5,       -- lines 2-5 px beside a black band must be less near-black than this
    -- Separators (gutter_separators.lua): gutters inside groups of panels and art crossing them
    dark_distance = 60,     -- a border pixel is at least this far from the background brightness
    gap_max = 0.03,         -- max gutter width, as a fraction of the page
    gap_reach = 2,          -- a border must be within this many pixels of the gutter
    chain_slope = 0.15,     -- allowed gutter tilt (across / along)
    min_run = 0.03,         -- gutter marks must form runs this long (drops text noise)
    min_chain = 0.05,       -- minimum gutter chain length
    bridge_max = 0.55,      -- max length of art crossing a gutter that is cut through
    cross_margin = 3,       -- pixels checked on each side for a gutter crossing a bridge
    cross_hole = true,      -- ...past a gap as thick as the bridge where the two gutters meet, so a
                            -- gutter ending at a T-junction is not bridged into the next panel
    ext_max = 0.02,         -- max length a gutter's loose end is extended to reach the margin
    long_chain = 0.15,      -- chains at least this long may be extended even if not anchored
    anchor_margin = 4,      -- a bridged line's ends must reach the margin/a gutter within this many px
    -- Leaf split: pieces without a drawn frame are fragments of one panel, not panels
    frame_min = 0.6,        -- min mean fraction of a piece's box outline that is drawn
    frame_absorb = 0.5,     -- framed pieces this much inside the unframed area are absorbed
    frame_absorb_touch = true, -- ...as are framed pieces overlapping it at all (speed lines along a
                            -- fragment's edges look like a frame; a real panel doesn't overlap the art)
    cut_tolerance = 4,      -- pieces tiling a leaf with straight cuts may overlap this many px
    cut_gap_slope = 0.02,   -- the gutter line of a first cut may tilt up to this slope
    touch_share = 0.9,      -- pieces whose boxes touch (no gap) along this much of their edge merge...
    touch_frame = 0.7,      -- ...unless the lines beside that edge are drawn frames this full
    cut_span = 0.78,        -- ...and each side of a cut must span this much of the region
    cut_gap_fill = 0.1,     -- a first cut whose sides are merged must follow a line at most this full
    cut_nested_frame = 0.75, -- a nested cut whose sides are too narrow is still taken when the gutter
                            -- has drawn lines this full on both sides (0 = off)
    cut_lid = 2,            -- XY-cuts skip a gap covered by a drawn line along the region's first/last
                            -- this many lines (a frame drawn across it: one panel; 0 = off)...
    cut_lid_side = 0.5,     -- ...unless a side of the gap has a drawn line this long (a panel frame)
    cut_nested_edge = 0.6,  -- a nested cut through a blank run needs a drawn line this full on at
                            -- least one side (else it is white space inside one panel; 0 = off)
    cut_top_edge = 0.3,     -- likewise for a first cut (white sky between two figures; 0 = off)
    loose_edge = 0.4,       -- a framed piece beside the unframed area across a blank run with no
                            -- drawn line this full on either side joins it (0 = off)
    unframed_merge = 0.35,  -- looser XY-cuts skip blank lines whose facing edges are both drawn less
                            -- than this (inside a frameless area, not between panels; 0 = off)
    merge_overlap = 0.15,   -- leaf pieces whose boxes overlap this much of the smaller are merged
    -- Tilted scans and slanted gutters
    deskew = true,          -- straighten tilted scans before detection
    skew_max = 3.0,         -- largest tilt searched, in degrees
    skew_step = 0.1,        -- tilt search step, in degrees
    skew_min = 0.3,         -- smaller tilts are left alone
    skew_agree = 0.3,       -- horizontal and vertical lines must agree on the tilt within this
    slant_max = 0.1,        -- XY-cut also tries slanted gutters up to this slope (0 = off)
    slant_min = 0.02,       -- ...from this slope (flatter gutters are left to the straight cuts)
    slant_step = 0.01,      -- slope search step
    slant_fill = 0.1,       -- a slanted gutter line may be at most this full (art crossing it)
    slant_frame = 0.5,      -- lines beside a slanted gutter must be at least this full (drawn frames)
    slant_sample = 4,       -- count every Nth pixel along a slanted line (speed)
    slant_min_gutter = 0.08,-- regions with less gutter than this inside are closed panels: not tried
    slant_absorb = 8,       -- slanted-cut pieces narrower than this many lines (slivers at the region's
                            -- edge) join their neighbour (0 = off)...
    slant_absorb_frame = 0.8, -- ...and the cut then needs drawn frame lines this full on both sides
    leaf_thin = true,       -- the leaf split's pieces are cut along a straight gutter only one line
                            -- wide (thin at the analysis size) with frame lines along both sides
    leaf_thin_fill = 0.2,   -- ...which may be this full (art crossing it)...
    leaf_thin_frame = 0.9,  -- ...if the lines on both sides are at least this full
}
GutterPanelDetector.__index = GutterPanelDetector

function GutterPanelDetector:new(o)
    o = o or {}
    return setmetatable(o, self)
end

local function now_ms()
    return os.clock() * 1000
end

-- Stage 1: dominant colour of the outer border ring
-- Scanner junk: bands along the page sides where at least 90% of each line is very dark
-- (luma < 80), at most scan_crop_max of the side. A band that reaches the maximum is page
-- background (an inverted or black splash page), so that side is not cropped.
-- Returns top, bottom, left, right band widths in pixels.
function GutterPanelDetector:_scanBorder(raster)
    local w, h = raster.w, raster.h
    if not self.scan_crop_max or self.scan_crop_max <= 0 then return 0, 0, 0, 0 end
    local R, G, B = raster.r, raster.g, raster.b
    local function isDark(i)
        return (R[i] * 77 + G[i] * 150 + B[i] * 29) < 80 * 256
    end
    local function rowJunk(y)
        local d, base = 0, y * w
        for x = 0, w - 1 do if isDark(base + x) then d = d + 1 end end
        return d >= 0.9 * w
    end
    local function colJunk(x)
        local d = 0
        for y = 0, h - 1 do if isDark(y * w + x) then d = d + 1 end end
        return d >= 0.9 * h
    end
    local function band(count, junk, from_end)
        local kmax = math.max(1, math.floor(count * self.scan_crop_max + 0.5))
        local k = 0
        while k < kmax and junk(from_end and (count - 1 - k) or k) do k = k + 1 end
        return k >= kmax and 0 or k
    end
    return band(h, rowJunk, false), band(h, rowJunk, true), band(w, colJunk, false), band(w, colJunk, true)
end

-- Copies the pixels of the bands at most `thin` px wide, before paintBands paints them.
-- A 1 px "band" is often a panel frame drawn at the very edge of the page, not scanner junk;
-- painting it over opens that panel to the flood fill and it disappears.
-- Returns a flat list { index, r, g, b, index, r, g, b, ... }, or nil when there is nothing to keep.
local function saveThinBands(raster, thin, top, bottom, left, right)
    if not thin or thin <= 0 then return nil end
    local w, h = raster.w, raster.h
    local R, G, B = raster.r, raster.g, raster.b
    local saved = {}
    local function keep(i)
        local n = #saved
        saved[n + 1], saved[n + 2], saved[n + 3], saved[n + 4] = i, R[i], G[i], B[i]
    end
    if top > 0 and top <= thin then
        for y = 0, top - 1 do for x = 0, w - 1 do keep(y * w + x) end end
    end
    if bottom > 0 and bottom <= thin then
        for y = h - bottom, h - 1 do for x = 0, w - 1 do keep(y * w + x) end end
    end
    if left > 0 and left <= thin then
        for y = 0, h - 1 do for x = 0, left - 1 do keep(y * w + x) end end
    end
    if right > 0 and right <= thin then
        for y = 0, h - 1 do for x = w - right, w - 1 do keep(y * w + x) end end
    end
    return #saved > 0 and saved or nil
end

-- Puts back the pixels saved by saveThinBands
local function restoreBands(raster, saved)
    local R, G, B = raster.r, raster.g, raster.b
    for k = 1, #saved, 4 do
        local i = saved[k]
        R[i], G[i], B[i] = saved[k + 1], saved[k + 2], saved[k + 3]
    end
end

-- Paints the scanner bands with the background colour so the flood fill enters there.
-- Grayscale rasters share one array for r/g/b; their background is gray, so this stays consistent.
local function paintBands(raster, top, bottom, left, right, r, g, b)
    local w, h = raster.w, raster.h
    local R, G, B = raster.r, raster.g, raster.b
    for y = 0, h - 1 do
        local base = y * w
        local full = y < top or y >= h - bottom
        for x = 0, w - 1 do
            if full or x < left or x >= w - right then
                local i = base + x
                R[i], G[i], B[i] = r, g, b
            end
        end
    end
end

-- Estimates the page background from a ring along the page border (inside any scanner bands).
-- Returns r, g, b, trusted, fraction, tol, second where:
--   tol    = colour tolerance, raised above bg_tolerance on noisy (scanned, yellowed) paper
--   second = { r, g, b } for a second background colour (white + black gutters), or nil
function GutterPanelDetector:_estimateBackground(raster, crop_t, crop_b, crop_l, crop_r)
    local W = raster.w
    local x_lo, x_hi = crop_l or 0, raster.w - 1 - (crop_r or 0)
    local y_lo, y_hi = crop_t or 0, raster.h - 1 - (crop_b or 0)
    local w, h = x_hi - x_lo + 1, y_hi - y_lo + 1
    local ring = math.max(2, math.floor(math.min(w, h) * 0.02))
    local counts, sum_r, sum_g, sum_b = {}, {}, {}, {}
    local total = 0
    local R, G, B = raster.r, raster.g, raster.b
    local idx = {}  -- ring pixel indices, reused for the noise pass

    local function add(i)
        local r, g, b = R[i], G[i], B[i]
        local key = bit.bor(bit.lshift(bit.rshift(r, 4), 8), bit.lshift(bit.rshift(g, 4), 4), bit.rshift(b, 4))
        counts[key] = (counts[key] or 0) + 1
        sum_r[key] = (sum_r[key] or 0) + r
        sum_g[key] = (sum_g[key] or 0) + g
        sum_b[key] = (sum_b[key] or 0) + b
        total = total + 1
        idx[total] = i
    end

    for y = y_lo, y_hi do
        local base = y * W
        if y < y_lo + ring or y > y_hi - ring then
            for x = x_lo, x_hi do add(base + x) end
        else
            for x = x_lo, x_lo + ring - 1 do add(base + x) end
            for x = x_hi - ring + 1, x_hi do add(base + x) end
        end
    end

    local best_key, best_count, second_key, second_count = nil, 0, nil, 0
    for key, c in pairs(counts) do
        if c > best_count then
            second_key, second_count = best_key, best_count
            best_key, best_count = key, c
        elseif c > second_count then
            second_key, second_count = key, c
        end
    end
    local function binColour(key, c)
        return math.floor(sum_r[key] / c + 0.5), math.floor(sum_g[key] / c + 0.5), math.floor(sum_b[key] / c + 0.5)
    end

    local tol = self.bg_tolerance
    local abs, max = math.abs, math.max
    local fraction = total > 0 and best_count / total or 0
    local br, bgc, bb, second

    if best_key and fraction >= self.border_trust then
        br, bgc, bb = binColour(best_key, best_count)
    end

    if not br then
        return 255, 255, 255, false, fraction, tol, nil
    end

    -- A dark border colour may be black panels bleeding off the edges of a white page. A light
    -- band running across the whole page between two dark areas is then a gutter (on a dark page
    -- the dark margins would break it): if one exists, the light colour is the page.
    local edge_light = false
    local lb = self.light_bands or 0
    if lb > 0 and not second and (br * 77 + bgc * 150 + bb * 29) / 256 < 128 then
        local light = {}
        for k = 1, total do
            local i = idx[k]
            local r, g, b = R[i], G[i], B[i]
            if (r * 77 + g * 150 + b * 29) / 256 >= 128 then
                local key = bit.bor(bit.lshift(bit.rshift(r, 4), 8), bit.lshift(bit.rshift(g, 4), 4), bit.rshift(b, 4))
                light[key] = (light[key] or 0) + 1
            end
        end
        local lkey, lcount = nil, 0
        for key, c in pairs(light) do
            if c > lcount or (c == lcount and key < lkey) then lkey, lcount = key, c end
        end
        if lkey then
            local cr, cg, cb = binColour(lkey, counts[lkey])
            local rows = ffi.new("int32_t[?]", h)
            local cols = ffi.new("int32_t[?]", w)
            for y = y_lo, y_hi do
                local base = y * W
                for x = x_lo, x_hi do
                    local i = base + x
                    if abs(R[i] - cr) <= tol and abs(G[i] - cg) <= tol and abs(B[i] - cb) <= tol then
                        rows[y - y_lo] = rows[y - y_lo] + 1
                        cols[x - x_lo] = cols[x - x_lo] + 1
                    end
                end
            end
            -- an interior run (not touching either end) of at least 2 full lines
            local function interiorBand(prof, n, len)
                local k = 0
                while k < n do
                    if prof[k] >= lb * len then
                        local j = k
                        while j < n and prof[j] >= lb * len do j = j + 1 end
                        if k > 0 and j < n and j - k >= 2 then return true end
                        k = j
                    else
                        k = k + 1
                    end
                end
                return false
            end
            if interiorBand(rows, h, w) or interiorBand(cols, w, h) then
                br, bgc, bb = cr, cg, cb
                fraction = lcount / total
                edge_light = true
            end
        end
    end

    -- Adaptive tolerance: measure paper noise (largest channel spread) near the background
    -- colour; raise the tolerance on noisy paper, never lower it
    local win = self.noise_window
    local n, s1, s2 = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
    for k = 1, total do
        local i = idx[k]
        local r, g, b = R[i], G[i], B[i]
        if abs(r - br) <= win and abs(g - bgc) <= win and abs(b - bb) <= win then
            n[1] = n[1] + 1
            s1[1], s1[2], s1[3] = s1[1] + r, s1[2] + g, s1[3] + b
            s2[1], s2[2], s2[3] = s2[1] + r * r, s2[2] + g * g, s2[3] + b * b
        end
    end
    if n[1] > 1 then
        local sigma = 0
        for c = 1, 3 do
            local mean = s1[c] / n[1]
            sigma = max(sigma, math.sqrt(max(0, s2[c] / n[1] - mean * mean)))
        end
        tol = math.floor(max(tol, math.min(tol + 25, 4 * sigma + 15)))
    end

    -- Second background colour on a trusted page: another colour far from the first that
    -- covers at least a quarter of the border on its own
    if not second and not edge_light and second_key and second_count / total >= 0.25 then
        local r2, g2, b2 = binColour(second_key, second_count)
        local dark_on_light = self.no_dark_second and (br * 77 + bgc * 150 + bb * 29) / 256 >= 128
            and (r2 * 77 + g2 * 150 + b2 * 29) / 256 < 128
        if max(abs(r2 - br), abs(g2 - bgc), abs(b2 - bb)) > tol and not dark_on_light then
            second = { r2, g2, b2 }
        end
    end
    return br, bgc, bb, true, fraction, tol, second
end

-- Builds a mask: 1 where the pixel looks like the background (any palette colour), 0 otherwise
function GutterPanelDetector:_backgroundMask(raster, bg_r, bg_g, bg_b, tol, second)
    local n = raster.w * raster.h
    local mask = ffi.new("uint8_t[?]", n)
    local R, G, B = raster.r, raster.g, raster.b
    tol = tol or self.bg_tolerance
    local abs = math.abs
    local s_r, s_g, s_b = -1000, -1000, -1000
    if second then s_r, s_g, s_b = second[1], second[2], second[3] end
    for i = 0, n - 1 do
        local r, g, b = R[i], G[i], B[i]
        if (abs(r - bg_r) <= tol and abs(g - bg_g) <= tol and abs(b - bg_b) <= tol)
           or (abs(r - s_r) <= tol and abs(g - s_g) <= tol and abs(b - s_b) <= tol) then
            mask[i] = 1
        end
    end
    return mask
end

-- Stage 2: flood fill from the border through background pixels.
-- Turns `mask` in place into a content mask: 1 = content, 0 = gutter.
function GutterPanelDetector:_floodGutter(mask, w, h)
    local n = w * h
    -- 0 = not background, 1 = background not yet reached, 2 = gutter (reached)
    local stack = ffi.new("int32_t[?]", n)
    local sp = 0

    local function seed(i)
        if mask[i] == 1 then
            mask[i] = 2
            stack[sp] = i
            sp = sp + 1
        end
    end

    for x = 0, w - 1 do seed(x); seed((h - 1) * w + x) end
    for y = 1, h - 2 do seed(y * w); seed(y * w + w - 1) end

    while sp > 0 do
        sp = sp - 1
        local i = stack[sp]
        local x = i % w
        if x > 0 and mask[i - 1] == 1 then mask[i - 1] = 2; stack[sp] = i - 1; sp = sp + 1 end
        if x < w - 1 and mask[i + 1] == 1 then mask[i + 1] = 2; stack[sp] = i + 1; sp = sp + 1 end
        if i >= w and mask[i - w] == 1 then mask[i - w] = 2; stack[sp] = i - w; sp = sp + 1 end
        if i < n - w and mask[i + w] == 1 then mask[i + w] = 2; stack[sp] = i + w; sp = sp + 1 end
    end

    local content = 0
    for i = 0, n - 1 do
        if mask[i] == 2 then
            mask[i] = 0
        else
            mask[i] = 1
            content = content + 1
        end
    end
    return content
end

-- Shrinks a region to the bounding box of its content. Returns nil if it is empty.
local function trimRegion(mask, w, x0, y0, x1, y1)
    local min_x, min_y, max_x, max_y = x1, y1, x0 - 1, y0 - 1
    for y = y0, y1 - 1 do
        local base = y * w
        for x = x0, x1 - 1 do
            if mask[base + x] == 1 then
                if x < min_x then min_x = x end
                if x > max_x then max_x = x end
                if y < min_y then min_y = y end
                if y > max_y then max_y = y end
            end
        end
    end
    if max_x < min_x then return nil end
    return min_x, min_y, max_x + 1, max_y + 1
end

-- Finds the content segments along one axis, separated by gutter runs.
-- profile[k] = content count of line k; `line_len` = length of each line.
local function findSegments(profile, count, line_len, max_fill, min_gap)
    local limit = line_len * max_fill
    local segments = {}
    local seg_start = nil
    local gap_len = 0
    for k = 0, count - 1 do
        if profile[k] <= limit then
            gap_len = gap_len + 1
            if seg_start and gap_len == min_gap then
                -- the run is long enough: close the segment where the gap began
                table.insert(segments, { seg_start, k - min_gap + 1 })
                seg_start = nil
            end
        else
            if not seg_start then seg_start = k end
            gap_len = 0
        end
    end
    if seg_start then table.insert(segments, { seg_start, count }) end
    return segments
end

-- Merges segments shorter than `min_len` (specks, a frameless strip of sky, a page-edge line)
-- into the nearest neighbour segment when the gap to it is at most `max_gap`, so they stay part
-- of their panel instead of becoming leaves that the size filter drops. A neighbour whose facing
-- edge is a drawn frame line (>= `frame_fill` of the line is content) is a closed panel: a header
-- or caption next to it stays out.
local function absorbSmall(segs, min_len, max_gap, profile, line_len, frame_fill)
    local function framedEdge(seg, at_start)
        local a, b
        if at_start then a, b = seg[1], math.min(seg[1] + 1, seg[2] - 1)
        else a, b = math.max(seg[2] - 2, seg[1]), seg[2] - 1 end
        local best = 0
        for q = a, b do
            if profile[q] > best then best = profile[q] end
        end
        return best >= frame_fill * line_len
    end
    local changed = true
    while changed and #segs > 1 do
        changed = false
        for i, s in ipairs(segs) do
            if s[2] - s[1] < min_len then
                local best, best_gap = nil, max_gap + 1
                if i > 1 and s[1] - segs[i - 1][2] < best_gap and not framedEdge(segs[i - 1], false) then
                    best, best_gap = i - 1, s[1] - segs[i - 1][2]
                end
                if i < #segs and segs[i + 1][1] - s[2] < best_gap and not framedEdge(segs[i + 1], true) then
                    best = i + 1
                end
                if best then
                    local a, b = math.min(i, best), math.max(i, best)
                    segs[a] = { segs[a][1], segs[b][2] }
                    table.remove(segs, b)
                    changed = true
                    break
                end
            end
        end
    end
    return segs
end

-- Joins neighbouring segments when neither edge facing the gap is a drawn line (both edges'
-- fill < `fill` of the line): blank lines inside a frameless area (white sky, speed lines),
-- not a gutter between two panels.
local function mergeUnframed(segs, profile, line_len, fill)
    if not fill or fill <= 0 or #segs < 2 then return segs end
    local function edgeFill(a, b)
        local best = 0
        for q = a, b do
            if profile[q] > best then best = profile[q] end
        end
        return best / line_len
    end
    local out = { { segs[1][1], segs[1][2] } }
    for i = 2, #segs do
        local s, prev = segs[i], out[#out]
        local fa = edgeFill(math.max(prev[1], prev[2] - 2), prev[2] - 1)
        local fb = edgeFill(s[1], math.min(s[2], s[1] + 2) - 1)
        if math.max(fa, fb) < fill then
            prev[2] = s[2]
        else
            out[#out + 1] = { s[1], s[2] }
        end
    end
    return out
end

-- Joins neighbouring segments of a region when a drawn line along the region's edge (dark pixels
-- in its first or last `lid` lines) covers the whole gap: a frame drawn across it, so both sides
-- are one panel. Between two panels the gap stays empty up to the region's edge (the gutters meet
-- there). Not when:
--   * that edge lies on the page border (`edge_lo`/`edge_hi`: bleed or a scan edge, not a frame)
--   * the gap itself is dark (a black gutter under a black band)
--   * either side of the gap has a drawn line at least `side_fill` of the region long (a frame:
--     the gap is a gutter between two panels)
-- `dark`: 1 for drawn pixels. along_rows: the segments are rows (edge lines are the region's
-- outer columns); else columns.
local function mergeLidded(segs, dark, w, x0, y0, x1, y1, along_rows, lid, edge_lo, edge_hi, side_fill)
    if not lid or lid <= 0 or #segs < 2 then return segs end
    local rw, rh = x1 - x0, y1 - y0
    local across = along_rows and rw or rh  -- length of one gap line
    -- dark pixel at gap line g (segment axis), position t along the line
    local function at(g, t)
        if along_rows then return dark[(y0 + g) * w + x0 + t] == 1 end
        return dark[(y0 + t) * w + x0 + g] == 1
    end
    local function lineCount(g)
        local c = 0
        for t = 0, across - 1 do
            if at(g, t) then c = c + 1 end
        end
        return c
    end
    local function covered(g0, g1)
        local hit_side = false
        for side = 1, 2 do
            if not (side == 1 and edge_lo or side == 2 and edge_hi) then
                local all = true
                for g = g0, g1 - 1 do
                    local hit = false
                    for e = 0, lid - 1 do
                        local t = side == 1 and e or (across - 1 - e)
                        if t >= 0 and t < across and at(g, t) then hit = true break end
                    end
                    if not hit then all = false break end
                end
                if all then hit_side = true break end
            end
        end
        if not hit_side then return false end
        -- the gap itself must be light paper
        local inner, total = 0, 0
        for g = g0, g1 - 1 do
            for t = lid, across - lid - 1 do
                total = total + 1
                if at(g, t) then inner = inner + 1 end
            end
        end
        if total > 0 and inner / total >= 0.1 then return false end
        return true
    end
    local out = { { segs[1][1], segs[1][2] } }
    for i = 2, #segs do
        local s, prev = segs[i], out[#out]
        local join = s[1] > prev[2] and covered(prev[2], s[1])
        if join and side_fill and side_fill > 0 then
            local side = 0
            for g = math.max(prev[1], prev[2] - 3), prev[2] - 1 do side = math.max(side, lineCount(g)) end
            for g = s[1], math.min(s[2], s[1] + 3) - 1 do side = math.max(side, lineCount(g)) end
            if side >= side_fill * across then join = false end
        end
        if join then
            prev[2] = s[2]
        else
            out[#out + 1] = { s[1], s[2] }
        end
    end
    return out
end

-- Row and column content counts of `mask` inside a region
local function projectRegion(mask, w, x0, y0, x1, y1)
    local rw, rh = x1 - x0, y1 - y0
    local rows = ffi.new("int32_t[?]", rh)
    local cols = ffi.new("int32_t[?]", rw)
    for y = y0, y1 - 1 do
        local base = y * w
        local c = 0
        for x = x0, x1 - 1 do
            if mask[base + x] == 1 then
                c = c + 1
                cols[x - x0] = cols[x - x0] + 1
            end
        end
        rows[y - y0] = c
    end
    return rows, cols
end

-- Stage 4: tolerant recursive XY-cut. Appends leaf regions to `leaves`.
-- `mask` is the content mask (gutters and separators are 0).
function GutterPanelDetector:_xyCut(mask, w, h, x0, y0, x1, y1, leaves, depth)
    x0, y0, x1, y1 = trimRegion(mask, w, x0, y0, x1, y1)
    if not x0 then return end
    if depth > 16 then
        table.insert(leaves, { x0, y0, x1, y1, mask })
        return
    end

    local rw, rh = x1 - x0, y1 - y0
    local gap_y = math.max(2, math.floor(h * self.min_gap + 0.5))
    local gap_x = math.max(2, math.floor(w * self.min_gap + 0.5))

    local function recurse(segs, along_rows)
        for _, s in ipairs(segs) do
            if along_rows then
                self:_xyCut(mask, w, h, x0, y0 + s[1], x1, y0 + s[2], leaves, depth + 1)
            else
                self:_xyCut(mask, w, h, x0 + s[1], y0, x0 + s[2], y1, leaves, depth + 1)
            end
        end
    end

    -- Pieces too small to be panels are merged into a neighbour across a narrow gap
    local min_w = math.max(4, math.floor(w * self.min_panel_side + 0.5))
    local min_h = math.max(4, math.floor(h * self.min_panel_side + 0.5))
    local small_gap_y = math.max(gap_y, math.floor(h * self.absorb_gap + 0.5))
    local small_gap_x = math.max(gap_x, math.floor(w * self.absorb_gap + 0.5))
    local function rowSegs(profile, fill)
        return absorbSmall(findSegments(profile, rh, rw, fill, gap_y), min_h, small_gap_y,
            profile, rw, self.absorb_frame)
    end
    local function colSegs(profile, fill)
        return absorbSmall(findSegments(profile, rw, rh, fill, gap_x), min_w, small_gap_x,
            profile, rh, self.absorb_frame)
    end

    -- A frame drawn along the region's edge across a gap joins its two sides (one panel)
    local lid = self.cut_lid or 0
    local lid_dark = self._dark or mask
    -- sides within 2% of the page border are the page edge
    local em_x = math.max(lid, math.floor(w * 0.02 + 0.5))
    local em_y = math.max(lid, math.floor(h * 0.02 + 0.5))
    local function lidRows(list)
        return mergeLidded(list, lid_dark, w, x0, y0, x1, y1, true, lid,
            x0 <= em_x, x1 >= w - em_x, self.cut_lid_side)
    end
    local function lidCols(list)
        return mergeLidded(list, lid_dark, w, x0, y0, x1, y1, false, lid,
            y0 <= em_y, y1 >= h - em_y, self.cut_lid_side)
    end

    -- Rows first (top to bottom), then columns
    local rows, cols = projectRegion(mask, w, x0, y0, x1, y1)
    local segs = lidRows(rowSegs(rows, self.gutter_max_fill))
    if #segs > 1 then recurse(segs, true) return end
    segs = lidCols(colSegs(cols, self.gutter_max_fill))
    if #segs > 1 then recurse(segs, false) return end

    -- The looser cuts below accept only cuts whose pieces are all panel-sized
    local function allAtLeast(list, min_len)
        for _, s in ipairs(list) do
            if s[2] - s[1] < min_len then return false end
        end
        return true
    end

    -- Black gutters on a light page: solid near-black bands crossing the whole region count
    -- as gutter lines (their pixels are content to the flood fill)
    local black = self._black
    if black then
        local brows, bcols = projectRegion(black, w, x0, y0, x1, y1)
        local function zeroBands(band_prof, prof, count, line_len, gap, dim)
            local out = ffi.new("int32_t[?]", count)
            ffi.copy(out, prof, count * 4)
            local need = self.black_fill * line_len
            local bmax = math.max(gap, math.floor(dim * self.black_max + 0.5))
            -- Mean near-black fraction of lines [from, to), or nil if none lie inside the region
            local function sideFill(from, to)
                from, to = math.max(0, from), math.min(count, to)
                if to <= from then return nil end
                local sum = 0
                for q = from, to - 1 do sum = sum + band_prof[q] end
                return sum / ((to - from) * line_len)
            end
            local k = 0
            while k < count do
                if band_prof[k] >= need then
                    local j = k
                    while j < count and band_prof[j] >= need do j = j + 1 end
                    -- A gutter has lighter panels beside it; a dark band inside dark art does not
                    local before, after = sideFill(k - 6, k - 2), sideFill(j + 2, j + 6)
                    local sides_ok = (not before or before < self.black_side)
                        and (not after or after < self.black_side)
                    if j - k >= gap and j - k <= bmax and sides_ok then
                        for q = k, j - 1 do out[q] = 0 end
                    end
                    k = j
                else
                    k = k + 1
                end
            end
            return out
        end
        segs = lidRows(rowSegs(zeroBands(brows, rows, rh, rw, gap_y, h), self.gutter_max_fill))
        if #segs > 1 and allAtLeast(segs, min_h) then recurse(segs, true) return end
        segs = lidCols(colSegs(zeroBands(bcols, cols, rw, rh, gap_x, w), self.gutter_max_fill))
        if #segs > 1 and allAtLeast(segs, min_w) then recurse(segs, false) return end
    end

    -- Slanted gutters (drawn at an angle, common in action pages)
    if (self.slant_max or 0) > 0 and (rw >= 2 * min_w or rh >= 2 * min_h) then
        if self:_slantedCut(mask, w, h, x0, y0, x1, y1, leaves, depth, gap_y, gap_x, min_w, min_h) then
            return
        end
    end

    -- Progressive tolerance: retry with a looser gutter limit (text or art crossing a thin gutter)
    if (self.fill_steps or 0) > 0 and (rw >= 2 * min_w or rh >= 2 * min_h) then
        for k = 2, self.fill_steps + 1 do
            local fill = self.gutter_max_fill * k
            segs = lidRows(mergeUnframed(rowSegs(rows, fill), rows, rw, self.unframed_merge))
            if #segs > 1 and allAtLeast(segs, min_h) then recurse(segs, true) return end
            segs = lidCols(mergeUnframed(colSegs(cols, fill), cols, rh, self.unframed_merge))
            if #segs > 1 and allAtLeast(segs, min_w) then recurse(segs, false) return end
        end
    end

    table.insert(leaves, { x0, y0, x1, y1, mask })
end

-- Tries to cut a region along a slanted gutter (slope up to slant_max): for each slope, the
-- region's row (or column) profile is taken along lines of that slope, and gutter runs are looked
-- for as in the straight cut. A cut is accepted only if all pieces are panel-sized and the lines
-- beside each gutter are drawn (frame lines). Each piece continues as a band: a copy of the mask
-- holding only that piece's pixels. Returns true if it cut.
-- only_straight: try just a straight gutter one line wide (the last resort for a piece, leaf_thin).
function GutterPanelDetector:_slantedCut(mask, w, h, x0, y0, x1, y1, leaves, depth, gap_y, gap_x, min_w, min_h, only_straight)
    local rw, rh = x1 - x0, y1 - y0
    local floor = math.floor

    -- A closed panel has (almost) no gutter inside it: nothing to cut
    if rw > 8 and rh > 8 then
        local content, total = 0, 0
        for y = y0 + 4, y1 - 5 do
            local base = y * w
            for x = x0 + 4, x1 - 5 do
                total = total + 1
                if mask[base + x] == 1 then content = content + 1 end
            end
        end
        if total > 0 and 1 - content / total < self.slant_min_gutter then return false end
    end

    local steps = floor(self.slant_max / self.slant_step + 0.5)
    -- slopes in order of size: -1, 1, -2, 2 ... (x slant_step), from slant_min
    local order = {}
    if only_straight then
        order[1] = 0
    else
        for k = 1, steps do
            if k * self.slant_step >= self.slant_min - 1e-9 then
                order[#order + 1] = -k; order[#order + 1] = k
            end
        end
    end
    local sample = self.slant_sample

    for pass = 1, 2 do
        local horiz = pass == 1
        local length0 = horiz and rw or rh      -- along the gutter
        local length = floor((length0 + sample - 1) / sample) -- pixels counted per line
        local across_n = horiz and rh or rw
        local mid = (length0 - 1) / 2
        local gap = horiz and gap_y or gap_x
        local min_len = horiz and min_h or min_w
        for _, k in ipairs(order) do
            local slope = k * self.slant_step
            -- shift[a] = how far the gutter line has moved across at position a along it
            local shift = ffi.new("int32_t[?]", length0)
            local min_shift, max_shift = math.huge, -math.huge
            for a = 0, length0 - 1 do
                local s = floor(slope * (a - mid) + 0.5)
                shift[a] = s
                if s < min_shift then min_shift = s end
                if s > max_shift then max_shift = s end
            end
            -- profile index = across - shift + off, off makes the smallest index 0;
            -- only every `sample`th pixel along the line is counted
            local off = max_shift
            local count = across_n + max_shift - min_shift
            local prof = ffi.new("int32_t[?]", count)
            if horiz then
                for y = 0, rh - 1 do
                    local base = (y0 + y) * w + x0
                    for x = 0, rw - 1, sample do
                        if mask[base + x] == 1 then
                            local idx = y - shift[x] + off
                            prof[idx] = prof[idx] + 1
                        end
                    end
                end
            else
                for y = 0, rh - 1, sample do
                    local base = (y0 + y) * w + x0
                    local s = shift[y]
                    for x = 0, rw - 1 do
                        if mask[base + x] == 1 then
                            local idx = x - s + off
                            prof[idx] = prof[idx] + 1
                        end
                    end
                end
            end
            -- Normal gutter thickness first, then a one-line gap (thin gutters lose a line to
            -- the slope rounding); the frame test below keeps that safe
            -- (a straight one only one line wide: wider ones were tried by the straight cuts; its
            -- second try allows more art across the gutter, between almost solid frame lines)
            local segs, ok
            for try, gp in ipairs(k == 0 and { 1, 1 } or { gap, 1 }) do
                local art = k == 0 and try == 2
                segs = findSegments(prof, count, length, art and self.leaf_thin_fill or self.slant_fill, gp)
                -- Slivers at the region's edge (bleed, a frame line's ragged end) join their
                -- neighbour; the cut then needs strong frame lines on both sides
                local frame = art and self.leaf_thin_frame or self.slant_frame
                if self.slant_absorb > 0 and #segs > 1 then
                    local n0 = #segs
                    segs = absorbSmall(segs, self.slant_absorb, math.max(gp, gap), prof, length,
                        self.absorb_frame)
                    if #segs ~= n0 then
                        frame = math.max(frame, self.slant_absorb_frame)
                    end
                end
                ok = #segs > 1
                for _, s in ipairs(segs) do
                    if s[2] - s[1] < min_len then ok = false end
                end
                -- A drawn slanted gutter has frame lines along both sides
                if ok then
                    for i = 1, #segs - 1 do
                        local a, b = segs[i], segs[i + 1]
                        local left, right = 0, 0
                        for q = math.max(a[1], a[2] - 3), a[2] - 1 do left = math.max(left, prof[q]) end
                        for q = b[1], math.min(b[2], b[1] + 3) - 1 do right = math.max(right, prof[q]) end
                        if math.min(left, right) < frame * length then ok = false end
                    end
                end
                -- A frame drawn along the region's edge across the gap: one panel (same rules as
                -- mergeLidded: drawn pixels only, not on the page border, light gap, no frame
                -- line along either side)
                local lid = self.cut_lid or 0
                if ok and lid > 0 then
                    local dk = self._dark or mask
                    -- profile of drawn pixels across the slant (every pixel), the profile index of
                    -- the drawn pixels on each edge, and whether each index lies inside the edges
                    local dprof = ffi.new("int32_t[?]", count)
                    local present = { {}, {} }
                    local inner_n, inner_d = ffi.new("int32_t[?]", count), ffi.new("int32_t[?]", count)
                    for y = 0, rh - 1 do
                        local base = (y0 + y) * w + x0
                        for x = 0, rw - 1 do
                            local a = horiz and x or y
                            local idx = (horiz and y or x) - shift[a] + off
                            local d = dk[base + x] == 1
                            if d then
                                dprof[idx] = dprof[idx] + 1
                                if a < lid then present[1][idx] = true end
                                if a >= length0 - lid then present[2][idx] = true end
                            end
                            if a >= lid and a < length0 - lid then
                                inner_n[idx] = inner_n[idx] + 1
                                if d then inner_d[idx] = inner_d[idx] + 1 end
                            end
                        end
                    end
                    local emx = math.max(lid, floor(w * 0.02 + 0.5))
                    local emy = math.max(lid, floor(h * 0.02 + 0.5))
                    local on_edge
                    if horiz then
                        on_edge = { x0 <= emx, x1 >= w - emx }
                    else
                        on_edge = { y0 <= emy, y1 >= h - emy }
                    end
                    for i = 1, #segs - 1 do
                        local a, b = segs[i], segs[i + 1]
                        local g0, g1 = a[2], b[1]
                        local framed = false
                        if (self.cut_lid_side or 0) > 0 then
                            local sd = 0
                            for q = math.max(a[1], g0 - 3), g0 - 1 do sd = math.max(sd, dprof[q]) end
                            for q = g1, math.min(b[2], g1 + 3) - 1 do sd = math.max(sd, dprof[q]) end
                            framed = sd >= self.cut_lid_side * length0
                        end
                        local n_in, d_in = 0, 0
                        for q = g0, g1 - 1 do n_in = n_in + inner_n[q]; d_in = d_in + inner_d[q] end
                        local dark_gap = n_in > 0 and d_in / n_in >= 0.1
                        if not framed and not dark_gap and g1 > g0 then
                            for side = 1, 2 do
                                if not on_edge[side] then
                                    local all = true
                                    for q = g0, g1 - 1 do
                                        if not present[side][q] then all = false break end
                                    end
                                    if all then ok = false end
                                end
                            end
                        end
                    end
                end
                if ok then break end
            end
            if ok then
                for _, s in ipairs(segs) do
                    local band = ffi.new("uint8_t[?]", w * h)
                    for y = 0, rh - 1 do
                        local base = (y0 + y) * w + x0
                        for x = 0, rw - 1 do
                            if mask[base + x] == 1 then
                                local idx
                                if horiz then idx = y - shift[x] + off else idx = x - shift[y] + off end
                                if idx >= s[1] and idx < s[2] then band[base + x] = 1 end
                            end
                        end
                    end
                    self:_xyCut(band, w, h, x0, y0, x1, y1, leaves, depth + 1)
                end
                return true
            end
        end
    end
    return false
end

-- Stage 5: split a leaf into connected components after a small erosion.
-- Returns a list of { x0, y0, x1, y1 } pixel boxes (just the leaf if no split applies).
function GutterPanelDetector:_splitLeaf(mask, w, h, leaf, min_w, min_h)
    local x0, y0, x1, y1 = leaf[1], leaf[2], leaf[3], leaf[4]
    local rw, rh = x1 - x0, y1 - y0
    -- Leaves that cannot hold two panels are not worth labelling
    if rw < min_w * 2 and rh < min_h * 2 then return { leaf } end

    local n = rw * rh
    local e = self.erosion

    -- Separable erosion: a pixel stays content only if its (2e+1)x(2e+1) square is all content
    local tmp = ffi.new("uint8_t[?]", n)
    for y = 0, rh - 1 do
        local src = (y0 + y) * w + x0
        local run = 0
        -- count consecutive content pixels ending at x; keep x - e if run >= 2e+1
        for x = 0, rw - 1 do
            if mask[src + x] == 1 then run = run + 1 else run = 0 end
            if run >= 2 * e + 1 then tmp[y * rw + x - e] = 1 end
        end
    end
    local er = ffi.new("uint8_t[?]", n)
    for x = 0, rw - 1 do
        local run = 0
        for y = 0, rh - 1 do
            if tmp[y * rw + x] == 1 then run = run + 1 else run = 0 end
            if run >= 2 * e + 1 then er[(y - e) * rw + x] = 1 end
        end
    end
    tmp = nil

    -- Label components (4-connected); reuse `er` as the visited marker (1 -> 2)
    local stack = ffi.new("int32_t[?]", n)
    local comps = {}
    for start = 0, n - 1 do
        if er[start] == 1 then
            er[start] = 2
            local sp = 1
            stack[0] = start
            local cx0, cy0, cx1, cy1 = rw, rh, -1, -1
            while sp > 0 do
                sp = sp - 1
                local i = stack[sp]
                local x = i % rw
                local y = (i - x) / rw
                if x < cx0 then cx0 = x end
                if x > cx1 then cx1 = x end
                if y < cy0 then cy0 = y end
                if y > cy1 then cy1 = y end
                if x > 0 and er[i - 1] == 1 then er[i - 1] = 2; stack[sp] = i - 1; sp = sp + 1 end
                if x < rw - 1 and er[i + 1] == 1 then er[i + 1] = 2; stack[sp] = i + 1; sp = sp + 1 end
                if i >= rw and er[i - rw] == 1 then er[i - rw] = 2; stack[sp] = i - rw; sp = sp + 1 end
                if i < n - rw and er[i + rw] == 1 then er[i + rw] = 2; stack[sp] = i + rw; sp = sp + 1 end
            end
            -- Grow back by the eroded amount
            cx0, cy0 = math.max(0, cx0 - e), math.max(0, cy0 - e)
            cx1, cy1 = math.min(rw, cx1 + 1 + e), math.min(rh, cy1 + 1 + e)
            if cx1 - cx0 >= min_w and cy1 - cy0 >= min_h then
                table.insert(comps, { x0 + cx0, y0 + cy0, x0 + cx1, y0 + cy1 })
            end
        end
    end

    if #comps < 2 then return { leaf } end

    -- Merge components whose boxes mostly overlap (parts of the same panel)
    local merged = true
    while merged do
        merged = false
        for i = 1, #comps do
            for j = i + 1, #comps do
                local a, b = comps[i], comps[j]
                local ix = math.min(a[3], b[3]) - math.max(a[1], b[1])
                local iy = math.min(a[4], b[4]) - math.max(a[2], b[2])
                if ix > 0 and iy > 0 then
                    local inter = ix * iy
                    local smaller = math.min((a[3] - a[1]) * (a[4] - a[2]), (b[3] - b[1]) * (b[4] - b[2]))
                    if inter > smaller * self.merge_overlap then
                        comps[i] = { math.min(a[1], b[1]), math.min(a[2], b[2]),
                                     math.max(a[3], b[3]), math.max(a[4], b[4]) }
                        table.remove(comps, j)
                        merged = true
                        break
                    end
                end
            end
            if merged then break end
        end
    end

    -- Pieces whose boxes touch with no gap along most of their shared edge were cut apart by a
    -- separator through art: real panels have a gutter between them, framed on both sides
    self:_mergeTouching(mask, w, h, comps)

    if #comps < 2 then return { leaf } end

    -- A full-length cut along a gutter splits the leaf into panels: each side is a panel, with
    -- any fragments that do not split further merged. Otherwise, pieces that tile the leaf with
    -- straight full-length cuts are real panels even without a drawn frame (e.g. art bleeding
    -- off the page edge). Either way the frame test is skipped.
    local tiled = false
    local cut_boxes = self:_cutAndMerge(comps, leaf, mask, w, true)
    if cut_boxes then
        comps = cut_boxes
        tiled = true
    else
        tiled = self:_tilesWithCuts(comps, leaf, mask, w)
    end

    -- Unframed pieces (art of one panel that broke apart, e.g. a splash page or a panel whose
    -- art bleeds off the page) are not panels. Keep the framed pieces; everything unframed,
    -- plus framed pieces lying mostly inside the unframed area, becomes a single panel.
    local framed, loose = {}, {}
    for _, c in ipairs(comps) do
        if tiled or self:_frameScore(mask, w, c) >= self.frame_min then
            framed[#framed + 1] = c
        else
            loose[#loose + 1] = c
        end
    end
    if #loose > 0 then
        -- Tells the caller that a single-panel result is deliberate (e.g. a splash page)
        self._unframed_merges = (self._unframed_merges or 0) + 1
        local rb = { loose[1][1], loose[1][2], loose[1][3], loose[1][4] }
        for k = 2, #loose do
            local c = loose[k]
            rb = { math.min(rb[1], c[1]), math.min(rb[2], c[2]), math.max(rb[3], c[3]), math.max(rb[4], c[4]) }
        end
        local changed = true
        while changed do
            changed = false
            local keep = {}
            for _, c in ipairs(framed) do
                local ix = math.min(c[3], rb[3]) - math.max(c[1], rb[1])
                local iy = math.min(c[4], rb[4]) - math.max(c[2], rb[2])
                local area = (c[3] - c[1]) * (c[4] - c[2])
                local beside = false
                if not (ix > 0 and iy > 0) and self.loose_edge > 0 then
                    -- Beside the unframed area across a blank run with no drawn line on either
                    -- side (white sky, not a gutter): part of the same panel
                    local axis
                    if c[1] >= rb[3] or c[3] <= rb[1] then axis = 1
                    elseif c[2] >= rb[4] or c[4] <= rb[2] then axis = 2 end
                    if axis then
                        local lo_, hi_ = rb, c
                        if rb[axis] > c[axis] then lo_, hi_ = c, rb end
                        local ext = axis == 1 and (leaf[4] - leaf[2]) or (leaf[3] - leaf[1])
                        beside = self:_unframedBlank(mask, w, leaf, axis, lo_[axis + 2], hi_[axis], ext,
                            self.loose_edge)
                    end
                end
                if beside or (ix > 0 and iy > 0 and (self.frame_absorb_touch or ix * iy > self.frame_absorb * area)) then
                    rb = { math.min(rb[1], c[1]), math.min(rb[2], c[2]), math.max(rb[3], c[3]), math.max(rb[4], c[4]) }
                    changed = true
                else
                    keep[#keep + 1] = c
                end
            end
            framed = keep
        end
        framed[#framed + 1] = rb
        comps = framed
    end

    if #comps < 2 then return { leaf } end
    self:_growBoxes(mask, w, h, comps, leaf)
    return comps
end

-- Merges (in place) pieces whose boxes touch exactly (no gap, no overlap) along at least
-- touch_share of the shorter shared edge, unless the lines just beside that edge are drawn
-- frames on both sides (at least touch_frame full): then it is a real gutter.
function GutterPanelDetector:_mergeTouching(mask, w, h, comps)
    local function lineFill(vertical, pos, lo, hi)
        if hi <= lo then return 0 end
        local n = 0
        if vertical then
            for y = lo, hi - 1 do
                if mask[y * w + pos] == 1 then n = n + 1 end
            end
        else
            local base = pos * w
            for x = lo, hi - 1 do
                if mask[base + x] == 1 then n = n + 1 end
            end
        end
        return n / (hi - lo)
    end
    -- Highest fill of lines [from, to] (clamped to 0..limit-1)
    local function bestFill(vertical, from, to, limit, lo, hi)
        local best = 0
        for pos = math.max(0, from), math.min(limit - 1, to) do
            best = math.max(best, lineFill(vertical, pos, lo, hi))
        end
        return best
    end
    local merged = true
    while merged do
        merged = false
        for i = 1, #comps do
            for j = i + 1, #comps do
                local a, b = comps[i], comps[j]
                local ox = math.min(a[3], b[3]) - math.max(a[1], b[1])
                local oy = math.min(a[4], b[4]) - math.max(a[2], b[2])
                local wmin = math.min(a[3] - a[1], b[3] - b[1])
                local hmin = math.min(a[4] - a[2], b[4] - b[2])
                local stacked = oy == 0 and ox >= self.touch_share * wmin
                local beside = ox == 0 and oy >= self.touch_share * hmin
                if stacked or beside then
                    local fl, fr
                    if beside then
                        local lo, hi = math.max(a[2], b[2]), math.min(a[4], b[4])
                        local edge = a[1] < b[1] and a[3] or b[3]
                        fl = bestFill(true, edge - 4, edge - 2, w, lo, hi)
                        fr = bestFill(true, edge + 1, edge + 3, w, lo, hi)
                    else
                        local lo, hi = math.max(a[1], b[1]), math.min(a[3], b[3])
                        local edge = a[2] < b[2] and a[4] or b[4]
                        fl = bestFill(false, edge - 4, edge - 2, h, lo, hi)
                        fr = bestFill(false, edge + 1, edge + 3, h, lo, hi)
                    end
                    if math.min(fl, fr) < self.touch_frame then
                        comps[i] = { math.min(a[1], b[1]), math.min(a[2], b[2]),
                                     math.max(a[3], b[3]), math.max(a[4], b[4]) }
                        table.remove(comps, j)
                        merged = true
                        break
                    end
                end
            end
            if merged then break end
        end
    end
end

-- Between `first_end` and `second_start` (a cut across x when axis == 1, across y when axis == 2):
-- finds the blank run of `region` (lines at most cut_gap_fill full) around the emptiest line and
-- returns the fill of the lines just outside it on each side, as fractions of `ext`, or nil when
-- no line between the two sides is that empty.
function GutterPanelDetector:_gutterEdges(mask, w, region, axis, first_end, second_start, ext)
    local rx0, ry0, rx1, ry1 = region[1], region[2], region[3], region[4]
    local a_lo, a_hi = axis == 1 and rx0 or ry0, axis == 1 and rx1 or ry1  -- across the cut
    local b_lo, b_hi = axis == 1 and ry0 or rx0, axis == 1 and ry1 or rx1  -- along it
    local n = a_hi - a_lo
    if n <= 0 or ext <= 0 then return nil end
    local prof = ffi.new("int32_t[?]", n)
    for c = a_lo, a_hi - 1 do
        local cnt = 0
        for t = b_lo, b_hi - 1 do
            local idx = axis == 1 and (t * w + c) or (c * w + t)
            if mask[idx] == 1 then cnt = cnt + 1 end
        end
        prof[c - a_lo] = cnt
    end
    local lo, hi = math.min(first_end, second_start), math.max(first_end, second_start)
    local s0 = math.max(0, lo - 1 - a_lo)
    local s1 = math.min(n - 1, hi - a_lo)
    if s1 < s0 then return nil end
    local j = s0
    for q = s0 + 1, s1 do
        if prof[q] < prof[j] then j = q end
    end
    local lim = self.cut_gap_fill * ext
    if prof[j] > lim then return nil end
    local ja, jb = j, j  -- the whole near-empty run (the gutter), then its two edges
    while ja > 0 and prof[ja - 1] <= lim do ja = ja - 1 end
    while jb + 1 < n and prof[jb + 1] <= lim do jb = jb + 1 end
    local f_lo, f_hi = 0, 0
    for q = math.max(0, ja - 3), ja - 1 do
        if prof[q] > f_lo then f_lo = prof[q] end
    end
    for q = jb + 1, math.min(n - 1, jb + 3) do
        if prof[q] > f_hi then f_hi = prof[q] end
    end
    return f_lo / ext, f_hi / ext
end

-- True if the cut between the two sides runs through a blank run with no drawn line `edge` full
-- on either side: white space inside one frameless panel, not a gutter.
function GutterPanelDetector:_unframedBlank(mask, w, region, axis, first_end, second_start, ext, edge)
    local f_lo, f_hi = self:_gutterEdges(mask, w, region, axis, first_end, second_start, ext)
    return f_lo ~= nil and math.max(f_lo, f_hi) < edge
end

-- True if some line between the two sides (from just before the gap to its end, inside
-- `region`) is at most cut_gap_fill full: the cut follows a gutter. Lines may tilt slightly
-- (cut_gap_slope) so a tilted gutter is still found.
function GutterPanelDetector:_cutFollowsGutter(mask, w, region, axis, first_end, second_start, ext)
    local rx0, ry0, rx1, ry1 = region[1], region[2], region[3], region[4]
    local lo, hi = math.min(first_end, second_start), math.max(first_end, second_start)
    local a_lo, a_hi = axis == 1 and rx0 or ry0, axis == 1 and rx1 or ry1  -- across the cut
    local b_lo, b_hi = axis == 1 and ry0 or rx0, axis == 1 and ry1 or rx1  -- along it
    local from = math.max(lo - 1, a_lo)
    local to = math.min(hi, a_hi - 1)
    local mid = (b_hi - b_lo - 1) / 2
    local steps = math.floor(self.cut_gap_slope / 0.005 + 0.5)
    local floor = math.floor
    local best = math.huge
    for k = -steps, steps do
        local slope = k * 0.005
        for line = from, to do
            local fill = 0
            for t = b_lo, b_hi - 1 do
                local c = line + floor(slope * (t - b_lo - mid) + 0.5)
                if c >= a_lo and c < a_hi then
                    local idx = axis == 1 and (t * w + c) or (c * w + t)
                    if mask[idx] == 1 then fill = fill + 1 end
                end
            end
            if fill < best then best = fill end
        end
    end
    return best <= self.cut_gap_fill * ext
end

-- True if the blank run between the two sides has drawn lines at least cut_nested_frame full
-- along both of its sides: panel borders.
function GutterPanelDetector:_gutterFramed(mask, w, region, axis, first_end, second_start, ext)
    local f_lo, f_hi = self:_gutterEdges(mask, w, region, axis, first_end, second_start, ext)
    return f_lo ~= nil and math.min(f_lo, f_hi) >= self.cut_nested_frame
end

-- Like _tilesWithCuts, but a group of boxes with no further cut becomes one box (fragments of
-- one panel). The first cut (`top`) must also follow a gutter: some line between its two sides
-- is at most cut_gap_fill full in `mask`. Returns the list of boxes, or nil if there is no first cut.
function GutterPanelDetector:_cutAndMerge(comps, region, mask, w, top)
    if #comps == 1 then
        local c = comps[1]
        return { { c[1], c[2], c[3], c[4] } }
    end
    local function union(group)
        local u = { math.huge, math.huge, -math.huge, -math.huge }
        for _, c in ipairs(group) do
            u[1] = math.min(u[1], c[1]); u[2] = math.min(u[2], c[2])
            u[3] = math.max(u[3], c[3]); u[4] = math.max(u[4], c[4])
        end
        return u
    end
    local rx0, ry0, rx1, ry1 = region[1], region[2], region[3], region[4]
    for axis = 1, 2 do
        local a0, b0 = axis, 3 - axis
        local a1, b1 = a0 + 2, b0 + 2
        local sorted = {}
        for i, c in ipairs(comps) do sorted[i] = c end
        table.sort(sorted, function(p, q) return p[a0] < q[a0] end)
        local ext = region[b1] - region[b0]
        for k = 1, #sorted - 1 do
            local first, second = {}, {}
            local first_end, second_start = -math.huge, math.huge
            for i, c in ipairs(sorted) do
                if i <= k then
                    first[#first + 1] = c
                    first_end = math.max(first_end, c[a1])
                else
                    second[#second + 1] = c
                    second_start = math.min(second_start, c[a0])
                end
            end
            local ok = first_end <= second_start + self.cut_tolerance
            local framed_cut = false
            if ok then
                local function spans(group)
                    local lo, hi = math.huge, -math.huge
                    for _, c in ipairs(group) do
                        lo = math.min(lo, c[b0]); hi = math.max(hi, c[b1])
                    end
                    return hi - lo >= self.cut_span * ext
                end
                ok = spans(first) and spans(second)
                -- Nested: a narrower piece is still a panel when the cut is a clean gutter with
                -- drawn frame lines along both sides
                if not ok and not top and (self.cut_nested_frame or 0) > 0 then
                    ok = self:_gutterFramed(mask, w, region, axis, first_end, second_start, ext)
                    framed_cut = ok
                elseif ok and not top and (self.cut_nested_edge or 0) > 0 then
                    -- A blank run with no drawn line on either side is white space inside one
                    -- frameless panel (sky, speed lines), not a gutter between two panels
                    local f_lo, f_hi = self:_gutterEdges(mask, w, region, axis, first_end, second_start, ext)
                    if f_lo and math.max(f_lo, f_hi) < self.cut_nested_edge then ok = false end
                elseif ok and top and self.cut_top_edge > 0 then
                    -- A first cut through a blank run with no drawn line on either side
                    if self:_unframedBlank(mask, w, region, axis, first_end, second_start, ext,
                            self.cut_top_edge) then
                        ok = false
                    end
                end
            end
            if ok and top then
                ok = self:_cutFollowsGutter(mask, w, region, axis, first_end, second_start, ext)
            end
            if ok then
                local cut = math.floor((first_end + second_start) / 2)
                local r1 = { rx0, ry0, rx1, ry1 }
                local r2 = { rx0, ry0, rx1, ry1 }
                r1[a1] = cut
                r2[a0] = cut
                local out = {}
                for _, part in ipairs({ { first, r1 }, { second, r2 } }) do
                    local sub = self:_cutAndMerge(part[1], part[2], mask, w, false)
                    if not sub then sub = { union(part[1]) } end
                    if framed_cut and #sub == 1 then
                        -- the frame lines run across the whole region: so does the panel
                        local b, rg = sub[1], part[2]
                        b[b0] = math.min(b[b0], rg[b0]); b[b1] = math.max(b[b1], rg[b1])
                    end
                    for _, b in ipairs(sub) do out[#out + 1] = b end
                end
                return out
            end
        end
    end
    return nil
end

-- True if the boxes can be split recursively by straight cuts crossing the whole region, with
-- each side of every cut spanning at least `cut_span` of the region across the cut. With `mask`
-- (the first call), the first cut must follow a gutter and may not run through white space
-- (cut_top_edge): pieces that only came apart in the erosion are not two panels.
function GutterPanelDetector:_tilesWithCuts(comps, region, mask, w)
    if #comps == 1 then return true end
    -- axis 1 = cut across x (left | right), axis 2 = cut across y (top | bottom)
    for axis = 1, 2 do
        local a0, b0 = axis, 3 - axis          -- start index along / across the cut
        local a1, b1 = a0 + 2, b0 + 2          -- matching end index
        local sorted = {}
        for i, c in ipairs(comps) do sorted[i] = c end
        table.sort(sorted, function(p, q) return p[a0] < q[a0] end)
        local ext = region[b1] - region[b0]
        for k = 1, #sorted - 1 do
            local first, second = {}, {}
            local first_end, second_start = -math.huge, math.huge
            for i, c in ipairs(sorted) do
                if i <= k then
                    first[#first + 1] = c
                    first_end = math.max(first_end, c[a1])
                else
                    second[#second + 1] = c
                    second_start = math.min(second_start, c[a0])
                end
            end
            if first_end <= second_start + self.cut_tolerance then
                local function spans(group)
                    local lo, hi = math.huge, -math.huge
                    for _, c in ipairs(group) do
                        lo = math.min(lo, c[b0]); hi = math.max(hi, c[b1])
                    end
                    return hi - lo >= self.cut_span * ext
                end
                local ok = spans(first) and spans(second)
                if ok and mask then
                    ok = self:_cutFollowsGutter(mask, w, region, axis, first_end, second_start, ext)
                    if ok and self.cut_top_edge > 0 then
                        ok = not self:_unframedBlank(mask, w, region, axis, first_end, second_start,
                            ext, self.cut_top_edge)
                    end
                end
                if ok then
                    local cut = math.floor((first_end + second_start) / 2)
                    local r1 = { region[1], region[2], region[3], region[4] }
                    local r2 = { region[1], region[2], region[3], region[4] }
                    r1[a1] = cut
                    r2[a0] = cut
                    if self:_tilesWithCuts(first, r1) and self:_tilesWithCuts(second, r2) then
                        return true
                    end
                end
            end
        end
    end
    return false
end

-- Grows each panel-sized box (in place) over content that broke off as fragments too small to
-- keep, e.g. a speech bubble touching an unframed page edge. Walks line by line toward the
-- leaf edge, steps over blank runs shorter than a gutter (min_gap), never overlaps another
-- box. The new edge is the last line that had content.
function GutterPanelDetector:_growBoxes(mask, w, h, comps, leaf)
    local lx0, ly0, lx1, ly1 = leaf[1], leaf[2], leaf[3], leaf[4]
    local gap = math.max(2, math.floor(math.min(w, h) * self.min_gap + 0.5))
    local min_area = self.min_panel_area * w * h
    local min_px = 2

    local function clear(k, x0, y0, x1, y1)
        for j, o in ipairs(comps) do
            if j ~= k and math.min(x1, o[3]) > math.max(x0, o[1]) and math.min(y1, o[4]) > math.max(y0, o[2]) then
                return false
            end
        end
        return true
    end
    local function rowCount(y, x0, x1)
        local n, base = 0, y * w
        for x = x0, x1 - 1 do
            if mask[base + x] == 1 then n = n + 1 end
        end
        return n
    end
    local function colCount(x, y0, y1)
        local n = 0
        for y = y0, y1 - 1 do
            if mask[y * w + x] == 1 then n = n + 1 end
        end
        return n
    end

    for k, c in ipairs(comps) do
        if (c[3] - c[1]) * (c[4] - c[2]) >= min_area then
            -- side: 1 = bottom, 2 = top, 3 = left, 4 = right
            for _, side in ipairs({ 1, 2, 3, 4 }) do
                local x0, y0, x1, y1 = c[1], c[2], c[3], c[4]
                local blank, best = 0, nil
                local step = 0
                while true do
                    step = step + 1
                    local nx0, ny0, nx1, ny1, count = x0, y0, x1, y1, 0
                    if side == 1 then
                        local pos = y1 - 1 + step
                        if pos >= ly1 then break end
                        ny1 = pos + 1
                        if not clear(k, nx0, ny0, nx1, ny1) then break end
                        count = rowCount(pos, x0, x1)
                    elseif side == 2 then
                        local pos = y0 - step
                        if pos < ly0 then break end
                        ny0 = pos
                        if not clear(k, nx0, ny0, nx1, ny1) then break end
                        count = rowCount(pos, x0, x1)
                    elseif side == 3 then
                        local pos = x0 - step
                        if pos < lx0 then break end
                        nx0 = pos
                        if not clear(k, nx0, ny0, nx1, ny1) then break end
                        count = colCount(pos, y0, y1)
                    else
                        local pos = x1 - 1 + step
                        if pos >= lx1 then break end
                        nx1 = pos + 1
                        if not clear(k, nx0, ny0, nx1, ny1) then break end
                        count = colCount(pos, y0, y1)
                    end
                    if count >= min_px then
                        blank, best = 0, { nx0, ny0, nx1, ny1 }
                    else
                        blank = blank + 1
                        if blank >= gap then break end
                    end
                end
                if best then
                    c[1], c[2], c[3], c[4] = best[1], best[2], best[3], best[4]
                end
            end
        end
    end
end

-- How much of a box's outline is drawn: for each side, the fraction of positions where the
-- 2-pixel band along that edge holds content; returns the mean over the four sides.
-- A panel frame scores close to 1, a loose piece of art much lower.
function GutterPanelDetector:_frameScore(mask, w, box)
    local x0, y0, x1, y1 = box[1], box[2], box[3], box[4]
    local band = 2
    local function rowSide(ya, yb)
        local hit = 0
        for x = x0, x1 - 1 do
            for y = ya, yb - 1 do
                if mask[y * w + x] == 1 then hit = hit + 1 break end
            end
        end
        return hit / math.max(1, x1 - x0)
    end
    local function colSide(xa, xb)
        local hit = 0
        for y = y0, y1 - 1 do
            local row = y * w
            for x = xa, xb - 1 do
                if mask[row + x] == 1 then hit = hit + 1 break end
            end
        end
        return hit / math.max(1, y1 - y0)
    end
    local top = rowSide(y0, math.min(y1, y0 + band))
    local bottom = rowSide(math.max(y0, y1 - band), y1)
    local left = colSide(x0, math.min(x1, x0 + band))
    local right = colSide(math.max(x0, x1 - band), x1)
    return (top + bottom + left + right) / 4
end

--- Detects the panels on `pageno`.
-- Returns boxes (list of normalised { x, y, w, h }) and a debug-info table,
-- or nil and an error message.
-- Scan tilt in degrees, from `edge` (1 = panel-frame-like pixel): the angle whose tilted row
-- and column projections are the most peaked. Positive = horizontal lines go down to the right.
function GutterPanelDetector:_estimateSkew(edge, w, h)
    local xs, ys, count = {}, {}, 0
    local cx, cy = w / 2, h / 2
    for y = 0, h - 1 do
        local base = y * w
        for x = 0, w - 1 do
            if edge[base + x] == 1 then
                count = count + 1
                xs[count] = x - cx
                ys[count] = y - cy
            end
        end
    end
    if count < 100 then return 0 end
    local floor, tan, rad = math.floor, math.tan, math.rad
    local steps = math.floor(self.skew_max / self.skew_step + 0.5)
    local size = h + w + 8
    local rows = ffi.new("int32_t[?]", size)
    local cols = ffi.new("int32_t[?]", size)
    -- Rows (horizontal lines) and columns (vertical lines) are also scored on their own: a tilted
    -- scan turns both alike, while panels drawn at an angle tilt only some lines
    local best, best_angle = -1, 0
    local best_r, angle_r, best_c, angle_c = -1, 0, -1, 0
    for k = -steps, steps do
        local angle = k * self.skew_step
        local t = tan(rad(angle))
        ffi.fill(rows, size * 4)
        ffi.fill(cols, size * 4)
        local off = floor(size / 2)
        for i = 1, count do
            local x, y = xs[i], ys[i]
            local r = floor(y - x * t + 0.5) + off
            local c = floor(x + y * t + 0.5) + off
            rows[r] = rows[r] + 1
            cols[c] = cols[c] + 1
        end
        local score_r, score_c = 0, 0
        for i = 0, size - 1 do
            local a, b = rows[i], cols[i]
            score_r = score_r + a * a
            score_c = score_c + b * b
        end
        if score_r > best_r then best_r, angle_r = score_r, angle end
        if score_c > best_c then best_c, angle_c = score_c, angle end
        if score_r + score_c > best then best, best_angle = score_r + score_c, angle end
    end
    self._skew_rows, self._skew_cols = angle_r, angle_c
    if math.abs(angle_r - angle_c) > self.skew_agree then return 0 end
    return best_angle
end

-- Rotates the raster by -deg around its centre (undoing a tilt of deg), nearest neighbour.
-- Pixels from outside the page get the background colour.
local function rotateRaster(raster, deg, fill_r, fill_g, fill_b)
    local w, h = raster.w, raster.h
    local n = w * h
    local R, G, B = raster.r, raster.g, raster.b
    local nr, ng, nb = ffi.new("uint8_t[?]", n), ffi.new("uint8_t[?]", n), ffi.new("uint8_t[?]", n)
    local t = math.rad(deg)
    local ct, st = math.cos(t), math.sin(t)
    local cx, cy = (w - 1) / 2, (h - 1) / 2
    local floor = math.floor
    for y = 0, h - 1 do
        local dy = y - cy
        local base = y * w
        for x = 0, w - 1 do
            local dx = x - cx
            local sx = floor(cx + dx * ct - dy * st + 0.5)
            local sy = floor(cy + dx * st + dy * ct + 0.5)
            local i = base + x
            if sx >= 0 and sx < w and sy >= 0 and sy < h then
                local j = sy * w + sx
                nr[i], ng[i], nb[i] = R[j], G[j], B[j]
            else
                nr[i], ng[i], nb[i] = fill_r, fill_g, fill_b
            end
        end
    end
    raster.r, raster.g, raster.b = nr, ng, nb
end

-- Box { x0, y0, x1, y1 } in the straightened image -> its bounding box in the original image
local function unrotateBox(b, deg, w, h)
    local t = math.rad(deg)
    local ct, st = math.cos(t), math.sin(t)
    local cx, cy = (w - 1) / 2, (h - 1) / 2
    local min_x, min_y, max_x, max_y = math.huge, math.huge, -math.huge, -math.huge
    for _, p in ipairs({ { b[1], b[2] }, { b[3], b[2] }, { b[1], b[4] }, { b[3], b[4] } }) do
        local dx, dy = p[1] - cx, p[2] - cy
        local x = cx + dx * ct - dy * st
        local y = cy + dx * st + dy * ct
        min_x, max_x = math.min(min_x, x), math.max(max_x, x)
        min_y, max_y = math.min(min_y, y), math.max(max_y, y)
    end
    return { math.max(0, min_x), math.max(0, min_y), math.min(w, max_x), math.min(h, max_y) }
end

-- Measures the scan tilt from the edges of the gutter area (panel frames) and straightens the
-- raster when it is tilted enough. Returns the tilt applied (0 = none).
function GutterPanelDetector:_deskew(raster, bg_r, bg_g, bg_b, tol, second)
    local w, h = raster.w, raster.h
    local m = self:_backgroundMask(raster, bg_r, bg_g, bg_b, tol, second)
    self:_floodGutter(m, w, h) -- now 1 = content, 0 = reached gutter
    local edge = ffi.new("uint8_t[?]", w * h)
    for y = 1, h - 2 do
        local base = y * w
        for x = 1, w - 2 do
            local i = base + x
            if m[i] == 1 and (m[i - 1] == 0 or m[i + 1] == 0 or m[i - w] == 0 or m[i + w] == 0) then
                edge[i] = 1
            end
        end
    end
    m = nil
    local skew = self:_estimateSkew(edge, w, h)
    if math.abs(skew) < self.skew_min then return 0 end
    rotateRaster(raster, skew, bg_r, bg_g, bg_b)
    return skew
end

function GutterPanelDetector:detect(document, pageno)
    local info = { timings = {} }
    local t = now_ms()
    local t_start = t
    local function lap(name)
        local t2 = now_ms()
        info.timings[name] = t2 - t
        t = t2
    end

    local dump_path = self.dump_dir and string.format("%s/debug_page_%d.png", self.dump_dir, pageno) or nil
    local raster = PageRaster.fromDocument(document, pageno, self.max_dim, dump_path)
    if not raster then return nil, "could not render the page" end
    local w, h = raster.w, raster.h
    info.width, info.height = w, h
    info.is_colour = raster.is_colour
    info.source = raster.source
    lap("render")

    local crop_t, crop_b, crop_l, crop_r = self:_scanBorder(raster)
    local bg_r, bg_g, bg_b, trusted, fraction, tol, second =
        self:_estimateBackground(raster, crop_t, crop_b, crop_l, crop_r)
    local thin_bands = nil
    if crop_t + crop_b + crop_l + crop_r > 0 then
        thin_bands = saveThinBands(raster, self.scan_thin_restore, crop_t, crop_b, crop_l, crop_r)
        paintBands(raster, crop_t, crop_b, crop_l, crop_r, bg_r, bg_g, bg_b)
    end
    info.scan_crop = string.format("%d,%d,%d,%d", crop_t, crop_b, crop_l, crop_r)
    info.bg = string.format("#%02X%02X%02X", bg_r, bg_g, bg_b)
    if second then
        info.bg = info.bg .. string.format("+#%02X%02X%02X", second[1], second[2], second[3])
    end
    info.tolerance = tol
    info.border_trusted = trusted
    info.border_fraction = fraction
    info.inverted = (0.299 * bg_r + 0.587 * bg_g + 0.114 * bg_b) < 128
    -- Tilted scans: straighten the raster; boxes are mapped back at the end
    local skew = self.deskew and self:_deskew(raster, bg_r, bg_g, bg_b, tol, second) or 0
    info.skew = skew
    if thin_bands and skew == 0 then
        -- The page was not rotated: put thin bands back, so a frame line at the page edge still
        -- closes its panel against the flood fill (the background and tilt estimates used the crop)
        restoreBands(raster, thin_bands)
        info.thin_bands_restored = true
    end
    thin_bands = nil
    local mask = self:_backgroundMask(raster, bg_r, bg_g, bg_b, tol, second)
    -- Copy of the background mask (taken before the flood fill changes `mask`) and the
    -- dark mask (1 = brightness far from the background: border-like, e.g. black on white)
    local n = w * h
    local bg = ffi.new("uint8_t[?]", n)
    local dark = ffi.new("uint8_t[?]", n)
    local R, G, B = raster.r, raster.g, raster.b
    local bg_luma = (bg_r * 77 + bg_g * 150 + bg_b * 29) / 256
    local dark_dist = self.dark_distance
    -- Near-black pixels, for black gutters on a light page (stage 4)
    local black = (self.black_gutters and bg_luma >= 128) and ffi.new("uint8_t[?]", n) or nil
    local black_luma = self.black_luma
    for i = 0, n - 1 do
        if mask[i] == 1 then
            bg[i] = 1
        else
            local luma = (R[i] * 77 + G[i] * 150 + B[i] * 29) / 256
            if math.abs(luma - bg_luma) >= dark_dist then dark[i] = 1 end
            if black and luma < black_luma then black[i] = 1 end
        end
    end
    raster:free()
    lap("background")

    info.content_pixels = self:_floodGutter(mask, w, h)
    lap("flood")

    -- Stage 3: separators cut panels apart where art crosses a gutter
    local sep, sep_debug = GutterSeparators.find(bg, dark, mask, w, h, {
        gap_max = self.gap_max,
        reach = self.gap_reach,
        slope = self.chain_slope,
        min_run = self.min_run,
        min_chain = self.min_chain,
        bridge_max = self.bridge_max,
        cross_margin = self.cross_margin,
        cross_hole = self.cross_hole,
        ext_max = self.ext_max,
        long_chain = self.long_chain,
        anchor_margin = self.anchor_margin,
    })
    for i = 0, n - 1 do
        if sep[i] == 1 then mask[i] = 0 end
    end
    bg, sep = nil, nil
    -- Normalised segments for the debug overlay
    local function normalise(list)
        local out = {}
        for _, s in ipairs(list) do
            table.insert(out, { s[1] / w, s[2] / h, s[3] / w, s[4] / h })
        end
        return out
    end
    info.separator_chains = normalise(sep_debug.chains)
    info.separator_bridges = normalise(sep_debug.bridges)
    lap("separators")

    local leaves = {}
    self._black = black
    self._dark = dark  -- drawn pixels: only a drawn line across a gap counts as a lid (cut_lid)
    self:_xyCut(mask, w, h, 0, 0, w, h, leaves, 0)
    info.leaves = #leaves
    lap("xycut")

    local min_w = math.max(4, math.floor(w * self.min_panel_side))
    local min_h = math.max(4, math.floor(h * self.min_panel_side))
    local gap_y = math.max(2, math.floor(h * self.min_gap + 0.5))
    local gap_x = math.max(2, math.floor(w * self.min_gap + 0.5))
    local pixel_boxes = {}
    self._unframed_merges = 0
    for _, leaf in ipairs(leaves) do
        -- leaf[5]: the mask the leaf was found in (a band of it after a slanted cut)
        local lmask = leaf[5] or mask
        local parts = self:_splitLeaf(lmask, w, h, leaf, min_w, min_h)
        for _, part in ipairs(parts) do
            -- A straight gutter only one line wide with frame lines along both sides still splits
            -- a piece (uses _dark and _black, so they are cleared after this loop)
            local sub = {}
            if self.leaf_thin and self:_slantedCut(lmask, w, h, part[1], part[2], part[3], part[4],
                    sub, 0, gap_y, gap_x, min_w, min_h, true) then
                for _, l2 in ipairs(sub) do
                    for _, box in ipairs(self:_splitLeaf(l2[5] or lmask, w, h, l2, min_w, min_h)) do
                        table.insert(pixel_boxes, box)
                    end
                end
            else
                table.insert(pixel_boxes, part)
            end
        end
    end
    self._black, black = nil, nil
    self._dark, dark = nil, nil
    info.unframed_merges = self._unframed_merges
    lap("split")

    -- Stage 5: size filter and normalisation
    local boxes = {}
    for _, b in ipairs(pixel_boxes) do
        local nx, ny = b[1] / w, b[2] / h
        local nw, nh = (b[3] - b[1]) / w, (b[4] - b[2]) / h
        if nw >= self.min_panel_side and nh >= self.min_panel_side and nw * nh >= self.min_panel_area then
            if skew ~= 0 then
                local u = unrotateBox(b, skew, w, h)
                nx, ny, nw, nh = u[1] / w, u[2] / h, (u[3] - u[1]) / w, (u[4] - u[2]) / h
            end
            table.insert(boxes, { x = nx, y = ny, w = nw, h = nh })
        end
    end
    info.raw_boxes = #pixel_boxes
    info.panels = #boxes
    info.total_ms = now_ms() - t_start

    logger.info(string.format(
        "GutterPanelDetector: page %d %dx%d %s (%s) bg=%s tol=%d trusted=%s (%.0f%%) inverted=%s scan_crop=%s skew=%.1f (rows %.1f cols %.1f) leaves=%d boxes=%d->%d",
        pageno, w, h, info.is_colour and "colour" or "gray", info.source, info.bg, tol, tostring(trusted),
        fraction * 100, tostring(info.inverted), info.scan_crop, skew, self._skew_rows or 0, self._skew_cols or 0, #leaves, #pixel_boxes, #boxes))
    logger.info(string.format(
        "GutterPanelDetector: timings render=%.0fms background=%.0fms flood=%.0fms separators=%.0fms xycut=%.0fms split=%.0fms total=%.0fms",
        info.timings.render, info.timings.background, info.timings.flood, info.timings.separators,
        info.timings.xycut, info.timings.split, info.total_ms))
    logger.info(string.format("GutterPanelDetector: separators chains=%d bridges=%d",
        #info.separator_chains, #info.separator_bridges))

    return boxes, info
end

return GutterPanelDetector
