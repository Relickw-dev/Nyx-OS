-- /bin/man.lua | NyxOS Interactive Manual

local sys, topic, extra = ...
local okKeymap, keymapLibrary = pcall(sys.lib.require, "keymap")
if not okKeymap or type(keymapLibrary) ~= "table" or keymapLibrary.apiVersion ~= 1
    or type(keymapLibrary.create) ~= "function" then
    sys.io.err("man: shared keymap engine unavailable: " .. tostring(keymapLibrary))
    sys.proc.exit(1)
    return
end
local okUi, uiLibrary = pcall(sys.lib.require, "ui")
if not okUi or type(uiLibrary) ~= "table" then
    sys.io.err("man: shared UI toolkit unavailable: " .. tostring(uiLibrary))
    sys.proc.exit(1)
    return
end
if uiLibrary.apiVersion ~= 1 or type(uiLibrary.create) ~= "function" then
    sys.io.err("man: incompatible shared UI API: expected version 1, found "
        .. tostring(uiLibrary.apiVersion))
    sys.proc.exit(1)
    return
end

local okDocs, docsModule = pcall(sys.lib.require, "manual_catalog")
if not okDocs or type(docsModule) ~= "table"
    or type(docsModule.getSnapshot) ~= "function" then
    sys.io.err("man: manual catalog API unavailable: " .. tostring(docsModule))
    sys.proc.exit(1)
    return
end
local snapshotOK, docs = pcall(docsModule.getSnapshot)
if not snapshotOK or type(docs) ~= "table" or type(docs.catalog) ~= "table"
    or type(docs.sections) ~= "table" or type(docs.guides) ~= "table"
    or type(docs.categories) ~= "table" then
    sys.io.err("man: manual catalog snapshot unavailable: " .. tostring(docs))
    sys.proc.exit(1)
    return
end

local startupStage = "post-library-load"
local function markStage(name)
    startupStage = name
end

local function failStartup(stage, reason)
    local message = "man: " .. tostring(stage) .. ": " .. tostring(reason)
    if type(sys.log) == "table" and type(sys.log.err) == "function" then
        pcall(sys.log.err, "MAN", message)
    end
    if type(sys.io) == "table" and type(sys.io.err) == "function" then
        pcall(sys.io.err, message)
    end
    if type(sys.proc) == "table" and type(sys.proc.exit) == "function" then
        sys.proc.exit(1)
    end
    return
end

markStage("TTY registry lookup")
if type(sys.registry) ~= "table" or type(sys.registry.get) ~= "function" then
    failStartup(startupStage, "sys.registry.get is not callable")
    return
end
local ttyCallOK, tty = pcall(sys.registry.get, "tty")
if not ttyCallOK then
    failStartup(startupStage, tty)
    return
end

markStage("process identity lookup")
if type(sys.proc) ~= "table" or type(sys.proc.self) ~= "function" then
    failStartup(startupStage, "sys.proc.self is not callable")
    return
end
local identityOK, me = pcall(sys.proc.self)
if not identityOK or type(me) ~= "table" then
    failStartup(startupStage, identityOK and "sys.proc.self returned no identity" or me)
    return
end
local ttyId = me.tty or 1
if not tty then
    failStartup("TTY registry lookup", "TTY service unavailable")
    return
end

local keys = sys.keys or {}
local endKey = keys["end"] or keys.endKey
local categoryShortLabels = {
    ["SHELL & OUTPUT"] = "Shell",
    ["FILES & DIRECTORIES"] = "Files",
    ["PROCESSES & DIAGNOSTICS"] = "Proc",
    ["SERVICES & HARDWARE"] = "Svc",
    ["SYSTEM CONTROL"] = "System",
    ["SHELL SESSION"] = "Session",
    ["APPLICATIONS (/bin)"] = "Apps",
    ["GUIDES"] = "Guides",
}
local categories = {
    { id = "ALL", label = "ALL TOPICS", short = "All" },
}
local seenCategories = { ALL = true }
local function addCategory(id, label, short)
    if type(id) ~= "string" or id == "" or seenCategories[id] then return end
    categories[#categories + 1] = {
        id = id, label = label or id, short = short or categoryShortLabels[id] or id,
    }
    seenCategories[id] = true
end

markStage("documentation category registry")
local categoryBuildOK, categoryBuildError = pcall(function()
    for index = 1, #docs.categories do
        addCategory(docs.categories[index])
    end
    addCategory("APPLICATIONS (/bin)", "APPLICATIONS (/bin)", "Apps")
    addCategory("GUIDES", "SUBSYSTEM GUIDES", "Guides")
end)
if not categoryBuildOK then
    failStartup(startupStage, categoryBuildError)
    return
end

local enteredAlt = false
local ui = nil
local active = true
local searchMode = false
local searchText = ""
local searchCursor = 1
local mouseRegions = {}
local categoryIndex = 1
local selectedIndex = 1
local listOffset = 0
local detailOffset = 0
local detailFocus = false
local compactDetail = false
local compactLayout = true
local entries = {}
local visibleEntries = {}

