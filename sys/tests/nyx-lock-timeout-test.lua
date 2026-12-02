
local sys = ...
local me = sys.proc.self()
local token = tostring(me.pid) .. "-" .. tostring(math.floor(sys.time.uptime() * 1000))
local helperPath = "/tmp/nyx-lock-timeout-child-" .. token .. ".lua"
local allPassed = true
local activeChildPid = nil
local activeLockName = nil
local activeOwnerHeld = false

local function log(message)
    sys.io.writeLine(tostring(message), "e")
end

local function check(id, condition, detail)
    if not condition then
        allPassed = false
        log("F" .. tostring(id) .. (detail and (":" .. tostring(detail)) or ""))
    end
    return condition
end

local function writeHelper()
    local source = [[
        local s, lockName, topic, timeout = ...
        local parent = s.proc.self().ppid
        local readyOK = s.ipc.send(parent, topic, { phase = "waiting" })
        if not readyOK then s.proc.exit(21) end

        local acquired, reason = s.lock.acquire(lockName, timeout)
        local releaseOK = true
        if acquired then
            releaseOK = s.lock.release(lockName)
        end

        local quota = s.proc.quotaStats()
        local usage = quota and quota.usage or {}
        local lockUsage = usage.locks or 0
        local timerUsage = usage.timers or 0
        local expectedResult = acquired == true and reason == nil and releaseOK == true
            or acquired == false and reason == "timeout"
        local clean = lockUsage == 0 and timerUsage == 0

        s.ipc.send(parent, topic, {
            phase = "finished",
            acquired = acquired == true,
            reason = reason,
            releaseOK = releaseOK,
            lockUsage = lockUsage,
            timerUsage = timerUsage,
        })
        s.proc.exit(expectedResult and clean and 0 or 1)
    ]]
    local handle, openErr = sys.fs.open(helperPath, "w")
    if not handle then return false, openErr end
    local writeOK, writeErr = pcall(handle.write, source)
    local closeOK, closeResult = pcall(handle.close)
    if not writeOK then return false, writeErr end
    if not closeOK or closeResult == false then
        return false, closeResult
    end
    return true
end

local function lockInfo(name)
    for _, item in ipairs(sys.lock.list()) do
        if item.name == name then return item end
    end
    return nil
end

local function waitForWaiter(name, timeout)
    local deadline = sys.time.uptime() + timeout
    repeat
        local item = lockInfo(name)
        if item and item.waiting == 1 then return true end
        sys.proc.sleep(0.05)
    until sys.time.uptime() >= deadline
    local item = lockInfo(name)
    return item ~= nil and item.waiting == 1
end

local function killChild(childPid)
    if not childPid or not sys.proc.isAlive(childPid) then return true end
    pcall(sys.proc.signal, childPid, sys.signals.SIGCONT)
    pcall(sys.proc.kill, childPid, sys.signals.SIGKILL)
    pcall(sys.proc.wait, childPid, 1)
    return not sys.proc.isAlive(childPid)
end

local function releaseOwner(lockName)
    local released, releaseErr = sys.lock.release(lockName)
    if released then
        activeOwnerHeld = false
        return true
    end
    return false, releaseErr
end

