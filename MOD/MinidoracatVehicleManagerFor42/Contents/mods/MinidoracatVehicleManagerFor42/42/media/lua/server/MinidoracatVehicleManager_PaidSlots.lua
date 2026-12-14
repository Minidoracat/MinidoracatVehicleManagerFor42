-- 付費名額方案（Economy 選用整合）。每個產品一份設定檔，來源是伺服器的 MOD 資料目錄
-- MinidoracatVehicleManager/<伺服器名>/ 下的 paid-slots.json（綁定名額）與 guard-slots.json（停車保全名額），
-- Economy 只存目前生效的一份（setPlan）。兩份檔各自輪詢、各自記處理狀態與狀態檔（PS.of[產品]）。
-- 1. Economy READY 後每 POLL_MS 讀一次；文字跟上次處理過的相同就跳過，不同就解析 → setPlan(origin=file) → 狀態檔 → setPlanSource。
--    未就緒、呼叫中斷或回應無效會重試；同一份有格式錯誤的內容不每 5 秒重報。
--    設定檔沒有人可以確認，照存；這次暫停／恢復了幾張自動續租寫進 log 與狀態檔（Economy previewPlan 契約第 5 點）。
-- 2. 檔案不存在：用 Economy 目前生效的方案寫一份（新伺服器＝E.DEFAULTS，兩種販售都關閉）。
--    存在但讀不到：狀態 unreadable，方案不動、不覆寫。
-- 3. 管理員在遊戲內套用（adminPaidSlots SET，product 省略＝綁定名額）前先處理一次該產品的檔案（外部剛改的內容不被蓋掉），
--    先保存候選，再交 Economy 驗證。成功才寫回設定檔；中斷後只補寫與生效方案完全相符的候選，不套回舊價。
--    設定視窗送出前先 PREVIEW 試算會暫停幾張自動續租（Economy 有 previewPlan 時）；確認框一律要填原因，大於 0 時先寫張數、確認鈕改紅色。
-- 4. <檔名>.status.json：每次處理後整份覆寫；外部程式或 AI 改檔後讀它就知道結果。
-- Economy 不在或不支援：開機寫一次 economy_unavailable，不建也不讀設定檔。數值範圍由 Economy 驗證，這裡只驗 JSON 形狀與型別。
if isClient() then return end
require "MinidoracatVehicleManager_Economy"
require "MinidoracatVehicleManager_Export"

local MVM = MinidoracatVehicleManager
local O, E, X, F = MVM.Own, MVM.Econ, MVM.Export, MVM.Files
-- 每個產品的設定檔名（不含 .json）與輪詢狀態：lastText＝上次處理過的文字、status＝最後一次狀態
local PS = { lastPollMs = 0, of = {
    [MVM.ECON_PRODUCT] = { name = "paid-slots" },
    [MVM.GUARD_PRODUCT] = { name = "guard-slots" },
} }
MVM.PaidSlots = PS
PS.POLL_MS = 5000

