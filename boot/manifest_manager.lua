-- /boot/manifest_manager.lua | Strict JSON parser and service manifest validation.
-- NYXOS-FILE id=manifest_manager kind=factory abi=2 build=nyxos-0.5.23
return function(options)
    options = options or {}
    if type(options) ~= "table" then error("manifest manager options must be a table", 2) end

    local maxServices = options.maxServices or 64
    local maxDepth = options.maxDepth or 8
    local maxEntries = options.maxEntries or 4096
    local maxStringBytes = options.maxStringBytes or 65536
    local maxSourceBytes = options.maxSourceBytes or 65536

    local function finite(value)
        return type(value) == "number" and value == value
            and value ~= math.huge and value ~= -math.huge
    end

    local function validName(value)
        return type(value) == "string" and #value > 0 and #value <= 64
            and value:match("^[A-Za-z0-9_.%-]+$") ~= nil
    end

    local function denseArray(value, label, maxCount)
        if value == nil then return {}, nil end
        if type(value) ~= "table" or getmetatable(value) ~= nil then
            return nil, label .. " must be a plain array"
        end
        local count, maximum = 0, 0
        local key = nil
        while true do
            key = next(value, key)
            if key == nil then break end
            if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
                return nil, label .. " must be a dense array"
            end
            count = count + 1
            if key > maximum then maximum = key end
        end
        if count ~= maximum then return nil, label .. " must not contain holes" end
        if maximum > (maxCount or 128) then return nil, label .. " exceeds its entry limit" end
        for index = 1, maximum do
            if value[index] == nil then return nil, label .. " must not contain holes" end
        end
        return value, nil
    end

    local function cloneData(root)
        local state = { entries = 0, bytes = 0, active = {} }
        local function clone(value, depth)
            local kind = type(value)
            if kind == "nil" or kind == "boolean" then return value end
            if kind == "number" then
                if not finite(value) then error("manifest contains a non-finite number", 0) end
                return value
            end
            if kind == "string" then
                state.bytes = state.bytes + #value
                if state.bytes > maxStringBytes then error("manifest string budget exceeded", 0) end
                return value
            end
            if kind ~= "table" then error("manifest contains unsupported value type: " .. kind, 0) end
            if depth >= maxDepth then error("manifest maximum nesting depth exceeded", 0) end
            if getmetatable(value) ~= nil then error("manifest tables must not have metatables", 0) end
            if state.active[value] then error("manifest contains a cyclic table", 0) end

            state.active[value] = true
            local out = {}
            local key = nil
            while true do
                local item
                key, item = next(value, key)
                if key == nil then break end
                state.entries = state.entries + 1
                if state.entries > maxEntries then error("manifest entry budget exceeded", 0) end
                local keyType = type(key)
                if keyType ~= "string" and keyType ~= "number" then
                    error("manifest table keys must be strings or numbers", 0)
                end
                if keyType == "number" and not finite(key) then
                    error("manifest contains a non-finite table key", 0)
                end
                if keyType == "string" then
                    state.bytes = state.bytes + #key
                    if state.bytes > maxStringBytes then error("manifest string budget exceeded", 0) end
                end
                out[key] = clone(item, depth + 1)
            end
            state.active[value] = nil
            return out
        end
        local ok, result = pcall(clone, root, 0)
        if not ok then return nil, tostring(result) end
        return result
    end

    local serviceFields = {
        name = true, entry = true, provides = true, depends = true,
        priority = true, restart = true, restart_backoff = true,
        caps = true, limits = true, enabled = true, tty = true, args = true,
    }
    local capabilityFields = {
        display = true, event_input = true, signal = true, hw_diag = true, hw = true,
        mount = true, fs_unmount = true, net = true, power = true, fs_sys = true,
        proc_inspect = true, log_read = true, monitor_read = true,
    }
    local reservedServiceNames = {
        init = true,
        supervisor = true,
        __nyx_kernel__ = true,
    }
    local reservedProviderNames = {
        init = true,
        supervisor = true,
        __nyx_kernel__ = true,
    }
    local quotaFields = {
        timers = true, file_handles = true, ipc_messages = true,
        ipc_critical_messages = true, ipc_payload_bytes = true,
        ipc_critical_payload_bytes = true, ipc_payload_entries = true,
        ipc_critical_payload_entries = true, ipc_subscriptions = true,
        pending_rpc = true, pending_host_events = true,
        child_processes = true, pipes = true,
        pipe_buffer_bytes = true, locks = true, registry_entries = true,
    }

    local maxQuotaLimits = nil
    if options.quotaLimits ~= nil then
        if type(options.quotaLimits) ~= "table" or getmetatable(options.quotaLimits) ~= nil then
            error("quotaLimits must be a plain table", 2)
        end
        maxQuotaLimits = {}
        for kind in pairs(quotaFields) do
            local maximum = options.quotaLimits[kind]
            if not finite(maximum) or maximum < 0 or maximum % 1 ~= 0 then
                error("quotaLimits is missing a valid global maximum for " .. kind, 2)
            end
            maxQuotaLimits[kind] = maximum
        end
    end

    local function validatePath(path)
        if type(path) ~= "string" or #path < 2 or #path > 1024
            or path:sub(1, 1) ~= "/" or path:find("[%c\\]")
            or path:find("//", 1, true) or path:sub(-1) == "/" then
            return false
        end
        for segment in path:gmatch("[^/]+") do
            if segment == "." or segment == ".." then return false end
        end
        return true
    end

    local function validateNameArray(value, label, allowNil)
        if value == nil and allowNil then return true end
        if label == "provides" and type(value) == "string" then
            if not validName(value) then return false, "provides contains an invalid name" end
            if reservedProviderNames[value] then
                return false, "provides cannot claim reserved provider name " .. value
            end
            return true
        end
        local array, arrayErr = denseArray(value, label, 64)
        if not array then return false, arrayErr end
        local seen = {}
        for _, name in ipairs(array) do
            if not validName(name) then return false, label .. " contains an invalid name" end
            if label == "provides" and reservedProviderNames[name] then
                return false, "provides cannot claim reserved provider name " .. name
            end
            if seen[name] then return false, label .. " contains duplicate name " .. name end
            seen[name] = true
        end
        return true
    end

    local Manager = {}

    local function encodeCodepoint(codepoint)
        if codepoint <= 0x7F then
            return string.char(codepoint)
        elseif codepoint <= 0x7FF then
            return string.char(
                0xC0 + math.floor(codepoint / 0x40),
                0x80 + (codepoint % 0x40))
        elseif codepoint <= 0xFFFF then
            return string.char(
                0xE0 + math.floor(codepoint / 0x1000),
                0x80 + (math.floor(codepoint / 0x40) % 0x40),
                0x80 + (codepoint % 0x40))
        end
        return string.char(
            0xF0 + math.floor(codepoint / 0x40000),
            0x80 + (math.floor(codepoint / 0x1000) % 0x40),
            0x80 + (math.floor(codepoint / 0x40) % 0x40),
            0x80 + (codepoint % 0x40))
    end

    local function isContinuation(byte)
        return byte ~= nil and byte >= 0x80 and byte <= 0xBF
    end

    function Manager.parseJSON(source)
        if type(source) ~= "string" then
            return nil, "service manifest source must be a string"
        end
        if #source == 0 then return nil, "service manifest is empty" end
        if #source > maxSourceBytes then
            return nil, "service manifest exceeds the " .. tostring(maxSourceBytes) .. " byte limit"
        end

        local position = 1
        local sourceLength = #source
        local entries = 0
        local stringBytes = 0

        local function fail(message)
            error(tostring(message) .. " at byte " .. tostring(position), 0)
        end

        local function skipWhitespace()
            while position <= sourceLength do
                local byte = source:byte(position)
                if byte == 0x20 or byte == 0x09 or byte == 0x0A or byte == 0x0D then
                    position = position + 1
                else
                    break
                end
            end
        end

        local function readHexQuad()
            local value = 0
            for _ = 1, 4 do
                local byte = source:byte(position)
                local digit
                if byte and byte >= 0x30 and byte <= 0x39 then
                    digit = byte - 0x30
                elseif byte and byte >= 0x41 and byte <= 0x46 then
                    digit = byte - 0x41 + 10
                elseif byte and byte >= 0x61 and byte <= 0x66 then
                    digit = byte - 0x61 + 10
                else
                    fail("invalid Unicode escape")
                end
                value = value * 16 + digit
                position = position + 1
            end
            return value
        end

        local function parseString()
            if source:byte(position) ~= 0x22 then fail("expected JSON string") end
            position = position + 1
            local chunks = {}
            local decodedBytes = 0

            local function append(piece)
                decodedBytes = decodedBytes + #piece
                if stringBytes + decodedBytes > maxStringBytes then
                    fail("service manifest string budget exceeded")
                end
                chunks[#chunks + 1] = piece
            end

            while position <= sourceLength do
                local byte = source:byte(position)
                if byte == 0x22 then
                    position = position + 1
                    local value = table.concat(chunks)
                    stringBytes = stringBytes + #value
                    return value
                elseif byte == 0x5C then
                    position = position + 1
                    local escaped = source:byte(position)
                    if escaped == 0x22 then
                        append('"')
                        position = position + 1
                    elseif escaped == 0x5C then
                        append("\\")
                        position = position + 1
                    elseif escaped == 0x2F then
                        append("/")
                        position = position + 1
                    elseif escaped == 0x62 then
                        append("\b")
                        position = position + 1
                    elseif escaped == 0x66 then
                        append("\f")
                        position = position + 1
                    elseif escaped == 0x6E then
                        append("\n")
                        position = position + 1
                    elseif escaped == 0x72 then
                        append("\r")
                        position = position + 1
                    elseif escaped == 0x74 then
                        append("\t")
                        position = position + 1
                    elseif escaped == 0x75 then
                        position = position + 1
                        local codepoint = readHexQuad()
                        if codepoint >= 0xD800 and codepoint <= 0xDBFF then
                            if source:sub(position, position + 1) ~= "\\u" then
                                fail("high surrogate must be followed by a low surrogate")
                            end
                            position = position + 2
                            local low = readHexQuad()
                            if low < 0xDC00 or low > 0xDFFF then
                                fail("invalid low surrogate")
                            end
                            codepoint = 0x10000 + (codepoint - 0xD800) * 0x400 + (low - 0xDC00)
                        elseif codepoint >= 0xDC00 and codepoint <= 0xDFFF then
                            fail("unexpected low surrogate")
                        end
                        append(encodeCodepoint(codepoint))
                    else
                        fail("invalid JSON string escape")
                    end
                elseif byte < 0x20 then
                    fail("unescaped control byte in JSON string")
                elseif byte < 0x80 then
                    append(string.char(byte))
                    position = position + 1
                else
                    local length
                    local second = source:byte(position + 1)
                    local third = source:byte(position + 2)
                    local fourth = source:byte(position + 3)
                    if byte >= 0xC2 and byte <= 0xDF and isContinuation(second) then
                        length = 2
                    elseif byte == 0xE0 and second and second >= 0xA0 and second <= 0xBF
                        and isContinuation(third) then
                        length = 3
                    elseif byte >= 0xE1 and byte <= 0xEC and isContinuation(second)
                        and isContinuation(third) then
                        length = 3
                    elseif byte == 0xED and second and second >= 0x80 and second <= 0x9F
                        and isContinuation(third) then
                        length = 3
                    elseif byte >= 0xEE and byte <= 0xEF and isContinuation(second)
                        and isContinuation(third) then
                        length = 3
                    elseif byte == 0xF0 and second and second >= 0x90 and second <= 0xBF
                        and isContinuation(third) and isContinuation(fourth) then
                        length = 4
                    elseif byte >= 0xF1 and byte <= 0xF3 and isContinuation(second)
                        and isContinuation(third) and isContinuation(fourth) then
                        length = 4
                    elseif byte == 0xF4 and second and second >= 0x80 and second <= 0x8F
                        and isContinuation(third) and isContinuation(fourth) then
                        length = 4
                    else
                        fail("invalid UTF-8 sequence in JSON string")
                    end
                    append(source:sub(position, position + length - 1))
                    position = position + length
                end
            end
            fail("unterminated JSON string")
        end

        local function parseNumber()
            local first = position
            if source:byte(position) == 0x2D then position = position + 1 end

            local byte = source:byte(position)
            if byte == 0x30 then
                position = position + 1
                local nextByte = source:byte(position)
                if nextByte and nextByte >= 0x30 and nextByte <= 0x39 then
                    fail("leading zero in JSON number")
                end
            elseif byte and byte >= 0x31 and byte <= 0x39 then
                repeat
                    position = position + 1
                    byte = source:byte(position)
                until not byte or byte < 0x30 or byte > 0x39
            else
                fail("invalid JSON number")
            end

            if source:byte(position) == 0x2E then
                position = position + 1
                byte = source:byte(position)
                if not byte or byte < 0x30 or byte > 0x39 then
                    fail("fraction requires at least one digit")
                end
                repeat
                    position = position + 1
                    byte = source:byte(position)
                until not byte or byte < 0x30 or byte > 0x39
            end

            byte = source:byte(position)
            if byte == 0x45 or byte == 0x65 then
                position = position + 1
                byte = source:byte(position)
                if byte == 0x2B or byte == 0x2D then
                    position = position + 1
                    byte = source:byte(position)
                end
                if not byte or byte < 0x30 or byte > 0x39 then
                    fail("exponent requires at least one digit")
                end
                repeat
                    position = position + 1
                    byte = source:byte(position)
                until not byte or byte < 0x30 or byte > 0x39
            end

            local value = tonumber(source:sub(first, position - 1))
            if not finite(value) then fail("JSON number is not finite") end
            return value
        end

        local parseValue
        parseValue = function(depth)
            skipWhitespace()
            local byte = source:byte(position)
            if byte == 0x22 then
                return parseString()
            elseif byte == 0x7B then
                if depth >= maxDepth then fail("service manifest maximum nesting depth exceeded") end
                position = position + 1
                skipWhitespace()
                local object, seen = {}, {}
                if source:byte(position) == 0x7D then
                    position = position + 1
                    return object
                end
                while true do
                    skipWhitespace()
                    if source:byte(position) ~= 0x22 then fail("object key must be a JSON string") end
                    local key = parseString()
                    if seen[key] then fail("duplicate JSON object key '" .. key .. "'") end
                    seen[key] = true
                    skipWhitespace()
                    if source:byte(position) ~= 0x3A then fail("expected ':' after object key") end
                    position = position + 1
                    entries = entries + 1
                    if entries > maxEntries then fail("service manifest entry budget exceeded") end
                    object[key] = parseValue(depth + 1)
                    skipWhitespace()
                    local separator = source:byte(position)
                    if separator == 0x7D then
                        position = position + 1
                        return object
                    elseif separator == 0x2C then
                        position = position + 1
                    else
                        fail("expected ',' or '}' in JSON object")
                    end
                end
            elseif byte == 0x5B then
                if depth >= maxDepth then fail("service manifest maximum nesting depth exceeded") end
                position = position + 1
                skipWhitespace()
                local array = {}
                if source:byte(position) == 0x5D then
                    position = position + 1
                    return array
                end
                while true do
                    entries = entries + 1
                    if entries > maxEntries then fail("service manifest entry budget exceeded") end
                    array[#array + 1] = parseValue(depth + 1)
                    skipWhitespace()
                    local separator = source:byte(position)
                    if separator == 0x5D then
                        position = position + 1
                        return array
                    elseif separator == 0x2C then
                        position = position + 1
                    else
                        fail("expected ',' or ']' in JSON array")
                    end
                end
            elseif byte == 0x74 then
                if source:sub(position, position + 3) ~= "true" then fail("invalid JSON literal") end
                position = position + 4
                return true
            elseif byte == 0x66 then
                if source:sub(position, position + 4) ~= "false" then fail("invalid JSON literal") end
                position = position + 5
                return false
            elseif byte == 0x6E then
                if source:sub(position, position + 3) ~= "null" then fail("invalid JSON literal") end
                fail("null is not supported in service configuration")
            elseif byte == 0x2D or (byte and byte >= 0x30 and byte <= 0x39) then
                return parseNumber()
            end
            fail("unexpected token in JSON document")
        end

        local ok, parsed = pcall(parseValue, 0)
        if not ok then return nil, tostring(parsed) end
        skipWhitespace()
        if position <= sourceLength then
            return nil, "trailing data after JSON value at byte " .. tostring(position)
        end
        return parsed
    end

    function Manager.validate(manifest)
        local array, arrayErr = denseArray(manifest, "manifest", maxServices)
        if not array then return nil, arrayErr end
        if #array == 0 then return nil, "manifest must contain at least one service" end

        local snapshot, cloneErr = cloneData(array)
        if not snapshot then return nil, cloneErr end

        local names = {}
        for index, config in ipairs(snapshot) do
            if type(config) ~= "table" then
                return nil, "manifest service at index " .. tostring(index) .. " must be a table"
            end
            for key in pairs(config) do
                if not serviceFields[key] then
                    return nil, "unknown service field '" .. tostring(key) .. "' in entry " .. tostring(index)
                end
            end
            if not validName(config.name) then
                return nil, "service at index " .. tostring(index) .. " has an invalid name"
            end
            if reservedServiceNames[config.name] then
                return nil, "service name is reserved by the NyxOS kernel: " .. config.name
            end
            if names[config.name] then return nil, "duplicate service name: " .. config.name end
            names[config.name] = true
            if not validatePath(config.entry) then
                return nil, "service " .. config.name .. " has an invalid absolute entry path"
            end
            if config.priority ~= nil and config.priority ~= "REALTIME"
                and config.priority ~= "NORMAL" and config.priority ~= "IDLE" then
                return nil, "service " .. config.name .. " has an invalid priority"
            end
            if config.restart ~= nil and config.restart ~= "always"
                and config.restart ~= "on-failure" and config.restart ~= "never" then
                return nil, "service " .. config.name .. " has an invalid restart policy"
            end
            if config.enabled ~= nil and type(config.enabled) ~= "boolean" then
                return nil, "service " .. config.name .. " enabled must be boolean"
            end
            if config.tty ~= nil and (not finite(config.tty) or config.tty % 1 ~= 0
                or config.tty < 1 or config.tty > 4) then
                return nil, "service " .. config.name .. " tty must be an integer from 1 to 4"
            end
            if config.restart_backoff ~= nil and type(config.restart_backoff) ~= "table" then
                return nil, "service " .. config.name .. " restart_backoff must be a table"
            end

            local providesOk, providesErr = validateNameArray(config.provides, "provides", true)
            if not providesOk then return nil, "service " .. config.name .. ": " .. tostring(providesErr) end
            local dependsOk, dependsErr = validateNameArray(config.depends, "depends", true)
            if not dependsOk then return nil, "service " .. config.name .. ": " .. tostring(dependsErr) end

            if config.caps ~= nil then
                if type(config.caps) ~= "table" then return nil, "service " .. config.name .. " caps must be a table" end
                for cap, enabled in pairs(config.caps) do
                    if type(cap) ~= "string" or not capabilityFields[cap] then
                        return nil, "service " .. config.name .. " has an unknown or non-delegable capability"
                    end
                    if type(enabled) ~= "boolean" then
                        return nil, "service " .. config.name .. " capability " .. cap .. " must be boolean"
                    end
                end
            end
            if config.limits ~= nil then
                if type(config.limits) ~= "table" then return nil, "service " .. config.name .. " limits must be a table" end
                for kind, value in pairs(config.limits) do
                    if type(kind) ~= "string" or not quotaFields[kind] then
                        return nil, "service " .. config.name .. " has unknown quota kind " .. tostring(kind)
                    end
                    if not finite(value) or value < 0 or value % 1 ~= 0 then
                        return nil, "service " .. config.name .. " quota " .. kind .. " must be a non-negative integer"
                    end
                    local maximum = maxQuotaLimits and maxQuotaLimits[kind] or nil
                    if maximum ~= nil and value > maximum then
                        return nil, "service " .. config.name .. " quota " .. kind
                            .. " exceeds global maximum " .. tostring(maximum)
                    end
                end
            end
            if config.args ~= nil then
                local args, argsErr = denseArray(config.args, "service " .. config.name .. " args", 128)
                if not args then return nil, argsErr end
            end
        end
        return snapshot
    end

    function Manager.selfTest()
        local validSource = [[
            [{"name":"sample","entry":"/bin/sample.lua","enabled":false,
              "args":["alpha","beta"],"caps":{"display":true}}]
        ]]
        local parsed, parseErr = Manager.parseJSON(validSource)
        if type(parsed) ~= "table" or type(parsed[1]) ~= "table"
            or parsed[1].name ~= "sample" or parsed[1].enabled ~= false
            or type(parsed[1].args) ~= "table" or parsed[1].args[2] ~= "beta" then
            return false, "valid JSON sample rejected: " .. tostring(parseErr)
        end
        local validated, validateErr = Manager.validate(parsed)
        if type(validated) ~= "table" then
            return false, "valid service manifest rejected: " .. tostring(validateErr)
        end
        local reservedService, reservedServiceErr = Manager.validate({
            { name = "init", entry = "/bin/not-pid1.lua" },
        })
        if reservedService ~= nil or not tostring(reservedServiceErr):find("reserved", 1, true) then
            return false, "reserved PID 1 service name was accepted"
        end

        local invalidSources = {
            '[{"name":"a","name":"b","entry":"/bin/a.lua"}]',
            '[{"name":"a","entry":"/bin/a.lua",}]',
            '[{"name":"a","entry":null}]',
            '[{"name":"a","entry":"/bin/a.lua","tty":1e999}]',
            '[{"name":"a","entry":"/bin/a.lua","tty":' .. string.rep("9", 400) .. '}]',
            '[{"name":"\\uD800","entry":"/bin/a.lua"}]',
            '[{"name":"a","entry":"/bin/a.lua"}] trailing',
        }
        for index = 1, #invalidSources do
            local value = Manager.parseJSON(invalidSources[index])
            if value ~= nil then
                return false, "invalid JSON sample " .. tostring(index) .. " was accepted"
            end
        end

        local overLimit = string.rep(" ", maxSourceBytes + 1)
        local overLimitValue = Manager.parseJSON(overLimit)
        if overLimitValue ~= nil then
            return false, "oversized source was accepted"
        end

        -- Runtime depth is the number of nested containers, including the
        -- root array as depth 0. This boundary must stay aligned with build-time
        -- validation to prevent deploy-time/runtime disagreement.
        local withinDepthArgs = "0"
        for _ = 1, 6 do withinDepthArgs = "[" .. withinDepthArgs .. "]" end
        local withinDepthSource = '[{"name":"depth","entry":"/bin/depth.lua","args":'
            .. withinDepthArgs .. "}]"
        local withinDepth = Manager.parseJSON(withinDepthSource)
        if type(withinDepth) ~= "table" then
            return false, "maximum supported JSON container depth was rejected"
        end
        local withinDepthValidated, withinDepthErr = Manager.validate(withinDepth)
        if type(withinDepthValidated) ~= "table" then
            return false, "maximum supported manifest depth failed validation: " .. tostring(withinDepthErr)
        end

        local beyondDepthArgs = "[" .. withinDepthArgs .. "]"
        local beyondDepthSource = '[{"name":"depth","entry":"/bin/depth.lua","args":'
            .. beyondDepthArgs .. "}]"
        local beyondDepth = Manager.parseJSON(beyondDepthSource)
        if beyondDepth ~= nil then
            return false, "JSON container depth beyond the configured limit was accepted"
        end

        return true
    end

    function Manager.validateOrFallback(manifest, recoveryManifest, validationReason)
        local validated, validationErr
        if validationReason ~= nil then
            validationErr = tostring(validationReason)
        else
            validated, validationErr = Manager.validate(manifest)
        end
        if validated then return validated, false, nil end

        local recovery, recoveryErr = Manager.validate(recoveryManifest)
        if not recovery then
            return nil, false, "Recovery manifest is invalid: " .. tostring(recoveryErr)
                .. "; original manifest error: " .. tostring(validationErr)
        end
        return recovery, true, tostring(validationErr or "manifest validation failed")
    end

    return Manager
end
