-- 伺服器端車輛指令防火牆：原版與第三方 MOD 依客戶端指定的車輛 id 改車的 OnClientCommand 處理器，先在這裡檢查權限與距離
-- （各規則旁註出處）。專用伺服器先對所有 MOD 跑完 shared 再跑 server（GameServer.java:1509-1511；每一輪內原版檔在前、
-- 再依 MOD 順序，LuaManager.java:1152-1194），Event.trigger 依 Add 順序呼叫、所有回呼拿到同一個 args table
-- （Event.java:52-63）：本檔在 shared 註冊的回呼一定排在那些 server 檔處理器前面，拒絕時把 args 消掉，後面的處理器
-- 就安靜結束。伺服器上的 sendClientCommand 直接觸發本機 OnClientCommand（LuaManager.java:8872-8874）：TimedAction 的
-- complete 回送（ATAISLoadVehicle.lua:45、ISOpenTent.lua:46）也經過這裡，判定與 adapter 相同（同一人、同一台車）。
-- 沒有規則的指令立刻放行；目標都不受保護照原版；受保護的目標要有權限、送指令的人要在附近（唯一例外 aboard，見 RULES 前的說明）。
-- 放行後請停車保全在處理器跑完後比對目標車（MVM.Parked.pend：只把改到的零件寫進基準）；拒絕砸窗與客戶端回報打到車（CG.onHit）時問停車保全這台車有沒有布防
-- （提示攻擊者、通知車主）
require "MinidoracatVehicleManager_API"
require "MinidoracatVehicleManager_Actions"

local MVM = MinidoracatVehicleManager
local CG = {}

-- 距離量到車身（CG.within）、同一樓層；10 格同原版掛拖車的遠距警告（BaseVehicle.java:10099-10106，原版只記 log 不擋）
CG.NEAR = 10
CG.LAUNCH_NEAR = 15 -- Autotsar 卸車的生車座標由客戶端決定（CommonCommands.lua:1001），受保護時限制在拖車附近
CG.NOTIFY_MS = 2000

local R = { notified = {}, logged = {} }
CG.R = R

-- id 不是整數：處理器的 getVehicleById 會把小數截斷成別台車（KahluaNumberConverter.java:28-31、LuaManager.java:10229-10231），一律拒絕
local BAD = false
local function veh(id)
    if id == nil then return nil end
    if not MVM.isInt(id) then return BAD end
    return getVehicleById(id)
end

local function on(field, action)
    return function(_, a) return { { vehicle = veh(a[field]), action = action } } end
end
local function one(action) return on("vehicle", action) end

-- 送指令的人坐在這台車上：他的客戶端自動送的（Autotsar 車內燈開燈失敗）只要 PASSENGER（佔座由 watchdog 管），否則要 outside。
-- part＝處理器設成定值的零件（停車保全改認目前值）
local function seated(field, outside, part)
    return function(p, a)
        local v = veh(a[field])
        return { { vehicle = v, action = (v and p:getVehicle() == v) and "PASSENGER" or outside, part = part } }
    end
end

-- damnlib 的裝甲同步（DAMN_Client.lua:75-118 上車時存零件耐久、:36-39 車上有耐久變動時最多每秒送一次、:141 下車時再送一次，多半是空的）：
-- 都是車上的人的客戶端自動送的。照樣要 REPAIR、照樣記拒絕，只是不提示送的人（quiet，同下面的 amount()）；
-- 不在這台車上又帶著耐久值的照常提示
local function armorSync(p, a)
    local v = veh(a._vehicleId)
    local out = { { vehicle = v, action = "REPAIR" } }
    out.quiet = v and p:getVehicle() == v
    if not out.quiet and type(a.conditions) == "table" then
        out.quiet = true
        for _ in pairs(a.conditions) do out.quiet = false; break end
    end
    return out
end

-- 駕駛自己的客戶端自動送的（W900 裝甲補償 ArmorSync.dispatchRepair、KI5 CTIS 胎壓）：駕駛只要 DRIVE，否則要 outside
local function isDriver(p, v) return v and v.isDriver and v:isDriver(p) end

local function tows(field)
    return function(_, a)
        local v = veh(a[field])
        local out = { { vehicle = v, action = "TOW" } }
        if v then
            out[2] = { vehicle = v:getVehicleTowing(), action = "TOW" }
            out[3] = { vehicle = v:getVehicleTowedBy(), action = "TOW" }
        end
        return out
    end
end

