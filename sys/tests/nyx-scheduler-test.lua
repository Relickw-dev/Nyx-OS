local sys = ...
local parentPid = sys.proc.self().pid

local normalPid, idlePid
local workerPath = "/tmp/nyx-scheduler-worker-" .. parentPid .. ".lua"

local passed = true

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

local function writeFile(path, content)
    local h, err = sys.fs.open(path, "w")
    assert(h, "!")
    h.write(content)
    h.close()
end

local function findProc(pid)
    for _, p in ipairs(sys.proc.list()) do
        if p.pid == pid then return p end
    end
    return nil
end

local function stopChild(pid)
    if not pid or not sys.proc.isAlive(pid) then return true end

    local killed = sys.proc.kill(pid, sys.signals.SIGKILL)
    sys.proc.wait(pid, 2)

    return killed == true and not sys.proc.isAlive(pid)
end

local mode = sys.proc.watchdogMode()

if mode ~= "instruction-hook" then
    log("SKIP scheduler: requires instruction-hook watchdog; active mode=" .. tostring(mode))
    sys.proc.exit(77)
    return
end

local initial = sys.monitor.snapshot()
local initialScheduler = initial.scheduler

assert(initialScheduler.agingInterval == 5,
    "!")

local initialPromotions = initialScheduler.totalPromotions

local workerSource = [[
    local s, duration = ...

    local deadline = s.time.uptime() + duration
    local iterations = 0
    local checkInterval = 25000

    while true do
        for _ = 1, checkInterval do
            iterations = iterations + 1
        end
        if s.time.uptime() >= deadline then break end
    end

    s.proc.exit(0)
]]

local runOK, runError = xpcall(function()

    writeFile(workerPath, workerSource)

    normalPid = assert(sys.proc.spawn(
        "nyx_fair_normal",
        workerPath,
        {
            priority = sys.priority.NORMAL,
            caps = {},
            args = { 12 },
        }
    ))

    idlePid = assert(sys.proc.spawn(
        "nyx_fair_idle",
        workerPath,
        {
            priority = sys.priority.IDLE,
            caps = {},
            args = { 12 },
        }
    ))

    sys.proc.sleep(6.5)

    local normal = findProc(normalPid)
    local idle = findProc(idlePid)
    local snapshot = sys.monitor.snapshot()
    local scheduler = snapshot.scheduler

    assert(normal, "!")
    assert(idle, "!")

    log("normal.priority=" .. tostring(normal.priority))
    log("normal.resumes=" .. tostring(normal.resumes))
    log("normal.hogWarnings=" .. tostring(normal.hogWarnings))
    log("normal.watchdogOverruns=" .. tostring(normal.watchdogOverruns))
    log("normal.watchdogPreemptions=" .. tostring(normal.watchdogPreemptions))
    log("normal.watchdogMaxDeferredHooks=" .. tostring(normal.watchdogMaxDeferredHooks))
    log("normal.readyQueued=" .. tostring(normal.readyQueued))

    log("idle.priority=" .. tostring(idle.priority))
    log("idle.effectivePriority=" .. tostring(idle.effectivePriority))
    log("idle.resumes=" .. tostring(idle.resumes))
    log("idle.maxReadyWaitMs=" .. tostring(idle.maxReadyWaitMs))
    log("idle.watchdogOverruns=" .. tostring(idle.watchdogOverruns))
    log("idle.watchdogPreemptions=" .. tostring(idle.watchdogPreemptions))
    log("idle.watchdogMaxDeferredHooks=" .. tostring(idle.watchdogMaxDeferredHooks))
    log("idle.readyQueued=" .. tostring(idle.readyQueued))

    local normalNotDemoted =
        normal.priority == sys.priority.NORMAL
        and normal.hogWarnings == 0
        and normal.watchdogOverruns == 0

    local normalWasPreempted =
        normal.watchdogHooked == true
        and normal.watchdogPreemptions > 0
        and normal.watchdogMaxDeferredHooks < 8

    local normalActive =
        normal.priority == sys.priority.NORMAL
        and normal.readyQueued == true
        and sys.proc.isAlive(normalPid)

    local idleActive =
        idle.priority == sys.priority.IDLE
        and idle.resumes >= 1
        and sys.proc.isAlive(idlePid)

    local idleWaited =
        idle.maxReadyWaitMs >= 4950

    local promotionsDetected =
        scheduler.totalPromotions > initialPromotions

    local noRealtimeEscalation =
        idle.priority == sys.priority.IDLE
        and idle.effectivePriority ~= sys.priority.REALTIME

    check(
        150,
        normalNotDemoted,
        "priority=" .. tostring(normal.priority)
            .. " warnings=" .. tostring(normal.hogWarnings)
            .. " overruns=" .. tostring(normal.watchdogOverruns)
    )

    check(
        183,
        normalWasPreempted,
        "hooked=" .. tostring(normal.watchdogHooked)
            .. " preemptions=" .. tostring(normal.watchdogPreemptions)
            .. " deferred=" .. tostring(normal.watchdogMaxDeferredHooks)
    )

    check(
        184,
        idle.watchdogOverruns == 0 and idle.hogWarnings == 0,
        "idle warnings=" .. tostring(idle.hogWarnings)
            .. " overruns=" .. tostring(idle.watchdogOverruns)
    )

    check(
        151,
        normalActive
    )

    check(
        156,
        idleActive
    )

    check(
        161,
        idleWaited
    )

    check(
        166,
        promotionsDetected,
        scheduler.totalPromotions - initialPromotions
    )

    check(
        172,
        noRealtimeEscalation
    )

    check(
        177,
        normalActive and idleActive
    )

end, function(err)
    return tostring(err)
end)

local normalClean = stopChild(normalPid)
local idleClean = stopChild(idlePid)

check(189, normalClean)
check(190, idleClean)

if sys.fs.exists(workerPath) then
    sys.fs.delete(workerPath)
end

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

if passed and runOK then

else
    sys.proc.exit(1)
end

sys.proc.exit(0)
