
local sys = ...
local passed, failed = 0, 0
local failures = {}

local function check(id, condition, detail)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        failures[#failures + 1] = tostring(id)
            .. (detail and (": " .. tostring(detail)) or "")
    end
end

local function run()
    local uiLibrary = sys.lib.require("ui")
    check("ui_module", type(uiLibrary) == "table" and uiLibrary.apiVersion == 1
        and type(uiLibrary.create) == "function")
    if type(uiLibrary) ~= "table" or type(uiLibrary.create) ~= "function" then return end

    local currentWidth, currentHeight = 80, 8
    local renderedRows = {}
    local tty = {
        getSize = function() return currentWidth, currentHeight end,
        clear = function() renderedRows = {}; return true end,
        blitRow = function(_, row, text, foreground, background)
            if type(row) ~= "number" or row < 1 or row > currentHeight
                or type(text) ~= "string" or #text ~= currentWidth
                or type(foreground) ~= "string" or #foreground ~= currentWidth
                or type(background) ~= "string" or #background ~= currentWidth then
                return false, "invalid row geometry"
            end
            renderedRows[row] = {
                text = text, foreground = foreground, background = background,
            }
            return true
        end,
    }
    local ui, createErr = uiLibrary.create(tty, 1)
    check("ui_instance", type(ui) == "table", createErr)
    if type(ui) ~= "table" then return end

    check("layout_api", type(ui.layoutCommandBar) == "function")
    check("draw_api", type(ui.drawCommandBar) == "function")
    if type(ui.layoutCommandBar) ~= "function" or type(ui.drawCommandBar) ~= "function" then return end

    local paletteOK, palette = ui:layoutCommandBar({
        { id = "palette", label = "Palette", shortcut = "p" },
    }, { row = currentHeight, width = 16 })
    check("cc_tweaked_blit_palette_black_on_white",
        paletteOK == true and palette.foreground == string.rep("f", 16)
        and palette.background == string.rep("0", 16))

    local commands = {
        { id = "quit", action = "app.quit", label = "Quit", shortcut = "q",
            compactLabel = "Quit", priority = 100 },
        { id = "pages", label = "Pages", shortcut = "1-9,0", compactLabel = "Pages", priority = 90 },
        { id = "navigate", label = "Page", shortcut = "Left/Right", compactLabel = "Page", priority = 80 },
        { id = "scroll", label = "Scroll", shortcut = "Up/Down", compactLabel = "Scroll", priority = 70 },
        { id = "help", label = "Help", shortcut = "F1", compactLabel = "Help", priority = 60 },
        { id = "refresh", label = "Refresh", shortcut = "r", compactLabel = "Ref", priority = 50 },
        { id = "status", label = "Auto refresh 1s", compactLabel = "Refresh 1s",
            static = true, priority = 10 },
    }

    local widths = { 1, 2, 3, 5, 8, 12, 20, 32, 40, 64, 80 }
    for index, width in ipairs(widths) do
        currentWidth = width
        local ok, layout = ui:layoutCommandBar(commands, { row = currentHeight, gap = 2 })
        check("layout_width_" .. tostring(width), ok == true and type(layout) == "table",
            layout)
        if ok == true and type(layout) == "table" then
            check("text_width_" .. tostring(width), #layout.text == width)
            check("foreground_width_" .. tostring(width), #layout.foreground == width)
            check("background_width_" .. tostring(width), #layout.background == width)
            check("monochrome_foreground_" .. tostring(width),
                layout.foreground == string.rep("f", width))
            check("monochrome_background_" .. tostring(width),
                layout.background == string.rep("0", width))
            check("overflow_accounting_" .. tostring(width),
                layout.overflowCount == #layout.hidden)
            local visible = {}
            for _, id in ipairs(layout.visible) do visible[id] = true end
            for _, button in ipairs(layout.buttons) do
                check("button_bounds_" .. tostring(width) .. "_" .. tostring(button.id),
                    button.x1 >= 1 and button.x2 >= button.x1 and button.x2 <= width
                    and button.y == currentHeight)
                check("button_is_visible_" .. tostring(width) .. "_" .. tostring(button.id),
                    visible[button.id] == true)
            end
            for _, id in ipairs(layout.hidden) do
                check("hidden_not_visible_" .. tostring(width) .. "_" .. tostring(id),
                    visible[id] ~= true)
            end
        end
    end

    for _, themeName in ipairs({ "nyx-dark", "nyx-light", "monochrome" }) do
        local themeOK = ui:setTheme(themeName)
        local themedOK, themedLayout = ui:layoutCommandBar(commands, { row = currentHeight })
        check("theme_set_" .. themeName, themeOK == true)
        check("theme_independent_foreground_" .. themeName,
            themedOK == true and themedLayout.foreground == string.rep("f", currentWidth))
        check("theme_independent_background_" .. themeName,
            themedOK == true and themedLayout.background == string.rep("0", currentWidth))
    end
    local overrideOK = ui:setTheme("nyx-dark", {
        foreground = "e", background = "1", footerForeground = "e",
        footerBackground = "1", buttonForeground = "e", buttonBackground = "1",
    })
    local overrideLayoutOK, overrideLayout = ui:layoutCommandBar(commands, { row = currentHeight })
    check("theme_override_set", overrideOK == true)
    check("theme_override_does_not_change_commandbar",
        overrideLayoutOK == true
        and overrideLayout.foreground == string.rep("f", currentWidth)
        and overrideLayout.background == string.rep("0", currentWidth))
    ui:setTheme("nyx-dark")

    currentWidth = 100
    local wideOK, wide = ui:layoutCommandBar(commands, { row = currentHeight })
    check("wide_shows_everything", wideOK == true and wide.overflowCount == 0
        and #wide.visible == #commands and wide.mode == "full")

    currentWidth = 88
    local compactOK, compact = ui:layoutCommandBar(commands, { row = currentHeight })
    check("compact_mode_keeps_all_items", compactOK == true
        and compact.mode == "compact" and compact.overflowCount == 0
        and #compact.visible == #commands)

    currentWidth = 64
    local keysOK, keysOnly = ui:layoutCommandBar(commands, { row = currentHeight })
    check("key_only_mode_keeps_all_items", keysOK == true
        and keysOnly.mode == "keys" and keysOnly.overflowCount == 0
        and #keysOnly.visible == #commands)

    currentWidth = 32
    local priorityOK, priority = ui:layoutCommandBar(commands, { row = currentHeight })
    local priorityVisible = {}
    if priorityOK and type(priority) == "table" then
        for _, id in ipairs(priority.visible) do priorityVisible[id] = true end
    end
    check("priority_mode_keeps_primary_command", priorityOK == true
        and priority.mode == "priority" and priority.overflowCount > 0
        and priorityVisible.quit == true)

    currentWidth = 1
    local oneCellOK, oneCell = ui:layoutCommandBar(commands, { row = currentHeight })
    check("one_cell_overflow_marker", oneCellOK == true and oneCell.mode == "priority"
        and oneCell.text == "+" and #oneCell.text == 1
        and oneCell.overflowCount == #oneCell.hidden)

    currentWidth = 24
    local drawOK, drawMeta = ui:drawCommandBar(currentHeight, commands, { gap = 1 })
    check("draw_command_bar", drawOK == true and type(drawMeta) == "table"
        and type(renderedRows[currentHeight]) == "table")
    if renderedRows[currentHeight] then
        check("drawn_row_exact_width", #renderedRows[currentHeight].text == currentWidth)
        check("drawn_maps_exact_width", #renderedRows[currentHeight].foreground == currentWidth
            and #renderedRows[currentHeight].background == currentWidth)
        check("drawn_row_black_text", renderedRows[currentHeight].foreground == string.rep("f", currentWidth))
        check("drawn_row_white_background", renderedRows[currentHeight].background == string.rep("0", currentWidth))
    end

    currentWidth = 80
    local clickable = {
        { id = "back", label = "Back", shortcut = "Esc", priority = 90, clickable = true },
        { id = "find", label = "Find", shortcut = "/", priority = 80, clickable = true },
        { id = "status", label = "Read only", static = true, priority = 10 },
    }
    local clickOK, clickMeta = ui:layoutCommandBar(clickable, { row = 7, gap = 2 })
    check("clickable_hitboxes", clickOK == true and #clickMeta.buttons == 2
        and clickMeta.buttons[1].id == "back" and clickMeta.buttons[2].id == "find"
        and clickMeta.buttons[1].y == 7 and clickMeta.buttons[2].y == 7)

    local invalidOK = ui:layoutCommandBar({ [1] = { id = "a", label = "A" }, [3] = { id = "c", label = "C" } })
    check("reject_sparse_command_array", invalidOK == false)
    local invalidItemOK = ui:layoutCommandBar({ "not a descriptor" })
    check("reject_non_table_command", invalidItemOK == false)
    local invalidWidthOK = ui:layoutCommandBar(commands, { width = currentWidth + 1 })
    check("reject_width_outside_tty", invalidWidthOK == false)
    local duplicateIdOK = ui:layoutCommandBar({
        { id = "same", label = "One" }, { id = "same", label = "Two" },
    })
    check("reject_duplicate_command_ids", duplicateIdOK == false)
    local repeatedActionOK, repeatedAction = ui:layoutCommandBar({
        { action = "nav.back", label = "Back" },
        { action = "nav.back", label = "Close" },
    })
    check("action_is_not_ui_identity", repeatedActionOK == true
        and type(repeatedAction) == "table" and repeatedAction.visible[1] == "1"
        and repeatedAction.visible[2] == "2")
    local nonAsciiOK = ui:layoutCommandBar({
        { id = "accent", label = "Închide", shortcut = "q" },
    })
    check("reject_multibyte_command_text", nonAsciiOK == false)
    local nonClickableOK, nonClickable = ui:layoutCommandBar({
        { id = "display", label = "Information", shortcut = "i" },
    })
    check("non_clickable_is_not_hit_tested", nonClickableOK == true
        and type(nonClickable) == "table" and #nonClickable.buttons == 0)
    local contradictoryOK = ui:layoutCommandBar({
        { id = "static-click", label = "Status", static = true, clickable = true },
    })
    check("reject_static_clickable_item", contradictoryOK == false)
    local badOptionsOK = ui:layoutCommandBar(commands, "invalid")
    check("reject_non_table_options", badOptionsOK == false)
    local badDrawOptionsOK = ui:drawCommandBar(currentHeight, commands, "invalid")
    check("draw_reject_non_table_options", badDrawOptionsOK == false)
    local badLabelOK = ui:layoutCommandBar({ { id = "bad-label", label = 12 } })
    check("reject_non_string_label", badLabelOK == false)
    local badPriorityOK = ui:layoutCommandBar({
        { id = "bad-priority", label = "Bad", priority = "high" },
    })
    check("reject_non_numeric_priority", badPriorityOK == false)
    local badClickableOK = ui:layoutCommandBar({
        { id = "bad-click", label = "Bad", clickable = "yes" },
    })
    check("reject_non_boolean_clickable", badClickableOK == false)
    local disabledOK, disabled = ui:layoutCommandBar({
        { id = "disabled", label = "Disabled", shortcut = "x",
            clickable = true, disabled = true },
    })
    check("disabled_button_has_no_hitbox", disabledOK == true
        and type(disabled) == "table" and #disabled.buttons == 0)
end

local ok, err = xpcall(run, function(value) return tostring(value) end)
if not ok then
    failed = failed + 1
    failures[#failures + 1] = "fatal: " .. tostring(err)
end

sys.io.writeLine(string.format("COMMANDBAR P%d F%d", passed, failed), failed == 0 and "5" or "e")
for index = 1, #failures do sys.io.writeLine("  " .. failures[index], "e") end
if failed > 0 then sys.proc.exit(1) end
sys.proc.exit(0)
