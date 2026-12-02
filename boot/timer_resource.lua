-- /boot/timer_resource.lua | Retry-safe timer resource cleanup
-- NYXOS-FILE id=timer_resource kind=factory abi=2 build=nyxos-0.5.23

return function(options)
    options = options or {}
    if type(options) ~= "table" then error("Timer resource options must be a table", 2) end
    if type(options.quotaManager) ~= "table"
        or type(options.quotaManager.release) ~= "function" then
        error("Timer resource requires a quota manager", 2)
    end
    if type(options.cancelTimer) ~= "function" then
        error("Timer resource requires cancelTimer", 2)
    end

    local quotaManager = options.quotaManager
    local cancelTimer = options.cancelTimer
    local Manager = {}

    function Manager.createCleanup(config)
        if type(config) ~= "table" then return nil, "Timer cleanup configuration must be a table" end
        if type(config.timerId) ~= "number" or config.timerId ~= config.timerId
            or config.timerId == math.huge or config.timerId == -math.huge then
            return nil, "Invalid timer identifier"
        end
        if type(config.timerMap) ~= "table" or type(config.ownerMap) ~= "table"
            or type(config.record) ~= "table" or type(config.quotaLease) ~= "table" then
            return nil, "Invalid timer cleanup state"
        end

        local timerId = config.timerId
        local timerMap = config.timerMap
        local ownerMap = config.ownerMap
        local record = config.record
        local quotaLease = config.quotaLease
        local cancellationComplete = false
        local quotaReleased = false
        local complete = false

        return function(reason)
            if complete then return true end

            if not cancellationComplete then
                if reason == "timer fired" or record.fired == true then
                    cancellationComplete = true
                else
                    local cancelOK, cancelResult, cancelDetail = pcall(cancelTimer, timerId)
                    if not cancelOK or cancelResult == false then
                        local owner = ownerMap[timerId]
                        if owner and owner.record == record
                            and owner.proc and owner.proc.state == "dead" then
                            owner.proc = nil
                        end
                        return false, "Cannot cancel host timer " .. tostring(timerId) .. ": "
                            .. tostring(cancelOK and (cancelDetail or "host refused cancellation")
                                or cancelResult)
                    end
                    cancellationComplete = true
                end
            end

            timerMap[timerId] = nil
            local owner = ownerMap[timerId]
            if owner and owner.record == record then ownerMap[timerId] = nil end

            if not quotaReleased then
                if quotaLease.active == false then
                    quotaReleased = true
                else
                    local released, releaseErr = quotaManager.release(quotaLease)
                    if not released then
                        if quotaLease.active == false then
                            quotaReleased = true
                        else
                            return false, "Cannot release timer quota: " .. tostring(releaseErr)
                        end
                    else
                        quotaReleased = true
                    end
                end
            end

            complete = cancellationComplete and quotaReleased
            if complete then return true end
            return false, "Timer cleanup is incomplete"
        end
    end

    return Manager
end
