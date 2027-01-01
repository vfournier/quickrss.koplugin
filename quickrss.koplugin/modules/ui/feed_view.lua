-- QuickRSS: UI Module
-- Fullscreen article-list overlay. Fetches all configured feeds on open and
-- merges their articles into a single paginated list.
-- Tapping the settings icon (top-left) opens the feed management popup.

local Button          = require("ui/widget/button")
local ButtonDialog    = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local InfoMessage     = require("ui/widget/infomessage")
local Config          = require("modules/data/config")
local Icons           = require("modules/ui/icons")
local Device          = require("device")
local Font            = require("ui/font")
local FrameContainer  = require("ui/widget/container/framecontainer")
local Geom            = require("ui/geometry")
local GestureRange    = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan  = require("ui/widget/horizontalspan")
local InputContainer  = require("ui/widget/container/inputcontainer")
local LineWidget      = require("ui/widget/linewidget")
local Cache           = require("modules/data/cache")
local lfs             = require("libs/libkoreader-lfs")
local Parser          = require("modules/data/parser")
local Size            = require("ui/size")
local T               = require("ffi/util").template
local TextBoxWidget   = require("ui/widget/textboxwidget")
local TextUtil        = require("modules/data/text_util")
local TextWidget      = require("ui/widget/textwidget")
local TitleBar        = require("ui/widget/titlebar")
local UIManager       = require("ui/uimanager")
local VerticalGroup   = require("ui/widget/verticalgroup")
local VerticalSpan    = require("ui/widget/verticalspan")
local _               = require("gettext")

local parseDate = TextUtil.parseDate

-- Sort articles newest-first by parsed date.  Articles without a parseable
-- date keep their original (fetch) order, placed after all dated articles.
local function sortByDate(articles)
    -- Tag each article with its original index so dateless articles stay stable.
    for i, art in ipairs(articles) do
        art._sort_idx = i
        art._sort_ts  = parseDate(art.date)
    end
    table.sort(articles, function(a, b)
        if a._sort_ts and b._sort_ts then return a._sort_ts > b._sort_ts end
        if a._sort_ts and not b._sort_ts then return true end
        if not a._sort_ts and b._sort_ts then return false end
        return a._sort_idx < b._sort_idx
    end)
    -- Clean up temporary keys
    for _, art in ipairs(articles) do
        art._sort_idx = nil
        art._sort_ts  = nil
    end
end

-- Pull in the card widget and the geometry constants it computed
local ArticleItemModule = require("modules/ui/article_item")
local ArticleItem       = ArticleItemModule.ArticleItem
local ITEM_HEIGHT       = ArticleItemModule.ITEM_HEIGHT
local PAD               = ArticleItemModule.PAD

local Screen = Device.screen

-- ─────────────────────────────────────────────────────────────────────────────
-- QuickRSSUI: fullscreen overlay.
--
-- Structure (top → bottom):
--   TitleBar  ("QuickRSS" + hamburger menu (left) + close button (right))
--   article_list  ← VerticalGroup rebuilt on every page turn
--   list_spacer   ← absorbs leftover pixels so footer stays at screen bottom
--   footer        (prev chevron | "Page N of M" | next chevron)
-- ─────────────────────────────────────────────────────────────────────────────
local QuickRSSUI = InputContainer:extend{
    name           = "quickrss_ui",
    show_page      = 1,
    articles       = {},     -- all articles (unfiltered)
    filtered       = nil,    -- filtered subset, or nil when showing all
    filter_category = nil,   -- name of the active category/folder filter, or nil for all
    filter_feed    = nil,    -- name of the active feed filter, or nil for all
    filter_unread  = false,  -- when true, show only unread articles
    filter_saved   = false,  -- when true, show only saved articles
}

