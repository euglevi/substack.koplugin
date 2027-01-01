--[[
Sync: which posts to fetch, and applying the results.

Sync.task() does the network work. It normally runs in a background process
(substack_worker.lua) and reports through emit(record); the same function runs
in the foreground if no process can be started. Everything that changes
KOReader's state happens in Sync.apply() / Sync.finish().
]]

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local SH = require("substack_html")
local Epub = require("substack_epub")
local Fetch = require("substack_fetch")
local Thumbs = require("substack_thumbs")
local Worker = require("substack_worker")

local str = Fetch.str

local Sync = {
    -- Module-level on purpose: KOReader runs separate plugin instances for the
    -- reader and the file browser, and a sync outlives both.
    plugin = nil,    -- the instance currently on screen
    current = nil,   -- the running sync (see Sync.start), or nil
    PART_SUFFIX = ".part-bg",
    MIN_AUTO_INTERVAL = 3 * 3600,
    MIN_RETRY_INTERVAL = 15 * 60,
}

-- Not in cache/: KOReader treats loose files there as cached pages and deletes them.
local function journalPath(name)
    return DataStorage:getSettingsDir() .. "/substack_" .. name .. ".journal"
end

---------------------------------------------------------------------------
-- The work (no UI, no settings: may run in another process)
---------------------------------------------------------------------------

