-- QuickRSS: Image Cache Utilities
-- Downloads and caches remote images to disk using fast, Kobo-friendly
-- timeouts, streaming size caps, magic-byte validation, atomic writes, and
-- optional negative caching for failed URLs.
--
-- Public API:
--   Images.IMAGE_DIR                        path to the image cache directory
--   Images.FAILED_IMAGE_TTL                 TTL (seconds) for failed URL cache
--   Images.detectImageExt(data)             → "jpg"|"png"|"gif"|"bmp" or nil
--   Images.isSupportedImagePath(path)       → boolean
--   Images.downloadImage(url, opts)         → local filename or nil, err
--   Images.localizeImages(html, opts)       → html, stats
--   Images.constrainImages(html)            → html with sizing attrs stripped

local DataStorage = require("datastorage")
local Http        = require("modules/data/http")
local lfs         = require("libs/libkoreader-lfs")
local logger      = require("logger")
local TextUtil    = require("modules/data/text_util")

local IMAGE_DIR = DataStorage:getDataDir() .. "/quickrss/images"
lfs.mkdir(IMAGE_DIR)  -- no-op if already exists

-- Kobo-friendly limits: fail fast on dead servers and cap RAM usage.
local BLOCK_TIMEOUT    = 5
local TOTAL_TIMEOUT    = 10
local MAX_RETRIES      = 1
local MAX_IMAGE_BYTES  = 3 * 1024 * 1024  -- 3 MB
local FAILED_IMAGE_TTL = 86400            -- 24 hours

local SUPPORTED_EXTS = { "jpg", "png", "gif", "bmp" }
local SUPPORTED_EXT_MAP = {
    jpg  = true,
    jpeg = true,
    png  = true,
    gif  = true,
    bmp  = true,
}

-- Non-cryptographic djb2 hash → stable 8-char hex filename prefix.
local function urlHash(url)
    local h = 5381
    for i = 1, #url do
        h = ((h * 33) + url:byte(i)) % 0x100000000
    end
    return string.format("%08x", h)
end

-- Identify supported KOReader raster image formats from file magic bytes.
-- Prevents HTML error pages, WebP, HEIC, AVIF, or SVG from crashing ImageWidget.
local function detectImageExt(data)
    if type(data) ~= "string" or #data < 6 then return nil end
    -- JPEG: FF D8 FF
    if data:byte(1) == 0xFF and data:byte(2) == 0xD8 and data:byte(3) == 0xFF then
        return "jpg"
    end
    -- PNG: 89 50 4E 47 0D 0A 1A 0A
    if #data >= 8 and data:sub(1, 8) == "\x89PNG\r\n\x1a\n" then
        return "png"
    end
    -- GIF: GIF87a / GIF89a
    local sig6 = data:sub(1, 6)
    if sig6 == "GIF87a" or sig6 == "GIF89a" then
        return "gif"
    end
    -- BMP: BM
    if #data >= 26 and data:sub(1, 2) == "BM" then
        return "bmp"
    end
    return nil
end

local function isSupportedImagePath(path)
    if type(path) ~= "string" or path == "" then return false end
    local ext = path:match("%.([%a%d]+)$")
    if not ext then return false end
    return SUPPORTED_EXT_MAP[ext:lower()] == true
end

-- Look up an already-cached, non-empty image by URL hash.
-- Cleans up any corrupt 0-byte leftover file encountered.
local function findCachedByHash(hash)
    for _, ext in ipairs(SUPPORTED_EXTS) do
        local fname = hash .. "." .. ext
        local fpath = IMAGE_DIR .. "/" .. fname
        local attr = lfs.attributes(fpath)
        if attr and attr.mode == "file" then
            if attr.size and attr.size > 0 then
                return fname
            else
                os.remove(fpath)
            end
        end
    end
    -- Legacy ".jpeg" check just in case
    local fname = hash .. ".jpeg"
    local fpath = IMAGE_DIR .. "/" .. fname
    local attr = lfs.attributes(fpath)
    if attr and attr.mode == "file" then
        if attr.size and attr.size > 0 then
            return fname
        else
            os.remove(fpath)
        end
    end
    return nil
end

-- Write bytes atomically via a temp file + rename so crashes never corrupt cache.
local function writeAtomic(fpath, data)
    local tmp = fpath .. ".tmp"
    local f, open_err = io.open(tmp, "wb")
    if not f then
        return false, open_err
    end
    local ok, write_err = pcall(function()
        f:write(data)
    end)
    f:close()
    if not ok then
        os.remove(tmp)
        return false, write_err
    end
    os.remove(fpath)
    local renamed, rename_err = os.rename(tmp, fpath)
    if not renamed then
        os.remove(tmp)
        return false, rename_err
    end
    return true
end

local function isNegativeCached(failed_urls, url, now, ttl)
    if not failed_urls then return false end
    local ts = failed_urls[url]
    if type(ts) == "number" and (now - ts) < ttl then
        return true
    end
    if ts then failed_urls[url] = nil end
    return false
end

