-- 車主通知紀錄（2026-10-06 使用者：不在線時收不到的通知要有地方看）。S.notify 每則都記一筆，在線就照常即時送；
-- 快照帶整份紀錄與已讀時間，車隊視窗「紀錄」分頁顯示，看過送 noticesRead。
-- 存伺服器本機檔案，不放帳本也不放 GMD：帳本分片的容量模型假設小項目 ≤150 B（verify_mod「帳本分片容量」），
-- 而 GMD 不適合放私人資料（GlobalModData.java:171-205）——攻擊者帳號與車名是車主的私人紀錄。
-- 每位車主一個檔 <Export.folder>notices/<帳號逐字 4 位 hex>.txt（帳號可能有檔名不能用的字，Windows 檔名又不分大小寫）：
-- 第一行 read<TAB>已讀到的 ms<TAB>下一個編號，之後每行一則（舊到新）：
-- id t key oid who n at bad live c name script（字串欄位 % 編碼 % TAB CR LF）。
-- 保留最近 MVM.NOTICE_MAX 則、MVM.NOTICE_KEEP_DAYS 天內；同一台車、同一則訊息、同一攻擊者在 N.MERGE_MS 內再發生就併成一則（c 次）。
-- ponytail: 檔案只在寫入與該車主第一次被問到時讀，不掃資料夾；之後不再上線的車主的檔留在磁碟（每個最多數 KB）
if isClient() then return end
require "MinidoracatVehicleManager_API"
require "MinidoracatVehicleManager_Export"

local MVM = MinidoracatVehicleManager
local O = MVM.Own
local N = { cache = {} }
MVM.Notices = N
N.MAX = MVM.NOTICE_MAX
N.KEEP_MS = MVM.NOTICE_KEEP_DAYS * 86400000
N.MERGE_MS = 600000

local function now() return getTimestampMs() end
local function num(n) return MVM.Migration.intStr(n) end

