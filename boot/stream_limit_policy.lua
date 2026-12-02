-- Optional per-operation byte limits for stream readAll(maxBytes).
-- NYXOS-FILE id=stream_limit_policy kind=factory abi=2 build=nyxos-0.5.23

return function()
    local function normalize(maxBytes)
        if maxBytes == nil then return nil, false end
        if type(maxBytes) ~= "number" or maxBytes ~= maxBytes
            or maxBytes == math.huge or maxBytes == -math.huge
            or maxBytes < 0 or maxBytes % 1 ~= 0 then
            return nil, false, "maxBytes must be a finite non-negative integer"
        end
        return maxBytes, true
    end
    return { normalize = normalize }
end