local function runCase(caseId, scenario)
    local lockName = "_nyx_lock_timeout_" .. token .. "_" .. tostring(caseId)
    local topic = "nyx_lock_timeout_" .. token:gsub("-", "_") .. "_" .. tostring(caseId)
    local timeout = 0.35
    local expectedAcquire = scenario == "handoff-before-expiry"
    local ownerHeld = false

    local acquired, acquireErr = sys.lock.acquire(lockName)
    if not acquired then
        return false, "cannot acquire test lock: " .. tostring(acquireErr)
    end
    ownerHeld = true
    activeLockName = lockName
    activeOwnerHeld = true

    local childPid, spawnErr = sys.proc.spawn("nyx-lock-timeout-" .. tostring(caseId), helperPath, {
        args = { lockName, topic, timeout },
    })
    if not childPid then
        error("cannot spawn waiter: " .. tostring(spawnErr))
    end
    activeChildPid = childPid

    local ready, readyErr = sys.ipc.recv(2, topic)
    if not ready or type(ready.payload) ~= "table" or ready.payload.phase ~= "waiting" then
        error("waiter did not report readiness: " .. tostring(readyErr))
    end

    if not waitForWaiter(lockName, 2) then
        error("waiter did not enter the lock queue")
    end

    if scenario == "handoff-before-expiry" then
        local releaseOK, releaseErr = releaseOwner(lockName)
        ownerHeld = false
        if not releaseOK then
            error("lock handoff failed: " .. tostring(releaseErr))
        end
        local stopOK, stopErr = sys.proc.signal(childPid, sys.signals.SIGSTOP)
        if not stopOK then
            error("SIGSTOP after handoff failed: " .. tostring(stopErr))
        end
        sys.proc.sleep(timeout + 0.25)
    elseif scenario == "requeue-expired-wakeup" then
        local stopOK, stopErr = sys.proc.signal(childPid, sys.signals.SIGSTOP)
        if not stopOK then error("initial SIGSTOP failed: " .. tostring(stopErr)) end
        sys.proc.sleep(timeout + 0.25)

        local firstContinue, firstContinueErr = sys.proc.signal(childPid, sys.signals.SIGCONT)
        if not firstContinue then
            error("first SIGCONT failed: " .. tostring(firstContinueErr))
        end
        local secondStop, secondStopErr = sys.proc.signal(childPid, sys.signals.SIGSTOP)
        if not secondStop then
            error("second SIGSTOP failed: " .. tostring(secondStopErr))
        end
        sys.proc.sleep(0.1)
        local finalContinue, finalContinueErr = sys.proc.signal(childPid, sys.signals.SIGCONT)
        if not finalContinue then
            error("final SIGCONT failed: " .. tostring(finalContinueErr))
        end
        local releaseOK, releaseErr = releaseOwner(lockName)
        ownerHeld = false
        if not releaseOK then
            error("lock release after timeout requeue failed: " .. tostring(releaseErr))
        end
    else
        local stopOK, stopErr = sys.proc.signal(childPid, sys.signals.SIGSTOP)
        if not stopOK then
            error("SIGSTOP failed: " .. tostring(stopErr))
        end

        if scenario == "release-after-expiry" then
            sys.proc.sleep(timeout + 0.25)
            local releaseOK, releaseErr = releaseOwner(lockName)
            ownerHeld = false
            if not releaseOK then
                error("release after timeout failed: " .. tostring(releaseErr))
            end
        else
            local releaseOK, releaseErr = releaseOwner(lockName)
            ownerHeld = false
            if not releaseOK then
                error("release before timeout failed: " .. tostring(releaseErr))
            end
            sys.proc.sleep(timeout + 0.25)
        end
    end

    if scenario ~= "requeue-expired-wakeup" then
        local continueOK, continueErr = sys.proc.signal(childPid, sys.signals.SIGCONT)
        if not continueOK then
            error("SIGCONT failed: " .. tostring(continueErr))
        end
    end

    local finished, finishErr = sys.ipc.recv(2, topic)
    local waitOK, exitCode, exitErr = sys.proc.wait(childPid, 2)
    if waitOK == true or not sys.proc.isAlive(childPid) then
        activeChildPid = nil
    end

    local payload = finished and finished.payload or nil
    local resultOK = finished ~= nil
        and type(payload) == "table"
        and payload.phase == "finished"
        and payload.acquired == expectedAcquire
        and (expectedAcquire and payload.reason == nil or not expectedAcquire and payload.reason == "timeout")
        and payload.releaseOK == true
        and payload.lockUsage == 0
        and payload.timerUsage == 0
        and waitOK == true and exitCode == 0

    if not resultOK then
        local childCleaned = killChild(childPid)
        if childCleaned then activeChildPid = nil end
    end

    local reacquireOK, reacquireErr = sys.lock.acquire(lockName, 0.2)
    local reacquireReleaseOK = false
    if reacquireOK then
        activeOwnerHeld = true
        reacquireReleaseOK = sys.lock.release(lockName) == true
        if reacquireReleaseOK then activeOwnerHeld = false end
    end

    if ownerHeld then
        local callOK, released = pcall(sys.lock.release, lockName)
        if callOK and released == true then activeOwnerHeld = false end
    end
    if not activeOwnerHeld then activeLockName = nil end

    if not resultOK then
        return false, "waiter result mismatch: acquired=" .. tostring(payload and payload.acquired)
            .. " reason=" .. tostring(payload and payload.reason)
            .. " lockUsage=" .. tostring(payload and payload.lockUsage)
            .. " timerUsage=" .. tostring(payload and payload.timerUsage)
            .. " exit=" .. tostring(exitCode)
            .. " waitErr=" .. tostring(exitErr or finishErr)
    end
    if reacquireOK ~= true then
        return false, "lock was not reusable after completion: " .. tostring(reacquireErr)
    end
    if not reacquireReleaseOK then
        return false, "test process could not release the reacquired lock"
    end
    return true
