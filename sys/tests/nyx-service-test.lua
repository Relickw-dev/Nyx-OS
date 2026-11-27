local sys = ...
local SERVICE = "hwmond"

local passed = true
local started = false
local restored = false

local delays = { 0.5, 1, 2, 4, 8 }

local function log(s)
    sys.io.writeLine(tostring(s), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. id .. (detail and (":" .. tostring(detail)) or ""))
        passed = false
    end
    return condition
end

local function list()
    local ok, result = sys.ipc.call(
        "supervisor", "list", nil, 3
    )
    assert(ok and type(result) == "table",
        "!")

    for _, svc in ipairs(result) do
        if svc.name == SERVICE then return svc end
    end

    error("Service missing: " .. SERVICE)
end

local function waitFor(predicate, timeout)
    local deadline = sys.time.uptime() + timeout

    repeat
        local svc = list()
        if predicate(svc) then return svc end
        sys.proc.sleep(0.1)
    until sys.time.uptime() >= deadline

    return nil
end

local function dump(s)
    log("s=" .. tostring(s.status))
    log("p=" .. tostring(s.pid))
    log("h=" .. tostring(s.health))
    log("r=" .. tostring(s.restarts))
    log("a=" .. tostring(s.restartAttempt))
    log("x=" .. tostring(s.lastExitCode))
    log("o=" .. tostring(s.lastExitOk))
    log("d=" .. tostring(s.lastRestartDelay))
    log("n=" .. tostring(s.nextRestartIn))
end

local function restore()

    local ok, result = sys.ipc.call(
        "supervisor", "start", SERVICE, 6
    )

    if not ok then
        log("E:" .. tostring(result))
        return false
    end

    local svc = waitFor(function(s)
        return s.status == "running"
            and s.health == "healthy"
            and type(s.pid) == "number"
    end, 12)

    if not svc then
        log("E:")
        return false
    end

    check(82, true)
    check(83,
        svc.restartAttempt == 0, svc.restartAttempt)

    return true
end

local runOK, runError = xpcall(function()

    local initial = waitFor(function(s)
        return s.status == "running"
            and s.health == "healthy"
            and type(s.pid) == "number"
    end, 10)

    assert(initial, "!")

    assert(initial.restartPolicy == "always",
        "!")

    local baselineRestarts = initial.restarts
    local previousPid = initial.pid
    local previousExitAt = initial.lastExitAt

    check(106, true)
    check(107, true)

    started = true

    local firstCrashAt
    local lastCrashAt

    for attempt = 1, 5 do

        local current = list()

        assert(current.pid == previousPid
            and current.status == "running"
            and current.health == "healthy",
            "!")

        local oldPid = current.pid
        local oldExitAt = current.lastExitAt

        local killed, killErr = sys.proc.kill(
            oldPid, sys.signals.SIGKILL
        )

        assert(killed,
            "!")

        local exitRecord = waitFor(function(s)
            return s.lastExitAt ~= nil
                and s.lastExitAt ~= oldExitAt
                and s.lastExitCode == 137
                and s.lastExitOk == false
        end, 5)

        assert(exitRecord,
            "!")

        firstCrashAt = firstCrashAt or exitRecord.lastExitAt
        lastCrashAt = exitRecord.lastExitAt

        check(146,
            exitRecord.lastExitCode == 137
            and exitRecord.lastExitOk == false)

        local expectedRestarts = baselineRestarts + attempt

        check(152,
            exitRecord.restarts == expectedRestarts,
            exitRecord.restarts)

        check(156,
            math.abs(
                exitRecord.lastRestartDelay - delays[attempt]
            ) < 0.05,
            exitRecord.lastRestartDelay)

        local replacement = waitFor(function(s)
            return s.status == "running"
                and s.health == "healthy"
                and type(s.pid) == "number"
                and s.pid ~= oldPid
                and s.restarts == expectedRestarts
        end, delays[attempt] + 12)

        if not replacement then
            dump(list())
        end

        assert(replacement,
            "!")

        previousPid = replacement.pid
        previousExitAt = replacement.lastExitAt

        check(180,
            replacement.health == "healthy")

    end

    local current = list()
    local oldPid = current.pid
    local oldExitAt = current.lastExitAt

    assert(current.status == "running"
        and current.health == "healthy"
        and oldPid == previousPid,
        "!")

    local killed, killErr = sys.proc.kill(
        oldPid, sys.signals.SIGKILL
    )

    assert(killed, "!")

    local loopState = waitFor(function(s)
        return s.status == "crash-loop"
            and s.pid == nil
            and s.lastExitAt ~= oldExitAt
            and s.lastExitCode == 137
            and s.lastExitOk == false
    end, 8)

    if not loopState then
        dump(list())
    end

    assert(loopState, "!")

    lastCrashAt = loopState.lastExitAt

    check(216,
        loopState.status == "crash-loop")

    check(219,
        loopState.pid == nil)

    check(222,
        loopState.nextRestartIn == nil)

    check(225,
        loopState.restarts == baselineRestarts + 5)

    check(228,
        loopState.restartAttempt == 5,
        loopState.restartAttempt)

    check(232,
        lastCrashAt - firstCrashAt < 60,
        string.format("%.2f seconds",
            lastCrashAt - firstCrashAt))

    restored = restore()

    check(239, restored)

end, function(err)
    return tostring(err)
end)

if started and not restored then
    log("!")
    local restoreOK, result = pcall(restore)
    restored = restoreOK and result == true
end

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

if runOK and passed and restored then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
