-- Unit tests for quickrss.koplugin (runs standalone with lua5.3 / luajit).
-- Usage: lua5.3 tests/run_tests.lua

package.path = "quickrss.koplugin/?.lua;quickrss.koplugin/?/init.lua;" .. package.path

local TMP_DIR = "/tmp/quickrss_test_" .. tostring(os.time())
os.execute("rm -rf " .. TMP_DIR .. " && mkdir -p " .. TMP_DIR .. "/quickrss/images")

-- ── Minimal KOReader stubs ───────────────────────────────────────────────────
local _settings_store = {}
local _mock_http_handler = nil
local _timeout_events = {}
local _throw_in_http = false
local _network_connected = true

local function make_ltn12()
    return {
        sink = {
            table = function(t)
                return function(chunk)
                    if chunk == nil then return 1 end
                    t[#t + 1] = chunk
                    return 1
                end
            end,
        },
        source = {
            string = function(s)
                local sent = false
                return function()
                    if sent then return nil end
                    sent = true
                    return s
                end
            end,
        },
    }
end

local function make_http_stub(scheme)
    return {
        request = function(req)
            if _throw_in_http then error("boom socket") end
            local ok, code, headers, status_line
            if _mock_http_handler then
                ok, code, headers, status_line = _mock_http_handler(scheme, req)
            else
                return nil, "no mock handler"
            end
            return ok, code, headers, status_line
        end,
    }
end

package.preload["datastorage"] = function()
    return { getDataDir = function() return TMP_DIR end }
end
package.preload["logger"] = function()
    return {
        dbg  = function() end,
        info = function() end,
        warn = function() end,
        err  = function() end,
    }
end
package.preload["ltn12"] = make_ltn12
package.preload["socket.http"] = function() return make_http_stub("http") end
package.preload["ssl.https"]   = function() return make_http_stub("https") end
package.preload["socketutil"]  = function()
    return {
        LARGE_BLOCK_TIMEOUT = 10,
        LARGE_TOTAL_TIMEOUT = 30,
        set_timeout = function(_, b, t)
            table.insert(_timeout_events, { "set", b, t })
        end,
        reset_timeout = function()
            table.insert(_timeout_events, { "reset" })
        end,
    }
end
package.preload["libs/libkoreader-lfs"] = function()
    return {
        mkdir = function(p) os.execute("mkdir -p '" .. p .. "'") return true end,
        attributes = function(p, field)
            local ok = os.execute("test -d '" .. p .. "'")
            if ok == true or ok == 0 then
                if field == "mode" then return "directory" end
                return { mode = "directory", size = 0 }
            end
            local f = io.open(p, "rb")
            if f then
                local size = f:seek("end")
                f:close()
                if field == "mode" then return "file" end
                if field == "size" then return size end
                return { mode = "file", size = size }
            end
            return nil
        end,
        dir = function(p)
            local h = io.popen("ls -A '" .. p .. "' 2>/dev/null")
            local items = {}
            if h then
                for line in h:lines() do table.insert(items, line) end
                h:close()
            end
            local i = 0
            return function()
                i = i + 1
                return items[i]
            end
        end,
    }
end
package.preload["luasettings"] = function()
    return {
        open = function(_, path)
            if not _settings_store[path] then _settings_store[path] = {} end
            local data = _settings_store[path]
            local obj = {}
            function obj:readSetting(k) return data[k] end
            function obj:saveSetting(k, v) data[k] = v; return self end
            function obj:flush() return self end
            return obj
        end,
    }
end
package.preload["ui/network/manager"] = function()
    return {
        isConnected = function() return _network_connected end,
        runWhenOnline = function(_, cb) cb() end,
    }
end
package.preload["ui/uimanager"] = function()
    return {
        _window_stack = {},
        nextTick = function(_, cb) cb() end,
        close = function() end,
    }
end
package.preload["util"] = function()
    return {
        urlEncode = function(s)
            return (s:gsub("([^%w%-_%.~])", function(c)
                return string.format("%%%02X", c:byte())
            end))
        end,
    }
end
package.preload["json"] = function()
    local function decode(str)
        local i = 1
        local len = #str
        local parse_val
        local function skip_ws()
            while i <= len and str:sub(i, i):match("[ \t\r\n]") do i = i + 1 end
        end
        local function parse_str()
            i = i + 1 -- skip opening quote
            local out = {}
            while i <= len do
                local c = str:sub(i, i)
                if c == '"' then
                    i = i + 1
                    return table.concat(out)
                elseif c == "\\" then
                    i = i + 1
                    local e = str:sub(i, i)
                    local map = { n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
                    if e == "u" then
                        local hex = str:sub(i + 1, i + 4)
                        local cp = tonumber(hex, 16) or 0
                        out[#out + 1] = string.char(cp < 128 and cp or 63)
                        i = i + 5
                    else
                        out[#out + 1] = map[e] or e
                        i = i + 1
                    end
                else
                    out[#out + 1] = c
                    i = i + 1
                end
            end
            error("unterminated json string")
        end
        local function parse_arr()
            i = i + 1
            local arr = {}
            skip_ws()
            if str:sub(i, i) == "]" then i = i + 1; return arr end
            while i <= len do
                skip_ws()
                arr[#arr + 1] = parse_val()
                skip_ws()
                local c = str:sub(i, i)
                if c == "]" then i = i + 1; return arr end
                if c ~= "," then error("expected ',' or ']' at " .. i) end
                i = i + 1
            end
            error("unterminated json array")
        end
        local function parse_obj()
            i = i + 1
            local obj = {}
            skip_ws()
            if str:sub(i, i) == "}" then i = i + 1; return obj end
            while i <= len do
                skip_ws()
                local k = parse_str()
                skip_ws()
                if str:sub(i, i) ~= ":" then error("expected ':' at " .. i) end
                i = i + 1
                skip_ws()
                obj[k] = parse_val()
                skip_ws()
                local c = str:sub(i, i)
                if c == "}" then i = i + 1; return obj end
                if c ~= "," then error("expected ',' or '}' at " .. i) end
                i = i + 1
            end
            error("unterminated json object")
        end
        parse_val = function()
            skip_ws()
            local c = str:sub(i, i)
            if c == '"' then return parse_str() end
            if c == "{" then return parse_obj() end
            if c == "[" then return parse_arr() end
            if str:sub(i, i + 3) == "true" then i = i + 4; return true end
            if str:sub(i, i + 4) == "false" then i = i + 5; return false end
            if str:sub(i, i + 3) == "null" then i = i + 4; return nil end
            local num = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", i)
            if num and #num > 0 then i = i + #num; return tonumber(num) end
            error("unexpected json char '" .. c .. "' at " .. i)
        end
        return parse_val()
    end
    return { decode = decode }
end

-- ── Test runner ──────────────────────────────────────────────────────────────
local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("  PASS  " .. name)
    else
        failed = failed + 1
        print("  FAIL  " .. name .. " -> " .. tostring(err))
    end
end
local function assertEq(actual, expected, msg)
    if actual ~= expected then
        error((msg or "assertEq") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
    end
end
local function assertTrue(v, msg)
    if not v then error(msg or "expected truthy value", 2) end
end

local function writeSink(req, data)
    local ok, err = req.sink(data)
    if not ok then return nil, err end
    req.sink(nil)
    return 1
end

-- ── 1. Syntax check all plugin Lua files ─────────────────────────────────────
print("== Syntax checks ==")
local files_h = io.popen("find quickrss.koplugin -name '*.lua' | sort")
for f in files_h:lines() do
    test("syntax: " .. f, function()
        local chunk, err = loadfile(f)
        assertTrue(chunk ~= nil, err)
    end)
end
files_h:close()

-- ── 2. TextUtil tests ────────────────────────────────────────────────────────
print("== TextUtil ==")
local TextUtil = require("modules/data/text_util")

test("truncUtf8 preserves accented French characters", function()
    local s = "Été à Montréal — très résumé"
    assertEq(TextUtil.truncUtf8(s, 6), "Été à …")
    assertEq(TextUtil.truncUtf8("abc", 10), "abc")
end)

test("decodeEntities avoids double-unescaping &amp;lt;", function()
    assertEq(TextUtil.decodeEntities("&amp;lt;script&amp;gt;"), "&lt;script&gt;")
    assertEq(TextUtil.decodeEntities("caf&#233; &#x2019;l&rsquo;article&rsquo;"), "café ’l’article’")
    assertEq(TextUtil.decodeEntities("bad&#55296;ok"), "badok")
end)

test("htmlToText uses UTF-8 bullet instead of Windows-1252 \\x95", function()
    local out = TextUtil.htmlToText("<p>Bonjour</p><ul><li>Un</li><li>Deux</li></ul>")
    assertTrue(out:find("\xe2\x80\xa2 Un", 1, true), "expected UTF-8 bullet")
    assertTrue(not out:find("\x95", 1, true), "unexpected \\x95 byte")
end)

test("parseDate handles timezone offsets consistently", function()
    local utc   = TextUtil.parseDate("2026-06-01T12:00:00Z")
    local paris = TextUtil.parseDate("2026-06-01T14:00:00+02:00")
    local ny    = TextUtil.parseDate("Mon, 01 Jun 2026 08:00:00 -0400")
    assertEq(utc, paris, "UTC vs +02:00")
    assertEq(utc, ny, "UTC vs -0400")
    assertTrue(TextUtil.parseDate("2026-06-01T12:01:00Z") > utc)
end)

test("resolveUrl handles relative, root-relative, and protocol-relative", function()
    assertEq(TextUtil.resolveUrl("https://example.com/a/b.html", "/img.png"), "https://example.com/img.png")
    assertEq(TextUtil.resolveUrl("https://example.com/a/b.html", "//cdn.example.com/x.jpg"), "https://cdn.example.com/x.jpg")
    assertEq(TextUtil.resolveUrl("https://example.com/a/b.html", "sub/pic.jpg"), "https://example.com/a/sub/pic.jpg")
    assertEq(TextUtil.resolveUrl("https://example.com/a/b.html", "http://other.test/1"), "http://other.test/1")
end)

-- ── 3. Http client tests ─────────────────────────────────────────────────────
print("== Http ==")
local Http = require("modules/data/http")

test("http:// + cross-scheme relative redirect + User-Agent", function()
    local seen = {}
    _mock_http_handler = function(scheme, req)
        table.insert(seen, { scheme = scheme, url = req.url, ua = req.headers["User-Agent"] })
        if #seen == 1 then
            return 1, 301, { Location = "https://example.com/step2" }
        elseif #seen == 2 then
            return 1, 302, { location = "/final" }
        end
        return writeSink(req, "OK"), 200, { ["Content-Type"] = "text/plain" }
    end
    local resp, err = Http.get("http://example.com/start")
    assertTrue(resp ~= nil, err)
    assertEq(resp.status, 200)
    assertEq(resp.body, "OK")
    assertEq(resp.final_url, "https://example.com/final")
    assertEq(seen[1].scheme, "http")
    assertEq(seen[2].scheme, "https")
    assertTrue(seen[1].ua and #seen[1].ua > 0)
end)

test("conditional GET sends ETag/Last-Modified and handles 304", function()
    local got_headers
    _mock_http_handler = function(_, req)
        got_headers = req.headers
        return 1, 304, {}
    end
    local resp, err = Http.get("https://example.com/feed.xml", {
        etag = '"abc123"', last_modified = "Mon, 01 Jun 2026 00:00:00 GMT",
    })
    assertTrue(resp ~= nil, err)
    assertEq(resp.status, 304)
    assertEq(resp.body, "")
    assertEq(got_headers["If-None-Match"], '"abc123"')
    assertEq(got_headers["If-Modified-Since"], "Mon, 01 Jun 2026 00:00:00 GMT")
end)

test("max_bytes aborts oversized response", function()
    _mock_http_handler = function(_, req)
        local ok, err = writeSink(req, string.rep("A", 2048))
        if not ok then return nil, err end
        return 1, 200, {}
    end
    local resp, err = Http.get("https://example.com/huge.jpg", { max_bytes = 512 })
    assertEq(resp, nil)
    assertEq(err, "response too large")
end)

test("timeout is always reset even if request throws", function()
    _timeout_events = {}
    _throw_in_http = true
    local resp, err = Http.get("https://example.com/boom", { block_timeout = 3, total_timeout = 7 })
    _throw_in_http = false
    assertEq(resp, nil)
    assertTrue(err:find("boom socket", 1, true))
    assertEq(_timeout_events[1][1], "set")
    assertEq(_timeout_events[2][1], "reset")
end)

-- ── 4. Images tests ──────────────────────────────────────────────────────────
print("== Images ==")
local Images = require("modules/data/images")

test("detectImageExt validates magic bytes and rejects HTML/WebP/HEIC", function()
    assertEq(Images.detectImageExt("\xFF\xD8\xFF\xE0\x00\x10JFIF"), "jpg")
    assertEq(Images.detectImageExt("\x89PNG\r\n\x1a\n\x00\x00"), "png")
    assertEq(Images.detectImageExt("GIF89a\x01\x00"), "gif")
    assertEq(Images.detectImageExt("BM" .. string.rep("\0", 24)), "bmp")
    assertEq(Images.detectImageExt("<!DOCTYPE html><html>"), nil)
    assertEq(Images.detectImageExt("RIFF\x10\x00\x00\x00WEBP"), nil)
    assertEq(Images.detectImageExt("\x00\x00\x00\x18ftypheic"), nil)
end)

test("downloadImage caches valid PNG and negative-caches failed URL", function()
    local calls = 0
    local png_bytes = "\x89PNG\r\n\x1a\n" .. string.rep("x", 32)
    _mock_http_handler = function(_, req)
        calls = calls + 1
        if req.url:find("good") then
            return writeSink(req, png_bytes), 200, { ["Content-Type"] = "image/png" }
        end
        return writeSink(req, "<html>404</html>"), 200, { ["Content-Type"] = "text/html" }
    end

    local failed_urls = {}
    local fname1, r1 = Images.downloadImage("https://cdn.example.com/good?id=1", { failed_urls = failed_urls })
    assertTrue(fname1 and fname1:match("%.png$"), "expected .png, got " .. tostring(fname1))
    assertEq(r1, nil)
    local fname2, r2 = Images.downloadImage("https://cdn.example.com/good?id=1", { failed_urls = failed_urls })
    assertEq(fname2, fname1)
    assertEq(r2, "cache_hit")
    assertEq(calls, 1, "cache hit must not re-fetch")

    local bad1, br1 = Images.downloadImage("https://cdn.example.com/bad.heic", { failed_urls = failed_urls })
    assertEq(bad1, nil)
    assertEq(br1, "unsupported_format")
    local bad_calls = calls
    local bad2, br2 = Images.downloadImage("https://cdn.example.com/bad.heic", { failed_urls = failed_urls })
    assertEq(bad2, nil)
    assertEq(br2, "skipped_failed")
    assertEq(calls, bad_calls, "negative-cached URL must not be retried")
end)

test("constrainImages strips quoted and unquoted dimensions", function()
    local out = Images.constrainImages('<img src="a.jpg" width=800 height="600" style="width:900px">')
    assertTrue(not out:find("width", 1, true))
    assertTrue(not out:find("height", 1, true))
    assertTrue(not out:find("style", 1, true))
end)

-- ── 5. Cache tests ───────────────────────────────────────────────────────────
print("== Cache ==")
local Cache = require("modules/data/cache")

test("saveArticles preserves existing fetched_at and loadArticles keeps saved", function()
    local old_ts = os.time() - 30 * 86400
    local articles = {
        { title = "Saved old", link = "https://ex/1", saved = true, fetched_at = old_ts },
        { title = "Old unsaved", link = "https://ex/2", saved = false, fetched_at = old_ts },
        { title = "New", link = "https://ex/3" },
    }
    Cache.saveArticles(articles)
    assertEq(articles[1].fetched_at, old_ts, "existing fetched_at must be preserved")
    assertTrue(articles[3].fetched_at ~= nil, "missing fetched_at must be stamped")

    local fresh = Cache.loadArticles(10)
    assertEq(#fresh, 2, "expected saved old + new")
    assertEq(fresh[1].title, "Saved old")
    assertEq(fresh[2].title, "New")
end)

test("clearCache wipes feed_meta and failed_images while keeping saved articles", function()
    Cache.saveFeedMeta({ ["https://ex/feed"] = { etag = "e1" } })
    Cache.saveFailedImages({ ["https://ex/dead.jpg"] = os.time(), ["https://ex/old.jpg"] = os.time() - 90000 })
    assertTrue(Cache.loadFailedImages()["https://ex/dead.jpg"] ~= nil)
    assertEq(Cache.loadFailedImages()["https://ex/old.jpg"], nil, "expired entry must be pruned")

    local tmp_path = Images.IMAGE_DIR .. "/stale.tmp"
    local tf = io.open(tmp_path, "wb"); tf:write("partial"); tf:close()

    local saved = Cache.clearCache()
    assertEq(#saved, 1)
    assertEq(next(Cache.loadFeedMeta()), nil)
    assertEq(next(Cache.loadFailedImages()), nil)
    assertEq(io.open(tmp_path, "rb"), nil, ".tmp file should be removed")
end)

-- ── 6. XML & Handler tests ───────────────────────────────────────────────────
print("== XML / Handler ==")
local xmlParser = require("modules/lib/xml").xmlParser
local simpleTreeHandler = require("modules/lib/handler").simpleTreeHandler

test("xmlParser decodes entities deterministically and keeps sibling tags", function()
    local h = simpleTreeHandler()
    xmlParser(h):parse('<root><item><tag>first</tag><tag/><desc>&amp;lt;b&amp;gt;caf&#233;</desc></item></root>')
    assertEq(h.root.root.item.desc, "&lt;b&gt;café")
    assertEq(type(h.root.root.item.tag), "table")
    assertEq(h.root.root.item.tag[1], "first")
end)

-- ── 7. Parser & Full-text fallback tests ─────────────────────────────────────
print("== Parser ==")
local Parser = require("modules/data/parser")

test("Parser supports RSS 2.0 empty content:encoded fallback and guid link", function()
    local xml = [=[<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel><title>Test</title>
    <item>
      <title>Mon article &#233;l&#233;gant</title>
      <guid>https://ex.com/a1</guid>
      <content:encoded></content:encoded>
      <description><![CDATA[<p>Résumé complet de test.</p>]]></description>
    </item>
    </channel></rss>]=]
    local res, err = Parser.parse(xml)
    assertTrue(res ~= nil, err)
    assertEq(#res.articles, 1)
    assertEq(res.articles[1].link, "https://ex.com/a1")
    assertEq(res.articles[1].title, "Mon article élégant")
    assertTrue(res.articles[1].content:find("Résumé", 1, true))
end)

test("Parser supports RSS 1.0 / RDF feeds", function()
    local xml = [[<?xml version="1.0" encoding="UTF-8"?>
    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
      <channel><title>SPIP Feed</title></channel>
      <item><title>Nouvelle</title><link>https://spip.test/1</link><description>Texte RDF</description></item>
    </rdf:RDF>]]
    local res, err = Parser.parse(xml)
    assertTrue(res ~= nil, err)
    assertEq(res.feed_title, "SPIP Feed")
    assertEq(#res.articles, 1)
    assertEq(res.articles[1].link, "https://spip.test/1")
end)

test("isTruncated detects French and English hints without false positive in long articles", function()
    assertTrue(Parser.isTruncated("<p>Intro...</p><a href='x'>Lire la suite</a>"))
    assertTrue(Parser.isTruncated("<p>Teaser</p><a href='x'>Read full article</a>"))
    local long_body = "<p>You can read more about this in the appendix.</p>" .. string.rep("Lorem ipsum dolor sit amet. ", 150)
    assertTrue(not Parser.isTruncated(long_body), "should not trigger on long article mid-body")
end)

test("extractArticleHtml pulls <article>, promotes data-src, resolves URLs, gets og:image", function()
    local html = [[
    <html><head><meta property="og:image" content="/cover.jpg"></head>
    <body>
      <nav><a href="/">Menu</a></nav>
      <article>
        <script>alert(1)</script>
        <p>Voici le premier paragraphe d'un article complet sur les liseuses Kobo et KOReader pour vérifier l'extracteur local.</p>
        <img data-src="/images/photo.jpg" alt="Photo">
        <p>Deuxième paragraphe suffisamment long pour dépasser le seuil minimal de contenu utile dans notre test automatisé de lecture hors ligne.</p>
      </article>
      <footer>Copyright</footer>
    </body></html>]]
    local out, og = Parser.extractArticleHtml(html, "https://news.example.com/tech/post1")
    assertTrue(out ~= nil, "expected extracted html")
    assertEq(og, "https://news.example.com/cover.jpg")
    assertTrue(not out:find("alert(1)", 1, true), "script must be stripped")
    assertTrue(out:find('src="https://news.example.com/images/photo.jpg"', 1, true), "data-src must be promoted and resolved")
end)

test("fetchAll respects manual default mode and fetchArticleFullText enriches on demand", function()
    local Config = require("modules/data/config")
    local s = Config.getArticleSettings()
    assertEq(s.fulltext_mode, "manual", "default fulltext_mode must be manual (On demand)")

    local direct_calls = 0
    _mock_http_handler = function(_, req)
        if req.url == "https://manual.test/rss.xml" then
            local rss = '<?xml version="1.0"?><rss version="2.0"><channel><title>Manual</title>'
                .. '<item><title>Teaser</title><link>https://manual.test/a1</link>'
                .. '<description>Court résumé. Lire la suite</description></item></channel></rss>'
            return writeSink(req, rss), 200, {}
        elseif req.url == "https://manual.test/a1" then
            direct_calls = direct_calls + 1
            local page = "<html><body><article><p>"
                .. string.rep("Contenu complet chargé à la demande sur Kobo. ", 12)
                .. "</p></article></body></html>"
            return writeSink(req, page), 200, {}
        end
        return nil, "unexpected " .. req.url
    end

    local arts
    Parser.fetchAll(
        { { name = "Manual", url = "https://manual.test/rss.xml" } },
        function(a) arts = a end,
        function(err) error("unexpected error: " .. tostring(err)) end,
        nil, nil, {},
        { feed_meta = {}, cached_articles = {} }
    )
    assertEq(direct_calls, 0, "manual mode must not auto-fetch full text during feed refresh")
    assertTrue(Parser.needsFullText(arts[1]), "teaser article should need full text")

    local fetched_ok = false
    Parser.fetchArticleFullText(arts[1], function(art, src)
        fetched_ok = true
        assertEq(src, "direct")
        assertTrue(#art.full_text > 300)
    end, function(err)
        error("unexpected fetchArticleFullText error: " .. tostring(err))
    end)
    assertTrue(fetched_ok)
    assertEq(direct_calls, 1)
    assertTrue(not Parser.needsFullText(arts[1]), "already enriched article should no longer need full text")
end)

test("fetchAll handles 304 reuse, direct fallback on FiveFilters failure, and skips recently failed FT", function()
    local Config = require("modules/data/config")
    local s = Config.getArticleSettings()
    s.fulltext_mode = "auto"
    Config.saveArticleSettings(s)

    local ff_calls, direct_calls, feed_calls = 0, 0, 0
    _mock_http_handler = function(_, req)
        if req.url == "https://news.test/rss.xml" then
            feed_calls = feed_calls + 1
            if feed_calls == 1 then
                local rss = [[<?xml version="1.0"?><rss version="2.0"><channel><title>News</title>
                <item><title>Art1</title><link>https://news.test/a1</link><description>Court résumé. Lire la suite</description></item>
                <item><title>Art2</title><link>https://news.test/a2</link><description>Court 2</description></item>
                </channel></rss>]]
                return writeSink(req, rss), 200, { ETag = '"v1"' }
            end
            return 1, 304, {}
        elseif req.url:find("fivefilters") then
            ff_calls = ff_calls + 1
            return writeSink(req, "URL blocked"), 200, {}
        elseif req.url == "https://news.test/a1" then
            direct_calls = direct_calls + 1
            local page = "<html><body><article><p>" .. string.rep("Contenu complet de l'article un. ", 15) .. "</p></article></body></html>"
            return writeSink(req, page), 200, {}
        elseif req.url == "https://news.test/a2" then
            direct_calls = direct_calls + 1
            return writeSink(req, "Forbidden"), 403, {}
        end
        return nil, "unexpected url " .. req.url
    end

    local feed_meta = {}
    local first_articles, first_stats
    Parser.fetchAll(
        { { name = "News", url = "https://news.test/rss.xml" } },
        function(arts, _, stats) first_articles = arts; first_stats = stats end,
        function(err) error("unexpected error: " .. tostring(err)) end,
        nil, nil, {},
        { feed_meta = feed_meta, cached_articles = {} }
    )
    assertEq(#first_articles, 2)
    assertEq(ff_calls, 0, "defunct ftr.fivefilters.net must not be called")
    assertEq(first_stats.ft_direct, 1)
    assertEq(first_stats.ft_failed, 1)
    assertEq(first_articles[1].fulltext_source, "direct")
    assertEq(first_articles[2].fulltext_source, "failed")

    -- Second fetch: server returns 304 -> zero FT/direct calls!
    local prev_ff, prev_direct = ff_calls, direct_calls
    local second_articles, second_stats
    Parser.fetchAll(
        { { name = "News", url = "https://news.test/rss.xml" } },
        function(arts, _, stats) second_articles = arts; second_stats = stats end,
        function(err) error("unexpected error: " .. tostring(err)) end,
        nil, nil, { ["https://news.test/a1"] = first_articles[1], ["https://news.test/a2"] = first_articles[2] },
        { feed_meta = feed_meta, cached_articles = first_articles }
    )
    assertEq(#second_articles, 2)
    assertEq(second_stats.feeds_304, 1)
    assertEq(ff_calls, prev_ff, "304 + cached FT flags must not re-call FiveFilters")
    assertEq(direct_calls, prev_direct, "304 + cached FT flags must not re-call direct fetch")
end)

test("isUnformattedWallOfText triggers full-text fetch to restore paragraphs", function()
    local flat = string.rep("Unformatted wall of text from RSS without paragraphs. ", 50)
    assertTrue(Parser.isUnformattedWallOfText(flat), "flat long text should be detected")
    assertTrue(not Parser.isUnformattedWallOfText("<p>" .. flat .. "</p>"), "HTML with <p> should not trigger")
    assertTrue(not Parser.isUnformattedWallOfText("short plain text"), "short text handled by length check")

    local fetched_page = false
    _mock_http_handler = function(_, req)
        if req.url == "https://reg.test/rss.xml" then
            local rss = '<?xml version="1.0"?><rss version="2.0"><channel><title>Reg</title>'
                .. '<item><title>Wall</title><link>https://reg.test/a1</link>'
                .. '<content:encoded>' .. flat .. '</content:encoded></item></channel></rss>'
            return writeSink(req, rss), 200, {}
        elseif req.url == "https://reg.test/a1" then
            fetched_page = true
            local p1 = string.rep("Paragraph one with proper breaks. ", 35)
            local p2 = string.rep("Paragraph two with proper breaks. ", 35)
            local page = "<html><body><article><p>" .. p1 .. "</p><p>" .. p2 .. "</p></article></body></html>"
            return writeSink(req, page), 200, {}
        end
        return nil, "unexpected " .. req.url
    end

    local got_arts, got_stats
    Parser.fetchAll(
        { { name = "Reg", url = "https://reg.test/rss.xml" } },
        function(arts, _, stats) got_arts = arts; got_stats = stats end,
        function(err) error("unexpected error: " .. tostring(err)) end,
        nil, nil, {},
        { feed_meta = {}, cached_articles = {} }
    )
    assertTrue(fetched_page, "expected direct fetch for unformatted wall-of-text RSS")
    assertEq(got_stats.ft_direct, 1)
    assertTrue(got_arts[1].content:find("<p>", 1, true) ~= nil, "expected formatted <p> HTML")
end)

-- ── 8. Http.post & Inoreader Pro tests ───────────────────────────────────────
print("== Http.post / Inoreader ==")

test("Http.post sends form body, Content-Length, converts 302 to GET, and strips Authorization cross-host", function()
    local calls = {}
    _mock_http_handler = function(_, req)
        local body_chunks = {}
        if req.source then
            while true do
                local c = req.source()
                if not c then break end
                body_chunks[#body_chunks + 1] = c
            end
        end
        table.insert(calls, {
            method  = req.method,
            url     = req.url,
            headers = req.headers,
            body    = table.concat(body_chunks),
        })
        if #calls == 1 then
            return 1, 302, { Location = "https://other.example.org/done" }
        end
        return writeSink(req, "DONE"), 200, {}
    end

    local resp, err = Http.post("https://api.example.com/submit", "a=1&b=2", {
        headers = { Authorization = "Bearer secret123" },
    })
    assertTrue(resp ~= nil, err)
    assertEq(resp.status, 200)
    assertEq(resp.body, "DONE")
    assertEq(calls[1].method, "POST")
    assertEq(calls[1].body, "a=1&b=2")
    assertEq(calls[1].headers["Content-Length"], "7")
    assertEq(calls[1].headers["Content-Type"], "application/x-www-form-urlencoded")
    assertEq(calls[1].headers["Authorization"], "Bearer secret123")
    assertEq(calls[2].method, "GET", "302 must convert POST to GET")
    assertEq(calls[2].headers["Authorization"], nil, "Authorization must be stripped on cross-host redirect")
    assertEq(calls[2].headers["Content-Length"], nil, "Content-Length must be dropped on POST->GET")
end)

test("inoreader_queue deduplicates ops, preserves newer conflicting op on clearItems, and normalises IDs", function()
    local Q = require("modules/data/inoreader_queue")
    Q.clearAll()
    assertEq(Q.shortId("tag:google.com,2005:reader/item/0000000000abcdef"), "0000000000abcdef")
    assertEq(Q.shortId("0000000000abcdef"), "0000000000abcdef")
    assertEq(Q.shortId(""), nil)

    assertTrue(Q.enqueueRead("tag:google.com,2005:reader/item/id1", true))
    assertTrue(Q.enqueueRead("id1", false)) -- override read -> unread
    assertTrue(Q.enqueueRead("id2", true))
    assertTrue(Q.enqueueStar("id3", true))
    assertTrue(Q.enqueueStar("id4", false))
    assertEq(Q.count(), 4)

    local p = Q.getPending()
    assertEq(#p.mark_read, 1)
    assertEq(p.mark_read[1], "id2")
    assertEq(#p.mark_unread, 1)
    assertEq(p.mark_unread[1], "id1")
    assertEq(#p.star, 1)
    assertEq(p.star[1], "id3")
    assertEq(#p.unstar, 1)
    assertEq(p.unstar[1], "id4")

    -- expected_op mismatch must NOT delete newer state
    Q.clearItems("read", { "id1" }, "read")
    assertEq(Q.count(), 4)
    Q.clearItems("read", { "id1" }, "unread")
    assertEq(Q.count(), 3)
    Q.clearAll()
    assertEq(Q.count(), 0)
end)

test("inoreader_client refreshes token, retries 401 once, sends edit-tag, and tracks quota headers", function()
    local Config = require("modules/data/config")
    local Client = require("modules/data/inoreader_client")

    Config.saveInoreaderAuth({
        client_id     = "cid",
        client_secret = "csecret",
        access_token  = "stale-tok",
        refresh_token = "rtok-1",
        expires_at    = os.time() + 3600,
    })

    local refresh_calls, stream_calls = 0, 0
    local captured_edit_bodies = {}
    _mock_http_handler = function(_, req)
        local body_chunks = {}
        if req.source then
            while true do
                local c = req.source()
                if not c then break end
                body_chunks[#body_chunks + 1] = c
            end
        end
        local req_body = table.concat(body_chunks)

        if req.url == "https://www.inoreader.com/oauth2/token" then
            refresh_calls = refresh_calls + 1
            return writeSink(req, '{"access_token":"fresh-tok","refresh_token":"rtok-2","expires_in":86400}'),
                200, { ["Content-Type"] = "application/json" }
        elseif req.url:find("/stream/contents/", 1, true) then
            stream_calls = stream_calls + 1
            if req.headers["Authorization"] == "Bearer stale-tok" then
                return writeSink(req, "Unauthorized"), 401, {}
            end
            assertTrue(req.url:find("summaries=1", 1, true) ~= nil, "summaries=1 must be requested")
            assertTrue(req.url:find("xt=user%%2F%%2D%%2Fstate%%2Fcom%%2Egoogle%%2Fread", 1, true) ~= nil
                or req.url:find("xt=user%2F-%2Fstate%2Fcom.google%2Fread", 1, true) ~= nil,
                "xt=read must be requested: " .. req.url)
            return writeSink(req, '{"items":[]}'), 200, {
                ["X-Reader-Zone1-Usage"] = "7",
                ["X-Reader-Zone1-Limit"] = "100",
                ["X-Reader-Zone2-Usage"] = "3",
                ["X-Reader-Zone2-Limit"] = "100",
                ["X-Reader-Limits-Reset-After"] = "3600",
            }
        elseif req.url:find("/edit%-tag$") then
            table.insert(captured_edit_bodies, req_body)
            return writeSink(req, "OK"), 200, {}
        end
        return nil, "unexpected " .. req.url
    end

    local data, err = Client.fetchStream("user/-/state/com.google/reading-list", {
        n = 50, exclude_read = true, summaries = true,
    })
    assertTrue(data ~= nil, err)
    assertEq(refresh_calls, 1, "401 must trigger exactly one token refresh")
    assertEq(stream_calls, 2, "401 must retry stream request once")
    assertEq(Config.getInoreaderAuth().access_token, "fresh-tok")
    assertEq(Config.getInoreaderAuth().refresh_token, "rtok-2")

    local quota = Client.getQuota()
    assertEq(quota.zone1_usage, 7)
    assertEq(quota.zone1_limit, 100)
    assertEq(quota.zone2_usage, 3)

    local ok_r, err_r = Client.markReadBatch({ "aaa", "bbb" })
    assertTrue(ok_r, err_r)
    assertTrue(captured_edit_bodies[1]:find("i=aaa", 1, true) and captured_edit_bodies[1]:find("i=bbb", 1, true))
    assertTrue(captured_edit_bodies[1]:find("a=", 1, true) ~= nil)

    local ok_u, err_u = Client.markUnread("ccc")
    assertTrue(ok_u, err_u)
    assertTrue(captured_edit_bodies[2]:find("r=", 1, true) ~= nil)
    assertTrue(captured_edit_bodies[2]:find("i=ccc", 1, true) ~= nil)

    local ok_s, err_s = Client.starBatch({ "ddd" }, true)
    assertTrue(ok_s, err_s)
    assertTrue(captured_edit_bodies[3]:find("starred", 1, true) ~= nil)
end)

test("inoreader.sync pushes queue first, pulls continuation + starred, preserves cached localized HTML and summaries", function()
    local Config    = require("modules/data/config")
    local Q         = require("modules/data/inoreader_queue")
    local Inoreader = require("modules/data/inoreader")

    Config.saveInoreaderAuth({
        client_id     = "cid",
        client_secret = "csecret",
        access_token  = "valid-tok",
        refresh_token = "rtok-2",
        expires_at    = os.time() + 3600,
    })
    local s = Config.getArticleSettings()
    s.inoreader_max_items = 100
    Config.saveArticleSettings(s)

    Q.clearAll()
    Q.enqueueRead("item_old", true)
    Q.enqueueUnread_dummy = nil
    Q.enqueueRead("item_fail", false) -- will fail to push, must stay unread

    local call_order = {}
    _mock_http_handler = function(_, req)
        local body_chunks = {}
        if req.source then
            while true do
                local c = req.source()
                if not c then break end
                body_chunks[#body_chunks + 1] = c
            end
        end
        local req_body = table.concat(body_chunks)

        if req.url:find("/edit%-tag$") then
            if req_body:find("item_fail", 1, true) then
                table.insert(call_order, "push_unread_fail")
                return writeSink(req, "Err"), 500, {}
            end
            table.insert(call_order, "push_read")
            return writeSink(req, "OK"), 200, { ["X-Reader-Zone2-Usage"] = "1", ["X-Reader-Zone2-Limit"] = "100" }
        elseif req.url:find("reading%-list") and not req.url:find("c=page2") then
            table.insert(call_order, "pull_page1")
            local payload = [[{"continuation":"page2","items":[{
                "id":"tag:google.com,2005:reader/item/item_1",
                "title":"DFIR Report",
                "published":1767225600,
                "canonical":[{"href":"https://dfir.test/1"}],
                "origin":{"title":"DFIR Blog"},
                "categories":["user/12345/label/DFIR Forensics","user/12345/label/Threat Intelligence"],
                "summary":{"content":"<p>Short snippet</p><img src=\"https://dfir.test/a.png\">"},
                "summaries":[{"id":"s1","prompt_name":"Key Takeaways","summary":"<p>Bullet summary</p>"}]
            }]}]]
            return writeSink(req, payload), 200, { ["X-Reader-Zone1-Usage"] = "1", ["X-Reader-Zone1-Limit"] = "100" }
        elseif req.url:find("c=page2") then
            table.insert(call_order, "pull_page2")
            local payload = [[{"items":[{
                "id":"tag:google.com,2005:reader/item/item_fail",
                "title":"Queued Unread",
                "published":1767225000,
                "alternate":[{"href":"https://dfir.test/2"}],
                "origin":{"title":"Sec Blog"},
                "categories":["user/12345/state/com.google/read","user/12345/label/General Security"],
                "summary":{"content":"<p>Body 2</p>"}
            }]}]]
            return writeSink(req, payload), 200, {}
        elseif req.url:find("starred") then
            table.insert(call_order, "pull_starred")
            local payload = [[{"items":[{
                "id":"tag:google.com,2005:reader/item/item_star",
                "title":"Starred Guide",
                "published":1767200000,
                "canonical":[{"href":"https://dfir.test/star"}],
                "origin":{"title":"Guide"},
                "categories":["user/12345/state/com.google/starred","user/12345/state/com.google/read"],
                "summary":{"content":"<p>Saved guide</p>"}
            }]}]]
            return writeSink(req, payload), 200, {}
        end
        return nil, "unexpected " .. req.url
    end

    local cached_by_id = {
        item_1 = {
            inoreader_id    = "item_1",
            fulltext_source = "direct",
            content         = '<p>Localized full text</p><img src="abc.png">',
            full_text       = "Localized full text",
            snippet         = "Localized snippet",
            fetched_at      = 123456,
        },
    }
    local got_arts, got_errs, got_stats
    Inoreader.sync({}, cached_by_id,
        function(a, e, st) got_arts = a; got_errs = e; got_stats = st end,
        function(err) error("unexpected sync error: " .. tostring(err)) end
    )

    assertEq(call_order[1], "push_read", "queue read push must run before pull")
    assertEq(call_order[2], "push_unread_fail")
    assertEq(call_order[3], "pull_page1")
    assertEq(call_order[4], "pull_page2")
    assertEq(call_order[5], "pull_starred")

    assertEq(#got_arts, 3)
    assertEq(got_stats.ino_mode, true)
    assertEq(got_stats.ino_pushed, 1)
    assertEq(got_stats.ino_pulled, 3)
    assertEq(#got_errs, 1, "failed unread push should record a warning")

    local by_id = {}
    for _, a in ipairs(got_arts) do by_id[a.inoreader_id] = a end

    assertEq(by_id.item_1.category, "DFIR Forensics")
    assertEq(#by_id.item_1.categories, 2)
    assertEq(by_id.item_1.fulltext_source, "direct", "cached full-text must be preserved")
    assertEq(by_id.item_1.content, '<p>Localized full text</p><img src="abc.png">')
    assertEq(by_id.item_1.fetched_at, 123456)
    assertEq(by_id.item_1.summaries[1].prompt_name, "Key Takeaways")
    assertEq(by_id.item_fail.read, false, "unpushed unread op must keep local read=false")
    assertEq(by_id.item_star.saved, true)
    assertEq(Q.count(), 1, "only failed item_fail should remain queued")
    Q.clearAll()
end)

-- Cleanup temp directory
os.execute("rm -rf " .. TMP_DIR)

print(string.format("\nResults: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
