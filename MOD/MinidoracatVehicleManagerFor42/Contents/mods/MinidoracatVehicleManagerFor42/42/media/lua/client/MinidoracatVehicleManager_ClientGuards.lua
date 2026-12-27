-- Client 端（計畫 §8.1.3、§8.0 U 級）：
--   1. 排入受保護類別的 timed action 時送 prepareAction（server 以連線身分記 intent）
--   2. 上車／換座／拖掛、配鑰匙、MSW 拖車裝卸、Vehicle Repair Overhaul 拆車與修理：依投影快取在 isValid 擋下
--      （U 級；上車由 server watchdog 事後偵測，配鑰匙由 server 再判，第三方動作送出的指令由指令防火牆判定）
--   3. 虛擬鑰匙入口：無實體鑰匙的授權者可從選單發動、解鎖
--   4. 顯示 server 送來的 enforcement；武器打到別人的車時回報 hitReport（server 據此通知車主）
--   5. 車上容器（後車廂、座位、置物箱…）依權限決定列不列出（自己坐著的座位一律列出）
-- 動作授權由 server 判定；容器限制僅作用於玩家端 Lua 存取入口，不是 server 搬物品權限驗證。
require "MinidoracatVehicleManager_API"
require "MinidoracatVehicleManager_Actions"
require "MinidoracatVehicleManager_Client"
require "TimedActions/ISTimedActionQueue"
require "Vehicles/TimedActions/ISEnterVehicle"
require "Vehicles/TimedActions/ISSwitchVehicleSeat"
require "Vehicles/TimedActions/ISAttachTrailerToVehicle"
require "Vehicles/TimedActions/ISDetachTrailerFromVehicle"
require "Vehicles/TimedActions/ISHotwireVehicle"
require "Vehicles/TimedActions/ISConfigHeadlight"

local MVM = MinidoracatVehicleManager

-- ------------------------------------------------------------------ intent ---
-- 受保護的車（本機投影看得到見證）各送一筆；spec.also 的車（例：拖吊的拖車）也要各送一筆
local function sendIntent(action)
    -- ignoreAction：原版 add／addAfter 直接丟掉不排入（ISTimedActionQueue.lua:158-160,204-206）
    if not isClient() or type(action) ~= "table" or action.ignoreAction then return end
    local spec = MVM.adapterFor(action.Type)
    if spec == nil or action.character == nil then return end
    local function send(vehicle, part)
        if vehicle == nil or MVM.clientProjection(action.character:getPlayerNum(), vehicle) == nil then return end
        sendClientCommand(action.character, MVM.MODULE, "prepareAction",
            { protocol = MVM.PROTOCOL, class = spec.class, vehicleId = vehicle:getId(), partId = part and part:getId() or nil })
    end
    send(spec.vehicleOf(action), spec.partOf and spec.partOf(action) or nil)
    for _, extra in ipairs(spec.also or {}) do send(extra.vehicleOf(action), nil) end
end

local queueAdd = ISTimedActionQueue.add
function ISTimedActionQueue.add(action)
    sendIntent(action)
    return queueAdd(action)
end
local queueAddAfter = ISTimedActionQueue.addAfter
if queueAddAfter then
    function ISTimedActionQueue.addAfter(previous, action)
        sendIntent(action)
        return queueAddAfter(previous, action)
    end
end

-- ------------------------------------------------------------ UX guards ---
-- 被拒的原因記在 lastReason：租用名額到期鎖住的車（RENT_LOCKED）提示要怎麼解鎖、陣營分享暫停中的車（FACTION_PAUSED）
-- 提示要車主恢復，都不是「沒有車主的分享」。lastVehicle／lastAct：被擋的車與動作，提示寫出車主與缺哪項權限
local lastReason, lastVehicle, lastAct = nil, nil, nil
local function allowed(chr, vehicle, act)
    if vehicle == nil then return true end
    local ok, reason = MVM.clientCanUse(chr, vehicle, act)
    if not ok then lastReason, lastVehicle, lastAct = reason, vehicle, act end
    return ok
end

-- 預設提示「受保護」（車主與缺的權限取自 guardValid 記下的）；check 可在 action._mvmText 放別的文字（例：MSW 拖車沒綁定）
local function refuse(action)
    if not action._mvmTold then
        action._mvmTold = true
        MVM.notify(action.character, action._mvmText
            or MVM.protectedText(action.character, action._mvmOwner, action._mvmNeed), true)
    end
    return false
