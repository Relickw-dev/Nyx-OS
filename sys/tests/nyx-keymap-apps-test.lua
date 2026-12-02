local sys = ...
local passed, failed = 0, 0
local failures = {}

local function check(id, condition, detail)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        failures[#failures + 1] = tostring(id) .. (detail and (": " .. tostring(detail)) or "")
    end
end

local function key(code, repeatFlag, ctrl, alt, shift)
    return {
        ev = "key", p1 = code, p2 = repeatFlag == true,
        ctrl = ctrl == true, alt = alt == true, shift = shift == true,
    }
end

local function char(value, modifiers)
    modifiers = modifiers or {}
    return {
        ev = "char", p1 = value,
        ctrl = modifiers.ctrl == true,
        alt = modifiers.alt == true,
        shift = modifiers.shift == true,
        altGrCandidate = modifiers.altGrCandidate == true,
    }
end

local function expect(map, event, expectedId, options)
    local status, action = map:resolve(event, options)
    return status == "matched" and type(action) == "table" and action.id == expectedId,
        status == "matched" and action and action.id or status
end

local function readSource(path)
    if type(sys.fs) ~= "table" or type(sys.fs.open) ~= "function" then
        return nil, "sys.fs.open unavailable"
    end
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

local function contains(source, value)
    return type(source) == "string" and source:find(value, 1, true) ~= nil
end

local function run()
    local keymap = sys.lib.require("keymap")
    local keys = sys.keys
    check("engine_api", type(keymap) == "table" and keymap.apiVersion == 1
        and type(keymap.create) == "function" and type(keys) == "table")
    if type(keymap) ~= "table" or type(keymap.create) ~= "function" or type(keys) ~= "table" then
        return
    end

    local topMap, topErr = keymap.create(keys, {
        profile = "base", contexts = { "browse" },
        bindings = {
            { id = "top.quit.legacy.lower", action = "app.quit", input = "char", value = "q",
                contexts = { "browse" }, repeatPolicy = "repeatable", description = "Quit top", hint = "q" },
            { id = "top.quit.legacy.upper", action = "app.quit", input = "char", value = "Q",
                contexts = { "browse" }, repeatPolicy = "repeatable", description = "Quit top", hint = "Q" },
        },
    })
    check("top.profile", topMap ~= nil, topErr)
    if topMap then
        check("top.quit.key", expect(topMap, key(keys.q), "app.quit"))
        local pairedQuit = topMap:resolve({
            ev = "char", p1 = "q", ctrl = false, alt = false, shift = false,
            altGrCandidate = false,
            meta = { version = 1, modifiers = {}, precedingKey = { keyCode = keys.q, ["repeat"] = false } },
        })
        check("top.quit_pair_not_double_dispatched", pairedQuit == "suppressed")
        check("top.quit.char_legacy", expect(topMap, char("q"), "app.quit"))
        local altGrStatus = topMap:resolve(char("q", { ctrl = true, alt = true, altGrCandidate = true }))
        check("top.altgr_not_quit", altGrStatus == "unhandled")
    end

    local sysmonMap, sysmonErr = keymap.create(keys, {
        profile = "monitor", contexts = { "browse" },
        bindings = {
            { id = "monitor.page.select.11.key", action = "page.select", input = "key", key = "h",
                value = 11, contexts = { "browse" }, repeatPolicy = "edge", description = "Select hardware events page", hint = "h" },
            { id = "monitor.page.select.11.char", action = "page.select", input = "char", value = "h",
                contexts = { "browse" }, repeatPolicy = "edge", description = "Select hardware events page", hint = "h" },
            { id = "monitor.quit.legacy.lower", action = "app.quit", input = "char", value = "q",
                contexts = { "browse" }, repeatPolicy = "repeatable", description = "Quit sysmon", hint = "q" },
            { id = "monitor.quit.legacy.upper", action = "app.quit", input = "char", value = "Q",
                contexts = { "browse" }, repeatPolicy = "repeatable", description = "Quit sysmon", hint = "Q" },
        },
    })
    check("sysmon.profile", sysmonMap ~= nil, sysmonErr)
    if sysmonMap then
        check("sysmon.page_1", expect(sysmonMap, key(keys.one), "page.select"))
        check("sysmon.page_10", expect(sysmonMap, key(keys.zero), "page.select"))
        check("sysmon.page_previous", expect(sysmonMap, key(keys.left), "page.previous"))
        check("sysmon.page_next", expect(sysmonMap, key(keys.right), "page.next"))
        check("sysmon.refresh", expect(sysmonMap, key(keys.r), "view.refresh"))
        local eventOK, eventDetail = expect(sysmonMap, key(keys.h), "page.select")
        check("sysmon.events", eventOK, eventDetail)
        local eventCharPair = sysmonMap:resolve({
            ev = "char", p1 = "h", ctrl = false, alt = false, shift = false,
            altGrCandidate = false,
            meta = { version = 1, modifiers = {}, precedingKey = { keyCode = keys.h, ["repeat"] = false } },
        })
        check("sysmon.key_action_consumes_char_pair", eventCharPair == "suppressed")
        check("sysmon.quit", expect(sysmonMap, key(keys.q), "app.quit"))

        local layout = sys.lib.require("sysmon_layout")
        local footer = layout.footerCommands(sysmonMap:getHints())
        local byId = {}
        for _, command in ipairs(footer) do byId[command.id] = command end
        check("sysmon.footer_commands_are_semantic", type(footer) == "table"
            and byId.pages and byId.pages.shortcut == "1-9,0"
            and byId["page-navigation"] and byId["page-navigation"].shortcut == "Left/Right"
            and byId.scroll and byId.scroll.shortcut == "Up/Down"
            and byId.events and byId.events.shortcut == "h"
            and byId.refresh and byId.refresh.shortcut == "r"
            and byId.quit and byId.quit.shortcut:lower() == "q")

        local sourceChecks = {
            { "/bin/top.lua", 'ui:drawCommandBar(' },
            { "/bin/sysmon.lua", 'ui:drawCommandBar(' },
            { "/bin/nyx-debug.lua", 'ui:drawCommandBar(' },
            { "/bin/man.lua", 'callUi("drawCommandBar"' },
            { "/bin/edit.lua", 'sharedUi:layoutCommandBar(' },
        }
        local allCommandBars = true
        for _, sourceCheck in ipairs(sourceChecks) do
            local source = readSource(sourceCheck[1])
            if not contains(source, sourceCheck[2]) then allCommandBars = false end
        end
        check("all_interactive_apps_use_shared_command_bar", allCommandBars)
    end

    local manMap, manErr = keymap.create(keys, {
        profile = "searchable_list", contexts = { "list" },
        bindings = {
            { id = "man.search.open.slash", action = "search.open", input = "char", value = "/",
                contexts = { "list", "search_results", "detail" }, repeatPolicy = "edge", description = "Open topic search", hint = "/" },
            { id = "man.search.apply.enter", action = "search.apply", input = "key", key = "enter",
                contexts = { "search" }, repeatPolicy = "edge", description = "Apply topic search", hint = "Enter" },
            { id = "man.search.apply.numpad_enter", action = "search.apply", input = "key", key = "numPadEnter",
                optional = true, contexts = { "search" }, repeatPolicy = "edge", description = "Apply topic search", hint = "Num Enter" },
            { id = "man.quit.legacy.lower", action = "app.quit", input = "char", value = "q",
                contexts = { "list", "search_results", "detail" }, repeatPolicy = "repeatable", description = "Quit manual", hint = "q" },
            { id = "man.quit.legacy.upper", action = "app.quit", input = "char", value = "Q",
                contexts = { "list", "search_results", "detail" }, repeatPolicy = "repeatable", description = "Quit manual", hint = "Q" },
        },
    })
    check("man.profile", manMap ~= nil, manErr)
    if manMap then
        local slashSourceKey = keys.slash or keys.f
        local slashKeyStatus = manMap:resolve(key(slashSourceKey, false))
        local slashCharStatus, slashAction = manMap:resolve({
            ev = "char", p1 = "/", ctrl = false, alt = false, shift = false,
            altGrCandidate = false,
            meta = { version = 1, modifiers = {}, precedingKey = { keyCode = slashSourceKey, ["repeat"] = false } },
        })
        check("man.search_open", slashKeyStatus == "unhandled"
            and slashCharStatus == "matched" and slashAction and slashAction.id == "search.open",
            tostring(slashKeyStatus) .. "/" .. tostring(slashCharStatus) .. "/" .. tostring(slashAction and slashAction.id))
        local searchToken, searchErr = manMap:pushContext("search", { fallthrough = false })
        check("man.search_context", searchToken ~= nil, searchErr)
        if searchToken then
            local slashRepeatKey = manMap:resolve(key(slashSourceKey, true))
            local slashRepeatChar = manMap:resolve({
                ev = "char", p1 = "/", ctrl = false, alt = false, shift = false,
                altGrCandidate = false,
                meta = { version = 1, modifiers = {}, precedingKey = { keyCode = slashSourceKey, ["repeat"] = true } },
            })
            check("man.search_shortcut_repeat_does_not_become_text", slashRepeatKey == "unhandled"
                and slashRepeatChar == "suppressed")
            check("man.search_cancel", expect(manMap, key(keys.escape), "app.cancel"))
            local qStatus = manMap:resolve(key(keys.q))
            check("man.search_does_not_quit", qStatus == "unhandled")
            check("man.search_apply", expect(manMap, key(keys.enter), "search.apply"))
            check("man.search_apply_numpad", expect(manMap, key(keys.numPadEnter), "search.apply"))
            check("man.search_text_is_not_shortcut", manMap:resolve(char("q")) == "unhandled")
            local popped = manMap:popContext(searchToken)
            check("man.search_pop", popped == true)
        end
        local resultsToken, resultsErr = manMap:pushContext("search_results", { fallthrough = true })
        check("man.results_context", resultsToken ~= nil, resultsErr)
        if resultsToken then
            check("man.next_result", expect(manMap, char("n"), "search.next"))
            check("man.previous_result", expect(manMap, char("N"), "search.previous"))
            check("man.results_cancel", expect(manMap, key(keys.escape), "app.cancel"))
            check("man.results_quit", expect(manMap, key(keys.q), "app.quit"))
            local popped = manMap:popContext(resultsToken)
            check("man.results_pop", popped == true)
        end
        local detailToken, detailErr = manMap:pushContext("detail", { fallthrough = true })
        check("man.detail_context", detailToken ~= nil, detailErr)
        if detailToken then
            check("man.detail_back", expect(manMap, key(keys.escape), "nav.back"))
            check("man.detail_quit", expect(manMap, key(keys.q), "app.quit"))
            local popped = manMap:popContext(detailToken)
            check("man.detail_pop", popped == true)
        end
    end

    local debugMap, debugErr = keymap.create(keys, {
        profile = "diagnostic", contexts = { "browse" },
        bindings = {
            { id = "diagnostic.quit.legacy.lower", action = "app.quit", input = "char", value = "q",
                contexts = { "browse" }, repeatPolicy = "repeatable", description = "Cancel diagnostics", hint = "q" },
            { id = "diagnostic.quit.legacy.upper", action = "app.quit", input = "char", value = "Q",
                contexts = { "browse" }, repeatPolicy = "repeatable", description = "Cancel diagnostics", hint = "Q" },
        },
    })
    check("nyx_debug.profile", debugMap ~= nil, debugErr)
    if debugMap then
        check("nyx_debug.quit_key", expect(debugMap, key(keys.q), "app.quit"))
        local pairedQuit = debugMap:resolve({
            ev = "char", p1 = "q", ctrl = false, alt = false, shift = false,
            altGrCandidate = false,
            meta = { version = 1, modifiers = {}, precedingKey = { keyCode = keys.q, ["repeat"] = false } },
        })
        check("nyx_debug.quit_pair_not_double_dispatched", pairedQuit == "suppressed")
        check("nyx_debug.quit_char_legacy", expect(debugMap, char("q"), "app.quit"))
    end

    local editorMap, editorErr = keymap.create(keys, { profile = "editor", contexts = { "editor" } })
    check("edit.profile", editorMap ~= nil, editorErr)
    if editorMap then
        check("edit.save", expect(editorMap, key(keys.s, false, true, false), "file.save"))
        check("edit.save_as", expect(editorMap, key(keys.w, false, true, false), "file.save_as"))
        check("edit.quit", expect(editorMap, key(keys.q, false, true, false), "app.quit"))
        check("edit.undo_repeat", expect(editorMap, key(keys.z, true, true, false), "edit.undo"))
        check("edit.altgr_not_shortcut", editorMap:resolve(key(keys.s, false, true, true)) == "unhandled")
        check("edit.shift_legacy_ctrl_save", expect(editorMap,
            key(keys.s, false, true, false, true), "file.save", { shiftFallback = true }))
        check("edit.normal_q_is_text", editorMap:resolve(key(keys.q)) == "unhandled")

        local promptToken, promptErr = editorMap:pushContext("prompt", { fallthrough = false })
        check("edit.prompt_context", promptToken ~= nil, promptErr)
        if promptToken then
            check("edit.prompt_submit", expect(editorMap, key(keys.enter), "prompt.submit"))
            check("edit.prompt_submit_numpad", expect(editorMap, key(keys.numPadEnter), "prompt.submit"))
            check("edit.prompt_backspace_repeat", expect(editorMap, key(keys.backspace, true), "prompt.backspace"))
            check("edit.prompt_escape_cancel", expect(editorMap, key(keys.escape), "app.cancel"))
            check("edit.prompt_plain_text_unhandled", editorMap:resolve(char("q")) == "unhandled")
            check("edit.prompt_blocks_editor_shortcuts", editorMap:resolve(key(keys.s, false, true, false)) == "unhandled")
            local hints = editorMap:getHints()
            local promptHasEnter, promptHasEsc, promptLeaksSave = false, false, false
            for _, hint in ipairs(hints) do
                if hint.action == "prompt.submit" then promptHasEnter = true end
                if hint.action == "app.cancel" then promptHasEsc = true end
                if hint.action == "file.save" then promptLeaksSave = true end
            end
            check("edit.prompt_hints_match_context", promptHasEnter and promptHasEsc and not promptLeaksSave)
            check("edit.prompt_pop", editorMap:popContext(promptToken) == true)
        end

        local menuToken, menuErr = editorMap:pushContext("menu", { fallthrough = false })
        check("edit.menu_context", menuToken ~= nil, menuErr)
        if menuToken then
            check("edit.menu_previous", expect(editorMap, key(keys.left), "menu.previous"))
            check("edit.menu_next", expect(editorMap, key(keys.right), "menu.next"))
            check("edit.menu_activate", expect(editorMap, key(keys.enter), "menu.activate"))
            check("edit.menu_activate_numpad", expect(editorMap, key(keys.numPadEnter), "menu.activate"))
            check("edit.menu_close", expect(editorMap, key(keys.down), "menu.close"))
            check("edit.menu_blocks_editor_shortcuts", editorMap:resolve(key(keys.s, false, true, false)) == "unhandled")
            check("edit.menu_escape_cancel", expect(editorMap, key(keys.escape), "app.cancel"))
            check("edit.menu_pop", editorMap:popContext(menuToken) == true)
        end

        local dialogToken, dialogErr = editorMap:pushContext("dialog", { fallthrough = false })
        check("edit.dialog_context", dialogToken ~= nil, dialogErr)
        if dialogToken then
            check("edit.dialog_previous", expect(editorMap, key(keys.up, true), "dialog.previous"))
            check("edit.dialog_next_tab", expect(editorMap, key(keys.tab, true), "dialog.next"))
            check("edit.dialog_activate", expect(editorMap, key(keys.enter), "dialog.activate"))
            check("edit.dialog_activate_numpad", expect(editorMap, key(keys.numPadEnter), "dialog.activate"))
            check("edit.dialog_escape_cancel", expect(editorMap, key(keys.escape), "app.cancel"))
            local saveKeyStatus = editorMap:resolve(key(keys.s, false))
            local saveCharStatus, saveAction = editorMap:resolve({
                ev = "char", p1 = "s", ctrl = false, alt = false, shift = false,
                altGrCandidate = false,
                meta = { version = 1, modifiers = {}, precedingKey = { keyCode = keys.s, ["repeat"] = false } },
            })
            check("edit.dialog_save", saveKeyStatus == "unhandled"
                and saveCharStatus == "matched" and saveAction.id == "dialog.save")
            local savePromptToken = editorMap:pushContext("prompt", { fallthrough = false })
            local saveRepeatKey = editorMap:resolve(key(keys.s, true))
            local saveRepeatChar = editorMap:resolve({
                ev = "char", p1 = "s", ctrl = false, alt = false, shift = false,
                altGrCandidate = false,
                meta = { version = 1, modifiers = {}, precedingKey = { keyCode = keys.s, ["repeat"] = true } },
            })
            check("edit.dialog_save_repeat_not_prompt_text", savePromptToken ~= nil
                and saveRepeatKey == "unhandled" and saveRepeatChar == "suppressed")
            check("edit.dialog_save_prompt_pop", editorMap:popContext(savePromptToken) == true)
            check("edit.dialog_save_shifted", expect(editorMap, char("S"), "dialog.save"))
            check("edit.dialog_discard", expect(editorMap, char("d"), "dialog.discard"))
            check("edit.dialog_cancel_choice", expect(editorMap, char("c"), "dialog.cancel"))
            check("edit.dialog_altgr_suppressed", editorMap:resolve(char("s", { ctrl = true, alt = true, altGrCandidate = true })) == "unhandled")
            check("edit.dialog_quit_not_inherited", editorMap:resolve(key(keys.q)) == "unhandled")
            check("edit.dialog_pop", editorMap:popContext(dialogToken) == true)
        end

        local helpToken, helpErr = editorMap:pushContext("help", { fallthrough = false })
        check("edit.help_context", helpToken ~= nil, helpErr)
        if helpToken then
            check("edit.help_enter_close", expect(editorMap, key(keys.enter), "help.close"))
            check("edit.help_numpad_close", expect(editorMap, key(keys.numPadEnter), "help.close"))
            check("edit.help_escape_close", expect(editorMap, key(keys.escape), "help.close"))
            check("edit.help_q_close", expect(editorMap, char("q"), "help.close"))
            check("edit.help_space_close", expect(editorMap, char(" "), "help.close"))
            check("edit.help_blocks_editor_shortcuts", editorMap:resolve(key(keys.s, false, true, false)) == "unhandled")
            check("edit.help_pop", editorMap:popContext(helpToken) == true)
        end
    end

    local contracts = {
        { "/bin/top.lua", 'profile = "base"', "keymap:resolve(", 'action.id == "app.quit"' },
        { "/bin/sysmon.lua", 'profile = "monitor"', "keymap:resolve(", 'action.id == "page.previous"', 'action.id == "view.refresh"' },
        { "/bin/man.lua", 'profile = "searchable_list"', "keymap:resolve(", 'id == "search.apply"',
            'id = "man.search.apply.numpad_enter"', 'status == "suppressed"' },
        { "/bin/nyx-debug.lua", 'profile = "diagnostic"', "keymap:resolve(", 'action.id == "app.quit"' },
        { "/bin/edit.lua", 'profile = "editor"', "resolveEditorKey(p, true)", "applyEditorKeyAction(action)",
            'pushEditorKeyContext("prompt"', 'pushEditorKeyContext("menu"',
            'pushEditorKeyContext("dialog"', 'pushEditorKeyContext("help"', 'status == "suppressed"' },
        { "/lib/keymap_profiles.lua", 'id = "editor.prompt.submit"', 'id = "editor.prompt.submit.numpad_enter"',
            'id = "editor.menu.activate"', 'id = "editor.menu.activate.numpad_enter"',
            'id = "editor.dialog.activate"', 'id = "editor.dialog.activate.numpad_enter"',
            'id = "editor.help.close.enter"', 'id = "editor.help.close.numpad_enter"' },
    }
    local loadedSources = {}
    for index, contract in ipairs(contracts) do
        local path = contract[1]
        local source, sourceErr = readSource(path)
        loadedSources[path] = source
        local ok = type(source) == "string"
        for requiredIndex = 2, #contract do
            ok = ok and contains(source, contract[requiredIndex])
        end
        check("source_contract_" .. tostring(index), ok, sourceErr or path)
    end
    local manSource = loadedSources["/bin/man.lua"] or ""
    local manHandlerStart = manSource:find("local function handleChar(input)", 1, true)
    local manResolveAt = manHandlerStart and manSource:find("keymap:resolve(input", manHandlerStart, true)
    local manSearchTextAt = manHandlerStart and manSource:find("if searchMode then", manHandlerStart, true)
    check("man_resolves_shortcuts_before_search_text", manHandlerStart ~= nil
        and manResolveAt ~= nil and manSearchTextAt ~= nil and manResolveAt < manSearchTextAt)
end

local ok, err = xpcall(run, function(value) return tostring(value) end)
if not ok then
    failed = failed + 1
    failures[#failures + 1] = "fatal: " .. tostring(err)
end

sys.io.writeLine(string.format("KEYMAP APPS P%d F%d", passed, failed), failed == 0 and "5" or "e")
for index = 1, #failures do sys.io.writeLine("  " .. failures[index], "e") end
if failed > 0 then sys.proc.exit(1) end
sys.proc.exit(0)
