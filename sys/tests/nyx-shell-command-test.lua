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

local function contains(value, fragment)
    return type(value) == "string" and value:find(fragment, 1, true) ~= nil
end

local libraryOK, library = pcall(sys.lib.require, "shell_builtins")
check(600, libraryOK and type(library) == "table", "cannot load shell_builtins")
if not libraryOK or type(library) ~= "table" then
    sys.proc.exit(1)
end

local commands = library.commands or {}
local native = library.shellNativeCommands or {}
check(618, type(library.lookupCommand) == "function",
    "shared command resolver is not exported")

local function invoke(name, args)
    local output = {}
    local errors = {}
    local context = {
        stdout = {
            isTTY = false,
            write = function(value)
                output[#output + 1] = tostring(value)
                return true
            end,
        },
        out = function(value)
            output[#output + 1] = tostring(value or "") .. "\n"
            return true
        end,
        err = function(value)
            errors[#errors + 1] = tostring(value or "") .. "\n"
            return true
        end,
    }

    local handler = commands[name]
    if type(handler) ~= "function" then
        return false, nil, "", "missing command handler: " .. tostring(name)
    end

    local callOK, result = pcall(handler, sys, args, context)
    if not callOK then
        return false, nil, table.concat(output), table.concat(errors) .. tostring(result)
    end
    return true, result, table.concat(output), table.concat(errors)
end

local expectedShared = { "echo", "printf", "type" }
local sharedOK = true
for _, name in ipairs(expectedShared) do
    if type(commands[name]) ~= "function" or native[name] then sharedOK = false end
end
check(601, sharedOK, "shared built-in registration is inconsistent")

local expectedNative = { "history", "jobs", "fg", "bg", "wait", "keytest", "sudo" }
local nativeOK = true
for _, name in ipairs(expectedNative) do
    if native[name] ~= true then nativeOK = false end
end
for _, name in ipairs({ "history", "jobs", "fg", "bg", "wait", "keytest" }) do
    if commands[name] ~= nil then nativeOK = false end
end
check(602, nativeOK, "session commands leaked into the shared builtin table")

local echoOK, echoResult, echoOutput = invoke("echo", { "echo", "-n", "Nyx", "OS" })
check(603, echoOK and echoResult == true and echoOutput == "Nyx OS",
    "echo -n did not write the expected bytes")

local printfOK, printfResult, printfOutput = invoke("printf", {
    "printf", "pid=%d load=%.1f%%", "17", "1.5"
})
check(604, printfOK and printfResult == true and printfOutput == "pid=17 load=1.5%",
    "printf formatted output differs")

local badWidthOK, badWidthResult, _, badWidthError = invoke("printf", {
    "printf", "%99999s", "x"
})
check(605, badWidthOK and badWidthResult == false and contains(badWidthError, "width"),
    "printf did not reject an excessive field width")

local badNumberOK, badNumberResult, _, badNumberError = invoke("printf", {
    "printf", "%d", "not-a-number"
})
check(606, badNumberOK and badNumberResult == false and contains(badNumberError, "integer"),
    "printf did not reject an invalid integer conversion")

local extraArgOK, extraArgResult, _, extraArgError = invoke("printf", {
    "printf", "literal", "unused"
})
check(607, extraArgOK and extraArgResult == false and contains(extraArgError, "too many arguments"),
    "printf silently ignored an unused argument")

check(608, commands.which == nil and native.which ~= true,
    "deprecated which command is still registered")

local typeOK, typeResult, typeOutput = invoke("type", { "type", "printf", "fg", "grep" })
check(609, typeOK and typeResult == true
    and contains(typeOutput, "printf is a shared shell builtin")
    and contains(typeOutput, "fg is a shell-session command")
    and contains(typeOutput, "external NyxOS binary"),
    "type did not classify commands correctly")

local missingTypeOK, missingTypeResult, _, missingTypeError = invoke("type", {
    "type", "nyx-command-that-does-not-exist"
})
check(610, missingTypeOK and missingTypeResult == false and contains(missingTypeError, "not found"),
    "type did not report a missing command")

check(622, commands.help == nil,
    "legacy help builtin is still registered; man must be the documentation entry point")

local docsOK, docsLibrary = pcall(sys.lib.require, "manual_catalog")
local snapshotOK, docsSnapshot = false, nil
if docsOK and type(docsLibrary) == "table" and type(docsLibrary.getSnapshot) == "function" then
    snapshotOK, docsSnapshot = pcall(docsLibrary.getSnapshot)
end
local manDocOK = snapshotOK and type(docsSnapshot) == "table"
    and type(docsSnapshot.catalog) == "table"
    and type(docsSnapshot.catalog.man) == "table"
    and docsSnapshot.catalog.help == nil
    and type(docsSnapshot.guides) == "table"
    and type(docsSnapshot.guides.filesystem) == "table"
    and type(docsSnapshot.guides.services) == "table"
    and type(docsSnapshot.guides.application_ui) == "table"
    and type(docsSnapshot.categories) == "table"
check(623, manDocOK,
    "manual catalog must return an owned snapshot with man and subsystem guides")

local catalogIterationOK = false
if manDocOK then
    local commandCount, sectionCount, guideCount, categoryCount = 0, 0, 0, 0
    for name, doc in pairs(docsSnapshot.catalog) do
        if type(name) == "string" and type(doc) == "table" then
            commandCount = commandCount + 1
        end
    end
    for _, section in ipairs(docsSnapshot.sections) do
        if type(section) == "string" then sectionCount = sectionCount + 1 end
    end
    for name, guide in pairs(docsSnapshot.guides) do
        if type(name) == "string" and type(guide) == "table" then
            guideCount = guideCount + 1
        end
    end
    for _, category in ipairs(docsSnapshot.categories) do
        if type(category) == "string" then categoryCount = categoryCount + 1 end
    end
    local originalSummary = docsSnapshot.catalog.man.summary
    docsSnapshot.catalog.man.summary = "test mutation"
    local secondOK, secondSnapshot = pcall(docsLibrary.getSnapshot)
    local isolated = secondOK and secondSnapshot.catalog.man.summary == originalSummary
    catalogIterationOK = commandCount > 0 and sectionCount > 0 and guideCount > 0
        and categoryCount >= sectionCount and isolated
end
check(636, catalogIterationOK,
    "manual catalog snapshot is incomplete, non-iterable or aliases shared source data")

local missingWhichOK, missingWhichResult, _, missingWhichError = invoke("type", {
    "type", "which"
})
check(626, missingWhichOK and missingWhichResult == false and contains(missingWhichError, "not found"),
    "removed which command is still resolvable through type")

local own = sys.proc.self()
local root = "/tmp/nyx-shell-command-test-" .. tostring(own.pid)
local nested = root .. "/nested"
local filePath = nested .. "/payload.txt"

if sys.fs.exists(root) then
    pcall(sys.fs.delete, root)
end

local made, makeErr = sys.fs.makeDir(nested)
check(611, made == true, "could not create isolated tmpfs test directory: " .. tostring(makeErr))

if made == true then
    local handle, openErr = sys.fs.open(filePath, "w")
    check(612, handle ~= nil, "could not create test payload: " .. tostring(openErr))
    if handle then
        local writeOK, writeErr = pcall(handle.write, "payload")
        local closeOK, closeResult, closeErr = pcall(handle.close)
        check(613, writeOK and closeOK and closeResult ~= false,
            "could not write/close test payload: " .. tostring(writeErr or closeErr))
    end

    local originalCwd = sys.proc.getCwd()
    local cwdOK, cwdResult = sys.proc.setCwd(nested)
    check(619, cwdOK == true, "could not enter isolated test directory: " .. tostring(cwdResult))
    if cwdOK == true then
        local resolveOK, resolveKind, resolvePath = pcall(library.lookupCommand, sys, "payload.txt")
        check(620, resolveOK and resolveKind == "path" and resolvePath == filePath,
            "shared command resolver did not resolve a bare filename in the current working directory")
    end
    if type(originalCwd) == "string" then
        local restoreOK, restoreErr = sys.proc.setCwd(originalCwd)
        check(621, restoreOK == true, "could not restore test working directory: " .. tostring(restoreErr))
    end

    local noRecursiveOK, noRecursiveResult, _, noRecursiveError = invoke("rm", { "rm", nested })
    check(614, noRecursiveOK and noRecursiveResult == false
        and contains(noRecursiveError, "is a directory") and sys.fs.exists(nested),
        "rm removed or accepted a directory without -r")

    local rootDeleteOK, rootDeleteResult, _, rootDeleteError = invoke("rm", { "rm", "-r", "/" })
    check(615, rootDeleteOK and rootDeleteResult == false
        and contains(rootDeleteError, "VFS root") and sys.fs.exists("/"),
        "rm did not protect the VFS root")

    local recursiveOK, recursiveResult, _, recursiveError = invoke("rm", {
        "rm", "--recursive", nested
    })
    check(616, recursiveOK and recursiveResult == true and not sys.fs.exists(nested),
        "rm --recursive failed: " .. tostring(recursiveError))
end

if sys.fs.exists(root) then
    local cleanupOK, cleanupResult = pcall(sys.fs.delete, root)
    check(617, cleanupOK and cleanupResult == true,
        "could not clean up isolated tmpfs test directory")
else
    check(617, true)
end



local manSourceHandle = sys.fs.open("/bin/man.lua", "r")
local manSource = nil
if manSourceHandle then
    local readOK, source = pcall(manSourceHandle.readAll)
    local closeOK, closeResult = pcall(manSourceHandle.close)
    if readOK and closeOK and closeResult ~= false and type(source) == "string" then
        manSource = source
    end
end
local manCompileOK = false
if manSource then
    local fn = load(manSource, "@/bin/man.lua", "t", {})
    manCompileOK = type(fn) == "function"
end
check(628, manCompileOK, "man application is missing or does not compile")

local uiOK, uiLibrary = pcall(sys.lib.require, "ui")
local viewportCalls = {}
local mockTTY = {
    getSize = function() return 20, 6 end,
    clear = function() return true end,
    setCursor = function(_, x, y)
        viewportCalls[#viewportCalls + 1] = { kind = "cursor", x = x, y = y }
        return true
    end,
    write = function(_, text, fg, bg)
        viewportCalls[#viewportCalls + 1] = { kind = "write", text = text, fg = fg, bg = bg }
        return true
    end,
}
local viewportInstance = uiOK and uiLibrary.create(mockTTY, 1) or nil
local viewportGood = viewportInstance ~= nil
if viewportGood then
    local drawOK, meta = viewportInstance:drawViewport(2,
        { "one", "two", "three", "four", "five" }, 0,
        { x = 2, width = 10, maxRows = 3, scrollbar = true })
    viewportGood = drawOK == true and type(meta) == "table"
        and meta.offset == 0 and meta.maxOffset == 2 and meta.totalRows == 5
        and meta.visibleRows == 3 and meta.scrollbar == true and #viewportCalls > 0
    local clampedOK, clamped = viewportInstance:drawViewport(2,
        { "one", "two", "three", "four", "five" }, 999,
        { x = 2, width = 10, maxRows = 3, scrollbar = true })
    viewportGood = viewportGood and clampedOK == true
        and type(clamped) == "table" and clamped.offset == 2
    local styleOK = viewportInstance:drawViewport(2,
        { { text = "header", fg = "b" } }, 0,
        { x = 2, width = 10, maxRows = 1, scrollbar = false,
            style = { fg = "b", bg = "f" } })
    local lastWrite = viewportCalls[#viewportCalls]
    viewportGood = viewportGood and styleOK == true
        and type(lastWrite) == "table" and lastWrite.bg == "f"
end
local blitCalls = 0
local blitOnlyTTY = {
    getSize = function() return 20, 6 end,
    clear = function() return true end,
    blitRow = function(_, row, text, fg, bg)
        blitCalls = blitCalls + 1
        return row >= 1 and row <= 6 and #text == 20 and #fg == 20 and #bg == 20
    end,
}
local blitOnlyUI = uiOK and uiLibrary.create(blitOnlyTTY, 1) or nil
local blitOnlyOK = blitOnlyUI ~= nil
if blitOnlyOK then
    local drawOK, meta = blitOnlyUI:drawViewport(2, { "one", "two", "three" }, 0,
        { x = 1, width = 20, maxRows = 2, scrollbar = true })
    blitOnlyOK = drawOK == true and type(meta) == "table"
        and meta.scrollbar == true and blitCalls == 2
end
check(629, viewportGood and blitOnlyOK,
    "shared UI viewport clipping, style inheritance, scrollbar or blitRow fallback contract failed")

local buttonBarGood, inputHitboxGood = false, false
if viewportInstance then
    local barOK, barMeta = viewportInstance:drawButtonBar(2, {
        { id = "previous", label = "<" },
        { id = "category", label = "All topics", active = true },
        { id = "next", label = ">" },
    }, { align = "center", gap = 2, padding = 1 })
    buttonBarGood = barOK == true and type(barMeta) == "table"
        and type(barMeta.buttons) == "table" and #barMeta.buttons == 3
        and barMeta.buttons[1].id == "previous"
        and barMeta.buttons[2].id == "category"
        and barMeta.buttons[3].id == "next"
        and barMeta.buttons[1].x2 < barMeta.buttons[2].x1
        and barMeta.buttons[2].x2 < barMeta.buttons[3].x1
        and barMeta.buttons[1].y == 2 and barMeta.buttons[2].y == 2
        and barMeta.buttons[3].y == 2

    local inputOK, inputMeta = viewportInstance:drawInput(3, "Search", "nyx", {
        cursor = 2, showCursor = true,
    })
    inputHitboxGood = inputOK == true and type(inputMeta) == "table"
        and inputMeta.row == 3 and inputMeta.fieldStart == 10
        and inputMeta.fieldWidth > 0 and inputMeta.fieldEnd >= inputMeta.fieldStart
        and inputMeta.cursorX >= inputMeta.fieldStart
end
local narrowTTY = {
    getSize = function() return 10, 6 end,
    clear = function() return true end,
    blitRow = function(_, row, text, fg, bg)
        return row >= 1 and row <= 6 and #text == 10 and #fg == 10 and #bg == 10
    end,
}
local narrowUI = uiOK and uiLibrary.create(narrowTTY, 1) or nil
local narrowBarOK = false
if narrowUI then
    narrowBarOK = narrowUI:drawButtonBar(2, {
        { id = "previous", label = "<" },
        { id = "category", label = "All", active = true },
        { id = "next", label = ">" },
    }, { align = "center", gap = 2, padding = 1 }) == true
end
check(637, buttonBarGood and inputHitboxGood and narrowBarOK,
    "shared UI button-bar hitboxes, input hitboxes or narrow-terminal fallback failed")

check(633, manSource ~= nil
    and contains(manSource, "for index = 1, #docs.categories do")
    and not contains(manSource, "ipairs(docs.sections)")
    and contains(manSource, 'addCategory("APPLICATIONS (/bin)"')
    and contains(manSource, 'addCategory("GUIDES"'),
    "man categories are not derived from the shared manual catalog")
check(634, manSource ~= nil
    and contains(manSource, 'uiLibrary.create, tty, ttyId')
    and contains(manSource, 'callUi("drawViewport"')
    and contains(manSource, 'callUi("drawButtonBar"')
    and not contains(manSource, 'term.')
    and not contains(manSource, 'colors.'),
    "man must use the shared UI toolkit rather than a parallel renderer")

check(635, commands.help == nil
    and not contains(manSource or "", 'commands.help')
    and not contains(manSource or "", '"help"'),
    "legacy help command remains reachable from the shell or man application")

check(638, manSource ~= nil
    and contains(manSource, 'callUi("drawButtonBar"')
    and contains(manSource, 'mouseRegions.categoryButtons')
    and contains(manSource, 'mouseRegions.search')
    and contains(manSource, 'mouseRegions.detailBackButtons')
    and contains(manSource, 'input.ev == "mouse_click"')
    and not contains(manSource, 'string.upper(title)'),
    "man controls are not mouse-addressable or selected topic title is still duplicated")
check(639, manSource ~= nil
    and contains(manSource, 'drawFooterControls')
    and contains(manSource, 'callUi("drawCommandBar"')
    and contains(manSource, 'mouseRegions.footerButtons')
    and contains(manSource, 'button.id == "find"')
    and contains(manSource, 'button.id == "open"'),
    "man footer controls are not wired to real mouse actions")
local catalogHandle = sys.fs.open("/lib/manual_catalog.lua", "r")
local catalogSource = nil
if catalogHandle then
    local readOK, source = pcall(catalogHandle.readAll)
    local closeOK, closeResult = pcall(catalogHandle.close)
    if readOK and closeOK and closeResult ~= false and type(source) == "string" then
        catalogSource = source
    end
end
local manualEntryCount = 0
if catalogSource then
    for _ in catalogSource:gmatch("%f[%w]man%s*=%s*{") do manualEntryCount = manualEntryCount + 1 end
end
check(640, catalogSource ~= nil and manualEntryCount == 1,
    "manual catalog must define the man command exactly once")

if not passed then sys.proc.exit(1) end
sys.proc.exit(0)
