-- /sys/modules/tty/init.lua | Virtual TTY Multiplexer v0.2.9 (Owned Input Routing)
local sys = ...
local rawTerm = sys.hal.term()
local myPid = sys.proc.self().pid
local K = sys.keys
local SIGINT = sys.signals.SIGINT

local inputPolicyOK, TTYInputPolicy = pcall(sys.lib.require, "tty_input_policy")
if not inputPolicyOK or type(TTYInputPolicy) ~= "table"
    or TTYInputPolicy.apiVersion ~= 1
    or type(TTYInputPolicy.resolveSwitchTarget) ~= "function"
    or type(TTYInputPolicy.isInterruptChord) ~= "function"
    or type(TTYInputPolicy.isTerminateChord) ~= "function"
    or type(TTYInputPolicy.isReservedChord) ~= "function" then
    error("TTY input policy is unavailable: " .. tostring(TTYInputPolicy))
end

local inputStateModuleOK, TTYInputState = pcall(sys.lib.require, "tty_input_state")
if not inputStateModuleOK or type(TTYInputState) ~= "table"
    or TTYInputState.apiVersion ~= 1 or type(TTYInputState.create) ~= "function" then
    error("TTY input state module is unavailable: " .. tostring(TTYInputState))
end
local inputState, inputStateErr = TTYInputState.create(K)
if not inputState then
    error("TTY input state initialization failed: " .. tostring(inputStateErr))
end
for _, methodName in ipairs({
    "beginEvent", "keyDown", "bindKeyRoute", "keyUp", "noteCharacterInput",
    "notePaste", "getModifiers", "metadataForKey", "metadataForChar",
}) do
    if type(inputState[methodName]) ~= "function" then
        error("TTY input state API is missing method '" .. methodName .. "'")
    end
end

local NUM_TTYS = 4
local HISTORY_MAX = 100
local isColor = rawTerm.isColor()
local W, H = rawTerm.getSize()
local VIEW_H = math.max(1, H - 1)

local activeId = 1
local ttys = {}
local tabBounds = {}

local function validHex(col, fallback)
    if type(col) == "string" and #col == 1 and col:match("^[0-9a-fA-F]$") then
        return col:lower()
    end
    return fallback
end

local function blankRow(w, fg, bg)
    return {
        text = string.rep(" ", w),
        fg   = string.rep(fg or "0", w),
        bg   = string.rep(bg or "f", w),
    }
end

local function normalizeRow(row, w)
    if #row.text < w then
        local pad = w - #row.text
        row.text = row.text .. string.rep(" ", pad)
        row.fg   = row.fg   .. string.rep("0", pad)
        row.bg   = row.bg   .. string.rep("f", pad)
    elseif #row.text > w then
        row.text = row.text:sub(1, w)
        row.fg   = row.fg:sub(1, w)
        row.bg   = row.bg:sub(1, w)
    end
end

local function createTTY(id)
    local lines = {}
    for y = 1, VIEW_H do lines[y] = blankRow(W, "0", "f") end
    return {
        id = id,
        lines = lines,
        cx = 1, cy = 1,
        fg = "0", bg = "f",
        cursorBlink = true,
        sessionPid = nil,
        fgPid = nil,
        fgGroup = {},
        groupOwnerPid = nil,
        savedScreen = nil,
    }
end

for i = 1, NUM_TTYS do ttys[i] = createTTY(i) end

