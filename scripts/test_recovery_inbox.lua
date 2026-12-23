--[[
線上復原收件匣（server/MinidoracatVehicleManager_Recovery.lua）的隔離測試：假的檔案系統、事件與時鐘，載入真正的 API、Recovery、Export。

    lua scripts/test_recovery_inbox.lua        （repo 根目錄執行；標準 Lua 5.x）

只用合成資料；不碰真實存檔。這是標準 Lua，不是 Kahlua（Java 寫檔失敗、反射中斷只能用假物件近似）。
]]

local MEDIA = "MOD/MinidoracatVehicleManagerFor42/Contents/mods/MinidoracatVehicleManagerFor42/42/media/lua"

-- ===== 假的 PZ 全域 =====
local nowMs = 1800000000000
local serverMode = true
local logs = {}
function getTimestampMs() return nowMs end
function isClient() return false end
function isServer() return serverMode end
function getServerName() return "recovery-test" end
local uuidN = 0
function getRandomUUID() uuidN = uuidN + 1; return string.format("00000000-0000-4000-8000-%012d", uuidN) end
local realPrint = print
print = function(s) logs[#logs + 1] = tostring(s) end

local handlers = {}
Events = setmetatable({}, { __index = function(t, name)
    local ev = { Add = function(fn) handlers[name] = handlers[name] or {}; table.insert(handlers[name], fn) end,
        Remove = function(fn)
            for i, f in ipairs(handlers[name] or {}) do if f == fn then table.remove(handlers[name], i) return end end
        end }
    rawset(t, name, ev)
    return ev
end })

-- 檔案系統：files[path]＝原始內容；unreadable＝在但開不了；failWrite＝PrintWriter 吞錯（寫了等於沒寫）
-- legacy[path]＝舊 Lua 根的內容：私有根沒有同名檔才讀得到，寫入永遠只進私有根（42.23 ModStorage）
local files, unreadable, failWrite, reads, writes, legacy = {}, {}, {}, {}, {}, {}
local function fileReader(path)
    reads[path] = (reads[path] or 0) + 1
    if unreadable[path] then return nil end
    local text, pos = files[path] or legacy[path], 1
    if text == nil then return nil end
    return { readLine = function()
            if pos > #text then return nil end
            local s, e = text:find("\r?\n", pos)
            local line = text:sub(pos, (s or #text + 1) - 1)
            pos = (e or #text) + 1
            return line
        end,
        skip = function(_, n) local k = math.min(n, #text - pos + 1); pos = pos + k; return k end,
        read = function() pos = pos + 1; return text:byte(pos - 1) or -1 end,
        close = function() end }
end
local function fileWriter(path, append)
    local buf = {}
    return { write = function(_, s) buf[#buf + 1] = s end,
        close = function()
            if failWrite[path] then return end
            writes[path] = (writes[path] or 0) + 1
            files[path] = (append and files[path] or "") .. table.concat(buf)
        end }
end
-- 42.23 私有根：只提供 getModStorage，舊的全域檔案 API 不存在，誤用就會報錯
local store = { reader = function(_, path) return fileReader(path) end,
    exists = function(_, path) return files[path] ~= nil or legacy[path] ~= nil or unreadable[path] == true end,
    writer = function(_, path) return fileWriter(path, false) end,
    appender = function(_, path) return fileWriter(path, true) end }
function getModStorage() return store end

-- ===== 載入：Recovery 在 Export 之前（OwnershipSystem 檔頭 require 它），載入時不能 require 其他模組或讀 MVM.Own =====
local allowed = { MinidoracatVehicleManager_API = true }
function require(name)
    if not allowed[name] then error("unexpected require at load: " .. name) end
    allowed[name] = nil
    return assert(loadfile(MEDIA .. "/shared/" .. name .. ".lua"))()
end
assert(loadfile(MEDIA .. "/server/MinidoracatVehicleManager_Recovery.lua"))()
local MVM = MinidoracatVehicleManager
local RV = MVM.Recovery
-- RC4 的匯出器也用 OnTickEvenPaused；這裡只數和觸發收件匣自己的事件。
local function count(name)
    local n = 0
    for _, fn in ipairs(handlers[name] or {}) do if fn == RV.tick then n = n + 1 end end
    return n
end
local function fire(name)
    for _, fn in ipairs(handlers[name] or {}) do if fn == RV.tick then fn() end end
end
assert(RV and MVM.Own == nil, "Recovery must load before OwnershipSystem without touching MVM.Own")

local meta = { ledgerId = "11111111-2222-4333-8444-555555555555", ledgerRevision = 3, shardCount = 3, schemaVersion = 1 }
local O = { maintenance = false, R = { meta = meta, st = {},
    shardFacts = { [1] = { state = "read", expected = 1, records = 1, entries = 0 },
        [2] = { state = "missing", expected = 1, records = nil, entries = nil },
        [3] = { state = "read", expected = nil, records = 1, entries = 2 } } } }
function O.state() return O.R.st end
MVM.Own = O
MVM.Migration = { intStr = function(n) return string.format("%d", n) end }
function require() end -- Export 的 require 交給上面的假物件
assert(loadfile(MEDIA .. "/shared/MinidoracatVehicleManager_Files.lua"))() -- shared 先於 server 載入，證據檔經它存
assert(loadfile(MEDIA .. "/server/MinidoracatVehicleManager_Export.lua"))()

local DIR = "MinidoracatVehicleManager/recovery-test/"
local REQ, STA, EVI = DIR .. "recovery.request.json", DIR .. "recovery.status.json", DIR .. "recovery.evidence.txt"

local function dump(v, out)
    if type(v) ~= "table" then out[#out + 1] = type(v) .. ":" .. tostring(v); return end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    out[#out + 1] = "{"
    for _, k in ipairs(keys) do out[#out + 1] = tostring(k) .. "="; dump(v[k], out) end
    out[#out + 1] = "}"
end
local function snapshot() local out = {}; dump(O.R, out); return table.concat(out, " ") end
local ledgerBefore = snapshot()

local passed = 0
local function check(cond, msg)
    if not cond then error("FAIL: " .. msg, 2) end
    passed = passed + 1
end
local function status() return files[STA] or "" end
local function field(k)
    local s = status()
    return s:match('"' .. k .. '": "([^"]*)"') or s:match('"' .. k .. '": ([%w%.%-]+)')
end
local function advance(ms) nowMs = nowMs + ms; fire("OnTickEvenPaused") end
local function request(t) files[REQ] = t .. "\n"; advance(RV.POLL_MS) end
local function json(case, action, reason, confirm, extra)
    return '{"case": "' .. case .. '", "action": "' .. action .. '", "reason": "' .. reason .. '", "confirm": "' .. confirm .. '"'
        .. (extra or "") .. "}"
end

-- 1. 健康開服：沒有輪詢、沒有檔案；SP 與隔離維護模式不收件
check(count("OnTickEvenPaused") == 0, "healthy server must not poll")
serverMode = false
RV.locked("LEDGER_RECORDS_MISSING")
check(count("OnTickEvenPaused") == 0 and next(files) == nil, "SP must not open the inbox")
serverMode = true
O.maintenance = true
RV.locked("LEDGER_RECORDS_MISSING")
check(count("OnTickEvenPaused") == 0 and next(files) == nil, "maintenance runner must not open the inbox")
O.maintenance = false

-- 2. 進鎖定：立刻寫證據、範本、報告；開始輪詢
local PRIVATE = "PlayerAlice_76561190000000001"
files[DIR .. "vehicles.json"] = "{}" -- 旁邊的匯出檔不動
RV.locked("LEDGER_RECORDS_MISSING")
local case1 = RV.case
check(count("OnTickEvenPaused") == 1, "locked must start one poller")
check(files[REQ] and files[REQ]:find('"case": "' .. case1 .. '"', 1, true) and files[REQ]:find('"action": ""', 1, true)
    and files[REQ]:find('"confirm": ""', 1, true), "template carries this case and blank fields")
check(field("state") == "waiting" and field("case") == case1 and field("ledgerId") == meta.ledgerId and field("revision") == "3"
    and field("cause") == "LEDGER_RECORDS_MISSING" and field("evidence") == "true" and field("shardCount") == "3", "status report")
check(status():find('"state": "missing"', 1, true) and status():find('"k": 2', 1, true), "status lists shard facts")
local ev = files[EVI]
check(ev and select(2, ev:gsub("\n", "")) == 3, "one evidence line per shard")
check(ev:find("shard=2\tstate=missing\texpected=1\trecords=unknown\tentries=unknown", 1, true)
    and ev:find("shard=3\tstate=read\texpected=unknown\trecords=1\tentries=2", 1, true), "unknown counts are not written as 0")
check(ev:find("case=" .. case1, 1, true) and ev:find("cause=LEDGER_RECORDS_MISSING", 1, true), "evidence names case and cause")

-- 3. 時鐘：5 秒內不讀；到 5 秒才讀；牆上時鐘往回調時立刻再讀一次，之後照常節流
local r0, w0 = reads[REQ], writes[STA]
advance(RV.POLL_MS - 1)
check(reads[REQ] == r0, "no read before 5 s")
advance(1)
check(reads[REQ] == r0 + 1, "read at 5 s")
check(writes[STA] == w0, "unchanged request is neither re-parsed into a new report nor rewritten")
nowMs = nowMs - 60000
fire("OnTickEvenPaused")
check(reads[REQ] == r0 + 2, "clock stepping back polls instead of stalling")
advance(1000)
check(reads[REQ] == r0 + 2, "throttle resumes after the step back")

-- 4. 受理：只更新報告；不回顯理由；帳本不動
request(json(case1, "accept_loss", "lost shard after crash " .. PRIVATE, ""))
check(field("state") == "submitted" and field("action") == "accept_loss" and field("error") == nil, "accept_loss submitted")
request(json(case1, "restore", "use nightly", "", ', "backup": 2'))
check(field("state") == "submitted" and field("action") == "restore" and field("backup") == "2", "restore with backup number")
request(json(case1, "verify", "pre-incident manifest", ""))
check(field("state") == "submitted" and field("action") == "verify" and field("backup") == nil, "verify submitted")
request("\239\187\191" .. json(case1, "verify", "bom", ""))
check(field("state") == "submitted", "UTF-8 BOM accepted")
request(json(case1, "", "", ""))
check(field("state") == "waiting", "cleared request goes back to waiting")

-- 5. 不通過：每種都是 rejected，不回顯原文
local secret = "CONFIRM-9F3A-PRIVATE"
local bad = {
    { "{not json", "invalid_json" },
    { "[]", "invalid_json" },
    { json(case1, "accept_loss", "x", "", ', "extra": {"a": 1}'), "invalid_json" },
    { json(case1, "accept_loss", "x", "", ', "admin": true'), "unknown_field" },
    { json(case1, "accept_loss", "x", "", ', "' .. PRIVATE .. '": "owner"'), "unknown_field" },
    { json(case1, "accept_loss", "x", "", ', "action": "verify"'), "duplicate_field" },
    { json(case1, "accept_loss", "x", "", ', "c\\u0061se": "' .. case1 .. '"'), "duplicate_field" },
    { '{"case": "' .. case1 .. '", "action": "accept_loss", "reason": "x"}', "missing_field" },
    { '{"case": "' .. case1 .. '", "action": null, "reason": "x", "confirm": ""}', "invalid_type" },
    { json("00000000-0000-4000-8000-999999999999", "accept_loss", "x", ""), "stale_case" },
    { json(case1, "accept_loss", "x", secret), "confirm_not_accepted" },
    { json(case1, "unlock", "x", ""), "invalid_action" },
    { json(case1, "accept_loss", "   ", ""), "need_reason" },
    { json(case1, "accept_loss", string.rep("r", RV.MAX_REASON + 1), ""), "need_reason" },
    { json(case1, "verify", "x", "", ', "backup": 1'), "unexpected_field" },
    { json(case1, "restore", "x", "", ', "backup": 1.5'), "invalid_type" },
    { json(case1, "restore", "x", "", ', "backup": 01'), "invalid_json" },
    { json(case1, "accept_loss", "x", "") .. "trailing", "invalid_json" },
    { string.rep(" ", RV.MAX_CHARS) .. json(case1, "accept_loss", "x", ""), "too_long" },
}
for i, b in ipairs(bad) do
    request(b[1])
    check(field("state") == "rejected" and field("error") == b[2], "bad request #" .. i .. " -> " .. b[2] .. " got "
        .. tostring(field("error")))
    check(files[REQ] == b[1] .. "\n", "bad request #" .. i .. " is left untouched")
end
-- 確認碼、玩家名稱、未知鍵名都沒有進報告、證據或 log
local all = status() .. files[EVI] .. table.concat(logs, "\n")
check(not all:find(secret, 1, true) and not all:find(PRIVATE, 1, true) and not all:find("crash", 1, true), "nothing echoed")

-- 6. 讀不到：不覆寫、報 error；同樣讀不到不重寫報告；恢復可讀後照內容重新判定
local kept = json(case1, "verify", "x", "")
files[REQ] = kept .. "\n"
unreadable[REQ] = true
advance(RV.POLL_MS)
check(field("state") == "error" and field("error") == "unreadable" and files[REQ] == kept .. "\n", "unreadable not overwritten")
local w1 = writes[STA]
advance(RV.POLL_MS)
check(writes[STA] == w1, "same unreadable state not rewritten")
unreadable[REQ] = nil
advance(RV.POLL_MS)
check(field("state") == "submitted", "readable again is re-evaluated")

-- 7. 申請檔被刪：下一輪重建本場範本
files[REQ] = nil
advance(RV.POLL_MS)
check(files[REQ] and files[REQ]:find(case1, 1, true) and field("state") == "waiting", "missing request recreated")

-- 8. 報告寫不進去：留著下一輪補寫，不重新解析
failWrite[STA] = true
request(json(case1, "accept_loss", "x", ""))
check(field("state") == "waiting" and RV.pending ~= nil, "failed status write is kept pending")
local logN = #logs
advance(RV.POLL_MS)
check(#logs == logN, "write failure logged once")
failWrite[STA] = nil
advance(RV.POLL_MS)
check(field("state") == "submitted" and RV.pending == nil, "pending status flushed on next poll")

-- 9. 同一場原因改變：同一個 case，追加一批證據、報告換原因
RV.locked("LEDGER_SHARD_MISSING")
check(RV.case == case1 and count("OnTickEvenPaused") == 1, "same session keeps case and one poller")
check(field("cause") == "LEDGER_SHARD_MISSING" and select(2, files[EVI]:gsub("\n", "")) == 6, "cause change appends evidence")

-- 10. 停止：不再輪詢；檔案留給主機工具
RV.stop()
check(count("OnTickEvenPaused") == 0, "stop removes the poller")
local r2 = reads[REQ]
advance(RV.POLL_MS * 3)
check(reads[REQ] == r2 and files[STA]:find("submitted", 1, true), "no polling after stop; status kept")

-- 11. 下一場：已填的舊申請原封不動、報 stale_case；照報告換 case 後受理。空白舊範本直接換成新案件
local oldFilled = json(case1, "accept_loss", "x", "")
files[REQ] = oldFilled .. "\n"
RV.locked("LEDGER_RECORDS_MISSING")
local case2 = RV.case
check(case2 ~= case1 and files[REQ] == oldFilled .. "\n" and field("state") == "rejected" and field("error") == "stale_case"
    and field("case") == case2, "old filled request preserved and not trusted")
request(json(case2, "accept_loss", "x", ""))
check(field("state") == "submitted", "updated case accepted")
RV.stop()
files[REQ] = json(case2, "", "", "") .. "\n"
RV.locked("LEDGER_RECORDS_MISSING")
check(RV.case ~= case2 and files[REQ]:find(RV.case, 1, true) and field("state") == "waiting", "blank old template replaced")
RV.stop()

-- 12. 環境問題（含帳本沒載入）：記證據與報告，不寫範本、不輪詢、不受理
local frozen = json("whatever", "accept_loss", "x", "")
files[REQ] = frozen .. "\n"
RV.locked("LEDGER_GOS_LIMIT")
check(count("OnTickEvenPaused") == 0 and files[REQ] == frozen .. "\n" and field("state") == "environment"
    and field("cause") == "LEDGER_GOS_LIMIT", "environment cause is report-only")
RV.stop()
local st = O.R.st
O.R.st, O.R.meta, O.R.shardFacts = nil, nil, nil
local evN = select(2, files[EVI]:gsub("\n", ""))
RV.locked("LEDGER_CHECK_UNAVAILABLE")
check(count("OnTickEvenPaused") == 0 and field("state") == "environment" and field("ledgerId") == nil, "no ledger: report only")
check(select(2, files[EVI]:gsub("\n", "")) == evN + 1 and files[EVI]:find("shard=none", 1, true), "no ledger: one evidence line")
RV.stop()
O.R.st, O.R.meta = st, meta
O.R.shardFacts = nil

-- 13. 證據寫不進去：報告記 evidence=false 並警告
failWrite[EVI] = true
logN = #logs
RV.locked("LEDGER_RECORDS_MISSING")
check(field("evidence") == "false", "evidence failure reported")
local warned = false
for i = logN + 1, #logs do warned = warned or logs[i]:find("evidence.txt write failed", 1, true) ~= nil end
check(warned, "evidence failure warned")
RV.stop()
failWrite[EVI] = nil

-- 13b. 證據只在舊 Lua 根：首寫要把舊證據一起帶進私有根，舊根不動；舊證據讀不到就不建新檔
local oldEvidence = "case=old\tshard=1\n"
files[EVI], files[EVI .. ".pending.txt"], legacy[EVI] = nil, nil, oldEvidence -- 第 13 步失敗留下的快照不算
RV.locked("LEDGER_RECORDS_MISSING")
check(files[EVI] and files[EVI]:sub(1, #oldEvidence) == oldEvidence and files[EVI]:find("cause=LEDGER_RECORDS_MISSING", #oldEvidence, true),
    "first write keeps old-root evidence")
check(legacy[EVI] == oldEvidence and field("evidence") == "true", "old root untouched")
RV.stop()
files[EVI], unreadable[EVI] = nil, true
RV.locked("LEDGER_RECORDS_MISSING")
check(files[EVI] == nil and field("evidence") == "false", "unreadable old evidence is not shadowed")
RV.stop()
unreadable[EVI], legacy[EVI] = nil, nil

-- 13c. 證據的副本是空的：分不清前一次寫到哪，不管主檔在不在都不動
for _, main in ipairs({ oldEvidence, false }) do
    files[EVI], files[EVI .. ".pending.txt"] = main or nil, ""
    RV.locked("LEDGER_RECORDS_MISSING")
    check(files[EVI] == (main or nil) and files[EVI .. ".pending.txt"] == "" and field("evidence") == "false", "empty evidence copy stops the write")
    RV.stop()
end
files[EVI], files[EVI .. ".pending.txt"] = nil, nil

-- 14. 從頭到尾帳本與旁邊的匯出檔都沒被動過（shardFacts 在第 12 步由測試自己拿掉，這裡放回再比）
O.R.shardFacts = { [1] = { state = "read", expected = 1, records = 1, entries = 0 },
    [2] = { state = "missing", expected = 1, records = nil, entries = nil },
    [3] = { state = "read", expected = nil, records = 1, entries = 2 } }
check(snapshot() == ledgerBefore, "ledger state untouched")
check(files[DIR .. "vehicles.json"] == "{}", "export file untouched")
for path in pairs(files) do
    check(path:sub(1, #DIR) == DIR, "writes stay in the server folder: " .. path)
end

realPrint("test_recovery_inbox: " .. passed .. " checks passed")