end

-- 每個實例只判定一次（isValid 每 tick 被呼叫）
local function guardValid(cls, check)
    local orig = cls.isValid
    cls.isValid = function(self)
        if self._mvmOk == nil then
            lastReason, lastVehicle, lastAct = nil, nil, nil
            self._mvmOk = check(self)
            if not self._mvmOk and (lastReason == "RENT_LOCKED" or lastReason == "FACTION_PAUSED"
                or lastReason == "IDENTITY_UNVERIFIED" or lastReason == "RECOVERY_REQUIRED" or lastReason == "NOT_READY")
                and self._mvmText == nil then
                self._mvmText = MVM.reasonText(lastReason)
            elseif not self._mvmOk and lastVehicle ~= nil then
                local row = MVM.clientProjection(self.character:getPlayerNum(), lastVehicle)
                self._mvmOwner, self._mvmNeed = row and row.owner, lastAct
            end
        end
        if not self._mvmOk then return refuse(self) end
        return orig(self)
    end
end

guardValid(ISEnterVehicle, function(a) return allowed(a.character, a.vehicle, a.seat == 0 and "DRIVE" or "PASSENGER") end)
guardValid(ISSwitchVehicleSeat, function(a) return allowed(a.character, a.character:getVehicle(), a.seatTo == 0 and "DRIVE" or "PASSENGER") end)
guardValid(ISAttachTrailerToVehicle, function(a)
    return allowed(a.character, a.vehicleA, "TOW") and allowed(a.character, a.vehicleB, "TOW")
end)
guardValid(ISDetachTrailerFromVehicle, function(a)
    local v = a.vehicle
    if v == nil then return true end
    return allowed(a.character, v, "TOW") and allowed(a.character, v:getVehicleTowing(), "TOW")
        and allowed(a.character, v:getVehicleTowedBy(), "TOW")
end)
-- 配鑰匙（要管理權限）排入時就提示，不必等動作做完才被伺服器拒絕；原版熱線與拆除短接只由伺服器判定
guardValid(ISHotwireVehicle, function(a)
    local act = MVM.requiredActions(MVM.adapterFor("ISHotwireVehicle"), a)[1]
    if act ~= "MANAGE" or allowed(a.character, a.character:getVehicle(), act) then return true end
    -- 管理權限不能分享：不說「要車主的分享」；沒開越權的管理員照舊提示開越權
    if lastReason == "NOT_AUTHORIZED" and not MVM.clientIsAdmin(a.character) then a._mvmText = getText("IGUI_MVM_KeyOwnerOnly") end
    return false
end)

-- 第三方 MOD 只在客戶端跑的動作（沒有 complete）：perform 只送它自己的伺服器指令，由指令防火牆（shared/…_CommandGate.lua）判定；
-- 這裡依本機投影在排入時就提示，不必等伺服器拒絕。類別定義在各 MOD 自己的檔案，載入順序不保證：現在有就包，否則進遊戲時
-- 再包（每個類別只包一次；isValid 被後載的 MOD 整個換掉時再包）。guarded：類別 → 包好的 isValid
local guarded = {}
local function guardOnce(cls, check)
    if cls == nil or (guarded[cls] and guarded[cls] == cls.isValid) then return end
    guardValid(cls, check)
    guarded[cls] = cls.isValid
end

-- 修的零件所屬的車；修物品欄裡的東西（Vehicle Repair Overhaul 的 DoFixAction 沒有 part）回 nil＝照原樣
local function repairCar(a) return a.vehicle or (a.part and a.part:getVehicle()) end
local function canRepair(a) return allowed(a.character, repairCar(a), "REPAIR") end
-- 調頭燈角度（ISConfigHeadlight 沒有 complete：多人在 perform 先送 vehicle.configHeadlight 再改本機燈光，伺服器擋下時本機已變）
guardValid(ISConfigHeadlight, canRepair)

