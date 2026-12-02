-- Per-process stream and pipe syscall API.
-- NYXOS-FILE id=syscall_io kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing I/O syscall dependency: " .. name, 2)
        end
        return value
    end

    local PIPES = dependency("PIPES")
    local TIME_SLICE_TOKEN = dependency("TIME_SLICE_TOKEN")
    local StreamLimitPolicy = dependency("StreamLimitPolicy")
    local WATCHDOG_CRITICAL_SOURCES = dependency("WATCHDOG_CRITICAL_SOURCES")
    local WatchdogPolicy = dependency("WatchdogPolicy")
    local closePipeReadRef = dependency("closePipeReadRef")
    local closePipeWriteRef = dependency("closePipeWriteRef")
    local createPipe = dependency("createPipe")
    local getCurrentProc = dependency("getCurrentProc")
    local klog = dependency("klog")
    local watchdogGetInfo = ctx.watchdogGetInfo

    return function(proc)
        if type(proc) ~= "table" then
            error("I/O syscall builder requires a process record", 2)
        end
        local function invokeExternalStreamCallback(fn, ...)
            local results = table.pack(fn(...))
            return table.unpack(results, 1, results.n)
        end

        local function invokeStreamMethod(stream, method, ...)
            if type(stream) ~= "table" then return nil end
            local fn = stream[method]
            if type(fn) ~= "function" then return nil end

            local isKernelPipe = PIPES.readerMap[stream] ~= nil
                or PIPES.writerMap[stream] ~= nil
            local tracked = false
            local boundaryTracked = false
            local callbackSource = nil
            local watchdogProc = getCurrentProc() or proc

            if not isKernelPipe and watchdogGetInfo then
                local infoOK, info = pcall(watchdogGetInfo, fn, "S")
                if infoOK and type(info) == "table" then
                    local callbackIsKernelCritical = info.what == "Lua"
                        and type(info.source) == "string"
                        and WATCHDOG_CRITICAL_SOURCES[info.source] == true
                    if not callbackIsKernelCritical then
                        if info.what == "Lua" and type(info.source) == "string"
                            and info.source ~= "" then
                            callbackSource = info.source
                        end
                        tracked = WatchdogPolicy.beginExternalCallback(watchdogProc, fn, callbackSource)
                        boundaryTracked = WatchdogPolicy.beginExternalCallback(
                            watchdogProc, invokeExternalStreamCallback)
                    end
                end
            end

            local results = table.pack(pcall(invokeExternalStreamCallback, fn, ...))
            if tracked then
                WatchdogPolicy.endExternalCallback(watchdogProc, fn, callbackSource)
            end
            if boundaryTracked then
                WatchdogPolicy.endExternalCallback(watchdogProc, invokeExternalStreamCallback)
            end
            if not results[1] then error(results[2], 0) end
            return table.unpack(results, 2, results.n)
        end

        return {
            pipe = function()
                local r, w, pipeOrErr = createPipe(proc)
                if not r then return nil, w end
                return r, w
            end,
            read = function(count)
                if proc.io.stdin and type(proc.io.stdin.read) == "function" then
                    return invokeStreamMethod(proc.io.stdin, "read", count)
                end
                return nil
            end,
            readLine = function(timeout)
                if proc.io.stdin and type(proc.io.stdin.readLine) == "function" then
                    return invokeStreamMethod(proc.io.stdin, "readLine", timeout)
                end
                return nil
            end,
            readAll = function(maxBytes)
                local limit, hasLimit, limitErr = StreamLimitPolicy.normalize(maxBytes)
                if limitErr ~= nil then return nil, "Invalid readAll limit: " .. tostring(limitErr) end

                local stdin = proc.io.stdin
                if not stdin then return "" end

                if hasLimit then
                    if PIPES.readerMap[stdin] ~= nil and type(stdin.readAll) == "function" then
                        return invokeStreamMethod(stdin, "readAll", limit)
                    end

                    if type(stdin.read) ~= "function" then
                        return nil, "Bounded readAll requires a read(count) stream"
                    end
                    local chunks, total = {}, 0
                    while true do
                        local remaining = limit - total
                        local request = math.min(8192, remaining + 1)
                        local chunk, readErr = invokeStreamMethod(stdin, "read", request)
                        if chunk == nil then
                            if readErr ~= nil then return nil, readErr end
                            return table.concat(chunks)
                        end
                        if type(chunk) ~= "string" then
                            error("stdin read() must return a string or nil", 2)
                        end
                        if #chunk > request then
                            return nil, "stdin read() exceeded requested byte count"
                        end
                        if chunk == "" then return table.concat(chunks) end
                        if #chunk > remaining then
                            return nil, "readAll limit exceeded"
                        end
                        chunks[#chunks + 1] = chunk
                        total = total + #chunk
                        coroutine.yield(TIME_SLICE_TOKEN)
                    end
                end

                if type(stdin.readAll) == "function" then
                    return invokeStreamMethod(stdin, "readAll")
                end
                if type(stdin.read) == "function" then
                    local chunks = {}
                    while true do
                        local chunk, readErr = invokeStreamMethod(stdin, "read", 8192)
                        if chunk == nil then
                            if readErr ~= nil then return nil, readErr end
                            break
                        end
                        if type(chunk) ~= "string" then
                            error("stdin read() must return a string or nil", 2)
                        end
                        if chunk == "" then break end
                        chunks[#chunks + 1] = chunk
                        coroutine.yield(TIME_SLICE_TOKEN)
                    end
                    return table.concat(chunks)
                end
                return ""
            end,
            write = function(str, col)
                if proc.io.stdout and type(proc.io.stdout.write) == "function" then
                    return invokeStreamMethod(proc.io.stdout, "write", tostring(str), col)
                end
                return true
            end,
            writeLine = function(str, col)
                if proc.io.stdout and type(proc.io.stdout.writeLine) == "function" then
                    return invokeStreamMethod(proc.io.stdout, "writeLine", tostring(str or ""), col)
                end
                return true
            end,
            err = function(str)
                if proc.io.stderr and type(proc.io.stderr.writeLine) == "function" then
                    return invokeStreamMethod(proc.io.stderr, "writeLine", tostring(str or ""), "e")
                end
                klog("ERROR", proc.name, str)
                return true
            end,
            closeStdout = function()
                local w = proc.io.stdout
                if not w then return end
                local pipe = PIPES.writerMap[w]
                if pipe then
                    closePipeWriteRef(pipe, proc)
                elseif type(w.close) == "function" then
                    invokeStreamMethod(w, "close")
                end
            end,
            closeStdin = function()
                local r = proc.io.stdin
                if not r then return end
                local pipe = PIPES.readerMap[r]
                if pipe then
                    closePipeReadRef(pipe, proc)
                elseif type(r.close) == "function" then
                    invokeStreamMethod(r, "close")
                end
            end,
            isTTY = function()
                return proc.io.stdout and proc.io.stdout.isTTY == true or false
            end,
        }
    end
end
