-- 每台車的地圖外觀（圖示＋顏色），只存在本機客戶端：純外觀、不影響權限，所以不進伺服器帳本與協定。
-- 本機 MinidoracatVehicleManager/appearance.txt，一列一台：oid<TAB>r<TAB>g<TAB>b<TAB>icon<TAB>size（色 0-255、大小為百分比）；
-- 另有一列 @miniLabels<TAB>0｜1（小地圖畫不畫車名，MiniMap 設定視窗的「車輛管理」分類）。
require "MinidoracatVehicleManager_Files"

local MVM = MinidoracatVehicleManager
local A = { prefs = nil, miniLabels = true }
MVM.Appearance = A

local FILE = "MinidoracatVehicleManager/appearance.txt"

-- 可選圖示（框架 rev 8 art icon key）；依車型自動挑預設
A.ICONS = { "carSedan", "carHatchback", "carSports", "carSuv", "carPickup", "carVan", "carStepVan", "carTruck",
    "carAmbulance", "carPolice", "carFiretruck", "carTrailer", "markerStar", "markerHeart", "markerFlag", "markerCrown" }
local VALID = {}
for _, k in ipairs(A.ICONS) do VALID[k] = true end

-- 地圖標記大小：百分比，對應 MiniMap marker scale（上限 2.5）；預設 175%（車型側視圖 20px 以上才分得清）
A.SIZE_MIN, A.SIZE_MAX, A.SIZE_STEP, A.DEFAULT_SIZE = 100, 250, 5, 175
local function clampSize(v)
    v = tonumber(v)
    if v == nil then return nil end
    return math.max(A.SIZE_MIN, math.min(A.SIZE_MAX, math.floor(v + 0.5)))
end
function A.scale(size) return (clampSize(size) or A.DEFAULT_SIZE) / 100 end

-- 預設色避開 MiniMap 一般載具的青色：自己的車金黃、分享給我的車紫
A.OWN = { r = 1, g = 0.76, b = 0.18 }
A.SHARED = { r = 0.78, g = 0.48, b = 1 }

-- 依 script 名稱猜車型（順序有意義：警車皮卡算警車、救護廂型車算救護車）
local RULES = { { "Trailer", "carTrailer" }, { "Ambulance", "carAmbulance" }, { "Police", "carPolice" },
    { "Fire", "carFiretruck" }, { "StepVan", "carStepVan" }, { "PickUp", "carPickup" }, { "Van", "carVan" },
    { "SUV", "carSuv" }, { "OffRoad", "carSuv" }, { "Sports", "carSports" }, { "SmallCar", "carHatchback" },
    { "Truck", "carTruck" } }
function A.iconFor(script)
    local s = tostring(script or "")
    for _, rule in ipairs(RULES) do
        if s:find(rule[1], 1, true) then return rule[2] end
    end
    return "carSedan"
end

local function parse(text)
    local data = { prefs = {} }
    if not text then return data end
    for line in MVM.Files.lines(text) do
        local labels = line:match("^@miniLabels\t([01])$")
        if labels then
            if data.labels ~= nil then return nil end
            data.labels = labels == "1"
        else
            local oid, cr, cg, cb, icon, tail = line:match("^([%w%-]+)\t([0-9]+)\t([0-9]+)\t([0-9]+)\t(%w*)(.*)$")
            if not oid or data.prefs[oid] or (icon ~= "" and not VALID[icon]) then return nil end
            local size = tail:match("^\t([0-9]+)$")
            if (tail ~= "" and not size) or tonumber(cr) > 255 or tonumber(cg) > 255 or tonumber(cb) > 255 then return nil end
            data.prefs[oid] = { r = tonumber(cr) / 255, g = tonumber(cg) / 255, b = tonumber(cb) / 255,
                icon = VALID[icon] and icon or nil, size = clampSize(size) }
        end
    end
    return data
end

local function load()
    local data, raw = MVM.Files.load(FILE, parse)
    if not data then
        if not A.blocked then MVM.log("Cannot load " .. MVM.Files.display(FILE) .. ": " .. tostring(raw)) end
        A.blocked = getTimestampMs()
        -- 寫入前的最後一份已確認偏好，不讓讀回失敗清掉其他車的設定。
        data = parse(A.raw)
    else
        if A.blocked then A.rev = (A.rev or 0) + 1 end
        A.blocked, A.raw = nil, raw
    end
    A.prefs, A.miniLabels = data.prefs, data.labels ~= false
    return not A.blocked
end

local function refresh()
    if not A.prefs or (A.blocked and not MVM.recent(getTimestampMs(), A.blocked, 10000)) then load() end
end

local function editable()
    if (A.prefs and not A.blocked) or load() then return true end
    MVM.notify(nil, getText("IGUI_MVM_Failed"), true)
    return false
end

local function save()
    local rows = { "@miniLabels\t" .. (A.miniLabels and "1" or "0") }
    for oid, p in pairs(A.prefs) do
        rows[#rows + 1] = oid .. "\t" .. math.floor(p.r * 255 + 0.5) .. "\t" .. math.floor(p.g * 255 + 0.5) .. "\t"
            .. math.floor(p.b * 255 + 0.5) .. "\t" .. (p.icon or "") .. "\t" .. (p.size or A.DEFAULT_SIZE)
    end
    local text = table.concat(rows, "\n", 1, #rows)
    if MVM.Files.save(FILE, text, A.raw) then
        A.raw = text
    else
        MVM.log("Cannot save " .. MVM.Files.display(FILE))
        MVM.notify(nil, getText("IGUI_MVM_Failed"), true)
        load()
    end
    A.rev = (A.rev or 0) + 1
end

-- 這列目前的外觀（有自訂用自訂，否則依角色與車型的預設）；回傳 color, icon, custom, size
function A.get(row)
    refresh()
    local p = A.prefs[row.oid]
    local color = p or (row.role == "OWNER" and A.OWN or A.SHARED)
    local icon = p and p.icon or A.iconFor(row.script)
    return color, icon, p ~= nil, p and p.size or A.DEFAULT_SIZE
end

-- ponytail: 已解除的車不自動清掉偏好，檔案只會慢慢變長；真的變大再依投影清理
function A.set(oid, color, icon, size)
    if not editable() then return end
    A.prefs[oid] = { r = color.r, g = color.g, b = color.b, icon = VALID[icon] and icon or nil, size = clampSize(size) }
    save()
end

function A.reset(oid)
    if not editable() then return end
    A.prefs[oid] = nil
    save()
end

-- 小地圖上的車名（世界地圖照常畫）：MiniMap 設定視窗的勾選框讀寫這兩個；改了就換 A.rev，provider 下一幀重建
function A.showMiniLabels()
    refresh()
    return A.miniLabels
end

function A.setMiniLabels(on)
    if not editable() then return end
    A.miniLabels = on == true
    save()
end

function A._resetForTests() A.prefs, A.rev, A.blocked, A.raw, A.miniLabels = nil, nil, nil, nil, true end
