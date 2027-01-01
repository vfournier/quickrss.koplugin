-- QuickRSS: Inoreader Pro two-way sync orchestrator
-- Replaces sequential RSS polling with a single batched push (Zone 2) followed
-- by 1–3 JSON stream pulls (Zone 1), preserving folders/categories and
-- Inoreader Intelligence AI summaries.

local Client     = require("modules/data/inoreader_client")
local Config     = require("modules/data/config")
local logger     = require("logger")
local NetworkMgr = require("ui/network/manager")
local Queue      = require("modules/data/inoreader_queue")
local TextUtil   = require("modules/data/text_util")

local Inoreader = {}

local READING_LIST = "user/-/state/com.google/reading-list"
local STARRED_LIST = "user/-/state/com.google/starred"
local BATCH_SIZE   = 50

local function firstImageUrl(html)
    if not html then return nil end
    return html:match('<[Ii][Mm][Gg][^>]+[Ss][Rr][Cc]%s*=%s*"(https?://[^"]+)"')
        or html:match("<[Ii][Mm][Gg][^>]+[Ss][Rr][Cc]%s*=%s*'(https?://[^']+)'")
end

local function extractLink(item)
    if type(item.canonical) == "table" and item.canonical[1] and item.canonical[1].href then
        return item.canonical[1].href
    end
    if type(item.alternate) == "table" and item.alternate[1] and item.alternate[1].href then
        return item.alternate[1].href
    end
    return ""
end

local function toIsoDate(published)
    local ts = tonumber(published)
    if not ts then return "" end
    return os.date("!%Y-%m-%dT%H:%M:%SZ", ts)
end

local function parseCategories(cats)
    local folders = {}
    local is_read = false
    local is_starred = false
    if type(cats) == "table" then
        for _, c in ipairs(cats) do
            if type(c) == "string" then
                if c:match("/state/com%.google/read$") then
                    is_read = true
                elseif c:match("/state/com%.google/starred$") then
                    is_starred = true
                else
                    local label = c:match("^user/[^/]+/label/(.+)$")
                    if label and label ~= "" then
                        table.insert(folders, label)
                    end
                end
            end
        end
    end
    table.sort(folders)
    return folders, is_read, is_starred
end

