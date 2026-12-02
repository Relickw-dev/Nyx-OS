-- Named-lock ownership, waiter arbitration, and process cleanup.
-- NYXOS-FILE id=lock_manager kind=factory abi=2 build=nyxos-0.5.23

return function(ctx)
    if type(ctx) ~= "table" then error("Lock manager context must be a table", 2) end
    local ProcessCatalog = assert(ctx.ProcessCatalog, "Lock manager requires ProcessCatalog")
    local QuotaManager = assert(ctx.QuotaManager, "Lock manager requires QuotaManager")
    local TimerManager = assert(ctx.TimerManager, "Lock manager requires TimerManager")
    local TimeoutPolicy = assert(ctx.TimeoutPolicy, "Lock manager requires TimeoutPolicy")
    local enqueueInternal = assert(ctx.enqueueInternal, "Lock manager requires enqueueInternal")
    local klog = assert(ctx.klog, "Lock manager requires klog")

    local locks = {}
    local ownedByPid = {}
    local waitsByPid = {}

    local function validName(name)
        if type(name) ~= "string" or #name == 0 then
            return false, "Invalid lock name: expected a non-empty string"
        end
        if #name > 64 then return false, "Invalid lock name: maximum length is 64 bytes" end
        if name:find("%c") then return false, "Invalid lock name: control characters are not allowed" end
        return true
    end

    local function ownedSet(pid, create)
        local set = ownedByPid[pid]
        if not set and create then
            set = {}
            ownedByPid[pid] = set
        end
        return set
    end

    local function setOwned(pid, name, lease)
        local set = ownedSet(pid, true)
        set[name] = lease
    end

    local function clearOwned(pid, name)
        local set = ownedSet(pid, false)
        if not set then return end
        set[name] = nil
        if next(set) == nil then ownedByPid[pid] = nil end
    end

    local function removeWaiter(lock, pid)
        if not lock then return false end
        local removed = false
        for i = #lock.waiters, 1, -1 do
            if lock.waiters[i] == pid then
                table.remove(lock.waiters, i)
                removed = true
            end
        end
        return removed
    end

    local function releaseWaitLease(wait, reason)
        local lease = wait and wait.lease
        if not lease then return true end
        wait.lease = nil
        if not lease.active then return true end
        local released, releaseErr = QuotaManager.release(lease)
        if not released and lease.active then
            klog("WARN", "LOCK", tostring(reason or "Waiter quota release failed")
                .. ": " .. tostring(releaseErr))
        end
        return released, releaseErr
    end

    local function detachExpiredWait(proc, timerId)
        if type(proc) ~= "table" then return false end
        local wait = waitsByPid[proc.pid]
        if type(wait) ~= "table" or timerId == nil or wait.timerId ~= timerId
            or wait.phase ~= "waiting" then
            return false
        end

        local name = wait.name
        if type(name) ~= "string" then return false end
        local lock = locks[name]
        if lock and lock.owner == proc.pid then return false end
        if lock then
            removeWaiter(lock, proc.pid)
            if lock.owner == nil and #lock.waiters == 0 then locks[name] = nil end
        end

        waitsByPid[proc.pid] = nil
        releaseWaitLease(wait, "Could not release expired waiter quota for PID " .. tostring(proc.pid))
        return true
    end

    local function failWait(proc, wait, reason)
        if type(proc) ~= "table" or waitsByPid[proc.pid] ~= wait
            or type(wait) ~= "table" or wait.phase ~= "waiting" then
            return false
        end

        local name = wait.name
        local lock = type(name) == "string" and locks[name] or nil
        if lock then
            removeWaiter(lock, proc.pid)
            if lock.owner == nil and #lock.waiters == 0 then locks[name] = nil end
        end

        releaseWaitLease(wait, "Could not release invalid waiter quota for PID " .. tostring(proc.pid))
        wait.phase = "failed"
        wait.error = tostring(reason or "Lock wait state was invalidated")
        local wakeOK, wakeErr = enqueueInternal("__lock__", proc.pid)
        if not wakeOK then
            klog("WARN", "LOCK", string.format(
                "Could not wake PID %d after invalid lock wait: %s",
                proc.pid, tostring(wakeErr)))
        end
        return true
    end

    local function releaseInternal(name, ownerPid)
        local lock = locks[name]
        if not lock or lock.owner ~= ownerPid then
            return false, "Lock not held by caller"
        end

        clearOwned(ownerPid, name)
        if lock.ownerLease then
            local released, releaseErr = QuotaManager.release(lock.ownerLease)
            lock.ownerLease = nil
            if not released then
                klog("WARN", "LOCK", string.format(
                    "PID %d lock quota release failed for '%s': %s",
                    ownerPid, name, tostring(releaseErr)))
            end
        end

        local index = 1
        while index <= #lock.waiters do
            local nextPid = lock.waiters[index]
            local nextProc = ProcessCatalog.getActive(nextPid)
            if not nextProc or nextProc.state == "dead" then
                table.remove(lock.waiters, index)
                local wait = waitsByPid[nextPid]
                if wait then
                    releaseWaitLease(wait, "Could not release dead lock waiter quota")
                    waitsByPid[nextPid] = nil
                end
            else
                local wait = waitsByPid[nextPid]
                if type(wait) ~= "table" or wait.name ~= name or wait.phase ~= "waiting" then
                    table.remove(lock.waiters, index)
                    if type(wait) == "table" and waitsByPid[nextPid] == wait then
                        if wait.phase == "waiting" then
                            failWait(nextProc, wait,
                                "Lock wait queue does not match the process wait record")
                        elseif wait.phase ~= "granted" and wait.phase ~= "failed" then
                            releaseWaitLease(wait, "Could not release stale lock waiter quota")
                            waitsByPid[nextPid] = nil
                        end
                    end
                    klog("WARN", "LOCK", string.format(
                        "Discarded stale waiter PID %d without a matching wait record for '%s'",
                        nextPid, name))
                else
                    local timerId = wait.timerId
                    local timerExists = timerId ~= nil and TimerManager.has(nextProc, timerId)
                    if timerId ~= nil and not timerExists then
                        failWait(nextProc, wait, "Timed lock wait lost its timer resource")
                    elseif timerId ~= nil and TimerManager.getField(nextProc, timerId, "fired") == true then
                        local detached = detachExpiredWait(nextProc, timerId)
                        if not detached then
                            table.remove(lock.waiters, index)
                            klog("WARN", "LOCK", string.format(
                                "Removed stale waiter PID %d from lock '%s'", nextPid, name))
                        end
                    elseif nextProc.state == "stopped" then
                        index = index + 1
                    else
                        local waiterLease = wait.lease
                        if not waiterLease or not waiterLease.active then
                            failWait(nextProc, wait, "Lock waiter quota lease is no longer active")
                        else
                            table.remove(lock.waiters, index)
                            lock.owner = nextPid
                            lock.ownerLease = waiterLease
                            setOwned(nextPid, name, waiterLease)
                            wait.lease = nil
                            wait.phase = "granted"
                            local wakeOK, wakeErr = enqueueInternal("__lock__", nextPid)
                            if not wakeOK then
                                klog("WARN", "LOCK", string.format(
                                    "Could not queue committed handoff for PID %d on '%s': %s",
                                    nextPid, name, tostring(wakeErr)))
                            end
                            return true
                        end
                    end
                end
            end
        end

        if #lock.waiters == 0 then
            locks[name] = nil
        else
            lock.owner = nil
        end
        return true
    end

    local function acquire(proc, name, timeout)
        if type(proc) ~= "table" or type(proc.pid) ~= "number" then
            return false, "Lock acquisition requires a process record"
        end
        local nameOK, nameErr = validName(name)
        if not nameOK then return false, nameErr end

        local duration, hasTimeout, timeoutErr = TimeoutPolicy.normalize(timeout, nil, true)
        if timeoutErr ~= nil then return false, "Invalid lock timeout: " .. tostring(timeoutErr) end

        local lock = locks[name]
        if lock and lock.owner == proc.pid then return false, "Lock already held by self" end

        local quotaLease, quotaErr = QuotaManager.acquire(proc.quotaState, "locks", 1)
        if not quotaLease then return false, quotaErr or "Lock quota exceeded" end

        if not lock then
            locks[name] = { owner = proc.pid, ownerLease = quotaLease, waiters = {} }
            setOwned(proc.pid, name, quotaLease)
            return true
        end
        if lock.owner == nil then
            lock.owner = proc.pid
            lock.ownerLease = quotaLease
            setOwned(proc.pid, name, quotaLease)
            return true
        end

        if waitsByPid[proc.pid] then
            QuotaManager.release(quotaLease)
            return false, "Process already has a pending lock wait"
        end

        local timerId
        if hasTimeout then
            local timerOK, timerResult = pcall(TimerManager.start, proc, duration)
            if not timerOK then
                QuotaManager.release(quotaLease)
                return false, "Cannot start lock timeout: " .. tostring(timerResult)
            end
            timerId = timerResult
        end

        lock.waiters[#lock.waiters + 1] = proc.pid
        local wait = { name = name, timerId = timerId, lease = quotaLease, phase = "waiting" }
        waitsByPid[proc.pid] = wait

        while true do
            local eventName, eventParam = coroutine.yield(
                timerId and "__lock_or_timer__" or "__lock__")
            local currentLock = locks[name]
            if currentLock and currentLock.owner == proc.pid then
                if timerId then TimerManager.release(proc, timerId, "timer cancelled") end
                if waitsByPid[proc.pid] == wait then waitsByPid[proc.pid] = nil end
                return true
            end
            if wait.phase == "failed" then
                local failure = wait.error or "Lock wait was invalidated"
                if timerId then TimerManager.release(proc, timerId, "lock wait invalidated") end
                if waitsByPid[proc.pid] == wait then waitsByPid[proc.pid] = nil end
                return false, failure
            end
            local timerExists = timerId ~= nil and TimerManager.has(proc, timerId)
            local timerFired = (timerExists and TimerManager.getField(proc, timerId, "fired") == true)
                or (timerId ~= nil and eventName == "timer" and eventParam == timerId)
            if timerFired then
                if currentLock then
                    removeWaiter(currentLock, proc.pid)
                    if currentLock.owner == nil and #currentLock.waiters == 0 then
                        locks[name] = nil
                    end
                end
                TimerManager.release(proc, timerId, "timer fired")
                if waitsByPid[proc.pid] == wait then
                    waitsByPid[proc.pid] = nil
                    releaseWaitLease(wait, "Could not release timed-out lock waiter quota")
                end
                return false, "timeout"
            end
        end
    end

    local function release(proc, name)
        if type(proc) ~= "table" or type(proc.pid) ~= "number" then
            return false, "Lock release requires a process record"
        end
        local nameOK = validName(name)
        if not nameOK then return false, "Invalid lock name" end
        return releaseInternal(name, proc.pid)
    end

    local function cleanupWaiter(proc)
        if type(proc) ~= "table" then return false end
        local wait = waitsByPid[proc.pid]
        if type(wait) == "table" then
            if wait.phase == "waiting" then
                local lock = type(wait.name) == "string" and locks[wait.name] or nil
                if lock then
                    removeWaiter(lock, proc.pid)
                    if lock.owner == nil and #lock.waiters == 0 then locks[wait.name] = nil end
                end
                releaseWaitLease(wait, "Could not release process lock waiter quota")
            end
            waitsByPid[proc.pid] = nil
        end
        return true
    end

    local function releaseOwned(proc)
        if type(proc) ~= "table" then return false end
        local set = ownedSet(proc.pid, false)
        if not set then return true end
        local names = {}
        for name in pairs(set) do names[#names + 1] = name end
        for i = 1, #names do releaseInternal(names[i], proc.pid) end
        return true
    end

    local function onTimerObserved(proc, timerId)
        return detachExpiredWait(proc, timerId)
    end

    local function hasCommittedWake(proc, timerId)
        local wait = proc and waitsByPid[proc.pid]
        return type(wait) == "table" and wait.timerId == timerId
            and (wait.phase == "granted" or wait.phase == "failed")
    end

    local function onContinue(proc, queueExpiredProcessTimers)
        if type(proc) ~= "table" then return false end
        queueExpiredProcessTimers(proc)

        local wait = waitsByPid[proc.pid]
        if wait and (wait.phase == "granted" or wait.phase == "failed") then
            local wakeOK, wakeErr = enqueueInternal("__lock__", proc.pid)
            if not wakeOK then
                klog("WARN", "LOCK", string.format(
                    "Could not re-queue committed lock handoff for PID %d: %s",
                    proc.pid, tostring(wakeErr)))
            end
        end

        wait = waitsByPid[proc.pid]
        if wait and wait.phase == "waiting" then
            if wait.timerId ~= nil and not TimerManager.has(proc, wait.timerId) then
                failWait(proc, wait, "Timed lock wait lost its timer resource")
                wait = waitsByPid[proc.pid]
            end
        end
        if wait and wait.phase == "waiting" then
            local name = wait.name
            local lock = type(name) == "string" and locks[name] or nil
            local waiterIndex
            if lock then
                for i = 1, #lock.waiters do
                    if lock.waiters[i] == proc.pid then waiterIndex = i; break end
                end
            end

            if not lock then
                failWait(proc, wait, "Lock wait state is no longer available")
            elseif not waiterIndex then
                failWait(proc, wait, "Process is no longer present in the lock wait queue")
            elseif lock.owner == nil then
                local lease = wait.lease
                if lease and lease.active then
                    table.remove(lock.waiters, waiterIndex)
                    lock.owner = proc.pid
                    lock.ownerLease = lease
                    setOwned(proc.pid, name, lease)
                    wait.lease = nil
                    wait.phase = "granted"
                    local wakeOK, wakeErr = enqueueInternal("__lock__", proc.pid)
                    if not wakeOK then
                        klog("WARN", "LOCK", string.format(
                            "Could not queue resumed lock handoff for PID %d on '%s': %s",
                            proc.pid, name, tostring(wakeErr)))
                    end
                else
                    failWait(proc, wait, "Lock waiter quota lease is no longer active")
                end
            end
        end
        return true
    end

    local function snapshot()
        local out = {}
        for name, lock in pairs(locks) do
            out[#out + 1] = { name = name, owner = lock.owner, waiting = #lock.waiters }
        end
        table.sort(out, function(a, b) return a.name < b.name end)
        return out
    end

    return {
        acquire = acquire,
        release = release,
        releaseInternal = releaseInternal,
        cleanupWaiter = cleanupWaiter,
        releaseOwned = releaseOwned,
        onTimerObserved = onTimerObserved,
        hasCommittedWake = hasCommittedWake,
        onContinue = onContinue,
        snapshot = snapshot,
    }
end
