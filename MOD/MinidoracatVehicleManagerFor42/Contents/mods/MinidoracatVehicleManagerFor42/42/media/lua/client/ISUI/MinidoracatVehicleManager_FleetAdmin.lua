-- 車隊視窗的管理員分頁右欄：選到的玩家（名額、保全名額、批次選取）或車（解除綁定、刪除、地圖、傳送）、批次設定名額、
-- 身分驗證、MVCK 匯入、付費名額、全服設定（預設名額、閒置解除天數、停車保全模式與名額）與越權開關。
-- 管理員資格與每個指令都由伺服器判定；殼（清單、分頁、排版工具、送出與確認）在 FleetWindow.lua
require "ISUI/MinidoracatVehicleManager_FleetWindow"

local MVM = MinidoracatVehicleManager
local FW = MVM.FleetWindow
if FW == nil then return end -- 框架版本不足時殼不建視窗（只記一行 log）
local F = MVM.FleetUI
local UI = MinidoracatUI.v1
local theme, U = FW.theme, FW.util
local GAP, PAD, FS = U.GAP, U.PAD, U.FS
local place = U.place

function FW:buildAdmin()
    self.btnTeleport = self:adopt(self:button(getText("IGUI_MVM_Btn_Teleport"), FW.onTeleport, "normal", "pin"), false)
    self.btnAdminRelease = self:adopt(self:button(getText("IGUI_MVM_Btn_AdminRelease"), FW.onAdminRelease, "danger", nil), true)
    self.btnAdminDelete = self:adopt(self:button(getText("IGUI_MVM_Btn_AdminDelete"), FW.onAdminDelete, "danger", nil), true)
    self.quotaEntry = self:adopt(self:field(80, nil, true), false)
    self.btnQuota = self:adopt(self:button(getText("IGUI_MVM_Btn_Quota"), FW.onQuota, "primary", nil), true)
    self.btnQuotaDefault = self:adopt(self:button(getText("IGUI_MVM_Btn_QuotaDefault"), FW.onQuotaDefault, nil, nil), true)
    -- 手把沒有勾選框可點：玩家詳情的「加入批次／移出批次」
    self.btnPick = self:adopt(self:button(getText("IGUI_MVM_Btn_PickAdd"), FW.onPick, nil, nil), false)
    self.btnPickShown = self:adopt(self:button(getText("IGUI_MVM_Btn_PickShown"), FW.onPickShown, nil, nil), false)
    self.btnPickClear = self:adopt(self:button(getText("IGUI_MVM_Btn_PickClear"), FW.onPickClear, nil, nil), false)
    self.batchEntry = self:adopt(self:field(80, "0-100", true), false)
    self.btnBatch = self:adopt(self:button(getText("IGUI_MVM_Btn_BatchQuota"), FW.onBatchQuota, nil, nil), true)
    self.btnBatchDefault = self:adopt(self:button(getText("IGUI_MVM_Btn_QuotaDefault"), FW.onBatchDefault, nil, nil), true)
    self.defaultEntry = self:adopt(self:field(80, "0-20", true), false)
    self.btnDefaultQuota = self:adopt(self:button(getText("IGUI_MVM_Btn_Apply"), FW.onDefaultQuota, nil, nil), true)
    self.btnDefaultQuota:setTooltip(getText("IGUI_MVM_DefaultQuota_Tip"))
    self.releaseEntry = self:adopt(self:field(80, "0-365", true), false)
    self.btnReleaseDays = self:adopt(self:button(getText("IGUI_MVM_Btn_Apply"), FW.onReleaseDays, nil, nil), true)
    self.btnReleaseDays:setTooltip(getText("IGUI_MVM_ReleaseDays_Tip"))
    self.btnMigrate = self:adopt(self:button(getText("IGUI_MVM_Btn_ImportMVCK"), FW.onImportMVCK, nil, nil), true)
    self.btnIdentity = self:adopt(self:button(getText("IGUI_MVM_Btn_ImportIdentity"), FW.onImportIdentity, nil, nil), true)
    self.btnRebind = self:adopt(self:button("", FW.onRebindIdentity, "danger", nil), true)
    self.btnPaidSlots = self:adopt(self:button(getText("IGUI_MVM_Btn_PaidSettings"), FW.onPaidSlots, "normal", "settings"), false)
    self.btnPaidGuard = self:adopt(self:button(getText("IGUI_MVM_Btn_PaidGuardSettings"), FW.onPaidGuard, "normal", "settings"), false)
    self.overrideBox = self:adopt(UI.Checkbox.new({ x = 0, y = 0, label = getText("IGUI_MVM_Override_Toggle"), theme = theme,
        target = self, onChange = FW.onOverride }), true)
    -- 停車保全模式（管理頁）：三顆 chip（框架 rev 11），亮起的是伺服器現在的值；按別顆先確認
    self.guardChips = {}
    for n = 1, 3 do
        local c = self:adopt(self:button(getText("IGUI_MVM_GuardMode_" .. n), FW.onGuardMode, "chip", nil), true)
        c.internal, c._focusGroup = n, "guardMode"
        c:setTooltip(getText("IGUI_MVM_GuardMode_Tip"))
        self.guardChips[n] = c
    end
    self.guardSlotsEntry = self:adopt(self:field(80, "0-20", true), false)
    self.btnGuardSlotsDefault = self:adopt(self:button(getText("IGUI_MVM_Btn_Apply"), FW.onGuardSlotsDefault, nil, nil), true)
    self.btnGuardSlotsDefault:setTooltip(getText("IGUI_MVM_GuardSlots_Tip"))
    self.guardQuotaEntry = self:adopt(self:field(80, nil, true), false)
    self.btnGuardQuota = self:adopt(self:button(getText("IGUI_MVM_Btn_GuardQuota"), FW.onGuardQuota, nil, nil), true)
    self.btnGuardQuotaDefault = self:adopt(self:button(getText("IGUI_MVM_Btn_QuotaDefault"), FW.onGuardQuotaDefault, nil, nil), true)
