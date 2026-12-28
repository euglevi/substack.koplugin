--[[
EPUB 2 builder for single articles and multi-article digests.
Pure Lua (uses substack_zip), so it can be tested outside KOReader.
]]

local Embeds = require("substack_embeds")
local SH = require("substack_html")
local Zip = require("substack_zip")

local M = {}

-- Works with articles from older versions too ("Update look of saved articles"
-- only replaces this file). No "display" rules: those would change the page
-- structure that highlights point into. Fonts, sizes, margins, line height and
-- justification are left to KOReader's own settings.
local CSS = [[
.header { margin: 0 0 1.2em 0; padding-bottom: 0.8em; border-bottom: 1px solid #aaa; }
p.pub { font-size: 0.8em; font-weight: bold; text-transform: uppercase; letter-spacing: 0.08em; color: #c2410c;
        margin: 0 0 0.5em 0; text-indent: 0; text-align: left; }
h1.title { font-size: 1.75em; margin: 0 0 0.3em 0; text-align: left; line-height: 1.15; hyphens: none; }
p.subtitle { font-size: 1.15em; color: #555; margin: 0 0 0.7em 0; text-indent: 0; text-align: left; line-height: 1.3; hyphens: none; }
p.meta { font-size: 0.85em; color: #555; margin: 0; text-indent: 0; text-align: left; }
.header + hr { margin: 0; border: 0; height: 0; }
.header + p, hr + p, h1 + p, h2 + p, h3 + p, h4 + p, figure + p { text-indent: 0; }

h1, h2, h3, h4, h5, h6 { text-align: left; line-height: 1.25; margin: 1.3em 0 0.4em 0; page-break-after: avoid; hyphens: none; }
h1 { font-size: 1.4em; }
h2 { font-size: 1.3em; }
h3 { font-size: 1.15em; }
h4, h5, h6 { font-size: 1em; }
hr { width: 30%; margin: 1.5em auto; border: 0; border-top: 1px solid #888; }

img { max-width: 100%; }
img.wide { width: 100%; }
img.tall { width: 55%; }
.lead { margin: 0 0 1.2em 0; text-align: center; }
figure { margin: 1.2em 0; text-align: center; page-break-inside: avoid; }
figcaption, .image-caption, p.caption { font-size: 0.8em; color: #555; font-style: normal; text-align: center;
        text-indent: 0; margin: 0.4em 0 0 0; line-height: 1.3; }
.img-alt { font-size: 0.85em; font-style: italic; color: #555; }
.gallery { margin: 1.2em 0; text-align: center; }
p.gallery-image { text-indent: 0; text-align: center; margin: 0 0 0.5em 0; }

blockquote { margin: 1em 0 1em 0.4em; padding: 0 0 0 0.9em; border-left: 3px solid #999; }
blockquote p { text-indent: 0; margin: 0 0 0.6em 0; }
.pullquote { margin: 1.4em 1em; padding: 0.7em 0; border-top: 2px solid #c2410c; border-bottom: 2px solid #c2410c;
        page-break-inside: avoid; }
.pullquote p { font-size: 1.2em; line-height: 1.3; text-align: center; text-indent: 0; margin: 0; hyphens: none; }

ul, ol { margin: 0.8em 0; padding-left: 1.5em; }
li { margin: 0 0 0.35em 0; }
li p { text-indent: 0; margin: 0; }
table { border-collapse: collapse; margin: 1em auto; font-size: 0.85em; }
th, td { border: 1px solid #aaa; padding: 0.3em 0.5em; text-align: left; vertical-align: top; }
th { background-color: #eee; }
td p, th p { text-indent: 0; margin: 0; }
pre { white-space: pre-wrap; font-size: 0.8em; background-color: #f2f2f2; padding: 0.7em; margin: 1em 0; text-align: left; }
code { font-size: 0.9em; }

.card { border: 1px solid #aaa; padding: 0.7em 0.9em; margin: 1.2em 0; page-break-inside: avoid; }
.card.tweet { border: 0; border-left: 3px solid #c2410c; padding: 0.1em 0 0.1em 0.9em; }
.card.quoted { border: 1px solid #aaa; padding: 0.5em 0.7em; margin: 0.6em 0; }
.card p { text-indent: 0; text-align: left; margin: 0 0 0.35em 0; }
p.card-source, p.card-meta { font-size: 0.8em; color: #555; }
p.card-title { font-weight: bold; line-height: 1.25; }
p.card-text { font-size: 0.9em; line-height: 1.35; }
p.button-link { text-align: center; text-indent: 0; font-weight: bold; margin: 1em 0; }
p.media-note, p.embed { font-size: 0.85em; font-style: italic; color: #555; text-indent: 0; text-align: center; margin: 1em 0; }

a.footnote-anchor { font-size: 0.75em; vertical-align: super; line-height: 0; text-decoration: none; }
.footnote { font-size: 0.85em; margin: 0.8em 0 0 0; }
.footnote p { text-indent: 0; }
a.footnote-number { font-weight: bold; text-decoration: none; }

.paywall { border: 2px solid #000; padding: 0.7em 0.9em; margin: 1.5em 0; }
.paywall p { text-indent: 0; margin: 0; }
.end { page-break-inside: avoid; margin-top: 2em; padding-top: 1em; border-top: 1px solid #aaa; }
p.next { font-size: 1.1em; font-weight: bold; text-align: center; text-indent: 0; margin: 0 0 0.8em 0; }
p.footer, .footer { font-size: 0.8em; color: #555; text-align: center; text-indent: 0; margin: 0; }

h2.comments-title { margin-top: 1.5em; }
.comment { margin: 0 0 1em 0; }
.comment.reply { margin-left: 1em; padding-left: 0.7em; border-left: 1px solid #aaa; }
.comment p { text-indent: 0; margin: 0.2em 0; }
p.comment-meta { font-size: 0.8em; color: #555; }
.digest-title { text-align: center; margin-top: 20%; }
.digest-toc p { text-indent: 0; margin: 0.6em 0; }
.digest-toc .meta { font-size: 0.85em; color: #555; }
]]
M.CSS = CSS

-- A link the plugin catches when tapped, so it always leads to what is next
-- in the Inbox at that moment. See Substack:hookNextLink.
M.NEXT_LINK = "substack://next"
local NEXT = '<p class="next"><a href="' .. M.NEXT_LINK .. '">Next unread article →</a></p>'

local MEDIA = {
    jpg = "image/jpeg", jpeg = "image/jpeg", png = "image/png", gif = "image/gif",
    webp = "image/webp", svg = "image/svg+xml",
}

local function mediaType(name)
    return MEDIA[(name:match("%.(%w+)$") or "jpg"):lower()] or "image/jpeg"
end

local function xhtml(title, body)
    return '<?xml version="1.0" encoding="utf-8"?>\n'
        .. '<!DOCTYPE html>\n'
        .. '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="en">\n'
        .. '<head><meta charset="utf-8"/>'
        .. '<title>' .. SH.escape(title) .. '</title>'
        .. '<link rel="stylesheet" type="text/css" href="style.css"/></head>\n<body>\n'
        .. body .. '\n</body></html>\n'
end

--- Header + body + footer for one article (an XHTML fragment).
function M.articleFragment(a)
    local parts = { '<div class="header">' }
    if a.publication then parts[#parts + 1] = '<p class="pub">' .. SH.escape(a.publication) .. '</p>' end
    parts[#parts + 1] = '<h1 class="title">' .. SH.escape(a.title) .. '</h1>'
    if a.subtitle and a.subtitle:find("[%w\128-\255]") and not a.subtitle:match("^…$") then
        parts[#parts + 1] = '<p class="subtitle">' .. SH.escape(a.subtitle) .. '</p>'
    end
    local meta = {}
    if a.author then meta[#meta + 1] = SH.escape(a.author) end
    if a.date then meta[#meta + 1] = SH.escape(Embeds.longDate(a.date) or a.date) end
    local rt = SH.readingTime(a.words)
    if rt then meta[#meta + 1] = rt end
    if #meta > 0 then parts[#parts + 1] = '<p class="meta">' .. table.concat(meta, " · ") .. '</p>' end
    parts[#parts + 1] = '</div>'
    if a.lead then
        parts[#parts + 1] = '<div class="lead"><img src="' .. SH.escape(a.lead) .. '" alt=""/></div>'
    end
    parts[#parts + 1] = a.body or ""
    if a.paywalled then
        parts[#parts + 1] = '<div class="paywall"><p><b>This post is for paid subscribers.</b> '
            .. 'Only the free preview was available. If you subscribe, sign in under Substack → Account '
            .. 'and re-download this post.</p></div>'
    end
    parts[#parts + 1] = '<div class="end">' .. NEXT
    if a.url then
        parts[#parts + 1] = '<p class="footer"><a href="' .. SH.escape(a.url) .. '">Original post on Substack</a></p>'
    end
    parts[#parts + 1] = '</div>'
    return table.concat(parts)
end

local function opf(meta, manifest, spine)
    local m = {
        '<?xml version="1.0" encoding="utf-8"?>\n',
        '<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="bookid" version="3.0">\n',
        '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">\n',
        '<dc:title>', SH.escape(meta.title), '</dc:title>\n',
        '<dc:language>', meta.language or "en", '</dc:language>\n',
        '<dc:identifier id="bookid">', SH.escape(meta.identifier), '</dc:identifier>\n',
    }
    m[#m + 1] = '<meta property="dcterms:modified">' .. os.date("!%Y-%m-%dT%H:%M:%SZ") .. '</meta>\n'
    if meta.author then m[#m + 1] = '<dc:creator>' .. SH.escape(meta.author) .. '</dc:creator>\n' end
    if meta.publisher then m[#m + 1] = '<dc:publisher>' .. SH.escape(meta.publisher) .. '</dc:publisher>\n' end
    if meta.date then m[#m + 1] = '<dc:date>' .. SH.escape(meta.date) .. '</dc:date>\n' end
    if meta.description then m[#m + 1] = '<dc:description>' .. SH.escape(meta.description) .. '</dc:description>\n' end
    if meta.source then m[#m + 1] = '<dc:source>' .. SH.escape(meta.source) .. '</dc:source>\n' end
    m[#m + 1] = '<dc:subject>Substack</dc:subject>\n'
    if meta.series then m[#m + 1] = '<meta name="calibre:series" content="' .. SH.escape(meta.series) .. '"/>\n' end
    if meta.cover_id then m[#m + 1] = '<meta name="cover" content="' .. meta.cover_id .. '"/>\n' end
    m[#m + 1] = '</metadata>\n<manifest>\n'
    m[#m + 1] = '<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>\n'
    m[#m + 1] = '<item id="css" href="style.css" media-type="text/css"/>\n'
    m[#m + 1] = '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>\n'
    for _, it in ipairs(manifest) do
        m[#m + 1] = '<item id="' .. it.id .. '" href="' .. SH.escape(it.href) .. '" media-type="' .. it.type .. '"'
            .. (it.properties and (' properties="' .. it.properties .. '"') or "") .. '/>\n'
    end
    m[#m + 1] = '</manifest>\n<spine toc="ncx">\n'
    for _, id in ipairs(spine) do m[#m + 1] = '<itemref idref="' .. id .. '"/>\n' end
    m[#m + 1] = '</spine>\n'
    m[#m + 1] = '</package>\n'
    return table.concat(m)
end

local function ncx(meta, points)
    local m = {
        '<?xml version="1.0" encoding="utf-8"?>\n',
        '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">\n',
        '<head><meta name="dtb:uid" content="', SH.escape(meta.identifier), '"/>',
        '<meta name="dtb:depth" content="1"/><meta name="dtb:totalPageCount" content="0"/>',
        '<meta name="dtb:maxPageNumber" content="0"/></head>\n',
        '<docTitle><text>', SH.escape(meta.title), '</text></docTitle>\n<navMap>\n',
    }
    for i, p in ipairs(points) do
        m[#m + 1] = '<navPoint id="np' .. i .. '" playOrder="' .. i .. '"><navLabel><text>'
            .. SH.escape(p.label) .. '</text></navLabel><content src="' .. SH.escape(p.src) .. '"/></navPoint>\n'
    end
    m[#m + 1] = '</navMap>\n</ncx>\n'
    return table.concat(m)
end

local function nav(title, points)
    local li = {}
    for _, p in ipairs(points) do
        li[#li + 1] = '<li><a href="' .. SH.escape(p.src) .. '">' .. SH.escape(p.label) .. '</a></li>'
    end
    return xhtml(title, '<nav epub:type="toc" id="toc"><h1>Contents</h1><ol>' .. table.concat(li) .. '</ol></nav>')
end

local CONTAINER = '<?xml version="1.0" encoding="UTF-8"?>\n'
    .. '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
    .. '<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>'
    .. '</rootfiles></container>\n'

local function finish(zip, tmp, out_path)
    zip:close()
    os.remove(out_path)
    local ok, err = os.rename(tmp, out_path)
    if not ok then os.remove(tmp) return nil, err end
    return true
end

--- Builds a single-article EPUB.
-- a = { title, subtitle, author, publication, date, url, words, paywalled, id,
--       body = XHTML fragment (images referenced as "images/<name>"),
--       images = { {name=, path=}, ... }, cover = {name=, path=} | nil,
--       lead = "images/<name>" of a picture to show under the header | nil,
--       comments = XHTML fragment | nil }
function M.buildArticle(out_path, a)
    -- The background sync and the foreground use different endings, so they
    -- can't write into each other's half-finished file.
    local tmp = out_path .. (a.part_suffix or ".part")
    local zip, err = Zip.newWriter(tmp)
    if not zip then return nil, err end
    zip:add("mimetype", "application/epub+zip")
    zip:add("META-INF/container.xml", CONTAINER)
    zip:add("OEBPS/style.css", CSS)

    local manifest, spine, points = {}, {}, {}
    local meta = {
        title = a.title, author = a.author, publisher = a.publication, series = a.publication,
        date = a.date, description = a.subtitle, source = a.url,
        identifier = "urn:substack:" .. tostring(a.id or a.url or a.title),
    }
    if a.cover then
        local cname = "images/" .. a.cover.name
        if zip:addFile("OEBPS/" .. cname, a.cover.path) then
            table.insert(manifest, { id = "cover-image", href = cname, type = mediaType(cname), properties = "cover-image" })
            meta.cover_id = "cover-image"
        end
    end
    zip:add("OEBPS/article.xhtml", xhtml(a.title, M.articleFragment(a)))
    table.insert(manifest, { id = "article", href = "article.xhtml", type = "application/xhtml+xml" })
    table.insert(spine, "article")
    table.insert(points, { label = a.title, src = "article.xhtml" })
    if a.comments then
        zip:add("OEBPS/comments.xhtml", xhtml("Comments", a.comments .. '<div class="end">' .. NEXT .. "</div>"))
        table.insert(manifest, { id = "comments", href = "comments.xhtml", type = "application/xhtml+xml" })
        table.insert(spine, "comments")
        table.insert(points, { label = "Comments", src = "comments.xhtml" })
    end
    for i, img in ipairs(a.images or {}) do
        local href = "images/" .. img.name
        if zip:addFile("OEBPS/" .. href, img.path) then
            table.insert(manifest, { id = "img" .. i, href = href, type = mediaType(href) })
        end
    end
    zip:add("OEBPS/content.opf", opf(meta, manifest, spine))
    zip:add("OEBPS/toc.ncx", ncx(meta, points))
    zip:add("OEBPS/nav.xhtml", nav(meta.title, points))
    return finish(zip, tmp, out_path)
end

--- Gives an article saved by an older version the current stylesheet. The text
-- isn't touched, so progress and highlights stay valid. Returns true if it was
-- changed, false if it was already current, or nil, err.
function M.restyle(path)
    local entries = Zip.read(path)
    local at, last
    for i, e in ipairs(entries or {}) do
        if e.name == "OEBPS/style.css" then at = i end
        last = e.name
    end
    -- The list of contents is written last: without it the file wasn't read completely.
    if not at or last ~= "OEBPS/nav.xhtml" then return nil, "not an article from this plugin" end
    if entries[at].data == CSS then return false end
    local tmp = path .. ".part"
    local zip, err = Zip.newWriter(tmp)
    if not zip then return nil, err end
    for i, e in ipairs(entries) do zip:add(e.name, i == at and CSS or e.data) end
    zip:close()
    -- Check the copy before it replaces the original.
    local copy = Zip.read(tmp)
    local same = copy and #copy == #entries
    for i, e in ipairs(same and entries or {}) do
        if copy[i].name ~= e.name or (i ~= at and copy[i].data ~= e.data) then same = false break end
    end
    if not same then os.remove(tmp) return nil, "could not write a correct copy" end
    local ok, rerr = os.rename(tmp, path)
    if not ok then os.remove(tmp) return nil, rerr end
    return true
end

--- Builds a digest EPUB from article EPUBs this plugin created.
-- items = { {path=, title=, publication=, author=, date=}, ... }
-- Returns number of included articles, or nil, err.
function M.buildDigest(out_path, title, items)
    local tmp = out_path .. ".part"
    local zip, err = Zip.newWriter(tmp)
    if not zip then return nil, err end
    zip:add("mimetype", "application/epub+zip")
    zip:add("META-INF/container.xml", CONTAINER)
    zip:add("OEBPS/style.css", CSS)

    local manifest, spine, points, toc_lines = {}, {}, {}, {}
    local chapters = {}
    local n_img = 0
    for _, it in ipairs(items) do
        local entries = Zip.read(it.path)
        if entries then
            local files = {}
            for _, e in ipairs(entries) do files[e.name] = e.data end
            local art = files["OEBPS/article.xhtml"]
            local body = art and art:match("<body[^>]*>(.*)</body>")
            if body then
                local ch = #chapters + 1
                local prefix = string.format("images/ch%02d/", ch)
                local fix = function(s) return (s:gsub('src="images/', 'src="' .. prefix)) end
                body = fix(body)
                local comments = files["OEBPS/comments.xhtml"]
                comments = comments and comments:match("<body[^>]*>(.*)</body>")
                if comments then body = body .. fix(comments) end
                body = body:gsub('<p class="next">.-</p>', "") -- the next chapter follows anyway
                for name, data in pairs(files) do
                    local img = name:match("^OEBPS/images/(.+)$")
                    if img and (not img:match("^cover%.") or body:find(prefix .. img, 1, true)) then
                        n_img = n_img + 1
                        local href = prefix .. img
                        zip:add("OEBPS/" .. href, data)
                        table.insert(manifest, { id = "img" .. n_img, href = href, type = mediaType(href) })
                    end
                end
                local fname = string.format("ch%02d.xhtml", ch)
                zip:add("OEBPS/" .. fname, xhtml(it.title or "Article", body))
                chapters[ch] = { file = fname, item = it }
            end
        end
    end
    if #chapters == 0 then
        zip:close()
        os.remove(tmp)
        return nil, "no articles could be read"
    end

    for i, c in ipairs(chapters) do
        local label = (c.item.title or "Article")
        local sub = c.item.publication and (" — " .. c.item.publication) or ""
        toc_lines[#toc_lines + 1] = '<p><a href="' .. c.file .. '">' .. SH.escape(label) .. '</a>'
            .. '<span class="meta">' .. SH.escape(sub) .. '</span></p>'
        table.insert(manifest, { id = "ch" .. i, href = c.file, type = "application/xhtml+xml" })
        table.insert(points, { label = label .. sub, src = c.file })
    end
    zip:add("OEBPS/title.xhtml", xhtml(title, '<h1 class="digest-title">' .. SH.escape(title) .. '</h1>'
        .. '<div class="digest-toc">' .. table.concat(toc_lines) .. '</div>'))
    table.insert(manifest, 1, { id = "titlepage", href = "title.xhtml", type = "application/xhtml+xml" })
    table.insert(spine, "titlepage")
    table.insert(points, 1, { label = "Contents", src = "title.xhtml" })
    for i = 1, #chapters do table.insert(spine, "ch" .. i) end

    local meta = {
        title = title, author = "Substack", publisher = "Substack", series = "Substack Digest",
        date = os.date("%Y-%m-%d"), identifier = "urn:substack:digest:" .. os.time(),
    }
    zip:add("OEBPS/content.opf", opf(meta, manifest, spine))
    zip:add("OEBPS/toc.ncx", ncx(meta, points))
    zip:add("OEBPS/nav.xhtml", nav(meta.title, points))
    local ok, ferr = finish(zip, tmp, out_path)
    if not ok then return nil, ferr end
    return #chapters
end

return M