-- 拖車車燈跟著車頭開關（rSemiTruck.lua:332-381，駕駛的客戶端自動送）：坐在正拖著它的車上就不看距離與樓層（aboard），
-- 拖車在伺服器上的位置可能還沒跟上；權限照查。其他人照舊要在 CG.NEAR 內。「坐在正拖著它的車上」的判法同 ServerPatch 的
-- MSP_SemiTruckTrailerGuard（只有這一點相同：那邊坐在拖車上、站在車旁也算在場）
local function towedLights(p, a)
    local v = veh(a.vehicleId)
    local tow = v and v:getVehicleTowedBy() or nil
    return { { vehicle = v, action = "TOW", aboard = tow ~= nil and p:getVehicle() == tow } }
end

-- 整台車裝上去、之後接回的裝車（指令防火牆 load 的 mark 與 Autotsar 裝車 adapter 共用）：
-- (1) 帳本不能寫（RECOVERY）時，拖車或被裝的車有紀錄或見證就拒絕（RECOVERY_REQUIRED）：O.noteLoad 記不了 keyId 延續與「在哪台拖車上」，
--     恢復後拖車會被判成 sqlId 被別台車用了，載著的車也不算在拖車上。看見證是因為那時換過 sqlId 的綁定車（卸下還沒接回）查不到紀錄。
--     MSW 不改拖車 keyId，「綁定的 MSW 拖車裝沒綁定的車」其實沒東西要記：RECOVERY 要管理員還原，這裡寧可多擋。
-- (2) 綁定的車只能裝上已綁定的載具（使用者裁定 2026-10-03）：被裝的車有紀錄、拖車沒有 → CARRIER_UNBOUND。否則別人卸不下車，
--     但 attachTrailer 只看兩台活車、拖行巡檢只看被拖的車，整台拖車連車能被掛走。
-- 「有紀錄」＝O.lookup 第二回傳（同 O.canUse）
function CG.loadRefusal(tr, v)
    local O = MVM.Own
    if not tr or not v then return nil end
    local _, rv = O.lookup(v)
    local _, rt = O.lookup(tr)
    if not O.ready() and (rv ~= nil or rt ~= nil or O.hasWitness(v) or O.hasWitness(tr)) then return "RECOVERY_REQUIRED" end
    if rv ~= nil and rt == nil then return "CARRIER_UNBOUND" end
    return nil
end

-- Autotsar 拖車只有一格（拖吊零件記著一台車：第一型看物品；第二型卸車只讀記下的車型，物品不見了也看 scriptName，
-- 同 MVM.carriesVehicle）：載著受保護紀錄時不能再裝別台，連車主也擋（CARRIER_FULL）；載的不是受保護的車照原版，MSW 多槽拖車
-- 沒有這兩個零件。指令防火牆的 load 與 Autotsar 裝車 adapter 共用，都在權限與距離通過後才判
local WRECKERS = { "ATAVehicleWrecker", "ATA2VehicleWrecker" }
function CG.trailerFull(tr)
    if not tr then return false end -- nil 或 BAD（交給 decide 回 BAD_ID）
    local w1, w2 = tr:getPartById(WRECKERS[1]), tr:getPartById(WRECKERS[2])
    local full = w1 ~= nil and w1:getInventoryItem() ~= nil
        or w2 ~= nil and (w2:getInventoryItem() ~= nil or w2:hasModData() and rawget(w2:getModData(), "scriptName") ~= nil)
    return full and #MVM.Own.carriedBy(tr) > 0
end

-- 拖車載著受保護紀錄時，拖吊零件與載貨零件（wrecker_*，卸車時用來還原那台車）不能動，連車主與管理員也擋（CARRIER_PART），
-- 先卸車。判準同 CG.trailerFull 的「載著受保護紀錄」，不看拖吊零件有沒有物品。adapter（G.decide）與指令防火牆共用；
-- 字串比對在前，平常的零件不會查 carriedBy
local function cargoName(id)
    return type(id) == "string" and (id == WRECKERS[1] or id == WRECKERS[2] or id:sub(1, 8) == "wrecker_")
end
function CG.cargoPart(v, id)
    return v and cargoName(id) and #MVM.Own.carriedBy(v) > 0 or false
end

-- 指令參數點名這台車的拖吊零件或載貨零件：字串值，或表的鍵（damnlib 的 conditions 以零件 id 為鍵）。要是車上真有的零件，
-- 車上沒有的名稱不算；命中一個就查一次 carriedBy
local function names(v, x) return cargoName(x) and v:getPartById(x) ~= nil end
local function cargoArg(v, args)
    for _, x in pairs(args) do
        local hit = names(v, x)
        if not hit and type(x) == "table" then
            for k in pairs(x) do
                if names(v, k) then hit = true; break end
            end
        end
        if hit then return #MVM.Own.carriedBy(v) > 0 end
    end
    return false
