-- 車隊視窗的分享管理頁（車主的車按「管理分享」打開：目前分享給、編輯或停止、新增分享），以及陣營分享暫停
-- （「我的車」最上面那列）的恢復頁。殼（清單、分頁、排版工具、送出與確認）在 FleetWindow.lua；harness 可測的邏輯
-- （草稿是否還有效、送出的指令與參數、權限變更摘要）放在 MVM.FleetUI（F.share*）
require "ISUI/MinidoracatVehicleManager_FleetWindow"

local MVM = MinidoracatVehicleManager
local FW = MVM.FleetWindow
if FW == nil then return end -- 框架版本不足時殼不建視窗（只記一行 log）
local F = MVM.FleetUI
local UI = MinidoracatUI.v1
local theme, U = FW.theme, FW.util
local GAP, PAD, FS = U.GAP, U.PAD, U.FS
local place, measure, fit = U.place, U.measure, U.fit

local MAX_MEMBERS = 16

-- 公開給所有人時只看得到 MVM.PUBLIC_MASK 內的開關
local function applicable(target, cb) return target ~= "public" or MVM.hasBit(MVM.PUBLIC_MASK, MVM.ACTIONS[cb.internal]) end

local function myFaction()
    local p = getSpecificPlayer(0)
    local f = p and Faction and Faction.getPlayerFaction and Faction.getPlayerFaction(p)
    return f and f:getName() or nil
end

function FW:buildShare()
    self.btnBack = self:adopt(self:button(getText("IGUI_MVM_Btn_BackToCar"), FW.onShareBack, "ghost", "chevronLeft"), false)
    -- 目前分享給：每個對象一列「編輯」「停止分享」（停止先確認）。memberButtons／btnFactionOff／btnPublicOff 是停止鈕的舊名（E2E 讀）
    local function shareRow(stop)
        return { edit = self:adopt(self:button(getText("IGUI_MVM_Btn_ShareEdit"), FW.onShareEdit, nil, nil), true),
            stop = self:adopt(self:button(getText("IGUI_MVM_Btn_StopShare"), stop, "danger", nil), true) }
    end
    self.publicRow, self.factionRow = shareRow(FW.onPublicOff), shareRow(FW.onFactionOff)
    self.btnPublicOff, self.btnFactionOff = self.publicRow.stop, self.factionRow.stop
    self.memberRows, self.memberButtons = {}, {}
    for i = 1, MAX_MEMBERS do
        self.memberRows[i] = shareRow(FW.onRemoveMember)
        self.memberButtons[i] = self.memberRows[i].stop
    end
    -- 新增／編輯：對象分頁、帳號欄（常駐說明）、權限開關、摘要、送出
    self.shareTabs = self:adopt(UI.Tabs.new({ x = 0, y = 0, height = self.ch, theme = theme, target = self, onSelect = FW.onShareTarget,
        selected = "player", items = {
            { id = "player", label = getText("IGUI_MVM_Share_Tab_Player") },
            { id = "faction", label = getText("IGUI_MVM_Share_Tab_Faction") },
            { id = "public", label = getText("IGUI_MVM_Everyone") } } }), false)
    self.userEntry = self:adopt(self:field(180, getText("IGUI_MVM_UserHint"), nil), false)
    self.checks = {}
    for i, a in ipairs(F.SHAREABLE) do
        local cb = UI.Checkbox.new({ x = 0, y = 0, label = getText("IGUI_MVM_ActionShort_" .. a), theme = theme, target = self,
            onChange = FW.onShareCheck })
        cb.internal = a
        self.checks[i] = self:adopt(cb, false)
    end
    self.btnCheckAll = self:adopt(self:button(getText("IGUI_MVM_Btn_CheckAll"), FW.onCheckAll, "ghost", nil), false)
    self.btnCheckAll:setTooltip(getText("IGUI_MVM_CheckAll_Tip"))
    self.btnShareCancel = self:adopt(self:button(getText("IGUI_MVM_Btn_CancelEdit"), FW.onShareCancel, "ghost", nil), false)
    -- 送出鈕的標題與能不能按由 shareLive 每幀對草稿（不進 actionButtons：updateEnabled 會把它全部打開）
    self.btnShareSubmit = self:adopt(self:button(getText("IGUI_MVM_Btn_AddMember"), FW.onShareSubmit, "primary", nil), false)
    self.shareCache = {}
    self.shareLive = function() return self:draftLine() end
    -- 陣營分享暫停（「我的車」最上面那列）的恢復：全選／全不選、每台一個勾選（restoreBox 用到才建）、恢復 N 台
    self.btnRestoreAll = self:adopt(self:button(getText("IGUI_MVM_Btn_CheckAll"), FW.onRestoreAll, nil, nil), false)
    self.btnRestoreNone = self:adopt(self:button(getText("IGUI_MVM_Btn_CheckNone"), FW.onRestoreNone, nil, nil), false)
    self.btnRestore = self:adopt(self:button(getText("IGUI_MVM_Btn_RestoreN", 0), FW.onRestore, "primary", nil), true)
    self.restoreBoxes, self.restorePick = {}, {}
