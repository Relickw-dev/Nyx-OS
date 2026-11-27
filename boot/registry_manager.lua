-- /boot/registry_manager.lua | Bounded Service Registry API Validation v0.3.1
-- Validates service names and creates bounded, immutable API snapshots.
-- Ownership and quota accounting remain in the kernel syscall layer.

return function(options)
    options = options or {}
    if type(options) ~= "table" then error("Registry manager options must be a table", 2) end

    local function positiveInteger(value, fallback, label)
        if value == nil then return fallback end
        if type(value) ~= "number" or value ~= value or value == math.huge
            or value == -math.huge or value < 1 or value % 1 ~= 0 then
            error(label .. " must be a positive integer", 3)
        end
        return value
    end

    local maxNameLength = positiveInteger(options.maxNameLength, 64, "maxNameLength")
    local maxDepth = positiveInteger(options.maxDepth, 8, "maxDepth")
    local maxEntries = positiveInteger(options.maxEntries, 512, "maxEntries")
    local maxStringBytes = positiveInteger(options.maxStringBytes, 16384, "maxStringBytes")
    local onProxy = options.onProxy
    if onProxy ~= nil and type(onProxy) ~= "function" then
        error("onProxy must be a function", 2)
    end

    local frozenProxies = setmetatable({}, { __mode = "k" })
    -- Reserved names are bound to manifest service identities, not transient PIDs.
    -- Core service names are reserved before PID 1 publishes manifest providers.
    -- This prevents a userspace manifest from impersonating the supervisor API.
    local reservedProviders = { supervisor = "__nyx_kernel__" }
    local nextTable = next
    local getTableMetatable = getmetatable
    local setTableMetatable = setmetatable
    local typeOf = type
    local protectedError = error
    local rawPairs = pairs
    local mathHuge = math.huge

    local function isFiniteNumber(value)
        return typeOf(value) == "number" and value == value
            and value ~= mathHuge and value ~= -mathHuge
    end

    local Manager = {}

    function Manager.validateName(name)
        if typeOf(name) ~= "string" or #name == 0 then
            return false, "Service name must be a non-empty string"
        end
        if #name > maxNameLength then
            return false, string.format("Service name exceeds %d bytes", maxNameLength)
        end
        if not name:match("^[A-Za-z0-9_.%-]+$") then
            return false, "Service name contains unsupported characters"
        end
        return true
    end

    -- Called by the privileged supervisor before it starts manifest services.
    -- The kernel remains responsible for enforcing root authorization.
    function Manager.reserveProvider(name, serviceName)
        local validName, nameErr = Manager.validateName(name)
        if not validName then return false, nameErr end
        local validService, serviceErr = Manager.validateName(serviceName)
        if not validService then return false, "Invalid provider service identity: " .. tostring(serviceErr) end
        local current = reservedProviders[name]
        if current and current ~= serviceName then
            return false, "Service name '" .. name .. "' is already reserved for " .. current
        end
        reservedProviders[name] = serviceName
        return true
    end

    function Manager.providerFor(name)
        return reservedProviders[name]
    end

    function Manager.validateProviderRegistration(name, serviceName, isRoot)
        local expected = reservedProviders[name]
        if expected == nil or isRoot == true or expected == serviceName then
            return true
        end
        return false, "Service name '" .. name .. "' is reserved for provider '" .. expected .. "'"
    end

    function Manager.reservations()
        local out = {}
        for name, serviceName in pairs(reservedProviders) do
            out[#out + 1] = { name = name, service = serviceName }
        end
        table.sort(out, function(a, b) return a.name < b.name end)
        return out
    end

    function Manager.freeze(api)
        if typeOf(api) == "function" then return api end
        if typeOf(api) ~= "table" then
            return nil, "Service API must be a table or function"
        end

        local seen = {}
        local totalEntries = 0
        local totalStringBytes = 0

        local function addStringBytes(value)
            totalStringBytes = totalStringBytes + #value
            if totalStringBytes > maxStringBytes then
                protectedError(string.format(
                    "Service API string data exceeds %d bytes", maxStringBytes), 0)
            end
        end

        local function clone(value, depth)
            local valueType = typeOf(value)
            if valueType == "string" then
                addStringBytes(value)
                return value
            elseif valueType == "boolean" then
                return value
            elseif valueType == "number" then
                if not isFiniteNumber(value) then
                    protectedError("Service API contains a non-finite number", 0)
                end
                return value
            elseif valueType == "function" then
                return value
            elseif valueType ~= "table" then
                protectedError("Service API contains unsupported value type: " .. valueType, 0)
            end

            -- Re-exporting an API already frozen by this manager is safe and
            -- avoids treating its intentionally hidden backing table as empty.
            if frozenProxies[value] then return value end
            if seen[value] then return seen[value] end
            if depth > maxDepth then
                protectedError(string.format("Service API exceeds maximum depth %d", maxDepth), 0)
            end
            if getTableMetatable(value) ~= nil then
                protectedError("Service API tables must not have metatables", 0)
            end

            local backing = {}
            local proxy = setTableMetatable({}, {
                __index = backing,
                __newindex = function()
                    protectedError("Attempt to mutate read-only service API", 2)
                end,
                __pairs = function() return rawPairs(backing) end,
                __len = function() return #backing end,
                __metatable = false,
            })
            frozenProxies[proxy] = true
            if onProxy then onProxy(proxy) end
            seen[value] = proxy

            local key = nil
            while true do
                local item
                key, item = nextTable(value, key)
                if key == nil then break end

                totalEntries = totalEntries + 1
                if totalEntries > maxEntries then
                    protectedError(string.format(
                        "Service API exceeds maximum of %d table entries", maxEntries), 0)
                end

                local keyType = typeOf(key)
                if keyType == "string" then
                    addStringBytes(key)
                elseif keyType == "number" then
                    if not isFiniteNumber(key) then
                        protectedError("Service API contains a non-finite table key", 0)
                    end
                elseif keyType ~= "boolean" then
                    protectedError("Service API table keys must be strings, numbers, or booleans", 0)
                end

                backing[key] = clone(item, depth + 1)
            end

            return proxy
        end

        local ok, frozen = pcall(clone, api, 0)
        if not ok then return nil, tostring(frozen) end
        return frozen
    end

    return Manager
end
