-- MinidoracatVehicleManager 共用常數與公開 API 表（client／server 都載入）。
-- 權威判定只在 server（OwnershipSystem 會把 canUse 換成真正的實作）；client 的 canUse 只看自己的投影快取，供選單置灰。
MinidoracatVehicleManager = MinidoracatVehicleManager or {}
local MVM = MinidoracatVehicleManager

MVM.MODULE = "MinidoracatVehicleManager"
MVM.PROTOCOL = 1
MVM.LOG_PREFIX = "[MinidoracatVehicleManagerFor42] "
-- Economy 選用整合（付費名額）：來源與產品 id，server 註冊與 client 查詢共用同一組字串。
-- ECON_PRODUCT＝綁定名額、GUARD_PRODUCT＝停車保全名額；PRODUCTS 是名額視窗與設定視窗的分頁順序
MVM.ECON_SOURCE = "MinidoracatVehicleManagerFor42"
MVM.ECON_PRODUCT = "vehicle_slot"
MVM.GUARD_PRODUCT = "guard_slot"
MVM.PRODUCTS = { MVM.ECON_PRODUCT, MVM.GUARD_PRODUCT }
-- 停車保全模式（沙盒 ParkedGuard）：OFF＝關閉、ALL＝所有綁定的車、SLOTS＝依保全名額（車主逐台開啟）
MVM.GUARD = { OFF = 1, ALL = 2, SLOTS = 3 }
-- 車主通知紀錄（server Notices.lua）：每人保留最近幾則、幾天內；車隊視窗「紀錄」分頁的說明也用這兩個數
MVM.NOTICE_MAX = 50
MVM.NOTICE_KEEP_DAYS = 30
-- 付費名額方案 12 欄，設定檔（paid-slots.json）的順序：key＝Economy 方案欄位（翻譯 IGUI_MVM_Paid_Name_<key>），
-- file＝設定檔鍵（群組.鍵），kind＝bool／int／currency。server 讀寫設定檔與 client 設定視窗共用這一份
MVM.PAID_FIELDS = {
    { key = "permanentEnabled", file = "buy.enabled", kind = "bool" },
    { key = "permanentPrice", file = "buy.price", kind = "int" },
    { key = "permanentCurrency", file = "buy.currency", kind = "currency" },
    { key = "permanentLimit", file = "buy.limit", kind = "int" },
    { key = "rentalEnabled", file = "rent.enabled", kind = "bool" },
    { key = "rentalPrice", file = "rent.price", kind = "int" },
    { key = "rentalCurrency", file = "rent.currency", kind = "currency" },
    { key = "rentalLimit", file = "rent.limit", kind = "int" },
    { key = "rentalDays", file = "rent.days", kind = "int" },
    { key = "graceHours", file = "rent.graceHours", kind = "int" },
    { key = "reminderHours", file = "rent.reminderHours", kind = "int" },
    { key = "autoRenewAllowed", file = "rent.autoRenew", kind = "bool" },
}

-- Lua 5.1／Kahlua 沒有位元運算：每個 action 是 2 的冪，以整數除法測位
MVM.ACTIONS = { PASSENGER = 1, DRIVE = 2, CARGO = 4, FUEL = 8, REPAIR = 16, SALVAGE = 32, TOW = 64, TRACK = 128, MANAGE = 256 }
MVM.SHAREABLE_MASK = 255 -- MANAGE 永不可分享
-- 公開分享（所有人）只開放搭乘、駕駛、置物、加油、修理（＝前五個位元）：位置會讓全服看到車在哪；拖曳含把車裝上
-- 別人的拖車載走，且 MSW 的名單沒有「所有人」（ClaimTags）；拆解沒有公開的用途
MVM.PUBLIC_MASK = 31
MVM.ACTION_ORDER = { "PASSENGER", "DRIVE", "CARGO", "FUEL", "REPAIR", "SALVAGE", "TOW", "TRACK", "MANAGE" }

function MVM.log(msg) print(MVM.LOG_PREFIX .. tostring(msg)) end

