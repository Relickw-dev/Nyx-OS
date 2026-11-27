-- /boot/ipc_utils.lua | Bounded IPC Payload Validation v0.3.0
-- Copy-only IPC payloads prevent shared mutable tables across processes.

return function(options)
    if options ~= nil and type(options) ~= "table" then
        error("IPC payload options must be a table", 2)
    end
    options = options or {}

    local function readPositiveInteger(name, default)
        local value = options[name]
        if value == nil then return default end
        if type(value) ~= "number" or value ~= value
            or value == math.huge or value == -math.huge
            or value < 1 or value % 1 ~= 0 then
            error("IPC payload option '" .. name .. "' must be a finite positive integer", 2)
        end
        return value
    end

    local maxDepth = readPositiveInteger("maxDepth", 8)
    local maxEntries = readPositiveInteger("maxEntries", 512)
    local maxStringBytes = readPositiveInteger("maxStringBytes", 16384)

    local Utils = {}

    function Utils.copyPayload(payload)
        local state = { entries = 0, stringBytes = 0, active = {} }

        local function copy(value, depth)
            local valueType = type(value)
            if valueType == "nil" or valueType == "boolean" then return value end
            if valueType == "number" then
                if value ~= value or value == math.huge or value == -math.huge then
                    return nil, "IPC payload contains a non-finite number"
                end
                return value
            end
            if valueType == "string" then
                state.stringBytes = state.stringBytes + #value
                if state.stringBytes > maxStringBytes then
                    return nil, "IPC payload string budget exceeded"
                end
                return value
            end
            if valueType ~= "table" then
                return nil, "IPC payload contains unsupported type: " .. valueType
            end
            if depth >= maxDepth then return nil, "IPC payload maximum depth exceeded" end
            if getmetatable(value) ~= nil then
                return nil, "IPC payload tables must not have metatables"
            end
            if state.active[value] then return nil, "IPC payload contains a cyclic table" end

            state.active[value] = true
            local result = {}
            local key, item = next(value)
            while key ~= nil do
                state.entries = state.entries + 1
                if state.entries > maxEntries then
                    state.active[value] = nil
                    return nil, "IPC payload entry budget exceeded"
                end

                local keyType = type(key)
                if keyType ~= "string" and keyType ~= "number" and keyType ~= "boolean" then
                    state.active[value] = nil
                    return nil, "IPC payload contains an unsupported table key"
                end
                if keyType == "number" and (key ~= key or key == math.huge or key == -math.huge) then
                    state.active[value] = nil
                    return nil, "IPC payload contains a non-finite table key"
                end
                if keyType == "string" then
                    state.stringBytes = state.stringBytes + #key
                    if state.stringBytes > maxStringBytes then
                        state.active[value] = nil
                        return nil, "IPC payload string budget exceeded"
                    end
                end

                local copied, err = copy(item, depth + 1)
                if err then
                    state.active[value] = nil
                    return nil, err
                end
                result[key] = copied
                key, item = next(value, key)
            end
            state.active[value] = nil
            return result
        end

        local cloned, err = copy(payload, 0)
        if err then return nil, err end
        return cloned, nil, state.entries, state.stringBytes
    end

    function Utils.validateTopic(topic)
        if type(topic) ~= "string" or topic == "" or #topic > 128 then
            return false, "IPC topic must be a non-empty string of at most 128 bytes"
        end
        if topic:find("[%c%z]") then return false, "IPC topic contains control characters" end
        return true
    end

    function Utils.limits()
        return { maxDepth = maxDepth, maxEntries = maxEntries, maxStringBytes = maxStringBytes }
    end

    return Utils
end
