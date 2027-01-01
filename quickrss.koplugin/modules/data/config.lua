-- QuickRSS: Config Module
-- Persists the user's feed list and article-limit settings to a dedicated
-- settings file.
--
-- Feed list is stored as a standard OPML file (feeds.opml) so it
-- can be edited on a computer or imported from another RSS reader.
-- All other settings (article limits, reader prefs) live in settings.lua.
--
-- All data lives under <koreader data dir>/quickrss/
--
-- Public API:
--   Config.getFeeds()                    → { { name, url }, … }
--   Config.saveFeeds(feeds)              saves and flushes to disk
--   Config.getArticleSettings()          → { items_per_feed, max_cache_age_days }
--   Config.saveArticleSettings(s)        saves and flushes to disk
--   Config.getReaderSettings()           → { font_face, font_size, line_spacing }
--   Config.saveReaderSettings(s)         saves and flushes to disk

local DataStorage = require("datastorage")
local lfs         = require("libs/libkoreader-lfs")
local LuaSettings = require("luasettings")
local OPML        = require("modules/data/opml")

local BASE_DIR      = DataStorage:getDataDir() .. "/quickrss"
lfs.mkdir(BASE_DIR)  -- no-op if already exists
local SETTINGS_FILE = BASE_DIR .. "/settings.lua"

-- Shown the first time the plugin is opened before the user adds their own feeds
local DEFAULT_FEEDS = {
    { name = "Ars Technica", url = "feeds.arstechnica.com/arstechnica/index" },
}

-- Public ftr.fivefilters.net was discontinued (HTTP 410 Gone).
-- Leave empty by default to use the built-in direct Lua extractor immediately;
-- users with a self-hosted FiveFilters instance can enter its URL in Settings.
local DEFAULT_FT_URL = ""

local DEFAULT_ARTICLE_SETTINGS = {
    backend                = "opml",   -- "opml" (standalone) or "inoreader"
    inoreader_max_items    = 100,      -- max unread items pulled per Inoreader sync
    items_per_feed         = 20,       -- most-recent articles to keep per feed
    max_cache_age_days     = 10,       -- treat cache as empty after this many days (0 = never)
    thumbnails_enabled     = true,     -- download and display feed-list thumbnails
    article_images_enabled = true,     -- download and display images inside articles
    card_font_size         = 14,       -- base font size for article cards in feed list
    fulltext_mode          = "manual", -- "manual" (on demand), "auto", or "off"
    fulltext_enabled       = true,     -- kept in sync for backwards compatibility
    fulltext_url           = DEFAULT_FT_URL,
    custom_dns             = false,    -- use custom DNS resolver to bypass system DNS bugs
}

-- Lazily opened so require("modules/config") doesn't touch the filesystem
local _settings
local function settings()
    if not _settings then
        _settings = LuaSettings:open(SETTINGS_FILE)
    end
    return _settings
end

local Config = {}

function Config.getFeeds()
    -- Primary source: OPML file (editable on the computer)
    local feeds = OPML.read()
    if feeds and #feeds > 0 then return feeds end

    -- One-time migration: if the old quickrss.lua has feeds, move them to OPML
    -- and remove from the Lua settings so this path is never taken again.
    local old = settings():readSetting("feeds")
    if old and #old > 0 then
        OPML.write(nil, old)
        settings():saveSetting("feeds", nil):flush()
        return old
    end

    -- First-run defaults
    local copy = {}
    for _, f in ipairs(DEFAULT_FEEDS) do
        table.insert(copy, { name = f.name, url = f.url })
    end
    return copy
end

function Config.saveFeeds(feeds)
    OPML.write(nil, feeds)
end

