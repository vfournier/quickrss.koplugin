-- QuickRSS: Article Reader
-- Full-screen HTML article viewer.  Uses ScrollHtmlWidget (KOReader's
-- built-in HTML/CSS engine) so paragraphs, bold, lists, and inline images
-- all render correctly.
--
-- Images referenced by remote URLs are downloaded on first open and cached
-- locally so they persist across sessions.  The resource directory is passed
-- to ScrollHtmlWidget so the engine resolves the local filenames correctly.
--
-- Constructor fields:
--   article  table  { title, content, full_text, … } from Parser

local Blitbuffer       = require("ffi/blitbuffer")
local Button           = require("ui/widget/button")
local Cache            = require("modules/data/cache")
local Config           = require("modules/data/config")
local Device           = require("device")
local Event            = require("ui/event")
local FrameContainer   = require("ui/widget/container/framecontainer")
local Geom             = require("ui/geometry")
local GestureRange     = require("ui/gesturerange")
local HorizontalGroup  = require("ui/widget/horizontalgroup")
local HorizontalSpan   = require("ui/widget/horizontalspan")
local Images           = require("modules/data/images")
local ImageViewer      = require("ui/widget/imageviewer")
local InputContainer   = require("ui/widget/container/inputcontainer")
local lfs              = require("libs/libkoreader-lfs")
local LineWidget       = require("ui/widget/linewidget")
local ButtonDialog     = require("ui/widget/buttondialog")
local Font             = require("ui/font")
local Icons            = require("modules/ui/icons")
local InfoMessage      = require("ui/widget/infomessage")
local NetworkMgr       = require("ui/network/manager")
local Notification     = require("ui/widget/notification")
local Parser           = require("modules/data/parser")
local QRMessage        = require("ui/widget/qrmessage")
local ScrollHtmlWidget = require("ui/widget/scrollhtmlwidget")
local Size             = require("ui/size")
local TextUtil         = require("modules/data/text_util")
local TitleBar         = require("ui/widget/titlebar")
local Translator       = require("ui/translator")
local UIManager        = require("ui/uimanager")
local VerticalGroup    = require("ui/widget/verticalgroup")
local _                = require("gettext")

local Screen     = Device.screen
local IMAGE_DIR  = Images.IMAGE_DIR
local escapeHtml = TextUtil.escapeHtml
local formatDate = TextUtil.formatDate

-- Estimate reading time from plain text (~200 wpm).  Returns "~N min read"
-- or nil when the text is too short to be worth displaying.
local function readingTime(text)
    if not text or text == "" then return nil end
    local words = 0
    for _ in text:gmatch("%S+") do words = words + 1 end
    local mins = math.max(1, math.ceil(words / 200))
    return "~" .. mins .. " min read"
end

-- Remove the first <h1/h2/h3> from html whose plain text matches title.
-- Feeds often include the article title as the first heading in the body,
-- which is redundant now that we inject our own <h1>.
local function stripLeadingTitle(html, title)
    if not title or title == "" then return html end
    local function norm(s)
        return s
            :gsub("<[^>]+>", "")
            :gsub("&amp;", "&"):gsub("&lt;", "<"):gsub("&gt;", ">")
            :gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&[^;]+;", "")
            :gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    end
    local title_norm = norm(title):lower()
    local result = html:gsub("<[hH][123][^>]*>([%s%S]-)</[hH][123]>",
        function(inner)
            if norm(inner):lower() == title_norm then return "" end
        end, 1)
    return result
end

