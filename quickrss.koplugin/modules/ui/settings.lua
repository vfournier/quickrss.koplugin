-- QuickRSS: Settings UI
-- Centered scrollable popup for configuring source backend (OPML / Inoreader),
-- article limits, images, full-text extraction, and custom DNS.

local Blitbuffer          = require("ffi/blitbuffer")
local CenterContainer     = require("ui/widget/container/centercontainer")
local Config              = require("modules/data/config")
local Icons               = require("modules/ui/icons")
local Device              = require("device")
local FrameContainer      = require("ui/widget/container/framecontainer")
local Geom                = require("ui/geometry")
local InputContainer      = require("ui/widget/container/inputcontainer")
local InputDialog         = require("ui/widget/inputdialog")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local Size                = require("ui/size")
local SpinWidget          = require("ui/widget/spinwidget")
local SR                  = require("modules/ui/settings_row")
local TextWidget          = require("ui/widget/textwidget")
local TitleBar            = require("ui/widget/titlebar")
local UIManager           = require("ui/uimanager")
local VerticalGroup       = require("ui/widget/verticalgroup")
local T                   = require("ffi/util").template
local _                   = require("gettext")

local Screen = Device.screen

local DEFAULT_FT_URL = Config.DEFAULT_FT_URL
local PAD            = SR.PAD
local ROW_H          = SR.ROW_H
local VALUE_FACE     = SR.VALUE_FACE

local SettingsUI = InputContainer:extend{
    name     = "quickrss_settings",
    on_close = nil,
}

local function ageText(days)
    if days == 0 then return _("Never") end
    return T(_("%1 d"), days)
end

local function backendLabel(backend)
    return (backend == "inoreader") and _("Inoreader") or _("OPML")
end

local function ftModeLabel(mode)
    if mode == "auto" then return _("Auto") end
    if mode == "off"  then return _("Off")  end
    return _("On demand")
end

local function ftUrlLabel(u)
    if not u or u == "" or u == DEFAULT_FT_URL
    or u:find("ftr.fivefilters.net/makefulltextfeed.php", 1, true) then
        return _("Built-in")
    end
    return _("Custom")
end

