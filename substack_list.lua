--[[
The full-screen lists: a header (title, status line, optional tabs) and rich
rows with a thumbnail, title, details and progress.

Built on KOReader's Menu, so paging, swipes, keys and "go to page / search"
work as everywhere else. Only the header and the rows are our own.

Items are tables with:
  kind        "article" (default), "section" (heading), "row" (one line)
  text        title (also what the search looks at)
  subtitle    shown when the title fits on one line
  meta, right details under the title; right-hand text
  thumb       { url = cover address, epub = article path } or nil
  initial     letter shown when there is no picture
  progress    0..1, or nil for no bar
  dim, folded, action, hold_action
]]

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local Menu = require("ui/widget/menu")
local RenderImage = require("ui/renderimage")
local RightContainer = require("ui/widget/container/rightcontainer")
local OverlapGroup = require("ui/widget/overlapgroup")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local UnderlineContainer = require("ui/widget/container/underlinecontainer")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local logger = require("logger")
local Screen = Device.screen

local Thumbs = require("substack_thumbs")

-- Darker than KOReader's usual greys: colour e-ink panels have less contrast.
local GREY = Blitbuffer.COLOR_GRAY_4
local RULE = Blitbuffer.COLOR_GRAY_B

-- Substack's titles are set in a serif; fall back to the normal bold font.
local function titleFace(size)
    return Font:getFace("NotoSerif-Bold.ttf", size) or Font:getFace("smalltfont", size)
end

local function px(n) return Screen:scaleBySize(n) end

---------------------------------------------------------------------------
-- A filled bar, orange on colour screens
---------------------------------------------------------------------------

local Bar = Widget:extend{ width = 0, height = 0, accent = false, color = Blitbuffer.COLOR_BLACK }

function Bar:getSize() return Geom:new{ w = self.width, h = self.height } end

function Bar:paintTo(bb, x, y)
    if self.width <= 0 then return end
    if self.accent and Screen:isColorEnabled() and bb.paintRectRGB32 then
        bb:paintRectRGB32(x, y, self.width, self.height, Blitbuffer.ColorRGB32(0xF0, 0x5A, 0x12, 0xFF))
    else
        bb:paintRect(x, y, self.width, self.height, self.color)
    end
end

---------------------------------------------------------------------------
-- Header
---------------------------------------------------------------------------

local Tab = InputContainer:extend{ width = nil, height = nil, text = "", active = false, callback = nil }

function Tab:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    local line_h = px(3)
    self[1] = VerticalGroup:new{
        CenterContainer:new{
            dimen = Geom:new{ w = self.width, h = self.height - line_h },
            TextWidget:new{
                text = self.text,
                face = Font:getFace("smallinfofont", 18),
                bold = self.active,
                fgcolor = self.active and Blitbuffer.COLOR_BLACK or GREY,
                max_width = self.width - px(6),
            },
        },
        Bar:new{ width = self.width, height = line_h, accent = true,
                 color = self.active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE },
    }
    if not self.active then self[1][2].accent = false end
    self.ges_events.TapTab = { GestureRange:new{ ges = "tap", range = self.dimen } }
end

function Tab:onTapTab()
    if self.callback then self.callback() end
    return true
end

-- For devices with keys.
function Tab:onFocus() self[1][2].color = GREY return true end
function Tab:onUnfocus() self[1][2].color = self.active and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE return true end

local Header = InputContainer:extend{
    width = nil, title = "", subtitle = nil,
    tabs = nil,        -- list of { id, text }
    active_tab = nil,
    on_tab = nil, on_status = nil, on_menu = nil, on_close = nil,
}

