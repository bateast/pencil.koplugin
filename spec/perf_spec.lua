-- Tests for the repaint/erase performance paths, run against the real main.lua
-- with KOReader modules stubbed out (as in save_spec):
--   * rebuildAnnotationGroups carries unchanged groups over (no image/bookmark churn)
--   * getGroupCurrentPage caches XPointer resolution until the layout changes
--   * the optional ink layer cache (paintInkLayered)
-- Run with: busted spec/perf_spec.lua

package.path = "pencil.koplugin/?.lua;" .. package.path

local function permissive()
    return setmetatable({}, {
        __index = function() return permissive() end,
        __call = function() return permissive() end,
    })
end

-- A tiny blitbuffer that really models gray + alpha. New buffers start opaque
-- black, so code that forgets to clear them shows.
local FB = { TYPE_BB8A = "bb8a", TYPE_BBRGB32 = "rgb32", log = {} }
FB.COLOR_BLACK = { gray = 0, alpha = 255 }
FB.COLOR_WHITE = { gray = 255, alpha = 255 }
function FB.Color8A(g, a) return { gray = g, alpha = a } end
function FB.ColorRGB32(r, _, _, a) return { gray = r, alpha = a } end
local fb_mt = {}
fb_mt.__index = fb_mt
function FB.new(w, h, t)
    local bb = setmetatable({ w = w, h = h, type = t, px = {} }, fb_mt)
    for i = 0, w * h - 1 do bb.px[i] = { gray = 0, alpha = 255 } end
    return bb
end
function fb_mt:getType() return self.type end
function fb_mt:isRGB() return false end
function fb_mt:fill(c) for i = 0, self.w * self.h - 1 do self.px[i] = { gray = c.gray, alpha = c.alpha } end end
function fb_mt:paintRectRGB32(x, y, w, h, c)
    for yy = y, y + h - 1 do for xx = x, x + w - 1 do
        if xx >= 0 and yy >= 0 and xx < self.w and yy < self.h then
            self.px[yy * self.w + xx] = { gray = c.gray, alpha = 255 }
        end
    end end
