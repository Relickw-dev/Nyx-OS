-- /lib/fmt.lua | Librarie partajata read-only pentru formatare
local M = {}

function M.padRight(str, width)
    str = tostring(str or "")
    width = math.floor(tonumber(width) or 0)
    if width <= 0 then return "" end
    if #str >= width then return str:sub(1, width) end
    return str .. string.rep(" ", width - #str)
end

function M.padLeft(str, width)
    str = tostring(str or "")
    width = math.floor(tonumber(width) or 0)
    if width <= 0 then return "" end
    if #str >= width then return str:sub(1, width) end
    return string.rep(" ", width - #str) .. str
end

function M.duration(sec)
    sec = math.max(0, math.floor(tonumber(sec) or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    return string.format("%02d:%02d:%02d", h, m, s)
end

return M
