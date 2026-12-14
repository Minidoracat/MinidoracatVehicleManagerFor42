-- 專服帳本鎖定時只受理提案。主機工具在停服後獨立核對，不信任線上的案件或申請檔。
-- OwnershipSystem 先載入本檔，MVM.Own 與 MVM.Export 只在開服後讀。
if isClient() then return end
require "MinidoracatVehicleManager_API"

local MVM = MinidoracatVehicleManager
local RV = { POLL_MS = 5000, MAX_CHARS = 4096, MAX_REASON = 256, MAX_BACKUP = 9999 }
MVM.Recovery = RV

local REQUEST, STATUS, EVIDENCE = "recovery.request.json", "recovery.status.json", "recovery.evidence.txt"
local ENVIRONMENT = { LEDGER_GOS_LIMIT = true, LEDGER_CHECK_UNAVAILABLE = true }
local ACTIONS = { restore = true, verify = true, accept_loss = true }
local ALLOWED = { case = true, action = true, reason = true, confirm = true, backup = true }
local REQUIRED = { "case", "action", "reason", "confirm" }
local SHARD_STATES = { read = true, new = true, missing = true, unreadable = true, unknown = true, limit = true, duplicate = true }
local STATUS_ORDER = { "note", "case", "ledgerId", "revision", "state", "cause", "action", "backup", "error", "field", "evidence",
    "shardCount", "shards", "generatedAt" }
local NOTE = "Ownership changes are locked (RECOVERY_REQUIRED). The running server only records a proposal: it never unlocks,"
    .. " edits the ledger or picks a loss. To propose, edit " .. REQUEST .. ": keep case equal to the case below, set action to"
    .. " restore (optional backup number), verify or accept_loss, write a reason and leave confirm empty. Then stop the server"
    .. " and run the host recovery tool, which opens its own case and asks you to confirm again. If the request file holds"
    .. " another case, copy the case below into it or delete the file to get a fresh template."
local ENV_NOTE = "Ownership changes are locked by an environment problem (cause below). No request is accepted: fix the cause"
    .. " (too many GOS systems, or the save-file check is unavailable) and restart. " .. REQUEST .. " is left untouched."
local NULL = {} -- JSON null：鍵仍在（多出來的鍵不論值都要擋）

-- ------------------------------------------------------------------ files ---
-- Java 正常 EOF 回一個 nil，反射呼叫中斷卻沒有回值：讀到一半不能當成完整檔（同 42.23 分支 Files.checkedLine）
local function checkedLine(...)
    if select("#", ...) ~= 1 then error("read interrupted") end
    return ...
end

