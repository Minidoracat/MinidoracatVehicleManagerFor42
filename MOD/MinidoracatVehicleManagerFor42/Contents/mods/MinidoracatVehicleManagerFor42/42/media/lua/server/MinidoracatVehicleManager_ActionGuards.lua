-- Server 端動作防護（計畫 §8.0–§8.2、Phase 2）：
--   1. 原版 timed action 的 server lifecycle 包裝：第一個突變前 canUse，拒絕就不呼叫原函式並推回權威狀態
--   2. actor intent（§8.1.3）：NetTimedAction 的 character 可被冒充，受保護車的動作要求該連線先送過 prepareAction
--   3. 虛擬鑰匙三個 adapter（發動／解鎖／開門免警報，Phase 0 gate 15 實證）
--   4. AutoDrive 裝置槽唯一突變點 MDAD.applyDeviceChange（Phase 0 gate 25 實證）；召喚 MinidoracatAutoDriveAPI.startSummon 要 DRIVE
--   5. 佔座 watchdog 與拖掛對帳（事後偵測，D 級）
--   6. 放行的 complete、AutoDrive 換裝置之後通知停車保全：多人伺服器（換裝置不分單機多人）只把改到的零件寫進基準
--      （MVM.Parked.snap／settle），單機的 complete 整台重記（MVM.Parked.touch）
--   7. Project RV Interior 的車內房間（要 CARGO）：單人掛它的 preEnter 擋進入（多人的進入由指令防火牆判）；
--      多人伺服器掛 postEnter 記下綁定車的房間，watchdog 把房間裡沒有權限的人請出去（室內巡查）
--   8. Trucksmith 的遠距搬運（包 Trucksmith.FarMove.resolve）：沒綁定的車也套原版的安全屋搜刮規則
--   9. 發動引擎（包 BaseVehicle 方法表的 tryStartEngine）：駕駛座上的人要有 DRIVE；有 DRIVE 就不用實體鑰匙（虛擬鑰匙）。
--      單人按前進鍵不經過這個包裝，由 G.keylessStart 補上發動
-- 未受保護的車（無紀錄）一律照原版走，不要求 intent。
if isClient() then return end
require "MinidoracatVehicleManager_API"
require "MinidoracatVehicleManager_Actions"
require "MinidoracatVehicleManager_OwnershipSystem"
require "MinidoracatVehicleManager_Server"
for _, path in ipairs({ "ISInstallVehiclePart", "ISUninstallVehiclePart", "ISRepairEngine", "ISRepairLightbar",
    "ISTakeEngineParts", "ISAddGasolineToVehicle", "ISTakeGasolineFromVehicle", "ISRefuelFromGasPump", "ISDeflateTire",
    "ISInflateTire", "ISHotwireVehicle", "ISRemoveBurntVehicle", "ISStartVehicleEngine", "ISShutOffVehicleEngine", "ISLockDoors",
    "ISLockVehicleDoor", "ISUnlockVehicleDoor", "ISOpenVehicleDoor", "ISCloseVehicleDoor", "ISOpenCloseVehicleWindow", "ISSmashVehicleWindow" }) do
    require("Vehicles/TimedActions/" .. path)
end
require "Vehicles/TimedActions/ISFixVehiclePartAction"
require "TimedActions/ISSmashWindow"
require "TimedActions/Animals/ISAddAnimalInTrailer"
require "TimedActions/Animals/ISRemoveAnimalFromTrailer"
require "RadioCom/ISRadioAction"
require "TimedActions/ISDeviceMediaAction"

local MVM = MinidoracatVehicleManager
local O, S = MVM.Own, MVM.Srv
local G = {}
MVM.Guards = G

local INTENT_TTL_MS = 180000 -- 排入佇列到 server 執行：走位＋動作時間
local EARLY_INTENT_TTL_MS = 7200000 -- early 的動作一次可以做幾十分鐘，排在後面的那一個要等它做完
local INTENTS_PER_ACTOR = 64 -- 佇列可以排很多動作，前面的 early 動作做完之前都不會用掉
-- watchdog 每 WATCHDOG_MS 跑一次、每次最多查 WATCHDOG_BATCH 人（每秒上限 100 人，與舊的 0.1 秒×10 人相同）。
-- 每人照沙盒 WatchdogIntervalSeconds 到期；到期後最慢 0.25 秒內查到（舊做法 0.1 秒）
local WATCHDOG_MS, WATCHDOG_BATCH = 250, 25
-- early 的動作（加油機與油罐車加油、W900 抽注）被拒後隔這麼久再推一次零件的量：玩家端收到拒絕之後還會再更新一次才停，馬上推回會被它蓋掉
local RESYNC_MS = 2000
-- 室內巡查請出一次後這麼久不再查這個人：等他的位置同步回來，也不重複觸發上游的離開流程（client/RVClientMP_V3.lua:79-116）
local RV_GRACE_MS = 5000

-- due／seen：IsoPlayer → 下次檢查時間／最後一次在在線清單看到的時間（watchdog）；summons：IsoPlayer → 經本 MOD 放行的召喚車 id；
-- resync：VehiclePart → early 動作被拒的時間（之後再推一次它的量）；summonErrs：重驗出錯已記過 log 的車 id；rvAt：IsoPlayer → 室內巡查上次請他出去的時間
local R = { intents = {}, wrapped = {}, marks = {}, resync = {}, due = {}, seen = {}, summons = {}, summonErrs = {}, rvAt = {}, rewraps = 0, lastRun = 0, lastPrune = 0 }
G.R = R

local function now() return getTimestampMs() end

-- ------------------------------------------------------------------ intent ---
-- 連線身分由 OnClientCommand 的 player 決定（GameServer 以 connection 反查），client 不能替別人送
function G.onIntent(player, who, a)
    local v = getVehicleById(a.vehicleId)
    if v == nil then return end
    local list = R.intents[who]
    if list == nil then list = {}; R.intents[who] = list end
    local t, spec = now(), MVM.adapterFor(a.class)
    for i = #list, 1, -1 do if list[i].exp < t then table.remove(list, i) end end
    if #list >= INTENTS_PER_ACTOR then table.remove(list, 1) end
    list[#list + 1] = { cls = a.class, sqlId = v:getSqlId(), partId = a.partId,
        exp = t + (spec and spec.early and EARLY_INTENT_TTL_MS or INTENT_TTL_MS) }
end

local function takeIntent(who, cls, vehicle, part)
    local list = R.intents[who]
    if list == nil then return false end
    local t, sqlId, partId = now(), vehicle:getSqlId(), part and part:getId() or nil
    for i, it in ipairs(list) do
        if it.exp >= t and it.cls == cls and it.sqlId == sqlId and (partId == nil or it.partId == partId) then
            table.remove(list, i)
            return true
        end
    end
    return false
end

