--[[--
Tests for "Save annotations to PDF" (issue #63), run against the real main.lua.

KOReader modules are replaced with permissive stubs (as in side_button_spec),
and MuPDF with a small in-memory fake: each page is a list of annotations with
a type and /Contents, which is all the plugin's ink bookkeeping looks at. That
lets these tests cover placement, the staged/embedded lifecycle and which
annotations get deleted, without a real PDF.
Run with: busted spec/pdf_export_spec.lua
--]]--

package.path = package.path .. ";pencil.koplugin/?.lua"

local PDF_ANNOT_INK = 15
local PDF_ANNOT_HIGHLIGHT = 8

-- A stub that accepts any field access or call and returns another stub.
local function make_stub()
    return setmetatable({}, {
        __index = function() return make_stub() end,
        __call = function() return make_stub() end,
    })
end

-- Fake ffi: arrays are plain tables whose struct elements spring into being.
local function struct_array()
    return setmetatable({}, { __index = function(t, k)
        local v = { ll = {}, lr = {}, ul = {}, ur = {} }
        rawset(t, k, v)
        return v
    end })
end

-- Fake libwrap-mupdf. pdf_page values are the fake pages themselves.
local W = {}
local function annot_index(annot)
    for i, a in ipairs(annot.page.annots) do
        if a == annot then return i end
    end
end
function W.mupdf_pdf_first_annot(_, page) return page.annots[1] end
function W.mupdf_pdf_next_annot(_, annot)
    return annot.page.annots[annot_index(annot) + 1]
end
function W.mupdf_pdf_annot_type(_, annot) return annot.type end
function W.mupdf_pdf_annot_contents(_, annot) return annot.contents end
function W.mupdf_pdf_delete_annot(_, page, annot)
    table.remove(page.annots, annot_index(annot))
    return true
end
function W.mupdf_pdf_create_annot(_, page, annot_type)
    local annot = { page = page, type = annot_type }
    table.insert(page.annots, annot)
    return annot
end
-- Like the 2026.07 wrappers, setters return a bool. Name a setter in
-- W.failing to make it return false.
W.failing = {}
local function ok_unless(name) return not W.failing[name] end
function W.mupdf_pdf_set_annot_ink_list(_, annot, n, counts, vertices)
    local pts = {}
    for i = 0, counts[0] - 1 do pts[#pts + 1] = { x = vertices[i].x, y = vertices[i].y } end
    annot.ink = pts
    return ok_unless("ink_list")
end
function W.mupdf_pdf_set_annot_contents(_, annot, s)
    if W.failing.contents then return false end
    annot.contents = s
    return true
end
function W.mupdf_pdf_set_annot_border_width(_, annot, w) annot.width = w; return ok_unless("border_width") end
function W.mupdf_pdf_set_annot_color() return ok_unless("color") end
function W.mupdf_pdf_set_annot_opacity() return ok_unless("opacity") end
function W.mupdf_pdf_update_annot() return ok_unless("update") end

local fake_ffi = {
    cdef = function() end,
    loadlib = function() return W end,
    C = { PDF_ANNOT_INK = PDF_ANNOT_INK },
    cast = function(_, v) return v end,
    string = function(s) return s end,
    new = function() return struct_array() end,
}

local shown = {}

-- Stand-in for KOReader's dump(): serializes plain data tables.
local function dump(v)
    local t = type(v)
    if t == "table" then
        local parts = {}
        for k, val in pairs(v) do
            local key = type(k) == "string" and string.format("[%q]", k) or "[" .. tostring(k) .. "]"
            parts[#parts + 1] = key .. "=" .. dump(val)
        end
        return "{" .. table.concat(parts, ",") .. "}"
    elseif t == "string" then
        return string.format("%q", v)
    else
        return tostring(v)
    end
end

-- A tiny blitbuffer that really models gray + alpha (for the ink layer tests).
-- New buffers start opaque black, so code that forgets to clear them shows.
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
    FB.log[#FB.log + 1] = "new"
    return bb
end
function fb_mt:getType() return self.type end
function fb_mt:isRGB() return self.rgb end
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
}, { __index = function() return function() return make_stub() end end })
fake_screen.bb.rgb = false

local stubs = {
    ["ffi/blitbuffer"] = setmetatable(FB, { __index = function() return make_stub() end }),
    ["device"] = setmetatable({ screen = fake_screen }, { __index = function() return make_stub() end }),
    ["ui/widget/container/inputcontainer"] = {
        extend = function(_, o) return setmetatable(o or {}, { __index = make_stub() }) end,
    },
    ["ui/uimanager"] = setmetatable({
        show = function(_, widget) table.insert(shown, widget) end,
    }, { __index = function() return function() end end }),
    ["ui/widget/infomessage"] = { new = function(_, o) return o end },
    ["gettext"] = function(s) return s end,
    ["ffi/util"] = {
        template = function(s, ...)
            local args = { ... }
            return (s:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
        end,
    },
    ["logger"] = setmetatable({}, { __index = function() return function() end end }),
}

local loaders = package.loaders or package.searchers

local function load_pencil()
    local real_ffi = package.loaded["ffi"]
    package.loaded["ffi"] = fake_ffi
    table.insert(loaders, 2, function(name)
        if name == "lib/geometry" then return nil end
        return function() return stubs[name] or make_stub() end
    end)
    local Pencil = dofile("pencil.koplugin/main.lua")
    table.remove(loaders, 2)
    package.loaded["ffi"] = real_ffi
    return Pencil
end

local Pencil = load_pencil()

local function fakeColor(r, g, b)
    local c = { r = r, g = g, b = b }
    function c:getR() return self.r end
    function c:getG() return self.g end
    function c:getB() return self.b end
    function c:getColorRGB32() return self end
    return c
end

-- A fake PDF document with `pages` pages of fake annotations.
local function new_doc(opts)
    opts = opts or {}
    local pages = {}
    local doc = {
        is_pdf = opts.is_pdf ~= false,
        pages = pages,
        writes = 0,
        highlights_saved = 0,
        opens = 0,
        tile_resets = 0,
        configurable = { text_wrap = opts.reflow and 1 or 0 },
    }
    local function page(n)
        pages[n] = pages[n] or { annots = {} }
        return pages[n]
    end
    doc._document = {
        openPage = function(_, n)
            -- A non-.pdf MuPDF page isn't an annotation list: walking it as
            -- one would crash for real, so fail the test loudly instead.
            assert(not opts.not_pdf_file, "opened a page of a non-.pdf document")
            doc.opens = doc.opens + 1
            local p = page(n)
            return {
                ctx = {},
                page = p,
                close = function() end,
                deleteAnnotation = function(self, annot)
                    W.mupdf_pdf_delete_annot(self.ctx, p, annot)
                end,
                getMarkupAnnotation = function()
                    for _, a in ipairs(p.annots) do
                        if a.type == PDF_ANNOT_HIGHLIGHT then return a end
                    end
                end,
            }
        end,
    }
    function doc:_checkIfWritable()
        if opts.not_pdf_file then return nil end  -- XPS, CBZ, FB2, ... (not a .pdf)
        if opts.read_only then return false end
        return true
    end
    function doc:resetTileCacheValidity() self.tile_resets = self.tile_resets + 1 end
    function doc:writeDocument()
        if opts.write_fails then error("disk full") end
        self.writes = self.writes + 1
    end
    function doc:saveHighlight(pageno, item)
        self.is_edited = true
        self.saved_parts = self.saved_parts or {}
        table.insert(self.saved_parts, { page = pageno, item = item })
        -- MuPDF may adjust the quads; KOReader writes them back to item.pboxes.
        local adjusted = {}
        for i, b in ipairs(item.pboxes) do
            adjusted[i] = { x = b.x, y = b.y, w = b.w, h = b.h, adjusted = true }
        end
        item.pboxes = adjusted
        table.insert(page(pageno).annots, { page = page(pageno), type = PDF_ANNOT_HIGHLIGHT })
        self.highlights_saved = self.highlights_saved + 1
    end
    function doc:deleteHighlight(pageno)
        self.is_edited = true
        local p = page(pageno)
        for i, a in ipairs(p.annots) do
            if a.type == PDF_ANNOT_HIGHLIGHT then
                table.remove(p.annots, i)
                break
            end
        end
        self.highlights_deleted = (self.highlights_deleted or 0) + 1
    end
    doc.page = page
    return doc
end

-- Put a plugin ink annotation on a page, as another session/device would have.
local function add_ink(doc, pageno, tag)
    local p = doc.page(pageno)
    table.insert(p.annots, { page = p, type = PDF_ANNOT_INK, contents = tag })
end

local function ink_tags(doc, pageno)
    local tags = {}
    for _, a in ipairs(doc.page(pageno).annots) do
        if a.type == PDF_ANNOT_INK then tags[#tags + 1] = a.contents end
    end
    return tags
end

-- Single-page view: screen = page * zoom + offset, on `page`.
local function single_page_view(page, zoom, offset)
    return {
        state = { page = page, zoom = zoom },
        screenToPageTransform = function(_, pos)
            return {
                x = (pos.x - offset) / zoom,
                y = (pos.y - offset) / zoom,
                page = page,
                zoom = zoom,
            }
        end,
    }
end

local function new_pencil(opts)
    opts = opts or {}
    local doc = opts.doc or new_doc()
    local view = opts.view or single_page_view(1, 1, 0)
    local p = setmetatable({
        ui = { paging = {}, document = doc, view = view, highlight = opts.highlight,
               annotation = opts.annotation },
        view = view,
        strokes = {},
        page_strokes = {},
        undo_stack = {},
        annotation_groups = {},
        -- The stubbed InputContainer answers every missing field with a
        -- (truthy) stub, so state the plugin reads lazily is set explicitly.
        _annot_seq = 0,
        _layout_epoch = 0,
        _group_page_cache = false,
        _xp_tried = false,
        _pdf_dirty = false,
        input_debug_mode = false,
        pending_ink_deletes = {},
        _unapplied_ink_deletes = false,
        current_stroke = false,
        eraser_deleted = false,
        eraser_button_deleted = false,
        auto_save_pdf = opts.auto_save or false,
        tool_settings = {
            pen = { color = fakeColor(0, 0, 0), width = 3 },
            highlighter = { color = fakeColor(0xDD, 0xDD, 0xDD), width = 12 },
            eraser = { width = 20 },
        },
    }, { __index = Pencil })
    for _, name in ipairs({ "saveStrokes", "flushDirtyGroups", "refreshDogear",
            "rebuildAnnotationGroups", "removeGroupBookmark", "cancelGroupImageCapture",
            "removeGroupImage", "purgeOrphanImages", "assignStrokeToGroup",
            "cancelPendingRefresh", "cancelPendingSave", "teardownPenInput",
            "flushPendingCaptures", "syncAllBookmarks", "rememberStrokesFilePath" }) do
        p[name] = function() end
    end
    return p, doc
end

-- Add a committed stroke the way the drawing paths do.
local function draw(p, page, points, extra)
    local stroke = { page = page, tool = "pen", width = 3, points = points, datetime = 1 }
    for k, v in pairs(extra or {}) do stroke[k] = v end
    table.insert(p.strokes, stroke)
    p:indexStroke(#p.strokes, page)
    p:recordPagePoints(stroke)
    return stroke
end

describe("PDF export: placement (real main.lua)", function()
    it("records page coordinates and zoom when a stroke is committed", function()
        local p = new_pencil({ view = single_page_view(1, 2, 100) })
        local s = draw(p, 1, { { x = 300, y = 500 }, { x = 101, y = 103 } })
        assert.same({ { x = 100, y = 200 }, { x = 0.5, y = 1.5 } }, s.page_points)
        assert.equals(2, s.page_zoom)
    end)

    it("rounds page coordinates to 1/100", function()
        local p = new_pencil({ view = single_page_view(1, 3, 0) })
        local s = draw(p, 1, { { x = 10, y = 20 } })
        assert.same({ { x = 3.33, y = 6.67 } }, s.page_points)
    end)

    it("records nothing when a point maps to another page", function()
        -- e.g. the page already turned, or scroll mode put a point on a neighbour
        local p = new_pencil({ view = single_page_view(2, 1, 0) })
        local s = draw(p, 1, { { x = 10, y = 10 } })
        assert.is_nil(s.page_points)
    end)

    it("records nothing when a point can't be mapped at all", function()
        local p = new_pencil()
        local s = { page = 1, points = { { x = 1, y = 1 }, { x = 2, y = 2 } } }
        local ok = p:capturePagePoints(s, function(pt)
            if pt.x == 2 then return nil end
            return { x = pt.x, y = pt.y, page = 1 }
        end)
        assert.is_false(ok)
        assert.is_nil(s.page_points)
    end)

    it("embeds every page from its own recorded coordinates, not the page on screen", function()
        local doc = new_doc()
        local p = new_pencil({ doc = doc, view = single_page_view(1, 2, 0) })
        draw(p, 1, { { x = 20, y = 40 } })
        -- Page 2 is a different size: drawn at another zoom and offset.
        p.view = single_page_view(2, 4, 10)
        p.ui.view = p.view
        draw(p, 2, { { x = 50, y = 90 } })
        -- Close on page 1 at yet another zoom.
        p.view = single_page_view(1, 1, 0)
        p.ui.view = p.view
        assert.equals(2, p:autoSaveInkToPdf())
        assert.same({ { x = 10, y = 20 } }, doc.page(1).annots[1].ink)
        assert.same({ { x = 10, y = 20 } }, doc.page(2).annots[1].ink)
    end)

    it("skips strokes without page coordinates instead of guessing", function()
        local doc = new_doc()
        local p = new_pencil({ doc = doc, view = single_page_view(1, 1, 0) })
        local legacy = { page = 3, tool = "pen", width = 3, points = { { x = 1, y = 1 } } }
        table.insert(p.strokes, legacy)
        assert.equals(0, p:autoSaveInkToPdf())
        assert.equals(0, #doc.page(3).annots)
        assert.is_nil(legacy.staged)
    end)

    it("round-trips page coordinates through the sidecar", function()
        local p = new_pencil({ view = single_page_view(1, 2, 0) })
        local s = draw(p, 1, { { x = 3, y = 5 } })
        local back = p:strokeFromSaved(p:strokeToSaveable(s))
        assert.same(s.page_points, back.page_points)
        assert.equals(2, back.page_zoom)
    end)
end)

describe("PDF export: ink width (real main.lua)", function()
    it("divides the width by the zoom the stroke was drawn at", function()
        local p = new_pencil({ view = single_page_view(1, 4, 0) })
        local opts = p:strokeToInkOpts({ tool = "pen", width = 6, page_zoom = 2 })
        assert.equals(3, opts.width)
    end)

    it("falls back to the live zoom for strokes without a recorded one", function()
        local p = new_pencil({ view = single_page_view(1, 2, 0) })
        assert.equals(3, p:strokeToInkOpts({ tool = "pen", width = 6 }).width)
    end)

    it("leaves the width alone when no zoom is usable", function()
        local p = new_pencil()
        p.view = { state = { zoom = 0 } }
        assert.equals(6, p:strokeToInkOpts({ tool = "pen", width = 6 }).width)
    end)

    it("uses reduced opacity for the highlighter", function()
        local p = new_pencil()
        local opts = p:strokeToInkOpts({ tool = "highlighter", color = fakeColor(255, 255, 51), width = 12 })
        assert.equals(0.4, opts.opacity)
        assert.same({ r = 255, g = 255, b = 51 }, opts.color)
    end)
end)

describe("PDF export: staged until written (real main.lua)", function()
    it("doesn't mark a stroke embedded, or save it as embedded, before the write", function()
        local p = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } })
        p:autoSaveInkToPdf()
        assert.is_true(s.staged)
        assert.is_nil(s.embedded)
        assert.is_nil(p:strokeToSaveable(s).embedded)
        assert.is_nil(p:strokeToSaveable(s).staged)
    end)

    it("promotes staged strokes once the close write succeeds", function()
        local p, doc = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } })
        p:autoSaveInkToPdf()
        assert.is_true(p:flushPdfEdits())
        p:settleStagedStrokes(not p._pdf_dirty)
        assert.is_true(s.embedded)
        assert.is_nil(s.staged)
        assert.equals(1, doc.writes)
    end)

    it("rolls back manually and auto-saved strokes alike when the write fails", function()
        local doc = new_doc({ write_fails = true })
        local p = new_pencil({ doc = doc })
        local manual = draw(p, 1, { { x = 1, y = 1 } })
        p:saveCurrentPageToPdf()
        local auto = draw(p, 2, { { x = 2, y = 2 } })
        p:autoSaveInkToPdf()
        assert.is_true(manual.staged)
        assert.is_false(p:flushPdfEdits())
        p:settleStagedStrokes(not p._pdf_dirty)
        for _, s in ipairs({ manual, auto }) do
            assert.is_nil(s.embedded)
            assert.is_nil(s.staged)
        end
    end)

    it("replaces its own earlier copy when a rolled-back stroke is saved again", function()
        local p, doc = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } })
        p:autoSaveInkToPdf()
        local tag = s.annot_id
        p:settleStagedStrokes(false)  -- write "failed", but the ink is still there
        p:autoSaveInkToPdf()
        assert.equals(tag, s.annot_id)
        assert.same({ tag }, ink_tags(doc, 1))
    end)

    it("doesn't stage a stroke twice", function()
        local p, doc = new_pencil()
        draw(p, 1, { { x = 1, y = 1 } })
        p:saveCurrentPageToPdf()
        assert.equals(0, p:autoSaveInkToPdf())
        assert.equals(1, #ink_tags(doc, 1))
    end)
end)

