-- Per-process process-control syscall API.
-- NYXOS-FILE id=syscall_proc kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing process syscall dependency: " .. name, 2)
        end
        return value
    end

    local CapabilityPolicy = dependency("CapabilityPolicy")
    local PRIORITY = dependency("PRIORITY")
    local PRIORITY_NAMES = dependency("PRIORITY_NAMES")
    local QuotaManager = dependency("QuotaManager")
    local ReadyQueue = dependency("ReadyQueue")
    local ResourceManager = dependency("ResourceManager")
    local ProcessCatalog = dependency("ProcessCatalog")
    local TimeoutPolicy = dependency("TimeoutPolicy")
    local TimerManager = dependency("TimerManager")
    local SIGNALS = dependency("SIGNALS")
    local deliverSignal = dependency("deliverSignal")
    local getCurrentProc = dependency("getCurrentProc")
    local getVFS = dependency("getVFS")
    local klog = dependency("klog")
    local releaseTrackedTimer = dependency("releaseTrackedTimer")
    local shallowCopy = dependency("shallowCopy")
    local spawnProcess = dependency("spawnProcess")
    local startTrackedTimer = dependency("startTrackedTimer")
    local uptime = dependency("uptime")

    return function(proc, hasCap, requireCap)
        if type(proc) ~= "table" then
            error("Process syscall builder requires a process record", 2)
        end
        if type(hasCap) ~= "function" then
            error("Process syscall builder requires a capability checker", 2)
        end
        if type(requireCap) ~= "function" then
            error("Process syscall builder requires a capability guard", 2)
        end
        return {
            self = function()
                return {
                    pid = proc.pid, ppid = proc.ppid, name = proc.name,
                    serviceName = proc.serviceName,
                    cwd = proc.cwd, tty = proc.tty, priority = proc.priority,
                }
            end,
            watchdogMode = function()
                return proc.watchdogHooked and "instruction-hook" or "cooperative-only"
            end,
            resourceStats = function()
                return ResourceManager.snapshot(proc.resources)
            end,
            quotaStats = function()
                return QuotaManager.snapshot(proc.quotaState)
            end,
            currentPid = function()
                local caller = getCurrentProc()
                return caller and caller.pid or proc.pid
            end,
            currentTty = function()
                local caller = getCurrentProc()
                return caller and caller.tty or proc.tty
            end,
            isAlive = function(targetPid)
                local target = ProcessCatalog.getActive(targetPid)
                return target ~= nil and target.state ~= "dead"
            end,
            isDirectChild = function(targetPid, ttyId)
                local caller = getCurrentProc()
                if not caller then return false, "No active process context" end
                if type(targetPid) ~= "number" or targetPid % 1 ~= 0 or targetPid < 1 then
                    return false, "Invalid child PID"
                end
                if type(ttyId) ~= "number" or ttyId % 1 ~= 0 or ttyId < 1 or ttyId > 4 then
                    return false, "Invalid TTY id"
                end
                if caller.tty ~= ttyId then
                    return false, "Child TTY does not match caller TTY"
                end
                local target = ProcessCatalog.getActive(targetPid)
                if not target or target.state == "dead" then return false end
                return target.ppid == caller.pid and target.tty == ttyId
            end,
            hasCap = function(targetPid, cap)
                local target = ProcessCatalog.getActive(targetPid)
                if not target then return false end
                if not (hasCap("root") or target.pid == proc.pid) then
                    return false, "Permission denied"
                end
                return CapabilityPolicy.has(target.caps, cap)
            end,
            getCwd = function() return proc.cwd end,
            setCwd = function(path)
                if type(path) ~= "string" then
                    return false, "Working directory path must be a string"
                end
                if #path > 1024 or path:find("[%c%z]") then
                    return false, "Working directory path exceeds the 1024-byte limit or contains control bytes"
                end
                local vfs = getVFS()
                local resolved = vfs.resolve(path, proc.cwd)
                if not vfs.isDir(resolved) then return false, "Not a directory: " .. resolved end
                proc.cwd = resolved
                return true, resolved
            end,
            exit = function(code)
                coroutine.yield("__k_exit__", tonumber(code) or 0)
            end,
            trap = function(sig, enabled)
                if sig == SIGNALS.SIGKILL or sig == SIGNALS.SIGSTOP then
                    return false, "Signal cannot be trapped"
                end
                proc.traps[sig] = enabled and true or nil
                return true
            end,
            signal = function(targetPid, sig)
                local target = ProcessCatalog.getActive(targetPid)
                if not target then return false, "No such PID" end
                if not (hasCap("signal") or target.ppid == proc.pid or target.pid == proc.pid) then
                    return false, "Permission denied"
                end
                return deliverSignal(target, sig, proc.pid)
            end,
            kill = function(targetPid, sig)
                local target = ProcessCatalog.getActive(targetPid)
                if not target then return false, "No such PID" end
                if not (hasCap("signal") or target.ppid == proc.pid or target.pid == proc.pid) then
                    return false, "Permission denied"
                end
                return deliverSignal(target, sig or SIGNALS.SIGKILL, proc.pid)
            end,
            setPriority = function(targetPid, prio)
                local target = ProcessCatalog.getActive(targetPid)
                if not target then return false, "No such PID" end
                if not (hasCap("root") or target.pid == proc.pid or target.ppid == proc.pid) then
                    return false, "Permission denied"
                end
                if prio ~= PRIORITY.REALTIME and prio ~= PRIORITY.NORMAL and prio ~= PRIORITY.IDLE then
                    return false, "Invalid priority"
                end
                if prio == PRIORITY.REALTIME and not hasCap("root") then
                    return false, "REALTIME requires root capability"
                end
                target.priority = prio
                if target.readyQueued then
                    local moved, moveErr = ReadyQueue.reprioritize(target.pid, prio)
                    if not moved then
                        klog("WARN", "SCHED", string.format(
                            "Could not reprioritize queued PID %d: %s", target.pid, tostring(moveErr)))
                    end
                end
                return true
            end,
            wait = function(targetPid, timeout)
                if type(targetPid) ~= "number" or targetPid < 1 or targetPid % 1 ~= 0 then
                    return nil, nil, "Invalid PID"
                end
                local duration, hasTimeout, timeoutErr = TimeoutPolicy.normalize(timeout, nil, true)
                if timeoutErr ~= nil then
                    return nil, nil, "Invalid process wait timeout: " .. tostring(timeoutErr)
                end

                local initialRecord = ProcessCatalog.getExitRecord(targetPid)
                local initialTarget = ProcessCatalog.getActive(targetPid)
                if not initialRecord and not initialTarget then
                    return nil, nil, "No such PID"
                end
                local ownerPid = initialRecord and initialRecord.ppid
                    or (initialTarget and initialTarget.ppid)
                if ownerPid ~= proc.pid and not hasCap("proc_inspect") then
                    return nil, nil, "Permission denied"
                end

                local function copyCleanupSummary(summary)
                    if type(summary) ~= "table" then return nil end
                    local byKind = {}
                    for kind, count in pairs(summary.byKind or {}) do byKind[kind] = count end
                    return {
                        attempted = summary.attempted or 0,
                        released = summary.released or 0,
                        failed = summary.failed or 0,
                        remaining = summary.remaining or 0,
                        byKind = byKind,
                        quotaBefore = shallowCopy(summary.quotaBefore or {}),
                        quotaRemaining = shallowCopy(summary.quotaRemaining or {}),
                        quotaLeasesRemaining = summary.quotaLeasesRemaining or 0,
                    }
                end
                local rec = ProcessCatalog.getExitRecord(targetPid)
                if rec then return rec.ok, rec.code, rec.err, copyCleanupSummary(rec.resourceCleanup) end
                if not ProcessCatalog.getActive(targetPid) then return nil, nil, "No such PID" end

                local tid = hasTimeout and startTrackedTimer(proc, duration) or nil
                local registered, registerErr = ProcessCatalog.registerWaiter(targetPid, proc.pid)
                if not registered then
                    if tid then releaseTrackedTimer(proc, tid, "wait registration failed") end
                    local completed = ProcessCatalog.getExitRecord(targetPid)
                    if completed then
                        return completed.ok, completed.code, completed.err,
                            copyCleanupSummary(completed.resourceCleanup)
                    end
                    return nil, nil, registerErr or "No such PID"
                end

                local function detachWaiter()
                    ProcessCatalog.unregisterWaiter(proc.pid, targetPid)
                end

                while true do
                    local ev, p1 = coroutine.yield(tid and "__wait_or_timer__" or "__wait__")
                    local timerRecord = tid and TimerManager.getRecord(proc, tid) or nil
                    local timerFired = timerRecord and timerRecord.fired == true
                        or (tid ~= nil and ev == "timer" and p1 == tid)
                    local done = ProcessCatalog.getExitRecord(targetPid)
                    local exitBeforeDeadline = done ~= nil and not timerFired
                    if done and timerFired and timerRecord
                        and type(done.sequence) == "number"
                        and type(timerRecord.exitSequenceBoundary) == "number"
                        and done.sequence <= timerRecord.exitSequenceBoundary then
                        exitBeforeDeadline = true
                    end

                    if done and exitBeforeDeadline then
                        if tid then releaseTrackedTimer(proc, tid, "timer cancelled") end
                        detachWaiter()
                        return done.ok, done.code, done.err, copyCleanupSummary(done.resourceCleanup)
                    end
                    if timerFired then
                        detachWaiter()
                        if tid then releaseTrackedTimer(proc, tid, "timer fired") end
                        return nil, nil, "timeout"
                    end
                    if not ProcessCatalog.getActive(targetPid) then
                        if tid then releaseTrackedTimer(proc, tid, "timer cancelled") end
                        detachWaiter()
                        return nil, nil, "Process reaped"
                    end
                end
            end,
            spawn = function(name, target, opts)
                local parentLimits = QuotaManager.snapshot(proc.quotaState).limits
                return spawnProcess(name, target, opts, {
                    parent = proc,
                    isRoot = hasCap("root"),
                    parentLimits = parentLimits,
                })
            end,
            list = function()
                requireCap("proc_inspect")
                local out = {}
                for _, p in ipairs(ProcessCatalog.listActive()) do
                    local readyInfo = ReadyQueue.info(p.pid, uptime())
                    out[#out + 1] = {
                        pid = p.pid, ppid = p.ppid, name = p.name,
                        state = p.readyQueued and "ready" or p.state,
                        readyQueued = p.readyQueued == true,
                        tty = p.tty, cwd = p.cwd,
                        priority = p.priority,
                        prioName = PRIORITY_NAMES[p.priority] or "NORM",
                        cpuMs = p.cpuMs, resumes = p.resumes,
                        maxSliceMs = p.maxSliceMs, hogWarnings = p.hogWarnings,
                        watchdogHooked = p.watchdogHooked == true,
                        watchdogPreemptions = p.watchdogPreemptions or 0,
                        watchdogOverruns = p.watchdogOverruns or 0,
                        watchdogLastDeferredHooks = p.watchdogLastDeferredHooks or 0,
                        watchdogMaxDeferredHooks = p.watchdogMaxDeferredHooks or 0,
                        watchdogLastOverrunReason = p.watchdogLastOverrunReason,
                        readyWaitMs = readyInfo and (readyInfo.waited * 1000)
                            or (p.lastReadyWaitMs or 0),
                        totalReadyWaitMs = p.totalReadyWaitMs or 0,
                        maxReadyWaitMs = p.maxReadyWaitMs or 0,
                        effectivePriority = readyInfo and readyInfo.effectivePriority or p.priority,
                        resourceCount = p.resources and p.resources.count or 0,
                        resourceTypes = p.resources and ResourceManager.counts(p.resources).byKind or {},
                        quotaUsage = QuotaManager.snapshot(p.quotaState).usage,
                        quotaLimits = QuotaManager.snapshot(p.quotaState).limits,
                    }
                end
                return out
            end,
            sleep = function(seconds)
                local dur, hasTimeout, timeoutErr = TimeoutPolicy.normalize(seconds, 0, false)
                if not hasTimeout or timeoutErr ~= nil then
                    error("Invalid sleep duration: " .. tostring(timeoutErr or "missing duration"), 2)
                end
                local tid = startTrackedTimer(proc, dur)
                while true do
                    local ev, id = coroutine.yield("timer")
                    if ev == "timer" and id == tid then
                        releaseTrackedTimer(proc, tid, "timer fired")
                        return
                    end
                end
            end,
            yield = function(filter)
                return coroutine.yield(filter)
            end,
        }
    end
end