-- early 的動作（加油機與油罐車加油、W900 抽注）一次可以做幾十分鐘：每秒重看一次權限（guardValid 每個動作只看一次）。
-- 多人時加油機與消防栓的存量由伺服器在動作結束時結算（serverStop、complete），避免中止或拒絕後兩邊對不上。
-- watched：包好的 update；被後載的 MOD 整個換掉時，進遊戲那次會再包（否則兩邊都扣加油機）。繼承來的已經包好就不再包
-- （W900 的加油機灌油罐繼承原版，加油機欄位也一樣）
local watched = {}
-- 加油機的替身：讀照舊（別的 MOD 的 update 可能會讀），存量寫不進去
local function readOnlyPump(real)
    return setmetatable({ setPipedFuelAmount = function() end }, { __index = function(_, k)
        local f = real[k]
        return f and function(_, ...) return f(real, ...) end
    end })
end
local function watchLong(cls, pump)
    if cls == nil or watched[cls.update] then return end
    local update = cls.update
    cls.update = function(a)
        local t = getTimestampMs()
        if not MVM.recent(t, a._mvmOkAt, 1000) then a._mvmOk, a._mvmOkAt = nil, t end
        if not isClient() then return update(a) end
        local real = pump and a[pump]
        if not real then return update(a) end
        a._mvmPump = a._mvmPump or readOnlyPump(real)
        a[pump] = a._mvmPump
        local ok, r, trace = pcall(update, a)
        a[pump] = real -- 出錯也要換回來：之後的 isValid、stop 要用真的加油機
        if not ok then error(r, trace or 0) end -- Kahlua 的第二個參數是 stack trace（BaseLib.java:248-260）
    end
    watched[cls.update] = true
    local drain = cls.applyHydrantDrain -- 消防栓灌水罐：上游的 stop 會扣存水（ISFillW900CisternFromHydrant.lua:27-35、66-70）
    if drain then cls.applyHydrantDrain = function(a, n) if not isClient() then return drain(a, n) end end end
end

function MVM.guardThirdParty()
    -- MSW（rSemiTruck 多槽拖車）：裝車要被裝的車與拖車都有 TOW，卸車要拖車有 TOW；綁定的車只能裝上已綁定的拖車
    -- （伺服器 CARRIER_UNBOUND）。perform 只送 msw 命令（MSW_ISLoadVehicle.lua:27-33、MSW_ISLaunchVehicle.lua:39-45）
    guardOnce(MSW_ISLoadVehicle, function(a)
        if not (allowed(a.character, a.vehicle, "TOW") and allowed(a.character, a.trailer, "TOW")) then return false end
        local n = a.character:getPlayerNum()
        if MVM.clientProjection(n, a.vehicle) ~= nil and MVM.clientProjection(n, a.trailer) == nil then
            a._mvmText = getText("IGUI_MVM_Reason_CARRIER_UNBOUND")
            return false
        end
        return true
    end)
    guardOnce(MSW_ISLaunchVehicle, function(a) return allowed(a.character, a.trailer, "TOW") end)
    -- Vehicle Repair Overhaul（Workshop 2757712197）：整車拆解（ISVehicleSalvage.lua:163 送 vro_salvage.removeVehicle）移除整台車，要 MANAGE。
    -- 載著車的拖車要先卸下：拆掉會連車一起消失，拆到一半才裝上車也停下（外層的判定每個實例只做一次，這層每 tick 看）。
    -- 車主拆自己綁定的空車要先解除綁定，否則車移除後紀錄留成「不在場」、照算名額
    local function owns(a)
        local row = MVM.clientProjection(a.character:getPlayerNum(), a.vehicle)
        return row and row.role == "OWNER"
    end
    local function carrying(a)
        if a.vehicle == nil or not MVM.carriesVehicle(a.vehicle) then return false end
        -- 權限照當下看（開拆後才被別人綁定的也一樣，見證重讀）：沒有權限的人只說受保護
        MVM.forgetWitness(a.vehicle)
        if owns(a) or allowed(a.character, a.vehicle, "MANAGE") then
            a._mvmText = getText("IGUI_MVM_Reason_CARRIER_NOT_EMPTY")
        end
        return true
    end
    if ISVehicleSalvage ~= nil and guarded[ISVehicleSalvage] ~= ISVehicleSalvage.isValid then
        local orig = ISVehicleSalvage.isValid
        ISVehicleSalvage.isValid = function(self)
            if carrying(self) then return refuse(self) end
            return orig(self)
        end
    end
    guardOnce(ISVehicleSalvage, function(a)
        local owner = owns(a)
        if not owner and not allowed(a.character, a.vehicle, "MANAGE") then return false end
        if carrying(a) then return false end
        if owner then
            a._mvmText = getText("IGUI_MVM_SalvageUnclaimFirst")
            return false
        end
        return true
    end)
    -- 加油機與油罐車加油、W900 抽注（adapter 清單裡 early 的那幾個）：有 complete、伺服器也會判，但玩家端一開始就會先改本機的數字
    for _, spec in ipairs(MVM.ADAPTERS) do
        if spec.early then
            guardOnce(_G[spec.class], function(a)
                local ok = false
                for _, act in ipairs(MVM.requiredActions(spec, a)) do ok = ok or allowed(a.character, spec.vehicleOf(a), act) end
                for _, extra in ipairs(spec.also or {}) do ok = ok and allowed(a.character, extra.vehicleOf(a), extra.action) end
                return ok
            end)
            watchLong(_G[spec.class], spec.pump)
        end
    end
    guardOnce(VRO and VRO.DoFixAction, canRepair)
    guardOnce(ISRebuildEngine, canRepair)
    guardOnce(EHRRepairHeater, canRepair)
    guardOnce(ELRRepairLightbar, canRepair)
    -- 在車外關警示燈與警笛（修警示燈前）帶車輛 id；在車內走原版座位指令，交給座位防護
    guardOnce(ELRTurnOffLightbar, function(a)
        return not a.isCharacterOutside or allowed(a.character, getVehicleById(a.vehicleId or -1), "REPAIR")
    end)