function QuickRSSUI:init()
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()

    -- Hardware buttons: Back closes, page-turn keys navigate pages.
    -- Each key must be its own sequence entry — Key:match() requires ALL
    -- keys in a single sequence to be pressed simultaneously.
    self.key_events = {
        Close    = { { "Back" }, doc = "close QuickRSS" },
        NextPage = { { "RPgFwd" }, { "LPgFwd" }, doc = "next page" },
        PrevPage = { { "RPgBack" }, { "LPgBack" }, doc = "prev page" },
    }

    -- Swipe left/right to flip pages
    self.ges_events.Swipe = {
        GestureRange:new{
            ges   = "swipe",
            range = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() },
        },
    }

    -- ── Title bar ─────────────────────────────────────────────────────────────
    self.title_bar = TitleBar:new{
        width                  = screen_w,
        title                  = Icons.FEEDS .. _(" QuickRSS"),
        with_bottom_line       = true,
        left_icon              = "appbar.menu",
        left_icon_tap_callback = function() self:_openMenu() end,
        close_callback         = function() self:onClose() end,
        show_parent            = self,
    }
    local title_h = self.title_bar:getSize().h

    -- ── Pagination footer ────────────────────────────────────────────────────
    self.filter_button = Button:new{
        text       = Icons.FILTER .. "  " .. _("All Feeds"),
        callback   = function() self:_openFilterDialog() end,
        bordersize = 0,
    }
    self.prev_button = Button:new{
        icon      = "chevron.left",
        callback  = function() self:prevPage() end,
        bordersize = 0,
    }
    self.next_button = Button:new{
        icon      = "chevron.right",
        callback  = function() self:nextPage() end,
        bordersize = 0,
    }
    self.page_label = TextWidget:new{
        text = _("Page – of –"),
        face = Font:getFace("cfont", 16),
    }

    local btn_h = self.prev_button:getSize().h
    local footer_h = btn_h + PAD * 2

    -- Fixed-width center area so the label stays centred regardless of text length.
    local max_label = TextWidget:new{
        text = T(_("Page %1 of %2"), 99, 99),
        face = Font:getFace("cfont", 16),
    }
    local label_area_w = max_label:getSize().w + PAD * 3
    max_label:free()

    self.page_nav = HorizontalGroup:new{
        align = "center",
        self.prev_button,
        CenterContainer:new{
            dimen = Geom:new{ w = label_area_w, h = btn_h },
            self.page_label,
        },
        self.next_button,
    }

    -- Footer: filter button left-aligned, page nav right-aligned.
    local filter_pad = PAD
    local nav_w = self.page_nav:getSize().w
    local filter_w = self.filter_button:getSize().w
    local spacer_w = math.max(0, screen_w - filter_w - nav_w - filter_pad - PAD)
    self.footer_group = HorizontalGroup:new{
        align = "center",
        HorizontalSpan:new{ width = filter_pad },
        self.filter_button,
        HorizontalSpan:new{ width = spacer_w },
        self.page_nav,
    }
    local footer = CenterContainer:new{
        dimen = Geom:new{ w = screen_w, h = footer_h },
        self.footer_group,
    }

    -- ── Article list area ────────────────────────────────────────────────────
    self.list_h         = screen_h - title_h - footer_h
    self.items_per_page = math.max(1, math.floor(self.list_h / ITEM_HEIGHT))
    self.item_width     = screen_w

    -- Spacer height is recalculated on every page turn in _populateItems() so
    -- the footer is always flush with the screen bottom regardless of how many
    -- items appear on the current page (the last page is often a partial page).
    -- Initialise to a full-page height; _populateItems() will correct it.
    self.list_spacer = VerticalSpan:new{ width = 0 }

    -- Populated and cleared by _populateItems() on every page turn
    self.article_list = VerticalGroup:new{ align = "left" }

    -- ── Outer frame: white canvas covering the whole screen ──────────────────
    self.outer_group = VerticalGroup:new{
        align = "left",
        self.title_bar,
        self.article_list,
        self.list_spacer,
        footer,
    }
    self[1] = FrameContainer:new{
        width     = screen_w,
        height    = screen_h,
        padding   = 0,
        margin    = 0,
        bordersize = 0,
        background = require("ffi/blitbuffer").COLOR_WHITE,
        self.outer_group,
    }

    -- Load from cache immediately (non-blocking).  If the cache is empty the
    -- user will see a prompt to tap the refresh button.
    self:_loadFromCache()
end

-- Load articles from the on-disk cache and display them immediately.
-- Shows a prompt if the cache is empty.
function QuickRSSUI:_loadFromCache()
    local max_age = Config.getArticleSettings().max_cache_age_days
    local articles = Cache.loadArticles(max_age)
    if #articles == 0 then
        self:_showStatus(_("No articles yet.\nOpen the menu to fetch."))
    else
        sortByDate(articles)
        self.articles = articles
        self:_applyFilter()
    end
end

