local sys = ...
local me = sys.proc.self()

local NORMAL_CYCLES = 4
local KILL_CYCLES = 4
local LOCAL_CYCLES = 20
local PAYLOAD_BYTES = 96

local token = tostring(me.pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))
local dir = "/tmp/nyx-stability-" .. token
local helperPath = dir .. "/worker.lua"
local activeChildren = {}
local tempFiles = {}
local openHandles = {}
local openReaders = {}
local openWriters = {}
local heldLocks = {}
local activeSubscriptions = {}
local passed = true

local function log(message)
    sys.io.writeLine(tostring(message), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. tostring(id) .. (detail and (":" .. tostring(detail)) or ""))
        passed = false
    end
    return condition
end

local function copyMap(source)
    local out = {}
    if type(source) == "table" then
        for key, value in pairs(source) do out[key] = value end
    end
    return out
end

local function quotaSnapshot()
    local snapshot = sys.proc.quotaStats()
    return copyMap(snapshot and snapshot.usage)
end

local function resourceSnapshot()
    local snapshot = sys.proc.resourceStats()
    return copyMap(snapshot and snapshot.byKind)
end

local function globalQuotaSnapshot()
    local snapshot = sys.monitor.snapshot()
    return copyMap(snapshot and snapshot.quotas and snapshot.quotas.usage)
end

local function collectAudit()
    local callOK, report = pcall(sys.monitor.auditResources)
    if not callOK then return nil, tostring(report) end
    if type(report) ~= "table" then
        return nil, "auditResources returned a non-table result"
    end
    return report
end

