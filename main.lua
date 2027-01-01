--[[
Substack for KOReader
Follow Substack publications, sync new posts as EPUBs, read through an Inbox,
and keep what matters. See README.md.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local SH = require("substack_html")
local Epub = require("substack_epub")
local Fetch = require("substack_fetch")
local Library = require("substack_library")
local Net = require("substack_net")
local Export = require("substack_export")
local Sync = require("substack_sync")

local VERSION = "3.2"
-- Recent posts remembered per publication for offline browsing. Kept modest so
-- the cache stays small even when following dozens of publications.
local CACHE_PER_PUB = 40
-- Stop downloading when less than this much space (MB) is left on the device.
local MIN_FREE_MB = 150
-- ("standard" depends on the screen, see Substack:imageWidth.)
local IMAGE_WIDTH = { full = 1600, small = 600 }

local str, mkdirp = Fetch.str, Fetch.mkdirp






local function isoDaysAgo(days)
    return os.date("!%Y-%m-%dT%H:%M:%S", os.time() - days * 86400)
end

local function ago(ts)
    if not ts then return _("never") end
    local d = os.time() - ts
    if d < 90 then return _("just now") end
    if d < 3600 then return T(_("%1 min ago"), math.floor(d / 60)) end
    if d < 86400 then return T(_("%1 h ago"), math.floor(d / 3600)) end
    return T(_("%1 days ago"), math.floor(d / 86400))
end

local function humanSize(bytes)
    if bytes > 1048576 then return string.format("%.1f MB", bytes / 1048576) end
    return string.format("%d KB", math.floor(bytes / 1024))
end

local function showMsg(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end



--- How far back a sync looks for new posts, in days (0 = no limit).
-- Older posts are never downloaded automatically, which saves space.
local SYNC_DAYS_DEFAULT = 7

-- Where to go back to when an article is closed. Module-level on purpose:
-- KOReader runs separate plugin instances for the reader and the file
-- browser, so this note has to outlive the instance that wrote it.
--   Return.to      = the list the open article came from (a small description)
--   Return.pending = set when such an article closes; the file browser's
--                    instance picks it up and reopens that list.
local Return = { to = nil, pending = nil, closed = false }

-- Data and open lists are shared by the reader's and the file browser's
-- instance too: a background sync can finish after switching between them, and
-- two separate copies would overwrite each other's changes.
--   settings, cache, library, publications, people = the data
--   menus = open lists, home = the home screen, tab = its open tab
local Shared = { menus = {}, positions = {} }

local Substack = WidgetContainer:extend{
    name = "substack",
    is_doc_only = false,
}

function Substack:init()
    if not Shared.settings then
        local dir = DataStorage:getSettingsDir()
        Shared.settings = LuaSettings:open(dir .. "/substack.lua")
        Shared.cache = LuaSettings:open(dir .. "/substack_cache.lua")
        Shared.publications = Shared.settings:readSetting("publications") or {}
        -- People you follow on Substack who have no publication of their own (or
        -- whose publication couldn't be found): synced from their profile.
        Shared.people = Shared.settings:readSetting("people") or {}
        Shared.library = Library.new{
            store = LuaSettings:open(dir .. "/substack_library.lua"),
            lfs = lfs,
            docsettings = DocSettings,
        }
    end
    self.settings, self.cache, self.library = Shared.settings, Shared.cache, Shared.library
    self.publications, self.people = Shared.publications, Shared.people
    Shared.saved_changes = Shared.saved_changes or {}
    self.saved_changes = Shared.saved_changes
    self.library:invalidate()
    self.net = Net.new(self.settings)
    Sync.plugin = self
    self:applyLibraryPrefs()
    Sync.recover(self)
    -- Move v2's <home>/Substack folder out of the home folder (file browser only,
    -- never while a document is open).
    if not (self.ui and self.ui.document) then
        local ok, err = pcall(self.migrateOutOfHome, self)
        if not ok then logger.warn("Substack: migration failed", err) end
        -- An article was just closed: Bookshelf (if installed) as the home
        -- screen underneath, then the list it came from on top.
        if Return.closed or Return.pending then
            local o, closed = Return.pending, Return.closed
            Return.pending, Return.closed = nil, false
            UIManager:nextTick(function()
                local shelf = closed and self:showBookshelf()
                if o then
                    if shelf then
                        UIManager:scheduleIn(0.3, function() self:reopenOrigin(o) end)
                    else
                        self:reopenOrigin(o)
                    end
                end
            end)
        end
        -- Clear any article/digest entries that slipped into the history.
        if self.settings:nilOrTrue("hide_from_history") then
            pcall(self.purgeHistory, self, self:getDownloadDir())
        end
    end
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function Substack:saveSettings()
    self.settings:saveSetting("publications", self.publications)
    self.settings:saveSetting("people", self.people)
    self.settings:flush()
end

--- Where articles are saved. Default: inside KOReader's own folder
-- (koreader/substack), deliberately outside the home folder so articles
-- don't show up next to real books in the file browser or shelf/home-screen
-- plugins that list the home folder.
function Substack:defaultDownloadDir()
    return DataStorage:getFullDataDir() .. "/substack"
end

function Substack:getDownloadDir()
    return self.settings:readSetting("download_dir") or self:defaultDownloadDir()
end

--- Removes KOReader history entries for files under root (RECENT lists, "current read").
function Substack:purgeHistory(root)
    local ok, ReadHistory = pcall(require, "readhistory")
    if not ok or type(ReadHistory.hist) ~= "table" then return 0 end
    local prefix = root .. "/"
    local n = 0
    for i = #ReadHistory.hist, 1, -1 do
        local item = ReadHistory.hist[i]
        if item and item.file and item.file:sub(1, #prefix) == prefix then
            pcall(function() ReadHistory:removeItem(item, i, true) end)
            n = n + 1
        end
    end
    if n > 0 then pcall(function() ReadHistory:_flush() end) end
    return n
end

--- One-time move: version 2 saved articles in <home>/Substack, which made them
-- show up among books. Move that folder into KOReader's folder.
function Substack:migrateOutOfHome()
    if self.settings:readSetting("download_dir") then return end -- user chose a folder
    if self.settings:isTrue("moved_out_of_home") then return end
    local home = G_reader_settings:readSetting("home_dir")
    local old = home and (home .. "/Substack")
    local new = self:defaultDownloadDir()
    if old and old ~= new and lfs.attributes(old, "mode") == "directory" then
        if lfs.attributes(new, "mode") == nil then
            local ok, err = os.rename(old, new)
            if ok then
                self.library:relocate(old, new)
                logger.info("Substack: moved articles out of the home folder", old, "->", new)
            else
                logger.warn("Substack: could not move article folder", old, err)
                return -- try again next start
            end
        else
            logger.warn("Substack: both old and new article folders exist; leaving", old)
        end
        self:purgeHistory(old)
    end
    self:purgeHistory(new)
    self.settings:saveSetting("moved_out_of_home", true)
    self.settings:flush()
end

function Substack:isLoggedIn()
    return str(self.settings:readSetting("cookie")) ~= nil
end

function Substack:pubByHost(host)
    for _i, p in ipairs(self.publications) do
        if p.host == host then return p end
    end
    return nil
end

function Substack:personById(id)
    id = tonumber(id)
    for _i, p in ipairs(self.people) do
        if tonumber(p.id) == id then return p end
    end
    return nil
end

--- Days a sync looks back (0 = no limit).
function Substack:syncDays()
    local d = tonumber(self.settings:readSetting("sync_days"))
    if not d then return SYNC_DAYS_DEFAULT end
    return d
end

--- "last 7 days", "last 12 hours", "no limit".
function Substack:syncWindowLabel(days)
    days = days or self:syncDays()
    if days <= 0 then return _("any date") end
    if days < 1 then return T(_("last %1 hours"), math.floor(days * 24 + 0.5)) end
    if days == 1 then return _("last 24 hours") end
    return T(_("last %1 days"), days)
end

--- Oldest post date (ISO string) a sync will download, or "" for no limit.
function Substack:syncCutoff()
    local days = self:syncDays()
    if days <= 0 then return "" end
    return isoDaysAgo(days)
end


--- Is the device nearly full? Returns true/false and the free space in MB
-- (nil if it can't be measured, in which case downloads go ahead).
function Substack:lowOnSpace()
    local ok, free_mb = pcall(function()
        local util = require("util")
        if util.diskUsage then
            local usage = util.diskUsage(self:getDownloadDir())
            if type(usage) == "table" and usage.available then
                return math.floor(usage.available / (1024 * 1024))
            end
        end
        return nil
    end)
    if not ok or not free_mb then return false, nil end
    return free_mb < MIN_FREE_MB, free_mb
end

--- Hands the list preferences (sort order, short-read length, muted
-- publications) to the library, so every list agrees.
function Substack:applyLibraryPrefs()
    local muted, handles = {}, {}
    for _i, p in ipairs(self.publications) do
        if p.muted then muted[p.host] = true end
        if p.handle then handles[p.host] = p.handle end
    end
    self.library:setPrefs{
        muted = muted,
        handles = handles, -- for articles saved before handles were recorded
        sort = self.settings:readSetting("inbox_sort") or "newest",
        short_words = (self.settings:readSetting("short_minutes") or 5) * 230,
    }
end

function Substack:scanLibrary()
    self:applyLibraryPrefs()
    if not self.scanned then
        self.library:scan(self:getDownloadDir())
        self.scanned = true
    end
end

--- Runs fn inside a Trapper coroutine once Wi-Fi is up.
function Substack:online(fn)
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(fn)
    end)
end

---------------------------------------------------------------------------
-- Gestures & events
---------------------------------------------------------------------------

function Substack:onDispatcherRegisterActions()
    Dispatcher:registerAction("substack_sync",
        { category = "none", event = "SubstackSync", title = _("Substack: sync now"), general = true })
    Dispatcher:registerAction("substack_home",
        { category = "none", event = "SubstackHome", title = _("Substack: open"), general = true })
    Dispatcher:registerAction("substack_saved",
        { category = "none", event = "SubstackSaved", title = _("Substack: saved posts"), general = true })
    Dispatcher:registerAction("substack_inbox",
        { category = "none", event = "SubstackInbox", title = _("Substack: inbox"), general = true })
    Dispatcher:registerAction("substack_next",
        { category = "none", event = "SubstackNextUnread", title = _("Substack: next unread article"), general = true })
    Dispatcher:registerAction("substack_close",
        { category = "none", event = "SubstackClose", title = _("Substack: close article (back to list)"), reader = true })
    Dispatcher:registerAction("substack_toggle_saved",
        { category = "none", event = "SubstackToggleSaved", title = _("Substack: add article to Saved (or remove it)"), reader = true })
    Dispatcher:registerAction("substack_latest",
        { category = "none", event = "SubstackLatest", title = _("Substack: latest posts"), general = true })
end

function Substack:onSubstackSync() self:sync() return true end
function Substack:onSubstackInbox() self:showLibraryList("inbox") return true end
function Substack:onSubstackHome() self:showHome() return true end
function Substack:onSubstackSaved() self:showHome("saved") return true end
function Substack:onSubstackLatest() self:showHome("latest") return true end
function Substack:onSubstackClose()
    local file = self.ui and self.ui.document and self.ui.document.file
    if self:isArticleFile(file) then self:closeToHome() return true end
end
function Substack:onSubstackNextUnread()
    self:scanLibrary()
    local current = self.ui and self.ui.document and self.ui.document.file
    local nxt = self.library:nextUnread(current)
    if nxt then self:openFile(nxt.path) else showMsg(_("You're all caught up."), 2) end
    return true
end

function Substack:onNetworkConnected()
    UIManager:scheduleIn(3, Sync.autoIfDue)
end

--- On Android nothing tells KOReader that Wi-Fi came back, so also look when
-- the app comes back to the front.
function Substack:onResume()
    UIManager:scheduleIn(5, Sync.autoIfDue)
end

--- The document open in the reader, or nil.
function Substack:openFilePath()
    return self.ui and self.ui.document and self.ui.document.file or nil
end

--- When a document closes, KOReader updates the time of the newest history
-- entry. Our articles are taken out of the history, so that entry is another
-- book, or there is none at all and KOReader would crash. Skip it for them.
local function guardHistory()
    local ok, ReadHistory = pcall(require, "readhistory")
    if not ok or ReadHistory.substack_guarded or type(ReadHistory.updateLastBookTime) ~= "function" then return end
    ReadHistory.substack_guarded = true
    local update = ReadHistory.updateLastBookTime
    ReadHistory.updateLastBookTime = function(rh, ...)
        local newest = rh.hist and rh.hist[1]
        if not newest or (Shared.hidden_file and newest.file ~= Shared.hidden_file) then return end
        return update(rh, ...)
    end
end

--- Catches taps on the "Next unread article" link at the end of our articles.
function Substack:hookNextLink(file)
    local link_module = self.ui.link
    if not link_module or link_module._substack_hooked then return end
    link_module._substack_hooked = true
    local orig = link_module.onGotoLink
    link_module.onGotoLink = function(this, link, ...)
        local target = type(link) == "table" and link.xpointer
        if type(target) == "string" and target:sub(1, #Epub.NEXT_LINK) == Epub.NEXT_LINK then
            -- Not from inside the tap handler: this closes the document.
            UIManager:nextTick(function() self:readNext(file) end)
            return true
        end
        return orig(this, link, ...)
    end
end

--- Marks this article finished and opens the next one in the Inbox.
function Substack:readNext(file)
    self.library:setOverride(file, "finished")
    self:setKOStatus(file, "complete")
    local nxt = self.library:nextUnread(file)
    if nxt then self:openFile(nxt.path) else self:showEndOfArticle(file) end
end

--- When a Substack article is opened: clear a manual "unread" flag and hook
-- KOReader's end-of-book action to offer the next unread article.
function Substack:onReaderReady()
    local file = self.ui and self.ui.document and self.ui.document.file
    Return.pending, Return.closed = nil, false
    if not self:isArticleFile(file) then Return.to = nil end -- reading a book now
    guardHistory()
    Shared.hidden_file = nil
    -- Articles and digests: keep them out of KOReader's history right away
    -- (not only on close), so shelf/home-screen plugins never pick them up.
    if self:isArticleFile(file) then
        UIManager:nextTick(function() self:hideFromHistory(file) end)
        self:returnHomeOnClose()
        if not self.library:get(file) then
            -- The dashboard or a digest: not a book to rate or review.
            self:hookEndOfExtra(file)
        end
    end
    if not file or not self.library:get(file) then return end
    self.library:touch(file)
    self:hookNextLink(file)
    local status = self.ui.status
    if status and not status._substack_hooked and self.settings:nilOrTrue("end_prompt") then
        status._substack_hooked = true
        local orig = status.onEndOfBook
        status.onEndOfBook = function(st, ...)
            local args = { ... }
            self:showEndOfArticle(file, function()
                if orig then return orig(st, unpack(args)) end
            end)
            return true
        end
    end
end

--- A book's display title: its own metadata if KOReader has read it,
-- else a tidied-up file name ("Ghosts-Dolly_Alderton.epub" → "Ghosts").
function Substack:bookTitle(path)
    local ok, title = pcall(function()
        local ds = DocSettings:open(path)
        local props = ds:readSetting("doc_props")
        return type(props) == "table" and type(props.title) == "string" and props.title ~= "" and props.title or nil
    end)
    if ok and title then return title end
    local name = (path:match("([^/]+)$") or path):gsub("%.%w+$", "")
    -- "Title-Author_Name" style file names: keep the title part.
    local before_dash = name:match("^(.-)%s*%-%s*[^%-]+$")
    if before_dash and before_dash ~= "" and name:find("_") then name = before_dash end
    name = name:gsub("_", " "):gsub("%s+", " ")
    return name
end

--- Short name for where an article came from, for "Back to …" labels.
function Substack:originLabel(o)
    o = o or Return.to
    if not o then return nil end
    if o.kind == "home" then
        return ({ inbox = _("Inbox"), latest = _("Latest"), saved = _("Saved"), publications = _("Publications") })[o.tab] or _("Inbox")
    end
    if o.kind == "archive" then return o.name or SH.displayName(o.host) end
    if o.kind == "person" then
        local p = self:personById(o.id)
        return p and SH.whoLabel(p.name, p.handle) or _("Publications")
    end
    if o.kind == "library" then
        return o.group_label or ({ archive = _("Archive"), kept = _("Kept & highlighted"), all = _("All saved articles") })[o.list] or _("Inbox")
    end
    return o.kind == "digests" and _("Digests") or nil
end

--- Shows the Bookshelf home screen plugin, if it's installed and wanted.
function Substack:hasBookshelf()
    return self.ui and self.ui.bookshelf ~= nil
end

function Substack:showBookshelf()
    if not (self:hasBookshelf() and self.settings:nilOrTrue("return_to_bookshelf")) then return false end
    local ok, err = pcall(function()
        self.ui:handleEvent(require("ui/event"):new("SetBookshelf", true))
    end)
    if not ok then logger.warn("Substack: couldn't open Bookshelf", err) end
    return ok
end

--- Reopens the list an article came from, at the same place, with the home
-- screen underneath (so closing the list goes there).
function Substack:reopenOrigin(o)
    if not o then return end
    local ok, err = xpcall(function()
        if o.kind == "home" then
            self:showHome(o.tab, o.index)
        elseif o.kind == "archive" then
            self:showHome("publications")
            self:showArchive(self:pubByHost(o.host) or { host = o.host, name = o.name or SH.displayName(o.host) }, o.index)
        elseif o.kind == "person" then
            local p = self:personById(o.id)
            self:showHome("publications")
            if p then self:showPerson(p, o.index) end
        elseif o.kind == "library" then
            self:showHome()
            self:showLibraryList(o.list or "inbox", o.group and { key = o.group, label = o.group_label or "?" } or nil, o.index)
        elseif o.kind == "digests" then
            self:showHome()
            self:showDigests(o.index)
        end
    end, debug.traceback)
    if not ok then logger.warn("Substack: couldn't reopen list", o.kind, err) end
end

--- Closes the open document and shows the file browser (at the home folder,
-- via returnHomeOnClose). Closing the reader on its own would leave KOReader
-- with nothing on screen, and it quits.
function Substack:closeToHome()
    local ui = self.ui
    if not ui then return end
    local file = ui.document and ui.document.file
    if type(ui.onHome) == "function" then
        ui:onHome() -- KOReader's own "close and go to the file browser"
        return
    end
    if type(ui.showFileManager) == "function" then
        ui:showFileManager(file) -- opens the browser first, so KOReader never runs out of screens
    end
    if type(ui.onClose) == "function" then ui:onClose() end
end

--- Where to go when closing one of our documents, so the hidden Substack
-- folder never shows up. Best: return as if the last real book had just been
-- closed. That's the situation home-screen/shelf plugins are built for, so
-- they show their own screen. Else the home folder, else KOReader's default.
function Substack:closeTarget(current)
    local prev = self:previousBook(current)
    if prev then return prev end
    local home = G_reader_settings:readSetting("home_dir")
    if home and lfs.attributes(home, "mode") == "directory" then
        return home:gsub("/+$", "") .. "/"
    end
    return nil
end

--- KOReader opens the file browser in the folder of the document you just
-- closed. For our documents, send it to closeTarget() instead.
function Substack:returnHomeOnClose()
    local ui = self.ui
    if not ui or ui._substack_home_hooked or type(ui.showFileManager) ~= "function" then return end
    ui._substack_home_hooked = true
    local orig = ui.showFileManager
    ui.showFileManager = function(this, file, ...)
        local current = this.document and this.document.file or file
        if self:isArticleFile(current) or self:isArticleFile(file) then
            local target = self:closeTarget(current)
            if target then
                local ok, res = pcall(orig, this, target, ...)
                if ok then return res end
                logger.warn("Substack: couldn't open the file browser at", target, res)
            end
        end
        return orig(this, file, ...)
    end
end

--- End of the dashboard or a digest: a short, relevant choice instead of
-- KOReader's book-review screen.
function Substack:hookEndOfExtra(file)
    local status = self.ui and self.ui.status
    if not status or status._substack_hooked then return end
    status._substack_hooked = true
    status.onEndOfBook = function()
        local is_report = file:find("/Reports/", 1, true) ~= nil
        local dlg
        local buttons = {}
        local prev = self:previousBook(file)
        if prev then
            local name = self:bookTitle(prev)
            table.insert(buttons, {{ text = T(_("Back to my book: %1"), name), callback = function()
                UIManager:close(dlg)
                self:openFile(prev, false)
            end }})
        end
        table.insert(buttons, {
            { text = _("Inbox"), callback = function() UIManager:close(dlg) self:showLibraryList("inbox") end },
            { text = _("Close"), callback = function()
                UIManager:close(dlg)
                self:closeToHome()
            end },
        })
        table.insert(buttons, {{ text = _("Stay on this page"), callback = function() UIManager:close(dlg) end }})
        dlg = ButtonDialog:new{
            title = is_report and _("That's your reading so far.") or _("End of the digest."),
            buttons = buttons,
        }
        UIManager:show(dlg)
        return true
    end
end

--- Is this file one of ours (an article or digest in the download folder)?
function Substack:isArticleFile(file)
    if type(file) ~= "string" then return false end
    if self.library:get(file) then return true end
    local dir = self:getDownloadDir()
    return file:sub(1, #dir + 1) == dir .. "/"
end

--- The most recent non-article book in KOReader's history that still exists.
function Substack:previousBook(exclude)
    local ok, ReadHistory = pcall(require, "readhistory")
    if not ok or type(ReadHistory.hist) ~= "table" then return nil end
    for _i, item in ipairs(ReadHistory.hist) do
        local f = item.file
        if f and f ~= exclude and not self:isArticleFile(f) and lfs.attributes(f, "mode") == "file" then
            return f
        end
    end
    return nil
end

--- Takes an article out of KOReader's history and puts the last real book
-- back as the "current read" (what the home screen and "open last book" use).
function Substack:hideFromHistory(file)
    if not self.settings:nilOrTrue("hide_from_history") then return end
    if not self:isArticleFile(file) then return end
    Shared.hidden_file = file
    local prev = self:previousBook(file)
    local ok, ReadHistory = pcall(require, "readhistory")
    if ok and type(ReadHistory.hist) == "table" then
        pcall(function()
            if ReadHistory.removeItemByPath then
                ReadHistory:removeItemByPath(file)
            else
                for i, item in ipairs(ReadHistory.hist) do
                    if item.file == file then ReadHistory:removeItem(item, i) break end
                end
            end
        end)
    end
    if G_reader_settings:readSetting("lastfile") == file then
        if prev then
            G_reader_settings:saveSetting("lastfile", prev)
        else
            G_reader_settings:delSetting("lastfile")
        end
    end
end

--- Closing an article: KOReader writes history/lastfile while closing, so
-- undo it now and once more right after the reader has gone.
function Substack:onCloseDocument()
    local file = self.ui and self.ui.document and self.ui.document.file
    -- Reading progress just changed: lists must re-check it.
    if self.library then self.library:invalidate() end
    if self:isArticleFile(file) then
        Return.closed = true
        if Return.to then Return.pending = Return.to end
    end
    if not self:isArticleFile(file) then return end
    self:hideFromHistory(file)
    UIManager:nextTick(function() self:hideFromHistory(file) end)
    UIManager:scheduleIn(1, function()
        self:hideFromHistory(file)
        -- Safety net: if the file browser still opened inside the Substack
        -- folder (older KOReader versions), move it to the home folder.
        pcall(function()
            local FileManager = require("apps/filemanager/filemanager")
            local fm = FileManager.instance
            local dir = self:getDownloadDir()
            local here = fm and fm.file_chooser and fm.file_chooser.path
            if here and (here == dir or here:sub(1, #dir + 1) == dir .. "/") then
                local target = self:closeTarget(file)
                if target and target:sub(-1) ~= "/" and fm.reinit then
                    fm:reinit(target:match("^(.*)/[^/]*$"), target) -- the last book's folder, book selected
                elseif fm.goHome then
                    fm:goHome()
                end
            end
        end)
    end)
end

--- Sets KOReader's own book status (shown in its file browser too).
function Substack:setKOStatus(path, status)
    local ok, err = pcall(function()
        local open_doc = self.ui and self.ui.document and self.ui.document.file == path
        local ds = open_doc and self.ui.doc_settings or DocSettings:open(path)
        local summary = ds:readSetting("summary") or {}
        summary.status = status
        summary.modified = os.date("%Y-%m-%d", os.time())
        ds:saveSetting("summary", summary)
        if not open_doc then ds:flush() end
    end)
    if not ok then logger.warn("Substack: could not set status", path, err) end
end

function Substack:showEndOfArticle(file)
    self.library:setOverride(file, "finished")
    self:setKOStatus(file, "complete")
    local a = self.library:get(file) or {}
    local nxt = self.library:nextUnread(file)
    local dlg
    local title = T(_("Finished “%1”."), a.title or "")
    local buttons = {}
    if nxt then
        local rt = SH.readingTime(nxt.meta.words)
        title = title .. "\n\n" .. T(_("Up next: %1"), nxt.meta.title or "")
            .. "\n" .. (nxt.meta.publication or "") .. (rt and (" · " .. rt) or "")
        table.insert(buttons, {{ text = _("Read next"), callback = function()
            UIManager:close(dlg)
            self:openFile(nxt.path)
        end }})
    else
        title = title .. "\n\n" .. _("You're all caught up.")
    end
    -- Back to the book you were reading before the article (if any).
    local prev = self:previousBook(file)
    if prev then
        local name = self:bookTitle(prev)
        table.insert(buttons, {{ text = T(_("Back to my book: %1"), name), callback = function()
            UIManager:close(dlg)
            self:openFile(prev, false)
        end }})
    end
    local origin = self:originLabel()
    local row = {
        { text = a.kept and _("Kept ✓") or _("Keep"), callback = function()
            UIManager:close(dlg)
            self.library:setKept(file, not a.kept)
            showMsg(a.kept and _("No longer kept.") or _("Kept. It won't be auto-deleted."), 2)
        end },
    }
    -- "Back to Inbox" below already goes there.
    if origin ~= _("Inbox") then
        table.insert(row, 1, { text = _("Inbox"), callback = function() UIManager:close(dlg) self:showLibraryList("inbox") end })
    end
    table.insert(buttons, row)
    table.insert(buttons, {
        { text = _("Delete article"), callback = function()
            UIManager:close(dlg)
            UIManager:show(ConfirmBox:new{
                text = T(_("Delete “%1”?"), a.title or ""),
                ok_text = _("Delete"),
                ok_callback = function()
                    -- Close the reader first; the file can't be removed while open.
                    self:closeToHome()
                    UIManager:nextTick(function()
                        self.library:delete(file)
                        showMsg(_("Article deleted."), 2)
                    end)
                end,
            })
        end },
        { text = origin and T(_("Back to %1"), origin) or _("Close article"), callback = function()
            UIManager:close(dlg)
            self:closeToHome()
        end },
    })
    -- Dismiss and stay on the last page (e.g. to re-read or highlight).
    table.insert(buttons, {{ text = _("Stay on this page"), callback = function() UIManager:close(dlg) end }})
    dlg = ButtonDialog:new{ title = title, buttons = buttons }
    UIManager:show(dlg)
end

---------------------------------------------------------------------------
-- Saving articles
---------------------------------------------------------------------------


--- Settings-dependent parts of a download. extra: tmp, part_suffix, progress.
function Substack:newFetcher(extra)
    extra = extra or {}
    local handles = {}
    for _i, p in ipairs(self.publications) do handles[p.host] = p.handle end
    return Fetch.new{
        net = self.net, dir = self:getDownloadDir(),
        tmp = extra.tmp or (DataStorage:getDataDir() .. "/cache/substack-tmp"),
        image_width = self:imageWidth(), comments = self.settings:readSetting("comments") or 0,
        logged_in = self:isLoggedIn(), handles = handles,
        part_suffix = extra.part_suffix, progress = extra.progress,
    }
end

--- Pixel width images are downloaded at, or nil for no images. "Standard"
-- follows the screen: 900 on a 6-7" reader, up to 1456 on a 10" one.
function Substack:imageWidth()
    local quality = self.settings:readSetting("image_quality") or "standard"
    if quality == "standard" then
        local Screen = Device.screen
        local short_side = math.min(Screen:getWidth(), Screen:getHeight())
        return math.max(900, math.min(1456, math.floor(short_side * 0.8)))
    end
    return IMAGE_WIDTH[quality]
end

--- Returns saved?, path (EPUB, or a legacy HTML file from version 1).
function Substack:isSaved(pub_name, post)
    return Fetch.isSaved({ dir = self:getDownloadDir(), articlePath = Fetch.articlePath }, pub_name, post)
end



--- Fetches (if needed) and saves a post, showing progress. Must run inside
-- Trapper. Returns its path, or nil, err.
function Substack:downloadPost(host, pub_name, stub)
    local fetcher = self:newFetcher{ progress = function(stage, i, n)
        if stage == "images" then
            return Trapper:info(T(_("Downloading images… %1 / %2\n\nTap to skip the rest."), i, n))
        end
        return Trapper:info(_("Downloading comments…"))
    end }
    local meta, err = fetcher:downloadPost(host, pub_name, stub)
    if not meta then return nil, err end
    self.library:add(meta)
    -- A re-download whose title changed lands in a new file: drop the old copy.
    self.library:removeOlderCopies(meta.path, self:openFilePath())
    return meta.path
end



--- origin: where the article was opened from ({ kind = "home" | "archive" |
-- "person" | "library" | "digests", index = item, ... }), false to forget any
-- origin (e.g. opening a book), or nil to keep the current one (e.g. "Read next").
function Substack:openFile(path, origin)
    if origin ~= nil then Return.to = origin or nil end
    self:closeMenus()
    self.library:touch(path)
    UIManager:nextTick(function()
        local ReaderUI = require("apps/reader/readerui")
        ReaderUI:showReader(path)
    end)
end

--- Opens a post, or (open == false) just saves it for offline reading.
function Substack:openPost(host, pub_name, stub, force, open, origin)
    if open == nil then open = true end
    local saved_already, path = self:isSaved(pub_name, stub)
    if saved_already and not force then
        if open then self:openFile(path, origin) else showMsg(_("Already downloaded."), 2) end
        return
    end
    self:online(function()
        Trapper:info(T(_("Downloading “%1”…"), str(stub.title) or stub.slug))
        local saved, err = self:downloadPost(host, pub_name, stub)
        Trapper:clear()
        if not saved then showMsg(err) return end
        if open then
            self:openFile(saved, origin)
        else
            self:refreshMenus()
            showMsg(_("Downloaded to your Inbox."), 2)
        end
    end)
end

--- Saves every not-yet-saved post in entries.
function Substack:saveAll(entries)
    self:online(function()
        local todo = {}
        for _i, e in ipairs(entries) do
            if not self:isSaved(e.pub.name, e.post) then todo[#todo + 1] = e end
        end
        if #todo == 0 then
            Trapper:clear()
            showMsg(_("Everything here is already saved."), 2)
            return
        end
        local done, failed = 0, 0
        for i, e in ipairs(todo) do
            if not Trapper:info(T(_("Saving %1 / %2\n%3\n\nTap to stop."), i, #todo, str(e.post.title) or "")) then break end
            if self:downloadPost(e.pub.host, e.pub.name, e.post) then done = done + 1 else failed = failed + 1 end
        end
        Trapper:clear()
        self:refreshMenus()
        local msg = T(_("Saved %1 article(s) for offline reading."), done)
        if failed > 0 then msg = msg .. "\n" .. T(_("%1 failed."), failed) end
        showMsg(msg)
    end)
end

---------------------------------------------------------------------------
-- Offline cache of post lists
---------------------------------------------------------------------------

--- no_flush = true during sync: the cache file is written once at the end
-- instead of after every publication (it can get large with many publications).
function Substack:cachePosts(host, posts, no_flush)
    local c = self.cache:readSetting(host) or {}
    local by_slug, list = {}, {}
    for _i, p in ipairs(posts) do
        if type(p) == "table" and str(p.slug) and not by_slug[p.slug] then
            by_slug[p.slug] = true
            list[#list + 1] = Fetch.slimPost(p)
        end
    end
    for _i, p in ipairs(c.posts or {}) do
        if p.slug and not by_slug[p.slug] then
            by_slug[p.slug] = true
            list[#list + 1] = p
        end
    end
    table.sort(list, function(a, b) return (a.post_date or "") > (b.post_date or "") end)
    while #list > CACHE_PER_PUB do table.remove(list) end
    c.posts = list
    c.fetched = os.time()
    self.cache:saveSetting(host, c)
    if not no_flush then self.cache:flush() end
    local pub = self:pubByHost(host)
    local changed = false
    if pub and not pub.id and posts[1] and posts[1].publication_id then
        pub.id = posts[1].publication_id
        changed = true
    end
    -- Remember who writes it, so labels can show the writer's username.
    if pub and not pub.handle then
        local h = SH.mainHandle(posts)
        if h then pub.handle = h changed = true end
    end
    if changed then
        if no_flush then self.settings:saveSetting("publications", self.publications) else self:saveSettings() end
    end
    return c
end

function Substack:cached(host)
    return self.cache:readSetting(host)
end

--- Syncs in the background (see substack_sync.lua).
function Substack:sync(opts)
    if #self.publications == 0 and not self:isLoggedIn() then
        self:getStarted()
        return
    end
    if Sync.isRunning() then Sync.confirmStop() return end
    Sync.start(opts)
end

function Substack:followPub(host, name, on_done)
    if self:pubByHost(host) then
        showMsg(T(_("You already follow %1."), name), 2)
        return
    end
    table.insert(self.publications, { host = host, name = name or SH.displayName(host) })
    table.sort(self.publications, function(a, b) return a.name:lower() < b.name:lower() end)
    self:saveSettings()
    showMsg(T(_("Now following %1. New posts will arrive when you sync."), name or host), 3)
    if on_done then on_done() end
    self:refreshMenus()
end



---------------------------------------------------------------------------
-- Digest
---------------------------------------------------------------------------

--- Unread Inbox articles for a digest (oldest first) and where to save it.
-- days = nil for all unread. Returns items, paths, title, path.
function Substack:collectDigest(days, title)
    self:scanLibrary()
    local cutoff = days and os.date("%Y-%m-%d", os.time() - days * 86400) or nil
    local items, paths = {}, {}
    for _i, e in ipairs(self.library:list("inbox")) do
        local a = e.meta
        local recent = not cutoff or (a.date or "") >= cutoff
        if e.path:match("%.epub$") and e.status == "unread" and recent then
            items[#items + 1] = { path = e.path, title = a.title, publication = a.publication, author = a.author, date = a.date }
            paths[#paths + 1] = e.path
        end
    end
    -- Oldest first reads like a magazine issue.
    table.sort(items, function(x, y) return (x.date or "") < (y.date or "") end)
    local dir = self:getDownloadDir() .. "/Digests"
    mkdirp(dir)
    title = title or T(_("Substack Digest — %1"), os.date("%d %b %Y"))
    local path = dir .. "/" .. SH.safeFilename(title) .. ".epub"
    if lfs.attributes(path, "mode") == "file" then
        path = dir .. "/" .. SH.safeFilename(title .. " " .. os.date("%H%M")) .. ".epub"
    end
    return items, paths, title, path
end

function Substack:createDigest(days)
    local items, paths, title, path = self:collectDigest(days)
    if #items == 0 then
        showMsg(_("No unread articles to put in a digest."))
        return
    end
    Trapper:wrap(function()
        Trapper:info(T(_("Building digest of %1 articles…"), #items))
        local n, err = Epub.buildDigest(path, title, items)
        Trapper:clear()
        if not n then showMsg(T(_("Could not build the digest: %1"), tostring(err))) return end
        self:buttonDialog(T(_("Digest ready with %1 articles."), n), {
            { { _("Open digest & move articles to Archive"), function()
                for _j, p in ipairs(paths) do self.library:setOverride(p, "finished", true) end
                self:openFile(path, { kind = "digests" })
            end } },
            { { _("Open digest, keep articles in Inbox"), function() self:openFile(path, { kind = "digests" }) end } },
            { { _("Close"), function() end } },
        })
    end)
end

--- What goes into the weekly digest, if one is due: on the first sync on a
-- Monday, or if a week has passed. Returns items, title, path, or nil.
function Substack:weeklyDigestDue()
    if not self.settings:isTrue("weekly_digest") then return nil end
    local now = os.time()
    local last = self.settings:readSetting("last_weekly_digest")
    local monday = os.date("*t", now).wday == 2
    local due = (monday and (not last or now - last > 2 * 86400)) or (last and now - last >= 8 * 86400)
    if not due then return nil end
    local items, _paths, title, path = self:collectDigest(7, T(_("Weekly Substack — %1"), os.date("%d %b %Y")))
    self.settings:saveSetting("last_weekly_digest", now)
    self.settings:flush()
    if #items < 2 then return nil end -- not worth a digest
    return items, title, path
end


---------------------------------------------------------------------------
-- Exports: highlights, backup & restore
---------------------------------------------------------------------------

function Substack:exportsDir()
    local dir = self:getDownloadDir() .. "/Exports"
    mkdirp(dir)
    return dir
end

local function writeFile(path, content)
    local fh = io.open(path, "wb")
    if not fh then return nil end
    fh:write(content)
    fh:close()
    return true
end

local function readFile(path)
    local fh = io.open(path, "rb")
    if not fh then return nil end
    local content = fh:read("*a")
    fh:close()
    return content
end

--- All highlights and notes from Substack articles, as one Markdown file.
function Substack:exportHighlights()
    self:scanLibrary()
    local articles = {}
    for _i, e in ipairs(self.library:list("all")) do
        local hl = {}
        if e.highlights then
            local ok, ds = pcall(DocSettings.open, DocSettings, e.path)
            if ok and ds then
                hl = Export.readHighlights(function(k) return ds:readSetting(k) end)
            end
        end
        if #hl > 0 then
            local a = e.meta
            articles[#articles + 1] = { title = a.title, author = a.author, publication = a.publication,
                                        url = a.url, date = a.date, highlights = hl }
        end
    end
    table.sort(articles, function(x, y) return (x.date or "") > (y.date or "") end)
    local md, total = Export.highlightsMarkdown(articles)
    if total == 0 then
        showMsg(_("No highlights yet. Highlight text in a Substack article, then export again."))
        return
    end
    local path = self:exportsDir() .. "/substack-highlights-" .. os.date("%Y-%m-%d") .. ".md"
    if not writeFile(path, md) then showMsg(T(_("Could not write %1"), path)) return end
    showMsg(T(_("Exported %1 highlight(s) from %2 article(s) to:\n\n%3\n\nConnect the device by USB to copy it (koreader/substack/Exports)."),
        total, #articles, path))
end

-- Settings a "reset to defaults" clears: everything the Settings menu sets.
-- Not publications, sign-in (cookie, email) or the download folder.
local DEFAULT_RESET_KEYS = {
    "auto_sync", "auto_download", "weekly_digest", "per_pub", "image_quality", "comments", "podcasts",
    "end_prompt", "hide_from_history", "cleanup_days", "short_minutes", "inbox_sort",
    "weekly_goal", "sync_saved", "max_per_sync", "wifi_off_after_sync", "return_to_bookshelf",
    "sync_days", "group_by_writer", "collapsed_writers",
}

local BACKUP_SETTINGS = {
    "auto_sync", "auto_download", "per_pub", "image_quality", "comments", "end_prompt", "hide_from_history",
    "cleanup_days", "sync_saved", "weekly_digest", "short_minutes", "inbox_sort", "weekly_goal", "podcasts", "max_per_sync", "wifi_off_after_sync", "return_to_bookshelf",
    "sync_days", "group_by_writer",
}

--- Saves publications (OPML, readable by any feed reader) and settings
-- (never the sign-in) to the Exports folder.
function Substack:backup()
    local dir = self:exportsDir()
    local pubs = {}
    for _i, p in ipairs(self.publications) do
        pubs[#pubs + 1] = { host = p.host, name = p.name, id = p.id, auto = p.auto, muted = p.muted,
                            handle = p.handle, author = p.author }
    end
    local people = {}
    for _i, p in ipairs(self.people) do
        people[#people + 1] = { id = p.id, name = p.name, handle = p.handle, auto = p.auto, muted = p.muted }
    end
    local settings = {}
    for _i, k in ipairs(BACKUP_SETTINGS) do settings[k] = self.settings:readSetting(k) end
    local ok1 = writeFile(dir .. "/substack-publications.opml", Export.opml(pubs))
    local ok2 = writeFile(dir .. "/substack-backup.lua",
        "-- Substack for KOReader backup (" .. os.date("%Y-%m-%d %H:%M") .. "). No sign-in details.\n"
        .. Export.serialize({ version = VERSION, publications = pubs, people = people, settings = settings }) .. "\n")
    if not (ok1 and ok2) then showMsg(_("Could not write the backup files.")) return end
    showMsg(T(_("Backed up %1 publication(s) and your settings to:\n\n%2\n\n• substack-backup.lua: everything, for this plugin\n• substack-publications.opml: your publications, for any feed reader\n\nYour sign-in is not included."),
        #pubs, dir))
end

--- Merges publications (and, from a .lua backup, settings) into the current setup.
function Substack:restoreFrom(path)
    local content = readFile(path)
    if not content then showMsg(T(_("Can't open %1"), path)) return end
    local added, restored_settings = 0, false
    local function addPub(host, name, extra)
        if not host or self:pubByHost(host) then return end
        local p = { host = host, name = name or SH.displayName(host) }
        if extra then
            p.id, p.auto, p.muted = extra.id, extra.auto, extra.muted
            p.handle, p.author = extra.handle, extra.author
        end
        table.insert(self.publications, p)
        added = added + 1
    end
    if path:lower():match("%.opml$") or path:lower():match("%.xml$") then
        for _i, f in ipairs(Export.parseOpml(content)) do
            local host = SH.normalizeHost(f.url)
            -- Only Substack-style feeds (https://host/feed) can be followed here.
            if host and f.url:match("/feed/?$") then addPub(host, f.name) end
        end
    else
        local data, err = Export.deserialize(content)
        if not data then showMsg(T(_("That isn't a backup file from this plugin (%1)."), tostring(err))) return end
        for _i, p in ipairs(type(data.publications) == "table" and data.publications or {}) do
            if type(p) == "table" and type(p.host) == "string" then addPub(SH.normalizeHost(p.host), p.name, p) end
        end
        for _i, p in ipairs(type(data.people) == "table" and data.people or {}) do
            if type(p) == "table" and tonumber(p.id) and not self:personById(p.id) then
                table.insert(self.people, { id = tonumber(p.id), name = p.name, handle = p.handle, auto = p.auto, muted = p.muted })
            end
        end
        if type(data.settings) == "table" then
            for _i, k in ipairs(BACKUP_SETTINGS) do
                if data.settings[k] ~= nil then self.settings:saveSetting(k, data.settings[k]) end
            end
            restored_settings = true
        end
    end
    table.sort(self.publications, function(a, b) return a.name:lower() < b.name:lower() end)
    self:saveSettings()
    self:applyLibraryPrefs()
    self:refreshMenus()
    showMsg(T(_("Restored: %1 new publication(s)."), added)
        .. (restored_settings and ("\n" .. _("Settings restored.")) or "")
        .. "\n" .. T(_("You now follow %1."), #self.publications))
end

function Substack:restoreDialog()
    local PathChooser = require("ui/widget/pathchooser")
    local start = self:exportsDir()
    UIManager:show(PathChooser:new{
        select_directory = false,
        select_file = true,
        file_filter = function(name)
            local n = name:lower()
            return n:match("%.lua$") or n:match("%.opml$") or n:match("%.xml$")
        end,
        path = start,
        onConfirm = function(path) self:restoreFrom(path) end,
    })
end

---------------------------------------------------------------------------
-- Dashboard ("My reading")
---------------------------------------------------------------------------

--- Builds the reading dashboard page and opens it. It's saved in the hidden
-- Substack folder (Reports/) and kept out of KOReader's history like articles,
-- so it never shows up on the bookshelf or home screen.
function Substack:showDashboard()
    self:scanLibrary()
    Trapper:wrap(function()
        Trapper:info(_("Putting your reading stats together…"))
        local stats = Export.computeStats(self.library:allEvents())
        local all = self.library:list("all")
        local highlights, hl_articles, kept = 0, 0, 0
        for _i, e in ipairs(all) do
            if e.meta.kept then kept = kept + 1 end
            if e.highlights then
                local ok, ds = pcall(DocSettings.open, DocSettings, e.path)
                if ok and ds then
                    local n = #Export.readHighlights(function(k) return ds:readSetting(k) end)
                    if n > 0 then
                        highlights = highlights + n
                        hl_articles = hl_articles + 1
                    end
                end
            end
        end
        local muted = 0
        for _i, p in ipairs(self.publications) do if p.muted then muted = muted + 1 end end
        local html = Export.dashboardHtml(stats, {
            unread = self.library:unreadCount(), saved = #all,
            following = #self.publications, muted = muted,
            highlights = highlights, highlighted_articles = hl_articles, kept = kept,
            goal = self.settings:readSetting("weekly_goal") or 5,
        })
        local dir = self:getDownloadDir() .. "/Reports"
        mkdirp(dir)
        local path = dir .. "/My reading.html"
        -- KOReader caches a rendered copy and remembers the position: start
        -- fresh each time so the page shows today's numbers from the top.
        local sdr = path:gsub("%.html$", ".sdr")
        if lfs.attributes(sdr, "mode") == "directory" then
            for n in lfs.dir(sdr) do
                if n ~= "." and n ~= ".." then os.remove(sdr .. "/" .. n) end
            end
            lfs.rmdir(sdr)
        end
        local fh = io.open(path, "wb")
        Trapper:clear()
        if not fh then showMsg(T(_("Could not write %1"), path)) return end
        fh:write(html)
        fh:close()
        -- Opened from the home screen: closing it goes back there.
        self:openFile(path, self:homeShown() and { kind = "home", tab = Shared.tab } or false)
    end)
end

---------------------------------------------------------------------------
-- Publications & discovery
---------------------------------------------------------------------------

function Substack:addPublication(input, on_done)
    local host = SH.normalizeHost(input)
    if not host then
        showMsg(_("That doesn't look like a Substack name or address."))
        return
    end
    if self:pubByHost(host) then
        showMsg(T(_("%1 is already in your list."), self:pubByHost(host).name))
        return
    end
    self:online(function()
        Trapper:info(T(_("Checking %1…"), host))
        local posts, err = self.net:archive(host, 0, 12)
        Trapper:clear()
        if not posts then
            showMsg(T(_("Could not add %1:\n%2"), host, Net.friendly(err)))
            return
        end
        self:cachePosts(host, posts)
        self:followPub(host, SH.displayName(host), on_done)
    end)
end

function Substack:addPublicationDialog(on_done)
    local dialog
    dialog = InputDialog:new{
        title = _("Add Substack publication"),
        description = _("Enter a Substack name (e.g. astralcodexten), a xyz.substack.com address, or a custom domain."),
        input_hint = "example.substack.com",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Add"), is_enter_default = true, callback = function()
                local text = dialog:getInputText()
                UIManager:close(dialog)
                self:addPublication(text, on_done)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end





function Substack:searchDialog()
    if not self:isLoggedIn() then
        showMsg(_("Substack only allows search for signed-in users. Sign in under Substack → Account first."))
        return
    end
    local dialog
    dialog = InputDialog:new{
        title = _("Search Substack publications"),
        input_hint = _("e.g. economics, design, cooking"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Search"), is_enter_default = true, callback = function()
                local q = SH.trim(dialog:getInputText() or "")
                UIManager:close(dialog)
                if q == "" then return end
                self:online(function()
                    Trapper:info(T(_("Searching for “%1”…"), q))
                    local pubs, err = self.net:searchPublications(q)
                    Trapper:clear()
                    if not pubs then showMsg(T(_("Search failed:\n%1"), Net.friendly(err))) return end
                    self:showPubList(T(_("Results for “%1”"), q), pubs)
                end)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Recommendations from the given publications (default: up to 8 you follow), ranked by how often they're recommended.
function Substack:showRecommendations(sources)
    sources = sources or self.publications
    if #sources == 0 then showMsg(_("Follow some publications first.")) return end
    self:online(function()
        local counts, order = {}, {}
        local limit = math.min(#sources, 8)
        for i = 1, limit do
            local pub = sources[i]
            if not Trapper:info(T(_("Asking %1 for recommendations (%2 / %3)…"), pub.name, i, limit)) then break end
            local id = pub.id
            if not id then
                local c = self:cached(pub.host)
                id = c and c.posts and c.posts[1] and c.posts[1].publication_id
                if not id then
                    local posts = self.net:archive(pub.host, 0, 1)
                    id = posts and posts[1] and posts[1].publication_id
                end
            end
            if id then
                local recs = self.net:recommendations(pub.host, id)
                for _i, r in ipairs(recs or {}) do
                    if not counts[r.host] then
                        counts[r.host] = r
                        r.count = 0
                        order[#order + 1] = r
                    end
                    counts[r.host].count = counts[r.host].count + 1
                end
            end
        end
        Trapper:clear()
        local list = {}
        for _i, r in ipairs(order) do
            if not self:pubByHost(r.host) then list[#list + 1] = r end
        end
        table.sort(list, function(a, b) return a.count > b.count end)
        local title = #sources == 1 and T(_("Recommended by %1"), sources[1].name) or _("Recommended for you")
        self:showPubList(title, list)
    end)
end

function Substack:login(email, password)
    self:online(function()
        Trapper:info(_("Signing in to Substack…"))
        local sid, err = self.net:login(email, password)
        Trapper:clear()
        if sid then
            self.settings:saveSetting("cookie", sid)
            self.settings:saveSetting("email", email)
            self.settings:flush()
            UIManager:show(ConfirmBox:new{
                text = _("Signed in.\n\nImport the publications you subscribe to and the people you follow?"),
                ok_text = _("Import"),
                ok_callback = function() self:importSubscriptions() end,
            })
            return
        end
        local hint
        if tostring(err):lower():find("captcha") then
            hint = _("Substack wants a captcha. Use Account → Paste session cookie instead.")
        else
            hint = _("No password, or forgot it? Use Account → Sign in with an email code instead.")
        end
        showMsg(T(_("Sign-in failed: %1"), tostring(err)) .. "\n\n" .. hint)
    end)
end

function Substack:loginDialog()
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Sign in to Substack"),
        fields = {
            { description = _("Email"), text = self.settings:readSetting("email") or "", hint = "you@example.com" },
            { description = _("Password"), text = "", hint = _("password"), text_type = "password" },
        },
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Sign in"), is_enter_default = true, callback = function()
                local f = dialog:getFields()
                local email = SH.trim(f[1] or "")
                local password = f[2] or ""
                if email == "" or password == "" then
                    showMsg(_("Please enter your email and password."))
                    return
                end
                UIManager:close(dialog)
                self:login(email, password)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Saves a new session and offers to import subscriptions.
function Substack:signedIn(sid, email)
    self.settings:saveSetting("cookie", sid)
    self.settings:saveSetting("email", email)
    self.settings:flush()
    UIManager:show(ConfirmBox:new{
        text = _("Signed in.\n\nImport the publications you subscribe to and the people you follow?"),
        ok_text = _("Import"),
        ok_callback = function() self:importSubscriptions() end,
    })
end

--- Sign-in with a 6-digit code emailed by Substack (no password needed).
--- Sign-in with a 6-digit email code.
-- Substack only *sends* codes to real browsers (requests from the e-reader get
-- an empty reply and no email), but it accepts the code from anywhere. So the
-- code is requested on the phone and typed in here.
function Substack:emailCodeDialog()
    local dialog
    local function next_step()
        local email = SH.trim(dialog:getInputText() or "")
        if email == "" then
            showMsg(_("Type your email address in the box first."))
            return
        end
        if not email:match("^[^@%s]+@[^@%s]+%.[^@%s]+$") then
            showMsg(_("That doesn't look like an email address. Check it and try again."))
            return
        end
        self.settings:saveSetting("email", email)
        self.settings:flush()
        UIManager:close(dialog)
        self:online(function()
            -- Pick up Substack's session cookie like a browser would.
            local jar = self.net:collectCookies("https://substack.com/sign-in")
            UIManager:nextTick(function()
                self:enterCodeDialog({ email = email, jar = jar, external = true })
            end)
        end)
    end
    dialog = InputDialog:new{
        title = _("Sign in with an email code"),
        description = _("1. On your phone, open substack.com/sign-in in the browser (not the Substack app), enter your email and ask for a code.\n2. Don't type the code on the phone.\n3. Enter your email below, tap Next, and type the code here."),
        input = self.settings:readSetting("email") or "",
        input_hint = "you@example.com",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Next"), is_enter_default = true, callback = next_step },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Substack:enterCodeDialog(state)
    local dialog
    dialog = InputDialog:new{
        title = _("Enter your code"),
        description = (state.external
                and T(_("Type the 6-digit code Substack emailed to %1. Use it within 10 minutes, and don't enter it anywhere else."), state.email)
                or T(_("Substack sent a 6-digit code to %1. It can take a minute. In Gmail, look in the Updates tab (and spam). The subject is “123456 is your Substack verification code”."), state.email))
            .. ((state.reply and state.reply.verification_code == nil and state.raw)
                and ("\n\n" .. T(_("Substack replied: %1"), tostring(state.raw):sub(1, 200))) or ""),
        input = "",
        input_hint = "123456",
        input_type = "number",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Need a new code?"), callback = function()
                showMsg(_("Ask for a new code at substack.com/sign-in in your phone's browser, then type the newest code here."))
            end },
            { text = _("Sign in"), is_enter_default = true, callback = function()
                local otp = (dialog:getInputText() or ""):gsub("%D", "")
                if #otp ~= 6 then
                    showMsg(_("The code has 6 digits."))
                    return
                end
                UIManager:close(dialog)
                self:online(function()
                    Trapper:info(_("Signing in to Substack…"))
                    local sid, err = self.net:completeEmailCode(state, otp)
                    Trapper:clear()
                    if sid then
                        self:signedIn(sid, state.email)
                    else
                        UIManager:show(ConfirmBox:new{
                            text = T(_("Sign-in failed: %1\n\nThe code may be wrong or expired. Try again?"), tostring(err)),
                            ok_text = _("Try again"),
                            ok_callback = function() self:enterCodeDialog(state) end,
                        })
                    end
                end)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- Adds one publication found while importing (or fills in who writes it).
-- Returns true if it was new.
function Substack:addImportedPub(p, extra)
    local existing = self:pubByHost(p.host)
    if existing then
        existing.handle = existing.handle or p.handle or (extra and extra.handle)
        existing.author = existing.author or p.author or (extra and extra.author)
        return false
    end
    table.insert(self.publications, {
        host = p.host, name = p.name or SH.displayName(p.host), id = p.id,
        handle = p.handle or (extra and extra.handle), author = p.author or (extra and extra.author),
        via = extra and extra.via or nil,
    })
    return true
end

--- Imports both kinds of "following" on Substack, which are separate there:
-- 1. publications you subscribe to (/subscriptions), and
-- 2. people you follow (/feed/following). For each person, their own
--    publication is added; people without one are followed directly and
--    their posts arrive with each sync.
-- Must run inside Trapper. Returns a summary table, or nil, err.
function Substack:doImport()
    local r = { pubs = 0, people_pubs = 0, people = 0, people_total = 0, missed = 0 }
    Trapper:info(_("Fetching the publications you subscribe to…"))
    local pubs, err = self.net:subscriptions()
    if not pubs then return nil, err end
    r.subscribed = #pubs
    for _i, p in ipairs(pubs) do
        if self:addImportedPub(p) then r.pubs = r.pubs + 1 end
    end
    self:saveSettings()

    if not Trapper:info(_("Fetching the people you follow…")) then return r end
    local ids, ferr = self.net:followingIds()
    if not ids then
        r.people_error = ferr
        return r
    end
    r.people_total = #ids
    for i, uid in ipairs(ids) do
        if not Trapper:info(T(_("Looking up the people you follow… %1 / %2\n\nTap to stop."), i, #ids)) then
            r.stopped = true
            break
        end
        local person = self.net:person(uid)
        if not person then
            r.missed = r.missed + 1
        elseif #person.publications > 0 then
            for _j, pub in ipairs(person.publications) do
                if self:addImportedPub(pub, { handle = person.handle, author = person.name, via = "following" }) then
                    r.people_pubs = r.people_pubs + 1
                end
            end
            -- Their own publication covers them now.
            for k = #self.people, 1, -1 do
                if tonumber(self.people[k].id) == tonumber(uid) then table.remove(self.people, k) end
            end
        else
            local known = self:personById(uid)
            if known then
                known.name = person.name or known.name
                known.handle = person.handle or known.handle
            else
                table.insert(self.people, { id = tonumber(uid), name = person.name, handle = person.handle })
                r.people = r.people + 1
            end
        end
        if i % 10 == 0 then self:saveSettings() end
    end
    table.sort(self.people, function(a, b)
        return SH.whoLabel(a.name, a.handle):lower() < SH.whoLabel(b.name, b.handle):lower()
    end)
    return r
end

function Substack:importSubscriptions()
    if not self:isLoggedIn() then showMsg(_("Sign in first.")) return end
    self:online(function()
        local r, err = self:doImport()
        Trapper:clear()
        if not r then
            showMsg(T(_("Could not fetch subscriptions:\n%1"), Net.friendly(err)))
            return
        end
        table.sort(self.publications, function(a, b) return a.name:lower() < b.name:lower() end)
        self:saveSettings()
        self:applyLibraryPrefs()
        self:refreshMenus()
        local lines = {
            T(_("Publications you subscribe to: %1 new."), r.pubs),
        }
        if r.people_error then
            lines[#lines + 1] = T(_("Couldn't fetch the people you follow:\n%1"), Net.friendly(r.people_error))
        else
            lines[#lines + 1] = T(_("People you follow: %1."), r.people_total)
            lines[#lines + 1] = T(_("• %1 new publication(s) written by them"), r.people_pubs)
            lines[#lines + 1] = T(_("• %1 writer(s) without a publication of their own, followed directly"), r.people)
            if r.missed > 0 then lines[#lines + 1] = T(_("• %1 couldn't be looked up"), r.missed) end
            if r.stopped then lines[#lines + 1] = _("(Stopped early. Import again to finish.)") end
        end
        lines[#lines + 1] = ""
        lines[#lines + 1] = T(_("You now follow %1 publication(s) and %2 writer(s)."), #self.publications, #self.people)
        lines[#lines + 1] = ""
        lines[#lines + 1] = T(_("Sync now? (Downloads posts from: %1)"), self:syncWindowLabel())
        UIManager:show(ConfirmBox:new{
            text = table.concat(lines, "\n"),
            ok_text = _("Sync now"),
            ok_callback = function() self:sync() end,
        })
    end)
end

function Substack:cookieDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Substack session cookie"),
        description = _("Alternative to signing in. On a computer, sign in to substack.com, open the browser's developer tools → Storage/Application → Cookies, and copy the value of “connect.sid” (older accounts: “substack.sid”). Leave empty to remove."),
        input = self.settings:readSetting("cookie") or "",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), is_enter_default = true, callback = function()
                local v = SH.trim(dialog:getInputText() or "")
                if v == "" then self.settings:delSetting("cookie") else self.settings:saveSetting("cookie", v) end
                self.settings:flush()
                UIManager:close(dialog)
            end },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local COOKIE_FILE = "substack_cookie.txt"

--- Places a user is likely to drop substack_cookie.txt over USB.
function Substack:cookieFileCandidates()
    local list, seen = {}, {}
    local function add(dir)
        if dir and dir ~= "" and not seen[dir] then
            seen[dir] = true
            list[#list + 1] = dir .. "/" .. COOKIE_FILE
        end
    end
    add(G_reader_settings:readSetting("home_dir"))
    add("/mnt/us")                       -- Kindle USB root
    add("/mnt/us/documents")             -- Kindle documents folder
    add("/mnt/onboard")                  -- Kobo USB root
    add(DataStorage:getDataDir())        -- KOReader folder
    add(self:getDownloadDir())           -- the Substack articles folder
    add(self.path)                       -- the plugin's own folder (substack.koplugin)
    return list
end

--- Reads a session cookie from a text file. Returns the cleaned
-- "substack.sid=…" string, or nil, message.
function Substack:readCookieFile(path)
    local fh = io.open(path, "rb")
    if not fh then return nil, T(_("Can't open %1"), path) end
    local content = fh:read("*a") or ""
    fh:close()
    -- Strip a UTF-8 byte-order mark and surrounding whitespace (editors add these).
    content = content:gsub("^\239\187\191", "")
    -- Drop instruction lines (the template ships with "#" comments) and blank lines.
    local kept = {}
    for line in (content .. "\n"):gmatch("([^\n]*)\n") do
        local l = SH.trim((line:gsub("\r", "")))
        if l ~= "" and l:sub(1, 1) ~= "#" then kept[#kept + 1] = l end
    end
    content = table.concat(kept, "")
    if content:find("PASTE_YOUR_SUBSTACK_SID") then
        return nil, _("The cookie file still has the placeholder text. Replace PASTE_YOUR_SUBSTACK_SID_VALUE_HERE with your connect.sid (or substack.sid) value.")
    end
    local cookie = Net.cleanCookie(SH.trim(content))
    if not cookie then
        return nil, _("That file doesn't contain a session value. Put only the connect.sid (or substack.sid) value in it, or connect.sid=value.")
    end
    return cookie
end

function Substack:useCookieFile(path)
    local cookie, err = self:readCookieFile(path)
    if not cookie then showMsg(err) return end
    local previous = self.settings:readSetting("cookie")
    self.settings:saveSetting("cookie", cookie)
    self.settings:flush()
    self:online(function()
        Trapper:info(_("Checking your session with Substack…"))
        local ok, verr = self.net:verifySession()
        Trapper:clear()
        if not ok then
            -- Don't claim to be signed in with a session Substack rejects.
            if previous then self.settings:saveSetting("cookie", previous) else self.settings:delSetting("cookie") end
            self.settings:flush()
            showMsg(T(_("Substack didn't accept the cookie in:\n%1\n\n%2"), path, Net.friendly(verr)))
            return
        end
        self:cookieAccepted(path)
    end)
end

function Substack:cookieAccepted(path)
    UIManager:show(ConfirmBox:new{
        text = T(_("Signed in with the cookie from:\n%1\n\nThis file works like a password. Delete it from the device now?"), path),
        ok_text = _("Delete file"),
        cancel_text = _("Keep it"),
        ok_callback = function()
            os.remove(path)
            UIManager:show(ConfirmBox:new{
                text = _("File deleted.\n\nImport the publications you subscribe to and the people you follow?"),
                ok_text = _("Import"),
                ok_callback = function() self:importSubscriptions() end,
            })
        end,
        cancel_callback = function()
            UIManager:show(ConfirmBox:new{
                text = _("Import the publications you subscribe to and the people you follow?"),
                ok_text = _("Import"),
                ok_callback = function() self:importSubscriptions() end,
            })
        end,
    })
end

--- Looks for substack_cookie.txt in the usual places; if none, lets the user pick a file.
function Substack:cookieFromFile()
    for _i, path in ipairs(self:cookieFileCandidates()) do
        if lfs.attributes(path, "mode") == "file" then
            self:useCookieFile(path)
            return
        end
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("No %1 found.\n\nCopy it over USB to the top level of the Kindle, the Substack articles folder or the substack.koplugin folder, or pick the file yourself."), COOKIE_FILE),
        ok_text = _("Pick file…"),
        ok_callback = function()
            local PathChooser = require("ui/widget/pathchooser")
            UIManager:show(PathChooser:new{
                select_directory = false,
                select_file = true,
                file_filter = function(name) return name:lower():match("%.txt$") ~= nil end,
                path = G_reader_settings:readSetting("home_dir") or "/",
                onConfirm = function(path) self:useCookieFile(path) end,
            })
        end,
    })
end

function Substack:accountMenu()
    local items = {}
    if self:isLoggedIn() then
        table.insert(items, { text = _("Check sign-in"), callback = function()
            self:online(function()
                Trapper:info(_("Checking your session with Substack…"))
                local ok, err = self.net:verifySession()
                Trapper:clear()
                if ok then
                    showMsg(_("You're signed in, and Substack accepts your session."), 3)
                else
                    showMsg(T(_("Substack didn't accept your session:\n%1\n\nSign out and sign in again."), Net.friendly(err)))
                end
            end)
        end })
        table.insert(items, { text = _("Import my subscriptions & the people I follow"), callback = function() self:importSubscriptions() end })
        table.insert(items, {
            text = _("Include posts I save in the Substack app when syncing"),
            checked_func = function() return self.settings:nilOrTrue("sync_saved") end,
            callback = function()
                self.settings:saveSetting("sync_saved", not self.settings:nilOrTrue("sync_saved"))
                self.settings:flush()
            end,
        })
        table.insert(items, { text = _("Sign out"), callback = function()
            UIManager:show(ConfirmBox:new{
                text = _("Sign out of Substack on this device?"),
                ok_text = _("Sign out"),
                ok_callback = function()
                    self.settings:delSetting("cookie")
                    -- Keep the email address: it pre-fills the next sign-in.
                    self.settings:flush()
                    showMsg(_("Signed out."), 2)
                end,
            })
        end })
    else
        table.insert(items, { text = _("Sign in with an email code…"), callback = function() self:emailCodeDialog() end })
        table.insert(items, { text = _("Sign in with email & password…"), callback = function() self:loginDialog() end })
    end
    table.insert(items, { text = T(_("Load session cookie from file (%1)…"), COOKIE_FILE), callback = function() self:cookieFromFile() end })
    table.insert(items, { text = _("Paste session cookie (advanced)…"), separator = true, callback = function() self:cookieDialog() end })
    return items
end

---------------------------------------------------------------------------
-- Main menu
---------------------------------------------------------------------------

local function radio(self, key, default, options)
    local items = {}
    for _i, o in ipairs(options) do
        items[#items + 1] = {
            text = o[2],
            checked_func = function() return (self.settings:readSetting(key) or default) == o[1] end,
            radio = true,
            callback = function()
                self.settings:saveSetting(key, o[1])
                self.settings:flush()
            end,
        }
    end
    return items
end

local SYNC_WINDOWS = { 0.5, 1, 3, 7, 14, 30, 90, 0 }

function Substack:syncWindowMenu()
    local items = {}
    local preset = {}
    for _i, d in ipairs(SYNC_WINDOWS) do
        preset[d] = true
        items[#items + 1] = {
            text = d == 0 and _("Any date (no limit)") or (self:syncWindowLabel(d):gsub("^%l", string.upper)),
            radio = true,
            checked_func = function() return self:syncDays() == d end,
            callback = function()
                self.settings:saveSetting("sync_days", d)
                self.settings:flush()
            end,
        }
    end
    items[#items + 1] = {
        text_func = function()
            local d = self:syncDays()
            if not preset[d] then return T(_("Custom: %1"), self:syncWindowLabel(d)) end
            return _("Custom…")
        end,
        radio = true,
        checked_func = function() return not preset[self:syncDays()] end,
        keep_menu_open = true,
        callback = function(touchmenu)
            local dialog
            dialog = InputDialog:new{
                title = _("Download posts from the last…"),
                description = _("Number of days (e.g. 2, 10, 60). Use 0.25 for 6 hours, 0 for any date."),
                input = tostring(self:syncDays()),
                input_type = "number",
                buttons = {{
                    { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                    { text = _("Save"), is_enter_default = true, callback = function()
                        local d = tonumber((dialog:getInputText() or ""):gsub(",", "."))
                        if not d or d < 0 or d > 3650 then
                            showMsg(_("Enter a number of days between 0 and 3650."))
                            return
                        end
                        self.settings:saveSetting("sync_days", d)
                        self.settings:flush()
                        UIManager:close(dialog)
                        if touchmenu then touchmenu:updateItems() end
                    end },
                }},
            }
            UIManager:show(dialog)
            dialog:onShowKeyboard()
        end,
    }
    return items
end

function Substack:settingsMenu()
    return {
        {
            text = _("Sync automatically when online"),
            help_text = _("At most every 3 hours, in the background: when Wi-Fi connects, when you come back to KOReader and when you open Substack."),
            checked_func = function() return self.settings:isTrue("auto_sync") end,
            callback = function()
                self.settings:saveSetting("auto_sync", not self.settings:isTrue("auto_sync"))
                self.settings:flush()
            end,
        },
        {
            text = _("Download new posts automatically"),
            help_text = _("Off: a sync only refreshes the lists, and you choose under Latest. Tap a post to download and read it, or long-press it to download it for later. Posts by people you follow who have no publication of their own aren't in Latest; find those under Publications."),
            checked_func = function() return self.settings:nilOrTrue("auto_download") end,
            callback = function()
                self.settings:saveSetting("auto_download", not self.settings:nilOrTrue("auto_download"))
                self.settings:flush()
            end,
        },
        {
            text = _("Weekly digest"),
            help_text = _("Every Monday, the first sync bundles last week's unread posts into one magazine-style e-book (Library → Digests)."),
            checked_func = function() return self.settings:isTrue("weekly_digest") end,
            callback = function()
                self.settings:saveSetting("weekly_digest", not self.settings:isTrue("weekly_digest"))
                self.settings:flush()
            end,
        },
        {
            text = _("Turn Wi-Fi off after syncing"),
            help_text = _("Only when the sync switched Wi-Fi on. Saves battery. Not available on devices where KOReader can't switch Wi-Fi itself, such as Android."),
            enabled_func = function() return Device:hasSeamlessWifiToggle() end,
            checked_func = function() return self.settings:nilOrTrue("wifi_off_after_sync") end,
            callback = function()
                self.settings:saveSetting("wifi_off_after_sync", not self.settings:nilOrTrue("wifi_off_after_sync"))
                self.settings:flush()
            end,
        },
        {
            text_func = function() return T(_("New articles per sync (all publications): up to %1"), self.settings:readSetting("max_per_sync") or 20) end,
            help_text = _("Each sync downloads the newest posts across everything you follow, up to this many. Keeps the Inbox manageable when you follow lots of publications."),
            sub_item_table = radio(self, "max_per_sync", 20, { { 10, "10" }, { 20, "20" }, { 40, "40" }, { 80, "80" } }),
        },
        {
            text_func = function() return T(_("New posts per publication per sync: %1"), self.settings:readSetting("per_pub") or 3) end,
            sub_item_table = radio(self, "per_pub", 3, { { 1, "1" }, { 3, "3" }, { 5, "5" }, { 10, "10" } }),
        },
        {
            text_func = function() return T(_("Download posts from: %1"), self:syncWindowLabel()) end,
            help_text = _("Sync only downloads posts published within this window, from publications and people you follow. Older posts stay browsable under Publications but don't take up space. Posts you bookmark in the Substack app always come through."),
            sub_item_table_func = function() return self:syncWindowMenu() end,
        },
        {
            text = _("Images"),
            help_text = _("Smaller images make articles open faster. Re-download an article to apply a new setting to it."),
            sub_item_table = radio(self, "image_quality", "standard", {
                { "standard", _("Standard (recommended)") }, { "full", _("Large (sharpest, slower)") },
                { "small", _("Small (fastest, saves space)") }, { "none", _("No images") },
            }),
        },
        {
            text_func = function() return T(_("Weekly reading goal: %1 articles"), self.settings:readSetting("weekly_goal") or 5) end,
            help_text = _("Shown as a progress bar at the top of My reading."),
            sub_item_table = radio(self, "weekly_goal", 5, { { 3, "3" }, { 5, "5" }, { 7, "7" }, { 10, "10" }, { 15, "15" } }),
        },
        {
            text_func = function() return T(_("Short reads: up to %1 min"), self.settings:readSetting("short_minutes") or 5) end,
            sub_item_table = radio(self, "short_minutes", 5, { { 5, _("5 minutes") }, { 10, _("10 minutes") }, { 15, _("15 minutes") } }),
        },
        {
            text = _("Podcast episodes"),
            help_text = _("KOReader can't play audio. With \"Show notes only\", sync downloads the text written under an episode."),
            sub_item_table = radio(self, "podcasts", "skip", {
                { "skip", _("Skip (don't download)") }, { "notes", _("Show notes only") },
            }),
        },
        {
            text = _("Comments"),
            sub_item_table = radio(self, "comments", 0, { { 0, _("Don't include") }, { 10, _("Top 10") }, { 25, _("Top 25") } }),
        },
        {
            text = _("Offer the next unread article when I finish one"),
            checked_func = function() return self.settings:nilOrTrue("end_prompt") end,
            callback = function()
                self.settings:saveSetting("end_prompt", not self.settings:nilOrTrue("end_prompt"))
                self.settings:flush()
            end,
        },
        {
            text = _("Return to Bookshelf after closing an article"),
            help_text = _("For the Bookshelf home screen plugin. Closing an article shows Bookshelf, with the list you came from on top; Back from the list leaves you on Bookshelf. Turn off to go to the file browser instead."),
            enabled_func = function() return self:hasBookshelf() end,
            checked_func = function() return self:hasBookshelf() and self.settings:nilOrTrue("return_to_bookshelf") end,
            callback = function()
                self.settings:saveSetting("return_to_bookshelf", not self.settings:nilOrTrue("return_to_bookshelf"))
                self.settings:flush()
            end,
        },
        {
            text = _("Keep articles out of “current read” and history"),
            help_text = _("When you close an article, the book you were reading stays as your current read, and the article isn't added to KOReader's reading history. Your Substack Inbox still tracks it."),
            checked_func = function() return self.settings:nilOrTrue("hide_from_history") end,
            callback = function()
                self.settings:saveSetting("hide_from_history", not self.settings:nilOrTrue("hide_from_history"))
                self.settings:flush()
            end,
        },
        {
            text = _("Auto-delete finished articles"),
            help_text = _("Articles you keep or highlight are never deleted."),
            sub_item_table = radio(self, "cleanup_days", 30, {
                { 0, _("Never") }, { 7, _("After 7 days") }, { 30, _("After 30 days") }, { 90, _("After 90 days") },
            }),
        },
        {
            text_func = function() return T(_("Download folder: %1"), self:getDownloadDir()) end,
            keep_menu_open = true,
            callback = function(touchmenu)
                local PathChooser = require("ui/widget/pathchooser")
                local start = self:getDownloadDir()
                if lfs.attributes(start, "mode") ~= "directory" then
                    start = G_reader_settings:readSetting("home_dir") or "/"
                end
                UIManager:show(PathChooser:new{
                    select_directory = true, select_file = false, path = start,
                    onConfirm = function(dir)
                        self.settings:saveSetting("download_dir", dir)
                        self.settings:flush()
                        self.scanned = false
                        if touchmenu then touchmenu:updateItems() end
                    end,
                })
            end,
        },
        {
            text = _("Reset settings to defaults…"),
            help_text = _("Your publications, sign-in, saved articles and download folder stay as they are."),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("Put all Substack settings back to their defaults?\n\nYour publications, sign-in, saved articles and download folder stay as they are."),
                    ok_text = _("Reset"),
                    ok_callback = function()
                        for _i, k in ipairs(DEFAULT_RESET_KEYS) do self.settings:delSetting(k) end
                        self.settings:flush()
                        self:applyLibraryPrefs()
                        showMsg(_("Settings reset to defaults."), 2)
                    end,
                })
            end,
        },
        {
            text = _("Gesture shortcuts…"),
            callback = function()
                showMsg(_("You can put Substack, Sync, Next unread, Saved posts and more on a tap or swipe:\n\nSettings (⚙) → Taps and gestures → Gesture manager → pick a gesture → General → Substack: …"))
            end,
        },
    }
end

function Substack:restyleAll()
    Trapper:wrap(function()
        local by_hash = G_reader_settings:readSetting("document_metadata_folder") == "hash"
        local open_file = self:openFilePath()
        local todo, changed, skipped, failed = {}, 0, 0, 0
        for path in pairs(self.library.articles) do
            if path:match("%.epub$") then todo[#todo + 1] = path end
        end
        for i, path in ipairs(todo) do
            if i % 5 == 1 and not Trapper:info(T(_("Updating articles… %1 / %2\n\nTap to stop."), i, #todo)) then break end
            if path == open_file or (by_hash and DocSettings:hasSidecarFile(path)) then
                -- Open now, or its progress is filed under the file's contents.
                skipped = skipped + 1
            else
                local ok, err = Epub.restyle(path)
                if ok then changed = changed + 1
                elseif ok == nil then
                    failed = failed + 1
                    logger.warn("Substack: could not restyle", path, err)
                end
            end
        end
        Trapper:clear()
        local text = changed > 0 and T(_("Updated %1 article(s)."), changed) or _("Nothing needed updating.")
        if skipped > 0 then text = text .. "\n\n" .. T(_("%1 left as they were, because changing them now could lose your place in them."), skipped) end
        if failed > 0 then text = text .. "\n\n" .. T(_("%1 could not be updated."), failed) end
        showMsg(text)
    end)
end

function Substack:libraryMenu()
    return {
        { text = _("Archive (finished)"), callback = function() self:showLibraryList("archive") end },
        { text = _("Kept & highlighted"), callback = function() self:showLibraryList("kept") end },
        { text = _("All saved articles"), callback = function() self:showLibraryList("all") end, separator = true },
        {
            text = _("Update look of saved articles"),
            help_text = _("Gives articles downloaded with an older version the current page style. Works offline; progress and highlights stay. The new header, cards and end link need a re-download."),
            callback = function() self:restyleAll() end,
        },
        { text = _("Digests"), callback = function() self:showDigests() end },
        {
            text = _("Make a digest of unread articles"),
            sub_item_table = {
                { text = _("From the last 7 days"), callback = function() self:createDigest(7) end },
                { text = _("All unread"), callback = function() self:createDigest(nil) end },
            },
            separator = true,
        },
        { text = _("Export highlights (Markdown)"), callback = function() self:exportHighlights() end },
        { text = _("Back up publications & settings"), callback = function() self:backup() end },
        { text = _("Restore from backup or OPML…"), callback = function() self:restoreDialog() end, separator = true },
        {
            text_func = function()
                local bytes, count = self.library:usage(self:getDownloadDir())
                return T(_("Storage: %1 articles, %2"), count, humanSize(bytes))
            end,
            keep_menu_open = true,
            callback = function() end,
        },
        {
            text = _("Delete finished articles now…"),
            callback = function()
                self:scanLibrary()
                UIManager:show(ConfirmBox:new{
                    text = _("Delete all finished articles? Kept and highlighted ones stay."),
                    ok_text = _("Delete"),
                    ok_callback = function()
                        local n = self.library:deleteAllFinished()
                        showMsg(T(_("Deleted %1 article(s)."), n), 2)
                    end,
                })
            end,
        },
    }
end

function Substack:about()
    self:scanLibrary()
    local bytes, count = self.library:usage(self:getDownloadDir())
    showMsg(table.concat({
        T(_("Substack for KOReader %1"), VERSION),
        "",
        T(_("Following: %1 publications, %2 writers"), #self.publications, #self.people),
        T(_("Downloads posts from: %1"), self:syncWindowLabel()),
        T(_("Saved: %1 articles (%2)"), count, humanSize(bytes)),
        T(_("Unread: %1"), self.library:unreadCount()),
        T(_("Last sync: %1"), ago(self.settings:readSetting("last_sync"))),
        T(_("Account: %1"), self:isLoggedIn() and (self.settings:readSetting("email") or _("signed in")) or _("not signed in")),
        T(_("Folder: %1"), self:getDownloadDir()),
        "",
        _("Uses Substack's unofficial website endpoints. If something stops working, Substack may have changed them."),
    }, "\n"))
end

function Substack:discoverMenu()
    return {
        { text = _("Search publications…"), callback = function() self:searchDialog() end },
        { text = _("Recommended for you"), callback = function() self:showRecommendations() end },
        { text = _("Add publication by address…"), callback = function() self:addPublicationDialog() end },
    }
end

function Substack:mainMenuItems()
    local items = {}
    local in_article = self.ui and self.ui.document and self.ui.document.file and self.library:get(self.ui.document.file)
    if in_article then
        local label = self:originLabel()
        table.insert(items, {
            text = label and T(_("‹ Back to %1"), label) or _("‹ Close article"),
            callback = function() self:closeToHome() end,
        })
        table.insert(items, { text = _("Next unread article"), callback = function() self:onSubstackNextUnread() end })
        local a = self.library:get(self.ui.document.file)
        if a.host and not self:pubByHost(a.host) then
            table.insert(items, { text = T(_("Follow %1"), a.publication or a.host), callback = function()
                self:followPub(a.host, a.publication)
            end })
        end
        local entry = self:isLoggedIn() and self:openArticleEntry()
        if entry then
            table.insert(items, {
                text_func = function() return self:inSavedList(entry) and _("Remove from Saved") or _("Add to Saved") end,
                callback = function() self:setInSavedList(entry, not self:inSavedList(entry)) end,
            })
        end
        items[#items].separator = true
    end
    local more = {
        {
            text_func = function()
                self:scanLibrary()
                return T(_("Open Substack (%1 unread)"), self.library:unreadCount())
            end,
            callback = function() self:showHome() end,
        },
        {
            text_func = function()
                local running = Sync.statusText()
                if running then return T(_("Stop syncing (%1)"), running) end
                return T(_("Sync now (last: %1)"), ago(self.settings:readSetting("last_sync")))
            end,
            callback = function() self:sync() end,
        },
        { text = _("My reading (stats)"), callback = function() self:showDashboard() end, separator = true },
        { text = _("Discover"), sub_item_table_func = function() return self:discoverMenu() end },
        { text = _("Library"), sub_item_table_func = function() return self:libraryMenu() end },
        {
            text_func = function()
                if self:isLoggedIn() then return T(_("Account: %1"), self.settings:readSetting("email") or _("signed in")) end
                return _("Account: not signed in")
            end,
            sub_item_table_func = function() return self:accountMenu() end,
        },
        { text = _("Settings"), sub_item_table_func = function() return self:settingsMenu() end },
        { text = _("About"), callback = function() self:about() end },
    }
    for _i, it in ipairs(more) do items[#items + 1] = it end
    return items
end

function Substack:addToMainMenu(menu_items)
    menu_items.substack = {
        text = _("Substack"),
        sorting_hint = "more_tools",
        sub_item_table_func = function() return self:mainMenuItems() end,
    }
end

require("substack_home")(Substack, Shared)

return Substack
