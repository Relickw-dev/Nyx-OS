local sys = ...
local passed = true

local function log(message)
    sys.io.writeLine(tostring(message), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. tostring(id) .. (detail and (": " .. tostring(detail)) or ""))
        passed = false
    end
    return condition
end

local function readSource(path)
    local handle, openErr = sys.fs.open(path, "r")
    if not handle then return nil, openErr end
    local readOK, source, readErr = pcall(handle.readAll)
    local closeOK, closeResult, closeErr = pcall(handle.close)
    if not readOK then return nil, source end
    if type(source) ~= "string" then return nil, readErr or "readAll returned no source" end
    if not closeOK then return nil, closeResult end
    if closeResult == false then return nil, closeErr or "close returned false" end
    return source
end

local source, sourceErr = readSource("/bin/man.lua")
check(650, type(source) == "string", "cannot read man application: " .. tostring(sourceErr))
if type(source) ~= "string" then
    sys.proc.exit(1)
    return
end

local uiOK, uiLibrary = pcall(sys.lib.require, "ui")
check(651, uiOK and type(uiLibrary) == "table" and type(uiLibrary.create) == "function",
    "shared UI toolkit is unavailable")
if not uiOK or type(uiLibrary) ~= "table" or type(uiLibrary.create) ~= "function" then
    sys.proc.exit(1)
    return
end

