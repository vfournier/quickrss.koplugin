-- QuickRSS: Shared HTTP/HTTPS client
-- Supports both http:// and https://, GET and POST (form-urlencoded), relative
-- & cross-scheme redirects, conditional GET headers (ETag / Last-Modified),
-- strict timeouts that are always restored via pcall, and streaming size
-- limits to protect low-RAM e-readers (such as Kobo devices).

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
    return function(chunk, _)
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

local function doRequest(method, url, opts)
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
    local body          = opts.body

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
    if body ~= nil then
        req_headers["Content-Length"] = tostring(#body)
        if not req_headers["Content-Type"] then
            req_headers["Content-Type"] = "application/x-www-form-urlencoded"
        end
    end

    local current_url = url
    local current_method = method
    local current_body = body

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

        local hop_headers = {}
        for k, v in pairs(req_headers) do hop_headers[k] = v end

        local req_tbl = {
            url      = current_url,
            method   = current_method,
            headers  = hop_headers,
            sink     = sink,
            redirect = false,
        }
        if current_body ~= nil then
            req_tbl.source = ltn12.source.string(current_body)
        end

        -- Always reset socket timeouts even if LuaSocket/LuaSec throws.
        socketutil:set_timeout(block_timeout, total_timeout)
        local call_ok, req_ok, code, raw_headers, status_line = pcall(mod.request, req_tbl)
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
            local old_host = current_url:match("^https?://([^/%?#]+)")
            local new_host = next_url:match("^https?://([^/%?#]+)")
            if old_host ~= new_host then
                req_headers["If-None-Match"] = nil
                req_headers["If-Modified-Since"] = nil
                req_headers["Authorization"] = nil
            end
            -- Convert POST to GET on 301/302/303 per HTTP semantics
            if current_method == "POST" and (num_code == 301 or num_code == 302 or num_code == 303) then
                current_method = "GET"
                current_body = nil
                req_headers["Content-Length"] = nil
                req_headers["Content-Type"] = nil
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

function Http.get(url, opts)
    return doRequest("GET", url, opts)
end

function Http.post(url, body, opts)
    opts = opts or {}
    local post_opts = {}
    for k, v in pairs(opts) do post_opts[k] = v end
    post_opts.body = body or ""
    return doRequest("POST", url, post_opts)
end

return Http
