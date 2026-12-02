-- /lib/ui.lua | NyxOS Console UI Toolkit v1.6.2

local M = {
    version = "1.6.2",
    apiVersion = 1,
}

local COMMAND_BAR_FOREGROUND = "f"
local COMMAND_BAR_BACKGROUND = "0"

local DEFAULT_THEME = {
    foreground = "0",
    background = "f",
    mutedForeground = "8",
    accentForeground = "9",
    sectionForeground = "b",
    headerForeground = "f",
    headerBackground = "8",
    footerForeground = "f",
    footerBackground = "8",
    tableHeaderForeground = "4",
    tableHeaderBackground = "f",
    successForeground = "5",
    warningForeground = "e",
    errorForeground = "e",
    selectedForeground = "f",
    selectedBackground = "9",
    borderForeground = "8",
    dialogForeground = "0",
    dialogBackground = "f",
    dialogTitleForeground = "f",
    dialogTitleBackground = "8",
    buttonForeground = "0",
    buttonBackground = "f",
    notificationSuccessForeground = "f",
    notificationSuccessBackground = "5",
    notificationWarningForeground = "0",
    notificationWarningBackground = "e",
    notificationErrorForeground = "f",
    notificationErrorBackground = "e",
    notificationInfoForeground = "f",
    notificationInfoBackground = "9",
    inputForeground = "0",
    inputBackground = "f",
}

M.theme = DEFAULT_THEME

local BUILTIN_THEMES = {
    ["nyx-dark"] = DEFAULT_THEME,
    ["nyx-light"] = {
        foreground = "0", background = "f", mutedForeground = "8",
        accentForeground = "9", sectionForeground = "b",
        headerForeground = "f", headerBackground = "1",
        footerForeground = "f", footerBackground = "1",
        tableHeaderForeground = "f", tableHeaderBackground = "1",
        successForeground = "5", warningForeground = "e", errorForeground = "e",
        selectedForeground = "f", selectedBackground = "9",
        borderForeground = "8", dialogForeground = "0", dialogBackground = "f",
        dialogTitleForeground = "f", dialogTitleBackground = "1",
        buttonForeground = "0", buttonBackground = "7",
        notificationSuccessForeground = "f", notificationSuccessBackground = "5",
        notificationWarningForeground = "0", notificationWarningBackground = "e",
        notificationErrorForeground = "f", notificationErrorBackground = "e",
        notificationInfoForeground = "f", notificationInfoBackground = "9",
        inputForeground = "0", inputBackground = "f",
    },
    monochrome = {
        foreground = "0", background = "f", mutedForeground = "8",
        accentForeground = "0", sectionForeground = "0",
        headerForeground = "f", headerBackground = "0",
        footerForeground = "f", footerBackground = "0",
        tableHeaderForeground = "f", tableHeaderBackground = "8",
        successForeground = "0", warningForeground = "0", errorForeground = "0",
        selectedForeground = "f", selectedBackground = "8",
        borderForeground = "8", dialogForeground = "0", dialogBackground = "f",
        dialogTitleForeground = "f", dialogTitleBackground = "0",
        buttonForeground = "f", buttonBackground = "8",
        notificationSuccessForeground = "f", notificationSuccessBackground = "8",
        notificationWarningForeground = "f", notificationWarningBackground = "8",
        notificationErrorForeground = "f", notificationErrorBackground = "8",
        notificationInfoForeground = "f", notificationInfoBackground = "8",
        inputForeground = "0", inputBackground = "f",
    },
}

M.themes = BUILTIN_THEMES

local THEME_KEYS = {
    "foreground", "background", "mutedForeground", "accentForeground",
    "sectionForeground", "headerForeground", "headerBackground",
    "footerForeground", "footerBackground", "tableHeaderForeground",
    "tableHeaderBackground", "successForeground", "warningForeground",
    "errorForeground", "selectedForeground", "selectedBackground",
    "borderForeground", "dialogForeground", "dialogBackground",
    "dialogTitleForeground", "dialogTitleBackground", "buttonForeground",
    "buttonBackground", "notificationSuccessForeground",
    "notificationSuccessBackground", "notificationWarningForeground",
    "notificationWarningBackground", "notificationErrorForeground",
    "notificationErrorBackground", "notificationInfoForeground",
    "notificationInfoBackground", "inputForeground", "inputBackground",
}

local function toInteger(value, fallback, minimum)
    local number = tonumber(value)
    if type(number) ~= "number" or number ~= number
        or number == math.huge or number == -math.huge then
        number = fallback
    end
    number = math.floor(number)
    if minimum and number < minimum then number = minimum end
    return number
end

local function cleanText(value)
    return tostring(value == nil and "" or value):gsub("[%c]", " ")
end

local function validColor(value, fallback)
    if type(value) == "string" and #value == 1 and value:match("^[0-9a-fA-F]$") then
        return value:lower()
    end
    return fallback
end

