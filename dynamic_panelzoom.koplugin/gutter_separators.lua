--[[
GutterSeparators: finds gutters inside groups of panels and the places where art crosses them.

Used by GutterPanelDetector after the background flood fill. The flood fill only treats
background connected to the page edge as gutter, and panels joined by art (a bowl breaking
out of its panel, lettering crossing a gutter) stay one piece. This module draws thin
"separator" lines that cut those joins.

  1. Local gutter marks: a short run of background pixels with a dark pixel (a panel border)
     right before and right after it. Done per column for horizontal gutters (H) and per
     row for vertical gutters (V).
  2. Long runs only: marks must form runs along the gutter direction (holes of up to
     2 px are closed first). Text inside balloons makes short runs and is dropped.
  3. Straight chains: 8-connected pieces that are long and thin, allowing a small tilt
     (panel borders are often not perfectly level).
  4. Bridges: two chains of the same orientation whose ends line up are joined across the
     gap (the art crossing the gutter), unless a gutter of the other orientation passes
     straight through the gap (that means a different panel sits in between).
  5. Short end extensions: a chain's loose end continues a few pixels (ext_max) to reach the
     page margin or another gutter, closing small leaks left by soft rendering.

Tuned offline on colour manga pages with a desktop copy of this algorithm.
All masks are FFI uint8 arrays indexed y * w + x.
]]

local ffi = require("ffi")

local GutterSeparators = {}

-- Marks background runs of length 1..gap_max that have a dark pixel within `reach`
-- before and after them, along one axis.
-- len/count: run axis length and number of lines; sa/sc: index stride along a line / between lines.
local function markGutters(bg, dark, out, len, count, sa, sc, gap_max, reach)
    for j = 0, count - 1 do
        local base = j * sc
        local k = 0
        while k < len do
            if bg[base + k * sa] == 1 then
                local s = k
                while k < len and bg[base + k * sa] == 1 do k = k + 1 end
                local e = k
                if e - s <= gap_max and s > 0 and e < len then
                    local before, after = false, false
                    for q = math.max(0, s - reach), s - 1 do
                        if dark[base + q * sa] == 1 then before = true break end
                    end
                    if before then
                        for q = e, math.min(len - 1, e + reach - 1) do
                            if dark[base + q * sa] == 1 then after = true break end
                        end
                    end
                    if before and after then
                        for q = s, e - 1 do out[base + q * sa] = 1 end
                    end
                end
            else
                k = k + 1
            end
        end
    end
end

-- Keeps only marks that belong to runs of at least `min_run` along the gutter direction,
-- after closing holes of up to `close` pixels. Same stride convention as markGutters.
local function longRuns(mask, out, len, count, sa, sc, min_run, close)
    for j = 0, count - 1 do
        local base = j * sc
        local k = 0
        local run_start, last_on = -1, -1000
        local function flush()
            if run_start >= 0 and last_on - run_start + 1 >= min_run then
                for q = run_start, last_on do out[base + q * sa] = 1 end
            end
        end
        while k < len do
            if mask[base + k * sa] == 1 then
                if run_start < 0 then
                    run_start = k
                elseif k - last_on - 1 > close then
                    flush()
                    run_start = k
                end
                last_on = k
            end
            k = k + 1
        end
        flush()
    end
end

-- 8-connected components of `mask` that are long along the gutter direction and thin across it.
-- horizontal = true: gutter runs along x. Marks kept pixels in `kept` and returns chain records
-- { a0, a1, c0, c1, t } (along range, across position at each end, thickness).
local function straightChains(mask, kept, w, h, horizontal, min_len, gap_max, slope, buf, seen)
    local n = w * h
    local chains = {}
    for start = 0, n - 1 do
        if mask[start] == 1 and seen[start] == 0 then
            seen[start] = 1
            local head, tail = 0, 1
            buf[0] = start
            local amin, amax, cmin, cmax = math.huge, -math.huge, math.huge, -math.huge
            while head < tail do
                local i = buf[head]; head = head + 1
                local x = i % w
                local y = (i - x) / w
                local a, c = x, y
                if not horizontal then a, c = y, x end
                if a < amin then amin = a end
                if a > amax then amax = a end
                if c < cmin then cmin = c end
                if c > cmax then cmax = c end
                for dy = -1, 1 do
                    local ny = y + dy
                    if ny >= 0 and ny < h then
                        for dx = -1, 1 do
                            local nx = x + dx
                            if nx >= 0 and nx < w then
                                local ni = ny * w + nx
                                if mask[ni] == 1 and seen[ni] == 0 then
                                    seen[ni] = 1
                                    buf[tail] = ni; tail = tail + 1
                                end
                            end
                        end
                    end
                end
            end
            local length = amax - amin + 1
            if length >= min_len and (cmax - cmin + 1) <= slope * length + gap_max then
                local s0, n0, s1, n1 = 0, 0, 0, 0
                for q = 0, tail - 1 do
                    local i = buf[q]
                    kept[i] = 1
                    local x = i % w
                    local y = (i - x) / w
                    local a, c = x, y
                    if not horizontal then a, c = y, x end
                    if a <= amin + 1 then s0 = s0 + c; n0 = n0 + 1 end
                    if a >= amax - 1 then s1 = s1 + c; n1 = n1 + 1 end
                end
                table.insert(chains, {
                    a0 = amin, a1 = amax,
                    c0 = s0 / n0, c1 = s1 / n1,
                    t = math.max(1, math.floor(tail / length + 0.5)),
                })
            end
        end
    end
    return chains
