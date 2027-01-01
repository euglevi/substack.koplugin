--[[
The home screen (Inbox, Latest, Saved, Publications) and every other list.
Adds its methods to the plugin: require("substack_home")(Substack, Shared)
]]

local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local TouchMenu = require("ui/widget/touchmenu")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template
local Screen = Device.screen

local Fetch = require("substack_fetch")
local List = require("substack_list")
local Net = require("substack_net")
local SH = require("substack_html")
local Sync = require("substack_sync")
local Thumbs = require("substack_thumbs")

local str = Fetch.str
local PAGE_SIZE = 20
local SAVED_REFRESH_AFTER = 30 * 60

local SORT_LABELS = {
    newest = _("Newest first"), oldest = _("Oldest first"),
    shortest = _("Shortest first"), publication = _("By publication"),
}

local MONTHS = { _("Jan"), _("Feb"), _("Mar"), _("Apr"), _("May"), _("Jun"),
                 _("Jul"), _("Aug"), _("Sep"), _("Oct"), _("Nov"), _("Dec") }

--- "2026-12-24…" -> "Today", "Yesterday", "24 Dec" or "24 Dec 2025".
local function niceDate(iso)
    local y, m, d = tostring(iso or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
    if not y then return nil end
    local day = y .. "-" .. m .. "-" .. d
    if day == os.date("%Y-%m-%d") then return _("Today") end
    if day == os.date("%Y-%m-%d", os.time() - 86400) then return _("Yesterday") end
    local text = tonumber(d) .. " " .. (MONTHS[tonumber(m)] or m)
    if y ~= os.date("%Y") then text = text .. " " .. y end
    return text
end

local function ago(ts)
    if not ts then return _("never") end
    local d = os.time() - ts
    if d < 90 then return _("just now") end
    if d < 3600 then return T(_("%1 min ago"), math.floor(d / 60)) end
    if d < 86400 then return T(_("%1 h ago"), math.floor(d / 3600)) end
    if d < 2 * 86400 then return _("yesterday") end
    return T(_("%1 days ago"), math.floor(d / 86400))
end

local function showMsg(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

local function counted(n, one, many) return n == 1 and one or T(many, n) end

local function joined(...)
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if v and v ~= "" then parts[#parts + 1] = v end
    end
    return table.concat(parts, " · ")
end

--- Subtitles such as "..." or "" aren't worth a line.
local function usefulSubtitle(s)
    s = str(s)
    return s and s:find("%w") and s:gsub("%s+", " ") or nil
end

--- First letter of a name, for rows without a picture (UTF-8 aware).
local function initialOf(name)
    local s = tostring(name or ""):gsub("^[Tt]he%s+", ""):gsub("^[%s%p]+", "")
    local c = s:match("^[%z\1-\127\194-\244][\128-\191]*") or ""
    return c:upper()
end

--- rows = { { { text, callback, enabled }, … }, … }
local function buttonDialog(title, rows, opts)
    opts = opts or {}
    local dlg
    local buttons = {}
    for _i, row in ipairs(rows) do
        local r = {}
        for _j, b in ipairs(row) do
            r[#r + 1] = { text = b[1], align = opts.align, enabled = b[3], callback = function()
                UIManager:close(dlg)
                b[2]()
            end }
        end
        buttons[#buttons + 1] = r
    end
    dlg = ButtonDialog:new{ title = title, buttons = buttons, anchor = opts.anchor,
                            width_factor = opts.width_factor, shrink_unneeded_width = opts.anchor and true or nil }
    UIManager:show(dlg)
end

return function(Substack, Shared)

Substack.buttonDialog = function(_self, title, rows) buttonDialog(title, rows) end

---------------------------------------------------------------------------
-- Lists in general
---------------------------------------------------------------------------

--- opts = {
--   title = string or function, items = function() -> items, empty = { text, button, callback }
--   or function returning one, menu = function(list) opened by the menu icon,
--   subtitle, tabs, active_tab, on_tab, on_status, index = item to show first }
function Substack:newList(opts)
    local list
    local function value(v) if type(v) == "function" then return v() end return v end
    list = List:new{
        title = value(opts.title),
        item_table = opts.items(),
        empty = value(opts.empty),
        header_opts = {
            subtitle = value(opts.subtitle), tabs = value(opts.tabs), active_tab = value(opts.active_tab),
            on_tab = opts.on_tab, on_status = opts.on_status,
            on_menu = opts.menu and function() opts.menu(list) end or nil,
        },
        on_missing = function(sources)
            Thumbs.request(self.net, sources, function()
                -- Only the pictures changed: draw the same page again.
                if UIManager:isWidgetShown(list) then list:updateItems(1, true) end
            end)
        end,
        close_callback = function()
            for i, m in ipairs(Shared.menus) do
                if m == list then table.remove(Shared.menus, i) break end
            end
            if Shared.home == list then Shared.home = nil end
        end,
    }
    --- Rebuilds everything. index: item to show, or nil to stay on this page.
    list.reload = function(index)
        local items = opts.items()
        list.empty = value(opts.empty)
        list:setHeader({ title = value(opts.title), subtitle = value(opts.subtitle),
                         tabs = value(opts.tabs), active_tab = value(opts.active_tab) })
        list:switchItemTable(nil, items, index or -1)
    end
    table.insert(Shared.menus, list)
    if opts.index and opts.index > 1 then list:switchItemTable(nil, list.item_table, opts.index) end
    UIManager:show(list)
    return list
end

function Substack:closeMenus()
    local menus = Shared.menus
    Shared.menus, Shared.home = {}, nil
    for i = #menus, 1, -1 do UIManager:close(menus[i]) end
end

function Substack:refreshMenus()
    for _i, m in ipairs(Shared.menus) do m.reload() end
end

---------------------------------------------------------------------------
-- Rows
---------------------------------------------------------------------------

--- A downloaded article as an entry for the saved list.
local function savedEntry(a)
    return { host = a.host, name = a.publication or SH.displayName(a.host), post = {
        id = tonumber(a.id), slug = a.slug, title = a.title, subtitle = a.subtitle, post_date = a.date,
        wordcount = a.words, canonical_url = a.url, cover_image = a.cover_url,
    } }
end

--- Row for a saved article. in_group: its writer's name is already shown above.
function Substack:libraryItem(e, origin, in_group)
    local a = e.meta
    local right
    if e.status == "reading" then
        right = string.format("%d%%", math.floor((e.percent or 0) * 100))
    elseif e.status == "finished" then
        right = "✓"
    end
    if a.kept then right = right and ("★  " .. right) or "★" end
    local item
    item = {
        kind = "article", text = a.title or "?", subtitle = usefulSubtitle(a.subtitle),
        meta = joined(not in_group and a.publication or nil, niceDate(a.date), SH.readingTime(a.words),
            a.host and self:inSavedList(savedEntry(a)) and _("Saved") or nil),
        right = right,
        progress = e.status == "reading" and (e.percent or 0) or nil,
        dim = e.status == "finished",
        initial = initialOf(a.publication or a.title),
        thumb = a.cover_url and { url = a.cover_url } or (e.path:match("%.epub$") and { epub = e.path } or nil),
        action = function() origin.index = item.idx self:openFile(e.path, origin) end,
        hold_action = function() origin.index = item.idx self:libraryItemMenu(e, origin) end,
    }
    return item
end

--- Is this post in the Saved list (as last seen)? entry = { host, post }
function Substack:inSavedList(entry)
    if not (self:isLoggedIn() and entry.host) then return false end
    local c = self.cache:readSetting("_saved")
    for _i, e in ipairs(c and c.entries or {}) do
        if Sync.samePost(e, entry) then return true end
    end
    return false
end

--- Adds a post to the saved posts of the Substack account, or removes it. The
-- list here only changes once Substack has accepted it, so the two agree.
function Substack:setInSavedList(entry, saved)
    if not self:isLoggedIn() then
        showMsg(_("Sign in first: Saved is a list in your Substack account. See Account in the Substack menu."))
        return
    end
    self:online(function()
        Trapper:info(saved and _("Adding to Saved…") or _("Removing from Saved…"))
        local id, err = entry.post.id, nil
        if not id then -- downloaded by an old version
            local post
            post, err = self.net:post_(entry.host, entry.post.slug)
            id = post and tonumber(post.id)
            entry.post.id = id
        end
        local ok
        if id then ok, err = self.net:setPostSaved(id, saved) end
        Trapper:clear()
        if not ok then
            showMsg(T(saved and _("Could not add this to Saved.\n\n%1") or _("Could not remove this from Saved.\n\n%1"),
                self.net.friendly(err)))
            return
        end
        local c = self.cache:readSetting("_saved") or { entries = {}, fetched = 0 }
        self.cache:saveSetting("_saved", { entries = Sync.changeSaved(c.entries or {}, entry, saved), fetched = c.fetched })
        self.cache:flush()
        table.insert(self.saved_changes, { entry = entry, saved = saved, at = os.time() })
        self:refreshMenus()
        showMsg(saved and _("Added to Saved, here and in the Substack app.")
            or _("Removed from Saved, here and in the Substack app."), 2)
    end)
end

--- Button for the long-press menus, or nil when signed out.
function Substack:savedButton(entry)
    if not self:isLoggedIn() or not (entry.host and entry.post.slug) then return nil end
    local saved = self:inSavedList(entry)
    return { saved and _("Remove from Saved") or _("Add to Saved"), function() self:setInSavedList(entry, not saved) end }
end

--- The same for the article that is open. Returns entry, or nil.
function Substack:openArticleEntry()
    local path = self:openFilePath()
    local a = path and self.library:get(path)
    return a and a.host and a.slug and savedEntry(a) or nil
end

function Substack:onSubstackToggleSaved()
    local entry = self:openArticleEntry()
    if not entry then return end
    self:setInSavedList(entry, not self:inSavedList(entry))
    return true
end

function Substack:libraryItemMenu(e, origin)
    local a = e.meta
    local rows = { { { _("Read"), function() self:openFile(e.path, origin) end } } }
    local mark
    if e.status == "finished" then
        mark = { _("Mark as unread"), function()
            self.library:setOverride(e.path, "unread")
            self:setKOStatus(e.path, nil)
            self:refreshMenus()
        end }
    else
        mark = { _("Mark as finished"), function()
            self.library:setOverride(e.path, "finished")
            self:setKOStatus(e.path, "complete")
            self:refreshMenus()
        end }
    end
    table.insert(rows, { mark, { a.kept and _("Don't keep") or _("Keep (never auto-delete)"), function()
        self.library:setKept(e.path, not a.kept)
        self:refreshMenus()
    end } })
    local bookmark = a.host and self:savedButton(savedEntry(a))
    if bookmark then table.insert(rows, { bookmark }) end
    local more = {}
    if a.host and a.slug then
        -- Fetch the post again (e.g. after changing the image or comments setting).
        more[#more + 1] = { _("Re-download"), function() self:redownload(e) end }
    end
    more[#more + 1] = { _("Delete"), function()
        UIManager:show(ConfirmBox:new{
            text = T(_("Delete “%1”?"), a.title or ""),
            ok_text = _("Delete"),
            ok_callback = function()
                self.library:delete(e.path)
                self:refreshMenus()
            end,
        })
    end }
    table.insert(rows, more)
    if a.host then
        local pub = self:pubByHost(a.host)
        local source = { { pub and T(_("All posts from %1"), pub.name) or T(_("Browse %1"), a.publication or a.host), function()
            self:showArchive(pub or { host = a.host, name = a.publication or SH.displayName(a.host) })
        end } }
        if not pub then
            source[2] = { _("Follow"), function() self:followPub(a.host, a.publication) end }
        end
        table.insert(rows, source)
    end
    buttonDialog(joined(a.title or "", nil) .. "\n" .. joined(SH.whoLabel(a.publication, self.library:handleOf(a)), a.author), rows)
end

function Substack:redownload(e)
    local a = e.meta
    if self:openFilePath() == e.path then
        showMsg(_("Close this article first, then re-download it from the Inbox."))
        return
    end
    self:online(function()
        Trapper:info(T(_("Re-downloading “%1”…"), a.title or a.slug))
        local saved, err = self:downloadPost(a.host, a.publication or SH.displayName(a.host), { slug = a.slug })
        Trapper:clear()
        if saved then
            self:refreshMenus()
            showMsg(_("Re-downloaded."), 2)
        else
            showMsg(T(_("Could not re-download:\n%1"), tostring(err)))
        end
    end)
end

--- Row for a post that may or may not be saved. entry = { post, pub, show_pub, origin }
function Substack:postItem(entry)
    local post, pub, origin = entry.post, entry.pub, entry.origin
    local saved, path = self:isSaved(pub.name, post)
    local pub_entry = { host = pub.host, name = pub.name, post = post }
    local status, percent
    if saved and self.library:get(path) then status, percent = self.library:status(path) end
    local right
    if status == "reading" then right = string.format("%d%%", math.floor((percent or 0) * 100))
    elseif status == "finished" then right = "✓"
    elseif saved then right = _("Downloaded") end
    local item
    local function open()
        if origin then origin.index = item.idx end
        self:openPost(pub.host, pub.name, post, false, true, origin)
    end
    item = {
        kind = "article", text = str(post.title) or str(post.slug) or "?", subtitle = usefulSubtitle(post.subtitle),
        meta = joined(entry.show_pub and pub.name or nil, niceDate(post.post_date), SH.readingTime(post.wordcount),
            post.type == "podcast" and _("Audio") or nil, Fetch.isPaid(post) and _("Paid") or nil,
            not (origin and origin.tab == "saved") and self:inSavedList(pub_entry) and _("Saved") or nil),
        right = right,
        progress = status == "reading" and percent or nil,
        dim = status == "finished",
        initial = initialOf(pub.name),
        thumb = str(post.cover_image) and { url = post.cover_image } or nil,
        action = open,
        hold_action = function()
            local rows = { { { _("Read now"), open } } }
            if saved then
                rows[1][2] = { _("Re-download"), function() self:openPost(pub.host, pub.name, post, true, false) end }
            else
                rows[1][2] = { _("Download"), function() self:openPost(pub.host, pub.name, post, false, false) end }
            end
            local bookmark = self:savedButton({ host = pub.host, name = pub.name, post = Fetch.slimPost(post) })
            if bookmark then table.insert(rows, { bookmark }) end
            if not self:pubByHost(pub.host) then
                table.insert(rows, { { T(_("Follow %1"), pub.name), function() self:followPub(pub.host, pub.name) end } })
            elseif entry.show_pub then
                table.insert(rows, { { T(_("All posts from %1"), pub.name), function() self:showArchive(self:pubByHost(pub.host)) end } })
            end
            local subtitle = usefulSubtitle(post.subtitle)
            buttonDialog((str(post.title) or "") .. (subtitle and ("\n\n" .. subtitle) or ""), rows)
        end,
    }
    return item
end

---------------------------------------------------------------------------
-- Home: tabs
---------------------------------------------------------------------------

local TABS = { "inbox", "latest", "saved", "publications" }

function Substack:homeShown()
    return Shared.home ~= nil and UIManager:isWidgetShown(Shared.home)
end

function Substack:homeTabs()
    local unread = self.library:unreadCount()
    return {
        { id = "inbox", text = unread > 0 and T(_("Inbox (%1)"), unread) or _("Inbox") },
        { id = "latest", text = _("Latest") },
        { id = "saved", text = _("Saved") },
        { id = "publications", text = _("Publications") },
    }
end

function Substack:statusLine()
    local running = Sync.statusText()
    if running then return running .. " · " .. _("tap to stop") end
    local last = self.settings:readSetting("last_sync")
    if not last then return _("Tap here to sync") end
    return T(_("Synced %1 · tap to sync"), ago(last))
end

function Substack:refreshStatus()
    if self:homeShown() then Shared.home:setStatus(self:statusLine()) end
end

--- Opens the home screen on a tab, or switches to it if it's already open.
-- index: the item to show (to return where an article was opened from).
function Substack:showHome(tab, index)
    self:scanLibrary()
    -- When posts aren't downloaded by themselves, Latest is where to choose them.
    tab = tab or Shared.tab or (self.settings:nilOrTrue("auto_download") and "inbox" or "latest")
    if self:homeShown() then
        -- Close whatever was opened on top of it.
        for i = #Shared.menus, 1, -1 do
            local m = Shared.menus[i]
            if m ~= Shared.home then UIManager:close(m) table.remove(Shared.menus, i) end
        end
        self:switchTab(tab, index)
        return
    end
    Shared.tab = tab
    Shared.positions = {}
    Shared.home = self:newList{
        title = _("Substack"),
        items = function() return self:tabItems(Shared.tab) end,
        empty = function() return self:tabEmpty(Shared.tab) end,
        subtitle = function() return self:statusLine() end,
        tabs = function() return self:homeTabs() end,
        active_tab = function() return Shared.tab end,
        on_tab = function(id) self:switchTab(id) end,
        on_status = function() if Sync.isRunning() then Sync.confirmStop() else self:sync() end end,
        menu = function(list) self:homeMenu(list) end,
        index = index,
    }
    self:tabShown(tab)
    Sync.autoIfDue()
end

function Substack:switchTab(tab, index)
    local home = Shared.home
    if tab ~= Shared.tab then Shared.positions[Shared.tab] = home:firstVisibleIndex() end
    local same = tab == Shared.tab
    Shared.tab = tab
    -- Tapping the open tab goes back to the top.
    home.reload(index or (not same and Shared.positions[tab]) or 1)
    self:tabShown(tab)
end

--- The saved list comes from Substack: refresh it now and then when it's looked at.
function Substack:tabShown(tab)
    if tab ~= "saved" or not self:isLoggedIn() or Sync.isRunning() then return end
    local c = self.cache:readSetting("_saved")
    if c and os.time() - (c.fetched or 0) < SAVED_REFRESH_AFTER then return end
    if os.time() - (Shared.saved_tried or 0) < 60 then return end
    Shared.saved_tried = os.time()
    local ok, connected = pcall(function() return NetworkMgr:isConnected() end)
    if ok and connected then Sync.start({ mode = "saved" }) end
end

function Substack:tabItems(tab)
    if tab == "latest" then return self:latestItems() end
    if tab == "saved" then return self:savedItems() end
    if tab == "publications" then return self:publicationItems() end
    return self:inboxItems()
end

function Substack:tabEmpty(tab)
    local new_here = #self.publications == 0 and not self:isLoggedIn()
    if tab == "saved" then
        if not self:isLoggedIn() then
            return { text = _("Posts you bookmark in the Substack app on your phone appear here.\n\nSign in to see them."),
                     button = _("Sign in"), callback = function() self:signInDialog() end }
        end
        return { text = _("No saved posts yet.\n\nLong-press a post and choose “Add to Saved”, or bookmark it in the Substack app."),
                 button = _("Refresh"), callback = function() Sync.start({ mode = "saved" }) end }
    end
    if new_here then
        return { text = _("Welcome to Substack for KOReader.\n\nSign in to bring in the publications you follow, or add one by its address."),
                 button = _("Get started"), callback = function() self:getStarted() end }
    end
    if tab == "inbox" and Shared.short_only then
        return { text = _("No short articles in your Inbox right now."), button = _("Show all articles"),
                 callback = function() Shared.short_only = nil self:refreshMenus() end }
    end
    if tab == "inbox" and not self.settings:nilOrTrue("auto_download") then
        return { text = _("Nothing to read here. Posts you download under Latest appear in your Inbox."),
                 button = _("Go to Latest"), callback = function() self:switchTab("latest") end }
    end
    if tab == "inbox" and #self.library:list("all") > 0 then
        return { text = _("You're all caught up."), button = _("Sync now"), callback = function() self:sync() end }
    end
    return { text = _("Nothing here yet. Sync to download new posts."), button = _("Sync now"),
             callback = function() self:sync() end }
end

function Substack:signInDialog()
    buttonDialog(_("Sign in to Substack"), {
        { { _("With an email code (easiest)"), function() self:emailCodeDialog() end } },
        { { _("With email & password"), function() self:loginDialog() end } },
        { { _("With a cookie file"), function() self:cookieFromFile() end } },
    })
end

function Substack:getStarted()
    buttonDialog(_("How would you like to start?"), {
        { { _("Sign in and import my subscriptions"), function() self:signInDialog() end } },
        { { _("Add a publication by its address"), function() self:addPublicationDialog() end } },
        { { _("Restore a backup or OPML file"), function() self:restoreDialog() end } },
    })
end

function Substack:isGrouped()
    return self.settings:isTrue("group_by_writer")
end

--- Articles under foldable writer headings. origin applies to every article.
function Substack:groupedItems(kind, origin)
    local items = {}
    local collapsed = self.settings:readSetting("collapsed_writers") or {}
    for _i, g in ipairs(self.library:groups(kind)) do
        local label = g.meta.publication or SH.whoLabel(nil, g.handle)
        items[#items + 1] = {
            kind = "section", text = label, folded = collapsed[g.key] and true or false,
            right = joined(g.reading > 0 and T(_("%1 reading"), g.reading) or nil,
                g.unread > 0 and T(_("%1 new"), g.unread) or nil,
                g.reading + g.unread == 0 and tostring(g.count) or nil),
            action = function()
                local c = self.settings:readSetting("collapsed_writers") or {}
                c[g.key] = (not c[g.key]) or nil
                self.settings:saveSetting("collapsed_writers", c)
                self.settings:flush()
                self:refreshMenus()
            end,
            -- Long-press: just this writer, full screen.
            hold_action = function() self:showLibraryList(kind, { key = g.key, label = label }) end,
        }
        if not collapsed[g.key] then
            for _j, e in ipairs(g.entries) do items[#items + 1] = self:libraryItem(e, origin, true) end
        end
    end
    return items
end

function Substack:inboxItems()
    self:applyLibraryPrefs()
    local kind = Shared.short_only and "short" or "inbox"
    local origin = { kind = "home", tab = "inbox" }
    if self:isGrouped() then return self:groupedItems(kind, origin) end
    local items = {}
    for _i, e in ipairs(self.library:list(kind)) do items[#items + 1] = self:libraryItem(e, origin) end
    return items
end

function Substack:latestItems()
    local entries = {}
    for _i, pub in ipairs(self.publications) do
        local c = (not pub.muted) and self:cached(pub.host)
        for j = 1, math.min(10, #((c and c.posts) or {})) do
            entries[#entries + 1] = { post = c.posts[j], pub = pub, show_pub = true, origin = { kind = "home", tab = "latest" } }
        end
    end
    table.sort(entries, function(a, b) return (a.post.post_date or "") > (b.post.post_date or "") end)
    Shared.latest_entries = entries
    local items = {}
    for _i, e in ipairs(entries) do items[#items + 1] = self:postItem(e) end
    return items
end

function Substack:savedItems()
    local items = {}
    if not self:isLoggedIn() then return items end
    local c = self.cache:readSetting("_saved")
    for _i, s in ipairs(c and c.entries or {}) do
        local pub = self:pubByHost(s.host) or { host = s.host, name = s.name }
        items[#items + 1] = self:postItem({ post = s.post, pub = { host = pub.host, name = pub.name }, show_pub = true,
                                            origin = { kind = "home", tab = "saved" } })
    end
    return items
end

---------------------------------------------------------------------------
-- Home: publications
---------------------------------------------------------------------------

function Substack:publicationItems()
    local items = {}
    if #self.publications == 0 and #self.people == 0 then return items end
    items[1] = { kind = "row", text = _("+  Add publication…"), action = function() self:addPublicationDialog() end }
    for _i, pub in ipairs(self.publications) do
        local c = self:cached(pub.host)
        local latest = c and c.posts and c.posts[1]
        items[#items + 1] = {
            kind = "article", text = pub.name, dim = pub.muted,
            meta = pub.muted and _("Muted") or joined(pub.auto == false and _("No auto-download") or nil,
                latest and str(latest.title) or (pub.handle and ("@" .. pub.handle)) or pub.host),
            right = latest and niceDate(latest.post_date) or nil,
            initial = initialOf(pub.name),
            thumb = str(pub.logo) and { url = pub.logo } or nil,
            action = function() self:showArchive(pub) end,
            hold_action = function() self:publicationMenu(pub) end,
        }
    end
    if #self.people > 0 then
        items[#items + 1] = { kind = "section", text = _("People you follow"), right = tostring(#self.people) }
        for _i, person in ipairs(self.people) do
            items[#items + 1] = {
                kind = "article", text = person.name or ("@" .. tostring(person.handle)), dim = person.muted,
                meta = joined(person.handle and ("@" .. person.handle) or nil,
                    person.muted and _("Muted") or (person.auto == false and _("No auto-download") or nil)),
                initial = initialOf(person.name or person.handle),
                action = function() self:showPerson(person) end,
                hold_action = function() self:personMenu(person) end,
            }
        end
    end
    return items
end

local function removeFrom(list, value)
    for i, v in ipairs(list) do
        if v == value then table.remove(list, i) return end
    end
end

function Substack:publicationMenu(pub)
    buttonDialog(SH.whoLabel(pub.name, pub.handle) .. "\n" .. pub.host, {
        { { pub.muted and _("Unmute") or _("Mute (hide from Inbox, no downloads)"), function()
            -- Muted: still browsable here, but nothing lands in the Inbox.
            pub.muted = (not pub.muted) or nil
            self:saveSettings()
            self:applyLibraryPrefs()
            self:refreshMenus()
        end } },
        { { pub.auto == false and _("Turn on auto-download on sync") or _("Turn off auto-download on sync"), function()
            if pub.auto == false then pub.auto = nil else pub.auto = false end
            self:saveSettings()
            self:refreshMenus()
        end } },
        { { T(_("Publications %1 recommends"), pub.name), function() self:showRecommendations({ pub }) end } },
        { { _("Unfollow"), function()
            UIManager:show(ConfirmBox:new{
                text = T(_("Stop following %1? Saved articles stay."), pub.name),
                ok_text = _("Unfollow"),
                ok_callback = function()
                    removeFrom(self.publications, pub)
                    self:saveSettings()
                    self:refreshMenus()
                end,
            })
        end } },
    })
end

function Substack:personMenu(person)
    local who = SH.whoLabel(person.name, person.handle)
    buttonDialog(who, {
        { { person.muted and _("Unmute") or _("Mute (no downloads)"), function()
            person.muted = (not person.muted) or nil
            self:saveSettings()
            self:refreshMenus()
        end } },
        { { _("Unfollow (on this device)"), function()
            UIManager:show(ConfirmBox:new{
                text = T(_("Stop syncing %1 here? Saved articles stay. (This doesn't unfollow them on Substack.)"), who),
                ok_text = _("Unfollow"),
                ok_callback = function()
                    removeFrom(self.people, person)
                    self:saveSettings()
                    self:refreshMenus()
                end,
            })
        end } },
    })
end

---------------------------------------------------------------------------
-- Home: the menu icon
---------------------------------------------------------------------------

function Substack:sortDialog()
    local current = self.settings:readSetting("inbox_sort") or "newest"
    local rows = {}
    for _i, key in ipairs({ "newest", "oldest", "shortest", "publication" }) do
        rows[#rows + 1] = { { (key == current and "✓  " or "") .. SORT_LABELS[key], function()
            self.settings:saveSetting("inbox_sort", key)
            self.settings:flush()
            self:applyLibraryPrefs()
            self:refreshMenus()
        end } }
    end
    buttonDialog(_("Sort the Inbox"), rows)
end

function Substack:markAllFinished(kind, group)
    local todo = {}
    for _i, e in ipairs(self.library:list(kind, group and group.key)) do
        if e.status ~= "finished" then todo[#todo + 1] = e end
    end
    if #todo == 0 then showMsg(_("Nothing to mark."), 2) return end
    UIManager:show(ConfirmBox:new{
        text = T(_("Mark %1 article(s) as finished, including ones you've started? They move to the Archive."), #todo),
        ok_text = _("Mark finished"),
        ok_callback = function()
            for _i, e in ipairs(todo) do
                self.library:setOverride(e.path, "finished", true)
                self:setKOStatus(e.path, "complete")
            end
            self:refreshMenus()
        end,
    })
end

local function menuAnchor(list)
    return function()
        local button = list.title_bar.title_bar.left_button
        return button and button.image and button.image.dimen
    end
end

function Substack:homeMenu(list)
    local rows = {}
    local function add(text, fn) rows[#rows + 1] = { { text, fn } } end
    if Sync.isRunning() then add(_("Stop syncing"), Sync.confirmStop) else add(_("Sync now"), function() self:sync() end) end
    if Shared.tab == "inbox" then
        add(T(_("Sort: %1"), SORT_LABELS[self.settings:readSetting("inbox_sort") or "newest"]), function() self:sortDialog() end)
        add(self:isGrouped() and _("Show as one list") or _("Group by writer"), function()
            self.settings:saveSetting("group_by_writer", not self:isGrouped())
            self.settings:flush()
            Shared.home.reload(1)
        end)
        if self:isGrouped() then
            local collapsed = self.settings:readSetting("collapsed_writers") or {}
            local groups, any_open = self.library:groups("inbox"), false
            for _i, g in ipairs(groups) do if not collapsed[g.key] then any_open = true end end
            add(any_open and _("Collapse all writers") or _("Expand all writers"), function()
                local c = {}
                if any_open then for _i, g in ipairs(groups) do c[g.key] = true end end
                self.settings:saveSetting("collapsed_writers", c)
                self.settings:flush()
                Shared.home.reload(1)
            end)
        end
        local minutes = self.settings:readSetting("short_minutes") or 5
        add(Shared.short_only and _("Show all lengths") or T(_("Short reads only (up to %1 min)"), minutes), function()
            Shared.short_only = not Shared.short_only or nil
            Shared.home.reload(1)
        end)
        add(_("Mark all as finished…"), function() self:markAllFinished(Shared.short_only and "short" or "inbox") end)
    elseif Shared.tab == "latest" then
        if self.settings:nilOrTrue("auto_download") then
            add(_("Refresh the list only"), function() Sync.start({ mode = "check" }) end)
        end
        add(_("Save all in this list for offline…"), function() self:confirmSaveAll(Shared.latest_entries or {}) end)
    elseif Shared.tab == "saved" then
        if self:isLoggedIn() then add(_("Refresh this list"), function() Sync.start({ mode = "saved" }) end) end
    else
        add(_("Add publication…"), function() self:addPublicationDialog() end)
        if self:isLoggedIn() then
            add(_("Import my subscriptions & the people I follow"), function() self:importSubscriptions() end)
        end
    end
    add(_("My reading (stats)"), function() self:showDashboard() end)
    rows[#rows + 1] = { { _("Library"), function() self:showPanel(1) end }, { _("Discover"), function() self:showPanel(2) end } }
    rows[#rows + 1] = { { _("Account"), function() self:showPanel(3) end }, { _("Settings"), function() self:showPanel(4) end } }
    buttonDialog(nil, rows, { anchor = menuAnchor(list), align = "left", width_factor = 0.6 })
end

--- Library, Discover, Account and Settings as a KOReader menu over the home
-- screen: the same entries as under Tools, so check marks and help work.
function Substack:showPanel(tab)
    local tabs = { self:libraryMenu(), self:discoverMenu(), self:accountMenu(), self:settingsMenu() }
    for i, icon in ipairs({ "appbar.filebrowser", "appbar.search", "home", "appbar.settings" }) do tabs[i].icon = icon end
    local container = CenterContainer:new{ ignore = "height", dimen = Screen:getSize() }
    local menu = TouchMenu:new{
        width = Screen:getWidth(), last_index = tab, tab_item_table = tabs, show_parent = container,
    }
    menu.close_callback = function()
        UIManager:close(container)
        -- A setting may have changed what the lists show.
        self:refreshMenus()
    end
    container[1] = menu
    UIManager:show(container)
end

---------------------------------------------------------------------------
-- Library lists (Archive / Kept / All, one writer)
---------------------------------------------------------------------------

local LIST_TITLES = {
    inbox = _("Inbox"), short = _("Short reads"), archive = _("Archive (finished)"),
    kept = _("Kept & highlighted"), all = _("All saved articles"),
}
local EMPTY_TEXT = {
    archive = _("Finished articles appear here."), kept = _("Articles you keep or highlight appear here."),
    all = _("No saved articles yet."),
}

--- kind: "inbox" | "short" (both on the home screen) | "archive" | "kept" | "all".
-- group (optional): { key, label } to show only one writer's articles.
function Substack:showLibraryList(kind, group, index)
    if (kind == "inbox" or kind == "short") and not group then
        Shared.short_only = kind == "short" or nil
        self:showHome("inbox", index)
        return
    end
    self:scanLibrary()
    local origin = { kind = "library", list = kind, group = group and group.key, group_label = group and group.label }
    self:newList{
        title = group and group.label or LIST_TITLES[kind],
        subtitle = function() return counted(#self.library:list(kind, group and group.key), _("1 article"), _("%1 articles")) end,
        items = function()
            self:applyLibraryPrefs()
            if kind == "all" and self:isGrouped() then return self:groupedItems(kind, origin) end
            local items = {}
            for _i, e in ipairs(self.library:list(kind, group and group.key)) do
                items[#items + 1] = self:libraryItem(e, origin, group ~= nil)
            end
            return items
        end,
        empty = { text = group and _("Nothing left from this writer.") or EMPTY_TEXT[kind] },
        menu = kind ~= "archive" and function(list)
            buttonDialog(nil, { { { _("Mark all as finished…"), function() self:markAllFinished(kind, group) end } } },
                { anchor = menuAnchor(list), align = "left", width_factor = 0.6 })
        end or nil,
        index = index,
    }
end

---------------------------------------------------------------------------
-- Post lists (one publication or person)
---------------------------------------------------------------------------

function Substack:confirmSaveAll(entries)
    if #entries == 0 then return end
    UIManager:show(ConfirmBox:new{
        text = T(_("Download all %1 posts in this list that aren't saved yet?"), #entries),
        ok_text = _("Download"),
        ok_callback = function() self:saveAll(entries) end,
    })
end

--- state = { title, subtitle, entries, origin, refresh = fn|nil, load_more = fn|nil, has_more, follow = pub|nil }
function Substack:showPostList(state, index)
    state.list = self:newList{
        title = state.title,
        subtitle = function()
            return state.updated and T(_("Updated %1"), ago(state.updated)) or counted(#state.entries, _("1 post"), _("%1 posts"))
        end,
        items = function()
            local items = {}
            if state.follow and not self:pubByHost(state.follow.host) then
                items[1] = { kind = "row", text = T(_("+  Follow %1"), state.follow.name),
                             action = function() self:followPub(state.follow.host, state.follow.name) end }
            end
            for _i, e in ipairs(state.entries) do
                e.origin = state.origin
                items[#items + 1] = self:postItem(e)
            end
            if state.has_more and state.load_more then
                items[#items + 1] = { kind = "row", text = _("Load older posts…"), action = state.load_more }
            end
            return items
        end,
        empty = { text = _("No posts.") },
        menu = function(list)
            local rows = {}
            if state.refresh then rows[#rows + 1] = { { _("Refresh"), state.refresh } } end
            rows[#rows + 1] = { { _("Save all in this list for offline…"), function() self:confirmSaveAll(state.entries) end } }
            local pub = state.follow and self:pubByHost(state.follow.host)
            if pub then rows[#rows + 1] = { { _("Mute, unfollow and more…"), function() self:publicationMenu(pub) end } } end
            buttonDialog(nil, rows, { anchor = menuAnchor(list), align = "left", width_factor = 0.6 })
        end,
        index = index,
    }
end

function Substack:showArchive(pub, index)
    local function entriesFrom(posts)
        local list = {}
        for _i, p in ipairs(posts) do list[#list + 1] = { post = p, pub = pub } end
        return list
    end
    local state = { title = pub.name, entries = {}, has_more = true, follow = pub,
                    origin = { kind = "archive", host = pub.host, name = pub.name } }
    local function show(goto_index)
        if state.list then state.list.reload(goto_index) else self:showPostList(state, index) end
    end
    local function fetchInner(offset)
        Trapper:info(T(_("Loading %1…"), pub.name))
        local posts, err_or_feed = self.net:archive(pub.host, offset, PAGE_SIZE)
        Trapper:clear()
        if not posts then
            showMsg(T(offset > 0 and _("Could not load older posts from %1:\n%2") or _("Could not load %1:\n%2"),
                pub.name, Net.friendly(err_or_feed)))
            return
        end
        if offset == 0 and #posts == 0 then
            showMsg(T(_("%1 has no posts yet."), pub.name))
            return
        end
        local c = self:cachePosts(pub.host, posts)
        if offset == 0 then
            state.entries = entriesFrom(c.posts)
            state.updated = c.fetched
            state.has_more = true -- older posts can come from the 50-post page or the sitemap
            show(1)
            return
        end
        local seen = {}
        for _i, e in ipairs(state.entries) do
            if e.post.slug then seen[e.post.slug] = true end
        end
        local function addNew(list)
            local n = 0
            for _i, p in ipairs(list or {}) do
                if str(p.slug) and not seen[p.slug] then
                    seen[p.slug] = true
                    local slim = Fetch.slimPost(p)
                    slim.from_sitemap = p.from_sitemap
                    state.entries[#state.entries + 1] = { post = slim, pub = pub }
                    n = n + 1
                end
            end
            return n
        end
        local added = addNew(posts)
        if added > 0 and err_or_feed ~= "no_offset" then
            -- Paging still works for this publication.
            state.has_more = #posts >= PAGE_SIZE
        elseif added > 0 then
            -- Got the 50-post page; the sitemap is the next (and last) step.
            state.has_more = true
        else
            -- Nothing new from the API: use the sitemap, which lists every post.
            Trapper:info(T(_("Loading the full post list for %1…"), pub.name))
            local all, serr = self.net:sitemapPosts(pub.host)
            Trapper:clear()
            added = addNew(all)
            state.has_more = false
            if added == 0 then
                show()
                if all then
                    showMsg(T(_("No older posts from %1."), pub.name), 3)
                else
                    showMsg(T(_("Could not load older posts from %1:\n%2"), pub.name, Net.friendly(serr)))
                end
                return
            end
        end
        -- Keep the list in date order after merging.
        table.sort(state.entries, function(a, b)
            return (a.post.post_date or "") > (b.post.post_date or "")
        end)
        show()
    end
    local function fetch(offset)
        self:online(function()
            -- An error here would otherwise take the whole list (or KOReader) down silently.
            local ok, e = pcall(fetchInner, offset)
            if not ok then
                Trapper:clear()
                logger.err("Substack: loading posts failed", pub.host, offset, e)
                showMsg(T(_("Something went wrong loading %1:\n%2"), pub.name, tostring(e)))
            end
        end)
    end
    state.refresh = function() fetch(0) end
    state.load_more = function() fetch(#state.entries) end
    local c = self:cached(pub.host)
    if c and c.posts and #c.posts > 0 then
        state.entries = entriesFrom(c.posts)
        state.updated = c.fetched
        show()
    else
        fetch(0)
    end
end

--- A person's recent posts (from their Substack profile).
function Substack:showPerson(person, index)
    local who = SH.whoLabel(person.name, person.handle)
    self:online(function()
        Trapper:info(T(_("Loading %1…"), who))
        local feed, err = self.net:profileFeed(person.id)
        Trapper:clear()
        if not feed then
            showMsg(T(_("Could not load %1:\n%2"), who, Net.friendly(err)))
            return
        end
        local entries = {}
        for _i, e in ipairs(feed.posts) do
            local followed = self:pubByHost(e.host)
            entries[#entries + 1] = {
                post = e.post, show_pub = true,
                pub = { host = e.host, name = followed and followed.name or e.pub_name or SH.displayName(e.host), handle = person.handle },
            }
        end
        self:showPostList({ title = who, entries = entries, origin = { kind = "person", id = person.id } }, index)
    end)
end

---------------------------------------------------------------------------
-- Publications found by search or recommendation, digests
---------------------------------------------------------------------------

function Substack:showPubList(title, pubs)
    self:newList{
        title = title,
        subtitle = _("Tap to preview · long-press to follow"),
        items = function()
            local items = {}
            for _i, p in ipairs(pubs) do
                local following = self:pubByHost(p.host) ~= nil
                items[#items + 1] = {
                    kind = "article", text = p.name, meta = p.description or p.host,
                    right = following and _("Following") or (p.count and p.count > 1 and ("×" .. p.count) or nil),
                    initial = initialOf(p.name),
                    action = function() self:showArchive({ host = p.host, name = p.name }) end,
                    hold_action = function() self:followPub(p.host, p.name) end,
                }
            end
            return items
        end,
        empty = { text = _("Nothing found.") },
    }
end

local function deleteBook(path)
    os.remove(path)
    local sdr = path:gsub("%.%w+$", ".sdr")
    if lfs.attributes(sdr, "mode") == "directory" then
        for n in lfs.dir(sdr) do
            if n ~= "." and n ~= ".." then os.remove(sdr .. "/" .. n) end
        end
        lfs.rmdir(sdr)
    end
end
Substack.deleteBook = function(_self, path) deleteBook(path) end

--- Saved digests, newest first. Works offline.
function Substack:showDigests(index)
    local dir = self:getDownloadDir() .. "/Digests"
    self:newList{
        title = _("Digests"),
        items = function()
            local files = {}
            if lfs.attributes(dir, "mode") == "directory" then
                for name in lfs.dir(dir) do
                    if name:match("%.epub$") then
                        local full = dir .. "/" .. name
                        files[#files + 1] = { path = full, name = name:gsub("%.epub$", ""),
                                              t = lfs.attributes(full, "modification") or 0 }
                    end
                end
            end
            table.sort(files, function(a, b) return a.t > b.t end)
            local items = {}
            for _i, f in ipairs(files) do
                local item
                item = {
                    kind = "article", text = f.name, meta = niceDate(os.date("%Y-%m-%d", f.t)), initial = "D",
                    action = function() self:openFile(f.path, { kind = "digests", index = item.idx }) end,
                    hold_action = function()
                        UIManager:show(ConfirmBox:new{
                            text = T(_("Delete “%1”?"), f.name),
                            ok_text = _("Delete"),
                            ok_callback = function() deleteBook(f.path) self:refreshMenus() end,
                        })
                    end,
                }
                items[#items + 1] = item
            end
            return items
        end,
        empty = { text = _("No digests yet. A digest bundles your unread articles into one e-book."),
                  button = _("Make a digest"), callback = function() self:createDigest(7) end },
        index = index,
    }
end

end
