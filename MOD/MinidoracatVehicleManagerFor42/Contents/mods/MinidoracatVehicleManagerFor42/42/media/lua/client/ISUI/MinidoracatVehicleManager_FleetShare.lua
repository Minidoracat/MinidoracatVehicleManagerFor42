-- 車隊視窗的分享：車主的車右欄「目前分享給」與「新增分享」，以及陣營分享暫停（「我的車」最上面那列）的恢復頁。
-- 殼（清單、分頁、排版工具、送出與確認）在 FleetWindow.lua；harness 可測的邏輯放在 MVM.FleetUI（F.*）
require "ISUI/MinidoracatVehicleManager_FleetWindow"

local MVM = MinidoracatVehicleManager
local FW = MVM.FleetWindow
if FW == nil then return end -- 框架版本不足時殼不建視窗（只記一行 log）
local F = MVM.FleetUI
local UI = MinidoracatUI.v1
local theme, U = FW.theme, FW.util
local GAP, PAD, FS = U.GAP, U.PAD, U.FS
local place, measure, fit = U.place, U.measure, U.fit

function FW:buildShare()
    self.userEntry = self:adopt(self:field(180, getText("IGUI_MVM_UserHint"), nil), false)
    self.btnAddMember = self:adopt(self:button(getText("IGUI_MVM_Btn_AddMember"), FW.onAddMember, "primary", nil), true)
    self.btnFaction = self:adopt(self:button(getText("IGUI_MVM_Btn_FactionOn"), FW.onFaction, nil, nil), true)
    self.btnPublic = self:adopt(self:button(getText("IGUI_MVM_Btn_PublicOn"), FW.onPublic, nil, nil), true)
    -- 新增分享時要給的權限：短名稱、寬度照標籤（欄數在 layoutDetail 依最寬的一個決定，各語系都不重疊）。
    -- 切換時重排：標題列的「全選／全不選」跟著現在勾的狀態
    self.checks = {}
    for i, a in ipairs(F.SHAREABLE) do
        local cb = UI.Checkbox.new({ x = 0, y = 0, label = getText("IGUI_MVM_ActionShort_" .. a), theme = theme, target = self,
            onChange = FW.onShareCheck })
        cb.internal = a
        self.checks[i] = self:adopt(cb, false)
    end
    self.btnCheckAll = self:adopt(self:button(getText("IGUI_MVM_Btn_CheckAll"), FW.onCheckAll, nil, nil), false)
    self.btnCheckAll:setTooltip(getText("IGUI_MVM_CheckAll_Tip"))
    -- 陣營分享暫停（「我的車」最上面那列）的恢復：全選／全不選、每台一個勾選（restoreBox 用到才建）、恢復 N 台
    self.btnRestoreAll = self:adopt(self:button(getText("IGUI_MVM_Btn_CheckAll"), FW.onRestoreAll, nil, nil), false)
    self.btnRestoreNone = self:adopt(self:button(getText("IGUI_MVM_Btn_CheckNone"), FW.onRestoreNone, nil, nil), false)
    self.btnRestore = self:adopt(self:button(getText("IGUI_MVM_Btn_RestoreN", 0), FW.onRestore, "primary", nil), true)
    self.restoreBoxes, self.restorePick = {}, {}
    -- 目前的分享：所有人、陣營、每位成員各一顆停止／移除鈕（x 圖示，標題「對象：權限」，提示寫動作）
    self.btnPublicOff = self:adopt(self:button("", FW.onPublicOff, "normal", "close"), true)
    self.btnFactionOff = self:adopt(self:button("", FW.onFactionOff, "normal", "close"), true)
    self.memberButtons = {}
    for i = 1, 16 do self.memberButtons[i] = self:adopt(self:button("", FW.onRemoveMember, "normal", "close"), true) end
end

-- 權限開關：欄寬＝最寬的標籤，放得下幾欄就排幾欄（最多 4），任何語系都不重疊
function FW:checkGrid(y)
    local widest = 0
    for _, cb in ipairs(self.checks) do widest = math.max(widest, cb.width) end
    local usable = self.detailW - 8
    local cols = math.max(1, math.min(4, math.floor((usable + GAP) / (widest + GAP * 2))))
    local colW = math.floor(usable / cols)
    for i, cb in ipairs(self.checks) do
        local col = (i - 1) % cols
        place(cb, self.detailX + col * colW, y)
        if col == cols - 1 or i == #self.checks then y = y + cb.height + GAP end
    end
    return y
end