function SettingsUI:init()
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()

    self.key_events = {
        Close = { { "Back" }, doc = "close settings" },
    }

    self.s = Config.getArticleSettings()

    local popup_w = math.floor(screen_w * 0.9)
    local inner_w = popup_w - PAD * 2

    local title_bar = TitleBar:new{
        width            = popup_w,
        title            = Icons.SETTINGS .. "  " .. _("Settings"),
        with_bottom_line = true,
        close_callback   = function() self:onClose() end,
        show_parent      = self,
    }
    local title_bar_h = title_bar:getSize().h

    local function makeRow(label, val_widget, on_tap)
        return SR.makeRow(inner_w, label, val_widget, on_tap)
    end

    self.backend_val = TextWidget:new{
        text = backendLabel(self.s.backend),
        face = VALUE_FACE,
    }
    local row_backend = makeRow(_("Feed source"), self.backend_val,
                                function() self:_toggleBackend() end)

    self.ino_max_val = TextWidget:new{
        text = tostring(self.s.inoreader_max_items or 100),
        face = VALUE_FACE,
    }
    local row_ino_max = makeRow(_("Inoreader max unread"), self.ino_max_val,
                                function() self:_openInoMaxSpin() end)

    self.items_val = TextWidget:new{
        text = tostring(self.s.items_per_feed),
        face = VALUE_FACE,
    }
    local row1 = makeRow(_("Articles per feed"), self.items_val,
                         function() self:_openItemsSpin() end)

    self.age_val = TextWidget:new{
        text = ageText(self.s.max_cache_age_days),
        face = VALUE_FACE,
    }
    local row2 = makeRow(_("Max cache age"), self.age_val,
                         function() self:_openAgeSpin() end)

    self.thumb_val = TextWidget:new{
        text = self.s.thumbnails_enabled and _("On") or _("Off"),
        face = VALUE_FACE,
    }
    local row3 = makeRow(_("Thumbnail images"), self.thumb_val,
                         function() self:_toggleThumbnails() end)

    self.art_img_val = TextWidget:new{
        text = self.s.article_images_enabled and _("On") or _("Off"),
        face = VALUE_FACE,
    }
    local row4 = makeRow(_("Article images"), self.art_img_val,
                         function() self:_toggleArticleImages() end)

    self.card_font_val = TextWidget:new{
        text = tostring(self.s.card_font_size),
        face = VALUE_FACE,
    }
    local row5 = makeRow(_("Card font size"), self.card_font_val,
                         function() self:_openCardFontSpin() end)

    self.ft_val = TextWidget:new{
        text = ftModeLabel(self.s.fulltext_mode),
        face = VALUE_FACE,
    }
    local row6 = makeRow(_("Full-text extraction"), self.ft_val,
                         function() self:_toggleFulltext() end)

    self.ft_url_val = TextWidget:new{
        text = ftUrlLabel(self.s.fulltext_url),
        face = VALUE_FACE,
    }
    local row7 = makeRow(_("Extraction URL"), self.ft_url_val,
                         function() self:_editFulltextUrl() end)

    self.dns_val = TextWidget:new{
        text = self.s.custom_dns and _("On") or _("Off"),
        face = VALUE_FACE,
    }
    local row8 = makeRow(_("Custom DNS routing"), self.dns_val,
                         function() self:_toggleCustomDns() end)

    local rows = {
        row_backend, row_ino_max, row1, row2, row3, row4, row5, row6, row7, row8,
    }
    self.rows_group = VerticalGroup:new{ align = "left" }
    for _, r in ipairs(rows) do
        table.insert(self.rows_group, CenterContainer:new{
            dimen = Geom:new{ w = popup_w, h = ROW_H },
            r,
        })
    end

    local rows_content_h = ROW_H * #rows
    local max_scroll_h   = math.floor(screen_h * 0.8) - title_bar_h - 2 * Size.border.window
    local scroll_h       = math.min(rows_content_h, max_scroll_h)
    local popup_h        = title_bar_h + scroll_h + 2 * Size.border.window

    local scroll = ScrollableContainer:new{
        dimen       = Geom:new{ w = popup_w, h = scroll_h },
        show_parent = self,
        self.rows_group,
    }

    local popup = FrameContainer:new{
        width      = popup_w,
        height     = popup_h,
        padding    = 0,
        margin     = 0,
        bordersize = Size.border.window,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            align = "left",
            title_bar,
            scroll,
        },
    }

    self[1] = CenterContainer:new{
        dimen = Geom:new{ w = screen_w, h = screen_h },
        popup,
    }

    UIManager:setDirty(self, function()
        return "ui", self.dimen
    end)
end

function SettingsUI:_toggleBackend()
    local next_backend = (self.s.backend == "inoreader") and "opml" or "inoreader"
    self.s.backend = next_backend
    Config.saveArticleSettings(self.s)
    self.backend_val:setText(backendLabel(next_backend))
    self.rows_group:resetLayout()
    UIManager:setDirty(self, function() return "ui", self.dimen end)

    if next_backend == "inoreader" then
        local Client = require("modules/data/inoreader_client")
        if not Client.isConfigured() then
            local InfoMessage = require("ui/widget/infomessage")
            UIManager:show(InfoMessage:new{
                text = _("Run scripts/inoreader_auth.py on your computer and copy inoreader.lua to koreader/quickrss/ to finish setup."),
            })
        end
    end
end

function SettingsUI:_openInoMaxSpin()
    UIManager:show(SpinWidget:new{
        title_text      = _("Inoreader max unread"),
        info_text       = _("Maximum unread articles fetched per Inoreader sync"),
        value           = self.s.inoreader_max_items or 100,
        value_min       = 20,
        value_max       = 300,
        value_step      = 20,
        value_hold_step = 50,
        default_value   = 100,
        callback = function(spin)
            self.s.inoreader_max_items = spin.value
            Config.saveArticleSettings(self.s)
            self.ino_max_val:setText(tostring(spin.value))
            self.rows_group:resetLayout()
            UIManager:setDirty(self, function() return "ui", self.dimen end)
        end,
    })
end

function SettingsUI:_openItemsSpin()
    UIManager:show(SpinWidget:new{
        title_text      = _("Articles per feed"),
        info_text       = _("How many recent articles to keep from each feed (OPML mode)"),
        value           = self.s.items_per_feed,
        value_min       = 5,
        value_max       = 100,
        value_step      = 5,
        value_hold_step = 10,
        default_value   = 20,
        callback = function(spin)
            self.s.items_per_feed = spin.value
            Config.saveArticleSettings(self.s)
            self.items_val:setText(tostring(spin.value))
            self.rows_group:resetLayout()
            UIManager:setDirty(self, function() return "ui", self.dimen end)
        end,
    })
