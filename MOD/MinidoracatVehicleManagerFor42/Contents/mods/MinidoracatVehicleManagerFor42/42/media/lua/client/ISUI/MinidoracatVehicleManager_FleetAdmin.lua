-- 車隊視窗的管理員分頁：頂列（子頁「玩家與車輛／伺服器設定」、總數、重新整理、越權開關，兩個子頁都在）、
-- 玩家與車輛（左欄篩選籤與批次開關；右欄選到的玩家的名額或車的解除、刪除、地圖、傳送，批次設定名額）、
-- 伺服器設定（左欄 NavList 分組；右欄全服名額與閒置天數、防破壞、付費名額、身分驗證與 MVCK 匯入）。
-- 管理員資格與每個指令都由伺服器判定；殼（清單、分頁、排版工具、送出與確認）在 FleetWindow.lua
require "ISUI/MinidoracatVehicleManager_FleetWindow"

local MVM = MinidoracatVehicleManager
local FW = MVM.FleetWindow
if FW == nil then return end -- 框架版本不足時殼不建視窗（只記一行 log）
local F = MVM.FleetUI
local UI = MinidoracatUI.v1
local theme, U = FW.theme, FW.util
local GAP, PAD, FS = U.GAP, U.PAD, U.FS
local place, measure, done = U.place, U.measure, U.done

-- 頂列的一段字（總數）：固定區沒有畫字的地方，用一個只畫字的小面板
local Label = ISPanel:derive("MVMAdminLabel")
function Label:render()
    local c = theme.colors[self.token]
    self:drawText(self.text, 0, math.floor((self.height - self.fh) / 2), c.r, c.g, c.b, c.a, FS)
end

