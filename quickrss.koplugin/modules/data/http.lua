-- QuickRSS: Shared HTTP/HTTPS client
-- Supports both http:// and https://, relative & cross-scheme redirects,
-- conditional GET headers (ETag / Last-Modified), strict timeouts that are
-- always restored via pcall, and streaming size limits to protect low-RAM
-- e-readers (such as Kobo devices).

local TextUtil = require("modules/data/text_util")

local Http = {}

local DEFAULT_USER_AGENT = "Mozilla/5.0 (compatible; QuickRSS-KOReader/0.3)"
local DEFAULT_MAX_REDIRECTS = 5
local DEFAULT_BLOCK_TIMEOUT = 8
local DEFAULT_TOTAL_TIMEOUT = 20

-- Normalise HTTP response headers to lowercase keys.
local function normaliseHeaders(headers)
    local out = {}
    if type(headers) ~= "table" then return out end
    for k, v in pairs(headers) do
        if type(k) == "string" then
            out[k:lower()] = v
        end
    end
    return out
end

-- Build a table sink that aborts early if total received bytes exceed max_bytes.
local function makeBoundedSink(chunks, max_bytes)
    local total = 0
    return function(chunk, err)
        if chunk == nil then
            return 1
        end
        total = total + #chunk
        if max_bytes and total > max_bytes then
            return nil, "response too large"
        end
        chunks[#chunks + 1] = chunk
        return 1
    end
end

local function isRedirect(code)
    return code == 301 or code == 302 or code == 303
        or code == 307 or code == 308
end

-- Perform a GET request.
-- opts:
--   block_timeout   number   per-block socket timeout in seconds
--   total_timeout   number   total request timeout in seconds
--   max_redirects   number   redirect hop limit (default 5)
--   max_bytes       number   optional response body cap (bytes)
--   headers         table    extra request headers
--   etag            string   optional If-None-Match value
--   last_modified   string   optional If-Modified-Since value
--   accept          string   optional Accept header
-- Returns (response, nil) on HTTP response (200/304/4xx/5xx) or (nil, err)
-- on network/timeout/redirect/size failure.
-- response = { status = number, body = string, headers = table,
--              final_url = string, status_line = string|nil }
function Http.get(url, opts)
    opts = opts or {}
    if type(url) ~= "string" or url == "" then
        return nil, "empty url"
    end

    local ltn12      = require("ltn12")
    local socketutil = require("socketutil")
    local http_mod   = require("socket.http")
    local https_mod  = require("ssl.https")

    local block_timeout = opts.block_timeout or DEFAULT_BLOCK_TIMEOUT
    local total_timeout = opts.total_timeout or DEFAULT_TOTAL_TIMEOUT
    local max_redirects = opts.max_redirects or DEFAULT_MAX_REDIRECTS
    local max_bytes     = opts.max_bytes

    local req_headers = {
        ["User-Agent"]      = DEFAULT_USER_AGENT,
        ["Accept-Encoding"] = "identity",
    }
    if opts.accept then
        req_headers["Accept"] = opts.accept
    end
    if opts.etag and opts.etag ~= "" then
        req_headers["If-None-Match"] = opts.etag
    end
    if opts.last_modified and opts.last_modified ~= "" then
        req_headers["If-Modified-Since"] = opts.last_modified
    end
    if opts.headers then
        for k, v in pairs(opts.headers) do
            req_headers[k] = v
        end
    end

    local current_url = url
    for _ = 0, max_redirects do
        local scheme = current_url:match("^(https?)://")
        if not scheme then
            return nil, "unsupported URL scheme: " .. tostring(current_url)
        end
        local mod = (scheme == "https") and https_mod or http_mod
        local chunks = {}
        local sink = max_bytes
            and makeBoundedSink(chunks, max_bytes)
            or  ltn12.sink.table(chunks)

        -- Always reset socket timeouts even if LuaSocket/LuaSec throws.
        socketutil:set_timeout(block_timeout, total_timeout)
        local call_ok, req_ok, code, raw_headers, status_line = pcall(mod.request, {
            url      = current_url,
            method   = "GET",
            headers  = req_headers,
            sink     = sink,
            redirect = false,
        })
        socketutil:reset_timeout()

        if not call_ok then
            return nil, "request error: " .. tostring(req_ok)
        end
        if not req_ok then
            return nil, tostring(code)
        end

        local num_code = tonumber(code)
        if not num_code then
            return nil, tostring(code)
        end

        local headers = normaliseHeaders(raw_headers)
        if isRedirect(num_code) then
            local loc = headers["location"]
            if not loc or loc == "" then
                return nil, "redirect HTTP " .. tostring(num_code) .. " without Location"
            end
            local next_url = TextUtil.resolveUrl(current_url, loc)
            if not next_url then
                return nil, "invalid redirect Location: " .. tostring(loc)
            end
            -- Drop conditional headers across redirects only if host changed
            local old_host = current_url:match("^https?://([^/%?#]+)")
            local new_host = next_url:match("^https?://([^/%?#]+)")
            if old_host ~= new_host then
                req_headers["If-None-Match"] = nil
                req_headers["If-Modified-Since"] = nil
            end
            current_url = next_url
        else
            return {
                status      = num_code,
                body        = (num_code == 304) and "" or table.concat(chunks),
                headers     = headers,
                final_url   = current_url,
                status_line = status_line,
            }, nil
        end
    end

    return nil, "too many redirects"
end

return Http