local function auditHealthy(id, phase)
    local report, err = collectAudit()
    if not report then
        check(id, false, phase .. ": " .. tostring(err))
        return false
    end

    local errors = {}
    for _, message in ipairs((report.resources and report.resources.errors) or {}) do
        errors[#errors + 1] = tostring(message)
    end
    for _, message in ipairs((report.quotas and report.quotas.errors) or {}) do
        errors[#errors + 1] = tostring(message)
    end

    local ok = report.ok == true and report.errorCount == 0
        and report.resources and report.resources.ok == true
        and report.quotas and report.quotas.ok == true
    check(id, ok, phase .. (not ok and (": " .. table.concat(errors, " | ")) or ""))
    return ok
end

local QUOTA_KEYS = {
    "file_handles", "pipes", "pipe_buffer_bytes", "locks",
    "ipc_subscriptions", "timers", "child_processes",
}

local RESOURCE_KEYS = {
    "file_handle", "pipe_quota", "timer", "child_process",
}

local function compareMap(actual, expected, keys)
    for i = 1, #keys do
        local key = keys[i]
        if (actual[key] or 0) ~= (expected[key] or 0) then
            return false, key .. " expected=" .. tostring(expected[key] or 0)
                .. " actual=" .. tostring(actual[key] or 0)
        end
    end
    return true
end

local function verifyLocalBaseline(id, label, baseQuota, baseResources)
    local quotaOK, quotaDetail = compareMap(quotaSnapshot(), baseQuota, QUOTA_KEYS)
    local resourceOK, resourceDetail = compareMap(resourceSnapshot(), baseResources, RESOURCE_KEYS)
    check(id, quotaOK and resourceOK,
        label .. (not quotaOK and (" quota " .. tostring(quotaDetail)) or "")
            .. (not resourceOK and (" resources " .. tostring(resourceDetail)) or ""))
    return quotaOK and resourceOK
end

local function verifyGlobalBaseline(id, label, baseline)
    local current = globalQuotaSnapshot()
    local keys = {
        "processes", "child_processes", "file_handles", "pipes",
        "pipe_buffer_bytes", "locks", "ipc_subscriptions",
    }
    local ok, detail = compareMap(current, baseline, keys)
    check(id, ok, label .. (not ok and (": " .. tostring(detail)) or ""))
    return ok
end

local function writeFile(path, contents)
    local handle, openErr = sys.fs.open(path, "w")
    if not handle then return false, openErr end
    local writeCallOK, writeResult, writeErr = pcall(handle.write, contents)
    local closeOK, closeResult, closeErr = pcall(handle.close)
    if not writeCallOK then return false, tostring(writeResult) end
    if writeResult == false then return false, tostring(writeErr or "write failed") end
    if not closeOK or closeResult == false then
        return false, tostring(closeErr or closeResult)
    end
    return true
end

local function readFile(path)
    local handle, openErr = sys.fs.open(path, "r")
    if not handle then return nil, openErr end
    local readOK, data = pcall(handle.readAll)
    local closeOK, closeResult, closeErr = pcall(handle.close)
    if not readOK then return nil, tostring(data) end
    if not closeOK or closeResult == false then
        return nil, tostring(closeErr or closeResult)
    end
    return data
end

local function removeTracked(list, value)
    for i = #list, 1, -1 do
        if list[i] == value then
            table.remove(list, i)
            return true
        end
    end
    return false
end

local function cleanup()
    for _, pid in ipairs(activeChildren) do
        if pid and sys.proc.isAlive(pid) then
            pcall(sys.proc.kill, pid, sys.signals.SIGKILL)
        end
        if pid then pcall(sys.proc.wait, pid, 2) end
    end
    activeChildren = {}

    for i = #openWriters, 1, -1 do pcall(openWriters[i].close); openWriters[i] = nil end
    for i = #openReaders, 1, -1 do pcall(openReaders[i].close); openReaders[i] = nil end
    for i = #openHandles, 1, -1 do pcall(openHandles[i].close); openHandles[i] = nil end
    for i = #heldLocks, 1, -1 do pcall(sys.lock.release, heldLocks[i]); heldLocks[i] = nil end
    for i = #activeSubscriptions, 1, -1 do
        pcall(sys.ipc.unsubscribe, activeSubscriptions[i])
        activeSubscriptions[i] = nil
    end

    for _, path in ipairs(tempFiles) do
        if sys.fs.exists(path) then pcall(sys.fs.delete, path) end
    end
    tempFiles = {}

    if sys.fs.exists(helperPath) then pcall(sys.fs.delete, helperPath) end
    if sys.fs.exists(dir) then pcall(sys.fs.delete, dir) end
end

local workerSource = [[
local s, mode, parentPid, readyTopic, filePath, lockName, subTopic, marker = ...

local function fail(reason, code)
    pcall(s.ipc.send, parentPid, readyTopic, {
        ok = false,
        error = tostring(reason),
    })
    s.proc.exit(code or 20)
end

local file, fileErr = s.fs.open(filePath, "w")
if not file then fail(fileErr or "file open failed", 21) end
local fileOK, fileWriteErr = file.write(marker)
if fileOK == false then fail(fileWriteErr or "file write failed", 22) end

local reader, writer = s.io.pipe()
if not reader or not writer then fail(writer or "pipe creation failed", 23) end
local pipeOK, pipeErr = writer.write(marker)
if pipeOK ~= true then fail(pipeErr or "pipe write failed", 24) end

local lockOK, lockErr = s.lock.acquire(lockName, 1)
if lockOK ~= true then fail(lockErr or "lock acquisition failed", 25) end

local subOK, subErr = s.ipc.subscribe(subTopic)
if subOK ~= true then fail(subErr or "IPC subscription failed", 26) end

local self = s.proc.self()
if self.ppid ~= parentPid then fail("parent PID mismatch", 28) end
local sent, sendErr = s.ipc.send(parentPid, readyTopic, {
    ok = true,
    mode = mode,
    pid = s.proc.self().pid,
})
if not sent then fail(sendErr or "ready notification failed", 27) end

if mode == "kill" then s.proc.sleep(30) end
s.proc.exit(0)
]]

local runOK, runError = xpcall(function()
    assert(not sys.fs.exists(dir), "stability test directory already exists")
    assert(sys.fs.makeDir(dir), "cannot create stability test directory")
    local helperOK, helperErr = writeFile(helperPath, workerSource)
    assert(helperOK, helperErr or "cannot write worker helper")

    local baseQuota = quotaSnapshot()
    local baseResources = resourceSnapshot()
    local baseGlobal = globalQuotaSnapshot()

    auditHealthy(1800, "initial baseline")

    for iteration = 1, LOCAL_CYCLES do
        local filePath = dir .. "/local-" .. tostring(iteration) .. ".dat"
        local payload = token .. ":local:" .. tostring(iteration)
        tempFiles[#tempFiles + 1] = filePath

        local writeHandle, openErr = sys.fs.open(filePath, "w")
        assert(writeHandle, openErr or "local file open failed")
        openHandles[#openHandles + 1] = writeHandle
        local fileWriteOK, fileWriteErr = writeHandle.write(payload)
        assert(fileWriteOK ~= false, fileWriteErr or "local file write failed")
        assert(writeHandle.close() ~= false, "local file close failed")
        removeTracked(openHandles, writeHandle)

        local readBack, readErr = readFile(filePath)
        check(1810 + iteration, readBack == payload, readErr or "file content mismatch")

        local reader, writer, pipeErr = sys.io.pipe()
        assert(reader and writer, pipeErr or "local pipe creation failed")
        openReaders[#openReaders + 1] = reader
        openWriters[#openWriters + 1] = writer
        local pipeWriteOK, pipeWriteErr = writer.write(payload)
        assert(pipeWriteOK == true, pipeWriteErr or "local pipe write failed")
        assert(writer.close() ~= false, "local pipe writer close failed")
        removeTracked(openWriters, writer)
        local pipeData, pipeReadErr = reader.readAll()
        assert(reader.close() ~= false, "local pipe reader close failed")
        removeTracked(openReaders, reader)
        check(1840 + iteration, pipeData == payload,
            pipeReadErr or "pipe payload mismatch")

        local lockName = "_nyx_stress_" .. token .. "_" .. tostring(iteration)
        local lockOK, lockErr = sys.lock.acquire(lockName, 1)
        assert(lockOK == true, lockErr or "local lock acquire failed")
        heldLocks[#heldLocks + 1] = lockName
        assert(sys.lock.release(lockName) == true, "local lock release failed")
        removeTracked(heldLocks, lockName)

        local topic = "nyx.stress.sub." .. token .. "." .. tostring(iteration)
        local subOK, subErr = sys.ipc.subscribe(topic)
        assert(subOK == true, subErr or "local IPC subscribe failed")
        activeSubscriptions[#activeSubscriptions + 1] = topic
        assert(sys.ipc.unsubscribe(topic) == true, "local IPC unsubscribe failed")
        removeTracked(activeSubscriptions, topic)

        sys.proc.sleep(0.01)

        verifyLocalBaseline(1870 + iteration, "local cycle " .. tostring(iteration),
            baseQuota, baseResources)

        if iteration % 4 == 0 then
            auditHealthy(1900 + iteration, "local stress checkpoint " .. tostring(iteration))
        end

        assert(sys.fs.delete(filePath), "cannot delete local stress file")
    end

    verifyLocalBaseline(1930, "after local resource churn", baseQuota, baseResources)

    local function runWorker(mode, iteration)
        local label = mode .. "-" .. tostring(iteration)
        local filePath = dir .. "/worker-" .. label .. ".dat"
        local readyTopic = "nyx.stress.ready." .. token .. "." .. label
        local lockName = "_nyx_stress_child_" .. token .. "_" .. label
        local subTopic = "nyx.stress.child.sub." .. token .. "." .. label
        local marker = token .. "|" .. label .. "|" .. string.rep("S", PAYLOAD_BYTES)
        tempFiles[#tempFiles + 1] = filePath

        local pid, spawnErr = sys.proc.spawn("nyx-stress-" .. label, helperPath, {
            caps = {},
            args = {
                mode, me.pid, readyTopic, filePath,
                lockName, subTopic, marker,
            },
        })
        assert(pid, spawnErr or "stress worker spawn failed")
        activeChildren[#activeChildren + 1] = pid

        local ready, readyErr = sys.ipc.recv(5, readyTopic)
        assert(ready and type(ready.payload) == "table" and ready.payload.ok == true,
            ready and ready.payload and ready.payload.error or readyErr or "worker did not become ready")
        assert(ready.payload.pid == pid and ready.payload.mode == mode,
            "worker ready identity mismatch")

        if mode == "kill" then
            local killed, killErr = sys.proc.kill(pid, sys.signals.SIGKILL)
            assert(killed == true, killErr or "SIGKILL failed")
        end

        local waitOK, exitCode, exitErr, cleanupSummary = sys.proc.wait(pid, 8)
        if mode == "normal" then
            check(1940 + iteration, waitOK == true and exitCode == 0,
                label .. " exit result: " .. tostring(exitErr or exitCode))
        else
            check(1950 + iteration, waitOK == false and exitCode == 137,
                label .. " exit result: " .. tostring(exitErr or exitCode))
        end

        assert(type(cleanupSummary) == "table", label .. " missing cleanup summary")
        local byKind = cleanupSummary.byKind or {}
        local cleanupOK = cleanupSummary.attempted == cleanupSummary.released
            and cleanupSummary.failed == 0
            and cleanupSummary.remaining == 0
            and cleanupSummary.quotaLeasesRemaining == 0
            and (byKind.process_slot or 0) == 1
            and (byKind.file_handle or 0) == 1
            and (byKind.pipe_quota or 0) == 1
            and (byKind.timer or 0) == (mode == "kill" and 1 or 0)
        check(1960 + iteration, cleanupOK,
            label .. " cleanup attempted=" .. tostring(cleanupSummary.attempted)
                .. " released=" .. tostring(cleanupSummary.released)
                .. " failed=" .. tostring(cleanupSummary.failed)
                .. " remaining=" .. tostring(cleanupSummary.remaining))

        local quotaBefore = cleanupSummary.quotaBefore or {}
        local quotaRemaining = cleanupSummary.quotaRemaining or {}
        local expectedTimers = mode == "kill" and 1 or 0
        local quotaOK = (quotaBefore.file_handles or 0) == 1
            and (quotaBefore.pipes or 0) == 1
            and (quotaBefore.pipe_buffer_bytes or 0) == #marker
            and (quotaBefore.locks or 0) == 1
            and (quotaBefore.ipc_subscriptions or 0) == 1
            and (quotaBefore.timers or 0) == expectedTimers
            and (quotaRemaining.file_handles or 0) == 0
            and (quotaRemaining.pipes or 0) == 0
            and (quotaRemaining.pipe_buffer_bytes or 0) == 0
            and (quotaRemaining.locks or 0) == 0
            and (quotaRemaining.ipc_subscriptions or 0) == 0
            and (quotaRemaining.timers or 0) == 0
        check(1970 + iteration, quotaOK, label .. " quota snapshot mismatch")

        local fileData, fileErr = readFile(filePath)
        check(1980 + iteration, fileData == marker,
            label .. " file was not committed by cleanup: " .. tostring(fileErr))
        assert(sys.fs.delete(filePath), "cannot delete worker file")

        check(1990 + iteration, sys.proc.isAlive(pid) == false,
            label .. " process remained alive after wait")
        verifyLocalBaseline(2000 + iteration, label .. " parent quota/resource baseline",
            baseQuota, baseResources)
        verifyGlobalBaseline(2010 + iteration, label .. " global quota baseline", baseGlobal)
        auditHealthy(2020 + iteration, label .. " resource audit")

        activeChildren[#activeChildren] = nil
    end

    for iteration = 1, NORMAL_CYCLES do
        runWorker("normal", iteration)
    end
    for iteration = 1, KILL_CYCLES do
        runWorker("kill", iteration)
    end

    verifyLocalBaseline(2040, "final parent baseline", baseQuota, baseResources)
    verifyGlobalBaseline(2041, "final global baseline", baseGlobal)
    auditHealthy(2042, "final pre-cleanup audit")

    log("stability-stress local=" .. tostring(LOCAL_CYCLES)
        .. " normal-exit=" .. tostring(NORMAL_CYCLES)
        .. " sigkill=" .. tostring(KILL_CYCLES)
        .. " seed=" .. token)
end, function(err)
    return tostring(err)
end)

cleanup()

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

check(2051, not sys.fs.exists(dir), "temporary test directory remains after cleanup")
auditHealthy(2050, "final audit after cleanup")

if not passed then
    sys.proc.exit(1)
end
sys.proc.exit(0)
