--[[
Downloads a post and builds its EPUB. No UI and no settings access, so the
same code runs in the foreground (opening one post) and inside the background
sync process (see substack_worker.lua).
]]

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local SH = require("substack_html")
local Epub = require("substack_epub")
local Net = require("substack_net")

local Fetch = {}
Fetch.__index = Fetch

---------------------------------------------------------------------------
-- Small helpers shared by the other modules
---------------------------------------------------------------------------

function Fetch.str(v)
    if type(v) == "string" and v ~= "" then return v end
    return nil
end
local str = Fetch.str

function Fetch.mkdirp(path)
    local acc = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        acc = acc .. part
        if lfs.attributes(acc, "mode") ~= "directory" then
            local ok, err = lfs.mkdir(acc)
            if not ok and lfs.attributes(acc, "mode") ~= "directory" then return nil, err end
        end
        acc = acc .. "/"
    end
    return true
end

function Fetch.isPaid(post)
    return post.audience == "only_paid" or post.audience == "founding"
end

function Fetch.postDate(post)
    local d = str(post.post_date)
    return d and d:sub(1, 10) or nil
end

function Fetch.postAuthor(post)
    local bylines = post.publishedBylines
    if type(bylines) == "table" then
        -- Substack can list the same person twice (e.g. as author and as
        -- publication owner): keep each name once.
        local names, seen = {}, {}
        for _i, b in ipairs(bylines) do
            if type(b) == "table" and str(b.name) then
                local name = b.name:gsub("\194\160", " "):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
                local key = name:lower()
                if name ~= "" and not seen[key] then
                    seen[key] = true
                    names[#names + 1] = name
                end
            end
        end
        if #names > 0 then return table.concat(names, ", ") end
    end
    return nil
end

--- Minimal post record kept in the offline cache (plain Lua values only, so it
-- can also cross from the background process to KOReader).
function Fetch.slimPost(p)
    local author = Fetch.postAuthor(p)
    return {
        id = tonumber(p.id), title = str(p.title), subtitle = str(p.subtitle), slug = str(p.slug),
        post_date = str(p.post_date), audience = str(p.audience), type = str(p.type),
        wordcount = tonumber(p.wordcount), canonical_url = str(p.canonical_url),
        publication_id = tonumber(p.publication_id), cover_image = str(p.cover_image),
        publishedBylines = author and { { name = author, handle = SH.postHandle(p) } } or nil,
    }
end

local function emptyDir(dir)
    if lfs.attributes(dir, "mode") ~= "directory" then return end
    for f in lfs.dir(dir) do
        if f ~= "." and f ~= ".." then os.remove(dir .. "/" .. f) end
    end
end

---------------------------------------------------------------------------
-- Fetcher
---------------------------------------------------------------------------

--- opts: {
--   net, dir = download folder, tmp = scratch folder (one per process),
--   image_width = pixels or nil for no images, comments = how many (0 = none),
--   logged_in, handles = { [host] = username },
--   part_suffix = ending of half-written files (one per process),
--   progress = function(stage, i, n) returning false to skip what's left }
function Fetch.new(opts)
    return setmetatable(opts, Fetch)
end

function Fetch:articlePath(pub_name, post)
    local base = SH.safeFilename((Fetch.postDate(post) or "undated") .. " - " .. (str(post.title) or str(post.slug) or "post"))
    local dir = self.dir .. "/" .. SH.safeFilename(pub_name, 60)
    return dir, base, dir .. "/" .. base .. ".epub"
end

--- Returns saved?, path (EPUB, or a legacy HTML file from version 1).
function Fetch:isSaved(pub_name, post)
    local dir, base, path = self:articlePath(pub_name, post)
    if lfs.attributes(path, "mode") == "file" then return true, path end
    local legacy = dir .. "/" .. base .. ".html"
    if lfs.attributes(legacy, "mode") == "file" then return true, legacy end
    return false, path
end

function Fetch:step(stage, i, n)
    if not self.progress then return true end
    return self.progress(stage, i, n) ~= false
end

--- Downloads one image into the scratch folder; returns file name or nil.
function Fetch:fetchImage(src, name, width)
    local url = SH.cdnUrl(src, width)
    local ext = url:find("f_jpg") and "jpg" or ((src:match("%.(%a%a%a%a?)$") or "jpg"):lower())
    if ext == "jpeg" then ext = "jpg" end
    local fname = name .. "." .. ext
    if self.net:get(url, self.tmp .. "/" .. fname, false) then return fname end
    os.remove(self.tmp .. "/" .. fname)
    return nil
end

--- Builds the EPUB for a full post. Returns the library record, or nil, err.
function Fetch:saveArticle(host, pub_name, post)
    local dir, _base, path = self:articlePath(pub_name, post)
    local ok, err = Fetch.mkdirp(dir)
    if not ok then return nil, T(_("Cannot create folder %1: %2"), dir, tostring(err)) end
    Fetch.mkdirp(self.tmp)
    emptyDir(self.tmp)

    local body = str(post.body_html)
    if not body and str(post.truncated_body_text) then
        body = "<p>" .. SH.escape(post.truncated_body_text) .. "</p>"
    end
    body = SH.cleanBody(body or "")

    local width = self.image_width
    local map, images, cover, lead = {}, {}, nil, nil
    local cover_url = str(post.cover_image)
    if width then
        local list = SH.collectImages(body)
        for i, src in ipairs(list) do
            if not self:step("images", i, #list) then break end
            local fname = self:fetchImage(src, string.format("img%03d", i), width)
            if fname then
                map[src] = "images/" .. fname
                images[#images + 1] = { name = fname, path = self.tmp .. "/" .. fname }
            end
        end
        if cover_url then
            -- Also shown under the header, unless the post brings its own picture.
            local as_lead = not SH.hasImage(body, cover_url)
            local fname = self:fetchImage(cover_url, "cover", as_lead and width or 600)
            if fname then
                cover = { name = fname, path = self.tmp .. "/" .. fname }
                lead = as_lead and ("images/" .. fname) or nil
            end
        end
    end
    body = SH.toXhtml(SH.rewriteImages(body, map))

    local comments_xhtml
    local n_comments = self.comments or 0
    if n_comments > 0 and post.id then
        self:step("comments")
        local list, cerr = self.net:comments(host, post.id)
        -- No Comments chapter at all when there are none (or Substack refused).
        if list then
            comments_xhtml = SH.renderComments(list, n_comments)
        else
            logger.warn("Substack: comments not added", host, post.id, cerr)
        end
    end

    local paid = Fetch.isPaid(post)
    local meta = {
        path = path,
        title = str(post.title) or str(post.slug) or "Untitled",
        subtitle = str(post.subtitle),
        author = Fetch.postAuthor(post),
        publication = pub_name,
        host = host, slug = str(post.slug), id = tonumber(post.id),
        date = Fetch.postDate(post),
        url = str(post.canonical_url),
        words = tonumber(post.wordcount) or SH.countWords(body),
        paid = paid or nil,
        handle = SH.postHandle(post) or (self.handles and self.handles[host]) or nil,
        cover_url = cover_url,
    }
    local built, berr = Epub.buildArticle(path, {
        title = meta.title, subtitle = meta.subtitle, author = meta.author, publication = pub_name,
        date = meta.date, url = meta.url, words = meta.words, id = meta.id,
        paywalled = paid and not self.logged_in,
        body = body, images = images, cover = cover, lead = lead, comments = comments_xhtml,
        part_suffix = self.part_suffix,
    })
    emptyDir(self.tmp)
    if not built then return nil, T(_("Could not write the article: %1"), tostring(berr)) end
    return meta
end

--- Fetches (if needed) and saves a post. Returns the library record, or nil, err.
function Fetch:downloadPost(host, pub_name, stub)
    local post = stub
    if not str(stub.body_html) then
        local err
        post, err = self.net:fetchPost(host, stub.slug)
        if not post then return nil, Net.friendly(err) end
    end
    return self:saveArticle(host, pub_name, post)
end

return Fetch
