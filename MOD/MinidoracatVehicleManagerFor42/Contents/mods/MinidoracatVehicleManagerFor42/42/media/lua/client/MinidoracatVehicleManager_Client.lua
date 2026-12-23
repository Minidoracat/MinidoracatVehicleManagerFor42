-- Client：只表達意圖、快取自己收到的投影（§6.2）。沒有 ledger，UI 狀態一律等 server ACK／delta。
-- v1 只支援本機第一位玩家（計畫 §21 gate 16 關閉）：其他 slot 不顯示選單、不送命令。
require "MinidoracatVehicleManager_API"
require "TimedActions/ISBaseTimedAction"

local MVM = MinidoracatVehicleManager
local C = { buckets = {}, pending = {}, protocolMismatch = false }
MVM.Client = C

-- 框架（MinidoracatUIFor42）的 facade；mod.info require= 保證存在，版本與能力逐項探測
local function ui()
    if not (MinidoracatUI and MinidoracatUI.v1) then pcall(require, "MinidoracatUI/V1") end
    local UI = MinidoracatUI and MinidoracatUI.v1
    if UI and UI.API_MAJOR == 1 then return UI end
    return nil
end
MVM.ui = ui

-- 更新概要（框架 rev 24，WhatsNew）：玩家更新後第一次進遊戲，右上角跳一則本版重點。發布列車的 ready 用 regex
-- 讀這段：四欄寫字面字串、一欄一行；發版寫了新概要才把 since 改成本版（家族 conventions.md「遊戲內更新概要」）。
pcall(require, "MinidoracatUI/WhatsNew")
do
    local UI = ui()
    if UI and type(UI.API_REVISION) == "number" and UI.API_REVISION >= 24
        and UI.CAPABILITIES and UI.CAPABILITIES.whatsNew and UI.WhatsNew then
        UI.WhatsNew.register({
            modId = "MinidoracatVehicleManagerFor42",
            since = "0.20.4",
            name = "IGUI_MVM_SourceName",
            text = "IGUI_MVM_WhatsNew",
        })
    end
end

-- 玩家通知走框架 Toast；只有能力缺席（離線 harness、舊框架）才退回原版頭頂文字。錯誤停留久一點（含怎麼辦，要讀得完）。
-- 最多 4 行：Toast 寬度固定（文字 284px），英文「發生什麼＋怎麼辦」一行約 36 字，3 行會把怎麼辦截成省略號（E2E admin-layout toasts）
-- 車隊視窗開著時通知讓開（框架 rev 12 避開區，Toast 每幀問一次矩形）：錯誤通知停 8 秒，常常蓋到剛打開的視窗右上角
local toastColors = nil
local BAD_HOLD_MS = 8000
local avoidSet = false
-- 同一句還掛在畫面上（停留時間內）就不再疊一張：連續揮擊、連點被擋的動作時，通知會疊成一排蓋住小地圖（E2E guard-mp）
local lastToast, lastToastAt = nil, 0
local GOOD_HOLD_MS = 3000
local function fleetRect()
    local f = MVM.FleetWindow and MVM.FleetWindow.instance
    local w = f and f.win
    if w ~= nil and w:getIsVisible() then return w:getAbsoluteX(), w:getAbsoluteY(), w.width, w.height end
    return nil
end
-- 通知最多幾行：被擋提示含車主帳號（最長 32 字）＋管理員提示，長譯文在 300 寬要 5–6 行（E2E ui-tour 第 7 步照這個值量）
MVM.NOTIFY_LINES = 6
-- 選填 bad＝true：錯誤配色；fresh＝true：不套同句去重（伺服器確認的成功，每筆都是不同的請求）
-- 兩個都用 ... 接：vararg 函式沒傳的固定參數 Kahlua 不補 nil
function MVM.notify(player, text, ...)
    local bad, fresh = ...
    local UI = ui()
    if UI and UI.CAPABILITIES.toast and UI.Toast then
        if toastColors == nil then
            local c = UI.Theme.create().colors
            toastColors = { good = { border = c.accent, text = c.text }, bad = { border = c.errorText, text = c.text } }
        end
        if not avoidSet and (UI.API_REVISION or 0) >= 12 and UI.CAPABILITIES.toastAvoid then
            avoidSet = pcall(UI.Toast.setAvoid, "MinidoracatVehicleManagerFor42", fleetRect)
        end
        local now = getTimestampMs()
        if not fresh and text == lastToast and now - lastToastAt < (bad and BAD_HOLD_MS or GOOD_HOLD_MS) then return end
        lastToast, lastToastAt = text, now
        UI.Toast.show({ message = text, colors = bad and toastColors.bad or toastColors.good, maxLines = MVM.NOTIFY_LINES,
            holdMs = bad and BAD_HOLD_MS or nil })
    elseif player then
        if bad then HaloTextHelper.addBadText(player, text) else HaloTextHelper.addGoodText(player, text) end
    end
end

local WITNESS_KEY = "MinidoracatVehicleManager"

