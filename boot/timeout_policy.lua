-- Shared timeout argument contract for blocking syscalls and kernel resources.
-- NYXOS-FILE id=timeout_policy kind=factory abi=2 build=nyxos-0.5.23

return function()
    local function normalize(value, defaultValue, allowNil)
        if value == nil then
            if allowNil == true then return nil, false end
            if defaultValue ~= nil then return defaultValue, true end
            return nil, false, "timeout is required"
        end

        local valueType = type(value)
        if valueType ~= "number" and valueType ~= "string" then
            return nil, false, "timeout must be a number"
        end

        local duration = tonumber(value)
        if type(duration) ~= "number" or duration ~= duration
            or duration == math.huge or duration == -math.huge or duration < 0 then
            return nil, false, "timeout must be a finite non-negative number"
        end

        return duration, true
    end

    return {
        normalize = normalize,
    }
end
