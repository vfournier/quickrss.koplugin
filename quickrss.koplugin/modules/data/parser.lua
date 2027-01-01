-- QuickRSS: Parser Module
-- HTTP/HTTPS fetcher + XML parser that normalises RSS 2.0 and Atom feeds into
-- a flat article list.
--
-- Performance & reliability features:
--   • Uses shared Http client (http:// + https://, redirects, User-Agent,
--     fast timeouts, streaming size cap).
--   • Supports HTTP conditional GET (ETag / If-Modified-Since → 304) so
--     unchanged feeds reuse cached articles with zero XML/image work.
--   • Reuses cached article content, thumbnails, full-text status, read/saved
--     flags, and fetched_at timestamps for already-seen articles.
--   • Enriches truncated feeds via FiveFilters AND falls back to a built-in
--     pure-Lua direct HTML article extractor when FiveFilters fails/blocks.
--   • Records fulltext_attempted_at so failing articles aren't retried on
--     every single refresh (24h retry TTL).
--
-- Public API:
--   Parser.fetchAll(feeds, on_success, on_error, on_progress, on_status,
--                   cached_by_link, opts)
--     opts (optional): { feed_meta = table, cached_articles = table }
--     on_success(articles, errors, stats)
--   Parser.parse(raw_xml)
--   Parser.extractArticleHtml(html, base_url)   (exported for unit tests)
--   Parser.isTruncated(html)                    (exported for unit tests)

local Config     = require("modules/data/config")
local Http       = require("modules/data/http")
local logger     = require("logger")
local NetworkMgr = require("ui/network/manager")
local TextUtil   = require("modules/data/text_util")
local util       = require("util")

local Parser = {}

local FEED_BLOCK_TIMEOUT     = 8
local FEED_TOTAL_TIMEOUT     = 20
local FEED_MAX_BYTES         = 4 * 1024 * 1024   -- 4 MB max feed XML
local FULLTEXT_BLOCK_TIMEOUT = 6
local FULLTEXT_TOTAL_TIMEOUT = 15
local FULLTEXT_MAX_BYTES     = 2 * 1024 * 1024   -- 2 MB max HTML / FiveFilters XML
local FULLTEXT_RETRY_TTL     = 86400             -- 24 hours before retrying failed FT
local FULLTEXT_MIN_LENGTH    = 2000              -- plain-text chars threshold

-- ── HTTP helpers ──────────────────────────────────────────────────────────────

local function _fetchFeed(url, meta)
    local resp, err = Http.get(url, {
        block_timeout = FEED_BLOCK_TIMEOUT,
        total_timeout = FEED_TOTAL_TIMEOUT,
        max_bytes     = FEED_MAX_BYTES,
        etag          = meta and meta.etag,
        last_modified = meta and meta.last_modified,
        accept        = "application/rss+xml, application/atom+xml, application/xml, text/xml;q=0.9, */*;q=0.5",
    })
    if not resp then return nil, err end
    if resp.status == 304 then
        return { not_modified = true, headers = resp.headers }, nil
    end
    if resp.status ~= 200 then
        return nil, "HTTP " .. tostring(resp.status)
            .. (resp.status_line and (" – " .. tostring(resp.status_line)) or "")
    end
    return { body = resp.body, headers = resp.headers }, nil
end

local function _fetchRaw(url, accept)
    local resp, err = Http.get(url, {
        block_timeout = FULLTEXT_BLOCK_TIMEOUT,
        total_timeout = FULLTEXT_TOTAL_TIMEOUT,
        max_bytes     = FULLTEXT_MAX_BYTES,
        accept        = accept or "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.5",
    })
    if not resp then return nil, err end
    if resp.status ~= 200 then
        return nil, "HTTP " .. tostring(resp.status)
    end
    return resp.body, nil, resp.final_url
end

-- ── Full-text helpers ─────────────────────────────────────────────────────────

local function _plainLength(html)
    if not html or html == "" then return 0 end
    local plain = html:gsub("<[^>]+>", " "):gsub("%s+", " ")
    return #(plain:match("^%s*(.-)%s*$") or "")
end

-- Truncation hints (English + French). Checked near the end of the summary
-- (or when the content is already short) so normal long articles containing
-- "read more" mid-body don't trigger unnecessary full-text fetches.
local TRUNCATION_PATTERNS = {
    -- English
    "read full article",
    "read the full article",
    "read more",
    "continue reading",
    "full story",
    "see full article",
    "click here to read",
    -- French
    "lire la suite",
    "lire l'article complet",
    "lire l’article complet",
    "lire l'article",
    "lire l’article",
    "voir l'article",
    "suite de l'article",
    "afficher la suite",
}

