-- /boot/registry_manager.lua | Bounded Service Registry API Validation v0.3.1
-- NYXOS-FILE id=registry_manager kind=factory abi=2 build=nyxos-0.5.23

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
    local entries = {}
    local quotaManager = options.quotaManager

    local function copyMethodList(methods)
        if methods == nil then return nil, "RPC methods must be a non-empty contiguous array" end
        if typeOf(methods) ~= "table" or getTableMetatable(methods) ~= nil then
            return nil, "RPC methods must be a plain array"
        end

        local count, maximum = 0, 0
        for key in next, methods do
            if typeOf(key) ~= "number" or key < 1 or key % 1 ~= 0 then
                return nil, "RPC methods must be a contiguous array"
            end
            count = count + 1
            if count > 32 then return nil, "RPC method list exceeds 32 methods" end
            if key > maximum then maximum = key end
        end
        if count == 0 then return nil, "RPC method list must not be empty" end
        if maximum ~= count then return nil, "RPC methods must be a contiguous array" end

        local copy, methodSet = {}, {}
        for index = 1, count do
            local method = methods[index]
            if typeOf(method) ~= "string" or #method == 0 or #method > 64
                or not method:match("^[A-Za-z][A-Za-z0-9_]*$") then
                return nil, "Invalid RPC method name at index " .. tostring(index)
            end
            if methodSet[method] then return nil, "Duplicate RPC method: " .. method end
            copy[index] = method
            methodSet[method] = true
        end
        return copy, methodSet
    end

    local function descriptor(entry, includeMethods)
        if not entry then return nil end
        local out = {
            owner = entry.owner,
            serviceName = entry.serviceName,
            mode = entry.mode,
        }
        if includeMethods and entry.methods then
            local methods = {}
            for i = 1, #entry.methods do methods[i] = entry.methods[i] end
            out.methods = methods
        end
        return out
    end

    local function releaseLease(lease)
        if not lease or lease.active ~= true then return true end
        local ok, err = quotaManager.release(lease)
        if not ok and lease.active then return false, err end
        return true
    end

    function Manager.validateRpcMethods(methods)
        local copy, methodSet = copyMethodList(methods)
        if not copy then return nil, methodSet end
        return copy, methodSet
    end

    function Manager.getApi(name)
        local entry = entries[name]
        return entry and entry.api or nil
    end

    function Manager.getDescriptor(name)
        local out = descriptor(entries[name], true)
        if out then out.name = name end
        return out
    end

    function Manager.getOwner(name)
        local entry = entries[name]
        if not entry then return nil end
        return entry.owner, entry.serviceName
    end

    function Manager.resolveRpcTarget(name, method)
        local entry = entries[name]
        if not entry then return nil, "unknown" end
        if entry.mode ~= "rpc" then return nil, "not_rpc" end
        if typeOf(method) ~= "string" or not entry.methodSet or entry.methodSet[method] ~= true then
            return nil, "method_not_exported"
        end
        return entry.owner
    end

    function Manager.canRegister(name, proc, isRoot)
        local validName, nameErr = Manager.validateName(name)
        if not validName then return false, nameErr end
        if type(proc) ~= "table" or type(proc.pid) ~= "number"
            or type(proc.quotaState) ~= "table" then
            return false, "Invalid registry registration process"
        end
        local providerAllowed, providerErr = Manager.validateProviderRegistration(
            name, proc.serviceName, isRoot == true)
        if not providerAllowed then return false, providerErr end
        local existing = entries[name]
        if existing and existing.owner ~= proc.pid and isRoot ~= true then
            return false, "Service '" .. name .. "' is owned by PID " .. tostring(existing.owner)
        end
        return true, descriptor(existing, false)
    end

    function Manager.commit(name, entry, proc, isRoot)
        local allowed, allowDetail = Manager.canRegister(name, proc, isRoot)
        if not allowed then return false, allowDetail end
        if type(entry) ~= "table" or (typeOf(entry.api) ~= "table" and typeOf(entry.api) ~= "function") then
            return false, "Invalid registry entry API"
        end

        local mode = entry.mode or "shared"
        if mode ~= "shared" and mode ~= "rpc" then
            return false, "Invalid registry entry mode"
        end
        local methods, methodSet
        if mode == "rpc" then
            local methodErr
            methods, methodErr = copyMethodList(entry.methods)
            if not methods then return false, methodErr or "Invalid RPC method list" end
            methodSet = {}
            for i = 1, #methods do methodSet[methods[i]] = true end
        end

        if type(quotaManager) ~= "table" or type(quotaManager.acquire) ~= "function"
            or type(quotaManager.release) ~= "function" then
            return false, "Registry manager has no quota manager"
        end

        local existing = entries[name]
        local lease = existing and existing.owner == proc.pid and existing.quotaLease or nil
        if not lease or lease.active ~= true then
            local quotaErr
            lease, quotaErr = quotaManager.acquire(proc.quotaState, "registry_entries", 1)
            if not lease then return false, quotaErr or "Service registry quota exceeded" end
        end

        local committed = {
            api = entry.api,
            mode = mode,
            methods = methods,
            methodSet = methodSet,
            owner = proc.pid,
            serviceName = proc.serviceName,
            quotaLease = lease,
        }
        entries[name] = committed

        if existing and existing.quotaLease ~= lease then
            releaseLease(existing.quotaLease)
        end
        return true, descriptor(existing, false)
    end

    function Manager.remove(name, pid, isRoot)
        local entry = entries[name]
        if not entry or (entry.owner ~= pid and isRoot ~= true) then return false end
        entries[name] = nil
        releaseLease(entry.quotaLease)
        return true
    end

    function Manager.removeOwned(pid)
        local removed = 0
        for name, entry in pairs(entries) do
            if entry.owner == pid then
                entries[name] = nil
                releaseLease(entry.quotaLease)
                removed = removed + 1
            end
        end
        return removed
    end

    function Manager.listEntries()
        local out = {}
        for name, entry in pairs(entries) do
            out[#out + 1] = {
                name = name,
                owner = entry.owner,
                serviceName = entry.serviceName,
                mode = entry.mode,
            }
        end
        table.sort(out, function(a, b) return a.name < b.name end)
        return out
    end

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
