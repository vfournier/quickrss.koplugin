-- QuickRSS: Shared article context menu
-- Shows article info (title, source, date, link) and action buttons.
-- Used by both feed_view (long-press on card) and article_reader (tap title).
--
-- Usage:
--   ArticleMenu.show(article, articles, on_change)
--     article   – the article table
--     articles  – full articles list (for saving/deleting)
--     on_change – callback after any modification (toggle read, delete)

local ButtonDialog   = require("ui/widget/buttondialog")
local Cache          = require("modules/data/cache")
local Config         = require("modules/data/config")
local ConfirmBox     = require("ui/widget/confirmbox")
local Device         = require("device")
local Font           = require("ui/font")
local Icons          = require("modules/ui/icons")
local InfoMessage    = require("ui/widget/infomessage")
local Notification   = require("ui/widget/notification")
local Parser         = require("modules/data/parser")
local QRMessage      = require("ui/widget/qrmessage")
local TextBoxWidget  = require("ui/widget/textboxwidget")
local TextUtil       = require("modules/data/text_util")
local UIManager      = require("ui/uimanager")
local VerticalGroup  = require("ui/widget/verticalgroup")
local VerticalSpan   = require("ui/widget/verticalspan")
local _              = require("gettext")

local Screen = Device.screen

local ArticleMenu = {}

function ArticleMenu.show(article, articles, on_change, opts)
    opts = opts or {}
    local meta_parts = {}
    if article.source and article.source ~= "" then
        table.insert(meta_parts, article.source)
    end
    local fmt_date = TextUtil.formatDate(article.date)
    if fmt_date then
        table.insert(meta_parts, fmt_date)
    end

    local function doDelete()
        if articles then
            for i = #articles, 1, -1 do
                if articles[i] == article then
                    table.remove(articles, i)
                    break
                end
            end
            if not article.saved and article.link and article.link ~= "" then
                local dismissed = Cache.loadDismissed()
                dismissed[article.link] = true
                Cache.saveDismissed(dismissed)
            end
            Cache.saveArticles(articles)
            Cache.cleanOrphanedImages(articles)
        end
        if on_change then on_change() end
    end

    local art_settings = Config.getArticleSettings()
    local function enqueueIfInoreader(fn_name, value)
        if article.inoreader_id then
            local InoQueue = require("modules/data/inoreader_queue")
            InoQueue[fn_name](article.inoreader_id, value)
        end
    end

    local buttons = {
        {{ text = Icons.SAVE .. "  " .. (article.saved and _("Unsave Article") or _("Save Article")), callback = function()
            UIManager:close(dialog)
            article.saved = not article.saved
            enqueueIfInoreader("enqueueStar", article.saved)
            if articles then Cache.saveArticles(articles) end
            if on_change then on_change() end
        end }},
    }

    if art_settings.fulltext_mode ~= "off"
    and article.link and article.link:match("^https?://") then
        local already_ft = (article.fulltext_source == "direct" or article.fulltext_source == "fivefilters")
        table.insert(buttons, {{ text = Icons.FETCH .. "  " .. (already_ft and _("Re-fetch Full Text") or _("Fetch Full Text")), callback = function()
            UIManager:close(dialog)
            if opts.on_fetch_fulltext then
                opts.on_fetch_fulltext()
                return
            end
            local msg = InfoMessage:new{
                text = _("Fetching full article…"),
                timeout = 30,
            }
            UIManager:show(msg)
            UIManager:nextTick(function()
                Parser.fetchArticleFullText(article,
                    function()
                        if articles then Cache.saveArticles(articles) end
                        UIManager:close(msg)
                        UIManager:show(Notification:new{
                            text = _("Full article fetched"),
                        })
                        if on_change then on_change() end
                    end,
                    function()
                        UIManager:close(msg)
                        UIManager:show(Notification:new{
                            text = _("Could not fetch full article"),
                        })
                    end
                )
            end)
        end }})
    end

    table.insert(buttons, {{ text = Icons.COPY .. "  " .. _("Copy Link"), callback = function()
        UIManager:close(dialog)
        if article.link and article.link ~= "" then
            if Device:hasClipboard() then
                Device.input.setClipboardText(article.link)
                UIManager:show(Notification:new{
                    text = _("Link copied to clipboard"),
                })
            else
                UIManager:show(Notification:new{
                    text = _("Clipboard not available on this device"),
                })
            end
        end
    end }})
    table.insert(buttons, {{ text = Icons.QRCODE .. "  " .. _("Show QR Code"), callback = function()
        UIManager:close(dialog)
        if article.link and article.link ~= "" then
            UIManager:show(QRMessage:new{
                text   = article.link,
                width  = Screen:getWidth(),
                height = Screen:getHeight(),
            })
        end
    end }})
    table.insert(buttons, {{ text = Icons.BOOK .. "  " .. (article.read and _("Mark as Unread") or _("Mark as Read")), callback = function()
        UIManager:close(dialog)
        article.read = not article.read
        enqueueIfInoreader("enqueueRead", article.read)
        if articles then Cache.saveArticles(articles) end
        if on_change then on_change() end
    end }})

    if articles then
        table.insert(buttons, {{ text = Icons.CLEAR .. "  " .. _("Delete From Cache"), callback = function()
            UIManager:close(dialog)
            if article.saved then
                UIManager:show(ConfirmBox:new{
                    text = _("Delete this saved article from cache?"),
                    ok_text = _("Delete"),
                    ok_callback = doDelete,
                })
            else
                doDelete()
            end
        end }})
    end

    local dialog
    dialog = ButtonDialog:new{
        title = article.title,
        use_info_style = false,
        buttons = buttons,
    }
    local extra = VerticalGroup:new{ align = "left" }
    if #meta_parts > 0 then
        table.insert(extra, TextBoxWidget:new{
            text      = table.concat(meta_parts, " · "),
            face      = Font:getFace("cfont", 14),
            width     = dialog.title_group_width,
            alignment = "left",
        })
    end
    if article.link and article.link ~= "" then
        if #meta_parts > 0 then
            table.insert(extra, VerticalSpan:new{ width = Screen:scaleBySize(8) })
        end
        table.insert(extra, TextBoxWidget:new{
            text      = article.link,
            face      = Font:getFace("cfont", 12),
            width     = dialog.title_group_width,
            alignment = "left",
        })
    end
    if #extra > 0 then
        dialog:addWidget(extra)
    end
    UIManager:show(dialog)
end

return ArticleMenu