local function _isTruncated(html)
    if not html or html == "" then return false end
    local plain_len = _plainLength(html)
    -- Only inspect the tail of longer articles to avoid false positives.
    local sample = (plain_len > 3000) and html:sub(-600) or html
    local lower = sample:lower()
    for _, pat in ipairs(TRUNCATION_PATTERNS) do
        if lower:find(pat, 1, true) then return true end
    end
    -- Ellipsis markers at the very end of a summary
    if plain_len < 1500 then
        local tail = lower:gsub("<[^>]+>", ""):match("([%.%[%]]+…?|…)%s*$")
        if tail and (tail:find("%[%.%.%.%]") or tail:find("%[…%]") or tail:find("…")) then
            return true
        end
    end
    return false
end

Parser.isTruncated = _isTruncated

-- Return true when a long RSS body contains no HTML paragraph/line-break tags
-- (e.g. The Register's RSS feed flattens entire articles into one wall of text
-- with zero <p>, <br>, or newline breaks).
local function _hasBlockFormatting(html)
    if not html or html == "" then return false end
    local lower = html:lower()
    return lower:find("<p[%s>]") ~= nil
        or lower:find("<br[%s/>]") ~= nil
        or lower:find("<div[%s>]") ~= nil
        or lower:find("<li[%s>]") ~= nil
        or lower:find("<h[1-6][%s>]") ~= nil
end

local function _isUnformattedWallOfText(html)
    if not html or html == "" then return false end
    if _plainLength(html) < 600 then return false end
    return not _hasBlockFormatting(html)
end

Parser.isUnformattedWallOfText = _isUnformattedWallOfText

-- Extract a tag's inner content from an XML block.
-- Returns (value, was_cdata).
local function _extractXmlTag(block, tag)
    local value = block:match("<" .. tag .. "[^>]*>([%s%S]-)</" .. tag .. ">")
    if not value then return nil, false end
    value = value:match("^%s*(.-)%s*$")
    local cdata = value:match("^<!%[CDATA%[([%s%S]*)%]%]>$")
    if cdata then
        return cdata, true
    end
    return value, false
end

-- Remove unsafe / non-article HTML elements and inline event handlers.
local function _sanitizeHtml(html)
    if type(html) ~= "string" or html == "" then return html end
    html = html:gsub("<!%-%-[%s%S]-%-%->", "")
    for _, tag in ipairs({ "script", "style", "iframe", "object", "embed", "noscript", "svg", "form" }) do
        html = html:gsub("<" .. tag .. "[^>]*>[%s%S]-</" .. tag .. ">", "")
        html = html:gsub("<" .. tag .. "[^>]*/>", "")
    end
    html = html:gsub("%s+on[%w_%-]+%s*=%s*\"[^\"]*\"", "")
    html = html:gsub("%s+on[%w_%-]+%s*=%s*'[^']*'", "")
    html = html:gsub("(href%s*=%s*\")javascript:[^\"]*\"", "%1\"")
    html = html:gsub("(href%s*=%s*')javascript:[^']*'",    "%1'")
    html = html:gsub("(src%s*=%s*\")javascript:[^\"]*\"",  "%1\"")
    html = html:gsub("(src%s*=%s*')javascript:[^']*'",     "%1'")
    return html
end

-- Strip layout boilerplate tags before fallback extraction.
local function _stripBoilerplate(html)
    for _, tag in ipairs({ "nav", "footer", "aside" }) do
        html = html:gsub("<" .. tag .. "[^>]*>[%s%S]-</" .. tag .. ">", "")
    end
    return html
end

-- Extract the balanced inner HTML of the largest occurrence of `tagname`.
local function _findLargestBalancedTag(html, tagname)
    local lower = html:lower()
    local open_pat = "<" .. tagname .. "[%s>]"
    local close_pat = "</" .. tagname .. "%s*>"
    local search_pos = 1
    local best, best_len = nil, 0

    while true do
        local s = lower:find(open_pat, search_pos)
        if not s then break end
        local gt = lower:find(">", s)
        if not gt then break end

        -- Skip self-closing tags
        if lower:sub(gt - 1, gt - 1) == "/" then
            search_pos = gt + 1
        else
            local depth = 1
            local scan = gt + 1
            local close_s, close_e
            while depth > 0 do
                local next_open = lower:find(open_pat, scan)
                local next_close, next_close_e = lower:find(close_pat, scan)
                if not next_close then break end
                if next_open and next_open < next_close then
                    local ngt = lower:find(">", next_open)
                    if not ngt then break end
                    if lower:sub(ngt - 1, ngt - 1) ~= "/" then
                        depth = depth + 1
                    end
                    scan = ngt + 1
                else
                    depth = depth - 1
                    close_s, close_e = next_close, next_close_e
                    scan = next_close_e + 1
                end
            end
            if close_s then
                local inner = html:sub(gt + 1, close_s - 1)
                local plen = _plainLength(inner)
                if plen > best_len then
                    best, best_len = inner, plen
                end
                search_pos = close_e + 1
            else
                search_pos = gt + 1
            end
        end
    end
    return best, best_len