end

function SettingsUI:_openAgeSpin()
    UIManager:show(SpinWidget:new{
        title_text      = _("Max cache age (days)"),
        info_text       = _("Show stale-cache prompt after this many days without a refresh.\n0 = never expire automatically."),
        value           = self.s.max_cache_age_days,
        value_min       = 0,
        value_max       = 365,
        value_step      = 1,
        value_hold_step = 7,
        default_value   = 10,
        callback = function(spin)
            self.s.max_cache_age_days = spin.value
            Config.saveArticleSettings(self.s)
            self.age_val:setText(ageText(spin.value))
            self.rows_group:resetLayout()
            UIManager:setDirty(self, function() return "ui", self.dimen end)
        end,
    })
end

function SettingsUI:_openCardFontSpin()
    UIManager:show(SpinWidget:new{
        title_text      = _("Card font size"),
        info_text       = _("Base font size for article cards in the feed list"),
        value           = self.s.card_font_size,
        value_min       = 10,
        value_max       = 22,
        value_step      = 1,
        value_hold_step = 2,
        default_value   = 14,
        callback = function(spin)
            self.s.card_font_size = spin.value
            Config.saveArticleSettings(self.s)
            self.card_font_val:setText(tostring(spin.value))
            self.rows_group:resetLayout()
            UIManager:setDirty(self, function() return "ui", self.dimen end)
        end,
    })
end

function SettingsUI:_toggleThumbnails()
    self.s.thumbnails_enabled = not self.s.thumbnails_enabled
    Config.saveArticleSettings(self.s)
    self.thumb_val:setText(self.s.thumbnails_enabled and _("On") or _("Off"))
    self.rows_group:resetLayout()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

function SettingsUI:_toggleArticleImages()
    self.s.article_images_enabled = not self.s.article_images_enabled
    Config.saveArticleSettings(self.s)
    self.art_img_val:setText(self.s.article_images_enabled and _("On") or _("Off"))
    self.rows_group:resetLayout()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

function SettingsUI:_toggleFulltext()
    local cur = self.s.fulltext_mode or "manual"
    local next_mode = (cur == "manual") and "auto"
        or (cur == "auto") and "off"
        or "manual"
    self.s.fulltext_mode = next_mode
    self.s.fulltext_enabled = (next_mode ~= "off")
    Config.saveArticleSettings(self.s)
    self.ft_val:setText(ftModeLabel(next_mode))
    self.rows_group:resetLayout()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

function SettingsUI:_toggleCustomDns()
    self.s.custom_dns = not self.s.custom_dns
    Config.saveArticleSettings(self.s)
    self.dns_val:setText(self.s.custom_dns and _("On") or _("Off"))
    self.rows_group:resetLayout()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

function SettingsUI:_editFulltextUrl()
    local dialog
    dialog = InputDialog:new{
        title      = _("Extraction service URL"),
        input      = self.s.fulltext_url,
        input_hint = _("Leave empty for built-in extractor"),
        buttons    = {
            {
                {
                    text     = _("Cancel"),
                    id       = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text     = _("Use built-in"),
                    callback = function()
                        self.s.fulltext_url = DEFAULT_FT_URL
                        Config.saveArticleSettings(self.s)
                        self.ft_url_val:setText(_("Built-in"))
                        self.rows_group:resetLayout()
                        UIManager:setDirty(self, function() return "ui", self.dimen end)
                        UIManager:close(dialog)
                    end,
                },
                {
                    text      = _("Save"),
                    is_enter_default = true,
                    callback  = function()
                        local val = (dialog:getInputText() or ""):match("^%s*(.-)%s*$")
                        self.s.fulltext_url = val
                        Config.saveArticleSettings(self.s)
                        self.ft_url_val:setText(ftUrlLabel(val))
                        self.rows_group:resetLayout()
                        UIManager:setDirty(self, function() return "ui", self.dimen end)
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function SettingsUI:onClose()
    UIManager:close(self)
end

function SettingsUI:onCloseWidget()
    UIManager:setDirty(nil, function()
        return "ui", self.dimen
    end)
    if self.on_close then self.on_close() end
end

return SettingsUI