local function newTTY(width, height)
    local currentWidth, currentHeight = width, height
    local lines, cursorX, cursorY = {}, 1, 1
    local function clearLines()
        for row = 1, currentHeight do lines[row] = string.rep(" ", currentWidth) end
    end
    clearLines()

    local tty = {}
    function tty.getSize() return currentWidth, currentHeight end
    function tty.clear()
        clearLines()
        return true
    end
    function tty.setSize(newWidth, newHeight)
        currentWidth = math.max(1, math.floor(tonumber(newWidth) or currentWidth))
        currentHeight = math.max(1, math.floor(tonumber(newHeight) or currentHeight))
        clearLines()
        return true
    end
    function tty.blitRow(_, row, text)
        if row < 1 or row > currentHeight then return false, "row out of range" end
        lines[row] = tostring(text):sub(1, currentWidth)
            .. string.rep(" ", math.max(0, currentWidth - #tostring(text)))
        return true
    end
    function tty.setCursor(_, x, y)
        cursorX, cursorY = x, y
        return true
    end
    function tty.write(_, text)
        if cursorY < 1 or cursorY > currentHeight then return false, "row out of range" end
        text = tostring(text or "")
        local line = lines[cursorY] or string.rep(" ", currentWidth)
        local before = line:sub(1, cursorX - 1)
        local after = line:sub(cursorX + #text)
        lines[cursorY] = (before .. text .. after):sub(1, currentWidth)
        cursorX = cursorX + #text
        return true
    end
    function tty.setCursorBlink() return true end
    function tty.enterAltScreen() return true end
    function tty.leaveAltScreen() return true end
    return tty, lines, function(newWidth, newHeight) return tty.setSize(newWidth, newHeight) end
end

local function buildEnvironment(tty, setSize, events, exitState, errors)
    local queue = {}
    for index = 1, #events do
        queue[index] = { topic = "tty.input", payload = events[index] }
    end
    local cursor = 0
    return {
        version = sys.version,
        keys = sys.keys,
        signals = sys.signals,
        registry = {
            get = function(name)
                if name == "tty" then return tty end
                return nil
            end,
        },
        proc = {
            self = function() return { pid = 650, ppid = 1, tty = 1 } end,
            trap = function() return true end,
            exit = function(code) exitState.code = code end,
        },
        ipc = {
            subscribe = function() return true end,
            recv = function()
                cursor = cursor + 1
                local message = queue[cursor]
                if not message then error("man UI test input queue exhausted before application exit") end
                local resize = message and message.topic == "tty.input"
                    and message.payload and message.payload.resize
                if resize and type(setSize) == "function" then
                    setSize(resize[1], resize[2])
                end
                return message
            end,
        },
        fs = {
            list = sys.fs.list,
            exists = sys.fs.exists,
            isDir = sys.fs.isDir,
        },
        lib = { require = sys.lib.require },
        io = {
            err = function(message) errors[#errors + 1] = tostring(message) end,
        },
        log = {
            err = function(_, message) errors[#errors + 1] = tostring(message) end,
            warn = function(_, message) errors[#errors + 1] = "WARN: " .. tostring(message) end,
        },
    }, function() return cursor end
end

local function executeMan(width, height, events, topic, allowEarlyExit)
    local tty, lines, setSize = newTTY(width, height)
    local exitState, errors = {}, {}
    local fakeSys, consumed = buildEnvironment(tty, setSize, events, exitState, errors)
    local env = {
        assert = assert, error = error, ipairs = ipairs, pairs = pairs, next = next,
        pcall = pcall, xpcall = xpcall, select = select, tonumber = tonumber,
        tostring = tostring, type = type, math = math, string = string, table = table,
    }
    setmetatable(env, { __index = _G })
    local chunk, compileErr = load(source, "@/bin/man.lua", "t", env)
    if type(chunk) ~= "function" then
        return false, "compile: " .. tostring(compileErr), lines, errors, 0
    end
    local runOK, runErr = pcall(chunk, fakeSys, topic)
    local used = consumed()
    if not runOK then
        return false, "runtime: " .. tostring(runErr), lines, errors, used
    end
    if exitState.code ~= 0 then
        return false, "exit=" .. tostring(exitState.code)
            .. (#errors > 0 and (" errors=" .. table.concat(errors, " | ")) or ""),
            lines, errors, used
    end
    if used ~= #events and allowEarlyExit ~= true then
        return false, "consumed " .. tostring(used) .. "/" .. tostring(#events) .. " input events",
            lines, errors, used
    end
    return true, nil, lines, errors, used
end

local function probeButton(tty, width, row, items, wantedId, options)
    local instance, createErr = uiLibrary.create(tty, 1)
    if type(instance) ~= "table" then return nil, createErr end
    local ok, meta = instance:drawButtonBar(row, items, options or {
        align = "center", gap = 2, padding = 1,
    })
    if ok ~= true or type(meta) ~= "table" then return nil, meta end
    for _, button in ipairs(meta.buttons or {}) do
        if button.id == wantedId then return math.floor((button.x1 + button.x2) / 2) end
    end
    return nil, "button hitbox not found: " .. tostring(wantedId)
end

local function probeCommandButton(tty, width, row, items, wantedId, options)
    local instance, createErr = uiLibrary.create(tty, 1)
    if type(instance) ~= "table" then return nil, createErr end
    local clickableItems = {}
    for index, item in ipairs(items or {}) do
        local copy = {}
        for key, value in pairs(item) do copy[key] = value end
        if copy.static ~= true then copy.clickable = true end
        clickableItems[index] = copy
    end
    local ok, meta = instance:drawCommandBar(row, clickableItems,
        options or { gap = 2, align = "left" })
    if ok ~= true or type(meta) ~= "table" then return nil, meta end
    for _, button in ipairs(meta.buttons or {}) do
        if button.id == wantedId then return math.floor((button.x1 + button.x2) / 2) end
    end
    return nil, "command hitbox not visible: " .. tostring(wantedId)
end

local wideTTY = newTTY(80, 20)
local wideNextX, wideNextErr = probeButton(wideTTY, 80, 2, {
    { id = "previous", label = "<" },
    { id = "category", label = "ALL TOPICS", active = true },
    { id = "next", label = ">" },
}, "next")
local wideEvents = {
    { ev = "mouse_click", p1 = 1, p2 = wideNextX or 1, p3 = 2 },
    { ev = "mouse_click", p1 = 1, p2 = 10, p3 = 3 },
    { ev = "paste", p1 = "echo" },
    { ev = "key", p1 = sys.keys.enter, p2 = false, ctrl = false, alt = false, shift = false },
    { ev = "mouse_click", p1 = 1, p2 = 2, p3 = 5 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local wideOK, wideErr, wideLines, wideErrors = executeMan(80, 20, wideEvents)
check(652, wideNextX ~= nil and wideOK,
    "wide layout category/search/list controls failed: " .. tostring(wideErr or wideNextErr)
        .. " " .. table.concat(wideErrors or {}, " | "))
if wideOK then
    local rightHeader = (wideLines[4] or ""):sub(29)
    local rightBody = (wideLines[5] or ""):sub(29)
    check(653, rightHeader:find("DETAILS", 1, true) ~= nil
        and not rightHeader:find("echo", 1, true)
        and rightBody:lower():find("echo", 1, true) == nil,
        "wide detail pane repeats the selected topic title")
    check(654, (wideLines[2] or ""):find("SHELL & OUTPUT", 1, true) ~= nil,
        "clicking the category next button did not change the active category")
end

local compactTTY = newTTY(40, 12)
local compactNextX, compactNextErr = probeButton(compactTTY, 40, 2, {
    { id = "previous", label = "<" },
    { id = "category", label = "All", active = true },
    { id = "next", label = ">" },
}, "next")
local compactBackX, compactBackErr = probeButton(compactTTY, 40, 4, {
    { id = "back", label = "< Topics" },
    { id = "title", label = "echo", static = true },
}, "back", { align = "left", gap = 2, padding = 1 })
local compactEvents = {
    { ev = "mouse_click", p1 = 1, p2 = compactNextX or 1, p3 = 2 },
    { ev = "mouse_click", p1 = 1, p2 = 10, p3 = 3 },
    { ev = "paste", p1 = "echo" },
    { ev = "key", p1 = sys.keys.enter, p2 = false, ctrl = false, alt = false, shift = false },
    { ev = "mouse_click", p1 = 1, p2 = 2, p3 = 5 },
    { ev = "mouse_click", p1 = 1, p2 = compactBackX or 1, p3 = 4 },
    { ev = "mouse_click", p1 = 1, p2 = 2, p3 = 5 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local compactOK, compactErr, compactLines, compactErrors = executeMan(40, 12, compactEvents)
check(655, compactNextX ~= nil and compactBackX ~= nil and compactOK,
    "compact layout search/open/back/reopen controls failed: "
        .. tostring(compactErr or compactNextErr or compactBackErr)
        .. " " .. table.concat(compactErrors or {}, " | "))
if compactOK then
    local titleRow = compactLines[4] or ""
    local bodyRow = compactLines[5] or ""
    check(656, titleRow:find("< Topics", 1, true) ~= nil
        and titleRow:find("echo", 1, true) ~= nil
        and not bodyRow:lower():find("echo", 1, true),
        "compact detail title/back button is duplicated, missing or misaligned")
end

local footerTTY = newTTY(40, 12)
local footerFindX, footerFindErr = probeCommandButton(footerTTY, 40, 12, {
    { id = "open", label = "Open", shortcut = "Enter", priority = 90 },
    { id = "find", label = "Find", shortcut = "Ctrl+F", priority = 80 },
    { id = "quit", label = "Quit", shortcut = "q", priority = 100 },
}, "find", { gap = 2, align = "left" })
local footerEvents = {
    { ev = "mouse_click", p1 = 1, p2 = footerFindX or 1, p3 = 12 },
    { ev = "paste", p1 = "ignore case" },
    { ev = "key", p1 = sys.keys.enter, p2 = false, ctrl = false, alt = false, shift = false },
    { ev = "mouse_click", p1 = 1, p2 = 2, p3 = 5 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local footerOK, footerErr, footerLines, footerErrors = executeMan(40, 12, footerEvents)
check(657, footerFindX ~= nil and footerOK,
    "footer Find button did not activate search: " .. tostring(footerErr or footerFindErr)
        .. " " .. table.concat(footerErrors or {}, " | "))
if footerOK then
    check(658, (footerLines[4] or ""):find("< Topics", 1, true) ~= nil
        and (footerLines[4] or ""):find("grep", 1, true) ~= nil,
        "footer Find/search/list flow did not open the filtered grep entry: "
            .. "x=" .. tostring(footerFindX) .. " row12=" .. tostring(footerLines[12] or "")
            .. " | " .. tostring(footerLines[4] or "") .. " | " .. tostring(footerLines[5] or ""))
end

local footerOpenTTY = newTTY(40, 12)
local footerOpenX, footerOpenErr = probeCommandButton(footerOpenTTY, 40, 12, {
    { id = "open", label = "Open", shortcut = "Enter", priority = 90 },
    { id = "find", label = "Find", shortcut = "Ctrl+F", priority = 80 },
    { id = "quit", label = "Quit", shortcut = "q", priority = 100 },
}, "open", { gap = 2, align = "left" })
local footerOpenEvents = {
    { ev = "mouse_click", p1 = 1, p2 = footerOpenX or 1, p3 = 12 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local footerOpenOK, footerOpenRuntimeErr, footerOpenLines = executeMan(40, 12, footerOpenEvents)
check(663, footerOpenX ~= nil and footerOpenOK
    and (footerOpenLines[4] or ""):find("< Topics", 1, true) ~= nil,
    "compact footer Open button failed: " .. tostring(footerOpenRuntimeErr or footerOpenErr))

local wideFooterTTY = newTTY(80, 20)
local wideDetailsX, wideDetailsErr = probeCommandButton(wideFooterTTY, 80, 20, {
    { id = "topics", label = "Topics", shortcut = "Esc", priority = 90 },
    { id = "top", label = "Top", shortcut = "Home", priority = 60 },
    { id = "bottom", label = "Bottom", shortcut = "End", priority = 60 },
    { id = "find", label = "Find", shortcut = "Ctrl+F", priority = 80 },
    { id = "quit", label = "Quit", shortcut = "q", priority = 100 },
}, "topics", { gap = 2, align = "left" })
local wideFooterEvents = {
    { ev = "mouse_click", p1 = 1, p2 = wideDetailsX or 1, p3 = 20 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local wideFooterOK, wideFooterRuntimeErr, wideFooterLines = executeMan(80, 20, wideFooterEvents)
check(664, wideDetailsX ~= nil and wideFooterOK
    and (wideFooterLines[20] or ""):find("Topics", 1, true) ~= nil,
    "wide footer Details button did not switch to Topics: "
        .. tostring(wideFooterRuntimeErr or wideDetailsErr))

local detailBottomTTY = newTTY(40, 12)
local detailBottomX, detailBottomErr = probeCommandButton(detailBottomTTY, 40, 12, {
    { id = "top", label = "Top", shortcut = "Home", priority = 60 },
    { id = "bottom", label = "Bottom", shortcut = "End", priority = 60 },
    { id = "find", label = "Find", shortcut = "Ctrl+F", priority = 80 },
    { id = "quit", label = "Quit", shortcut = "q", priority = 100 },
}, "bottom", { gap = 2, align = "left" })
local detailTopTTY = newTTY(40, 12)
local detailTopX, detailTopErr = probeCommandButton(detailTopTTY, 40, 12, {
    { id = "top", label = "Top", shortcut = "Home", priority = 60 },
    { id = "bottom", label = "Bottom", shortcut = "End", priority = 60 },
    { id = "find", label = "Find", shortcut = "Ctrl+F", priority = 80 },
    { id = "quit", label = "Quit", shortcut = "q", priority = 100 },
}, "top", { gap = 2, align = "left" })
local detailScrollEvents = {
    { ev = "mouse_click", p1 = 1, p2 = detailBottomX or 1, p3 = 12 },
    { ev = "mouse_click", p1 = 1, p2 = detailTopX or 1, p3 = 12 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local detailScrollOK, detailScrollErr, detailScrollLines = executeMan(40, 12, detailScrollEvents, "rm")
check(666, detailBottomX ~= nil and detailTopX ~= nil and detailScrollOK
    and (detailScrollLines[5] or ""):find("Remove files", 1, true) ~= nil,
    "compact detail Top/Bottom controls failed: " .. tostring(detailScrollErr or detailBottomErr or detailTopErr))

local quitTTY = newTTY(40, 12)
local quitX, quitErr = probeCommandButton(quitTTY, 40, 12, {
    { id = "open", label = "Open", shortcut = "Enter", priority = 90 },
    { id = "find", label = "Find", shortcut = "Ctrl+F", priority = 80 },
    { id = "quit", label = "Quit", shortcut = "q", priority = 100 },
}, "quit", { gap = 2, align = "left" })
local quitEvents = {
    { ev = "mouse_click", p1 = 1, p2 = quitX or 1, p3 = 12 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false }, 
}
local quitOK, quitRuntimeErr, _, _, quitConsumed = executeMan(40, 12, quitEvents, nil, true)
check(667, quitX ~= nil and quitOK and quitConsumed == 1,
    "compact Quit button did not terminate the application: " .. tostring(quitRuntimeErr or quitErr))

local longSearchEvents = {
    { ev = "mouse_click", p1 = 1, p2 = 10, p3 = 3 },
    { ev = "paste", p1 = "a query longer than the visible search input field" },
    { ev = "mouse_click", p1 = 1, p2 = 30, p3 = 3 },
    { ev = "key", p1 = sys.keys.x, p2 = false, ctrl = false, alt = false, shift = false },
    { ev = "char", p1 = "x", ctrl = false, alt = false, shift = false, altGrCandidate = false },
    { ev = "key", p1 = sys.keys.escape, p2 = false, ctrl = false, alt = false, shift = false },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local longSearchOK, longSearchErr = executeMan(40, 12, longSearchEvents)
check(665, longSearchOK,
    "clicking within a horizontally scrolled search input failed: " .. tostring(longSearchErr))

local guideEvents = { { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false } }
local guideOK, guideErr, guideLines, guideErrors = executeMan(40, 12, guideEvents, "shell")
check(661, guideOK,
    "could not open a subsystem guide: " .. tostring(guideErr)
        .. " " .. table.concat(guideErrors or {}, " | "))
if guideOK then
    local guideHeader = guideLines[4] or ""
    local guideBody = table.concat({
        guideLines[5] or "", guideLines[6] or "", guideLines[7] or "",
        guideLines[8] or "", guideLines[9] or "", guideLines[10] or "",
    }, " ")
    check(662, guideHeader:find("Shell", 1, true) ~= nil
        and not guideBody:find("Shell", 1, true),
        "guide title is duplicated in the detail body")
end

local resizeEvents = {
    { ev = "term_resize", p1 = 40, p2 = 12, resize = { 40, 12 } },
    { ev = "term_resize", p1 = 80, p2 = 20, resize = { 80, 20 } },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local resizeOK, resizeErr, resizeLines, resizeErrors = executeMan(80, 20, resizeEvents, "echo")
check(659, resizeOK,
    "wide -> compact -> wide resize failed: " .. tostring(resizeErr)
        .. " " .. table.concat(resizeErrors or {}, " | "))
if resizeOK then
    local resizedHeader = (resizeLines[4] or ""):sub(29)
    local selectedTopicVisible = false
    for row = 5, #resizeLines do
        if (resizeLines[row] or ""):sub(1, 25):find("echo", 1, true) then
            selectedTopicVisible = true
            break
        end
    end
    check(660, resizedHeader:find("DETAILS", 1, true) ~= nil and selectedTopicVisible,
        "selected topic was lost after resizing back to wide layout")
end

local categoryPillTTY = newTTY(40, 12)
local categoryPillX, categoryPillErr = probeButton(categoryPillTTY, 40, 2, {
    { id = "previous", label = "<" },
    { id = "category", label = "All", active = true },
    { id = "next", label = ">" },
}, "category", { align = "center", gap = 2, padding = 1 })
local categoryPillEvents = {
    { ev = "mouse_click", p1 = 1, p2 = categoryPillX or 1, p3 = 2 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}
local categoryPillOK, categoryPillRuntimeErr, categoryPillLines = executeMan(40, 12, categoryPillEvents)
check(668, categoryPillX ~= nil and categoryPillOK
    and (categoryPillLines[2] or ""):find("Shell", 1, true) ~= nil,
    "category label click did not advance to the next category: "
        .. tostring(categoryPillRuntimeErr or categoryPillErr))

local function searchFooterScenario(buttonId)
    local testTTY = newTTY(40, 12)
    local buttonX, buttonErr = probeCommandButton(testTTY, 40, 12, {
        { id = "apply", label = "Apply", shortcut = "Enter", priority = 100 },
        { id = "clear", label = "Clear", priority = 40 },
        { id = "cancel", label = "Cancel", shortcut = "Esc", priority = 90 },
        { id = "quit", label = "Quit", priority = 80 },
    }, buttonId, { gap = 2, align = "left" })
    local events = {
        { ev = "mouse_click", p1 = 1, p2 = 10, p3 = 3 },
        { ev = "paste", p1 = "echo" },
        { ev = "mouse_click", p1 = 1, p2 = buttonX or 1, p3 = 12 },
    }
    if buttonId == "clear" then
        events[#events + 1] = { ev = "key", p1 = sys.keys.escape, p2 = false, ctrl = false, alt = false, shift = false }
    end
    events[#events + 1] = { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false }
    local ok, runtimeErr, lines = executeMan(40, 12, events)
    return buttonX ~= nil and ok, runtimeErr or buttonErr, lines
end

local applyOK, applyErr, applyLines = searchFooterScenario("apply")
check(669, applyOK and (applyLines[3] or ""):find("echo", 1, true) ~= nil,
    "search Apply button failed: " .. tostring(applyErr))

local clearOK, clearErr, clearLines = searchFooterScenario("clear")
check(670, clearOK and not (clearLines[3] or ""):find("echo", 1, true),
    "search Clear button failed: " .. tostring(clearErr))

local cancelOK, cancelErr, cancelLines = searchFooterScenario("cancel")
check(671, cancelOK and not (cancelLines[3] or ""):find("echo", 1, true)
    and (cancelLines[3] or ""):find("press / or click to search", 1, true) ~= nil,
    "search Cancel button failed: " .. tostring(cancelErr))

local wideTopicOK, wideTopicErr, wideTopicLines = executeMan(80, 20,
    { { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false } }, "grep")
check(672, wideTopicOK
    and (wideTopicLines[4] or ""):sub(29):find("DETAILS", 1, true) ~= nil
    and (wideTopicLines[4] or ""):sub(29):find("grep", 1, true) == nil,
    "wide page repeats selected topic title: " .. tostring(wideTopicErr))

local categoryPreviousTTY = newTTY(40, 12)
local categoryPreviousX, categoryPreviousErr = probeButton(categoryPreviousTTY, 40, 2, {
    { id = "previous", label = "<" },
    { id = "category", label = "All", active = true },
    { id = "next", label = ">" },
}, "previous", { align = "center", gap = 2, padding = 1 })
local categoryPreviousOK, categoryPreviousRuntimeErr, categoryPreviousLines = executeMan(40, 12, {
    { ev = "mouse_click", p1 = 1, p2 = categoryPreviousX or 1, p3 = 2 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
})
check(673, categoryPreviousX ~= nil and categoryPreviousOK
    and (categoryPreviousLines[2] or ""):find("Guides", 1, true) ~= nil,
    "previous category button did not wrap to Guides: "
        .. tostring(categoryPreviousRuntimeErr or categoryPreviousErr))


local wideTopicsTTY = newTTY(80, 20)
local wideTopicsX, wideTopicsErr = probeCommandButton(wideTopicsTTY, 80, 20, {
    { id = "topics", label = "Topics", shortcut = "Esc", priority = 90 },
    { id = "top", label = "Top", shortcut = "Home", priority = 60 },
    { id = "bottom", label = "Bottom", shortcut = "End", priority = 60 },
    { id = "find", label = "Find", shortcut = "Ctrl+F", priority = 80 },
    { id = "quit", label = "Quit", shortcut = "q", priority = 100 },
}, "topics", { gap = 2, align = "left" })
local wideTopicsOK, wideTopicsRuntimeErr, wideTopicsLines = executeMan(80, 20, {
    { ev = "mouse_click", p1 = 1, p2 = wideTopicsX or 1, p3 = 20 },
    { ev = "key", p1 = sys.keys.q, p2 = false, ctrl = false, alt = false, shift = false },
}, "grep")
check(674, wideTopicsX ~= nil and wideTopicsOK
    and (wideTopicsLines[20] or ""):find("Details", 1, true) ~= nil,
    "wide Topics button did not restore the Details action: "
        .. tostring(wideTopicsRuntimeErr or wideTopicsErr))

if not passed then sys.proc.exit(1) end
sys.proc.exit(0)