end

-- Resolve relative src/href attributes and promote lazy data-src to src.
local function _rewriteRelativeUrls(html, base_url)
    if not base_url or base_url == "" then return html end
    -- Promote data-src / data-original / data-lazy-src when src is missing or data:
    html = html:gsub("(<[Ii][Mm][Gg]%s)([^>]*)(>)", function(open, attrs, close)
        local data_src = attrs:match('data%-src%s*=%s*"([^"]+)"')
            or attrs:match("data%-src%s*=%s*'([^']+)'")
            or attrs:match('data%-original%s*=%s*"([^"]+)"')
            or attrs:match('data%-lazy%-src%s*=%s*"([^"]+)"')
        if data_src and (not attrs:match("[Ss][Rr][Cc]%s*=") or attrs:match('[Ss][Rr][Cc]%s*=%s*["\']data:')) then
            attrs = attrs:gsub('[Ss][Rr][Cc]%s*=%s*"[^"]*"', "")
            attrs = attrs:gsub("[Ss][Rr][Cc]%s*=%s*'[^']*'", "")
            attrs = ' src="' .. data_src .. '"' .. attrs
        end
        attrs = attrs:gsub('([Ss][Rr][Cc]%s*=%s*)"([^"]+)"', function(eq, u)
            if u:match("^data:") then return eq .. '"' .. u .. '"' end
            local abs = TextUtil.resolveUrl(base_url, u)
            return eq .. '"' .. (abs or u) .. '"'
        end)
        attrs = attrs:gsub("([Ss][Rr][Cc]%s*=%s*)'([^']+)'", function(eq, u)
            if u:match("^data:") then return eq .. "'" .. u .. "'" end
            local abs = TextUtil.resolveUrl(base_url, u)
            return eq .. "'" .. (abs or u) .. "'"
        end)
        return open .. attrs .. close
    end)
    html = html:gsub('([Hh][Rr][Ee][Ff]%s*=%s*)"([^"]+)"', function(eq, u)
        if u:match("^#") or u:match("^mailto:") or u:match("^javascript:") then
            return eq .. '"' .. u .. '"'
        end
        local abs = TextUtil.resolveUrl(base_url, u)
        return eq .. '"' .. (abs or u) .. '"'
    end)
    html = html:gsub("([Hh][Rr][Ee][Ff]%s*=%s*)'([^']+)'", function(eq, u)
        if u:match("^#") or u:match("^mailto:") or u:match("^javascript:") then
            return eq .. "'" .. u .. "'"
        end
        local abs = TextUtil.resolveUrl(base_url, u)
        return eq .. "'" .. (abs or u) .. "'"
    end)
    return html
end

local function _extractMetaImage(html, base_url)
    local head = html:match("<[Hh][Ee][Aa][Dd][^>]*>([%s%S]-)</[Hh][Ee][Aa][Dd]>") or html:sub(1, 8192)
    for tag in head:gmatch("<[Mm][Ee][Tt][Aa]%s+[^>]*>") do
        local prop = (tag:match('property%s*=%s*"([^"]+)"') or tag:match("property%s*=%s*'([^']+)'")
                   or tag:match('name%s*=%s*"([^"]+)"')     or tag:match("name%s*=%s*'([^']+)'") or ""):lower()
        if prop == "og:image" or prop == "twitter:image" then
            local content = tag:match('content%s*=%s*"([^"]+)"') or tag:match("content%s*=%s*'([^']+)'")
            if content and content ~= "" then
                return TextUtil.resolveUrl(base_url, TextUtil.decodeEntities(content))
            end
        end
    end
    return nil
end