local function extractSummaries(raw_summaries)
    if type(raw_summaries) ~= "table" or #raw_summaries == 0 then return nil end
    local out = {}
    for _, s in ipairs(raw_summaries) do
        if type(s) == "table" and type(s.summary) == "string" and s.summary ~= "" then
            table.insert(out, {
                id          = s.id,
                prompt_name = (type(s.prompt_name) == "string" and s.prompt_name ~= "")
                    and s.prompt_name or "AI Summary",
                summary     = s.summary,
            })
        end
    end
    return (#out > 0) and out or nil
end

-- Convert a single Inoreader stream item JSON table to a QuickRSS article table.
function Inoreader.itemToArticle(item)
    local title = TextUtil.truncUtf8(TextUtil.decodeEntities(item.title or ""), 250)
    local link  = extractLink(item)
    local content = (type(item.summary) == "table" and item.summary.content) or ""
    local plain = TextUtil.htmlToText(content)
    local folders, is_read, is_starred = parseCategories(item.categories)
    local source = (type(item.origin) == "table" and item.origin.title) or ""
    local ino_id = Queue.shortId(item.id or "")

    return {
        title        = title,
        link         = link,
        date         = toIsoDate(item.published),
        snippet      = TextUtil.truncUtf8(plain:gsub("\n+", " "), 300),
        full_text    = plain,
        content      = content,
        image_url    = firstImageUrl(content),
        source       = source,
        category     = folders[1],
        categories   = (#folders > 0) and folders or nil,
        read         = is_read,
        saved        = is_starred,
        inoreader_id = ino_id,
        summaries    = extractSummaries(item.summaries),
    }
end

local function pushBatch(ids, send_fn, kind, expected_op, errors, stats_key, stats)
    local i = 1
    while i <= #ids do
        local chunk = {}
        for j = i, math.min(#ids, i + BATCH_SIZE - 1) do
            table.insert(chunk, ids[j])
        end
        local ok, err = send_fn(chunk)
        if ok then
            Queue.clearItems(kind, chunk, expected_op)
            stats[stats_key] = (stats[stats_key] or 0) + #chunk
        else
            table.insert(errors, "Inoreader push (" .. expected_op .. "): " .. tostring(err))
            return false
        end
        i = i + BATCH_SIZE
    end
    return true
end

-- Flush all pending local read/unread/star/unstar operations to Inoreader (Zone 2).
function Inoreader.flushQueue(stats, errors)
    local pending = Queue.getPending()
    if #pending.mark_read > 0 then
        pushBatch(pending.mark_read, Client.markReadBatch, "read", "read", errors, "ino_pushed", stats)
    end
    if #pending.star > 0 then
        pushBatch(pending.star, function(c) return Client.starBatch(c, true) end,
            "star", "star", errors, "ino_pushed", stats)
    end
    if #pending.unstar > 0 then
        pushBatch(pending.unstar, function(c) return Client.starBatch(c, false) end,
            "star", "unstar", errors, "ino_pushed", stats)
    end
    -- Mark unread must be sent one item per request per Inoreader API docs
    for _, id in ipairs(pending.mark_unread) do
        local ok, err = Client.markUnread(id)
        if ok then
            Queue.clearItems("read", { id }, "unread")
            stats.ino_pushed = (stats.ino_pushed or 0) + 1
        else
            table.insert(errors, "Inoreader push (unread): " .. tostring(err))
            break
        end
    end
end

-- Pull unread articles (+ starred) and merge with cached data.
-- Calls on_success(articles, errors, stats) or on_error(err_string).
function Inoreader.sync(cached_by_link, cached_by_id, on_success, on_error, on_status)
    if not Client.isConfigured() then
        if on_error then
            on_error("Inoreader not configured.\nRun scripts/inoreader_auth.py on your computer and copy inoreader.lua to koreader/quickrss/.")
        end
        return
    end

    local function _doSync()
        local art_settings = Config.getArticleSettings()
        local max_items = math.max(20, tonumber(art_settings.inoreader_max_items) or 100)
        local errors = {}
        local stats = {
            ino_mode   = true,
            ino_pushed = 0,
            ino_pulled = 0,
            feeds_ok   = 1,
            feeds_err  = 0,
        }

        -- Phase 1: push queued offline changes first so iPhone/iPad and pull agree
        if Queue.count() > 0 then
            if on_status then on_status("Syncing reading status to Inoreader…") end
            Inoreader.flushQueue(stats, errors)
        end

        -- Phase 2: pull unread articles from reading-list (with summaries=1)
        local articles = {}
        local seen_ids = {}
        local continuation = nil
        local page = 0

        while #articles < max_items do
            page = page + 1
            if on_status then
                on_status("Syncing Inoreader unread…\n(page " .. page .. ")")
            end
            local want = math.min(100, max_items - #articles)
            local data, err = Client.fetchStream(READING_LIST, {
                n            = want,
                exclude_read = true,
                summaries    = true,
                continuation = continuation,
            })
            if not data then
                if #articles == 0 then
                    if on_error then on_error(tostring(err)) end
                    return
                end
                table.insert(errors, tostring(err))
                break
            end

            local items = data.items or {}
            for _, item in ipairs(items) do
                local art = Inoreader.itemToArticle(item)
                local key = art.inoreader_id or art.link
                if key and not seen_ids[key] then
                    seen_ids[key] = true
                    table.insert(articles, art)
                end
            end

            continuation = data.continuation
            if not continuation or continuation == "" or #items == 0 then
                break
            end
        end

        -- Phase 3: also fetch starred items (1 call, max 50) so Saved stays synced
        if on_status then on_status("Syncing Inoreader starred…") end
        local starred_data, starred_err = Client.fetchStream(STARRED_LIST, {
            n            = 50,
            exclude_read = false,
            summaries    = true,
        })
        if starred_data and starred_data.items then
            for _, item in ipairs(starred_data.items) do
                local art = Inoreader.itemToArticle(item)
                art.saved = true
                local key = art.inoreader_id or art.link
                if key and not seen_ids[key] then
                    seen_ids[key] = true
                    table.insert(articles, art)
                end
            end
        elseif starred_err then
            logger.warn("QuickRSS Inoreader starred sync failed:", starred_err)
            table.insert(errors, "Starred: " .. tostring(starred_err))
        end

        -- Preserve cached thumbnails, localized HTML, full-text state, fetched_at, and summaries
        for _, art in ipairs(articles) do
            local cached = (art.inoreader_id and cached_by_id and cached_by_id[art.inoreader_id])
                or (art.link ~= "" and cached_by_link and cached_by_link[art.link])
            if cached then
                art.fetched_at            = cached.fetched_at
                art.fulltext_attempted_at = cached.fulltext_attempted_at
                art.fulltext_source       = cached.fulltext_source
                if not art.image_url then art.image_url = cached.image_url end
                if not art.summaries and cached.summaries then
                    art.summaries = cached.summaries
                end
                local cached_has_local = cached.content
                    and (cached.content:find('[Ss][Rr][Cc]%s*=%s*"[^"/]+%.%a+"')
                      or cached.content:find("[Ss][Rr][Cc]%s*=%s*'[^'/]+%.%a+'"))
                if cached.fulltext_source == "fivefilters"
                or cached.fulltext_source == "direct"
                or cached_has_local then
                    art.content   = cached.content
                    art.full_text = cached.full_text
                    art.snippet   = cached.snippet
                end
            end
        end

        -- If any local read/star ops failed to push, keep their local state
        local still_pending = Queue.getPending()
        local pend_read, pend_unread, pend_star, pend_unstar = {}, {}, {}, {}
        for _, id in ipairs(still_pending.mark_read) do pend_read[id] = true end
        for _, id in ipairs(still_pending.mark_unread) do pend_unread[id] = true end
        for _, id in ipairs(still_pending.star) do pend_star[id] = true end
        for _, id in ipairs(still_pending.unstar) do pend_unstar[id] = true end
        for _, art in ipairs(articles) do
            if art.inoreader_id then
                if pend_read[art.inoreader_id]   then art.read  = true end
                if pend_unread[art.inoreader_id] then art.read  = false end
                if pend_star[art.inoreader_id]   then art.saved = true end
                if pend_unstar[art.inoreader_id] then art.saved = false end
            end
        end

        stats.ino_pulled = #articles
        stats.quota = Client.getQuota()
        if on_success then on_success(articles, errors, stats) end
    end

    if NetworkMgr:isConnected() then
        _doSync()
    else
        local UIManager = require("ui/uimanager")
        NetworkMgr:runWhenOnline(function()
            UIManager:nextTick(function()
                for i = #UIManager._window_stack, 1, -1 do
                    local w = UIManager._window_stack[i]
                    if w and w.widget and w.widget.tag == "NetworkMgr" then
                        UIManager:close(w.widget)
                        break
                    end
                end
                _doSync()
            end)
        end)
    end
end

return Inoreader
