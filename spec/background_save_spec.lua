-- Tests for the strokes file write (atomic) and the background save (a forked
-- child writes the file; the parent only forks, polls and collects the result).
-- Loads the real main.lua with KOReader modules stubbed out, like save_spec.
-- Run with: busted spec/background_save_spec.lua

package.path = "pencil.koplugin/?.lua;" .. package.path

local lfs = require("lfs")

local function permissive()
    return setmetatable({}, {
        __index = function() return permissive() end,
        __call = function() return permissive() end,
    })
end

-- Just enough of KOReader's dump for the tests: sorted keys, plain values.
local function dump(value)
    local t = type(value)
    if t == "table" then
        local keys = {}
        for k in pairs(value) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        local out = {}
        for _, k in ipairs(keys) do
            out[#out + 1] = "[" .. dump(k) .. "]=" .. dump(value[k])
        end
        return "{" .. table.concat(out, ",") .. "}"
    elseif t == "string" then
        return string.format("%q", value)
    end
    return tostring(value)
end

-- A stand-in for ffi/util whose "child" runs right away, in this process.
local fake = { forks = 0, waited = false, child_running = false }
fake.template = function(s) return s end
function fake.runInSubProcess(func)
    if fake.fork_fails then return false, "fork failed" end
    fake.forks = fake.forks + 1
    fake.pipe = nil
    func(4242, "write-fd", nil)
    return 4242, "read-fd"
end
function fake.writeToFD(_, data) fake.pipe = data end
function fake.readAllFromFD() local d = fake.pipe; fake.pipe = nil; return d or "" end
function fake.isSubProcessDone(_, wait)
    if wait then fake.waited = true; fake.child_running = false; return true end
    return not fake.child_running
end

local scheduled, unscheduled = {}, {}

local current_dump = dump
local function loadPencil()
    for _, name in ipairs({
        "ffi/blitbuffer", "ui/widget/container/centercontainer", "datastorage",
        "device", "dispatcher", "ui/widget/container/framecontainer", "ui/geometry",
        "ui/gesturerange", "ui/widget/horizontalgroup", "ui/widget/horizontalspan",
        "ui/widget/verticalgroup", "ui/widget/verticalspan", "ui/size",
        "ui/widget/infomessage", "ui/widget/container/widgetcontainer", "ui/time",
    }) do
        package.loaded[name] = permissive()
    end
    package.loaded["ffi/util"] = fake
    package.loaded["ui/uimanager"] = {
        scheduleIn = function(_, _, fn) scheduled[#scheduled + 1] = fn end,
        unschedule = function(_, fn) unscheduled[#unscheduled + 1] = fn end,
    }
    package.loaded["libs/libkoreader-lfs"] = lfs
    package.loaded["util"] = {
        makePath = function(path)
            os.execute("mkdir -p '" .. path .. "'")
            return lfs.attributes(path, "mode") == "directory"
        end,
    }
    package.loaded["dump"] = function(v) return current_dump(v) end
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

-- Modules the plugin pulls in that vary between branches: any ui/* widget
-- that isn't on the path is a stand-in.
table.insert(package.searchers or package.loaders, function(name)
    if name:match("^ui/") then
        return function() return permissive() end
    end
end)

local Pencil = loadPencil()

local function ink(n)
    local strokes = {}
    for i = 1, n do
        strokes[i] = { page = 1, tool = "pen", points = { { x = i, y = i }, { x = i + 1, y = i + 1 } } }
    end
    return strokes
end

local function makePencil(sidecar, strokes)
    local settings = { values = {}, doc_sidecar_dir = sidecar }
    function settings:saveSetting(key, value) self.values[key] = value end
    local p = setmetatable({
        ui = { doc_settings = settings },
        strokes = strokes,
        annotation_groups = {},
        strokes_loaded = true,
        deferred = 0,
    }, { __index = Pencil })
    function p:scheduleDeferredWork() self.deferred = self.deferred + 1 end
    return p
end

local function read(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function strokesInFile(path)
    return #dofile(path).strokes
end

describe("writeStrokesFile", function()
    local root, file
    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        file = root .. "/pencil_strokes.lua"
    end)
    after_each(function()
        current_dump = dump
        os.execute("rm -rf '" .. root .. "'")
    end)

    it("writes the data and leaves no temporary file", function()
        assert.is_true(Pencil.writeStrokesFile(file, { version = 5, strokes = {} }))
        assert.equals("return " .. dump({ version = 5, strokes = {} }), read(file))
        assert.is_nil(lfs.attributes(file .. ".tmp", "mode"))
    end)

    it("keeps the previous file intact when serializing fails halfway", function()
        local f = assert(io.open(file, "w"))
        f:write("return { old = true }")
        f:close()
        current_dump = function() error("boom") end
        local ok, err = Pencil.writeStrokesFile(file, {})
        assert.is_false(ok)
        assert.truthy(tostring(err):find("boom"))
        assert.equals("return { old = true }", read(file))
        assert.is_nil(lfs.attributes(file .. ".tmp", "mode"))
    end)

    it("fails cleanly when the folder can't be written", function()
        local ok = Pencil.writeStrokesFile(root .. "/missing/pencil_strokes.lua", {})
        assert.is_false(ok)
    end)
end)

describe("saveStrokesInBackground", function()
    local root, sidecar, file
    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        sidecar = root .. "/book.sdr"
        file = sidecar .. "/pencil_strokes.lua"
        fake.forks, fake.waited, fake.child_running, fake.fork_fails = 0, false, false, nil
        fake.pipe = nil
        scheduled, unscheduled = {}, {}
        current_dump = dump
    end)
    after_each(function() os.execute("rm -rf '" .. root .. "'") end)

    it("writes the file from the child and records it once the child is collected", function()
        local p = makePencil(sidecar, ink(3))
        p:saveStrokesInBackground()
        assert.equals(1, fake.forks)
        assert.equals(3, strokesInFile(file))                  -- the child wrote it
        assert.is_nil(p.ui.doc_settings.values["pencil_strokes_path"])  -- not collected yet
        assert.is_not_nil(p._save_job)
        assert.equals(1, #scheduled)                            -- polling
        scheduled[1]()
        assert.is_nil(p._save_job)
        assert.equals(file, p.ui.doc_settings.values[next(p.ui.doc_settings.values)])
        assert.equals(0, p.deferred)
    end)

    it("keeps polling while the child is still running", function()
        local p = makePencil(sidecar, ink(1))
        fake.child_running = true
        p:saveStrokesInBackground()
        scheduled[1]()
        assert.is_not_nil(p._save_job)
        assert.equals(2, #scheduled)
        fake.child_running = false
        scheduled[2]()
        assert.is_nil(p._save_job)
    end)

    it("runs one child at a time and saves again afterwards", function()
        local p = makePencil(sidecar, ink(1))
        fake.child_running = true
        p:saveStrokesInBackground()
        p:saveStrokesInBackground()
        p:saveStrokesInBackground()
        assert.equals(1, fake.forks)
        fake.child_running = false
        scheduled[1]()
        assert.equals(1, p.deferred)  -- a new deferred save was queued
    end)

    it("a synchronous save waits for the child, then writes the latest ink", function()
        local p = makePencil(sidecar, ink(2))
        fake.child_running = true
        p:saveStrokesInBackground()
        table.insert(p.strokes, ink(1)[1])
        p:saveStrokes()
        assert.is_true(fake.waited)
        assert.is_nil(p._save_job)
        assert.equals(3, strokesInFile(file))
        assert.equals(0, p.deferred)  -- waiting doesn't queue another save
        assert.equals(1, fake.forks)
    end)

    it("retries when the child reports an error", function()
        local p = makePencil(sidecar, ink(1))
        current_dump = function() error("disk full") end
        p:saveStrokesInBackground()
        assert.equals("error", fake.pipe:sub(1, 5))
        scheduled[1]()
        assert.is_nil(p._save_job)
        assert.equals(1, p.deferred)
        assert.is_nil(p.ui.doc_settings.values[next(p.ui.doc_settings.values)])
    end)

    it("treats a silent child (killed, no answer) as a failure", function()
        local p = makePencil(sidecar, ink(1))
        p:saveStrokesInBackground()
        fake.pipe = nil
        scheduled[1]()
        assert.equals(1, p.deferred)
    end)

    it("saves in the foreground when the fork fails", function()
        local p = makePencil(sidecar, ink(2))
        fake.fork_fails = true
        p:saveStrokesInBackground()
        assert.is_nil(p._save_job)
        assert.equals(2, strokesInFile(file))
    end)

    it("saves in the foreground when the setting is off", function()
        local p = makePencil(sidecar, ink(2))
        p.background_save = false
        p:saveStrokesInBackground()
        assert.equals(0, fake.forks)
        assert.equals(2, strokesInFile(file))
    end)

    it("doesn't fork when there is nothing to save", function()
        local p = makePencil(sidecar, {})
        p:saveStrokesInBackground()
        assert.equals(0, fake.forks)
        assert.is_nil(lfs.attributes(sidecar, "mode"))
        local q = makePencil(sidecar, ink(1))
        q.strokes_file_too_new = true
        q:saveStrokesInBackground()
        assert.equals(0, fake.forks)
    end)

    it("unschedules its polling when collected early", function()
        local p = makePencil(sidecar, ink(1))
        fake.child_running = true
        p:saveStrokesInBackground()
        p:waitForBackgroundSave()
        assert.equals(1, #unscheduled)
        assert.is_nil(p._save_job)
    end)

    it("the debounced action saves in the background", function()
        local p = makePencil(sidecar, ink(1))
        p.scheduleDeferredWork = Pencil.scheduleDeferredWork
        p.flushDirtyGroups = function() end
        p.refreshDogear = function() end
        p.save_delay_ms = 10
        p:scheduleDeferredWork()
        scheduled[#scheduled]()
        assert.equals(1, fake.forks)
    end)
end)

-- With LuaJIT (busted --lua=luajit or LUA=luajit) the real thing: an actual
-- fork(), a real pipe, and the child seeing the memory as it was at the fork.
local has_ffi, ffi = pcall(require, "ffi")
local run = has_ffi and describe or pending
run("saveStrokesInBackground with a real fork()", function()
    local C
    if has_ffi then
        ffi.cdef[[
            int fork(void); void _exit(int); int waitpid(int, int *, int);
            int pipe(int *); long read(int, void *, unsigned long);
            long write(int, const void *, unsigned long); int close(int);
        ]]
        C = ffi.C
    end

    local function realUtil()
        local u = { template = function(s) return s end }
        function u.runInSubProcess(func)
            local fds = ffi.new("int[2]")
            assert(C.pipe(fds) == 0)
            local pid = C.fork()
            if pid == 0 then
                C.close(fds[0])
                pcall(func, 1, fds[1], nil)
                C._exit(0)
            end
            C.close(fds[1])
            return pid, fds[0]
        end
        function u.writeToFD(fd, data, close)
            C.write(fd, data, #data)
            if close then C.close(fd) end
        end
        function u.readAllFromFD(fd)
            local buf, out = ffi.new("char[256]"), {}
            while true do
                local n = tonumber(C.read(fd, buf, 256))
                if n <= 0 then break end
                out[#out + 1] = ffi.string(buf, n)
            end
            C.close(fd)
            return table.concat(out)
        end
        function u.isSubProcessDone(pid, wait)
            local st = ffi.new("int[1]")
            local r = C.waitpid(pid, st, wait and 0 or 1)
            return r == pid or r == -1
        end
        return u
    end

    local saved = {}
    local root, sidecar, file
    before_each(function()
        for k, v in pairs(fake) do saved[k] = v; fake[k] = nil end
        for k, v in pairs(realUtil()) do fake[k] = v end
        root = os.tmpname()
        os.remove(root)
        assert(lfs.mkdir(root))
        sidecar = root .. "/book.sdr"
        file = sidecar .. "/pencil_strokes.lua"
        scheduled, unscheduled = {}, {}
        current_dump = dump
    end)
    after_each(function()
        for k in pairs(fake) do fake[k] = nil end
        for k, v in pairs(saved) do fake[k] = v end
        os.execute("rm -rf '" .. root .. "'")
    end)

    it("saves the memory as it was at the fork, and reports ok", function()
        local p = makePencil(sidecar, ink(4))
        p:saveStrokesInBackground()
        assert.is_not_nil(p._save_job)
        table.insert(p.strokes, ink(1)[1])      -- the parent goes on drawing meanwhile
        p:waitForBackgroundSave()
        assert.is_nil(p._save_job)
        assert.equals(4, strokesInFile(file))   -- the snapshot, not 5
        assert.is_not_nil(p.ui.doc_settings.values[next(p.ui.doc_settings.values)])
        assert.is_nil(lfs.attributes(file .. ".tmp", "mode"))
        p:saveStrokes()
        assert.equals(5, strokesInFile(file))
    end)

    it("reports an error from the child through the pipe", function()
        local p = makePencil(sidecar, ink(1))
        current_dump = function() error("disk full") end
        p:saveStrokesInBackground()
        p:waitForBackgroundSave()
        assert.is_nil(lfs.attributes(file, "mode"))
        assert.is_nil(p.ui.doc_settings.values[next(p.ui.doc_settings.values)])
    end)

    it("is collected by the polling too", function()
        local p = makePencil(sidecar, ink(2))
        p:saveStrokesInBackground()
        for _ = 1, 200 do
            if not p._save_job then break end
            os.execute("sleep 0.01")
            scheduled[#scheduled]()
        end
        assert.is_nil(p._save_job)
        assert.equals(2, strokesInFile(file))
    end)
end)

describe("buildStrokesData (remerge)", function()
    it("carries the PDF ink deletions not yet written to the file", function()
        local p = makePencil("/nonexistent", ink(1))
        assert.is_nil(p:buildStrokesData().pending_ink_deletes)
        p.pending_ink_deletes = {}
        assert.is_nil(p:buildStrokesData().pending_ink_deletes)
        p.pending_ink_deletes = { ["kop-ink-1"] = true }
        assert.same({ ["kop-ink-1"] = true }, p:buildStrokesData().pending_ink_deletes)
    end)
end)