-- Built-in pure-Lua fallback extractor for when FiveFilters fails or blocks a site.
-- Extracts the primary <article>, <main>, or paragraph cluster from a web page.
-- Returns (sanitized_html, og_image_url) or (nil, nil).
function Parser.extractArticleHtml(raw_html, base_url)
    if type(raw_html) ~= "string" or raw_html == "" then return nil, nil end
    local og_img = _extractMetaImage(raw_html, base_url)

    local body = raw_html:match("<[Bb][Oo][Dd][Yy][^>]*>([%s%S]-)</[Bb][Oo][Dd][Yy]>") or raw_html
    body = _sanitizeHtml(body)

    local candidate, cand_len = _findLargestBalancedTag(body, "article")
    if not candidate or cand_len < 250 then
        local main_cand, main_len = _findLargestBalancedTag(body, "main")
        if main_cand and main_len > (cand_len or 0) then
            candidate, cand_len = main_cand, main_len
        end
    end

    if candidate and cand_len >= 250 then
        candidate = _stripBoilerplate(candidate)
        -- Remove nested <header> inside <article> only if huge? Keep light.
        candidate = candidate:gsub("<[Bb][Uu][Tt][Tt][Oo][Nn][^>]*>[%s%S]-</[Bb][Uu][Tt][Tt][Oo][Nn]>", "")
    else
        -- Paragraph-density fallback: collect meaningful <p> blocks
        local cleaned = _stripBoilerplate(body)
        local paras = {}
        local total_len = 0
        for p in cleaned:gmatch("<[pP][^>]*>([%s%S]-)</[pP]>") do
            local pl = _plainLength(p)
            if pl >= 45 then
                -- Skip paragraphs that are mostly link text (menus/share bars)
                local link_len = 0
                for a in p:gmatch("<[aA][^>]*>([%s%S]-)</[aA]>") do
                    link_len = link_len + _plainLength(a)
                end
                if (link_len / pl) < 0.65 then
                    table.insert(paras, "<p>" .. p .. "</p>")
                    total_len = total_len + pl
                end
            end
        end
        if total_len < 250 then
            return nil, og_img
        end
        candidate = table.concat(paras, "\n")
    end

    candidate = _rewriteRelativeUrls(candidate, base_url)
    if _plainLength(candidate) < 150 then
        return nil, og_img
    end
    return candidate, og_img
end

local function _isDefunctFiveFilters(url)
    return not url or url == ""
        or url:find("ftr.fivefilters.net/makefulltextfeed.php", 1, true) ~= nil
end

-- Build a FiveFilters endpoint URL safely even if base_url already has query params.
local function _buildFiveFiltersUrl(base_url, encoded_article_url)
    local sep = base_url:find("?", 1, true) and "&" or "?"
    return base_url .. sep .. "step=3&fulltext=1&url=" .. encoded_article_url
        .. "&max=3&links=preserve&exc=1&submit=Create+Feed"
end

-- Fetch full-text HTML for a single article via a custom/self-hosted FiveFilters instance.
-- Returns (sanitized_html, nil) on success, or (nil, reason) on failure.
local function _fetchViaFiveFilters(article_url, base_url)
    local encoded = util.urlEncode(article_url)
    if not encoded or encoded == "" then return nil, "encode_error" end

    local ff_url = _buildFiveFiltersUrl(base_url, encoded)
    local body, err = _fetchRaw(ff_url, "application/rss+xml,application/xml,text/xml,*/*")
    if not body then
        logger.warn("QuickRSS FiveFilters fetch failed:", err)
        if err == "HTTP 410" then
            return nil, "ff_gone"
        end
        return nil, "ff_net:" .. tostring(err)
    end
    if body:find("URL blocked", 1, true) then
        logger.warn("QuickRSS FiveFilters URL blocked:", article_url)
        return nil, "ff_blocked"
    end

    local item_block = body:match("<item[^>]*>([%s%S]-)</item>")
    if not item_block then return nil, "ff_no_item" end

    local desc, was_cdata = _extractXmlTag(item_block, "content:encoded")
    if not desc or desc == "" then
        desc, was_cdata = _extractXmlTag(item_block, "description")
    end
    if not desc or desc == "" then return nil, "ff_empty" end

    -- Only XML-unescape when the payload was NOT inside CDATA (avoid corrupting code blocks).
    if not was_cdata then
        desc = desc:gsub("&lt;", "<"):gsub("&gt;", ">")
            :gsub("&quot;", '"'):gsub("&apos;", "'"):gsub("&amp;", "&")
    end

    if desc:lower():find("[unable to retrieve full-text content]", 1, true) then
        return nil, "ff_unable"
    end

    -- Remove FiveFilters adblock-test footer paragraph
    desc = desc:gsub(
        "%s*<p>%s*<strong>%s*<a%s+href=\"https://blockads%.fivefilters%.org\">Adblock%s+test</a>"
        .. "%s*</strong>%s*<a%s+href=\"https://blockads%.fivefilters%.org/acceptable%.html\">"
        .. "%(Why%?%)</a>%s*</p>%s*",
        ""
    )

    desc = _sanitizeHtml(desc)
    desc = _rewriteRelativeUrls(desc, article_url)
    if _plainLength(desc) < 100 then return nil, "ff_too_short" end
    return desc, nil