end
MVM.guardThirdParty()
Events.OnGameStart.Add(MVM.guardThirdParty)

-- ------------------------------------------------------------ virtual key ---
-- 自己的車、被分享的車與公開的車（公開表有這個動作）；跟管理員無關的車，開著越權也不給。分享到的車沒有這個動作的權限、
-- 或車被鎖定時，越權中的管理員會拿到 true、"ADMIN"：從車外解鎖照給，發動格不給（addStartSlice）
local function virtualKeyFor(player, vehicle, act)
    if SandboxVars.VehicleEasyUse or not MVM.sandbox("VirtualKey", true) then return false end
    local row = MVM.clientProjection(player:getPlayerNum(), vehicle)
    if row == nil or (row.role == "OTHER" and not MVM.bitsAllow(row.publicBits or 0, act)) then return false end
    local ok, reason = MVM.clientCanUse(player, vehicle, act)
    return ok == true and not player:getInventory():haveThisKeyId(vehicle:getKeyId()), reason
end

-- 圓盤的發動格（虛擬鑰匙）：換掉「需要鑰匙…」那格灰的，沒有那格（會短接的人）就加在最後；已經有發動格就不加。
-- 插在點火孔的鑰匙可以發動（ISVehicleMenu.lua:96），不能從車外解鎖（BaseVehicle.canUnlockDoor）。
local function addStartSlice(playerObj, menu)
    local vehicle = playerObj:getVehicle()
    if vehicle == nil or not vehicle:isDriver(playerObj) or not vehicle:isEngineWorking() or vehicle:isEngineStarted()
        or vehicle:isEngineRunning() or vehicle:isHotwired() or vehicle:isKeysInIgnition() then return end
    local ok, reason = virtualKeyFor(playerObj, vehicle, "DRIVE")
    if not ok or reason == "ADMIN" then return end
    local skill, at = getText("ContextMenu_VehicleHotwireSkill"), nil
    for i, s in ipairs(menu.slices) do
        if s.command[1] == ISVehicleMenu.onStartEngine then return end
        if s.text == skill then at = i end
    end
    local text, tex = getText("ContextMenu_MVM_StartVirtualKey"), getTexture("media/ui/vehicles/vehicle_ignitionON.png")
    if at == nil then return menu:addSlice(text, tex, ISVehicleMenu.onStartEngine, playerObj) end
    menu.slices[at].command = { ISVehicleMenu.onStartEngine, playerObj } -- 點下去執行的（ISRadialMenu.lua:18-27、71-76）
    menu:setSliceText(at, text)
    menu:setSliceTexture(at, tex)
end