-- Download one image URL into IMAGE_DIR.
-- opts (optional):
--   failed_urls  table   map of url -> unix timestamp (updated on failure)
--   ttl          number  negative-cache TTL in seconds (default 24h)
--   base_url     string  optional base URL for resolving relative refs
-- Returns (fname, nil) on success, or (nil, reason) on failure/skip.
local function downloadImage(url, opts)
    opts = opts or {}
    if type(url) ~= "string" or url == "" then
        return nil, "empty_url"
    end

    url = TextUtil.decodeEntities(url)
    if opts.base_url and not url:match("^https?://") then
        url = TextUtil.resolveUrl(opts.base_url, url) or url
    end
    if not url:match("^https?://") then
        return nil, "unsupported_scheme"
    end

    local hash = urlHash(url)
    local cached = findCachedByHash(hash)
    if cached then
        return cached, "cache_hit"
    end

    local now = os.time()
    local ttl = opts.ttl or FAILED_IMAGE_TTL
    local failed_urls = opts.failed_urls
    if isNegativeCached(failed_urls, url, now, ttl) then
        return nil, "skipped_failed"
    end

    local resp, err
    for attempt = 1, MAX_RETRIES + 1 do
        resp, err = Http.get(url, {
            block_timeout = BLOCK_TIMEOUT,
            total_timeout = TOTAL_TIMEOUT,
            max_redirects = 4,
            max_bytes     = MAX_IMAGE_BYTES,
            accept        = "image/jpeg,image/png,image/gif,image/bmp,image/*;q=0.5,*/*;q=0.1",
        })
        if resp then
            break
        end
        -- Do not retry permanent failures (too large, invalid scheme/redirect)
        if err == "response too large"
        or (err and err:find("unsupported URL scheme", 1, true))
        or (err and err:find("too many redirects", 1, true)) then
            break
        end
        if attempt <= MAX_RETRIES then
            logger.dbg("QuickRSS: image retry", attempt, "for:", url, err)
        end
    end

    if not resp then
        logger.warn("QuickRSS: image download error:", url, err)
        if failed_urls then failed_urls[url] = now end
        return nil, err or "network_error"
    end

    if resp.status ~= 200 then
        logger.warn("QuickRSS: image download failed:", url, "HTTP", resp.status)
        if failed_urls then failed_urls[url] = now end
        return nil, "http_" .. tostring(resp.status)
    end

    local ext = detectImageExt(resp.body)
    if not ext then
        local ctype = resp.headers and resp.headers["content-type"] or "unknown"
        logger.warn("QuickRSS: unsupported image data:", url, "Content-Type:", ctype)
        if failed_urls then failed_urls[url] = now end
        return nil, "unsupported_format"
    end

    local fname = hash .. "." .. ext
    local fpath = IMAGE_DIR .. "/" .. fname
    local ok, write_err = writeAtomic(fpath, resp.body)
    if not ok then
        logger.warn("QuickRSS: image write failed:", fpath, write_err)
        return nil, "write_error"
    end

    if failed_urls then failed_urls[url] = nil end
    logger.dbg("QuickRSS: cached image", fname, "from:", url)
    return fname, nil
end

-- Strip width/height/style attributes from <img> tags so CSS max-width can
-- take effect on e-ink screens.
local function constrainImages(html)
    if type(html) ~= "string" then return html end
    return html:gsub("(<[Ii][Mm][Gg]%s)([^>]*)(>)", function(open, attrs, close)
        attrs = attrs:gsub('%s*width%s*=%s*"[^"]*"', "")
        attrs = attrs:gsub("%s*width%s*=%s*'[^']*'", "")
        attrs = attrs:gsub("%s*width%s*=%s*[^%s\"'=/>]+", "")
        attrs = attrs:gsub('%s*height%s*=%s*"[^"]*"', "")
        attrs = attrs:gsub("%s*height%s*=%s*'[^']*'", "")
        attrs = attrs:gsub("%s*height%s*=%s*[^%s\"'=/>]+", "")
        attrs = attrs:gsub('%s*style%s*=%s*"[^"]*"', "")
        attrs = attrs:gsub("%s*style%s*=%s*'[^']*'", "")
        return open .. attrs .. close
    end)
end

-- Rewrite remote <img src="https?://..."> (and protocol-relative //...) in html
-- to local filenames relative to IMAGE_DIR.
-- Returns (html, stats) where stats = { ok, cached, failed, skipped }.
local function localizeImages(html, opts)
    opts = opts or {}
    local stats = { ok = 0, cached = 0, failed = 0, skipped = 0 }
    if type(html) ~= "string" or html == "" then return html, stats end

    local function handleSrc(url)
        local fname, reason = downloadImage(url, opts)
        if fname then
            if reason == "cache_hit" then
                stats.cached = stats.cached + 1
            else
                stats.ok = stats.ok + 1
            end
            return fname
        end
        if reason == "skipped_failed" then
            stats.skipped = stats.skipped + 1
        else
            stats.failed = stats.failed + 1
        end
        return nil
    end

    -- Double-quoted src
    html = html:gsub('([Ss][Rr][Cc]%s*=%s*)"(https?://[^"]+)"', function(eq, url)
        local fname = handleSrc(url)
        return eq .. '"' .. (fname or url) .. '"'
    end)
    html = html:gsub('([Ss][Rr][Cc]%s*=%s*)"(//[^"]+)"', function(eq, url)
        local abs = "https:" .. url
        local fname = handleSrc(abs)
        return eq .. '"' .. (fname or abs) .. '"'
    end)
    -- Single-quoted src
    html = html:gsub("([Ss][Rr][Cc]%s*=%s*)'(https?://[^']+)'", function(eq, url)
        local fname = handleSrc(url)
        return eq .. "'" .. (fname or url) .. "'"
    end)
    html = html:gsub("([Ss][Rr][Cc]%s*=%s*)'(//[^']+)'", function(eq, url)
        local abs = "https:" .. url
        local fname = handleSrc(abs)
        return eq .. "'" .. (fname or abs) .. "'"
    end)
    return html, stats
end

return {
    IMAGE_DIR            = IMAGE_DIR,
    FAILED_IMAGE_TTL     = FAILED_IMAGE_TTL,
    detectImageExt       = detectImageExt,
    isSupportedImagePath = isSupportedImagePath,
    downloadImage        = downloadImage,
    localizeImages       = localizeImages,
    constrainImages      = constrainImages,
}
