-- QuickRSS: Shared text, UTF-8, HTML, and date utilities
-- Lua 5.1 / LuaJIT compatible (used by KOReader on Kobo and other devices).

local TextUtil = {}

-- Encode a Unicode code point as UTF-8, filtering out invalid control chars
-- and UTF-16 surrogates.
function TextUtil.utf8char(cp)
    if not cp or cp < 32 or (cp >= 0x7F and cp <= 0x9F) then
        return ""
    end
    if cp >= 0xD800 and cp <= 0xDFFF then
        return ""
    end
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(
            0xC0 + math.floor(cp / 0x40),
            0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(
            0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor(cp / 0x40) % 0x40,
            0x80 + cp % 0x40)
    elseif cp < 0x110000 then
        return string.char(
            0xF0 + math.floor(cp / 0x40000),
            0x80 + math.floor(cp / 0x1000) % 0x40,
            0x80 + math.floor(cp / 0x40) % 0x40,
            0x80 + cp % 0x40)
    end
    return ""
end

-- Truncate a UTF-8 string to at most `max_chars` code points without splitting
-- multi-byte characters (such as French accented letters or curly quotes).
function TextUtil.truncUtf8(s, max_chars)
    s = s or ""
    if max_chars <= 0 then return "" end
    local chars, pos = 0, 1
    local len = #s
    while pos <= len and chars < max_chars do
        local b = s:byte(pos)
        if b < 0x80 then
            pos = pos + 1
        elseif b < 0xC0 then
            -- Stray continuation byte; advance safely
            pos = pos + 1
        elseif b < 0xE0 then
            pos = pos + 2
        elseif b < 0xF0 then
            pos = pos + 3
        else
            pos = pos + 4
        end
        chars = chars + 1
    end
    if pos > len then return s end
    return s:sub(1, pos - 1) .. "…"
end

-- Escape the five XML/HTML special characters.
function TextUtil.escapeHtml(s)
    return (s or "")
        :gsub("&",  "&amp;")
        :gsub("<",  "&lt;")
        :gsub(">",  "&gt;")
        :gsub('"',  "&quot;")
        :gsub("'",  "&#39;")
end

-- Decode HTML/XML numeric and common named entities in deterministic order.
-- `&amp;` is always decoded last to prevent double-unescaping `&amp;lt;`.
function TextUtil.decodeEntities(s)
    if not s or s == "" then return s end
    s = s:gsub("&#(%d+);", function(n)
        local cp = tonumber(n)
        return cp and TextUtil.utf8char(cp) or ""
    end)
    s = s:gsub("&#[xX](%x+);", function(h)
        local cp = tonumber(h, 16)
        return cp and TextUtil.utf8char(cp) or ""
    end)
    s = s:gsub("&nbsp;",  " ")
    s = s:gsub("&rsquo;", "\xe2\x80\x99")
    s = s:gsub("&lsquo;", "\xe2\x80\x98")
    s = s:gsub("&rdquo;", "\xe2\x80\x9d")
    s = s:gsub("&ldquo;", "\xe2\x80\x9c")
    s = s:gsub("&ndash;", "\xe2\x80\x93")
    s = s:gsub("&mdash;", "\xe2\x80\x94")
    s = s:gsub("&hellip;", "\xe2\x80\xa6")
    s = s:gsub("&laquo;", "\xc2\xab")
    s = s:gsub("&raquo;", "\xc2\xbb")
    s = s:gsub("&lt;",    "<")
    s = s:gsub("&gt;",    ">")
    s = s:gsub("&quot;",  '"')
    s = s:gsub("&apos;",  "'")
    s = s:gsub("&#39;",   "'")
    s = s:gsub("&amp;",   "&")
    return s
end

-- Convert HTML to UTF-8 plain text while preserving paragraph breaks.
function TextUtil.htmlToText(s)
    if not s or s == "" then return "" end
    s = s:gsub("<[sS][cC][rR][iI][pP][tT][^>]*>[%s%S]-</[sS][cC][rR][iI][pP][tT]>", " ")
    s = s:gsub("<[sS][tT][yY][lL][eE][^>]*>[%s%S]-</[sS][tT][yY][lL][eE]>", " ")
    s = s:gsub("<!%-%-[%s%S]-%-%->", " ")
    s = s:gsub("<[hH][1-6][^>]*>",    "\n\n")
    s = s:gsub("</[hH][1-6]>",        "\n\n")
    s = s:gsub("<[pP][^>]*>",         "\n\n")
    s = s:gsub("</[pP]>",             "\n\n")
    s = s:gsub("<[dD][iI][vV][^>]*>", "\n\n")
    s = s:gsub("<[bB][rR]%s*/?>",     "\n")
    s = s:gsub("<[lL][iI][^>]*>",     "\n\xe2\x80\xa2 ") -- UTF-8 bullet "•"
    s = s:gsub("<[^>]+>", "")
    s = TextUtil.decodeEntities(s)
    s = s:gsub("[ \t\r]+", " ")
    s = s:gsub(" *\n *",    "\n")
    s = s:gsub("\n\n\n+",   "\n\n")
    s = s:match("^%s*(.-)%s*$") or ""
    return s
end

-- Extract a short human-readable date from RSS pubDate or Atom ISO-8601.
function TextUtil.formatDate(raw)
    if not raw or raw == "" then return nil end
    local d = raw:match("%a+,%s+(%d+%s+%a+%s+%d+)")
    if d then return d end
    d = raw:match("(%d%d%d%d%-%d%d%-%d%d)")
    if d then return d end
    return raw
end

local MONTHS = {
    Jan=1, Feb=2, Mar=3, Apr=4, May=5, Jun=6,
    Jul=7, Aug=8, Sep=9, Oct=10, Nov=11, Dec=12,
}

local TZ_OFFSETS = {
    UTC = 0, GMT = 0, UT = 0, Z = 0,
    EST = -5*3600, EDT = -4*3600,
    CST = -6*3600, CDT = -5*3600,
    MST = -7*3600, MDT = -6*3600,
    PST = -8*3600, PDT = -7*3600,
    CET =  1*3600, CEST = 2*3600,
}

-- Compute local timezone offset (seconds east of UTC) once safely.
local _local_tz_offset
local function localTzOffset()
    if _local_tz_offset == nil then
        local now = os.time()
        local utc = os.date("!*t", now)
        local loc = os.date("*t", now)
        loc.isdst = false
        _local_tz_offset = os.difftime(os.time(loc), os.time(utc))
    end
    return _local_tz_offset
end

local function parseTzOffset(tz)
    if not tz or tz == "" then return nil end
    if TZ_OFFSETS[tz] then return TZ_OFFSETS[tz] end
    local sign, hh, mm = tz:match("^([%+%-])(%d%d):?(%d%d)$")
    if sign then
        local off = (tonumber(hh) * 3600) + (tonumber(mm) * 60)
        return (sign == "-") and -off or off
    end
    return nil
end

-- Parse an RSS pubDate or Atom ISO-8601 string into a Unix timestamp (UTC-adjusted).
function TextUtil.parseDate(raw)
    if not raw or raw == "" then return nil end
    -- Atom ISO-8601: "2026-03-01T12:00:00Z" or "2026-03-01T12:00:00+02:00"
    local y, m, d, H, M, S, rest = raw:match(
        "(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)")
    if y then
        local ts = os.time{
            year = tonumber(y), month = tonumber(m), day = tonumber(d),
            hour = tonumber(H), min = tonumber(M), sec = tonumber(S),
        }
        local tz_tok = rest and rest:match("^[%.%d]*(Z)")
            or (rest and rest:match("^[%.%d]*([%+%-]%d%d:?%d%d)"))
        local off = parseTzOffset(tz_tok)
        if ts and off ~= nil then
            return ts - off + localTzOffset()
        end
        return ts
    end
    -- RSS pubDate: "Mon, 01 Mar 2026 12:00:00 +0000" or "... GMT"
    local dd, mon, yy, HH, MM, SS, tz = raw:match(
        "(%d+)%s+(%a+)%s+(%d%d%d%d)%s+(%d%d):(%d%d):(%d%d)%s*([%+%-%a%d]*)")
    if dd and MONTHS[mon] then
        local ts = os.time{
            year = tonumber(yy), month = MONTHS[mon], day = tonumber(dd),
            hour = tonumber(HH), min = tonumber(MM), sec = tonumber(SS),
        }
        local off = parseTzOffset(tz)
        if ts and off ~= nil then
            return ts - off + localTzOffset()
        end
        return ts
    end
    -- Date-only fallback: "2026-03-01"
    y, m, d = raw:match("(%d%d%d%d)%-(%d%d)%-(%d%d)")
    if y then
        return os.time{
            year = tonumber(y), month = tonumber(m), day = tonumber(d),
            hour = 0, min = 0, sec = 0,
        }
    end
    return nil
end

-- Resolve a relative URL (or protocol-relative //host/path) against base_url.
function TextUtil.resolveUrl(base_url, ref)
    if not ref or ref == "" then return nil end
    ref = ref:match("^%s*(.-)%s*$") or ""
    if ref == "" then return nil end
    if ref:match("^https?://") then return ref end
    if not base_url or base_url == "" then return nil end
    local scheme, authority = base_url:match("^(https?)://([^/%?#]+)")
    if not scheme or not authority then return nil end
    if ref:sub(1, 2) == "//" then
        return scheme .. ":" .. ref
    end
    if ref:sub(1, 1) == "/" then
        return scheme .. "://" .. authority .. ref
    end
    -- Relative path: resolve against base directory
    local path = base_url:match("^https?://[^/%?#]+([^?#]*)") or "/"
    local dir = path:match("^(.*)/[^/]*$") or ""
    return scheme .. "://" .. authority .. dir .. "/" .. ref
end

return TextUtil