markStage("keybinding profile initialization")
local keymap, keymapErr = keymapLibrary.create(keys, {
    profile = "searchable_list",
    contexts = { "list" },
    bindings = {
        {
            id = "man.search.open.slash", action = "search.open", input = "char", value = "/",
            contexts = { "list", "search_results", "detail" }, repeatPolicy = "edge",
            description = "Open topic search", hint = "/",
        },
        {
            id = "man.search.apply.enter", action = "search.apply", input = "key", key = "enter",
            contexts = { "search" }, repeatPolicy = "edge",
            description = "Apply topic search", hint = "Enter",
        },
        {
            id = "man.search.apply.numpad_enter", action = "search.apply", input = "key", key = "numPadEnter",
            optional = true, contexts = { "search" }, repeatPolicy = "edge",
            description = "Apply topic search", hint = "Num Enter",
        },
        {
            id = "man.quit.legacy.lower", action = "app.quit", input = "char", value = "q",
            contexts = { "list", "search_results", "detail" }, repeatPolicy = "repeatable",
            description = "Quit manual", hint = "q",
        },
        {
            id = "man.quit.legacy.upper", action = "app.quit", input = "char", value = "Q",
            contexts = { "list", "search_results", "detail" }, repeatPolicy = "repeatable",
            description = "Quit manual", hint = "Q",
        },
    },
})
if not keymap then
    failStartup(startupStage, keymapErr or "cannot create searchable_list keymap")
    return