end

-- 裝車：拖車與被裝的車各要 TOW；受保護時以拖車為錨點量距離、被裝的車也要在拖車附近。被裝的車自己還載著受保護的紀錄
-- （拖車再被裝上另一台拖車）一律拒絕：卸下時那些紀錄找不到原拖車。check 在權限與距離都通過後才判（沒權限的人只看到
-- NOT_AUTHORIZED）：拖車已載著受保護紀錄（CARRIER_FULL），以及 mark 的 CG.loadRefusal（RECOVERY_REQUIRED、CARRIER_UNBOUND）。
-- mark＝放行時記 keyId 延續與「在哪台拖車上」，只有這種（整台車裝上去、之後接回）要求拖車已綁定
-- （W900 貨櫃轉移不還原 keyId 與見證、不會接回，不記也不要求，見 O.noteLoad）
local function load(field, mark)
    return function(_, a)
        local tr, v = veh(a.trailer), veh(a[field])
        if v and #MVM.Own.carriedBy(v) > 0 then return nil, nil, "CARRIER_LOADED" end
        local out = { { vehicle = tr, action = "TOW" }, { vehicle = v, action = "TOW" } }
        out.anchor, out.loaded = tr, v
        out.check = function() return CG.trailerFull(tr) and "CARRIER_FULL" or mark and CG.loadRefusal(tr, v) or nil end
        return out, mark and function() MVM.Own.noteLoad(tr, v) end or nil
    end
end

