-- /bin/edit.lua | NyxOS TUI Code Editor v2.5 
local sys, arg1, arg2 = ...
local me = sys.proc.self()
local ttyId = me.tty or 1
local K = sys.keys
local keymapLoaded, keymapLibrary = pcall(sys.lib.require, "keymap")
if not keymapLoaded or type(keymapLibrary) ~= "table" or keymapLibrary.apiVersion ~= 1
    or type(keymapLibrary.create) ~= "function" then
    sys.io.err("edit: shared keymap engine unavailable: " .. tostring(keymapLibrary))
    sys.proc.exit(1)
    return
end
local SIGINT = sys.signals.SIGINT

local tty = sys.registry.get("tty")
if not tty then
    sys.io.err("edit: TTY service unavailable")
    sys.proc.exit(1)
    return
end

local EDITOR_UI_OPTIONS = {
    theme = "nyx-dark",
    themeOverrides = {
        headerForeground = "0", headerBackground = "7",
        footerForeground = "0", footerBackground = "7",
        dialogForeground = "0", dialogBackground = "f",
        dialogTitleForeground = "0", dialogTitleBackground = "7",
        borderForeground = "8", buttonForeground = "0", buttonBackground = "7",
        selectedForeground = "f", selectedBackground = "4",
        inputForeground = "0", inputBackground = "f",
    },
}

local function createEditorUI(ttyApi)
    if type(sys.lib) ~= "table" or type(sys.lib.require) ~= "function" then return nil end
    local loaded, library = pcall(sys.lib.require, "ui")
    if not loaded or type(library) ~= "table" or type(library.create) ~= "function" then
        return nil
    end
    local created, instance = pcall(library.create, ttyApi, ttyId, EDITOR_UI_OPTIONS)
    if not created or type(instance) ~= "table" then return nil end
    return instance
end

local sharedUi = createEditorUI(tty)

local rawTarget, initialLine = nil, 1
if type(arg1) == "string" and arg1:match("^%+%d+$") then
    initialLine = tonumber(arg1:sub(2)) or 1
    rawTarget = arg2
elseif type(arg1) == "string" then
    local p, ln = arg1:match("^(.-):(%d+)$")
    if p and #p > 0 and not sys.fs.exists(arg1) then
        rawTarget = p
        initialLine = tonumber(ln) or 1
    else
        rawTarget = arg1
    end
end

local filePath = rawTarget and sys.fs.resolve(rawTarget) or nil
if filePath and sys.fs.exists(filePath) and sys.fs.isDir(filePath) then
    sys.io.err("edit: cannot edit directory: " .. filePath)
    sys.proc.exit(1)
    return
end

local TAB_WIDTH    = 4
local UNDO_LIMIT   = 150
local HL_CACHE_MAX = 256

local editorKeymap, editorKeymapErr = keymapLibrary.create(K, {
    profile = "editor",
    contexts = { "editor" },
})
if not editorKeymap then
    sys.io.err("edit: keymap initialization failed: " .. tostring(editorKeymapErr))
    sys.proc.exit(1)
    return
end

local function pushEditorKeyContext(name, fallthrough)
    local token, err = editorKeymap:pushContext(name, { fallthrough = fallthrough == true })
    if not token then
        error("edit: cannot activate keymap context " .. tostring(name) .. ": " .. tostring(err), 2)
    end
    return token
end

local function popEditorKeyContext(token)
    local ok, err = editorKeymap:popContext(token)
    if not ok then
        error("edit: cannot restore keymap context: " .. tostring(err), 2)
    end
end

local function resolveEditorKey(input, shiftFallback)
    return editorKeymap:resolve(input, shiftFallback and { shiftFallback = true } or nil)
end