-- Fetch all configured feeds, save to cache, and repopulate the list.
function QuickRSSUI:_fetch()
    if self._fetching then return end
    self._fetching = true

    self:_showStatus(_("Loading…"))
    UIManager:forceRePaint()

    local art_settings = Config.getArticleSettings()
    local dns_active = art_settings.custom_dns
    if dns_active then
        require("modules/lib/dns").install()
    end

    local function cleanupDns()
        if dns_active then
            require("modules/lib/dns").uninstall()
            dns_active = false
        end
    end

    -- Load full cache (0 = ignore age) so we preserve saved articles, read state,
    -- fetched_at timestamps, full-text markers, and localized HTML across fetches.
    local old_articles = Cache.loadArticles(0)
    local cached_by_link = {}
    local cached_by_id = {}
    local old_saved_list = {}
    for _, art in ipairs(old_articles) do
        if art.link and art.link ~= "" then
            cached_by_link[art.link] = art
        end
        if art.inoreader_id and art.inoreader_id ~= "" then
            cached_by_id[art.inoreader_id] = art
        end
        if art.saved then
            table.insert(old_saved_list, art)
        end
    end
    local feed_meta = Cache.loadFeedMeta()
    local failed_urls = Cache.loadFailedImages()

    local function on_fetch_success(articles, errors, stats)
        local AR = require("modules/data/images")
        local img_settings = Config.getArticleSettings()
        stats = stats or {}
        local is_ino = stats.ino_mode == true

        -- Carry over existing thumbnail paths (and OPML state for safety).
        -- In Inoreader mode, read/saved flags come from Inoreader + unpushed queue overlay.
        for _, art in ipairs(articles) do
            local cached = (art.inoreader_id and art.inoreader_id ~= "" and cached_by_id[art.inoreader_id])
                or ((art.link and art.link ~= "") and cached_by_link[art.link])
            if cached then
                if cached.image_path
                and AR.isSupportedImagePath(cached.image_path)
                and lfs.attributes(cached.image_path, "mode") == "file" then
                    art.image_path = cached.image_path
                end
                if not is_ino then
                    if cached.read  then art.read  = true end
                    if cached.saved then art.saved = true end
                    if cached.fetched_at then art.fetched_at = cached.fetched_at end
                end
            end
        end

        if not is_ino then
            -- Also preserve any read/saved flags mutated in-memory during this session
            local mem_read, mem_saved = {}, {}
            for _, art in ipairs(self.articles) do
                if art.link and art.link ~= "" then
                    if art.read  then mem_read[art.link]  = true end
                    if art.saved then mem_saved[art.link] = true end
                end
            end
            for _, art in ipairs(articles) do
                if art.link and art.link ~= "" then
                    if mem_read[art.link]  then art.read  = true end
                    if mem_saved[art.link] then art.saved = true end
                end
            end

            -- Re-attach saved articles that aged out of their RSS feeds so they
            -- survive refreshes (and keep their cached images alive!).
            local present_links = {}
            for _, art in ipairs(articles) do
                if art.link and art.link ~= "" then
                    present_links[art.link] = true
                end
            end
            for _, s_art in ipairs(old_saved_list) do
                if s_art.link and s_art.link ~= "" and not present_links[s_art.link] then
                    table.insert(articles, s_art)
                    present_links[s_art.link] = true
                end
            end

            -- Filter out dismissed articles (saved articles are always kept).
            local dismissed = Cache.loadDismissed()
            if next(dismissed) then
                local kept = {}
                for _, art in ipairs(articles) do
                    if art.saved or not (art.link and dismissed[art.link]) then
                        table.insert(kept, art)
                    end
                end
                articles = kept
            end
        end

        collectgarbage("collect")

        local img_ok, img_failed, img_skipped = 0, 0, 0

        if img_settings.thumbnails_enabled then
            local thumb_todo = {}
            for _, art in ipairs(articles) do
                if art.image_url and not art.image_path then
                    table.insert(thumb_todo, art)
                end
            end
            if #thumb_todo > 0 then
                local thumb_msg = _("Downloading thumbnails… (%1/%2)\n%3")
                for j, art in ipairs(thumb_todo) do
                    if not self._closed then
                        self:_showStatus(T(thumb_msg, j, #thumb_todo,
                            TextUtil.truncUtf8(art.title or "", 36)))
                        UIManager:forceRePaint()
                    end
                    local fname, reason = AR.downloadImage(art.image_url, {
                        failed_urls = failed_urls,
                        base_url    = art.link,
                    })
                    if fname then
                        art.image_path = AR.IMAGE_DIR .. "/" .. fname
                        if reason ~= "cache_hit" then img_ok = img_ok + 1 end
                    elseif reason == "skipped_failed" then
                        img_skipped = img_skipped + 1
                    else
                        img_failed = img_failed + 1
                    end
                end
            end
        else
            for _, art in ipairs(articles) do
                art.image_path = nil
            end
        end

        collectgarbage("collect")

        if img_settings.article_images_enabled then
            local img_arts = {}
            for _, art in ipairs(articles) do
                if art.content
                and art.content:find("<[Ii][Mm][Gg]")
                and (art.content:find('src%s*=%s*["\']https?://')
                  or art.content:find('src%s*=%s*["\']//')) then
                    table.insert(img_arts, art)
                end
            end
            if #img_arts > 0 then
                local img_msg = _("Caching inline images… (%1/%2)\n%3")
                for j, art in ipairs(img_arts) do
                    if not self._closed then
                        self:_showStatus(T(img_msg, j, #img_arts,
                            TextUtil.truncUtf8(art.title or "", 36)))
                        UIManager:forceRePaint()
                    end
                    local localized, lstats = AR.localizeImages(
                        AR.constrainImages(art.content),
                        { failed_urls = failed_urls, base_url = art.link }
                    )
                    art.content = localized
                    if lstats then
                        img_ok      = img_ok + (lstats.ok or 0)
                        img_failed  = img_failed + (lstats.failed or 0)
                        img_skipped = img_skipped + (lstats.skipped or 0)
                    end
                end
            end
        end

        sortByDate(articles)
        if not is_ino then
            Cache.saveFeedMeta(feed_meta)
        end
        Cache.saveFailedImages(failed_urls)
        Cache.cleanOrphanedImages(articles)
        Cache.saveArticles(articles)

        cleanupDns()
        self._fetching = false

        if self._closed then return end

        if #articles == 0 then
            self:_showStatus(is_ino
                and _("No unread or starred articles\non Inoreader.")
                or  _("No articles found.\nCheck your feeds."))
        else
            self.articles = articles
            self:_applyFilter()

            local summary_parts = {}
            if is_ino then
                if (stats.ino_pushed or 0) > 0 then
                    table.insert(summary_parts, T(_("%1 synced up"), stats.ino_pushed))
                end
                table.insert(summary_parts, T(_("%1 pulled"), stats.ino_pulled or #articles))
                if stats.quota then
                    if stats.quota.zone1_usage and stats.quota.zone1_limit then
                        table.insert(summary_parts, "Z1 " .. stats.quota.zone1_usage .. "/" .. stats.quota.zone1_limit)
                    end
                    if stats.quota.zone2_usage and stats.quota.zone2_limit then
                        table.insert(summary_parts, "Z2 " .. stats.quota.zone2_usage .. "/" .. stats.quota.zone2_limit)
                    end
                end
            else
                if (stats.feeds_304 or 0) > 0 then
                    table.insert(summary_parts, T(_("%1 unchanged"), stats.feeds_304))
                end
                if (stats.ft_ok or 0) + (stats.ft_direct or 0) > 0 then
                    table.insert(summary_parts, T(_("%1 full-text"), (stats.ft_ok or 0) + (stats.ft_direct or 0)))
                end
                if (stats.ft_failed or 0) > 0 then
                    table.insert(summary_parts, T(_("%1 full-text failed"), stats.ft_failed))
                end
            end
            if img_failed > 0 then
                table.insert(summary_parts, T(_("%1 images failed"), img_failed))
            end
            if errors and #errors > 0 then
                table.insert(summary_parts, is_ino
                    and T(_("%1 sync warning(s)"), #errors)
                    or  T(_("%1 feed(s) failed"), #errors))
            end
            if #summary_parts > 0 then
                local Notification = require("ui/widget/notification")
                UIManager:show(Notification:new{
                    text = table.concat(summary_parts, " · "),
                })
            end
        end
    end

    local function on_fetch_error(err)
        cleanupDns()
        self._fetching = false
        if not self._closed then
            self:_showStatus(T(
                art_settings.backend == "inoreader"
                    and _("Could not sync Inoreader:\n%1")
                    or  _("Could not load feeds:\n%1"),
                err
            ))
        end
    end

    local function on_status(msg)
        if not self._closed then
            self:_showStatus(msg)
            UIManager:forceRePaint()
        end
    end

    if art_settings.backend == "inoreader" then
        local Inoreader = require("modules/data/inoreader")
        Inoreader.sync(cached_by_link, cached_by_id, on_fetch_success, on_fetch_error, on_status)
        return
    end

    local feeds = Config.getFeeds()
    Parser.fetchAll(
        feeds,
        on_fetch_success,
        on_fetch_error,
        function(name, i, total)
            if not self._closed then
                self:_showStatus(T(_("Fetching %1…\n(%2 of %3)"), name, i, total))
                UIManager:forceRePaint()
            end
        end,
        on_status,
        cached_by_link,
        {
            feed_meta       = feed_meta,
            cached_articles = old_articles,
        }
    )
end

-- Show a centred status message (used for "Loading…" and error states).
-- Also disables the footer buttons since there are no pages to navigate.
function QuickRSSUI:_showStatus(message)
    self.article_list:clear()
    self.article_list:resetLayout()

    -- Use the full list area height so the placeholder is centred in the
    -- available space and the footer remains at the bottom of the screen.
    self.list_spacer.width = 0
    table.insert(self.article_list, CenterContainer:new{
        dimen = Geom:new{
            w = self.item_width,
            h = self.list_h,
        },
        TextBoxWidget:new{
            text      = message,
            face      = Font:getFace("cfont", 18),
            width     = self.item_width - Size.padding.large * 2,
            alignment = "center",
        },
    })

    self.page_label:setText("–")
    self.footer_group:resetLayout()
    self.prev_button:enableDisable(false)
    self.next_button:enableDisable(false)

    self.outer_group:resetLayout()

    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
end

-- Show the hamburger dropdown menu.
function QuickRSSUI:_openMenu()
    local is_ino = Config.getArticleSettings().backend == "inoreader"
    local dialog
    dialog = ButtonDialog:new{
        buttons = {
            -- Primary action: full-width fetch button
            {{ text = Icons.FETCH .. "  " .. (is_ino and _("Sync Inoreader") or _("Fetch Articles")), callback = function()
                UIManager:close(dialog)
                local ConfirmBox = require("ui/widget/confirmbox")
                UIManager:show(ConfirmBox:new{
                    text = is_ino
                        and _("Sync reading status, unread, and starred articles with Inoreader?")
                        or  _("Fetch articles from all feeds?\nThis may take a moment."),
                    ok_text = is_ino and _("Sync") or _("Fetch"),
                    ok_callback = function()
                        -- Defer to next tick so the ConfirmBox visually
                        -- closes before the blocking fetch begins.
                        UIManager:nextTick(function() self:_fetch() end)
                    end,
                })
            end }},
            -- Config actions: two buttons side by side
            {
                { text = Icons.FEEDS    .. "  " .. _("Feeds"),    callback = function()
                    UIManager:close(dialog)
                    self:_openFeedList()
                end },
                { text = Icons.SETTINGS .. "  " .. _("Settings"), callback = function()
                    UIManager:close(dialog)
                    self:_openSettings()
                end },
            },
            -- Destructive actions side by side
            {
                { text = Icons.CLEAR .. "  " .. _("Delete Read"), callback = function()
                    UIManager:close(dialog)
                    self:_clearReadArticles()
                end },
                { text = Icons.CLEAR .. "  " .. _("Delete Saved"), callback = function()
                    UIManager:close(dialog)
                    self:_deleteSavedArticles()
                end },
            },
            {{ text = Icons.CLEAR .. "  " .. _("Delete All Cache"), callback = function()
                UIManager:close(dialog)
                self:_clearCache()
            end }},
            {{ text = Icons.INFO .. "  " .. _("About"), callback = function()
                UIManager:close(dialog)
                self:_openAbout()
            end }},
        },
    }
    UIManager:show(dialog)
end

-- Ask for confirmation, then wipe the article cache and images.
function QuickRSSUI:_clearCache()
    local ConfirmBox = require("ui/widget/confirmbox")
    local msg = _("Clear all cached articles and images?")
    if Config.getArticleSettings().backend == "inoreader" then
        local qcount = require("modules/data/inoreader_queue").count()
        if qcount > 0 then
            msg = msg .. "\n" .. T(_("(%1 pending Inoreader action(s) will be kept.)"), qcount)
        end
    end
    UIManager:show(ConfirmBox:new{
        text = msg,
        ok_text = _("Clear"),
        ok_callback = function()
            local saved = Cache.clearCache()
            self.articles        = saved
            self.filtered        = nil
            self.filter_category = nil
            self.filter_feed     = nil
            self.filter_unread   = false
            self.filter_saved    = false
            self.show_page       = 1
            self:_updateFilterButton()
            if #saved > 0 then
                self:_applyFilter()
            else
                self:_showStatus(_("Cache cleared.\nOpen the menu to fetch."))
            end
        end,
    })
end

-- Remove all read articles from the cache and remember their links so
-- they don't reappear on future fetches (OPML) or queue them read (Inoreader).
function QuickRSSUI:_clearReadArticles()
    local read_count = 0
    for _, art in ipairs(self.articles) do
        if art.read and not art.saved then read_count = read_count + 1 end
    end
    if read_count == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No read articles to clear."),
        })
        return
    end

    local is_ino = Config.getArticleSettings().backend == "inoreader"
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = is_ino
            and T(_("Clear %1 read article(s)?\nThey will be marked read on Inoreader on next sync."), read_count)
            or  T(_("Clear %1 read article(s)?\nThey won't reappear on future fetches."), read_count),
        ok_text = _("Clear"),
        ok_callback = function()
            local InoQueue = require("modules/data/inoreader_queue")
            local dismissed = (not is_ino) and Cache.loadDismissed() or nil
            local kept = {}
            for _, art in ipairs(self.articles) do
                if art.read and not art.saved then
                    if art.inoreader_id then
                        InoQueue.enqueueRead(art.inoreader_id, true)
                    end
                    if not is_ino and art.link then
                        dismissed[art.link] = true
                    end
                else
                    table.insert(kept, art)
                end
            end
            if not is_ino then
                Cache.saveDismissed(dismissed)
            end
            self.articles = kept
            Cache.saveArticles(self.articles)
            Cache.cleanOrphanedImages(self.articles)
            self:_applyFilter()
        end,
    })
end

-- Remove all saved articles from the cache.
function QuickRSSUI:_deleteSavedArticles()
    local saved_count = 0
    for _, art in ipairs(self.articles) do
        if art.saved then saved_count = saved_count + 1 end
    end
    if saved_count == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No saved articles to delete."),
        })
        return
    end

    local is_ino = Config.getArticleSettings().backend == "inoreader"
    local ConfirmBox = require("ui/widget/confirmbox")
    UIManager:show(ConfirmBox:new{
        text = is_ino
            and T(_("Delete %1 saved article(s)?\nThey will be unstarred on Inoreader on next sync."), saved_count)
            or  T(_("Delete %1 saved article(s)?"), saved_count),
        ok_text = _("Delete"),
        ok_callback = function()
            local InoQueue = require("modules/data/inoreader_queue")
            local kept = {}
            for _, art in ipairs(self.articles) do
                if not art.saved then
                    table.insert(kept, art)
                elseif art.inoreader_id then
                    InoQueue.enqueueStar(art.inoreader_id, false)
                end
            end
            self.articles = kept
            Cache.saveArticles(self.articles)
            Cache.cleanOrphanedImages(self.articles)
            self.filter_saved = false
            self:_updateFilterButton()
            self:_applyFilter()
        end,
    })
