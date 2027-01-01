-- QuickRSS: Article Cache
-- Persists the last-fetched article list, per-feed HTTP validators (ETag /
-- Last-Modified), dismissed links, and temporary negative-cache entries for
-- failing image URLs so refreshes are fast and incremental.
--
-- Public API:
--   Cache.loadArticles(max_age_days)     → articles table
--   Cache.saveArticles(articles)         persists articles (preserving fetched_at)
--   Cache.clearCache()                   wipes non-saved articles, meta, and images
--   Cache.loadDismissed()                → dismissed link set
--   Cache.saveDismissed(dismissed)       persists dismissed link set
--   Cache.loadFeedMeta()                 → { [url] = { etag, last_modified, last_fetched_at } }
--   Cache.saveFeedMeta(meta)             persists per-feed HTTP metadata
--   Cache.loadFailedImages()             → { [url] = timestamp } (pruned)
--   Cache.saveFailedImages(failed)       persists failed image URLs (pruned)
--   Cache.cleanOrphanedImages(articles)  deletes unreferenced and .tmp files

local DataStorage = require("datastorage")
local Images      = require("modules/data/images")
local lfs         = require("libs/libkoreader-lfs")
local LuaSettings = require("luasettings")
local logger      = require("logger")

local CACHE_FILE = DataStorage:getDataDir() .. "/quickrss/cache.lua"
local IMAGE_DIR  = Images.IMAGE_DIR

local _settings
local function settings()
    if not _settings then
        _settings = LuaSettings:open(CACHE_FILE)
    end
    return _settings
end

local Cache = {}

-- Returns the cached article list, filtering out articles older than
-- max_age_days on a per-article basis.  Pass 0 or nil to skip age filtering.
function Cache.loadArticles(max_age_days)
    local all = settings():readSetting("articles") or {}
    if not max_age_days or max_age_days <= 0 then return all end

    local cutoff = os.time() - max_age_days * 86400
    local fresh  = {}
    for _, art in ipairs(all) do
        if art.saved or (art.fetched_at or 0) >= cutoff then
            table.insert(fresh, art)
        end
    end
    return fresh
end

-- Persists articles to disk.  Stamps any article that lacks a fetched_at
-- timestamp with the current time, preserving original fetched_at on others.
function Cache.saveArticles(articles)
    local now = os.time()
    for _, art in ipairs(articles) do
        if not art.fetched_at then
            art.fetched_at = now
        end
    end
    settings()
        :saveSetting("articles", articles)
        :flush()
end

-- Collect filenames still referenced by an article list (thumbnails + inline).
local function collectLiveImages(articles)
    local live = {}
    for _, art in ipairs(articles) do
        if art.image_path then
            local fname = art.image_path:match("([^/]+)$")
            if fname then live[fname] = true end
        end
        if art.content then
            for fname in art.content:gmatch('[Ss][Rr][Cc]%s*=%s*"([^"/]+)"') do
                live[fname] = true
            end
            for fname in art.content:gmatch("[Ss][Rr][Cc]%s*=%s*'([^'/]+)'") do
                live[fname] = true
            end
        end
    end
    return live
end

-- Wipes the article cache, feed validators, failed-image cache, dismissed set,
-- and all unreferenced cached images while preserving saved articles.
function Cache.clearCache()
    local all = settings():readSetting("articles") or {}
    local saved = {}
    for _, art in ipairs(all) do
        if art.saved then
            table.insert(saved, art)
        end
    end

    settings()
        :saveSetting("articles", #saved > 0 and saved or nil)
        :saveSetting("dismissed", nil)
        :saveSetting("feed_meta", nil)
        :saveSetting("failed_images", nil)
        :flush()
    -- Reset the in-memory handle so next load re-reads from disk cleanly
    _settings = nil

    Cache.cleanOrphanedImages(saved)
    return saved
end

-- Returns the set of dismissed article links.
function Cache.loadDismissed()
    return settings():readSetting("dismissed") or {}
end

-- Persists the dismissed link set.
function Cache.saveDismissed(dismissed)
    settings()
        :saveSetting("dismissed", dismissed)
        :flush()
end

-- Returns per-feed HTTP metadata (etag, last_modified, last_fetched_at).
function Cache.loadFeedMeta()
    return settings():readSetting("feed_meta") or {}
end

-- Persists per-feed HTTP metadata.
function Cache.saveFeedMeta(meta)
    settings()
        :saveSetting("feed_meta", meta)
        :flush()
end

local function pruneFailedMap(map, ttl)
    local now = os.time()
    local kept = {}
    if type(map) ~= "table" then return kept end
    for url, ts in pairs(map) do
        if type(url) == "string" and type(ts) == "number" and (now - ts) < ttl then
            kept[url] = ts
        end
    end
    return kept
end

-- Returns map of recently failed image URLs → timestamp (expired entries pruned).
function Cache.loadFailedImages()
    local raw = settings():readSetting("failed_images") or {}
    return pruneFailedMap(raw, Images.FAILED_IMAGE_TTL)
end

-- Persists map of recently failed image URLs (expired entries pruned).
function Cache.saveFailedImages(failed)
    local pruned = pruneFailedMap(failed, Images.FAILED_IMAGE_TTL)
    settings()
        :saveSetting("failed_images", next(pruned) and pruned or nil)
        :flush()
end

-- Deletes image files in IMAGE_DIR not referenced by any article (and stale .tmp files).
function Cache.cleanOrphanedImages(articles)
    local live = collectLiveImages(articles or {})
    local ok = lfs.attributes(IMAGE_DIR, "mode") == "directory"
    if not ok then return end

    for fname in lfs.dir(IMAGE_DIR) do
        if fname ~= "." and fname ~= ".."
        and (fname:match("%.tmp$") or not live[fname]) then
            local path = IMAGE_DIR .. "/" .. fname
            local removed, err = os.remove(path)
            if removed then
                logger.dbg("QuickRSS: removed orphan image:", fname)
            else
                logger.warn("QuickRSS: could not remove orphan image:", path, err)
            end
        end
    end
end

return Cache
