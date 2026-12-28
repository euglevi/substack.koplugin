--[[
Small square thumbnails for the article lists, cached on disk.
From Substack's image server when the cover's address is known, otherwise
from the cover inside a saved article's EPUB.
]]

local DataStorage = require("datastorage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local md5 = require("ffi/sha2").md5

local Fetch = require("substack_fetch")
local SH = require("substack_html")
local Worker = require("substack_worker")
local Zip = require("substack_zip")

local Thumbs = {
    SIZE = 320,      -- pixels: sharp enough for a 300 dpi row
    MAX_FILES = 1200, -- around 35 MB
    failed = {},     -- [path] = when; not tried again for RETRY_AFTER seconds
    RETRY_AFTER = 600,
    worker = nil,
    queue = nil,
}

function Thumbs.dir()
    return DataStorage:getDataDir() .. "/cache/substack-thumbs"
end

--- The thumbnail's file for { url = cover address, epub = article path }.
function Thumbs.path(src)
    local key = src.url or src.epub
    return key and (Thumbs.dir() .. "/" .. md5(key) .. ".jpg") or nil
end

--- The file if it's there, nil if it still has to be made.
function Thumbs.get(src)
    local path = Thumbs.path(src)
    if path and lfs.attributes(path, "mode") == "file" then return path end
    return nil
end

--- Downloads the thumbnail for a cover address. Returns its path or nil.
function Thumbs.fetch(net, url)
    local path = Thumbs.path({ url = url })
    if lfs.attributes(path, "mode") == "file" then return path end
    Fetch.mkdirp(Thumbs.dir())
    local tmp = path .. ".part"
    if net:get(SH.thumbUrl(url, Thumbs.SIZE), tmp, false, 1) and os.rename(tmp, path) then return path end
    os.remove(tmp)
    return nil
end

--- Copies the cover out of an article's EPUB. Returns its path or nil.
function Thumbs.extract(epub)
    local path = Thumbs.path({ epub = epub })
    for _i, e in ipairs(Zip.read(epub) or {}) do
        if e.name:match("^OEBPS/images/cover%.") then
            Fetch.mkdirp(Thumbs.dir())
            local tmp = path .. ".part"
            local fh = io.open(tmp, "wb")
            if not fh then return nil end
            fh:write(e.data)
            fh:close()
            if os.rename(tmp, path) then return path end
        end
    end
    return nil
end

--- Makes missing thumbnails in the background. sources = list of { url, epub };
-- on_ready is called whenever some are done. A new request replaces the
-- waiting one: only the page on screen matters.
function Thumbs.request(net, sources, on_ready)
    local todo = {}
    local ok, online = pcall(function() return NetworkMgr:isConnected() end)
    online = ok and online
    for _i, src in ipairs(sources) do
        local path = Thumbs.path(src)
        local recently = path and Thumbs.failed[path] and os.time() - Thumbs.failed[path] < Thumbs.RETRY_AFTER
        if path and not recently and (online or not src.url) then todo[#todo + 1] = src end
    end
    if #todo == 0 then return end
    if Thumbs.worker then
        Thumbs.queue = { net, sources, on_ready }
        return
    end
    local ready = 0
    Thumbs.worker = Worker.start{
        journal = DataStorage:getSettingsDir() .. "/substack_thumbs.journal",
        scheduler = UIManager, interval = 0.7,
        task = function(emit)
            for _i, src in ipairs(todo) do
                local made = (src.url and Thumbs.fetch(net, src.url)) or (not src.url and Thumbs.extract(src.epub))
                emit({ t = "thumb", path = Thumbs.path(src), ok = made and true or false })
            end
        end,
        on_record = function(r)
            if r.ok then ready = ready + 1 else Thumbs.failed[r.path] = os.time() end
        end,
        on_done = function()
            Thumbs.worker = nil
            if ready > 0 then on_ready() end
            local q = Thumbs.queue
            Thumbs.queue = nil
            if q then
                local left = {}
                for _i, src in ipairs(q[2]) do
                    if not Thumbs.get(src) then left[#left + 1] = src end
                end
                Thumbs.request(q[1], left, q[3])
            end
        end,
    }
end

--- Keeps the cache small: the oldest files go first.
function Thumbs.prune()
    local dir, files = Thumbs.dir(), {}
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    for name in lfs.dir(dir) do
        if name:match("%.jpg$") then
            files[#files + 1] = { path = dir .. "/" .. name, t = lfs.attributes(dir .. "/" .. name, "modification") or 0 }
        elseif name:match("%.part$") and os.time() - (lfs.attributes(dir .. "/" .. name, "modification") or 0) > 3600 then
            os.remove(dir .. "/" .. name)
        end
    end
    if #files <= Thumbs.MAX_FILES then return end
    table.sort(files, function(a, b) return a.t < b.t end)
    for i = 1, #files - Thumbs.MAX_FILES do os.remove(files[i].path) end
end

return Thumbs
