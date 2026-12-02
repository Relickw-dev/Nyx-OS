-- Process-owned host timer lifecycle.
-- NYXOS-FILE id=timer_manager kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    if type(ctx) ~= "table" then error("Timer manager context must be a table", 2) end

    local hostOS = assert(ctx.hostOS, "Timer manager requires hostOS")
    local QuotaManager = assert(ctx.QuotaManager, "Timer manager requires QuotaManager")
    local ResourceManager = assert(ctx.ResourceManager, "Timer manager requires ResourceManager")
    local TimerResource = assert(ctx.TimerResource, "Timer manager requires TimerResource")
    local TimeoutPolicy = assert(ctx.TimeoutPolicy, "Timer manager requires TimeoutPolicy")
    local klog = assert(ctx.klog, "Timer manager requires klog")

    if type(hostOS.startTimer) ~= "function" or type(hostOS.cancelTimer) ~= "function" then
        error("Timer manager requires host startTimer/cancelTimer", 2)
    end

    local owners = {}
    local recordsByPid = {}
    local OPERATION_FIELDS = {
        rpcManaged = true,
        rpcRequestId = true,
        pipeRead = true,
        pipeSnapshot = true,
        wakeQueued = true,
    }

    local function validProcess(proc)
        return type(proc) == "table" and type(proc.pid) == "number"
            and proc.pid > 0 and proc.pid % 1 == 0
            and type(proc.resources) == "table" and type(proc.quotaState) == "table"
    end

    local function mapFor(proc, create)
        if not validProcess(proc) then return nil end
        local map = recordsByPid[proc.pid]
        if not map and create then
            map = {}
            recordsByPid[proc.pid] = map
        end
        return map
    end

    local function pruneMap(pid, map)
        if map and next(map) == nil and recordsByPid[pid] == map then
            recordsByPid[pid] = nil
        end
    end

    local function cleanupWrapper(pid, map, cleanup)
        return function(reason)
            local ok, detail = cleanup(reason)
            if ok then pruneMap(pid, map) end
            return ok, detail
        end
    end

    local function copyRecord(record)
        if type(record) ~= "table" then return nil end
        return {
            id = record.id,
            fired = record.fired == true,
            wakeQueued = record.wakeQueued == true,
            rpcManaged = record.rpcManaged == true,
            rpcRequestId = record.rpcRequestId,
            messageIdBoundary = record.messageIdBoundary,
            exitSequenceBoundary = record.exitSequenceBoundary,
            pipeRead = record.pipeRead,
            pipeSnapshot = record.pipeSnapshot and {
                pipe = record.pipeSnapshot.pipe,
                totalWritten = record.pipeSnapshot.totalWritten,
                closed = record.pipeSnapshot.closed == true,
                broken = record.pipeSnapshot.broken == true,
            } or nil,
        }
    end

    local function start(proc, seconds)
        if not validProcess(proc) then
            error("Tracked timer requires a live process record", 3)
        end

        local duration, hasTimeout, timeoutErr = TimeoutPolicy.normalize(seconds, nil, false)
        if not hasTimeout or timeoutErr ~= nil then
            error("Invalid timer duration: " .. tostring(timeoutErr or "missing duration"), 3)
        end

        local quotaLease, quotaErr = QuotaManager.acquire(proc.quotaState, "timers", 1)
        if not quotaLease then
            error("Resource quota exceeded: " .. tostring(quotaErr), 3)
        end

        local timerOK, timerId = pcall(hostOS.startTimer, duration)
        if not timerOK or type(timerId) ~= "number" or timerId ~= timerId
            or timerId == math.huge or timerId == -math.huge then
            QuotaManager.release(quotaLease)
            error("Cannot start host timer: " .. tostring(timerId), 3)
        end
        if owners[timerId] then
            QuotaManager.release(quotaLease)
            error("Host timer identifier is already owned", 3)
        end

        local timerMap = mapFor(proc, true)
        local record = {
            id = timerId,
            resourceId = nil,
            fired = false,
            wakeQueued = false,
        }
        local cleanup, cleanupErr = TimerResource.createCleanup({
            timerId = timerId,
            timerMap = timerMap,
            ownerMap = owners,
            record = record,
            quotaLease = quotaLease,
        })

        if not cleanup then
            local cancellationComplete = false
            local quotaReleased = false
            local function fallbackCleanup(reason)
                if not cancellationComplete then
                    if reason == "timer fired" or record.fired == true then
                        cancellationComplete = true
                    else
                        local cancelOK, cancelResult, cancelDetail = pcall(hostOS.cancelTimer, timerId)
                        if not cancelOK or cancelResult == false then
                            return false, "Cannot cancel untracked timer: "
                                .. tostring(cancelOK and (cancelDetail or "host refused cancellation")
                                    or cancelResult)
                        end
                        cancellationComplete = true
                    end
                end
                timerMap[timerId] = nil
                local owner = owners[timerId]
                if owner and owner.record == record then owners[timerId] = nil end
                if not quotaReleased then
                    if quotaLease.active then
                        local released, releaseErr = QuotaManager.release(quotaLease)
                        if not released and quotaLease.active then
                            return false, "Cannot release untracked timer quota: " .. tostring(releaseErr)
                        end
                    end
                    quotaReleased = true
                end
                pruneMap(proc.pid, timerMap)
                return true
            end

            timerMap[timerId] = record
            owners[timerId] = { proc = nil, record = record }
            local cleanupOK, cleanupResult, cleanupDetail = pcall(fallbackCleanup, "timer setup failed")
            if not cleanupOK or cleanupResult == false then
                local orphanId, orphanErr = ResourceManager.registerOrphan(
                    "timer", fallbackCleanup, "timer:" .. tostring(timerId),
                    { pid = proc.pid, name = proc.name })
                klog("ERROR", "RESOURCE", "Timer cleanup setup failed for PID "
                    .. tostring(proc.pid) .. " (" .. tostring(timerId) .. ")"
                    .. (orphanId and ("; orphan=" .. tostring(orphanId)) or "")
                    .. (orphanErr and ("; orphan registration failed: " .. tostring(orphanErr)) or "")
                    .. ": " .. tostring(not cleanupOK and cleanupResult
                        or cleanupDetail or "cleanup returned false"))
            end
            error("Cannot create timer resource cleanup: " .. tostring(cleanupErr), 3)
        end

        cleanup = cleanupWrapper(proc.pid, timerMap, cleanup)
        timerMap[timerId] = record
        owners[timerId] = { proc = proc, record = record }
        local resourceId, registerErr = ResourceManager.register(
            proc.resources, "timer", cleanup, "timer:" .. tostring(timerId))

        if not resourceId then
            local owner = owners[timerId]
            if owner and owner.record == record then owner.proc = nil end
            local cleanupOK, cleanupResult, cleanupDetail = pcall(cleanup, "timer registration failed")
            if not cleanupOK or cleanupResult == false then
                local orphanId, orphanErr = ResourceManager.registerOrphan(
                    "timer", cleanup, "timer:" .. tostring(timerId),
                    { pid = proc.pid, name = proc.name })
                klog("ERROR", "RESOURCE", "Timer registration cleanup failed for PID "
                    .. tostring(proc.pid) .. " (" .. tostring(timerId) .. ")"
                    .. (orphanId and ("; orphan=" .. tostring(orphanId)) or "")
                    .. (orphanErr and ("; orphan registration failed: " .. tostring(orphanErr)) or "")
                    .. ": " .. tostring(cleanupOK and cleanupDetail or cleanupResult))
            end
            error("Cannot register timer resource: " .. tostring(registerErr), 3)
        end

        record.resourceId = resourceId
        return timerId
    end

    local function has(proc, timerId)
        local map = mapFor(proc, false)
        return map ~= nil and map[timerId] ~= nil
    end

    local function getRecord(proc, timerId)
        local map = mapFor(proc, false)
        return map and copyRecord(map[timerId]) or nil
    end

    local function getField(proc, timerId, field)
        local map = mapFor(proc, false)
        local record = map and map[timerId] or nil
        if not record then return nil end
        if field == "pipeSnapshot" then
            local snapshot = record.pipeSnapshot
            return snapshot and {
                pipe = snapshot.pipe,
                totalWritten = snapshot.totalWritten,
                closed = snapshot.closed == true,
                broken = snapshot.broken == true,
            } or nil
        end
        if field == "fired" or field == "wakeQueued" or field == "rpcManaged"
            or field == "rpcRequestId" or field == "messageIdBoundary"
            or field == "exitSequenceBoundary" or field == "pipeRead" then
            return record[field]
        end
        return nil
    end

    local function setField(proc, timerId, field, value)
        if not OPERATION_FIELDS[field] then return false, "Unsupported timer metadata field" end
        local map = mapFor(proc, false)
        local record = map and map[timerId] or nil
        if not record then return false, "Tracked timer not found" end
        if field == "rpcManaged" or field == "wakeQueued" then
            if type(value) ~= "boolean" then return false, "Timer flag must be boolean" end
        elseif field == "rpcRequestId" then
            if value ~= nil and (type(value) ~= "number" or value < 1 or value % 1 ~= 0) then
                return false, "Invalid RPC request ID"
            end
        elseif field == "pipeRead" then
            if value ~= nil and type(value) ~= "table" then return false, "Invalid pipe binding" end
        elseif field == "pipeSnapshot" then
            if value ~= nil then
                if type(value) ~= "table" or type(value.pipe) ~= "table"
                    or type(value.totalWritten) ~= "number" then
                    return false, "Invalid pipe timer snapshot"
                end
                value = {
                    pipe = value.pipe,
                    totalWritten = value.totalWritten,
                    closed = value.closed == true,
                    broken = value.broken == true,
                }
            end
        end
        record[field] = value
        return true
    end

    local function markWakeQueued(proc, timerId, value)
        return setField(proc, timerId, "wakeQueued", value == true)
    end

    local function release(proc, timerId, reason)
        local map = mapFor(proc, false)
        local record = map and map[timerId] or nil
        if not record then return false end
        return ResourceManager.release(proc.resources, record.resourceId, reason or "timer cancelled")
    end

    local function observeExpiry(timerId, messageIdBoundary, exitSequenceBoundary)
        local owner = owners[timerId]
        if not owner or type(owner.record) ~= "table" then return nil end
        local record = owner.record
        record.fired = true
        record.wakeQueued = false
        record.messageIdBoundary = messageIdBoundary
        record.exitSequenceBoundary = exitSequenceBoundary
        return {
            proc = owner.proc,
            id = timerId,
            rpcManaged = record.rpcManaged == true,
            rpcRequestId = record.rpcRequestId,
            pipeRead = record.pipeRead,
        }
    end

    local function getOwnerProcess(timerId)
        local owner = owners[timerId]
        return owner and owner.proc or nil
    end

    local function detachDeadOwner(timerId, expectedProc)
        local owner = owners[timerId]
        if not owner then return false end
        if expectedProc ~= nil and owner.proc ~= expectedProc then return false end
        if owner.proc and owner.proc.state ~= "dead" then return false end
        owner.proc = nil
        return true
    end

    local function list(proc)
        local map = mapFor(proc, false)
        local out = {}
        if not map then return out end
        for timerId, record in pairs(map) do
            out[#out + 1] = {
                id = timerId,
                fired = record.fired == true,
                wakeQueued = record.wakeQueued == true,
                rpcManaged = record.rpcManaged == true,
            }
        end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end

    local function clearOperationData(proc)
        local map = mapFor(proc, false)
        if not map then return false end
        for _, record in pairs(map) do
            record.pipeRead = nil
            record.pipeSnapshot = nil
        end
        return true
    end

    local function snapshot()
        local out = { active = 0, detached = 0, fired = 0 }
        for _, owner in pairs(owners) do
            out.active = out.active + 1
            if not owner.proc then out.detached = out.detached + 1 end
            if owner.record and owner.record.fired then out.fired = out.fired + 1 end
        end
        return out
    end

    return {
        start = start,
        release = release,
        has = has,
        getRecord = getRecord,
        getField = getField,
        setField = setField,
        markWakeQueued = markWakeQueued,
        observeExpiry = observeExpiry,
        getOwnerProcess = getOwnerProcess,
        detachDeadOwner = detachDeadOwner,
        list = list,
        clearOperationData = clearOperationData,
        snapshot = snapshot,
    }
end