end
local keymapContextTokens = {}
local function syncKeymapContexts()
    for index = #keymapContextTokens, 1, -1 do
        local ok, err = keymap:popContext(keymapContextTokens[index])
        if not ok then error("man: keymap context reset failed: " .. tostring(err)) end
        keymapContextTokens[index] = nil
    end
    local function push(name, fallthrough)
        local token, err = keymap:pushContext(name, { fallthrough = fallthrough })
        if not token then error("man: cannot activate keymap context " .. name .. ": " .. tostring(err)) end
        keymapContextTokens[#keymapContextTokens + 1] = token
    end
    if searchMode then
        push("search", false)
    else
        if searchText ~= "" then push("search_results", true) end
        if detailFocus or compactDetail then push("detail", true) end
    end
end

local function keyHintsForActions(actions)
    local wanted = {}
    for index = 1, #actions do wanted[actions[index]] = true end
    local labels, seen = {}, {}
    local hints = keymap:getHints()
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
    return table.concat(labels, " or ")
end

local function withKeyHint(label, actions)
    local hints = keyHintsForActions(actions)
    return hints ~= "" and (label .. " [" .. hints .. "]") or label
end

markStage("SIGINT trap registration")
if type(sys.proc.trap) ~= "function" then
    failStartup(startupStage, "sys.proc.trap is not callable")
    return
end
local trapOK, trapResult, trapError = pcall(sys.proc.trap, sys.signals.SIGINT, true)
if not trapOK or trapResult ~= true then
    failStartup(startupStage, trapOK and (trapError or trapResult) or trapResult)
    return
end

markStage("TTY lifecycle subscription")
if type(sys.ipc) ~= "table" or type(sys.ipc.subscribe) ~= "function" then
    failStartup(startupStage, "sys.ipc.subscribe is not callable")
    return
end
local subscribeOK, subscribeResult, subscribeError = pcall(sys.ipc.subscribe, "tty.ready")
if not subscribeOK or subscribeResult ~= true then
    failStartup(startupStage, subscribeOK and (subscribeError or subscribeResult) or subscribeResult)
    return
end

local function bindUi()
    local callOK, instance, err = pcall(uiLibrary.create, tty, ttyId)
    if not callOK then return false, tostring(instance) end
    if type(instance) ~= "table" then
        return false, err or "UI toolkit returned an invalid instance"
    end
    if type(instance.drawCommandBar) ~= "function" then
        return false, "UI toolkit is missing drawCommandBar() required by the shared command bar"
    end
    ui = instance
    return true
end

local function callUi(methodName, a, b, c, d)
    if type(ui) ~= "table" then return false, "UI instance is unavailable" end
    local method = ui[methodName]
    if type(method) ~= "function" then
        return false, "ui." .. tostring(methodName) .. " is not callable ("
            .. type(method) .. ")"
    end
    local callOK, first, second, third = pcall(method, ui, a, b, c, d)
    if not callOK then
        return false, "ui." .. tostring(methodName) .. " raised: " .. tostring(first)
    end
    return first, second, third
end

local function attachScreen()
    local enterOK, entered = pcall(function()
        return type(tty.enterAltScreen) == "function"
            and tty.enterAltScreen(ttyId) == true
    end)
    if not enterOK then return false, tostring(entered) end
    enteredAlt = entered == true

    if not enteredAlt then
        local clearResult, clearDetail = callUi("clear")
        if clearResult ~= true then
            return false, tostring(clearDetail or "TTY clear failed")
        end
    end

    if type(ui.setCursorBlink) == "function" then
        local blinkResult, blinkDetail = callUi("setCursorBlink", false)
        if blinkResult ~= true then
            return false, tostring(blinkDetail or "TTY cursor update failed")
        end
    end
    return true
end

local function reattachTTY()
    local current = sys.registry.get("tty")
    if not current then return false, "TTY service unavailable after restart" end
    tty = current
    local ok, err = bindUi()
    if not ok then return false, err end
    local attachOK, attachErr = attachScreen()
    if not attachOK then return false, attachErr end
    return true
end

local function lower(value)
    return tostring(value or ""):lower()
end

local function listBinaryNames()
    if type(sys.fs) ~= "table" or type(sys.fs.list) ~= "function"
        or type(sys.fs.exists) ~= "function" or type(sys.fs.isDir) ~= "function" then
        return {}, "VFS list/exists/isDir APIs are not callable"
    end
    local callOK, list = pcall(sys.fs.list, "/bin")
    if not callOK or type(list) ~= "table" then
        return {}, "cannot enumerate /bin"
    end
    local names, seen = {}, {}
    for _, entry in ipairs(list) do
        if type(entry) == "string" and not entry:find("/", 1, true)
            and not entry:find("\\", 1, true) then
            local name = entry:match("^(.+)%.lua$")
            if name and name:match("^[%w_][%w%._%-]*$") and not seen[name] then
                local path = "/bin/" .. entry
                local existsOK, exists = pcall(sys.fs.exists, path)
                local dirOK, isDir = pcall(sys.fs.isDir, path)
                if existsOK and exists and dirOK and not isDir then
                    names[#names + 1] = name
                    seen[name] = true
                end
            end
        end
    end
    table.sort(names)
    return names
end

local function buildEntries()
    local out, seenNames, seenTitles = {}, {}, {}
    local function normalizedTitle(value)
        return lower(value):gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
    end
    local function addEntry(entry)
        local nameKey = normalizedTitle(entry.name)
        local titleKey = normalizedTitle(entry.title or entry.name)
        if nameKey == "" or titleKey == "" or seenNames[nameKey] or seenTitles[titleKey] then
            return false
        end
        out[#out + 1] = entry
        seenNames[nameKey] = true
        seenTitles[titleKey] = true
        return true
    end

    for name, doc in pairs(docs.catalog) do
        local key = type(name) == "string" and lower(name) or nil
        if key and key ~= "" and type(doc) == "table" and not seenNames[key] then
            addEntry({
                name = name, category = doc.category or "OTHER",
                summary = doc.summary or "NyxOS command.",
                usage = doc.usage or (name .. " [arguments...]"),
                description = doc.description or doc.summary or "No description is available.",
                examples = doc.examples or {}, notes = doc.notes or {},
                kind = "command", location = doc.category == "APPLICATIONS (/bin)"
                    and ("/bin/" .. name .. ".lua") or nil,
            })
        end
    end

    local binaries, binaryErr = listBinaryNames()
    for _, name in ipairs(binaries) do
        local key = lower(name)
        if not seenNames[key] then
            addEntry({
                name = name, category = "APPLICATIONS (/bin)",
                summary = "Standalone NyxOS userland application.",
                usage = name .. " [arguments...]",
                description = "Executable located at /bin/" .. name .. ".lua. This application has no curated manual entry yet.",
                examples = { name }, notes = {}, kind = "command",
                location = "/bin/" .. name .. ".lua",
            })
        end
    end

    for name, guide in pairs(docs.guides) do
        local key = type(name) == "string" and lower(name) or nil
        if key and key ~= "" and type(guide) == "table" and not seenNames[key] then
            addEntry({
                name = name, title = guide.title or name,
                category = "GUIDES", summary = guide.summary or "NyxOS subsystem guide.",
                blocks = guide.blocks or {}, kind = "guide",
            })
        end
    end

    local categoryOrder = {}
    for index, category in ipairs(categories) do categoryOrder[category.id] = index end
    table.sort(out, function(a, b)
        local ca = categoryOrder[a.category] or (#categories + 1)
        local cb = categoryOrder[b.category] or (#categories + 1)
        if ca ~= cb then return ca < cb end
        return a.name:lower() < b.name:lower()
    end)
    return out, binaryErr
end

local function rebuildVisible()
    visibleEntries = {}
    local category = categories[categoryIndex].id
    local needle = lower(searchText):match("^%s*(.-)%s*$") or ""
    for _, entry in ipairs(entries) do
        local categoryMatch = category == "ALL" or entry.category == category
        local searchFields = {
            entry.name or "", entry.title or "", entry.category or "",
            entry.summary or "", entry.description or "", entry.usage or "",
        }
        for _, example in ipairs(entry.examples or {}) do
            searchFields[#searchFields + 1] = tostring(example)
        end
        for _, note in ipairs(entry.notes or {}) do
            searchFields[#searchFields + 1] = tostring(note)
        end
        for _, block in ipairs(entry.blocks or {}) do
            if type(block) == "table" then
                searchFields[#searchFields + 1] = tostring(block.text or "")
            end
        end
        local searchHaystack = lower(table.concat(searchFields, " "))
        if categoryMatch and (needle == "" or searchHaystack:find(needle, 1, true)) then
            visibleEntries[#visibleEntries + 1] = entry
        end
    end
    selectedIndex = math.max(1, math.min(selectedIndex, math.max(1, #visibleEntries)))
    detailOffset = 0
    listOffset = 0
end

local function wrapText(value, width, prefix)
    local lines = {}
    width = math.max(1, width)
    prefix = prefix or ""
    local available = math.max(1, width - #prefix)
    local text = tostring(value or ""):gsub("\r", " "):gsub("\n", " "):gsub("[%c]", " ")
    local line = ""
    for word in text:gmatch("%S+") do
        while #word > available do
            if line ~= "" then
                lines[#lines + 1] = prefix .. line
                line = ""
            end
            lines[#lines + 1] = prefix .. word:sub(1, available)
            word = word:sub(available + 1)
        end
        if word ~= "" then
            if line == "" then
                line = word
            elseif #line + 1 + #word <= available then
                line = line .. " " .. word
            else
                lines[#lines + 1] = prefix .. line
                line = word
            end
        end
    end
    if line ~= "" then lines[#lines + 1] = prefix .. line end
    if #lines == 0 then lines[1] = prefix end
    return lines
end

local function appendParagraph(target, text, width, prefix, color)
    local lines = wrapText(text, width, prefix)
    for _, line in ipairs(lines) do target[#target + 1] = { text = line, fg = color } end
end

local function buildDetailLines(entry, width)
    local rows = {}
    if not entry then
        rows[#rows + 1] = { text = "NO TOPIC SELECTED", fg = "8" }
        rows[#rows + 1] = { text = "Choose an entry from the left panel.", fg = "8" }
        return rows
    end

    local titleKey = lower(entry.title or entry.name)
        :gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
    local summary = tostring(entry.summary or "")
    local summaryKey = lower(summary):gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
    if summaryKey ~= titleKey and summary ~= "" then
        appendParagraph(rows, summary, width, "", "8")
        rows[#rows + 1] = { text = "", fg = "0" }
    end

    if entry.kind == "guide" then
        local lastHeadingKey = nil
        for _, block in ipairs(entry.blocks or {}) do
            if block.kind == "heading" then
                local heading = tostring(block.text or "")
                local headingKey = lower(heading):gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
                if headingKey ~= titleKey and headingKey ~= lastHeadingKey then
                    rows[#rows + 1] = { text = string.upper(heading), fg = "b" }
                end
                lastHeadingKey = headingKey
            elseif block.kind == "code" then
                appendParagraph(rows, block.text or "", width, "  ", "5")
            elseif block.kind == "note" then
                appendParagraph(rows, "NOTE: " .. tostring(block.text or ""), width, "  ", "e")
            else
                appendParagraph(rows, block.text or "", width, "", "0")
            end
            rows[#rows + 1] = { text = "", fg = "0" }
        end
        return rows
    end

    rows[#rows + 1] = { text = "TYPE", fg = "b" }
    appendParagraph(rows, entry.category == "APPLICATIONS (/bin)"
        and "External NyxOS application" or "NyxOS shell command", width, "  ", "8")
    if entry.location then
        rows[#rows + 1] = { text = "LOCATION", fg = "b" }
        appendParagraph(rows, entry.location, width, "  ", "8")
    end
    rows[#rows + 1] = { text = "USAGE", fg = "b" }
    appendParagraph(rows, entry.usage, width, "  ", "5")
    rows[#rows + 1] = { text = "ABOUT", fg = "b" }
    appendParagraph(rows, entry.description, width, "  ", "0")

    if type(entry.examples) == "table" and #entry.examples > 0 then
        rows[#rows + 1] = { text = "EXAMPLES", fg = "b" }
        for _, example in ipairs(entry.examples) do
            appendParagraph(rows, "$ " .. tostring(example), width, "  ", "5")
        end
    end
    if type(entry.notes) == "table" and #entry.notes > 0 then
        rows[#rows + 1] = { text = "NOTES", fg = "b" }
        for _, note in ipairs(entry.notes) do
            appendParagraph(rows, note, width, "  ", "e")
        end
    end
    return rows
end

local function selectedEntry()
    return visibleEntries[selectedIndex]
end

local function ensureListVisible(maxRows)
    maxRows = math.max(1, maxRows)
    if selectedIndex < listOffset + 1 then
        listOffset = selectedIndex - 1
    elseif selectedIndex > listOffset + maxRows then
        listOffset = selectedIndex - maxRows
    end
    listOffset = math.max(0, math.min(listOffset, math.max(0, #visibleEntries - maxRows)))
end

local function changeCategory(delta)
    categoryIndex = ((categoryIndex - 1 + delta) % #categories) + 1
    selectedIndex, listOffset, detailOffset = 1, 0, 0
    rebuildVisible()
end

local function findEntryByName(topic)
    local wanted = lower(topic)
    for index, entry in ipairs(entries) do
        if lower(entry.name) == wanted or (entry.title and lower(entry.title) == wanted) then
            return index, entry
        end
    end
    return nil
end

local function footerCommand(id, label, actions, priority, compactLabel)
    local shortcut, seen = {}, {}
    if type(actions) == "table" then
        for index = 1, #actions do
            local hint = keymap:getHint(actions[index], { firstOnly = true })
            if type(hint) == "string" and hint ~= "" and not seen[hint:lower()] then
                seen[hint:lower()] = true
                shortcut[#shortcut + 1] = hint
            end
        end
    end
    shortcut = table.concat(shortcut, "/")
    return {
        id = id, label = label, shortcut = shortcut,
        compactLabel = compactLabel or label, priority = priority or 50,
        clickable = true,
    }
end

local function drawFooterControls(row, compact, inDetails)
    local controls
    if searchMode then
        controls = {
            footerCommand("apply", "Apply", { "search.apply" }, 100),
            footerCommand("clear", "Clear", nil, 40),
            footerCommand("cancel", "Cancel", { "app.cancel" }, 90),
            footerCommand("quit", "Quit", { "app.quit" }, 80),
        }
    elseif compact and inDetails then
        controls = {
            footerCommand("top", "Top", { "view.top" }, 60),
            footerCommand("bottom", "Bottom", { "view.bottom" }, 60),
            footerCommand("find", "Find", { "search.open" }, 80),
            footerCommand("quit", "Quit", { "app.quit" }, 100),
        }
    elseif compact then
        controls = {
            footerCommand("open", "Open", { "nav.activate" }, 90),
            footerCommand("find", "Find", { "search.open" }, 80),
            footerCommand("quit", "Quit", { "app.quit" }, 100),
        }
    else
        controls = {
            footerCommand(
                inDetails and "topics" or "details",
                inDetails and "Topics" or "Details",
                inDetails and { "nav.back" } or { "nav.activate", "focus.next" },
                90
            ),
            footerCommand("top", "Top", { "view.top" }, 60),
            footerCommand("bottom", "Bottom", { "view.bottom" }, 60),
            footerCommand("find", "Find", { "search.open" }, 80),
            footerCommand("quit", "Quit", { "app.quit" }, 100),
        }
    end

    local drawOK, meta = callUi("drawCommandBar", row, controls, { gap = 2, align = "left" })
    if drawOK ~= true then return false, meta or "could not draw footer command bar" end
    mouseRegions.footerRow = row
    mouseRegions.footerButtons = type(meta) == "table" and meta.buttons or {}
    mouseRegions.footerHidden = type(meta) == "table" and meta.hidden or {}
    return true
end

local function render()
    syncKeymapContexts()
    if not ui or not tty then return false, "UI is not attached" end
    local width, height, sizeErr = callUi("getSize")
    if not width then return false, sizeErr or height or "TTY dimensions unavailable" end
    width = math.max(1, math.floor(tonumber(width) or 1))
    height = math.max(1, math.floor(tonumber(height) or 1))

    local wideLayout = width >= 48 and height >= 10
    compactLayout = not wideLayout

    if compactLayout then
        if detailFocus then compactDetail = true end
        detailFocus = false
    else
        if compactDetail then detailFocus = true end
        compactDetail = false
    end

    mouseRegions = { compact = compactLayout }
    local currentCategory = categories[categoryIndex]
    local categoryLabel = width < 64 and currentCategory.short or currentCategory.label
    local beginOK, beginErr = callUi("beginFrame", "MANUAL")
    if beginOK ~= true then return false, beginErr end

    local navOK, navMeta = callUi("drawButtonBar", 2, {
        { id = "previous", label = "<" },
        { id = "category", label = categoryLabel, active = true },
        { id = "next", label = ">" },
    }, { align = "center", gap = 2, padding = 1 })
    if navOK ~= true then return false, navMeta or "could not draw category navigation" end
    mouseRegions.categoryButtons = type(navMeta) == "table" and navMeta.buttons or {}

    local inputOK, inputMeta = callUi("drawInput", 3, "Search", searchText, {
        placeholder = searchMode and "type to filter topics" or "press / or click to search",
        showCursor = searchMode,
        cursor = searchCursor,
    })
    if inputOK ~= true then return false, inputMeta or "could not draw search input" end
    mouseRegions.search = {
        row = 3,
        fieldStart = type(inputMeta) == "table" and inputMeta.fieldStart or 10,
        fieldWidth = type(inputMeta) == "table" and inputMeta.fieldWidth or math.max(1, width - 10),
    }

    local entry = selectedEntry()
    if wideLayout then
        local leftWidth = math.max(16, math.floor(width * 0.34))
        leftWidth = math.min(leftWidth, width - 25)
        local dividerX = leftWidth + 1
        local rightX = dividerX + 1
        local rightWidth = width - rightX + 1
        local contentTop = 5
        local contentRows = math.max(0, height - contentTop)
        local listItems = {}
        for _, item in ipairs(visibleEntries) do
            local suffix = item.kind == "guide" and " [guide]" or ""
            local displayName = item.kind == "guide" and (item.title or item.name) or item.name
            listItems[#listItems + 1] = {
                text = displayName .. suffix,
                fg = item.kind == "guide" and "6" or "0",
            }
        end
        ensureListVisible(math.max(1, contentRows))
        local listHeaderOK, listHeaderErr = callUi("drawViewport", 4,
            { { text = "TOPICS (" .. tostring(#visibleEntries) .. ")", fg = "b" } }, 0,
            { x = 1, width = leftWidth, maxRows = 1, scrollbar = false, style = { fg = "b", bg = "f" } })
        if listHeaderOK ~= true then return false, listHeaderErr end
        local detailHeaderOK, detailHeaderErr = callUi("drawViewport", 4,
            { { text = "DETAILS", fg = "b" } }, 0,
            { x = rightX, width = rightWidth, maxRows = 1, scrollbar = false, style = { fg = "b", bg = "f" } })
        if detailHeaderOK ~= true then return false, detailHeaderErr end
        local dividerRows = {}
        for _ = 1, contentRows do dividerRows[#dividerRows + 1] = { text = "|", fg = "8" } end
        local dividerOK, dividerErr = callUi("drawViewport", contentTop, dividerRows, 0,
            { x = dividerX, width = 1, maxRows = contentRows, scrollbar = false })
        if dividerOK ~= true then return false, dividerErr end
        local listOK, listMeta = callUi("drawViewport", contentTop, listItems, listOffset, {
            x = 1, width = leftWidth, maxRows = contentRows,
            selectedIndex = selectedIndex, scrollbar = true,
        })
        if listOK ~= true then return false, listMeta end
        mouseRegions.list = {
            x1 = 1, x2 = leftWidth, y1 = contentTop,
            y2 = contentTop + contentRows - 1, scrollbarX = leftWidth,
            meta = listMeta,
        }
        local detailLines = buildDetailLines(entry, math.max(8, rightWidth - 2))
        local detailOK, detailMeta = callUi("drawViewport", contentTop, detailLines, detailOffset, {
            x = rightX, width = rightWidth, maxRows = contentRows, scrollbar = true,
        })
        if detailOK ~= true then return false, detailMeta end
        mouseRegions.detail = {
            x1 = rightX, x2 = width, y1 = contentTop,
            y2 = contentTop + contentRows - 1, scrollbarX = width,
            meta = detailMeta,
        }
        detailOffset = detailMeta.offset
        local footerOK, footerErr = drawFooterControls(height, false, detailFocus)
        if footerOK ~= true then return false, footerErr end
    else
        local contentTop = 5
        local contentRows = math.max(0, height - contentTop)
        if compactDetail then
            local detailTitle = entry and (entry.title or entry.name) or "MANUAL ENTRY"
            local detailBarOK, detailBarMeta = callUi("drawButtonBar", 4, {
                { id = "back", label = "< Topics" },
                { id = "title", label = detailTitle, static = true,
                    style = { fg = "b", bg = "f" } },
            }, { align = "left", gap = 2, padding = 1 })
            if detailBarOK ~= true then return false, detailBarMeta end
            mouseRegions.detailBackButtons = type(detailBarMeta) == "table"
                and detailBarMeta.buttons or {}
            local detailLines = buildDetailLines(entry, math.max(8, width - 2))
            local detailOK, detailMeta = callUi("drawViewport", contentTop, detailLines, detailOffset, {
                x = 1, width = width, maxRows = contentRows, scrollbar = true,
            })
            if detailOK ~= true then return false, detailMeta end
            mouseRegions.detail = {
                x1 = 1, x2 = width, y1 = contentTop,
                y2 = contentTop + contentRows - 1, scrollbarX = width,
                meta = detailMeta,
            }
            detailOffset = detailMeta.offset
            local footerOK, footerErr = drawFooterControls(height, true, true)
            if footerOK ~= true then return false, footerErr end
        else
            local listSectionOK, listSectionErr = callUi("drawSection", 4,
                "TOPICS (" .. tostring(#visibleEntries) .. ") - "
                    .. withKeyHint("opens", { "nav.activate" }))
            if listSectionOK ~= true then return false, listSectionErr end
            local listItems = {}
            for _, item in ipairs(visibleEntries) do
                local suffix = item.kind == "guide" and " [guide]" or ""
                local displayName = item.kind == "guide" and (item.title or item.name) or item.name
                listItems[#listItems + 1] = {
                    text = displayName .. suffix .. " - " .. (item.summary or ""),
                    fg = item.kind == "guide" and "6" or "0",
                }
            end
            ensureListVisible(math.max(1, contentRows))
            local listOK, listMeta = callUi("drawViewport", contentTop, listItems, listOffset, {
                x = 1, width = width, maxRows = contentRows,
                selectedIndex = selectedIndex, scrollbar = true,
            })
            if listOK ~= true then return false, listMeta end
            mouseRegions.list = {
                x1 = 1, x2 = width, y1 = contentTop,
                y2 = contentTop + contentRows - 1, scrollbarX = width,
                meta = listMeta,
            }
            local footerOK, footerErr = drawFooterControls(height, true, false)
            if footerOK ~= true then return false, footerErr end
        end
    end
    return true
end

local function moveSelection(delta)
    if #visibleEntries == 0 then return end
    selectedIndex = math.max(1, math.min(#visibleEntries, selectedIndex + delta))
    detailOffset = 0
end

local function applyKeymapAction(action)
    if type(action) ~= "table" or type(action.id) ~= "string" then return false end
    local id = action.id
    if id == "app.quit" then
        active = false
    elseif id == "app.cancel" then
        if action.context == "search" or action.context == "search_results" then
            searchMode = false
            searchText = ""
            searchCursor = 1
            selectedIndex = 1
            rebuildVisible()
        end
    elseif id == "search.apply" then
        searchMode = false
    elseif id == "nav.back" then
        compactDetail = false
        detailFocus = false
    elseif id == "search.open" then
        searchMode = true
        searchCursor = #searchText + 1
    elseif id == "search.next" then
        if #visibleEntries > 0 then moveSelection(1) end
    elseif id == "search.previous" then
        if #visibleEntries > 0 then moveSelection(-1) end
    elseif id == "nav.activate" then
        local width, height = 1, 1
        if ui then
            local measuredWidth, measuredHeight = callUi("getSize")
            width, height = measuredWidth or 1, measuredHeight or 1
        end
        local compact = not (width >= 48 and height >= 10)
        if compact then compactDetail = true else detailFocus = not detailFocus end
    elseif id == "focus.next" then
        local width, height = 1, 1
        if ui then
            local measuredWidth, measuredHeight = callUi("getSize")
            width, height = measuredWidth or 1, measuredHeight or 1
        end
        local compact = not (width >= 48 and height >= 10)
        if compact then compactDetail = not compactDetail
        else detailFocus = not detailFocus end
    elseif id == "nav.left" or id == "nav.right" then
        local delta = id == "nav.left" and -1 or 1
        if not detailFocus and not compactDetail then changeCategory(delta)
        elseif #visibleEntries > 0 then moveSelection(delta) end
    elseif id == "nav.up" or id == "nav.down" then
        local delta = id == "nav.up" and -1 or 1
        if detailFocus or compactDetail then detailOffset = math.max(0, detailOffset + delta)
        else moveSelection(delta) end
    elseif id == "view.page_up" or id == "view.page_down" then
        local delta = id == "view.page_up" and -8 or 8
        if detailFocus or compactDetail then detailOffset = math.max(0, detailOffset + delta)
        else moveSelection(delta) end
    elseif id == "view.top" then
        if detailFocus or compactDetail then detailOffset = 0
        else selectedIndex, listOffset = 1, 0 end
    elseif id == "view.bottom" then
        if detailFocus or compactDetail then detailOffset = 1000000000
        else selectedIndex = #visibleEntries; listOffset = math.max(0, #visibleEntries - 1) end
    else
        return false
    end
    syncKeymapContexts()
    return true
end

local function handleChar(input)
    local value = input and input.p1
    if type(value) ~= "string" or value == "" then return false end

    local status, action = keymap:resolve(input, { shiftFallback = true })
    if status == "matched" then return applyKeymapAction(action) end
    if status == "suppressed" then return true end
    if status == "error" then return false end

    if searchMode then
        local available = math.max(0, 80 - #searchText)
        local insert = value:sub(1, available)
        if insert ~= "" then
            searchText = searchText:sub(1, searchCursor - 1)
                .. insert .. searchText:sub(searchCursor)
            searchCursor = searchCursor + #insert
            selectedIndex = 1
            rebuildVisible()
        end
        return true
    end
    return false
end

local function handleKey(input)
    local status, action = keymap:resolve(input, { shiftFallback = true })
    if status == "matched" then return applyKeymapAction(action) end
    if status == "error" then return false end
    if searchMode then
        local key = input.p1
        local enterPressed = key == keys.enter or key == keys.numPadEnter
        if enterPressed then
            searchMode = false
            syncKeymapContexts()
        elseif key == keys.backspace then
            if searchCursor > 1 then
                searchText = searchText:sub(1, searchCursor - 2)
                    .. searchText:sub(searchCursor)
                searchCursor = searchCursor - 1
                selectedIndex = 1
                rebuildVisible()
            end
        elseif key == keys.delete then
            if searchCursor <= #searchText then
                searchText = searchText:sub(1, searchCursor - 1)
                    .. searchText:sub(searchCursor + 1)
                selectedIndex = 1
                rebuildVisible()
            end
        elseif key == keys.left then
            searchCursor = math.max(1, searchCursor - 1)
        elseif key == keys.right then
            searchCursor = math.min(#searchText + 1, searchCursor + 1)
        elseif key == keys.home then
            searchCursor = 1
        elseif key == endKey then
            searchCursor = #searchText + 1
        end
        return true
    end
    return false
end

local function handleInput(input)
    syncKeymapContexts()
    if input.ev == "char" then
        return handleChar(input)
    elseif input.ev == "paste" and searchMode and type(input.p1) == "string" then
        local clean = input.p1:gsub("[%c]", " ")
        local available = math.max(0, 80 - #searchText)
        clean = clean:sub(1, available)
        searchText = searchText:sub(1, searchCursor - 1)
            .. clean .. searchText:sub(searchCursor)
        searchCursor = searchCursor + #clean
        selectedIndex = 1
        rebuildVisible()
        return true
    elseif input.ev == "key" then
        local handled = handleKey(input)
        syncKeymapContexts()
        return handled
    elseif input.ev == "mouse_scroll" and type(input.p1) == "number" then
        local direction = input.p1 > 0 and 1 or -1
        local x = tonumber(input.p2) or 1
        local y = tonumber(input.p3) or 1
        local listRegion = mouseRegions.list
        local detailRegion = mouseRegions.detail
        if detailRegion and x >= detailRegion.x1 and x <= detailRegion.x2
            and y >= detailRegion.y1 and y <= detailRegion.y2 then
            detailOffset = math.max(0, detailOffset + direction * 3)
            detailFocus = true
            return true
        elseif listRegion and x >= listRegion.x1 and x <= listRegion.x2
            and y >= listRegion.y1 and y <= listRegion.y2 then
            moveSelection(direction * 3)
            detailFocus = false
            return true
        end
        return false
    elseif input.ev == "mouse_click" and input.p1 == 1 then
        local x = tonumber(input.p2) or 1
        local y = tonumber(input.p3) or 1

        if y == 2 then
            for _, button in ipairs(mouseRegions.categoryButtons or {}) do
                if not button.disabled and x >= button.x1 and x <= button.x2 then
                    if button.id == "previous" then
                        searchMode = false
                        changeCategory(-1)
                        return true
                    elseif button.id == "next" or button.id == "category" then
                        searchMode = false
                        changeCategory(1)
                        return true
                    end
                    return false
                end
            end
        end

        local searchRegion = mouseRegions.search
        if searchRegion and y == searchRegion.row then
            searchMode = true
            local relative = x - searchRegion.fieldStart + 1
            local fieldWidth = math.max(1, tonumber(searchRegion.fieldWidth) or 1)
            local firstVisible = math.max(1, searchCursor - fieldWidth + 1)
            relative = math.max(1, math.min(fieldWidth, relative))
            searchCursor = math.max(1, math.min(#searchText + 1, firstVisible + relative - 1))
            return true
        end

        if compactDetail and y == 4 then
            for _, button in ipairs(mouseRegions.detailBackButtons or {}) do
                if not button.disabled and x >= button.x1 and x <= button.x2
                    and button.id == "back" then
                    searchMode = false
                    compactDetail = false
                    detailFocus = false
                    detailOffset = 0
                    return true
                end
            end
        end

        if mouseRegions.footerRow and y == mouseRegions.footerRow then
            for _, button in ipairs(mouseRegions.footerButtons or {}) do
                if not button.disabled and x >= button.x1 and x <= button.x2 then
                    if button.id == "quit" then
                        active = false
                    elseif button.id == "find" then
                        searchMode = true
                        searchCursor = #searchText + 1
                    elseif button.id == "apply" then
                        searchMode = false
                    elseif button.id == "clear" then
                        searchText, searchCursor, selectedIndex = "", 1, 1
                        rebuildVisible()
                    elseif button.id == "cancel" then
                        searchMode = false
                        searchText, searchCursor, selectedIndex = "", 1, 1
                        rebuildVisible()
                    elseif button.id == "open" or button.id == "details" then
                        searchMode = false
                        if mouseRegions.compact then compactDetail = true
                        else detailFocus = true end
                    elseif button.id == "topics" then
                        searchMode = false
                        compactDetail, detailFocus, detailOffset = false, false, 0
                    elseif button.id == "top" then
                        if mouseRegions.compact and compactDetail or detailFocus then
                            detailOffset = 0
                        else
                            selectedIndex, listOffset = 1, 0
                        end
                    elseif button.id == "bottom" then
                        if mouseRegions.compact and compactDetail or detailFocus then
                            detailOffset = 1000000000
                        else
                            selectedIndex = #visibleEntries
                            listOffset = math.max(0, #visibleEntries - 1)
                        end
                    end
                    return true
                end
            end
        end

        local function jumpViewport(region, row)
            local meta = region and region.meta
            if not meta or type(meta.maxOffset) ~= "number" or meta.maxOffset <= 0 then
                return nil
            end
            local visibleRows = math.max(1, meta.visibleRows or (region.y2 - region.y1 + 1))
            local relativeRow = math.max(0, math.min(visibleRows - 1, row - region.y1))
            local travel = math.max(1, visibleRows - 1)
            return math.floor((relativeRow / travel) * meta.maxOffset + 0.5)
        end

        local listRegion = mouseRegions.list
        if listRegion and x >= listRegion.x1 and x <= listRegion.x2
            and y >= listRegion.y1 and y <= listRegion.y2 then
            if x == listRegion.scrollbarX then
                local offset = jumpViewport(listRegion, y)
                if offset ~= nil then
                    listOffset = offset
                    selectedIndex = math.max(1, math.min(#visibleEntries, listOffset + 1))
                    return true
                end
            end
            local rowIndex = y - listRegion.y1 + 1
            local index = listOffset + rowIndex
            if index >= 1 and index <= #visibleEntries then
                searchMode = false
                selectedIndex = index
                detailOffset = 0
                detailFocus = false
                if mouseRegions.compact then compactDetail = true end
            end
            return true
        end

        local detailRegion = mouseRegions.detail
        if detailRegion and x >= detailRegion.x1 and x <= detailRegion.x2
            and y >= detailRegion.y1 and y <= detailRegion.y2 then
            if x == detailRegion.scrollbarX then
                local offset = jumpViewport(detailRegion, y)
                if offset ~= nil then
                    detailOffset = offset
                    detailFocus = true
                    return true
                end
            end
            searchMode = false
            detailFocus = true
            return true
        end
        return false
    elseif input.ev == "term_resize" then
        return true
    end
    return false
end

if extra ~= nil then
    sys.io.err("Usage: man [topic]")
    sys.proc.exit(1)
    return
end

markStage("manual catalog assembly")
local entriesOK, builtEntries, binaryErr = pcall(buildEntries)
if not entriesOK then
    failStartup(startupStage, builtEntries)
    return
end
entries = builtEntries
if binaryErr and type(sys.log) == "table" and type(sys.log.warn) == "function" then
    pcall(sys.log.warn, "MAN", binaryErr)
end

markStage("initial topic selection")
if topic ~= nil and type(topic) ~= "string" then
    failStartup(startupStage, "topic argument must be a string")
    return
end
if topic then
    local _, found = findEntryByName(topic)
    if not found then
        sys.io.err("man: no manual entry for '" .. tostring(topic) .. "'")
        sys.proc.exit(1)
        return
    end
    for index, category in ipairs(categories) do
        if category.id == found.category then categoryIndex = index; break end
    end
    rebuildVisible()
    for index, entry in ipairs(visibleEntries) do
        if entry.name == found.name then selectedIndex = index; break end
    end
    detailFocus = true
    compactDetail = true
end

local okRun, runErr = xpcall(function()
    markStage("UI instance creation")
    local bindOK, bindErr = bindUi()
    if not bindOK then error("UI initialization failed: " .. tostring(bindErr)) end
    markStage("TTY screen attachment")
    local attachOK, attachErr = attachScreen()
    if not attachOK then error("TTY initialization failed: " .. tostring(attachErr)) end
    markStage("initial document filtering")
    rebuildVisible()
    markStage("initial frame rendering")
    local rendered, renderErr = render()
    if not rendered then error(renderErr or "initial render failed") end
    while active do
        markStage("waiting for TTY input")
        local message, recvErr = sys.ipc.recv()
        if message then
            if message.topic == "proc.signal" then
                active = false
            elseif message.topic == "tty.ready" then
                local ok, err = reattachTTY()
                if not ok then error(err or "TTY reattach failed") end
                local drawOK, drawErr = render()
                if not drawOK then error(drawErr or "render after TTY restart failed") end
            elseif message.topic == "tty.input" and type(message.payload) == "table" then
                markStage("handling TTY input: " .. tostring(message.payload.ev))
                local changed = handleInput(message.payload)
                if changed then
                    markStage("rendering after TTY input")
                    local drawOK, drawErr = render()
                    if not drawOK then error(drawErr or "render failed") end
                end
            end
        elseif recvErr and recvErr ~= "timeout" then
            error("IPC receive failed: " .. tostring(recvErr))
        end
    end
end, function(err)
    local message = "stage " .. tostring(startupStage) .. ": " .. tostring(err)
    if type(sys.log) == "table" and type(sys.log.err) == "function" then
        pcall(sys.log.err, "MAN", message)
    end
    return message
end)

if tty then
    local restored = false
    if enteredAlt and type(tty.leaveAltScreen) == "function" then
        local restoreOK, restoreResult = pcall(tty.leaveAltScreen, ttyId)
        restored = restoreOK and restoreResult == true
    end
    if not restored and ui then
        callUi("clear")
        if type(ui.setCursorBlink) == "function" then
            callUi("setCursorBlink", true)
        end
    end
end

if not okRun then
    sys.io.err("man: " .. tostring(runErr))
    sys.proc.exit(1)
    return
end
sys.proc.exit(0)
