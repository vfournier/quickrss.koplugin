-- QuickRSS: Offline write queue for Inoreader state changes
-- Persists read/unread and star/unstar mutations made offline on a Kobo so
-- they can be pushed in batched Zone 2 API calls during the next sync.
--
-- Deduplicates opposing operations per item ID (last write wins).

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")

local QUEUE_FILE = DataStorage:getDataDir() .. "/quickrss/inoreader_queue.lua"

local _settings
local function settings()
    if not _settings then
        _settings = LuaSettings:open(QUEUE_FILE)
    end
    return _settings
end

local Queue = {}

-- Normalise Inoreader item ID to the short form accepted by edit-tag.
function Queue.shortId(item_id)
    if type(item_id) ~= "string" then return nil end
    local s = item_id:match("^tag:google%.com,2005:reader/item/(.+)$") or item_id
    if s == "" then return nil end
    return s
end

local function loadMap(key)
    local t = settings():readSetting(key)
    if type(t) ~= "table" then return {} end
    return t
end

local function saveMap(key, map)
    settings():saveSetting(key, next(map) and map or nil):flush()
end

-- Enqueue a read (true) or unread (false) state change for an Inoreader item.
function Queue.enqueueRead(item_id, is_read)
    local id = Queue.shortId(item_id)
    if not id then return false end
    local map = loadMap("read_ops")
    map[id] = is_read and "read" or "unread"
    saveMap("read_ops", map)
    return true
end

-- Enqueue a star/save (true) or unstar (false) state change for an Inoreader item.
function Queue.enqueueStar(item_id, is_starred)
    local id = Queue.shortId(item_id)
    if not id then return false end
    local map = loadMap("star_ops")
    map[id] = is_starred and "star" or "unstar"
    saveMap("star_ops", map)
    return true
end

-- Return grouped arrays of pending IDs ready for batched API calls.
function Queue.getPending()
    local read_ops = loadMap("read_ops")
    local star_ops = loadMap("star_ops")
    local pending = {
        mark_read   = {},
        mark_unread = {},
        star        = {},
        unstar      = {},
    }
    for id, op in pairs(read_ops) do
        if op == "read" then
            table.insert(pending.mark_read, id)
        elseif op == "unread" then
            table.insert(pending.mark_unread, id)
        end
    end
    for id, op in pairs(star_ops) do
        if op == "star" then
            table.insert(pending.star, id)
        elseif op == "unstar" then
            table.insert(pending.unstar, id)
        end
    end
    table.sort(pending.mark_read)
    table.sort(pending.mark_unread)
    table.sort(pending.star)
    table.sort(pending.unstar)
    return pending
end

-- Remove a subset of completed IDs from a specific queue bucket.
-- expected_op prevents clearing a newer conflicting state queued mid-sync.
function Queue.clearItems(kind, ids, expected_op)
    if not ids or #ids == 0 then return end
    local key = (kind == "read") and "read_ops" or "star_ops"
    local map = loadMap(key)
    for _, id in ipairs(ids) do
        local sid = Queue.shortId(id)
        if sid and (not expected_op or map[sid] == expected_op) then
            map[sid] = nil
        end
    end
    saveMap(key, map)
end

function Queue.count()
    local p = Queue.getPending()
    return #p.mark_read + #p.mark_unread + #p.star + #p.unstar
end

function Queue.clearAll()
    settings()
        :saveSetting("read_ops", nil)
        :saveSetting("star_ops", nil)
        :flush()
end

return Queue