-- 檔案鍵（群組.鍵）↔ Economy 方案欄位：shared MVM.PAID_FIELDS（client 設定視窗共用）。這裡拆成 { 群組, 鍵, 方案欄位, kind }
local FIELDS, FILE_KEY, ORDER, BY_PLAN, KNOWN, PLAN_OF = {}, {}, { buy = {}, rent = {} }, {}, {}, {}
for i, s in ipairs(MVM.PAID_FIELDS) do
    local group, key = s.file:match("^(%w+)%.(%w+)$")
    local f = { group, key, s.key, s.kind }
    FIELDS[i] = f
    FILE_KEY[s.key] = s.file
    KNOWN[s.file] = true
    PLAN_OF[s.file] = s.key
    ORDER[group][#ORDER[group] + 1] = key
    BY_PLAN[s.key] = f
end

local function typeOk(kind, v)
    if kind == "bool" then return type(v) == "boolean" end
    if kind == "int" then return MVM.isInt(v) end
    return type(v) == "string" and #v >= 1 and #v <= 16 and v:match("^[%w_]+$") ~= nil
end

-- adminPaidSlots 的 values：剛好 12 個方案欄位、型別正確（範圍交給 Economy）
function PS.validPlan(v)
    if type(v) ~= "table" then return false end
    local n = 0
    for k, x in pairs(v) do
        local f = BY_PLAN[k]
        if f == nil or not typeOk(f[4], x) then return false end
        n = n + 1
    end
    return n == #FIELDS
end

-- ------------------------------------------------------------------ JSON ---
-- 最小 JSON 解析（物件、字串、數字、true／false／null；設定檔用不到陣列，遇到就當壞 JSON）。失敗丟錯。
-- null 解成 NULL（不是 nil），鍵才不會消失：多出來的鍵不論值都要報錯。X.json 也把 NULL 寫成 null
local NULL = function() end
local UNESC = { ['"'] = '"', ['\\'] = '\\', ['/'] = '/', b = '\b', f = '\f', n = '\n', r = '\r', t = '\t' }
local function decode(s)
    -- 有些編輯器（Windows PowerShell 5.1 的 Set-Content -Encoding UTF8）會寫 BOM；Java 讀成 U+FEFF，Kahlua 字串是 UTF-16
    if s:byte(1) == 65279 then s = s:sub(2) end
    local pos = 1
    local function ws() pos = s:find("[^ \t\r\n]", pos) or #s + 1 end
    local function str()
        local out = {}
        pos = pos + 1
        while true do
            local c = s:sub(pos, pos)
            if c == "" or c:byte() < 32 then error("bad string") end
            if c == '"' then pos = pos + 1; return table.concat(out) end
            if c == "\\" then
                local e = s:sub(pos + 1, pos + 1)
                if e == "u" then
                    local hex = s:sub(pos + 2, pos + 5)
                    if hex:match("^%x%x%x%x$") == nil then error("bad escape") end
                    local n = tonumber(hex, 16)
                    -- Python json.dumps 預設把非 ASCII 寫成 \uXXXX：Kahlua 的 string.char 收 UTF-16 碼元（StringLib），離線 Lua 用 utf8.char
                    out[#out + 1] = (n >= 128 and utf8 and utf8.char) and utf8.char(n) or string.char(n)
                    pos = pos + 6
                elseif UNESC[e] then
                    out[#out + 1] = UNESC[e]
                    pos = pos + 2
                else error("bad escape") end
            else
                out[#out + 1] = c
                pos = pos + 1
            end
        end
    end
    local value
    value = function()
        ws()
        local c = s:sub(pos, pos)
        if c == "{" then
            local t = {}
            pos = pos + 1
            ws()
            if s:sub(pos, pos) == "}" then pos = pos + 1; return t end
            while true do
                ws()
                if s:sub(pos, pos) ~= '"' then error("bad key") end
                local k = str()
                ws()
                if s:sub(pos, pos) ~= ":" then error("missing colon") end
                pos = pos + 1
                t[k] = value()
                ws()
                local d = s:sub(pos, pos)
                pos = pos + 1
                if d == "}" then return t end
                if d ~= "," then error("missing comma") end
            end
        elseif c == '"' then return str()
        elseif s:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
        elseif s:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
        elseif s:sub(pos, pos + 3) == "null" then pos = pos + 4; return NULL
        end
        -- JSON 數字文法：-?(0|[1-9]\d*)(\.\d+)?([eE][-+]?\d+)?，之後要是 token 邊界（tonumber 也吃 0250、250.）
        local rest = s:sub(pos)
        local num = rest:match("^-?%d+")
        if num == nil or num:match("^-?0%d") then error("bad number") end
        num = num .. (rest:sub(#num + 1):match("^%.%d+") or "")
        num = num .. (rest:sub(#num + 1):match("^[eE][-+]?%d+") or "")
        local after = rest:sub(#num + 1, #num + 1)
        if after ~= "" and after:match("^[ \t\r\n,}]") == nil then error("bad number") end
        pos = pos + #num
        return tonumber(num)
    end
    local v = value()
    ws()
    if pos <= #s then error("trailing data") end
    return v
end

-- 設定檔文字 → values, reason；錯誤回 nil, 錯誤碼, 檔案鍵名
function PS.parse(text)
    local ok, doc = pcall(decode, text)
    if not ok or type(doc) ~= "table" then return nil, "invalid_json" end
    local values = {}
    for _, f in ipairs(FIELDS) do
        local group = doc[f[1]]
        if group == nil then return nil, "missing_field", f[1] end
        if type(group) ~= "table" then return nil, "invalid_type", f[1] end
        local v = group[f[2]]
        if v == nil then return nil, "missing_field", FILE_KEY[f[3]] end
        if not typeOk(f[4], v) then return nil, "invalid_type", FILE_KEY[f[3]] end
        values[f[3]] = v
    end
    local reason = doc.reason
    if reason == NULL then reason = nil end
    if reason ~= nil and type(reason) ~= "string" then return nil, "invalid_type", "reason" end
    for k, v in pairs(doc) do
        if ORDER[k] == nil and k ~= "reason" then return nil, "unknown_field", tostring(k):sub(1, 64) end
        if ORDER[k] then
            for k2 in pairs(v) do
                local key = k .. "." .. tostring(k2)
                if not KNOWN[key] then return nil, "unknown_field", key:sub(1, 64) end
            end
        end
    end
    return values, reason
end

function PS.encode(values, reason)
    local doc = { __order = { "buy", "rent", "reason" }, buy = { __order = ORDER.buy }, rent = { __order = ORDER.rent },
        reason = reason }
    for _, f in ipairs(FIELDS) do doc[f[1]][f[2]] = values[f[3]] end
    return (X.json(doc):gsub(F.REPLACEMENT, "\\ufffd"))
end

-- ----------------------------------------------------------------- files ---
function PS.path(product) return X.folder() .. PS.of[product or MVM.ECON_PRODUCT].name .. ".json" end
function PS.displayPath(product) return F.display(PS.path(product)) end

local STATUS_ORDER = { "state", "source", "revision", "pausedConsents", "pausedAccounts", "resumedConsents", "error", "field",
    "at", "economy" }
-- 有專屬句子的錯誤碼（IGUI_MVM_Paid_FileErr_<碼>，%1＝欄位顯示名稱、%2＝檔案鍵）；其他碼用不帶參數的 _other
local FILE_ERRORS = { invalid_json = true, unreadable = true, write_failed = true, missing_field = true,
    invalid_type = true, unknown_field = true, invalid_plan = true }

-- 給 Economy 唯讀總覽的錯誤說明：只送翻譯鍵與原文資料，句子由客戶端組。不認得的碼不上畫面：
-- 只送通用句，原始碼寫進伺服器 log（狀態檔照樣記原碼，給服主查）
function PS.problem(code, field)
    if code == nil then return nil end
    if FILE_ERRORS[code] ~= true then
        MVM.log("paid-slots problem without a translation: " .. tostring(code) .. " field=" .. tostring(field))
        return { key = "IGUI_MVM_Paid_FileErr_other" }
    end
    local plan = field and PLAN_OF[field]
    return { key = "IGUI_MVM_Paid_FileErr_" .. code,
        field = plan and ("IGUI_MVM_Paid_Name_" .. plan) or nil, ref = field and field:sub(1, 64) or nil }
end

local function call(name, ...)
    local ok, res = pcall(E.src[name], ...)
    if not ok or type(res) ~= "table" then return { ok = false, error = ok and "invalid_response" or "exception" } end
    return res
end

-- 只補送失敗的輸出，不再套用方案、不重算續租張數或變更時間。
local function flush(product, p)
    if p.pendingStatus and F.write(X.folder() .. p.name .. ".status.json", p.pendingStatus) then p.pendingStatus = nil end
    if p.pendingSource and E.src then
        local res = call("setPlanSource", product, p.pendingSource)
        if res.error == "invalid_args" then MVM.log(p.name .. " source rejected: " .. tostring(res.field)) end
        if res.ok == true or res.error == "invalid_args" then p.pendingSource = nil end
    end
end

local function report(product, st)
    local p = PS.of[product]
    st.at, st.economy = X.utc(getTimestampMs()), E.status
    p.status = st
    local doc = { __order = STATUS_ORDER }
    for _, k in ipairs(STATUS_ORDER) do doc[k] = st[k] == nil and NULL or st[k] end
    p.pendingStatus = X.json(doc)
    if E.src then
        -- Economy 的來源欄位上限 160；管理視窗仍顯示完整寫入位置。
        local file = PS.displayPath(product)
        if #file > 160 then file = PS.path(product) end
        if #file > 160 then file = p.name .. ".json" end
        p.pendingSource = { file = file, problem = PS.problem(st.error, st.field) }
    end
    flush(product, p)
    if p.pendingStatus then MVM.log(p.name .. ".status.json write failed; will retry") end
    if p.pendingSource then MVM.log(p.name .. " source report failed; will retry") end
end

local function planOf(p)
    local out = {}
    for _, f in ipairs(FIELDS) do out[f[3]] = p[f[3]] end
    return out
end

-- setPlan／previewPlan 回的自動續租計數：暫停幾張、涉及幾個帳號、恢復幾張。舊 Economy 不回，就是 nil（狀態檔寫 null）
local COUNTS = { "pausedConsents", "pausedAccounts", "resumedConsents" }
local function withCounts(res, into)
    for _, k in ipairs(COUNTS) do into[k] = MVM.isInt(res[k]) and res[k] >= 0 and res[k] or nil end
    return into
end

-- 檔案不存在：寫一份目前生效的方案。provisional（舊方案欄位不合）不記為已處理，下輪讀回後經 setPlan 取代
function PS.create(product)
    local p = PS.of[product]
    local res = call("getPlan", product)
    if res.ok ~= true or type(res.plan) ~= "table" then
        local why = res.error or "invalid_response"
        if why ~= "not_ready" and (not p.status or p.status.error ~= why) then
            report(product, { state = "error", source = "created", error = why })
        end
        return
    end
    local text = PS.encode(res.plan)
    if not F.save(PS.path(product), text, nil) then
        if p.status == nil or p.status.error ~= "write_failed" then
            report(product, { state = "error", source = "created", error = "write_failed" })
        end
        return
    end
    if res.plan.provisional then return end
    p.lastText = text
    report(product, { state = "ok", source = "created", revision = res.plan.revision })
    return true
end

function PS.poll(product)
    local p = PS.of[product]
    flush(product, p)
    if E.status ~= "READY" or E.src == nil then return end
    local revision, created, provisional
    local text, why = F.resume(PS.path(product), function(target, initial)
        -- 中途退出也可能發生在 setPlan 之前；候選本身不是核准的證據。
        local current = call("getPlan", product)
        local values = PS.parse(target)
        if not values or current.ok ~= true or type(current.plan) ~= "table" then return false end
        for _, f in ipairs(FIELDS) do
            if values[f[3]] ~= current.plan[f[3]] then return false end
        end
        revision, created, provisional = current.plan.revision, initial, current.plan.provisional
        return initial or not provisional
    end)
    if why == "missing" then
        p.lastText = nil
        return PS.create(product)
    end
    if why == "recovered" and provisional then p.lastText = nil end
    if why == "recovered" and not provisional then
        p.lastText = text
        local st = p.status
        local recovered = { state = "ok", source = created and "created" or "admin", revision = revision }
        if not created and st and st.revision == revision then withCounts(st, recovered); recovered.source = st.source end
        report(product, recovered)
        return true
    end
    if text == nil then
        if p.status and p.status.error == "write_failed" then return end
        -- 存在但讀不到：方案不動、不覆寫；恢復可讀時重新處理（同一份內容也要清掉錯誤）
        p.lastText = nil
        if p.status == nil or p.status.error ~= "unreadable" then
            MVM.log(p.name .. ".json not loaded: " .. tostring(why))
            report(product, { state = "error", source = "file", error = "unreadable" })
        end
        return
    end
    if text == p.lastText then return true end
    local values, reason, field = PS.parse(text)
    local st
    if values == nil then
        st = { state = "error", source = "file", error = reason, field = field }
    else
        local res = call("setPlan", product, values, { actor = "file", origin = "file", reason = reason })
        if res.error == "not_ready" then return end
        if res.error == "exception" or res.error == "invalid_response" then
            p.lastText = nil
            if not p.status or p.status.error ~= res.error then
                report(product, { state = "error", source = "file", error = res.error })
            end
            return
        end
        if res.ok == true then
            st = withCounts(res, { state = "ok", source = "file", revision = res.revision })
            if res.updated == true then
                MVM.log(p.name .. ".json applied revision=" .. tostring(res.revision) .. " pausedConsents="
                    .. tostring(st.pausedConsents) .. " pausedAccounts=" .. tostring(st.pausedAccounts)
                    .. " resumedConsents=" .. tostring(st.resumedConsents))
            end
        else
            st = { state = "error", source = "file", error = tostring(res.error), field = FILE_KEY[res.field] or res.field }
        end
    end
    p.lastText = text
    report(product, st)
    return true
end

function PS.tick()
    if O.maintenance or E.status == "OFF" then return end
    local t = getTimestampMs()
    if MVM.recent(t, PS.lastPollMs, PS.POLL_MS) then return end
    PS.lastPollMs = t
    for _, product in ipairs(MVM.PRODUCTS) do PS.poll(product) end
end

-- 排在 E.init 之後（本檔 require Economy，它先註冊 OnServerStarted）
function PS.start()
    if O.maintenance then return end
    PS.lastPollMs = 0
    for _, product in ipairs(MVM.PRODUCTS) do
        local p = PS.of[product]
        p.lastText, p.status, p.pendingStatus, p.pendingSource = nil, nil, nil, nil
        if E.status ~= "READY" and E.status ~= "OFF" then report(product, { state = "economy_unavailable", source = "file" }) end
    end
end

-- ----------------------------------------------------------------- admin ---
local function fail(reason, field) return { ok = false, reason = reason, field = field } end

-- Economy setPlan／previewPlan 的錯誤 → 指令原因碼（欄位轉回設定檔鍵名）
local function planFail(res)
    if res.error == "stale_revision" then return fail("STALE_REVISION") end
    if res.error == "invalid_plan" or res.error == "unknown_fields" then
        return fail("INVALID_PLAN", FILE_KEY[res.field] or res.field)
    end
    return fail("ECONOMY_UNAVAILABLE")
end

-- Server.lua 的 H.adminPaidSlots 已驗過管理員與 SCHEMA（product 省略＝綁定名額）
function PS.admin(who, a)
    local product = a.product or MVM.ECON_PRODUCT
    local p = PS.of[product]
    if p == nil then return fail("BAD_ARGS") end
    local ready = E.status == "READY" and E.src ~= nil
    if a.op == "GET" then
        if not ready then return { ok = true, economy = E.status, product = product } end
        local res = call("getPlan", product)
        if res.ok ~= true or type(res.plan) ~= "table" then return fail("ECONOMY_UNAVAILABLE") end
        local lc = res.lastChange
        return { ok = true, economy = E.status, product = product, plan = planOf(res.plan), revision = res.plan.revision,
            provisional = res.plan.provisional, currencies = E.currencies, file = PS.displayPath(product), status = p.status,
            lastChange = type(lc) == "table" and { actor = lc.actor, origin = lc.origin, at = lc.at, reason = lc.reason } or nil }
    end
    if a.values == nil then return fail("BAD_ARGS") end
    if a.op == "PREVIEW" then
        if not ready then return fail("ECONOMY_UNAVAILABLE") end
        -- 舊 Economy 沒有試算：回 preview=false，視窗照舊直接確認（契約第 1 點）
        if type(E.src.previewPlan) ~= "function" then return { ok = true, preview = false } end
        if not PS.poll(product) then return fail("ECONOMY_UNAVAILABLE", nil) end
        local res = call("previewPlan", product, planOf(a.values))
        if res.ok ~= true then return planFail(res) end
        local out = withCounts(res, { ok = true, preview = true, revision = res.revision })
        -- 計數不全就不能說「不會暫停」：當成 Economy 出錯，不開少了警告的確認框
        for _, k in ipairs(COUNTS) do if out[k] == nil then return fail("ECONOMY_UNAVAILABLE") end end
        return out
    end
    if a.expectedRevision == nil then return fail("BAD_ARGS") end
    local reason = type(a.reason) == "string" and a.reason:match("^%s*(.-)%s*$") or ""
    if #reason < 1 or #reason > 256 then return fail("NEED_REASON") end
    if not ready then return fail("ECONOMY_UNAVAILABLE") end
    -- 先處理還沒輪詢到的外部修改：合法就讓 revision 前進（管理員的舊版本變成 STALE_REVISION），不合法照常記錯
    if not PS.poll(product) then return fail("ECONOMY_UNAVAILABLE", nil) end
    local values, path = planOf(a.values), PS.path(product)
    local text = PS.encode(values, reason)
    if not F.stage(path, text, p.lastText) then
        p.lastText = nil
        report(product, { state = "error", source = "admin", error = "write_failed" })
        return fail("ECONOMY_UNAVAILABLE", nil)
    end
    local res = call("setPlan", product, values,
        { actor = who, origin = "admin", reason = reason, expectedRevision = a.expectedRevision })
    if res.ok ~= true then
        if res.error == "exception" or res.error == "invalid_response" or not F.write(path .. ".pending.txt", "done") then
            report(product, { state = "error", source = "admin", error = "write_failed" })
        end
        return planFail(res)
    end
    local changed = type(res.changed) == "table" and res.changed or {}
    local fileError
    if F.read(path) == p.lastText and F.finish(path, text) then p.lastText = text else fileError = "write_failed" end
    local out = withCounts(res, { ok = true, revision = res.revision, changed = changed, fileError = fileError })
    report(product, withCounts(res, { state = fileError and "error" or "ok", source = "admin", revision = res.revision,
        error = fileError }))
    O.audit("WARN", "ADMIN_PAID_SLOTS", { actor = who, role = "ADMIN", count = #changed,
        reason = product .. " " .. table.concat(changed, ",") .. " " .. reason
            .. ((out.pausedConsents or 0) > 0 and (" paused=" .. out.pausedConsents .. "/" .. tostring(out.pausedAccounts)) or "") })
    return out
end

if Events.OnServerStarted then Events.OnServerStarted.Add(PS.start) end
-- PauseEmpty 空服暫停時 OnTick 不跑，但 Economy 的自動續租排程照常收費：讀檔要跟它一樣用 OnTickEvenPaused（LuaEventManager.java:594）
Events.OnTickEvenPaused.Add(PS.tick)
