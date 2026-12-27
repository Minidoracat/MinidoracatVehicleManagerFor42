-- Action adapter 清單（計畫 §8.0、§8.1.2）：client 用它送 intent，server 用它包 lifecycle。
-- 每個 adapter 描述「實際會被突變的車／零件」與所需 action；resolver 只讀 action 上的原版欄位，
-- server 端會再驗零件確實屬於該車。未列入的 action（含第三方）一律不宣稱受保護。
require "MinidoracatVehicleManager_API"

local MVM = MinidoracatVehicleManager
MVM.ADAPTERS = MVM.ADAPTERS or {}

local function partVehicle(field)
    return function(a)
        local part = a[field]
        return part and part:getVehicle() or nil
    end
end
local function partOf(field) return function(a) return a[field] end end
local function ownVehicle(a) return a.vehicle end
local function seatVehicle(a) return a.character and a.character:getVehicle() or nil end

local function mediaPart(a)
    local dev = a.deviceData and a.deviceData:getParent() or nil
    return dev ~= nil and instanceof(dev, "VehiclePart") and dev or nil
end
-- 門：引擎蓋給維修／拆卸者開，後車廂給載貨者開，其他門是乘客權限
local function doorAction(a)
    local id = a.part and a.part:getId() or ""
    if id == "EngineDoor" then return { "REPAIR", "SALVAGE" } end
    if id:find("Trunk", 1, true) or id == "DoorRear" then return { "CARGO" } end
    return { "PASSENGER" }
end
MVM.doorAction = doorAction -- 指令防火牆的 vehicle.setDoorOpen 共用
-- 坐在這台車上的人開、解鎖自己座位的門不看權限：分享被收回、租用到期鎖定時人還在車上，原版下車要先開門
-- （ISVehicleMenu.lua:1593-1611），擋下就下不了車
local function ownSeatDoor(a)
    local p, v = a.character, a.part and a.part:getVehicle()
    return p ~= nil and v ~= nil and p:getVehicle() == v and v:getPassengerDoor(v:getSeat(p)) == a.part
end
MVM.ownSeatDoor = ownSeatDoor -- 指令防火牆的 vehicle.setDoorOpen 共用
-- 熱線類動作：Minidoracat AnyCar 沿用這個類別、多帶 anycar = { job = … }。拆除短接（unwire）與原版熱線要駕駛權限；
-- 其他 job（配鑰匙 make 做出實體鑰匙；沒看過的 job 一律從嚴）要管理權限
local function hotwireAction(a)
    local extra = a.anycar
    return { type(extra) == "table" and extra.job ~= "unwire" and "MANAGE" or "DRIVE" }
end

local ITEM_PUSH = { "item", "condition" }
local TUNING_PUSH = { "item", "condition", "moddata" }

-- early：用加油機或油罐車加油，以及 W900（rSemiTruck，Workshop 3409472393）油罐／水罐拖車的抽注。每公升約 1 秒，一次可以做幾十分鐘，
-- 所以伺服器在開始時就判定，拒絕就馬上收掉（ActionGuards 的 G.install、halt），玩家端做到一半也每秒重看（ClientGuards 的 watchLong）。
-- pump＝動作裡放加油機的欄位：多人時玩家端不寫它的存量，由伺服器在動作結束時算
local EARLY_STAGES = { "serverStart", "update", "complete", "serverStop" }