-- 進遊戲才包：排在載入時就包好的 MOD 外面，看得到它們加的發動格。圓盤剛開的那一刻 isReallyVisible 還是 false，所以看「開之前
-- 有沒有開著」（再按一次是關掉）；暫停時原版不開（ISVehicleMenu.lua:58-59）
local showRadial
Events.OnGameStart.Add(function()
    if showRadial then return end
    showRadial = ISVehicleMenu.showRadialMenu
    function ISVehicleMenu.showRadialMenu(playerObj)
        if playerObj:getPlayerNum() ~= 0 then return showRadial(playerObj) end
        local menu = getPlayerRadialMenu(0)
        local wasOpen = menu:isReallyVisible()
        local result = showRadial(playerObj)
        if not wasOpen and getGameSpeed() ~= 0 then addStartSlice(playerObj, menu) end
        return result
    end
end)

-- 這位玩家用虛擬鑰匙解得開的第一扇鎖著的門（駕駛座門優先）：每扇門要開那扇門的權限（doorAction）。
-- 不列前蓋：原版「車輛資訊」會自己先排解鎖（ISVehicleMenu.lua:997-999）
local function unlockableDoor(player, vehicle)
    local function ok(p)
        if not (p and p:getDoor() and p:getDoor():isLocked() and p:getId() ~= "EngineDoor") then return false end
        for _, act in ipairs(MVM.doorAction({ part = p })) do
            if virtualKeyFor(player, vehicle, act) then return true end
        end
        return false
    end
    local front = vehicle:getPartById("DoorFrontLeft")
    if ok(front) then return front end
    for i = 0, vehicle:getPartCount() - 1 do
        local p = vehicle:getPartByIndex(i)
        if ok(p) then return p end
    end
    return nil
end

-- 車外右鍵子選單加「虛擬鑰匙解鎖」（Client.lua 已建「車輛管理」子選單）
MVM.clientMenuHooks = MVM.clientMenuHooks or {}
table.insert(MVM.clientMenuHooks, function(player, sub, vehicle, row)
    if row == nil or (row.role == "OTHER" and (row.publicBits or 0) == 0) then return end
    local door = unlockableDoor(player, vehicle)
    if door then sub:addOption(getText("ContextMenu_MVM_UnlockVirtualKey"), player, ISVehicleMenu.onUnlockDoor, door) end
end)

-- ------------------------------------------------------------ enforcement ---
MVM.clientHandlers = MVM.clientHandlers or {}
MVM.clientHandlers.enforcement = function(payload)
    local p = getSpecificPlayer(0)
    if p == nil or payload.to ~= (isClient() and p:getUsername() or "local:0") then return end
    local text
    if payload.reason == "RENT_LOCKED" or payload.reason == "FACTION_PAUSED" then text = MVM.reasonText(payload.reason)
    -- 武器打車被擋（砸窗、hitReport）：停車保全中說「打不壞」，否則說「已被綁定、車主會收到通知」（車照樣會壞，見 guards.md）
    elseif payload.guard ~= nil then
        text = getText(payload.guard == true and "IGUI_MVM_Guard_Hit" or "IGUI_MVM_Attack_Owned")
    elseif payload.reason == "NOT_AUTHORIZED" then text = MVM.protectedText(p, payload.owner, payload.need)
    -- 其餘寫出原因與怎麼辦（離車太遠、拖車要先綁定、載著車不能再被裝、隔離、伺服器啟動中）；沒有譯文的碼正常操作碰不到，
    -- MVM.reasonText 退回不帶代碼的通用說明
    else text = MVM.reasonText(payload.reason) end
    MVM.notify(p, text, true)
    MVM.log("enforcement " .. tostring(payload.action) .. " " .. tostring(payload.reason))
end

