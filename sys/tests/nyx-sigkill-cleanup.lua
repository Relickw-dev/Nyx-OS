local sys = ...
local me = sys.proc.self()
local pid = nil
local allPassed = true

local token = tostring(me.pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local dir = "/tmp/nyx-kill-cleanup-" .. token
local childPath = dir .. "/child.lua"
local fileA = dir .. "/handle-a.txt"
local fileB = dir .. "/handle-b.txt"

local readyTopic = "nyx_kill_ready_" .. token
local subTopic = "nyx_kill_sub_" .. token
local lockName = "_nyx_kill_" .. token

local function log(s)
    sys.io.writeLine(tostring(s), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. id .. (detail and (":" .. tostring(detail)) or ""))
        allPassed = false
    end
    return condition
end

local function writeFile(path, content)
    local h, err = sys.fs.open(path, "w")
    assert(h, "!")
    h.write(content)
    h.close()
end

local function readFile(path)
    local h, err = sys.fs.open(path, "r")
    assert(h, "!")
    local data = h.readAll()
    h.close()
    return data
end

local function findProcess(targetPid)
    for _, p in ipairs(sys.proc.list()) do
        if p.pid == targetPid then return p end
    end
    return nil
end

local function checkQuota(actual, expected)
    return (actual or 0) == expected
end

local function cleanupFiles()
    for _, path in ipairs({childPath, fileA, fileB}) do
        if sys.fs.exists(path) then
            pcall(sys.fs.delete, path)
        end
    end

    if sys.fs.exists(dir) then
        pcall(sys.fs.delete, dir)
    end
end

local runOK, runError = xpcall(function()

    assert(not sys.fs.exists(dir), "!")
    assert(sys.fs.makeDir(dir), "!")

    writeFile(fileA, "FILE_A_INTEGRITY")
    writeFile(fileB, "FILE_B_INTEGRITY")

    local childSource = [[
        local s, pathA, pathB, lockName, readyTopic, subTopic = ...

        local parent = s.proc.self().ppid

        local function fail(reason)
            s.ipc.send(parent, readyTopic, {
                ok = false,
                error = tostring(reason),
            })
            s.proc.exit(2)
        end

        
        local h1, e1 = s.fs.open(pathA, "r")
        if not h1 then fail(e1) end

        local h2, e2 = s.fs.open(pathB, "r")
        if not h2 then fail(e2) end

        
        local r1, w1 = s.io.pipe()
        if not r1 then fail(w1) end

        local r2, w2 = s.io.pipe()
        if not r2 then fail(w2) end

        
        local subOK, subErr = s.ipc.subscribe(subTopic)
        if not subOK then fail(subErr) end

        
        local lockOK, lockErr = s.lock.acquire(lockName)
        if not lockOK then fail(lockErr) end

        
        s.ipc.send(parent, readyTopic, { ok = true })

        
        s.proc.sleep(30)

        
        s.proc.exit(99)
    ]]

    writeFile(childPath, childSource)

    local globalBefore = sys.monitor.snapshot().quotas.usage
    local parentQuotaBefore = sys.proc.quotaStats().usage
    local parentResourcesBefore = sys.proc.resourceStats()

    local globalPipesBefore = globalBefore.pipes or 0
    local globalProcessesBefore = globalBefore.processes or 0
    local childQuotaBefore = parentQuotaBefore.child_processes or 0
    local parentHandlesBefore =
        parentResourcesBefore.byKind.file_handle or 0

    pid = assert(sys.proc.spawn(
        "nyx_kill_cleanup_child",
        childPath,
        {
            caps = {},
            args = {
                fileA,
                fileB,
                lockName,
                readyTopic,
                subTopic,
            },
        }
    ))

    local readyMessage, readyError =
        sys.ipc.recv(3, readyTopic)

    local childReady =
        readyMessage ~= nil
        and type(readyMessage.payload) == "table"
        and readyMessage.payload.ok == true

    check(156, childReady,
        readyMessage and readyMessage.payload.error or readyError)

    assert(childReady, "!")

    local live = nil
    local deadline = sys.time.uptime() + 2

    while sys.time.uptime() < deadline do
        local p = findProcess(pid)

        if p then
            local r = p.resourceTypes or {}
            local q = p.quotaUsage or {}

            if (r.file_handle or 0) == 2
                and (r.pipe_quota or 0) == 2
                and (r.timer or 0) == 1
                and (q.file_handles or 0) == 2
                and (q.pipes or 0) == 2
                and (q.timers or 0) == 1
                and (q.locks or 0) == 1
                and (q.ipc_subscriptions or 0) == 1 then

                live = p
                break
            end
        end

        sys.proc.sleep(0.05)
    end

    local liveOK = live ~= nil

    check(190, liveOK)

    if live then
        
    end

    local killed, killError =
        sys.proc.kill(pid, sys.signals.SIGKILL)

    check(199, killed == true, killError)

    local exitOK, exitCode, exitError, cleanup =
        sys.proc.wait(pid, 2)

    check(204,
        exitOK == false and exitCode == 137, exitError)

    assert(type(cleanup) == "table",
        "!")

    local kinds = cleanup.byKind or {}

    log("a=" .. tostring(cleanup.attempted))
    log("r=" .. tostring(cleanup.released))
    log("f=" .. tostring(cleanup.failed))
    log("n=" .. tostring(cleanup.remaining))

    local registryOK =
        cleanup.attempted == 6
        and cleanup.released == 6
        and cleanup.failed == 0
        and cleanup.remaining == 0
        and kinds.process_slot == 1
        and kinds.file_handle == 2
        and kinds.pipe_quota == 2
        and kinds.timer == 1

    check(227,
        registryOK)

    local qb = cleanup.quotaBefore or {}
    local qa = cleanup.quotaRemaining or {}

    local quotaBeforeOK =
        checkQuota(qb.file_handles, 2)
        and checkQuota(qb.pipes, 2)
        and checkQuota(qb.timers, 1)
        and checkQuota(qb.locks, 1)
        and checkQuota(qb.ipc_subscriptions, 1)

    local quotaAfterOK =
        checkQuota(qa.file_handles, 0)
        and checkQuota(qa.pipes, 0)
        and checkQuota(qa.timers, 0)
        and checkQuota(qa.locks, 0)
        and checkQuota(qa.ipc_subscriptions, 0)
        and cleanup.quotaLeasesRemaining == 0

    check(248,
        quotaBeforeOK)

    check(251,
        quotaAfterOK)

    check(254,
        sys.proc.isAlive(pid) == false)

    local fileIntegrity =
        readFile(fileA) == "FILE_A_INTEGRITY"
        and readFile(fileB) == "FILE_B_INTEGRITY"

    check(261,
        fileIntegrity)

    local lockAcquired, lockError =
        sys.lock.acquire(lockName, 0.2)

    if lockAcquired then
        sys.lock.release(lockName)
    end

    check(271,
        lockAcquired == true, lockError)

    local delivered, dropped = sys.ipc.publish(subTopic, "probe")

    check(276,
        delivered == 0 and dropped == 0,
        "delivered=" .. tostring(delivered)
            .. " dropped=" .. tostring(dropped))

    local globalAfter = sys.monitor.snapshot().quotas.usage
    local parentQuotaAfter = sys.proc.quotaStats().usage

    check(284,
        (globalAfter.pipes or 0) == globalPipesBefore)

    check(287,
        (globalAfter.processes or 0) == globalProcessesBefore)

    check(290,
        (parentQuotaAfter.child_processes or 0) == childQuotaBefore)

    local parentResourcesAfter = sys.proc.resourceStats()

    check(295,
        (parentResourcesAfter.byKind.file_handle or 0)
            == parentHandlesBefore)

end, function(err)
    return tostring(err)
end)

if pid and sys.proc.isAlive(pid) then
    pcall(sys.proc.kill, pid, sys.signals.SIGKILL)
end

if pid then
    pcall(sys.proc.wait, pid, 1)
end

cleanupFiles()

if not runOK then
    log("E:" .. tostring(runError))
    allPassed = false
end

if allPassed and runOK then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