-- push：拒絕後要推回的權威狀態（server 端解讀）
local BUILTIN = {
    { class = "ISInstallVehiclePart", action = "REPAIR", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = ITEM_PUSH },
    { class = "ISUninstallVehiclePart", action = "SALVAGE", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = ITEM_PUSH },
    { class = "ISFixVehiclePartAction", action = "REPAIR", vehicleOf = partVehicle("vehiclePart"), partOf = partOf("vehiclePart"), stages = { "complete" }, push = ITEM_PUSH },
    { class = "ISRepairEngine", action = "REPAIR", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "condition" } },
    { class = "ISRepairLightbar", action = "REPAIR", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = ITEM_PUSH },
    { class = "ISTakeEngineParts", action = "SALVAGE", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "condition" } },
    { class = "ISAddGasolineToVehicle", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "serverStart", "update", "complete", "serverStop" }, push = { "moddata", "can" } },
    { class = "ISTakeGasolineFromVehicle", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "serverStart", "update", "complete", "serverStop" }, push = { "moddata", "can" } },
    -- 加油機由 ActionGuards 的 FROM_PUMP 結算
    { class = "ISRefuelFromGasPump", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = EARLY_STAGES,
      push = { "moddata" }, early = true, pump = "fuelStation" },
    { class = "ISDeflateTire", action = "SALVAGE", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete", "serverStop" }, push = { "moddata" } },
    { class = "ISInflateTire", action = "REPAIR", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete", "serverStop" }, push = { "moddata" } },
    { class = "ISAddAnimalInTrailer", action = "CARGO", vehicleOf = ownVehicle, stages = { "complete" } },
    { class = "ISRemoveAnimalFromTrailer", action = "CARGO", vehicleOf = ownVehicle, stages = { "complete" } },
    { class = "ISHotwireVehicle", action = hotwireAction, vehicleOf = seatVehicle, stages = { "complete" } },
    { class = "ISStartVehicleEngine", action = "DRIVE", vehicleOf = seatVehicle, stages = { "complete" } },
    { class = "ISShutOffVehicleEngine", action = "DRIVE", vehicleOf = seatVehicle, stages = { "complete" } },
    { class = "ISLockDoors", action = "PASSENGER", vehicleOf = ownVehicle, stages = { "complete" }, push = { "alldoors" } },
    -- 鎖／解鎖一扇門＝開那扇門的權限（doorAction）；整車上鎖 ISLockDoors 維持 PASSENGER
    { class = "ISLockVehicleDoor", action = doorAction, vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "door" } },
    -- 單機的解鎖在 start 就做（ISUnlockVehicleDoor.lua:26-35），多人伺服器只呼叫 complete
    { class = "ISUnlockVehicleDoor", action = doorAction, vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "start", "complete" }, push = { "door" }, free = ownSeatDoor },
    { class = "ISOpenVehicleDoor", action = doorAction, vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "door" }, free = ownSeatDoor },
    { class = "ISCloseVehicleDoor", action = doorAction, vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "door" } },
    { class = "ISOpenCloseVehicleWindow", action = "PASSENGER", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "window" } },
    -- 燒毀車拆解會產出材料並永久刪車（ISRemoveBurntVehicle.lua:60-145）。
    -- 受保護的車只准車主／管理員拆（MANAGE）；燒毀車本身不可綁定，所以一般燒毀車照原版
    { class = "ISRemoveBurntVehicle", action = "MANAGE", vehicleOf = ownVehicle, stages = { "serverStart", "complete" } },
    -- 砸窗：以 VehicleWindow:getPart() 解析，不信 vehiclePart 欄位；建築窗戶不經本 MOD
    { class = "ISSmashWindow", action = "SALVAGE", stages = { "serverStart", "complete" }, push = { "window" },
      vehicleOf = function(a)
          local w = a.window
          if w == nil or not instanceof(w, "VehicleWindow") then return nil end
          local part = w:getPart()
          return part and part:getVehicle() or nil
      end,
      partOf = function(a)
          local w = a.window
          if w == nil or not instanceof(w, "VehicleWindow") then return nil end
          return w:getPart()
      end },
    -- 另一個砸車窗類別：原版沒有呼叫點，但伺服器依客戶端送來的類別名稱建動作（NetTimedAction.parse），一樣要列入；
    -- complete 會 window:hit（ISSmashVehicleWindow.lua:55-68）
    { class = "ISSmashVehicleWindow", action = "SALVAGE", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "window" } },
    -- Autotsar 拖吊（tsarslib，Workshop 3402491515）：complete 在伺服器執行（MP 下只有伺服器跑），把車的零件換進拖車後
    -- permanentlyRemove（ATAISLoadVehicle.lua:35-58）；卸車以 addVehicleDebug 生新車還原（ATAISLaunchVehicle.lua:38-157）。
    -- also＝同一個動作還要檢查的其他車（各自要 TOW、受保護時各自要 intent）。裝車的主目標是 a.vehicle（被裝的車），
    -- 這樣 G.decide 的「a.vehicle 與目標不同」檢查不會誤擋。onAllow＝放行時記下拖車 keyId 延續與被裝車在哪台拖車上；
    -- carrier＝這台拖車載著的受保護紀錄（O.carriedBy）也各要 TOW
    { class = "ATAISLoadVehicle", action = "TOW", vehicleOf = ownVehicle, stages = { "complete" },
      also = { { vehicleOf = function(a) return a.trailer end, action = "TOW" } },
      onAllow = function(a) MVM.Own.noteLoad(a.trailer, a.vehicle) end,
      -- 被裝的車還載著受保護紀錄一律拒絕；受保護時人要在拖車與被裝車附近、被裝車要在拖車附近（同指令防火牆的 load）；
      -- 之後才看拖車已載著受保護紀錄（CG.trailerFull，CARRIER_FULL）與 CG.loadRefusal（帳本不能寫時 RECOVERY_REQUIRED、
      -- 拖車沒綁定時 CARRIER_UNBOUND）。check 只在權限通過後呼叫，不靠 guarded 早退
      check = function(a, guarded)
          if a.vehicle and #MVM.Own.carriedBy(a.vehicle) > 0 then return "CARRIER_LOADED" end
          local CG, p, tr, v = MVM.CommandGate, a.character, a.trailer, a.vehicle
          if guarded then
              if not (CG.within(tr, p:getX(), p:getY(), p:getZ(), CG.NEAR) and CG.within(v, p:getX(), p:getY(), p:getZ(), CG.NEAR)) then
                  return "TOO_FAR"
              end
              if not CG.within(tr, v:getX(), v:getY(), CG.floor(v), CG.LAUNCH_NEAR) then return "TOO_FAR" end
          end
          if CG.trailerFull(tr) then return "CARRIER_FULL" end
          return CG.loadRefusal(tr, v)
      end },
    { class = "ATAISLaunchVehicle", action = "TOW", vehicleOf = function(a) return a.trailer end, stages = { "complete" },
      carrier = function(a) return a.trailer end,
      check = function(a, guarded) -- 受保護時人要在拖車附近、生車格（a.square，客戶端決定）要在拖車附近
          if not guarded then return nil end
          local CG, p, tr, sq = MVM.CommandGate, a.character, a.trailer, a.square
          if not CG.within(tr, p:getX(), p:getY(), p:getZ(), CG.NEAR) then return "TOO_FAR" end
          if sq == nil or not CG.within(tr, sq:getX(), sq:getY(), sq:getZ(), CG.LAUNCH_NEAR) then return "BAD_POS" end
      end },
    -- Autotsar 調校零件（tsarslib 42.17 shared，SVU3 與 ATA 車都用）：complete 在伺服器換零件物品、耐久與 modData，
    -- 拆下的零件交給執行者（ATATuning2Commands.lua:7-81；ISInstallTuningVehiclePart.lua:72-79、ISUninstallTuningVehiclePart.lua:56-62）
    { class = "ISInstallTuningVehiclePart", action = "REPAIR", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = TUNING_PUSH },
    { class = "ISUninstallTuningVehiclePart", action = "SALVAGE", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = TUNING_PUSH },
    -- 動畫門（ATAISAnimatedPartOpen／Close.lua:37-46）：門 setOpen 後 transmitPartDoor
    { class = "ATAISAnimatedPartOpen", action = doorAction, vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "door" } },
    { class = "ATAISAnimatedPartClose", action = doorAction, vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = { "complete" }, push = { "door" } },
    -- 換塗裝（ISPaintBus.lua:31-35）
    { class = "ISPaintBus", action = "REPAIR", vehicleOf = ownVehicle, stages = { "complete" } },
    -- 油罐車與車之間抽油（TsarLiqudTanker_ISRefuelFromFuelTruck.lua:56-81）：兩台車的油量都改，油罐車放 also
    { class = "ISRefuelFromLiqudTanker", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = EARLY_STAGES,
      push = { "moddata" }, early = true, also = { { vehicleOf = partVehicle("tank"), partOf = partOf("tank"), action = "FUEL" } } },
    -- W900 油罐拖車加進別的車：兩台車的油量都改
    { class = "ISRefuelFromW900Cistern", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = EARLY_STAGES,
      push = { "moddata" }, early = true, also = { { vehicleOf = partVehicle("sourcePart"), partOf = partOf("sourcePart"), action = "FUEL" } } },
    -- 油罐／水罐抽進容器、從容器倒回罐裡，油罐灌進加油機，消防栓灌水罐
    { class = "ISTakeFluidFromW900Cistern", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = EARLY_STAGES,
      push = { "moddata", "can" }, early = true },
    { class = "ISFillW900CisternFromFluidContainer", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = EARLY_STAGES,
      push = { "moddata", "can" }, early = true },
    { class = "ISFillFuelPumpFromW900Cistern", action = "FUEL", vehicleOf = partVehicle("sourcePart"), partOf = partOf("sourcePart"),
      stages = EARLY_STAGES, push = { "moddata" }, early = true, pump = "fuelPump" },
    { class = "ISFillW900CisternFromHydrant", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = EARLY_STAGES,
      push = { "moddata" }, early = true },
    -- 加油機灌油罐：繼承原版 ISRefuelFromGasPump，結算方式相同
    { class = "ISRefuelW900CisternFromGasPump", action = "FUEL", vehicleOf = partVehicle("part"), partOf = partOf("part"), stages = EARLY_STAGES,
      push = { "moddata" }, early = true, pump = "fuelStation" },
    -- 收音機（RadioCom/ISRadioAction.lua）：42.21 起 NetTimedAction，伺服器只在 complete 裝／拆耳機（拆下的交給執行者）。
    -- 車上收音機的 device 是 VehiclePart；手持或擺在地上的收音機（InventoryItem／IsoObject）不是車 → 不受保護
    { class = "ISRadioAction", stages = { "complete" },
      action = function(a) return (a.mode == "AddHeadphones" or a.mode == "RemoveHeadphones") and { "CARGO" } or { "PASSENGER" } end,
      vehicleOf = function(a) return a.device ~= nil and instanceof(a.device, "VehiclePart") and a.device:getVehicle() or nil end,
      partOf = function(a) return a.device ~= nil and instanceof(a.device, "VehiclePart") and a.device or nil end },
    -- 收音機的 CD／錄影帶（TimedActions/ISDeviceMediaAction.lua:13-32）：伺服器在 complete 把媒體交給執行者或放進裝置。
    -- 實際被改的裝置是 new 時由 parameter 解出、存在 deviceData 的那一個（:38-47；之後不再查格子，車開走了也一樣），
    -- 所以目標看 deviceData:getParent()（DeviceData.java:210-212；車上收音機＝VehiclePart，VehiclePart.java:732-764），
    -- 不看 parameter 的格子現在壓著哪台車。手持或擺在地上的裝置不是車 → 照原版
    { class = "ISDeviceMediaAction", action = "CARGO", stages = { "complete" },
      vehicleOf = function(a) local part = mediaPart(a); return part and part:getVehicle() or nil end, partOf = mediaPart },
}

