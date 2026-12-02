-- /lib/sysmon_layout.lua | Pure responsive layout helpers for sysmon.

local M = {}

local COMPACT_WIDTH = 72

local FOREGROUND_ROLES = {
    ["0"] = "foreground",
    ["4"] = "sectionForeground",
    ["6"] = "warningForeground",
    ["8"] = "mutedForeground",
    ["a"] = "successForeground",
    ["e"] = "errorForeground",
}

function M.resolveForeground(token, theme)
    token = type(token) == "string" and token:lower() or "0"
    local role = FOREGROUND_ROLES[token]
    local themed = role and type(theme) == "table" and theme[role] or nil
    if type(themed) == "string" and #themed == 1
        and themed:match("^[0-9a-f]$") then
        return themed
    end
    if token:match("^[0-9a-f]$") then return token end
    return "0"
end

function M.isCompact(width)
    width = math.floor(tonumber(width) or 0)
    return width < COMPACT_WIDTH
end

local function hintLabels(hints, actionId, valueFilter)
    local labels, seen = {}, {}
    for _, hint in ipairs(type(hints) == "table" and hints or {}) do
        if hint.action == actionId and (not valueFilter or valueFilter(hint.value))
            and type(hint.label) == "string" and hint.label ~= "" then
            local normalized = hint.label:lower()
            if not seen[normalized] then
                seen[normalized] = true
                labels[#labels + 1] = hint.label
            end
        end
    end
    return labels
end

local function oneOrFallback(labels, fallback)
    return labels[1] or fallback
end

function M.footerCommands(hints)
    local pageKeys = hintLabels(hints, "page.select", function(value)
        return type(value) == "number" and value >= 1 and value <= 10
    end)
    local eventKeys = hintLabels(hints, "page.select", function(value) return value == 11 end)
    local previousKeys = hintLabels(hints, "page.previous")
    local nextKeys = hintLabels(hints, "page.next")
    local upKeys = hintLabels(hints, "nav.up")
    local downKeys = hintLabels(hints, "nav.down")
    local refreshKeys = hintLabels(hints, "view.refresh")
    local quitKeys = hintLabels(hints, "app.quit")

    local pageLabel = #pageKeys >= 10 and "1-9,0" or table.concat(pageKeys, ",")
    local pageNavigation = oneOrFallback(previousKeys, "Left") .. "/"
        .. oneOrFallback(nextKeys, "Right")
    local scrolling = oneOrFallback(upKeys, "Up") .. "/" .. oneOrFallback(downKeys, "Down")

    return {
        { id = "quit", action = "app.quit", label = "Exit",
            shortcut = table.concat(quitKeys, "/"), compactLabel = "Quit", priority = 100 },
        { id = "pages", action = "page.select", label = "Pages",
            shortcut = pageLabel ~= "" and pageLabel or "1-9,0", compactLabel = "Pages", priority = 90 },
        { id = "page-navigation", label = "Page",
            shortcut = pageNavigation, compactLabel = "Page", static = true, priority = 80 },
        { id = "scroll", label = "Scroll",
            shortcut = scrolling, compactLabel = "Scroll", static = true, priority = 70 },
        { id = "events", action = "page.select", label = "Events",
            shortcut = oneOrFallback(eventKeys, "h"), compactLabel = "Events", static = true, priority = 60 },
        { id = "refresh", action = "view.refresh", label = "Refresh",
            shortcut = oneOrFallback(refreshKeys, "r"), compactLabel = "Refresh", static = true, priority = 50 },
    }
end

local function clean(value)
    return tostring(value or ""):gsub("[%c]", " ")
end

function M.wrapText(value, width)
    width = math.max(1, math.floor(tonumber(width) or 1))
    local text = clean(value)
    if #text <= width then return { text } end

    local indent = text:match("^(%s*)") or ""
    local body = text:sub(#indent + 1)
    if #indent >= width then
        indent = ""
        body = body:gsub("^%s+", "")
    end
    local continuation = #indent > 0 and indent or "  "
    if #continuation >= width then continuation = "" end
    local out, line = {}, indent

    local function push()
        out[#out + 1] = line
        line = continuation
    end

    for word in body:gmatch("%S+") do
        local separator = (#line > 0 and line ~= indent) and 1 or 0
        if #line + separator + #word <= width then
            if separator == 1 then line = line .. " " end
            line = line .. word
        else
            if #line > #continuation or line ~= continuation then push() end
            while #word > width - #line do
                local room = width - #line
                if room <= 0 then
                    push()
                    room = width - #line
                end
                out[#out + 1] = line .. word:sub(1, room)
                word = word:sub(room + 1)
                line = continuation
            end
            if #word > 0 then
                if #line > 0 and line ~= continuation then line = line .. " " end
                line = line .. word
            end
        end
    end

    if #line > 0 or #out == 0 then out[#out + 1] = line end
    return out
end

function M.wrapRows(rows, width)
    local out = {}
    for _, row in ipairs(rows or {}) do
        local text = clean(type(row) == "table" and row.text or row)
        local fg = type(row) == "table" and row.fg or "0"
        local wrapped = M.wrapText(text, width)
        for _, line in ipairs(wrapped) do
            out[#out + 1] = { text = line, fg = fg }
        end
    end
    return out
end

function M.fit(value, width)
    width = math.max(1, math.floor(tonumber(width) or 1))
    local text = clean(value)
    if #text <= width then return text end
    if width == 1 then return text:sub(1, 1) end
    return text:sub(1, width - 1) .. "~"
end

return M
