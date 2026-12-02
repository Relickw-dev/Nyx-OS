-- Per-process shared-library syscall API.
-- NYXOS-FILE id=syscall_lib kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing syscall component dependency: " .. name, 2)
        end
        return value
    end

    local LIBS = dependency("LIBS")
    local loadSharedLib = dependency("loadSharedLib")
    return function(proc, requireCap)
        if type(proc) ~= "table" then
            error("Syscall component requires a process record", 2)
        end
        return {
            require = function(name)
                local mod, err = loadSharedLib(name)
                if not mod then error(err, 2) end
                return mod
            end,
            tryRequire = loadSharedLib,
            list = function()
                local out = {}
                for k in pairs(LIBS.cache) do out[#out + 1] = k end
                table.sort(out)
                return out
            end,
            reload = function(name)
                requireCap("root")
                LIBS.cache[name] = nil
                return loadSharedLib(name)
            end,
        }

    end
end