-- 帳號 → 檔名：每個字（UTF-16 單位，最大 65535）寫成 4 位小寫 hex，不同帳號一定不同檔名
local HEX = "0123456789abcdef"
function N.fileName(who)
    local out = {}
    for i = 1, #who do
        local b = who:byte(i)
        for _, d in ipairs({ math.floor(b / 4096), math.floor(b / 256) % 16, math.floor(b / 16) % 16, b % 16 }) do
            out[#out + 1] = HEX:sub(d + 1, d + 1)
        end
    end
    return table.concat(out, "", 1, #out)
end

function N.path(who) return MVM.Export.folder() .. "notices/" .. N.fileName(who) .. ".txt" end

local function esc(v)
    if v == nil then return "" end
    return (tostring(v):gsub("[%%\t\r\n]", function(c)
        if c == "%" then return "%25" elseif c == "\t" then return "%09" elseif c == "\r" then return "%0D" end
        return "%0A"
    end):gsub(MVM.Files.REPLACEMENT, "%%EF"))
end

local UNESC = { ["25"] = "%", ["09"] = "\t", ["0D"] = "\r", ["0A"] = "\n", EF = MVM.Files.REPLACEMENT }
local function unesc(s)
    if s == nil or s == "" then return nil end
    return (s:gsub("%%(%x%x)", function(h) return UNESC[h:upper()] or ("%" .. h) end))
end

local function split(line)
    local out, from = {}, 1
    while true do
        local i = line:find("\t", from, true)
        if i == nil then out[#out + 1] = line:sub(from); return out end
        out[#out + 1] = line:sub(from, i - 1)
        from = i + 1
    end
end

local function int(s)
    local v = tonumber(s)
    return MVM.isInt(v) and v or nil
end

local function parse(text)
    local c = { read = 0, next = 1, list = {} }
    if not text then return c end
    local lines = MVM.Files.lines(text)
    local read, nextId = lines():match("^read\t(%d+)\t(%d+)$")
    if not read or not int(read) or not int(nextId) or int(nextId) < 1 then return nil end
    c.read, c.next = int(read), int(nextId)
    local prev = 0
    for line in lines do
        local x = split(line)
        if #x ~= 10 and #x ~= 12 then return nil end
        local id, t, count = int(x[1]), int(x[2]), int(x[10])
        if not id or id <= prev or id >= c.next or not t or t < 0 or not count or count < 1
            or not x[3]:match("^IGUI_MVM_[%w_]+$") or not x[8]:match("^[01]$") or not x[9]:match("^[01]$")
            or (x[6] ~= "" and not int(x[6])) or (x[7] ~= "" and not int(x[7])) then return nil end
        c.list[#c.list + 1] = { id = id, t = t, key = x[3], oid = unesc(x[4]), who = unesc(x[5]), n = int(x[6]),
            at = int(x[7]), bad = x[8] == "1", live = x[9] == "1", c = count, name = unesc(x[11]), script = unesc(x[12]) }
        prev = id
    end
    return c
end

-- 只留最近 N.MAX 則、N.KEEP_MS 內的
local function prune(c, t)
    local keep = {}
    for i = math.max(1, #c.list - N.MAX + 1), #c.list do
        local e = c.list[i]
        if t - e.t <= N.KEEP_MS then keep[#keep + 1] = e end
    end
    c.list = keep
end

local dirty, lastRetry = {}, 0
local function save(who, c)
    local path = N.path(who)
    if dirty[who] then
        local stored, raw = MVM.Files.load(path, parse)
        if not stored or (raw ~= c.raw and raw ~= dirty[who]) then return false end
        c.raw = raw
    end
    local out = { "read\t" .. num(c.read) .. "\t" .. num(c.next) }
    for _, e in ipairs(c.list) do
        local f = { num(e.id), num(e.t), e.key, esc(e.oid), esc(e.who), e.n and num(e.n) or "", e.at and num(e.at) or "",
            e.bad and "1" or "0", e.live and "1" or "0", num(e.c or 1), esc(e.name), esc(e.script) }
        out[#out + 1] = table.concat(f, "\t", 1, #f)
    end
    local text = table.concat(out, "\n", 1, #out)
    -- 完整候選一旦落盤，重開就會採用；已讀回覆和記憶體也必須認同一個水位。
    local staged = MVM.Files.stage(path, text, c.raw)
    if not staged or not MVM.Files.finish(path, text) then
        if not dirty[who] then MVM.log("Notice history write failed; will retry") end
        dirty[who] = text
        return staged
    end
    dirty[who], c.raw = nil, text
    return true
end

local function insert(c, e)
    local last = c.list[#c.list]
    if last and e.oid and last.key == e.key and last.oid == e.oid and last.who == e.who and e.t - last.t <= N.MERGE_MS then
        last.t, last.c, last.live = e.t, last.c + e.c, last.live and e.live
        return last
    end
    if c.next then e.id, c.next = c.next, c.next + 1 end
    c.list[#c.list + 1] = e
    prune(c, e.t)
    return e
end

-- 首讀失敗時先保留事發當下的通知，不在讀到歷史前配 id。
local waiting = {}
local function load(who)
    if N.cache[who] then return N.cache[who] end
    local c, raw = MVM.Files.load(N.path(who), parse)
    if not c then
        if not waiting[who] then MVM.log("Cannot load notice history: " .. tostring(raw)) end
        return nil
    end
    c.raw = raw
    N.cache[who], dirty[who] = c, nil
    if waiting[who] then
        for _, e in ipairs(waiting[who].list) do insert(c, e) end
        waiting[who] = nil
        save(who, c)
    end
    return c
end

Events.OnTickEvenPaused.Add(function()
    if MVM.recent(now(), lastRetry, 10000) then return end
    lastRetry = now()
    for who in pairs(dirty) do
        if N.cache[who] then save(who, N.cache[who]) end
    end
    for who in pairs(waiting) do load(who) end
end)

function N.add(owner, payload, live)
    local st = O.state()
    local rec = payload.oid and st and st.recordsByOid[payload.oid] or nil
    local e = { t = now(), key = payload.key, oid = payload.oid, who = payload.who, n = payload.n, at = payload.atMs,
        bad = payload.bad == true, live = live == true, c = 1,
        name = rec and rec.customName ~= "" and rec.customName or nil, script = rec and rec.vehicleScript or nil }
    local c = load(owner)
    if not c then
        waiting[owner] = waiting[owner] or { list = {} }
        insert(waiting[owner], e)
        return nil
    end
    e = insert(c, e)
    save(owner, c)
    return e
end

-- 快照用：紀錄（舊到新）與已讀到的時間
function N.list(owner)
    local c = load(owner)
    if not c then return {}, 0 end
    prune(c, now())
    return c.list, c.read
end

-- 車主看過紀錄：已讀到 upTo（不超過現在、不倒退）
function N.markRead(owner, upTo)
    local c = load(owner)
    if not c then return false end
    local t = math.min(upTo, now())
    if t <= c.read then return true end
    local prev = c.read
    c.read = t
    if save(owner, c) then return true end
    c.read = prev
    return false
end
