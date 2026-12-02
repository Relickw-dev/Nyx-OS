-- Per-process named-lock syscall adapter. Lock state and handoff policy are
-- NYXOS-FILE id=syscall_lock kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    if type(ctx) ~= "table" or type(ctx.LockManager) ~= "table" then
        error("Lock syscall requires LockManager", 2)
    end
    local LockManager = ctx.LockManager

    return function(proc)
        if type(proc) ~= "table" or type(proc.pid) ~= "number" then
            error("Lock syscall requires a process record", 2)
        end

        return {
            acquire = function(name, timeout)
                return LockManager.acquire(proc, name, timeout)
            end,
            release = function(name)
                return LockManager.release(proc, name)
            end,
            list = function()
                return LockManager.snapshot()
            end,
        }
    end
end
