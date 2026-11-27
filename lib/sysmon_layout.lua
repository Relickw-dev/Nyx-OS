-- /lib/sysmon_layout.lua | Pure responsive layout helpers for sysmon.
-- No NyxOS, terminal, filesystem, or hardware access is performed here.
local M = {}

local COMPACT_WIDTH = 72

function M.isCompact(width)
    width = math.floor(tonumber(width) or 0)
    return width < COMPACT_WIDTH
end

-- The footer is a fixed navigation bar, not a page-dependent status line.
-- Keep the same controls and visual position on every page and while scrolling;
-- only the wording density changes to fit the physical terminal width.
function M.footerText(width)
    width = math.max(1, math.floor(tonumber(width) or 1))
    if width >= 76 then
        return "[1-9,0] Pages | Left/Right Page | Up/Down Scroll | H Events | Q Exit"
    elseif width >= 60 then
        return "1-9/0 pages | L/R: page | U/D: scroll | h: events | q: exit"
    elseif width >= 48 then
        return "1-0 pages | L/R | U/D scroll | h events | q exit"
    elseif width >= 36 then
        return "1-0 | L/R | U/D | h events | q exit"
    elseif width >= 29 then
        return "1-0 | arrows | scroll | h | q"
    elseif width >= 15 then
        return "1-0 L/R U/D h q"
    end
    return M.fit("1-0 h q", width)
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
