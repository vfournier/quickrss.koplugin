-- QuickRSS: Inoreader REST API Client
-- Implements OAuth 2.0 token refresh, Zone 1 stream reading (with summaries=1),
-- Zone 2 tag mutations (edit-tag), and rate-limit header tracking.
--
-- API docs: https://www.inoreader.com/developers/

local Config = require("modules/data/config")
local Http   = require("modules/data/http")
local json   = require("json")
local logger = require("logger")
local util   = require("util")

local Client = {}

local BASE_URL   = "https://www.inoreader.com/reader/api/0"
local TOKEN_URL  = "https://www.inoreader.com/oauth2/token"

local TAG_READ    = "user/-/state/com.google/read"
local TAG_STARRED = "user/-/state/com.google/starred"

local BLOCK_TIMEOUT = 8
local TOTAL_TIMEOUT = 25
local MAX_API_BYTES = 4 * 1024 * 1024  -- 4 MB JSON cap

local _quota = {
    zone1_usage = nil,
    zone1_limit = nil,
    zone2_usage = nil,
    zone2_limit = nil,
    reset_after = nil,
}

local function updateQuota(headers)
    if not headers then return end
    if headers["x-reader-zone1-usage"] then
        _quota.zone1_usage = tonumber(headers["x-reader-zone1-usage"])
    end
    if headers["x-reader-zone1-limit"] then
        _quota.zone1_limit = tonumber(headers["x-reader-zone1-limit"])
    end
    if headers["x-reader-zone2-usage"] then
        _quota.zone2_usage = tonumber(headers["x-reader-zone2-usage"])
    end
    if headers["x-reader-zone2-limit"] then
        _quota.zone2_limit = tonumber(headers["x-reader-zone2-limit"])
    end
    if headers["x-reader-limits-reset-after"] then
        _quota.reset_after = tonumber(headers["x-reader-limits-reset-after"])
    end
end

function Client.getQuota()
    return {
        zone1_usage = _quota.zone1_usage,
        zone1_limit = _quota.zone1_limit,
        zone2_usage = _quota.zone2_usage,
        zone2_limit = _quota.zone2_limit,
        reset_after = _quota.reset_after,
    }
end

local function enc(s)
    return util.urlEncode(tostring(s or ""))
end

