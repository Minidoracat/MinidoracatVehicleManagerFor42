-- 只傳相對檔名。42.23 起各 MOD 的讀取依序找私有根、舊 Zomboid/Lua 根，寫入只到私有根；顯示的是寫入目的地。
require "MinidoracatVehicleManager_API"
local MVM = MinidoracatVehicleManager
local F = {}
MVM.Files = F

function F.display(path) return "Zomboid/mod_storage/minidoracatvehiclemanagerfor42/" .. path end

local function reader(path)
    local store = getModStorage()
    if not store then return nil, "unreadable" end
    local r = store:reader(path)
    if r then return r end
    if store:exists(path) == false then return nil, "missing" end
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
    local store = getModStorage()
    if not store then return false end
    local w
    if append then w = store:appender(path) else w = store:writer(path) end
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

-- readonly：只算出中斷前的內容，不寫主檔、備份與封存記號
local function recover(path, text, staged, parse, readonly)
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
            local why
            target, why = F.read(backup)
            if why == "unreadable" then return nil, why end
            if not target or target:sub(n + 1) ~= "\n" .. body then return nil end
        else
            target = text:sub(1, n) .. "\n" .. body
        end
        if target:sub(1, #text) ~= text or not parse(target, false) then return nil end
        if text ~= target and not readonly then
            if #text >= n and not F.write(backup, target) then return nil end
            if not F.write(path, target) then return nil end
        end
    elseif mode == "snapshot" then
        if n < -1 or n >= #body then return nil end
        target = body:sub(math.max(n, 0) + 1)
        local original = n == -1 and not text or n >= 0 and text == body:sub(1, n)
        if not original and not prefix(text, target) then return nil end
        if not parse(target, n == -1) then return nil end
        if text ~= target and not readonly and not F.write(path, target) then return nil end
    else
        return nil
    end
    if readonly or seal(path) then return target end
end

-- readLine 無法區分有無檔尾換行，下面都改讀原始字元；length 與 skip 都數 UTF-16 單位。
-- 追加前後：位置檔只寫 LF，跳過前段、不在每次追加時建整本字串。
local function checkTail(r, length, line)
    if checkedLine(r:skip(length)) ~= length or checkedLine(r:read()) ~= 10 then return false end
    if line and checkedLine(r:readLine()) ~= line then return false end
    return checkedLine(r:readLine()) == nil
end

-- CRLF 檔每行比正規化後的 length 多一個字：跳過 length 後逐字讀到底，看最後一個字
local function endsWithLine(r, length)
    if checkedLine(r:skip(length)) ~= length then return false end
    local last
    while true do
        local c = checkedLine(r:read())
        if c == -1 then return last == 10 end
        last = c
    end
end

local function isEmpty(r) return checkedLine(r:read()) == -1 end

local function probe(path, check, length, line)
    local opened, r = pcall(reader, path)
    if not opened or not r then return false, "unreadable" end
    local ok, matches = pcall(check, r, length, line)
    if pcall(r.close, r) and ok then return matches end
    return false, "unreadable"
end

-- 剛開副本就被強制關閉：副本一個位元組都沒有。開副本時主檔不是沒動過，就是已寫完並讀回核對（跨根復原後的封存）。
-- 沒有 fsync，整機斷電不保證這個順序，主檔可能少最後幾行：只給 F.load 的檔用，不給錢與復原證據。
local function untouched(path, text)
    if text then
        local whole, why = probe(path, endsWithLine, #text, nil)
        if not whole then return false, why end
    end
    return probe(path .. ".pending.txt", isEmpty, nil, nil)
end

-- emptyOk：副本是空的就核對主檔，完整或還沒建檔就不必停
local function resume(path, parse, readonly, emptyOk)
    local text, why = F.read(path)
    if why == "unreadable" then return nil, why end
    local staged, err = F.read(path .. ".pending.txt")
    if err == "unreadable" then return nil, err end
    if not staged or staged == "done" or sealed(staged) or staged:sub(-#END) ~= END then
        -- 本模組寫完候選並核對後才改主檔。可辨識的未完成寫入沒有承諾；不明副本仍停寫。
        if staged and staged ~= "done" and not sealed(staged) then
            local mode = staged:match("^([a-z]+)")
            if not mode or (mode ~= ("snapshot"):sub(1, #mode) and mode ~= ("append"):sub(1, #mode)) then
                local fresh, unread
                if emptyOk and staged == "" then fresh, unread = untouched(path, text) end
                if not fresh then return nil, unread or "incomplete backup" end
            end
        end
        -- 舊版車名與帳號可以含字面 U+FFFD，只有檔尾出現才是截斷訊號。
        if text and text:sub(-#REPLACEMENT) == REPLACEMENT then return nil, "invalid encoding" end
        return text, why
    end
    local target, unread = recover(path, text, staged, parse, readonly)
    if not target then return nil, unread or "recovery failed" end
    return target, "recovered"
end

-- 名額設定（跟錢有關）與復原證據用這個：空副本照停，等服主處理
function F.resume(path, parse) return resume(path, parse, false, false) end
-- 內容同 resume，但一個檔都不寫：給不屬於自己的檔用
function F.peek(path, parse) return resume(path, parse, true, false) end

-- 位置、通知、外觀
function F.load(path, parse)
    local text, why = resume(path, parse, false, true)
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

function F.append(path, line, length)
    if not probe(path, checkTail, length, nil) then return nil end
    local pending = path .. ".pending.txt"
    if not F.write(pending, "append\t" .. length .. "\n" .. line .. END) then return false end
    local ok, wrote = pcall(write, path, line, true)
    if not ok or not wrote then return false end
    return probe(path, checkTail, length, line) and seal(path)
end