local function principal(playerNum)
    local p = getSpecificPlayer(playerNum)
    if p == nil then return nil end
    if isClient() then return p:getUsername() end
    return "local:" .. tostring(playerNum)
end

local function bucket(who)
    local b = C.buckets[who]
    if b == nil then b = { rows = {} }; C.buckets[who] = b end
    return b
end

-- 回傳是否送出：協定不符時不送、onAck 永遠不會被呼叫，等回覆的呼叫端要自己收掉忙碌狀態
function C.request(player, command, args, onAck)
    if C.protocolMismatch then
        MVM.notify(player, getText("IGUI_MVM_ProtocolMismatch"), true)
        return false
    end
    args = args or {}
    args.protocol = MVM.PROTOCOL
    if command ~= "fleetSubscribe" and command ~= "fleetResync" and command ~= "adminList" then
        args.requestId = getRandomUUID()
        C.pending[args.requestId] = onAck or true
    end
    sendClientCommand(player, MVM.MODULE, command, args)
    return true
end

local function resync(who)
    local p = getSpecificPlayer(0)
    if p and principal(0) == who then C.request(p, "fleetResync", {}) end
end

-- 失敗原因：有譯文用譯文；沒有就用不帶代碼的通用說明（含下一步），代碼寫進客戶端 log 供回報。通知與車隊視窗共用。
-- reasonTextFor 另把 arg 填進譯文的 %1（例：刪車被擋時房裡那位玩家的帳號），沒有就傳 nil
function MVM.reasonTextFor(reason, arg)
    local key = "IGUI_MVM_Reason_" .. tostring(reason)
    local t = arg ~= nil and getText(key, tostring(arg)) or getText(key)
    if t ~= key then return t end
    MVM.log("no translation for reason " .. tostring(reason))
    return getText("IGUI_MVM_Failed")
end
function MVM.reasonText(reason) return MVM.reasonTextFor(reason, nil) end

-- 年月日時分（玩家電腦的時區）：PZCalendar＝Java Calendar.getInstance()（PZCalendar.java:14-15，LuaManager 有 expose）；
-- Kahlua 的 os.date 固定 UTC（OsLib.java:331），只在沒有 PZCalendar 的離線環境退回
function MVM.localTime(ms)
    if PZCalendar then
        local cal = PZCalendar.getInstance()
        cal:setTimeInMillis(ms)
        return cal:get(1), cal:get(2) + 1, cal:get(5), cal:get(11), cal:get(12)
    end
    local t = os.date("*t", math.floor(ms / 1000))
    return t.year, t.month, t.day, t.hour, t.min
end

-- 日期＋時間：日期排列跟著語系（IGUI_MVM_Date：%1 年、%2 月、%3 日），時間 24 小時制，月日時分補零
local function two(n) return (n < 10 and "0" or "") .. n end
function MVM.dateTimeText(ms)
    local y, m, d, h, mi = MVM.localTime(ms)
    return getText("IGUI_MVM_Date", y, two(m), two(d)) .. " " .. two(h) .. ":" .. two(mi)
end

-- 投影或越權狀態變了：清見證快取、重列物品欄的車上容器（ISInventoryPage.lua:1330 dirtyUI 對每位本機玩家 refreshBackpacks）
local witnessCache, witnessCacheAt = {}, 0
local function accessChanged()
    witnessCache = {}
    if ISInventoryPage and ISInventoryPage.dirtyUI then ISInventoryPage.dirtyUI() end
end

-- 伺服器存好新的沙盒選項（全服預設名額、閒置天數、停車保全模式、保全名額）後通知（沒有原版 Lua 廣播）：本機沙盒選項跟著改並投影到 SandboxVars，
-- 否則之後從原版沙盒 UI 存檔會把舊值整份送回伺服器（GameServer.java:1732-1746）。不是整數的欄位不動
local SYNCED = { claimsPerPlayer = "MinidoracatVehicleManager.ClaimsPerPlayer",
    releaseDays = "MinidoracatVehicleManager.InactivityReleaseDays",
    parkedGuard = "MinidoracatVehicleManager.ParkedGuard",
    guardSlots = "MinidoracatVehicleManager.GuardSlotsPerPlayer" }
local function syncSandbox(payload)
    local opts, any = getSandboxOptions(), false
    for key, option in pairs(SYNCED) do
        if MVM.isInt(payload[key]) then opts:set(option, payload[key]); any = true end
    end
    if any then opts:toLua() end
end

