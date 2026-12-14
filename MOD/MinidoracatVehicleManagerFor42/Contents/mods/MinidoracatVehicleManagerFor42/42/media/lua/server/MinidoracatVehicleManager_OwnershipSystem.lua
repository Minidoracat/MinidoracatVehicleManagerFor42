-- 所有權帳本（server-only）：SGlobalObjectSystem 衍生系統只存單一鍵 state（計畫 §4.1），
-- 身分真相鏈 §4.2、狀態機 §4.5、sentinel §4.3、權限 §5（含租用名額到期鎖定 rec.lock）。Server.lua 只做命令驗證與投遞，所有判定在這裡。
-- 不讀車身 modData 做授權：client 可經 ObjectModDataPacket 覆寫車身 modData（E2E trust-mp 實證）；
-- 見證寫在零件 modData，只作一致性證據。
if isClient() then return end
require "MinidoracatVehicleManager_API"
require "MinidoracatVehicleManager_Recovery"
require "Map/SGlobalObjectSystem"
require "Vehicles/TimedActions/ISRemoveBurntVehicle"

local MVM = MinidoracatVehicleManager
local O = {}
MVM.Own = O

local SYSTEM_NAME = "MinidoracatVehicleManagerOwnership"
local SENTINEL_KEY = "MinidoracatVehicleManagerSentinel"
local WITNESS_KEY = "MinidoracatVehicleManager"
local WITNESS_HOSTS = { "Engine", "Battery", "TrailerTrunk", "TruckBed" }
local SCHEMA_VERSION = 1
-- 分片（沒有全服綁定上限）：單一 GOS 系統存檔共用 10 MiB SliceBuffer、超過就在「已截斷檔案」後拋錯（SGlobalObjectSystem.java:273-298），
-- 所以大表分散到多個 GOS 系統檔。每片筆數上限依最壞情況估：16 位成員、名稱滿長約 2 KB／筆（Phase 0 實測全欄位 1,717 B），
-- 2000 筆約 4 MB；小項目（登入紀錄、名額、待轉）每筆 ≤150 B，20000 筆約 3 MB，合計仍在 10 MiB 內。
-- 全伺服器的 GOS 系統數（原版 5 個＋所有 MOD）以 1 byte 送給客戶端（SGlobalObjects.java:103-104），客戶端用有號 byte 讀
-- （CGlobalObjects.java:105），超過 127 所有 MOD 的客戶端 GOS 都會壞：開新分片前總數必須低於 systemBudget（留空間給別的 MOD）。
-- 本 MOD 自己最多 60 片（約 12 萬筆）。
O.SHARDED_MAPS = { "recordsByOid", "ownerActivity", "knownUsers", "quotaOverrides", "pendingRebindByLegacyKey", "migratedLegacyIds",
    "identityBindings", "guardOverrides", "rvStays" }
O.SHARD_LIMITS = { records = 2000, entries = 20000, shards = 60, systemBudget = 100 }
local DAY_MS, HOUR_MS = 86400000, 3600000
-- 授權裝車後拖車改 keyId 的認領期限（裝車命令與 keyId 改變在同一次處理，下一個 tick 就觀測；給重啟以外的延遲留餘裕）
O.KEYID_TOW_MS = 60000

O.AUTHORIZABLE = { ACTIVE = true, WITNESS_STALE = true, PENDING_RELEASE = true, QUARANTINED = true }
O.TOMBSTONE = { ORPHANED = true, DESTROYED = true, RELEASED = true }

-- RAM derived state（§4.1）：開機由 recordsByOid 重建，不存檔。outOfWorld＝已移出世界（removedAtMs）的可授權紀錄；
-- keyIdPending＝授權裝車後拖車紀錄 oid → { keyId＝被裝車的 keyId, atMs }（O.noteLoad）；
-- loadPending＝授權裝車後被裝車紀錄 oid → { sqlId, oid＝拖車那時的紀錄, atMs }（O.noteLoad；同一個 tick 內車真的移出世界才寫進紀錄）；
-- rooms＝oid → 記了車內房間（roomX／roomY，O.noteRoom）的紀錄
local R = { bySqlId = {}, byKeyId = {}, byOwner = {}, status = "INIT", loaded = "none",
    denyAgg = {}, factionRefs = {}, suspectKeys = {}, lastMaintMs = 0, lastScanMs = 0,
    shards = {}, where = {}, st = nil, overrides = {}, outOfWorld = {}, keyIdPending = {}, loadPending = {}, rooms = {} }
O.R = R

local function now() return getTimestampMs() end
local function s(v) if v == nil then return "" end return tostring(v) end

-- ---------------------------------------------------------------- audit ---
-- §14：tab 分隔固定欄位，先清 \r\n\t[]；writeLog 每行 flush、超過 10 MB 截斷，所以 DENY 聚合
local function clean(v) return (s(v):gsub("[\r\n\t%[%]]", "_")) end

function O.audit(severity, event, f)
    f = f or {}
    local pos = ""
    if f.x then pos = math.floor(f.x) .. "," .. math.floor(f.y) .. "," .. math.floor(f.z or 0) end
    local line = table.concat({ clean(now()), clean(severity), clean(event), clean(f.actor), clean(f.role),
        clean(f.oid), clean(f.epoch), clean(f.owner), clean(f.vehicle), clean(pos), clean(f.reason),
        clean(f.count or 1) }, "\t", 1, 12)
    writeLog("MVM", line)
    if severity ~= "INFO" then MVM.log(event .. " " .. clean(f.reason) .. " oid=" .. clean(f.oid)) end
end

function O.deny(actor, action, oid, reason)
    local key = s(actor) .. "|" .. s(action) .. "|" .. s(oid) .. "|" .. s(reason)
    R.denyAgg[key] = (R.denyAgg[key] or 0) + 1
end

local function flushDenies()
    for key, count in pairs(R.denyAgg) do
        local a, act, oid, reason = key:match("^(.-)|(.-)|(.-)|(.*)$")
        O.audit("WARN", "DENY", { actor = a, role = act, oid = oid, reason = reason, count = count })
    end
    R.denyAgg = {}
end

-- ------------------------------------------------------------- identity ---
-- 家族約定 pz-family-docs/conventions.md「玩家身分」。MP：登入名；SP：本機 slot（SP 的 username 是角色姓名，換角色即變，§4.4）。
-- 伺服器上的 getUsername() 由客戶端決定（重生與分割畫面加入時設成 username，ConnectCoopPacket.java:72-97、
-- GameServer.java:2876），不能單獨當身分。所以分割畫面第 2～4 位玩家一律沒有身分；Steam 模式下名字要對上綁定表的
-- SteamID（連線驗證過的 Steam 帳號，GameServer.java:2871-2872）。
-- 第一次管理員匯入前，沒有綁定的名字沿用名字判定（既有玩家不會在匯入前全部失去身分）；no-steam 沒有驗證因子。
-- getSteamID 進 Lua 會捨入到 16 的倍數（Long→Double，KahluaNumberConverter.java:103-116）：只拿 number 比對，不轉字串
O.steamMode = function() return getSteamModeActive() == true end -- E2E 在 no-steam 伺服器覆寫
O.sidOf = function(player) return player:getSteamID() end

function O.principal(player)
    if player == nil then return nil end
    if not isServer() then return "local:" .. tostring(player:getPlayerNum()) end
    if player:getPlayerNum() ~= 0 then return nil end
    local name = player:getUsername()
    if type(name) ~= "string" or name == "" then return nil end
    if not O.steamMode() then return name end
    local st = O.state()
    if st == nil then return nil end
    local b = st.identityBindings[name]
    if b == nil then return st.identityImportedAtMs == nil and name or nil end
    if b.reserved or b.sid ~= O.sidOf(player) then return nil end
    return name
end

-- 伺服器上 OnNewGame 只由 CreatePlayerPacket 觸發（首次進場、重生、分割畫面加入都會送），觸發前名字＝連線登入名、
-- SteamID＝連線（CreatePlayerPacket.java:296-301）→ 可信的綁定來源。已綁定（或保留）的名字不改，只記 BIND_CONFLICT
function O.onNewGame(player)
    if not isServer() or player == nil or not O.steamMode() or not O.ready() then return end
    local name, sid = player:getUsername(), O.sidOf(player)
    if type(name) ~= "string" or name == "" or type(sid) ~= "number" or sid <= 0 then return end
    local b = O.state().identityBindings[name]
    if b == nil then
        O.mapSet("identityBindings", name, { sid = sid, atMs = now(), src = "NEWGAME" })
        O.bump(nil)
        O.audit("INFO", "BIND", { actor = name, reason = "NEWGAME" })
    elseif b.reserved or b.sid ~= sid then
        O.audit("WARN", "BIND_CONFLICT", { actor = name, reason = b.reserved and "RESERVED" or "SID_MISMATCH" })
    end
end
Events.OnNewGame.Add(O.onNewGame)

-- 第一次匯入後，帳本要記一個還沒綁定的名字（MVCK 匯入的車主）→ 保留，日後同名新帳號不會被 OnNewGame 自動綁上
function O.reserveUnbound(name)
    local st = O.state()
    if name == nil or st.identityImportedAtMs == nil or st.identityBindings[name] ~= nil then return false end
    O.mapSet("identityBindings", name, { reserved = true, atMs = now(), src = "IMPORT" })
    O.audit("WARN", "BIND_RESERVED", { owner = name })
    return true
end

