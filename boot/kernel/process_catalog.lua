-- Process identity, active membership, exit history, and process-wait graph.
-- NYXOS-FILE id=process_catalog kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    if type(ctx) ~= "table" then error("Process catalog context must be a table", 2) end

    local exitHistoryCapacity = ctx.exitHistoryCapacity
    if type(exitHistoryCapacity) ~= "number" or exitHistoryCapacity < 1
        or exitHistoryCapacity % 1 ~= 0 or exitHistoryCapacity == math.huge then
        error("Process catalog requires a positive integer exit-history capacity", 2)
    end

    local nextPid = 1
    local pendingPidReservations = {}
    local activeByPid = {}
    local activeOrder = {}
    local activeIndexByPid = {}

    local exitByPid = {}
    local exitOrder = {}
    local nextExitSequence = 1

    local waitersByTarget = {}
    local waitTargetByWaiter = {}

    local function isPositiveInteger(value)
        return type(value) == "number"
            and value >= 1
            and value % 1 == 0
            and value < math.huge
    end

    local function copyMap(source)
        local out = {}
        if type(source) == "table" then
            for key, value in pairs(source) do out[key] = value end
        end
        return out
    end

    local function copyCleanupSummary(summary)
        if type(summary) ~= "table" then return nil end
        return {
            attempted = summary.attempted or 0,
            released = summary.released or 0,
            failed = summary.failed or 0,
            remaining = summary.remaining or 0,
            byKind = copyMap(summary.byKind),
            quotaBefore = copyMap(summary.quotaBefore),
            quotaRemaining = copyMap(summary.quotaRemaining),
            quotaLeasesRemaining = summary.quotaLeasesRemaining or 0,
        }
    end

    local function copyExitRecord(record)
        if type(record) ~= "table" then return nil end
        return {
            pid = record.pid,
            ppid = record.ppid,
            name = record.name,
            ok = record.ok,
            code = record.code,
            err = record.err,
            time = record.time,
            sequence = record.sequence,
            resourceCleanup = copyCleanupSummary(record.resourceCleanup),
        }
    end

    local function peekNextPid()
        return nextPid
    end

    local function commitNextPid(expectedPid)
        if not isPositiveInteger(expectedPid) or expectedPid ~= nextPid then
            return false, "PID allocation sequence changed"
        end
        local following = nextPid + 1
        if following <= nextPid then
            return false, "PID space exhausted"
        end
        pendingPidReservations[expectedPid] = true
        nextPid = following
        return true
    end

    local function abandonPid(pid)
        if not isPositiveInteger(pid) or pendingPidReservations[pid] ~= true then
            return false
        end
        pendingPidReservations[pid] = nil
        return true
    end

    local function getActive(pid)
        if not isPositiveInteger(pid) then return nil end
        return activeByPid[pid]
    end

    local function isActive(pid, expectedProcess)
        local process = getActive(pid)
        if expectedProcess ~= nil then return process == expectedProcess end
        return process ~= nil
    end

    local function addActive(process)
        if type(process) ~= "table" or not isPositiveInteger(process.pid) then
            return false, "Invalid process record"
        end
        local pid = process.pid
        if pendingPidReservations[pid] ~= true then
            return false, "PID has no pending allocation reservation"
        end
        if pid >= nextPid then return false, "PID has not been committed" end
        if activeByPid[pid] ~= nil then return false, "PID is already active" end
        if exitByPid[pid] ~= nil then return false, "PID already has an exit record" end
        if process.state == "dead" then return false, "Cannot publish a dead process" end

        pendingPidReservations[pid] = nil
        activeByPid[pid] = process
        activeOrder[#activeOrder + 1] = pid
        activeIndexByPid[pid] = #activeOrder
        return true
    end

    local function removeActive(pid, expectedProcess)
        if not isPositiveInteger(pid) then return false, "Invalid PID" end
        local current = activeByPid[pid]
        if current == nil then return false, "PID is not active" end
        if expectedProcess ~= nil and current ~= expectedProcess then
            return false, "Active process identity changed"
        end

        local index = activeIndexByPid[pid]
        if type(index) ~= "number" or activeOrder[index] ~= pid then

            return false, "Process catalog active-order index is inconsistent"
        end

        table.remove(activeOrder, index)
        activeByPid[pid] = nil
        activeIndexByPid[pid] = nil
        for i = index, #activeOrder do
            activeIndexByPid[activeOrder[i]] = i
        end
        return true, current
    end

    local function listActive()
        local out = {}
        for i = 1, #activeOrder do
            local process = activeByPid[activeOrder[i]]
            if process ~= nil then out[#out + 1] = process end
        end
        return out
    end

    local function countActive()
        return #activeOrder
    end

    local function recordExit(record)
        if type(record) ~= "table" or not isPositiveInteger(record.pid) then
            return nil, "Invalid process exit record"
        end
        if exitByPid[record.pid] ~= nil then
            return nil, "Process exit was already recorded"
        end
        local activeProcess = activeByPid[record.pid]
        if not activeProcess then
            return nil, "Cannot record exit for an inactive PID"
        end
        if activeProcess.state ~= "dead" then
            return nil, "Process must be marked dead before recording exit"
        end
        if type(record.ok) ~= "boolean" then
            return nil, "Process exit record requires a boolean result"
        end
        if type(record.code) ~= "number" or record.code ~= record.code
            or record.code == math.huge or record.code == -math.huge then
            return nil, "Process exit record requires a finite exit code"
        end
        if type(record.time) ~= "number" or record.time ~= record.time
            or record.time == math.huge or record.time == -math.huge then
            return nil, "Process exit record requires a finite timestamp"
        end
        if nextExitSequence + 1 <= nextExitSequence then
            return nil, "Process exit sequence exhausted"
        end

        local stored = copyExitRecord(record)
        stored.sequence = nextExitSequence
        nextExitSequence = nextExitSequence + 1
        exitByPid[stored.pid] = stored
        exitOrder[#exitOrder + 1] = stored.pid

        while #exitOrder > exitHistoryCapacity do
            local oldestPid = table.remove(exitOrder, 1)
            exitByPid[oldestPid] = nil
        end

        return copyExitRecord(stored)
    end

    local function getExitRecord(pid)
        if not isPositiveInteger(pid) then return nil end
        return copyExitRecord(exitByPid[pid])
    end

    local function hasExitRecord(pid)
        return isPositiveInteger(pid) and exitByPid[pid] ~= nil or false
    end

    local function getExitHistorySnapshot()
        local out = {}
        for i = 1, #exitOrder do
            local record = exitByPid[exitOrder[i]]
            if record then out[#out + 1] = copyExitRecord(record) end
        end
        return out
    end

    local function getExitHistoryCapacity()
        return exitHistoryCapacity
    end

    local function getExitSequenceBoundary()
        return nextExitSequence - 1
    end

    local function isKnown(pid)
        return getActive(pid) ~= nil or hasExitRecord(pid)
    end

    local function isResolved(pid)
        return hasExitRecord(pid) or getActive(pid) == nil
    end

    local function registerWaiter(targetPid, waiterPid)
        if not isPositiveInteger(targetPid) or not isPositiveInteger(waiterPid) then
            return false, "Invalid process waiter identity"
        end
        local target = activeByPid[targetPid]
        if not target or target.state == "dead" then
            return false, "Wait target is not active"
        end
        local waiter = activeByPid[waiterPid]
        if not waiter or waiter.state == "dead" then
            return false, "Waiter process is not active"
        end
        if waitTargetByWaiter[waiterPid] ~= nil then
            return false, "Process is already waiting for another PID"
        end

        local set = waitersByTarget[targetPid]
        if not set then
            set = {}
            waitersByTarget[targetPid] = set
        end
        set[waiterPid] = true
        waitTargetByWaiter[waiterPid] = targetPid
        return true
    end

    local function unregisterWaiter(waiterPid, expectedTargetPid)
        if not isPositiveInteger(waiterPid) then return false end
        local targetPid = waitTargetByWaiter[waiterPid]
        if targetPid == nil then return false end
        if expectedTargetPid ~= nil and expectedTargetPid ~= targetPid then return false end

        waitTargetByWaiter[waiterPid] = nil
        local set = waitersByTarget[targetPid]
        if set then
            set[waiterPid] = nil
            if next(set) == nil then waitersByTarget[targetPid] = nil end
        end
        return true, targetPid
    end

    local function getWaitTarget(waiterPid)
        if not isPositiveInteger(waiterPid) then return nil end
        return waitTargetByWaiter[waiterPid]
    end

    local function takeWaiters(targetPid)
        if not isPositiveInteger(targetPid) then return {} end
        local set = waitersByTarget[targetPid]
        if not set then return {} end
        waitersByTarget[targetPid] = nil
        local out = {}
        for waiterPid in pairs(set) do
            if waitTargetByWaiter[waiterPid] == targetPid then
                out[#out + 1] = waiterPid
            end
        end
        return out
    end

    return {
        peekNextPid = peekNextPid,
        commitNextPid = commitNextPid,
        abandonPid = abandonPid,
        getActive = getActive,
        isActive = isActive,
        addActive = addActive,
        removeActive = removeActive,
        listActive = listActive,
        countActive = countActive,
        recordExit = recordExit,
        getExitRecord = getExitRecord,
        hasExitRecord = hasExitRecord,
        getExitHistorySnapshot = getExitHistorySnapshot,
        getExitHistoryCapacity = getExitHistoryCapacity,
        getExitSequenceBoundary = getExitSequenceBoundary,
        isKnown = isKnown,
        isResolved = isResolved,
        registerWaiter = registerWaiter,
        unregisterWaiter = unregisterWaiter,
        getWaitTarget = getWaitTarget,
        takeWaiters = takeWaiters,
    }
end