end

-- ------------------------------------------------------------ 草稿 ---
-- 草稿＝權限開關與帳號欄；self.share 記對象與模式（F.shareSync 說明）。草稿變更不重排（重排會打斷輸入）

function FW:checkedBits()
    local bits = 0
    for _, cb in ipairs(self.checks) do if cb:getChecked() then bits = bits + MVM.ACTIONS[cb.internal] end end
    return bits
end

function FW:setChecks(bits)
    for _, cb in ipairs(self.checks) do cb:setChecked(MVM.hasBit(bits, MVM.ACTIONS[cb.internal]), true) end
end

-- 「全選／全不選」：看得到的開關全部打開時變全不選；標題變了靠右重放（同一列，不重排）
function FW:syncCheckAll()
    local s, all = self.share, true
    for _, cb in ipairs(self.checks) do
        if not cb:getChecked() and applicable(s and s.target, cb) then all = false end
    end
    local btn = self.btnCheckAll
    btn:setTitle(getText(all and "IGUI_MVM_Btn_CheckNone" or "IGUI_MVM_Btn_CheckAll"))
    btn:setX(self.innerW - btn.width)
    return all
end

-- 草稿的帳號：編輯玩家用草稿記的帳號（帳號欄停用），新增用帳號欄
function FW:draftUser()
    local s = self.share
    if s.mode == "edit" then return s.user or "" end
    return self.userEntry:getText()
end

-- 對象的顯示名（摘要、送出鈕、通知）；新增玩家沒填帳號、沒有陣營時回 nil
function FW:draftWho(user)
    local s = self.share
    if s.mode == "edit" then return s.who end
    if s.target == "player" then return user ~= "" and F.shareWho("player", user) or nil end
    if s.target == "faction" then return s.faction and F.shareWho("faction", s.faction) or nil end
    return F.shareWho("public", nil)
end

-- 送出前的原權限，一律讀最新的車隊資料（送出後等回覆時伺服器已改過也跟上）：玩家是那個帳號現在的權限（新增時填到現有成員也是，
-- 伺服器 addMember 整組取代）；陣營、所有人只在編輯時算（新增或重新分享＝0）
function FW:draftBase(user)
    local s = self.share
    local b = self:bucket()
    local row = b and b.rows and b.rows[s.oid]
    if s.target == "player" then return F.memberBits(row, user) end
    if s.mode ~= "edit" or row == nil then return 0 end
    return (s.target == "public" and row.publicBits or row.factionActionBits) or 0
end

