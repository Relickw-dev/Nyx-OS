
local sys = ...
local self = sys.proc.self()
local token = tostring(self.pid) .. "-" .. tostring(math.floor(sys.time.uptime() * 1000))
local helperPath = "/tmp/nyx-timeout-policy-" .. token .. ".lua"
local allPassed = true
local liveChildren = {}
local activePipes = {}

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

local function contains(value, fragment)
    return type(value) == "string" and value:find(fragment, 1, true) ~= nil
end

local function writeHelper()
    local source = [[
        local s, mode, a, b, c, d, e = ...

        if mode == "target" then
            s.proc.sleep(a)
            s.proc.exit(23)
        elseif mode == "wait-target" then
            local parentPid, topic = a, b
            s.ipc.send(parentPid, topic .. "_target_ready", { pid = s.proc.self().pid })
            s.ipc.recv(nil, topic .. "_release")
            s.proc.exit(23)
        elseif mode == "ipc-waiter" then
            local parentPid, topic, timeout = a, b, c
            s.ipc.send(parentPid, topic .. "_ready", { phase = "ready" })
            local message, recvErr = s.ipc.recv(timeout, topic)
            local late = s.ipc.poll(topic)
            s.ipc.send(parentPid, topic .. "_report", {
                received = message ~= nil,
                error = recvErr,
                lateMessage = late ~= nil,
                latePayload = late and late.payload or nil,
            })
            local ok = message == nil and recvErr == "timeout"
                and late ~= nil and type(late.payload) == "table"
                and late.payload.marker == "late"
            s.proc.exit(ok and 0 or 1)
        elseif mode == "proc-waiter" then
            local parentPid, topic, timeout, childPath = a, b, c, d
            local targetPid, spawnErr = s.proc.spawn("nyx-timeout-target", childPath, {
                args = { "wait-target", parentPid, topic },
            })
            if not targetPid then
                s.ipc.send(parentPid, topic .. "_report", { spawnError = spawnErr })
                s.proc.exit(31)
            end
            s.ipc.send(parentPid, topic .. "_ready", { targetPid = targetPid })
            local ok, code, waitErr = s.proc.wait(targetPid, timeout)
            s.ipc.send(parentPid, topic .. "_report", {
                ok = ok,
                code = code,
                error = waitErr,
                targetPid = targetPid,
            })
            local expected = (ok == false and code == 23 and waitErr == "exit 23")
                or (ok == nil and waitErr == "timeout")
            s.proc.exit(expected and 0 or 1)
        else
            s.proc.exit(32)
        end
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

local function processState(pid)
    for _, record in ipairs(sys.proc.list()) do
        if record.pid == pid then return record.state end
    end
    return nil
end

local function waitForState(pid, expected, timeout)
    local deadline = sys.time.uptime() + timeout
    repeat
        if processState(pid) == expected then return true end
        sys.proc.sleep(0.02)
    until sys.time.uptime() >= deadline
    return processState(pid) == expected
end

local function waitForExit(pid, timeout)
    local deadline = sys.time.uptime() + timeout
    repeat
        if not sys.proc.isAlive(pid) then return true end
        sys.proc.sleep(0.02)
    until sys.time.uptime() >= deadline
    return not sys.proc.isAlive(pid)
end

local function waitForMessage(topic, timeout)
    local message, err = sys.ipc.recv(timeout, topic)
    if not message then return nil, err end
    return message.payload
end

local function stopChild(pid)
    if not pid or not sys.proc.isAlive(pid) then return true end
    pcall(sys.proc.signal, pid, sys.signals.SIGCONT)
    pcall(sys.proc.kill, pid, sys.signals.SIGKILL)
    local _, _, waitErr = sys.proc.wait(pid, 2)
    return not sys.proc.isAlive(pid) or waitErr == "No such PID"
end

local function runInvalidArgumentChecks()
    local badValues = {
        { false, "false" },
        { -1, "negative" },
        { math.huge, "infinity" },
        { 0 / 0, "NaN" },
        { "not-a-number", "string" },
    }

    for index, item in ipairs(badValues) do
        local value = item[1]
        local lockName = "_nyx_timeout_invalid_" .. token .. "_" .. tostring(index)
        local lockOK, lockErr = sys.lock.acquire(lockName, value)
        check(1300 + index,
            lockOK == false and contains(lockErr, "Invalid lock timeout"),
            item[2] .. ": " .. tostring(lockErr))
    end

    local message, ipcErr = sys.ipc.recv(false, "nyx_timeout_invalid_" .. token:gsub("-", "_"))
    check(1310, message == nil and contains(ipcErr, "Invalid IPC timeout"), ipcErr)

    local sleepCallOK, sleepErr = pcall(sys.proc.sleep, false)
    check(1311, sleepCallOK == false and contains(sleepErr, "Invalid sleep duration"), sleepErr)

    local reader, writer, pipeErr = sys.io.pipe()
    if reader and writer then
        activePipes[#activePipes + 1] = reader
        activePipes[#activePipes + 1] = writer
        local line, readErr = reader.readLine(false)
        check(1312, line == nil and contains(readErr, "Invalid pipe timeout"), readErr)
        local zeroLine, zeroErr = reader.readLine("0")
        check(1313, zeroLine == nil and zeroErr == "timeout", zeroErr)
    else
        check(1312, false, pipeErr or "cannot create pipe")
        check(1313, false, pipeErr or "cannot create pipe")
    end

    local lockName = "_nyx_timeout_numeric_string_" .. token
    local lockOK, lockErr = sys.lock.acquire(lockName, "0")
    check(1314, lockOK == true, lockErr)
    if lockOK then
        check(1315, sys.lock.release(lockName) == true, "numeric-string lock release failed")
    else
        check(1315, false, "cannot validate numeric-string lock timeout")
    end

    local zeroMessage, zeroIpcErr = sys.ipc.recv("0", "nyx_timeout_zero_" .. token:gsub("-", "_"))
    check(1316, zeroMessage == nil and zeroIpcErr == "timeout", zeroIpcErr)

    local zeroSleepOK, zeroSleepErr = pcall(sys.proc.sleep, "0")
    check(1317, zeroSleepOK == true, zeroSleepErr)
end

local function runProcWaitValidation()
    local targetPid, spawnErr = sys.proc.spawn("nyx-timeout-validation-target", helperPath, {
        args = { "target", 0.6 },
    })
    if not targetPid then
        check(1320, false, spawnErr)
        return
    end
    liveChildren[targetPid] = true

    local ok, code, waitErr = sys.proc.wait(targetPid, false)
    check(1321,
        ok == nil and code == nil and contains(waitErr, "Invalid process wait timeout"),
        waitErr)

    local finalOK, finalCode, finalErr = sys.proc.wait(targetPid, 2)
    liveChildren[targetPid] = nil
    check(1322, finalOK == false and finalCode == 23 and finalErr == "exit 23",
        tostring(finalCode) .. ":" .. tostring(finalErr))
end

local function runIpcLateMessageRace()
    local topic = "nyx_timeout_ipc_" .. token:gsub("-", "_")
    local pid, spawnErr = sys.proc.spawn("nyx-timeout-ipc-waiter", helperPath, {
        args = { "ipc-waiter", self.pid, topic, 0.3 },
    })
    if not pid then
        check(1330, false, spawnErr)
        check(1331, false, "IPC waiter could not start")
        return
    end
    liveChildren[pid] = true

    local ready, readyErr = waitForMessage(topic .. "_ready", 2)
    local blocked = ready ~= nil and waitForState(pid, "waiting", 2)
    check(1330, blocked, readyErr or "IPC waiter did not block in recv")
    if not blocked then
        stopChild(pid)
        liveChildren[pid] = nil
        check(1331, false, "cannot exercise stopped IPC waiter")
        return
    end

    local stopped, stopErr = sys.proc.signal(pid, sys.signals.SIGSTOP)
    if not stopped then
        check(1331, false, stopErr)
        stopChild(pid)
        liveChildren[pid] = nil
        return
    end
    sys.proc.sleep(0.55)

    local sent, sendErr = sys.ipc.send(pid, topic, { marker = "late" })
    local continued, continueErr = sys.proc.signal(pid, sys.signals.SIGCONT)
    local report, reportErr = waitForMessage(topic .. "_report", 2)
    local childOK, childCode, childErr = sys.proc.wait(pid, 2)
    liveChildren[pid] = nil

    check(1331,
        sent == true and continued == true and report ~= nil
        and report.received == false and report.error == "timeout"
        and report.lateMessage == true and report.latePayload
        and report.latePayload.marker == "late"
        and childOK == true and childCode == 0,
        tostring(sendErr or continueErr or reportErr or childErr
            or report and report.error or childCode))
end

local function runProcWaitRace(timeout, expected, caseId)
    local topic = "nyx_timeout_wait_" .. token:gsub("-", "_") .. "_" .. tostring(caseId)
    local pid, spawnErr = sys.proc.spawn("nyx-timeout-proc-waiter", helperPath, {
        args = { "proc-waiter", self.pid, topic, timeout, helperPath },
    })
    if not pid then
        check(caseId, false, spawnErr)
        return
    end
    liveChildren[pid] = true

    local ready, readyErr = waitForMessage(topic .. "_ready", 2)
    local targetReady, targetReadyErr = waitForMessage(topic .. "_target_ready", 2)
    local targetPid = targetReady and targetReady.pid or nil
    if targetPid then liveChildren[targetPid] = true end
    local blocked = ready ~= nil and targetPid ~= nil and waitForState(pid, "waiting", 2)
    check(caseId, blocked, readyErr or targetReadyErr or "proc.wait waiter did not block")
    if not blocked then
        stopChild(pid)
        if targetPid then stopChild(targetPid) end
        liveChildren[pid] = nil
        if targetPid then liveChildren[targetPid] = nil end
        return
    end

    local stopped, stopErr = sys.proc.signal(pid, sys.signals.SIGSTOP)
    if not stopped then
        check(caseId + 1, false, stopErr)
        stopChild(pid)
        stopChild(targetPid)
        liveChildren[pid] = nil
        liveChildren[targetPid] = nil
        return
    end

    if expected == "completed" then
        local releaseOK, releaseErr = sys.ipc.send(targetPid, topic .. "_release", { release = true })
        local targetExited = releaseOK and waitForExit(targetPid, 2)
        check(caseId + 1, targetExited, releaseErr or "target did not exit before deadline")
        sys.proc.sleep(timeout + 0.25)
    else
        sys.proc.sleep(timeout + 0.25)
        local releaseOK, releaseErr = sys.ipc.send(targetPid, topic .. "_release", { release = true })
        local targetExited = releaseOK and waitForExit(targetPid, 2)
        check(caseId + 1, targetExited, releaseErr or "target did not exit after deadline")
    end

    local continued, continueErr = sys.proc.signal(pid, sys.signals.SIGCONT)
    local report, reportErr = waitForMessage(topic .. "_report", 2)
    local childOK, childCode, childErr = sys.proc.wait(pid, 2)
    liveChildren[pid] = nil
    if targetPid then liveChildren[targetPid] = nil end

    local resultMatches = report ~= nil
    if expected == "completed" then
        resultMatches = resultMatches and report.ok == false and report.code == 23
            and report.error == "exit 23"
    else
        resultMatches = resultMatches and report.ok == nil and report.error == "timeout"
    end

    check(caseId + 2,
        continued == true and resultMatches and childOK == true and childCode == 0,
        tostring(continueErr or reportErr or childErr
            or report and (report.error or report.code) or childCode))
end

local runOK, runErr = xpcall(function()
    runInvalidArgumentChecks()

    local helperOK, helperErr = writeHelper()
    check(1325, helperOK == true, helperErr)
    if not helperOK then return end

    runProcWaitValidation()
    runIpcLateMessageRace()
    runProcWaitRace(1.0, "completed", 1340)
    runProcWaitRace(0.35, "timeout", 1344)
end, function(err)
    return tostring(err)
end)

for pid in pairs(liveChildren) do
    stopChild(pid)
end
for index = #activePipes, 1, -1 do
    pcall(activePipes[index].close)
end
if sys.fs.exists(helperPath) then pcall(sys.fs.delete, helperPath) end

if not runOK then
    log("E:" .. tostring(runErr))
    allPassed = false
end

if allPassed then
    log("timeout-policy PASS")
    sys.proc.exit(0)
end
sys.proc.exit(1)
