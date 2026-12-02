-- Per-process IPC/RPC syscall API. IPC transport and RPC state are owned by
-- NYXOS-FILE id=syscall_ipc kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing syscall component dependency: " .. name, 2)
        end
        return value
    end

    local IPCManager = dependency("IPCManager")
    local RegistryManager = dependency("RegistryManager")
    local IpcUtils = dependency("IpcUtils")
    local QuotaManager = dependency("QuotaManager")
    local ProcessCatalog = dependency("ProcessCatalog")
    local TimeoutPolicy = dependency("TimeoutPolicy")
    local collectIpcDiagnostics = dependency("collectIpcDiagnostics")
    local isReservedIpcTopic = dependency("isReservedIpcTopic")
    local klog = dependency("klog")
    local TimerManager = dependency("TimerManager")

    return function(proc, requireCap)
        if type(proc) ~= "table" then
            error("Syscall component requires a process record", 2)
        end
        return {
            send = function(targetPid, topic, payload)
                local topicOk, topicErr = IpcUtils.validateTopic(topic)
                if not topicOk then return false, topicErr end
                if isReservedIpcTopic(topic) then
                    return false, "Reserved kernel IPC topic"
                end
                return IPCManager.deliver(targetPid, proc.pid, topic, payload)
            end,
            publish = function(topic, payload)
                local topicOk, topicErr = IpcUtils.validateTopic(topic)
                if not topicOk then return 0, topicErr end
                if isReservedIpcTopic(topic) then
                    return 0, "Reserved kernel IPC topic"
                end
                return IPCManager.publish(proc.pid, topic, payload)
            end,
            subscribe = function(topic)
                local topicOk, topicErr = IpcUtils.validateTopic(topic)
                if not topicOk then return false, topicErr end
                return IPCManager.subscribe(proc, topic)
            end,
            unsubscribe = function(topic)
                local topicOk, topicErr = IpcUtils.validateTopic(topic)
                if not topicOk then return false, topicErr end
                return IPCManager.unsubscribe(proc, topic)
            end,
            poll = function(topicFilter)
                if topicFilter ~= nil then
                    local ok, err = IpcUtils.validateTopic(topicFilter)
                    if not ok then return nil, err end
                end
                return IPCManager.takeMailboxMessage(proc, topicFilter)
            end,
            recv = function(timeout, topicFilter)
                if topicFilter ~= nil then
                    local ok, err = IpcUtils.validateTopic(topicFilter)
                    if not ok then return nil, err end
                end
                local duration, hasTimeout, timeoutErr = TimeoutPolicy.normalize(timeout, nil, true)
                if timeoutErr ~= nil then
                    return nil, "Invalid IPC timeout: " .. tostring(timeoutErr)
                end

                local function tryPop(maxMessageId)
                    return IPCManager.takeMailboxMessage(proc, topicFilter, nil, nil, maxMessageId)
                end

                local existing = tryPop()
                if existing then return existing end

                local timerId = hasTimeout and TimerManager.start(proc, duration) or nil
                while true do
                    local eventName, eventParam = coroutine.yield(
                        timerId and "__ipc_or_timer__" or "__ipc__")
                    local timerRecord = timerId and TimerManager.getRecord(proc, timerId) or nil
                    local timerFired = (timerRecord and timerRecord.fired == true)
                        or (timerId ~= nil and eventName == "timer" and eventParam == timerId)
                    local messageBoundary = timerFired
                        and timerRecord and timerRecord.messageIdBoundary or nil
                    if timerFired and messageBoundary == nil then messageBoundary = 0 end

                    local message = tryPop(timerFired and messageBoundary or nil)
                    if message then
                        if timerId then
                            local released, releaseErr = TimerManager.release(proc, timerId, "timer cancelled")
                            if not released and releaseErr then
                                klog("WARN", "IPC", "Receive timer cleanup deferred: " .. tostring(releaseErr))
                            end
                        end
                        return message
                    end
                    if timerFired then
                        if timerId then
                            local released, releaseErr = TimerManager.release(proc, timerId, "timer fired")
                            if not released and releaseErr then
                                klog("WARN", "IPC", "Receive timer cleanup deferred: " .. tostring(releaseErr))
                            end
                        end
                        return nil, "timeout"
                    end
                end
            end,
            call = function(target, method, payload, timeout)
                if type(method) ~= "string" or method == "" or #method > 128 then
                    return false, "RPC method must be a non-empty string of at most 128 bytes"
                end
                local targetPid = target
                if type(target) == "string" then
                    local resolvedPid, resolveErr = RegistryManager.resolveRpcTarget(target, method)
                    if not resolvedPid then
                        if resolveErr == "unknown" then
                            return false, "Unknown service: " .. target
                        elseif resolveErr == "not_rpc" then
                            return false, "Service '" .. target
                                .. "' is a shared API, not an RPC endpoint"
                        end
                        return false, "RPC method '" .. method
                            .. "' is not exported by service '" .. target .. "'"
                    end
                    targetPid = resolvedPid
                end
                if not IPCManager.isPositiveInteger(targetPid) then
                    return false, "Target PID must be a positive integer"
                end
                local target = ProcessCatalog.getActive(targetPid)
                if not target or target.state == "dead" then
                    return false, "Target PID not running"
                end
                if targetPid == proc.pid then
                    return false, "Cannot perform synchronous RPC to self"
                end

                local duration, hasTimeout, timeoutErr = TimeoutPolicy.normalize(timeout, 5, false)
                if not hasTimeout or timeoutErr ~= nil then
                    return false, "Invalid RPC timeout: " .. tostring(timeoutErr or "missing timeout")
                end

                local rpcLease, quotaErr = QuotaManager.acquire(proc.quotaState, "pending_rpc", 1)
                if not rpcLease then return false, quotaErr end

                local reqId = IPCManager.allocateRpcId()
                local timerOK, timerId = pcall(TimerManager.start, proc, duration)
                if not timerOK then
                    QuotaManager.release(rpcLease)
                    return false, "Cannot start RPC timeout: " .. tostring(timerId)
                end

                if not TimerManager.has(proc, timerId) then
                    TimerManager.release(proc, timerId, "RPC timer registration missing")
                    QuotaManager.release(rpcLease)
                    return false, "RPC timeout resource was not registered"
                end
                local marked, markErr = TimerManager.setField(proc, timerId, "rpcManaged", true)
                if not marked then
                    TimerManager.release(proc, timerId, "RPC timer metadata registration failed")
                    QuotaManager.release(rpcLease)
                    return false, "Cannot register RPC timer metadata: " .. tostring(markErr)
                end
                local linked, linkErr = TimerManager.setField(proc, timerId, "rpcRequestId", reqId)
                if not linked then
                    TimerManager.release(proc, timerId, "RPC timer correlation registration failed")
                    QuotaManager.release(rpcLease)
                    return false, "Cannot link RPC timeout: " .. tostring(linkErr)
                end

                local pending = {
                    id = reqId,
                    from = proc.pid,
                    to = targetPid,
                    callerPid = proc.pid,
                    quotaLease = rpcLease,
                    timerId = timerId,
                    timerReleased = false,
                    state = "queued",
                }
                local registered, registerErr = IPCManager.setPendingRpc(reqId, pending)
                if not registered then
                    TimerManager.release(proc, timerId, "RPC registration failed")
                    QuotaManager.release(rpcLease)
                    return false, registerErr or "Cannot register pending RPC"
                end

                local requestReceipt = {}
                local delivered, deliveryErr = IPCManager.deliver(targetPid, proc.pid, "__rpc_req__", {
                    id = reqId,
                    method = method,
                    data = payload,
                }, requestReceipt)
                if not delivered then
                    IPCManager.finishRpc(reqId, "RPC delivery failed")
                    return false, deliveryErr or "RPC delivery failed"
                end
                if type(requestReceipt.message) ~= "table" then
                    IPCManager.withdrawRpcRequest(reqId)
                    IPCManager.finishRpc(reqId, "RPC delivery receipt missing")
                    return false, "RPC delivery receipt unavailable"
                end
                local attached, attachErr = IPCManager.attachRequestEnvelope(reqId, requestReceipt.message)
                requestReceipt.message = nil
                if not attached then
                    IPCManager.withdrawRpcRequest(reqId)
                    IPCManager.finishRpc(reqId, "RPC request envelope attachment failed")
                    return false, attachErr or "RPC request envelope attachment failed"
                end

                local function finishPending(reason)
                    IPCManager.finishRpc(reqId, reason or "RPC call completed")
                end

                while true do
                    local current = IPCManager.getPendingRpc(reqId)
                    if not current then
                        return false, "RPC request is no longer active"
                    end
                    if current.state == "expired" then
                        finishPending("RPC call timed out")
                        return false, "RPC timeout"
                    elseif current.state == "target_exited" then
                        local terminalReason = current.terminalReason
                        finishPending("RPC target exited")
                        IPCManager.incrementMetric("rpcFailed")
                        return false, terminalReason or "RPC target process exited"
                    end

                    local response = IPCManager.takeMailboxMessage(
                        proc, "__rpc_res__", "id", reqId)
                    if response then
                        if current.state == "replied" then
                            finishPending("RPC reply consumed")
                            if response.payload.ok then
                                IPCManager.incrementMetric("rpcCompleted")
                            else
                                IPCManager.incrementMetric("rpcFailed")
                            end
                            return response.payload.ok == true, response.payload.result
                        end
                        klog("WARN", "IPC", "Discarded RPC response before terminal reply state for request "
                            .. tostring(reqId))
                    end

                    local eventName, eventParam = coroutine.yield("__ipc_or_timer__")
                    if eventName == "timer" and eventParam == timerId
                        and (current.state == "queued" or current.state == "in_flight") then
                        local timerRecord = TimerManager.getRecord(proc, timerId)
                        if timerRecord and timerRecord.fired then
                            IPCManager.expireRpcForTimer(proc, timerId)
                        end
                    end
                end
            end,
            reply = function(requestMessage, ok, result)
                if type(requestMessage) ~= "table" then
                    return false, "Invalid or expired RPC request"
                end
                local topic = rawget(requestMessage, "topic")
                local payloadData = rawget(requestMessage, "payload")
                local messageId = rawget(requestMessage, "id")
                local fromPid = rawget(requestMessage, "from")
                if topic ~= "__rpc_req__" or type(payloadData) ~= "table"
                    or not IPCManager.isPositiveInteger(messageId)
                    or not IPCManager.isPositiveInteger(fromPid) then
                    return false, "Invalid or expired RPC request"
                end
                local reqId = rawget(payloadData, "id")
                if not IPCManager.isPositiveInteger(reqId) then
                    return false, "Invalid or expired RPC request"
                end
                local validRequest, validatedReqId = IPCManager.validateRpcRequest(proc, requestMessage)
                if not validRequest or validatedReqId ~= reqId or fromPid == proc.pid then
                    return false, "Invalid or expired RPC request"
                end
                local delivered, deliveryErr = IPCManager.deliver(fromPid, proc.pid, "__rpc_res__", {
                    id = reqId,
                    ok = ok == true,
                    result = result,
                })
                if not delivered then return false, deliveryErr end

                local completed, timerErr = IPCManager.completeRpcReply(reqId)
                if not completed then
                    klog("ERROR", "IPC", "RPC state changed during reply delivery for request "
                        .. tostring(reqId))
                    return false, "RPC request is no longer active"
                end
                if timerErr then
                    klog("WARN", "IPC", "RPC reply timer cleanup deferred for request "
                        .. tostring(reqId) .. ": " .. tostring(timerErr))
                end
                return true
            end,
            stats = function()
                requireCap("monitor_read")
                return collectIpcDiagnostics()
            end,
        }
    end
end