-- shortcut: 上限在 readLine 之後才比，單行數 MB 的檔仍會整行讀進來；真遇到再改逐字元讀
local function readLines(r, max)
    local lines, size = {}, 0
    while true do
        local line = checkedLine(r:readLine())
        if line == nil then return table.concat(lines, "\n", 1, #lines) end
        size = size + #line + 1
        if max and size > max + 1 then return nil end
        lines[#lines + 1] = line
    end
end

-- 回 text，或 nil 與 "missing"／"unreadable"／"too_long"（文字以 \n 接行、不含檔尾換行）
local function readText(path, max)
    local ok, r = pcall(getFileReader, path, false)
    if not ok or r == nil then
        local checked, exists = pcall(cacheFileExists, path)
        if checked and exists == false then return nil, "missing" end
        return nil, "unreadable"
    end
    local read, text = pcall(readLines, r, max)
    local closed = pcall(r.close, r)
    if not read or not closed then return nil, "unreadable" end
    if text == nil then return nil, "too_long" end
    return text
end

local function put(path, text, append)
    local w = getFileWriter(path, true, append)
    if w == nil then error("no writer") end
    w:write(text .. "\n")
    w:close()
end

local function writeText(path, text)
    return pcall(put, path, text, false) and readText(path, nil) == text
end

-- 只追加：讀回整檔，結尾是這次寫的才算留證（證據檔只在進鎖定時寫，檔小）
local function appendText(path, text)
    -- RC4 的 reader 會找到舊 Lua 根，appender 卻只寫私有根；首寫不能遮掉先前的證據。
    local F = MVM.Files
    if F then
        local old, why = F.resume(path, function(contents) return contents ~= nil end)
        if old == nil and why ~= "missing" then return false end
        return F.save(path, old and (old .. "\n" .. text) or text, old)
    end
    if not pcall(put, path, text, true) then return false end
    local all = readText(path, nil)
    return all ~= nil and all:sub(-#text) == text
end

-- ------------------------------------------------------------------- JSON ---
-- 申請檔只能是一層物件：值是字串、數字、true／false／null，巢狀與陣列都當壞檔（不遞迴，深層巢狀不會撐爆堆疊）。
-- 回 doc，或 nil 與 "invalid_json"／"duplicate_field"
local UNESC = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }
local function decode(s)
    -- 有些編輯器寫 BOM：Kahlua 字串是 UTF-16（讀成 U+FEFF），標準 Lua 是三個位元組
    if s:byte(1) == 65279 then s = s:sub(2) elseif s:sub(1, 3) == "\239\187\191" then s = s:sub(4) end
    local pos, n = 1, #s
    local function ws() pos = s:find("[^ \t\r\n]", pos) or n + 1 end
    local function str()
        local out = {}
        pos = pos + 1
        while true do
            local stop = s:find('[%c"\\]', pos)
            if stop == nil then return nil end
            out[#out + 1] = s:sub(pos, stop - 1)
            local c = s:sub(stop, stop)
            if c == '"' then pos = stop + 1; return table.concat(out, "", 1, #out) end
            if c ~= "\\" then return nil end -- 字串內的控制字元
            local e = s:sub(stop + 1, stop + 1)
            if e == "u" then
                local hex = s:sub(stop + 2, stop + 5)
                if hex:match("^%x%x%x%x$") == nil then return nil end
                local code = tonumber(hex, 16)
                -- 解出來的字只用來比對 ASCII 列舉值與算長度，非 ASCII 用 ? 代替就夠
                out[#out + 1] = code < 128 and string.char(code) or "?"
                pos = stop + 6
            elseif UNESC[e] then
                out[#out + 1] = UNESC[e]
                pos = stop + 2
            else return nil end
        end
    end
    local function value()
        local c = s:sub(pos, pos)
        if c == '"' then return str() end
        if s:sub(pos, pos + 3) == "true" then pos = pos + 4; return true end
        if s:sub(pos, pos + 4) == "false" then pos = pos + 5; return false end
        if s:sub(pos, pos + 3) == "null" then pos = pos + 4; return NULL end
        -- JSON 數字文法：-?(0|[1-9]\d*)(\.\d+)?([eE][-+]?\d+)?，之後要是 token 邊界
        local rest = s:sub(pos, pos + 40)
        local num = rest:match("^-?%d+")
        if num == nil or num:match("^-?0%d") then return nil end
        num = num .. (rest:sub(#num + 1):match("^%.%d+") or "")
        num = num .. (rest:sub(#num + 1):match("^[eE][-+]?%d+") or "")
        local after = rest:sub(#num + 1, #num + 1)
        if after ~= "" and after:match("^[ \t\r\n,}]") == nil then return nil end
        pos = pos + #num
        return tonumber(num)
    end
    ws()
    if s:sub(pos, pos) ~= "{" then return nil, "invalid_json" end
    pos = pos + 1
    ws()
    local doc = {}
    if s:sub(pos, pos) == "}" then
        pos = pos + 1
    else
        while true do
            ws()
            if s:sub(pos, pos) ~= '"' then return nil, "invalid_json" end
            local k = str()
            if k == nil then return nil, "invalid_json" end
            ws()
            if s:sub(pos, pos) ~= ":" then return nil, "invalid_json" end
            pos = pos + 1
            ws()
            local v = value()
            if v == nil then return nil, "invalid_json" end
            if doc[k] ~= nil then return nil, "duplicate_field" end
            doc[k] = v
            ws()
            local d = s:sub(pos, pos)
            pos = pos + 1
            if d == "}" then break end
            if d ~= "," then return nil, "invalid_json" end
        end
    end
    ws()
    if pos <= n then return nil, "invalid_json" end
    return doc
end

-- 空白範本：剛好四個鍵、只填了 case
local function isTemplate(doc)
    local keys = 0
    for k in pairs(doc) do
        if not ALLOWED[k] or k == "backup" then return false end
        keys = keys + 1
    end
    return keys == 4 and type(doc.case) == "string" and doc.action == "" and doc.reason == "" and doc.confirm == ""
end

local function reject(code, field) return { state = "rejected", error = code, field = field } end

-- 錯誤的 field 只會是 ALLOWED 裡的鍵名（不回顯申請檔原文）
local function check(doc)
    for k in pairs(doc) do if not ALLOWED[k] then return reject("unknown_field", nil) end end
    for _, k in ipairs(REQUIRED) do
        if doc[k] == nil then return reject("missing_field", k) end
        if type(doc[k]) ~= "string" then return reject("invalid_type", k) end
    end
    if doc.case ~= RV.case then return reject("stale_case", "case") end
    -- 確認碼只在主機工具輸入：線上收到非空值就不受理，也不寫進任何檔
    if doc.confirm ~= "" then return reject("confirm_not_accepted", "confirm") end
    if doc.action == "" and doc.reason == "" and doc.backup == nil then return { state = "waiting" } end
    if not ACTIONS[doc.action] then return reject("invalid_action", "action") end
    local b = doc.backup
    if b ~= nil then
        if doc.action ~= "restore" then return reject("unexpected_field", "backup") end
        if not MVM.isInt(b) or b < 1 or b > RV.MAX_BACKUP then return reject("invalid_type", "backup") end
    end
    local reason = doc.reason:match("^%s*(.-)%s*$")
    if #reason < 1 or #reason > RV.MAX_REASON then return reject("need_reason", "reason") end
    return { state = "submitted", action = doc.action, backup = b }
end

-- --------------------------------------------------------------- report ---
local function shardFacts(R)
    local facts, list, top = R.shardFacts, {}, 0
    if type(facts) ~= "table" then return list end
    for k in pairs(facts) do if MVM.isInt(k) and k > top then top = k end end
    for k = 1, top do
        local f = facts[k]
        if type(f) == "table" then
            list[#list + 1] = { k = k, state = SHARD_STATES[f.state] and f.state or "unknown",
                expected = MVM.isInt(f.expected) and f.expected or nil, records = MVM.isInt(f.records) and f.records or nil,
                entries = MVM.isInt(f.entries) and f.entries or nil }
        end
    end
    return list
end

local function token(v) return type(v) == "string" and (v:gsub("[^%w%-_]", "_")) or "unknown" end
local function count(v) return MVM.isInt(v) and MVM.Migration.intStr(v) or "unknown" end

-- 片級證據：一片一行；沒有片級結果（帳本沒載入）時寫一行 shard=none
local function appendEvidence(cause)
    local R = MVM.Own.R
    local meta = R.meta or {}
    local head = MVM.Export.utc(getTimestampMs()) .. "\tcase=" .. token(RV.case) .. "\tledger=" .. token(meta.ledgerId)
        .. "\trevision=" .. count(meta.ledgerRevision) .. "\tcause=" .. token(cause)
    local lines = {}
    for _, f in ipairs(shardFacts(R)) do
        lines[#lines + 1] = head .. "\tshard=" .. f.k .. "\tstate=" .. f.state .. "\texpected=" .. count(f.expected)
            .. "\trecords=" .. count(f.records) .. "\tentries=" .. count(f.entries)
    end
    if #lines == 0 then lines[1] = head .. "\tshard=none" end
    local ok = appendText(MVM.Export.folder() .. EVIDENCE, table.concat(lines, "\n", 1, #lines))
    if not ok then
        MVM.log(EVIDENCE .. " write failed: shard evidence was not kept. Do not delete or replace any gos_*.bin;"
            .. " stop the server and let the host recovery tool archive the save first.")
    end
    return ok
end

local function flush()
    if RV.pending == nil then return end
    if writeText(MVM.Export.folder() .. STATUS, RV.pending) then
        RV.pending, RV.warned = nil, nil
    elseif not RV.warned then
        RV.warned = true
        MVM.log(STATUS .. " write failed; retrying every poll")
    end
end

local function report(st)
    local X, R = MVM.Export, MVM.Own.R
    local meta = R.meta or {}
    local shards = shardFacts(R)
    for _, f in ipairs(shards) do f.__order = { "k", "state", "expected", "records", "entries" } end
    shards.__array = true
    RV.status = st
    RV.pending = X.json({ __order = STATUS_ORDER, note = RV.env and ENV_NOTE or NOTE, case = RV.case,
        ledgerId = type(meta.ledgerId) == "string" and meta.ledgerId or nil,
        revision = MVM.isInt(meta.ledgerRevision) and meta.ledgerRevision or nil, state = st.state, cause = token(RV.cause),
        action = st.action, backup = st.backup, error = st.error, field = st.field, evidence = RV.evidence,
        shardCount = MVM.isInt(meta.shardCount) and meta.shardCount or nil, shards = shards, generatedAt = X.utc(getTimestampMs()) })
    MVM.log("recovery request " .. st.state .. (st.action and (" " .. st.action) or "") .. (st.error and (" " .. st.error) or ""))
    flush()
end

-- ---------------------------------------------------------------- inbox ---
local function template()
    return MVM.Export.json({ __order = REQUIRED, case = RV.case, action = "", reason = "", confirm = "" })
end

function RV.poll()
    local path = MVM.Export.folder() .. REQUEST
    local text, why = readText(path, RV.MAX_CHARS)
    if (text ~= nil and text == RV.lastText) or (text == nil and why ~= "missing" and why == RV.lastWhy) then return flush() end
    local doc, err
    if text then doc, err = decode(text) end
    if why == "missing" or (doc and isTemplate(doc) and doc.case ~= RV.case) then
        local fresh = template()
        if writeText(path, fresh) then
            text, why, doc = fresh, nil, { case = RV.case, action = "", reason = "", confirm = "" }
        else
            text, why = nil, "template_write_failed"
            if why == RV.lastWhy then return flush() end
        end
    end
    RV.lastText, RV.lastWhy = text, why
    local st
    if why == "too_long" then st = reject("too_long", nil)
    elseif why then st = { state = "error", error = why }
    elseif doc == nil then st = reject(err, nil)
    else st = check(doc) end
    report(st)
end

function RV.tick()
    local t = getTimestampMs()
    if MVM.recent(t, RV.lastPollMs, RV.POLL_MS) then return end
    RV.lastPollMs = t
    RV.poll()
end

-- O.ready() 進 RECOVERY_REQUIRED（或帳本沒載入而查不了檔）時呼叫；同一場再呼叫只在原因變了時追加證據、重寫報告
function RV.locked(cause)
    if not isServer() or MVM.Own.maintenance then return end
    RV.case = RV.case or getRandomUUID()
    local changed = cause ~= RV.cause
    RV.cause = cause
    RV.env = ENVIRONMENT[cause] == true
    if changed then
        RV.evidence = appendEvidence(cause)
        RV.lastText, RV.lastWhy = nil, nil
    end
    if RV.env then
        RV.stopPolling()
        if changed then report({ state = "environment" }) end
        return
    end
    if not RV.ticking then
        RV.ticking = true
        Events.OnTickEvenPaused.Add(RV.tick)
    end
    RV.lastPollMs = getTimestampMs()
    RV.poll()
end

function RV.stopPolling()
    if RV.ticking then Events.OnTickEvenPaused.Remove(RV.tick) end
    RV.ticking = false
end

-- onStart 重置或正常轉 READY 時呼叫：停輪詢、忘掉本場案件；磁碟上的申請與報告留給主機工具
function RV.stop()
    RV.stopPolling()
    RV.case, RV.cause, RV.env, RV.evidence, RV.status = nil, nil, nil, nil, nil
    RV.lastText, RV.lastWhy, RV.lastPollMs, RV.pending, RV.warned = nil, nil, nil, nil, nil
end