-- 管理員總表分段（Server.lua S.sendAdminParts：引擎送出緩衝區固定 1 MB）。同一 id 收齊全部段才一次回傳 meta（第 1 段）
-- 與合併後的 rows／players；新 id 丟掉舊的未完成段；欄位不對、缺段都不回傳，不套用半套資料
local function adminParts(b, payload)
    local id, part, parts = payload.id, payload.part, payload.parts
    if type(id) ~= "string" or not MVM.isInt(parts) or parts < 1 or not MVM.isInt(part) or part < 1 or part > parts then return nil end
    local pend = b.adminPending
    if pend == nil or pend.id ~= id or pend.parts ~= parts then
        pend = { id = id, parts = parts, got = {}, n = 0 }
        b.adminPending = pend
    end
    if pend.got[part] == nil then pend.n = pend.n + 1 end
    pend.got[part] = payload
    if pend.n < parts then return nil end
    b.adminPending = nil
    local rows, players = {}, {}
    for i = 1, parts do
        for _, row in ipairs(pend.got[i].rows or {}) do rows[#rows + 1] = row end
        for _, pl in ipairs(pend.got[i].players or {}) do players[#players + 1] = pl end
    end
    return pend.got[1], rows, players
end

-- server → client（MP 經 OnServerCommand；SP 由 server adapter 直接呼叫）
function MVM.clientReceive(command, payload)
    if type(payload) ~= "table" or type(payload.to) ~= "string" then return end
    local b = bucket(payload.to)
    if command == "mutationAck" and payload.identityDenied then
        local mine = principal(0) == payload.to
        b = { rows = {}, rev = b.rev, denied = payload.reason }
        C.buckets[payload.to] = b
        if mine then
            C.pending, C.noticeHinted = {}, nil
            local paid = MVM.PaidSlotsWindow
            if paid then
                for _, w in pairs(paid.instances) do
                    w.busy, w.data, w.base, w.draft, w.review, w.opener = nil, nil, nil, nil, nil, nil
                    w.opened = (w.opened or 0) + 1
                    w.win:setVisible(false)
                end
            end
            local billing = MVM.BillingWindow
            if billing and billing.shell then
                billing.shell.win:setVisible(false)
                for _, w in pairs(billing.instances) do
                    w.requested, w.dirty, w.sheet, w.env, w.quota, w.admin = false, true, nil, nil, nil, nil
                    w.busy, w.order, w.message, w.stateError = nil, nil, nil, nil
                end
            end
            C.identityEpoch = (C.identityEpoch or 0) + 1
            MVM.notify(getSpecificPlayer(0), MVM.reasonText(payload.reason), true)
        end
        accessChanged()
    elseif command == "fleetSnapshot" then
        b.denied = nil
        b.streamId, b.seq, b.rows, b.track = payload.streamId, payload.seq, {}, {}
        for _, row in ipairs(payload.rows or {}) do b.rows[row.oid] = row end
        b.quotaUsed, b.quotaLimit, b.quota, b.status = payload.quotaUsed, payload.quotaLimit, payload.quota, payload.status
        b.pub, b.releaseDays = type(payload.pub) == "table" and payload.pub or {}, payload.releaseDays
        b.guard = type(payload.guard) == "table" and payload.guard or nil -- 停車保全模式與保全名額（MVM.Parked.counts）
        -- 陣營分享暫停中、分享給我的車（只有陣營名與 oid）：「分享給我」的暫停提示列、上車被擋時說清楚原因
        b.factionPaused, b.pausedOids = {}, {}
        for _, g in ipairs(type(payload.factionPaused) == "table" and payload.factionPaused or {}) do
            if type(g) == "table" and type(g.name) == "string" and type(g.oids) == "table" then
                b.factionPaused[#b.factionPaused + 1] = g
                for _, oid in ipairs(g.oids) do b.pausedOids[oid] = g.name end
            end
        end
        -- 通知紀錄（舊到新）與已讀到的時間；登入後第一份快照有離線時的通知就提示一次，
        -- 自己有被租用名額鎖住的車（RentLock）再各提醒一則，寫台數、最早的截止與怎麼恢復：[1] 寬限中（續租就解鎖）、
        -- [2] 保留中（租約已結束）。從列算、不寫通知紀錄：保留期可以比紀錄留得久
        b.notices = type(payload.notices) == "table" and payload.notices or {}
        b.noticeRead = MVM.isInt(payload.noticeRead) and payload.noticeRead or 0
        if not C.noticeHinted and principal(0) == payload.to then
            C.noticeHinted = true
            local n, p = MVM.noticeUnread(b), getSpecificPlayer(0)
            if n > 0 and p then MVM.notify(p, getText("IGUI_MVM_Notice_Offline", n), true) end
            local count, first = { 0, 0 }, {}
            for _, row in pairs(b.rows) do
                local i = row.lockKeepUntilMs and 2 or 1
                local at = row.role == "OWNER" and (row.lockKeepUntilMs or row.lockUntilMs)
                if at then
                    count[i] = count[i] + 1
                    if first[i] == nil or at < first[i] then first[i] = at end
                end
            end
            for i, key in ipairs({ "IGUI_MVM_Rent_Locked", "IGUI_MVM_Rent_Kept" }) do
                if count[i] > 0 and p then MVM.notify(p, getText(key, count[i], MVM.dateTimeText(first[i])), true) end
            end
        end
    elseif command == "publicDelta" then
        if type(payload.oid) ~= "string" then return end
        b.pub = b.pub or {}
        b.pub[payload.oid] = MVM.isInt(payload.bits) and payload.bits > 0 and payload.bits or nil
    elseif command == "fleetDelta" then
        -- 跳號或換 stream：丟棄並要求完整快照（keyed replace，不 append）
        if b.streamId ~= payload.streamId or payload.seq ~= (b.seq or -1) + 1 then return resync(payload.to) end
        b.seq = payload.seq
        for _, oid in ipairs(payload.removes or {}) do b.rows[oid] = nil end
        for _, row in ipairs(payload.upserts or {}) do b.rows[row.oid] = row end
        if MVM.isInt(payload.quotaUsed) then
            b.quotaUsed = payload.quotaUsed
            if b.quota then b.quota.used = payload.quotaUsed end
        end
    elseif command == "mutationAck" then
        if payload.reason == "PROTOCOL_MISMATCH" then
            C.protocolMismatch = true
        end
        local cb = C.pending[payload.requestId]
        if payload.requestId ~= nil then C.pending[payload.requestId] = nil end
        if type(cb) == "function" then cb(payload) end
        local p = getSpecificPlayer(0)
        local mine = p ~= nil and principal(0) == payload.to
        if mine and not payload.ok then
            MVM.notify(p, MVM.reasonTextFor(payload.reason, payload.occupant), true)
        end
        if payload.requestKind == "setAdminOverride" and payload.ok then
            b.adminOverride = payload.enabled == true
            if mine then MVM.notify(p, getText(b.adminOverride and "IGUI_MVM_Override_OnToast" or "IGUI_MVM_Override_OffToast"), b.adminOverride) end
            accessChanged()
        end
        MVM.log("ack " .. tostring(payload.requestKind) .. " ok=" .. tostring(payload.ok) .. " reason=" .. tostring(payload.reason))
    elseif command == "trackDelta" then
        -- 即時位置只存最新值；是否顯示仍以列的 TRACK 權限為準（撤權後列消失，位置自然不再用）
        if type(payload.oid) ~= "string" then return end
        b.track = b.track or {}
        b.track[payload.oid] = { x = payload.x, y = payload.y, z = payload.z, t = payload.t }
    elseif command == "adminSnapshot" then
        local meta, rows, players = adminParts(b, payload)
        if meta == nil then return end
        local ok = meta.ok == true
        b.admin = ok and rows or nil
        b.adminPlayers = ok and players or nil
        b.adminDefaultQuota = ok and meta.defaultQuota or nil
        b.adminReleaseDays = ok and meta.releaseDays or nil
        b.adminGuardMode = ok and meta.guardMode or nil
        b.adminGuardSlots = ok and meta.guardSlots or nil
        b.migrationAvailable = ok and meta.migrationAvailable == true
        b.adminOverride = ok and meta.override == true
    elseif command == "sandboxSync" then
        local ok, err = pcall(syncSandbox, payload)
        if not ok then MVM.log("sandbox sync failed: " .. tostring(err)) end
    elseif MVM.clientHandlers and MVM.clientHandlers[command] then
        MVM.clientHandlers[command](payload)
    end
    b.rev = (b.rev or 0) + 1
    if command == "fleetSnapshot" or command == "fleetDelta" or command == "adminSnapshot" or command == "publicDelta" then accessChanged() end
    if MVM.onFleetChanged and command ~= "trackDelta" then MVM.onFleetChanged(payload.to, command, payload) end
end

Events.OnServerCommand.Add(function(module, command, args)
    if module == MVM.MODULE then MVM.clientReceive(command, args) end
end)

-- 伺服器通知（停車保全、租用名額到期）的文字：譯文參數只放有的、依序是車名、對方帳號、數量、日期時間（本機時區）。
-- 車名先找自己車隊的列（同車隊視窗的名稱），車已不在車隊時用紀錄當下記的車名／車型，都沒有用 IGUI_MVM_FloatFallback。
-- 同一台車短時間內重複的通知伺服器會併成一則（c 次）。即時通知與車隊視窗「紀錄」分頁共用
function MVM.noticeText(b, e)
    local args = {}
    if type(e.oid) == "string" then
        local F, row = MVM.FleetUI, b and b.rows and b.rows[e.oid]
        if row == nil and (e.name or e.script) then row = { name = e.name or "", script = e.script } end
        args[#args + 1] = row and F and F.displayName(row) or getText("IGUI_MVM_FloatFallback")
    end
    if type(e.who) == "string" then args[#args + 1] = e.who end
    if MVM.isInt(e.n) then args[#args + 1] = e.n end
    if type(e.at) == "number" then args[#args + 1] = MVM.dateTimeText(e.at) end
    local s = getText(e.key, args[1], args[2], args[3], args[4])
    if MVM.isInt(e.c) and e.c > 1 then s = s .. getText("IGUI_MVM_Notice_Times", e.c) end
    return s
end

-- 未讀＝車主不在線時記下（live=false）、比已讀時間新的通知；在線時跳過的即時通知不算
function MVM.noticeUnread(b)
    local n = 0
    for _, e in ipairs(b and b.notices or {}) do
        if not e.live and (e.t or 0) > (b.noticeRead or 0) then n = n + 1 end
    end
    return n
end

function MVM.noticeUnreadLocal()
    local who = principal(0)
    return who and MVM.noticeUnread(C.buckets[who]) or 0
end

-- 即時通知：跳通知，並把同一則（伺服器的編號）寫進紀錄：合併的更新原本那則，新的接在最後
MVM.clientHandlers = MVM.clientHandlers or {}
MVM.clientHandlers.notice = function(payload)
    local p = getSpecificPlayer(0)
    if p == nil or principal(0) ~= payload.to or type(payload.key) ~= "string" then return end
    local b = bucket(payload.to)
    local e = { id = payload.id, t = payload.t, key = payload.key, oid = payload.oid, who = payload.who, n = payload.n,
        at = payload.atMs, bad = payload.bad == true, live = payload.live ~= false, c = payload.c, name = payload.name,
        script = payload.script }
    if MVM.isInt(e.id) then
        b.notices = b.notices or {}
        local at = #b.notices + 1
        for i, old in ipairs(b.notices) do if old.id == e.id then at = i end end
        b.notices[at] = e
    end
    MVM.notify(p, MVM.noticeText(b, e), e.bad)
end

-- 車上的零件見證給 oid（對到自己的投影列）與 owner（車主帳號，只供右鍵顯示，授權由伺服器查帳本）；
-- 他人的車只知道「已被綁定」、車主是誰，以及公開表裡的公開動作。
-- 宿主可能是任一零件（server 找不到 Engine 等時用第 0 個），要掃全部零件（≤128 個）。
-- 物品欄刷新時每個車上容器都會問一次（canAccessContainer），所以每台車的結果快取 1 秒；投影變動時整批清掉
local WITNESS_TTL_MS = 1000
local function scanWitness(vehicle)
    for i = 0, vehicle:getPartCount() - 1 do
        local part = vehicle:getPartByIndex(i)
        if part and part:hasModData() then
            local w = rawget(part:getModData(), WITNESS_KEY)
            if type(w) == "table" and type(w.oid) == "string" then return w end
        end
    end
    return nil
end

local function witnessOf(vehicle)
    local now = getTimestampMs()
    if now - witnessCacheAt > WITNESS_TTL_MS then witnessCache, witnessCacheAt = {}, now end
    local hit = witnessCache[vehicle]
    if hit ~= nil then return hit or nil end
    local w = scanWitness(vehicle)
    witnessCache[vehicle] = w or false
    return w
end

-- 這台車的見證下次重讀：快取可能還是 1 秒內綁定前的（拆解偵測到載貨、要決定提示時用）
function MVM.forgetWitness(vehicle) witnessCache[vehicle] = nil end

-- 這台車公開給所有人的動作（伺服器公開表；沒有＝0）
function MVM.clientPublicBits(playerNum, oid)
    local who = principal(playerNum)
    local b = who and C.buckets[who]
    return b and b.pub and b.pub[oid] or 0
end

function MVM.clientProjection(playerNum, vehicle)
    local who = principal(playerNum)
    if who == nil or vehicle == nil then return nil end
    local w = witnessOf(vehicle)
    if w == nil then return nil end
    local row = bucket(who).rows[w.oid]
    return row or { oid = w.oid, role = "OTHER", owner = type(w.owner) == "string" and w.owner or nil,
        publicBits = MVM.clientPublicBits(playerNum, w.oid) }
end

-- 其他 MOD 用（例 Tesla 手機 App 的車輛清單）：這位玩家車隊裡看得到、還沒結束的車（自己綁的＋分享給他的），
-- 只讀已收到的車隊資料、不另外問伺服器，只供 UX（授權照舊由伺服器判）。位置只給車主與有 TRACK 的人（同小地圖車標）：
-- 10 秒內的即時位置優先，否則最後已知位置；ageMs＝位置多舊。還沒收到車隊資料回 nil
local LIVE_MS = 10000
local ENDED = { RELEASED = true, ORPHANED = true, DESTROYED = true }
function MinidoracatVehicleManagerAPI.listOwned(playerNum)
    local who = principal(playerNum or 0)
    local b = who and C.buckets[who]
    if b == nil or b.streamId == nil then return nil end
    local now, out = getTimestampMs(), {}
    for oid, row in pairs(b.rows) do
        if not ENDED[row.state] then
            local mine = row.role == "OWNER"
            local x, y, z, t
            if mine or MVM.bitsAllow(row.myBits or 0, "TRACK") then
                local live = b.track and b.track[oid]
                if live and now - live.t <= LIVE_MS then x, y, z, t = live.x, live.y, live.z, live.t
                elseif row.lastKnownX then x, y, z, t = row.lastKnownX, row.lastKnownY, row.lastKnownZ, row.lastKnownAtMs end
            end
            out[#out + 1] = { oid = oid, script = row.script, name = row.name ~= "" and row.name or nil, keyId = row.keyId,
                x = x, y = y, z = z, ageMs = MVM.isInt(t) and t > 0 and math.max(0, now - t) or nil, mine = mine }
        end
    end
    return out
end

-- 本機玩家在 server 開著管理員越權（adminSnapshot 與 setAdminOverride ACK；重新登入後 client 狀態也歸零）
function MVM.clientOverride(playerNum)
    local who = principal(playerNum or 0)
    local b = who and C.buckets[who]
    return b ~= nil and b.adminOverride == true and MVM.clientIsAdmin(getSpecificPlayer(playerNum or 0))
end

-- 與 server 的 O.canUse 同順序：車主 → 分享／公開（MANAGE 除外）→ 越權；QUARANTINED 只有越權能用
function MVM.clientCanUse(actor, vehicle, action)
    local n = actor:getPlayerNum()
    local row = MVM.clientProjection(n, vehicle)
    if row == nil then return true, "UNCLAIMED" end
    local who = principal(n)
    local b = who and C.buckets[who]
    if b and b.denied then return false, b.denied end
    -- 租用名額到期鎖住的車：管理以外的動作只有越權能用（同 server O.allowsRecord，排在車主之前）
    if row.lock ~= nil and action ~= "MANAGE" then
        if MVM.clientOverride(n) then return true, "ADMIN" end
        return false, "RENT_LOCKED"
    end
    if row.state ~= "QUARANTINED" then
        if row.role == "OWNER" then return true, "OWNER" end
        if action ~= "MANAGE" then
            if row.myBits and MVM.bitsAllow(row.myBits, action) then return true, row.role end
            if MVM.bitsAllow(MVM.clientPublicBits(n, row.oid), action) then return true, "PUBLIC" end
        end
    end
    if MVM.clientOverride(n) then return true, "ADMIN" end
    -- 陣營分享暫停中的車（快照的 factionPaused）：提示換領袖後要車主恢復，不是一般的「沒有分享」
    if action ~= "MANAGE" and b and b.pausedOids and b.pausedOids[row.oid] then return false, "FACTION_PAUSED" end
    return false, "NOT_AUTHORIZED"
end

-- 本機玩家有車輛管理權限：與 server O.isAdmin 同一個 Capability（IsoPlayer.getRole：IsoPlayer.java:7575、
-- Role.hasCapability：Role.java:185；原版 ISChat.lua:469 同法）。client 的 checkPermissions 一律回 true（LuaManager.java:3075-3084），不能用
function MVM.clientIsAdmin(player)
    if not (isClient() and player and Capability) then return false end
    local b = C.buckets[player:getUsername()]
    if b and b.denied then return false end
    local role = player:getRole()
    return role ~= nil and role:hasCapability(Capability.ManipulateVehicle) == true
end

-- 原版 /teleportto 要的權限（TeleportToCommand.java:34,77），和管理頁的 ManipulateVehicle 是兩回事：只用來停用「傳送過去」並說明
function MVM.clientCanTeleport(player)
    if not (isClient() and player and Capability) then return false end
    local role = player:getRole()
    return role ~= nil and role:hasCapability(Capability.TeleportToCoordinates) == true
end

-- 管理角色被撤銷時收回已列出的容器；ExtraInfoPacket.java:197,224／RolesPacket.java:103-128 先更新角色再觸發事件
local function refreshAdminAccess()
    local p = getSpecificPlayer(0)
    local who = principal(0)
    local b = who and C.buckets[who]
    if b and b.adminOverride and not MVM.clientIsAdmin(p) then
        b.adminOverride = false
        accessChanged()
        if MVM.onFleetChanged then MVM.onFleetChanged(who) end
    end
end
Events.RefreshCheats.Add(refreshAdminAccess)
Events.OnRolesReceived.Add(refreshAdminAccess)

-- 被車主保護擋下的提示：知道車主就寫車主，再知道缺哪項可分享的權限就一起寫（MANAGE 不能分享，不寫）；
-- 越權關閉的管理員多一句「到車隊視窗的管理頁開啟越權」
function MVM.protectedText(player, owner, need)
    local admin = MVM.clientIsAdmin(player) and not MVM.clientOverride(player:getPlayerNum())
    if owner == nil then return getText(admin and "IGUI_MVM_ProtectedAdmin" or "IGUI_MVM_Protected") end
    local text
    if need ~= nil and need ~= "MANAGE" and MVM.ACTIONS[need] then
        text = getText("IGUI_MVM_ProtectedNeed", owner, getText("IGUI_MVM_ActionShort_" .. need))
    else
        text = getText("IGUI_MVM_ProtectedOwner", owner)
    end
    return admin and (text .. "\n" .. getText("IGUI_MVM_Protected_AdminHint")) or text
end

-- --------------------------------------------------------- claim action ---
MVMClaimAction = ISBaseTimedAction:derive("MVMClaimAction")

function MVMClaimAction:isValid()
    return self.vehicle ~= nil and not self.vehicle:isRemovedFromWorld() and self.character:getVehicle() == nil
end

function MVMClaimAction:update() self.character:faceThisObject(self.vehicle) end
function MVMClaimAction:start() self:setActionAnim("VehicleWorkOnMid") end

function MVMClaimAction:perform()
    C.request(self.character, "claim", { claimAttemptId = self.attemptId }, function(ack)
        if ack.ok then MVM.notify(self.character, getText("IGUI_MVM_Claimed")) end
    end)
    ISBaseTimedAction.perform(self)
end

function MVMClaimAction:new(character, vehicle, attemptId)
    local o = ISBaseTimedAction.new(self, character)
    o.vehicle, o.attemptId, o.maxTime = vehicle, attemptId, 100
    return o
end

function C.claim(player, vehicle)
    C.request(player, "prepareClaim", { vehicleId = vehicle:getId() }, function(ack)
        if not ack.ok then return end
        ISTimedActionQueue.add(MVMClaimAction:new(player, vehicle, ack.claimAttemptId))
    end)
end

-- 目前已用／上限（車隊視窗頁尾與綁定確認視窗共用）：有付費名額時用 Economy 的 quota，否則快照的 quotaUsed／quotaLimit；
-- 還沒收到快照回 nil
function MVM.quotaNumbers(b)
    local q = b and b.quota
    if q and (q.paid or 0) > 0 then return q.used or 0, q.total or 0 end
    if b and b.quotaLimit then return b.quotaUsed or 0, b.quotaLimit end
    return nil
end

-- 停車保全模式：快照帶的伺服器值優先，還沒收到快照用本機沙盒（伺服器存檔後經 sandboxSync 同步）
function MVM.guardModeFor(b)
    return b and b.guard and b.guard.mode or MVM.guardMode()
end

-- 綁定確認視窗內文：車款與保護邊界＋這個模式的保全說明（SLOTS 附保全名額已用／總數）＋名額（讀得到才加）
-- ＋能裝車的載具多一句「綁定的車只能裝上已綁定的拖車」
function MVM.claimText(playerNum, vehicle)
    local b = C.buckets[principal(playerNum) or ""]
    local mode, g = MVM.guardModeFor(b), b and b.guard
    local text = getText("IGUI_MVM_ClaimDisclosure", MVM.FleetUI.modelName({ script = vehicle:getScriptName() })) .. "\n"
    if mode == MVM.GUARD.SLOTS then
        text = text .. getText("IGUI_MVM_ClaimRisk_3", g and g.used or 0, g and g.total or MVM.guardSlotsDefault())
    else
        text = text .. getText("IGUI_MVM_ClaimRisk_" .. mode)
    end
    local used, total = MVM.quotaNumbers(b)
    if used ~= nil then text = text .. "\n" .. getText("IGUI_MVM_ClaimQuotaNote", used, total) end
    if MVM.isCarrier(vehicle) then text = text .. "\n" .. getText("IGUI_MVM_ClaimCarrierNote") end
    return text
end

-- 綁定前先揭露保護邊界（武器、殭屍、碰撞傷害無法完全阻止）與名額，確認後才送 prepareClaim（框架 Dialog）
local function startClaim(player, vehicle)
    local UI = ui()
    if not (UI and UI.API_REVISION >= 7 and UI.CAPABILITIES.dialog) then
        MVM.notify(player, getText("IGUI_MVM_NeedFramework"), true)
        return
    end
    UI.Dialog.show({ title = getText("ContextMenu_MVM_Menu"), text = MVM.claimText(player:getPlayerNum(), vehicle), width = 480,
        confirmText = getText("ContextMenu_MVM_Claim"), cancelText = getText("UI_Cancel"),
        onResult = function(ok) if ok then C.claim(player, vehicle) end end })
end

-- 右鍵解除綁定：和車隊視窗一樣先確認（解除後任何人都能綁走這台車）
local function unclaim(player, vehicle, row)
    local UI = ui()
    if not (UI and UI.CAPABILITIES.dialog) then
        MVM.notify(player, getText("IGUI_MVM_NeedFramework"), true)
        return
    end
    UI.Dialog.show({ title = getText("ContextMenu_MVM_Menu"), text = getText("IGUI_MVM_ConfirmUnclaim", MVM.FleetUI.displayName(row)),
        confirmText = getText("IGUI_MVM_Btn_Unclaim"), cancelText = getText("UI_Cancel"), danger = true,
        onResult = function(ok)
            if not ok then return end
            C.request(player, "unclaim", { vehicleId = vehicle:getId(), expectedOid = row.oid, expectedEpoch = row.epoch }, function(ack)
                if ack.ok then MVM.notify(player, getText("IGUI_MVM_Unclaimed")) end
            end)
        end })
end

local function reissue(player, vehicle, row)
    C.request(player, "reissueWitness", { vehicleId = vehicle:getId(), expectedOid = row.oid })
end

-- 原版車外選單之後附加一個子選單（ISVehicleMenu.lua:596）
local fillOutside = ISVehicleMenu.FillMenuOutsideVehicle
function ISVehicleMenu.FillMenuOutsideVehicle(playerNum, context, vehicle, test)
    local result = fillOutside(playerNum, context, vehicle, test)
    if test or playerNum ~= 0 or vehicle == nil then return result end
    local player = getSpecificPlayer(playerNum)
    local option = context:addOption(getText("ContextMenu_MVM_Menu"), nil, nil)
    local sub = ISContextMenu:getNew(context)
    context:addSubMenu(option, sub)
    local row = MVM.clientProjection(playerNum, vehicle)
    local b = bucket(principal(playerNum) or "")
    if b.denied then
        sub:addOption(MVM.reasonText(b.denied), nil, nil).notAvailable = true
        return result
    end
    if row == nil or row.role == "OTHER" then
        -- 見證不見或對錯時，自己的 WITNESS_STALE 車看起來會像未綁定／別人的：提供重新核發，由 server 以 native 欄位驗證
        for _, r in pairs(b.rows) do
            if r.role == "OWNER" and r.state == "WITNESS_STALE" and r.script == vehicle:getScriptName() then
                sub:addOption(getText("ContextMenu_MVM_Reissue"), player, reissue, vehicle, r)
                break
            end
        end
    end
    if row == nil then
        sub:addOption(getText("ContextMenu_MVM_Claim"), player, startClaim, vehicle)
    elseif row.role == "OWNER" then
        sub:addOption(getText("ContextMenu_MVM_Unclaim"), player, unclaim, vehicle, row)
        if row.state == "WITNESS_STALE" then sub:addOption(getText("ContextMenu_MVM_Reissue"), player, reissue, vehicle, row) end
    else
        -- 別人的車：第一列寫車主（陌生人讀見證、被分享的讀投影列），能做什麼的寫在下一列；有權限的都是灰字資訊列
        -- （ISContextMenu 的 isDisabled），什麼都不能用的車主列是紅字（notAvailable＝不能用）。舊見證還沒補上車主時退回「別人的車」
        local bits = row.role == "OTHER" and MVM.clientPublicBits(playerNum, row.oid) or (row.myBits or 0)
        if row.owner then
            local o = sub:addOption(getText("IGUI_MVM_AdminOwner", row.owner), nil, nil)
            if bits > 0 then o.isDisabled = true else o.notAvailable = true end
        elseif bits == 0 then
            sub:addOption(getText("ContextMenu_MVM_ClaimedByOther"), nil, nil).notAvailable = true
        end
        if bits > 0 then
            sub:addOption(getText(row.role == "OTHER" and "ContextMenu_MVM_PublicVehicle" or "IGUI_MVM_YourActions",
                MVM.FleetUI.actionsText(bits)), nil, nil).isDisabled = true
        end
    end
    for _, hook in ipairs(MVM.clientMenuHooks or {}) do hook(player, sub, vehicle, row) end
    return result
end

-- 首個 OnTick 才訂閱：OnGameStart 當下 GameClient.ingame 尚未為 true，sendClientCommand 會誤走 SP 佇列（§6.2）
Events.OnGameStart.Add(function()
    local function first()
        Events.OnTick.Remove(first)
        local p = getSpecificPlayer(0)
        if p then C.request(p, "fleetSubscribe", {}) end
    end
    Events.OnTick.Add(first)
end)

-- 原版陣營同步（FactionSyncPacket／FactionDisbandPacket 的 processClient 觸發 SyncFaction，送給所有客戶端）：
-- 自己在、或剛離開這個陣營就重要一份車隊資料——伺服器組清單時發現陣營分享失效（換領袖、改名、解散）會整批暫停並通知車主，
-- 新加入的成員也立刻看到陣營分享的車。inFaction 記上次看到自己在哪些陣營（剛被踢、解散時才知道要重要）；2 秒內只送一次
local inFaction, lastFactionSync = {}, 0
function C.onSyncFaction(name)
    local p = getSpecificPlayer(0)
    if p == nil or not isClient() or type(name) ~= "string" then return end
    local f, me = Faction.getFaction(name), p:getUsername()
    local member = f ~= nil and (f:getOwner() == me or f:isMember(me))
    local was = inFaction[name] == true
    inFaction[name] = member or nil
    local t = getTimestampMs()
    if (member or was) and t - lastFactionSync >= 2000 then
        lastFactionSync = t
        C.request(p, "fleetResync", {})
    end
end
if Events.SyncFaction then Events.SyncFaction.Add(function(name) C.onSyncFaction(name) end) end
Events.OnGameStart.Add(function()
    local p = getSpecificPlayer(0)
    local f = p and Faction and Faction.getPlayerFaction and Faction.getPlayerFaction(p)
    if f then inFaction[f:getName()] = true end
    -- 原版陣營視窗「更改擁有者」的轉讓提醒（FleetWindow.lua）：原版檔可能比 FleetWindow 晚載入，進遊戲時再包一次
    if MVM.installTransferWarn then MVM.installTransferWarn() end
end)
