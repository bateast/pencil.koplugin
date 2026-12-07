--[[--
Geometry utilities for Pencil plugin.
Pure functions for stroke geometry calculations.

@module pencil.lib.geometry
--]]--

local Geometry = {}

-- Cached bounds of a stroke's points, stored on the stroke itself (`_bb`,
-- keyed by point count: points are only ever appended while the stroke is
-- being drawn, then never change). The returned table is shared: callers must
-- not modify it (computeStrokeBbox hands out a copy).
local function strokeBounds(stroke)
    local pts = stroke.points
    local n = pts and #pts or 0
    if n == 0 then return nil end
    local bb = stroke._bb
    if bb and stroke._bb_n == n then return bb end
    local p = pts[1]
    local x0, y0 = p.x, p.y
    local x1, y1 = x0, y0
    for i = 2, n do
        p = pts[i]
        local x, y = p.x, p.y
        if x < x0 then x0 = x end
        if y < y0 then y0 = y end
        if x > x1 then x1 = x end
        if y > y1 then y1 = y end
    end
    bb = { x0 = x0, y0 = y0, x1 = x1, y1 = y1 }
    stroke._bb, stroke._bb_n = bb, n
    return bb
end

--- Check if a point is near any point in a stroke.
-- Uses squared distance comparison to avoid sqrt for performance, and rejects
-- on the stroke's cached bounds first: the eraser tests every stroke of the
-- page on each pen sample, and nearly all of them are far away.
-- @param px X coordinate of point to check
-- @param py Y coordinate of point to check
-- @param stroke Table with points array
-- @param threshold Distance threshold (default 20)
-- @return boolean True if point is within threshold of any stroke point
function Geometry.isPointNearStroke(px, py, stroke, threshold)
    if not stroke or not stroke.points then
        return false
    end

    threshold = threshold or 20
    local b = strokeBounds(stroke)
    if not b then return false end
    if px < b.x0 - threshold or px > b.x1 + threshold
        or py < b.y0 - threshold or py > b.y1 + threshold then
        return false
    end

    local threshold_sq = threshold * threshold
    local pts = stroke.points
    for i = 1, #pts do
        local point = pts[i]
        local dx = px - point.x
        local dy = py - point.y
        if dx * dx + dy * dy <= threshold_sq then
            return true
        end
    end
    return false
end

