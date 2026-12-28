local SH = require("substack_html")
local Embeds = require("substack_embeds")
local function clean(s) return SH.toXhtml(SH.rewriteImages(SH.cleanBody(s), {})) end
local function attrs(json) return 'data-attrs="' .. json:gsub("&", "&amp;"):gsub('"', "&quot;") .. '"' end

return {
    ["mentions keep the name"] = function(t)
        local out = clean('<p>As <span class="mention-wrap" ' .. attrs('{"name":"Ann O\'Neil","id":1}') .. '></span> wrote</p>')
        t.has(out, "As <span class=\"mention\">Ann O'Neil</span> wrote") t.xml(out)
    end,
    ["tweet becomes a card"] = function(t)
        local out = clean('<div class="twitter-embed" ' .. attrs('{"url":"https://x.com/a/status/1","full_text":"One & two\\n\\nThree https://t.co/abc","username":"a","name":"Al","date":"2026-12-24T03:00:00Z","quoted_tweet":{"full_text":"inner"},"photos":null}') .. '></div><p>after</p>')
        t.has(out, "One &amp; two<br/><br/>Three</p>") t.has(out, "24 December 2026") t.has(out, "inner")
        t.lacks(out, "t.co") t.has(out, "<p>after</p>") t.xml(out)
    end,
    ["tweet with markup in its data"] = function(t)
        local out = clean('<div class="twitter-embed" data-attrs="{&quot;full_text&quot;:&quot;<span class=\\&quot;x\\&quot;>@Al</span> 1 < 2&quot;,&quot;name&quot;:&quot;Bo&quot;}"></div>')
        t.has(out, '<p class="card-text">@Al 1 &lt; 2</p>') t.xml(out)
    end,
    ["linked post, nested blocks removed whole"] = function(t)
        local out = clean('<div class="embedded-post-wrap" ' .. attrs('{"url":"https://a.b/p/x","title":"T","publication_name":"P","truncated_body_text":"Body"}')
            .. '><a class="embedded-post" href="z"><div class="h"><div>Read more</div></div></a></div><p>after</p>')
        t.has(out, '<a href="https://a.b/p/x">T</a>') t.lacks(out, "Read more") t.has(out, "<p>after</p>") t.xml(out)
    end,
    ["gallery and chart become pictures"] = function(t)
        local s = SH.cleanBody('<div class="image-gallery-embed" ' .. attrs('{"gallery":{"caption":"Cap","images":[{"src":"https://i/1.png"},{"src":"https://i/2.png"}]}}') .. '></div>'
            .. '<div class="datawrapper-wrap outer" ' .. attrs('{"url":"https://d/1","thumbnail_url":"https://i/3.png","title":"Chart"}') .. '><iframe src="https://d/1"></iframe><script>x<y</script></div>')
        t.eq(SH.collectImages(s), { "https://i/1.png", "https://i/2.png", "https://i/3.png" }) t.has(s, "Cap") t.lacks(s, "script")
    end,
    ["subscribe and share buttons go, others stay"] = function(t)
        local function b(url, text) return '<p class="button-wrapper" ' .. attrs('{"url":"' .. url .. '","text":"' .. text .. '"}') .. '><a class="button" href="' .. url .. '"><span>' .. text .. '</span></a></p>' end
        t.eq(clean(b("https://a.b/subscribe?", "Subscribe") .. b("https://a.b/p/x?action=share", "Share") .. b("%%share_url%%", "Share")), "")
        t.has(clean(b("https://shop.example/book", "Preorder")), '<a href="https://shop.example/book">Preorder</a>')
    end,
    ["image links are unwrapped whole"] = function(t)
        local out = SH.toXhtml(SH.rewriteImages(SH.cleanBody('<figure><a class="image-link image2 is-viewable-img" href="u"><div class="image2-inset"><picture><source srcset="x"><img src="https://i/1.png"></picture><div></div></div></a><figcaption>c</figcaption></figure>'), { ["https://i/1.png"] = "images/1.png" }))
        t.eq(out, '<figure><img src="images/1.png" alt=""/><figcaption>c</figcaption></figure>')
    end,
    ["footnote number sits in the text"] = function(t)
        local out = clean('<p>x<a class="footnote-anchor" id="footnote-anchor-1" href="#footnote-1" target="_self">1</a></p><div class="footnote" data-component-name="F"><a id="footnote-1" href="#footnote-anchor-1" class="footnote-number" contenteditable="false" target="_self">1</a><div class="footnote-content"><p>Note</p></div></div>')
        t.has(out, 'id="footnote-1" epub:type="footnote"') t.has(out, 'class="footnote-number">1</a> Note</p>') t.xml(out)
    end,
    ["wide pictures fill the line"] = function(t)
        local function img(name) return SH.rewriteImages('<img src="https://i/' .. name .. '">', { ["https://i/" .. name] = "images/1.jpg" }) end
        t.has(img("a_1456x816.png"), 'class="wide"') t.has(img("a_800x1200.png"), 'class="tall"') t.lacks(img("a_200x100.png"), "wide") t.lacks(img("a.png"), "wide")
    end,
    ["subscribe form"] = function(t)
        t.eq(clean('<div class="subscription-widget-wrap-editor" data-attrs="{}"><div class="subscription-widget"><div class="preamble"><p>x</p></div><form><input type="email"></form></div></div><p>k</p>'), "<p>k</p>")
    end,
    ["broken data is left alone"] = function(t)
        t.eq(clean('<div class="twitter-embed" data-attrs="{oops"><p>text</p></div>'), '<div class="twitter-embed" data-attrs="{oops"><p>text</p></div>')
        t.has(clean('<div class="twitter-embed" data-attrs="{}"><p>never closed'), "never closed")
    end,
    ["does a post bring its own picture"] = function(t)
        local id = "77dea652-c198-47d7-8335-3fef9d732f12"
        local late = "<p>" .. ("word "):rep(60) .. '</p><img src="https://cdn/w_10/https%3A%2F%2Fs3%2F' .. id .. '_1540x1096.png">'
        t.eq(SH.hasImage(late, "https://s3/" .. id .. "_1540x1096.png"), true)
        t.eq(SH.hasImage(late, "https://s3/11111111-c198-47d7-8335-3fef9d732f12_1x1.png"), false)
        t.eq(SH.hasImage('<p>hi</p><img src="https://s3/other.png">', "https://s3/x.png"), true)
        t.eq(SH.hasImage("<p>no pictures</p>", "https://s3/x.png"), false)
    end,
    ["thumbnail addresses"] = function(t)
        local want = "https://substackcdn.com/image/fetch/w_320,h_320,c_fill,g_auto,f_jpg,q_auto:good/https%3A%2F%2Fs3.example%2Fa.png"
        t.eq(SH.thumbUrl("https://s3.example/a.png", 320), want)
        t.eq(SH.thumbUrl("https://substackcdn.com/image/fetch/$s_!x!,w_56,c_limit/https%3A%2F%2Fs3.example%2Fa.png", 320), want)
    end,
    ["dates and logo"] = function(t)
        t.eq(Embeds.longDate("2026-01-05T10:00:00Z"), "5 January 2026") t.eq(Embeds.longDate("n/a"), nil)
        t.eq(SH.feedLogo("<channel><image><url>https://a/l.png?x=1&amp;y=2</url></image><item></item></channel>"), "https://a/l.png?x=1&y=2")
        t.eq(SH.feedLogo("<channel><item><image><url>https://no</url></image></item></channel>"), nil)
    end,
}
