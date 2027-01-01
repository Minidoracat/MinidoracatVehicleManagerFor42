--[[
煙霧測試：用假的 PZ 全域載入**真正的** MOD Lua（API／OwnershipSystem／Server／Client），跑行為情境並斷言結果。

    lua scripts/smoke_harness.lua        （repo 根目錄執行；標準 Lua 5.x 即可）

限制：這是標準 Lua，不是 Kahlua；引擎行為（GOS 落盤、封包、Faction 真實物件）只能靠實機 E2E。
寫情境的原則：安全邊界要有反面斷言；新防線先植入違規證明它會抓。
]]

local MEDIA = "MOD/MinidoracatVehicleManagerFor42/Contents/mods/MinidoracatVehicleManagerFor42/42/media/lua"

-- ===== 假的 PZ 全域 =====
local nowMs = 5000000
local logLines = {}
local serverMode = true -- false＝SP（isServer false）

function getTimestampMs() return nowMs end
function isClient() return false end
function isServer() return serverMode end
function writeLog(_, text) logLines[#logLines + 1] = text end
function getText(key, ...)
    local args = { ... }
    if #args == 0 then return key end
    for i, v in ipairs(args) do args[i] = tostring(v) end
    return key .. "(" .. table.concat(args, ",") .. ")"
end
local realPrint = print
print = function(...) end -- MOD 的 log 不洗版；測試輸出走 out()
local function out(s) realPrint(s) end

local uuidN = 0
function getRandomUUID() uuidN = uuidN + 1; return string.format("uuid-%08d", uuidN) end

local handlers = {}
Events = setmetatable({}, { __index = function(t, name)
    local ev = { Add = function(fn) handlers[name] = handlers[name] or {}; table.insert(handlers[name], fn) end,
        Remove = function(fn)
            for i, f in ipairs(handlers[name] or {}) do if f == fn then table.remove(handlers[name], i) return end end
        end }
    rawset(t, name, ev)
    return ev
end })
local function fire(name, ...) for _, fn in ipairs(handlers[name] or {}) do fn(...) end end

local function javaList(items)
    return { size = function() return #items end, get = function(_, i) return items[i + 1] end,
        iterator = function()
            local i = 0
            return { hasNext = function() return i < #items end, next = function() i = i + 1; return items[i] end }
        end }
end

-- GOS：照原版順序——new() 內 modData（含存檔 state）已就緒、呼叫 initSystem，
-- instance 要等 new() 回傳後才由 OnSGlobalObjectSystemInit 設定（SGlobalObjectSystem.lua:11-28,246）
local sysKeys, pendingDisk = nil, nil
SGlobalObjectSystem = { new = function(cls, name)
    local o = setmetatable({ name = name, state = pendingDisk, system = {
        setModDataKeys = function(_, k) sysKeys = k end, setObjectModDataKeys = function() end,
        setObjectSyncKeys = function() end } }, cls)
    o:initSystem()
    return o
end, initSystem = function() end, RegisterSystemClass = function(cls) SGlobalObjectSystem.registered = cls end }
-- 分片系統：GOS.disk＝上次存檔（每系統只存白名單鍵），GOS.live＝已註冊的系統（存檔時寫出）
-- （主 chunk 區域變數已近 200 上限：分片 mock 收在單一表 GOS）
-- validEmpty[name]：引擎讀得完、沒有存檔鍵的合法 GOS 檔（版本有效）；cut[name]：讀到一半掛掉（鍵已讀進、版本沒設）；objects[name]：檔裡的全域物件數
local GOS = { disk = {}, live = {}, validEmpty = {}, cut = {}, objects = {} }
function GOS.copy(t)
    if type(t) ~= "table" then return t end
    local c = {}
    for k, v in pairs(t) do c[k] = GOS.copy(v) end
    return c
end
function GOS.same(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return a == b end
    for k, v in pairs(a) do if not GOS.same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
-- 沒有 registerSystem：帳本不能用它（會再讀一次檔，SGlobalObjects.java:31-39），呼叫就報錯。newSystem 只建空系統、不讀檔
SGlobalObjects = { others = 5, getSystemCount = function()
    local n = SGlobalObjects.others + 1 -- 原版 5 個＋主帳本
    for _ in pairs(GOS.live) do n = n + 1 end
    return n
end, newSystem = function(name)
    if GOS.live[name] then error("system with that name already exists") end
    local sys = { md = {}, keys = nil }
    function sys:setModDataKeys(k) self.keys = k end
    function sys:setObjectModDataKeys() end
    function sys:setObjectSyncKeys() end
    function sys:getModData() return self.md end
    GOS.live[name] = sys
    return sys
end }
-- 不註冊的讀檔：SGlobalObjectSystem 建構子＋load（SGlobalObjectSystem.java:240-272）。GOS.disk[name]＝{}：什麼都讀不到的檔（0 bytes、檔頭壞）
zombie = { globalObjects = { SGlobalObjectSystem = { new = function(name)
    local p = { md = {}, ver = -1 }
    function p:load()
        local disk = GOS.disk[name]
        if disk == nil then return end
        self.md = GOS.copy(disk)
        if not GOS.cut[name] and (next(disk) or GOS.validEmpty[name]) then self.ver = 253 end
    end
    function p:getModData() return self.md end
    function p:loadedWorldVersion() return self.ver end
    function p:getObjectCount() return GOS.objects[name] or 0 end
    return p
end } } }
function GOS.save()
    for name, sys in pairs(GOS.live) do
        local out = {}
        for _, k in ipairs(sys.keys or {}) do out[k] = GOS.copy(rawget(sys.md, k)) end
        GOS.disk[name] = out
    end
end
-- 情境 15 換下一種情況前用：上一場判 RECOVERY 會在 sentinel 留記號（只有換回備份才清），不清的話後面每條斷言都會因為記號而過
function GOS.clear(g)
    g.MinidoracatVehicleManagerSentinel.recovery = nil
end
function GOS.why(s) -- 這一場的 log 有沒有這個原因
    for _, l in ipairs(logLines) do if l:find(s, 1, true) then return true end end
    return false
end
GOS.console = {}
function GOS.capture(on) print = on and function(s) GOS.console[#GOS.console + 1] = tostring(s) end or function() end end
function GOS.said(s) -- 上次清空 GOS.console 之後，console 有沒有這段字
    return table.concat(GOS.console, "\n"):find(s, 1, true) ~= nil
end
-- 引擎：查存檔資料夾裡有沒有這個檔，只看檔在不在（42.23.0 LuaManager.java:5658；分片檔名 gos_<系統名>.bin）。
-- GOS.lie[系統名]＝這一次查詢改回的值：false（查不到）、
-- "nil"（查不了：被擋的呼叫回 nil，MethodCaller.java:34-50）、"str"（回了不是布林的東西）。
-- 主檔（boot 的 diskState）不在 GOS.disk：GOS.file 把它當成 { state = diskState } 的檔
function GOS.file(name)
    if name == "MinidoracatVehicleManagerOwnership" then return pendingDisk and { state = pendingDisk } end
    return GOS.disk[name]
end
function GOS.check(f)
    local name = f:match("^gos_(.+)%.bin$")
    local lie = GOS.lie[name]
    if lie == "nil" then return nil elseif lie == "str" then return "yes" elseif lie ~= nil then return lie end
    return GOS.file(name) ~= nil
end
-- "flat"：舊 Lua 根沒有檔，私有根就是 files；"split"：GOS.store 的私有根（disk）在前、舊根（files）在後
function GOS.mode(v)
    GOS.lie = {}
    getModStorage = function() return v == "split" and GOS.store or GOS.flat end
    checkSaveFileExists = GOS.check
end

function SGlobalObjectSystem:derive(name)
    local cls = setmetatable({ Type = name }, { __index = self })
    cls.__index = cls
    return cls
end

local gmd = {}
ModData = { getOrCreate = function(key) gmd[key] = gmd[key] or {}; return gmd[key] end,
    exists = function(key) return gmd[key] ~= nil end, get = function(key) return gmd[key] end,
    remove = function(key) gmd[key] = nil end }
local activeMods = {}
function getActivatedMods() return { contains = function(_, id) return activeMods[id] == true end } end
local files = {}
function getServerName() return "servertest" end
function getWorld() return { getWorld = function() return "world" end } end
function getFileWriter(path, _, append)
    local buf = append and files[path] or {}
    files[path] = buf
    return { write = function(_, s) buf[#buf + 1] = s end, close = function() end } end
function GOS.reader(buf)
    if buf == nil then return nil end
    local text, pos = table.concat(buf), 1
    return {
        readLine = function()
            if pos > #text then return nil end
            local stop = text:find("\n", pos, true) or #text + 1
            local line = text:sub(pos, stop - 1):gsub("\r$", "")
            pos = stop + 1
            return line
        end,
        skip = function(_, n) local k = math.min(n, #text - pos + 1); pos = pos + k; return k end,
        read = function() local c = text:byte(pos); pos = pos + 1; return c or -1 end,
        close = function() end }
end
function getFileReader(path) return GOS.reader(files[path]) end
function cacheFileExists(path) return files[path] ~= nil end
-- 兩根分離：讀新優先、只寫新，開啟覆寫立即截斷，不會幫 append 搬資料。
GOS.store = { disk = {} }
function GOS.store:reader(path)
    if self.locked == path then return nil end
    local r = GOS.reader(self.disk[path] or files[path])
    if r and self.again == path then -- 第一次讀得到，再開才出事：被鎖住，或讀到一半出錯（反射呼叫沒有回值）
        self.opens = self.opens + 1
        if self.opens > 1 then
            if not self.half then return nil end
            r[self.half] = function() end
        end
    end
    if r and self.interrupt == path then
        local nextLine, seen = r.readLine, false
        r.readLine = function() if seen then return end; seen = true; return nextLine() end
    end
    return r
end
function GOS.store:exists(path)
    if self.unknown == path then return nil end
    return self.disk[path] ~= nil or files[path] ~= nil
end
function GOS.store:writer(path, append)
    if self.fail == path then return nil end
    local buf = append and self.disk[path] or {}
    self.disk[path] = buf
    return { write = function(_, s)
        local cut = self.cut == path or (self.sealCut == path and append)
        buf[#buf + 1] = cut and s:sub(1, self.bytes) or s
    end,
        close = function() end }
end
function GOS.store:appender(path) return self:writer(path, true) end
-- drop＝PrintWriter 吞掉 I/O 錯誤：開得到、寫了等於沒寫
GOS.flat = { disk = files, exists = GOS.store.exists, appender = GOS.store.appender,
    reader = GOS.store.reader, writer = function(self, path, append)
        if self.drop == path then return { write = function() end, close = function() end } end
        return GOS.store.writer(self, path, append)
    end }
GOS.mode("flat")

SandboxVars = { MinidoracatVehicleManager = { ClaimsPerPlayer = 3, MaxMembersPerVehicle = 6,
    ClaimDistance = 2.5, AllowFactionShare = true, InactivityReleaseDays = 0,
    ReleaseFinalizeHours = 24, TombstoneRetentionDays = 14, NameMaxBytes = 32, ParkedGuard = 2, GuardSlotsPerPlayer = 1,
    RentKeepDays = 7 } }
local SB = SandboxVars.MinidoracatVehicleManager
-- SandboxOptions：set 只改 Java 端的值，toLua 才投影到 SandboxVars；saveServerLuaFile 回 SBOX.saveOk，成功才記下「檔案」內容
SBOX = { values = {}, saveOk = true, saves = 0, sets = 0, file = nil }
function getSandboxOptions()
    return { set = function(_, name, v) SBOX.sets = SBOX.sets + 1; SBOX.values[name] = v end,
        toLua = function()
            for name, v in pairs(SBOX.values) do
                local page, key = name:match("^(.-)%.(.+)$")
                SandboxVars[page][key] = v
            end
        end,
        saveServerLuaFile = function(_, server)
            SBOX.saves = SBOX.saves + 1
            if SBOX.saveOk then
                local page = SandboxVars.MinidoracatVehicleManager
                SBOX.file = { server = server, ClaimsPerPlayer = page.ClaimsPerPlayer, InactivityReleaseDays = page.InactivityReleaseDays,
                    ParkedGuard = page.ParkedGuard, GuardSlotsPerPlayer = page.GuardSlotsPerPlayer }
            end
            return SBOX.saveOk
        end }
end

local serverOpts = {}
function getServerOptions()
    return { getBoolean = function(_, k) return serverOpts[k] == true end,
        getOption = function(_, k) if serverOpts[k] ~= nil then return tostring(serverOpts[k]) end return nil end }
end
Capability = { ManipulateVehicle = "ManipulateVehicle" }
-- 和角色（p.admin，getRole 讀它）是兩份資料，p.otherSource 讓兩邊不一致。本 MOD 判斷管理員只看角色
function checkPermissions(p, cap) return p.otherSource == true or p.admin == true and cap == "ManipulateVehicle" end

-- 陣營
local factions = {}
local function newFaction(name, owner, members)
    local f = { name = name, owner = owner, members = members or {} }
    function f:getName() return self.name end
    function f:getOwner() return self.owner end
    function f:isMember(u) for _, m in ipairs(self.members) do if m == u then return true end end return false end
    function f:getPlayers() return javaList(self.members) end
    factions[#factions + 1] = f
    return f
end
Faction = { getFaction = function(name) for _, f in ipairs(factions) do if f.name == name then return f end end end,
    getFactions = function() return javaList(factions) end }

-- 玩家
local online, outbox = {}, {}
local function player(name, x, y, opts)
    local p = { _cls = "IsoPlayer", name = name, x = x or 0, y = y or 0, z = 0, num = 0, admin = opts and opts.admin,
        onlineId = #online * 4 }
    function p:isAnimal() return self.animal == true end
    function p:getUsername() return self.name end
    function p:getRole() return { hasCapability = function(_, cap) return self.admin == true and cap == "ManipulateVehicle" end } end
    function p:getX() return self.x end
    function p:getY() return self.y end
    function p:getZ() return self.z end
    function p:getPlayerNum() return self.num end
    function p:getOnlineID() return self.onlineId end
    function p:getVehicle() return self.vehicle end
    function p:getUseableVehicle() return self.useable end -- 身旁可用的車（IsoPlayer.java:4216-4249）
    function p:getPrimaryHandItem() return self.hand end
    function p:sendObjectChange(kind) self.objectChanges = (self.objectChanges or 0) + 1; self.lastChange = kind end
    function p:isDead() return self.dead == true end
    function p:getCurrentSquare() if self.noSquare or self.dead then return nil end return { x = self.x, y = self.y } end -- noSquare：剛登入、格子還沒載入；死亡時角色移出格子（IsoDeadBody.java:394-395）
    function p:isAsleep() return self.asleep == true end
    function p:getInventory() return { haveThisKeyId = function() return self.hasKey == true end } end
    p.md = {}
    function p:getModData() return self.md end
    outbox[name] = outbox[name] or {}
    online[#online + 1] = p
    return p
end
function getOnlinePlayers() return javaList(online) end
function getSpecificPlayer(i) return online[i + 1] end
function getPlayerByOnlineID(id) for _, q in ipairs(online) do if q.onlineId == id then return q end end end
function sendServerCommand(p, module, command, payload)
    outbox[p.name][#outbox[p.name] + 1] = { module = module, command = command, payload = payload }
end

-- 車輛
local world, vehicleList = {}, {}
local transmits = 0
local tx = {}
local function door()
    local d = { locked = true, open = false }
    function d:isLocked() return self.locked end
    function d:setLocked(b) self.locked = b end
    function d:isOpen() return self.open end
    function d:setOpen(b) self.open = b end
    return d
end
local function part(id)
    -- cond／dur／item／window：停車保全用（VehiclePart 的 condition、durability、原件、車窗）；預設 durability 0＝保全不碰
    local pt = { _cls = "VehiclePart", id = id, md = {}, cond = 100, dur = 0 }
    if id:find("Door", 1, true) then pt.door = door() end
    function pt:getId() return self.id end
    function pt:getVehicle() return self.vehicle end
    function pt:getDoor() return self.door end
    function pt:hasModData() return true end
    function pt:getModData() return self.md end
    function pt:getCondition() return self.cond end
    function pt:setCondition(c) self.cond = c end
    function pt:getInventoryItem() return self.item end
    -- 換件走 doInventoryItemStats：durability 重設成新件的值（VehiclePart.java）
    function pt:setInventoryItem(it) self.item = it; if it and it.dur then self.dur = it.dur end end
    function pt:getDurability() return self.dur end
    function pt:setDurability(d) if d > 0 then self.dur = d end end -- Java 不收 <= 0
    function pt:getWindow() return self.window end
    function pt:getTable() return nil end
    return pt
end
do -- InventoryItemFactory.CreateItem 的替身：每件新 id；dur＝裝上零件時 doInventoryItemStats 給的 durability
    local n = 90000
    function instanceItem(full, dur)
        n = n + 1
        local it = { id = n, full = full, cond = 100, dur = dur or 3 }
        function it:getID() return self.id end
        function it:getFullType() return self.full end
        function it:setCondition(c) self.cond = c end
        function it:getCondition() return self.cond end
        return it
    end
end
local function vehicle(id, sqlId, keyId, script, x, y, partIds)
    -- ext／com：車身矩形（腳本 extents 的 x、z 與 centerOfMassOffset）；預設大小 0＝距離量到原點
    local v = { id = id, sqlId = sqlId, keyId = keyId, script = script or "Base.CarNormal", x = x or 0, y = y or 0, z = 0,
        parts = {}, order = {}, removed = false, ext = { x = 0, z = 0 }, com = { x = 0, z = 0 } }
    for _, pid in ipairs(partIds or { "Engine", "Battery", "DoorFrontLeft" }) do
        local pt = part(pid); pt.vehicle = v; v.parts[pid] = pt; v.order[#v.order + 1] = pt
    end
    v.seats, v.maxPass = {}, 4
    -- 車下的格子：碎玻璃（IsoBrokenGlass）與移除紀錄
    v.square = { removed = {} }
    function v.square:getBrokenGlass() return self.glass end
    function v.square:transmitRemoveItemFromSquare(o) self.removed[#self.removed + 1] = o; if self.glass == o then self.glass = nil end end
    function v:getSquare() return self.square end
    function v:getMaxPassengers() return self.maxPass end
    function v:getCharacter(seat) return self.seats[seat] end
    function v:hasPassenger() for s = 0, self.maxPass - 1 do if self.seats[s] then return true end end return false end
    local function count(kind) tx[kind] = (tx[kind] or 0) + 1 end
    function v:transmitPartItem() count("item") end
    function v:transmitPartCondition() count("condition") end
    function v:transmitPartDoor() count("door") end
    function v:transmitPartWindow() count("window") end
    function v:tryStartEngine(...) return VEHICLE_METHODS.tryStartEngine(self, ...) end -- 經 Java 方法表（動作防護在那裡包）
    function v:getDriver() return self.seats[0] end
    function v:isEngineStarted() return self.starting == true end
    function v:setPreviouslyEntered(b) self.previouslyEntered = b end
    function v:getSeat(chr) for i, c in pairs(self.seats) do if c == chr then return i end end return -1 end
    function v:getPassengerDoor(seat) return self.seatDoors and self.seatDoors[seat] or nil end
    -- 同 BaseVehicle.isTrunkLocked／setTrunkLocked（:9573-9594）：TrunkDoor，沒有就 DoorRear
    local function trunk(self) local p = self.parts.TrunkDoor or self.parts.DoorRear; return p and p.door end
    function v:isTrunkLocked() local d = trunk(self); return d ~= nil and d.locked == true end
    function v:setTrunkLocked(b) local d = trunk(self); if d then d.locked = b end end
    function v:isDriver(chr) return self.seats[0] == chr end
    function v:exit(chr) for i, c in pairs(self.seats) do if c == chr then self.seats[i] = nil end end chr.vehicle = nil end
    function v:getVehicleTowing() return self.towing end
    function v:breakConstraint() -- 同 Java：兩端的拖掛都解開（BaseVehicle.breakConstraint）
        self.broken = (self.broken or 0) + 1
        if self.towing then self.towing.towedBy = nil; self.towing = nil end
        if self.towedBy then self.towedBy.towing = nil; self.towedBy = nil end
    end
    function v:getId() return self.id end
    function v:getSqlId() return self.sqlId end
    function v:getKeyId() return self.keyId end
    function v:getScriptName() return self.script end
    function v:getScript() if not self.noScript then return self.script end end
    function v:getX() return self.x end
    function v:getY() return self.y end
    function v:getZ() return self.z end
    -- 車的樓層（movingSq，只在 postupdate 寫）：floor 沒設就跟 z；noSquare＝沒有 movingSq（剛載入還沒 postupdate、移出世界）。
    -- z 可設成物理高度（公尺），模擬伺服器收到物理封包後、下一次 update 前的 getZ()（VehiclePhysicsPacket.java:147-160）。
    -- loading＝區塊剛載入：current 是 0 樓那格（VehiclesDB2.java:503-511），讀 current 的寫法會錯
    function v:getMovingSquare()
        if self.noSquare then return nil end
        local f = self.floor or math.floor(self.z)
        return { getZ = function() return f end }
    end
    function v:getCurrentSquare()
        if self.loading then return { getZ = function() return 0 end } end
        return self:getMovingSquare()
    end
    function v:getPartById(pid) return self.parts[pid] end
    function v:getPartCount() return #self.order end
    function v:getPartByIndex(i) return self.order[i + 1] end
    function v:transmitPartModData() transmits = transmits + 1; count("moddata") end
    function v:isRemovedFromWorld() return self.removed end
    function v:getVehicleTowedBy() return self.towedBy end
    function v:hasModData() return self.bodyMd ~= nil end
    function v:getModData() self.bodyMd = self.bodyMd or {}; return self.bodyMd end
    function v:transmitModData() count("body") end
    -- 引擎 getClosestPointOnExtents：點到車身矩形四條邊的最近距離平方（BaseVehicle.java:5005-5031，點在車身內也是到最近的邊）。
    -- 假車不轉向：車身 x＝世界 x、車身 z＝世界 y（都相對車的位置）
    function v:getClosestPointOnExtents(wx, wy, out)
        if not self:getScript() then out.wx, out.wy = wx, wy; return 0 end
        local lx, lz = wx - self.x, wy - self.y
        local x0, x1 = self.com.x - self.ext.x / 2, self.com.x + self.ext.x / 2
        local z0, z1 = self.com.z - self.ext.z / 2, self.com.z + self.ext.z / 2
        local cx, cz = math.max(x0, math.min(lx, x1)), math.max(z0, math.min(lz, z1))
        if lx >= x0 and lx <= x1 and lz >= z0 and lz <= z1 then
            local d = math.min(lx - x0, x1 - lx, lz - z0, z1 - lz)
            if d == lz - z0 then cz = z0
            elseif d == x1 - lx then cx = x1
            elseif d == z1 - lz then cz = z1
            else cx = x0 end
        end
        out.wx, out.wy = self.x + cx, self.y + cz
        return (lx - cx) ^ 2 + (lz - cz) ^ 2
    end
    -- 經 Java 方法表呼叫（伺服器包 permanentlyRemove 的方法表，見 VEHICLE_METHODS）
    function v:permanentlyRemove() return VEHICLE_METHODS.permanentlyRemove(self) end
    world[id] = v
    vehicleList[#vehicleList + 1] = v
    return v
end
function getVehicleById(id) return world[id] end
Vector2f = { new = function() return { x = function(t) return t.wx end, y = function(t) return t.wy end } end }
do
    local cell = {}
    function cell:getVehicles() return javaList(vehicleList) end
    function cell:getGridSquare(x, y, z)
        if self.missing and self.missing(x, y, z) then return nil end
        return { x = x, y = y, z = z,
            isBlockedTo = function(a, b) return self.blocked and self.blocked(a, b) end,
            isHoppableTo = function(a, b) return self.hop and self.hop(a, b) end,
            isWindowTo = function(a, b) return self.window and self.window(a, b) end }
    end
    function getCell() return cell end
    SafeHouse = {
        isSafehouseAllowTrepass = function(sq, p) return not cell.forbidden or not cell.forbidden(sq, p) end,
        isSafehouseAllowInteract = function(sq, p) return not cell.noInteract or not cell.noInteract(sq, p) end,
    }
end

-- 原版 timed action 與 UI（server 包 ISRemoveBurntVehicle，client 包選單）
-- BaseVehicle 的 Java 方法表（__classmetatables[BaseVehicle.class].__index）：OwnershipSystem 載入時包 permanentlyRemove，
-- ActionGuards 的 G.install 包 tryStartEngine（starts＝原版發動被呼叫幾次）
VEHICLE_METHODS = { permanentlyRemove = function(v) v.removed = true end,
    tryStartEngine = function(v, haveKey) v.started, v.starts = haveKey, (v.starts or 0) + 1 end }
BaseVehicle, __classmetatables = { class = "BaseVehicleClass" }, { BaseVehicleClass = { __index = VEHICLE_METHODS } }
ISRemoveBurntVehicle = { complete = function(self) self.vehicle:permanentlyRemove(); return true end }
ISBaseTimedAction = { derive = function(self, name) local c = setmetatable({ Type = name }, { __index = self }); c.__index = c; return c end,
    new = function(cls, chr) return setmetatable({ character = chr }, cls) end, perform = function() end,
    create = function(self) self.action = LuaTimedActionNew.new(self, self.character) end, interruptWaitToStart = function() end, stop = function() end,
    begin = function(self) self:create(); self.character:StartAction(self.action) end }
ISVehicleMenu = { FillMenuOutsideVehicle = function() end }
HaloTextHelper = { addBadText = function() end, addGoodText = function() end }
local clientSent = {}
function sendClientCommand(p, module, command, args) clientSent[#clientSent + 1] = { command = command, args = args } end

-- 原版 vehicle timed action 的假類別：每個 lifecycle 只記呼叫次數（complete 回 true）
local vanillaCalls = {}
local function vclass(name, stages, impl)
    local c = { Type = name }
    for _, st in ipairs(stages) do
        c[st] = function(self)
            vanillaCalls[name .. "." .. st] = (vanillaCalls[name .. "." .. st] or 0) + 1
            if impl and impl[st] then return impl[st](self) end
            if st == "complete" then return true end
        end
    end
    _G[name] = c
end
for _, n in ipairs({ "ISInstallVehiclePart", "ISUninstallVehiclePart", "ISFixVehiclePartAction", "ISRepairEngine", "ISRepairLightbar",
    "ISTakeEngineParts", "ISHotwireVehicle", "ISShutOffVehicleEngine", "ISLockDoors", "ISLockVehicleDoor",
    "ISOpenVehicleDoor", "ISCloseVehicleDoor", "ISOpenCloseVehicleWindow", "ISAddAnimalInTrailer", "ISRemoveAnimalFromTrailer" }) do
    vclass(n, { "update", "complete" })
end
ISHotwireVehicle.isValid = function() return true end -- 客戶端的配鑰匙檢查包的是 isValid
for _, n in ipairs({ "ISAddGasolineToVehicle", "ISTakeGasolineFromVehicle" }) do vclass(n, { "serverStart", "update", "complete", "serverStop" }) end
for _, n in ipairs({ "ISRefuelFromGasPump", "ISDeflateTire", "ISInflateTire" }) do vclass(n, { "update", "complete", "serverStop" }) end
vclass("ISSmashWindow", { "serverStart", "update", "complete" })
vclass("ISSmashVehicleWindow", { "complete" })
vclass("ISStartVehicleEngine", { "update", "complete" }, { complete = function(a) a.character:getVehicle():tryStartEngine(false); return true end })
-- start 照原版單機分支（ISUnlockVehicleDoor.lua:26-35）：canUnlockDoor（有鑰匙或坐在這台車上）才解；還鎖著就 forceStop，否則 forceComplete
vclass("ISUnlockVehicleDoor", { "start", "update", "complete" }, { start = function(a)
    if isServer() then return end
    local d = a.part.door
    if d.locked and (a.character.hasKey or a.character.vehicle == a.vehicle) then d.locked = false end
    if d.locked then a:forceStop() else a.forceValid = true end
end })
IsoObjectChange = { EXIT_VEHICLE = "EXIT_VEHICLE" }
function instanceof(o, cls) return type(o) == "table" and o._cls == cls end

local STUB = { ["Map/SGlobalObjectSystem"] = true }
local loaded = {}
function require(name)
    if loaded[name] or STUB[name] or name:find("/", 1, true) then return true end
    loaded[name] = true
    for _, dir in ipairs({ "shared", "server", "client" }) do
        local chunk = loadfile(MEDIA .. "/" .. dir .. "/" .. name .. ".lua")
        if chunk then chunk() return true end
    end
    error("require 找不到: " .. name)
end
require("MinidoracatVehicleManager_API")
require("MinidoracatVehicleManager_OwnershipSystem")
require("MinidoracatVehicleManager_Server")
require("MinidoracatVehicleManager_ActionGuards")
require("MinidoracatVehicleManager_Tracking")
require("MinidoracatVehicleManager_Migration")
require("MinidoracatVehicleManager_Export")
require("MinidoracatVehicleManager_Notices")
-- 整輪送出過的通知鍵：最後檢查紀錄分頁的類別對照有沒有漏（F.NOTICE_KIND）
HARNESS_NOTICE_KEYS = {}
do
    local add = MinidoracatVehicleManager.Notices.add
    MinidoracatVehicleManager.Notices.add = function(owner, payload, live)
        if payload and payload.key then HARNESS_NOTICE_KEYS[payload.key] = true end
        return add(owner, payload, live)
    end
end
require("MinidoracatVehicleManager_Economy")
require("MinidoracatVehicleManager_PaidSlots")
require("MinidoracatVehicleManager_ClaimTags")
require("MinidoracatVehicleManager_RentLock")
require("MinidoracatVehicleManager_ParkedGuard")
require("MinidoracatVehicleManager_CommandGate") -- shared：真遊戲排在所有 server 檔之前；本 harness 的第三方假處理器在情境內才註冊
BaseVehicle, __classmetatables = nil, nil
local MVM = MinidoracatVehicleManager
local O, S = MVM.Own, MVM.Srv
local G = MVM.Guards
local Ledger = SGlobalObjectSystem.registered

-- ===== 測試工具 =====
local failures, passes = 0, 0
local function check(ok, label)
    if ok then passes = passes + 1; out("  PASS  " .. label)
    else failures = failures + 1; out("  FAIL  " .. label) end
end

-- 新世界；diskState＝上次存檔的主系統 state（模擬重啟），keepGmd＝保留 GlobalModData，keepGos＝保留分片存檔
local function boot(diskState, keepGmd, keepGos)
    if not keepGmd then gmd = {} end
    if not keepGos then GOS.disk = {} end
    GOS.live = {}
    online, outbox, world, vehicleList, factions, logLines = {}, {}, {}, {}, {}, {}
    serverOpts, transmits = { Mods = "" }, 0
    for k in pairs(O.R.denyAgg) do O.R.denyAgg[k] = nil end
    O.R.factionRefs, O.R.suspectKeys, O.R.lastMaintMs, O.R.lastScanMs, O.R.overrides = {}, {}, 0, 0, {}
    S.R.acks, S.R.rate, S.R.attempts, S.R.streams, S.R.unverified, S.R.recheck = {}, {}, {}, {}, {}, {}
    S.R.pub, S.R.sandboxSeen = nil, nil
    O.R.loginNames = {}
    G.R.resync, G.R.intents, G.R.due, G.R.seen, G.R.rvAt, G.R.lastRun, G.R.lastPrune = {}, {}, {}, {}, {}, 0, 0
    MVM.Tracking.last, MVM.Tracking.seat, MVM.Tracking.who, MVM.Tracking.seen, MVM.Tracking.lastRun = {}, {}, {}, {}, 0
    for k in pairs(MVM.Parked.R) do
        local v = MVM.Parked.R[k]
        if type(v) == "table" then MVM.Parked.R[k] = {} elseif type(v) == "number" then MVM.Parked.R[k] = 0 end
    end
    MVM.Parked.R.memo, MVM.RentLock.watch, MVM.RentLock.lastMs, MVM.Econ.guardFresh = nil, {}, 0, {}
    for k in pairs(tx) do tx[k] = nil end
    for k in pairs(vanillaCalls) do vanillaCalls[k] = nil end
    Ledger.instance = nil
    pendingDisk = diskState
    Ledger.instance = Ledger:new()
    return Ledger.instance
end

local function deepcopy(t)
    if type(t) ~= "table" then return t end
    local c = {}
    for k, v in pairs(t) do c[k] = deepcopy(v) end
    return c
end

-- 舊版單檔格式的存檔快照（大表都在主 state 內）：boot 時走「舊檔搬進分片」路徑
function GOS.snapshot()
    local flat = GOS.copy(O.R.meta)
    flat.sizes = nil -- 舊的單檔格式沒有每片筆數（大表都在主檔裡）
    for _, m in ipairs(O.SHARDED_MAPS) do flat[m] = GOS.copy(O.state()[m]) end
    return flat
end

local function lastOf(p, command)
    local box = outbox[p.name]
    for i = #box, 1, -1 do if box[i].command == command then return box[i].payload end end
    return nil
end

local function cmd(p, command, args, requestId)
    nowMs = nowMs + 300
    args = args or {}
    if args.protocol == nil then args.protocol = MVM.PROTOCOL end
    if requestId ~= false and args.requestId == nil then args.requestId = requestId or getRandomUUID() end
    local before = #outbox[p.name]
    fire("OnClientCommand", MVM.MODULE, command, p, args)
    for i = #outbox[p.name], before + 1, -1 do
        if outbox[p.name][i].command == "mutationAck" then return outbox[p.name][i].payload end
    end
    return nil
end

local function claim(p, v)
    local a = cmd(p, "prepareClaim", { vehicleId = v.id })
    if not (a and a.ok) then return a end
    return cmd(p, "claim", { claimAttemptId = a.claimAttemptId })
end

local function records()
    local n = 0
    for _ in pairs(O.state().recordsByOid) do n = n + 1 end
    return n
end

local function rec(oid) return O.state().recordsByOid[oid] end
local function witness(v, pid) return rawget(v.parts[pid or "Engine"].md, "MinidoracatVehicleManager") end

-- ===== 情境 =====
out("情境 1：prepare／commit claim 與 GOS 只存 state")
boot()
local A = player("alice", 0, 0)
local car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local ack = claim(A, car)
check(ack and ack.ok and rec(ack.oid).ownerUser == "alice", "claim 成功，owner＝server username")
check(sysKeys and #sysKeys == 1 and sysKeys[1] == "state", "GOS 只白名單 state")
check(Ledger.instance:getInitialStateForClient() == nil, "client initial state 為 nil")
check(witness(car).oid == ack.oid and witness(car).owner == "alice", "見證寫在 Engine 零件 modData，帶車主帳號（右鍵顯示用）")
check(rawget(car, "MinidoracatVehicleManager") == nil, "不寫車身 modData")
local r1 = rec(ack.oid)
check(r1.sqlIdHint == 101 and r1.keyIdHint == 5001 and r1.vehicleScript == "Base.CarNormal", "record 記三個 native 欄位")
check(logLines[#logLines]:find("\tCLAIM\t", 1, true) ~= nil, "寫 CLAIM audit")

out("情境 2：prepared target 被移除／runtime id 重用／身分改變")
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local a = cmd(A, "prepareClaim", { vehicleId = 1 })
local impostor = vehicle(1, 102, 5002, "Base.CarNormal", 1, 1) -- 同 runtime id 被另一台車取代
check(cmd(A, "claim", { claimAttemptId = a.claimAttemptId }).reason == "ATTEMPT_STALE_VEHICLE", "runtime id 重用 → 拒絕")
check(records() == 0 and witness(impostor) == nil, "被重用的車沒有被綁")
world[1] = car
a = cmd(A, "prepareClaim", { vehicleId = 1 })
car.keyId = 9999
check(cmd(A, "claim", { claimAttemptId = a.claimAttemptId }).reason == "ATTEMPT_IDENTITY_CHANGED", "native 欄位改變 → 拒絕")
car.keyId = 5001
a = cmd(A, "prepareClaim", { vehicleId = 1 })
nowMs = nowMs + 31000
check(cmd(A, "claim", { claimAttemptId = a.claimAttemptId }).reason == "ATTEMPT_EXPIRED", "attempt 過期 → 拒絕")
local B = player("bob", 0, 0)
a = cmd(A, "prepareClaim", { vehicleId = 1 })
check(cmd(B, "claim", { claimAttemptId = a.claimAttemptId }).reason == "ATTEMPT_UNKNOWN", "別人的 attempt 不能用")
check(records() == 0, "以上全部 0 mutation")

out("情境 3：遠距／不存在／超 quota／不可綁定")
boot()
A = player("alice", 0, 0)
local far = vehicle(1, 101, 5001, "Base.CarNormal", 10, 10)
check(cmd(A, "prepareClaim", { vehicleId = 1 }).reason == "TOO_FAR", "超距 → TOO_FAR")
check(cmd(A, "prepareClaim", { vehicleId = 77 }).reason == "NO_SUCH_VEHICLE", "不存在 → NO_SUCH_VEHICLE")
local burnt = vehicle(2, 102, 5002, "Base.CarNormalBurnt", 1, 1, {})
check(cmd(A, "prepareClaim", { vehicleId = 2 }).reason == "NOT_CLAIMABLE", "零零件燒毀車 → NOT_CLAIMABLE")
local towed = vehicle(3, 103, 5003, "Base.CarNormal", 1, 1)
towed.towedBy = far
check(cmd(A, "prepareClaim", { vehicleId = 3 }).reason == "NOT_CLAIMABLE_TOWED", "被拖中 → 拒絕")
SB.ClaimsPerPlayer = 1
local c1 = vehicle(4, 104, 5004, "Base.CarNormal", 1, 1)
local c2 = vehicle(5, 105, 5005, "Base.CarNormal", 1, 1)
check(claim(A, c1).ok, "quota 內可綁")
check(cmd(A, "prepareClaim", { vehicleId = 5 }).reason == "QUOTA_EXCEEDED", "超 quota → QUOTA_EXCEEDED")
check(records() == 1 and witness(c2) == nil, "超 quota 0 mutation")
SB.ClaimsPerPlayer = 3
check(claim(player("bob", 1, 1), c1).reason == "ALREADY_CLAIMED", "已綁定 → ALREADY_CLAIMED（不透露 owner）")

;(function()
out("情境 3b：新綁定兩段都要能直接接觸車身")
boot()
local p, v, cell = player("walker", 0.75, 0.5), vehicle(1, 101, 5001, "Base.CarNormal", 3.75, 0.5), getCell()
v.ext = { x = 1, z = 2 }
local function prepare() return cmd(p, "prepareClaim", { vehicleId = v.id }) end
local function interrupted(change, reason, label)
    local attempt = prepare()
    change()
    local ack = cmd(p, "claim", { claimAttemptId = attempt.claimAttemptId })
    check(attempt.ok and not ack.ok and ack.reason == reason and records() == 0 and not witness(v), label)
    check(prepare().reason == reason, label .. "：準備階段也拒絕")
end
local function edge(a, b) return a.x == 1 and b.x == 2 end
interrupted(function() cell.blocked = edge end, "CLAIM_BLOCKED", "動作中關門")
cell.blocked = nil
interrupted(function() cell.forbidden = function(s, who) return who == p and s.x == 1 end end, "CLAIM_BLOCKED", "途中一格禁入，接觸格不在屋內")
cell.forbidden = nil
interrupted(function() cell.missing = function(x) return x == 2 end end, "CLAIM_LOADING", "中途格未載入")
cell.missing = nil
interrupted(function() v.noScript = true end, "CLAIM_LOADING", "車輛腳本未載入時不能把玩家位置當車身")
v.noScript = nil
interrupted(function() p.vehicle = v end, "CLAIM_BLOCKED", "中途上車")
p.vehicle = nil
interrupted(function() v.floor = 1 end, "TOO_FAR", "車移到另一層")
v.floor = nil
interrupted(function() p.x = 0.74 end, "TOO_FAR", "走出綁定距離")
p.x = 0.75
cell.hop = edge
check(prepare().reason == "CLAIM_BLOCKED", "能翻越的圍欄")
cell.hop, cell.window = nil, edge
check(prepare().reason == "CLAIM_BLOCKED", "窗框仍阻隔")
cell.window = nil
cell.noInteract = function(s, who) return who == p and s.x == 3 end
check(prepare().reason == "CLAIM_BLOCKED", "可通行但不可互動的車身接觸格")
cell.noInteract = nil
cell.forbidden = function(s) return s.x == 0 end
check(prepare().reason == "CLAIM_BLOCKED", "起點也不能是禁入格")
cell.forbidden = nil
v.x, v.y, p.x = 1.5, 0.5, 2.4
cell.blocked = function(a, b) return a.x == 2 and b.x == 1 end
check(prepare().reason == "CLAIM_BLOCKED", "由東往西要查貼格線的圍欄")
p.x = 0.6
cell.blocked = function(a, b) return a.x == 0 and b.x == 1 end
check(prepare().reason == "CLAIM_BLOCKED", "由西往東也要查貼格線的圍欄")
cell.blocked = nil
check(prepare().ok, "貼格線但沒有阻隔仍可綁定")
p.x, p.y = 1.5, 1.9
v.y = 0
cell.noInteract = function(s) return s.y == 0 end
check(prepare().reason == "CLAIM_BLOCKED", "由南往北貼格線的接觸格取車身側")
p.y, v.y = 0.6, 2
cell.noInteract = function(s) return s.y == 1 end
check(prepare().reason == "CLAIM_BLOCKED", "由北往南貼格線的接觸格也取車身側")
cell.noInteract = nil
p.x, p.y, v.x, v.y = 1.5, 1.5, 0.25, 0.25
v.ext = { x = 0.5, z = 0.5 }
cell.blocked = function(a, b) return a.x == 1 and a.y == 0 and b.x == 0 and b.y == 0 end
check(prepare().reason == "CLAIM_BLOCKED", "穿過格角，第二側進入接觸格的邊有牆")
cell.blocked = nil
cell.forbidden = function(s) return s.x == 0 and s.y == 1 end
check(prepare().reason == "CLAIM_BLOCKED", "正穿格角的另一側禁入")
p.x = 1.75
local bound = claim(p, v)
check(bound.ok, "斜線沒碰到旁邊的禁入格，可以從門口綁定")
cell.forbidden, cell.blocked = nil, function() return true end
check(cmd(p, "unclaim", { vehicleId = v.id, expectedOid = bound.oid, expectedEpoch = rec(bound.oid).epoch }).ok,
    "解除綁定保留原距離規則")
cell.blocked = nil
end)()

out("情境 4／5：requestId 與冪等")
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
a = cmd(A, "prepareClaim", { vehicleId = 1 })
local first = cmd(A, "claim", { claimAttemptId = a.claimAttemptId }, "req-same-0001")
local again = cmd(A, "claim", { claimAttemptId = a.claimAttemptId }, "req-same-0001")
check(first.ok and again.ok and again.duplicate and again.oid == first.oid, "相同 requestId 回原 ACK")
check(records() == 1, "只 mutation 一次")
check(cmd(A, "claim", { claimAttemptId = a.claimAttemptId }, "req-other-0002").reason == "ATTEMPT_UNKNOWN", "不同 requestId 由語意冪等擋下")
check(cmd(A, "reportLost", { expectedOid = first.oid }, false).reason == "BAD_REQUEST_ID", "缺 requestId → 拒絕")
check(cmd(A, "reportLost", { expectedOid = first.oid }, string.rep("x", 65)).reason == "BAD_REQUEST_ID", "過長 requestId → 拒絕")
check(rec(first.oid).recordState == "ACTIVE", "被拒的請求沒有改狀態")

out("情境 6：偽造欄位與協定")
local forged = cmd(A, "rename", { expectedOid = first.oid, expectedEpoch = rec(first.oid).epoch, name = "x", ownerUser = "mallory" })
check(forged.reason == "BAD_ARGS" and rec(first.oid).ownerUser == "alice" and rec(first.oid).customName == "", "夾帶 ownerUser → BAD_ARGS、ledger 不變")
local nanAck = cmd(A, "prepareClaim", { vehicleId = 0 / 0 })
check(nanAck.reason == "BAD_ARGS", "NaN vehicleId → BAD_ARGS")
local pm = cmd(A, "reportLost", { expectedOid = first.oid, protocol = 99 })
check(pm.reason == "PROTOCOL_MISMATCH" and pm.serverProtocol == MVM.PROTOCOL, "協定不符 → PROTOCOL_MISMATCH＋serverProtocol")
check(cmd(A, "dropTable", {}).reason == "UNKNOWN_COMMAND" and records() == 1, "未知命令 → UNKNOWN_COMMAND、不改")

out("情境 7：sqlId 回收（keyId 不同）→ ORPHANED、新車 unclaimed、quota 釋放")
local disk = GOS.snapshot()
local gmdSaved = deepcopy(gmd)
boot(disk, true)
gmd = gmdSaved
A = player("alice", 0, 0)
local newcar = vehicle(9, 101, 7777, "Base.CarNormal", 1, 1)
local verdict = O.lookup(newcar)
check(verdict == "UNCLAIMED_ORPHANED_OLD" and rec(first.oid).recordState == "ORPHANED", "舊 record → ORPHANED")
check(O.quotaUsed("alice") == 0, "quota 立即釋放")
check(claim(player("bob", 1, 1), newcar).ok, "新車任何人可綁")

out("情境 8：見證 wipe／clone／orphan")
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
rawset(car.parts.Engine.md, "MinidoracatVehicleManager", nil)
B = player("bob", 1, 1)
check(O.canUse(B, car, "DRIVE") == false, "見證被清後非 owner 仍被拒")
check(rec(ack.oid).recordState == "WITNESS_STALE", "record → WITNESS_STALE")
check(cmd(B, "reissueWitness", { vehicleId = 1, expectedOid = ack.oid }).reason == "NOT_OWNER", "非 owner 不能重新核發")
local oldEpoch = rec(ack.oid).epoch
check(cmd(A, "reissueWitness", { vehicleId = 1, expectedOid = ack.oid }).ok and rec(ack.oid).recordState == "ACTIVE"
    and rec(ack.oid).epoch ~= oldEpoch and witness(car).epoch == rec(ack.oid).epoch, "owner 自助重新核發：新 epoch、ACTIVE")
-- 車身 modData 被覆寫不影響授權（在 clone 之前測：clone 會依規則 5 把這筆變 ORPHANED）
car.bodyMd = { MinidoracatVehicleManager = { oid = "x" } }
check(O.canUse(A, car, "DRIVE") == true and O.canUse(B, car, "DRIVE") == false, "授權不讀車身 modData")
do -- 見證的車主名只給右鍵顯示：舊見證沒有這欄 → 觀測時補寫（epoch、狀態不變）；被改成別人不影響授權，下次觀測改回
    local ep = witness(car).epoch
    rawset(car.parts.Engine.md, "MinidoracatVehicleManager", { oid = ack.oid, epoch = ep })
    O.observeVehicle(car)
    check(witness(car).owner == "alice" and witness(car).epoch == ep and rec(ack.oid).recordState == "ACTIVE",
        "舊見證沒有車主名：觀測時補寫，epoch 與狀態不變")
    witness(car).owner = "bob"
    local forgedB, forgedA = O.canUse(B, car, "DRIVE"), O.canUse(A, car, "DRIVE")
    O.observeVehicle(car)
    check(forgedB == false and forgedA == true and witness(car).owner == "alice", "見證的車主名被改成別人：授權不讀它，下次觀測改回")
end
-- clone：同 sqlId 但 keyId 不同的車帶著這筆見證 → quarantine
local clone = vehicle(2, 101, 6666, "Base.CarNormal", 1, 1)
rawset(clone.parts.Engine.md, "MinidoracatVehicleManager", { oid = ack.oid, epoch = rec(ack.oid).epoch })
local v2, qrec = O.lookup(clone)
check(v2 == "QUARANTINED" and qrec.recordState == "QUARANTINED" and qrec.ownerUser == nil, "clone 見證 → 新車 QUARANTINED")
check(O.canUse(B, clone, "DRIVE") == false and O.canUse(A, clone, "DRIVE") == false, "quarantine 對所有人（含原 owner）fail closed")
check(claim(B, clone).reason == "ALREADY_CLAIMED", "攻擊者也不能綁 quarantine 車")
-- orphan：無 record 的見證被剝除，車可正常綁
local stray = vehicle(3, 303, 3003, "Base.CarNormal", 1, 1)
rawset(stray.parts.Engine.md, "MinidoracatVehicleManager", { oid = "uuid-fake0001", epoch = "uuid-fake0002" })
local tx0 = transmits
check(O.lookup(stray) == "UNCLAIMED_WITNESS_STRIPPED" and witness(stray) == nil and transmits == tx0 + 1, "orphan 見證被剝除並 transmit")
check(claim(B, stray).ok, "剝除後可正常 claim（無不可綁 DoS）")
check(rec(ack.oid).recordState == "ORPHANED", "clone 情境中原紀錄依規則 5 轉 ORPHANED")

do
    local st = O.state()
    st.recoveryOrphans, st.lossAcceptedRevision = {}, st.ledgerRevision
    local a = vehicle(4, 304, 3004, "Base.CarNormal", 1, 1)
    local b = vehicle(5, 305, 3005, "Base.CarNormal", 1, 1)
    for _, v in ipairs({a, b}) do
        rawset(v.parts.Engine.md, "MinidoracatVehicleManager", { oid = "lost", epoch = "gen1", owner = "bob" })
    end
    local rev = st.ledgerRevision
    O.observeVehicle(a)
    check(O.lookup(a) == "QUARANTINED" and witness(a) and not O.canUse(B, a, "DRIVE")
        and claim(B, a).reason == "ALREADY_CLAIMED" and st.ledgerRevision == rev + 1,
        "接受損失後只有車上見證：隔離只記一次，不信車主、不准認領")
    local packed = { script = "Base.CarNormal", keyId = 3004, parts = { Engine = a.parts.Engine.md } }
    local sale, why = O.canTransferStored(B, packed)
    local transfer, reason = O.transferStored(packed, B)
    check(not sale and why == "QUARANTINED" and not transfer and reason == "QUARANTINED" and witness(a),
        "收納車的待查見證不能當成無主車換手")
    local id = next(st.recoveryOrphans)
    GOS.save()
    boot(GOS.copy(O.R.meta), true, true)
    world[a.id], world[b.id] = a, b
    vehicleList = { a, b }
    check(O.state().recoveryOrphans[id] == true and O.lookup(a) == "QUARANTINED",
        "已遇到的孤兒在重開後仍待主機處理")
    O.state().recoveryOrphans[id] = "release"
    local previous = O.R.status
    O.R.status = "RECOVERY_REQUIRED"
    local lockedRev = O.state().ledgerRevision
    check(not O.canUse(B, a, "DRIVE") and not O.canUse(B, b, "DRIVE") and witness(a) and witness(b)
        and O.state().ledgerRevision == lockedRev and O.state().recoveryOrphans[id] == "release",
        "再次鎖定時只拒絕，不新增孤兒、不消耗待執行的釋出")
    O.R.status = previous
    check(O.lookup(b) == "QUARANTINED" and witness(b) and not O.canUse(B, b, "DRIVE"),
        "同見證、不同車不能套用另一台的釋出")
    check(O.lookup(a) == "UNCLAIMED_WITNESS_STRIPPED" and not witness(a) and not O.state().recoveryOrphans[id]
        and claim(player("alice", 0, 0), a).ok, "逐車釋出只生效一次，確認後才能認領")
    local owned = rec(witness(a).oid)
    local old = deepcopy(witness(a))
    O.setState(owned, "RELEASED", "TEST")
    O.removeRecord(owned)
    rawset(a.parts.Engine.md, "MinidoracatVehicleManager", old)
    check(O.lookup(a) == "UNCLAIMED_WITNESS_STRIPPED" and not witness(a),
        "本代合法解除後就算載回舊見證，也不會再被隔離")
    local prev = rec(witness(stray).oid)
    local prior = deepcopy(witness(stray))
    O.setState(prev, "RELEASED", "TEST")
    O.removeRecord(prev)
    rawset(stray.parts.Engine.md, "MinidoracatVehicleManager", prior)
    check(O.lookup(stray) == "UNCLAIMED_WITNESS_STRIPPED" and not witness(stray),
        "前代倖存紀錄合法解除後，舊見證不是事故孤兒")
end

out("情境 9／14：同 sqlId 兩筆可授權 → quarantine；索引重建一致")
boot()
ack = claim(player("alice", 0, 0), vehicle(1, 101, 5001, "Base.CarNormal", 1, 1))
disk = GOS.snapshot()
local dup = deepcopy(rec(ack.oid)); dup.oid = "uuid-dup00001"; dup.ownerUser = "mallory"
disk.recordsByOid[dup.oid] = dup
do
    local lockedDisk = deepcopy(disk)
    lockedDisk.recovery = "LEDGER_RECORDS_MISSING"
    local healthyGmd = deepcopy(gmd)
    boot(lockedDisk, true)
    check(not O.ready() and rec(ack.oid).recordState == "ACTIVE" and rec(dup.oid).recordState == "ACTIVE",
        "鎖定時重建索引不能把兩筆重號都改成隔離")
    gmd = healthyGmd
end
boot(disk, true)
O.ready()
check(rec(ack.oid).recordState == "QUARANTINED" and rec(dup.oid).recordState == "QUARANTINED", "重複 sqlId 兩筆都 quarantine")
local before = 0
for _ in pairs(O.R.bySqlId) do before = before + 1 end
O.rebuildIndex()
local after = 0
for _ in pairs(O.R.bySqlId) do after = after + 1 end
check(before == after, "刪掉 derived index 重建結果相同")

out("情境 10／11／29：private／member／faction action 矩陣")
boot()
A, B = player("alice", 0, 0), player("bob", 1, 1)
local Cp, D = player("carol", 1, 1), player("dave", 1, 1)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
local r = rec(ack.oid)
check(O.canUse(B, car, "PASSENGER") == false, "私人預設：他人被拒")
check(cmd(A, "addMember", { expectedOid = r.oid, expectedEpoch = "00000000-0000-4000-8000-000000000000", username = "bob",
    actionBits = MVM.ACTIONS.DRIVE }).reason == "STALE_TARGET" and #r.grants == 0, "addMember 帶舊 epoch：STALE_TARGET、成員不變")
check(cmd(A, "addMember", { expectedOid = r.oid, expectedEpoch = r.epoch, username = "bob", actionBits = MVM.ACTIONS.DRIVE }).ok
    and #r.grants == 1, "addMember 帶目前 epoch 可加")
check(cmd(A, "addMember", { expectedOid = r.oid, username = "bob", actionBits = MVM.ACTIONS.DRIVE + MVM.ACTIONS.TRACK }).ok, "加 member")
check(O.canUse(B, car, "DRIVE") and O.canUse(B, car, "PASSENGER") and O.canUse(B, car, "TRACK"), "member DRIVE／隱含 PASSENGER／TRACK")
check(not O.canUse(B, car, "SALVAGE") and not O.canUse(B, car, "MANAGE"), "member 沒給的 action 與 MANAGE 被拒")
check(cmd(B, "unclaim", { vehicleId = 1, expectedOid = r.oid, expectedEpoch = r.epoch }).reason == "NOT_OWNER", "member 不能 unclaim")
check(cmd(B, "rename", { expectedOid = r.oid, expectedEpoch = r.epoch, name = "mine" }).reason == "NOT_OWNER", "member 不能改名")
check(cmd(A, "addMember", { expectedOid = r.oid, username = "carol", actionBits = MVM.ACTIONS.MANAGE }).reason == "BAD_ARGS", "MANAGE 位不可分享")
local denied, why = O.canUse(B, car, "FLY")
check(denied == false and why == "UNKNOWN_ACTION", "未知 action fail closed")
SB.MaxMembersPerVehicle = 1
check(cmd(A, "addMember", { expectedOid = r.oid, username = "carol", actionBits = 1 }).reason == "MEMBER_LIMIT", "成員上限")
SB.MaxMembersPerVehicle = 6
check(cmd(B, "leaveShared", { expectedOid = r.oid }).ok and not O.canUse(B, car, "DRIVE"), "member 可自行離開")
-- faction（§5.1 F10）
local fac = newFaction("Wolves", "alice", { "carol" })
check(cmd(A, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true, actionBits = MVM.ACTIONS.CARGO }).ok, "開陣營共享")
check(O.canUse(Cp, car, "CARGO") and not O.canUse(Cp, car, "DRIVE") and not O.canUse(D, car, "CARGO"), "陣營成員只得 CARGO，非成員拒")
check(cmd(A, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true,
        actionBits = MVM.ACTIONS.CARGO + MVM.ACTIONS.DRIVE, expectedFaction = "Bears" }).reason == "STALE_TARGET"
    and not O.canUse(Cp, car, "DRIVE")
    and cmd(A, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true, actionBits = MVM.ACTIONS.CARGO,
        expectedFaction = "Wolves" }).ok and O.canUse(Cp, car, "CARGO"),
    "分享頁寫的陣營不是車主現在的陣營：回 STALE_TARGET、權限不變；名字相符照常套用")
fac.owner = "dave"; fac.members = { "carol", "alice" }
check(not O.canUse(Cp, car, "CARGO") and r.factionState == "SUSPENDED", "換 leader → SUSPENDED")
fac.owner = "alice"; fac.members = { "carol" }
check(not O.canUse(Cp, car, "CARGO"), "SUSPENDED 不會自動恢復")
check(cmd(A, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true, actionBits = MVM.ACTIONS.CARGO }).ok
    and O.canUse(Cp, car, "CARGO"), "owner 重新確認後恢復")
do -- 編輯陣營權限帶分享綁的領袖：沒換照常；換了（還沒暫停或已暫停）回 STALE_TARGET，不由編輯改綁新領袖
    local CD = MVM.ACTIONS.CARGO + MVM.ACTIONS.DRIVE
    local function editFaction(leader, bits)
        return cmd(A, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true, actionBits = bits or MVM.ACTIONS.CARGO,
            expectedFaction = "Wolves", expectedLeader = leader })
    end
    local function reshare(bits)
        return cmd(A, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true, actionBits = bits }).ok
    end
    local same = editFaction("alice").ok and r.factionState == "GRANTED"
    fac.owner = "dave"; fac.members = { "carol", "alice" }
    local stale = editFaction("alice").reason == "STALE_TARGET" and r.factionState == "SUSPENDED" and r.factionOwnerUser == "alice"
    local newLeader = editFaction("dave").reason == "STALE_TARGET" and r.factionState == "SUSPENDED" and r.factionOwnerUser == "alice"
    local blocked = not O.canUse(Cp, car, "CARGO")
    -- 車主重新分享（改綁 dave）之後：舊畫面（alice）的編輯擋下、權限不變；帶現任領袖的編輯照常改到權限
    local reshared = reshare(MVM.ACTIONS.CARGO) and r.factionOwnerUser == "dave" and r.factionState == "GRANTED"
    local oldScreen = editFaction("alice", CD).reason == "STALE_TARGET" and r.factionOwnerUser == "dave" and not O.canUse(Cp, car, "DRIVE")
    local curScreen = editFaction("dave", CD).ok and O.canUse(Cp, car, "DRIVE")
    fac.owner = "alice"; fac.members = { "carol" }
    check(same and stale and newLeader and blocked and reshared and oldScreen and curScreen and reshare(MVM.ACTIONS.CARGO)
        and r.factionState == "GRANTED" and r.factionOwnerUser == "alice" and O.canUse(Cp, car, "CARGO") and not O.canUse(Cp, car, "DRIVE"),
        "編輯陣營權限：領袖沒換照常；換了回 STALE_TARGET、不改綁新領袖並暫停；車主重新分享才恢復，之後舊畫面的編輯擋下、帶現任領袖的照常")
end
-- owner 離開陣營 → 拒；回來 → 恢復（§12.1-19）
local wolves2 = newFaction("Other", "zed", { "alice" })
fac.owner = "alice"
factions[1] = fac
-- alice 仍是 Wolves leader；模擬 alice 讓出 leader 前先測「owner 不再是成員」：改用 member-owner 的陣營
local g = newFaction("Guild", "gary", { "alice", "carol" })
local car2 = vehicle(2, 102, 5002, "Base.CarNormal", 1, 1)
local ack2 = claim(A, car2)
local r2 = rec(ack2.oid)
cmd(A, "setFactionShare", { expectedOid = r2.oid, expectedEpoch = r2.epoch, enabled = true, actionBits = MVM.ACTIONS.CARGO })
check(r2.factionName == "Wolves" or r2.factionName == "Guild", "setFactionShare 綁 owner 所在陣營")
-- 直接指定 Guild 以測成員資格
r2.factionName, r2.factionOwnerUser, r2.factionState = "Guild", "gary", "GRANTED"
O.R.factionRefs[r2.oid] = nil
check(O.canUse(Cp, car2, "CARGO"), "owner 與 actor 都在 Guild → 允許")
g.members = { "carol" }
check(not O.canUse(Cp, car2, "CARGO") and r2.factionState == "GRANTED", "owner 離開 → 拒絕但不 SUSPENDED")
g.members = { "carol", "alice" }
check(O.canUse(Cp, car2, "CARGO"), "owner 回來 → 恢復")
-- 同進程內解散後同 leader 同名重建 → SUSPENDED
for i, f in ipairs(factions) do if f == g then table.remove(factions, i) end end
newFaction("Guild", "gary", { "alice", "carol" })
check(not O.canUse(Cp, car2, "CARGO") and r2.factionState == "SUSPENDED", "同名重建（新物件）→ SUSPENDED")
SB.AllowFactionShare = false
check(cmd(A, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true, actionBits = 1 }).reason == "FACTION_SHARE_DISABLED", "沙盒關閉陣營共享")
check(not O.canUse(Cp, car, "CARGO"), "沙盒關閉後既有陣營授權也失效")
check(S.row(r, "carol") == nil and next(O.factionMembers(r)) == nil, "沙盒關閉後陣營成員也收不到投影與位置")
SB.AllowFactionShare = true
check(cmd(A, "addMember", { expectedOid = r.oid, username = "carol", actionBits = MVM.ACTIONS.PASSENGER }).ok
    and O.canUse(Cp, car, "CARGO"), "陣營成員另被指定較窄權限：server 仍允許陣營給的 CARGO")
local crow = S.row(r, "carol")
check(crow and MVM.bitsAllow(crow.myBits, "CARGO") and MVM.bitsAllow(crow.myBits, "PASSENGER"), "投影 myBits＝指定成員 ∪ 陣營權限")

out("情境 12：transfer")
boot()
A, B = player("alice", 0, 0), player("bob", 1, 1)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
r = rec(ack.oid)
cmd(A, "addMember", { expectedOid = r.oid, username = "carol", actionBits = 1 })
check(cmd(A, "transfer", { vehicleId = 1, expectedOid = r.oid, expectedEpoch = r.epoch, recipient = "ghost" }).reason == "RECIPIENT_UNKNOWN", "沒登入過的收件者 → 拒")
check(cmd(A, "addMember", { expectedOid = r.oid, username = "alicee", actionBits = 1 }).reason == "UNKNOWN_PLAYER"
    and #r.grants == 0, "分享給沒登入過的名字（打錯字）→ 拒，不寫進名單")
do
    local dave = player("dave", 1, 1)
    S.minute() -- 登入觀測：記進曾登入名單
    for i = #online, 1, -1 do if online[i] == dave then table.remove(online, i) end end
    check(O.state().knownUsers.dave ~= nil and cmd(A, "addMember", { expectedOid = r.oid, username = "dave", actionBits = 1 }).ok,
        "曾登入過、現在離線的玩家可以加入分享")
    local disk = GOS.snapshot()
    check(disk.knownUsers.dave ~= nil, "曾登入名單存在帳本裡（跨重啟保留）")
    cmd(A, "removeMember", { expectedOid = r.oid, username = "dave" })
end
SB.ClaimsPerPlayer = 0
check(cmd(A, "transfer", { vehicleId = 1, expectedOid = r.oid, expectedEpoch = r.epoch, recipient = "bob" }).reason == "RECIPIENT_QUOTA", "收件者 quota 滿 → 拒")
SB.ClaimsPerPlayer = 3
car.x = 30
check(cmd(A, "transfer", { vehicleId = 1, expectedOid = r.oid, expectedEpoch = r.epoch, recipient = "bob" }).reason == "TOO_FAR", "owner 不在車旁 → 拒")
car.x = 1
local t = cmd(A, "transfer", { vehicleId = 1, expectedOid = r.oid, expectedEpoch = r.epoch, recipient = "bob" })
local nr = rec(t.oid)
check(t.ok and r.recordState == "RELEASED" and nr.ownerUser == "bob" and nr.epoch ~= r.epoch and #nr.grants == 0, "舊 RELEASED、新 owner、新 epoch、分享清空")
check(witness(car).oid == nr.oid and O.canUse(B, car, "MANAGE") and not O.canUse(A, car, "DRIVE"), "見證換成新紀錄；原 owner 失去權限")

out("情境 13：admin capability＋越權開關＋audit")
boot()
A, B = player("alice", 0, 0), player("bob", 1, 1)
local ADM = player("admin", 1, 1, { admin = true })
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
do
    local function logged(event, from, extra)
        for i = from + 1, #logLines do
            if logLines[i]:find(event, 1, true) and (extra == nil or logLines[i]:find(extra, 1, true)) then return true end
        end
        return false
    end
    local n0 = #logLines
    check(O.canUse(ADM, car, "DRIVE") == false and not logged("ADMIN_BYPASS", n0), "越權關閉：沒有權限的管理員被拒，不寫 ADMIN_BYPASS")
    local ADM2 = player("admin2", 1, 1, { admin = true })
    cmd(A, "addMember", { expectedOid = ack.oid, username = "admin2", actionBits = MVM.ACTIONS.PASSENGER })
    n0 = #logLines
    local ok, why = O.canUse(ADM2, car, "PASSENGER")
    check(ok and why == "MEMBER" and not logged("ADMIN_BYPASS", n0), "分享者兼管理員：走 MEMBER，不記越權")
    check(cmd(B, "setAdminOverride", { enabled = true }).reason == "NOT_ADMIN" and O.canUse(B, car, "DRIVE") == false,
        "非管理員設定越權被拒")
    n0 = #logLines
    local on = cmd(ADM, "setAdminOverride", { enabled = true })
    check(on.ok and on.enabled == true and logged("ADMIN_OVERRIDE", n0, "\tON\t"), "開啟越權：ACK 帶 enabled、寫 ADMIN_OVERRIDE ON")
    cmd(ADM, "adminList", {}, false)
    cmd(B, "adminList", {}, false)
    check(lastOf(ADM, "adminSnapshot").override == true and lastOf(B, "adminSnapshot").override == false,
        "adminSnapshot 回報自己的越權狀態")
    rec(ack.oid).lastKnownZ, car.z, car.floor = 0, 5.05, 2
    cmd(ADM, "adminList", {}, false)
    local arow = nil
    for _, r in ipairs(lastOf(ADM, "adminSnapshot").rows or {}) do if r.oid == ack.oid then arow = r end end
    car.z, car.floor = 0, nil
    check(arow and arow.lastKnownZ == 2,
        "管理頁的車輛列帶樓層（傳送過去要用；已載入的車是車現在的 movingSq 樓層，getZ() 是公尺 5.05 時也是 2）")
    n0 = #logLines
    ok, why = O.canUse(ADM, car, "DRIVE")
    check(ok and why == "ADMIN" and logged("ADMIN_BYPASS", n0), "越權中：放行並寫 ADMIN_BYPASS")
    cmd(ADM2, "setAdminOverride", { enabled = true })
    n0 = #logLines
    ok, why = O.canUse(ADM2, car, "PASSENGER")
    check(ok and why == "MEMBER" and not logged("ADMIN_BYPASS", n0), "分享者兼管理員開著越權：有分享的動作仍走 MEMBER，不記越權")
    cmd(ADM2, "setAdminOverride", { enabled = false })
    check(O.canUse(player("admin", 1, 1, { admin = true }), car, "DRIVE") == false, "重新登入（新的 IsoPlayer 物件）：越權自動失效")
    ADM.admin = false
    check(O.canUse(ADM, car, "DRIVE") == false, "管理權限被拔掉：越權跟著失效")
    ADM.admin = true
    rec(ack.oid).recordState = "QUARANTINED"
    check(O.canUse(A, car, "DRIVE") == false and O.canUse(ADM2, car, "PASSENGER") == false and O.canUse(ADM, car, "DRIVE"),
        "QUARANTINED：車主、分享者都拒，只有越權中的管理員能用")
    rec(ack.oid).recordState = "ACTIVE"
    n0 = #logLines
    local off = cmd(ADM, "setAdminOverride", { enabled = false })
    check(off.ok and off.enabled == false and logged("ADMIN_OVERRIDE", n0, "\tOFF\t") and O.canUse(ADM, car, "DRIVE") == false,
        "關閉越權：寫 ADMIN_OVERRIDE OFF，之後又被拒")
end
check(cmd(B, "adminSetQuota", { usernames = { "bob" }, amount = 10 }).reason == "NOT_ADMIN", "非 admin 不能設 quota")
check(cmd(ADM, "adminSetQuota", { usernames = { "bob" }, amount = 10 }).ok and O.quotaLimit("bob") == 10, "admin 設個人 quota")
do -- 管理員只看角色
    local saves = SBOX.saves
    B.otherSource = true
    local denied = O.isAdmin(B) == false
    for command, args in pairs({ adminSetQuota = { usernames = { "bob" }, amount = 20 }, adminSetDefaultQuota = { amount = 9 },
        adminSetReleaseDays = { amount = 9 }, adminRecover = { expectedOid = ack.oid, op = "RELEASE" },
        adminDeleteVehicle = { expectedOid = ack.oid }, adminMigration = { op = "IMPORT" }, adminReleaseName = { username = "alice" },
        adminPaidSlots = { op = "GET" }, adminSetGuardMode = { mode = MVM.GUARD.OFF }, adminSetGuardSlots = { amount = 9 },
        adminSetGuardQuota = { usernames = { "bob" }, amount = 9 }, setAdminOverride = { enabled = true } }) do
        local a = cmd(B, command, args)
        if a.reason ~= "NOT_ADMIN" then denied = false; out("        " .. command .. " → " .. tostring(a.reason)) end
        nowMs = nowMs + 60000 -- 不撞限流
    end
    local prev = lastOf(B, "adminSnapshot")
    cmd(B, "adminList", {}, false)
    local snap = lastOf(B, "adminSnapshot")
    check(denied and snap ~= prev and snap.ok == false and snap.override == false and #snap.rows == 0 and #snap.players == 0
        and O.R.overrides.bob == nil and O.canUse(B, car, "DRIVE") == false
        and O.quotaLimit("bob") == 10 and SBOX.saves == saves and rec(ack.oid).recordState == "ACTIVE",
        "角色沒有管理權限：每個管理指令與管理頁都拒絕，設定與紀錄不變")
    B.otherSource = nil
    local on = cmd(ADM, "setAdminOverride", { enabled = true })
    ADM.otherSource = true
    check(O.isAdmin(ADM) and O.canUse(ADM, car, "DRIVE"), "角色有管理權限：是管理員，越權照舊")
    ADM.admin = false
    check(not O.isAdmin(ADM) and O.canUse(ADM, car, "DRIVE") == false, "開著越權時被撤掉管理權限：越權跟著失效")
    check(on.ok and cmd(ADM, "setAdminOverride", { enabled = true }, on.requestId).reason == "NOT_ADMIN",
        "撤權後重送先前成功過的同一筆請求：拒絕，不回舊的成功")
    ADM.admin, ADM.otherSource = true, nil
    cmd(ADM, "setAdminOverride", { enabled = false })
    local role = ADM.getRole
    ADM.getRole = function() return nil end
    check(O.isAdmin(ADM) == false, "讀不到角色：不當管理員")
    ADM.getRole = role
end
serverMode = false
check(O.isAdmin(ADM) == false, "單人沒有管理員")
serverMode = true
do
    local owner = rec(ack.oid).ownerUser
    local function released()
        local n, last = 0, nil
        for _, m in ipairs(outbox[owner] or {}) do
            if m.command == "notice" and m.payload.key == "IGUI_MVM_Notice_AdminReleased" then n, last = n + 1, m.payload end
        end
        return n, last
    end
    local n0 = released()
    check(cmd(ADM, "adminRecover", { expectedOid = ack.oid, op = "RELEASE" }).ok and rec(ack.oid).recordState == "RELEASED", "admin RELEASE")
    local n1, note = released()
    check(owner ~= nil and n1 == n0 + 1 and note.oid == ack.oid and note.who == nil and note.bad == true,
        "admin RELEASE：通知車主一次（不寫管理員帳號）")
end

out("情境 13b：全服預設名額（沙盒同步）與批次個人名額")
do
    boot()
    local ADMQ, BOB, ALI = player("admin", 1, 1, { admin = true }), player("bob", 1, 1), player("alice", 0, 0)
    claim(ALI, vehicle(1, 101, 5001, "Base.CarNormal", 1, 1))
    local function count(p, command)
        local n = 0
        for _, m in ipairs(outbox[p.name]) do if m.command == command then n = n + 1 end end
        return n
    end
    local function logged(from, ...)
        local want = { ... }
        for i = from + 1, #logLines do
            local hit = true
            for _, w in ipairs(want) do if not logLines[i]:find(w, 1, true) then hit = false end end
            if hit then return true end
        end
        return false
    end
    local QN = "MinidoracatVehicleManager.ClaimsPerPlayer"
    S.minute() -- 記下目前的預設值作為比對基準
    -- 非管理員、超出沙盒範圍
    local sets0 = SBOX.sets
    check(cmd(BOB, "adminSetDefaultQuota", { amount = 5 }).reason == "NOT_ADMIN" and SBOX.sets == sets0 and SB.ClaimsPerPlayer == 3,
        "非管理員不能改全服預設名額，沙盒不動")
    check(cmd(ADMQ, "adminSetDefaultQuota", { amount = 21 }).reason == "BAD_ARGS" and cmd(ADMQ, "adminSetDefaultQuota", { amount = -1 }).reason == "BAD_ARGS"
        and cmd(ADMQ, "adminSetDefaultQuota", { amount = 2.5 }).reason == "BAD_ARGS" and SBOX.sets == sets0,
        "預設名額只收 0–20 的整數（同沙盒範圍）")
    -- 存檔失敗：記憶體改回原值、回 SAVE_FAILED、不廣播也不重送快照
    SBOX.saveOk = false
    local bobSnaps, n0 = count(BOB, "fleetSnapshot"), #logLines
    local failed = cmd(ADMQ, "adminSetDefaultQuota", { amount = 5 })
    check(failed.reason == "SAVE_FAILED" and SB.ClaimsPerPlayer == 3 and SBOX.values[QN] == 3 and O.quotaBase("bob") == 3,
        "沙盒存檔失敗：Java 端與 SandboxVars 都改回原值並回 SAVE_FAILED")
    check(count(BOB, "sandboxSync") == 0 and count(ALI, "sandboxSync") == 0 and count(BOB, "fleetSnapshot") == bobSnaps
        and not logged(n0, "ADMIN_QUOTA"), "存檔失敗時不通知客戶端、不重送快照、不記 ADMIN_QUOTA")
    -- 成功：寫沙盒並存檔、通知線上客戶端、重送所有線上玩家快照、稽核舊值→新值
    SBOX.saveOk = true
    n0 = #logLines
    local aliSnaps = count(ALI, "fleetSnapshot")
    local okSet = cmd(ADMQ, "adminSetDefaultQuota", { amount = 5 })
    check(okSet.ok and okSet.amount == 5 and SB.ClaimsPerPlayer == 5 and SBOX.file.ClaimsPerPlayer == 5
        and SBOX.file.server == "servertest" and O.quotaBase("bob") == 5, "管理員改預設名額：寫入沙盒並存進伺服器沙盒檔")
    check(lastOf(BOB, "sandboxSync").claimsPerPlayer == 5 and lastOf(ALI, "sandboxSync").claimsPerPlayer == 5
        and lastOf(ADMQ, "sandboxSync").claimsPerPlayer == 5 and lastOf(ALI, "sandboxSync").releaseDays == 0
        and lastOf(ALI, "sandboxSync").parkedGuard == 2 and lastOf(ALI, "sandboxSync").guardSlots == 1,
        "存檔成功後通知每位線上客戶端同步沙盒值（名額、閒置天數、保全模式與免費保全名額一起帶）")
    check(count(ALI, "fleetSnapshot") == aliSnaps + 1 and lastOf(ALI, "fleetSnapshot").quota.base == 5
        and lastOf(ALI, "fleetSnapshot").quota.used == 1 and lastOf(BOB, "fleetSnapshot").quota.base == 5,
        "預設名額改變後重送所有線上玩家的快照，名額即時變")
    check(logged(n0, "ADMIN_QUOTA", "DEFAULT 3->5", "admin"), "稽核 ADMIN_QUOTA 含舊值→新值")
    cmd(ADMQ, "adminList", {}, false)
    check(lastOf(ADMQ, "adminSnapshot").defaultQuota == 5, "管理員總表回報目前的全服預設名額")
    -- 原版沙盒 UI 直接改值：每分鐘比對發現就重送快照；沒變就不送
    SB.ClaimsPerPlayer = 7
    aliSnaps, n0 = count(ALI, "fleetSnapshot"), #logLines
    S.minute()
    check(count(ALI, "fleetSnapshot") == aliSnaps + 1 and lastOf(ALI, "fleetSnapshot").quota.base == 7
        and logged(n0, "ADMIN_QUOTA", "DEFAULT 5->7", "SANDBOX"), "原版途徑改了沙盒：每分鐘 tick 偵測到並重送快照")
    S.minute()
    check(count(ALI, "fleetSnapshot") == aliSnaps + 1, "沙盒值沒變：tick 不重送")
    SB.ClaimsPerPlayer, SBOX.values = 3, {}
    S.minute()
    -- 閒置釋放天數：同一條存檔路徑（非管理員、範圍、存檔失敗回滾、成功同步並重送快照、原版沙盒 UI 改值）
    local DN = "MinidoracatVehicleManager.InactivityReleaseDays"
    check(cmd(BOB, "adminSetReleaseDays", { amount = 30 }).reason == "NOT_ADMIN" and SB.InactivityReleaseDays == 0,
        "非管理員不能改閒置釋放天數")
    check(cmd(ADMQ, "adminSetReleaseDays", { amount = 366 }).reason == "BAD_ARGS" and cmd(ADMQ, "adminSetReleaseDays", { amount = 1.5 }).reason == "BAD_ARGS"
        and cmd(ADMQ, "adminSetReleaseDays", { amount = -1 }).reason == "BAD_ARGS", "閒置釋放天數只收 0–365 的整數")
    SBOX.saveOk = false
    n0 = #logLines
    check(cmd(ADMQ, "adminSetReleaseDays", { amount = 30 }).reason == "SAVE_FAILED" and SB.InactivityReleaseDays == 0 and SBOX.values[DN] == 0
        and not logged(n0, "ADMIN_RELEASE_DAYS"), "閒置天數存檔失敗：改回原值、回 SAVE_FAILED、不記稽核")
    SBOX.saveOk = true
    aliSnaps, n0 = count(ALI, "fleetSnapshot"), #logLines
    local okDays = cmd(ADMQ, "adminSetReleaseDays", { amount = 45 })
    check(okDays.ok and SB.InactivityReleaseDays == 45 and SBOX.file.InactivityReleaseDays == 45
        and lastOf(ALI, "sandboxSync").releaseDays == 45 and lastOf(ALI, "sandboxSync").claimsPerPlayer == 3
        and count(ALI, "fleetSnapshot") == aliSnaps + 1 and lastOf(ALI, "fleetSnapshot").releaseDays == 45
        and logged(n0, "ADMIN_RELEASE_DAYS", "0->45", "admin"),
        "管理員改閒置天數：寫入並存檔、同步客戶端沙盒（含名額）、重送快照帶新天數、稽核舊值→新值")
    n0 = #logLines
    check(cmd(ADMQ, "adminSetReleaseDays", { amount = 10, expected = 30 }).reason == "SETTING_CHANGED" and SB.InactivityReleaseDays == 45
        and not logged(n0, "ADMIN_RELEASE_DAYS") and cmd(ADMQ, "adminSetDefaultQuota", { amount = 1, expected = 99 }).reason == "SETTING_CHANGED"
        and SB.ClaimsPerPlayer == 3 and cmd(ADMQ, "adminSetReleaseDays", { amount = 10, expected = "45" }).reason == "BAD_ARGS"
        and cmd(ADMQ, "adminSetReleaseDays", { amount = 45, expected = 45 }).ok,
        "確認框寫的舊值和伺服器現在的不同（別的管理員先改了）：回 SETTING_CHANGED、不寫入；舊值相符照常")
    cmd(ADMQ, "adminList", {}, false)
    check(lastOf(ADMQ, "adminSnapshot").releaseDays == 45, "管理員總表回報目前的閒置天數")
    SB.InactivityReleaseDays = 60
    aliSnaps, n0 = count(ALI, "fleetSnapshot"), #logLines
    S.minute()
    check(count(ALI, "fleetSnapshot") == aliSnaps + 1 and lastOf(ALI, "fleetSnapshot").releaseDays == 60
        and logged(n0, "ADMIN_RELEASE_DAYS", "45->60", "SANDBOX"), "原版沙盒 UI 改天數：每分鐘偵測並重送快照")
    SB.InactivityReleaseDays, SBOX.values = 0, {}
    S.minute()

    -- 批次個人名額：usernames 清單驗證
    local function bad(list) return cmd(ADMQ, "adminSetQuota", { usernames = list, amount = 4 }).reason == "BAD_ARGS" end
    local big = {}
    for i = 1, 501 do big[i] = "user" .. i end
    check(bad({}) and bad({ "carl", "carl" }) and bad(big), "批次名單：空、重複、超過 500 位都拒收")
    check(bad({ "" }) and bad({ "a\nb" }) and bad({ string.rep("x", 51) }) and bad({ 7 }), "批次名單：不合法的帳號拒收")
    check(bad({ x = "carl" }) and bad({ [1] = "carl", [3] = "dan" }) and bad("carl"), "批次名單：只能是連續陣列")
    big[501] = nil
    check(cmd(ADMQ, "adminSetQuota", { usernames = big, amount = 4 }).count == 500 and O.quotaBase("user500") == 4,
        "剛好 500 位可以送出")
    cmd(ADMQ, "adminSetQuota", { usernames = big, amount = -1 })
    check(cmd(BOB, "adminSetQuota", { usernames = { "bob" }, amount = 9 }).reason == "NOT_ADMIN" and O.quotaBase("bob") == 3,
        "非管理員不能批次設定名額")
    bobSnaps, aliSnaps, n0 = count(BOB, "fleetSnapshot"), count(ALI, "fleetSnapshot"), #logLines
    local set8 = cmd(ADMQ, "adminSetQuota", { usernames = { "bob", "carl", "dan" }, amount = 8 })
    local ov = O.state().quotaOverrides
    check(set8.ok and set8.count == 3 and ov.bob == 8 and ov.carl == 8 and ov.dan == 8 and ov.alice == nil,
        "批次設定：三位都寫入個人名額，未選的不動")
    check(logged(n0, "ADMIN_QUOTA", "\tbob\t", "USER DEFAULT->8") and logged(n0, "ADMIN_QUOTA", "\tcarl\t")
        and logged(n0, "ADMIN_QUOTA", "\tdan\t"), "批次設定逐人寫 ADMIN_QUOTA（舊值→新值）")
    check(count(BOB, "fleetSnapshot") == bobSnaps + 1 and lastOf(BOB, "fleetSnapshot").quota.base == 8
        and count(ALI, "fleetSnapshot") == aliSnaps, "只重送受影響的線上玩家快照（離線者略過）")
    n0 = #logLines
    local reset = cmd(ADMQ, "adminSetQuota", { usernames = { "bob", "carl", "dan" }, amount = -1 })
    check(reset.ok and reset.count == 3 and ov.bob == nil and ov.carl == nil and ov.dan == nil
        and lastOf(BOB, "fleetSnapshot").quota.base == 3 and logged(n0, "ADMIN_QUOTA", "\tcarl\t", "USER 8->DEFAULT"),
        "-1 批次恢復預設：清除個人名額並重送快照")
    -- 管理頁列出登入過但還沒有車的玩家（已用 0）；一次掃完的已用與逐人計算相同（alice 一台受保護＋一台已解除）
    local a2 = claim(ALI, vehicle(2, 102, 5002, "Base.CarNormal", 1, 1))
    local r2 = rec(a2.oid)
    cmd(ALI, "unclaim", { vehicleId = 2, expectedOid = r2.oid, expectedEpoch = r2.epoch })
    O.noteUser("newbie")
    cmd(ADMQ, "adminList", {}, false)
    local newbie, same = nil, true
    for _, pl in ipairs(lastOf(ADMQ, "adminSnapshot").players) do
        if pl.user == "newbie" then newbie = pl end
        if pl.used ~= O.quotaUsed(pl.user) or pl.limit ~= O.quotaLimit(pl.user) then same = false end
    end
    check(newbie and newbie.used == 0 and newbie.limit == 3 and not newbie.custom, "登入過但沒有車的玩家也列在管理員總表，已用 0")
    check(same and r2.recordState == "RELEASED" and O.quotaUsed("alice") == 1, "總表的已用／上限與逐人 O.quotaUsed／O.quotaLimit 相同（已解除不計）")
end

out("情境 15／17：sentinel 與重啟")
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
local st = O.state()
check(gmd.MinidoracatVehicleManagerSentinel.ledgerRevision == st.ledgerRevision and gmd.MinidoracatVehicleManagerSentinel.recordCount == 1, "sentinel 同步 revision／count")
local sentinelDump = deepcopy(gmd.MinidoracatVehicleManagerSentinel)
for k, v in pairs(sentinelDump) do if k == "owner" or k == "oid" then check(false, "sentinel 不含敏感欄位") end end
-- 正常重啟：引擎存檔（主系統只存中繼資料、大表在分片檔）→ 重新載入
GOS.save()
disk, gmdSaved = deepcopy(O.R.meta), deepcopy(gmd)
check(disk.recordsByOid == nil and disk.shardCount == 1, "主系統存檔只含中繼資料，大表不在主檔")
boot(disk, true, true); gmd = gmdSaved
check(O.ready() == true and O.R.loaded == "disk" and rec(ack.oid) ~= nil and rec(ack.oid).ownerUser == "alice",
    "完整備份還原：同 ledgerId／revision → READY，紀錄從分片檔載回")
-- 重啟後車輛從 vehicles.db 帶著零件見證重新載入：索引必須已由 disk 重建
A = player("alice", 0, 0)
local reloaded = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
rawset(reloaded.parts.Engine.md, "MinidoracatVehicleManager", { oid = ack.oid, epoch = O.state().recordsByOid[ack.oid].epoch })
check(O.lookup(reloaded) == "AUTHORIZED" and witness(reloaded) ~= nil, "重啟後同一台車仍 AUTHORIZED、見證未被剝除")
check(O.canUse(player("bob", 1, 1), reloaded, "DRIVE") == false, "重啟後他人仍被拒")
-- GOS 較新（GMD 未存就崩潰）→ 接受
disk = GOS.snapshot(); gmdSaved = deepcopy(gmd); disk.ledgerRevision = disk.ledgerRevision + 5
boot(disk, true); gmd = gmdSaved
check(O.ready() == true and gmd.MinidoracatVehicleManagerSentinel.ledgerRevision == disk.ledgerRevision, "GOS revision 較新 → 接受並修正 sentinel")
-- GOS 較舊 → RECOVERY_REQUIRED
disk = GOS.snapshot(); gmdSaved = deepcopy(gmd); disk.ledgerRevision = disk.ledgerRevision - 3
boot(deepcopy(disk), true); gmd = gmdSaved
A = player("alice", 0, 0)
vehicle(2, 202, 5002, "Base.CarNormal", 1, 1)
check(O.ready() == false and cmd(A, "prepareClaim", { vehicleId = 2 }).reason == "RECOVERY_REQUIRED" and GOS.why("LEDGER_OLDER_THAN_SENTINEL"),
    "GOS 較舊 → RECOVERY_REQUIRED、mutation fail closed")
-- sentinel 已裝但 GOS 空（10 MiB 截斷後載成空帳本）
gmdSaved = deepcopy(gmd); GOS.clear(gmdSaved)
boot(nil, true); gmd = gmdSaved
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED" and GOS.why("SENTINEL_WITHOUT_LEDGER"), "sentinel 在但 GOS 全新 → RECOVERY_REQUIRED")
-- ledgerId 不同
gmdSaved = deepcopy(gmd); GOS.clear(gmdSaved)
local other = deepcopy(disk); other.ledgerId = "uuid-other0001"; other.ledgerRevision = 9999
boot(other, true); gmd = gmdSaved
check(O.ready() == false and GOS.why("LEDGER_ID_MISMATCH"), "ledgerId 不同 → RECOVERY_REQUIRED")
-- 開機期 quarantine 不得蓋掉 sentinel、掩蓋較舊的 GOS
gmdSaved = deepcopy(gmd); GOS.clear(gmdSaved)
local older = deepcopy(disk)
older.ledgerId = gmdSaved.MinidoracatVehicleManagerSentinel.ledgerId
older.ledgerRevision = gmdSaved.MinidoracatVehicleManagerSentinel.ledgerRevision - 1
local d1 = { oid = "uuid-dupa0001", recordState = "ACTIVE", ownerUser = "x", sqlIdHint = 555, keyIdHint = 1, vehicleScript = "Base.CarNormal" }
local d2 = { oid = "uuid-dupb0001", recordState = "ACTIVE", ownerUser = "y", sqlIdHint = 555, keyIdHint = 2, vehicleScript = "Base.CarNormal" }
older.recordsByOid = { [d1.oid] = d1, [d2.oid] = d2 }
boot(older, true); gmd = gmdSaved
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED" and GOS.why("LEDGER_OLDER_THAN_SENTINEL"), "開機期 quarantine 不掩蓋「GOS 比 sentinel 舊」")
check(gmd.MinidoracatVehicleManagerSentinel.ledgerRevision == older.ledgerRevision + 1, "RECOVERY 期間 sentinel 不被改寫")
-- 首次安裝
boot(nil)
check(O.ready() == true and gmd.MinidoracatVehicleManagerSentinel.installed == true, "首次安裝建立 sentinel")

do
out("情境 16：沒有全服上限；分片滿了自動開新分片，項目不搬動，存讀後完整")
boot()
A = player("alice", 0, 0)
O.mapSet("quotaOverrides", "alice", 100)
local lim = O.SHARD_LIMITS.records
O.SHARD_LIMITS.records = 20 -- 縮小每片上限以測擴充
for i = 1, 49 do O.createRecord("filler", vehicle(100 + i, 1000 + i, 9000 + i, "Base.CarNormal", 1, 1), part("Engine")) end
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local capAck = claim(A, car)
check(capAck.ok and records() == 50 and #O.R.shards == 3 and O.R.meta.shardCount == 3, "50 筆、每片 20 筆：自動開到 3 片，綁定不被擋")
check(O.R.shards[1].records == 20 and O.R.shards[2].records == 20 and O.R.shards[3].records == 10, "先填滿前面的分片")
local firstOid = nil
for oid, k in pairs(O.R.where.recordsByOid) do if k == 1 then firstOid = oid end end
O.removeRecord(rec(firstOid))
check(O.R.shards[1].records == 19, "刪除只影響所在分片")
local refill = O.createRecord("filler", vehicle(300, 3000, 9300, "Base.CarNormal", 1, 1), part("Engine"))
check(O.R.where.recordsByOid[refill.oid] == 1 and O.R.where.recordsByOid[capAck.oid] == 3, "新項目補進第一片空位，既有項目不搬動")
rec(capAck.oid).customName = "after-insert" -- 事後改欄位：同一個 table，存檔要帶到
GOS.save()
local shardMeta = deepcopy(O.R.meta)
boot(shardMeta, true, true)
A = player("alice", 0, 0)
check(records() == 50 and #O.R.shards == 3 and rec(capAck.oid).customName == "after-insert" and O.quotaLimit("alice") == 100,
    "三個分片檔與主檔存讀後，紀錄、事後修改與名額調整完整")
check(getmetatable(GOS.live.MinidoracatVehicleManagerOwnership_2.md).__index.getInitialStateForClient ~= nil,
    "分片系統有 GOS 會呼叫的方法（缺了引擎會拋錯）")
-- 其他 MOD 已註冊很多系統：全伺服器快到預算就不再開新分片（客戶端以有號 byte 讀系統數）
SGlobalObjects.others = O.SHARD_LIMITS.systemBudget
for i = 1, 25 do O.createRecord("filler", vehicle(400 + i, 4000 + i, 9400 + i, "Base.CarNormal", 1, 1), part("Engine")) end
check(#O.R.shards == 3, "全伺服器 GOS 系統數達預算：不再開新分片")
SGlobalObjects.others = 5
O.SHARD_LIMITS.records = lim
end

for _, mode in ipairs({ "split" }) do (function()
out("情境 16b：各檔新舊不一——主檔比分片檔舊、分片檔少一個、分片檔被截空")
GOS.mode(mode)
local logged = GOS.why
boot()
local lim, NAME = O.SHARD_LIMITS.records, "MinidoracatVehicleManagerOwnership_"
O.SHARD_LIMITS.records = 20
check(O.ready() == true, "16b 前置：帳本 READY")
local oldMeta, oldGmd = deepcopy(O.R.meta), deepcopy(gmd) -- 只有第 1 片時的主檔與 sentinel
for i = 1, 50 do O.createRecord("filler", vehicle(100 + i, 1000 + i, 9000 + i, "Base.CarNormal", 1, 1), part("Engine")) end
GOS.save()
local newMeta, newGmd, files = deepcopy(O.R.meta), deepcopy(gmd), deepcopy(GOS.disk)
check(oldMeta.shardCount == 1 and newMeta.shardCount == 3 and files[NAME .. "3"] ~= nil, "16b 前置：主檔記 1 片時磁碟上已有 3 個分片檔")
-- 主檔那次沒寫成、之後當機（sentinel 也是舊的）：照磁碟上的分片檔開，不是照主檔記的片數
boot(deepcopy(oldMeta), true, true); gmd = deepcopy(oldGmd)
check(#O.R.shards == 3 and records() == 50 and O.ready() == true, "主檔比分片檔舊：磁碟上的 3 片都開、50 筆都在、READY")
check(O.R.meta.shardCount == 3, "片數照實際開的片數寫回主檔")
-- 主檔沒寫成但 sentinel 有寫成：照舊 RECOVERY_REQUIRED，但唯讀執法看得到每一片
GOS.disk = deepcopy(files)
boot(deepcopy(oldMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED" and records() == 50, "主檔比 sentinel 舊：RECOVERY_REQUIRED，紀錄仍全部載入")
-- 中間那一片沒有檔而後面的有（每次存檔每一片都會寫，所以這一定是掉了資料）：後面的照樣開，但不能當成正常
GOS.disk = deepcopy(files); GOS.disk[NAME .. "2"] = nil
boot(deepcopy(oldMeta), true, true); gmd = deepcopy(oldGmd)
local oid3 = nil
for oid, k in pairs(O.R.where.recordsByOid) do if k == 3 then oid3 = oid end end
check(O.R.shards[2] == nil and GOS.live[NAME .. "2"] == nil and O.R.shards[3] ~= nil and records() == 30 and oid3 ~= nil
    and O.R.shards[3].data.recordsByOid[oid3] == rec(oid3) and O.R.shardFacts[2].state == "missing" and O.R.meta.shardCount == 3,
    "第 2 片沒有檔：不註冊、片號留著；第 3 片照樣讀進來（30 筆，索引指向第 3 片）")
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED" and logged("LEDGER_SHARD_MISSING"), "第 2 片沒有檔：RECOVERY_REQUIRED（LEDGER_SHARD_MISSING）")
-- 接著存檔：沒註冊的第 2 片不寫（仍然缺檔），主檔那次沒寫成（還是只記 1 片的舊主檔）：照樣認得出缺口，sentinel 也記著
GOS.save()
boot(deepcopy(oldMeta), true, true)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED" and GOS.disk[NAME .. "2"] == nil,
    "缺片進 RECOVERY 後存檔、主檔沒寫成：缺的片沒被寫成空檔，照樣 RECOVERY_REQUIRED")
-- 最後一片沒有檔（剛開的片還沒存到就當機）：照常
GOS.disk = deepcopy(files); GOS.disk[NAME .. "3"] = nil
boot(deepcopy(oldMeta), true, true); gmd = deepcopy(oldGmd)
check(#O.R.shards == 2 and records() == 40 and O.ready() == true, "只少主檔也沒記到的最後一片：照常 READY")
-- 主檔已記第 3 片有資料、第 3 片的檔卻不在（第一次寫出就失敗）：掉了資料。sentinel 用較舊的那份，只靠主檔記的筆數判
boot(deepcopy(newMeta), true, true); gmd = deepcopy(oldGmd)
check(O.ready() == false and logged("LEDGER_RECORDS_MISSING"), "主檔記有資料的最後一片檔不在：RECOVERY_REQUIRED")
-- 主檔沒記到的最後一片被截空：查檔看得到檔在（0 bytes 也算），讀不進來＝掉資料（RC4 T8 實測 0 bytes 回 true）
GOS.disk = deepcopy(files); GOS.disk[NAME .. "3"] = {}
boot(deepcopy(oldMeta), true, true); gmd = deepcopy(oldGmd)
check(O.ready() == false and logged("LEDGER_RECORDS_MISSING") and O.R.shards[3] == nil and O.R.shardFacts[3].state == "unreadable"
    and O.R.shardFacts[3].expected == nil and records() == 40,
    "主檔沒記到的最後一片被截空：認得出來（LEDGER_RECORDS_MISSING）、不註冊，不和沒有檔混在一起")
GOS.save()
check(GOS.disk[NAME .. "3"] ~= nil and next(GOS.disk[NAME .. "3"]) == nil, "讀不進來的片存檔後原檔不動（不寫成空片）")
-- 主檔與 sentinel 都不在、分片檔還在：不把它們當成新世界的帳本
GOS.disk = deepcopy(files)
boot(nil, false, true)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED" and logged("LEDGER_MAIN_MISSING") and records() == 50,
    "主檔不在、分片檔在：RECOVERY_REQUIRED（LEDGER_MAIN_MISSING）")
-- 分片檔寫到一半失敗被截空，主檔與 sentinel 同 revision：不能當成正常
GOS.disk = deepcopy(files); GOS.disk[NAME .. "1"] = {}
boot(deepcopy(newMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED" and records() == 30, "分片檔被截空（少 20 筆）：RECOVERY_REQUIRED")
check(logged("LEDGER_RECORDS_MISSING"), "稽核寫出原因 LEDGER_RECORDS_MISSING")
check(gmd.MinidoracatVehicleManagerSentinel.recordCount == 50, "RECOVERY 期間 sentinel 的筆數不被改寫")
-- 完整的檔：照常 READY
GOS.disk = deepcopy(files)
boot(deepcopy(newMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == true and records() == 50, "每個檔都完整：READY、50 筆")
O.SHARD_LIMITS.records = lim
-- 只放其他表（名額調整）的分片被截空：車輛紀錄一筆沒少，也要認得出來。呼叫端有沒有 bump 都一樣（筆數記在主檔）
boot()
check(O.ready() == true, "16b 前置：帳本 READY")
local limE = O.SHARD_LIMITS.entries
O.SHARD_LIMITS.entries = 2
for i = 1, 5 do O.mapSet("quotaOverrides", "user" .. i, 9) end
GOS.save()
newMeta, newGmd, files = deepcopy(O.R.meta), deepcopy(gmd), deepcopy(GOS.disk)
check(#O.R.shards == 3 and newMeta.sizes[2][2] == 2 and newMeta.sizes[3][2] == 1, "主檔記每一片的筆數")
-- 最後一片的唯一一筆被合法刪掉（沒有 bump，例如閒置車主的活動被清掉），主檔沒來得及記：整片空但讀得進來，不算掉資料
GOS.disk[NAME .. "3"] = { data = {} }
boot(deepcopy(newMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == true, "某片合法地刪到空（檔讀得進來）、主檔還記著 1 筆：READY")
-- 開服事件就判定、記進 sentinel（不等第一次用到帳本）：判定前存檔又碰上主檔沒寫成，也還有 sentinel 記著
local function hooked(ev) for _, fn in ipairs(handlers[ev] or {}) do if fn == O.onStart then return true end end return false end
check(hooked("OnServerStarted") and hooked("OnGameStart"), "O.onStart 掛在 OnServerStarted（MP）與 OnGameStart（SP）")
GOS.disk = deepcopy(files); GOS.disk[NAME .. "2"] = {}
boot(deepcopy(newMeta), true, true); gmd = deepcopy(newGmd)
O.onStart()
check(O.R.status == "RECOVERY_REQUIRED" and gmd.MinidoracatVehicleManagerSentinel.recovery == "LEDGER_RECORDS_MISSING"
    and gmd.MinidoracatVehicleManagerSentinel.recordCount == newGmd.MinidoracatVehicleManagerSentinel.recordCount,
    "開服事件：判出 RECOVERY、sentinel 記下原因，其他欄位不動")
GOS.save() -- 截空的第 2 片不註冊、不寫；主檔那次沒寫成：下面拿沒記號的舊主檔重開
boot(deepcopy(newMeta), true, true)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED", "主檔沒寫成、分片與 GMD 寫成後重開：sentinel 記著，照樣 RECOVERY_REQUIRED")
GOS.disk = deepcopy(files)
GOS.disk[NAME .. "2"] = {}
local truncDisk = deepcopy(GOS.disk)
boot(deepcopy(newMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and logged("LEDGER_RECORDS_MISSING"), "只有名額調整的分片被截空：RECOVERY_REQUIRED")
-- 同一組檔，但開服後還沒人用到帳本（O.ready 還沒跑）就先存了一次檔：載入時已記進主檔，重開照樣 RECOVERY
GOS.disk = deepcopy(truncDisk)
boot(deepcopy(newMeta), true, true); gmd = deepcopy(newGmd)
GOS.save()
boot(deepcopy(O.R.meta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and logged("LEDGER_RECORDS_MISSING"), "還沒判定就存過檔再重開：照樣 RECOVERY_REQUIRED")
GOS.disk = deepcopy(truncDisk)
boot(deepcopy(newMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false, "16b 前置：回到剛截空、已判定 RECOVERY 的狀態")
-- 進了 RECOVERY 之後照常存檔（截空的片不寫、主檔照寫）：下次開服仍然 RECOVERY
local recDisk = deepcopy(GOS.disk)
GOS.save()
local recMeta, recGmd = deepcopy(O.R.meta), deepcopy(gmd)
boot(deepcopy(recMeta), true, true)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED", "RECOVERY 期間存過檔再重開：照樣 RECOVERY_REQUIRED")
-- 同上，但那次主檔沒寫成（留著進 RECOVERY 前的主檔）、分片照寫：sentinel 也記著，照樣 RECOVERY
GOS.disk = deepcopy(recDisk); GOS.disk[NAME .. "2"] = { data = {} }
boot(deepcopy(newMeta), true, true); gmd = deepcopy(recGmd)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED", "RECOVERY 後主檔沒寫成、缺的片補成空檔：sentinel 記著，照樣 RECOVERY_REQUIRED")
-- 反過來：主檔寫成、GMD 沒寫成：主檔記著，照樣 RECOVERY
boot(deepcopy(recMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED", "RECOVERY 後 GMD 沒寫成：主檔記著，照樣 RECOVERY_REQUIRED")
-- 主檔已寫成、某片被截空、GMD 還沒存到（sentinel 較舊）：一樣認得出來
GOS.disk = deepcopy(files)
boot(deepcopy(newMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == true, "16b 前置：完整重開 READY")
local beforeGmd = deepcopy(gmd)
O.mapSet("quotaOverrides", "user6", 9); O.bump(nil)
GOS.save()
local laterMeta, laterFiles = deepcopy(O.R.meta), deepcopy(GOS.disk)
GOS.disk[NAME .. "1"] = {}
boot(deepcopy(laterMeta), true, true); gmd = deepcopy(beforeGmd)
check(O.ready() == false and logged("LEDGER_RECORDS_MISSING"), "主檔比 sentinel 新、某片被截空：RECOVERY_REQUIRED")
-- 刪掉一筆、存檔後重開（同一份 sentinel 也一樣）：不誤判
GOS.disk = deepcopy(laterFiles)
boot(deepcopy(laterMeta), true, true); gmd = deepcopy(beforeGmd)
check(O.ready() == true, "16b 前置：完整重開 READY")
O.mapSet("quotaOverrides", "user5", nil)
GOS.save()
boot(deepcopy(O.R.meta), true, true)
check(O.ready() == true and O.state().quotaOverrides.user5 == nil, "刪一筆後存檔重開：READY，不誤判成少資料")
-- 升級前的主檔沒有每片筆數：不比，之後補記
GOS.disk = deepcopy(files)
local oldStyle = deepcopy(newMeta); oldStyle.sizes = nil
boot(deepcopy(oldStyle), true, true); gmd = deepcopy(newGmd)
check(O.ready() == true and O.R.meta.sizes[1] ~= nil, "升級前的主檔沒有每片筆數：READY，並補記")
O.SHARD_LIMITS.entries = limE
-- 升級前的主檔（沒有每片筆數）＋某片讀得進來、但留著較舊、紀錄較少的內容：只剩 sentinel 的車輛筆數（同一個 revision 變少）擋得住
boot()
O.SHARD_LIMITS.records = 20
check(O.ready() == true, "16b 前置：帳本 READY")
for i = 1, 30 do O.createRecord("filler", vehicle(100 + i, 1000 + i, 9000 + i, "Base.CarNormal", 1, 1), part("Engine")) end
GOS.save()
oldStyle, newGmd, files = deepcopy(O.R.meta), deepcopy(gmd), deepcopy(GOS.disk)
local fullMeta = deepcopy(oldStyle)
oldStyle.sizes = nil
GOS.disk[NAME .. "2"] = { data = {} }
boot(deepcopy(oldStyle), true, true); gmd = deepcopy(newGmd)
check(O.R.loadFault == nil and O.R.meta.recovery == nil, "16b 前置：載入時沒有判出故障（分片讀得進來、主檔沒有每片筆數）")
check(O.ready() == false and logged("LEDGER_RECORDS_MISSING") and gmd.MinidoracatVehicleManagerSentinel.recordCount == 30,
    "升級前的主檔＋分片留著較少的紀錄：sentinel 筆數擋下 RECOVERY_REQUIRED，sentinel 的筆數不被改小")
-- 開服時全服 GOS 系統已經快到 127：不再開分片（會讓所有客戶端的 GOS 壞掉），進 RECOVERY，沒開的檔留在磁碟上
GOS.disk = deepcopy(files)
SGlobalObjects.others = 125 -- ＋主帳本＝126：開得下第 1 片，第 2 片就到 127
boot(deepcopy(fullMeta), true, true); gmd = deepcopy(newGmd)
check(#O.R.shards == 1 and O.ready() == false and logged("LEDGER_GOS_LIMIT"),
    "開服時全服 GOS 系統數到 127：只開得下的、RECOVERY_REQUIRED（LEDGER_GOS_LIMIT），沒開的檔不動")
-- 其他 MOD 減少之後重開：GOS 上限不記進存檔，磁碟上的分片全部讀回、照常 READY
GOS.save()
SGlobalObjects.others = 5
boot(deepcopy(O.R.meta), true, true)
check(#O.R.shards == 2 and O.ready() == true and records() == 30, "GOS 上限只擋那一場：減少其他 MOD 後重開，全部讀回、READY")
-- GOS 上限那一場：沒開的片，主檔原本記的片數與筆數照樣存回去
GOS.disk = deepcopy(files)
SGlobalObjects.others = 125
boot(deepcopy(fullMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and O.R.meta.shardCount == 2 and O.R.meta.sizes[2] ~= nil and O.R.meta.sizes[2][1] == 10,
    "GOS 上限那一場：沒開的第 2 片，主檔記的片數與筆數照樣留著")
-- GOS 上限＋開得了的第 1 片被截空：照樣認得出來，而且記進存檔（不是只擋這一場）
GOS.disk = deepcopy(files); GOS.disk[NAME .. "1"] = {}
boot(deepcopy(fullMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and logged("LEDGER_RECORDS_MISSING"), "GOS 上限＋第 1 片被截空：LEDGER_RECORDS_MISSING")
GOS.save()
SGlobalObjects.others = 5
boot(deepcopy(O.R.meta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and O.R.status == "RECOVERY_REQUIRED", "其他 MOD 減少後重開：照樣 RECOVERY_REQUIRED")
-- 合法的刪除不誤判：主檔沒寫成（較舊）、分片裡少了一筆其他項目（車主活動被清掉，沒有 bump），sentinel 同 revision
GOS.disk = deepcopy(files); GOS.disk[NAME .. "1"].data.ownerActivity.filler = nil
boot(deepcopy(fullMeta), true, true); gmd = deepcopy(newGmd)
check(O.ready() == true, "主檔較舊、分片少了一筆合法刪除的其他項目：READY")
-- 版本回退：不認得 sizes 的舊版跑過一陣子（只推進 revision、留下過期的 sizes），期間第 1 片合法地刪到空，再升回來：不誤判
local rolled = deepcopy(fullMeta)
rolled.ledgerRevision = rolled.ledgerRevision + 3
GOS.disk = deepcopy(files); GOS.disk[NAME .. "1"] = { data = {} }
boot(deepcopy(rolled), true, true); gmd = deepcopy(newGmd)
check(O.ready() == true, "主檔記有資料的片合法地刪到空（檔讀得進來）：READY")
GOS.disk[NAME .. "1"] = {}
boot(deepcopy(rolled), true, true); gmd = deepcopy(newGmd)
check(O.ready() == false and logged("LEDGER_RECORDS_MISSING"), "對照：同一片的檔讀不進來（截空）：RECOVERY_REQUIRED")
O.SHARD_LIMITS.records = lim
end)() end
GOS.mode("flat");

(function()
out("情境 16c：查檔的防護——查不了、查檔說沒有卻讀得到、擴片撞到開服後才出現的片")
GOS.mode("split")
local NAME, lim = "MinidoracatVehicleManagerOwnership_", O.SHARD_LIMITS.entries
O.SHARD_LIMITS.entries = 1
boot()
check(O.ready() == true, "16c 前置：新世界 READY")
O.mapSet("quotaOverrides", "user1", 9); O.bump(nil)
GOS.save()
local meta1, gmd1 = deepcopy(O.R.meta), deepcopy(gmd) -- 只有第 1 片時的主檔與 sentinel
for i = 2, 3 do O.mapSet("quotaOverrides", "user" .. i, 9) end
O.bump(nil)
GOS.save()
local meta3, gmd3, files = deepcopy(O.R.meta), deepcopy(gmd), deepcopy(GOS.disk)
-- 42.23 RC1／RC2 擋查檔時，直接呼叫的舊版（0.17.1 以前）第一場存過資料，下一場就判成掉資料
boot(deepcopy(meta3), true, true); gmd = deepcopy(gmd3)
check(O.ready() == true and #O.R.shards == 3, "存過資料再重開：3 片、READY")
check(GOS.live[NAME .. "4"] == nil and SGlobalObjects.getSystemCount() == SGlobalObjects.others + 4, "沒有檔的第 4 片只查不註冊：不佔全服 GOS 名額")
-- 主檔記有資料的片：查檔說沒有、正式開時讀得到，不能被查檔結果蓋過
GOS.lie[NAME .. "2"] = false
boot(deepcopy(meta3), true, true); gmd = deepcopy(gmd3)
check(O.ready() == true and O.R.meta.recovery == nil and O.state().quotaOverrides.user2 == 9, "查檔說沒有、正式開讀得到：READY、資料在")
GOS.lie = {}
-- 主檔較舊（只記 1 片）、開服時磁碟上只有第 1 片；之後才出現第 2、3 片（例：執行中還原備份）：要開第 2 片時檔在，不能當新片用
GOS.disk = { [NAME .. "1"] = deepcopy(files[NAME .. "1"]) }
boot(deepcopy(meta1), true, true); gmd = deepcopy(gmd1)
check(O.ready() == true and #O.R.shards == 1, "16c 前置：開服只有第 1 片")
GOS.disk[NAME .. "2"], GOS.disk[NAME .. "3"] = deepcopy(files[NAME .. "2"]), deepcopy(files[NAME .. "3"])
O.mapSet("quotaOverrides", "user4", 9)
O.mapSet("quotaOverrides", "user5", 9)
local nRec = 0
for _, l in ipairs(logLines) do if l:find("\tRECOVERY_REQUIRED\t", 1, true) then nRec = nRec + 1 end end
check(O.ready() == false and O.R.meta.recovery == "LEDGER_SHARD_MISSING" and nRec == 1
    and gmd.MinidoracatVehicleManagerSentinel.recovery == "LEDGER_SHARD_MISSING",
    "擴片撞到開服後才出現的第 2 片：RECOVERY_REQUIRED，主檔與 sentinel 都記下；同一筆操作再寫不重記")
GOS.save()
check(GOS.live[NAME .. "2"] == nil and GOS.disk[NAME .. "2"].data.quotaOverrides.user2 == 9 and O.R.shards[1].data.quotaOverrides.user4 == 9
    and O.R.shards[1].data.quotaOverrides.user5 == 9, "第 2 片沒被註冊、原內容不動；這筆操作照樣做完，放進第 1 片（中途拒絕會留下半筆）")
-- 擴片那一刻查檔說沒有、註冊時卻讀到第 2 片：同樣當撞檔，已註冊的第 2 片照原樣存回、不放新項目
GOS.disk = deepcopy(files)
GOS.lie = { [NAME .. "2"] = false, [NAME .. "3"] = false }
boot(deepcopy(meta1), true, true); gmd = deepcopy(gmd1)
check(O.ready() == true and #O.R.shards == 1 and GOS.live[NAME .. "2"] == nil, "16c 前置：開服只開第 1 片")
O.mapSet("quotaOverrides", "user4", 9)
check(O.ready() == false and O.R.meta.recovery == "LEDGER_SHARD_MISSING" and O.R.shards[2] == nil and O.R.meta.sizes[2] == nil
    and GOS.live[NAME .. "2"] == nil and O.R.shardFacts[2].state == "unknown",
    "擴片時查檔說沒有、讀檔卻讀到第 2 片：RECOVERY_REQUIRED，不註冊、帳本不用這片")
GOS.lie = {}
GOS.save()
check(GOS.same(GOS.disk[NAME .. "2"], files[NAME .. "2"]) and O.R.shards[1].data.quotaOverrides.user4 == 9,
    "第 2 片原檔不動；這一筆放進第 1 片")
-- 擴片那一刻查不了（第 2 片其實在磁碟上、被截空）：不開這片（開了存檔會蓋掉），這一場 RECOVERY、不記進存檔；這一筆照樣做完
GOS.disk = { [NAME .. "1"] = deepcopy(files[NAME .. "1"]) }
boot(deepcopy(meta1), true, true); gmd = deepcopy(gmd1)
check(O.ready() == true and #O.R.shards == 1, "16c 前置：開服只有第 1 片")
GOS.disk[NAME .. "2"], GOS.lie[NAME .. "2"] = {}, "nil"
O.mapSet("quotaOverrides", "user4", 9)
O.mapSet("quotaOverrides", "user5", 9)
nRec = 0
for _, l in ipairs(logLines) do if l:find("\tRECOVERY_REQUIRED\t", 1, true) then nRec = nRec + 1 end end
check(O.ready() == false and GOS.why("LEDGER_CHECK_UNAVAILABLE") and nRec == 1 and GOS.live[NAME .. "2"] == nil
    and O.R.meta.recovery == nil and gmd.MinidoracatVehicleManagerSentinel.recovery == nil
    and O.R.shards[1].data.quotaOverrides.user4 == 9 and O.R.shards[1].data.quotaOverrides.user5 == 9,
    "擴片時查不了：第 2 片不註冊，RECOVERY_REQUIRED（LEDGER_CHECK_UNAVAILABLE）不記進存檔、不重記；兩筆都放進第 1 片")
GOS.save()
GOS.lie = {}
check(next(GOS.disk[NAME .. "2"]) == nil, "存檔不碰第 2 片（截空的檔原樣留著）")
boot(deepcopy(O.R.meta), true, true); gmd = deepcopy(gmd1)
check(O.ready() == false and O.R.loadFault == "LEDGER_RECORDS_MISSING" and O.state().quotaOverrides.user5 == 9,
    "查得了之後重開：截空的第 2 片被認出（LEDGER_RECORDS_MISSING），第 1 片的資料都在")
-- 查不了哪些檔在：函式不在、回 nil、回的不是布林，或主檔剛由引擎讀進來查檔卻說沒有。不能當成每片都沒有：
-- 舊世界照開主檔記的片（車照樣受保護），這一場 RECOVERY、不記進存檔；新世界不建帳本（不寫主檔與第 1 片，留著「主檔不在」的證據）
local MAINF = "MinidoracatVehicleManagerOwnership"
for _, how in ipairs({ "missing", "nil", "str", "false" }) do
    GOS.disk = deepcopy(files)
    if how == "missing" then checkSaveFileExists = nil
    elseif how == "false" then GOS.lie[MAINF] = false
    else GOS.lie[MAINF] = how end
    boot(deepcopy(meta3), true, true); gmd = deepcopy(gmd3)
    check(O.ready() == false and GOS.why("LEDGER_CHECK_UNAVAILABLE") and #O.R.shards == 3 and O.state().quotaOverrides.user3 == 9
        and O.R.meta.recovery == nil and gmd.MinidoracatVehicleManagerSentinel.recovery == nil,
        "查不了（" .. how .. "）：主檔記的 3 片照開，RECOVERY_REQUIRED、不記進主檔與 sentinel")
    checkSaveFileExists, GOS.lie = GOS.check, {}
end
checkSaveFileExists = nil
GOS.disk = { [NAME .. "2"] = deepcopy(files[NAME .. "2"]) }
boot(nil, false, true)
check(O.state() == nil and next(GOS.live) == nil and O.Ledger.instance.state == nil and GOS.why("ledger NOT LOADED"),
    "查不了、沒有主檔：不建帳本、不開第 1 片、主檔不寫 state")
check(cmd(player("recover"), "adminList").reason == "RECOVERY_REQUIRED", "未能讀取存檔不誤報帳號被保留")
checkSaveFileExists = GOS.check
boot(nil, false, true)
check(O.ready() == false and O.R.loadFault == "LEDGER_MAIN_MISSING", "查得了之後重開：照樣認出主檔不在而分片在")
-- 掃到一半才查不了：之前查到的照用，之後的不當成沒有
GOS.disk = { [NAME .. "1"] = deepcopy(files[NAME .. "1"]), [NAME .. "2"] = deepcopy(files[NAME .. "2"]) }
GOS.lie[NAME .. "2"] = "nil"
boot(nil, false, true)
check(O.state() == nil and next(GOS.live) == nil and GOS.why("ledger NOT LOADED"), "沒有主檔、查到第 2 片才查不了：不建帳本")
GOS.disk = deepcopy(files)
GOS.lie = { [NAME .. "3"] = "nil" }
boot(deepcopy(meta1), true, true); gmd = deepcopy(gmd1)
check(O.ready() == false and GOS.why("LEDGER_CHECK_UNAVAILABLE") and #O.R.shards == 2 and O.R.loadFault == nil
    and O.R.meta.recovery == nil and gmd.MinidoracatVehicleManagerSentinel.recovery == nil,
    "主檔只記 1 片、第 3 片查不了：不當成沒有第 3 片照常 READY；這一場 RECOVERY、不記進存檔")
GOS.lie = { [NAME .. "2"] = "nil" }
boot(deepcopy(meta1), true, true); gmd = deepcopy(gmd1)
check(O.ready() == false and #O.R.shards == 1 and O.R.loadFault == nil and O.R.meta.recovery == nil,
    "第 2 片查不了（第 3 片在）：不把查不了的那片判成缺洞記進存檔")
-- 第 2 片查不了、主檔記的第 3 片被截空（主檔記它 0 筆）：沒掃到的片讀不進來要再問，確定在＝掉資料，記進存檔
local meta3e = deepcopy(meta3)
meta3e.sizes[3] = { 0, 0 }
GOS.disk[NAME .. "3"] = {}
GOS.lie = { [NAME .. "2"] = "nil" }
boot(deepcopy(meta3e), true, true); gmd = deepcopy(gmd3)
check(O.ready() == false and O.R.loadFault == "LEDGER_RECORDS_MISSING" and O.R.meta.recovery == "LEDGER_RECORDS_MISSING"
    and gmd.MinidoracatVehicleManagerSentinel.recovery == "LEDGER_RECORDS_MISSING",
    "掃描停在第 2 片、主檔記的第 3 片截空：再問確定在，判掉資料並記進主檔與 sentinel")
GOS.save()
GOS.lie = {}
boot(deepcopy(O.R.meta), true, true)
check(O.ready() == false and O.R.meta.recovery == "LEDGER_RECORDS_MISSING" and O.R.loadFault == "LEDGER_RECORDS_MISSING"
    and O.R.shards[3] == nil and next(GOS.disk[NAME .. "3"]) == nil,
    "存檔重開：截空的第 3 片沒被寫成空片，照樣認出，記號也在")
-- 對照：同樣停在第 2 片，主檔記的第 3 片其實沒有檔（再問回 false 或查不了）：不判掉資料，只是這一場查不了
for _, again in ipairs({ false, "nil" }) do
    GOS.disk = deepcopy(files)
    GOS.disk[NAME .. "3"] = nil
    GOS.lie = { [NAME .. "2"] = "nil", [NAME .. "3"] = again }
    boot(deepcopy(meta3e), true, true); gmd = deepcopy(gmd3)
    check(O.ready() == false and GOS.why("LEDGER_CHECK_UNAVAILABLE") and O.R.loadFault == nil and O.R.meta.recovery == nil
        and gmd.MinidoracatVehicleManagerSentinel.recovery == nil,
        "停在第 2 片、主檔記 0 筆的第 3 片沒有檔（再問回 " .. tostring(again) .. "）：不判掉資料、不記進存檔")
end
-- 主檔剛載入、查檔卻說沒有：這一場查檔不可信，就算再問說第 3 片在也不記進存檔
GOS.disk = deepcopy(files)
GOS.disk[NAME .. "3"] = nil
GOS.lie = { [MAINF] = false, [NAME .. "3"] = true }
boot(deepcopy(meta3e), true, true); gmd = deepcopy(gmd3)
check(O.ready() == false and GOS.why("LEDGER_CHECK_UNAVAILABLE") and O.R.loadFault == nil and O.R.meta.recovery == nil
    and gmd.MinidoracatVehicleManagerSentinel.recovery == nil,
    "主檔查檔說沒有、再問說第 3 片在：不信，不判掉資料、不記進存檔")
GOS.lie = {}
-- 查不了檔又撞到 GOS 上限：沒開的片不知道在不在，不能判成掉資料記進存檔
GOS.disk = deepcopy(files)
checkSaveFileExists = nil
local others = SGlobalObjects.others
SGlobalObjects.others = 125
boot(deepcopy(meta3), true, true); gmd = deepcopy(gmd3)
check(O.ready() == false and #O.R.shards == 1 and O.R.loadFault == nil and O.R.meta.recovery == nil
    and gmd.MinidoracatVehicleManagerSentinel.recovery == nil, "查不了檔＋GOS 上限只開得了第 1 片：這一場 RECOVERY，不記進存檔")
SGlobalObjects.others = others
GOS.save()
checkSaveFileExists = GOS.check
boot(deepcopy(O.R.meta), true, true); gmd = deepcopy(gmd3)
check(O.ready() == true and #O.R.shards == 3 and O.state().quotaOverrides.user3 == 9, "查得了、GOS 夠之後重開：READY、資料都在")
-- 合法但沒有存檔鍵的 GOS 檔（引擎讀完、版本有效）：算有檔，讀不到 data＝掉資料。查檔刻意說沒有、主檔記 0 筆：只剩版本能證明檔在
GOS.disk = deepcopy(files)
GOS.disk[NAME .. "2"], GOS.validEmpty[NAME .. "2"] = {}, true
local meta3z = deepcopy(meta3)
meta3z.sizes[2] = { 0, 0 }
GOS.lie = { [NAME .. "2"] = false }
boot(deepcopy(meta3z), true, true); gmd = deepcopy(gmd3)
check(O.R.loadFault == "LEDGER_RECORDS_MISSING", "第 2 片查檔說沒有、註冊讀完卻沒有 data：檔在（看版本）、判掉資料，不是缺檔")
GOS.lie = {}
GOS.disk[NAME .. "3"] = nil
boot(deepcopy(meta1), true, true); gmd = deepcopy(gmd1)
check(O.R.loadFault == "LEDGER_RECORDS_MISSING", "主檔沒記到的第 2 片讀完卻沒有 data：判掉資料")
GOS.validEmpty = {}
-- 主檔不在、分片中間又缺一片：先報主檔不在
GOS.disk = { [NAME .. "1"] = deepcopy(files[NAME .. "1"]), [NAME .. "3"] = deepcopy(files[NAME .. "3"]) }
boot(nil, false, true)
check(O.R.loadFault == "LEDGER_MAIN_MISSING", "主檔不在＋中間缺片：LEDGER_MAIN_MISSING 優先")
GOS.disk = deepcopy(files)
boot(deepcopy(meta3), true, true); gmd = deepcopy(gmd3)
check(O.ready() == true and #O.R.shards == 3 and O.state().quotaOverrides.user3 == 9, "查得了之後重開：READY、資料都在")
-- 接手的片（只讀一次、newSystem 接手）改 1 筆、存檔重開讀回新值
O.mapSet("quotaOverrides", "user2", 5); O.bump(nil)
GOS.save()
boot(deepcopy(O.R.meta), true, true)
check(O.ready() == true and O.state().quotaOverrides.user2 == 5 and O.R.where.quotaOverrides.user2 == 2
    and SGlobalObjects.getSystemCount() == SGlobalObjects.others + 4, "接手的片改 1 筆、存檔重開讀回新值，系統數不多")
-- 讀到一半掛掉、檔裡有全域物件、多了不認得的鍵或表：都不接手、不註冊，存檔後原檔不變，判掉資料；後面的片照樣讀
for _, how in ipairs({ "cut", "objects", "extraKey", "extraMap" }) do
    GOS.disk = deepcopy(files)
    if how == "cut" then GOS.cut[NAME .. "2"] = true
    elseif how == "objects" then GOS.objects[NAME .. "2"] = 1
    elseif how == "extraKey" then GOS.disk[NAME .. "2"].other = {}
    else GOS.disk[NAME .. "2"].data.someoneElse = {} end
    local before = deepcopy(GOS.disk[NAME .. "2"])
    boot(deepcopy(meta3), true, true); gmd = deepcopy(gmd3)
    check(O.ready() == false and O.R.loadFault == "LEDGER_RECORDS_MISSING" and O.R.shards[2] == nil and GOS.live[NAME .. "2"] == nil
        and O.R.shardFacts[2].state == "unreadable" and O.R.shardFacts[2].expected == 0 and O.state().quotaOverrides.user3 == 9
        and O.R.meta.sizes[2][2] == 1,
        "第 2 片不合格（" .. how .. "）：不註冊、記 unreadable，主檔記的筆數留著，第 3 片照樣讀進來")
    GOS.save()
    check(GOS.same(GOS.disk[NAME .. "2"], before), "第 2 片不合格（" .. how .. "）：存檔後原檔不變")
    GOS.cut, GOS.objects = {}, {}
end
-- 同鍵出現在兩片：帳本用前一片的，後一片照常接手、不刪來源，帳本鎖住
GOS.disk = deepcopy(files)
GOS.disk[NAME .. "3"].data.quotaOverrides.user1 = 7
boot(deepcopy(meta3), true, true); gmd = deepcopy(gmd3)
check(O.ready() == false and O.R.loadFault == "LEDGER_DUPLICATE_KEY" and O.R.shardFacts[3].state == "duplicate"
    and O.state().quotaOverrides.user1 == 9 and O.R.where.quotaOverrides.user1 == 1 and O.R.shards[3].data.quotaOverrides.user1 == 7,
    "同鍵在兩片：RECOVERY_REQUIRED（LEDGER_DUPLICATE_KEY），帳本用第 1 片的值")
GOS.save()
check(GOS.disk[NAME .. "3"].data.quotaOverrides.user1 == 7 and GOS.disk[NAME .. "3"].data.quotaOverrides.user3 == 9,
    "重複的鍵存檔後兩片都原樣留著")
-- 有缺口時不擴片、不補開缺的片號（第 2 片沒有檔，其他片都滿）
GOS.disk = deepcopy(files); GOS.disk[NAME .. "2"] = nil
boot(deepcopy(meta3), true, true); gmd = deepcopy(gmd3)
O.mapSet("quotaOverrides", "user9", 9)
check(O.R.shardFacts[2].state == "missing" and GOS.live[NAME .. "2"] == nil and GOS.live[NAME .. "4"] == nil
    and O.R.where.quotaOverrides.user9 ~= 2 and O.R.meta.shardCount == 3, "有缺口：不擴片、不開缺的第 2 片")
-- 離線補缺片：只有維護模式、只補確定缺檔的片，原片號、記 0 筆
check(O.restoreMissingShard(2) == false and O.R.shards[2] == nil, "不是離線維護：不補缺片")
O.maintenance = true
check(O.restoreMissingShard(1) == false and O.restoreMissingShard(2) == true and O.R.shards[2] ~= nil and O.R.meta.sizes[2][1] == 0
    and O.R.meta.sizes[2][2] == 0 and O.R.shardFacts[2].state == "new" and O.R.meta.shardCount == 3 and O.restoreMissingShard(2) == false,
    "離線補缺片：只補缺檔的第 2 片，原片號、0 筆，不重複補")
O.maintenance = nil
GOS.save()
check(GOS.disk[NAME .. "2"] ~= nil and next(GOS.disk[NAME .. "2"].data.quotaOverrides) == nil, "補的缺片存成空片")
O.SHARD_LIMITS.entries = lim
GOS.mode("flat")
end)();

out("情境 18／20／26：per-recipient stream、隱私、撤權 delta")
boot()
A, B = player("alice", 0, 0), player("bob", 1, 1)
local E = player("eve", 1, 1)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
cmd(A, "fleetSubscribe", {}, false); cmd(B, "fleetSubscribe", {}, false); cmd(E, "fleetSubscribe", {}, false)
ack = claim(A, car)
r = rec(ack.oid)
local aSnap = lastOf(A, "fleetDelta")
check(aSnap and aSnap.upserts[1].oid == r.oid and aSnap.upserts[1].epoch == r.epoch and aSnap.to == "alice", "owner 收到自己的列（含 epoch，to＝username）")
check(lastOf(E, "fleetDelta") == nil, "無關玩家收不到 delta")
cmd(E, "fleetResync", {}, false)
check(#lastOf(E, "fleetSnapshot").rows == 0, "未授權 recipient snapshot 0 列")
local eSeq = #outbox.eve
cmd(A, "addMember", { expectedOid = r.oid, username = "bob", actionBits = MVM.ACTIONS.PASSENGER })
local bRow = lastOf(B, "fleetDelta").upserts[1]
check(bRow and bRow.role == "MEMBER" and bRow.epoch == nil and bRow.grants == nil and bRow.lastKnownX == nil, "member 列不含 epoch／grants；無 TRACK 不給位置")
check(#outbox.eve == eSeq, "他人的 mutation 不推進無關者的 seq")
cmd(A, "addMember", { expectedOid = r.oid, username = "bob", actionBits = MVM.ACTIONS.PASSENGER + MVM.ACTIONS.TRACK })
check(lastOf(B, "fleetDelta").upserts[1].lastKnownX ~= nil, "有 TRACK 才給位置")
cmd(A, "removeMember", { expectedOid = r.oid, username = "bob" })
local rm = lastOf(B, "fleetDelta")
check(rm.removes[1] == r.oid and #rm.upserts == 0, "撤權者收到 removes")
local seqs = {}
for _, m in ipairs(outbox.alice) do if m.command == "fleetDelta" then seqs[#seqs + 1] = m.payload.seq end end
local mono = true
for i = 2, #seqs do if seqs[i] ~= seqs[i - 1] + 1 then mono = false end end
check(mono and #seqs >= 3, "owner stream seq 單調連續")
local broadcast = false
for _, box in pairs(outbox) do for _, m in ipairs(box) do if m.payload.to == nil then broadcast = true end end end
check(not broadcast, "每則 S2C 都帶 to（沒有全服廣播）")

out("情境 19／20／26：client 分桶、keyed replace、跳號 resync")
local serverIsClient = isClient
isClient = function() return true end -- client 以 MP 身分判斷 principal
require("MinidoracatVehicleManager_Client")
local Cl = MVM.Client
local snap = { to = "alice", streamId = "s1", seq = 0, rows = { { oid = "o1", role = "OWNER" } } }
MVM.clientReceive("fleetSnapshot", snap)
MVM.clientReceive("fleetSnapshot", snap)
local n = 0
for _ in pairs(Cl.buckets.alice.rows) do n = n + 1 end
check(n == 1, "同一快照重播兩次不增加列")
MVM.clientReceive("fleetSnapshot", { to = "bob", streamId = "s2", seq = 0, rows = { { oid = "o9" } } })
MVM.clientReceive("adminSnapshot", { to = "alice", id = "snap-a", part = 1, parts = 1, ok = true, rows = {}, migrationAvailable = true })
check(Cl.buckets.alice.migrationAvailable and #Cl.buckets.alice.admin == 0,
    "管理員快照保留 MVCK 來源可用狀態，沒有車輛列也能顯示匯入入口")
check(Cl.buckets.alice.rows.o9 == nil, "不同 username 分桶")
do -- 客戶端收到 sandboxSync：本機沙盒選項改值並投影到 SandboxVars；不是整數就不動
    local QN = "MinidoracatVehicleManager.ClaimsPerPlayer"
    MVM.clientReceive("sandboxSync", { to = "alice", claimsPerPlayer = 5, releaseDays = 40, parkedGuard = 3, guardSlots = 4 })
    local synced = SBOX.values[QN] == 5 and SB.ClaimsPerPlayer == 5 and SB.InactivityReleaseDays == 40
        and SB.ParkedGuard == 3 and SB.GuardSlotsPerPlayer == 4
    MVM.clientReceive("sandboxSync", { to = "alice", claimsPerPlayer = "9", parkedGuard = "1" })
    check(synced and SB.ClaimsPerPlayer == 5 and SB.ParkedGuard == 3,
        "客戶端收到 sandboxSync：名額、閒置天數、保全模式與名額 set＋toLua 更新本機沙盒，非整數忽略")
    SB.ClaimsPerPlayer, SB.InactivityReleaseDays, SB.ParkedGuard, SB.GuardSlotsPerPlayer, SBOX.values = 3, 0, 2, 1, {}
end
clientSent = {}
MVM.clientReceive("fleetDelta", { to = "alice", streamId = "s1", seq = 2, upserts = { { oid = "o2" } }, removes = {} })
check(Cl.buckets.alice.rows.o2 == nil and clientSent[1] and clientSent[1].command == "fleetResync", "跳號 → 丟棄並 resync")
MVM.clientReceive("fleetDelta", { to = "alice", streamId = "s1", seq = 1, upserts = { { oid = "o2" } }, removes = { "o1" } })
check(Cl.buckets.alice.rows.o2 and Cl.buckets.alice.rows.o1 == nil, "連續 seq 套用 upsert／remove")
do -- 失敗通知：有譯文顯示譯文；沒有譯文用不帶代碼的通用說明，代碼只進客戶端 log
    local halo, realGetText = nil, getText
    HaloTextHelper.addBadText = function(_, t) halo = t end
    getText = function(key, ...) if key == "IGUI_MVM_Reason_TOO_FAR" then return "walk over" end return realGetText(key, ...) end
    MVM.clientReceive("mutationAck", { to = "alice", requestId = "r-far", ok = false, reason = "TOO_FAR" })
    check(halo == "walk over", "失敗通知顯示原因譯文，不是原始代碼")
    local logged, realLog = {}, MVM.log
    MVM.log = function(msg) logged[#logged + 1] = tostring(msg) end
    MVM.clientReceive("mutationAck", { to = "alice", requestId = "r-gone", ok = false, reason = "NO_SUCH_RECORD" })
    local codeLogged = false
    for _, l in ipairs(logged) do if l:find("NO_SUCH_RECORD", 1, true) then codeLogged = true end end
    MVM.log = realLog
    check(halo == "IGUI_MVM_Failed" and codeLogged, "沒有譯文的原因退回不帶代碼的通用說明，代碼只寫進客戶端 log")
    getText, HaloTextHelper.addBadText = realGetText, function() end
end
do -- 伺服器會回給玩家的每個原因碼，四語都有 IGUI_MVM_Reason_*（從程式掃出來，不靠手列清單；目前 47 個）
    local function readAll(path)
        local fh = assert(io.open(path, "rb"))
        local s = fh:read("a")
        fh:close()
        return s
    end
    local codes, n = {}, 0
    local function add(text, pattern)
        for c in text:gmatch(pattern) do
            if not codes[c] then codes[c], n = true, n + 1 end
        end
    end
    local srv = readAll(MEDIA .. "/server/MinidoracatVehicleManager_Server.lua")
    for _, p in ipairs({ 'fail%("([A-Z_]+)"', 'return "([A-Z_]+)"', 'return nil, "([A-Z_]+)"', 'return nil, nil, "([A-Z_]+)"',
        'ok = false, reason = "([A-Z_]+)"', 'fail%([^)]- and "([A-Z_]+)" or [%w_]+%)' }) do add(srv, p) end
    add(readAll(MEDIA .. "/server/MinidoracatVehicleManager_PaidSlots.lua"), 'fail%("([A-Z_]+)"')
    add(readAll(MEDIA .. "/server/MinidoracatVehicleManager_Migration.lua"), 'return false, "([A-Z_]+)"')
    -- 帳本：只有載入判定與綁定前置條件的回傳會進 mutationAck（其他是 enforcement 或 lookup 結果）
    local os = readAll(MEDIA .. "/server/MinidoracatVehicleManager_OwnershipSystem.lua")
    for _, fn in ipairs({ "O%.ready%(%)", "O%.claimBlocked%(owner%)", "O%.roomHolder%(vehicle, recs%)" }) do
        local body = assert(os:match("function " .. fn .. "(.-)\nend\n"), fn)
        add(body, 'return false, "([A-Z_]+)"')
        add(body, 'return "([A-Z_]+)"')
    end
    local missing = {}
    for _, lang in ipairs({ "CH", "CN", "EN", "JP" }) do
        local json = readAll(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json")
        for c in pairs(codes) do
            if not json:find('"IGUI_MVM_Reason_' .. c .. '": "', 1, true) then missing[#missing + 1] = lang .. ":" .. c end
        end
    end
    check(n >= 47 and codes.NOT_CLAIMABLE_TOWED and codes.RECIPIENT_QUOTA and codes.INVALID_PLAN and #missing == 0,
        "伺服器回給玩家的原因碼（" .. n .. " 個）四語都有 IGUI_MVM_Reason_*" .. (#missing > 0 and (" 缺 " .. table.concat(missing, " ")) or ""))
end
do
    local who = getSpecificPlayer(0):getUsername()
    MVM.clientReceive("fleetSnapshot", { to = who, streamId = "first", rows = { { oid = "private" } } })
    Cl.pending.prior = function() error("stale callback") end
    MVM.clientReceive("mutationAck", { to = who, ok = false, reason = "IDENTITY_UNVERIFIED", identityDenied = true })
    check(Cl.buckets[who].denied and not Cl.buckets[who].rows.private and not Cl.pending.prior and not Cl.buckets[who].streamId,
        "拒絕登入名：撤回舊快照和待回覆動作")
    MVM.clientReceive("fleetSnapshot", { to = who, streamId = "fresh", rows = {} })
    check(not Cl.buckets[who].denied and Cl.buckets[who].streamId == "fresh", "解除保留後可重新收到車隊")
end
MVM.clientReceive("mutationAck", { to = "alice", requestId = "r", ok = false, reason = "PROTOCOL_MISMATCH" })
clientSent = {}
Cl.request(getSpecificPlayer(0), "reportLost", { expectedOid = "o2" })
check(#clientSent == 0, "收到 PROTOCOL_MISMATCH 後 client 停止送 mutation")
do -- 越權狀態（client）＋車上容器依權限開放（ClientGuards 包 BaseVehicle.canAccessContainer 的方法表）
    online = {}
    local me = player("carl", 1, 1)
    function me:isLocalPlayer() return self.remote ~= true end
    function me:getRole() return { hasCapability = function(_, cap) return me.admin == true and cap == "ManipulateVehicle" end } end
    local dirty = 0
    ISInventoryPage = { dirtyUI = function() dirty = dirty + 1 end }
    ISTimedActionQueue = { add = function() end, addAfter = function() end }
    for _, n in ipairs({ "ISEnterVehicle", "ISSwitchVehicleSeat", "ISAttachTrailerToVehicle", "ISDetachTrailerFromVehicle", "ISConfigHeadlight" }) do
        _G[n] = { isValid = function() return true end }
    end
    local vanilla = { canAccessContainer = function(v) return v.vanillaNo ~= true end }
    BaseVehicle = { class = "BaseVehicleClass" }
    __classmetatables = { BaseVehicleClass = { __index = vanilla } }
    assert(loadfile(MEDIA .. "/client/MinidoracatVehicleManager_ClientGuards.lua"))()
    local access = vanilla.canAccessContainer
    -- 零件：兩個座位（容器座號 0、1）、置物箱、車斗、MOD 貨箱、油箱（有 script 容器但不是物品容器）
    local ids = { "Engine", "SeatFrontLeft", "SeatFrontRight", "GloveBox", "TruckBed", "ModCargoBox", "GasTank" }
    local spec = { SeatFrontLeft = 0, SeatFrontRight = 1, GloveBox = -1, TruckBed = -1, ModCargoBox = -1 }
    local function car4(id)
        local v = vehicle(id, 900 + id, 9900 + id, "Base.PickUp", 1, 1, ids)
        for pid, seat in pairs(spec) do
            v.parts[pid].getItemContainer = function() return {} end
            v.parts[pid].getContainerSeatNumber = function() return seat end
        end
        v.parts.GasTank.getItemContainer = function() return nil end
        v.parts.GasTank.getContainerSeatNumber = function() return -1 end
        local count = v.getPartCount
        v.scans = 0
        function v:getPartCount() self.scans = self.scans + 1; return count(self) end
        return v
    end
    local function idx(v, pid) for i, pt in ipairs(v.order) do if pt.id == pid then return i - 1 end end end
    local function can(v, pid, who) return access(v, idx(v, pid), who or me) end
    local free, bound = car4(41), car4(42)
    rawset(bound.parts.Engine.md, "MinidoracatVehicleManager", { oid = "oS" })
    check(MVM.containerAction(bound.parts.SeatFrontRight) == "PASSENGER" and MVM.containerAction(bound.parts.GloveBox) == "PASSENGER"
        and MVM.containerAction(bound.parts.TruckBed) == "CARGO" and MVM.containerAction(bound.parts.ModCargoBox) == "CARGO"
        and MVM.containerAction(bound.parts.GasTank) == nil, "容器對應：座位／置物箱→PASSENGER、其餘物品容器→CARGO、非物品容器不管")
    check(can(free, "TruckBed") and can(free, "SeatFrontRight"), "未綁定的車：容器照原版開放")
    check(not can(bound, "TruckBed") and not can(bound, "ModCargoBox") and not can(bound, "SeatFrontRight")
        and not can(bound, "GloveBox") and can(bound, "GasTank"), "他人的車：物品容器都不列出，油箱照原版")
    -- 坐在車上的人：自己的座位一律列得出來（否則原版物品欄每幀丟錯誤），其他容器照權限；配鑰匙排入時就擋
    bound.seats[1], me.vehicle = me, bound
    check(can(bound, "SeatFrontRight") and not can(bound, "SeatFrontLeft") and not can(bound, "GloveBox") and not can(bound, "TruckBed"),
        "沒權限的人坐在車上：只有自己坐的座位列得出來，別的座位、置物箱與後車廂照樣不列")
    local lastHot
    local function hot(job)
        lastHot = { character = me, anycar = job and { job = job } or nil }
        return ISHotwireVehicle.isValid(lastHot)
    end
    check(hot("make") == false and lastHot._mvmText == "IGUI_MVM_KeyOwnerOnly" and hot("other") == false and hot("unwire") == true and hot(nil) == true,
        "客戶端：別人的車配鑰匙排入時就擋並說只有車主能配，熱線與拆除短接交給伺服器")
    bound.seats[1], me.vehicle = nil, nil
    check(not can(bound, "SeatFrontRight"), "下車後：座位照權限不列出")
    local remote = player("dora", 1, 1)
    function remote:isLocalPlayer() return false end
    check(can(bound, "TruckBed", remote), "只管本機玩家：別人的角色照原版")
    MVM.clientReceive("fleetSnapshot", { to = "carl", streamId = "k1", seq = 0,
        rows = { { oid = "oS", role = "MEMBER", state = "ACTIVE", myBits = MVM.ACTIONS.PASSENGER } } })
    check(can(bound, "SeatFrontRight") and can(bound, "GloveBox") and not can(bound, "TruckBed") and not can(bound, "ModCargoBox"),
        "只有搭乘：座位與置物箱可用，後車廂與 MOD 貨箱不列出")
    local d0 = dirty
    MVM.clientReceive("fleetDelta", { to = "carl", streamId = "k1", seq = 1, removes = {},
        upserts = { { oid = "oS", role = "MEMBER", state = "ACTIVE", myBits = MVM.ACTIONS.PASSENGER + MVM.ACTIONS.CARGO } } })
    check(dirty > d0 and can(bound, "TruckBed") and can(bound, "ModCargoBox"), "補上後車廂權限：重列物品欄，貨箱可用")
    MVM.clientReceive("fleetDelta", { to = "carl", streamId = "k1", seq = 2, removes = {},
        upserts = { { oid = "oS", role = "OWNER", state = "ACTIVE", grants = {} } } })
    bound.vanillaNo = true
    check(not can(bound, "TruckBed"), "原版 test 不給（門關著、距離）時照原版拒絕")
    bound.vanillaNo = nil
    check(can(bound, "TruckBed") and can(bound, "SeatFrontRight"), "車主：全部可用")
    bound.seats[1], me.vehicle = me, bound
    check(hot("make") == true, "客戶端：車主配鑰匙不擋")
    bound.seats[1], me.vehicle = nil, nil
    MVM.clientReceive("fleetDelta", { to = "carl", streamId = "k1", seq = 3, removes = { "oS" }, upserts = {} })
    check(MVM.protectedText(me) == "IGUI_MVM_Protected", "一般玩家被擋：只說受車主保護")
    check(MVM.protectedText(me, "dora", "CARGO") == "IGUI_MVM_ProtectedNeed(dora,IGUI_MVM_ActionShort_CARGO)"
        and MVM.protectedText(me, "dora", nil) == "IGUI_MVM_ProtectedOwner(dora)"
        and MVM.protectedText(me, "dora", "MANAGE") == "IGUI_MVM_ProtectedOwner(dora)"
        and MVM.protectedText(me, nil, "CARGO") == "IGUI_MVM_Protected",
        "被擋提示：知道車主與可分享的權限寫兩者、只知道車主（或要管理）只寫車主、不知道車主用舊句")
    me.admin = true
    check(not can(bound, "TruckBed") and MVM.protectedText(me) == "IGUI_MVM_ProtectedAdmin",
        "管理員越權關閉：一樣不列出，提示多一句去管理頁開啟越權")
    check(MVM.protectedText(me, "dora", "CARGO") == "IGUI_MVM_ProtectedNeed(dora,IGUI_MVM_ActionShort_CARGO)\nIGUI_MVM_Protected_AdminHint",
        "管理員越權關閉、知道車主：主句後接一行去管理頁開啟越權")
    bound.seats[1], me.vehicle = me, bound
    check(hot("make") == false and lastHot._mvmText == nil, "客戶端：沒開越權的管理員配鑰匙被擋，提示照舊是開啟越權")
    bound.seats[1], me.vehicle = nil, nil
    d0 = dirty
    MVM.clientReceive("adminSnapshot", { to = "carl", id = "snap-c", part = 1, parts = 1, ok = true, rows = {}, players = {}, override = true })
    check(MVM.clientOverride(0) and dirty > d0 and can(bound, "TruckBed") and MVM.clientCanUse(me, bound, "DRIVE"),
        "越權中（adminSnapshot）：容器與動作都放行、重列物品欄")
    Cl.buckets.carl.denied = "IDENTITY_UNVERIFIED"
    check(not MVM.clientIsAdmin(me) and not MVM.clientOverride(0) and not MVM.clientCanUse(me, bound, "MANAGE"),
        "停用登入名不沿用原先管理員選單與越權狀態")
    do
        local real = getText
        getText = function(key, ...) if key:find("^IGUI_MVM_Reason_") then return "T:" .. key end return real(key, ...) end
        for _, reason in ipairs({ "IDENTITY_UNVERIFIED", "RECOVERY_REQUIRED", "NOT_READY" }) do
            Cl.buckets.carl.denied = reason
            local entry = { character = me, vehicle = bound, seat = 0 }
            check(not ISEnterVehicle.isValid(entry) and entry._mvmText == "T:IGUI_MVM_Reason_" .. reason,
                "駕駛受阻提示實際帳號或帳本狀態：" .. reason)
            bound.seats[1], me.vehicle = me, bound
            check(not hot("make") and lastHot._mvmText == "T:IGUI_MVM_Reason_" .. reason,
                "配鑰匙受阻不誤報車主資格：" .. reason)
            bound.seats[1], me.vehicle = nil, nil
        end
        getText = real
    end
    Cl.buckets.carl.denied = false
    local toast
    HaloTextHelper.addBadText = function(_, t) toast = t end
    HaloTextHelper.addGoodText = HaloTextHelper.addBadText
    MVM.clientReceive("mutationAck", { to = "carl", requestId = "r-ov", requestKind = "setAdminOverride", ok = true, enabled = false })
    check(not MVM.clientOverride(0) and toast == "IGUI_MVM_Override_OffToast" and not can(bound, "TruckBed"),
        "關閉越權（ACK）：跳通知，容器回到不列出")
    HaloTextHelper.addBadText, HaloTextHelper.addGoodText = function() end, function() end
    MVM.clientReceive("mutationAck", { to = "carl", requestId = "r-ov2", requestKind = "setAdminOverride", ok = true, enabled = true })
    me.admin = false
    check(not MVM.clientOverride(0) and not can(bound, "TruckBed"), "撤銷管理員角色：舊越權 ACK 不得繼續開別人的容器")
    d0 = dirty
    fire("RefreshCheats")
    check(not Cl.buckets.carl.adminOverride and dirty > d0, "收到角色更新事件：清掉越權快取並重列物品欄")
    -- 見證快取：同一秒內問多個容器只掃一次零件，過了 1 秒才重掃
    local s0 = bound.scans
    for _ = 1, 5 do can(bound, "TruckBed"); can(bound, "GloveBox") end
    local once = bound.scans - s0
    nowMs = nowMs + 1100
    can(bound, "TruckBed")
    check(once <= 1 and bound.scans - s0 == once + 1, "見證快取：1 秒內多次查詢只掃一次零件，逾時才重掃")
    -- 公開分享：陌生人的客戶端靠公開表（快照 pub、publicDelta）知道能用哪些動作；撤權後回到他人的車
    me.admin = nil
    MVM.clientReceive("fleetSnapshot", { to = "carl", streamId = "k2", seq = 0, rows = {}, pub = { oS = MVM.ACTIONS.PASSENGER } })
    local pubOk, pubWhy = MVM.clientCanUse(me, bound, "PASSENGER")
    check(pubOk and pubWhy == "PUBLIC" and can(bound, "SeatFrontRight") and not can(bound, "TruckBed")
        and not MVM.clientCanUse(me, bound, "DRIVE") and MVM.clientProjection(0, bound).publicBits == MVM.ACTIONS.PASSENGER,
        "公開搭乘：陌生人可用座位與置物箱，後車廂與駕駛照擋")
    MVM.clientReceive("publicDelta", { to = "carl", oid = "oS", bits = MVM.ACTIONS.DRIVE + MVM.ACTIONS.CARGO })
    check(can(bound, "TruckBed") and MVM.clientCanUse(me, bound, "DRIVE") and MVM.clientCanUse(me, bound, "PASSENGER"),
        "publicDelta 改公開內容：立即生效（駕駛含搭乘）")
    MVM.clientReceive("publicDelta", { to = "carl", oid = "oS", bits = 0 })
    check(not can(bound, "SeatFrontRight") and Cl.buckets.carl.pub.oS == nil and not MVM.clientCanUse(me, bound, "PASSENGER"),
        "公開關閉：回到他人的車")
    me.admin = nil
    ISInventoryPage, ISTimedActionQueue, BaseVehicle, __classmetatables = nil, nil, nil, nil
    for _, n in ipairs({ "ISEnterVehicle", "ISSwitchVehicleSeat", "ISAttachTrailerToVehicle", "ISDetachTrailerFromVehicle", "ISConfigHeadlight" }) do _G[n] = nil end
end
isClient = serverIsClient

out("情境 25／31：reportLost finalize／cancel、inactivity")
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
r = rec(ack.oid)
check(cmd(A, "reportLost", { expectedOid = r.oid }).ok and r.recordState == "PENDING_RELEASE", "reportLost → PENDING_RELEASE")
O.canUse(player("bob", 1, 1), car, "DRIVE")
check(r.recordState == "ACTIVE", "期間觀測到車 → 取消回 ACTIVE（lookup 觸發）")
cmd(A, "reportLost", { expectedOid = r.oid })
world[1], vehicleList = nil, {}
nowMs = nowMs + 23 * 3600000
O.maintain(true, nil)
check(r.recordState == "PENDING_RELEASE", "未到 ReleaseFinalizeHours 維持 PENDING_RELEASE")
nowMs = nowMs + 2 * 3600000
O.maintain(true, nil)
check(r.recordState == "RELEASED" and O.quotaUsed("alice") == 0, "到期未觀測 → RELEASED 釋放 quota")
O.mapSet("identityBindings", "alice", { reserved = true })
nowMs = nowMs + 15 * 86400000
O.maintain(true, nil)
check(rec(r.oid) == nil, "tombstone 保留期到 → 清除")
O.state().identityBindings.alice.reserved = false
-- cancelRelease
car = vehicle(2, 102, 5002, "Base.CarNormal", 1, 1)
ack = claim(A, car)
r = rec(ack.oid)
cmd(A, "reportLost", { expectedOid = r.oid })
check(cmd(A, "cancelRelease", { expectedOid = r.oid }).ok and r.recordState == "ACTIVE", "cancelRelease → ACTIVE")
do -- 閒置釋放：車主最後在線超過天數 → 車直接解除綁定；在線時每分鐘刷新；伺服器停機的時間不算（主 chunk 區域變數已滿，用區塊）
SB.InactivityReleaseDays = 10
local function running(days) -- 伺服器一直在跑：上一次維護在一分鐘前
    nowMs = nowMs + days * 86400000
    O.state().lastMaintAtMs = nowMs - 60000
    O.maintain(true, nil)
end
online = {}
O.state().ownerActivity.alice.lastSuccessfulLoginAtMs = nowMs
running(9)
check(r.recordState == "ACTIVE", "離線未滿天數：照常保護")
online = { A }
S.minute()
online = {}
running(9)
check(r.recordState == "ACTIVE", "在線時每分鐘刷新最後在線：從下線起重新算")
running(2)
check(r.recordState == "RELEASED" and O.quotaUsed("alice") == 0, "離線超過天數：直接解除綁定、釋放名額")
car = vehicle(3, 103, 5003, "Base.CarNormal", 1, 1)
r = rec(claim(A, car).oid)
O.state().ownerActivity.alice.lastSuccessfulLoginAtMs = nowMs
O.state().lastMaintAtMs = nowMs
nowMs = nowMs + 20 * 86400000
O.maintain(true, nil)
check(r.recordState == "ACTIVE" and O.state().ownerActivity.alice.lastSuccessfulLoginAtMs == nowMs,
    "伺服器停機 20 天（兩次維護相隔很久）：停機時間不算，最後在線一起往後移")
SB.InactivityReleaseDays = 0
running(400)
check(r.recordState == "ACTIVE", "天數 0：關閉，不釋放")
end

out("情境 28：audit 清洗")
O.audit("INFO", "TEST", { actor = "evil\tname\r\n[x]", reason = "a\tb" })
local line = logLines[#logLines]
local fields = 0
for _ in line:gmatch("[^\t]*") do fields = fields + 1 end
check(not line:find("[\r\n%[%]]") and select(2, line:gsub("\t", "")) == 11, "username 中的 \\r\\n\\t[] 被清洗，欄位數固定")

out("情境 30／39：燒毀移除 → DESTROYED；終態不復活")
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
ISRemoveBurntVehicle.complete({ vehicle = car, character = A })
check(rec(ack.oid).recordState == "DESTROYED", "同一物件三欄位全合 → DESTROYED")
car.removed = false
check(O.lookup(car):find("^UNCLAIMED") and rec(ack.oid).recordState == "DESTROYED", "終態 record 不因車晚載入而復活")
-- 別台車（keyId 不同）被移除不影響 record
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
local lookalike = vehicle(2, 222, 5001, "Base.CarNormal", 1, 1)
ISRemoveBurntVehicle.complete({ vehicle = lookalike, character = A })
check(rec(ack.oid).recordState == "ACTIVE", "只靠 keyId 的車被移除不會終結 record")

out("情境 37：DropOffWhiteListAfterDeath → CONFIG_BLOCKED")
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
serverOpts.DropOffWhiteListAfterDeath = true
check(cmd(A, "prepareClaim", { vehicleId = 1 }).reason == "CONFIG_BLOCKED", "新 claim 被拒")
serverOpts.DropOffWhiteListAfterDeath = false

out("情境 38：SP adapter")
boot()
serverMode = false
local SPp = player("尼塔亨特", 0, 0)
local spGot = {}
local keepReceive = MVM.clientReceive
MVM.clientReceive = function(command, payload) spGot[#spGot + 1] = { command = command, payload = payload } end
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local pa = nil
fire("OnClientCommand", MVM.MODULE, "prepareClaim", SPp, { protocol = MVM.PROTOCOL, requestId = "req-sp-000001", vehicleId = 1 })
for _, m in ipairs(spGot) do if m.command == "mutationAck" then pa = m.payload end end
check(pa and pa.ok and pa.to == "local:0", "SP：ACK 直接投遞，principal＝local:0")
check(#outbox["尼塔亨特"] == 0, "SP 不走 sendServerCommand")
fire("OnClientCommand", MVM.MODULE, "claim", SPp, { protocol = MVM.PROTOCOL, requestId = "req-sp-000002", claimAttemptId = pa.claimAttemptId })
local spRec = nil
for _, rr in pairs(O.state().recordsByOid) do spRec = rr end
check(spRec and spRec.ownerUser == "local:0", "SP owner 以 slot 保存，不隨角色姓名變動")
MVM.clientReceive = keepReceive
serverMode = true

out("情境 43：見證宿主選擇")
boot()
A = player("alice", 0, 0)
local trailer = vehicle(1, 101, 5001, "Base.Trailer", 1, 1, { "TrailerTrunk", "Wheel" })
ack = claim(A, trailer)
check(rec(ack.oid).witnessPartId == "TrailerTrunk", "無 Engine／Battery 時用 TrailerTrunk")
local odd = vehicle(2, 102, 5002, "Base.Odd", 1, 1, { "Seat" })
ack = claim(A, odd)
check(rec(ack.oid).witnessPartId == "Seat", "都沒有時用第 0 個 part")
odd.parts.Seat = nil
odd.order = { part("Other") }
check(O.canUse(player("bob", 1, 1), odd, "DRIVE") == false and rec(ack.oid).recordState == "WITNESS_STALE", "宿主消失 → WITNESS_STALE、照常執法")

out("情境：限流、unclaim、rename、dismiss")
boot()
A = player("alice", 0, 0)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
ack = claim(A, car)
r = rec(ack.oid)
check(cmd(A, "rename", { expectedOid = r.oid, expectedEpoch = r.epoch, name = string.rep("長", 11) }).reason == "NAME_TOO_LONG", "車名超過 byte 上限")
check(cmd(A, "rename", { expectedOid = r.oid, expectedEpoch = r.epoch, name = "  My\tCar  " }).ok and r.customName == "MyCar", "車名去控制字元與頭尾空白")
check(cmd(A, "unclaim", { vehicleId = 1, expectedOid = r.oid, expectedEpoch = "uuid-stale0001" }).reason == "STALE_TARGET", "epoch 不符 → STALE_TARGET")
check(cmd(A, "unclaim", { vehicleId = 1, expectedOid = r.oid, expectedEpoch = r.epoch }).ok and r.recordState == "RELEASED" and witness(car) == nil, "unclaim：RELEASED 並清見證")
check(cmd(A, "dismissRecord", { expectedOid = r.oid }).ok and rec(r.oid) == nil, "dismiss tombstone")
local limited = nil
for i = 1, 25 do
    local p = { protocol = MVM.PROTOCOL, requestId = "req-rate-" .. string.format("%04d", i), expectedOid = "uuid-none0001" }
    fire("OnClientCommand", MVM.MODULE, "reportLost", A, p)
end
limited = lastOf(A, "mutationAck")
check(limited.reason == "RATE_LIMITED", "短時間大量請求 → RATE_LIMITED")
-- 系統時鐘往回跳（getTimestampMs 是 System.currentTimeMillis）：視窗要重開，不能限流到時鐘追回來
nowMs = nowMs - 3600000
fire("OnClientCommand", MVM.MODULE, "reportLost", A, { protocol = MVM.PROTOCOL, requestId = "req-rate-back", expectedOid = "uuid-none0001" })
check(lastOf(A, "mutationAck").requestId == "req-rate-back" and lastOf(A, "mutationAck").reason ~= "RATE_LIMITED",
    "時鐘往回跳 → 限流視窗重開")
nowMs = nowMs + 3600000


out("情境 P3：車隊視窗純邏輯")
ISCollapsableWindow = { derive = function(self, name) local c = setmetatable({ Type = name }, { __index = self }); c.__index = c; return c end }
isClient = function() return true end
assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_FleetWindow.lua"))()
isClient = function() return false end
local FU = MVM.FleetUI
local rowsT = {
    a = { oid = "a", role = "OWNER", name = "zeta truck", script = "Base.PickUpTruck", state = "ACTIVE", grants = {} },
    b = { oid = "b", role = "OWNER", name = "", script = "Base.CarNormal", state = "ACTIVE", grants = { { user = "bob", bits = 3 } } },
    c = { oid = "c", role = "MEMBER", name = "Alpha van", owner = "carol", state = "ACTIVE", myBits = 2 },
    d = { oid = "d", role = "FACTION", name = "beta", owner = "dave", state = "ACTIVE", myBits = 4 },
}
local owned = FU.filter(rowsT, "OWNED", "")
check(#owned == 2 and owned[1].oid == "b" and owned[2].oid == "a", "我的車分頁只含 owner 列，依名稱排序（無名稱用車型）")
local shared = FU.filter(rowsT, "SHARED", "")
check(#shared == 2 and shared[1].oid == "c" and shared[2].oid == "d", "分享給我分頁含成員與陣營列")
check(#FU.filter(rowsT, "SHARED", "CAROL") == 1 and #FU.filter(rowsT, "OWNED", "TRUCK") == 1, "搜尋不分大小寫、可搜車主")
check(#FU.filter(nil, "OWNED", "") == 0, "快照未到時回空清單")
local l = FU.bitsToList(MVM.ACTIONS.DRIVE + MVM.ACTIONS.TRACK + MVM.ACTIONS.MANAGE)
check(#l == 2 and l[1] == "DRIVE" and l[2] == "TRACK", "權限位轉清單（MANAGE 不列）")
check(FU.actionsText(MVM.ACTIONS.CARGO + MVM.ACTIONS.PASSENGER) == "IGUI_MVM_ActionShort_PASSENGERIGUI_MVM_ListSepIGUI_MVM_ActionShort_CARGO"
    and FU.actionsText(0) == "", "權限名稱顯示語系短名稱，依固定順序以語系分隔字連接，不露出原始代碼")
check(FU.listToBits({ "CARGO", "FUEL" }) == 12, "清單轉權限位")
check(FU.stateText({ state = "PENDING_RELEASE", releaseDueAtMs = nowMs + 90 * 60000 }, nowMs) == "IGUI_MVM_State_PENDING_RELEASE(2)", "等待釋放剩餘小時無條件進位")
check(FU.stateText({ state = "QUARANTINED" }, nowMs) == "IGUI_MVM_State_QUARANTINED", "狀態文字照 server 狀態")
check(FU.locationText({}, nowMs) == "IGUI_MVM_Location_Unknown", "沒有最後位置就說未知，不畫假座標")
check(FU.locationText({ lastKnownX = 10.7, lastKnownY = 20.2, lastKnownAtMs = nowMs - 5 * 60000 }, nowMs)
    == "IGUI_MVM_Location_LastKnown(10,20,IGUI_MVM_Ago_Minutes(5))", "最後位置與多久以前")
check(FU.locationText({ state = "PENDING_REBIND", lastKnownX = 7, lastKnownY = 8, lastKnownAtMs = nowMs }, nowMs)
    == "IGUI_MVM_Location_Imported(7,8)", "MVCK 待轉列：寫匯入時的位置，不寫時間（那是匯入時間，不是車被看到的時間）")
check(FU.agoText(nowMs - 30000, nowMs) == "IGUI_MVM_Ago_Now" and FU.agoText(nowMs - 3 * 3600000, nowMs) == "IGUI_MVM_Ago_Hours(3)"
    and FU.agoText(nowMs - 5 * 86400000, nowMs) == "IGUI_MVM_Ago_Days(5)", "多久以前：剛剛／小時／天，不出現上千分鐘")
check(FU.shareText({ role = "MEMBER", owner = "carol" }) == "IGUI_MVM_Share_ViaMember(carol)", "成員看到分享者")
check(FU.publicBits(MVM.SHAREABLE_MASK) == MVM.PUBLIC_MASK and FU.publicBits(MVM.ACTIONS.TRACK + MVM.ACTIONS.TOW) == 0,
    "公開給所有人只帶得了公開允許的動作（位置、拖曳、拆解不帶）")
do -- 改版契約：分享頁草稿只屬於一台車、紀錄篩選與自動已讀、管理員篩選、全服設定確認、清單副標
    local A = MVM.ACTIONS
    local cmd, args = FU.shareRequest({ oid = "a", epoch = "e1", mode = "new", target = "player" }, A.DRIVE + A.CARGO, "bob")
    check(cmd == "addMember" and args.expectedOid == "a" and args.expectedEpoch == "e1" and args.username == "bob"
        and args.actionBits == A.DRIVE + A.CARGO, "分享送出：玩家 addMember，車與 epoch 只取草稿")
    cmd, args = FU.shareRequest({ oid = "a", epoch = "e1", mode = "edit", target = "player", user = "bob" }, A.DRIVE, "carol")
    check(cmd == "addMember" and args.username == "bob", "編輯玩家的分享：帳號取草稿，不取帳號欄")
    cmd, args = FU.shareRequest({ oid = "a", epoch = "e1", mode = "new", target = "faction", faction = "North" }, A.FUEL, nil)
    check(cmd == "setFactionShare" and args.enabled == true and args.expectedEpoch == "e1" and args.actionBits == A.FUEL
        and args.expectedFaction == "North" and FU.shareRequest({ oid = "a", epoch = "e1", mode = "new", target = "faction" }, A.FUEL, nil) == nil,
        "分享送出：陣營 setFactionShare enabled，帶 epoch 與畫面上的陣營名；沒有陣營不送")
    local _, newArgs = FU.shareRequest({ oid = "a", epoch = "e1", mode = "new", target = "faction", faction = "North" }, A.FUEL, nil)
    cmd, args = FU.shareRequest({ oid = "a", epoch = "e1", mode = "edit", target = "faction", faction = "North", leader = "nora" }, A.FUEL, nil)
    check(cmd == "setFactionShare" and args.expectedLeader == "nora" and args.expectedFaction == "North" and newArgs.expectedLeader == nil
        and FU.shareRequest({ oid = "a", epoch = "e1", mode = "edit", target = "faction", faction = "North" }, A.FUEL, nil) == nil,
        "編輯陣營權限帶分享綁的領袖（換了領袖不能由編輯認可）；新增或重新分享不帶；編輯卻不知道領袖不送")
    cmd, args = FU.shareRequest({ oid = "a", epoch = "e1", mode = "new", target = "public" }, 255, nil)
    check(cmd == "setPublicShare" and args.actionBits == MVM.PUBLIC_MASK and args.expectedOid == "a",
        "分享送出：所有人只帶允許公開的權限（255 → 31）")
    check(FU.shareRequest({ oid = "a", epoch = "e1", target = "player" }, 0, "bob") == nil
        and FU.shareRequest({ oid = "a", epoch = "e1", target = "public" }, A.TRACK, nil) == nil
        and FU.shareRequest({ oid = "a", epoch = "e1", mode = "new", target = "player" }, A.DRIVE, "") == nil,
        "分享送出：權限 0（含公開後剩 0）或沒填帳號不送")

    local car = { oid = "a", role = "OWNER", epoch = "e1", name = "zeta", script = "Base.CarNormal", state = "ACTIVE",
        grants = { { user = "bob", bits = 3 } }, factionShare = true, factionName = "North", factionState = "SUSPENDED", factionActionBits = 1,
        factionLeader = "nora" }
    local rows = { a = car }
    local editBob = { oid = "a", epoch = "e1", mode = "edit", target = "player", user = "bob" }
    check(FU.shareSync(editBob, rows) == nil and #FU.filter(rows, "OWNED", "no-such-car") == 0,
        "分享草稿：那台只是被搜尋篩掉，草稿照舊")
    check(FU.shareSync(editBob, {}) == "close", "分享草稿：那台不見了就關頁")
    check(FU.shareSync({ oid = "a", epoch = "e0", mode = "new", target = "player" }, rows) == "close",
        "分享草稿：epoch 換了（見證重發、管理員啟用）就關頁")
    check(FU.shareSync(editBob, { a = { oid = "a", role = "MEMBER", epoch = "e1" } }) == "close", "分享草稿：已不是車主就關頁")
    car.state = "RELEASED"
    local released = FU.shareSync(editBob, rows)
    car.state = "QUARANTINED"
    local quarantined = FU.shareSync(editBob, rows)
    car.state = "PENDING_RELEASE"
    check(released == "close" and quarantined == "close" and FU.shareSync(editBob, rows) == nil,
        "分享草稿：被解除或隔離（伺服器不再收分享指令）就關頁；待解除照舊")
    car.state = "ACTIVE"
    local editNorth = { oid = "a", epoch = "e1", mode = "edit", target = "faction", faction = "North", leader = "nora" }
    local pausedSync = FU.shareSync(editNorth, rows)
    car.factionState = nil
    car.factionLeader = "olga"
    local leaderSync = FU.shareSync(editNorth, rows)
    car.factionLeader = "nora"
    check(FU.shareSync({ oid = "a", epoch = "e1", mode = "edit", target = "player", user = "carol" }, rows) == "new"
        and FU.shareSync({ oid = "a", epoch = "e1", mode = "edit", target = "public" }, rows) == "new"
        and pausedSync == "new" and leaderSync == "new" and FU.shareSync(editNorth, rows) == nil
        and FU.shareSync({ oid = "a", epoch = "e1", mode = "edit", target = "faction", faction = "South", leader = "nora" }, rows) == "new",
        "分享草稿：編輯的對象已不在名單（陣營暫停、換了名或換了領袖也算）就轉新增，還在就照舊")
    local tn = FU.shareTargets(car)[1]
    car.factionState = "SUSPENDED"
    local tp = FU.shareTargets(car)[1]
    check(FU.shareEditable(tn, "North") and not FU.shareEditable(tn, "South") and not FU.shareEditable(tn, nil)
        and not FU.shareEditable(tp, "North") and FU.shareEditable(FU.shareTargets(car)[2], nil),
        "陣營列只在車主現在就在那個陣營、而且沒暫停時能編輯；玩家列照常能編輯")
    check(FU.memberBits(car, "bob") == 3 and FU.memberBits(car, "carol") == 0 and FU.memberBits(nil, "bob") == 0,
        "新增分享填到現有成員：拿得到他現在的權限（摘要與按鈕照編輯寫）")
    check(FU.canShare(car) and not FU.canShare({ role = "OWNER", state = "QUARANTINED" })
        and not FU.canShare({ role = "MEMBER", state = "ACTIVE" }) and not FU.canShare(nil),
        "管理分享只給自己的、可授權且不是隔離中的車（同伺服器 ownManageable）")

    check(FU.keepIndex({ { oid = "x" } }, "a", { oid = "a" }) == nil and FU.keepIndex({ { oid = "x" } }, "a", nil) == 1
        and FU.keepIndex({ { oid = "x" }, { oid = "a" } }, "a", { oid = "a" }) == 2,
        "重建清單：分享頁開著、原選取被篩掉時不改選別台（草稿不會換車）；沒開分享頁照舊選第一列")

    local keep, add, remove = FU.shareDiff(A.PASSENGER + A.DRIVE, A.DRIVE + A.FUEL)
    check(keep == A.DRIVE and add == A.FUEL and remove == A.PASSENGER, "權限變更：保留、新增、移除")
    check(FU.shareSummary("W", 0, A.DRIVE) == "IGUI_MVM_Share_SummaryNew(W,IGUI_MVM_ActionShort_DRIVE)"
        and FU.shareSummary("W", A.DRIVE, A.DRIVE + A.FUEL)
            == "IGUI_MVM_Share_Summary(W,IGUI_MVM_ActionShort_DRIVE,IGUI_MVM_ActionShort_FUEL,IGUI_MVM_Share_None)",
        "分享摘要：新增寫將可以，編輯寫保留／新增／移除，空的一組寫「無」")
    car.publicBits = A.PASSENGER
    local t = FU.shareTargets(car)
    check(#t == 3 and t[1].target == "public" and t[2].target == "faction" and t[2].paused and t[2].who == "IGUI_MVM_Share_Faction(North)"
        and t[3].target == "player" and t[3].user == "bob" and t[3].bits == 3, "目前分享給：所有人、陣營（暫停）、各成員")
    car.publicBits = nil

    local sub, token = FU.rowSub({ state = "ACTIVE", lock = { kind = "RENT" }, name = "x", script = "Base.CarNormal" }, nowMs)
    check(token == "errorText" and sub:find("IGUI_MVM_State_LOCKED", 1, true) == 1
        and select(2, FU.rowSub({ state = "ACTIVE", name = "", script = "Base.CarNormal" }, nowMs)) == "textMuted"
        and select(2, FU.rowSub({ state = "QUARANTINED", name = "", script = "Base.CarNormal" }, nowMs)) == "errorText"
        and select(2, FU.rowSub({ state = "PENDING_RELEASE", name = "", script = "Base.CarNormal" }, nowMs)) == "accent"
        and select(2, FU.rowSub({ state = "RELEASED", name = "", script = "Base.CarNormal" }, nowMs)) == "textMuted"
        and FU.rowSub({ state = "ACTIVE", name = "x", script = "Base.CarNormal" }, nowMs):find("IGUI_MVM_Sep", 1, true) ~= nil,
        "清單副標：異常狀態直接標色（隔離、租用鎖定錯誤色，待解除強調色）、其餘淡色；改過名的接原始車名")

    check(FU.settingDanger("QUOTA", 3, 2) and not FU.settingDanger("QUOTA", 3, 4) and FU.settingDanger("GUARD_SLOTS", 2, 1)
        and FU.settingDanger("RELEASE_DAYS", 0, 30) and FU.settingDanger("RELEASE_DAYS", 30, 10)
        and not FU.settingDanger("RELEASE_DAYS", 30, 0) and not FU.settingDanger("RELEASE_DAYS", 10, 30),
        "全服設定確認：名額調降、閒置解除由不解除改成會解除或調短才用危險樣式")

    local adminRows = {
        a1 = { oid = "a1", owner = "alice", state = "ACTIVE", name = "a1", script = "Base.CarNormal" },
        a2 = { oid = "a2", owner = "alice", state = "ACTIVE", lock = { kind = "RENT" }, name = "a2", script = "Base.CarNormal" },
        b1 = { oid = "b1", owner = "bob", state = "QUARANTINED", name = "b1", script = "Base.CarNormal" },
        c1 = { oid = "c1", owner = "carol", state = "ACTIVE", name = "c1", script = "Base.CarNormal" },
    }
    local players = { { user = "alice", used = 2, limit = 3 }, { user = "bob", used = 1, limit = 3 }, { user = "carol", used = 1, limit = 3 },
        { user = "dave", used = 0, limit = 3 } }
    local function oids(mode)
        local s = {}
        for _, it in ipairs(FU.adminItems(adminRows, players, "", {}, mode)) do s[#s + 1] = it.oid end
        return table.concat(s, " ")
    end
    check(oids("ATTN") == "player:alice a2 player:bob b1" and oids("LOCK") == "player:alice a2"
        and oids(nil) == "player:alice player:bob player:carol player:dave",
        "管理員篩選：需要處理（隔離、待處理、租用鎖定）、租用鎖定只留符合的車並展開；全部照舊")

    local nb = { streamId = "s", rows = {}, notices = {
        { id = 1, t = 1, key = "IGUI_MVM_Attack_Guarded", live = true }, { id = 2, t = 2, key = "IGUI_MVM_Rent_Locked", live = true },
        { id = 3, t = 3, key = "IGUI_MVM_Notice_FactionGone", live = true }, { id = 4, t = 4, key = "IGUI_MVM_Notice_AdminDeleted", live = true } } }
    local function kinds(kind)
        local s = {}
        for _, it in ipairs(FU.noticeItems(nb, "", 0, kind)) do s[#s + 1] = it.e.id end
        return table.concat(s, " ")
    end
    check(kinds("ALL") == "4 3 2 1" and kinds(nil) == "4 3 2 1" and kinds("GUARD") == "1" and kinds("SLOTS") == "2"
        and kinds("SHARE") == "3" and kinds("OTHER") == "4" and FU.noticeKind("IGUI_MVM_Notice_AdminDeleted") == "OTHER",
        "紀錄篩選：三個類別各自只留自己的通知，沒列的歸其他、只在全部出現")
    check(FU.logAutoRead("", "ALL") and FU.logAutoRead("", nil) and not FU.logAutoRead("car", "ALL") and not FU.logAutoRead("", "GUARD"),
        "紀錄自動已讀：只在「全部」且沒有搜尋字時送")
end
do -- 保留期限：天數 0 不顯示；日期照語系排列、月日補零
    local at = os.time({ year = 2026, month = 1, day = 2, hour = 12 }) * 1000
    check(FU.keptText(0, at) == nil and FU.keptText(30, at) == "IGUI_MVM_KeptUntil(IGUI_MVM_Date(2026,02,01))",
        "保留到＝現在＋天數，天數 0 不顯示")
    local b = { streamId = "s", releaseDays = 30 }
    local function line(rows, needle) for _, l in ipairs(rows) do if l.text:find(needle, 1, true) then return l end end end
    local own = FU.cardLines({ role = "OWNER", state = "ACTIVE", name = "", script = "Base.CarNormal" }, "OWNED", b, "", at)
    local shared = FU.cardLines({ role = "MEMBER", owner = "carol", myBits = 1, state = "ACTIVE", script = "Base.CarNormal" }, "SHARED", b, "", at)
    check(line(own, "IGUI_MVM_KeptUntil") ~= nil and line(shared, "IGUI_MVM_KeptUntil") == nil and line(shared, "IGUI_MVM_YourActions") ~= nil,
        "詳情卡：車主看得到保留期限，被分享的人看到你能做什麼")
    local empty = FU.cardLines(nil, "OWNED", b, "", at)
    check(FU.cardLines(nil, "OWNED", { denied = "RECOVERY_REQUIRED" }, "", at)[1].text == "IGUI_MVM_Reason_RECOVERY_REQUIRED",
        "帳本需復原時車隊卡顯示實際原因，不誤報登入名問題")
    check(empty[1].text == "IGUI_MVM_Empty" and empty[2].text == "IGUI_MVM_EmptyHint" and FU.cardLines(nil, "SHARED", b, "", at)[1].text == "IGUI_MVM_EmptyShared",
        "空清單：我的車指出怎麼綁定，分享給我另一句")
    local loc = FU.cardLines({ role = "OWNER", state = "ACTIVE", name = "", script = "Base.CarNormal", lastKnownX = 8184.7,
        lastKnownY = 11279.2, lastKnownZ = 1, lastKnownAtMs = at - 60000 }, "OWNED", b, "", at)
    local copied = nil
    for _, l in ipairs(loc) do if l.copy then copied = l end end
    check(copied and copied.text:find("IGUI_MVM_Location_LastKnown", 1, true) and copied.copy == "8184,11279,1",
        "詳情卡的位置列可以點擊複製：x,y,z 取整")
    check(FU.coordsText({ state = "PENDING_REBIND", lastKnownX = 11871, lastKnownY = 7044 }) == "11871,7044,0"
        and FU.coordsText({ state = "ACTIVE", lastKnownX = 1, lastKnownY = 2 }) == nil and FU.coordsText({ state = "ACTIVE" }) == nil,
        "待轉入複製匯入時的位置（樓層記 0）；卡片寫「位置不明」時沒有複製")
    local hist = FU.filter({ h = { oid = "h", role = "OWNER", name = "aaa", state = "RELEASED", grants = {} },
        z = { oid = "z", role = "OWNER", name = "zzz", state = "ACTIVE", grants = {} } }, "OWNED", "")
    check(hist[1].oid == "z" and hist[2].oid == "h", "我的車：歷史紀錄排在現役車之後（名稱排前面也一樣）")
    local locked = { role = "OWNER", state = "ACTIVE", name = "", script = "Base.CarNormal", lock = { kind = "RENT" }, guard = "ON" }
    local function flagged(rows, key)
        local n = 0
        for _, l in ipairs(rows) do if l[key] then n = n + 1 end end
        return n
    end
    local ownL, admL = FU.cardLines(locked, "OWNED", b, "", at), FU.cardLines(locked, "ADMIN", b, "", at)
    check(flagged(ownL, "alert") == 2 and flagged(admL, "alert") == 0,
        "詳情卡：車主的鎖定原因與租約提示放進提醒框，管理員看同一台不抽出來")
    check(flagged(ownL, "guard") == 1 and flagged(admL, "guard") == 0, "詳情卡：保全行帶 guard 標記（SLOTS 模式換成開關），管理頁沒有")
end
local many, names = {}, { "g", "c", "e", "a", "f", "b", "d" }
for i, nm in ipairs(names) do many["o" .. i] = { oid = "o" .. i, role = "OWNER", name = nm, state = "ACTIVE", grants = {} } end
local sorted, seq = FU.filter(many, "OWNED", ""), ""
for _, row in ipairs(sorted) do seq = seq .. row.name end
check(seq == "abcdefg", "奇數筆亂序名稱排序正確（合併排序）")
do -- 管理頁：依車主分組（玩家依帳號排序、沒有車主的隔離紀錄自成一組），點開才列車；車先列受保護與待處理、歷史紀錄最後
    local adminRows = {
        { oid = "r1", owner = "bob", name = "", script = "Base.Van", state = "ACTIVE" },
        { oid = "r2", owner = "alice", name = "Zed", script = "Base.CarNormal", state = "RELEASED" },
        { oid = "r3", owner = "alice", name = "Yak", script = "Base.CarNormal", state = "ACTIVE" },
        { oid = "r4", name = "", script = "Base.CarNormal", state = "QUARANTINED" },
        { oid = "legacy-1", owner = "alice", name = "", script = "Base.PickUpTruck", state = "PENDING_REBIND" },
    }
    local adminPlayers = { { user = "bob", used = 1, base = 3, limit = 3 }, { user = "alice", used = 2, base = 3, limit = 3 },
        { user = "carl", used = 0, base = 5, limit = 5, custom = true } }
    local function adminSeq(query, expanded)
        local s = ""
        for _, it in ipairs(FU.adminItems(adminRows, adminPlayers, query, expanded)) do
            s = s .. (it.kind == "PLAYER" and ("[" .. it.user .. (it.open and "+" or "") .. "]") or it.oid)
        end
        return s
    end
    check(adminSeq("", {}) == "[][alice][bob][carl]", "管理頁預設只列玩家，依帳號排序；只有名額設定的玩家也在")
    check(adminSeq("", { alice = true }) == "[][alice+]legacy-1r3r2[bob][carl]", "展開的玩家底下先列受保護與待轉的車，歷史紀錄最後")
    check(adminSeq("yak", {}) == "[alice+]r3" and adminSeq("PICKUP", {}) == "[alice+]legacy-1",
        "搜尋車名或車型：只留符合的車，所屬玩家自動展開")
    check(adminSeq("BOB", {}) == "[bob]" and adminSeq("zzz", {}) == "", "搜尋玩家帳號列出該玩家；沒有結果時清單為空")
    local items = FU.adminItems(adminRows, adminPlayers, "", {})
    check(items[2].summary == "IGUI_MVM_Admin_Protected(1)IGUI_MVM_SepIGUI_MVM_Admin_Rebind(1)IGUI_MVM_SepIGUI_MVM_Admin_History(1)"
        and items[4].summary == "IGUI_MVM_Admin_NoVehicles", "玩家摘要只列非零的狀態筆數，沒有車時明說")
    -- 批次選取：切換、沒有車主的組不能選、全選目前清單（只含搜尋結果裡的玩家）、清除、計數
    local picked = {}
    local function names() return table.concat(FU.pickedList(picked), ",") end
    check(FU.togglePick(picked, items[2]) and names() == "alice" and FU.togglePick(picked, items[2]) and names() == "",
        "勾選框切換：選取後再按一次取消")
    check(not FU.togglePick(picked, items[1]) and names() == "", "沒有車主的隔離紀錄組不能選")
    check(not FU.togglePick(picked, { kind = nil, oid = "r1", owner = "bob" }) and names() == "", "車輛列不能選")
    FU.pickShown(picked, FU.adminItems(adminRows, adminPlayers, "BOB", {}))
    check(names() == "bob", "全選目前清單只加入搜尋結果裡的玩家")
    FU.pickShown(picked, FU.adminItems(adminRows, adminPlayers, "", { alice = true }))
    check(names() == "alice,bob,carl" and #FU.pickedList(picked) == 3, "全選目前清單：所有玩家列（略過車輛列與無車主組），依帳號排序計數")
    FU.clearPicks(picked)
    check(names() == "" and next(picked) == nil, "清除選取")
end
-- 見證遺失的 WITNESS_STALE 車：身邊同車型、沒有見證的車當作候選；別車型、太遠的不選
boot()
local me = player("alice", 1, 1)
local farCar = vehicle(1, 101, 5001, "Base.CarNormal", 30, 30)
local otherType = vehicle(2, 102, 5002, "Base.Van", 1, 2)
local nearCar = vehicle(3, 103, 5003, "Base.CarNormal", 2, 1)
local realProj = MVM.clientProjection
MVM.clientProjection = function() return nil end
check(FU.findLoaded({ oid = "x", state = "WITNESS_STALE", script = "Base.CarNormal" }) == nearCar, "WITNESS_STALE：找身邊同車型的車交給 server 驗證")
check(FU.findLoaded({ oid = "x", state = "ACTIVE", script = "Base.CarNormal" }) == nil, "ACTIVE 仍只認見證 oid，不猜車")
MVM.clientProjection = realProj


out("情境 P4-1：即時位置只送給有 TRACK 的人，節流與心跳")
boot()
local TK = MVM.Tracking
local AO, BT, DN, EX = player("owner", 1, 1), player("tracker", 1, 1), player("notrack", 1, 1), player("stranger", 1, 1)
local tcar = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local tack = claim(AO, tcar)
cmd(AO, "addMember", { expectedOid = tack.oid, username = "tracker", actionBits = MVM.ACTIONS.PASSENGER + MVM.ACTIONS.TRACK })
cmd(AO, "addMember", { expectedOid = tack.oid, username = "notrack", actionBits = MVM.ACTIONS.DRIVE })
local function tracks(p) local n = 0; for _, m in ipairs(outbox[p.name]) do if m.command == "trackDelta" then n = n + 1 end end; return n end
tcar.seats[0] = AO; AO.vehicle = tcar
nowMs = nowMs + 600; TK.tick()
check(tracks(AO) == 1 and tracks(BT) == 1 and tracks(DN) == 0 and tracks(EX) == 0, "開車時只有 owner 與 TRACK 成員收到位置")
nowMs = nowMs + 100; TK.tick()
check(tracks(AO) == 1, "500 ms 內不重送")
nowMs = nowMs + 600; TK.tick()
check(tracks(AO) == 1, "沒移動不送")
tcar.x, tcar.z, tcar.floor = 4, 5.05, 2; nowMs = nowMs + 600; TK.tick()
check(tracks(AO) == 2 and lastOf(AO, "trackDelta").x == 4 and lastOf(AO, "trackDelta").z == 2,
    "移動 ≥1 格就送新位置；樓層看 movingSq（getZ() 是公尺 5.05 時送 2）")
tcar.z, tcar.floor = 0, nil
nowMs = nowMs + 5100; TK.tick()
check(tracks(AO) == 3, "5 秒心跳重送（剛取得權限的人也拿得到即時）")
tcar.x = 40; tcar.seats[0] = nil; AO.vehicle = nil
nowMs = nowMs + 600; TK.tick()
check(tracks(AO) == 4 and rec(tack.oid).lastKnownX == 40, "下車：最後一次取樣並寫入帳本 lastKnown")

out("情境 P4-2：MiniMap provider 只畫自己的車與 TRACK 分享車")
local registered = nil
MinidoracatMiniMapAPI = { markerApiVersion = 1, registerMarkerProvider = function(owner, fn) registered = { owner = owner, fn = fn } end,
    settingsApiVersion = 2, registerSettingsSection = function(owner, spec) registered.settings = { owner = owner, spec = spec } end }
function getTexture(path) return path end
isClient = function() return true end
online = {}
local me = player("alice", 1, 1)
assert(loadfile(MEDIA .. "/client/MinidoracatVehicleManager_MiniMapBridge.lua"))()
MVM.MiniMapBridge.register()
check(registered and registered.owner == "MinidoracatVehicleManagerFor42", "偵測到 markerApiVersion 就註冊 provider")
MVM.clientReceive("fleetSnapshot", { to = "alice", streamId = "t1", seq = 0, rows = {
    { oid = "own", role = "OWNER", name = "Mine", state = "ACTIVE", lastKnownX = 10, lastKnownY = 20, lastKnownAtMs = nowMs },
    { oid = "trk", role = "MEMBER", name = "Tracked", state = "ACTIVE", myBits = MVM.ACTIONS.TRACK, lastKnownX = 30, lastKnownY = 40, lastKnownAtMs = nowMs },
    { oid = "hid", role = "MEMBER", name = "Hidden", state = "ACTIVE", myBits = MVM.ACTIONS.DRIVE },
    { oid = "rel", role = "OWNER", name = "Gone", state = "RELEASED", lastKnownX = 1, lastKnownY = 1, lastKnownAtMs = nowMs },
} })
MVM.clientReceive("trackDelta", { to = "alice", oid = "own", x = 11, y = 21, z = 0, t = nowMs })
local res = registered.fn(0, "mini")
local byId = {}
for _, m in ipairs(res.markers) do byId[m.id] = m end
check(#res.markers == 2 and byId.own and byId.trk, "只有自己的車與 TRACK 分享車（無 TRACK、已釋放不畫）")
check(byId.own.x == 11 and byId.trk.x == 30 and byId.own.state == "live" and byId.trk.state == "live",
    "位置優先用新鮮的即時座標，否則用最後已知；正常受保護的車都不淡化")
check(registered.fn(0, "world") == res, "投影未變時回同一張快取表")
check(registered.fn(1, "mini") == nil, "分割畫面第二位玩家不給標記（v1 不支援）")
nowMs = nowMs + 11000
do
    local ms = registered.fn(0, "mini").markers
    local own = ms[1].id == "own" and ms[1] or ms[2]
    check(own.x == 10, "即時位置超過 10 秒改用最後已知座標")
end
MVM.clientReceive("fleetDelta", { to = "alice", streamId = "t1", seq = 1, upserts = {
    { oid = "trk", role = "MEMBER", name = "Tracked", state = "PENDING_RELEASE", myBits = MVM.ACTIONS.TRACK, lastKnownX = 30, lastKnownY = 40, lastKnownAtMs = nowMs } },
    removes = {} })
do
    local dim = nil
    for _, m in ipairs(registered.fn(0, "mini").markers) do if m.id == "trk" then dim = m end end
    check(dim and dim.state ~= "live", "狀態異常（待釋放）的車才淡化")
end
MVM.clientReceive("fleetDelta", { to = "alice", streamId = "t1", seq = 2, upserts = {}, removes = { "trk" } })
check(#registered.fn(0, "mini").markers == 1, "撤權（列被移除）後標記消失")
do
-- 外觀：v1 MiniMap 不帶 v2 欄位；預設依角色著色、依車型挑圖示；自訂後持久化並立刻換快取
local AP = MVM.Appearance
local m1 = registered.fn(0, "mini").markers[1]
check(m1.badge == nil and m1.ring == nil and m1.r == AP.OWN.r and m1.g == AP.OWN.g, "MiniMap v1：不送 v2 欄位，自己的車用預設金黃")
check(AP.iconFor("Base.PickUpVanLightsPolice") == "carPolice" and AP.iconFor("Base.PickUpTruck") == "carPickup"
    and AP.iconFor("Base.StepVan") == "carStepVan" and AP.iconFor("Base.TrailerCover") == "carTrailer"
    and AP.iconFor("Base.CarNormal") == "carSedan", "依 script 猜車型圖示（警用皮卡算警車）")
MinidoracatMiniMapAPI = { markerApiVersion = 2 }
AP.set("own", { r = 0.2, g = 0.4, b = 0.6 }, "markerStar", 250)
local m2 = registered.fn(0, "mini").markers[1]
check(m2.r == 0.2 and m2.b == 0.6 and m2.ring and m2.ring.g == 0.4 and m2.badge and m2.scale == 2.5,
    "MiniMap v2：自訂顏色與大小套到圖示與外環，帶深色圓底")
AP._resetForTests()
local cr, ci, custom, cs = AP.get({ oid = "own", role = "OWNER", script = "Base.CarNormal" })
check(custom and cr.g == 0.4 and ci == "markerStar" and cs == 250, "自訂外觀（含大小）從本機檔案讀回")
check(AP.scale(nil) == 1.75 and AP.scale(90) == 1 and AP.scale(999) == 2.5, "大小缺值用預設 175%，超界夾在 100%～250%")
AP.reset("own")
local _, ci2, custom2 = AP.get({ oid = "own", role = "OWNER", script = "Base.CarNormal" })
check(not custom2 and ci2 == "carSedan", "恢復預設後回到依車型的圖示")
check(MVM.FleetUI.renamed({ name = "Mine" }) and not MVM.FleetUI.renamed({ name = "" })
    and MVM.FleetUI.modelName({ script = "Base.CarNormal" }) == "CarNormal", "改名判定與原始車名（無譯名時用 script 名）")
end
do -- 小地圖車名：MiniMap 設定視窗「車輛管理」分類的勾選框；關掉時小地圖的車標不帶車名、世界地圖照常，偏好存本機檔
    local AP = MVM.Appearance
    local settingsSpec = registered.settings
    local tick = settingsSpec and settingsSpec.spec.ticks and settingsSpec.spec.ticks[1]
    check(settingsSpec and settingsSpec.owner == "MinidoracatVehicleManagerFor42" and settingsSpec.spec.label == "IGUI_MVM_SourceName"
        and tick and tick.label == "IGUI_MVM_MiniMapNames" and tick.default == true and tick.get() == true,
        "在 MiniMap 設定視窗註冊「車輛管理」分類，車名預設開")
    local function labels(surface)
        local n, ms = 0, registered.fn(0, surface).markers
        for _, m in ipairs(ms) do if m.label then n = n + 1 end end
        return n, #ms
    end
    tick.set(false)
    local mn, mt = labels("mini")
    local wn, wt = labels("world")
    check(mt > 0 and mn == 0 and wt == mt and wn == wt, "關掉後小地圖的車標不帶車名，世界地圖照常帶")
    AP._resetForTests()
    check(tick.get() == false and labels("mini") == 0, "偏好存在本機檔，重新讀回仍是關")
    tick.set(true)
    check(labels("mini") == mt, "打開後小地圖恢復車名")
end
do -- MiniMap 圖層（settingsApiVersion 5＋markerApiVersion 3）與舊版路徑：舊 MiniMap 行為不變，新版改由 MiniMap 管車名
    local AP, B = MVM.Appearance, MVM.MiniMapBridge
    local function reg(api)
        B.registered = nil
        registered = nil
        api.registerMarkerProvider = function(owner, fn) registered = { owner = owner, fn = fn } end
        api.registerSettingsSection = api.registerSettingsSection or function(owner, spec)
            registered.settings = { owner = owner, spec = spec }; return true end
        MinidoracatMiniMapAPI = api
        B.register()
        return registered.settings and registered.settings.spec
    end
    local function labels(surface)
        local n, layer, ms = 0, 0, registered.fn(0, surface).markers
        for _, m in ipairs(ms) do
            if m.label then n = n + 1 end
            if m.layer == "bound" then layer = layer + 1 end
        end
        return n, #ms, layer
    end
    -- 舊版 MiniMap（marker v2／settings v4）：勾選框分類、本 MOD 自己拿掉小地圖車名、車標不帶 layer
    local old = reg({ markerApiVersion = 2, settingsApiVersion = 4 })
    check(old and old.layers == nil and old.icon == nil and old.actions == nil and old.ticks and #old.ticks == 1
        and old.ticks[1].label == "IGUI_MVM_MiniMapNames" and old.ticks[1].set == AP.setMiniLabels and not B.layered,
        "MiniMap marker v2／settings v4：照舊註冊「小地圖顯示車名」勾選框分類，不送圖層")
    AP.setMiniLabels(false)
    local on, ot, ol = labels("mini")
    local wn, wt, wl = labels("world")
    check(ot > 0 and on == 0 and wn == wt and ol == 0 and wl == 0 and registered.fn(0, "mini") ~= registered.fn(0, "world"),
        "MiniMap marker v2：關掉車名時小地圖那份由本 MOD 拿掉車名，世界地圖照常，車標不帶 layer")
    -- 新版 MiniMap：圖層分類（小地圖車名初值帶入舊選擇），車標標 layer，小地圖不再自己拿掉車名
    local spec = reg({ markerApiVersion = 3, settingsApiVersion = 5 })
    local L = spec and spec.layers and spec.layers[1]
    check(spec and spec.label == "IGUI_MVM_SourceName" and spec.icon == "carSedan" and spec.group == "addon" and spec.order == 40
        and spec.ticks == nil and B.layered and #spec.layers == 1 and L.id == "bound" and L.label == "IGUI_MVM_Layer_Bound"
        and L.show.mini == true and L.show.world == true and L.size == 16 and L.names.mini == false and L.names.world == true
        and L.namesMiniLabel == "IGUI_MVM_MiniMapNames" and L.namesWorldLabel == "IGUI_MVM_MiniMapNamesWorld",
        "MiniMap settings v5：註冊「綁定車輛」圖層，小地圖車名初值帶入玩家原本關掉的選擇")
    local s = L and L.sample
    check(s and s.label == "IGUI_MVM_Layer_Sample" and s.r == AP.OWN.r and s.g == AP.OWN.g and s.texture and s.badge and s.badge.texture
        and s.ring and s.ring.b == AP.OWN.b and s.scale == AP.scale(nil), "預覽範例是帶深色圓底與外環的金黃轎車「我的車」")
    local mn, mt, ml = labels("mini")
    check(mt > 0 and mn == mt and ml == mt and registered.fn(0, "mini") == registered.fn(0, "world"),
        "MiniMap marker v3：車標都標 layer＝bound，小地圖也帶車名（車名開關交給 MiniMap）")
    local act = spec and spec.actions and spec.actions[1]
    check(act and act.label == "IGUI_MVM_OpenFleet" and act.tooltip == "IGUI_MVM_OpenFleet_tooltip", "分類有「開啟車隊視窗」按鈕")
    local realFW, shown, calls = MVM.FleetWindow, false, {}
    local fakeWin = { getIsVisible = function() return shown end, bringToTop = function() calls[#calls + 1] = "top" end }
    MVM.FleetWindow = { ensure = function() return { win = fakeWin } end,
        toggle = function() calls[#calls + 1] = "toggle"; shown = not shown end }
    act.run(0)
    act.run(0)
    MVM.FleetWindow = realFW
    check(calls[1] == "toggle" and calls[2] == "top" and #calls == 2 and shown, "按鈕打開車隊視窗；已開著就拉到最上層、不會關掉")
    -- 新版 MiniMap 拒收圖層 spec：退回舊分類與舊的車名處理
    local fallback = reg({ markerApiVersion = 3, settingsApiVersion = 5, registerSettingsSection = function(owner, spec)
        if spec.layers then return false end
        registered.settings = { owner = owner, spec = spec }; return true end })
    local fn, ft, fl = labels("mini")
    check(fallback and fallback.ticks and fallback.layers == nil and not B.layered and ft > 0 and fn == 0 and fl == 0,
        "MiniMap 拒收圖層分類時退回舊勾選框分類，小地圖照舊由本 MOD 拿掉車名")
    AP.setMiniLabels(true)
end
MVM.MiniMapBridge.registered = nil
MinidoracatMiniMapAPI = nil
check(pcall(MVM.MiniMapBridge.register) and not MVM.MiniMapBridge.registered, "沒有 MiniMap 時安靜不註冊")
isClient = function() return false end


do
out("情境 P5：MVCK 遷移")
local MG = MVM.Migration
check(MG.embeddedSqlId(1700000000174, 174) and not MG.embeddedSqlId(1700000000174, 74) and not MG.embeddedSqlId(1700000000174, 999)
    and not MG.embeddedSqlId(1700000000174, -1), "舊 ID 內嵌 sqlId 拆法唯一（10 位時間戳）")
check(MG.intStr(1777000123000456) == "1777000123000456", "大整數轉字串不失精度")
local function seedLegacy()
    gmd.MVCKByVehicleSQLID = {
        [1700000000101] = { OwnerPlayerID = "alice", CarModel = "Base.CarNormal", ClaimDateTime = 1700000000, LastLocationX = 5, LastLocationY = 6,
            AllowDrive = true },
        [1700000000102] = { OwnerPlayerID = "alice", CarModel = "Base.Van", ClaimDateTime = 1700000000, LastLocationX = 7, LastLocationY = 8,
            AllowPassenger = true, AllowUninstallParts = true, AllowAttachVehicle = true },
        [1700000000103] = { OwnerPlayerID = "bad\nname", CarModel = "Base.Van" },
    }
    gmd.MVCKByPlayerID = { alice = { [1700000000101] = true, LastKnownLogonTime = 1 } }
end
boot()
local AD5 = player("admin5", 1, 1, { admin = true })
cmd(AD5, "adminList", {}, false)
check(lastOf(AD5, "adminSnapshot").migrationAvailable == false, "沒有 MVCK 舊資料時不提供匯入入口")
seedLegacy()
cmd(AD5, "adminList", {}, false)
local migrationSnapshot = lastOf(AD5, "adminSnapshot")
check(migrationSnapshot.migrationAvailable and #migrationSnapshot.rows == 0,
    "偵測到 MVCK 舊資料時提供匯入入口，不依賴已有車輛紀錄")
check(cmd(player("eve2", 1, 1), "adminMigration", { op = "IMPORT" }).reason == "NOT_ADMIN", "非管理員不能匯入")
check(cmd(AD5, "adminMigration", { op = "FINALIZE" }).reason == "BAD_ARGS", "只接受 IMPORT")
-- 已載入的真車：按下匯入就當場轉正
local real = vehicle(1, 101, 7001, "Base.CarNormal", 1, 1)
real:getModData().SQLID = 1700000000101
-- 並存期間、匯入前：MVCK 綁著的車誰都不能先綁（否則別人先綁走，匯入後原車主的待轉項永遠對不上）
activeMods["Mysterious Vehicle Claim Key"] = true
local bob5, alice5 = player("bob5", 1, 1), player("alice", 1, 1)
check(claim(bob5, real).reason == "LEGACY_CLAIMED" and claim(alice5, real).reason == "LEGACY_CLAIMED" and O.lookup(real) == "UNCLAIMED",
    "MVCK 還在、還沒匯入：MVCK 綁著的車陌生人與原車主都不能綁（LEGACY_CLAIMED）")
local plain5 = vehicle(5, 105, 7005, "Base.CarNormal", 1, 1)
check(cmd(bob5, "prepareClaim", { vehicleId = plain5.id }).ok, "沒有 MVCK 舊 ID 的車照常可綁")
plain5:getModData().SQLID = "1700000000101"
check(cmd(bob5, "prepareClaim", { vehicleId = plain5.id }).ok, "文字舊 ID 不當成另一台車的數字 ID")
plain5:getModData().SQLID = nil
activeMods["Mysterious Vehicle Claim Key"] = nil
check(cmd(bob5, "prepareClaim", { vehicleId = real.id }).ok, "MVCK 已從 Mods= 拿掉：舊表還在也不擋（沒匯入的伺服器照常綁）")
activeMods["Mysterious Vehicle Claim Key"] = true -- MVCK 還在也能匯入
local im = cmd(AD5, "adminMigration", { op = "IMPORT" })
check(claim(bob5, real).reason == "ALREADY_CLAIMED", "匯入後：那台車已轉給原車主，別人綁回 ALREADY_CLAIMED")
activeMods["Mysterious Vehicle Claim Key"] = nil
check(im.ok and im.imported == 2 and im.skipped == 1 and im.rebound == 1 and im.pending == 1, "一鍵匯入：兩筆合格、一筆壞資料略過；已載入的車當場轉正")
check(gmd.MVCKByVehicleSQLID ~= nil and gmd.MVCKByVehicleSQLID[1700000000101] ~= nil and gmd.MVCKByPlayerID ~= nil, "不刪 MVCK 原始資料")
local verdict5, rec5 = O.lookup(real)
check(verdict5 == "AUTHORIZED" and rec5.ownerUser == "alice" and witness(real).oid == rec5.oid, "轉正為 alice 的受保護車並寫見證")
check(rec5.publicBits == MVM.ACTIONS.DRIVE and S.publicTable()[rec5.oid] == MVM.ACTIONS.DRIVE,
    "MVCK 的公共權限（允許駕駛）轉正時帶成公開分享，進公開表")
local pe = O.state().pendingRebindByLegacyKey[1700000000102]
check(pe.ownerUser == "alice" and pe.vehicleScript == "Base.Van" and pe.AllowPassenger == nil and pe.claimedAtMs == 1700000000000
    and pe.publicBits == MVM.ACTIONS.PASSENGER,
    "未載入的車留為待轉項：只帶白名單欄位；公共權限轉成公開位元（拆零件、掛拖車不帶入）")
local again = cmd(AD5, "adminMigration", { op = "IMPORT" })
check(again.ok and again.imported == 0 and again.already == 2 and O.state().pendingRebindByLegacyKey[1700000000101] == nil,
    "重複執行不重複匯入，已轉正的不會變回待轉")
gmd.MVCKByVehicleSQLID[1700000000104] = { OwnerPlayerID = "alice", CarModel = "Base.CarNormal", ClaimDateTime = 1700000100 }
check(cmd(AD5, "adminMigration", { op = "IMPORT" }).imported == 1, "MVCK 之後新增的綁定，再按一次會補進來")
check(O.quotaUsed("alice") == 3, "待轉項與已轉正的車都計入 quota")
-- 管理員總表：待轉列帶車主一起列出；每位玩家附已用／基本／上限，只設定過名額的玩家也在
local function adminPlayer(user)
    cmd(AD5, "adminList", {}, false)
    local snap = lastOf(AD5, "adminSnapshot")
    local pend = 0
    for _, row in ipairs(snap.rows) do if row.state == "PENDING_REBIND" and row.owner == "alice" then pend = pend + 1 end end
    for _, pl in ipairs(snap.players) do if pl.user == user then return pl, pend end end
    return nil, pend
end
local ap, pendRows = adminPlayer("alice")
check(pendRows == 2 and ap and ap.used == 3 and ap.base == 3 and ap.limit == 3 and not ap.custom,
    "管理員總表列出待轉車與每位玩家的已用／基本／上限")
do -- 總表一次掃完累計的已用／上限，要跟逐人 O.quotaUsed／O.quotaLimit 一樣（alice 有轉正的車＋待轉項）
    cmd(AD5, "adminList", {}, false)
    local same, n = true, 0
    for _, pl in ipairs(lastOf(AD5, "adminSnapshot").players) do
        n = n + 1
        if pl.used ~= O.quotaUsed(pl.user) or pl.limit ~= O.quotaLimit(pl.user) then same = false end
    end
    check(same and n == 1, "總表一次掃完的已用／上限與逐人計算相同（含待轉項）")
end
check(cmd(AD5, "adminSetQuota", { usernames = { "alice" }, amount = 5 }).ok and adminPlayer("alice").custom
    and adminPlayer("alice").base == 5 and adminPlayer("alice").limit == 5, "管理員設定的基本名額標為自訂並算進上限")
check(cmd(AD5, "adminSetQuota", { usernames = { "alice" }, amount = -1 }).ok and not adminPlayer("alice").custom
    and adminPlayer("alice").base == 3, "恢復預設後回到沙盒基本名額")
cmd(AD5, "adminSetQuota", { usernames = { "zed" }, amount = 2 })
local zp = adminPlayer("zed")
check(zp and zp.used == 0 and zp.custom and zp.limit == 2, "還沒有車、只設定過名額的玩家也列在總表")
cmd(AD5, "adminSetQuota", { usernames = { "zed" }, amount = -1 })
local A5 = player("alice", 0, 0)
cmd(A5, "fleetSubscribe", {}, false)
local prow = nil
for _, r in ipairs(lastOf(A5, "fleetSnapshot").rows) do if r.oid == "legacy-1700000000102" then prow = r end end
check(prow and prow.state == "PENDING_REBIND", "車主快照含待轉列")
-- 重啟：待轉項跟著帳本保存
disk, gmdSaved = GOS.snapshot(), deepcopy(gmd)
boot(disk, true); gmd = gmdSaved
A5 = player("alice", 0, 0)
cmd(A5, "fleetSubscribe", {}, false)
check(O.state().pendingRebindByLegacyKey[1700000000102] ~= nil and O.ready(), "待轉項跨重啟保留")
-- 偽造：別台同型車身寫同一個舊 ID（server sqlId 不是內嵌的 102），原車在場 → 規則 2 的 (b) 擋下
local van = vehicle(3, 102, 7003, "Base.Van", 1, 1)
van:getModData().SQLID = 1700000000102
local decoy = vehicle(2, 555, 7002, "Base.Van", 1, 1)
decoy:getModData().SQLID = 1700000000102
check(O.lookup(decoy) == "UNCLAIMED" and O.state().pendingRebindByLegacyKey[1700000000102] ~= nil, "車身 SQLID 被偽造到別台同型車、原車在場：不轉正")
local nlog = #logLines
O.lookup(decoy)
check(#logLines == nlog, "不符只記一次")
local v5, r5 = O.lookup(van)
check(v5 == "AUTHORIZED" and r5.ownerUser == "alice" and O.state().pendingRebindByLegacyKey[1700000000102] == nil,
    "原車被查到：轉正為 ACTIVE、刪待轉項")
local removedPending = false
for _, m in ipairs(outbox.alice) do if m.command == "fleetDelta" then for _, r in ipairs(m.payload.removes) do if r == "legacy-1700000000102" then removedPending = true end end end end
check(removedPending, "車主收到撤掉待轉列的 delta")
check(O.canUse(player("eve", 1, 1), van, "DRIVE") == false, "轉正後他人被拒")
-- 車主放棄待轉項（使用者 2026-10-06：W900 貨櫃裝卸後舊編號消失、轉不了正的車主不用等 RebindDeadlineDays）
O.mapSet("pendingRebindByLegacyKey", 1700000000777, { legacyVehicleId = 1700000000777, ownerUser = "alice", vehicleScript = "Base.Van",
    importedAtMs = nowMs })
local used7, log7 = O.quotaUsed("alice"), #logLines
check(cmd(player("eve", 1, 1), "cancelRebind", { expectedOid = "legacy-1700000000777" }).reason == "NOT_OWNER"
    and O.state().pendingRebindByLegacyKey[1700000000777] ~= nil, "別人不能放棄這筆待轉項：NOT_OWNER，待轉項還在")
check(cmd(A5, "cancelRebind", { expectedOid = "legacy-12x" }).reason == "BAD_ARGS"
    and cmd(A5, "cancelRebind", { expectedOid = r5.oid }).reason == "BAD_ARGS", "待轉列 oid 格式不對（含一般紀錄的 UUID）：BAD_ARGS")
check(cmd(A5, "cancelRebind", { expectedOid = "legacy-1700000000778" }).reason == "NO_SUCH_RECORD", "沒有這筆待轉項：NO_SUCH_RECORD")
local cr = cmd(A5, "cancelRebind", { expectedOid = "legacy-1700000000777" })
local dropped, audited = false, false
for _, m in ipairs(outbox.alice) do if m.command == "fleetDelta" then for _, r in ipairs(m.payload.removes) do if r == "legacy-1700000000777" then dropped = true end end end end
for i = log7 + 1, #logLines do if logLines[i]:find("REBIND_CANCELLED legacy=1700000000777", 1, true) then audited = true end end
check(cr.ok and O.state().pendingRebindByLegacyKey[1700000000777] == nil and O.quotaUsed("alice") == used7 - 1 and dropped and audited,
    "車主放棄待轉項：刪掉、名額立刻少 1、車主收到撤列 delta、稽核 REBIND_CANCELLED")
local late = vehicle(9, 777, 7777, "Base.Van", 1, 1)
late:getModData().SQLID = 1700000000777
check(O.lookup(late) == "UNCLAIMED", "放棄後那台車才出現：不再轉給原車主（是沒綁定的車）")
-- 逾期
SB.RebindDeadlineDays = 1
nowMs = nowMs + 2 * 86400000
MG.expire(true)
check(O.state().pendingRebindByLegacyKey[1700000000104] == nil and O.quotaUsed("alice") == 2, "逾期未對上的待轉項刪除並釋放 quota")
SB.RebindDeadlineDays = 30
end

do
out("情境 P5：無法拆出原車號的舊資料不自動認車")
boot()
local rounded = 17000000001234568.0
local src, bad = {}, { -1, 42, 1700000000, 17000000010047, 1700000000101.5, "1700000000101",
    9007199254740992.0, rounded, 170000000012345664.0, 90071992547409968.0, 17000000002147477504.0 }
check(MVM.Migration.embedded(9007199254740991.0) == 740991, "double 仍能區分相鄰整數的上界可辨認")
gmd.MVCKByVehicleSQLID = src
for _, id in ipairs(bad) do src[id] = { OwnerPlayerID = "CaseName", CarModel = "Base.Van" } end
local van = vehicle(1, 1234568, 5001, "Base.Van")
van:getModData().SQLID = rounded
local a = player("importer", 0, 0, { admin = true })
activeMods["Mysterious Vehicle Claim Key"] = true
check(claim(a, van).reason == "LEGACY_CLAIMED", "舊 MOD 並存且舊表確實有該筆：不因數字失真就開放另綁")
activeMods["Mysterious Vehicle Claim Key"] = nil
local result = cmd(a, "adminMigration", { op = "IMPORT" })
check(result.ok and result.skipped == #bad and result.imported == 0 and result.pending == 0 and O.quotaUsed("CaseName") == 0
    and O.lookup(van) == "UNCLAIMED" and not O.state().migratedLegacyIds[rounded] and src[rounded].OwnerPlayerID == "CaseName",
    "無效 ID 一律略過：不認車、不占名額、舊表保留")
for _, id in ipairs({ 42, rounded }) do
    O.mapSet("pendingRebindByLegacyKey", id, { legacyVehicleId = id, ownerUser = "CaseName", vehicleScript = "Base.Van", importedAtMs = nowMs })
end
boot(GOS.snapshot(), true)
local other = vehicle(2, 1234568, 5002, "Base.Van")
for _, id in ipairs({ 42, rounded }) do
    other:getModData().SQLID = id
    local pending = O.state().pendingRebindByLegacyKey[id]
    check(O.lookup(other) == "UNCLAIMED" and pending and pending.ownerUser == "CaseName" and O.quotaUsed("CaseName") == 2,
        "重載舊帳本：待轉項原樣保留，不配給換號車或捨入後同號車 " .. tostring(id))
end
check(cmd(player("CaseName", 1, 1), "cancelRebind", { expectedOid = "legacy-17000000001234568" }).ok
    and O.quotaUsed("CaseName") == 1, "原車主仍能放棄既有待轉項")
local big = 1777000123123456
src[big] = { OwnerPlayerID = "CaseName", CarModel = "Base.Van" }
other:getModData().SQLID, other.sqlId = big, -1
local ok, again = MVM.Migration.importAll("importer")
check(ok and again.imported == 1 and again.rebound == 0 and O.lookup(other) == "UNCLAIMED"
    and O.state().pendingRebindByLegacyKey[big] ~= nil, "大舊 ID 遇到尚未取得原生車號的車，先留待轉")
other.sqlId = 123456
local state, owner = O.lookup(other)
check(state == "AUTHORIZED" and owner.ownerUser == "CaseName" and O.state().pendingRebindByLegacyKey[big] == nil,
    "六位車號就緒後照常轉正，保留車主登入名大小寫")
local zero, decoy = vehicle(3, 0, 5003, "Base.Van"), vehicle(4, 500, 5004, "Base.Van")
src[17000000000] = { OwnerPlayerID = "Zero", CarModel = "Base.Van" }
decoy:getModData().SQLID = 17000000000
local imported, z = MVM.Migration.importAll("importer")
check(imported and z.imported == 1 and z.rebound == 0 and O.lookup(decoy) == "UNCLAIMED",
    "原車號為 0 且原車在場：不能歸給另一台同型車")
zero:getModData().SQLID = 17000000000
local verdict, record = O.lookup(zero)
check(verdict == "AUTHORIZED" and record.ownerUser == "Zero" and O.state().pendingRebindByLegacyKey[17000000000] == nil,
    "原車號為 0 仍有效，原車載入時正常轉正")
end

do
out("情境 P5b：換號的車（MSW 拖車裝卸後 sqlId 換新、車身 SQLID 與車型保留）")
boot()
local ADm = player("adminM", 1, 1, { admin = true })
local L = { moved = 1700000000201, mm = 1700000000301, a1 = 1700000000401, a2 = 1700000000402, b = 1700000000501,
    c1 = 17000000012047, c2 = 17000000022047 }
local function entry(owner, model) return { OwnerPlayerID = owner, CarModel = model, ClaimDateTime = 1700000000 } end
gmd.MVCKByVehicleSQLID = { [L.moved] = entry("bob", "Base.SemiTruck"), [L.mm] = entry("bob", "Base.Van"),
    [L.a1] = entry("carol", "Base.Truck"), [L.a2] = entry("dave", "Base.Truck"), [L.b] = entry("erin", "Base.Pickup"),
    [L.c1] = entry("p0159", "Base.85chevyStepVan"), [L.c2] = entry("p0164", "Base.93fordF350") }
local function car(id, sqlId, model, legacy)
    local v = vehicle(id, sqlId, 8000 + id, model, 1, 1)
    v:getModData().SQLID = legacy
    return v
end
local moved = car(1, 700, "Base.SemiTruck", L.moved)   -- 換號：內嵌 201，現在 700
local wrongModel = car(2, 800, "Base.CarNormal", L.mm) -- 車型不同
local taken = car(3, 402, "Base.Truck", L.a1)          -- 換號後的 402 是 a2（同車型）內嵌的 sqlId
local fake = car(4, 900, "Base.Pickup", L.b)           -- 偽造：同型、b 的原車在場
local orig = car(5, 501, "Base.Pickup", L.b)
local stepVan = car(6, 3379, "Base.85chevyStepVan", L.c1) -- 撞號：2047 換到 3379，2047 回收給 F350
local f350 = car(7, 2047, "Base.93fordF350", L.c2)
local pend = O.state().pendingRebindByLegacyKey
local im = cmd(ADm, "adminMigration", { op = "IMPORT" })
local function owner(v) local verdict, rec = O.lookup(v); return verdict == "AUTHORIZED" and rec.ownerUser or nil end
local function logged(text) for _, l in ipairs(logLines) do if l:find(text, 1, true) then return true end end return false end
check(im.ok and im.imported == 7 and im.rebound == 4 and im.pending == 3, "匯入：規則 1／2 當場轉正 4 台，3 筆留待轉")
check(owner(moved) == "bob" and pend[L.moved] == nil and logged("REBOUND_MOVED"), "換號的車以規則 2 轉正（稽核 REBOUND_MOVED）")
check(owner(wrongModel) == nil and pend[L.mm] ~= nil and logged("REBIND_MISMATCH"), "車型不同一律不轉正")
check(owner(taken) == nil and pend[L.a1] ~= nil and pend[L.a2] ~= nil and logged("REBIND_MOVED_TAKEN"),
    "換號後的 sqlId 是另一筆同車型待轉項的內嵌 sqlId：不轉正")
taken:getModData().SQLID = L.a2
check(owner(taken) == "dave" and pend[L.a2] == nil and pend[L.a1] ~= nil, "那一筆的原車照規則 1 轉正")
check(owner(fake) == nil and owner(orig) == "erin" and logged("REBIND_MOVED_ORIGINAL_LOADED"),
    "原車在場時，偽造 SQLID 的同型車不轉正，原車照規則 1 轉正")
check(owner(stepVan) == "p0159" and owner(f350) == "p0164", "2047 撞號：換號的 StepVan 與拿到回收 2047 的 F350 各歸其主")
check(MVM.Migration.embedded(17000000012047) == 2047 and MVM.Migration.embedded(17000000010) == 0
    and MVM.Migration.embedded(1700000000) == nil and MVM.Migration.embedded(17000000010047) == nil, "內嵌 sqlId 拆出（前導 0 不是 sqlId）")
-- 匯入時還在 MSW 倉儲裡的車：卸車 addVehicleDebug 生車時（OnSpawnVehicleEnd）車身還沒有 SQLID，MSW 之後才還原 modData
L.stored = 1700000000601
gmd.MVCKByVehicleSQLID[L.stored] = entry("gina", "Base.Van")
check(cmd(ADm, "adminMigration", { op = "IMPORT" }).imported == 1 and pend[L.stored] ~= nil and not O.hasOutOfWorld(),
    "匯入時車在拖車倉儲裡：留為待轉項（帳本沒有移出世界的紀錄）")
local unloaded = vehicle(8, 777, 8008, "Base.Van", 1, 1)
local before = #logLines
fire("OnSpawnVehicleEnd", unloaded)
unloaded:getModData().SQLID = L.stored -- MSW 生車之後才還原車身 modData
fire("OnTick")
local got, moved2 = O.R.bySqlId[777] and O.R.bySqlId[777][1], false
for i = before + 1, #logLines do if logLines[i]:find("REBOUND_MOVED", 1, true) then moved2 = true end end
check(pend[L.stored] == nil and got ~= nil and got.ownerUser == "gina" and moved2,
    "卸下後下一個 tick 自行轉正（規則 2），不必等有人碰車或 10 分鐘掃描")
end

;(function()
out("情境 44：42.23 舊服登入名、保留與單名解除")
boot()
local st, api = O.state(), MinidoracatVehicleManagerAPI
local a, reader = player("Owner", 1, 1), player("reader", 1, 1)
local car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local oid = claim(a, car).oid
check(cmd(a, "addMember", { expectedOid = oid, username = "reader", actionBits = MVM.ACTIONS.TRACK }).ok,
    "舊服基準：只分享追蹤")
st.identityImportedAtMs, st.transferLog = nowMs, { marker = "old" }
O.mapSet("identityBindings", "Owner", { sid = 123, src = "IMPORT", move = 7 })
O.mapSet("identityBindings", "reader", { reserved = true, src = "IMPORT", atMs = nowMs })
O.mapSet("identityBindings", "alone", { reserved = true })
O.mapSet("identityBindings", "bad", { reserved = "unknown" })
O.mapSet("identityBindings", "broken", 1)
O.mapSet("quotaOverrides", "Owner", 7)
O.mapSet("guardOverrides", "Owner", 4)
local flat = GOS.snapshot()
boot(deepcopy(flat), true)
GOS.save()
boot(deepcopy(O.R.meta), true, true)
st = O.state()
check(O.ready() and st.identityImportedAtMs == flat.identityImportedAtMs and GOS.same(flat.transferLog, st.transferLog),
    "單檔轉分片重開：匯入時間與舊私有紀錄原樣留存")
for _, k in ipairs(O.SHARDED_MAPS) do check(GOS.same(flat[k], st[k]), "舊服重開逐表核對：" .. k) end
local ad = player("admin", 1, 1, { admin = true })
a, reader = player("Owner", 1, 1), player("reader", 1, 1)
local function tracks(p) return api.canTrackKeyId(p, car.keyId, car.script) end
check(O.principal(a) == "Owner" and tracks(a) and O.isAdmin(ad) and st.identityBindings.admin == nil,
    "舊綁定與匯入標記不參與登入、管理權和 Tesla 追蹤")
check(not tracks(player("owner")) and O.principal(player(" spaced ")) == " spaced ", "大小寫與空格保留原值")
local pet, split = player("pet"), player("other")
pet.animal, split.num = true, 1
check(not O.principal(pet) and not O.principal(split) and not O.principal(player(" 	")) and not O.principal(player("")),
    "動物、分割座位、空白和空登入名一律拒絕")
serverMode = false
check(O.principal(split) == "local:1" and not O.isAdmin(ad), "單機仍以本機欄位辨識，沒有多人管理員權限")
serverMode = true
a.name = "changed"
local denied = not O.principal(a)
a.name = "Owner"
local newer = player("Owner")
newer.onlineId = a.onlineId
check(denied and not O.principal(a) and not tracks(a) and O.principal(newer) == "Owner" and tracks(newer),
    "同物件改名後改回仍拒絕，同 onlineID 的新物件獨立判定")
check(not O.principal(reader) and not tracks(reader) and not O.principal(player("bad")) and not O.principal(player("broken")),
    "保留名、異常標記與損毀項目不放行")
local args = { username = "reader" }
check(cmd(newer, "adminReleaseName", args).reason == "NOT_ADMIN" and not O.principal(reader), "玩家不能解除保留")
cmd(ad, "adminList", {}, false)
local shown = {}
for _, row in ipairs(lastOf(ad, "adminSnapshot").players) do if row.reserved then shown[row.user] = true end end
check(shown.reader and shown.alone and not shown.bad and not shown.Owner, "管理頁列出沒有車的保留名，異常資料不顯示解除")
local picked = {}
FU.pickShown(picked, FU.adminItems({}, lastOf(ad, "adminSnapshot").players, "", {}))
check(picked.Owner and not picked.reader and not picked.alone, "管理頁全選保留正常車主，略過停用名稱")
check(cmd(ad, "adminSetQuota", { usernames = { "Owner", "alone" }, amount = 9 }).reason == "TARGET_LOCKED"
    and O.quotaBase("Owner") == 7 and O.R.denyAgg["admin|adminSetQuota||TARGET_LOCKED"]
    and O.R.denyAgg["Owner|adminReleaseName||NOT_ADMIN"], "過期的批次選取不部分改寫；拒絕更動及無管理權均有稽核")
check(cmd(ad, "adminReleaseName", { username = "bad" }).reason == "STALE_TARGET" and not O.principal(player("bad")),
    "不能把異常資料當作已知保留解除")
local rev = st.ledgerRevision
local ack = cmd(ad, "adminReleaseName", { username = "reader" })
local logged = false
for _, l in ipairs(logLines) do
    if l:find("NAME_RELEASE", 1, true) and l:find("admin", 1, true) and l:find("reader", 1, true) then logged = true end
end
check(ack.ok and logged and st.ledgerRevision == rev + 1 and st.identityBindings.reader.src == "IMPORT"
    and st.identityBindings.alone.reserved and lastOf(reader, "fleetSnapshot").rows[1].oid == oid,
    "單名解除留存原欄位、寫入稽核、更新在線者，不影響另一保留名")
check(tracks(reader) and not O.allowsRecord(reader, rec(oid), "DRIVE") and not O.allowsRecord(reader, rec(oid), "MANAGE")
    and GOS.same(flat.recordsByOid, st.recordsByOid), "解除後只有原分享的追蹤權，無駕駛或管理權，車籍逐欄相同")
check(cmd(ad, "adminReleaseName", { username = "reader" }).reason == "STALE_TARGET" and st.ledgerRevision == rev + 1,
    "舊畫面再確認不能重做解除")
GOS.save()
boot(deepcopy(O.R.meta), true, true)
check(O.ready() and tracks(player("reader")) and not O.principal(player("alone")), "分片重開後單名解除與其他保留仍生效")
local e = { ownerUser = "alone", importedAtMs = nowMs - 30 * 86400000, transferPausedAtMs = nowMs, legacyVehicleId = 42 }
O.mapSet("pendingRebindByLegacyKey", 42, e)
nowMs = nowMs + 120000
MVM.Migration.expire(true, nil)
O.state().identityBindings.alone.reserved = false
MVM.Migration.expire(true, nil)
check(O.state().pendingRebindByLegacyKey[42] and e.holdMs == 120000 and not e.transferPausedAtMs,
    "舊待轉跨過期限，解除保留後補 120000 ms，期限當下仍保留")
nowMs = nowMs + 1
MVM.Migration.expire(true, nil)
check(not O.state().pendingRebindByLegacyKey[42], "待轉還原後超過期限 1 ms 才到期")
do
    boot()
    O.ready()
    local t, st0 = nowMs, O.state()
    local admin = player("adm", 1, 1, { admin = true })
    local function due(id, user)
        local v = vehicle(id, id + 10, id + 100, "Base.CarNormal", 1, 1)
        local r = O.createRecord(user, v, O.hostPart(v, nil))
        O.beginRelease(r, "REPORT_LOST")
        r.releaseDueAtMs = t + 60000
        return r
    end
    local hold, other = due(1, "reserved"), due(2, "other")
    hold.lockKeepUntilMs = t + 80000
    O.mapSet("identityBindings", "reserved", { reserved = true })
    st0.lastMaintAtMs = t
    local pending = { ownerUser = "reserved", importedAtMs = t - 30 * 86400000, legacyVehicleId = 96 }
    O.mapSet("pendingRebindByLegacyKey", 96, pending)
    nowMs = t + 86400000 - 300
    local unlock = cmd(admin, "adminReleaseName", { username = "reserved" })
    check(unlock.ok and hold.releaseDueAtMs == nowMs + 60000 and hold.lockKeepUntilMs == nowMs + 80000
        and not hold.transferPaused and st0.ownerActivity.reserved.lastSuccessfulLoginAtMs == nowMs
        and pending.holdMs == 86400000 and not pending.transferPausedAtMs and other.recordState == "PENDING_RELEASE",
        "舊服開機首輪前解保留：補足停機 1 天，租約保留／待釋出／閒置／MVCK 期限各順延一次，不釋出其他車")
    O.maintain(true, nil)
    MVM.Migration.expire(true, nil)
    check(hold.recordState == "PENDING_RELEASE" and hold.releaseDueAtMs == nowMs + 60000 and other.recordState == "RELEASED"
        and st0.pendingRebindByLegacyKey[96] and pending.holdMs == 86400000, "例行維護不重複補時、正常清理其他帳號")
end
local broken = GOS.snapshot()
broken.identityBindings = "unreadable"
boot(broken, true)
check(not O.ready() and not O.principal(player("Owner")) and O.R.meta.identityBindings == "unreadable",
    "舊單檔保留表讀不出來時鎖定，不能清空當無保留")
end)();

out("情境 13c：管理員總表分段（引擎送出緩衝區 1 MB）")
do
    -- TableNetworkUtils 格式：型別 1 byte；字串 2 byte 長度＋UTF-8；數字 8 byte；布林 1 byte；table 4 byte 筆數＋鍵值
    local function sz(v)
        local t = type(v)
        if t == "string" then return 1 + 2 + #v end
        if t == "number" then return 1 + 8 end
        if t == "boolean" then return 1 + 1 end
        if t == "table" then
            local n = 1 + 4
            for k, x in pairs(v) do n = n + sz(k) + sz(x) end
            return n
        end
        return 0
    end
    boot()
    local ADMC = player("admin", 1, 1, { admin = true })
    -- 最壞情況：5000 位 50 字元帳號各一台車，車名 64 bytes、車型 100 字元、隔離原因、四個時間座標欄位、租約鎖定與保留截止都有值
    local users = {}
    for i = 1, 5000 do
        local u = string.format("%s%05d", string.rep("u", 45), i)
        users[i] = u
        local p = player(u, 1, 1)
        local a = claim(p, vehicle(i, 100000 + i, 500000 + i, "Base." .. string.rep("V", 95), 1, 1))
        local r = rec(a.oid)
        r.customName, r.quarantineReason = string.rep("n", 64), string.rep("R", 32)
        r.lastKnownX, r.lastKnownY, r.lastKnownAtMs, r.releaseDueAtMs = 12345.678, 9876.543, nowMs, nowMs + 86400000
        r.lock, r.lockKeepUntilMs = "RENT", nowMs + 86400000
        online[#online] = nil
    end
    local function parts(p)
        local box, last = outbox[p.name], nil
        for i = #box, 1, -1 do if box[i].command == "adminSnapshot" then last = box[i].payload.id; break end end
        local list = {}
        for _, m in ipairs(box) do if m.command == "adminSnapshot" and m.payload.id == last then list[#list + 1] = m.payload end end
        return list
    end
    local function sameList(a, b, key)
        if a == nil or b == nil or #a ~= #b then return false end
        local idx = {}
        for _, x in ipairs(b) do idx[x[key]] = x end
        for _, x in ipairs(a) do
            local y = idx[x[key]]
            if y == nil then return false end
            for k, v in pairs(x) do if type(v) ~= "table" and y[k] ~= v then return false end end
            for k, v in pairs(y) do if type(v) ~= "table" and x[k] ~= v then return false end end
        end
        return true
    end
    local function deliver(list, order)
        for _, i in ipairs(order) do MVM.clientReceive("adminSnapshot", list[i]) end
    end
    local function range(a, b) local o = {}; for i = a, b do o[#o + 1] = i end; return o end
    -- 不分段的同一份資料作為比對基準
    local per0 = S.ADMIN_PART_ITEMS
    S.ADMIN_PART_ITEMS = 1e9
    local t0 = nowMs -- 已載入的車帶掃描時間：每次比對前把時鐘撥回同一刻，才能逐欄比
    cmd(ADMC, "adminList", {}, false)
    local whole = parts(ADMC)[1]
    S.ADMIN_PART_ITEMS = per0
    nowMs = t0
    cmd(ADMC, "adminList", {}, false)
    local ps = parts(ADMC)
    local maxSize, shape = 0, #ps >= 3
    for i, pt in ipairs(ps) do
        maxSize = math.max(maxSize, sz(pt))
        if pt.part ~= i or pt.parts ~= #ps then shape = false end
    end
    out(string.format("  info  5000 位＋5000 筆：%d 段，最大一段 %d bytes（不分段 %d bytes）", #ps, maxSize, sz(whole)))
    check(shape and maxSize < 200 * 1024 and sz(whole) > 1000000, "最壞情況（不分段會超過 1 MB）：每段依序編號，序列化後都小於 200 KB")
    check(ps[1].ok == true and ps[1].defaultQuota == 3 and ps[2].ok == nil and ps[2].defaultQuota == nil, "meta 只放在第 1 段")
    local CB = MVM.Client.buckets
    CB.admin = nil
    deliver(ps, range(1, #ps))
    local b = CB.admin
    check(sameList(b.admin, whole.rows, "oid") and sameList(b.adminPlayers, whole.players, "user") and #b.adminPlayers == 5000
        and b.adminDefaultQuota == 3 and b.adminPending == nil, "client 收齊後重組的列與玩家和不分段時完全相同")
    nowMs = t0
    cmd(ADMC, "adminList", {}, false)
    local rev = parts(ADMC)
    CB.admin = nil
    local order = {}
    for i = #rev, 1, -1 do order[#order + 1] = i end
    deliver(rev, order)
    check(CB.admin ~= nil and sameList(CB.admin.admin, whole.rows, "oid") and sameList(CB.admin.adminPlayers, whole.players, "user"),
        "段到達順序不同也依段號重組成同一份資料")
    -- 缺段：其他段都到了也不套用
    b = CB.admin
    local before = b.adminPlayers
    cmd(ADMC, "adminList", {}, false)
    local miss = parts(ADMC)
    local most = range(1, #miss)
    table.remove(most, 2)
    deliver(miss, most)
    check(b.adminPlayers == before and b.adminPending ~= nil, "缺一段：不套用半套資料，保留上一份完整總表")
    -- 新 id 丟掉舊的未完成段：A 前半＋B 後半不能湊成一份；B 補齊前半才套用 B
    cmd(ADMC, "adminList", {}, false)
    local A = parts(ADMC)
    O.mapSet("quotaOverrides", users[1], 9)
    cmd(ADMC, "adminList", {}, false)
    local B = parts(ADMC)
    local k = math.floor(#A / 2)
    deliver(A, range(1, k))
    deliver(B, range(k + 1, #B))
    local mixed = b.adminPlayers ~= before
    deliver(B, range(1, k))
    local custom = false
    for _, pl in ipairs(b.adminPlayers) do if pl.user == users[1] then custom = pl.custom == true and pl.base == 9 end end
    check(#A == #B and not mixed and custom and #b.adminPlayers == 5000, "收到新 id 就丟掉舊的未完成段，只套用收齊的新總表")
    O.mapSet("quotaOverrides", users[1], nil)
    CB.admin = nil
end

out("植入違規自檢：授權若讀車身 modData 會被情境 8 抓到")
do
    local realCanUse = O.canUse
    O.canUse = function(actor, v, action)
        if v.bodyMd and v.bodyMd.MinidoracatVehicleManager then return true, "BODY" end
        return realCanUse(actor, v, action)
    end
    boot()
    A, B = player("alice", 0, 0), player("bob", 1, 1)
    car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
    claim(A, car)
    car.bodyMd = { MinidoracatVehicleManager = { oid = "x" } }
    check(O.canUse(B, car, "DRIVE") == true, "（預期）植入的錯誤實作讓 bob 通過——證明斷言能分辨")
    O.canUse = realCanUse
    check(O.canUse(B, car, "DRIVE") == false, "還原後 bob 被拒")
end

-- ===== Phase 2：動作防護 =====
MDAD = { FAIL_GENERIC = "UI_FAIL", applied = 0 }
function MDAD.getDevicePart(v, kind) return v:getPartById(kind == "nav" and "MDADGPS" or "MDADAutopilot") end
function MDAD.applyDeviceChange(player, vehicle, kind, install, itemId)
    MDAD.applied = MDAD.applied + 1
    if MDAD.onApply then MDAD.onApply(vehicle, kind, install, itemId) end -- 情境要裝置槽動作真的改零件時設
    return true
end
BaseVehicle, __classmetatables = { class = "BaseVehicleClass" }, { BaseVehicleClass = { __index = VEHICLE_METHODS } }
fire("OnServerStarted")
BaseVehicle, __classmetatables = nil, nil

local function A(cls, fields) fields.Type = cls; return fields end
local function stage(a, st) return _G[a.Type][st](a) end
local function intent(p, cls, v, partId)
    cmd(p, "prepareAction", { class = cls, vehicleId = v.id, partId = partId }, false)
end
local function calls(key) return vanillaCalls[key] or 0 end
local function lastEnforcement(p) return lastOf(p, "enforcement") end

out("情境 P2-1：未綁定車照原版走，不要求 intent")
boot()
local OW, ST = player("owner", 1, 1), player("stranger", 1, 1)
local car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1, { "Engine", "Battery", "DoorFrontLeft", "EngineDoor", "TrunkDoor", "TireFrontLeft", "GasTank", "MDADGPS" })
local a = A("ISUninstallVehiclePart", { character = ST, part = car.parts.Battery, vehicle = car })
check(stage(a, "complete") == true and calls("ISUninstallVehiclePart.complete") == 1, "未綁定車：陌生人拆零件照原版")

out("情境 P2-2：受保護車——owner 需 intent；陌生人拒絕並推回")
local claimAck = claim(OW, car)
check(claimAck and claimAck.ok, "owner 綁定")
intent(OW, "ISUninstallVehiclePart", car, "Battery")
a = A("ISUninstallVehiclePart", { character = OW, part = car.parts.Battery, vehicle = car })
check(stage(a, "complete") == true and calls("ISUninstallVehiclePart.complete") == 2, "owner 有 intent → 放行")
a = A("ISUninstallVehiclePart", { character = OW, part = car.parts.Battery, vehicle = car })
check(stage(a, "complete") == false and calls("ISUninstallVehiclePart.complete") == 2, "intent 已消費：再來一次（冒充）被拒")
check(logLines[#logLines]:find("ACTOR_MISMATCH", 1, true) ~= nil, "冒充寫 ACTOR_MISMATCH audit")
local txBefore = (tx.item or 0)
a = A("ISUninstallVehiclePart", { character = ST, part = car.parts.Battery, vehicle = car })
check(stage(a, "complete") == false and calls("ISUninstallVehiclePart.complete") == 2, "陌生人拆零件：原版 complete 未執行")
check((tx.item or 0) == txBefore + 1 and (tx.condition or 0) >= 1, "拒絕後推回零件與耐久")
local enf = lastEnforcement(ST)
check(enf and enf.reason == "NOT_AUTHORIZED" and enf.to == "stranger", "拒絕原因只送給動作者")
check(enf.need == "SALVAGE" and enf.owner == rec(claimAck.oid).ownerUser and enf.owner ~= nil,
    "adapter 拒絕通知帶缺的權限（拆零件＝SALVAGE）與車主")
-- intent 綁 class／車／零件：別的零件或別台車不能挪用
intent(OW, "ISUninstallVehiclePart", car, "Engine")
a = A("ISUninstallVehiclePart", { character = OW, part = car.parts.Battery, vehicle = car })
check(stage(a, "complete") == false, "intent 的 partId 不符 → 拒")

out("情境 P2-3：REPAIR／SALVAGE 互不隱含")
local RP = player("repairer", 1, 1)
local r = rec(claimAck.oid)
cmd(OW, "addMember", { expectedOid = r.oid, username = "repairer", actionBits = MVM.ACTIONS.REPAIR })
intent(RP, "ISInstallVehiclePart", car, "Battery")
check(stage(A("ISInstallVehiclePart", { character = RP, part = car.parts.Battery, vehicle = car }), "complete") == true, "REPAIR 可安裝")
intent(RP, "ISUninstallVehiclePart", car, "Battery")
check(stage(A("ISUninstallVehiclePart", { character = RP, part = car.parts.Battery, vehicle = car }), "complete") == false, "REPAIR 不能拆")
intent(RP, "ISDeflateTire", car, "TireFrontLeft")
check(stage(A("ISDeflateTire", { character = RP, part = car.parts.TireFrontLeft, vehicle = car }), "complete") == false, "REPAIR 不能放氣")
intent(RP, "ISInflateTire", car, "TireFrontLeft")
check(stage(A("ISInflateTire", { character = RP, part = car.parts.TireFrontLeft, vehicle = car }), "complete") == true, "REPAIR 可打氣")
intent(RP, "ISOpenVehicleDoor", car, "EngineDoor")
check(stage(A("ISOpenVehicleDoor", { character = RP, part = car.parts.EngineDoor, vehicle = car }), "complete") == true, "REPAIR 可開引擎蓋")
intent(RP, "ISOpenVehicleDoor", car, "DoorFrontLeft")
check(stage(A("ISOpenVehicleDoor", { character = RP, part = car.parts.DoorFrontLeft, vehicle = car }), "complete") == false, "REPAIR 不能開車門")
cmd(OW, "addMember", { expectedOid = r.oid, username = "repairer", actionBits = MVM.ACTIONS.REPAIR + MVM.ACTIONS.CARGO })
intent(RP, "ISOpenVehicleDoor", car, "TrunkDoor")
check(stage(A("ISOpenVehicleDoor", { character = RP, part = car.parts.TrunkDoor, vehicle = car }), "complete") == true, "CARGO 可開後車廂")

out("情境 P2-4：加油／抽油四個 lifecycle 全擋")
local can = { synced = 0 }
function can:syncItemFields() self.synced = self.synced + 1 end
a = A("ISTakeGasolineFromVehicle", { character = ST, part = car.parts.GasTank, vehicle = car, item = can })
stage(a, "serverStart"); stage(a, "update"); local cres = stage(a, "complete"); stage(a, "serverStop")
check(calls("ISTakeGasolineFromVehicle.serverStart") == 0 and calls("ISTakeGasolineFromVehicle.update") == 0
    and calls("ISTakeGasolineFromVehicle.serverStop") == 0 and cres == false, "抽油：serverStart／update／complete／serverStop 都沒呼叫原版")
check(can.synced >= 1 and (tx.moddata or 0) >= 1, "抽油拒絕後推回油箱與油桶")
local enfCount = 0
for _, m in ipairs(outbox.stranger) do if m.command == "enforcement" then enfCount = enfCount + 1 end end
a = A("ISAddGasolineToVehicle", { character = ST, part = car.parts.GasTank, vehicle = car, item = can })
stage(a, "serverStart"); stage(a, "update"); stage(a, "complete"); stage(a, "serverStop")
local enfCount2 = 0
for _, m in ipairs(outbox.stranger) do if m.command == "enforcement" then enfCount2 = enfCount2 + 1 end end
check(enfCount2 == enfCount + 1, "同一動作四個 stage 只通知一次")

out("情境 P2-5：目標不一致與砸窗解析")
local other = vehicle(2, 202, 5002, "Base.CarNormal", 1, 1)
intent(OW, "ISUninstallVehiclePart", car, "Battery")
a = A("ISUninstallVehiclePart", { character = OW, part = car.parts.Battery, vehicle = other })
check(stage(a, "complete") == false and a._mvmReason == "TARGET_MISMATCH", "action.vehicle 與零件所屬車不同 → 拒")
local win = { _cls = "VehicleWindow", part = car.parts.DoorFrontLeft }
function win:getPart() return self.part end
a = A("ISSmashWindow", { character = ST, window = win, vehiclePart = other.parts.Engine })
check(stage(a, "complete") == false and calls("ISSmashWindow.complete") == 0, "砸窗以 window 所屬車判定，不信 vehiclePart")
a = A("ISSmashWindow", { character = ST, window = { _cls = "IsoWindow" } })
check(stage(a, "complete") == true, "建築窗戶不經本 MOD")
a = A("ISSmashVehicleWindow", { character = ST, part = car.parts.DoorFrontLeft, vehicle = car })
check(stage(a, "complete") == false and calls("ISSmashVehicleWindow.complete") == 0, "ISSmashVehicleWindow（原版無呼叫點）也要權限")
intent(OW, "ISSmashVehicleWindow", car, "DoorFrontLeft")
a = A("ISSmashVehicleWindow", { character = OW, part = car.parts.DoorFrontLeft, vehicle = car })
check(stage(a, "complete") == true and calls("ISSmashVehicleWindow.complete") == 1, "車主有 intent 時照原版砸自己的車窗")
do -- 分割畫面第 2～4 位玩家的名稱由客戶端自由填：與車主同名也不是車主
    local coop = player("owner")
    coop.num = 1
    check(O.principal(coop) == nil and O.canUse(coop, car, "DRIVE") == false, "分割畫面玩家沒有身分：與車主同名也不能駕駛")
    check(O.principal(OW) == "owner" and O.canUse(OW, car, "DRIVE") == true, "同名的主玩家（序號 0）才是車主")
end

out("情境 P2-6：虛擬鑰匙三個 adapter")
car.seats[0] = OW; OW.vehicle = car
intent(OW, "ISStartVehicleEngine", car)
local sa = A("ISStartVehicleEngine", { character = OW })
check(stage(sa, "complete") == true and car.started == true and calls("ISStartVehicleEngine.complete") == 0, "owner 無鑰匙：tryStartEngine(true)")
SB.VirtualKey = false
car.started = nil
intent(OW, "ISStartVehicleEngine", car)
stage(A("ISStartVehicleEngine", { character = OW }), "complete")
check(car.started == false and calls("ISStartVehicleEngine.complete") == 1, "VirtualKey 關閉 → 原版鑰匙規則")
SB.VirtualKey = true
car.seats[0] = nil; OW.vehicle = nil
car.parts.DoorFrontLeft.door.locked = true
intent(OW, "ISUnlockVehicleDoor", car, "DoorFrontLeft")
local doorTx = tx.door or 0
check(stage(A("ISUnlockVehicleDoor", { character = OW, part = car.parts.DoorFrontLeft, vehicle = car }), "complete") == true
    and car.parts.DoorFrontLeft.door.locked == false and (tx.door or 0) == doorTx + 1, "owner 權威解鎖並 transmitPartDoor")
intent(OW, "ISOpenVehicleDoor", car, "DoorFrontLeft")
stage(A("ISOpenVehicleDoor", { character = OW, part = car.parts.DoorFrontLeft, vehicle = car }), "complete")
check(car.previouslyEntered == true, "owner 開門前 setPreviouslyEntered(true)（不觸發警報）")
car.previouslyEntered = nil
intent(ST, "ISOpenVehicleDoor", car, "DoorFrontLeft")
stage(A("ISOpenVehicleDoor", { character = ST, part = car.parts.DoorFrontLeft, vehicle = car }), "complete")
check(car.previouslyEntered == nil, "陌生人開門被拒，不動警報狀態")

out("情境 P2-7：包裝冪等與被覆寫後重包")
local before = calls("ISInstallVehiclePart.complete")
G.install("again")
intent(OW, "ISInstallVehiclePart", car, "Battery")
stage(A("ISInstallVehiclePart", { character = OW, part = car.parts.Battery, vehicle = car }), "complete")
check(calls("ISInstallVehiclePart.complete") == before + 1, "重跑 install 不會重複包裝")
local ours = ISInstallVehiclePart.complete
ISInstallVehiclePart.complete = function(self) return ours(self) end -- 後載 MOD 覆寫且呼叫下游
local nrew = G.R.rewraps
G.install("recheck")
check(G.R.rewraps == nrew + 1 and logLines[#logLines]:find("ADAPTER_REWRAPPED", 1, true) ~= nil, "被覆寫 → 重包並 audit")
intent(OW, "ISInstallVehiclePart", car, "Battery")
check(stage(A("ISInstallVehiclePart", { character = OW, part = car.parts.Battery, vehicle = car }), "complete") == true,
    "雙層包裝下 intent 只消費一次，owner 仍放行")
check(stage(A("ISInstallVehiclePart", { character = ST, part = car.parts.Battery, vehicle = car }), "complete") == false,
    "雙層包裝下陌生人仍被拒")

out("情境 P2-8：AutoDrive 裝置槽")
local applied = MDAD.applied
local ok1 = MDAD.applyDeviceChange(ST, car, "nav", true, 1)
check(ok1 == false and MDAD.applied == applied, "陌生人裝 GPS → 拒，AutoDrive 未執行")
check(MDAD.applyDeviceChange(RP, car, "nav", true, 1) == true, "REPAIR grantee 可裝")
check(MDAD.applyDeviceChange(RP, car, "nav", false) == false, "REPAIR grantee 不能卸（需 SALVAGE）")
check(MDAD.applyDeviceChange(ST, other, "nav", true, 1) == true, "未綁定車照 AutoDrive 原行為")

out("情境 P2-9：prepareAction 驗證")
local nIntent = #(G.R.intents.stranger or {})
cmd(ST, "prepareAction", { class = "IS Bad;Class", vehicleId = 1 }, false)
check(#(G.R.intents.stranger or {}) == nIntent, "非法 class 名稱不記 intent")
cmd(ST, "prepareAction", { class = "ISOpenVehicleDoor", vehicleId = 1, partId = "DoorFrontLeft", owner = "x" }, false)
check(#(G.R.intents.stranger or {}) == nIntent, "夾帶未知欄位不記 intent")
for i = 1, 80 do G.onIntent(ST, "stranger", { class = "ISOpenVehicleDoor", vehicleId = 1 }) end
check(#G.R.intents.stranger == 64, "每人 intent 有上限")
check(lastOf(ST, "mutationAck") == nil or lastOf(ST, "mutationAck").requestKind ~= "prepareAction", "prepareAction 不回 ACK")

out("情境 P2-9b：動作在佇列裡等很久才輪到")
;(function() -- 主程式的區域變數快滿了，用函式隔開
    boot()
    local OW, ST, MB = player("owner", 1, 1), player("stranger", 1, 1), player("member", 1, 1)
    local v = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1, { "Engine", "Battery", "DoorFrontLeft", "TireFrontLeft", "GasTank" })
    local oid = claim(OW, v).oid
    local function grant(bits) cmd(OW, "addMember", { expectedOid = oid, username = "member", actionBits = bits }) end
    -- 內建清單沒有的動作（別的 MOD 登記的）也要一樣
    vclass("LongJob", { "complete" })
    MinidoracatVehicleManagerAPI.registerActionAdapter({ class = "LongJob", action = "REPAIR", vehicleOf = function(a) return a.vehicle end, stages = { "complete" } })
    G.install("P2-9b")
    -- 三個判定時機（做完才判、中止時判、開始就判），加第三方登記的；最後一個是這種動作之後的階段
    local KINDS = { { "ISUninstallVehiclePart", "Battery", "complete" }, { "ISInflateTire", "TireFrontLeft", "complete" },
        { "ISInflateTire", "TireFrontLeft", "serverStop" }, { "ISTakeGasolineFromVehicle", "GasTank", "serverStart", { "update", "complete" } },
        { "LongJob", nil, "complete" } }
    local function run(p, k) -- 回傳：原版有沒有跑、拒絕原因
        local a = A(k[1], { character = p, part = k[2] and v.parts[k[2]], vehicle = v, item = { syncItemFields = function() end } })
        local n = calls(k[1] .. "." .. k[3])
        stage(a, k[3])
        return calls(k[1] .. "." .. k[3]) == n + 1, a._mvmReason, a
    end
    local function waited(p, k, ms) intent(p, k[1], v, k[2]); nowMs = nowMs + ms; return run(p, k) end
    grant(MVM.ACTIONS.REPAIR + MVM.ACTIONS.SALVAGE + MVM.ACTIONS.FUEL)
    for _, k in ipairs(KINDS) do
        local ok = true
        for _, p in ipairs({ OW, MB }) do
            for _, ms in ipairs({ 1000, 180000, 180001, 1800000, 7200000 }) do ok = ok and waited(p, k, ms) end
        end
        local name = k[1] .. "." .. k[3]
        check(ok, name .. "：車主與有權限的成員，排隊 1 秒到兩小時才輪到都放行")
        local late, why = waited(OW, k, 7200001)
        check(not late and why == "ACTOR_MISMATCH", name .. "：超過兩小時才輪到 → 擋")
        local first, _, a = waited(OW, k, 1800000)
        local again, twice = run(OW, k)
        check(first and not again and twice == "ACTOR_MISMATCH", name .. "：等很久的那一筆也只能用一次")
        for _, st in ipairs(k[4] or {}) do -- 開始時用掉了，做到兩小時以後的階段照常
            nowMs = nowMs + 7300000
            local n = calls(k[1] .. "." .. st)
            stage(a, st)
            check(calls(k[1] .. "." .. st) == n + 1, name .. "：已經開始的動作，過了兩小時 " .. st .. " 照常")
        end
        local other, refusal = waited(ST, k, 1800000)
        check(not other and refusal == "NOT_AUTHORIZED", name .. "：沒權限的人等很久一樣擋")
    end
    -- 排隊途中收回權限；別的動作、別的零件的那一筆不能挪用
    for _, k in ipairs(KINDS) do intent(MB, k[1], v, k[2]) end
    nowMs = nowMs + 200000
    grant(MVM.ACTIONS.PASSENGER)
    local allowed = false
    for _, k in ipairs(KINDS) do local ok, why = run(MB, k); allowed = allowed or ok or why ~= "NOT_AUTHORIZED" end
    check(not allowed, "排隊途中權限被收回：輪到時每一種都擋")
    intent(OW, "ISUninstallVehiclePart", v, "Engine")
    intent(OW, "ISInstallVehiclePart", v, "Battery")
    nowMs = nowMs + 200000
    local ok, why = run(OW, KINDS[1])
    check(not ok and why == "ACTOR_MISMATCH", "等了很久的別種動作、別的零件不能拿來用")
    -- 每人 64 筆，滿了先丟最早的；別人的不影響
    G.R.intents = {}
    local function fill(n) for _ = 1, n do G.onIntent(OW, "owner", { class = "ISOpenVehicleDoor", vehicleId = 1, partId = "DoorFrontLeft" }) end end
    intent(OW, "ISUninstallVehiclePart", v, "Battery"); fill(63)
    for _ = 1, 64 do G.onIntent(ST, "stranger", { class = "ISOpenVehicleDoor", vehicleId = 1 }) end
    nowMs = nowMs + 200000
    local kept = run(OW, KINDS[1])
    G.R.intents = {}
    intent(OW, "ISUninstallVehiclePart", v, "Battery"); fill(64)
    local _, dropped = run(OW, KINDS[1])
    check(kept and dropped == "ACTOR_MISMATCH", "後面再排 63 個：最早那一筆還在；第 64 個進來才擠掉它")
    -- 剛好兩小時的那一刻又排了別的動作：清過期的不能把還有效的那一筆一起清掉
    intent(OW, "ISUninstallVehiclePart", v, "Battery")
    nowMs = nowMs + 7200000
    fill(1)
    check(run(OW, KINDS[1]), "剛好兩小時、同一刻又排別的動作：原本那一筆照常放行")
end)()

out("情境 P2-10：watchdog 佔座與拖掛")
boot()
OW, ST = player("owner", 1, 1), player("stranger", 1, 1)
local ADM = player("admin", 1, 1, { admin = true })
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
claim(OW, car)
car.seats[1] = ST; ST.vehicle = car
G.watchdog()
check(lastEnforcement(ST) and lastEnforcement(ST).action == "OCCUPANCY" and ST.vehicle == car, "action 1：只通知不移出")
nowMs = nowMs + 500
G.watchdog()
local n1 = 0
for _, m in ipairs(outbox.stranger) do if m.command == "enforcement" then n1 = n1 + 1 end end
check(n1 == 1, "未到 WatchdogIntervalSeconds 不重查")
SB.WatchdogAction = 2
nowMs = nowMs + 1000
G.watchdog()
check(ST.vehicle == nil and ST.lastChange == "EXIT_VEHICLE", "action 2：先 EXIT_VEHICLE 再 server exit")
SB.WatchdogAction = 1
cmd(ADM, "setAdminOverride", { enabled = true })
car.seats[0] = ADM; ADM.vehicle = car
local logs = #logLines
nowMs = nowMs + 1000; G.watchdog(); nowMs = nowMs + 1000; G.watchdog()
local bypass = 0
for i = logs + 1, #logLines do if logLines[i]:find("ADMIN_BYPASS", 1, true) then bypass = bypass + 1 end end
check(bypass == 0 and lastEnforcement(ADM) == nil, "越權中的 admin 在車上：watchdog 不執法、也不洗 ADMIN_BYPASS")
car.seats[0] = nil; ADM.vehicle = nil
(function() -- 主 chunk 區域變數已滿 200：拖掛對帳（解開拖掛、通知被拖車的車主）
local function notices() local n = 0; for _, m in ipairs(outbox.owner) do if m.command == "notice" then n = n + 1 end end; return n end
local _, r = O.lookup(car)
local n0 = notices()
local tower = vehicle(2, 202, 5002, "Base.CarNormal", 1, 1)
tower.seats[0] = ST; ST.vehicle = tower; tower.towing = car
nowMs = nowMs + 1000; G.watchdog()
local note = lastOf(OW, "notice")
check(tower.broken == 1 and tower.towing == nil, "陌生人拖走受保護車 → breakConstraint")
check(notices() == n0 + 1 and note.key == "IGUI_MVM_Notice_TowDetached" and note.oid == r.oid and note.who == "stranger"
    and note.bad == true, "解開拖掛時通知被拖車的車主：哪台車、誰坐上了牽引車")
local ownTow = vehicle(3, 303, 5003, "Base.CarNormal", 1, 1)
ownTow.seats[0] = OW; OW.vehicle = ownTow; ownTow.towing = car
nowMs = nowMs + 1000; G.watchdog()
check(ownTow.broken == nil and notices() == n0 + 1, "owner 拖自己的車不解除、不通知")
r.lock = "RENT"
nowMs = nowMs + 1000; G.watchdog()
check(ownTow.broken == 1 and notices() == n0 + 1, "車主拖自己被租用鎖定的車：照樣解開，但不通知自己")
r.lock = nil
end)();
-- coverage：100 人、每 0.25 秒最多 25 人，1 秒（一個週期）內全數檢查；0.25 秒內不重跑
boot()
for i = 1, 100 do player("p" .. i, 1, 1) end
local t1 = nowMs
for _ = 1, 4 do nowMs = nowMs + 250; G.watchdog() end
local cnt = 0
for _, due in pairs(G.R.due) do if due > t1 then cnt = cnt + 1 end end
t1 = G.R.lastRun
nowMs = nowMs + 100; G.watchdog()
check(cnt == 100 and G.R.lastRun == t1, "100 位在線玩家、每 0.25 秒 25 人：1 秒內全數檢查過，0.25 秒內不重跑")
-- 系統時鐘往回跳：watchdog 照樣巡查、每人的下次檢查時間重排，不停到時鐘追回來
nowMs = nowMs - 3600000
for _ = 1, 4 do nowMs = nowMs + 250; G.watchdog() end
cnt = 0
for _, due in pairs(G.R.due) do if due > nowMs - 1000 and due <= nowMs + 1000 then cnt = cnt + 1 end end
check(G.R.lastRun == nowMs and cnt == 100, "時鐘往回跳 → watchdog 照樣每 0.25 秒跑、1 秒內 100 人全數重查")
nowMs = nowMs + 3600000

out("情境 P2-11：燒毀車拆解入口不能拆受保護車")
boot()
OW, ST = player("owner", 1, 1), player("stranger", 1, 1)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local bAck = claim(OW, car)
local bres = ISRemoveBurntVehicle.complete(A("ISRemoveBurntVehicle", { character = ST, vehicle = car }))
check(bres == false and not car.removed and rec(bAck.oid).recordState == "ACTIVE", "陌生人對受保護的好車用燒毀拆解 → 拒，車與紀錄不變")
intent(OW, "ISRemoveBurntVehicle", car)
ISRemoveBurntVehicle.complete(A("ISRemoveBurntVehicle", { character = OW, vehicle = car }))
check(car.removed and rec(bAck.oid).recordState == "DESTROYED", "車主自己拆 → 照原版移除並 DESTROYED")

out("情境 P2-12：動作進行中撤權，後續 stage 停止")
boot()
OW = player("owner", 1, 1)
local FU2 = player("fueler", 1, 1)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1, { "Engine", "Battery", "GasTank" })
local fAck = claim(OW, car)
cmd(OW, "addMember", { expectedOid = fAck.oid, username = "fueler", actionBits = MVM.ACTIONS.FUEL })
intent(FU2, "ISTakeGasolineFromVehicle", car, "GasTank")
local fcan = { syncItemFields = function() end }
local fa = A("ISTakeGasolineFromVehicle", { character = FU2, part = car.parts.GasTank, vehicle = car, item = fcan })
local u0 = calls("ISTakeGasolineFromVehicle.update")
stage(fa, "serverStart"); stage(fa, "update")
check(calls("ISTakeGasolineFromVehicle.update") == u0 + 1, "有 FUEL 的成員：抽油照常進行")
cmd(OW, "removeMember", { expectedOid = fAck.oid, username = "fueler" })
stage(fa, "update"); local fres = stage(fa, "complete")
check(calls("ISTakeGasolineFromVehicle.update") == u0 + 1 and fres == false, "中途撤權：後續 update／complete 不再呼叫原版")

out("情境 P2-13：RECOVERY_REQUIRED 期間 watchdog 仍依記憶體帳本執法")
boot()
OW = player("owner", 1, 1)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
claim(OW, car)
local rdisk, rgmd = GOS.snapshot(), deepcopy(gmd)
rdisk.ledgerRevision = rdisk.ledgerRevision - 3
boot(rdisk, true); gmd = rgmd
ST = player("stranger", 1, 1)
car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
car.seats[1] = ST; ST.vehicle = car
SB.WatchdogAction = 2
nowMs = nowMs + 1000; G.watchdog()
check(O.R.status == "RECOVERY_REQUIRED" and ST.vehicle == nil, "RECOVERY_REQUIRED：陌生人佔座仍被移出")
SB.WatchdogAction = 1

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
out("情境 P6：位置日誌（崩潰沒存檔也能補回座標）與 vehicles.json 匯出")
local P = { X = MVM.Export, TK2 = MVM.Tracking }
for k in pairs(files) do files[k] = nil end
boot()
P.X.journalApplied, P.X.exportedRevision, P.X.lastExportMs = false, nil, 0
P.OW6 = player("owner", 1, 1)
P.car6 = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
P.ack6 = claim(P.OW6, P.car6)
P.saved = GOS.snapshot()          -- 上次世界存檔（車還在 1,1）
P.gmd6 = deepcopy(gmd)
P.car6.seats[0] = P.OW6; P.OW6.vehicle = P.car6
nowMs = nowMs + 600; P.TK2.tick()
P.car6.x, P.car6.y = 50, 60               -- 開走後下車：引擎此時把座標寫進 vehicles.db
P.car6.seats[0] = nil; P.OW6.vehicle = nil
nowMs = nowMs + 600; P.TK2.tick()
P.jpath = P.X.folder() .. "positions-" .. O.state().ledgerId .. ".txt"
check(rec(P.ack6.oid).lastKnownX == 50 and files[P.jpath] ~= nil and table.concat(files[P.jpath]):find(P.ack6.oid, 1, true) ~= nil,
    "下車：帳本最後位置更新，同時追加一行位置日誌")
-- 伺服器崩潰：帳本回到上次存檔，Lua 目錄的日誌還在
boot(P.saved, true); gmd = P.gmd6
P.X.journalApplied = false
check(rec(P.ack6.oid).lastKnownX ~= 50, "崩潰後帳本是舊座標（前提）")
player("owner", 1, 1)
P.X.tick()
check(rec(P.ack6.oid).lastKnownX == 50 and rec(P.ack6.oid).lastKnownY == 60, "重啟時從位置日誌補回崩潰前的最後座標")
P.lines = 0
for _ in table.concat(files[P.jpath]):gmatch("\n") do P.lines = P.lines + 1 end
check(P.lines == 2, "啟動後日誌壓縮成表頭＋每台車一行")
-- 在車上直接斷線
P.OW7 = player("owner", 1, 1)
P.car6.seats[0] = P.OW7; P.OW7.vehicle = P.car6
nowMs = nowMs + 600; P.TK2.tick()
P.car6.x, P.car6.y = 80, 90
for i = #online, 1, -1 do if online[i].name == "owner" then table.remove(online, i) end end -- 同名帳號全部離線
nowMs = nowMs + 600; P.TK2.tick()
check(rec(P.ack6.oid).lastKnownX == 80, "在車上直接斷線也收斂最後位置")
-- 別的世界的日誌不套用
files[P.jpath] = { "ledger\tuuid-other\n", P.ack6.oid .. "\t999\t999\t0\t" .. MVM.Migration.intStr(nowMs + 99999) .. "\n" }
P.X.journalApplied = false
P.X.tick()
check(rec(P.ack6.oid).lastKnownX == 80, "帳本 ID 不同的日誌不套用")
-- 匯出
rec(P.ack6.oid).customName = 'say "hi"\nnow'
O.bump(rec(P.ack6.oid))
nowMs = nowMs + 20000; P.X.tick()
P.doc = table.concat(files[P.X.folder() .. "vehicles.json"] or {})
check(P.doc:find('"owner": "owner"', 1, true) and P.doc:find('"model": "CarNormal"', 1, true)
    and P.doc:find('"name": "say \\"hi\\"\\nnow"', 1, true) and P.doc:find('"x": 80', 1, true), "vehicles.json：車主、原始車型、跳脫後的名稱與座標")
P.jsonBuf = files[P.X.folder() .. "vehicles.json"]
nowMs = nowMs + 20000; P.X.tick()
check(files[P.X.folder() .. "vehicles.json"] == P.jsonBuf, "帳本沒變就不重寫")
-- 列快取：欄位原地改（分享的權限、座標；沒走 O.bump(rec)）下一次匯出就重編，和清空快取後重編的位元組相同
P.r6 = rec(P.ack6.oid)
P.r6.grants = { { user = "bob", bits = 255 } }
nowMs = nowMs + 20000; O.bump(); P.X.tick()
P.fresh = function(mutate, want)
    mutate()
    nowMs = nowMs + 20000; O.bump(); P.X.tick()
    local cachedDoc = table.concat(files[P.X.folder() .. "vehicles.json"])
    P.X.rowCache, P.X.pendingCache, P.X.exportedRevision, P.X.lastExportMs = {}, {}, nil, 0
    P.X.tick()
    return cachedDoc == table.concat(files[P.X.folder() .. "vehicles.json"]) and cachedDoc:find(want, 1, true) ~= nil
end
check(P.fresh(function() P.r6.grants[1].bits = 3 end, '"actions": [\n            "PASSENGER",\n            "DRIVE"\n          ]')
    and P.fresh(function() P.r6.lastKnownX = 123.4 end, '"x": 123'),
    "vehicles.json 列快取：分享權限或座標原地改也會重編，與不用快取的輸出相同")
check(P.X.utc(0) == "1970-01-01 00:00:00 UTC" and P.X.utc(1790439302927) == "2026-09-26 16:15:02 UTC", "UTC 時間格式")
end)(); -- 分號：下一個情境也是 IIFE，避免被解析成連續呼叫

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
out("情境 P6b：跨根首寫、中斷、兩次冷啟動、匯出重送")
local X, D, AP, N = MVM.Export, GOS.store, MVM.Appearance, MVM.Notices
GOS.mode("split")
boot()
local owner = player("filetest", 1, 1)
local a = claim(owner, vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)).oid
local b = claim(owner, vehicle(2, 102, 5002, "Base.CarNormal", 1, 1)).oid
local save, meta, header = GOS.snapshot(), deepcopy(gmd), "ledger\t" .. O.state().ledgerId .. "\n"
local path, export = X.folder() .. "positions-" .. O.state().ledgerId .. ".txt", X.folder() .. "vehicles.json"
local old = header .. a .. "\t37\t2\t0\t" .. MVM.Migration.intStr(nowMs + 10)
local function cold()
    nowMs = nowMs + 11000
    boot(deepcopy(save), true); gmd = deepcopy(meta)
    X.world, X.journalApplied, X.exportedRevision = nil, false, nil
end
local function readNew(k) return D.disk[k] and table.concat(D.disk[k]) end
local function note(x)
    local r = rec(b)
    r.lastKnownX, r.lastKnownY, r.lastKnownZ, r.lastKnownAtMs = x, 3, 0, nowMs
    O.bump(r); X.notePosition(r)
end
local function reopen(x)
    for i = 1, 2 do
        cold(); X.tick()
        local content = readNew(path) or ""
        check(content:sub(1, #header) == header and rec(a).lastKnownX == 37 and rec(b).lastKnownX == x
            and select(2, content:gsub("\n", "")) == 3, "雙車位置與唯一表頭：第 " .. i .. " 次重開，B=" .. x)
    end
end
do
    local row = b .. "\t46\t3\t0\t" .. MVM.Migration.intStr(nowMs + 11)
    local partial = old .. "\n" .. row:sub(1, 4)
    files[path] = { partial }
    files[path .. ".pending.txt"] = { "append\t" .. #old .. "\n" .. row .. "\n!complete\n" }
    reopen(46)
    check(table.concat(files[path]) == partial, "跨版接續舊根的半筆追加，不在新根留下無表頭殘段")
    D.disk, D.sealCut, D.bytes = {}, path .. ".pending.txt", 0
    cold(); X.tick()
    check(not X.journalApplied and readNew(path) == old .. "\n" .. row .. "\n",
        "跨根封存寫到零位元組，已核對的主檔仍完整")
    D.sealCut = nil
    check(readNew(path .. ".pending.txt") == "", "留下的新根副本是 0 位元組")
    cold(); X.tick()
    check(X.journalApplied and rec(b).lastKnownX == 46 and rec(a).lastKnownX == 37 and table.concat(files[path]) == partial,
        "新根副本是空的：先復原好的最後一列有補回來")
    D.disk = { [path] = { old .. "\n" .. row .. "\n" }, [path .. ".pending.txt"] = { "" } }
    cold(); note(48)
    check(X.journalApplied and rec(a).lastKnownX == 37 and readNew(path):find(b .. "\t48", 1, true) and table.concat(files[path]) == partial,
        "新根副本是空的、主檔完整：接續新根主檔，不退回舊根、舊根不動")
    for _, crossRoot in ipairs({ true, false }) do
        D.disk = {}
        if not crossRoot then
            D.disk[path] = { partial }
            D.disk[path .. ".pending.txt"], files[path .. ".pending.txt"] = files[path .. ".pending.txt"], nil
        end
        D.cut, D.bytes = path .. ".restore.txt", 5
        cold(); X.tick()
        check(not X.journalApplied and (readNew(path) or table.concat(files[path])) == partial,
            "追加復原備份短寫，主檔與追加候選保持可恢復")
        D.cut = path
        cold(); X.tick()
        check(not X.journalApplied and #readNew(path) == 5, "復原主檔再度中斷")
        D.cut = nil
        reopen(46)
    end
end
for _, first in ipairs({ "note", "tick" }) do
    D.disk, files[path] = {}, { old }
    cold()
    if first == "tick" then X.tick() end
    note(48)
    check(rec(a).lastKnownX == 37 and (readNew(path) or ""):find(b .. "\t48", 1, true)
        and table.concat(files[path]) == old, first .. " 先到：首筆之前已回放另一台車、舊根不動")
    reopen(48)
    note(50)
    D.cut, D.bytes = path, 5
    note(52)
    D.cut = nil
    reopen(52)
end
files[path] = { header .. a .. "\t99\t9\t0\t" .. MVM.Migration.intStr(nowMs + 100) }
reopen(52)
for _, bytes in ipairs({ 0, #header, #((readNew(path) or ""):match("^[^\n]+\n[^\n]+\n") or "") }) do
    cold()
    D.cut, D.bytes = path, bytes
    note(63)
    D.cut = nil
    reopen(63)
end
for _, append in ipairs({ false, true }) do
    cold()
    if append then note(64) end
    D.cut, D.bytes = path, -2
    note(65)
    D.cut = nil
    check(readNew(path):sub(-1) ~= "\n", "故障注入：檔尾缺 LF")
    note(66)
    reopen(66)
end
D.locked = path
cold(); X.tick()
O.setState(rec(a), "RELEASED", "TEST")
D.locked = nil; nowMs = nowMs + 11000; X.tick()
reopen(66)
note(67)
O.setState(rec(a), "RELEASED", "TEST")
for i = 1, 258 do nowMs = nowMs + 1; note(i) end
reopen(258)
D.cut, D.bytes = path .. ".pending.txt", 6
cold(); X.tick()
check(not X.journalApplied, "寫候選途中失敗不碰主檔")
D.cut = nil
reopen(258)
note(259)
reopen(259)
D.disk[path .. ".pending.txt"] = { "unknown" }
cold(); X.tick()
check(not X.journalApplied, "無法辨識的副本不可當成未提交")
D.disk[path .. ".pending.txt"] = nil
for _, bad in ipairs({ "", "ledger\tother\n", header .. a .. "\t..\t2\t0\t123\n", "no header\n" }) do
    D.disk[path] = { bad }
    cold(); X.tick(); note(70)
    check(readNew(path) == bad and not X.journalApplied and rec(a).lastKnownX ~= 99, "壞檔、零長或異帳本不覆寫、不復活舊本")
end
files[path], D.disk = { old }, {}
for _, k in ipairs({ "locked", "interrupt", "unknown" }) do
    D[k] = path
    if k == "unknown" then D.locked = path end
    cold(); note(72); X.tick()
    check(not readNew(path) and not X.journalApplied, k .. " 不是缺檔，不能寫新根")
    D[k], D.locked = nil, nil
end
D.fail = path .. ".pending.txt"
cold(); note(74)
check(not readNew(path), "副本未落盤不動主檔")
D.fail, D.cut, D.bytes = nil, export, 8
nowMs = nowMs + 11000; X.tick()
check(not X.exportedRevision and #(readNew(export) or "") == 8, "匯出半份不記成功")
D.cut = nil
nowMs = nowMs + 11000; X.tick()
check(readNew(export) == X.json(X.document()) .. "\n", "相同 revision 補送完整清單")
reopen(74)
local ap = "MinidoracatVehicleManager/appearance.txt"
files[ap] = { "old\t255\t0\t0\tcarVan" }
AP._resetForTests(); AP.setMiniLabels(false); AP.set("new", AP.OWN, "carTruck", 200)
for i = 1, 2 do
    AP._resetForTests()
    check(not AP.showMiniLabels() and select(2, AP.get({oid="old"})) == "carVan"
        and select(2, AP.get({oid="new"})) == "carTruck", "舊格式偏好、新圖示與標籤重開 " .. i)
end
AP.reset("old"); AP.reset("new"); AP._resetForTests()
check(not select(3, AP.get({oid="old"})), "清空最後一筆不復活舊根")
local notify, warning = MVM.notify, nil
MVM.notify = function(_, text) warning = text end
for _, bad in ipairs({ "", "@miniLabels\t0\nbad", "@future\t1\nold\t255\t0\t0\tcarVan" }) do
    D.disk[ap], warning = { bad }, nil; AP._resetForTests(); AP.setMiniLabels(true)
    check(readNew(ap) == bad and warning == "IGUI_MVM_Failed", "外觀讀不全要提示且不得洗掉舊資料")
end
-- 副本剛開檔就中斷（0 位元組）：主檔沒動過，照主檔接著用；主檔不在＝第一次存，從預設開始
local car, apPending = "old\t255\t0\t0\tcarVan\n", ap .. ".pending.txt"
for _, v in ipairs({ { car, nil, "主檔在新根" }, { nil, car, "主檔還在舊根" }, { nil, nil, "主檔不在" },
    { "@miniLabels\t1\r\n" .. car:gsub("\n", "\r\n"), nil, "主檔是 CRLF 換行" } }) do
    local had = (v[1] or v[2]) ~= nil
    D.disk[ap], files[ap], D.disk[apPending], warning = v[1] and { v[1] } or nil, v[2] and { v[2] } or nil, { "" }, nil
    AP._resetForTests()
    local before = select(3, AP.get({oid="old"}))
    AP.setMiniLabels(false)
    AP._resetForTests()
    check(before == had and select(3, AP.get({oid="old"})) == had and not AP.showMiniLabels() and warning == nil
        and readNew(apPending):sub(-3) == "\n!\n" and (not v[2] or table.concat(files[ap]) == car),
        "外觀的空副本：接著用、照常存、不提示（" .. v[3] .. "）")
end
files[ap], D.disk[ap], D.disk[apPending] = nil, { car }, nil
AP._resetForTests(); warning = nil
D.cut, D.bytes = apPending, 0
AP.set("new", AP.OWN, "carTruck", 200)
check(warning == "IGUI_MVM_Failed" and not select(3, AP.get({oid="new"})) and select(3, AP.get({oid="old"}))
    and readNew(ap) == car and readNew(apPending) == "", "外觀的副本只開了檔沒寫進去：提示、還原成存檔裡的、主檔不動")
D.cut = nil
AP.set("new", AP.OWN, "carTruck", 200); AP._resetForTests()
check(select(2, AP.get({oid="new"})) == "carTruck" and select(2, AP.get({oid="old"})) == "carVan", "同一場再存一次就成功，不用重開")
for _, v in ipairs({ { ap, "again" }, { apPending, "locked" }, { apPending, "again" } }) do
    D.disk[ap], D.disk[apPending], warning = { car }, { "" }, nil
    D[v[2]], D.half, D.opens = v[1], nil, 0
    AP._resetForTests(); AP.setMiniLabels(false)
    local stopped = warning == "IGUI_MVM_Failed" and readNew(ap) == car and readNew(apPending) == ""
    D[v[2]] = nil; nowMs = nowMs + 11000
    check(stopped and select(3, AP.get({oid="old"})) and not AP.blocked, "外觀的空副本旁讀不到就等、解除後自己接續：" .. v[2] .. " " .. v[1])
end
-- 行數比最後一行的字數多：跳過正規化長度後，剩下的還含前一行的換行
local manyLines = ""
for i = 1, 9 do manyLines = manyLines .. "v" .. i .. "\t0\t0\t0\tcarVan\r\n" end
for _, v in ipairs({ { car:sub(1, -2), "", "主檔最後一行沒換行" }, { car .. "broken\n", "", "主檔內容壞掉" }, { "", "", "主檔也是空的" },
    { manyLines .. "z\t0\t0\t0\t", "", "CRLF 主檔很多行、最後一行沒換行" },
    { "@miniLabels\t1\r\n" .. car:sub(1, -2), "", "CRLF 主檔最後一行沒換行" }, { car:gsub("\n", "\r"), "", "CRLF 主檔斷在 CR" },
    { car, "\n", "副本有一個換行" }, { car, "zzz", "副本是不明內容" }, { nil, "zzz", "主檔不在、副本是不明內容" } }) do
    D.disk[ap], D.disk[apPending], warning = v[1] and { v[1] } or nil, { v[2] }, nil
    AP._resetForTests(); AP.setMiniLabels(false)
    check(readNew(ap) == v[1] and readNew(apPending) == v[2] and warning == "IGUI_MVM_Failed", "外觀停下、提示、不覆寫：" .. v[3])
end
files[ap], D.disk[apPending] = { "old\t255\t0\t0\tcarVan" }, nil
MVM.notify = notify
D.disk[ap] = nil; D.locked = ap; AP._resetForTests(); AP.reset("old")
check(not readNew(ap), "外觀開檔失敗不建檔")
D.locked = nil; nowMs = nowMs + 11000
check(select(2, AP.get({oid="old"})) == "carVan", "外觀首次讀不到，解除鎖定後重新載入")
D.fail, D.locked = ap .. ".pending.txt", ap
AP.reset("old")
check(select(3, AP.get({oid="old"})), "外觀寫入與回讀都失敗仍保留最後已知的自訂外觀")
D.fail, D.locked = nil, nil
local who, key = "oldowner", "IGUI_MVM_Attack_Guarded"
local np = N.path(who)
files[np] = { "read\t1\t8\n7\t" .. MVM.Migration.intStr(nowMs) .. "\t" .. key .. "\tcar\tuser\t\t\t1\t0\t1\t\t\n" }
N.add(who, {key=key, oid="car", who="user"}, false)
D.fail = N.path("filetest") .. ".pending.txt"
local failed = cmd(player("filetest", 1, 1), "noticesRead", { upToMs = nowMs })
check(not failed.ok and failed.reason == "NOTICES_UNAVAILABLE", "通知存不下來時不誤報成伺服器啟動中")
D.fail = np .. ".pending.txt"
N.add(who, {key=key, oid="other"}, false)
check(not N.markRead(who, nowMs) and select(2, N.list(who)) == 1, "已讀存檔故障不假成功")
D.fail = nil; nowMs = nowMs + 11000; fire("OnTickEvenPaused")
local watermark = nowMs
D.cut, D.bytes = np, 5
check(N.markRead(who, watermark) and select(2, N.list(who)) == watermark, "完整已讀候選落盤後，主檔短寫也不倒退")
D.cut = nil
for i = 1, 2 do
    N.cache[who] = nil
    local list, at = N.list(who)
    check(#list == 2 and list[1].c == 2 and list[2].id == 8 and at == watermark, "通知重送、合併與水位保留 " .. i)
end
for bytes = 0, 1 do
    nowMs = nowMs + 20
    D.sealCut, D.bytes = np .. ".pending.txt", bytes
    check(N.markRead(who, nowMs), "已讀候選完整，收尾只寫 " .. bytes .. " 位元組")
    D.sealCut, N.cache[who] = nil, nil
    local list, at = N.list(who)
    check(#list == 2 and at == nowMs, "標記中斷後冷開仍能取回已確認水位")
end
N.cache[who], D.locked = nil, np
rec(a).customName = "黃車"
local at = nowMs
N.add(who, {key=key, oid=a, who="absent"}, false)
rec(a).customName = "changed"
D.locked = nil; nowMs = nowMs + 11000; fire("OnTickEvenPaused")
N.cache[who] = nil
local restored = N.list(who)
check(#restored == 3 and restored[3].id == 9 and restored[3].name == "黃車" and restored[3].t == at,
    "首讀暫時失敗：復原後才配 id，保留離線事件時間與當時車名")
local raw = readNew(np):sub(1, -2)
MVM.Files.stage(np, raw, nil)
D.disk[np] = { raw:sub(1, raw:find("黃", 1, true) - 1) .. utf8.char(0xfffd) }
N.cache[who] = nil
check(N.list(who)[3].name == "黃車" and readNew(np) == raw .. "\n", "Java 讀到半個 UTF-8 字元時從完整候選復原")
rec(a).customName = "車" .. utf8.char(65533) .. "%EF"
N.add(who, {key=key, oid=a, who="literal"}, false)
N.cache[who] = nil
check(N.list(who)[4].name == rec(a).customName, "字面替代字元與百分比跳脫都能讀回")
D.disk[np] = { (readNew(np):gsub("literal", "old" .. utf8.char(65533))) }
N.cache[who] = nil
check(N.list(who)[4].who == "old" .. utf8.char(65533), "舊格式允許帳號其中一字是字面替代字元")
for _, bad in ipairs({ "", "read\t0\t2\n1\tbroken", "bad header\n" }) do
    N.cache[who], D.disk[np] = nil, { bad }
    check(not N.add(who, {key=key}, false) and readNew(np) == bad, "通知無法確認歷史時不重配 id")
end
D.disk[np], N.cache[who] = nil, nil; N.list(who) -- 倒掉上面讀不到時留下的等待中通知
-- 副本剛開檔就中斷（0 位元組）：接著主檔記，編號接下去、已讀不倒退。
-- raw 含中文車名；這裡的長度與 skip 都數位元組，遊戲裡數 UTF-16 單位，那一半由實機 notice-empty-mp 驗
local whole, npPending = raw .. "\n", np .. ".pending.txt"
for _, v in ipairs({ { whole, nil, "主檔在新根" }, { nil, whole, "主檔還在舊根" }, { nil, nil, "主檔不在" },
    { whole:gsub("\n", "\r\n"), nil, "主檔是 CRLF 換行" } }) do
    local had = (v[1] or v[2]) ~= nil
    N.cache[who], D.disk[np], files[np], D.disk[npPending] = nil, v[1] and { v[1] } or nil, v[2] and { v[2] } or nil, { "" }
    local list, seen = N.list(who)
    local count, last, mark = #list, list[#list], seen
    local e = N.add(who, {key=key, oid="fresh"}, false)
    N.cache[who] = nil
    list, seen = N.list(who)
    check(count == (had and 3 or 0) and (not had or last.name == "黃車" and mark > 0) and seen == mark
        and e and e.id == (had and 10 or 1) and #list == count + 1 and list[#list].id == e.id
        and readNew(npPending):sub(-3) == "\n!\n" and (not v[2] or table.concat(files[np]) == whole),
        "通知的空副本：接著記、編號與已讀都接上（" .. v[3] .. "）")
end
files[np], D.disk[np], D.disk[npPending], N.cache[who] = nil, { whole }, nil, nil
local seen = select(2, N.list(who))
nowMs = nowMs + 20
D.cut, D.bytes = npPending, 0
N.add(who, {key=key, oid="cut"}, false)
check(not N.markRead(who, nowMs) and select(2, N.list(who)) == seen and readNew(np) == whole and readNew(npPending) == "",
    "通知的副本只開了檔沒寫進去：已讀不假成功、主檔不動")
D.cut = nil; nowMs = nowMs + 11000; fire("OnTickEvenPaused")
-- 讀檔會替沒寫完的收尾：先看磁碟再讀
local kept = readNew(np):find("\tcut\t", 1, true) and readNew(npPending):sub(-3) == "\n!\n"
N.cache[who] = nil
local again, mark = N.list(who)
check(kept and #again == 4 and again[4].oid == "cut" and again[4].id == 10 and mark == seen,
    "同一場重試就存進去，不用重開；存檔失敗的那次已讀不會跟著寫進去")
D.disk[np], D.disk[npPending], N.cache[who] = nil, nil, nil
D.cut, D.bytes = npPending, 0
N.add(who, {key=key, oid="first"}, false)
local none = readNew(np) == nil and readNew(npPending) == ""
D.cut = nil; nowMs = nowMs + 11000; fire("OnTickEvenPaused")
kept = (readNew(np) or ""):find("\tfirst\t", 1, true) and readNew(npPending):sub(-3) == "\n!\n"
N.cache[who] = nil
check(none and kept and #N.list(who) == 1 and N.list(who)[1].id == 1 and N.list(who)[1].oid == "first", "第一次建檔就遇到：同一場重試也建得起來")
D.disk[np], D.disk[npPending], N.cache[who] = { whole }, { "" }, nil
D.again, D.half, D.opens = np, nil, 0
local early = N.add(who, {key=key, oid="busy"}, false)
check(not early and readNew(np) == whole and readNew(npPending) == "", "核對主檔時剛好被鎖住：先等，不覆寫")
D.again = nil; nowMs = nowMs + 11000; fire("OnTickEvenPaused")
N.cache[who] = nil
check(#N.list(who) == 4 and N.list(who)[4].id == 10 and N.list(who)[4].oid == "busy", "解除鎖定後，等待中的通知補記、編號接上")
for _, v in ipairs({ { raw, "", "主檔最後一行沒換行" }, { raw:match("^(.*)\t") .. "\n", "", "主檔最後一筆少一欄" }, { "", "", "主檔也是空的" },
    { raw:gsub("\n", "\r\n"), "", "CRLF 主檔最後一行沒換行" }, { raw:gsub("\n", "\r\n") .. "\r", "", "CRLF 主檔斷在 CR" },
    { whole, "\n", "副本有一個換行" }, { whole, "zzz", "副本是不明內容" }, { nil, "zzz", "主檔不在、副本是不明內容" } }) do
    N.cache[who], D.disk[np], D.disk[npPending] = nil, v[1] and { v[1] } or nil, { v[2] }
    check(not N.add(who, {key=key}, false) and #N.list(who) == 0 and readNew(np) == v[1] and readNew(npPending) == v[2],
        "通知停下、不覆寫：" .. v[3])
end
D.disk[np], D.disk[npPending], N.cache[who] = nil, nil, nil; N.list(who); N.cache[who] = nil -- 倒掉等待中的，不留給後面的情境
files[ap], files[np], files[path], D.disk = nil, nil, nil, {}
AP._resetForTests()
GOS.mode("flat")
end)();

(function()
out("情境 P6c：舊版 MOD 已在 42.23 寫過新根（交錯），換本版接手")
local X, D = MVM.Export, GOS.store
GOS.mode("split")
D.disk = {}
boot()
local owner = player("crossver", 1, 1)
local a = claim(owner, vehicle(1, 111, 5101, "Base.CarNormal", 1, 1)).oid
local b = claim(owner, vehicle(2, 112, 5102, "Base.CarNormal", 1, 1)).oid
local save, meta, header = GOS.snapshot(), deepcopy(gmd), "ledger\t" .. O.state().ledgerId
local path, own = X.folder() .. "positions.txt", X.folder() .. "positions-" .. O.state().ledgerId .. ".txt"
local function at(d) return MVM.Migration.intStr(nowMs + d) end
local function line(oid, x, d) return oid .. "\t" .. x .. "\t3\t0\t" .. at(d) .. "\n" end
local function cold()
    nowMs = nowMs + 11000
    boot(deepcopy(save), true); gmd = deepcopy(meta)
    X.world, X.journalApplied, X.exportedRevision = nil, false, nil
end
local function readNew(k) return D.disk[k] and table.concat(D.disk[k]) end
-- 舊根：42.22 最後一場（gone 之後被釋出，帳本已沒有）；新根：舊 MOD 在 42.23 回放、壓縮後再追加
local oldRoot = header .. "\n" .. line(a, 37, 10) .. line(b, 46, 20) .. line("gone", 9, 15)
local newRoot = header .. "\n" .. line(a, 37, 10) .. line(b, 46, 20) .. line(b, 50, 30)
files[path], D.disk[path] = { oldRoot }, { newRoot }
cold(); X.tick()
local first = readNew(own)
check(X.journalApplied and rec(a).lastKnownX == 37 and rec(b).lastKnownX == 50 and table.concat(files[path]) == oldRoot
    and readNew(path) == newRoot and X.journalError == nil and first:sub(1, #header + 1) == header .. "\n" and not first:find("gone", 1, true),
    "新根接續舊根：本版直接接手寫進自己的檔，兩根的共用檔都不動、帳本已沒有的車不帶過去")
cold(); X.tick()
check(X.journalApplied and readNew(own) == first and rec(b).lastKnownX == 50 and readNew(path) == newRoot
    and table.concat(files[path]) == oldRoot, "第二次冷開：位置與各檔內容不變")
-- 42.22 最後一場沒存檔、舊 MOD 首 tick 跳過舊根回放：舊根的 a 比新根新。停服工具合併後部署、舊根移出
D.disk, files[path] = { [path] = { header .. "\n" .. line(a, 41, 40) .. line(b, 50, 30) } }, nil
cold()
check(X.applyJournal() == 2 and rec(a).lastKnownX == 41 and rec(b).lastKnownX == 50, "部署合併後的位置檔：補回舊根較新的座標")
-- 時序 B：新根只有舊 MOD 追加的無表頭列
local headless = line(b, 50, 30)
D.disk, files[path] = { [path] = { headless } }, { oldRoot }
GOS.capture(true)
cold(); X.tick()
GOS.capture(false)
check(X.journalApplied and GOS.said("not used (invalid data)") and readNew(path) == headless and table.concat(files[path]) == oldRoot
    and readNew(own):sub(1, #header + 1) == header .. "\n", "共用檔沒有表頭：略過並留一行 log、兩根都不改，照常寫自己的檔")
files[path], D.disk = nil, {}
GOS.mode("flat")
end)();

(function()
out("情境 P6d：每個世界一份位置檔；共用的 positions.txt 只讀不寫")
local X, D = MVM.Export, GOS.store
GOS.mode("split")
GOS.capture(true)
local intStr = MVM.Migration.intStr
local shared = X.folder() .. "positions.txt"
local parts = { shared, shared .. ".pending.txt", shared .. ".restore.txt" }
local worlds = {}
for i, name in ipairs({ "A", "B" }) do
    boot()
    local w = { oid = claim(player("swap" .. name, 1, 1), vehicle(i, 120 + i, 5200 + i, "Base.CarNormal", 1, 1)).oid }
    w.save, w.meta, w.header = GOS.snapshot(), deepcopy(gmd), "ledger\t" .. O.state().ledgerId
    w.own = X.folder() .. "positions-" .. O.state().ledgerId .. ".txt"
    worlds[name] = w
end
local A, B = worlds.A, worlds.B
local function cold(w) -- 載入世界 w 上次存的檔（沒呼叫 save＝當機）
    nowMs, GOS.console = nowMs + 11000, {}
    boot(deepcopy(w.save), true); gmd = deepcopy(w.meta)
    X.world, X.exportedRevision = nil, nil
end
local function save(w) w.save, w.meta = GOS.snapshot(), deepcopy(gmd) end
local function read(k) local b = D.disk[k] or files[k]; return b and table.concat(b) end
local function row(w, x, d) return w.oid .. "\t" .. x .. "\t3\t0\t" .. intStr(nowMs + (d or 0)) end
local function note(w, x)
    nowMs = nowMs + 1
    local r = rec(w.oid)
    r.lastKnownX, r.lastKnownY, r.lastKnownZ, r.lastKnownAtMs = x, 3, 0, nowMs
    O.bump(r); X.notePosition(r)
end
local function x(w) return rec(w.oid).lastKnownX end
-- 0.20.1 在 A 當機：最後一筆追加寫到一半（restore＝復原又斷一次，主檔更短、整份在 .restore.txt）
local function crashed(restore)
    local text, last = A.header .. "\n" .. row(A, 600), row(A, 700, 5)
    D.disk = { [shared] = { restore and text:sub(1, #A.header + 6) or text .. "\n" .. last:sub(1, 5) },
        [parts[2]] = { "append\t" .. #text .. "\n" .. last .. "\n!complete\n" },
        [parts[3]] = restore and { text .. "\n" .. last .. "\n" } or nil }
end
local function bytes() local t = {}; for i, k in ipairs(parts) do t[i] = read(k) or "-" end; return table.concat(t, "|") end

for _, restore in ipairs({ false, true }) do
    crashed(restore)
    local before = bytes()
    cold(B); X.tick()
    check(X.journalApplied and GOS.said("not used (ledger mismatch)") and read(B.own) ~= nil and read(A.own) == nil,
        "清世界或開錯存檔：別的世界的共用檔與副本不擋，本世界開自己的檔")
    note(B, 30)
    cold(B); X.tick()
    check(x(B) == 30 and bytes() == before, "新世界當機後補回，共用檔與副本一個位元組都沒變")
    cold(A); X.tick()
    check(x(A) == 700 and read(A.own):find(row(A, 700, 0):match("^[^\t]+\t700"), 1, true) and bytes() == before,
        "換回原世界：從中斷的共用檔補回當機前最後一筆，寫進自己的檔")
    note(A, 800)
    cold(B); X.tick(); note(B, 40)
    cold(A); X.tick()
    check(x(A) == 800, "來回切換後再當機，補回自己檔裡較新的位置，不被共用檔舊列蓋回")
    -- 讀不到：本世界的要等，確定是別的世界的不必等
    for i, k in ipairs(restore and parts or { parts[1], parts[2] }) do
        D.disk[A.own], D.disk[A.own .. ".pending.txt"], D.locked = nil, nil, k
        cold(A); note(A, 900)
        local waited = not X.journalApplied and read(A.own) == nil and GOS.said("stopped (unreadable)") and GOS.said("or Zomboid/Lua/" .. shared)
        cold(A); X.tick()
        D.locked = nil; nowMs = nowMs + 11000; X.tick()
        check(waited and x(A) == 700 and read(A.own) ~= nil and bytes() == before, "共用檔讀不到不是沒有檔：等讀得到才接手 " .. k:match("[^/]+$"))
        if k ~= shared then
            D.locked = k
            local there = (restore and 80 or 50) + i
            cold(B); note(B, there)
            local wrote = X.journalApplied and read(B.own):find(B.oid .. "\t" .. there, 1, true)
            D.locked = nil
            cold(B); X.tick()
            check(wrote and x(B) == there, "已確定是別的世界的檔，它的副本讀不到不擋本世界 " .. k:match("[^/]+$"))
        end
    end
end
-- 同一份檔案，自己的副本壞了：照舊停寫，共用檔的位置仍補回，而且重試時不再套第二次
crashed()
cold(A); X.tick(); note(A, 710)
D.disk[A.own .. ".pending.txt"] = { "zzz\n" }
D.disk[shared] = { A.header .. "\n" .. row(A, 720, 1e9) .. "\n" }; D.disk[parts[2]] = nil
local ownText = read(A.own)
cold(A); X.tick()
local back = x(A)
note(A, 730); nowMs = nowMs + 11000; X.tick()
check(back == 720 and x(A) == 730 and not X.journalApplied and read(A.own) == ownText, "自己的檔不能寫時，仍補回共用檔較新的位置一次")
-- 0.20.1 寫整份快照時當機：主檔不在、只寫出半個表頭、還是上一份原文。兩個根都驗，另一個根不能多出檔。
-- 原文是別的世界的、快照是本世界的（人工拼出來的），0.20.1 也補得回
for _, root in ipairs({ D.disk, files }) do
    local old, new = A.header .. "\n" .. row(A, 600), A.header .. "\n" .. row(A, 700, 5)
    for _, v in ipairs({ { nil, "" }, { A.header:sub(1, 12), "" }, { old, old }, { new:sub(1, -5), old }, { B.header, B.header } }) do
        D.disk = {}
        local at = root == files and files or D.disk
        at[shared] = v[1] and { v[1] .. (v[1] == v[2] and "\n" or "") } or nil
        at[parts[2]] = { "snapshot\t" .. (v[2] == "" and -1 or #v[2]) .. "\n" .. v[2] .. new .. "\n!complete\n" }
        local other = root == files and D.disk or files
        local before = bytes()
        if v[1] and v[2] == "" then
            D.locked = parts[2]
            cold(A); X.tick()
            check(not X.journalApplied and GOS.said("stopped (unreadable)"), "表頭只寫出一半還看不出是哪個世界：副本讀不到就等")
            D.locked = nil
        end
        cold(A); X.tick()
        check(X.journalApplied and x(A) == 700 and read(A.own) and bytes() == before and not other[shared] and not other[parts[2]],
            "共用檔的整份快照寫到一半：補回最新位置，共用檔不變（主檔 " .. (v[1] and #v[1] or "不在") .. "）")
        at[shared], at[parts[2]] = nil, nil
    end
end
-- 第一次建檔每一步都中斷
for _, cut in ipairs({ { ".pending.txt", 0 }, { ".pending.txt", 9 }, { "", 0 }, { "", 50 } }) do
    crashed()
    D.cut, D.bytes = A.own .. cut[1], cut[2]
    cold(A); X.tick()
    D.cut = nil
    cold(A); X.tick()
    check(X.journalApplied and x(A) == 700, "接手寫到一半中斷，重開仍補回並繼續記錄：" .. cut[1] .. " " .. cut[2])
end
-- 平常記錄時剛開副本就中斷（追加一行、滿 256 行的整份壓縮、開服的整份壓縮）：主檔沒被動過，重開從主檔補回並繼續記
for _, when in ipairs({ "追加", "壓縮", "開服" }) do
    D.disk = {}
    cold(A); X.tick(); note(A, 760); note(A, 761)
    if when == "壓縮" then for i = 1, 300 do if X.journalLines >= 256 then break end; note(A, 761) end end
    local kept = read(A.own)
    D.cut, D.bytes = A.own .. ".pending.txt", 0
    if when == "開服" then cold(A); X.tick() else note(A, 762) end
    D.cut = nil
    local cutThere = read(A.own .. ".pending.txt") == "" and read(A.own) == kept and not X.journalApplied
    cold(A); X.tick()
    local back = x(A)
    note(A, 763)
    cold(A); X.tick()
    check(cutThere and back == 761 and X.journalApplied and x(A) == 763, when .. "時剛開副本就中斷：重開補回中斷前的位置並繼續記錄")
end
-- 沒當機，只是那次沒寫成：同一場約 10 秒後自己接上，停寫期間的移動不能被主檔的舊位置蓋回去
D.disk = {}
cold(A); X.tick(); note(A, 761)
D.cut, D.bytes = A.own .. ".pending.txt", 0
note(A, 762)
D.cut = nil
note(A, 763)
local waiting = not X.journalApplied and read(A.own):find("\t761", 1, true) and not read(A.own):find("\t763", 1, true)
nowMs = nowMs + 11000; X.tick()
local kept = X.journalApplied and x(A) == 763 and read(A.own):find("\t763", 1, true) and read(A.own .. ".pending.txt"):sub(-3) == "\n!\n"
cold(A); X.tick()
check(waiting and kept and x(A) == 763, "副本只開了檔沒寫進去：同一場重試就接上，停寫期間的移動也記到")
-- 只放行「副本一個位元組都沒有，且主檔不在或完整」的位置檔；其他都照舊停下、不覆寫
local whole = A.header .. "\n" .. row(A, 770, 5) .. "\n"
for _, v in ipairs({ { nil, "\n", "主檔不在、副本有一個換行" }, { whole, "\n", "副本有一個換行" }, { whole, "zzz", "副本是不明內容" },
    { whole:sub(1, -2), "", "主檔最後一行沒換行（時間可能被截短）" }, { "", "", "主檔也是空的" },
    { B.header .. "\n", "", "主檔是別的世界的" }, { A.header .. "\nbroken\n", "", "主檔內容壞掉" } }) do
    D.disk = { [A.own] = v[1] and { v[1] } or nil, [A.own .. ".pending.txt"] = { v[2] } }
    cold(A); X.tick(); note(A, 780)
    check(not X.journalApplied and read(A.own) == v[1] and read(A.own .. ".pending.txt") == v[2], v[3] .. "：停寫不覆寫")
end
-- 讀不到（一開始就鎖住、核對時才鎖住、核對時讀到一半出錯）不是內容不完整：原因要寫對，排除後自己接上
for _, v in ipairs({ { "", "locked" }, { "", "again" }, { "", "again", "skip" }, { "", "again", "read" },
    { ".pending.txt", "locked" }, { ".pending.txt", "again" }, { ".pending.txt", "again", "read" } }) do
    D.disk = { [A.own] = { whole }, [A.own .. ".pending.txt"] = { "" } }
    D[v[2]], D.half, D.opens = A.own .. v[1], v[3], 0
    cold(A); X.tick()
    local stopped = not X.journalApplied and x(A) ~= 770 and GOS.said("stopped (unreadable)")
        and read(A.own) == whole and read(A.own .. ".pending.txt") == ""
    D[v[2]] = nil
    nowMs = nowMs + 11000; X.tick()
    check(stopped and X.journalApplied and x(A) == 770, "空副本旁讀不到就等、解除後自己接續：" .. table.concat(v, " "))
end
-- 副本有內容就不必再核對主檔：原因是副本壞掉，不能因為主檔剛好被鎖就叫人等
D.disk = { [A.own] = { whole }, [A.own .. ".pending.txt"] = { "zzz" } }
D.again, D.half, D.opens = A.own, nil, 0
cold(A); X.tick()
check(not X.journalApplied and GOS.said("stopped (incomplete backup)") and D.opens == 1, "不是空的壞副本：不重讀主檔，原因寫副本不完整")
D.again = nil
-- 追加復原驗整份內容時，第二個參數要明確給 false（Kahlua 少傳的固定參數不保證是 nil）
D.disk = { [A.own] = { whole }, [A.own .. ".pending.txt"] = { "append\t" .. (#whole - 1) .. "\n" .. row(A, 771, 6) .. "\n!complete\n" } }
local argc, initial
MVM.Files.resume(A.own, function(...) argc, initial = select("#", ...), select(2, ...); return true end)
check(argc == 2 and initial == false, "追加復原的驗證回呼收到兩個參數")
-- 副本接不上、內容壞掉的共用檔：主檔完整就照用，否則略過；檔案修好後補回
crashed()
D.disk[parts[2]] = { "snapshot\t-1\n" .. B.header .. "\n!complete\n" }
D.disk[shared] = { A.header .. "\n" .. row(A, 740, 9) .. "\n" }
cold(A); X.tick()
check(x(A) == 740 and GOS.said("without its pending copy (recovery failed)") and GOS.said("restored 1 newer vehicle positions (1 from the shared"),
    "副本是別的世界的、主檔是本世界的：照用主檔並留 log")
local good = read(shared)
D.disk = { [shared] = { good:sub(1, -20) } }
cold(A); X.tick(); note(A, 750); save(A)
local r2 = rec(A.oid); r2.lastKnownAtMs = 1; save(A)
D.disk[A.own], D.disk[A.own .. ".pending.txt"], D.disk[shared] = nil, nil, { good }
cold(A); X.tick()
check(x(A) == 740, "共用檔修好後重開，仍補得回來")
for _, only in ipairs({ "", "zzz\n" }) do
    D.disk = { [parts[2]] = { only } }
    cold(B); X.tick()
    check(X.journalApplied and GOS.said("not used (incomplete backup)") and read(parts[2]) == only, "共用主檔不在、只剩壞副本：略過不停寫")
end
-- 降版跑過：共用檔比自己的檔新就取它；解除綁定的車不帶回；同一場壓縮不再讀共用檔
D.disk = {}
cold(B); X.tick(); note(B, 60); save(B)
D.disk[shared] = { B.header .. "\n" .. row(B, 70, 50) .. "\ngone\t9\t9\t0\t" .. intStr(nowMs) .. "\n" }
nowMs = nowMs + 100
cold(B); X.tick()
check(x(B) == 70 and not read(B.own):find("gone", 1, true), "降版期間的較新位置補回，帳本沒有的車不帶過去")
D.locked = shared
for i = 1, 300 do note(B, i) end
check(X.journalApplied and select(2, read(B.own):gsub("\n", "")) < 300 and not read(B.own):find("gone", 1, true), "同一場壓縮只看自己的檔")
D.locked = nil
cold(B); X.tick()
check(x(B) == 300, "壓縮後當機補回最後一筆")
O.setState(rec(B.oid), "RELEASED", "TEST"); save(B)
D.disk[shared] = { B.header .. "\n" .. row(B, 999, 1e6) .. "\n" }
cold(B); X.tick()
check(rec(B.oid).recordState == "RELEASED" and x(B) == 300, "解除綁定的車不因共用檔較新的位置復活")
-- 換帳本後直接呼叫 applyJournal：不沿用上一個帳本讀到的共用列
crashed()
D.fail = A.own .. ".pending.txt"
cold(A); X.tick()
D.fail = nil
nowMs = nowMs + 11000
boot(deepcopy(B.save), true); gmd = deepcopy(B.meta)
D.disk[B.own], D.disk[B.own .. ".pending.txt"] = nil, nil
X.applyJournal()
check(not read(B.own):find(A.oid, 1, true), "換帳本不沿用上一個帳本的共用列")
D.disk = {}
GOS.mode("flat")
GOS.capture(false)
end)();

(function()
out("情境 P7：週期工作只替需要的人解身分、匯出沿用排序（行為與逐人解身分、整份重排相同）")
local TK, X = MVM.Tracking, MVM.Export
boot()
local own = player("own", 1, 1)
for _, n in ipairs({ "m1", "m2", "f1", "f2", "x" }) do player(n, 1, 1) end
newFaction("FX", "own", { "f1", "f2", "m2" })
local car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local r = rec(claim(own, car).oid)
car.seats[0] = own; own.vehicle = car
local T_, D_ = MVM.ACTIONS.TRACK, MVM.ACTIONS.DRIVE
local grantSets = { {}, { { user = "m1", bits = T_ } }, { { user = "m1", bits = T_ }, { user = "m2", bits = D_ } },
    { { user = "m2", bits = D_ + T_ } } }
local factionSets = { false, { bits = T_, state = "GRANTED" }, { bits = D_, state = "GRANTED" }, { bits = T_, state = "SUSPENDED" } }
local mismatch, combos = nil, 0
for _, gs in ipairs(grantSets) do
    for _, fs in ipairs(factionSets) do
        r.grants = gs
        r.factionShare, r.factionName, r.factionOwnerUser = fs and true or nil, fs and "FX" or nil, fs and "own" or nil
        r.factionActionBits, r.factionState = fs and fs.bits or nil, fs and fs.state or nil
        -- 參照：S.audience 裡在線、車主或 S.row 給的權限有 TRACK 的人（改動前的算法）
        local want, on = {}, S.online()
        for who in pairs(S.audience(r)) do
            local row = on[who] and S.row(r, who)
            if row and (who == r.ownerUser or MVM.bitsAllow(row.myBits, "TRACK")) then want[who] = true end
        end
        for k in pairs(outbox) do outbox[k] = {} end
        car.x = car.x + 2; nowMs = nowMs + 600; TK.tick()
        for name, box in pairs(outbox) do
            local got = false
            for _, m in ipairs(box) do if m.command == "trackDelta" then got = true end end
            if got ~= (want[name] == true) then mismatch = mismatch or (name .. " combo " .. combos) end
        end
        combos = combos + 1
    end
end
check(mismatch == nil and combos == 16, "即時位置收件者：16 種分享／陣營組合都與 S.row 判定相同（" .. tostring(mismatch) .. "）")
-- 開車中身分變了（名字改掉）：舊身分的座位收掉、最後位置寫進帳本
car.x = 77; own.name = "renamed"; outbox.renamed = {}
nowMs = nowMs + 600; TK.tick()
check(r.lastKnownX == 77, "開車中 principal 變了：照舊收斂最後位置")
own.name = "own"
-- watchdog：沒有身分（分割畫面）的人坐在受保護車上不查；有身分後一個週期內就查到
local ghost = player("ghost", 1, 1)
ghost.num = 1
car.seats[0] = nil; own.vehicle = nil
car.seats[1] = ghost; ghost.vehicle = car
for _ = 1, 15 do nowMs = nowMs + 100; G.watchdog() end
check(lastOf(ghost, "enforcement") == nil, "watchdog：沒有身分的乘客照舊不查")
ghost.num = 0
for _ = 1, 12 do nowMs = nowMs + 100; G.watchdog() end
check(lastOf(ghost, "enforcement") ~= nil, "有身分後 1.2 秒內被 watchdog 查到")
-- 離線玩家的到期紀錄會清掉
car.seats[1] = nil; ghost.vehicle = nil
for i = #online, 1, -1 do if online[i] == ghost then table.remove(online, i) end end
for _ = 1, 12 do nowMs = nowMs + 100; G.watchdog() end
check(G.R.due[ghost] == nil and G.R.seen[ghost] == nil, "watchdog：離線玩家的到期紀錄一秒內清掉")
-- 匯出：排序鍵沒變就沿用上次順序；車主改了（鍵變了）重新排序，兩種都與清空快取重排的輸出相同
local car2 = vehicle(2, 102, 5002, "Base.CarNormal", 1, 1)
claim(player("zed", 1, 1), car2)
local path = X.folder() .. "vehicles.json"
local function exportNow() nowMs = nowMs + 20000; O.bump(); X.tick(); return table.concat(files[path]) end
local function fresh()
    X.rowCache, X.pendingCache, X.rowOrder, X.pendingOrder, X.exportedRevision, X.lastExportMs = {}, {}, nil, nil, nil, 0
    X.tick(); return table.concat(files[path])
end
X.journalApplied = true
exportNow()
r.lastKnownX = 5
local kept = exportNow()
local keptFresh = fresh()
r.ownerUser = "zzz"
local moved = exportNow()
local movedFresh = fresh()
check(kept == keptFresh and moved == movedFresh and moved:find('"owner": "zed"', 1, true) < moved:find('"owner": "zzz"', 1, true),
    "vehicles.json：沿用與重排的順序都和清空快取的輸出相同（車主改名後順序跟著變）")
r.ownerUser = "own"
-- 停車保全：追蹤的車比每秒能查的多（4×PER_TICK）時輪流查，每台都會布防（舊做法每 tick 從頭走，後面的車永遠輪不到）
boot()
local PG = MVM.Parked
SB.ClaimsPerPlayer = 300
local big = player("big", 1, 1)
local many = {}
for i = 1, 200 do
    local v = vehicle(100 + i, 1000 + i, 6000 + i, "Base.CarNormal", 1, 1)
    v.parts.Engine.dur = 3
    claim(big, v)
    many[#many + 1] = v
end
SB.ClaimsPerPlayer = 3
PG.R.lastScan = 0
for _ = 1, 10 do nowMs = nowMs + 250; PG.tick() end
local armedN = 0
for _, v in ipairs(many) do if v.parts.Engine.dur >= PG.BIG then armedN = armedN + 1 end end
check(armedN == 200 and #many > 4 * PG.PER_TICK, "停車保全：追蹤 200 台（每秒只能查 160 台）2.5 秒內全部布防")
-- 不再追蹤的車累積夠多後壓縮輪詢順序，剩下的照樣輪得到
for i = 1, 150 do many[i].removed = true end
for _ = 1, 8 do nowMs = nowMs + 250; PG.tick() end
local live = 0
for _, e in ipairs(PG.R.order) do if not e.gone then live = live + 1 end end
for i = 151, 200 do many[i].parts.Engine.dur = 3 end -- 重新載入：durability 被重設，下一次檢查要再拉高
for i = 151, 200 do PG.touch(many[i]) end
for _ = 1, 8 do nowMs = nowMs + 250; PG.tick() end
local rearmed = 0
for i = 151, 200 do if many[i].parts.Engine.dur >= PG.BIG then rearmed = rearmed + 1 end end
check(#PG.R.order < 200 and live == 50 and rearmed == 50, "停車保全：移出世界的車清出輪詢順序（壓縮），剩下的照樣每秒檢查")
-- 系統時鐘往回跳：停車保全照樣 tick、每台車照樣輪到
nowMs = nowMs - 3600000
for i = 151, 200 do many[i].parts.Engine.dur = 3; PG.touch(many[i]) end
for _ = 1, 8 do nowMs = nowMs + 250; PG.tick() end
rearmed = 0
for i = 151, 200 do if many[i].parts.Engine.dur >= PG.BIG then rearmed = rearmed + 1 end end
check(rearmed == 50, "時鐘往回跳 → 停車保全照樣每秒檢查、重新布防")
nowMs = nowMs + 3600000
end)(); -- 分號：下一個情境也是 IIFE

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
out("情境 E1：Economy 付費名額（rev 2 權益 consumer 邊界）")
local E = MVM.Econ
local H = { ents = {}, calls = 0, productResult = { ok = true } }
-- 假 Economy server facade：只模擬 VM 用到的 source-bound 方法，權益快照由情境直接指定
local function fake(rev, caps)
    MinidoracatEconomy = { CURRENCIES = { survivor = { id = "survivor" }, cat = { id = "cat" } },
        v1 = { API_MAJOR = 1, API_REVISION = rev, CAPABILITIES = caps, registerSource = function(spec)
            H.calls, H.source = H.calls + 1, spec
            return { modId = spec.modId,
                registerProduct = function(p) H.product = p; return H.productResult end,
                getEntitlement = function(user, productId)
                    if H.throw then error("economy read failed") end
                    if H.fail then return { ok = false, error = H.fail } end
                    if productId ~= MVM.ECON_PRODUCT then return { ok = false, error = "unknown_product" } end
                    return { ok = true, entitlement = H.ents[user] or { usable = 0, permanent = 0, rental = 0 } }
                end,
                onEntitlementChanged = function(fn)
                    if H.subscribeThrow then error("subscription failed") end
                    H.changed = fn
                end }
        end } }
end
local RICH = { entitlements = true, subscriptions = true, rentals = true, setPlan = true, loginNameOnly = true }
boot()
SB.ClaimsPerPlayer = 1
fake(2, RICH)
serverMode = false
E.init()
check(E.status == "OFF" and H.calls == 0, "SP：不註冊 Economy 來源，維持免費核心")
serverMode = true
MinidoracatEconomy = nil
E.init()
check(E.status == "ABSENT" and E.src == nil, "沒裝 Economy：ABSENT，不報錯")
check(O.paidSlotsNow("alice") == 0, "已確認沒裝 Economy：沒有付費名額")
activeMods.MinidoracatEconomyFor42 = true
E.init()
check(E.status == "FAILED" and O.paidSlotsNow("alice") == nil, "Economy 啟用但載入失敗：未確認，不當成沒裝")
activeMods.MinidoracatEconomyFor42 = nil
for _, value in ipairs({ "MinidoracatEconomyFor42", "a;\\MinidoracatEconomyFor42;b" }) do
    serverOpts.Mods = value
    E.init()
    check(E.status == "FAILED" and O.paidSlotsNow("alice") == nil, "Mods 指定但未啟用：" .. value)
end
serverOpts.Mods = nil
E.init()
check(E.status == "FAILED", "無法取得 Mods 設定：保留原有權益")
serverOpts.Mods = ""
fake(2, { entitlements = true, rentals = true, setPlan = true })
E.init()
check(E.status == "UNSUPPORTED" and H.calls == 0 and O.paidSlotsNow("alice") == nil
    and not E.validatePurchase("alice", MVM.ECON_PRODUCT), "混版缺 loginNameOnly：不註冊、不收費、不將付費名額視為零")
fake(1, { post = true })
E.init()
check(E.status == "UNSUPPORTED" and H.calls == 0, "舊版 rev 1（無 entitlements 能力）：不註冊")
fake(2, { entitlements = true, subscriptions = true })
E.init()
check(E.status == "UNSUPPORTED" and H.calls == 0, "rev 2 但仍是單一租約（無 rentals 能力）：不註冊")
fake(2, { entitlements = true, subscriptions = true, rentals = true })
E.init()
check(E.status == "UNSUPPORTED" and H.calls == 0, "舊版 Economy（沒有 setPlan 能力，方案仍歸 Economy）：不註冊")
fake(2, RICH)
H.productResult = { ok = false, error = "invalid_args" }
E.init()
check(E.status == "FAILED" and E.src == nil and O.quotaLimit("alice") == 1, "產品註冊被拒：FAILED，只剩免費基本上限")
H.productResult = { ok = true }
H.subscribeThrow = true
E.init()
check(E.status == "FAILED" and E.src == nil and O.quotaLimit("alice") == 1,
    "權益通知訂閱失敗：FAILED，不啟用付費名額")
H.subscribeThrow = nil
E.init()
check(E.status == "READY" and type(H.changed) == "function", "註冊成功才 READY，並訂閱權益變更")
local cur = {}
for _, id in ipairs(H.source.currencies) do cur[id] = true end
check(cur.survivor and cur.cat, "來源允許所有 Economy 幣別（服主可改用任一幣別計價）")
check(H.source.nameKey == "IGUI_MVM_SourceName", "registerSource 帶來源名稱翻譯鍵 nameKey（經濟管理台用翻譯顯示來源）")

-- 付款即生效、方案由 VM 經 setPlan 送：registerProduct 帶 instant，不帶沙盒對應
local P = H.product
check(P.instant == true and P.sandbox == nil, "registerProduct 帶 instant、不帶 sandbox")
check(P.defaults.permanentEnabled == false and P.defaults.rentalEnabled == false and P.defaults.revision == nil,
    "預設兩種販售都關閉（由服主開啟），defaults 不含 revision")

-- 上限＝基本＋usable
local AL = player("alice", 0, 0)
local ADM = player("admin", 0, 0, { admin = true })
local cars = {}
for i = 1, 4 do cars[i] = vehicle(i, 100 + i, 5000 + i, "Base.CarNormal", 1, 1) end
local a1 = claim(AL, cars[1])
check(a1.ok and cmd(AL, "prepareClaim", { vehicleId = 2 }).reason == "QUOTA_EXCEEDED", "沒有付費名額：基本 1 格用完")
check(E.validatePurchase("alice", MVM.ECON_PRODUCT, "permanent", 1, {}) == true, "名額用完仍可購買（買格就是為了提高上限）")
H.ents.alice = { usable = 2, permanent = 1, rental = 1, state = "active" }
local a2, a3 = claim(AL, cars[2]), claim(AL, cars[3])
check(a2.ok and a3.ok, "已確認永久＋租用：上限＝基本＋usable")
cmd(AL, "fleetSubscribe", {}, false)
local snap = lastOf(AL, "fleetSnapshot")
local q = snap.quota
check(q.base == 1 and q.paid == 2 and q.permanent == 1 and q.rental == 1 and q.total == 3 and q.used == 3
    and q.economy == "READY" and q.pending == nil and snap.quotaLimit == 3, "fleetSnapshot 名額分項：基本／永久／租用／總計／整合狀態（沒有待確認欄位）")
cmd(ADM, "adminSetQuota", { usernames = { "alice" }, amount = 0 })
check(O.quotaBase("alice") == 0 and O.quotaLimit("alice") == 2, "管理員個人上限取代基本（絕對值），付費名額照加")
cmd(ADM, "adminSetQuota", { usernames = { "alice" }, amount = -1 })

-- 權益變更推送：只重送該玩家的快照
local n = #outbox.alice
H.ents.alice = { usable = 3, permanent = 2, rental = 1, state = "active" }
H.changed("alice", MVM.ECON_PRODUCT, {})
check(#outbox.alice == n + 1 and lastOf(AL, "fleetSnapshot").quota.total == 4, "權益變更：重送該玩家快照，名額即時更新")
H.changed("alice", "other_product", {})
H.changed("bob", MVM.ECON_PRODUCT, {})
check(#outbox.alice == n + 1, "別的產品、沒訂閱的玩家都不推送")

-- 到期／退款／Economy 不可用：只擋新增，既有綁定與管理照常
H.ents.alice = { usable = 1, permanent = 1, rental = 0, state = "expired" }
check(cmd(AL, "prepareClaim", { vehicleId = 4 }).reason == "QUOTA_EXCEEDED", "租約到期後超額：拒絕新綁定")
check(records() == 3 and rec(a2.oid).recordState == "ACTIVE" and rec(a3.oid).recordState == "ACTIVE", "超額的既有綁定不解除")
H.throw = true
check(O.quotaLimit("alice") == 1 and E.summary("alice").economy == "UNAVAILABLE", "Economy 查詢出錯：付費 0、UNAVAILABLE，不當成功")
check(cmd(AL, "rename", { expectedOid = a3.oid, expectedEpoch = rec(a3.oid).epoch, name = "mine" }).ok, "Economy 不可用時既有車照常管理")
H.throw = nil
H.fail = "source_disabled"
check(O.quotaLimit("alice") == 1, "權益查詢被拒：付費 0")
H.fail = nil
local badOk = true
for _, bad in ipairs({ { usable = 1.5, permanent = 1 }, { usable = "2", permanent = 2 }, { permanent = 3, rental = 1 } }) do
    H.ents.alice = bad
    if O.quotaLimit("alice") ~= 1 or E.summary("alice").economy ~= "UNAVAILABLE" then badOk = false end
end
check(badOk, "usable 缺或不是非負整數：不猜 permanent＋rental，付費 0")

-- 購買前驗證：付費名額用不到時拒購
serverOpts.DropOffWhiteListAfterDeath = true
local okv, why = E.validatePurchase("alice", MVM.ECON_PRODUCT, "permanent", 1, {})
check(okv == false and why == "CONFIG_BLOCKED", "伺服器擋新綁定時拒絕購買")
serverOpts.DropOffWhiteListAfterDeath = nil
local rdisk, rgmd = GOS.snapshot(), deepcopy(gmd)
rdisk.ledgerRevision = rdisk.ledgerRevision - 3
boot(rdisk, true); gmd = rgmd
okv, why = E.validatePurchase("alice", MVM.ECON_PRODUCT, "rental", 1, {})
check(okv == false and why == "RECOVERY_REQUIRED", "帳本需復原時拒絕購買")

-- client：API 探測、可用性提示、名額視窗純邏輯（BU）與付費名額設定視窗純邏輯（PS）
do
isClient = function() return true end
assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_BillingWindow.lua"))()
isClient = function() return false end
local BU = MVM.BillingUI
MinidoracatEconomy = { v1 = { Client = { API_MAJOR = 1, API_REVISION = 1, CAPABILITIES = { wallet = true } } } }
check(BU.api() == nil, "client：舊版 Economy（rev 1）視為不支援")
local ENT = {}
MinidoracatEconomy.v1.Client = { API_MAJOR = 1, API_REVISION = 2, CAPABILITIES = { entitlements = true }, Entitlements = ENT }
check(BU.api() == nil, "client：rev 2 但仍是單一租約（無 rentals 能力）視為不支援")
MinidoracatEconomy.v1.Client.CAPABILITIES.rentals = true
check(BU.api() == ENT, "client：rev 2＋entitlements＋rentals 能力才使用權益 API")
check(BU.blocker(nil, true, {}) == "IGUI_MVM_Loading" and BU.blocker({ economy = "OFF" }, true, {}) == "IGUI_MVM_Slots_SP"
    and BU.blocker({ economy = "UNAVAILABLE" }, true, {}) == "IGUI_MVM_Slots_Unavailable"
    and BU.blocker({ economy = "READY" }, false, nil) == "IGUI_MVM_Slots_Unsupported"
    and BU.blocker({ economy = "READY" }, true, nil) == "IGUI_MVM_Slots_LoadingPrices"
    and BU.blocker({ economy = "READY" }, true, {}) == nil, "付費區塊可用性：server 整合狀態優先，缺 client API 明確提示")
check(BU.purchaseKey({ ok = false, error = "timeout", unknown = true }) == "IGUI_MVM_Slots_NoAnswer"
    and BU.purchaseKey({ ok = false, error = "insufficient_funds" }) == nil
    and BU.purchaseKey({ ok = true, duplicate = true }) == "IGUI_MVM_Slots_Duplicate"
    and BU.purchaseKey({ ok = true, snapshot = { entitlement = { durable = { status = "pending" } } } }) == "IGUI_MVM_Slots_PaidDone",
    "購買結果：逾時＝未知、拒絕回原因碼；受理即完成，不看存檔狀態（付款當下生效）")
check(BU.stateKey(nil) == "nil/nil" and BU.stateKey({ entitlement = { revision = 4 }, plan = { revision = 2 } }) == "4/2",
    "狀態列訊息綁定權益／方案版本")
local HOUR, DAY, T0 = 3600000, 86400000, 1000000
check(BU.leftText(T0 + 7 * DAY, T0) == "IGUI_MVM_Slots_Days(7)"
    and BU.leftText(T0 + 6 * DAY + 23 * HOUR, T0) == "IGUI_MVM_Slots_DaysHours(6,23)"
    and BU.leftText(T0 + 5 * HOUR - 1, T0) == "IGUI_MVM_Slots_Hours(5)"
    and BU.leftText(T0, T0) == nil and BU.leftText(nil, T0) == nil,
    "剩餘時間：整天只寫天數（不寫 0 小時）、不到一天只寫小時、已到期不顯示")

-- 上限、續租、自動續租暫停與清單說明
local PLAN = { permanentEnabled = true, permanentLimit = 10, permanentPrice = 1000, permanentCurrency = "survivor",
    rentalLimit = 5, rentalEnabled = true, rentalPrice = 250, rentalCurrency = "survivor", rentalDays = 7,
    autoRenewAllowed = true, revision = 3 }
check(BU.permanentMax(PLAN, { permanent = 2 }) == 8 and BU.permanentMax({ permanentLimit = 500 }, { permanent = 0 }) == 100
    and BU.permanentMax(PLAN, { permanent = 10 }) == 0 and BU.clamp(12, 8) == 8 and BU.clamp(0, 8) == 1,
    "買斷數量：1..min(100, 上限－已買)，買滿就不給買")
local function rentalsOf(n)
    local t = {}
    for i = 1, n do t[i] = { id = "r" .. i, quantity = 1 } end
    return t
end
local room, roomWhy = BU.newRental(PLAN, { rentalCommitted = 3, rentals = rentalsOf(2) })
local _, fullWhy = BU.newRental(PLAN, { rentalCommitted = 5, rentals = rentalsOf(2) })
local _, overWhy = BU.newRental(PLAN, { rentalCommitted = 6, rentals = rentalsOf(3) })
local _, countWhy, countMax = BU.newRental({ rentalLimit = 50 }, { rentalCommitted = 10, rentalsMax = 10, rentals = rentalsOf(10) })
check(room == 2 and roomWhy == nil and fullWhy == "IGUI_MVM_Slots_RentalFull" and overWhy == "IGUI_MVM_Slots_OverLimit"
    and countWhy == "IGUI_MVM_Slots_RentalCount" and countMax == 10, "新租約：上限－租用合計；滿額、超過上限、張數已滿各自說明")
local function envOf(ent, available, plan) return { ok = true, available = available, plan = plan or PLAN, entitlement = ent } end
check(BU.sheetMax(envOf({ permanent = 2, rentalCommitted = 3, rentals = rentalsOf(2) }), "permanent") == 8
    and BU.sheetMax(envOf({ rentalCommitted = 3, rentals = rentalsOf(2) }), "rental") == 2
    and BU.sheetMax(envOf({}, nil, { permanentLimit = 10 }), "permanent") == 0,
    "確認頁數量上限：買斷看剩餘上限、租用看 newRental；不開放就是 0")
local liveR = { id = "a", quantity = 2, state = "active", paidUntil = 1 }
local endedR = { id = "b", quantity = 2, state = "expired", paidUntil = 1 }
check(BU.renewReason(envOf({ rentalCommitted = 5 }), liveR) == nil
    and BU.renewReason(envOf({ rentalCommitted = 6 }), liveR) == "OVER"
    and BU.renewReason(envOf({ rentalCommitted = 3 }), endedR) == nil
    and BU.renewReason(envOf({ rentalCommitted = 4 }), endedR) == "OVER"
    and BU.renewReason(envOf({ rentalCommitted = 2 }, false), liveR) == "PAUSED"
    and BU.renewReason(envOf({ rentalCommitted = 2 }), { quantity = 1, state = "paused_system", paidUntil = 1 }) == "PAUSED",
    "續租：有效租約看合計是否超過上限，已到期的要加回自己的名額；暫停販售／系統暫停不能續租")
local agreed = { price = 250, currency = "survivor", days = 7 }
local function autoOn(terms) return { autoRenew = true, autoRenewState = "paused_terms", autoTerms = terms, quantity = 2 } end
local noAuto = { rentalLimit = 5, rentalEnabled = true, rentalPrice = 250, rentalCurrency = "survivor", rentalDays = 7 }
local raised = autoOn({ price = 200, currency = "survivor", days = 7 })
check(not BU.autoPaused(PLAN, { rentalCommitted = 2 }, { autoRenew = true, autoRenewState = "on", autoTerms = agreed })
    and BU.autoPaused(PLAN, { rentalCommitted = 2 }, raised) and BU.needsConsent(PLAN, raised)
    and BU.autoPaused(PLAN, { rentalCommitted = 6 }, { autoRenewState = "on", autoTerms = agreed })
    and not BU.needsConsent(PLAN, { autoRenewState = "on", autoTerms = agreed })
    and BU.autoPaused(noAuto, { rentalCommitted = 2 }, { autoRenewState = "on", autoTerms = agreed })
    and not BU.needsConsent(noAuto, raised)
    and not BU.autoPaused(PLAN, { rentalCommitted = 2 }, { autoRenewState = "pending_off", autoTerms = { price = 1 } }),
    "自動續租：條款變了才要玩家同意（且方案仍提供）；超額、不提供只顯示暫停；已關閉的不算")
check(BU.termsText(nil, PLAN, { price = 200, currency = "survivor", days = 7 }, 2)
        == "IGUI_MVM_Slots_NewPrice(IGUI_MVM_Slots_Money(500,survivor),IGUI_MVM_Slots_Money(400,survivor))"
    and BU.termsText(nil, PLAN, { price = 250, currency = "survivor", days = 5 }, 1)
        == "IGUI_MVM_Slots_NewTerms(IGUI_MVM_Slots_Money(250,survivor),7,IGUI_MVM_Slots_Money(250,survivor),5)",
    "條款變更一句話：只有租金變寫每期金額（原值）；天數或幣別也變才連天數一起寫")
local over2 = BU.notices(envOf({ rentalCommitted = 6, rentals = { liveR, endedR } }))
local stopped = BU.notices(envOf({ rentalCommitted = 2, rentals = { { autoRenewState = "on" },
    { state = "paused_system", autoRenewState = "paused_system" } } }, nil,
    { rentalLimit = 5, rentalEnabled = false, autoRenewAllowed = false }))
local offer = BU.notices(envOf({ rentalCommitted = 2, rentals = { { autoRenewState = "on" } } }, nil, noAuto))
check(#over2 == 1 and over2[1][1] == "IGUI_MVM_Slots_OverLimit" and over2[1][2] == 5 and over2[1][3] == 6
    and #stopped == 2 and stopped[1][1] == "IGUI_MVM_Slots_RentalStopped" and stopped[2][1] == "IGUI_MVM_Slots_SystemPaused"
    and #offer == 1 and offer[1][1] == "IGUI_MVM_Slots_AutoNotOffered"
    and #BU.notices(envOf({ rentalCommitted = 6, rentals = {} })) == 0,
    "租約清單說明：每種狀態只說一次（兩張租約超額只一句）；停租時不另說不提供自動續租；沒有租約不說")
local renewEnv = envOf({ rentals = { { id = "r9", quantity = 3 } } })
local amount, cur, n = BU.sheetMoney(renewEnv, { kind = "renew", rental = "r9" })
local pAmount, pCur, pN = BU.sheetMoney(renewEnv, { kind = "permanent", qty = 2 })
local rAmount = BU.sheetMoney(renewEnv, { kind = "rental", qty = 4 })
check(amount == 750 and cur == "survivor" and n == 3 and pAmount == 2000 and pCur == "survivor" and pN == 2 and rAmount == 1000
    and BU.quoteMatches({ amount = 750, currency = "survivor", termsRevision = 4 }, { amount = 750, currency = "survivor", terms = 4 })
    and not BU.quoteMatches({ amount = 900, currency = "survivor", termsRevision = 4 }, { amount = 750, currency = "survivor", terms = 4 })
    and not BU.quoteMatches({ amount = 750, currency = "cat", termsRevision = 4 }, { amount = 750, currency = "survivor", terms = 4 })
    and not BU.quoteMatches({ amount = 750, currency = "survivor", termsRevision = 5 }, { amount = 750, currency = "survivor", terms = 4 })
    and not BU.quoteMatches({ amount = 750, currency = "survivor" }, { amount = 750, currency = "survivor", terms = 4 }),
    "確認頁金額：買斷／新租約＝數量×單價、續租＝該張名額×目前租金；報價金額、幣別或方案版本（同價改天數）不同就不算相符")
local wrapped = {}
BU.wrap(wrapped, "-------12 days", 8, nil, function(s) return #s end)
check(wrapped[1] == "-------" and wrapped[2] == "12 days" and wrapped[3] == nil,
    "名額視窗換行：照字切時不從數字中間斷，數字和後面緊接的字一起換到下一行")
wrapped = {}
BU.wrap(wrapped, "abcdefghij", 4, nil, function(s) return #s end)
check(wrapped[1] == "abcd" and wrapped[2] == "efgh" and wrapped[3] == "ij", "名額視窗換行：整行都是英數字時照字切")
wrapped = {}
BU.wrap(wrapped, "------\227\128\129" .. "7 \230\151\165\233\150\147", 12, nil, function(s) return #s end)
check(wrapped[1] == "------\227\128\129" and wrapped[2] == "7 \230\151\165\233\150\147",
    "名額視窗換行：數字和後面的中日文單位（中間有空白）一起換到下一行")
wrapped = {}
BU.wrap(wrapped, "租金調為每期 300 倖存幣（原 250 倖存幣）", 48, nil, function(s) return #s end)
check(wrapped[1] == "租金調為每期 300 倖存幣（原 250 倖" and wrapped[2] == "存幣）" and wrapped[3] == nil,
    "名額視窗換行：中文夾數字時在放得下的最後一個字斷，不退回最後一個空白（舊版只排到「（原」，行只用到一半）")
wrapped = {}
BU.wrap(wrapped, "あいうサバイバーコイン", 30, nil, function(s) return #s end)
check(wrapped[1] == "あいう" and wrapped[2] == "サバイバーコイン" and wrapped[3] == nil,
    "名額視窗換行：片假名詞像英文單字一樣整個換到下一行，不切成「サバイバーコイ／ン」")
wrapped = {}
BU.wrap(wrapped, "가나 다라마", 12, nil, function(s) return #s end)
local koWord = wrapped[1] == "가나" and wrapped[2] == "다라마" and wrapped[3] == nil
wrapped = {}
BU.wrap(wrapped, "가나다 3 개", 12, nil, function(s) return #s end)
check(koWord and wrapped[1] == "가나다" and wrapped[2] == "3 개" and wrapped[3] == nil,
    "名額視窗換行：韓文只在詞間空白斷、不切開一個詞（同框架 TextWrap）；數字和後面的韓文單位一起換行")

-- 付費名額設定視窗純邏輯：變更清單、整份送出、草稿 rebase、影響說明
isClient = function() return true end
assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_PaidSlotsWindow.lua"))()
isClient = function() return false end
local PS = MVM.PaidSlotsUI
local BASE = { permanentEnabled = true, permanentPrice = 1000, permanentCurrency = "survivor", permanentLimit = 10,
    rentalEnabled = true, rentalPrice = 250, rentalCurrency = "survivor", rentalDays = 7, rentalLimit = 5,
    graceHours = 24, reminderHours = 24, autoRenewAllowed = true, revision = 4 }
local draft = PS.draftOf(BASE)
check(#PS.FIELDS == 12 and draft.permanentPrice == "1000" and draft.rentalCurrency == "survivor" and draft.autoRenewAllowed == true
    and #PS.changes(BASE, draft) == 0 and PS.BY_FILE["rent.price"].key == "rentalPrice"
    and PS.same(PS.SPEC.rentalDays, "007", 7) and not PS.same(PS.SPEC.rentalDays, "", 0),
    "設定草稿：12 欄、整數存成文字；剛載入沒有變更；設定檔鍵名對回方案欄位；整數比數值、空白不等於 0")
draft.rentalPrice, draft.rentalCurrency, draft.rentalLimit = "300", "cat", "2"
local changed = PS.changes(BASE, draft)
local values = PS.payload(draft)
draft.graceHours = "1x"
local bad, badKey = PS.payload(draft)
draft.graceHours = "24"
check(#changed == 3 and changed[1] == "rentalPrice" and changed[2] == "rentalCurrency" and changed[3] == "rentalLimit"
    and values.rentalPrice == 300 and values.rentalLimit == 2 and values.permanentEnabled == true and values.revision == nil
    and bad == nil and badKey == "graceHours",
    "套用：變更依欄位順序列出；送出整份 12 欄、型別正確；有欄位不是整數就不送並指出那一欄")
local NEWER = {}
for k, v in pairs(BASE) do NEWER[k] = v end
NEWER.permanentPrice, NEWER.rentalLimit, NEWER.revision = 1200, 4, 5
local rebased, others = PS.rebase(BASE, NEWER, draft)
check(rebased.permanentPrice == "1200" and rebased.rentalPrice == "300" and rebased.rentalLimit == "2"
    and rebased.graceHours == "24" and #others == 2 and others[1] == "permanentPrice" and others[2] == "rentalLimit",
    "rebase：沒改的欄位換成最新值、我改過的保留（含別人也改了的欄位）；回報別人改了哪些欄位")
local function keysOf(list)
    local t = {}
    for i, m in ipairs(list) do t[i] = m[1] .. (m[2] ~= nil and ("=" .. tostring(m[2])) or "") end
    return table.concat(t, " ")
end
local function withDraft(edit)
    local d = PS.draftOf(BASE)
    for k, v in pairs(edit) do d[k] = v end
    return keysOf(PS.impacts(BASE, d))
end
check(withDraft({ rentalPrice = "300", rentalLimit = "2" })
        == "IGUI_MVM_Paid_Impact_RentTerms IGUI_MVM_Paid_Impact_RentLimit=2"
    and withDraft({ permanentPrice = "1200", rentalLimit = "9", graceHours = "48" }) == ""
    and withDraft({ rentalEnabled = false, rentalPrice = "300" }) == "IGUI_MVM_Paid_Impact_RentOff"
    and withDraft({ autoRenewAllowed = false }) == "IGUI_MVM_Paid_Impact_AutoOff"
    and withDraft({ permanentEnabled = false }) == "IGUI_MVM_Paid_Impact_BuyOff"
    and withDraft({ permanentLimit = "3" }) == "IGUI_MVM_Paid_Impact_BuyLimit=3",
    "影響說明只列這次會發生的：改租金才提自動續租、調低上限才提超額；漲買斷價、調高上限、改寬限不列")
local function name(id) return "<" .. tostring(id) .. ">" end
check(PS.changeLine("rentalCurrency", "survivor", "cat", name)
        == "IGUI_MVM_Paid_ChangeLine(IGUI_MVM_Paid_Name_rentalCurrency,<survivor>,<cat>)"
    and PS.changeLine("rentalEnabled", true, false, name)
        == "IGUI_MVM_Paid_ChangeLine(IGUI_MVM_Paid_Name_rentalEnabled,IGUI_MVM_Paid_On,IGUI_MVM_Paid_Off)"
    and PS.bannerText({ actor = "test2" }, { "permanentPrice" }, BASE, NEWER, true, name)
        == "IGUI_MVM_Paid_BannerKept(test2,IGUI_MVM_Paid_ChangeShort(IGUI_MVM_Paid_Name_permanentPrice,1000,1200))"
    and PS.bannerText({ origin = "file", actor = "file" }, { "rentalLimit" }, BASE, NEWER, false, name)
        == "IGUI_MVM_Paid_Banner(IGUI_MVM_Paid_FileActor,IGUI_MVM_Paid_ChangeShort(IGUI_MVM_Paid_Name_rentalLimit,5,4))"
    and PS.lastText({ actor = "test", reason = "  " }) == "IGUI_MVM_Paid_LastByNoReason(test)"
    and PS.trim("  summer \n") == "summer",
    "變更前後與橫幅：誰（設定檔另外標示）、哪個欄位、舊值改為新值；原因只有空白視為沒寫")
local paidLog, realPaidLog = {}, MVM.log
MVM.log = function(msg) paidLog[#paidLog + 1] = tostring(msg) end
local unknownText = PS.fileErrorText("unknown_product", "rent.price")
MVM.log = realPaidLog
check(PS.fileErrorText("invalid_plan", "rent.limit")
        == "IGUI_MVM_Paid_FileErr_invalid_plan(IGUI_MVM_Paid_Name_rentalLimit,rent.limit)"
    and PS.fileErrorText("missing_field", "buy") == "IGUI_MVM_Paid_FileErr_missing_field(buy,buy)"
    and PS.fileErrorText("unknown_field", "buy.discount") == "IGUI_MVM_Paid_FileErr_unknown_field(buy.discount,buy.discount)"
    and PS.fileErrorText("invalid_json", "rent.price") == "IGUI_MVM_Paid_FileErr_invalid_json"
    and unknownText == "IGUI_MVM_Paid_FileErr_other" and not unknownText:find("unknown_product", 1, true)
    and paidLog[1] ~= nil and paidLog[1]:find("unknown_product", 1, true) ~= nil,
    "設定檔錯誤句：%1＝欄位顯示名稱（對不到方案欄位就是檔案鍵）、%2＝檔案鍵；沒有欄位的碼不帶參數；未知碼走不帶參數的 other，原碼只進 log")
do -- 錯誤句的四語字串：每個碼都有、帶欄位的有 %1 與 %2、沒有欄位與 other 不帶參數（Economy 以同一組參數組句）
    local bad = {}
    for _, lang in ipairs({ "CH", "CN", "EN", "JP" }) do
        local fh = assert(io.open(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json", "rb"))
        local text = fh:read("a")
        fh:close()
        local function value(code) return text:match('"IGUI_MVM_Paid_FileErr_' .. code .. '": "([^\n]-)",?\n') end
        for _, code in ipairs({ "invalid_json", "unreadable", "write_failed", "other" }) do
            local v = value(code)
            if v == nil or v:find("%", 1, true) then bad[#bad + 1] = lang .. ":" .. code end
        end
        for _, code in ipairs({ "missing_field", "invalid_type", "invalid_plan" }) do
            local v = value(code)
            if v == nil or not v:find("%1", 1, true) or not v:find("%2", 1, true) then bad[#bad + 1] = lang .. ":" .. code end
        end
        for _, code in ipairs({ "unknown_field" }) do
            local v = value(code)
            if v == nil or not v:find("%2", 1, true) then bad[#bad + 1] = lang .. ":" .. code end
        end
        if not text:find('"IGUI_MVM_SourceName": "', 1, true) then bad[#bad + 1] = lang .. ":SourceName" end
    end
    check(#bad == 0, "設定檔錯誤句四語：參數照約定（欄位名 %1、檔案鍵 %2；沒有欄位與 other 不帶參數）、來源名稱有譯文" .. (#bad > 0 and (" " .. table.concat(bad, " ")) or ""))
end
check(PS.INPUT_DIGITS >= #tostring(1000000000),
    "設定視窗整數欄打得下 Economy 允許的最大價格 1000000000（10 位）")
local fxs, frows, fn = PS.flow({ 100, 90, 40 }, 300, 200, 480, 6)
local oxs, _, on = PS.flow({ 50, 50 }, 300, 200, 480, 6)
check(fxs[1] == 300 and frows[1] == 0 and fxs[2] == 200 and frows[2] == 1 and fxs[3] == 296 and frows[3] == 1 and fn == 2
    and on == 1 and oxs[2] == 356,
    "設定視窗價格列：幣別與註記放不下就換到下一行、對齊輸入框左緣；放得下維持一行")

-- 載入真正視窗操作方法；只替代未啟動遊戲時不存在的 UI 建構依賴與 Economy 傳輸。
local savedUI, savedPanel, savedFont, savedCore = MinidoracatUI, ISPanel, UIFont, getCore
getCore = function() return { getScreenWidth = function() return 1920 end } end
local savedWindow, savedBillingUI = MVM.BillingWindow, MVM.BillingUI
MinidoracatUI = { v1 = { API_MAJOR = 1, API_REVISION = 12,
    CAPABILITIES = { window = true, controls = true, dialog = true },
    Theme = { create = function(options) return options end },
    Dialog = { show = function(opts) return opts end } } }
ISPanel = { derive = function() return {} end }
UIFont = { Small = 1, Medium = 2, Large = 3 }
isClient = function() return true end
assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_BillingWindow.lua"))()
isClient = function() return false end
-- 設定視窗用到 rev 11 的 Button:setActive、rev 16 的 TextField:setInvalid：框架較舊或沒有欄位錯誤框時不建視窗，
-- 名額視窗的管理員入口改說明要更新框架
local savedPaid = MVM.PaidSlotsWindow
MVM.PaidSlotsWindow = nil
MinidoracatUI.v1.API_REVISION = 15
MinidoracatUI.v1.CAPABILITIES.textFieldInvalid = true
isClient = function() return true end
assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_PaidSlotsWindow.lua"))()
local rev10 = MVM.PaidSlotsWindow
MinidoracatUI.v1.API_REVISION = 16
MinidoracatUI.v1.CAPABILITIES.textFieldInvalid = false
assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_PaidSlotsWindow.lua"))()
rev10 = rev10 or MVM.PaidSlotsWindow
MinidoracatUI.v1.CAPABILITIES.textFieldInvalid = true
assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_PaidSlotsWindow.lua"))()
isClient = function() return false end
local rev11 = MVM.PaidSlotsWindow
MVM.PaidSlotsWindow = nil
local adminProbe = setmetatable({}, MVM.BillingWindow)
adminProbe:onAdmin()
check(rev10 == nil and rev11 ~= nil and adminProbe.message == "IGUI_MVM_NeedFramework" and adminProbe.messageToken == "errorText",
    "設定視窗需要框架 rev 16＋textFieldInvalid：rev 15 或沒有該能力不建視窗，入口按下說明要更新框架")
do -- 設定視窗捲動：內容高於可視就捲、只顯示完整在可視範圍的控制項、輸入框停到畫面外並放掉鍵盤、頁尾不捲
    local function ctl(y, entry)
        local c = { contentY = y, contentX = 20, height = 30, x = 20, visible = true }
        function c:setY(v) self.y = v end
        function c:setX(v) self.x = v end
        function c:setVisible(v) self.visible = v end
        if entry then
            c.focused = true
            c._entry = { unfocus = function() c.focused = false end }
            c._entry.parent = c
            function c:isFocused() return self.focused end
        end
        return c
    end
    local first, field, last, footBtn = ctl(10), ctl(400, true), ctl(600), ctl(0)
    footBtn.y = 5
    local pw = setmetatable({ body = { height = 300 }, contentH = 700, scroll = 0, placed = { first, field, last },
        footPlaced = { footBtn }, focusList = {}, focusPool = {} }, rev11)
    pw:setScroll(9999)
    local bottomView = pw.scroll == 400 and not first.visible and last.visible and last.y == 200 and field.x == 20
        and field.y == 0
    pw:setScroll(0)
    check(bottomView and first.visible and not last.visible and field.visible and field.x < -1000 and field.focused == false
        and footBtn.y == 5,
        "設定視窗捲動：捲到底夾在內容高－可視高；捲出的按鈕隱藏、輸入框停到畫面外仍可見並放掉鍵盤；頁尾不跟著捲")
    pw:buildFocus()
    local d = pw.focusList
    field.scrollTo = function(f) pw:scrollTo(f) end
    local owner = d[2].scrollOwner
    if owner and owner.scrollTo then owner:scrollTo(d[2].control) end
    check(#d == 4 and d[1].kind == "group" and d[1].scrollOwner == pw.body and d[2].kind == "entry"
        and d[2].control == field._entry and d[2].frame == field and owner == field and d[2].control.parent == owner
        and d[4].controls[1] == footBtn and d[4].scrollOwner == nil and pw.scroll == 130 and field.x == 20 and field.y == 270,
        "設定視窗焦點：輸入框描述的 scrollOwner 是它的 TextField（entry 的 parent），落點前捲進可視範圍；頁尾描述不捲動")
end
do -- 手把開窗：GET 回來第一次排出表單後落到第一個目標，只落一次；不是手把就不落
    local focused
    local v1 = MinidoracatUI.v1
    v1.API_REVISION, v1.CAPABILITIES.focus = 16, true
    v1.Focus = { holdsJoypad = function(win) return win.joy end,
        focusControl = function(c, ring) focused = { c = c, ring = ring } end,
        onFocus = function(root) focused = { root = root } end }
    isClient = function() return true end
    assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_PaidSlotsWindow.lua"))()
    isClient = function() return false end
    local P2, first = MVM.PaidSlotsWindow, {}
    local early = setmetatable({ landPending = true, win = { joy = true }, focusList = {} }, P2)
    early:landJoypad()
    local lw = setmetatable({ landPending = true, win = { joy = true }, focusList = { { control = first } } }, P2)
    lw:landJoypad()
    local once = focused ~= nil and focused.c == first and focused.ring == true and lw.landPending == nil
    focused = nil
    lw:landJoypad()
    local mouse = setmetatable({ landPending = true, win = { joy = false }, focusList = { { control = first } } }, P2)
    mouse:landJoypad()
    check(early.landPending == true and once and focused == nil and mouse.landPending == nil,
        "設定視窗手把開窗：表單排出後落到第一個目標（畫框），只落一次；還沒有目標時等下一次；滑鼠開窗不落")
    -- 關閉設定視窗：前景與鍵盤交回開它的視窗（Focus.onFocus 會 bringToTop 並成為作用中 root）；
    -- 開啟者已關、或不是從視窗開的就不動
    local function fakeWin(shown)
        local o = { javaObject = {}, shown = shown }
        function o:getIsVisible() return self.shown end
        function o:setVisible(v) self.shown = v end
        return o
    end
    local billingWin, cw = fakeWin(true), setmetatable({ win = fakeWin(true) }, P2)
    cw:watchClose()
    cw.opener = billingWin
    focused = nil
    cw.win:setVisible(true)
    local stillOpen = focused == nil
    cw.win:setVisible(false)
    local back = focused and focused.root == billingWin and cw.opener == nil
    focused = nil
    cw.win:setVisible(true)
    cw.opener = fakeWin(false)
    cw.win:setVisible(false)
    local hiddenOpener = focused == nil
    cw.win:setVisible(true)
    cw.win:setVisible(false)
    check(stillOpen and back and hiddenOpener and focused == nil,
        "關閉設定視窗：前景與鍵盤交回開它的視窗；開啟者已關或沒有開啟者時不動")
    v1.CAPABILITIES.focus, v1.Focus = nil, nil
end
do -- 套用前試算：同一個視窗換成複核頁；暫停 > 0 時先寫張數、「套用變更」用 danger；原因必填；結果以 setPlan 的計數為準
    local reqs = {}
    local C0 = MVM.Client
    local realReq, realPlayer = C0.request, getSpecificPlayer
    local sent = true
    C0.request = function(_, name, args, cb) reqs[#reqs + 1] = { name = name, args = args, cb = cb }; return sent end
    getSpecificPlayer = function() return {} end
    local function cur(id) return "cur:" .. tostring(id) end
    local function win()
        local pw = setmetatable({ product = MVM.ECON_PRODUCT, base = {}, data = {}, opened = 1, visible = true }, rev11)
        pw.win = { getIsVisible = function() return pw.visible end }
        pw.reasonEntry = { text = "x", getText = function(e) return e.text end, setText = function(e, t) e.text = t end,
            setInvalid = function(e, v) e.invalid = v end }
        for k, v in pairs(BASE) do pw.base[k] = v end
        pw.draft = PS.draftOf(pw.base)
        pw.draft.rentalPrice = "300"
        pw:onApply()
        return pw, reqs[#reqs]
    end
    local function lines(pw) return PS.reviewLines(pw.base, pw.draft, pw.review.pv, cur) end
    local function has(ls, s)
        for _, l in ipairs(ls) do if l[1] and l[1]:find(s, 1, true) then return true end end
        return false
    end
    local pw, r1 = win()
    local previewSent = r1.name == "adminPaidSlots" and r1.args.op == "PREVIEW" and r1.args.values.rentalPrice == 300
        and r1.args.expectedRevision == nil and pw.busy == "preview" and pw.review == nil
    r1.cb({ ok = true, preview = true, revision = BASE.revision, pausedConsents = 2, pausedAccounts = 1, resumedConsents = 0 })
    local ls, danger = lines(pw)
    local warned = pw.review ~= nil and pw.review.revision == BASE.revision and danger == true
        and ls[1][1] == "IGUI_MVM_Paid_PausedWarn(2,1)" and ls[1][2] == "errorText" and has(ls, "IGUI_MVM_Paid_ChangeLine")
        and not has(ls, "IGUI_MVM_Paid_ResumedNote") and pw.busy == nil and pw.reasonEntry.text == ""
    local nReq = #reqs
    pw.reasonEntry.text = "  "
    pw:onConfirm()
    local blank = #reqs == nReq and pw.reasonEntry.invalid == true and pw.review ~= nil
        and pw.message == "IGUI_MVM_Reason_NEED_REASON" and pw.messageToken == "errorText"
    pw.reasonEntry.text = " raise "
    pw:onConfirm()
    local r2 = reqs[nReq + 1]
    local setSent = #reqs == nReq + 1 and r2.args.op == "SET" and r2.args.expectedRevision == BASE.revision and r2.args.reason == "raise"
    r2.cb({ ok = true, revision = 5, changed = { "rentalPrice" }, pausedConsents = 3, pausedAccounts = 2, resumedConsents = 1 })
    check(previewSent and warned and blank and setSent and pw.review == nil
        and pw.message == "IGUI_MVM_Paid_Applied IGUI_MVM_Paid_PausedDone(3,2) IGUI_MVM_Paid_ResumedDone(1)",
        "設定視窗套用：先送 PREVIEW；複核頁第一行寫暫停張數與玩家數、「套用變更」danger；原因空白標出原因欄、不送；"
        .. "填了才送 SET 帶試算時的 revision，完成回表單，訊息用 setPlan 回的計數（3 張、2 位、恢復 1 張）")
    local zw, zr = win()
    zr.cb({ ok = true, preview = true, revision = BASE.revision, pausedConsents = 0, pausedAccounts = 0, resumedConsents = 1 })
    local zl, zdanger = lines(zw)
    local ow, orq = win()
    orq.cb({ ok = true, preview = false })
    local ol, odanger = lines(ow)
    check(zdanger == false and not has(zl, "PausedWarn") and has(zl, "IGUI_MVM_Paid_ImpactItem(IGUI_MVM_Paid_ResumedNote(1))")
        and ow.review ~= nil and ow.review.pv == nil and odanger == false and not has(ol, "PausedWarn")
        and zw.busy == nil and ow.busy == nil,
        "試算沒有暫停：複核頁照舊、不是 danger，恢復張數列在會影響裡；舊 Economy（preview=false）照樣進複核頁")
    local back = ow:escape() and ow.review == nil and ow.draft.rentalPrice == "300" and ow:escape() == false
    local tw, tr = win()
    tr.cb({ ok = true, preview = true, revision = BASE.revision, pausedConsents = 0 })
    tw.reasonEntry.text = "r"
    tw:onConfirm()
    reqs[#reqs].cb({ ok = false, reason = "STALE_REVISION" })
    local staleSet = tw.review == nil and reqs[#reqs].args.op == "GET"
    local ew, er = win()
    er.cb({ ok = true, preview = true, revision = BASE.revision, pausedConsents = 0 })
    local savedInst = rev11.instances
    rev11.instances = { [MVM.ECON_PRODUCT] = ew }
    rev11.onEconomyChanged({ sourceMod = MVM.ECON_SOURCE, productId = MVM.ECON_PRODUCT, plan = { revision = BASE.revision + 1 } })
    rev11.instances = savedInst
    check(back and staleSet and ew.review == nil and reqs[#reqs].args.op == "GET",
        "複核頁：返回修改／Esc 回表單、草稿不動（在表單交回框架）；套用時別人先改了（STALE_REVISION）或 Economy 推播新方案：回表單並重新讀")
    local sw, sr = win()
    sr.cb({ ok = true, preview = true, revision = BASE.revision + 1, pausedConsents = 0 })
    local reload = reqs[#reqs]
    local bw, br = win()
    br.cb({ ok = false, reason = "INVALID_PLAN", field = "rent.price" })
    check(sw.review == nil and sw.message == MVM.reasonText("STALE_REVISION") and reload.args.op == "GET"
        and bw.review == nil and bw.badField == "rentalPrice" and bw.messageToken == "errorText",
        "試算時方案已被別人改過（revision 不同）：不進複核頁、說明並重新讀；試算被拒：標出欄位、不進複核頁")
    local cw, cr = win()
    cw.visible = false
    cr.cb({ ok = true, preview = true, revision = BASE.revision, pausedConsents = 0, pausedAccounts = 0, resumedConsents = 0 })
    local rw, rr = win()
    rw.opened, rw.busy = 2, "get"
    rr.cb({ ok = true, preview = true, revision = BASE.revision, pausedConsents = 0, pausedAccounts = 0, resumedConsents = 0 })
    sent = false
    local mw = win()
    sent = true
    check(cw.review == nil and rw.review == nil and rw.busy == "get" and mw.busy == nil,
        "試算回來時視窗已關掉或重開過：不進舊草稿的複核頁、不動重開後的忙碌狀態；協定不符沒送出：不卡在試算中")
    C0.request, getSpecificPlayer = realReq, realPlayer
end
MVM.PaidSlotsWindow = savedPaid
MinidoracatUI.v1.API_REVISION = 12
local w = setmetatable({ live = true, env = { ok = true, entitlement = {}, plan = {} } }, MVM.BillingWindow)
do -- 名額合窗：開另一個商品只切分頁，原 pane 的確認頁、付款鎖、處理中與訊息留著；再開同一個作用中的 pane 才回總覽
    local BW = MVM.BillingWindow
    local function pane(product)
        return setmetatable({ product = product, body = { setVisible = function(b, v) b.shown = v end } }, BW)
    end
    local econ, guard = pane(MVM.ECON_PRODUCT), pane(MVM.GUARD_PRODUCT)
    econ.body.shown = true
    local selected, hidden, tabsOn
    local shell = { active = econ, win = { setVisible = function() end, bringToTop = function() end },
        tabs = { setSelected = function(_, id) selected = id end, setEnabled = function(_, on) tabsOn = on end,
            setItemVisible = function(_, id, v) if id == MVM.GUARD_PRODUCT then hidden = not v end end } }
    econ.shell, guard.shell = shell, shell
    local saved = { BW.shell, BW.instances, BW.instance, BW.new, MVM.guardModeFor }
    BW.shell, BW.instances = shell, { [MVM.ECON_PRODUCT] = econ, [MVM.GUARD_PRODUCT] = guard }
    local built = 0
    BW.new = function() built = built + 1 end
    econ.sheet, econ.order, econ.busy, econ.message = { kind = "rental" }, { quoteId = "q" }, "quote", "m"
    local got = BW.open(MVM.GUARD_PRODUCT)
    local kept = econ.sheet ~= nil and econ.order ~= nil and econ.busy == "quote" and econ.message == "m"
    local switched = got == guard and BW.instance == guard and shell.active == guard and selected == MVM.GUARD_PRODUCT
        and guard.body.shown == true and econ.body.shown == false
    guard.sheet = { kind = "renew" }
    BW.open(MVM.GUARD_PRODUCT)
    local reopened = guard.sheet == nil and guard.requested == false
    guard.sheet = { kind = "renew" }
    -- 停車保全不走付費名額：防破壞分頁藏起來，正開著就切回綁定名額（確認頁照樣留著）
    MVM.guardModeFor = function() return MVM.GUARD.OFF end
    -- 付款等回覆時分頁列鎖住（結果只寫進這一頁）；回覆到了再開
    guard.busy = "purchase"
    guard:tick()
    local locked = tabsOn == false
    guard.busy = nil
    guard:tick()
    local back = hidden and shell.active == econ and BW.instance == econ and guard.sheet ~= nil and econ.sheet ~= nil
    BW.shell, BW.instances, BW.instance, BW.new, MVM.guardModeFor = saved[1], saved[2], saved[3], saved[4], saved[5]
    check(built == 0 and kept and switched and reopened and back and locked and tabsOn == true,
        "名額合窗：開另一個商品只切分頁、不動原 pane 的確認頁與付款鎖；再開同一個才回總覽；防破壞分頁隱藏時切回綁定名額；付款等回覆時鎖分頁列")
end
do -- 租用確認頁在窄視窗（長語言、大字級）不超出內容寬：開關標籤只放短句，每期金額另起一行換行
    local savedTM = getTextManager
    getTextManager = function()
        return { MeasureStringX = function(_, _, s) return #s * 7 end, getFontHeight = function() return 10 end }
    end
    local function fake(width)
        local c = { width = width, height = 20 }
        function c:setEnabled() end
        function c:setChecked() end
        function c:setTitle(t) self.title = t end
        function c:setLabel(l) self.label = l end
        function c:setWidth(v) self.width = v end
        function c:setX(v) self.x = v end
        return c
    end
    local box = fake(0)
    box.extraW = 44
    local sw = setmetatable({ live = true, lines = {}, placed = {}, y = 12, innerW = 260,
        env = { ok = true, plan = PLAN, entitlement = { rentalCommitted = 3, rentals = {} },
            balances = { survivor = { available = 99999 } } },
        less = fake(20), more = fake(20), sheetAuto = box, btnPay = fake(60), btnCancel = fake(60) }, MVM.BillingWindow)
    sw:onRent()
    sw.sheet.auto = true
    sw:layoutSheet(ENT, sw.env, { total = 5 })
    local right, over = 12 + 260, {}
    for _, l in ipairs(sw.lines) do
        if l.x + #l.text * 7 > right then over[#over + 1] = l.text end
    end
    for _, c in ipairs(sw.placed) do
        if c.x + c.width > right then over[#over + 1] = tostring(c.label or c.title) end
    end
    local quiet = sw.sheet.notice == nil
    local newer = {}
    for k, v in pairs(PLAN) do newer[k] = v end
    newer.revision, newer.rentalDays = PLAN.revision + 1, 14
    sw.env.plan, sw.lines, sw.placed, sw.y = newer, {}, {}, 12
    sw:layoutSheet(ENT, sw.env, { total = 5 })
    local told = false
    for _, l in ipairs(sw.lines) do told = told or l.text == "IGUI_MVM_Slots_PlanUpdated" end
    getTextManager = savedTM
    check(#over == 0 and box.label == "IGUI_MVM_Slots_SheetAutoBox",
        "租用確認頁：每行文字與控制項都在內容寬內；到期自動續租開關只放短句，每期金額另起一行")
    check(quiet and told and sw.sheet.notice == "plan" and sw.sheet.terms == newer.revision,
        "確認頁：正常開頁不提示；開著時方案變了（同價改天數的變更通知先到）就換成新條件並提示方案已變更（不說「沒有付款」）")
end
local purchaseReply, orderReply, requestedOrder, lastQuote
local purchaseCount, quoteCount = 0, 0
ENT.purchase = function(_, quoteId, cb) purchaseCount = purchaseCount + 1; purchaseReply = cb; lastQuote.paid = quoteId; return "purchase" end
ENT.quote = function(_, _, kind, qty, cb, rental)
    quoteCount = quoteCount + 1
    lastQuote = { kind = kind, qty = qty, rental = rental, cb = cb }
    return "quote"
end
ENT.getOrder = function(_, _, id, cb) requestedOrder, orderReply = id, cb; return "order" end
-- instant 商品：paid／refunded 直接是最終結果（Economy orderOutcome）
ENT.orderOutcome = function(reply)
    local order = reply.order
    if not reply.ok or reply.known ~= true or not order then return "unknown" end
    if order.paid == false and order.final == true then return "not_paid" end
    if order.status == "paid" or order.status == "refunded" then return order.status end
    return "processing"
end
lastQuote = {}
local quote = { id = "quote-1", orderId = "order-1" }
w:purchase(quote)
purchaseReply({ ok = false, error = "timeout", unknown = true })
w:startQuote("permanent", 1)
w:purchase(quote)
check(not w:canPurchase() and w.order.quoteId == "quote-1" and w.order.orderId == "order-1"
    and purchaseCount == 1 and quoteCount == 0 and w.message == "IGUI_MVM_Slots_NoAnswer" and w.messageToken == "accent",
    "付款逾時保留原識別，按鈕與直接操作都不能重購；狀態列（金色）請玩家查詢購買結果")
w:onCheckOrder()
orderReply({ ok = true, known = false, quoteState = "gone" })
check(not w:canPurchase() and requestedOrder == "order-1" and w.order.orderId == "order-1",
    "查無訂單或 gone 不是未付款證明，付款鎖不解除")
w:onCheckOrder()
orderReply({ ok = false, unknown = true, error = "timeout" })
check(not w:canPurchase() and w.order.orderId == "order-1", "查詢再次逾時仍保留原付款鎖")
w:onCheckOrder()
orderReply({ ok = true, known = true, order = { orderId = "unrelated-renewal", status = "paid" } })
check(not w:canPurchase(), "另一筆已付款訂單不能解除本筆未知付款")
w:onCheckOrder()
orderReply({ ok = true, known = true, order = { orderId = "order-1", status = "processing" } })
check(not w:canPurchase(), "同筆訂單還沒有最終結果，仍禁止再買")
w:onCheckOrder()
orderReply({ ok = true, known = true, order = { orderId = "order-1", status = "paid" } })
check(w:canPurchase() and w.order == nil and w.message == "IGUI_MVM_Slots_PaidDone" and w.messageToken == "text",
    "查回同筆 paid：解除付款鎖，狀態列白字說付款完成")
w:purchase(quote)
purchaseReply({ ok = true, orderId = "order-1" })
check(w:canPurchase() and w.order == nil and w.message == "IGUI_MVM_Slots_PaidDone",
    "付款受理就完成（付款當下生效），可以馬上再買")
w:purchase(quote)
purchaseReply({ ok = false, error = "insufficient_funds" })
check(w:canPurchase() and w.messageToken == "errorText", "server 明確拒絕購買時解除付款鎖並以紅字顯示原因")
local function resetBillingIdentity()
    local BW, original = MVM.BillingWindow, getSpecificPlayer
    getSpecificPlayer = function() return {} end
    local liveShell, panes = BW.shell, BW.instances
    BW.shell, BW.instances = {win={setVisible=function() end}}, { w }
    MVM.clientReceive("mutationAck", {to = "local:0", identityDenied = true, reason = "IDENTITY_UNVERIFIED"})
    getSpecificPlayer = original
    BW.shell, BW.instances = liveShell, panes
end
w:purchase(quote)
resetBillingIdentity()
purchaseReply({ ok = true, orderId = "order-1" })
check(not w.busy and not w.sheet and not w.order and not w.env and not w.message,
    "身分重置後舊帳付款回覆不能回填舊資料或提示")
w.env = { ok = true, entitlement = {}, plan = {} }
w:say("old")
w:syncMessage("1/3")
w:syncMessage("1/3")
local kept = w.message
w:syncMessage("2/3")
check(kept == "old" and w.message == nil, "新狀態到達（權益或方案版本變了）就清掉舊的狀態列訊息")

-- 確認頁：數量、報價金額相符才付款，不同就不付並提示；續租只送租約 id
local renewed = { id = "r1", quantity = 2, state = "active", paidUntil = 1,
    terms = { price = 200, amount = 400, currency = "survivor", days = 7 } }
w.env = { ok = true, plan = PLAN, entitlement = { permanent = 2, rentalCommitted = 3, revision = 4, rentals = { renewed } } }
w:onBuyPermanent()
w.sheet.qty = 50
w:onPay()
check(w.sheet.kind == "permanent" and lastQuote.kind == "permanent" and lastQuote.qty == 8 and lastQuote.rental == nil
    and w.sheet.expect.amount == 8000, "買斷確認頁：送出數量夾回可買上限，記下畫面上的金額")
local before = purchaseCount
lastQuote.cb({ ok = true, quote = { id = "q-p1", orderId = "o-p1", kind = "permanent", quantity = 8, amount = 9600, currency = "survivor",
    termsRevision = 3 } })
check(purchaseCount == before and w.sheet ~= nil and w.sheet.notice == true and w.order == nil,
    "報價金額和確認頁不同（方案剛改）：不付款，留在確認頁提示價格已變更")
w:onPay()
lastQuote.cb({ ok = true, quote = { id = "q-p1b", orderId = "o-p1b", kind = "permanent", quantity = 8, amount = 8000, currency = "survivor",
    termsRevision = 4 } })
check(purchaseCount == before and w.sheet.notice == true and w.order == nil and w.sheet.expect.terms == 3,
    "報價金額幣別相同但方案版本比畫面新（同價改天數，客戶端還沒收到變更）：不付款，留在確認頁提示")
w:onPay()
lastQuote.cb({ ok = true, quote = { id = "q-p2", orderId = "o-p2", kind = "permanent", quantity = 8, amount = 8000, currency = "survivor",
    termsRevision = 3 } })
check(purchaseCount == before + 1 and lastQuote.paid == "q-p2" and w.sheet.notice == nil,
    "報價金額相符：立刻以同一張報價付款")
purchaseReply({ ok = true, orderId = "o-p2" })
check(w.sheet == nil and w.message == "IGUI_MVM_Slots_PaidDone", "付款成功回總覽")
w:onRenew({ internal = "r1" })
w:onPay()
check(w.sheet.kind == "renew" and lastQuote.kind == "rental" and lastQuote.qty == nil and lastQuote.rental == "r1"
    and w.sheet.expect.amount == 500, "續租只送租約 id，金額＝該張名額×目前租金")
w.busy = "quote"
w:closeSheet()
local heldWhileQuoting = w.sheet ~= nil
w.busy = nil
w:closeSheet()
check(heldWhileQuoting and w.sheet == nil, "確認頁：報價／付款進行中不能關，否則 Esc／取消回總覽")
w.env.entitlement.rentalCommitted = 6
w:onRenew({ internal = "r1" })
check(w.sheet == nil, "租用合計超過上限：續租按鈕不開確認頁")

-- 新租約勾了到期自動續租：付款成功後替這張新租約（id＝訂單 id）送同意，條款＝報價的方案版本
local consent
ENT.setAutoRenew = function(_, _, enabled, revision, terms, cb, rental)
    consent = { enabled = enabled, revision = revision, terms = terms, rental = rental, cb = cb }
    return "consent"
end
w.env.entitlement.rentalCommitted = 3
w:onRent()
w.sheet.qty, w.sheet.auto = 2, true
w:onPay()
lastQuote.cb({ ok = true, quote = { id = "q-r", orderId = "o-r", kind = "rental", quantity = 2, amount = 500,
    currency = "survivor", termsRevision = 3 } })
purchaseReply({ ok = true, orderId = "o-r", snapshot = { entitlement = { revision = 9 }, plan = { revision = 3 } } })
check(consent and consent.enabled == true and consent.rental == "o-r" and consent.revision == 9 and consent.terms == 3
    and w.busy == "autoRenew", "新租約勾自動續租：付款後用新權益版本與報價的條款版本替新租約送同意")
consent.cb({ ok = false, error = "terms_changed" })
check(w.busy == nil and w.messageToken == "errorText" and w.message:find("IGUI_MVM_Slots_PaidAutoFailed", 1, true) == 1,
    "付款後同意失敗：說明付款已完成、自動續租沒開與原因")
consent, purchaseReply = nil, nil
w:onRent()
w:onPay()
local beforeR2 = purchaseCount
lastQuote.cb({ ok = true, quote = { id = "q-r2", orderId = "o-r2", kind = "rental", quantity = 1, amount = 250, currency = "survivor",
    termsRevision = 3 } })
local paidR2 = purchaseCount == beforeR2 + 1 and lastQuote.paid == "q-r2" and purchaseReply ~= nil
if purchaseReply then purchaseReply({ ok = true, orderId = "o-r2" }) end
check(paidR2 and consent == nil and w.message == "IGUI_MVM_Slots_PaidDone", "沒勾自動續租：照常付款，付款後不送同意")

-- 勾了自動續租但付款逾時：意圖跟著訂單，查回同一筆 paid 才補送同意；查回未付款就不送
local function rentTimedOut(orderId)
    w:onRent()
    w.sheet.qty, w.sheet.auto = 1, true
    w:onPay()
    lastQuote.cb({ ok = true, quote = { id = "q-" .. orderId, orderId = orderId, kind = "rental", quantity = 1, amount = 250,
        currency = "survivor", termsRevision = 3 } })
    purchaseReply({ ok = false, error = "timeout", unknown = true })
end
rentTimedOut("o-r3")
local heldIntent = consent == nil and w.order and w.order.auto ~= nil
w:onCheckOrder()
orderReply({ ok = true, known = true, order = { orderId = "o-r3", status = "paid" }, snapshot = { entitlement = { revision = 11 } } })
check(heldIntent and consent and consent.enabled == true and consent.rental == "o-r3" and consent.revision == 11
    and consent.terms == 3 and w.order == nil and w.busy == "autoRenew",
    "付款逾時後查回同筆 paid：用查詢回覆的權益版本與報價的條款版本替新租約送同意")
consent.cb({ ok = true })
check(w.busy == nil and w.message == "IGUI_MVM_Slots_PaidDone", "補送同意成功：狀態列說付款完成")
consent = nil
rentTimedOut("o-r4")
w:onCheckOrder()
orderReply({ ok = true, known = true, order = { orderId = "o-r4", status = "unsubmitted", paid = false, final = true } })
check(consent == nil and w.order == nil and w.message == "IGUI_MVM_Slots_NoOrder",
    "付款逾時後查回未付款：解除付款鎖、不送自動續租同意")
rentTimedOut("old-rental")
w:onCheckOrder()
resetBillingIdentity()
orderReply({ ok = true, known = true, order = { orderId = "old-rental", status = "paid" },
    snapshot = { entitlement = { revision = 12 } } })
check(consent == nil and not w.order and not w.busy and not w.message,
    "身分停用：原帳勾自動續租、付款逾時、查單中撤權；舊單 paid 晚到，送出同意 0 次")

-- 自動續租開關：關閉直接送；開啟先到確認頁，同意才送
local box = { internal = "r1", setChecked = function() end }
w.env = { ok = true, plan = { autoRenewAllowed = false, revision = 2 }, entitlement = { revision = 1, rentals = {
    { id = "r1", quantity = 2, autoRenewState = "paused_terms", autoRenew = true } } } }
w:onAutoRenew(false, box)
check(consent and consent.enabled == false and consent.rental == "r1" and w.sheet == nil,
    "不准新開自動續租時，暫停中的原授權仍可逐張取消（不經確認頁）")
consent.cb({ ok = true })
consent = nil
w.env = { ok = true, plan = PLAN, entitlement = { revision = 1, rentals = { { id = "r1", quantity = 2, autoRenewState = "off" } } } }
w:onAutoRenew(true, box)
check(consent == nil and w.sheet and w.sheet.kind == "auto" and w.sheet.rental == "r1",
    "開啟自動續租先到確認頁，不直接送出")
w:onPay()
check(consent and consent.enabled == true and consent.rental == "r1" and consent.terms == 3, "同意後才送出該張租約的自動續租")
consent.cb({ ok = true })
check(w.sheet == nil and w.message == nil, "同意成功回總覽，狀態以開關顯示（不另留訊息）")
do
    local oldConsent, newView = consent, w.env
    consent = nil
    w:onAutoRenew(true, box)
    w:onPay()
    local delayed = consent
    resetBillingIdentity()
    w.env = newView
    w:onAutoRenew(true, box)
    delayed.cb({ ok = false, error = "terms_changed" })
    check(delayed ~= oldConsent and consent == delayed and w.sheet and w.sheet.kind == "auto" and not w.message,
        "身分停用：停用前已送出的同意回覆晚到，不覆蓋新確認頁，也不代為送出")
    w:onPay()
    check(consent ~= delayed and consent.rental == "r1" and consent.terms == 3 and consent.enabled,
        "恢復後本人再次確認才送續租同意，限 r1、條款版本 3")
    consent.cb({ ok = true })
end
local stateReply
ENT.requestState = function() return nil, "queue_full" end
w:requestState()
check(w.stateError ~= nil and w.requested, "初次狀態請求本機拒送，顯示錯誤且不每幀重送")
ENT.requestState = function(_, _, cb) stateReply = cb; return "state" end
w:requestState()
stateReply({ ok = false, unknown = true, error = "timeout" })
check(w.stateError ~= nil, "狀態查詢逾時明示錯誤，不永遠顯示載入")
w:requestState()
stateReply({ ok = true })
check(w.stateError == nil and w.dirty, "玩家明示重新整理成功，清除先前讀取錯誤")
MinidoracatUI, ISPanel, UIFont, getCore = savedUI, savedPanel, savedFont, savedCore
MVM.BillingWindow, MVM.BillingUI = savedWindow, savedBillingUI
end

MinidoracatEconomy = nil
E.init()
SB.ClaimsPerPlayer = 3
end)(); -- 分號：下一個情境也是 IIFE

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
out("情境 E2：付費名額設定檔、狀態檔與 adminPaidSlots（方案歸 VM，經 setPlan 送 Economy）")
local E, PS, X = MVM.Econ, MVM.PaidSlots, MVM.Export
local KEYS = {}
for k in pairs(E.DEFAULTS) do KEYS[#KEYS + 1] = k end
table.sort(KEYS)
local function copy(t) local c = {}; for k, v in pairs(t) do c[k] = v end; return c end
-- 假 Economy：只存一份方案；驗證只模擬兩條（租金 ≥1、幣別已註冊），判斷順序照契約（not_ready → 驗證 → 相同 → 版本）
local F = { rev = 0, calls = 0 }
local CAPS = { entitlements = true, rentals = true, setPlan = true, loginNameOnly = true }
MinidoracatEconomy = { CURRENCIES = { survivor = {}, cat = {} }, v1 = { API_MAJOR = 1, API_REVISION = 2, CAPABILITIES = CAPS,
    registerSource = function()
        return { registerProduct = function(p) F.product, F.plan = p, copy(p.defaults); return { ok = true } end,
            getEntitlement = function() return { ok = true, entitlement = { usable = 0 } } end,
            getPlan = function()
                local p = copy(F.plan)
                p.revision = F.rev
                return { ok = true, plan = p, lastChange = F.last }
            end,
            setPlan = function(_, values, opts)
                F.calls, F.opts = F.calls + 1, opts
                if F.notReady then return { ok = false, error = "not_ready" } end
                if F.weird then return { ok = false, error = F.weird } end
                if values.rentalPrice < 1 then return { ok = false, error = "invalid_plan", field = "rentalPrice" } end
                if values.permanentCurrency ~= "survivor" and values.permanentCurrency ~= "cat" then
                    return { ok = false, error = "invalid_plan", field = "permanentCurrency" }
                end
                local changed = {}
                for _, k in ipairs(KEYS) do if F.plan[k] ~= values[k] then changed[#changed + 1] = k end end
                if #changed == 0 then return { ok = true, updated = false, revision = F.rev } end
                if opts.expectedRevision ~= nil and opts.expectedRevision ~= F.rev then return { ok = false, error = "stale_revision" } end
                F.plan, F.rev = copy(values), F.rev + 1
                F.last = { actor = opts.actor, origin = opts.origin, at = nowMs, reason = opts.reason, revision = F.rev }
                local res = { ok = true, updated = true, revision = F.rev, changed = changed }
                for k, v in pairs(F.effect or {}) do res[k] = v end -- 新 Economy 才回的自動續租計數
                return res
            end,
            -- 試算：不改方案與版本；驗證同 setPlan，回目前 revision 與計數
            previewPlan = function(_, values)
                F.previews = (F.previews or 0) + 1
                if values.rentalPrice < 1 then return { ok = false, error = "invalid_plan", field = "rentalPrice" } end
                local e = F.effect or {} -- 照給的回（不補 0）：缺項情境要真的缺
                return { ok = true, updated = true, revision = F.rev, changed = {}, pausedConsents = e.pausedConsents,
                    pausedAccounts = e.pausedAccounts, resumedConsents = e.resumedConsents }
            end,
            -- 照 Economy 驗 problem：nil 或 { key, field?, ref? }，key／field 是翻譯鍵格式、ref ≤64；字串一律拒收
            setPlanSource = function(_, src)
                local p = src.problem
                local function tkey(v) return type(v) == "string" and #v >= 1 and #v <= 96 and v:match("^[%w_]+$") ~= nil end
                if p ~= nil and (type(p) ~= "table" or not tkey(p.key) or (p.field ~= nil and not tkey(p.field))
                    or (p.ref ~= nil and (type(p.ref) ~= "string" or #p.ref > 64))) then
                    F.sourceRejected = true
                    return { ok = false, error = "invalid_args", field = "problem" }
                end
                F.source = src
                return { ok = true }
            end }
    end } }
boot()
for k in pairs(files) do files[k] = nil end
serverMode = true
E.init()
PS.start()
local CFG = X.folder() .. "paid-slots.json"
local STATUS = X.folder() .. "paid-slots.status.json"
local C = PS.of[MVM.ECON_PRODUCT] -- 綁定名額這份檔的輪詢狀態（保全名額另一份，G6 測）
local function text(path) return files[path] and table.concat(files[path]) or nil end
local function put(s) files[CFG] = { s .. "\n" } end
local function poll() nowMs = nowMs + PS.POLL_MS; fire("OnTickEvenPaused") end
check(E.status == "READY" and text(STATUS) == nil and text(CFG) == nil, "Economy READY：開機不寫 economy_unavailable")
local onTick = false
for _, fn in ipairs(handlers.OnTick or {}) do if fn == PS.tick then onTick = true end end
check(not onTick, "輪詢掛 OnTickEvenPaused（PauseEmpty 空服暫停時照常讀檔），不掛 OnTick")

poll()
local created = PS.parse(text(CFG):sub(1, -2))
local same = created ~= nil
for _, k in ipairs(KEYS) do if created == nil or created[k] ~= E.DEFAULTS[k] then same = false end end
check(same and F.calls == 0 and C.status.state == "ok" and C.status.source == "created" and C.status.revision == 0,
    "設定檔不存在：用目前生效的方案（預設、兩種販售關閉）建一份，不呼叫 setPlan")
check(text(STATUS):find('"state": "ok"', 1, true) and text(STATUS):find('"source": "created"', 1, true)
    and text(STATUS):find('"error": null', 1, true) and text(STATUS):find('"field": null', 1, true)
    and text(STATUS):find('"at": "', 1, true) and text(STATUS):find('"economy": "READY"', 1, true),
    "狀態檔：state／source／revision／error／field／at／economy，空欄位明確寫 null")
check(PS.parse(text(X.folder() .. "guard-slots.json"):sub(1, -2)) ~= nil and PS.of[MVM.GUARD_PRODUCT].status.source == "created"
    and text(X.folder() .. "guard-slots.status.json"):find('"source": "created"', 1, true),
    "保全名額另一份設定檔 guard-slots.json 與狀態檔：第一次輪詢一起建")
poll()
check(F.calls == 0, "自己建的檔不當成新內容重送")

local BASE = '{"buy": {"enabled": false, "price": 1000, "currency": "survivor", "limit": 10}, "rent": {"enabled": true, '
    .. '"price": %s, "currency": "survivor", "limit": 5, "days": 7, "graceHours": 24, "reminderHours": 24, "autoRenew": true}%s}'
local function cfg(price, tail) return BASE:format(price, tail or "") end
put(cfg("300", ', "reason": "spring \\"sale\\" \\u0041\\u590f"'))
nowMs = nowMs + 1000; PS.tick()
check(F.calls == 0, "改檔後未滿 5 秒不讀")
poll()
check(F.plan.rentalPrice == 300 and F.plan.rentalEnabled == true and F.opts.origin == "file" and F.opts.actor == "file"
    and F.opts.reason == 'spring "sale" A' .. utf8.char(0x590F) and C.status.state == "ok" and C.status.source == "file"
    and C.status.revision == 1,
    "改檔：5 秒輪詢讀到 → setPlan(origin=file、actor=file、reason=檔內 reason，含跳脫字元與 Python 預設的非 ASCII \\u 跳脫）")
check(F.source.file == MVM.Files.display(CFG) and F.source.problem == nil and not F.sourceRejected, "setPlanSource：設定檔路徑、沒有錯誤")
local function isProblem(p, key, field, ref)
    return type(p) == "table" and p.key == key and p.field == field and p.ref == ref
end
local PLAN_OF = {}
for _, f in ipairs(MVM.PAID_FIELDS) do PLAN_OF[f.file] = f.key end
poll()
check(F.calls == 1, "內容沒變：不重送")

local function bad(s, err, field, label)
    put(s)
    local n = F.calls
    poll()
    check(F.calls == n and C.status.state == "error" and C.status.error == err and C.status.field == field
        and isProblem(F.source.problem, "IGUI_MVM_Paid_FileErr_" .. err,
            PLAN_OF[field or ""] and ("IGUI_MVM_Paid_Name_" .. PLAN_OF[field]) or nil, field)
        and not F.sourceRejected and F.plan.rentalPrice == 300, label)
end
bad('{"buy": ', "invalid_json", nil, "壞 JSON：invalid_json，不送 Economy，方案維持")
local st0 = C.status
poll()
check(C.status == st0, "同一份壞內容不每 5 秒重報")
bad((cfg("300"):gsub('"days": 7, ', "")), "missing_field", "rent.days", "缺鍵：missing_field rent.days")
bad((cfg("300"):gsub('"limit": 10', '"limit": 10, "discount": 5')), "unknown_field", "buy.discount", "多鍵：unknown_field buy.discount")
bad(cfg("300", ', "note": 1'), "unknown_field", "note", "頂層多鍵：unknown_field note")
bad(cfg('"300"'), "invalid_type", "rent.price", "型別錯（字串價格）：invalid_type rent.price")
bad(cfg("2.5"), "invalid_type", "rent.price", "型別錯（小數）：invalid_type rent.price")
bad(cfg("300", ', "reason": 5'), "invalid_type", "reason", "reason 不是字串：invalid_type reason")
bad(cfg("300", ', "note": null'), "unknown_field", "note", "頂層多鍵即使值是 null：unknown_field note")
bad((cfg("300"):gsub('"limit": 10', '"limit": 10, "discount": null')), "unknown_field", "buy.discount",
    "群組多鍵即使值是 null：unknown_field buy.discount")
bad(cfg("null"), "invalid_type", "rent.price", "已知欄位是 null：invalid_type rent.price")
bad(cfg("0250"), "invalid_json", nil, "數字多餘前導零（0250）：invalid_json")
bad(cfg("250."), "invalid_json", nil, "小數點後沒有數字（250.）：invalid_json")
bad(cfg("25e"), "invalid_json", nil, "指數沒有數字（25e）：invalid_json")
bad(cfg("-"), "invalid_json", nil, "只有負號：invalid_json")
bad(cfg("300x"), "invalid_json", nil, "數字後面黏著字元：invalid_json")
put(cfg("3.0e2", ', "reason": null'))
poll()
check(C.status.state == "ok" and F.opts.reason == nil and F.plan.rentalPrice == 300, "合法的 3.0e2 照收（型別檢查判整數）、reason: null 當作沒給")
put(cfg("0"))
poll()
check(C.status.error == "invalid_plan" and C.status.field == "rent.price"
    and isProblem(F.source.problem, "IGUI_MVM_Paid_FileErr_invalid_plan", "IGUI_MVM_Paid_Name_rentalPrice", "rent.price")
    and text(STATUS):find('"field": "rent.price"', 1, true) and F.plan.rentalPrice == 300,
    "Economy 回 invalid_plan：field 從 rentalPrice 轉回檔案鍵名 rent.price；problem 送翻譯鍵（句子與欄位名）與檔案鍵")
local mapOk, seenFile, nRows = true, {}, 0
for _, f in ipairs(MVM.PAID_FIELDS) do
    nRows = nRows + 1
    local group = f.file:match("^(%a+)%.%a+$")
    if E.DEFAULTS[f.key] == nil or seenFile[f.file] or (group ~= "buy" and group ~= "rent") then
        mapOk = false
    end
    seenFile[f.file] = true
end
check(mapOk and nRows == 12 and PLAN_OF["buy.enabled"] == "permanentEnabled" and PLAN_OF["rent.autoRenew"] == "autoRenewAllowed"
    and PLAN_OF["rent.graceHours"] == "graceHours",
    "共用欄位對照 MVM.PAID_FIELDS：12 欄、對到預設方案、檔案鍵不重複，server 的對照就是這一份")
check(isProblem(PS.problem("missing_field", "buy"), "IGUI_MVM_Paid_FileErr_missing_field", nil, "buy")
    and isProblem(PS.problem("invalid_type", "rent.autoRenew"), "IGUI_MVM_Paid_FileErr_invalid_type",
        "IGUI_MVM_Paid_Name_autoRenewAllowed", "rent.autoRenew")
    and isProblem(PS.problem("write_failed"), "IGUI_MVM_Paid_FileErr_write_failed", nil, nil) and PS.problem(nil) == nil,
    "problem：對不到方案欄位（群組名）時沒有 field、ref 仍是檔案鍵；沒有欄位的碼沒有 ref；沒有錯誤＝nil")
local missingKeys = {}
local wantKeys = { "IGUI_MVM_SourceName", "IGUI_MVM_Paid_FileErr_other" }
for _, c in ipairs({ "invalid_json", "unreadable", "write_failed", "missing_field", "invalid_type", "unknown_field", "invalid_plan" }) do
    wantKeys[#wantKeys + 1] = "IGUI_MVM_Paid_FileErr_" .. c
end
for _, f in ipairs(MVM.PAID_FIELDS) do wantKeys[#wantKeys + 1] = "IGUI_MVM_Paid_Name_" .. f.key end
for _, lang in ipairs({ "CH", "CN", "EN", "JP" }) do
    local fh = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json")
    local json = fh and fh:read("*a") or ""
    if fh then fh:close() end
    for _, k in ipairs(wantKeys) do
        if not json:find('"' .. k .. '"', 1, true) then missingKeys[#missingKeys + 1] = lang .. ":" .. k end
    end
end
check(#missingKeys == 0, "server 送出的翻譯鍵（來源名稱、設定檔錯誤句、欄位名）四語都有（缺：" .. table.concat(missingKeys, ",") .. "）")
F.weird = "unknown_product"
local serverLog, realServerLog = {}, MVM.log
MVM.log = function(msg) serverLog[#serverLog + 1] = tostring(msg) end
put(cfg("290"))
poll()
MVM.log = realServerLog
F.weird = nil
local codeInLog = false
for _, l in ipairs(serverLog) do if l:find("unknown_product", 1, true) then codeInLog = true end end
check(C.status.error == "unknown_product" and isProblem(F.source.problem, "IGUI_MVM_Paid_FileErr_other", nil, nil)
    and text(STATUS):find('"error": "unknown_product"', 1, true) and codeInLog,
    "沒有專屬句子的錯誤碼：problem 只送不帶參數的 FileErr_other（沒有 field／ref）；原碼寫進伺服器 log，狀態檔照記原碼")
put(cfg("0"))
poll()
F.notReady = true
put(cfg("280"))
poll()
local n0 = F.calls
check(F.plan.rentalPrice == 300 and C.status.error == "invalid_plan", "not_ready：不寫狀態")
F.notReady = nil
poll()
check(F.calls == n0 + 1 and F.plan.rentalPrice == 280 and C.status.state == "ok" and F.source.problem == nil,
    "not_ready 不記為已處理：下輪重試成功、清掉錯誤")
GOS.flat.locked = CFG
local before, n3 = text(CFG), F.calls
poll()
check(C.status.state == "error" and C.status.error == "unreadable" and F.calls == n3 and text(CFG) == before
    and F.plan.rentalPrice == 280 and isProblem(F.source.problem, "IGUI_MVM_Paid_FileErr_unreadable", nil, nil),
    "設定檔存在但讀不到：unreadable，方案不動、不用目前方案覆寫")
local st1 = C.status
poll()
check(C.status == st1, "讀不到：同一狀態不重複報")
GOS.flat.locked = nil
poll()
check(C.status.state == "ok" and C.status.error == nil and F.calls == n3 + 1, "恢復可讀：重新處理同一份內容，清掉錯誤")
-- 設定檔沒有人可以確認：照存，計數寫進狀態檔與 log（Economy previewPlan 契約第 5 點）
F.effect = { pausedConsents = 2, pausedAccounts = 1, resumedConsents = 0 }
local cntLog, realCntLog = {}, MVM.log
MVM.log = function(msg) cntLog[#cntLog + 1] = tostring(msg) end
put(cfg("270"))
poll()
MVM.log = realCntLog
local cntLogged = false
for _, l in ipairs(cntLog) do
    if l:find("paid-slots.json applied revision=" .. F.rev .. " pausedConsents=2 pausedAccounts=1 resumedConsents=0", 1, true) then
        cntLogged = true
    end
end
check(F.plan.rentalPrice == 270 and C.status.pausedConsents == 2 and C.status.pausedAccounts == 1 and C.status.resumedConsents == 0
    and text(STATUS):find('"pausedConsents": 2', 1, true) and text(STATUS):find('"pausedAccounts": 1', 1, true)
    and text(STATUS):find('"resumedConsents": 0', 1, true) and cntLogged,
    "設定檔改方案：照存，這次暫停幾張自動續租、涉及幾個帳號、恢復幾張寫進狀態檔與伺服器 log")
F.effect = nil
put(cfg("280"))
poll()
check(F.plan.rentalPrice == 280 and C.status.state == "ok" and C.status.pausedConsents == nil
    and text(STATUS):find('"pausedConsents": null', 1, true), "舊 Economy 不回計數：狀態檔的計數寫 null")

-- adminPaidSlots
local AD, PL = player("admin", 1, 1, { admin = true }), player("pleb", 1, 1)
check(cmd(PL, "adminPaidSlots", { op = "GET" }).reason == "NOT_ADMIN", "非管理員 GET：NOT_ADMIN")
local g = cmd(AD, "adminPaidSlots", { op = "GET" })
local nk = 0
for _ in pairs(g.plan) do nk = nk + 1 end
check(g.ok and g.economy == "READY" and nk == 12 and g.plan.rentalPrice == 280 and g.revision == F.rev and #g.currencies == 2
    and g.file == MVM.Files.display(CFG) and g.status.state == "ok" and g.lastChange.origin == "file" and g.lastChange.actor == "file",
    "GET：12 欄方案、revision、幣別、設定檔路徑、狀態、最後修改")
local function vals(over) local v = copy(g.plan); for k, x in pairs(over or {}) do v[k] = x end; return v end
local n1 = F.calls
check(cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true }), expectedRevision = g.revision }).reason
    == "NEED_REASON" and cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true }),
    expectedRevision = g.revision, reason = "   " }).reason == "NEED_REASON" and F.calls == n1, "SET 缺原因或只有空白：NEED_REASON，不送")
check(cmd(PL, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true }), expectedRevision = g.revision,
    reason = "x" }).reason == "NOT_ADMIN" and F.calls == n1, "非管理員 SET：NOT_ADMIN")
local schemaOk = true
local extra = vals()
extra.discount = 5
local wrongType = vals({ rentalPrice = "300" })
local missing = vals()
missing.graceHours = nil
for _, args in ipairs({ { op = "SET", values = extra, expectedRevision = g.revision, reason = "x" },
    { op = "SET", values = wrongType, expectedRevision = g.revision, reason = "x" },
    { op = "SET", values = missing, expectedRevision = g.revision, reason = "x" },
    { op = "SET", values = vals({ rentalCurrency = "bad-id" }), expectedRevision = g.revision, reason = "x" },
    { op = "SET", values = vals(), expectedRevision = -1, reason = "x" },
    { op = "DELETE" }, { op = "GET", owner = "x" } }) do
    if cmd(AD, "adminPaidSlots", args).reason ~= "BAD_ARGS" then schemaOk = false end
end
check(schemaOk and F.calls == n1, "SCHEMA：多欄位、錯型別、缺欄位、壞幣別字串、負版本、未知 op、夾帶欄位一律 BAD_ARGS")
check(cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true }), expectedRevision = g.revision - 1,
    reason = "x" }).reason == "STALE_REVISION" and F.plan.permanentEnabled == false, "SET 版本過期：STALE_REVISION，不套用")
local inv = cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ rentalPrice = 0 }), expectedRevision = g.revision, reason = "x" })
check(inv.reason == "INVALID_PLAN" and inv.field == "rent.price", "SET 範圍錯：INVALID_PLAN，field 用檔案鍵名")
local l0 = #logLines
local s = cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true }), expectedRevision = g.revision,
    reason = "  open sales  " })
local back, backReason = PS.parse(text(CFG):sub(1, -2))
local audited = false
for i = l0 + 1, #logLines do
    if logLines[i]:find("ADMIN_PAID_SLOTS", 1, true) and logLines[i]:find("permanentEnabled open sales", 1, true)
        and logLines[i]:find("admin", 1, true) then audited = true end
end
check(s.ok and s.revision == g.revision + 1 and #s.changed == 1 and s.changed[1] == "permanentEnabled" and s.fileError == nil
    and F.last.origin == "admin" and F.last.actor == "admin" and F.last.reason == "open sales",
    "SET 成功：setPlan(origin=admin、actor=principal、去空白的 reason、expectedRevision)，回 revision 與 changed")
check(back and back.permanentEnabled == true and back.rentalPrice == 280 and backReason == "open sales"
    and C.status.source == "admin" and C.status.state == "ok" and audited, "SET 成功：寫回設定檔（含 reason）、狀態檔 source=admin、稽核 ADMIN_PAID_SLOTS")
local n2 = F.calls
poll()
check(F.calls == n2, "寫回的設定檔記為已處理：輪詢不重送")
-- PREVIEW：試算不改任何東西，回目前 revision 與計數；SET 帶這個 revision，回 setPlan 的計數
F.effect = { pausedConsents = 3, pausedAccounts = 2, resumedConsents = 1 }
local nP = F.calls
check(cmd(PL, "adminPaidSlots", { op = "PREVIEW", values = vals({ rentalPrice = 300 }) }).reason == "NOT_ADMIN"
    and cmd(AD, "adminPaidSlots", { op = "PREVIEW" }).reason == "BAD_ARGS", "PREVIEW：非管理員 NOT_ADMIN、沒帶方案 BAD_ARGS")
local pv = cmd(AD, "adminPaidSlots", { op = "PREVIEW", values = vals({ permanentEnabled = true, rentalPrice = 300 }) })
check(pv.ok and pv.preview == true and pv.revision == s.revision and pv.pausedConsents == 3 and pv.pausedAccounts == 2
    and pv.resumedConsents == 1 and F.calls == nP and F.plan.rentalPrice == 280 and F.rev == s.revision,
    "PREVIEW：經 Economy previewPlan 試算，回目前 revision 與暫停／帳號／恢復計數；不呼叫 setPlan，方案與版本不變")
local pvBad = cmd(AD, "adminPaidSlots", { op = "PREVIEW", values = vals({ rentalPrice = 0 }) })
check(pvBad.reason == "INVALID_PLAN" and pvBad.field == "rent.price", "PREVIEW 範圍錯：INVALID_PLAN，field 用檔案鍵名")
local realPreview = E.src.previewPlan
E.src.previewPlan = nil
local pvOld = cmd(AD, "adminPaidSlots", { op = "PREVIEW", values = vals() })
E.src.previewPlan = realPreview
check(pvOld.ok and pvOld.preview == false and pvOld.revision == nil, "舊 Economy 沒有 previewPlan：PREVIEW 回 preview=false，視窗照舊直接確認")
F.effect = { pausedConsents = -1, pausedAccounts = 1, resumedConsents = 0 }
local pvNeg = cmd(AD, "adminPaidSlots", { op = "PREVIEW", values = vals({ rentalPrice = 300 }) })
F.effect = { pausedConsents = 1, pausedAccounts = 1 }
local pvPart = cmd(AD, "adminPaidSlots", { op = "PREVIEW", values = vals({ rentalPrice = 300 }) })
F.effect = { pausedConsents = 1.5, pausedAccounts = 1, resumedConsents = 0 }
local pvDec = cmd(AD, "adminPaidSlots", { op = "PREVIEW", values = vals({ rentalPrice = 300 }) })
E.src.previewPlan = function() error("boom") end
local pvErr = cmd(AD, "adminPaidSlots", { op = "PREVIEW", values = vals({ rentalPrice = 300 }) })
E.src.previewPlan = realPreview
F.effect = { pausedConsents = 3, pausedAccounts = 2, resumedConsents = 1 }
check(pvNeg.ok == false and pvNeg.reason == "ECONOMY_UNAVAILABLE" and pvPart.ok == false and pvPart.reason == "ECONOMY_UNAVAILABLE"
    and pvDec.ok == false and pvDec.reason == "ECONOMY_UNAVAILABLE" and pvErr.ok == false and pvErr.reason == "ECONOMY_UNAVAILABLE",
    "PREVIEW 計數是負數、小數或缺項，或 previewPlan 丟錯：當成 Economy 出錯，不回「不會暫停」讓視窗開少了警告的確認框")
local l1 = #logLines
local s2 = cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true, rentalPrice = 300 }),
    expectedRevision = pv.revision, reason = "raise rent" })
local audited2 = false
for i = l1 + 1, #logLines do
    if logLines[i]:find("ADMIN_PAID_SLOTS", 1, true) and logLines[i]:find("paused=3/2", 1, true) then audited2 = true end
end
check(s2.ok and s2.pausedConsents == 3 and s2.pausedAccounts == 2 and s2.resumedConsents == 1 and C.status.source == "admin"
    and C.status.pausedConsents == 3 and text(STATUS):find('"pausedConsents": 3', 1, true) and audited2,
    "SET 帶試算的 revision：回 setPlan 的計數，狀態檔與稽核記下暫停張數")
files[CFG] = { PS.encode(vals({ permanentEnabled = true, rentalPrice = 310 }), "ext2") .. "\n" }
local pvExt = cmd(AD, "adminPaidSlots", { op = "PREVIEW", values = vals({ permanentEnabled = true, rentalPrice = 320 }) })
check(pvExt.ok and pvExt.revision == F.rev and pvExt.revision == s2.revision + 1 and F.plan.rentalPrice == 310,
    "PREVIEW 前先處理還沒輪詢到的外部修改：回的 revision 已含外部修改（視窗據此重新讀，不蓋掉別人的修改）")
F.effect = nil
-- 外部 5 秒內改檔、還沒輪詢到時管理員套用：先處理檔案，外部修改不被蓋掉
local extText = PS.encode(vals({ permanentEnabled = true, rentalPrice = 260 }), "external")
files[CFG] = { extText .. "\n" }
local stale = cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true, permanentPrice = 950 }),
    expectedRevision = s.revision, reason = "admin edit" })
check(stale.reason == "STALE_REVISION" and F.plan.rentalPrice == 260 and F.plan.permanentPrice == 1000
    and text(CFG) == extText .. "\n" and C.status.source == "file" and F.last.reason == "external",
    "外部剛改檔就 SET：先套用外部內容，管理員舊版本 STALE_REVISION，檔案沒被覆寫")
put('{"buy": ')
local ov = cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true, rentalPrice = 265 }),
    expectedRevision = F.rev, reason = "fix file" })
check(ov.ok and F.plan.rentalPrice == 265 and PS.parse(text(CFG):sub(1, -2)) ~= nil and C.status.source == "admin",
    "外部剛改成壞檔就 SET：壞檔照常記錯，管理員的方案套用並覆寫壞檔")
-- PrintWriter 吞 I/O 錯誤：寫入「成功」但檔案內容沒變，要讀回比對才知道
GOS.flat.drop = CFG
local fe = cmd(AD, "adminPaidSlots", { op = "SET", values = vals({ permanentEnabled = true, permanentPrice = 900 }),
    expectedRevision = F.rev, reason = "cheaper" })
poll()
check(fe.ok and fe.fileError == "write_failed" and F.plan.permanentPrice == 900 and C.status.state == "error"
    and C.status.error == "write_failed" and text(STATUS):find('"error": "write_failed"', 1, true),
    "寫回失敗：方案已生效、回 fileError、狀態檔顯示，舊檔不會在下次輪詢蓋回")
GOS.flat.drop = nil
local applied = F.calls
poll()
check(F.calls == applied and C.status.state == "ok" and PS.parse(text(CFG)).permanentPrice == 900,
    "寫回恢復：補檔但不重送 setPlan")

-- 舊版 Economy（沒有 setPlan）：UNSUPPORTED，開機寫一次 economy_unavailable，不建也不讀設定檔
CAPS.setPlan = nil
for k in pairs(files) do files[k] = nil end
E.init()
PS.start()
poll()
check(E.status == "UNSUPPORTED" and text(CFG) == nil and text(STATUS):find('"state": "economy_unavailable"', 1, true)
    and text(STATUS):find('"economy": "UNSUPPORTED"', 1, true), "舊版 Economy：UNSUPPORTED，狀態檔 economy_unavailable，不建設定檔")
local ug = cmd(AD, "adminPaidSlots", { op = "GET" })
check(ug.ok and ug.economy == "UNSUPPORTED" and ug.plan == nil and cmd(AD, "adminPaidSlots", { op = "SET", values = vals(),
    expectedRevision = 0, reason = "x" }).reason == "ECONOMY_UNAVAILABLE", "Economy 不可用：GET 只回狀態、SET 回 ECONOMY_UNAVAILABLE")
MinidoracatEconomy = nil
E.init()
end)();

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
-- from 起有一行同時含全部字串
local function logged(from, ...)
    local want = { ... }
    for i = from, #logLines do
        local all = true
        for _, w in ipairs(want) do if not logLines[i]:find(w, 1, true) then all = false end end
        if all then return true end
    end
    return false
end
local function mark() return #logLines + 1 end
local WK = "MinidoracatVehicleManager"
local function carry(v, w) rawset(v.parts.Engine.md, WK, w); return v end

out("情境 T1：MVCK 匯入帶入陣營共享（旗標在匯入時記下，陣營在轉正當下才查）")
boot()
local ADT = player("adminT", 1, 1, { admin = true })
local function legacyCar(id, sqlId)
    local v = vehicle(id, sqlId, 7000 + id, "Base.CarNormal", 1, 1)
    v:getModData().SQLID = 1700000000000 + sqlId
    return v
end
local function importWith(mvck, entries)
    gmd.MVCKByVehicleSQLID = gmd.MVCKByVehicleSQLID or {}
    for sqlId, owner in pairs(entries) do
        gmd.MVCKByVehicleSQLID[1700000000000 + sqlId] = { OwnerPlayerID = owner, CarModel = "Base.CarNormal", ClaimDateTime = 1700000000 }
    end
    SandboxVars.MVCK = mvck
    local ack = cmd(ADT, "adminMigration", { op = "IMPORT" })
    SandboxVars.MVCK = nil
    return ack
end
local function recOf(v) local verdict, r = O.lookup(v); return verdict == "AUTHORIZED" and r or nil end
newFaction("Wolves", "fo1", { "fm1" })
newFaction("Bears", "bo", { "fo2", "fo3", "fo5" })
local FM = player("fm1", 1, 1)
local c1, c2 = legacyCar(1, 101), legacyCar(2, 102)
local l0 = mark()
local im = importWith({ AllowFaction = true }, { [101] = "fo1", [102] = "nf1", [104] = "fo4" })
local r1, r2 = recOf(c1), recOf(c2)
check(im.ok and im.rebound == 2 and im.pending == 1 and r1 and r2, "AllowFaction=true 匯入：已載入的兩台當場轉正、一筆待轉")
check(r1.factionShare and r1.factionState == "GRANTED" and r1.factionActionBits == MVM.SHAREABLE_MASK
    and O.canUse(FM, c1, "DRIVE") and O.canUse(FM, c1, "TOW") and not O.canUse(FM, c1, "MANAGE")
    and logged(l0, "ACL_CHANGE", r1.oid, "MVCK_IMPORT"), "車主有陣營：開陣營共享，成員拿到管理以外的全部權限，稽核 MVCK_IMPORT")
check(not r2.factionShare and not logged(l0, r2.oid, "MVCK_IMPORT"), "車主沒有陣營：不開陣營共享，也不寫陣營稽核")
local c3 = legacyCar(3, 103)
importWith({ AllowFaction = false }, { [103] = "fo2" })
local r3 = recOf(c3)
check(r3 and not r3.factionShare, "MVCK 沙盒 AllowFaction=false：車主有陣營也不開")
local c5 = legacyCar(5, 105)
importWith(nil, { [105] = "fo3" })
local r5 = recOf(c5)
check(r5 and r5.factionShare and r5.factionActionBits == MVM.SHAREABLE_MASK, "讀不到 MVCK 沙盒（MVCK 不在）：照 MVCK 預設開")
newFaction("Deer", "fo4", {})
SandboxVars.MVCK = { AllowFaction = false }
local r4 = recOf(legacyCar(4, 104))
SandboxVars.MVCK = nil
check(r4 and r4.ownerUser == "fo4" and r4.factionShare and r4.factionName == "Deer",
    "匯入時沒陣營、轉正前才加入：旗標用匯入當時的，陣營看轉正當下")
SB.AllowFactionShare = false
local c6 = legacyCar(6, 106)
importWith({ AllowFaction = true }, { [106] = "fo5" })
SB.AllowFactionShare = true
local r6 = recOf(c6)
check(r6 and not r6.factionShare, "VM 沙盒關閉陣營共享：不開")
do
    local id = 1700000000107
    local car = legacyCar(7, 107)
    O.mapSet("pendingRebindByLegacyKey", id, { legacyVehicleId=id, ownerUser="fo2", vehicleScript="Base.CarNormal",
        factionShare=true, importedAtMs=nowMs, claimedAtMs=nowMs })
    O.mapSet("identityBindings", "bo", { reserved = true })
    local stranger, leader = player("outsider"), player("bo")
    local restored = recOf(car)
    check(restored and restored.factionShare and restored.factionName == "Bears" and not O.state().pendingRebindByLegacyKey[id]
        and not O.canUse(stranger, car, "DRIVE") and not O.canUse(leader, car, "DRIVE") and O.canUse(player("fo2"), car, "DRIVE"),
        "MVCK 保留名領袖：舊車照常受保護，車主能用，外人和停用領袖不能用")
    O.state().identityBindings.bo.reserved = false
    check(O.canUse(leader, car, "DRIVE") and not O.canUse(leader, car, "MANAGE"), "解除保留只恢復原陣營權限")
    O.mapSet("identityBindings", "held", { reserved = true })
    local result = importWith(nil, { [108] = "held" })
    local held = legacyCar(8, 108)
    local heldRec = recOf(held)
    check(result.imported == 1 and heldRec and heldRec.ownerUser == "held" and O.nameBlocked("held")
        and not O.canUse(stranger, held, "DRIVE") and not O.canUse(player("held"), held, "DRIVE"),
        "MVCK 停用車主也會匯入，原 MOD 不在時仍保有車籍，沒有自動解除保留")
end

out("情境 T2：拖車裝走（移出世界）與依見證接回")
boot()
local OW, ST = player("tow1", 1, 1), player("tstr", 1, 1)
cmd(OW, "fleetSubscribe", {}, false)
local car = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local r = rec(claim(OW, car).oid)
l0 = mark()
local free, look = vehicle(2, 102, 5002, "Base.CarNormal", 1, 1), vehicle(3, 101, 9999, "Base.CarNormal", 1, 1)
free:permanentlyRemove(); look:permanentlyRemove()
check(free.removed and look.removed and r.removedAtMs == nil and not logged(l0, "REMOVED_FROM_WORLD"),
    "未綁定的車、同 sqlId 但 keyId 不同的車被移除：照原版移除，紀錄不動")
check(cmd(OW, "reportLost", { expectedOid = r.oid }).ok and r.recordState == "PENDING_RELEASE", "車主先回報遺失（待釋放）")
car.x, car.y = 7, 8
car:permanentlyRemove()
local drow = lastOf(OW, "fleetDelta").upserts[1]
check(car.removed and r.removedAtMs == nowMs and r.removedSqlId == 101 and r.lastKnownX == 7 and r.recordState == "PENDING_RELEASE"
    and logged(l0, "REMOVED_FROM_WORLD", r.oid), "受保護的車被移除：記下移出時間、原 sqlId、最後位置並稽核，狀態不變")
check(drow.oid == r.oid and drow.removedAtMs == r.removedAtMs and O.quotaUsed("tow1") == 1, "車主收到帶 removedAtMs 的列；照常計入名額")
local l1 = mark()
O.lookup(vehicle(4, 104, 5001, "Base.CarNormal", 1, 1)) -- 卸車剛生出的車，零件見證還沒還原
check(not logged(l1, "KEYID_COLLISION_SUSPECT"), "移出時一併取消 keyId 索引：同 keyId 的新車不當成撞號")
check(O.lookup(vehicle(5, 101, 7777, "Base.CarNormal", 1, 1)) == "UNCLAIMED" and r.recordState == "PENDING_RELEASE",
    "移出時取消 sqlId 索引：同號的別台車不會讓紀錄 ORPHANED")
local car2 = vehicle(6, 201, 6001, "Base.CarNormal", 1, 1)
local rIn = rec(claim(OW, car2).oid)
local clone = carry(vehicle(7, 202, 6001, "Base.CarNormal", 1, 1), { oid = rIn.oid, epoch = rIn.epoch })
l1 = mark()
check(O.lookup(clone) == "UNCLAIMED_WITNESS_STRIPPED" and witness(clone) == nil and logged(l1, "ORPHAN_WITNESS_STRIPPED", "RECORD_IN_WORLD")
    and rIn.sqlIdHint == 201 and rIn.removedAtMs == nil and O.lookup(car2) == "AUTHORIZED",
    "見證被複製到同型同 keyId 的別台車、原車仍在世界上：剝除，紀錄不動")
local W = { oid = r.oid, epoch = r.epoch }
for _, b in ipairs({ { carry(vehicle(8, 301, 5001, "Base.Van", 1, 1), W), "SCRIPT_MISMATCH", "車型不同" },
    { carry(vehicle(9, 302, 5999, "Base.CarNormal", 1, 1), W), "KEYID_MISMATCH", "keyId 不同" },
    { carry(vehicle(10, 303, 5001, "Base.CarNormal", 1, 1), { oid = r.oid, epoch = "uuid-old-epoch" }), "EPOCH_MISMATCH", "epoch 不同" } }) do
    l1 = mark()
    check(O.lookup(b[1]) == "UNCLAIMED_WITNESS_STRIPPED" and witness(b[1]) == nil and logged(l1, "ORPHAN_WITNESS_STRIPPED", b[2])
        and r.removedAtMs ~= nil and r.sqlIdHint == 101, b[3] .. "：見證剝除，紀錄仍是移出中")
end
local disk, g2 = GOS.snapshot(), deepcopy(gmd)
boot(disk, true); gmd = g2
OW, ST = player("tow1", 1, 1), player("tstr", 1, 1)
cmd(OW, "fleetSubscribe", {}, false)
r = rec(r.oid)
check(O.ready() and r.removedAtMs ~= nil and O.lookup(vehicle(1, 101, 8888, "Base.CarNormal", 1, 1)) == "UNCLAIMED"
    and r.recordState == "PENDING_RELEASE", "重啟後舊號回收給別台車：移出中的紀錄不索引，不會 ORPHANED")
local back = vehicle(11, 555, 5001, "Base.CarNormal", 4, 4)
l1 = mark()
fire("OnSpawnVehicleEnd", back)
local early = r.removedAtMs ~= nil
carry(back, { oid = r.oid, epoch = r.epoch }) -- 拖車 MOD 生車之後才還原零件 modData
back.z, back.floor = 2.67, 1 -- 卸下的車剛收到物理封包：getZ() 是公尺
fire("OnTick")
check(early and r.removedAtMs == nil and r.sqlIdHint == 555 and r.lastKnownZ == 1
    and logged(l1, "REATTACHED", r.oid, "sqlId 101->555", "\t4,4,1\t"),
    "卸下的車（新 sqlId）在生車後下一個 tick 依見證接回；位置的樓層看 movingSq（getZ() 2.67 記 1、稽核 4,4,1）")
check(r.recordState == "ACTIVE" and O.canUse(OW, back, "DRIVE") and not O.canUse(ST, back, "DRIVE"),
    "接回時取消待釋放；車主可用、他人仍被拒")
drow = lastOf(OW, "fleetDelta").upserts[1]
check(drow.oid == r.oid and drow.removedAtMs == nil, "車主收到接回後的列（沒有 removedAtMs）")
local YO = player("yown", 1, 1)
local car3 = vehicle(12, 401, 9401, "Base.CarNormal", 1, 1)
local r3t = rec(claim(OW, car3).oid)
local rY = rec(claim(YO, vehicle(13, 402, 9402, "Base.CarNormal", 1, 1)).oid)
car3:permanentlyRemove()
world[13].removed = true -- Y 的車被引擎直接刪掉（不經 Lua），之後 402 回收
local vLand, got = O.lookup(carry(vehicle(14, 402, 9401, "Base.CarNormal", 1, 1), { oid = r3t.oid, epoch = r3t.epoch }))
check(rY.recordState == "ORPHANED" and vLand == "AUTHORIZED" and got == r3t and r3t.sqlIdHint == 402 and r3t.removedAtMs == nil,
    "卸下的車拿到回收號：舊紀錄照常 ORPHANED，車上見證的移出紀錄照樣接回")
l1 = mark()
intent(OW, "ISRemoveBurntVehicle", back)
ISRemoveBurntVehicle.complete(A("ISRemoveBurntVehicle", { character = OW, vehicle = back }))
check(back.removed and r.recordState == "DESTROYED" and not logged(l1, "REATTACHED") and not O.hasOutOfWorld(),
    "燒毀車拆解移除：照樣 DESTROYED，不會被當成拖車接回")
local rdisk, rg = GOS.snapshot(), deepcopy(gmd)
rdisk.ledgerRevision = rdisk.ledgerRevision - 3
boot(rdisk, true); gmd = rg
local car2b = vehicle(6, 201, 6001, "Base.CarNormal", 1, 1)
G.watchdog()
car2b:permanentlyRemove()
check(O.R.status == "RECOVERY_REQUIRED" and car2b.removed and rec(rIn.oid).removedAtMs == nil, "帳本 RECOVERY_REQUIRED：照原版移除、不改紀錄")
boot()
local origHook = O.onPermanentlyRemove
O.onPermanentlyRemove = function() error("boom") end
local ev = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local okCall = pcall(function() ev:permanentlyRemove() end)
local nHook = 0
O.onPermanentlyRemove = function() nHook = nHook + 1 end
BaseVehicle, __classmetatables = { class = "BaseVehicleClass" }, { BaseVehicleClass = { __index = VEHICLE_METHODS } }
O.installRemoveHook()
BaseVehicle, __classmetatables = nil, nil
vehicle(2, 102, 5002, "Base.CarNormal", 1, 1):permanentlyRemove()
O.onPermanentlyRemove = origHook
check(okCall and ev.removed, "移除 hook 出錯：原函式照常執行")
check(nHook == 1, "Lua 重載後再裝一次 hook：不疊包")

out("情境 T3：Autotsar 拖吊（ATAISLoadVehicle／ATAISLaunchVehicle）")
vclass("ATAISLoadVehicle", { "complete" })
vclass("ATAISLaunchVehicle", { "complete" })
G.install("T3")
boot()
local AO, AS, AM = player("aow", 1, 1), player("astr", 1, 1), player("amem", 1, 1)
local acar, atr = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1), vehicle(2, 102, 5002, "Base.TrailerWrecker", 1, 1)
local stTr, loose = vehicle(3, 103, 5003, "Base.TrailerWrecker", 1, 1), vehicle(4, 104, 5004, "Base.CarNormal", 1, 1)
local rc, rt = rec(claim(AO, acar).oid), rec(claim(AO, atr).oid)
local function loadA(p, trailer, v) return A("ATAISLoadVehicle", { character = p, trailer = trailer, vehicle = v }) end
-- 卸車格（a.square）：Autotsar 卸車 adapter 受保護時要在拖車附近
function GOS.square(x, y) return { getX = function() return x end, getY = function() return y end, getZ = function() return 0 end } end
local function launchA(p, trailer) return A("ATAISLaunchVehicle", { character = p, trailer = trailer, square = GOS.square(2, 1) }) end
check(stage(loadA(AS, stTr, loose), "complete") == true and calls("ATAISLoadVehicle.complete") == 1, "車與拖車都沒綁定：照原版，不要求 intent")
check(stage(loadA(AS, stTr, acar), "complete") == false and lastEnforcement(AS).reason == "NOT_AUTHORIZED",
    "陌生人把受保護的車裝上自己的拖車 → 拒")
check(stage(loadA(AS, atr, loose), "complete") == false and calls("ATAISLoadVehicle.complete") == 1, "陌生人用別人受保護的拖車裝車 → 拒")
check(stage(launchA(AS, atr), "complete") == false and calls("ATAISLaunchVehicle.complete") == 0, "陌生人從受保護的拖車卸車 → 拒")
intent(AO, "ATAISLoadVehicle", acar)
l0 = mark()
local la = loadA(AO, atr, acar)
check(stage(la, "complete") == false and la._mvmReason == "ACTOR_MISMATCH" and logged(l0, "ACTOR_MISMATCH"),
    "車主只替被裝的車送 intent、沒替拖車送 → ACTOR_MISMATCH")
intent(AO, "ATAISLoadVehicle", acar); intent(AO, "ATAISLoadVehicle", atr)
la = loadA(AO, atr, acar)
check(stage(la, "complete") == true and la._mvmReason ~= "TARGET_MISMATCH" and calls("ATAISLoadVehicle.complete") == 2,
    "車與拖車都有 intent：車主裝自己的車（主目標是被裝的車，不會 TARGET_MISMATCH）")
check(stage(loadA(AO, atr, acar), "complete") == false, "intent 已消費：同一動作再來一次（冒充）被拒")
intent(AO, "ATAISLoadVehicle", atr)
check(stage(loadA(AO, atr, loose), "complete") == true, "車主把未綁定的車裝上自己的拖車：只要拖車的 intent")
cmd(AO, "addMember", { expectedOid = rc.oid, username = "amem", actionBits = MVM.ACTIONS.TOW })
cmd(AO, "addMember", { expectedOid = rt.oid, username = "amem", actionBits = MVM.ACTIONS.DRIVE })
claim(AM, stTr) -- 綁定的車只能裝上已綁定的拖車（CARRIER_UNBOUND）：成員先綁定自己的拖車
intent(AM, "ATAISLoadVehicle", acar); intent(AM, "ATAISLoadVehicle", stTr)
check(stage(loadA(AM, stTr, acar), "complete") == true, "有 TOW 的成員：可把車裝上自己已綁定的拖車")
intent(AM, "ATAISLaunchVehicle", atr)
check(stage(launchA(AM, atr), "complete") == false, "拖車成員沒有 TOW：不能卸車")
intent(AO, "ATAISLaunchVehicle", atr)
check(stage(launchA(AO, atr), "complete") == true and calls("ATAISLaunchVehicle.complete") == 1, "車主有 intent：卸車")

out("情境 T4：MSW 相容車身鍵（SDVCOwner／SDVCAllowedEnter）")
boot()
local CT = MVM.ClaimTags
activeMods.rSemiTruck = true
local CO = player("cow", 1, 1)
for _, n in ipairs({ "cbob", "ccar", "cdan", "p,q", "cfm" }) do player(n, 1, 1) end
local function md(v, k) return v.bodyMd and rawget(v.bodyMd, k) end
local tcar = vehicle(1, 101, 5001, "Base.CarNormal", 1, 1)
local b0 = tx.body or 0
local rT = rec(claim(CO, tcar).oid)
check(md(tcar, "SDVCOwner") == "cow" and md(tcar, "SDVCAllowedEnter") == nil and md(tcar, CT.MARK) == true and tx.body == b0 + 1,
    "綁定：寫車主與標記鍵並 transmitModData")
cmd(CO, "addMember", { expectedOid = rT.oid, username = "ccar", actionBits = MVM.ACTIONS.TOW + MVM.ACTIONS.DRIVE })
cmd(CO, "addMember", { expectedOid = rT.oid, username = "cbob", actionBits = MVM.ACTIONS.TOW })
cmd(CO, "addMember", { expectedOid = rT.oid, username = "cdan", actionBits = MVM.ACTIONS.DRIVE })
cmd(CO, "addMember", { expectedOid = rT.oid, username = "p,q", actionBits = MVM.ACTIONS.TOW })
check(md(tcar, "SDVCAllowedEnter") == "cbob,ccar", "分享變更當下同步：只列有 TOW 的成員、依帳號排序，含逗號的名字不寫")
newFaction("Crows", "cow", { "cfm" })
cmd(CO, "setFactionShare", { expectedOid = rT.oid, expectedEpoch = rT.epoch, enabled = true, actionBits = MVM.ACTIONS.TOW })
check(md(tcar, "SDVCAllowedEnter") == "cbob,ccar,cfm", "陣營共享有 TOW：陣營成員也列入")
local b1 = tx.body
O.observeVehicle(tcar)
check(tx.body == b1, "內容相同：觀測時不重寫")
rawset(tcar.bodyMd, "SDVCOwner", "cdan"); rawset(tcar.bodyMd, "SDVCAllowedEnter", "cdan")
O.observeVehicle(tcar)
check(md(tcar, "SDVCOwner") == "cow" and md(tcar, "SDVCAllowedEnter") == "cbob,ccar,cfm" and tx.body == b1 + 1, "玩家端竄改：下次觀測修回")
O.setState(rT, "QUARANTINED", "TEST")
check(md(tcar, "SDVCOwner") == CT.LOCKED .. rT.oid and md(tcar, "SDVCAllowedEnter") == nil, "QUARANTINED：車主寫成鎖定值、名單清空")
O.setState(rT, "ACTIVE", "TEST")
check(md(tcar, "SDVCOwner") == "cow" and md(tcar, "SDVCAllowedEnter") == "cbob,ccar,cfm", "離開 QUARANTINED：恢復")
local unsafe = true
for _, n in ipairs({ "", "false", "a,b", "a@b", "a;b", " a", "a ", CT.LOCKED .. rT.oid }) do if CT.safe(n) then unsafe = false end end
check(unsafe and CT.safe("alice") and CT.safe("Mr Smith"), "名字檢查：空字串、false、逗號、@、;、頭尾空白都不收")
local odd = vehicle(2, 102, 5002, "Base.CarNormal", 1, 1)
local rOdd = O.createRecord("cbob,cow", odd, odd.parts.Engine) -- MVCK 匯入的車主名沒經過帳號規則
check(md(odd, "SDVCOwner") == CT.LOCKED .. rOdd.oid and md(odd, "SDVCAllowedEnter") == nil, "車主名不能寫進 MSW：整台寫成鎖定值")
tcar.bodyMd.owner, tcar.bodyMd.WG_Claim_Owner = "x", "y"
check(cmd(CO, "unclaim", { vehicleId = 1, expectedOid = rT.oid, expectedEpoch = rT.epoch }).ok and md(tcar, "SDVCOwner") == nil
    and md(tcar, "SDVCAllowedEnter") == nil and md(tcar, CT.MARK) == nil and md(tcar, "owner") == "x" and md(tcar, "WG_Claim_Owner") == "y",
    "解除綁定：只清本 MOD 寫的鍵，別的 MOD 的鍵不動")
local foreign = vehicle(3, 103, 5003, "Base.CarNormal", 1, 1)
foreign:getModData().SDVCOwner = "someone"
O.observeVehicle(foreign)
check(md(foreign, "SDVCOwner") == "someone", "沒有本 MOD 標記的 SDVCOwner（別的 MOD 寫的）不動")
local stray = carry(vehicle(4, 104, 5004, "Base.CarNormal", 1, 1), { oid = "uuid-gone", epoch = "e" })
stray:getModData().SDVCOwner, stray:getModData()[CT.MARK] = "cow", true
O.observeVehicle(stray)
check(witness(stray) == nil and md(stray, "SDVCOwner") == nil and md(stray, CT.MARK) == nil, "孤兒見證被剝除時，本 MOD 的鍵一起清")
local mcar = vehicle(5, 105, 5005, "Base.CarNormal", 1, 1)
local rM = rec(claim(CO, mcar).oid)
mcar:permanentlyRemove()
local mback = carry(vehicle(6, 555, 5005, "Base.CarNormal", 1, 1), { oid = rM.oid, epoch = rM.epoch })
O.observeVehicle(mback)
check(rM.sqlIdHint == 555 and md(mback, "SDVCOwner") == "cow" and md(mback, CT.MARK) == true, "接回的車寫上車主")
;(function()
    -- 沒有移出世界的紀錄時也在下一個 tick 再看：別的 MOD 生車後才寫回的本 MOD 舊鍵（收著時被解除綁定的車）照樣清掉
    local spawned = vehicle(8, 108, 5008, "Base.CarNormal", 1, 1)
    fire("OnSpawnVehicleEnd", spawned)
    spawned:getModData().SDVCOwner, spawned:getModData()[CT.MARK] = "cow", true
    fire("OnTick")
    check(not O.hasOutOfWorld() and md(spawned, "SDVCOwner") == nil and md(spawned, CT.MARK) == nil,
        "MSW 啟用：生車後下一個 tick 再看，生車後才寫回的本 MOD 舊鍵清掉")
end)()
activeMods.rSemiTruck = nil
local plain = vehicle(7, 107, 5007, "Base.CarNormal", 1, 1)
claim(CO, plain)
check(not CT.enabled() and plain.bodyMd == nil, "MSW 沒啟用：不寫車身鍵")
activeMods.rSemiTruck, serverMode = true, false
check(not CT.enabled(), "單人（非伺服器）：不寫車身鍵")
activeMods.rSemiTruck, serverMode = nil, true

out("情境 T5：客戶端 MSW 裝卸防護與拖吊 also intent")
local savedIsClient = isClient
isClient = function() return true end
online = {}
local me = player("kow", 1, 1)
function me:getRole() return nil end
local queued = 0
ISTimedActionQueue = { add = function() queued = queued + 1 end, addAfter = function() end }
for _, n in ipairs({ "ISEnterVehicle", "ISSwitchVehicleSeat", "ISAttachTrailerToVehicle", "ISDetachTrailerFromVehicle", "ISConfigHeadlight" }) do
    _G[n] = { isValid = function() return true end }
end
MSW_ISLoadVehicle, MSW_ISLaunchVehicle = nil, nil
-- Vehicle Repair Overhaul 的類別在 shared（比本 MOD 的 client 檔早載入）：載入時就包
ISVehicleSalvage, VRO = { isValid = function() return true end }, { DoFixAction = { isValid = function() return true end } }
ISRebuildEngine, EHRRepairHeater = { isValid = function() return true end }, { isValid = function() return true end }
ELRRepairLightbar, ELRTurnOffLightbar = { isValid = function() return true end }, { isValid = function() return true end }
handlers.OnGameStart = handlers.OnGameStart or {}
local nStart = #handlers.OnGameStart
-- 圓盤：ringFill 是原版那幾格，ringMod 是載入時就包好圓盤、之後才加格子的別的 MOD（特斯拉）。包裝要等進遊戲才裝，才看得到它加的格
local ringFill, ringMod = function() end, nil
ISVehicleMenu.onStartEngine, ISVehicleMenu.onHotwire = function() end, function() end
ISVehicleMenu.showRadialMenu = function(p) ringFill(p) end
assert(loadfile(MEDIA .. "/client/MinidoracatVehicleManager_ClientGuards.lua"))()
local vanillaRing = ISVehicleMenu.showRadialMenu
ISVehicleMenu.showRadialMenu = function(p) vanillaRing(p); if ringMod then ringMod(p) end end
-- MSW 的類別在本 MOD 之後才載入：進遊戲時補包
MSW_ISLoadVehicle = { isValid = function() return true end }
MSW_ISLaunchVehicle = { isValid = function() return true end }
for i = nStart + 1, #handlers.OnGameStart do handlers.OnGameStart[i]() end
local myCar = carry(vehicle(61, 901, 9901, "Base.CarNormal", 1, 1), { oid = "kMyCar" })
local myTr = carry(vehicle(62, 902, 9902, "Base.Trailer", 1, 1), { oid = "kMyTr" })
local theirCar = carry(vehicle(63, 903, 9903, "Base.CarNormal", 1, 1), { oid = "kTheirCar" })
local theirTr = carry(vehicle(64, 904, 9904, "Base.Trailer", 1, 1), { oid = "kTheirTr" })
local looseC = vehicle(65, 905, 9905, "Base.CarNormal", 1, 1)
MVM.clientReceive("fleetSnapshot", { to = "kow", streamId = "kt", seq = 0, rows = {
    { oid = "kMyCar", role = "OWNER", state = "ACTIVE" }, { oid = "kMyTr", role = "OWNER", state = "ACTIVE" } } })
local function mswLoad(tr, v) return setmetatable({ character = me, trailer = tr, vehicle = v }, { __index = MSW_ISLoadVehicle }):isValid() end
local function mswLaunch(tr) return setmetatable({ character = me, trailer = tr }, { __index = MSW_ISLaunchVehicle }):isValid() end
check(mswLoad(myTr, myCar) and mswLoad(myTr, looseC) and mswLaunch(myTr), "MSW：自己的車裝上自己的拖車、自己的拖車卸車都放行")
check(not mswLoad(myTr, theirCar), "MSW：別人受保護的車不能裝上拖車")
check(not mswLoad(theirTr, myCar) and not mswLoad(theirTr, looseC), "MSW：別人受保護的拖車不能拿來裝車（進遊戲時補包的類別）")
check(not mswLaunch(theirTr), "MSW：不能從別人受保護的拖車卸車")
local told, realNotify = nil, MVM.notify
MVM.notify = function(_, text) told = text end
local looseTr = vehicle(66, 906, 9906, "Base.SemiTrailerCartrailer", 1, 1)
check(not mswLoad(looseTr, myCar) and told == "IGUI_MVM_Reason_CARRIER_UNBOUND",
    "MSW：自己綁定的車不能裝上沒綁定的拖車，提示「已綁定的車只能裝上已綁定的拖車」")
told = nil
check(mswLoad(looseTr, looseC) and told == nil, "MSW：沒綁定的車裝上沒綁定的拖車照常")
check(not mswLoad(looseTr, theirCar) and told == "IGUI_MVM_Protected", "MSW：別人的車裝上沒綁定的拖車：仍是「受保護」提示")
do -- Vehicle Repair Overhaul：整車拆解要 MANAGE、車主要先解除綁定；修理要 REPAIR；車外關警示燈要 REPAIR
    local shared = carry(vehicle(71, 911, 9911, "Base.CarNormal", 1, 1), { oid = "kShared" })
    MVM.clientReceive("fleetDelta", { to = "kow", streamId = "kt", seq = 1, removes = {},
        upserts = { { oid = "kShared", role = "MEMBER", state = "ACTIVE", myBits = MVM.ACTIONS.REPAIR + MVM.ACTIONS.SALVAGE } } })
    local function act(cls, fields) told = nil; fields.character = me; return setmetatable(fields, { __index = cls }):isValid() end
    local function salvage(v) return act(ISVehicleSalvage, { vehicle = v }) end
    check(salvage(looseC) and told == nil, "VRO 整車拆解：沒綁定的車照常")
    check(not salvage(theirCar) and told == "IGUI_MVM_Protected", "VRO 整車拆解：別人綁定的車擋下（要 MANAGE）")
    local owned = carry(vehicle(72, 912, 9912, "Base.CarNormal", 1, 1), { oid = "kOwned", owner = "dora" })
    check(not act(ISEnterVehicle, { vehicle = owned, seat = 0 }) and told == "IGUI_MVM_ProtectedNeed(dora,IGUI_MVM_ActionShort_DRIVE)"
        and not salvage(owned) and told == "IGUI_MVM_ProtectedOwner(dora)",
        "客戶端排入時被擋：見證帶車主就寫出車主與缺的權限（上駕駛座＝DRIVE；整車拆解要管理，只寫車主）")
    check(not salvage(shared), "VRO 整車拆解：分享了拆零件也不能整台拆（MANAGE 不能分享）")
    check(not salvage(myCar) and told == "IGUI_MVM_SalvageUnclaimFirst", "VRO 整車拆解：車主拆自己綁定的車，提示先解除綁定")
    local function fix(cls, v) return act(cls, { part = v and v.parts.Engine or nil }) end
    local ok = true
    for _, cls in ipairs({ VRO.DoFixAction, ISRebuildEngine, EHRRepairHeater, ELRRepairLightbar }) do
        ok = ok and fix(cls, myCar) and fix(cls, shared) and fix(cls, looseC) and not fix(cls, theirCar)
    end
    check(ok and fix(VRO.DoFixAction, nil) and not act(EHRRepairHeater, { vehicle = theirCar }),
        "VRO 修理：自己的車、分享了修理的車、沒綁定的車照常，別人綁定的車擋下；修物品欄的東西照常")
    local function lightsOff(v, outside) return act(ELRTurnOffLightbar, { isCharacterOutside = outside, vehicleId = v.id }) end
    check(lightsOff(myCar, true) and lightsOff(shared, true) and not lightsOff(theirCar, true) and lightsOff(theirCar, nil),
        "VRO 關警示燈：在車外要修理權限，在車內交給座位防護")
    local full = vehicle(74, 914, 9914, "Base.X", 1, 1, { "ATAVehicleWrecker" })
    full.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
    full.parts.ATAVehicleWrecker.md.scriptName = "Base.CarNormal"
    local slot = vehicle(75, 915, 9915, "Base.X", 1, 1, { "ATAMultiSlotWrecker" })
    slot.parts.ATAMultiSlotWrecker.md.msw = { slots = { [1] = { storageId = "s" } } }
    local empty = vehicle(76, 916, 9916, "Base.X", 1, 1, { "ATAVehicleWrecker" })
    local fullR = not salvage(full) and told == "IGUI_MVM_Reason_CARRIER_NOT_EMPTY"
    local slotR = not salvage(slot) and told == "IGUI_MVM_Reason_CARRIER_NOT_EMPTY"
    check(fullR and slotR and salvage(empty) and told == nil,
        "VRO 整車拆解：載著車的拖車（Autotsar、MSW）開始前就提示先卸下，空拖車照常")
    -- 開拆時是空拖車、拆到一半才裝上車：每 tick 重看，停下並提示（外層權限判定只做一次）
    local mid = setmetatable({ character = me, vehicle = empty }, { __index = ISVehicleSalvage })
    local before = mid:isValid()
    empty.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
    empty.parts.ATAVehicleWrecker.md.scriptName = "Base.CarNormal"
    told = nil
    check(before and not mid:isValid() and told == "IGUI_MVM_Reason_CARRIER_NOT_EMPTY", "VRO 整車拆解：拆到一半才裝上車，停下並提示先卸下")
    -- 開拆時是沒綁定的空拖車，拆到一半被別人綁定又裝上車：提示照當下權限，只說受保護
    local flip = vehicle(79, 919, 9919, "Base.X", 1, 1, { "Engine", "ATAVehicleWrecker" })
    local fa = setmetatable({ character = me, vehicle = flip }, { __index = ISVehicleSalvage })
    local fBefore = fa:isValid()
    carry(flip, { oid = "kFlip" })
    flip.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
    flip.parts.ATAVehicleWrecker.md.scriptName = "Base.CarNormal"
    told = nil
    check(fBefore and not fa:isValid() and told == "IGUI_MVM_Protected", "VRO 整車拆解：拆到一半被別人綁定又裝上車，停下並只說受保護")
    flip.removed = true
    -- 車主拆自己綁定、載著車的拖車：先提示卸下（解除綁定會被伺服器以載著車拒絕）；別人綁定、載著車的拖車照舊只說受保護
    local function loadedTr(id, oid)
        local t = carry(vehicle(id, 840 + id, 9840 + id, "Base.X", 1, 1, { "Engine", "ATAMultiSlotWrecker" }), { oid = oid })
        t.parts.ATAMultiSlotWrecker.md.msw = { slots = { [1] = { storageId = "s" } } }
        return t
    end
    local mineL, theirsL = loadedTr(77, "kMyLoaded"), loadedTr(78, "kTheirLoaded")
    MVM.clientReceive("fleetDelta", { to = "kow", streamId = "kt", seq = 2, removes = {},
        upserts = { { oid = "kMyLoaded", role = "OWNER", state = "ACTIVE" } } })
    local mineR = not salvage(mineL) and told == "IGUI_MVM_Reason_CARRIER_NOT_EMPTY"
    check(mineR and not salvage(theirsL) and told == "IGUI_MVM_Protected",
        "VRO 整車拆解：車主拆自己載著車的拖車先提示卸下；別人的只說受保護")
    mineL.removed, theirsL.removed = true, true
    full.removed, slot.removed, empty.removed = true, true, true
end
do -- 伺服器拒絕（enforcement）：harness 的 getText 沒參數時回鍵名＝沒有譯文，這裡讓三個原因有譯文
    local translated, realGetText = { CARRIER_UNBOUND = true, TOO_FAR = true, CARRIER_LOADED = true }, getText
    getText = function(k, ...) local code = k:match("^IGUI_MVM_Reason_(.+)$"); if code and translated[code] then return "T:" .. code end return realGetText(k, ...) end
    local function refusedToast(reason) told = nil; MVM.clientHandlers.enforcement({ to = "kow", action = "CMD:msw.loadVehicle", reason = reason }); return told end
    local unboundText, farText, loadedText, badText = refusedToast("CARRIER_UNBOUND"), refusedToast("TOO_FAR"), refusedToast("CARRIER_LOADED"), refusedToast("BAD_ID")
    getText = realGetText
    check(unboundText == "T:CARRIER_UNBOUND" and farText == "T:TOO_FAR" and loadedText == "T:CARRIER_LOADED",
        "伺服器拒絕：寫出原因與怎麼辦（拖車要先綁定、離車太遠、載著車的拖車不能再被裝）")
    check(badText == "IGUI_MVM_Failed", "伺服器拒絕：沒有譯文的碼（正常操作碰不到）顯示不帶代碼的通用說明")
    told = nil
    MVM.clientHandlers.enforcement({ to = "kow", action = "CMD:vehicle.setHSV", reason = "NOT_AUTHORIZED", need = "REPAIR", owner = "dora" })
    check(told == "IGUI_MVM_ProtectedNeed(dora,IGUI_MVM_ActionShort_REPAIR)", "伺服器拒絕（權限不足）：寫出車主與缺的權限")
end
do -- 加油與抽注（early）：輪到時先看加油權限（車對車看兩台），做到一半每秒重看；多人時加油機與消防栓的存量由伺服器算
    local names = { "ISRefuelFromW900Cistern", "ISTakeFluidFromW900Cistern", "ISFillFuelPumpFromW900Cistern",
        "ISFillW900CisternFromFluidContainer", "ISFillW900CisternFromHydrant", "ISRefuelW900CisternFromGasPump",
        "ISRefuelFromGasPump", "ISRefuelFromLiqudTanker" }
    local source = { [names[1]] = "sourcePart", [names[3]] = "sourcePart", [names[8]] = "tank" } -- 油從哪個零件出來（其他的是 part）
    local savedGlobals = {}
    for _, n in ipairs(names) do savedGlobals[n] = _G[n] end
    for _, n in ipairs(names) do _G[n] = setmetatable({ Type = n, isValid = function() return true end,
        update = function(a) a.ran = (a.ran or 0) + 1; local p = a.fuelPump or a.fuelStation; if p then p:setPipedFuelAmount(1) end end },
        { __index = ISBaseTimedAction }) end
    _G[names[5]].applyHydrantDrain = function(a, n) a.drained = n end
    _G[names[6]] = setmetatable({ Type = names[6] }, { __index = _G[names[7]] }) -- 上游繼承原版，沒有自己的 isValid 與 update
    MVM.guardThirdParty()
    MVM.guardThirdParty() -- OnGameStart 會再跑一次：不能包兩層
    local function mk(n, tr, car)
        local a = setmetatable({ character = me, [source[n] or "part"] = tr.parts.Engine }, { __index = _G[n] })
        if n == names[1] or n == names[8] then a.part, a.vehicle = car.parts.Engine, car end
        return a
    end
    local ok, no = true, true
    for _, n in ipairs(names) do
        ok = ok and mk(n, myTr, myCar):isValid() and mk(n, looseTr, looseC):isValid()
        told = nil
        no = no and not mk(n, theirTr, looseC):isValid() and told == "IGUI_MVM_Protected"
    end
    check(ok and no, "加油與抽注：自己的、沒綁定的車照常，別人綁定的車開始前就擋下並提示")
    check(not mk(names[1], myTr, theirCar):isValid() and not mk(names[8], myTr, theirCar):isValid(), "車對車：自己的油罐加進別人綁定的車，開始前就擋下")
    -- 做到一半失去權限（這裡用換成別人的拖車模擬）：一秒內停下
    local stops = true
    for _, n in ipairs(names) do
        local a = mk(n, myTr, myCar)
        a:update()
        local before = a:isValid()
        a[source[n] or "part"] = theirTr.parts.Engine
        nowMs = nowMs + 500
        a:update()
        local soon = a:isValid()
        nowMs = nowMs + 600
        a:update()
        stops = stops and before and soon and not a:isValid() and a.ran == 3
    end
    check(stops, "加油與抽注：做到一半失去權限，一秒左右就停下")
    -- 多人的玩家端不寫加油機、不在停下時扣消防栓；單機照原版
    local wrote = 0
    local real = { setPipedFuelAmount = function() wrote = wrote + 1 end }
    function real:getPipedFuelAmount(n) return self == real and n end
    local realClient = isClient
    local function run(client)
        isClient = function() return client end
        wrote = 0
        local p, g, h, c = mk(names[3], myTr), mk(names[6], myTr), mk(names[5], myTr), mk(names[7], myTr)
        p.fuelPump, g.fuelStation, c.fuelStation = real, real, real
        p:update(); g:update(); c:update()
        h:applyHydrantDrain(5) -- 上游的 stop 會呼叫，第一次 update 之前就取消也會
        return wrote, p.fuelPump == real and g.fuelStation == real and c.fuelStation == real, h.drained
    end
    local n1, kept, drained = run(true)
    check(n1 == 0 and kept and drained == nil, "加油與抽注（多人）：玩家端不寫加油機與消防栓的存量")
    -- 後載的 MOD 把一般車加油的 update、isValid 整個換掉：進遊戲那次再包一次；它的 update 讀加油機照常，出錯也不留下壞掉的加油機
    local CAR, read = _G[names[7]], nil
    CAR.isValid = function() return true end
    CAR.update = function(a)
        local p = a.fuelStation
        read = p:getPipedFuelAmount(7)
        if p.noSuchMethod then p:noSuchMethod() end -- 別的 MOD 會先問有沒有這個方法
        p:setPipedFuelAmount(1)
        if a.boom then error("boom") end
    end
    MVM.guardThirdParty()
    n1, kept = run(true)
    check(n1 == 0 and kept and read == 7 and not mk(names[7], theirTr):isValid(),
        "加油（多人）：後載的 MOD 換掉 update、isValid，照樣擋、不寫加油機，讀得到加油機")
    isClient = function() return true end
    local restored = true
    for _, n in ipairs({ names[7], names[6] }) do -- names[6] 繼承：父類別的 update 換掉，它也跟著換
        local bad = mk(n, myTr)
        bad.fuelStation, bad.boom = real, true
        local fine, why = pcall(bad.update, bad)
        restored = restored and not fine and tostring(why):find("boom", 1, true) ~= nil and bad.fuelStation == real
    end
    check(restored, "加油（多人）：別的 MOD 的 update 出錯，錯誤照樣往外丟，動作裡的加油機換回原本那個")
    local n2, _, drained2 = run(false)
    check(n2 == 3 and drained2 == 5, "加油與抽注（單機）：照原版邊做邊寫")
    isClient = realClient
    for _, n in ipairs(names) do _G[n] = savedGlobals[n] end
    clientSent, queued = {}, 0
end
MVM.notify = realNotify
;(function() -- 同一句通知停留時間內不再疊（被擋提示連發）；伺服器確認的成功（fresh）每筆都顯示
    local savedUI, shown = MinidoracatUI, 0
    MinidoracatUI = { v1 = { API_MAJOR = 1, API_REVISION = 1, CAPABILITIES = { toast = true },
        Theme = { create = function() return { colors = { accent = {}, text = {}, errorText = {} } } end },
        Toast = { show = function() shown = shown + 1 end } } }
    nowMs = nowMs + 60000
    MVM.notify(nil, "same-text", false)
    MVM.notify(nil, "same-text", false)
    local deduped = shown
    MVM.notify(nil, "same-text", false, true)
    MVM.notify(nil, "same-text", false, true)
    MinidoracatUI = savedUI
    check(deduped == 1 and shown == 3, "通知去重只擋一般重複；成功回覆（fresh）同一句也每筆顯示")
end)()
local function withParts(id, parts) return vehicle(id, 900 + id, 9900 + id, "Base.X", 1, 1, parts) end
check(MVM.isCarrier(withParts(67, { "Engine", "ATAMultiSlotWrecker" })) and MVM.isCarrier(withParts(68, { "ATAVehicleWrecker" }))
    and MVM.isCarrier(withParts(69, { "ATA2VehicleWrecker" })) and not MVM.isCarrier(looseC) and not MVM.isCarrier(nil),
    "MVM.isCarrier：MSW 多槽拖車、兩種 Autotsar 拖吊零件為真；一般車、nil 為假")
check(MVM.claimText(0, looseC) == "IGUI_MVM_ClaimDisclosure(CarNormal)\nIGUI_MVM_ClaimRisk_2", "綁定確認視窗：還沒收到名額就不加名額行；一般車不加載具行")
MVM.clientReceive("fleetSnapshot", { to = "kow", streamId = "kt2", seq = 0, quotaUsed = 2, quotaLimit = 3, rows = {
    { oid = "kMyCar", role = "OWNER", state = "ACTIVE" }, { oid = "kMyTr", role = "OWNER", state = "ACTIVE" } } })
check(MVM.claimText(0, withParts(70, { "ATAMultiSlotWrecker" }))
    == "IGUI_MVM_ClaimDisclosure(X)\nIGUI_MVM_ClaimRisk_2\nIGUI_MVM_ClaimQuotaNote(2,3)\nIGUI_MVM_ClaimCarrierNote", "綁定確認視窗：名額行（已用／上限）＋能裝車的載具多一行")
MVM.clientReceive("fleetDelta", { to = "kow", streamId = "kt2", seq = 1, upserts = {}, removes = {}, quotaUsed = 3 })
check(MVM.claimText(0, looseC) == "IGUI_MVM_ClaimDisclosure(CarNormal)\nIGUI_MVM_ClaimRisk_2\nIGUI_MVM_ClaimQuotaNote(3,3)", "增量帶目前已用名額：綁定後名額行立即更新，不等下一次快照")
MVM.clientReceive("fleetSnapshot", { to = "kow", streamId = "kt3", seq = 0, quotaUsed = 2, quotaLimit = 3,
    quota = { used = 4, total = 5, base = 3, paid = 2 }, rows = {
    { oid = "kMyCar", role = "OWNER", state = "ACTIVE" }, { oid = "kMyTr", role = "OWNER", state = "ACTIVE" } } })
check(MVM.claimText(0, looseC) == "IGUI_MVM_ClaimDisclosure(CarNormal)\nIGUI_MVM_ClaimRisk_2\nIGUI_MVM_ClaimQuotaNote(4,5)", "有付費名額時用 Economy 的已用／總計")
MVM.clientReceive("fleetDelta", { to = "kow", streamId = "kt3", seq = 1, upserts = {}, removes = {}, quotaUsed = 5 })
check(MVM.claimText(0, looseC) == "IGUI_MVM_ClaimDisclosure(CarNormal)\nIGUI_MVM_ClaimRisk_2\nIGUI_MVM_ClaimQuotaNote(5,5)", "增量的已用名額也更新付費名額分項的已用")
clientSent = {}
ISTimedActionQueue.add(A("ATAISLoadVehicle", { character = me, trailer = myTr, vehicle = theirCar }))
local sentFor = {}
for _, m in ipairs(clientSent) do if m.command == "prepareAction" then sentFor[m.args.vehicleId] = m.args.class end end
check(queued == 1 and sentFor[63] == "ATAISLoadVehicle" and sentFor[64] == nil and sentFor[62] == "ATAISLoadVehicle",
    "拖吊裝車排入佇列：被裝的車與拖車（also）各送一筆 intent")
clientSent = {}
ISTimedActionQueue.add(A("ATAISLoadVehicle", { character = me, trailer = myTr, vehicle = looseC }))
check(#clientSent == 1 and clientSent[1].args.vehicleId == 62, "未綁定的車不送 intent，只送拖車的")
clientSent = {}
local skipped = A("ATAISLoadVehicle", { character = me, trailer = myTr, vehicle = theirCar, ignoreAction = true })
ISTimedActionQueue.add(skipped)
ISTimedActionQueue.addAfter(nil, skipped)
check(#clientSent == 0, "ignoreAction 的動作（原版佇列不排）：add、addAfter 都不送 intent")
do -- 調頭燈角度要修理權限（ISConfigHeadlight 沒有 complete，排入時就擋）
    MVM.notify = function(_, text) told = text end
    local function aim(v) told = nil; return setmetatable({ character = me, vehicle = v, part = v.parts.Engine }, { __index = ISConfigHeadlight }):isValid() end
    check(aim(myCar) and aim(looseC) and not aim(theirCar) and told == "IGUI_MVM_Protected",
        "調頭燈：自己的車、沒綁定的車照常，別人綁定的車擋下並提示")
    MVM.notify = realNotify
end
do -- 右鍵「虛擬鑰匙解鎖」只列這位玩家解得開的門：後車廂要載貨權限
    local tv = carry(vehicle(72, 912, 9912, "Base.CarNormal", 1, 1, { "Engine", "EngineDoor", "DoorFrontLeft", "TrunkDoor" }), { oid = "kTrunk" })
    function tv:isKeysInIgnition() return false end
    tv.parts.DoorFrontLeft.door.locked, tv.parts.EngineDoor.door.locked, tv.parts.TrunkDoor.door.locked = false, true, true
    local hook = MVM.clientMenuHooks[#MVM.clientMenuHooks]
    local function unlockOption(v)
        local got
        hook(me, { addOption = function(_, _, _, _, door) got = door end }, v, MVM.clientProjection(0, v))
        return got
    end
    local function offered(bits, seq)
        MVM.clientReceive("fleetDelta", { to = "kow", streamId = "kt3", seq = seq, removes = {},
            upserts = { { oid = "kTrunk", role = "MEMBER", state = "ACTIVE", myBits = bits } } })
        return unlockOption(tv)
    end
    local onlyLid = offered(MVM.ACTIONS.REPAIR + MVM.ACTIONS.SALVAGE, 2)
    check(offered(MVM.ACTIONS.PASSENGER + MVM.ACTIONS.DRIVE, 3) == nil and offered(MVM.ACTIONS.CARGO, 4) == tv.parts.TrunkDoor and onlyLid == nil,
        "虛擬鑰匙解鎖選項：只鎖著前蓋與後車廂時，只有搭乘與駕駛不列，有載貨才列（門是後車廂），有修理也不列前蓋")
    tv.parts.DoorFrontLeft.door.locked = true
    check(offered(MVM.ACTIONS.CARGO, 5) == tv.parts.TrunkDoor and offered(MVM.ACTIONS.PASSENGER, 6) == tv.parts.DoorFrontLeft,
        "虛擬鑰匙解鎖選項：駕駛座門也鎖著時，只有載貨跳過它列後車廂；有搭乘就列駕駛座門")

    function myCar:isKeysInIgnition() return self.ignition end
    myCar.ignition = true
    check(unlockOption(myCar) == myCar.parts.DoorFrontLeft, "車主在車外：鑰匙留在點火孔，仍能選虛擬鑰匙解鎖")
    me.hasKey = true
    check(unlockOption(myCar) == nil, "車主隨身帶著鑰匙：不重複列虛擬鑰匙解鎖")
    me.hasKey = false

    -- 圓盤的發動格。替身照 ISRadialMenu.lua：剛開的那一幀 isReallyVisible 還是 false（下一幀才成立）
    local savedRadial, savedSpeed = getPlayerRadialMenu, getGameSpeed
    local GREY, WIRE, START = "ContextMenu_VehicleHotwireSkill", "ContextMenu_VehicleHotwire", "ContextMenu_MVM_StartVirtualKey"
    local radial, speed, shownNow = { slices = {} }, 1, false
    function radial:isReallyVisible() return shownNow end
    function radial:addSlice(text, texture, command, arg) self.slices[#self.slices + 1] = { text = text, texture = texture, command = { command, arg } } end
    function radial:setSliceText(i, text) self.slices[i].text = text end
    function radial:setSliceTexture(i, texture) self.slices[i].texture = texture end
    function getPlayerRadialMenu() return radial end
    function getGameSpeed() return speed end
    local function ring(car, keySlice, who) -- 開一次圓盤，回各格的字；原版鑰匙那格是 keySlice，前後各一格
        for _, m in ipairs({ "isHotwired", "isEngineRunning" }) do car[m] = car[m] or function(self) return self[m .. "Now"] == true end end
        car.isEngineWorking = function(self) return self.broken ~= true end
        car.isKeysInIgnition = function(self) return self.ignition == true end
        who = who or me
        who.vehicle, car.seats[0] = car, who
        ringFill = function()
            radial.slices = {}
            if shownNow or speed == 0 then return end
            radial:addSlice("seat", nil, function() end)
            if keySlice then radial:addSlice(keySlice, nil, keySlice == WIRE and ISVehicleMenu.onHotwire or nil) end
            radial:addSlice("lights", nil, function() end)
        end
        ISVehicleMenu.showRadialMenu(who)
        who.vehicle, car.seats[0] = nil, nil
        local t = {}
        for i, s in ipairs(radial.slices) do t[i] = s.text end
        return table.concat(t, " ")
    end
    local function clicks(i) local c = radial.slices[i].command; return c[1] == ISVehicleMenu.onStartEngine and c[2] == me end
    local swapped, was = "seat " .. START .. " lights", "seat " .. GREY .. " lights"
    myCar.ignition = true
    check(ring(myCar, nil) == "seat lights", "圓盤：點火孔已有鑰匙，不列虛擬鑰匙發動")
    myCar.ignition = false
    check(ring(myCar, GREY) == swapped and clicks(2) and radial.slices[2].texture:find("ignitionON", 1, true) ~= nil,
        "圓盤：車主沒帶鑰匙，灰格換成發動格（格數不變、點下去就是發動）")
    check(ring(myCar, WIRE) == "seat " .. WIRE .. " lights " .. START and clicks(4) and radial.slices[2].command[1] == ISVehicleMenu.onHotwire,
        "圓盤：會短接的車主保留短接格，發動格加在最後")
    ringMod = function() radial:addSlice("tesla", nil, ISVehicleMenu.onStartEngine, me) end
    local both = ring(myCar, GREY)
    ringMod = nil
    check(both == was .. " tesla", "圓盤：別的 MOD（載入時就包好的）已經加了發動格，不再加一格")
    shownNow = true
    local closing = ring(myCar, GREY)
    shownNow, speed = false, 0
    local paused = ring(myCar, GREY)
    speed = 1
    check(closing == "" and paused == "", "圓盤：再按一次關掉、遊戲暫停時不加格子")
    myCar.broken = true
    local bad = ring(myCar, GREY)
    myCar.broken, myCar.isHotwiredNow = nil, true
    local wired = ring(myCar, nil)
    myCar.isHotwiredNow, me.hasKey = nil, true
    local keyed = ring(myCar, nil)
    me.hasKey = false
    check(bad == was and wired == "seat lights" and keyed == "seat lights", "圓盤：引擎壞了、已短接、身上有鑰匙時照原版")
    local function as(bits, seq)
        MVM.clientReceive("fleetDelta", { to = "kow", streamId = "kt3", seq = seq, removes = {},
            upserts = { { oid = "kTrunk", role = "MEMBER", state = "ACTIVE", myBits = bits } } })
        return ring(tv, GREY)
    end
    local ride, drive = as(MVM.ACTIONS.PASSENGER, 7), as(MVM.ACTIONS.DRIVE, 8)
    check(ride == was and drive == swapped, "圓盤：分享了駕駛才有發動格，只有搭乘照原版")
    local savedOver = MVM.clientOverride
    MVM.clientOverride = function() return true end
    local over, own = as(MVM.ACTIONS.PASSENGER, 9), ring(myCar, GREY)
    MVM.clientOverride = savedOver
    check(over == was and own == swapped, "圓盤：只有搭乘分享的管理員開著越權，不給免鑰匙；自己的車照樣有")
    SB.VirtualKey = false
    local off = ring(myCar, GREY)
    SB.VirtualKey = true
    check(off == was and ring(looseC, GREY) == was, "圓盤：沙盒關掉虛擬鑰匙、沒綁定的車照原版")
    getPlayerRadialMenu, getGameSpeed = savedRadial, savedSpeed
end
-- 打到車回報（hitReport）：揮擊當下記下範圍內、自己不能拆零件的綁定車，下一個 tick 零件耐久下降才送；同一台車 2 秒一次
function me:isLocalPlayer() return true end
local gun = { _cls = "HandWeapon", range = 1.5 }
function gun:getMaxRange() return self.range end
local function swing(dropCar, who, weapon)
    clientSent = {}
    fire("OnWeaponSwingHitPoint", who or me, weapon or gun)
    if dropCar then dropCar.parts.Engine.cond = dropCar.parts.Engine.cond - 7 end
    fire("OnTick")
    local ids = {}
    for _, m in ipairs(clientSent) do if m.command == "hitReport" then ids[#ids + 1] = m.args.vehicleId end end
    return ids
end
local ids = swing(theirCar)
check(#ids == 1 and ids[1] == 63 and clientSent[1].args.protocol == MVM.PROTOCOL,
    "打到別人綁定的車：下一個 tick 看到零件耐久下降，回報 hitReport（那台車）")
check(#swing(nil) == 0, "沒打到（耐久沒降）：不回報")
check(#swing(theirCar) == 0, "同一台車 2 秒內：不重複回報")
nowMs = nowMs + 2000
check(#swing(myCar) == 0 and #swing(looseC) == 0, "自己的車、沒綁定的車耐久下降：不回報")
theirCar.x = 1 + MVM.CommandGate.hitReach(gun) + 1
check(#swing(theirCar) == 0, "超出武器射程＋10 格：不回報")
gun.range = 30
check(#swing(theirCar) == 1, "射程遠的武器（槍）：範圍跟著武器射程")
gun.range, theirCar.x, theirCar.z = 1.5, 1, 1
nowMs = nowMs + 2000
check(#swing(theirCar) == 0, "不同樓層：不回報")
theirCar.z = 0
local other = player("kow2", 1, 1)
function other:isLocalPlayer() return false end
check(#swing(theirCar, other) == 0 and #swing(theirCar, me, { _cls = "InventoryItem" }) == 0, "別人的角色、拿的不是武器：不回報")
check(#swing(theirCar) == 1, "條件都對：照常回報")
isClient = savedIsClient
ISTimedActionQueue, MSW_ISLoadVehicle, MSW_ISLaunchVehicle = nil, nil, nil
ISVehicleSalvage, VRO, ISRebuildEngine, EHRRepairHeater, ELRRepairLightbar, ELRTurnOffLightbar = nil, nil, nil, nil, nil, nil
for _, n in ipairs({ "ISEnterVehicle", "ISSwitchVehicleSeat", "ISAttachTrailerToVehicle", "ISDetachTrailerFromVehicle", "ISConfigHeadlight" }) do _G[n] = nil end
end)();

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
out("情境 F1：車輛指令防火牆（每條規則：陌生人擋、車主與有權成員放行、不受保護照常）")
boot()
local CG = MVM.CommandGate
for k in pairs(CG.R.notified) do CG.R.notified[k] = nil end
for k in pairs(O.R.keyIdPending) do O.R.keyIdPending[k] = nil end
local function logged(text, from)
    for i = from or 1, #logLines do if logLines[i]:find(text, 1, true) then return true end end
    return false
end
local function denied(label, reason)
    for key in pairs(O.R.denyAgg) do
        if key:find(label, 1, true) and (reason == nil or key:find(reason, 1, true)) then return true end
    end
    return false
end
-- 第三方處理器的替身（在防火牆之後註冊，同一個 args）：回報它會不會動到車，以及它會不會因欄位被清空而報錯
-- （原版、damnlib、rLib 不檢查欄位就 getVehicleById／assert，Java 收到 nil 會拋錯）
local ID_FIELDS = { "vehicle", "vehicleA", "vehicleB", "trailer", "container", "vehicleId", "_vehicleId" }
local function strictFields(m, c)
    if m == "vehicle" then
        if c == "setTrunkLocked" then return { locked = "boolean" } end -- 沒有車輛 id：處理器用送的人坐的車
        return c == "attachTrailer" and { vehicleA = "number", vehicleB = "number" } or { vehicle = "number" }
    end
    if m == "rLib" then return c == "SetVehicleBattery" and { vehicleId = "number", battery = "number" } or { vehicleId = "number", set = "boolean" } end
    if m == "that_damn_lib" and c == "setPartModData" then return { vehicle = "number" } end
    if m == "EER_vehicle" then return { vehicleId = "number" } end
    if m == "EHR_vehicle" or m == "ELR_vehicle" or m == "vro_salvage" then return { vehicle = "number" } end
    return {}
end
local last = nil
local MODS = { vehicle = true, commonlib = true, atatuning2 = true, msw = true, W900 = true, rLib = true, that_damn_lib = true,
    VRO_vehicle = true, EER_vehicle = true, EHR_vehicle = true, ELR_vehicle = true, vro_salvage = true, RVServer = true }
local function third(m, c, p, args)
    if not MODS[m] then return end -- 不看 CG.RULES：拿掉規則的突變也要測得出來
    if m == "vehicle" and c == "startEngine" then -- 原版 VehicleCommands.lua:10-26：不看參數（客戶端不帶，args 是 nil）
        local v = p:getVehicle()
        if v and v:isDriver(p) then v:tryStartEngine(p.hasKey == true) end
        return
    end
    last = { hit = nil, err = false }
    for f, ty in pairs(strictFields(m, c)) do if type(args[f]) ~= ty then last.err = true end end
    for _, f in ipairs(ID_FIELDS) do
        local id = args[f] -- Java 的 getVehicleById(int) 把小數截斷（KahluaNumberConverter.java:28-31）
        local n = type(id) == "number" and id == id and (id >= 0 and math.floor(id) or math.ceil(id)) or nil
        if n ~= nil and world[n] ~= nil then last.hit = world[n] end
    end
end
Events.OnClientCommand.Add(third)
local function send(p, m, c, args)
    nowMs = nowMs + 300
    last = nil
    fire("OnClientCommand", m, c, p, args)
    return last or { hit = nil, err = false }
end

local OW, ST, MB = player("fow", 1, 1), player("fstr", 1, 1), player("fmem", 1, 1)
local PARTS = { "Engine", "Battery", "DoorFrontLeft", "EngineDoor", "TrunkDoor", "TireFrontLeft" }
local ARMOR = { Engine = { logic = "rLib", condition = "80" }, Battery = { logic = "custom", condition = "80" } } -- part:getTable("armor")
local function tvehicle(id, sqlId)
    local v = vehicle(id, sqlId, 7000 + id, "Base.CarNormal", 1, 1, PARTS)
    for _, pt in pairs(v.parts) do
        function pt:getWheelIndex() return self.id == "TireFrontLeft" and 0 or -1 end
        function pt:getTable(k) return k == "armor" and ARMOR[self.id] or nil end
    end
    function v.parts.TireFrontLeft:getContainerContentAmount() return 30 end
    function v.parts.TireFrontLeft:getContainerCapacity() return 40 end
    return v
end
local pv, uv, ut = tvehicle(21, 201), tvehicle(31, 301), tvehicle(32, 302)
local dv, ud = tvehicle(41, 401), tvehicle(42, 402)
pv.towing, dv.towedBy, uv.towing, ud.towedBy = dv, pv, ud, uv -- detach 以被拖的車送：拖著它的受保護車也要 TOW
local rp = rec(claim(OW, pv).oid)
-- 受保護的車只能裝上已綁定的拖車（CARRIER_UNBOUND，F7 另測）：整車裝車情境的拖車用車主綁定、成員有 TOW 的 bt
local bt = tvehicle(33, 303)
rec(claim(OW, bt).oid).grants = { { user = "fmem", bits = MVM.ACTIONS.TOW } }
local function carrierFor(V, O2) return V == pv and bt or O2 end
local function args1(extra) return function(V) local t = { vehicle = V.id }; for k, x in pairs(extra) do t[k] = x end; return t end end
local CASES = {
    { "vehicle", "fixPart", args1({ part = "Engine", condition = 100 }), { "REPAIR" } },
    { "vehicle", "setContainerContentAmount", args1({ part = "Engine", amount = 0 }), { "FUEL" } },
    { "vehicle", "setContainerContentAmount", args1({ part = "TireFrontLeft", amount = 0 }), { "SALVAGE" } },
    { "vehicle", "setContainerContentAmount", args1({ part = "TireFrontLeft", amount = 35 }), { "REPAIR" } },
    { "vehicle", "setTirePressure", args1({ part = "TireFrontLeft", psi = 0 }), { "SALVAGE" } },
    { "vehicle", "setTirePressure", args1({ part = "TireFrontLeft", psi = 35 }), { "REPAIR" } },
    { "vehicle", "setTirePressure", args1({ part = "TireFrontLeft", psi = 99 }), { "SALVAGE" } }, -- 超過容量當作破壞
    { "vehicle", "setDoorOpen", args1({ part = "DoorFrontLeft", open = true }), { "PASSENGER" } },
    { "vehicle", "setDoorOpen", args1({ part = "EngineDoor", open = true }), { "REPAIR", "SALVAGE" } },
    { "vehicle", "setDoorOpen", args1({ part = "TrunkDoor", open = true }), { "CARGO" } },
    { "vehicle", "damageWindow", args1({ part = "DoorFrontLeft", amount = 100 }), { "SALVAGE" } },
    { "vehicle", "putKeyOnDoor", args1({}), { "PASSENGER" } },
    { "vehicle", "removeKeyFromDoor", args1({}), { "PASSENGER" } },
    { "vehicle", "attachTrailer", function(V, O2) return { vehicleA = O2.id, vehicleB = V.id } end, { "TOW" } },
    { "vehicle", "detachTrailer", function(V) return { vehicle = V.towing.id } end, { "TOW" } },
    { "vehicle", "detachTrailerSpontaneous", function(V) return { vehicle = V.towing.id } end, { "TOW" } },
    { "vehicle", "setHSV", args1({ h = 0, s = 0, v = 0 }), { "REPAIR" } },
    { "vehicle", "setSkinIndex", args1({ index = 2 }), { "REPAIR" } },
    { "vehicle", "setBloodIntensity", args1({ id = 0, intensity = 1 }), { "REPAIR" } },
    { "vehicle", "remove", args1({}), { "MANAGE" } },
    { "vehicle", "configHeadlight", args1({ part = "Engine", dir = 1 }), { "REPAIR" } },
    { "commonlib", "loadVehicle", function(V, O2) return { trailer = carrierFor(V, O2).id, vehicle = V.id } end, { "TOW" } },
    { "commonlib", "launchVehicle", function(V) return { trailer = V.id, x = V.x + 3, y = V.y } end, { "TOW" } },
    { "commonlib", "installTuning", args1({ part = "Engine", model = "m" }), { "REPAIR" } },
    { "commonlib", "uninstallTuning", args1({ part = "Engine" }), { "SALVAGE" } },
    { "commonlib", "bulbSmash", args1({}), { "SALVAGE" } },
    { "commonlib", "cabinlightsOn", args1({}), { "PASSENGER" } },
    { "commonlib", "usePortableMicrowave", args1({ oven = "Engine", on = true, timer = 5 }), { "CARGO" } },
    { "atatuning2", "installTuning", args1({ partName = "Engine", modelName = "m" }), { "REPAIR" } },
    { "atatuning2", "uninstallTuning", args1({ partName = "Engine" }), { "SALVAGE" } },
    { "atatuning2", "usePart", args1({ partName = "Engine" }), { "PASSENGER" } },
    { "msw", "loadVehicle", function(V, O2) return { trailer = carrierFor(V, O2).id, vehicle = V.id, slot = 1 } end, { "TOW" } },
    { "msw", "loadContainer", function(V, O2) return { trailer = O2.id, container = V.id } end, { "TOW" } },
    { "msw", "launchVehicle", function(V) return { trailer = V.id, slot = 1, x = V.x + 3, y = V.y } end, { "TOW" } },
    { "msw", "unloadContainer", function(V) return { trailer = V.id, x = V.x, y = V.y } end, { "TOW" } },
    { "W900", "applyArmorRepair", args1({ part = "Engine", condition = 100 }), { "REPAIR" } },
    { "W900", "setTrailerPhysicsDisabled", args1({ disabled = true }), { "TOW" } },
    { "W900", "toggleFreezer", args1({ part = "Engine", active = true }), { "CARGO" } },
    { "W900", "toggleFridge", args1({ part = "Engine", active = true }), { "CARGO" } },
    { "W900", "moveVehicleImpulse", args1({}), { "DRIVE", "TOW" } },
    { "rLib", "SetVehicleBattery", function(V) return { vehicleId = V.id, battery = 0 } end, { "TOW" } },
    { "rLib", "SetVehicleHeadlights", function(V) return { vehicleId = V.id, set = true } end, { "TOW" } },
    { "that_damn_lib", "silentPartInstall", function(V) return { _vehicleId = V.id, part = "Engine", item = "Base.X" } end, { "REPAIR" } },
    { "that_damn_lib", "updatePartConditions", function(V) return { _vehicleId = V.id, conditions = { Engine = 100 } } end, { "REPAIR" } },
    { "that_damn_lib", "savePartsCondition", function(V) return { _vehicleId = V.id } end, { "REPAIR" } },
    { "VRO_vehicle", "doFix", function(V) return { vehicleId = V.id, partId = "Engine" } end, { "REPAIR" } },
    { "EER_vehicle", "rebuildEngine", function(V) return { vehicleId = V.id, targetQuality = 100 } end, { "REPAIR" } },
    { "EHR_vehicle", "repairHeater", args1({ targetCondition = 100 }), { "REPAIR" } },
    { "ELR_vehicle", "repairLightbar", args1({ targetCondition = 100 }), { "REPAIR" } },
    { "ELR_vehicle", "setLightbarLightsMode", args1({ mode = 0 }), { "REPAIR" } },
    { "ELR_vehicle", "setLightbarLightsMode", args1({ mode = 1 }), { "DRIVE" } },
    { "ELR_vehicle", "setLightbarSirenMode", args1({ mode = 0 }), { "REPAIR" } },
    { "ELR_vehicle", "setLightbarSirenMode", args1({ mode = 2 }), { "DRIVE" } },
    { "vro_salvage", "removeVehicle", args1({}), { "MANAGE" } },
    { "RVServer", "enterRV", function(V) return { vehicleId = V.id, vx = V.x, vy = V.y, vz = 0, vscript = "base.carnormal" } end, { "CARGO" } },
}
-- 一律拒絕 F2；沒有 id 的鎖後車廂、發動下面另測
local covered = { ["that_damn_lib.setPartModData"] = true, ["vehicle.setTrunkLocked"] = true }
for _, k in ipairs(CASES) do covered[k[1] .. "." .. k[2]] = true end
local missing = {}
for m, cmds in pairs(CG.RULES) do for c in pairs(cmds) do if not covered[m .. "." .. c] then missing[#missing + 1] = m .. "." .. c end end end
check(#missing == 0, "規則表每一條都有情境（缺：" .. table.concat(missing, ",") .. "）")
local function grant(bits) rp.grants = { { user = "fmem", bits = bits } } end
local function bitsOf(names)
    local n = 0
    for _, a in ipairs(names) do n = n + MVM.ACTIONS[a] end
    return n
end
for _, k in ipairs(CASES) do
    local m, c, mk, need = k[1], k[2], k[3], k[4]
    local label = "CMD:" .. m .. "." .. c
    for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
    rp.grants = {}
    local s = send(ST, m, c, mk(pv, ut))
    local okStranger = s.hit == nil and not s.err and denied(label, "NOT_AUTHORIZED")
    local okOwner = send(OW, m, c, mk(pv, ut)).hit ~= nil
    local okMember
    if need[1] == "MANAGE" then -- MANAGE 不能分享：拿到全部可分享權限的成員照樣擋
        grant(MVM.SHAREABLE_MASK)
        local mn = send(MB, m, c, mk(pv, ut))
        okMember = mn.hit == nil and not mn.err
    else
        grant(bitsOf({ need[1] }))
        okMember = send(MB, m, c, mk(pv, ut)).hit ~= nil
        local others = MVM.SHAREABLE_MASK - bitsOf(need)
        for _, a in ipairs(need) do if a == "PASSENGER" then others = others - MVM.ACTIONS.DRIVE end end -- DRIVE 含 PASSENGER
        grant(others)
        local mn = send(MB, m, c, mk(pv, ut))
        okMember = okMember and mn.hit == nil and not mn.err
    end
    rp.grants = {}
    local okLoose = send(ST, m, c, mk(uv, ut)).hit ~= nil
    check(okStranger and okOwner and okMember and okLoose, label .. " " .. table.concat(need, "/")
        .. "：陌生人被擋（處理器看不到車、不報錯、DENY）、車主與只有該權限的成員放行、缺該權限擋、不受保護照常")
end
nowMs = nowMs + CG.NOTIFY_MS
send(ST, "vehicle", "setHSV", args1({ h = 0, s = 0, v = 0 })(pv))
local hsv = lastOf(ST, "enforcement")
check(hsv and hsv.action == "CMD:vehicle.setHSV" and hsv.need == "REPAIR" and hsv.owner == rp.ownerUser and hsv.owner ~= nil,
    "防火牆拒絕通知帶缺的權限（vehicle.setHSV＝REPAIR）與車主")
do
    local x0 = ST.x
    ST.x = x0 + 50
    local far, farKnown = CG.ownerFor(ST, "NOT_AUTHORIZED", rp.oid), CG.ownerFor(ST, "NOT_AUTHORIZED", rp.oid, pv)
    ST.x = x0
    check(far == nil and farKnown == nil and CG.ownerFor(ST, "NOT_AUTHORIZED", rp.oid) == rp.ownerUser
        and CG.ownerFor(ST, "NOT_AUTHORIZED", rp.oid, pv) == rp.ownerUser and CG.ownerFor(ST, "TOO_FAR", rp.oid) == nil
        and CG.ownerFor(ST, "NOT_AUTHORIZED", nil) == nil, "被擋提示只在人在車旁、而且是權限不足時寫出車主（呼叫端傳車進來也一樣）")
end
grant(MVM.ACTIONS.TOW)
local towImpulse = send(MB, "W900", "moveVehicleImpulse", { vehicle = pv.id }).hit ~= nil
rp.grants = {}
check(towImpulse, "W900.moveVehicleImpulse：只有 TOW 的成員也放行（DRIVE 或 TOW 任一）")
;(function() -- vehicle.setTrunkLocked：沒有車輛 id，處理器用送的人坐的車；鎖後車廂門＝CARGO（同 ISLockVehicleDoor 的 doorAction）
    local L = "CMD:vehicle.setTrunkLocked"
    pv.parts.TrunkDoor.door.locked = true
    local function tl(p, seated, want) -- 回處理器收到的 locked 與有沒有記拒絕
        p.vehicle = seated
        for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
        local args = { locked = want == true }
        send(p, "vehicle", "setTrunkLocked", args)
        p.vehicle = nil
        return args.locked, denied(L)
    end
    grant(bitsOf({ "PASSENGER", "DRIVE" }))
    local l1, d1 = tl(MB, pv)
    pv.parts.TrunkDoor.door.locked = false
    local l1b, d1b = tl(MB, pv, true)
    pv.parts.TrunkDoor.door.locked = true
    check(l1 == true and d1 and l1b == false and d1b,
        "setTrunkLocked：只有搭乘與駕駛的成員坐在車上解或鎖後車廂 → 處理器收到現在的鎖狀態（不變）、記拒絕")
    grant(MVM.ACTIONS.CARGO)
    local l2, d2 = tl(MB, pv)
    rp.grants = {}
    local l3, d3 = tl(OW, pv)
    check(l2 == false and not d2 and l3 == false and not d3, "setTrunkLocked：有 CARGO 的成員與車主照送的值")
    local l4, d4 = tl(ST, uv)
    local l5, d5 = tl(ST, nil)
    check(l4 == false and not d4 and l5 == false and not d5, "setTrunkLocked：沒綁定的車、不在車上照原版")
end)();
;(function() -- vehicle.startEngine（按 W 的原版發動）：沒有參數、用送的人坐的車，在 BaseVehicle.tryStartEngine 判定、記錄、提示
    local L = "DRIVE"
    local function go(p, v, args, hasKey, seat) -- 回原版發動被呼叫幾次、收到的鑰匙值、有沒有記拒絕
        p.vehicle, p.hasKey, v.seats[seat or 0], v.starts, v.started = v, hasKey, p, 0, nil
        for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
        send(p, "vehicle", "startEngine", args)
        p.vehicle, p.hasKey, v.seats[seat or 0] = nil, nil, nil
        return v.starts, v.started, denied(L)
    end
    local function blocked(p, hasKey, args) local n, _, d = go(p, pv, args, hasKey); return n == 0 and d end
    local function runs(p, v, hasKey, want) -- want＝原版應該收到的鑰匙值，沒給就是原樣
        local n, k, d = go(p, v, nil, hasKey)
        if want == nil then want = hasKey end
        return n == 1 and k == want and not d
    end
    rp.grants = {}
    check(blocked(ST, true) and blocked(ST, false), "startEngine：陌生人坐在駕駛座，有沒有鑰匙都發動不了、記拒絕")
    local n = 0
    for _, c in pairs(O.R.denyAgg) do n = n + c end
    local e = lastOf(ST, "enforcement")
    check(n == 1 and e and e.action == "tryStartEngine" and e.need == "DRIVE" and e.owner == rp.ownerUser,
        "startEngine：按一次只記一筆拒絕，提示缺的是 DRIVE、寫出車主")
    check(blocked(ST, true, {}) and blocked(ST, true, { vehicle = uv.id }), "startEngine：帶空參數或別台車的 id 照擋")
    grant(MVM.SHAREABLE_MASK - MVM.ACTIONS.DRIVE)
    check(blocked(MB, true), "startEngine：有其他全部權限、沒有 DRIVE 的成員擋")
    grant(MVM.ACTIONS.DRIVE)
    check(runs(MB, pv, true) and runs(MB, pv, false, true) and runs(OW, pv, true) and runs(OW, pv, false, true),
        "startEngine：有 DRIVE 的成員與車主跑一次原版，沒帶鑰匙也當成有（虛擬鑰匙）")
    SB.VirtualKey = false
    local plain = runs(MB, pv, true) and runs(MB, pv, false) and runs(OW, pv, true) and runs(OW, pv, false)
    SB.VirtualKey = true
    check(plain, "startEngine：沙盒關掉虛擬鑰匙，鑰匙值原樣交給原版")
    rp.grants, rp.publicBits = {}, MVM.ACTIONS.DRIVE
    local pub = runs(ST, pv, true) and runs(ST, pv, false, true)
    rp.publicBits = nil
    check(pub and blocked(ST, true), "startEngine：公開駕駛時任何人可發動（不用鑰匙），收回後立刻擋")
    OW.x, OW.z = OW.x + 50, 2
    local far = runs(OW, pv, true)
    OW.x, OW.z = OW.x - 50, 0
    check(far, "startEngine：不量距離與樓層（目標就是他坐的車）")
    check(runs(ST, uv, true) and runs(ST, uv, false), "startEngine：沒綁定的車照原版")
    rp.lock = "RENT"
    local lk = blocked(OW, true) and denied(L, "RENT_LOCKED")
    rp.lock = nil
    check(lk, "startEngine：租用鎖定時車主也發動不了")
    local AD = player("fadm", 1, 1)
    AD.admin = true
    local a0 = blocked(AD, true)
    O.setOverride(AD, true)
    local function bypasses(f) -- 跑 f 期間寫了幾筆 ADMIN_BYPASS
        local from, c = #logLines, 0
        f()
        for i = from + 1, #logLines do if logLines[i]:find("ADMIN_BYPASS", 1, true) then c = c + 1 end end
        return c
    end
    local function byW(times) -- 越權中的管理員按 W：每次都發動，回記了幾筆
        local all = true
        local c = bypasses(function() for _ = 1, times or 1 do all = runs(AD, pv, true) and all end end)
        return all and c
    end
    local function byN(vkey) -- 按 N（虛擬鑰匙開或關）
        SB.VirtualKey = vkey
        pv.seats[0], pv.starts, AD.vehicle = AD, 0, pv
        local c = bypasses(function()
            intent(AD, "ISStartVehicleEngine", pv)
            stage(A("ISStartVehicleEngine", { character = AD }), "complete")
        end)
        pv.seats[0], AD.vehicle, SB.VirtualKey = nil, nil, true
        return pv.starts == 1 and c
    end
    check(a0 and byW() == 1 and byW(2) == 2 and byN(true) == 1 and byN(false) == 1,
        "startEngine：管理員沒開越權照擋；開了，按 W 與按 N（虛擬鑰匙開或關）都放行、每按一次記一筆 ADMIN_BYPASS")
    check(runs(AD, pv, false), "startEngine：越權的管理員按 W 不給免鑰匙，鑰匙值原樣交給原版")
    pv.starts, pv.seats[0], pv.starting = 0, AD, true
    local again = bypasses(function() pv:tryStartEngine(false) end) == 0 and pv.starts == 1
    for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
    pv.starts, pv.seats[0] = 0, ST
    pv:tryStartEngine(true)
    pv.seats[0], pv.starting = nil, nil
    check(again and pv.starts == 0 and not denied(L), "startEngine：引擎已經在發動時再叫一次照判、不再記（別的 MOD 先發動、原版接著再叫）")
    local coop = player("fow", 1, 1)
    coop.num = 1
    check((go(coop, pv, nil, true)) == 0, "startEngine：分割畫面第 2 位玩家與車主同名也擋") -- 沒有身分，同動作 adapter 不記拒絕
    local n1, _, d1 = go(ST, pv, nil, true, 1)
    check(n1 == 0 and not d1, "startEngine：乘客送的指令原版本來就不理，不記拒絕")
    pv.starts = 0
    pv:tryStartEngine(true)
    check(pv.starts == 1, "沒有駕駛的車（自動駕駛召喚、推進器）發動照常")
    for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
    pv.seats[0], pv.starts = ST, 0
    pv:tryStartEngine(true)
    pv.seats[0] = nil
    check(pv.starts == 0 and denied(L), "別的 MOD 直接發動、駕駛座上的人沒有 DRIVE：擋、記拒絕")
    local realUse, realState = O.canUse, O.state
    O.canUse = function() error("boom") end
    pv.seats[0], pv.starts = OW, 0
    local threw = not pcall(function() pv:tryStartEngine(true) end)
    O.canUse = realUse
    check(threw and pv.starts == 0, "判定出錯：不發動")
    O.state = function() return nil end
    pv:tryStartEngine(true)
    O.state = realState
    pv.seats[0] = nil
    check(pv.starts == 1, "帳本還沒載入：照原版")
    -- 重包：沒被換掉不疊包；被後載的 MOD 包住就再包一層，對方那層留著
    local function reinstall()
        BaseVehicle, __classmetatables = { class = "BaseVehicleClass" }, { BaseVehicleClass = { __index = VEHICLE_METHODS } }
        G.install("recheck")
        BaseVehicle, __classmetatables = nil, nil
    end
    local ours, theirs = VEHICLE_METHODS.tryStartEngine, 0
    local function rewraps(f) -- 跑 f 期間 tryStartEngine 記了幾筆重包
        local from, c = #logLines, 0
        f()
        for i = from + 1, #logLines do
            if logLines[i]:find("ADAPTER_REWRAPPED", 1, true) and logLines[i]:find("tryStartEngine", 1, true) then c = c + 1 end
        end
        return c
    end
    check(rewraps(reinstall) == 0 and VEHICLE_METHODS.tryStartEngine == ours, "tryStartEngine：再裝一次不疊包、不記重包")
    VEHICLE_METHODS.tryStartEngine = function(...) theirs = theirs + 1; return ours(...) end
    check(rewraps(reinstall) == 1 and rewraps(reinstall) == 0, "tryStartEngine：被換掉後重包記一筆，之後沒再被換就不記")
    local r1, r2 = runs(OW, pv, true), blocked(ST, true)
    check(r1 and r2 and theirs == 1, "tryStartEngine：被別的 MOD 包住後重包，對方那層留著，拒絕時不會走到")
    check(byW(2) == 2 and byN(true) == 1 and byN(false) == 1, "tryStartEngine：重包後有兩層，越權每按一次仍只記一筆")
    -- 兩層之間對方的 MOD 收回分享：裡面那層拒絕照記；改靠越權放行時也要記
    VEHICLE_METHODS.tryStartEngine = function(...) rp.grants = {}; return ours(...) end
    reinstall()
    grant(MVM.ACTIONS.DRIVE)
    local n2, _, d2 = go(MB, pv, nil, true)
    rp.grants = { { user = "fadm", bits = MVM.ACTIONS.DRIVE } }
    check(n2 == 0 and d2 and byW() == 1, "tryStartEngine：發動途中失去分享，裡面那層擋下照記拒絕，改靠越權放行照記越權")
    rp.grants = {}
    local fail = false
    VEHICLE_METHODS.tryStartEngine = function(v, k)
        if fail then error("theirs", 0) end
        v.started, v.starts = k, v.starts + 1
    end
    check(byN(true) == 1 and byN(false) == 1, "tryStartEngine：被整個換掉、還沒重包的期間，按 N 的越權照樣有記錄")
    reinstall()
    pv.seats[0], fail = AD, true
    local ok2, err2 = pcall(function() pv:tryStartEngine(true) end)
    pv.seats[0], fail = nil, false
    check(not ok2 and err2 == "theirs" and byW() == 1, "tryStartEngine：發動時丟錯原樣往外丟，下一次按 W 仍記一筆")
    O.setOverride(AD, false)
    VEHICLE_METHODS.tryStartEngine = ours
end)();

-- Project RV Interior：目標是送指令的人所在或身旁的車，加上指令指定的車（上面的通用列只測指定的車）
local RVL = "CMD:RVServer.enterRV"
local function rv(p, beside, id) -- 回處理器會不會動作（args 沒被清空）
    nowMs = nowMs + 2100 -- 避開提示節流（CG.NOTIFY_MS）
    p.useable = beside
    local a = { vehicleId = id, vx = 1, vy = 1, vz = 0, vscript = "base.carnormal" }
    fire("OnClientCommand", "RVServer", "enterRV", p, a)
    p.useable = nil
    return a.vx ~= nil
end
local function enfs(p)
    local n, last = 0, nil
    for _, m in ipairs(outbox[p.name]) do if m.command == "enforcement" then n, last = n + 1, m.payload end end
    return n, last
end
for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
local rvE0 = enfs(ST)
check(not rv(ST, pv, ut.id) and denied(RVL, "NOT_AUTHORIZED"), "RV Interior：陌生人站在受保護車旁、指定別台車：擋、DENY")
local rvE1, rvEnf = enfs(ST)
check(rvE1 == rvE0 + 1 and rvEnf.action == RVL and rvEnf.reason == "NOT_AUTHORIZED", "被擋的人收到一則 enforcement（" .. RVL .. "）")
check(not rv(ST, pv, nil), "陌生人站在受保護車旁、不指定車：擋")
check(not rv(ST, uv, pv.id), "陌生人站在沒綁定的車旁、指定受保護車：擋")
MB.vehicle = pv
grant(MVM.ACTIONS.PASSENGER + MVM.ACTIONS.DRIVE)
check(not rv(MB, nil, nil), "成員坐在受保護車上、只有搭乘與駕駛：擋")
grant(MVM.ACTIONS.CARGO)
check(rv(MB, nil, nil), "只有 CARGO 的成員坐在車上：放行")
MB.vehicle = nil
check(rv(MB, pv, nil), "只有 CARGO 的成員站在車旁：放行")
rp.grants = {}
check(rv(OW, pv, pv.id), "車主站在自己車旁：放行")
for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
check(not rv(OW, pv, pv.id + 0.5) and denied(RVL, "BAD_ID"), "指定的 id 不是整數：BAD_ID")
rp.lock = "RENT"
check(not rv(OW, pv, nil) and denied(RVL, "RENT_LOCKED"), "租用鎖定的車連車主也擋")
rp.lock = nil
for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
local rvUp = { x = 1 }
fire("OnClientCommand", "RVServer", "exitRV", ST, {})
fire("OnClientCommand", "RVServer", "UpdateVehPos", ST, rvUp)
check(rv(ST, uv, ut.id) and rv(ST, nil, nil) and rvUp.x == 1 and not denied("CMD:RVServer"),
    "身旁與指定的車都沒綁定、身旁沒車也沒指定、exitRV／UpdateVehPos：照常、無 DENY")
local rvCanUse, rvJudged = O.canUse, 0
O.canUse = function(...) rvJudged = rvJudged + 1; return rvCanUse(...) end
rv(OW, pv, pv.id)
O.canUse = rvCanUse
check(rvJudged == 1, "身旁的車與指定的車是同一台：只判一次")

out("情境 F2：距離、解析不到、壞 id、出錯、見證鍵、通知、未載入")
for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
OW.x = 40
local far = send(OW, "vehicle", "fixPart", { vehicle = pv.id, part = "Engine", condition = 100 })
check(far.hit == nil and not far.err and denied("CMD:vehicle.fixPart", "TOO_FAR"), "車主在 10 格外：受保護的車拒絕（TOO_FAR）")
check(send(OW, "vehicle", "fixPart", { vehicle = uv.id, part = "Engine" }).hit == uv, "10 格外對不受保護的車：照常")
OW.x, OW.z = 1, 1
check(send(OW, "W900", "toggleFreezer", { vehicle = pv.id, part = "Engine", active = true }).hit == nil, "車主在不同樓層：拒絕")
OW.z = 0
for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
local okNone = pcall(function()
    send(ST, "vehicle", "fixPart", { vehicle = 999, part = "Engine" })
    send(ST, "commonlib", "loadVehicle", {})
    send(ST, "msw", "launchVehicle", { trailer = 999 })
    send(ST, "vehicle", "attachTrailer", { vehicleA = 999 })
end)
check(okNone and not denied("CMD:"), "解析不到的車與缺欄位：不出錯、不拒絕（處理器自己會略過）")
world[1] = uv
local frac = send(OW, "vehicle", "fixPart", { vehicle = 21.5, part = "Engine" })
local str = send(OW, "W900", "applyArmorRepair", { vehicle = "21", part = "Engine", condition = 100 })
check(frac.hit == nil and not frac.err and str.hit == nil and denied("CMD:vehicle.fixPart", "BAD_ID") and denied("CMD:W900.applyArmorRepair", "BAD_ID"),
    "id 不是整數（Java 會截斷成別台車）：連車主也拒絕（BAD_ID）")
world[1] = nil
local saved, prints, rp0 = CG.RULES.W900.toggleFreezer, 0, print
CG.RULES.W900.toggleFreezer = function() error("boom") end
print = function() prints = prints + 1 end
local e1 = send(OW, "W900", "toggleFreezer", { vehicle = uv.id, part = "Engine", active = true })
local e2 = send(OW, "W900", "toggleFreezer", { vehicle = uv.id, part = "Engine", active = true })
print, CG.RULES.W900.toggleFreezer = rp0, saved
check(e1.hit == nil and e2.hit == nil and denied("CMD:W900.toggleFreezer", "GATE_ERROR") and prints == 1,
    "規則出錯：視同拒絕（連不受保護的車也擋），同一種錯誤只記一次 log")
local wk = send(OW, "that_damn_lib", "setPartModData", { _vehicleId = uv.id, part = "Engine", data = { x = 1 } })
local wk2 = send(OW, "that_damn_lib", "setPartModData", { vehicle = pv.id, part = "Engine", data = { MinidoracatVehicleManager = { oid = rp.oid } } })
check(wk.hit == nil and not wk.err and wk2.hit == nil and not wk2.err and denied("CMD:that_damn_lib.setPartModData", "REFUSED")
    and witness(pv).oid == rp.oid, "damnlib setPartModData（改零件 modData，沒有正常呼叫者）：不論車是否受保護、連車主都拒絕")
local nt = send(OW, "vehicle", "setTirePressure", { vehicle = uv.id, part = "Engine", psi = 0 })
check(nt.hit == nil and denied("CMD:vehicle.setTirePressure", "NOT_TIRE"), "setTirePressure 指到非輪胎零件（油箱等）：一律拒絕")
outbox[ST.name] = {}
for k in pairs(CG.R.notified) do CG.R.notified[k] = nil end
send(ST, "vehicle", "fixPart", { vehicle = pv.id, part = "Engine" })
send(ST, "vehicle", "damageWindow", { vehicle = pv.id, part = "DoorFrontLeft" })
local n1 = 0
for _, msg in ipairs(outbox[ST.name]) do if msg.command == "enforcement" then n1 = n1 + 1 end end
nowMs = nowMs + 2100
send(ST, "vehicle", "fixPart", { vehicle = pv.id, part = "Engine" })
local n2 = 0
for _, msg in ipairs(outbox[ST.name]) do if msg.command == "enforcement" then n2 = n2 + 1 end end
check(n1 == 1 and n2 == 2 and lastOf(ST, "enforcement").action == "CMD:vehicle.fixPart" and lastOf(ST, "enforcement").reason == "NOT_AUTHORIZED",
    "拒絕時通知送指令的人（同一人 2 秒內最多一次）")
local launchFar = send(OW, "commonlib", "launchVehicle", { trailer = pv.id, x = pv.x + 40, y = pv.y })
local launchBad = send(OW, "commonlib", "launchVehicle", { trailer = pv.id, x = 0 / 0, y = pv.y })
local launchStr = send(OW, "commonlib", "launchVehicle", { trailer = pv.id, x = "1", y = pv.y })
check(launchFar.hit == nil and launchBad.hit == nil and launchStr.hit == nil and denied("CMD:commonlib.launchVehicle", "BAD_POS")
    and send(ST, "commonlib", "launchVehicle", { trailer = uv.id, x = uv.x + 40, y = uv.y }).hit == uv,
    "Autotsar 卸車座標：受保護時要在拖車 15 格內（NaN、字串也擋）；不受保護照常")
MB.vehicle = pv
grant(MVM.ACTIONS.PASSENGER)
local seatedBulb = send(MB, "commonlib", "bulbSmash", { vehicle = pv.id }).hit ~= nil
local seatedArmor = send(MB, "that_damn_lib", "updatePartConditions", { _vehicleId = pv.id, conditions = { Engine = 1 } }).hit
MB.vehicle = nil
local outsideBulb = send(MB, "commonlib", "bulbSmash", { vehicle = pv.id }).hit
check(seatedBulb and outsideBulb == nil and seatedArmor == nil,
    "坐在車上的 PASSENGER 成員：車內燈放行、不在車上要 SALVAGE；零件耐久（KI5 裝甲同步）一律要 REPAIR")
grant(MVM.ACTIONS.DRIVE)
pv.seats[0] = MB
local ctis = send(MB, "vehicle", "setContainerContentAmount", { vehicle = pv.id, part = "TireFrontLeft", amount = 35 }).hit ~= nil
local ctisOver = send(MB, "vehicle", "setContainerContentAmount", { vehicle = pv.id, part = "TireFrontLeft", amount = 99 }).hit
local ctisFuel = send(MB, "vehicle", "setContainerContentAmount", { vehicle = pv.id, part = "Engine", amount = 0 }).hit
local armor = send(MB, "W900", "applyArmorRepair", { vehicle = pv.id, part = "Engine", condition = 80 }).hit ~= nil
local armorAny = send(MB, "W900", "applyArmorRepair", { vehicle = pv.id, part = "Engine", condition = 100 }).hit
local armorLogic = send(MB, "W900", "applyArmorRepair", { vehicle = pv.id, part = "Battery", condition = 80 }).hit
local armorNone = send(MB, "W900", "applyArmorRepair", { vehicle = pv.id, part = "DoorFrontLeft", condition = 80 }).hit
pv.seats[0], pv.seats[1] = nil, MB
local armorSeat1 = send(MB, "W900", "applyArmorRepair", { vehicle = pv.id, part = "Engine", condition = 80 }).hit
pv.seats[1] = nil
local armorOut = send(MB, "W900", "applyArmorRepair", { vehicle = pv.id, part = "Engine", condition = 80 }).hit
local ctisOut = send(MB, "vehicle", "setContainerContentAmount", { vehicle = pv.id, part = "TireFrontLeft", amount = 35 }).hit
rp.grants = {}
check(ctis and ctisOver == nil and ctisFuel == nil and ctisOut == nil,
    "只有 DRIVE 的駕駛：容量內補胎壓（KI5 CTIS）放行；超過容量、油箱、不在駕駛座都擋")
check(armor and armorAny == nil and armorLogic == nil and armorNone == nil and armorSeat1 == nil and armorOut == nil,
    "只有 DRIVE 的駕駛：W900 裝甲補償只放行 rLib 裝甲零件、耐久等於裝甲表 condition；其他值、其他 logic、沒有裝甲表、非駕駛座、不在車上都要 REPAIR")
-- 乘客的客戶端自動補胎壓（CTIS 每次更新重送）：照樣拒絕、照樣記 DENY，但不提示送的人；減壓、不在車上的人照樣提示
local function toasts(p)
    local n = 0
    for _, msg in ipairs(outbox[p.name] or {}) do if msg.command == "enforcement" then n = n + 1 end end
    return n
end
local function denyCount(label)
    local n = 0
    for key, count in pairs(O.R.denyAgg) do if key:find(label, 1, true) and key:find("fmem", 1, true) then n = n + count end end
    return n
end
local TIRE_UP = { part = "TireFrontLeft", amount = 35 }
grant(MVM.ACTIONS.PASSENGER)
MB.vehicle, pv.seats[1] = pv, MB
nowMs = nowMs + 3000
local q0, d0 = toasts(MB), denyCount("CMD:vehicle.setContainerContentAmount")
local quietUp = send(MB, "vehicle", "setContainerContentAmount", args1(TIRE_UP)(pv)).hit
local quietSame = send(MB, "vehicle", "setContainerContentAmount", { vehicle = pv.id, part = "TireFrontLeft", amount = 30 }).hit -- 等於現值
local quietPsi = send(MB, "vehicle", "setTirePressure", { vehicle = pv.id, part = "TireFrontLeft", psi = 35 }).hit
local q1, d1 = toasts(MB), denyCount("CMD:vehicle.setContainerContentAmount")
local loudDown = send(MB, "vehicle", "setContainerContentAmount", { vehicle = pv.id, part = "TireFrontLeft", amount = 0 }).hit
local q2 = toasts(MB)
nowMs = nowMs + 3000
local loudOver = send(MB, "vehicle", "setContainerContentAmount", { vehicle = pv.id, part = "TireFrontLeft", amount = 99 }).hit -- 超過容量
local q3 = toasts(MB)
MB.vehicle, pv.seats[1] = uv, nil -- 坐在別台車上：不算「坐在這台車上」
nowMs = nowMs + 3000
local loudOut = send(MB, "vehicle", "setContainerContentAmount", args1(TIRE_UP)(pv)).hit
local q4 = toasts(MB)
-- 駕駛座上被拒的人（沒有 DRIVE）與租用鎖定的車上有 REPAIR 的乘客：補胎壓一樣不提示；駕駛放氣照常提示
nowMs = nowMs + 3000
MB.vehicle, pv.seats[0] = pv, MB
local quietDriver = send(MB, "vehicle", "setContainerContentAmount", args1(TIRE_UP)(pv)).hit
local q5 = toasts(MB)
local loudDriverDown = send(MB, "vehicle", "setContainerContentAmount", { vehicle = pv.id, part = "TireFrontLeft", amount = 0 }).hit
local q6 = toasts(MB)
pv.seats[0], pv.seats[1] = nil, MB
grant(MVM.ACTIONS.REPAIR)
local repairUp = send(MB, "vehicle", "setContainerContentAmount", args1(TIRE_UP)(pv)).hit ~= nil
rp.lock = "RENT"
nowMs = nowMs + 3000
local quietLocked = send(MB, "vehicle", "setContainerContentAmount", args1(TIRE_UP)(pv)).hit
local q7, lockedDeny = toasts(MB), denied("CMD:vehicle.setContainerContentAmount", "RENT_LOCKED")
rp.lock = nil
MB.vehicle, pv.seats[1] = nil, nil
rp.grants = {}
check(quietUp == nil and quietSame == nil and quietPsi == nil and d1 == d0 + 2 and q1 == q0,
    "只有 PASSENGER 的乘客：自動補胎壓（到容量內、不低於現值）照樣拒絕、照樣記 DENY，不提示（CTIS 每次更新重送，提示會一直跳）")
check(loudDown == nil and q2 == q0 + 1 and loudOver == nil and q3 == q0 + 2 and loudOut == nil and q4 == q0 + 3,
    "乘客放氣、乘客灌超過容量、坐在別台車上的人補胎壓：拒絕並照常提示")
check(quietDriver == nil and q5 == q4 and loudDriverDown == nil and q6 == q4 + 1,
    "駕駛座上沒有 DRIVE 的人：補胎壓拒絕、不提示；放氣拒絕並提示")
check(repairUp and quietLocked == nil and lockedDeny and q7 == q6,
    "有 REPAIR 的乘客補胎壓放行；車被租用鎖定時拒絕（RENT_LOCKED）、照樣記 DENY、不提示")
-- damnlib 裝甲同步（上車存耐久、車上同步、下車送空的）：照樣拒絕、照樣記 DENY，不提示；不在這台車上又帶耐久值的照常提示
grant(MVM.ACTIONS.PASSENGER)
MB.vehicle, pv.seats[1] = pv, MB
nowMs = nowMs + 3000
local a0, ad0 = toasts(MB), denyCount("CMD:that_damn_lib.")
local armorSave = send(MB, "that_damn_lib", "savePartsCondition", { _vehicleId = pv.id }).hit
local armorSeated = send(MB, "that_damn_lib", "updatePartConditions", { _vehicleId = pv.id, conditions = { Engine = 1 } }).hit
MB.vehicle, pv.seats[1] = nil, nil
local armorExit = send(MB, "that_damn_lib", "updatePartConditions", { _vehicleId = pv.id, conditions = {} }).hit
local a1, ad1 = toasts(MB), denyCount("CMD:that_damn_lib.")
local armorOut = send(MB, "that_damn_lib", "updatePartConditions", { _vehicleId = pv.id, conditions = { Engine = 1 } }).hit
local a2 = toasts(MB)
nowMs = nowMs + 3000
local armorSaveOut = send(MB, "that_damn_lib", "savePartsCondition", { _vehicleId = pv.id }).hit
local a3 = toasts(MB)
MB.vehicle = uv
nowMs = nowMs + 3000
local armorOther = send(MB, "that_damn_lib", "savePartsCondition", { _vehicleId = pv.id }).hit
local a4 = toasts(MB)
MB.vehicle = nil
-- 空的同步只蓋掉「權限不足」的提示：離太遠、id 不是整數照常提示
local mbX = MB.x
grant(MVM.ACTIONS.REPAIR)
MB.x = 40
nowMs = nowMs + 3000
local armorFar = send(MB, "that_damn_lib", "updatePartConditions", { _vehicleId = pv.id, conditions = {} }).hit
local a5, farDeny = toasts(MB), denied("CMD:that_damn_lib.updatePartConditions", "TOO_FAR")
MB.x = mbX
nowMs = nowMs + 3000
local armorFrac = send(MB, "that_damn_lib", "updatePartConditions", { _vehicleId = pv.id + 0.5, conditions = {} }).hit
local a6, fracDeny = toasts(MB), denied("CMD:that_damn_lib.updatePartConditions", "BAD_ID")
rp.grants = {}
check(armorSave == nil and armorSeated == nil and armorExit == nil and ad1 == ad0 + 3 and a1 == a0,
    "只有 PASSENGER 的乘客：damnlib 上車存耐久、車上同步、下車送的空同步照樣拒絕、照樣記 DENY，不提示")
check(armorOut == nil and a2 == a0 + 1 and armorSaveOut == nil and a3 == a0 + 2 and armorOther == nil and a4 == a0 + 3,
    "不在這台車上的人送帶耐久值的同步、存耐久，坐在別台車上的人存耐久：拒絕並照常提示")
check(armorFar == nil and farDeny and a5 == a4 + 1 and armorFrac == nil and fracDeny and a6 == a5 + 1,
    "空的同步離車太遠（TOO_FAR）、id 不是整數（BAD_ID）：拒絕並照常提示")
-- damnlib 補預設零件：目前的處理器就是 ServerPatch 的零件指令驗證時不看權限與距離（擋下的那件會永久缺），不讓停車保全
-- 重記整台、只請它提早補回（換了件由補回改認那個槽）；id 不是整數照樣拒絕。
-- 表在但沒包 silentPartInstall、或處理器已被換掉（包裝沒在用）時照舊要 REPAIR＋附近（上面 CASES 是沒有 ServerPatch 的情況）
;(function()
    local L = "CMD:that_damn_lib.silentPartInstall"
    local function si(p, id)
        for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end
        nowMs = nowMs + 3000
        local t0 = toasts(p)
        local hit = send(p, "that_damn_lib", "silentPartInstall", { _vehicleId = id, part = "Engine", item = "Base.X" }).hit
        return hit, denied(L), toasts(p) - t0
    end
    local touch, touched, soon, soonN = MVM.Parked.touch, {}, MVM.Parked.soon, 0
    MVM.Parked.touch = function(v) touched[#touched + 1] = v; return touch(v) end
    MVM.Parked.soon = function(v) soonN = soonN + (v == pv and 1 or 100); return soon(v) end
    rp.grants = {}
    local wrapper = function() end
    MSP_DamnPartCommandGuard = { wrapper = { silentPartInstall = wrapper } }
    DAMN = { ServerHandlers = { silentPartInstall = wrapper } }
    local nearHit, nearDeny, nearToast = si(ST, pv.id)
    local stX = ST.x
    ST.x = 40
    local farHit, farDeny, farToast = si(ST, pv.id)
    ST.x = stX
    local fracHit, fracDeny = si(ST, pv.id + 0.5)
    check(nearHit == pv and not nearDeny and nearToast == 0 and farHit == pv and not farDeny and farToast == 0
        and #touched == 0 and soonN == 2 and fracHit == nil and fracDeny and denied(L, "BAD_ID"),
        "ServerPatch 驗證在用：陌生人在近處與 10 格外補綁定車的預設零件都放行、不記 DENY、不提示、不 touch 只提早補回；id 不是整數照樣拒絕")
    DAMN.ServerHandlers.silentPartInstall = function() end
    local staleHit, staleDeny = si(ST, pv.id)
    check(staleHit == nil and staleDeny and denied(L, "NOT_AUTHORIZED"),
        "ServerPatch 記著包裝、但目前的處理器被換掉：陌生人照舊被擋（NOT_AUTHORIZED）")
    MSP_DamnPartCommandGuard = { wrapper = {} }
    local noWrapHit, noWrapDeny = si(ST, pv.id)
    MSP_DamnPartCommandGuard, DAMN, MVM.Parked.touch, MVM.Parked.soon = nil, nil, touch, soon
    check(noWrapHit == nil and noWrapDeny and denied(L, "NOT_AUTHORIZED") and soonN == 2,
        "ServerPatch 在但沒包 silentPartInstall：陌生人照舊被擋（NOT_AUTHORIZED）")
end)();
local savedOwn = MVM.Own
MVM.Own = nil
prints = 0
print = function() prints = prints + 1 end
local noLedger = send(ST, "vehicle", "fixPart", { vehicle = pv.id, part = "Engine" })
send(ST, "vehicle", "fixPart", { vehicle = pv.id, part = "Engine" })
print, MVM.Own = rp0, savedOwn
check(noLedger.hit == pv and prints == 1, "所有權系統沒載入：不擋全服，只記一次 log")

out("情境 F3：canUse 與 allowsRecord 一致")
local AD = player("fadm", 1, 1, { admin = true })
local FM = player("ffac", 1, 1)
newFaction("FWolves", "fow", { "ffac" })
cmd(OW, "setFactionShare", { expectedOid = rp.oid, expectedEpoch = rp.epoch, enabled = true, actionBits = MVM.ACTIONS.DRIVE })
grant(MVM.ACTIONS.CARGO + MVM.ACTIONS.TOW)
local qv = tvehicle(25, 205)
local rq = rec(claim(OW, qv).oid)
O.setState(rq, "QUARANTINED", "TEST")
local same, total = true, 0
for round = 1, 2 do
    if round == 2 then O.setOverride(AD, true) end
    for _, actor in ipairs({ OW, ST, MB, FM, AD }) do
        for _, act in ipairs(MVM.ACTION_ORDER) do
            for _, pair in ipairs({ { pv, rp }, { qv, rq } }) do
                total = total + 1
                local a1, r1 = O.canUse(actor, pair[1], act)
                local a2, r2 = O.allowsRecord(actor, pair[2], act)
                if a1 ~= a2 or r1 ~= r2 then same = false end
            end
        end
    end
end
O.setOverride(AD, false)
check(same and total == 180, "車主／陌生人／成員／陣營／管理員（越權開關）× 每種動作 × 一般與隔離紀錄：兩者結果與原因相同")
check(not O.allowsRecord(OW, rp, "NOPE") and select(2, O.allowsRecord(OW, rp, "NOPE")) == "UNKNOWN_ACTION", "未知動作碼：拒絕")
Events.OnClientCommand.Remove(third)
end)();

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
out("情境 F4：拖車裝卸（keyId 延續、在哪台車上、卸車要載著的車的權限、TimedAction 回送）")
boot()
local quota0 = SB.ClaimsPerPlayer
SB.ClaimsPerPlayer = 20
for k in pairs(O.R.keyIdPending) do O.R.keyIdPending[k] = nil end
local function logged(text, from)
    for i = from or 1, #logLines do if logLines[i]:find(text, 1, true) then return true end end
    return false
end
local seen = nil
-- tsarslib／MSW 處理器替身：裝車把被裝車的 keyId 寫到拖車（CommonCommands.lua:511,634）並移除，卸車只回報看到的拖車
local function fakeTow(m, c, _, args)
    if m ~= "commonlib" and m ~= "msw" then return end
    if c == "loadVehicle" and args.trailer and args.vehicle then
        local tr, v = world[args.trailer], world[args.vehicle]
        seen = { c = c, tr = tr }
        if tr and v and not v.removed then
            if m == "commonlib" then tr.keyId = v.keyId end
            v:permanentlyRemove()
        end
    elseif c == "launchVehicle" and args.trailer then
        seen = { c = c, tr = world[args.trailer] }
    end
end
Events.OnClientCommand.Add(fakeTow)
local function send(p, m, c, args)
    nowMs = nowMs + 300
    seen = nil
    fire("OnClientCommand", m, c, p, args)
    return seen
end
local OW, ST, MB = player("tow", 1, 1), player("tstr", 1, 1), player("tmem", 1, 1)
local tr = vehicle(51, 501, 7501, "Base.TestWrecker", 1, 1)
local car = vehicle(52, 502, 7502, "Base.CarNormal", 1, 1)
local rTr, rCar = rec(claim(OW, tr).oid), rec(claim(OW, car).oid)
local s1 = send(ST, "commonlib", "loadVehicle", { trailer = tr.id, vehicle = car.id })
check(s1 == nil and not car.removed and O.R.keyIdPending[rTr.oid] == nil and rCar.carrierSqlId == nil,
    "陌生人裝車被擋：不記 keyId 延續、不記在哪台車上")
local l0 = #logLines + 1
send(OW, "commonlib", "loadVehicle", { trailer = tr.id, vehicle = car.id })
check(car.removed and tr.keyId == 7502 and rCar.removedAtMs ~= nil and rCar.carrierSqlId == 501 and O.R.keyIdPending[rTr.oid] ~= nil,
    "車主裝車：被裝的車移出世界並記下拖車 sqlId，拖車記 keyId 延續")
fire("OnTick")
check(rTr.recordState == "ACTIVE" and rTr.keyIdHint == 7502 and logged("KEYID_TOW", l0) and O.R.keyIdPending[rTr.oid] == nil
    and witness(tr).oid == rTr.oid and O.canUse(OW, tr, "DRIVE") and not O.canUse(ST, tr, "DRIVE"),
    "下一個 tick 觀測拖車：keyId 改成被裝車的（KEYID_TOW），仍受保護，不判 SQLID_RECYCLED")
check(send(ST, "commonlib", "launchVehicle", { trailer = tr.id, x = 2, y = 1 }) == nil, "陌生人從受保護的拖車卸車：擋")
rTr.grants = { { user = "tmem", bits = MVM.ACTIONS.TOW } }
check(send(MB, "commonlib", "launchVehicle", { trailer = tr.id, x = 2, y = 1 }) == nil, "成員只有拖車的 TOW、沒有載著的車的 TOW：擋")
rCar.grants = { { user = "tmem", bits = MVM.ACTIONS.TOW } }
check(send(MB, "commonlib", "launchVehicle", { trailer = tr.id, x = 2, y = 1 }) ~= nil, "兩者都有 TOW：放行")
local back = vehicle(53, 503, 7502, "Base.CarNormal", 2, 1)
rawset(back.parts.Engine.md, "MinidoracatVehicleManager", { oid = rCar.oid, epoch = rCar.epoch })
fire("OnSpawnVehicleEnd", back)
fire("OnTick")
check(rCar.removedAtMs == nil and rCar.sqlIdHint == 503 and rCar.carrierSqlId == nil and #O.carriedBy(tr) == 0,
    "卸下的車依見證接回，清掉在哪台車上")
local car2 = vehicle(54, 504, 7504, "Base.CarNormal", 1, 1)
claim(OW, car2)
send(OW, "commonlib", "loadVehicle", { trailer = tr.id, vehicle = car2.id })
nowMs = nowMs + O.KEYID_TOW_MS + 1
fire("OnTick")
check(rTr.recordState == "ORPHANED", "keyId 延續過期才觀測到：照舊判 SQLID_RECYCLED")
local tr3 = vehicle(55, 505, 7505, "Base.TestWrecker", 1, 1)
local car3 = vehicle(56, 506, 7506, "Base.CarNormal", 1, 1)
local rTr3 = rec(claim(OW, tr3).oid)
send(OW, "commonlib", "loadVehicle", { trailer = tr3.id, vehicle = car3.id })
tr3.keyId = 9999
fire("OnTick")
check(rTr3.recordState == "ORPHANED", "拖車 keyId 變成記下以外的值：不認")
-- Autotsar 拖車只有一格：拖吊零件有物品而且載著受保護紀錄時再裝一台，連車主也擋（CARRIER_FULL，權限與距離通過後才判）。
-- 載的不是受保護的車、或拖吊零件沒有物品（sqlId 對上舊紀錄的空拖車）照原版。Autotsar 裝車 adapter 同一個判定
local trF = vehicle(57, 507, 7507, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "wrecker_Engine", "wrecker_Battery" })
local carF, carF2 = vehicle(58, 508, 7508, "Base.CarNormal", 1, 1), vehicle(59, 509, 7509, "Base.CarNormal", 1, 1)
local rTrF = rec(claim(OW, trF).oid)
claim(OW, carF)
send(OW, "commonlib", "loadVehicle", { trailer = trF.id, vehicle = carF.id })
fire("OnTick")
local wF = trF.parts.ATAVehicleWrecker
wF:setInventoryItem(instanceItem("Base.ATAVehicleWrecker")) -- 替身不放物品：照 exchangePartsVehicleToTrailer 補上（含 scriptName）
wF.md.scriptName = "Base.CarNormal"
check(carF.removed and #O.carriedBy(trF) == 1, "前提：車主把綁定車裝上自己的 Autotsar 拖車")
-- 這個人送 commonlib.loadVehicle 被拒、原因是 reason 的次數（oid＝拒絕時帶的紀錄；nil 不分）
local function denyN(p, reason, oid)
    local pre, n = tostring(O.principal(p)) .. "|CMD:commonlib.loadVehicle|" .. (oid and tostring(oid) .. "|" or ""), 0
    for key, count in pairs(O.R.denyAgg) do
        if key:sub(1, #pre) == pre and key:sub(-#reason - 1) == "|" .. reason then n = n + count end
    end
    return n
end
local function loadDenied(p, reason, oid) return denyN(p, reason, oid) > 0 end
check(send(OW, "commonlib", "loadVehicle", { trailer = trF.id, vehicle = carF2.id }) == nil and not carF2.removed and loadDenied(OW, "CARRIER_FULL"),
    "拖車已載著受保護的車：再裝一台（沒綁定的車）連車主也擋")
check(send(ST, "commonlib", "loadVehicle", { trailer = trF.id, vehicle = carF2.id }) == nil and loadDenied(ST, "NOT_AUTHORIZED", rTrF.oid)
    and not loadDenied(ST, "CARRIER_FULL"), "沒有拖車 TOW 的人先被權限擋下（NOT_AUTHORIZED），看不到 CARRIER_FULL")
check(send(OW, "commonlib", "loadVehicle", { trailer = trF.id + 0.5, vehicle = carF2.id }) == nil and loadDenied(OW, "BAD_ID")
    and not loadDenied(OW, "GATE_ERROR"), "拖車 id 不是整數：BAD_ID，不是防火牆錯誤（GATE_ERROR）")
vclass("ATAISLoadVehicle", { "complete" })
G.install("F4full")
intent(OW, "ATAISLoadVehicle", trF)
local fullA, c0 = A("ATAISLoadVehicle", { character = OW, trailer = trF, vehicle = carF2 }), calls("ATAISLoadVehicle.complete")
check(stage(fullA, "complete") == false and fullA._mvmReason == "CARRIER_FULL" and calls("ATAISLoadVehicle.complete") == c0,
    "Autotsar 裝車 adapter：拖車已載著受保護的車 → 擋，原 complete 不跑")
-- 距離也在 CARRIER_FULL 之前：人離拖車太遠只看到 TOO_FAR（指令與 adapter）
intent(OW, "ATAISLoadVehicle", trF)
local ox, nFar, nFull = OW.x, denyN(OW, "TOO_FAR"), denyN(OW, "CARRIER_FULL")
OW.x = ox + 40
local farRaw = send(OW, "commonlib", "loadVehicle", { trailer = trF.id, vehicle = carF2.id }) == nil and denyN(OW, "TOO_FAR") == nFar + 1
local farA = A("ATAISLoadVehicle", { character = OW, trailer = trF, vehicle = carF2 })
local farAd = stage(farA, "complete") == false and farA._mvmReason == "TOO_FAR"
OW.x = ox
check(farRaw and farAd and denyN(OW, "CARRIER_FULL") == nFull and not carF2.removed,
    "人離拖車太遠：先 TOO_FAR，看不到 CARRIER_FULL（指令與 adapter）")
-- 拖吊零件是 ATA2VehicleWrecker 也一樣（同一台有兩種零件、只有第二種有物品）。拖車紀錄被擋不了的流程結束後（open-issues），
-- 拖車沒綁定、仍載著受保護的車：陌生人對拖車與自己的車都有權限，仍擋（check 不看 guarded）
local trA2 = vehicle(79, 612, 7612, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "ATA2VehicleWrecker" })
local carA2, looseA2 = vehicle(80, 613, 7613, "Base.CarNormal", 1, 1), vehicle(83, 614, 7614, "Base.CarNormal", 1, 1)
local rTrA2 = rec(claim(OW, trA2).oid)
claim(OW, carA2)
send(OW, "commonlib", "loadVehicle", { trailer = trA2.id, vehicle = carA2.id })
fire("OnTick")
trA2.parts.ATA2VehicleWrecker:setInventoryItem(instanceItem("Base.ATA2VehicleWrecker"))
trA2.parts.ATA2VehicleWrecker.md.scriptName = "Base.CarNormal"
O.setState(rTrA2, "RELEASED", "TEST")
check(carA2.removed and O.lookup(trA2) ~= "AUTHORIZED" and #O.carriedBy(trA2) == 1
    and send(ST, "commonlib", "loadVehicle", { trailer = trA2.id, vehicle = looseA2.id }) == nil and not looseA2.removed
    and loadDenied(ST, "CARRIER_FULL"), "ATA2 拖吊零件、拖車紀錄已結束：陌生人往上裝自己的車也擋（CARRIER_FULL）")
local fullB = A("ATAISLoadVehicle", { character = ST, trailer = trA2, vehicle = looseA2 })
check(stage(fullB, "complete") == false and fullB._mvmReason == "CARRIER_FULL" and calls("ATAISLoadVehicle.complete") == c0,
    "Autotsar 裝車 adapter：同上，陌生人也擋")
local trL, looseL = vehicle(60, 510, 7510, "Base.TestWrecker", 1, 1, { "Engine", "ATA2VehicleWrecker" }), vehicle(77, 517, 7517, "Base.CarNormal", 1, 1)
trL.parts.ATA2VehicleWrecker:setInventoryItem(instanceItem("Base.ATA2VehicleWrecker"))
-- 帳本不能寫（RECOVERY）時整台裝車記不了帳（keyId 延續、在哪台拖車上）：拖車或被裝的車有紀錄就擋（RECOVERY_REQUIRED），
-- 恢復後才不會有沒記在拖車上的綁定車；兩台都沒紀錄照原版
local trRc, carRc = vehicle(84, 615, 7615, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker" }), vehicle(85, 616, 7616, "Base.CarNormal", 1, 1)
local looseR = vehicle(86, 617, 7617, "Base.CarNormal", 1, 1)
claim(OW, trRc)
claim(OW, carRc)
intent(OW, "ATAISLoadVehicle", carRc)
intent(OW, "ATAISLoadVehicle", trRc)
O.R.status = "RECOVERY_REQUIRED"
local nRc = denyN(OW, "RECOVERY_REQUIRED")
local rawRc = send(OW, "commonlib", "loadVehicle", { trailer = trRc.id, vehicle = carRc.id }) == nil and not carRc.removed
    and denyN(OW, "RECOVERY_REQUIRED") == nRc + 1
local loadRc = A("ATAISLoadVehicle", { character = OW, trailer = trRc, vehicle = carRc })
local adRc = stage(loadRc, "complete") == false and loadRc._mvmReason == "RECOVERY_REQUIRED"
-- 綁定的拖車裝沒綁定的車也擋：Autotsar 會把拖車 keyId 改成被裝車的，那時記不了延續
local plainRc = vehicle(88, 620, 7620, "Base.CarNormal", 1, 1)
local nTr = denyN(OW, "RECOVERY_REQUIRED")
local rawTr = send(OW, "commonlib", "loadVehicle", { trailer = trRc.id, vehicle = plainRc.id }) == nil and not plainRc.removed
    and trRc.keyId == 7615 and denyN(OW, "RECOVERY_REQUIRED") == nTr + 1
local freeRc = send(ST, "commonlib", "loadVehicle", { trailer = trL.id, vehicle = looseR.id }) ~= nil
-- 換過 sqlId、那時接不回的綁定車（RECOVERY 期間卸下）：O.lookup 認不出，身上有見證就當有綁定
local backRc = vehicle(87, 619, 7619, "Base.CarNormal", 1, 1)
rawset(backRc.parts.Engine.md, "MinidoracatVehicleManager", { oid = rCar.oid, epoch = rCar.epoch })
local nBk = denyN(ST, "RECOVERY_REQUIRED")
local rawBk = send(ST, "commonlib", "loadVehicle", { trailer = trL.id, vehicle = backRc.id }) == nil and not backRc.removed
    and denyN(ST, "RECOVERY_REQUIRED") == nBk + 1
local loadBk = A("ATAISLoadVehicle", { character = ST, trailer = trL, vehicle = backRc })
local adBk = stage(loadBk, "complete") == false and loadBk._mvmReason == "RECOVERY_REQUIRED"
rawset(backRc.parts.Engine.md, "MinidoracatVehicleManager", nil)
O.R.status = "READY"
check(rawRc and adRc and calls("ATAISLoadVehicle.complete") == c0,
    "帳本不能寫（RECOVERY）：車主把綁定車整台裝上自己的拖車也擋（指令與 adapter 都回 RECOVERY_REQUIRED）")
check(freeRc, "帳本不能寫（RECOVERY）：拖車與車都沒紀錄照原版")
check(rawTr, "帳本不能寫（RECOVERY）：綁定的拖車裝沒綁定的車也擋，拖車 keyId 不變")
check(rawBk and adBk and calls("ATAISLoadVehicle.complete") == c0,
    "帳本不能寫（RECOVERY）：換過 sqlId、身上有見證的車（卸下還沒接回）也擋（指令與 adapter）")
check(not MVM.CommandGate.trailerFull(trL) and send(ST, "commonlib", "loadVehicle", { trailer = trL.id, vehicle = looseL.id }) ~= nil,
    "拖車載的不是受保護的車：照原版（不擋）")
-- 載著受保護紀錄的拖車：拖吊零件與載貨零件（wrecker_*）連車主也不能動（CARRIER_PART），判在權限與距離之後，不看拖吊零件有沒有物品；
-- adapter 與原始指令都看。拖車自己的零件、載的不是受保護的車照原版。移除整台載著受保護紀錄的拖車回 CARRIER_NOT_EMPTY
do
    local function cp(p, m, c, args)
        local ok, reason = MVM.CommandGate.decide(MVM.CommandGate.RULES[m][c], m, c, p, args)
        return ok and "ALLOW" or reason
    end
    local function un(p, v, pid)
        if O.lookup(v) == "AUTHORIZED" then intent(p, "ISUninstallVehiclePart", v, pid) end
        local a = A("ISUninstallVehiclePart", { character = p, part = v.parts[pid], vehicle = v })
        return stage(a, "complete"), a._mvmReason
    end
    G.install("F4part")
    local eng = trF.parts.wrecker_Engine
    eng:setInventoryItem(instanceItem("Base.NormalEngine"))
    local u0 = calls("ISUninstallVehiclePart.complete")
    local okW, rW = un(OW, trF, "ATAVehicleWrecker")
    local okE, rE = un(OW, trF, "wrecker_Engine")
    intent(OW, "ISTakeEngineParts", trF, "wrecker_Engine")
    local tk0 = calls("ISTakeEngineParts.complete")
    local tk = A("ISTakeEngineParts", { character = OW, part = eng, vehicle = trF })
    check(okW == false and rW == "CARRIER_PART" and okE == false and rE == "CARRIER_PART" and stage(tk, "complete") == false
        and tk._mvmReason == "CARRIER_PART" and calls("ISUninstallVehiclePart.complete") == u0
        and calls("ISTakeEngineParts.complete") == tk0 and wF:getInventoryItem() ~= nil and eng:getInventoryItem() ~= nil,
        "載著受保護的車：車主拆拖吊零件、載貨零件、拆引擎零件也擋（adapter，CARRIER_PART），原版 complete 不跑")
    local okS, rS = un(ST, trF, "ATAVehicleWrecker")
    check(okS == false and rS == "NOT_AUTHORIZED", "陌生人拆拖吊零件：先判權限（NOT_AUTHORIZED）")
    local okO = un(OW, trF, "Engine")
    local okL = un(ST, trL, "ATA2VehicleWrecker")
    check(okO == true and okL == true and calls("ISUninstallVehiclePart.complete") == u0 + 2,
        "拖車自己的零件、載的不是受保護的車：拆零件照原版")
    local raw = {
        { "commonlib", "uninstallTuning", { vehicle = trF.id, part = "ATAVehicleWrecker" } },
        { "commonlib", "installTuning", { vehicle = trF.id, part = "wrecker_Engine" } },
        { "atatuning2", "uninstallTuning", { vehicle = trF.id, partName = "wrecker_Engine" } },
        { "that_damn_lib", "updatePartConditions", { _vehicleId = trF.id, conditions = { wrecker_Battery = 0 } } },
        { "that_damn_lib", "silentPartInstall", { _vehicleId = trF.id, part = "wrecker_Engine", item = "Base.NormalEngine" } },
        { "W900", "applyArmorRepair", { vehicle = trF.id, part = "wrecker_Battery", condition = 0 } },
        { "rLib", "SetVehicleBattery", { vehicleId = trF.id, partId = "wrecker_Battery" } },
        { "vehicle", "fixPart", { vehicle = trF.id, part = "wrecker_Engine", condition = 100 } },
        { "VRO_vehicle", "doFix", { vehicleId = trF.id, partId = "wrecker_Engine" } },
    }
    local bad = {}
    for _, r in ipairs(raw) do
        local got = cp(OW, r[1], r[2], r[3])
        if got ~= "CARRIER_PART" then bad[#bad + 1] = r[1] .. "." .. r[2] .. "=" .. tostring(got) end
    end
    check(#bad == 0, "載著受保護的車：車主送原始指令動拖吊零件、載貨零件（含表的鍵）也擋（CARRIER_PART） " .. table.concat(bad, " "))
    OW.x = 41
    local farR = cp(OW, "commonlib", "uninstallTuning", { vehicle = trF.id, part = "ATAVehicleWrecker" })
    OW.x = 1
    check(cp(OW, "commonlib", "uninstallTuning", { vehicle = trF.id, part = "Engine" }) == "ALLOW"
        and cp(ST, "commonlib", "uninstallTuning", { vehicle = trF.id, part = "ATAVehicleWrecker" }) == "NOT_AUTHORIZED"
        and farR == "TOO_FAR" and cp(ST, "commonlib", "uninstallTuning", { vehicle = trL.id, part = "ATA2VehicleWrecker" }) == "ALLOW",
        "原始指令：拖車自己的零件放行；陌生人先判權限、站遠先判距離；載的不是受保護的車照原版")
    local item = wF:getInventoryItem()
    wF:setInventoryItem(nil)
    local noItem = cp(OW, "commonlib", "uninstallTuning", { vehicle = trF.id, part = "wrecker_Engine" })
    wF:setInventoryItem(item)
    check(noItem == "CARRIER_PART", "拖吊零件的物品被拿掉後仍擋載貨零件（只看載著受保護紀錄）")
    local okA = un(ST, trA2, "ATA2VehicleWrecker")
    check(cp(ST, "commonlib", "uninstallTuning", { vehicle = trA2.id, part = "ATA2VehicleWrecker" }) == "CARRIER_PART"
        and okA == false, "拖車紀錄結束、仍載著受保護的車：誰都不能動拖吊零件（指令與 adapter）")
    local args = { vehicle = trF.id, part = "wrecker_Engine" }
    fire("OnClientCommand", "commonlib", "uninstallTuning", OW, args)
    check(args.vehicle == nil and args.part == nil, "防火牆拒絕後清掉參數，處理器拿不到車")
    check(cp(OW, "vehicle", "remove", { vehicle = trF.id }) == "CARRIER_NOT_EMPTY"
        and cp(OW, "vro_salvage", "removeVehicle", { vehicle = trF.id }) == "CARRIER_NOT_EMPTY"
        and cp(ST, "vehicle", "remove", { vehicle = trF.id }) == "NOT_AUTHORIZED"
        and cp(ST, "vro_salvage", "removeVehicle", { vehicle = trA2.id }) == "CARRIER_NOT_EMPTY"
        and cp(OW, "vehicle", "remove", { vehicle = trRc.id }) == "ALLOW",
        "移除整台載著受保護紀錄的拖車：連車主也擋（CARRIER_NOT_EMPTY）；陌生人先判權限；空拖車照常")
    check(cp(OW, "vehicle", "remove", { vehicle = 1.5 }) == "BAD_ID", "移除整台車：車輛編號不是整數回 BAD_ID")
    local ra = { vehicle = trF.id }
    fire("OnClientCommand", "vehicle", "remove", OW, ra)
    check(ra.vehicle == -1 and not trF.removed, "移除被拒：車輛編號改成 -1，原版處理器找不到車")
    local FA = player("f4adm", 1, 1, { admin = true })
    O.setOverride(FA, true)
    local adP, adR = cp(FA, "commonlib", "uninstallTuning", { vehicle = trF.id, part = "wrecker_Engine" }), cp(FA, "vehicle", "remove", { vehicle = trF.id })
    local okAd, rAd = un(FA, trF, "wrecker_Engine")
    O.setOverride(FA, false)
    check(adP == "CARRIER_PART" and adR == "CARRIER_NOT_EMPTY" and okAd == false and rAd == "CARRIER_PART",
        "越權的管理員：動載貨零件、移除整台拖車也擋")
    intent(OW, "ISFixVehiclePartAction", trF, "wrecker_Engine")
    local fx = A("ISFixVehiclePartAction", { character = OW, vehiclePart = eng })
    check(stage(fx, "complete") == false and fx._mvmReason == "CARRIER_PART", "修載貨零件（ISFixVehiclePartAction 讀 vehiclePart）也擋")
    check(cp(OW, "atatuning2", "installTuning", { vehicle = trF.id, partName = "Engine", modelName = "wrecker_Heavy" }) == "ALLOW"
        and cp(OW, "that_damn_lib", "updatePartConditions", { _vehicleId = trF.id, conditions = { Engine = 90, wrecker_Nope = 0 } }) == "ALLOW",
        "參數裡 wrecker_ 開頭、但車上沒有這個零件的字串（例：調校的模型名）不擋")
    local idle = vehicle(5907, 59007, 79007, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "wrecker_Engine", "wrecker_Battery" })
    local nCB, realCB = 0, O.carriedBy
    O.carriedBy = function(v) nCB = nCB + 1; return realCB(v) end
    local many = cp(ST, "that_damn_lib", "updatePartConditions",
        { _vehicleId = idle.id, conditions = { wrecker_Engine = 0, wrecker_Battery = 0, ATAVehicleWrecker = 0 } })
    O.carriedBy = realCB
    check(many == "ALLOW" and nCB == 1, "一次點名好幾個載貨零件、拖車沒載受保護的車：只查一次載貨")
    -- 載著受保護車的拖車自己也移出世界（例：收進膠囊），重啟後舊編號回收給別台
    O.mapSet("quotaOverrides", "cpk", 10)
    local PK = player("cpk", 1, 1)
    local pkC = vehicle(5901, 59001, 79001, "Base.CarNormal", 1, 1)
    local pkT = vehicle(5902, 59002, 79002, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "wrecker_Engine" })
    local okC, okT = claim(PK, pkC).ok, claim(PK, pkT).ok
    O.noteLoad(pkT, pkC)
    pkC:permanentlyRemove()
    local was = #O.carriedBy(pkT) == 1
    local rmEmpty = cp(PK, "vehicle", "remove", { vehicle = pkT.id })
    pkT.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
    pkT.parts.ATAVehicleWrecker.md.scriptName = "Base.CarNormal"
    check(rmEmpty == "ALLOW" and cp(PK, "vehicle", "remove", { vehicle = pkT.id }) == "CARRIER_NOT_EMPTY",
        "帳本記著載貨、拖車 MOD 的記號空了（上面沒有車可卸）：移除照常；記號在就擋")
    pkT:permanentlyRemove()
    local reuse = vehicle(5903, 59002, 79003, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "wrecker_Engine" })
    check(okC and okT and was and #O.carriedBy(reuse) == 0 and cp(ST, "vehicle", "remove", { vehicle = reuse.id }) == "ALLOW"
        and cp(ST, "commonlib", "uninstallTuning", { vehicle = reuse.id, part = "wrecker_Engine" }) == "ALLOW",
        "載著受保護車的拖車紀錄也移出世界、舊編號給了別台拖車：那台不算載著，移除與拆零件照常")
    -- 同一台拖車以原編號回來、帳本不能寫（不接回）：三欄位相同，照算載著
    reuse.removed = true
    O.R.status = "RECOVERY_REQUIRED"
    local back = vehicle(5908, 59002, 79002, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "wrecker_Engine" })
    back.parts.ATAVehicleWrecker.md.scriptName = "CarNormal" -- 第一型、物品不見（本版之前被拆）：拖吊零件仍記著那台車
    back.parts.ATAVehicleWrecker.md.keyId = 79001
    local backN, backP = #O.carriedBy(back), cp(ST, "commonlib", "uninstallTuning", { vehicle = back.id, part = "wrecker_Engine" })
    O.R.status = "READY"
    back.removed = true
    check(backN == 1 and backP == "CARRIER_PART", "載貨拖車以原編號回來、帳本不能寫還沒接回（第一型物品不見、記著那台車）：照算載著，載貨零件照擋")
    -- 舊編號給了別台、那台被綁定：解除綁定不被舊貨擋（CARRIER_HAS_CARGO 也只認這台）
    local reuse2 = vehicle(5909, 59002, 79009, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker" })
    local a2 = claim(PK, reuse2)
    local r2 = a2 and a2.ok and rec(a2.oid)
    local un2 = r2 and not O.hasCargo(r2) and cmd(PK, "unclaim", { vehicleId = reuse2.id, expectedOid = r2.oid, expectedEpoch = r2.epoch })
    check(un2 and un2.ok, "舊編號給了別台、那台被綁定：不算載著，解除綁定照常")
    reuse2.removed = true
    -- 舊編號給了車型、keyId 也相同的別台（兩台拖車載過同一台車，keyId 會一樣），那台有自己的紀錄：看拖車自己記的貨
    local twin = vehicle(5910, 59002, 79002, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "wrecker_Engine" })
    local a3 = claim(PK, twin)
    local r3 = a3 and a3.ok and rec(a3.oid)
    local twinN, twinP = #O.carriedBy(twin), cp(PK, "commonlib", "uninstallTuning", { vehicle = twin.id, part = "wrecker_Engine" })
    local un3 = r3 and not O.hasCargo(r3) and cmd(PK, "unclaim", { vehicleId = twin.id, expectedOid = r3.oid, expectedEpoch = r3.epoch })
    check(twinN == 0 and twinP == "ALLOW" and un3 and un3.ok, "舊編號給了三欄位都相同的別台（已卸空）：不算載著，拆零件與解除綁定照常")
    twin.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
    twin.parts.ATAVehicleWrecker.md.scriptName = "Base.CarNormal"
    twin.parts.ATAVehicleWrecker.md.keyId = 79999
    check(#O.carriedBy(twin) == 0, "三欄位相同的別台載著另一台車（記的 keyId 不同）：不算載著這筆")
    twin.parts.ATAVehicleWrecker.md.keyId = 79001
    twin.parts.ATAVehicleWrecker.md.scriptName = "OtherCar"
    local twinOther = #O.carriedBy(twin)
    twin.parts.ATAVehicleWrecker:setInventoryItem(nil)
    twin.parts.ATAVehicleWrecker.md.scriptName = "CarNormal"
    check(twinOther == 0 and #O.carriedBy(twin) == 1,
        "三欄位相同的別台記著同一個 keyId：車型不同不算；車型也同（第一型卸過同一台車，分不出）照算")
    twin.removed = true
    -- 第二型拖吊車卸車只看 scriptName：物品不見了、還記著車型（車還在上面）照擋移除，卸車清掉後照常
    local t2C = vehicle(5911, 59011, 79011, "Base.CarNormal", 1, 1)
    local t2 = vehicle(5912, 59012, 79012, "Base.TestWrecker2", 1, 1, { "Engine", "ATA2VehicleWrecker" })
    local okT2 = claim(PK, t2C).ok and claim(PK, t2).ok
    O.noteLoad(t2, t2C)
    t2C:permanentlyRemove()
    t2.parts.ATA2VehicleWrecker.md.scriptName = "Base.CarNormal"
    local t2X = vehicle(5917, 59017, 79017, "Base.CarNormal", 1, 1)
    local t2Kept, t2Full = cp(PK, "vehicle", "remove", { vehicle = t2.id }), cp(PK, "commonlib", "loadVehicle", { trailer = t2.id, vehicle = t2X.id })
    t2.parts.ATA2VehicleWrecker.md.scriptName = nil
    check(okT2 and t2Kept == "CARRIER_NOT_EMPTY" and t2Full == "CARRIER_FULL" and cp(PK, "vehicle", "remove", { vehicle = t2.id }) == "ALLOW",
        "第二型拖吊車：物品不見了、還記著車型照擋移除與再裝一台；卸車清掉車型後照常")
    t2X.removed = true
    t2.removed = true
    -- 載著受保護車的拖車收進膠囊：紀錄不能結束（回報遺失、管理員釋出都擋）。舊版允許結束，以原編號放回、被重新綁定時，拖車自己記著那台車，照算載著
    local rbC = vehicle(5914, 59014, 79014, "Base.CarNormal", 1, 1)
    local rbT = vehicle(5915, 59015, 79015, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "wrecker_Engine" })
    local cRb, tRb = claim(PK, rbC), claim(PK, rbT)
    O.noteLoad(rbT, rbC)
    rbC:permanentlyRemove()
    rbT:permanentlyRemove()
    local rTo = rec(tRb.oid)
    local lostT, relT = cmd(PK, "reportLost", { expectedOid = tRb.oid }), cmd(FA, "adminRecover", { expectedOid = tRb.oid, op = "RELEASE" })
    check(O.hasCargo(rTo) and lostT.reason == "CARRIER_HAS_CARGO" and relT.reason == "CARRIER_HAS_CARGO" and rTo.recordState == "ACTIVE",
        "收著的拖車載著受保護的車：回報遺失、管理員釋出都擋（CARRIER_HAS_CARGO），紀錄不結束")
    O.setState(rTo, "RELEASED", "TEST")
    -- 舊編號給了車型不同的別台、它也收起來了（拖車紀錄移出世界後才結束）：不算載著，回報遺失與管理員釋出照常（第二台連鑰匙都相同，只差車型）
    local oth1 = vehicle(5918, 59015, 79018, "Base.CarNormal", 1, 1)
    local aO1 = claim(PK, oth1)
    oth1:permanentlyRemove()
    local rO1 = aO1 and aO1.ok and rec(aO1.oid)
    local cargoO1 = rO1 and O.hasCargo(rO1)
    local lostO1 = rO1 and cmd(PK, "reportLost", { expectedOid = rO1.oid })
    O.setState(rO1, "RELEASED", "TEST") -- 同號只剩原本那台：下一台收起來時真的走到接舊貨的比對，下面原本那台再收起來時也接得上
    local oth2 = vehicle(5919, 59015, 79015, "Base.CarNormal", 1, 1)
    local aO2 = claim(PK, oth2)
    oth2:permanentlyRemove()
    local rO2 = aO2 and aO2.ok and rec(aO2.oid)
    local relO2 = rO2 and cmd(FA, "adminRecover", { expectedOid = rO2.oid, op = "RELEASE" })
    check(rO1 and rO1.removedSqlId == 59015 and rO2 and rO2.removedSqlId == 59015 and cargoO1 == false
        and lostO1 and lostO1.ok and relO2 and relO2.ok,
        "舊編號給了車型不同、也收起來的別台：不算載著，回報遺失與管理員釋出照常")
    local rbBack = vehicle(5916, 59015, 79015, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker", "wrecker_Engine" })
    rbBack.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
    rbBack.parts.ATAVehicleWrecker.md.scriptName = "Base.CarNormal"
    rbBack.parts.ATAVehicleWrecker.md.keyId = 79014
    local aRb = claim(PK, rbBack)
    local rRb = aRb and aRb.ok and rec(aRb.oid)
    local unRb = rRb and cmd(PK, "unclaim", { vehicleId = rbBack.id, expectedOid = rRb.oid, expectedEpoch = rRb.epoch })
    check(cRb.ok and tRb.ok and rRb and #O.carriedBy(rbBack) == 1 and O.hasCargo(rRb) and unRb and not unRb.ok
        and cp(PK, "commonlib", "uninstallTuning", { vehicle = rbBack.id, part = "wrecker_Engine" }) == "CARRIER_PART"
        and cp(PK, "vehicle", "remove", { vehicle = rbBack.id }) == "CARRIER_NOT_EMPTY",
        "載貨拖車收著時紀錄結束、以原編號放回又被重新綁定：拖車記著那台車，照算載著（載貨零件、移除、解除綁定都擋）")
    -- 被載車紀錄缺車型（開服重建索引時隔離，仍留在移出世界的清單）：比不了車型，照算載著，不是防火牆錯誤
    local rCRb = rec(cRb.oid)
    rCRb.vehicleScript, rCRb.recordState = nil, "QUARANTINED"
    local qN, qP = #O.carriedBy(rbBack), cp(PK, "commonlib", "uninstallTuning", { vehicle = rbBack.id, part = "wrecker_Engine" })
    rCRb.vehicleScript, rCRb.recordState = "Base.CarNormal", "ACTIVE"
    check(qN == 1 and qP == "CARRIER_PART", "被載車紀錄缺車型（隔離）：比不了車型照算載著，載貨零件照擋（不是 GATE_ERROR）")
    -- 原拖車紀錄缺車型（壞資料）：其餘欄位相同，不當成別台。重新綁定的拖車再收起來時接上舊貨，回報遺失照擋
    rTo.vehicleScript = nil
    local nilN = #O.carriedBy(rbBack)
    rbBack:permanentlyRemove()
    local lostRb = cmd(PK, "reportLost", { expectedOid = rRb.oid })
    check(nilN == 1 and rCRb.carrierOid == rRb.oid and lostRb.reason == "CARRIER_HAS_CARGO" and O.hasCargo(rRb),
        "原拖車紀錄缺車型、其餘相同：照算載著；重新綁定的拖車再收起來時接上舊貨，回報遺失照擋")
    rTo.vehicleScript = "Base.TestWrecker"
    -- 載的是沒綁定的車（拖車 MOD 記號在、帳本沒記）：照原版移除
    local loose = vehicle(5913, 59013, 79013, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker" })
    loose.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
    loose.parts.ATAVehicleWrecker.md.scriptName = "Base.CarNormal"
    check(cp(ST, "vehicle", "remove", { vehicle = loose.id }) == "ALLOW", "拖車載的是沒綁定的車（帳本沒記）：移除照原版")
    loose.removed = true
    local uC = vehicle(5904, 59004, 79004, "Base.CarNormal", 1, 1)
    local uT = vehicle(5905, 59005, 79005, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker" })
    local okU = claim(PK, uC).ok
    O.noteLoad(uT, uC)
    uC:permanentlyRemove()
    uT:permanentlyRemove()
    local plain = vehicle(5906, 59005, 79006, "Base.CarNormal", 1, 1)
    check(okU and #O.carriedBy(plain) == 1 and cp(ST, "vehicle", "remove", { vehicle = plain.id }) == "ALLOW",
        "沒綁定的拖車載著受保護的車移出世界、編號給了一般車：一般車不能載車，移除照常")
    idle.removed, reuse.removed, plain.removed = true, true, true
end
wF:setInventoryItem(nil)
check(send(OW, "commonlib", "loadVehicle", { trailer = trF.id, vehicle = carF2.id }) ~= nil and carF2.removed,
    "拖吊零件沒有物品（紀錄記的拖車編號被別台拖車用了）：照常裝")

out("情境 F5：MSW 公用拖車載著受保護的車")
local mt = vehicle(61, 601, 7601, "Base.SemiTrailerCartrailer", 1, 1)
local car4 = vehicle(62, 602, 7602, "Base.CarNormal", 1, 1)
local rCar4, rMt = rec(claim(OW, car4).oid), rec(claim(OW, mt).oid)
send(OW, "msw", "loadVehicle", { trailer = mt.id, vehicle = car4.id, slot = 1 })
check(car4.removed and rCar4.carrierSqlId == 601 and mt.keyId == 7601, "車主用自己綁定的拖車裝車：記下在哪台車上（MSW 不改拖車 keyId）")
-- 拖車紀錄被擋不了的流程結束（open-issues：sqlId 回收、拖車 keyId 延續逾時等）→ 沒綁定的公用拖車載著受保護的車
O.setState(rMt, "RELEASED", "TEST")
check(O.lookup(mt) ~= "AUTHORIZED" and #O.carriedBy(mt) == 1, "拖車紀錄結束後：拖車沒綁定、仍載著車主的車")
check(send(ST, "msw", "launchVehicle", { trailer = mt.id, slot = 1 }) == nil, "陌生人從公用拖車卸下別人的車：擋")
local mt2 = vehicle(63, 603, 7603, "Base.SemiTrailerCartrailer", 1, 1)
check(send(ST, "msw", "launchVehicle", { trailer = mt2.id, slot = 1 }) ~= nil, "另一台空的公用拖車：照常（只看這台拖車載著的）")
vclass("ATAISLaunchVehicle", { "complete" })
G.install("F5")
local la = A("ATAISLaunchVehicle", { character = ST, trailer = mt, square = GOS.square(2, 1) })
check(stage(la, "complete") == false and calls("ATAISLaunchVehicle.complete") == 0 and la._mvmReason == "NOT_AUTHORIZED",
    "Autotsar 卸車 adapter：拖車不受保護但載著別人的車 → 擋")
check(stage(A("ATAISLaunchVehicle", { character = OW, trailer = mt, square = GOS.square(2, 1) }), "complete") == true
    and send(OW, "msw", "launchVehicle", { trailer = mt.id, slot = 1, x = 2, y = 1 }) ~= nil, "車主卸自己的車：adapter 與指令都放行")
local mt3 = vehicle(64, 604, 7604, "Base.SemiTrailerCartrailer", 1, 1)
local car5b = vehicle(65, 605, 7605, "Base.CarNormal", 1, 1)
claim(OW, car5b); claim(OW, mt3)
send(OW, "msw", "loadVehicle", { trailer = mt3.id, vehicle = car5b.id, slot = 1 })
local outerTr = vehicle(66, 606, 7606, "Base.TestWrecker", 1, 1)
check(#O.carriedBy(mt3) == 1 and send(OW, "commonlib", "loadVehicle", { trailer = outerTr.id, vehicle = mt3.id }) == nil
    and send(OW, "msw", "loadVehicle", { trailer = outerTr.id, vehicle = mt3.id, slot = 1 }) == nil and not mt3.removed,
    "載著受保護紀錄的拖車不能再被裝上另一台拖車（連車主也擋，CARRIER_LOADED）")
local car5c = vehicle(78, 618, 7618, "Base.CarNormal", 1, 1)
claim(OW, car5c)
check(send(OW, "msw", "loadVehicle", { trailer = mt3.id, vehicle = car5c.id, slot = 2 }) ~= nil and car5c.removed and #O.carriedBy(mt3) == 2,
    "MSW 多槽拖車載著受保護的車：再裝到另一格照常（CARRIER_FULL 只管 Autotsar 拖車）")
local cont, ctr = vehicle(67, 607, 7607, "Base.W900Container", 1, 1), vehicle(68, 608, 7608, "Base.SemiTrailerVan", 1, 1)
local rCont = rec(claim(OW, cont).oid)
send(OW, "msw", "loadContainer", { trailer = ctr.id, container = cont.id })
cont:permanentlyRemove() -- MSW 載入貨櫃後移除貨櫃車（MSW_Common_Commands.lua:2254）
local function cmdDenied(label)
    for key in pairs(O.R.denyAgg) do if key:find(label, 1, true) then return true end end
    return false
end
send(ST, "msw", "unloadContainer", { trailer = ctr.id, x = 2, y = 1 })
check(cont.removed and rCont.carrierSqlId == nil and #O.carriedBy(ctr) == 0 and not cmdDenied("CMD:msw.unloadContainer"),
    "W900 貨櫃轉移不記在哪台車上（不會接回），公用貨櫃拖車之後換人卸貨照常")
local farTr = vehicle(69, 609, 7609, "Base.SemiTrailerCartrailer", 40, 1)
send(OW, "msw", "unloadContainer", { trailer = ctr.id, x = 2, y = 1, z = 1 })
check(send(OW, "msw", "launchVehicle", { trailer = farTr.id, slot = 1, x = 40, y = 1 }) ~= nil and not cmdDenied("CMD:msw.unloadContainer"),
    "拖車與貨櫃拖車都沒綁定、沒載受保護的車：不看距離與座標")
OW.x = 30 -- 公用拖車 mt 仍載著車主的 car4（替身卸車不會接回）：人離拖車太遠
send(OW, "msw", "launchVehicle", { trailer = mt.id, slot = 1, x = 2, y = 1 })
local anchorFar = cmdDenied("tow|CMD:msw.launchVehicle||TOO_FAR")
OW.x = 18
local trG, carG = vehicle(70, 610, 7610, "Base.TestWrecker", 1, 1), vehicle(71, 611, 7611, "Base.CarNormal", 18, 1)
claim(OW, carG)
OW.x = 9.5 -- 人離拖車與車都在 10 格內，但車離拖車 17 格
send(OW, "commonlib", "loadVehicle", { trailer = trG.id, vehicle = carG.id })
OW.x = 1
check(#O.carriedBy(mt) >= 1 and anchorFar, "公用拖車載著受保護的車：卸車的人不在拖車附近 → TOO_FAR")
check(carG.removed == false and cmdDenied("tow|CMD:commonlib.loadVehicle||TOO_FAR") and not cmdDenied("CARRIER_UNBOUND"),
    "被裝的車離拖車太遠 → TOO_FAR（拖車沒綁定也先回距離）")

out("情境 F6：TimedAction 回送與 tsarslib 新 adapter")
local savedSend = sendClientCommand
sendClientCommand = function(p, m, c, args) fire("OnClientCommand", m, c, p, args) end -- 伺服器上直接觸發 OnClientCommand
-- 照原版：回送之後 complete 自己再換零件、permanentlyRemove（ATAISLoadVehicle.lua:45-55），回送被擋也擋不住後面
vclass("ATAISLoadVehicle", { "complete" }, { complete = function(a)
    sendClientCommand(a.character, "commonlib", "loadVehicle", { trailer = a.trailer:getId(), vehicle = a.vehicle:getId() })
    a.trailer.keyId = a.vehicle.keyId
    if not a.vehicle.removed then a.vehicle:permanentlyRemove() end
    return true
end })
for _, n in ipairs({ "ISInstallTuningVehiclePart", "ISUninstallTuningVehiclePart", "ATAISAnimatedPartOpen", "ATAISAnimatedPartClose", "ISPaintBus" }) do
    vclass(n, { "complete" })
end
vclass("ISRefuelFromLiqudTanker", { "update", "complete", "serverStop" })
G.install("F6")
local tr5 = vehicle(71, 701, 7701, "Base.TestWrecker", 1, 1)
local car5 = vehicle(72, 702, 7702, "Base.CarNormal", 1, 1)
local rTr5, rCar5 = rec(claim(OW, tr5).oid), rec(claim(OW, car5).oid)
seen = nil
check(stage(A("ATAISLoadVehicle", { character = ST, trailer = tr5, vehicle = car5 }), "complete") == false and seen == nil and not car5.removed,
    "陌生人：adapter 擋下，不會回送")
intent(OW, "ATAISLoadVehicle", car5); intent(OW, "ATAISLoadVehicle", tr5)
seen = nil
check(stage(A("ATAISLoadVehicle", { character = OW, trailer = tr5, vehicle = car5 }), "complete") == true and seen ~= nil and car5.removed
    and rCar5.carrierSqlId == 701, "車主：adapter 放行後 complete 回送的 commonlib 指令也放行（同一人、同一台車）")
fire("OnTick")
check(rTr5.recordState == "ACTIVE" and rTr5.keyIdHint == 7702, "回送路徑的 keyId 延續也成立")
local tr7, car7 = vehicle(75, 705, 7705, "Base.TestWrecker", 1, 1), vehicle(76, 706, 7706, "Base.CarNormal", 1, 1)
claim(OW, tr7); claim(OW, car7)
intent(OW, "ATAISLoadVehicle", car7); intent(OW, "ATAISLoadVehicle", tr7)
OW.x = 30
local farLoad = A("ATAISLoadVehicle", { character = OW, trailer = tr7, vehicle = car7 })
local farOk = stage(farLoad, "complete") == false and farLoad._mvmReason == "TOO_FAR" and not car7.removed and tr7.keyId == 7705
OW.x = 9.5 -- 人離拖車與車都在 10 格內，但車離拖車 17 格
car7.x = 18
intent(OW, "ATAISLoadVehicle", car7); intent(OW, "ATAISLoadVehicle", tr7)
local farCar = A("ATAISLoadVehicle", { character = OW, trailer = tr7, vehicle = car7 })
farOk = farOk and stage(farCar, "complete") == false and farCar._mvmReason == "TOO_FAR" and not car7.removed
car7.x, OW.x = 1, 1
intent(OW, "ATAISLaunchVehicle", tr7)
local farSq = A("ATAISLaunchVehicle", { character = OW, trailer = tr7, square = GOS.square(40, 1) })
check(farOk and stage(farSq, "complete") == false and farSq._mvmReason == "BAD_POS",
    "Autotsar adapter 在原 complete 之前擋距離：人不在拖車與車附近、車離拖車太遠、卸車格離拖車太遠 → 車沒被裝走")
check(stage(A("ATAISLoadVehicle", { character = OW, trailer = outerTr, vehicle = mt3 }), "complete") == false and not mt3.removed,
    "Autotsar 裝車 adapter：載著受保護紀錄的拖車不能被裝上去（CARRIER_LOADED）")
sendClientCommand = savedSend
local tr6 = vehicle(73, 703, 7703, "Base.TestWrecker", 1, 1)
local car6 = vehicle(74, 704, 7704, "Base.CarNormal", 1, 1)
local rTr6, rCar6 = rec(claim(OW, tr6).oid), rec(claim(OW, car6).oid)
intent(OW, "ATAISLoadVehicle", car6); intent(OW, "ATAISLoadVehicle", tr6)
check(stage(A("ATAISLoadVehicle", { character = OW, trailer = tr6, vehicle = car6 }), "complete") == true
    and O.R.keyIdPending[rTr6.oid] ~= nil and O.R.keyIdPending[rTr6.oid].keyId == 7704 and rCar6.carrierSqlId == 703,
    "adapter 放行時自己也記 keyId 延續與在哪台車上（不靠回送）")
local sv = vehicle(81, 801, 7801, "Base.SVU3Car", 1, 1, { "Engine", "Battery", "DoorFrontLeft", "TrunkDoor" })
local lv = vehicle(82, 802, 7802, "Base.CarNormal", 1, 1)
claim(OW, sv)
local function tun(cls, p) return A(cls, { character = p, vehicle = sv, part = sv.parts.Battery }) end
check(stage(tun("ISUninstallTuningVehiclePart", ST), "complete") == false and stage(tun("ISInstallTuningVehiclePart", ST), "complete") == false
    and calls("ISUninstallTuningVehiclePart.complete") == 0 and calls("ISInstallTuningVehiclePart.complete") == 0,
    "陌生人拆／裝受保護車的調校零件：擋（拿不到零件）")
intent(OW, "ISUninstallTuningVehiclePart", sv, "Battery")
check(stage(tun("ISUninstallTuningVehiclePart", OW), "complete") == true and calls("ISUninstallTuningVehiclePart.complete") == 1, "車主拆調校零件：放行")
local function door(cls, p, v, pt) return A(cls, { character = p, vehicle = v, part = pt }) end
check(stage(door("ATAISAnimatedPartOpen", ST, sv, sv.parts.DoorFrontLeft), "complete") == false
    and stage(door("ATAISAnimatedPartClose", ST, sv, sv.parts.TrunkDoor), "complete") == false
    and stage(door("ATAISAnimatedPartOpen", OW, lv, sv.parts.DoorFrontLeft), "complete") == false
    and calls("ATAISAnimatedPartOpen.complete") == 0 and calls("ATAISAnimatedPartClose.complete") == 0,
    "Autotsar 動畫門：陌生人開關受保護車的門擋、a.vehicle 與門所屬車不同擋")
check(stage(A("ISPaintBus", { character = ST, vehicle = sv, skinIndex = 2 }), "complete") == false and calls("ISPaintBus.complete") == 0,
    "陌生人替受保護的車換塗裝：擋")
local tank = A("ISRefuelFromLiqudTanker", { character = ST, vehicle = lv, part = lv.parts.Engine, tank = sv.parts.Battery })
check(stage(tank, "complete") == false and stage(tank, "serverStop") == nil and calls("ISRefuelFromLiqudTanker.complete") == 0
    and calls("ISRefuelFromLiqudTanker.serverStop") == 0, "陌生人從受保護的油罐車抽油：擋（also）")
intent(OW, "ISRefuelFromLiqudTanker", sv)
check(stage(A("ISRefuelFromLiqudTanker", { character = OW, vehicle = lv, part = lv.parts.Engine, tank = sv.parts.Battery }), "complete") == true,
    "車主從自己的油罐車加油給沒綁定的車：放行")
Events.OnClientCommand.Remove(fakeTow)
SB.ClaimsPerPlayer = quota0
end)();

(function()
out("情境 F6b：加油機、油罐車加油與 W900 油罐／水罐拖車的抽注，開始時就看加油權限（FUEL）")
boot()
local quota0 = SB.ClaimsPerPlayer
SB.ClaimsPerPlayer = 20
local OW, ST, FM, RM = player("owner", 1, 1), player("stranger", 1, 1), player("fuelman", 1, 1), player("fixer", 1, 1)
-- 上游的類別（shared/TimedActions/…W900Cistern….lua）：只有兩個容器動作自帶 serverStart；加油機灌罐繼承原版、沒有自己的階段。
-- 假類別每個會改量的階段搬 5 公升（a.flow），看得出原函式有沒有跑
local V2V, TAKE, PUMP, FILL, HYD, GAS = "ISRefuelFromW900Cistern", "ISTakeFluidFromW900Cistern", "ISFillFuelPumpFromW900Cistern",
    "ISFillW900CisternFromFluidContainer", "ISFillW900CisternFromHydrant", "ISRefuelW900CisternFromGasPump"
local CAR, TSAR = "ISRefuelFromGasPump", "ISRefuelFromLiqudTanker" -- 一般車從加油機加油；tsarslib 油罐車加進別的車
local W900 = { V2V, TAKE, PUMP, FILL, HYD, GAS }
local ALL = { V2V, TAKE, PUMP, FILL, HYD, GAS, CAR, TSAR }
local function gas(cls) return cls == GAS or cls == CAR end
local litres, pushed = {}, {} -- 每一邊的量、伺服器推回了哪個零件幾次
local function flow(a) a.flow(5) end
local impl = { update = flow, serverStop = flow, complete = function(a) a.flow(5); return true end }
vclass("ISRefuelFromGasPump", { "update", "complete", "serverStop" }, { update = flow,
    serverStop = function(a) -- 同原版（ISRefuelFromGasPump.lua:61-67）：照進度把兩邊寫成開始時算好的量
        local p = a.netAction:getProgress()
        a.fuelStation:setPipedFuelAmount(math.ceil(a.pumpStart + (a.pumpTarget - a.pumpStart) * p))
        litres[a.part] = math.floor(a.tankStart + (a.tankTarget - a.tankStart) * p)
    end,
    complete = function(a) if a.part == nil then return false end; a.flow(5); return true end })
for _, n in ipairs({ V2V, PUMP, HYD, TSAR }) do vclass(n, { "update", "complete", "serverStop" }, impl) end
for _, n in ipairs({ TAKE, FILL }) do vclass(n, { "serverStart", "update", "complete", "serverStop" }, impl) end
_G[GAS] = setmetatable({ Type = GAS }, { __index = ISRefuelFromGasPump })
G.install("F6b")

local function near(x, y) return math.abs(x - y) < 1e-6 end
local nextId = 9000
-- 拖車 tr（罐 T）與另一邊 o：車（油箱）、容器、加油機、消防栓
local function rig(id, pid)
    nextId = nextId + 1
    local v = vehicle(nextId, nextId, nextId, id, 1, 1, { "Engine", pid })
    function v:transmitPartModData(p) pushed[p] = (pushed[p] or 0) + 1 end
    local part = v.parts[pid]
    litres[part] = 100
    function part:getContainerContentAmount() return litres[self] end
    function part:getContainerCapacity() return 1000 end
    return v, part
end
local function pump()
    local p = { _cls = "IsoObject" }
    litres[p] = 100
    function p:getPipedFuelAmount() return litres[self] end
    function p:setPipedFuelAmount(n) litres[self] = math.max(0, n) end -- 引擎把負數截成 0（IsoObject.java:2647）
    function p:getSquare() return {} end
    return p
end
local function hydrant()
    local h, md = { _cls = "IsoObject" }, { w900HydrantRemainingWater = 100 }
    return h, md
end
local function act(cls, p, tr, T, o)
    local a = A(cls, { character = p, netAction = { forced = 0, progress = 0.5 } })
    function a.netAction:forceComplete() self.forced = self.forced + 1 end
    -- drift：引擎每次都照當下時間重算，第二次起讀到的比較大（Action.java:89-91）
    function a.netAction:getProgress() local p = self.progress; self.progress = p + (self.drift or 0); return p end
    local out = cls ~= FILL and cls ~= HYD and not gas(cls) -- 罐裡的量往外流
    local other
    if cls == V2V or cls == TSAR then
        other = o or select(2, rig("Base.CarNormal", "GasTank"))
        a.part, a.vehicle = other, other.vehicle
        if cls == TSAR then a.tank = T else a.sourcePart, a.sourceVehicle = T, tr end
    elseif cls == PUMP then
        other = o or pump()
        a.sourcePart, a.sourceVehicle, a.fuelPump = T, tr, other
    else
        a.part, a.vehicle = T, tr
        if gas(cls) then other = o or pump(); a.fuelStation, a.pumpStart, a.pumpTarget, a.tankStart, a.tankTarget = other, 100, 92, litres[T], litres[T] + 10
        elseif cls == HYD then
            a.hydrant, other = hydrant()
        else
            other = { syncItemFields = function() end }
            litres[other] = 100
            a.item = other
        end
    end
    a.T, a.other = T, other
    a.flow = function(n)
        if not out then n = -n end
        if gas(cls) then litres[T] = a.tankTarget; return end -- 原版的 complete 只把罐寫成 tankTarget，加油機由本 MOD 在伺服器結算
        litres[T] = litres[T] - n
        if cls == HYD then other.w900HydrantRemainingWater = other.w900HydrantRemainingWater + n else litres[other] = litres[other] + n end
    end
    a.far = function() return cls == HYD and other.w900HydrantRemainingWater or litres[other] end
    return a
end
local function need(a) -- 客戶端 sendIntent 會送的：受保護的主目標帶零件、also 的車不帶
    local spec = MVM.adapterFor(a.Type)
    if spec == nil then return end
    local v, p = spec.vehicleOf(a), spec.partOf(a)
    if O.lookup(v) ~= "NONE" then intent(a.character, a.Type, v, p:getId()) end
    for _, extra in ipairs(spec.also or {}) do intent(a.character, a.Type, extra.vehicleOf(a), nil) end
end
local function start(a) if _G[a.Type].serverStart then stage(a, "serverStart") end end
local function settle() nowMs = nowMs + 2500; fire("OnTick") end

local tr, T = rig("Base.SemiTrailerCistern", "2000TankG")
local wt, W = rig("Base.SemiTrailerCistern", "2000TankW")
local free, F = rig("Base.SemiTrailerCistern", "2000TankG")
local oid = claim(OW, tr).oid
local wid = claim(OW, wt).oid
for _, id in ipairs({ oid, wid }) do
    cmd(OW, "addMember", { expectedOid = id, username = "fuelman", actionBits = MVM.ACTIONS.FUEL })
    cmd(OW, "addMember", { expectedOid = id, username = "fixer", actionBits = MVM.ACTIONS.REPAIR })
end
local function rigOf(cls) if cls == HYD then return wt, W end return tr, T end

for _, cls in ipairs(ALL) do
    local v, P = rigOf(cls)
    -- 陌生人：排入時照樣送 intent；開始就被拒，之後每個階段都不改量；罐的量兩秒後再推一次（太早推會被玩家端最後一次更新蓋掉）
    local a = act(cls, ST, v, P)
    local far0, t0, p0 = a.far(), litres[P], pushed[P] or 0
    need(a); start(a)
    local forced = a.netAction.forced
    local e = lastEnforcement(ST)
    stage(a, "update")
    local done = stage(a, "complete")
    stage(a, "serverStop")
    check(done == false and litres[P] == t0 and a.far() == far0 and calls(cls .. ".serverStart") == 0 and e and e.need == "FUEL" and e.reason == "NOT_AUTHORIZED",
        cls .. "：陌生人每個階段都擋，兩邊的量都不變，提示缺加油權限")
    check(forced == 1 and (pushed[P] or 0) > p0, cls .. "：陌生人開始時就擋下並收掉動作，推回罐的量")
    local p1 = pushed[P]
    nowMs = nowMs + 300
    fire("OnTick")
    local early = pushed[P]
    settle()
    local again = pushed[P]
    settle()
    check(early == p1 and again == p1 + 1 and pushed[P] == again, cls .. "：陌生人被擋，兩秒後再推一次罐的量，只推一次")
    -- 只有別的權限的成員一樣擋
    a = act(cls, RM, v, P); need(a); start(a)
    check(stage(a, "complete") == false and litres[P] == t0, cls .. "：只有維修權限的成員也擋")
    -- 車主與有加油權限的成員：排在別的長動作後面、自己又做很久，intent 都不會過期
    for _, who in ipairs({ OW, FM }) do
        a = act(cls, who, v, P); need(a)
        local before, far = litres[P], a.far()
        nowMs = nowMs + 1800000
        start(a)
        nowMs = nowMs + 400000
        check(stage(a, "complete") == true and litres[P] ~= before and a.far() ~= far and a.netAction.forced == 0,
            cls .. "：" .. who.name .. " 放行，排隊 30 分鐘再做 6 分多鐘都不會因 intent 過期被擋")
        if gas(cls) then check(a.far() == 92 and litres[P] == before + 10, cls .. "：" .. who.name .. " 做完，伺服器把加油機扣到剩下的量") end
    end
    -- intent 比動作晚到（兩者走不同的網路通道）：開始時先不擋、不警告，到了就照常；權限不足的還是開始就擋（上面）
    a = act(cls, OW, v, P); start(a)
    local waited = a._mvmAllow ~= false and a.netAction.forced == 0
    need(a)
    check(waited and stage(a, "complete") == true, cls .. "：intent 晚到照樣放行")
    -- 沒綁定的拖車照原版
    a = act(cls, ST, free, F); start(a)
    local f0 = litres[F]
    check(stage(a, "complete") == true and litres[F] ~= f0, cls .. "：沒綁定的拖車照原樣")
    -- 冒充車主（沒有 intent）
    a = act(cls, OW, v, P); start(a)
    check(stage(a, "complete") == false and a._mvmReason == "ACTOR_MISMATCH", cls .. "：車主自己沒排過的動作擋下")
end

-- 車對車：抽出的拖車與被加油的車都要判
local mine, M = rig("Base.CarNormal", "GasTank")
claim(ST, mine)
local own, N = rig("Base.CarNormal", "GasTank")
claim(OW, own)
local a
for _, cls in ipairs({ V2V, TSAR }) do
    a = act(cls, ST, tr, T, M); need(a); pushed = {}; start(a)
    check(stage(a, "complete") == false and a._mvmReason == "NOT_AUTHORIZED" and (pushed[M] or 0) > 0 and (pushed[T] or 0) > 0,
        cls .. "：從別人的油罐抽進自己的車 → 擋，兩台車的量都推回")
    a = act(cls, OW, tr, T, M); need(a); pushed = {}; start(a)
    check(stage(a, "complete") == false and (pushed[M] or 0) > 0 and (pushed[T] or 0) > 0, cls .. "：自己的油罐加進別人綁定的車 → 擋，兩台車的量都推回")
    G.R.intents = {}
    a = act(cls, OW, tr, T, N); intent(OW, cls, own, "GasTank"); start(a)
    check(stage(a, "complete") == false and a._mvmReason == "ACTOR_MISMATCH", cls .. "：兩台都綁定，少一台的 intent → 擋")
    a = act(cls, OW, tr, T, N); need(a); start(a)
    check(stage(a, "complete") == true, cls .. "：兩台都是自己的 → 放行")
end

-- 做到一半收回權限：已經合法搬完的照算，之後不再動；結束時才算的那幾種整次不算
local function revoke(id, bits) cmd(OW, "addMember", { expectedOid = id, username = "fuelman", actionBits = bits }) end
a = act(TAKE, FM, tr, T); need(a); start(a); stage(a, "update")
local mid, can = litres[T], litres[a.other]
revoke(oid, MVM.ACTIONS.REPAIR)
stage(a, "update"); stage(a, "serverStop")
check(litres[T] == mid and litres[a.other] == can and a.netAction.forced == 1 and stage(a, "complete") == false,
    "抽進容器途中收回權限：停在收回那一刻的量，動作馬上收掉")
revoke(oid, MVM.ACTIONS.FUEL)
for _, cls in ipairs({ V2V, PUMP, GAS, HYD, CAR, TSAR }) do
    local v, P = rigOf(cls)
    local id = cls == HYD and wid or oid
    a = act(cls, FM, v, P); need(a); start(a)
    revoke(id, MVM.ACTIONS.REPAIR)
    local before, far = litres[P], a.far()
    stage(a, "serverStop")
    check(litres[P] == before and a.far() == far and stage(a, "complete") == false, cls .. "：途中收回權限，兩邊都是開始前的量")
    -- 別人這段時間合法用同一台加油機：拒絕這個動作不會動到它
    if cls == PUMP or gas(cls) then
        litres[a.other] = 40
        settle()
        check(litres[a.other] == 40, cls .. "：被擋後不會把加油機改回舊的量")
    end
    revoke(id, MVM.ACTIONS.FUEL)
end

-- 從加油機加油、灌罐（預計 8 單位＝10 公升）：結算時只看兩邊現在的量。{ 加油機現在、罐現在, 結算後加油機、罐, 說明 }。cls 預設灌罐，at＝做到哪個進度取消
local function settleGas(pumpNow, tankNow, used, cls, at)
    litres[T] = 100
    local x = act(cls or GAS, OW, tr, T); need(x); start(x)
    if used then x.pumpTarget, x.tankTarget = 100 - used, 100 + used * 1.25 end
    litres[x.other], litres[T] = pumpNow, tankNow
    if at then x.netAction.progress = at end
    return x, stage(x, at and "serverStop" or "complete")
end
for _, cls in ipairs({ GAS, CAR }) do
    for _, c in ipairs({ { 90, 100, 82, 110, "別人也抽走 10" }, { 8, 100, 0, 110, "剛好夠" }, { 4, 100, 0, 105, "只剩一半" }, { 0, 100, 0, 100, "被抽光" },
        { 92, 110, 84, 120, "別人先灌好同一個罐" }, { 0, 110, 0, 110, "別人先灌好同一個罐、加油機也空了" }, { 100, 995, 96, 1000, "罐快滿了" },
        { 100, 1000, 100, 1000, "罐已經滿了" }, { -1, 100, -1, 100, "加油機從沒通電" } }) do
        local x, r = settleGas(c[1], c[2], nil, cls)
        check(r == true and near(litres[x.other], c[3]) and near(litres[T], c[4]), cls .. "，途中" .. c[5] .. "：兩邊對得上")
    end
    -- 取消：照進度搬，一樣從現在的量加減（原版的取整：油箱捨去、加油機進位）。{ 進度, 加油機現在、罐現在, 結算後加油機、罐, 說明 }
    for _, c in ipairs({ { 0.5, 100, 100, 96, 105, "沒有別人動過" }, { 0.5, 90, 100, 86, 105, "別人抽走 10" }, { 0.5, 2, 100, 0, 102, "只剩 2" },
        { 0.5, 0, 100, 0, 100, "被抽光" }, { 0.5, 92, 110, 88, 115, "別人先灌好同一個罐" }, { 0.5, 100, 998, 99, 1000, "罐快滿了" },
        { 0, 90, 100, 90, 100, "剛開始就取消" }, { 0.7, 90, 100, 85, 107, "除不盡的進度" }, { 0.5, -1, 100, -1, 100, "加油機從沒通電" },
        { 1.5, 100, 100, 92, 110, "超過預計時間才停" },
        { 0.29, 29, 0, 0, 36, "小數誤差不多留 1 單位", 100 }, { 0.94, 43, 0, 6, 47, "小數誤差不少 1 公升", 40 } }) do
        local x = settleGas(c[2], c[3], c[7], cls, c[1])
        check(litres[x.other] == c[4] and litres[T] == c[5], cls .. " 取消，" .. c[6] .. "：兩邊從現在的量加減")
    end
    litres[T] = 100
    local late = act(cls, OW, tr, T); need(late); start(late)
    litres[late.other], litres[T], late.netAction.drift = 96, 995, 0.25
    stage(late, "serverStop")
    check(litres[late.other] == 92 and litres[T] == 1000, cls .. " 取消，讀進度的途中時間往前走：兩邊用同一個進度，加油機不多扣")
end
litres[T] = 100
a = act(GAS, OW, tr, T); need(a); start(a)
a.pumpStart, a.pumpTarget, a.tankTarget, litres[a.other] = -1, 0, 98.75, -1 -- 開始時就沒通電：上游算出來是倒著搬
check(stage(a, "complete") == true and litres[a.other] == -1 and litres[T] == 100, "從加油機灌罐，加油機從開始就沒通電：兩邊都不動")
-- 守恆：罐多的等於加油機少的，罐不會變少也不會超過容量
local held = true
for _, used in ipairs({ 8, 49, 93 }) do -- 49、93：除不盡的分母
    for pumpNow = 0, 12 do
        for tankNow = 980, 1000, 2.5 do
            local x = settleGas(pumpNow, tankNow, used)
            held = held and litres[T] >= tankNow and litres[T] <= 1000 and litres[x.other] >= 0
                and near(pumpNow - litres[x.other], (litres[T] - tankNow) / 1.25)
        end
    end
end
local tight = settleGas(100, 910, 77.6) -- 罐只剩 90 公升＝72 單位，浮點算出 71.99999999999999
held = held and near(litres[T], 1000) and near(litres[tight.other], 28)
check(held, "從加油機灌罐：351 種加油機與罐的量，兩邊完全守恆")
-- 搬的量和預計不同：玩家端可能留著預計的數字，兩秒後再推一次，只推一次；照預計搬完的不推
G.R.resync, pushed[T] = {}, 0
settleGas(4, 100); settle()
local once = pushed[T]
settle(); settleGas(100, 100); settle()
check(once == 1 and pushed[T] == 1, "從加油機灌罐：搬的量比預計少，兩秒後再推一次罐的量")
-- 兩人先後做完同一罐、同一台
litres[T] = 50
local p8 = pump(); litres[p8] = 8
local g1, g2 = act(GAS, OW, tr, T, p8), act(GAS, FM, tr, T, p8)
for _, x in ipairs({ g1, g2 }) do x.pumpStart, x.pumpTarget = 8, 0; need(x); start(x) end
check(stage(g1, "complete") == true and stage(g2, "complete") == true and litres[T] == 60 and litres[p8] == 0, "兩人同時從同一台灌同一罐：後做完的不會把先灌好的蓋掉")
-- 零件已經不在（伺服器重建動作時拿不到）：原版的 complete 回 false，不出錯、不動加油機
a = A(GAS, { character = OW, fuelStation = p8, netAction = {}, flow = function() end })
litres[p8] = 40
local ran, gone = pcall(stage, a, "complete")
check(ran and gone == false and litres[p8] == 40, "從加油機灌罐，零件不見了：照原版回 false、不動加油機")
-- 原函式回 false：加油機不扣
litres[T] = 100
local gasComplete = rawget(_G[GAS], "complete")
_G[GAS].complete = function() return false end
G.install("recheck")
a = act(GAS, OW, tr, T); need(a); start(a)
check(stage(a, "complete") == false and litres[a.other] == 100, "從加油機灌罐，原函式失敗：加油機不扣")
_G[GAS].complete = gasComplete
-- 佇列很長：先排的這一筆不會被後面排的擠掉
a = act(GAS, OW, tr, T); need(a)
for _ = 1, 30 do intent(OW, TAKE, tr, T:getId()) end
start(a)
check(stage(a, "complete") == true, "先排的灌罐後面再排 30 個動作：照樣放行")
G.R.intents = {}
-- 後載 MOD 包住再重包：兩層都判權限，只結算一次
_G[GAS].complete = function(x) return gasComplete(x) end
G.install("recheck")
local x, r = settleGas(4, 100)
check(_G[GAS].complete ~= gasComplete and r == true and litres[x.other] == 0 and litres[T] == 105, "被後載 MOD 包住再重包：只結算一次")
litres[T] = 100
a = act(GAS, ST, tr, T); need(a); start(a)
check(stage(a, "complete") == false and litres[a.other] == 100 and litres[T] == 100, "被後載 MOD 包住再重包：陌生人照樣擋")
_G[GAS].complete = gasComplete

-- 單機：加油機由原版邊做邊寫，不補扣
serverMode = false
a = act(GAS, ST, free, F)
check(stage(a, "complete") == true and litres[a.other] == 100, "單機：做完不另外扣加油機")
serverMode = true

-- 裡層的 MOD 在完成或取消那一步拒絕、把「扣掉的」加回加油機（MinidoracatFixesFor42 的 restorePump）：這時還沒扣，別人同時抽走的不會被補回來
local carComplete, carStop = rawget(_G[CAR], "complete"), rawget(_G[CAR], "serverStop")
local function restore(x, progress)
    local p, from = x.fuelStation, x.pumpStart
    local taken = from - math.ceil(from + (x.pumpTarget - from) * progress)
    if taken > 0 then p:setPipedFuelAmount(math.min(from, p:getPipedFuelAmount() + taken)) end
end
_G[CAR].complete = function(x) restore(x, 1); return false end
local empty = 0 -- 裡層的 MOD 當成「一開始加油機就沒油」的次數（MDFX 的檢查看 pumpStart）
_G[CAR].serverStop = function(x) if x.pumpStart <= 0 then empty = empty + 1 end; restore(x, x.netAction:getProgress()) end
G.install("recheck")
litres[N] = 100
a = act(CAR, OW, own, N); need(a); start(a)
litres[a.other], pushed[N] = 0, 0
stage(a, "serverStop")
check(empty == 0 and litres[a.other] == 0 and litres[N] == 100 and pushed[N] == 1, "一般車加油，途中被別人抽光再取消：裡層的 MOD 不會當成本來就沒油，油箱推回")
for _, st in ipairs({ "complete", "serverStop" }) do
    litres[N] = 100
    a = act(CAR, OW, own, N); need(a); start(a)
    litres[a.other], pushed[N] = 90, 0
    check(not stage(a, st) and litres[a.other] == 90 and litres[N] == 100, "一般車加油，裡層的 MOD 在 " .. st .. " 拒絕：加油機不多不少")
    settle()
    check(st ~= "complete" or pushed[N] == 1, "一般車加油，裡層的 MOD 拒絕：兩秒後再推一次油箱的量")
end
_G[CAR].complete, _G[CAR].serverStop = carComplete, carStop

-- 管理員越權：每個動作每台車只記一筆。intent 晚到不重複記；做到一半分享被收回、改靠越權的也記得到
local AD = player("pumpadm", 1, 1, { admin = true })
O.setOverride(AD, true)
local function bypasses(from)
    local c = 0
    for i = from + 1, #logLines do if logLines[i]:find("ADMIN_BYPASS", 1, true) then c = c + 1 end end
    return c
end
for _, cls in ipairs({ CAR, GAS }) do
    local n0 = #logLines
    a = act(cls, AD, tr, T); start(a); need(a)
    check(stage(a, "complete") == true and bypasses(n0) == 1, cls .. "：越權中的管理員，intent 晚到也只記一筆 ADMIN_BYPASS")
end
cmd(OW, "addMember", { expectedOid = oid, username = "pumpadm", actionBits = MVM.ACTIONS.FUEL })
local n0 = #logLines
a = act(CAR, AD, tr, T); need(a); start(a)
local shared = bypasses(n0)
cmd(OW, "addMember", { expectedOid = oid, username = "pumpadm", actionBits = MVM.ACTIONS.REPAIR })
check(shared == 0 and stage(a, "complete") == true and bypasses(n0) == 1, "一般車加油：做到一半分享被收回、改靠越權放行，記一筆 ADMIN_BYPASS")
O.setOverride(AD, false)
-- 沒裝 W900 與 tsarslib、或上游改了名稱：安靜跳過
for _, n in ipairs(W900) do _G[n] = nil end
_G[TSAR] = nil
check(pcall(G.install, "F6b") and pcall(MVM.guardThirdParty or function() end), "沒裝 W900：安裝不出錯")
SB.ClaimsPerPlayer = quota0
end)();

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
out("情境 F7：綁定的車只能裝上已綁定的載具（CARRIER_UNBOUND）、載著受保護紀錄不能結束拖車紀錄（CARRIER_HAS_CARGO）")
boot()
local quota0 = SB.ClaimsPerPlayer
SB.ClaimsPerPlayer = 20
for k in pairs(MVM.CommandGate.R.notified) do MVM.CommandGate.R.notified[k] = nil end
-- 處理器替身：裝車（整車或貨櫃）就移除被裝的車
local function stand(m, c, _, args)
    if (m ~= "commonlib" and m ~= "msw") or (c ~= "loadVehicle" and c ~= "loadContainer") then return end
    local v = world[args.vehicle or args.container]
    if v and world[args.trailer] and not v.removed then v:permanentlyRemove() end
end
Events.OnClientCommand.Add(stand)
local function send(p, m, c, args) nowMs = nowMs + 2100; fire("OnClientCommand", m, c, p, args) end -- 跨過通知節流
local function denied(text) for key in pairs(O.R.denyAgg) do if key:find(text, 1, true) then return true end end return false end
local function clear() for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end end
local function back(v, r) -- 拖車 MOD 卸車：新 sqlId、零件見證還原 → 接回
    local nv = vehicle(v.id + 50, v.sqlId + 50, v.keyId, v.script, 1, 1)
    rawset(nv.parts.Engine.md, "MinidoracatVehicleManager", { oid = r.oid, epoch = r.epoch })
    O.lookup(nv)
    return nv
end
local OW, ST, AD = player("uow", 1, 1), player("ustr", 1, 1), player("uadm", 1, 1, { admin = true })
cmd(OW, "fleetSubscribe", {}, false)
local function veh(id, script) return vehicle(id, 800 + id, 8800 + id, script, 1, 1) end
local loaded = {}
for i, m in ipairs({ "commonlib", "msw" }) do
    local b = 100 + i * 10
    local c, ut, bt, lc = veh(b + 1, "Base.CarNormal"), veh(b + 2, "Base.TestWrecker"), veh(b + 3, "Base.TestWrecker"), veh(b + 4, "Base.CarNormal")
    local rc, rbt = rec(claim(OW, c).oid), rec(claim(OW, bt).oid)
    local label = "CMD:" .. m .. ".loadVehicle"
    clear()
    send(ST, m, "loadVehicle", { trailer = ut.id, vehicle = c.id, slot = 1 })
    check(not c.removed and denied(label .. "|" .. rc.oid .. "|NOT_AUTHORIZED") and not denied("CARRIER_UNBOUND")
        and lastOf(ST, "enforcement").reason == "NOT_AUTHORIZED",
        label .. "：沒有被裝車 TOW 的陌生人 → 沒綁定的拖車：NOT_AUTHORIZED（不提示綁定拖車）")
    send(OW, m, "loadVehicle", { trailer = ut.id, vehicle = c.id, slot = 1 })
    check(not c.removed and rc.carrierSqlId == nil and denied(label .. "||CARRIER_UNBOUND")
        and lastOf(OW, "enforcement").reason == "CARRIER_UNBOUND", label .. "：車主把綁定的車裝上沒綁定的拖車 → CARRIER_UNBOUND，車沒被移除")
    O.setOverride(AD, true)
    send(AD, m, "loadVehicle", { trailer = ut.id, vehicle = c.id, slot = 1 })
    O.setOverride(AD, false)
    check(not c.removed and lastOf(AD, "enforcement").reason == "CARRIER_UNBOUND", label .. "：管理員開越權也一樣 CARRIER_UNBOUND")
    send(ST, m, "loadVehicle", { trailer = ut.id, vehicle = lc.id, slot = 1 })
    check(lc.removed, label .. "：沒綁定的車裝上沒綁定的拖車照常")
    send(OW, m, "loadVehicle", { trailer = bt.id, vehicle = c.id, slot = 1 })
    check(c.removed and rc.carrierSqlId == bt.sqlId, label .. "：車主裝上已綁定、有 TOW 的拖車 → 放行")
    loaded[m] = { c = c, rc = rc, bt = bt, rbt = rbt }
end
local qd = lastOf(OW, "fleetDelta")
check(qd ~= nil and qd.quotaUsed == O.quotaUsed("uow") and qd.quotaUsed == 4, "車主收到的增量帶目前已用名額（車移出世界仍計入）")
local cont, ctr = veh(131, "Base.W900Container"), veh(132, "Base.SemiTrailerVan")
claim(OW, cont)
send(ST, "msw", "loadContainer", { trailer = ctr.id, container = cont.id })
local contStranger = not cont.removed
send(OW, "msw", "loadContainer", { trailer = ctr.id, container = cont.id })
check(contStranger and cont.removed and not denied("CMD:msw.loadContainer||CARRIER_UNBOUND"),
    "msw.loadContainer 不變：陌生人擋、車主把綁定的貨櫃裝上沒綁定的貨櫃拖車照常")

vclass("ATAISLoadVehicle", { "complete" })
local n0 = calls("ATAISLoadVehicle.complete")
G.install("F7")
local ac, aut, abt, alc = veh(141, "Base.CarNormal"), veh(142, "Base.TestWrecker"), veh(143, "Base.TestWrecker"), veh(144, "Base.CarNormal")
local rac = rec(claim(OW, ac).oid)
claim(OW, abt)
local function loadA(p, tr, v) return A("ATAISLoadVehicle", { character = p, trailer = tr, vehicle = v }) end
local la = loadA(ST, aut, ac)
check(stage(la, "complete") == false and la._mvmReason == "NOT_AUTHORIZED" and calls("ATAISLoadVehicle.complete") == n0,
    "Autotsar adapter：陌生人 → 沒綁定的拖吊車：NOT_AUTHORIZED")
intent(OW, "ATAISLoadVehicle", ac)
la = loadA(OW, aut, ac)
check(stage(la, "complete") == false and la._mvmReason == "CARRIER_UNBOUND" and lastEnforcement(OW).reason == "CARRIER_UNBOUND"
    and calls("ATAISLoadVehicle.complete") == n0 and rac.carrierSqlId == nil, "Autotsar adapter：車主 → 沒綁定的拖吊車：CARRIER_UNBOUND，原 complete 沒跑")
O.setOverride(AD, true)
intent(AD, "ATAISLoadVehicle", ac)
la = loadA(AD, aut, ac)
local adminWhy = stage(la, "complete") == false and la._mvmReason
O.setOverride(AD, false)
check(adminWhy == "CARRIER_UNBOUND", "Autotsar adapter：管理員開越權也 CARRIER_UNBOUND")
check(stage(loadA(ST, aut, alc), "complete") == true, "Autotsar adapter：沒綁定的車 → 沒綁定的拖吊車照常")
intent(OW, "ATAISLoadVehicle", ac); intent(OW, "ATAISLoadVehicle", abt)
local okA = stage(loadA(OW, abt, ac), "complete") == true
ac:permanentlyRemove()
check(okA and ac.removed and rac.carrierSqlId == abt.sqlId, "Autotsar adapter：車主 → 已綁定的拖吊車放行（車移出世界時記下在哪台拖車上）")

local L = loaded.commonlib
local function unclaimBt(r) return cmd(OW, "unclaim", { vehicleId = L.bt.id, expectedOid = r.oid, expectedEpoch = r.epoch }) end
check(unclaimBt(L.rbt).reason == "CARRIER_HAS_CARGO" and L.rbt.recordState == "ACTIVE" and witness(L.bt) ~= nil,
    "解除綁定：拖車載著受保護紀錄 → CARRIER_HAS_CARGO，紀錄與見證不動")
check(cmd(OW, "reportLost", { expectedOid = L.rbt.oid }).reason == "CARRIER_HAS_CARGO" and L.rbt.recordState == "ACTIVE",
    "回報遺失：載著受保護紀錄 → CARRIER_HAS_CARGO")
check(cmd(AD, "adminRecover", { expectedOid = L.rbt.oid, op = "RELEASE" }).reason == "CARRIER_HAS_CARGO" and L.rbt.recordState == "ACTIVE",
    "管理員釋出：載著受保護紀錄 → CARRIER_HAS_CARGO（開越權卸下再釋出）")
O.beginRelease(L.rbt, "REPORT_LOST")
nowMs = nowMs + 25 * 3600000
O.maintain(true, nil)
check(L.rbt.recordState == "PENDING_RELEASE", "待釋放到期但仍載著受保護紀錄：先不結束")
back(L.c, L.rc)
O.maintain(true, nil)
check(L.rc.removedAtMs == nil and L.rbt.recordState == "RELEASED", "卸下（接回）之後：待釋放到期照常結束")
local M = loaded.msw
check(cmd(OW, "unclaim", { vehicleId = M.bt.id, expectedOid = M.rbt.oid, expectedEpoch = M.rbt.epoch }).reason == "CARRIER_HAS_CARGO",
    "MSW 拖車載著受保護紀錄：解除綁定被拒")
back(M.c, M.rc)
check(cmd(OW, "unclaim", { vehicleId = M.bt.id, expectedOid = M.rbt.oid, expectedEpoch = M.rbt.epoch }).ok and M.rbt.recordState == "RELEASED",
    "卸下之後：解除綁定成功")
-- 閒置釋放遇到載著自己車的拖車：被載的車先解除，拖車在仍載著受保護紀錄時不放，下一輪再放
local c9, bt9 = veh(151, "Base.CarNormal"), veh(153, "Base.TestWrecker")
local rc9, rbt9 = rec(claim(OW, c9).oid), rec(claim(OW, bt9).oid)
send(OW, "msw", "loadVehicle", { trailer = bt9.id, vehicle = c9.id, slot = 1 })
SB.InactivityReleaseDays = 1
O.state().ownerActivity.uow.lastSuccessfulLoginAtMs = nowMs - 2 * 86400000
O.state().lastMaintAtMs = nowMs - 60000
O.maintain(true, nil)
local carrierFirst = rbt9.recordState == "RELEASED" and rc9.recordState ~= "RELEASED"
nowMs = nowMs + 60000
O.maintain(true, nil)
check(c9.removed and rc9.carrierSqlId == nil and not carrierFirst and rc9.recordState == "RELEASED" and rbt9.recordState == "RELEASED",
    "閒置釋放：被載的車先解除，拖車不會在仍載著受保護紀錄時被放")
SB.InactivityReleaseDays = 0
Events.OnClientCommand.Remove(stand)
SB.ClaimsPerPlayer = quota0
end)(); -- 分號：下一個情境也是 IIFE

(function() -- 主 chunk 區域變數已滿 200：本情境用自己的函式作用域
out("情境 F8：距離量到車身（半掛拖車在牽引車駕駛座掛／卸、自動脫鉤、燈號同步；站在長拖車側邊解除與綁定）")
boot()
for k in pairs(MVM.CommandGate.R.notified) do MVM.CommandGate.R.notified[k] = nil end
-- 原版與 rLib 處理器的替身：收到的參數（防火牆拒絕時 id 欄位已改成 -1）
local seen = nil
local function stand(m, _, _, args) if m == "vehicle" or m == "rLib" then seen = args end end
Events.OnClientCommand.Add(stand)
local function send(p, m, c, args) nowMs = nowMs + 2100; seen = nil; fire("OnClientCommand", m, c, p, args); return seen or {} end
local function denied(text) for key in pairs(O.R.denyAgg) do if key:find(text, 1, true) then return true end end return false end
local function clear() for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end end
-- 依腳本（含模型縮放與偏移）擺玩家回報的 W900＋貨櫃拖車，兩台車頭朝 +y、大栓對準第五輪：
-- W900（×1.14）車身 6.82×1.90、駕駛座在原點前 1.26（側邊 0.36）、第五輪在原點後 2.24；
-- 貨櫃拖車（×1.3）車身 11.04×2.32、centerOfMassOffset z 3.09（原點在車身後段）、大栓在原點前 7.73
local tk = vehicle(91, 9101, 9901, "Base.SemiTruck", 100, 100)
tk.ext = { x = 1.90, z = 6.82 }
local tr = vehicle(92, 9102, 9902, "Base.SemiTrailerContainer", 100, 100 - 2.24 - 7.73)
tr.ext, tr.com = { x = 2.32, z = 11.04 }, { x = 0, z = 3.09 }
local side = 100 + 2.32 / 2 -- 拖車右側車身
local OW = player("sow", side + 1, tr.y) -- 拖車原點旁：舊判定也在綁定距離內，防火牆的斷言不依賴綁定距離
local r = rec(claim(OW, tr).oid)
OW.x, OW.y, OW.vehicle, tk.seats[0] = 100.36, 101.26, tk, OW -- W900 駕駛座：離拖車原點 11.2 格、離車身 2.6 格
local function attach(p)
    return send(p, "vehicle", "attachTrailer", { vehicleA = tk.id, vehicleB = tr.id, attachmentA = "trailerTruck", attachmentB = "trailerTruck" })
end
clear()
local a1 = attach(OW)
check(a1.vehicleA == tk.id and a1.vehicleB == tr.id and not denied("TOO_FAR"),
    "駕駛座掛上綁定的貨櫃拖車（tsarslib 駕駛座選單；離拖車原點 11.2 格、離車身 2.6 格）：放行")
tk.towing, tr.towedBy = tr, tk
local d1 = send(OW, "vehicle", "detachTrailer", { vehicle = tk.id })
local d2 = send(OW, "vehicle", "detachTrailerSpontaneous", { vehicle = tk.id })
local l1 = send(OW, "rLib", "SetVehicleHeadlights", { vehicleId = tr.id, set = true })
check(d1.vehicle == tk.id and d2.vehicle == tk.id and l1.vehicleId == tr.id and not denied("TOO_FAR"),
    "駕駛座卸下拖車、引擎自動脫鉤（送的人是駕駛）、拖車燈號同步：放行")
;(function() -- 拖車車燈：坐在正拖著它的車上就不看距離與樓層；權限照查，其他情況照舊要在 10 格內（卡 #636）
    local MB, ST = player("smem", 100, 101), player("sstr", 100, 101)
    local car, tk2 = vehicle(95, 9501, 9905, "Base.CarNormal", 100, 104), vehicle(96, 9601, 9906, "Base.SemiTruck", 100, 108)
    local function sync(p, seated, command, extra) -- 回處理器看不看得到拖車、被擋的原因
        clear()
        p.vehicle = seated
        local a = { vehicleId = tr.id }
        for k, x in pairs(extra or { set = true }) do a[k] = x end
        local got = send(p, "rLib", command or "SetVehicleHeadlights", a)
        p.vehicle = nil
        return got.vehicleId == tr.id, denied("NOT_AUTHORIZED") and "NOT_AUTHORIZED" or denied("TOO_FAR") and "TOO_FAR" or nil
    end
    local function allowed(...) local ok, why = sync(...); return ok and why == nil end
    local function refused(reason, ...) local ok, why = sync(...); return not ok and why == reason end
    check(allowed(OW, nil), "拖車燈號同步：車主不在車上、離拖車車身 10 格內 → 照舊放行")
    local y0 = tr.y
    tr.y = y0 - 30 -- 伺服器上的拖車還留在 30 格外
    check(allowed(OW, tk), "拖車燈號同步：車主坐在正拖著它的車上、伺服器上的拖車在 30 格外 → 放行")
    r.grants = { { user = "smem", bits = MVM.ACTIONS.TOW } }
    check(allowed(MB, tk), "拖車燈號同步：只有「拖吊」權限的成員坐在同一台車上 → 放行")
    r.grants = { { user = "smem", bits = MVM.SHAREABLE_MASK - MVM.ACTIONS.TOW } }
    check(refused("NOT_AUTHORIZED", MB, tk) and refused("NOT_AUTHORIZED", ST, tk),
        "拖車燈號同步：坐在正拖著它的車上，但缺「拖吊」權限的成員、陌生人 → 照舊擋（NOT_AUTHORIZED）")
    check(refused("TOO_FAR", OW, nil), "拖車燈號同步：車主不在車上、離拖車 30 格 → 照舊擋（TOO_FAR）")
    check(refused("TOO_FAR", OW, car), "拖車燈號同步：車主坐在別台車上 → 照舊擋（TOO_FAR）")
    check(refused("TOO_FAR", OW, tk, "SetVehicleBattery", { battery = 0.5 }), "拖車電瓶同步：坐在正拖著它的車上、30 格外 → 照舊擋（TOO_FAR）")
    tk.towing, tr.towedBy = nil, nil
    check(refused("TOO_FAR", OW, tk), "拖車燈號同步：車主坐的車沒有拖著它 → 照舊擋（TOO_FAR）")
    check(refused("TOO_FAR", OW, nil), "拖車燈號同步：車主不在車上、也沒有車拖著它 → 照舊擋（TOO_FAR）")
    tk2.towing, tr.towedBy = tr, tk2
    check(refused("TOO_FAR", OW, tk) and allowed(OW, tk2), "拖車燈號同步：拖著它的是另一台車 → 坐在原來那台擋（TOO_FAR）、坐在拖著它的那台放行")
    tk2.towing, tk.towing, tr.towedBy, tr.y, r.grants = nil, tr, tk, y0, {}
    OW.z = -1
    check(allowed(OW, tk) and refused("TOO_FAR", OW, car), "拖車燈號同步：樓層對不上時，坐在正拖著它的車上放行、坐在別台車上照舊擋")
    OW.z = 0
    clear()
    check(send(OW, "rLib", "SetVehicleHeadlights", { vehicleId = tr.id + 0.5, set = true }).vehicleId == -1 and denied("BAD_ID"),
        "拖車燈號同步：id 不是整數照舊擋（BAD_ID）、處理器收到 -1")
    world[95], world[96] = nil, nil
end)()
tk.towing, tr.towedBy, OW.vehicle, tk.seats[0] = nil, nil, nil, nil
clear()
OW.x, OW.y = side + 10.3, tr.y + 3
local a2 = attach(OW)
OW.x = side + 9.8
local a3 = attach(OW)
check(a2.vehicleA == -1 and denied("CMD:vehicle.attachTrailer") and denied("TOO_FAR") and a3.vehicleA == tk.id,
    "距離門檻量到車身：拖車側邊 10.3 格拒絕（TOO_FAR）、9.8 格放行（離拖車原點約 11.4 格）")
OW.x, OW.y = side + 4, tr.y + 7 -- 拖車前段側邊
local u1 = cmd(OW, "unclaim", { vehicleId = tr.id, expectedOid = r.oid, expectedEpoch = r.epoch })
OW.x = side + 1.5
local u2 = cmd(OW, "unclaim", { vehicleId = tr.id, expectedOid = r.oid, expectedEpoch = r.epoch })
local c2 = claim(OW, tr)
check(u1 and u1.reason == "TOO_FAR" and u2 and u2.ok == true and r.recordState == "RELEASED" and c2 and c2.ok == true,
    "綁定距離量到車身：拖車前段側邊離車身 4 格解除被拒（TOO_FAR）、1.5 格（離原點約 7.5 格）解除與重新綁定都成功")
-- 車隊視窗：見證失效時找身邊同車型的車（F.findLoaded）用同一個距離
local realSP, realProj = getSpecificPlayer, MVM.clientProjection
getSpecificPlayer = function() return OW end
MVM.clientProjection = function() return nil end
local found = MVM.FleetUI.findLoaded({ oid = "stale", state = "WITNESS_STALE", script = "Base.SemiTrailerContainer" })
OW.x = side + 4
local none = MVM.FleetUI.findLoaded({ oid = "stale", state = "WITNESS_STALE", script = "Base.SemiTrailerContainer" })
getSpecificPlayer, MVM.clientProjection = realSP, realProj
check(found == tr and none == nil, "車隊視窗（見證失效）找身邊的同型拖車：站在拖車前段側邊 1.5 格找得到、4 格找不到")
Events.OnClientCommand.Remove(stand)
end)(); -- 分號：下一個情境也是 IIFE

(function()
out("情境 F9：車的 getZ() 是物理高度（公尺）時樓層看所在格子（防火牆、裝車、Autotsar 裝車 adapter、綁定距離）")
boot()
local seen = nil
local function stand(m, _, _, args) if m == "vehicle" or m == "commonlib" then seen = args end end
Events.OnClientCommand.Add(stand)
local function send(p, m, c, args) nowMs = nowMs + 2100; seen = nil; fire("OnClientCommand", m, c, p, args); return seen or {} end
local function denied(...) local need = { ... }
    for key in pairs(O.R.denyAgg) do
        local all = true
        for _, text in ipairs(need) do if not key:find(text, 1, true) then all = false end end
        if all then return true end
    end
    return false
end
local function clear() for key in pairs(O.R.denyAgg) do O.R.denyAgg[key] = nil end end
local OW = player("fzow", 300, 301)
local car = vehicle(94, 9401, 9904, "Base.CarNormal", 300, 300)
local tr = vehicle(95, 9501, 9905, "Base.TrailerWrecker", 303, 300)
local loose = vehicle(96, 9601, 9906, "Base.CarNormal", 306, 300)
local r = rec(claim(OW, car).oid)
OW.x = 303
check(claim(OW, tr).ok == true, "前置：綁定拖車")
OW.x = 300
-- 二樓（樓層 1）：movingSq 是 1，getZ() 可能是 2.43～2.67；三樓是 5.0～5.09
local function at(v, floor, z) v.floor, v.z = floor, z end
local function fix() return send(OW, "vehicle", "fixPart", { vehicle = car.id, part = "Engine", condition = 100 }).vehicle == car.id end
OW.z = 1; at(car, 1, 2.55)
local f1 = fix()
OW.z = 2; at(car, 2, 5.05)
local f2 = fix()
clear()
at(car, 1, 2.55)
local f3 = fix()
OW.z = 0
local f4 = fix()
check(f1 and f2 and not f3 and not f4 and denied("TOO_FAR"),
    "防火牆：車的 getZ() 是 2.55（二樓）、5.05（三樓）時照 movingSq 的樓層放行；車主差一層（站三樓、一樓）拒絕（TOO_FAR）")
-- 物理高度剛好是整數：三樓 5.0、13 樓以上被 setZ 截成 31
OW.z = 2; at(car, 2, 5.0)
local i1 = fix()
OW.z = 13; at(car, 13, 31)
local i2 = fix()
OW.z = 5; at(car, 2, 5.0)
local i3 = fix()
check(i1 and i2 and not i3, "物理高度剛好是整數（三樓 5.0、13 樓截成 31）：照 movingSq 放行，站在第 5 層的人拒絕")
car.noSquare = true
OW.z = 1; at(car, nil, 1.4)
local n1 = fix()
OW.z = 0
local n2 = fix()
check(n1 and not n2, "車沒有 movingSq（移出世界）：退回 getZ() 取整，同層放行、差一層拒絕")
-- 區塊剛載入、還沒跑 postupdate：沒有 movingSq、current 是 0 樓那格，getZ() 是讀檔的樓層
car.loading = true
OW.z = 1; at(car, nil, 1)
local w1 = fix()
OW.z = 0
local w2 = fix()
car.noSquare, car.loading = nil, nil
check(w1 and not w2, "區塊剛載入（沒有 movingSq、current 是 0 樓、getZ() 1）：照 getZ()，二樓車主放行、一樓拒絕")
-- 裝車：被裝的車的位置也看格子（CG.within 的 z 傳 CG.floor）
OW.x, OW.y, OW.z = 303, 301, 1
local function loadCmd() return send(OW, "commonlib", "loadVehicle", { trailer = tr.id, vehicle = loose.id }).trailer == tr.id end
local spec = nil
for _, s in ipairs(MVM.ADAPTERS) do if s.class == "ATAISLoadVehicle" then spec = s end end
local function adapt() return spec.check({ character = OW, trailer = tr, vehicle = loose }, true) end
local function both() return loadCmd() and adapt() == nil end
at(tr, 1, 1); at(loose, 1, 2.55)
local l1 = both()
at(tr, 1, 2.43); at(loose, 1, 1)
local l2 = both()
at(loose, 1, 2.55)
local l3 = both()
clear()
at(loose, 2, 2)
local l4, a4 = loadCmd(), adapt()
check(l1 and l2 and l3 and not l4 and a4 == "TOO_FAR" and denied("CMD:commonlib.loadVehicle", "|TOO_FAR"),
    "裝車（commonlib.loadVehicle 與 ATAISLoadVehicle adapter）：拖車或被裝的車 getZ() 是公尺時照格子放行，被裝的車在上一層拒絕（TOO_FAR）")
-- 綁定距離（Server.lua near）
OW.x, OW.y, OW.z = 300, 301, 2
at(car, 1, 2.55)
local u1 = cmd(OW, "unclaim", { vehicleId = car.id, expectedOid = r.oid, expectedEpoch = r.epoch })
OW.z = 1
local u2 = cmd(OW, "unclaim", { vehicleId = car.id, expectedOid = r.oid, expectedEpoch = r.epoch })
check(u1 and u1.reason == "TOO_FAR" and u2 and u2.ok == true and r.recordState == "RELEASED",
    "綁定距離：車 getZ() 2.55、格子二樓，車主在三樓解除被拒（TOO_FAR）、二樓解除成功")
-- 紀錄的樓層（lastKnownZ）：建紀錄、移動 2 格、移出世界都看 movingSq，不記公尺
OW.x, OW.y, OW.z = 306, 301, 1
at(loose, 1, 2.55)
local rl = rec(claim(OW, loose).oid)
local k1 = rl.lastKnownZ
loose.x = 309; at(loose, 2, 5.05)
O.observeVehicle(loose)
local k2 = rl.lastKnownZ
rl.lastKnownZ = 5.05 -- 改版前記下的公尺
O.observeVehicle(loose)
local rev = rl.revision
O.observeVehicle(loose)
local k3, same = rl.lastKnownZ, rl.revision == rev
-- 剛生出、讀檔的車還沒有 movingSq：getZ() 可能是存檔當下的公尺，不記；下一個 tick 有了才記
loose.noSquare, loose.x = true, 315; at(loose, nil, 2.55)
fire("OnSpawnVehicleEnd", loose)
local k4 = rl.lastKnownX == 309 and rl.lastKnownZ == 2
fire("OnTick") -- 讀檔的車：第一個 OnTick 還沒跑 postupdate
local k5 = rl.lastKnownX == 309 and rl.lastKnownZ == 2
loose.noSquare = nil; at(loose, 1, 2.55)
fire("OnTick")
local k6 = rl.lastKnownX == 315 and rl.lastKnownZ == 1
at(loose, 1, 2.67)
loose:permanentlyRemove()
check(k1 == 1 and k2 == 2 and rl.lastKnownZ == 1 and rl.removedAtMs ~= nil,
    "紀錄的樓層：建紀錄（getZ() 2.55）記 1、移動後（5.05）記 2、移出世界（2.67）記 1")
check(k3 == 2 and same, "帳本記著改版前的公尺（5.05）、車沒移動：下次觀測改回 movingSq 的樓層，之後不再重寫")
check(k4 and k5 and k6, "剛生出、讀檔的車沒有 movingSq：生車與第一個 tick 不記位置（getZ() 2.55 不取整成 2），有了 movingSq 的下一個 tick 照它記")
Events.OnClientCommand.Remove(stand)
end)();

(function()
out("情境 PS：公開分享（所有人）")
boot()
local OWp, STp = player("pown", 1, 1), player("pstr", 1, 1)
cmd(OWp, "fleetSubscribe", {}, false)
cmd(STp, "fleetSubscribe", {}, false)
local car = vehicle(61, 961, 9961, "Base.CarNormal", 1, 1)
local r = rec(claim(OWp, car).oid)
local function setPub(bits, p) return cmd(p or OWp, "setPublicShare", { expectedOid = r.oid, expectedEpoch = r.epoch, actionBits = bits }) end
check(not O.canUse(STp, car, "PASSENGER") and lastOf(STp, "fleetSnapshot").pub[r.oid] == nil, "沒公開：陌生人不能用，公開表沒有")
check(setPub(MVM.ACTIONS.TRACK).reason == "BAD_ARGS" and setPub(MVM.ACTIONS.TOW).reason == "BAD_ARGS"
    and setPub(MVM.ACTIONS.SALVAGE).reason == "BAD_ARGS" and setPub(MVM.ACTIONS.MANAGE).reason == "BAD_ARGS" and r.publicBits == 0,
    "公開只收搭乘、駕駛、置物、加油、修理（位置、拖曳、拆解、管理不行）")
check(setPub(MVM.ACTIONS.PASSENGER, STp).reason == "NOT_OWNER" and r.publicBits == 0, "只有車主能設定公開")
local pub5 = MVM.ACTIONS.PASSENGER + MVM.ACTIONS.CARGO
local ok = setPub(pub5)
local pd = lastOf(STp, "publicDelta")
check(ok.ok and r.publicBits == pub5 and pd and pd.oid == r.oid and pd.bits == pub5
    and lastOf(OWp, "fleetDelta").upserts[1].publicBits == pub5,
    "公開搭乘與置物：寫入紀錄、推 publicDelta 給所有線上玩家、車主的列帶 publicBits")
local allowed, why = O.canUse(STp, car, "PASSENGER")
check(allowed and why == "PUBLIC" and O.canUse(STp, car, "CARGO") and not O.canUse(STp, car, "DRIVE")
    and not O.canUse(STp, car, "SALVAGE") and not O.canUse(STp, car, "MANAGE"), "陌生人可用公開的動作，其餘照擋")
local split = player("pstr", 1, 1)
split.num = 1
check(not O.canUse(split, car, "PASSENGER"), "沒有身分的人（分割畫面）不能用公開分享")
local NEW = player("pnew", 1, 1)
cmd(NEW, "fleetSubscribe", {}, false)
local snapNew = lastOf(NEW, "fleetSnapshot")
check(snapNew.pub[r.oid] == pub5 and #snapNew.rows == 0, "新上線玩家的快照帶公開表，公開車不進他的車輛列")
local before = #outbox[STp.name]
setPub(pub5)
check(#outbox[STp.name] == before, "公開內容沒變：不重送 publicDelta")
O.setState(r, "QUARANTINED", "TEST")
check(lastOf(STp, "publicDelta").bits == 0 and S.publicTable()[r.oid] == nil and not O.canUse(STp, car, "PASSENGER"),
    "隔離：公開表撤掉，陌生人不能用")
O.setState(r, "ACTIVE", "TEST")
check(lastOf(STp, "publicDelta").bits == pub5, "解除隔離：公開表恢復")
check(setPub(0).ok and r.publicBits == 0 and lastOf(STp, "publicDelta").bits == 0 and not O.canUse(STp, car, "PASSENGER"),
    "設成 0：停止公開")
setPub(MVM.ACTIONS.DRIVE)
local tr = cmd(OWp, "transfer", { vehicleId = car.id, expectedOid = r.oid, expectedEpoch = r.epoch, recipient = "pnew" })
local fresh = tr.ok and rec(tr.oid)
check(fresh and fresh.publicBits == 0 and lastOf(STp, "publicDelta").oid == r.oid and lastOf(STp, "publicDelta").bits == 0,
    "轉讓：舊紀錄的公開撤掉，新車主從私人開始")
end)();

(function()
out("情境 DK：家族工具列（框架 rev 13 Dock）與舊框架浮鈕退回")
local saved = { UI = MinidoracatUI, panel = ISPanel, font = UIFont, core = getCore, layout = ISLayoutManager, pzapi = PZAPI,
    override = MVM.clientOverride, win = MVM.FleetWindow, fui = MVM.FleetUI, changed = MVM.onFleetChanged, hooks = MVM.clientMenuHooks }
local regs, floats, refreshes = {}, {}, 0
local rev = 18 -- 車隊視窗要的最低框架版本（右欄捲動容器、分組側欄、不透明視窗、斷行）
local function loadFleet(capabilities, accept)
    MinidoracatUI = { v1 = { API_MAJOR = 1, API_REVISION = rev, CAPABILITIES = capabilities,
        Theme = { create = function(options) return options end },
        FloatButton = { new = function(opts)
            floats[#floats + 1] = opts
            opts.visible = true -- 框架建好就 addToUIManager（可見）
            opts.setVisible = function(self, v) self.visible = v end
            opts.hideTooltip = function(self) self.tipHidden = true end
            opts.setPosition = function() end
            return opts
        end },
        Dock = { register = function(spec) regs[#regs + 1] = spec; return accept end, refresh = function() refreshes = refreshes + 1 end } } }
    MVM.clientMenuHooks = {}
    local n = {}
    for _, ev in ipairs({ "OnGameStart", "OnResolutionChange", "OnNetworkUsersReceived" }) do
        handlers[ev] = handlers[ev] or {}; n[ev] = #handlers[ev]
    end
    isClient = function() return true end
    assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_FleetWindow.lua"))()
    isClient = function() return false end
    local added = { start = #handlers.OnGameStart - n.OnGameStart, res = #handlers.OnResolutionChange - n.OnResolutionChange }
    for i = n.OnGameStart + 1, #handlers.OnGameStart do handlers.OnGameStart[i]() end -- 進遊戲
    for i = n.OnResolutionChange + 1, #handlers.OnResolutionChange do handlers.OnResolutionChange[i]() end -- 換解析度
    for ev, k in pairs(n) do while #handlers[ev] > k do table.remove(handlers[ev]) end end
    return added
end
ISPanel = { derive = function() return {} end }
UIFont = { Small = 1, Medium = 2, Large = 3 }
getCore = function() return { getScreenWidth = function() return 1920 end, getScreenHeight = function() return 1080 end } end
ISLayoutManager = { RegisterWindow = function() end, TryRestore = function() end, OnPostSave = function() end }
local function caps(dock)
    return { window = true, controls = true, dialog = true, virtualList = true, floatButton = true, scrollPanel = true,
        navList = true, opaqueWindow = true, textWrap = true, dock = dock }
end

local docked = loadFleet(caps(true), true)
local spec = regs[1]
check(#regs == 1 and #floats == 0 and docked.start == 0 and docked.res == 0 and MVM.FleetUI.float == nil,
    "有 Dock：只登記一個入口，進遊戲不建浮鈕、不掛換解析度處理")
check(spec.id == "vehiclemanager" and spec.order == 40 and spec.iconKey == "steeringwheel" and spec.label() == "IGUI_MVM_FleetTitle",
    "Dock 入口：id、排序 40、方向盤圖示、名稱是車隊視窗標題")
local iconFh = spec.icon == "media/ui/MinidoracatVehicleManager/dock_steeringwheel.png"
    and io.open(MEDIA:sub(1, -5) .. spec.icon:sub(6), "rb") -- MEDIA 是 .../42/media/lua
if iconFh then iconFh:close() end
check(iconFh, "Dock 入口：彩色方向盤圖的路徑指到 MOD 裡真的有的檔（白色方向盤留作退路）")
local W = MVM.FleetWindow
check(spec.isActive() == false, "車隊視窗還沒建立：入口不是開啟中")
local shown = true
W.instance = { win = { getIsVisible = function() return shown end, setVisible = function(_, v) shown = v end } }
check(spec.isActive() == true, "車隊視窗開著：入口顯示開啟中")
spec.onClick({})
check(shown == false and spec.isActive() == false, "點入口：切換車隊視窗（開著就關）")
MVM.clientOverride = function() return false end
check(spec.getState() == nil and spec.getStatus() == nil, "沒越權：入口無警示、無狀態行")
MVM.clientOverride = function(n) return n == 0 end
check(spec.getState() == "warn" and spec.getStatus() == "IGUI_MVM_Override_Active", "越權中：入口紅框警示，提示寫越權中")

regs = {}
local old = loadFleet(caps(nil), true)
check(#regs == 0 and #floats == 1 and old.start == 1 and old.res == 1 and MVM.FleetUI.float == floats[1] and floats[1].size == 40,
    "舊框架（沒有 dock 能力）：不登記，照舊建浮鈕並處理換解析度")
regs, floats = {}, {}
local refused = loadFleet(caps(true), false)
check(#regs == 1 and #floats == 1 and refused.res == 1, "Dock 拒絕登記：退回浮鈕")
regs, floats, rev = {}, {}, 17
MVM.FleetWindow = nil
loadFleet(caps(true), true)
check(MVM.FleetWindow == nil and #regs == 0 and #floats == 0, "框架 rev 17：不建車隊視窗、不登記入口也不建浮鈕（只記一行 log）")
regs, floats, rev = {}, {}, 18

-- 玩家選項「顯示車隊按鈕」：假 PZAPI.ModOptions，ini[頁][選項] 是 ModOptions.ini 裡的值；每次 newGame 是一次 Lua 重載
local ini = {}
local function newGame()
    local dict = {}
    PZAPI = { ModOptions = {
        getOptions = function(_, id) return dict[id] end,
        create = function(_, id, name)
            local o = { name = name, items = {}, apply = function() end }
            function o:addTickBox(oid, label, value, tip)
                self.items[oid] = { name = label, tooltip = tip, value = value, getValue = function(opt) return opt.value end }
            end
            function o:getOption(oid) return self.items[oid] end
            dict[id] = o
            return o
        end,
        load = function()
            for id, o in pairs(dict) do
                for oid, v in pairs(ini[id] or {}) do if o.items[oid] then o.items[oid].value = v end end
            end
        end } }
    return dict
end
local over = false
MVM.clientOverride = function(n) return over and n == 0 end
local function dock(showIni)
    ini = { MinidoracatVehicleManager = { ShowButton = showIni } }
    local pages = newGame()
    regs = {}
    loadFleet(caps(true), true)
    return regs[1], pages.MinidoracatVehicleManager
end
local d, page = dock(nil)
local opt = page and page.items.ShowButton
check(page and page.name == "ContextMenu_MVM_Menu" and opt and opt.name == "IGUI_MVM_Opt_ShowButton" and opt.value == true
    and opt.tooltip == "IGUI_MVM_Opt_ShowButton_tooltip", "MOD 選項：「車輛管理」頁有「顯示車隊按鈕」勾選框，預設勾選")
check(d.isAvailable() == true, "ModOptions.ini 沒有值：工具列入口顯示")
d, page = dock(false)
check(d.isAvailable() == false, "ModOptions.ini 存的是隱藏：載入時讀回，工具列入口不顯示")
over = true
MVM.onFleetChanged("alice")
check(d.isAvailable() == true, "隱藏中但管理員越權開啟：入口照樣顯示（紅框提醒不被蓋掉）")
over = false
MVM.onFleetChanged("alice")
check(d.isAvailable() == false, "越權結束：回到選項狀態（隱藏）")
local r0 = refreshes
page.items.ShowButton.value = true
page:apply()
check(d.isAvailable() == true and refreshes > r0, "選項按套用改成顯示：入口立即回來（重算工具列）")
page.items.ShowButton.value = false
page:apply()
check(d.isAvailable() == false, "選項按套用改成隱藏：入口立即消失")

ini = { MinidoracatVehicleManager = { ShowButton = false } }
newGame()
regs, floats = {}, {}
loadFleet(caps(nil), true)
local fl = floats[1]
check(fl and fl.visible == false, "舊框架浮鈕：選項隱藏時進遊戲、換解析度都不會叫回來")
MVM.onFleetChanged("alice")
check(fl.visible == false, "舊框架浮鈕：車隊訊息進來（沒越權）仍維持隱藏")
over = true
MVM.onFleetChanged("alice")
check(fl.visible == true, "舊框架浮鈕：越權開啟時強制顯示")
over = false
fl.tipHidden = nil
MVM.onFleetChanged("alice")
check(fl.visible == false and fl.tipHidden == true, "舊框架浮鈕：越權結束後隱藏，提示一併收掉")
PZAPI.ModOptions:getOptions("MinidoracatVehicleManager").items.ShowButton.value = true
PZAPI.ModOptions:getOptions("MinidoracatVehicleManager"):apply()
check(fl.visible == true, "舊框架浮鈕：選項改回顯示，套用後立即出現")

-- 清單重建時原選取不見了（搜尋把它濾掉）：分享頁沒開就改選別台車，分享草稿（分享頁、帳號欄、權限開關）一起清掉，
-- 免得送到新選到的那台；選取沒變時草稿保留；分享頁開著時不改選（草稿留著，清掉搜尋字就回來）
do
    local function box() return { on = false, setChecked = function(self, v) self.on = v end } end
    local typed = "bob"
    local rows = { a = { oid = "a", role = "OWNER", name = "Alpha" }, b = { oid = "b", role = "OWNER", name = "Bravo" } }
    local bucket = { rows = rows, notices = {}, streamId = "fleet" }
    local visible = {}
    local f = setmetatable({ tab = "OWNED", query = "", selectedOid = "a", checks = { box(), box() },
        userEntry = { setText = function(_, s) typed = s end },
        btnSlots = { setVisible = function(_, v) visible.slots = v end },
        tabs = { setItemVisible = function(_, id, v) visible[id] = v end, setItemLabel = function() end, setSelected = function() end },
        list = { setItems = function() end, setSelectedIndex = function() end },
        pane = { setYScroll = function() end }, placeColumns = function() end,
        bucket = function() return bucket end, layoutDetail = function() end }, MVM.FleetWindow)
    f.checks[1]:setChecked(true)
    f:rebuild()
    local kept = f.selectedOid == "a" and typed == "bob" and f.checks[1].on
    f.query = "bravo"
    f:rebuild()
    check(kept and f.selectedOid == "b" and f.current == rows.b and typed == "" and not f.checks[1].on,
        "清單重建：原選取還在時分享草稿保留；被搜尋濾掉而改選別台車時，帳號欄與權限開關清空")
    local open = { oid = "b", epoch = "e1", mode = "new", target = "player" }
    f.share, f.query = open, "alpha"
    f:rebuild()
    check(f.selectedOid == "b" and f.share == open, "清單重建：分享頁開著、那台被搜尋濾掉時不改選，分享頁草稿留著")
    f.share = nil
    f:rebuild()
    check(f.selectedOid == "a" and f.share == nil, "清單重建：分享頁沒開時照舊改選")
    check(visible.slots and visible.LOG, "本人可開名額與紀錄")
end

-- 分享頁「目前分享給」：框架按鈕以 onclick(btn.target, btn) 回呼，停止鈕的 target 必須還是視窗（三種停止都要送得出去）；
-- 暫停的陣營列沒有編輯鈕，切到陣營分頁是新增；車主現在就在那個陣營才直接編輯
do
    local saved2 = { tm = getTextManager, fac = Faction, sp = getSpecificPlayer }
    isClient = function() return true end
    assert(loadfile(MEDIA .. "/client/ISUI/MinidoracatVehicleManager_FleetShare.lua"))()
    isClient = function() return false end
    getTextManager = function() return { MeasureStringX = function(_, _, s) return #s * 7 end, getFontHeight = function() return 14 end } end
    Faction = { getPlayerFaction = function() return { getName = function() return "North" end } end }
    getSpecificPlayer = function() return {} end
    local W2 = MVM.FleetWindow
    local f = setmetatable({ innerW = 400, ch = 24, fh = 14, y = 0, lines = {}, headings = {} }, W2)
    local function ctl()
        local c = { width = 60, visible = false, target = f }
        function c:setX(x) self.x = x end
        function c:setY(y) self.y = y end
        function c:setVisible(v) self.visible = v end
        function c:setTooltip(t) self.tip = t end
        return c
    end
    do
        local row = { oid = "o", role = "OWNER", state = "ACTIVE", epoch = "e", script = "Base.Van",
            lastKnownX = 11, lastKnownY = 12, lastKnownAtMs = nowMs }
        local b = { streamId = "s", rows = { o = row } }
        local ui, oldText = MinidoracatUI.v1, MinidoracatUI.v1.Text
        ui.Text = { wrap = function(text) return { text } end }
        local w = setmetatable({ current = row, tab = "OWNED", innerW = 400, ch = 24, fh = 14, query = "",
            btnLease = ctl(), btnCopy = ctl(), detailControls = {}, actionButtons = {}, disclosureMode = MVM.guardModeFor(b),
            bucket = function() return b end, page = { setHeight = function(self, h) self.height = h end },
            layoutPage = function(self) self.startY = self.y end }, W2)
        w:layoutDetail()
        local h, top = w.infoH, w.startY
        check(h > 0 and top > h and w.copyValue == "11,12,0", "車隊詳情：卡片下方留出動作列間距，座標可複製")
        w:layoutCard({ { text = "Locked", alert = true } }, row, b)
        check(w.alert and w.cardY > w.alert.h and w.infoH == 0 and #w.card == 0 and w.y == w.cardY,
            "只有提醒：保留提醒和間距，不加空卡")
        w:layoutCard({}, row, b)
        check(not w.alert and w.cardY == 0 and #w.card == 0 and w.infoH == 0 and w.y == 0, "清空詳情：提醒和卡片都不占位")
        for _, page in ipairs({ "share", "settings" }) do
            w:layoutDetail()
            if page == "share" then w.share = { oid = "o", epoch = "e" } else w.tab, w.adminPage = "ADMIN", "SETTINGS" end
            w:layoutDetail()
            check(#w.card == 0 and w.infoH == 0 and not w.alert and not w.copyValue and w.startY == 0,
                "不顯示詳情卡時，清除座標並從頂端開始排：" .. page)
            w.tab, w.adminPage, w.share = "OWNED", nil, nil
            w:layoutDetail()
            check(w.infoH == h and w.startY == top and w.copyValue == "11,12,0", "回到同車還原詳情和動作列：" .. page)
        end
        ui.Text = oldText
    end
    local function shareRow(stop) local r = { edit = ctl(), stop = ctl() }; r.stop.onclick = stop; return r end
    f.publicRow, f.factionRow, f.memberRows = shareRow(W2.onPublicOff), shareRow(W2.onFactionOff), { shareRow(W2.onRemoveMember) }
    f.heading = function() end
    local car = { oid = "a", role = "OWNER", state = "ACTIVE", epoch = "e1", publicBits = MVM.ACTIONS.PASSENGER,
        grants = { { user = "bob", bits = 3 } }, factionShare = true, factionName = "North", factionState = "SUSPENDED", factionActionBits = 1,
        factionLeader = "nora" }
    f:layoutShareTargets(car)
    local stops = {}
    f.share = { oid = "a", epoch = "e1", mode = "new", target = "player" }
    f.stopShare = function(_, target, user, _, command, args) stops[#stops + 1] = { target = target, user = user, command = command, args = args } end
    for _, r in ipairs({ f.publicRow, f.factionRow, f.memberRows[1] }) do r.stop.onclick(r.stop.target, r.stop) end
    check(#stops == 3 and stops[1].command == "setPublicShare" and stops[2].command == "setFactionShare" and stops[2].args.enabled == false
        and stops[3].command == "removeMember" and stops[3].user == "bob",
        "分享頁停止鈕：框架回呼的接收者仍是視窗，所有人、陣營、成員三種停止都送得出去")
    check(f.factionRow.stop.visible and not f.factionRow.edit.visible and f.memberRows[1].edit.visible and f.publicRow.edit.visible,
        "暫停的陣營列只有停止、沒有編輯；其他列照常有編輯")
    f.bucket = function() return { rows = { a = car } } end
    f.setChecks = function(self, bits) self.bits = bits end
    f.checkedBits = function(self) return self.bits or 0 end
    f.layoutDetail = function() end
    f.bits = 0
    f:onShareTarget("faction")
    local pausedNew = f.share.mode == "new" and f.share.faction == nil and f.share.leader == nil and f.bits == 0
    car.factionState = nil
    f:onShareTarget("faction")
    check(pausedNew and f.share.mode == "edit" and f.share.faction == "North" and f.share.leader == "nora" and f.bits == 1,
        "切到陣營分頁：暫停中是新增（不預填、不編輯舊陣營）；車主現在就在那個陣營才直接編輯（記下分享綁的領袖）")
    -- 原權限一律讀最新的車隊資料：送出後等回覆時伺服器已改過，摘要與送出鈕跟著新值比
    local base0 = f:draftBase(nil)
    car.factionActionBits = 3
    local base1 = f:draftBase(nil)
    f.share.target, f.share.mode, f.share.user = "player", "edit", "bob"
    local bob0 = f:draftBase("bob")
    car.grants[1].bits = 1
    check(base0 == 1 and base1 == 3 and bob0 == 3 and f:draftBase("bob") == 1 and f:draftBase("zed") == 0,
        "分享草稿的原權限讀最新車隊資料（陣營、玩家）：送出後伺服器已改過也跟上，摘要與送出鈕不拿舊值比")
    -- 成功回覆只清送出的那份草稿：等回覆時在同一頁換了對象分頁（帳號欄與權限沒變）就留著
    local typed = "carl"
    f.userEntry = { getText = function() return typed end, setText = function(_, s) typed = s end }
    f.shareTabs = { setSelected = function() end }
    car.publicBits = 0
    local acks = {}
    f.send = function(_, _, _, ok) acks[#acks + 1] = ok end
    f.fieldError, f.say = function() end, function() end
    -- 列上的「編輯」：陣營列記下分享綁的領袖；編輯失效（換了領袖）轉新增時勾選清空，同一次按壓或再試一次都送不出去
    car.factionState = nil
    f:layoutShareTargets(car)
    f:onShareEdit(f.factionRow.edit)
    local editLeader = f.share.mode == "edit" and f.share.target == "faction" and f.share.leader == "nora" and f.bits == 3
    f:shareTargetGone()
    f:onShareSubmit()
    check(editLeader and f.share.mode == "new" and f.share.leader == nil and f.bits == 0 and #acks == 0,
        "陣營列的編輯記下領袖；編輯失效轉新增時權限勾選清空，按送出不會變成不帶領袖的重新分享")
    f:resetDraft()
    typed, f.bits = "carl", MVM.ACTIONS.PASSENGER
    f:onShareSubmit()
    f:onShareTarget("public")
    acks[1]({ ok = true })
    local keptSwitch = f.share.target == "public" and f.share.mode == "new" and typed == "carl"
    f:onShareTarget("player")
    f:onShareSubmit()
    if acks[2] then acks[2]({ ok = true }) end
    check(#acks == 2 and keptSwitch and f.share.target == "player" and typed == "" and f.bits == 0,
        "分享成功回覆：等回覆時換了對象分頁就不清新草稿；沒換才回到空白新增")
    getTextManager, Faction, getSpecificPlayer = saved2.tm, saved2.fac, saved2.sp
end

MinidoracatUI, ISPanel, UIFont, getCore, ISLayoutManager, PZAPI = saved.UI, saved.panel, saved.font, saved.core, saved.layout, saved.pzapi
MVM.clientOverride, MVM.FleetWindow, MVM.FleetUI, MVM.onFleetChanged, MVM.clientMenuHooks =
    saved.override, saved.win, saved.fui, saved.changed, saved.hooks
end)(); -- 分號：下一個情境也是 IIFE

-- ===== 停車保全與租用到期（G1..G7）=====
-- 共用工具放全域表 GH（主 chunk 區域變數已滿 200）
GH = {}
-- 受保全測試車：引擎沒有原件（durability 5）、電池 durability 0（保全不碰）、車窗原件（durability 3）、車門原件（durability 4）
function GH.car(id, x, y, extra)
    local names = { "Engine", "Battery", "WindowFrontLeft", "DoorFrontLeft" }
    for _, n in ipairs(extra or {}) do names[#names + 1] = n end
    local v = vehicle(id, 800 + id, 8800 + id, "Base.CarNormal", x or 1, y or 1, names)
    local p = v.parts
    p.Engine.cond, p.Engine.dur = 90, 5
    p.Battery:setInventoryItem(instanceItem("Base.CarBattery1", 0))
    p.WindowFrontLeft.window = {}
    p.WindowFrontLeft:setInventoryItem(instanceItem("Base.FrontWindow1", 3))
    p.DoorFrontLeft:setInventoryItem(instanceItem("Base.FrontCarDoor1", 4))
    p.DoorFrontLeft.cond = 80
    return v
end
function GH.tick(ms) nowMs = nowMs + (ms or MVM.Parked.CHECK_MS); MVM.Parked.tick() end
function GH.armed(v) return v.parts.Engine.dur == MVM.Parked.BIG end
function GH.count(p, command)
    local n = 0
    for _, m in ipairs(outbox[p.name]) do if m.command == command then n = n + 1 end end
    return n
end
-- from 之後有一行同時含全部字串
function GH.logged(from, ...)
    local want = { ... }
    for i = from + 1, #logLines do
        local hit = true
        for _, w in ipairs(want) do if not logLines[i]:find(w, 1, true) then hit = false end end
        if hit then return true end
    end
    return false
end

(function()
out("情境 G1：停車保全核心（布防、解除、復原、touch、紀錄結束）")
boot()
local P, BIG = MVM.Parked, MVM.Parked.BIG
SB.ParkedGuard = MVM.GUARD.ALL
local OW, ST, MB = player("gown", 1, 1), player("gstr", 1, 1), player("gmem", 1, 1)
local gv, loose = GH.car(81), GH.car(82)
local pt = gv.parts
local r = rec(claim(OW, gv).oid)
GH.tick()
check(pt.Engine.dur == BIG and pt.WindowFrontLeft.dur == BIG and pt.DoorFrontLeft.dur == BIG and pt.Battery.dur == 0,
    "ALL：沒人在車上的綁定車布防，durability > 0 的零件（含沒有原件的引擎）拉到 BIG，durability 0 的不碰")
check(loose.parts.Engine.dur == 5 and P.R.tracked[82] == nil, "沒綁定的車：不追蹤、durability 不動")
SB.ParkedGuard = MVM.GUARD.OFF
GH.tick()
check(pt.Engine.dur == 5 and pt.WindowFrontLeft.dur == 3 and pt.DoorFrontLeft.dur == 4 and pt.Battery.dur == 0,
    "OFF：解除，durability 寫回原值")
SB.ParkedGuard = MVM.GUARD.ALL
GH.tick()
gv.seats[1] = ST
GH.tick()
check(GH.armed(gv), "沒權限的人坐在車上：不解除（佔座由 watchdog 處理）")
gv.seats[1], gv.seats[0] = nil, OW
GH.tick()
check(pt.Engine.dur == 5 and pt.DoorFrontLeft.dur == 4, "車主在駕駛座：解除")
gv.seats[0] = nil
GH.tick()
check(cmd(OW, "addMember", { expectedOid = r.oid, username = "gmem", actionBits = MVM.ACTIONS.PASSENGER }).ok, "車主給成員搭乘權限")
gv.seats[0] = MB
GH.tick()
check(GH.armed(gv), "只有搭乘權限的成員坐駕駛座（要 DRIVE）：不算授權者，不解除")
gv.seats[0], gv.seats[2] = nil, MB
GH.tick()
check(pt.Engine.dur == 5, "有搭乘權限的成員坐乘客座：解除")
gv.seats[2] = nil
GH.tick()
check(GH.armed(gv), "下車後重新布防")
gv.towedBy = loose
GH.tick()
check(pt.Engine.dur == 5, "被拖著：解除")
gv.towedBy = nil
GH.tick()

-- 布防中被打：同一原件掉耐久、沒原件的引擎掉耐久、車窗原件被打掉且格子出現碎玻璃
local pane0, glass = pt.WindowFrontLeft.item, { kind = "IsoBrokenGlass" }
pt.DoorFrontLeft.cond, pt.Engine.cond = 30, 40
pt.WindowFrontLeft.item, pt.WindowFrontLeft.cond = nil, 0
gv.square.glass = glass
local tx0 = { item = tx.item or 0, condition = tx.condition or 0, window = tx.window or 0 }
local l0, n0 = #logLines, GH.count(OW, "notice")
GH.tick(P.RESTORE_MS)
local pane = pt.WindowFrontLeft.item
check(pt.DoorFrontLeft.cond == 80 and pt.Engine.cond == 90, "RESTORE_MS 到：同一原件與沒有原件的零件耐久補回基準")
check(pane ~= nil and pane ~= pane0 and pane.full == "Base.FrontWindow1" and pane.cond == 100 and pt.WindowFrontLeft.cond == 100
    and pt.WindowFrontLeft.dur == BIG, "車窗原件不見：裝一片同型新玻璃（同耐久），新件重設的 durability 再拉高")
check(gv.square.removed[1] == glass and gv.square.glass == nil, "布防後才出現的碎玻璃：補窗時一併清掉")
check((tx.item or 0) == tx0.item + 1 and (tx.condition or 0) >= tx0.condition + 3 and (tx.window or 0) >= tx0.window + 1,
    "復原送出零件原件／耐久／車窗同步")
check(GH.logged(l0, "GUARD_RESTORE", r.oid, "REINSTALL") and GH.count(OW, "notice") == n0 + 1
    and lastOf(OW, "notice").key == "IGUI_MVM_Guard_Repaired" and lastOf(OW, "notice").oid == r.oid,
    "復原：稽核 GUARD_RESTORE（零件清單），通知在線車主 IGUI_MVM_Guard_Repaired")

-- 換件：改認目前的為基準（不重建舊件），換件重設的 durability 再拉高；解除時寫回新件的值
local door2 = instanceItem("Base.FrontCarDoor2", 6)
pt.DoorFrontLeft:setInventoryItem(door2)
pt.DoorFrontLeft.cond = 60
GH.tick(P.RESTORE_MS)
check(pt.DoorFrontLeft.item == door2 and pt.DoorFrontLeft.cond == 60 and pt.DoorFrontLeft.dur == BIG,
    "換件：改認目前的件為基準（不重建、不補成舊件耐久），durability 再拉高")
pt.DoorFrontLeft.cond = 45
l0 = #logLines
GH.tick(P.RESTORE_MS)
check(pt.DoorFrontLeft.cond == 60 and GH.logged(l0, "GUARD_RESTORE", "DoorFrontLeft:45->60") and GH.count(OW, "notice") == n0 + 1,
    "換件後再被打：補回新基準；稽核照記，車主通知 60 秒內不重送")
-- P.soon（不看權限放行的換件，例 damnlib 補預設零件）：防火牆在處理器換件之前呼叫，下一次檢查就跑補回、不等 RESTORE_MS：
-- 換上的件改認、拉高，其他受損件照樣補回（不重記整台）
P.soon(gv)
local door3 = instanceItem("Base.FrontCarDoor3", 6)
pt.DoorFrontLeft:setInventoryItem(door3)
pt.Engine.cond = 50
GH.tick()
check(pt.DoorFrontLeft.item == door3 and pt.DoorFrontLeft.dur == BIG and pt.Engine.cond == 90,
    "P.soon：下一次檢查就補回：換上的件改認並拉高 durability，其他受損件照樣補回（不重記整台）")
pt.Engine:setDurability(5) -- 車重新載入：doInventoryItemStats 把 durability 重設
GH.tick(P.RESTORE_MS)
check(pt.Engine.dur == BIG, "durability 被重設：下次復原再拉高")
-- 系統時鐘往回跳：下次補回時間比一個 RESTORE_MS 還遠就重排，不停到時鐘追回來（沒有 touch，只能靠補回）
nowMs = nowMs - 3600000
pt.Engine:setDurability(5)
GH.tick(P.RESTORE_MS)
check(pt.Engine.dur == BIG, "時鐘往回跳 → 停車保全照樣每 RESTORE_MS 補回")
nowMs = nowMs + 3600000
SB.ParkedGuard = MVM.GUARD.OFF
GH.tick()
check(pt.DoorFrontLeft.dur == 6 and pt.Engine.dur == 5 and pt.WindowFrontLeft.dur == 3, "解除：寫回目前件的原值（換上的門＝6）")

-- 布防前就有的碎玻璃不是保全造成的：補窗不清
local glass2 = { kind = "IsoBrokenGlass" }
gv.square.glass, gv.square.removed = glass2, {}
SB.ParkedGuard = MVM.GUARD.ALL
GH.tick()
pt.WindowFrontLeft.item = nil
GH.tick(P.RESTORE_MS)
check(pt.WindowFrontLeft.item ~= nil and gv.square.glass == glass2 and #gv.square.removed == 0, "布防時已有的碎玻璃：補窗但不清")

-- touch：授權的改動（車主砸自己的窗）下次檢查改認為基準，不復原
pt.WindowFrontLeft.item = nil
P.touch(gv)
GH.tick()
GH.tick(P.RESTORE_MS)
check(pt.WindowFrontLeft.item == nil and GH.armed(gv), "touch 後的改動：下次檢查重記基準，車窗保持打破的樣子，仍布防")
P.touch(loose) -- 沒追蹤的車：無事
check(P.R.tracked[82] == nil, "touch 沒追蹤的車：不出錯、不開始追蹤")

-- 紀錄結束：一次檢查內解除並丟掉
check(cmd(OW, "unclaim", { vehicleId = gv.id, expectedOid = r.oid, expectedEpoch = r.epoch }).ok, "車主解除綁定")
GH.tick()
check(pt.Engine.dur == 5 and pt.DoorFrontLeft.dur == 6 and P.R.tracked[81] == nil and P.R.byOid[r.oid] == nil,
    "紀錄已結束：解除（durability 寫回）並停止追蹤")
SB.ParkedGuard = MVM.GUARD.ALL
end)();

(function()
out("情境 G1b：Parked.adjust（授權的單一零件耐久變更，例 Tesla 電池用電磨損）")
boot()
local P = MVM.Parked
SB.ParkedGuard = MVM.GUARD.ALL
local OW = player("aown", 1, 1)
local gv = GH.car(81)
local pt = gv.parts
pt.Battery.cond = 60
claim(OW, gv)
P.adjust(gv, "Battery", -10) -- 已追蹤、還沒布防
GH.tick()
local base = P.R.tracked[81].base
check(GH.armed(gv) and base.Battery.cond == 60, "沒布防時 adjust 無事：布防基準照當下的 60")
-- 用電磨損 60→59＋adjust(-1)，同時車門 80→50 還沒還原
pt.Battery.cond, pt.DoorFrontLeft.cond = 59, 50
P.adjust(gv, "Battery", -1)
GH.tick(P.RESTORE_MS)
check(pt.Battery.cond == 59 and base.Battery.cond == 59, "adjust(-1) 後 restore：電池不補回 60")
check(pt.DoorFrontLeft.cond == 80, "adjust 不重記其他零件：同時被打的車門照樣補回 80")
-- 電池先被撞 59→50（還沒還原）、再磨損到 49：只扣磨損那 1 點，撞擊的照補
pt.Battery.cond = 49
P.adjust(gv, "Battery", -1)
GH.tick(P.RESTORE_MS)
check(pt.Battery.cond == 58, "撞擊後再磨損：restore 補到 58（基準 59 − 磨損 1），撞擊損傷不被洗掉")
-- 不合法的參數、沒這個零件、沒追蹤：基準不動
P.adjust(gv, "Battery", 0 / 0)
P.adjust(gv, "Battery", -0.5)
P.adjust(gv, "Battery", -math.huge)
P.adjust(gv, "Battery", "-1")
P.adjust(gv, "GasTank", -1)
P.adjust(nil, "Battery", -1)
P.adjust(GH.car(82), "Battery", -1)
check(base.Battery.cond == 58 and P.R.tracked[82] == nil, "delta 為 NaN／小數／inf／字串、基準沒有這個零件、沒追蹤的車：adjust 無事")
P.adjust(gv, "Battery", -1000)
check(base.Battery.cond == 0, "adjust 夾在 0..100")
P.adjust(gv, "Battery", 58)
-- 換過電池：adjust 無事，下次 restore 改認新電池為基準
local b2 = instanceItem("Base.CarBattery2", 0)
pt.Battery:setInventoryItem(b2)
pt.Battery.cond = 70
P.adjust(gv, "Battery", -5)
check(base.Battery.cond == 58, "換過電池：adjust 無事")
GH.tick(P.RESTORE_MS)
check(pt.Battery.cond == 70 and base.Battery.cond == 70 and base.Battery.itemId == b2.id, "換過電池：restore 改認新電池為基準")
end)();

(function()
out("情境 G1c：動作防護放行的 complete 只把改到的零件寫進停車保全基準（多人伺服器）；單機照舊整台重記")
boot()
serverMode = true
local P = MVM.Parked
SB.ParkedGuard = MVM.GUARD.ALL
local OW, MB = player("acown", 1, 1), player("acmem", 1, 1)
local keep = { ISSmashVehicleWindow, ISFixVehiclePartAction, ISRefuelFromLiqudTanker, ISOpenVehicleDoor }
local inComplete, fixSet -- 開門的 complete 裡另外做的事（Tesla 哨兵結算磨損、其他 MOD 補回自己的損傷）；修理直接設的值
vclass("ISOpenVehicleDoor", { "update", "complete" }, { complete = function(a) if inComplete then inComplete(a) end return true end })
vclass("ISSmashVehicleWindow", { "complete" }, { complete = function(a)
    a.part.item, a.part.cond = nil, 0
    a.vehicle.square.glass = a.vehicle.square.glass or { kind = "IsoBrokenGlass" } -- 碎玻璃落在車那一格
    return true
end })
vclass("ISFixVehiclePartAction", { "complete" }, { complete = function(a) -- 修一半缺的（FixingManager.fixItem 的修復量跟缺多少成正比）
    local p = a.vehiclePart
    p.cond = fixSet or p.cond + math.floor((100 - p.cond) / 2)
    return true
end })
vclass("ISRefuelFromLiqudTanker", { "complete", "serverStop" },
    { complete = function(a) a.tank.cond = a.tank.cond - 10; return true end })
G.install("G1c")
local gv = GH.car(83, nil, nil, { "WindowFrontRight", "WindowRearLeft" })
local pt = gv.parts
for _, w in ipairs({ pt.WindowFrontRight, pt.WindowRearLeft }) do
    w.window = {}
    w:setInventoryItem(instanceItem("Base.FrontWindow1", 3))
end
local r = rec(claim(OW, gv).oid)
cmd(OW, "addMember", { expectedOid = r.oid, username = "acmem", actionBits = MVM.ACTIONS.PASSENGER })
local function act(p, cls, fields)
    intent(p, cls, gv, (fields.part or fields.vehiclePart):getId())
    fields.character, fields.vehicle = p, gv
    return stage(A(cls, fields), "complete")
end
GH.tick()
check(GH.armed(gv), "布防")
local base = P.R.tracked[83].base
-- 只有搭乘權限的成員開門（沒動到零件）：動作前被撞、還沒補回的車門照補
pt.DoorFrontLeft.cond = 50
check(act(MB, "ISOpenVehicleDoor", { part = pt.DoorFrontLeft }) == true, "搭乘權限的成員開門：放行")
GH.tick(P.RESTORE_MS)
check(pt.DoorFrontLeft.cond == 80, "開門沒動到零件：不重記，動作前被撞的車門照樣補回 80")
-- 車主砸自己的窗：車窗改認（不換新玻璃），動作前被撞的引擎照補
pt.Engine.cond = 40
check(act(OW, "ISSmashVehicleWindow", { part = pt.WindowFrontLeft }) == true, "車主砸自己的窗：放行")
GH.tick(P.RESTORE_MS)
check(pt.WindowFrontLeft.item == nil and pt.WindowFrontLeft.cond == 0 and pt.Engine.cond == 90,
    "砸窗：車窗保持打破（原件不見改認，不補新玻璃），沒動到的引擎照樣補回 90")
-- 之後另一扇窗被打掉、保全補窗：授權砸窗留下的碎玻璃改認了，不跟著清
pt.WindowFrontRight.item, pt.WindowFrontRight.cond, gv.square.removed = nil, 0, {}
GH.tick(P.RESTORE_MS)
check(pt.WindowFrontRight.item ~= nil and gv.square.glass ~= nil and #gv.square.removed == 0, "補另一扇窗：授權砸窗留下的碎玻璃不清")
-- 反過來：別人先打破一扇（碎玻璃已在），還沒補回時車主砸另一扇：同一份碎玻璃也是車主留下的，補窗時不清
P.R.tracked[83].glass0 = false -- 布防時車下沒有碎玻璃
pt.WindowFrontRight.item, pt.WindowFrontRight.cond, gv.square.removed = nil, 0, {}
check(act(OW, "ISSmashVehicleWindow", { part = pt.WindowRearLeft }) == true, "別人打破的窗還沒補回，車主砸另一扇：放行")
GH.tick(P.RESTORE_MS)
check(pt.WindowFrontRight.item ~= nil and pt.WindowRearLeft.item == nil and #gv.square.removed == 0, "補回別人打破的窗：車主砸窗那份碎玻璃不清")
-- 車主修有待補損傷的車門：修復量跟缺多少有關，基準不超過原本（加差值會變 100）
pt.DoorFrontLeft.cond = 60
check(act(OW, "ISFixVehiclePartAction", { vehiclePart = pt.DoorFrontLeft }) == true and pt.DoorFrontLeft.cond == 80, "車主修有待補損傷的車門：放行")
GH.tick(P.RESTORE_MS)
check(pt.DoorFrontLeft.cond == 80 and base.DoorFrontLeft.cond == 80, "修有待補損傷的車門：基準留 80（不加差值成 100）")
-- 沒有待補損傷時修理：基準跟著修好的值
check(act(OW, "ISFixVehiclePartAction", { vehiclePart = pt.DoorFrontLeft }) == true, "車主修完好的車門：放行")
GH.tick(P.RESTORE_MS)
check(pt.DoorFrontLeft.cond == 90 and base.DoorFrontLeft.cond == 90, "修車門：基準跟著修好的 90")
-- 目標零件被設成終值（原版拆引擎零件設 0）：待補的損傷不會讓它又有耐久
pt.DoorFrontLeft.cond, fixSet = 40, 0
check(act(OW, "ISFixVehiclePartAction", { vehiclePart = pt.DoorFrontLeft }) == true, "目標零件設成 0：放行")
fixSet = nil
GH.tick(P.RESTORE_MS)
check(pt.DoorFrontLeft.cond == 0 and base.DoorFrontLeft.cond == 0, "目標零件設成 0：基準 0，restore 不補（差值法會留 90−40＝50）")
-- also 是同一台（油罐車就是這台）：油罐那邊的差值只算一次
local bat0 = base.Battery.cond
check(act(OW, "ISRefuelFromLiqudTanker", { part = pt.Engine, tank = pt.Battery }) == true, "同一台車當油罐車：放行")
check(base.Battery.cond == bat0 - 10, "also 與目標同一台：油罐（電池）差值只算一次（−10，不是 −20）")
-- 主車沒綁定（沒布防）、油罐車（also）布防中：油罐那邊照樣結算
local other, bat1 = GH.car(86), base.Battery.cond
intent(OW, "ISRefuelFromLiqudTanker", other, "Engine")
intent(OW, "ISRefuelFromLiqudTanker", gv) -- also 的車另外要一份 intent
check(stage(A("ISRefuelFromLiqudTanker", { character = OW, part = other.parts.Engine, tank = pt.Battery, vehicle = other }), "complete") == true,
    "主車沒綁定、油罐車是自己的：放行")
check(base.Battery.cond == bat1 - 10, "主車沒布防、油罐車布防中：油罐（電池）照樣結算 −10")
-- 同一個 snap 結算兩次：第二次無事
local s, eng = P.snap(gv), base.Engine.cond
pt.Engine.cond = pt.Engine.cond - 5
P.settle(s); P.settle(s)
check(base.Engine.cond == eng - 5, "同一個 snap 結算兩次：差值只算一次")
-- 本 MOD 的包裝被別的 MOD 包住後重包：只有最外層比對
local ours = ISOpenVehicleDoor.complete
ISOpenVehicleDoor.complete = function(self) return ours(self) end
G.install("G1c-rewrap")
inComplete = function() pt.Engine.cond = pt.Engine.cond - 10 end
local e0 = base.Engine.cond
check(act(OW, "ISOpenVehicleDoor", { part = pt.DoorFrontLeft }) == true, "雙層包裝下車主開門：放行")
check(base.Engine.cond == e0 - 10, "雙層包裝：其他零件的差值只算一次（−10，不是 −20）")
-- 動作裡其他零件回升（其他 MOD 補回自己記下的損傷）：基準不超過原本
pt.Engine.cond = base.Engine.cond - 20
local e1 = base.Engine.cond
inComplete = function() pt.Engine.cond = e1 end
check(act(OW, "ISOpenVehicleDoor", { part = pt.DoorFrontLeft }) == true and base.Engine.cond == e1, "其他零件在動作裡補回：基準不變（差值法會 +20）")
-- 動作防護包住的 complete 裡另有 P.adjust（Tesla 開門時結算用電磨損 1 點）：同一筆不能被 adjust 與 settle 各算一次
inComplete = function() pt.Battery.cond = pt.Battery.cond - 1; P.adjust(gv, "Battery", -1) end
local b0 = base.Battery.cond
check(act(OW, "ISOpenVehicleDoor", { part = pt.DoorFrontLeft }) == true, "車主開門（complete 裡結算磨損）：放行")
check(base.Battery.cond == b0 - 1 and #P.R.tracked[83].open == 0, "complete 裡的 adjust：基準只少 1（settle 不再加一次），settle 後沒有未結的 snap")
-- 動作重設其他零件的 durability（裝件、修理）：下一次檢查就拉高，不等 10 秒的補回
inComplete = function() pt.WindowFrontRight:setDurability(3) end
check(act(OW, "ISOpenVehicleDoor", { part = pt.DoorFrontLeft }) == true, "車主開門（complete 重設車窗 durability）：放行")
inComplete = nil
GH.tick()
check(pt.WindowFrontRight.dur == P.BIG, "動作重設的 durability：下一次檢查就拉高")
-- adjust 的邊界：同 id 的別台車、超過 int 範圍的整數
local twin, bb = setmetatable({}, { __index = gv }), base.Battery.cond
check(pcall(P.adjust, twin, "Battery", -1) and base.Battery.cond == bb, "同 id 的別台車：adjust 無事、不丟錯")
P.adjust(gv, "Battery", 2147483648)
check(base.Battery.cond == 100, "超過 int 範圍的整數：照樣夾到 100")
-- complete 裡同時有一般修改與會被夾住的 adjust：snap 只扣基準實際變的量
base.Battery.cond, pt.Battery.cond = 10, 10
inComplete = function() pt.Battery.cond = 30; P.adjust(gv, "Battery", -20) end -- 先修到 50、再磨損 20
check(act(OW, "ISOpenVehicleDoor", { part = pt.DoorFrontLeft }) == true and base.Battery.cond == 30, "adjust 夾到 0：基準是實際的 30（不是 40）")
base.Battery.cond, pt.Battery.cond = 95, 95
inComplete = function() pt.Battery.cond = 100; P.adjust(gv, "Battery", 10) end
check(act(OW, "ISOpenVehicleDoor", { part = pt.DoorFrontLeft }) == true and base.Battery.cond == 100, "adjust 夾到 100：基準 100（不是 95）")
inComplete = nil
-- 動作中解除又重新布防（基準重記）：舊 snap 不結算到新基準上
inComplete = function()
    SB.ParkedGuard = MVM.GUARD.OFF; GH.tick()
    SB.ParkedGuard = MVM.GUARD.ALL; GH.tick()
    pt.Engine.cond = pt.Engine.cond - 10
end
local e2 = pt.Engine.cond
check(act(OW, "ISOpenVehicleDoor", { part = pt.DoorFrontLeft }) == true and P.R.tracked[83].base ~= base, "動作中解除又重新布防：放行，基準換了一份")
inComplete = nil
check(P.R.tracked[83].base.Engine.cond == e2, "舊 snap 不結算到新基準上（新基準是重新布防時的值）")
-- 單機（身分是 local:0，用沒綁定的車看走哪條路）：整台 touch，不比對（perform 在 complete 之前，比對不到）
serverMode = false
local loose, touch, snap, seen = GH.car(84), P.touch, P.snap, {}
P.touch = function(v) seen[#seen + 1] = "touch"; return touch(v) end
P.snap = function(v, t) seen[#seen + 1] = "snap"; return snap(v, t) end
local ok = stage(A("ISOpenVehicleDoor", { character = OW, part = loose.parts.DoorFrontLeft, vehicle = loose }), "complete")
P.touch, P.snap = touch, snap
check(ok == true and #seen == 1 and seen[1] == "touch", "單機：放行的動作照舊整台 touch，不比對")
serverMode = true
ISSmashVehicleWindow, ISFixVehiclePartAction, ISRefuelFromLiqudTanker, ISOpenVehicleDoor = keep[1], keep[2], keep[3], keep[4]
end)();

(function()
out("情境 G1d：指令防火牆與 AutoDrive 換裝置放行後只把改到的零件寫進停車保全基準")
boot()
serverMode = true
local P, CG = MVM.Parked, MVM.CommandGate
SB.ParkedGuard = MVM.GUARD.ALL
local OW, MB = player("cgown", 1, 1), player("cgmem", 1, 1)
local gv = GH.car(87, nil, nil, { "MDADGPS", "LightCabin" })
gv.parts.LightCabin:setInventoryItem(instanceItem("Base.LightBulb", 2))
local pt = gv.parts
local r = rec(claim(OW, gv).oid)
cmd(OW, "addMember", { expectedOid = r.oid, username = "cgmem", actionBits = MVM.ACTIONS.PASSENGER })
-- 防火牆放行後同一個事件裡才跑處理器（handler）
local function send(p, m, c, args, handler)
    local ok = CG.decide(CG.RULES[m][c], m, c, p, args)
    if ok and handler then handler() end
    return ok
end
GH.tick()
check(GH.armed(gv), "布防")
local base = P.R.tracked[87].base
-- 只改狀態的指令（成員把鑰匙插上車門）：動作前被撞、還沒補回的引擎照補
pt.Engine.cond = 40
check(send(MB, "vehicle", "putKeyOnDoor", { vehicle = gv.id }) == true, "搭乘權限的成員插鑰匙：放行")
GH.tick(P.RESTORE_MS)
check(pt.Engine.cond == 90 and base.Engine.cond == 90, "只改狀態的指令：不重記，引擎照樣補回 90")
-- 會改零件的指令（車主修車門）：車門寫進基準，其他零件待補的損傷照補
pt.Engine.cond = 40
check(send(OW, "vehicle", "fixPart", { vehicle = gv.id, part = "DoorFrontLeft", condition = 100 },
    function() pt.DoorFrontLeft.cond = 100 end) == true, "車主修車門：放行")
GH.tick(P.RESTORE_MS)
check(base.DoorFrontLeft.cond == 100 and pt.Engine.cond == 90, "修車門的指令：車門基準 100，引擎照樣補回 90")
-- 同一個 tick 內同一台車兩道指令：兩筆都算、各算一次
local d0 = base.DoorFrontLeft.cond
local hit10 = function() pt.DoorFrontLeft.cond = pt.DoorFrontLeft.cond - 10 end
check(send(OW, "VRO_vehicle", "doFix", { vehicleId = gv.id }, hit10) and send(OW, "VRO_vehicle", "doFix", { vehicleId = gv.id }, hit10),
    "同一 tick 兩道指令：放行")
MVM.Parked.tick() -- 不推時間：結算在 TICK_MS 節流之前，每個 tick 都跑
check(base.DoorFrontLeft.cond == d0 - 20 and P.R.tracked[87].pending == nil, "同一 tick 兩道指令：下一個 tick 就結算，基準 −20（各算一次）")
-- 指令等結算時另有動作防護的 snap／settle：動作那筆不被指令再算一次，指令那筆也不被吃掉
local e0 = base.Engine.cond
send(OW, "VRO_vehicle", "doFix", { vehicleId = gv.id }, function() pt.Engine.cond = pt.Engine.cond - 10 end)
local s = P.snap(gv, nil)
pt.Engine.cond = pt.Engine.cond - 5
P.settle(s)
GH.tick()
check(base.Engine.cond == e0 - 15, "指令 −10 與動作 −5 疊在同一 tick：基準 −15")
-- 照發生順序結算：指令扣到 80、同一 tick 的動作修到 85 → 基準 85（合在一起算是 80）
base.DoorFrontLeft.cond, pt.DoorFrontLeft.cond = 90, 90
send(OW, "VRO_vehicle", "doFix", { vehicleId = gv.id }, function() pt.DoorFrontLeft.cond = 80 end)
s = P.snap(gv, nil)
pt.DoorFrontLeft.cond = 85
P.settle(s)
GH.tick()
check(base.DoorFrontLeft.cond == 85, "指令扣、動作修：照順序結算，基準 85")
-- 待補 40 時兩道指令：先修到 70、再扣到 60 → 基準 80（合在一起算是 90）
base.DoorFrontLeft.cond, pt.DoorFrontLeft.cond = 90, 50
send(OW, "VRO_vehicle", "doFix", { vehicleId = gv.id }, function() pt.DoorFrontLeft.cond = 70 end)
send(OW, "VRO_vehicle", "doFix", { vehicleId = gv.id }, function() pt.DoorFrontLeft.cond = 60 end)
GH.tick()
check(base.DoorFrontLeft.cond == 80, "先修後扣的兩道指令：照順序結算，基準 80")
-- 動作裡先修、再送只改狀態的指令（較晚開、較晚結）：修好的不被指令那份退回
base.DoorFrontLeft.cond, pt.DoorFrontLeft.cond = 70, 70
s = P.snap(gv, nil)
pt.DoorFrontLeft.cond = 80
send(OW, "vehicle", "putKeyOnDoor", { vehicle = gv.id })
P.settle(s)
GH.tick()
check(base.DoorFrontLeft.cond == 80, "動作裡修好後送指令：基準 80（不退回 70）")
-- 同上，指令在動作裡扣：待補的損傷不變成基準
base.Engine.cond, pt.Engine.cond = 90, 50
s = P.snap(gv, nil)
pt.Engine.cond = 70
send(OW, "VRO_vehicle", "doFix", { vehicleId = gv.id }, function() pt.Engine.cond = 65 end)
P.settle(s)
GH.tick()
check(base.Engine.cond == 85, "動作裡修、指令再扣 5：基準 85（攻擊者的 20 點不變成基準）")
-- 動作裡送的指令扣了 5（較晚開）：動作只算到指令開的那一刻，扣 5 只算一次
base.Engine.cond, pt.Engine.cond = 80, 80
s = P.snap(gv, nil)
send(OW, "VRO_vehicle", "doFix", { vehicleId = gv.id }, function() pt.Engine.cond = 75 end)
P.settle(s)
GH.tick()
check(base.Engine.cond == 75, "動作裡的指令扣 5：基準 75（不是 70）")
-- 兩層 snap（裡面那層先結）：外層扣掉裡層已算的那筆
base.Engine.cond, pt.Engine.cond = 80, 80
local outer = P.snap(gv, nil)
s = P.snap(gv, nil)
pt.Engine.cond = 75
P.settle(s); P.settle(outer)
check(base.Engine.cond == 75, "兩層 snap：裡層扣 5，外層不再算一次（基準 75）")
-- 把零件設成定值的指令（車內燈打破設 0）：那個零件改認 0，待補的不加回去
base.LightCabin.cond, pt.LightCabin.cond = 90, 40
check(send(OW, "commonlib", "bulbSmash", { vehicle = gv.id }, function() pt.LightCabin.cond = 0 end) == true, "車主打破車內燈：放行")
GH.tick(P.RESTORE_MS)
check(base.LightCabin.cond == 0 and pt.LightCabin.cond == 0, "車內燈設 0：基準 0，不補回（差值法會留 50）")
-- AutoDrive 換裝置：換上的裝置改認，待補的引擎照補
local eb = base.Engine.cond
pt.Engine.cond = eb - 30
MDAD.onApply = function(v, _, _, itemId) if itemId == 77 then v.parts.MDADGPS:setInventoryItem(instanceItem("Base.Radio", 1)) end end
check(MDAD.applyDeviceChange(OW, gv, "nav", true, 77) == true, "車主裝 GPS：放行")
MDAD.onApply = nil
local gps = pt.MDADGPS.item
check(gps ~= nil, "換裝置：要裝的物品轉給 AutoDrive")
GH.tick(P.RESTORE_MS)
check(base.MDADGPS.itemId == gps:getID() and pt.Engine.cond == eb and base.Engine.cond == eb, "換裝置：GPS 改認新件，引擎照樣補回")
end)();

(function()
out("情境 G2：保全名額 SLOTS（setGuard、排名 ON／OVER、管理指令、總表）")
boot()
local P = MVM.Parked
SB.ParkedGuard, SB.GuardSlotsPerPlayer = MVM.GUARD.SLOTS, 1
local ADM, OW, ST, MB = player("sadm", 1, 1, { admin = true }), player("sown", 1, 1), player("sstr", 1, 1), player("smem", 1, 1)
cmd(OW, "fleetSubscribe", {}, false)
local c1, c2, c3 = GH.car(91), GH.car(92), GH.car(93)
local r1 = rec(claim(OW, c1).oid); nowMs = nowMs + 1000
local r2 = rec(claim(OW, c2).oid); nowMs = nowMs + 1000
local r3 = rec(claim(OW, c3).oid)
GH.tick()
check(P.state(r1) == "ON" and P.state(r2) == "OVER" and P.state(r3) == "OVER" and r1.guard == nil
    and GH.armed(c1) and not GH.armed(c2) and not GH.armed(c3),
    "SLOTS 預設：沒選過的車照綁定時間用名額，最早綁定的那台布防、其餘 OVER（車主不必設定）")
local snaps = GH.count(OW, "fleetSnapshot")
local on3 = cmd(OW, "setGuard", { expectedOid = r3.oid, enabled = true })
local g = lastOf(OW, "fleetSnapshot").guard
check(on3.ok and on3.enabled == true and r3.guard == true and r3.guardAtMs == nowMs and GH.count(OW, "fleetSnapshot") == snaps + 1
    and P.state(r3) == "ON" and P.state(r1) == "OVER"
    and g.mode == MVM.GUARD.SLOTS and g.used == 1 and g.base == 1 and g.total == 1 and g.custom == false,
    "車主開一台：排到沒選過的車前面（名額移過來）；ACK enabled，重送車主快照帶 guard（已用＝正在保全的台數）")
GH.tick()
check(GH.armed(c3) and not GH.armed(c1) and c1.parts.Engine.dur == 5, "名額移走的車解除布防、durability 寫回，開的那台布防")
check(cmd(ST, "setGuard", { expectedOid = r2.oid, enabled = true }).reason == "NOT_OWNER" and r2.guard == nil, "別人的車：NOT_OWNER")
check(cmd(OW, "setGuard", { expectedOid = r2.oid, enabled = true }).reason == "GUARD_FULL" and r2.guard == nil,
    "名額都被車主手動開的車用掉再開：GUARD_FULL")
local at3 = r3.guardAtMs
nowMs = nowMs + 1000
check(cmd(OW, "setGuard", { expectedOid = r3.oid, enabled = true }).ok and r3.guardAtMs == at3, "已在保全的車再開：不變（順序不往後排）")
local l0 = #logLines
check(cmd(OW, "adminSetGuardQuota", { usernames = { "sown" }, amount = 2 }).reason == "NOT_ADMIN"
    and O.state().guardOverrides.sown == nil, "非管理員不能設個人保全名額")
local q = cmd(ADM, "adminSetGuardQuota", { usernames = { "sown" }, amount = 2 })
check(q.ok and q.count == 1 and O.state().guardOverrides.sown == 2 and lastOf(OW, "fleetSnapshot").guard.total == 2
    and lastOf(OW, "fleetSnapshot").guard.custom == true and GH.logged(l0, "ADMIN_GUARD", "USER DEFAULT->2", "sadm"),
    "管理員設個人保全名額：guardOverrides、重送該玩家快照、稽核 ADMIN_GUARD")
check(P.state(r3) == "ON" and P.state(r1) == "ON" and P.state(r2) == "OVER", "名額變 2：手動開的那台＋最早綁定的那台，自動補上")
GH.tick()
check(GH.armed(c1) and GH.armed(c3) and not GH.armed(c2), "兩台布防")
local n0 = GH.count(OW, "notice")
cmd(ADM, "adminSetGuardQuota", { usernames = { "sown" }, amount = 1 })
check(P.state(r3) == "ON" and P.state(r1) == "OVER" and r1.guard == nil, "名額調降：手動開的留著，沒選過的先讓出")
check(GH.count(OW, "notice") == n0 + 1 and lastOf(OW, "notice").key == "IGUI_MVM_Guard_Paused" and lastOf(OW, "notice").n == 1,
    "名額變少讓 OVER 變多：通知車主 IGUI_MVM_Guard_Paused（這次多出來的台數）")
GH.tick()
check(GH.armed(c3) and not GH.armed(c1) and c1.parts.Engine.dur == 5, "OVER 的車解除布防、durability 寫回")
nowMs = nowMs + 1000
O.mapSet("quotaOverrides", "sown", 5)
local c4 = GH.car(94)
local r4 = rec(claim(OW, c4).oid)
GH.tick()
check(P.state(r4) == "OVER" and GH.count(OW, "notice") == n0 + 1, "新綁的車排不進名額：OVER，不通知（名額沒變少）")
check(cmd(OW, "addMember", { expectedOid = r3.oid, username = "smem", actionBits = MVM.ACTIONS.PASSENGER }).ok
    and cmd(OW, "addMember", { expectedOid = r1.oid, username = "smem", actionBits = MVM.ACTIONS.PASSENGER }).ok, "分享兩台給成員")
check(S.row(r1, "sown").guard == "OVER" and S.row(r3, "sown").guard == "ON" and S.row(r3, "smem").guard == "ON"
    and S.row(r1, "smem").guard == nil, "列：車主看 ON／OVER，成員只看 ON")
check(cmd(OW, "setGuard", { expectedOid = r3.oid, enabled = false }).ok and r3.guard == false and r3.guardAtMs == nil
    and P.state(r3) == nil and S.row(r3, "sown").guard == nil and P.state(r1) == "ON",
    "關掉手動開的那台：記成關掉（false）不保全，名額讓給最早綁定的車")
GH.tick()
check(not GH.armed(c3) and GH.armed(c1), "關掉的車解除，接手的車布防")
nowMs = nowMs + 1000
GH.tick()
check(P.state(r3) == nil and not GH.armed(c3), "關掉的車之後也不會被自動排回名額")
check(cmd(OW, "setGuard", { expectedOid = r2.oid, enabled = true }).ok and P.state(r2) == "ON" and P.state(r1) == "OVER",
    "沒選過、排不進名額的車開啟：排到前面，原本用名額的預設車讓出")
SB.ParkedGuard = MVM.GUARD.ALL
check(cmd(OW, "setGuard", { expectedOid = r4.oid, enabled = true }).reason == "GUARD_NOT_SLOTS" and r4.guard == nil,
    "模式不是 SLOTS：GUARD_NOT_SLOTS")
check(P.state(r3) == "ON" and P.state(r4) == "ON", "所有綁定的車：不看保全開關，每台都有保全")
SB.ParkedGuard = MVM.GUARD.SLOTS
cmd(ADM, "adminRecover", { expectedOid = r4.oid, op = "RELEASE" })
check(r4.recordState == "RELEASED" and cmd(OW, "setGuard", { expectedOid = r4.oid, enabled = true }).reason == "INVALID_STATE",
    "已結束的紀錄：INVALID_STATE")
-- 使用者 2026-10-06 問「免費改成付費，玩家要重新設定嗎」：不用。所有綁定的車模式下綁的車，切到依保全名額後
-- 最早綁定的直接用名額
local FR = player("sfree", 1, 1)
SB.ParkedGuard = MVM.GUARD.ALL
local f1 = rec(claim(FR, GH.car(95)).oid); nowMs = nowMs + 1000
local f2 = rec(claim(FR, GH.car(96)).oid)
check(P.state(f1) == "ON" and P.state(f2) == "ON", "所有綁定的車：兩台都有保全")
SB.ParkedGuard = MVM.GUARD.SLOTS
check(P.state(f1) == "ON" and P.state(f2) == "OVER" and f1.guard == nil and f2.guard == nil,
    "改成依保全名額（免費 1 台）：不必重新設定，最早綁定的那台直接有保全")
check(cmd(ADM, "adminSetGuardQuota", { usernames = { "sown" }, amount = -1 }).ok and O.state().guardOverrides.sown == nil,
    "個人保全名額 -1：恢復全服預設")

-- 模式與免費名額（沙盒）
local mode0 = SBOX.saves
check(cmd(OW, "adminSetGuardMode", { mode = MVM.GUARD.ALL }).reason == "NOT_ADMIN" and SB.ParkedGuard == MVM.GUARD.SLOTS
    and SBOX.saves == mode0, "非管理員不能改保全模式")
check(cmd(ADM, "adminSetGuardMode", { mode = 4 }).reason == "BAD_ARGS" and cmd(ADM, "adminSetGuardMode", { mode = 0 }).reason == "BAD_ARGS"
    and SBOX.saves == mode0, "保全模式只收 1..3")
SBOX.saveOk = false
local syncs, l1 = GH.count(ST, "sandboxSync"), #logLines
check(cmd(ADM, "adminSetGuardMode", { mode = MVM.GUARD.ALL }).reason == "SAVE_FAILED" and SB.ParkedGuard == MVM.GUARD.SLOTS
    and GH.count(ST, "sandboxSync") == syncs and not GH.logged(l1, "ADMIN_GUARD"), "存檔失敗：改回原值、SAVE_FAILED、不廣播不稽核")
SBOX.saveOk = true
local m = cmd(ADM, "adminSetGuardMode", { mode = MVM.GUARD.ALL })
check(m.ok and m.mode == MVM.GUARD.ALL and SB.ParkedGuard == MVM.GUARD.ALL and SBOX.file.ParkedGuard == MVM.GUARD.ALL
    and lastOf(ST, "sandboxSync").parkedGuard == MVM.GUARD.ALL and lastOf(ST, "sandboxSync").guardSlots == 1
    and GH.logged(l1, "ADMIN_GUARD", "MODE 3->2", "sadm"), "管理員改保全模式：存沙盒檔、廣播 sandboxSync（parkedGuard／guardSlots）、稽核")
check(cmd(ADM, "adminSetGuardMode", { mode = MVM.GUARD.OFF, expected = MVM.GUARD.SLOTS }).reason == "SETTING_CHANGED"
    and SB.ParkedGuard == MVM.GUARD.ALL and cmd(ADM, "adminSetGuardMode", { mode = MVM.GUARD.ALL, expected = MVM.GUARD.ALL }).ok,
    "保全模式帶確認框上的舊值：別的管理員先改了就回 SETTING_CHANGED、不寫入；舊值相符照常")
check(cmd(ADM, "adminSetGuardSlots", { amount = 21 }).reason == "BAD_ARGS", "免費保全名額只收 0..20")
local s = cmd(ADM, "adminSetGuardSlots", { amount = 4 })
check(s.ok and s.amount == 4 and SB.GuardSlotsPerPlayer == 4 and SBOX.file.GuardSlotsPerPlayer == 4
    and lastOf(ST, "sandboxSync").guardSlots == 4 and GH.logged(l1, "ADMIN_GUARD", "SLOTS 1->4"), "管理員改免費保全名額：存檔、同步、稽核")
l1 = #logLines
SB.ParkedGuard = MVM.GUARD.SLOTS -- 原版沙盒 UI 直接改掉
S.watchSandbox()
check(GH.logged(l1, "ADMIN_GUARD", "SANDBOX", "MODE 2->3"), "每分鐘比對沙盒：原版 UI 改了保全模式也稽核（actor SANDBOX）")
cmd(ADM, "adminSetGuardQuota", { usernames = { "smem" }, amount = 0 })
cmd(ADM, "adminList", {}, false)
local meta = lastOf(ADM, "adminSnapshot")
local pl = {}
for _, p in ipairs(meta.players) do pl[p.user] = p end
check(meta.guardMode == MVM.GUARD.SLOTS and meta.guardSlots == 4 and pl.sown.guardBase == 4 and pl.sown.guardCustom == false
    and pl.sown.guardUsed == 2 and pl.sown.guardLimit == 4 and pl.smem.guardBase == 0 and pl.smem.guardCustom == true,
    "管理員總表：模式、免費名額；SLOTS 時每位玩家帶保全名額（基本、個人設定、已用＝正在保全的台數：預設 1＋手動開 1，關掉與已結束的不算）")
SB.ParkedGuard = MVM.GUARD.ALL
cmd(ADM, "adminList", {}, false)
meta = lastOf(ADM, "adminSnapshot")
pl = {}
for _, p in ipairs(meta.players) do pl[p.user] = p end
check(meta.guardMode == MVM.GUARD.ALL and pl.sown.guardBase == nil and pl.sown.guardUsed == nil, "不是 SLOTS：玩家不帶保全名額欄位")
SB.ParkedGuard, SB.GuardSlotsPerPlayer, SBOX.values = MVM.GUARD.ALL, 1, {}
end)();

(function()
out("情境 G3：砸窗被指令防火牆擋（保全中／沒保全的提示與車主通知、節流、車主自己的指令 touch）")
boot()
local CG, P = MVM.CommandGate, MVM.Parked
for k in pairs(CG.R.notified) do CG.R.notified[k] = nil end
SB.ParkedGuard = MVM.GUARD.ALL
local OW, ST, ST2 = player("wown", 1, 1), player("wstr", 1, 1), player("wstr2", 1, 1)
local v = GH.car(101)
local r = rec(claim(OW, v).oid)
GH.tick()
local function hit(p)
    nowMs = nowMs + CG.NOTIFY_MS
    fire("OnClientCommand", "vehicle", "damageWindow", p, { vehicle = v.id, part = "WindowFrontLeft", amount = 100 })
end
hit(ST)
local enf, note = lastOf(ST, "enforcement"), lastOf(OW, "notice")
check(enf and enf.action == "CMD:vehicle.damageWindow" and enf.guard == true and enf.oid == r.oid,
    "陌生人砸布防中的車：enforcement 帶 guard = true")
check(note and note.key == "IGUI_MVM_Attack_Guarded" and note.oid == r.oid and note.who == "wstr" and note.bad == true,
    "車主收到 IGUI_MVM_Attack_Guarded（哪台車、誰）")
local n0, e0 = GH.count(OW, "notice"), GH.count(ST, "enforcement")
hit(ST)
check(GH.count(OW, "notice") == n0 and GH.count(ST, "enforcement") == e0 + 1 and lastOf(ST, "enforcement").guard == true,
    "同一攻擊者 60 秒內再砸：攻擊者照樣收到提示，車主不重複通知")
v.seats[0] = OW
GH.tick()
hit(ST2)
enf, note = lastOf(ST2, "enforcement"), lastOf(OW, "notice")
check(enf and enf.guard == false and note.key == "IGUI_MVM_Attack_Unguarded" and note.who == "wstr2" and GH.count(OW, "notice") == n0 + 1,
    "受保護但沒布防（車主在車上）：guard = false，車主收到 IGUI_MVM_Attack_Unguarded")
v.seats[0] = nil
GH.tick()
local e1 = GH.count(OW, "enforcement")
hit(OW)
check(GH.count(OW, "enforcement") == e1 and GH.count(OW, "notice") == n0 + 1, "車主自己砸：放行，不提示也不算被攻擊")
v.parts.WindowFrontLeft.item = nil -- 原版處理器接著把窗打破
GH.tick()
GH.tick(P.RESTORE_MS)
check(v.parts.WindowFrontLeft.item == nil and GH.armed(v), "放行的指令 touch：下次檢查改認為基準，不補窗")
end)();

(function()
out("情境 G3b：客戶端回報打到車（hitReport：有武器、範圍內、同樓層、不能拆零件才算；照砸窗提示攻擊者、通知車主）")
boot()
local CG = MVM.CommandGate
for k in pairs(CG.R.notified) do CG.R.notified[k] = nil end
SB.ParkedGuard = MVM.GUARD.ALL
local OW, ST, ST2, ST3, MB = player("hown", 1, 1), player("hstr", 1, 1), player("hstr2", 1, 1), player("hstr3", 1, 1), player("hmem", 1, 1)
local axe = { _cls = "HandWeapon" }
function axe:getMaxRange() return 1.5 end
OW.hand, ST.hand, ST2.hand, MB.hand = axe, axe, axe, axe
local v, loose = GH.car(121), GH.car(122)
local r = rec(claim(OW, v).oid)
cmd(OW, "addMember", { expectedOid = r.oid, username = "hmem", actionBits = MVM.ACTIONS.SALVAGE })
GH.tick()
local function report(p, id)
    nowMs = nowMs + CG.NOTIFY_MS
    fire("OnClientCommand", MVM.MODULE, "hitReport", p, { protocol = MVM.PROTOCOL, vehicleId = id or v.id })
end
local function counts() return GH.count(OW, "notice"), GH.count(ST3, "enforcement") end
report(ST)
local enf, note = lastOf(ST, "enforcement"), lastOf(OW, "notice")
check(enf and enf.action == "HIT" and enf.guard == true and enf.oid == r.oid and enf.reason == "NOT_AUTHORIZED",
    "陌生人回報打到布防中的車：enforcement（HIT、guard = true）")
check(note and note.key == "IGUI_MVM_Attack_Guarded" and note.oid == r.oid and note.who == "hstr" and note.bad == true,
    "車主收到 IGUI_MVM_Attack_Guarded（哪台車、誰）")
local n0, e0 = GH.count(OW, "notice"), GH.count(ST, "enforcement")
report(ST)
check(GH.count(OW, "notice") == n0 and GH.count(ST, "enforcement") == e0 + 1, "同一攻擊者 60 秒內再回報：攻擊者照樣提示，車主不重複通知")
v.seats[0] = OW
GH.tick()
report(ST2)
enf, note = lastOf(ST2, "enforcement"), lastOf(OW, "notice")
check(enf and enf.guard == false and note.key == "IGUI_MVM_Attack_Unguarded" and note.who == "hstr2" and GH.count(OW, "notice") == n0 + 1,
    "沒布防（車主在車上）：guard = false，車主收到 IGUI_MVM_Attack_Unguarded")
v.seats[0] = nil
GH.tick()
local eo, em = GH.count(OW, "enforcement"), GH.count(MB, "enforcement")
report(OW)
report(MB)
check(GH.count(OW, "enforcement") == eo and GH.count(MB, "enforcement") == em and GH.count(OW, "notice") == n0 + 1,
    "車主、有拆零件權限的成員回報：不提示也不算被攻擊")
local n1, e1 = counts()
report(ST3)
ST3.hand = { _cls = "InventoryItem" }
report(ST3)
ST3.hand = axe
local edge = CG.hitReach(axe)
ST3.x = v.x + edge + 0.5
report(ST3)
ST3.x, ST3.z = v.x, 1
report(ST3)
ST3.z = 0
report(ST3, loose.id)
report(ST3, 999)
report(ST3, 1.5)
check(select(1, counts()) == n1 and select(2, counts()) == e1,
    "不算數：空手、拿的不是武器、超出武器射程＋10 格、不同樓層、沒綁定的車、不存在的車、id 不是整數")
ST3.x = v.x + edge - 0.5
report(ST3)
note = lastOf(OW, "notice")
check(GH.count(OW, "notice") == n1 + 1 and note.who == "hstr3" and GH.count(ST3, "enforcement") == e1 + 1,
    "範圍內（武器射程＋10 格以內）：算數")
end)();

(function()
out("情境 G4：車上收音機（ISRadioAction adapter：耳機＝置物、其他＝搭乘；手持收音機不管）")
boot()
vclass("ISRadioAction", { "complete" })
G.install("G4")
local OW, ST, MB = player("rdown", 1, 1), player("rdstr", 1, 1), player("rdmem", 1, 1)
local v = vehicle(111, 1101, 9101, "Base.CarNormal", 1, 1, { "Engine", "Radio" })
local r = rec(claim(OW, v).oid)
cmd(OW, "addMember", { expectedOid = r.oid, username = "rdmem", actionBits = MVM.ACTIONS.PASSENGER })
local function radio(p, mode, device)
    intent(p, "ISRadioAction", v, "Radio")
    return stage(A("ISRadioAction", { character = p, mode = mode, device = device or v.parts.Radio }), "complete")
end
local function ran() return calls("ISRadioAction.complete") end
local n = ran()
check(radio(ST, "AddHeadphones") == false and radio(ST, "RemoveHeadphones") == false and radio(ST, "ToggleOnOff") == false and ran() == n
    and lastOf(ST, "enforcement").reason == "NOT_AUTHORIZED", "陌生人：受保護車上的收音機裝／拆耳機、開關都拒絕，原版 complete 沒跑")
check(radio(OW, "RemoveHeadphones") == true and radio(OW, "ToggleOnOff") == true and ran() == n + 2, "車主：放行")
check(stage(A("ISRadioAction", { character = OW, mode = "AddHeadphones", device = v.parts.Radio }), "complete") == false and ran() == n + 2,
    "車主沒有 intent（冒充）：拒絕")
check(radio(MB, "ToggleOnOff") == true and ran() == n + 3, "只有搭乘權限的成員：可以開關、調台")
check(radio(MB, "RemoveHeadphones") == false and radio(MB, "AddHeadphones") == false and ran() == n + 3, "只有搭乘權限的成員：不能拿走或裝上耳機（要置物）")
local handheld = { _cls = "Radio" }
check(stage(A("ISRadioAction", { character = ST, mode = "RemoveHeadphones", device = handheld }), "complete") == true and ran() == n + 4,
    "手持／擺在地上的收音機（不是車輛零件）：照原版")
ISRadioAction = nil
end)();

(function()
out("情境 G5：配鑰匙要管理權限（熱線、拆除短接照駕駛權限）；坐在車上的人開得了自己座位的門")
boot()
G.install("G5")
local OW, DR, ST = player("kyown", 1, 1), player("kydrv", 1, 1), player("kystr", 1, 1)
local v = vehicle(112, 1102, 9102, "Base.CarNormal", 1, 1, { "Engine", "DoorFrontLeft", "DoorFrontRight", "TrunkDoor" })
v.seatDoors = { [0] = v.parts.DoorFrontLeft, [1] = v.parts.DoorFrontRight }
local r = rec(claim(OW, v).oid)
cmd(OW, "addMember", { expectedOid = r.oid, username = "kydrv", actionBits = MVM.ACTIONS.DRIVE })
local function sit(p, seat) v:exit(p); if seat then v.seats[seat], p.vehicle = p, v end end
local function hot(p, anycar)
    intent(p, "ISHotwireVehicle", v)
    return stage(A("ISHotwireVehicle", { character = p, anycar = anycar }), "complete")
end
local function ran() return calls("ISHotwireVehicle.complete") end
local function manageDenies()
    local n = 0
    for key, count in pairs(O.R.denyAgg) do if key:find("kydrv|MANAGE|", 1, true) then n = n + count end end
    return n
end
sit(DR, 0)
local n, d = ran(), manageDenies()
check(hot(DR, { job = "make" }) == false and ran() == n and manageDenies() == d + 1 and lastOf(DR, "enforcement").reason == "NOT_AUTHORIZED",
    "有駕駛權限的成員配鑰匙：拒絕（要管理權限），原版 complete 沒跑")
check(hot(DR, { job = "unwire" }) == true and hot(DR, nil) == true and hot(DR, "make") == true and ran() == n + 3,
    "有駕駛權限的成員：拆除短接、原版熱線（沒有 anycar 或不是表）照舊放行")
sit(DR, nil); sit(ST, 0)
check(hot(ST, nil) == false and hot(ST, { job = "make" }) == false and ran() == n + 3, "陌生人：熱線與配鑰匙都拒絕")
sit(ST, nil); sit(OW, 0)
check(hot(OW, { job = "make" }) == true and ran() == n + 4, "車主：配得到鑰匙")
sit(OW, nil)
-- 下車：沒權限的人坐在車上，只放行自己座位那扇門的開門與解鎖
local function door(p, cls, pid, noIntent)
    if not noIntent then intent(p, cls, v, pid) end
    return stage(A(cls, { character = p, part = v.parts[pid], vehicle = v }), "complete")
end
local CG = MVM.CommandGate
local function doorCmd(p, pid, open)
    return (CG.decide(CG.RULES.vehicle.setDoorOpen, "vehicle", "setDoorOpen", p, { vehicle = v.id, part = pid, open = open }))
end
check(door(ST, "ISOpenVehicleDoor", "DoorFrontLeft") == false and doorCmd(ST, "DoorFrontLeft", true) == false, "陌生人站在車外：開門照舊拒絕")
sit(ST, 0)
v.parts.DoorFrontLeft.door.locked, v.previouslyEntered = true, nil
check(door(ST, "ISOpenVehicleDoor", "DoorFrontLeft") == true and door(ST, "ISUnlockVehicleDoor", "DoorFrontLeft") == true,
    "陌生人坐在駕駛座：自己座位的門開得了、解得了鎖（原版下車要先開門）")
check(v.parts.DoorFrontLeft.door.locked == false and v.previouslyEntered == true, "照樣走虛擬鑰匙：權威解鎖、開門不觸發警報")
check(doorCmd(ST, "DoorFrontLeft", true) == true and doorCmd(ST, "DoorFrontLeft", false) == false and doorCmd(ST, "DoorFrontRight", true) == false
    and doorCmd(ST, "TrunkDoor", true) == false, "門動畫同步指令（setDoorOpen）：自己座位的門開門放行，關門、別的門、後車廂照舊拒絕")
check(select(2, CG.decide(CG.RULES.vehicle.setDoorOpen, "vehicle", "setDoorOpen", ST, { vehicle = v.id + 0.5, part = "DoorFrontLeft", open = true })) == "BAD_ID",
    "setDoorOpen 的車輛 id 不是整數：坐在車上也照樣 BAD_ID")
check(door(ST, "ISOpenVehicleDoor", "DoorFrontRight") == false and door(ST, "ISOpenVehicleDoor", "TrunkDoor") == false
    and door(ST, "ISCloseVehicleDoor", "DoorFrontLeft") == false, "別的座位的門、後車廂、關門照舊拒絕")
-- 用解鎖測：開門那類在車外被拒時留了一筆沒消費的 intent
check(door(ST, "ISUnlockVehicleDoor", "DoorFrontLeft", true) == false, "沒有 intent（冒充車上的人）：拒絕")
sit(ST, nil); sit(OW, 1)
r.lock = "RENT"
check(door(OW, "ISOpenVehicleDoor", "DoorFrontRight") == true and door(OW, "ISOpenVehicleDoor", "DoorFrontLeft") == false
    and lastOf(OW, "enforcement").reason == "RENT_LOCKED", "租用到期鎖住時車主坐在車上：開得了自己座位的門，其他門照樣鎖住")
r.lock = nil
sit(OW, nil)
end)();

(function()
out("情境 LK：鎖／解鎖一扇門＝開那扇門的權限；單機解鎖在 start 判定、被拒後停下這一串；只問不做（query）不記拒絕")
boot()
G.install("LK")
local OW, MB, ST = player("lkown", 1, 1), player("lkmem", 1, 1), player("lkstr", 1, 1)
local v = GH.car(114)
for _, pid in ipairs({ "EngineDoor", "TrunkDoor" }) do
    local pt = part(pid); pt.vehicle = v; v.parts[pid] = pt; v.order[#v.order + 1] = pt
end
local r = rec(claim(OW, v).oid)
local function give(names)
    local n = 0
    for _, a in ipairs(names) do n = n + MVM.ACTIONS[a] end
    r.grants = { { user = "lkmem", bits = n } }
end
-- 回 complete 的結果與之後門鎖狀態（假的上鎖 complete 不改鎖，用回傳值判）
local function act(p, cls, pid, locked)
    v.parts[pid].door.locked = locked
    intent(p, cls, v, pid)
    local ok = stage(A(cls, { character = p, part = v.parts[pid], vehicle = v }), "complete")
    return ok, v.parts[pid].door.locked
end
give({ "PASSENGER", "DRIVE" })
local u1, l1 = act(MB, "ISUnlockVehicleDoor", "EngineDoor", true)
local u2, l2 = act(MB, "ISUnlockVehicleDoor", "TrunkDoor", true)
local k1 = act(MB, "ISLockVehicleDoor", "EngineDoor", false)
local k2 = act(MB, "ISLockVehicleDoor", "TrunkDoor", false)
local u3, l3 = act(MB, "ISUnlockVehicleDoor", "DoorFrontLeft", true)
check(u1 == false and l1 == true and u2 == false and l2 == true and k1 == false and k2 == false and u3 == true and l3 == false,
    "只有搭乘與駕駛：前蓋、後車廂鎖不了也解不開（鎖不變），車門照舊解得開")
give({ "REPAIR" })
local u4, l4 = act(MB, "ISUnlockVehicleDoor", "EngineDoor", true)
local k4 = act(MB, "ISLockVehicleDoor", "EngineDoor", false)
give({ "SALVAGE" })
local u5, l5 = act(MB, "ISUnlockVehicleDoor", "EngineDoor", true)
local u6, l6 = act(MB, "ISUnlockVehicleDoor", "TrunkDoor", true)
check(u4 == true and l4 == false and k4 == true and u5 == true and l5 == false and u6 == false and l6 == true,
    "只有修理或只有拆零件：前蓋解得開（虛擬鑰匙）、鎖得上，後車廂不行")
give({ "CARGO" })
local u7, l7 = act(MB, "ISUnlockVehicleDoor", "TrunkDoor", true)
local k7 = act(MB, "ISLockVehicleDoor", "TrunkDoor", false)
local u8 = act(MB, "ISUnlockVehicleDoor", "EngineDoor", true)
check(u7 == true and l7 == false and k7 == true and u8 == false, "只有載貨：後車廂解得開、鎖得上，前蓋不行")
give({ "PASSENGER" })
intent(MB, "ISLockDoors", v)
check(stage(A("ISLockDoors", { character = MB, vehicle = v }), "complete") == true, "整車上鎖（ISLockDoors）照舊只要搭乘")

-- (g) context.query：只問不做，不記拒絕、不寫越權稽核；沒帶 query 或只帶 silent 照舊記
r.grants = {}
local function denies(who)
    local n = 0
    for key, c in pairs(O.R.denyAgg) do if key:find(who .. "|", 1, true) == 1 then n = n + c end end
    return n
end
local d0 = denies("lkstr")
local q1 = O.canUse(ST, v, "DRIVE", { query = true })
local d1 = denies("lkstr")
O.canUse(ST, v, "DRIVE", { silent = true })
local d2 = denies("lkstr")
O.canUse(ST, v, "DRIVE")
check(q1 == false and d1 == d0 and d2 == d0 + 1 and denies("lkstr") == d0 + 2, "query：拒絕不記；只帶 silent 與不帶照舊記")
r.lock = "RENT"
local q2, why2 = O.canUse(OW, v, "DRIVE", { query = true })
r.lock = nil
check(q2 == false and why2 == "RENT_LOCKED" and denies("lkown") == 0, "query：租用鎖定照樣回 RENT_LOCKED，不記拒絕")
local ADM = player("lkadm", 1, 1, { admin = true })
O.setOverride(ADM, true)
local n0 = #logLines
local q3, why3 = O.canUse(ADM, v, "DRIVE", { query = true })
local quiet = not GH.logged(n0, "ADMIN_BYPASS")
O.canUse(ADM, v, "DRIVE")
check(q3 == true and why3 == "ADMIN" and quiet and GH.logged(n0, "ADMIN_BYPASS"), "query：越權中的管理員放行、不寫 ADMIN_BYPASS；不帶 query 照寫")
r.grants = { { user = "lkmem", bits = MVM.ACTIONS.SALVAGE }, { user = "lkadm", bits = MVM.ACTIONS.SALVAGE } }
local dm, n1 = denies("lkmem"), #logLines
local u9 = act(MB, "ISUnlockVehicleDoor", "EngineDoor", true)
local u10 = act(ADM, "ISUnlockVehicleDoor", "EngineDoor", true)
r.grants = {}
local function bypasses(from, to)
    local c = 0
    for i = from + 1, to do if logLines[i]:find("ADMIN_BYPASS", 1, true) then c = c + 1 end end
    return c
end
local n2 = #logLines
local u11 = act(ADM, "ISUnlockVehicleDoor", "EngineDoor", true)
check(u9 == true and u10 == true and denies("lkmem") == dm and bypasses(n1, n2) == 0 and u11 == true and bypasses(n2, #logLines) == 1,
    "前蓋多選一（修理或拆零件）：只有拆零件的成員、越權中但有拆零件分享的管理員放行，不記修理的拒絕、不寫 ADMIN_BYPASS；沒有分享的越權管理員只寫一筆")
local function lockedBypass(bits, pid)
    r.grants, r.lock = { { user = "lkadm", bits = bits } }, "RENT"
    local n = #logLines
    local ok = act(ADM, "ISUnlockVehicleDoor", pid, true)
    r.grants, r.lock = {}, nil
    return ok == true and bypasses(n, #logLines) == 1
end
check(lockedBypass(MVM.ACTIONS.SALVAGE, "EngineDoor") and lockedBypass(MVM.ACTIONS.REPAIR, "EngineDoor")
    and lockedBypass(MVM.ACTIONS.REPAIR + MVM.ACTIONS.SALVAGE, "EngineDoor") and lockedBypass(MVM.ACTIONS.CARGO, "TrunkDoor"),
    "租用鎖定的車：有分享的越權管理員放行也寫一筆 ADMIN_BYPASS（越過的是鎖定；前蓋不論分享哪一種、後車廂單一權限都一樣）")
do -- 第三方 adapter 的 action 函式回沒登記的動作碼：綁定的車拒絕，沒綁定的車照原版
    vclass("LKBogus", { "complete" })
    MinidoracatVehicleManagerAPI.registerActionAdapter({ class = "LKBogus", action = function() return "BOGUS" end,
        vehicleOf = function(a) return a.vehicle end, stages = { "complete" } })
    G.install("LK-bogus")
    local free = GH.car(115)
    intent(ST, "LKBogus", v)
    local onClaimed = stage(A("LKBogus", { character = ST, vehicle = v }), "complete")
    local onFree = stage(A("LKBogus", { character = ST, vehicle = free }), "complete")
    check(onClaimed == false and calls("LKBogus.complete") == 1 and onFree == true,
        "adapter 回沒登記的動作碼：綁定的車拒絕（原版不跑），沒綁定的車照原版")
end
O.setOverride(ADM, false)
v.seats[1], ST.vehicle = ST, v
local d3 = denies("lkstr")
GH.tick(); GH.tick()
check(denies("lkstr") == d3, "停車保全看乘員有沒有權限是只問：沒權限的乘客不累計拒絕")
v:exit(ST)

-- (c)(d) 單機：解鎖在 start 判定（原版在 start 就切換鎖），被拒後停下這一串；每個動作只提示一次
serverMode = false -- 單機的身分是 local:0：lkown 的車對本機玩家是別人的車
local got, cleared = {}, 0
local keepReceive = MVM.clientReceive
MVM.clientReceive = function(command, payload) if command == "enforcement" then got[#got + 1] = payload end end
ISTimedActionQueue = { queues = {}, clear = function() cleared = cleared + 1 end }
local function sp(cls, pid, locked, nextAction)
    v.parts[pid].door.locked = locked
    ISTimedActionQueue.queues[ST] = { queue = { nextAction } }
    local a = A(cls, { character = ST, part = v.parts[pid], vehicle = v, action = {} })
    a.forceStop = function(self) self.stopped = (self.stopped or 0) + 1 end
    return a
end
ST.hasKey = true
local s0, g0 = calls("ISUnlockVehicleDoor.start"), #got
local a1 = sp("ISUnlockVehicleDoor", "DoorFrontLeft", true, {})
stage(a1, "start")
check(calls("ISUnlockVehicleDoor.start") == s0 and v.parts.DoorFrontLeft.door.locked == true and a1.stopped == 1 and cleared == 0,
    "單機：別人的車、手上有鑰匙，解鎖在 start 就被擋（原版沒跑、鎖不變、動作停下）")
stage(a1, "complete")
check(#got == g0 + 1 and got[#got].reason == "NOT_AUTHORIZED", "單機：同一個動作 start、complete 都被擋，只提示一次")
ST.hasKey = false
r.ownerUser = "local:0"
local a2 = sp("ISUnlockVehicleDoor", "DoorFrontLeft", true, {})
stage(a2, "start")
check(v.parts.DoorFrontLeft.door.locked == false and a2.stopped == nil and a2.forceValid == true and stage(a2, "complete") == true,
    "單機：車主沒帶鑰匙，虛擬鑰匙在 start 就解開")
SB.VirtualKey = false
local a3 = sp("ISUnlockVehicleDoor", "DoorFrontLeft", true, {})
stage(a3, "start")
SB.VirtualKey = true
check(v.parts.DoorFrontLeft.door.locked == true and a3.stopped == 1, "單機：虛擬鑰匙關閉時照原版（沒鑰匙解不開）")
do -- 單機按 W：車輛控制器在 Java 直接發動，沒鑰匙只放圖示；看到圖示剛出現才補發動（G.keylessStart）
    local ICON = " [img=media/ui/CarKey_none.png]" -- BaseVehicle.java:7609、7622
    local say, cond, quality, starts, fails = nil, 100, 100, 0, 0
    function ST:getSayLine() return say end
    function ST:SayDebug(text) say = text end
    function v:isEngineRunning() return self.running == true end
    function v:getEngineCondition() return cond end
    function v:getEngineQuality() return quality end
    function v:engineDoStarting() starts = starts + 1 end
    local realStart = v.tryStartEngine
    function v:tryStartEngine(key) if key == true then fails = fails + 1 end end
    local seat0 = v.seats[0]
    v.seats[0], ST.vehicle = ST, v
    local function press(ticks) -- 按一次 W：原版放圖示，跑幾個 tick；回 發動次數/失敗次數/圖示還在不在
        starts, fails, say = 0, 0, ICON
        for _ = 1, ticks or 3 do G.keylessStart(ST) end
        local icon = say == ICON
        say = nil
        G.keylessStart(ST) -- 圖示消失
        return starts .. "/" .. fails .. "/" .. tostring(icon)
    end
    check(press() == "1/0/false" and press() == "1/0/false", "單機按 W：車主沒帶鑰匙，每按一次補發動一次，圖示同一個 tick 清掉")
    cond = 0
    local worn = press()
    cond, quality = 100, 0
    local poor = press()
    quality = 100
    check(worn == "0/1/false" and poor == "0/1/false", "單機按 W：引擎耐久或品質是 0，走原版的發動失敗")
    G.keylessStart(ST)
    check(starts == 0 and fails == 1, "單機按 W：沒有圖示就什麼都不做")
    SB.VirtualKey = false
    local off = press()
    SB.VirtualKey = true
    r.ownerUser = "lkown"
    local theirs = press()
    r.publicBits = MVM.ACTIONS.DRIVE
    local pub = press()
    r.publicBits, r.ownerUser = nil, "local:0"
    r.lock = "RENT"
    local rent = press()
    r.lock = nil
    check(off == "0/0/true" and theirs == "0/0/true" and rent == "0/0/true" and pub == "1/0/false",
        "單機按 W：虛擬鑰匙關閉、別人的車、租用鎖定的車都不發動，圖示留著；公開駕駛的車會發動")
    v.starting = true
    local again = press()
    v.starting, v.running = nil, true
    local going = press()
    v.running, v.seats[0], v.seats[1] = nil, nil, ST
    local rider = press()
    v.seats[0], v.seats[1], ST.vehicle = ST, nil, nil
    local outside = press()
    check(again == "0/0/true" and going == "0/0/true" and rider == "0/0/true" and outside == "0/0/true",
        "單機按 W：引擎已在發動或運轉、坐副駕、不在車上時都不補")
    -- 舊圖示還沒消失（約 2.6 秒）就換到自己的車：不能自己發動，要清掉，下次按 W 才看得出來
    starts, say = 0, ICON
    G.keylessStart(ST)
    ST.vehicle = v
    G.keylessStart(ST)
    local stale = starts == 0 and say == ""
    say = ICON
    G.keylessStart(ST)
    check(stale and starts == 1 and say == "", "單機按 W：從別台車帶過來的舊圖示只清掉、不發動，緊接著按 W 就發動")
    v.tryStartEngine, v.seats[0], ST.vehicle, say = realStart, seat0, nil, nil
end
do -- 單機：和按 W 落在同一幀的事。一幀的順序照 Java：控制器試發動 → 問四個輪胎能不能開 → 計時動作（按 N、圓盤、儀表板）→ 收音機台詞 → OnTick
    local ICON = " [img=media/ui/CarKey_none.png]"
    local say, state, charge, broken, starts, fails, fair = nil, "Idle", 1, false, 0, 0, true
    function ST:getSayLine() return say end
    function ST:SayDebug(text) say = text end
    function v:isEngineRunning() return false end
    function v:isEngineStarted() return state ~= "Idle" end
    function v:getEngineCondition() return broken and 0 or 100 end
    function v:getEngineQuality() return 100 end
    function v:engineDoStarting() state, starts = "Starting", starts + 1 end
    local function java(_, key) -- BaseVehicle.java:7586-7628（單人）
        if broken then
            if key then state, fails = "Failed", fails + 1 else say = ICON end
        elseif state == "Idle" then
            local had = charge
            charge = charge - 0.025
            if had <= 0.1 then state = "Failed" elseif key then state = "Starting" else say = ICON end
        end
    end
    local savedStart, savedV, savedN, seat0 = VEHICLE_METHODS.tryStartEngine, Vehicles, getNumActivePlayers, v.seats[0]
    local savedP = getSpecificPlayer
    local function tireOk(_, part) return part ~= "flat" end
    VEHICLE_METHODS.tryStartEngine, Vehicles = java, { CheckOperate = { Tire = tireOk } }
    getNumActivePlayers, getSpecificPlayer = function() return 1 end, function(i) return i == 0 and ST or nil end
    local function load(server) -- 重新載入這個檔：回 輪胎檢查有沒有包、OnTick 與 OnPlayerUpdate 掛了幾個
        local added, tires = { OnTick = 0, OnPlayerUpdate = 0 }, { CheckOperate = { Tire = tireOk } }
        local env = setmetatable({ Vehicles = tires, isServer = function() return server end, Events = setmetatable({}, { __index = function(_, name)
            return { Add = function() added[name] = (added[name] or 0) + 1 end }
        end }) }, { __index = _G })
        local begin = ISBaseTimedAction.begin
        assert(loadfile(MEDIA .. "/server/MinidoracatVehicleManager_ActionGuards.lua", "t", env))()
        local begins = ISBaseTimedAction.begin ~= begin
        MVM.Guards, ISBaseTimedAction.begin = G, begin
        return tostring(tires.CheckOperate.Tire ~= tireOk) .. "/" .. added.OnTick .. "/" .. added.OnPlayerUpdate .. "/" .. tostring(begins)
    end
    check(load(false) == "true/2/1/true" and load(true) == "false/1/0/false", "單機一載入就包輪胎檢查與動作開始、掛補發動的檢查；伺服器都不掛")
    BaseVehicle, __classmetatables = { class = "BaseVehicleClass" }, { BaseVehicleClass = { __index = VEHICLE_METHODS } }
    G.install("recheck")
    BaseVehicle, __classmetatables = nil, nil
    G.wrapTire()
    local tire = Vehicles.CheckOperate.Tire
    G.wrapTire()
    check(tire ~= tireOk and Vehicles.CheckOperate.Tire == tire, "輪胎檢查再包一次不疊包")
    v.seats[0], ST.vehicle = ST, v
    fair = tire(v, "ok") == true and tire(v, "flat") == false
    v.seats[0] = nil
    check(fair and tire(v, "ok") == true, "輪胎檢查：照原版回答，沒有駕駛也不出錯")
    v.seats[0] = ST
    -- 遊戲的計時動作（IsoGameCharacter.java:9192-9225、5484-5495）：每幀問排在第一個的還有沒有效；busy＝放進去過幾次、bar＝進度條被歸零幾次
    local stack, busy, bar, down, shift, cruise, aim, trigger, pad, began = {}, 0, 0, false, false, false, false, false, -1, false
    local keyboard, asleep, speed = true, false, 0
    local actions = { isEmpty = function() return #stack == 0 end, get = function(_, i) return stack[i + 1] end,
        push = function(_, act) stack[#stack + 1] = act; busy = busy + 1 end,
        removeElement = function(_, act) for i, a in ipairs(stack) do if a == act then return table.remove(stack, i) end end end }
    function ST:getCharacterActions() return actions end
    function ST:StartAction(act) -- IsoGameCharacter.java:5471-5477
        stack = { act }
        if act:getTable():isValid() then act:getTable():waitToStart() end
    end
    function v:isKeyboardControlled() return keyboard end
    function ST:getJoypadBind() return pad end
    function ST:isAiming() return aim end
    function ST:isAsleep() return asleep end
    function ST:getIgnoreMovement() return false end
    function v:isRegulator() return cruise end
    function v:getCurrentSpeedKmHour() return speed end
    isKeyDown = function(key) return key == "Forward" and down or key == "CruiseControl" and shift end
    isJoypadRTPressed = function(id) assert(id ~= -1, "-1 會問到任何一支手把"); return trigger end
    LuaTimedActionNew = { new = function(t) return { _cls = "LuaTimedActionNew", getTable = function() return t end } end }
    local function step()
        local act = stack[1]
        if act == nil then return end
        local valid = act:getTable():isValid()
        if valid and not act.started then act.started = act:getTable():waitToStart() == false end
        began = act.started == true
        if not valid then
            if act.started then act:getTable():stop() end
            actions:removeElement(act)
            bar = bar + 1
        end
    end
    local function cancel() -- 開槍會清掉整個佇列
        local act = stack[1]
        if act == nil then return end
        local method = act:getTable()[act.started and "stop" or "interruptWaitToStart"]
        if method then method(act:getTable()) end -- Java 用 pcall 叫，沒有這個方法就算了
        stack, bar = {}, bar + 1
    end
    local function frame(t) -- 控制器用上一幀讀到的油門試發動的那一幀；回 引擎狀態/12V/失敗聲次數/圖示還在不在
        say, state, charge, broken, starts, fails = t.say, "Idle", t.charge or 1, t.broken == true, 0, 0
        busy, bar, down, trigger, cruise, aim, began = 0, 0, t.w ~= false and pad == -1, t.w ~= false and pad ~= -1, false, false, false
        shift = t.shift == true
        G.keylessWatch(ST) -- 上一幀
        step()
        G.keylessTick()
        down, trigger, shift, cruise, aim = t.hold == true, false, false, t.cruise == true, t.aim == true
        if t.aim or t.sleep or t.coast then -- 舉著槍、睡著、熄火滑行又說不能開時控制器停在之前讀到的：放開 W 之後的每一幀（醒來那一幀）都還可能試
            asleep, speed = t.sleep == true, t.coast and 20 or 0
            local before = busy
            G.keylessWatch(ST)
            if t.sleep then assert(busy == before, "睡著時不放動作") end
            step()
            G.keylessTick()
            asleep = false
        end
        G.keylessWatch(ST)
        speed = 0
        if t.begin then t.begin:begin() end -- 按 X 拉槍機、按 E 下車（IsoPlayer.java:2331-2333）
        cruise = cruise or t.shift == true -- 放開定速鍵那一幀，控制器才把定速巡航打開
        if t.w ~= false or t.cruise or t.shift then java(v, t.key or false) end
        for _ = 1, t.tire == false and 0 or 4 do tire(v, "ok") end
        if t.cancel then cancel() end
        if t.step ~= false then step() end
        local mid = #stack
        ST.hasKey = t.key
        if t.n then stage(A("ISStartVehicleEngine", { character = ST }), "complete") end
        ST.hasKey = false
        if t.radio then say = "radio line" end
        G.keylessTick()
        local left = #stack
        G.keylessTick() -- 下一幀
        return string.format("%s/%.3f/%d/%s", state, charge, fails, tostring(say == ICON)), mid, left
    end
    local ok = "Starting/0.975/0/false"
    check(frame({}) == ok and frame({ tire = false }) == ok and frame({ radio = true }) == ok and say == "radio line",
        "單機按 W：同一幀收音機說話，照樣發動、只扣一次電，台詞留著")
    do -- 沒問輪胎的那一幀（舉槍、裝填、輪胎沒有檢查、前面零件先說不能開）又遇到收音機說話：在計時動作那一步看到
        local gap = { tire = false, radio = true }
        local once, left = frame(gap)
        check(once == ok and say == "radio line" and left == 0 and busy == 2 and bar == 0 and not began, "單機按 W：沒問輪胎又有台詞也發動、只扣一次電；放的動作問完就收掉、沒有開始、進度條不動")
        check(frame({ tire = false, radio = true, hold = true }) == ok and frame({ tire = false, radio = true, n = true }) == ok
            and frame({ tire = false, radio = true, cancel = true }) == ok, "單機按 W：沒問輪胎又有台詞時，按著不放、同一幀按 N、同一幀開槍清掉佇列，都只發動一次")
        check(frame({ tire = false, radio = true, w = false, cruise = true }) == ok and frame({ tire = false, radio = true, w = false, shift = true }) == ok
            and frame({ tire = false, radio = true, aim = true }) == ok and frame({ tire = false, radio = true, sleep = true }) == ok
            and frame({ tire = false, radio = true, coast = true }) == ok, "單機：定速巡航、按定速鍵重新打開、舉槍前或睡前或熄火滑行中踩過的油門讓原版試發動時也看得到")
        pad = 0
        local rt = frame(gap)
        pad = -1
        check(rt == ok, "單機手把：扳機放開的那一幀才試發動也看得到")
        local _, waiting, stuck = frame({ tire = false, step = false })
        check(waiting == 1 and stuck == 0 and starts == 1, "單機：那一幀沒問到動作，OnTick 會把放的動作收掉")
        local rack = ISBaseTimedAction:derive("ISRackFirearm")
        function rack:isValid() return true end
        function rack:waitToStart() return false end
        ISBaseTimedAction.begin = G.keylessBegin
        local first = rack:new(ST)
        local racked = frame({ tire = false, radio = true, begin = first })
        check(racked == ok and stack[1] == first.action and first.action.started, "單機按 W：同一幀才開始的動作（按 X 拉槍機）清掉放的那個，也看得到；動作照常進行")
        v.seats[0], stack = nil, {}
        local walker = rack:new(ST)
        walker:begin()
        check(stack[1] == walker.action and rawget(walker, "isValid") == nil, "單機：不在駕駛座上的人做的動作不包")
        v.seats[0], stack = ST, {}
        local lowKey = frame({ tire = false, radio = true, charge = 0.08, key = true })
        check(frame({ tire = false, radio = true, charge = 0.08 }) == lowKey and frame({ tire = false, radio = true, broken = true }) == "Failed/1.000/1/false",
            "單機按 W：沒問輪胎時，12V 沒電、引擎壞掉也和帶著鑰匙一樣")
        -- 玩家正在做的動作（裝填）：回答與先後照舊，只包一層
        local asked, stops, answer = 0, 0, true
        local reload = ISBaseTimedAction:derive("ISReloadWeaponAction"):new(ST)
        local class = getmetatable(reload)
        function class:isValid() asked = asked + (self == reload and 1 or 100); return answer end
        function class:waitToStart() return false end
        function class:stop() stops = stops + 1 end
        reload:create()
        stack = { reload.action }
        local busyNow = frame(gap)
        local wrapped = reload.isValid
        check(busyNow == ok and asked == 2 and busy == 0 and stack[1] == reload.action and #stack == 1 and reload.action.started and frame(gap) == ok and reload.isValid == wrapped,
            "單機按 W：裝填中也發動；裝填照常進行，不多放動作、不疊包")
        check(frame({ tire = false, radio = true, cancel = true }) == ok and stops == 1, "單機按 W：裝填被同一幀開槍取消也發動，原本的收尾照做")
        -- 看圖示時出錯（別的 MOD 包壞了發動、帳本查詢失敗）：玩家的動作、車子能不能開照原本的回答，只記 log
        local canUse, log, logged = MVM.Own.canUse, MVM.log, 0
        MVM.Own.canUse, MVM.log = function() error("boom") end, function(m) logged = logged + (m:find("keyless start check failed", 1, true) and 1 or 0) end
        reload.action.started, stack, say, state = true, { reload.action }, nil, "Idle"
        G.keylessStart(ST) -- 清掉上一次的圖示紀錄
        say, bar = ICON, 0
        step()
        local kept = #stack == 1 and bar == 0
        say = nil
        G.keylessStart(ST)
        say = ICON
        cancel()
        local cleaned = stops == 2
        say = nil
        G.keylessStart(ST)
        say = ICON
        local drives = tire(v, "ok")
        down = true
        G.keylessWatch(ST)
        local put = #stack == 1
        G.keylessTick() -- 圖示還留著的每一拍都再出錯一次
        down = false
        MVM.Own.canUse, MVM.log, say = canUse, log, nil
        G.keylessStart(ST)
        check(kept and cleaned and drives and logged == 1, "單機：看圖示出錯時，裝填照常進行、照常收尾，車子照樣能開，同一種錯只記一次 log")
        check(put and #stack == 0, "單機：看圖示一直出錯時，OnTick 不中斷、照樣把放的動作收掉")
        local bare = { isValid = function() return true end } -- 不是從 ISBaseTimedAction 來的動作，沒有收尾的方法
        stack = { LuaTimedActionNew.new(bare) }
        G.keylessWatch(ST)
        check(bare.MVM_keylessLook and bare.stop == nil and bare.interruptWaitToStart == nil, "單機：動作沒有的方法不補一個會出錯的")
        stack, answer = { reload.action }, false
        frame({ w = false, tire = false })
        check(bar == 1 and #stack == 0 and starts == 0, "單機：裝填自己說無效時照原版移除")
        stack = { { _cls = "LuaTimedAction" } }
        G.keylessWatch(ST)
        check(#stack == 1, "單機：不認得的動作不碰")
        stack = {}
        frame({ w = false })
        local parked = busy
        frame({ w = false, aim = true })
        parked = parked + busy
        state, down, aim = "Starting", true, false
        G.keylessWatch(ST)
        parked = parked + busy
        state, down = "Idle", false
        G.keylessWatch(ST)
        step()
        busy, down, keyboard = 0, true, false
        G.keylessWatch(ST) -- 分割畫面：第一位按 W，第二位坐在另一台車上
        keyboard, parked = true, parked + busy
        G.keylessWatch(ST) -- 踩著油門
        step()
        v.seats[0] = nil
        G.keylessWatch(ST) -- 下車
        v.seats[0], down, aim, busy = ST, false, true, 0
        G.keylessWatch(ST) -- 坐回來只舉槍
        aim = false
        check(parked == 0 and busy == 0, "單機：沒踩油門只舉槍、引擎已在發動、別的玩家在按 W 時不放動作（別的 MOD 看不到多出來的動作）")
        down = false
        G.keylessWatch(ST)
        step()
        G.keylessTick()
    end
    check(frame({ n = true }) == ok and frame({ n = true, tire = false }) == ok and frame({ n = true, radio = true }) == ok and frame({ n = true, key = true }) == ok,
        "單機按 W：同一幀又發動一次（按 N、圓盤、儀表板），只扣一次電，和帶著鑰匙一樣")
    local low, dead = {}, {}
    for _, key in ipairs({ true, false }) do
        low[#low + 1] = frame({ n = true, radio = true, charge = 0.12, key = key }) .. frame({ n = true, radio = true, charge = 0.08, key = key })
        dead[#dead + 1] = frame({ broken = true, radio = true, key = key }) .. frame({ broken = true, n = true, key = key })
            .. frame({ broken = true, n = true, tire = false, key = key })
    end
    check(low[1] == low[2] and low[1]:find("Starting/0.095", 1, true) == 1 and low[1]:find("Failed/0.055", 1, true) ~= nil,
        "單機按 W：12V 快沒電時和帶著鑰匙一樣（12% 開始發動、8% 失敗，都只扣一次）")
    check(dead[1] == dead[2] and dead[1] == "Failed/1.000/1/falseFailed/1.000/2/falseFailed/1.000/2/false",
        "單機按 W：引擎壞掉時失敗聲次數和帶著鑰匙一樣，不扣電")
    local function gapNo() -- 沒問輪胎的那一幀：不發動，只有原版那一次扣電
        return frame({ tire = false }) == "Idle/0.975/0/true" and starts == 0 and frame({ tire = false, radio = true }) == "Idle/0.975/0/false" and starts == 0
    end
    local function refused() -- 沒資格：只有原版那一次，扣電、不發動；台詞蓋掉圖示、同一幀按 N 也一樣
        return frame({}) == "Idle/0.975/0/true" and frame({ radio = true }) == "Idle/0.975/0/false" and frame({ n = true }) == "Idle/0.975/0/true" and starts == 0 and gapNo()
    end
    r.ownerUser = "lkown"
    local theirs = refused()
    r.ownerUser, r.lock = "local:0", "RENT"
    local rent = refused()
    r.lock = nil
    local function vanilla() -- 不歸虛擬鑰匙管：和原版一樣，按 N 是另一次、各扣一次電，都不發動
        return frame({}) == "Idle/0.975/0/true" and frame({ radio = true }) == "Idle/0.975/0/false" and frame({ n = true }) == "Idle/0.950/0/true" and starts == 0 and gapNo()
    end
    SB.VirtualKey = false
    local off = vanilla()
    SB.VirtualKey = true
    local savedUse = MVM.Own.canUse
    MVM.Own.canUse = function() return true, "UNCLAIMED" end
    local unclaimed = vanilla()
    MVM.Own.canUse = savedUse
    check(theirs and rent and off and unclaimed, "單機按 W：別人的車、租用鎖定、虛擬鑰匙關閉、沒綁定的車，同一幀有台詞或又按 N 都不發動")
    local asked = 0
    MVM.Own.canUse = function(...) asked = asked + 1; return savedUse(...) end
    r.ownerUser = "lkown"
    frame({}) -- 圖示留著：那一幀查一次，下一幀的輪胎不再查、只剩 OnTick
    asked = 0
    for _ = 1, 4 do tire(v, "ok") end
    G.keylessTick()
    MVM.Own.canUse, r.ownerUser = savedUse, "local:0"
    check(asked == 1, "圖示留著時每幀只查一次權限，不是每個輪胎一次")
    local idle = true
    for _, text in ipairs({ "radio line", "Achoo!", " [img=media/ui/CarKey.png]", "" }) do
        idle = idle and frame({ w = false, say = text, radio = text == "radio line" }) == "Idle/1.000/0/false" and starts == 0
            and frame({ w = false, hold = true, tire = false, say = text }) == "Idle/1.000/0/false" and starts == 0
    end
    check(idle, "單機：沒按 W 時，收音機、噴嚏、別的圖示都不會讓車自己發動")
    VEHICLE_METHODS.tryStartEngine, Vehicles, getNumActivePlayers, getSpecificPlayer = savedStart, savedV, savedN, savedP
    v.seats[0], ST.vehicle, say, state = seat0, nil, nil, "Idle"
    v.isEngineStarted, isKeyDown, isJoypadRTPressed, LuaTimedActionNew = nil, nil, nil, nil
end
r.ownerUser = "lkown"
local c0, g1 = cleared, #got
check(stage(sp("ISOpenVehicleDoor", "EngineDoor", false, {}), "complete") == false and cleared == c0 + 1 and #got == g1 + 1,
    "單機：開蓋被拒、後面還有動作（例：車輛資訊視窗）→ 清掉佇列，提示一則")
check(stage(sp("ISOpenVehicleDoor", "EngineDoor", false, nil), "complete") == false and cleared == c0 + 1,
    "單機：被拒時佇列已空 → 不清（清了會對被拒的動作多叫一次 stop）")
local fa = sp("ISTakeGasolineFromVehicle", "TrunkDoor", false, {})
local fu = calls("ISTakeGasolineFromVehicle.update")
stage(fa, "update")
check(fa.stopped == 1 and calls("ISTakeGasolineFromVehicle.update") == fu, "單機：抽油在 update 被拒就停下動作（不等時長跑完）")
-- 單機手把整車上鎖：原版連後車廂一起鎖（ISLockDoors.lua:58-65；替身不分手把一律鎖）；沒有載貨就把後車廂改回原狀。
-- 鍵鼠、多人伺服器、後車廂零件同時是座位門時不動
vclass("ISLockDoors", { "update", "complete" }, { complete = function(a) a.vehicle:setTrunkLocked(a.locked); return true end })
G.install("LK-lockdoors")
v.seats[1], ST.vehicle = ST, v
JoypadState = { players = {} }
local function trunkDoor() return (v.parts.TrunkDoor or v.parts.DoorRear).door end
local function lockAll(bits, pad, user)
    r.grants = { { user = user or "local:0", bits = bits } }
    JoypadState.players[ST:getPlayerNum() + 1] = pad and {} or nil
    trunkDoor().locked = false
    if user then intent(ST, "ISLockDoors", v) end
    local ok = stage(A("ISLockDoors", { character = ST, vehicle = v, locked = true }), "complete")
    return ok and trunkDoor().locked
end
local P, PC = MVM.ACTIONS.PASSENGER, MVM.ACTIONS.PASSENGER + MVM.ACTIONS.CARGO
check(lockAll(P, true) == false and lockAll(PC, true) == true, "單機手把整車上鎖：只有搭乘時後車廂鎖改回原狀，有載貨照原版一起鎖")
check(lockAll(P, false) == true, "單機鍵鼠整車上鎖：不動後車廂的結果（原版鍵鼠不碰後車廂）")
serverMode = true
local mpOk = lockAll(P, true, "lkstr")
serverMode = false
local trunkPart, seatDoors, maxPass = v.parts.TrunkDoor, v.seatDoors, v.maxPass
local rear = part("DoorRear")
rear.vehicle, v.parts.TrunkDoor, v.parts.DoorRear = v, nil, rear
v.seatDoors, v.maxPass = { [0] = v.parts.DoorFrontLeft, [1] = rear }, 2
local seatOk = lockAll(P, true)
v.parts.TrunkDoor, v.parts.DoorRear, v.seatDoors, v.maxPass = trunkPart, nil, seatDoors, maxPass
check(mpOk == true and seatOk == true, "整車上鎖：多人伺服器、後車廂零件同時是座位門（DoorRear 當後座門）時不改回")
JoypadState = nil
v:exit(ST)
r.grants = {}
vclass("ISLockDoors", { "update", "complete" })
G.install("LK-lockdoors")
serverMode = true
local a4 = sp("ISOpenVehicleDoor", "EngineDoor", false, {})
check(stage(a4, "complete") == false and cleared == c0 + 1 and a4.stopped == nil, "伺服器：被拒不碰本機佇列")
MVM.clientReceive, ISTimedActionQueue = keepReceive, nil
end)();

(function()
out("情境 G4b：車上收音機的 CD（ISDeviceMediaAction adapter：置物；目標看動作建立時解出的裝置，不看格子現在壓著哪台車）")
boot()
vclass("ISDeviceMediaAction", { "complete" })
G.install("G4b")
local OW, ST, MB, CM = player("mdown", 1, 1), player("mdstr", 1, 1), player("mdmem", 1, 1), player("mdcar", 1, 1)
local v = vehicle(113, 1103, 9103, "Base.CarNormal", 1, 1, { "Engine", "Radio" })
local r = rec(claim(OW, v).oid)
cmd(OW, "addMember", { expectedOid = r.oid, username = "mdmem", actionBits = MVM.ACTIONS.PASSENGER })
cmd(OW, "addMember", { expectedOid = r.oid, username = "mdcar", actionBits = MVM.ACTIONS.CARGO })
-- 原版 new 由 parameter 解出裝置存在 deviceData，complete 只用它（ISDeviceMediaAction.lua:38-47）；
-- parameter：車上收音機＝建立當時車所在的格子，手持裝置＝物品 id
local function dev(parent) return { getParent = function() return parent end } end
local carDev = dev(v.parts.Radio)
local onCar = { _cls = "IsoGridSquare", getVehicleContainer = function() return v end }
local noCar = { _cls = "IsoGridSquare", getVehicleContainer = function() return nil end }
local function media(p, isRemove, deviceData, parameter)
    intent(p, "ISDeviceMediaAction", v, "Radio")
    return stage(A("ISDeviceMediaAction", { character = p, isRemove = isRemove, deviceData = deviceData, parameter = parameter or onCar }), "complete")
end
local function ran() return calls("ISDeviceMediaAction.complete") end
local n = ran()
check(media(ST, true, carDev) == false and media(ST, false, carDev) == false and ran() == n and lastOf(ST, "enforcement").reason == "NOT_AUTHORIZED",
    "陌生人：受保護車上收音機的 CD 取出、放入都拒絕，原版 complete 沒跑")
check(media(MB, true, carDev) == false and media(MB, false, carDev) == false and ran() == n, "只有搭乘權限的成員：不能取出或放入 CD（要置物）")
check(media(MB, true, carDev, noCar) == false and media(ST, true, carDev, noCar) == false and ran() == n,
    "動作建立後車開離原本那一格：照樣看建立時解出的那台車，拒絕")
check(media(OW, true, carDev) == true and media(CM, false, carDev) == true and media(CM, true, carDev, noCar) == true and ran() == n + 3,
    "車主、有置物權限的成員：放行（車開離原本那一格也一樣）")
check(stage(A("ISDeviceMediaAction", { character = OW, isRemove = true, deviceData = carDev, parameter = onCar }), "complete") == false and ran() == n + 3,
    "車主沒有 intent（冒充）：拒絕")
check(media(ST, true, dev({ _cls = "IsoWaveSignal" }), onCar) == true and media(ST, true, dev({ _cls = "Radio" }), 12345) == true
    and media(ST, true, nil, noCar) == true and ran() == n + 6,
    "地上的收音機、電視（就算受保護的車剛好壓到那一格）、手持裝置、解不出裝置：照原版")
ISDeviceMediaAction = nil
end)();

(function()
out("情境 G5：租用名額到期鎖定與釋出（RentLock）")
local E, RL = MVM.Econ, MVM.RentLock
local ENT, H = {}, {}
MinidoracatEconomy = { CURRENCIES = { survivor = {} }, v1 = { API_MAJOR = 1, API_REVISION = 2,
    CAPABILITIES = { entitlements = true, rentals = true, setPlan = true, loginNameOnly = true },
    registerSource = function()
        return { registerProduct = function() return { ok = true } end,
            getEntitlement = function(user, product)
                if H.throw then error("economy down") end
                if H.fail then return { ok = false, error = H.fail } end
                local e = product == MVM.ECON_PRODUCT and ENT[user] or nil
                return { ok = true, entitlement = e or { usable = 0, rentals = {} } }
            end }
    end } }
boot()
serverMode = true
E.init()
check(E.status == "READY", "假 Economy READY")
local function rent(usable, state, qty, untilMs)
    return { usable = usable, rentals = state and { { id = "r", quantity = qty, state = state, graceUntil = untilMs } } or {} }
end
local ADM, OW, MB, ST = player("radm", 1, 1, { admin = true }), player("rown", 1, 1), player("rmem", 1, 1), player("rstr", 1, 1)
O.mapSet("quotaOverrides", "rown", 1)
ENT.rown = rent(2, "active", 2)
local cars, recs = {}, {}
for i = 1, 3 do
    cars[i] = vehicle(120 + i, 1200 + i, 9200 + i, "Base.CarNormal", 1, 1)
    recs[i] = rec(claim(OW, cars[i]).oid)
end
check(recs[3] and O.quotaLimit("rown") == 3 and O.quotaUsed("rown") == 3, "基本 1＋租用 2：綁滿 3 台")
cmd(OW, "addMember", { expectedOid = recs[3].oid, username = "rmem", actionBits = MVM.ACTIONS.DRIVE })
cmd(OW, "setPublicShare", { expectedOid = recs[3].oid, expectedEpoch = recs[3].epoch, actionBits = MVM.ACTIONS.PASSENGER })
check(S.publicTable()[recs[3].oid] == MVM.ACTIONS.PASSENGER and O.canUse(MB, cars[3], "DRIVE"), "鎖定前：公開與成員權限有效")

local GU = nowMs + 86400000
ENT.rown = rent(2, "grace", 2, GU)
local l0 = #logLines
E.onChanged("rown", MVM.ECON_PRODUCT)
local note = lastOf(OW, "notice")
check(recs[3].lock == "RENT" and recs[2].lock == "RENT" and recs[1].lock == nil and recs[3].lockUntilMs == GU and recs[2].lockUntilMs == GU,
    "租約進入寬限：由新到舊鎖住超出的 2 台，lockUntilMs＝寬限截止")
check(note.key == "IGUI_MVM_Rent_Locked" and note.n == 2 and note.atMs == GU and GH.logged(l0, "RENT_LOCK", recs[3].oid),
    "通知車主 IGUI_MVM_Rent_Locked（台數、截止），稽核 RENT_LOCK")
local ok, why = O.canUse(OW, cars[3], "DRIVE")
check(not ok and why == "RENT_LOCKED" and O.canUse(OW, cars[1], "DRIVE"), "鎖定的車：車主也不能用（RENT_LOCKED）；沒鎖的照常")
ok, why = O.canUse(MB, cars[3], "DRIVE")
check(not ok and why == "RENT_LOCKED" and not O.canUse(ST, cars[3], "PASSENGER") and S.publicTable()[recs[3].oid] == nil,
    "鎖定的車：成員、公開都不能用，公開表撤掉")
check(O.canUse(OW, cars[3], "MANAGE") and cmd(OW, "rename", { expectedOid = recs[3].oid, expectedEpoch = recs[3].epoch, name = "kept" }).ok,
    "鎖定的車：車主管理（MANAGE、改名）照常")
cmd(ADM, "setAdminOverride", { enabled = true })
check(O.canUse(ADM, cars[3], "DRIVE"), "越權中的管理員：可用")
cmd(ADM, "setAdminOverride", { enabled = false })
local row = S.row(recs[3], "rown")
check(row.lock == "RENT" and row.lockUntilMs == GU and S.row(recs[3], "rmem").lock == "RENT", "車隊列帶 lock／lockUntilMs（車主與成員）")
local function admRow(oid)
    cmd(ADM, "adminList", {}, false)
    for _, r in ipairs(lastOf(ADM, "adminSnapshot").rows or {}) do if r.oid == oid then return r end end
end
local ar3, ar1 = admRow(recs[3].oid), admRow(recs[1].oid)
cmd(OW, "adminList", {}, false)
check(ar3.lock == "RENT" and ar3.lockUntilMs == GU and ar3.lockKeepUntilMs == nil
    and ar1.lock == nil and ar1.lockUntilMs == nil and ar1.lockKeepUntilMs == nil
    and lastOf(OW, "adminSnapshot").ok == false and #lastOf(OW, "adminSnapshot").rows == 0,
    "管理員總表：寬限鎖定的車帶 lock／lockUntilMs，沒鎖的三欄都沒有；非管理員拿不到任何列")
-- 牆鐘節流：EveryOneMinute 是遊戲分鐘（一天 1 小時的伺服器每 2.5 秒一次，全員睡覺快轉時約 31 ms），全表掃描照真實時間最多 60 秒一次
local ev0, evals = RL.evaluate, 0
RL.evaluate = function(owner) evals = evals + 1; return ev0(owner) end
RL.minute() -- boot 後第一次＝開服那次（OnServerStarted）
local n1 = evals
check(n1 > 0 and recs[3].recordState == "ACTIVE" and recs[2].recordState == "ACTIVE" and recs[3].lock == "RENT" and RL.watch.rown == true,
    "開服那次照常重算；寬限中：鎖定不變，絕不釋出")
nowMs = nowMs + 59999
RL.minute()
check(evals == n1, "60 秒內再觸發：不重算")
nowMs = nowMs + 1
RL.minute()
check(evals == 2 * n1, "滿 60 秒：再重算一次")
RL.evaluate = ev0
H.fail = "not_ready"
E.onChanged("rown", MVM.ECON_PRODUCT)
nowMs = nowMs + 60000
RL.minute()
H.fail, H.throw = nil, true
RL.evaluate("rown")
H.throw = nil
check(recs[3].lock == "RENT" and recs[2].lock == "RENT" and recs[1].lock == nil and recs[3].recordState == "ACTIVE",
    "Economy 讀取失敗或丟錯：什麼都不改")
local n0 = GH.count(OW, "notice")
check(cmd(OW, "unclaim", { vehicleId = cars[1].id, expectedOid = recs[1].oid, expectedEpoch = recs[1].epoch }).ok
    and recs[2].lock == nil and recs[3].lock == "RENT" and lastOf(OW, "notice").key == "IGUI_MVM_Rent_Unlocked"
    and lastOf(OW, "notice").n == 1 and GH.count(OW, "notice") == n0 + 1, "車主解除另一台：最舊的鎖定車解鎖，通知 IGUI_MVM_Rent_Unlocked")
ENT.rown = rent(0, "expired", 2)
E.onChanged("rown", MVM.ECON_PRODUCT)
check(recs[3].lock == "RENT" and recs[3].lockUntilMs == nil and recs[3].recordState == "ACTIVE", "租約到期（還在 Economy 上）：保持鎖定，沒有截止時間")
ENT.rown = rent(0, "pending", 2)
E.onChanged("rown", MVM.ECON_PRODUCT)
check(recs[3].recordState == "ACTIVE" and recs[2].recordState == "ACTIVE" and recs[3].lock == "RENT" and recs[3].lockKeepUntilMs == nil,
    "續租待確認（pending）：不釋出、不解鎖、不進保留")
ENT.rown = rent(2, "active", 2)
E.onChanged("rown", MVM.ECON_PRODUCT)
check(recs[3].lock == nil and recs[2].lock == nil and O.canUse(OW, cars[3], "DRIVE") and S.publicTable()[recs[3].oid] == MVM.ACTIONS.PASSENGER
    and RL.watch.rown == nil, "續租：全部解鎖，公開恢復")
cars[4] = vehicle(124, 1204, 9204, "Base.CarNormal", 1, 1)
recs[4] = rec(claim(OW, cars[4]).oid)
ENT.rown = rent(2, "grace", 2, GU)
E.onChanged("rown", MVM.ECON_PRODUCT)
check(recs[4].lock == "RENT" and recs[3].lock == "RENT" and recs[2].lock == nil, "再進寬限：最新的兩台鎖住")
cmd(ADM, "adminSetQuota", { usernames = { "rown" }, amount = 2 })
SB.RentKeepDays = 1
local KD = 86400000
ENT.rown = rent(0, nil)
local box0 = #outbox.rown
local tKeep = nowMs
E.onChanged("rown", MVM.ECON_PRODUCT)
local function noticesSince(i0)
    local keys = {}
    for i = i0 + 1, #outbox.rown do
        local m = outbox.rown[i]
        if m.command == "notice" then keys[m.payload.key] = m.payload end
    end
    return keys
end
local keys = noticesSince(box0)
check(recs[4].recordState == "ACTIVE" and recs[4].lock == "RENT" and recs[4].lockUntilMs == nil and recs[4].lockKeepUntilMs == tKeep + KD
    and recs[3].recordState == "ACTIVE" and recs[3].lock == nil and recs[2].recordState == "ACTIVE",
    "租約移除仍超額：最新的鎖定車進保留期（仍綁定、鎖定，截止＝現在＋RentKeepDays），其餘解鎖")
check(keys.IGUI_MVM_Rent_Kept and keys.IGUI_MVM_Rent_Kept.n == 1 and keys.IGUI_MVM_Rent_Kept.atMs == tKeep + KD
    and keys.IGUI_MVM_Rent_Unlocked and keys.IGUI_MVM_Rent_Released == nil and GH.logged(l0, "RENT_KEEP", recs[4].oid),
    "進保留：通知 Rent_Kept（台數、截止）與 Rent_Unlocked，沒有 Rent_Released；稽核 RENT_KEEP")
ok, why = O.canUse(OW, cars[4], "DRIVE")
check(not ok and why == "RENT_LOCKED" and not O.canUse(ST, cars[4], "PASSENGER") and S.publicTable()[recs[4].oid] == nil
    and O.canUse(OW, cars[4], "MANAGE") and S.row(recs[4], "rown").lockKeepUntilMs == tKeep + KD,
    "保留中：車主也不能用、陌生人被擋、公開表沒有、MANAGE 照常；車隊列帶 lockKeepUntilMs")
local ar4 = admRow(recs[4].oid)
check(ar4.lock == "RENT" and ar4.lockKeepUntilMs == tKeep + KD and ar4.lockUntilMs == nil, "管理員總表：保留中的車帶 lock／lockKeepUntilMs（沒有寬限截止）")
local stale = true
recs[4].lockUntilMs = tKeep -- 三欄都有值，才驗得到三欄都不送
for _, ended in ipairs({ "RELEASED", "ORPHANED", "DESTROYED" }) do
    recs[4].recordState = ended
    local own, adm = S.row(recs[4], "rown"), admRow(recs[4].oid)
    stale = stale and own.lock == nil and own.lockUntilMs == nil and own.lockKeepUntilMs == nil
        and adm.lock == nil and adm.lockUntilMs == nil and adm.lockKeepUntilMs == nil
end
recs[4].recordState, recs[4].lockUntilMs = "ACTIVE", nil
check(stale, "已結束的紀錄（解除、遺失、摧毀）還留著鎖（讀不到租約時 RentLock 清不掉）：車隊列與管理員總表三個鎖定欄位都不送")
local live = true
for _, counted in ipairs({ "WITNESS_STALE", "PENDING_RELEASE", "QUARANTINED" }) do
    recs[4].recordState = counted
    local own, adm = S.row(recs[4], "rown"), admRow(recs[4].oid)
    live = live and own.lock == "RENT" and own.lockKeepUntilMs == tKeep + KD and adm.lock == "RENT" and adm.lockKeepUntilMs == tKeep + KD
end
recs[4].recordState = "ACTIVE"
check(live, "還算名額的狀態（見證失效、待釋放、隔離）帶著鎖：車隊列與管理員總表照送鎖定欄位")
box0 = #outbox.rown
nowMs = tKeep + KD - 1
RL.lastMs = 0
RL.minute()
check(recs[4].recordState == "ACTIVE" and recs[4].lockKeepUntilMs == tKeep + KD and next(noticesSince(box0)) == nil,
    "保留截止前 1 ms 的每分鐘重算：不釋出、截止不變、不重發通知")
do
    local st, r, status = O.state(), recs[4], E.status
    local act = st.ownerActivity.rown
    st.lastMaintAtMs = nowMs
    r.transferPaused, act.transferPaused = true, true
    nowMs = tKeep + KD
    for _, mode in ipairs({ "ABSENT", "FAILED", "UNSUPPORTED", "READY" }) do
        E.status, RL.lastMs = mode, 0
        RL.minute()
        check(r.lock == "RENT" and r.recordState == "ACTIVE" and r.lockKeepUntilMs == tKeep + KD,
            "舊服移轉暫停未還原，不得提前解鎖或釋出：" .. mode)
    end
    E.status = status
    nowMs = nowMs + 59999
    O.maintain(true, nil)
    local first = r.lockKeepUntilMs
    check(not r.transferPaused and not act.transferPaused and first == tKeep + KD + 60000,
        "車籍與帳號都標為移轉暫停：同一段 60000 ms 只順延一次")
    r.transferPaused = true
    nowMs = nowMs + 60000
    O.maintain(true, nil)
    RL.minute()
    check(r.lockKeepUntilMs == first + 60000 and r.recordState == "ACTIVE" and r.lock == "RENT" and not act.rentRecheck,
        "舊服只有車籍暫停：再補 60000 ms，剩 1 ms 仍鎖車、不釋出")
end
nowMs = nowMs + 1
H.fail = "x"
RL.evaluate("rown")
H.fail = nil
ENT.rown = rent(0, "pending", 1)
RL.evaluate("rown")
check(recs[4].recordState == "ACTIVE" and recs[4].lock == "RENT", "保留期滿但讀取失敗、或有待確認的租約：不釋出")
ENT.rown = rent(0, nil)
RL.lastMs = 0
RL.minute()
keys = noticesSince(box0)
check(recs[4].recordState == "RELEASED" and recs[4].endReason == "RENT_EXPIRED" and recs[4].lock == nil and recs[4].lockKeepUntilMs == nil
    and recs[3].recordState == "ACTIVE" and keys.IGUI_MVM_Rent_Released and keys.IGUI_MVM_Rent_Released.n == 1
    and S.row(recs[4], "rown").endReason == "RENT_EXPIRED",
    "保留期滿（每分鐘重算）：釋出（RELEASED、RENT_EXPIRED），通知 Rent_Released；列帶 endReason")

-- 保留中又有別張租約進寬限、部分續租、重新租用：鎖定只跟著超額走，保留車的截止不被寬限截止覆蓋
local KP = player("rkp", 1, 1)
O.mapSet("quotaOverrides", "rkp", 1)
local function rents(usable, list)
    local out = {}
    for i, x in ipairs(list) do out[i] = { id = "k" .. i, quantity = x[2], state = x[1], graceUntil = x[3] } end
    return { usable = usable, rentals = out }
end
ENT.rkp = rents(3, { { "active", 1 }, { "active", 2 } })
local kr = {}
for i = 1, 4 do kr[i] = rec(claim(KP, vehicle(160 + i, 1600 + i, 9600 + i, "Base.CarNormal", 1, 1)).oid) end
nowMs = nowMs + 1000
ENT.rkp = rents(3, { { "grace", 1, GU }, { "active", 2 } })
E.onChanged("rkp", MVM.ECON_PRODUCT)
check(kr[4].lock == "RENT" and kr[4].lockUntilMs == GU and kr[3].lock == nil, "兩張租約、一張進寬限：鎖最新 1 台")
ENT.rkp = rents(2, { { "active", 2 } })
local tK = nowMs
E.onChanged("rkp", MVM.ECON_PRODUCT)
check(kr[4].lockKeepUntilMs == tK + KD and kr[4].lockUntilMs == nil and kr[3].lock == nil, "那張移除：同一台進保留")
local GU2 = GU + 3600000
box0 = #outbox.rkp
nowMs = nowMs + 1000
ENT.rkp = rents(2, { { "grace", 2, GU2 } })
E.onChanged("rkp", MVM.ECON_PRODUCT)
local note2 = lastOf(KP, "notice")
check(kr[4].lockKeepUntilMs == tK + KD and kr[4].lockUntilMs == nil and kr[3].lockUntilMs == GU2 and kr[2].lockUntilMs == GU2
    and kr[1].lock == nil and note2.key == "IGUI_MVM_Rent_Locked" and note2.n == 2,
    "保留中別張租約進寬限：再鎖 2 台（寬限截止），保留車的截止不變；Rent_Locked 只算寬限鎖")
ENT.rkp = rents(2, { { "active", 2 } })
E.onChanged("rkp", MVM.ECON_PRODUCT)
check(kr[2].lock == nil and kr[3].lock == nil and kr[4].lock == "RENT" and kr[4].lockKeepUntilMs == tK + KD,
    "那張續租：寬限鎖解開，保留車仍保留")
ENT.rkp = rents(3, { { "active", 2 }, { "active", 1 } })
E.onChanged("rkp", MVM.ECON_PRODUCT)
check(kr[4].lock == nil and kr[4].lockKeepUntilMs == nil and lastOf(KP, "notice").key == "IGUI_MVM_Rent_Unlocked",
    "保留中重新租用：解鎖、清掉保留截止，通知 Rent_Unlocked")

-- 兩張租約同時在寬限、截止不同：寬限鎖與鎖定通知寫較早那張的截止；較早那張移除後，進保留的車清掉寬限截止，其餘改寫剩下那張的
local MN = player("rmin", 1, 1)
O.mapSet("quotaOverrides", "rmin", 1)
ENT.rmin = rents(2, { { "active", 1 }, { "active", 1 } })
local mn = {}
for i = 1, 3 do mn[i] = rec(claim(MN, vehicle(190 + i, 1900 + i, 9900 + i, "Base.CarNormal", 1, 1)).oid) end
nowMs = nowMs + 1000
ENT.rmin = rents(2, { { "grace", 1, GU2 }, { "grace", 1, GU } })
E.onChanged("rmin", MVM.ECON_PRODUCT)
local noteMn = lastOf(MN, "notice")
check(mn[3].lockUntilMs == GU and mn[2].lockUntilMs == GU and mn[1].lock == nil
    and noteMn.key == "IGUI_MVM_Rent_Locked" and noteMn.n == 2 and noteMn.atMs == GU,
    "兩張租約同時寬限、截止不同：寬限鎖與 Rent_Locked 都寫較早的截止")
ENT.rmin = rents(1, { { "expired", 1 }, { "grace", 1, GU2 } })
E.onChanged("rmin", MVM.ECON_PRODUCT)
check(mn[3].lockUntilMs == GU2 and mn[2].lockUntilMs == GU2 and mn[3].lockKeepUntilMs == nil and mn[2].lockKeepUntilMs == nil
    and lastOf(MN, "notice") == noteMn,
    "較早那張到期、還列在 Economy 上：兩台都還是寬限鎖，截止改成剩下那張的，不再通知")
ENT.rmin = rents(1, { { "grace", 1, GU2 } })
local tMn = nowMs
E.onChanged("rmin", MVM.ECON_PRODUCT)
check(mn[3].lockKeepUntilMs == tMn + KD and mn[3].lockUntilMs == nil and mn[2].lock == "RENT" and mn[2].lockUntilMs == GU2
    and mn[2].lockKeepUntilMs == nil and mn[1].lock == nil,
    "較早那張移除：最新 1 台進保留，另一台的寬限截止改成剩下那張的")

-- 鎖定車比寬限中的名額少：較早那張移除時沒有多出來的鎖定車，不進保留，只改寬限截止
do
    local MF = player("rmin2", 1, 1)
    O.mapSet("quotaOverrides", "rmin2", 1)
    ENT.rmin2 = rents(2, { { "active", 1 }, { "active", 1 } })
    local mf = {}
    for i = 1, 2 do mf[i] = rec(claim(MF, vehicle(200 + i, 2000 + i, 9200 + i, "Base.CarNormal", 1, 1)).oid) end
    nowMs = nowMs + 1000
    ENT.rmin2 = rents(2, { { "grace", 1, GU2 }, { "grace", 1, GU } })
    E.onChanged("rmin2", MVM.ECON_PRODUCT)
    local note = lastOf(MF, "notice")
    check(mf[2].lockUntilMs == GU and mf[1].lock == nil and note.key == "IGUI_MVM_Rent_Locked" and note.n == 1 and note.atMs == GU,
        "兩張寬限、只超出 1 台：鎖最新 1 台，寫較早的截止")
    ENT.rmin2 = rents(1, { { "grace", 1, GU2 } })
    E.onChanged("rmin2", MVM.ECON_PRODUCT)
    check(mf[2].lock == "RENT" and mf[2].lockUntilMs == GU2 and mf[2].lockKeepUntilMs == nil and mf[1].lock == nil
        and lastOf(MF, "notice") == note,
        "較早那張移除、沒有多出來的鎖定車：不進保留、不通知，寬限截止改成剩下那張的")
end

-- 寬限 0：Economy 同一次走訪先報到期、再移除租約 → 只有一則保留通知
local G0 = player("rg0", 1, 1)
O.mapSet("quotaOverrides", "rg0", 1)
ENT.rg0 = rent(1, "active", 1)
local g0 = {}
for i = 1, 2 do g0[i] = rec(claim(G0, vehicle(170 + i, 1700 + i, 9700 + i, "Base.CarNormal", 1, 1)).oid) end
box0 = #outbox.rg0
ENT.rg0 = rent(0, "expired", 1)
E.onChanged("rg0", MVM.ECON_PRODUCT)
ENT.rg0 = rent(0, nil)
E.onChanged("rg0", MVM.ECON_PRODUCT)
local kept0, locked0 = 0, 0
for i = box0 + 1, #outbox.rg0 do
    local m = outbox.rg0[i]
    if m.command == "notice" and m.payload.key == "IGUI_MVM_Rent_Kept" then kept0 = kept0 + 1 end
    if m.command == "notice" and m.payload.key == "IGUI_MVM_Rent_Locked" then locked0 = locked0 + 1 end
end
check(g0[2].lockKeepUntilMs ~= nil and g0[2].recordState == "ACTIVE" and kept0 == 1 and locked0 == 0,
    "寬限 0（到期與移除連著來）：進保留，只通知一次 Rent_Kept")

-- RentKeepDays＝0：同舊行為，移除當下就釋出，只通知 Rent_Released
SB.RentKeepDays = 0
local Z0 = player("rz0", 1, 1)
O.mapSet("quotaOverrides", "rz0", 1)
ENT.rz0 = rent(1, "active", 1)
local z0 = {}
for i = 1, 2 do z0[i] = rec(claim(Z0, vehicle(180 + i, 1800 + i, 9800 + i, "Base.CarNormal", 1, 1)).oid) end
ENT.rz0 = rent(1, "grace", 1, GU)
E.onChanged("rz0", MVM.ECON_PRODUCT)
box0 = #outbox.rz0
ENT.rz0 = rent(0, nil)
E.onChanged("rz0", MVM.ECON_PRODUCT)
local zk = {}
for i = box0 + 1, #outbox.rz0 do
    local m = outbox.rz0[i]
    if m.command == "notice" then zk[m.payload.key] = m.payload.n end
end
check(z0[2].recordState == "RELEASED" and z0[2].endReason == "RENT_EXPIRED" and z0[1].recordState == "ACTIVE"
    and zk.IGUI_MVM_Rent_Released == 1 and zk.IGUI_MVM_Rent_Kept == nil,
    "RentKeepDays＝0：租約移除當下就釋出，只通知 Rent_Released")
SB.RentKeepDays = 7

-- 載著受保護車的拖車：保留期滿也不釋出，保持鎖定
local CO = player("rcar", 1, 1)
O.mapSet("quotaOverrides", "rcar", 1)
ENT.rcar = rent(1, "active", 1)
local cargo, tr = vehicle(131, 1301, 9301, "Base.CarNormal", 1, 1), vehicle(132, 1302, 9302, "Base.Trailer", 1, 1)
local rc, rt = rec(claim(CO, cargo).oid), rec(claim(CO, tr).oid)
O.noteLoad(tr, cargo)
cargo:permanentlyRemove()
check(O.hasCargo(rt), "拖車載著受保護的車")
ENT.rcar = rent(1, "grace", 1, GU)
E.onChanged("rcar", MVM.ECON_PRODUCT)
check(rt.lock == "RENT" and rc.lock == nil, "寬限：鎖住最新的拖車")
ENT.rcar = rent(0, nil)
E.onChanged("rcar", MVM.ECON_PRODUCT)
check(rt.recordState == "ACTIVE" and rt.lock == "RENT" and rt.lockKeepUntilMs ~= nil and rc.recordState == "ACTIVE",
    "租約移除：載著貨的拖車進保留")
nowMs = rt.lockKeepUntilMs
RL.evaluate("rcar")
check(rt.recordState == "ACTIVE" and rt.lock == "RENT", "保留期滿：載著貨的拖車不釋出，保持鎖定")

-- 管理員調降名額、沒有租約：不鎖
local LO = player("rlow", 1, 1)
for i = 1, 3 do claim(LO, vehicle(140 + i, 1400 + i, 9400 + i, "Base.CarNormal", 1, 1)) end
cmd(ADM, "adminSetQuota", { usernames = { "rlow" }, amount = 1 })
E.onChanged("rlow", MVM.ECON_PRODUCT)
RL.evaluate("rlow")
local lowLocked = 0
for _, rr in ipairs(O.R.byOwner.rlow or {}) do if rr.lock then lowLocked = lowLocked + 1 end end
check(O.quotaUsed("rlow") == 3 and lowLocked == 0, "管理員調降名額（沒有租約）：超額也不鎖")

-- 寬限中的名額不能拿來綁新車
local GR = player("rgr", 1, 1)
O.mapSet("quotaOverrides", "rgr", 1)
ENT.rgr = rent(1, "grace", 1, GU)
check(claim(GR, vehicle(151, 1501, 9501, "Base.CarNormal", 1, 1)).ok and O.graceSlots("rgr") == 1, "寬限中：基本名額照常可綁")
local blocked = claim(GR, vehicle(152, 1502, 9502, "Base.CarNormal", 1, 1))
check(blocked.reason == "QUOTA_EXCEEDED" and O.quotaLimit("rgr") == 2, "寬限中的租用名額不能綁新車：QUOTA_EXCEEDED")
H.fail = "x"
check(O.graceSlots("rgr") == 0, "讀取失敗：graceSlots 為 0")
H.fail = nil
ENT.rgr = rent(1, "active", 1)
check(claim(GR, world[152]).ok, "續租後：可以綁")

-- 重啟：保留截止跟著帳本存檔，開服那次重算照樣保留（載貨拖車）
local keepAt = rt.lockKeepUntilMs
GOS.save()
local diskK, gmdK = deepcopy(O.R.meta), deepcopy(gmd)
boot(diskK, true, true)
gmd, serverMode = gmdK, true
check(O.ready() == true and O.R.loaded == "disk", "重啟：帳本從分片檔載回")
rt = O.state().recordsByOid[rt.oid]
RL.lastMs = 0
RL.minute()
check(rt and rt.lock == "RENT" and rt.lockKeepUntilMs == keepAt and rt.recordState == "ACTIVE",
    "重啟後：保留截止與鎖定從存檔讀回，開服重算不清掉")

-- Economy 沒裝：清掉所有租約鎖定
MinidoracatEconomy = nil
E.init()
l0 = #logLines
nowMs = nowMs + 60000
RL.minute()
check(E.status == "ABSENT" and rt.lock == nil and rt.lockKeepUntilMs == nil and GH.logged(l0, "RENT_UNLOCK", rt.oid, "ECONOMY_ABSENT"),
    "Economy 沒裝（ABSENT）：清掉所有租約鎖定（含保留截止）並稽核")
end)();

(function()
out("情境 G6：Economy 兩個產品（綁定名額＋保全名額）：註冊、摘要、guardPaid、購買驗證、變更分派、各自的設定檔")
local E, PS, X, P = MVM.Econ, MVM.PaidSlots, MVM.Export, MVM.Parked
local GP = MVM.GUARD_PRODUCT
local function copy(t) local c = {}; for k, v in pairs(t) do c[k] = v end; return c end
local REG, PLANS, REV, CALLS, ENT, H = {}, {}, {}, {}, { [MVM.ECON_PRODUCT] = {}, [GP] = {} }, {}
MinidoracatEconomy = { CURRENCIES = { survivor = {} }, v1 = { API_MAJOR = 1, API_REVISION = 2,
    CAPABILITIES = { entitlements = true, rentals = true, setPlan = true, loginNameOnly = true },
    registerSource = function()
        return { registerProduct = function(p)
                REG[#REG + 1] = p
                PLANS[p.id], REV[p.id], CALLS[p.id] = copy(p.defaults), 0, 0
                return { ok = true }
            end,
            getEntitlement = function(user, product)
                if H.fail then return { ok = false, error = H.fail } end
                return { ok = true, entitlement = ENT[product] and ENT[product][user] or { usable = 0, rentals = {} } }
            end,
            getPlan = function(product)
                if PLANS[product] == nil then return { ok = false, error = "unknown_product" } end
                if H.fail == "get" then error("getPlan") end
                local p = copy(PLANS[product])
                p.revision, p.provisional = REV[product], H.provisional
                return { ok = true, plan = p }
            end,
            setPlan = function(product, values, opts)
                if PLANS[product] == nil then return { ok = false, error = "unknown_product" } end
                CALLS[product] = CALLS[product] + 1
                if H.fail == "exception" then error("setPlan") end
                if H.fail == "invalid_response" then return nil end
                local same = true
                for k, v in pairs(values) do if v ~= PLANS[product][k] then same = false end end
                if same and not H.provisional then return { ok = true, updated = false, revision = REV[product], changed = {} } end
                if opts.expectedRevision ~= nil and opts.expectedRevision ~= REV[product] then return { ok = false, error = "stale_revision" } end
                PLANS[product], REV[product], H.provisional = copy(values), REV[product] + 1, nil
                return { ok = true, updated = true, revision = REV[product], changed = { "rentalEnabled" } }
            end,
            setPlanSource = function() return { ok = true } end }
    end } }
boot()
serverMode = true
check(E.guardPaid("g6new") == 0, "Economy 不是 READY、從沒讀到過：guardPaid 0")
for k in pairs(files) do files[k] = nil end
E.init()
local byId = {}
for _, p in ipairs(REG) do byId[p.id] = p end
check(E.status == "READY" and #REG == 2 and byId[MVM.ECON_PRODUCT] and byId[GP] and byId[GP].nameKey == "IGUI_MVM_Product_guard_slot"
    and byId[MVM.ECON_PRODUCT].nameKey == "IGUI_MVM_Product_" .. MVM.ECON_PRODUCT and byId[GP].instant == true
    and byId[MVM.ECON_PRODUCT].instant == true and byId[GP].validatePurchase == E.validatePurchase and byId[GP].defaults == E.DEFAULTS,
    "同一來源註冊兩個產品：nameKey IGUI_MVM_Product_<id>、instant、共用 validatePurchase 與預設方案")
ENT[MVM.ECON_PRODUCT].gp1 = { usable = 3, permanent = 1, rental = 2, rentals = {} }
ENT[GP].gp1 = { usable = 2, permanent = 2, rental = 0, rentals = {} }
local sc, sg = E.summary("gp1"), E.summary("gp1", GP)
check(sc.paid == 3 and sc.rental == 2 and sg.paid == 2 and sg.permanent == 2 and sg.rental == 0 and O.quotaLimit("gp1") == 3 + 3,
    "摘要分產品：綁定名額加到綁定上限，保全名額另計")
O.mapSet("identityBindings", "gp1", { reserved = true })
check(E.guardPaid("gp1") == 2 and not E.validatePurchase("gp1", GP), "保留名仍有原付費保全，暫不准新增購買")
O.state().identityBindings.gp1.reserved = false
check(E.guardPaid("gp1") == 2, "guardPaid：保全產品的 usable")
ENT[GP].gp1.usable = 3
local cachedGP = E.guardPaid("gp1")
E.onChanged("gp1", GP)
check(cachedGP == 2 and E.guardPaid("gp1") == 3,
    "guardPaid 留 GUARD_TTL_MS 不重讀（停車保全每秒排名不打 Economy）；權益變更通知立刻作廢，下一次就是新值")
nowMs = nowMs + E.GUARD_TTL_MS
H.fail = "not_ready"
check(E.guardPaid("gp1") == 3 and E.summary("gp1", GP).economy == "UNAVAILABLE" and E.guardPaid("gp2") == 0,
    "讀取失敗：沿用上次讀到的值（不讓付費保全暫停）；從沒讀到過的人 0")
H.fail = nil
ENT[GP].gp1.usable = 2
E.onChanged("gp1", GP)
SB.ParkedGuard = MVM.GUARD.ALL
local okG, whyG = E.validatePurchase("gp1", GP, "permanent", 1, 3)
check(okG == false and whyG == "GUARD_NOT_SLOTS" and E.validatePurchase("gp1", MVM.ECON_PRODUCT, "permanent", 1, 4) == true,
    "不是 SLOTS：拒絕買保全名額（GUARD_NOT_SLOTS），綁定名額照常")
SB.ParkedGuard = MVM.GUARD.SLOTS
check(E.validatePurchase("gp1", GP, "permanent", 1, 3) == true, "SLOTS：可以買保全名額")

-- 變更分派：保全產品 → 暫停通知；綁定產品 → RentLock 重算
local G3p = player("gp3", 1, 1)
ENT[GP].gp3 = { usable = 1, rentals = {} }
local a1, a2 = rec(claim(G3p, GH.car(161)).oid), rec(claim(G3p, GH.car(162)).oid)
cmd(G3p, "setGuard", { expectedOid = a1.oid, enabled = true })
cmd(G3p, "setGuard", { expectedOid = a2.oid, enabled = true })
check(P.state(a1) == "ON" and P.state(a2) == "ON", "基本 1＋付費 1：兩台都 ON")
ENT[GP].gp3 = { usable = 0, rentals = {} }
-- 沒開車隊視窗（沒有串流）：變更後不重送快照，暫停通知只能來自保全產品的 limitChanged
S.R.streams.gp3 = nil
local n0 = GH.count(G3p, "notice")
E.onChanged("gp3", MVM.ECON_PRODUCT)
check(GH.count(G3p, "notice") == n0, "綁定名額的變更：不走保全暫停通知")
E.onChanged("gp3", GP)
check(GH.count(G3p, "notice") == n0 + 1 and lastOf(G3p, "notice").key == "IGUI_MVM_Guard_Paused" and P.state(a2) == "OVER",
    "保全名額的變更：OVER 變多，通知 IGUI_MVM_Guard_Paused")
local G4p = player("gp4", 1, 1)
O.mapSet("quotaOverrides", "gp4", 0)
ENT[MVM.ECON_PRODUCT].gp4 = { usable = 1, rentals = { { quantity = 1, state = "active" } } }
local b1 = rec(claim(G4p, GH.car(163)).oid)
ENT[MVM.ECON_PRODUCT].gp4 = { usable = 1, rentals = { { quantity = 1, state = "grace", graceUntil = nowMs + 3600000 } } }
E.onChanged("gp4", GP)
check(b1.lock == nil, "保全名額的變更：不重算租約鎖定")
E.onChanged("gp4", MVM.ECON_PRODUCT)
check(b1.lock == "RENT", "綁定名額的變更：RentLock 重算（寬限超額就鎖）")

-- 各自的設定檔與 adminPaidSlots product
local function text(path) return files[path] and table.concat(files[path]) or nil end
PS.start()
nowMs = nowMs + PS.POLL_MS
fire("OnTickEvenPaused")
local CF, GF = X.folder() .. "paid-slots.json", X.folder() .. "guard-slots.json"
check(text(CF) and text(GF) and PS.of[GP].status.source == "created" and PS.of[MVM.ECON_PRODUCT].status.source == "created",
    "兩個產品各建一份設定檔與狀態")
local AD, PL = player("g6adm", 1, 1, { admin = true }), player("g6pl", 1, 1)
local gg, gc = cmd(AD, "adminPaidSlots", { op = "GET", product = GP }), cmd(AD, "adminPaidSlots", { op = "GET" })
check(gg.ok and gg.product == GP and gg.file == MVM.Files.display(GF) and gg.plan.rentalEnabled == false
    and gc.product == MVM.ECON_PRODUCT and gc.file == MVM.Files.display(CF), "GET：product 省略＝綁定名額；guard_slot 回自己的檔案")
check(cmd(PL, "adminPaidSlots", { op = "GET", product = GP }).reason == "NOT_ADMIN", "非管理員：NOT_ADMIN")
local vals = copy(gg.plan)
vals.rentalEnabled = true
local c0 = CALLS[MVM.ECON_PRODUCT]
check(cmd(AD, "adminPaidSlots", { op = "SET", product = "bogus", values = vals, expectedRevision = gg.revision, reason = "x" }).reason
    == "BAD_ARGS" and CALLS[GP] == 0 and CALLS[MVM.ECON_PRODUCT] == c0, "未知產品：BAD_ARGS（SCHEMA），不送 Economy")
local l0 = #logLines
local set = cmd(AD, "adminPaidSlots", { op = "SET", product = GP, values = vals, expectedRevision = gg.revision, reason = "guard sale" })
local back = PS.parse(text(GF):sub(1, -2))
check(set.ok and PLANS[GP].rentalEnabled == true and PLANS[MVM.ECON_PRODUCT].rentalEnabled == false and back.rentalEnabled == true
    and PS.parse(text(CF):sub(1, -2)).rentalEnabled == false and PS.of[GP].status.source == "admin"
    and PS.of[MVM.ECON_PRODUCT].status.source == "created" and GH.logged(l0, "ADMIN_PAID_SLOTS", GP, "guard sale"),
    "SET guard_slot：只改保全產品的方案、寫 guard-slots.json 與它自己的狀態，綁定名額不動；稽核帶產品")
files[GF] = { (PS.encode(PLANS[GP], "external"):gsub('"price": 250', '"price": 300')) .. "\n" }
local g0 = CALLS[GP]
nowMs = nowMs + PS.POLL_MS
fire("OnTickEvenPaused")
check(CALLS[GP] == g0 + 1 and PLANS[GP].rentalPrice == 300 and PLANS[MVM.ECON_PRODUCT].rentalPrice == 250 and PS.of[GP].status.source == "file",
    "外部改 guard-slots.json：輪詢送保全產品的 setPlan")
GOS.mode("split")
local D, CP = GOS.store, MVM.ECON_PRODUCT
local root = "Zomboid/mod_storage/minidoracatvehiclemanagerfor42/"
local delivered, attempts = {}, 0
E.src.setPlanSource = function(product, source)
    if #source.file > 160 then return {ok=false} end
    if product == GP then attempts = attempts + 1; if attempts == 1 then return { ok = false } end end
    delivered[product] = source.file
    return {ok=true}
end
local before = text(GF)
D.disk[GF] = { (before:gsub('"price": 300', '"price": 375')) }
D.cut, D.bytes = X.folder() .. "paid-slots.status.json", 3
PS.start(); PS.poll(CP); PS.poll(GP)
local c1, g1 = CALLS[CP], CALLS[GP]
check(PLANS[GP].rentalPrice == 375 and PLANS[CP].rentalPrice == 250 and text(GF) == before and not delivered[GP],
    "新版：同名用新根、另一產品仍讀舊根")
local status = D.cut; D.cut = nil
PS.poll(CP); PS.poll(GP)
check(CALLS[CP] == c1 and CALLS[GP] == g1 and delivered[CP] == root .. CF and delivered[GP] == root .. GF
    and table.concat(D.disk[status]):find('"state": "ok"', 1, true), "狀態與來源各自補送，不再套價")
for _, product in ipairs(MVM.PRODUCTS) do
    local path = PS.path(product)
    local get = PS.admin("adm", { op="GET", product=product })
    local ask = { op="SET", product=product, expectedRevision=get.revision, reason="file test", values=copy(get.plan) }
    ask.values.rentalPrice = 460
    D.locked = path
    check(get.file == root .. path and not PS.admin("adm", ask).ok and REV[product] == get.revision, "路徑正確，讀取受阻不得 SET")
    D.locked, D.fail = nil, path
    local first = PS.admin("adm", ask)
    check(first.ok and first.fileError == "write_failed" and REV[product] == get.revision + 1,
        "解鎖後同內容不升版，管理員可套用；主檔開啟失敗留下已核准的候選")
    D.fail, D.locked = nil, path
    local sent = CALLS[product]
    PS.poll(product)
    D.locked = path .. ".pending.txt"
    PS.start(); PS.poll(product)
    check(CALLS[product] == sent and PLANS[product].rentalPrice == 460 and PS.of[product].status.state == "error",
        "寫回失敗後主檔受阻、重開又讀不到候選，不能套回舊價")
    D.locked = nil
    PS.poll(product)
    check(PLANS[product].rentalPrice == 460 and table.concat(D.disk[path]):find("460", 1, true)
        and PS.admin("adm", ask).revision == first.revision, "重啟後只補寫新根，同價重送不升版")
    ask.expectedRevision = REV[product]
    D.locked = path
    PS.poll(product)
    local external = copy(ask.values)
    external.rentalPrice = 465
    D.disk[path] = { PS.encode(external) .. "\n" }
    D.locked = nil
    check(PS.admin("adm", ask).reason == "STALE_REVISION" and PLANS[product].rentalPrice == 465,
        "鎖定期間改價，恢復可讀先處理外部修改並拒絕舊版本")
    D.disk[path] = { PS.encode(ask.values) .. "\n" }
    for _, why in ipairs({ "exception", "invalid_response" }) do
        H.fail = why
        PS.poll(product)
        check(PS.of[product].status.error == why and PLANS[product].rentalPrice == 465, "方案呼叫失敗不可保留成功狀態：" .. why)
    end
    H.fail = nil
    PS.poll(product)
    check(PS.of[product].status.state == "ok" and PLANS[product].rentalPrice == 460, "恢復後補送未確認的檔案方案")
    for i = 1, 2 do PS.start(); PS.poll(product); check(PLANS[product].rentalPrice == 460, "兩次重開不復活舊價") end
    ask.expectedRevision, ask.values.rentalPrice = REV[product], 470
    D.fail = path .. ".pending.txt"
    check(not PS.admin("adm", ask).ok and PLANS[product].rentalPrice == 460, "候選寫不進去不能先改價")
    D.fail, D.cut, D.bytes = nil, path, 7
    check(PS.admin("adm", ask).fileError == "write_failed" and PLANS[product].rentalPrice == 470, "核准後寫回截斷")
    local calls = CALLS[product]
    D.cut = nil
    PS.start(); PS.poll(product)
    check(CALLS[product] == calls and PS.parse(table.concat(D.disk[path])).rentalPrice == 470, "中斷重開：只補回已核准的方案")
    local saved = table.concat(D.disk[path])
    ask.values.rentalPrice = 480
    MVM.Files.stage(path, PS.encode(ask.values), saved:sub(1, -2))
    PS.start(); PS.poll(product)
    check(PLANS[product].rentalPrice == 470 and table.concat(D.disk[path]) == saved and CALLS[product] == calls
        and PS.of[product].status.state == "error", "未核准的候選不能當已套用，分歧停寫")
    D.disk[path .. ".pending.txt"] = nil
    D.disk[path] = { "" }; PS.poll(product)
    check(PS.of[product].status.error == "invalid_json" and PLANS[product].rentalPrice == 470, "零長新檔不退回舊價")
    -- 跟錢有關：空副本分不清管理員那次改價寫到哪，不管主檔在不在都等服主處理
    local legacy = files[path]
    files[path] = nil
    for _, main in ipairs({ (saved:gsub('"price": 470', '"price": 490')), false }) do
        D.disk[path], D.disk[path .. ".pending.txt"] = main and { main } or nil, { "" }
        PS.start(); PS.poll(product)
        check(PLANS[product].rentalPrice == 470 and CALLS[product] == calls and PS.of[product].status.state == "error"
            and (D.disk[path] and table.concat(D.disk[path])) == (main or nil) and table.concat(D.disk[path .. ".pending.txt"]) == "",
            "名額設定的空副本照舊停下、不套價、不覆寫（主檔" .. (main and "還在" or "不在") .. "）")
    end
    files[path], D.disk[path], D.disk[path .. ".pending.txt"] = legacy, { "" }, nil
end
do
    local path = PS.path(CP)
    D.disk[path], files[path], H.fail = nil, nil, "get"
    PS.poll(CP)
    check(PS.of[CP].status.error == "exception" and not D.disk[path], "缺檔取得現價失敗不沿用成功狀態")
    H.fail = nil
    for _, cut in ipairs({ false, true }) do
        local rev = REV[CP]
        D.disk[path], H.provisional, D.cut, D.bytes = nil, true, cut and path or nil, 5
        check(not PS.poll(CP) and D.disk[path] and not PS.of[CP].lastText, "初建暫定方案要先讀回，不能直接核准修改")
        D.cut = nil
        PS.start()
        check(PS.poll(CP) and not H.provisional and PS.of[CP].status.source == "file" and REV[CP] == rev + 1,
            "暫定方案正常或短寫復原都走 setPlan：" .. tostring(cut))
    end
    local reason = "test" .. utf8.char(65533)
    local text = PS.encode(PLANS[CP], reason)
    check(not text:find(utf8.char(65533), 1, true) and select(2, PS.parse(text)) == reason, "改價原因的字面替代字元可往返")
    H.provisional = true
    MVM.Files.stage(path, text, MVM.Files.read(path))
    PS.start()
    check(not PS.poll(CP) and H.provisional and PS.of[CP].status.state == "error", "管理員候選與暫定同值，不得自動認作核准")
    H.provisional, D.disk[path .. ".pending.txt"] = nil, nil
end
do
    local publish, rejected = E.src.setPlanSource, 0
    E.src.setPlanSource = function() rejected = rejected + 1; return {ok=false, error="invalid_args", field="file"} end
    PS.start(); PS.poll(CP); PS.poll(CP)
    check(rejected == 1, "來源欄位遭明確拒絕，不重送不變的錯誤內容")
    E.src.setPlanSource = publish
end
local serverName = getServerName
getServerName = function() return string.rep("x", 70) end
PS.start(); PS.poll(CP); PS.poll(GP)
check(delivered[CP] == PS.path(CP) and delivered[GP] == PS.path(GP) and PS.displayPath(CP) == root .. PS.path(CP),
    "長服名不超出 Economy 來源欄，設定視窗仍顯示完整路徑")
getServerName = serverName
D.disk = {}
GOS.mode("flat")
MinidoracatEconomy = nil
E.init()
SB.ParkedGuard = MVM.GUARD.ALL
end)();

(function()
out("情境 G7：客戶端（保全／鎖定文字、狀態、RENT_LOCKED、通知參數、提示、綁定確認的風險行）")
local F = MVM.FleetUI
local slots = { mode = MVM.GUARD.SLOTS, used = 1, total = 2 }
local own = { role = "OWNER", state = "ACTIVE" }
local function with(t, k, v) local c = {}; for a, b in pairs(t) do c[a] = b end; c[k] = v; return c end
local overText, overToken = F.guardText(with(own, "guard", "OVER"), slots)
check(F.guardText(with(own, "guard", "ON"), slots) == "IGUI_MVM_Guard_On(1,2)" and overText == "IGUI_MVM_Guard_Over(1,2)" and overToken == "accent"
    and F.guardText(own, slots) == "IGUI_MVM_Guard_Off(1,2)" and F.guardText({ role = "OWNER", state = "RELEASED" }, slots) == nil,
    "車主 SLOTS：開／暫停（強調色）／關附已用／總數；已結束的車不寫")
check(F.guardText(with(own, "guard", "ON"), { mode = MVM.GUARD.ALL }) == "IGUI_MVM_Guard_All"
    and F.guardText(own, { mode = MVM.GUARD.OFF }) == nil, "ALL：一句保全中；OFF：不寫")
local mem = { role = "MEMBER", state = "ACTIVE" }
check(F.guardText(with(mem, "guard", "ON"), slots) == "IGUI_MVM_Guard_All" and F.guardText(mem, slots) == nil, "被分享的車：只有 ON 才寫")
local AT = 1790439302927
local t = os.date("*t", math.floor(AT / 1000))
local when = string.format("IGUI_MVM_Date(%d,%02d,%02d) %02d:%02d", t.year, t.month, t.day, t.hour, t.min)
check(F.lockText({ lock = "RENT", lockUntilMs = AT }) == "IGUI_MVM_Lock_Rent(" .. when .. ")" and F.lockText({ lock = "RENT" }) == "IGUI_MVM_Lock_RentEnded"
    and F.lockText({ lock = "RENT", lockUntilMs = AT, lockKeepUntilMs = AT }) == "IGUI_MVM_Lock_RentKeep(" .. when .. ")"
    and F.lockText({}) == nil, "鎖定行：保留期寫保留截止、寬限期寫寬限截止（本機時區）、都沒有寫寬限已過、沒鎖不寫")
check(F.stateText({ state = "RELEASED", endReason = "RENT_EXPIRED" }, nowMs) == "IGUI_MVM_State_RELEASED_RENT_EXPIRED"
    and F.stateText({ state = "RELEASED" }, nowMs) == "IGUI_MVM_State_RELEASED", "狀態：租用到期釋出另有說法，一般解除照舊")
check(F.stateText({ state = "ACTIVE", lock = "RENT" }, nowMs) == "IGUI_MVM_State_LOCKED" and F.stateToken({ state = "ACTIVE", lock = "RENT" }) == "errorText"
    and F.stateText({ state = "PENDING_RELEASE", lock = "RENT", releaseDueAtMs = nowMs }, nowMs) == "IGUI_MVM_State_PENDING_RELEASE(0)"
    and F.stateToken({ state = "ACTIVE" }) == "text", "狀態：租用鎖定的車在清單與詳情都寫已鎖定（錯誤色）；回報遺失的倒數優先")
local function hasLine(lines, s, token) for _, l in ipairs(lines) do if l.text == s and (token == nil or l.token == token) then return true end end return false end
local keptRow = { state = "ACTIVE", name = "", script = "Base.CarNormal", owner = "x", lock = "RENT", lockKeepUntilMs = AT }
local admCard = F.cardLines(keptRow, "ADMIN", { streamId = "s" }, "", nowMs)
local ownCard = F.cardLines(with(keptRow, "role", "OWNER"), "OWNED", { streamId = "s" }, "", nowMs)
check(hasLine(admCard, "IGUI_MVM_State_LOCKED", "errorText") and hasLine(admCard, "IGUI_MVM_Lock_RentKeep(" .. when .. ")", "errorText")
    and not hasLine(admCard, "IGUI_MVM_Lock_RentHint") and hasLine(ownCard, "IGUI_MVM_Lock_RentHint"),
    "管理頁詳情：保留中的車寫已鎖定與保留截止（錯誤色），沒有給車主的恢復提示；車主自己的詳情才有")
local gone = with(with(keptRow, "removedAtMs", nowMs), "role", nil)
check(F.stateText(gone, nowMs) == "IGUI_MVM_State_OUT_OF_WORLD" and F.stateToken(gone) == "textMuted"
    and hasLine(F.cardLines(gone, "ADMIN", { streamId = "s" }, "", nowMs), "IGUI_MVM_Lock_RentKeep(" .. when .. ")", "errorText"),
    "鎖定又暫時不在世界上（被拖車載走）：狀態照舊寫不在世界上，詳情仍有鎖定行（錯誤色）")

local savedIsClient, savedBad, savedGood = isClient, HaloTextHelper.addBadText, HaloTextHelper.addGoodText
isClient = function() return true end
local toast, toastBad
HaloTextHelper.addBadText = function(_, s) toast, toastBad = s, true end
HaloTextHelper.addGoodText = function(_, s) toast, toastBad = s, false end
online = {}
local me = player("gcl", 1, 1)
function me:getRole() return { hasCapability = function(_, cap) return me.admin == true and cap == "ManipulateVehicle" end } end
local function car(id, oid) local v = vehicle(id, 1700 + id, 9700 + id, "Base.CarNormal", 1, 1); rawset(v.parts.Engine.md, "MinidoracatVehicleManager", { oid = oid }); return v end
local vLock, vFree, vMem = car(171, "gLock"), car(172, "gFree"), car(173, "gMem")
MVM.clientReceive("fleetSnapshot", { to = "gcl", streamId = "g7a", seq = 0, guard = { mode = MVM.GUARD.OFF }, rows = {
    { oid = "gLock", role = "OWNER", state = "ACTIVE", name = "Red Truck", lock = "RENT", lockUntilMs = AT },
    { oid = "gFree", role = "OWNER", state = "ACTIVE" },
    { oid = "gMem", role = "MEMBER", state = "ACTIVE", owner = "x", myBits = MVM.ACTIONS.DRIVE, lock = "RENT" } } })
local ok, why = MVM.clientCanUse(me, vLock, "DRIVE")
local okM, whyM = MVM.clientCanUse(me, vMem, "DRIVE")
check(not ok and why == "RENT_LOCKED" and not okM and whyM == "RENT_LOCKED" and MVM.clientCanUse(me, vLock, "MANAGE")
    and MVM.clientCanUse(me, vFree, "DRIVE"), "客戶端：鎖定的車車主與成員都 RENT_LOCKED，MANAGE 照常，沒鎖的照常")
me.admin = true
MVM.clientReceive("adminSnapshot", { to = "gcl", id = "g7s", part = 1, parts = 1, ok = true, rows = {}, players = {}, override = true })
ok, why = MVM.clientCanUse(me, vLock, "DRIVE")
check(ok and why == "ADMIN", "客戶端：越權中的管理員可用鎖定的車")
me.admin = false
MVM.clientReceive("adminSnapshot", { to = "gcl", id = "g7t", part = 1, parts = 1, ok = true, rows = {}, players = {}, override = false })

local notice = MVM.clientHandlers.notice
notice({ to = "gcl", key = "IGUI_MVM_Attack_Guarded", oid = "gLock", who = "mallory", bad = true })
check(toast == "IGUI_MVM_Attack_Guarded(Red Truck,mallory)" and toastBad == true, "通知：參數依序是車名（自己車隊的列）、對方帳號；紅字")
notice({ to = "gcl", key = "K", oid = "nope", who = "w", n = 3, atMs = AT, bad = false })
check(toast == "K(IGUI_MVM_FloatFallback,w,3," .. when .. ")" and toastBad == false, "通知：對不到的車用 FloatFallback；數量、日期時間依序接在後面")
notice({ to = "gcl", key = "IGUI_MVM_Rent_Locked", n = 2, atMs = AT, bad = true })
check(toast == "IGUI_MVM_Rent_Locked(2," .. when .. ")", "通知：只放有的參數（沒有車名與帳號）")
toast = nil
notice({ to = "someone", key = "IGUI_MVM_Guard_Repaired", oid = "gLock" })
notice({ to = "gcl", key = 5 })
check(toast == nil, "通知：不是給本機玩家或沒有 key：不顯示")
local enf = MVM.clientHandlers.enforcement
local function enfText(payload) toast = nil; nowMs = nowMs + 9000; enf(payload); return toast end -- 跨過 MVM.notify 8 秒去重
local hitText = enfText({ to = "gcl", action = "CMD:vehicle.damageWindow", reason = "NOT_AUTHORIZED", guard = true })
local ownedText = enfText({ to = "gcl", action = "CMD:vehicle.damageWindow", reason = "NOT_AUTHORIZED", guard = false })
local hitText2 = enfText({ to = "gcl", action = "HIT", reason = "NOT_AUTHORIZED", guard = true })
local ownedText2 = enfText({ to = "gcl", action = "HIT", reason = "NOT_AUTHORIZED", guard = false })
local plainText = enfText({ to = "gcl", action = "CMD:vehicle.fixPart", reason = "NOT_AUTHORIZED" })
local realGetText = getText
getText = function(k, ...) if k == "IGUI_MVM_Reason_RENT_LOCKED" then return "RENT_LOCKED text" end return realGetText(k, ...) end
local lockedText = enfText({ to = "gcl", action = "ISUninstallVehiclePart", reason = "RENT_LOCKED" })
getText = realGetText
check(hitText == "IGUI_MVM_Guard_Hit" and ownedText == "IGUI_MVM_Attack_Owned" and hitText2 == hitText and ownedText2 == ownedText
    and plainText == "IGUI_MVM_Protected" and lockedText == "RENT_LOCKED text",
    "提示：武器打車（砸窗、hitReport）保全中說打不壞、沒保全說已被綁定；其他拒絕照舊說受保護；RENT_LOCKED 說怎麼解鎖")
local missing = {}
local want = { "IGUI_MVM_Reason_RENT_LOCKED", "IGUI_MVM_Reason_GUARD_FULL", "IGUI_MVM_Reason_GUARD_NOT_SLOTS",
    "IGUI_MVM_State_RELEASED_RENT_EXPIRED", "IGUI_MVM_State_LOCKED", "IGUI_MVM_Product_" .. MVM.ECON_PRODUCT,
    "IGUI_MVM_Product_" .. MVM.GUARD_PRODUCT }
-- 玩家正常操作會被伺服器拒絕（enforcement）的原因：提示要寫出原因
for _, code in ipairs({ "TOO_FAR", "CARRIER_UNBOUND", "CARRIER_LOADED", "CARRIER_FULL", "QUARANTINED", "NOT_READY" }) do want[#want + 1] = "IGUI_MVM_Reason_" .. code end
for i = 1, 3 do want[#want + 1] = "IGUI_MVM_ClaimRisk_" .. i; want[#want + 1] = "IGUI_MVM_Disclosure_" .. i end
for _, lang in ipairs({ "CH", "CN", "EN", "JP" }) do
    local fh = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json")
    local json = fh and fh:read("*a") or ""
    if fh then fh:close() end
    for _, k in ipairs(want) do if not json:find('"' .. k .. '"', 1, true) then missing[#missing + 1] = lang .. ":" .. k end end
end
check(#missing == 0, "組字串用到的翻譯鍵（原因、狀態、產品名、風險行、揭露）四語都有（缺：" .. table.concat(missing, ",") .. "）")

local loose = vehicle(174, 1774, 9774, "Base.CarNormal", 1, 1)
local function snap(id, guard) MVM.clientReceive("fleetSnapshot", { to = "gcl", streamId = id, seq = 0, guard = guard, rows = {} }) end
snap("g7b", { mode = MVM.GUARD.OFF })
local offText = MVM.claimText(0, loose)
snap("g7c", { mode = MVM.GUARD.ALL })
local allText = MVM.claimText(0, loose)
snap("g7d", { mode = MVM.GUARD.SLOTS, used = 1, total = 3 })
local slotText = MVM.claimText(0, loose)
snap("g7e", nil)
SB.ParkedGuard = MVM.GUARD.OFF
local localText = MVM.claimText(0, loose)
SB.ParkedGuard = MVM.GUARD.ALL
check(offText == "IGUI_MVM_ClaimDisclosure(CarNormal)\nIGUI_MVM_ClaimRisk_1" and allText == "IGUI_MVM_ClaimDisclosure(CarNormal)\nIGUI_MVM_ClaimRisk_2"
    and slotText == "IGUI_MVM_ClaimDisclosure(CarNormal)\nIGUI_MVM_ClaimRisk_3(1,3)" and localText == "IGUI_MVM_ClaimDisclosure(CarNormal)\nIGUI_MVM_ClaimRisk_1",
    "綁定確認：風險行依伺服器模式（SLOTS 帶保全名額已用／總數），還沒收到快照用本機沙盒")
-- 右鍵「車輛管理」子選單：別人的車第一列寫車主（陌生人讀見證、被分享的讀伺服器的列），有權限灰字（~）並在下一列寫能做什麼，
-- 什麼都不能用的紅字（!）；舊見證沒有車主名退回「別人的車」；自己的車不寫車主
local function subMenu(v)
    local function menu()
        local m = { options = {} }
        function m:addOption(name) local o = { name = name }; self.options[#self.options + 1] = o; return o end
        function m:addSubMenu(o, s) o.sub = s end
        return m
    end
    local root, savedMenu, savedHooks = menu(), ISContextMenu, MVM.clientMenuHooks
    ISContextMenu, MVM.clientMenuHooks = { getNew = function() return menu() end }, {}
    ISVehicleMenu.FillMenuOutsideVehicle(0, root, v, false)
    ISContextMenu, MVM.clientMenuHooks = savedMenu, savedHooks
    local out = {}
    for _, o in ipairs(root.options[#root.options].sub.options) do
        out[#out + 1] = o.name .. (o.notAvailable and "!" or "") .. (o.isDisabled and "~" or "")
    end
    return table.concat(out, " | ")
end
local function wcar(id, w) local v = vehicle(id, 1700 + id, 9700 + id, "Base.CarNormal", 1, 1); rawset(v.parts.Engine.md, "MinidoracatVehicleManager", w); return v end
local AC = MVM.ACTIONS
MVM.clientReceive("fleetSnapshot", { to = "gcl", streamId = "g7m", seq = 0, pub = { mQ = AC.PASSENGER + AC.DRIVE }, rows = {
    { oid = "mOwn", role = "OWNER", state = "ACTIVE", owner = "gcl" },
    { oid = "mMem", role = "MEMBER", state = "ACTIVE", owner = "alice", myBits = AC.PASSENGER } } })
local ownerRow = getText("IGUI_MVM_AdminOwner", "alice")
check(subMenu(wcar(181, { oid = "mP", owner = "alice" })) == ownerRow .. "!"
    and subMenu(wcar(182, { oid = "mQ", owner = "alice" })) == ownerRow .. "~ | "
        .. getText("ContextMenu_MVM_PublicVehicle", F.actionsText(AC.PASSENGER + AC.DRIVE)) .. "~"
    and subMenu(wcar(183, { oid = "mMem" })) == ownerRow .. "~ | " .. getText("IGUI_MVM_YourActions", F.actionsText(AC.PASSENGER)) .. "~"
    and subMenu(wcar(184, { oid = "mOld" })) == "ContextMenu_MVM_ClaimedByOther!"
    and subMenu(wcar(185, { oid = "mOwn", owner = "gcl" })) == "ContextMenu_MVM_Unclaim",
    "右鍵子選單：別人的車第一列是車主（沒權限紅字；公開／被分享灰字，下一列寫能做什麼）；舊見證沒車主名退回「別人的車」；自己的車不寫車主")
isClient, HaloTextHelper.addBadText, HaloTextHelper.addGoodText = savedIsClient, savedBad, savedGood
end)();

(function()
out("情境 N1：車主通知紀錄（離線也記、合併、上限與保留天數、已讀、檔案、快照與即時通知帶編號、客戶端未讀與紀錄分頁）")
boot()
local N, P = MVM.Notices, MVM.Parked
for k in pairs(N.cache) do N.cache[k] = nil end
SB.ParkedGuard = MVM.GUARD.ALL
local OW, A1, A2 = player("nown", 1, 1), player("natk", 1, 1), player("natk2", 1, 1)
local v = GH.car(181)
local r = rec(claim(OW, v).oid)
r.customName = "Blue\tVan\n%41" -- 車名可含 TAB、換行（TYPES.text）與 %：檔案逐欄編碼
GH.tick()
local function offline(p) for i = #online, 1, -1 do if online[i] == p then table.remove(online, i) end end end
local function back(p) online[#online + 1] = p end
offline(OW)
local sent0 = GH.count(OW, "notice")
P.onAttack(A1, r.oid)
local list = N.list("nown")
local e = list[1]
check(GH.count(OW, "notice") == sent0 and #list == 1 and e.key == "IGUI_MVM_Attack_Guarded" and e.oid == r.oid and e.who == "natk"
    and e.live == false and e.c == 1 and e.name == "Blue\tVan\n%41" and e.script == r.vehicleScript,
    "車主不在線被攻擊：不送通知，記一筆（哪台車、誰、當時的車名與車型、離線收到）")
nowMs = nowMs + P.NOTICE_MS
P.onAttack(A1, r.oid)
list = N.list("nown")
check(#list == 1 and list[1].c == 2 and list[1].t == nowMs, "同一台車、同一攻擊者 10 分鐘內再攻擊：併成一則（2 次），時間改成最近一次")
nowMs = nowMs + P.NOTICE_MS
P.onAttack(A2, r.oid)
list = N.list("nown")
check(#list == 2 and list[2].who == "natk2" and list[2].c == 1, "換一個攻擊者：另記一則")
nowMs = nowMs + N.MERGE_MS + 1
P.onAttack(A2, r.oid)
list = N.list("nown")
check(#list == 3 and list[3].c == 1 and list[3].id == list[2].id + 1, "隔了 10 分鐘以上：另記一則，編號接續")
for k in pairs(N.cache) do N.cache[k] = nil end
local again = N.list("nown")
check(#again == 3 and again[1].c == 2 and again[1].name == "Blue\tVan\n%41" and again[1].live == false and again[3].id == list[3].id,
    "伺服器重開（清快取）從檔案讀回：次數、車名（TAB、換行、%）、離線旗標、編號都在")
back(OW)
cmd(OW, "fleetSubscribe", {}, false)
local snap = lastOf(OW, "fleetSnapshot")
check(#snap.notices == 3 and snap.noticeRead == 0 and snap.notices[1].who == "natk", "上線：快照帶自己的通知紀錄（舊到新）與已讀時間")
cmd(A1, "fleetSubscribe", {}, false)
check(#lastOf(A1, "fleetSnapshot").notices == 0, "別人的快照不帶這位車主的紀錄")
local n1 = GH.count(OW, "notice")
nowMs = nowMs + P.NOTICE_MS
P.onAttack(A1, r.oid)
local live = lastOf(OW, "notice")
list = N.list("nown")
check(GH.count(OW, "notice") == n1 + 1 and live.id == list[#list].id and live.t == nowMs and live.c == 1 and live.live == true
    and live.name == "Blue\tVan\n%41" and list[#list].live == true,
    "車主在線：即時送通知並記一筆，通知帶紀錄的編號、時間、次數與車名（紀錄分頁同一則）")
offline(OW)
nowMs = nowMs + P.NOTICE_MS
P.onAttack(A1, r.oid)
list = N.list("nown")
check(#list == 4 and list[4].c == 2 and list[4].live == false, "在線看過的那則之後離線又被同一人攻擊：併進同一則，改成離線收到（算未讀）")
back(OW)
local bad1 = cmd(OW, "noticesRead", { upToMs = -1 })
local bad2 = cmd(OW, "noticesRead", { upToMs = "1" })
local bad3 = cmd(OW, "noticesRead", { upToMs = 5, extra = 1 })
check(bad1.reason == "BAD_ARGS" and bad2.reason == "BAD_ARGS" and bad3.reason == "BAD_ARGS" and N.cache.nown.read == 0,
    "noticesRead：只收非負整數毫秒，不收多的欄位")
local ok1 = cmd(OW, "noticesRead", { upToMs = nowMs + 3600000 })
check(ok1.ok and N.cache.nown.read == nowMs, "已讀時間夾到伺服器現在（不能先把之後的通知標成已讀）")
local readAt = N.cache.nown.read
cmd(OW, "noticesRead", { upToMs = 1 })
check(N.cache.nown.read == readAt, "已讀時間不倒退")
for k in pairs(N.cache) do N.cache[k] = nil end
check(select(2, N.list("nown")) == readAt, "已讀時間存在檔案裡")
player("ncap", 1, 1)
offline(online[#online])
for i = 1, N.MAX + 5 do S.notify("ncap", { key = "IGUI_MVM_Rent_Unlocked", n = i, bad = false }) end
list = N.list("ncap")
check(#list == N.MAX and list[1].n == 6 and list[#list].n == N.MAX + 5, "最多留 " .. N.MAX .. " 則：最舊的先刪（沒有車的通知不合併）")
nowMs = nowMs + N.KEEP_MS + 1
check(#N.list("ncap") == 0, "超過保留天數的通知不再列出")
check(N.fileName("Alice") ~= N.fileName("alice") and N.fileName("a/b:c\\d"):match("^%x+$") ~= nil,
    "檔名：大小寫不同的帳號不同檔（Windows 檔名不分大小寫），沒有路徑或保留字元")

local savedIsClient, savedBad, savedGood = isClient, HaloTextHelper.addBadText, HaloTextHelper.addGoodText
isClient = function() return true end
local toasts = {}
HaloTextHelper.addBadText = function(_, s) toasts[#toasts + 1] = s end
HaloTextHelper.addGoodText = function(_, s) toasts[#toasts + 1] = s end
online = {}
player("ncl", 1, 1)
MVM.Client.noticeHinted = nil
local NS = { { id = 1, t = 100, key = "IGUI_MVM_Attack_Guarded", oid = "gone", who = "x", live = false, c = 3, name = "Old Car" },
    { id = 2, t = 200, key = "IGUI_MVM_Guard_Repaired", oid = "here", live = true, c = 1 },
    { id = 3, t = 300, key = "IGUI_MVM_Rent_Unlocked", n = 1, live = false, c = 1 } }
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n1", seq = 0,
    rows = { { oid = "here", role = "OWNER", state = "ACTIVE", name = "Mine" } }, notices = NS, noticeRead = 150 })
local b = MVM.Client.buckets.ncl
check(MVM.noticeUnread(b) == 1 and MVM.noticeUnreadLocal() == 1 and #toasts == 1 and toasts[1] == "IGUI_MVM_Notice_Offline(1)",
    "登入快照：離線時收到、比已讀時間新的才算未讀（在線看過的不算），提示一次")
check(MVM.noticeText(b, NS[1]) == "IGUI_MVM_Attack_Guarded(Old Car,x)IGUI_MVM_Notice_Times(3)"
    and MVM.noticeText(b, NS[2]) == "IGUI_MVM_Guard_Repaired(Mine)"
    and MVM.noticeText(b, { key = "K", oid = "gone2", script = "Base.Van" }) == "K(Van)",
    "紀錄文字：車還在車隊用現在的名稱，不在了用當時記的車名或車型；併過的加次數")
local notice = MVM.clientHandlers.notice
notice({ to = "ncl", id = 3, t = 400, key = "IGUI_MVM_Rent_Unlocked", n = 1, c = 2, live = false })
notice({ to = "ncl", id = 4, t = 500, key = "IGUI_MVM_Guard_Repaired", oid = "here", c = 1, live = true })
check(#b.notices == 4 and b.notices[3].c == 2 and b.notices[3].t == 400 and b.notices[4].id == 4
    and toasts[#toasts] == "IGUI_MVM_Guard_Repaired(Mine)",
    "即時通知：同編號（伺服器併過）更新原本那則，新的接在最後，照樣跳通知")
local F = MVM.FleetUI
local items = F.noticeItems(b, "", 150)
check(#items == 4 and items[1].e.id == 4 and items[4].e.id == 1 and items[2].unread == true and items[4].unread == false
    and items[1].unread == false, "紀錄分頁：新到舊；打開分頁當時的已讀時間之後、離線時收到的標未讀")
check(#F.noticeItems(b, "old car", 0) == 1, "紀錄分頁：搜尋比對通知文字（不分大小寫）")
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n2", seq = 0, rows = {}, notices = NS, noticeRead = 0 })
check(#toasts == 3, "之後的快照不再提示離線通知")
-- 租約鎖定的登入提醒：登入後第一份快照，自己有寬限中、保留中的車就各提醒一次（台數＋最早的截止），接在離線通知提示之後
local K1, K2 = 1790439302927, 1790439302927 + 86400000
local G1 = K1 - 86400000
local keptRows = { { oid = "k1", role = "OWNER", state = "ACTIVE", lock = "RENT", lockKeepUntilMs = K2 },
    { oid = "k2", role = "OWNER", state = "ACTIVE", lock = "RENT", lockKeepUntilMs = K1 },
    { oid = "m1", role = "MEMBER", state = "ACTIVE", owner = "x", myBits = 1, lock = "RENT", lockKeepUntilMs = G1 } }
local graceRows = { { oid = "g1", role = "OWNER", state = "ACTIVE", lock = "RENT", lockUntilMs = K2 },
    { oid = "g2", role = "OWNER", state = "ACTIVE", lock = "RENT", lockUntilMs = G1 },
    { oid = "m2", role = "MEMBER", state = "ACTIVE", owner = "x", myBits = 1, lock = "RENT", lockUntilMs = G1 - 86400000 } }
local keptToast = "IGUI_MVM_Rent_Kept(2," .. MVM.dateTimeText(K1) .. ")"
local graceToast = "IGUI_MVM_Rent_Locked(2," .. MVM.dateTimeText(G1) .. ")"
MVM.Client.noticeHinted = nil
local t0 = #toasts
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n3", seq = 0, rows = keptRows, notices = {}, noticeRead = 0 })
check(#toasts == t0 + 1 and toasts[#toasts] == keptToast and MVM.dateTimeText(K1) ~= MVM.dateTimeText(K2)
    and MVM.dateTimeText(G1) ~= MVM.dateTimeText(K1),
    "登入快照有保留中的車：提醒一則，只數自己是車主的保留車（被分享的不算），寫最早的截止")
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n4", seq = 0, rows = keptRows, notices = {}, noticeRead = 0 })
check(#toasts == t0 + 1, "之後的快照不再提醒保留期")
MVM.Client.noticeHinted = nil
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n5", seq = 0, rows = keptRows, notices = NS, noticeRead = 150 })
check(#toasts == t0 + 3 and toasts[#toasts - 1] == "IGUI_MVM_Notice_Offline(1)" and toasts[#toasts] == keptToast,
    "同時有離線通知：兩則，離線通知提示在前、保留期提醒在後")
MVM.Client.noticeHinted = nil
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n6", seq = 0,
    rows = { keptRows[3], graceRows[3], { oid = "u1", role = "OWNER", state = "ACTIVE", lock = "RENT" } }, notices = {}, noticeRead = 0 })
check(#toasts == t0 + 3, "沒有自己的寬限或保留車（只有被分享的車、還沒有截止時間的鎖）：不提醒")
MVM.Client.noticeHinted = nil
MVM.clientReceive("fleetSnapshot", { to = "other", streamId = "n7", seq = 0, rows = keptRows, notices = NS, noticeRead = 0 })
check(#toasts == t0 + 3 and MVM.Client.noticeHinted == nil, "不是寄給本機玩家的快照：不提醒，也不用掉這次登入的提醒")
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n8", seq = 0, rows = keptRows, notices = {}, noticeRead = 0 })
check(#toasts == t0 + 4 and toasts[#toasts] == keptToast, "之後自己的第一份快照照樣提醒")
MVM.Client.noticeHinted = nil
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n9", seq = 0, rows = graceRows, notices = {}, noticeRead = 0 })
check(#toasts == t0 + 5 and toasts[#toasts] == graceToast,
    "登入快照有寬限中的車：提醒一則（鎖定當下那句），只數自己是車主的，寫最早的寬限截止")
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n10", seq = 0, rows = graceRows, notices = {}, noticeRead = 0 })
check(#toasts == t0 + 5, "之後的快照不再提醒寬限期")
MVM.Client.noticeHinted = nil
MVM.clientReceive("fleetSnapshot", { to = "ncl", streamId = "n11", seq = 0,
    rows = { keptRows[1], graceRows[1], keptRows[2], graceRows[2] }, notices = {}, noticeRead = 0 })
check(#toasts == t0 + 7 and toasts[#toasts - 1] == graceToast and toasts[#toasts] == keptToast,
    "寬限與保留的車都有：各一則，寬限在前、保留在後，各算各的台數與截止")
isClient, HaloTextHelper.addBadText, HaloTextHelper.addGoodText = savedIsClient, savedBad, savedGood
SB.ParkedGuard = MVM.GUARD.ALL
end)();
(function()
out("情境 FP：陣營換領袖 → 整批暫停、通知車主、成員看到原因；車主一鍵恢復；客戶端暫停列、轉讓提醒台數、陣營同步重要資料")
boot()
local AC = MVM.ACTIONS
local L, M, C2, N, X = player("fpl", 1, 1), player("fpm", 1, 1), player("fpc", 1, 1), player("fpn", 1, 1), player("fpx", 1, 1)
local crew = newFaction("Crew", "fpl", { "fpm", "fpc", "fpn" })
local solo = newFaction("Solo", "fpx", {})
local function car(id) return vehicle(id, 3000 + id, 7000 + id, "Base.CarNormal", 1, 1) end
local v1, v2, v3, v4, v5 = car(301), car(302), car(303), car(304), car(305)
local r1, r2, r3 = rec(claim(L, v1).oid), rec(claim(L, v2).oid), rec(claim(M, v3).oid)
local r4, r5 = rec(claim(X, v4).oid), rec(claim(X, v5).oid)
local function share(p, r, bits)
    return cmd(p, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true, actionBits = bits }).ok
end
check(share(L, r1, AC.DRIVE + AC.CARGO) and share(L, r2, AC.PASSENGER) and share(M, r3, AC.DRIVE) and share(X, r4, AC.DRIVE)
    and share(X, r5, AC.PASSENGER) and O.canUse(C2, v1, "DRIVE") and O.canUse(C2, v3, "DRIVE"), "換領袖前：分享給陣營的車成員都能用")
local nL, nM, l0 = GH.count(L, "notice"), GH.count(M, "notice"), #logLines
crew.owner, crew.members = "fpn", { "fpm", "fpc", "fpl" } -- 原版轉讓：原領袖變成員（FactionChangeOwnerPacket.java:61-63）
local ok, why = O.canUse(C2, v1, "DRIVE")
check(not ok and why == "FACTION_PAUSED", "換領袖後成員第一次碰車：拒絕，原因 FACTION_PAUSED（不是一般的沒有分享）")
check(r1.factionState == "SUSPENDED" and r2.factionState == "SUSPENDED" and r3.factionState == "SUSPENDED" and r4.factionState == "GRANTED"
    and GH.logged(l0, "ACL_CHANGE", r3.oid, "FACTION_SUSPENDED"),
    "同一陣營、綁原領袖的分享整批暫停（別的車主的也一起，逐台寫稽核），別的陣營不受影響")
local noteL, noteM = lastOf(L, "notice"), lastOf(M, "notice")
check(GH.count(L, "notice") == nL + 1 and noteL.key == "IGUI_MVM_Notice_FactionPaused" and noteL.who == "Crew" and noteL.n == 2
    and GH.count(M, "notice") == nM + 1 and noteM.n == 1 and MVM.Notices.list("fpm")[1].key == "IGUI_MVM_Notice_FactionPaused",
    "每位車主一則通知（陣營名、自己被暫停幾台），也記進通知紀錄")
local okX, whyX = O.canUse(X, v1, "DRIVE")
local _, why2 = O.canUse(C2, v2, "PASSENGER")
check(not okX and whyX == "NOT_AUTHORIZED" and O.canUse(L, v1, "DRIVE") and why2 == "FACTION_PAUSED" and select(2, O.canUse(C2, v1, "MANAGE")) == "NOT_AUTHORIZED",
    "陌生人照舊 NOT_AUTHORIZED、車主照常、同陣營其他暫停的車也是 FACTION_PAUSED；MANAGE 不說暫停")
do -- 前蓋多選一（修理或拆零件）全不過：挑有紀錄、最具體的原因（只分享拆零件給陣營、暫停中 → FACTION_PAUSED，不是修理那筆的 NOT_AUTHORIZED）
    G.install("FP")
    local bits = r1.factionActionBits
    r1.factionActionBits = AC.SALVAGE
    local lid = part("EngineDoor")
    lid.vehicle, v1.parts.EngineDoor = v1, lid
    v1.order[#v1.order + 1] = lid
    intent(C2, "ISOpenVehicleDoor", v1, "EngineDoor")
    local okLid = stage(A("ISOpenVehicleDoor", { character = C2, part = lid, vehicle = v1 }), "complete")
    r1.factionActionBits = bits
    check(okLid == false and lastOf(C2, "enforcement").reason == "FACTION_PAUSED", "前蓋多選一都不過：提示陣營分享暫停（拆零件那筆），不是沒有分享")
end
cmd(C2, "fleetSubscribe", {}, false)
local snap = lastOf(C2, "fleetSnapshot")
local listed, keys = false, 0
for _, row in ipairs(snap.rows) do if row.oid == r1.oid or row.oid == r3.oid then listed = true end end
local g = snap.factionPaused[1]
for _ in pairs(g or {}) do keys = keys + 1 end
check(not listed and #snap.factionPaused == 1 and g.name == "Crew" and #g.oids == 3 and keys == 2,
    "成員快照：分享給我沒有這些車，暫停資訊只有陣營名與 3 個 oid（不給車名、車主、位置）")
cmd(X, "fleetSubscribe", {}, false)
cmd(L, "fleetSubscribe", {}, false)
local lrow
for _, row in ipairs(lastOf(L, "fleetSnapshot").rows) do if row.oid == r1.oid then lrow = row end end
check(#lastOf(X, "fleetSnapshot").factionPaused == 0 and #lastOf(L, "fleetSnapshot").factionPaused == 1
    and lrow.factionState == "SUSPENDED" and lrow.factionLeader == "fpl" and lrow.factionName == "Crew",
    "不在陣營的人沒有暫停資訊；車主的列暫停中、帶分享當下的領袖（客戶端比對是不是換了領袖）")
-- 沒人碰車：任何人組車隊清單時就整批暫停
local nX = GH.count(X, "notice")
solo.name = "Solo2" -- 原版改名：getFaction("Solo") 找不到
cmd(C2, "fleetResync", {}, false)
local noteX = lastOf(X, "notice")
check(r4.factionState == "SUSPENDED" and r5.factionState == "SUSPENDED" and GH.count(X, "notice") == nX + 1
    and noteX.key == "IGUI_MVM_Notice_FactionGone" and noteX.n == 2,
    "陣營改名：任何人組車隊清單時就整批暫停（不必等成員碰車），車主收到「解散、改名或重建」通知")

-- 一鍵恢復
do
    O.mapSet("identityBindings", "fpn", { reserved = true })
    local denied = cmd(L, "restoreFactionShare", { oids = { r1.oid, r2.oid } })
    check(not denied.ok and denied.reason == "TARGET_LOCKED" and r1.factionState == "SUSPENDED", "陣營新領袖為保留名，批次恢復不得先寫入")
    O.state().identityBindings.fpn.reserved = false
end
l0 = #logLines
local ack = cmd(L, "restoreFactionShare", { oids = { r1.oid, r2.oid } })
check(ack.ok and ack.restored == 2 and ack.failed == 0 and r1.factionState == "GRANTED" and r1.factionOwnerUser == "fpn"
    and r1.factionActionBits == AC.DRIVE + AC.CARGO and r2.factionActionBits == AC.PASSENGER and GH.logged(l0, "ACL_CHANGE", "FACTION_RESTORED"),
    "車主一鍵恢復：改綁現在的領袖，權限照原本的（不必重勾），寫稽核")
check(O.canUse(C2, v1, "CARGO") and O.canUse(C2, v2, "PASSENGER") and not O.canUse(C2, v3, "DRIVE"), "恢復的車成員可用；別人的車仍暫停")
local g2 = lastOf(C2, "fleetSnapshot").factionPaused[1]
check(g2 and #g2.oids == 1 and g2.oids[1] == r3.oid, "恢復後重送陣營成員的快照：暫停資訊只剩沒恢復的車")
check(cmd(L, "restoreFactionShare", { oids = { r1.oid } }).restored == 1 and r1.factionOwnerUser == "fpn", "再按一次：已恢復的算成功，不重複改")
check(cmd(L, "restoreFactionShare", { oids = { r3.oid } }).reason == "NOT_OWNER", "別人的車：NOT_OWNER")
crew.members = { "fpc", "fpl" }
check(cmd(M, "restoreFactionShare", { oids = { r3.oid } }).reason == "FACTION_LEFT" and r3.factionState == "SUSPENDED",
    "車主已離開陣營：FACTION_LEFT，不恢復")
crew.members = { "fpm", "fpc", "fpl" }
check(cmd(X, "restoreFactionShare", { oids = { r4.oid } }).reason == "FACTION_GONE", "原本的陣營已不在（改名）：FACTION_GONE")
local part = cmd(M, "restoreFactionShare", { oids = { r3.oid, r4.oid } })
check(part.ok and part.restored == 1 and part.failed == 1 and part.failReason == "NOT_OWNER" and r3.factionState == "GRANTED",
    "部分成功：回恢復幾台、沒恢復幾台與第一個原因")
check(cmd(L, "restoreFactionShare", { oids = {} }).reason == "BAD_ARGS"
    and cmd(L, "restoreFactionShare", { oids = { r1.oid, r1.oid } }).reason == "BAD_ARGS"
    and cmd(L, "restoreFactionShare", { oids = { "bad oid!" } }).reason == "BAD_ARGS", "清單是空的、重複或 oid 不合法：BAD_ARGS")
SB.AllowFactionShare = false
check(cmd(L, "restoreFactionShare", { oids = { r1.oid } }).reason == "FACTION_SHARE_DISABLED", "沙盒關閉陣營分享：不能恢復")
SB.AllowFactionShare = true
local many = {}
for i = 1, 25 do
    local v = car(400 + i)
    local r = O.createRecord("fpl", v, O.hostPart(v, nil))
    r.factionShare, r.factionName, r.factionOwnerUser, r.factionState, r.factionActionBits = true, "Crew", "fpl", "SUSPENDED", AC.PASSENGER
    many[i] = r.oid
end
local big = cmd(L, "restoreFactionShare", { oids = many })
check(big.ok and big.restored == 25 and rec(many[25]).factionOwnerUser == "fpn",
    "一個命令恢復 25 台（逐台送 setFactionShare 會撞每 5 秒 20 個命令的限流）")

-- 客戶端：暫停列、轉讓提醒台數、原因文字、陣營同步
local F = MVM.FleetUI
local function own(oid, name, state, fstate, fname, leader, bits)
    return { oid = oid, role = "OWNER", name = name, state = state, factionShare = true, factionState = fstate, factionName = fname,
        factionLeader = leader, factionActionBits = bits }
end
local rowsT = { a = own("a", "Bravo", "ACTIVE", "SUSPENDED", "Crew", "fpl", AC.DRIVE),
    b = own("b", "Alpha", "ACTIVE", "SUSPENDED", "Crew", "fpl", AC.PASSENGER),
    c = own("c", "Gone", "ACTIVE", "SUSPENDED", "Old", "fpl", AC.DRIVE),
    d = own("d", "Live", "ACTIVE", "GRANTED", "Crew", "fpn", AC.DRIVE),
    e = own("e", "Dead", "RELEASED", "SUSPENDED", "Crew", "fpl", AC.DRIVE),
    f = { oid = "f", role = "FACTION", state = "ACTIVE", myBits = AC.DRIVE } }
local info = function(name) if name == "Crew" then return { leader = "fpn", mine = true } end return nil end
local groups = F.pausedGroups(rowsT, info)
local g1 = groups[1]
check(#groups == 1 and g1.kind == "FPAUSE" and g1.name == "Crew" and g1.leader == "fpn" and g1.changed and #g1.rows == 2
    and g1.rows[1].oid == "b" and g1.rows[2].oid == "a",
    "我的車暫停列：同陣營的暫停車一組（依車名排序）；陣營不在、分享中、已結束的不列；綁的領袖不是現在的＝換了領袖")
check(F.pausedTitle(g1) == "IGUI_MVM_FactionPaused_Title(Crew)" and F.pausedSub(g1) == "IGUI_MVM_FactionPaused_Count(2)",
    "暫停列標題寫陣營換了領袖、副標寫台數")
rowsT.a.factionLeader, rowsT.b.factionLeader = "fpn", "fpn"
check(F.pausedTitle(F.pausedGroups(rowsT, info)[1]) == "IGUI_MVM_FactionPaused_TitleOther(Crew)", "領袖沒換（同名重建）：標題只寫分享已暫停")
check(#F.pausedGroups(rowsT, function() return { leader = "fpn", mine = false } end) == 0, "自己已不在這個陣營：不列（沒辦法一鍵恢復）")
check(F.factionShareCount({ rows = rowsT }) == 2, "轉讓提醒台數：分享給我的陣營車＋自己分享給陣營中的車（暫停、已結束的不算）")
local items = F.sharedPausedItems({ factionPaused = { { name = "Crew", oids = { "x1", "x2" } } } })
check(#items == 1 and items[1].kind == "FPAUSED_SHARED" and items[1].n == 2
    and F.pausedTitle(items[1]) == "IGUI_MVM_FactionPaused_SharedTitle(Crew)" and F.pausedSub(items[1]) == "IGUI_MVM_FactionPaused_SharedCount(2)",
    "分享給我的暫停提示列：陣營名與台數")

local savedIsClient, savedBad, savedMismatch, realGetText = isClient, HaloTextHelper.addBadText, MVM.Client.protocolMismatch, getText
isClient = function() return true end
MVM.Client.protocolMismatch = false
online = {}
local me = player("fpme", 1, 1)
local function witnessed(id, oid) local v = car(id); rawset(v.parts.Engine.md, "MinidoracatVehicleManager", { oid = oid }); return v end
local vp, vo = witnessed(320, "x1"), witnessed(321, "x9")
MVM.clientReceive("fleetSnapshot", { to = "fpme", streamId = "fp1", seq = 0, rows = {},
    factionPaused = { { name = "Crew", oids = { "x1", "x2" } } } })
local okc, whyc = MVM.clientCanUse(me, vp, "DRIVE")
local okd, whyd = MVM.clientCanUse(me, vo, "DRIVE")
check(not okc and whyc == "FACTION_PAUSED" and not okd and whyd == "NOT_AUTHORIZED" and MVM.Client.buckets.fpme.pausedOids.x2 == "Crew",
    "客戶端：暫停中的陣營車原因 FACTION_PAUSED（上車檢查顯示原因），其他別人的車照舊")
local toast
HaloTextHelper.addBadText = function(_, s) toast = s end
getText = function(k, ...) if k == "IGUI_MVM_Reason_FACTION_PAUSED" then return "paused text" end return realGetText(k, ...) end
nowMs = nowMs + 9000
MVM.clientHandlers.enforcement({ to = "fpme", action = "ISOpenVehicleDoor", reason = "FACTION_PAUSED" })
getText = realGetText
check(toast == "paused text", "伺服器拒絕 FACTION_PAUSED：說陣營分享暫停、請車主恢復")
clientSent = {}
crew.members[#crew.members + 1] = "fpme"
nowMs = nowMs + 3000
MVM.Client.onSyncFaction("Crew")
MVM.Client.onSyncFaction("Crew")
local n1 = #clientSent
crew.members[#crew.members] = nil
nowMs = nowMs + 3000
MVM.Client.onSyncFaction("Crew")
local n2 = #clientSent
nowMs = nowMs + 3000
MVM.Client.onSyncFaction("Crew")
MVM.Client.onSyncFaction("Solo2")
check(n1 == 1 and clientSent[1].command == "fleetResync" and n2 == 2 and #clientSent == 2,
    "原版陣營同步：自己在（或剛離開）的陣營才重要車隊資料，2 秒內只送一次；不相干的陣營不送")
isClient, HaloTextHelper.addBadText, MVM.Client.protocolMismatch = savedIsClient, savedBad, savedMismatch

local missing = {}
local want = { "IGUI_MVM_Reason_FACTION_PAUSED", "IGUI_MVM_Notice_FactionPaused", "IGUI_MVM_Notice_FactionGone",
    "IGUI_MVM_FactionPaused_Title", "IGUI_MVM_FactionPaused_TitleOther", "IGUI_MVM_FactionPaused_Count", "IGUI_MVM_FactionPaused_Leader",
    "IGUI_MVM_FactionPaused_Explain", "IGUI_MVM_FactionPaused_SharedTitle", "IGUI_MVM_FactionPaused_SharedCount",
    "IGUI_MVM_FactionPaused_SharedExplain", "IGUI_MVM_Section_Restore", "IGUI_MVM_Btn_CheckAll", "IGUI_MVM_Btn_CheckNone",
    "IGUI_MVM_CheckAll_Tip", "IGUI_MVM_Btn_RestoreN", "IGUI_MVM_Restore_Done", "IGUI_MVM_Restore_Partial", "IGUI_MVM_Restore_PickOne",
    "IGUI_MVM_FactionTransfer_Warn", "IGUI_MVM_Btn_TransferFaction" }
for _, lang in ipairs({ "CH", "CN", "EN", "JP" }) do
    local fh = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json")
    local json = fh and fh:read("*a") or ""
    if fh then fh:close() end
    for _, k in ipairs(want) do if not json:find('"' .. k .. '"', 1, true) then missing[#missing + 1] = lang .. ":" .. k end end
end
check(#missing == 0, "陣營分享暫停與恢復的文字四語都有（缺：" .. table.concat(missing, ",") .. "）")
end)();
(function()
out("情境 KT：其他 MOD 的介面（伺服器 canTrackKeyId 用 keyId 問 TRACK、客戶端 listOwned 列車隊）")
boot()
local AC, API = MVM.ACTIONS, MinidoracatVehicleManagerAPI
local OW, MB, ST = player("kown", 1, 1), player("kmem", 1, 1), player("kstr", 1, 1)
local AD, FM = player("kadm", 1, 1, { admin = true }), player("kfac", 1, 1)
for _, p in ipairs({ OW, MB, ST, AD, FM }) do cmd(p, "fleetSubscribe", {}, false) end
local car, car2 = vehicle(71, 9701, 97001, "Base.CarNormal", 1, 1), vehicle(72, 9702, 97002, "Base.CarNormal", 1, 1)
local r, r2 = rec(claim(OW, car).oid), rec(claim(OW, car2).oid)
cmd(OW, "addMember", { expectedOid = r.oid, username = "kmem", actionBits = AC.DRIVE + AC.TRACK })
newFaction("KWolves", "kown", { "kfac" })
cmd(OW, "setFactionShare", { expectedOid = r.oid, expectedEpoch = r.epoch, enabled = true, actionBits = AC.TRACK })
O.setState(r2, "QUARANTINED", "TEST")
check(type(API.canTrackKeyId) == "function" and type(API.listOwned) == "function", "兩個介面都掛在公開 API 表上")
local same, total = true, 0
for round = 1, 2 do
    if round == 2 then O.setOverride(AD, true) end
    for _, actor in ipairs({ OW, MB, ST, AD, FM }) do
        for _, v in ipairs({ car, car2 }) do
            total = total + 1
            local a1, w1 = O.canUse(actor, v, "TRACK")
            local a2, w2 = API.canTrackKeyId(actor, v.keyId)
            local a3, w3 = API.canTrackKeyId(actor, v.keyId, v.script) -- Tesla's call: with the model
            if a1 ~= a2 or w1 ~= w2 or a1 ~= a3 or w1 ~= w3 then same = false end
        end
    end
end
check(same and total == 20, "車主／成員／陌生人／管理員（越權開關）／陣營 × 一般與隔離紀錄：和 canUse(TRACK) 結果與原因相同（給不給車型都一樣）")
local n0 = #logLines
for _ = 1, 3 do API.canTrackKeyId(AD, car.keyId) end
local bypass = 0
for i = n0 + 1, #logLines do if logLines[i]:find("ADMIN_BYPASS", 1, true) then bypass = bypass + 1 end end
O.setOverride(AD, false)
check(select(2, API.canTrackKeyId(AD, car2.keyId)) == "QUARANTINED" and bypass == 0, "越權中輪詢不寫 ADMIN_BYPASS；關掉越權回原本的拒絕原因")
local ok, why = API.canTrackKeyId(ST, 12345)
check(ok and why == "UNCLAIMED", "沒有紀錄的 keyId＝沒綁定：true, UNCLAIMED（同 canUse）")
check(select(2, API.canTrackKeyId(OW, 1.5)) == "BAD_TARGET" and select(2, API.canTrackKeyId(nil, car.keyId)) == "BAD_TARGET",
    "keyId 不是整數、沒有玩家：拒絕")
-- 車不在世界上（拖車載走、被移除）：紀錄還在就照樣判
O.onPermanentlyRemove(car)
check(r.removedAtMs and API.canTrackKeyId(MB, car.keyId) and not API.canTrackKeyId(ST, car.keyId), "車不在世界上：成員照樣可以、陌生人照樣不行")
cmd(OW, "removeMember", { expectedOid = r.oid, username = "kmem" })
ok, why = API.canTrackKeyId(MB, car.keyId)
check(not ok and why == "NOT_AUTHORIZED", "收回分享後：NOT_AUTHORIZED（不因車沒載入就放行）")
r.lock = "RENT"
check(select(2, API.canTrackKeyId(OW, car.keyId)) == "RENT_LOCKED", "租用到期鎖住：車主也 RENT_LOCKED（同 allowsRecord）")
r.lock = nil
-- keyId 撞號：兩筆紀錄同一個 keyId，每筆都要過
local twin = vehicle(73, 9703, 97001, "Base.CarNormal", 1, 1)
local rt = rec(claim(MB, twin).oid)
check(rt and not API.canTrackKeyId(OW, 97001) and not API.canTrackKeyId(MB, 97001), "keyId 撞號：只過其中一筆的人都被拒")
-- Autotsar 載過車的拖車紀錄留著被載車的 keyId（KEYID_TOW）：給車型就只看那台車，不被別人的拖車擋下
O.setState(r2, "ACTIVE", "TEST")
local trl = vehicle(74, 9704, 97002, "Base.Trailer", 1, 1)
local rtl = rec(claim(ST, trl).oid)
ok, why = API.canTrackKeyId(OW, 97002, "Base.CarNormal")
check(rtl and not API.canTrackKeyId(OW, 97002) and ok and why == "OWNER" and select(2, API.canTrackKeyId(ST, 97002, "Base.Trailer")) == "OWNER"
    and not API.canTrackKeyId(ST, 97002, "Base.CarNormal"), "同 keyId 不同車型（拖車載過車）：給車型只判那個車型的紀錄，各自照權限")
ok, why = API.canTrackKeyId(ST, 97003, "Base.CarNormal")
check(ok and why == "UNCLAIMED" and select(2, API.canTrackKeyId(OW, 97002, 5)) == "BAD_TARGET"
    and select(2, API.canTrackKeyId(OW, 97002, "CarNormal")) == "BAD_TARGET" and select(2, API.canTrackKeyId(OW, 97002, "")) == "BAD_TARGET",
    "給車型也一樣：沒紀錄 UNCLAIMED；車型不是字串、不是完整車型（短名、空字串）拒絕，不會變成沒綁定放行")

-- 客戶端：餵伺服器送給車主的真快照（S.row 帶 keyId）
local savedIsClient = isClient
isClient = function() return true end
cmd(MB, "fleetSubscribe", {}, false)
O.setState(r2, "ACTIVE", "TEST")
cmd(OW, "addMember", { expectedOid = r2.oid, username = "kmem", actionBits = AC.DRIVE })
cmd(OW, "fleetSubscribe", {}, false)
MVM.Client.buckets = {}
check(API.listOwned(0) == nil, "還沒收到車隊資料：nil")
MVM.clientReceive("fleetSnapshot", lastOf(OW, "fleetSnapshot"))
local list, by = API.listOwned(0), {}
for _, c in ipairs(list) do by[c.oid] = c end
check(#list == 2 and by[r.oid] and by[r.oid].keyId == 97001 and by[r.oid].mine and by[r.oid].script == "Base.CarNormal"
    and by[r.oid].x == r.lastKnownX and by[r.oid].ageMs and by[r2.oid].keyId == 97002, "車主：兩台都在、帶 keyId、車型、最後位置與多舊")
MVM.clientReceive("trackDelta", { to = "kown", oid = r2.oid, x = 55, y = 66, z = 0, t = nowMs })
for _, c in ipairs(API.listOwned(0)) do by[c.oid] = c end
check(by[r2.oid].x == 55 and by[r2.oid].ageMs == 0, "10 秒內的即時位置優先")
MVM.Client.buckets = {}
online[1], online[2] = MB, OW
cmd(MB, "fleetSubscribe", {}, false)
MVM.clientReceive("fleetSnapshot", lastOf(MB, "fleetSnapshot"))
MVM.clientReceive("trackDelta", { to = "kmem", oid = r2.oid, x = 55, y = 66, z = 0, t = nowMs })
list, by = API.listOwned(0), {}
for _, c in ipairs(list) do by[c.oid] = c end
check(by[rt.oid] and by[rt.oid].mine and by[r2.oid] and not by[r2.oid].mine and by[r2.oid].x == nil and by[r2.oid].ageMs == nil
    and by[r.oid] == nil, "分享給我（沒有 TRACK）：在清單裡但沒有位置；收回分享的車不在清單")
MVM.clientReceive("fleetDelta", { to = "kmem", streamId = lastOf(MB, "fleetSnapshot").streamId, seq = 1,
    upserts = { { oid = rt.oid, role = "OWNER", state = "RELEASED", name = "", script = "Base.CarNormal" } }, removes = {} })
list = API.listOwned(0)
check(#list == 1 and list[1].oid == r2.oid, "已結束（解除綁定）的車不列")
isClient = savedIsClient
MVM.Client.buckets = {}
end)();
(function()
out("情境 SUM：AutoDrive 召喚（startSummon 要 DRIVE；召喚中的車不當停著的車保全）")
boot()
local G, P, AC = MVM.Guards, MVM.Parked, MVM.ACTIONS
SB.ParkedGuard = MVM.GUARD.ALL
-- 沒裝 AutoDrive、或 AutoDrive 舊版沒有召喚：什麼都不做
MinidoracatAutoDriveAPI = nil
G.install("SUM")
MinidoracatAutoDriveAPI = { navDeviceApiVersion = 1 }
G.install("SUM")
check(MinidoracatAutoDriveAPI.startSummon == nil, "沒裝 AutoDrive、或 API 沒有 startSummon：不出錯、不加函式")
-- 假 AutoDrive：startSummon 記呼叫次數、summonInfo 回 sessions 表
local AD = { calls = 0, sessions = {} }
MinidoracatAutoDriveAPI.startSummon = function(p, v, opts)
    AD.calls, AD.opts = AD.calls + 1, opts
    if p == nil or v == nil then return false, "UI_AD_BadArgs" end
    return true
end
G.install("SUM")
local API = MinidoracatAutoDriveAPI
local OW, DR, TR, ST = player("sown", 1, 1), player("sdrv", 1, 1), player("strk", 1, 1), player("sstr", 1, 1)
local car, loose = GH.car(91), GH.car(92)
local pt = car.parts
local r = rec(claim(OW, car).oid)
check(cmd(OW, "addMember", { expectedOid = r.oid, username = "sdrv", actionBits = AC.DRIVE }).ok
    and cmd(OW, "addMember", { expectedOid = r.oid, username = "strk", actionBits = AC.TRACK + AC.PASSENGER }).ok
    and O.grantBits(r, "strk") == AC.TRACK + AC.PASSENGER, "車主分享：sdrv 駕駛、strk 查看位置＋搭乘")
local opts = { mode = "target", x = 5, y = 6 }
local ok, why = API.startSummon(OW, car, opts)
check(ok == true and AD.calls == 1 and AD.opts == opts, "車主：交給 AutoDrive，opts 原樣傳過去")
check(API.startSummon(DR, car) == true and AD.calls == 2, "有 DRIVE 的成員：可以召喚")
ok, why = API.startSummon(TR, car)
check(ok == false and why == "IGUI_MVM_Protected" and AD.calls == 2, "只有 TRACK（和搭乘）的成員：拒絕、回綁車翻譯鍵，AutoDrive 沒被呼叫")
ok, why = API.startSummon(ST, car)
check(ok == false and why == "IGUI_MVM_Protected" and AD.calls == 2, "陌生人：拒絕")
ST.otherSource = true
ok, why = API.startSummon(ST, car)
ST.otherSource = nil
check(ok == false and why == "IGUI_MVM_Protected" and AD.calls == 2, "陌生人的角色沒有管理權限：不給管理員的提示")
check(API.startSummon(ST, loose) == true and AD.calls == 3, "沒綁定的車：照 AutoDrive")
ok, why = API.startSummon(nil, car)
check(ok == false and why == "UI_AD_BadArgs" and AD.calls == 4, "缺玩家：交給 AutoDrive 自己拒絕")
r.lock = "RENT"
ok, why = API.startSummon(OW, car)
check(ok == false and why == "IGUI_MVM_Reason_RENT_LOCKED" and AD.calls == 4, "租用到期鎖住：車主也拒絕，回 RENT_LOCKED 的翻譯鍵")
r.lock = nil
local AM = player("sadm", 1, 1, { admin = true })
ok, why = API.startSummon(AM, car)
check(ok == false and why == "IGUI_MVM_ProtectedAdmin" and AD.calls == 4, "沒開越權的管理員：拒絕，回提示開越權的翻譯鍵")
AM.num = 1
ok, why = API.startSummon(AM, car)
AM.num = nil
check(ok == false and why == "IGUI_MVM_Protected" and AD.calls == 4, "角色有管理權限、但不是主玩家：不當管理員，不給管理員的提示")
local state = O.state
O.state = function() return nil end -- 帳本還沒就緒（開機窗口）
ok, why = API.startSummon(OW, car)
O.state = state
check(ok == false and why == "IGUI_MVM_Reason_NOT_READY" and AD.calls == 4, "帳本還沒就緒：拒絕（不像裝置槽那樣放行），AutoDrive 沒被呼叫")
-- 拒絕可能回的翻譯鍵，16 種語言都要有
local missing = {}
for _, lang in ipairs({ "AR", "CH", "CN", "DE", "EN", "ES", "ES_CL", "ES_MX", "FR", "JP", "KO", "PL", "PT", "PTBR", "RU", "TR" }) do
    local f = assert(io.open(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json", "rb"))
    local text = f:read("*a")
    f:close()
    for _, key in ipairs({ "IGUI_MVM_Protected", "IGUI_MVM_ProtectedAdmin", "IGUI_MVM_Reason_RENT_LOCKED", "IGUI_MVM_Reason_QUARANTINED",
        "IGUI_MVM_Reason_FACTION_PAUSED", "IGUI_MVM_Reason_NOT_READY" }) do
        if not text:find('"' .. key .. '"', 1, true) then missing[#missing + 1] = lang .. ":" .. key end
    end
end
check(#missing == 0, "拒絕回的翻譯鍵 16 語都有（缺：" .. table.concat(missing, " ") .. "）")
local w1 = API.startSummon
G.install("again")
API.startSummon(OW, car)
check(API.startSummon == w1 and AD.calls == 5, "重跑 install：不重包（一次召喚只呼叫 AutoDrive 一次）")
local l0 = #logLines
API.startSummon = function() AD.calls = AD.calls + 100; return true end -- 後載的 MOD 換掉
G.install("recheck")
check(API.startSummon(ST, car) == false and AD.calls == 5 and GH.logged(l0, "ADAPTER_REWRAPPED", "startSummon"), "被換掉：重包並稽核，陌生人照樣被擋")

-- 停車保全：summonInfo 有值＝召喚中，不是停著的車
GH.tick()
check(GH.armed(car), "還沒有 summonInfo：照常布防")
API.summonInfo = function(v) return AD.sessions[v] end
GH.tick()
check(GH.armed(car), "有 summonInfo、這台沒在召喚：照常布防")
AD.sessions[car] = { by = "sown", phase = "driving", startedMs = nowMs }
GH.tick()
check(not GH.armed(car) and pt.Engine.dur == 5 and pt.DoorFrontLeft.dur == 4, "召喚中：解除，durability 寫回原值")
pt.DoorFrontLeft.cond = 55 -- 召喚途中撞到
GH.tick(P.RESTORE_MS)
check(pt.DoorFrontLeft.cond == 55 and not GH.armed(car), "召喚中撞到的車損：不補回")
AD.sessions[car] = nil
GH.tick()
GH.tick(P.RESTORE_MS)
check(GH.armed(car) and pt.DoorFrontLeft.cond == 55, "召喚結束：重新布防，以當下車況為基準（撞到的不補）")
pt.DoorFrontLeft.cond = 40
GH.tick(P.RESTORE_MS)
check(pt.DoorFrontLeft.cond == 55, "結束後停著被打：照常補回新基準")

-- summonInfo 出錯：保全不再追蹤這台車，拉高的 durability 要寫回（之後重新追蹤才不會把 BIG 記成原值）
API.summonInfo = function() error("boom") end
GH.tick()
check(P.R.tracked[91] == nil and pt.Engine.dur == 5 and pt.DoorFrontLeft.dur == 4, "檢查出錯：停止追蹤並寫回 durability")
API.summonInfo = function(v) return AD.sessions[v] end
P.discover(car)
GH.tick()
check(GH.armed(car), "重新追蹤：照常布防")
-- 布防中重記（touch）時零件讀值出錯：走過與沒走到的零件都要寫回原值
P.touch(car)
local getCond = pt.WindowFrontLeft.getCondition
pt.WindowFrontLeft.getCondition = function() error("boom") end
GH.tick()
pt.WindowFrontLeft.getCondition = getCond
check(P.R.tracked[91] == nil and pt.Engine.dur == 5 and pt.WindowFrontLeft.dur == 3 and pt.DoorFrontLeft.dur == 4,
    "重記中途出錯：停止追蹤，走過與沒走到的零件 durability 都寫回")
P.discover(car)
GH.tick()
check(GH.armed(car) and pt.DoorFrontLeft.dur == P.BIG, "重新追蹤：照常布防")

-- 召喚途中重驗 DRIVE（watchdog）：分享收回就以 AUTH 停掉召喚、通知召喚者
API.startSummon = function(p, v) AD.sessions[v] = { by = p:getUsername(), phase = "starting" }; return true end
API.stopSummon = function(v, code) AD.stop = code; AD.sessions[v] = nil; return true end
G.install("recheck")
AD.sessions, G.R.summons = {}, {}
local function dog() nowMs = nowMs + 1000; G.watchdog() end
check(API.startSummon(DR, car) == true and G.R.summons[DR] == car.id, "成員召喚：記下召喚者")
dog()
check(AD.stop == nil and AD.sessions[car] ~= nil, "還有 DRIVE：繼續召喚")
local e0 = GH.count(DR, "enforcement")
check(cmd(OW, "removeMember", { expectedOid = r.oid, username = "sdrv" }).ok, "車主收回分享")
l0 = #logLines
dog()
local enf = lastOf(DR, "enforcement")
check(AD.stop == "AUTH" and AD.sessions[car] == nil and G.R.summons[DR] == nil, "召喚途中失去 DRIVE：以 AUTH 停掉召喚")
check(GH.count(DR, "enforcement") == e0 + 1 and enf.action == "SUMMON" and enf.reason == "NOT_AUTHORIZED"
    and GH.logged(l0, "SUMMON_STOPPED", "sdrv"), "通知召喚者原因、寫稽核")
AD.stop = nil
check(API.startSummon(OW, car) == true, "車主召喚")
AD.sessions[car] = { by = "someone", phase = "driving" } -- 召喚結束後別人接著召喚同一台
dog()
check(AD.stop == nil and G.R.summons[OW] == nil, "召喚已換人：不替別人的召喚判權限，清掉舊紀錄")
-- SP 分割畫面第 2 位：S.players 只有第 0 位，重驗不能靠它
serverMode = false
local keepReceive = MVM.clientReceive
MVM.clientReceive = function() end
local P1 = player("sp1", 1, 1)
P1.num = 1
r.grants = { { user = "local:1", bits = AC.DRIVE } }
AD.stop, AD.sessions = nil, {}
check(API.startSummon(P1, car) == true and G.R.summons[P1] == car.id, "SP 第 2 位玩家（local:1，有 DRIVE）召喚")
r.grants = {}
dog()
check(AD.stop == "AUTH" and G.R.summons[P1] == nil, "SP 第 2 位玩家途中失去 DRIVE：照樣以 AUTH 停掉")
MVM.clientReceive = keepReceive
serverMode = true
-- stopSummon 沒停成：不通知、不寫稽核，下一秒再試
r.grants = { { user = "sdrv", bits = AC.DRIVE } }
AD.stop, AD.sessions = nil, {}
check(API.startSummon(DR, car) == true, "成員再召喚")
r.grants = {}
local stop = API.stopSummon
API.stopSummon = function() return false end
e0 = GH.count(DR, "enforcement")
dog()
check(G.R.summons[DR] == car.id and GH.count(DR, "enforcement") == e0, "stopSummon 沒停成：不通知、保留紀錄")
API.stopSummon = stop
dog()
check(AD.stop == "AUTH" and G.R.summons[DR] == nil and GH.count(DR, "enforcement") == e0 + 1, "下一秒再試：停掉並通知")
-- summonInfo 出錯：不卡住同一輪的其他召喚者，紀錄留著；恢復後撤權照樣停
local car2 = GH.car(93)
local r2 = rec(claim(OW, car2).oid)
r.grants = { { user = "sdrv", bits = AC.DRIVE } }
r2.grants = { { user = "strk", bits = AC.DRIVE } }
AD.stop, AD.sessions = nil, {}
check(API.startSummon(DR, car) == true and API.startSummon(TR, car2) == true, "兩位成員各召喚一台")
r.grants, r2.grants = {}, {}
local info = API.summonInfo
API.summonInfo = function(v) if v == car then error("boom") end return AD.sessions[v] end
local mlog, logged = MVM.log, {}
MVM.log = function(msg) logged[#logged + 1] = tostring(msg) end
local okDog = pcall(dog)
MVM.log = mlog
local failedLogs = table.concat(logged, "\n")
check(okDog and G.R.summons[DR] == car.id and AD.sessions[car] ~= nil and AD.sessions[car2] == nil and G.R.summons[TR] == nil
    and failedLogs:find("summon recheck failed vid=91", 1, true) ~= nil and failedLogs:find("summon recheck failed vid=93", 1, true) == nil,
    "一台的 summonInfo 出錯：巡查不中斷、另一位照樣停掉，出錯那筆留著並記 log")
API.summonInfo = info
AD.stop, e0 = nil, GH.count(DR, "enforcement")
dog()
check(AD.stop == "AUTH" and AD.sessions[car] == nil and G.R.summons[DR] == nil and GH.count(DR, "enforcement") == e0 + 1,
    "恢復後下一秒：照樣以 AUTH 停掉並通知")
-- stopSummon 出錯（紀錄已先清）：放回紀錄、下一秒再試
r.grants = { { user = "sdrv", bits = AC.DRIVE } }
AD.stop, AD.sessions = nil, {}
check(API.startSummon(DR, car) == true, "成員再召喚一次")
r.grants = {}
API.stopSummon = function() error("boom") end
MVM.log = function() end
okDog = pcall(dog) and pcall(dog)
MVM.log = mlog
check(okDog and G.R.summons[DR] == car.id and AD.sessions[car] ~= nil, "stopSummon 出錯：巡查不中斷，紀錄放回")
API.stopSummon, e0 = stop, GH.count(DR, "enforcement")
dog()
check(AD.stop == "AUTH" and G.R.summons[DR] == nil and GH.count(DR, "enforcement") == e0 + 1, "恢復後：停掉並通知")
-- 停止時 onEnd 當場替同一人開另一台：新的那台照樣受重驗
r.grants, r2.grants = { { user = "sdrv", bits = AC.DRIVE } }, { { user = "sdrv", bits = AC.DRIVE } }
AD.stop, AD.sessions = nil, {}
check(API.startSummon(DR, car) == true, "成員召喚第一台")
API.stopSummon = function(v, code)
    AD.stop, AD.sessions[v] = code, nil
    if v == car then API.startSummon(DR, car2) end
    return true
end
r.grants = {}
dog()
API.stopSummon = stop
check(AD.stop == "AUTH" and G.R.summons[DR] == car2.id and AD.sessions[car2] ~= nil, "停止回呼裡開的新召喚：紀錄不被舊的停止清掉")
r2.grants = {}
dog()
check(AD.sessions[car2] == nil and G.R.summons[DR] == nil, "新的那台失權：照樣停掉")
MinidoracatAutoDriveAPI = nil
end)();
(function()
out("情境 FM：Trucksmith 遠距搬運（包 Trucksmith.FarMove.resolve：別人的安全屋不給搬、綁定的車要容器的動作碼）")
boot()
local G, AC = MVM.Guards, MVM.ACTIONS
Trucksmith = nil
G.install("FM")
Trucksmith = { FarMove = {} }
G.install("FM")
check(Trucksmith.FarMove.resolve == nil and G.R.wrapped["FarMove.resolve"] == nil, "沒裝 Trucksmith、或沒有 FarMove.resolve：不出錯、不加函式")
-- 假 Trucksmith：resolve 照 a.vid／a.part 找車與容器，a.fail 時自己拒絕
local cars, calls = {}, 0
-- a.shape 模擬上游回傳形狀改變：boxOnly 只給容器、noBox 不給容器、foreign 容器不屬於車、notBox 的 box 不是物品容器、wrongV 的 v 指到另一台車
Trucksmith.FarMove.resolve = function(p, a)
    calls = calls + 1
    if a.fail then return nil, "too far" end
    local v = cars[a.vid]
    local pt = v.parts[a.part]
    local box = pt:getItemContainer()
    if a.shape == "boxOnly" then return { box = box } end
    if a.shape == "noBox" then return { v = v, part = pt } end
    if a.shape == "foreign" then return { v = v, part = pt, box = { _cls = "ItemContainer", getVehiclePart = function() return nil end, getSquare = box.getSquare } } end
    if a.shape == "notBox" then return { v = v, part = pt, box = { getVehiclePart = box.getVehiclePart, getSquare = box.getSquare } } end
    if a.shape == "wrongV" then return { v = cars[a.other], part = cars[a.other].parts[a.part], box = box } end
    return { v = v, part = pt, box = box, other = {} }
end
-- 安全屋：sq.house 是屋主，屋主以外的人不給搬（同 SafehouseAllowLoot=false 的 isSafehouseAllowLoot）
local allowCalls = 0
function SafeHouse.isSafehouseAllowLoot(sq, p)
    allowCalls = allowCalls + 1
    return sq == nil or sq.house == nil or sq.house == p:getUsername()
end
G.install("FM")
local OW, CG, PS, ST = player("fmown", 1, 1), player("fmcargo", 1, 1), player("fmpass", 1, 1), player("fmstr", 1, 1)
local function fmCar(id)
    local v = vehicle(id, 700 + id, 7700 + id, "Base.RKCAbrams", 1, 1, { "Engine", "Battery", "DoorFrontLeft", "TruckBed", "GloveBox" })
    v.sq = {}
    for _, pid in ipairs({ "TruckBed", "GloveBox" }) do
        local pt = v.parts[pid]
        -- metersZ：車的 getZ() 是公尺時 getSquare 查不到格子
        local box = { _cls = "ItemContainer", getSquare = function() if v.metersZ then return nil end return v.sq end, getVehiclePart = function() return pt end }
        v.parts[pid].getItemContainer = function() return box end
        v.parts[pid].getContainerSeatNumber = function() return -1 end
    end
    cars[id] = v
    return v
end
local car, loose = fmCar(81), fmCar(82)
local r = rec(claim(OW, car).oid)
check(cmd(OW, "addMember", { expectedOid = r.oid, username = "fmcargo", actionBits = AC.CARGO }).ok
    and cmd(OW, "addMember", { expectedOid = r.oid, username = "fmpass", actionBits = AC.PASSENGER }).ok, "車主分享：fmcargo 後車廂、fmpass 搭乘")
local resolve = Trucksmith.FarMove.resolve
local function far(p, v, pid) return resolve(p, { vid = v.id, part = pid }) end
local function denies(who)
    local n = 0
    for key, c in pairs(O.R.denyAgg) do if key:find(who .. "|", 1, true) == 1 then n = n + c end end
    return n
end
check(type(far(OW, car, "TruckBed")) == "table" and type(far(OW, car, "GloveBox")) == "table", "車主：兩個容器都搬得")
check(type(far(CG, car, "TruckBed")) == "table", "有後車廂權限的成員：搬得後車廂")
local got, why = far(CG, car, "GloveBox")
check(got == nil and type(why) == "string" and denies("fmcargo") == 1, "只有後車廂權限：置物箱（要搭乘）不給搬，記一筆拒絕")
check(type(far(PS, car, "GloveBox")) == "table", "有搭乘權限的成員：搬得置物箱")
got, why = far(PS, car, "TruckBed")
check(got == nil and denies("fmpass") == 1, "只有搭乘權限：後車廂不給搬")
local e0 = GH.count(ST, "enforcement")
got, why = far(ST, car, "TruckBed")
local enf = lastOf(ST, "enforcement")
check(got == nil and type(why) == "string" and GH.count(ST, "enforcement") == e0 + 1 and enf.action == "TrucksmithFar"
    and enf.reason == "NOT_AUTHORIZED" and enf.oid == r.oid and denies("fmstr") == 1, "陌生人搬綁定的車：拒絕、提示 NOT_AUTHORIZED、記一筆拒絕")
check(type(far(ST, loose, "TruckBed")) == "table" and GH.count(ST, "enforcement") == e0 + 1, "沒綁定的車：照 Trucksmith，不提示")
local function shaped(p, v, shape, other) return resolve(p, { vid = v.id, part = "TruckBed", shape = shape, other = other }) end
check(shaped(ST, car, "boxOnly") == nil and shaped(ST, car, "wrongV", loose.id) == nil and type(shaped(OW, car, "boxOnly")) == "table",
    "目標從實際被搬的容器反查：只給容器照樣擋陌生人、v 指到別台沒綁定的車也擋；車主只給容器照常")
got, why = shaped(OW, car, "noBox")
check(got == nil and why == "unknown container (vehicle manager)" and shaped(OW, car, "foreign") == nil and shaped(ST, loose, "noBox") == nil
    and select(2, shaped(OW, car, "notBox")) == "unknown container (vehicle manager)",
    "認不得的回傳（沒有容器、容器不屬於車、不是物品容器）：一律拒絕，連沒綁定的車與車主也拒")
local state = O.state
local e1 = GH.count(ST, "enforcement")
O.state = function() return nil end -- 帳本還沒就緒（開機窗口）
got = far(ST, car, "TruckBed")
loose.sq.house = "fmown"
local shWhileDown = far(ST, loose, "TruckBed")
loose.sq.house = nil
O.state = state
check(type(got) == "table" and GH.count(ST, "enforcement") == e1 and shWhileDown == nil, "帳本還沒就緒：權限照放行（同裝置槽）、不提示；安全屋照擋")
local AM = player("fmadm", 1, 1, { admin = true })
check(far(AM, car, "TruckBed") == nil, "沒開越權的管理員：不給搬")
check(cmd(AM, "setAdminOverride", { enabled = true }).ok and type(far(AM, car, "TruckBed")) == "table", "開了越權的管理員：放行")
cmd(AM, "setAdminOverride", { enabled = false })
r.lock = "RENT"
got = far(OW, car, "TruckBed")
check(got == nil and lastOf(OW, "enforcement").reason == "RENT_LOCKED", "租用到期鎖住：車主也不給搬")
r.lock = nil
-- 安全屋：車停在 fmown 的安全屋裡
loose.sq.house, car.sq.house = "fmown", "fmown"
got, why = far(ST, loose, "TruckBed")
check(got == nil and type(why) == "string" and GH.count(ST, "enforcement") == e1, "別人安全屋裡沒綁定的車：不給搬（Trucksmith 自己回失敗，本 MOD 不另提示）")
check(type(far(OW, loose, "TruckBed")) == "table", "自己安全屋裡的車：照常")
car.sq.house = "someoneelse"
got = far(OW, car, "TruckBed")
check(got == nil, "車主的綁定車停在別人的安全屋：同原版不給搬")
-- 容器查不到格子（車的 getZ() 是公尺）：改查車目前 x、y 的地面格
local cell, ground = getCell, {}
getCell = function() return { getGridSquare = function(_, x, y, z)
    ground.at = { x, y, z }
    return ground.sq
end } end
car.metersZ, ground.sq, car.x, car.y = true, car.sq, 2.25, 1.75 -- 和玩家 (1, 1) 不同格、x≠y
got = far(OW, car, "TruckBed")
local at = ground.at
ground.sq = nil
local noSq = far(OW, car, "TruckBed")
car.sq.house = nil
ground.sq = car.sq
local okSq = far(OW, car, "TruckBed")
car.metersZ, getCell, car.x, car.y = nil, cell, 1, 1
check(got == nil and at and at[1] == 2 and at[2] == 1 and at[3] == 0 and noSq == nil and type(okSq) == "table",
    "容器查不到格子：改查車目前 x、y 的地面格（在別人安全屋照擋、不在就照常），地面格也查不到就不給搬")
car.sq.house, loose.sq.house = nil, nil
local c0, a0 = calls, allowCalls
got, why = resolve(ST, { vid = car.id, part = "TruckBed", fail = true })
check(got == nil and why == "too far" and calls == c0 + 1 and allowCalls == a0, "Trucksmith 自己拒絕：原因原樣回傳，不再查安全屋與權限")
local w1 = Trucksmith.FarMove.resolve
G.install("again")
check(Trucksmith.FarMove.resolve == w1, "重跑 install：不重包")
local l0 = #logLines
Trucksmith.FarMove.resolve = function(p, a) return { v = cars[a.vid], part = cars[a.vid].parts[a.part], box = cars[a.vid].parts[a.part]:getItemContainer() } end
G.install("recheck")
got = Trucksmith.FarMove.resolve(ST, { vid = car.id, part = "TruckBed" })
check(got == nil and GH.logged(l0, "ADAPTER_REWRAPPED", "Trucksmith.FarMove.resolve"), "被換掉：重包並稽核，陌生人照樣被擋")
Trucksmith, SafeHouse.isSafehouseAllowLoot = nil, nil
end)();
(function()
out("情境 RV：Project RV Interior 的掛鉤（多人伺服器只掛 postEnter、單人只掛一個 preEnter、沒有 CARGO 就取消）")
boot()
local G, AC = MVM.Guards, MVM.ACTIONS
local OW, P1 = player("rvow", 1, 1), player("rvsp1", 1, 1)
P1.num = 1
local car, loose = GH.car(95), GH.car(96)
local r = rec(claim(OW, car).oid)
local hooks, got = {}, {}
local keepHooks, keepReceive = RVHooks, MVM.clientReceive
G.R.wrapped["RVHooks.preEnter"], G.R.wrapped["RVHooks.postEnter"] = nil, nil
local fake = { register = function(flag, fn) hooks[#hooks + 1] = { flag = flag, fn = fn }; return true end }
RVHooks = fake
G.install("recheck")
check(#hooks == 2 and hooks[1].flag == "postEnter" and hooks[2].flag == "preExit" and G.R.wrapped["RVHooks.preEnter"] == nil,
    "多人伺服器：只掛 postEnter 與 preExit（進入由指令防火牆判）")
hooks = {}
serverMode = false
RVHooks = nil
check(pcall(G.install, "recheck") and G.R.wrapped["RVHooks.preEnter"] == nil, "單人沒裝 RV Interior：install 不出錯、不記成已掛")
RVHooks = {}
check(pcall(G.install, "recheck") and G.R.wrapped["RVHooks.preEnter"] == nil, "單人、RVHooks 沒有 register：install 不出錯、不記成已掛")
RVHooks = fake
MVM.clientReceive = function(command, payload) got[#got + 1] = { command = command, payload = payload } end
G.install("recheck")
G.install("recheck")
check(#hooks == 1 and hooks[1].flag == "preEnter", "單人：只掛一個 preEnter")
local function enter(p, v) return hooks[1].fn({ player = p, vehicle = v, side = "SP" }) end
check(enter(P1, car) == false, "第 2 位玩家沒有分享：取消進入")
local e = got[#got]
check(e ~= nil and e.command == "enforcement" and e.payload.to == "local:1" and e.payload.action == "RVHooks.preEnter"
    and e.payload.reason == "NOT_AUTHORIZED" and e.payload.oid == r.oid, "取消時送 enforcement（NOT_AUTHORIZED）")
r.grants = { { user = "local:1", bits = AC.PASSENGER + AC.DRIVE } }
check(enter(P1, car) == false, "第 2 位只有搭乘與駕駛：取消")
r.grants = { { user = "local:1", bits = AC.CARGO } }
local n = #got
check(enter(P1, car) ~= false and #got == n, "第 2 位有 CARGO：不取消、不提示")
r.grants = {}
check(enter(P1, loose) ~= false and #got == n, "沒綁定的車：不取消")
MVM.clientReceive, RVHooks = keepReceive, keepHooks
serverMode = true
G.R.wrapped["RVHooks.preEnter"], G.R.wrapped["RVHooks.postEnter"] = nil, nil
end)();
(function()
out("情境 RVP：Project RV Interior 室內巡查（多人伺服器記下綁定車的房間，房間裡沒有 CARGO 的人請出去）")
boot()
serverOpts.AntiCheatSpeed = 3 -- 只記錄：室內巡查才請人出去
local G, AC = MVM.Guards, MVM.ACTIONS
local OW, MB, ST = player("rpow", 1, 1), player("rpmb", 1, 1), player("rpst", 1, 1)
local ADM, P2, NO, SH = player("rpadm", 1, 1, { admin = true }), player("rpp2", 1, 1), player("", 1, 1), player("rpsh", 1, 1)
P2.num, P2.onlineId = 1, SH.onlineId + 1 -- P2 是 SH 那條連線的分割畫面第 2 位
local car, loose, car2 = GH.car(97), GH.car(98), GH.car(99)
local r = rec(claim(OW, car).oid)
local hooks, sent = {}, {}
local keepHooks, keepSend = RVHooks, sendClientCommand
G.R.wrapped["RVHooks.preEnter"], G.R.wrapped["RVHooks.postEnter"] = nil, nil
RVHooks = { register = function(flag, fn) hooks[#hooks + 1] = { flag = flag, fn = fn }; return true end }
sendClientCommand = function(p, module, command) sent[#sent + 1] = { p = p, module = module, command = command } end
G.install("recheck")
G.install("recheck")
check(#hooks == 2 and hooks[1].flag == "postEnter" and hooks[2].flag == "preExit", "多人伺服器：postEnter、preExit 各掛一個，重複 install 不重掛")

-- 記房間
local ROOM = { x = 24360, y = 12060, z = 0 }
local function enter(v, room) return hooks[1].fn({ player = OW, vehicle = v, room = room, side = "server" }) end
local function claims(x, y) local c = O.roomClaims(x, y); return c and #c or 0 end
local rev = r.revision
check(enter(car, ROOM) == nil and r.roomX == 24360 and r.roomY == 12060 and r.revision == rev + 1 and claims(24361, 12061) == 1,
    "從綁定車進房間：記在紀錄上（revision +1）；回呼不回傳值")
enter(car, ROOM)
check(r.revision == rev + 1, "同一間房再進：不重寫")
enter(loose, { x = 24420, y = 12060, z = 0 })
check(claims(24420, 12060) == 0, "沒綁定的車：不記")
enter(car, { x = 24420.5, y = 12060, z = 0 })
enter(car, nil)
check(r.roomX == 24360 and r.revision == rev + 1, "房間座標不是整數、沒給房間：不記")
O.R.status = "RECOVERY_REQUIRED"
enter(car, { x = 24480, y = 12060, z = 0 })
O.R.status = "READY"
check(r.roomX == 24360 and r.revision == rev + 1, "帳本不可寫（RECOVERY_REQUIRED）：不記")

-- 巡查
local function dog() nowMs = nowMs + 1000; G.watchdog() end
local function exits(p)
    local n = 0
    for _, m in ipairs(sent) do if m.p == p and m.module == "RVServer" and m.command == "exitRV" then n = n + 1 end end
    return n
end
-- p 站到房間錨點的 dx,dy（冷卻清掉）跑一輪巡查：回有沒有對他送出離開指令。跑完站回主世界
local function evicted(p, dx, dy)
    G.R.rvAt[p] = nil
    p.x, p.y = ROOM.x + (dx or 1), ROOM.y + (dy or 1)
    local n = exits(p)
    dog()
    p.x, p.y = 1, 1
    return exits(p) == n + 1
end
local function denied(p, oid) return O.R.denyAgg[(O.principal(p) or "") .. "|ROOM|" .. oid .. "|DENY_ROOM"] or 0 end

r.grants = { { user = "rpmb", bits = AC.CARGO } }
check(not evicted(OW) and GH.count(OW, "enforcement") == 0, "車主在自己的房間：不請出、不提示")
check(not evicted(MB) and GH.count(MB, "enforcement") == 0, "有 CARGO 的成員：不請出")
cmd(ADM, "setAdminOverride", { enabled = true })
local l0 = #logLines
check(not evicted(ADM) and not GH.logged(l0, "ADMIN_BYPASS"), "越權中的管理員：不請出、不寫 ADMIN_BYPASS")
ST.x, ST.y = 1, 1
dog()
check(exits(ST) == 0, "人在主世界：不請出")
ST.vehicle = loose
check(not evicted(ST), "人在車上：不走室內巡查")
ST.vehicle = nil
r.recordState = "RELEASED"
check(not evicted(ST), "記了這間房的紀錄已解除綁定：不請出")
r.recordState = "ACTIVE"
ST.dead = true
check(not evicted(ST), "死亡中：不請出")
ST.dead = nil
ST.asleep = true
check(not evicted(ST), "睡著：等醒來再請")
ST.asleep = nil
for _, v in ipairs({ 2, 1, false }) do
    serverOpts.AntiCheatSpeed = v or nil
    check(not evicted(ST) and GH.count(ST, "enforcement") == 0 and denied(ST, r.oid) == 0
        and O.R.denyAgg["rpst|CARGO|" .. r.oid .. "|NOT_AUTHORIZED"] == nil,
        "AntiCheatSpeed=" .. tostring(v or "讀不到") .. "（踢出、封鎖、讀不到）：不請出、不提示、不記拒絕")
end

serverOpts.AntiCheatSpeed = 4
check(evicted(ST) and GH.count(ST, "enforcement") == 1 and denied(ST, r.oid) == 1, "沒有分享的人（AntiCheatSpeed=4）：請出（離開指令、提示、ROOM 稽核各一）")
serverOpts.AntiCheatSpeed = 3
local e = lastOf(ST, "enforcement")
check(e.action == "ROOM" and e.reason == "NOT_AUTHORIZED" and e.oid == r.oid and e.to == "rpst", "提示：ROOM、NOT_AUTHORIZED、這筆紀錄")
r.grants = { { user = "rpmb", bits = AC.PASSENGER + AC.DRIVE } }
check(evicted(MB), "分享被改成只有搭乘與駕駛：請出")
r.grants = {}
r.lock = "RENT"
check(evicted(OW) and lastOf(OW, "enforcement").reason == "RENT_LOCKED", "租用鎖定：連車主也請出（RENT_LOCKED）")
r.lock = nil
cmd(ADM, "setAdminOverride", { enabled = false })
check(evicted(ADM), "沒開越權的管理員：請出")
check(not evicted(P2) and denied(P2, r.oid) == 0 and GH.count(P2, "enforcement") == 0, "分割畫面第 2 位：不查")
check(not evicted(SH) and denied(SH, r.oid) == 0 and GH.count(SH, "enforcement") == 0 and O.R.denyAgg["rpsh|CARGO|" .. r.oid .. "|NOT_AUTHORIZED"] == nil,
    "分割畫面連線的第 1 位：也不查、不記拒絕（上游移動的不一定是被請的那位）")
P2.onlineId = -1
check(evicted(SH) and denied(SH, r.oid) == 1, "分割畫面的另一位離線後：第 1 位照常請出")
check(evicted(NO) and denied(NO, r.oid) == 1, "沒有身分的第 1 位玩家：請出")
r.removedAtMs = nowMs
check(evicted(ST), "車已移出世界（例如在拖車上）：照樣請出")
r.removedAtMs = nil

-- 冷卻：請出後 5 秒內不重查（不送指令、不提示、不寫稽核）
G.R.rvAt[ST] = nil
ST.x, ST.y = ROOM.x + 1, ROOM.y + 1
local n, en = exits(ST), GH.count(ST, "enforcement")
dog()
local cargo = O.R.denyAgg["rpst|CARGO|" .. r.oid .. "|NOT_AUTHORIZED"]
for _ = 1, 4 do dog() end
check(exits(ST) == n + 1 and GH.count(ST, "enforcement") == en + 1 and O.R.denyAgg["rpst|CARGO|" .. r.oid .. "|NOT_AUTHORIZED"] == cargo,
    "請出後 4 秒內還在房間：不重送、不重複提示、不多記拒絕")
dog()
check(exits(ST) == n + 2, "滿 5 秒還在房間：再請一次")
ST.x, ST.y = 1, 1

-- 範圍：錨點四周各 30 格（半開區間），不比樓層
check(evicted(ST, 29, 0) and not evicted(ST, 30, 0) and evicted(ST, -30, 0) and not evicted(ST, -31, 0), "x：-30～29 算這間房")
check(evicted(ST, 0, 29) and not evicted(ST, 0, 30) and evicted(ST, 0, -30) and not evicted(ST, 0, -31), "y：-30～29 算這間房")
ST.z = 1
check(evicted(ST), "不同樓層：照樣算")
ST.z = 0

-- 轉讓：房間跟著車到新紀錄，舊車主請出、新車主留下
l0 = #logLines
local t = cmd(OW, "transfer", { vehicleId = car.id, expectedOid = r.oid, expectedEpoch = r.epoch, recipient = "rpmb" })
local fresh = t.ok and rec(t.oid) or {}
check(fresh.roomX == 24360 and fresh.roomY == 12060 and claims(24361, 12061) == 1 and not GH.logged(l0, "ROOM_SHARED"),
    "轉讓：新紀錄帶著房間，舊紀錄不再算、不記成兩筆同房")
check(evicted(OW) and not evicted(MB), "轉讓後：舊車主請出、新車主留下")
O.rebuildIndex()
check(claims(24361, 12061) == 1 and O.roomClaims(24361, 12061)[1] == fresh, "重建索引（重啟）：房間還在")

-- 兩筆紀錄記到同一間房：記一筆稽核；對任一筆有權限就不請出
local r2 = rec(claim(ST, car2).oid)
l0 = #logLines
enter(car2, ROOM)
local shared = 0
for i = l0 + 1, #logLines do if logLines[i]:find("ROOM_SHARED", 1, true) and logLines[i]:find("\trpow\t", 1, true) and logLines[i]:find(r2.oid, 1, true) then shared = shared + 1 end end
check(shared >= 1 and claims(24361, 12061) == 2, "第二筆紀錄記到同一間房：寫 ROOM_SHARED（記下是誰進去的）")
l0 = #logLines
enter(car2, ROOM)
check(not GH.logged(l0, "ROOM_SHARED"), "同一筆再進：不重寫 ROOM_SHARED")
check(not evicted(MB) and not evicted(ST), "對其中一筆有權限的人（兩位車主）：都不請出")
check(evicted(OW), "對兩筆都沒有權限的人：請出")

-- 沒綁定的車進了有紀錄記著的房間：那些紀錄記的是舊的對應，放掉並記稽核，之後在那間房的人不請出；綁定車再有人進去就重記
l0 = #logLines
local rv1, rv2 = fresh.revision, r2.revision
enter(loose, ROOM)
local released = 0
for i = l0 + 1, #logLines do if logLines[i]:find("ROOM_RELEASED", 1, true) and logLines[i]:find("\trpow\t", 1, true) and (logLines[i]:find(fresh.oid, 1, true) or logLines[i]:find(r2.oid, 1, true)) then released = released + 1 end end
check(claims(24361, 12061) == 0 and fresh.roomX == nil and r2.roomY == nil and fresh.revision == rv1 + 1 and r2.revision == rv2 + 1 and released == 2
    and r.roomX == 24360, "沒綁定的車進了有紀錄記著的房間：兩筆都放掉（revision +1）、各寫一筆 ROOM_RELEASED（記下是誰進去的）；已終結的舊紀錄不動")
check(not evicted(OW), "放掉之後在那間房的人：不請出")
enter(car, ROOM)
enter(car2, ROOM)
check(claims(24361, 12061) == 2 and evicted(OW) and not evicted(MB), "綁定車再有人進房間：重記，照樣請出沒有權限的人")

-- 伺服器重啟（存檔 → 重新載入帳本）：房間寫在紀錄上，載回後照樣查得到、照樣請出
GOS.save()
local disk, gmdSaved = deepcopy(O.R.meta), deepcopy(gmd)
boot(disk, true, true); gmd = gmdSaved
serverOpts.AntiCheatSpeed = 3
OW, MB = player("rpow", 1, 1), player("rpmb", 1, 1)
check(O.ready() == true and O.R.loaded == "disk" and claims(24361, 12061) == 2, "伺服器重啟：記的房間從存檔載回")
check(evicted(OW) and not evicted(MB), "伺服器重啟後：沒有權限的人照樣請出，有權限的人留下")

-- 單人：不掛 postEnter、不巡查
G.R.wrapped["RVHooks.postEnter"] = nil
hooks = {}
serverMode = false
G.install("recheck")
check(#hooks == 1 and hooks[1].flag == "preEnter" and G.R.wrapped["RVHooks.postEnter"] == nil, "單人：不掛 postEnter")
n = #sent
OW.x, OW.y = ROOM.x + 1, ROOM.y + 1
G.R.rvAt = {}
dog()
check(#sent == n, "單人：不巡查")
serverMode = true
RVHooks, sendClientCommand = keepHooks, keepSend
G.R.wrapped["RVHooks.preEnter"], G.R.wrapped["RVHooks.postEnter"] = nil, nil
end)();

(function()
out("情境 AD：管理員刪車、管理頁即時座標與傳送權限（issue #17）")
boot()
local ADM, OW, ST = player("adm", 1, 1, { admin = true }), player("adow", 1, 1), player("adst", 1, 1)
cmd(ADM, "adminSetQuota", { usernames = { "adow" }, amount = 20 })
local function claimed(v) return rec(claim(OW, v).oid) end
local function del(p, oid, rid) return cmd(p, "adminDeleteVehicle", { expectedOid = oid }, rid) end
local function notes(key) local n = 0; for _, m in ipairs(outbox.adow) do if m.command == "notice" and m.payload.key == key then n = n + 1 end end; return n end
local car = vehicle(201, 2201, 9201, "Base.CarNormal", 1, 1)
local r = claimed(car)
check(del(OW, r.oid).reason == "NOT_ADMIN" and not car.removed and r.recordState == "ACTIVE", "一般玩家送刪車：NOT_ADMIN，車與紀錄不動")
car.seats[0] = ST; ST.vehicle = car
check(del(ADM, r.oid).reason == "VEHICLE_OCCUPIED" and not car.removed and r.recordState == "ACTIVE", "車上有人：VEHICLE_OCCUPIED，車還在、紀錄不動")
car.seats[0] = nil; ST.vehicle = nil
O.noteRoom(car, { x = 24360, y = 12060, z = 0 }, OW)
ST.x, ST.y = 24361, 12061
local dr = del(ADM, r.oid)
check(r.roomX == 24360 and dr.reason == "ROOM_OCCUPIED" and dr.occupant == ST:getUsername() and not car.removed,
    "有人站在這台車的車內房間（RV Interior）：ROOM_OCCUPIED，ack 帶他的帳號")
ST.x, ST.y = 1, 1
check(cmd(ADM, "adminDeleteVehicle", { expectedOid = r.oid, vehicleId = 201 }).reason == "BAD_ARGS" and not car.removed,
    "夾帶車輛 id：BAD_ARGS（指令只收紀錄編號）")
-- 同 sqlId、不同 keyId 的別台車：不是這筆紀錄的車
local car2 = vehicle(202, 2202, 9202, "Base.CarNormal", 1, 1)
local r2 = claimed(car2)
car2.keyId = 7777
check(del(ADM, r2.oid).reason == "NOT_LOADED" and not car2.removed and r2.recordState == "ACTIVE", "同 sqlId、keyId 不同的車：NOT_LOADED，那台車沒被刪")
-- 被移出世界的紀錄（例：裝上拖車）：沒有車可刪
local car3 = vehicle(203, 2203, 9203, "Base.CarNormal", 1, 1)
local r3 = claimed(car3)
car3:permanentlyRemove()
check(r3.removedAtMs ~= nil and del(ADM, r3.oid).reason == "NOT_LOADED" and r3.recordState == "ACTIVE", "已移出世界的紀錄：NOT_LOADED")
-- 載著受保護車的拖車
local trailer = vehicle(204, 2204, 9204, "Base.CarNormal", 1, 1)
local rt = claimed(trailer)
r3.carrierSqlId = rt.sqlIdHint
check(del(ADM, rt.oid).reason == "CARRIER_NOT_EMPTY" and not trailer.removed and rt.recordState == "ACTIVE", "載著受保護車的拖車：CARRIER_NOT_EMPTY")
r3.carrierSqlId = nil
-- 拖車 MOD 自己記的載貨（沒經防火牆、或沒綁定的車）：Autotsar 兩型吊車（裝車放零件物品＋scriptName；卸車拿掉物品，第一型留著 scriptName）、MSW 多槽
local tow = vehicle(208, 2208, 9208, "Base.CarNormal", 1, 1, { "Engine", "ATAVehicleWrecker" })
local rTow = claimed(tow)
tow.parts.ATAVehicleWrecker.md.scriptName = "Base.CarNormal"
tow.parts.ATAVehicleWrecker.item = instanceItem("ATA.ATAVehicleWrecker")
check(del(ADM, rTow.oid).reason == "CARRIER_NOT_EMPTY" and not tow.removed, "Autotsar 第一型吊車載著車：CARRIER_NOT_EMPTY")
tow.parts.ATAVehicleWrecker.item = nil
check(del(ADM, rTow.oid).ok and tow.removed, "Autotsar 第一型卸空（物品拿掉、scriptName 留著）：可以刪")
local tow2 = vehicle(212, 2212, 9212, "Base.CarNormal", 1, 1, { "Engine", "ATA2VehicleWrecker" })
local rTow2 = claimed(tow2)
tow2.parts.ATA2VehicleWrecker.md.scriptName = "Base.CarNormal"
tow2.parts.ATA2VehicleWrecker.item = instanceItem("ATA.ATA2VehicleWrecker")
check(del(ADM, rTow2.oid).reason == "CARRIER_NOT_EMPTY" and not tow2.removed, "Autotsar 第二型吊車載著車：CARRIER_NOT_EMPTY")
tow2.parts.ATA2VehicleWrecker.item = nil
check(del(ADM, rTow2.oid).reason == "CARRIER_NOT_EMPTY" and not tow2.removed, "Autotsar 第二型物品不見了、還記著車型（卸車只看車型）：CARRIER_NOT_EMPTY")
tow2.parts.ATA2VehicleWrecker.md.scriptName = nil
check(del(ADM, rTow2.oid).ok and tow2.removed, "Autotsar 第二型卸空（車型清掉）：可以刪")
local msw = vehicle(209, 2209, 9209, "Base.CarNormal", 1, 1, { "Engine", "ATAMultiSlotWrecker" })
local rMsw = claimed(msw)
msw.parts.ATAMultiSlotWrecker.md.msw = { slots = { [2] = { storageId = "s" } } }
check(del(ADM, rMsw.oid).reason == "CARRIER_NOT_EMPTY" and not msw.removed, "MSW 多槽拖車有一槽載著車：CARRIER_NOT_EMPTY")
msw.parts.ATAMultiSlotWrecker.md.msw.slots[2] = nil
check(del(ADM, rMsw.oid).ok and msw.removed, "MSW 槽都空了：可以刪")
-- RV Interior 自己記的房內玩家（綁定前就進房、已准許還沒傳到、在房裡下線）：本 MOD 沒記房間也擋
local rv = vehicle(210, 2210, 9210, "Base.CarNormal", 1, 1)
local rRv = claimed(rv)
rv:getModData().projectRV_uniqueId = "555"
local rvmd = ModData.getOrCreate("modPROJECTRVInterior")
rvmd.Players = { p1 = { ActualRoom = { x = 1, y = 1, z = 0 }, VehicleId = "555" }, p2 = { VehicleId = "556", ActualRoom = { x = 2, y = 2, z = 0 } } }
check(rRv.roomX == nil and del(ADM, rRv.oid).reason == "ROOM_UNCONFIRMED" and not rv.removed, "RV Interior 記著有人在這台車的房間、不是本 MOD 看著進去的：ROOM_UNCONFIRMED")
rvmd.Players.p1.ActualRoom = nil
check(del(ADM, rRv.oid).ok and rv.removed, "那人離房（ActualRoom 清掉）、別台車的房客不算：可以刪")
-- 車身編號沒帶回（拖車裝卸）：RV 記的房間對上紀錄記的房間也擋，房客不在線也一樣
local rv2 = vehicle(213, 2213, 9213, "Base.CarNormal", 1, 1)
local rRv2 = claimed(rv2)
O.noteRoom(rv2, { x = 24600, y = 12060, z = 0 }, OW)
rvmd.Players = { p3 = { ActualRoom = { x = 24600, y = 12060, z = 0 }, VehicleId = "old" } }
check(rRv2.roomX == 24600 and del(ADM, rRv2.oid).reason == "ROOM_UNCONFIRMED" and not rv2.removed,
    "車身沒有 RV 編號、RV 記的房間是這筆紀錄的房間（房客離線、沒蓋章）：ROOM_UNCONFIRMED")
rvmd.Players.p3.ActualRoom = { x = 24720, y = 12060, z = 0 }
check(del(ADM, rRv2.oid).ok and rv2.removed, "RV 記的是別的房間：可以刪")
ModData.remove("modPROJECTRVInterior")
-- 刪不掉（別的 MOD 包住不放行、或原函式中途出錯）：撤回移出標記，紀錄照舊保護這台車，可以重試
local carF = vehicle(211, 2211, 9211, "Base.CarNormal", 1, 1)
local rF = claimed(carF)
local usedF, lF, rmF = O.quotaUsed("adow"), #logLines, carF.permanentlyRemove
carF.permanentlyRemove = function(self) O.onPermanentlyRemove(self); error("refused") end
check(del(ADM, rF.oid).reason == "INVALID_STATE" and not carF.removed and rF.recordState == "ACTIVE" and rF.removedAtMs == nil
    and O.findLoaded(rF) == carF and O.lookup(carF) == "AUTHORIZED" and O.quotaUsed("adow") == usedF and GH.logged(lF, "REMOVE_UNDONE", rF.oid),
    "刪不掉：INVALID_STATE、撤回移出標記，車仍受保護、名額不變")
carF.permanentlyRemove = rmF
check(del(ADM, rF.oid).ok and carF.removed and rF.recordState == "DESTROYED", "撤回之後重試可以刪")
-- 別的 MOD 包住、原函式刪掉之後才出錯：車已經不在，照刪除結束紀錄
local carW = vehicle(214, 2214, 9214, "Base.CarNormal", 1, 1)
local rW = claimed(carW)
local usedW, rmW = O.quotaUsed("adow"), carW.permanentlyRemove
carW.permanentlyRemove = function(self) rmW(self); error("after") end
check(del(ADM, rW.oid).ok and carW.removed and rW.recordState == "DESTROYED" and O.quotaUsed("adow") == usedW - 1,
    "刪掉之後包裝才出錯：車不在了，紀錄照刪除結束、名額釋出")
-- 刪除成功
local w = deepcopy(rawget(car.parts.Engine.md, "MinidoracatVehicleManager"))
car.x, car.y, car.z = 321, 654, 0
local used0, n0, l0 = O.quotaUsed("adow"), notes("IGUI_MVM_Notice_AdminDeleted"), #logLines
local ok1 = del(ADM, r.oid, "req-del-1")
check(ok1.ok and car.removed and r.recordState == "DESTROYED" and r.endReason == "ADMIN_DELETE" and O.quotaUsed("adow") == used0 - 1,
    "刪除：車移出世界、紀錄 DESTROYED／ADMIN_DELETE、名額立刻釋出")
check(notes("IGUI_MVM_Notice_AdminDeleted") == n0 + 1 and lastOf(OW, "notice").oid == r.oid and lastOf(OW, "notice").who == nil
    and GH.logged(l0, "STATE", "ADMIN_DELETE", r.oid) and GH.logged(l0, "ADMIN_BYPASS", "DELETE", r.oid, "321,654,0"),
    "刪除：通知車主（不寫管理員帳號）、稽核 STATE ADMIN_DELETE 與帶位置的 ADMIN_BYPASS DELETE")
check(del(ADM, r.oid, "req-del-1").duplicate == true and notes("IGUI_MVM_Notice_AdminDeleted") == n0 + 1, "同 requestId 重送：回快取的 ACK，不再刪、不再通知")
check(del(ADM, r.oid).reason == "INVALID_STATE", "已結束的紀錄：INVALID_STATE")
-- 帶同一份見證的車回到世界（拖車 MOD 卸車）：不被接回
local back = vehicle(205, 2299, 9201, "Base.CarNormal", 1, 1)
rawset(back.parts.Engine.md, "MinidoracatVehicleManager", w)
local verdict = O.lookup(back)
check(verdict ~= "AUTHORIZED" and r.recordState == "DESTROYED" and O.quotaUsed("adow") == used0 - 1, "刪除後帶同一份見證的車出現：不被接回、名額不回來")
-- 同一台車有兩筆紀錄：房間記在另一筆也擋；之後一起結束
local carD = vehicle(206, 2206, 9206, "Base.CarNormal", 1, 1)
local rD1 = claimed(carD)
local rD2 = O.createRecord("adst", carD, O.hostPart(carD, nil))
table.insert(O.R.bySqlId[carD.sqlId], rD1)
rD2.roomX, rD2.roomY = 24480, 12060
O.R.rooms[rD2.oid] = rD2
ST.x, ST.y = 24481, 12061
check(del(ADM, rD1.oid).reason == "ROOM_OCCUPIED" and not carD.removed, "重複紀錄：房間記在另一筆、裡面有人也擋")
ST.x, ST.y = 1, 1
check(del(ADM, rD1.oid).ok and rD1.recordState == "DESTROYED" and rD2.recordState == "DESTROYED" and rD2.endReason == "ADMIN_DELETE",
    "同一台車的重複紀錄：一起結束")
-- 同車主的兩筆紀錄：全部結束後才重算名額，每位車主一次、通知一次
local carE = vehicle(215, 2215, 9215, "Base.CarNormal", 1, 1)
local rE1 = claimed(carE)
local rE2 = O.createRecord("adow", carE, O.hostPart(carE, nil))
table.insert(O.R.bySqlId[carE.sqlId], rE1)
local evals, keepEval, nE = {}, MVM.RentLock.evaluate, notes("IGUI_MVM_Notice_AdminDeleted")
MVM.RentLock.evaluate = function(owner, ...) evals[#evals + 1] = owner .. ":" .. rE1.recordState .. "/" .. rE2.recordState; return keepEval(owner, ...) end
local okE = del(ADM, rE1.oid).ok
MVM.RentLock.evaluate = keepEval
check(okE and #evals == 1 and evals[1] == "adow:DESTROYED/DESTROYED" and notes("IGUI_MVM_Notice_AdminDeleted") == nE + 1,
    "同車主的重複紀錄：兩筆都結束後才重算名額一次、只通知一次")
-- 同 sqlId、keyId 不同的別台車的紀錄：不跟著結束、那位車主不收通知
local carI = vehicle(216, 2216, 9216, "Base.CarNormal", 1, 1)
local rI = claimed(carI)
local rIso = O.createRecord("adst", carI, O.hostPart(carI, nil))
table.insert(O.R.bySqlId[carI.sqlId], rI)
rIso.keyIdHint = 4242
local stIso = rIso.recordState
local function stNotes() local n = 0; for _, m in ipairs(outbox.adst or {}) do if m.command == "notice" and m.payload.key == "IGUI_MVM_Notice_AdminDeleted" then n = n + 1 end end; return n end
local nIso = stNotes()
check(del(ADM, rI.oid).ok and rI.recordState == "DESTROYED" and rIso.recordState == stIso and O.AUTHORIZABLE[stIso] and stNotes() == nIso,
    "同 sqlId、keyId 不同的紀錄：不跟著結束，那位車主不收刪除通知")
-- 管理頁：已載入的車給現在的位置，不寫帳本
local carS = vehicle(207, 2207, 9207, "Base.CarNormal", 1, 1)
local rS = claimed(carS)
carS.x, carS.y, carS.z, car2.x = 50, 60, 1, 99
-- 已解除、車還在場的歷史列：不給即時座標
local carH = vehicle(217, 2217, 9217, "Base.CarNormal", 1, 1)
local rH = claimed(carH)
O.setState(rH, "RELEASED", "UNCLAIM", { actor = "adow" })
carH.x = 88
nowMs = nowMs + 600000 -- 帳本上次記位置是 10 分鐘前
local revS, lastS, lastZ = rS.revision, rS.lastKnownX, rS.lastKnownZ
S.adminSnapshot(ADM)
local rows = {}
for _, m in ipairs(outbox.adm) do if m.command == "adminSnapshot" then for _, row in ipairs(m.payload.rows or {}) do rows[row.oid] = row end end end
check(rows[rS.oid].lastKnownX == 50 and rows[rS.oid].lastKnownY == 60 and rows[rS.oid].lastKnownZ == 1 and rows[rS.oid].lastKnownAtMs == nowMs
    and rS.lastKnownX == lastS and rS.lastKnownZ == lastZ and rS.revision == revS,
    "管理頁：已載入的車給這次掃描的位置（含樓層）與時間；帳本不變")
check(rows[r2.oid].lastKnownX ~= 99 and rows[r3.oid].lastKnownX == r3.lastKnownX and rows[r3.oid].lastKnownZ == r3.lastKnownZ
    and rows[r3.oid].lastKnownAtMs == r3.lastKnownAtMs and rows[r.oid].endReason == "ADMIN_DELETE",
    "管理頁：keyId 不符的車不採用、移出世界的照舊用帳本的位置與時間；刪除的列帶 endReason")
check(rows[rH.oid] ~= nil and rows[rH.oid].lastKnownX ~= 88, "管理頁：已解除、車還在場的列不給即時座標")
-- 車隊視窗：狀態字、傳送權限
local F = MVM.FleetUI
check(F.stateText({ state = "DESTROYED", endReason = "ADMIN_DELETE" }, nowMs) == "IGUI_MVM_State_DESTROYED_ADMIN_DELETE"
    and F.stateText({ state = "DESTROYED" }, nowMs) == "IGUI_MVM_State_DESTROYED", "狀態：管理員刪除另有說法，燒毀照舊")
local savedIsClient, savedTp = isClient, Capability.TeleportToCoordinates
isClient = function() return true end
Capability.TeleportToCoordinates = "TeleportToCoordinates"
local caps = {}
function ADM:getRole() return { hasCapability = function(_, cap) return caps[cap] == true end } end
caps.ManipulateVehicle = true
local no = MVM.clientCanTeleport(ADM)
caps.TeleportToCoordinates = true
check(no == false and MVM.clientCanTeleport(ADM) == true, "傳送權限看 TeleportToCoordinates，不看 ManipulateVehicle")
isClient, Capability.TeleportToCoordinates = savedIsClient, savedTp
local missing = {}
for _, lang in ipairs({ "CH", "CN", "EN", "JP" }) do
    local fh = io.open(MEDIA .. "/shared/Translate/" .. lang .. "/IG_UI.json")
    local json = fh and fh:read("*a") or ""
    if fh then fh:close() end
    for _, k in ipairs({ "IGUI_MVM_Btn_AdminDelete", "IGUI_MVM_ConfirmAdminDelete", "IGUI_MVM_Notice_AdminDeleted",
        "IGUI_MVM_State_DESTROYED_ADMIN_DELETE", "IGUI_MVM_Teleport_NoPerm_Tip", "IGUI_MVM_Reason_CARRIER_NOT_EMPTY",
        "IGUI_MVM_Notice_AdminReleased" }) do
        if not json:find('"' .. k .. '"', 1, true) then missing[#missing + 1] = lang .. ":" .. k end
    end
end
check(#missing == 0, "刪車與傳送提示四語都有譯文" .. (#missing > 0 and (" 缺 " .. table.concat(missing, " ")) or ""))
end)();
(function()
out("情境 RVS：Project RV Interior 房客帳（刪車分辨房裡的人與上游留下的舊紀錄）")
boot()
local G = MVM.Guards
local ADM, OW = player("rsadm", 1, 1, { admin = true }), player("rsow", 1, 1)
local B, C, D, E, F, H, K, NO = player("rsb", 1, 1), player("rsc", 1, 1), player("rsd", 1, 1), player("rse", 1, 1),
    player("rsf", 1, 1), player("rsh", 1, 1), player("rsk", 1, 1), player("", 1, 1)
cmd(ADM, "adminSetQuota", { usernames = { "rsow" }, amount = 20 })
local hooks, keepHooks = {}, RVHooks
G.R.wrapped["RVHooks.preEnter"], G.R.wrapped["RVHooks.postEnter"] = nil, nil
RVHooks = { register = function(flag, fn) hooks[#hooks + 1] = { flag = flag, fn = fn }; return true end }
G.install("recheck")
check(#hooks == 2 and hooks[1].flag == "postEnter" and hooks[2].flag == "preExit", "伺服器只掛 postEnter 與 preExit（preEnter 之後還可能被別的回呼取消）")
local rvmd = ModData.getOrCreate("modPROJECTRVInterior")
rvmd.Players = {}
local st = O.state()
local function del(oid) return cmd(ADM, "adminDeleteVehicle", { expectedOid = oid }) end
local function dog() nowMs = nowMs + 1000; G.watchdog() end
local function car(i)
    local v = vehicle(300 + i, 2300 + i, 9300 + i, "Base.CarNormal", 1, 1)
    v:getModData().projectRV_uniqueId = "rv" .. i
    return v, rec(claim(OW, v).oid), { x = 24000 + 60 * i, y = 12060, z = 0 }
end
-- 上游進房（RVServerMP_V3.lua:93-147）：preEnter → 寫 Players[key]（每次新表、ActualRoom 就是 ctx.room）→ 傳送 → postEnter
local function rvEnter(p, v, room)
    p.md.projectRV_playerId = p.md.projectRV_playerId or ("k" .. p.name)
    rvmd.Players[p.md.projectRV_playerId] = { ActualRoom = room, VehicleId = v:getModData().projectRV_uniqueId, Seat = -1 }
    return hooks[1].fn({ player = p, vehicle = v, room = room, side = "server" })
end
local function entry(p) return rvmd.Players[p.md.projectRV_playerId] end
local function offline(p) for i, q in ipairs(online) do if q == p then table.remove(online, i); return end end end
local function inside(p, room) p.x, p.y = room.x + 1, room.y + 1 end

-- 換 key（客戶端整表覆寫 modData 抹掉 projectRV_playerId，離房走 recover 換新 key）：舊項目留著房間，要靠本 MOD 記離開
local function rvKeyLost()
    local c14, r14, room14 = car(14)
    local S = player("rss", 1, 1)
    rvEnter(S, c14, room14)
    inside(S, room14)
    O.seeStay(S)
    local old = entry(S)
    S.md.projectRV_playerId = "krss2"
    S.x, S.y = 1, 1
    rvEnter(S, c14, room14)
    check(old.mvmLeft == true and st.rvStays.rss.key == "krss2", "換過 key 離房、巡查還沒看到就再進房：進房前先結上一次的帳，舊項目記離開")
    inside(S, room14)
    O.seeStay(S)
    S.x, S.y = 1, 1
    O.seeStay(S)
    check(del(r14.oid).ok and c14.removed, "換 key 前後兩筆都記了離開：刪得掉")
    local c15, r15, room15 = car(15)
    local U = player("rsu", 1, 1)
    rvEnter(U, c15, room15)
    inside(U, room15)
    local old15 = entry(U)
    U.md.projectRV_playerId = "krsu2"
    rvmd.Players.krsu2 = { ActualRoom = room15, VehicleId = "rv15", Seat = -1 } -- recover 換新 key（:362-364）
    check(hooks[2].fn({ player = U, room = room15, side = "server" }) == nil and st.rvStays.rsu.at == nil,
        "離房（preExit，人還在房裡）：先看一次，巡查還沒輪到也算到過房內；回呼不回傳值")
    rvmd.Players.krsu2.ActualRoom = nil
    U.x, U.y = 1, 1
    O.seeStay(U)
    check(old15.mvmLeft == true and del(r15.oid).ok and c15.removed, "一個巡查週期內進出、又換了 key：舊項目記離開，刪得掉")
end
rvKeyLost()

-- 進房、在路上、到房間、在房裡下線、之後在房外上線（被傳送救出）、又被傳回房裡
local c1, r1, room1 = car(1)
local leak = false
check(rvEnter(B, c1, room1) == nil and st.rvStays.rsb ~= nil and st.rvStays.rsb.sql == c1:getSqlId() and st.rvStays.rsb.at == nowMs
    and st.rvStays.rsb.key == "krsb" and entry(B).mvmTok ~= nil and entry(B).mvmTok == st.rvStays.rsb.tok and r1.roomX == room1.x,
    "進房：postEnter 記房客帳與房間，上游這次的項目蓋上同一個代號（回呼不回傳值）")
for _, v in pairs(entry(B)) do if type(v) == "string" and v:find("rsb", 1, true) then leak = true end end
check(not leak, "上游項目（客戶端讀得到）不放帳號")
local d = del(r1.oid)
check(d.reason == "ROOM_OCCUPIED" and d.occupant == "rsb" and not c1.removed, "已准許、還沒傳到房間：ROOM_OCCUPIED，ack 帶房客帳號")
inside(B, room1)
dog()
d = del(r1.oid)
check(st.rvStays.rsb.at == nil and d.reason == "ROOM_OCCUPIED" and d.occupant == "rsb", "傳到房間：巡查清掉准許時間；人站在房裡也回帳號")
offline(B)
d = del(r1.oid)
check(d.reason == "ROOM_OCCUPIED" and d.occupant == "rsb" and not c1.removed, "在房裡下線：ROOM_OCCUPIED")
online[#online + 1] = B
B.x, B.y, B.noSquare = 1, 1, true
dog()
check(st.rvStays.rsb ~= nil and entry(B).mvmLeft == nil, "剛上線、所在格子還沒載入：位置不算看到，房客帳不動")
B.noSquare = nil
dog()
check(st.rvStays.rsb == nil and entry(B).mvmLeft == true, "在房外上線（被傳送救出）：巡查清掉房客帳，在上游這次的項目記已離開")
inside(B, room1)
d = del(r1.oid)
check(d.reason == "ROOM_OCCUPIED" and d.occupant == "rsb" and st.rvStays.rsb ~= nil, "被傳回房裡（不經上游進房）：刪車前當場補記，回帳號")
check(entry(B).mvmLeft == nil and st.rvStays.rsb.tok == nil, "補記：他自己的上游項目在這個房間，那次記的離開作廢；代號不接（key 客戶端改得到）")
offline(B)
check(del(r1.oid).reason == "ROOM_OCCUPIED" and not c1.removed, "補記後沒等巡查就在房裡下線：照擋")
local keepStay = st.rvStays.rsb
O.mapSet("rvStays", "rsb", nil)
check(del(r1.oid).reason == "ROOM_UNCONFIRMED" and not c1.removed, "補記後帳不見了（分片沒寫成）：之前記的離開已作廢，ROOM_UNCONFIRMED")
O.mapSet("rvStays", "rsb", keepStay)
online[#online + 1] = B
B.x, B.y = 1, 1
check(del(r1.oid).reason == "ROOM_UNCONFIRMED" and st.rvStays.rsb == nil and entry(B).mvmLeft == nil and not c1.removed,
    "被傳回房裡又離開：補記的帳清掉、不替上游項目記離開，ROOM_UNCONFIRMED（走退路）")

-- 刪車前就刷新：在房外上線、巡查還沒跑也放行記了離開的舊紀錄；刪除失敗不記 ROOM_STALE
local c12, r12, room12 = car(12)
local Q = player("rsq", 1, 1)
rvEnter(Q, c12, room12)
inside(Q, room12)
dog()
offline(Q)
online[#online + 1] = Q
Q.x, Q.y = 1, 1
local l0 = #logLines
local keepRemove = c12.permanentlyRemove
c12.permanentlyRemove = function() error("e2e remove failed") end
check(del(r12.oid).reason == "INVALID_STATE" and not c12.removed and st.rvStays.rsq == nil and entry(Q).mvmLeft == true
    and not GH.logged(l0, "ROOM_STALE"), "在房外上線、巡查還沒跑：刪車前就刷新房客帳、記離開；刪除失敗不記 ROOM_STALE")
c12.permanentlyRemove = keepRemove
check(del(r12.oid).ok and c12.removed and GH.logged(l0, "ROOM_STALE", r12.oid, "krsq"), "記了離開的上游舊紀錄放行，刪成後記 ROOM_STALE")

-- 在房裡死亡（換新角色）：房客帳清掉、不補記，舊紀錄放行
local c2, r2, room2 = car(2)
rvEnter(C, c2, room2)
inside(C, room2)
O.seeStay(C)
C.dead = true
O.seeStay(C)
check(st.rvStays.rsc == nil and entry(C).mvmLeft == true, "死在房裡（角色移出格子）：房客帳清掉、站在房間範圍裡也不補記，上游項目記已離開")
check(del(r2.oid).ok and c2.removed, "死在房裡、還在線上（死亡畫面）：死者的座標不擋，可以刪")
offline(C)

-- 沒有離開的紀錄就照擋：上游換成沒蓋章的新表、房客帳不見了（分片沒寫成）
local c3, r3, room3 = car(3)
rvEnter(D, c3, room3)
inside(D, room3)
O.seeStay(D)
D.x, D.y = 1, 1
O.seeStay(D)
check(st.rvStays.rsd == nil and entry(D).mvmLeft == true, "傳到之後走出房間：房客帳清掉、上游項目記已離開")
rvmd.Players.krsd = { ActualRoom = room3, VehicleId = "rv3", Seat = -1 }
check(del(r3.oid).reason == "ROOM_UNCONFIRMED" and not c3.removed, "上游項目是沒蓋章的新表（同 key 再進、本 MOD 的回呼沒跑）：ROOM_UNCONFIRMED")
rvEnter(D, c3, room3)
inside(D, room3)
O.seeStay(D)
offline(D)
O.mapSet("rvStays", "rsd", nil)
check(del(r3.oid).reason == "ROOM_UNCONFIRMED" and not c3.removed, "蓋了章、房客帳卻不見了：沒有離開的紀錄，ROOM_UNCONFIRMED")
online[#online + 1] = D
D.x, D.y = 1, 1
check(del(r3.oid).reason == "ROOM_UNCONFIRMED" and entry(D).mvmLeft == nil, "帳不見了之後看到他在房外：沒有那次進房的帳，不記離開、照擋")

-- 不蓋章或不記：key 不是字串或太長、沒有身分、帳本 RECOVERY
local c4, _, room4 = car(4)
E.md.projectRV_playerId = 12345
rvEnter(E, c4, room4)
local long = string.rep("x", 17)
F.md.projectRV_playerId = long
rvEnter(F, c4, room4)
check(st.rvStays.rse ~= nil and st.rvStays.rse.tok == nil and rvmd.Players[12345].mvmTok == nil and rvmd.Players[long].mvmTok == nil,
    "key 不是字串或超過 16 字：記房客帳、不蓋章")
rvEnter(NO, c4, room4)
local stays = 0
for _ in pairs(st.rvStays) do stays = stays + 1 end
O.R.status = "RECOVERY_REQUIRED"
rvEnter(H, c4, room4)
O.R.status = "READY"
check(st.rvStays.rsh == nil and stays == 2, "沒有身分、帳本 RECOVERY：不記房客帳")
for _, p in ipairs({ E, F }) do p.x, p.y = 1, 1 end
nowMs = nowMs + 3600000
O.seeStay(E)
check(st.rvStays.rse ~= nil, "准許後一直沒看到人到房內、這次沒蓋章（key 不合規）：不看經過多久，房客帳留著")
E.md.projectRV_playerId, F.md.projectRV_playerId = nil, nil
rvmd.Players[12345], rvmd.Players[long] = nil, nil
O.seeStay(F)

-- 准許後一直沒看到人到房內（傳送沒生效）：不看經過多久都留帳；上游記他已走出口、或看到他站在另一間記了的房間才清（不記離開）
local c9, r9, room9 = car(9)
rvEnter(K, c9, room9)
nowMs = nowMs + 3600000
d = del(r9.oid)
check(st.rvStays.rsk ~= nil and d.reason == "ROOM_OCCUPIED" and d.occupant == "rsk" and not c9.removed,
    "准許後一小時還沒看到人到房內、上游項目還記著房間：留帳，ROOM_OCCUPIED（上游已送出的傳送不會撤回）")
entry(K).ActualRoom = nil -- 上游出口只清 ActualRoom／RoomType（RVServerMP_V3.lua:290）
d = del(r9.oid)
check(st.rvStays.rsk == nil and entry(K).mvmLeft == nil and d.ok and c9.removed,
    "上游記他已走出口（快進快出、巡查沒看到在房內）：清帳、不記離開，刪得掉")
local c11, r11, room11 = car(11)
rvEnter(K, c11, room11)
rvmd.Players.krsk = { ActualRoom = { x = 99960, y = 12060, z = 0 }, VehicleId = "rvX", Seat = -1 }
d = del(r11.oid)
check(st.rvStays.rsk ~= nil and d.reason == "ROOM_OCCUPIED" and d.occupant == "rsk" and not c11.removed,
    "准許後還沒到房內、上游項目已被換掉：留著帳，刪車回 ROOM_OCCUPIED")
local c13, r13, room13 = car(13)
O.noteRoom(c13, room13, OW)
inside(K, room13)
O.seeStay(K)
check(st.rvStays.rsk ~= nil and st.rvStays.rsk.x == room13.x and st.rvStays.rsk.at == nil,
    "准許後沒到房內、被看到站在另一間記了的房間：改記那一間（人就在那裡）")
offline(K)
d = del(r13.oid)
check(d.reason == "ROOM_OCCUPIED" and d.occupant == "rsk" and not c13.removed, "改記的那一間：他在房裡下線，ROOM_OCCUPIED")

-- 車上有人先拒絕：房裡沒記帳的人也要先補記，乘客下車、他下線後重試照擋
local c10, r10, room10 = car(10)
O.noteRoom(c10, room10, OW)
local P2 = player("rsp", 1, 1)
inside(P2, room10)
c10.seats[0] = OW
check(del(r10.oid).reason == "VEHICLE_OCCUPIED" and st.rvStays.rsp ~= nil, "車上有人：先補記房裡沒記帳的人，再回 VEHICLE_OCCUPIED")
offline(P2)
c10.seats[0] = nil
d = del(r10.oid)
check(d.reason == "ROOM_OCCUPIED" and d.occupant == "rsp" and not c10.removed, "乘客下車、房客已下線後重試：剛才補記的房客照擋")

-- 別人把自己的 key 改成房客的 key 再進別台車：蓋掉上游項目，房客帳照樣擋；房客之後在房外出現也不替別人的項目記離開
local c5, r5, room5 = car(5)
local c6, _, room6 = car(6)
rvEnter(B, c5, room5)
inside(B, room5)
O.seeStay(B)
offline(B)
F.md.projectRV_playerId = "krsb"
rvEnter(F, c6, room6)
d = del(r5.oid)
check(rvmd.Players.krsb.mvmTok == st.rvStays.rsf.tok and d.reason == "ROOM_OCCUPIED" and d.occupant == "rsb" and not c5.removed,
    "上游項目被同 key 的別人蓋掉：房客還在房裡下線，ROOM_OCCUPIED")

-- 補記：升級前就進房的人站在紀錄記的房間範圍裡；沒有身分的不補，刪車由站位檢查擋
local c7, r7, room7 = car(7)
O.noteRoom(c7, room7, OW)
inside(NO, room7)
O.seeStay(NO)
check(st.rvStays[""] == nil and del(r7.oid).reason == "VEHICLE_OCCUPIED" and not c7.removed, "沒有身分的人站在房裡：不補記，刪車照舊 VEHICLE_OCCUPIED")
inside(H, room7)
O.seeStay(H)
check(st.rvStays.rsh ~= nil and st.rvStays.rsh.x == room7.x and st.rvStays.rsh.sql == nil, "站在紀錄記的房間裡、帳上沒有：補記（沒有車號）")
NO.x, NO.y = 1, 1
offline(H)
d = del(r7.oid)
check(d.reason == "ROOM_OCCUPIED" and d.occupant == "rsh", "補記的房客在房裡下線：ROOM_OCCUPIED")

-- 車號換了（拖車裝卸重生）、紀錄沒記房間：上游項目以車身 RV 編號對上，代號對得上房客帳就擋
local c8, r8, room8 = car(8)
rvEnter(D, c8, room8)
offline(D)
st.rvStays.rsd.sql = -5
r8.roomX, r8.roomY, O.R.rooms[r8.oid] = nil, nil, nil
for i = 1, 50 do rvmd.Players["old" .. i] = { ActualRoom = room8, VehicleId = "rv8", Seat = -1 } end -- 筆數多，pairs 先走到房客那筆的機率才小
d = del(r8.oid)
check(d.reason == "ROOM_OCCUPIED" and d.occupant == "rsd" and not c8.removed,
    "車號變了、紀錄沒記房間、同車還有沒蓋章的舊項目：找到代號對得上房客帳的那筆，ROOM_OCCUPIED")
for i = 1, 50 do rvmd.Players["old" .. i] = nil end

-- 重啟：房客帳在帳本分片、章在上游的 ModData，都載得回來
GOS.save()
local disk, saved = deepcopy(O.R.meta), deepcopy(gmd)
boot(disk, true, true); gmd = saved
local st2 = O.state()
check(O.ready() == true and st2.rvStays.rsb ~= nil and st2.rvStays.rsb.sql == c5:getSqlId() and st2.rvStays.rsh ~= nil
    and ModData.get("modPROJECTRVInterior").Players.krsb.mvmTok == st2.rvStays.rsf.tok, "重啟：房客帳與上游的章都載回")
online[#online + 1] = B
B.x, B.y = 1, 1
O.seeStay(B)
check(st2.rvStays.rsb == nil and ModData.get("modPROJECTRVInterior").Players.krsb.mvmLeft == nil, "房客在房外出現：同 key 被別人蓋掉的項目不記離開")
RVHooks = keepHooks
G.R.wrapped["RVHooks.preEnter"], G.R.wrapped["RVHooks.postEnter"] = nil, nil
ModData.remove("modPROJECTRVInterior")
end)();

(function()
out("情境 PT：收在別的 MOD 裡的車換手（Pack & Throw 膠囊：canTransferStored／transferStored）")
boot()
serverMode = true
local API, AC, WK = MinidoracatVehicleManagerAPI, MVM.ACTIONS, "MinidoracatVehicleManager"
local SE, BU, B2, ST = player("pseller", 1, 1), player("pbuyer", 1, 1), player("pbuyer2", 1, 1), player("pstr", 1, 1)
local MB, AD = player("pmem", 1, 1), player("padm", 1, 1, { admin = true })
for _, p in ipairs({ SE, BU, B2, ST, MB, AD }) do cmd(p, "fleetSubscribe", {}, false) end
local function since(n, ...)
    local want = { ... }
    for i = n + 1, #logLines do
        local all = true
        for _, w in ipairs(want) do if not logLines[i]:find(w, 1, true) then all = false end end
        if all then return true end
    end
    return false
end
local function denies() local n = 0; for _ in pairs(O.R.denyAgg) do n = n + 1 end return n end
-- 收進膠囊：車移出世界；快照的 parts 就是各零件的 modData 表（同 P&T 的 snap.parts[*].modData）
local function pack(v)
    O.onPermanentlyRemove(v)
    v.removed = true
    local parts = {}
    for pid, pt in pairs(v.parts) do parts[pid] = pt.md end
    return { script = v.script, keyId = v.keyId, parts = parts }
end
-- 放出來：新 sqlId、同車型同 keyId，零件 modData 照快照寫回
local nextSql = 7700
local function unpack(stored, id)
    nextSql = nextSql + 1
    local v = vehicle(id, nextSql, stored.keyId, stored.script, 1, 1)
    for pid, md in pairs(stored.parts) do if v.parts[pid] then v.parts[pid].md = deepcopy(md) end end
    return v
end
local function wOf(stored) return rawget(stored.parts.Engine, WK) end
local function claimed(p, id, sqlId, keyId, script)
    local v = vehicle(id, sqlId, keyId, script or "Base.CarNormal", 1, 1)
    return v, rec(claim(p, v).oid)
end

O.mapSet("quotaOverrides", "pseller", 30)
local c1, r1 = claimed(SE, 201, 7601, 76001)
cmd(SE, "addMember", { expectedOid = r1.oid, username = "pmem", actionBits = AC.DRIVE + AC.CARGO })
cmd(SE, "setPublicShare", { expectedOid = r1.oid, expectedEpoch = r1.epoch, actionBits = AC.PASSENGER })
cmd(SE, "rename", { expectedOid = r1.oid, expectedEpoch = r1.epoch, name = "Mule" })
r1.roomX, r1.roomY, r1.guard = 24000, 24060, true
c1.x, c1.y = 333, 444
local s1 = pack(c1)
check(r1.removedAtMs ~= nil and type(API.canTransferStored) == "function" and type(API.transferStored) == "function",
    "收進膠囊：紀錄移出世界；兩個介面掛在公開 API 表上")
do
    O.mapSet("identityBindings", SE.name, { reserved = true })
    local before = deepcopy(s1)
    local ok, reason = API.transferStored(s1, BU)
    check(not API.canTransferStored(SE, s1) and ok == nil and reason == "IDENTITY_UNVERIFIED" and GOS.same(before, s1)
        and r1.recordState == "ACTIVE", "代售：賣家處理中禁止上架和離線交車，不清見證")
    O.state().identityBindings[SE.name].reserved = false
    O.mapSet("identityBindings", BU.name, { reserved = true })
    ok, reason = API.transferStored(s1, BU)
    check(not ok and reason == "IDENTITY_UNVERIFIED" and GOS.same(before, s1) and r1.recordState == "ACTIVE",
        "代售：買家處理中不得以名額不足為由釋出原車")
    O.state().identityBindings[BU.name].reserved = false
end
check(select(2, API.canTransferStored(SE, nil)) == "BAD_TARGET" and select(2, API.canTransferStored(nil, s1)) == "BAD_TARGET"
    and select(2, API.canTransferStored(SE, { script = "Base.CarNormal", keyId = 1.5, parts = {} })) == "BAD_TARGET"
    and select(2, API.transferStored(s1, nil)) == "BAD_TARGET" and select(2, API.transferStored({ script = 5, keyId = 1, parts = {} }, BU)) == "BAD_TARGET"
    and select(2, API.canTransferStored(SE, { script = "CarNormal", keyId = s1.keyId, parts = s1.parts })) == "BAD_TARGET"
    and select(2, API.transferStored({ script = "", keyId = s1.keyId, parts = s1.parts }, BU)) == "BAD_TARGET"
    and API.transferStored(s1, nil) == nil and r1.ownerUser == "pseller", "形狀不對、短車型或沒有玩家：BAD_TARGET")
local bare = { script = "Base.CarNormal", keyId = 1, parts = { Engine = {}, Battery = { other = 1 } } }
local ok, why = API.canTransferStored(ST, bare)
check(ok and why == "UNCLAIMED" and API.transferStored(bare, BU) == "UNCLAIMED", "沒有見證：沒綁定（true, UNCLAIMED／UNCLAIMED）")

-- canTransferStored：只有車主可以；只問不做
local n0, d0, rv0 = #logLines, denies(), r1.revision
local answers = {}
O.setOverride(AD, true)
n0 = #logLines
for _, p in ipairs({ SE, ST, MB, AD }) do answers[#answers + 1] = { API.canTransferStored(p, s1) } end
local n1 = #logLines
O.setOverride(AD, false)
check(answers[1][1] == true and answers[1][2] == "OWNER", "車主：true, OWNER")
check(answers[2][1] == false and answers[2][2] == "NOT_OWNER" and answers[3][1] == false and answers[3][2] == "NOT_OWNER"
    and answers[4][1] == false and answers[4][2] == "NOT_OWNER", "陌生人、有分享的成員、越權中的管理員：false, NOT_OWNER")
check(n1 == n0 and denies() == d0 and r1.revision == rv0, "canTransferStored 不寫稽核、不記拒絕、不動紀錄")
r1.lock = "RENT"
ok, why = API.canTransferStored(SE, s1)
r1.lock = nil
check(ok and why == "OWNER", "不看租用鎖定（同轉讓）")
SE.num = 1
local split = { API.canTransferStored(SE, s1) }
SE.num = 0
O.state().identityBindings[SE.name].reserved = true
local unver = { API.canTransferStored(SE, s1) }
O.state().identityBindings[SE.name].reserved = false
check(split[1] == false and split[2] == "NOT_OWNER" and unver[1] == false and unver[2] == "NOT_OWNER",
    "車主的分割畫面玩家、保留名稱的車主：false, NOT_OWNER")
local live, rLive = claimed(SE, 203, 7603, 76003)
local inWorld = { script = live.script, keyId = live.keyId, parts = { Engine = deepcopy(live.parts.Engine.md) } }
ok, why = API.canTransferStored(ST, inWorld)
check(not ok and why == "WITNESS_STALE" and API.transferStored(inWorld, BU) == "UNCLAIMED" and rLive.ownerUser == "pseller"
    and rawget(inWorld.parts.Engine, WK) ~= nil, "見證指到還在世界上的紀錄：不能上架（WITNESS_STALE）；換手 UNCLAIMED，紀錄與快照都不動")
local wrong = { script = "Base.Van", keyId = s1.keyId, parts = { Engine = deepcopy(s1.parts.Engine) } }
local staleEpoch = { script = s1.script, keyId = s1.keyId, parts = { Engine = { [WK] = { oid = r1.oid, epoch = "older-epoch" } } } }
local wrongKey = { script = s1.script, keyId = s1.keyId + 1, parts = { Engine = deepcopy(s1.parts.Engine) } }
check(select(2, API.canTransferStored(SE, wrong)) == "UNCLAIMED" and select(2, API.canTransferStored(SE, staleEpoch)) == "WITNESS_STALE"
    and select(2, API.canTransferStored(SE, wrongKey)) == "UNCLAIMED" and API.transferStored(wrongKey, BU) == "UNCLAIMED"
    and API.transferStored(staleEpoch, BU) == "UNCLAIMED" and r1.ownerUser == "pseller",
    "車型、keyId 對不上：UNCLAIMED；epoch 對不上（換發過見證的舊快照）：不能上架，換手 UNCLAIMED")
-- 收車時見證已經不見的綁定車：誰問都不能當成沒綁定上架
local lost, rLost = claimed(SE, 225, 7625, 76025)
for _, pt in pairs(lost.parts) do pt.md[WK] = nil end
local sLost = pack(lost)
check(select(2, API.canTransferStored(MB, sLost)) == "WITNESS_STALE" and select(2, API.canTransferStored(SE, sLost)) == "WITNESS_STALE",
    "見證不見的綁定車收進膠囊：false, WITNESS_STALE")
O.setState(rLost, "RELEASED", "TEST")

-- 同車主：不動
n0, rv0 = #logLines, r1.revision
local w0 = wOf(s1)
check(API.transferStored(s1, SE, { mod = "PT" }) == "SAME_OWNER" and wOf(s1) == w0 and r1.revision == rv0 and r1.recordState == "ACTIVE"
    and #logLines == n0, "收件者就是車主（退回賣家）：SAME_OWNER，帳本、見證、稽核都不動")

-- 轉給買家
local oldW = deepcopy(w0)
n0 = #logLines
local res = API.transferStored(s1, BU, { mod = "PackThrowTest" })
local w1 = wOf(s1)
local f = rec(w1.oid)
check(res == "TRANSFERRED" and r1.recordState == "RELEASED" and f ~= nil and f.ownerUser == "pbuyer" and f.oid ~= r1.oid
    and f.epoch ~= r1.epoch and w1.epoch == f.epoch and w1.owner == "pbuyer", "TRANSFERRED：舊紀錄 RELEASED、新紀錄給買家、快照的見證換成新的")
check(since(n0, "STATE", r1.oid, "STORED_TRANSFER_OUT", "PackThrowTest") and since(n0, "TRANSFER", f.oid, "from pseller", r1.oid, "PackThrowTest"),
    "稽核：舊紀錄 STORED_TRANSFER_OUT、新紀錄 TRANSFER（舊車主、舊 oid、呼叫的 MOD）")
check(f.recordState == "ACTIVE" and f.removedAtMs == r1.removedAtMs and f.removedSqlId == 7601 and f.sqlIdHint == 7601 and f.keyIdHint == 76001
    and f.vehicleScript == "Base.CarNormal" and f.customName == "Mule" and f.roomX == 24000 and f.roomY == 24060 and O.R.rooms[f.oid] == f,
    "新紀錄沿用車的身分、名稱、移出時間與車內房間")
check(#f.grants == 0 and f.publicBits == 0 and f.factionShare == false and f.factionState == "NONE" and f.guard == nil and f.lock == nil
    and f.lastKnownX == nil and f.lastKnownAtMs == nil, "新紀錄清空分享、公開、陣營、防破壞，不帶原車主收車的位置")
check(O.R.outOfWorld[f.oid] == f and O.R.outOfWorld[r1.oid] == nil and O.quotaUsed("pseller") == 1 and O.quotaUsed("pbuyer") == 1
    and S.publicTable()[r1.oid] == nil, "索引：新紀錄在移出世界表；名額賣家少一台、買家多一台；公開表撤掉")
local bRow, mDelta = lastOf(BU, "fleetDelta"), lastOf(MB, "fleetDelta")
local mRemoved = false
for _, oid in ipairs(mDelta.removes or {}) do if oid == r1.oid then mRemoved = true end end
check(bRow.upserts[1] and bRow.upserts[1].oid == f.oid and bRow.upserts[1].role == "OWNER" and bRow.upserts[1].lastKnownX == nil and mRemoved,
    "推送：買家收到新紀錄（位置不明），原成員收到撤除")

-- 舊見證再來一次：別人只得到沒綁定；同一位買家拿回同一份新見證（呼叫端上次沒存成）
local copyA = { script = s1.script, keyId = s1.keyId, parts = { Engine = { [WK] = deepcopy(oldW) } } }
local copyB = { script = s1.script, keyId = s1.keyId, parts = { Engine = { [WK] = deepcopy(oldW) } } }
n0, rv0 = #logLines, f.revision
local nrec = records()
ok, why = API.canTransferStored(SE, copyA)
check(not ok and why == "WITNESS_STALE" and API.transferStored(copyA, B2) == "UNCLAIMED" and API.transferStored(copyA, SE) == "UNCLAIMED"
    and API.transferStored(staleEpoch, BU) == "UNCLAIMED" and rawget(staleEpoch.parts.Engine, WK).epoch == "older-epoch"
    and rawget(copyA.parts.Engine, WK).oid == r1.oid and f.ownerUser == "pbuyer",
    "舊見證：不能上架；給別人（含原車主）、epoch 不同的給買家：UNCLAIMED，什麼都不動")
check(API.transferStored(copyB, BU) == "TRANSFERRED" and rawget(copyB.parts.Engine, WK).oid == f.oid and rawget(copyB.parts.Engine, WK).epoch == f.epoch
    and f.revision == rv0 and records() == nrec and #logLines == n0, "舊見證、同一位買家：TRANSFERRED 並寫回同一份新見證，帳本不動、不寫稽核")
check(API.transferStored(s1, BU) == "SAME_OWNER", "新見證再問同一位買家：SAME_OWNER")

-- 放出來：新 sqlId 的車照新見證接回買家
local c1b = unpack(s1, 202)
check(O.lookup(c1b) == "AUTHORIZED" and f.sqlIdHint == c1b.sqlId and f.removedAtMs == nil and f.lastKnownX == 1
    and O.canUse(BU, c1b, "DRIVE") and not O.canUse(SE, c1b, "DRIVE") and not O.canUse(MB, c1b, "DRIVE") and not O.canUse(ST, c1b, "PASSENGER"),
    "放出來：買家接回（新 sqlId、補上位置）；原車主、原成員、公開都被拒")
check(API.transferStored(copyA, BU) == "UNCLAIMED" and rawget(copyA.parts.Engine, WK).oid == r1.oid, "車回到世界後，舊見證不再換到新見證")
pack(c1b)
local copyC = { script = s1.script, keyId = s1.keyId, parts = { Engine = { [WK] = deepcopy(oldW) } } }
check(f.removedAtMs ~= nil and f.storedFrom == nil and API.transferStored(copyC, BU) == "UNCLAIMED" and rawget(copyC.parts.Engine, WK).oid == r1.oid,
    "放出來過、又收起來：舊見證照樣不能重問")

-- 名額滿、伺服器擋新綁定：解除綁定，見證拿掉
local c2, r2 = claimed(SE, 211, 7611, 76011)
local s2 = pack(c2)
O.mapSet("quotaOverrides", "pbuyer2", 0)
n0 = #logLines
res, why = API.transferStored(s2, B2, { mod = "PT" })
check(res == "RELEASED" and why == "QUOTA_EXCEEDED" and r2.recordState == "RELEASED" and wOf(s2) == nil
    and since(n0, "STATE", r2.oid, "STORED_RELEASE QUOTA_EXCEEDED") and O.quotaUsed("pbuyer2") == 0,
    "買家名額滿：RELEASED, QUOTA_EXCEEDED；舊紀錄解除、見證拿掉、不建新紀錄")
local okR, whyR = API.canTransferStored(B2, s2)
check(okR and whyR == "UNCLAIMED", "解除後的膠囊：帳本只剩結束的紀錄，當成沒綁定，誰都能上架")
local c2b = unpack(s2, 212)
check(O.lookup(c2b) == "UNCLAIMED" and O.canUse(ST, c2b, "DRIVE"), "放出來是沒綁定的車")
local c3, r3 = claimed(SE, 213, 7613, 76013)
local s3 = pack(c3)
serverOpts.DropOffWhiteListAfterDeath = true
res, why = API.transferStored(s3, BU, { mod = "PT" })
serverOpts.DropOffWhiteListAfterDeath = nil
check(res == "RELEASED" and why == "CONFIG_BLOCKED" and r3.recordState == "RELEASED" and wOf(s3) == nil,
    "伺服器擋新綁定（DropOffWhiteListAfterDeath）：RELEASED, CONFIG_BLOCKED")
-- 卸過貨（貨回到世界）之後，貨與拖車各自收起來：拖車不算載著
local trl5 = claimed(SE, 245, 7645, 76045, "Base.Trailer")
local cargo5, rC5 = claimed(SE, 246, 7646, 76046)
O.noteLoad(trl5, cargo5)
local sC5 = pack(cargo5)
local loadedOid = rC5.carrierOid
local back5 = unpack(sC5, 247)
O.lookup(back5)
pack(back5)
local okU, whyU = API.canTransferStored(SE, pack(trl5))
check(loadedOid ~= nil and rC5.carrierOid == nil and okU and whyU == "OWNER", "卸過貨、貨與拖車各自收起來：拖車照樣能換手")

-- 回 nil 的幾種：帳本、快照都不動，不寫稽核
local c4, r4 = claimed(SE, 214, 7614, 76014)
local s4 = pack(c4)
local w4 = wOf(s4)
local function untouched() return r4.recordState ~= "RELEASED" and r4.ownerUser == "pseller" and wOf(s4) == w4 end
n0, rv0, nrec = #logLines, r4.revision, records()
O.setState(r4, "QUARANTINED", "TEST")
n0, rv0 = #logLines, r4.revision
ok, why = API.canTransferStored(SE, s4)
local tr, tw = API.transferStored(s4, BU)
check(not ok and why == "QUARANTINED" and tr == nil and tw == "QUARANTINED" and untouched() and r4.revision == rv0 and #logLines == n0,
    "隔離中：false, QUARANTINED／nil, QUARANTINED")
O.setState(r4, "ACTIVE", "TEST")
n0, rv0 = #logLines, r4.revision
O.R.status = "RECOVERY_REQUIRED"
ok, why = API.canTransferStored(SE, s4)
tr, tw = API.transferStored(s4, BU)
local ghost = { script = s4.script, keyId = s4.keyId, parts = { Engine = { [WK] = { oid = "not-loaded-oid", epoch = "e" } } } }
local gOk, gWhy = API.canTransferStored(ST, ghost)
local gTr, gTw = API.transferStored(ghost, BU)
local bOk, bWhy = API.canTransferStored(ST, bare)
O.R.status = "READY"
check(not ok and why == "RECOVERY_REQUIRED" and tr == nil and tw == "RECOVERY_REQUIRED" and untouched() and r4.revision == rv0 and #logLines == n0,
    "帳本 RECOVERY：false／nil, RECOVERY_REQUIRED")
check(not gOk and gWhy == "RECOVERY_REQUIRED" and gTr == nil and gTw == "RECOVERY_REQUIRED" and rawget(ghost.parts.Engine, WK).oid == "not-loaded-oid"
    and not bOk and bWhy == "RECOVERY_REQUIRED", "帳本 RECOVERY、見證指到沒載入的紀錄或沒有見證：不當成沒綁定")
local inst = Ledger.instance
Ledger.instance = nil
ok, why = API.canTransferStored(SE, s4)
tr, tw = API.transferStored(s4, BU)
local okBare, whyBare = API.canTransferStored(SE, bare)
local trBare = API.transferStored(bare, BU)
Ledger.instance = inst
check(not ok and why == "NOT_READY" and tr == nil and tw == "NOT_READY" and not okBare and whyBare == "NOT_READY" and trBare == "UNCLAIMED"
    and untouched(), "帳本讀不到：上架一律 NOT_READY（查不到同一台的紀錄）；有見證的換手 NOT_READY，沒見證的照樣 UNCLAIMED")
O.mapSet("identityBindings", BU.name, { reserved = true })
n0 = #logLines
tr, tw = API.transferStored(s4, BU)
O.state().identityBindings[BU.name].reserved = false
check(tr == nil and tw == "IDENTITY_UNVERIFIED" and untouched() and r4.revision == rv0, "保留名稱的買家：nil, IDENTITY_UNVERIFIED")
-- 拖車載著受保護的車再收進膠囊
local trl, rT = claimed(SE, 215, 7615, 76015, "Base.Trailer")
local cargo, rC = claimed(SE, 216, 7616, 76016)
O.noteLoad(trl, cargo)
O.onPermanentlyRemove(cargo)
cargo.removed = true
local sT = pack(trl)
n0 = #logLines
ok, why = API.canTransferStored(SE, sT)
tr, tw = API.transferStored(sT, BU)
check(rC.carrierSqlId == 7615 and rC.carrierOid == rT.oid and not ok and why == "CARRIER_HAS_CARGO" and tr == nil and tw == "CARRIER_HAS_CARGO"
    and rT.recordState == "ACTIVE" and wOf(sT) ~= nil and #logLines == n0, "拖車載著受保護的車：false／nil, CARRIER_HAS_CARGO")
-- sqlId 重啟後會回收：舊號給了別台有綁定的拖車、那台再載車，不算這顆膠囊載著
local cA = claimed(SE, 219, 7619, 76019)
local sA = pack(cA)
O.mapSet("quotaOverrides", "pstr", 20)
local reuse, rRe = claimed(ST, 220, 7619, 76020, "Base.Trailer")
local cB, rB = claimed(ST, 221, 7621, 76021)
O.noteLoad(reuse, cB)
O.onPermanentlyRemove(cB)
cB.removed = true
ok, why = API.canTransferStored(SE, sA)
-- 反過來：載著貨的拖車（trl）還收著，同一個 sqlId 之後給了別台空車、也收起來
local okS, whyS = API.canTransferStored(SE, pack((claimed(SE, 222, 7615, 76022))))
check(rB.carrierSqlId == 7619 and rB.carrierOid == rRe.oid and ok and why == "OWNER" and okS and whyS == "OWNER",
    "sqlId 重用（舊號給了別台、那台載車；載貨拖車收著、同號空車也收起來）：不算載著")
-- 載著貨的拖車收起來又放出來（換了 sqlId）、原地轉讓後再收起來：貨改指新紀錄，照樣擋
local trl2, rT2 = claimed(SE, 223, 7623, 76023, "Base.Trailer")
local cargo2, rC2 = claimed(SE, 224, 7624, 76024)
O.noteLoad(trl2, cargo2)
O.onPermanentlyRemove(cargo2)
cargo2.removed = true
local trl2b = unpack(pack(trl2), 240)
local tt = cmd(SE, "transfer", { vehicleId = 240, expectedOid = rT2.oid, expectedEpoch = rT2.epoch, recipient = "pstr" })
local sT2 = pack(trl2b)
local okT, whyT = API.canTransferStored(ST, sT2)
local trT, twT = API.transferStored(sT2, BU)
check(tt.ok and trl2b.sqlId ~= 7623 and rT2.recordState == "RELEASED" and rC2.carrierOid == tt.oid and not okT and whyT == "CARRIER_HAS_CARGO"
    and trT == nil and twT == "CARRIER_HAS_CARGO" and wOf(sT2).oid == tt.oid, "載著貨換號、原地轉讓後收起來：貨跟著新紀錄，照樣 CARRIER_HAS_CARGO")
-- 載貨時的拖車紀錄結束、同一台拖車重新綁定再收起來：收起來時貨接上新紀錄，照樣擋；放出來換號後貨跟著
local trl3, rT3 = claimed(SE, 241, 7641, 76041, "Base.Trailer")
local cargo3, rC3 = claimed(SE, 242, 7642, 76042)
O.noteLoad(trl3, cargo3)
O.onPermanentlyRemove(cargo3)
cargo3.removed = true
O.setState(rT3, "RELEASED", "TEST")
local rT3b = rec(claim(SE, trl3).oid)
local sT3 = pack(trl3)
local okF, whyF = API.canTransferStored(SE, sT3)
local on3 = #O.carriedBy(unpack(sT3, 260))
check(rT3b.oid ~= rT3.oid and rC3.carrierOid == rT3b.oid and on3 == 1 and not okF and whyF == "CARRIER_HAS_CARGO",
    "載貨時的拖車紀錄結束、重新綁定後收起來：貨接上新紀錄，照樣擋；放出來換號後貨跟著")
-- 裝車放行了但沒裝成（車還在世界上），之後拖車與那台車各自收起來：不算載著
local trl4 = claimed(SE, 243, 7643, 76043, "Base.Trailer")
local cand, rCand = claimed(SE, 244, 7644, 76044)
O.noteLoad(trl4, cand)
fire("OnTick")
local sT4 = pack(trl4)
pack(cand)
local okL, whyL = API.canTransferStored(SE, sT4)
check(rCand.removedAtMs ~= nil and rCand.carrierSqlId == nil and rCand.carrierOid == nil and okL and whyL == "OWNER",
    "裝車沒成、之後各自收起來：不記在哪台拖車上，拖車照樣能換手")
-- 舊版的貨（只記 carrierSqlId）：拖車原地轉讓、之後收起放出換號，貨照樣跟著
local trl6, rT6 = claimed(SE, 248, 7648, 76048, "Base.Trailer")
local cargo6, rC6 = claimed(SE, 249, 7649, 76049)
O.noteLoad(trl6, cargo6)
O.onPermanentlyRemove(cargo6)
cargo6.removed = true
rC6.carrierOid = nil
local tt6 = cmd(SE, "transfer", { vehicleId = 248, expectedOid = rT6.oid, expectedEpoch = rT6.epoch, recipient = "pstr" })
local trl6b = unpack(pack(trl6), 250)
local carried6 = #O.carriedBy(trl6b)
local okG, whyG = API.canTransferStored(ST, pack(trl6b))
check(tt6.ok and rC6.carrierOid == tt6.oid and rC6.carrierSqlId == trl6b.sqlId and carried6 == 1 and not okG and whyG == "CARRIER_HAS_CARGO",
    "舊版的貨（只記 sqlId）：原地轉讓、換號後照樣算載著，收起來不能換手")
-- 舊版在裝車前就記：沒裝成的車紀錄上留著 carrierSqlId，之後收起來就清掉
local trl7 = claimed(SE, 251, 7651, 76051, "Base.Trailer")
local cand7, rCand7 = claimed(SE, 252, 7652, 76052)
rCand7.carrierSqlId = 7651
pack(cand7)
local okV, whyV = API.canTransferStored(SE, pack(trl7))
check(rCand7.carrierSqlId == nil and okV and whyV == "OWNER", "舊版留下的拖車編號（沒裝成）：收起來時清掉，拖車照樣能換手")
-- 舊版的貨只記 sqlId、編號被回收：同號的空車先放出來，貨不跟過去；真正的拖車收起來時接上，照樣擋
local emptyA = claimed(SE, 253, 7653, 76053)
local sEA = pack(emptyA)
local trlB, rTB = claimed(SE, 254, 7653, 76054, "Base.Trailer")
local cargo8, rC8 = claimed(SE, 255, 7655, 76055)
pack(cargo8)
rC8.carrierSqlId = 7653
local backA = unpack(sEA, 256)
local onA, onB = #O.carriedBy(backA), #O.carriedBy(trlB)
local okB, whyB = API.canTransferStored(SE, pack(trlB))
check(onA == 0 and onB == 1 and rC8.carrierOid == rTB.oid and not okB and whyB == "CARRIER_HAS_CARGO",
    "舊版的貨、編號回收：同號空車放出來不接走貨，真正的拖車收起來接上，照樣擋")
-- 同上，但同號的空車還收著：分不出是哪台，不接，兩顆膠囊都比 sqlId 擋下
local emptyC = claimed(SE, 257, 7657, 76057)
local sEC = pack(emptyC)
local trlD = claimed(SE, 258, 7657, 76058, "Base.Trailer")
local cargo9, rC9 = claimed(SE, 259, 7659, 76059)
pack(cargo9)
rC9.carrierSqlId = 7657
local okD, whyD = API.canTransferStored(SE, pack(trlD))
local okC, whyC = API.canTransferStored(SE, sEC)
check(rC9.carrierOid == nil and not okD and whyD == "CARRIER_HAS_CARGO" and not okC and whyC == "CARRIER_HAS_CARGO",
    "舊版的貨、同號兩台都收著：不接，兩顆都擋（寧可多擋）")

-- 升級前就收著的載貨拖車（貨只有 carrierSqlId，收起來時沒接上）：放出來時再接，換號後照樣算載著
local trlE, rTE = claimed(SE, 261, 7661, 76061, "Base.Trailer")
local cargoE, rCE = claimed(SE, 262, 7662, 76062)
O.noteLoad(trlE, cargoE)
O.onPermanentlyRemove(cargoE)
cargoE.removed = true
local sTE = pack(trlE)
rCE.carrierOid = nil
local backE = unpack(sTE, 263)
local onE = #O.carriedBy(backE)
local okE, whyE = API.canTransferStored(SE, pack(backE))
check(onE == 1 and rCE.carrierOid == rTE.oid and rCE.carrierSqlId == backE.sqlId and not okE and whyE == "CARRIER_HAS_CARGO",
    "升級前就收著的載貨拖車：放出來時接上貨，換號後照樣算載著，再收起來不能換手")
do -- 拖吊零件記的貨與帳本缺欄位（區塊內 local，避免超過 200 個 local 的上限）
-- 貨記下的拖車紀錄已結束、缺鑰匙（比不出是不是同一台）；同號的空拖吊車收起、換號放回：不算載著，貨不接過去、編號不跟著搬
local oldT, rOT = claimed(SE, 264, 7664, 76064, "Base.TestWrecker")
local cargoF, rCF = claimed(SE, 265, 7665, 76065)
O.noteLoad(oldT, cargoF)
O.onPermanentlyRemove(cargoF)
cargoF.removed = true
pack(oldT)
O.setState(rOT, "RELEASED", "TEST")
rOT.keyIdHint = nil
local emptyT = vehicle(266, 7664, 76066, "Base.TestWrecker", 1, 1, { "Engine", "ATA2VehicleWrecker" })
local rET = rec(claim(SE, emptyT).oid)
local onF = #O.carriedBy(emptyT)
local sET = pack(emptyT)
local packedF = rCF.carrierOid
nextSql = nextSql + 1
local backF = vehicle(267, nextSql, 76066, "Base.TestWrecker", 1, 1, { "Engine", "ATA2VehicleWrecker" })
for pid, md in pairs(sET.parts) do backF.parts[pid].md = deepcopy(md) end
O.lookup(backF)
check(rCF.carrierSqlId == 7664 and onF == 0 and packedF == rOT.oid and rCF.carrierOid == rOT.oid and rET.sqlIdHint == backF.sqlId,
    "貨記下的拖車紀錄缺鑰匙、同號空拖吊車收起又換號放回：不算載著，貨不接過去、編號不跟著搬")
end
do
-- 舊版的貨（只記 sqlId）鑰匙壞了（不是整數，開服重建索引時隔離）：真正載著車的拖吊車收起又換號放回，貨照樣跟著、照算載著。
-- 照 Autotsar 的做法，裝車後拖車自己也換成被載車的鑰匙（KEYID_TOW）；載的是同型拖吊車，拖車自己的紀錄鑰匙、車型都對得上，
-- 收起時它先進移出清單，不能被當成這一格的貨
local trlG = vehicle(268, 7668, 76068, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker" })
trlG.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
trlG.parts.ATAVehicleWrecker.md.scriptName, trlG.parts.ATAVehicleWrecker.md.keyId = "Base.TestWrecker", 76069
local rTG = rec(claim(SE, trlG).oid)
local cargoG, rCG = claimed(SE, 269, 7669, 76069, "Base.TestWrecker")
O.noteLoad(trlG, cargoG)
O.onPermanentlyRemove(cargoG)
cargoG.removed = true
trlG.keyId = 76069
O.lookup(trlG)
local keyedG = rTG.keyIdHint == 76069
rCG.carrierOid, rCG.carrierSqlId, rCG.keyIdHint, rCG.recordState = nil, 7668, "76069", "QUARANTINED"
local sTG = pack(trlG)
local packedG = rCG.carrierOid
nextSql = nextSql + 1
local backG = vehicle(270, nextSql, 76069, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker" })
backG.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker"))
for pid, md in pairs(sTG.parts) do backG.parts[pid].md = deepcopy(md) end
O.lookup(backG)
local onG = #O.carriedBy(backG)
rCG.keyIdHint, rCG.recordState = 76069, "ACTIVE"
check(keyedG and packedG == rTG.oid and rTG.sqlIdHint == backG.sqlId and rCG.carrierSqlId == backG.sqlId and onG == 1,
    "舊版的貨鑰匙壞了（隔離）：拖車也換成那把鑰匙，真正的拖吊車收起又換號放回，貨照樣跟著、照算載著")
end
do
-- 舊版的貨鑰匙壞了（隔離）時不接的三種：空拖吊車（只留著舊鑰匙）、載著別種車型、這一格已有確認的貨
O.mapSet("quotaOverrides", "pseller", 60)
local function wrecker(id, sqlId, keyId, cargoKey, cargoScript) -- 第一型拖吊車；cargoScript nil＝空的（卸過，只留鑰匙）
    local t = vehicle(id, sqlId, keyId, "Base.TestWrecker", 1, 1, { "Engine", "ATAVehicleWrecker" })
    if cargoScript then t.parts.ATAVehicleWrecker:setInventoryItem(instanceItem("Base.ATAVehicleWrecker")) end
    t.parts.ATAVehicleWrecker.md.scriptName, t.parts.ATAVehicleWrecker.md.keyId = cargoScript, cargoKey
    return t, rec(claim(SE, t).oid)
end
local function weak(id, sqlId, keyId, carrierSqlId)
    local c, r = claimed(SE, id, sqlId, keyId)
    pack(c)
    r.carrierSqlId, r.keyIdHint, r.recordState = carrierSqlId, nil, "QUARANTINED"
    return r
end
local trH, rTH = wrecker(271, 7671, 76071, 76072)
local wH = weak(272, 7672, 76072, 7671)
local trI, rTI = wrecker(273, 7673, 76073, 76078, "Van")
local wI = weak(274, 7674, 76074, 7673)
local trJ, rTJ = wrecker(275, 7675, 76075, 76076, "CarNormal")
local cJ, rCJ = claimed(SE, 276, 7676, 76076)
O.noteLoad(trJ, cJ)
O.onPermanentlyRemove(cJ)
cJ.removed = true
trJ.keyId = 76076
O.lookup(trJ)
local wJ = weak(277, 7677, 76077, 7675)
pack(trH)
pack(trI)
pack(trJ)
check(wH.carrierOid == nil and wI.carrierOid == nil and wJ.carrierOid == nil and rCJ.carrierOid == rTJ.oid and rTJ.keyIdHint == 76076,
    "舊版的貨鑰匙壞了（隔離）：空拖吊車、載著別種車型、這一格已有確認的貨，收起來時都不接")
-- 同一台拖車上另一筆鑰匙相同、車型不同的舊紀錄（拖吊零件記的是轎車）：不算這一格已有貨，車型對得上的貨照接；那筆自己也不接
local trK, rTK = wrecker(278, 7678, 76079, 76081, "CarNormal")
local vK, rVK = claimed(SE, 279, 7679, 76081, "Base.Van")
pack(vK)
rVK.carrierSqlId = 7678
local wK = weak(280, 7680, 76080, 7678)
pack(trK)
check(wK.carrierOid == rTK.oid and rVK.carrierOid == nil,
    "舊版的貨鑰匙壞了（隔離）：同一台拖車上鑰匙相同、車型不同的別筆不算佔用這一格，車型對得上的貨照接")
for _, r in ipairs({ wH, wI, wJ, rTH, rTI, rTJ, rCJ, wK, rVK, rTK }) do O.setState(r, "RELEASED", "TEST") end -- 不佔後面案例的名額
O.mapSet("quotaOverrides", "pseller", 30)
end

-- 重啟（rebuildIndex）後：轉出的紀錄照樣接得回、舊見證的重問照樣認得
local c5, r5 = claimed(SE, 217, 7617, 76017)
local s5 = pack(c5)
local old5 = deepcopy(wOf(s5))
check(API.transferStored(s5, BU) == "TRANSFERRED", "轉給買家（重啟前）")
local f5oid = wOf(s5).oid
GOS.save()
local disk, saved = deepcopy(O.R.meta), deepcopy(gmd)
boot(disk, true, true); gmd = saved
BU = player("pbuyer", 1, 1)
local f5 = rec(f5oid)
local again = { script = s5.script, keyId = s5.keyId, parts = { Engine = { [WK] = old5 } } }
local B2r = player("pbuyer2", 1, 1)
O.removeRecord(rec(r5.oid)) -- 賣家在車隊視窗移除了那筆已解除的紀錄
O.R.status = "RECOVERY_REQUIRED"
local rTr, rTw = API.transferStored(again, BU)
O.R.status = "READY"
BU.num = 1
local iTr, iTw = API.transferStored(again, BU)
BU.num = 0
O.setState(f5, "QUARANTINED", "TEST")
local qTr, qTw = API.transferStored(again, BU)
O.setState(f5, "ACTIVE", "TEST")
check(rTr == nil and rTw == "RECOVERY_REQUIRED" and iTr == nil and iTw == "IDENTITY_UNVERIFIED" and qTr == nil and qTw == "QUARANTINED"
    and API.transferStored(again, B2r) == "UNCLAIMED" and rawget(again.parts.Engine, WK) == old5,
    "重問：帳本 RECOVERY、收件者沒有身分、新紀錄隔離中回 nil；別人 UNCLAIMED；快照都不動")
check(O.ready() and f5 and O.R.outOfWorld[f5oid] == f5 and f5.storedFrom == r5.oid and rec(r5.oid) == nil
    and API.transferStored(again, BU) == "TRANSFERRED" and rawget(again.parts.Engine, WK).oid == f5oid,
    "重啟、賣家也移除了舊紀錄：新紀錄仍在移出世界表，舊見證的重問照樣換到新見證")
local c5b = unpack(s5, 218)
check(O.lookup(c5b) == "AUTHORIZED" and f5.sqlIdHint == c5b.sqlId and f5.storedFrom == nil and O.canUse(BU, c5b, "DRIVE"),
    "重啟後放出來：買家接回，重問資格清掉")
end)();

(function()
out("情境 PT2：收著的車換手後重算租用鎖定")
local E, RL = MVM.Econ, MVM.RentLock
local ENT = {}
MinidoracatEconomy = { CURRENCIES = { survivor = {} }, v1 = { API_MAJOR = 1, API_REVISION = 2,
    CAPABILITIES = { entitlements = true, rentals = true, setPlan = true, loginNameOnly = true },
    registerSource = function()
        return { registerProduct = function() return { ok = true } end,
            getEntitlement = function(user, product)
                if type(ENT[user]) == "function" then
                    local e = ENT[user]()
                    if e == nil then return { ok = false, error = "blip" } end
                    return { ok = true, entitlement = e }
                end
                if ENT[user] == "down" then return { ok = false, error = "down" } end
                if ENT[user] == "flaky" then ENT[user] = { usable = 1, rentals = {} }; return { ok = false, error = "blip" } end
                local e = product == MVM.ECON_PRODUCT and ENT[user] or nil
                return { ok = true, entitlement = e or { usable = 0, rentals = {} } }
            end }
    end } }
boot()
serverMode = true
E.init()
local SE, BU = player("lseller", 1, 1), player("lbuyer", 1, 1)
for _, p in ipairs({ SE, BU }) do cmd(p, "fleetSubscribe", {}, false) end
O.mapSet("quotaOverrides", "lseller", 1)
ENT.lseller = { usable = 2, rentals = { { id = "r", quantity = 2, state = "active" } } }
local cars, recs = {}, {}
for i = 1, 3 do
    cars[i] = vehicle(230 + i, 7630 + i, 76030 + i, "Base.CarNormal", 1, 1)
    recs[i] = rec(claim(SE, cars[i]).oid)
end
ENT.lseller = { usable = 2, rentals = { { id = "r", quantity = 2, state = "grace", graceUntil = nowMs + 86400000 } } }
E.onChanged("lseller", MVM.ECON_PRODUCT)
check(recs[3].lock == "RENT" and recs[2].lock == "RENT" and recs[1].lock == nil, "寬限中：最新的兩台鎖住")
local seen = {}
local ev0 = RL.evaluate
RL.evaluate = function(owner) seen[owner] = (seen[owner] or 0) + 1; return ev0(owner) end
local function stored(i)
    O.onPermanentlyRemove(cars[i]); cars[i].removed = true
    local parts = {}
    for pid, pt in pairs(cars[i].parts) do parts[pid] = pt.md end
    return { script = cars[i].script, keyId = cars[i].keyId, parts = parts }
end
local s3 = stored(3)
local res = MinidoracatVehicleManagerAPI.transferStored(s3, BU, { mod = "PT" })
local f3 = rec(rawget(s3.parts.Engine, "MinidoracatVehicleManager").oid)
check(res == "TRANSFERRED" and f3.lock == nil and recs[2].lock == "RENT" and seen.lseller == 1 and seen.lbuyer == 1,
    "賣出鎖住的車：新紀錄沒有鎖；賣家、買家各重算一次（賣家仍超出一台，次新的照鎖）")
local B3, B4 = player("lbuyer3", 1, 1), player("lbuyer4", 1, 1)
O.mapSet("quotaOverrides", "lbuyer3", 0)
O.mapSet("quotaOverrides", "lbuyer4", 0)
local s1 = stored(1)
local why
res, why = MinidoracatVehicleManagerAPI.transferStored(s1, B3, { mod = "PT" })
check(res == "RELEASED" and why == "QUOTA_EXCEEDED" and seen.lseller == 2 and recs[2].lock == nil
    and lastOf(SE, "notice").key == "IGUI_MVM_Rent_Unlocked", "再賣一台給名額滿的人（解除）：賣家重算，不再超出，剩下那台解鎖並通知")
ENT.lbuyer4 = "down"
local s2 = stored(2)
res, why = MinidoracatVehicleManagerAPI.transferStored(s2, B4, { mod = "PT" })
check(res == nil and why == "PAID_SLOTS_UNREADABLE" and recs[2].recordState == "ACTIVE" and recs[2].ownerUser == "lseller"
    and rawget(s2.parts.Engine, "MinidoracatVehicleManager").oid == recs[2].oid, "買家的付費名額讀不到：nil, PAID_SLOTS_UNREADABLE，不解除賣家的綁定")
ENT.lbuyer4 = { usable = 1, rentals = {} }
res = MinidoracatVehicleManagerAPI.transferStored(s2, B4, { mod = "PT" })
check(res == "TRANSFERRED" and rec(rawget(s2.parts.Engine, "MinidoracatVehicleManager").oid).ownerUser == "lbuyer4",
    "讀得到之後重問：靠付費名額轉成")
-- Economy 註冊失敗（FAILED）：付費名額確認不了，不解除
local B5 = player("lbuyer5", 1, 1)
O.mapSet("quotaOverrides", "lbuyer5", 0)
cars[4] = vehicle(234, 7634, 76034, "Base.CarNormal", 1, 1)
local r4 = rec(claim(BU, cars[4]).oid)
local s4 = stored(4)
local src0 = E.src
for _, status in ipairs({ "FAILED", "UNSUPPORTED", "OFF" }) do
    E.src, E.status = nil, status
    res, why = MinidoracatVehicleManagerAPI.transferStored(s4, B5, { mod = "PT" })
    check(res == nil and why == "PAID_SLOTS_UNREADABLE" and r4.recordState == "ACTIVE",
        "Economy " .. status .. "：nil, PAID_SLOTS_UNREADABLE，不解除")
end
E.src, E.status = src0, "READY"
ENT.lbuyer5 = { usable = 0, rentals = { { state = "paused_system", quantity = 1 } } }
res, why = MinidoracatVehicleManagerAPI.transferStored(s4, B5, { mod = "PT" })
check(res == nil and why == "PAID_SLOTS_UNREADABLE" and r4.recordState == "ACTIVE", "待確認的系統暫停售車不釋出")
-- 同一次交付裡第一次查詢失敗、之後查得到：照查得到的名額判
ENT.lbuyer5 = "flaky"
res = MinidoracatVehicleManagerAPI.transferStored(s4, B5, { mod = "PT" })
check(res == "TRANSFERRED" and r4.recordState == "RELEASED" and rec(rawget(s4.parts.Engine, "MinidoracatVehicleManager").oid).ownerUser == "lbuyer5",
    "第一次讀名額失敗、重讀查到空位：轉成，不解除")
-- 買家唯一的付費名額在寬限：不能拿來綁，解除
local B6 = player("lbuyer6", 1, 1)
O.mapSet("quotaOverrides", "lbuyer6", 0)
-- 重判只能再讀一次權益：重判讀第二次就失敗（拆成兩次查詢的寫法，不論先讀哪個都會被讀數抓到）
local n6, after6, g6 = 0, nil, { usable = 1, rentals = { { id = "g", quantity = 1, state = "grace", graceUntil = nowMs + 86400000 } } }
ENT.lbuyer6 = function() n6 = n6 + 1; if after6 == nil or n6 <= after6 + 1 then return g6 end end
local cb0 = O.claimBlocked
O.claimBlocked = function(owner, ...)
    local a, b = cb0(owner, ...)
    if owner == "lbuyer6" and after6 == nil then after6 = n6 end
    return a, b
end
cars[5] = vehicle(235, 7635, 76035, "Base.CarNormal", 1, 1)
local r5 = rec(claim(BU, cars[5]).oid)
res, why = MinidoracatVehicleManagerAPI.transferStored(stored(5), B6, { mod = "PT" })
O.claimBlocked = cb0
check(res == "RELEASED" and why == "QUOTA_EXCEEDED" and r5.recordState == "RELEASED" and n6 - after6 == 1,
    "買家只有寬限中的付費名額：RELEASED, QUOTA_EXCEEDED；重判只讀一次權益")
RL.evaluate = ev0
MinidoracatEconomy = nil
end)();
(function()
    out("離線維護：副本試讀、雙記號、同名帳號與逐車核對")
    local function run(action, steam, missing, orphan)
        files["vm-maintenance.txt"] = { action, "\n", steam and "1" or "0", "\n", missing or "", "\n", orphan or "", "\n" }
        files["vm-maintenance.json"] = nil
        Ledger.instance.system.loadedWorldVersion = function() return 251 end
        local start = handlers.OnServerStarted
        start[#start]()
        local report = table.concat(files["vm-maintenance.json"])
        return report:find('"ok": true', 1, true) ~= nil
    end
    for _, steam in ipairs({ true, false }) do
        boot()
        O.ready()
        local v = vehicle(10, 111, 8111, "Base.CarNormal", 1, 1)
        local r = O.createRecord("owner", v, O.hostPart(v, nil))
        r.grants = { { user = "guest", bits = MVM.ACTIONS.DRIVE } }
        r.factionShare, r.factionState, r.factionOwnerUser = true, "GRANTED", "leader"
        O.mapSet("pendingRebindByLegacyKey", 1001, { ownerUser = "waiting" })
        O.mapSet("quotaOverrides", "quota", 7)
        O.mapSet("guardOverrides", "guard", 2)
        O.mapSet("knownUsers", "known", true)
        O.mapSet("ownerActivity", "idle", { lastSuccessfulLoginAtMs = 1 })
        O.mapSet("rvStays", "stay", { x = 1, y = 2 })
        O.mapSet("identityBindings", "safe", { sid = 76561198000000000, src = "IMPORT" })
        GOS.save()
        local sn = gmd.MinidoracatVehicleManagerSentinel
        local meta = deepcopy(O.R.meta)
        local rev = meta.ledgerRevision
        meta.recovery, sn.recovery = "LEDGER_RECORDS_MISSING", "LEDGER_RECORDS_MISSING"
        dofile("scripts/vm_maintenance.lua")
        boot(meta, true, true)
        check(run("inspect", steam) and not O.ready() and sn.recovery and meta.recovery and sn.ledgerRevision == rev,
            "維護讀取不能建基準、解除鎖或放行日常維護")
        O.state().identityBindings.safe.reserved = "bad"
        check(run("inspect", steam) and table.concat(files["vm-maintenance.json"]):find("INVALID_RESERVATION", 1, true)
            and not run("verify", steam) and meta.recovery, "異常名單仍可檢視，不准解除復原鎖")
        O.state().identityBindings.safe.reserved = nil
        local emptyTail = deepcopy(meta)
        emptyTail.shardCount, emptyTail.sizes[2] = 2, { 0, 0 }
        boot(emptyTail, true, true)
        check(not run("verify", steam) and sn.recovery and emptyTail.recovery, "未存過的空尾片不能當成完整清冊")
        boot(meta, true, true)
        check(run("verify", steam) and not meta.recovery and not sn.recovery and meta.ledgerRevision == rev,
            "主機已核對完整時清兩記號、不推版次")
        sn.recordCount = 2
        boot(deepcopy(meta), true, true)
        check(run("inspect", steam) and table.concat(files["vm-maintenance.json"]):find("LEDGER_RECORDS_MISSING", 1, true),
            "只剩哨兵筆數差仍回報車籍損失")
        meta.recovery, sn.recovery = "LEDGER_RECORDS_MISSING", "LEDGER_RECORDS_MISSING"
        meta.shardCount, meta.sizes[2], meta.sizes[3] = 3, { 1, 0 }, { 0, 0 }
        boot(meta, true, true)
        check(not run("verify", steam) and not run("accept_loss", steam) and sn.recovery and meta.recovery,
            "缺片不能宣稱完整，也不能略過逐片確認")
        check(run("accept_loss", steam, "2,4") and not sn.recovery and not meta.recovery and sn.recordCount == 1
            and sn.ledgerRevision == rev + 1 and meta.ledgerRevision == rev + 1 and meta.sizes[2][1] == 0
            and meta.sizes[3][1] == 0 and meta.sizes[4][1] == 0 and meta.shardCount == 4,
            "已選缺片、未存空尾片、主檔外明選壞片按原號補回")
        local names = O.state().identityBindings
        check(names.safe.sid == 76561198000000000 and (not steam or
            (names.owner.reserved and names.guest.reserved and names.leader.reserved and names.waiting.reserved and names.quota.reserved
            and names.guard.reserved and names.known.reserved and names.idle.reserved and names.stay.reserved)) and (steam or not names.owner),
            "Steam 保留所有殘留關聯名稱，舊綁定與非 Steam 不變")
        GOS.save()
        O.maintenance = nil
        boot(deepcopy(meta), true, true)
        local p = player("owner", 1, 1)
        check(O.ready() and O.canUse(p, v, "DRIVE") == (not steam),
            "接受後同名帳號不可在 Steam 服認領，非 Steam 照常")
        local holds = O.state().recoveryOrphans
        holds.a, holds.b = true, true
        O.bump(nil)
        O.maintenance = true
        boot(deepcopy(O.R.meta), true, true)
        check(not run("orphan_release", steam, "", "absent") and run("orphan_release", steam, "", "b")
            and O.state().recoveryOrphans.a == true and O.state().recoveryOrphans.b == "release",
            "只准釋出待查清單中本案確認的車")
        O.maintenance = nil
        table.remove(handlers.OnServerStarted)
    end
end)();
(function() -- 新增的通知鍵要決定歸哪一類；不歸類（只在「全部」出現）的要列進 other（主 chunk 的 local 已滿，包成函式）
    local other = { IGUI_MVM_Notice_AdminReleased = true, IGUI_MVM_Notice_AdminDeleted = true }
    local n, bad = 0, {}
    for key in pairs(HARNESS_NOTICE_KEYS) do
        n = n + 1
        if MinidoracatVehicleManager.FleetUI.noticeKind(key) == "OTHER" and not other[key] then bad[#bad + 1] = key end
    end
    check(n >= 10 and #bad == 0, "紀錄分頁：整輪送出過的 " .. n .. " 種通知鍵都已歸類（未歸類：" .. table.concat(bad, ",") .. "）")
end)();
out("")
if failures > 0 then
    out(failures .. " 項失敗，" .. passes .. " 項通過")
    os.exit(1)
end
out("全部通過（" .. passes .. " 項）")
