
local sys = ...
local parentPid = sys.proc.self().pid
local token = tostring(parentPid) .. "-" .. tostring(math.floor(sys.time.uptime() * 1000))
local SIGKILL = sys.signals.SIGKILL
local SIGSTOP = sys.signals.SIGSTOP
local SIGCONT = sys.signals.SIGCONT

local allPassed = true
local children = {}
local paths = {}

local function log(message)
    sys.io.writeLine(tostring(message), "e")
end

local function check(id, condition, detail)
    if not condition then
        allPassed = false
        log("F" .. tostring(id) .. (detail ~= nil and (":" .. tostring(detail)) or ""))
    end
    return condition
end

local function trackPath(path)
    paths[#paths + 1] = path
    return path
end

local function trackChild(pid)
    if pid then children[#children + 1] = pid end
    return pid
end

local function writeFile(path, source)
    local handle, openErr = sys.fs.open(path, "w")
    if not handle then return false, openErr end
    local writeOK, writeErr = pcall(handle.write, source)
    local closeOK, closeResult, closeErr = pcall(handle.close)
    if not writeOK then return false, writeErr end
    if not closeOK or closeResult == false then
        return false, closeErr or closeResult
    end
    return true
end

local function waitState(pid, expected, timeout)
    local deadline = sys.time.uptime() + (timeout or 3)
    local observed
    repeat
        for _, item in ipairs(sys.proc.list()) do
            if item.pid == pid then
                observed = item.state
                if observed == expected then return true, observed end
                break
            end
        end
        sys.proc.sleep(0.02)
    until sys.time.uptime() >= deadline
    return false, observed
end

local function waitExit(pid, timeout)
    local ok, code, err, cleanupSummary = sys.proc.wait(pid, timeout or 3)
    if ok == nil and err == "timeout" then
        return nil, nil, "timeout", cleanupSummary
    end
    return ok, code, err, cleanupSummary
end

local function terminate(pid)
    if not pid or not sys.proc.isAlive(pid) then return true end
    local ok, result = pcall(sys.proc.kill, pid, SIGKILL)
    if not ok or result == false then return false, tostring(result) end
    local waitOK = sys.proc.wait(pid, 2)
    return waitOK == false or not sys.proc.isAlive(pid)
end

local function cleanup()
    for i = #children, 1, -1 do
        terminate(children[i])
    end
    for i = #paths, 1, -1 do
        local path = paths[i]
        if sys.fs.exists(path) then pcall(sys.fs.delete, path) end
    end
end

local function makeCaller(suffix, serverPid, startedTopic, reportTopic, timeout, expectation)
    local path = trackPath("/tmp/nyx-ipc-lifecycle-" .. token .. "-caller-" .. suffix .. ".lua")
    local source = [[
        local s, targetPid, startedTopic, reportTopic, timeout, expectation = ...
        local parent = s.proc.self().ppid
        local startedOK, startedErr = s.ipc.send(parent, startedTopic, { started = true })
        if not startedOK then s.proc.exit(51) end

        local ok, result = s.ipc.call(targetPid, "lifecycle_probe", {
            token = "caller-" .. expectation,
        }, timeout)
        local quota = s.proc.quotaStats()
        local usage = quota and quota.usage or {}
        local pendingRPC = usage.pending_rpc or 0
        local timers = usage.timers or 0

        local expected = false
        if expectation == "timeout" then
            expected = ok == false and result == "RPC timeout"
        elseif expectation == "reply" then
            expected = ok == true and type(result) == "table"
                and result.value == "reply-wins"
        elseif expectation == "reply-first" then
            expected = ok == true and type(result) == "table"
                and result.value == "first-caller"
        elseif expectation == "reply-second" then
            expected = ok == true and type(result) == "table"
                and result.value == "second-caller"
        elseif expectation == "target-exited" then
            expected = ok == false and result == "RPC target process exited"
        end
        local clean = pendingRPC == 0 and timers == 0
        s.ipc.send(parent, reportTopic, {
            ok = ok == true,
            result = result,
            pendingRPC = pendingRPC,
            timers = timers,
            expected = expected,
            clean = clean,
        })
        s.proc.exit(expected and clean and 0 or 1)
    ]]
    local ok, err = writeFile(path, source)
    if not ok then error("cannot write caller helper: " .. tostring(err)) end
    return trackChild(assert(sys.proc.spawn("nyx_rpc_lifecycle_caller_" .. suffix, path, {
        caps = {},
        args = { serverPid, startedTopic, reportTopic, timeout, expectation },
    })))
end

local function makeServer(suffix, mode, readyTopic, consumedTopic, releaseTopic, reportTopic, observedTopic)
    local path = trackPath("/tmp/nyx-ipc-lifecycle-" .. token .. "-server-" .. suffix .. ".lua")
    local source = [[
        local s, config = ...
        local mode = config.mode
        local readyTopic = config.readyTopic
        local consumedTopic = config.consumedTopic
        local releaseTopic = config.releaseTopic
        local reportTopic = config.reportTopic
        local observedTopic = config.observedTopic
        local parent = s.proc.self().ppid
        if not s.ipc.send(parent, readyTopic, { ready = true }) then s.proc.exit(52) end
        local request, recvErr
        if mode == "poll-reply" then
            local trigger, triggerErr = s.ipc.recv(nil, releaseTopic)
            if not trigger then
                s.ipc.send(parent, reportTopic, { error = triggerErr or "poll trigger missing" })
                s.proc.exit(59)
            end
            request = s.ipc.poll("__rpc_req__")
            if not request then
                s.ipc.send(parent, reportTopic, { error = "poll did not consume queued RPC request" })
                s.proc.exit(60)
            end
        else
            request, recvErr = s.ipc.recv(nil, "__rpc_req__")
        end
        if not request then
            if observedTopic then
                s.ipc.send(parent, observedTopic, { received = false, error = recvErr })
            end
            s.proc.exit(0)
        end
        if consumedTopic then
            s.ipc.send(parent, consumedTopic, { consumed = true, id = request.payload.id })
        end

        if mode == "poll-reply" then
            local replyOK, replyErr = s.ipc.reply(request, true, { value = "reply-wins" })
            s.ipc.send(parent, reportTopic, { replyOK = replyOK, replyErr = replyErr })
            s.proc.exit(replyOK and 0 or 61)
        elseif mode == "reply-after-release" then
            local release = s.ipc.recv(nil, releaseTopic)
            if not release then s.proc.exit(53) end
            local malformed = {
                id = request.id,
                from = request.from,
                topic = request.topic,
                payload = { id = 0 / 0 },
            }
            local malformedOK, malformedErr = s.ipc.reply(
                malformed, true, { value = "malformed-must-not-win" })
            local forgedEnvelope = {
                id = request.id + 1,
                from = request.from,
                topic = request.topic,
                payload = request.payload,
            }
            local forgedOK, forgedErr = s.ipc.reply(
                forgedEnvelope, true, { value = "forged-envelope-must-not-win" })
            local metatableTrap = setmetatable({}, {
                __index = function() error("RPC reply inspected an untrusted envelope metatable") end,
            })
            local metatableOK, metatableErr = s.ipc.reply(
                metatableTrap, true, { value = "metatable-must-not-run" })
            local payloadTrap = setmetatable({}, {
                __index = function() error("RPC reply inspected an untrusted payload metatable") end,
            })
            local payloadEnvelope = {
                id = request.id,
                from = request.from,
                topic = request.topic,
                payload = payloadTrap,
            }
            local payloadMetatableOK, payloadMetatableErr = s.ipc.reply(
                payloadEnvelope, true, { value = "payload-metatable-must-not-run" })
            local copiedEnvelope = {
                id = request.id,
                from = request.from,
                topic = request.topic,
                payload = { id = request.payload.id },
            }
            local copiedOK, copiedErr = s.ipc.reply(
                copiedEnvelope, true, { value = "copied-envelope-must-not-win" })
            local replyOK, replyErr = s.ipc.reply(request, true, { value = "reply-wins" })
            local duplicateOK, duplicateErr = s.ipc.reply(
                request, true, { value = "duplicate-must-not-win" })
            s.ipc.send(parent, reportTopic, {
                replyOK = replyOK,
                replyErr = replyErr,
                malformedOK = malformedOK,
                malformedErr = malformedErr,
                forgedOK = forgedOK,
                forgedErr = forgedErr,
                metatableOK = metatableOK,
                metatableErr = metatableErr,
                payloadMetatableOK = payloadMetatableOK,
                payloadMetatableErr = payloadMetatableErr,
                copiedOK = copiedOK,
                copiedErr = copiedErr,
                duplicateOK = duplicateOK,
                duplicateErr = duplicateErr,
            })
            s.proc.exit(replyOK and malformedOK == false and forgedOK == false
                and metatableOK == false and payloadMetatableOK == false
                and copiedOK == false and duplicateOK == false and 0 or 54)
        elseif mode == "late-reply-after-release" then
            local release = s.ipc.recv(nil, releaseTopic)
            if not release then s.proc.exit(55) end
            local replyOK, replyErr = s.ipc.reply(request, true, { value = "too-late" })
            s.ipc.send(parent, reportTopic, { replyOK = replyOK, replyErr = replyErr })
            s.proc.exit(replyOK == false and 0 or 56)
        elseif mode == "exit-after-release" then
            local release = s.ipc.recv(nil, releaseTopic)
            if not release then s.proc.exit(57) end
            s.proc.exit(44)
        elseif mode == "observe-only" then
            s.ipc.send(parent, observedTopic, { received = true, id = request.payload.id })
            s.proc.exit(0)
        end
        s.proc.exit(58)
    ]]
    local ok, err = writeFile(path, source)
    if not ok then error("cannot write server helper: " .. tostring(err)) end
    return trackChild(assert(sys.proc.spawn("nyx_rpc_lifecycle_server_" .. suffix, path, {
        caps = {},

        args = {{
            mode = mode,
            readyTopic = readyTopic,
            consumedTopic = consumedTopic,
            releaseTopic = releaseTopic,
            reportTopic = reportTopic,
            observedTopic = observedTopic,
        }},
    })))
end

local function makeConcurrentServer(suffix, readyTopic, consumedTopic, releaseTopic, reportTopic)
    local path = trackPath("/tmp/nyx-ipc-lifecycle-" .. token .. "-server-" .. suffix .. ".lua")
    local source = [[
        local s, readyTopic, consumedTopic, releaseTopic, reportTopic = ...
        local parent = s.proc.self().ppid
        if not s.ipc.send(parent, readyTopic, { ready = true }) then s.proc.exit(61) end
        local first = s.ipc.recv(nil, "__rpc_req__")
        local second = s.ipc.recv(nil, "__rpc_req__")
        if not first or not second then s.proc.exit(62) end
        s.ipc.send(parent, consumedTopic, {
            count = 2,
            firstId = first.payload.id,
            secondId = second.payload.id,
        })
        local release = s.ipc.recv(nil, releaseTopic)
        if not release then s.proc.exit(64) end
        local secondOK, secondErr = s.ipc.reply(second, true, { value = "second-caller" })
        local firstOK, firstErr = s.ipc.reply(first, true, { value = "first-caller" })
        s.ipc.send(parent, reportTopic, {
            secondOK = secondOK, secondErr = secondErr,
            firstOK = firstOK, firstErr = firstErr,
        })
        s.proc.exit(secondOK and firstOK and 0 or 63)
    ]]
    local ok, err = writeFile(path, source)
    if not ok then error("cannot write concurrent server helper: " .. tostring(err)) end
    return trackChild(assert(sys.proc.spawn("nyx_rpc_lifecycle_server_" .. suffix, path, {
        caps = {},
        args = { readyTopic, consumedTopic, releaseTopic, reportTopic },
    })))
end

local function receive(topic, timeout)
    local message, err = sys.ipc.recv(timeout or 3, topic)
    return message and message.payload or nil, err
end

local function startCaller(suffix, serverPid, timeout, expectation)
    local startedTopic = "nyx_ipc_lifecycle_started_" .. token .. "_" .. suffix
    local reportTopic = "nyx_ipc_lifecycle_caller_report_" .. token .. "_" .. suffix
    local pid = makeCaller(suffix, serverPid, startedTopic, reportTopic, timeout, expectation)
    local started, startedErr = receive(startedTopic, 2)
    local waiting, state = waitState(pid, "waiting", 3)
    return pid, reportTopic, started, startedErr, waiting, state
end

local runOK, runError = xpcall(function()
    do
        local before = sys.proc.quotaStats().usage
        local callOK, result, callErr = pcall(sys.ipc.call, 0 / 0,
            "invalid_target_probe", nil, 1)
        local after = sys.proc.quotaStats().usage
        check(1200, callOK == true and result == false
            and tostring(callErr):find("positive integer", 1, true) ~= nil
            and before.pending_rpc == after.pending_rpc
            and before.timers == after.timers,
            "invalid PID result=" .. tostring(result) .. " error=" .. tostring(callErr))
    end

    do
        local readyTopic = "nyx_ipc_lifecycle_ready_queued_" .. token
        local observedTopic = "nyx_ipc_lifecycle_observed_queued_" .. token
        local server = makeServer("queued", "observe-only", readyTopic,
            nil, nil, nil, observedTopic)
        local ready = receive(readyTopic, 2)
        local serverWaiting, serverState = waitState(server, "waiting", 2)
        local serverStop, serverStopErr = sys.proc.signal(server, SIGSTOP)

        local caller, reportTopic, started, startedErr, callerWaiting, callerState =
            startCaller("queued", server, 0.25, "timeout")
        local callerStop, callerStopErr = sys.proc.signal(caller, SIGSTOP)
        sys.proc.sleep(0.45)
        local timeoutStats = sys.ipc.stats()
        local callerResume, callerResumeErr = sys.proc.signal(caller, SIGCONT)
        local report, reportErr = receive(reportTopic, 2)
        local callerWaitOK, callerCode, callerWaitErr = waitExit(caller, 2)

        local serverResume, serverResumeErr = sys.proc.signal(server, SIGCONT)
        local observed, observeErr = receive(observedTopic, 0.35)
        local serverStillAlive = sys.proc.isAlive(server)
        terminate(server)

        check(1201, ready ~= nil and serverWaiting == true and serverStop == true,
            "ready=" .. tostring(ready ~= nil) .. " server=" .. tostring(serverState)
                .. " stop=" .. tostring(serverStopErr))
        check(1202, started ~= nil and callerWaiting == true and callerStop == true,
            "started=" .. tostring(started ~= nil) .. " caller=" .. tostring(callerState)
                .. " stop=" .. tostring(callerStopErr or startedErr))
        check(1203, callerResume == true and report ~= nil
            and report.ok == false and report.result == "RPC timeout"
            and report.pendingRPC == 0 and report.timers == 0
            and report.expected == true and report.clean == true
            and callerWaitOK == true and callerCode == 0,
            "report=" .. tostring(report and report.result or reportErr)
                .. " exit=" .. tostring(callerCode) .. " wait=" .. tostring(callerWaitErr)
                .. " resume=" .. tostring(callerResumeErr))
        check(1204, serverResume == true and observed == nil and observeErr == "timeout"
            and serverStillAlive == true,
            "server observed expired queued request or exited unexpectedly: "
                .. tostring(observed and observed.received) .. "; " .. tostring(observeErr)
                .. "; " .. tostring(serverResumeErr))
        check(1205, timeoutStats and timeoutStats.rpcStates
            and timeoutStats.rpcStates.expired >= 1
            and timeoutStats.rpcAwaitingCaller >= 1,
            "terminal timeout state missing from IPC diagnostics")
    end
    
    do
        local readyTopic = "nyx_ipc_lifecycle_ready_inflight_" .. token
        local consumedTopic = "nyx_ipc_lifecycle_consumed_inflight_" .. token
        local releaseTopic = "nyx_ipc_lifecycle_release_inflight_" .. token
        local replyTopic = "nyx_ipc_lifecycle_reply_inflight_" .. token
        local server = makeServer("inflight", "late-reply-after-release", readyTopic,
            consumedTopic, releaseTopic, replyTopic)
        local ready = receive(readyTopic, 2)
        local caller, reportTopic, started, startedErr, callerWaiting, callerState =
            startCaller("inflight", server, 0.25, "timeout")
        local consumed, consumedErr = receive(consumedTopic, 2)
        local callerWaitingAfterDispatch, dispatchState = waitState(caller, "waiting", 2)
        local callerStop, callerStopErr = sys.proc.signal(caller, SIGSTOP)
        sys.proc.sleep(0.45)
        local callerResume, callerResumeErr = sys.proc.signal(caller, SIGCONT)
        local report, reportErr = receive(reportTopic, 2)
        local callerWaitOK, callerCode, callerWaitErr = waitExit(caller, 2)
        local releaseOK, releaseErr = sys.ipc.send(server, releaseTopic, { release = true })
        local replyReport, replyReportErr = receive(replyTopic, 2)
        local serverWaitOK, serverCode = waitExit(server, 2)

        check(1211, ready ~= nil and consumed ~= nil and consumed.consumed == true,
            "server did not consume request: " .. tostring(consumedErr))
        check(1212, started ~= nil and callerWaiting == true
            and callerWaitingAfterDispatch == true and callerStop == true,
            "caller state=" .. tostring(callerState or dispatchState)
                .. " stop=" .. tostring(callerStopErr or startedErr))
        check(1213, callerResume == true and report ~= nil
            and report.ok == false and report.result == "RPC timeout"
            and report.pendingRPC == 0 and report.timers == 0
            and report.expected == true and report.clean == true
            and callerWaitOK == true and callerCode == 0,
            "report=" .. tostring(report and report.result or reportErr)
                .. " exit=" .. tostring(callerCode) .. " wait=" .. tostring(callerWaitErr)
                .. " resume=" .. tostring(callerResumeErr))
        check(1214, releaseOK == true and replyReport ~= nil
            and replyReport.replyOK == false
            and tostring(replyReport.replyErr):find("Invalid or expired RPC request", 1, true) ~= nil
            and serverWaitOK == true and serverCode == 0,
            "late reply=" .. tostring(replyReport and replyReport.replyErr or replyReportErr)
                .. " server=" .. tostring(serverCode) .. "; " .. tostring(releaseErr))
    end

    do
        local readyTopic = "nyx_ipc_lifecycle_ready_reply_" .. token
        local consumedTopic = "nyx_ipc_lifecycle_consumed_reply_" .. token
        local releaseTopic = "nyx_ipc_lifecycle_release_reply_" .. token
        local replyTopic = "nyx_ipc_lifecycle_reply_report_" .. token
        local server = makeServer("reply", "reply-after-release", readyTopic,
            consumedTopic, releaseTopic, replyTopic)
        local ready = receive(readyTopic, 2)
        local caller, reportTopic, started, startedErr, callerWaiting, callerState =
            startCaller("reply", server, 0.25, "reply")
        local consumed, consumedErr = receive(consumedTopic, 2)
        local callerWaitingAfterDispatch, dispatchState = waitState(caller, "waiting", 2)
        local callerStop, callerStopErr = sys.proc.signal(caller, SIGSTOP)
        local releaseOK, releaseErr = sys.ipc.send(server, releaseTopic, { release = true })
        local replyReport, replyReportErr = receive(replyTopic, 2)
        local replyStats = sys.ipc.stats()
        sys.proc.sleep(0.45)
        local callerResume, callerResumeErr = sys.proc.signal(caller, SIGCONT)
        local report, reportErr = receive(reportTopic, 2)
        local callerWaitOK, callerCode, callerWaitErr = waitExit(caller, 2)
        local serverWaitOK, serverCode = waitExit(server, 2)

        check(1221, ready ~= nil and consumed ~= nil and consumed.consumed == true,
            "server did not consume request: " .. tostring(consumedErr))
        check(1222, started ~= nil and callerWaiting == true
            and callerWaitingAfterDispatch == true and callerStop == true,
            "caller state=" .. tostring(callerState or dispatchState)
                .. " stop=" .. tostring(callerStopErr or startedErr))
        check(1223, releaseOK == true and replyReport ~= nil and replyReport.replyOK == true,
            "reply not accepted: " .. tostring(replyReport and replyReport.replyErr or replyReportErr)
                .. "; " .. tostring(releaseErr))
        check(1224, replyReport ~= nil and replyReport.malformedOK == false
            and tostring(replyReport.malformedErr):find("Invalid or expired RPC request", 1, true) ~= nil
            and replyReport.forgedOK == false
            and tostring(replyReport.forgedErr):find("Invalid or expired RPC request", 1, true) ~= nil
            and replyReport.metatableOK == false
            and tostring(replyReport.metatableErr):find("Invalid or expired RPC request", 1, true) ~= nil
            and replyReport.payloadMetatableOK == false
            and tostring(replyReport.payloadMetatableErr):find("Invalid or expired RPC request", 1, true) ~= nil
            and replyReport.copiedOK == false
            and tostring(replyReport.copiedErr):find("Invalid or expired RPC request", 1, true) ~= nil,
            "malformed/forged/copied/metatable envelope was accepted: "
                .. tostring(replyReport and (replyReport.malformedErr or replyReport.forgedErr
                    or replyReport.metatableErr or replyReport.payloadMetatableErr
                    or replyReport.copiedErr) or replyReportErr))
        check(1225, replyReport ~= nil and replyReport.duplicateOK == false
            and tostring(replyReport.duplicateErr):find("Invalid or expired RPC request", 1, true) ~= nil,
            "duplicate reply was accepted: " .. tostring(replyReport and replyReport.duplicateErr or replyReportErr))
        check(1226, replyStats and replyStats.rpcStates
            and replyStats.rpcStates.replied >= 1
            and replyStats.rpcAwaitingCaller >= 1,
            "committed reply state missing from IPC diagnostics")
        check(1227, callerResume == true and report ~= nil
            and report.ok == true and report.result and report.result.value == "reply-wins"
            and report.pendingRPC == 0 and report.timers == 0
            and report.expected == true and report.clean == true
            and callerWaitOK == true and callerCode == 0
            and serverWaitOK == true and serverCode == 0,
            "report=" .. tostring(report and report.result and report.result.value or reportErr)
                .. " caller=" .. tostring(callerCode) .. " server=" .. tostring(serverCode)
                .. " resume=" .. tostring(callerResumeErr) .. " wait=" .. tostring(callerWaitErr))
    end

    do
        local readyTopic = "nyx_ipc_lifecycle_ready_exit_" .. token
        local consumedTopic = "nyx_ipc_lifecycle_consumed_exit_" .. token
        local releaseTopic = "nyx_ipc_lifecycle_release_exit_" .. token
        local server = makeServer("exit", "exit-after-release", readyTopic,
            consumedTopic, releaseTopic)
        local ready = receive(readyTopic, 2)
        local caller, reportTopic, started, startedErr, callerWaiting, callerState =
            startCaller("exit", server, 5, "target-exited")
        local consumed, consumedErr = receive(consumedTopic, 2)
        local callerWaitingAfterDispatch, dispatchState = waitState(caller, "waiting", 2)
        local callerStop, callerStopErr = sys.proc.signal(caller, SIGSTOP)
        local releaseOK, releaseErr = sys.ipc.send(server, releaseTopic, { release = true })
        local serverWaitOK, serverCode, serverWaitErr = waitExit(server, 2)
        local callerResume, callerResumeErr = sys.proc.signal(caller, SIGCONT)
        local report, reportErr = receive(reportTopic, 2)
        local callerWaitOK, callerCode, callerWaitErr = waitExit(caller, 2)

        check(1231, ready ~= nil and consumed ~= nil and consumed.consumed == true,
            "server did not consume request: " .. tostring(consumedErr))
        check(1232, started ~= nil and callerWaiting == true
            and callerWaitingAfterDispatch == true and callerStop == true,
            "caller state=" .. tostring(callerState or dispatchState)
                .. " stop=" .. tostring(callerStopErr or startedErr))
        check(1233, releaseOK == true and serverWaitOK == false and serverCode == 44,
            "server exit=" .. tostring(serverCode) .. " wait=" .. tostring(serverWaitErr)
                .. "; " .. tostring(releaseErr))
        check(1234, callerResume == true and report ~= nil
            and report.ok == false and report.result == "RPC target process exited"
            and report.pendingRPC == 0 and report.timers == 0
            and report.expected == true and report.clean == true
            and callerWaitOK == true and callerCode == 0,
            "report=" .. tostring(report and report.result or reportErr)
                .. " caller=" .. tostring(callerCode) .. " resume=" .. tostring(callerResumeErr)
                .. " wait=" .. tostring(callerWaitErr))
    end

    do
        local readyTopic = "nyx_ipc_lifecycle_ready_killed_" .. token
        local consumedTopic = "nyx_ipc_lifecycle_consumed_killed_" .. token
        local releaseTopic = "nyx_ipc_lifecycle_release_killed_" .. token
        local replyTopic = "nyx_ipc_lifecycle_reply_killed_" .. token
        local server = makeServer("caller-killed", "late-reply-after-release", readyTopic,
            consumedTopic, releaseTopic, replyTopic)
        local ready = receive(readyTopic, 2)
        local caller, _, started, startedErr, callerWaiting, callerState =
            startCaller("caller-killed", server, 10, "timeout")
        local consumed, consumedErr = receive(consumedTopic, 2)
        local waitingAfterDispatch, dispatchState = waitState(caller, "waiting", 2)
        local killOK, killErr = sys.proc.signal(caller, SIGKILL)
        local callerWaitOK, callerCode, callerWaitErr, callerCleanup = waitExit(caller, 2)
        local remaining = callerCleanup and callerCleanup.quotaRemaining or {}
        local releaseOK, releaseErr = sys.ipc.send(server, releaseTopic, { release = true })
        local replyReport, replyErr = receive(replyTopic, 2)
        local serverWaitOK, serverCode, serverWaitErr = waitExit(server, 2)

        check(1241, ready ~= nil and started ~= nil and consumed ~= nil
            and consumed.consumed == true and waitingAfterDispatch == true,
            "caller/server did not reach in-flight state: " .. tostring(consumedErr)
                .. "; " .. tostring(callerState or dispatchState) .. "; " .. tostring(startedErr))
        check(1242, killOK == true and callerWaitOK == false and callerCode == 137,
            "caller kill=" .. tostring(killErr) .. " wait=" .. tostring(callerWaitErr))
        check(1243, type(remaining.pending_rpc) == "number" and remaining.pending_rpc == 0
            and type(remaining.timers) == "number" and remaining.timers == 0,
            "caller cleanup quota pending_rpc=" .. tostring(remaining.pending_rpc)
                .. " timers=" .. tostring(remaining.timers))
        check(1244, releaseOK == true and replyReport ~= nil
            and replyReport.replyOK == false
            and tostring(replyReport.replyErr):find("Invalid or expired RPC request", 1, true) ~= nil
            and serverWaitOK == true and serverCode == 0,
            "reply after caller death=" .. tostring(replyReport and replyReport.replyErr or replyErr)
                .. " server=" .. tostring(serverCode) .. "; " .. tostring(serverWaitErr)
                .. "; " .. tostring(releaseErr))
    end

    do
        local readyTopic = "nyx_ipc_lifecycle_ready_multi_" .. token
        local consumedTopic = "nyx_ipc_lifecycle_consumed_multi_" .. token
        local releaseTopic = "nyx_ipc_lifecycle_release_multi_" .. token
        local serverReportTopic = "nyx_ipc_lifecycle_server_multi_" .. token
        local server = makeConcurrentServer("multi", readyTopic, consumedTopic,
            releaseTopic, serverReportTopic)
        local ready = receive(readyTopic, 2)
        local firstCaller, firstReportTopic, firstStarted, firstStartErr, firstWaiting, firstState =
            startCaller("multi-first", server, 5, "reply-first")
        local secondCaller, secondReportTopic, secondStarted, secondStartErr, secondWaiting, secondState =
            startCaller("multi-second", server, 5, "reply-second")
        local consumed, consumedErr = receive(consumedTopic, 3)
        local activeStats = sys.ipc.stats()
        local releaseOK, releaseErr = sys.ipc.send(server, releaseTopic, { release = true })
        local firstReport, firstReportErr = receive(firstReportTopic, 3)
        local secondReport, secondReportErr = receive(secondReportTopic, 3)
        local serverReport, serverReportErr = receive(serverReportTopic, 2)
        local firstWaitOK, firstCode, firstWaitErr = waitExit(firstCaller, 2)
        local secondWaitOK, secondCode, secondWaitErr = waitExit(secondCaller, 2)
        local serverWaitOK, serverCode, serverWaitErr = waitExit(server, 2)

        check(1251, ready ~= nil and consumed ~= nil and consumed.count == 2
            and firstStarted ~= nil and secondStarted ~= nil,
            "server did not consume both requests: " .. tostring(consumedErr)
                .. "; " .. tostring(firstStartErr) .. "; " .. tostring(secondStartErr))
        check(1252, firstWaiting == true and secondWaiting == true,
            "caller states: first=" .. tostring(firstState) .. " second=" .. tostring(secondState))
        check(1253, activeStats and activeStats.rpcStates
            and activeStats.rpcStates.in_flight >= 2 and activeStats.pendingRpc >= 2,
            "diagnostics did not report both in-flight RPCs")
        check(1254, firstReport ~= nil and firstReport.expected == true
            and firstReport.clean == true and firstReport.result
            and firstReport.result.value == "first-caller"
            and firstWaitOK == true and firstCode == 0,
            "first caller result=" .. tostring(firstReport and firstReport.result and firstReport.result.value or firstReportErr)
                .. " exit=" .. tostring(firstCode) .. "; " .. tostring(firstWaitErr))
        check(1255, secondReport ~= nil and secondReport.expected == true
            and secondReport.clean == true and secondReport.result
            and secondReport.result.value == "second-caller"
            and secondWaitOK == true and secondCode == 0,
            "second caller result=" .. tostring(secondReport and secondReport.result and secondReport.result.value or secondReportErr)
                .. " exit=" .. tostring(secondCode) .. "; " .. tostring(secondWaitErr))
        check(1256, releaseOK == true and serverReport ~= nil
            and serverReport.firstOK == true and serverReport.secondOK == true
            and serverWaitOK == true and serverCode == 0,
            "server reverse replies failed: " .. tostring(serverReportErr)
                .. " exit=" .. tostring(serverCode) .. "; " .. tostring(serverWaitErr)
                .. "; " .. tostring(releaseErr))
    end

    do
        local readyTopic = "nyx_ipc_lifecycle_ready_poll_" .. token
        local consumedTopic = "nyx_ipc_lifecycle_consumed_poll_" .. token
        local triggerTopic = "nyx_ipc_lifecycle_trigger_poll_" .. token
        local serverReportTopic = "nyx_ipc_lifecycle_server_poll_report_" .. token
        local server = makeServer("poll", "poll-reply", readyTopic,
            consumedTopic, triggerTopic, serverReportTopic)
        local ready = receive(readyTopic, 2)
        local caller, callerReportTopic, started, startedErr, callerWaiting, callerState =
            startCaller("poll", server, 2, "reply")
        local triggerOK, triggerErr = sys.ipc.send(server, triggerTopic, { poll = true })
        local consumed, consumedErr = receive(consumedTopic, 2)
        local serverReport, serverReportErr = receive(serverReportTopic, 2)
        local callerReport, callerReportErr = receive(callerReportTopic, 2)
        local callerWaitOK, callerCode, callerWaitErr = waitExit(caller, 2)
        local serverWaitOK, serverCode = waitExit(server, 2)

        check(1261, ready ~= nil and started ~= nil and callerWaiting == true
            and triggerOK == true and consumed ~= nil and consumed.consumed == true,
            "poll dispatch did not consume queued RPC: " .. tostring(startedErr or consumedErr)
                .. "; " .. tostring(callerState or triggerErr))
        check(1262, serverReport ~= nil and serverReport.replyOK == true
            and serverWaitOK == true and serverCode == 0,
            "poll-consumed envelope could not be replied to: "
                .. tostring(serverReport and serverReport.replyErr or serverReportErr)
                .. "; server=" .. tostring(serverCode))
        check(1263, callerReport ~= nil and callerReport.expected == true
            and callerReport.clean == true and callerReport.pendingRPC == 0
            and callerReport.timers == 0 and callerWaitOK == true and callerCode == 0,
            "poll RPC caller result/quota mismatch: "
                .. tostring(callerReport and callerReport.result or callerReportErr)
                .. "; caller=" .. tostring(callerCode) .. "; " .. tostring(callerWaitErr))
    end
end, function(err)
    return tostring(err)
end)

cleanup()

if not runOK then
    log("E:" .. tostring(runError))
    allPassed = false
end

if not allPassed then
    sys.proc.exit(1)
end
sys.proc.exit(0)
