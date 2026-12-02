-- Kernel IPC transport and RPC lifecycle manager.
-- NYXOS-FILE id=ipc_manager kind=factory abi=2 build=nyxos-0.5.23

return function(ctx)
    if type(ctx) ~= "table" then error("IPC manager context must be a table", 2) end
    local ProcessCatalog = assert(ctx.ProcessCatalog, "IPC manager requires ProcessCatalog")
    local QuotaManager = assert(ctx.QuotaManager, "IPC manager requires QuotaManager")
    local IpcUtils = assert(ctx.IpcUtils, "IPC manager requires IpcUtils")
    local PRIORITY_TOPICS = assert(ctx.PRIORITY_TOPICS, "IPC manager requires PRIORITY_TOPICS")
    local uptime = assert(ctx.uptime, "IPC manager requires uptime")
    local enqueueInternal = assert(ctx.enqueueInternal, "IPC manager requires enqueueInternal")
    local TimerManager = assert(ctx.TimerManager, "IPC manager requires TimerManager")
    local klog = assert(ctx.klog, "IPC manager requires klog")

    local state = {
        mailboxes = {},
        subs = {},
        subscriptionLeases = {},
        pendingRpc = {},
        nextRpcId = 1,
        nextMessageId = 1,
        metrics = {
            attempted = 0,
            delivered = 0,
            dropped = 0,
            payloadBytes = 0,
            mailboxPayloadBytes = 0,
            mailboxPayloadHighWater = 0,
            payloadEntries = 0,
            mailboxPayloadEntries = 0,
            mailboxPayloadEntriesHighWater = 0,
            mailboxHighWater = 0,
            wakeupFailures = 0,
            rpcCompleted = 0,
            rpcTimedOut = 0,
            rpcFailed = 0,
        },
    }

local function releaseIpcMessageQuota(message)
    if not message or message.quotaReleased then return end
    message.quotaReleased = true
    if message.quotaLease then
        QuotaManager.release(message.quotaLease)
        message.quotaLease = nil
    end
    if message.payloadQuotaLease then
        QuotaManager.release(message.payloadQuotaLease)
        message.payloadQuotaLease = nil
    end
    if message.payloadEntriesLease then
        QuotaManager.release(message.payloadEntriesLease)
        message.payloadEntriesLease = nil
    end
    if message.metricsAccounted then
        state.metrics.mailboxPayloadBytes = math.max(0,
            state.metrics.mailboxPayloadBytes - (message.payloadBytes or 0))
        state.metrics.mailboxPayloadEntries = math.max(0,
            state.metrics.mailboxPayloadEntries - (message.payloadEntries or 0))
        message.metricsAccounted = false
    end
end

local function isPositiveInteger(value)
    return type(value) == "number" and value == value
        and value > 0 and value < math.huge and value % 1 == 0
end

local RPC_TRANSITIONS = {
    queued = { in_flight = true, expired = true, target_exited = true },
    in_flight = { expired = true, target_exited = true, replied = true },
}

local function transitionRpc(pending, nextState, reason)
    if type(pending) ~= "table" then return false end
    local allowed = RPC_TRANSITIONS[pending.state]
    if not allowed or allowed[nextState] ~= true then return false end
    pending.state = nextState
    if reason ~= nil then pending.terminalReason = reason end
    if nextState == "replied" or nextState == "expired" or nextState == "target_exited" then
        pending.requestEnvelope = nil
    end
    return true
end

local function ipcMarkRpcRequestConsumed(proc, message)
    if not proc or type(message) ~= "table" or message.topic ~= "__rpc_req__"
        or type(message.payload) ~= "table"
        or not isPositiveInteger(message.payload.id)
        or not isPositiveInteger(message.id)
        or not isPositiveInteger(message.from) then
        return false
    end
    local reqId = message.payload.id
    local pending = state.pendingRpc[reqId]
    if not pending or pending.id ~= reqId or pending.from ~= message.from
        or pending.to ~= proc.pid or pending.state ~= "queued"
        or pending.requestEnvelope ~= message
        or pending.requestMessageId ~= message.id then
        return false
    end
    return transitionRpc(pending, "in_flight")