-- t 距 at 不到 ms 毫秒；at 為 nil 或 t 早於 at 都算「已過」。getTimestampMs 是牆上時鐘（System.currentTimeMillis），
-- 系統時鐘往回調時 t - at 是負的：「ms 內不再做」的節流與視窗只寫 t - at < ms 會卡到時鐘追回來，要用這個判斷。
-- 有效期限（過了才失效或釋放：intent、claim 嘗試、KEYID_TOW 接續、閒置釋放、紀錄保留）不用它：往回跳只會延長，
-- 改用 not MVM.recent 反而在時間往回調時立刻全部到期
function MVM.recent(t, at, ms) return at ~= nil and t >= at and t - at < ms end

function MVM.hasBit(bits, bit)
    if type(bits) ~= "number" or type(bit) ~= "number" then return false end
    return math.floor(bits / bit) % 2 == 1
end

-- 有限整數判定（NaN／±Inf／小數皆否）
function MVM.isInt(n)
    return type(n) == "number" and n * 0 == 0 and n == math.floor(n)
end

-- action bits 必須是 0..SHAREABLE_MASK 的整數
function MVM.validShareBits(bits)
    return MVM.isInt(bits) and bits >= 0 and bits <= MVM.SHAREABLE_MASK
end

function MVM.validPublicBits(bits)
    return MVM.isInt(bits) and bits >= 0 and bits <= MVM.PUBLIC_MASK
end

-- 能裝載其他車的載具：MSW 多槽拖車（零件 ATAMultiSlotWrecker，MSW_ISVehicleMenu.lua:43-46）或 Autotsar 拖吊車／拖車
-- （ATAVehicleWrecker／ATA2VehicleWrecker，ATA_ISVehicleMenu.lua:25-26）。綁定確認視窗用來提示「載綁定車的拖車也要綁定」
local CARRIER_PARTS = { "ATAMultiSlotWrecker", "ATAVehicleWrecker", "ATA2VehicleWrecker" }
function MVM.isCarrier(vehicle)
    if vehicle == nil then return false end
    for _, id in ipairs(CARRIER_PARTS) do
        if vehicle:getPartById(id) ~= nil then return true end
    end
    return false
end

-- 拖車 MOD 自己記的載貨（防火牆上線前裝的、沒綁定的車也在內），伺服器送到客戶端的零件資料就看得到：Autotsar 吊車裝車時放
-- 零件物品並記 scriptName（ATAISLoadVehicle.lua:354-355、:395-396，transmitPartModData :502），卸車拿掉物品
-- （ATAISLaunchVehicle.lua:96）。第二型卸車另清 scriptName（:550），還原只讀 scriptName 與零件資料（:54-66、:92），所以只看
-- scriptName：物品不見了，車還在上面；第一型卸車留著 scriptName，只能看物品。MSW 多槽的 msw.slots（MSW_Common_Commands.lua:1325-1329，
-- 卸車 :2427 清掉該槽）。管理頁刪車、移除整台車與 VRO 整車拆解共用
function MVM.carriesVehicle(v)
    local part = v:getPartById("ATAVehicleWrecker")
    if part and part:getInventoryItem() ~= nil and part:hasModData() and rawget(part:getModData(), "scriptName") ~= nil then return true end
    part = v:getPartById("ATA2VehicleWrecker")
    if part and part:hasModData() and rawget(part:getModData(), "scriptName") ~= nil then return true end
    part = v:getPartById("ATAMultiSlotWrecker")
    local msw = part and part:hasModData() and rawget(part:getModData(), "msw") or nil
    local slots = type(msw) == "table" and rawget(msw, "slots") or nil
    if type(slots) == "table" then
        for _ in pairs(slots) do return true end
    end
    return false
end

-- 穩定合併排序（家族禁用 table.sort）：依 keys[item]（字串或數字）由小到大；車隊清單與伺服器匯出共用
function MVM.sortByKey(items, keys)
    local n = #items
    if n < 2 then return items end
    local src, dst, width = items, {}, 1
    while width < n do
        for lo = 1, n, width * 2 do
            local mid, hi = math.min(lo + width, n + 1), math.min(lo + width * 2, n + 1)
            local i, j, k = lo, mid, lo
            while k < hi do
                if i < mid and (j >= hi or keys[src[i]] <= keys[src[j]]) then dst[k] = src[i]; i = i + 1
                else dst[k] = src[j]; j = j + 1 end
                k = k + 1
            end
        end
        src, dst, width = dst, src, width * 2
    end
    return src