-- 卸車：拖車與它載著的受保護紀錄各要 TOW；受保護時以拖車為錨點量距離，生車座標（spawn＝欄位名）也要在拖車附近
local function unload(carried, x, y, z)
    return function(_, a)
        local tr = veh(a.trailer)
        local out = { { vehicle = tr, action = "TOW" } }
        if tr and carried then for _, rec in ipairs(MVM.Own.carriedBy(tr)) do out[#out + 1] = { rec = rec, action = "TOW" } end end
        out.anchor = tr
        if x then out.spawn = { a[x], a[y], z and a[z] } end
        return out
    end
end

-- 移除整台車：要 MANAGE；載著受保護紀錄的拖車連車主與管理員也不能移除（CARRIER_NOT_EMPTY，同管理頁刪車），先卸車。
-- 拖車 MOD 自己也要記著載貨（MVM.carriesVehicle，同 VRO 整車拆解的玩家端提示）：記號空了的拖車上沒有車可卸
local function removal(field)
    return function(_, a)
        local v = veh(a[field])
        local out = { { vehicle = v, action = "MANAGE" } }
        out.check = function() return v and MVM.carriesVehicle(v) and #MVM.Own.carriedBy(v) > 0 and "CARRIER_NOT_EMPTY" or nil end
        return out
    end
end

-- 容量類零件（setContainerContentAmount／setTirePressure）依真實零件分類：輪胎加壓 REPAIR、減壓 SALVAGE，
-- 駕駛自己的客戶端（KI5 CTIS 自動補胎壓，DAMN_Armor_Client.lua:29-49）在容量內只要 DRIVE；其他零件（油箱等）FUEL，
-- setTirePressure 對非輪胎零件一律拒絕（原版只有輪胎會送）。
-- 車上的人的客戶端會自動送補胎壓（DAMN_Client.lua:75-118 上車時不分座位就掛上每次更新的工作，DAMN_Armor_Client.lua:29-49
-- 胎壓不足就重送）：權限不足時照樣拒絕、照樣記拒絕，只是不提示送的人（quiet）：他沒有做任何操作，提示會一直跳。
-- 駕駛座上被拒的人（例：車被租用鎖定）也一樣
local function amount(field, tireOnly)
    return function(p, a)
        local v = veh(a.vehicle)
        local part = v and v:getPartById(a.part) or nil
        local n = a[field]
        if part ~= nil and part:getWheelIndex() < 0 then
            if tireOnly then return nil, nil, "NOT_TIRE" end
            return { { vehicle = v, action = "FUEL" } }
        end
        if part == nil then return { { vehicle = v, action = tireOnly and "REPAIR" or "FUEL" } } end
        local ok = type(n) == "number" and n >= 0 and n <= part:getContainerCapacity()
        local up = ok and n >= part:getContainerContentAmount()
        local out = { { vehicle = v, action = (ok and isDriver(p, v)) and "DRIVE" or (up and "REPAIR" or "SALVAGE") } }
        out.quiet = up and p:getVehicle() == v
        return out
    end
end

-- 警示燈與警笛模式：關掉（mode 0）是修警示燈前的步驟，要 REPAIR；打開比照車內儀表板，要 DRIVE
local function lightbar(_, a)
    return { { vehicle = veh(a.vehicle), action = tonumber(a.mode) == 0 and "REPAIR" or "DRIVE" } }
end

-- damnlib 補預設零件：載入那台車的客戶端在零件 Init 時自動送，送完就記車身旗標、不再送（shared/DAMN_Parts.lua:349-408），
-- 擋下的那一件不會再補。目前的處理器就是 ServerPatch 的 damnlib 零件指令驗證時交給它判斷（不看本 MOD 的權限與距離）；
-- 沒裝或被換掉時要 REPAIR＋附近（使用者裁定 2026-12-04）。不讓停車保全重記整台，只請它下一次檢查就跑補回（換上的件改認、拉高）
local function partInstall(_, a)
    local v = veh(a._vehicleId)
    local G, H = MSP_DamnPartCommandGuard, type(DAMN) == "table" and DAMN.ServerHandlers or nil
    if v ~= BAD and type(G) == "table" and type(G.wrapper) == "table" and type(H) == "table"
        and type(H.silentPartInstall) == "function" and H.silentPartInstall == G.wrapper.silentPartInstall then
        if v and MVM.Parked then MVM.Parked.soon(v) end
        return nil
    end
    return { { vehicle = v, action = "REPAIR" } }
end

-- 規則：(player, args) → 目標清單 { vehicle＝活車 或 rec＝帳本紀錄, action＝動作碼或清單, part＝處理器把耐久設成定值的零件 id,
-- aboard＝true 時這個目標不看距離與樓層（權限照查；只能由伺服器自己查到的狀態決定，不能看 args） },
-- 放行後要做的事, 一律拒絕的原因。目標清單可帶 anchor／loaded／spawn（距離錨點）、check（權限、距離都通過後的額外條件，回拒絕原因或 nil）
-- 與 quiet（權限不足時不提示送指令的人；照樣拒絕、照樣記 DENY，其他拒絕原因照常提示）
-- 目標清單 nil＝放行（不看權限、距離，也不通知停車保全）：只用在送指令的人已自證、或另有伺服器驗證接手的情況（例：坐在這台車上開自己座位的門）；
-- 可能換件的規則自己呼叫 MVM.Parked.soon（例 partInstall）
local RULES = {
    -- 原版 server/Vehicles/VehicleCommands.lua（行號是 42.22.2）。用玩家目前座位的指令由座位防護涵蓋；UseMechanicsCheat 系列只有管理員能用。
    -- fixPart／setTirePressure／setDoorOpen 是 42.21 以前的原版處理器（42.22 刪除）；指令名稱仍在 vehicle 模組可送，別的 MOD 也會處理（damnlib 的 setDoorOpen），規則留著
    vehicle = {
        fixPart = function(_, a) return { { vehicle = veh(a.vehicle), action = "REPAIR", part = a.part } } end, -- 42.21 :28-58 設定零件耐久
        setContainerContentAmount = amount("amount", false), -- :44-57（damnlib CTIS 也用它補胎壓，DAMN_Parts.lua:463-469）
        setTirePressure = amount("psi", true), -- 42.21 :132-148
        setDoorOpen = function(p, a) -- 42.21 :150-167（damnlib 另以同一指令同步門動畫，DAMN_Server.lua:37-44）
            local v = veh(a.vehicle)
            local part = v and v:getPartById(a.part) or nil
            -- 坐在車上的人開自己座位的門不看權限（同 adapter 的 ownSeatDoor：下車要先開門）
            if a.open == true and MVM.ownSeatDoor({ character = p, part = part }) then return nil end
            return { { vehicle = v, action = MVM.doorAction({ part = part }) } }
        end,
        damageWindow = one("SALVAGE"), -- :100-116
        putKeyOnDoor = one("PASSENGER"), removeKeyFromDoor = one("PASSENGER"), -- :195-211
        attachTrailer = function(_, a) -- :330-342
            return { { vehicle = veh(a.vehicleA), action = "TOW" }, { vehicle = veh(a.vehicleB), action = "TOW" } }
        end,
        detachTrailer = tows("vehicle"), detachTrailerSpontaneous = tows("vehicle"), -- :344-360
        setHSV = one("REPAIR"), setSkinIndex = one("REPAIR"), setBloodIntensity = one("REPAIR"), -- :270-277,371-389
        remove = removal("vehicle"), -- :303-310 移除整台車
        configHeadlight = one("REPAIR"), -- :312-328 頭燈角度（同修理類動作）
        -- :82-90 沒有車輛 id：處理器用送的人坐的車。同鎖後車廂門的動作（doorAction）；不在車上＝沒有目標
        setTrunkLocked = function(p)
            local v = p:getVehicle()
            return v and { { vehicle = v, action = "CARGO" } } or nil
        end,
        -- :10-26 startEngine（按前進鍵發動）不列規則：沒有參數可以消掉，改在它呼叫的 tryStartEngine 判定（MVM.Guards.wrapStart）
    },
    -- tsarslib common/media/lua/server/CommonTemplates/CommonCommands.lua
    commonlib = {
        loadVehicle = load("vehicle", true), -- :955-978
        launchVehicle = unload(true, "x", "y"), -- :980-1101（生車座標 x, y 由客戶端決定）
        installTuning = one("REPAIR"), uninstallTuning = one("SALVAGE"), -- :858-885
        bulbSmash = seated("vehicle", "SALVAGE", "LightCabin"), -- :832-841 車內燈設 0（正常呼叫者是車內開燈失敗，ISCommonMenu.lua:469-486）
        cabinlightsOn = one("PASSENGER"), -- :887-903
        usePortableMicrowave = one("CARGO"), -- :935-953
    },
    -- tsarslib 42.17 server/Tuning2/ATATuning2Commands.lua:85-121（拆下的零件交給送指令的人）
    atatuning2 = { installTuning = one("REPAIR"), uninstallTuning = one("SALVAGE"), usePart = one("PASSENGER") },
    -- rSemiTruck server/MSW_Common_Commands.lua
    msw = {
        loadVehicle = load("vehicle", true), -- :2257-2331
        loadContainer = load("container", false), -- :2224-2255（W900 貨櫃也是車；轉移不還原 keyId 與見證，貨櫃之後就不受保護）
        launchVehicle = unload(true, "x", "y"), -- :2333-2493（:2384 以 args.x, args.y 生車）
        unloadContainer = unload(false, "x", "y", "z"), -- :2148-2222（:2159 以 args.x, args.y, args.z 生貨櫃）
    },
    -- rSemiTruck server/W900Commands.lua
    W900 = {
        applyArmorRepair = function(p, a) -- :209-229 設定零件耐久；正常呼叫者是駕駛客戶端的裝甲補償（ArmorSync.dispatchRepair）
            -- 駕駛（seat 0）只要 DRIVE 的條件：零件有 rLib 裝甲表（logic 是 rLib／RotatorsLib）、送的耐久等於表上的 condition
            -- （rLib.Vehicles.Armor.lua:136-205 只送這個值）；其他情況（含 rSemiTruck.lua 防撞桿吸收傷害的其他值）要 REPAIR
            local v = veh(a.vehicle)
            local part = v and v:getPartById(a.part) or nil
            local armor = part and part:getTable("armor") or nil
            local want = type(armor) == "table" and (armor.logic == "rLib" or armor.logic == "RotatorsLib") and tonumber(armor.condition) or nil
            local auto = want ~= nil and a.condition == want and isDriver(p, v)
            return { { vehicle = v, action = auto and "DRIVE" or "REPAIR", part = a.part } }
        end,
        setTrailerPhysicsDisabled = one("TOW"), -- :185-207
        toggleFreezer = one("CARGO"), toggleFridge = one("CARGO"), -- :66-183
        -- 卡住的車往上推並解開拖掛：目前的 Workshop 版（3409472393，2026-10-03 更新）只有客戶端送
        -- （client/VehicleEnterFix.lua:90），伺服器沒有處理器；09-24 舊版 W900Commands.lua:203 起有，只看 5 格與
        -- canPlayerUseMoveUp。預防作者加回來：能開或能拖的人可用
        moveVehicleImpulse = one({ "DRIVE", "TOW" }),
    },
    -- rSemiTruck server/rLib.Commands.lua:7-45（分派 Server_<cmd>，:61-88）；正常呼叫者是拖掛後同步拖車（rSemiTruck.lua:332-381）
    rLib = { SetVehicleBattery = on("vehicleId", "TOW"), SetVehicleHeadlights = towedLights },
    -- damnlib 42.20 server/Commands
    that_damn_lib = {
        -- DAMN_Data.lua:45-64：改零件 modData（含本 MOD 見證、MSW 倉儲參照），沒有正常客戶端呼叫者 → 一律拒絕
        setPartModData = function() return nil, nil, "REFUSED" end,
        silentPartInstall = partInstall, -- _vehicle 由 _vehicleId 解析（DAMN_Server.lua:24-34）
        updatePartConditions = armorSync, -- DAMN_Armor.lua:52-74：設定零件耐久
        savePartsCondition = armorSync, -- DAMN_Armor.lua:14-50
    },
    -- Vehicle Repair Overhaul（Workshop 2757712197）42/media/lua/server：修零件、重組引擎、修暖氣與警示燈都直接改零件耐久
    VRO_vehicle = { doFix = on("vehicleId", "REPAIR") }, -- VRO_VehicleCommands.lua:505-629
    EER_vehicle = { rebuildEngine = on("vehicleId", "REPAIR") }, -- EER_VehicleCommands.lua:43-110（也改引擎品質）
    EHR_vehicle = { repairHeater = one("REPAIR") }, -- EHR_VehicleCommands.lua:51-131
    ELR_vehicle = {
        repairLightbar = one("REPAIR"), -- ELR_VehicleCommands.lua:52-113
        -- :115-134；正常呼叫者是修警示燈前在車外關燈與警笛（ELRTurnOffLightbar.lua:51-52）
        setLightbarLightsMode = lightbar, setLightbarSirenMode = lightbar,
    },
    -- 整車拆解子 MOD 42/media/lua/server/VRO_SalvageCommands.lua:218-233：移除整台車（ISVehicleSalvage.lua:163 最後送），同 vehicle.remove
    vro_salvage = { removeVehicle = removal("vehicle") },
    -- Project RV Interior（Workshop 3543229299）42/media/lua/server/RVServerMP_V3.lua:379-392：進車內房間，要 CARGO
    -- （房間裡的容器比照後車廂；坐在車上的人也一樣）。目標是送指令的人所在或身旁的車（同處理器的找法，:20-33），
    -- 指令指定的車另列一個目標；同一台只列一次（越權稽核不重複寫）
    RVServer = {
        enterRV = function(p, a)
            local v, byId = p:getVehicle() or p:getUseableVehicle(), veh(a.vehicleId)
            return { { vehicle = v, action = "CARGO" }, byId ~= v and { vehicle = byId, action = "CARGO" } or nil }
        end,
    },
}
CG.RULES = RULES

local function once(key, msg)
    if R.logged[key] then return end
    R.logged[key] = true
    MVM.log(msg)
end

-- 車所在的樓層看 movingSq（IsoMovingObject.getMovingSquare，車只在 BaseVehicle.postupdate 寫，BaseVehicle.java:3803-3806），
-- 不看 getZ()：伺服器收到車的物理封包時會設成物理高度（公尺，VehiclePhysicsPacket.java:147-160），到下一次 update()（:3402-3410）
-- 之間二樓的車讀到 2.4～2.7，高度也可能剛好是整數，13 樓以上被 setZ 截成 31（IsoMovingObject.java:529-535）。
-- 也不看 current：區塊剛載入時它是 0 樓那格（VehiclesDB2.java:503-511），客戶端同步時也被設成 0 樓（VehicleManager.java:335-340）。
-- 還沒有 movingSq（剛載入、還沒 postupdate）或移出世界（IsoMovingObject.java:744）時退回 getZ() 取整：這時它是讀檔或生車的樓層
function CG.floor(v)
    local sq = v:getMovingSquare()
    return sq ~= nil and sq:getZ() or math.floor(v:getZ())
end

-- (x, y, z) 在車 o 的車身 d 格內、同一樓層（z＝nil 不比樓層；z 是別台車的位置時傳 CG.floor）；NaN 一律不算近。量到車身矩形（引擎 getClosestPointOnExtents：
-- 腳本 extents＋centerOfMassOffset、依車身朝向，BaseVehicle.java:5005-5031），不是物理原點：半掛拖車的原點在車身後段，
-- tsarslib 拖車選單與引擎自動脫鉤都從牽引車駕駛座送（W900＋貨櫃拖車掛正時駕駛座離拖車原點 9.9～11.4 格、離車身 1.3～2.7 格）。
-- 指令防火牆、Autotsar adapter、打車回報、既有綁定的 near 與 F.findLoaded 共用；新綁定由 claimReachRefusal 同法取點。
local closest = nil
function CG.within(o, x, y, z, d)
    if type(x) ~= "number" or type(y) ~= "number" or x ~= x or y ~= y or o == nil then return false end
    if z ~= nil and (type(z) ~= "number" or math.floor(z) ~= CG.floor(o)) then return false end
    closest = closest or Vector2f.new() -- Java 的輸出參數，值不用
    return o:getClosestPointOnExtents(x, y, closest) <= d * d
end
local function near(p, o, d) return CG.within(o, p:getX(), p:getY(), p:getZ(), d) end

-- 被擋提示（enforcement）裡的車主帳號：只在權限不足、而且人就在那台車旁邊時給（同走到車旁右鍵看得到的），其餘回 nil。
-- 選填第 4 個參數＝那台車（呼叫端已知時傳進來；佔座巡查每秒都會呼叫，不必每次掃一遍已載入的車）
function CG.ownerFor(player, reason, oid, ...)
    local known = ...
    local O = MVM.Own
    if reason ~= "NOT_AUTHORIZED" or oid == nil or O.state() == nil then return nil end
    local rec = O.state().recordsByOid[oid]
    local v = rec and (known or O.findLoaded(rec))
    return v and near(player, v, CG.NEAR) and rec.ownerUser or nil
end

-- 回 allow, reason, oid, quiet, need（quiet＝目標表要求權限不足時不提示送指令的人；need＝權限不足時缺的第一個動作碼）
function CG.decide(rule, module, command, player, args)
    local O = MVM.Own
    local targets, onAllow, refuse = rule(player, args)
    if refuse then return false, refuse end
    if targets == nil or O.state() == nil then return true end
    local ctx = { op = "CMD:" .. module .. "." .. command }
    local guarded = false
    for _, t in ipairs(targets) do
        if t.vehicle == BAD then return false, "BAD_ID" end
        local acts = type(t.action) == "string" and { t.action } or t.action
        local ok, reason, rec
        for _, act in ipairs(acts) do
            if t.rec then ok, reason, rec = O.allowsRecord(player, t.rec, act, ctx)
            elseif t.vehicle then ok, reason, rec = O.canUse(player, t.vehicle, act, ctx) end
            if ok then break end
        end
        if rec ~= nil then
            guarded = true
            if not ok then return false, reason, rec.oid, targets.quiet, acts[1] end
            if t.vehicle and not t.aboard and not near(player, t.vehicle, CG.NEAR) then return false, "TOO_FAR", rec.oid end
        end
    end
    -- 有受保護目標時以載具（拖車）為錨點：人要在拖車附近（拖車沒綁定也一樣）、被裝的車與生車座標要在拖車附近
    local anchor, spawn = targets.anchor, targets.spawn
    if guarded and anchor then
        if not near(player, anchor, CG.NEAR) then return false, "TOO_FAR" end
        if targets.loaded and not CG.within(anchor, targets.loaded:getX(), targets.loaded:getY(), CG.floor(targets.loaded), CG.LAUNCH_NEAR) then
            return false, "TOO_FAR"
        end
        if spawn and not CG.within(anchor, spawn[1], spawn[2], spawn[3], CG.LAUNCH_NEAR) then return false, "BAD_POS" end
    end
    for _, t in ipairs(targets) do
        if t.vehicle and cargoArg(t.vehicle, args) then return false, "CARRIER_PART" end
    end
    local why = targets.check and targets.check() or nil
    if why then return false, why end
    -- 停車保全先 snap 再做放行後的事：只讀零件，丟錯時整道指令拒絕，不留下一半
    if MVM.Parked then
        for _, t in ipairs(targets) do if t.vehicle then MVM.Parked.pend(t.vehicle, t.part) end end
    end
    if onAllow then onAllow() end
    return true
end

-- 消掉請求：先收集鍵再清（不邊 pairs 邊改）。原版、damnlib、Vehicle Repair Overhaul 不先檢查欄位就 getVehicleById，收到 nil 會在 Java 端報錯：
-- id 欄位改成 -1（VehicleIDMap.get 對負數回 null，VehicleIDMap.java:65-67，處理器安靜結束）；rLib 先 assert 其他欄位型別，
-- 只改 id 不清空；vro_salvage 的處理器會先查欄位，-1 只是照同一做法
local NEG_IDS = { vehicle = { "vehicle", "vehicleA", "vehicleB" }, that_damn_lib = { "_vehicleId", "vehicle" }, rLib = { "vehicleId" },
    VRO_vehicle = { "vehicleId" }, EER_vehicle = { "vehicleId" }, EHR_vehicle = { "vehicle" }, ELR_vehicle = { "vehicle" },
    vro_salvage = { "vehicle" } }
local KEEP = { rLib = true }
function CG.neutralize(module, args)
    if not KEEP[module] then
        local keys = {}
        for k in pairs(args) do keys[#keys + 1] = k end
        for _, k in ipairs(keys) do args[k] = nil end
    end
    for _, k in ipairs(NEG_IDS[module] or {}) do args[k] = -1 end
end

-- guard：武器打車被擋（砸窗、CG.onHit）時這台車是否在停車保全布防中（客戶端據此顯示「保全擋下」或「別人的車」）。
-- need＝缺的動作碼、owner＝車主帳號（CG.ownerFor），玩家端提示寫出車主與要哪項權限
local function notify(player, label, reason, oid, guard, need)
    local S = MVM.Srv
    if S == nil or not instanceof(player, "IsoPlayer") then return end
    local key, t = tostring(player:getUsername()), getTimestampMs()
    if MVM.recent(t, R.notified[key], CG.NOTIFY_MS) then return end
    R.notified[key] = t
    S.send(player, "enforcement", { action = label, reason = reason, oid = oid, guard = guard, need = need,
        owner = CG.ownerFor(player, reason, oid) })
end

function CG.onCommand(module, command, player, args)
    local rules = RULES[module]
    local rule = rules and rules[command]
    if rule == nil or type(args) ~= "table" then return end
    local O = MVM.Own
    if O == nil then return once("NO_LEDGER", "command gate inactive: ownership system not loaded") end
    local ok, allow, reason, oid, quiet, need = pcall(CG.decide, rule, module, command, player, args)
    local label = "CMD:" .. module .. "." .. command
    if not ok then
        once("ERR " .. label, "command gate error (refused) " .. label .. ": " .. tostring(allow))
        allow, reason, oid, quiet, need = false, "GATE_ERROR", nil, nil, nil
    end
    if allow then return end
    CG.neutralize(module, args)
    -- 沒有 id 可改成 -1：填回現在的鎖狀態，處理器照跑但不改變（清成 nil 會傳 nil 給 Java 的 boolean 參數）
    if label == "CMD:vehicle.setTrunkLocked" then
        local v = player:getVehicle()
        args.locked = v ~= nil and v:isTrunkLocked()
    end
    reason = reason or "NOT_AUTHORIZED"
    O.deny(O.principal(player) or ("?" .. tostring(player and player:getUsername())), label, oid, reason)
    if quiet then return end
    -- 車主通知的節流在 ParkedGuard（同一台車＋同一攻擊者），這裡每次拒絕都要問
    local guard = nil
    if label == "CMD:vehicle.damageWindow" then guard = MVM.Parked and MVM.Parked.onAttack(player, oid) or false end
    notify(player, label, reason, oid, guard, need)
end

-- 打到沒有車窗的零件（引擎蓋、後車廂、車燈、輪胎、窗已破或搖下的門）時原版不送任何指令，伺服器處理 PlayerHitVehicle
-- 也沒有 Lua 事件（guards.md「攻擊通知」）：攻擊者客戶端看到自己的預測傷害就送 hitReport（ClientGuards）。
-- 範圍＝武器射程＋CG.NEAR，距離量到車身（CG.within）
function CG.hitReach(weapon) return CG.NEAR + weapon:getMaxRange() end

-- hitReport 只能報自己（通知寫的是送的人）：手上有武器、車在範圍內同一樓層、是綁定的車而自己不能拆零件（同 damageWindow
-- 的 SALVAGE）才算數。之後照砸窗被擋處理：車主通知（ParkedGuard 節流）、提示攻擊者
function CG.onHit(player, vehicleId)
    local O, v, w = MVM.Own, getVehicleById(vehicleId), player:getPrimaryHandItem()
    if v == nil or O.state() == nil or not instanceof(w, "HandWeapon") or not near(player, v, CG.hitReach(w)) then return end
    local _, rec = O.lookup(v)
    if rec == nil then return end
    local ok, reason = O.allowsRecord(player, rec, "SALVAGE")
    if ok then return end
    notify(player, "HIT", reason, rec.oid, MVM.Parked and MVM.Parked.onAttack(player, rec.oid) or false, "SALVAGE")
end

-- 只在伺服器註冊一次：Lua 重載時換掉 MVM.CommandGate，已註冊的轉接呼叫新版
local first = MVM.CommandGate == nil
MVM.CommandGate = CG
if first and isServer() then
    Events.OnClientCommand.Add(function(module, command, player, args) MVM.CommandGate.onCommand(module, command, player, args) end)
end
