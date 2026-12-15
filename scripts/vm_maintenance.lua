-- 僅由 vm_engine 放進一次性專服副本。正式 MOD 不載入檔案、不接收維護命令。
if not isServer() then return end
require "MinidoracatVehicleManager_OwnershipSystem"
require "MinidoracatVehicleManager_Export"
local MVM = MinidoracatVehicleManager
local O, json = MVM.Own, MVM.Export.json
local R = O.R
O.maintenance = true -- 在 GOS 初始化前禁止一般維護、帳本變更與自動放行

local function need(ok, reason)
    if not ok then error(reason) end
end

local function readRequest()
    local f = getFileReader("vm-maintenance.txt", false)
    need(f, "missing request")
    local action, steam, shards, orphan = f:readLine(), f:readLine(), f:readLine(), f:readLine()
    local extra = f:readLine()
    f:close()
    need((steam == "1" or steam == "0") and orphan and not extra, "request format")
    local missing = {}
    if shards ~= "" then
        local start = 1
        repeat
            local stop = shards:find(",", start, true) or #shards + 1
            local k = tonumber(shards:sub(start, stop - 1))
            need(action == "accept_loss" and MVM.isInt(k) and k > 0 and k <= O.SHARD_LIMITS.shards and not missing[k], "shard list")
            missing[k] = true
            start = stop + 1
        until start > #shards + 1
    end
    need((action == "orphan_release") == (orphan ~= ""), "orphan argument")
    return action, steam == "1", missing, orphan, shards ~= ""
end