-- 管理員匯入 whitelist：rows＝{ u＝帳號, s＝精確 SteamID 字串或 "" }（Server.lua 已驗格式）。
-- tonumber 就是 Double.parseDouble（KahluaUtil.java:293），和 Long→Double 同為就近捨入，得到同一個數。
-- 沒綁定的新增；SteamID 不同或保留中的列成衝突（記在記憶體，管理員確認後 rebindConflicts）；
-- 帳本裡有車、有分享或 MVCK 待轉，卻不在 whitelist 的名字（帳號已刪，或分割畫面／改名留下的）→ 保留
function O.importIdentities(rows, actor)
    local st, t = O.state(), now()
    local res = { bound = 0, same = 0, missing = 0, reserved = 0, conflicts = {}, collisions = {} }
    local listed, bySid, sids = {}, {}, {}
    for _, row in ipairs(rows) do
        local name = row.u
        listed[name] = true
        if row.s == "" then
            res.missing = res.missing + 1
        else
            local sid = tonumber(row.s)
            local first = bySid[sid]
            if first == nil then
                bySid[sid] = row
            elseif first.s ~= row.s then -- 兩個 Steam 帳號捨入成同一個數：彼此無法區分，列給管理員
                if not first.collided then first.collided = true; res.collisions[#res.collisions + 1] = first.u end
                res.collisions[#res.collisions + 1] = name
            end
            sids[name] = sid
            local b = st.identityBindings[name]
            if b == nil then
                O.mapSet("identityBindings", name, { sid = sid, atMs = t, src = "IMPORT" })
                res.bound = res.bound + 1
            elseif not b.reserved and b.sid == sid then
                res.same = res.same + 1
            else
                res.conflicts[#res.conflicts + 1] = name
            end
        end
    end
    st.identityImportedAtMs = t
    local function reserve(name)
        if name ~= nil and not listed[name] and O.reserveUnbound(name) then res.reserved = res.reserved + 1 end
    end
    for _, rec in pairs(st.recordsByOid) do
        if O.AUTHORIZABLE[rec.recordState] then
            reserve(rec.ownerUser)
            for _, g in ipairs(rec.grants or {}) do reserve(g.user) end
        end
    end
    for _, e in pairs(st.pendingRebindByLegacyKey) do reserve(e.ownerUser) end
    R.identityConflicts = { names = res.conflicts, sids = sids }
    O.bump(nil)
    O.audit("WARN", "IDENTITY_IMPORT", { actor = actor, role = "ADMIN", count = #rows, reason = "bound=" .. res.bound
        .. " same=" .. res.same .. " missing=" .. res.missing .. " reserved=" .. res.reserved
        .. " conflicts=" .. #res.conflicts .. " collisions=" .. #res.collisions })
    for _, name in ipairs(res.conflicts) do O.audit("WARN", "BIND_CONFLICT", { actor = actor, owner = name, reason = "IMPORT" }) end
    for _, name in ipairs(res.collisions) do O.audit("WARN", "BIND_CONFLICT", { actor = actor, owner = name, reason = "COLLISION" }) end
    return res
end

-- 管理員確認：上次匯入列出的衝突全部改綁成 whitelist 的 SteamID（保留名解除保留）。回改綁數；沒有匯入結果回 nil
function O.rebindConflicts(actor)
    local c = R.identityConflicts
    if c == nil then return nil end
    R.identityConflicts = nil
    for _, name in ipairs(c.names) do
        O.mapSet("identityBindings", name, { sid = c.sids[name], atMs = now(), src = "REBIND" })
        O.audit("WARN", "BIND_MOVE", { actor = actor, role = "ADMIN", owner = name })
    end
    if #c.names > 0 then O.bump(nil) end
    return #c.names
end

function O.isAdmin(player)
    if not isServer() or player == nil or Capability == nil then return false end
    return checkPermissions(player, Capability.ManipulateVehicle) == true
end

-- 管理員越權（面板開關）：只存記憶體，帳號 → 開啟當時的 IsoPlayer。重新登入（或死亡重生）換成新物件、
-- 伺服器重啟清空，都會自動失效；判定時仍要求目前有管理權限
function O.overrideActive(player)
    local who = O.principal(player)
    return who ~= nil and R.overrides[who] == player and O.isAdmin(player)
end

function O.setOverride(player, enabled)
    if not O.isAdmin(player) then return false end
    local who = O.principal(player)
    R.overrides[who] = enabled and player or nil
    O.audit("WARN", "ADMIN_OVERRIDE", { actor = who, role = "ADMIN", reason = enabled and "ON" or "OFF" })
    return true
end

-- DropOffWhiteListAfterDeath=true 會刪帳號、同名可重註冊繼承舊車（§4.4）→ 拒新 claim
function O.configBlocked()
    if not isServer() then return false end
    local opts = getServerOptions and getServerOptions()
    return opts ~= nil and opts:getBoolean("DropOffWhiteListAfterDeath") == true
end

-- ------------------------------------------------------------------ GOS ---
local Ledger = SGlobalObjectSystem:derive("MVMOwnershipLedger")

function Ledger:new()
    return SGlobalObjectSystem.new(self, SYSTEM_NAME)
end

-- 主系統只存小的中繼資料（ledgerId、revision、schema、分片數、遷移摘要）；大表在分片系統
local function freshMeta()
    return { schemaVersion = SCHEMA_VERSION, ledgerId = getRandomUUID(), ledgerRevision = 0, shardCount = 1 }
end

-- 分片系統：只存 "data"，不持有全域物件；GOS 會對系統表呼叫下面兩個方法，缺了會拋錯（SGlobalObjectSystem.java:111-162）
local Shard = {}
Shard.__index = Shard
function Shard:getInitialStateForClient() return nil end
function Shard:OnClientCommand(command, playerObj)
    O.deny(playerObj and O.principal(playerObj), "GOS_COMMAND", nil, "GOS_COMMAND_REFUSED")
end
function Shard:isValidIsoObject() return false end
function Shard:OnChunkLoaded() end

-- 磁碟上有沒有這個系統的 GOS 檔：只看檔在不在（0 bytes、檔頭壞的也算在），不註冊（註冊了就佔全服 GOS 名額，存檔時還會寫出檔）。
-- 和 GOS 存讀同一個存檔資料夾（42.22.2 LuaManager.java:5537-5539、42.23 RC4 :5658-5661；SGlobalObjectSystem.java:150-152）。
-- nil＝查不了（函式不在，或被擋：42.23 RC1／RC2 擋 MOD 呼叫，console 記下例外、Lua 拿到 nil，MethodCaller.java:34-50）；
-- 呼叫端不能把 nil 當成沒有檔
local function fileFound(name)
    if type(checkSaveFileExists) ~= "function" then return nil end
    local found = checkSaveFileExists("gos_" .. name .. ".bin")
    if type(found) ~= "boolean" then return nil end
    return found
end
local function shardFound(k) return fileFound(SYSTEM_NAME .. "_" .. k) end

-- 讀一片、不註冊：建構子不進全服清單（加進清單的只有 SGlobalObjects.newSystem，SGlobalObjects.java:41-50），讀檔例外由引擎接住
-- （SGlobalObjectSystem.java:240-272）。這兩個類別 42.22.2 與 42.23 RC4 只差檔頭版本號與路徑檢查。
-- "ok", data＝整個檔讀完、只有 data、裡面只有帳本的表、沒有全域物件；"bad"＝有檔的證據（讀出任何鍵或讀完整個檔）卻不合格
-- （截斷時巢狀表整張讀完才掛回外層，KahluaTableImpl.java:319-333，所以 data 在但沒讀完也算 bad）；
-- "none"＝什麼都沒讀到：沒有檔、0 bytes、檔頭壞都長這樣，要靠查檔分
local MAPSET = {}
for _, m in ipairs(O.SHARDED_MAPS) do MAPSET[m] = true end
local function peekClass()
    local cls = zombie and zombie.globalObjects and zombie.globalObjects.SGlobalObjectSystem
    return cls ~= nil and cls.new ~= nil and cls or nil
end
local function readShard(k)
    local peek = peekClass().new(SYSTEM_NAME .. "_" .. k)
    if O.maintenance then print("[VM-MAINT] READ " .. k) end
    peek:load()
    if O.maintenance then print("[VM-MAINT] END " .. k) end
    local md, ver = peek:getModData(), peek:loadedWorldVersion()
    local any, ok = false, ver >= 0 and peek:getObjectCount() == 0
    for key, v in pairs(md) do
        any = true
        if key ~= "data" or type(v) ~= "table" then ok = false end
    end
    if ok and md.data ~= nil then
        for m, t in pairs(md.data) do if not MAPSET[m] or type(t) ~= "table" then ok = false end end
        if ok then return "ok", md.data end
    end
    return (any or ver >= 0) and "bad" or "none"
end

-- 接手讀好的資料：newSystem 只建系統、不讀檔（registerSystem 才會再 load 一次，SGlobalObjects.java:31-39），存檔照常寫 data
local function adopt(k, data)
    local system = SGlobalObjects.newSystem(SYSTEM_NAME .. "_" .. k)
    system:setModDataKeys({ "data" })
    system:setObjectModDataKeys({})
    system:setObjectSyncKeys({})
    local md = system:getModData()
    setmetatable(md, Shard)
    md.data = data or {}
    for _, m in ipairs(O.SHARDED_MAPS) do if type(md.data[m]) ~= "table" then md.data[m] = {} end end
    local sh = { k = k, data = md.data, records = 0, entries = 0 }
    R.shards[k] = sh
    R.meta.sizes[k] = { 0, 0 }
    return sh
end

-- 每片的筆數同時記在主檔（meta.sizes）：主檔與分片在同一次存檔從同一份記憶體寫出，重開時拿來認出沒讀回來的分片
local function countInto(sh, map, d)
    if map == "recordsByOid" then sh.records = sh.records + d else sh.entries = sh.entries + d end
    local z = R.meta.sizes[sh.k]
    z[1], z[2] = sh.records, sh.entries
end

-- 新項目放第一個還有空間的已註冊分片；都滿了就接在所有已知片號之後開新片（不看陣列長度：沒註冊的片號留給原檔）。
-- 項目寫入後不再搬動，所以存檔寫到一半當機不會讓項目在分片間遺失。一片都沒註冊時回 nil
local function pickShard(map)
    local lim, last = O.SHARD_LIMITS, R.meta.shardCount
    for k = 1, last do
        local sh = R.shards[k]
        if sh and ((map == "recordsByOid" and sh.records < lim.records) or (map ~= "recordsByOid" and sh.entries < lim.entries)) then
            return k
        end
    end
    if R.status == "RECOVERY_REQUIRED" or R.loadFault or R.checkBroken or R.gosLimit then
        -- 已經在 RECOVERY（例：同一筆操作剛撞到下面那種片），或載入時有片沒註冊（缺口、讀不了、查不了、GOS 上限）：不開新片，照下面放
    elseif last < lim.shards and SGlobalObjects.getSystemCount() < lim.systemBudget then
        local k = last + 1
        -- 開之前重查：查檔與讀檔都說沒有才是新片
        local seen = shardFound(k)
        if seen == false and readShard(k) == "none" then
            adopt(k, nil)
            R.meta.shardCount, R.shardFacts[k] = k, { state = "new" }
            O.audit("WARN", "LEDGER_SHARD", { reason = "opened shard " .. k })
            return k
        end
        R.shardFacts[k] = { state = "unknown" }
        if seen == nil then
            -- 這一刻查不了：磁碟上可能有這片，不開（開了下次存檔會蓋掉它）。這一場 RECOVERY、不記進存檔（同開服查不了）
            O.audit("ERROR", "LEDGER_SHARD", { reason = "cannot check whether shard " .. k .. " is on disk; not opened" })
            R.checkBroken, R.status = true, "INIT"
        else
            -- 磁碟上已有開服時沒掃到的第 k 片（開服之後才出現，例：執行中還原了備份；查檔說沒有、讀卻讀到也算）：不註冊、原檔不動，
            -- 帳本進 RECOVERY，之後的變更都被擋。這一筆操作照下面放進最空的分片做完：中途拒絕會留下半筆（轉讓已解除舊紀錄才建新紀錄）；
            -- 它和開服以來每一筆一樣是在缺片的帳本上做的，只有換回備份才乾淨（2026-12-05 裁決）
            O.audit("ERROR", "LEDGER_SHARD", { reason = "shard " .. k .. " is on disk but was not loaded at startup" })
            R.meta.recovery, R.status = R.meta.recovery or "LEDGER_SHARD_MISSING", "INIT"
        end
        O.ready()
    else
        O.audit("ERROR", "LEDGER_SHARD", { reason = "all shards full" })
    end
    -- ponytail: 分片數或全伺服器 GOS 系統數已達上限；只記錄錯誤，放進最空的分片（真的逼近 10 MiB 時要改成拒絕新綁定）
    local best = nil
    for k = 1, last do
        local sh = R.shards[k]
        if sh and (best == nil or sh.records + sh.entries < R.shards[best].records + R.shards[best].entries) then best = k end
    end
    return best
end

-- 大表唯一的寫入口：同時改 RAM 的邏輯表與所屬分片（值是同一個 table，事後改欄位會一起存）
function O.mapSet(map, key, value)
    R.st[map][key] = value
    local where = R.where[map]
    local k = where[key]
    if k == nil then
        if value == nil then return end
        k = pickShard(map)
        if k == nil then
            -- 一片都沒註冊（全都讀不了、缺或查不了，帳本已在 RECOVERY）：只改記憶體，這一筆不會存檔
            O.audit("ERROR", "LEDGER_SHARD", { reason = "no shard loaded; " .. map .. " change kept in memory only" })
            return
        end
        where[key] = k
        countInto(R.shards[k], map, 1)
    elseif value == nil then
        where[key] = nil
        countInto(R.shards[k], map, -1)
    end
    R.shards[k].data[map][key] = value
end

-- 載入：主系統中繼資料＋全部分片合併成 RAM 邏輯帳本。舊版（未分片、大表在主系統 state 內）一次搬進分片。
-- 每片先讀、不註冊（readShard），合格才接手（adopt）；不合格的片不註冊：註冊了引擎存檔就照原路徑寫回空片
-- （SGlobalObjectSystem.java:274-300，沒有單片取消註冊或略過存檔的介面），原檔留在磁碟上。每片的結果當場記進 R.shardFacts[k]
local function loadLedger(saved)
    R.shards, R.where, R.shardFacts = {}, {}, {}
    for _, m in ipairs(O.SHARDED_MAPS) do R.where[m] = {} end
    local meta, legacy = nil, nil
    if type(saved) == "table" and type(saved.ledgerId) == "string" then
        meta = saved
        if type(saved.recordsByOid) == "table" then legacy = saved end
    end
    -- 離線維護用：主檔載入前原本的記號與 schema（下面會改 meta）
    R.originalRecovery, R.originalSchema = meta and meta.recovery, meta and meta.schemaVersion
    R.originalShardCount = meta and meta.shardCount
    local fresh = meta == nil
    -- 對照：主檔剛由引擎讀進來，同一個查法卻說沒有，或任何一次查不了（nil），或沒有不註冊的讀法＝這一場查檔結果不可信（照常載入會
    -- 把查不了的片當成沒有檔）。新世界就不建帳本（建了會寫出主檔與第 1 片，蓋掉「主檔不在而分片在」的證據）；舊世界照讀主檔記的片
    -- （讀得進來的照常接手，車照樣受保護），這一場 RECOVERY、不記進存檔。查到一半才查不了的：之前查到的照用（逐片往上查，top 以下都有答案）
    local seen = fileFound(SYSTEM_NAME)
    R.checkBroken = seen == nil or (not fresh and not seen) or peekClass() == nil
    -- 每個系統檔各自寫入，主檔可能比分片檔舊（那次沒寫成）：磁碟上有的分片檔都要讀，主檔記的片數只當下限
    local onDisk, top, checked = {}, 0, 0
    for k = 1, R.checkBroken and 0 or O.SHARD_LIMITS.shards do
        local found = shardFound(k)
        if found == nil then
            R.checkBroken = true
            break
        end
        checked = k
        if found then onDisk[k], top = true, k end
    end
    if R.checkBroken then
        O.audit("ERROR", "LEDGER_SHARD", { reason = "cannot check which ledger files exist (checkSaveFileExists missing, gave no answer,"
            .. " did not see the loaded main file, or no way to read a shard without registering it)" })
        if fresh then return nil end
    end
    meta = meta or freshMeta()
    R.meta = meta
    -- 主檔上次存的每片筆數（升級前的主檔沒有＝不比），之後換成這次實際載入的；沒註冊的片留原值
    R.expect = type(meta.sizes) == "table" and meta.sizes or {}
    meta.sizes = {}
    -- 邏輯帳本：大表是自己的欄位，其餘欄位讀寫都落到中繼資料（主系統存檔的就是 meta）
    local st = setmetatable({}, { __index = meta, __newindex = meta })
    for _, m in ipairs(O.SHARDED_MAPS) do rawset(st, m, {}) end
    R.st = st
    local count = math.min(O.SHARD_LIMITS.shards, math.max(1, MVM.isInt(meta.shardCount) and meta.shardCount or 1))
    R.gosLimit = false
    if top > count then
        -- 主檔那次沒寫成，或還原備份時沒刪掉之後才開的分片檔：兩者在檔案上分不出來，留紀錄給管理員
        O.audit("WARN", "LEDGER_SHARD", { reason = "main file recorded " .. count .. " shards, found " .. top
            .. "; if you just restored a backup, stop the server, delete every gos_" .. SYSTEM_NAME .. "*.bin and restore again" })
    end
    local last, dup = math.max(count, top), false
    for k = 1, last do
        local z = R.expect[k]
        local fact = { expected = type(z) == "table" and z[1] or nil }
        R.shardFacts[k] = fact
        if SGlobalObjects.getSystemCount() >= 127 then
            -- 全服 GOS 系統數超過 127 所有客戶端的 GOS 初始化都壞（客戶端用有號 byte 讀，SGlobalObjects.java:103-104、CGlobalObjects.java:105）：
            -- 寧可不開、這一場 RECOVERY，也不拖垮所有 MOD。沒開的檔留在磁碟上不動，其他 MOD 減少後重開就讀得回來，所以不記進存檔
            if not R.gosLimit then
                O.audit("ERROR", "LEDGER_SHARD", { reason = "GOS systems at 127, shard " .. k .. " and later not opened" })
            end
            fact.state, R.gosLimit = "limit", true
        else
            local how, data = nil, nil
            if peekClass() then how, data = readShard(k) end
            if how == "ok" then
                -- 讀到也算在：查檔之後才出現、或查不了而沒掃的片，不能讓掃描結果蓋過
                onDisk[k] = true
                local sh, again = adopt(k, data), nil
                for _, m in ipairs(O.SHARDED_MAPS) do
                    local where = R.where[m]
                    for key, value in pairs(sh.data[m]) do
                        if where[key] == nil then where[key], st[m][key] = k, value else again = again or m end
                        countInto(sh, m, 1)
                    end
                end
                fact.state, fact.records, fact.entries = again and "duplicate" or "read", sh.records, sh.entries
                if again then
                    -- 同鍵出現在兩片（不該發生）：帳本用前一片的，這片原樣留著存回，不刪來源；帳本鎖住等管理員處理
                    dup = true
                    O.audit("ERROR", "LEDGER_SHARD", { reason = "shard " .. k .. " repeats keys of an earlier shard in " .. again .. "; ledger locked" })
                end
            else
                -- 沒讀成：讀到一半＝檔在；什麼都沒讀到就看查檔（掃描過的片照掃描；沒掃到的再問一次，主檔都查不到時不信它的「在」）
                local there = how == "bad" or nil
                if how == "none" then
                    if k <= checked then there = onDisk[k] == true elseif seen then there = shardFound(k) end
                end
                if there then onDisk[k] = true end
                fact.state = there and "unreadable" or there == false and "missing" or "unknown"
            end
        end
    end
    -- 每次存檔每一片都會寫：主檔不在而分片檔在、讀不進來的片、主檔記有資料的片不在、中間少一個檔，都是掉了資料，O.ready 會擋下。
    -- 不看筆數：合法刪除、主檔較舊、版本回退留下的筆數差都不算；寫失敗而留著舊檔的看不出來。
    -- 只少主檔沒記資料的最後幾片＝剛開的片還沒存到（新世界的第 1 片也是），確定沒有檔就照常開成空片。
    -- 載入當下就判、就記進主檔：晚一點才判的話中間存過一次檔就比不出來了
    top = 0
    for k in pairs(onDisk) do top = math.max(top, k) end
    local lost, hole = false, false
    for k = 1, last do
        local f, z = R.shardFacts[k], R.expect[k]
        local had = type(z) == "table" and (z[1] or 0) + (z[2] or 0) > 0
        if f.state == "unreadable" or (f.state == "missing" and had) then
            lost = true
        elseif f.state == "missing" and k < top then
            hole = true
        elseif f.state == "missing" and not R.checkBroken then
            if SGlobalObjects.getSystemCount() >= 127 then f.state, R.gosLimit = "limit", true else adopt(k, nil); f.state = "new" end
        end
    end
    -- 沒註冊的片：原片號與主檔記的筆數留著，這一場存檔不蓋掉，下次開得了、或換回備份時照樣比得到
    meta.shardCount = last
    for k = 1, last do if R.shards[k] == nil then meta.sizes[k] = R.expect[k] end end
    if SGlobalObjects.getSystemCount() > O.SHARD_LIMITS.systemBudget then
        -- 磁碟上有的分片都要開（不開就查不到那些紀錄）；超過預算只能記錄，請管理員減少其他 MOD 的 GOS 系統
        O.audit("ERROR", "LEDGER_SHARD", { reason = "GOS systems " .. SGlobalObjects.getSystemCount() .. " over budget" })
    end
    R.loadFault = (fresh and top > 0 and "LEDGER_MAIN_MISSING") or (lost and "LEDGER_RECORDS_MISSING")
        or (hole and "LEDGER_SHARD_MISSING") or (dup and "LEDGER_DUPLICATE_KEY") or nil
    if legacy and R.loadFault == nil and not R.gosLimit and not R.checkBroken then
        for _, m in ipairs(O.SHARDED_MAPS) do
            local t = legacy[m]
            legacy[m] = nil
            for key, value in pairs(type(t) == "table" and t or {}) do O.mapSet(m, key, value) end
        end
    end
    meta.schemaVersion = meta.schemaVersion or SCHEMA_VERSION
    meta.recovery = meta.recovery or R.loadFault
    return fresh
end

-- 維護副本可能已移除比主檔新的損毀尾片；只准依序補回主機明選且再次確認沒有檔的片。
function O.restoreMissingShard(k)
    local f = R.shardFacts[k]
    if O.maintenance ~= true or k > O.SHARD_LIMITS.shards or R.shards[k] ~= nil
        or not ((f and f.state == "missing") or (not f and k == R.meta.shardCount + 1))
        or SGlobalObjects.getSystemCount() >= 127 or shardFound(k) ~= false or readShard(k) ~= "none" then
        return false
    end
    adopt(k, nil)
    R.shardFacts[k] = { state = "new" }
    R.meta.shardCount = math.max(R.meta.shardCount, k)
    return true
end

function Ledger:initSystem()
    SGlobalObjectSystem.initSystem(self)
    -- 只白名單 state：漏掉這步＝本場正常、重啟後整庫消失（SGlobalObjectSystem.save 只存白名單）
    self.system:setModDataKeys({ "state" })
    self.system:setObjectModDataKeys({})
    self.system:setObjectSyncKeys({})
    local fresh = loadLedger(self.state)
    if fresh == nil then
        -- 新世界又查不了哪些帳本檔在（loadLedger）：不建帳本、主檔不寫 state，O.state() 是 nil、所有變更都被拒。
        -- 不用 error：initSystem 中斷的話原版不設 instance，它的物件事件之後每次都解參考 nil（SGlobalObjectSystem.lua:226-246）
        R.st, R.status = nil, "INIT"
        O.audit("ERROR", "LEDGER_SHARD", { reason = "ledger NOT LOADED: no main file and no way to check for shard files;"
            .. " all ownership changes are refused until that is fixed and the server restarted" })
        return
    end
    self.state = R.meta
    R.loaded = fresh and "fresh" or "disk"
    R.status = "INIT"
    -- 原版在 new() 回傳後才設 instance（SGlobalObjectSystem.lua:246），此時 O.state() 還是 nil：
    -- 不先設，rebuildIndex 空手而回，重啟後帳本在、索引空，車被當孤兒見證剝除（E2E phase1-mp 實踩）
    Ledger.instance = self
    -- 離線維護只讀：rebuildIndex 會隔離紀錄（改帳本），不做
    if O.maintenance ~= true then O.rebuildIndex(false) end
    MVM.log("ledger " .. R.loaded .. " ledgerId=" .. s(R.meta.ledgerId) .. " revision=" .. s(R.meta.ledgerRevision)
        .. " shards=" .. R.meta.shardCount)
end

function Ledger:getInitialStateForClient() return nil end
function Ledger:isValidIsoObject() return false end
function Ledger:newLuaObject() error("the ownership ledger owns no global objects") end
function Ledger:OnChunkLoaded() end
-- generic GlobalObjects client command 是真 C2S 入口（§4.3）：只計數＋audit，不改、不回
function Ledger:OnClientCommand(command, playerObj)
    -- 聚合進每分鐘的 DENY（逐包寫 audit 會被灌爆；命令名不進聚合鍵，避免任意字串撐大表）
    O.deny(playerObj and O.principal(playerObj), "GOS_COMMAND", nil, "GOS_COMMAND_REFUSED")
end

SGlobalObjectSystem.RegisterSystemClass(Ledger)
O.Ledger = Ledger

function O.state()
    return Ledger.instance and R.st or nil
end

-- ------------------------------------------------------------- sentinel ---
local function sentinel() return ModData.getOrCreate(SENTINEL_KEY) end

local function recordCount(st)
    local n = 0
    for _ in pairs(st.recordsByOid) do n = n + 1 end
    return n
end

local function writeSentinel(st)
    local sn = sentinel()
    sn.installed, sn.ledgerId, sn.ledgerRevision, sn.recordCount, sn.schemaVersion =
        true, st.ledgerId, st.ledgerRevision, recordCount(st), st.schemaVersion
end

-- §4.3 載入判定；GOS 與 GMD 都載入後才可判斷：開服時（下面的 OnServerStarted／OnGameStart）就做，其他呼叫端拿快取的結果
function O.ready()
    if O.maintenance then return false, "NOT_READY" end
    if R.status == "READY" then return true end
    if R.status == "RECOVERY_REQUIRED" then return false, "RECOVERY_REQUIRED" end
    local st = O.state()
    if st == nil then return false, "NOT_READY" end
    local sn = sentinel()
    -- 任一份持久記號都要攔下；重新讀到原片不等於其餘資料也完整。
    local bad = R.meta.recovery or sn.recovery or R.loadFault or (R.gosLimit and "LEDGER_GOS_LIMIT")
        or (R.checkBroken and "LEDGER_CHECK_UNAVAILABLE") or nil
    if bad == nil and sn.installed then
        if R.loaded == "fresh" then bad = "SENTINEL_WITHOUT_LEDGER"
        elseif sn.ledgerId ~= st.ledgerId then bad = "LEDGER_ID_MISMATCH"
        elseif (sn.ledgerRevision or 0) > st.ledgerRevision then bad = "LEDGER_OLDER_THAN_SENTINEL"
        -- 升級前的主檔沒有每片筆數，靠這條：同一個 revision 車輛紀錄卻變少（改紀錄筆數的寫入點都會 bump）
        elseif sn.ledgerRevision == st.ledgerRevision and (sn.recordCount or 0) > recordCount(st) then bad = "LEDGER_RECORDS_MISSING" end
    end
    -- 主檔的判定（R.loadFault）載入時已記進 meta.recovery
    if bad then
        R.status = "RECOVERY_REQUIRED"
        -- 環境條件（全服 GOS 上限、這一版查不了檔）不記進存檔：條件解除後重開就好，磁碟上的檔沒動
        if bad ~= "LEDGER_GOS_LIMIT" and bad ~= "LEDGER_CHECK_UNAVAILABLE" then R.meta.recovery, sn.recovery = bad, bad end
        O.audit("ERROR", "RECOVERY_REQUIRED", { reason = bad })
        MVM.Recovery.locked(bad)
        MVM.log("RECOVERY REQUIRED (" .. bad .. "): all ownership changes are refused. " .. (bad == "LEDGER_GOS_LIMIT"
            and "Too many GOS systems on this server (mods share a limit of 127): remove some GOS-using mods and restart. No data was changed,"
            .. " but vehicles recorded in the shards that were not opened are unprotected until then."
            or bad == "LEDGER_CHECK_UNAVAILABLE"
            and "Cannot check which ledger files exist (checkSaveFileExists is missing, gave no answer, or did not see the loaded main file):"
            .. " restart the server; if it keeps happening, update the game (42.23 RC1/RC2 block this check) or this mod. This state is not"
            .. " saved; shards loaded this session are saved as usual, and vehicles in shards that were not loaded are unprotected until then."
            or "Keep players out, preserve the files and stop the server. Use vm-recovery on the host. Do not mix backups."))
        return false, "RECOVERY_REQUIRED"
    end
    if R.recheckIndex then
        R.recheckIndex = nil
        O.rebuildIndex(true)
    end
    writeSentinel(st)
    R.status = "READY"
    MVM.Recovery.stop()
    return true
end

-- ledgerRevision 只供 save／recovery 比對（§6.2）。READY 之前（載入判定尚未完成）不推進、不寫 sentinel：
-- 否則開機期的 quarantine 會蓋掉 sentinel、掩蓋「GOS 比 sentinel 舊」，全新安裝也會被誤判成缺帳本
function O.bump(record)
    if record then record.revision = (record.revision or 0) + 1 end
    if R.status ~= "READY" then return end
    local st = O.state()
    st.ledgerRevision = st.ledgerRevision + 1
    writeSentinel(st)
end

-- 開服就判定、把 RECOVERY 記進 sentinel：不等第一次用到帳本，判定前的存檔才不會蓋掉證據（空服暫停時可能很久都沒人用帳本）。
-- 這時 GOS 與 GMD 都已載入：IsoWorld.init（含 GlobalModData，IsoWorld.java:2022）→ SGlobalObjects.initSystems（GameServer.java:827）→ OnServerStarted（:1573）
function O.onStart()
    if isClient() or O.maintenance then return end
    if R.status == "INIT" then MVM.Recovery.stop() end
    if not O.ready() and R.st == nil and R.checkBroken then MVM.Recovery.locked("LEDGER_CHECK_UNAVAILABLE") end
end
if Events.OnServerStarted then Events.OnServerStarted.Add(O.onStart) end
Events.OnGameStart.Add(O.onStart) -- SP

-- --------------------------------------------------------------- indexes ---
local function addToList(map, key, rec)
    local list = map[key]
    if list == nil then list = {}; map[key] = list end
    list[#list + 1] = rec
end

-- 第三方車身標記（ClaimTags.lua 掛 O.syncClaimTags；vehicle＝nil 時它自己找已載入的車）
local function claimTags(rec, vehicle)
    if O.syncClaimTags then O.syncClaimTags(rec, vehicle) end
end

local function quarantine(rec, reason)
    if rec.recordState == "QUARANTINED" then return end
    rec.recordState = "QUARANTINED"
    rec.quarantineReason = reason
    O.bump(rec)
    O.audit("ERROR", "QUARANTINE", { oid = rec.oid, owner = rec.ownerUser, reason = reason })
    claimTags(rec, nil)
end

-- §4.2 規則 0／7：只索引可授權、仍在世界上的紀錄；同 sqlId 兩筆或缺必要欄位 → quarantine
function O.rebuildIndex(approved)
    local st = O.state()
    -- 啟動時先建索引供執法；直到核對哨兵前都不能把診斷結果寫回分片。
    local function isolate(rec, reason)
        if approved or R.status == "READY" then quarantine(rec, reason) else R.recheckIndex = true end
    end
    R.bySqlId, R.byKeyId, R.byOwner, R.outOfWorld, R.rooms = {}, {}, {}, {}, {}
    if st == nil then return end
    for _, rec in pairs(st.recordsByOid) do
        if rec.ownerUser ~= nil then addToList(R.byOwner, rec.ownerUser, rec) end
        if O.AUTHORIZABLE[rec.recordState] then
            if not MVM.isInt(rec.sqlIdHint) or not MVM.isInt(rec.keyIdHint) or type(rec.vehicleScript) ~= "string" then
                isolate(rec, "SCHEMA_INVALID")
            end
            if MVM.isInt(rec.roomX) and MVM.isInt(rec.roomY) then R.rooms[rec.oid] = rec end
            if rec.removedAtMs then
                R.outOfWorld[rec.oid] = rec
            else
                addToList(R.bySqlId, rec.sqlIdHint, rec)
                R.byKeyId[rec.keyIdHint] = rec.sqlIdHint
            end
        end
    end
    for _, list in pairs(R.bySqlId) do
        if #list > 1 then for _, rec in ipairs(list) do isolate(rec, "DUPLICATE_SQLID") end end
    end
end

-- 冪等：重複呼叫（移出後又轉終態）不會出錯
local function unindex(rec)
    local list = R.bySqlId[rec.sqlIdHint]
    if list then
        for i = #list, 1, -1 do if list[i] == rec then table.remove(list, i) end end
        if #list == 0 then R.bySqlId[rec.sqlIdHint] = nil end
    end
end

function O.hasOutOfWorld()
    for _ in pairs(R.outOfWorld) do return true end
    return false
end

-- -------------------------------------------------------------- witness ---
local function native(vehicle) return vehicle:getSqlId(), vehicle:getKeyId(), vehicle:getScriptName() end

function O.hostPart(vehicle, partId)
    if partId ~= nil then return vehicle:getPartById(partId) end
    for _, id in ipairs(WITNESS_HOSTS) do
        local part = vehicle:getPartById(id)
        if part ~= nil then return part end
    end
    if vehicle:getPartCount() > 0 then return vehicle:getPartByIndex(0) end
    return nil
end

-- modData 是 Kahlua table：用 rawget／rawset（家族踩坑）
local function readWitness(part)
    if part == nil or not part:hasModData() then return nil end
    local w = rawget(part:getModData(), WITNESS_KEY)
    if type(w) ~= "table" then return nil end
    return w
end

-- owner（車主帳號）只給玩家端右鍵顯示「車主：…」；授權只看帳本與 oid／epoch，不讀它
local function witnessFor(rec)
    return { oid = rec.oid, epoch = rec.epoch, owner = rec.ownerUser, generation = rec.lossGeneration }
end

local function writeWitness(vehicle, part, rec)
    rawset(part:getModData(), WITNESS_KEY, witnessFor(rec))
    vehicle:transmitPartModData(part)
end

local function stripWitness(vehicle, part)
    claimTags(nil, vehicle) -- 見證剝除＝這台車不再受保護，第三方標記一起清
    if part == nil or readWitness(part) == nil then return end
    rawset(part:getModData(), WITNESS_KEY, nil)
    vehicle:transmitPartModData(part)
end
O.stripWitness = stripWitness
-- 車身上有沒有見證（唯讀、不驗證，只能用來拒絕）：帳本不能寫時 O.lookup 認不出換過 sqlId、還沒接回的車
function O.hasWitness(vehicle) return readWitness(O.hostPart(vehicle, nil)) ~= nil end

-- --------------------------------------------------------- transitions ---
-- 所有狀態轉移經此：寫 audit、推進 revision、維護索引；投影推送由呼叫端（Server）負責
function O.setState(rec, newState, reason, fields)
    local old = rec.recordState
    rec.recordState = newState
    if O.TOMBSTONE[newState] then
        rec.endedAtMs = now()
        unindex(rec)
        R.outOfWorld[rec.oid] = nil
        rec.carrierSqlId, rec.carrierOid = nil, nil
    end
    if newState ~= "PENDING_RELEASE" then rec.pendingReleaseAtMs, rec.releaseDueAtMs, rec.releaseReason = 0, 0, nil end
    O.bump(rec)
    local f = fields or {}
    f.oid, f.epoch, f.owner, f.reason = rec.oid, rec.epoch, rec.ownerUser, (reason or old .. "->" .. newState)
    O.audit("INFO", newState == "PENDING_RELEASE" and "PENDING_RELEASE" or "STATE", f)
    if O.onRecordChanged then O.onRecordChanged(rec, nil) end
    if O.TOMBSTONE[newState] or newState == "QUARANTINED" or old == "QUARANTINED" then claimTags(rec, nil) end
end

local function markObserved(rec, vehicle)
    rec.lastObservedSqlIdAtMs = now()
    if rec.recordState == "PENDING_RELEASE" then
        -- 期間內觀測到同一台車 → 取消 finalize，owner 要到車旁 unclaim（§4.5）
        O.setState(rec, "ACTIVE", "RELEASE_CANCELLED_OBSERVED")
    end
end

local function verdictOf(rec) return rec.recordState == "QUARANTINED" and "QUARANTINED" or "AUTHORIZED" end

-- 貨 r（carrierSqlId 已和眼前這台相同）是不是載在這台上：true 算、false 不算、nil 要看拖車自己記的貨（holds）。貨記下的拖車紀錄
-- （carrierOid）沒記（舊版只記編號）、還在世界上或在世界上結束照算。那筆紀錄自己也移出世界了（例：載著車收進膠囊）：三欄位不同
-- 就是重啟後拿到回收舊編號的別台；相同時多半是同一台（以原編號回來，帳本不能寫或紀錄已結束時不接回、可能又被重新綁定），但
-- Autotsar 裝車會把被載車的 keyId 寫到拖車上，卸過同一台車的另一台拖車三欄位也一樣。欄位缺（壞資料、隔離的紀錄）不算不同
local function differs(a, b) return a ~= nil and b ~= nil and a ~= b end
local function aboard(r, sqlId, keyId, script)
    local carrier = r.carrierOid and O.state().recordsByOid[r.carrierOid]
    if carrier == nil or carrier.removedAtMs == nil then return true end
    if differs(carrier.removedSqlId, sqlId) or differs(carrier.keyIdHint, keyId) or differs(carrier.vehicleScript, script) then
        return false
    end
    return nil
end

-- 拖吊零件記的車型是短名（VehicleScript:getName），帳本記完整名稱。任一邊不是字串（零件沒記、隔離的壞紀錄）比不了，不當成別台
local function sameScript(short, full)
    if type(short) ~= "string" or type(full) ~= "string" then return true end
    return short == full or full:sub(-#short - 1) == "." .. short
end

-- 拖車 tr 自己記著的貨是不是 r：拖吊零件記的 keyId 與車型對得上（裝車時寫，ATAISLoadVehicle.lua:354-358、:395-402）。第一型卸車
-- 只拿掉物品、其他照留（ATAISLaunchVehicle.lua:96），分不出卸過還是物品被拆，記著就照算；第二型卸車清掉 keyId 與車型（:550-556）。
-- 記著別台的貨就不算；都沒記 keyId（舊版 tsarslib）時看載貨記號。貨的紀錄鑰匙壞了（隔離的壞紀錄，同 rebuildIndex 的判斷）比不了
-- 鑰匙：零件記的車型不同、或同一台拖車上已有和零件記的鑰匙、車型都對得上的貨（這一格已有確認的貨）就不算，其餘看載貨記號。
-- 拖車自己的紀錄裝車後也是那把鑰匙（KEYID_TOW），所以要比載在哪台。不是 Autotsar 或找不到車照算
local WRECKERS = { "ATAVehicleWrecker", "ATA2VehicleWrecker" }
local function keyTaken(k, sn, r)
    for _, o in pairs(R.outOfWorld) do
        if o ~= r and o.keyIdHint == k and o.carrierSqlId ~= nil and o.carrierSqlId == r.carrierSqlId
            and sameScript(sn, o.vehicleScript) then return true end
    end
    return false
end
local function holds(tr, r)
    if tr == nil then return true end
    local seen, other, known = false, false, MVM.isInt(r.keyIdHint)
    for _, id in ipairs(WRECKERS) do
        local w = tr:getPartById(id)
        if w ~= nil then
            seen = true
            local md = w:hasModData() and w:getModData() or nil
            local k = md and rawget(md, "keyId")
            if k ~= nil then
                local sn = rawget(md, "scriptName")
                local sameType = sameScript(sn, r.vehicleScript)
                if known then
                    if k == r.keyIdHint and sameType then return true end
                    other = true
                elseif not sameType or keyTaken(k, sn, r) then
                    other = true
                end
            end
        end
    end
    return not seen or not other and MVM.carriesVehicle(tr)
end

-- 只能比 sqlId 的貨（舊版 0.16.1 以前只記 carrierSqlId，或裝車時的拖車紀錄已結束）：拖車移出世界的這一刻編號還認得出來，
-- 接上它的紀錄（carrierOid），之後拖車換號（adopt）、換手（carrying）才跟得上。
-- 同號還有別筆移出的紀錄（重啟後回收的編號）就分不出是哪台，維持只比 sqlId；那筆拖車紀錄移出世界後才結束、三欄位對不上（aboard）
-- 或這台拖車自己記著別的貨、是空的（holds）就不接：接上會寫進帳本，之後換號時貨跟著搬走
local function attachLegacyCargo(rec, sqlId, vehicle)
    local byOid, cargo = O.state().recordsByOid, {}
    for _, r in pairs(R.outOfWorld) do
        if r ~= rec then
            if r.removedSqlId == sqlId then return end
            local carrier = r.carrierOid and byOid[r.carrierOid]
            if r.carrierSqlId == sqlId and not (carrier and O.AUTHORIZABLE[carrier.recordState])
                and aboard(r, sqlId, rec.keyIdHint, rec.vehicleScript) ~= false and holds(vehicle, r) then
                cargo[#cargo + 1] = r
            end
        end
    end
    for _, r in ipairs(cargo) do
        r.carrierOid = rec.oid
        O.bump(r)
    end
end

-- 車被永久移除（拖車 MOD 裝車、管理員刪車、燒毀車拆解…）：同一台車（三欄位一致）的可授權紀錄標成「已移出世界」，
-- 記下時間、原 sqlId 與最後位置並取消索引。重啟後 VehiclesDB2 會回收舊 sqlId（AGENTS API 表 allocateID 列），
-- 取消索引才不會把拿到舊號的別台車判成 SQLID_RECYCLED → ORPHANED。紀錄照常計入名額；車以同一份零件見證
-- 回到世界時由 lookup 接回。帳本不可寫（非 READY）就不處理
function O.onPermanentlyRemove(vehicle)
    if O.state() == nil or not O.ready() then return end
    local sqlId, keyId, script = native(vehicle)
    local hits = {}
    for _, rec in ipairs(R.bySqlId[sqlId] or {}) do
        if rec.keyIdHint == keyId and rec.vehicleScript == script and O.AUTHORIZABLE[rec.recordState] then hits[#hits + 1] = rec end
    end
    local t = now()
    for _, rec in ipairs(hits) do
        unindex(rec)
        if R.byKeyId[keyId] == sqlId then R.byKeyId[keyId] = nil end
        R.outOfWorld[rec.oid] = rec
        rec.removedAtMs, rec.removedSqlId = t, sqlId
        -- 在哪台拖車上：只認這個 tick 內授權過的裝車（O.noteLoad；裝車指令與移出在同一次呼叫內）。
        -- 沒有就清掉：裝車沒成、之後另外移出（例：收進別的 MOD）的不算；舊版在裝車前就寫 carrierSqlId，沒裝成的車紀錄上可能還留著
        local lp = R.loadPending[rec.oid]
        R.loadPending[rec.oid] = nil
        if lp ~= nil and t - lp.atMs <= O.KEYID_TOW_MS then
            rec.carrierSqlId, rec.carrierOid = lp.sqlId, lp.oid
        else
            rec.carrierSqlId, rec.carrierOid = nil, nil
        end
        attachLegacyCargo(rec, sqlId, vehicle)
        rec.lastKnownX, rec.lastKnownY, rec.lastKnownZ, rec.lastKnownAtMs = vehicle:getX(), vehicle:getY(), MVM.CommandGate.floor(vehicle), t
        O.bump(rec)
        O.audit("INFO", "REMOVED_FROM_WORLD", { oid = rec.oid, epoch = rec.epoch, owner = rec.ownerUser, vehicle = sqlId,
            x = rec.lastKnownX, y = rec.lastKnownY, z = rec.lastKnownZ })
        if O.onRecordChanged then O.onRecordChanged(rec, nil) end
    end
end

-- 呼叫 permanentlyRemove 後車仍在世界上（別的 MOD 包住沒放行、或原函式中途出錯）：撤回上面這次的「移出世界」標記，
-- 紀錄照原樣留在這台車上，權限、名額與重試都不受影響
function O.undoRemove(rec, vehicle)
    local sqlId = vehicle:getSqlId()
    if not rec.removedAtMs or rec.removedSqlId ~= sqlId or not O.AUTHORIZABLE[rec.recordState] then return end
    rec.removedAtMs, rec.removedSqlId = nil, nil
    R.outOfWorld[rec.oid] = nil
    addToList(R.bySqlId, rec.sqlIdHint, rec)
    R.byKeyId[rec.keyIdHint] = rec.sqlIdHint
    O.bump(rec)
    O.audit("WARN", "REMOVE_UNDONE", { oid = rec.oid, epoch = rec.epoch, owner = rec.ownerUser, vehicle = sqlId })
    if O.onRecordChanged then O.onRecordChanged(rec, nil) end
end

-- 見證指到「已移出世界」的同一台車（epoch、車型、keyId 都相同）＝拖車卸下的原車（MSW／Autotsar 卸車時還原零件 modData
-- 與 keyId），接回到新 sqlId。回 record；不符回 nil 與原因（被指到的紀錄本身不動）
local function adopt(vehicle, host, w, sqlId, keyId, script)
    local rec = O.state().recordsByOid[w.oid]
    if rec == nil then return nil, "NO_RECORD" end
    if not O.AUTHORIZABLE[rec.recordState] then return nil, "RECORD_ENDED" end
    if not rec.removedAtMs then return nil, "RECORD_IN_WORLD" end
    if rec.epoch ~= w.epoch then return nil, "EPOCH_MISMATCH" end
    if rec.vehicleScript ~= script then return nil, "SCRIPT_MISMATCH" end
    if rec.keyIdHint ~= keyId then return nil, "KEYID_MISMATCH" end
    local from = rec.removedSqlId
    rec.removedAtMs, rec.removedSqlId, rec.carrierSqlId, rec.carrierOid = nil, nil, nil, nil
    rec.storedFrom, rec.storedFromEpoch = nil, nil -- 車放出來了：收著時換手的那份舊見證不能再重問（O.transferStored）
    R.outOfWorld[rec.oid] = nil
    -- 收起來時沒接上的貨（升級前就收著，或那時同號還有別筆）在這裡再接一次；世界上有綁定車用著舊號就不接
    if from ~= nil and R.bySqlId[from] == nil then attachLegacyCargo(rec, from, vehicle) end
    rec.sqlIdHint, rec.witnessPartId = sqlId, host:getId()
    R.bySqlId[sqlId] = { rec }
    R.byKeyId[keyId] = sqlId
    -- 它載著的紀錄跟著新編號（O.carriedBy、O.hasCargo 比 sqlId）
    for _, r in pairs(R.outOfWorld) do
        if r.carrierOid == rec.oid then
            r.carrierSqlId = sqlId
            O.bump(r)
        end
    end
    rec.lastKnownX, rec.lastKnownY, rec.lastKnownZ, rec.lastKnownAtMs = vehicle:getX(), vehicle:getY(), MVM.CommandGate.floor(vehicle), now()
    O.bump(rec)
    O.audit("INFO", "REATTACHED", { oid = rec.oid, epoch = rec.epoch, owner = rec.ownerUser, vehicle = sqlId,
        reason = "sqlId " .. s(from) .. "->" .. s(sqlId), x = rec.lastKnownX, y = rec.lastKnownY, z = rec.lastKnownZ })
    markObserved(rec, vehicle)
    if O.onRecordChanged then O.onRecordChanged(rec, nil) end
    claimTags(rec, vehicle)
    return rec
end

-- ---------------------------------------------------------------- lookup ---
-- 接受損失後，沒有帳本紀錄的見證只能拒絕，不能當車主。釋出只適用於這台車的這一代見證。
local function needsReview(w)
    local meta = R.meta
    return meta.recoveryOrphans and w and R.st.recordsByOid[w.oid] == nil
        and not (meta.lossAcceptedRevision and w.generation == meta.lossAcceptedRevision)
        and not (meta.retiredBeforeLoss and meta.retiredBeforeLoss[w.oid])
end

local function heldRecord(w, sqlId, keyId, script)
    return { recordState = "QUARANTINED", quarantineReason = "RECOVERY_ORPHAN", oid = w.oid,
        epoch = w.epoch, sqlIdHint = sqlId, keyIdHint = keyId, vehicleScript = script }
end

local function holdWitness(vehicle, part, w, sqlId, keyId, script)
    if not needsReview(w) then return nil end
    local holds = R.meta.recoveryOrphans
    local id = s(sqlId) .. "|" .. s(keyId) .. "|" .. script .. "|" .. s(w.oid) .. "|" .. s(w.epoch)
    if holds[id] == "release" then
        stripWitness(vehicle, part)
        holds[id] = nil
        O.bump(nil)
        O.audit("WARN", "ORPHAN_RELEASE", { vehicle = sqlId, oid = w.oid })
        return nil
    end
    if not holds[id] then
        holds[id] = true
        O.bump(nil)
        O.audit("WARN", "ORPHAN_HELD", { vehicle = sqlId, oid = w.oid })
    end
    return heldRecord(w, sqlId, keyId, script)
end

-- §4.2 server lookup 規則 0-8。授權只看 ledger＋三個 native 欄位；見證只區分 ACTIVE／WITNESS_STALE 與規則 4／5。
-- 回傳 verdict, record：AUTHORIZED／QUARANTINED 帶 record，其餘為 UNCLAIMED*（record=nil）
function O.lookup(vehicle)
    local writable = O.ready()
    local sqlId, keyId, script = native(vehicle)
    local list = R.bySqlId[sqlId]
    if list ~= nil and #list > 1 then
        if writable then for _, rec in ipairs(list) do quarantine(rec, "DUPLICATE_SQLID") end end
        return "QUARANTINED", list[1]
    end
    if not writable then
        -- RECOVERY_REQUIRED／未就緒：以記憶體中的帳本照常執法，但不改任何狀態、不剝見證
        local r0 = list and list[1] or nil
        if r0 and r0.keyIdHint == keyId and r0.vehicleScript == script then
            return r0.recordState == "QUARANTINED" and "QUARANTINED" or "AUTHORIZED", r0
        end
        if R.meta and R.meta.recoveryOrphans and R.st then
            local w = readWitness(O.hostPart(vehicle, nil))
            if needsReview(w) then return "QUARANTINED", heldRecord(w, sqlId, keyId, script) end
        end
        return "UNCLAIMED", nil
    end
    local rec = list and list[1] or nil
    local host = O.hostPart(vehicle, rec and rec.witnessPartId or nil)
    local w = readWitness(host)
    if rec == nil then
        if w ~= nil then
            if needsReview(w) then
                local held = holdWitness(vehicle, host, w, sqlId, keyId, script)
                if held then return "QUARANTINED", held end
                return "UNCLAIMED_WITNESS_STRIPPED", nil
            end
            local back, why = adopt(vehicle, host, w, sqlId, keyId, script)
            if back then return verdictOf(back), back end
            -- 規則 6：沒有可接回 record 的見證沒有權威，剝除即可
            stripWitness(vehicle, host)
            O.audit("WARN", "ORPHAN_WITNESS_STRIPPED", { vehicle = sqlId, oid = w.oid, reason = why })
            return "UNCLAIMED_WITNESS_STRIPPED", nil
        end
        -- Phase 5：MVCK 待轉項在車第一次被觀測時轉正
        if O.rebindHook then
            local rebound = O.rebindHook(vehicle)
            if rebound then return "AUTHORIZED", rebound end
        end
        local other = R.byKeyId[keyId]
        if other ~= nil and other ~= sqlId and not R.suspectKeys[keyId] then
            R.suspectKeys[keyId] = true
            O.audit("WARN", "KEYID_COLLISION_SUSPECT", { vehicle = sqlId, reason = "keyId shared with sqlId " .. s(other) })
        end
        return "UNCLAIMED", nil
    end
    if rec.keyIdHint == keyId and rec.vehicleScript == script then
        -- 規則 2：三欄位一致＝就是這台車
        if rec.recordState == "QUARANTINED" then return "QUARANTINED", rec end
        markObserved(rec, vehicle)
        if w == nil or w.oid ~= rec.oid or w.epoch ~= rec.epoch then
            -- 規則 3：照常執法，只在第一次變化時記一筆
            if rec.recordState == "ACTIVE" then
                O.setState(rec, "WITNESS_STALE", "WITNESS_MISMATCH")
            end
        end
        return "AUTHORIZED", rec
    end
    -- 授權裝車後 Autotsar 把被裝車的 keyId 寫到拖車上（CommonCommands.lua:511,634；ATAISLoadVehicle.lua:381,504）：
    -- O.noteLoad 記下的 keyId、期限內、同車型才認，紀錄改用新 keyId 並重寫見證
    local kp = R.keyIdPending[rec.oid]
    if kp ~= nil and kp.keyId == keyId and rec.vehicleScript == script and now() - kp.atMs <= O.KEYID_TOW_MS then
        R.keyIdPending[rec.oid] = nil
        local from = rec.keyIdHint
        if R.byKeyId[from] == sqlId then R.byKeyId[from] = nil end
        rec.keyIdHint = keyId
        R.byKeyId[keyId] = sqlId
        if host ~= nil then writeWitness(vehicle, host, rec) end
        markObserved(rec, vehicle)
        O.bump(rec)
        O.audit("INFO", "KEYID_TOW", { oid = rec.oid, epoch = rec.epoch, owner = rec.ownerUser, vehicle = sqlId,
            reason = "keyId " .. s(from) .. "->" .. s(keyId) })
        if O.onRecordChanged then O.onRecordChanged(rec, nil) end
        return verdictOf(rec), rec
    end
    -- 同 sqlId、keyId 或 script 不同：VehiclesDB2 回收了 sqlId
    O.setState(rec, "ORPHANED", "SQLID_RECYCLED", { vehicle = sqlId })
    if w ~= nil and w.oid == rec.oid then
        -- 規則 5：別台車帶著這筆紀錄的見證＝證據衝突
        local q = O.newRecord(nil, vehicle, host)
        q.recordState = "QUARANTINED"
        q.quarantineReason = "WITNESS_CONFLICT"
        O.mapSet("recordsByOid", q.oid, q)
        R.bySqlId[sqlId] = { q }
        O.bump(q)
        O.audit("ERROR", "QUARANTINE", { oid = q.oid, vehicle = sqlId, reason = "WITNESS_CONFLICT" })
        return "QUARANTINED", q
    end
    -- 拖車卸下的車拿到被回收的舊號：舊紀錄照常 ORPHANED，車上帶的若是另一筆移出紀錄的見證仍要接回
    local own = O.hostPart(vehicle, nil)
    local w2 = readWitness(own)
    if w2 ~= nil then
        local held = holdWitness(vehicle, own, w2, sqlId, keyId, script)
        if held then return "QUARANTINED", held end
        local back = adopt(vehicle, own, w2, sqlId, keyId, script)
        if back then return verdictOf(back), back end
    end
    return "UNCLAIMED_ORPHANED_OLD", nil
end

-- ---------------------------------------------------------------- records ---
function O.newRecord(owner, vehicle, host)
    local sqlId, keyId, script = native(vehicle)
    local t = now()
    return { oid = getRandomUUID(), epoch = getRandomUUID(), recordState = "ACTIVE", ownerUser = owner,
        lossGeneration = R.meta.lossAcceptedRevision,
        claimedAtMs = t, sqlIdHint = sqlId, keyIdHint = keyId, vehicleScript = script,
        witnessPartId = host and host:getId() or nil, customName = "", grants = {}, factionShare = false,
        factionState = "NONE", factionActionBits = 0, publicBits = 0,
        lastKnownX = vehicle:getX(), lastKnownY = vehicle:getY(), lastKnownZ = MVM.CommandGate.floor(vehicle), lastKnownAtMs = t,
        lastObservedSqlIdAtMs = t, pendingReleaseAtMs = 0, releaseDueAtMs = 0, revision = 1 }
end

function O.countsForQuota(rec) return O.AUTHORIZABLE[rec.recordState] == true end

function O.quotaUsed(owner)
    local n = 0
    for _, rec in ipairs(R.byOwner[owner] or {}) do if O.countsForQuota(rec) then n = n + 1 end end
    if O.pendingCount then n = n + O.pendingCount(owner) end
    return n
end

-- 基本名額：管理員個人設定是絕對值，否則沙盒 ClaimsPerPlayer
function O.quotaBase(owner)
    local override = O.state().quotaOverrides[owner]
    if MVM.isInt(override) then return override end
    return MVM.sandbox("ClaimsPerPlayer", 3)
end

-- 上限＝基本＋Economy 已確認付費名額（Economy.lua 掛 O.paidSlots；不可用時為 0，只擋新增、不動既有綁定）
function O.quotaLimit(owner)
    return O.quotaBase(owner) + (O.paidSlots and O.paidSlots(owner) or 0)
end

-- claim 前置條件（不含車輛本身的檢查）。寬限中的租用名額（O.graceSlots，RentLock.lua）不能再拿來綁新車
function O.claimBlocked(owner)
    local ok, reason = O.ready()
    if not ok then return reason end
    if O.configBlocked() then return "CONFIG_BLOCKED" end
    if O.quotaUsed(owner) >= O.quotaLimit(owner) - (O.graceSlots and O.graceSlots(owner) or 0) then return "QUOTA_EXCEEDED" end
    return nil
end

-- 綁定成功：寫 record、索引、見證（§7.1 step 5）
function O.createRecord(owner, vehicle, host)
    local st = O.state()
    local rec = O.newRecord(owner, vehicle, host)
    O.mapSet("recordsByOid", rec.oid, rec)
    R.bySqlId[rec.sqlIdHint] = { rec }
    R.byKeyId[rec.keyIdHint] = rec.sqlIdHint
    addToList(R.byOwner, owner, rec)
    if st.ownerActivity[owner] == nil then O.mapSet("ownerActivity", owner, { lastSuccessfulLoginAtMs = now() }) end
    writeWitness(vehicle, host, rec)
    O.bump(rec)
    claimTags(rec, vehicle)
    return rec
end

-- 換新 epoch 並重寫見證（reissueWitness／transfer／admin activate）
function O.rewriteWitness(rec, vehicle)
    local host = O.hostPart(vehicle, rec.witnessPartId) or O.hostPart(vehicle, nil)
    if host == nil then return false end
    rec.witnessPartId = host:getId()
    rec.epoch = getRandomUUID()
    writeWitness(vehicle, host, rec)
    return true
end

function O.removeRecord(rec)
    -- 事故前的舊見證沒有本代標記；只為這批仍在帳本、事後合法結案的紀錄保留例外。
    local meta = R.meta
    if meta.lossAcceptedRevision and rec.lossGeneration ~= meta.lossAcceptedRevision and O.TOMBSTONE[rec.recordState] then
        meta.retiredBeforeLoss = meta.retiredBeforeLoss or {}
        meta.retiredBeforeLoss[rec.oid] = true
    end
    unindex(rec)
    O.mapSet("recordsByOid", rec.oid, nil)
    local list = R.byOwner[rec.ownerUser]
    if list then for i = #list, 1, -1 do if list[i] == rec then table.remove(list, i) end end end
    O.bump(nil)
end

-- --------------------------------------------------------------- faction ---
local function factionHas(f, user) return f:getOwner() == user or f:isMember(user) end

-- 陣營分享的綁定還有效就回那個陣營：同名陣營存在、領袖未變、不是同進程內解散後重建的新物件（不看沙盒、不寫帳本）
local function boundFaction(rec)
    local f = Faction.getFaction(rec.factionName)
    local ref = R.factionRefs[rec.oid]
    if f == nil or f:getOwner() ~= rec.factionOwnerUser or (ref ~= nil and ref ~= f) then return nil end
    return f
end

-- 已分享給陣營、但綁的陣營已失效（換領袖、改名、解散、同名重建）：還沒寫成 SUSPENDED、仍可授權的紀錄
-- （已結束與隔離中的紀錄不算：不能用，也不該讓車主收到通知）
function O.factionStale(rec)
    return rec.factionShare == true and rec.factionState == "GRANTED" and O.AUTHORIZABLE[rec.recordState] == true
        and rec.recordState ~= "QUARANTINED" and boundFaction(rec) == nil
end

-- 換領袖、改名、解散或同名重建：綁同一個（名稱, 領袖）且已失效的陣營分享一次全部持久化 SUSPENDED（不必等成員逐台碰到），
-- 每台寫稽核。通知車主、重送車隊資料與第三方拖車名單交給 O.onFactionPaused（Server.lua）。帳本不可寫時不動。回暫停台數
function O.pauseFaction(name, leader)
    if R.status ~= "READY" then return 0 end
    local hit = {}
    for _, rec in pairs(O.state().recordsByOid) do
        if rec.factionName == name and rec.factionOwnerUser == leader and O.factionStale(rec) then
            rec.factionState = "SUSPENDED"
            R.factionRefs[rec.oid] = nil
            O.bump(rec)
            O.audit("WARN", "ACL_CHANGE", { oid = rec.oid, owner = rec.ownerUser, reason = "FACTION_SUSPENDED" })
            hit[#hit + 1] = rec
        end
    end
    for _, rec in ipairs(hit) do claimTags(rec, nil) end
    if #hit > 0 and O.onFactionPaused then O.onFactionPaused(name, leader, hit) end
    return #hit
end

-- 失效但還沒暫停的陣營分享全部整批暫停（組車隊清單前呼叫）
function O.pauseStaleFactions()
    if R.status ~= "READY" then return end
    local stale = {}
    for _, rec in pairs(O.state().recordsByOid) do
        if O.factionStale(rec) then stale[#stale + 1] = rec end
    end
    for _, rec in ipairs(stale) do
        if rec.factionState == "GRANTED" then O.pauseFaction(rec.factionName, rec.factionOwnerUser) end
    end
end

-- §5.1 F10：同名陣營存在＋leader 未變＋owner 與 actor 都是成員。
-- rename／disband／換 leader／同進程內同名重建 → 同陣營的分享整批持久化 SUSPENDED（O.pauseFaction）；owner 暫離只拒絕、回來即恢復
function O.factionAllows(rec, actorName)
    if not rec.factionShare or rec.factionState ~= "GRANTED" or not MVM.sandbox("AllowFactionShare", true) then return false end
    local f = boundFaction(rec)
    if f == nil then
        O.pauseFaction(rec.factionName, rec.factionOwnerUser)
        return false
    end
    R.factionRefs[rec.oid] = f
    return factionHas(f, rec.ownerUser) and factionHas(f, actorName)
end

-- 目前的陣營成員（供投影與追蹤收件者計算）；有效條件與 factionAllows 一致：
-- 沙盒允許、同名陣營存在、領袖未變、不是同進程內解散後重建的新物件。不成立時回空（不在這裡寫帳本）
function O.factionMembers(rec)
    local out = {}
    if not rec.factionShare or rec.factionState ~= "GRANTED" or not MVM.sandbox("AllowFactionShare", true) then return out end
    local f = boundFaction(rec)
    if f == nil then return out end
    out[f:getOwner()] = true
    local players = f:getPlayers()
    for i = 0, players:size() - 1 do out[players:get(i)] = true end
    return out
end

-- 陣營分享暫停中、這個人現在和車主在同名陣營（換領袖後的成員）：被擋時說清楚原因（FACTION_PAUSED），快照也只給這些人暫停提示
function O.factionPausedFor(rec, who)
    if who == nil or who == rec.ownerUser or not rec.factionShare or rec.factionState ~= "SUSPENDED"
        or not O.AUTHORIZABLE[rec.recordState] or rec.recordState == "QUARANTINED"
        or (rec.factionActionBits or 0) == 0 or not MVM.sandbox("AllowFactionShare", true) then return false end
    local f = Faction.getFaction(rec.factionName)
    return f ~= nil and factionHas(f, who) and factionHas(f, rec.ownerUser)
end

function O.grantBits(rec, user)
    for _, g in ipairs(rec.grants or {}) do if g.user == user then return g.bits end end
    return nil
end

-- --------------------------------------------------------------- canUse ---
-- 權威授權。回 allowed, reason, record。順序：租用到期鎖定（MANAGE 除外）→ 車主 → 分享／陣營／公開（MANAGE 除外）
-- → 管理員越權 → 拒絕。管理員身分本身不放行，要在車隊視窗開啟越權；有分享權限的管理員照一般成員記，不寫 ADMIN_BYPASS。
-- 鎖定的車與 QUARANTINED 紀錄只有越權中的管理員能用（記成越權）。公開分享也要有身分（同分享：分割畫面與身分未確認的人不能用）
function O.canUse(actor, vehicle, action, context)
    if MVM.ACTIONS[action] == nil then return false, "UNKNOWN_ACTION" end
    if actor == nil or vehicle == nil then return false, "BAD_TARGET" end
    if O.state() == nil then return false, "NOT_READY" end
    local verdict, rec = O.lookup(vehicle)
    if rec == nil then return true, "UNCLAIMED" end
    return O.allowsRecord(actor, rec, action, context)
end

-- 已找到紀錄後的判定（canUse 與指令防火牆共用；不在世界上的紀錄，例如拖車載著的車，也用這個）。
-- context.query＝只問不做（顯示、輪詢、先問再決定）：不記拒絕、不寫 ADMIN_BYPASS；context.silent 只省 ADMIN_BYPASS
function O.allowsRecord(actor, rec, action, context)
    if MVM.ACTIONS[action] == nil then return false, "UNKNOWN_ACTION", rec end
    if rec.quarantineReason == "RECOVERY_ORPHAN" then return false, "QUARANTINED", rec end
    local who = O.principal(actor)
    local query = context ~= nil and context.query == true
    -- 鎖定的車連車主也不能用（解除綁定、改名、分享等車主管理命令不經這裡）；越權中的管理員照常，記成越權
    local locked = rec.lock ~= nil and action ~= "MANAGE"
    if locked and not O.overrideActive(actor) then
        if not query then O.deny(who, action, rec.oid, "RENT_LOCKED") end
        return false, "RENT_LOCKED", rec
    end
    local quarantined = rec.recordState == "QUARANTINED"
    if not quarantined and not locked then
        if who ~= nil and who == rec.ownerUser then return true, "OWNER", rec end
        if action ~= "MANAGE" then
            local bits = O.grantBits(rec, who)
            if bits ~= nil and MVM.bitsAllow(bits, action) then return true, "MEMBER", rec end
            if MVM.bitsAllow(rec.factionActionBits or 0, action) and O.factionAllows(rec, who) then return true, "FACTION", rec end
            if who ~= nil and MVM.bitsAllow(rec.publicBits or 0, action) then return true, "PUBLIC", rec end
        end
    end
    if O.overrideActive(actor) then
        -- watchdog 每秒查（silent）：不重複寫 bypass
        if not (context ~= nil and (context.silent == true or query)) then
            O.audit("WARN", "ADMIN_BYPASS", { actor = who, oid = rec.oid, owner = rec.ownerUser,
                reason = action .. (context and context.mod and (" " .. s(context.mod)) or "") })
        end
        return true, "ADMIN", rec
    end
    -- 陣營分享暫停中（換領袖後）的陣營成員：說清楚是暫停、要車主恢復；其他人照舊 NOT_AUTHORIZED
    local reason = quarantined and "QUARANTINED"
        or (action ~= "MANAGE" and MVM.bitsAllow(rec.factionActionBits or 0, action) and O.factionPausedFor(rec, who) and "FACTION_PAUSED")
        or "NOT_AUTHORIZED"
    if not query then O.deny(who, action, rec.oid, reason) end
    return false, reason, rec
end

-- 授權的拖車裝車（指令防火牆或 adapter 放行時，裝車之前）：受保護的拖車記下即將被寫上的 keyId（lookup 認 KEYID_TOW，
-- 下一個 tick 就觀測）；受保護的被裝車記成待定，這個 tick 內真的移出世界才記下在哪台拖車上（O.onPermanentlyRemove；
-- 卸車時那台拖車載著的紀錄也要 TOW，O.carriedBy）
function O.noteLoad(trailer, vehicle)
    if trailer == nil or vehicle == nil or trailer == vehicle or not O.ready() then return end
    local _, tr = O.lookup(trailer)
    if tr ~= nil then
        R.keyIdPending[tr.oid] = { keyId = vehicle:getKeyId(), atMs = now() }
        if O.observeSoon then O.observeSoon(trailer) end
    end
    -- carrierOid：載它的拖車那時的紀錄（拖車沒綁定時 nil）。sqlId 重啟後會回收給別台，換手時靠它分辨（carrying）
    local _, vr = O.lookup(vehicle)
    if vr ~= nil then R.loadPending[vr.oid] = { sqlId = trailer:getSqlId(), oid = tr and tr.oid or nil, atMs = now() } end
end

-- 每個 tick 結束待定的裝車：沒在同一個 tick 內移出的就是沒裝成（Server.lua OnTick）
function O.endLoadWindow()
    for _ in pairs(R.loadPending) do R.loadPending = {}; return end
end

-- 拖車換了紀錄（原地轉讓）：它載著的紀錄改指新紀錄，換手時才認得出這台拖車還載著貨（carrying）。
-- 舊版只記 carrierSqlId 的貨不必在這裡接：拖車編號沒變，之後換號時 adopt 會補上 carrierOid
function O.moveCargo(from, to)
    for _, r in pairs(R.outOfWorld) do
        if r.carrierOid == from.oid then
            r.carrierOid = to.oid
            O.bump(r)
        end
    end
end

-- 這台拖車載著（已移出世界、carrierSqlId 相同）的可授權紀錄。先觀測：剛放出來的拖車在這裡才接回時，貨要先跟著換號（adopt）
function O.carriedBy(trailer)
    local out = {}
    if trailer == nil then return out end
    local st = O.state()
    if st ~= nil then O.lookup(trailer) end
    local sqlId, keyId, script = native(trailer)
    for _, rec in pairs(R.outOfWorld) do
        if rec.carrierSqlId == sqlId then
            local on = st == nil or aboard(rec, sqlId, keyId, script)
            if on == nil then on = holds(trailer, rec) end
            if on then out[#out + 1] = rec end
        end
    end
    return out
end

-- 這筆紀錄的車：已載入、三欄位一致的那台（移出世界的紀錄沒有車）。只讀，不像 O.lookup 會改紀錄
function O.findLoaded(rec)
    if rec.removedAtMs then return nil end
    local it = getCell():getVehicles():iterator()
    while it:hasNext() do
        local v = it:next()
        if v:getSqlId() == rec.sqlIdHint and v:getKeyId() == rec.keyIdHint and v:getScriptName() == rec.vehicleScript
            and not v:isRemovedFromWorld() then
            return v
        end
    end
    return nil
end

-- 這筆（移出世界的拖車）載著別筆受保護紀錄：換手會留下沒綁定、卻載著受保護車的拖車（同 O.hasCargo）。
-- 載貨時拖車紀錄還在（可授權）就只認它；不在（拖車那時沒綁定、之後原地轉讓或結束）才退回比 sqlId，寧可多擋。
-- 那筆拖車紀錄移出世界後才結束時照 aboard 比三欄位：對不上就是重啟後拿到回收舊編號的別台
local function carrying(rec)
    local st = O.state()
    for _, r in pairs(R.outOfWorld) do
        if r ~= rec then
            local carrier = r.carrierOid and st.recordsByOid[r.carrierOid]
            if carrier and O.AUTHORIZABLE[carrier.recordState] then
                if carrier == rec then return true end
            elseif rec.removedSqlId ~= nil and r.carrierSqlId == rec.removedSqlId
                and aboard(r, rec.removedSqlId, rec.keyIdHint, rec.vehicleScript) ~= false then
                return true
            end
        end
    end
    return false
end

-- 這筆紀錄的車載著受保護紀錄：結束它會留下沒綁定、卻載著受保護車的拖車（整台能被掛走；收著的拖車放回時拿到新編號，貨就對不上），
-- 解除綁定、回報遺失、管理員釋出都拒絕（CARRIER_HAS_CARGO），待釋放、閒置與租用保留到期也先不結束
function O.hasCargo(rec)
    if rec.removedAtMs then return carrying(rec) end
    local v = false -- 這筆的車：要看拖車自己記的貨時才找，最多找一次
    for _, r in pairs(R.outOfWorld) do
        if r.carrierSqlId == rec.sqlIdHint then
            local on = aboard(r, rec.sqlIdHint, rec.keyIdHint, rec.vehicleScript)
            if on == nil then
                if v == false then v = O.findLoaded(rec) end
                on = holds(v, r)
            end
            if on then return true end
        end
    end
    return false
end

-- Project RV Interior 的車內房間（室內巡查用，ActionGuards 的 roomCheck）：有人經伺服器驗過、從這台綁定車進了房間，
-- 就把房間錨點記在紀錄上。每筆紀錄各記自己的；兩筆記到同一間（上游一台車配一間，正常不會發生）時記一筆稽核，
-- 巡查對其中任一筆有權限就不請出。沒綁定的車進了某筆紀錄記的房間：那筆記的是舊的對應，放掉並記稽核（不然從沒綁定的車
-- 進去的人會被請出；那台綁定車下次有人進房間時重記）。已終結的紀錄不清欄位（轉讓時帶到新紀錄），查詢時濾掉
function O.noteRoom(vehicle, room, player)
    if vehicle == nil or type(room) ~= "table" or not MVM.isInt(room.x) or not MVM.isInt(room.y) or not O.ready() then return end
    local _, rec = O.lookup(vehicle)
    if rec ~= nil and rec.roomX == room.x and rec.roomY == room.y then return end
    local stale = {}
    for _, other in pairs(R.rooms) do
        if other ~= rec and other.roomX == room.x and other.roomY == room.y and O.AUTHORIZABLE[other.recordState] then
            if rec == nil then stale[#stale + 1] = other
            else O.audit("WARN", "ROOM_SHARED", { actor = O.principal(player), oid = rec.oid, owner = rec.ownerUser, reason = other.oid }) end
        end
    end
    for _, other in ipairs(stale) do -- 走訪完才動 R.rooms
        other.roomX, other.roomY = nil, nil
        R.rooms[other.oid] = nil
        O.bump(other)
        O.audit("WARN", "ROOM_RELEASED", { actor = O.principal(player), oid = other.oid, owner = other.ownerUser, vehicle = (native(vehicle)) })
    end
    if rec == nil then return end
    rec.roomX, rec.roomY = room.x, room.y
    R.rooms[rec.oid] = rec
    O.bump(rec)
end

-- 上游的房間排在 60 格格線上（shared/RVVehicleTypes.lua）：以錨點為中心、每邊 60 格的方塊互不重疊，不比樓層
local ROOM_HALF = 30

-- 這個座標落在哪些可授權紀錄記的房間範圍裡（沒有回 nil）
-- shortcut: 每次掃全部記了房間的紀錄, 記了房間的紀錄上千筆時改用格線索引
function O.roomClaims(x, y)
    local out = nil
    for _, rec in pairs(R.rooms) do
        local dx, dy = x - rec.roomX, y - rec.roomY
        if dx >= -ROOM_HALF and dx < ROOM_HALF and dy >= -ROOM_HALF and dy < ROOM_HALF and O.AUTHORIZABLE[rec.recordState] then
            out = out or {}
            out[#out + 1] = rec
        end
    end
    return out
end

-- Project RV Interior 的房客帳（刪車用）。上游 Players[key] 進房時記、只有經它的出口離房才清（RVServerMP_V3.lua:99-104、:290），
-- 死亡、換角、被傳送救出、recover 換新 key 都會留下 ActualRoom；上游的 key 也不能拿來認人，身分與離開只看本 MOD 自己記的。
-- rvStays[principal]＝{ x, y＝房間錨點, sql＝進房時的車, key, tok＝這次進房的上游 key 與代號, at＝准許時間，看到人到房內就清 }。
-- 進房成功時記帳，並在上游這次的項目蓋上同一個 tok（不放帳號）；伺服器看到到過房裡的人在房外或死亡才清帳，並在那個項目記 mvmLeft。
-- 刪車只把有 mvmLeft 的上游項目當殘留：沒章（升級前、沒身分的人）、帳掉了、准許後一直沒看到人到房內，都照擋
local RV_MD = "modPROJECTRVInterior"

local function rvPlayers()
    if not ModData.exists(RV_MD) then return nil end
    local players = rawget(ModData.get(RV_MD), "Players")
    return type(players) == "table" and players or nil
end
local function hasAny(t) for _ in pairs(t) do return true end return false end
local function setStay(who, s) O.mapSet("rvStays", who, s); O.bump(nil) end

-- postEnter（上游已寫好這次的項目 Players[key]＝{ ActualRoom＝room …}、送出傳送）：記房客帳，同一張項目才蓋章
function O.noteStay(player, vehicle, room)
    if vehicle == nil or type(room) ~= "table" or not MVM.isInt(room.x) or not MVM.isInt(room.y) or not O.ready() then return end
    local who = O.principal(player)
    if who == nil then return end
    local key, players = player:getModData().projectRV_playerId, rvPlayers()
    local e = type(key) == "string" and #key <= 16 and players and rawget(players, key) or nil
    local tok = nil
    if type(e) == "table" and rawget(e, "ActualRoom") == room then
        tok = tostring(O.state().ledgerRevision) .. ":" .. tostring(now())
        e.mvmTok = tok
    end
    setStay(who, { x = room.x, y = room.y, sql = vehicle:getSqlId(), key = tok and key, tok = tok, at = now() })
end

-- 巡查與刪車前：伺服器看到的位置才清房客帳；站在記了房間的範圍裡、帳上沒有的人補記（升級前就進房、被傳送進去的人）
function O.seeStay(player)
    local st = O.state()
    if st == nil then return end
    local x, y = player:getX(), player:getY()
    local claims = O.roomClaims(x, y)
    if claims == nil and not hasAny(st.rvStays) then return end
    if not O.ready() then return end
    -- 活人所在的格子還沒載入（剛登入）：位置不算看到。死亡時引擎把角色移出格子（IsoDeadBody 建構時 removeFromSquare），死亡本身就算看到
    local dead = player:isDead()
    if not dead and player:getCurrentSquare() == nil then return end
    local who = O.principal(player)
    if who == nil then return end
    local s = st.rvStays[who]
    if s ~= nil then
        local dx, dy = x - s.x, y - s.y
        if not dead and dx >= -ROOM_HALF and dx < ROOM_HALF and dy >= -ROOM_HALF and dy < ROOM_HALF then
            if s.at ~= nil then s.at = nil; O.bump(nil) end
            return
        end
        local players = s.tok ~= nil and rvPlayers() or nil
        local e = players and rawget(players, s.key) or nil
        local ours = type(e) == "table" and rawget(e, "mvmTok") == s.tok
        if not dead and s.at ~= nil then
            -- 准許後還沒看到人到房內：上游這次的項目記他已走出口（房間清掉了），或伺服器看到他站在另一間記了的房間，才清帳、不記離開；
            -- 否則留著（上游已送出的傳送不會撤回，不看經過多久）
            if claims == nil and not (ours and rawget(e, "ActualRoom") == nil) then return end
        elseif ours then
            e.mvmLeft = true
        end
        setStay(who, nil)
    end
    if claims ~= nil and not dead then
        -- 補記：他自己的上游項目也在這個房間（被傳回房裡）就把那筆記的離開作廢。代號不接（key 客戶端改得到，接了會讓他離開時
        -- 替別人的項目記離開）；作廢後那筆沒人再記離開，刪車回 ROOM_UNCONFIRMED（多擋，走退路）
        local c, key = claims[1], player:getModData().projectRV_playerId
        local players = type(key) == "string" and rvPlayers() or nil
        local e = players and rawget(players, key) or nil
        local room = type(e) == "table" and rawget(e, "ActualRoom") or nil
        if type(room) == "table" and rawget(room, "x") == c.roomX and rawget(room, "y") == c.roomY then e.mvmLeft = nil end
        setStay(who, { x = c.roomX, y = c.roomY })
    end
end

-- 刪車：這台車的房間裡有沒有人。"ROOM_OCCUPIED", 帳號；"ROOM_UNCONFIRMED"＝上游記著人、沒看到他離開；
-- 沒有人時回 nil, nil, 放行的殘留項目 key 清單（刪成了才記稽核）
function O.roomHolder(vehicle, recs)
    local st, sql = O.state(), vehicle:getSqlId()
    local function forCar(s) -- 房客帳記的是這台車（車號，或紀錄記的房間）
        if s.sql == sql then return true end
        for _, r in ipairs(recs) do if r.roomX == s.x and r.roomY == s.y then return true end end
        return false
    end
    for who, s in pairs(st.rvStays) do
        if forCar(s) then return "ROOM_OCCUPIED", who end
    end
    local players = rvPlayers()
    if players == nil then return nil, nil, {} end
    local id = vehicle:hasModData() and rawget(vehicle:getModData(), "projectRV_uniqueId") or nil
    local stale = {}
    local unconfirmed = false
    for key, e in pairs(players) do
        local room = type(e) == "table" and rawget(e, "ActualRoom") or nil
        if room ~= nil then
            local mine = id ~= nil and tostring(rawget(e, "VehicleId")) == tostring(id)
            for _, r in ipairs(type(room) == "table" and recs or {}) do
                if r.roomX ~= nil and rawget(room, "x") == r.roomX and rawget(room, "y") == r.roomY then mine = true end
            end
            if mine and rawget(e, "mvmLeft") ~= true then
                local tok = rawget(e, "mvmTok")
                for who, s in pairs(tok ~= nil and st.rvStays or {}) do
                    if s.tok == tok then return "ROOM_OCCUPIED", who end
                end
                unconfirmed = true -- 繼續找：後面可能有認得出的房客
            end
            if mine then stale[#stale + 1] = tostring(key) end
        end
    end
    if unconfirmed then return "ROOM_UNCONFIRMED" end
    return nil, nil, stale
end

-- 用車鑰匙編號（keyId）問 TRACK，不需要車子載入（其他 MOD 對沒載入的車輪詢最後位置用，例 Tesla 手機 App 每 2 秒）：
-- 這個 keyId（有給 script 時只看同車型）的可授權紀錄每筆都照 O.allowsRecord 判（車主、分享、陣營、鎖定、越權規則同 canUse）；
-- 沒有紀錄＝沒綁定，回 true, "UNCLAIMED"（同 canUse）。同 keyId 兩筆以上要每筆都過、回第一個拒絕原因：Autotsar 載過車的拖車
-- 紀錄會留著被載車的 keyId（KEYID_TOW），所以呼叫端要給 script 才不會被別人的拖車擋下。一律 silent：輪詢不寫 ADMIN_BYPASS
-- （拒絕照常進 DENY 聚合）
-- ponytail: 每次掃整本帳本（R.byKeyId 一個 keyId 只記一個 sqlId，撞號會漏、暫時不在世界上的也不在裡面）；紀錄上萬時改 keyId 多值索引
local SILENT = { silent = true }
-- script 要是完整車型（Module.Name，getScriptName）：短名或空字串對不上任何紀錄，會變成「沒綁定」放行，所以拒絕
function O.canTrackKeyId(actor, keyId, script)
    if actor == nil or not MVM.isInt(keyId) then return false, "BAD_TARGET" end
    if script ~= nil and (type(script) ~= "string" or not script:find(".", 1, true)) then return false, "BAD_TARGET" end
    local st = O.state()
    if st == nil then return false, "NOT_READY" end
    local reason = "UNCLAIMED"
    for _, rec in pairs(st.recordsByOid) do
        if rec.keyIdHint == keyId and O.AUTHORIZABLE[rec.recordState] and (script == nil or rec.vehicleScript == script) then
            local ok, why = O.allowsRecord(actor, rec, "TRACK", SILENT)
            if not ok then return false, why end
            reason = why
        end
    end
    return true, reason
end

-- 收在別的 MOD 裡的車（Pack & Throw 膠囊：收車時 O.onPermanentlyRemove 已標成移出世界）換手。
-- stored＝{ script＝getScriptName, keyId, parts＝{ [零件 id]＝零件 modData 表 } }：parts 是呼叫端快照裡的表，見證在這裡原地換新或移除。
-- 只認見證指到「移出世界、epoch／車型／keyId 都相同」的可授權紀錄（同 adopt）；車主換人一定換 oid，所以舊見證找不到紀錄
local function storedWitnesses(stored)
    local out = {}
    for _, md in pairs(stored.parts) do
        local w = type(md) == "table" and rawget(md, WITNESS_KEY) or nil
        if type(w) == "table" and type(w.oid) == "string" then out[#out + 1] = { md = md, w = w } end
    end
    return out
end

local function storedMatch(rec, w, stored)
    return rec ~= nil and rec.epoch == w.epoch and rec.vehicleScript == stored.script and rec.keyIdHint == stored.keyId
end

-- 回 紀錄, 帶見證的那張 modData；沒有見證回 nil；有見證但帳本不可寫回 nil, 原因（缺分片時找不到≠沒綁定）；找不到回 nil, nil, 見證清單
local function storedRecord(stored)
    local list = storedWitnesses(stored)
    if #list == 0 then return nil end
    local st = O.state()
    if st == nil then return nil, "NOT_READY" end
    local ok, reason = O.ready()
    if not ok then return nil, reason end
    for _, e in ipairs(list) do
        local rec = st.recordsByOid[e.w.oid]
        if storedMatch(rec, e.w, stored) and O.AUTHORIZABLE[rec.recordState] and rec.removedAtMs then return rec, e.md end
    end
    return nil, nil, list
end

-- script 要是完整車型（getScriptName）：短名對不上任何紀錄，會變成「沒綁定」放行（同 canTrackKeyId）
local function validStored(stored)
    return type(stored) == "table" and type(stored.script) == "string" and stored.script:find(".", 1, true) ~= nil
        and MVM.isInt(stored.keyId) and type(stored.parts) == "table"
end

-- 只問不做（呼叫端列物品時每列都問）：不寫稽核、不記拒絕。不看租用鎖定（同 H.transfer）
function O.canTransferStored(player, stored)
    if player == nil or not validStored(stored) then return false, "BAD_TARGET" end
    local rec, found, list = storedRecord(stored)
    if rec == nil then
        if found then return false, found end
        if list then
            for _, e in ipairs(list) do if needsReview(e.w) then return false, "QUARANTINED" end end
        end
        -- 快照裡沒有對得上的見證，帳本卻有同車型、同 keyId 的可授權紀錄（收車時見證已失效、或膠囊是舊副本）：不能當成沒綁定上架
        local st = O.state()
        if st == nil then return false, "NOT_READY" end
        local ok, reason = O.ready()
        if not ok then return false, reason end
        for _, r in pairs(st.recordsByOid) do
            if O.AUTHORIZABLE[r.recordState] and r.keyIdHint == stored.keyId and r.vehicleScript == stored.script then
                return false, "WITNESS_STALE"
            end
        end
        return true, "UNCLAIMED"
    end
    if rec.recordState == "QUARANTINED" then return false, "QUARANTINED" end
    local who = O.principal(player)
    if who == nil or who ~= rec.ownerUser then return false, "NOT_OWNER" end
    if carrying(rec) then return false, "CARRIER_HAS_CARGO" end
    return true, "OWNER"
end

-- 同一份舊見證、同一位收件者再問（呼叫端上次的結果沒存成）：照樣回 TRANSFERRED，寫回同一份新見證。
-- 只認那次轉出建的新紀錄（storedFrom／storedFromEpoch＝舊見證），而且車從那次之後還沒放出來過（adopt 會清掉）；
-- 記在新紀錄上，賣家移除或清掉舊紀錄都不影響。其他人一律沒綁定
local function storedReplay(list, stored, toPlayer)
    local pending = false
    for _, e in ipairs(list or {}) do
        if needsReview(e.w) then pending = true end
        for _, fresh in pairs(R.outOfWorld) do
            if fresh.storedFrom == e.w.oid and fresh.storedFromEpoch == e.w.epoch and fresh.vehicleScript == stored.script
                and fresh.keyIdHint == stored.keyId and O.AUTHORIZABLE[fresh.recordState] then
                local to = O.principal(toPlayer)
                if to == nil then return nil, "IDENTITY_UNVERIFIED" end
                if fresh.ownerUser == to then
                    if fresh.recordState == "QUARANTINED" then return nil, "QUARANTINED" end
                    rawset(e.md, WITNESS_KEY, witnessFor(fresh))
                    return "TRANSFERRED"
                end
            end
        end
    end
    if pending then return nil, "QUARANTINED" end
    return "UNCLAIMED"
end

-- 把收著的車的綁定交給 toPlayer（呼叫端已用 canTransferStored 取得原車主同意，這裡不再驗賣家）。
-- 回 nil, 原因＝帳本與 stored 都不動（呼叫端會重問，所以不寫稽核、不推送）；UNCLAIMED／SAME_OWNER＝不動；
-- TRANSFERRED＝舊紀錄 RELEASED、建新紀錄（新 oid／epoch、清空分享）、見證換新；RELEASED, 原因＝收件者不能再綁（名額滿、伺服器擋新綁定）：
-- 舊紀錄 RELEASED、不建新紀錄、見證移除，車放出來是沒綁定的。context 可省略（Kahlua 少傳的參數不保證是 nil，所以用 ... 接）
function O.transferStored(stored, toPlayer, ...)
    local context = ...
    if toPlayer == nil or not validStored(stored) then return nil, "BAD_TARGET" end
    local rec, found, list = storedRecord(stored)
    if rec == nil then
        if found then return nil, found end
        return storedReplay(list, stored, toPlayer)
    end
    if rec.recordState == "QUARANTINED" then return nil, "QUARANTINED" end
    local to = O.principal(toPlayer)
    if to == nil then return nil, "IDENTITY_UNVERIFIED" end
    if to == rec.ownerUser then return "SAME_OWNER" end
    if carrying(rec) then return nil, "CARRIER_HAS_CARGO" end
    local mod, from = s(type(context) == "table" and context.mod or nil), rec.ownerUser
    local blocked = O.claimBlocked(to)
    if blocked == "QUOTA_EXCEEDED" and O.paidSlotsNow then
        -- claimBlocked 把讀不到的付費名額算成 0（只適合擋新增）。要解除賣家的綁定前用同一份權益重判（usable 扣寬限），確認不了就等下次重問
        local free = O.paidSlotsNow(to)
        if free == nil then return nil, "PAID_SLOTS_UNREADABLE" end
        if O.quotaUsed(to) < O.quotaBase(to) + free then blocked = nil end
    end
    if blocked then
        O.setState(rec, "RELEASED", "STORED_RELEASE " .. blocked, { actor = mod })
        rawset(found, WITNESS_KEY, nil)
        if MVM.RentLock then MVM.RentLock.evaluate(from) end
        return "RELEASED", blocked
    end
    O.setState(rec, "RELEASED", "STORED_TRANSFER_OUT", { actor = mod })
    -- 最後位置不帶：那是原車主收車的地方，新車主的車隊與地圖上顯示位置不明，車放出來時 adopt 會補上
    local t = now()
    local fresh = { oid = getRandomUUID(), epoch = getRandomUUID(), recordState = "ACTIVE", ownerUser = to, claimedAtMs = t,
        lossGeneration = R.meta.lossAcceptedRevision,
        sqlIdHint = rec.sqlIdHint, keyIdHint = rec.keyIdHint, vehicleScript = rec.vehicleScript, witnessPartId = rec.witnessPartId,
        customName = rec.customName or "", grants = {}, factionShare = false, factionState = "NONE", factionActionBits = 0, publicBits = 0,
        removedAtMs = rec.removedAtMs, removedSqlId = rec.removedSqlId, roomX = rec.roomX, roomY = rec.roomY,
        storedFrom = rec.oid, storedFromEpoch = rec.epoch,
        lastObservedSqlIdAtMs = t, pendingReleaseAtMs = 0, releaseDueAtMs = 0, revision = 1 }
    O.mapSet("recordsByOid", fresh.oid, fresh)
    R.outOfWorld[fresh.oid] = fresh
    addToList(R.byOwner, to, fresh)
    if MVM.isInt(fresh.roomX) and MVM.isInt(fresh.roomY) then R.rooms[fresh.oid] = fresh end
    if O.state().ownerActivity[to] == nil then O.mapSet("ownerActivity", to, { lastSuccessfulLoginAtMs = t }) end
    rawset(found, WITNESS_KEY, witnessFor(fresh))
    O.bump(fresh)
    O.audit("INFO", "TRANSFER", { actor = mod, oid = fresh.oid, epoch = fresh.epoch, owner = to, vehicle = fresh.removedSqlId,
        reason = "from " .. s(from) .. " old " .. rec.oid .. " stored" })
    if O.onRecordChanged then O.onRecordChanged(fresh, nil) end
    if MVM.RentLock then
        MVM.RentLock.evaluate(from)
        MVM.RentLock.evaluate(to)
    end
    return "TRANSFERRED"
end

-- server 端公開 API 換成權威實作（§8.1.1）
MinidoracatVehicleManagerAPI.canUse = function(actor, vehicle, actionCode, context)
    local ok, reason = O.canUse(actor, vehicle, actionCode, context)
    return ok, reason
end
MinidoracatVehicleManagerAPI.canTrackKeyId = function(actor, keyId, script)
    return O.canTrackKeyId(actor, keyId, script)
end
MinidoracatVehicleManagerAPI.canTransferStored = function(player, stored)
    return O.canTransferStored(player, stored)
end
MinidoracatVehicleManagerAPI.transferStored = function(stored, toPlayer, ...)
    return O.transferStored(stored, toPlayer, ...)
end

-- ----------------------------------------------------------- maintenance ---
-- 每分鐘（牆鐘節流）：finalize PENDING_RELEASE、清 tombstone、閒置釋放、聚合 DENY。
-- 閒置釋放：車主最後在線（O.observeLogin 每分鐘刷新）超過 InactivityReleaseDays 天，他的車直接解除綁定（玩家車隊視窗
-- 顯示的「保留到」就是這個時間）。伺服器停機或空服暫停（EveryOneMinute 不跑）的時間不算：兩次維護間隔超過 DOWNTIME_MS，
-- 所有車主的最後在線一起往後移，免得長時間停機後一開服就把所有人的車放掉
local DOWNTIME_MS = 10 * 60000
function O.maintain(force)
    local t = now()
    if not force and MVM.recent(t, R.lastMaintMs, 60000) then return end
    R.lastMaintMs = t
    flushDenies()
    if not O.ready() then return end
    local st = O.state()
    local gap = t - (st.lastMaintAtMs or t)
    if gap > DOWNTIME_MS then
        for _, act in pairs(st.ownerActivity) do act.lastSuccessfulLoginAtMs = (act.lastSuccessfulLoginAtMs or t) + gap end
    end
    st.lastMaintAtMs = t
    local retention = MVM.sandbox("TombstoneRetentionDays", 14) * DAY_MS
    local idleMs = MVM.sandbox("InactivityReleaseDays", 30) * DAY_MS
    local expired = {}
    if idleMs > 0 then
        for owner, act in pairs(st.ownerActivity) do
            if t - (act.lastSuccessfulLoginAtMs or t) > idleMs then expired[owner] = true end
        end
    end
    local drop = {}
    for _, rec in pairs(st.recordsByOid) do
        local state = rec.recordState
        if expired[rec.ownerUser] and (state == "ACTIVE" or state == "WITNESS_STALE" or state == "PENDING_RELEASE") then
            -- 載著受保護紀錄的拖車先不放（CARRIER_HAS_CARGO）：同一位車主的被載車這一輪放掉後，下一輪再放拖車
            if not O.hasCargo(rec) then O.setState(rec, "RELEASED", "INACTIVITY") end
        elseif state == "PENDING_RELEASE" and t >= (rec.releaseDueAtMs or 0) then
            if not O.hasCargo(rec) then O.setState(rec, "RELEASED", "RELEASE_FINALIZED") end
        elseif O.TOMBSTONE[state] and t - (rec.endedAtMs or t) > retention then
            drop[#drop + 1] = rec
        end
    end
    for _, rec in ipairs(drop) do O.removeRecord(rec) end
    -- ownerActivity 只留仍有紀錄的 owner（§4.1 容量上界）
    local idle = {}
    for owner in pairs(st.ownerActivity) do
        local list = R.byOwner[owner]
        if list == nil or #list == 0 then idle[#idle + 1] = owner end
    end
    for _, owner in ipairs(idle) do O.mapSet("ownerActivity", owner, nil) end
end

function O.beginRelease(rec, reason)
    local t = now()
    rec.pendingReleaseAtMs = t
    rec.releaseDueAtMs = t + MVM.sandbox("ReleaseFinalizeHours", 24) * HOUR_MS
    rec.releaseReason = reason
    O.setState(rec, "PENDING_RELEASE", reason)
end

-- 曾登入過本伺服器的帳號（本 MOD 啟用後）：伺服器 Lua 查不到離線帳號（白名單只以封包送給管理員客戶端，
-- NetworkUsersPacket.java:26-60），分享與轉讓用這份名單擋掉打錯的名字，免得日後同名新帳號拿到權限。
-- ponytail: 名單只增不減，每人幾十 bytes；上萬人才需要依最後上線時間清理
function O.noteUser(who)
    local st = O.state()
    if st == nil or R.status ~= "READY" or st.knownUsers[who] ~= nil then return end
    O.mapSet("knownUsers", who, now())
    O.bump(nil)
end

-- 分享／轉讓對象是否存在：在線、曾登入過、或本來就是車主
function O.knownUser(who, online)
    local st = O.state()
    return (online and online[who] ~= nil) or (st ~= nil and (st.knownUsers[who] ~= nil or st.ownerActivity[who] ~= nil))
end

-- 在線觀測：online 名單中的 owner 每分鐘更新最後在線時間（閒置釋放從這裡起算）
function O.observeLogin(owner)
    local st = O.state()
    local act = st and st.ownerActivity[owner]
    if act ~= nil then act.lastSuccessfulLoginAtMs = now() end
end

-- 已載入車輛：reconcile 身分並低頻收斂 lastKnown（§7.3：不存每次 sample）；第三方車身標記也在這裡比對修正
-- （陣營成員變動、client 經 transmitModData 竄改後，下次觀測修回）。見證的 owner 也在這裡補：舊見證沒有這欄
-- （加入前綁定的車），oid／epoch 對得上就照帳本重寫，不換 epoch、不改狀態
function O.observeVehicle(vehicle)
    if not O.ready() then return end
    local verdict, rec = O.lookup(vehicle)
    claimTags((verdict == "AUTHORIZED" or verdict == "QUARANTINED") and rec or nil, vehicle)
    if rec == nil or verdict ~= "AUTHORIZED" then return end
    local host = O.hostPart(vehicle, rec.witnessPartId)
    local w = readWitness(host)
    if w ~= nil and w.oid == rec.oid and w.epoch == rec.epoch and w.owner ~= rec.ownerUser then writeWitness(vehicle, host, rec) end
    -- 樓層只信 movingSq：剛生出、讀檔的車還沒跑 postupdate，getZ() 可能是存檔當下的物理高度（公尺），
    -- 這時不記位置，等下一個 tick（Server.lua OnSpawnVehicleEnd 排的再看一次）或每 10 分鐘的掃描
    local sq = vehicle:getMovingSquare()
    if sq == nil then return end
    local x, y, z = vehicle:getX(), vehicle:getY(), sq:getZ()
    if math.abs(x - (rec.lastKnownX or 0)) + math.abs(y - (rec.lastKnownY or 0)) >= 2 or z ~= rec.lastKnownZ then
        rec.lastKnownX, rec.lastKnownY, rec.lastKnownZ, rec.lastKnownAtMs = x, y, z, now()
        O.bump(rec)
        if O.onRecordChanged then O.onRecordChanged(rec, nil) end
        if O.onPositionSaved then O.onPositionSaved(rec) end -- 位置日誌：崩潰沒存檔時用來補回（Export.lua）
    end
end

-- 每 10 分鐘掃一次已載入車輛；IsoCell.getVehicles 在 42.20.4 是 Set，只能用 iterator
function O.scanLoaded(force)
    local t = now()
    if not force and MVM.recent(t, R.lastScanMs, 600000) then return end
    R.lastScanMs = t
    local it = getCell():getVehicles():iterator()
    while it:hasNext() do O.observeVehicle(it:next()) end
end

-- 燒毀車移除（§4.2）：只有對同一物件三欄位全合時才 DESTROYED；不做 keyId 推論式終態
local removeBurnt = ISRemoveBurntVehicle.complete
function ISRemoveBurntVehicle:complete()
    local rec = nil
    if self.vehicle and O.state() and O.ready() then
        local verdict, r = O.lookup(self.vehicle)
        if verdict == "AUTHORIZED" then rec = r end
    end
    local result = removeBurnt(self)
    if rec and self.vehicle:isRemovedFromWorld() and O.AUTHORIZABLE[rec.recordState] then
        O.setState(rec, "DESTROYED", "BURNT_REMOVED", { actor = O.principal(self.character) })
    end
    return result
end

-- 伺服器（含 SP）包 BaseVehicle 方法表的 permanentlyRemove（同 ClientGuards 包 canAccessContainer 的做法：方法表在
-- __classmetatables[BaseVehicle.class].__index，KahluaUtil.java:132-134、LuaJavaClassExposer.java:224-231,287）。
-- MSW（MSW_Common_Commands.lua:2329）與 Autotsar（ATAISLoadVehicle.lua:50,54）都從 Lua 呼叫它；Java 內部呼叫不經過這裡。
-- 本 MOD 的處理包在 pcall 裡、在原函式之前做（車的三欄位還讀得到），原函式一定照常執行
local ORIG_REMOVE_KEY = "MinidoracatVehicleManager_permanentlyRemove"
function O.installRemoveHook()
    local methods = __classmetatables and BaseVehicle and BaseVehicle.class and __classmetatables[BaseVehicle.class]
    methods = methods and methods.__index
    local orig = methods and (rawget(methods, ORIG_REMOVE_KEY) or methods.permanentlyRemove)
    if orig == nil then
        MVM.log("vehicle removal hook NOT installed: BaseVehicle method table not found")
        return false
    end
    rawset(methods, ORIG_REMOVE_KEY, orig) -- Lua 重載時不疊包
    methods.permanentlyRemove = function(vehicle, ...)
        local ok, err = pcall(O.onPermanentlyRemove, vehicle)
        if not ok then MVM.log("removal hook failed: " .. tostring(err)) end
        return orig(vehicle, ...)
    end
    MVM.log("vehicle removal hook installed")
    return true
end
O.installRemoveHook()