-- ── CSS ───────────────────────────────────────────────────────────────────────
-- MuPDF does not DPI-scale CSS pt values, so we must scale font-size ourselves
-- via Screen:scaleBySize() to match KOReader's native font sizing.
-- line_spacing is stored as an integer x10 (15 = 1.5).
-- When the user picks a font file we load it via @font-face so MuPDF uses the
-- exact file rather than trying to match a family name.
local function makeCSS(prefs)
    local font_face_rule = ""
    local font_family    = "serif"
    if prefs.font_file and prefs.font_file ~= "" then
        font_face_rule = string.format(
            '@font-face { font-family: "UserFont"; src: url("%s"); }\n',
            prefs.font_file)
        font_family = '"UserFont", serif'
    end
    local scaled_size = Screen:scaleBySize(prefs.font_size)
    return font_face_rule .. string.format([[
@page { margin: 0; }
body {
    margin: 0;
    font-family: %s;
    font-size: %.1fpt;
    line-height: %.1f;
    text-align: %s;
}
.content             { margin: 0 1em 0 1.5em; padding-top: 0.5em; }
p                    { margin: 0.6em 0; }
h1, h2, h3, h4, h5  { font-weight: bold; margin: 0.8em 0 0.3em; }
img                  { min-width: 40%% !important; max-width: 100%% !important; height: auto !important; display: block !important; margin: 0.5em auto !important; }
ol, ul               { margin: 0.5em 0; padding: 0 1.7em; }
li                   { margin: 0.2em 0; }
blockquote           { margin: 0.5em 1em; }
a                    { text-decoration: underline; }
.img-link             { display: block !important; text-align: center !important; text-decoration: none !important; }
.meta                { font-size: 0.85em; margin: 0 0 0.8em; }
.ft-prompt           { text-align: center; margin: 1.4em 0 1em; padding: 0.6em 1em; border: 1px solid #333333; }
.ft-prompt a         { text-decoration: none; font-weight: bold; }
.ai-summary-box      { margin: 0.8em 0 1em; padding: 0.7em 0.9em; border: 1px solid #666666; }
.ai-summary-title    { font-weight: bold; font-size: 0.9em; margin: 0 0 0.4em; }
.ai-summary-box a    { text-decoration: none; font-weight: bold; }
hr                   { border: none; border-top: 1px solid #999999; margin: 0.8em 0 1em; }
figure               { text-align: center; margin: 0.5em 0; }
]], font_family, scaled_size, prefs.line_spacing / 10,
        (prefs.justify == false) and "left" or "justify")
end

-- ─────────────────────────────────────────────────────────────────────────────
local ArticleReader = InputContainer:extend{
    article       = nil,   -- populated by caller
    articles      = nil,   -- optional: list for prev/next navigation (may be filtered)
    all_articles  = nil,   -- optional: full unfiltered cache list for persistence
    article_index = 0,     -- position of `article` within `articles`
    on_close      = nil,   -- callback when user exits the reader (not on navigate)
}

function ArticleReader:init()
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()

    self.key_events = {
        Close    = { { "Back" }, doc = "close article reader" },
        NextPage = { { "RPgFwd" }, { "LPgFwd" }, doc = "scroll down" },
        PrevPage = { { "RPgBack" }, { "LPgBack" }, doc = "scroll up" },
    }

    -- Swipe left/right to navigate between articles
    local full_range = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h }
    self.ges_events.Swipe = {
        GestureRange:new{ ges = "swipe", range = full_range },
    }

    -- Text selection gestures (propagated to HtmlBoxWidget)
    self.ges_events.HoldStartText = {
        GestureRange:new{ ges = "hold", range = full_range },
    }
    self.ges_events.HoldPanText = {
        GestureRange:new{ ges = "hold_pan", range = full_range },
    }
    self.ges_events.HoldReleaseText = {
        GestureRange:new{ ges = "hold_release", range = full_range },
        args = function(text)
            self:_showTextMenu(text)
        end,
    }

    self.prefs = Config.getReaderSettings()

    local title_bar = TitleBar:new{
        width                  = screen_w,
        title                  = self.article.title or "",
        with_bottom_line       = true,
        bottom_v_padding       = 0,
        left_icon              = "appbar.settings",
        left_icon_tap_callback = function() self:_openReaderSettings() end,
        close_callback         = function() self:onClose() end,
        show_parent            = self,
    }
    local title_h = title_bar:getSize().h

    -- Make the title text area tappable to show the article context menu.
    -- Icon buttons (~44px each side) consume their own taps, so we only
    -- need to handle taps in the middle region of the title bar.
    local icon_w = Screen:scaleBySize(44)
    self.ges_events.TapTitle = {
        GestureRange:new{
            ges   = "tap",
            range = Geom:new{ x = icon_w, y = 0, w = screen_w - icon_w * 2, h = title_h },
        },
    }

    -- ── Prev / Next navigation footer ─────────────────────────────────────────
    local nav_footer_widget = nil
    local footer_h          = 0

    local prev_art = (self.articles and self.article_index > 1)
        and self.articles[self.article_index - 1] or nil
    local next_art = (self.articles and self.article_index < #self.articles)
        and self.articles[self.article_index + 1] or nil

    if prev_art or next_art then
        local half_w = math.floor(screen_w / 2)
        local function trunc(s, n)
            s = s or ""
            -- Walk UTF-8 code points to avoid splitting multi-byte characters.
            local chars, pos = 0, 1
            while pos <= #s and chars < n do
                local b = s:byte(pos)
                if     b < 0x80  then pos = pos + 1
                elseif b < 0xE0 then pos = pos + 2
                elseif b < 0xF0 then pos = pos + 3
                else                  pos = pos + 4 end
                chars = chars + 1
            end
            if pos > #s then return s end
            return s:sub(1, pos - 1) .. "…"
        end

        local left_widget, right_widget
        if prev_art then
            left_widget = Button:new{
                text     = "◀  " .. trunc(prev_art.title, 25),
                width    = half_w,
                callback = function() self:_navigateTo(self.article_index - 1) end,
            }
        else
            left_widget = HorizontalSpan:new{ width = half_w }
        end

        if next_art then
            right_widget = Button:new{
                text     = trunc(next_art.title, 25) .. "  ▶",
                width    = half_w,
                callback = function() self:_navigateTo(self.article_index + 1) end,
            }
        else
            right_widget = HorizontalSpan:new{ width = half_w }
        end

        nav_footer_widget = VerticalGroup:new{
            align = "left",
            LineWidget:new{ dimen = Geom:new{ w = screen_w, h = Size.line.thin } },
            HorizontalGroup:new{ align = "center", left_widget, right_widget },
        }
        footer_h = nav_footer_widget:getSize().h
    end

    self.html = self:_buildHtml()
    self.scroll_w = screen_w
    self.scroll_h = screen_h - title_h - footer_h

    -- Build layout: title_bar → scroll → (optional footer).
    -- nav_footer_widget is optional; track scroll_idx so that _applyPrefs can
    -- replace the scroll widget regardless of what precedes it.
    self.layout_group = VerticalGroup:new{ align = "left", title_bar }
    self.scroll_idx = #self.layout_group + 1
    table.insert(self.layout_group, ScrollHtmlWidget:new{
        html_body               = self.html,
        css                     = makeCSS(self.prefs),
        width                   = self.scroll_w,
        height                  = self.scroll_h,
        dialog                  = self,
        html_resource_directory = IMAGE_DIR,
        highlight_text_selection = true,
        html_link_tapped_callback = function(link)
            self:_onLinkTapped(link)
        end,
    })
    if nav_footer_widget then
        table.insert(self.layout_group, nav_footer_widget)
    end

    self[1] = FrameContainer:new{
        width      = screen_w,
        height     = screen_h,
        padding    = 0,
        margin     = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        self.layout_group,
    }
end

function ArticleReader:_buildHtml()
    local art_settings = Config.getArticleSettings()
    local article_images_enabled = art_settings.article_images_enabled
    local content_parts = {}

    -- Banner image rendered inside the HTML content (only when supported & present)
    if article_images_enabled and self.article.image_path
    and Images.isSupportedImagePath(self.article.image_path)
    and lfs.attributes(self.article.image_path, "mode") == "file" then
        local fname = self.article.image_path:match("([^/]+)$")
        if fname then
            table.insert(content_parts,
                '<a class="img-link" href="quickrss-img:' .. fname .. '">'
                .. '<img src="' .. fname .. '" style="width:100%">'
                .. '</a>')
        end
    end

    -- Title as H1
    table.insert(content_parts,
        '<h1>' .. escapeHtml(self.article.title) .. '</h1>')

    -- Meta line: "Source · Date · reading time" (omit empty parts)
    local meta_parts = {}
    if self.article.source and self.article.source ~= "" then
        table.insert(meta_parts, escapeHtml(self.article.source))
    end
    local fmt_date = formatDate(self.article.date)
    if fmt_date then
        table.insert(meta_parts, escapeHtml(fmt_date))
    end
    local rt = readingTime(self.article.full_text)
    if rt then
        table.insert(meta_parts, rt)
    end
    if #meta_parts > 0 then
        table.insert(content_parts,
            '<p class="meta">' .. table.concat(meta_parts, " &middot; ") .. '</p>')
    end

    table.insert(content_parts, '<hr>')

    -- Collapsible Inoreader Intelligence AI summary (when pre-generated via rules/app)
    if type(self.article.summaries) == "table" and #self.article.summaries > 0 then
        local first = self.article.summaries[1]
        local s_title = escapeHtml(first.prompt_name or _("AI Summary"))
        if self._show_ai_summary then
            local blocks = {}
            for _, s in ipairs(self.article.summaries) do
                local pname = escapeHtml(s.prompt_name or _("AI Summary"))
                local body_html = (s.summary or ""):gsub("<[sS][cC][rR][iI][pP][tT][^>]*>[%s%S]-</[sS][cC][rR][iI][pP][tT]>", "")
                table.insert(blocks,
                    '<p class="ai-summary-title">' .. pname .. '</p>' .. body_html)
            end
            table.insert(content_parts,
                '<div class="ai-summary-box">'
                .. table.concat(blocks, '<hr>')
                .. '<p style="text-align:center;margin:0.5em 0 0;"><a href="quickrss-summary:toggle">'
                .. escapeHtml(_("Hide AI summary")) .. '</a></p></div>')
        else
            table.insert(content_parts,
                '<div class="ai-summary-box" style="text-align:center;">'
                .. '<a href="quickrss-summary:toggle">'
                .. escapeHtml(_("Show AI summary") .. " · " .. s_title)
                .. '</a></div>')
        end
    end

    -- ── Body content ──────────────────────────────────────────────────────────
    local body = self.article.content or ""
    if body == "" then
        local fallback = escapeHtml(self.article.full_text or _("No content available."))
        fallback = fallback:gsub("\n\n+", "</p><p>"):gsub("\n", "<br>")
        body = "<p>" .. fallback .. "</p>"
    end

    body = stripLeadingTitle(body, self.article.title)

    local function escPat(s)
        return s:gsub("([%(%)%.%%%+%-%*%?%[%^%$])", "%%%1")
    end
    local function stripImgByBase(html, base_url, max)
        local ep = escPat(base_url)
        local r, n = html:gsub('<[Ii][Mm][Gg][^>]*[Ss][Rr][Cc]%s*=%s*"' .. ep .. '[^"]*"[^>]*/?>', "", max)
        if n > 0 then return r end
        r = html:gsub("<[Ii][Mm][Gg][^>]*[Ss][Rr][Cc]%s*=%s*'" .. ep .. "[^']*'[^>]*/?>", "", max)
        return r
    end

    if article_images_enabled then
        if self.article.image_url then
            local base = self.article.image_url:match("^([^?#]+)") or self.article.image_url
            local stem = base:match("^(.-)%-%d+x%d+%.[^./]+$")
                         or base:match("^(.+)%.[^./]+$")
            if stem and stem ~= "" then base = stem end
            body = stripImgByBase(body, base)
        end

        body = Images.constrainImages(body)
        if body:find('src%s*=%s*["\']https?://') or body:find('src%s*=%s*["\']//') then
            if NetworkMgr:isConnected() then
                local failed_urls = Cache.loadFailedImages()
                body = Images.localizeImages(body, {
                    failed_urls = failed_urls,
                    base_url    = self.article.link,
                })
                if self.article.content then
                    self.article.content = Images.localizeImages(
                        Images.constrainImages(self.article.content),
                        { failed_urls = failed_urls, base_url = self.article.link }
                    )
                end
                Cache.saveFailedImages(failed_urls)
                local persist_list = self.all_articles or self.articles
                if persist_list then
                    Cache.saveArticles(persist_list)
                end
            end
        end

        if self.article.image_path then
            local fname = self.article.image_path:match("([^/]+)$")
            if fname then
                body = stripImgByBase(body, fname, 1)
            end
        end

        body = body:gsub('(<[Ii][Mm][Gg][^>]*[Ss][Rr][Cc]%s*=%s*"([^"/]+)"[^>]*/?>)',
            function(tag, src)
                if Images.isSupportedImagePath(src) then
                    return '<a class="img-link" href="quickrss-img:' .. src .. '">' .. tag .. '</a>'
                end
                return tag
            end)
        body = body:gsub("(<[Ii][Mm][Gg][^>]*[Ss][Rr][Cc]%s*=%s*'([^'/]+)'[^>]*/?>)",
            function(tag, src)
                if Images.isSupportedImagePath(src) then
                    return '<a class="img-link" href="quickrss-img:' .. src .. '">' .. tag .. '</a>'
                end
                return tag
            end)
    else
        body = body:gsub("<[Ii][Mm][Gg][^>]*/?>", "")
        body = body:gsub("</[Ii][Mm][Gg]%s*>", "")
    end

    local ft_prompt = ""
    if art_settings.fulltext_mode ~= "off" and Parser.needsFullText(self.article) then
        local label = (self.article.fulltext_source == "failed")
            and _("Retry full article")
            or  _("Fetch full article")
        ft_prompt = '\n<div class="ft-prompt"><a href="quickrss-fulltext:fetch">'
            .. escapeHtml(label) .. '</a></div>'
    end

    return '<div class="content">\n'
        .. table.concat(content_parts, "\n") .. "\n"
        .. body
        .. ft_prompt
        .. "\n</div>"
end

function ArticleReader:_fetchFullText()
    if self._fetching_ft then return end
    self._fetching_ft = true
    local msg = InfoMessage:new{
        text = _("Fetching full article…"),
        timeout = 30,
    }
    UIManager:show(msg)
    UIManager:nextTick(function()
        Parser.fetchArticleFullText(self.article,
            function()
                local art_settings = Config.getArticleSettings()
                if art_settings.thumbnails_enabled and self.article.image_url
                and not self.article.image_path and NetworkMgr:isConnected() then
                    local failed_urls = Cache.loadFailedImages()
                    local fname = Images.downloadImage(self.article.image_url, {
                        failed_urls = failed_urls,
                        base_url    = self.article.link,
                    })
                    if fname then
                        self.article.image_path = IMAGE_DIR .. "/" .. fname
                    end
                    Cache.saveFailedImages(failed_urls)
                end
                self.html = self:_buildHtml()
                local persist_list = self.all_articles or self.articles
                if persist_list then
                    Cache.saveArticles(persist_list)
                end
                self._fetching_ft = false
                UIManager:close(msg)
                self:_applyPrefs(self.prefs)
            end,
            function()
                self._fetching_ft = false
                UIManager:close(msg)
                UIManager:show(Notification:new{
                    text = _("Could not fetch full article"),
                })
            end
        )
    end)
end

function ArticleReader:_openReaderSettings()
    local ReaderSettingsUI = require("modules/ui/reader_settings")
    UIManager:show(ReaderSettingsUI:new{
        on_change = function(prefs)
            self:_applyPrefs(prefs)
        end,
    })
end

function ArticleReader:onTapTitle()
    local ArticleMenu = require("modules/ui/article_menu")
    local persist_list = self.all_articles or self.articles
    ArticleMenu.show(self.article, persist_list, function()
        -- If the article was deleted, close the reader
        local found = false
        if persist_list then
            for _, a in ipairs(persist_list) do
                if a == self.article then found = true; break end
            end
        end
        if not found then
            self:onClose()
        end
    end, {
        on_fetch_fulltext = function()
            self:_fetchFullText()
        end,
    })
    return true
end

function ArticleReader:_applyPrefs(prefs)
    self.prefs = prefs
    self.layout_group[self.scroll_idx] = ScrollHtmlWidget:new{
        html_body               = self.html,
        css                     = makeCSS(prefs),
        width                   = self.scroll_w,
        height                  = self.scroll_h,
        dialog                  = self,
        html_resource_directory = IMAGE_DIR,
        highlight_text_selection = true,
        html_link_tapped_callback = function(link)
            self:_onLinkTapped(link)
        end,
    }
    self.layout_group:resetLayout()
    UIManager:setDirty(self, function() return "full", self.dimen end)
end

function ArticleReader:_onLinkTapped(link)
    if not link or not link.uri then return end

    if link.uri == "quickrss-fulltext:fetch" then
        self:_fetchFullText()
        return
    end

    if link.uri == "quickrss-summary:toggle" then
        self._show_ai_summary = not self._show_ai_summary
        self.html = self:_buildHtml()
        self:_applyPrefs(self.prefs)
        return
    end

    local img_file = link.uri:match("^quickrss%-img:(.+)$")
    if img_file then
        -- Reject path traversal and unsupported/missing files.
        if img_file:find("/", 1, true) or img_file:find("..", 1, true)
        or not Images.isSupportedImagePath(img_file) then
            return
        end
        local path = IMAGE_DIR .. "/" .. img_file
        if lfs.attributes(path, "mode") ~= "file" then return end
        local ok, viewer = pcall(function()
            return ImageViewer:new{
                file           = path,
                fullscreen     = true,
                with_title_bar = false,
            }
        end)
        if ok and viewer then
            UIManager:show(viewer)
        end
        return
    end

    if link.uri:match("^https?://") then
        self:_showLinkMenu(link.uri)
    end
end

function ArticleReader:_showLinkMenu(url)
    local dialog
    dialog = ButtonDialog:new{
        title = url,
        title_face = Font:getFace("cfont", 14),
        buttons = {
            {{ text = Icons.COPY .. "  " .. _("Copy Link"), callback = function()
                UIManager:close(dialog)
                if Device:hasClipboard() then
                    Device.input.setClipboardText(url)
                    UIManager:show(Notification:new{
                        text = _("Link copied to clipboard"),
                    })
                else
                    UIManager:show(Notification:new{
                        text = _("Clipboard not available on this device"),
                    })
                end
            end }},
            {{ text = Icons.QRCODE .. "  " .. _("Show QR Code"), callback = function()
                UIManager:close(dialog)
                UIManager:show(QRMessage:new{
                    text   = url,
                    width  = Screen:getWidth(),
                    height = Screen:getHeight(),
                })
            end }},
        },
    }
    UIManager:show(dialog)
end

function ArticleReader:_showTextMenu(text)
    if not text or text == "" then return end
    local dialog
    local display = TextUtil.truncUtf8(text, 80)
    dialog = ButtonDialog:new{
        title = display,
        title_face = Font:getFace("cfont", 14),
        buttons = {
            {
                { text = Icons.COPY .. "  " .. _("Copy"), callback = function()
                    UIManager:close(dialog)
                    if Device:hasClipboard() then
                        Device.input.setClipboardText(text)
                        UIManager:show(Notification:new{
                            text = _("Copied to clipboard"),
                        })
                    else
                        UIManager:show(Notification:new{
                            text = _("Clipboard not available on this device"),
                        })
                    end
                end },
                { text = Icons.DICT .. "  " .. _("Dictionary"), callback = function()
                    UIManager:close(dialog)
                    self:_lookupText(text)
                end },
            },
            {
                { text = Icons.TRANSLATE .. "  " .. _("Translate"), callback = function()
                    UIManager:close(dialog)
                    Translator:showTranslation(text)
                end },
                { text = Icons.QRCODE .. "  " .. _("QR Code"), callback = function()
                    UIManager:close(dialog)
                    UIManager:show(QRMessage:new{
                        text   = text,
                        width  = Screen:getWidth(),
                        height = Screen:getHeight(),
                    })
                end },
            },
        },
    }
    UIManager:show(dialog)
end

-- Dispatch dictionary lookup to the active FileManager or ReaderUI instance.
function ArticleReader:_lookupText(text)
    local FileManager = require("apps/filemanager/filemanager")
    local ReaderUI = require("apps/reader/readerui")
    local ui = ReaderUI.instance or FileManager.instance
    if ui then
        ui:handleEvent(Event:new("LookupWord", text))
    else
        UIManager:show(Notification:new{
            text = _("No dictionary available"),
        })
    end
end

function ArticleReader:onNextPage()
    local html_widget = self.layout_group and self.layout_group[self.scroll_idx]
    if html_widget and html_widget.onScrollDown then
        html_widget:onScrollDown()
        return true
    end
    return false
end

function ArticleReader:onPrevPage()
    local html_widget = self.layout_group and self.layout_group[self.scroll_idx]
    if html_widget and html_widget.onScrollUp then
        html_widget:onScrollUp()
        return true
    end
    return false
end

function ArticleReader:onClose()
    UIManager:close(self)
    if not self._navigating then
        -- Full e-ink flash so the feed list underneath redraws without ghosting.
        UIManager:setDirty(nil, "full")
        if self.on_close then
            self.on_close()
        end
    end
end

-- Trigger a full e-ink flash on first display to clear ghosting.
function ArticleReader:onShow()
    UIManager:setDirty(self, function()
        return "full", self.dimen
    end)
end

function ArticleReader:onSwipe(_, ges_ev)
    if ges_ev.direction == "west" then
        self:_navigateTo(self.article_index + 1)
        return true
    elseif ges_ev.direction == "east" then
        self:_navigateTo(self.article_index - 1)
        return true
    elseif ges_ev.direction == "northeast"
        or ges_ev.direction == "northwest"
        or ges_ev.direction == "southeast"
        or ges_ev.direction == "southwest" then
        UIManager:setDirty(nil, "full", nil, true)
        return false
    end
end

-- Close the current reader and open the article at new_idx in the list.
function ArticleReader:_navigateTo(new_idx)
    if not self.articles
    or new_idx < 1 or new_idx > #self.articles then
        return
    end
    local target = self.articles[new_idx]
    if not target.read then
        target.read = true
        if target.inoreader_id then
            require("modules/data/inoreader_queue").enqueueRead(target.inoreader_id, true)
        end
        Cache.saveArticles(self.all_articles or self.articles)
    end
    self._navigating = true
    UIManager:close(self)
    UIManager:show(ArticleReader:new{
        article       = target,
        articles      = self.articles,
        all_articles  = self.all_articles,
        article_index = new_idx,
        on_close      = self.on_close,
    })
end

return ArticleReader