local function renderStatusBar()
    local prefix = " NyxOS | "
    local parts = { prefix }
    local col = #prefix + 1
    tabBounds = {}

    for i = 1, NUM_TTYS do
        local label = (i == activeId) and ("[tty" .. i .. "]") or (" tty" .. i .. " ")
        tabBounds[i] = { x1 = col, x2 = col + #label - 1 }
        parts[#parts + 1] = label
        col = col + #label
        if i < NUM_TTYS then
            parts[#parts + 1] = " "
            col = col + 1
        end
    end

    local left = table.concat(parts)
    local right = "F5-F8/Click "
    local pad = math.max(0, W - #left - #right)
    local bar = (left .. string.rep(" ", pad) .. right):sub(1, W)
    if #bar < W then bar = bar .. string.rep(" ", W - #bar) end

    local barBg = isColor and "b" or "7"
    rawTerm.setCursorPos(1, 1)
    rawTerm.blit(bar, string.rep("0", W), string.rep(barBg, W))
end

local function renderLine(tty, y)
    if tty.id ~= activeId or y < 1 or y > VIEW_H then return end
    local r = tty.lines[y]
    if not r then return end
    normalizeRow(r, W)
    rawTerm.setCursorPos(1, y + 1)
    rawTerm.blit(r.text, r.fg, r.bg)
end

local function syncCursor()
    local tty = ttys[activeId]
    rawTerm.setCursorBlink(tty.cursorBlink)
    rawTerm.setTextColor(1)
    rawTerm.setCursorPos(
        math.max(1, math.min(W, tty.cx)),
        math.max(1, math.min(VIEW_H, tty.cy)) + 1
    )
end

local function renderFull()
    renderStatusBar()
    local tty = ttys[activeId]
    for y = 1, VIEW_H do renderLine(tty, y) end
    syncCursor()
end

local function notifyResizeAll()
    local notified = {}
    for i = 1, NUM_TTYS do
        local fg = ttys[i].fgPid
        if fg and not notified[fg] then
            notified[fg] = true
            sys.ipc.send(fg, "tty.input", { ev = "term_resize", p1 = W, p2 = VIEW_H })
        end
    end
end

local function switchTTY(targetId)
    if targetId >= 1 and targetId <= NUM_TTYS and targetId ~= activeId then
        activeId = targetId
        renderFull()
        notifyResizeAll()
    end
end

local function scrollUpBuffer(tty)
    table.remove(tty.lines, 1)
    tty.lines[VIEW_H] = blankRow(W, tty.fg, tty.bg)
    tty.cy = VIEW_H
end

local function writeRaw(tty, str, fg, bg)
    fg = validHex(fg, tty.fg)
    bg = validHex(bg, tty.bg)
    if not isColor then
        fg = (fg == "f") and "f" or "0"
        bg = (bg == "0") and "0" or "f"
    end

    str = tostring(str):gsub("\t", "    ")
    local dirty = {}
    local scrolled = false
    local pos, len = 1, #str

    while pos <= len do
        local ctrlPos = str:find("[\r\n]", pos)
        local segEnd = ctrlPos and (ctrlPos - 1) or len

        if segEnd >= pos then
            local seg = str:sub(pos, segEnd):gsub("%c", " ")
            local sPos, sLen = 1, #seg
            while sPos <= sLen do
                if tty.cx > W then
                    tty.cx = 1
                    tty.cy = tty.cy + 1
                    if tty.cy > VIEW_H then
                        scrollUpBuffer(tty)
                        scrolled = true
                    end
                end
                local avail = W - tty.cx + 1
                local take = math.min(avail, sLen - sPos + 1)
                local piece = seg:sub(sPos, sPos + take - 1)
                local row = tty.lines[tty.cy]
                if row then
                    normalizeRow(row, W)
                    local x = tty.cx
                    row.text = row.text:sub(1, x - 1) .. piece .. row.text:sub(x + take)
                    row.fg   = row.fg:sub(1, x - 1) .. string.rep(fg, take) .. row.fg:sub(x + take)
                    row.bg   = row.bg:sub(1, x - 1) .. string.rep(bg, take) .. row.bg:sub(x + take)
                    tty.cx = x + take
                    dirty[tty.cy] = true
                end
                sPos = sPos + take
            end
        end

        if ctrlPos then
            local ch = str:sub(ctrlPos, ctrlPos)
            if ch == "\n" then
                tty.cx = 1
                tty.cy = tty.cy + 1
                if tty.cy > VIEW_H then
                    scrollUpBuffer(tty)
                    scrolled = true
                end
            elseif ch == "\r" then
                tty.cx = 1
            end
            pos = ctrlPos + 1
        else
            break
        end
    end

    if tty.id == activeId then
        if scrolled then
            renderFull()
        else
            for y in pairs(dirty) do renderLine(tty, y) end
            syncCursor()
        end
    end
end

local function detectSwitchKey(p1)
    local modifiers = inputState:getModifiers()
    return TTYInputPolicy.resolveSwitchTarget(
        K, p1, modifiers.ctrl, modifiers.alt)
end

local function canControlTTY(tty)
    local caller = sys.proc.currentPid()
    if caller == myPid then return true, false end
    if tty.sessionPid and sys.proc.isAlive(tty.sessionPid) then
        return caller == tty.sessionPid, false
    end
    if sys.proc.currentTty() == tty.id then
        return true, true
    end
    return false, false
end

local function canUseAltScreen(tty)
    local caller = sys.proc.currentPid()
    if caller == myPid then return true end
    if tty.fgPid and caller == tty.fgPid then return true end
    if tty.sessionPid and caller == tty.sessionPid then return true end
    return false
end

local function canAccessTTY(tty)
    local caller = sys.proc.currentPid()
    if caller == myPid then return true end

    if tty.fgPid and caller == tty.fgPid then return true end
    if type(tty.fgGroup) == "table" then
        for i = 1, #tty.fgGroup do
            if tty.fgGroup[i] == caller then return true end
        end
    end

    if tty.sessionPid and sys.proc.isAlive(tty.sessionPid) and caller == tty.sessionPid then
        return true
    end
    return false
end

local HEX_LUT = {
    ["0"]="0", ["1"]="1", ["2"]="2", ["3"]="3", ["4"]="4", ["5"]="5", ["6"]="6", ["7"]="7",
    ["8"]="8", ["9"]="9", ["a"]="a", ["b"]="b", ["c"]="c", ["d"]="d", ["e"]="e", ["f"]="f",
    ["A"]="a", ["B"]="b", ["C"]="c", ["D"]="d", ["E"]="e", ["F"]="f",
}

local function sanitizeHexStr(s, w, fallback)
    s = tostring(s or "")
    if isColor and #s == w and s:match("^[0-9a-f]+$") then
        return s
    end
    local out = {}
    for i = 1, w do
        local ch = (i <= #s) and HEX_LUT[s:sub(i, i)] or fallback
        if not ch then ch = fallback end
        if not isColor then
            if fallback == "f" then
                ch = (ch == "0" or ch == "8" or ch == "7") and "0" or "f"
            else
                ch = (ch == "f") and "f" or "0"
            end
        end
        out[i] = ch
    end
    return table.concat(out)
end

local function sendSigIntActive()
    local tty = ttys[activeId]
    local sent = {}
    if type(tty.fgGroup) == "table" and #tty.fgGroup > 0 then
        for i = 1, #tty.fgGroup do
            local pid = tty.fgGroup[i]
            if pid and not sent[pid] then
                sent[pid] = true
                sys.proc.signal(pid, SIGINT)
            end
        end
    elseif tty.fgPid then
        sys.proc.signal(tty.fgPid, SIGINT)
    end
end

local ttyPolicyOK, TTYPolicy = pcall(sys.lib.require, "tty_policy")
if not ttyPolicyOK or type(TTYPolicy) ~= "table"
    or type(TTYPolicy.normalizeForegroundGroup) ~= "function" then
    error("TTY foreground policy is unavailable: " .. tostring(TTYPolicy))
end

local function isValidTTYId(id)
    return type(id) == "number" and id == id
        and id ~= math.huge and id ~= -math.huge
        and id % 1 == 0 and id >= 1 and id <= 4
end

local ttyAPI
ttyAPI = {
    attach = function(id, pid, groupPids)
        if not isValidTTYId(id) then return false, "Invalid TTY id" end
        local tty = ttys[id]
        if not tty then return false, "Invalid TTY" end
        if type(pid) ~= "number" or pid % 1 ~= 0 or pid < 1 then
            return false, "Invalid foreground PID"
        end
        local mayControl, adoptSession = canControlTTY(tty)
        if not mayControl then
            return false, "Permission denied: not TTY session leader"
        end

        local caller = sys.proc.currentPid()
        local group, groupErr = TTYPolicy.normalizeForegroundGroup({
            ttyId = id,
            callerPid = caller,
            foregroundPid = pid,
            groupPids = groupPids,
            currentTty = sys.proc.currentTty(),
            isDirectChild = sys.proc.isDirectChild,
            maxGroupSize = 64,
        })
        if not group then return false, groupErr end

        if adoptSession then tty.sessionPid = caller end
        tty.fgPid = pid
        tty.fgGroup = group
        if caller == tty.sessionPid then
            tty.groupOwnerPid = pid
        end
        return true
    end,

    attachChild = function(id, pid)
        if not isValidTTYId(id) then return false, "Invalid TTY id" end
        local tty = ttys[id]
        if not tty then return false, "Invalid TTY" end

        local caller = sys.proc.currentPid()
        if caller ~= tty.groupOwnerPid then
            return false, "Permission denied: not foreground group owner"
        end
        if sys.proc.currentTty() ~= id then
            return false, "Permission denied: foreground owner belongs to another TTY"
        end
        if type(pid) ~= "number" or pid % 1 ~= 0 or pid < 1 then
            return false, "Invalid foreground PID"
        end

        if pid ~= caller then
            local isDirectChild, childErr = sys.proc.isDirectChild(pid, id)
            if not isDirectChild then
                return false, childErr or "Foreground target must be a direct child on this TTY"
            end
        end

        tty.fgPid = pid
        if pid == caller then
            tty.fgGroup = { caller }
        else
            tty.fgGroup = { caller, pid }
        end
        if tty.id == activeId then
            renderFull()
        end
        return true
    end,
    getSize = function() return W, VIEW_H end,
    isColor = function() return isColor end,
    enterAltScreen = function(id)
        local tty = ttys[id]
        if not tty then return false, "Invalid TTY" end
        if not canUseAltScreen(tty) then return false, "Permission denied" end
        if not tty.savedScreen then
            local savedLines = {}
            for y = 1, #tty.lines do
                local r = tty.lines[y]
                savedLines[y] = { text = r.text, fg = r.fg, bg = r.bg }
            end
            tty.savedScreen = {
                lines = savedLines,
                cx = tty.cx, cy = tty.cy,
                fg = tty.fg, bg = tty.bg,
                cursorBlink = tty.cursorBlink,
            }
        end
        tty.lines = {}
        for y = 1, VIEW_H do tty.lines[y] = blankRow(W, "0", "f") end
        tty.cx, tty.cy = 1, 1
        if tty.id == activeId then renderFull() end
        return true
    end,
    leaveAltScreen = function(id)
        local tty = ttys[id]
        if not tty or not tty.savedScreen then return false end
        if not canUseAltScreen(tty) then return false, "Permission denied" end
        local sv = tty.savedScreen
        tty.savedScreen = nil
        tty.lines = {}
        for y = 1, VIEW_H do
            tty.lines[y] = sv.lines[y] or blankRow(W, "0", "f")
            normalizeRow(tty.lines[y], W)
        end
        tty.cx = math.max(1, math.min(W, sv.cx or 1))
        tty.cy = math.max(1, math.min(VIEW_H, sv.cy or 1))
        tty.fg = sv.fg or "0"
        tty.bg = sv.bg or "f"
        tty.cursorBlink = sv.cursorBlink ~= false
        if tty.id == activeId then renderFull() end
        return true
    end,
    blitRow = function(id, y, text, fg, bg)
        local tty = ttys[id]
        if not tty or type(y) ~= "number" or y < 1 or y > VIEW_H then return false end
        if not canAccessTTY(tty) then return false, "Permission denied" end
        local raw = tostring(text or ""):gsub("[%c]", " ")
        if #raw < W then
            raw = raw .. string.rep(" ", W - #raw)
        elseif #raw > W then
            raw = raw:sub(1, W)
        end
        local fgStr = sanitizeHexStr(fg, W, "0")
        local bgStr = sanitizeHexStr(bg, W, "f")
        tty.lines[y] = { text = raw, fg = fgStr, bg = bgStr }
        if tty.id == activeId then renderLine(tty, y) end
        return true
    end,
    setCursorBlink = function(id, blink)
        local tty = ttys[id]
        if not tty then return false, "Invalid TTY" end
        if not canAccessTTY(tty) then return false, "Permission denied" end
        tty.cursorBlink = blink and true or false
        if id == activeId then syncCursor() end
        return true
    end,
    clear = function(id)
        local tty = ttys[id]
        if not tty then return false, "Invalid TTY" end
        if not canAccessTTY(tty) then return false, "Permission denied" end
        for y = 1, VIEW_H do tty.lines[y] = blankRow(W, "0", "f") end
        tty.cx, tty.cy = 1, 1
        if tty.id == activeId then renderFull() end
        return true
    end,
    setCursor = function(id, x, y)
        local tty = ttys[id]
        if not tty then return false, "Invalid TTY" end
        if not canAccessTTY(tty) then return false, "Permission denied" end
        tty.cx = math.max(1, math.min(W, x))
        tty.cy = math.max(1, math.min(VIEW_H, y))
        if tty.id == activeId then syncCursor() end
        return true
    end,
    getCursor = function(id)
        local tty = ttys[id]
        if not tty then return 1, 1 end
        return tty.cx, tty.cy
    end,
    write = function(id, str, fg, bg)
        local tty = ttys[id]
        if not tty then return false, "Invalid TTY" end
        if not canAccessTTY(tty) then return false, "Permission denied" end
        writeRaw(tty, str, fg, bg)
        return true
    end,
    writeln = function(id, str, fg, bg)
        local tty = ttys[id]
        if not tty then return false, "Invalid TTY" end
        if not canAccessTTY(tty) then return false, "Permission denied" end
        writeRaw(tty, tostring(str or "") .. "\n", fg, bg)
        return true
    end,
    createOutputStream = function(id, defaultFg)
        local tty = ttys[id]
        if not tty then return nil, "Invalid TTY" end
        if not canAccessTTY(tty) then return nil, "Permission denied" end
        return {
            isTTY = true,
            write = function(str, col)
                local t = ttys[id]
                if not t or not canAccessTTY(t) then return false, "Permission denied" end
                writeRaw(t, str, col or defaultFg or "0", "f")
                return true
            end,
            writeLine = function(str, col)
                local t = ttys[id]
                if not t or not canAccessTTY(t) then return false, "Permission denied" end
                writeRaw(t, tostring(str or "") .. "\n", col or defaultFg or "0", "f")
                return true
            end,
            close = function() return true end,
        }
    end,
    readLine = function(id, procSys, history, onOtherMsg, completer, idlePollIntervalProvider)
        local tty = ttys[id]
        if not tty then return nil, "invalid_tty" end
        if not canAccessTTY(tty) then return nil, "permission_denied" end
        if tty.cx > W then
            writeRaw(tty, "\n", "0", "f")
        end

        local buf = ""
        local pos = 0
        local histIdx = history and (#history + 1) or 1
        local startX, startY = tty.cx, tty.cy
        local endKeyCode = K["end"] or K.endKey
        local lastTabKey = nil
        local promptText, promptFg, promptBg = "", "", ""
        if startX > 1 and tty.lines[startY] then
            local pRow = tty.lines[startY]
            normalizeRow(pRow, W)
            promptText = pRow.text:sub(1, startX - 1)
            promptFg   = pRow.fg:sub(1, startX - 1)
            promptBg   = pRow.bg:sub(1, startX - 1)
        end

        local function getMaxInput()
            return math.min(512, math.max(W, (VIEW_H - 1) * W))
        end

        local function offsetToPos(off)
            local absPos = (startX - 1) + off
            return (absPos % W) + 1, startY + math.floor(absPos / W)
        end

        local function sanitizeSegment(s)
            return (s:gsub("%c", " "))
        end

        local function redrawInput(oldLen)
            startX = math.max(1, math.min(W, startX))
            startY = math.max(1, math.min(VIEW_H, startY))

            local curLen = #buf
            local neededLastRow = startY + math.floor(((startX - 1) + math.max(curLen, pos)) / W)
            local scrolled = false
            if neededLastRow > VIEW_H then
                local delta = neededLastRow - VIEW_H
                for _ = 1, delta do
                    scrollUpBuffer(tty)
                end
                startY = math.max(1, startY - delta)
                scrolled = true
            end

            local totalCells = math.max(curLen, oldLen or 0)
            local dirty = {}
            local off = 0
            while off < totalCells do
                local x, y = offsetToPos(off)
                local take = math.min(W - x + 1, totalCells - off)
                local seg
                if off < curLen then
                    local bufTake = math.min(take, curLen - off)
                    local rawSeg = sanitizeSegment(buf:sub(off + 1, off + bufTake))
                    seg = rawSeg .. string.rep(" ", take - bufTake)
                else
                    seg = string.rep(" ", take)
                end

                local row = tty.lines[y]
                if row then
                    normalizeRow(row, W)
                    row.text = row.text:sub(1, x - 1) .. seg .. row.text:sub(x + take)
                    row.fg   = row.fg:sub(1, x - 1) .. string.rep("0", take) .. row.fg:sub(x + take)
                    row.bg   = row.bg:sub(1, x - 1) .. string.rep("f", take) .. row.bg:sub(x + take)
                    dirty[y] = true
                end
                off = off + take
            end

            local cx, cy = offsetToPos(pos)
            tty.cx = math.max(1, math.min(W, cx))
            tty.cy = math.max(1, math.min(VIEW_H, cy))

            if tty.id == activeId then
                if scrolled then
                    renderFull()
                else
                    for y in pairs(dirty) do renderLine(tty, y) end
                    syncCursor()
                end
            end
        end

        local function getIdlePollTimeout()
            if type(idlePollIntervalProvider) ~= "function" then return nil end
            local ok, interval = pcall(idlePollIntervalProvider)
            if not ok then return nil end
            interval = tonumber(interval)
            if not interval or interval ~= interval or interval <= 0
                or interval == math.huge then
                return nil
            end
            return math.max(0.1, math.min(interval, 10))
        end

        while true do
            local msg, recvErr = procSys.ipc.recv(getIdlePollTimeout())
            if not msg then
                if type(onOtherMsg) == "function" then
                    onOtherMsg(nil, recvErr)
                end
            elseif msg and msg.topic == "proc.signal" and msg.payload and msg.payload.signal == SIGINT then
                local ex, ey = offsetToPos(#buf)
                tty.cx = math.max(1, math.min(W, ex))
                tty.cy = math.max(1, math.min(VIEW_H, ey))
                writeRaw(tty, "^C\n", "e", "f")
                return nil, "sigint"
            elseif msg and msg.topic == "tty.ready" then
                return nil, "reattach"
            elseif msg and msg.topic == "tty.input" then
                local p = msg.payload
                local maxInput = getMaxInput()
                if p.ev == "term_resize" then
                    redrawInput(#buf)
                elseif p.ev == "char" then
                    lastTabKey = nil
                    if #buf < maxInput then
                        local old = #buf
                        buf = buf:sub(1, pos) .. p.p1 .. buf:sub(pos + 1)
                        pos = pos + 1
                        redrawInput(old)
                    end
                elseif p.ev == "paste" and type(p.p1) == "string" then
                    lastTabKey = nil
                    local clean = p.p1:gsub("[\r\n\t]", " ")
                    local room = maxInput - #buf
                    if room > 0 and #clean > 0 then
                        local ins = clean:sub(1, room)
                        local old = #buf
                        buf = buf:sub(1, pos) .. ins .. buf:sub(pos + 1)
                        pos = pos + #ins
                        redrawInput(old)
                    end
                elseif p.ev == "key" then
                    if p.p1 ~= K.tab then
                        lastTabKey = nil
                    end
                    if p.p1 == K.tab and type(completer) == "function" then
                        local okComp, repStart, matches, displayList = pcall(completer, buf, pos)
                        if okComp and type(matches) == "table" and #matches > 0 then
                            repStart = math.max(1, math.min(pos + 1, tonumber(repStart) or (pos + 1)))
                            local curTok = buf:sub(repStart, pos)
                            if #matches == 1 then
                                local repl = tostring(matches[1])
                                local prefix = buf:sub(1, repStart - 1)
                                local suffix = buf:sub(pos + 1)
                                local room = maxInput - (#prefix + #suffix)
                                if room > 0 then
                                    if #repl > room then repl = repl:sub(1, room) end
                                    local old = #buf
                                    buf = prefix .. repl .. suffix
                                    pos = #prefix + #repl
                                    redrawInput(old)
                                end
                                lastTabKey = nil
                            else
                                local lcp = tostring(matches[1])
                                for i = 2, #matches do
                                    local m = tostring(matches[i])
                                    local lim = math.min(#lcp, #m)
                                    local k = 0
                                    while k < lim and lcp:byte(k + 1) == m:byte(k + 1) do
                                        k = k + 1
                                    end
                                    lcp = lcp:sub(1, k)
                                    if #lcp == 0 then break end
                                end

                                if #lcp > #curTok then
                                    local prefix = buf:sub(1, repStart - 1)
                                    local suffix = buf:sub(pos + 1)
                                    local room = maxInput - (#prefix + #suffix)
                                    if room > 0 then
                                        if #lcp > room then lcp = lcp:sub(1, room) end
                                        local old = #buf
                                        buf = prefix .. lcp .. suffix
                                        pos = #prefix + #lcp
                                        redrawInput(old)
                                    end
                                    lastTabKey = nil
                                else
                                    local tabKey = buf .. "\0" .. tostring(pos)
                                    if lastTabKey == tabKey then
                                        lastTabKey = nil
                                        if #buf > 0 then
                                            local _, endY = offsetToPos(#buf - 1)
                                            tty.cx = 1
                                            tty.cy = math.max(1, math.min(VIEW_H, endY))
                                        else
                                            tty.cx = startX
                                            tty.cy = startY
                                        end
                                        writeRaw(tty, "\n", "0", "f")

                                        local labels = (type(displayList) == "table" and #displayList == #matches)
                                            and displayList or matches
                                        local maxShow = math.min(#labels, 24)
                                        local lineOut = ""
                                        for i = 1, maxShow do
                                            local item = tostring(labels[i])
                                            local sep = (#lineOut > 0) and "  " or ""
                                            if #lineOut > 0 and (#lineOut + #sep + #item) > W then
                                                writeRaw(tty, lineOut .. "\n", "8", "f")
                                                lineOut = item
                                            else
                                                lineOut = lineOut .. sep .. item
                                            end
                                        end
                                        if #labels > maxShow then
                                            local more = "... (+" .. tostring(#labels - maxShow) .. ")"
                                            if #lineOut > 0 and (#lineOut + 2 + #more) > W then
                                                writeRaw(tty, lineOut .. "\n", "8", "f")
                                                lineOut = more
                                            else
                                                lineOut = lineOut .. ((#lineOut > 0) and "  " or "") .. more
                                            end
                                        end
                                        if #lineOut > 0 then
                                            writeRaw(tty, lineOut .. "\n", "8", "f")
                                        end

                                        if #promptText > 0 then
                                            local pRow = tty.lines[tty.cy]
                                            if pRow then
                                                normalizeRow(pRow, W)
                                                local pLen = math.min(#promptText, W)
                                                pRow.text = promptText:sub(1, pLen) .. pRow.text:sub(pLen + 1)
                                                pRow.fg   = promptFg:sub(1, pLen)   .. pRow.fg:sub(pLen + 1)
                                                pRow.bg   = promptBg:sub(1, pLen)   .. pRow.bg:sub(pLen + 1)
                                                tty.cx = pLen + 1
                                                if tty.id == activeId then renderLine(tty, tty.cy) end
                                            end
                                        end
                                        if tty.cx > W then
                                            writeRaw(tty, "\n", "0", "f")
                                        end
                                        startX, startY = tty.cx, tty.cy
                                        redrawInput(0)
                                    else
                                        lastTabKey = tabKey
                                    end
                                end
                            end
                        end
                    elseif p.p1 == K.enter or p.p1 == K.numPadEnter then
                        if #buf > 0 then
                            local _, endY = offsetToPos(#buf - 1)
                            tty.cx = 1
                            tty.cy = math.max(1, math.min(VIEW_H, endY))
                        else
                            tty.cx = startX
                            tty.cy = startY
                        end
                        writeRaw(tty, "\n", "0", "f")
                        if history and #buf > 0 and history[#history] ~= buf then
                            history[#history + 1] = buf
                            while #history > HISTORY_MAX do
                                table.remove(history, 1)
                            end
                        end
                        return buf
                    elseif p.p1 == K.backspace and pos > 0 then
                        local old = #buf
                        buf = buf:sub(1, pos - 1) .. buf:sub(pos + 1)
                        pos = pos - 1
                        redrawInput(old)
                    elseif p.p1 == K.delete and pos < #buf then
                        local old = #buf
                        buf = buf:sub(1, pos) .. buf:sub(pos + 2)
                        redrawInput(old)
                    elseif p.p1 == K.left and pos > 0 then
                        pos = pos - 1
                        local cx, cy = offsetToPos(pos)
                        tty.cx, tty.cy = cx, cy
                        if tty.id == activeId then syncCursor() end
                    elseif p.p1 == K.right and pos < #buf then
                        pos = pos + 1
                        local cx, cy = offsetToPos(pos)
                        tty.cx, tty.cy = cx, cy
                        if tty.id == activeId then syncCursor() end
                    elseif p.p1 == K.home and pos > 0 then
                        pos = 0
                        local cx, cy = offsetToPos(pos)
                        tty.cx, tty.cy = cx, cy
                        if tty.id == activeId then syncCursor() end
                    elseif endKeyCode and p.p1 == endKeyCode and pos < #buf then
                        pos = #buf
                        local cx, cy = offsetToPos(pos)
                        tty.cx, tty.cy = cx, cy
                        if tty.id == activeId then syncCursor() end
                    elseif p.p1 == K.up and history and histIdx > 1 then
                        local old = #buf
                        histIdx = histIdx - 1
                        buf = (history[histIdx] or ""):sub(1, maxInput)
                        pos = #buf
                        redrawInput(old)
                    elseif p.p1 == K.down and history and histIdx <= #history then
                        local old = #buf
                        histIdx = histIdx + 1
                        buf = (history[histIdx] or ""):sub(1, maxInput)
                        pos = #buf
                        redrawInput(old)
                    end
                end
            elseif msg and type(onOtherMsg) == "function" then
                onOtherMsg(msg)
            end
        end
    end,
}

local registered, registerErr = sys.registry.register("tty", ttyAPI)
if not registered then
    error("TTY registry registration failed: " .. tostring(registerErr))
end
sys.ipc.publish("tty.ready", { owner = myPid })
renderFull()

while true do
    local ev, p1, p2, p3 = sys.proc.yield()
    local pairedChar = inputState:beginEvent(ev)

    if ev == "key" then
        local keyInfo, keyErr = inputState:keyDown(p1, p2)
        if keyInfo and keyInfo.kind == "key" then
            local modifiers = keyInfo.modifiers
            local switchTarget = detectSwitchKey(p1)
            local reserved, reservedReason = TTYInputPolicy.isReservedChord(
                K, p1, modifiers.ctrl, modifiers.alt)
            local fg = ttys[activeId].fgPid
            local route = inputState:bindKeyRoute(
                keyInfo, fg, reserved == true)

            if route then
                if reserved then
                    if not p2 then
                        if switchTarget then
                            switchTTY(switchTarget)
                        elseif reservedReason == "tty.signal.interrupt" then
                            sendSigIntActive()
                        end
                    end
                elseif not route.suppressed and route.targetPid then
                    local meta = inputState:metadataForKey(keyInfo)
                    sys.ipc.send(route.targetPid, "tty.input", {
                        ev = ev, p1 = p1, p2 = p2,
                        ctrl = modifiers.ctrl,
                        alt = modifiers.alt,
                        shift = modifiers.shift,
                        altGrCandidate = modifiers.altGrCandidate,
                        meta = meta,
                    })
                end
            end
        elseif not keyInfo and keyErr then
        end
    elseif ev == "key_up" then
        local release = inputState:keyUp(p1)
        if release and release.ctrlMenu then
            local fg = ttys[activeId].fgPid
            if fg then sys.ipc.send(fg, "tty.input", { ev = "ctrl_menu" }) end
        end
    elseif ev == "mouse_click" then
        if p3 == 1 then
            for i = 1, NUM_TTYS do
                local b = tabBounds[i]
                if b and p2 >= b.x1 and p2 <= b.x2 then
                    switchTTY(i)
                    break
                end
            end
        else
            local fg = ttys[activeId].fgPid
            if fg then
                sys.ipc.send(fg, "tty.input", { ev = ev, p1 = p1, p2 = p2, p3 = p3 - 1 })
            end
        end
    elseif ev == "mouse_scroll" then
        if type(p3) == "number" and p3 > 1 then
            local fg = ttys[activeId].fgPid
            if fg then
                sys.ipc.send(fg, "tty.input", { ev = ev, p1 = p1, p2 = p2, p3 = p3 - 1 })
            end
        end
    elseif ev == "char" then
        if type(p1) == "string" and #p1 > 0 then
            inputState:noteCharacterInput()
            if pairedChar then
                local targetPid = pairedChar.targetPid
                local suppressed = pairedChar.suppressed == true or targetPid == nil
                if not suppressed and targetPid then
                    local meta = inputState:metadataForChar(pairedChar)
                    local modifiers = meta.modifiers
                    sys.ipc.send(targetPid, "tty.input", {
                        ev = ev, p1 = p1, p2 = p2, p3 = p3,
                        ctrl = modifiers.ctrl,
                        alt = modifiers.alt,
                        shift = modifiers.shift,
                        altGrCandidate = modifiers.altGrCandidate,
                        meta = meta,
                    })
                end
            end
        end
    elseif ev == "paste" then
        if type(p1) == "string" then
            inputState:notePaste()
            local fg = ttys[activeId].fgPid
            if fg then
                local modifiers = inputState:getModifiers()
                sys.ipc.send(fg, "tty.input", {
                    ev = ev, p1 = p1, p2 = p2, p3 = p3,
                    ctrl = modifiers.ctrl,
                    alt = modifiers.alt,
                    shift = modifiers.shift,
                    altGrCandidate = modifiers.altGrCandidate,
                    meta = { version = 1, modifiers = modifiers },
                })
            end
        end
    elseif ev == "terminate" then
        sendSigIntActive()
    elseif ev == "term_resize" then
        W, H = rawTerm.getSize()
        VIEW_H = math.max(1, H - 1)
        for i = 1, NUM_TTYS do
            local t = ttys[i]
            for y = 1, VIEW_H do
                t.lines[y] = t.lines[y] or blankRow(W, "0", "f")
                normalizeRow(t.lines[y], W)
            end
            while #t.lines > VIEW_H do table.remove(t.lines) end
            t.cx = math.min(W, t.cx)
            t.cy = math.min(VIEW_H, t.cy)
        end
        renderFull()
        notifyResizeAll()
    end
end