function Header:init()
    self.title_bar = TitleBar:new{
        width = self.width,
        fullscreen = "true",
        align = "center",
        title = self.title,
        title_face = titleFace(24),
        subtitle = self.subtitle or nil,
        subtitle_face = Font:getFace("xx_smallinfofont"),
        left_icon = self.on_menu and "appbar.menu" or nil,
        left_icon_tap_callback = function() self.on_menu() end,
        close_callback = function() self.on_close() end,
        bottom_v_padding = self.tabs and px(2) or nil,
        show_parent = self.show_parent,
    }
    self.group = VerticalGroup:new{ align = "left", self.title_bar }
    self.tab_widgets = nil
    if self.tabs then
        local w = math.floor(self.width / #self.tabs)
        self.tab_widgets = HorizontalGroup:new{}
        for _i, t in ipairs(self.tabs) do
            table.insert(self.tab_widgets, Tab:new{
                width = w, height = px(38), text = t.text, active = t.id == self.active_tab,
                callback = function() self.on_tab(t.id) end,
            })
        end
        table.insert(self.group, self.tab_widgets)
    end
    table.insert(self.group, Bar:new{ width = self.width, height = Size.line.medium, color = RULE })
    self[1] = self.group
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.group:getSize().h }
    if self.on_status then
        self.ges_events.TapStatus = { GestureRange:new{ ges = "tap", range = function()
            return Geom:new{ x = self.dimen.x + px(80), y = self.dimen.y,
                             w = self.width - 2 * px(80), h = self.title_bar:getHeight() }
        end } }
    end
end

--- Tabs first: the title bar's buttons have a generous tap area that reaches
-- down into them.
function Header:propagateEvent(event)
    if self.tab_widgets and self.tab_widgets:handleEvent(event) then return true end
    return InputContainer.propagateEvent(self, event)
end

function Header:onTapStatus()
    self.on_status()
    return true
end

function Header:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    InputContainer.paintTo(self, bb, x, y)
end

-- What Menu expects from a title bar.
function Header:getHeight() return self.dimen.h end
function Header:setTitle(title, no_refresh) self.title = title self.title_bar:setTitle(title, no_refresh) end
function Header:setSubTitle(text, no_refresh)
    if self.subtitle then self.subtitle = text self.title_bar:setSubTitle(text, no_refresh) end