end
function fb_mt:alphablitFrom(src, dx, dy, ox, oy, w, h)
    FB.log[#FB.log + 1] = "blit"
    for yy = 0, h - 1 do for xx = 0, w - 1 do
        local sp = src.px[(oy + yy) * src.w + ox + xx]
        if sp and sp.alpha > 0 then self.px[(dy + yy) * self.w + dx + xx] = { gray = sp.gray, alpha = 255 } end
    end end
end
function fb_mt:getPixel(x, y)
    local p = self.px[y * self.w + x]
    return { getColor8 = function() return { a = p.gray } end }
end
function fb_mt:free() FB.log[#FB.log + 1] = "free" end

local fake_screen = setmetatable({
    bb = FB.new(40, 30, FB.TYPE_BB8A), night_mode = false,
    getWidth = function() return 40 end, getHeight = function() return 30 end,
    getRotationMode = function() return 0 end,
}, { __index = function() return function() return permissive() end end })

local function loadPencil()
    for _, name in ipairs({
        "ui/widget/container/centercontainer", "datastorage", "dispatcher",
        "ui/widget/container/framecontainer", "ui/geometry", "ui/gesturerange",
        "ui/widget/horizontalgroup", "ui/widget/horizontalspan",
        "ui/widget/verticalgroup", "ui/widget/verticalspan", "ui/size",
        "ui/widget/infomessage", "ui/widget/container/widgetcontainer",
        "ui/time", "ffi/util", "ui/uimanager",
    }) do
        package.loaded[name] = permissive()
    end
    package.loaded["ffi/blitbuffer"] = setmetatable(FB, { __index = function() return permissive() end })
    package.loaded["device"] = setmetatable({ screen = fake_screen },
        { __index = function() return function() return true end end })
    package.loaded["libs/libkoreader-lfs"] = require("lfs")
    package.loaded["util"] = {}
    package.loaded["dump"] = function() return "{}" end
    package.loaded["ui/widget/container/inputcontainer"] = {
        extend = function(_, class) return class end,
    }
    package.loaded["logger"] = {
        dbg = function() end, info = function() end,
        warn = function() end, err = function() end,
    }
    package.loaded["gettext"] = setmetatable({}, { __call = function(_, s) return s end })
    return dofile("pencil.koplugin/main.lua")
end

local Pencil = loadPencil()

local function new_pencil(ui)
    local p = setmetatable({
        ui = ui or {},
        strokes = {}, page_strokes = {}, annotation_groups = {},
        tool_settings = { pen = { width = 3 }, highlighter = { width = 12 }, eraser = { width = 20 } },
        _layout_epoch = 0,
    }, { __index = Pencil })
    p.getCurrentPage = function() return 1 end
    p.getXPointerAtBboxCenter = function() return nil end
    return p
end

-- Add a committed stroke the way the drawing paths do.
local function draw(p, page, points, extra)
    local stroke = { page = page, tool = "pen", width = 3, points = points, datetime = 1 }
    for k, v in pairs(extra or {}) do stroke[k] = v end
    table.insert(p.strokes, stroke)
    p:rebuildPageIndex()
    return stroke
end

describe("rebuildAnnotationGroups carries unchanged groups over", function()
    local calls

    local function grouped_pencil()
        local p = new_pencil()
        calls = {}
        for _, name in ipairs({ "removeGroupBookmark", "cancelGroupImageCapture", "removeGroupImage",
                "purgeOrphanImages", "scheduleGroupImageCapture", "markGroupDirty" }) do
            p[name] = function(_, arg)
                calls[#calls + 1] = name .. ":" .. tostring(type(arg) == "table" and arg.id or arg)
            end
        end
        -- Two clusters far apart (> 200 px): A = strokes 1-2, B = strokes 3-4.
        draw(p, 1, { { x = 10, y = 10 }, { x = 30, y = 30 } })
        draw(p, 1, { { x = 40, y = 40 }, { x = 60, y = 60 } })
        draw(p, 1, { { x = 900, y = 900 }, { x = 920, y = 920 } })
        draw(p, 1, { { x = 930, y = 930 }, { x = 950, y = 950 } })
        for i = 1, 4 do p:assignStrokeToGroup(i, true, true) end
        assert.equals(2, #p.annotation_groups)
        local A, B = p.annotation_groups[1], p.annotation_groups[2]
        A.image_path, A.bookmark_datetime, A.xpointer = "a.jpg", "A-bm", "/xp/a"
        B.image_path = "b.jpg"
        return p, A, B
    end

    local function erase(p, ...)
        for _, s in ipairs({ ... }) do
            for i, st in ipairs(p.strokes) do
                if st == s then table.remove(p.strokes, i); break end
            end
        end
        p:rebuildPageIndex()
    end

    local function count(prefix)
        local n = 0
        for _, c in ipairs(calls) do if c:sub(1, #prefix) == prefix then n = n + 1 end end
        return n
    end

    it("leaves a group alone when the erase was elsewhere", function()
        local p, A = grouped_pencil()
        erase(p, p.strokes[4])
        calls = {}
        p:rebuildAnnotationGroups()
        assert.equals(2, #p.annotation_groups)
        assert.is_true(rawequal(A, p.annotation_groups[1]))
        assert.equals("a.jpg", A.image_path)
        assert.equals("A-bm", A.bookmark_datetime)
        assert.equals("/xp/a", A.xpointer)
        for _, c in ipairs(calls) do assert.is_nil(c:find(A.id, 1, true), c) end
    end)

    it("keeps the id of a group that lost a stroke, refreshing only it", function()
        local p, _, B = grouped_pencil()
        local id = B.id
        erase(p, p.strokes[4])
        calls = {}
        p:rebuildAnnotationGroups()
        local nb = p.annotation_groups[2]
        assert.is_true(rawequal(B, nb))
        assert.equals(id, nb.id)
        assert.same({ 3 }, nb.stroke_indices)
        assert.equals(1, count("removeGroupImage:" .. id))
        assert.equals(1, count("scheduleGroupImageCapture:" .. id))
        assert.equals(1, count("markGroupDirty:" .. id))
        assert.equals(1, count("purgeOrphanImages"))
    end)

    it("drops a group with no ink left, its bookmark and its queued bookmark", function()
        local p, _, B = grouped_pencil()
        p.dirty_groups = { [B.id] = B }
        erase(p, p.strokes[3], p.strokes[4])
        calls = {}
        p:rebuildAnnotationGroups()
        assert.equals(1, #p.annotation_groups)
        assert.equals(1, count("removeGroupBookmark:" .. B.id))
        assert.equals(1, count("cancelGroupImageCapture:" .. B.id))
        assert.is_nil(p.dirty_groups[B.id])
        assert.equals(1, count("purgeOrphanImages"))
        assert.equals(0, count("scheduleGroupImageCapture"))
    end)

    it("doesn't scan the images folder when nothing was dropped or changed", function()
        local p = grouped_pencil()
        calls = {}
        p:rebuildAnnotationGroups()
        assert.equals(0, count("purgeOrphanImages"))
        assert.equals(0, count("scheduleGroupImageCapture"))
    end)

    it("treats ink brought back by undo as a new group", function()
        local p = grouped_pencil()
        local gone = { p.strokes[3], p.strokes[4] }
        erase(p, gone[1], gone[2])
        p:rebuildAnnotationGroups()
        assert.equals(1, #p.annotation_groups)
        calls = {}
        for _, s in ipairs(gone) do table.insert(p.strokes, s) end
        p:rebuildPageIndex()
        p:rebuildAnnotationGroups()
        assert.equals(2, #p.annotation_groups)
        assert.equals(1, count("scheduleGroupImageCapture"))
        assert.equals(1, count("markGroupDirty"))
    end)

    it("tags strokes with their group so a later rebuild can match them", function()
        local p, A, B = grouped_pencil()
        assert.equals(A.id, p.strokes[1]._gid)
        assert.equals(B.id, p.strokes[4]._gid)
        p.strokes[1]._gid = nil
        p:tagGroupStrokes(A)
        assert.equals(A.id, p.strokes[1]._gid)
    end)

    it("doesn't resolve XPointers for the regrouped groups it carries over", function()
        local p = grouped_pencil()
        local resolved = 0
        p.getXPointerAtBboxCenter = function() resolved = resolved + 1; return "/xp" end
        p:rebuildAnnotationGroups()
        assert.equals(0, resolved)
    end)
end)

describe("getGroupCurrentPage caches XPointer resolution", function()
    local function rolling_pencil()
        local calls = 0
        local doc = { getPageFromXPointer = function(_, xp)
            calls = calls + 1
            if xp == "bad" then error("x") end
            return tonumber(xp)
        end }
        local p = new_pencil({ rolling = {}, document = doc })
        return p, function() return calls end
    end

    it("asks the document once until the layout changes", function()
        local p, calls = rolling_pencil()
        local g = { page = 1, xpointer = "7" }
        for _ = 1, 5 do assert.equals(7, p:getGroupCurrentPage(g, 0)) end
        assert.equals(1, calls())
        p:invalidateLayoutCache()
        assert.equals(7, p:getGroupCurrentPage(g, 0))
        assert.equals(2, calls())
    end)

    it("re-resolves on rotation or when the group's XPointer changes", function()
        local p, calls = rolling_pencil()
        local g = { page = 1, xpointer = "7" }
        p:getGroupCurrentPage(g, 0)
        assert.equals(7, p:getGroupCurrentPage(g, 1))
        assert.equals(2, calls())
        g.xpointer = "9"
        assert.equals(9, p:getGroupCurrentPage(g, 1))
        assert.equals(3, calls())
    end)

    it("falls back to the saved page, without retrying until invalidated", function()
        local p, calls = rolling_pencil()
        local g = { page = 4, xpointer = "bad" }
        assert.equals(4, p:getGroupCurrentPage(g, 0))
        assert.equals(4, p:getGroupCurrentPage(g, 0))
        assert.equals(1, calls())
    end)

    it("doesn't touch the document for paging documents or groups without an XPointer", function()
        local p, calls = rolling_pencil()
        assert.equals(2, p:getGroupCurrentPage({ page = 2 }, 0))
        p.ui.rolling = nil
        assert.equals(3, p:getGroupCurrentPage({ page = 3, xpointer = "7" }, 0))
        assert.equals(0, calls())
    end)

    it("tries the precise XPointer upgrade once per layout", function()
        local p = new_pencil({ rolling = {}, document = {
            getXPointer = function() return "/top" end, getPageFromXPointer = function() return 1 end } })
        local tries = 0
        p.getXPointerAtBboxCenter = function() tries = tries + 1; return nil end
        p.annotation_groups = { { id = "g", page = 1, bbox = { x0 = 0, y0 = 0, x1 = 1, y1 = 1 } } }
        for _ = 1, 4 do p:backfillGroupXPointers() end
        assert.equals(1, tries)
        p:invalidateLayoutCache()
        p:backfillGroupXPointers()
        assert.equals(2, tries)
    end)
end)

describe("ink layer cache (paintInkLayered)", function()
    local drawn, target

    local function layer_pencil()
        local p = new_pencil()
        drawn = {}
        target = FB.new(40, 30, FB.TYPE_BB8A)
        p.renderStroke = function(_, bb, stroke) drawn[#drawn + 1] = { bb = bb, stroke = stroke } end
        return p
    end
    local function paint(p, page, stale)
        return p:paintInkLayered(target, page or 1, p.page_strokes[page or 1] or {}, stale, 0)
    end
    local function blits()
        local n = 0
        for _, e in ipairs(FB.log) do if e == "blit" then n = n + 1 end end
        return n
    end
    local function highlighter(p, x)
        return draw(p, 1, { { x = x, y = 5 } }, { tool = "highlighter" })
    end

    before_each(function() FB.log = {}; fake_screen.night_mode = false end)

    it("passes its self-test on a buffer that really blends alpha", function()
        local p = layer_pencil()
        assert.is_true(p:inkLayerSupported())
    end)

    it("is switched off for the session when alpha blitting doesn't behave", function()
        local p = layer_pencil()
        local orig = fb_mt.alphablitFrom
        fb_mt.alphablitFrom = function() error("unsupported") end
        local ok = paint(p)
        fb_mt.alphablitFrom = orig
        assert.is_false(ok)
        assert.is_false(p._ink_layer_ok)
        assert.is_false(paint(p))  -- and stays off, without trying again
    end)

    it("draws pen ink into the layer once, then only blits it", function()
        local p = layer_pencil()
        draw(p, 1, { { x = 1, y = 1 }, { x = 5, y = 5 } })
        draw(p, 1, { { x = 9, y = 9 }, { x = 12, y = 12 } })
        assert.is_true(paint(p))
        assert.equals(2, #drawn)
        assert.is_true(drawn[1].bb ~= target)  -- into the layer, not the screen
        local b = blits()
        paint(p); paint(p)
        assert.equals(2, #drawn)               -- nothing redrawn
        assert.equals(b + 2, blits())          -- but still shown each time
    end)

    it("redraws when ink is added or erased", function()
        local p = layer_pencil()
        draw(p, 1, { { x = 1, y = 1 }, { x = 5, y = 5 } })
        paint(p)
        local n = #drawn
        draw(p, 1, { { x = 9, y = 9 }, { x = 12, y = 12 } })
        paint(p)
        assert.equals(n + 2, #drawn); n = #drawn
        table.remove(p.strokes, 2); p:rebuildPageIndex()
        paint(p)
        assert.equals(n + 1, #drawn)
    end)

    it("redraws when a stroke gains points, night mode flips or the page changes", function()
        local p = layer_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 }, { x = 5, y = 5 } })
        paint(p)
        local n = #drawn
        table.insert(s.points, { x = 8, y = 8 })
        paint(p)
        assert.equals(n + 1, #drawn); n = #drawn
        fake_screen.night_mode = true
        paint(p)
        assert.equals(n + 1, #drawn); n = #drawn
        paint(p)
        assert.equals(n, #drawn)
        draw(p, 2, { { x = 3, y = 3 }, { x = 4, y = 4 } })
        paint(p, 2)
        assert.equals(n + 1, #drawn)
    end)

    it("draws highlighter ink straight onto the screen every time, and skips stale groups", function()
        local p = layer_pencil()
        draw(p, 1, { { x = 1, y = 1 }, { x = 5, y = 5 } })
        local h = highlighter(p, 20)
        local stale = draw(p, 1, { { x = 30, y = 30 }, { x = 31, y = 31 } })
        paint(p, 1, { [3] = true })
        paint(p, 1, { [3] = true })
        local on_screen = 0
        for _, d in ipairs(drawn) do
            if d.bb == target then on_screen = on_screen + 1; assert.equals(h, d.stroke) end
            assert.is_true(d.stroke ~= stale)
        end
        assert.equals(2, on_screen)
    end)

    it("blits nothing when the page has only highlighter ink", function()
        local p = layer_pencil()
        highlighter(p, 20)
        assert.is_true(p:inkLayerSupported())
        local b = blits()
        paint(p)
        assert.equals(b, blits())
        assert.equals(1, #drawn)
    end)

    it("reallocates the layer when the screen size changes, freeing the old one", function()
        local p = layer_pencil()
        draw(p, 1, { { x = 1, y = 1 }, { x = 5, y = 5 } })
        paint(p)
        local old = p._ink_layer.bb
        local saved = fake_screen.getWidth
        fake_screen.getWidth = function() return 50 end
        paint(p)
        fake_screen.getWidth = saved
        assert.is_true(p._ink_layer.bb ~= old)
        local freed = false
        for _, e in ipairs(FB.log) do if e == "free" then freed = true end end
        assert.is_true(freed)
    end)

    it("falls back to direct drawing (and stays off) if building the layer fails", function()
        local p = layer_pencil()
        draw(p, 1, { { x = 1, y = 1 }, { x = 5, y = 5 } })
        p.renderStroke = function() error("boom") end
        assert.is_false(paint(p))
        assert.is_false(p._ink_layer_ok)
        assert.is_nil(p._ink_layer)
    end)
end)