end


local function runKilledWaiterCase()
    local lockName = "_nyx_lock_kill_wait_" .. token
    local topic = "nyx_lock_kill_wait_" .. token:gsub("-", "_")
    local acquired, acquireErr = sys.lock.acquire(lockName)
    if not acquired then
        return false, "cannot acquire kill-test lock: " .. tostring(acquireErr)
    end
    activeLockName = lockName
    activeOwnerHeld = true

    local childPid, spawnErr = sys.proc.spawn("nyx-lock-kill-waiter", helperPath, {
        args = { lockName, topic, 5 },
    })
    if not childPid then
        error("cannot spawn kill-test waiter: " .. tostring(spawnErr))
    end
    activeChildPid = childPid

    local ready, readyErr = sys.ipc.recv(2, topic)
    if not ready or type(ready.payload) ~= "table" or ready.payload.phase ~= "waiting" then
        error("kill-test waiter did not report readiness: " .. tostring(readyErr))
    end
    if not waitForWaiter(lockName, 2) then
        error("kill-test waiter did not enter the lock queue")
    end

    local stopped, stopErr = sys.proc.signal(childPid, sys.signals.SIGSTOP)
    if not stopped then error("cannot stop kill-test waiter: " .. tostring(stopErr)) end
    local killed, killErr = sys.proc.kill(childPid, sys.signals.SIGKILL)
    if not killed then error("cannot kill stopped waiter: " .. tostring(killErr)) end

    local exited, exitCode, exitErr, cleanup = sys.proc.wait(childPid, 2)
    if exited == true or not sys.proc.isAlive(childPid) then activeChildPid = nil end

    local quota = cleanup and cleanup.quotaRemaining or {}
    local released, releaseErr = releaseOwner(lockName)
    local noWaiters = lockInfo(lockName) == nil
        or (lockInfo(lockName) and lockInfo(lockName).waiting == 0)

    local reacquired, reacquireErr = sys.lock.acquire(lockName, 0.2)
    local reacquireReleased = false
    if reacquired then
        activeOwnerHeld = true
        reacquireReleased = sys.lock.release(lockName) == true
        if reacquireReleased then activeOwnerHeld = false end
    end
    if not activeOwnerHeld then activeLockName = nil end

    local ok = exited == false
        and exitCode == (128 + sys.signals.SIGKILL)
        and type(cleanup) == "table"
        and (quota.locks or 0) == 0
        and (quota.timers or 0) == 0
        and released == true
        and noWaiters == true
        and reacquired == true
        and reacquireReleased == true

    if not ok then
        return false, "SIGKILL waiter cleanup mismatch: exit=" .. tostring(exitCode)
            .. " lockQuota=" .. tostring(quota.locks)
            .. " timerQuota=" .. tostring(quota.timers)
            .. " release=" .. tostring(released)
            .. " noWaiters=" .. tostring(noWaiters)
            .. " reacquired=" .. tostring(reacquired)
            .. " waitErr=" .. tostring(exitErr or releaseErr or reacquireErr)
    end
    return true
end

local resultOK, resultErr = xpcall(function()
    local written, writeErr = writeHelper()
    assert(written, "cannot write child helper: " .. tostring(writeErr))

    local releaseBeforeExpiry, firstErr = runCase("resume", "release-before-expiry")
    check(31, releaseBeforeExpiry, firstErr)

    local releaseAfterExpiry, secondErr = runCase("release", "release-after-expiry")
    check(32, releaseAfterExpiry, secondErr)

    local handoffBeforeExpiry, thirdErr = runCase("handoff", "handoff-before-expiry")
    check(33, handoffBeforeExpiry, thirdErr)

    local requeuedTimeout, fourthErr = runCase("requeue", "requeue-expired-wakeup")
    check(34, requeuedTimeout, fourthErr)

    local killedWaiter, fifthErr = runKilledWaiterCase()
    check(35, killedWaiter, fifthErr)
end, function(err)
    return tostring(err)
end)

if activeChildPid then killChild(activeChildPid) end
if activeOwnerHeld and activeLockName then
    pcall(sys.lock.release, activeLockName)
end
if sys.fs.exists(helperPath) then pcall(sys.fs.delete, helperPath) end
if not resultOK then
    log("E:" .. tostring(resultErr))
    allPassed = false
end
sys.proc.exit(allPassed and 0 or 1)