local byClass = {}
for _, spec in ipairs(MVM.ADAPTERS) do byClass[spec.class] = spec end

local function valid(spec)
    return type(spec) == "table" and type(spec.class) == "string" and type(spec.vehicleOf) == "function"
        and (type(spec.action) == "function" or MVM.ACTIONS[spec.action] ~= nil)
        and type(spec.stages) == "table" and #spec.stages > 0
end

-- 公開：第三方在 client 與 server 都登記同一份 spec（class 名稱、requiredAction、vehicleOf、partOf、stages；
-- 選填 also＝{ { vehicleOf, action, partOf }, … } 同一動作要一併檢查的其他車；partOf 選填，拒絕後把那個零件的量也推回）
function MinidoracatVehicleManagerAPI.registerActionAdapter(spec)
    if not valid(spec) then
        MVM.log("registerActionAdapter rejected: need class, action, vehicleOf, stages")
        return false
    end
    if byClass[spec.class] == nil then MVM.ADAPTERS[#MVM.ADAPTERS + 1] = spec end
    byClass[spec.class] = spec
    return true
end

function MVM.adapterFor(className) return byClass[className] end

-- 所需 action 一律回傳清單（門依角色可接受多種）
function MVM.requiredActions(spec, action)
    local r = spec.action
    if type(r) == "function" then r = r(action) end
    if type(r) == "string" then return { r } end
    return r
end

-- 車上物品容器要的動作碼（玩家端物品欄 MVM.storageAllowed 與伺服器的 Trucksmith 遠距搬運 G.wrapFarMove 共用）：
-- 只管有物品容器的零件（油箱、輪胎回 nil）；座位與置物箱要 PASSENGER，其餘（後車廂、車斗、拖車、MOD 貨箱）要 CARGO
function MVM.containerAction(part)
    if part == nil or part:getItemContainer() == nil then return nil end
    if part:getContainerSeatNumber() >= 0 or part:getId() == "GloveBox" then return "PASSENGER" end
    return "CARGO"
end

for _, spec in ipairs(BUILTIN) do MinidoracatVehicleManagerAPI.registerActionAdapter(spec) end
