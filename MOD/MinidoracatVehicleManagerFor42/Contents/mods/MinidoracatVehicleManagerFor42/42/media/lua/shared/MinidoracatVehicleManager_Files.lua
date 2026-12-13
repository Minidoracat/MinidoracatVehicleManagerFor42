-- 只傳相對檔名。新版各 MOD 的讀取有舊檔退路，寫入沒有；顯示的是寫入目的地。
require "MinidoracatVehicleManager_API"
local MVM = MinidoracatVehicleManager
local F = {}
MVM.Files = F

function F.display(path)
    if getModStorage ~= nil then return "Zomboid/mod_storage/minidoracatvehiclemanagerfor42/" .. path end
    -- compat-4222: 穩定後刪 Lua 顯示根，保留 MOD 私有根。
    return "Zomboid/Lua/" .. path
end

local function reader(path)
    if getModStorage ~= nil then
        local store = getModStorage()
        if not store then return nil, "unreadable" end
        local r = store:reader(path)
        if r then return r end
        if store:exists(path) == false then return nil, "missing" end
    -- compat-4222: 穩定後刪全域 reader／exists，保留私有根讀取和三態判斷。
    else
        local r = getFileReader(path, false)
        if r then return r end
        if cacheFileExists(path) == false then return nil, "missing" end
    end
    return nil, "unreadable"
end

-- Java 正常 EOF 回一個 nil，反射呼叫中斷卻沒有回值。不能把讀到一半當成完整檔。
local function checkedLine(...)
    if select("#", ...) ~= 1 then error("read interrupted") end
    return ...
end