local function encodeForm(pairs_list)
    local parts = {}
    for _, kv in ipairs(pairs_list) do
        parts[#parts + 1] = enc(kv[1]) .. "=" .. enc(kv[2])
    end
    return table.concat(parts, "&")
end

-- Check whether OAuth credentials are present.
function Client.isConfigured()
    local auth = Config.getInoreaderAuth()
    return auth.client_id ~= ""
        and auth.client_secret ~= ""
        and auth.refresh_token ~= ""
end

-- Refresh the OAuth 2.0 access token using the stored refresh token.
-- Returns (auth, nil) on success, or (nil, err_string) on failure.
function Client.refreshToken()
    local auth = Config.getInoreaderAuth()
    if auth.client_id == "" or auth.client_secret == "" or auth.refresh_token == "" then
        return nil, "Inoreader credentials missing (see scripts/inoreader_auth.py)"
    end

    local body = encodeForm({
        { "client_id",     auth.client_id },
        { "client_secret", auth.client_secret },
        { "grant_type",    "refresh_token" },
        { "refresh_token", auth.refresh_token },
    })

    local resp, err = Http.post(TOKEN_URL, body, {
        block_timeout = BLOCK_TIMEOUT,
        total_timeout = TOTAL_TIMEOUT,
        max_bytes     = 64 * 1024,
        accept        = "application/json",
    })
    if not resp then
        return nil, "token refresh failed: " .. tostring(err)
    end
    if resp.status ~= 200 then
        return nil, "token refresh HTTP " .. tostring(resp.status)
    end

    local ok, data = pcall(json.decode, resp.body)
    if not ok or type(data) ~= "table" or not data.access_token then
        return nil, "invalid token response from Inoreader"
    end

    auth.access_token = data.access_token
    if data.refresh_token and data.refresh_token ~= "" then
        auth.refresh_token = data.refresh_token
    end
    auth.expires_at = os.time() + (tonumber(data.expires_in) or 86400)
    Config.saveInoreaderAuth(auth)
    logger.info("QuickRSS Inoreader: access token refreshed")
    return auth, nil
end

local function ensureToken()
    local auth = Config.getInoreaderAuth()
    if auth.access_token ~= "" and auth.expires_at > (os.time() + 60) then
        return auth, nil
    end
    return Client.refreshToken()
end

local function authRequest(method, url, opts, retried)
    opts = opts or {}
    local auth, auth_err = ensureToken()
    if not auth then return nil, auth_err end

    local headers = {}
    if opts.headers then
        for k, v in pairs(opts.headers) do headers[k] = v end
    end
    headers["Authorization"] = "Bearer " .. auth.access_token

    local req_opts = {
        block_timeout = opts.block_timeout or BLOCK_TIMEOUT,
        total_timeout = opts.total_timeout or TOTAL_TIMEOUT,
        max_bytes     = opts.max_bytes or MAX_API_BYTES,
        headers       = headers,
        accept        = opts.accept or "application/json",
    }

    local resp, err
    if method == "POST" then
        resp, err = Http.post(url, opts.body or "", req_opts)
    else
        resp, err = Http.get(url, req_opts)
    end

    if not resp then
        return nil, err
    end

    updateQuota(resp.headers)

    -- Retry once after refreshing token on HTTP 401
    if resp.status == 401 and not retried then
        logger.dbg("QuickRSS Inoreader: 401 received, refreshing token and retrying")
        local _, ref_err = Client.refreshToken()
        if ref_err then return nil, ref_err end
        return authRequest(method, url, opts, true)
    end

    if resp.status == 429 then
        return nil, "Inoreader rate limit reached (HTTP 429)"
    end
    if resp.status ~= 200 then
        return nil, "Inoreader HTTP " .. tostring(resp.status)
    end

    return resp, nil
end

-- Fetch articles from a stream (Zone 1).
-- opts:
--   n             number   max items (1..100, default 100)
--   exclude_read  boolean  set xt=read
--   continuation  string   pagination token
--   summaries     boolean  include Inoreader Intelligence summaries (default true)
-- Returns (decoded_json_table, nil) or (nil, err_string).
function Client.fetchStream(stream_id, opts)
    opts = opts or {}
    local n = math.max(1, math.min(100, tonumber(opts.n) or 100))
    local query = {
        { "n", tostring(n) },
    }
    if opts.exclude_read then
        table.insert(query, { "xt", TAG_READ })
    end
    if opts.summaries ~= false then
        table.insert(query, { "summaries", "1" })
    end
    if opts.continuation and opts.continuation ~= "" then
        table.insert(query, { "c", opts.continuation })
    end

    local url = BASE_URL .. "/stream/contents/" .. enc(stream_id) .. "?" .. encodeForm(query)
    local resp, err = authRequest("GET", url)
    if not resp then return nil, err end

    local ok, data = pcall(json.decode, resp.body)
    if not ok or type(data) ~= "table" then
        return nil, "invalid JSON from Inoreader stream/contents"
    end
    return data, nil
end

-- Low-level Zone 2 edit-tag POST with repeated `i=` item IDs.
function Client.editTag(item_ids, add_tag, remove_tag)
    if not item_ids or #item_ids == 0 then return true, nil end
    local form = {}
    if add_tag and add_tag ~= "" then
        table.insert(form, { "a", add_tag })
    end
    if remove_tag and remove_tag ~= "" then
        table.insert(form, { "r", remove_tag })
    end
    for _, id in ipairs(item_ids) do
        table.insert(form, { "i", id })
    end
    local resp, err = authRequest("POST", BASE_URL .. "/edit-tag", {
        body   = encodeForm(form),
        accept = "text/plain, */*",
    })
    if not resp then return false, err end
    return true, nil
end

-- Mark multiple articles as read in batched requests (Zone 2).
function Client.markReadBatch(ids)
    return Client.editTag(ids, TAG_READ, nil)
end

-- Per Inoreader API docs, removing the read tag should be sent one article per request
-- so articles older than 30 days are reliably marked unread.
function Client.markUnread(id)
    return Client.editTag({ id }, nil, TAG_READ)
end

-- Star or unstar multiple articles in one request (Zone 2).
function Client.starBatch(ids, starred)
    if starred then
        return Client.editTag(ids, TAG_STARRED, nil)
    else
        return Client.editTag(ids, nil, TAG_STARRED)
    end
end

Client.TAG_READ    = TAG_READ
Client.TAG_STARRED = TAG_STARRED

return Client
