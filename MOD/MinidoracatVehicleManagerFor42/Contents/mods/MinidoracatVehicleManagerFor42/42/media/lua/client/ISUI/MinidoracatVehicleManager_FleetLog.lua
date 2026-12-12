-- 車隊視窗的「紀錄」分頁：伺服器通知（停車保全、租用名額等）的清單在殼（FleetWindow.lua，F.noticeItems），
-- 這裡放左欄頭（類別、全部標為已讀）、右欄（通知全文下面的車況與前往、地圖）與已讀回報
require "ISUI/MinidoracatVehicleManager_FleetWindow"

local MVM = MinidoracatVehicleManager
local FW = MVM.FleetWindow
if FW == nil then return end -- 框架版本不足時殼不建視窗（只記一行 log）
local C = MVM.Client
local F = MVM.FleetUI
local UI = MinidoracatUI.v1
local theme, U = FW.theme, FW.util
local GAP, PAD = U.GAP, U.PAD

local KINDS = { "ALL", "GUARD", "SLOTS", "SHARE" }
local KIND_KEY = { ALL = "IGUI_MVM_Log_Kind_All", GUARD = "IGUI_MVM_Log_Kind_Guard", SLOTS = "IGUI_MVM_Log_Kind_Slots",
    SHARE = "IGUI_MVM_Log_Kind_Share" }

-- 左欄頭的控制項在 body 上（不隨右欄捲動）；換分頁時殼的 placeColumns 先全部隱藏
local function fixed(self, title, fn, style)
    local c = UI.Button.new({ x = 0, y = 0, height = self.ch, title = title, style = style, theme = theme, target = self, onClick = fn })
    c:setVisible(false)
    self.body:addChild(c)
    self.fixedControls[#self.fixedControls + 1] = c
    return c
end

function FW:buildLog()
    self.logChips = {}
    for i, k in ipairs(KINDS) do
        local c = fixed(self, getText(KIND_KEY[k]), FW.onLogKind, "chip")
        c.internal, c._focusGroup = k, "logKind"
        self.logChips[i] = c
    end
    self.btnLogReadAll = fixed(self, getText("IGUI_MVM_Btn_LogReadAll"), FW.onLogReadAll, "ghost")
    self.btnLogGo = self:adopt(self:button(getText("IGUI_MVM_Btn_LogGo"), FW.onLogGo, "primary", nil), false)
    self.btnLogMap = self:adopt(self:button(getText("IGUI_MVM_Btn_Map"), FW.onLogMap, nil, "locate"), false)
end

-- 左欄頭（清單之上）：類別 chip 與「全部標為已讀」依左欄寬換行排，回傳排完的 y
function FW:layoutLogHead(y)
    local kind, x0, right = self.logKind or "ALL", PAD, PAD + self.listW
    local x = x0
    local function put(c)
        if x > x0 and x + c.width > right then x, y = x0, y + self.ch + GAP end
        c:setX(x); c:setY(y); c:setVisible(true)
        x = x + c.width + GAP
    end
    for _, c in ipairs(self.logChips) do
        c:setActive(c.internal == kind)
        put(c)
    end
    self.btnLogReadAll:setEnabled(MVM.noticeUnread(self:bucket()) > 0)
    put(self.btnLogReadAll)
    return y + self.ch + GAP
end

-- 紀錄分頁的右欄（時間與全文在資訊卡）：離線時收到的標出來；那台車還在清單裡才放車況、前往與地圖
function FW:layoutNotice(row, b)
    self.logCar = nil
    if row == nil then return end
    if not row.e.live then self:text(getText("IGUI_MVM_Log_WhileOffline"), "accent") end
    local car = row.e.oid and b and b.rows and b.rows[row.e.oid]
    if car == nil then return end
    self.logCar = car
    local now = getTimestampMs()
    self:gap(GAP)
    self:text(F.displayName(car), "text")
    self:text(F.stateText(car, now), F.stateToken(car))
    self:text(F.locationText(car, now), "textMuted")
    self:gap(GAP)
    local acts = { self.btnLogGo }
    if car.lastKnownX and F.onMap(car) then acts[2] = self.btnLogMap end
    self:row(acts)
end

function FW:onLogKind(button)
    if self.logKind == button.internal then return end
    self.logKind = button.internal
    self.dirty = true
end

-- 「全部標為已讀」：同自動已讀，ACK 成功才改本機已讀時間；清單的未讀圓點跟著消失
function FW:onLogReadAll()
    local b = self:bucket()
    local list = b and b.notices or {}
    local t = list[#list] and list[#list].t or 0
    if t <= (b and b.noticeRead or 0) then return end
    self:send("noticesRead", { upToMs = t }, function()
        if (b.noticeRead or 0) < t then b.noticeRead = t end
        if (self.logReadAt or 0) < t then self.logReadAt = t end
        self.dirty = true
        return nil
    end)
end

-- 「前往這台車」：切到那台所在的分頁並選它（清掉搜尋字，捲到那一列）；不傳送
function FW:onLogGo()
    local car = self.logCar; if not car then return end
    local tab = car.role == "OWNER" and "OWNED" or "SHARED"
    self.tabs:setSelected(tab, true)
    self:onTab(tab)
    self.search:setText("")
    self.query = ""
    self.selectedOid = car.oid
    self:rebuild()
    local i = self.list:getSelectedIndex()
    if i then self.list:scrollToIndex(i) end
end

function FW:onLogMap()
    local car = self.logCar
    if car and car.lastKnownX and ISWorldMap.IsAllowed() then ISWorldMap.ShowWorldMap(0, car.lastKnownX, car.lastKnownY, 20) end
end

-- 「紀錄」分頁打開時（全部、沒有搜尋字）：已讀到最新一則（伺服器時間；合併的通知會更新最後一則的時間）。同一個時間只送一次，
-- ACK 成功才改本機的已讀時間（不樂觀更新）；沒送出去（C.request 回 false）就清掉記號，下次重排再送（ACK 失敗不重送：
-- 重排會再觸發，變成迴圈）。背景回報不經 self:send：不佔處理中、不停用按鈕、不跳通知
function FW:markNoticesRead(b)
    local list = b and b.notices or {}
    local t = list[#list] and list[#list].t or 0
    if t <= (b and b.noticeRead or 0) or t == self.readSent then return end
    self.readSent = t
    if not C.request(getSpecificPlayer(0), "noticesRead", { upToMs = t }, function(ack)
        if ack.ok and (b.noticeRead or 0) < t then b.noticeRead = t end
        self.dirty = true
    end) then self.readSent = nil end
end
