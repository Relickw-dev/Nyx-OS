local sys = ...
local parentPid = sys.proc.self().pid
local token = tostring(parentPid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local workerPath = "/tmp/nyx-ipc-peer-" .. token .. ".lua"
local childPid
local lifecycleChildren = {}
local lifecyclePaths = {}
local passed = true
local invalidCounter = 0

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

local function trackChild(pid)
    if pid then lifecycleChildren[#lifecycleChildren + 1] = pid end
    return pid
end

local function trackPath(path)
    lifecyclePaths[#lifecyclePaths + 1] = path
    return path
end

local function cleanup()
    if childPid and sys.proc.isAlive(childPid) then
        pcall(sys.proc.kill, childPid, sys.signals.SIGKILL)
    end
    if childPid then pcall(sys.proc.wait, childPid, 2) end

    for i = #lifecycleChildren, 1, -1 do
        local pid = lifecycleChildren[i]
        if pid and sys.proc.isAlive(pid) then
            pcall(sys.proc.kill, pid, sys.signals.SIGKILL)
        end
        if pid then pcall(sys.proc.wait, pid, 2) end
    end

    for i = #lifecyclePaths, 1, -1 do
        local path = lifecyclePaths[i]
        if path and sys.fs.exists(path) then pcall(sys.fs.delete, path) end
    end
    if sys.fs.exists(workerPath) then pcall(sys.fs.delete, workerPath) end
end

local function rejectedPayload(payload, expectedError)
    invalidCounter = invalidCounter + 1

    local topic = "nyx_ipc_invalid_"
        .. token .. "_" .. tostring(invalidCounter)

    local ok, err = sys.ipc.send(parentPid, topic, payload)

    local unexpectedMessage = sys.ipc.poll(topic)

    return ok == false
        and type(err) == "string"
        and err:find(expectedError, 1, true) ~= nil
        and unexpectedMessage == nil,
        err
end

local function spawnRpcMailboxServer(suffix, recvTimeout)
    local readyTopic = "nyx_ipc_rpc_ready_" .. token .. "_" .. suffix
    local observedTopic = "nyx_ipc_rpc_observed_" .. token .. "_" .. suffix
    local path = trackPath(workerPath .. ".server-" .. suffix .. ".lua")
    writeFile(path, [[
        local s, readyTopic, observedTopic, recvTimeout = ...
        local parent = s.proc.self().ppid
        local readyOK = s.ipc.send(parent, readyTopic, { ready = true })
        if not readyOK then s.proc.exit(31) end
        local request, recvErr = s.ipc.recv(recvTimeout, "__rpc_req__")
        s.ipc.send(parent, observedTopic, {
            received = request ~= nil,
            id = request and request.payload and request.payload.id or nil,
            recvError = recvErr,
        })
        s.proc.exit(0)
    ]])
    local pid = trackChild(assert(sys.proc.spawn("nyx_ipc_rpc_server_" .. suffix,
        path, { caps = {}, args = { readyTopic, observedTopic, recvTimeout } })))
    local ready = sys.ipc.recv(2, readyTopic)
    assert(ready and ready.payload and ready.payload.ready, "!")
    return pid, observedTopic
end

local function spawnRpcCaller(suffix, serverPid, reportTopic, timeout, startedTopic)
    local path = trackPath(workerPath .. ".caller-" .. suffix .. ".lua")
    writeFile(path, [[
        local s, targetPid, reportTopic, timeout, startedTopic = ...
        local parent = s.proc.self().ppid
        if startedTopic then
            local sent = s.ipc.send(parent, startedTopic, { started = true })
            if not sent then s.proc.exit(32) end
        end
        local ok, result = s.ipc.call(targetPid, "phase7_lifecycle_probe", {
            operation = "must-not-be-dispatched-after-timeout",
        }, timeout)
        s.ipc.send(parent, reportTopic, { ok = ok, result = result })
        s.proc.exit(0)
    ]])
    return trackChild(assert(sys.proc.spawn("nyx_ipc_rpc_caller_" .. suffix,
        path, { caps = {}, args = { serverPid, reportTopic, timeout, startedTopic } })))
end


local runOK, runError = xpcall(function()

    local reservedSend, reservedSendErr =
        sys.ipc.send(parentPid, "proc.signal", {})

    local reservedRpc, reservedRpcErr =
        sys.ipc.send(parentPid, "__rpc_req__", {})

    local reservedPublish, reservedPublishErr =
        sys.ipc.publish("__rpc_res__", {})

    check(72,
        reservedSend == false
        and tostring(reservedSendErr):find(
            "Reserved kernel IPC topic", 1, true) ~= nil)

    check(77,
        reservedRpc == false
        and tostring(reservedRpcErr):find(
            "Reserved kernel IPC topic", 1, true) ~= nil)

    check(82,
        reservedPublish == 0
        and tostring(reservedPublishErr):find(
            "Reserved kernel IPC topic", 1, true) ~= nil)

    local metaPayload = setmetatable({ value = 1 }, {})

    check(89,
        rejectedPayload(
            metaPayload,
            "must not have metatables"
        ))

    local cyclic = {}
    cyclic.self = cyclic

    check(98,
        rejectedPayload(cyclic, "cyclic table"))

    check(101,
        rejectedPayload(function() end, "unsupported type: function"))

    check(104,
        rejectedPayload(math.huge, "non-finite number"))

    local deep = {}
    local cursor = deep

    for i = 1, 9 do
        cursor.next = {}
        cursor = cursor.next
    end

    check(115,
        rejectedPayload(deep, "maximum depth exceeded"))

    local oversizedTable = {}

    for i = 1, 513 do
        oversizedTable[i] = true
    end

    check(124,
        rejectedPayload(oversizedTable, "entry budget exceeded"))

    local oversizedString = string.rep("X", 16385)

    check(129,
        rejectedPayload(oversizedString, "string budget exceeded"))

    local dataTopic = "nyx_ipc_data_" .. token
    local readyTopic = "nyx_ipc_ready_" .. token
    local dataReplyTopic = "nyx_ipc_data_reply_" .. token
    local rpcReportTopic = "nyx_ipc_rpc_report_" .. token

    local workerSource = [[
        local s, dataTopic, readyTopic,
            dataReplyTopic, rpcReportTopic = ...

        local parent = s.proc.self().ppid

        local readyOK = s.ipc.send(parent, readyTopic, {
            ready = true
        })

        if not readyOK then
            s.proc.exit(10)
        end

        local message = s.ipc.recv(5, dataTopic)

        if not message then
            s.ipc.send(parent, dataReplyTopic, {
                error = "Data message timeout"
            })
            s.proc.exit(11)
        end

        
        
        s.ipc.send(parent, dataReplyTopic, {
            envelopeFrom = message.from,
            claimedFrom = message.payload.from,
            nestedValue = message.payload.nested.value,
            firstElement = message.payload.nested.list[1],
            marker = message.payload.marker,
        })

        
        local req = s.ipc.recv(5, "__rpc_req__")

        if not req then
            s.ipc.send(parent, rpcReportTopic, {
                error = "RPC request timeout"
            })
            s.proc.exit(12)
        end

        
        local fakeIdOK, fakeIdErr = s.ipc.reply({
            from = req.from,
            payload = {
                id = req.payload.id + 1000000
            }
        }, true, "FORGED_ID")

        
        local fakeSenderOK, fakeSenderErr = s.ipc.reply({
            from = req.from + 1,
            payload = {
                id = req.payload.id
            }
        }, true, "FORGED_SENDER")

        
        local realReplyOK, realReplyErr =
            s.ipc.reply(req, true, {
                echo = req.payload.data
            })

        s.ipc.send(parent, rpcReportTopic, {
            fakeIdAccepted = fakeIdOK,
            fakeSenderAccepted = fakeSenderOK,
            realReplyAccepted = realReplyOK,
            fakeIdError = fakeIdErr,
            fakeSenderError = fakeSenderErr,
            realReplyError = realReplyErr,
        })

        s.proc.exit(0)
    ]]

    writeFile(workerPath, workerSource)

    childPid = assert(sys.proc.spawn(
        "nyx_ipc_test_peer",
        workerPath,
        {
            caps = {},
            args = {
                dataTopic,
                readyTopic,
                dataReplyTopic,
                rpcReportTopic,
            },
        }
    ))

    local ready = sys.ipc.recv(3, readyTopic)

    assert(ready and ready.payload and ready.payload.ready,
        "!")

    local payload = {
        from = 987654321,
        nested = {
            value = 7,
            list = { "ORIGINAL_A", "ORIGINAL_B" },
        },
        marker = "ORIGINAL_MARKER",
    }

    local sent, sendErr = sys.ipc.send(
        childPid, dataTopic, payload)

    assert(sent, "!")

    payload.from = 1
    payload.nested.value = 999
    payload.nested.list[1] = "MUTATED"
    payload.marker = "MUTATED_MARKER"

    local returned = sys.ipc.recv(3, dataReplyTopic)

    assert(returned and returned.payload,
        "!")

    local result = returned.payload

    check(261,
        result.envelopeFrom == parentPid)

    check(264,
        result.claimedFrom == 987654321)

    check(267,
        result.nestedValue == 7)

    check(270,
        result.firstElement == "ORIGINAL_A")

    check(273,
        result.marker == "ORIGINAL_MARKER")

    local pubTopic = "nyx_ipc_pub_" .. token

    local subscribed = sys.ipc.subscribe(pubTopic)

    local pubPayload = {
        nested = { value = 42 }
    }

    local delivered, dropped =
        sys.ipc.publish(pubTopic, pubPayload)

    pubPayload.nested.value = 999

    local pubMessage = sys.ipc.poll(pubTopic)

    local unsubscribed = sys.ipc.unsubscribe(pubTopic)

    check(293, subscribed == true)

    check(295,
        delivered == 1 and dropped == 0)

    check(298,
        pubMessage ~= nil
        and pubMessage.payload.nested.value == 42)

    check(302, unsubscribed == true)

    local fakeReply = sys.ipc.reply({
        from = parentPid,
        payload = { id = 999999999 }
    }, true, "FAKE")

    check(309,
        fakeReply == false)

    local rpcOK, rpcResult = sys.ipc.call(
        childPid,
        "echo",
        { value = "NYXOS_RPC_ORIGINAL" },
        4
    )

    check(319,
        rpcOK == true
        and rpcResult ~= nil
        and rpcResult.echo ~= nil
        and rpcResult.echo.value == "NYXOS_RPC_ORIGINAL")

    local rpcServiceName = "nyx_ipc_rpcsvc_" .. token
    local rpcReadyTopic = "nyx_ipc_rpcsvc_ready_" .. token
    local rpcServicePath = trackPath(workerPath .. ".rpc-service.lua")
    writeFile(rpcServicePath, [[
        local s, serviceName, readyTopic = ...
        local parent = s.proc.self().ppid
        local ok, err = s.registry.registerRPC(serviceName, { "ping" })
        s.ipc.send(parent, readyTopic, { ok = ok, err = err })
        if not ok then s.proc.exit(38) end
        while true do
            local request = s.ipc.recv(nil, "__rpc_req__")
            if request and request.payload and request.payload.method == "ping" then
                local data = request.payload.data
                s.ipc.reply(request, true, { pong = true, echo = data })
            end
        end
    ]])
    local rpcServicePid = trackChild(assert(sys.proc.spawn(
        "nyx_ipc_rpc_service", rpcServicePath,
        { caps = {}, args = { rpcServiceName, rpcReadyTopic } })))
    local rpcServiceReady = sys.ipc.recv(2, rpcReadyTopic)
    local rpcDescription = sys.registry.describe(rpcServiceName)
    local legacyRpcName = "nyx_ipc_legacy_rpc_" .. token
    local legacyRpcDescriptor, legacyRpcDescriptorErr =
        sys.registry.register(legacyRpcName, {
            rpc = true, methods = { "ping" },
        })
    local legacyRpcDescription = sys.registry.describe(legacyRpcName)
    local legacyRpcRemoved = sys.registry.unregister(legacyRpcName)
    local rpcUndeclaredOK, rpcUndeclaredErr =
        sys.ipc.call(rpcServiceName, "drop", nil, 1)
    local namedRpcOK, namedRpcResult = sys.ipc.call(
        rpcServiceName, "ping", { value = "registered-rpc" }, 3)

    check(327,
        rpcServiceReady ~= nil and rpcServiceReady.payload
        and rpcServiceReady.payload.ok == true)
    local rpcDescriptor = sys.registry.get(rpcServiceName)
    local rpcMethodsReadOnly = rpcDescriptor ~= nil
        and not pcall(function() rpcDescriptor.methods[1] = "drop" end)
    check(330,
        type(rpcDescription) == "table"
        and rpcDescription.mode == "rpc"
        and rpcDescription.owner == rpcServicePid
        and type(rpcDescription.methods) == "table"
        and rpcDescription.methods[1] == "ping"
        and type(rpcDescriptor) == "table"
        and rpcDescriptor.rpc == true
        and rpcDescriptor.methods[1] == "ping"
        and rpcMethodsReadOnly)
    check(334,
        legacyRpcDescriptor == true
        and legacyRpcDescription ~= nil
        and legacyRpcDescription.mode == "rpc"
        and legacyRpcDescription.methods[1] == "ping"
        and legacyRpcRemoved == true,
        legacyRpcDescriptorErr)
    check(339,
        rpcUndeclaredOK == false
        and tostring(rpcUndeclaredErr):find("not exported", 1, true) ~= nil)
    check(342,
        namedRpcOK == true and namedRpcResult
        and namedRpcResult.pong == true
        and namedRpcResult.echo.value == "registered-rpc")

    local malformedLegacyRpcOK, malformedLegacyRpcErr = sys.registry.register(
        "nyx_ipc_malformed_legacy_rpc_" .. token, { rpc = true })
    check(347,
        malformedLegacyRpcOK == false
        and tostring(malformedLegacyRpcErr):find("RPC methods", 1, true) ~= nil,
        "malformed legacy RPC descriptor must not fall through to shared mode")

    local duplicateRpcOK, duplicateRpcErr = sys.registry.registerRPC(
        "nyx_ipc_duplicate_methods_" .. token, { "ping", "ping" })
    local sparseRpcOK, sparseRpcErr = sys.registry.registerRPC(
        "nyx_ipc_sparse_methods_" .. token, { [1] = "ping", [3] = "drop" })
    local invalidRpcOK, invalidRpcErr = sys.registry.registerRPC(
        "nyx_ipc_invalid_method_" .. token, { "bad-method" })
    local emptyRpcOK, emptyRpcErr = sys.registry.registerRPC(
        "nyx_ipc_empty_methods_" .. token, {})
    local tooManyRpcMethods = {}
    for index = 1, 33 do
        tooManyRpcMethods[index] = "method" .. tostring(index)
    end
    local tooManyRpcOK, tooManyRpcErr = sys.registry.registerRPC(
        "nyx_ipc_too_many_methods_" .. token, tooManyRpcMethods)
    check(343,
        duplicateRpcOK == false
        and tostring(duplicateRpcErr):find("Duplicate RPC method", 1, true) ~= nil
        and sparseRpcOK == false
        and tostring(sparseRpcErr):find("contiguous", 1, true) ~= nil
        and invalidRpcOK == false
        and tostring(invalidRpcErr):find("Invalid RPC method", 1, true) ~= nil
        and emptyRpcOK == false
        and tostring(emptyRpcErr):find("must not be empty", 1, true) ~= nil
        and tooManyRpcOK == false
        and tostring(tooManyRpcErr):find("exceeds 32", 1, true) ~= nil,
        tostring(duplicateRpcErr) .. "; " .. tostring(sparseRpcErr)
            .. "; " .. tostring(invalidRpcErr) .. "; " .. tostring(emptyRpcErr)
            .. "; " .. tostring(tooManyRpcErr))

    local exactly32Methods = {}
    for index = 1, 32 do
        exactly32Methods[index] = "method" .. tostring(index)
    end
    local exactly32Name = "nyx_ipc_exactly_32_methods_" .. token
    local exactly32OK, exactly32Err = sys.registry.registerRPC(
        exactly32Name, exactly32Methods)
    local exactly32Descriptor = sys.registry.get(exactly32Name)
    local exactly32Removed = sys.registry.unregister(exactly32Name)
    check(346,
        exactly32OK == true
        and type(exactly32Descriptor) == "table"
        and exactly32Descriptor.methods[1] == "method1"
        and exactly32Descriptor.methods[32] == "method32"
        and exactly32Removed == true,
        exactly32Err)

    local selfQuotaBefore = sys.proc.quotaStats().usage
    local selfRpcOK, selfRpcErr = sys.ipc.call(
        sys.proc.self().pid, "self_rpc_must_fail_fast", nil, 1)
    local selfQuotaAfter = sys.proc.quotaStats().usage
    check(612,
        selfRpcOK == false
        and tostring(selfRpcErr):find(
            "Cannot perform synchronous RPC to self", 1, true) ~= nil
        and selfQuotaAfter.pending_rpc == selfQuotaBefore.pending_rpc
        and selfQuotaAfter.timers == selfQuotaBefore.timers,
        selfRpcErr)

    local rpcReport = sys.ipc.recv(3, rpcReportTopic)

    assert(rpcReport and rpcReport.payload,
        "!")

    local r = rpcReport.payload

    check(332,
        r.fakeIdAccepted == false)

    check(335,
        r.fakeSenderAccepted == false)

    check(338,
        r.realReplyAccepted == true)

    local waitOK, waitCode, waitError =
        sys.proc.wait(childPid, 3)

    check(344,
        waitOK == true and waitCode == 0,
        waitError)

    local timeoutServer, timeoutObservedTopic =
        spawnRpcMailboxServer("timeout", nil)
    local timeoutStopped, timeoutStopErr =
        sys.proc.signal(timeoutServer, sys.signals.SIGSTOP)
    local timeoutReportTopic = "nyx_ipc_rpc_timeout_report_" .. token
    local timeoutCallerStartedTopic = "nyx_ipc_rpc_timeout_started_" .. token
    local timeoutCaller = spawnRpcCaller("timeout", timeoutServer,
        timeoutReportTopic, 0.25, timeoutCallerStartedTopic)
    local timeoutCallerStarted = sys.ipc.recv(2, timeoutCallerStartedTopic)
    local timeoutReport = sys.ipc.recv(3, timeoutReportTopic)
    local timeoutWaitOK, timeoutWaitCode = sys.proc.wait(timeoutCaller, 2)
    local timeoutResume, timeoutResumeErr =
        sys.proc.signal(timeoutServer, sys.signals.SIGCONT)
    local timeoutObserved, timeoutObserveErr =
        sys.ipc.recv(0.5, timeoutObservedTopic)
    local timeoutServerStillWaiting = sys.proc.isAlive(timeoutServer)
    local timeoutServerKill, timeoutServerKillErr =
        sys.proc.kill(timeoutServer, sys.signals.SIGKILL)
    local timeoutServerWaitOK, timeoutServerWaitCode =
        sys.proc.wait(timeoutServer, 2)

    check(601, timeoutStopped == true, timeoutStopErr)
    check(602, timeoutCallerStarted ~= nil
        and timeoutReport ~= nil and timeoutReport.payload
        and timeoutReport.payload.ok == false
        and tostring(timeoutReport.payload.result):find("RPC timeout", 1, true) ~= nil
        and timeoutWaitOK == true and timeoutWaitCode == 0,
        timeoutReport and timeoutReport.payload and timeoutReport.payload.result)
    check(603, timeoutResume == true, timeoutResumeErr)
    check(604, timeoutObserved == nil and timeoutObserveErr == "timeout"
        and timeoutServerStillWaiting == true
        and timeoutServerKill == true
        and timeoutServerWaitOK == false and timeoutServerWaitCode == 137,
        timeoutObserved and timeoutObserved.payload and timeoutObserved.payload.recvError
            or timeoutServerKillErr)

    local exitServer, exitObservedTopic =
        spawnRpcMailboxServer("caller_exit", nil)
    local exitStopped, exitStopErr = sys.proc.signal(exitServer, sys.signals.SIGSTOP)
    local callerStartedTopic = "nyx_ipc_rpc_caller_started_" .. token
    local exitCaller = spawnRpcCaller("caller_exit", exitServer,
        "nyx_ipc_rpc_exit_report_" .. token, 10, callerStartedTopic)
    local callerStarted = sys.ipc.recv(2, callerStartedTopic)
    if callerStarted then sys.proc.sleep(0.1) end
    local exitKillOK, exitKillErr = sys.proc.kill(exitCaller, sys.signals.SIGKILL)
    local exitWaitOK, exitCode = sys.proc.wait(exitCaller, 2)
    local exitResume, exitResumeErr = sys.proc.signal(exitServer, sys.signals.SIGCONT)
    local exitObserved, exitObserveErr =
        sys.ipc.recv(0.5, exitObservedTopic)
    local exitServerStillWaiting = sys.proc.isAlive(exitServer)
    local exitServerKill, exitServerKillErr =
        sys.proc.kill(exitServer, sys.signals.SIGKILL)
    local exitServerWaitOK, exitServerWaitCode = sys.proc.wait(exitServer, 2)

    check(605, exitStopped == true and callerStarted ~= nil,
        "stop=" .. tostring(exitStopErr) .. " started=" .. tostring(callerStarted ~= nil))
    check(606, exitKillOK == true and exitWaitOK == false and exitCode == 137,
        exitKillErr)
    check(607, exitResume == true, exitResumeErr)
    check(608, exitObserved == nil and exitObserveErr == "timeout"
        and exitServerStillWaiting == true
        and exitServerKill == true
        and exitServerWaitOK == false and exitServerWaitCode == 137,
        exitObserved and exitObserved.payload and exitObserved.payload.recvError
            or exitServerKillErr)

    local endpointTopic = "nyx_ipc_ephemeral_endpoint_" .. token
    local endpointReadyTopic = "nyx_ipc_endpoint_ready_" .. token
    local endpointPath = trackPath(workerPath .. ".endpoint.lua")
    local endpointObservedTopic = "nyx_ipc_endpoint_observed_" .. token
    writeFile(endpointPath, [[
        local s, topic, readyTopic, observedTopic = ...
        local parent = s.proc.self().ppid
        local ok = s.ipc.subscribe(topic)
        if not ok then s.proc.exit(35) end
        s.ipc.send(parent, readyTopic, { subscribed = true })
        local probe = s.ipc.recv(2, topic)
        s.ipc.send(parent, observedTopic, {
            received = probe ~= nil,
            topic = probe and probe.topic or nil,
        })
        s.ipc.recv(nil, "nyx_ipc_endpoint_hold")
        s.proc.exit(0)
    ]])
    local endpointPid = trackChild(assert(sys.proc.spawn("nyx_ipc_ephemeral_endpoint",
        endpointPath, { caps = {}, args = { endpointTopic, endpointReadyTopic, endpointObservedTopic } })))
    local endpointReady = sys.ipc.recv(2, endpointReadyTopic)
    local endpointDeliveredBefore, endpointDroppedBefore =
        sys.ipc.publish(endpointTopic, { probe = true })
    local endpointObserved = sys.ipc.recv(2, endpointObservedTopic)
    local endpointKill, endpointKillErr = sys.proc.kill(endpointPid, sys.signals.SIGKILL)
    local endpointWaitOK, endpointWaitCode, _, endpointCleanup = sys.proc.wait(endpointPid, 2)
    local endpointDeliveredAfter, endpointDroppedAfter =
        sys.ipc.publish(endpointTopic, { probe = true })
    local endpointQuotaBefore = endpointCleanup and endpointCleanup.quotaBefore
        and endpointCleanup.quotaBefore.ipc_subscriptions
    local endpointQuotaAfter = endpointCleanup and endpointCleanup.quotaRemaining
        and endpointCleanup.quotaRemaining.ipc_subscriptions

    check(613, endpointReady ~= nil and endpointReady.payload
        and endpointReady.payload.subscribed == true
        and endpointDeliveredBefore == 1 and endpointDroppedBefore == 0
        and endpointObserved ~= nil and endpointObserved.payload
        and endpointObserved.payload.received == true
        and endpointObserved.payload.topic == endpointTopic,
        "delivered=" .. tostring(endpointDeliveredBefore))
    check(614, endpointKill == true and endpointWaitOK == false and endpointWaitCode == 137,
        endpointKillErr)
    check(615, endpointDeliveredAfter == 0 and endpointDroppedAfter == 0
        and type(endpointQuotaBefore) == "number" and endpointQuotaBefore >= 1
        and endpointQuotaAfter == 0,
        "subscription quota before=" .. tostring(endpointQuotaBefore)
            .. " after=" .. tostring(endpointQuotaAfter))

    local lateReadyTopic = "nyx_ipc_rpc_late_ready_" .. token
    local lateConsumedTopic = "nyx_ipc_rpc_late_consumed_" .. token
    local lateReplyTopic = "nyx_ipc_rpc_late_reply_" .. token
    local lateServerPath = trackPath(workerPath .. ".server-late.lua")
    writeFile(lateServerPath, [[
        local s, readyTopic, consumedTopic, replyTopic = ...
        local parent = s.proc.self().ppid
        s.ipc.send(parent, readyTopic, { ready = true })
        local request = s.ipc.recv(3, "__rpc_req__")
        if not request then s.proc.exit(36) end
        s.ipc.send(parent, consumedTopic, { id = request.payload.id })
        s.proc.sleep(0.5)
        local replyOK, replyErr = s.ipc.reply(request, true, { late = true })
        s.ipc.send(parent, replyTopic, { ok = replyOK, err = replyErr })
        s.proc.exit(0)
    ]])
    local lateServer = trackChild(assert(sys.proc.spawn("nyx_ipc_rpc_late_reply",
        lateServerPath, { caps = {}, args = { lateReadyTopic, lateConsumedTopic, lateReplyTopic } })))
    local lateReady = sys.ipc.recv(2, lateReadyTopic)
    local lateCallerReportTopic = "nyx_ipc_rpc_late_caller_" .. token
    local lateCaller = spawnRpcCaller("late", lateServer,
        lateCallerReportTopic, 0.2)
    local lateConsumed = sys.ipc.recv(2, lateConsumedTopic)
    local lateCallerReport = sys.ipc.recv(2, lateCallerReportTopic)
    local lateReply = sys.ipc.recv(2, lateReplyTopic)
    local lateCallerWaitOK, lateCallerWaitCode = sys.proc.wait(lateCaller, 2)
    local lateServerWaitOK, lateServerWaitCode = sys.proc.wait(lateServer, 2)

    check(616, lateReady ~= nil and lateConsumed ~= nil
        and lateConsumed.payload and type(lateConsumed.payload.id) == "number",
        "server did not consume the RPC before caller timeout")
    check(617, lateCallerReport ~= nil and lateCallerReport.payload
        and lateCallerReport.payload.ok == false
        and tostring(lateCallerReport.payload.result):find("RPC timeout", 1, true) ~= nil
        and lateCallerWaitOK == true and lateCallerWaitCode == 0,
        lateCallerReport and lateCallerReport.payload and lateCallerReport.payload.result)
    check(618, lateReply ~= nil and lateReply.payload
        and lateReply.payload.ok == false
        and tostring(lateReply.payload.err):find("Invalid or expired RPC request", 1, true) ~= nil
        and lateServerWaitOK == true and lateServerWaitCode == 0,
        lateReply and lateReply.payload and lateReply.payload.err)

    local dyingReadyTopic = "nyx_ipc_rpc_dying_ready_" .. token
    local dyingPath = trackPath(workerPath .. ".server-dying.lua")
    writeFile(dyingPath, [[
        local s, readyTopic = ...
        local parent = s.proc.self().ppid
        s.ipc.send(parent, readyTopic, { ready = true })
        local request = s.ipc.recv(3, "__rpc_req__")
        if not request then s.proc.exit(33) end
        s.proc.exit(44)
    ]])
    local dyingServer = trackChild(assert(sys.proc.spawn("nyx_ipc_rpc_dying",
        dyingPath, { caps = {}, args = { dyingReadyTopic } })))
    local dyingReady = sys.ipc.recv(2, dyingReadyTopic)
    local dyingReportTopic = "nyx_ipc_rpc_dying_report_" .. token
    local dyingCaller = spawnRpcCaller("dying", dyingServer,
        dyingReportTopic, 5)
    local dyingReport = sys.ipc.recv(3, dyingReportTopic)
    local dyingCallerWaitOK, dyingCallerWaitCode = sys.proc.wait(dyingCaller, 2)
    local dyingServerWaitOK, dyingServerWaitCode = sys.proc.wait(dyingServer, 2)
    check(609, dyingReady ~= nil, "target did not become ready")
    check(610, dyingReport ~= nil and dyingReport.payload
        and dyingReport.payload.ok == false
        and tostring(dyingReport.payload.result):find("RPC target process exited", 1, true) ~= nil
        and dyingCallerWaitOK == true and dyingCallerWaitCode == 0,
        dyingReport and dyingReport.payload and dyingReport.payload.result)
    check(611, dyingServerWaitOK == false and dyingServerWaitCode == 44,
        "target exit=" .. tostring(dyingServerWaitCode))

    local providerName = "nyx_ipc_ephemeral_provider_" .. token
    local providerReadyTopic = "nyx_ipc_provider_ready_" .. token
    local providerPath = trackPath(workerPath .. ".provider.lua")
    writeFile(providerPath, [[
        local s, name, readyTopic, holdTopic = ...
        local parent = s.proc.self().ppid
        local ok, err = s.registry.register(name, {
            ping = function() return true end,
        })
        s.ipc.send(parent, readyTopic, { ok = ok == true, err = err })
        if not ok then s.proc.exit(37) end
        s.ipc.recv(nil, holdTopic)
        s.proc.exit(0)
    ]])
    local providerPid = trackChild(assert(sys.proc.spawn("nyx_ipc_ephemeral_provider",
        providerPath, { caps = {}, args = { providerName, providerReadyTopic,
            "nyx_ipc_provider_hold_" .. token } })))
    local providerReady = sys.ipc.recv(2, providerReadyTopic)
    local providerApiBefore = sys.registry.get(providerName)
    local providerOwnerBefore = sys.registry.owner(providerName)
    local providerDescription = sys.registry.describe(providerName)
    local sharedRpcOK, sharedRpcErr = sys.ipc.call(providerName, "ping", nil, 1)
    local providerProbeOK = type(providerApiBefore) == "table"
        and providerApiBefore.ping() == true
    local providerKillOK = true
    local providerKillErr = nil
    if sys.proc.isAlive(providerPid) then
        providerKillOK, providerKillErr = sys.proc.kill(providerPid, sys.signals.SIGKILL)
    end
    local providerWaitOK, providerWaitCode, _, providerCleanup =
        sys.proc.wait(providerPid, 2)
    local providerApiAfter = sys.registry.get(providerName)
    local providerOwnerAfter = sys.registry.owner(providerName)
    local providerQuotaBefore = providerCleanup and providerCleanup.quotaBefore
        and providerCleanup.quotaBefore.registry_entries
    local providerQuotaAfter = providerCleanup and providerCleanup.quotaRemaining
        and providerCleanup.quotaRemaining.registry_entries

    check(619, providerReady ~= nil and providerReady.payload
        and providerReady.payload.ok == true and providerProbeOK
        and providerOwnerBefore == providerPid,
        providerReady and providerReady.payload and providerReady.payload.err)
    check(622,
        providerDescription ~= nil and providerDescription.mode == "shared"
        and sharedRpcOK == false
        and tostring(sharedRpcErr):find("shared API", 1, true) ~= nil,
        sharedRpcErr)
    check(620, providerKillOK == true and providerWaitOK == false
        and providerWaitCode == 137, providerKillErr)
    check(621, providerApiAfter == nil and providerOwnerAfter == nil
        and type(providerQuotaBefore) == "number" and providerQuotaBefore >= 1
        and providerQuotaAfter == 0,
        "registry provider survived owner exit or registry quota was retained")

end, function(err)
    return tostring(err)
end)

cleanup()

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

if runOK and passed then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