end

-- Try a configured self-hosted extraction URL first, then fall back to direct
-- page fetch + built-in Lua article extraction.
-- Returns (html, og_image_url, source_tag, ff_gone) where source_tag is
-- "fivefilters", "direct", or nil on failure.
local function _fetchFullTextWithFallback(article_url, ft_base_url, current_plain_len, skip_ff, is_unformatted)
    if not article_url or article_url == "" or not article_url:match("^https?://") then
        return nil, nil, nil, false
    end

    local function isBetterHtml(candidate_html)
        if not candidate_html then return false end
        local ext_len = _plainLength(candidate_html)
        if ext_len < 150 then return false end
        if is_unformatted and _hasBlockFormatting(candidate_html) then
            return ext_len >= math.floor(current_plain_len * 0.7)
        end
        return ext_len > (current_plain_len + 80)
    end

    local ff_gone = false
    if not skip_ff and not _isDefunctFiveFilters(ft_base_url) then
        local ff_html, ff_err = _fetchViaFiveFilters(article_url, ft_base_url)
        if isBetterHtml(ff_html) then
            return ff_html, nil, "fivefilters", false
        end
        if ff_err == "ff_gone" then
            ff_gone = true
        end
        logger.dbg("QuickRSS: FiveFilters skipped/failed (", ff_err, "), trying direct fetch:", article_url)
    end

    -- Direct page fetch + lightweight Lua article extractor
    local page_html, page_err, final_url = _fetchRaw(article_url)
    if not page_html then
        logger.warn("QuickRSS direct full-text fetch failed:", article_url, page_err)
        return nil, nil, nil, ff_gone
    end

    local extracted, og_img = Parser.extractArticleHtml(page_html, final_url or article_url)
    if isBetterHtml(extracted) then
        return extracted, og_img, "direct", ff_gone
    end
    return nil, og_img, nil, ff_gone
end

