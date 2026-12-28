local Epub = require("substack_epub")
local Zip = require("substack_zip")

local function files(path)
    local f = {}
    for _, e in ipairs(Zip.read(path) or {}) do f[e.name] = e.data end
    return f
end
local function write(path, s) local fh = assert(io.open(path, "wb")) fh:write(s) fh:close() end
local function article(t, name, extra)
    write(t.tmp .. "/cover.jpg", "JPEG")
    local a = { title = 'A "quoted" & <odd> title', subtitle = "Sub", author = "Ann", publication = "Pub", date = "2026-12-24",
                url = "https://a.b/p/x?a=1&b=2", words = 1000, id = 7, body = "<p>Hello</p>",
                cover = { name = "cover.jpg", path = t.tmp .. "/cover.jpg" }, lead = "images/cover.jpg" }
    for k, v in pairs(extra or {}) do a[k] = v end
    local path = t.tmp .. "/" .. name
    assert(Epub.buildArticle(path, a))
    return path
end

return {
    ["article"] = function(t)
        local f = files(article(t, "a.epub", { comments = "<p>c</p>" }))
        for _, n in ipairs({ "OEBPS/article.xhtml", "OEBPS/comments.xhtml", "OEBPS/content.opf", "OEBPS/toc.ncx", "OEBPS/nav.xhtml" }) do t.xml(f[n], n) end
        t.has(f["OEBPS/article.xhtml"], "24 December 2026 · 4 min") t.has(f["OEBPS/article.xhtml"], 'class="lead"')
        t.has(f["OEBPS/article.xhtml"], 'href="substack://next"') t.eq(f["OEBPS/images/cover.jpg"], "JPEG")
    end,
    ["digest keeps the lead picture, drops next links"] = function(t)
        local out = t.tmp .. "/d.epub"
        t.eq(Epub.buildDigest(out, "Digest", { { path = article(t, "b.epub"), title = "B" }, { path = article(t, "c.epub", { lead = false }), title = "C" } }), 2)
        local f = files(out)
        t.has(f["OEBPS/ch01.xhtml"], 'src="images/ch01/cover.jpg"') t.eq(f["OEBPS/images/ch01/cover.jpg"], "JPEG") t.eq(f["OEBPS/images/ch02/cover.jpg"], nil)
        t.lacks(f["OEBPS/ch01.xhtml"], "substack://next") t.xml(f["OEBPS/ch01.xhtml"]) t.xml(f["OEBPS/content.opf"])
    end,
    ["restyle replaces only the stylesheet"] = function(t)
        local path = article(t, "old.epub")
        t.eq(Epub.restyle(path), false)
        -- An article as an older version would have written it.
        local w = Zip.newWriter(path .. ".2")
        for _, e in ipairs(Zip.read(path)) do w:add(e.name, e.name == "OEBPS/style.css" and "old {}" or e.data) end
        w:close() os.rename(path .. ".2", path)
        local before = files(path)
        t.eq(Epub.restyle(path), true)
        local after = files(path)
        t.eq(after["OEBPS/style.css"], Epub.CSS)
        before["OEBPS/style.css"], after["OEBPS/style.css"] = nil, nil
        t.eq(after, before)
    end,
    ["restyle leaves other or damaged files alone"] = function(t)
        local path = article(t, "cut.epub")
        local fh = io.open(path, "rb") local s = fh:read("*a") fh:close()
        local cut = s:sub(1, math.floor(#s / 2)) write(path, cut)
        t.eq((Epub.restyle(path)), nil)
        fh = io.open(path, "rb") t.eq(fh:read("*a") == cut, true) fh:close()
        write(path, "not a zip") t.eq((Epub.restyle(path)), nil)
    end,
}