local function readAll(r)
    local lines = {}
    while true do
        local line = checkedLine(r:readLine())
        if line == nil then return table.concat(lines, "\n", 1, #lines) end
        lines[#lines + 1] = line
    end
end

-- 正規化換行，不含檔尾換行。只有明確不存在才可以用預設值建檔。
function F.read(path)
    local opened, r, why = pcall(reader, path)
    if not opened then return nil, "unreadable" end
    if not r then return nil, why end
    local ok, text = pcall(readAll, r)
    local closed = pcall(r.close, r)
    if ok and closed then return text end
    return nil, "unreadable"
end

local function write(path, text, append)
    local w
    if getModStorage ~= nil then
        local store = getModStorage()
        if not store then return false end
        if append then w = store:appender(path) else w = store:writer(path) end
    -- compat-4222: 穩定後刪全域 writer，保留私有根與關檔後核對。
    else
        w = getFileWriter(path, true, append)
    end
    if not w then return false end
    local ok = pcall(w.write, w, text .. "\n")
    w:close()
    return ok
end

-- PrintWriter 會吞掉 I/O 錯誤。衍生輸出可直接替換，歷史資料用下面的 save。
function F.write(path, text)
    local ok, wrote = pcall(write, path, text, false)
    return ok and wrote and F.read(path) == text
end

function F.lines(text)
    local start = 1
    return function()
        if start > #text + 1 then return nil end
        local stop = text:find("\n", start, true) or #text + 1
        local line = text:sub(start, stop - 1)
        start = stop + 1
        return line
    end
end

-- InputStreamReader 遇到檔尾半個 UTF-8 字元會留下 U+FFFD。只接受最後一字，且目標該處確實是多位元字元。
local REPLACEMENT = utf8 and utf8.char and utf8.char(65533) or string.char(65533)
F.REPLACEMENT = REPLACEMENT
local function prefix(text, target)
    if not text then return false end
    if target:sub(1, #text) == text then return true end
    local n = #text - #REPLACEMENT
    return n >= 0 and text:sub(n + 1) == REPLACEMENT and n < #target and target:byte(n + 1) >= 128
        and text:sub(1, n) == target:sub(1, n)
end

-- 單一寫入者的快照。已完成時，只能接續原檔或本次寫到一半的前綴。
local END = "\n!complete"
-- 收尾只追加一個字元；寫到一半仍有完整候選。舊根的候選已復原時新根只有標記。
local function sealed(text)
    return text and (text == "!" or text:sub(-#END - 2) == END .. "\n!" or text:sub(-#END - 1) == END .. "!")
end

local function seal(path)
    local pending = path .. ".pending.txt"
    local ok, wrote = pcall(write, pending, "!", true)
    return ok and wrote and sealed(F.read(pending))
end

local function recover(path, text, staged, parse)
    local stop = staged:find("\n", 1, true)
    local mode, n = staged:sub(1, stop - 1):match("^(%a+)\t(%-?%d+)$")
    n = tonumber(n)
    if not n then return nil end
    local body = staged:sub(stop + 1, -#END - 1)
    local target
    if mode == "append" then
        if not text or n < 1 then return nil end
        -- 復原期間可能再次斷電。保留原追加候選，另存整本後才動主檔，不能跨根只補尾。
        local backup = path .. ".restore.txt"
        if #text < n then
            target = F.read(backup)
            if not target or target:sub(n + 1) ~= "\n" .. body then return nil end
        else
            target = text:sub(1, n) .. "\n" .. body
        end
        if target:sub(1, #text) ~= text or not parse(target) then return nil end
        if text ~= target then
            if #text >= n and not F.write(backup, target) then return nil end
            if not F.write(path, target) then return nil end
        end
    elseif mode == "snapshot" then
        if n < -1 or n >= #body then return nil end
        target = body:sub(math.max(n, 0) + 1)
        local original = n == -1 and not text or n >= 0 and text == body:sub(1, n)
        if not original and not prefix(text, target) then return nil end
        if not parse(target, n == -1) or (text ~= target and not F.write(path, target)) then return nil end
    else
        return nil
    end
    if seal(path) then return target end
end

function F.resume(path, parse)
    local text, why = F.read(path)
    if why == "unreadable" then return nil, why end
    local staged, err = F.read(path .. ".pending.txt")
    if err == "unreadable" then return nil, err end
    if not staged or staged == "done" or sealed(staged) or staged:sub(-#END) ~= END then
        -- 本模組寫完候選並核對後才改主檔。可辨識的未完成寫入沒有承諾；不明副本仍停寫。
        if staged and staged ~= "done" and not sealed(staged) then
            local mode = staged:match("^([a-z]+)")
            if not mode or (mode ~= ("snapshot"):sub(1, #mode) and mode ~= ("append"):sub(1, #mode)) then
                return nil, "incomplete backup"
            end
        end
        -- 舊版車名與帳號可以含字面 U+FFFD，只有檔尾出現才是截斷訊號。
        if text and text:sub(-#REPLACEMENT) == REPLACEMENT then return nil, "invalid encoding" end
        return text, why
    end
    local target = recover(path, text, staged, parse)
    if not target then return nil, "recovery failed" end
    return target, "recovered"
end

function F.load(path, parse)
    local text, why = F.resume(path, parse)
    if not text and why ~= "missing" then return nil, why end
    local data, problem = parse(text)
    if not data then return nil, problem or "invalid data" end
    return data, text
end

function F.stage(path, text, previous)
    local staged = "snapshot\t" .. tostring(previous and #previous or -1) .. "\n" .. (previous or "") .. text .. END
    return F.write(path .. ".pending.txt", staged)
end

function F.finish(path, text)
    return F.write(path, text) and seal(path)
end

function F.save(path, text, previous)
    return F.stage(path, text, previous) and F.finish(path, text)
end

-- readLine 無法區分有無檔尾 LF。位置檔只寫 ASCII＋LF；跳過前段，不在每次追加時建整本字串。
local function checkTail(r, length, line)
    if r:skip(length) ~= length or r:read() ~= 10 then return false end
    if line and checkedLine(r:readLine()) ~= line then return false end
    return checkedLine(r:readLine()) == nil
end

local function tailMatches(path, length, line)
    local opened, r = pcall(reader, path)
    if not opened or not r then return false end
    local ok, matches = pcall(checkTail, r, length, line)
    return pcall(r.close, r) and ok and matches
end

function F.append(path, line, length)
    if not tailMatches(path, length, nil) then return nil end
    local pending = path .. ".pending.txt"
    if not F.write(pending, "append\t" .. length .. "\n" .. line .. END) then return false end
    local ok, wrote = pcall(write, path, line, true)
    if not ok or not wrote then return false end
    return tailMatches(path, length, line) and seal(path)
end
