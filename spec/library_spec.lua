local Library = require("substack_library")
local lfs = require("libs/libkoreader-lfs")

local function new(t, name)
    local dir = t.tmp .. "/" .. name
    lfs.mkdir(dir)
    local data = {}
    local lib = Library.new{
        store = { readSetting = function(_, k) return data[k] end, saveSetting = function(_, k, v) data[k] = v end, flush = function() end },
        lfs = lfs, docsettings = { hasSidecarFile = function() return false end },
    }
    local function add(slug, extra)
        local m = { path = dir .. "/" .. slug .. ".epub", title = slug, slug = slug, host = "h", publication = "P", date = "2026-12-0" .. #slug, words = 300 }
        for k, v in pairs(extra or {}) do m[k] = v end
        local fh = io.open(m.path, "w") fh:write("x") fh:close()
        lib:add(m)
        return m.path
    end
    return lib, add
end

return {
    ["unread list, finished ones leave it"] = function(t)
        local lib, add = new(t, "l1")
        local a, b = add("a"), add("bb")
        t.eq(lib:unreadCount(), 2) t.eq(lib:nextUnread(b).path, a)
        lib:setOverride(b, "finished")
        t.eq(#lib:list("inbox"), 1) t.eq(#lib:list("archive"), 1) t.eq(lib:nextUnread(a), nil)
    end,
    ["a renamed post replaces its old copy, except while it is being read"] = function(t)
        local lib, add = new(t, "l2")
        local old = add("old", { slug = "same", id = 1 })
        local new_path = add("new", { slug = "same", id = 1 })
        lib:removeOlderCopies(new_path, old) t.eq(lib:exists(old) and true, true)
        lib:removeOlderCopies(new_path) t.eq(lib:get(old), nil) t.eq(lfs.attributes(old, "mode"), nil)
        t.eq(lfs.attributes(new_path, "mode"), "file")
    end,
}