function Config.getArticleSettings()
    local saved = settings():readSetting("article_settings")
    -- Merge with defaults so new keys always have a value even after upgrades.
    -- Booleans need explicit nil-check: `false or default` would use the default.
    local thumb = DEFAULT_ARTICLE_SETTINGS.thumbnails_enabled
    if saved and saved.thumbnails_enabled ~= nil then
        thumb = saved.thumbnails_enabled
    end
    local art_img = DEFAULT_ARTICLE_SETTINGS.article_images_enabled
    if saved and saved.article_images_enabled ~= nil then
        art_img = saved.article_images_enabled
    end
    local ft_mode = DEFAULT_ARTICLE_SETTINGS.fulltext_mode
    if saved and (saved.fulltext_mode == "manual" or saved.fulltext_mode == "auto" or saved.fulltext_mode == "off") then
        ft_mode = saved.fulltext_mode
    elseif saved and saved.fulltext_enabled == false then
        ft_mode = "off"
    end
    local backend = DEFAULT_ARTICLE_SETTINGS.backend
    if saved and (saved.backend == "opml" or saved.backend == "inoreader") then
        backend = saved.backend
    end
    local cdns = DEFAULT_ARTICLE_SETTINGS.custom_dns
    if saved and saved.custom_dns ~= nil then
        cdns = saved.custom_dns
    end
    -- Numeric fields also need nil-checks: `0 or default` would use the default,
    -- which silently breaks max_cache_age_days = 0 ("Never expire").
    local function num(key)
        if saved and saved[key] ~= nil then return saved[key] end
        return DEFAULT_ARTICLE_SETTINGS[key]
    end
    return {
        backend                = backend,
        inoreader_max_items    = num("inoreader_max_items"),
        items_per_feed         = num("items_per_feed"),
        max_cache_age_days     = num("max_cache_age_days"),
        thumbnails_enabled     = thumb,
        article_images_enabled = art_img,
        card_font_size         = num("card_font_size"),
        fulltext_mode          = ft_mode,
        fulltext_enabled       = (ft_mode ~= "off"),
        fulltext_url           = (saved and saved.fulltext_url)       or DEFAULT_ARTICLE_SETTINGS.fulltext_url,
        custom_dns             = cdns,
    }
end

function Config.saveArticleSettings(s)
    settings():saveSetting("article_settings", s):flush()
end

local DEFAULT_READER_SETTINGS = {
    font_file    = "",   -- "" = let MuPDF use its default serif
    font_size    = 21.0, -- pt (matches KOReader's default)
    line_spacing = 15,   -- x10 (15 → 1.5)
    justify      = true, -- true = justified text, false = left-aligned
}

function Config.getReaderSettings()
    local saved = settings():readSetting("reader_settings")
    local function val(key)
        if saved and saved[key] ~= nil then return saved[key] end
        return DEFAULT_READER_SETTINGS[key]
    end
    return {
        font_file    = val("font_file"),
        font_size    = val("font_size"),
        line_spacing = val("line_spacing"),
        justify      = val("justify"),
    }
end

function Config.saveReaderSettings(s)
    settings():saveSetting("reader_settings", s):flush()
end

-- Separate credentials file so it can be generated on a computer via
-- scripts/inoreader_auth.py and copied to <koreader data dir>/quickrss/inoreader.lua.
local INOREADER_AUTH_FILE = BASE_DIR .. "/inoreader.lua"
local _ino_settings
local function inoSettings()
    if not _ino_settings then
        _ino_settings = LuaSettings:open(INOREADER_AUTH_FILE)
    end
    return _ino_settings
end

function Config.getInoreaderAuth()
    local s = inoSettings()
    return {
        client_id     = s:readSetting("client_id") or "",
        client_secret = s:readSetting("client_secret") or "",
        access_token  = s:readSetting("access_token") or "",
        refresh_token = s:readSetting("refresh_token") or "",
        expires_at    = tonumber(s:readSetting("expires_at")) or 0,
    }
end

function Config.saveInoreaderAuth(auth)
    local s = inoSettings()
    s:saveSetting("client_id", auth.client_id or "")
     :saveSetting("client_secret", auth.client_secret or "")
     :saveSetting("access_token", auth.access_token or "")
     :saveSetting("refresh_token", auth.refresh_token or "")
     :saveSetting("expires_at", tonumber(auth.expires_at) or 0)
     :flush()
end

function Config.reloadInoreaderAuth()
    _ino_settings = nil
    return Config.getInoreaderAuth()
end

Config.DEFAULT_FT_URL = DEFAULT_FT_URL
Config.INOREADER_AUTH_FILE = INOREADER_AUTH_FILE

return Config