-- ── fetchAll ──────────────────────────────────────────────────────────────────
-- Fetch every feed sequentially (inside a single runWhenOnline call so the
-- WiFi dialog appears at most once).
-- opts:
--   feed_meta        table   { [url] = { etag, last_modified, last_fetched_at } }
--   cached_articles  table   previous articles list (used when a feed returns 304)
-- Calls on_success(articles, errors, stats) or on_error(message).
function Parser.fetchAll(feeds, on_success, on_error, on_progress, on_status, cached_by_link, opts)
    local UIManager = require("ui/uimanager")
    opts = opts or {}
    local feed_meta = opts.feed_meta or {}
    local cached_articles = opts.cached_articles or {}

    -- Group previously cached articles by feed source name for instant 304 reuse.
    local cached_by_source = {}
    for _, art in ipairs(cached_articles) do
        local src = art.source
        if src then
            if not cached_by_source[src] then cached_by_source[src] = {} end
            table.insert(cached_by_source[src], art)
        end
    end

    local function _doFetch()
        local art_settings = Config.getArticleSettings()
        local limit = art_settings.items_per_feed or 20
        local now = os.time()

        local all_articles = {}
        local errors       = {}
        local stats = {
            feeds_ok    = 0,
            feeds_304   = 0,
            feeds_err   = 0,
            ft_ok       = 0,
            ft_direct   = 0,
            ft_failed   = 0,
            ft_reused   = 0,
            ft_skipped  = 0,
        }

        -- ── Phase 1: fetch and parse every feed ──────────────────────────────
        for i, feed in ipairs(feeds) do
            if on_progress then on_progress(feed.name, i, #feeds) end
            local url = feed.url:match("^https?://") and feed.url
                        or ("https://" .. feed.url)
            logger.info("QuickRSS fetching:", url)

            local meta = feed_meta[url]
            -- Only send conditional validators if we actually have cached items for this feed
            local can_use_304 = cached_by_source[feed.name] and #cached_by_source[feed.name] > 0
            local res, err = _fetchFeed(url, can_use_304 and meta or nil)
            if not res then
                logger.warn("QuickRSS fetch failed for", feed.name, ":", err)
                table.insert(errors, feed.name .. ": " .. tostring(err))
                stats.feeds_err = stats.feeds_err + 1
                -- Keep cached articles for a temporarily failing feed so they aren't lost
                if can_use_304 then
                    for _, art in ipairs(cached_by_source[feed.name]) do
                        table.insert(all_articles, art)
                    end
                end
            elseif res.not_modified then
                logger.info("QuickRSS 304 Not Modified:", feed.name)
                stats.feeds_304 = stats.feeds_304 + 1
                feed_meta[url] = {
                    etag            = (res.headers and res.headers["etag"]) or (meta and meta.etag),
                    last_modified   = (res.headers and res.headers["last-modified"]) or (meta and meta.last_modified),
                    last_fetched_at = now,
                }
                for _, art in ipairs(cached_by_source[feed.name]) do
                    table.insert(all_articles, art)
                end
            else
                logger.info("QuickRSS fetch OK:", feed.name, #res.body, "bytes")
                local result, parse_err = Parser.parse(res.body)
                if not result then
                    logger.warn("QuickRSS parse error for", feed.name, ":", parse_err)
                    table.insert(errors, feed.name .. ": " .. tostring(parse_err))
                    stats.feeds_err = stats.feeds_err + 1
                    if can_use_304 then
                        for _, art in ipairs(cached_by_source[feed.name]) do
                            table.insert(all_articles, art)
                        end
                    end
                else
                    stats.feeds_ok = stats.feeds_ok + 1
                    feed_meta[url] = {
                        etag            = res.headers and res.headers["etag"],
                        last_modified   = res.headers and res.headers["last-modified"],
                        last_fetched_at = now,
                    }
                    while #result.articles > limit do
                        table.remove(result.articles)
                    end
                    for _, article in ipairs(result.articles) do
                        article.source = feed.name
                        -- Carry over cached state for EVERY already-known article,
                        -- even if full-text is off or content already has localized images.
                        local cached = (article.link ~= "" and cached_by_link) and cached_by_link[article.link]
                        if cached then
                            article.fetched_at            = cached.fetched_at
                            article.read                  = cached.read
                            article.saved                 = cached.saved
                            article.fulltext_attempted_at = cached.fulltext_attempted_at
                            article.fulltext_source       = cached.fulltext_source
                            if not article.image_url then
                                article.image_url = cached.image_url
                            end
                            -- Preserve cached HTML if it was enriched OR already has localized images
                            -- (prevents re-downloading inline images for unchanged articles).
                            local cached_has_local = cached.content
                                and (cached.content:find('[Ss][Rr][Cc]%s*=%s*"[^"/]+%.%a+"')
                                  or cached.content:find("[Ss][Rr][Cc]%s*=%s*'[^'/]+%.%a+'"))
                            if cached.fulltext_source == "fivefilters"
                            or cached.fulltext_source == "direct"
                            or cached_has_local
                            or (_plainLength(cached.content) >= FULLTEXT_MIN_LENGTH
                                and _plainLength(cached.content) >= _plainLength(article.content)) then
                                article.content   = cached.content
                                article.full_text = cached.full_text
                                article.snippet   = cached.snippet
                            end
                        end
                        table.insert(all_articles, article)
                    end
                end
            end
        end

        -- ── Phase 2: enrich thin/truncated articles automatically only in "auto" mode ──
        local needs_ft = {}
        if art_settings.fulltext_mode == "auto" then
            for _, art in ipairs(all_articles) do
                if art.link and art.link ~= "" and art.link:match("^https?://") then
                    local already_enriched = (art.fulltext_source == "fivefilters"
                                           or art.fulltext_source == "direct")
                    local recently_tried = art.fulltext_attempted_at
                        and (now - art.fulltext_attempted_at) < FULLTEXT_RETRY_TTL
                    if already_enriched then
                        stats.ft_reused = stats.ft_reused + 1
                    elseif recently_tried then
                        stats.ft_skipped = stats.ft_skipped + 1
                    elseif _plainLength(art.content) < FULLTEXT_MIN_LENGTH
                        or _isTruncated(art.content)
                        or _isUnformattedWallOfText(art.content) then
                        table.insert(needs_ft, art)
                    end
                end
            end
        end

        if #needs_ft > 0 then
            local ft_url = art_settings.fulltext_url
            local skip_ff = false
            for j, art in ipairs(needs_ft) do
                if on_status then
                    on_status("Fetching full text " .. j .. "/" .. #needs_ft
                              .. "\n(" .. (art.source or "") .. ")\n"
                              .. TextUtil.truncUtf8(art.title or "", 40))
                end
                logger.info("QuickRSS full-text fetch:", art.link)
                local cur_len = _plainLength(art.content)
                local is_unformatted = _isUnformattedWallOfText(art.content)
                local full_html, og_img, src, ff_gone = _fetchFullTextWithFallback(
                    art.link, ft_url, cur_len, skip_ff, is_unformatted)
                if ff_gone then skip_ff = true end
                art.fulltext_attempted_at = now
                if full_html then
                    art.content         = full_html
                    art.fulltext_source = src
                    local plain = TextUtil.htmlToText(full_html)
                    art.full_text = plain
                    art.snippet   = TextUtil.truncUtf8(plain:gsub("\n+", " "), 300)
                    if src == "direct" then
                        stats.ft_direct = stats.ft_direct + 1
                    else
                        stats.ft_ok = stats.ft_ok + 1
                    end
                    if not art.image_url then
                        art.image_url = og_img
                            or full_html:match('<img[^>]+src%s*=%s*"(https?://[^"]+)"')
                            or full_html:match("<img[^>]+src%s*=%s*'(https?://[^']+)'")
                    end
                else
                    art.fulltext_source = "failed"
                    stats.ft_failed = stats.ft_failed + 1
                    if not art.image_url and og_img then
                        art.image_url = og_img
                    end
                end
            end
        end

        if #all_articles == 0 and #errors > 0 then
            if on_error then on_error(table.concat(errors, "\n")) end
        else
            if on_success then on_success(all_articles, errors, stats) end
        end
    end

    if NetworkMgr:isConnected() then
        _doFetch()
    else
        NetworkMgr:runWhenOnline(function()
            UIManager:nextTick(function()
                for i = #UIManager._window_stack, 1, -1 do
                    local w = UIManager._window_stack[i]
                    if w and w.widget and w.widget.tag == "NetworkMgr" then
                        UIManager:close(w.widget)
                        break
                    end
                end
                _doFetch()
            end)
        end)
    end
end

-- Return true when an article appears to benefit from on-demand full-text fetch.
function Parser.needsFullText(art)
    if not art or not art.link or not art.link:match("^https?://") then
        return false
    end
    if art.fulltext_source == "fivefilters" or art.fulltext_source == "direct" then
        return false
    end
    return _plainLength(art.content) < FULLTEXT_MIN_LENGTH
        or _isTruncated(art.content)
        or _isUnformattedWallOfText(art.content)
end

-- Fetch full-text HTML for a single article on demand (used by the reader button
-- and article context menu). Prompts for WiFi via NetworkMgr if offline.
-- Calls on_success(article, source_tag) or on_error(reason).
function Parser.fetchArticleFullText(art, on_success, on_error)
    local UIManager = require("ui/uimanager")
    if not art or not art.link or not art.link:match("^https?://") then
        if on_error then on_error("no_valid_url") end
        return
    end

    local function _run()
        local art_settings = Config.getArticleSettings()
        local cur_len = _plainLength(art.content)
        local is_unformatted = _isUnformattedWallOfText(art.content)
        -- For an explicit user tap, ignore the previous-attempt TTL and retry.
        local full_html, og_img, src = _fetchFullTextWithFallback(
            art.link, art_settings.fulltext_url, cur_len, false, is_unformatted)
        art.fulltext_attempted_at = os.time()
        if full_html then
            art.content         = full_html
            art.fulltext_source = src
            local plain = TextUtil.htmlToText(full_html)
            art.full_text = plain
            art.snippet   = TextUtil.truncUtf8(plain:gsub("\n+", " "), 300)
            if not art.image_url then
                art.image_url = og_img
                    or full_html:match('<img[^>]+src%s*=%s*"(https?://[^"]+)"')
                    or full_html:match("<img[^>]+src%s*=%s*'(https?://[^']+)'")
            end
            if on_success then on_success(art, src) end
        else
            art.fulltext_source = "failed"
            if not art.image_url and og_img then
                art.image_url = og_img
            end
            if on_error then on_error("extraction_failed") end
        end
    end

    if NetworkMgr:isConnected() then
        _run()
    else
        NetworkMgr:runWhenOnline(function()
            UIManager:nextTick(function()
                for i = #UIManager._window_stack, 1, -1 do
                    local w = UIManager._window_stack[i]
                    if w and w.widget and w.widget.tag == "NetworkMgr" then
                        UIManager:close(w.widget)
                        break
                    end
                end
                _run()
            end)
        end)
    end
end

-- ── parse helpers ─────────────────────────────────────────────────────────────

local function firstImageUrl(html)
    if not html then return nil end
    return html:match('<img[^>]+src%s*=%s*"(https?://[^"]+)"')
        or html:match("<img[^>]+src%s*=%s*'(https?://[^']+)'")
end

local function extractThumbnailUrl(raw, content)
    local mt = raw["media:thumbnail"]
    if type(mt) == "table" and mt._attr and mt._attr.url then
        return mt._attr.url
    end
    local mc = raw["media:content"]
    if type(mc) == "table" then
        if mc._attr and mc._attr.url then
            local med  = mc._attr.medium or ""
            local mime = mc._attr.type   or ""
            if med == "image" or mime:match("^image/") then
                return mc._attr.url
            end
        elseif mc[1] then
            for _, item in ipairs(mc) do
                if type(item) == "table" and item._attr and item._attr.url then
                    local med  = item._attr.medium or ""
                    local mime = item._attr.type   or ""
                    if med == "image" or mime:match("^image/") then
                        return item._attr.url
                    end
                end
            end
        end
    end
    local enc = raw.enclosure
    if type(enc) == "table" and enc._attr and enc._attr.url then
        if (enc._attr.type or ""):match("^image/") then
            return enc._attr.url
        end
    end
    return firstImageUrl(content)
end

local function toStr(v)
    if type(v) == "string" then return v end
    if type(v) == "table"  then return toStr(v[1]) end
    return ""
end

local function toArray(v)
    if type(v) ~= "table" then return {} end
    if v[1] ~= nil then return v end
    return { v }
end

local function nonEmpty(a, b)
    local sa = toStr(a)
    if sa ~= "" then return sa end
    return toStr(b)
end

-- ── parse ─────────────────────────────────────────────────────────────────────
function Parser.parse(raw_xml)
    local xmlParser   = require("modules/lib/xml").xmlParser
    local treeHandler = require("modules/lib/handler").simpleTreeHandler

    raw_xml = raw_xml:gsub("^\xef\xbb\xbf", "", 1)

    local handler = treeHandler()
    local ok, err = pcall(function()
        xmlParser(handler):parse(raw_xml)
    end)
    if not ok then
        logger.warn("QuickRSS XML parse error:", err)
        return nil, tostring(err)
    end

    local tree = handler.root
    local feed_title, raw_items, is_atom

    if tree.rss and tree.rss.channel then
        local ch   = tree.rss.channel
        feed_title = toStr(ch.title)
        raw_items  = toArray(ch.item)
    elseif tree.feed then
        is_atom    = true
        feed_title = toStr(tree.feed.title)
        raw_items  = toArray(tree.feed.entry)
    elseif tree["rdf:RDF"] then
        -- Basic RSS 1.0 / RDF support (e.g. older French/SPIP feeds)
        local rdf  = tree["rdf:RDF"]
        feed_title = rdf.channel and toStr(rdf.channel.title) or ""
        raw_items  = toArray(rdf.item)
    else
        return nil, "Unrecognised feed format"
    end

    logger.info("QuickRSS parsed feed:", feed_title, "items:", #raw_items)

    local articles = {}
    for _, raw in ipairs(raw_items) do
        local title, link, content

        if is_atom then
            title = toStr(raw.title)
            if type(raw.link) == "table" then
                if raw.link._attr then
                    link = raw.link._attr.href or ""
                elseif raw.link[1] then
                    link = ""
                    for _, l in ipairs(raw.link) do
                        if type(l) == "table" and l._attr then
                            if l._attr.rel == "alternate" or not l._attr.rel then
                                link = l._attr.href or ""
                                break
                            end
                        end
                    end
                    if link == "" and type(raw.link[1]) == "table"
                                  and raw.link[1]._attr then
                        link = raw.link[1]._attr.href or ""
                    end
                else
                    link = ""
                end
            else
                link = toStr(raw.link)
            end
            content = nonEmpty(raw.content, raw.summary)
        else
            title = toStr(raw.title)
            link  = nonEmpty(raw.link, raw.guid)
            content = nonEmpty(raw["content:encoded"], raw.description)
        end

        local date = is_atom
            and nonEmpty(raw.published, raw.updated)
            or  nonEmpty(raw.pubDate, raw["dc:date"])

        title = TextUtil.decodeEntities(title)
        title = TextUtil.truncUtf8(title, 250)

        local plain = TextUtil.htmlToText(content)
        table.insert(articles, {
            title     = title,
            link      = link,
            date      = date,
            snippet   = TextUtil.truncUtf8(plain:gsub("\n+", " "), 300),
            full_text = plain,
            content   = content,
            image_url = extractThumbnailUrl(raw, content),
        })
    end

    return { feed_title = feed_title, articles = articles }, nil
end

return Parser
