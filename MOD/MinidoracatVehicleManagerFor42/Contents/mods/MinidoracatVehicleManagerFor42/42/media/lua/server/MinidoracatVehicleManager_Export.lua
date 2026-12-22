-- 匯出與位置日誌（目錄見 Files.display；同一個服名或單人存檔名共用一個資料夾）：
-- 1. vehicles.json：給人看的綁定清單。帳本版本號有變才重寫、最多每 10 秒一次；單向輸出，改它不會回寫帳本。
-- 2. positions-<帳本 id>.txt：每個世界一份的車輛位置日誌。帳本只在世界存檔時落盤，但引擎在上下車、車上斷線、區塊卸載時就把車的座標
--    commit 進 vehicles.db（BaseVehicle.java:2496-2498,2555-2557、VehiclesDB2.java:864-880）。這裡在同樣的時機
--    追加一行，伺服器崩潰重啟時讀一次、把比帳本新的座標補回帳本，讓地圖與車隊清單指向車真正會出現的位置。
--    啟動時壓縮成每台車一行；還原須與世界及兩個資料根一起還原。
if isClient() then return end
require "MinidoracatVehicleManager_Files"
require "MinidoracatVehicleManager_OwnershipSystem"
require "MinidoracatVehicleManager_Migration"

local MVM = MinidoracatVehicleManager
local O, F = MVM.Own, MVM.Files
local X = { lastExportMs = 0 }
MVM.Export = X

local EXPORT_MS = 10000

local function now() return getTimestampMs() end

-- 一個世界一個資料夾：dedicated 用伺服器名，單人用存檔名
function X.folder()
    local name = isServer() and getServerName() or ("sp_" .. tostring(getWorld():getWorld()))
    name = tostring(name or ""):gsub("[^%w%-_]", "_")
    if name == "" or name == "sp_" then name = "default" end
    return "MinidoracatVehicleManager/" .. name .. "/"
end

-- ------------------------------------------------------------------ JSON ---
-- 陣列標記寫在表本身：放進模組層的集合會讓每次匯出建的整棵文件永遠回收不掉
local function arr(t) t.__array = true; return t end

local ESC = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
local HEX = "0123456789abcdef"
local function ctrl(c)
    if ESC[c] then return ESC[c] end
    local b = c:byte()
    local hi, lo = math.floor(b / 16), b - math.floor(b / 16) * 16
    return "\\u00" .. HEX:sub(hi + 1, hi + 1) .. HEX:sub(lo + 1, lo + 1)
end
local function str(s)
    return '"' .. (tostring(s):gsub('[%c"\\]', ctrl)) .. '"'
end

