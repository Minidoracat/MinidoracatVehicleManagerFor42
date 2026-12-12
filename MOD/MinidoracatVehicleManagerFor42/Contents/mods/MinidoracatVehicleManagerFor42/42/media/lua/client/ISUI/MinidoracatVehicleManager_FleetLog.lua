-- 車隊視窗的「紀錄」分頁：伺服器通知（停車保全、租用名額等）的清單在殼（FleetWindow.lua，F.noticeItems），
-- 這裡放右欄排版與已讀回報
require "ISUI/MinidoracatVehicleManager_FleetWindow"

local MVM = MinidoracatVehicleManager
local FW = MVM.FleetWindow
if FW == nil then return end -- 框架版本不足時殼不建視窗（只記一行 log）
local C = MVM.Client

-- 紀錄分頁目前沒有自己的控制項（右欄只有資訊卡）
function FW:buildLog() end

-- 紀錄分頁的右欄（資訊卡以下）：目前只有資訊卡
function FW:layoutNotice(row, b) end

-- 左欄頭（清單之上的固定區）：回傳排完的 y（目前沒有固定控制項）
function FW:layoutLogHead(y) return y end

-- 「紀錄」分頁打開時：已讀到最新一則（伺服器時間；合併的通知會更新最後一則的時間）。同一個時間只送一次，
-- ACK 成功才改本機的已讀時間（不樂觀更新）
function FW:markNoticesRead(b)
    local list = b and b.notices or {}
    local t = list[#list] and list[#list].t or 0
    if t <= (b and b.noticeRead or 0) or t == self.readSent then return end
    self.readSent = t
    C.request(getSpecificPlayer(0), "noticesRead", { upToMs = t }, function(ack)
        if ack.ok and (b.noticeRead or 0) < t then b.noticeRead = t end
        self.dirty = true
    end)
end
