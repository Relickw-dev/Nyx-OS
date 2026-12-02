-- Ref-counted kernel pipe runtime. The kernel retains process identity,
-- NYXOS-FILE id=pipe_manager kind=factory abi=2 build=nyxos-0.5.23

return function(ctx)
    local ProcessCatalog = assert(ctx.ProcessCatalog, "Pipe manager requires ProcessCatalog")
    local PIPES = ctx.PIPES
    local PIPE_MAX_BYTES = ctx.PIPE_MAX_BYTES
    local QuotaManager = ctx.QuotaManager
    local ResourceManager = ctx.ResourceManager
    local enqueueInternal = ctx.enqueueInternal
    local getCurrentProc = ctx.getCurrentProc
    local klog = ctx.klog
    local startTrackedTimer = ctx.startTrackedTimer
    local TimeoutPolicy = ctx.TimeoutPolicy
    local TimerManager = assert(ctx.TimerManager, "Pipe manager requires TimerManager")
    local StreamLimitPolicy = ctx.StreamLimitPolicy
    local clearPipeReadWakeups = ctx.clearPipeReadWakeups
    local releaseTrackedTimer = ctx.releaseTrackedTimer

    local function pipeAvailable(pipe)
        return math.max(0, #pipe.data - pipe.readPos + 1)
    end

    local function releasePipeBytes(pipe, amount)
        local remaining = math.max(0, math.floor(tonumber(amount) or 0))
        while remaining > 0 and pipe.bufferSegmentHead <= pipe.bufferSegmentTail do
            local segment = pipe.bufferSegments[pipe.bufferSegmentHead]
            local take = math.min(remaining, segment.length)
            segment.length = segment.length - take
            remaining = remaining - take
            pipe.bufferedBytes = math.max(0, pipe.bufferedBytes - take)
            local resizeOk, resizeErr = QuotaManager.resize(segment.lease, segment.length)
            if not resizeOk then
                klog("ERROR", "QUOTA", "Pipe buffer quota release failed: " .. tostring(resizeErr))
            end
            if segment.length == 0 then
                pipe.bufferSegments[pipe.bufferSegmentHead] = nil
                pipe.bufferSegmentHead = pipe.bufferSegmentHead + 1
            end
        end
        if pipe.bufferSegmentHead > pipe.bufferSegmentTail then
            pipe.bufferSegments = {}
            pipe.bufferSegmentHead = 1
            pipe.bufferSegmentTail = 0
        end
    end

    local function compactPipe(pipe)
        if pipe.readPos > #pipe.data then
            pipe.data = ""
            pipe.readPos = 1
        elseif (pipe.readPos > 4096 and pipe.readPos > (#pipe.data / 2))
            or (#pipe.data > PIPE_MAX_BYTES and pipe.readPos > 1)
        then
            pipe.data = pipe.data:sub(pipe.readPos)
            pipe.readPos = 1
        end
    end

    local function wakePipeWaiters(pipe)
        for pid in pairs(pipe.waiters) do
            local p = ProcessCatalog.getActive(pid)
            if not p or p.state == "dead" then
                pipe.waiters[pid] = nil
            elseif p.state == "waiting" then
                enqueueInternal("__pipe__", pid)
            end
        end
    end

    local function wakePipeWriteWaiters(pipe)
        for pid in pairs(pipe.writeWaiters) do
            local p = ProcessCatalog.getActive(pid)
            if not p or p.state == "dead" then
                pipe.writeWaiters[pid] = nil
            elseif p.state == "waiting" then
                enqueueInternal("__pipe_write__", pid)
            end
        end
    end

    local function maybeFinalizePipe(pipe)
        if pipe and pipe.writers == 0 and pipe.readers == 0 and not pipe.quotaReleased then
            if pipe.bufferedBytes > 0 then releasePipeBytes(pipe, pipe.bufferedBytes) end
            pipe.quotaReleased = true
            if pipe.globalPipeQuota then
                QuotaManager.release(pipe.globalPipeQuota)
                pipe.globalPipeQuota = nil
            end
            if pipe.ownerResourceId and pipe.ownerResources then
                ResourceManager.release(pipe.ownerResources, pipe.ownerResourceId, "pipe closed")
                pipe.ownerResourceId = nil
                pipe.ownerResources = nil
            end
            PIPES.valid[pipe] = nil
        end
    end

    local function closePipeWriteRef(pipe, proc)
        if not pipe or not proc then return end
        local refs = proc.writePipes[pipe] or 0
        if refs <= 0 then return end
        proc.writePipes[pipe] = (refs > 1) and (refs - 1) or nil
        pipe.writers = math.max(0, pipe.writers - 1)
        if pipe.writers == 0 and not pipe.closed then
            pipe.closed = true
            wakePipeWaiters(pipe)
            wakePipeWriteWaiters(pipe)
        end
        maybeFinalizePipe(pipe)
    end

    local function closePipeReadRef(pipe, proc)
        if not pipe or not proc then return end
        local refs = proc.readPipes[pipe] or 0
        if refs <= 0 then return end
        proc.readPipes[pipe] = (refs > 1) and (refs - 1) or nil
        pipe.readers = math.max(0, pipe.readers - 1)
        if pipe.readers == 0 and not pipe.broken then
            pipe.broken = true
            releasePipeBytes(pipe, pipeAvailable(pipe))
            pipe.data = ""
            pipe.readPos = 1
            wakePipeWaiters(pipe)
            wakePipeWriteWaiters(pipe)
        end
        maybeFinalizePipe(pipe)
    end

    local function hasPipeReference(proc, pipe, direction)
        if type(proc) ~= "table" then return false end
        local refs = direction == "write" and proc.writePipes or proc.readPipes
        return type(refs) == "table" and (refs[pipe] or 0) > 0
    end

    local function createPipe(ownerProc)
        local localPipeQuota, localQuotaErr = QuotaManager.acquireLocal(ownerProc.quotaState, "pipes", 1)
        if not localPipeQuota then return nil, localQuotaErr end
        local globalPipeQuota, globalQuotaErr = QuotaManager.acquireGlobal("pipes", 1)
        if not globalPipeQuota then
            QuotaManager.release(localPipeQuota)
            return nil, globalQuotaErr
        end

        local pipe = {
            id = PIPES.nextId,
            data = "",
            readPos = 1,
            writers = 1,
            readers = 1,
            closed = false,
            broken = false,
            waiters = {},
            writeWaiters = {},
            ownerResources = ownerProc.resources,
            globalPipeQuota = globalPipeQuota,
            bufferSegments = {},
            bufferSegmentHead = 1,
            bufferSegmentTail = 0,
            bufferedBytes = 0,
            totalWritten = 0,
            totalConsumed = 0,
            quotaReleased = false,
        }
        local ownerResourceId, ownerResourceErr = ResourceManager.register(
            pipe.ownerResources, "pipe_quota", function()
                return QuotaManager.release(localPipeQuota)
            end, "pipe:" .. tostring(PIPES.nextId))
        if not ownerResourceId then
            QuotaManager.release(globalPipeQuota)
            QuotaManager.release(localPipeQuota)
            return nil, ownerResourceErr
        end
        pipe.ownerResourceId = ownerResourceId

        PIPES.nextId = PIPES.nextId + 1
        PIPES.valid[pipe] = true
        ownerProc.writePipes[pipe] = (ownerProc.writePipes[pipe] or 0) + 1
        ownerProc.readPipes[pipe]  = (ownerProc.readPipes[pipe] or 0) + 1

        local function appendData(value, addNewline)
            local caller = getCurrentProc()
            if not caller then return false, "Pipe writer requires an active process context" end
            if not hasPipeReference(caller, pipe, "write") then
                return false, "Pipe writer reference is closed"
            end
            local str
            if addNewline then
                str = tostring(value or "") .. "\n"
            else
                str = tostring(value)
            end
            if pipe.closed or pipe.broken then return false, "Broken pipe" end
            if #str == 0 then return true end

            local pos = 1
            local len = #str

            while pos <= len do
                if pipe.closed or pipe.broken then return false, "Broken pipe" end
                compactPipe(pipe)
                local free = PIPE_MAX_BYTES - pipeAvailable(pipe)
                if free > 0 then
                    local take = math.min(free, len - pos + 1)
                    local lastSegment = pipe.bufferSegments[pipe.bufferSegmentTail]
                    local quotaOk, quotaErr
                    if lastSegment and lastSegment.ownerToken == caller.resourceOwnerToken
                        and lastSegment.length > 0 then
                        quotaOk, quotaErr = QuotaManager.resize(lastSegment.lease, lastSegment.length + take)
                        if quotaOk then lastSegment.length = lastSegment.length + take end
                    else
                        local lease
                        lease, quotaErr = QuotaManager.acquire(caller.quotaState, "pipe_buffer_bytes", take)
                        quotaOk = lease ~= nil
                        if quotaOk then
                            pipe.bufferSegmentTail = pipe.bufferSegmentTail + 1
                            pipe.bufferSegments[pipe.bufferSegmentTail] = {
                                ownerToken = caller.resourceOwnerToken,
                                length = take,
                                lease = lease,
                            }
                        end
                    end
                    if not quotaOk then
                        local selfReadRefs = (caller and caller.readPipes[pipe]) or 0
                        if pipe.readers <= selfReadRefs then
                            return false, "Pipe buffer resource quota exceeded: " .. tostring(quotaErr)
                        end
                        coroutine.yield("__pipe_write__", pipe)
                    else
                        local chunk = str:sub(pos, pos + take - 1)
                        pipe.data = pipe.data .. chunk
                        pipe.bufferedBytes = pipe.bufferedBytes + take
                        pipe.totalWritten = (pipe.totalWritten or 0) + take
                        pos = pos + take
                        wakePipeWaiters(pipe)
                    end
                else
                    local selfReadRefs = (caller and caller.readPipes[pipe]) or 0
                    if pipe.readers <= selfReadRefs then
                        return false, "Pipe buffer full (" .. PIPE_MAX_BYTES .. "B limit)"
                    end
                    coroutine.yield("__pipe_write__", pipe)
                end
            end
            return true
        end

        local writer = {
            write = function(value) return appendData(value, false) end,
            writeLine = function(value) return appendData(value, true) end,
            close = function()
                local caller = getCurrentProc()
                if caller then closePipeWriteRef(pipe, caller) end
                return true
            end,
            isClosed = function()
                local caller = getCurrentProc()
                return not hasPipeReference(caller, pipe, "write") or pipe.closed or pipe.broken
            end,
        }

        local reader = {
            read = function(count)
                local caller = getCurrentProc()
                if not caller then return nil, "Pipe reader requires an active process context" end
                if not hasPipeReference(caller, pipe, "read") then
                    return nil, "Pipe reader reference is closed"
                end
                local maxBytes = 1
                if count ~= nil then
                    if type(count) ~= "number" or count < 0 or count ~= count
                        or count == math.huge or count == -math.huge or count % 1 ~= 0 then
                        error("Expected non-negative integer", 2)
                    end
                    maxBytes = count
                end

                if maxBytes == 0 then
                    if pipeAvailable(pipe) > 0 or (not pipe.closed and not pipe.broken) then
                        return ""
                    end
                    return nil
                end

                while true do
                    local available = pipeAvailable(pipe)
                    if available > 0 then
                        local consumed = math.min(available, maxBytes)
                        local chunk = pipe.data:sub(pipe.readPos, pipe.readPos + consumed - 1)
                        pipe.readPos = pipe.readPos + consumed
                        pipe.totalConsumed = (pipe.totalConsumed or 0) + consumed
                        releasePipeBytes(pipe, consumed)
                        compactPipe(pipe)
                        wakePipeWriteWaiters(pipe)
                        return chunk
                    end
                    if pipe.closed or pipe.broken then return nil end
                    coroutine.yield("__pipe__", pipe)
                end
            end,
            readLine = function(timeout)
                local caller = getCurrentProc()
                if not caller then return nil, "Pipe reader requires an active process context" end
                if not hasPipeReference(caller, pipe, "read") then
                    return nil, "Pipe reader reference is closed"
                end
                local duration, hasTimeout, timeoutErr = TimeoutPolicy.normalize(timeout, nil, true)
                if timeoutErr ~= nil then
                    return nil, "Invalid pipe timeout: " .. tostring(timeoutErr)
                end
                local tid = hasTimeout and startTrackedTimer(caller, duration) or nil
                if tid then
                    local bound, bindErr = TimerManager.setField(caller, tid, "pipeRead", pipe)
                    if not bound then
                        TimerManager.release(caller, tid, "pipe read timer binding failed")
                        return nil, "Cannot bind pipe read timeout: " .. tostring(bindErr)
                    end
                end
                local function releaseReadTimer(reason)
                    if tid then
                        clearPipeReadWakeups(caller, tid)
                        if TimerManager.has(caller, tid) then
                            TimerManager.setField(caller, tid, "pipeRead", nil)
                            TimerManager.setField(caller, tid, "pipeSnapshot", nil)
                        end
                        releaseTrackedTimer(caller, tid, reason)
                    end
                end
                local function finishTimeout()
                    releaseReadTimer("timer fired")
                    return nil, "timeout"
                end
                while true do
                    local timerRecord = tid and TimerManager.getRecord(caller, tid) or nil
                    if timerRecord and timerRecord.fired then
                        local snapshot = timerRecord.pipeSnapshot
                        local nlAtExpiry = pipe.data:find("\n", pipe.readPos, true)
                        local completedBeforeExpiry = false
                        if snapshot and snapshot.pipe == pipe then
                            if nlAtExpiry then
                                local absoluteLineEnd = (pipe.totalConsumed or 0)
                                    + (nlAtExpiry - pipe.readPos + 1)
                                completedBeforeExpiry = absoluteLineEnd <= snapshot.totalWritten
                            elseif pipe.closed or pipe.broken then
                                completedBeforeExpiry = snapshot.closed or snapshot.broken
                            end
                        end
                        if not completedBeforeExpiry then return finishTimeout() end
                    end
                    local nl = pipe.data:find("\n", pipe.readPos, true)
                    if nl then
                        releaseReadTimer("timer completed")
                        local consumed = nl + 1 - pipe.readPos
                        local line = pipe.data:sub(pipe.readPos, nl - 1):gsub("\r$", "")
                        pipe.readPos = nl + 1
                        pipe.totalConsumed = (pipe.totalConsumed or 0) + consumed
                        releasePipeBytes(pipe, consumed)
                        compactPipe(pipe)
                        wakePipeWriteWaiters(pipe)
                        return line
                    end
                    if pipe.closed or pipe.broken then
                        releaseReadTimer("pipe closed")
                        if not pipe.broken and pipeAvailable(pipe) > 0 then
                            local consumed = pipeAvailable(pipe)
                            local rem = pipe.data:sub(pipe.readPos):gsub("\r$", "")
                            pipe.data = ""
                            pipe.readPos = 1
                            pipe.totalConsumed = (pipe.totalConsumed or 0) + consumed
                            releasePipeBytes(pipe, consumed)
                            wakePipeWriteWaiters(pipe)
                            return rem
                        end
                        return nil
                    end
                    coroutine.yield(tid and "__pipe_or_timer__" or "__pipe__", pipe)
                end
            end,
            readAll = function(maxBytes)
                local caller = getCurrentProc()
                if not caller then return nil, "Pipe reader requires an active process context" end
                if not hasPipeReference(caller, pipe, "read") then
                    return nil, "Pipe reader reference is closed"
                end
                if type(StreamLimitPolicy) ~= "table" or type(StreamLimitPolicy.normalize) ~= "function" then
                    error("Pipe manager requires StreamLimitPolicy", 2)
                end
                local limit, hasLimit, limitErr = StreamLimitPolicy.normalize(maxBytes)
                if limitErr ~= nil then return nil, "Invalid readAll limit: " .. tostring(limitErr) end

                local chunks, total = {}, 0
                while true do
                    local available = pipeAvailable(pipe)
                    if available > 0 then
                        local consumed = available
                        if hasLimit then
                            local remaining = limit - total
                            if remaining <= 0 then return nil, "readAll limit exceeded" end
                            consumed = math.min(available, remaining)
                        end

                        if consumed > 0 then
                            chunks[#chunks + 1] = pipe.data:sub(pipe.readPos, pipe.readPos + consumed - 1)
                            pipe.readPos = pipe.readPos + consumed
                            pipe.totalConsumed = (pipe.totalConsumed or 0) + consumed
                            total = total + consumed
                            releasePipeBytes(pipe, consumed)
                            compactPipe(pipe)
                            wakePipeWriteWaiters(pipe)
                        end

                        if hasLimit and consumed < available then
                            return nil, "readAll limit exceeded"
                        end
                    end
                    if pipe.closed or pipe.broken then
                        return table.concat(chunks)
                    end
                    coroutine.yield("__pipe__", pipe)
                end
            end,
            close = function()
                local caller = getCurrentProc()
                if caller then closePipeReadRef(pipe, caller) end
                return true
            end,
            isClosed = function()
                local caller = getCurrentProc()
                return not hasPipeReference(caller, pipe, "read")
                    or (pipe.closed and pipeAvailable(pipe) == 0) or pipe.broken
            end,
        }

        PIPES.writerMap[writer] = pipe
        PIPES.readerMap[reader] = pipe
        return reader, writer, pipe
    end


    return {
        pipeAvailable = pipeAvailable,
        releasePipeBytes = releasePipeBytes,
        compactPipe = compactPipe,
        wakePipeWaiters = wakePipeWaiters,
        wakePipeWriteWaiters = wakePipeWriteWaiters,
        maybeFinalizePipe = maybeFinalizePipe,
        closePipeWriteRef = closePipeWriteRef,
        closePipeReadRef = closePipeReadRef,
        hasPipeReference = hasPipeReference,
        createPipe = createPipe,
    }
end