--- ctx = {
--   mode = "full" | "check" (only refresh the post lists) | "saved" (only the saved list),
--   net, fetch, publications, people, per_pub, max_new, cutoff (ISO date or ""),
--   download = false to only refresh the lists and let the person choose,
--   skip_podcasts, saved = include posts saved in the Substack app,
--   low_space = function() -> low?, free_mb; prefetch = function(cover_url) }
-- emit(record) returns false when the person asked to stop.
function Sync.task(ctx, emit)
    local net, fetch = ctx.net, ctx.fetch
    local full = ctx.mode == "full"
    local downloads = full and ctx.download ~= false
    local pubs = ctx.mode == "saved" and {} or ctx.publications
    -- (Their posts only arrive as downloads. Skipped, they are picked up later.)
    local people = downloads and ctx.people or {}
    local by_host = {}
    for _i, p in ipairs(ctx.publications) do by_host[p.host] = p end

    local pool, in_pool = {}, {}
    local function addToPool(pub, post)
        local key = pub.host .. "|" .. tostring(post.slug)
        if in_pool[key] then return false end
        in_pool[key] = true
        pool[#pool + 1] = { pub = pub, post = post }
        return true
    end
    local function wanted(post)
        return not (ctx.skip_podcasts and post.type == "podcast")
    end

    -- Phase 1: check every publication and collect its newest posts (up to
    -- per_pub each). Nothing is downloaded yet.
    for i, pub in ipairs(pubs) do
        if not (ctx.mode == "check" and pub.muted) then
            if not emit({ t = "progress", stage = "check", i = i, n = #pubs, name = pub.name }) then return end
            local posts, err = net:archive(pub.host, 0, math.max(ctx.per_pub, 12))
            if posts then
                local slim = {}
                for _j, p in ipairs(posts) do
                    if type(p) == "table" and str(p.slug) then slim[#slim + 1] = Fetch.slimPost(p) end
                end
                local rec = { t = "pub", host = pub.host, posts = slim }
                -- Look up the logo once, and the real name if the publication was
                -- added by address (then only the subdomain is known).
                local unnamed = not pub.name_checked and pub.name == SH.displayName(pub.host)
                if unnamed or not pub.logo_checked then
                    local name, logo, reached = net:publicationInfo(pub.host)
                    rec.info_checked, rec.logo = reached, logo
                    if unnamed and name then
                        rec.name = name
                        pub.name = name
                    end
                end
                local since = pub.last_seen or ""
                if ctx.cutoff > since then since = ctx.cutoff end
                local newest, candidates = pub.last_seen, {}
                for _j, p in ipairs(posts) do
                    local d = str(p.post_date) or ""
                    if d > since and wanted(p) then candidates[#candidates + 1] = p end
                    if not newest or d > newest then newest = d end
                end
                if full then
                    rec.last_seen = newest
                    if not downloads then
                        rec.fresh = not pub.muted and #candidates or 0
                    elseif pub.auto ~= false and not pub.muted then
                        for j = 1, math.min(ctx.per_pub, #candidates) do
                            if not fetch:isSaved(pub.name, candidates[j]) then addToPool(pub, candidates[j]) end
                        end
                    end
                end
                emit(rec)
            else
                emit({ t = "failed", name = pub.name, err = tostring(err) })
                logger.warn("Substack: sync failed for", pub.host, err)
            end
        end
    end

    -- People you follow who have no publication of their own: their newest
    -- posts, wherever they were published.
    for i, person in ipairs(people) do
        if not person.muted and person.auto ~= false then
            local who = SH.whoLabel(person.name, person.handle)
            if not emit({ t = "progress", stage = "check", i = i, n = #people, name = who }) then return end
            local feed, err = net:profileFeed(person.id)
            if feed then
                local fp = feed.person or {}
                local since = person.last_seen or ""
                if ctx.cutoff > since then since = ctx.cutoff end
                local newest, n = person.last_seen, 0
                for _j, e in ipairs(feed.posts) do
                    local d = str(e.post.post_date) or ""
                    if not newest or d > newest then newest = d end
                    if n < ctx.per_pub and d > since and wanted(e.post) then
                        local followed = by_host[e.host]
                        local pub = {
                            host = e.host,
                            name = followed and followed.name or e.pub_name or SH.displayName(e.host),
                            handle = person.handle, person_id = person.id,
                        }
                        if not (followed and followed.muted) and not fetch:isSaved(pub.name, e.post)
                                and addToPool(pub, e.post) then
                            n = n + 1
                        end
                    end
                end
                emit({ t = "person", id = person.id, name = fp.name, handle = fp.handle, last_seen = newest })
            else
                emit({ t = "failed", name = who, err = tostring(err), account = true })
                logger.warn("Substack: sync failed for person", person.id, err)
            end
        end
    end

    -- Phase 2: download the newest posts across all publications, up to the
    -- per-sync limit, so following many publications never floods the Inbox.
    local low_space = false
    local function spaceLeft()
        local low, free = ctx.low_space()
        if low then
            low_space = true
            emit({ t = "low_space", free = free })
        end
        return not low
    end
    local function download(pub, post)
        local meta, err = fetch:downloadPost(pub.host, pub.name, post)
        if not meta then
            logger.warn("Substack: could not download", pub.host, post.slug, err)
            emit({ t = "not_saved", host = pub.host, person_id = pub.person_id, err = tostring(err) })
            return false
        end
        if ctx.prefetch and meta.cover_url then ctx.prefetch(meta.cover_url) end
        emit({ t = "article", meta = meta })
        return true
    end
    if downloads then
        table.sort(pool, function(a, b) return (str(a.post.post_date) or "") > (str(b.post.post_date) or "") end)
        local total = math.min(ctx.max_new, #pool)
        if #pool > total then emit({ t = "skipped", n = #pool - total }) end
        for j = 1, total do
            if not spaceLeft() then break end
            local e = pool[j]
            if not emit({ t = "progress", stage = "download", i = j, n = total, name = e.pub.name, title = str(e.post.title) }) then return end
            download(e.pub, e.post)
        end
    end

    -- Phase 3: posts saved with the bookmark button in the Substack app.
    if ctx.saved then
        if not emit({ t = "progress", stage = "saved" }) then return end
        local saved, serr = net:savedPosts(30)
        if not saved then
            emit({ t = "saved_failed", err = tostring(serr) })
            return
        end
        local entries = {}
        for _i, s in ipairs(saved) do
            local pub = by_host[s.host]
            local name = pub and pub.name
                or (type(s.post.publication) == "table" and str(s.post.publication.name))
                or SH.displayName(s.host)
            s.post.slug = str(s.post.slug) or s.slug
            entries[#entries + 1] = { host = s.host, name = name, post = Fetch.slimPost(s.post) }
        end
        emit({ t = "saved_list", entries = entries })
        if not downloads then return end
        local n = 0
        for i, e in ipairs(entries) do
            if n >= 10 or low_space then break end
            local stub = saved[i].post
            if not fetch:isSaved(e.name, stub) then
                if not spaceLeft() then break end
                if not emit({ t = "progress", stage = "download_saved", title = str(stub.title) or e.post.slug }) then return end
                if download({ host = e.host, name = e.name }, stub) then n = n + 1 end
            end
        end
    end
end

---------------------------------------------------------------------------
-- Applying results
---------------------------------------------------------------------------

function Sync.newState(mode)
    return { mode = mode or "full", saved = 0, failed = {}, skipped = 0, pubs_seen = {}, people_seen = {},
             retry_pubs = {}, retry_people = {}, checked = 0, fresh = 0, started = os.time() }
end

--- Puts one post in (at the top) or out of a saved list. entry = { host, name, post }
function Sync.changeSaved(entries, entry, saved)
    local out = {}
    for _i, e in ipairs(entries) do
        if not Sync.samePost(e, entry) then out[#out + 1] = e end
    end
    if saved then table.insert(out, 1, entry) end
    return out
end

--- The same post can be listed under two addresses, so its number decides.
function Sync.samePost(a, b)
    if a.post.id and b.post.id then return a.post.id == b.post.id end
    return a.host == b.host and a.post.slug == b.post.slug
end

--- Applies one record from Sync.task to the plugin's data.
function Sync.apply(plugin, state, r)
    if r.t == "progress" then
        state.progress = r
    elseif r.t == "pub" then
        state.checked = state.checked + 1
        state.fresh = state.fresh + (r.fresh or 0)
        plugin:cachePosts(r.host, r.posts, true)
        local pub = plugin:pubByHost(r.host)
        if pub then
            if r.info_checked then
                pub.name_checked, pub.logo_checked = true, true
                pub.logo = r.logo
            end
            if r.name then pub.name = r.name end
            if r.last_seen then state.pubs_seen[r.host] = r.last_seen end
        end
    elseif r.t == "person" then
        state.checked = state.checked + 1
        local person = plugin:personById(r.id)
        if person then
            person.name = r.name or person.name
            person.handle = r.handle or person.handle
            if r.last_seen then state.people_seen[r.id] = r.last_seen end
        end
    elseif r.t == "article" then
        -- (When recovering an old run, the file may have been deleted since.)
        if lfs.attributes(r.meta.path, "mode") == "file" then
            plugin.library:add(r.meta)
            -- A re-download whose title changed lands in a new file: drop the old copy.
            plugin.library:removeOlderCopies(r.meta.path, plugin:openFilePath())
            state.saved = state.saved + 1
        end
    elseif r.t == "not_saved" then
        if r.person_id then state.retry_people[r.person_id] = true else state.retry_pubs[r.host] = true end
        state.not_saved = (state.not_saved or 0) + 1
    elseif r.t == "failed" then
        state.failed[#state.failed + 1] = r.name
        if r.account and r.err:find("HTTP 40[13]") then state.session_expired = true end
    elseif r.t == "saved_list" then
        local entries = r.entries
        -- The list may have been read before a post was added or removed here.
        for _i, c in ipairs(plugin.saved_changes or {}) do
            if c.at >= state.started - 60 then entries = Sync.changeSaved(entries, c.entry, c.saved) end
        end
        plugin.cache:saveSetting("_saved", { entries = entries, fetched = os.time() })
        state.saved_list = true
    elseif r.t == "saved_failed" then
        if r.err:find("HTTP 40[13]") then state.session_expired = true end
        state.saved_error = r.err
    elseif r.t == "skipped" then
        state.skipped = r.n
    elseif r.t == "low_space" then
        state.low_space = r.free
    elseif r.t == "error" then
        state.error = r.err
    end
end

--- Saves everything. completed = false when stopped or interrupted: then the
-- "newest post seen" dates stay as they were, so the next sync picks up what
-- this one didn't get to. (Posts it did save are skipped then.)
function Sync.commit(plugin, state, completed)
    if completed and not state.low_space then
        for host, d in pairs(state.pubs_seen) do
            local pub = plugin:pubByHost(host)
            if pub and not state.retry_pubs[host] then pub.last_seen = d end
        end
        for id, d in pairs(state.people_seen) do
            local person = plugin:personById(id)
            if person and not state.retry_people[id] then person.last_seen = d end
        end
    end
    plugin.cache:flush()
    plugin:saveSettings()
end

---------------------------------------------------------------------------
-- Status, for the home screen
---------------------------------------------------------------------------

function Sync.isRunning()
    return Sync.current ~= nil
end

--- "Checking 3 / 12", "Downloading 4 / 9", or nil when no sync is running.
function Sync.statusText()
    local c = Sync.current
    if not c then return nil end
    local p = c.state.progress
    if not p then return _("Starting…") end
    if p.stage == "check" then return T(_("Checking %1 / %2"), p.i, p.n) end
    if p.stage == "download" then return T(_("Downloading %1 / %2"), p.i, p.n) end
    return _("Checking saved posts")
end

local function longStatus(p)
    if p.stage == "check" then return T(_("Checking %1 (%2 / %3)…"), p.name, p.i, p.n) end
    if p.stage == "download" then return T(_("Downloading %1 / %2 from %3:\n%4"), p.i, p.n, p.name, p.title or "") end
    if p.stage == "saved" then return _("Checking posts you saved in the Substack app…") end
    return T(_("Downloading saved post:\n%1"), p.title or "")
end

function Sync.notify(text)
    UIManager:show(Notification:new{ text = text, timeout = 4 })
end

---------------------------------------------------------------------------
-- Starting and finishing
---------------------------------------------------------------------------

--- Removes half-written files a killed background process may have left.
local function removeLeftovers(dir)
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    for name in lfs.dir(dir) do
        if name ~= "." and name ~= ".." then
            local full = dir .. "/" .. name
            if name:sub(-#Sync.PART_SUFFIX) == Sync.PART_SUFFIX then
                os.remove(full)
            elseif not name:match("%.sdr$") and lfs.attributes(full, "mode") == "directory" then
                removeLeftovers(full)
            end
        end
    end
end

function Sync.context(plugin, mode)
    local fetch = plugin:newFetcher{
        tmp = DataStorage:getDataDir() .. "/cache/substack-tmp-bg",
        part_suffix = Sync.PART_SUFFIX,
    }
    return {
        mode = mode, net = plugin.net, fetch = fetch,
        publications = plugin.publications, people = plugin.people,
        per_pub = plugin.settings:readSetting("per_pub") or 3,
        max_new = plugin.settings:readSetting("max_per_sync") or 20,
        cutoff = plugin:syncCutoff(),
        download = plugin.settings:nilOrTrue("auto_download"),
        skip_podcasts = (plugin.settings:readSetting("podcasts") or "skip") == "skip",
        saved = plugin:isLoggedIn() and mode ~= "check"
            and (mode == "saved" or plugin.settings:nilOrTrue("sync_saved")),
        low_space = function() return plugin:lowOnSpace() end,
        prefetch = function(url) Thumbs.fetch(plugin.net, url) end,
    }
end

--- opts: mode ("full" by default), auto = started by itself (stay quiet).
function Sync.start(opts)
    opts = opts or {}
    local plugin = Sync.plugin
    if not plugin or Sync.current then return end
    local mode = opts.mode or "full"
    local wifi_was_on = true
    pcall(function() wifi_was_on = NetworkMgr:isWifiOn() and true or false end)
    NetworkMgr:runWhenOnline(function()
        plugin = Sync.plugin
        if Sync.current then return end
        local ctx = Sync.context(plugin, mode)
        local run = { state = Sync.newState(mode), list_only = not ctx.download, auto = opts.auto, wifi_was_on = wifi_was_on }
        plugin.settings:saveSetting("last_attempt", os.time())
        local dir = plugin:getDownloadDir()
        local err
        run.worker, err = Worker.start{
            journal = journalPath("sync"), scheduler = UIManager,
            task = function(emit)
                removeLeftovers(dir)
                Thumbs.prune()
                Sync.task(ctx, emit)
            end,
            on_record = function(r)
                Sync.apply(Sync.plugin, run.state, r)
                if r.t == "article" or r.t == "saved_list" then run.changed = true end
            end,
            on_done = function(completed) Sync.finish(run, completed) end,
        }
        if not run.worker then
            logger.warn("Substack: no background process, syncing in the foreground:", err)
            Sync.current = run
            Sync.foreground(ctx, run)
            return
        end
        Sync.current = run
        UIManager:preventStandby()
        run.standby_prevented = true
        if not opts.auto and mode == "full" and not plugin:homeShown() then
            Sync.notify(_("Substack: syncing in the background."))
        end
        Sync.tick(run)
    end)
end

--- Keeps the home screen's status line (and lists) up to date meanwhile.
function Sync.tick(run)
    if Sync.current ~= run then return end
    local text = Sync.statusText()
    if run.changed then
        run.changed = nil
        Sync.plugin:refreshMenus()
    elseif text ~= run.shown then
        Sync.plugin:refreshStatus()
    end
    run.shown = text
    UIManager:scheduleIn(1.5, Sync.tick, run)
end

--- Same work with the classic progress message. Used only when no background
-- process can be started.
function Sync.foreground(ctx, run)
    Trapper:wrap(function()
        local stopped = false
        local ok, err = pcall(Sync.task, ctx, function(r)
            Sync.apply(Sync.plugin, run.state, r)
            if r.t == "progress" then
                stopped = not Trapper:info(longStatus(r) .. "\n\n" .. _("Tap to stop."))
                return not stopped
            end
            return true
        end)
        Trapper:clear()
        if not ok then
            logger.warn("Substack: sync failed", err)
            run.state.error = tostring(err)
        end
        run.stopped = stopped
        Sync.finish(run, ok and not stopped)
    end)
end

function Sync.stop()
    local run = Sync.current
    if run and run.worker then
        run.stopped = true
        run.worker:stop()
    end
end

function Sync.confirmStop()
    UIManager:show(ConfirmBox:new{
        text = _("Stop syncing?\n\nArticles already downloaded stay. The next sync continues from here."),
        ok_text = _("Stop"), cancel_text = _("Keep syncing"),
        ok_callback = Sync.stop,
    })
end

function Sync.finish(run, completed)
    local plugin, state = Sync.plugin, run.state
    if Sync.current == run then Sync.current = nil end
    if run.standby_prevented then UIManager:allowStandby() end
    Sync.commit(plugin, state, completed)

    local nothing_reached = state.checked == 0 and #state.failed > 0
    local deleted = 0
    if completed and state.mode == "full" then
        -- Default: finished articles go after 30 days (kept/highlighted never do).
        deleted = plugin.library:cleanup(plugin.settings:readSetting("cleanup_days") or 30, plugin:openFilePath())
        if not nothing_reached then plugin.settings:saveSetting("last_sync", os.time()) end
    end
    plugin.settings:flush()
    -- Only where KOReader can switch Wi-Fi by itself. On Android it can't: it
    -- would open the system's Wi-Fi settings instead.
    if not run.wifi_was_on and Device:hasSeamlessWifiToggle() and plugin.settings:nilOrTrue("wifi_off_after_sync") then
        UIManager:scheduleIn(2, function()
            pcall(function() NetworkMgr:turnOffWifi() end)
        end)
    end
    plugin:refreshMenus()
    Sync.report(run, completed, deleted, nothing_reached)
    if completed and state.mode == "full" then Sync.weeklyDigest() end
end

--- A small notification when all is well; a dialog only for things to act on.
function Sync.report(run, completed, deleted, nothing_reached)
    local state = run.state
    local problems = {}
    if state.session_expired then
        problems[#problems + 1] = _("Your Substack sign-in has expired, so posts from people you follow and posts saved in the Substack app were skipped. Sign in again under Account.")
    end
    if state.low_space then
        problems[#problems + 1] = T(_("Downloads stopped: only %1 MB free on the device. Delete finished articles (Library → Delete finished articles now) or some books."), state.low_space)
    end
    if nothing_reached then
        problems[#problems + 1] = _("Couldn't reach Substack. Check the internet connection and try again.")
    elseif #state.failed > 0 then
        problems[#problems + 1] = T(_("Couldn't reach: %1"), table.concat(state.failed, ", "))
    end
    if state.mode == "saved" and state.saved_error and not state.session_expired then
        problems[#problems + 1] = T(_("Could not load saved posts:\n%1\n\n(This uses an unofficial Substack feature that may change.)"),
            require("substack_net").friendly(state.saved_error))
    end
    if state.error then problems[#problems + 1] = T(_("The sync stopped unexpectedly:\n%1"), state.error:sub(1, 300)) end

    local n = state.saved
    local summary
    if run.stopped then
        summary = n > 0 and T(_("Sync stopped. %1 new in your Inbox."), n) or _("Sync stopped.")
    elseif state.mode == "full" and run.list_only then
        n = state.fresh
        summary = n == 0 and _("No new posts.") or (n == 1 and _("1 new post under Latest.") or T(_("%1 new posts under Latest."), n))
    elseif state.mode == "full" then
        summary = n == 0 and _("No new articles.") or (n == 1 and _("1 new article in your Inbox.") or T(_("%1 new articles in your Inbox."), n))
        if state.skipped > 0 then
            summary = summary .. " " .. T(_("%1 more under Latest."), state.skipped)
        end
    end
    if #problems > 0 and not (run.auto and not state.session_expired and not state.low_space) then
        if summary and n > 0 then table.insert(problems, 1, summary) end
        UIManager:show(InfoMessage:new{ text = table.concat(problems, "\n\n") })
    elseif summary and not (run.auto and n == 0) then
        Sync.notify(summary)
    end
    logger.info("Substack: sync done", state.mode, "saved", state.saved, "fresh", state.fresh, "deleted", deleted, "completed", completed, "stopped", run.stopped)
end

--- Builds the weekly digest (if due) in the background too.
function Sync.weeklyDigest()
    local items, title, path = Sync.plugin:weeklyDigestDue()
    if not items then return end
    local function done(n)
        if n then
            Sync.plugin:refreshMenus()
            Sync.notify(_("Your weekly digest is ready (Library → Digests)."))
        end
    end
    local built
    local worker = Worker.start{
        journal = journalPath("digest"), scheduler = UIManager,
        task = function(emit) emit({ t = "digest", n = Epub.buildDigest(path, title, items) }) end,
        on_record = function(r) built = r.n end,
        on_done = function() done(built) end,
    }
    if not worker then done(Epub.buildDigest(path, title, items)) end
end

--- Applies what a sync left behind when KOReader was closed halfway.
function Sync.recover(plugin)
    if Sync.current then return end
    local journal = journalPath("sync")
    if lfs.attributes(journal, "mode") ~= "file" then return end
    local state = Sync.newState()
    local n = Worker.recover(journal, function(r) Sync.apply(plugin, state, r) end)
    Sync.commit(plugin, state, false)
    logger.info("Substack: recovered an interrupted sync:", n, "records,", state.saved, "articles")
end

--- Starts a sync if auto-sync is on, Wi-Fi is up and the last one is old enough.
function Sync.autoIfDue()
    local plugin = Sync.plugin
    if not plugin or Sync.current or not plugin.settings:isTrue("auto_sync") then return end
    if #plugin.publications == 0 and not plugin:isLoggedIn() then return end
    local now = os.time()
    if now - (plugin.settings:readSetting("last_sync") or 0) < Sync.MIN_AUTO_INTERVAL then return end
    if now - (plugin.settings:readSetting("last_attempt") or 0) < Sync.MIN_RETRY_INTERVAL then return end
    local ok, connected = pcall(function() return NetworkMgr:isConnected() end)
    if not ok or not connected then return end
    Sync.start({ auto = true })
end

return Sync