end
function Header:generateVerticalLayout()
    local layout = self.title_bar:generateVerticalLayout()
    if self.tab_widgets then
        local row = {}
        for _i, t in ipairs(self.tab_widgets) do row[#row + 1] = t end
        layout[#layout + 1] = row
    end
    return layout
end

---------------------------------------------------------------------------
-- Rows
---------------------------------------------------------------------------

local Row = InputContainer:extend{ item = nil, menu = nil, width = nil, height = nil, shortcut = nil }

function Row:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
    self.underline = UnderlineContainer:new{
        vertical_align = "top", padding = 0, linesize = Size.line.medium, color = RULE,
        dimen = Geom:new{ w = self.width, h = self.height },
        self:build(self.width, self.height - Size.line.medium),
    }
    self[1] = self.underline
end

function Row:onFocus() self.underline.color = Blitbuffer.COLOR_BLACK return true end
function Row:onUnfocus() self.underline.color = RULE return true end
function Row:onTapSelect() self.menu:onMenuSelect(self.item) return true end
function Row:onHoldSelect() self.menu:onMenuHold(self.item) return true end

--- Keyboard devices: the letter that selects this row.
function Row:shortcutWidget(h)
    if not self.shortcut then return HorizontalSpan:new{ width = 0 } end
    local side = math.min(px(28), h - px(6))
    return HorizontalGroup:new{
        self.menu:getItemShortCutIcon(Geom:new{ x = 0, y = 0, w = side, h = side }, self.shortcut, "square"),
        HorizontalSpan:new{ width = px(8) },
    }
end

--- One line: left text, right text.
function Row:line(w, h, left, right)
    return OverlapGroup:new{
        dimen = Geom:new{ w = w, h = h },
        LeftContainer:new{ dimen = Geom:new{ w = w, h = h }, left },
        RightContainer:new{ dimen = Geom:new{ w = w, h = h }, right },
    }
end

function Row:thumbnail(side)
    local item = self.item
    local path = item.thumb and Thumbs.get(item.thumb)
    if path then
        local ok, bb = pcall(RenderImage.renderImageFile, RenderImage, path, false)
        if ok and bb then
            return ImageWidget:new{
                image = bb, image_disposable = true, width = side, height = side,
                -- Fill the square; what sticks out is cropped evenly.
                scale_factor = math.max(side / bb:getWidth(), side / bb:getHeight()),
            }
        end
        logger.warn("Substack: unreadable thumbnail", path)
        os.remove(path)
    end
    self.thumb_missing = item.thumb and Thumbs.path(item.thumb) and true or false
    return FrameContainer:new{
        width = side, height = side, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_GRAY_E,
        CenterContainer:new{
            dimen = Geom:new{ w = side, h = side },
            TextWidget:new{
                text = item.initial or "", face = titleFace(math.max(12, math.floor(side / px(1) * 0.42))),
                fgcolor = Blitbuffer.COLOR_GRAY_6, bgcolor = Blitbuffer.COLOR_GRAY_E,
            },
        },
    }
end

function Row:build(w, h)
    local item, margin = self.item, self.menu.side_margin
    local inner_w = w - 2 * margin
    local lead = self:shortcutWidget(h)
    inner_w = inner_w - lead:getSize().w
    local content
    if item.kind == "section" or item.kind == "row" then
        local section = item.kind == "section"
        local right = TextWidget:new{ text = item.right or "", face = Font:getFace("xx_smallinfofont"), fgcolor = GREY }
        local text = item.text
        if item.folded ~= nil then text = (item.folded and "▸  " or "▾  ") .. text end
        local left = TextWidget:new{
            text = text, bold = section, face = Font:getFace("smallinfofont", section and 17 or 18),
            fgcolor = item.dim and GREY or Blitbuffer.COLOR_BLACK,
            max_width = inner_w - right:getSize().w - px(12),
        }
        content = self:line(inner_w, h, left, right)
    else
        content = self:article(inner_w, h)
    end
    local row = LeftContainer:new{
        dimen = Geom:new{ w = w, h = h },
        HorizontalGroup:new{ HorizontalSpan:new{ width = margin }, lead, content },
    }
    if item.kind == "section" then
        -- A light band, so headings stand out between the articles.
        return FrameContainer:new{ width = w, height = h, padding = 0, margin = 0, bordersize = 0,
                                   background = Blitbuffer.COLOR_GRAY_E, row }
    end
    return row
end

function Row:article(w, h)
    local item, sizes = self.item, self.menu.sizes
    local pad = sizes.pad
    local side = h - 2 * pad
    local gap = px(12)
    local text_w = w - side - gap
    local grey = item.dim and Blitbuffer.COLOR_GRAY_7 or GREY

    local right = TextWidget:new{ text = item.right or "", face = sizes.meta_face, fgcolor = grey, bold = item.right_bold }
    local meta = TextWidget:new{
        text = item.meta or "", face = sizes.meta_face, fgcolor = grey,
        max_width = text_w - right:getSize().w - (item.right and px(12) or 0),
    }
    local bar_h = px(3)
    local meta_h = meta:getSize().h
    local title_h = side - meta_h - bar_h - px(7)
    local title = TextBoxWidget:new{
        text = item.text or "", face = sizes.title_face, width = text_w,
        height = title_h, height_adjust = true, height_overflow_show_ellipsis = true,
        line_height = sizes.title_line_height, alignment = "left",
        fgcolor = item.dim and Blitbuffer.COLOR_GRAY_6 or Blitbuffer.COLOR_BLACK,
    }
    local heading = title
    if item.subtitle and title:getAllLineCount() == 1 then
        -- A one-line title leaves room for the subtitle.
        heading = VerticalGroup:new{
            align = "left", title,
            TextWidget:new{ text = item.subtitle, face = sizes.subtitle_face, max_width = text_w, fgcolor = grey },
        }
    end
    local bar
    if item.progress then
        local done = math.max(math.floor(text_w * math.min(item.progress, 1)), px(4))
        bar = OverlapGroup:new{
            dimen = Geom:new{ w = text_w, h = bar_h },
            Bar:new{ width = text_w, height = bar_h, color = Blitbuffer.COLOR_GRAY_D },
            Bar:new{ width = done, height = bar_h, accent = true },
        }
    end
    local text = VerticalGroup:new{ align = "left", heading, VerticalSpan:new{ width = px(3) }, self:line(text_w, meta_h, meta, right) }
    if item.progress then
        table.insert(text, VerticalSpan:new{ width = px(4) })
        table.insert(text, bar)
    end
    return HorizontalGroup:new{
        align = "center",
        self:thumbnail(side),
        HorizontalSpan:new{ width = gap },
        LeftContainer:new{ dimen = Geom:new{ w = text_w, h = side }, text },
    }
end

---------------------------------------------------------------------------
-- The list
---------------------------------------------------------------------------

local List = Menu:extend{
    is_borderless = true,
    is_popout = false,
    covers_fullscreen = true,
    empty = nil,       -- { text, button, callback } shown when there are no items
    header_opts = nil, -- see Header
    on_missing = nil,  -- function(sources): thumbnails this page lacks
    items_max_lines = 1, -- tells Menu that items have their own heights
}

function List:init()
    self.side_margin = px(16)
    self:buildHeader()
    Menu.init(self)
end

function List:buildHeader()
    local o = {}
    for k, v in pairs(self.header_opts or {}) do o[k] = v end
    o.width, o.title, o.show_parent = self.width or Screen:getWidth(), self.title, self
    o.on_close = function() self:onClose() end
    self.custom_title_bar = Header:new(o)
    self.title_bar = self.custom_title_bar
end

--- Changes tabs, title or status line; the caller refreshes the items.
function List:setHeader(changes)
    for k, v in pairs(changes) do
        if k == "title" then self.title = v else self.header_opts[k] = v end
    end
    local old = self.title_bar
    self:buildHeader()
    if self.content_group then
        self.content_group[1] = self.title_bar
        self.content_group:resetLayout()
    end
    if old then old:free() end
end

--- Updates only the status line under the title.
function List:setStatus(text)
    self.header_opts.subtitle = text
    if not self.title_bar.subtitle or self.title_bar.subtitle == text then return end
    self.title_bar:setSubTitle(text, true)
    UIManager:setDirty(self.show_parent, "ui", self.title_bar.dimen)
end

function List:setupItemHeights()
    local avail = self.available_height
    -- About 7 to 8 articles on a tall screen, fewer in landscape.
    local n = math.max(3, math.min(9, math.floor(avail / px(96) + 0.5)))
    local art_h = math.floor(avail / n)
    local pad = math.floor(art_h * 0.10)
    local meta_face = Font:getFace("xx_smallinfofont", 14)
    local probe = TextWidget:new{ text = "Ag", face = meta_face }
    local title_h = art_h - Size.line.medium - 2 * pad - probe:getSize().h - px(3) - px(7)
    probe:free()
    local line_height = 0.18
    local size = math.min(22, TextBoxWidget:getFontSizeToFitHeight(title_h, 2, line_height, "NotoSerif-Bold.ttf"))
    self.sizes = { article = art_h, pad = pad, meta_face = meta_face, title_face = titleFace(size),
                   subtitle_face = Font:getFace("NotoSerif-Regular.ttf", size - 3) or meta_face, title_line_height = line_height }

    local heights = { section = px(44), row = px(50) }
    self.page_items = {}
    local page, used = {}, 0
    local function flush()
        if #page > 0 then self.page_items[#self.page_items + 1] = page end
        page, used = {}, 0
    end
    for i, item in ipairs(self.item_table) do
        item.height = heights[item.kind] or art_h
        local need = item.height
        -- Never leave a heading alone at the bottom of a page.
        local nxt = self.item_table[i + 1]
        if item.kind == "section" and nxt and nxt.kind ~= "section" then need = need + (heights[nxt.kind] or art_h) end
        if used + need > avail then flush() end
        page[#page + 1] = i
        used = used + item.height
    end
    flush()
    if #self.page_items == 0 then self.page_items[1] = {} end
end

--- Menu looks up the page to show before it has laid out the new items.
function List:switchItemTable(title, items, ...)
    if items then
        self.item_table = items
        self:_recalculateDimen()
    end
    Menu.switchItemTable(self, title, items, ...)
end

function List:emptyWidget()
    local w = self.inner_dimen.w
    local group = VerticalGroup:new{
        align = "center",
        TextBoxWidget:new{
            text = self.empty.text, face = Font:getFace("smallinfofont", 19), width = math.floor(w * 0.72),
            alignment = "center", fgcolor = GREY,
        },
    }
    if self.empty.button then
        local button = Button:new{
            text = self.empty.button, callback = self.empty.callback, padding_h = px(18),
            radius = px(6), show_parent = self.show_parent,
        }
        table.insert(group, VerticalSpan:new{ width = px(24) })
        table.insert(group, button)
        self.layout[#self.layout + 1] = { button }
    end
    return CenterContainer:new{ dimen = Geom:new{ w = w, h = math.floor(self.available_height * 0.8) }, group }
end

function List:updateItems(select_number, no_recalculate_dimen)
    local old_dimen = self.dimen and self.dimen:copy()
    self.layout = {}
    self.item_group:clear()
    self.page_info:resetLayout()
    self.return_button:resetLayout()
    self.content_group:resetLayout()
    self:_recalculateDimen(no_recalculate_dimen)

    local missing = {}
    if #self.item_table == 0 then
        if self.empty then table.insert(self.item_group, self:emptyWidget()) end
    else
        for idx, index in ipairs(self.page_items[self.page]) do
            local item = self.item_table[index]
            item.idx = index
            if index == self.itemnumber then select_number = idx end
            local row = Row:new{
                item = item, idx = index, menu = self, show_parent = self.show_parent,
                width = self.inner_dimen.w, height = item.height,
                shortcut = self.is_enable_shortcut and self.item_shortcuts[idx] or nil,
            }
            if row.thumb_missing then missing[#missing + 1] = item.thumb end
            table.insert(self.item_group, row)
            table.insert(self.layout, { row })
        end
    end

    self:updatePageInfo(select_number)
    if self.page_num <= 1 then
        -- A single page needs no page controls.
        self.page_info_text:setText("")
        for _i, b in ipairs({ self.page_info_left_chev, self.page_info_right_chev,
                              self.page_info_first_chev, self.page_info_last_chev }) do b:hide() end
    end
    self:mergeTitleBarIntoLayout()
    UIManager:setDirty(self.show_parent, function()
        return "ui", old_dimen and old_dimen:combine(self.dimen) or self.dimen
    end)
    if #missing > 0 and self.on_missing then self.on_missing(missing) end
end

--- The first article (or row) on the current page, to come back to later.
function List:firstVisibleIndex()
    local page = self.page_items and self.page_items[self.page]
    return page and page[1] or 1
end

function List:onSelectByShortCut(_, keyevent)
    for k, v in ipairs(self.item_shortcuts) do
        local index = v == keyevent.key and self.page_items[self.page][k]
        if index then self:onMenuSelect(self.item_table[index]) break end
    end
    return true
end

-- Rows decide for themselves what happens; the list stays open underneath.
function List:onMenuSelect(item)
    if item.action then item.action() end
    return true
end

function List:onMenuHold(item)
    if item.hold_action then item.hold_action() elseif item.action and item.kind ~= "article" then item.action() end
    return true
end

--- Rotation or a resized window: lay everything out again, same place.
function List:onScreenResize()
    local index = self:firstVisibleIndex()
    self:init()
    self.page = self:getPageNumber(index)
    self:updateItems(1, true)
    return false
end
List.onSetDimensions = List.onScreenResize

--- Rotation goes to the window on top only, or to all of them: turn the app
-- underneath first, then lay this list out again.
function List:onSetRotationMode(mode)
    if mode ~= nil and mode ~= Screen:getRotationMode() then
        local reader = package.loaded["apps/reader/readerui"]
        local files = package.loaded["apps/filemanager/filemanager"]
        if reader and reader.instance then
            reader.instance.view:onSetRotationMode(mode)
        elseif files and files.instance then
            files.instance:onSetRotationMode(mode)
        else
            return
        end
    end
    if self.dimen.w ~= Screen:getWidth() or self.dimen.h ~= Screen:getHeight() then
        self:onScreenResize()
        UIManager:setDirty(self, "full")
    end
end

--- A list below another one may not hear about a rotation: catch up when shown.
function List:paintTo(...)
    if self.dimen.w ~= Screen:getWidth() or self.dimen.h ~= Screen:getHeight() then self:onScreenResize() end
    return Menu.paintTo(self, ...)
end

return List