-- 車主的車（layoutOwner 的動作列與保全開關之下）：目前分享給（所有人、陣營、成員各一顆停止鈕）→ 新增分享
-- （先勾權限、再選對象）。回傳內容底端 y
function FW:layoutShareSection(row, y)
    local shares = {}
    local function share(btn, who, bits, tip)
        btn:setTitle(getText("IGUI_MVM_ShareRow", who, F.actionsText(bits)))
        btn:setTooltip(tip)
        shares[#shares + 1] = btn
    end
    if (row.publicBits or 0) > 0 then
        share(self.btnPublicOff, getText("IGUI_MVM_Everyone"), row.publicBits, getText("IGUI_MVM_StopPublic", F.actionsText(row.publicBits)))
    end
    if row.factionShare then
        local who = getText(row.factionState == "SUSPENDED" and "IGUI_MVM_Share_FactionSuspended" or "IGUI_MVM_Share_Faction",
            tostring(row.factionName or "?"))
        share(self.btnFactionOff, who, row.factionActionBits or 0, getText("IGUI_MVM_StopFaction", F.actionsText(row.factionActionBits or 0)))
    end
    for i, g in ipairs(row.grants or {}) do
        local mb = self.memberButtons[i]
        if mb == nil then break end
        mb.internal = g.user
        share(mb, g.user, g.bits, getText("IGUI_MVM_Btn_RemoveMember", g.user, F.actionsText(g.bits)))
    end
    if #shares > 0 then
        y = self:heading("IGUI_MVM_Section_Members", y, nil)
        -- 等寬兩欄（看起來是一張清單，不是長短不一的按鈕）；標題太長時截字，提示文字有全文
        local cols = self.detailW >= 360 and 2 or 1
        local colW = math.floor((self.detailW - 8 - GAP * (cols - 1)) / cols)
        for i, c in ipairs(shares) do
            c:setWidth(colW)
            local col = (i - 1) % cols
            place(c, self.detailX + col * (colW + GAP), y)
            if col == cols - 1 or i == #shares then y = y + c.height + GAP end
        end
        y = y + PAD
    end
    y = self:shareHeading(y)
    y = self:checkGrid(y)
    return self:flow({ self.userEntry, self.btnAddMember, self.btnFaction, self.btnPublic }, y)
end

-- 「新增分享」標題列：右側放「全選／全不選」（全部打開時變全不選），標題與按鈕同一列、不多佔一列；
-- 寬度不夠時標題在上、按鈕另起一列
function FW:shareHeading(y)
    local all = true
    for _, cb in ipairs(self.checks) do if not cb:getChecked() then all = false end end
    local btn = self.btnCheckAll
    btn:setTitle(getText(all and "IGUI_MVM_Btn_CheckNone" or "IGUI_MVM_Btn_CheckAll"))
    local title = getText("IGUI_MVM_Section_Share")
    local right = self.detailX + self.detailW - 8 -- 右緣留給捲軸
    if self.detailX + measure(title, FS) + GAP * 2 + btn.width > right then
        return self:flow({ btn }, self:headingText(title, y))
    end
    self.headings[#self.headings + 1] = { text = title, y = y + math.floor((self.ch - self.fh) / 2) }
    place(btn, right - btn.width, y)
    return y + self.ch + GAP
end

-- 陣營分享暫停（「我的車」最上面那列）：每台一個勾選（預設全勾，記在 restorePick、跨重排保留）、全選／全不選，
-- 按「恢復 N 台」一次送出（伺服器 restoreFactionShare）。勾選標籤＝車名＋原本給陣營的權限，太長截字
function FW:layoutRestore(g, y)
    y = self:heading("IGUI_MVM_Section_Restore", y, nil)
    y = self:flow({ self.btnRestoreAll, self.btnRestoreNone }, y)
    local n, labelW = 0, self.detailW - 8 - 44 -- 44＝開關寬 36＋間距 8（Checkbox）
    for i, row in ipairs(g.rows) do
        local cb = self:restoreBox(i)
        if self.restorePick[row.oid] == nil then self.restorePick[row.oid] = true end
        local label = fit(F.displayName(row) .. getText("IGUI_MVM_Sep") .. F.actionsText(row.factionActionBits), labelW)
        cb.internal = row.oid
        cb:setLabel(label)
        cb:setWidth(44 + measure(label, FS))
        cb:setChecked(self.restorePick[row.oid], true)
        place(cb, self.detailX, y)
        y = y + cb.height + GAP
        if self.restorePick[row.oid] then n = n + 1 end
    end
    self.btnRestore:setTitle(getText("IGUI_MVM_Btn_RestoreN", n))
    return self:flow({ self.btnRestore }, y + GAP)
end

-- 恢復清單的第 i 個勾選：用到才建，建好就登記成詳情控制項（隱藏、捲動、鍵盤目標都照其他詳情控制項）
function FW:restoreBox(i)
    local cb = self.restoreBoxes[i]
    if cb then return cb end
    cb = self:adopt(UI.Checkbox.new({ x = 0, y = 0, label = "", theme = theme, target = self, onChange = FW.onRestorePick }), false)
    self.restoreBoxes[i] = cb
    return cb
end

function FW:checkedBits()
    local list = {}
    for _, cb in ipairs(self.checks) do if cb:getChecked() then list[#list + 1] = cb.internal end end
    return F.listToBits(list)
end

-- 分享送出成功就清空權限開關（和帳號欄）：它們是「這次要給的權限」，留著會被當成這台車現在的分享
function FW:sendShare(command, args)
    self:send(command, args, function()
        for _, cb in ipairs(self.checks) do cb:setChecked(false, true) end
        if command == "addMember" then self.userEntry:setText("") end
        return getText("IGUI_MVM_Done")
    end)
end

function FW:onAddMember()
    local row = self.current; if not row then return end
    local user, bits = self.userEntry:getText() or "", self:checkedBits()
    if user == "" or bits == 0 then return self:say("IGUI_MVM_NeedUserAndActions", nil) end
    self:sendShare("addMember", { expectedOid = row.oid, username = user, actionBits = bits })
end

-- 陣營：開啟用勾選的權限；已開時再按＝改成勾選的權限
function FW:onFaction()
    local row = self.current; if not row then return end
    local bits = self:checkedBits()
    if bits == 0 then return self:say("IGUI_MVM_NeedActions", nil) end
    self:sendShare("setFactionShare", { expectedOid = row.oid, expectedEpoch = row.epoch, enabled = true, actionBits = bits })
end

function FW:onFactionOff()
    local row = self.current; if not row then return end
    self:send("setFactionShare", { expectedOid = row.oid, expectedEpoch = row.epoch, enabled = false, actionBits = 0 }, nil)
end

-- 權限開關切換：重排（標題列的全選／全不選跟著變）
function FW:onShareCheck() self:layoutDetail() end

-- 全選／全不選：全部打開時按＝全部關掉，否則全部打開（含拆零件、拖曳、查看位置；公開給所有人時仍只帶允許公開的）
function FW:onCheckAll()
    local all = true
    for _, cb in ipairs(self.checks) do if not cb:getChecked() then all = false end end
    for _, cb in ipairs(self.checks) do cb:setChecked(not all, true) end
    self:layoutDetail()
end

-- 恢復清單的勾選：記在 restorePick（oid → 是否恢復），重排更新「恢復 N 台」
function FW:onRestorePick(checked, box)
    if box and box.internal then self.restorePick[box.internal] = checked == true end
    self:layoutDetail()
end

function FW:pickRestore(value)
    local g = self.current; if not (g and g.kind == "FPAUSE") then return end
    for _, row in ipairs(g.rows) do self.restorePick[row.oid] = value end
    self:layoutDetail()
end

function FW:onRestoreAll() self:pickRestore(true) end
function FW:onRestoreNone() self:pickRestore(false) end

-- 一次恢復勾選的車（伺服器逐台再驗：自己的、仍在同名陣營）；成功跳通知，有沒恢復的寫出台數與第一個原因。
-- 恢復過後剩下還暫停的車回到預設全勾（下次打開不是「恢復 0 台」）
function FW:onRestore()
    local g = self.current; if not (g and g.kind == "FPAUSE") then return end
    local oids = {}
    for _, row in ipairs(g.rows) do if self.restorePick[row.oid] then oids[#oids + 1] = row.oid end end
    if #oids == 0 then return self:say("IGUI_MVM_Restore_PickOne", nil) end
    self:send("restoreFactionShare", { oids = oids }, function(ack)
        if ack.ok then self.restorePick = {} end
        local failed = ack.failed or 0
        local text = failed > 0 and getText("IGUI_MVM_Restore_Partial", ack.restored or 0, failed, MVM.reasonText(ack.failReason))
            or getText("IGUI_MVM_Restore_Done", ack.restored or 0)
        MVM.notify(getSpecificPlayer(0), text, failed > 0)
        return text
    end)
end

-- 公開給所有人：只帶得了公開允許的動作；先確認（陌生人也能用）
function FW:onPublic()
    local row = self.current; if not row then return end
    local bits = F.publicBits(self:checkedBits())
    if bits == 0 then return self:say("IGUI_MVM_NeedPublicActions", nil) end
    self:confirm("IGUI_MVM_ConfirmPublic", F.actionsText(bits), function(w)
        w:sendShare("setPublicShare", { expectedOid = row.oid, expectedEpoch = row.epoch, actionBits = bits })
    end, { ok = "IGUI_MVM_Btn_PublicOn" })
end

function FW:onPublicOff()
    local row = self.current; if not row then return end
    self:send("setPublicShare", { expectedOid = row.oid, expectedEpoch = row.epoch, actionBits = 0 }, nil)
end

function FW:onRemoveMember(button)
    local row = self.current; if not row then return end
    local user = button.internal
    self:send("removeMember", { expectedOid = row.oid, username = user }, function() return getText("IGUI_MVM_MemberRemoved", user) end)
end
