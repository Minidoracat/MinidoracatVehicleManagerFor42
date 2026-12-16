-- 車隊視窗（計畫 Phase 3、docs/VEHICLE_MANAGER_UI_DESIGN.md）：Owned／Shared／Admin 三頁、本機搜尋、
-- 詳情與操作。畫面只顯示 server 投影；所有變更送命令後等 ACK／delta，不做樂觀更新。
-- 外觀全部用 MinidoracatUIFor42 的現代元件（API rev 18 起：Window／Tabs／TextField／Button／Checkbox／Dialog、
-- VirtualList、ScrollPanel、NavList）。原生只剩元件內部的輸入框與 ISLayoutManager 的位置保存。
require "MinidoracatVehicleManager_API"
require "MinidoracatVehicleManager_Client"
require "MinidoracatVehicleManager_Appearance"
require "PZAPI/ModOptions"

local MVM = MinidoracatVehicleManager
local C = MVM.Client
local F = {}
MVM.FleetUI = F

local SHAREABLE = { "PASSENGER", "DRIVE", "CARGO", "FUEL", "REPAIR", "SALVAGE", "TOW", "TRACK" }
F.SHAREABLE = SHAREABLE

-- ------------------------------------------------------------ 純邏輯（harness 可測） ---
function F.bitsToList(bits)
    local out = {}
    for _, a in ipairs(SHAREABLE) do if MVM.hasBit(bits or 0, MVM.ACTIONS[a]) then out[#out + 1] = a end end
    return out
end

-- 權限清單的顯示文字：短名稱＋語系分隔字（不顯示 PASSENGER 之類的原始代碼）
function F.actionsText(bits)
    local names = F.bitsToList(bits)
    for i, a in ipairs(names) do names[i] = getText("IGUI_MVM_ActionShort_" .. a) end
    return table.concat(names, getText("IGUI_MVM_ListSep"), 1, #names)
end

function F.listToBits(list)
    local bits = 0
    for _, a in ipairs(list) do bits = bits + MVM.ACTIONS[a] end
    return bits
end

-- 公開給所有人只能給 MVM.PUBLIC_MASK 內的動作（伺服器同樣驗）；其餘勾選的不帶
function F.publicBits(bits)
    local out = 0
    for _, a in ipairs(SHAREABLE) do
        local bit = MVM.ACTIONS[a]
        if MVM.hasBit(bits or 0, bit) and MVM.hasBit(MVM.PUBLIC_MASK, bit) then out = out + bit end
    end
    return out
end

-- 原始車名：原版車名鍵（去掉模組前綴）；沒有譯名就顯示 script 名
function F.modelName(row)
    local short = tostring(row.script or "?"):gsub("^.-%.", "")
    local key = "IGUI_VehicleName" .. short
    local t = getText(key)
    if t == key then return short end
    return t
end

function F.displayName(row)
    if row.name and row.name ~= "" then return row.name end
    return F.modelName(row)
end

-- 改過名才需要另外顯示原始車名
function F.renamed(row) return row.name ~= nil and row.name ~= "" end

-- 歷史紀錄：已解除／遺失／燒毀，只剩稽核用途
function F.isHistory(row) return row.state == "RELEASED" or row.state == "ORPHANED" or row.state == "DESTROYED" end

-- 會畫在地圖上的列：自己的車、或分享給我且有查看位置權限；歷史紀錄與待轉不畫
function F.onMap(row)
    if F.isHistory(row) or row.state == "PENDING_REBIND" then return false end
    return row.role == "OWNER" or MVM.bitsAllow(row.myBits or 0, "TRACK")
end

-- 狀態只照 server 的 recordState；釋放倒數以 server 給的到期時間換算。
-- removedAtMs：車暫時不在世界上（拖車裝走或被移除），紀錄仍受保護；待釋放與隔離照原狀態顯示。
-- 租用名額到期鎖住的（lock）在清單與詳情寫「已鎖定」；同時暫時不在世界上的照舊寫不在場（調換順序詳情就少了「不在場」），
-- 鎖定看詳情的鎖定行。保留期滿被解除的（endReason＝RENT_EXPIRED）寫出原因
function F.stateText(row, now)
    local s = row.state
    if s == "PENDING_RELEASE" then
        local hours = math.max(0, math.ceil(((row.releaseDueAtMs or now) - now) / 3600000))
        return getText("IGUI_MVM_State_PENDING_RELEASE", hours)
    end
    if row.removedAtMs and (s == "ACTIVE" or s == "WITNESS_STALE") then return getText("IGUI_MVM_State_OUT_OF_WORLD") end
    if row.lock and (s == "ACTIVE" or s == "WITNESS_STALE") then return getText("IGUI_MVM_State_LOCKED") end
    if s == "RELEASED" and row.endReason == "RENT_EXPIRED" then return getText("IGUI_MVM_State_RELEASED_RENT_EXPIRED") end
    if s == "DESTROYED" and row.endReason == "ADMIN_DELETE" then return getText("IGUI_MVM_State_DESTROYED_ADMIN_DELETE") end
    return getText("IGUI_MVM_State_" .. tostring(s))
end

-- 狀態字色：要玩家處理的用強調色、隔離與租用鎖定用錯誤色；暫時不在世界上是正常的受保護狀態，不用警示色
local STATE_TOKEN = { ACTIVE = "text", WITNESS_STALE = "accent", PENDING_RELEASE = "accent", PENDING_REBIND = "accent",
    QUARANTINED = "errorText" }
function F.stateToken(row)
    if row.removedAtMs and (row.state == "ACTIVE" or row.state == "WITNESS_STALE") then return "textMuted" end
    if row.lock and (row.state == "ACTIVE" or row.state == "WITNESS_STALE") then return "errorText" end
    return STATE_TOKEN[row.state] or "textFaint"
end

-- 多久以前：1 分鐘內「剛剛」、1 小時內幾分鐘、2 天內幾小時，再久用天
local MINUTE_MS, HOUR_MS, DAY_MS = 60000, 3600000, 86400000
function F.agoText(atMs, now)
    local d = math.max(0, now - atMs)
    if d < MINUTE_MS then return getText("IGUI_MVM_Ago_Now") end
    if d < HOUR_MS then return getText("IGUI_MVM_Ago_Minutes", math.floor(d / MINUTE_MS)) end
    if d < 2 * DAY_MS then return getText("IGUI_MVM_Ago_Hours", math.floor(d / HOUR_MS)) end
    return getText("IGUI_MVM_Ago_Days", math.floor(d / DAY_MS))
end

-- 位置：v1 只有 server 低頻收斂的最後已知點；沒有就明說未知，不畫假座標。MVCK 待轉列的座標是匯入時的，不寫時間
function F.locationText(row, now)
    if row.lastKnownX == nil or row.lastKnownY == nil then return getText("IGUI_MVM_Location_Unknown") end
    local x, y = math.floor(row.lastKnownX), math.floor(row.lastKnownY)
    if row.state == "PENDING_REBIND" then return getText("IGUI_MVM_Location_Imported", x, y) end
    if row.lastKnownAtMs == nil or row.lastKnownAtMs <= 0 then return getText("IGUI_MVM_Location_Unknown") end
    return getText("IGUI_MVM_Location_LastKnown", x, y, F.agoText(row.lastKnownAtMs, now))
end

-- 詳情卡上的座標點一下複製：x,y,z（同 MiniMap 的「複製座標」，原版 /teleportto 吃得下）；卡片沒寫座標時回 nil
function F.coordsText(row)
    if row == nil or row.lastKnownX == nil or row.lastKnownY == nil then return nil end
    if row.state ~= "PENDING_REBIND" and (row.lastKnownAtMs == nil or row.lastKnownAtMs <= 0) then return nil end
    return math.floor(row.lastKnownX) .. "," .. math.floor(row.lastKnownY) .. "," .. math.floor(row.lastKnownZ or 0)
end

local function two(n) return (n < 10 and "0" or "") .. n end

-- 閒置釋放的保留期限：伺服器每分鐘刷新在線玩家的最後在線，所以看得到視窗的人期限就是「現在＋天數」。
-- 日期排列跟著語系（IGUI_MVM_Date：%1 年、%2 月、%3 日，月日補零；本機時區，MVM.localTime）；天數 0＝關閉回 nil
function F.keptText(days, now)
    if type(days) ~= "number" or days <= 0 then return nil end
    local y, m, d = MVM.localTime(now + days * DAY_MS)
    return getText("IGUI_MVM_KeptUntil", getText("IGUI_MVM_Date", y, two(m), two(d)))
end

-- 被分享者看到的來源（車主的分享清單在詳情下方逐列列出，不再寫摘要）
function F.shareText(row)
    local key = row.role == "FACTION" and "IGUI_MVM_Share_ViaFaction" or "IGUI_MVM_Share_ViaMember"
    return getText(key, tostring(row.owner or "?"))
end

-- 停車保全（伺服器 MVM.Parked.state 給的列 guard：ON／OVER／nil）。車主：ALL 模式受保全的車一句；SLOTS 模式
-- 每台可保全的車寫開／暫停（名額不夠）／關，附保全名額已用／總數（g＝快照的 guard）；OFF 不寫。被分享的車只有 ON 才寫
local GUARDABLE = { ACTIVE = true, WITNESS_STALE = true, PENDING_RELEASE = true }
function F.guardText(row, g)
    local mode = g and g.mode or MVM.guardMode()
    if row.role ~= "OWNER" or mode ~= MVM.GUARD.SLOTS then
        return row.guard == "ON" and getText("IGUI_MVM_Guard_All") or nil
    end
    if not GUARDABLE[row.state] then return nil end
    local key = row.guard == "ON" and "IGUI_MVM_Guard_On" or row.guard == "OVER" and "IGUI_MVM_Guard_Over" or "IGUI_MVM_Guard_Off"
    return getText(key, g and g.used or 0, g and g.total or 0), row.guard == "OVER" and "accent" or nil
end

-- 租用名額到期鎖住：保留期到 lockKeepUntilMs（租約已結束）；寬限期到 lockUntilMs；都沒有＝寬限期已過、等租約結束
function F.lockText(row)
    if row.lock == nil then return nil end
    if row.lockKeepUntilMs then return getText("IGUI_MVM_Lock_RentKeep", MVM.dateTimeText(row.lockKeepUntilMs)) end
    if row.lockUntilMs then return getText("IGUI_MVM_Lock_Rent", MVM.dateTimeText(row.lockUntilMs)) end
    return getText("IGUI_MVM_Lock_RentEnded")
end

-- 陣營分享暫停列（FPAUSE＝我的車、FPAUSED_SHARED＝分享給我）的標題與副標，清單與詳情共用
function F.pausedTitle(row)
    if row.kind == "FPAUSED_SHARED" then return getText("IGUI_MVM_FactionPaused_SharedTitle", row.name) end
    return getText(row.changed and "IGUI_MVM_FactionPaused_Title" or "IGUI_MVM_FactionPaused_TitleOther", row.name)
end

function F.pausedSub(row)
    if row.kind == "FPAUSED_SHARED" then return getText("IGUI_MVM_FactionPaused_SharedCount", row.n) end
    return getText("IGUI_MVM_FactionPaused_Count", #row.rows)
end

-- 詳情卡的行（第一行是大字標題）。layoutDetail 算好存在 self.card，draw 只畫；b＝自己的資料桶
function F.cardLines(row, tab, b, query, now)
    local lines = {}
    local function add(s, token, big) lines[#lines + 1] = { text = s, token = token or "textMuted", big = big } end
    if b == nil or b.streamId == nil then
        add(getText(b and b.denied and ("IGUI_MVM_Reason_" .. b.denied) or "IGUI_MVM_Loading"))
    elseif row == nil then
        if query ~= "" then add(getText("IGUI_MVM_NoMatch", query))
        elseif tab == "ADMIN" then add(getText("IGUI_MVM_Admin_Empty"))
        elseif tab == "SHARED" then add(getText("IGUI_MVM_EmptyShared"), "text")
        elseif tab == "LOG" then
            add(getText("IGUI_MVM_Notice_Empty", MVM.NOTICE_KEEP_DAYS, MVM.NOTICE_MAX), "text")
            lines[#lines].wrap = true
        else add(getText("IGUI_MVM_Empty"), "text"); add(getText("IGUI_MVM_EmptyHint")) end
    elseif row.kind == "NOTICE" then -- 通知紀錄：時間＋全文（layoutDetail 依詳情寬度換行）
        add(MVM.dateTimeText(row.e.t or now), "text", true)
        add(row.text, "text")
        lines[#lines].wrap = true
    elseif row.kind == "FPAUSE" or row.kind == "FPAUSED_SHARED" then -- 陣營分享暫停：發生什麼、幾台、怎麼恢復
        add(F.pausedTitle(row), "text", true)
        add(F.pausedSub(row), "accent")
        if row.kind == "FPAUSE" then add(getText("IGUI_MVM_FactionPaused_Leader", tostring(row.leader)), "text") end
        add(getText(row.kind == "FPAUSE" and "IGUI_MVM_FactionPaused_Explain" or "IGUI_MVM_FactionPaused_SharedExplain"))
        lines[#lines].wrap = true
    elseif row.kind == "PLAYER" then
        add(row.user == "" and getText("IGUI_MVM_Admin_NoOwner") or row.user, "text", true)
        local info = row.info
        if info then
            add(getText("IGUI_MVM_Quota", info.used, info.limit), "text")
            local base = getText(info.custom and "IGUI_MVM_Admin_BaseCustom" or "IGUI_MVM_Admin_BaseDefault", info.base)
            if info.limit > info.base then base = base .. getText("IGUI_MVM_Sep") .. getText("IGUI_MVM_Admin_Paid", info.limit - info.base) end
            add(base)
            -- 保全名額：伺服器只在 SLOTS 模式填這幾個欄位
            if info.guardBase ~= nil then
                add(getText("IGUI_MVM_Admin_GuardUsed", info.guardUsed or 0, info.guardLimit or info.guardBase), "text")
                local guard = getText(info.guardCustom and "IGUI_MVM_Admin_GuardCustom" or "IGUI_MVM_Admin_GuardDefault", info.guardBase)
                if (info.guardPaid or 0) > 0 then
                    guard = guard .. getText("IGUI_MVM_Sep") .. getText("IGUI_MVM_Admin_GuardPaid", info.guardPaid)
                end
                add(guard)
            end
            if info.lastSeenAtMs then add(getText("IGUI_MVM_Admin_LastSeen", F.agoText(info.lastSeenAtMs, now))) end
        end
    else
        add(F.displayName(row), "text", true)
        if F.renamed(row) then add(getText("IGUI_MVM_ModelName", F.modelName(row))) end
        local state = F.stateText(row, now)
        local kept = tab ~= "ADMIN" and row.role == "OWNER" and not row.lock and (row.state == "ACTIVE" or row.state == "WITNESS_STALE")
            and F.keptText(b.releaseDays, now)
        add(kept and (state .. getText("IGUI_MVM_Sep") .. kept) or state, F.stateToken(row))
        -- alert＝車主的鎖定原因（車輛頁放在詳情卡上方的提醒框）；guard＝保全行（SLOTS 模式車輛頁換成開關列）
        local lock = F.lockText(row)
        local own = tab ~= "ADMIN" and row.role == "OWNER"
        if lock then
            add(lock, "errorText")
            lines[#lines].alert = own
            if own then add(getText("IGUI_MVM_Lock_RentHint"), "text", nil); lines[#lines].alert = true end
        end
        if tab ~= "ADMIN" then
            local guard, token = F.guardText(row, b.guard)
            if guard then add(guard, token); lines[#lines].guard = true end
        end
        add(F.locationText(row, now))
        lines[#lines].copy = F.coordsText(row)
        if tab == "ADMIN" then
            add(getText("IGUI_MVM_AdminOwner", row.owner or getText("IGUI_MVM_Admin_NoOwner")))
        elseif row.role == "MEMBER" or row.role == "FACTION" then
            add(F.shareText(row))
            add(getText("IGUI_MVM_YourActions", F.actionsText(row.myBits)))
        end
    end
    return lines
end

-- 分頁過濾＋搜尋（大小寫不敏感、純字串比對，中文照原字比）；依名稱排序
function F.filter(rows, tab, query)
    local out, keys = {}, {}
    local histLast = tab ~= "ADMIN" -- 我的車、分享給我：歷史紀錄排在最後
    local q = query and query:lower() or ""
    for _, row in pairs(rows or {}) do
        local inTab = (tab == "OWNED" and row.role == "OWNER") or (tab == "SHARED" and row.role ~= "OWNER") or tab == "ADMIN"
        if inTab then
            local name = F.displayName(row):lower()
            local hay = name .. " " .. F.modelName(row):lower() .. " " .. tostring(row.owner or ""):lower() .. " "
                .. tostring(row.script or ""):lower()
            if q == "" or hay:find(q, 1, true) then
                out[#out + 1] = row
                keys[row] = histLast and ((F.isHistory(row) and "1" or "0") .. name) or name
            end
        end
    end
    return MVM.sortByKey(out, keys)
end

-- 玩家的車輛狀態摘要（只列非零）：受保護、等待解除、待轉入、隔離、歷史紀錄
function F.playerSummary(g)
    local c, parts = g.counts, {}
    local function add(n, key) if n > 0 then parts[#parts + 1] = getText(key, n) end end
    add((c.ACTIVE or 0) + (c.WITNESS_STALE or 0), "IGUI_MVM_Admin_Protected")
    add(c.PENDING_RELEASE or 0, "IGUI_MVM_Admin_Releasing")
    add(c.PENDING_REBIND or 0, "IGUI_MVM_Admin_Rebind")
    add(c.QUARANTINED or 0, "IGUI_MVM_Admin_Quarantined")
    add(c.HISTORY or 0, "IGUI_MVM_Admin_History")
    if #parts == 0 then return getText("IGUI_MVM_Admin_NoVehicles") end
    return table.concat(parts, getText("IGUI_MVM_Sep"), 1, #parts)
end

-- 紀錄分頁的類別（篩選籤）：通知鍵 → 類別；沒列的鍵（管理員解除、刪除與之後新增的）歸 OTHER，只在「全部」出現
F.NOTICE_KIND = {
    IGUI_MVM_Attack_Guarded = "GUARD", IGUI_MVM_Attack_Unguarded = "GUARD", IGUI_MVM_Guard_Paused = "GUARD",
    IGUI_MVM_Guard_Repaired = "GUARD", IGUI_MVM_Notice_TowDetached = "GUARD",
    IGUI_MVM_Rent_Locked = "SLOTS", IGUI_MVM_Rent_Unlocked = "SLOTS", IGUI_MVM_Rent_Kept = "SLOTS", IGUI_MVM_Rent_Released = "SLOTS",
    IGUI_MVM_Notice_FactionPaused = "SHARE", IGUI_MVM_Notice_FactionGone = "SHARE",
}
function F.noticeKind(key) return F.NOTICE_KIND[key] or "OTHER" end

-- 打開紀錄分頁時自動標成已讀：只有「全部」且沒有搜尋字（看到的就是全部通知）；其他情況靠「全部標為已讀」
function F.logAutoRead(query, kind) return (query or "") == "" and (kind == nil or kind == "ALL") end

-- 「紀錄」分頁：通知新到舊（伺服器給舊到新），搜尋比對通知文字；kind＝類別篩選（nil／ALL＝全部）。readAt＝打開分頁當時
-- 的已讀時間：看的這段期間，離線時收到的通知照樣標成未讀（伺服器已讀時間在打開分頁時就往前推）
function F.noticeItems(b, query, readAt, kind)
    local out, list = {}, b and b.notices or {}
    local q = query and query:lower() or ""
    local all = kind == nil or kind == "ALL"
    for i = #list, 1, -1 do
        local e = list[i]
        local s = (all or F.noticeKind(e.key) == kind) and MVM.noticeText(b, e)
        if s and (q == "" or s:lower():find(q, 1, true)) then
            out[#out + 1] = { kind = "NOTICE", oid = "notice:" .. tostring(e.id), e = e, text = s,
                unread = not e.live and (e.t or 0) > (readAt or 0) }
        end
    end
    return out
end

-- 「我的車」最上面的陣營分享暫停列：陣營分享暫停中的自己的車，依陣營名分組（kind＝FPAUSE，選它就在詳情恢復）。
-- info(陣營名)＝客戶端看到的陣營 { leader＝現在的領袖, mine＝自己在這個陣營 }；陣營不在或自己已不在就沒辦法一鍵恢復，
-- 不列（車輛詳情照舊顯示「（已暫停）」，可停止陣營分享或分享給新陣營）。changed＝有車綁的領袖不是現在的領袖（換了領袖）
function F.pausedGroups(rows, info)
    local groups, list, keys = {}, {}, {}
    for _, row in pairs(rows or {}) do
        if row.role == "OWNER" and row.factionShare and row.factionState == "SUSPENDED" and type(row.factionName) == "string"
            and (row.factionActionBits or 0) > 0 and not F.isHistory(row) and row.state ~= "QUARANTINED" then
            local g = groups[row.factionName]
            if g == nil then
                local fi = info(row.factionName)
                g = false
                if fi and fi.mine then
                    g = { kind = "FPAUSE", oid = "fpause:" .. row.factionName, name = row.factionName, leader = fi.leader,
                        rows = {}, changed = false }
                    list[#list + 1] = g
                    keys[g] = row.factionName:lower()
                end
                groups[row.factionName] = g
            end
            if g then
                g.rows[#g.rows + 1] = row
                if row.factionLeader ~= g.leader then g.changed = true end
            end
        end
    end
    for _, g in ipairs(list) do
        local order = {}
        for _, row in ipairs(g.rows) do order[row] = F.displayName(row):lower() end
        g.rows = MVM.sortByKey(g.rows, order)
    end
    return MVM.sortByKey(list, keys)
end

-- 「分享給我」最上面的暫停提示列（kind＝FPAUSED_SHARED）：快照的 factionPaused，只有陣營名與台數
function F.sharedPausedItems(b)
    local out = {}
    for _, g in ipairs(b and b.factionPaused or {}) do
        out[#out + 1] = { kind = "FPAUSED_SHARED", oid = "fpshared:" .. g.name, name = g.name, n = #g.oids }
    end
    return out
end

-- 轉讓陣營領袖前的提醒台數：分享給我的陣營車（陣營成員看得到所有分享給陣營的車）＋自己分享給陣營的車
function F.factionShareCount(b)
    local n = 0
    for _, row in pairs(b and b.rows or {}) do
        if row.role == "FACTION" or (row.role == "OWNER" and row.factionShare and row.factionState == "GRANTED"
            and (row.factionActionBits or 0) > 0 and not F.isHistory(row)) then n = n + 1 end
    end
    return n
end

-- 管理頁清單：玩家列（kind＝PLAYER）後面接展開時的車輛列。名額以 server 的 players 為準；沒有車主的紀錄
-- （證據衝突的隔離紀錄）歸在 user＝"" 一組。搜尋：玩家名稱符合＝整組照常顯示；否則只留符合的車並自動展開。
-- 玩家依帳號排序；每組先列受保護與待處理的車，歷史紀錄排最後，各依名稱排序。
-- mode＝篩選籤：ATTN（需要處理）、LOCK（租用鎖定）只留符合的車、沒有符合的玩家整組不列，符合的組自動展開；nil／ALL＝全部
local ATTN = { QUARANTINED = true, PENDING_REBIND = true, PENDING_RELEASE = true, WITNESS_STALE = true }
function F.adminMatch(row, mode)
    if mode == "LOCK" then return row.lock ~= nil end
    if mode == "ATTN" then return row.lock ~= nil or ATTN[row.state] == true end
    return true
end

function F.adminItems(rows, players, query, expanded, mode)
    local q = query and query:lower() or ""
    local filtering = mode == "ATTN" or mode == "LOCK"
    local groups, list, keys = {}, {}, {}
    local function group(user)
        local g = groups[user]
        if g == nil then
            g = { kind = "PLAYER", oid = "player:" .. user, user = user, rows = {}, counts = {} } -- oid 只當清單選取鍵
            groups[user] = g
            list[#list + 1] = g
            keys[g] = user:lower()
        end
        return g
    end
    for _, p in ipairs(players or {}) do group(p.user).info = p end
    for _, row in pairs(rows or {}) do
        local g = group(row.owner or "")
        if F.adminMatch(row, mode) then g.rows[#g.rows + 1] = row end
        local k = F.isHistory(row) and "HISTORY" or row.state
        g.counts[k] = (g.counts[k] or 0) + 1
    end
    local out = {}
    for _, g in ipairs(MVM.sortByKey(list, keys)) do
        local nameHit = q == "" or g.user:lower():find(q, 1, true) ~= nil
        local shown = nameHit and g.rows or F.filter(g.rows, "ADMIN", q)
        if (nameHit or #shown > 0) and not (filtering and #shown == 0) then
            g.open = expanded[g.user] == true or not nameHit or filtering
            g.summary = F.playerSummary(g)
            out[#out + 1] = g
            if g.open then
                local order = {}
                for _, row in ipairs(shown) do order[row] = (F.isHistory(row) and "1" or "0") .. F.displayName(row):lower() end
                for _, row in ipairs(MVM.sortByKey(shown, order)) do out[#out + 1] = row end
            end
        end
    end
    return out
end

-- 批次名額的選取：picked＝帳號 → true，跨搜尋與重建保留。沒有車主的隔離紀錄組（user＝""）不能選。
-- 伺服器一次最多收 BATCH_MAX 位（Server.lua S.BATCH_MAX）
F.BATCH_MAX = 500
function F.pickable(row)
    return row ~= nil and row.kind == "PLAYER" and row.user ~= "" and not (row.info and row.info.blocked)
end

function F.togglePick(picked, row)
    if not F.pickable(row) then return false end
    picked[row.user] = not picked[row.user] or nil
    return true
end

-- 全選目前清單：目前搜尋結果裡的玩家列
function F.pickShown(picked, items)
    for _, it in ipairs(items) do if F.pickable(it) then picked[it.user] = true end end
end

function F.clearPicks(picked) for user in pairs(picked) do picked[user] = nil end end

-- 送給伺服器的帳號清單（依帳號排序，長度就是已選人數）
function F.pickedList(picked)
    local list, keys = {}, {}
    for user in pairs(picked) do list[#list + 1] = user; keys[user] = user:lower() end
    return MVM.sortByKey(list, keys)
end

-- 全服設定的確認框要不要用危險樣式：名額（QUOTA 預設名額、GUARD_SLOTS 保全名額）調降；閒置解除天數由 0（不解除）
-- 改成會解除，或調短
function F.settingDanger(kind, old, new)
    if kind == "RELEASE_DAYS" then return new ~= 0 and (old == 0 or new < old) end
    return new < old
end

-- 清單車輛列的副標（狀態在前：寬度不夠時被截掉的是原始車名，不是狀態）與字色：要處理的狀態（隔離、待解除、租用鎖定…）
-- 照狀態字色直接標色（使用者裁定 2026-12-12），其餘淡色
function F.rowSub(row, now)
    local sub = F.stateText(row, now)
    if F.renamed(row) then sub = sub .. getText("IGUI_MVM_Sep") .. F.modelName(row) end
    local token = F.stateToken(row)
    return sub, (token == "errorText" or token == "accent") and token or "textMuted"
end

-- rebuild 選回哪一列：原選取還在就選它；分享頁開著時（草稿屬於原選取那台）找不到也不改選，否則選第一列
function F.keepIndex(rows, oid, share)
    for i, row in ipairs(rows) do if row.oid == oid then return i end end
    if share == nil and #rows > 0 then return 1 end
    return nil
end

-- ------------------------------------------------------------ 分享頁 ---
-- 分享頁的狀態 self.share＝{ oid, epoch, mode＝"new"|"edit", target＝"player"|"faction"|"public", user, who, faction, leader }：
-- 草稿屬於 share.oid 那台（不讀目前選取）；who＝顯示用的對象名；faction／leader＝陣營名與編輯中那份分享綁的領袖。
-- 原權限不存在草稿裡，每次從車隊資料讀（FW:draftBase）

-- 對象的顯示名：玩家（帳號）、陣營（陣營名）、所有人
function F.shareWho(target, name)
    if target == "public" then return getText("IGUI_MVM_Everyone") end
    if target == "faction" then return getText("IGUI_MVM_Share_Faction", tostring(name or "?")) end
    return getText("IGUI_MVM_Share_PlayerName", tostring(name or "?"))
end

-- 「目前分享給」的列：所有人、陣營（paused＝暫停中，leader＝分享綁的領袖）、各成員
function F.shareTargets(row)
    local out = {}
    if (row.publicBits or 0) > 0 then
        out[#out + 1] = { target = "public", bits = row.publicBits, who = F.shareWho("public", nil) }
    end
    if row.factionShare then
        out[#out + 1] = { target = "faction", name = row.factionName, bits = row.factionActionBits or 0, leader = row.factionLeader,
            paused = row.factionState == "SUSPENDED", who = F.shareWho("faction", row.factionName) }
    end
    for _, g in ipairs(row.grants or {}) do
        out[#out + 1] = { target = "player", user = g.user, bits = g.bits or 0, who = F.shareWho("player", g.user) }
    end
    return out
end

-- 權限變更：保留、新增、移除三組（位元）
function F.shareDiff(old, new)
    local keep, add, remove = 0, 0, 0
    for _, a in ipairs(SHAREABLE) do
        local bit = MVM.ACTIONS[a]
        local had, has = MVM.hasBit(old or 0, bit), MVM.hasBit(new or 0, bit)
        if had and has then keep = keep + bit elseif has then add = add + bit elseif had then remove = remove + bit end
    end
    return keep, add, remove
end

-- 送出前的摘要：新增寫「對方將可以」，編輯寫保留、新增、移除（空的那組寫「無」）
function F.shareSummary(who, old, new)
    local function list(bits) return bits > 0 and F.actionsText(bits) or getText("IGUI_MVM_Share_None") end
    if (old or 0) == 0 then return getText("IGUI_MVM_Share_SummaryNew", who, list(new or 0)) end
    local keep, add, remove = F.shareDiff(old, new)
    return getText("IGUI_MVM_Share_Summary", who, list(keep), list(add), list(remove))
end

-- 能管理分享的車：自己的、可授權而且不是隔離中（同伺服器 ownManageable）
local SHARE_STATES = { ACTIVE = true, WITNESS_STALE = true, PENDING_RELEASE = true }
function F.canShare(row) return row ~= nil and row.role == "OWNER" and SHARE_STATES[row.state] == true end

-- 陣營那列能不能「編輯」：暫停中、或車主已不在那個陣營（faction＝車主現在的陣營名）就不能——伺服器會把權限給車主
-- 現在的陣營，只能停止或重新分享
function F.shareEditable(t, faction)
    return t.target ~= "faction" or (not t.paused and t.name ~= nil and t.name == faction)
end

-- 這台車現在分享給這個帳號的權限（沒有回 0）
function F.memberBits(row, user)
    for _, g in ipairs(row and row.grants or {}) do if g.user == user then return g.bits or 0 end end
    return 0
end

-- 每次重排先檢查草稿：nil＝照舊；"close"＝關頁（那台不在、不是自己的、不能再管理分享〔解除、隔離〕或 epoch 換了）；
-- "new"＝編輯的對象已不在名單（陣營暫停、換了名或換了領袖也算），轉成新增。rows＝快照的 b.rows（不是篩選後的清單：被搜尋篩掉不算不在）
function F.shareSync(share, rows)
    local row = rows and rows[share.oid]
    if not F.canShare(row) or row.epoch ~= share.epoch then return "close" end
    if share.mode ~= "edit" then return nil end
    for _, t in ipairs(F.shareTargets(row)) do
        if t.target == share.target and (t.target ~= "player" or t.user == share.user)
            and (t.target ~= "faction" or (not t.paused and t.name == share.faction and t.leader == share.leader)) then return nil end
    end
    return "new"
end

-- 分享頁送出的指令與參數：車只取草稿的 oid／epoch（不讀目前選取，換車也送不到別台）；編輯玩家用草稿的帳號；陣營帶畫面上
-- 的陣營名（伺服器套到車主現在的陣營，名字不符回 STALE_TARGET），編輯再帶那份分享綁的領袖（換了領袖不能由編輯認可）。
-- 所有人只帶允許公開的權限；權限 0、沒填帳號、沒有陣營或編輯陣營卻不知道領袖回 nil
function F.shareRequest(share, bits, user)
    if share.target == "public" then bits = F.publicBits(bits) end
    if (bits or 0) == 0 then return nil end
    local args = { expectedOid = share.oid, expectedEpoch = share.epoch, actionBits = bits }
    if share.target == "faction" then
        if share.faction == nil or (share.mode == "edit" and share.leader == nil) then return nil end
        args.enabled, args.expectedFaction = true, share.faction
        if share.mode == "edit" then args.expectedLeader = share.leader end
        return "setFactionShare", args
    elseif share.target == "public" then
        return "setPublicShare", args
    end
    args.username = share.mode == "edit" and share.user or user
    if (args.username or "") == "" then return nil end
    return "addMember", args
end

-- 找到身邊這筆紀錄的車（解除綁定／轉讓／重新核發需要車在身邊）。先以見證對 oid；WITNESS_STALE 的見證可能不見或對錯，
-- 改找身邊（車身 ClaimDistance 內，同伺服器的判定）同車型、沒有帶著自己其他有效列見證的車，交給 server 以 native 欄位驗證
function F.findLoaded(row)
    local player = getSpecificPlayer(0)
    local reach = MVM.sandbox("ClaimDistance", 2.5)
    local fallback
    local it = getCell():getVehicles():iterator()
    while it:hasNext() do
        local v = it:next()
        local proj = MVM.clientProjection(0, v)
        if proj and proj.oid == row.oid then return v end
        if row.state == "WITNESS_STALE" and fallback == nil and player and v:getScriptName() == row.script
            and (proj == nil or proj.role == "OTHER" or proj.state == "WITNESS_STALE")
            and MVM.CommandGate.within(v, player:getX(), player:getY(), player:getZ(), reach) then
            fallback = v
        end
    end
    return fallback
end

-- ------------------------------------------------------------------ 視窗 ---
-- 框架由 mod.info require= 保證存在；版本不足（rev < 18）時不建立視窗，只記一行 log。harness 沒有框架，停在這裡
if not (MinidoracatUI and MinidoracatUI.v1) then pcall(require, "MinidoracatUI/V1") end
local UI = MinidoracatUI and MinidoracatUI.v1
local CAPS = UI and UI.CAPABILITIES
if not (UI and UI.API_MAJOR == 1 and UI.API_REVISION >= 18 and CAPS.window and CAPS.controls and CAPS.dialog
    and CAPS.virtualList and CAPS.floatButton and CAPS.scrollPanel and CAPS.navList and CAPS.opaqueWindow and CAPS.textWrap) then
    if UI then MVM.log("fleet window needs MinidoracatUIFor42 API rev 18, found rev " .. tostring(UI.API_REVISION)) end
    return
end

-- 底色加深：預設 surface（a=0.8）會讓場景透出來、干擾文字
local theme = UI.Theme.create({ colors = { surface = { r = 0.04, g = 0.045, b = 0.05, a = 0.95 } } })
local COL = theme.colors
local FS, FM = UIFont.Small, UIFont.Medium
local PAD, GAP = 12, 6
local LAYOUT = "MinidoracatVehicleManagerFleet2" -- 預設位置改成避開通知欄：換名讓舊存的置中位置重置一次

local function fontH(font) return getTextManager():getFontHeight(font) end
local function text(el, s, x, y, token, font)
    local c = COL[token]
    el:drawText(s, x, y, c.r, c.g, c.b, c.a, font or FS)
end

-- 超出寬度就截斷並加 "..."（完整文字在右側詳情）；只在綁定時量字寬，不在每幀。Kahlua 字串以字元計，中文不會切半
local function measure(s, font) return getTextManager():MeasureStringX(font, s) end
local function fit(s, w)
    local tm = getTextManager()
    if tm:MeasureStringX(FS, s) <= w then return s end
    local lo, hi = 0, #s
    while lo < hi do
        local mid = math.floor((lo + hi + 1) / 2)
        if tm:MeasureStringX(FS, s:sub(1, mid) .. "...") <= w then lo = mid else hi = mid - 1 end
    end
    return s:sub(1, lo) .. "..."
end
local function place(ctrl, x, y) ctrl:setX(x); ctrl:setY(y); ctrl:setVisible(true); return x + ctrl.width + GAP end
-- send 的成功通知：寫出做了什麼（按鈕上的字）與對象。同一句停留期間不再疊（MVM.notify），通用的「完成」會吃掉連續第二次
local function done(btnKey, who) return function() return getText("IGUI_MVM_DoneAction", getText(btnKey), tostring(who)) end end

-- 清單列：選取狀態存在 list，cell 只是投影；文字在 bind 時算好，render 不配置。
-- 管理頁批次模式的玩家列最左畫批次開關（BOX_W 寬的點擊區），選了的第二行右側寫「已加入」；再畫展開箭頭與右側
-- 「已用 / 上限」，車輛列縮排在玩家底下
local INDENT = 24
local BOX_W = 40
local PICK_COLORS = { off = COL.well, on = COL.accent, border = COL.border }
local Cell = ISPanel:derive("MVMFleetCell")
function Cell:render()
    local row = self.row
    if row == nil then return end
    local list = self.list
    local h = self.height
    if list:isSelected(self.index) then
        theme:fill(self, 0, 0, self.width, h, "selected")
    elseif list:isMouseOver() and list:indexAt(list:getMouseX(), list:getMouseY()) == self.index then
        theme:fill(self, 0, 0, self.width, h, "hover")
    end
    local fh = fontH(FS)
    local x = self.indent
    if self.player then
        -- 批次選取每幀讀 picked（點開關、全選、清除都不重綁清單）
        local added = self.box and self.fleet.picked[row.user] == true
        if self.box then
            UI.Skin.toggle(self, x + 4, math.floor((h - 20) / 2), 32, 20, added, PICK_COLORS)
            x = x + BOX_W
        end
        if not UI.Icons.draw(self, row.open and "chevronDown" or "chevronRight", x + 10, math.floor((h - 16) / 2), 16, COL.textMuted, 1) then
            text(self, row.open and "-" or "+", x + 14, math.floor((h - fh) / 2), "textMuted")
        end
        text(self, self.count, self.width - 10 - self.countW, math.floor(h / 2) - fh - 1, "text")
        if added then
            local f = self.fleet
            text(self, f.batchAdded, self.width - 10 - f.batchAddedW, math.floor(h / 2) + 1, "accent", nil)
        end
    -- 車輛列左側畫這台車在地圖上的圖示與顏色（外觀設定），框架缺圖時退回狀態圓點
    elseif not UI.Icons.draw(self, self.icon, x + 8, math.floor((h - 20) / 2), 20, self.color, 1) then
        UI.Skin.dot(self, x + 12, math.floor(h / 2) - 4, 8, COL[self.token])
    end
    text(self, self.title, x + 36, math.floor(h / 2) - fh - 1, self.titleToken)
    text(self, self.sub, x + 36, math.floor(h / 2) + 1, self.subToken or "textMuted")
    -- 防破壞中的車：副標右側盾牌＋字，清單上一眼看得到（寬度在 build 量好）
    if self.tag then
        local f, y = self.fleet, math.floor(h / 2) + 1
        local tx = self.width - 10 - f.guardTagW
        UI.Icons.draw(self, "shieldCheck", tx, y + math.floor((fh - 14) / 2), 14, COL.text, 1)
        text(self, f.guardTag, tx + 18, y, "text")
    end
end

-- 內容區：每幀 tick（搜尋、走近車輛、資料變更），並畫清單底色與頁尾
local Body = ISPanel:derive("MVMFleetBody")
-- PZ 先畫子元件再呼叫 render：清單底色必須在 prerender 畫，否則會蓋在列文字上
function Body:prerender()
    local f = self.fleet
    f:tick()
    theme:fill(self, PAD, f.list.y, f.listW, f.list.height, "well")
end
function Body:render() self.fleet:draw(self) end

-- 右欄內容（捲動容器 pane 唯一的子元件，內容座標）：畫提醒框、詳情卡、段落標題與文字行，各頁的控制項都是它的子元件。
-- 在 prerender 畫：詳情卡裡有控制項（複製座標、防破壞開關），PZ 先畫子元件再呼叫 render，底色會蓋掉它們
local Page = ISPanel:derive("MVMFleetPage")
function Page:prerender() self.fleet:drawPage(self) end

local FleetWindow = {}
FleetWindow.__index = FleetWindow
MVM.FleetWindow = FleetWindow
-- 各頁（FleetShare／FleetAdmin／FleetLog.lua）共用的外觀與排版小工具
FleetWindow.theme = theme
FleetWindow.util = { PAD = PAD, GAP = GAP, FS = FS, place = place, measure = measure, fit = fit, done = done }

function FleetWindow.new()
    local self = setmetatable({ tab = "OWNED", query = "", selectedOid = nil, current = nil, pending = nil, message = nil,
        messageBad = false, dirty = true, lastNearCheck = 0, headings = {}, expanded = {}, picked = {} }, FleetWindow)
    local sw, sh = getCore():getScreenWidth(), getCore():getScreenHeight()
    local w = math.min(940, math.floor(sw * 0.92))
    local h = math.min(720, math.floor(sh * 0.9)) -- 1080p 下管理頁玩家詳情不用捲；720p 時是 648
    local x = math.floor((sw - w) / 2)
    -- 預設位置避開右上角的通知欄（操作結果都走通知）：右緣碰到通知欄就往左移。currentWidth 要框架 rev 29
    local T = UI.Toast
    if T and T.stackOrigin and T.currentWidth then
        local ok, left = pcall(function() return T.stackOrigin(T.currentWidth()) end)
        if ok and type(left) == "number" and x + w > left then x = math.max(16, left - PAD - w) end
    end
    self.win = UI.Window.new({ x = x, y = math.floor((sh - h) / 2), width = w, height = h,
        title = getText("IGUI_MVM_FleetTitle"), icon = "steeringwheel", theme = theme })
    self:build()
    return self
end

function FleetWindow:getIsVisible() return self.win:getIsVisible() end

function FleetWindow:button(title, fn, style, icon)
    local b = UI.Button.new({ x = 0, y = 0, height = self.ch, title = title, style = style, icon = icon, theme = theme,
        target = self, onClick = fn })
    b:setVisible(false)
    self.page:addChild(b)
    return b
end

-- 輸入框：改字就清掉錯誤標示（fieldError）
function FleetWindow:field(width, placeholder, numbers)
    local f = UI.TextField.new({ x = 0, y = 0, width = width, height = self.ch, placeholder = placeholder, onlyNumbers = numbers,
        theme = theme, onChange = function(field) field:setInvalid(false, nil) end })
    f:setVisible(false)
    self.page:addChild(f)
    return f
end

-- 登記成右欄控制項（換列時先全部隱藏、再由排版放出來）；mutating＝會送出變更，等待回覆或需要復原時停用。
-- 還沒放進視窗的（例：Checkbox）先隱藏再加進右欄內容
function FleetWindow:adopt(c, mutating)
    if c.parent == nil then
        c:setVisible(false)
        self.page:addChild(c)
    end
    self.detailControls[#self.detailControls + 1] = c
    if mutating then self.actionButtons[#self.actionButtons + 1] = c end
    return c
end

function FleetWindow:build()
    local win = self.win
    local top = win:contentTop()
    local body = Body:new(0, top, win.width, win.height - top)
    body.background = false
    body.fleet = self
    body:initialise()
    win:addChild(body)
    self.body = body
    local fh = fontH(FS)
    self.fh, self.ch = fh, fh + 10
    self.guardTag = getText("IGUI_MVM_Guard_Tag")
    self.guardTagW = 18 + measure(self.guardTag, FS)
    self.batchAdded = getText("IGUI_MVM_Batch_Added")
    self.batchAddedW = measure(self.batchAdded, FS)
    local W, H = body.width, body.height

    self.tabs = UI.Tabs.new({ x = PAD, y = PAD, height = self.ch, theme = theme, target = self, onSelect = FleetWindow.onTab,
        selected = "OWNED", items = {
            { id = "OWNED", label = getText("IGUI_MVM_Tab_OWNED") },
            { id = "SHARED", label = getText("IGUI_MVM_Tab_SHARED") },
            { id = "LOG", label = getText("IGUI_MVM_Tab_LOG") },
            { id = "ADMIN", label = getText("IGUI_MVM_Tab_ADMIN") } } })
    self.tabs:setItemVisible("ADMIN", false)
    body:addChild(self.tabs)
    local searchW = math.min(260, math.floor(W * 0.3))
    self.searchHint, self.logSearchHint = getText("IGUI_MVM_Search"), getText("IGUI_MVM_Log_Search")
    self.search = UI.TextField.new({ x = W - PAD - searchW, y = PAD, width = searchW, height = self.ch, theme = theme,
        placeholder = self.searchHint, onChange = function(_, t) self.query = t or ""; self.dirty = true end })
    body:addChild(self.search)
    -- 名額（付費名額視窗）：搜尋框左邊；Economy 不在場時視窗內說明原因
    self.btnSlots = UI.Button.new({ x = 0, y = PAD, height = self.ch, title = getText("IGUI_MVM_Btn_Slots"), icon = "coins",
        theme = theme, target = self, onClick = FleetWindow.onSlots })
    self.btnSlots:setX(W - PAD - searchW - GAP - self.btnSlots.width)
    body:addChild(self.btnSlots)

    self.footerH = fh * 2 + 20
    self.listTop = PAD + self.ch + PAD
    self.listW = math.floor(W * 0.36)
    self.listH = H - self.listTop - self.footerH - PAD
    self.list = UI.VirtualList.new({ x = PAD, y = self.listTop, width = self.listW, height = self.listH,
        rowHeight = fh * 2 + 16, padding = 4,
        createCell = function(l)
            local c = Cell:new(0, 0, 0, 0)
            c.background = false
            c.list, c.fleet = l, self
            return c
        end,
        bindCell = function(_, c, row, index)
            c.row, c.index = row, index
            c.player = row.kind == "PLAYER"
            c.box = self.tab == "ADMIN" and self.batchMode and F.pickable(row)
            c.indent = (self.tab == "ADMIN" and not c.player) and INDENT or 0
            c.tag, c.subToken = nil, nil
            local w = c.width - c.indent - 36 - 10 - (c.box and BOX_W or 0)
            if c.player then
                local info = row.info
                c.count = info and (info.used .. " / " .. info.limit) or ""
                c.countW = getTextManager():MeasureStringX(FS, c.count)
                c.title = fit(row.user == "" and getText("IGUI_MVM_Admin_NoOwner") or row.user, w - c.countW - GAP)
                c.sub, c.titleToken = fit(row.summary, c.box and w - self.batchAddedW - GAP or w), "text"
            elseif row.kind == "FPAUSE" or row.kind == "FPAUSED_SHARED" then
                -- 陣營分享暫停列：陣營圖示與標題用強調色（要處理），副標寫幾台
                c.icon, c.color, c.token, c.titleToken = "users", COL.accent, "accent", "accent"
                c.title, c.sub = fit(F.pausedTitle(row), w), fit(F.pausedSub(row), w)
            elseif row.kind == "NOTICE" then
                -- 通知：圓點強調色＝未讀（離線時收到、打開分頁前沒看過），錯誤色＝車被攻擊
                local sub = F.agoText(row.e.t or 0, getTimestampMs())
                if not row.e.live then sub = sub .. getText("IGUI_MVM_Sep") .. getText("IGUI_MVM_Notice_WhileOffline") end
                c.icon, c.color = nil, nil
                c.title, c.sub = fit(row.text, w), fit(sub, w)
                c.token = row.unread and "accent" or (row.e.bad and "errorText" or "textFaint")
                c.titleToken = "text"
            else
                c.color, c.icon = MVM.Appearance.get(row)
                local sub
                sub, c.subToken = F.rowSub(row, getTimestampMs())
                c.tag = row.guard == "ON"
                c.title, c.sub = fit(F.displayName(row), w), fit(sub, c.tag and w - self.guardTagW - GAP or w)
                c.token, c.titleToken = F.stateToken(row), F.isHistory(row) and "textMuted" or "text"
            end
        end,
        unbindCell = function(_, c) c.row = nil end,
        onSelect = function(_, row)
            self:select(row)
            -- 點玩家列（或焦點框上按 Enter／手把 A）＝選取並切換展開（清單在下一幀重建）
            if row and row.kind == "PLAYER" then self.expanded[row.user] = not row.open; self.dirty = true end
            self:layoutDetail()
        end,
        -- 鍵盤方向鍵／手把上下只移動反白：詳情跟著換，不切換展開（框架 rev 10）
        onHighlight = function(_, row)
            self:select(row)
            self:layoutDetail()
        end,
        onKey = function(_, key, row, index) return self:treeKey(key, row, index) end,
        colors = { thumb = COL.textFaint, thumbHover = COL.textMuted, track = COL.hover } })
    self.list:initialise()
    -- 點玩家列的勾選框只切換批次選取，不改反白與展開；其餘點擊照清單原本的選取
    local listDown = self.list.onMouseDown
    self.list.onMouseDown = function(l, x, y)
        local i = l:indexAt(x, y)
        local row = i and l:getItems()[i]
        if self.tab == "ADMIN" and self.batchMode and x < BOX_W and F.pickable(row) then
            self:togglePick(row)
            return true
        end
        return listDown(l, x, y)
    end
    body:addChild(self.list)

    -- 右欄（pane）：捲動容器裡只有一個內容面板 page，各頁的控制項都加在 page 上、用內容座標排（x 從 0、寬 innerW）。
    -- detailX／detailTop／detailW 是 pane 在 body 的矩形
    self.detailX = PAD * 2 + self.listW
    self.detailTop = self.listTop
    self.detailW = W - self.detailX - PAD
    self.pane = UI.ScrollPanel.new({ x = self.detailX, y = self.detailTop, width = self.detailW, height = self.listH,
        theme = theme, font = FS })
    body:addChild(self.pane)
    self.innerW = self.pane:contentWidth()
    local page = Page:new(0, 0, self.innerW, self.listH)
    page.background = false
    page.fleet = self
    page:initialise()
    self.pane:addChild(page)
    self.page = page
    self.infoH, self.card, self.lines, self.y = 0, {}, {}, 0 -- 詳情卡高度依內容行數（layoutDetail）
    -- 固定區（管理頁頂列、左欄頭）的控制項：不隨右欄捲動，換分頁時 placeColumns 先全部隱藏
    self.fixedControls = {}
    -- 頁尾：保護範圍一句話（依停車保全模式，layoutDetail 模式變了才換；完整說明在綁定確認框）、越權中的提醒；
    -- 兩句都寫得夠短，不截字
    self.overrideActive = getText("IGUI_MVM_Override_Active")

    -- 我的車：鎖定提醒框的「查看綁定租約」、詳情卡座標列的「複製座標」、分享摘要的「管理分享」
    self.btnLease = self:button(getText("IGUI_MVM_Btn_ViewLease"), FleetWindow.onSlots, "primary", nil)
    self.btnCopy = self:button(getText("IGUI_MVM_Btn_CopyCoords"), FleetWindow.onCopy, "ghost", "copy")
    self.btnShare = self:button(getText("IGUI_MVM_Btn_ManageShare"), FleetWindow.onManageShare, "ghost", nil)
    self.btnRename = self:button(getText("IGUI_MVM_Btn_Rename"), FleetWindow.onRename)
    self.btnTransfer = self:button(getText("IGUI_MVM_Btn_Transfer"), FleetWindow.onTransfer)
    self.btnUnclaim = self:button(getText("IGUI_MVM_Btn_Unclaim"), FleetWindow.onUnclaim, "danger")
    self.btnReport = self:button(getText("IGUI_MVM_Btn_ReportLost"), FleetWindow.onReportLost, "danger")
    self.btnCancel = self:button(getText("IGUI_MVM_Btn_CancelRelease"), FleetWindow.onCancelRelease, "primary")
    self.btnReissue = self:button(getText("IGUI_MVM_Btn_Reissue"), FleetWindow.onReissue, "primary")
    self.btnDismiss = self:button(getText("IGUI_MVM_Btn_Dismiss"), FleetWindow.onDismiss)
    self.btnMap = self:button(getText("IGUI_MVM_Btn_Map"), FleetWindow.onMap, "normal", "locate")
    self.btnLook = self:button(getText("IGUI_MVM_Btn_Appearance"), FleetWindow.onAppearance, "normal", "sliders")
    self.btnLeave = self:button(getText("IGUI_MVM_Btn_Leave"), FleetWindow.onLeave, "danger")
    -- 車主的停車保全開關（SLOTS 模式，詳情卡裡）：標籤換成保全狀態那句（layoutCard），tooltip 是框架 rev 17 的
    self.guardBox = UI.Checkbox.new({ x = 0, y = 0, label = getText("IGUI_MVM_Guard_Toggle"), theme = theme,
        target = self, onChange = FleetWindow.onGuard, tooltip = getText("IGUI_MVM_Guard_Toggle_Tip") })
    self.guardBox:setVisible(false)
    self.page:addChild(self.guardBox)
    self.btnGuardSlots = self:button(getText("IGUI_MVM_Btn_GuardSlots"), FleetWindow.onGuardSlots, "normal", "coins")
    self.actionButtons = { self.btnRename, self.btnTransfer, self.btnUnclaim, self.btnReport, self.btnCancel, self.btnReissue,
        self.btnDismiss, self.btnLeave, self.guardBox }
    self.detailControls = { self.btnRename, self.btnTransfer, self.btnUnclaim, self.btnReport, self.btnCancel, self.btnReissue,
        self.btnDismiss, self.btnMap, self.btnLeave, self.btnLook, self.guardBox, self.btnGuardSlots, self.btnLease, self.btnCopy,
        self.btnShare }
    -- 各頁的控制項（FleetShare／FleetAdmin／FleetLog.lua）用 adopt 登記進上面兩張表
    self:buildShare()
    self:buildAdmin()
    self:buildLog()
end

function FleetWindow:who()
    local p = getSpecificPlayer(0)
    if p == nil then return nil end
    return isClient() and p:getUsername() or "local:0"
end

function FleetWindow:bucket()
    local who = self:who()
    return who and C.buckets[who] or nil
end

function FleetWindow:selectedRow() return self.current end

-- 換到另一列：詳情捲回頂端、分享頁關閉；權限開關與帳號欄是「這次要給的分享」草稿、不是這台車現有的分享，換車就清空
-- （rebuild 找不到原選取而改選別列時也走這裡，草稿才不會送到另一台；分享頁開著時 rebuild 不改選，見 F.keepIndex）
function FleetWindow:select(row)
    local oid = row and row.oid
    if oid ~= self.selectedOid then
        self.pane:setYScroll(0)
        self.share = nil
        for _, cb in ipairs(self.checks or {}) do cb:setChecked(false, true) end
        if self.userEntry then self.userEntry:setText("") end
    end
    self.selectedOid, self.current = oid, row
end

-- 鍵盤／手把把反白移到第 i 列（同滑鼠以外的移動：詳情跟著換，不切換展開）
function FleetWindow:highlight(i)
    local row = self.list:getItems()[i]
    if row == nil then return end
    self.list:setSelectedIndex(i)
    self.list:scrollToIndex(i)
    self:select(row)
    self:layoutDetail()
end

-- 管理頁樹狀清單的左右鍵（鍵盤焦點框與手把方向同）：右＝展開／進到第一台車，左＝收合／回到車主；
-- Space＝切換反白中玩家的批次選取（不展開）。回 false 的鍵交回框架（手把會移到上／下一個控制項）
function FleetWindow:treeKey(key, row, index)
    if self.tab ~= "ADMIN" or row == nil or index == nil then return false end
    if key == Keyboard.KEY_SPACE then return self:togglePick(row) end
    local right, left = key == Keyboard.KEY_RIGHT, key == Keyboard.KEY_LEFT
    if not (right or left) then return false end
    local items = self.list:getItems()
    if row.kind == "PLAYER" then
        if right and not row.open then
            self.expanded[row.user] = true
            self.dirty = true
            return true
        end
        if left and row.open then
            self.expanded[row.user] = false
            self.dirty = true
            return true
        end
        local nextRow = items[index + 1]
        if right and nextRow ~= nil and nextRow.kind ~= "PLAYER" then
            self:highlight(index + 1)
            return true
        end
        return false
    end
    if left then
        for i = index - 1, 1, -1 do
            if items[i].kind == "PLAYER" then
                self:highlight(i)
                return true
            end
        end
    end
    return false
end

-- 客戶端看到的陣營（原版同步給所有客戶端）：現在的領袖、自己在不在裡面
local function factionInfo(name)
    local f = Faction and Faction.getFaction(name)
    local p = getSpecificPlayer(0)
    if f == nil or p == nil then return nil end
    local me = p:getUsername()
    return { leader = f:getOwner(), mine = f:getOwner() == me or f:isMember(me) }
end

-- keyed replace：重建清單時保留選取的 oid（管理頁的玩家列以 player:帳號 當鍵）。沒在搜尋時，陣營分享暫停列排在最上面
-- （我的車：可一鍵恢復的；分享給我：暫停提示）
function FleetWindow:rebuild()
    self.dirty = false
    local b = self:bucket()
    local personal = b ~= nil and b.streamId ~= nil
    local admin = personal and b.admin ~= nil
    self.btnSlots:setVisible(personal)
    self.tabs:setItemVisible("LOG", personal)
    self.tabs:setItemVisible("ADMIN", admin)
    if (self.tab == "ADMIN" and not admin) or (self.tab == "LOG" and not personal) then
        self.tab = "OWNED"
        self.tabs:setSelected("OWNED", true)
    end
    local rows
    if self.tab == "ADMIN" then
        rows = F.adminItems(b.admin, b.adminPlayers, self.query, self.expanded, self.adminFilter)
        local t = { players = 0, bound = 0 }
        for _, p in ipairs(b.adminPlayers or {}) do t.players, t.bound = t.players + 1, t.bound + p.used end
        self.totals = t
    elseif self.tab == "LOG" then
        rows = F.noticeItems(b, self.query, self.logReadAt, self.logKind)
        if F.logAutoRead(self.query, self.logKind) then self:markNoticesRead(b) end
    else
        rows = F.filter(b and b.rows, self.tab, self.query)
        if self.query == "" then
            local top = self.tab == "OWNED" and F.pausedGroups(b and b.rows, factionInfo) or F.sharedPausedItems(b)
            for _, row in ipairs(rows) do top[#top + 1] = row end
            rows = top
        end
    end
    -- 分頁標籤先定（未讀數改寬度），placeColumns 才量得到頂列放不放得下
    local unread = MVM.noticeUnread(b)
    self.tabs:setItemLabel("LOG", unread > 0 and getText("IGUI_MVM_Tab_LOG_N", unread) or getText("IGUI_MVM_Tab_LOG"))
    self:placeColumns()
    local keep = F.keepIndex(rows, self.selectedOid, self.share)
    self.list:setItems(rows)
    self.list:setSelectedIndex(keep)
    -- 分享頁開著、原選取被搜尋篩掉：不改選（草稿留著，清掉搜尋字就回來）
    if keep or self.share == nil then self:select(keep and rows[keep] or nil) end
    self:layoutDetail()
end

-- 頂列：分頁靠左，名額鈕＋搜尋框靠右；大字級（例：德文字級 5）放不下就把右邊兩個移到第二行。回傳下面內容的上緣
function FleetWindow:layoutHeader()
    local h, right = self.ch, self.body.width - PAD
    local searchW, slots = self.search.width, self.btnSlots
    local y = PAD
    if PAD + self.tabs.width + GAP + slots.width + GAP + searchW > right then y = PAD + h + GAP end
    self.search:setX(right - searchW)
    self.search:setY(y)
    slots:setX(right - searchW - GAP - slots.width)
    slots:setY(y)
    return y + h + PAD
end

-- 左欄清單與右欄的上緣：管理頁頂列（layoutAdminTop）在兩欄之上，管理頁左欄頭（layoutAdminLeft）與紀錄左欄頭
-- （layoutLogHead）在清單之上；三個都由頁檔排自己的固定控制項（fixedControls）並回傳排完的 y
function FleetWindow:placeColumns()
    for _, c in ipairs(self.fixedControls) do c:setVisible(false) end
    -- 管理員「伺服器設定」子頁的左欄是分組導覽（FleetAdmin 放在 fixedControls），清單與搜尋收起來
    local nav = self.tab == "ADMIN" and self.adminPage == "SETTINGS"
    self.list:setVisible(not nav)
    if nav and self.search:isFocused() then self.search._entry:unfocus() end
    self.search:setVisible(not nav)
    self.search.placeholder = self.tab == "LOG" and self.logSearchHint or self.searchHint -- 框架見到不同就重算截字
    local top, bottom = self:layoutHeader(), self.listTop + self.listH
    local listY = top
    if self.tab == "ADMIN" then
        top = self:layoutAdminTop(top)
        listY = self:layoutAdminLeft(top)
    elseif self.tab == "LOG" then
        listY = self:layoutLogHead(top)
    end
    if self.list.y ~= listY then
        self.list:setY(listY)
        self.list:resize(self.listW, bottom - listY)
    end
    if self.pane.y ~= top then
        self.pane:setY(top)
        self.pane:setHeight(bottom - top)
        self.detailTop = top
    end
end

-- ------------------------------------------------------- 右欄排版介面 ---
-- 各頁檔共用（契約切片定案，並行期不改簽名）：游標 self.y 是 page 的內容座標，可用寬 self.innerW

-- 段落標題（記進 self.headings，page 畫）
function FleetWindow:heading(s)
    self.headings[#self.headings + 1] = { text = s, y = self.y }
    self.y = self.y + self.fh + 4
end

-- 一段文字依寬度換行（x 省略＝0、width 省略＝x 到右緣），每行記進 self.lines（page 畫）
function FleetWindow:text(s, token, ...)
    local x, width = ...
    x = x or 0
    self:textLines(UI.Text.wrap(s, width or (self.innerW - x), FS), token, x)
end

-- 已經斷好的行（例：很長的名單分段斷行、結果留著重用）
function FleetWindow:textLines(lines, token, x)
    for _, l in ipairs(lines) do
        self.lines[#self.lines + 1] = { text = l, x = x or 0, y = self.y, token = token or "text" }
        self.y = self.y + self.fh + 2
    end
end

-- 一排控制項由左往右放，放不下就換到下一排；單顆比整欄寬就夾到整欄寬
function FleetWindow:row(ctrls)
    local right = self.innerW
    local x, y, h = 0, self.y, 0
    for _, c in ipairs(ctrls) do
        if c.width > right then c:setWidth(right) end
        if x > 0 and x + c.width > right then x, y, h = 0, y + h + GAP, 0 end
        x = place(c, x, y)
        h = math.max(h, c.height)
    end
    self.y = y + h + GAP
end

-- 一排控制項靠右（不換行）
function FleetWindow:rowRight(ctrls)
    local w, h = 0, 0
    for i, c in ipairs(ctrls) do w = w + c.width + (i > 1 and GAP or 0) end
    local x = math.max(0, self.innerW - w)
    for _, c in ipairs(ctrls) do
        x = place(c, x, self.y)
        h = math.max(h, c.height)
    end
    self.y = self.y + h + GAP
end

function FleetWindow:gap(n) self.y = self.y + n end

-- 每幀重取的字：fn() 回 文字或斷好的多行, 色票（fn 自己快取，不在每幀組字串；回 nil 不畫）。rows＝預留幾行（省略 1）；
-- 行數變了 fn 設 self.relayout，下一個 tick 重排
function FleetWindow:liveText(fn, rows)
    self.lines[#self.lines + 1] = { fn = fn, x = 0, y = self.y }
    self.y = self.y + (self.fh + 2) * (rows or 1)
end

-- 分隔線＋段落標題（淡色）：危險或少用的動作放在它下面
function FleetWindow:section(s)
    self:gap(PAD)
    self.lines[#self.lines + 1] = { rule = true, x = 0, y = self.y }
    self:gap(PAD)
    if s then
        self:heading(s)
        self.headings[#self.headings].token = "textMuted"
    end
end

-- 車：MVCK 待轉、已結束（歷史）、車主的車。車主的車（照設計稿）：詳情卡（layoutCard：鎖定提醒、複製座標、防破壞開關）
-- → 動作列 → 分享摘要＋「管理分享」（分享頁在 FleetShare.lua 的 openShare／layoutShare）→ 最底「所有權」（轉讓、解除）
function FleetWindow:layoutCar(row, b)
    if row.state == "PENDING_REBIND" then -- MVCK 待轉：車被載入時自動轉正；車找不到（例：拖車裝卸後舊編號消失）時車主可以放棄、釋出名額
        if row.lastKnownX then self:row({ self.btnMap }) end
        self:section(getText("IGUI_MVM_Car_Ownership"))
        return self:row({ self.btnUnclaim })
    end
    if F.isHistory(row) then return self:row({ self.btnDismiss }) end
    local near = F.findLoaded(row)
    self.nearVehicle = near
    local pending = row.state == "PENDING_RELEASE"
    local acts = {}
    if pending then acts[#acts + 1] = self.btnCancel end
    if row.state == "WITNESS_STALE" and near then acts[#acts + 1] = self.btnReissue end
    if row.lastKnownX then acts[#acts + 1] = self.btnMap end
    if F.onMap(row) then acts[#acts + 1] = self.btnLook end
    acts[#acts + 1] = self.btnRename
    self:row(acts)
    self:shareSummary(row)
    if pending then return end
    self:section(getText("IGUI_MVM_Car_Ownership"))
    local own = {}
    if near then own[1] = self.btnTransfer end
    -- 車不在身邊（客戶端沒載入這台車，F.findLoaded）時是「車已遺失，解除綁定」：等沙盒 ReleaseFinalizeHours 才解除
    -- （期間伺服器看到車就取消），提示寫清楚不會通知管理員
    if not near then self.btnReport:setTooltip(getText("IGUI_MVM_ReportLost_Tip", MVM.sandbox("ReleaseFinalizeHours", 24))) end
    own[#own + 1] = near and self.btnUnclaim or self.btnReport
    self:row(own)
end

-- 分享摘要：「分享（N）」＋右側「管理分享」，下面每個對象一行（左對象、右權限）。只讀伺服器的列
function FleetWindow:shareSummary(row)
    local targets = F.shareTargets(row)
    local fh, ch, w = self.fh, self.ch, self.innerW
    self:gap(PAD)
    self.headings[#self.headings + 1] = { text = getText("IGUI_MVM_Share_Count", #targets), y = self.y + math.floor((ch - fh) / 2),
        token = "textMuted" }
    if F.canShare(row) then place(self.btnShare, w - self.btnShare.width, self.y) end
    self.y = self.y + ch + 2
    for _, t in ipairs(targets) do
        local who = t.paused and getText("IGUI_MVM_Share_FactionSuspended", tostring(t.name)) or t.who
        local whoW = math.min(measure(who, FS), math.floor((w - 24) / 2))
        local acts = fit(F.actionsText(t.bits), w - 24 - whoW - PAD)
        self.lines[#self.lines + 1] = { text = fit(who, whoW), x = 12, y = self.y + 3, token = "text" }
        self.lines[#self.lines + 1] = { text = acts, x = w - 12 - measure(acts, FS), y = self.y + 3, token = "textMuted" }
        self.y = self.y + fh + 8
    end
end

-- 分享給我、別人的車（成員、陣營、公開）：退出分享（危險）放最下
function FleetWindow:layoutShared(row, b)
    local acts = {}
    if row.lastKnownX then acts[#acts + 1] = self.btnMap end
    if F.onMap(row) then acts[#acts + 1] = self.btnLook end
    if #acts > 0 then self:row(acts) end
    if row.role == "MEMBER" then
        if #acts > 0 then self:section(nil) end
        self:row({ self.btnLeave })
    end
end

-- 頁面分派：layoutShare（分享頁，self.share 有值時）與 layoutAdminSettings（self.adminPage＝"SETTINGS"）由頁檔提供
function FleetWindow:layoutPage(row, b)
    if self.tab == "ADMIN" then
        if self.adminPage == "SETTINGS" then return self:layoutAdminSettings(row, b) end
        return self:layoutAdminPlayers(row, b)
    end
    if self.tab == "LOG" then return self:layoutNotice(row, b) end
    if row == nil or row.kind == "FPAUSED_SHARED" then return end
    if row.kind == "FPAUSE" then return self:layoutRestore(row, b) end
    if self.share then return self:layoutShare(row, b) end
    if row.state ~= "PENDING_REBIND" and row.role ~= "OWNER" then return self:layoutShared(row, b) end
    return self:layoutCar(row, b)
end

-- 依選取列與角色排詳情卡與控制項（選取變更、資料變更與每 2 秒走近／離開車輛時重排）。內容比右欄高時由 pane 捲動，
-- 鍵盤／手把焦點落到捲出去的控制項時框架自動捲過去
function FleetWindow:layoutDetail()
    local row, b = self.current, self:bucket()
    local recovery = b ~= nil and b.status == "RECOVERY_REQUIRED"
    -- 分享草稿先對快照：那台不在、不是自己的或 epoch 換了就關頁（下一幀 rebuild 照常選列）；編輯的對象不在就轉新增
    local sync = self.share and F.shareSync(self.share, b and b.rows)
    if sync == "close" then
        self.share, self.dirty = nil, true
        MVM.notify(getSpecificPlayer(0), getText("IGUI_MVM_Share_Closed"), false)
    elseif sync == "new" then
        self:shareTargetGone()
        MVM.notify(getSpecificPlayer(0), getText("IGUI_MVM_Share_TargetGone", self.share.who), false)
    end
    local mode = MVM.guardModeFor(b)
    if mode ~= self.disclosureMode then
        -- 頁尾右側兩行：放不下就換行；越權中第二行讓給越權提示，說明截成一行
        local s, fw = getText("IGUI_MVM_Disclosure_" .. mode), self.body.width - self.detailX - PAD
        self.disclosureMode, self.disclosure = mode, s
        local dl = UI.Text.wrap(s, fw, FS)
        -- 超過兩行：第二行接上其餘並截字（不無聲丟掉後半）
        if #dl > 2 then dl = { dl[1], fit(table.concat(dl, " ", 2), fw) } end
        self.disclosureLines, self.disclosureFit = dl, fit(s, fw)
    end
    for _, c in ipairs(self.detailControls) do c:setVisible(false) end
    self.headings, self.lines = {}, {}
    local noCard = self.share or (self.tab == "ADMIN" and self.adminPage == "SETTINGS")
    self:layoutCard(noCard and {} or F.cardLines(row, self.tab, b, self.query, getTimestampMs()), row, b)
    self:layoutPage(row, b)
    -- 這次沒排上的輸入框（換頁、關分享頁）交出文字焦點：隱藏不會放掉焦點，按鍵會繼續打進看不到的欄位
    for _, c in ipairs(self.detailControls) do
        if c._entry and not c:getIsVisible() and c:isFocused() then c._entry:unfocus() end
    end
    self.page:setHeight(self.y)
    self:updateEnabled(recovery)
end

-- 等待 ACK 期間或需要復原時停用所有變更按鈕
function FleetWindow:updateEnabled(recovery)
    local on = self.pending == nil and not recovery
    for _, b in ipairs(self.actionButtons) do b:setEnabled(on) end
end

function FleetWindow:tick()
    local now = getTimestampMs()
    if self.relayout or now - self.lastNearCheck > 2000 then self.relayout, self.lastNearCheck = nil, now; self:layoutDetail() end
    if self.dirty then self:rebuild() end
end

-- 詳情卡（page 頂端）：車主的鎖定原因抽到卡片上方的提醒框（右側「查看綁定租約」）；座標列後面放「複製座標」，放不下
-- 就換到下一行；SLOTS 模式的車輛頁把保全那行換成開關（標籤＝保全狀態）＋右側「防破壞名額」。
-- 算出 self.alert、self.cardY、self.card（每行 h＝行高、ty＝字在行內的位移）、self.infoH，游標 self.y 停在卡片下方
function FleetWindow:layoutCard(lines, row, b)
    local w, fh, ch = self.innerW, self.fh, self.ch
    local carPage = self.tab ~= "ADMIN" and row ~= nil and row.kind == nil and row.role == "OWNER"
    local alert, card = {}, {}
    for _, l in ipairs(lines) do
        if l.alert and carPage then
            alert[#alert + 1] = l
        elseif l.wrap then -- 長文字（通知內容、紀錄分頁的說明）依詳情寬度換行
            local parts = {}
            MVM.BillingUI.wrap(parts, l.text, w - 24, FS, measure)
            for _, s in ipairs(parts) do card[#card + 1] = { text = s, token = l.token } end
        else
            card[#card + 1] = l
        end
    end
    self.alert, self.cardY, self.copyValue = nil, 0, nil
    if #alert > 0 then
        local lease = self.btnLease
        local tw = w - 24 - lease.width - PAD
        local a = { y = 0, lines = {} }
        local y = 10
        for _, l in ipairs(alert) do
            for _, s in ipairs(UI.Text.wrap(l.text, tw, FS)) do
                a.lines[#a.lines + 1] = { text = s, y = y, token = l.token }
                y = y + fh + 2
            end
        end
        a.h = math.max(y, ch) + 10
        place(lease, w - 12 - lease.width, math.floor((a.h - ch) / 2))
        self.alert, self.cardY = a, a.h + GAP
    end
    if #card == 0 then
        self.card, self.infoH, self.y = card, 0, self.cardY
        return
    end
    -- 保全開關：勾＝這台現在有保全（伺服器的列 guard＝ON）；名額不夠的車（OVER）不勾，勾下去＝把名額移到這台。
    -- 保全名額視窗在 Economy 可用時才給
    local guardRow = carPage and not F.isHistory(row) and row.state ~= "PENDING_REBIND" and MVM.guardModeFor(b) == MVM.GUARD.SLOTS
        and GUARDABLE[row.state]
    local slots = guardRow and b.guard and b.guard.economy == "READY" and self.btnGuardSlots
    local y = self.cardY + 10
    local out = {}
    for _, l in ipairs(card) do
        local lh = l.big and fontH(FM) + 4 or fh + 2
        if l.guard and guardRow then
            local box = self.guardBox
            box:setChecked(row.guard == "ON", true)
            local natural = 44 + measure(l.text, FS)
            local room = w - 24 - (slots and slots.width + GAP or 0)
            local wrapSlots = slots and natural > room
            local label = natural > w - 24 and fit(l.text, w - 24 - 44) or l.text
            box:setLabel(label)
            box:setWidth(44 + measure(label, FS))
            place(box, 12, y + 2)
            -- 字由開關的標籤畫（hidden）；card 仍留原句，E2E 照舊找得到保全狀態
            out[#out + 1] = { text = l.text, token = l.token, h = ch + 4, hidden = true }
            y = y + ch + 4
            if slots then
                if wrapSlots then
                    place(slots, 12, y + 2)
                    out[#out + 1] = { text = "", token = l.token, h = ch + 4 }
                    y = y + ch + 4
                else
                    place(slots, w - 12 - slots.width, y - ch - 2)
                end
            end
        elseif l.copy then
            local copy = self.btnCopy
            local tw = measure(l.text, FS)
            if 12 + tw + GAP + copy.width <= w - 12 then
                out[#out + 1] = { text = l.text, token = l.token, h = ch + 4, ty = math.floor((ch + 4 - fh) / 2) }
                place(copy, 12 + tw + GAP, y + 2)
                y = y + ch + 4
            else
                -- 座標字放不下按鈕就把按鈕放下一行；字本身比卡片寬就換行
                local parts = UI.Text.wrap(l.text, w - 24, FS)
                out[#out + 1] = { text = l.text, token = l.token, parts = parts, lineH = fh + 2, h = #parts * (fh + 2) }
                y = y + #parts * (fh + 2)
                place(copy, 12, y + 2)
                out[#out + 1] = { text = "", token = l.token, h = ch + 4 }
                y = y + ch + 4
            end
            self.copyValue = l.copy
        else
            -- 比卡片寬的行換行畫（parts）；text 留原句，E2E 照舊比得到
            local font = l.big and FM or FS
            local parts = measure(l.text, font) > w - 24 and UI.Text.wrap(l.text, w - 24, font)
            if parts and #parts > 1 then
                out[#out + 1] = { text = l.text, token = l.token, big = l.big, parts = parts, lineH = lh, h = #parts * lh }
                y = y + #parts * lh
            else
                out[#out + 1] = l
                y = y + lh
            end
        end
    end
    self.card = out
    self.infoH = y + 10 - self.cardY
    self.y = self.cardY + self.infoH + PAD
end

-- 右欄內容（page 的內容座標）：提醒框、詳情卡、段落標題、文字行（rule＝分隔線）
function FleetWindow:drawPage(el)
    local fh = self.fh
    local a = self.alert
    if a then
        theme:fill(el, 0, a.y, self.innerW, a.h, "errorSurface")
        theme:border(el, 0, a.y, self.innerW, a.h, "errorText")
        for _, l in ipairs(a.lines) do text(el, l.text, 12, a.y + l.y, l.token, FS) end
    end
    local y = self.cardY or 0
    if (self.infoH or 0) > 0 then
        theme:fill(el, 0, y, self.innerW, self.infoH, "well")
        theme:border(el, 0, y, self.innerW, self.infoH, "border")
    end
    y = y + 10
    for _, l in ipairs(self.card or {}) do
        local lh = l.h or (l.big and fontH(FM) + 4 or fh + 2)
        if l.parts then
            for i, s in ipairs(l.parts) do text(el, s, 12, y + (i - 1) * l.lineH, l.token, l.big and FM or FS) end
        elseif not l.hidden and l.text ~= "" then
            text(el, l.text, 12, y + (l.ty or 0), l.token, l.big and FM or FS)
        end
        y = y + lh
    end
    for _, h in ipairs(self.headings) do text(el, h.text, 0, h.y, h.token or "text") end
    local bc = COL.border
    -- 只畫捲到可視區的行（很長的名單不必每幀全畫）；每幀重取的字照樣呼叫（它順便更新送出鈕）
    local top = -(self.pane:getYScroll() or 0)
    local bottom = top + self.pane.height
    for _, l in ipairs(self.lines) do
        if l.fn then
            local s, token = l.fn()
            if type(s) == "table" then
                for i, t in ipairs(s) do text(el, t, l.x, l.y + (i - 1) * (fh + 2), token or "text", FS) end
            elseif s then
                text(el, s, l.x, l.y, token or "text", FS)
            end
        elseif l.y + fh >= top and l.y <= bottom then
            if l.rule then
                el:drawRect(0, l.y, self.innerW, 1, bc.a, bc.r, bc.g, bc.b)
            else
                text(el, l.text, l.x, l.y, l.token, FS)
            end
        end
    end
end

-- 頁尾：名額、保護範圍說明、處理中／需要復原、越權中。操作結果走通知（send、say），不畫在這裡
function FleetWindow:draw(el)
    local fh = self.fh
    local b = self:bucket()
    local fy = el.height - self.footerH
    local bc = COL.border
    el:drawRect(PAD, fy, el.width - PAD * 2, 1, bc.a, bc.r, bc.g, bc.b)
    local q = b and b.quota
    local used, total = MVM.quotaNumbers(b)
    local quota
    if self.tab == "ADMIN" then -- 管理頁不顯示管理員自己的名額（全服總數在管理頁頂列的摘要）
        quota = nil
    elseif used ~= nil then
        quota = getText("IGUI_MVM_Quota", used, total)
        if q and (q.paid or 0) > 0 then
            -- 大字級左欄放不下分項就只顯示已用／上限（分項在名額視窗），不壓到右側說明
            local paid = getText("IGUI_MVM_QuotaPaid", used, total, q.base or 0, q.paid or 0)
            if getTextManager():MeasureStringX(FS, paid) <= self.detailX - PAD * 2 then quota = paid end
        end
    end
    if quota then text(el, quota, PAD, fy + 6, "text") end
    local override = MVM.clientOverride(0)
    local dl = self.disclosureLines or {}
    if override and #dl > 1 then
        text(el, self.disclosureFit, self.detailX, fy + 6, "textMuted", FS)
    else
        for i = 1, math.min(#dl, 2) do text(el, dl[i], self.detailX, fy + 6 + (i - 1) * (fh + 2), "textMuted", FS) end
    end
    local msg, color = nil, "text"
    if self.pending then
        msg, color = getText("IGUI_MVM_Pending"), "textMuted"
    elseif b and b.status == "RECOVERY_REQUIRED" then
        msg, color = getText("IGUI_MVM_Recovery"), "errorText"
    end
    if msg then text(el, msg, PAD, fy + 8 + fh, color) end
    -- 越權指示和訊息同一行：訊息長到會碰到它就不畫（管理頁的越權開關與工具列圖示仍看得到）
    if override and (msg == nil or getTextManager():MeasureStringX(FS, msg) <= self.detailX - PAD * 2) then
        text(el, self.overrideActive, self.detailX, fy + 8 + fh, "errorText")
    end
end

-- ------------------------------------------------------------------ 操作 ---
-- 沒有欄位可標的本機提示（例：車不在身邊）：跳通知；message 留給 E2E 讀
function FleetWindow:say(key, bad)
    self.message, self.messageBad = getText(key), bad ~= false
    MVM.notify(getSpecificPlayer(0), self.message, self.messageBad)
end

-- 輸入值不對：欄位標紅、說明放在欄位提示與鍵盤焦點說明（不跳通知），改字就清掉（field 的 onChange）
function FleetWindow:fieldError(field, key)
    self.message, self.messageBad = getText(key), true
    field:setInvalid(true, self.message)
end

-- okText(ack) 回 成功時的通知[, 是否用錯誤色]（省略＝「完成」；回 nil＝不通知，例：Client.lua 已經自己發了；
-- 呼叫點用 util.done 寫出做了什麼與對象）。失敗的通知由 Client.lua 的 mutationAck 統一發
function FleetWindow:send(command, args, okText)
    if self.pending then return end
    self.pending = command
    self.message = nil
    self:updateEnabled(false)
    if not C.request(getSpecificPlayer(0), command, args, function(ack)
        self.pending = nil
        local bad = not ack.ok
        if ack.ok then
            local warn = false
            if okText then self.message, warn = okText(ack) else self.message = getText("IGUI_MVM_Done") end
            bad = warn == true
            -- 每筆成功都是伺服器確認過的不同請求：不套同句去重（例：連續恢復兩種名額的預設）
            if self.message then MVM.notify(getSpecificPlayer(0), self.message, bad, true) end
        else
            self.message = MVM.reasonTextFor(ack.reason, ack.occupant)
        end
        self.messageBad = bad
        self.dirty = true
    end) then
        self.pending, self.dirty = nil, true -- 協定不符沒送出：不會有回覆，別讓按鈕一直停用
    end
end

-- 確認框：框架 Dialog（模態、只回呼一次）；self.modal 留給 E2E 以 UI.Dialog.close 按確認。arg 可以是兩個參數的 table。
-- opts.ok＝確認鈕的文字鍵（寫出會發生什麼，opts.okArg＝它的參數）；opts.danger＝破壞性動作（紅色）；
-- opts.input＝輸入框 { text, placeholder }，確認時 fn(self, 輸入文字)
function FleetWindow:confirm(textKey, arg, fn, opts)
    opts = opts or {}
    local body = type(arg) == "table" and getText(textKey, arg[1], arg[2]) or getText(textKey, arg)
    self.modal = UI.Dialog.show({ title = getText("IGUI_MVM_FleetTitle"), text = body, theme = theme, input = opts.input,
        confirmText = getText(opts.ok or "UI_Ok", opts.okArg), cancelText = getText("UI_Cancel"), danger = opts.danger == true,
        onResult = function(ok, input) self.modal = nil; if ok then fn(self, input) end end })
end

function FleetWindow:onTab(id)
    self.tab = id
    self.selectedOid, self.current, self.share = nil, nil, nil
    self.pane:setYScroll(0)
    self.dirty = true
    if id == "ADMIN" then self:refreshAdmin() end
    if id == "LOG" then
        local b = self:bucket()
        self.logReadAt = b and b.noticeRead or 0
    end
end

-- 改名：對話框裡改（清空＝恢復原始車名）
function FleetWindow:onRename()
    local row = self.current; if not row then return end
    self:confirm("IGUI_MVM_RenamePrompt", F.modelName(row), function(w, name)
        w:send("rename", { expectedOid = row.oid, expectedEpoch = row.epoch, name = name or "" },
            done("IGUI_MVM_Btn_Rename", F.displayName(row)))
    end, { ok = "IGUI_MVM_Btn_Rename", input = { text = row.name or "", placeholder = F.modelName(row) } })
end

-- 轉讓：對話框裡輸入對方帳號（車要在身邊）
function FleetWindow:onTransfer()
    local row = self.current; if not row then return end
    local v = F.findLoaded(row)
    if v == nil then return self:say("IGUI_MVM_Reason_TOO_FAR") end
    self:confirm("IGUI_MVM_ConfirmTransfer", F.displayName(row), function(w, user)
        if user == nil or user == "" then return w:say("IGUI_MVM_NeedUser") end
        w:send("transfer", { vehicleId = v:getId(), expectedOid = row.oid, expectedEpoch = row.epoch, recipient = user },
            done("IGUI_MVM_Btn_Transfer", F.displayName(row)))
    end, { ok = "IGUI_MVM_Btn_Transfer", danger = true, input = { placeholder = getText("IGUI_MVM_UserHint") } })
end

function FleetWindow:onUnclaim()
    local row = self.current; if not row then return end
    if row.state == "PENDING_REBIND" then
        return self:confirm("IGUI_MVM_ConfirmCancelRebind", F.displayName(row), function(w)
            w:send("cancelRebind", { expectedOid = row.oid }, done("IGUI_MVM_Btn_Unclaim", F.displayName(row)))
        end, { ok = "IGUI_MVM_Btn_Unclaim", danger = true })
    end
    local v = F.findLoaded(row)
    if v == nil then return self:say("IGUI_MVM_Reason_TOO_FAR") end
    self:confirm("IGUI_MVM_ConfirmUnclaim", F.displayName(row), function(w)
        w:send("unclaim", { vehicleId = v:getId(), expectedOid = row.oid, expectedEpoch = row.epoch },
            done("IGUI_MVM_Btn_Unclaim", F.displayName(row)))
    end, { ok = "IGUI_MVM_Btn_Unclaim", danger = true })
end

function FleetWindow:onReportLost()
    local row = self.current; if not row then return end
    self:confirm("IGUI_MVM_ConfirmReportLost", { F.displayName(row), MVM.sandbox("ReleaseFinalizeHours", 24) },
        function(w) w:send("reportLost", { expectedOid = row.oid }, done("IGUI_MVM_Btn_ReportLost", F.displayName(row))) end,
        { ok = "IGUI_MVM_Btn_ReportLost", danger = true })
end

function FleetWindow:onCancelRelease()
    local row = self.current; if not row then return end
    self:send("cancelRelease", { expectedOid = row.oid }, done("IGUI_MVM_Btn_CancelRelease", F.displayName(row)))
end

function FleetWindow:onReissue()
    local row = self.current; if not row then return end
    local v = F.findLoaded(row)
    if v == nil then return self:say("IGUI_MVM_Reason_TOO_FAR") end
    self:send("reissueWitness", { vehicleId = v:getId(), expectedOid = row.oid }, done("IGUI_MVM_Btn_Reissue", F.displayName(row)))
end

function FleetWindow:onDismiss()
    local row = self.current; if not row then return end
    self:confirm("IGUI_MVM_ConfirmDismiss", F.displayName(row), function(w)
        w:send("dismissRecord", { expectedOid = row.oid }, done("IGUI_MVM_Btn_Dismiss", F.displayName(row)))
    end, { ok = "IGUI_MVM_Btn_Dismiss", danger = true })
end

function FleetWindow:onLeave()
    local row = self.current; if not row then return end
    self:confirm("IGUI_MVM_ConfirmLeave", F.displayName(row), function(w)
        w:send("leaveShared", { expectedOid = row.oid }, done("IGUI_MVM_Btn_Leave", F.displayName(row)))
    end, { ok = "IGUI_MVM_Btn_Leave", danger = true })
end

function FleetWindow:onMap()
    local row = self.current; if not row or not row.lastKnownX then return end
    if ISWorldMap.IsAllowed() then ISWorldMap.ShowWorldMap(0, row.lastKnownX, row.lastKnownY, 20) end
end

function FleetWindow:copyCoords(value)
    if Clipboard and Clipboard.setClipboard and pcall(Clipboard.setClipboard, value) then
        self.message, self.messageBad = getText("IGUI_MVM_CoordsCopied", value), false
        MVM.notify(getSpecificPlayer(0), self.message, false)
    end
end

-- 詳情卡的「複製座標」：layoutCard 記下的 x,y,z
function FleetWindow:onCopy() if self.copyValue then self:copyCoords(self.copyValue) end end

-- 「管理分享」：右欄換成分享頁（FleetShare.lua 的 openShare）
function FleetWindow:onManageShare()
    local row = self.current
    if row and self.openShare then self:openShare(row) end
end

-- 管理操作後重抓總表：同一連線依序處理，快照一定反映這次變更
function FleetWindow:adminSend(command, args, okText)
    self:send(command, args, okText)
    self:refreshAdmin()
end

-- 重抓管理總表（查詢，伺服器不回 ACK、殼不設等待狀態，協定不符時 C.request 自己跳通知）；選取、捲動、子頁、篩選都不動，
-- 回覆到了照常 rebuild（keepIndex 留住選取）
function FleetWindow:refreshAdmin() C.request(getSpecificPlayer(0), "adminList", {}, nil) end

-- 車主的停車保全開關：送出後以 ACK 與重送的快照為準（layoutCard 依列的 guard 重設勾選；名額滿等失敗時跳回）
function FleetWindow:onGuard(checked)
    local row = self.current; if not row then return end
    self:send("setGuard", { expectedOid = row.oid, enabled = checked == true }, function(ack)
        return getText(ack.enabled and "IGUI_MVM_Guard_Enabled" or "IGUI_MVM_Guard_Disabled")
    end)
end

function FleetWindow:onSlots()
    if MVM.BillingWindow then MVM.BillingWindow.open() else self:say("IGUI_MVM_NeedFramework") end
end

function FleetWindow:onGuardSlots()
    if MVM.BillingWindow then MVM.BillingWindow.open(MVM.GUARD_PRODUCT) else self:say("IGUI_MVM_NeedFramework") end
end


-- -------------------------------------------------------------- 外觀視窗 ---
-- 每台車在地圖上的圖示、顏色與大小，只存在本機（MVM.Appearance）。車型圖示、色盤與滑桿需要框架 rev 9
local BADGE = { r = 0.06, g = 0.06, b = 0.07, a = 0.92 }
local LookBody = ISPanel:derive("MVMLookBody")

-- 預覽：和地圖標記同一個構圖（彩色外環＋深色圓底＋彩色圖示＋同色名稱）
function LookBody:render()
    local L = self.look
    local c = L.color
    -- 預覽依所選大小縮放（最大 2.5 倍時剛好填滿預覽區）
    local k = MVM.Appearance.scale(L.size) / 2.5
    local cx, cy = PAD + 30, L.top + 30
    local ring, badge, icon = math.floor(56 * k), math.floor(50 * k), math.floor(34 * k)
    UI.Skin.dot(self, cx - math.floor(ring / 2), cy - math.floor(ring / 2), ring, c)
    UI.Skin.dot(self, cx - math.floor(badge / 2), cy - math.floor(badge / 2), badge, BADGE)
    UI.Icons.draw(self, L.icon, cx - math.floor(icon / 2), cy - math.floor(icon / 2), icon, c, 1)
    self:drawText(L.label, cx + 42, cy - math.floor(fontH(FM) / 2), c.r, c.g, c.b, 1, FM)
    text(self, L.note, PAD, PAD, "textMuted", nil)
    for _, h in ipairs(L.headings) do text(self, h.text, PAD, h.y, "textMuted") end
end

local Look = {}
FleetWindow.Look = Look -- E2E 走同一條 pick／apply 路徑

-- 圖示格：框架按鈕的圖示跟字高一樣小，車型側視圖要 20px 以上才分得清，所以自繪 28px
local IconCell = ISPanel:derive("MVMLookIconCell")
function IconCell:prerender()
    local L = self.look
    if L.icon == self.internal then
        theme:fill(self, 0, 0, self.width, self.height, "selected")
        theme:border(self, 0, 0, self.width, self.height, "accent")
    elseif self:isMouseOver() then
        theme:fill(self, 0, 0, self.width, self.height, "hover")
    end
    local s = self.width - 12
    UI.Icons.draw(self, self.internal, 6, 6, s, L.icon == self.internal and L.color or COL.text, 1)
end
function IconCell:onMouseUp() Look.pick(self.look, self); return true end
function IconCell:onMouseDown() return true end
-- 鍵盤 Enter／手把 A（框架 Focus 的 activate）：與點擊同一條路徑
function IconCell:forceClick() Look.pick(self.look, self) end

function Look.pick(L, cell) L.icon = cell.internal end

function Look.apply(L) MVM.Appearance.set(L.oid, L.color, L.icon, L.size); L.fleet.dirty = true; L.win:close() end
function Look.reset(L) MVM.Appearance.reset(L.oid); L.fleet.dirty = true; L.win:close() end
function Look.cancel(L) L.win:close() end

function Look.open(fleet, row)
    local color, icon, _, size = MVM.Appearance.get(row)
    local L = { fleet = fleet, oid = row.oid, icon = icon, size = size, label = F.displayName(row), headings = {},
        color = { r = color.r, g = color.g, b = color.b }, iconButtons = {}, note = getText("IGUI_MVM_Look_LocalNote"),
        top = PAD + fontH(FS) + GAP }
    local W = 460
    local sw, sh = getCore():getScreenWidth(), getCore():getScreenHeight()
    local win = UI.Window.new({ x = math.floor((sw - W) / 2), y = math.floor(sh / 2 - 260), width = W, height = 520,
        icon = "sliders", theme = theme, opaque = true,
        onClose = function(w)
            if fleet.look == L then fleet.look = nil end
            w:removeFromUIManager()
        end })
    L.win = win
    local top = win:contentTop()
    -- 框架標題不截字：長車名會壓到右上關閉鈕（左留白＋圖示約 30，關閉鈕寬＝標題列高）；完整車名在內容第一行
    win:setTitle(fit(getText("IGUI_MVM_AppearanceTitle", L.label), W - 30 - top - GAP))
    -- 內容放捲動區、按鈕列固定在視窗底（同付費名額視窗）：大字級在 720p 時內容比畫面高
    local pane = UI.ScrollPanel.new({ x = 0, y = top, width = W, height = 400, theme = theme, font = FS })
    win:addChild(pane)
    local body = LookBody:new(0, 0, pane:contentWidth(), 400)
    body.background = false
    body.look = L
    body:initialise()
    pane:addChild(body)
    local fh, ch = fontH(FS), fontH(FS) + 10
    local y = L.top + 60 + PAD
    L.headings[1] = { text = getText("IGUI_MVM_Section_Icon"), y = y }
    y = y + fh + 4
    -- 內容右緣＝捲動區內容寬（捲軸槽當右邊距，不再另留 PAD）
    local cw = body.width
    local cell = 44
    local perRow = math.floor((cw - PAD + GAP) / (cell + GAP))
    for i, key in ipairs(MVM.Appearance.ICONS) do
        local col, line = (i - 1) % perRow, math.floor((i - 1) / perRow)
        local b = IconCell:new(PAD + col * (cell + GAP), y + line * (cell + GAP), cell, cell)
        b.background = false
        -- 框架 Focus 的一組目標：方向鍵在圖示之間走、Enter／A 選取
        b.internal, b.look, b._focusKind, b._focusGroup = key, L, "button", "icons"
        b:initialise()
        body:addChild(b)
        L.iconButtons[i] = b
    end
    y = y + math.ceil(#MVM.Appearance.ICONS / perRow) * (cell + GAP) + GAP
    L.headings[2] = { text = getText("IGUI_MVM_Section_Size"), y = y }
    y = y + fh + 4
    local AP = MVM.Appearance
    L.sizeSlider = UI.Slider.new({ x = PAD, y = y, width = cw - PAD, min = AP.SIZE_MIN, max = AP.SIZE_MAX, step = AP.SIZE_STEP,
        value = L.size, theme = theme, target = L, onChange = function(t, v) t.size = v end,
        format = function(v) return math.floor(v + 0.5) .. "%" end })
    body:addChild(L.sizeSlider)
    y = y + L.sizeSlider:getHeight() + GAP
    L.headings[3] = { text = getText("IGUI_MVM_Section_Color"), y = y }
    y = y + fh + 4
    local picker = UI.ColorPicker.new({ x = PAD, y = y, width = cw - PAD, color = L.color, theme = theme, target = L,
        onChange = function(t, c) t.color = c end })
    body:addChild(picker)
    L.picker = picker
    y = y + picker:getHeight() + PAD
    body:setHeight(y)
    -- 按鈕列：左「恢復預設」，右「取消」「套用」（由右往左排）；大字級放不下時「恢復預設」自成一行、另兩顆排下一行
    local reset = UI.Button.new({ x = PAD, y = 0, height = ch, title = getText("IGUI_MVM_Btn_ResetLook"), theme = theme,
        target = L, onClick = Look.reset })
    win:addChild(reset)
    local pair, pairW = {}, 0
    for _, spec in ipairs({ { "IGUI_MVM_Btn_Apply", Look.apply, "primary" }, { "UI_Cancel", Look.cancel, "normal" } }) do
        local b = UI.Button.new({ x = 0, y = 0, height = ch, title = getText(spec[1]), style = spec[3], theme = theme,
            target = L, onClick = spec[2] })
        pair[#pair + 1], pairW = b, pairW + b.width + GAP
        win:addChild(b)
    end
    local two = PAD + reset.width + GAP + pairW > W - PAD
    local footH = (two and ch + GAP or 0) + ch + PAD
    -- 內容被捲動區裁掉時和按鈕列隔一段：裁切邊貼著按鈕看起來像被按鈕壓住
    local cut = y > sh - 20 - top - footH and GAP or 0
    local h = math.max(0, math.min(y, sh - 20 - top - footH - cut))
    pane:setHeight(h)
    local by = top + h + cut
    reset:setY(by)
    if two then by = by + ch + GAP end
    local x = W - PAD
    for _, b in ipairs(pair) do
        x = x - b.width
        b:setX(x)
        b:setY(by)
        x = x - GAP
    end
    win:setHeight(top + h + cut + footH)
    win:setY(math.max(0, math.floor((sh - win.height) / 2)))
    win:addToUIManager()
    win:bringToTop()
    return L
end

function FleetWindow:onAppearance()
    local row = self.current; if not row then return end
    if not (UI.API_REVISION >= 9 and CAPS.colorPicker and CAPS.slider) then return self:say("IGUI_MVM_NeedFramework") end
    if self.look then self.look.win:close() end
    self.look = Look.open(self, row)
end

-- ------------------------------------------------------------ 陣營轉讓 ---
-- 原版陣營視窗「更改擁有者」（ISFactionAddPlayerUI changeOwnership 的確認鈕 → onClick → sendFactionChangeOwner，
-- ISFactionAddPlayerUI.lua:115-135）：有陣營分享的車時先提醒「轉讓後會暫停幾台、車主要恢復」。只是提醒——按轉讓照原版送出，
-- 伺服器照常暫停；取消就留在原版視窗。ISButton 建立面板時才存 onClick 參照，所以換掉類別方法即可。原版檔依路徑排序可能比本檔晚載入，
-- 進遊戲時再試一次（Client.lua 的 OnGameStart 呼叫 MVM.installTransferWarn）；每個類別只包一次（Lua 重載也是）
local function installTransferWarn()
    if ISFactionAddPlayerUI == nil or rawget(ISFactionAddPlayerUI, "_mvmTransferWarn") then return end
    local vanillaClick = ISFactionAddPlayerUI.onClick
    rawset(ISFactionAddPlayerUI, "_mvmTransferWarn", true)
    function ISFactionAddPlayerUI:onClick(button)
        local target = self.selectedPlayer
        if button and button.internal == "ADDPLAYER" and self.changeOwnership and self.faction and target then
            local p = getSpecificPlayer(0)
            local n = F.factionShareCount(p and C.buckets[p:getUsername()])
            if n > 0 then
                -- F.transferModal／transferText 留給 E2E（同 FleetWindow:confirm 的 self.modal）
                local panel, text = self, getText("IGUI_MVM_FactionTransfer_Warn", self.faction:getName(), target, n)
                F.transferText = text
                F.transferModal = UI.Dialog.show({ title = getText("IGUI_SafehouseUI_ChangeOwnership"), theme = theme, text = text,
                    confirmText = getText("IGUI_MVM_Btn_TransferFaction", target), cancelText = getText("UI_Cancel"),
                    onResult = function(ok)
                        F.transferModal = nil
                        if ok and panel.selectedPlayer == target then vanillaClick(panel, button) end
                    end })
                return
            end
        end
        return vanillaClick(self, button)
    end
end
MVM.installTransferWarn = installTransferWarn
installTransferWarn()

-- ------------------------------------------------------------------ 入口 ---
function FleetWindow.ensure()
    if FleetWindow.instance == nil then
        local f = FleetWindow.new()
        f.win:addToUIManager()
        f.win:setVisible(false)
        ISLayoutManager.RegisterWindow(LAYOUT, f.win, f.win) -- Window 自帶 SaveLayout／RestoreLayout
        FleetWindow.instance = f
    end
    return FleetWindow.instance
end

function FleetWindow.toggle()
    local f = FleetWindow.ensure()
    local show = not f.win:getIsVisible()
    f.win:setVisible(show)
    if show then
        f.win:bringToTop()
        f.dirty = true
        local p = getSpecificPlayer(0)
        if p then
            C.request(p, "fleetResync", {})
            C.request(p, "adminList", {}) -- 只有管理員會收到資料；其他人收到空結果，不顯示管理頁
        end
    end
end

-- 玩家選項「顯示車隊按鈕」（選項 > MODS > 車輛管理，預設顯示）：關掉就隱藏車隊入口（工具列入口或浮鈕）。
-- 管理員越權中例外：紅框入口是常駐安全提醒，隱藏偏好不得蓋掉。entryShown 是入口回呼唯一讀的快取（Dock 每幀可能問）
local showButton, entryShown, docked = true, true, false
local function syncEntry()
    entryShown = showButton or MVM.clientOverride(0)
    if docked then
        UI.Dock.refresh()
    elseif F.float then
        if not entryShown then F.float:hideTooltip() end
        F.float:setVisible(entryShown)
    end
end

-- MainOptions 只在載入當下已有 ModOptions 資料時建 MODS 分頁（MainOptions.lua:409-411），所以檔案載入時就註冊。
-- ModOptions.ini 只由 PZAPI.ModOptions:load() 讀回，原版唯一呼叫點是建立選項畫面（MainOptions.lua:2791）；不押在它的
-- 建立時機上，註冊後自己讀一次（load 只照 ini 覆寫 option.value，重複呼叫無害）。沒有 PZAPI、讀不到或沒有值一律顯示
local function registerOptions()
    local options = PZAPI.ModOptions:getOptions("MinidoracatVehicleManager")
    if options == nil then
        options = PZAPI.ModOptions:create("MinidoracatVehicleManager", "ContextMenu_MVM_Menu")
        options:addTickBox("ShowButton", "IGUI_MVM_Opt_ShowButton", true, "IGUI_MVM_Opt_ShowButton_tooltip")
    end
    -- 按「套用」時 MainOptions 先把畫面值寫回 option 再呼叫 apply（MainOptions.lua:3755-3758）
    function options:apply()
        showButton = self:getOption("ShowButton"):getValue() ~= false
        syncEntry()
    end
    -- 原版主選單沒有 MOD 建選項時按套用會把 ModOptions.ini 清空；框架 rev 23 從自己的備份補回，要在 load 之前（showButton 才是補回值）
    if UI.API_REVISION >= 23 and CAPS.modOptionsBackup and UI.ModOptionsBackup then
        local restored = UI.ModOptionsBackup.protect(options)
        if type(restored) == "number" and restored > 0 then
            MVM.log("restored " .. restored .. " settings from the backup (ModOptions.ini was wiped)")
        end
    end
    PZAPI.ModOptions:load()
    showButton = options:getOption("ShowButton"):getValue() ~= false
end
if PZAPI and PZAPI.ModOptions then
    local ok, err = pcall(registerOptions)
    if not ok then MVM.log("mod options failed: " .. tostring(err)) end
end
syncEntry()

-- 越權沒有專屬事件；會改 adminOverride 的路徑（clientReceive 的 ACK／管理快照、角色被撤的 refreshAdminAccess）都會呼叫
-- onFleetChanged，入口在這裡重算。代價是每則伺服器車隊訊息多一次查表，換來入口回呼不必每幀問越權
MVM.onFleetChanged = function(to, ...)
    local command, payload = ...
    local f = FleetWindow.instance
    if f and to == f:who() then
        if payload and payload.identityDenied then
            if f.modal then UI.Dialog.close(f.modal, false) end
            f.pending, f.share, f.current = nil, nil, nil
            f.picked, f.message, f.selectedOid = {}, nil, nil
            f.readSent, f.copyValue = nil, nil
            f.tabs:setSelected("OWNED")
        end
        f.dirty = true
    end
    syncEntry()
end

-- 車外右鍵「車輛管理」子選單加「開啟車隊」
MVM.clientMenuHooks = MVM.clientMenuHooks or {}
table.insert(MVM.clientMenuHooks, 1, function(player, sub)
    sub:addOption(getText("ContextMenu_MVM_OpenFleet"), nil, FleetWindow.toggle)
end)

-- 浮鈕：右緣，避開 MiniMap（0.35H）、公告（0.5H）、經濟（0.5H+40）
local FLOAT_SIZE = 40
local function floatDefault() return getCore():getScreenWidth() - FLOAT_SIZE - 8, math.floor(getCore():getScreenHeight() / 2 + 100) end
local FloatLayout = {}
function FloatLayout.SaveLayout(btn, name, layout)
    layout.x, layout.y = tostring(btn:getX()), tostring(btn:getY())
end
function FloatLayout.RestoreLayout(btn, name, layout)
    local x, y = tonumber(layout.x), tonumber(layout.y)
    if x and y then btn:setPosition(x, y) end
end

local function createFloat()
    if F.float then return end
    local x, y = floatDefault()
    local fallback = getText("IGUI_MVM_FloatFallback") -- 圖示載入失敗時畫的一個字（建立時取一次，不每幀查譯文）
    F.float = UI.FloatButton.new({
        size = FLOAT_SIZE, alwaysOnTop = false, x = x, y = y,
        colors = { surface = COL.surface, hover = COL.hover, border = COL.border },
        drawContent = function(btn)
            -- 越權中：圖示與外框改紅色，常駐提醒
            local on = MVM.clientOverride(0)
            local c = on and COL.errorText or COL.text
            if not UI.Icons.draw(btn, "steeringwheel", 6, 6, FLOAT_SIZE - 12, c, 1) then
                btn:drawTextCentre(fallback, FLOAT_SIZE / 2, FLOAT_SIZE / 2 - 8, c.r, c.g, c.b, 1, UIFont.Medium)
            end
            if on then
                btn:drawRectBorder(0, 0, FLOAT_SIZE, FLOAT_SIZE, 1, c.r, c.g, c.b)
                btn:drawRectBorder(1, 1, FLOAT_SIZE - 2, FLOAT_SIZE - 2, 1, c.r, c.g, c.b)
            end
        end,
        onClick = function() FleetWindow.toggle() end,
        onMoved = function() ISLayoutManager.OnPostSave() end,
        getTooltip = function()
            if MVM.clientOverride(0) then return getText("IGUI_MVM_FleetTitle") .. " <LINE> " .. getText("IGUI_MVM_Override_Active") end
            return getText("IGUI_MVM_FleetTitle")
        end,
    })
    ISLayoutManager.RegisterWindow("MinidoracatVehicleManagerFloat", FloatLayout, F.float)
    syncEntry() -- 玩家隱藏了就不顯示
end

-- 家族工具列（框架 rev 13 Dock）：登記成功就不建浮鈕；舊框架或登記失敗照舊用浮鈕。回呼每幀可能被呼叫，不建 table
docked = CAPS.dock and UI.Dock and UI.Dock.register({
    id = "vehiclemanager", order = 40,
    icon = "media/ui/MinidoracatVehicleManager/dock_steeringwheel.png", iconKey = "steeringwheel", -- 彩色圖讀不到時（框架 rev 21 起）退回白色圖示
    label = function() return getText("IGUI_MVM_FleetTitle") end,
    onClick = FleetWindow.toggle,
    isAvailable = function() return entryShown end, -- 選項 OR 越權中（syncEntry）
    isActive = function() local f = FleetWindow.instance; return f ~= nil and f.win:getIsVisible() end,
    getState = function() if MVM.clientOverride(0) then return "warn" end end, -- 越權中：紅框常駐提醒
    getBadge = function() return MVM.noticeUnreadLocal() end, -- 離線時收到、還沒在「紀錄」分頁看過的通知
    getStatus = function() if MVM.clientOverride(0) then return getText("IGUI_MVM_Override_Active") end end,
})
if not docked then
    Events.OnGameStart.Add(createFloat)
    Events.OnResolutionChange.Add(function()
        if F.float then
            F.float:setPosition(floatDefault())
            ISLayoutManager.TryRestore("MinidoracatVehicleManagerFloat")
        end
    end)
end