end

-- Open the settings popup.  When it closes, re-render the feed list so
-- toggling images takes effect immediately without a re-fetch.
function QuickRSSUI:_openSettings()
    local SettingsUI = require("modules/ui/settings")
    UIManager:show(SettingsUI:new{
        on_close = function()
            if #self.articles > 0 then
                self:_populateItems()
            end
        end,
    })
end

-- Open the feed management popup.
function QuickRSSUI:_openFeedList()
    local FeedListUI = require("modules/ui/feed_list")
    UIManager:show(FeedListUI:new{
        reload_callback = function() self:_loadFromCache() end,
    })
end

-- Show a brief about dialog.
function QuickRSSUI:_openAbout()
    local ok, meta = pcall(require, "_meta")
    local version = (ok and meta and meta.version) or "0.2.1"
    UIManager:show(InfoMessage:new{
        text = "QuickRSS v" .. version .. "\n"
            .. "by qewer33\n\n"
            .. "A fast, standalone RSS reader for KOReader.\n\n"
            .. "Feeds are stored in quickrss/feeds.opml in your KOReader "
            .. "data directory. Edit or replace it on "
            .. "your computer to manage subscriptions, or import a file "
            .. "exported from another RSS reader.",
    })
end

local function hasCategory(art, cat)
    if not cat then return true end
    if art.category == cat then return true end
    if type(art.categories) == "table" then
        for _, c in ipairs(art.categories) do
            if c == cat then return true end
        end
    end
    return false