end

-- 兩組 action bits 的聯集（Kahlua 沒有位元運算）
function MVM.bitsOr(a, b)
    local out = 0
    for _, name in ipairs(MVM.ACTION_ORDER) do
        local bit = MVM.ACTIONS[name]
        if MVM.hasBit(a or 0, bit) or MVM.hasBit(b or 0, bit) then out = out + bit end
    end
    return out
end

-- DRIVE ⇒ PASSENGER；其餘互相獨立（§5.1）
function MVM.bitsAllow(bits, action)
    local bit = MVM.ACTIONS[action]
    if bit == nil then return false end
    if MVM.hasBit(bits, bit) then return true end
    return action == "PASSENGER" and MVM.hasBit(bits, MVM.ACTIONS.DRIVE)
end

function MVM.sandbox(name, default)
    local page = SandboxVars and SandboxVars.MinidoracatVehicleManager
    local v = page and page[name]
    if v == nil then return default end
    return v
end

-- 停車保全模式；沙盒值不是 1–3 時當成預設（所有綁定的車）
function MVM.guardMode()
    local m = MVM.sandbox("ParkedGuard", MVM.GUARD.ALL)
    if m ~= MVM.GUARD.OFF and m ~= MVM.GUARD.ALL and m ~= MVM.GUARD.SLOTS then return MVM.GUARD.ALL end
    return m
end

-- 每位玩家的免費保全名額（依保全名額模式；個人設定見伺服器 guardOverrides）
function MVM.guardSlotsDefault()
    local n = MVM.sandbox("GuardSlotsPerPlayer", 1)
    return MVM.isInt(n) and n >= 0 and n or 1
end

MinidoracatVehicleManagerAPI = MinidoracatVehicleManagerAPI or {}
local API = MinidoracatVehicleManagerAPI
API.apiVersion = 1

-- canUse(actor, vehicle, actionCode, context?) -> allowed, reasonCode
-- server：OwnershipSystem 載入時覆寫為權威實作。client：依投影快取回答，僅供 UX。
-- context.query = true：只問不做（顯示、輪詢、先問再決定），不記拒絕、不寫越權稽核；真的要替玩家動車時不要帶。
-- 陣營換領袖的暫停照樣會觸發（狀態收斂，不是紀錄）。context.silent = true 只省越權稽核
function API.canUse(actor, vehicle, actionCode, context)
    if MVM.ACTIONS[actionCode] == nil then return false, "UNKNOWN_ACTION" end
    if MVM.clientCanUse then return MVM.clientCanUse(actor, vehicle, actionCode) end
    return false, "NOT_READY"
end

-- client-only 摘要；server 端回 nil
function API.getLocalClaimProjection(playerNum, vehicle)
    if MVM.clientProjection then return MVM.clientProjection(playerNum, vehicle) end
    return nil
end

-- 另外幾個公開介面不在這裡定義（各在用得到的那一端；其他 MOD 用 type(...) == "function" 偵測）：
-- listOwned(playerNum) -> { { oid, script, name?, keyId?, x?, y?, z?, ageMs?, mine }, … } 或 nil（還沒收到車隊資料）
--   client only（Client.lua）：這位玩家車隊裡看得到的車，只供 UX。
-- canTrackKeyId(player, keyId, script?) -> allowed, reasonCode
--   server only（OwnershipSystem.lua）：用 keyId（給 script 時只看同車型）問 TRACK、不需要車子載入，規則同 canUse(…, "TRACK")；
--   沒綁定回 true, "UNCLAIMED"；不寫越權稽核，可以輪詢。
-- canTransferStored(player, stored) -> allowed, reasonCode／transferStored(stored, toPlayer, context?) -> result, reasonCode
--   server only（OwnershipSystem.lua）：收在別的 MOD 裡的車（stored＝{ script, keyId, parts＝{ [零件 id]＝零件 modData } }）換手；
--   契約見 README「給其他 MOD 的介面」。
-- MinidoracatVehicleManager.Parked.adjust(vehicle, partId, delta)
--   server only（ParkedGuard.lua）：別的 MOD 合法改了單一零件耐久之後呼叫，防破壞的基準只加 delta（有限整數，夾 0..100）；
--   契約見 README「給其他 MOD 的介面」。