end

local function processPid(proc)
    if type(proc) == "table" and type(proc.pid) == "number" then return proc.pid end
    if type(proc) == "number" then return proc end
    return nil
end

local function mailboxFor(procOrPid)
    local pid = processPid(procOrPid)
    if not pid then return nil end
    return state.mailboxes[pid]
end

local function registerProcess(proc)
    local pid = processPid(proc)
    if not pid or pid < 1 or pid % 1 ~= 0 then
        return false, "Mailbox registration requires a positive process PID"
    end
    if state.mailboxes[pid] ~= nil then
        return false, "Process mailbox is already registered"
    end
    state.mailboxes[pid] = {}
    return true
end

local function unregisterProcess(proc)
    local pid = processPid(proc)
    if not pid then return false, "Mailbox removal requires a process PID" end
    local mailbox = state.mailboxes[pid]
    if mailbox == nil then return true end
    if #mailbox > 0 then return false, "Cannot unregister a non-empty process mailbox" end
    state.mailboxes[pid] = nil
    return true
end

local function ipcRemoveMailbox(proc, index, consumedByProcess)
    local mailbox = mailboxFor(proc)
    if not mailbox then return nil end
    local message = table.remove(mailbox, index)
    if message then
        releaseIpcMessageQuota(message)
        if consumedByProcess == true then
            ipcMarkRpcRequestConsumed(proc, message)
        end
    end
    return message
end

local function hasMessages(proc)
    local mailbox = mailboxFor(proc)
    return mailbox ~= nil and #mailbox > 0
end

local function mailboxSnapshot(proc)
    local out = { messages = 0, payloadBytes = 0, payloadEntries = 0 }
    local mailbox = mailboxFor(proc)
    if not mailbox then return out end
    out.messages = #mailbox
    for i = 1, out.messages do
        local message = mailbox[i]
        if type(message) == "table" then
            out.payloadBytes = out.payloadBytes + (message.payloadBytes or 0)
            out.payloadEntries = out.payloadEntries + (message.payloadEntries or 0)
        end
    end
    return out
end

local function findMailboxMessage(proc, topicFilter, payloadField, payloadValue, maxMessageId)
    local mailbox = mailboxFor(proc)
    if not mailbox then return nil end
    for index = 1, #mailbox do
        local message = mailbox[index]
        local matches = type(message) == "table"
        if matches and topicFilter ~= nil then matches = message.topic == topicFilter end
        if matches and maxMessageId ~= nil then matches = message.id <= maxMessageId end
        if matches and payloadField ~= nil then
            local payload = message.payload
            matches = type(payload) == "table" and payload[payloadField] == payloadValue
        end
        if matches then return index, message end
    end
    return nil
end

local function takeMailboxMessage(proc, topicFilter, payloadField, payloadValue, maxMessageId)
    local index = findMailboxMessage(proc, topicFilter, payloadField, payloadValue, maxMessageId)
    if not index then return nil end
    return ipcRemoveMailbox(proc, index, true)
end

local function ipcWithdrawQueuedRpcRequest(reqId, pending)
    if type(reqId) ~= "number" or reqId < 1 or reqId % 1 ~= 0
        or type(pending) ~= "table" then
        return false
    end

    local target = ProcessCatalog.getActive(pending.to)
    if not target or target.state == "dead" then return false end

    local mailbox = mailboxFor(target)
    if not mailbox then return false end
    for index = #mailbox, 1, -1 do
        local message = mailbox[index]
        local payload = message and message.payload
        if message and message.topic == "__rpc_req__"
            and message.from == pending.from
            and type(payload) == "table" and payload.id == reqId then
            return ipcRemoveMailbox(target, index) ~= nil
        end
    end
    return false