end

-- Apply the current category + feed + unread + saved filters and rebuild the displayed list.
function QuickRSSUI:_applyFilter(keep_page)
    local list = self.articles
    if self.filter_category then
        local by_cat = {}
        for _, art in ipairs(list) do
            if hasCategory(art, self.filter_category) then
                table.insert(by_cat, art)
            end
        end
        list = by_cat
    end
    if self.filter_feed then
        local by_feed = {}
        for _, art in ipairs(list) do
            if art.source == self.filter_feed then
                table.insert(by_feed, art)
            end
        end
        list = by_feed
    end
    if self.filter_unread then
        local unread = {}
        for _, art in ipairs(list) do
            if not art.read then
                table.insert(unread, art)
            end
        end
        list = unread
    end
    if self.filter_saved then
        local saved = {}
        for _, art in ipairs(list) do
            if art.saved then
                table.insert(saved, art)
            end
        end
        list = saved
    end
    self.filtered = (list ~= self.articles) and list or nil
    if not keep_page then
        self.show_page = 1
    end
    self:_populateItems()
end

-- Open a dialog to pick category/folder filter, feed filter, and unread/saved toggles.
function QuickRSSUI:_openFilterDialog()
    -- Collect unique categories and feed names from articles
    local seen_cats, categories = {}, {}
    local seen_feeds, feed_names = {}, {}
    for _, art in ipairs(self.articles) do
        if type(art.categories) == "table" and #art.categories > 0 then
            for _, c in ipairs(art.categories) do
                if c and c ~= "" and not seen_cats[c] then
                    seen_cats[c] = true
                    table.insert(categories, c)
                end
            end
        elseif art.category and art.category ~= "" and not seen_cats[art.category] then
            seen_cats[art.category] = true
            table.insert(categories, art.category)
        end
        if art.source and not seen_feeds[art.source] then
            if not self.filter_category or hasCategory(art, self.filter_category) then
                seen_feeds[art.source] = true
                table.insert(feed_names, art.source)
            end
        end
    end
    table.sort(categories)
    table.sort(feed_names)

    local check = "\u{f00c}  "  -- NerdFont check mark prefix
    local dialog
    local buttons = {
        -- Unread toggle
        {{ text = Icons.BOOK .. "  " .. (self.filter_unread
                and _("Showing Unread Only")
                or  _("Show Unread Only")),
           callback = function()
               UIManager:close(dialog)
               self.filter_unread = not self.filter_unread
               self:_updateFilterButton()
               self:_applyFilter()
           end
        }},
        -- Saved toggle
        {{ text = Icons.SAVE .. "  " .. (self.filter_saved
                and _("Showing Saved Only")
                or  _("Show Saved Only")),
           callback = function()
               UIManager:close(dialog)
               self.filter_saved = not self.filter_saved
               self:_updateFilterButton()
               self:_applyFilter()
           end
        }},
    }

    if #categories > 0 then
        table.insert(buttons, {
            { text = (self.filter_category == nil and check or "") .. _("All Categories"),
              callback = function()
                  UIManager:close(dialog)
                  self.filter_category = nil
                  self.filter_feed = nil
                  self:_updateFilterButton()
                  self:_applyFilter()
              end
            }
        })
        for _, cat in ipairs(categories) do
            table.insert(buttons, {
                { text = (self.filter_category == cat and check or "") .. cat,
                  callback = function()
                      UIManager:close(dialog)
                      self.filter_category = cat
                      self.filter_feed = nil
                      self:_updateFilterButton()
                      self:_applyFilter()
                  end
                }
            })
        end
    end

    -- All Feeds
    table.insert(buttons, {
        { text = (self.filter_feed == nil and check or "") .. _("All Feeds"),
          callback = function()
              UIManager:close(dialog)
              self.filter_feed = nil
              self:_updateFilterButton()
              self:_applyFilter()
          end
        }
    })
    for _, name in ipairs(feed_names) do
        table.insert(buttons, {
            { text = (self.filter_feed == name and check or "") .. name,
              callback = function()
                  UIManager:close(dialog)
                  self.filter_feed = name
                  self:_updateFilterButton()
                  self:_applyFilter()
              end
            }
        })
    end

    dialog = ButtonDialog:new{
        title = _("Filter Articles"),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

-- Update the filter button text to reflect current category + feed + unread/saved state.
function QuickRSSUI:_updateFilterButton()
    local label = Icons.FILTER .. "  "
    if self.filter_feed then
        label = label .. TextUtil.truncUtf8(self.filter_feed, 24)
    elseif self.filter_category then
        label = label .. TextUtil.truncUtf8(self.filter_category, 24)
    else
        label = label .. _("All Feeds")
    end
    local filters = {}
    if self.filter_unread then table.insert(filters, _("Unread")) end
    if self.filter_saved  then table.insert(filters, _("Saved"))  end
    if #filters > 0 then
        label = label .. " (" .. table.concat(filters, ", ") .. ")"
    end
    self.filter_button:setText(label)
    self:_rebuildFooter()
end

-- Rebuild footer layout after filter button text changes.
function QuickRSSUI:_rebuildFooter()
    local screen_w = Screen:getWidth()
    local filter_pad = PAD
    local nav_w = self.page_nav:getSize().w
    local filter_w = self.filter_button:getSize().w
    local spacer_w = math.max(0, screen_w - filter_w - nav_w - filter_pad - PAD)

    self.footer_group:clear()
    self.footer_group:resetLayout()
    table.insert(self.footer_group, HorizontalSpan:new{ width = filter_pad })
    table.insert(self.footer_group, self.filter_button)
    table.insert(self.footer_group, HorizontalSpan:new{ width = spacer_w })
    table.insert(self.footer_group, self.page_nav)
end

-- Long-press context menu for a single article.
function QuickRSSUI:_showArticleMenu(article)
    local ArticleMenu = require("modules/ui/article_menu")
    ArticleMenu.show(article, self.articles, function()
        self:_applyFilter(true)
    end)
end

-- Rebuild article_list for the current page and request a display refresh.
function QuickRSSUI:_populateItems()
    local articles = self.filtered or self.articles
    local total    = #articles

    self.pages     = math.max(1, math.ceil(total / self.items_per_page))
    self.show_page = math.min(self.show_page, self.pages)

    -- Clear stale widgets and invalidate the cached layout size
    self.article_list:clear()
    self.article_list:resetLayout()

    local start_idx   = (self.show_page - 1) * self.items_per_page + 1
    local end_idx     = math.min(start_idx + self.items_per_page - 1, total)
    local page_count  = end_idx - start_idx + 1
    local sep_h       = Size.line.thin
    local content_h   = page_count * ITEM_HEIGHT
                      + math.max(0, page_count - 1) * sep_h
    local remaining   = math.max(0, self.list_h - content_h)
    local gap_count   = math.max(1, page_count - 1)
    local gap         = (page_count > 1) and math.floor(remaining / gap_count) or 0
    local extra_px    = (page_count > 1) and (remaining - gap * gap_count) or remaining
    self.list_spacer.width = extra_px

    local art_settings = require("modules/data/config").getArticleSettings()
    for i = start_idx, end_idx do
        local item = ArticleItem:new{
            width        = self.item_width,
            height       = ITEM_HEIGHT,
            article      = articles[i],
            art_settings = art_settings,
            -- Tap opens the article in the HTML reader.
            callback = function(article)
                local marked_read = false
                if not article.read then
                    article.read = true
                    marked_read = true
                    if article.inoreader_id then
                        require("modules/data/inoreader_queue").enqueueRead(article.inoreader_id, true)
                    end
                    Cache.saveArticles(self.articles)
                end
                local InfoMessage = require("ui/widget/infomessage")
                local msg = InfoMessage:new{
                    text = _("Opening ") .. (article.title or ""),
                    timeout = 30,
                }
                UIManager:show(msg)
                UIManager:nextTick(function()
                    local ArticleReader = require("modules/ui/article_reader")
                    local ok, reader = pcall(function()
                        return ArticleReader:new{
                            article       = article,
                            articles      = articles,
                            all_articles  = self.articles,
                            article_index = i,
                            on_close      = function()
                                Cache.saveArticles(self.articles)
                                if self.filter_unread or marked_read then
                                    self:_applyFilter(true)
                                else
                                    self:_populateItems()
                                end
                            end,
                        }
                    end)
                    UIManager:close(msg)
                    if ok and reader then
                        UIManager:show(reader)
                    else
                        UIManager:show(InfoMessage:new{
                            text = _("Could not open article."),
                        })
                    end
                end)
            end,
            hold_callback = function(article)
                self:_showArticleMenu(article)
            end,
        }
        table.insert(self.article_list, item)

        -- Dynamic-height separator between rows (omitted after the last item)
        if i < end_idx then
            local pad_top    = math.floor(gap / 2)
            local pad_bottom = gap - pad_top
            if pad_top > 0 then
                table.insert(self.article_list, VerticalSpan:new{ width = pad_top })
            end
            table.insert(self.article_list, LineWidget:new{
                background = require("ffi/blitbuffer").COLOR_LIGHT_GRAY,
                dimen      = Geom:new{ w = self.item_width, h = sep_h },
                style      = "solid",
            })
            if pad_bottom > 0 then
                table.insert(self.article_list, VerticalSpan:new{ width = pad_bottom })
            end
        end
    end

    -- Update footer controls
    self.page_label:setText(T(_("Page %1 of %2"), self.show_page, self.pages))
    self.footer_group:resetLayout()
    self.prev_button:enableDisable(self.show_page > 1)
    self.next_button:enableDisable(self.show_page < self.pages)

    self.outer_group:resetLayout()

    -- Full e-ink flash every 3 page turns to clear ghosting; fast partial
    -- update ("ui") on the others for snappy navigation.
    self._page_turn_count = (self._page_turn_count or 0) + 1
    local refresh_mode = (self._page_turn_count % 3 == 0) and "full" or "ui"
    UIManager:setDirty(self, function()
        return refresh_mode, self.dimen
    end)
end

function QuickRSSUI:nextPage()
    if self.show_page < self.pages then
        self.show_page = self.show_page + 1
        self:_populateItems()
    end
end

function QuickRSSUI:prevPage()
    if self.show_page > 1 then
        self.show_page = self.show_page - 1
        self:_populateItems()
    end
end

function QuickRSSUI:onSwipe(_, ges_ev)
    if ges_ev.direction == "west" then
        self:nextPage()
        return true
    elseif ges_ev.direction == "east" then
        self:prevPage()
        return true
    elseif ges_ev.direction == "northeast"
        or ges_ev.direction == "northwest"
        or ges_ev.direction == "southeast"
        or ges_ev.direction == "southwest" then
        UIManager:setDirty(nil, "full", nil, true)
        return false
    end
end

function QuickRSSUI:onNextPage()
    self:nextPage()
    return true
end

function QuickRSSUI:onPrevPage()
    self:prevPage()
    return true
end

function QuickRSSUI:onClose()
    self._closed = true
    UIManager:close(self)
end

return QuickRSSUI
