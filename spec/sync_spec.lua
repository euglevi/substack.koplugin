local Sync = require("substack_sync")

local function post(slug, date, extra)
    local p = { slug = slug, title = slug, post_date = date }
    for k, v in pairs(extra or {}) do p[k] = v end
    return p
end
--- Runs a sync against made-up publications. Returns downloads, records by type.
local function run(o)
    local got, recs, calls = {}, {}, 0
    local ctx = {
        mode = o.mode or "full", publications = o.pubs or {}, people = o.people or {},
        per_pub = o.per_pub or 3, max_new = o.max_new or 20, cutoff = o.cutoff or "", skip_podcasts = o.skip_podcasts,
        saved = o.saved_posts ~= nil, download = o.download, low_space = o.low_space or function() return false end,
        net = {
            archive = function(_, host) if o.posts[host] then return o.posts[host] end return nil, "HTTP 500" end,
            publicationInfo = function() return "Real Name", "https://logo", true end,
            profileFeed = function() return { person = {}, posts = o.feed or {} } end,
            savedPosts = function() return o.saved_posts end,
        },
        fetch = {
            isSaved = function(_, _pub, p) return (o.have or {})[p.slug] or false end,
            downloadPost = function(_, host, _pub, p)
                if (o.broken or {})[p.slug] then return nil, "HTTP 500" end
                got[#got + 1] = p.slug
                return { path = "/x/" .. p.slug, host = host }
            end,
        },
    }
    Sync.task(ctx, function(r)
        recs[r.t] = recs[r.t] or {}
        table.insert(recs[r.t], r)
        calls = calls + 1
        return not (o.stop_after and calls >= o.stop_after)
    end)
    return got, recs
end
local function pub(host, extra)
    local p = { host = host, name = host, logo_checked = true, name_checked = true }
    for k, v in pairs(extra or {}) do p[k] = v end
    return p
end
local A = { post("a3", "2026-12-03"), post("a2", "2026-12-02"), post("a1", "2026-12-01") }

--- Stand-in for the plugin, for apply/commit.
local function plugin(pubs)
    return {
        publications = pubs, cache = { flush = function() end, saveSetting = function() end }, saveSettings = function() end,
        pubByHost = function(_, h) for _i, p in ipairs(pubs) do if p.host == h then return p end end end,
        personById = function() end, cachePosts = function() end,
        library = { add = function() end, removeOlderCopies = function() end }, openFilePath = function() end,
    }
end
local function commit(pubs, recs, completed)
    local p, state = plugin(pubs), Sync.newState("full")
    for _, list in pairs(recs) do for _i, r in ipairs(list) do Sync.apply(p, state, r) end end
    Sync.commit(p, state, completed)
end

return {
    ["newest first across publications, up to the limits"] = function(t)
        local got, recs = run{ pubs = { pub("a"), pub("b") }, posts = { a = A, b = { post("b1", "2026-12-02T12") } }, per_pub = 2, max_new = 2 }
        t.eq(got, { "a3", "b1" }) t.eq(recs.skipped[1].n, 1)
    end,
    ["only posts newer than last time and than the cutoff"] = function(t)
        t.eq((run{ pubs = { pub("a", { last_seen = "2026-12-02" }) }, posts = { a = A } }), { "a3" })
        t.eq((run{ pubs = { pub("a") }, posts = { a = A }, cutoff = "2026-12-01T10" }), { "a3", "a2" })
    end,
    ["muted, no auto-download, already saved, podcasts"] = function(t)
        t.eq((run{ pubs = { pub("a", { muted = true }) }, posts = { a = A } }), {})
        t.eq((run{ pubs = { pub("a", { auto = false }) }, posts = { a = A } }), {})
        t.eq((run{ pubs = { pub("a") }, posts = { a = A }, have = { a3 = true } }), { "a2", "a1" })
        t.eq((run{ pubs = { pub("a") }, posts = { a = { post("p", "2026", { type = "podcast" }) } }, skip_podcasts = true }), {})
    end,
    ["check mode downloads nothing and keeps the last-seen date"] = function(t)
        local got, recs = run{ mode = "check", pubs = { pub("a") }, posts = { a = A } }
        t.eq(got, {}) t.eq(#recs.pub[1].posts, 3) t.eq(recs.pub[1].last_seen, nil)
    end,
    ["automatic download off: lists refresh, nothing is downloaded"] = function(t)
        local pubs = { pub("a", { last_seen = "2026-12-01" }), pub("m", { muted = true }) }
        local got, recs = run{ download = false, pubs = pubs, posts = { a = A, m = A }, people = { { id = 1, name = "P" } },
            feed = { { host = "x", post = post("x1", "2026-12-09") } }, saved_posts = { { host = "s", slug = "s1", post = post("s1", "2020") } } }
        t.eq(got, {}) t.eq(#recs.pub[1].posts, 3) t.eq(recs.pub[1].fresh, 2) t.eq(recs.pub[2].fresh, 0)
        t.eq(#recs.saved_list[1].entries, 1) t.eq(recs.person, nil)
        commit(pubs, recs, true) t.eq(pubs[1].last_seen, "2026-12-03")
    end,
    ["a post added or removed during a sync survives its older saved list"] = function(t)
        local function e(id, host) return { host = host or "h", name = "H", post = { id = id, slug = "s" .. id } } end
        local p, state, kept = plugin({}), Sync.newState("saved"), nil
        p.cache.saveSetting = function(_, _k, v) kept = v end
        p.saved_changes = { { entry = e(9), saved = false, at = state.started - 3600 },
                            { entry = e(3), saved = true, at = state.started + 1 }, { entry = e(1, "other.com"), saved = false, at = state.started + 2 } }
        Sync.apply(p, state, { t = "saved_list", entries = { e(1), e(2), e(9) } })
        local ids = {}
        for i, x in ipairs(kept.entries) do ids[i] = x.post.id end
        t.eq(ids, { 3, 2, 9 })
    end,
    ["last-seen moves on only after a complete, successful sync"] = function(t)
        local pubs = { pub("a") }
        local _, recs = run{ pubs = pubs, posts = { a = A } }
        commit(pubs, recs, false) t.eq(pubs[1].last_seen, nil, "stopped")
        commit(pubs, recs, true) t.eq(pubs[1].last_seen, "2026-12-03", "completed")
        pubs = { pub("a"), pub("b") }
        _, recs = run{ pubs = pubs, posts = { a = A, b = { post("b1", "2026-12-05") } }, broken = { a2 = true } }
        commit(pubs, recs, true) t.eq(pubs[1].last_seen, nil, "a download failed") t.eq(pubs[2].last_seen, "2026-12-05")
    end,
    ["one unreachable publication doesn't stop the rest"] = function(t)
        local got, recs = run{ pubs = { pub("gone"), pub("a") }, posts = { a = A }, per_pub = 1 }
        t.eq(got, { "a3" }) t.eq(recs.failed[1].name, "gone")
    end,
    ["stops when asked"] = function(t)
        t.eq((run{ pubs = { pub("a") }, posts = { a = A }, stop_after = 4 }), { "a3" })
    end,
    ["stops when space runs out"] = function(t)
        local n = 0
        local got, recs = run{ pubs = { pub("a") }, posts = { a = A }, low_space = function() n = n + 1 return n > 1, 12 end }
        t.eq(got, { "a3" }) t.eq(recs.low_space[1].free, 12)
    end,
    ["people: their posts, unless that publication is muted"] = function(t)
        local feed = { { host = "x", post = post("x1", "2026-12-09"), pub_name = "X" }, { host = "a", post = post("m1", "2026-12-08") } }
        t.eq((run{ pubs = { pub("a", { muted = true }) }, posts = { a = {} }, people = { { id = 1, name = "P" } }, feed = feed }), { "x1" })
    end,
    ["saved posts"] = function(t)
        local got, recs = run{ posts = {}, saved_posts = { { host = "s", slug = "s1", post = post("s1", "2020") } } }
        t.eq(got, { "s1" }) t.eq(#recs.saved_list[1].entries, 1)
        t.eq((run{ mode = "saved", posts = {}, saved_posts = { { host = "s", slug = "s1", post = post("s1", "2020") } } }), {})
    end,
    ["logo and name looked up once"] = function(t)
        local pubs = { { host = "foo.substack.com", name = "foo" } }
        local _, recs = run{ pubs = pubs, posts = { ["foo.substack.com"] = A } }
        t.eq(recs.pub[1].logo, "https://logo") commit(pubs, recs, true)
        _, recs = run{ pubs = pubs, posts = { ["foo.substack.com"] = A } }
        t.eq(recs.pub[1].info_checked, nil)
    end,
}