end

-- 管理頁的列：「標題＋控制項」同一列，控制項對齊同一欄（這一組最寬的標題之後），放不下的列改成標題在上、
-- 控制項在下（左緣）。r.next＝同一列的第二排控制項；r.gap＝這一列前面多空一段（分組）
function FW:toolRows(rows)
    local x0, step, tm = 0, self.ch + GAP, getTextManager()
    local right, y = self.innerW, self.y
    local col = 0
    for _, r in ipairs(rows) do col = math.max(col, tm:MeasureStringX(FS, r.title)) end
    col = x0 + col + GAP * 2
    local function width(list)
        local w = 0
        for i, c in ipairs(list) do w = w + c.width + (i > 1 and GAP or 0) end
        return w
    end
    for _, r in ipairs(rows) do
        if r.gap then y = y + PAD end
        local inline = col + width(r.buttons) <= right
        local x = inline and col or x0
        if inline then
            self.headings[#self.headings + 1] = { text = r.title, y = y + math.floor((self.ch - self.fh) / 2) }
        else
            self.y = y
            self:heading(r.title)
            y = self.y
        end
        for _, c in ipairs(r.buttons) do x = place(c, x, y) end
        y = y + step
        if r.next then
            x = (inline and col + width(r.next) <= right) and col or x0
            for _, c in ipairs(r.next) do x = place(c, x, y) end
            y = y + step
        end
    end
    self.y = y
end

-- 固定區（不隨右欄捲動）：管理頁頂列在兩欄之上、左欄頭在清單之上；回傳排完的 y（目前沒有固定控制項）
function FW:layoutAdminTop(y) return y end
function FW:layoutAdminLeft(y) return y end

-- 管理頁詳情（資訊卡以下），全部一列一項、說明收進提示文字：選到的玩家（基本名額、保全名額）或車 → 批次 → 身分驗證
-- （Steam 伺服器）→ MVCK → 付費名額 → 全服預設名額 → 閒置解除天數 → 停車保全模式（＋全服保全名額）→ 越權
function FW:layoutAdminPlayers(row, b)
    local rows = {}
    if row ~= nil and row.kind == "PLAYER" then
        local info = row.info
        if info then
            -- 預填目前基本名額；伺服器值變了（設定／恢復預設後的新快照）才重填，不蓋掉正在輸入的值
            local fill = row.user .. ":" .. info.base
            if self.quotaEntry.forKey ~= fill then self.quotaEntry.forKey = fill; self.quotaEntry:setText(tostring(info.base)) end
            local r = { title = getText("IGUI_MVM_Section_Quota"), buttons = { self.quotaEntry, self.btnQuota } }
            if info.custom then r.buttons[#r.buttons + 1] = self.btnQuotaDefault end
            if F.pickable(row) then
                self.btnPick:setTitle(getText(self.picked[row.user] and "IGUI_MVM_Btn_PickRemove" or "IGUI_MVM_Btn_PickAdd"))
                r.buttons[#r.buttons + 1] = self.btnPick
            end
            rows[#rows + 1] = r
            -- 保全名額（伺服器只在 SLOTS 模式給 guardBase）：同基本名額，-1＝恢復伺服器預設
            if info.guardBase ~= nil then
                local gfill = row.user .. ":" .. info.guardBase
                if self.guardQuotaEntry.forKey ~= gfill then
                    self.guardQuotaEntry.forKey = gfill
                    self.guardQuotaEntry:setText(tostring(info.guardBase))
                end
                local g = { title = getText("IGUI_MVM_Section_GuardQuota"), buttons = { self.guardQuotaEntry, self.btnGuardQuota } }
                if info.guardCustom then g.buttons[3] = self.btnGuardQuotaDefault end
                rows[#rows + 1] = g
            end
        end
    elseif row ~= nil then
        -- 危險鈕（解除綁定、刪除車輛）一排，地圖與傳送放第二排：四顆同一排在窄視窗與長譯文時會超出
        local r = { title = getText("IGUI_MVM_Section_Vehicle"), buttons = {} }
        if not F.isHistory(row) and row.state ~= "PENDING_REBIND" then
            r.buttons[1] = self.btnAdminRelease
            -- 不在世界上的車（裝在拖車上、被移除）刪不到：只留解除綁定
            if not row.removedAtMs then r.buttons[2] = self.btnAdminDelete end
        end
        if row.lastKnownX then
            local can = MVM.clientCanTeleport(getSpecificPlayer(0))
            self.btnTeleport:setEnabled(can)
            self.btnTeleport:setTooltip(not can and getText("IGUI_MVM_Teleport_NoPerm_Tip") or nil)
            local nav = { self.btnMap, self.btnTeleport }
            if #r.buttons > 0 then r.next = nav else r.buttons = nav end
        end
        if #r.buttons > 0 then rows[#rows + 1] = r end
    end
    -- 伺服器工具：批次設定名額（全選目前清單常駐；有選取才多一排名額欄與送出按鈕）、身分驗證（只有 Steam
    -- 伺服器；匯入前沿用帳號名判定，所以標題顯示是否已匯入）、MVCK 匯入、付費名額設定
    local n = #F.pickedList(self.picked)
    local batch = { title = getText("IGUI_MVM_Section_Batch", n), buttons = { self.btnPickShown }, gap = #rows > 0 }
    if n > 0 then
        batch.buttons[2] = self.btnPickClear
        batch.next = { self.batchEntry, self.btnBatch, self.btnBatchDefault }
    end
    rows[#rows + 1] = batch
    if b ~= nil and b.identitySteam then
        local r = { title = getText(b.identityImported and "IGUI_MVM_Section_IdentityOn" or "IGUI_MVM_Section_IdentityPending"),
            buttons = { self.btnIdentity } }
        local c = b.identityConflicts and #b.identityConflicts or 0
        if c > 0 then
            self.btnRebind:setTitle(getText("IGUI_MVM_Btn_RebindIdentity", c))
            r.buttons[2] = self.btnRebind
        end
        rows[#rows + 1] = r
    end
    if b ~= nil and b.migrationAvailable then
        rows[#rows + 1] = { title = getText("IGUI_MVM_Section_MVCK"), buttons = { self.btnMigrate } }
    end
    local mode = b and b.adminGuardMode or MVM.guardModeFor(b)
    local paid = { title = getText("IGUI_MVM_Section_PaidSlots"), buttons = { self.btnPaidSlots } }
    if mode == MVM.GUARD.SLOTS then paid.buttons[2] = self.btnPaidGuard end
    rows[#rows + 1] = paid
    -- 全服設定：預填伺服器值，值變了才重填（不蓋掉正在輸入的值）
    local def, days = b and b.adminDefaultQuota, b and b.adminReleaseDays
    if def ~= nil and self.defaultEntry.forValue ~= def then self.defaultEntry.forValue = def; self.defaultEntry:setText(tostring(def)) end
    if days ~= nil and self.releaseEntry.forValue ~= days then self.releaseEntry.forValue = days; self.releaseEntry:setText(tostring(days)) end
    rows[#rows + 1] = { title = getText("IGUI_MVM_Section_DefaultQuota"), buttons = { self.defaultEntry, self.btnDefaultQuota }, gap = true }
    rows[#rows + 1] = { title = getText("IGUI_MVM_Section_ReleaseDays"), buttons = { self.releaseEntry, self.btnReleaseDays } }
    for k, c in ipairs(self.guardChips) do if c.setActive then c:setActive(k == mode) end end
    rows[#rows + 1] = { title = getText("IGUI_MVM_Section_Guard"), buttons = self.guardChips }
    if mode == MVM.GUARD.SLOTS then
        local slots = b and b.adminGuardSlots
        if slots ~= nil and self.guardSlotsEntry.forValue ~= slots then
            self.guardSlotsEntry.forValue = slots
            self.guardSlotsEntry:setText(tostring(slots))
        end
        rows[#rows + 1] = { title = getText("IGUI_MVM_Section_GuardSlots"), buttons = { self.guardSlotsEntry, self.btnGuardSlotsDefault } }
    end
    self.overrideBox:setChecked(b ~= nil and b.adminOverride == true, true)
    rows[#rows + 1] = { title = getText("IGUI_MVM_Section_Override"), buttons = { self.overrideBox } }
    self:toolRows(rows)
end

-- 管理員：傳送到這台車的位置（已載入的車是開管理頁當下的位置，其餘是最後出現或 MVCK 匯入時的位置）；
-- 原版管理員傳送指令，權限由伺服器判定，沒有權限時按鈕停用（鍵盤、手把仍可能觸發，這裡再擋一次）
function FW:onTeleport()
    local row = self.current; if not (row and row.lastKnownX) then return end
    if not MVM.clientCanTeleport(getSpecificPlayer(0)) then return self:say("IGUI_MVM_Teleport_NoPerm_Tip", true) end
    SendCommandToServer("/teleportto " .. math.floor(row.lastKnownX) .. "," .. math.floor(row.lastKnownY) .. ","
        .. math.floor(row.lastKnownZ or 0))
end

-- 越權開關：送出後以 server ACK／adminSnapshot 為準（layoutDetail 依 bucket 重設勾選狀態）。
-- 開關的通知由 Client.lua 收到 ACK 時發（開啟是紅色），這裡不再發
function FW:onOverride(checked)
    self:send("setAdminOverride", { enabled = checked == true }, function() return nil end)
end

function FW:onAdminRelease()
    local row = self.current; if not row or row.kind == "PLAYER" then return end
    self:confirm("IGUI_MVM_ConfirmAdminRelease", row.owner or getText("IGUI_MVM_Admin_NoOwner"), function(w)
        w:adminSend("adminRecover", { expectedOid = row.oid, op = "RELEASE" }, nil)
    end, { ok = "IGUI_MVM_Btn_AdminRelease", danger = true })
end

-- 管理員刪車：伺服器自己找已載入的車，沒載入回 NOT_LOADED。不依載入狀態停用：客戶端認不出隔離中（沒見證）的車
function FW:onAdminDelete()
    local row = self.current; if not row or row.kind == "PLAYER" then return end
    self:confirm("IGUI_MVM_ConfirmAdminDelete", { row.owner or getText("IGUI_MVM_Admin_NoOwner"), F.displayName(row) }, function(w)
        w:adminSend("adminDeleteVehicle", { expectedOid = row.oid }, nil)
    end, { ok = "IGUI_MVM_Btn_AdminDelete", danger = true })
end

-- 名額欄的整數；超出範圍或不是整數回 nil
local function wholeIn(field, lo, hi)
    local n = tonumber(field:getText() or "")
    if n == nil or n < lo or n > hi or n ~= math.floor(n) then return nil end
    return n
end

-- 基本名額（上限＝基本＋付費）；伺服器只收 0–100 的整數，-1＝恢復伺服器預設
function FW:onQuota()
    local row = self.current; if not (row and row.kind == "PLAYER" and row.info) then return end
    local n = wholeIn(self.quotaEntry, 0, 100)
    if n == nil then return self:fieldError(self.quotaEntry, "IGUI_MVM_NeedQuotaRange") end
    self:adminSend("adminSetQuota", { usernames = { row.user }, amount = n }, nil)
end

function FW:onQuotaDefault()
    local row = self.current; if not (row and row.kind == "PLAYER" and row.info) then return end
    self:adminSend("adminSetQuota", { usernames = { row.user }, amount = -1 }, nil)
end

-- 批次選取變了：清單勾選框每幀讀 picked，詳情區的已選人數與按鈕要重排
function FW:togglePick(row)
    if not F.togglePick(self.picked, row) then return false end
    self:layoutDetail()
    return true
end

function FW:onPick() self:togglePick(self.current) end
function FW:onPickShown() F.pickShown(self.picked, self.list:getItems()); self:layoutDetail() end
function FW:onPickClear() F.clearPicks(self.picked); self:layoutDetail() end

-- 送出前確認；超過一次上限就請管理員改用全服預設名額
function FW:batch(amount, textKey)
    local users = F.pickedList(self.picked)
    if #users == 0 then return end
    if #users > F.BATCH_MAX then
        self.message, self.messageBad = getText("IGUI_MVM_BatchTooMany", F.BATCH_MAX), true
        return MVM.notify(getSpecificPlayer(0), self.message, true)
    end
    self:confirm(textKey, { #users, amount }, function(w)
        w:adminSend("adminSetQuota", { usernames = users, amount = amount }, function(ack)
            return getText("IGUI_MVM_BatchDone", ack.count or #users)
        end)
    end, { ok = "IGUI_MVM_Btn_Apply" })
end

function FW:onBatchQuota()
    local n = wholeIn(self.batchEntry, 0, 100)
    if n == nil then return self:fieldError(self.batchEntry, "IGUI_MVM_NeedQuotaRange") end
    self:batch(n, "IGUI_MVM_ConfirmBatchQuota")
end

function FW:onBatchDefault() self:batch(-1, "IGUI_MVM_ConfirmBatchReset") end

-- 全服預設名額＝沙盒 ClaimsPerPlayer（0–20）；伺服器存檔成功才回 ok
function FW:onDefaultQuota()
    local n = wholeIn(self.defaultEntry, 0, 20)
    if n == nil then return self:fieldError(self.defaultEntry, "IGUI_MVM_NeedDefaultRange") end
    self:adminSend("adminSetDefaultQuota", { amount = n }, function(ack) return getText("IGUI_MVM_DefaultQuotaSaved", ack.amount) end)
end

-- 閒置解除天數＝沙盒 InactivityReleaseDays（0–365，0＝不解除）；伺服器存檔成功才回 ok
function FW:onReleaseDays()
    local n = wholeIn(self.releaseEntry, 0, 365)
    if n == nil then return self:fieldError(self.releaseEntry, "IGUI_MVM_NeedReleaseRange") end
    self:adminSend("adminSetReleaseDays", { amount = n }, function(ack) return getText("IGUI_MVM_ReleaseDaysSaved", ack.amount) end)
end

-- 停車保全模式＝沙盒 ParkedGuard（1 關、2 全部綁定的車、3 依保全名額）：按亮著的那顆不動；換模式先確認，
-- 關閉是破壞性的（所有車又會被武器打壞）。伺服器存檔成功才回 ok
function FW:onGuardMode(button)
    local b = self:bucket()
    local n, cur = button.internal, b and b.adminGuardMode or MVM.guardModeFor(b)
    if n == cur then return end
    local slots = n == MVM.GUARD.SLOTS and (b and b.adminGuardSlots or MVM.guardSlotsDefault()) or nil
    self:confirm("IGUI_MVM_ConfirmGuardMode_" .. n, slots, function(w)
        w:adminSend("adminSetGuardMode", { mode = n }, function(ack)
            return getText("IGUI_MVM_GuardModeSaved", getText("IGUI_MVM_GuardMode_" .. tostring(ack.mode or n)))
        end)
    end, { ok = "IGUI_MVM_Btn_SetGuardMode", okArg = getText("IGUI_MVM_GuardMode_" .. n), danger = n == MVM.GUARD.OFF })
end

-- 每位玩家的免費保全名額＝沙盒 GuardSlotsPerPlayer（0–20）；伺服器存檔成功才回 ok
function FW:onGuardSlotsDefault()
    local n = wholeIn(self.guardSlotsEntry, 0, 20)
    if n == nil then return self:fieldError(self.guardSlotsEntry, "IGUI_MVM_NeedDefaultRange") end
    self:adminSend("adminSetGuardSlots", { amount = n }, function(ack) return getText("IGUI_MVM_GuardSlotsSaved", ack.amount) end)
end

-- 單一玩家的保全名額（0–100），-1＝恢復伺服器預設
function FW:onGuardQuota()
    local row = self.current; if not (row and row.kind == "PLAYER" and row.info) then return end
    local n = wholeIn(self.guardQuotaEntry, 0, 100)
    if n == nil then return self:fieldError(self.guardQuotaEntry, "IGUI_MVM_NeedQuotaRange") end
    self:adminSend("adminSetGuardQuota", { usernames = { row.user }, amount = n }, nil)
end

function FW:onGuardQuotaDefault()
    local row = self.current; if not (row and row.kind == "PLAYER" and row.info) then return end
    self:adminSend("adminSetGuardQuota", { usernames = { row.user }, amount = -1 }, nil)
end

function FW:onImportMVCK()
    self:confirm("IGUI_MVM_ConfirmImportMVCK", nil, function(w)
        w:adminSend("adminMigration", { op = "IMPORT" }, function(ack)
            return getText("IGUI_MVM_MVCKImported", ack.imported or 0, ack.rebound or 0, ack.pending or 0)
        end)
    end, { ok = "IGUI_MVM_Btn_Import" })
end

-- 身分匯入：向伺服器要帳號清單（requestUsers 需 SeeNetworkUsers：RequestNetworkUsersPacket.java:15；沒有能力送出，
-- 伺服器會記成越權封包：PacketTypes.java:294-306，所以先在本機擋），收到後只取 isInWhitelist 的帳號。不在 whitelist 的列是在線的
-- 分割畫面／改名名字，封包配的是該連線的 SteamID（NetworkUsersPacket.java:35-47）。原版管理面板同樣讀 getUsers（ISUsersList.lua:156,268,376）
local USERS_WAIT_MS = 30000
function FW:onImportIdentity()
    local p = getSpecificPlayer(0)
    local role = p and p:getRole()
    if not (role and role:hasCapability(Capability.SeeNetworkUsers)) then return self:say("IGUI_MVM_IdentityNeedUsers", nil) end
    self:confirm("IGUI_MVM_ConfirmImportIdentity", nil, function(w)
        w.wantUsersAt = getTimestampMs()
        requestUsers()
    end, { ok = "IGUI_MVM_Btn_Import" })
end

-- 事件是全域的（原版管理面板也會要清單）：只接自己 30 秒內要的那一次
local function onUsersReceived()
    local w = FW.instance
    if w == nil or w.wantUsersAt == nil then return end
    local asked = w.wantUsersAt
    w.wantUsersAt = nil
    if getTimestampMs() - asked > USERS_WAIT_MS then return end
    local rows, users = {}, getUsers()
    for i = 0, users:size() - 1 do
        local u = users:get(i)
        if u:isInWhitelist() then
            local sid = u:getSteamid()
            if type(sid) ~= "string" or sid:match("^7656119%d%d%d%d%d%d%d%d%d%d$") == nil then sid = "" end
            rows[#rows + 1] = { u = u:getUsername(), s = sid }
        end
    end
    w:adminSend("adminIdentity", { op = "IMPORT", rows = rows }, function(ack)
        return getText("IGUI_MVM_IdentityImported", ack.bound or 0, ack.conflicts or 0, ack.reserved or 0, ack.missing or 0)
    end)
end
Events.OnNetworkUsersReceived.Add(onUsersReceived)

-- 衝突改綁：確認框列出前 10 個帳號
function FW:onRebindIdentity()
    local b = self:bucket()
    local names = b and b.identityConflicts or {}
    if #names == 0 then return end
    local shown = {}
    for i = 1, math.min(#names, 10) do shown[i] = names[i] end
    local list = table.concat(shown, ", ") .. (#names > 10 and ", ..." or "")
    self:confirm("IGUI_MVM_ConfirmRebindIdentity", { #names, list }, function(w)
        w:adminSend("adminIdentity", { op = "REBIND" }, function(ack) return getText("IGUI_MVM_IdentityRebound", ack.rebound or 0) end)
    end, { ok = "IGUI_MVM_Btn_Rebind", danger = true })
end

function FW:onPaidSlots()
    if MVM.PaidSlotsWindow then MVM.PaidSlotsWindow.open(self.win, MVM.ECON_PRODUCT) else self:say("IGUI_MVM_NeedFramework", nil) end
end

function FW:onPaidGuard()
    if MVM.PaidSlotsWindow then MVM.PaidSlotsWindow.open(self.win, MVM.GUARD_PRODUCT) else self:say("IGUI_MVM_NeedFramework", nil) end
end
