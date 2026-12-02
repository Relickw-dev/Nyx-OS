-- Per-process time, logging, and power-management syscall API.
-- NYXOS-FILE id=syscall_system kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing syscall component dependency: " .. name, 2)
        end
        return value
    end

    local MonotonicClock = dependency("MonotonicClock")
    local host = dependency("host")
    local klog = dependency("klog")
    local klogBuf = dependency("klogBuf")
    local setPowerState = dependency("setPowerState")
    local shallowCopy = dependency("shallowCopy")
    local uptime = dependency("uptime")
    return function(proc, requireCap)
        if type(proc) ~= "table" then
            error("Syscall component requires a process record", 2)
        end
        local timeApi = {
            uptime = uptime,
            monotonic = uptime,
            epoch  = function(arg) return host.os.epoch(arg or "utc") end,
            clock  = host.os.clock,
            date   = host.os.date,
            diagnostics = MonotonicClock.diagnostics,
        }

        local logApi = {
            info = function(tag, msg) klog("INFO", tag or proc.name, msg) end,
            warn = function(tag, msg) klog("WARN", tag or proc.name, msg) end,
            err  = function(tag, msg) klog("ERROR", tag or proc.name, msg) end,
            read = function()
                requireCap("log_read")
                return shallowCopy(klogBuf)
            end,
        }
        local powerApi = {
            reboot = function()
                requireCap("power")
                setPowerState("reboot")
                host.os.queueEvent("__k_power")
            end,
            shutdown = function()
                requireCap("power")
                setPowerState("shutdown")
                host.os.queueEvent("__k_power")
            end,
        }
        return { time = timeApi, log = logApi, power = powerApi }

    end
end