-- ------------------------------------------------------------------ pushback ---
local function pushback(spec, a, vehicle, part)
    if vehicle == nil then return end
    for _, kind in ipairs(spec.push or {}) do
        if part and kind == "item" then vehicle:transmitPartItem(part)
        elseif part and kind == "condition" then vehicle:transmitPartCondition(part)
        elseif part and kind == "moddata" then vehicle:transmitPartModData(part)
        elseif part and kind == "door" then vehicle:transmitPartDoor(part)
        elseif part and kind == "window" then vehicle:transmitPartWindow(part)
        elseif kind == "can" and a.item and a.item.syncItemFields then a.item:syncItemFields()
        elseif kind == "alldoors" then
            for i = 0, vehicle:getPartCount() - 1 do
                local p = vehicle:getPartByIndex(i)
                if p and p:getDoor() then vehicle:transmitPartDoor(p) end
            end
        end
    end
    for _, extra in ipairs(spec.also or {}) do
        local other = extra.partOf and extra.partOf(a)
        if other and other:getVehicle() then other:getVehicle():transmitPartModData(other) end
    end
end

-- early 的動作被拒 RESYNC_MS 之後：零件的量再推一次
local function resync(t)
    local due = nil
    for part, at in pairs(R.resync) do
        if not MVM.recent(t, at, RESYNC_MS) then due = due or {}; due[#due + 1] = part end
    end
    for _, part in ipairs(due or {}) do
        R.resync[part] = nil
        if part:getVehicle() then part:getVehicle():transmitPartModData(part) end
    end
end

-- need＝被擋的動作碼（玩家端提示「需要哪項權限」）；owner＝車主帳號（CommandGate.ownerFor）。
-- 選填第 6 個參數＝那台車（呼叫端已經有時傳進來，省掉 ownerFor 找車）
local function enforce(player, action, reason, oid, need, ...)
    if player and instanceof(player, "IsoPlayer") then
        S.send(player, "enforcement", { action = action, reason = reason, oid = oid, need = need,
            owner = MVM.CommandGate.ownerFor(player, reason, oid, ...) })
    end
end

-- 多選一（例：前蓋 REPAIR 或 SALVAGE）：先只問（query），挑不靠越權就放行的那一個（沒有才用越權的）正式判定，
-- 拒絕與 ADMIN_BYPASS 只記實際採用的那一筆。全都不過時挑有紀錄的拒絕（陣營分享暫停優先，提示才說得出怎麼辦）
local function canUseAny(actor, vehicle, actions, context)
    local pick = actions[1]
    if #actions > 1 then
        local probe = { query = true }
        for k, v in pairs(context or {}) do if probe[k] == nil then probe[k] = v end end
        local allowed, viaAdmin, denied = nil, nil, nil
        for _, act in ipairs(actions) do
            local ok, reason, rec = O.canUse(actor, vehicle, act, probe)
            if ok and reason ~= "ADMIN" then allowed = act; break end
            if ok then viaAdmin = viaAdmin or act
            elseif rec ~= nil and (denied == nil or reason == "FACTION_PAUSED") then denied = act end
        end
        pick = allowed or viaAdmin or denied or pick
    end
    local ok, reason, rec = O.canUse(actor, vehicle, pick, context)
    return ok, reason, rec, pick
end

-- 一台車的判定：受保護的車（有紀錄）要有權限；伺服器上每台受保護的車各要消費一筆 intent（消費記在 a[flag]）。
-- 管理員越權每個動作每台車只記一筆（記在 a[bypass]；做到一半才改靠越權的也要記）。
-- wait＝還沒收到 intent 先不擋，留給下一個階段判
local function judge(spec, a, vehicle, part, actions, flag, wait)
    local bypass = flag .. "Bypass"
    local ok, reason, rec, act = canUseAny(a.character, vehicle, actions, { part = part, op = spec.class, silent = a[bypass] == true })
    if reason == "ADMIN" then a[bypass] = true end
    if rec == nil and not ok then
        -- 動作碼沒登記（第三方 adapter 的 action 函式回錯）時 canUse 不查紀錄：綁定的車從嚴拒絕，沒綁定的車照原版
        local _, found = O.lookup(vehicle)
        if found ~= nil then return false, reason, found, act end
    end
    if rec == nil or not ok then return rec == nil, reason, rec, act end
    if isServer() and not a[flag] then
        if not takeIntent(O.principal(a.character), spec.class, vehicle, part) then
            if wait then return true, reason, rec, act end
            O.audit("WARN", "ACTOR_MISMATCH", { actor = O.principal(a.character), oid = rec.oid, owner = rec.ownerUser,
                reason = spec.class })
            return false, "ACTOR_MISMATCH", rec, act
        end
        a[flag] = true
    end
    return true, reason, rec, act
end

-- 每個突變 stage 都重新判定目前的目標與權限（中途撤權、轉讓、剛被綁定都要擋）；
-- 只有 intent 的消費記在 action 實例上（一個動作只消費一次，雙層包裝也一樣）。一旦拒絕就整個動作都拒絕。
-- spec.also 的車（例：拖吊的拖車）在主目標通過後逐台判定，規則相同；spec.carrier 的車載著的受保護紀錄
-- （拖車卸車時車不在世界上）各要 TOW，不要求 intent；spec.free(a) 成立的動作不看權限（坐在車上的人開自己座位的門），
-- 伺服器上照樣要 intent，沒有就照一般規則判。
-- early 的動作在 serverStart 判：intent 與動作走不同的網路通道、可能晚到，這時還沒改任何量，沒收到就留給下一個階段
function G.decide(spec, a, stage)
    if a._mvmAllow == false then return false end
    local wait = spec.early and stage == "serverStart"
    local allow, rec, reason, act = true, nil, nil, nil
    local vehicle = spec.vehicleOf(a)
    local part = spec.partOf and spec.partOf(a) or nil
    if vehicle ~= nil and O.state() ~= nil then
        if part ~= nil and part:getVehicle() ~= vehicle then
            allow, reason = false, "TARGET_MISMATCH"
        elseif a.vehicle ~= nil and a.vehicle ~= vehicle then
            allow, reason = false, "TARGET_MISMATCH" -- action 自帶的 vehicle 與實際目標不一致
        elseif spec.free and spec.free(a) and (not isServer() or a._mvmIntent
            or takeIntent(O.principal(a.character), spec.class, vehicle, part)) then
            a._mvmIntent = true
            local _
            _, rec = O.lookup(vehicle) -- 照樣帶紀錄：虛擬鑰匙的解鎖與開門免警報對車上的人一樣適用
        else
            allow, reason, rec, act = judge(spec, a, vehicle, part, MVM.requiredActions(spec, a), "_mvmIntent", wait)
            local guarded = rec ~= nil
            for i, extra in ipairs(spec.also or {}) do
                local other = allow and extra.vehicleOf(a) or nil
                if other ~= nil and other ~= vehicle then
                    local ok2, reason2, rec2 = judge(spec, a, other, nil, { extra.action }, "_mvmIntentAlso" .. i, wait)
                    guarded = guarded or rec2 ~= nil
                    if not ok2 then allow, reason, rec, act = false, reason2, rec2, extra.action end
                end
            end
            for _, r in ipairs(allow and spec.carrier and O.carriedBy(spec.carrier(a)) or {}) do
                guarded = true
                local ok3, reason3 = O.allowsRecord(a.character, r, "TOW", { op = spec.class })
                if not ok3 then allow, reason, rec, act = false, reason3, r, "TOW" end
            end
            -- 載著受保護紀錄的拖車，拖吊零件與載貨零件連車主也不能動（CG.cargoPart，CARRIER_PART），同樣在權限之後判。
            -- spec.check(a, guarded)：額外條件（距離、位置要在原 complete 之前擋：complete 回送被防火牆拒絕後仍會直接改車）
            local why = allow and part ~= nil and MVM.CommandGate.cargoPart(vehicle, part:getId()) and "CARRIER_PART" or nil
            why = why or (allow and spec.check and spec.check(a, guarded) or nil)
            if why then allow, reason = false, why end
        end
    end
    a._mvmRec, a._mvmReason, a._mvmAct = rec, reason, act
    if not allow then
        a._mvmAllow = false
        pushback(spec, a, vehicle, part)
        if spec.early and isServer() then
            if part then R.resync[part] = now() end
            for _, extra in ipairs(spec.also or {}) do
                local other = extra.partOf and extra.partOf(a)
                if other then R.resync[other] = now() end
            end
        end
        if not a._mvmNotified then
            a._mvmNotified = true
            enforce(a.character, spec.class, reason or "NOT_AUTHORIZED", rec and rec.oid, act)
        end
    end
    return allow
end

-- ------------------------------------------------------------------ wrapping ---
-- 特別處理：虛擬鑰匙三個 adapter（受保護的車：已授權的人，或坐在車上開、解鎖自己座位門的人）
local function virtualKey(a) return MVM.sandbox("VirtualKey", true) and a._mvmRec ~= nil end

-- 單機手把的原版整車上鎖會另外動到的後車廂（ISLockDoors.lua:58-65；Java 找 TrunkDoor、沒有就 DoorRear）。
-- 伺服器與鍵鼠不動後車廂；那個零件同時是座位門（例：有些車的後座門叫 DoorRear）時是原版座位門迴圈改的，不算
local function joypadTrunk(a)
    local v, chr = a.vehicle, a.character
    if v == nil or a._mvmRec == nil or isServer() or JoypadState == nil or not JoypadState.players[chr:getPlayerNum() + 1] then return nil end
    local trunk = v:getPartById("TrunkDoor") or v:getPartById("DoorRear")
    if trunk == nil then return nil end
    for seat = 0, v:getMaxPassengers() - 1 do
        if v:getPassengerDoor(seat) == trunk then return nil end
    end
    return v
end

-- 跑 f（發動 v）。外層剛以越權放行、記過 ADMIN_BYPASS 時（按 N 的 adapter、重包後的外層），裡面的 G.mayStart 照判、照記拒絕，
-- 只是不替這台車再寫一筆越權
local function startCar(v, reason, f, ...)
    if reason ~= "ADMIN" then return f(...) end
    local outer = R.starting
    R.starting = v
    local ok, r, trace = pcall(f, ...)
    R.starting = outer
    if not ok then error(r, trace or 0) end -- Kahlua 的第二個參數是 stack trace（BaseLib.java:248-260）
    return r
end

-- 從加油機加油（加進車的油箱、灌 W900 的油罐）：多人時加油機只由伺服器扣（ClientGuards 的 watchLong）。原版的 complete 只加油箱，
-- serverStop（取消）照進度把兩邊寫成開始時算好的量（ISRefuelFromGasPump.lua:61-67、82-96）。開始時算的只當「預計搬多少」，
-- 兩邊都從現在的量加減：做到一半別人也用了同一台加油機或同一個罐，就只搬還搬得動的那些。
-- 1e-6：小數算出來差一點點，取整就會差 1。
-- 一個動作只結算一次（W900 繼承原版、後載 MOD 包住再重包，都會經過兩層）；零件不見了交給原版
local function settles(a)
    if not isServer() or a._mvmPumped or a.part == nil then return false end
    a._mvmPumped = true
    return true
end

-- 進度 p 時：加油機與油箱現在的量、搬得動幾個加油機單位、每單位幾公升
local function movable(a, p)
    local used = a.pumpStart - a.pumpTarget
    local left, tank = a.fuelStation:getPipedFuelAmount(), a.part:getContainerContentAmount()
    if used <= 0 then return left, tank, 0, 0 end
    local per = (a.tankTarget - a.tankStart) / used
    return left, tank, math.max(0, math.min(used * p, left, (a.part:getContainerCapacity() - tank) / per)), per
end

local FROM_PUMP = {
    complete = function(a, orig)
        if not settles(a) then return orig(a) end
        local left, tank, units, per = movable(a, 1)
        local plan = a.tankTarget
        a.tankTarget = tank + units * per
        a.pumpTarget = a.pumpStart -- 還沒扣：裡層的 MOD（例：MinidoracatFixesFor42）在這一步拒絕時會把「扣掉的」加回去
        local r = orig(a)
        if not r or a.tankTarget ~= plan then R.resync[a.part] = now() end -- 玩家端停下前還會寫一次預計的量
        if r and units > 0 then a.fuelStation:setPipedFuelAmount(math.ceil(left - units - 1e-6)) end
        return r
    end,
    -- 原函式自己照進度寫兩邊：起點換成現在的量、終點換成搬得動的量，進度固定成「做完」（引擎每次都照當下時間重算，前後會不一樣）。
    -- 裡層的 MOD 拒絕時也最多加回到現在的量。搬不動就不呼叫原函式，只把油箱推回：否則起點變成 0，裡層的 MOD 會當成加油機本來就沒油
    serverStop = function(a, orig)
        if not settles(a) then return orig(a) end
        local net = a.netAction
        local left, tank, units, per = movable(a, math.min(1, net:getProgress()))
        if units <= 0 then a.vehicle:transmitPartModData(a.part); return end
        a.pumpStart, a.pumpTarget = left, left - units - 1e-6
        a.tankStart, a.tankTarget = tank, tank + units * per + 1e-6
        a.netAction = { getProgress = function() return 1 end }
        orig(a)
        a.netAction = net
    end,
}

local SPECIAL = {
    ISStartVehicleEngine = { complete = function(a, orig)
        local v = a.character:getVehicle()
        if virtualKey(a) and v and v:isDriver(a.character) then
            startCar(v, a._mvmReason, v.tryStartEngine, v, true) -- ACL DRIVE 取代實體鑰匙（BaseVehicle.java:7611-7637）
            return true
        end
        return startCar(v, a._mvmReason, orig, a)
    end },
    ISUnlockVehicleDoor = {
        -- 單機的解鎖在 start（ISUnlockVehicleDoor.lua:26-35，沒鑰匙就 forceStop、complete 不跑）；多人伺服器不呼叫 start。
        -- 虛擬鑰匙先解開，原版的 toggleLockedDoor 看到沒鎖就照常往下走
        start = function(a, orig)
            local door = a.part and a.part:getDoor()
            if virtualKey(a) and door then door:setLocked(false) end
            return orig(a)
        end,
        complete = function(a, orig)
            local door = a.part and a.part:getDoor()
            if virtualKey(a) and door then
                door:setLocked(false) -- 權威解鎖，不經 canUnlockDoor 的鑰匙檢查
                a.part:getVehicle():transmitPartDoor(a.part)
                return true
            end
            return orig(a)
        end },
    ISOpenVehicleDoor = { complete = function(a, orig)
        if virtualKey(a) and a.part then a.part:getVehicle():setPreviouslyEntered(true) end -- 授權者開門不觸發警報
        return orig(a)
    end },
    -- 單機手把整車上鎖連後車廂一起改：後車廂要載貨權限，沒有就改回原狀
    ISLockDoors = { complete = function(a, orig)
        local v = joypadTrunk(a)
        local before = v ~= nil and v:isTrunkLocked()
        local r = orig(a)
        if v ~= nil and v:isTrunkLocked() ~= before and not O.canUse(a.character, v, "CARGO", { query = true }) then
            v:setTrunkLocked(before)
        end
        return r
    end },
    ISRefuelFromGasPump = FROM_PUMP,
    ISRefuelW900CisternFromGasPump = FROM_PUMP,
}

-- complete 放行：通知停車保全這台車（與 also 的車）是授權改的，不當成被破壞而復原。目標在原函式之前取（原函式可能把車移出世界）。
-- 多人伺服器：原函式前後比對（P.snap／settle），只把改到的零件寫進基準，其他零件待補回的損傷照樣補回。
-- 單機照舊整台 touch：perform 在 complete 之前（IsoGameCharacter.java:9185-9188），在 perform 改車的動作比對不到
local function parkedBefore(spec, a)
    local P = MVM.Parked
    if P == nil then return nil end
    local main, list = spec.vehicleOf(a), {}
    local function add(v)
        if v == nil then return end
        for _, x in ipairs(list) do if x == v then return end end -- also 可能是同一台：比對兩次會把差值算兩次
        list[#list + 1] = v
    end
    add(main)
    for _, extra in ipairs(spec.also or {}) do add(extra.vehicleOf(a)) end
    if not isServer() then return list end
    local part = spec.partOf and spec.partOf(a) or nil
    local snaps = {}
    for _, v in ipairs(list) do snaps[#snaps + 1] = P.snap(v, v == main and part and part:getId() or nil) end
    return snaps
end

local function parkedAfter(list)
    for _, x in ipairs(list or {}) do
        if isServer() then MVM.Parked.settle(x) else MVM.Parked.touch(x) end
    end
end

-- 單機拒絕後自己停下這一串（多人由伺服器回拒絕、客戶端 forceStop，LuaTimedActionNew.java:99-100）。
-- complete 在 perform 之後才呼叫、引擎不看回傳值（IsoGameCharacter.java:9185-9188），那時下一個動作已經開始；
-- 佇列空時不清：clear 會對被拒的動作多呼叫一次 stop（IsoGameCharacter.java:5468-5477）。
-- 多人的 early 動作在結尾之前就被拒：伺服器讓它馬上到期，下一個 tick 的 complete 回拒絕，不必等它做完（NetTimedAction.java:178-180）
local function halt(spec, a, stage)
    if isServer() then
        if spec.early and (stage == "serverStart" or stage == "update") then a.netAction:forceComplete() end
        return
    end
    if stage ~= "complete" then
        if a.action then a:forceStop() end -- 同原版解鎖失敗：stop 會清佇列
        return
    end
    local q = ISTimedActionQueue and ISTimedActionQueue.queues and ISTimedActionQueue.queues[a.character]
    if q and q.queue[1] ~= nil then ISTimedActionQueue.clear(a.character) end
end

local function makeWrapper(spec, stage, orig)
    local special = SPECIAL[spec.class] and SPECIAL[spec.class][stage]
    return function(a, ...)
        if not G.decide(spec, a, stage) then
            halt(spec, a, stage)
            if stage == "complete" then return false end
            return
        end
        if spec.onAllow then spec.onAllow(a) end
        -- 只有最外層比對：本 MOD 的包裝被別的 MOD 包住後重包（G.install），同一個動作會經過兩層，內層再比對會把差值算兩次
        local parked = stage == "complete" and not a._mvmParked and parkedBefore(spec, a) or nil
        if parked then a._mvmParked = true end
        local r
        if special then r = special(a, orig) else r = orig(a, ...) end
        if parked then
            a._mvmParked = nil
            parkedAfter(parked)
        end
        return r
    end
end

local function wrapUpdate(spec, orig)
    return function(a, ...)
        -- update 在 client 也會跑（本機預覽）；權威端每次都重驗，撤權後停止扣油／加油（單機連動作一起停）
        if isClient() or G.decide(spec, a, "update") then return orig(a, ...) end
        halt(spec, a, "update")
    end
end

-- 冪等：目前方法若已是本 MOD 的 wrapper 就不動；被後載 MOD 換掉就重包並稽核
function G.install(reason)
    for _, spec in ipairs(MVM.ADAPTERS) do
        local cls = _G[spec.class]
        if type(cls) == "table" then
            if spec.early and cls.serverStart == nil then cls.serverStart = function() end end -- 沒有就補空的：開始時才判得到
            for _, stage in ipairs(spec.stages) do
                local cur = cls[stage]
                -- 繼承來的函式可能是父類別那一列的包裝：照樣包自己的一層（W900 的加油機灌油罐繼承原版 ISRefuelFromGasPump）
                if type(cur) == "function" and R.marks[cur] ~= spec.class then
                    local w = stage == "update" and wrapUpdate(spec, cur) or makeWrapper(spec, stage, cur)
                    R.marks[w] = spec.class
                    cls[stage] = w
                    local key = spec.class .. "." .. stage
                    if R.wrapped[key] then
                        R.rewraps = R.rewraps + 1
                        O.audit("WARN", "ADAPTER_REWRAPPED", { reason = key })
                    end
                    R.wrapped[key] = true
                end
            end
        end
    end
    G.wrapStart()
    G.wrapAutoDrive()
    G.wrapSummon()
    G.wrapFarMove()
    G.hookRV()
    if reason ~= "recheck" then MVM.log("action guards installed (" .. tostring(reason) .. ")") end
end

-- ------------------------------------------------------------------ 發動 ---
-- 放行的駕駛可以當成有鑰匙：受保護的車、虛擬鑰匙開著；管理員越權不算
local function keyless(reason, rec) return rec ~= nil and reason ~= "ADMIN" and MVM.sandbox("VirtualKey", true) end

-- 按前進鍵發動不經過 timed action（CarController.java:329-345 送 vehicle.startEngine，VehicleCommands.lua:10-26 呼叫
-- tryStartEngine），指令也沒有參數可以讓指令防火牆消掉，所以在方法表判定（方法表同 O.installRemoveHook）；別的 MOD 直接發動
-- 也經過這裡。沒有駕駛（自動駕駛召喚、推進器、拖車發電機）、沒綁定、帳本還沒載入都照原版；判定出錯會往外丟，引擎不會發動。
-- 按一次只記一筆：外層記過越權就 silent（startCar）；已經在發動時再叫一次（別的 MOD 先發動、原版接著再叫）只問，
-- 引擎正常時那一次沒有作用（BaseVehicle.java:7595-7596）。第三個回傳值：可以當成有鑰匙
function G.mayStart(v)
    local driver = v:getDriver()
    if driver == nil then return true end
    local ok, reason, rec = O.canUse(driver, v, "DRIVE", { op = "tryStartEngine", silent = R.starting == v, query = v:isEngineStarted() })
    if ok or rec == nil then return true, reason, keyless(reason, rec) end
    enforce(driver, "tryStartEngine", reason, rec.oid, "DRIVE", v)
    return false
end

function G.wrapStart()
    local methods = __classmetatables and BaseVehicle and BaseVehicle.class and __classmetatables[BaseVehicle.class]
    methods = methods and methods.__index
    local cur = methods and methods.tryStartEngine
    if cur == nil then
        if not R.noStart then MVM.log("engine start guard NOT installed: BaseVehicle method table not found") end
        R.noStart = true
        return
    end
    if R.marks[cur] then return end
    local w = function(vehicle, ...)
        local ok, reason, virtual = MVM.Guards.mayStart(vehicle)
        if not ok then return end
        if virtual then
            if not isServer() then G.keylessStart(vehicle:getDriver()) end -- 這一幀剛按過 W：先補那一次，下面這次引擎已在發動、不再扣電
            return startCar(vehicle, reason, cur, vehicle, true)
        end
        return startCar(vehicle, reason, cur, vehicle, ...)
    end
    R.marks[w] = true
    if R.wrapped.tryStartEngine then O.audit("WARN", "ADAPTER_REWRAPPED", { reason = "tryStartEngine" }) end
    R.wrapped.tryStartEngine = true
    methods.tryStartEngine = w
end

-- 單人按前進鍵（含手把扳機）由車輛控制器在 Java 直接發動（CarController.java:329-345），不經過上面的包裝。沒有鑰匙時它扣完 12V、
-- 停在熄火，只在駕駛頭上放缺鑰匙圖示（BaseVehicle.java:7609、7622；單人只有這兩處會放）。看到圖示剛出現、虛擬鑰匙成立，就補上
-- 有鑰匙時原版接著做的那一步：引擎好的 engineDoStarting（不再扣電），壞的走原版的失敗聲。不改車上會存檔的狀態。
-- 圖示要在同一幀看到：控制器一試完，下一步就是問每個輪胎能不能開（G.wrapTire），排在計時動作（按 N）與收音機台詞前面
-- （IsoPlayer.java:4326-4340、2070-2076；IsoGameCharacter.java:9207-9209、9303），不會多扣一次電，圖示也還沒被台詞蓋掉。
-- 輪胎那一步沒跑到的由計時動作那一步看（G.keylessWatch）。OnTick 再看一次當後備：在畫面之前（IngameState.java:1554），圖示不會閃出來
local NO_KEY = " [img=media/ui/CarKey_none.png]"
local shown = {}
function G.keylessStart(p)
    local was = shown[p]
    shown[p] = p:getSayLine() == NO_KEY or nil
    if not shown[p] then return end
    local v = p:getVehicle()
    if v == nil or not v:isDriver(p) or v:isEngineRunning() or v:isEngineStarted() then return end
    local ok, reason, rec = O.canUse(p, v, "DRIVE", { query = true })
    if not ok or not keyless(reason, rec) then return end
    p:SayDebug("")
    shown[p] = nil
    if was then return end -- 還沒消失的舊圖示（剛從別台車過來）：不是這次按的，只清掉，下次按才看得出來
    if v:getEngineCondition() > 0 and v:getEngineQuality() > 0 then v:engineDoStarting() else v:tryStartEngine(true) end
end
-- 看的時候出錯不能連累車子能不能開、玩家正在做的動作、分割畫面的其他人；同一種錯只記一次
local lastErr
local function safeStart(p)
    local ok, err = pcall(G.keylessStart, p)
    if ok or err == lastErr then return end
    lastErr = err
    MVM.log("keyless start check failed: " .. tostring(err))
end
-- 遊戲問輪胎、問動作有沒有效時順便看：上一幀就在的圖示不再查一次權限
local function look(p) if not shown[p] then safeStart(p) end end

-- 原版與第三方車的輪胎都用這個檢查（template_tire.txt:105）。Java 第一次用到時就把函式記住（LuaManager.java:1491-1527），之後再包
-- 沒有作用，所以載入這個檔就包：讀檔時人在車上的話，OnEnterVehicle 比 OnGameStart 早（IngameState.java:761-765），別的 MOD 可能
-- 在那裡就問這台車能不能開。OnGameStart 再看一次：後載入的 MOD 整個換掉時補上
function G.wrapTire()
    local check = Vehicles and Vehicles.CheckOperate
    local cur = check and check.Tire
    if cur == nil or R.marks[cur] then return end
    local w = function(vehicle, part)
        local p = vehicle:getDriver()
        if p then look(p) end
        return cur(vehicle, part)
    end
    R.marks[w] = true
    check.Tire = w
end

-- 舉著槍、裝填中、正在上下車時不問輪胎（IsoPlayer.java:2322-2329、4327-4341）；有的第三方車輪胎沒有這個檢查，前面有零件先說不能開也
-- 不再往下問（BaseVehicle.java:7724-7734）。這些改在計時動作那一步看：排在試發動後面、收音機台詞前面，每幀問排在第一個的動作
-- 還有沒有效，動作被取消時也會叫到它（IsoGameCharacter.java:9192-9225、5484-5495）。玩家正在做的動作就在它身上多看一眼，回答照舊；
-- 沒有動作才放一個只看一眼的：被問到就把自己拿掉、永遠不開始，不進原版的動作佇列
local Look = ISBaseTimedAction:derive("MinidoracatVehicleManager_KeylessLook")
function Look:isValid()
    look(self.character)
    self.character:getCharacterActions():removeElement(self.action)
    return true -- 回 false 遊戲會順手把進度條歸零
end
function Look:waitToStart() return true end
function Look:interruptWaitToStart() look(self.character) end
local looks, gas = {}, {}
local function lookIn(action, p)
    if action.MVM_keylessLook then return end
    action.MVM_keylessLook = true
    for _, name in ipairs({ "isValid", "interruptWaitToStart", "stop" }) do
        local orig = action[name]
        action[name] = orig and function(...)
            look(p)
            return orig(...)
        end
    end
end

-- 這一幀才開始的動作（按 X 拉槍機、按 E 下車；IsoPlayer.java:2331-2333）排在下面放好之後、試發動之前，會把放的那個清掉
-- （IsoGameCharacter.java:5471-5477），所以駕駛的動作一開始就先包好
local begin = ISBaseTimedAction.begin
function G.keylessBegin(action, ...)
    local p = action.character
    local v = p:getVehicle()
    if v and v:isDriver(p) then lookIn(action, p) end
    return begin(action, ...)
end

-- 每個本機玩家更新的開頭（IsoPlayer.java:2286），排在試發動前面。控制器用的是上一幀讀到的按鍵，所以上一幀踩著也算；定速巡航沒踩油門
-- 也會試，按著定速鍵可能就在試發動那一步才打開（CarController.java:206、428-463）；舉著槍，或熄火滑行超過 5 km/h 又有零件說不能開時，
-- 控制器停在之前讀到的（慢下來才歸零，CarController.java:350-355）。鍵盤只歸沒被拖著的第一位玩家（BaseVehicle.java:4681-4684）。
-- 睡著、不能動的時候控制器不跑、記著睡前讀到的按鍵（IsoPlayer.java:2319-2321），所以也不更新。這裡只決定要不要看，會不會發動只認圖示
function G.keylessWatch(p)
    local v = p:getVehicle()
    if v == nil or not v:isDriver(p) then gas[p] = nil return end
    if p:isAsleep() or p:getIgnoreMovement() then return end
    local pad, last = p:getJoypadBind(), gas[p]
    local now = v:isKeyboardControlled() and (isKeyDown("Forward") or isKeyDown("CruiseControl"))
        or pad ~= -1 and isJoypadRTPressed(pad) or v:isRegulator() or last and (p:isAiming() or v:getCurrentSpeedKmHour() > 5)
    gas[p] = now
    if v:isEngineRunning() or v:isEngineStarted() then return end
    local actions = p:getCharacterActions()
    if actions:isEmpty() then
        if not (now or last) then return end
        local a = looks[p]
        if a == nil then
            a = Look:new(p)
            a.stopOnWalk, a.stopOnRun, a.stopOnAim = false, false, false
            a:create()
            looks[p] = a
        end
        actions:push(a.action)
        return
    end
    local first = actions:get(0)
    if instanceof(first, "LuaTimedActionNew") then lookIn(first:getTable(), p) end
end

-- ------------------------------------------------------------------ AutoDrive ---
-- AutoDrive 把原版面板的裝置槽動作改派成 Device 命令，最後都到 applyDeviceChange（Phase 0 gate 25）。
-- actor 已是連線身分，不需 intent。安裝＝REPAIR、卸除＝SALVAGE。
function G.wrapAutoDrive()
    if type(MDAD) ~= "table" or type(MDAD.applyDeviceChange) ~= "function" or R.marks[MDAD.applyDeviceChange] then return end
    local orig = MDAD.applyDeviceChange
    local w = function(player, vehicle, kind, install, itemId)
        if vehicle ~= nil and O.state() ~= nil and type(MDAD.getDevicePart) == "function" then
            local part = MDAD.getDevicePart(vehicle, kind)
            local ok, reason, rec = O.canUse(player, vehicle, install == true and "REPAIR" or "SALVAGE",
                { part = part, op = install == true and "install" or "uninstall", mod = "MinidoracatAutoDrive" })
            if rec ~= nil and not ok then
                if part then vehicle:transmitPartItem(part) end
                enforce(player, "MDADDevice", reason, rec.oid, install == true and "REPAIR" or "SALVAGE")
                return false, MDAD.FAIL_GENERIC or "UI_MinidoracatAutoDrive_InstallFailed"
            end
        end
        local P = MVM.Parked
        local s = P and vehicle and P.snap(vehicle, nil) or nil
        local r1, r2 = orig(player, vehicle, kind, install, itemId)
        if s then P.settle(s) end -- 授權換裝置：只把改到的零件寫進停車保全基準
        return r1, r2
    end
    R.marks[w] = true
    if R.wrapped["MDAD.applyDeviceChange"] then O.audit("WARN", "ADAPTER_REWRAPPED", { reason = "MDAD.applyDeviceChange" }) end
    R.wrapped["MDAD.applyDeviceChange"] = true
    MDAD.applyDeviceChange = w
end

-- 召喚（車上沒人、AutoDrive 代開：到召喚者這裡、到指定地點、直線前進／後退）：呼叫端是其他 MOD 的伺服器 Lua，
-- player 是發出召喚的玩家。要 DRIVE；沒紀錄的車照 AutoDrive，缺 player／vehicle 交給 AutoDrive 拒絕。
-- 回 false 時第二個值是翻譯鍵，由呼叫端顯示。放行後記下召喚者，watchdog 在召喚途中重驗（summonCheck）
local function summonKey(player, reason)
    if reason ~= "NOT_AUTHORIZED" then return "IGUI_MVM_Reason_" .. tostring(reason) end
    return O.isAdmin(player) and "IGUI_MVM_ProtectedAdmin" or "IGUI_MVM_Protected"
end

function G.wrapSummon()
    local api = MinidoracatAutoDriveAPI
    if type(api) ~= "table" or type(api.startSummon) ~= "function" or R.marks[api.startSummon] then return end
    local orig = api.startSummon
    local w = function(player, vehicle, opts)
        if player == nil or vehicle == nil then return orig(player, vehicle, opts) end
        local ok, reason = O.canUse(player, vehicle, "DRIVE", { op = "summon", mod = "MinidoracatAutoDrive" })
        if not ok then return false, summonKey(player, reason) end
        local r1, r2 = orig(player, vehicle, opts)
        if r1 == true then R.summons[player] = vehicle:getId() end
        return r1, r2
    end
    R.marks[w] = true
    if R.wrapped["startSummon"] then O.audit("WARN", "ADAPTER_REWRAPPED", { reason = "MinidoracatAutoDriveAPI.startSummon" }) end
    R.wrapped["startSummon"] = true
    api.startSummon = w
end

-- Trucksmith（Workshop 3812497744）的遠距搬運：站在車旁 8 m 內搬車上容器（客戶端指令 TrucksmithFar）。伺服器開工與到時執行
-- 都先呼叫 Trucksmith.FarMove.resolve 找車與容器（2.7.4 shared/Trucksmith_FarMove.lua:273-293，呼叫點 :447、:474 執行當下查表），
-- 包住它，套用原版搬物品對車上容器的檢查：容器所在格是別人的安全屋就拒絕（同原版
-- TransactionManager.java:109-113，ItemContainer.getSquare 對車上容器回車的格子）；受保護的車要該容器的動作碼
-- （MVM.containerAction，同玩家端物品欄）。車與零件從實際被搬的容器（r.box）反查，認不得就拒絕。
-- 不走指令防火牆：到時執行那一步在 Trucksmith 自己的 OnTick，不經客戶端指令。回 nil＋原因時 Trucksmith 自己回覆搬運失敗
function G.wrapFarMove()
    local F = type(Trucksmith) == "table" and Trucksmith.FarMove or nil
    if type(F) ~= "table" or type(F.resolve) ~= "function" or R.marks[F.resolve] then return end
    local orig = F.resolve
    local w = function(player, a)
        local r, why = orig(player, a)
        if not r then return r, why end
        local box = type(r) == "table" and r.box or nil
        local part = instanceof(box, "ItemContainer") and box:getVehiclePart() or nil
        local v = part and part:getVehicle() or nil
        local act = v and MVM.containerAction(part) or nil
        if act == nil then return nil, "unknown container (vehicle manager)" end
        -- 車的 getZ() 有時是公尺，getSquare 可能查不到格子；安全屋只比 x、y（SafeHouse.java:144-155），改查車目前 x、y 的地面格，仍查不到就不給搬
        local sq = box:getSquare() or getCell():getGridSquare(math.floor(v:getX()), math.floor(v:getY()), 0)
        if not sq or not SafeHouse.isSafehouseAllowLoot(sq, player) then return nil, "safehouse (vehicle manager)" end
        local ok, reason, rec = O.canUse(player, v, act, { op = "TrucksmithFar", mod = "Trucksmith" })
        if rec ~= nil and not ok then
            enforce(player, "TrucksmithFar", reason, rec.oid, act)
            return nil, "not authorized (vehicle manager)"
        end
        return r, why
    end
    R.marks[w] = true
    if R.wrapped["FarMove.resolve"] then O.audit("WARN", "ADAPTER_REWRAPPED", { reason = "Trucksmith.FarMove.resolve" }) end
    R.wrapped["FarMove.resolve"] = true
    F.resolve = w
end

-- 室內巡查只在伺服器的 AntiCheatSpeed 是 3（只記錄）或 4（關閉）時請人出去：Project RV Interior 的進出是瞬間移動，設成封鎖或
-- 踢出（預設）時被請出的人會被引擎的反作弊處置（ServerOptions.java:197、AntiCheat.java:129-141）。讀不到設定也不請
local function rvExitSafe()
    local v = tonumber(getServerOptions():getOption("AntiCheatSpeed"))
    return v == 3 or v == 4
end

-- Project RV Interior（Workshop 3543229299）的車內房間，要 CARGO。
-- 單人進房間不經伺服器指令（client/RVClientSP.lua:118-141）：掛它的 preEnter（shared/RVHooks.lua:14-29），規則同多人的
-- CG.RULES.RVServer.enterRV，回 false＝取消。回呼出錯時它照常讓人進去（RVHooks.lua:47-49）：不會把單人玩家鎖在自己車外。
-- 多人伺服器掛 postEnter（server/RVServerMP_V3.lua:147，這時已過進入規則、ctx.vehicle 是伺服器找到的車）：記下綁定車的房間
-- 給室內巡查（roomCheck）用，並記房客帳給刪車用（O.noteStay）。preEnter 之後還可能被別的回呼取消，所以不在那裡記。
-- 另掛 preExit（:245，清 ActualRoom 之前、人還在房裡）看一次房客帳。回呼不回傳值：回 false 會取消進出房，或讓上游跳過收尾
function G.hookRV()
    if type(RVHooks) ~= "table" or type(RVHooks.register) ~= "function" then return end
    if isServer() then
        if R.wrapped["RVHooks.postEnter"] then return end
        R.wrapped["RVHooks.postEnter"] = true
        RVHooks.register("postEnter", function(ctx)
            O.noteRoom(ctx.vehicle, ctx.room, ctx.player)
            O.seeStay(ctx.player) -- 伺服器剛看到他在車旁才准進房：上一次的帳先結（換過 key 的舊項目才記得到離開）
            O.noteStay(ctx.player, ctx.vehicle, ctx.room)
        end)
        -- 一個巡查週期內就離開的人也算到過房內，之後才記得到離開
        RVHooks.register("preExit", function(ctx) O.seeStay(ctx.player) end)
        if not rvExitSafe() then MVM.log("room patrol off: AntiCheatSpeed is not 3 or 4 (it would kick or ban players moved out of a room)") end
        return
    end
    if R.wrapped["RVHooks.preEnter"] then return end
    R.wrapped["RVHooks.preEnter"] = true
    RVHooks.register("preEnter", function(ctx)
        local ok, reason, rec = O.canUse(ctx.player, ctx.vehicle, "CARGO", { op = "RVHooks.preEnter", mod = "PROJECTRVInterior42" })
        if rec == nil or ok then return end
        enforce(ctx.player, "RVHooks.preEnter", reason, rec.oid, "CARGO")
        return false
    end)
end

-- dedicated：所有 MOD 的 server Lua 載完後才有 OnServerStarted；SP：進遊戲才載入 server Lua
if Events.OnServerStarted then Events.OnServerStarted.Add(function() G.install("OnServerStarted") end) end
Events.OnGameStart.Add(function()
    if isServer() then return end
    G.install("OnGameStart")
    G.wrapTire()
end)
Events.EveryOneMinute.Add(function() G.install("recheck") end)

-- ------------------------------------------------------------------ watchdog ---
-- 每位在線玩家各自到期（不用全域 tick 取模，Phase 0 gate 11），每 tick 最多查 WATCHDOG_BATCH 人。
-- 到期表以 IsoPlayer 物件為鍵：每次只走訪引擎的在線清單，principal 只替到期且在車上、站在記了房間範圍裡，或房客帳不是空的時候解
-- （舊做法每 0.1 秒對全部在線玩家各解一次）。佔座檢查不查沒有身分的玩家；室內巡查（roomCheck）照查，只跳過分割畫面的
-- 連線。召喚者另外每秒重驗（summonCheck）

-- 召喚途中召喚者沒有 DRIVE 了（收回分享、租用鎖定、轉讓、陣營暫停、途中被別人綁定）：停掉召喚，同上車要 DRIVE。
-- 每秒走一次放行過的召喚者（不經 S.players：SP 那份只有第 0 位，分割畫面其他位置也召喚得了）
local function summonCheck(player)
    local vid = R.summons[player]
    local api = MinidoracatAutoDriveAPI
    local v = vid and getVehicleById(vid)
    local info = v and type(api) == "table" and type(api.summonInfo) == "function" and api.summonInfo(v)
    if not info or info.by ~= player:getUsername() then R.summons[player] = nil; return end -- 已結束或換人召喚（只對 session，不是授權）
    local ok, reason, rec = O.canUse(player, v, "DRIVE", { silent = true })
    if ok then return end
    R.summons[player] = nil -- 先清：停止時的 onEnd 可能當場替同一人開新的召喚（wrapSummon 記下新的那台）
    if type(api.stopSummon) ~= "function" or api.stopSummon(v, "AUTH") ~= true then
        if R.summons[player] == nil then R.summons[player] = vid end -- 沒停成：下一秒再試
        return
    end
    enforce(player, "SUMMON", reason, rec and rec.oid, "DRIVE")
    O.audit("WARN", "SUMMON_STOPPED", { actor = O.principal(player), oid = rec and rec.oid, owner = rec and rec.ownerUser, reason = reason })
end

-- 室內巡查（多人伺服器、裝了 Project RV Interior 才有）：人站在某筆綁定紀錄記的房間範圍裡（O.roomClaims），對記了這間房的
-- 紀錄都沒有 CARGO 就請出去——收回分享、轉讓、租用鎖定之後還在房間裡的人。請出＝替他送上游自己的離開指令
-- （server/RVServerMP_V3.lua:393-401；伺服器上四參數的 sendClientCommand 直接觸發 OnClientCommand），實際移動由他的遊戲執行：
-- 回到車的位置，從座位進去的人回原座位。沒有進入紀錄的人，上游要在某間已分配房間的範圍內才補得到紀錄（:345-372），
-- 補不到就請不動。固定請出，不看沙盒 WatchdogAction（那個選項只管坐在車上的人）；沒有身分的人照查。
-- 睡著的人等醒來再請（上游的離開不叫醒人，直接改座標）；反作弊會處置時不請（rvExitSafe）。
-- 分割畫面的連線整條不查（第 1 位也不查）：上游的離開移動的是那台遊戲當下的 getPlayer()（client/RVClientMP_V3.lua:205-211），
-- 不一定是被請的那位。同一連線的玩家 OnlineID 連號：slot*4＋序號（ConnectCoopPacket.java:125）
local function roomCheck(player, t)
    if not R.wrapped["RVHooks.postEnter"] or player:getPlayerNum() ~= 0 or player:isDead() or player:isAsleep()
        or MVM.recent(t, R.rvAt[player], RV_GRACE_MS) then return end
    local recs = O.roomClaims(player:getX(), player:getY())
    if recs == nil or not rvExitSafe() then return end
    local id = player:getOnlineID()
    for k = 1, 3 do if getPlayerByOnlineID(id + k) ~= nil then return end end
    local reason
    for _, rec in ipairs(recs) do
        local ok, why = O.allowsRecord(player, rec, "CARGO", { silent = true })
        if ok then return end
        reason = reason or why
    end
    R.rvAt[player] = t
    O.deny(O.principal(player), "ROOM", recs[1].oid, "DENY_ROOM")
    enforce(player, "ROOM", reason, recs[1].oid, "CARGO")
    sendClientCommand(player, "RVServer", "exitRV", {})
end

local function occupantCheck(player, t)
    O.seeStay(player)
    local v = player:getVehicle()
    if v == nil then return roomCheck(player, t) end
    if isServer() and player:getPlayerNum() ~= 0 then return end
    local seat = v:getSeat(player)
    local ok, reason, rec = O.canUse(player, v, seat == 0 and "DRIVE" or "PASSENGER", { silent = true })
    if rec ~= nil and not ok then
        local actor = O.principal(player) or "?"
        O.deny(actor, "OCCUPANCY", rec.oid, "DENY_OCCUPANCY")
        enforce(player, "OCCUPANCY", reason, rec.oid, seat == 0 and "DRIVE" or "PASSENGER", v)
        if MVM.sandbox("WatchdogAction", 1) >= 2 then
            -- 原版 permanentlyRemove 的順序：先 S2C 讓 client 下車，再 server exit（Phase 0 gate 9）
            player:sendObjectChange(IsoObjectChange.EXIT_VEHICLE)
            v:exit(player)
            O.audit("WARN", "EJECT_REQUEST", { actor = actor, oid = rec.oid, owner = rec.ownerUser })
        end
        return
    end
    -- 拖掛對帳：駕駛拖著受保護車卻沒有 TOW → 解除（事後處置，同原版 detachTrailer），並通知被拖車的車主是誰坐上了牽引車
    -- （車主自己被擋〔租用鎖定〕不通知）。解開後就不再拖著，同一次拖掛只會通知一次
    local towed = seat == 0 and v:getVehicleTowing() or nil
    if towed ~= nil then
        local tok, treason, trec = O.canUse(player, towed, "TOW", { silent = true })
        if trec ~= nil and not tok then
            local who = O.principal(player) or "?"
            v:breakConstraint(true, false)
            O.audit("WARN", "DENY", { actor = who, role = "TOW", oid = trec.oid, owner = trec.ownerUser,
                reason = "TOW_DETACHED" })
            enforce(player, "TOW", treason or "NOT_AUTHORIZED", trec.oid, "TOW", towed)
            if trec.ownerUser and trec.ownerUser ~= who then
                S.notify(trec.ownerUser, { key = "IGUI_MVM_Notice_TowDetached", oid = trec.oid, who = who, bad = true })
            end
        end
    end
end

function G.watchdog()
    -- 載入判定在開服事件就做了（O.onStart）；這裡只看結果
    if O.state() == nil then return end
    local t = now()
    if MVM.recent(t, R.lastRun, WATCHDOG_MS) then return end
    resync(t)
    -- RECOVERY_REQUIRED 時帳本不可寫，但仍以記憶體帳本唯讀執法（lookup 的唯讀分支）
    O.ready()
    R.lastRun = t
    local interval = MVM.sandbox("WatchdogIntervalSeconds", 1) * 1000
    local list = S.players()
    local checked = 0
    for i = 0, list:size() - 1 do
        local player = list:get(i)
        R.seen[player] = t
        local due = R.due[player]
        if due == nil or due > t + interval then due = t; R.due[player] = t end -- 比一個週期還遠：時鐘往回跳過，重排
        if due <= t and checked < WATCHDOG_BATCH then
            checked = checked + 1
            R.due[player] = t + interval
            occupantCheck(player, t)
        end
    end
    -- 每秒：召喚者重驗；離線玩家的到期紀錄清掉（留著只佔記憶體，不影響誰被查）
    if MVM.recent(t, R.lastPrune, 1000) then return end
    R.lastPrune = t
    local summoners = {}
    for player in pairs(R.summons) do summoners[#summoners + 1] = player end
    for _, player in ipairs(summoners) do
        local vid = R.summons[player]
        local ok, err = pcall(summonCheck, player)
        if not ok then -- 其他 MOD 的函式出錯：不卡住巡查，紀錄留著下一秒再試，同一台只記一次 log
            if R.summons[player] == nil then R.summons[player] = vid end
            if not R.summonErrs[vid] then
                R.summonErrs[vid] = true
                MVM.log("summon recheck failed vid=" .. tostring(vid) .. ": " .. tostring(err))
            end
        end
    end
    local gone = nil
    for player, at in pairs(R.seen) do
        if at ~= t then gone = gone or {}; gone[#gone + 1] = player end
    end
    for _, player in ipairs(gone or {}) do R.seen[player], R.due[player], R.rvAt[player] = nil, nil, nil end
end

function G.keylessTick()
    for i = 0, getNumActivePlayers() - 1 do
        local p = getSpecificPlayer(i)
        if p then
            safeStart(p)
            if looks[p] then p:getCharacterActions():removeElement(looks[p].action) end -- 這一幀沒問到（人在還沒載入的格子）就收掉
        end
    end
end

Events.OnTick.Add(G.watchdog)
if not isServer() then
    G.wrapTire()
    ISBaseTimedAction.begin = G.keylessBegin
    Events.OnPlayerUpdate.Add(G.keylessWatch)
    Events.OnTick.Add(G.keylessTick)
end
