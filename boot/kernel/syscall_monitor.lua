-- Per-process monitoring and diagnostics syscall API.
-- NYXOS-FILE id=syscall_monitor kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing syscall component dependency: " .. name, 2)
        end
        return value
    end

    local collectIpcDiagnostics = dependency("collectIpcDiagnostics")
    local collectResourceAudit = dependency("collectResourceAudit")
    local collectSystemMetrics = dependency("collectSystemMetrics")
    return function(proc, requireCap)
        if type(proc) ~= "table" then
            error("Syscall component requires a process record", 2)
        end
        return {
            snapshot = function()
                requireCap("monitor_read")
                return collectSystemMetrics()
            end,
            ipc = function()
                requireCap("monitor_read")
                return collectIpcDiagnostics()
            end,
            auditResources = function()
                requireCap("monitor_read")
                return collectResourceAudit()
            end,
        }

    end
end