end

-- Joins chain ends that line up, unless a perpendicular gutter (`cross`) passes through the gap:
-- present on the joining line and continuing on both sides of it within `m` pixels.
-- Chains joined by bridges form a line. A line is drawn only if both of its outer ends reach a
-- stop (`stop[i] == 1`: page background reached by the flood fill or a perpendicular gutter)
-- within `am` pixels, like a real gutter running from gutter to gutter. Gaps between speed
-- lines or hatching float inside the art and are never bridged.
-- Draws bridges into `out`; returns a list of bridge segments for debugging.
local function drawBridges(chains, cross, stop, out, w, h, horizontal, max_gap, slope, m, am, hole)
    local segments = {}
    local along_len = horizontal and w or h
    local across_len = horizontal and h or w
    local function idx(a, c)
        if horizontal then return c * w + a end
        return a * w + c
    end
    local function endAnchored(a0, c0, dir, sl)
        for d = 1, am + 1 do
            local a = a0 + dir * d
            local c = math.floor(c0 + sl * dir * d + 0.5)
            if a < 0 or a >= along_len or c < 0 or c >= across_len then return true end
            if stop[idx(a, c)] == 1 then return true end
        end
        return false
    end
    table.sort(chains, function(p, q) return p.a0 < q.a0 end)

    -- 1. Candidate bridges: { ia, ib, line, t }
    local pending = {}
    for ia, a in ipairs(chains) do
        local best, best_i, best_dx = nil, nil, math.huge
        for ib, b in ipairs(chains) do
            local dx = b.a0 - a.a1
            if dx > 1 and dx <= max_gap and dx < best_dx then
                if math.abs(b.c0 - a.c1) <= math.max(3, slope * dx) then
                    best, best_i, best_dx = b, ib, dx
                end
            end
        end
        if best then
            local b = best
            local blocked = false
            local line = {}
            -- With `hole`, the perpendicular gutter may have a gap as tall as the bridge's own
            -- thickness where the two gutters meet (the junction is wide, so neither mask has it)
            local r = hole and (m + math.max(a.t, b.t)) or m
            for along = a.a1 + 1, b.a0 - 1 do
                local c = math.floor(a.c1 + (b.c0 - a.c1) * (along - a.a1) / (b.a0 - a.a1) + 0.5)
                c = math.max(0, math.min(across_len - 1, c))
                line[#line + 1] = { along, c }
                if hole or cross[idx(along, c)] == 1 then
                    local before, after = false, false
                    for q = math.max(0, c - r), c - 1 do
                        if cross[idx(along, q)] == 1 then before = true break end
                    end
                    for q = c + 1, math.min(across_len - 1, c + r) do
                        if cross[idx(along, q)] == 1 then after = true break end
                    end
                    if before and after then blocked = true break end
                end
            end
            if not blocked and #line > 0 then
                pending[#pending + 1] = { ia, best_i, line, math.max(a.t, b.t) }
            end
        end
    end
    if #pending == 0 then return segments end

    -- 2. Group bridged chains into lines (union-find) and check each line's outer ends.
    local parent = {}
    for i = 1, #chains do parent[i] = i end
    local function find(i)
        while parent[i] ~= i do
            parent[i] = parent[parent[i]]
            i = parent[i]
        end
        return i
    end
    for _, pd in ipairs(pending) do
        parent[find(pd[1])] = find(pd[2])
    end
    local first_of, last_of = {}, {}
    for _, pd in ipairs(pending) do
        for k = 1, 2 do
            local i = pd[k]
            local g = find(i)
            local c = chains[i]
            if not first_of[g] or c.a0 < first_of[g].a0 then first_of[g] = c end
            if not last_of[g] or c.a1 > last_of[g].a1 then last_of[g] = c end
        end
    end
    local group_ok = {}
    for g, left in pairs(first_of) do
        local right = last_of[g]
        local ls = (left.c1 - left.c0) / math.max(1, left.a1 - left.a0)
        local rs = (right.c1 - right.c0) / math.max(1, right.a1 - right.a0)
        group_ok[g] = endAnchored(left.a0, left.c0, -1, ls) and endAnchored(right.a1, right.c1, 1, rs)
    end

    -- 3. Draw the bridges of anchored lines.
    for _, pd in ipairs(pending) do
        if group_ok[find(pd[1])] then
            local line, t = pd[3], pd[4]
            local lo = -math.floor(t / 2)
            for _, p in ipairs(line) do
                for off = lo, lo + t - 1 do
                    local c = math.max(0, math.min(across_len - 1, p[2] + off))
                    out[idx(p[1], c)] = 1
                end
            end
            local first, last = line[1], line[#line]
            if horizontal then
                table.insert(segments, { first[1], first[2], last[1], last[2] })
            else
                table.insert(segments, { first[2], first[1], last[2], last[1] })
            end
        end
    end
    return segments
end

-- Extends each chain's loose ends along its direction, at most `max_len` pixels, until they reach
-- a stop: page background reached by the flood fill (content[i] == 0), a gutter of the other
-- orientation (perp[i] == 1), or the image edge. An end that reaches nothing is left alone.
-- Only chains anchored at their other end, or long ones (>= min_long), are extended, so stray
-- chains inside the art never cut a panel. This closes the few pixels a soft render leaves
-- between a gutter and the margin. Draws into `out`; returns debug segments.
local function extendEnds(chains, content, perp, out, w, h, horizontal, max_len, min_long, m)
    local segments = {}
    local along_len = horizontal and w or h
    local across_len = horizontal and h or w
    local function idx(a, c)
        if horizontal then return c * w + a end
        return a * w + c
    end
    local function isStop(a, c)
        local i = idx(a, c)
        return content[i] == 0 or perp[i] == 1
    end
    local function anchoredBeyond(a0, c0, dir, slope)
        for d = 1, m + 1 do
            local a = a0 + dir * d
            local c = math.floor(c0 + slope * dir * d + 0.5)
            if a < 0 or a >= along_len or c < 0 or c >= across_len then return true end
            if isStop(a, c) then return true end
        end
        return false
    end

    for _, ch in ipairs(chains) do
        local length = ch.a1 - ch.a0
        local slope = (ch.c1 - ch.c0) / math.max(1, length)
        local start_anchor = anchoredBeyond(ch.a0, ch.c0, -1, slope)
        local end_anchor = anchoredBeyond(ch.a1, ch.c1, 1, slope)
        local is_long = length >= min_long
        for _, dir in ipairs({ 1, -1 }) do
            local a0 = dir == 1 and ch.a1 or ch.a0
            local c0 = dir == 1 and ch.c1 or ch.c0
            local this_anchor = dir == 1 and end_anchor or start_anchor
            local other_anchor = dir == 1 and start_anchor or end_anchor
            if not this_anchor and (other_anchor or is_long) then
                local path = {}
                local ok = false
                for d = 1, max_len do
                    local a = a0 + dir * d
                    local c = math.floor(c0 + slope * dir * d + 0.5)
                    if a < 0 or a >= along_len or c < 0 or c >= across_len then ok = true break end
                    if isStop(a, c) then ok = true break end
                    path[#path + 1] = { a, c }
                end
                if ok and #path > 0 then
                    local lo = -math.floor(ch.t / 2)
                    for _, p in ipairs(path) do
                        for off = lo, lo + ch.t - 1 do
                            local c = math.max(0, math.min(across_len - 1, p[2] + off))
                            out[idx(p[1], c)] = 1
                        end
                    end
                    local first, last = path[1], path[#path]
                    if horizontal then
                        table.insert(segments, { first[1], first[2], last[1], last[2] })
                    else
                        table.insert(segments, { first[2], first[1], last[2], last[1] })
                    end
                end
            end
        end
    end
    return segments
end

--- Finds separators.
-- bg: 1 where the pixel looks like the page background; dark: 1 for border-like dark pixels;
-- content: the flood-fill result (0 = background reached from the page edge).
-- opts: gap_max, reach, slope, min_run, min_chain, bridge_max, cross_margin, ext_max, long_chain
-- (fractions of the page where noted in GutterPanelDetector).
-- Returns sep (uint8 mask, 1 = separator) and debug { chains = {...}, bridges = {...} } with
-- pixel segments { x0, y0, x1, y1 } (bridges include end extensions).
function GutterSeparators.find(bg, dark, content, w, h, opts)
    local n = w * h
    local gap_max = math.max(2, math.floor(math.min(w, h) * opts.gap_max + 0.5))
    local reach, slope, m = opts.reach, opts.slope, opts.cross_margin

    local H = ffi.new("uint8_t[?]", n)
    local V = ffi.new("uint8_t[?]", n)
    markGutters(bg, dark, H, h, w, w, 1, gap_max, reach)  -- along y per column: horizontal gutters
    markGutters(bg, dark, V, w, h, 1, w, gap_max, reach)  -- along x per row: vertical gutters

    local HL = ffi.new("uint8_t[?]", n)
    local VL = ffi.new("uint8_t[?]", n)
    longRuns(H, HL, w, h, 1, w, math.max(3, math.floor(w * opts.min_run + 0.5)), 2)
    longRuns(V, VL, h, w, w, 1, math.max(3, math.floor(h * opts.min_run + 0.5)), 2)
    H, V = nil, nil

    local buf = ffi.new("int32_t[?]", n)
    local seen = ffi.new("uint8_t[?]", n)
    local Hk = ffi.new("uint8_t[?]", n)
    local Vk = ffi.new("uint8_t[?]", n)
    local hchains = straightChains(HL, Hk, w, h, true,
        math.max(4, math.floor(w * opts.min_chain + 0.5)), gap_max, slope, buf, seen)
    ffi.fill(seen, n)
    local vchains = straightChains(VL, Vk, w, h, false,
        math.max(4, math.floor(h * opts.min_chain + 0.5)), gap_max, slope, buf, seen)
    HL, VL, buf, seen = nil, nil, nil, nil

    -- Horizontal bridges are blocked by vertical gutters; vertical bridges by horizontal
    -- gutters and the horizontal bridges just drawn.
    -- A bridged line must end at a stop: margin background (content == 0) or a perpendicular gutter.
    local am = opts.anchor_margin or 4
    local stop = ffi.new("uint8_t[?]", n)
    for i = 0, n - 1 do
        if content[i] == 0 or Vk[i] == 1 then stop[i] = 1 end
    end
    local Hb = ffi.new("uint8_t[?]", n)
    local hsegs = drawBridges(hchains, Vk, stop, Hb, w, h, true,
        math.floor(w * opts.bridge_max + 0.5), slope, m, am, opts.cross_hole)
    local cross = ffi.new("uint8_t[?]", n)
    for i = 0, n - 1 do
        if Hk[i] == 1 or Hb[i] == 1 then cross[i] = 1 end
        stop[i] = (content[i] == 0 or cross[i] == 1) and 1 or 0
    end
    local Vb = ffi.new("uint8_t[?]", n)
    local vsegs = drawBridges(vchains, cross, stop, Vb, w, h, false,
        math.floor(h * opts.bridge_max + 0.5), slope, m, am, opts.cross_hole)
    stop = nil

    -- Short end extensions: horizontal ends stop at vertical gutters/bridges, vertical ends at
    -- horizontal gutters, bridges and the horizontal extensions just drawn.
    local perp = ffi.new("uint8_t[?]", n)
    for i = 0, n - 1 do
        if Vk[i] == 1 or Vb[i] == 1 then perp[i] = 1 end
    end
    local He = ffi.new("uint8_t[?]", n)
    local hext = extendEnds(hchains, content, perp, He, w, h, true,
        math.floor(w * opts.ext_max + 0.5), math.floor(w * opts.long_chain + 0.5), 1)
    for i = 0, n - 1 do
        perp[i] = (Hk[i] == 1 or Hb[i] == 1 or He[i] == 1) and 1 or 0
    end
    local Ve = ffi.new("uint8_t[?]", n)
    local vext = extendEnds(vchains, content, perp, Ve, w, h, false,
        math.floor(h * opts.ext_max + 0.5), math.floor(h * opts.long_chain + 0.5), 1)

    local sep = ffi.new("uint8_t[?]", n)
    for i = 0, n - 1 do
        if Hk[i] == 1 or Vk[i] == 1 or Hb[i] == 1 or Vb[i] == 1 or He[i] == 1 or Ve[i] == 1 then
            sep[i] = 1
        end
    end

    local debug = { chains = {}, bridges = {} }
    for _, c in ipairs(hchains) do
        table.insert(debug.chains, { c.a0, c.c0, c.a1, c.c1 })
    end
    for _, c in ipairs(vchains) do
        table.insert(debug.chains, { c.c0, c.a0, c.c1, c.a1 })
    end
    for _, list in ipairs({ hsegs, vsegs, hext, vext }) do
        for _, s in ipairs(list) do table.insert(debug.bridges, s) end
    end
    return sep, debug
end

return GutterSeparators