describe("PDF export: only our own ink is deleted (real main.lua)", function()
    it("auto-save leaves ink from another device on the same page", function()
        local doc = new_doc()
        add_ink(doc, 1, "kop-ink-from-device-a")
        local p = new_pencil({ doc = doc })
        draw(p, 1, { { x = 1, y = 1 } })
        p:autoSaveInkToPdf()
        assert.equals(2, #ink_tags(doc, 1))
        assert.equals("kop-ink-from-device-a", ink_tags(doc, 1)[1])
    end)

    it("erasing a stroke deletes only that stroke's annotation", function()
        local doc = new_doc()
        add_ink(doc, 1, "kop-ink-from-device-a")
        add_ink(doc, 1, "foreign-app-ink")
        local p = new_pencil({ doc = doc })
        local s = draw(p, 1, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-mine" })
        add_ink(doc, 1, "kop-ink-mine")
        table.remove(p.strokes, 1)
        p:commitErase({ s })
        assert.same({ "kop-ink-from-device-a", "foreign-app-ink" }, ink_tags(doc, 1))
        assert.is_nil(s.embedded)
        assert.is_nil(s.annot_id)
        assert.is_true(p._pdf_dirty)
    end)

    it("eraseAtPoint leaves the PDF alone until the gesture is committed", function()
        local doc = new_doc()
        local p = new_pencil({ doc = doc })
        draw(p, 1, { { x = 5, y = 5 } }, { embedded = true, annot_id = "kop-ink-mine" })
        add_ink(doc, 1, "kop-ink-mine")
        local deleted = p:eraseAtPoint(5, 5, 1)
        assert.equals(1, #deleted)
        assert.equals(1, #ink_tags(doc, 1))
        p:commitErase(deleted)
        assert.equals(0, #ink_tags(doc, 1))
    end)
end)

describe("PDF export: undo and clear remove the ink (real main.lua)", function()
    it("undoing a saved stroke removes its annotation", function()
        local p, doc = new_pencil()
        draw(p, 1, { { x = 1, y = 1 } })
        table.insert(p.undo_stack, { type = "add", stroke_idx = 1 })
        p:saveCurrentPageToPdf()
        assert.equals(1, #ink_tags(doc, 1))
        p:undoLastStroke()
        assert.equals(0, #ink_tags(doc, 1))
        assert.equals(0, #p.strokes)
    end)

    it("clear page removes its ink, and undo brings strokes back as overlay", function()
        local p, doc = new_pencil()
        p.getCurrentPage = function() return 1 end
        local s = draw(p, 1, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-a" })
        add_ink(doc, 1, "kop-ink-a")
        p:clearPageStrokes()
        assert.equals(0, #ink_tags(doc, 1))
        p:undoLastStroke()
        assert.equals(1, #p.strokes)
        assert.is_nil(s.embedded)
        assert.is_nil(s.annot_id)
    end)

    it("clear all removes the ink on every page", function()
        local p, doc = new_pencil()
        draw(p, 1, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-a" })
        draw(p, 2, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-b" })
        add_ink(doc, 1, "kop-ink-a")
        add_ink(doc, 2, "kop-ink-b")
        add_ink(doc, 2, "kop-ink-other-device")
        p:clearAllStrokes()
        assert.same({}, ink_tags(doc, 1))
        assert.same({ "kop-ink-other-device" }, ink_tags(doc, 2))
    end)
end)

describe("PDF export: manual save (real main.lua)", function()
    before_each(function()
        for i = #shown, 1, -1 do shown[i] = nil end
    end)

    local function highlight_on(page)
        return { annotations = { { page = page, drawer = "lighten", pboxes = { { x = 1, y = 2, w = 3, h = 4 } } } } }
    end

    it("explains that non-PDF paging documents aren't supported", function()
        local p = new_pencil({ doc = new_doc({ is_pdf = false }) })
        assert.is_false(p:isPdfDocument())
        p:saveCurrentPageToPdf()
        assert.equals("Saving annotations to the file is only supported for PDF documents.", shown[1].text)
    end)

    it("writes highlights with KOReader's saveHighlight", function()
        local p, doc = new_pencil({ annotation = highlight_on(1) })
        p.getCurrentPage = function() return 1 end
        p:saveCurrentPageToPdf()
        assert.equals(1, doc.highlights_saved)
    end)

    it("doesn't duplicate a highlight already in the PDF", function()
        local p, doc = new_pencil({ annotation = highlight_on(1) })
        p.getCurrentPage = function() return 1 end
        p:saveCurrentPageToPdf()
        p:saveCurrentPageToPdf()
        assert.equals(1, doc.highlights_saved)
    end)

    it("leaves highlights to KOReader when it writes them into the PDF itself", function()
        local p, doc = new_pencil({
            annotation = highlight_on(1),
            highlight = { highlight_write_into_pdf = true },
        })
        p.getCurrentPage = function() return 1 end
        p:saveCurrentPageToPdf()
        assert.equals(0, doc.highlights_saved)
    end)
end)

-- A deletion queued by a session that ended before its close write, as
-- loadStrokes would restore it.
local function leftover(p, tag, page)
    p.pending_ink_deletes[tag] = page
    p._unapplied_ink_deletes = p._unapplied_ink_deletes or {}
    p._unapplied_ink_deletes[tag] = page
end

describe("PDF export: deletions survive a crash (real main.lua)", function()
    it("doesn't revisit pages this session already cleaned when closing", function()
        local p, doc = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-mine" })
        add_ink(doc, 1, "kop-ink-mine")
        table.remove(p.strokes, 1)
        p:commitErase({ s })
        local opens = doc.opens
        p:onCloseDocument()
        assert.equals(opens, doc.opens)
    end)

    it("queues an erased stroke's tag until the close write", function()
        local p, doc = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-mine" })
        add_ink(doc, 1, "kop-ink-mine")
        table.remove(p.strokes, 1)
        p:commitErase({ s })
        assert.same({ ["kop-ink-mine"] = 1 }, p.pending_ink_deletes)
        p:onCloseDocument()
        assert.equals(1, doc.writes)
        assert.same({}, p.pending_ink_deletes)
    end)

    it("finishes a deletion an interrupted session left in the file", function()
        local doc = new_doc()
        add_ink(doc, 1, "kop-ink-erased-before-crash")
        add_ink(doc, 1, "kop-ink-from-device-a")
        local p = new_pencil({ doc = doc })
        leftover(p, "kop-ink-erased-before-crash", 1)
        assert.equals(1, p:applyPendingInkDeletes())
        assert.same({ "kop-ink-from-device-a" }, ink_tags(doc, 1))
        p:onCloseDocument()
        assert.equals(1, doc.writes)
        assert.same({}, p.pending_ink_deletes)
    end)

    it("keeps the queue when the close write fails", function()
        local doc = new_doc({ write_fails = true })
        add_ink(doc, 1, "kop-ink-x")
        local p = new_pencil({ doc = doc })
        leftover(p, "kop-ink-x", 1)
        p:onCloseDocument()
        assert.same({ ["kop-ink-x"] = 1 }, p.pending_ink_deletes)
    end)

    it("keeps the queue when the file can't be written at all", function()
        local p = new_pencil({ doc = new_doc({ read_only = true }) })
        leftover(p, "kop-ink-x", 1)
        p:onCloseDocument()
        assert.same({ ["kop-ink-x"] = 1 }, p.pending_ink_deletes)
    end)

    it("clears a queued tag that is no longer in the file", function()
        local p, doc = new_pencil()
        leftover(p, "kop-ink-gone", 1)
        p:onCloseDocument()
        assert.equals(0, doc.writes)
        assert.same({}, p.pending_ink_deletes)
    end)

    it("round-trips the queue through the sidecar file", function()
        local path = os.tmpname()
        local p = new_pencil()
        p.saveStrokes = Pencil.saveStrokes
        p.getStrokesFilePath = function() return path end
        p.strokes_file_too_new = false
        p.strokes_loaded = true
        draw(p, 1, { { x = 1, y = 1 } })
        p.pending_ink_deletes = { ["kop-ink-a"] = 2 }
        -- saveStrokes requires these at call time, after the stub loader is gone.
        local real_util, real_dump = package.loaded["util"], package.loaded["dump"]
        package.loaded["util"] = { makePath = function() return true end }
        package.loaded["dump"] = dump
        p:saveStrokes()
        package.loaded["util"], package.loaded["dump"] = real_util, real_dump
        local q = new_pencil()
        q.migrateStrokesFileIfNeeded = function() return path end
        q.strokes_file_too_new = false
        q:loadStrokes()
        os.remove(path)
        assert.same({ ["kop-ink-a"] = 2 }, q.pending_ink_deletes)
        -- Loaded deletions haven't been applied to this session's document yet.
        assert.same({ ["kop-ink-a"] = 2 }, q._unapplied_ink_deletes)
        assert.equals(1, #q.strokes)
    end)

    it("embeds auto-saved ink on close", function()
        local p, doc = new_pencil({ auto_save = true })
        local s = draw(p, 1, { { x = 1, y = 1 } })
        p:onCloseDocument()
        assert.is_true(s.embedded)
        assert.equals(1, doc.writes)
    end)
end)

describe("PDF export: erasing a highlight (real main.lua)", function()
    local function reader_with_highlight(write_into_pdf)
        local doc = new_doc()
        local item = { page = 1, drawer = "lighten", pos0 = 0, pos1 = 1,
                       pboxes = { { x = 1, y = 2, w = 3, h = 4 } } }
        local annotation = { annotations = { item } }
        local highlight = {
            highlight_write_into_pdf = write_into_pdf,
            -- Like ReaderHighlight:deleteHighlight: the PDF copy is only
            -- removed when "write highlights into PDF" is on.
            deleteHighlight = function(self, index)
                local it = annotation.annotations[index]
                if self.highlight_write_into_pdf then doc:deleteHighlight(it.page, it) end
                table.remove(annotation.annotations, index)
            end,
        }
        local p = new_pencil({ doc = doc, annotation = annotation, highlight = highlight })
        p.findHighlightAtScreenPos = function() return 1 end
        table.insert(doc.page(1).annots, { page = doc.page(1), type = PDF_ANNOT_HIGHLIGHT })
        return p, doc
    end

    it("removes a highlight the manual save put in the PDF", function()
        local p, doc = reader_with_highlight(false)
        assert.is_true(p:eraseHighlightAtScreenPos(5, 5))
        assert.equals(0, #doc.page(1).annots)
    end)

    it("doesn't delete twice when KOReader already removed it", function()
        local p, doc = reader_with_highlight(true)
        assert.is_true(p:eraseHighlightAtScreenPos(5, 5))
        assert.equals(0, #doc.page(1).annots)
        assert.equals(1, doc.highlights_deleted)
    end)
end)

describe("PDF export: only real .pdf files (real main.lua)", function()
    before_each(function()
        for i = #shown, 1, -1 do shown[i] = nil end
    end)

    -- XPS, CBZ, FB2, ... open with PdfDocument too, so is_pdf is true.
    local function xps_pencil(extra)
        local opts = { doc = new_doc({ not_pdf_file = true }) }
        for k, v in pairs(extra or {}) do opts[k] = v end
        return new_pencil(opts)
    end

    it("doesn't treat other MuPDF formats as PDFs", function()
        local p = xps_pencil()
        assert.is_false(p:isPdfDocument())
        p:saveCurrentPageToPdf()
        assert.equals("Saving annotations to the file is only supported for PDF documents.", shown[1].text)
    end)

    it("never walks a non-PDF page when a highlight is erased", function()
        local item = { page = 1, drawer = "lighten", pboxes = { { x = 1, y = 2, w = 3, h = 4 } } }
        local annotation = { annotations = { item } }
        local p = xps_pencil({
            annotation = annotation,
            highlight = { deleteHighlight = function() table.remove(annotation.annotations, 1) end },
        })
        p.findHighlightAtScreenPos = function() return 1 end
        assert.is_true(p:eraseHighlightAtScreenPos(5, 5))
        assert.equals(0, p.ui.document.opens)
    end)

    it("records no page coordinates outside an exportable PDF", function()
        local s = draw(xps_pencil(), 1, { { x = 1, y = 1 } })
        assert.is_nil(s.page_points)
    end)
end)

describe("PDF export: failed MuPDF setters (real main.lua)", function()
    after_each(function() W.failing = {} end)

    for _, setter in ipairs({ "ink_list", "color", "border_width", "opacity", "contents", "update" }) do
        it("keeps the stroke as overlay ink when " .. setter .. " fails", function()
            W.failing[setter] = true
            local p, doc = new_pencil()
            local s = draw(p, 1, { { x = 1, y = 1 } })
            assert.equals(0, p:autoSaveInkToPdf())
            assert.is_nil(s.staged)
            assert.is_nil(s.annot_id)
            assert.equals(0, #doc.page(1).annots)  -- the half-built one is gone
        end)
    end
end)

describe("PDF export: reflow (real main.lua)", function()
    it("doesn't record page coordinates for ink drawn while reflowed", function()
        local doc = new_doc({ reflow = true })
        local p = new_pencil({ doc = doc })
        local s = draw(p, 1, { { x = 1, y = 1 } })
        assert.is_false(s.page_points)
        -- Not later either, once reflow is off.
        doc.configurable.text_wrap = 0
        assert.is_false(p:capturePagePoints(s))
        assert.equals(0, p:autoSaveInkToPdf())
    end)

    it("remembers that through the sidecar", function()
        local p = new_pencil({ doc = new_doc({ reflow = true }) })
        local s = draw(p, 1, { { x = 1, y = 1 } })
        local back = p:strokeFromSaved(p:strokeToSaveable(s))
        assert.is_false(back.page_points)
    end)

    it("waits to backfill an older stroke until reflow is off", function()
        local doc = new_doc({ reflow = true })
        local p = new_pencil({ doc = doc })
        local legacy = { page = 1, points = { { x = 1, y = 1 } } }
        assert.is_false(p:capturePagePoints(legacy))
        assert.is_nil(legacy.page_points)
        doc.configurable.text_wrap = 0
        assert.is_true(p:capturePagePoints(legacy))
    end)
end)

describe("PDF export: batched per page (real main.lua)", function()
    it("opens each page once and resets the tile cache once", function()
        local p, doc = new_pencil()
        for i = 1, 3 do draw(p, 1, { { x = i, y = i } }) end
        p.view = single_page_view(2, 1, 0)
        p.ui.view = p.view
        for i = 1, 2 do draw(p, 2, { { x = i, y = i } }) end
        assert.equals(5, p:autoSaveInkToPdf())
        assert.equals(2, doc.opens)
        assert.equals(1, doc.tile_resets)
        assert.equals(3, #ink_tags(doc, 1))
        assert.equals(2, #ink_tags(doc, 2))
    end)
end)

describe("PDF export: multi-page highlights (real main.lua)", function()
    local function spanning_highlight()
        return {
            page = 1, drawer = "lighten", pos0 = { page = 1 }, pos1 = { page = 2 },
            ext = {
                [1] = { pboxes = { { x = 1, y = 2, w = 3, h = 4 } } },
                [2] = { pboxes = { { x = 5, y = 6, w = 7, h = 8 } } },
            },
        }
    end

    -- Mirrors ReaderHighlight:getSavedExtendedHighlightPage.
    local function stock_highlight(extra)
        local rh = {
            view = { highlight = { saved_color = "yellow" } },
            getSavedExtendedHighlightPage = function(self, highlight, page)
                return {
                    drawer = highlight.drawer,
                    color = highlight.color or self.view.highlight.saved_color,
                    page = highlight.page,
                    pos0 = highlight.ext[page].pos0,
                    pos1 = highlight.ext[page].pos1,
                    pboxes = highlight.ext[page].pboxes,
                }
            end,
        }
        for k, v in pairs(extra or {}) do rh[k] = v end
        return rh
    end

    it("saves the part on the current page and keeps MuPDF's adjusted boxes", function()
        local item = spanning_highlight()
        local p, doc = new_pencil({ annotation = { annotations = { item } }, highlight = stock_highlight() })
        p.getCurrentPage = function() return 2 end
        p:saveCurrentPageToPdf()
        assert.equals(1, #doc.saved_parts)
        assert.equals(2, doc.saved_parts[1].page)
        assert.is_true(item.ext[2].pboxes[1].adjusted)
        assert.is_nil(item.ext[1].pboxes[1].adjusted)
        -- KOReader's saved highlight colour, not MuPDF's default.
        assert.equals("yellow", doc.saved_parts[1].item.color)
    end)

    it("erases the highlight's copy on every page it spans", function()
        local item = spanning_highlight()
        local annotation = { annotations = { item } }
        local p, doc = new_pencil({
            annotation = annotation,
            highlight = stock_highlight({ deleteHighlight = function() table.remove(annotation.annotations, 1) end }),
        })
        for pg = 1, 2 do
            table.insert(doc.page(pg).annots, { page = doc.page(pg), type = PDF_ANNOT_HIGHLIGHT })
        end
        p.findHighlightAtScreenPos = function() return 1 end
        assert.is_true(p:eraseHighlightAtScreenPos(5, 5))
        assert.equals(0, #doc.page(1).annots)
        assert.equals(0, #doc.page(2).annots)
    end)
end)

-- A group over the given strokes (already in p.strokes) with its recognized text.
local function add_group(p, indices, text)
    local g = { id = "g" .. (#p.annotation_groups + 1), page = p.strokes[indices[1]].page,
                stroke_indices = indices, transcription = text }
    table.insert(p.annotation_groups, g)
    return g
end

local function ink_contents(doc, pageno)
    local out = {}
    for _, a in ipairs(doc.page(pageno).annots) do
        if a.type == PDF_ANNOT_INK then out[#out + 1] = a.contents end
    end
    return out
end

describe("PDF export: annotation text as comment (strokes file v5)", function()
    it("puts a group's transcription above the tag, on one stroke only", function()
        local p, doc = new_pencil()
        local a = draw(p, 1, { { x = 1, y = 1 } })
        local b = draw(p, 1, { { x = 2, y = 2 } })
        add_group(p, { 1, 2 }, "  hello\r\nworld  ")
        p:autoSaveInkToPdf()
        local c = ink_contents(doc, 1)
        assert.equals("hello\nworld\n" .. a.annot_id, c[1])
        assert.equals(b.annot_id, c[2])  -- the other stroke keeps the bare tag
    end)

    it("writes just the tag when there is no (or only blank) text", function()
        local p, doc = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } })
        add_group(p, { 1 }, "   ")
        p:autoSaveInkToPdf()
        assert.same({ s.annot_id }, ink_contents(doc, 1))
    end)

    it("still erases an annotation whose /Contents carries text", function()
        local p, doc = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } })
        add_group(p, { 1 }, "note")
        p:autoSaveInkToPdf()
        p:settleStagedStrokes(true)
        assert.equals(1, p:deleteEmbeddedAnnotationsFor({ s }))
        assert.equals(0, #ink_contents(doc, 1))
        assert.is_nil(s.embedded_text)
    end)

    it("leaves other apps' ink alone even if its note ends like our text", function()
        local p, doc = new_pencil()
        add_ink(doc, 1, "someone else's note")
        local s = draw(p, 1, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-mine" })
        add_ink(doc, 1, "kop-ink-mine")
        assert.equals(1, p:deleteEmbeddedAnnotationsFor({ s }))
        assert.same({ "someone else's note" }, ink_contents(doc, 1))
    end)

    it("re-embeds an embedded stroke when its text appears or changes", function()
        local p, doc = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } })
        local g = add_group(p, { 1 }, nil)
        p:autoSaveInkToPdf(); p:settleStagedStrokes(true)
        assert.equals(0, p:autoSaveInkToPdf())  -- nothing changed: nothing to do

        g.transcription = "first"
        assert.equals(1, p:autoSaveInkToPdf()); p:settleStagedStrokes(true)
        assert.same({ "first\n" .. s.annot_id }, ink_contents(doc, 1))
        assert.equals("first", s.embedded_text)
        assert.equals(0, p:autoSaveInkToPdf())

        g.transcription = "second"
        assert.equals(1, p:autoSaveInkToPdf()); p:settleStagedStrokes(true)
        assert.same({ "second\n" .. s.annot_id }, ink_contents(doc, 1))  -- replaced, not duplicated

        g.transcription = nil
        assert.equals(1, p:autoSaveInkToPdf()); p:settleStagedStrokes(true)
        assert.same({ s.annot_id }, ink_contents(doc, 1))
        assert.is_nil(s.embedded_text)
    end)

    it("moves the text to another stroke when its carrier is erased", function()
        local p, doc = new_pencil()
        local a = draw(p, 1, { { x = 1, y = 1 } })
        local b = draw(p, 1, { { x = 2, y = 2 } })
        add_group(p, { 1, 2 }, "kept")
        p:autoSaveInkToPdf(); p:settleStagedStrokes(true)
        p:deleteEmbeddedAnnotationsFor({ a })
        a.page = nil  -- the real eraser drops the stroke; keep it out of the next save
        p.annotation_groups[1].stroke_indices = { 2 }
        assert.equals(1, p:autoSaveInkToPdf())
        assert.same({ "kept\n" .. b.annot_id }, ink_contents(doc, 1))
    end)

    it("doesn't claim the text is in the file when the write fails, and retries", function()
        local doc = new_doc({ write_fails = true })
        local p = new_pencil({ doc = doc })
        local s = draw(p, 1, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-old" })
        add_ink(doc, 1, "kop-ink-old")
        add_group(p, { 1 }, "text")
        p:autoSaveInkToPdf()
        p:flushPdfEdits()
        p:settleStagedStrokes(false)
        assert.is_nil(s.embedded_text)
        assert.is_nil(s._staged_text)
        assert.equals(1, p:autoSaveInkToPdf())  -- retried next time
    end)

    it("puts a refreshed stroke back to overlay if its new copy can't be built", function()
        local p, doc = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } }, { embedded = true, annot_id = "kop-ink-old" })
        add_ink(doc, 1, "kop-ink-old")
        add_group(p, { 1 }, "text")
        W.failing.contents = true
        p:autoSaveInkToPdf()
        W.failing.contents = nil
        assert.is_nil(s.embedded)  -- old copy is gone, so draw it as overlay again
        assert.equals(0, #ink_contents(doc, 1))
        assert.is_true(p._pdf_dirty)  -- the deletion still gets written
    end)

    it("persists the embedded text and transcription fields", function()
        local p = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 1 } }, {
            embedded = true, embedded_text = "x", transcription = "x",
            transcription_group_id = "g1", transcription_language = "en_US",
            transcription_datetime = 5, transcription_engine = "manual",
        })
        local saved = p:strokeToSaveable(s)
        assert.equals("x", saved.et)
        assert.equals("manual", saved.transcription_engine)
        local back = p:strokeFromSaved(saved)
        assert.equals("x", back.embedded_text)
        assert.equals("g1", back.transcription_group_id)
        assert.equals("en_US", back.transcription_language)
        assert.equals(5, back.transcription_datetime)
    end)
end)

describe("strokeToSaveable: packed points cache", function()
    it("packs once, and again only when points were added", function()
        local p = new_pencil()
        local s = draw(p, 1, { { x = 1, y = 2 }, { x = 3, y = 4 } })
        assert.equals("1 2 3 4", p:strokeToSaveable(s).p)
        s.points[1].x = 99          -- committed points never change; a cache hit proves no repack
        assert.equals("1 2 3 4", p:strokeToSaveable(s).p)
        table.insert(s.points, { x = 5, y = 6 })
        assert.equals("99 2 3 4 5 6", p:strokeToSaveable(s).p)
    end)
end)

-- rebuildAnnotationGroups (real implementation): what an erase may touch.
describe("rebuildAnnotationGroups carries unchanged groups over", function()
    local calls

    -- A pencil with the real grouping code and spies for the costly side effects.
    local function grouped_pencil()
        local p = new_pencil()
        calls = {}
        for _, name in ipairs({ "rebuildAnnotationGroups", "assignStrokeToGroup" }) do
            p[name] = Pencil[name]
        end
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
        p:setAnnotationGroupText(A, "note A")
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
        local p, A, B = grouped_pencil()
        erase(p, p.strokes[4])
        calls = {}
        p:rebuildAnnotationGroups()
        assert.equals(2, #p.annotation_groups)
        assert.is_true(rawequal(A, p.annotation_groups[1]))
        assert.equals("a.jpg", A.image_path)
        assert.equals("note A", A.transcription)
        assert.equals("A-bm", A.bookmark_datetime)
        assert.equals("/xp/a", A.xpointer)
        for _, c in ipairs(calls) do assert.is_nil(c:find(A.id, 1, true), c) end
    end)

    it("keeps the id and text of a group that lost a stroke, refreshing only it", function()
        local p, A, B = grouped_pencil()
        p:setAnnotationGroupText(B, "note B")
        local id = B.id
        erase(p, p.strokes[4])
        calls = {}
        p:rebuildAnnotationGroups()
        local nb = p.annotation_groups[2]
        assert.is_true(rawequal(B, nb))
        assert.equals(id, nb.id)
        assert.equals("note B", nb.transcription)
        assert.same({ 3 }, nb.stroke_indices)
        assert.equals(1, count("removeGroupImage:" .. id))
        assert.equals(1, count("scheduleGroupImageCapture:" .. id))
        assert.equals(1, count("markGroupDirty:" .. id))
        assert.equals(1, count("purgeOrphanImages"))
    end)

    it("drops a group with no ink left, and its bookmark", function()
        local p, A, B = grouped_pencil()
        erase(p, p.strokes[3], p.strokes[4])
        calls = {}
        p:rebuildAnnotationGroups()
        assert.equals(1, #p.annotation_groups)
        assert.equals(1, count("removeGroupBookmark:" .. B.id))
        assert.equals(1, count("cancelGroupImageCapture:" .. B.id))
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

    it("gives the text back to a group recreated by undo", function()
        local p, A, B = grouped_pencil()
        p:setAnnotationGroupText(B, "note B")
        local gone = { p.strokes[3], p.strokes[4] }
        erase(p, gone[1], gone[2])
        p:rebuildAnnotationGroups()
        assert.equals(1, #p.annotation_groups)
        for _, s in ipairs(gone) do table.insert(p.strokes, s) end  -- undo of the erase
        p:rebuildPageIndex()
        p:rebuildAnnotationGroups()
        assert.equals(2, #p.annotation_groups)
        local back
        for _, g in ipairs(p.annotation_groups) do if g.bbox.x0 > 500 then back = g end end
        assert.equals("note B", back.transcription)
        assert.equals(back.id, gone[1].transcription_group_id)
    end)

    it("tags strokes with their group so a later rebuild can match them", function()
        local p, A, B = grouped_pencil()
        assert.equals(A.id, p.strokes[1]._gid)
        assert.equals(B.id, p.strokes[4]._gid)
        p.strokes[1]._gid = nil
        p:tagGroupStrokes(A)
        assert.equals(A.id, p.strokes[1]._gid)
    end)
end)

describe("getGroupCurrentPage caches XPointer resolution", function()
    local function rolling_pencil()
        local p, doc = new_pencil()
        local calls = 0
        doc.getPageFromXPointer = function(_, xp) calls = calls + 1; return xp == "bad" and error("x") or tonumber(xp) end
        p.ui.rolling = {}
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

    it("invalidates on position and page updates", function()
        local p, calls = rolling_pencil()
        p.flushDeferredWork = function() end
        p.flushPendingEraseToPdf = function() end
        p.backfillMissingImages = function() end
        local g = { page = 1, xpointer = "7" }
        p:getGroupCurrentPage(g, 0)
        p:onUpdatePos()
        p:getGroupCurrentPage(g, 0)
        p:onPageUpdate(1)
        p:getGroupCurrentPage(g, 0)
        assert.equals(3, calls())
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
        local idx = p.page_strokes[page or 1] or {}
        return p:paintInkLayered(target, page or 1, idx, stale, 0)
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
        assert.is_true(p._ink_layer_ok)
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

    it("redraws when ink is added, erased, undone or embedded", function()
        local p = layer_pencil()
        local a = draw(p, 1, { { x = 1, y = 1 }, { x = 5, y = 5 } })
        paint(p)
        local n = #drawn
        local b = draw(p, 1, { { x = 9, y = 9 }, { x = 12, y = 12 } })    -- added
        paint(p)
        assert.equals(n + 2, #drawn); n = #drawn
        table.remove(p.strokes, 2); p:rebuildPageIndex()                  -- erased
        paint(p)
        assert.equals(n + 1, #drawn); n = #drawn
        a.embedded = true                                                  -- now in the PDF
        paint(p)
        assert.equals(n, #drawn)  -- nothing left to draw, nothing drawn
        assert.is_true(paint(p))
    end)

    it("redraws when a stroke being drawn gains points, night mode flips or the page changes", function()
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
        p:paintInkLayered(target, 2, p.page_strokes[2], nil, 0)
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
        assert.is_true(p:inkLayerSupported())  -- the self-test blits once, up front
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
        assert.is_nil(rawget(p, "_ink_layer"))
    end)

    it("is not used unless enabled", function()
        local p = layer_pencil()
        p.ink_layer_cache = false
        local called = false
        p.paintInkLayered = function() called = true; return true end
        p.annotation_groups = {}
        p.backfillGroupXPointers = function() end
        p.paintTo(p, target, 0, 0)
        assert.is_false(called)
    end)
end)
