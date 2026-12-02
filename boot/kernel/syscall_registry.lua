-- Per-process shared API and RPC service registry syscalls.
-- NYXOS-FILE id=syscall_registry kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing syscall component dependency: " .. name, 2)
        end
        return value
    end

    local RegistryManager = dependency("RegistryManager")
    local ipcPublish = dependency("ipcPublish")
    return function(proc, hasCap, requireCap)
        if type(proc) ~= "table" then
            error("Syscall component requires a process record", 2)
        end

        local function registryCanRegister(name)
            return RegistryManager.canRegister(name, proc, hasCap("root"))
        end

        local function registryCommit(name, entry)
            local committed, commitErr = RegistryManager.commit(name, entry, proc, hasCap("root"))
            if not committed then return false, commitErr end
            ipcPublish(proc.pid, "registry.registered", { name = name, owner = proc.pid, mode = entry.mode })
            return true
        end

        local function registryRegisterRPC(name, methods)
            local validName, nameErr = RegistryManager.validateName(name)
            if not validName then return false, nameErr end

            local methodList, methodErr = RegistryManager.validateRpcMethods(methods)
            if not methodList then return false, methodErr end

            local providerAllowed, providerErr = registryCanRegister(name)
            if not providerAllowed then return false, providerErr end

            local frozenDescriptor, freezeErr = RegistryManager.freeze({
                rpc = true,
                methods = methodList,
            })
            if frozenDescriptor == nil then return false, freezeErr end

            return registryCommit(name, {
                api = frozenDescriptor,
                mode = "rpc",
                methods = methodList,
                owner = proc.pid,
                serviceName = proc.serviceName,
            })
        end

        local registryApi = {
            reserve = function(name, serviceName)
                requireCap("root")
                local validName, nameErr = RegistryManager.validateName(name)
                if not validName then return false, nameErr end
                local existingOwner = RegistryManager.getOwner(name)
                if existingOwner and existingOwner ~= proc.pid then
                    return false, "Cannot reserve service name '" .. name .. "': already registered by PID " .. tostring(existingOwner)
                end
                return RegistryManager.reserveProvider(name, serviceName)
            end,
            register = function(name, api)
                local validName, nameErr = RegistryManager.validateName(name)
                if not validName then return false, nameErr end

                if type(api) == "table" and rawget(api, "rpc") == true then
                    if getmetatable(api) ~= nil then
                        return false, "Legacy RPC descriptors must not have metatables"
                    end
                    for key in next, api do
                        if key ~= "rpc" and key ~= "methods" then
                            return false, "Legacy RPC descriptor may contain only rpc and methods"
                        end
                    end
                    return registryRegisterRPC(name, rawget(api, "methods"))
                end

                local providerAllowed, providerErr = registryCanRegister(name)
                if not providerAllowed then return false, providerErr end

                local stored, freezeErr = RegistryManager.freeze(api)
                if stored == nil then return false, freezeErr end

                return registryCommit(name, {
                    api = stored,
                    mode = "shared",
                    owner = proc.pid,
                    serviceName = proc.serviceName,
                })
            end,
            registerRPC = registryRegisterRPC,
            unregister = function(name)
                local validName = RegistryManager.validateName(name)
                if not validName then return false end
                local removed = RegistryManager.remove(name, proc.pid, hasCap("root"))
                return removed == true
            end,
            get = function(name)
                local validName = RegistryManager.validateName(name)
                if not validName then return nil end
                return RegistryManager.getApi(name)
            end,
            describe = function(name)
                local validName = RegistryManager.validateName(name)
                if not validName then return nil end
                return RegistryManager.getDescriptor(name)
            end,
            owner = function(name)
                local validName = RegistryManager.validateName(name)
                if not validName then return nil end
                return RegistryManager.getOwner(name)
            end,
            list = function()
                local names = {}
                for _, item in ipairs(RegistryManager.listEntries()) do
                    names[#names + 1] = item
                end
                return names
            end,
        }
        return registryApi

    end
end
