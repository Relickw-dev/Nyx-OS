-- /boot/manifest_manager.lua | Strict, data-only service manifest validation.
-- Parsing/loading remains in PID 1; this component validates and snapshots data.
return function(options)
    options = options or {}
    if type(options) ~= "table" then error("manifest manager options must be a table", 2) end

    local maxServices = options.maxServices or 64
    local maxDepth = options.maxDepth or 8
    local maxEntries = options.maxEntries or 4096
    local maxStringBytes = options.maxStringBytes or 65536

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
    -- These names belong to PID 1 / the kernel and may never be claimed by
    -- a userspace manifest service or provider alias.
    local reservedServiceNames = {
        supervisor = true,
        __nyx_kernel__ = true,
    }
    local reservedProviderNames = {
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
                end
            end
            if config.args ~= nil then
                local args, argsErr = denseArray(config.args, "service " .. config.name .. " args", 128)
                if not args then return nil, argsErr end
            end
        end
        return snapshot
    end

    -- Validate an untrusted manifest or select a separately validated recovery
    -- manifest. The caller retains the original error for diagnostics.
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