-- 資料表的字串鍵與數字鍵不可混同。按鍵值對排序，空表也有明確表示；只在最外層排除兩個警示。
local identity = setmetatable({}, { __index = function(_, key) return key end })
local function canonical(value, skipFlag)
    local kind = type(value)
    if kind ~= "table" then
        need(kind == "string" or kind == "boolean" or (kind == "number" and value == value and math.abs(value) < math.huge), "unsupported value")
        return json(value)
    end
    local rows = {}
    for key, item in pairs(value) do
        if not skipFlag or key ~= "recovery" then
            rows[#rows + 1] = "[" .. canonical(key, false) .. "," .. canonical(item, false) .. "]"
        end
    end
    return "[" .. table.concat(MVM.sortByKey(rows, identity), ",", 1, #rows) .. "]"
end

local function evidence(st, sn)
    -- 42.22.2 getFileWriter 只接受白名單副檔名。
    local file = getFileWriter("vm-maintenance-rows.txt", true, false)
    need(file, "cannot write evidence")
    local counts = { __order = O.SHARDED_MAPS }
    for _, name in ipairs(O.SHARDED_MAPS) do
        local prefix, count = "[" .. json(name) .. ",", 0
        for key, value in pairs(st[name]) do
            file:write(prefix .. canonical(key, false) .. "," .. canonical(value, false) .. "]\n")
            count = count + 1
        end
        counts[name] = count
    end
    file:write('["meta",0,' .. canonical(R.meta, true) .. ']\n')
    file:write('["sentinel",0,' .. canonical(sn, true) .. ']\n')
    file:close()
    return counts
end

-- 不能用一般 O.ready() 試開：它會替缺失的哨兵建新基準。只接受同一帳本、同版次、可解讀的結構。
local function validate(st, sn)
    if R.loaded ~= "disk" or R.originalSchema ~= 1 or not sn.installed or sn.schemaVersion ~= 1 or
        st.ledgerId == "" or st.ledgerId ~= sn.ledgerId or not MVM.isInt(st.ledgerRevision) or st.ledgerRevision < 0 or
        st.ledgerRevision ~= sn.ledgerRevision or not MVM.isInt(sn.recordCount) or sn.recordCount < 0 or R.checkBroken or R.gosLimit then
        return "INVALID_BASELINE"
    end
    for name, binding in pairs(st.identityBindings) do
        if type(name) ~= "string" or type(binding) ~= "table" or (binding.reserved ~= nil and type(binding.reserved) ~= "boolean") then
            return "INVALID_RESERVATION"
        end
    end
    local sql = {}
    for id, rec in pairs(st.recordsByOid) do
        if type(rec) ~= "table" or rec.oid ~= id or type(id) ~= "string" or type(rec.epoch) ~= "string" then return "INVALID_RECORD" end
        if O.AUTHORIZABLE[rec.recordState] then
            if not MVM.isInt(rec.sqlIdHint) or not MVM.isInt(rec.keyIdHint) or type(rec.vehicleScript) ~= "string" then return "INVALID_RECORD" end
            if not rec.removedAtMs then
                if sql[rec.sqlIdHint] then return "DUPLICATE_SQLID" end
                sql[rec.sqlIdHint] = true
            end
        elseif not O.TOMBSTONE[rec.recordState] then return "INVALID_RECORD" end
    end
end

local function run()
    local action, steam, missing, orphan, replacing = readRequest()
    local st = O.state()
    need(st and O.maintenance and R.status == "INIT", "maintenance not exclusive")
    local sn = ModData.get("MinidoracatVehicleManagerSentinel") or {}
    local invalid = validate(st, sn)
    local fault = invalid or R.loadFault or ""
    local mainFlag, snFlag = R.originalRecovery or "", sn.recovery or ""
    local records = 0
    for _ in pairs(st.recordsByOid) do records = records + 1 end
    if fault == "" and records < sn.recordCount then fault = "LEDGER_RECORDS_MISSING" end
    local ready = fault == "" and mainFlag == "" and snFlag == "" and sn.recordCount == records
    local sizesMatch = R.originalShardCount == st.shardCount
    local shards = { __array = true }
    for k = 1, st.shardCount do
        local fact = R.shardFacts[k]
        need(fact, "unknown shard")
        if fact.state ~= "read" then ready = false end
        local z = R.expect[k]
        if type(z) ~= "table" or z[1] ~= fact.records or z[2] ~= fact.entries then sizesMatch = false end
        if action ~= "inspect" then
            if fact.state == "new" then
                need(action == "accept_loss", "new shard")
            elseif missing[k] then
                need(fact.state == "missing", "unexpected file")
            else
                need(fact.state == "read", "unreadable shard")
            end
        end
        shards[k] = { __order = { "k", "state", "expected", "records", "entries" }, k = k,
            state = fact.state, expected = fact.expected, records = fact.records, entries = fact.entries }
    end
    if action ~= "inspect" then
        need(not invalid and records <= sn.recordCount, "invalid baseline")
        if action == "orphan_release" then
            need(ready and st.recoveryOrphans and st.recoveryOrphans[orphan] == true, "unknown orphan")
            st.recoveryOrphans[orphan] = "release"
        else
            need(replacing or (not ready and (mainFlag ~= "" or snFlag ~= "" or fault ~= "")), "not locked")
            if action == "verify" then
                need(fault == "" and sn.recordCount == records and sizesMatch, "incomplete")
            elseif action == "accept_loss" then
                need(fault == "" or fault == "LEDGER_RECORDS_MISSING" or fault == "LEDGER_SHARD_MISSING", "unknown fault")
                for k = 1, O.SHARD_LIMITS.shards do
                    if missing[k] or (shards[k] and shards[k].state == "new") then
                        need((shards[k] and shards[k].state == "new") or O.restoreMissingShard(k), "cannot recreate shard")
                        shards[k] = { __order = { "k", "state", "records", "entries" }, k = k, state = "read", records = 0, entries = 0 }
                    end
                end
                st.recoveryOrphans = st.recoveryOrphans or {}
                st.lossAcceptedRevision = st.ledgerRevision + 1
                if steam then
                    -- 接受損失時仍保留舊服的關聯名稱，不改寫已知項目。
                    local function reserve(name)
                        if name and st.identityBindings[name] == nil then
                            O.mapSet("identityBindings", name, { reserved = true, src = "RECOVERY", atMs = getTimestampMs() })
                        end
                    end
                    for _, rec in pairs(st.recordsByOid) do
                        reserve(rec.ownerUser)
                        reserve(rec.factionOwnerUser)
                        for _, g in ipairs(rec.grants or {}) do reserve(g.user) end
                    end
                    for _, pending in pairs(st.pendingRebindByLegacyKey) do reserve(pending.ownerUser) end
                    for _, map in ipairs({ "quotaOverrides", "guardOverrides", "ownerActivity", "knownUsers", "rvStays" }) do
                        for name in pairs(st[map]) do reserve(name) end
                    end
                end
            else error("unknown action") end
            R.meta.recovery, sn.recovery = nil, nil
            mainFlag, snFlag, fault = "", "", ""
        end
        if action ~= "verify" then
            st.ledgerRevision = st.ledgerRevision + 1
            sn.ledgerRevision, sn.recordCount = st.ledgerRevision, records
        end
        need(R.status == "INIT" and not R.checkBroken and not R.gosLimit, "unexpected maintenance write")
        ready = true
    end
    local orphans, names = { __array = true }, { __array = true }
    for id, state in pairs(st.recoveryOrphans or {}) do if state == true then orphans[#orphans + 1] = id end end
    orphans = MVM.sortByKey(orphans, identity)
    orphans.__array = true
    for name, binding in pairs(st.identityBindings) do
        if type(name) == "string" and type(binding) == "table" and binding.reserved == true then names[#names + 1] = name end
    end
    names = MVM.sortByKey(names, identity)
    names.__array = true
    local counts = evidence(st, sn)
    return { __order = { "ok", "action", "ready", "ledgerId", "revision", "sentinelId", "sentinelRevision", "expected", "records",
        "mainFlag", "sentinelFlag", "fault", "checkBroken", "gosLimit", "shards", "counts", "orphans", "schema", "worldVersion",
        "sizesMatch", "lossAccepted", "reserved", "reservedNames" },
        ok = true, action = action, ready = ready, ledgerId = st.ledgerId, revision = st.ledgerRevision,
        sentinelId = sn.ledgerId or "", sentinelRevision = sn.ledgerRevision or -1, expected = sn.recordCount or -1, records = records,
        mainFlag = mainFlag, sentinelFlag = snFlag, fault = fault, checkBroken = R.checkBroken == true, gosLimit = R.gosLimit == true,
        shards = shards, counts = counts, orphans = orphans, schema = st.schemaVersion, worldVersion = O.Ledger.instance.system:loadedWorldVersion(),
        sizesMatch = sizesMatch, lossAccepted = st.lossAcceptedRevision ~= nil, reserved = #names, reservedNames = names }
end

Events.OnServerStarted.Add(function()
    local ok, report = pcall(run)
    if not ok then report = { __order = { "ok", "error" }, ok = false, error = tostring(report) } end
    local file = getFileWriter("vm-maintenance.json", true, false)
    if not file then print("[VM-MAINT] ERROR cannot write report"); return end
    file:write(json(report) .. "\n")
    file:close()
    if ok then print("[VM-MAINT] DONE") else print("[VM-MAINT] ERROR " .. report.error) end
end)
