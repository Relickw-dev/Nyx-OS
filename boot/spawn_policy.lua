-- /boot/spawn_policy.lua | Pure process creation contract validation.
-- No scheduler, quota, filesystem, or process-table access is performed here.
return function(options)
    options = options or {}
    if type(options) ~= "table" then error("spawn policy options must be a table", 2) end
    if type(options.copyArgs) ~= "function" or type(options.validateServiceName) ~= "function"
        or type(options.priorities) ~= "table" or type(options.capabilities) ~= "table" then
        error("spawn policy requires argument, service-name, priority and capability validators", 2)
    end

    local copyArgs = options.copyArgs
    local validateServiceName = options.validateServiceName
    local priorities = options.priorities
    local allowedCapabilities = options.capabilities
    local restrictedGrants = options.restrictedGrants or {}
    if type(restrictedGrants) ~= "table" then
        error("restrictedGrants must be a table", 2)
    end
    local optionKeys = {
        cwd = true, tty = true, priority = true, caps = true,
        limits = true, io = true, args = true, serviceName = true,
    }

    local function copyPlainMap(source, label, valueValidator)
        if source == nil then return {} end
        if type(source) ~= "table" or getmetatable(source) ~= nil then
            return nil, label .. " must be a plain table"
        end
        local out = {}
        for key, value in pairs(source) do
            if type(key) ~= "string" then return nil, label .. " keys must be strings" end
            local valid, err = valueValidator(key, value)
            if not valid then return nil, err end
            out[key] = value
        end
        return out
    end

    local function validateStream(stream, direction, label)
        if stream == nil then return true end
        if type(stream) ~= "table" or getmetatable(stream) ~= nil then
            return false, label .. " must be a plain stream handle"
        end
        if direction == "read" then
            if type(stream.readLine) ~= "function" and type(stream.readAll) ~= "function" then
                return false, label .. " must provide readLine() or readAll()"
            end
        elseif type(stream.write) ~= "function" and type(stream.writeLine) ~= "function" then
            return false, label .. " must provide write() or writeLine()"
        end
        return true
    end

    local function validFiniteInteger(value, minimum, maximum)
        return type(value) == "number" and value == value
            and value ~= math.huge and value ~= -math.huge
            and value % 1 == 0 and value >= minimum and value <= maximum
    end

    local Policy = {}

    function Policy.normalize(name, target, rawOptions, context)
        context = context or {}
        local bootstrap = context.bootstrap == true
        local parent = context.parent

        if name ~= nil and (type(name) ~= "string" or #name == 0 or #name > 64
            or name:find("[%c%z]")) then
            return nil, "Process name must be a non-empty string of at most 64 bytes"
        end
        if type(target) ~= "string" or #target == 0 or #target > 1024
            or target:find("[%c%z]") then
            return nil, "Spawn target must be a valid VFS path"
        end
        if rawOptions == nil then rawOptions = {} end
        if type(rawOptions) ~= "table" or getmetatable(rawOptions) ~= nil then
            return nil, "Spawn options must be a plain table"
        end
        for key in pairs(rawOptions) do
            if type(key) ~= "string" or not optionKeys[key] then
                return nil, "Unknown spawn option: " .. tostring(key)
            end
        end

        local isRoot = bootstrap or (parent ~= nil and context.isRoot == true)
        local normalized = {}
        normalized.ppid = parent and parent.pid or nil
        if rawOptions.cwd ~= nil then
            normalized.cwd = rawOptions.cwd
        else
            normalized.cwd = (parent and parent.cwd) or "/"
        end
        if type(normalized.cwd) ~= "string" or #normalized.cwd == 0
            or #normalized.cwd > 1024 or normalized.cwd:find("[%c%z]") then
            return nil, "Process cwd must be a valid path string"
        end

        local ttyId
        if rawOptions.tty ~= nil then
            ttyId = rawOptions.tty
        else
            ttyId = (parent and parent.tty) or 1
        end
        if not validFiniteInteger(ttyId, 1, 4) then
            return nil, "TTY id must be an integer from 1 to 4"
        end
        normalized.tty = ttyId

        local priority = rawOptions.priority
        if priority == nil then
            priority = priorities.NORMAL
        elseif type(priority) == "string" then
            if #priority > 16 then return nil, "Process priority name is too long" end
            priority = priorities[priority:upper()]
            if not priority then return nil, "Unknown process priority" end
        elseif priority ~= priorities.REALTIME and priority ~= priorities.NORMAL
            and priority ~= priorities.IDLE then
            return nil, "Invalid process priority"
        end
        if priority == priorities.REALTIME and not isRoot then
            priority = priorities.NORMAL
        end
        normalized.priority = priority

        if rawOptions.serviceName ~= nil then
            if not isRoot then
                return nil, "Permission denied: only root may assign a service identity"
            end
            local validName, nameErr = validateServiceName(rawOptions.serviceName)
            if not validName then return nil, "Invalid service identity: " .. tostring(nameErr) end
            normalized.serviceName = rawOptions.serviceName
        end

        local parentCaps = parent and parent.caps or {}
        local requestedCaps, capsErr = copyPlainMap(rawOptions.caps, "Process capabilities", function(key, value)
            if not allowedCapabilities[key] then
                return false, "Unknown process capability: " .. tostring(key)
            end
            if type(value) ~= "boolean" then return false, "Capability values must be boolean" end
            if key == "root" and value and not bootstrap then
                return false, "The root capability is non-delegable"
            end
            return true
        end)
        if not requestedCaps then return nil, capsErr end
        normalized.caps = {}
        for capability, enabled in pairs(requestedCaps) do
            local grantRule = restrictedGrants[capability]
            if enabled and grantRule then
                local serviceMatches = rawOptions.serviceName == grantRule.serviceName
                local targetMatches = target == grantRule.target
                if not serviceMatches or not targetMatches then
                    return nil, "Capability '" .. capability
                        .. "' is restricted to service '" .. tostring(grantRule.serviceName)
                        .. "' at " .. tostring(grantRule.target)
                end
            end
            local inherited = parentCaps[capability] == true or parentCaps.root == true
            -- Preserve delegation from manifests using the legacy mount name:
            -- that legacy bit now means fs_unmount, never custom-driver mounting.
            if capability == "fs_unmount" and parentCaps.mount == true then
                inherited = true
            end
            if enabled and (bootstrap or isRoot or inherited) then
                normalized.caps[capability] = true
            end
        end

        if rawOptions.limits ~= nil then
            local copiedLimits, limitsErr = copyPlainMap(rawOptions.limits, "Process limits", function(key, value)
                if type(value) ~= "number" or value ~= value or value == math.huge
                    or value == -math.huge or value < 0 or value % 1 ~= 0 then
                    return false, "Process limits must contain named non-negative integer values"
                end
                return true
            end)
            if not copiedLimits then return nil, limitsErr end
            if isRoot then
                normalized.limits = copiedLimits
            else
                -- Preserve NyxOS's existing rule: unprivileged children inherit
                -- the caller's effective quota profile; child overrides are ignored.
                normalized.limits = context.parentLimits
            end
        elseif not isRoot then
            normalized.limits = context.parentLimits
        end

        local copiedArgs, argsErr = copyArgs(rawOptions.args)
        if not copiedArgs then return nil, argsErr end
        normalized.args = copiedArgs

        if rawOptions.io ~= nil then
            if type(rawOptions.io) ~= "table" or getmetatable(rawOptions.io) ~= nil then
                return nil, "Process I/O options must be a plain table"
            end
            for key in pairs(rawOptions.io) do
                if key ~= "stdin" and key ~= "stdout" and key ~= "stderr" then
                    return nil, "Unknown process I/O option: " .. tostring(key)
                end
            end
            local ioCopy = {
                stdin = rawOptions.io.stdin,
                stdout = rawOptions.io.stdout,
                stderr = rawOptions.io.stderr,
            }
            local valid, streamErr = validateStream(ioCopy.stdin, "read", "stdin")
            if not valid then return nil, streamErr end
            valid, streamErr = validateStream(ioCopy.stdout, "write", "stdout")
            if not valid then return nil, streamErr end
            valid, streamErr = validateStream(ioCopy.stderr, "write", "stderr")
            if not valid then return nil, streamErr end
            normalized.io = ioCopy
        else
            normalized.io = {}
        end

        return normalized
    end

    return Policy
end
