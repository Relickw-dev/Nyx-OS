-- Process exit, signal delivery, and coroutine resumption.
-- NYXOS-FILE id=process_runtime kind=factory abi=2 build=nyxos-0.5.23

return function(ctx)
    local ReadyQueue = ctx.ReadyQueue
    local SchedulerMetrics = assert(ctx.SchedulerMetrics, "Process runtime requires SchedulerMetrics")
    local ProcessCatalog = assert(ctx.ProcessCatalog, "Process runtime requires ProcessCatalog")
    local uptime = ctx.uptime
    local shallowCopy = ctx.shallowCopy
    local ResourceManager = ctx.ResourceManager
    local QuotaManager = ctx.QuotaManager
    local klog = ctx.klog
    local LockManager = assert(ctx.LockManager, "Process runtime requires LockManager")
    local IPCManager = assert(ctx.IPCManager, "Process runtime requires IPCManager")
    local RegistryManager = assert(ctx.RegistryManager, "Process runtime requires RegistryManager")
    local TimerManager = assert(ctx.TimerManager, "Process runtime requires TimerManager")
    local PIPES = ctx.PIPES
    local HAL = ctx.HAL
    local ipcPublish = ctx.ipcPublish
    local closePipeWriteRef = ctx.closePipeWriteRef
    local closePipeReadRef = ctx.closePipeReadRef
    local quotaKindsForFailedResources = ctx.quotaKindsForFailedResources
    local enqueueInternal = ctx.enqueueInternal
    local SIGNALS = ctx.SIGNALS
    local SIGNAL_NAMES = ctx.SIGNAL_NAMES
    local getCurrentProc = ctx.getCurrentProc
    local setCurrentProc = ctx.setCurrentProc
    local pipeAvailable = ctx.pipeAvailable
    local PIPE_MAX_BYTES = ctx.PIPE_MAX_BYTES
    local queueExpiredProcessTimers = ctx.queueExpiredProcessTimers
    local ipcDeliver = ctx.ipcDeliver
    local WatchdogPolicy = ctx.WatchdogPolicy
    local TIME_SLICE_TOKEN = ctx.TIME_SLICE_TOKEN

    local function recordExit(p, ok, exitCode, err)
        local cleanup = p.resourceCleanup or {}
        local cleanupKinds = {}
        for kind, count in pairs(cleanup.byKind or {}) do
            cleanupKinds[kind] = count
        end
        local rec = {
            pid = p.pid, ppid = p.ppid, name = p.name,
            ok = ok, code = exitCode, err = err, time = uptime(),
            resourceCleanup = {
                attempted = cleanup.attempted or 0,
                released = cleanup.released or 0,
                failed = cleanup.failed or 0,
                remaining = cleanup.remaining or 0,
                byKind = cleanupKinds,
                quotaBefore = shallowCopy(cleanup.quotaBefore or {}),
                quotaRemaining = shallowCopy(cleanup.quotaRemaining or {}),
                quotaLeasesRemaining = cleanup.quotaLeasesRemaining or 0,
            },
        }
        local stored, recordErr = ProcessCatalog.recordExit(rec)
        if not stored then
            klog("ERROR", "PROC", "Could not record exit for PID "
                .. tostring(p.pid) .. ": " .. tostring(recordErr))
        end
        return stored, recordErr
    end

    local function cleanupProcess(p, ok, err, exitCode)
        if p.state == "dead" then return end
        p.state = "dead"
        exitCode = exitCode or (ok and 0 or 1)
        p.exitOk = ok
        p.exitCode = exitCode
        p.exitErr = err
        ReadyQueue.cancel(p.pid)
        p.readyQueued = false
        p.readySince = nil
        p.pendingWakeups = {}
        p.queuedInternal = {}

        IPCManager.clearMailbox(p)

        TimerManager.clearOperationData(p)

        local resourcesBeforeCleanup = ResourceManager.snapshot(p.resources)
        local quotaBeforeCleanup = QuotaManager.snapshot(p.quotaState)
        local releasedResources, failedResources, failedResourcesByKind =
            ResourceManager.releaseAll(p.resources, "process exit")
        local resourcesAfterCleanup = ResourceManager.counts(p.resources)
        p.resourceCleanup = {
            attempted = resourcesBeforeCleanup.total,
            released = releasedResources,
            failed = failedResources,
            orphaned = failedResources,
            remaining = resourcesAfterCleanup.total,
            byKind = resourcesBeforeCleanup.byKind,
            quotaBefore = quotaBeforeCleanup.usage,
            quotaRemaining = QuotaManager.snapshot(p.quotaState).usage,
        }
        if failedResources > 0 then
            klog("WARN", "RESOURCE", string.format(
                "PID %d (%s): released %d resources, %d cleanup failures",
                p.pid, p.name, releasedResources, failedResources))
        end

        if p.waitingPipe then
            p.waitingPipe.waiters[p.pid] = nil
            p.waitingPipe = nil
        end

        if p.waitingPipeWrite then
            p.waitingPipeWrite.writeWaiters[p.pid] = nil
            p.waitingPipeWrite = nil
        end

        LockManager.cleanupWaiter(p)

        IPCManager.cleanupProcess(p)

        LockManager.releaseOwned(p)

        for devName, owner in pairs(HAL.claims) do
            if owner == p.pid then
                HAL.claims[devName] = nil
                klog("INFO", "HAL", "Auto-released claim on " .. devName .. " (PID " .. p.pid .. ")")
                ipcPublish(0, "hal.released", { name = devName, owner = p.pid, reason = "process_exit" })
            end
        end

        local ownedWrite = {}
        for pipe, refs in pairs(p.writePipes) do ownedWrite[#ownedWrite + 1] = { pipe = pipe, refs = refs } end
        for i = 1, #ownedWrite do
            for _ = 1, ownedWrite[i].refs do closePipeWriteRef(ownedWrite[i].pipe, p) end
        end

        local ownedRead = {}
        for pipe, refs in pairs(p.readPipes) do ownedRead[#ownedRead + 1] = { pipe = pipe, refs = refs } end
        for i = 1, #ownedRead do
            for _ = 1, ownedRead[i].refs do closePipeReadRef(ownedRead[i].pipe, p) end
        end

        RegistryManager.removeOwned(p.pid)

        QuotaManager.releaseAllLocal(p.quotaState,
            quotaKindsForFailedResources(failedResourcesByKind))
        local quotaRemaining = QuotaManager.snapshot(p.quotaState)
        if quotaRemaining.totalLeases > 0 then
            klog("WARN", "QUOTA", string.format(
                "PID %d retains %d deferred quota lease(s) after exit (pipe bytes may remain)",
                p.pid, quotaRemaining.totalLeases))
        end
        p.resourceCleanup.quotaRemaining = quotaRemaining.usage
        p.resourceCleanup.quotaLeasesRemaining = quotaRemaining.totalLeases

        if p.parentQuotaResourceId and p.parentQuotaRegistry then
            ResourceManager.release(p.parentQuotaRegistry, p.parentQuotaResourceId, "child process exit")
            p.parentQuotaResourceId = nil
        end

        ProcessCatalog.unregisterWaiter(p.pid)

        if not ok then
            klog("ERROR", "PROC", string.format("PID %d (%s) exited (%d): %s", p.pid, p.name, exitCode, tostring(err)))
        else
            klog("INFO", "PROC", string.format("PID %d (%s) exited (%d)", p.pid, p.name, exitCode))
        end

        recordExit(p, ok, exitCode, err)

        local waiters = ProcessCatalog.takeWaiters(p.pid)
        for i = 1, #waiters do
            enqueueInternal("__wait__", waiters[i])
        end

        ipcPublish(0, "proc.exit", {
            pid = p.pid, ppid = p.ppid, name = p.name,
            ok = ok, code = exitCode, err = err,
        })

        local removed, removeErr = ProcessCatalog.removeActive(p.pid, p)
        if not removed then
            klog("ERROR", "PROC", "Could not remove PID " .. tostring(p.pid)
                .. " from ProcessCatalog: " .. tostring(removeErr))
        end
        p.entryWrapper = nil
    end

    local function deliverSignal(target, sig, fromPid)
        if not target or target.state == "dead" then return false, "No such PID" end
        if target.pid == 1 and sig ~= SIGNALS.SIGCONT then
            return false, "Cannot signal PID 1"
        end

        local sigName = SIGNAL_NAMES[sig] or ("SIG" .. tostring(sig))

        if sig == SIGNALS.SIGKILL then
            if target == getCurrentProc() then
                coroutine.yield("__k_exit__", 128 + sig, "Killed (" .. sigName .. ")")
            end
            cleanupProcess(target, false, "Killed (" .. sigName .. ")", 128 + sig)
            return true
        elseif sig == SIGNALS.SIGSTOP then
            if target.state ~= "stopped" then
                target.prevState = (target.state == "running") and "waiting" or target.state
                target.state = "stopped"
                klog("INFO", "SIG", string.format("PID %d (%s) stopped by PID %d", target.pid, target.name, fromPid))
                if target == getCurrentProc() then
                    coroutine.yield("__sigstop__")
                end
            end
            return true
        elseif sig == SIGNALS.SIGCONT then
            if target.state == "stopped" then
                target.state = target.prevState or "waiting"
                target.prevState = nil
                klog("INFO", "SIG", string.format("PID %d (%s) resumed by PID %d", target.pid, target.name, fromPid))

                if target.state == "ready" then
                    enqueueInternal("__spawn__", target.pid)
                else
                    if target.filter == "__sigstop__" then
                        enqueueInternal("__sigstop__", target.pid)
                    end
                    if IPCManager.hasMessages(target) or IPCManager.hasTerminalRpcForCaller(target.pid) then
                        enqueueInternal("__ipc__", target.pid)
                    end
                    local waitTargetPid = ProcessCatalog.getWaitTarget(target.pid)
                    if waitTargetPid and ProcessCatalog.isResolved(waitTargetPid) then
                        enqueueInternal("__wait__", target.pid)
                    end
                    if target.waitingPipe then
                        local pipe = target.waitingPipe
                        if pipeAvailable(pipe) > 0 or pipe.closed or pipe.broken then
                            enqueueInternal("__pipe__", target.pid)
                        end
                    end
                    if target.waitingPipeWrite then
                        local pipe = target.waitingPipeWrite
                        if pipeAvailable(pipe) < PIPE_MAX_BYTES or pipe.closed or pipe.broken then
                            enqueueInternal("__pipe_write__", target.pid)
                        end
                    end
                    LockManager.onContinue(target, queueExpiredProcessTimers)
                end
            end
            return true
        elseif sig == SIGNALS.SIGINT or sig == SIGNALS.SIGTERM then
            if target.traps[sig] then
                ipcDeliver(target.pid, fromPid, "proc.signal", { signal = sig, name = sigName, from = fromPid })
                return true
            else
                if target == getCurrentProc() then
                    coroutine.yield("__k_exit__", 128 + sig, "Terminated by " .. sigName)
                end
                cleanupProcess(target, false, "Terminated by " .. sigName, 128 + sig)
                return true
            end
        end

        return false, "Unsupported signal: " .. tostring(sig)
    end

    local function resumeProcess(p, ...)
        if not p or p.state == "dead" or p.state == "stopped" then return end

        if p.readySince then
            local waitMs = math.max(0, (uptime() - p.readySince) * 1000)
            p.lastReadyWaitMs = waitMs
            p.totalReadyWaitMs = (p.totalReadyWaitMs or 0) + waitMs
            if waitMs > (p.maxReadyWaitMs or 0) then p.maxReadyWaitMs = waitMs end
            SchedulerMetrics.totalReadyWaitMs = SchedulerMetrics.totalReadyWaitMs + waitMs
            if waitMs > SchedulerMetrics.maxReadyWaitMs then SchedulerMetrics.maxReadyWaitMs = waitMs end
            p.readySince = nil
        end

        if p.waitingPipe then
            p.waitingPipe.waiters[p.pid] = nil
            p.waitingPipe = nil
        end
        if p.waitingPipeWrite then
            p.waitingPipeWrite.writeWaiters[p.pid] = nil
            p.waitingPipeWrite = nil
        end

        p.state = "running"

        local prevProc = getCurrentProc()
        setCurrentProc(p)
        WatchdogPolicy.beginSlice(p)
        local t0 = uptime()
        local ok, res, extra, extra2 = coroutine.resume(p.co, ...)
        local now = uptime()
        local dt = math.max(0, (now - t0) * 1000)
        setCurrentProc(prevProc)

        p.cpuMs = p.cpuMs + dt
        p.resumes = p.resumes + 1
        p.lastSliceMs = dt
        if dt > p.maxSliceMs then p.maxSliceMs = dt end
        SchedulerMetrics.totalResumes = SchedulerMetrics.totalResumes + 1
        SchedulerMetrics.totalCpuMs = SchedulerMetrics.totalCpuMs + dt

        local watchdogResult = WatchdogPolicy.finishSlice(p, {
            nowSeconds = now,
            elapsedMs = dt,
            result = res,
            timeSliceToken = TIME_SLICE_TOKEN,
        })
        if watchdogResult.warned then
            klog("WARN", "WATCH", string.format(
                "PID %d (%s) overrun=%s deferredHooks=%d slice=%dms (warn #%d)",
                p.pid, p.name, tostring(watchdogResult.reason),
                watchdogResult.deferredHooks or 0, dt, watchdogResult.warnings or p.hogWarnings))
            if watchdogResult.demoted then
                klog("WARN", "SCHED", string.format("Demoted PID %d (%s) to IDLE", p.pid, p.name))
            end
        end

        if not ok then
            cleanupProcess(p, false, res, 1)
        elseif res == "__k_exit__" then
            local code = tonumber(extra) or 0
            local reason = (type(extra2) == "string") and extra2 or (code == 0 and nil or ("exit " .. code))
            cleanupProcess(p, code == 0, reason, code)
        elseif coroutine.status(p.co) == "dead" then
            local code = (type(res) == "number") and res or 0
            cleanupProcess(p, code == 0, nil, code)
        else
            local wasStopped = (p.state == "stopped")
            if not wasStopped then
                p.state = "waiting"
            end
            p.filter = nil
            p.filterSet = nil

            if res == TIME_SLICE_TOKEN then
                p.filter = "__timeslice__"
                enqueueInternal("__timeslice__", p.pid)
            elseif res == "__pipe__" or res == "__pipe_or_timer__" then
                if type(extra) == "table" and PIPES.valid[extra] then
                    extra.waiters[p.pid] = true
                    p.waitingPipe = extra
                    p.filter = res
                else
                    cleanupProcess(p, false, "Security violation: forged pipe yield", 1)
                    return
                end
            elseif res == "__pipe_write__" then
                if type(extra) == "table" and PIPES.valid[extra] then
                    extra.writeWaiters[p.pid] = true
                    p.waitingPipeWrite = extra
                    p.filter = res
                else
                    cleanupProcess(p, false, "Security violation: forged pipe yield", 1)
                    return
                end
            elseif type(res) == "table" then
                local set = {}
                local k, v = next(res)
                local count = 0
                while k ~= nil and count < 64 do
                    if type(k) == "number" and type(v) == "string" then
                        set[v] = true
                    elseif type(k) == "string" and v == true then
                        set[k] = true
                    end
                    count = count + 1
                    k, v = next(res, k)
                end
                p.filterSet = set
            elseif type(res) == "string" or res == nil then
                p.filter = res
            else
                cleanupProcess(p, false, "Invalid yield filter type: " .. type(res), 1)
            end
            if p.state == "waiting" then queueExpiredProcessTimers(p) end
        end
    end


    return {
        recordExit = recordExit,
        cleanupProcess = cleanupProcess,
        deliverSignal = deliverSignal,
        resumeProcess = resumeProcess,
    }
end