local function encode(v, indent, out)
    local tv = type(v)
    if tv == "table" then
        if v.__json then out[#out + 1] = v.__json; return end -- 已編好的列（列快取）
        local pad, inner = "\n" .. indent, "\n" .. indent .. "  "
        if v.__array then
            if #v == 0 then out[#out + 1] = "[]"; return end
            out[#out + 1] = "["
            for i = 1, #v do
                out[#out + 1] = (i > 1 and "," or "") .. inner
                encode(v[i], indent .. "  ", out)
            end
            out[#out + 1] = pad .. "]"
        else
            -- 物件：欄位依呼叫端給的 __order 輸出（可讀、穩定）
            local order = v.__order
            out[#out + 1] = "{"
            local first = true
            for _, k in ipairs(order or {}) do
                if v[k] ~= nil then
                    out[#out + 1] = (first and "" or ",") .. inner .. str(k) .. ": "
                    encode(v[k], indent .. "  ", out)
                    first = false
                end
            end
            out[#out + 1] = (first and "" or pad) .. "}"
        end
    elseif tv == "string" then
        out[#out + 1] = str(v)
    elseif tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then out[#out + 1] = "null"
        elseif v == math.floor(v) and math.abs(v) < 1e15 then out[#out + 1] = MVM.Migration.intStr(v)
        else out[#out + 1] = tostring(v) end
    elseif tv == "boolean" then
        out[#out + 1] = v and "true" or "false"
    else
        out[#out + 1] = "null"
    end
end

function X.json(v)
    local out = {}
    encode(v, "", out)
    return table.concat(out, "", 1, #out)
end

local function obj(order, t) t.__order = order; return t end

-- ms → "YYYY-MM-DD HH:MM:SS UTC"（Kahlua 沒有 os.date；公式見 Howard Hinnant civil_from_days）
function X.utc(ms)
    if type(ms) ~= "number" then return nil end
    local sec = math.floor(ms / 1000)
    local days = math.floor(sec / 86400)
    local rem = sec - days * 86400
    local z = days + 719468
    local era = math.floor(z / 146097)
    local doe = z - era * 146097
    local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
    local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
    local mp = math.floor((5 * doy + 2) / 153)
    local d = doy - math.floor((153 * mp + 2) / 5) + 1
    local m = mp < 10 and mp + 3 or mp - 9
    local y = yoe + era * 400 + (m <= 2 and 1 or 0)
    local function p2(n) return (n < 10 and "0" or "") .. MVM.Migration.intStr(n) end
    local hh, mm = math.floor(rem / 3600), math.floor(rem / 60) - math.floor(rem / 3600) * 60
    return MVM.Migration.intStr(y) .. "-" .. p2(m) .. "-" .. p2(d) .. " " .. p2(hh) .. ":" .. p2(mm) .. ":" .. p2(rem - math.floor(rem / 60) * 60) .. " UTC"
end

-- ---------------------------------------------------------------- export ---
-- 移出世界（拖車裝走、被移除）的車不給 sqlId：舊號重啟後會被別台車回收，改給 outOfWorldSince（接回後恢復新 sqlId）
local VEHICLE_FIELDS = { "owner", "name", "model", "state", "claimedAt", "lastKnown", "sharedWith", "faction", "public", "oid",
    "sqlId", "outOfWorldSince" }

local function actionsOf(bits)
    local out = arr({})
    for _, a in ipairs(MVM.ACTION_ORDER) do
        if a ~= "MANAGE" and MVM.hasBit(bits or 0, MVM.ACTIONS[a]) then out[#out + 1] = a end
    end
    return out
end

local function vehicleRow(oid, rec)
    local shared = arr({})
    for _, g in ipairs(rec.grants or {}) do
        shared[#shared + 1] = obj({ "user", "actions" }, { user = g.user, actions = actionsOf(g.bits) })
    end
    local row = obj(VEHICLE_FIELDS, {
        owner = rec.ownerUser, name = rec.customName ~= "" and rec.customName or nil,
        model = tostring(rec.vehicleScript or "?"):gsub("^.-%.", ""), state = rec.recordState,
        claimedAt = X.utc(rec.claimedAtMs), sharedWith = shared, oid = oid,
        sqlId = not rec.removedAtMs and rec.sqlIdHint or nil, outOfWorldSince = X.utc(rec.removedAtMs),
        lastKnown = rec.lastKnownX and obj({ "x", "y", "z", "at" }, { x = math.floor(rec.lastKnownX), y = math.floor(rec.lastKnownY),
            z = math.floor(rec.lastKnownZ or 0), at = X.utc(rec.lastKnownAtMs) }) or nil,
        faction = rec.factionShare and obj({ "name", "state", "actions" }, { name = rec.factionName, state = rec.factionState,
            actions = actionsOf(rec.factionActionBits) }) or nil,
        public = (rec.publicBits or 0) > 0 and actionsOf(rec.publicBits) or nil,
    })
    return row, tostring(rec.ownerUser) .. "\t" .. tostring(row.name or row.model) .. "\t" .. oid
end

local function pendingRow(id, e)
    local row = obj({ "owner", "model", "lastX", "lastY", "legacyId" }, { owner = e.ownerUser,
        model = tostring(e.vehicleScript or "?"):gsub("^.-%.", ""), lastX = e.lastX, lastY = e.lastY,
        legacyId = MVM.Migration.intStr(id) })
    return row, tostring(e.ownerUser) .. "\t" .. row.legacyId
end

-- 列快取：一列的輸出只取決於 fields 列出的來源欄位（車輛列另加 grants 的 user／bits）。匯出時逐欄和上次比，全相同就沿用
-- 上次編好的 JSON 與排序鍵，不重建整列（時間格式化、動作清單、字串跳脫是匯出的大頭）。不靠 revision：有些寫入點不 bump。
-- 每次匯出換一份新表，刪掉的紀錄跟著淘汰。列要加欄位時，讀到的來源欄位也要加進 fields，否則改了不會重編
local REC_FIELDS = { "ownerUser", "customName", "vehicleScript", "recordState", "claimedAtMs", "removedAtMs", "sqlIdHint",
    "lastKnownX", "lastKnownY", "lastKnownZ", "lastKnownAtMs", "factionShare", "factionName", "factionState",
    "factionActionBits", "publicBits" }
local PENDING_FIELDS = { "ownerUser", "vehicleScript", "lastX", "lastY" }
X.rowCache, X.pendingCache, X.rowOrder, X.pendingOrder = {}, {}, nil, nil

local function unchanged(c, src, fields, grants)
    if c == nil then return false end
    for i = 1, #fields do if c[i] ~= src[fields[i]] then return false end end
    if not grants then return true end
    local n = 0
    for i, g in ipairs(src.grants or {}) do
        if c.users[i] ~= g.user or c.bits[i] ~= g.bits then return false end
        n = i
    end
    return n == c.n
end

-- 列編在陣列元素的縮排（文件第 2 層）上：和整份一起編的位元組相同
local function cached(cache, nextCache, id, src, fields, grants, build)
    local c = cache[id]
    if not unchanged(c, src, fields, grants) then
        local row, key = build(id, src)
        local out = {}
        encode(row, "    ", out)
        c = { __json = table.concat(out, "", 1, #out), key = key, id = id }
        for i = 1, #fields do c[i] = src[fields[i]] end
        if grants then
            c.users, c.bits, c.n = {}, {}, 0
            for i, g in ipairs(src.grants or {}) do c.users[i], c.bits[i], c.n = g.user, g.bits, i end
        end
    end
    nextCache[id] = c
    return c
end

-- 一個表（車輛或待轉）的所有列，依排序鍵排好；回 新快取、列、id 順序。
-- 排序鍵含 oid／legacyId，不會重複，所以順序只由鍵決定：每列都在上次就有、鍵也沒變（列數相同＝同一批 id）時，
-- 直接照上次的 id 順序排，不重新排序
local function collect(src, cache, prevOrder, fields, grants, build)
    local nextCache, list, n, same = {}, {}, 0, prevOrder ~= nil
    for id, s in pairs(src) do
        local old = cache[id]
        local c = cached(cache, nextCache, id, s, fields, grants, build)
        if old == nil or old.key ~= c.key then same = false end
        n = n + 1
        list[n] = c
    end
    if same and n == #prevOrder then
        for i, id in ipairs(prevOrder) do list[i] = nextCache[id] end
        return nextCache, list, prevOrder
    end
    local keys = {}
    for _, c in ipairs(list) do keys[c] = c.key end
    list = MVM.sortByKey(list, keys)
    local order = {}
    for i, c in ipairs(list) do order[i] = c.id end
    return nextCache, list, order
end

function X.document()
    local st = O.state()
    local vehicles, pending
    X.rowCache, vehicles, X.rowOrder = collect(st.recordsByOid, X.rowCache, X.rowOrder, REC_FIELDS, true, vehicleRow)
    X.pendingCache, pending, X.pendingOrder = collect(st.pendingRebindByLegacyKey, X.pendingCache, X.pendingOrder,
        PENDING_FIELDS, false, pendingRow)
    return obj({ "note", "generatedAt", "server", "ledgerId", "ledgerRevision", "count", "vehicles", "waitingForMVCKVehicle" }, {
        note = "Read-only export of the Minidoracat Vehicle Manager ledger. Editing this file changes nothing.",
        generatedAt = X.utc(now()), server = isServer() and getServerName() or nil, ledgerId = st.ledgerId,
        ledgerRevision = st.ledgerRevision, count = #vehicles, vehicles = arr(vehicles), waitingForMVCKVehicle = arr(pending) })
end

function X.writeExport()
    local path = X.folder() .. "vehicles.json"
    local ok = F.write(path, X.json(X.document()))
    if (not ok and not X.exportFailed) or (ok and (X.exportedRevision == nil or X.exportFailed)) then
        MVM.log((ok and "Export: " or "Export failed; will retry: ") .. F.display(path))
    end
    X.exportFailed = not ok
    return ok
end

-- ------------------------------------------------------------ positions ---
local function journalPath() return X.folder() .. "positions-" .. O.state().ledgerId .. ".txt" end

local function num(n) return tostring(math.floor(n * 100 + 0.5) / 100) end

local function positionLine(oid, rec)
    return oid .. "\t" .. num(rec.lastKnownX) .. "\t" .. num(rec.lastKnownY) .. "\t" .. num(rec.lastKnownZ or 0) .. "\t"
        .. MVM.Migration.intStr(rec.lastKnownAtMs or 0)
end

local function parseJournal(text, header)
    local latest = {}
    if not text then return latest end
    local lines = F.lines(text)
    local first = lines()
    if first ~= header then
        if first:match("^ledger\t[%w%-]+$") then return nil, "ledger mismatch" end
        return nil
    end
    for line in lines do
        local oid, x, y, z, t = line:match("^([%w%-]+)\t([%d%.%-]+)\t([%d%.%-]+)\t([%d%.%-]+)\t(%d+)$")
        if not oid then return nil end
        x, y, z, t = tonumber(x), tonumber(y), tonumber(z), tonumber(t)
        if not x or not y or not z or (x + y + z) * 0 ~= 0 or not MVM.isInt(t) then return nil end
        if not latest[oid] or t >= latest[oid].t then latest[oid] = { x = x, y = y, z = z, t = t, line = line } end
    end
    return latest
end

local function journalFailed(reason, where)
    X.journalApplied, X.retryMs = false, now()
    local message = "Position journal stopped (" .. tostring(reason) .. "); check " .. where
    if X.journalError ~= message then
        X.journalError = message
        MVM.log(message)
    end
    return 0
end

local function sharedWhere()
    local path = X.folder() .. "positions.txt"
    return F.display(path) .. " or Zomboid/Lua/" .. path
end

-- 0.20.1 以前同服名的世界共用 positions.txt。只讀不寫：別的世界的、壞掉的都留在原處，每次冷開再看一次，
-- 換回那個世界或修好檔案後仍補得回來。回 nil＝暫時讀不到，不能當成沒有檔。
local function sharedJournal(header)
    local path = X.folder() .. "positions.txt"
    local function parse(raw) return parseJournal(raw, header) end
    local main, unread = F.read(path)
    if unread == "unreadable" then return nil end
    local first = main and F.lines(main)()
    local latest, problem, text, why
    if first and first:match("^ledger\t[%w%-]+$") and header:sub(1, #first) ~= first then
        problem = "ledger mismatch" -- 表頭已確定不是本世界（也不是寫到一半的本世界），不必等它的副本讀得到
    else
        text, why = F.peek(path, parse)
        if why == "unreadable" then return nil end
        if why == "missing" then return {} end
        text = text or main -- 副本接不上時，主檔本身完整就照用
        if text then latest, problem = parse(text) end
    end
    if not latest then
        MVM.log("Shared position journal not used (" .. (problem or why or "invalid data") .. "); left unchanged: " .. sharedWhere())
    elseif why and why ~= "recovered" then
        MVM.log("Shared position journal read without its pending copy (" .. why .. "); left unchanged: " .. sharedWhere())
    end
    return latest or {}
end

local function ready()
    if not O.ready() then return false end
    local key = O.state().ledgerId
    if key ~= X.world then
        X.world, X.journalApplied, X.retryMs, X.compacted, X.journalError, X.shared = key, false, nil, false, nil, nil
        X.exportedRevision, X.lastExportMs = nil, 0
    end
    return true
end

-- 第一筆位置事件可能早於第一個 tick。回放與首寫只走這一條路，不先建檔。
function X.applyJournal()
    if not ready() or (X.retryMs and MVM.recent(now(), X.retryMs, EXPORT_MS)) then return 0 end
    local st, path = O.state(), journalPath()
    local header = "ledger\t" .. st.ledgerId
    local own, text = F.load(path, function(raw) return parseJournal(raw, header) end)
    if not own and F.unstarted(path) then own, text = {}, nil end
    X.shared = X.shared or sharedJournal(header)
    -- 其中一份讀不了時仍先補回另一份的位置；兩份都讀得了才寫檔。
    local latest = own or {}
    for oid, p in pairs(X.shared or {}) do
        if not latest[oid] or p.t > latest[oid].t then latest[oid] = p end
    end
    local applied, fromShared = 0, 0
    for oid, p in pairs(latest) do
        local rec = st.recordsByOid[oid]
        if not p.replayed and rec and O.AUTHORIZABLE[rec.recordState] and p.t > (rec.lastKnownAtMs or 0) then
            rec.lastKnownX, rec.lastKnownY, rec.lastKnownZ, rec.lastKnownAtMs = p.x, p.y, p.z, p.t
            O.bump(rec)
            applied = applied + 1
            if X.shared and X.shared[oid] == p then fromShared = fromShared + 1 end
        end
        p.replayed = true -- 重試期間共用檔的同一列不再套第二次
    end
    if applied > 0 then
        MVM.log("restored " .. applied .. " newer vehicle positions (" .. fromShared .. " from the shared positions.txt; server did not save before stopping)")
        O.audit("WARN", "POSITIONS_RESTORED", { count = applied })
    end
    if not own then return journalFailed(text, F.display(path)) end
    if not X.shared then return journalFailed("unreadable", sharedWhere()) end
    local rows = { header }
    for oid, rec in pairs(st.recordsByOid) do
        if rec.lastKnownX and O.AUTHORIZABLE[rec.recordState] then rows[#rows + 1] = positionLine(oid, rec) end
    end
    -- 首讀受阻時車也能解除。只在冷開第一輪淘汰帳本已不含的車，不靠首次成功的時間猜。
    for oid, p in pairs(latest) do
        local rec = st.recordsByOid[oid]
        if (rec and (not rec.lastKnownX or not O.AUTHORIZABLE[rec.recordState]))
            or (not rec and (X.compacted or X.retryMs)) then rows[#rows + 1] = p.line end
    end
    local snapshot = table.concat(rows, "\n", 1, #rows)
    X.compacted = true
    if not F.save(path, snapshot, text) then return journalFailed("write failed", F.display(path)) end
    -- 讀回和原文完全相同時，不能據此推斷新根已有檔；下筆變更還是整份切換。
    X.canAppend, X.journalLength = snapshot ~= text, #snapshot
    X.journalApplied, X.retryMs, X.journalLines, X.journalError, X.shared = true, nil, 0, nil, {}
    return applied
end

function X.notePosition(rec)
    if not rec.lastKnownX or not ready() then return end
    -- observeVehicle 已更新 rec，壓縮時已包含本筆。不無限延長需要讀回的日誌。
    if not X.journalApplied or not X.canAppend or X.journalLines >= 256 then
        X.applyJournal()
        return
    end
    local line = positionLine(rec.oid, rec)
    local appended = F.append(journalPath(), line, X.journalLength)
    if appended == nil then X.applyJournal(); return end
    if not appended then return journalFailed("append failed", F.display(journalPath())) end
    X.journalLines, X.journalLength = X.journalLines + 1, X.journalLength + #line + 1
end

O.onPositionSaved = X.notePosition

function X.tick()
    if not ready() then return end
    local st = O.state()
    if not X.journalApplied then X.applyJournal() end
    local t = now()
    if MVM.recent(t, X.lastExportMs, EXPORT_MS) or X.exportedRevision == st.ledgerRevision then return end
    X.lastExportMs = t
    if X.writeExport() then X.exportedRevision = st.ledgerRevision end
end

Events.OnTickEvenPaused.Add(X.tick)