local function editorKeyHintsForActions(actionIds, separator, hints)
    local wanted, labels, seen = {}, {}, {}
    for index = 1, #actionIds do wanted[actionIds[index]] = true end
    hints = hints or editorKeymap:getHints()
    for index = 1, #hints do
        local hint = hints[index]
        if wanted[hint.action] and type(hint.label) == "string" and hint.label ~= "" then
            local normalized = hint.label:lower()
            if not seen[normalized] then
                seen[normalized] = true
                labels[#labels + 1] = hint.label
            end
        end
    end
    return table.concat(labels, separator or " or ")
end

local function editorKeyHintsForContext(contextName, actionIds, separator)
    local token = pushEditorKeyContext(contextName, false)
    local labels = editorKeyHintsForActions(actionIds, separator)
    popEditorKeyContext(token)
    return labels
end

local function editorKeyHintForAction(actionId, fallback)
    local labels = editorKeyHintsForActions({ actionId }, " or ")
    return labels ~= "" and labels or (fallback or "")
end

local function editorKeyCharacterForAction(actionId)
    for _, hint in ipairs(editorKeymap:getHints()) do
        if hint.action == actionId and type(hint.value) == "string" and #hint.value == 1 then
            return hint.value:upper()
        end
    end
    return nil
end

local LUA_KW = {
    ["and"]=true, ["break"]=true, ["do"]=true, ["else"]=true, ["elseif"]=true,
    ["end"]=true, ["false"]=true, ["for"]=true, ["function"]=true, ["goto"]=true,
    ["if"]=true, ["in"]=true, ["local"]=true, ["nil"]=true, ["not"]=true,
    ["or"]=true, ["repeat"]=true, ["return"]=true, ["then"]=true, ["true"]=true,
    ["until"]=true, ["while"]=true,
}

local LUA_BI = {
    ["assert"]=true, ["bit32"]=true, ["coroutine"]=true, ["error"]=true,
    ["getmetatable"]=true, ["ipairs"]=true, ["load"]=true, ["math"]=true,
    ["next"]=true, ["pairs"]=true, ["pcall"]=true, ["rawequal"]=true,
    ["rawget"]=true, ["rawlen"]=true, ["rawset"]=true, ["require"]=true,
    ["select"]=true, ["setmetatable"]=true, ["string"]=true, ["sys"]=true,
    ["table"]=true, ["tonumber"]=true, ["tostring"]=true, ["type"]=true,
    ["utf8"]=true, ["xpcall"]=true, ["_G"]=true, ["_HOST"]=true, ["_VERSION"]=true,
}

local MENU_ITEMS = {
    { id = "save",   label = "Save"   },
    { id = "saveas", label = "SaveAs" },
    { id = "find",   label = "Find"   },
    { id = "goto",   label = "Line"   },
    { id = "check",  label = "Check"  },
    { id = "wrap",   label = "Wrap"   },
    { id = "help",   label = "Help"   },
    { id = "quit",   label = "Exit"   },
}

local function queryIsColor()
    if tty and type(tty.isColor) == "function" then
        return tty.isColor() == true
    end
    return true
end

local W, H = tty.getSize()
local isColor = queryIsColor()
local enteredAlt = false
local screenCache = {}
local hlCache = {}
local hlCacheCount = 0
local barButtons = {}
local rowMap = {}

local state = {
    lines = { "" },
    cx = 1, cy = 1,
    desiredVisX = 1,
    scrollX = 0,
    scrollLine = 1,
    scrollSub = 0,
    bottomH = 1,
    wordWrap = true,
    dirty = false,
    readOnly = false,
    isLua = false,
    showLineNums = (W >= 30),
    menuOpen = false,
    menuIdx = 1,
    undoStack = {},
    redoStack = {},
    savedDepth = 0,
    clipboard = nil,
    lastSearch = "",
    statusMsg = nil,
    statusCol = "0",
    running = true,
}

local function invalidateScreen()
    screenCache = {}
end

local function setStatus(msg, col)
    state.statusMsg = msg
    state.statusCol = col or "0"
end

local editorMenuContextToken = nil
local function syncEditorMenuContext()
    if state.menuOpen and editorMenuContextToken == nil then
        editorMenuContextToken = pushEditorKeyContext("menu", false)
    elseif not state.menuOpen and editorMenuContextToken ~= nil then
        popEditorKeyContext(editorMenuContextToken)
        editorMenuContextToken = nil
    end
end

local function refreshFileMeta()
    state.isLua = (filePath ~= nil and filePath:lower():sub(-4) == ".lua")
    if filePath and sys.fs.isProtected and sys.fs.isProtected(filePath) then
        local hasFsSys = sys.proc.hasCap and sys.proc.hasCap(me.pid, "fs_sys")
        state.readOnly = not hasFsSys
    else
        state.readOnly = false
    end
end

local function ensureWritable()
    if not state.readOnly then return true end
    setStatus("Read-only! Use: sudo edit " .. tostring(filePath or ""), "e")
    return false
end

local function splitLines(str)
    str = str:gsub("\r\n", "\n"):gsub("\r", "\n")
    if #str == 0 then return { "" } end
    local out = {}
    local pos = 1
    while true do
        local nl = str:find("\n", pos, true)
        if nl then
            out[#out + 1] = str:sub(pos, nl - 1)
            pos = nl + 1
        else
            out[#out + 1] = str:sub(pos)
            break
        end
    end
    return out
end

local function loadFile(path)
    refreshFileMeta()
    state.undoStack = {}
    state.redoStack = {}
    state.savedDepth = 0
    state.dirty = false

    if not path then
        state.lines = { "" }
        setStatus("New file | Press Ctrl or click here for menu", "9")
        return
    end

    if not sys.fs.exists(path) then
        state.lines = { "" }
        if state.readOnly then
            setStatus("Read-only system path! Run: sudo edit " .. path, "4")
        else
            setStatus("New file: " .. path, "9")
        end
        return
    end

    local h, err = sys.fs.open(path, "r")
    if not h then
        state.lines = { "" }
        setStatus("Open error: " .. tostring(err), "e")
        return
    end
    local readOK, content, readErr = pcall(function() return h.readAll() end)
    local closeOK, closeResult, closeErr = pcall(function() return h.close() end)
    if not readOK or content == nil then
        state.lines = { "" }
        local detail = "Read error: " .. tostring(readOK and (readErr or "readAll returned nil") or content)
        if not closeOK or closeResult == false then
            detail = detail .. " | Close error: " .. tostring(closeOK and closeErr or closeResult)
        end
        setStatus(detail, "e")
        return
    end
    if not closeOK or closeResult == false then
        state.lines = { "" }
        setStatus("Close error: " .. tostring(closeOK and closeErr or closeResult), "e")
        return
    end
    content = content or ""

    state.lines = splitLines(content)
    if state.readOnly then
        setStatus("Read-only [RO] | Edit with: sudo edit " .. path, "4")
    else
        setStatus(string.format("Loaded %d lines (%dB)", #state.lines, #content), "5")
    end
end

local function saveFile(targetPath)
    local dest = targetPath or filePath
    if not dest or #dest == 0 then
        return false, "No file path"
    end
    local resolved = sys.fs.resolve(dest)
    if sys.fs.exists(resolved) and sys.fs.isDir(resolved) then
        return false, "Target is a directory"
    end

    local parentDir = resolved:match("^(.*)/[^/]+$")
    if parentDir and #parentDir > 0 and not sys.fs.exists(parentDir) then
        local mkOk, mkErr = sys.fs.makeDir(parentDir)
        if not mkOk then
            return false, tostring(mkErr or ("Cannot create " .. parentDir))
        end
    end

    local pid = (sys.proc.self and sys.proc.self().pid) or 0
    local tempPath = nil
    for i = 1, 64 do
        local candidate = resolved .. ".nyx-tmp-" .. tostring(pid) .. "-" .. tostring(i)
        if not sys.fs.exists(candidate) then
            tempPath = candidate
            break
        end
    end
    if not tempPath then
        return false, "Cannot allocate a temporary save path"
    end

    local h, err = sys.fs.open(tempPath, "w")
    if not h then
        return false, tostring(err or "Cannot open temporary file for writing")
    end

    local content = table.concat(state.lines, "\n")
    local writeOk, writeResult, writeErr = pcall(function() return h.write(content) end)
    local closeOk, closeResult, closeErr = pcall(function() return h.close() end)

    local failures = {}
    if not writeOk then
        failures[#failures + 1] = "write threw: " .. tostring(writeResult)
    elseif writeResult == false or (writeResult == nil and writeErr ~= nil) then
        failures[#failures + 1] = "write failed: " .. tostring(writeErr or "driver returned false")
    end
    if not closeOk then
        failures[#failures + 1] = "close threw: " .. tostring(closeResult)
    elseif closeResult == false or (closeResult == nil and closeErr ~= nil) then
        failures[#failures + 1] = "close failed: " .. tostring(closeErr or "driver returned false")
    end

    if #failures > 0 then
        local cleanupOk, cleanupResult, cleanupErr = pcall(sys.fs.delete, tempPath)
        local cleanupFailed = not cleanupOk or cleanupResult == false
            or (cleanupResult == nil and cleanupErr ~= nil)
        local cleanupFailure = cleanupFailed
            and ("; temporary-file cleanup failed: " .. tostring(cleanupOk and cleanupErr or cleanupResult))
            or ""
        return false, "Temporary save failed: " .. table.concat(failures, "; ") .. cleanupFailure
    end

    local replaceOk, replaceErr = sys.fs.replace(tempPath, resolved)
    if not replaceOk then
        pcall(sys.fs.delete, tempPath)
        return false, "Safe save failed: " .. tostring(replaceErr or "replacement is unsupported")
    end

    filePath = resolved
    state.savedDepth = #state.undoStack
    state.dirty = false
    refreshFileMeta()
    setStatus(string.format("Saved %d lines (%dB) -> %s", #state.lines, #content, filePath), "5")
    return true
end

local function getMaxBottomRows()
    return math.min(4, math.max(1, H - 3))
end

local function getViewH()
    return math.max(1, H - 1 - state.bottomH)
end

local function getGutterW()
    if not state.showLineNums or W < 16 then return 0 end
    return math.max(3, #tostring(#state.lines)) + 1
end

local function getTextW()
    return math.max(4, W - getGutterW())
end

local function colToVis(line, col)
    local vis = 1
    local limit = math.min(#line, math.max(0, col - 1))
    for i = 1, limit do
        if line:byte(i) == 9 then
            vis = vis + (TAB_WIDTH - ((vis - 1) % TAB_WIDTH))
        else
            vis = vis + 1
        end
    end
    return vis
end

local function lineVisLen(line)
    if not line:find("\t", 1, true) then return #line end
    return colToVis(line, #line + 1) - 1
end

local function visToCol(line, targetVis)
    local vis = 1
    for i = 1, #line do
        if vis >= targetVis then return i end
        local step = (line:byte(i) == 9) and (TAB_WIDTH - ((vis - 1) % TAB_WIDTH)) or 1
        if vis + step > targetVis then return i end
        vis = vis + step
    end
    return #line + 1
end

local function clampCursor()
    if #state.lines == 0 then state.lines[1] = "" end
    state.cy = math.max(1, math.min(#state.lines, state.cy))
    local line = state.lines[state.cy]
    state.cx = math.max(1, math.min(#line + 1, state.cx))
end

local function updateDesiredVisX()
    local visX = colToVis(state.lines[state.cy], state.cx)
    if state.wordWrap then
        local textW = getTextW()
        state.desiredVisX = ((visX - 1) % textW) + 1
    else
        state.desiredVisX = visX
    end
end

local function getCursorSubRow(textW)
    if not state.wordWrap then return 0 end
    local visX = colToVis(state.lines[state.cy], state.cx)
    return math.floor((visX - 1) / textW)
end

local function getLineVisRows(lineIdx, textW)
    if not state.wordWrap then return 1 end
    local line = state.lines[lineIdx]
    if not line then return 1 end
    local vlen = lineVisLen(line)
    local base = math.max(1, math.ceil(vlen / textW))
    if lineIdx == state.cy then
        local cSub = getCursorSubRow(textW)
        if cSub + 1 > base then
            base = cSub + 1
        end
    end
    return base
end

local function stepVisualPos(line, sub, delta, textW)
    local total = #state.lines
    line = math.max(1, math.min(total, line))
    local maxSub = getLineVisRows(line, textW) - 1
    sub = math.max(0, math.min(maxSub, sub))

    if delta > 0 then
        local rem = delta
        while rem > 0 do
            local rows = getLineVisRows(line, textW)
            local leftInLine = (rows - 1) - sub
            if rem <= leftInLine then
                sub = sub + rem
                rem = 0
            elseif line < total then
                rem = rem - (leftInLine + 1)
                line = line + 1
                sub = 0
            else
                sub = rows - 1
                break
            end
        end
    elseif delta < 0 then
        local rem = -delta
        while rem > 0 do
            if rem <= sub then
                sub = sub - rem
                rem = 0
            elseif line > 1 then
                rem = rem - (sub + 1)
                line = line - 1
                sub = getLineVisRows(line, textW) - 1
            else
                sub = 0
                break
            end
        end
    end
    return line, sub
end

local function ensureVisible()
    clampCursor()
    local viewH = getViewH()
    local textW = getTextW()
    local total = #state.lines

    state.scrollLine = math.max(1, math.min(total, state.scrollLine))
    if not state.wordWrap then
        state.scrollSub = 0
        if state.cy < state.scrollLine then
            state.scrollLine = state.cy
        elseif state.cy >= state.scrollLine + viewH then
            state.scrollLine = state.cy - viewH + 1
        end
        local maxScrollLine = math.max(1, total - viewH + 1)
        state.scrollLine = math.max(1, math.min(maxScrollLine, state.scrollLine))

        local visX = colToVis(state.lines[state.cy], state.cx)
        if visX <= state.scrollX then
            state.scrollX = math.max(0, visX - 1)
        elseif visX > state.scrollX + textW then
            state.scrollX = visX - textW
        end
        return
    end

    state.scrollX = 0
    local maxTopSub = getLineVisRows(state.scrollLine, textW) - 1
    state.scrollSub = math.max(0, math.min(maxTopSub, state.scrollSub))

    local curSub = getCursorSubRow(textW)

    if state.cy < state.scrollLine or (state.cy == state.scrollLine and curSub < state.scrollSub) then
        state.scrollLine = state.cy
        state.scrollSub = curSub
    else
        local found = false
        local l, s = state.scrollLine, state.scrollSub
        for _ = 1, viewH do
            if l == state.cy and s == curSub then
                found = true
                break
            end
            local rows = getLineVisRows(l, textW)
            if s + 1 < rows then
                s = s + 1
            elseif l < total then
                l = l + 1
                s = 0
            else
                break
            end
        end
        if not found then
            state.scrollLine, state.scrollSub = stepVisualPos(state.cy, curSub, -(viewH - 1), textW)
        end
    end

    local avail = 0
    local l, s = state.scrollLine, state.scrollSub
    while avail < viewH do
        avail = avail + 1
        local rows = getLineVisRows(l, textW)
        if s + 1 < rows then
            s = s + 1
        elseif l < total then
            l = l + 1
            s = 0
        else
            break
        end
    end
    if avail < viewH and (state.scrollLine > 1 or state.scrollSub > 0) then
        state.scrollLine, state.scrollSub = stepVisualPos(state.scrollLine, state.scrollSub, -(viewH - avail), textW)
    end
end

local function applySplice(startY, removeCount, insertLines, newCx, newCy)
    local oldCx, oldCy = state.cx, state.cy
    local removed = {}
    for i = 1, removeCount do
        removed[i] = state.lines[startY]
        table.remove(state.lines, startY)
    end
    for i = #insertLines, 1, -1 do
        table.insert(state.lines, startY, insertLines[i])
    end
    if #state.lines == 0 then state.lines[1] = "" end

    state.cx = newCx
    state.cy = newCy
    clampCursor()
    updateDesiredVisX()

    if state.savedDepth > #state.undoStack then
        state.savedDepth = -1
    end
    state.undoStack[#state.undoStack + 1] = {
        startY = startY,
        removed = removed,
        insertedCount = #insertLines,
        oldCx = oldCx, oldCy = oldCy,
        newCx = state.cx, newCy = state.cy,
    }
    if #state.undoStack > UNDO_LIMIT then
        table.remove(state.undoStack, 1)
        if state.savedDepth >= 0 then
            state.savedDepth = state.savedDepth - 1
        end
    end
    state.redoStack = {}
    state.dirty = (#state.undoStack ~= state.savedDepth)
end

local function doUndo()
    if not ensureWritable() then return end
    local op = table.remove(state.undoStack)
    if not op then return setStatus("Nothing to undo", "8") end

    local curSlice = {}
    for i = 1, op.insertedCount do
        curSlice[i] = state.lines[op.startY]
        table.remove(state.lines, op.startY)
    end
    for i = #op.removed, 1, -1 do
        table.insert(state.lines, op.startY, op.removed[i])
    end
    if #state.lines == 0 then state.lines[1] = "" end

    state.redoStack[#state.redoStack + 1] = {
        startY = op.startY,
        removed = op.removed,
        inserted = curSlice,
        oldCx = op.oldCx, oldCy = op.oldCy,
        newCx = op.newCx, newCy = op.newCy,
    }
    state.cx, state.cy = op.oldCx, op.oldCy
    clampCursor()
    updateDesiredVisX()
    state.dirty = (#state.undoStack ~= state.savedDepth)
    setStatus("Undo", "9")
end

local function doRedo()
    if not ensureWritable() then return end
    local op = table.remove(state.redoStack)
    if not op then return setStatus("Nothing to redo", "8") end

    for _ = 1, #op.removed do
        table.remove(state.lines, op.startY)
    end
    for i = #op.inserted, 1, -1 do
        table.insert(state.lines, op.startY, op.inserted[i])
    end
    if #state.lines == 0 then state.lines[1] = "" end

    state.undoStack[#state.undoStack + 1] = {
        startY = op.startY,
        removed = op.removed,
        insertedCount = #op.inserted,
        oldCx = op.oldCx, oldCy = op.oldCy,
        newCx = op.newCx, newCy = op.newCy,
    }
    state.cx, state.cy = op.newCx, op.newCy
    clampCursor()
    updateDesiredVisX()
    state.dirty = (#state.undoStack ~= state.savedDepth)
    setStatus("Redo", "9")
end

local function insertText(text)
    if not ensureWritable() then return end
    text = tostring(text):gsub("\r\n", "\n"):gsub("\r", "\n")
    if #text == 0 then return end

    local line = state.lines[state.cy]
    local before = line:sub(1, state.cx - 1)
    local after = line:sub(state.cx)

    if not text:find("\n", 1, true) then
        applySplice(state.cy, 1, { before .. text .. after }, state.cx + #text, state.cy)
        return
    end

    local parts = splitLines(text)
    local inserted = {}
    inserted[1] = before .. parts[1]
    for i = 2, #parts - 1 do inserted[i] = parts[i] end
    inserted[#parts] = parts[#parts] .. after
    applySplice(state.cy, 1, inserted, #parts[#parts] + 1, state.cy + #parts - 1)
end

local function insertNewLine()
    if not ensureWritable() then return end
    local line = state.lines[state.cy]
    local before = line:sub(1, state.cx - 1)
    local after = line:sub(state.cx)

    local indent = before:match("^([ \t]*)") or ""
    if state.isLua then
        local trimmed = before:gsub("%-%-.*$", ""):gsub("%s+$", "")
        local lastWord = trimmed:match("([%a_][%w_]*)$")
        if lastWord == "then" or lastWord == "do" or lastWord == "else" or lastWord == "repeat"
            or trimmed:match("function%s*[%w_%.:]*%s*%([^%)]*%)$")
            or trimmed:sub(-1) == "{"
        then
            indent = indent .. string.rep(" ", TAB_WIDTH)
        end
    end

    applySplice(state.cy, 1, { before, indent .. after }, #indent + 1, state.cy + 1)
end

local function insertTab()
    if not ensureWritable() then return end
    local vis = colToVis(state.lines[state.cy], state.cx)
    local spaces = TAB_WIDTH - ((vis - 1) % TAB_WIDTH)
    insertText(string.rep(" ", spaces))
end

local function doBackspace()
    if not ensureWritable() then return end
    local line = state.lines[state.cy]
    if state.cx > 1 then
        applySplice(state.cy, 1, { line:sub(1, state.cx - 2) .. line:sub(state.cx) }, state.cx - 1, state.cy)
    elseif state.cy > 1 then
        local prev = state.lines[state.cy - 1]
        applySplice(state.cy - 1, 2, { prev .. line }, #prev + 1, state.cy - 1)
    end
end

local function doDelete()
    if not ensureWritable() then return end
    local line = state.lines[state.cy]
    if state.cx <= #line then
        applySplice(state.cy, 1, { line:sub(1, state.cx - 1) .. line:sub(state.cx + 1) }, state.cx, state.cy)
    elseif state.cy < #state.lines then
        local nextLine = state.lines[state.cy + 1]
        applySplice(state.cy, 2, { line .. nextLine }, state.cx, state.cy)
    end
end

local function cutLine()
    if not ensureWritable() then return end
    state.clipboard = state.lines[state.cy]
    if #state.lines == 1 then
        applySplice(1, 1, { "" }, 1, 1)
    else
        applySplice(state.cy, 1, {}, 1, math.min(state.cy, #state.lines - 1))
    end
    setStatus("Cut line (" .. editorKeyHintForAction("edit.paste_line", "Ctrl+U") .. " to paste)", "9")
end

local function pasteLine()
    if not ensureWritable() then return end
    if state.clipboard == nil then
        return setStatus("Clipboard empty (" .. editorKeyHintForAction("edit.cut_line", "Ctrl+K") .. " to cut line)", "8")
    end
    applySplice(state.cy, 0, { state.clipboard }, 1, state.cy + 1)
    setStatus("Pasted line", "9")
end

local OP_CHARS = {}
for c in ("(){}[]=+-*/%<>~#:,.;"):gmatch(".") do OP_CHARS[c] = true end

local function expandLine(line)
    local out = {}
    local vis = 1
    for i = 1, #line do
        local b = line:byte(i)
        if b == 9 then
            local sp = TAB_WIDTH - ((vis - 1) % TAB_WIDTH)
            out[#out + 1] = string.rep(" ", sp)
            vis = vis + sp
        elseif b < 32 or b == 127 then
            out[#out + 1] = " "
            vis = vis + 1
        else
            out[#out + 1] = line:sub(i, i)
            vis = vis + 1
        end
    end
    local s = table.concat(out)
    return s, string.rep("0", #s)
end

local function highlightLua(line)
    if #line == 0 then return "", "" end
    local cached = hlCache[line]
    if cached then return cached[1], cached[2] end

    local n = #line
    local txt, fg = {}, {}
    local i, vis = 1, 1

    local function push(s, col)
        for k = 1, #s do
            local b = s:byte(k)
            if b == 9 then
                local sp = TAB_WIDTH - ((vis - 1) % TAB_WIDTH)
                txt[#txt + 1] = string.rep(" ", sp)
                fg[#fg + 1] = string.rep(col, sp)
                vis = vis + sp
            elseif b < 32 or b == 127 then
                txt[#txt + 1] = " "
                fg[#fg + 1] = col
                vis = vis + 1
            else
                txt[#txt + 1] = s:sub(k, k)
                fg[#fg + 1] = col
                vis = vis + 1
            end
        end
    end

    while i <= n do
        local ch = line:sub(i, i)
        if ch == "-" and i < n and line:sub(i + 1, i + 1) == "-" then
            push(line:sub(i), "8")
            break
        elseif ch == '"' or ch == "'" then
            local j = i + 1
            while j <= n do
                local c = line:sub(j, j)
                if c == "\\" then
                    j = j + 2
                elseif c == ch then
                    j = j + 1
                    break
                else
                    j = j + 1
                end
            end
            push(line:sub(i, math.min(n, j - 1)), "5")
            i = j
        elseif ch:match("[%a_]") then
            local s, e = line:find("[%a_][%w_]*", i)
            if s == i then
                local w = line:sub(s, e)
                local col = LUA_KW[w] and "4" or (LUA_BI[w] and "3" or "0")
                push(w, col)
                i = e + 1
            else
                push(ch, "0")
                i = i + 1
            end
        elseif ch:match("%d") then
            local s, e = line:find("0[xX]%x+", i)
            if s ~= i then
                s, e = line:find("%d+%.?%d*", i)
                if s == i and e < n and line:sub(e + 1, e + 1):match("[eE]") then
                    local es, ee = line:find("[eE][%+%-]?%d+", e + 1)
                    if es == e + 1 then e = ee end
                end
            end
            if s == i then
                push(line:sub(s, e), "b")
                i = e + 1
            else
                push(ch, "b")
                i = i + 1
            end
        elseif OP_CHARS[ch] then
            push(ch, "9")
            i = i + 1
        else
            push(ch, "0")
            i = i + 1
        end
    end

    local resTxt, resFg = table.concat(txt), table.concat(fg)
    if hlCacheCount >= HL_CACHE_MAX then
        hlCache = {}
        hlCacheCount = 0
    end
    hlCache[line] = { resTxt, resFg }
    hlCacheCount = hlCacheCount + 1
    return resTxt, resFg
end

local function checkLuaSyntax()
    local src = table.concat(state.lines, "\n")
    local fn, err = load(src, "@" .. (filePath or "buffer"), "t", {})
    if fn then
        setStatus("Syntax OK (" .. #state.lines .. " lines)", "5")
        return true
    end
    local errStr = tostring(err or "Syntax error")
    local errLine = tonumber(errStr:match(":(%d+):"))
    if errLine and errLine >= 1 and errLine <= #state.lines then
        state.cy = errLine
        state.cx = 1
        updateDesiredVisX()
    end
    local shortErr = errStr:gsub("^.-:%d+:%s*", "")
    setStatus("L" .. tostring(errLine or "?") .. ": " .. shortErr, "e")
    return false
end

local function padExact(s, len)
    if #s > len then return s:sub(1, len) end
    if #s < len then return s .. string.rep(" ", len - #s) end
    return s
end

local function wrapPlainText(text, width, maxRows)
    width = math.max(1, width)
    maxRows = math.max(1, maxRows or 4)
    text = tostring(text or ""):gsub("[%c]", " ")
    if #text == 0 then return { "" } end

    local rows = {}
    local pos = 1
    local len = #text
    while pos <= len and #rows < maxRows do
        local rem = len - pos + 1
        if rem <= width then
            rows[#rows + 1] = text:sub(pos)
            pos = len + 1
        else
            local chunk = text:sub(pos, pos + width - 1)
            local nextCh = text:sub(pos + width, pos + width)
            local splitAt = nil
            if nextCh ~= " " then
                for k = #chunk, math.max(2, math.floor(width / 3)), -1 do
                    if chunk:sub(k, k) == " " then
                        splitAt = k
                        break
                    end
                end
            end
            if splitAt then
                rows[#rows + 1] = chunk:sub(1, splitAt - 1)
                pos = pos + splitAt
                while pos <= len and text:sub(pos, pos) == " " do pos = pos + 1 end
            else
                rows[#rows + 1] = chunk
                pos = pos + width
                if nextCh == " " then
                    while pos <= len and text:sub(pos, pos) == " " do pos = pos + 1 end
                end
            end
        end
    end

    if pos <= len and #rows == maxRows and width >= 3 then
        local last = rows[maxRows]
        rows[maxRows] = last:sub(1, math.max(0, width - 2)) .. ".."
    end
    if #rows == 0 then rows[1] = "" end
    return rows
end

local function layoutWrappedTokens(tokens, bg, fgDef, maxRows, padLeft)
    maxRows = math.max(1, maxRows)
    local rows = {}
    local buttons = {}

    local function newRow()
        local r = { txt = {}, fg = {}, bg = {}, col = 1 }
        if padLeft and W > 1 then
            r.txt[1] = " "
            r.fg[1] = fgDef
            r.bg[1] = bg
            r.col = 2
        end
        rows[#rows + 1] = r
        return r
    end

    local cur = newRow()
    for _, tk in ipairs(tokens) do
        local lbl = tk.label
        local gap = tk.gap or 0
        local need = #lbl
        local startCol = cur.col
        if startCol > (padLeft and 2 or 1) and gap > 0 then
            startCol = startCol + gap
        end

        if startCol + need - 1 > W and cur.col > (padLeft and 2 or 1) then
            if #rows < maxRows then
                cur = newRow()
                startCol = cur.col
            else
                break
            end
        end

        if startCol > cur.col then
            local g = startCol - cur.col
            cur.txt[#cur.txt + 1] = string.rep(" ", g)
            cur.fg[#cur.fg + 1] = string.rep(fgDef, g)
            cur.bg[#cur.bg + 1] = string.rep(bg, g)
            cur.col = startCol
        end

        local avail = W - cur.col + 1
        if avail <= 0 then break end
        if #lbl > avail then lbl = lbl:sub(1, avail) end

        local f = tk.fg or fgDef
        local b = tk.bg or bg
        cur.txt[#cur.txt + 1] = lbl
        cur.fg[#cur.fg + 1] = string.rep(f, #lbl)
        cur.bg[#cur.bg + 1] = string.rep(b, #lbl)

        if tk.id then
            buttons[#buttons + 1] = {
                id = tk.id,
                rowOffset = #rows,
                x1 = cur.col,
                x2 = cur.col + #lbl - 1,
            }
        end
        cur.col = cur.col + #lbl
    end

    local outRows = {}
    for i, r in ipairs(rows) do
        local rem = math.max(0, W - (r.col - 1))
        if rem > 0 then
            r.txt[#r.txt + 1] = string.rep(" ", rem)
            r.fg[#r.fg + 1] = string.rep(fgDef, rem)
            r.bg[#r.bg + 1] = string.rep(bg, rem)
        end
        outRows[i] = {
            text = padExact(table.concat(r.txt), W),
            fg   = padExact(table.concat(r.fg), W),
            bg   = padExact(table.concat(r.bg), W),
        }
    end
    return outRows, buttons
end

local function buildBottomBarSpec(customSpec)
    local maxRows = getMaxBottomRows()
    local bg = isColor and "7" or "0"
    local fgDef = isColor and "0" or "f"

    if customSpec and customSpec.kind == "prompt" then
        local full = " " .. customSpec.text
        local maxCap = maxRows * W - 1
        if #full > maxCap then
            full = full:sub(#full - maxCap + 1)
        end
        local rows = {}
        local pFg = string.rep(isColor and "4" or "f", W)
        local pBg = string.rep(bg, W)
        local totalChars = #full
        local numRows = math.max(1, math.min(maxRows, math.floor(totalChars / W) + 1))
        for r = 1, numRows do
            local s = (r - 1) * W + 1
            local seg = (s <= totalChars) and full:sub(s, s + W - 1) or ""
            rows[r] = { text = padExact(seg, W), fg = pFg, bg = pBg }
        end
        local cursorRowOffset = math.min(numRows, math.floor(totalChars / W) + 1)
        local cursorX = (totalChars % W) + 1
        return rows, {}, { rowOffset = cursorRowOffset, x = math.min(W, cursorX) }
    end

    if customSpec and customSpec.kind == "tokens" then
        local rows, btns = layoutWrappedTokens(customSpec.tokens, bg, fgDef, maxRows, true)
        return rows, btns, nil
    end

    if customSpec and customSpec.kind == "text" then
        local innerW = math.max(1, W - 1)
        local wrapped = wrapPlainText(customSpec.text, innerW, maxRows)
        local rows = {}
        local tFg = string.rep(isColor and (customSpec.fg or "4") or "f", W)
        local tBg = string.rep(bg, W)
        for i, line in ipairs(wrapped) do
            rows[i] = { text = padExact(" " .. line, W), fg = tFg, bg = tBg }
        end
        return rows, {}, nil
    end

    if state.menuOpen then
        local tokens = {}
        for i, item in ipairs(MENU_ITEMS) do
            local sel = (i == state.menuIdx)
            local textLbl = (item.id == "wrap" and not state.wordWrap) and "NoWrap" or item.label
            local lbl = sel and ("[" .. textLbl .. "]") or (" " .. textLbl .. " ")
            tokens[#tokens + 1] = {
                id = item.id,
                label = lbl,
                fg = sel and (isColor and "4" or "0") or fgDef,
                bg = sel and "f" or bg,
                gap = 0,
            }
        end
        local rows, btns = layoutWrappedTokens(tokens, bg, fgDef, maxRows, false)
        return rows, btns, nil
    end

    if state.statusMsg then
        local innerW = math.max(1, W - 1)
        local wrapped = wrapPlainText(state.statusMsg, innerW, maxRows)
        local rows = {}
        local isErr = (isColor and state.statusCol == "e")
        local rFg = string.rep(isErr and "0" or (isColor and state.statusCol or "f"), W)
        local rBg = string.rep(isErr and "e" or bg, W)
        for i, line in ipairs(wrapped) do
            rows[i] = { text = padExact(" " .. line, W), fg = rFg, bg = rBg }
        end
        return rows, {}, nil
    end

    if sharedUi and type(sharedUi.layoutCommandBar) == "function" then
        local commands = {
            { id = "menu", label = "Menu", shortcut = "Ctrl", compactLabel = "Menu",
                static = true, priority = 100 },
            { id = "save", label = "Save", shortcut = editorKeymap:getHint("file.save", { firstOnly = true }) or "",
                compactLabel = "Save", static = true, priority = 90 },
            { id = "find", label = "Find", shortcut = editorKeymap:getHint("search.open", { firstOnly = true }) or "",
                compactLabel = "Find", static = true, priority = 80 },
            { id = "help", label = "Help", shortcut = editorKeymap:getHint("help.open", { firstOnly = true }) or "",
                compactLabel = "Help", static = true, priority = 70 },
            { id = "quit", label = "Quit", shortcut = editorKeymap:getHint("app.quit", { firstOnly = true }) or "",
                compactLabel = "Quit", static = true, priority = 60 },
        }
        local layoutOK, layout = sharedUi:layoutCommandBar(commands, {
            width = W, row = H, gap = 2, align = "left",
        })
        if layoutOK == true and type(layout) == "table" then
            return {{
                text = layout.text,
                fg = layout.foreground,
                bg = layout.background,
            }}, {}, nil
        end
    end
    local hintText = (W >= 35) and "Press Ctrl or click here for menu" or "Ctrl / Click: Menu"
    local wrapped = wrapPlainText(hintText, math.max(1, W - 1), maxRows)
    local rows = {}
    local hBg = string.rep("0", W)
    for i, line in ipairs(wrapped) do
        rows[i] = { text = padExact(" " .. line, W), fg = hFg, bg = hBg }
    end
    return rows, {}, nil
end

local function drawRow(y, text, fg, bg)
    local key = text .. "\0" .. fg .. "\0" .. bg
    if screenCache[y] == key then return end
    screenCache[y] = key
    if sharedUi and type(sharedUi.drawStyledRow) == "function" then
        local ok = sharedUi:drawStyledRow(y, text, fg, bg)
        if ok ~= false then return end
    end
    if tty.blitRow then
        tty.blitRow(ttyId, y, text, fg, bg)
    else
        tty.setCursor(ttyId, 1, y)
        tty.write(ttyId, padExact(text, W), fg:sub(1, 1), bg:sub(1, 1))
    end
end

local function commitBottomBar(rows, btns)
    local startY = H - #rows + 1
    barButtons = {}
    for i, b in ipairs(btns) do
        barButtons[i] = {
            id = b.id,
            y  = startY + b.rowOffset - 1,
            x1 = b.x1,
            x2 = b.x2,
        }
    end
    for i, r in ipairs(rows) do
        drawRow(startY + i - 1, r.text, r.fg, r.bg)
    end
    return startY
end

local function renderTopBar()
    local name = filePath or "[untitled]"
    local flags = (state.dirty and "*" or "")
        .. (state.readOnly and " [RO]" or "")
        .. (not state.wordWrap and " [NW]" or "")
    local right = string.format(" %d/%d:%d ", state.cy, #state.lines, state.cx)
    local leftAvail = math.max(1, W - #right)
    if (1 + #name + #flags) > leftAvail then
        local keep = math.max(1, leftAvail - 1 - #flags - 2)
        name = ".." .. name:sub(-keep)
    end
    local left = padExact(" " .. name .. flags, leftAvail)
    local bar = padExact(left .. right, W)
    local bg = isColor and "7" or "0"
    local leftFg = isColor and (state.dirty and "4" or "0") or "f"
    local rightFg = isColor and "0" or "f"
    local fgStr = string.rep(leftFg, #left) .. string.rep(rightFg, W - #left)
    if sharedUi and type(sharedUi.drawHeader) == "function" then
        local cacheKey = bar .. "\0" .. fgStr .. "\0" .. string.rep(bg, W)
        if screenCache[1] == cacheKey then return end
        screenCache[1] = cacheKey
        sharedUi:drawHeader(left, right, { fg = leftFg, bg = bg })
    else
        drawRow(1, bar, fgStr, string.rep(bg, W))
    end
end

local function renderCodeArea()
    local viewH = getViewH()
    local gutterW = getGutterW()
    local textW = getTextW()
    local total = #state.lines
    local bgRow = string.rep("f", W)
    local contGutter = (gutterW > 0) and (string.rep(" ", math.max(0, gutterW - 2)) .. ". ") or ""
    local contGutterFg = (gutterW > 0) and string.rep("8", gutterW) or ""

    rowMap = {}

    local lineIdx = state.scrollLine
    local subIdx = state.wordWrap and state.scrollSub or 0
    local cachedLineIdx = nil
    local cachedVisTxt, cachedVisFg = "", ""

    for r = 1, viewH do
        if lineIdx <= total then
            if cachedLineIdx ~= lineIdx then
                local raw = state.lines[lineIdx]
                if state.isLua and isColor then
                    cachedVisTxt, cachedVisFg = highlightLua(raw)
                else
                    cachedVisTxt, cachedVisFg = expandLine(raw)
                end
                cachedLineIdx = lineIdx
            end

            rowMap[r] = { line = lineIdx, sub = subIdx }

            local gTxt, gFg = "", ""
            if gutterW > 0 then
                if subIdx == 0 then
                    gTxt = string.format("%" .. (gutterW - 1) .. "d ", lineIdx)
                    gFg = string.rep((lineIdx == state.cy) and "4" or "8", gutterW)
                else
                    gTxt = contGutter
                    gFg = contGutterFg
                end
            end

            local sCol = state.wordWrap and (subIdx * textW + 1) or (state.scrollX + 1)
            local sliceTxt = (sCol <= #cachedVisTxt) and cachedVisTxt:sub(sCol, sCol + textW - 1) or ""
            local sliceFg  = (sCol <= #cachedVisFg)  and cachedVisFg:sub(sCol, sCol + textW - 1)  or ""
            if #sliceTxt < textW then
                local pad = textW - #sliceTxt
                sliceTxt = sliceTxt .. string.rep(" ", pad)
                sliceFg  = sliceFg  .. string.rep("0", pad)
            end
            drawRow(r + 1, gTxt .. sliceTxt, gFg .. sliceFg, bgRow)

            local rowsForLine = getLineVisRows(lineIdx, textW)
            if state.wordWrap and subIdx + 1 < rowsForLine then
                subIdx = subIdx + 1
            else
                lineIdx = lineIdx + 1
                subIdx = 0
            end
        else
            local tilde = (gutterW > 0) and (string.rep(" ", gutterW - 2) .. "~ ") or "~"
            drawRow(r + 1, padExact(tilde, W), string.rep("8", W), bgRow)
        end
    end
end

local function syncCursor()
    if state.menuOpen then
        tty.setCursorBlink(ttyId, false)
        return
    end
    local gutterW = getGutterW()
    local textW = getTextW()
    local visX = colToVis(state.lines[state.cy], state.cx)
    local curSub = getCursorSubRow(textW)

    local screenY = 2
    for r = 1, #rowMap do
        local m = rowMap[r]
        if m.line == state.cy and m.sub == curSub then
            screenY = r + 1
            break
        end
    end

    local localCol = state.wordWrap and (((visX - 1) % textW) + 1) or (visX - state.scrollX)
    local screenX = gutterW + localCol
    local maxCodeY = math.max(2, H - state.bottomH)
    tty.setCursorBlink(ttyId, true)
    tty.setCursor(ttyId, math.max(1, math.min(W, screenX)), math.max(2, math.min(maxCodeY, screenY)))
end

local function render(customBottom)
    syncEditorMenuContext()
    if customBottom and customBottom.kind == "prompt" and sharedUi
        and type(sharedUi.drawInput) == "function" then
        state.bottomH = 1
        barButtons = {}
        ensureVisible()
        renderTopBar()
        renderCodeArea()
        local label = tostring(customBottom.label or ""):gsub("%s*:%s*$", "")
        local ok, inputInfo = sharedUi:drawInput(H, label, customBottom.value or "", {
            cursor = customBottom.cursor or (#tostring(customBottom.value or "") + 1),
            showCursor = true,
        })
        if ok ~= false and type(inputInfo) == "table" then
            tty.setCursorBlink(ttyId, true)
            tty.setCursor(ttyId, inputInfo.cursorX, H)
            return H
        end
    end

    local bRows, bBtns, bCursor = buildBottomBarSpec(customBottom)
    state.bottomH = #bRows
    ensureVisible()
    renderTopBar()
    renderCodeArea()
    local bStartY = commitBottomBar(bRows, bBtns)
    if bCursor then
        tty.setCursorBlink(ttyId, true)
        tty.setCursor(ttyId, bCursor.x, bStartY + bCursor.rowOffset - 1)
    elseif customBottom then
        tty.setCursorBlink(ttyId, false)
    else
        syncCursor()
    end
    return bStartY
end

local function reattachTTY()
    local reg = sys.registry.get("tty")
    if reg then
        tty = reg
        sharedUi = createEditorUI(tty)
        if tty.enterAltScreen then
            enteredAlt = (tty.enterAltScreen(ttyId) == true)
        else
            enteredAlt = false
        end
        W, H = tty.getSize()
        isColor = queryIsColor()
        updateDesiredVisX()
        invalidateScreen()
    end
end

local function promptInput(label, initial)
    local buf = initial or ""
    syncEditorMenuContext()
    local contextToken = pushEditorKeyContext("prompt", false)
    local function finish(value)
        if contextToken then
            popEditorKeyContext(contextToken)
            contextToken = nil
        end
        return value
    end
    local function promptSpec()
        return { kind = "prompt", text = label .. buf, label = label, value = buf, cursor = #buf + 1 }
    end
    local bStartY = render(promptSpec())

    while true do
        local msg = sys.ipc.recv()
        if msg and msg.topic == "proc.signal" then
            return finish(nil)
        elseif msg and msg.topic == "tty.ready" then
            reattachTTY()
            bStartY = render(promptSpec())
        elseif msg and msg.topic == "tty.input" then
            local p = msg.payload
            if p.ev == "term_resize" then
                W, H = tty.getSize()
                updateDesiredVisX()
                invalidateScreen()
                bStartY = render(promptSpec())
            elseif p.ev == "ctrl_menu" then
                return finish(nil)
            elseif p.ev == "mouse_click" and p.p3 < bStartY then
                return finish(nil)
            elseif p.ev == "char" and type(p.p1) == "string" then
                local status, action = resolveEditorKey(p, false)
                if status == "matched" and action.id == "prompt.submit" then
                    return finish(buf)
                elseif status == "suppressed" then
                elseif status == "error" then
                    setStatus("Prompt keymap error: " .. tostring(action and action.message or "invalid event"), "e")
                    bStartY = render(promptSpec())
                elseif status == "unhandled" then
                    local b = p.p1:byte(1)
                    if b and b >= 32 and b ~= 127 then
                        buf = buf .. p.p1
                        bStartY = render(promptSpec())
                    end
                end
            elseif p.ev == "paste" and type(p.p1) == "string" then
                buf = buf .. p.p1:gsub("[\r\n\t]", " ")
                bStartY = render(promptSpec())
            elseif p.ev == "key" then
                local status, action = resolveEditorKey(p, false)
                if status == "matched" then
                    if action.id == "prompt.submit" then
                        return finish(buf)
                    elseif action.id == "prompt.backspace" and #buf > 0 then
                        buf = buf:sub(1, -2)
                        bStartY = render(promptSpec())
                    elseif action.id == "app.cancel" then
                        return finish(nil)
                    end
                elseif status == "error" then
                    setStatus("Prompt keymap error: " .. tostring(action and action.message or "invalid event"), "e")
                    bStartY = render(promptSpec())
                end
            end
        end
    end
end

local function findNext(query, fromNext)
    if not query or #query == 0 then
        setStatus("No search term (" .. editorKeyHintForAction("search.open", "Ctrl+F") .. ")", "8")
        return false
    end
    local needle = query:lower()
    local total = #state.lines
    local startY = state.cy
    local startX = fromNext and (state.cx + 1) or state.cx

    for off = 0, total do
        local y = ((startY - 1 + off) % total) + 1
        local hay = state.lines[y]:lower()
        local sCol = (off == 0) and startX or 1
        local found = hay:find(needle, sCol, true)
        if found then
            state.cy = y
            state.cx = found
            updateDesiredVisX()
            if off > 0 and y <= startY then
                setStatus("Found (wrapped): " .. query, "4")
            else
                setStatus("Found L" .. y .. ":" .. found, "5")
            end
            return true
        end
    end
    setStatus("Not found: " .. query, "e")
    return false
end

local function showHelp()
    local helpShortcuts = {
        { "file.save", "Save" },
        { "file.save_as", "Save as" },
        { "app.quit", "Quit" },
        { "edit.toggle_wrap", "Toggle word wrap" },
        { "edit.check", "Lua syntax check" },
        { "search.open", "Find" },
        { "search.next", "Find next" },
        { "edit.goto_line", "Go to line" },
        { "edit.undo", "Undo" },
        { "edit.redo", "Redo" },
        { "edit.cut_line", "Cut line" },
        { "edit.paste_line", "Paste line" },
        { "edit.toggle_line_numbers", "Toggle line numbers" },
    }
    local activeHints = editorKeymap:getHints()
    local function labelsFor(actionId)
        return editorKeyHintsForActions({ actionId }, " / ", activeHints)
    end
    local rawHelp = {
        { txt = "=== NyxOS TUI Editor v2.5 ===", col = "4" },
        { txt = "" },
        { txt = "Tap Ctrl / Click bar : Menu" },
    }
    for _, item in ipairs(helpShortcuts) do
        local labels = labelsFor(item[1])
        if labels ~= "" then
            rawHelp[#rawHelp + 1] = { txt = labels .. " : " .. item[2] }
        end
    end
    syncEditorMenuContext()
    local promptHints = editorKeyHintsForContext("prompt",
        { "prompt.submit", "app.cancel", "prompt.backspace" }, "/")
    local menuHints = editorKeyHintsForContext("menu",
        { "menu.previous", "menu.next", "menu.activate", "app.cancel" }, "/")
    local dialogHints = editorKeyHintsForContext("dialog",
        { "dialog.previous", "dialog.next", "dialog.activate", "app.cancel",
            "dialog.save", "dialog.discard", "dialog.cancel" }, "/")
    if promptHints ~= "" then rawHelp[#rawHelp + 1] = { txt = "Prompts : " .. promptHints } end
    if menuHints ~= "" then rawHelp[#rawHelp + 1] = { txt = "Menu : " .. menuHints } end
    rawHelp[#rawHelp + 1] = {
        txt = "Quit dialog : " .. (dialogHints ~= "" and dialogHints or "Use dialog controls"),
    }
    rawHelp[#rawHelp + 1] = { txt = "System files         : sudo edit <path>" }
    rawHelp[#rawHelp + 1] = { txt = "" }

    syncEditorMenuContext()
    local helpContextToken = pushEditorKeyContext("help", false)
    local closeHints, closeSeen = {}, {}
    for _, hint in ipairs(editorKeymap:getHints()) do
        if hint.action == "help.close" and type(hint.label) == "string" and hint.label ~= "" then
            local normalized = hint.label:lower()
            if not closeSeen[normalized] then
                closeSeen[normalized] = true
                closeHints[#closeHints + 1] = hint.label
            end
        end
    end
    local closeHintText = table.concat(closeHints, " / ")
    rawHelp[#rawHelp + 1] = {
        txt = "[" .. (closeHintText ~= "" and (closeHintText .. " / ") or "") .. "Ctrl / Click to close]",
        col = "5",
    }

    local function drawHelp()
        invalidateScreen()
        if sharedUi and type(sharedUi.drawDialog) == "function" then
            render()
            sharedUi:drawDialog({
                title = "NyxOS Editor Help",
                message = (function()
                    local messages = {}
                    for _, item in ipairs(rawHelp) do
                        if item.txt ~= "" and not item.txt:find("^===")
                            and not item.txt:find("^%[") then
                            messages[#messages + 1] = item.txt
                        end
                    end
                    return messages
                end)(),
                buttons = { { id = "close", label = "Close" .. (closeHintText ~= "" and (" [" .. closeHintText .. "]") or "") } },
                maxWidth = math.min(math.max(12, W - 2), 52),
                height = H,
            })
            tty.setCursorBlink(ttyId, false)
            return
        end
        local footerSpec = {
            kind = "text",
            text = "Press " .. (closeHintText ~= "" and (closeHintText .. ", ") or "") .. "Ctrl, or Click to close...",
        }
        local bRows, bBtns = buildBottomBarSpec(footerSpec)
        state.bottomH = #bRows
        renderTopBar()

        local display = {}
        local innerW = math.max(1, W - 2)
        for _, item in ipairs(rawHelp) do
            if #item.txt == 0 then
                display[#display + 1] = { txt = "", col = "0" }
            else
                local wrapped = wrapPlainText(item.txt, innerW, 4)
                for _, wl in ipairs(wrapped) do
                    display[#display + 1] = { txt = " " .. wl, col = item.col or "0" }
                end
            end
        end

        local viewH = getViewH()
        for r = 1, viewH do
            local d = display[r]
            local txt = padExact(d and d.txt or "", W)
            local col = d and d.col or "0"
            drawRow(r + 1, txt, string.rep(col, W), string.rep("f", W))
        end
        commitBottomBar(bRows, bBtns)
        tty.setCursorBlink(ttyId, false)
    end

    drawHelp()
    while true do
        local msg = sys.ipc.recv()
        if msg and msg.topic == "proc.signal" then break end
        if msg and msg.topic == "tty.ready" then reattachTTY(); break end
        if msg and msg.topic == "tty.input" then
            local p = msg.payload
            if p.ev == "mouse_click" or p.ev == "ctrl_menu" then
                break
            elseif p.ev == "term_resize" then
                W, H = tty.getSize()
                updateDesiredVisX()
                drawHelp()
            elseif p.ev == "key" or p.ev == "char" then
                local status, action = resolveEditorKey(p, false)
                if status == "matched" and action.id == "help.close" then
                    break
                elseif status == "error" then
                    setStatus("Help keymap error: " .. tostring(action and action.message or "invalid event"), "e")
                end
            end
        end
    end
    popEditorKeyContext(helpContextToken)
    invalidateScreen()
end

local function handleSave(forceSaveAs)
    local target = filePath
    if forceSaveAs or not target then
        local defaultDir = sys.proc.getCwd()
        if defaultDir ~= "/" then defaultDir = defaultDir .. "/" end
        local ans = promptInput("Save as: ", target or defaultDir)
        if not ans or #ans == 0 then
            setStatus("Save cancelled", "8")
            return false
        end
        target = ans
    end
    local ok, err = saveFile(target)
    if not ok then
        setStatus("Save failed: " .. tostring(err), "e")
        return false
    end
    return true
end

local function handleQuit()
    if not state.dirty then
        state.running = false
        return
    end

    local selectedButton = 1
    local dialogBounds
    syncEditorMenuContext()
    local contextToken = pushEditorKeyContext("dialog", false)
    local quitChoices = {
        { id = "save", label = "Save", shortcut = editorKeyCharacterForAction("dialog.save") },
        { id = "discard", label = "Discard", shortcut = editorKeyCharacterForAction("dialog.discard") },
        { id = "cancel", label = "Cancel", shortcut = editorKeyCharacterForAction("dialog.cancel") },
    }


    local function buildDialogInstructions()
        local previous = editorKeyHintsForActions({ "dialog.previous" }, "/")
        local nextChoice = editorKeyHintsForActions({ "dialog.next" }, "/")
        local activate = editorKeyHintsForActions({ "dialog.activate" }, "/")
        local cancel = editorKeyHintsForActions({ "app.cancel" }, "/")
        local save = editorKeyHintsForActions({ "dialog.save" }, "/")
        local discard = editorKeyHintsForActions({ "dialog.discard" }, "/")
        local cancelChoice = editorKeyHintsForActions({ "dialog.cancel" }, "/")
        local parts = {}
        if previous ~= "" then parts[#parts + 1] = previous .. ": Previous" end
        if nextChoice ~= "" then parts[#parts + 1] = nextChoice .. ": Next" end
        if activate ~= "" then parts[#parts + 1] = activate .. ": Confirm" end
        if cancel ~= "" then parts[#parts + 1] = cancel .. ": Cancel" end
        local choices = {}
        if save ~= "" then choices[#choices + 1] = save .. ": Save" end
        if discard ~= "" then choices[#choices + 1] = discard .. ": Discard" end
        if cancelChoice ~= "" then choices[#choices + 1] = cancelChoice .. ": Cancel" end
        if #choices > 0 then parts[#parts + 1] = table.concat(choices, "  ") end
        return table.concat(parts, "    ")
    end

    local function buildLegacyQuitSpec()
        local tokens = {
            { label = "Unsaved!", fg = isColor and "0" or "f", gap = 1 },
        }
        for index, choice in ipairs(quitChoices) do
            local selected = index == selectedButton
            tokens[#tokens + 1] = {
                id = choice.id,
                label = selected and ((choice.shortcut and ("[" .. choice.shortcut .. "]") or "") .. choice.label)
                    or ((choice.shortcut and (" " .. choice.shortcut .. "  ") or " ") .. choice.label),
                fg = selected and (isColor and "f" or "0") or (isColor and "4" or "f"),
                bg = selected and (isColor and "4" or "f") or (isColor and "7" or "0"),
                gap = 1,
            }
        end
        return { kind = "tokens", tokens = tokens }
    end

    local function drawQuitPrompt(redrawEditor)
        if redrawEditor then
            invalidateScreen()
            render()
        end
        if sharedUi and type(sharedUi.drawDialog) == "function" then
            local ok, bounds = sharedUi:drawDialog({
                title = "Unsaved changes",
                message = {
                    "Save your changes before leaving the editor?",
                    buildDialogInstructions(),
                },
                buttons = quitChoices,
                selectedButton = selectedButton,
                maxWidth = math.min(math.max(12, W - 2), 44),
                height = H,
            })
            if ok then
                tty.setCursorBlink(ttyId, false)
                return bounds
            end
        end
        render(buildLegacyQuitSpec())
        return nil
    end

    local function finishChoice(choice)
        if choice == "save" then
            if handleSave(false) then state.running = false end
        elseif choice == "discard" then
            state.running = false
        else
            setStatus("Quit cancelled", "8")
        end
    end

    local function moveSelection(delta)
        local count = #quitChoices
        if count < 1 then return false end
        local nextIndex = ((selectedButton - 1 + delta) % count) + 1
        if nextIndex == selectedButton then return false end
        selectedButton = nextIndex
        dialogBounds = drawQuitPrompt(false)
        return true
    end

    local function runDialogLoop()
        dialogBounds = drawQuitPrompt(true)
        while true do
            local msg = sys.ipc.recv()
            if msg and msg.topic == "proc.signal" then
                return "cancel"
            elseif msg and msg.topic == "tty.ready" then
                reattachTTY()
                dialogBounds = drawQuitPrompt(true)
            elseif msg and msg.topic == "tty.input" then
                local input = msg.payload
                if input.ev == "term_resize" then
                    W, H = tty.getSize()
                    updateDesiredVisX()
                    invalidateScreen()
                    dialogBounds = drawQuitPrompt(true)
                elseif input.ev == "ctrl_menu" then
                    return "cancel"
                elseif input.ev == "mouse_click" and input.p1 == 1 then
                    local choice
                    if dialogBounds and type(dialogBounds.buttons) == "table" then
                        for _, button in ipairs(dialogBounds.buttons) do
                            if not button.disabled and input.p3 == button.y
                                and input.p2 >= button.x1 and input.p2 <= button.x2 then
                                choice = button.id
                                break
                            end
                        end
                    else
                        for _, button in ipairs(barButtons) do
                            if input.p3 == button.y and input.p2 >= button.x1 and input.p2 <= button.x2 then
                                choice = button.id
                                break
                            end
                        end
                    end
                    if choice then return choice end
                elseif input.ev == "key" or input.ev == "char" then
                    local status, action = resolveEditorKey(input, false)
                    if status == "matched" then
                        if action.id == "dialog.previous" then
                            moveSelection(-1)
                        elseif action.id == "dialog.next" then
                            moveSelection(1)
                        elseif action.id == "dialog.activate" then
                            local selected = quitChoices[selectedButton]
                            return selected and selected.id or "cancel"
                        elseif action.id == "dialog.save" then
                            return "save"
                        elseif action.id == "dialog.discard" then
                            return "discard"
                        elseif action.id == "dialog.cancel" or action.id == "app.cancel" then
                            return "cancel"
                        end
                    elseif status == "error" then
                        setStatus("Dialog keymap error: " .. tostring(action and action.message or "invalid event"), "e")
                        dialogBounds = drawQuitPrompt(false)
                    end
                end
            end
        end
    end

    local choice = runDialogLoop()
    popEditorKeyContext(contextToken)
    finishChoice(choice)
end

local function toggleWordWrap()
    state.wordWrap = not state.wordWrap
    state.scrollX = 0
    state.scrollSub = 0
    updateDesiredVisX()
    invalidateScreen()
    setStatus("Text wrap: " .. (state.wordWrap and "ON" or "OFF"), "9")
end

local function runAction(actionId)
    state.menuOpen = false
    syncEditorMenuContext()
    if actionId == "menu" then
        state.menuOpen = true
        syncEditorMenuContext()
        state.menuIdx = 1
        state.statusMsg = nil
    elseif actionId == "save" then
        handleSave(false)
    elseif actionId == "saveas" then
        handleSave(true)
    elseif actionId == "find" then
        local q = promptInput("Find: ", state.lastSearch)
        if q and #q > 0 then
            state.lastSearch = q
            findNext(q, false)
        else
            setStatus("Search cancelled", "8")
        end
    elseif actionId == "goto" then
        local ans = promptInput("Line (1-" .. #state.lines .. "): ", "")
        local n = tonumber(ans)
        if n then
            state.cy = math.max(1, math.min(#state.lines, math.floor(n)))
            state.cx = 1
            updateDesiredVisX()
            setStatus("Line " .. state.cy, "9")
        elseif ans ~= nil then
            setStatus("Invalid line number", "e")
        end
    elseif actionId == "check" then
        checkLuaSyntax()
    elseif actionId == "wrap" then
        toggleWordWrap()
    elseif actionId == "help" then
        showHelp()
    elseif actionId == "quit" then
        handleQuit()
    end
end

local function moveVertical(deltaRows)
    local textW = getTextW()
    if not state.wordWrap then
        local target = state.cy + deltaRows
        if target < 1 then
            state.cy = 1
            state.cx = 1
            updateDesiredVisX()
        elseif target > #state.lines then
            state.cy = #state.lines
            state.cx = #state.lines[state.cy] + 1
            updateDesiredVisX()
        else
            state.cy = target
            state.cx = visToCol(state.lines[state.cy], state.desiredVisX)
        end
        return
    end

    local curSub = getCursorSubRow(textW)
    local nextLine, nextSub = stepVisualPos(state.cy, curSub, deltaRows, textW)
    if nextLine == state.cy and nextSub == curSub then
        if deltaRows < 0 then
            state.cx = 1
        else
            state.cx = #state.lines[state.cy] + 1
        end
        updateDesiredVisX()
        return
    end

    state.cy = nextLine
    local line = state.lines[state.cy]
    local vlen = lineVisLen(line)
    local desiredCol = math.max(1, math.min(textW, state.desiredVisX))
    local targetVis = math.min(vlen + 1, nextSub * textW + desiredCol)
    state.cx = visToCol(line, targetVis)
end

sys.proc.trap(SIGINT, true)
sys.ipc.subscribe("tty.ready")

loadFile(filePath)
state.cy = math.max(1, math.min(#state.lines, initialLine))
state.cx = 1
updateDesiredVisX()

if tty.enterAltScreen then
    enteredAlt = (tty.enterAltScreen(ttyId) == true)
end
if not enteredAlt then
    tty.clear(ttyId)
end

local function applyEditorKeyAction(action)
    if type(action) ~= "table" then return false end
    local id = action.id
    if id == "app.quit" then
        runAction("quit")
    elseif id == "file.save" then
        runAction("save")
    elseif id == "file.save_as" then
        runAction("saveas")
    elseif id == "search.open" then
        runAction("find")
    elseif id == "search.next" then
        findNext(state.lastSearch, true)
    elseif id == "edit.goto_line" then
        runAction("goto")
    elseif id == "edit.check" then
        runAction("check")
    elseif id == "edit.toggle_wrap" then
        runAction("wrap")
    elseif id == "help.open" then
        runAction("help")
    elseif id == "edit.toggle_line_numbers" then
        state.showLineNums = not state.showLineNums
        updateDesiredVisX()
        invalidateScreen()
        setStatus("Line numbers: " .. (state.showLineNums and "ON" or "OFF"), "9")
    elseif id == "edit.undo" then
        doUndo()
    elseif id == "edit.redo" then
        doRedo()
    elseif id == "edit.cut_line" then
        cutLine()
    elseif id == "edit.paste_line" then
        pasteLine()
    elseif id == "nav.left" then
        state.statusMsg = nil
        if state.cx > 1 then state.cx = state.cx - 1
        elseif state.cy > 1 then state.cy = state.cy - 1; state.cx = #state.lines[state.cy] + 1 end
        updateDesiredVisX()
    elseif id == "nav.right" then
        state.statusMsg = nil
        if state.cx <= #state.lines[state.cy] then state.cx = state.cx + 1
        elseif state.cy < #state.lines then state.cy = state.cy + 1; state.cx = 1 end
        updateDesiredVisX()
    elseif id == "nav.up" then
        state.statusMsg = nil
        moveVertical(-1)
    elseif id == "nav.down" then
        state.statusMsg = nil
        moveVertical(1)
    elseif id == "view.top" then
        if action.bindingId == "editor.cursor.ctrl_home" then
            state.cy, state.cx = 1, 1
        else
            local first = state.lines[state.cy]:find("%S")
            state.cx = (first and state.cx ~= first) and first or 1
        end
        updateDesiredVisX()
    elseif id == "view.bottom" then
        if action.bindingId == "editor.cursor.ctrl_end" then
            state.cy = #state.lines
            state.cx = #state.lines[state.cy] + 1
        else
            state.cx = #state.lines[state.cy] + 1
        end
        updateDesiredVisX()
    elseif id == "view.page_up" or id == "view.page_down" then
        local step = math.max(1, getViewH() - 1)
        local direction = id == "view.page_up" and -1 or 1
        local textW = getTextW()
        state.scrollLine, state.scrollSub = stepVisualPos(
            state.scrollLine, state.scrollSub, direction * step, textW
        )
        moveVertical(direction * step)
    elseif id == "edit.insert_newline" then
        state.statusMsg = nil
        insertNewLine()
    elseif id == "edit.insert_tab" then
        state.statusMsg = nil
        insertTab()
    elseif id == "edit.backspace" then
        state.statusMsg = nil
        doBackspace()
    elseif id == "edit.delete" then
        state.statusMsg = nil
        doDelete()
    else
        return false
    end
    if state.running then render() end
    return true
end

local okRun, runErr = xpcall(function()
    render()

    while state.running do
        local msg = sys.ipc.recv()
        if msg and msg.topic == "proc.signal" and msg.payload and msg.payload.signal == SIGINT then
            state.menuOpen = false
            setStatus("^C | Press Ctrl or click here for menu", "4")
            render()
        elseif msg and msg.topic == "tty.ready" then
            reattachTTY()
            render()
        elseif msg and msg.topic == "tty.input" then
            local p = msg.payload
            local ev = p.ev

            if ev == "term_resize" then
                W, H = tty.getSize()
                updateDesiredVisX()
                invalidateScreen()
                render()

            elseif ev == "ctrl_menu" then
                state.menuOpen = not state.menuOpen
                if state.menuOpen then state.statusMsg = nil end
                render()

            elseif ev == "mouse_click" and p.p1 == 1 then
                local clickX, clickY = p.p2, p.p3
                local bottomStartY = H - state.bottomH + 1
                if clickY >= bottomStartY and clickY <= H then
                    if state.menuOpen then
                        local hitBtn = false
                        for _, btn in ipairs(barButtons) do
                            if clickY == btn.y and clickX >= btn.x1 and clickX <= btn.x2 then
                                hitBtn = true
                                runAction(btn.id)
                                break
                            end
                        end
                        if not hitBtn then
                            state.menuOpen = false
                        end
                    else
                        state.statusMsg = nil
                        state.menuOpen = true
                        state.menuIdx = 1
                    end
                    if state.running then render() end
                elseif clickY >= 2 and clickY < bottomStartY then
                    state.menuOpen = false
                    state.statusMsg = nil
                    local entry = rowMap[clickY - 1]
                    if entry then
                        state.cy = entry.line
                        local gw = getGutterW()
                        local textW = getTextW()
                        local localCol = (clickX > gw) and (clickX - gw) or 1
                        local visX = state.wordWrap
                            and (entry.sub * textW + localCol)
                            or (state.scrollX + localCol)
                        state.cx = visToCol(state.lines[state.cy], visX)
                        updateDesiredVisX()
                    end
                    render()
                end

            elseif ev == "mouse_scroll" then
                state.menuOpen = false
                local dir = p.p1 or 0
                local textW = getTextW()
                local viewH = getViewH()
                local newL, newS = stepVisualPos(
                    state.scrollLine, state.scrollSub, dir * 3, textW
                )
                local lastLine = #state.lines
                local lastSub = getLineVisRows(lastLine, textW) - 1
                local maxL, maxS = stepVisualPos(lastLine, lastSub, -(viewH - 1), textW)
                if newL > maxL or (newL == maxL and newS > maxS) then
                    newL, newS = maxL, maxS
                end
                state.scrollLine, state.scrollSub = newL, newS

                local curSub = getCursorSubRow(textW)
                if state.cy < state.scrollLine or (state.cy == state.scrollLine and curSub < state.scrollSub) then
                    state.cy = state.scrollLine
                    local targetVis = state.wordWrap
                        and (state.scrollSub * textW + math.min(textW, state.desiredVisX))
                        or state.desiredVisX
                    state.cx = visToCol(state.lines[state.cy], targetVis)
                else
                    local botL, botS = stepVisualPos(state.scrollLine, state.scrollSub, viewH - 1, textW)
                    if state.cy > botL or (state.cy == botL and curSub > botS) then
                        state.cy = botL
                        local targetVis = state.wordWrap
                            and (botS * textW + math.min(textW, state.desiredVisX))
                            or state.desiredVisX
                        state.cx = visToCol(state.lines[state.cy], targetVis)
                    end
                end
                render()

            elseif state.menuOpen then
                if ev == "key" then
                    local status, action = resolveEditorKey(p, false)
                    if status == "matched" then
                        if action.id == "menu.previous" then
                            state.menuIdx = ((state.menuIdx - 2) % #MENU_ITEMS) + 1
                            render()
                        elseif action.id == "menu.next" then
                            state.menuIdx = (state.menuIdx % #MENU_ITEMS) + 1
                            render()
                        elseif action.id == "menu.activate" then
                            runAction(MENU_ITEMS[state.menuIdx].id)
                            if state.running then render() end
                        elseif action.id == "menu.close" or action.id == "app.cancel" then
                            state.menuOpen = false
                            render()
                        end
                    elseif status == "error" then
                        setStatus("Menu keymap error: " .. tostring(action and action.message or "invalid event"), "e")
                        render()
                    end
                elseif ev == "char" and type(p.p1) == "string" then
                    local status, action = resolveEditorKey(p, false)
                    if status == "matched" then
                        if action.id == "menu.activate" then
                            runAction(MENU_ITEMS[state.menuIdx].id)
                            if state.running then render() end
                        end
                    elseif status == "suppressed" then
                    elseif status == "error" then
                        setStatus("Menu keymap error: " .. tostring(action and action.message or "invalid event"), "e")
                        render()
                    elseif status == "unhandled" then
                        local b = p.p1:byte(1)
                        if b and b >= 32 and b ~= 127 then
                            state.menuOpen = false
                            state.statusMsg = nil
                            insertText(p.p1)
                            render()
                        end
                    end
                end

            elseif ev == "char" and type(p.p1) == "string" then
                local status, action = resolveEditorKey(p, true)
                if status == "matched" then
                    applyEditorKeyAction(action)
                elseif status == "suppressed" then
                    setStatus("Keymap input error: " .. tostring(action and action.message or "invalid event"), "e")
                    render()
                elseif status == "unhandled" then
                    local b = p.p1:byte(1)
                    if b and b >= 32 and b ~= 127 then
                        state.statusMsg = nil
                        insertText(p.p1)
                        render()
                    end
                end

            elseif ev == "paste" and type(p.p1) == "string" then
                state.statusMsg = nil
                insertText(p.p1)
                render()

            elseif ev == "key" then
                local status, action = resolveEditorKey(p, true)
                if status == "matched" then
                    applyEditorKeyAction(action)
                elseif status == "error" then
                    setStatus("Keymap input error: " .. tostring(action and action.message or "invalid event"), "e")
                    render()
                end
            end
        end
    end
end, function(e)
    return tostring(e)
end)

if tty then
    local left = (enteredAlt and tty.leaveAltScreen) and (tty.leaveAltScreen(ttyId) == true) or false
    if not left then
        tty.clear(ttyId)
        tty.setCursorBlink(ttyId, true)
    end
end

if not okRun then
    sys.io.err("edit: fatal error: " .. tostring(runErr))
    sys.proc.exit(1)
end