local function padRight(value, width)
    value = cleanText(value)
    if #value >= width then return value:sub(1, width) end
    return value .. string.rep(" ", width - #value)
end

local function padLeft(value, width)
    value = cleanText(value)
    if #value >= width then return value:sub(1, width) end
    return string.rep(" ", width - #value) .. value
end

local function copyTheme(overrides, base)
    local theme = {}
    base = type(base) == "table" and base or DEFAULT_THEME
    for _, key in ipairs(THEME_KEYS) do
        theme[key] = validColor(base[key], DEFAULT_THEME[key])
        if type(overrides) == "table" then
            theme[key] = validColor(overrides[key], theme[key])
        end
    end
    return theme
end

local function resolveTheme(specification, overrides)
    local base = DEFAULT_THEME
    local name = "nyx-dark"
    if type(specification) == "string" then
        local normalized = specification:lower():gsub("[%s_]+", "-")
        if BUILTIN_THEMES[normalized] then
            base = BUILTIN_THEMES[normalized]
            name = normalized
        end
    elseif type(specification) == "table" then
        base = specification
        name = "custom"
    end
    return copyTheme(overrides, base), name
end

local function styleColors(theme, style, defaultFg, defaultBg)
    style = type(style) == "table" and style or {}
    return validColor(style.fg, defaultFg or theme.foreground),
        validColor(style.bg, defaultBg or theme.background)
end

local function composeHeader(title, subtitle, width)
    title = cleanText(title)
    subtitle = cleanText(subtitle)
    if #subtitle == 0 then return padRight(title, width) end
    if width <= 0 then return "" end
    if #title + #subtitle + 2 <= width then
        return title .. string.rep(" ", width - #title - #subtitle) .. subtitle
    end
    return padRight(title .. " | " .. subtitle, width)
end

local function columnLayout(availableWidth, columns, requestedGap)
    local gap = toInteger(requestedGap, 1, 0)
    local visible = {}

    for index, definition in ipairs(columns or {}) do
        if type(definition) == "table" then
            local label = cleanText(definition.label or definition.key or "")
            local desired = toInteger(definition.width, #label, 1)
            desired = math.max(desired, #label)
            local minimum = toInteger(definition.minWidth, math.min(desired, 1), 1)
            minimum = math.min(minimum, desired)
            visible[#visible + 1] = {
                source = definition,
                index = index,
                key = definition.key,
                label = label,
                width = math.min(desired, math.max(1, availableWidth)),
                desired = desired,
                minimum = math.min(minimum, math.max(1, availableWidth)),
                flex = toInteger(definition.flex, 0, 0),
                shrinkPriority = toInteger(definition.shrinkPriority, 0, 0),
                hidePriority = toInteger(definition.hidePriority, 0, 0),
            }
        end
    end

    local function totalWidth()
        local total = math.max(0, #visible - 1) * gap
        for _, column in ipairs(visible) do total = total + column.width end
        return total
    end

    if availableWidth <= 0 then return {}, gap end

    while totalWidth() > availableWidth do
        local candidate
        for _, column in ipairs(visible) do
            if column.width > column.minimum then
                if not candidate
                    or column.shrinkPriority > candidate.shrinkPriority
                    or (column.shrinkPriority == candidate.shrinkPriority
                        and column.width > candidate.width) then
                    candidate = column
                end
            end
        end
        if not candidate then break end
        candidate.width = candidate.width - 1
    end

    while totalWidth() > availableWidth do
        local candidateIndex, candidate
        for index, column in ipairs(visible) do
            if column.hidePriority > 0 and (not candidate
                or column.hidePriority > candidate.hidePriority) then
                candidateIndex, candidate = index, column
            end
        end
        if not candidate then break end
        table.remove(visible, candidateIndex)
    end

    while totalWidth() > availableWidth do
        local candidate
        for _, column in ipairs(visible) do
            if column.width > 1 and (not candidate or column.width > candidate.width) then
                candidate = column
            end
        end
        if not candidate then break end
        candidate.width = candidate.width - 1
    end
    while #visible > 1 and totalWidth() > availableWidth do
        table.remove(visible)
    end
    if #visible == 1 and visible[1].width > availableWidth then
        visible[1].width = availableWidth
    end

    local extra = math.max(0, availableWidth - totalWidth())
    if extra > 0 then
        local weightTotal = 0
        local flexCount = 0
        for _, column in ipairs(visible) do
            if column.flex > 0 then
                weightTotal = weightTotal + column.flex
                flexCount = flexCount + 1
            end
        end
        if weightTotal > 0 then
            local remainingFlex = flexCount
            for _, column in ipairs(visible) do
                if column.flex > 0 and extra > 0 then
                    local share
                    if remainingFlex == 1 then
                        share = extra
                    else
                        share = math.floor(extra * column.flex / weightTotal)
                    end
                    column.width = column.width + share
                    extra = extra - share
                    weightTotal = weightTotal - column.flex
                    remainingFlex = remainingFlex - 1
                end
            end
        end
    end

    return visible, gap
end

function M.create(ttyApi, ttyId, options)
    if type(ttyApi) ~= "table" then return nil, "TTY API is required" end
    if type(ttyApi.getSize) ~= "function" or type(ttyApi.clear) ~= "function" then
        return nil, "TTY API is missing getSize() or clear()"
    end
    if type(ttyApi.blitRow) ~= "function"
        and (type(ttyApi.setCursor) ~= "function" or type(ttyApi.write) ~= "function") then
        return nil, "TTY API must provide blitRow() or setCursor()/write()"
    end

    options = type(options) == "table" and options or {}
    local themeSpec = options.theme
    if themeSpec == nil then themeSpec = options.themeName end
    local theme, themeName = resolveTheme(themeSpec, options.themeOverrides)
    if type(options.theme) == "table" then
        theme = copyTheme(options.theme, DEFAULT_THEME)
        if type(options.themeOverrides) == "table" then
            theme = copyTheme(options.themeOverrides, theme)
        end
        themeName = "custom"
    end
    local id = toInteger(ttyId, 1, 1)
    local ui = {}

    local function safeTtyCall(methodName, ...)
        local method = ttyApi[methodName]
        if type(method) ~= "function" then
            return false, "TTY API does not provide " .. methodName .. "()"
        end
        local callOk, result, detail = pcall(method, ...)
        if not callOk then return false, tostring(result) end
        if result ~= true then
            return false, tostring(detail or ("TTY " .. methodName .. " failed"))
        end
        return true
    end

    local function getSize()
        local callOk, width, height, detail = pcall(ttyApi.getSize)
        if not callOk then return nil, nil, tostring(width) end
        if type(width) ~= "number" or width ~= width
            or width == math.huge or width == -math.huge or width < 1 or width % 1 ~= 0
            or type(height) ~= "number" or height ~= height
            or height == math.huge or height == -math.huge or height < 1 or height % 1 ~= 0 then
            return nil, nil, tostring(detail or "TTY returned invalid dimensions")
        end
        return width, height
    end

    local function drawFullRow(row, text, style)
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 0, 0)
        if row < 1 or row > height then return false, "Row out of bounds" end

        text = padRight(text, width)
        local fg, bg = styleColors(theme, style)
        if type(ttyApi.blitRow) == "function" then
            local callOk, result, detail = pcall(ttyApi.blitRow, id, row, text,
                string.rep(fg, width), string.rep(bg, width))
            if not callOk then return false, tostring(result) end
            if result ~= true then return false, tostring(detail or "TTY blitRow failed") end
            return true
        end
        local cursorOk, cursorResult, cursorErr = pcall(ttyApi.setCursor, id, 1, row)
        if not cursorOk then return false, tostring(cursorResult) end
        if cursorResult ~= true then
            return false, tostring(cursorErr or "TTY setCursor failed")
        end
        local writeOk, writeResult, writeErr = pcall(ttyApi.write, id, text, fg, bg)
        if not writeOk then return false, tostring(writeResult) end
        if writeResult ~= true then return false, tostring(writeErr or "TTY write failed") end
        return true
    end

    local function drawSegmentsRow(row, segments, defaultStyle)
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 0, 0)
        if row < 1 or row > height then return false, "Row out of bounds" end

        local defaultFg, defaultBg = styleColors(theme, defaultStyle)
        local textParts, foregroundParts, backgroundParts = {}, {}, {}
        local normalized = {}
        local remaining = width
        for _, segment in ipairs(type(segments) == "table" and segments or {}) do
            if remaining <= 0 then break end
            if type(segment) == "table" then
                local text = cleanText(segment.text)
                if #text > remaining then text = text:sub(1, remaining) end
                if #text > 0 then
                    local fg, bg = styleColors(theme, segment.style, defaultFg, defaultBg)
                    normalized[#normalized + 1] = { text = text, fg = fg, bg = bg }
                    textParts[#textParts + 1] = text
                    foregroundParts[#foregroundParts + 1] = string.rep(fg, #text)
                    backgroundParts[#backgroundParts + 1] = string.rep(bg, #text)
                    remaining = remaining - #text
                end
            end
        end
        if remaining > 0 then
            local padding = string.rep(" ", remaining)
            normalized[#normalized + 1] = { text = padding, fg = defaultFg, bg = defaultBg }
            textParts[#textParts + 1] = padding
            foregroundParts[#foregroundParts + 1] = string.rep(defaultFg, remaining)
            backgroundParts[#backgroundParts + 1] = string.rep(defaultBg, remaining)
        end

        if type(ttyApi.blitRow) == "function" then
            local callOk, result, detail = pcall(ttyApi.blitRow, id, row,
                table.concat(textParts), table.concat(foregroundParts), table.concat(backgroundParts))
            if not callOk then return false, tostring(result) end
            if result ~= true then return false, tostring(detail or "TTY blitRow failed") end
            return true
        end

        local column = 1
        for _, segment in ipairs(normalized) do
            if type(ttyApi.setCursor) == "function" then
                local cursorOk, cursorResult, cursorErr = pcall(ttyApi.setCursor,
                    id, column, row)
                if not cursorOk then return false, tostring(cursorResult) end
                if cursorResult ~= true then
                    return false, tostring(cursorErr or "TTY setCursor failed")
                end
            end
            local writeOk, writeResult, writeErr = pcall(ttyApi.write,
                id, segment.text, segment.fg, segment.bg)
            if not writeOk then return false, tostring(writeResult) end
            if writeResult ~= true then
                return false, tostring(writeErr or "TTY write failed")
            end
            column = column + #segment.text
        end
        return true
    end

    local function drawPanelLine(row, x, panelWidth, text, style)
        local width, _, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        x = toInteger(x, 1, 1)
        panelWidth = toInteger(panelWidth, 1, 1)
        local left = string.rep(" ", math.max(0, x - 1))
        local innerWidth = math.max(0, math.min(panelWidth, width - #left))
        return drawFullRow(row, left .. padRight(text, innerWidth), style)
    end

    local function itemLabel(item)
        if type(item) == "table" then
            return cleanText(item.label or item.name or item.text or item.title or "")
        end
        return cleanText(item)
    end

    local function buttonLabel(button)
        if type(button) == "table" then
            return cleanText(button.label or button.text or button.name or "")
        end
        return cleanText(button)
    end

    function ui:getSize()
        return getSize()
    end

    function ui:getLayout()
        local width, height, sizeErr = getSize()
        if not width then return nil, "TTY getSize failed: " .. tostring(sizeErr) end
        return {
            width = width,
            height = height,
            headerRow = 1,
            footerRow = height,
            contentTop = 2,
            contentBottom = math.max(1, height - 1),
            contentHeight = math.max(0, height - 2),
        }
    end

    function ui:getTheme()
        return copyTheme(theme)
    end

    function ui:getThemeName()
        return themeName
    end

    function ui:setTheme(specification, overrides)
        theme, themeName = resolveTheme(specification, overrides)
        return true, themeName
    end

    function ui:clear()
        return safeTtyCall("clear", id)
    end

    function ui:setCursorBlink(enabled)
        return safeTtyCall("setCursorBlink", id, enabled == true)
    end

    function ui:drawRow(row, text, style)
        return drawFullRow(row, text, style)
    end

    function ui:drawStyledRow(row, text, foreground, background)
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 0, 0)
        if row < 1 or row > height then return false, "Row out of bounds" end

        text = cleanText(text)
        if #text > width then text = text:sub(1, width) end
        local textLength = #text
        if textLength < width then text = text .. string.rep(" ", width - textLength) end

        local defaultFg, defaultBg = theme.foreground, theme.background
        local function normalizeMap(value, fallback)
            if type(value) ~= "string" or #value == 0 then
                return string.rep(fallback, width)
            end
            if #value == 1 then
                return string.rep(validColor(value, fallback), width)
            end
            local out = {}
            for index = 1, width do
                out[index] = validColor(value:sub(index, index), fallback)
            end
            return table.concat(out)
        end

        local fg = normalizeMap(foreground, defaultFg)
        local bg = normalizeMap(background, defaultBg)
        if type(ttyApi.blitRow) == "function" then
            return safeTtyCall("blitRow", id, row, text, fg, bg)
        end

        local start = 1
        while start <= width do
            local runFg, runBg = fg:sub(start, start), bg:sub(start, start)
            local finish = start + 1
            while finish <= width and fg:sub(finish, finish) == runFg
                and bg:sub(finish, finish) == runBg do
                finish = finish + 1
            end
            if type(ttyApi.setCursor) == "function" then
                local cursorOk, cursorErr = safeTtyCall("setCursor", id, start, row)
                if not cursorOk then return false, cursorErr end
            end
            local writeOk, writeErr = safeTtyCall("write", id,
                text:sub(start, finish - 1), runFg, runBg)
            if not writeOk then return false, writeErr end
            start = finish
        end
        return true
    end

    function ui:drawHeader(title, subtitle, style)
        local width, _, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        local fg, bg = styleColors(theme, style,
            theme.headerForeground, theme.headerBackground)
        return drawFullRow(1, composeHeader(title, subtitle, width), { fg = fg, bg = bg })
    end

    function ui:drawFooter(text, style)
        local _, height, sizeErr = getSize()
        if not height then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        local fg, bg = styleColors(theme, style,
            theme.footerForeground, theme.footerBackground)
        return drawFullRow(height, text, { fg = fg, bg = bg })
    end

    function ui:beginFrame(title, subtitle, style)
        local ok, err = self:clear()
        if ok ~= true then return false, err or "TTY clear failed" end
        if type(ttyApi.setCursorBlink) == "function" then
            local blinkOk, blinkErr = self:setCursorBlink(false)
            if blinkOk ~= true then return false, blinkErr or "TTY cursor blink update failed" end
        end
        if title ~= nil then
            local headerStyle = style
            if type(style) ~= "table" then
                headerStyle = {
                    fg = theme.headerForeground,
                    bg = theme.headerBackground,
                }
            end
            local drawn, drawErr = self:drawHeader(title, subtitle, headerStyle)
            if drawn == false then return false, drawErr end
        end
        return true
    end

    function ui:drawSection(row, label, style)
        local fg, bg = styleColors(theme, style,
            theme.sectionForeground, theme.background)
        return drawFullRow(row, cleanText(label), { fg = fg, bg = bg })
    end

    function ui:drawKeyValue(row, label, value, style)
        local width, _, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        local left = cleanText(label)
        local right = cleanText(value)
        local text
        if #left + #right + 1 <= width then
            text = left .. string.rep(" ", width - #left - #right) .. right
        else
            local leftWidth = math.max(1, width - math.min(#right, math.floor(width / 2)) - 1)
            text = padRight(left, leftWidth) .. " " .. padLeft(right, math.max(0, width - leftWidth - 1))
        end
        return drawFullRow(row, text, style)
    end

    function ui:drawMessage(row, message, kind)
        local fg = theme.foreground
        if kind == "success" then fg = theme.successForeground
        elseif kind == "warning" then fg = theme.warningForeground
        elseif kind == "error" then fg = theme.errorForeground
        elseif kind == "muted" then fg = theme.mutedForeground end
        return drawFullRow(row, message, { fg = fg, bg = theme.background })
    end

    function ui:drawSeparator(row, label)
        local width, _, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        local text = cleanText(label)
        if #text == 0 then return drawFullRow(row, string.rep("-", width), {
            fg = theme.mutedForeground, bg = theme.background,
        }) end
        local interior = "-- " .. text .. " "
        if #interior < width then
            interior = interior .. string.rep("-", width - #interior)
        end
        return drawFullRow(row, interior, {
            fg = theme.mutedForeground, bg = theme.background,
        })
    end

    function ui:drawWrapped(row, value, style, maxRows)
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 1, 1)
        local limit = toInteger(maxRows, height - row + 1, 0)
        local available = math.min(limit, height - row + 1)
        if available <= 0 then return row, 0 end

        local text = cleanText(value)
        local lines = {}
        while #text > width do
            local splitAt = text:sub(1, width):match("^.*() ")
            if not splitAt or splitAt <= 1 then splitAt = width + 1 end
            lines[#lines + 1] = text:sub(1, splitAt - 1)
            text = text:sub(splitAt):gsub("^%s+", "")
        end
        lines[#lines + 1] = text

        local drawn = math.min(#lines, available)
        for index = 1, drawn do
            local ok, err = drawFullRow(row + index - 1, lines[index], style)
            if ok ~= true then return false, err or "Could not draw wrapped text" end
        end
        return row + drawn, drawn
    end

    function ui:drawTable(row, columns, rows, tableOptions)
        tableOptions = type(tableOptions) == "table" and tableOptions or {}
        rows = type(rows) == "table" and rows or {}
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 1, 1)
        local maxRows = toInteger(tableOptions.maxRows, height - row + 1, 0)
        maxRows = math.min(maxRows, height - row + 1)
        if maxRows <= 0 then return 0, {} end

        local visible, gap = columnLayout(width, columns, tableOptions.columnGap)
        if #visible == 0 then
            local ok, err = drawFullRow(row, tableOptions.emptyText or "No columns fit this terminal.", {
                fg = theme.warningForeground, bg = theme.background,
            })
            if ok ~= true then return false, err or "Could not draw table fallback row" end
            return 1, {}
        end

        local used = 0
        local function composeCells(source, header)
            local parts = {}
            for _, column in ipairs(visible) do
                local value
                if header then
                    value = column.label
                else
                    value = source and source[column.key]
                    if value == nil and source and column.index then value = source[column.index] end
                end
                local text = cleanText(value)
                local align = column.source.align or "left"
                if align == "right" then
                    text = padLeft(text, column.width)
                elseif align == "center" then
                    if #text < column.width then
                        local left = math.floor((column.width - #text) / 2)
                        text = string.rep(" ", left) .. text
                    end
                    text = padRight(text, column.width)
                else
                    text = padRight(text, column.width)
                end
                parts[#parts + 1] = text
            end
            return table.concat(parts, string.rep(" ", gap))
        end

        if tableOptions.header ~= false and used < maxRows then
            local headerStyle = tableOptions.headerStyle or {
                fg = theme.tableHeaderForeground,
                bg = theme.tableHeaderBackground,
            }
            local ok, err = drawFullRow(row + used, composeCells(nil, true), headerStyle)
            if ok ~= true then return false, err or "Could not draw table header" end
            used = used + 1
        end

        if #rows == 0 and tableOptions.emptyText ~= false and used < maxRows then
            local ok, err = drawFullRow(row + used, tableOptions.emptyText or "No entries.", {
                fg = theme.mutedForeground, bg = theme.background,
            })
            if ok ~= true then return false, err or "Could not draw empty table row" end
            used = used + 1
        else
            local first = toInteger(tableOptions.firstRow, 1, 1)
            for index = first, #rows do
                if used >= maxRows then break end
                local source = rows[index]
                local rowStyle = tableOptions.rowStyle
                if type(rowStyle) == "function" then
                    local ok, result = pcall(rowStyle, source, index)
                    rowStyle = ok and result or nil
                end
                if type(rowStyle) ~= "table" then
                    rowStyle = {
                        fg = source and source.fg or theme.foreground,
                        bg = source and source.bg or theme.background,
                    }
                end
                local ok, err = drawFullRow(row + used, composeCells(source, false), rowStyle)
                if ok ~= true then return false, err or ("Could not draw table row " .. tostring(index)) end
                used = used + 1
            end
        end

        return used, visible
    end

    function ui:drawProgress(row, label, value, maximum, options)
        options = type(options) == "table" and options or {}
        local width, _, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        local maxValue = tonumber(maximum) or 0
        local current = tonumber(value) or 0

        if maxValue ~= maxValue or maxValue == math.huge or maxValue == -math.huge
            or maxValue <= 0 then
            maxValue = 0
        end
        if current ~= current or current == math.huge or current == -math.huge
            or current < 0 then
            current = 0
        end
        if maxValue > 0 then current = math.min(current, maxValue) end

        local prefix = cleanText(label)
        if prefix ~= "" then prefix = prefix .. " " end
        local suffix = maxValue > 0
            and string.format(" %d%%", math.floor(current / maxValue * 100 + 0.5))
            or " n/a"
        local barWidth = math.max(0, width - #prefix - #suffix - 2)
        local filled = maxValue > 0
            and math.floor(barWidth * current / maxValue + 0.5) or 0
        filled = math.max(0, math.min(barWidth, filled))

        local filledChar = type(options.filledChar) == "string"
            and #options.filledChar == 1 and options.filledChar or "#"
        local emptyChar = type(options.emptyChar) == "string"
            and #options.emptyChar == 1 and options.emptyChar or "-"
        if filledChar:match("[%c]") then filledChar = "#" end
        if emptyChar:match("[%c]") then emptyChar = "-" end

        local bg = options.bg or theme.background
        local labelFg = options.labelFg or options.fg or theme.foreground
        local filledFg = options.fillFg or options.fg or theme.accentForeground
        local emptyFg = options.emptyFg or options.fg or theme.mutedForeground
        local percentFg = options.percentFg or options.fg or theme.foreground
        local segments = {
            { text = prefix .. "[", style = { fg = labelFg, bg = bg } },
            { text = string.rep(filledChar, filled), style = { fg = filledFg, bg = bg } },
            { text = string.rep(emptyChar, barWidth - filled), style = { fg = emptyFg, bg = bg } },
            { text = "]" .. suffix, style = { fg = percentFg, bg = bg } },
        }
        return drawSegmentsRow(row, segments, { fg = labelFg, bg = bg })
    end

    function ui:drawList(row, items, options)
        options = type(options) == "table" and options or {}
        items = type(items) == "table" and items or {}
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 1, 1)
        local first = toInteger(options.firstItem, 1, 1)
        if row > height then return 0, first, first - 1 end
        local availableRows = math.max(0, height - row + 1)
        local maxRows = math.min(toInteger(options.maxRows, availableRows, 0), availableRows)
        local selected = toInteger(options.selectedIndex, 0, 0)
        local drawn = 0
        local marker = type(options.marker) == "string" and options.marker or "- "
        local selectedMarker = type(options.selectedMarker) == "string"
            and options.selectedMarker or "> "

        for index = first, #items do
            if drawn >= maxRows then break end
            local item = items[index]
            local label = itemLabel(item)
            local detail = type(item) == "table"
                and cleanText(item.detail or item.value or "") or ""
            local isSelected = selected > 0 and index == selected
            local prefix = isSelected and selectedMarker or marker
            local text
            if detail ~= "" and width > #prefix + #detail + 1 then
                local labelWidth = width - #prefix - #detail - 1
                text = prefix .. padRight(label, labelWidth) .. " " .. detail
            else
                text = prefix .. label
            end

            local style
            if isSelected then
                style = { fg = theme.selectedForeground, bg = theme.selectedBackground }
            elseif type(item) == "table" and item.disabled == true then
                style = { fg = theme.mutedForeground, bg = theme.background }
            elseif type(item) == "table" and (item.fg ~= nil or item.bg ~= nil) then
                style = { fg = item.fg or theme.foreground, bg = item.bg or theme.background }
            else
                style = options.style
            end
            local rowOK, rowErr = drawFullRow(row + drawn, text, style)
            if rowOK == false then
                return false, rowErr or ("Could not draw list row " .. tostring(row + drawn))
            end
            drawn = drawn + 1
        end
        return drawn, first, math.min(#items, first + drawn - 1)
    end

    function ui:drawMenu(row, items, selectedIndex, options)
        options = type(options) == "table" and options or {}
        local menuOptions = {}
        for key, value in pairs(options) do menuOptions[key] = value end
        menuOptions.selectedIndex = toInteger(selectedIndex, 1, 1)
        if menuOptions.marker == nil then menuOptions.marker = "  " end
        if menuOptions.selectedMarker == nil then menuOptions.selectedMarker = "> " end
        return self:drawList(row, items, menuOptions)
    end

    function ui:drawViewport(row, items, offset, options)
        options = type(options) == "table" and options or {}
        items = type(items) == "table" and items or {}

        local screenWidth, screenHeight, sizeErr = getSize()
        if not screenWidth then
            return false, "TTY getSize failed: " .. tostring(sizeErr)
        end

        row = toInteger(row, 1, 1)
        local x = toInteger(options.x, 1, 1)
        if row > screenHeight or x > screenWidth then
            return false, "Viewport origin out of bounds"
        end

        local panelWidth = toInteger(options.width, screenWidth - x + 1, 1)
        panelWidth = math.min(panelWidth, screenWidth - x + 1)
        local availableRows = math.max(0, screenHeight - row + 1)
        local maxRows = math.min(toInteger(options.maxRows, availableRows, 0), availableRows)
        if maxRows <= 0 or panelWidth <= 0 then
            return true, {
                offset = 0, maxOffset = 0, totalRows = #items,
                visibleRows = 0, contentWidth = panelWidth, scrollbar = false,
            }
        end

        local totalRows = #items
        local maxOffset = math.max(0, totalRows - maxRows)
        offset = toInteger(offset, 0, 0)
        offset = math.min(offset, maxOffset)

        local useScrollbar = options.scrollbar ~= false and panelWidth >= 3
        local gutterWidth = useScrollbar and 1 or 0
        local contentWidth = math.max(1, panelWidth - gutterWidth)
        local selectedIndex = toInteger(options.selectedIndex, 0, 0)
        local defaultStyle = options.style

        local function drawPartial(rowIndex, column, cellWidth, value, style)
            local clean = padRight(value, cellWidth)
            local fg, bg = styleColors(theme, style)
            if column == 1 and cellWidth == screenWidth then
                return drawFullRow(rowIndex, clean, { fg = fg, bg = bg })
            end
            if type(ttyApi.setCursor) ~= "function" or type(ttyApi.write) ~= "function" then
                return false, "TTY partial rendering requires setCursor() and write()"
            end
            local cursorOK, cursorErr = safeTtyCall("setCursor", id, column, rowIndex)
            if cursorOK ~= true then return false, cursorErr end
            return safeTtyCall("write", id, clean, fg, bg)
        end

        local thumbHeight = 0
        local thumbStart = 0
        if useScrollbar and maxOffset > 0 then
            thumbHeight = math.max(1, math.floor((maxRows * maxRows) / totalRows))
            thumbHeight = math.min(maxRows, thumbHeight)
            local travel = math.max(0, maxRows - thumbHeight)
            thumbStart = 1 + (travel > 0 and math.floor((offset / maxOffset) * travel + 0.5) or 0)
        end

        for visibleRow = 1, maxRows do
            local itemIndex = offset + visibleRow
            local item = items[itemIndex]
            local text = ""
            local style = defaultStyle
            if type(item) == "table" then
                text = cleanText(item.text or item.label or item.name or item.title or "")
                if itemIndex == selectedIndex or item.selected == true then
                    style = { fg = theme.selectedForeground, bg = theme.selectedBackground }
                elseif item.fg ~= nil or item.bg ~= nil then
                    local fallbackFg = type(defaultStyle) == "table"
                        and defaultStyle.fg or theme.foreground
                    local fallbackBg = type(defaultStyle) == "table"
                        and defaultStyle.bg or theme.background
                    style = { fg = item.fg or fallbackFg, bg = item.bg or fallbackBg }
                end
            elseif item ~= nil then
                text = cleanText(item)
            end

            local barChar = " "
            local barStyle = { fg = theme.mutedForeground, bg = theme.background }
            if useScrollbar and maxOffset > 0 then
                barChar = "|"
                if visibleRow >= thumbStart and visibleRow < thumbStart + thumbHeight then
                    barChar = "#"
                    barStyle = { fg = theme.accentForeground, bg = theme.background }
                end
            end

            local rowNumber = row + visibleRow - 1
            local drawOK, drawErr
            if x == 1 and panelWidth == screenWidth then
                local contentFg, contentBg = styleColors(theme, style)
                local rowText = padRight(text, contentWidth)
                local rowFg = string.rep(contentFg, contentWidth)
                local rowBg = string.rep(contentBg, contentWidth)
                if useScrollbar then
                    local barFg, barBg = styleColors(theme, barStyle)
                    rowText = rowText .. barChar
                    rowFg = rowFg .. barFg
                    rowBg = rowBg .. barBg
                end
                drawOK, drawErr = self:drawStyledRow(rowNumber, rowText, rowFg, rowBg)
            else
                drawOK, drawErr = drawPartial(rowNumber, x, contentWidth, text, style)
                if drawOK == true and useScrollbar then
                    drawOK, drawErr = drawPartial(rowNumber, x + panelWidth - 1, 1, barChar, barStyle)
                end
            end
            if drawOK ~= true then
                return false, drawErr or ("Could not draw viewport row " .. tostring(visibleRow))
            end
        end

        return true, {
            offset = offset,
            maxOffset = maxOffset,
            totalRows = totalRows,
            visibleRows = maxRows,
            contentWidth = contentWidth,
            scrollbar = useScrollbar,
            thumbStart = thumbStart,
            thumbHeight = thumbHeight,
        }
    end

    function ui:drawButtonBar(row, items, options)
        options = type(options) == "table" and options or {}
        items = type(items) == "table" and items or {}
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 1, 1)
        if row > height then return false, "Row out of bounds" end

        local x = toInteger(options.x, 1, 1)
        if x > width then return false, "Button bar origin out of bounds" end
        local available = math.min(toInteger(options.width, width - x + 1, 1), width - x + 1)
        local gap = toInteger(options.gap, 1, 0)
        local padding = toInteger(options.padding, 1, 0)
        local normalized = {}
        local totalLabels = 0
        local buttonCount = 0

        for index, item in ipairs(items) do
            local isTable = type(item) == "table"
            local label = buttonLabel(item)
            local isStatic = isTable and item.static == true
            local minimumLabel = isTable and toInteger(item.minLabelWidth, 1, 1) or 1
            normalized[index] = {
                id = isTable and (item.id or item.key or index) or index,
                label = label,
                static = isStatic,
                disabled = isTable and item.disabled == true or false,
                active = isTable and item.active == true or false,
                style = isTable and item.style or nil,
                minimumLabel = minimumLabel,
            }
            totalLabels = totalLabels + #label
            if not isStatic then buttonCount = buttonCount + 1 end
        end

        local function measure()
            return totalLabels + buttonCount * padding * 2 + math.max(0, #normalized - 1) * gap
        end
        local totalWidth = measure()

        while totalWidth > available and gap > 0 do
            gap = gap - 1
            totalWidth = measure()
        end
        while totalWidth > available and padding > 0 do
            padding = padding - 1
            totalWidth = measure()
        end
        while totalWidth > available do
            local candidate, candidateLength
            for index, item in ipairs(normalized) do
                if #item.label > item.minimumLabel
                    and (not candidateLength or #item.label > candidateLength) then
                    candidate, candidateLength = index, #item.label
                end
            end
            if not candidate then
                return false, "Button bar items do not fit the available width"
            end
            normalized[candidate].label = normalized[candidate].label:sub(1, candidateLength - 1)
            totalLabels = totalLabels - 1
            totalWidth = measure()
        end

        local align = options.align or "left"
        local startX = x
        if align == "center" then
            startX = x + math.floor((available - totalWidth) / 2)
        elseif align == "right" then
            startX = x + available - totalWidth
        end

        local segments, bounds = {}, {}
        local column = startX
        for index, item in ipairs(normalized) do
            if index > 1 and gap > 0 then
                segments[#segments + 1] = {
                    text = string.rep(" ", gap),
                    style = { fg = theme.mutedForeground, bg = theme.background },
                }
                column = column + gap
            end

            local itemPadding = item.static and 0 or padding
            local display = item.static and item.label
                or (string.rep(" ", itemPadding) .. item.label .. string.rep(" ", itemPadding))
            local itemWidth = #display
            local style
            if item.static then
                style = item.style or { fg = theme.accentForeground, bg = theme.background }
            elseif item.disabled then
                style = { fg = theme.mutedForeground, bg = theme.background }
            elseif item.active then
                style = { fg = theme.selectedForeground, bg = theme.selectedBackground }
            else
                style = item.style or { fg = theme.buttonForeground, bg = theme.buttonBackground }
            end
            segments[#segments + 1] = { text = display, style = style }

            if not item.static then
                bounds[#bounds + 1] = {
                    id = item.id,
                    x1 = column,
                    x2 = column + itemWidth - 1,
                    y = row,
                    disabled = item.disabled,
                }
            end
            column = column + itemWidth
        end

        local drawOK, drawErr = drawSegmentsRow(row, segments, {
            fg = theme.foreground, bg = theme.background,
        })
        if drawOK ~= true then return false, drawErr or "Could not draw button bar" end
        return true, { row = row, x = startX, width = totalWidth, buttons = bounds }
    end

    function ui:layoutCommandBar(items, options)
        if options ~= nil and type(options) ~= "table" then
            return false, "Command bar options must be a table"
        end
        options = options or {}
        if type(items) ~= "table" then
            return false, "Command bar items must be an array"
        end
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        if options.width ~= nil then
            local requested = tonumber(options.width)
            if not requested or requested ~= requested or requested % 1 ~= 0
                or requested < 1 or requested > width then
                return false, "Command bar width is outside the terminal bounds"
            end
            width = requested
        end
        local row = toInteger(options.row, height, 1)
        if row > height then return false, "Row out of bounds" end

        local itemCount, maximum = 0, 0
        for key in pairs(items) do
            if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
                return false, "Command bar items must be a contiguous array"
            end
            itemCount = itemCount + 1
            if key > maximum then maximum = key end
        end
        if itemCount ~= maximum then
            return false, "Command bar items must be a contiguous array"
        end

        local normalized, normalizedIds = {}, {}
        for index = 1, itemCount do
            local source = items[index]
            if type(source) ~= "table" then
                return false, "Command bar item " .. tostring(index) .. " must be a table"
            end
            if source.label ~= nil and type(source.label) ~= "string" then
                return false, "Command bar label must be a string"
            end
            if source.title ~= nil and type(source.title) ~= "string" then
                return false, "Command bar title must be a string"
            end
            if source.shortcut ~= nil and type(source.shortcut) ~= "string" then
                return false, "Command bar shortcut must be a string"
            end
            if source.hint ~= nil and type(source.hint) ~= "string" then
                return false, "Command bar hint must be a string"
            end
            if source.compactLabel ~= nil and type(source.compactLabel) ~= "string" then
                return false, "Command bar compactLabel must be a string"
            end
            if source.shortLabel ~= nil and type(source.shortLabel) ~= "string" then
                return false, "Command bar shortLabel must be a string"
            end
            for _, booleanField in ipairs({ "static", "clickable", "disabled" }) do
                if source[booleanField] ~= nil and type(source[booleanField]) ~= "boolean" then
                    return false, "Command bar " .. booleanField .. " must be a boolean"
                end
            end
            local label = cleanText(source.label or source.title or "")
            local shortcut = cleanText(source.shortcut or source.hint or "")
            local compactLabel = cleanText(source.compactLabel or source.shortLabel or "")
            local function printableAscii(value)
                for position = 1, #value do
                    local byte = value:byte(position)
                    if byte < 32 or byte > 126 then return false end
                end
                return true
            end
            if not printableAscii(label) or not printableAscii(shortcut)
                or not printableAscii(compactLabel) then
                return false, "Command bar text must use printable single-column ASCII"
            end
            if label == "" and shortcut == "" then
                return false, "Command bar item " .. tostring(index) .. " needs a label or shortcut"
            end
            if source.action ~= nil and (type(source.action) ~= "string" or source.action == "") then
                return false, "Command bar action must be a non-empty semantic action id"
            end
            if source.id ~= nil and (type(source.id) ~= "string" or source.id == "") then
                return false, "Command bar id must be a non-empty string"
            end
            local itemId = source.id or tostring(index)
            if normalizedIds[itemId] then
                return false, "Duplicate command bar id: " .. itemId
            end
            normalizedIds[itemId] = true
            if source.static == true and source.clickable == true then
                return false, "A static command bar item cannot be clickable"
            end
            local priority = 50
            if source.priority ~= nil then
                priority = tonumber(source.priority)
                if not priority or priority ~= priority
                    or priority == math.huge or priority == -math.huge then
                    return false, "Command bar priority must be a finite number"
                end
            end
            normalized[index] = {
                id = itemId,
                action = source.action,
                label = label,
                shortcut = shortcut,
                compactLabel = compactLabel ~= "" and compactLabel or label,
                priority = priority,
                static = source.static == true,
                clickable = source.clickable == true,
                disabled = source.disabled == true,
            }
        end

        local preferredGap = toInteger(options.gap, 2, 0)
        preferredGap = math.min(preferredGap, 8)
        local align = options.align or "left"
        if align ~= "left" and align ~= "center" and align ~= "right" then
            return false, "Command bar align must be left, center or right"
        end

        local function fullText(item)
            local keycap = item.shortcut ~= "" and ("[" .. item.shortcut .. "]") or ""
            if keycap ~= "" and item.label ~= "" then return keycap .. " " .. item.label end
            return keycap ~= "" and keycap or item.label
        end
        local function compactText(item)
            local keycap = item.shortcut ~= "" and ("[" .. item.shortcut .. "]") or ""
            if keycap ~= "" and item.compactLabel ~= "" then
                return keycap .. " " .. item.compactLabel
            end
            return keycap ~= "" and keycap or item.compactLabel
        end
        local function keyOnlyText(item)
            if item.shortcut ~= "" then return "[" .. item.shortcut .. "]" end
            return item.compactLabel
        end
        local function measure(entries, gap)
            local total = math.max(0, #entries - 1) * gap
            for _, entry in ipairs(entries) do total = total + #entry.text end
            return total
        end

        local visible, gap, mode = {}, preferredGap, "full"
        local function tryAll(textFactory, candidateMode)
            local entries = {}
            for index, item in ipairs(normalized) do
                entries[index] = { item = item, index = index, text = textFactory(item) }
            end
            for candidateGap = preferredGap, 0, -1 do
                if measure(entries, candidateGap) <= width then
                    return entries, candidateGap, candidateMode
                end
            end
            return nil
        end

        if itemCount > 0 then
            visible, gap, mode = tryAll(fullText, "full")
            if not visible then visible, gap, mode = tryAll(compactText, "compact") end
            if not visible then visible, gap, mode = tryAll(keyOnlyText, "keys") end
        end

        local hidden = {}
        if not visible then
            mode = "priority"
            local ordered = {}
            for index, item in ipairs(normalized) do
                ordered[index] = { item = item, index = index }
            end
            table.sort(ordered, function(a, b)
                if a.item.priority ~= b.item.priority then
                    return a.item.priority > b.item.priority
                end
                return a.index < b.index
            end)

            local selected, selectedByIndex = {}, {}
            local selectedWidth = 0
            gap = math.min(preferredGap, 1)
            for orderIndex, candidate in ipairs(ordered) do
                local item = candidate.item
                local optionsToTry = { compactText(item) }
                local keyOnly = item.shortcut ~= "" and ("[" .. item.shortcut .. "]") or ""
                if keyOnly ~= "" and keyOnly ~= optionsToTry[1] then
                    optionsToTry[#optionsToTry + 1] = keyOnly
                elseif keyOnly == "" then
                    local short = item.compactLabel
                    if #short > 5 then short = short:sub(1, 4) .. "." end
                    if short ~= optionsToTry[1] then optionsToTry[#optionsToTry + 1] = short end
                end

                local remainingIfAdded = itemCount - (#selected + 1)
                local overflowText = remainingIfAdded > 0 and ("+" .. tostring(remainingIfAdded)) or ""
                local acceptedText = nil
                for optionIndex = 1, #optionsToTry do
                    local candidateText = optionsToTry[optionIndex]
                    local separatorWidth = #selected > 0 and gap or 0
                    local overflowWidth = overflowText ~= "" and (gap + #overflowText) or 0
                    if selectedWidth + separatorWidth + #candidateText + overflowWidth <= width then
                        acceptedText = candidateText
                        break
                    end
                end
                if acceptedText then
                    selected[#selected + 1] = {
                        item = item, index = candidate.index, text = acceptedText,
                    }
                    selectedByIndex[candidate.index] = true
                    selectedWidth = selectedWidth + (#selected > 1 and gap or 0) + #acceptedText
                end
            end
            table.sort(selected, function(a, b) return a.index < b.index end)
            visible = selected
            for index = 1, itemCount do
                if not selectedByIndex[index] then
                    hidden[#hidden + 1] = normalized[index].id
                end
            end

            if #visible == 0 and #hidden > 0 then
                gap = 0
            end
        end

        local hiddenCount = #hidden
        local overflowText = ""
        if hiddenCount > 0 then
            overflowText = width >= 2 and ("+" .. tostring(hiddenCount)) or "+"
            if #overflowText > width then overflowText = "+" end
            local visibleWidth = measure(visible, gap)
            local needed = ( #visible > 0 and gap or 0 ) + #overflowText
            if visibleWidth + needed > width then
                while #visible > 0 and visibleWidth + needed > width do
                    local removed = table.remove(visible)
                    if removed and removed.index and removed.index > 0 then
                        hidden[#hidden + 1] = normalized[removed.index].id
                        hiddenCount = #hidden
                    end
                    overflowText = width >= 2 and ("+" .. tostring(hiddenCount)) or "+"
                    if #overflowText > width then overflowText = "+" end
                    visibleWidth = measure(visible, gap)
                    needed = (#visible > 0 and gap or 0) + #overflowText
                end
            end
        end

        local commandEntries = {}
        for _, entry in ipairs(visible) do commandEntries[#commandEntries + 1] = entry end
        if overflowText ~= "" then
            commandEntries[#commandEntries + 1] = { overflow = true, text = overflowText }
        end
        local totalWidth = measure(commandEntries, gap)
        if totalWidth > width then
            return false, "Internal command bar layout exceeded available width"
        end
        local startColumn = 1
        if align == "center" then startColumn = math.floor((width - totalWidth) / 2) + 1
        elseif align == "right" then startColumn = width - totalWidth + 1 end

        local textChars, foregroundChars, backgroundChars = {}, {}, {}
        for column = 1, width do
            textChars[column] = " "
            foregroundChars[column] = COMMAND_BAR_FOREGROUND
            backgroundChars[column] = COMMAND_BAR_BACKGROUND
        end
        local buttons, visibleIds = {}, {}
        local column = startColumn
        local function put(value)
            for offset = 1, #value do
                if column > width then break end
                textChars[column] = value:sub(offset, offset)
                foregroundChars[column] = COMMAND_BAR_FOREGROUND
                backgroundChars[column] = COMMAND_BAR_BACKGROUND
                column = column + 1
            end
        end

        for entryIndex, entry in ipairs(commandEntries) do
            if entryIndex > 1 and gap > 0 then
                put(string.rep(" ", gap))
            end
            if entry.overflow then
                put(entry.text)
            else
                local item = entry.item
                local start = column
                local shownText = entry.text
                put(shownText)
                local finish = column - 1
                visibleIds[#visibleIds + 1] = item.id
                if item.clickable and not item.disabled then
                    buttons[#buttons + 1] = {
                        id = item.id, action = item.action,
                        x1 = start, x2 = finish, y = row,
                        disabled = item.disabled,
                    }
                end
            end
        end

        return true, {
            row = row,
            x = startColumn,
            width = totalWidth,
            text = table.concat(textChars),
            foreground = table.concat(foregroundChars),
            background = table.concat(backgroundChars),
            buttons = buttons,
            visible = visibleIds,
            hidden = hidden,
            overflowCount = hiddenCount,
            mode = mode,
        }
    end

    function ui:drawCommandBar(row, items, options)
        if options ~= nil and type(options) ~= "table" then
            return false, "Command bar options must be a table"
        end
        options = options or {}
        local layoutOptions = {}
        for key, value in pairs(options) do layoutOptions[key] = value end
        layoutOptions.row = row
        local layoutOK, layout = self:layoutCommandBar(items, layoutOptions)
        if layoutOK ~= true then return false, layout end
        local drawOK, drawErr = self:drawStyledRow(layout.row,
            layout.text, layout.foreground, layout.background)
        if drawOK ~= true then return false, drawErr or "Could not draw command bar" end
        return true, layout
    end

    function ui:drawTabs(row, tabs, active, options)
        options = type(options) == "table" and options or {}
        tabs = type(tabs) == "table" and tabs or {}
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 1, 1)
        if row > height then return false, "Row out of bounds" end
        local first = toInteger(options.firstTab, 1, 1)
        local gap = type(options.separator) == "string" and options.separator or " "
        local segments = {}
        local activeFound = false
        local remaining = width
        for index = first, #tabs do
            if remaining <= 0 then break end
            local tab = tabs[index]
            local label = itemLabel(tab)
            local tabId = type(tab) == "table" and (tab.id or tab.key) or nil
            local isActive = active == index or (tabId ~= nil and active == tabId)
                or (type(active) == "string" and active == label)
            local disabled = type(tab) == "table" and tab.disabled == true
            local text = " " .. label .. " "
            if isActive then
                text = "[" .. label .. "]"
            end
            if #segments > 0 then
                local visibleGap = gap:sub(1, remaining)
                segments[#segments + 1] = {
                    text = visibleGap,
                    style = { fg = theme.mutedForeground, bg = theme.background },
                }
                remaining = remaining - #visibleGap
            end
            local style
            if isActive then
                style = { fg = theme.selectedForeground, bg = theme.selectedBackground }
            elseif disabled then
                style = { fg = theme.mutedForeground, bg = theme.background }
            else
                style = { fg = theme.accentForeground, bg = theme.background }
            end
            local visibleText = text:sub(1, math.max(0, remaining))
            if isActive and #visibleText > 0 then activeFound = true end
            if #visibleText > 0 then
                segments[#segments + 1] = { text = visibleText, style = style }
                remaining = remaining - #visibleText
            end
        end
        local ok, err = drawSegmentsRow(row, segments, {
            fg = theme.foreground, bg = theme.background,
        })
        if ok == false then return false, err end
        return true, { firstTab = first, activeVisible = activeFound }
    end

    function ui:drawInput(row, label, value, options)
        options = type(options) == "table" and options or {}
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        row = toInteger(row, 1, 1)
        if row > height then return false, "Row out of bounds" end

        local prefix = cleanText(label)
        if prefix ~= "" then prefix = prefix .. ": " end
        if #prefix > width - 3 then prefix = prefix:sub(1, math.max(0, width - 3)) end
        local rawValue = cleanText(value)
        local display = rawValue
        local placeholder = rawValue == "" and type(options.placeholder) == "string"
        if placeholder then
            display = cleanText(options.placeholder)
        elseif options.secret == true then
            local mask = type(options.mask) == "string" and options.mask:sub(1, 1) or "*"
            if mask == "" then mask = "*" end
            display = string.rep(mask, #display)
        end

        local fieldWidth = toInteger(options.width, width - #prefix - 2, 1)
        fieldWidth = math.max(1, math.min(fieldWidth, width - #prefix - 2))
        local cursorDefault = placeholder and 1 or (#display + 1)
        local cursorLimit = #display + 1
        local cursor = toInteger(options.cursor, cursorDefault, 1)
        cursor = math.min(cursor, cursorLimit)
        local first = math.max(1, cursor - fieldWidth + 1)
        local visible = display:sub(first, first + fieldWidth - 1)
        if #visible < fieldWidth then visible = visible .. string.rep(" ", fieldWidth - #visible) end
        local cursorColumn = math.max(1, math.min(fieldWidth, cursor - first + 1))
        local segments = {
            { text = prefix, style = { fg = theme.mutedForeground, bg = theme.background } },
            { text = "[", style = { fg = theme.borderForeground, bg = theme.background } },
        }
        if options.showCursor ~= false then
            local before = visible:sub(1, cursorColumn - 1)
            local cursorCell = visible:sub(cursorColumn, cursorColumn)
            local after = visible:sub(cursorColumn + 1)
            if cursorCell == "" then cursorCell = " " end
            segments[#segments + 1] = {
                text = before,
                style = { fg = placeholder and theme.mutedForeground or theme.inputForeground,
                    bg = theme.inputBackground },
            }
            segments[#segments + 1] = {
                text = cursorCell,
                style = { fg = theme.selectedForeground, bg = theme.selectedBackground },
            }
            segments[#segments + 1] = {
                text = after,
                style = { fg = placeholder and theme.mutedForeground or theme.inputForeground,
                    bg = theme.inputBackground },
            }
        else
            segments[#segments + 1] = {
                text = visible,
                style = { fg = placeholder and theme.mutedForeground or theme.inputForeground,
                    bg = theme.inputBackground },
            }
        end
        segments[#segments + 1] = { text = "]", style = { fg = theme.borderForeground, bg = theme.background } }
        local ok, err = drawSegmentsRow(row, segments, {
            fg = theme.foreground, bg = theme.background,
        })
        if ok == false then return false, err end
        local visibleFieldWidth = math.min(fieldWidth, math.max(1, width - #prefix - 2))
        return true, {
            cursorX = math.max(1, math.min(width, #prefix + 1 + cursorColumn)),
            fieldWidth = visibleFieldWidth,
            row = row,
            fieldStart = #prefix + 2,
            fieldEnd = math.min(width, #prefix + 1 + visibleFieldWidth),
        }
    end

    local function wrapLines(value, lineWidth)
        local result = {}
        lineWidth = math.max(1, lineWidth)
        local source = cleanText(value)
        if source == "" then return { "" } end
        while #source > lineWidth do
            local splitAt = source:sub(1, lineWidth):match("^.*() ")
            if not splitAt or splitAt <= 1 then splitAt = lineWidth + 1 end
            result[#result + 1] = source:sub(1, splitAt - 1)
            source = source:sub(splitAt):gsub("^%s+", "")
        end
        result[#result + 1] = source
        return result
    end

    function ui:drawDialog(options)
        options = type(options) == "table" and options or {}
        local width, height, sizeErr = getSize()
        if not width then return false, "TTY getSize failed: " .. tostring(sizeErr) end
        if width < 1 or height < 1 then return false, "Invalid terminal dimensions" end

        local title = cleanText(options.title or "Message")
        local sourceMessages = {}
        if type(options.message) == "table" then
            for _, line in ipairs(options.message) do
                sourceMessages[#sourceMessages + 1] = cleanText(line)
            end
        else
            sourceMessages[1] = cleanText(options.message or "")
        end
        if #sourceMessages == 0 then sourceMessages[1] = "" end

        local buttons = type(options.buttons) == "table" and options.buttons or {}
        local selectedButton = #buttons > 0
            and toInteger(options.selectedButton, 1, 1) or 0
        if #buttons > 0 then selectedButton = math.min(selectedButton, #buttons) end

        local function buttonText(button, selected)
            local label = buttonLabel(button)
            local shortcut = type(button) == "table"
                and cleanText(button.shortcut or button.hint or "") or ""
            if shortcut ~= "" then
                return selected and ("[" .. shortcut .. "] " .. label)
                    or (" " .. shortcut .. "  " .. label)
            end
            return selected and ("[" .. label .. "]") or (" " .. label .. " ")
        end

        local maxWidth = toInteger(options.maxWidth, width, 1)
        maxWidth = math.min(width, maxWidth)
        local longestMessage = 0
        for _, line in ipairs(sourceMessages) do
            longestMessage = math.max(longestMessage, #line)
        end
        local longestButton = 0
        local buttonStripWidth = 0
        for index, button in ipairs(buttons) do
            local buttonWidth = #buttonText(button, false)
            longestButton = math.max(longestButton, buttonWidth)
            if index > 1 then buttonStripWidth = buttonStripWidth + 2 end
            buttonStripWidth = buttonStripWidth + buttonWidth
        end
        local desiredWidth = math.max(12, #title + 4, longestMessage + 4,
            longestButton + 4, buttonStripWidth + 4)
        local panelWidth
        if options.width ~= nil then
            panelWidth = math.min(width, toInteger(options.width, desiredWidth, 1))
        else
            panelWidth = math.min(maxWidth, desiredWidth)
        end
        panelWidth = math.max(1, panelWidth)

        local x = math.max(1, math.floor((width - panelWidth) / 2) + 1)
        local innerWidth = math.max(0, panelWidth - 4)
        local wrappedMessages = {}
        for _, line in ipairs(sourceMessages) do
            local wrapped = wrapLines(line, math.max(1, innerWidth))
            for _, part in ipairs(wrapped) do wrappedMessages[#wrappedMessages + 1] = part end
        end
        if #wrappedMessages == 0 then wrappedMessages[1] = "" end

        local buttonRows = {}
        if #buttons > 0 and innerWidth > 0 then
            local current, currentWidth = {}, 0
            for index, button in ipairs(buttons) do
                local label = buttonText(button, false)
                if #label > innerWidth then label = label:sub(1, innerWidth) end
                local chipWidth = #label
                local gap = #current > 0 and 2 or 0
                if #current > 0 and currentWidth + gap + chipWidth > innerWidth then
                    buttonRows[#buttonRows + 1] = current
                    current, currentWidth = {}, 0
                    gap = 0
                end
                current[#current + 1] = {
                    index = index,
                    id = type(button) == "table" and button.id or nil,
                    label = label,
                    width = chipWidth,
                    disabled = type(button) == "table" and button.disabled == true,
                }
                currentWidth = currentWidth + gap + chipWidth
            end
            if #current > 0 then buttonRows[#buttonRows + 1] = current end
        end

        local maxPanelHeight = math.min(height, toInteger(options.height, height, 1))
        local showButtons = #buttonRows > 0 and maxPanelHeight >= 5
        local buttonSeparatorRows = 0
        local compactActions = false

        if showButtons and 4 + #buttonRows > maxPanelHeight then
            local compactRow = {}
            for index, button in ipairs(buttons) do
                local shortcut = type(button) == "table"
                    and cleanText(button.shortcut or button.hint or "") or ""
                local label = shortcut ~= "" and shortcut:sub(1, 1)
                    or buttonLabel(button):sub(1, 1)
                compactRow[#compactRow + 1] = {
                    index = index,
                    id = type(button) == "table" and button.id or nil,
                    label = label,
                    width = #label,
                    disabled = type(button) == "table" and button.disabled == true,
                }
            end
            local compactWidth = math.max(0, #compactRow - 1)
            for _, packed in ipairs(compactRow) do compactWidth = compactWidth + packed.width end
            if compactWidth <= innerWidth then
                buttonRows = { compactRow }
                compactActions = true
            end
        end

        local actionRows = showButtons and #buttonRows or 0
        local baseChromeRows = 4 + actionRows
        local messageSlots = math.max(0, maxPanelHeight - baseChromeRows)
        local visibleMessages = math.min(#wrappedMessages, messageSlots)
        if showButtons and visibleMessages > 0
            and maxPanelHeight > baseChromeRows + visibleMessages then
            buttonSeparatorRows = 1
        end
        while #wrappedMessages > visibleMessages do table.remove(wrappedMessages) end
        if visibleMessages == 0 then wrappedMessages = {} end
        local chromeRows = baseChromeRows + buttonSeparatorRows
        local panelHeight = chromeRows + visibleMessages
        if not showButtons then
            buttonRows = {}
            if maxPanelHeight < 4 then
                panelHeight = maxPanelHeight
                wrappedMessages = {}
            end
        end
        panelHeight = math.max(1, math.min(maxPanelHeight, panelHeight))
        local y = math.max(1, math.floor((height - panelHeight) / 2) + 1)

        local bodyStyle = { fg = theme.dialogForeground, bg = theme.dialogBackground }
        local titleStyle = { fg = theme.dialogTitleForeground, bg = theme.dialogTitleBackground }
        local borderStyle = { fg = theme.borderForeground, bg = theme.dialogBackground }
        local outerStyle = { fg = theme.foreground, bg = theme.background }

        local function drawPanelSegments(row, segments)
            local full = {}
            if x > 1 then
                full[#full + 1] = { text = string.rep(" ", x - 1), style = outerStyle }
            end
            for _, segment in ipairs(segments) do
                if type(segment) == "table" and #cleanText(segment.text) > 0 then
                    full[#full + 1] = segment
                end
            end
            return drawSegmentsRow(row, full, outerStyle)
        end

        local border = panelWidth >= 2
            and ("+" .. string.rep("-", panelWidth - 2) .. "+") or "+"
        local row = y
        local panelOK, panelErr = drawPanelSegments(row, { { text = border, style = borderStyle } })
        if panelOK ~= true then return false, panelErr or "Could not draw dialog border" end
        row = row + 1

        if panelHeight >= 3 and row < y + panelHeight then
            local titleText = title:sub(1, math.max(0, panelWidth - 4))
            panelOK, panelErr = drawPanelSegments(row, {
                { text = "| ", style = borderStyle },
                { text = titleText, style = titleStyle },
                { text = string.rep(" ", math.max(0, innerWidth - #titleText)), style = titleStyle },
                { text = " |", style = borderStyle },
            })
            if panelOK ~= true then return false, panelErr or "Could not draw dialog title" end
            row = row + 1
        end

        if panelHeight >= 4 and row < y + panelHeight then
            local divider = "|" .. string.rep("-", math.max(0, panelWidth - 2)) .. "|"
            panelOK, panelErr = drawPanelSegments(row, { { text = divider, style = borderStyle } })
            if panelOK ~= true then return false, panelErr or "Could not draw dialog divider" end
            row = row + 1
        end

        for index = 1, #wrappedMessages do
            if row >= y + panelHeight then break end
            local text = wrappedMessages[index]:sub(1, innerWidth)
            panelOK, panelErr = drawPanelSegments(row, {
                { text = "| ", style = borderStyle },
                { text = text, style = bodyStyle },
                { text = string.rep(" ", math.max(0, innerWidth - #text)), style = bodyStyle },
                { text = " |", style = borderStyle },
            })
            if panelOK ~= true then return false, panelErr or "Could not draw dialog message" end
            row = row + 1
        end

        local buttonRow
        local buttonBounds = {}
        if showButtons and row < y + panelHeight - 1 then
            if buttonSeparatorRows > 0 then
                local divider = "|" .. string.rep("-", math.max(0, panelWidth - 2)) .. "|"
                panelOK, panelErr = drawPanelSegments(row, { { text = divider, style = borderStyle } })
                if panelOK ~= true then return false, panelErr or "Could not draw dialog action divider" end
                row = row + 1
            end
            buttonRow = row

            for rowIndex, packedButtons in ipairs(buttonRows) do
                if row >= y + panelHeight - 1 then break end
                local packedWidth = 0
                local actionGap = compactActions and 1 or 2
                for index, packed in ipairs(packedButtons) do
                    if index > 1 then packedWidth = packedWidth + actionGap end
                    packedWidth = packedWidth + packed.width
                end
                local leading = math.max(0, math.floor((innerWidth - packedWidth) / 2))
                local segments = {
                    { text = "| ", style = borderStyle },
                    { text = string.rep(" ", leading), style = bodyStyle },
                }
                local column = x + 2 + leading
                for index, packed in ipairs(packedButtons) do
                    if index > 1 then
                        local separator = compactActions and "/" or "  "
                        segments[#segments + 1] = {
                            text = separator,
                            style = compactActions and borderStyle or bodyStyle,
                        }
                        column = column + #separator
                    end
                    local isSelected = packed.index == selectedButton
                    local style
                    if packed.disabled then
                        style = { fg = theme.mutedForeground, bg = theme.dialogBackground }
                    elseif isSelected then
                        style = { fg = theme.selectedForeground, bg = theme.selectedBackground }
                    else
                        style = { fg = theme.buttonForeground, bg = theme.buttonBackground }
                    end
                    segments[#segments + 1] = { text = packed.label, style = style }
                    buttonBounds[#buttonBounds + 1] = {
                        id = packed.id,
                        index = packed.index,
                        x1 = column,
                        x2 = column + packed.width - 1,
                        y = row,
                        disabled = packed.disabled,
                    }
                    column = column + packed.width
                end
                local trailing = math.max(0, innerWidth - leading - packedWidth)
                segments[#segments + 1] = { text = string.rep(" ", trailing), style = bodyStyle }
                segments[#segments + 1] = { text = " |", style = borderStyle }
                panelOK, panelErr = drawPanelSegments(row, segments)
                if panelOK ~= true then return false, panelErr or "Could not draw dialog actions" end
                row = row + 1
            end
        end

        if panelHeight >= 2 then
            panelOK, panelErr = drawPanelSegments(y + panelHeight - 1,
                { { text = border, style = borderStyle } })
            if panelOK ~= true then return false, panelErr or "Could not draw dialog footer border" end
        end
        return true, {
            x = x, y = y, width = panelWidth, height = panelHeight,
            firstRow = y, lastRow = y + panelHeight - 1,
            messageRows = #wrappedMessages, selectedButton = selectedButton,
            buttonRow = buttonRow, buttons = buttonBounds,
            buttonRows = #buttonRows, compactActions = compactActions,
        }
    end

    function ui:drawNotification(row, message, kind, options)
        options = type(options) == "table" and options or {}
        kind = type(kind) == "string" and kind:lower() or "info"
        local prefix = "[INFO] "
        local fg, bg = theme.notificationInfoForeground, theme.notificationInfoBackground
        if kind == "success" then
            prefix, fg, bg = "[ OK ] ", theme.notificationSuccessForeground, theme.notificationSuccessBackground
        elseif kind == "warning" then
            prefix, fg, bg = "[WARN] ", theme.notificationWarningForeground, theme.notificationWarningBackground
        elseif kind == "error" then
            prefix, fg, bg = "[FAIL] ", theme.notificationErrorForeground, theme.notificationErrorBackground
        end
        if options.prefix == false then prefix = "" end
        if options.fg ~= nil then fg = options.fg end
        if options.bg ~= nil then bg = options.bg end
        return drawFullRow(row, prefix .. cleanText(message), { fg = fg, bg = bg })
    end

    return ui
end

return M