end

local function ipcDeliver(targetPid, fromPid, topic, payload, deliveryReceipt)
    state.metrics.attempted = state.metrics.attempted + 1
    local target = ProcessCatalog.getActive(targetPid)
    if not target or target.state == "dead" then
        state.metrics.dropped = state.metrics.dropped + 1
        return false, "No such target process"
    end

    local targetMailbox = mailboxFor(target)
    if not targetMailbox then
        state.metrics.dropped = state.metrics.dropped + 1
        return false, "Target process mailbox is not registered"
    end

    local topicOk, topicErr = IpcUtils.validateTopic(topic)
    if not topicOk then
        state.metrics.dropped = state.metrics.dropped + 1
        return false, topicErr
    end

    local copiedPayload, payloadErr, payloadEntries, payloadBytes = IpcUtils.copyPayload(payload)
    if payloadErr then
        state.metrics.dropped = state.metrics.dropped + 1
        return false, payloadErr
    end

    local critical = PRIORITY_TOPICS[topic] == true
    local quotaKind = critical and "ipc_critical_messages" or "ipc_messages"
    local byteQuotaKind = critical and "ipc_critical_payload_bytes" or "ipc_payload_bytes"
    local entryQuotaKind = critical and "ipc_critical_payload_entries" or "ipc_payload_entries"
    local quotaLease, quotaErr = QuotaManager.acquire(target.quotaState, quotaKind, 1)
    if not quotaLease then
        state.metrics.dropped = state.metrics.dropped + 1
        return false, quotaErr or "Mailbox message quota exceeded"
    end

    local payloadQuotaLease
    if (payloadBytes or 0) > 0 then
        payloadQuotaLease, quotaErr = QuotaManager.acquire(
            target.quotaState, byteQuotaKind, payloadBytes)
        if not payloadQuotaLease then
            QuotaManager.release(quotaLease)
            state.metrics.dropped = state.metrics.dropped + 1
            return false, quotaErr or "Mailbox payload byte quota exceeded"
        end
    end

    local payloadEntriesLease
    if (payloadEntries or 0) > 0 then
        payloadEntriesLease, quotaErr = QuotaManager.acquire(
            target.quotaState, entryQuotaKind, payloadEntries)
        if not payloadEntriesLease then
            if payloadQuotaLease then QuotaManager.release(payloadQuotaLease) end
            QuotaManager.release(quotaLease)
            state.metrics.dropped = state.metrics.dropped + 1
            return false, quotaErr or "Mailbox payload entry quota exceeded"
        end
    end

    local message = {
        id = state.nextMessageId,
        from = fromPid,
        topic = topic,
        payload = copiedPayload,
        time = uptime(),
        payloadBytes = payloadBytes or 0,
        payloadEntries = payloadEntries or 0,
        quotaLease = quotaLease,
        payloadQuotaLease = payloadQuotaLease,
        payloadEntriesLease = payloadEntriesLease,
        metricsAccounted = false,
    }
    state.nextMessageId = state.nextMessageId + 1
    targetMailbox[#targetMailbox + 1] = message

    if target.state == "waiting" then
        local wakeOk, wakeErr = enqueueInternal("__ipc__", targetPid)
        if not wakeOk then
            table.remove(targetMailbox, #targetMailbox)
            releaseIpcMessageQuota(message)
            state.metrics.dropped = state.metrics.dropped + 1
            state.metrics.wakeupFailures = state.metrics.wakeupFailures + 1
            return false, wakeErr or "Target process wakeup queue is full"
        end
    end

    if deliveryReceipt ~= nil then
        if type(deliveryReceipt) ~= "table" then
            klog("ERROR", "IPC", "Invalid internal IPC delivery receipt")
        else
            deliveryReceipt.message = message
        end
    end

    state.metrics.delivered = state.metrics.delivered + 1
    state.metrics.payloadBytes = state.metrics.payloadBytes + message.payloadBytes
    state.metrics.payloadEntries = state.metrics.payloadEntries + message.payloadEntries
    state.metrics.mailboxPayloadBytes = state.metrics.mailboxPayloadBytes + message.payloadBytes
    state.metrics.mailboxPayloadEntries = state.metrics.mailboxPayloadEntries + message.payloadEntries
    message.metricsAccounted = true
    if state.metrics.mailboxPayloadBytes > state.metrics.mailboxPayloadHighWater then
        state.metrics.mailboxPayloadHighWater = state.metrics.mailboxPayloadBytes
    end
    if state.metrics.mailboxPayloadEntries > state.metrics.mailboxPayloadEntriesHighWater then
        state.metrics.mailboxPayloadEntriesHighWater = state.metrics.mailboxPayloadEntries
    end
    if #targetMailbox > state.metrics.mailboxHighWater then
        state.metrics.mailboxHighWater = #targetMailbox
    end
    return true
end

local function ipcPublish(fromPid, topic, payload)
    local subs = state.subs[topic]
    if not subs then return 0, 0 end
    local targets = {}
    for pid in pairs(subs) do targets[#targets + 1] = pid end
    table.sort(targets)
    local delivered, dropped = 0, 0
    for i = 1, #targets do
        local ok = ipcDeliver(targets[i], fromPid, topic, payload)
        if ok then delivered = delivered + 1 else dropped = dropped + 1 end
    end
    return delivered, dropped
end


local function releaseRpcQuotaRecord(pending)
    if type(pending) ~= "table" then return false end
    local lease = pending.quotaLease
    if not lease then return false end
    pending.quotaLease = nil
    if lease.active then
        return QuotaManager.release(lease)
    end
    return true
end

local function clearRpcTimerWakeups(proc, timerId)
    if not proc or timerId == nil then return end
    local pending = proc.pendingWakeups or {}
    local write = 1
    for read = 1, #pending do
        local wakeup = pending[read]
        local event = wakeup and not wakeup.internal and wakeup.event or nil
        if not (event and event[1] == "timer" and event[2] == timerId) then
            pending[write] = wakeup
            write = write + 1
        end
    end
    for index = write, #pending do pending[index] = nil end
    proc.pendingWakeups = pending
    if TimerManager.has(proc, timerId) then
        TimerManager.markWakeQueued(proc, timerId, false)
    end
end

local function releaseRpcTimerRecord(pending, reason)
    if type(pending) ~= "table" or pending.timerReleased == true then return true end
    local caller = ProcessCatalog.getActive(pending.from)
    local timerId = pending.timerId
    if not caller or caller.state == "dead" or timerId == nil then
        pending.timerReleased = true
        return true
    end
    if not TimerManager.has(caller, timerId) then
        pending.timerReleased = true
        return true
    end

    TimerManager.setField(caller, timerId, "rpcManaged", true)
    TimerManager.setField(caller, timerId, "rpcRequestId", nil)
    local released, releaseErr = TimerManager.release(caller, timerId, reason or "RPC completed")
    if released then
        pending.timerReleased = true
        clearRpcTimerWakeups(caller, timerId)
        return true
    end
    return false, releaseErr
end

local function releaseRpcQuotaAndTimerRecord(pending, reason)
    releaseRpcQuotaRecord(pending)
    local ok, err = releaseRpcTimerRecord(pending, reason)
    if not ok then
        klog("WARN", "IPC", "RPC timer cleanup deferred for request "
            .. tostring(pending and pending.id) .. ": " .. tostring(err))
    end
end

local function wakeRpcCaller(pid, reason)
    local caller = ProcessCatalog.getActive(pid)
    if not caller or caller.state == "dead" then return false end
    if caller.state == "waiting" then
        local ok, err = enqueueInternal("__ipc__", pid)
        if not ok then
            klog("WARN", "IPC", "Could not wake RPC caller PID " .. tostring(pid)
                .. " (" .. tostring(reason or "terminal RPC") .. "): " .. tostring(err))
        end
        return ok
    end
    return false
end

local function expireRpcForTimer(proc, timerId)
    if not proc or not TimerManager.has(proc, timerId) then return false end
    local reqId = TimerManager.getField(proc, timerId, "rpcRequestId")
    local pending = isPositiveInteger(reqId) and state.pendingRpc[reqId] or nil
    if not pending or pending.id ~= reqId or pending.from ~= proc.pid or pending.timerId ~= timerId
        or (pending.state ~= "queued" and pending.state ~= "in_flight") then
        return false
    end

    local wasQueued = pending.state == "queued"
    if not transitionRpc(pending, "expired", "RPC timeout") then return false end
    if wasQueued then
        ipcWithdrawQueuedRpcRequest(reqId, pending)
    end
    TimerManager.setField(proc, timerId, "rpcRequestId", nil)
    releaseRpcQuotaRecord(pending)
    state.metrics.rpcTimedOut = state.metrics.rpcTimedOut + 1

    wakeRpcCaller(proc.pid, "RPC timeout")
    return true
end

local function markRpcTargetExited(reqId, pending)
    if not isPositiveInteger(reqId) or type(pending) ~= "table"
        or pending.id ~= reqId
        or (pending.state ~= "queued" and pending.state ~= "in_flight") then
        return false
    end
    if not transitionRpc(pending, "target_exited", "RPC target process exited") then
        return false
    end
    releaseRpcQuotaAndTimerRecord(pending, "RPC target exited")
    wakeRpcCaller(pending.from, "RPC target exited")
    return true
end

local function hasTerminalRpcForCaller(pid)
    for _, pending in pairs(state.pendingRpc) do
        if pending.from == pid
            and (pending.state == "expired" or pending.state == "target_exited") then
            return true
        end
    end
    return false
end


    local function subscribe(proc, topic)
        if type(proc) ~= "table" or type(proc.pid) ~= "number" then
            return false, "Subscription requires a process record"
        end
        local leases = state.subscriptionLeases[proc.pid]
        if leases and leases[topic] then return true end
        local lease, quotaErr = QuotaManager.acquire(proc.quotaState, "ipc_subscriptions", 1)
        if not lease then return false, quotaErr end
        state.subs[topic] = state.subs[topic] or {}
        state.subs[topic][proc.pid] = true
        leases = leases or {}
        leases[topic] = lease
        state.subscriptionLeases[proc.pid] = leases
        return true
    end

    local function unsubscribe(proc, topic)
        if type(proc) ~= "table" or type(proc.pid) ~= "number" then
            return false
        end
        local leases = state.subscriptionLeases[proc.pid]
        local lease = leases and leases[topic] or nil
        if state.subs[topic] then
            state.subs[topic][proc.pid] = nil
            if next(state.subs[topic]) == nil then state.subs[topic] = nil end
        end
        if leases then
            leases[topic] = nil
            if next(leases) == nil then state.subscriptionLeases[proc.pid] = nil end
        end
        if lease then QuotaManager.release(lease) end
        return lease ~= nil
    end

    local function clearMailbox(proc)
        local mailbox = mailboxFor(proc)
        if not mailbox then return false end
        for index = #mailbox, 1, -1 do
            ipcRemoveMailbox(proc, index)
        end
        return true
    end

    local function cleanupProcess(proc)
        if type(proc) ~= "table" or type(proc.pid) ~= "number" then return false end

        local leases = state.subscriptionLeases[proc.pid]
        if leases then
            for topic, lease in pairs(leases) do
                local subscribers = state.subs[topic]
                if subscribers then
                    subscribers[proc.pid] = nil
                    if next(subscribers) == nil then state.subs[topic] = nil end
                end
                if lease and lease.active then QuotaManager.release(lease) end
            end
            state.subscriptionLeases[proc.pid] = nil
        end

        for reqId, req in pairs(state.pendingRpc) do
            if req.from == proc.pid then
                if req.state == "queued" then
                    ipcWithdrawQueuedRpcRequest(reqId, req)
                end
                releaseRpcQuotaAndTimerRecord(req, "RPC caller exited")
                state.pendingRpc[reqId] = nil
            elseif req.to == proc.pid then
                markRpcTargetExited(reqId, req)
            end
        end

        local mailbox = state.mailboxes[proc.pid]
        if mailbox and #mailbox > 0 then
            klog("WARN", "IPC", "Process cleanup found undrained mailbox for PID " .. tostring(proc.pid))
            clearMailbox(proc)
            mailbox = state.mailboxes[proc.pid]
        end
        state.mailboxes[proc.pid] = nil
        return true
    end

    local function withdrawRpcRequest(reqId)
        local pending = isPositiveInteger(reqId) and state.pendingRpc[reqId] or nil
        if not pending or pending.state ~= "queued" then return false end
        return ipcWithdrawQueuedRpcRequest(reqId, pending)
    end

    local function allocateRpcId()
        local id = state.nextRpcId
        state.nextRpcId = id + 1
        return id
    end

    local function setPendingRpc(reqId, pending)
        if not isPositiveInteger(reqId) or type(pending) ~= "table" or pending.id ~= reqId
            or not isPositiveInteger(pending.from) or not isPositiveInteger(pending.to)
            or type(pending.timerId) ~= "number" or pending.callerPid ~= pending.from
            or type(pending.quotaLease) ~= "table" then
            return false, "Invalid pending RPC record"
        end
        if state.pendingRpc[reqId] ~= nil then return false, "RPC identifier already exists" end
        state.pendingRpc[reqId] = {
            id = reqId,
            from = pending.from,
            to = pending.to,
            callerPid = pending.callerPid,
            quotaLease = pending.quotaLease,
            timerId = pending.timerId,
            timerReleased = false,
            state = "queued",
        }
        return true
    end

    local function attachRequestEnvelope(reqId, message)
        local pending = isPositiveInteger(reqId) and state.pendingRpc[reqId] or nil
        if not pending or pending.state ~= "queued" or type(message) ~= "table"
            or message.topic ~= "__rpc_req__" or type(message.payload) ~= "table"
            or message.payload.id ~= reqId or message.from ~= pending.from
            or not isPositiveInteger(message.id) then
            return false, "Invalid RPC request envelope"
        end
        pending.requestEnvelope = message
        pending.requestMessageId = message.id
        return true
    end

    local function getPendingRpc(reqId)
        local pending = state.pendingRpc[reqId]
        if not pending then return nil end
        return {
            id = pending.id,
            from = pending.from,
            to = pending.to,
            timerId = pending.timerId,
            timerReleased = pending.timerReleased == true,
            state = pending.state,
            terminalReason = pending.terminalReason,
            requestMessageId = pending.requestMessageId,
        }
    end

    local function validateRpcRequest(proc, message)
        if type(proc) ~= "table" or type(message) ~= "table"
            or message.topic ~= "__rpc_req__" or type(message.payload) ~= "table"
            or not isPositiveInteger(message.id) or not isPositiveInteger(message.from)
            or not isPositiveInteger(message.payload.id) then
            return false, nil
        end
        local reqId = message.payload.id
        local pending = state.pendingRpc[reqId]
        local valid = pending ~= nil and pending.id == reqId
            and pending.to == proc.pid and pending.from == message.from
            and pending.requestEnvelope == message
            and pending.requestMessageId == message.id
            and pending.state == "in_flight"
        return valid == true, valid and reqId or nil
    end

    local function releaseRpcTimerById(reqId, reason)
        local pending = isPositiveInteger(reqId) and state.pendingRpc[reqId] or nil
        if not pending then return false end
        return releaseRpcTimerRecord(pending, reason)
    end

    local function finishRpc(reqId, reason)
        local pending = isPositiveInteger(reqId) and state.pendingRpc[reqId] or nil
        if not pending then return false end
        state.pendingRpc[reqId] = nil
        releaseRpcQuotaAndTimerRecord(pending, reason or "RPC completed")
        clearRpcTimerWakeups(ProcessCatalog.getActive(pending.callerPid), pending.timerId)
        return true
    end

    local function completeRpcReply(reqId)
        local pending = isPositiveInteger(reqId) and state.pendingRpc[reqId] or nil
        if not pending or not transitionRpc(pending, "replied") then return false end
        releaseRpcQuotaRecord(pending)
        local ok, err = releaseRpcTimerRecord(pending, "RPC reply delivered")
        return true, err, ok
    end

    local function getMessageBoundary()
        return state.nextMessageId - 1
    end

    local function getMetrics()
        local out = {}
        for key, value in pairs(state.metrics) do out[key] = value end
        return out
    end

    local function incrementMetric(name, amount)
        if type(name) ~= "string" or type(state.metrics[name]) ~= "number" then
            return false, "Unknown IPC metric"
        end
        amount = amount == nil and 1 or amount
        if type(amount) ~= "number" or amount ~= amount or amount == math.huge
            or amount == -math.huge then
            return false, "Invalid IPC metric increment"
        end
        state.metrics[name] = state.metrics[name] + amount
        return true
    end

    local function getSummary()
        local out = {
            subscriptions = 0,
            pendingRpc = 0,
            rpcAwaitingCaller = 0,
            rpcStates = { queued = 0, in_flight = 0, replied = 0, expired = 0, target_exited = 0 },
        }
        for _, subscribers in pairs(state.subs) do
            for _ in pairs(subscribers) do out.subscriptions = out.subscriptions + 1 end
        end
        for _, pending in pairs(state.pendingRpc) do
            local rpcState = pending.state
            if out.rpcStates[rpcState] ~= nil then out.rpcStates[rpcState] = out.rpcStates[rpcState] + 1 end
            if rpcState == "queued" or rpcState == "in_flight" then
                out.pendingRpc = out.pendingRpc + 1
            elseif rpcState == "replied" or rpcState == "expired" or rpcState == "target_exited" then
                out.rpcAwaitingCaller = out.rpcAwaitingCaller + 1
            end
        end
        return out
    end

    return {
        registerProcess = registerProcess,
        unregisterProcess = unregisterProcess,
        deliver = ipcDeliver,
        publish = ipcPublish,
        hasMessages = hasMessages,
        mailboxSnapshot = mailboxSnapshot,
        takeMailboxMessage = takeMailboxMessage,
        withdrawRpcRequest = withdrawRpcRequest,
        subscribe = subscribe,
        unsubscribe = unsubscribe,
        clearMailbox = clearMailbox,
        cleanupProcess = cleanupProcess,
        allocateRpcId = allocateRpcId,
        setPendingRpc = setPendingRpc,
        attachRequestEnvelope = attachRequestEnvelope,
        getPendingRpc = getPendingRpc,
        validateRpcRequest = validateRpcRequest,
        releaseRpcTimer = releaseRpcTimerById,
        finishRpc = finishRpc,
        completeRpcReply = completeRpcReply,
        getMessageBoundary = getMessageBoundary,
        getMetrics = getMetrics,
        incrementMetric = incrementMetric,
        getSummary = getSummary,
        isPositiveInteger = isPositiveInteger,
        expireRpcForTimer = expireRpcForTimer,
        markRpcTargetExited = markRpcTargetExited,
        hasTerminalRpcForCaller = hasTerminalRpcForCaller,
    }
end