-- 摘要行（liveText 每幀呼叫）：帳號、權限、處理中有變才重組並斷行（行數變了請殼重排），順便更新送出鈕的標題、位置與能不能按
function FW:draftLine()
    local s = self.share
    if s == nil then return nil end
    local c = self.shareCache
    local user, bits = self:draftUser(), self:checkedBits()
    if s.target == "public" then bits = F.publicBits(bits) end
    local b = self:bucket()
    local busy = self.pending ~= nil or (b ~= nil and b.status == "RECOVERY_REQUIRED")
    if c.share == s and c.user == user and c.bits == bits and c.busy == busy then return c.lines, "textMuted" end
    c.share, c.user, c.bits, c.busy = s, user, bits, busy
    local who, base = self:draftWho(user), self:draftBase(user)
    c.lines = who and UI.Text.wrap(F.shareSummary(who, base, bits), self.innerW, FS) or nil
    local rows = c.lines and math.max(1, #c.lines) or 1
    if rows ~= (c.rows or 1) then c.rows, self.relayout = rows, true end
    local btn, cancel, title = self.btnShareSubmit, self.btnShareCancel, nil
    if base > 0 then title = getText("IGUI_MVM_Btn_ShareUpdate", who)
    elseif s.target == "player" then title = user ~= "" and getText("IGUI_MVM_Btn_SharePlayer", user) or getText("IGUI_MVM_Btn_AddMember")
    elseif s.target == "faction" then title = s.faction and getText("IGUI_MVM_Btn_ShareFaction", s.faction) or getText("IGUI_MVM_Btn_FactionOn")
    else title = getText("IGUI_MVM_Btn_PublicOn") end
    btn:setTitle(title)
    -- 取消編輯放在送出鈕左邊：兩顆合起來不超過右欄寬（送出鈕標題太長就截）
    local room = self.innerW - (cancel:getIsVisible() and cancel.width + GAP or 0)
    if btn.width > room then btn:setWidth(room) end
    btn:setX(self.innerW - btn.width)
    if cancel:getIsVisible() then cancel:setX(btn.x - GAP - cancel.width) end
    -- 編輯器的送出規則：權限 0、沒填帳號、權限沒有變更時不能送
    btn:setEnabled(not busy and who ~= nil and F.shareRequest(s, bits, user) ~= nil and (base == 0 or bits ~= base))
    return c.lines, "textMuted"
end

-- 回到新增模式（玩家分頁、草稿清空）：送出成功、取消編輯、停止的就是正在編輯的對象
function FW:resetDraft()
    local s = self.share
    s.mode, s.target, s.user, s.who, s.locked, s.faction, s.leader = "new", "player", nil, nil, nil, nil, nil
    self.shareTabs:setSelected("player", true)
    self:setChecks(0)
    self.userEntry:setText("")
end

-- 「管理分享」（車輛頁的按鈕）：草稿只屬於這台（oid／epoch），換車、那台不見或 epoch 換了就關頁（F.shareSync）
function FW:openShare(row)
    if not F.canShare(row) then return end
    self.share = { oid = row.oid, epoch = row.epoch, mode = "new", target = "player" }
    self:resetDraft()
    self.pane:setYScroll(0)
    self:layoutDetail()
end

function FW:onShareBack()
    self.share = nil
    self:setChecks(0)
    self.userEntry:setText("")
    self.pane:setYScroll(0)
    self:layoutDetail()
end

-- 換對象分頁：陣營或所有人已經分享過就直接編輯（預填現有權限）；從編輯切走時清空權限；切到所有人時關掉不能公開的開關
function FW:onShareTarget(id)
    local s = self.share; if not s then return end
    local b = self:bucket()
    local row = b and b.rows and b.rows[s.oid]
    if s.mode == "edit" then self:setChecks(0) end
    s.target, s.mode, s.user, s.who, s.faction, s.leader = id, "new", nil, nil, nil, nil
    if id ~= "player" and row then
        local mine = myFaction()
        for _, t in ipairs(F.shareTargets(row)) do
            if t.target == id and F.shareEditable(t, mine) then
                s.mode, s.who, s.faction, s.leader = "edit", t.who, t.name, t.leader
                self:setChecks(t.bits)
            end
        end
    end
    if id == "public" then self:setChecks(F.publicBits(self:checkedBits())) end
    self:layoutDetail()
end

-- 列上的「編輯」：對象分頁鎖住、帳號欄停用，開關預填現有權限
function FW:onShareEdit(button)
    local s, t = self.share, button.internal
    if not (s and t) then return end
    s.target, s.mode, s.user, s.who, s.locked, s.faction, s.leader = t.target, "edit", t.user, t.who, true, t.name, t.leader
    self.shareTabs:setSelected(t.target, true)
    self:setChecks(t.bits)
    self.userEntry:setText(t.user or "")
    self:layoutDetail()
end

-- 編輯的對象已不在（F.shareSync 回 "new"，例：陣營換了領袖、成員被移除）：轉新增並清空權限勾選。
-- 不清的話同一次按壓或「再試一次」會把舊對象的權限當新增送出（陣營會改綁新領袖，要車主另外確認）
function FW:shareTargetGone()
    local s = self.share
    s.mode, s.leader = "new", nil
    self:setChecks(0)
end

function FW:onShareCancel()
    if not self.share then return end
    self:resetDraft()
    self:layoutDetail()
end

function FW:onShareCheck() self:syncCheckAll() end

-- 全選／全不選（只動看得到的開關：公開給所有人時是允許公開的 5 項）
function FW:onCheckAll()
    local target = self.share and self.share.target
    local all = self:syncCheckAll()
    for _, cb in ipairs(self.checks) do if applicable(target, cb) then cb:setChecked(not all, true) end end
    self:syncCheckAll()
end

-- 送出：指令與參數只由 F.shareRequest 依草稿組（車取草稿的 oid／epoch）。公開先確認。回覆晚到（頁已關或換車）就只通知
function FW:onShareSubmit()
    local s = self.share; if not s then return end
    local user, bits = self:draftUser(), self:checkedBits()
    local cmd, args = F.shareRequest(s, bits, user)
    if cmd == nil then
        if s.target == "player" and user == "" then return self:fieldError(self.userEntry, "IGUI_MVM_NeedUserAndActions") end
        return self:say(s.target == "public" and "IGUI_MVM_NeedPublicActions" or "IGUI_MVM_NeedActions", nil)
    end
    local who = self:draftWho(user) or F.shareWho(s.target, user)
    local done = self:draftBase(user) > 0 and "IGUI_MVM_Share_Updated" or "IGUI_MVM_Share_Done"
    local target, mode, faction = s.target, s.mode, s.faction
    local function go(w)
        w:send(cmd, args, function()
            -- 只清送出的那份草稿：關頁重開過、或等回覆時換了對象分頁、帳號或權限就留著
            if w.share == s and s.target == target and s.mode == mode and s.faction == faction and w:draftUser() == user
                and w:checkedBits() == bits then w:resetDraft() end
            return getText(done, who)
        end)
    end
    if s.target == "public" then
        return self:confirm("IGUI_MVM_ConfirmPublic", F.actionsText(args.actionBits), go, { ok = "IGUI_MVM_Btn_PublicOn" })
    end
    go(self)
end

-- 停止分享（玩家、陣營、所有人）：先確認（danger）。停的就是正在編輯的對象時回到新增，不再跳「已不在名單」
function FW:stopShare(target, user, who, command, args)
    local s = self.share; if not s then return end
    local b = self:bucket()
    local row = b and b.rows and b.rows[s.oid]
    self:confirm("IGUI_MVM_ConfirmStopShare", { who, row and F.displayName(row) or "?" }, function(w)
        w:send(command, args, function()
            local cur = w.share
            if cur == s and cur.mode == "edit" and cur.target == target and (target ~= "player" or cur.user == user) then
                w:resetDraft()
            end
            return getText("IGUI_MVM_Share_Stopped", who)
        end)
    end, { ok = "IGUI_MVM_Btn_StopShare", danger = true })
end

function FW:onRemoveMember(button)
    local s = self.share; if not s then return end
    local user = button.internal
    self:stopShare("player", user, F.shareWho("player", user), "removeMember", { expectedOid = s.oid, username = user })
end

function FW:onFactionOff()
    local s = self.share; if not s then return end
    local t = self.factionRow.stop.share
    self:stopShare("faction", nil, t and t.who or F.shareWho("faction", nil), "setFactionShare",
        { expectedOid = s.oid, expectedEpoch = s.epoch, enabled = false, actionBits = 0 })
end

function FW:onPublicOff()
    local s = self.share; if not s then return end
    self:stopShare("public", nil, F.shareWho("public", nil), "setPublicShare", { expectedOid = s.oid, expectedEpoch = s.epoch, actionBits = 0 })
end

-- ------------------------------------------------------------ 排版 ---
-- 分享頁（layoutPage 在 self.share 有值時呼叫；資料只讀 b.rows[share.oid]，不讀目前選取）
function FW:layoutShare(_, b)
    local s = self.share
    local car = b.rows[s.oid]
    if s.mode ~= "edit" then s.locked = nil end
    -- 陣營：新增是車主現在的陣營；編輯是那列的陣營（只有現在仍在那個陣營才能編輯，F.shareEditable）。送出時帶給伺服器核對
    if s.target ~= "faction" then s.faction = nil elseif s.mode ~= "edit" then s.faction = myFaction() end
    self.shareCache.share = nil -- 摘要與送出鈕下一幀重算
    -- 返回車輛＋標題（同一列）
    place(self.btnBack, 0, self.y)
    local tx = self.btnBack.width + GAP
    self.lines[#self.lines + 1] = { text = fit(getText("IGUI_MVM_Share_Title", F.displayName(car)), self.innerW - tx), x = tx,
        y = self.y + math.floor((self.ch - self.fh) / 2), token = "text" }
    self.y = self.y + self.ch + PAD
    self:layoutShareTargets(car)
    self:gap(PAD)
    self:layoutShareEditor(s)
end

-- 目前分享給：對象（陣營暫停加「（已暫停）」）與權限在左、編輯與停止在右；字太長截字。暫停或車主已不在的陣營只能停止
-- （停止鈕的 target 是框架回呼的接收者〔視窗〕，對象放 share）
function FW:layoutShareTargets(car)
    self:heading(getText("IGUI_MVM_Section_Members"))
    local n, targets, mine = 0, F.shareTargets(car), myFaction()
    for _, t in ipairs(targets) do
        local r
        if t.target == "public" then r = self.publicRow
        elseif t.target == "faction" then r = self.factionRow
        else
            n = n + 1
            r = self.memberRows[n]
            if r then r.stop.internal, r.who = t.user, t.who end
        end
        if r then
            local who = t.paused and getText("IGUI_MVM_Share_FactionSuspended", tostring(t.name or "?")) or t.who
            r.edit.internal, r.stop.share = t, t
            r.stop:setTooltip(getText("IGUI_MVM_ShareRow", who, F.actionsText(t.bits)))
            local sx = self.innerW - r.stop.width
            local ex = sx
            place(r.stop, sx, self.y)
            if F.shareEditable(t, mine) then
                ex = sx - GAP - r.edit.width
                place(r.edit, ex, self.y)
            end
            local ty, room = self.y + math.floor((self.ch - self.fh) / 2), ex - GAP
            local name = fit(who, room)
            self.lines[#self.lines + 1] = { text = name, x = 0, y = ty, token = "text" }
            local ax = measure(name, FS) + GAP * 2
            if ax < room then
                self.lines[#self.lines + 1] = { text = fit(F.actionsText(t.bits), room - ax), x = ax, y = ty, token = "textMuted" }
            end
            self.y = self.y + self.ch + GAP
        end
    end
    if #targets == 0 then self:text(getText("IGUI_MVM_Share_None"), "textMuted") end
end

-- 新增或編輯：標題、對象分頁、對象欄、權限開關（全選靠右）、摘要、送出
function FW:layoutShareEditor(s)
    self:heading(s.mode == "edit" and getText("IGUI_MVM_Share_EditTitle", s.who) or getText("IGUI_MVM_Share_NewTitle"))
    local tabs = self.shareTabs
    tabs:setSelected(s.target, true)
    tabs:setEnabled(not s.locked)
    -- 陣營分頁：伺服器停用陣營分享或自己不在陣營時不能選（說明放提示，框架 rev 28 起才有單項提示）
    local why = not MVM.sandbox("AllowFactionShare", true) and "IGUI_MVM_Reason_FACTION_SHARE_DISABLED"
        or (myFaction() == nil and "IGUI_MVM_Reason_NO_FACTION") or nil
    tabs:setItemEnabled("faction", why == nil or s.target == "faction")
    if tabs.setItemTooltip then tabs:setItemTooltip("faction", why and getText(why) or nil) end
    self:row({ tabs })
    if s.target == "player" then
        local e = self.userEntry
        e:setWidth(self.innerW)
        e:setEnabled(s.mode ~= "edit")
        self:row({ e })
        self:text(getText("IGUI_MVM_Share_AccountHint"), "textMuted")
    elseif s.target == "faction" then
        if s.mode ~= "edit" then
            if s.faction then self:text(F.shareWho("faction", s.faction), "text") else self:text(getText("IGUI_MVM_Reason_NO_FACTION"), "textMuted") end
        end
    else
        self:text(getText("IGUI_MVM_Share_PublicLimit"), "textMuted")
    end
    self:gap(GAP)
    -- 「權限」小標；全選靠右，開關在下
    self:heading(getText("IGUI_MVM_Share_Permissions"))
    self:syncCheckAll()
    self:rowRight({ self.btnCheckAll })
    self:checkGrid(s.target)
    self:gap(GAP)
    self:liveText(self.shareLive, self.shareCache.rows)
    self:gap(GAP)
    local acts = {}
    if s.mode == "edit" then acts[1] = self.btnShareCancel end
    acts[#acts + 1] = self.btnShareSubmit
    self:rowRight(acts)
end

-- 權限開關：欄寬＝最寬的標籤，放得下幾欄就排幾欄（最多 4），任何語系都不重疊；公開只排允許公開的
function FW:checkGrid(target)
    local widest = 0
    for _, cb in ipairs(self.checks) do widest = math.max(widest, cb.width) end
    local cols = math.max(1, math.min(4, math.floor((self.innerW + GAP) / (widest + GAP * 2))))
    local colW = math.floor(self.innerW / cols)
    local i, h = 0, 0
    for _, cb in ipairs(self.checks) do
        if applicable(target, cb) then
            local col = i % cols
            place(cb, col * colW, self.y)
            h = cb.height
            i = i + 1
            if col == cols - 1 then self.y = self.y + h + GAP end
        end
    end
    if i % cols ~= 0 then self.y = self.y + h + GAP end
end

-- ------------------------------------------------------------ 恢復頁 ---
-- 陣營分享暫停（「我的車」最上面那列）：每台一個勾選（預設全勾，記在 restorePick、跨重排保留）、全選／全不選，
-- 按「恢復 N 台」一次送出（伺服器 restoreFactionShare）。勾選標籤＝車名＋原本給陣營的權限，太長截字
function FW:layoutRestore(g, b)
    self:heading(getText("IGUI_MVM_Section_Restore"))
    self:row({ self.btnRestoreAll, self.btnRestoreNone })
    local n, labelW = 0, self.innerW - 44 -- 44＝開關寬 36＋間距 8（Checkbox）
    for i, row in ipairs(g.rows) do
        local cb = self:restoreBox(i)
        if self.restorePick[row.oid] == nil then self.restorePick[row.oid] = true end
        local label = fit(F.displayName(row) .. getText("IGUI_MVM_Sep") .. F.actionsText(row.factionActionBits), labelW)
        cb.internal = row.oid
        cb:setLabel(label)
        cb:setWidth(44 + measure(label, FS))
        cb:setChecked(self.restorePick[row.oid], true)
        place(cb, 0, self.y)
        self.y = self.y + cb.height + GAP
        if self.restorePick[row.oid] then n = n + 1 end
    end
    self.btnRestore:setTitle(getText("IGUI_MVM_Btn_RestoreN", n))
    self:gap(GAP)
    self:row({ self.btnRestore })
end

-- 恢復清單的第 i 個勾選：用到才建，建好就登記成詳情控制項（隱藏、捲動、鍵盤目標都照其他詳情控制項）
function FW:restoreBox(i)
    local cb = self.restoreBoxes[i]
    if cb then return cb end
    cb = self:adopt(UI.Checkbox.new({ x = 0, y = 0, label = "", theme = theme, target = self, onChange = FW.onRestorePick }), false)
    self.restoreBoxes[i] = cb
    return cb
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
        return text, failed > 0
    end)
end