-- 固定區（body 上、不隨右欄捲動）的控制項：換分頁時殼的 placeColumns 先全部隱藏
local function fixed(self, c)
    c:setVisible(false)
    self.body:addChild(c)
    self.fixedControls[#self.fixedControls + 1] = c
    return c
end

local FILTERS = { "ALL", "ATTN", "LOCK" }
local FILTER_KEY = { ALL = "IGUI_MVM_Admin_Filter_All", ATTN = "IGUI_MVM_Admin_Filter_Attn", LOCK = "IGUI_MVM_Admin_Filter_Lock" }

function FW:buildAdmin()
    -- 頂列：子頁、總數、重新整理、越權開關（越權在兩個子頁都看得到）
    self.adminTabs = fixed(self, UI.Tabs.new({ x = 0, y = 0, height = self.ch, theme = theme, target = self,
        onSelect = FW.onAdminPage, selected = "PLAYERS", items = {
            { id = "PLAYERS", label = getText("IGUI_MVM_Admin_Tab_Players") },
            { id = "SETTINGS", label = getText("IGUI_MVM_Admin_Tab_Settings") } } }))
    local sum = Label:new(0, 0, 0, self.ch)
    sum.background, sum.text, sum.token, sum.fh = false, "", "textMuted", self.fh
    sum:initialise()
    self.adminSummary = fixed(self, sum)
    self.btnAdminRefresh = fixed(self, UI.Button.new({ x = 0, y = 0, height = self.ch, title = getText("IGUI_MVM_Btn_Refresh"),
        style = "ghost", icon = "reload", theme = theme, target = self, onClick = FW.onAdminRefresh }))
    self.overrideBox = fixed(self, UI.Checkbox.new({ x = 0, y = 0, label = getText("IGUI_MVM_Section_Override"), theme = theme,
        tooltip = getText("IGUI_MVM_Override_Toggle"), target = self, onChange = FW.onOverride }))
    self.actionButtons[#self.actionButtons + 1] = self.overrideBox -- 等待回覆時停用（updateEnabled）
    -- 玩家與車輛的左欄頭：篩選籤（F.adminItems 的 mode）與批次開關（開著時清單的玩家列多一個加入批次的開關）
    self.adminChips = {}
    for i, id in ipairs(FILTERS) do
        local c = fixed(self, UI.Button.new({ x = 0, y = 0, height = self.ch, title = getText(FILTER_KEY[id]), style = "chip",
            theme = theme, target = self, onClick = FW.onAdminFilter }))
        c.internal, c._focusGroup = id, "adminFilter"
        self.adminChips[i] = c
    end
    local batchLabel = getText("IGUI_MVM_Batch_Title")
    self.batchBox = fixed(self, UI.Checkbox.new({ x = 0, y = 0, label = batchLabel, theme = theme,
        target = self, onChange = FW.onBatchMode }))
    -- 大字級時標籤比左欄寬：截字（完整文字放提示），不壓到右欄
    local box = self.batchBox
    if box.width > self.listW then
        box:setLabel(U.fit(batchLabel, self.listW - (box.width - measure(batchLabel, FS))))
        box:setWidth(self.listW)
        box:setTooltip(batchLabel)
    end
    -- 伺服器設定的左欄：分組導覽（分組依伺服器狀態，navGroups）
    self.nav = fixed(self, UI.NavList.new({ x = 0, y = 0, width = self.listW, height = self.listH, theme = theme, font = FS,
        target = self, onSelect = FW.onSettingsGroup, selected = "quota", groups = {} }))

    self.btnTeleport = self:adopt(self:button(getText("IGUI_MVM_Btn_Teleport"), FW.onTeleport, "normal", "pin"), false)
    self.btnAdminRelease = self:adopt(self:button(getText("IGUI_MVM_Btn_AdminRelease"), FW.onAdminRelease, "danger", nil), true)
    self.btnAdminDelete = self:adopt(self:button(getText("IGUI_MVM_Btn_AdminDelete"), FW.onAdminDelete, "danger", nil), true)
    self.quotaEntry = self:adopt(self:field(80, nil, true), false)
    self.btnQuota = self:adopt(self:button(getText("IGUI_MVM_Btn_Quota"), FW.onQuota, "primary", nil), true)
    self.btnQuotaDefault = self:adopt(self:button(getText("IGUI_MVM_Btn_QuotaDefault"), FW.onQuotaDefault, nil, nil), true)
    -- 手把點不到清單列上的批次開關：玩家詳情的「加入批次／移出批次」（批次開著時）
    self.btnPick = self:adopt(self:button(getText("IGUI_MVM_Btn_PickAdd"), FW.onPick, "chip", nil), false)
    self.btnPickShown = self:adopt(self:button(getText("IGUI_MVM_Btn_PickShown"), FW.onPickShown, nil, nil), false)
    self.btnPickClear = self:adopt(self:button(getText("IGUI_MVM_Btn_PickClear"), FW.onPickClear, "ghost", nil), false)
    self.batchEntry = self:adopt(self:field(80, "0-100", true), false)
    self.btnBatch = self:adopt(self:button(getText("IGUI_MVM_Btn_BatchQuota"), FW.onBatchQuota, "primary", nil), true)
    self.btnBatchDefault = self:adopt(self:button(getText("IGUI_MVM_Btn_QuotaDefault"), FW.onBatchDefault, nil, nil), true)
    self.defaultEntry = self:adopt(self:field(80, "0-20", true), false)
    self.btnDefaultQuota = self:adopt(self:button(getText("IGUI_MVM_Btn_Apply"), FW.onDefaultQuota, nil, nil), true)
    self.releaseEntry = self:adopt(self:field(80, "0-365", true), false)
    self.btnReleaseDays = self:adopt(self:button(getText("IGUI_MVM_Btn_Apply"), FW.onReleaseDays, nil, nil), true)
    self.btnMigrate = self:adopt(self:button(getText("IGUI_MVM_Btn_ImportMVCK"), FW.onImportMVCK, nil, nil), true)
    self.btnIdentity = self:adopt(self:button(getText("IGUI_MVM_Btn_ImportIdentity"), FW.onImportIdentity, nil, nil), true)
    self.btnRebind = self:adopt(self:button("", FW.onRebindIdentity, "danger", nil), true)
    self.btnPaidSlots = self:adopt(self:button(getText("IGUI_MVM_Btn_PaidSettings"), FW.onPaidSlots, "normal", "settings"), false)
    self.btnPaidGuard = self:adopt(self:button(getText("IGUI_MVM_Btn_PaidGuardSettings"), FW.onPaidGuard, "normal", "settings"), false)
    -- 防破壞模式：三顆 chip（框架 rev 11），亮起的是伺服器現在的值；按別顆先確認
    self.guardChips = {}
    for n = 1, 3 do
        local c = self:adopt(self:button(getText("IGUI_MVM_GuardMode_" .. n), FW.onGuardMode, "chip", nil), true)
        c.internal, c._focusGroup = n, "guardMode"
        self.guardChips[n] = c
    end
    self.guardSlotsEntry = self:adopt(self:field(80, "0-20", true), false)
    self.btnGuardSlotsDefault = self:adopt(self:button(getText("IGUI_MVM_Btn_Apply"), FW.onGuardSlotsDefault, nil, nil), true)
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
    -- 一排控制項從 x 往右放，放不下的換到下一行左緣（大字級長譯文，例：俄文字級 5 的地圖＋傳送）；回傳下一行的 y
    local function lay(list, x, y)
        for _, c in ipairs(list) do
            if c.width > right then c:setWidth(right) end
            if x > x0 and x + c.width > right then x, y = x0, y + step end
            x = place(c, x, y)
        end
        return y + step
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
        y = lay(r.buttons, x, y)
        if r.next then y = lay(r.next, (inline and col + width(r.next) <= right) and col or x0, y) end
    end
    self.y = y
end

local function rowWidth(list)
    local w = 0
    for i, c in ipairs(list) do w = w + c.width + (i > 1 and GAP or 0) end
    return w
end

-- 頂列（兩欄之上）：左邊子頁，右邊總數、重新整理、越權開關。一排放不下（大字級、長譯文）時右邊那組換到下一排靠右，
-- 還放不下就不顯示總數（越權開關一定在）
function FW:layoutAdminTop(y)
    local b, h, W = self:bucket(), self.ch, self.body.width
    self.adminTabs:setSelected(self.adminPage == "SETTINGS" and "SETTINGS" or "PLAYERS", true)
    place(self.adminTabs, PAD, y)
    self.overrideBox:setChecked(b ~= nil and b.adminOverride == true, true)
    local sum, t = self.adminSummary, self.totals
    sum.text = t and getText("IGUI_MVM_Admin_Totals", t.players, t.bound) or ""
    sum:setWidth(measure(sum.text, FS))
    local right = { sum, self.btnAdminRefresh, self.overrideBox }
    local ry = y
    if PAD + self.adminTabs.width + PAD + rowWidth(right) > W - PAD then
        ry = y + h + GAP
        if PAD + rowWidth(right) > W - PAD then table.remove(right, 1) end
    end
    local x = W - PAD - rowWidth(right)
    for _, c in ipairs(right) do x = place(c, x, ry + math.floor((h - c.height) / 2)) end
    return ry + h + PAD
end

-- 伺服器設定的分組：規則（名額與閒置、防破壞）、付費（付費名額）、資料（身分驗證與匯入：Steam 伺服器或有 MVCK 舊資料時）。
-- 衝突數放在標籤文字裡（NavList 沒有徽章）；組成變了才重建（setGroups 會重設鍵盤游標）
function FW:navGroups(b)
    local data = b ~= nil and (b.identitySteam == true or b.migrationAvailable == true)
    local n = data and b.identityConflicts and #b.identityConflicts or 0
    local key = tostring(data) .. ":" .. n
    if key == self.navKey then return end
    self.navKey = key
    local groups = {
        { title = getText("IGUI_MVM_Set_Group_Rules"), items = {
            { id = "quota", label = getText("IGUI_MVM_Set_Quota") },
            { id = "guard", label = getText("IGUI_MVM_Section_Guard") } } },
        { title = getText("IGUI_MVM_Set_Group_Paid"), items = { { id = "paid", label = getText("IGUI_MVM_Section_PaidSlots") } } } }
    if data then
        groups[3] = { title = getText("IGUI_MVM_Set_Group_Data"), items = { { id = "identity",
            label = n > 0 and getText("IGUI_MVM_Set_IdentityN", n) or getText("IGUI_MVM_Set_Identity") } } }
    end
    self.nav:setGroups(groups)
    -- 選著的分組不見了（例：MVCK 匯入完、不是 Steam 伺服器）：回到第一組
    if self.nav:getSelected() == nil then self.nav:setSelected("quota", true) end
    self.settingsGroup = self.nav:getSelected()
end

-- 左欄頭（清單之上）：玩家與車輛是篩選籤＋批次開關；伺服器設定整個左欄換成分組導覽（清單與搜尋由殼隱藏）
function FW:layoutAdminLeft(y)
    local x0, right = PAD, PAD + self.listW
    if self.adminPage == "SETTINGS" then
        self:navGroups(self:bucket())
        self.nav:setWidth(self.listW)
        self.nav:setHeight(self.listTop + self.listH - y)
        place(self.nav, x0, y)
        return y
    end
    local x, active = x0, self.adminFilter or "ALL"
    for _, c in ipairs(self.adminChips) do
        c:setActive(c.internal == active)
        if x > x0 and x + c.width > right then x, y = x0, y + self.ch + GAP end
        x = place(c, x, y)
    end
    y = y + self.ch + GAP
    self.batchBox:setChecked(self.batchMode == true, true)
    place(self.batchBox, x0, y + math.floor((self.ch - self.batchBox.height) / 2))
    return y + self.ch + GAP
end

-- 玩家與車輛的右欄（詳情卡以下）：批次設定名額（批次開著時）→ 選到的玩家（只改這位：基本名額、防破壞名額）或車
-- （解除綁定、刪除；地圖、傳送）。全服設定在伺服器設定子頁
function FW:layoutAdminPlayers(row, b)
    if self.batchMode then
        local n = #F.pickedList(self.picked)
        self:heading(getText("IGUI_MVM_Section_Batch", n))
        -- 還沒選人時只有「全選目前清單」：名額欄與送出鈕有選取才出現（送出鈕由 updateEnabled 管啟用，不能拿來表示沒選）
        if n > 0 then
            self:row({ self.batchEntry, self.btnBatch, self.btnBatchDefault, self.btnPickShown, self.btnPickClear })
        else
            self:row({ self.btnPickShown })
        end
        self:gap(PAD)
    end
    local rows = {}
    if row ~= nil and row.kind == "PLAYER" then
        local info = row.info
        if info then
            self:text(getText("IGUI_MVM_Admin_OnlyUser", row.user), "textMuted", nil, nil)
            -- 預填目前基本名額；伺服器值變了（設定／恢復預設後的新快照）才重填，不蓋掉正在輸入的值
            local fill = row.user .. ":" .. info.base
            if self.quotaEntry.forKey ~= fill then self.quotaEntry.forKey = fill; self.quotaEntry:setText(tostring(info.base)) end
            local r = { title = getText("IGUI_MVM_Section_Quota"), buttons = { self.quotaEntry, self.btnQuota } }
            if info.custom then r.buttons[#r.buttons + 1] = self.btnQuotaDefault end
            rows[#rows + 1] = r
            -- 防破壞名額（伺服器只在 SLOTS 模式給 guardBase）：同基本名額，-1＝恢復伺服器預設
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
            self:toolRows(rows)
        end
        if self.batchMode and F.pickable(row) then
            local on = self.picked[row.user] == true
            self.btnPick:setTitle(getText(on and "IGUI_MVM_Btn_PickRemove" or "IGUI_MVM_Btn_PickAdd"))
            self.btnPick:setActive(on)
            self:row({ self.btnPick })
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
        if #r.buttons > 0 then self:toolRows({ r }) end
    end
end

-- 伺服器設定的一項：標題（nil＝沿用組標題）、說明（淡字）、控制項一排
local function setting(self, title, tip, ctrls)
    if title then self:heading(title) end
    if tip then self:text(tip, "textMuted", nil, nil) end
    self:row(ctrls)
    self:gap(PAD)
end

-- 全服設定欄預填伺服器值，值變了才重填（不蓋掉正在輸入的值）
local function prefill(field, value)
    if value ~= nil and field.forValue ~= value then field.forValue = value; field:setText(tostring(value)) end
end

-- 伺服器設定的右欄：左欄選的那一組（self.settingsGroup）。殼在這個子頁不畫詳情卡，從頂端排
function FW:layoutAdminSettings(row, b)
    local g = self.settingsGroup or "quota"
    local mode = b and b.adminGuardMode or MVM.guardModeFor(b)
    if g == "quota" then
        self:heading(getText("IGUI_MVM_Set_Quota"))
        self:text(getText("IGUI_MVM_Set_Note"), "textMuted", nil, nil)
        self:gap(PAD)
        prefill(self.defaultEntry, b and b.adminDefaultQuota)
        prefill(self.releaseEntry, b and b.adminReleaseDays)
        setting(self, getText("IGUI_MVM_Section_DefaultQuota"), getText("IGUI_MVM_DefaultQuota_Tip"), { self.defaultEntry, self.btnDefaultQuota })
        setting(self, getText("IGUI_MVM_Section_ReleaseDays"), getText("IGUI_MVM_ReleaseDays_Tip"), { self.releaseEntry, self.btnReleaseDays })
    elseif g == "guard" then
        self:heading(getText("IGUI_MVM_Section_Guard"))
        self:text(getText("IGUI_MVM_Set_Note"), "textMuted", nil, nil)
        self:gap(PAD)
        for k, c in ipairs(self.guardChips) do c:setActive(k == mode) end
        setting(self, nil, getText("IGUI_MVM_GuardMode_Tip"), self.guardChips)
        if mode == MVM.GUARD.SLOTS then
            prefill(self.guardSlotsEntry, b and b.adminGuardSlots)
            setting(self, getText("IGUI_MVM_Section_GuardSlots"), getText("IGUI_MVM_GuardSlots_Tip"),
                { self.guardSlotsEntry, self.btnGuardSlotsDefault })
        end
    elseif g == "paid" then
        local paid = { self.btnPaidSlots }
        if mode == MVM.GUARD.SLOTS then paid[2] = self.btnPaidGuard end
        setting(self, getText("IGUI_MVM_Section_PaidSlots"), nil, paid)
    elseif g == "identity" and b ~= nil then
        -- 身分驗證只有 Steam 伺服器；匯入前沿用帳號名判定，所以標題寫是否已匯入。衝突帳號全部列出（右欄可捲），
        -- 改綁的確認框只寫個數（「上面列出的」）
        if b.identitySteam then
            setting(self, getText(b.identityImported and "IGUI_MVM_Section_IdentityOn" or "IGUI_MVM_Section_IdentityPending"), nil,
                { self.btnIdentity })
            local names = b.identityConflicts or {}
            if #names > 0 then
                self:heading(getText("IGUI_MVM_Identity_ConflictList", #names))
                self:textLines(self:conflictLines(names), "textMuted", 0)
                self.btnRebind:setTitle(getText("IGUI_MVM_Btn_RebindIdentity", #names))
                self:row({ self.btnRebind })
                self:gap(PAD)
            end
        end
        if b.migrationAvailable then setting(self, getText("IGUI_MVM_Section_MVCK"), nil, { self.btnMigrate }) end
    end
end

-- 改綁衝突的帳號（可能上千個）：每 CHUNK 個一段各自斷行（一次斷整串，越長越慢），名單與欄寬沒變就沿用上次的結果
local CHUNK = 20
function FW:conflictLines(names)
    local c = self.conflictCache
    if c and c.names == names and c.w == self.innerW then return c.lines end
    local sep, lines = getText("IGUI_MVM_ListSep"), {}
    for i = 1, #names, CHUNK do
        local last, parts = math.min(i + CHUNK - 1, #names), {}
        for j = i, last do parts[#parts + 1] = names[j] end
        local s = table.concat(parts, sep) .. (last < #names and sep or "")
        for _, l in ipairs(UI.Text.wrap(s, self.innerW, FS)) do lines[#lines + 1] = l end
    end
    self.conflictCache = { names = names, w = self.innerW, lines = lines }
    return lines
end

function FW:onAdminPage(id)
    self.adminPage = id == "SETTINGS" and "SETTINGS" or nil
    self.pane:setYScroll(0)
    self.dirty = true
end

function FW:onSettingsGroup(id)
    self.settingsGroup = id
    self.pane:setYScroll(0)
    self:layoutDetail()
end

function FW:onAdminFilter(button)
    local id = button.internal
    self.adminFilter = id ~= "ALL" and id or nil
    self.pane:setYScroll(0)
    self.dirty = true
end

-- 批次開關：開著時清單的玩家列畫加入批次的開關（殼的 Cell 讀 batchMode）；關掉就清掉選取（看不到的選取不該被送出）
function FW:onBatchMode(checked)
    self.batchMode = checked == true
    if not self.batchMode then F.clearPicks(self.picked) end
    self.dirty = true
end

-- 重新整理：只重抓管理總表，選取、捲動、子頁、篩選與批次選取都保留
function FW:onAdminRefresh() self:refreshAdmin() end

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
        w:adminSend("adminRecover", { expectedOid = row.oid, op = "RELEASE" }, done("IGUI_MVM_Btn_AdminRelease", F.displayName(row)))
    end, { ok = "IGUI_MVM_Btn_AdminRelease", danger = true })
end

-- 管理員刪車：伺服器自己找已載入的車，沒載入回 NOT_LOADED。不依載入狀態停用：客戶端認不出隔離中（沒見證）的車
function FW:onAdminDelete()
    local row = self.current; if not row or row.kind == "PLAYER" then return end
    self:confirm("IGUI_MVM_ConfirmAdminDelete", { row.owner or getText("IGUI_MVM_Admin_NoOwner"), F.displayName(row) }, function(w)
        w:adminSend("adminDeleteVehicle", { expectedOid = row.oid }, done("IGUI_MVM_Btn_AdminDelete", F.displayName(row)))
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
    self:adminSend("adminSetQuota", { usernames = { row.user }, amount = n }, done("IGUI_MVM_Btn_Quota", row.user))
end

function FW:onQuotaDefault()
    local row = self.current; if not (row and row.kind == "PLAYER" and row.info) then return end
    self:adminSend("adminSetQuota", { usernames = { row.user }, amount = -1 }, done("IGUI_MVM_Btn_QuotaDefault", row.user))
end

-- 批次選取變了：清單的批次開關每幀讀 picked（殼的 Cell:render），詳情區的已選人數與按鈕要重排
function FW:togglePick(row)
    if not self.batchMode or not F.togglePick(self.picked, row) then return false end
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

-- 全服設定（影響所有玩家）：先確認，寫出伺服器現在的值與新值；變嚴（F.settingDanger）用危險樣式。取消就不送。
-- 帶上確認框寫的舊值：別的管理員先改過了，伺服器回 SETTING_CHANGED（adminSend 接著重抓總表，再按一次就是新的舊值）
local function applySetting(self, kind, field, hi, errKey, old, confirmKey, command, savedKey)
    local n = wholeIn(field, 0, hi)
    if n == nil then return self:fieldError(field, errKey) end
    self:confirm(confirmKey, { tostring(old or "-"), n }, function(w)
        w:adminSend(command, { amount = n, expected = old }, function(ack) return getText(savedKey, ack.amount) end)
    end, { ok = "IGUI_MVM_Btn_Apply", danger = old ~= nil and F.settingDanger(kind, old, n) })
end

-- 全服預設名額＝沙盒 ClaimsPerPlayer（0–20）；伺服器存檔成功才回 ok
function FW:onDefaultQuota()
    local b = self:bucket()
    applySetting(self, "QUOTA", self.defaultEntry, 20, "IGUI_MVM_NeedDefaultRange", b and b.adminDefaultQuota,
        "IGUI_MVM_ConfirmSetDefaultQuota", "adminSetDefaultQuota", "IGUI_MVM_DefaultQuotaSaved")
end

-- 閒置解除天數＝沙盒 InactivityReleaseDays（0–365，0＝不解除）；伺服器存檔成功才回 ok
function FW:onReleaseDays()
    local b = self:bucket()
    applySetting(self, "RELEASE_DAYS", self.releaseEntry, 365, "IGUI_MVM_NeedReleaseRange", b and b.adminReleaseDays,
        "IGUI_MVM_ConfirmSetReleaseDays", "adminSetReleaseDays", "IGUI_MVM_ReleaseDaysSaved")
end

-- 停車保全模式＝沙盒 ParkedGuard（1 關、2 全部綁定的車、3 依保全名額）：按亮著的那顆不動；換模式先確認，
-- 關閉是破壞性的（所有車又會被武器打壞）。伺服器存檔成功才回 ok
function FW:onGuardMode(button)
    local b = self:bucket()
    local n, cur = button.internal, b and b.adminGuardMode or MVM.guardModeFor(b)
    if n == cur then return end
    local slots = n == MVM.GUARD.SLOTS and (b and b.adminGuardSlots or MVM.guardSlotsDefault()) or nil
    self:confirm("IGUI_MVM_ConfirmGuardMode_" .. n, slots, function(w)
        w:adminSend("adminSetGuardMode", { mode = n, expected = b and b.adminGuardMode }, function(ack)
            return getText("IGUI_MVM_GuardModeSaved", getText("IGUI_MVM_GuardMode_" .. tostring(ack.mode or n)))
        end)
    end, { ok = "IGUI_MVM_Btn_SetGuardMode", okArg = getText("IGUI_MVM_GuardMode_" .. n), danger = n == MVM.GUARD.OFF })
end

-- 每位玩家的免費保全名額＝沙盒 GuardSlotsPerPlayer（0–20）；伺服器存檔成功才回 ok
function FW:onGuardSlotsDefault()
    local b = self:bucket()
    applySetting(self, "GUARD_SLOTS", self.guardSlotsEntry, 20, "IGUI_MVM_NeedDefaultRange", b and b.adminGuardSlots,
        "IGUI_MVM_ConfirmSetGuardSlots", "adminSetGuardSlots", "IGUI_MVM_GuardSlotsSaved")
end

-- 單一玩家的保全名額（0–100），-1＝恢復伺服器預設
function FW:onGuardQuota()
    local row = self.current; if not (row and row.kind == "PLAYER" and row.info) then return end
    local n = wholeIn(self.guardQuotaEntry, 0, 100)
    if n == nil then return self:fieldError(self.guardQuotaEntry, "IGUI_MVM_NeedQuotaRange") end
    self:adminSend("adminSetGuardQuota", { usernames = { row.user }, amount = n }, done("IGUI_MVM_Btn_GuardQuota", row.user))
end

function FW:onGuardQuotaDefault()
    local row = self.current; if not (row and row.kind == "PLAYER" and row.info) then return end
    self:adminSend("adminSetGuardQuota", { usernames = { row.user }, amount = -1 }, done("IGUI_MVM_Btn_QuotaDefault", row.user))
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

-- 衝突改綁：帳號全部列在右欄，確認框只寫個數；結果照伺服器實際改綁的數目
function FW:onRebindIdentity()
    local b = self:bucket()
    local names = b and b.identityConflicts or {}
    if #names == 0 then return end
    self:confirm("IGUI_MVM_ConfirmRebindIdentity", #names, function(w)
        w:adminSend("adminIdentity", { op = "REBIND" }, function(ack) return getText("IGUI_MVM_IdentityRebound", ack.rebound or 0) end)
    end, { ok = "IGUI_MVM_Btn_Rebind", danger = true })
end

function FW:onPaidSlots()
    if MVM.PaidSlotsWindow then MVM.PaidSlotsWindow.open(self.win, MVM.ECON_PRODUCT) else self:say("IGUI_MVM_NeedFramework", nil) end
end

function FW:onPaidGuard()
    if MVM.PaidSlotsWindow then MVM.PaidSlotsWindow.open(self.win, MVM.GUARD_PRODUCT) else self:say("IGUI_MVM_NeedFramework", nil) end
end