-- ------------------------------------------------------------ hit report ---
-- 打到沒有車窗的零件（引擎蓋、後車廂、車燈、輪胎、窗已破或搖下的門）原版不送任何指令、伺服器也沒有事件；攻擊者客戶端在同一次
-- 攻擊裡先自己扣零件耐久（BaseVehicle.applyDamageToPart 的 client 分支），伺服器之後改回（guards.md「攻擊通知」）。攻擊當下記下
-- 範圍內、自己不能拆零件的綁定車的零件耐久，下一個 tick 有下降就回報；同一台車 2 秒一次（連射別撐爆伺服器限流）。
-- 只是盡力通知，防破壞本身在伺服器
local swing, reported = nil, {}
local first = MVM.hitWatch == nil
MVM.hitWatch = {}
function MVM.hitWatch.swing(owner, weapon)
    if not isClient() or not instanceof(owner, "IsoPlayer") or not owner:isLocalPlayer() or not instanceof(weapon, "HandWeapon") then return end
    local CG, cars = MVM.CommandGate, {}
    local reach = CG.hitReach(weapon)
    local it = getCell():getVehicles():iterator()
    while it:hasNext() do
        local v = it:next()
        if CG.within(v, owner:getX(), owner:getY(), owner:getZ(), reach) and not MVM.clientCanUse(owner, v, "SALVAGE") then
            local conds = {}
            for i = 0, v:getPartCount() - 1 do conds[i] = v:getPartByIndex(i):getCondition() end
            cars[#cars + 1] = { v = v, conds = conds }
        end
    end
    swing = cars[1] and { owner = owner, cars = cars } or nil
end
function MVM.hitWatch.tick()
    if swing == nil then return end
    local s, t = swing, getTimestampMs()
    swing = nil
    for _, c in ipairs(s.cars) do
        local id = c.v:getId()
        for i, before in pairs(c.conds) do
            local part = c.v:getPartByIndex(i)
            if part and part:getCondition() < before then
                if t - (reported[id] or 0) >= 2000 then
                    reported[id] = t
                    sendClientCommand(s.owner, MVM.MODULE, "hitReport", { protocol = MVM.PROTOCOL, vehicleId = id })
                end
                break
            end
        end
    end
end
-- Lua 重載只換函式、不重複註冊（同 CommandGate）
if first then
    Events.OnWeaponSwingHitPoint.Add(function(owner, weapon) MVM.hitWatch.swing(owner, weapon) end)
    Events.OnTick.Add(function() MVM.hitWatch.tick() end)
end

-- ------------------------------------------------------- vehicle storage ---
-- 下列原版 Lua 容器入口會先問 BaseVehicle.canAccessContainer（BaseVehicle.java:8439-8457 → 容器的 Lua test）：物品欄列容器
-- （ISInventoryPage.lua:1585,1609,1765）、製作取材、搬重物與屍體、開門後自動打開後車廂都走它。MOD 車的 test 函式各自命名、
-- 名稱存在沒有 getter 的 VehicleScript 欄位（VehicleScript.java:2169-2173），無法逐一包，所以包 Java 方法表：
-- Kahlua 把類別方法放在全域 __classmetatables[類別].__index（KahluaUtil.java:132-134、LuaJavaClassExposer.java:224-231），
-- `BaseVehicle.class` 是公開的類別物件（LuaJavaClassExposer.java:287）。只影響 Lua 呼叫端；Java 內部的二次檢查不經過這裡。
-- 這是玩家端防線：server 搬物品只檢查距離、容量與安全屋搜刮權，不看車門與本 MOD 權限（TransactionManager.isConsistent），
-- 改過客戶端的人仍拿得到，與原版鎖車同級。各容器要的動作碼見 MVM.containerAction（shared/…_Actions.lua）

-- 自己坐著的座位一律列得出來：車上的人一個車上容器都列不出來時（分享被收回、租用到期鎖定時人還在車上），
-- 原版物品欄每幀丟錯誤（ISInventoryPage.lua:533、1904 直接取最後一個容器鈕）
-- shortcut: 座位沒有容器的車型在這種情況仍會丟錯誤, 有人回報再改成補一個空容器鈕
function MVM.storageAllowed(vehicle, partIndex, chr)
    if not (isClient() and instanceof(chr, "IsoPlayer") and chr:isLocalPlayer()) then return true end
    local part, seat = vehicle:getPartByIndex(partIndex), vehicle:getSeat(chr)
    local act = MVM.containerAction(part)
    if act == nil or (seat >= 0 and part:getContainerSeatNumber() == seat) then return true end
    return (MVM.clientCanUse(chr, vehicle, act))
end

if isClient() then
    local methods = __classmetatables and BaseVehicle and BaseVehicle.class and __classmetatables[BaseVehicle.class]
    methods = methods and methods.__index
    local vanillaAccess = methods and methods.canAccessContainer
    if vanillaAccess then
        methods.canAccessContainer = function(vehicle, partIndex, chr)
            return vanillaAccess(vehicle, partIndex, chr) and MVM.storageAllowed(vehicle, partIndex, chr)
        end
        MVM.log("vehicle storage guard installed")
    else
        MVM.log("vehicle storage guard NOT installed: BaseVehicle method table not found")
    end
end
