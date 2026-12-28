--[[
Turns Substack's embeds (posts, notes, tweets, charts, videos, galleries,
@-mentions, buttons) into plain HTML an e-book can show. On the web they are
drawn by scripts from the JSON in their data-attrs attribute; without this
they are missing from the text. Pure Lua, no KOReader dependencies.
]]

local M = {}

local decode
do
    local ok, rapidjson = pcall(require, "rapidjson")
    if ok and rapidjson and rapidjson.decode then
        decode = rapidjson.decode
    else
        local ok2, json = pcall(require, "json")
        if ok2 and json then decode = json.decode end
    end
end

local function str(v) return type(v) == "string" and v ~= "" and v or nil end
local function num(v) return type(v) == "number" and v or nil end

local function escape(s)
    return (tostring(s):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

local function unescape(s)
    return (s:gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&"))
end

--- Text from inside the JSON: may contain entities (&nbsp;) and newlines.
local function text(s)
    s = unescape(tostring(s)):gsub("&nbsp;", " "):gsub("</?%a[^<>]*>", "")
    return (escape(s):gsub("%s*\n%s*\n%s*", "<br/><br/>"):gsub("\n", "<br/>"))
end

local function attrsOf(tag)
    local raw = tag:match('data%-attrs="([^"]*)"')
    if not raw or not decode then return nil end
    local ok, t = pcall(decode, unescape(raw))
    return ok and type(t) == "table" and t or nil
end

--- Index just after the end tag that closes the element whose open tag ends at `from`.
local function closing(s, tag, from)
    local depth, i = 1, from
    while true do
        local a, b, slash = s:find("<(/?)" .. tag .. "%f[%s>/][^>]*>", i)
        if not a then return nil end
        if slash == "/" then depth = depth - 1 elseif s:sub(b - 1, b - 1) ~= "/" then depth = depth + 1 end
        if depth == 0 then return a, b end
        i = b + 1
    end
end

--- Replaces every <tag class="… class …"> element, children included, with
-- fn(attrs, inner). fn returning nil leaves the element alone.
function M.replace(s, tag, class, fn)
    local out, i = {}, 1
    local wanted = "%f[%w%-]" .. class:gsub("%-", "%%-") .. "%f[^%w%-]"
    while true do
        local a, b = s:find("<" .. tag .. "%s[^>]*>", i)
        if not a then break end
        local open = s:sub(a, b)
        local classes = open:match('class="([^"]*)"')
        local new, e_end
        if classes and classes:find(wanted) then
            local e_start
            e_start, e_end = closing(s, tag, b + 1)
            if e_start then new = fn(attrsOf(open), s:sub(b + 1, e_start - 1), open) end
        end
        if new then
            out[#out + 1] = s:sub(i, a - 1)
            out[#out + 1] = new
            i = e_end + 1
        else
            out[#out + 1] = s:sub(i, b)
            i = b + 1
        end
    end
    out[#out + 1] = s:sub(i)
    return table.concat(out)
end

local MONTHS = { "January", "February", "March", "April", "May", "June", "July",
                 "August", "September", "October", "November", "December" }

--- "2026-12-24…" -> "24 December 2026"
function M.longDate(iso)
    local y, m, d = tostring(iso or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
    if not y or not MONTHS[tonumber(m)] then return nil end
    return tonumber(d) .. " " .. MONTHS[tonumber(m)] .. " " .. y
end

local function join(...)
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        if v and v ~= "" then parts[#parts + 1] = v end
    end
    return table.concat(parts, " · ")
end

--- c = { source, title, url, text, image, meta, quote (HTML) }
local function card(c, class)
    local p = { '<div class="card' .. (class and (" " .. class) or "") .. '">' }
    if c.source then p[#p + 1] = '<p class="card-source">' .. c.source .. "</p>" end
    local title = c.title and escape(c.title)
    if title and c.url then title = '<a href="' .. escape(c.url) .. '">' .. title .. "</a>" end
    if title then p[#p + 1] = '<p class="card-title">' .. title .. "</p>" end
    if c.text then p[#p + 1] = '<p class="card-text">' .. c.text .. "</p>" end
    for _, src in ipairs(c.images or {}) do p[#p + 1] = '<p class="card-image"><img src="' .. escape(src) .. '" alt=""/></p>' end
    if c.quote then p[#p + 1] = c.quote end
    if c.meta and c.meta ~= "" then p[#p + 1] = '<p class="card-meta">' .. c.meta .. "</p>" end
    p[#p + 1] = "</div>"
    return table.concat(p)
end

local function bylineOf(list)
    local names = {}
    for _, b in ipairs(type(list) == "table" and list or {}) do
        if type(b) == "table" and str(b.name) then names[#names + 1] = b.name end
    end
    return #names > 0 and table.concat(names, ", ") or nil
end

local function tweet(t, quoted)
    local photos = {}
    for _, ph in ipairs(type(t.photos) == "table" and t.photos or {}) do
        if type(ph) == "table" and str(ph.img_url) then photos[#photos + 1] = ph.img_url end
    end
    local body = str(t.full_text)
    -- Links to its own photos or video are only noise at the end.
    if body then body = body:gsub("%s*https://t%.co/%w+%s*$", "") end
    local q = type(t.quoted_tweet) == "table" and str(t.quoted_tweet.full_text) and tweet(t.quoted_tweet, true) or nil
    local when = M.longDate(t.date)
    local link = str(t.url) and ('<a href="' .. escape(t.url) .. '">' .. (when or "Open") .. "</a>") or when
    return card({
        source = join(str(t.name) and ("<b>" .. escape(t.name) .. "</b>"), str(t.username) and ("@" .. escape(t.username))),
        text = body and body ~= "" and text(body) or nil,
        images = photos, quote = q,
        meta = join(link, str(t.video_url) and "Video"),
    }, quoted and "tweet quoted" or "tweet")
end

local function linkCard(kind, a, url, title, source, detail)
    if not (url or title) then return "" end
    return card({ source = escape(join(kind, source)), title = title or url, url = url, text = detail and text(detail) or nil })
end

--- Buttons writers add themselves (e.g. "Preorder") are kept as links;
-- subscribe, share and comment buttons do nothing in an e-book.
local function button(a, inner)
    local url = a and str(a.url) or unescape(inner:match('href="([^"]*)"') or "")
    local label = a and str(a.text) or (inner:gsub("<[^>]*>", ""))
    if url == "" or not url:match("^https?://") or url:find("%%", 1, true) and url:find("%%%%") or not label or label == "" then return "" end
    if url:find("/subscribe") or url:find("action=share") or url:find("/comments") or url:find("/leaderboard")
        or url:find("substack%.com/refer") or url:find("gift=true") or url:find("/survey/") or url:find("donate=true") then
        return ""
    end
    return '<p class="button-link"><a href="' .. escape(url) .. '">' .. escape(label) .. "</a></p>"
end

function M.convert(s)
    if type(s) ~= "string" then return "" end
    -- Substack leaves < and > in the data as they are, which would end the tag early.
    s = s:gsub('data%-attrs="([^"]*)"', function(v)
        if v:find("[<>]") then return 'data-attrs="' .. v:gsub("<", "&lt;"):gsub(">", "&gt;") .. '"' end
    end)
    -- @-mentions: an empty tag on the web, so the name is missing from the sentence.
    s = M.replace(s, "span", "mention-wrap", function(a, inner)
        if inner:find("%S") then return nil end
        return a and str(a.name) and ('<span class="mention">' .. escape(a.name) .. "</span>") or ""
    end)
    s = M.replace(s, "p", "button-wrapper", button)
    s = M.replace(s, "div", "captioned-button-wrap", function(_a, inner)
        local link = inner:match('<p class="button%-link">.-</p>')
        return link or ""
    end)
    s = M.replace(s, "div", "subscription-widget-wrap-editor", function() return "" end)
    s = M.replace(s, "div", "subscription-widget-wrap", function() return "" end)
    s = M.replace(s, "div", "install-substack-app-embed", function() return "" end)
    s = M.replace(s, "div", "community-chat", function() return "" end)
    s = M.replace(s, "div", "directMessage", function() return "" end)
    s = M.replace(s, "div", "digest-post-embed", function(a)
        if not a then return nil end
        return card({
            source = str(a.publication_name) and escape(a.publication_name), title = str(a.title), url = str(a.canonical_url),
            text = str(a.caption) and text(a.caption) or nil,
            meta = join(bylineOf(a.publishedBylines) and escape(bylineOf(a.publishedBylines)), M.longDate(a.post_date)),
        })
    end)
    s = M.replace(s, "div", "embedded-post-wrap", function(a)
        if not a then return nil end
        return card({
            source = str(a.publication_name) and escape(a.publication_name), title = str(a.title), url = str(a.url),
            text = str(a.truncated_body_text) and text(a.truncated_body_text) or nil,
            meta = join(bylineOf(a.bylines) and escape(bylineOf(a.bylines)), M.longDate(a.date)),
        })
    end)
    s = M.replace(s, "div", "embedded-publication-wrap", function(a)
        if not a then return nil end
        return card({ title = str(a.name), url = str(a.base_url), text = str(a.hero_text) and text(a.hero_text) or nil,
                      meta = str(a.author_name) and escape(a.author_name) or nil })
    end)
    s = M.replace(s, "div", "twitter-embed", function(a) return a and tweet(a) or nil end)
    s = M.replace(s, "div", "bluesky-wrap", function(a)
        return a and str(a.text) and tweet({ name = a.authorName, username = a.authorHandle, full_text = a.text, date = a.createdAt }) or nil
    end)
    -- Notes. (Class "comment" is also used by this plugin, but only added later.)
    s = M.replace(s, "div", "comment", function(a)
        local c = a and type(a.comment) == "table" and a.comment
        if not c or not str(c.body) then return nil end
        return card({ source = str(c.name) and ("<b>" .. escape(c.name) .. "</b>"), text = text(c.body),
                      meta = str(a.url) and ('<a href="' .. escape(a.url) .. '">' .. (M.longDate(c.date) or "Note") .. "</a>") or nil }, "tweet")
    end)
    s = M.replace(s, "div", "datawrapper-wrap", function(a)
        if not a then return nil end
        local img = str(a.thumbnail_url_full) or str(a.thumbnail_url)
        local caption = str(a.url) and ('<a href="' .. escape(a.url) .. '">Interactive version</a>') or ""
        if not img then return linkCard("Chart", a, str(a.url), str(a.title), nil, str(a.description)) end
        return '<figure><img src="' .. escape(img) .. '" alt="' .. escape(str(a.title) or "Chart") .. '"/><figcaption>' .. caption .. "</figcaption></figure>"
    end)
    s = M.replace(s, "div", "image-gallery-embed", function(a)
        local g = a and type(a.gallery) == "table" and a.gallery
        if not g or type(g.images) ~= "table" then return nil end
        local p = { '<div class="gallery">' }
        for _, img in ipairs(g.images) do
            if type(img) == "table" and str(img.src) then
                p[#p + 1] = '<p class="gallery-image"><img src="' .. escape(img.src) .. '" alt=""/></p>'
            end
        end
        local caption = str(g.caption)
        if caption then p[#p + 1] = '<p class="caption">' .. text(caption) .. "</p>" end
        p[#p + 1] = "</div>"
        return table.concat(p)
    end)
    s = M.replace(s, "div", "youtube-wrap", function(a, inner)
        local id = a and str(a.videoId) or inner:match("embed/([%w%-_]+)")
        if not id then return "" end
        return '<figure><img src="https://i.ytimg.com/vi/' .. id .. '/hqdefault.jpg" alt=""/><figcaption>'
            .. '<a href="https://www.youtube.com/watch?v=' .. id .. '">Watch on YouTube</a></figcaption></figure>'
    end)
    s = M.replace(s, "div", "native-video-embed", function() return '<p class="media-note">Video: open the original post to watch it.</p>' end)
    s = M.replace(s, "div", "native-audio-embed", function(a)
        return '<p class="media-note">Audio' .. (a and str(a.label) and (" (" .. escape(a.label) .. ")") or "") .. ": open the original post to listen.</p>"
    end)
    s = M.replace(s, "div", "vimeo-wrap", function(a)
        local id = a and (str(a.videoId) or num(a.videoId))
        return id and linkCard("Vimeo", a, "https://vimeo.com/" .. id, "Watch on Vimeo") or nil
    end)
    s = M.replace(s, "div", "instagram-embed-wrap", function(a)
        local id = a and str(a.instagram_id)
        return id and linkCard("Instagram", a, "https://www.instagram.com/p/" .. id, str(a.title), str(a.author_name)) or nil
    end)
    s = M.replace(s, "div", "file-embed-wrapper", function(a, inner)
        local url = inner:match('href="(https?://[^"]+)"')
        local name = inner:match('class="file%-embed%-details%-h1">([^<]*)<')
        return url and linkCard("File", a, unescape(url), name and unescape(name) or "Download") or nil
    end)
    for class, kind in pairs({ ["spotify-wrap"] = "Spotify", ["apple-podcast-container"] = "Podcast", ["soundcloud-wrap"] = "SoundCloud" }) do
        for _, tag in ipairs({ "div", "iframe" }) do
            s = M.replace(s, tag, class, function(a)
                return a and linkCard(kind, a, str(a.url), str(a.title), str(a.subtitle) or str(a.author_name)) or nil
            end)
        end
    end
    return s
end

return M