-- Rotation mode constants (matches KOReader's framebuffer constants)
Geometry.ROTATION_UPRIGHT = 0
Geometry.ROTATION_CLOCKWISE = 1
Geometry.ROTATION_UPSIDE_DOWN = 2
Geometry.ROTATION_COUNTER_CLOCKWISE = 3

--- Transform coordinates based on screen rotation.
-- Converts from hardware/physical coordinate space to logical/display space.
-- @param x Raw X coordinate from hardware
-- @param y Raw Y coordinate from hardware
-- @param rotation Rotation mode (0=upright, 1=CW, 2=upside-down, 3=CCW)
-- @param screen_width Current logical screen width
-- @param screen_height Current logical screen height
-- @return number, number Transformed X and Y coordinates
function Geometry.transformForRotation(x, y, rotation, screen_width, screen_height)
    if rotation == Geometry.ROTATION_UPRIGHT then
        return x, y
    elseif rotation == Geometry.ROTATION_CLOCKWISE then
        return screen_width - y, x
    elseif rotation == Geometry.ROTATION_UPSIDE_DOWN then
        return screen_width - x, screen_height - y
    elseif rotation == Geometry.ROTATION_COUNTER_CLOCKWISE then
        return y, screen_height - x
    end
    return x, y  -- fallback for unknown rotation
end

--- Pack a points array ({x=,y=} list) into a compact "x y x y ..." string.
-- Saving points as tiny tables makes the serializer emit a key + indentation per
-- element (tens of thousands of them); packing to one string per stroke keeps
-- the serializer cost proportional to stroke count, not point count.
-- @param points array of {x=, y=} (may be nil/empty)
-- @return string space-separated coordinates ("" when empty)
function Geometry.packPoints(points)
    if not points or #points == 0 then return "" end
    local buf = {}
    local n = 0
    for i = 1, #points do
        local p = points[i]
        n = n + 1; buf[n] = p.x or 0
        n = n + 1; buf[n] = p.y or 0
    end
    return table.concat(buf, " ")
end

--- Inverse of packPoints: parse "x y x y ..." back into a {x=,y=} array.
-- Tolerates ints, floats and negatives. Returns {} for nil/empty input.
-- Parses plain integers straight from the bytes (no substring per number,
-- which was most of the load cost on big files) and falls back to tonumber()
-- for anything else (decimals, exponents, very long digit runs). A pair with
-- an unreadable number is skipped; alignment of the others is kept.
-- @param str packed string from packPoints
-- @return array of {x=, y=}
local byte, tonumber_ = string.byte, tonumber
function Geometry.unpackPoints(str)
    local points = {}
    if not str or str == "" then return points end
    local n, len, i, k = 0, #str, 1, 0
    local vx
    while i <= len do
        local c = byte(str, i)
        if c <= 32 then
            i = i + 1
        else
            local j, neg, int, simple = i, false, 0, true
            if c == 45 then  -- "-"
                neg = true
                i = i + 1
            end
            while i <= len do
                c = byte(str, i)
                if c <= 32 then break end
                if c >= 48 and c <= 57 then
                    int = int * 10 + (c - 48)
                else
                    simple = false
                end
                i = i + 1
            end
            local v
            if simple and i - j <= 15 and i > j + (neg and 1 or 0) then
                v = neg and -int or int
            else
                v = tonumber_(str:sub(j, i - 1))
            end
            if k == 0 then
                vx = v
                k = 1
            else
                k = 0
                if vx and v then
                    n = n + 1
                    points[n] = { x = vx, y = v }
                end
            end
        end
    end
    return points
end

--- Number of interpolation steps to rasterize a segment of length `dist`
--- with a pen of the given width. Steps by ~a quarter of the width, at most
--- MAX_SEGMENT_STEP px, so wide pens don't paint every pixel ~width times
--- over (which is what stepping by 1px does). The cap keeps the sawtooth
--- that width×width squares leave along a diagonal edge to about 2px; a
--- larger step shows visible teeth on highlighter strokes.
-- @param dist segment length in pixels
-- @param width pen width in pixels
-- @return number step count (>= 1)
local MAX_SEGMENT_STEP = 3
function Geometry.segmentStepCount(dist, width)
    local step = math.max(1, math.min(math.floor(width / 4), MAX_SEGMENT_STEP))
    return math.max(1, math.ceil(dist / step))
end

--- Compute the bounding box of a stroke from its points array.
-- @param stroke Table with points array (each point has x, y)
-- @return table {x0, y0, x1, y1} or nil if no points
function Geometry.computeStrokeBbox(stroke)
    if not stroke then return nil end
    local b = strokeBounds(stroke)
    if not b then return nil end
    -- A copy: callers keep and extend the result (group bboxes).
    return { x0 = b.x0, y0 = b.y0, x1 = b.x1, y1 = b.y1 }
end

--- Compute minimum pixel distance between two bounding boxes.
-- Returns 0 if the boxes overlap.
-- @param a table {x0, y0, x1, y1}
-- @param b table {x0, y0, x1, y1}
-- @return number minimum distance in pixels
function Geometry.bboxDistance(a, b)
    -- Compute gap on each axis (negative means overlap)
    local dx = math.max(a.x0 - b.x1, b.x0 - a.x1, 0)
    local dy = math.max(a.y0 - b.y1, b.y0 - a.y1, 0)
    if dx == 0 and dy == 0 then
        return 0  -- overlapping
    elseif dx == 0 then
        return dy
    elseif dy == 0 then
        return dx
    else
        return math.sqrt(dx * dx + dy * dy)
    end
end

--- Compute the union of two bounding boxes.
-- @param a table {x0, y0, x1, y1}
-- @param b table {x0, y0, x1, y1}
-- @return table {x0, y0, x1, y1}
function Geometry.bboxUnion(a, b)
    return {
        x0 = math.min(a.x0, b.x0),
        y0 = math.min(a.y0, b.y0),
        x1 = math.max(a.x1, b.x1),
        y1 = math.max(a.y1, b.y1),
    }
end

--- Expand a bounding box by margin pixels on each side.
-- @param bbox table {x0, y0, x1, y1}
-- @param margin number pixels to expand on each side
-- @return table {x0, y0, x1, y1}
function Geometry.bboxExpand(bbox, margin)
    return {
        x0 = bbox.x0 - margin,
        y0 = bbox.y0 - margin,
        x1 = bbox.x1 + margin,
        y1 = bbox.y1 + margin,
    }
end

--- Clamp a bounding box to fit within screen bounds.
-- @param bbox table {x0, y0, x1, y1}
-- @param sw number screen width
-- @param sh number screen height
-- @return table {x0, y0, x1, y1}
function Geometry.bboxClampToScreen(bbox, sw, sh)
    return {
        x0 = math.max(0, math.min(bbox.x0, sw)),
        y0 = math.max(0, math.min(bbox.y0, sh)),
        x1 = math.max(0, math.min(bbox.x1, sw)),
        y1 = math.max(0, math.min(bbox.y1, sh)),
    }
end

--- Compute a full-screen-width capture strip rect for an annotation bbox.
-- The strip vertically encloses the bbox plus v_margin on each side, is
-- floored at min_h px tall (extending around the bbox center), and is
-- shifted back onto the screen if a side runs off so the min-height
-- contract is preserved. Finally clamped to the screen.
-- @param bbox table {y0, y1} (x ignored; strip is always full-width)
-- @param sw number screen width
-- @param sh number screen height
-- @param v_margin number padding above/below the bbox before min_h applies
-- @param min_h number minimum strip height (legibility floor)
-- @return table {x0, y0, x1, y1} where x0=0 and x1=sw
function Geometry.captureStripRect(bbox, sw, sh, v_margin, min_h)
    local bbox_h = bbox.y1 - bbox.y0
    local strip_h = math.max(bbox_h + 2 * v_margin, min_h)
    strip_h = math.min(strip_h, sh)
    local cy = (bbox.y0 + bbox.y1) / 2
    local y0 = math.floor(cy - strip_h / 2)
    local y1 = math.floor(cy + strip_h / 2)
    -- Shift back onscreen rather than clamp-and-chop, so a near-edge bbox
    -- still produces a min_h-tall strip (when screen has room for it).
    if y0 < 0 then
        y1 = y1 - y0
        y0 = 0
    end
    if y1 > sh then
        y0 = y0 - (y1 - sh)
        y1 = sh
    end
    y0 = math.max(0, y0)
    y1 = math.min(sh, y1)
    return { x0 = 0, y0 = y0, x1 = sw, y1 = y1 }
end

return Geometry
