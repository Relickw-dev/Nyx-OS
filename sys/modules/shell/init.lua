-- /sys/modules/shell/init.lua | NyxOS Modular Shell v0.3.0 (Session Job Control)
local sys = ...
local me = sys.proc.self()
local id = me.tty or 1
local hasFsSys = (sys.proc.hasCap(me.pid, "fs_sys") == true)
local tty = nil

local function makeTtyStream(defaultFg)
    return {
        isTTY = true,
        write = function(value, color)
            local current = sys.registry.get("tty")
            if current then return current.write(id, value, color or defaultFg or "0", "f") end
            return false, "TTY unavailable"
        end,
        writeLine = function(value, color)
            local current = sys.registry.get("tty")
            if current then return current.writeln(id, value, color or defaultFg or "0", "f") end
            return false, "TTY unavailable"
        end,
        close = function() return true end,
    }
end

local backgroundSink = {
    isTTY = false,
    write = function() return true end,
    writeLine = function() return true end,
    close = function() return true end,
}

local function makeJobOutputRouter(foregroundTarget)
    local currentTarget = backgroundSink
    local router = { isTTY = false }
    router.write = function(value, color)
        return currentTarget.write(value, color)
    end
    router.writeLine = function(value, color)
        return currentTarget.writeLine(value, color)
    end
    router.close = function() return true end
    router.setForeground = function()
        currentTarget = foregroundTarget
        router.isTTY = foregroundTarget.isTTY == true
        return true
    end
    router.setBackground = function()
        currentTarget = backgroundSink
        router.isTTY = false
        return true
    end
    return router
end

local function setJobOutputMode(job, foreground)
    if not job or type(job.ioRouters) ~= "table" then return end
    for _, router in pairs(job.ioRouters) do
        local method = foreground and router.setForeground or router.setBackground
        if type(method) == "function" then
            local ok, result = pcall(method)
            if not ok or result == false then
                if sys.log and sys.log.warn then
                    sys.log.warn("SHELL", "Cannot switch background job IO route: "
                        .. tostring(ok and "route rejected" or result))
                end
            end
        end
    end
end

sys.proc.trap(sys.signals.SIGINT, true)
sys.ipc.subscribe("tty.ready")
sys.ipc.subscribe("proc.exit")

local bgJobs = {}
local completedJobs = {}
local nextJobId = 1
local MAX_COMPLETED_JOBS = 32
local history = {}

local function closeBackgroundJobResources(job)
    if not job or not job.fileHandle then return true end
    local handle = job.fileHandle
    local lookupOK, closeMethod = pcall(function() return handle.close end)
    if not lookupOK or type(closeMethod) ~= "function" then
        return false, tostring(lookupOK and "redirect handle has no close()" or closeMethod)
    end
    local ok, result, detail = pcall(closeMethod)
    if not ok then return false, tostring(result) end
    if result == false then return false, tostring(detail or "redirect close failed") end

    job.fileHandle = nil
    job.closeError = nil
    return true
end

local function rememberCompletedJob(job)
    completedJobs[#completedJobs + 1] = job
    while #completedJobs > MAX_COMPLETED_JOBS do
        table.remove(completedJobs, 1)
    end
end

local function finishBackgroundJob(index, job)
    if job.remaining > 0 then return false end
    local closeOK, closeErr = closeBackgroundJobResources(job)
    if not closeOK then
        closeErr = tostring(closeErr or "redirect close failed")
        if job.closeError ~= closeErr then
            if sys.log and sys.log.warn then
                sys.log.warn("SHELL", "Background redirect cleanup deferred: " .. closeErr)
            end
            job.closeError = closeErr
        end
        job.state = "cleanup"
        return false
    end

    job.state = "done"
    job.completedAt = sys.time.uptime()
    job.ioRouters = nil
    table.remove(bgJobs, index)
    rememberCompletedJob(job)
    return true
end

local function registerBackgroundJob(pids, fileHandle, commandLine, ioRouters)
    local pidSet = {}
    local pidList = {}
    for _, pid in ipairs(pids or {}) do
        if type(pid) == "number" and not pidSet[pid] then
            pidSet[pid] = true
            pidList[#pidList + 1] = pid
        end
    end
    if #pidList == 0 then
        if fileHandle then pcall(fileHandle.close) end
        return nil, "background command created no child processes"
    end

    local job = {
        id = nextJobId,
        pids = pidSet,
        pidList = pidList,
        remaining = #pidList,
        fileHandle = fileHandle,
        ioRouters = ioRouters or {},
        probeErrors = {},
        command = tostring(commandLine or "(background command)"),
        startedAt = sys.time.uptime(),
        state = "running",
    }
    nextJobId = nextJobId + 1
    bgJobs[#bgJobs + 1] = job
    return job
end

local function handleProcExit(info)
    if not info or not info.pid then return end
    for i = #bgJobs, 1, -1 do
        local job = bgJobs[i]
        if job.pids[info.pid] then
            job.pids[info.pid] = nil
            job.remaining = math.max(0, job.remaining - 1)
            if info.pid == job.pidList[#job.pidList] then
                job.exitCode = info.code
            end
            finishBackgroundJob(i, job)
        end
    end
end

local function reconcileBgExits()
    local deadPids = {}
    for _, job in ipairs(bgJobs) do
        for pid in pairs(job.pids) do
            local probeOK, alive = pcall(sys.proc.isAlive, pid)
            if probeOK and alive == false then
                deadPids[#deadPids + 1] = pid
            elseif not probeOK then
                local probeErr = tostring(alive)
                if job.probeErrors[pid] ~= probeErr then
                    if sys.log and sys.log.warn then
                        sys.log.warn("SHELL", "Cannot inspect background PID "
                            .. tostring(pid) .. ": " .. probeErr)
                    end
                    job.probeErrors[pid] = probeErr
                end
            else
                job.probeErrors[pid] = nil
            end
        end
    end

    for _, pid in ipairs(deadPids) do
        local waitCallOK, _, exitCode = pcall(sys.proc.wait, pid, 0)
        handleProcExit({ pid = pid, code = waitCallOK and exitCode or nil })
    end

    for i = #bgJobs, 1, -1 do
        local job = bgJobs[i]
        if job.remaining <= 0 then finishBackgroundJob(i, job) end
    end
end

local function drainBgExits()
    while true do
        local m = sys.ipc.poll("proc.exit")
        if not m then break end
        handleProcExit(m.payload)
    end
    reconcileBgExits()
end

local function backgroundJobPollInterval()
    return #bgJobs > 0 and 1 or nil
end

local function attachTTY()
    tty = sys.registry.get("tty")
    if tty then
        tty.attach(id, me.pid)
        tty.setCursorBlink(id, true)
    end
end

local function waitForTTY()
    local reg = sys.registry.get("tty")
    if reg ~= tty or not tty then
        tty = nil
        while not tty do
            attachTTY()
            if tty then return end
            local m = sys.ipc.recv(1, "tty.ready")
            if not m then drainBgExits() end
        end
    end
end

local function drainStaleTtyReady()
    local refreshed = false
    while sys.ipc.poll("tty.ready") do
        refreshed = true
    end
    if refreshed then attachTTY() end
end

local function onShellIpc(msg)
    if msg and msg.topic == "proc.exit" then
        handleProcExit(msg.payload)
    end
    reconcileBgExits()
end

local function waitForeground(pids)
    local pending = {}
    local results = {}
    local remaining = 0

    for _, pid in ipairs(pids) do
        if sys.proc.isAlive(pid) then
            pending[pid] = true
            remaining = remaining + 1
        else
            local ok, code = sys.proc.wait(pid, 0)
            results[pid] = { ok = ok, code = code }
        end
    end

    local function reattachAliveFg()
        tty = sys.registry.get("tty")
        if not tty then return end
        local aliveGrp = {}
        for _, pid in ipairs(pids) do
            if pending[pid] and sys.proc.isAlive(pid) then
                aliveGrp[#aliveGrp + 1] = pid
            end
        end
        if #aliveGrp > 0 then
            tty.attach(id, aliveGrp[#aliveGrp], aliveGrp)
        else
            attachTTY()
        end
    end

    while remaining > 0 do
        local msg, err = sys.ipc.recv(1.0)
        if msg then
            if msg.topic == "proc.exit" and type(msg.payload) == "table" then
                handleProcExit(msg.payload)
                reconcileBgExits()
                local pid = msg.payload.pid
                if pid and pending[pid] then
                    pending[pid] = nil
                    remaining = remaining - 1
                    results[pid] = { ok = msg.payload.ok, code = msg.payload.code }
                end
            elseif msg.topic == "tty.ready" then
                reattachAliveFg()
            end
        elseif err == "timeout" then
            reconcileBgExits()
            for pid in pairs(pending) do
                if not sys.proc.isAlive(pid) then
                    pending[pid] = nil
                    remaining = remaining - 1
                    local ok, code = sys.proc.wait(pid, 0)
                    results[pid] = { ok = ok, code = code }
                end
            end
        end
    end

    return results
end

waitForTTY()

local function tokenize(line)
    local tokens = {}
    local i, len = 1, #line
    while i <= len do
        while i <= len and line:sub(i, i):match("%s") do i = i + 1 end
        if i > len then break end
        local ch = line:sub(i, i)
        if ch == "|" or ch == "&" then
            tokens[#tokens + 1] = { kind = "op", val = ch }
            i = i + 1
        elseif ch == ">" then
            if line:sub(i, i + 1) == ">>" then
                tokens[#tokens + 1] = { kind = "op", val = ">>" }
                i = i + 2
            else
                tokens[#tokens + 1] = { kind = "op", val = ">" }
                i = i + 1
            end
        else
            local parts = {}
            while i <= len do
                local c = line:sub(i, i)
                if c:match("[%s|>&]") then break end
                if c == '"' or c == "'" then
                    local j = line:find(c, i + 1, true)
                    if not j then
                        return nil, "Syntax error: unterminated quote"
                    end
                    parts[#parts + 1] = line:sub(i + 1, j - 1)
                    i = j + 1
                else
                    local start = i
                    while i <= len and not line:sub(i, i):match("[%s|>&\"']") do
                        i = i + 1
                    end
                    parts[#parts + 1] = line:sub(start, i - 1)
                end
            end
            tokens[#tokens + 1] = { kind = "word", val = table.concat(parts) }
        end
    end
    return tokens
end

local function parsePipeline(line)
    local tokens, terr = tokenize(line)
    if not tokens then return nil, terr end
    if #tokens == 0 then return nil end

    local background = false
    if tokens[#tokens].kind == "op" and tokens[#tokens].val == "&" then
        background = true
        table.remove(tokens)
    end
    if #tokens == 0 then return nil, "Syntax error near '&'" end

    local stages = { { args = {} } }
    local redirect = nil
    local i = 1
    while i <= #tokens do
        local tk = tokens[i]
        if tk.kind == "op" and tk.val == "|" then
            if redirect then
                return nil, "Syntax error: output redirection only allowed on final stage"
            end
            if #stages[#stages].args == 0 then return nil, "Syntax error near '|'" end
            stages[#stages + 1] = { args = {} }
        elseif tk.kind == "op" and tk.val == "&" then
            return nil, "Unexpected '&' in pipeline"
        elseif tk.kind == "op" and (tk.val == ">" or tk.val == ">>") then
            if redirect then
                return nil, "Syntax error: multiple output redirections"
            end
            local nextTk = tokens[i + 1]
            if not nextTk or nextTk.kind ~= "word" then
                return nil, "Missing file after '" .. tk.val .. "'"
            end
            redirect = { mode = (tk.val == ">>") and "a" or "w", path = nextTk.val }
            i = i + 1
        elseif tk.kind == "word" then
            local cur = stages[#stages].args
            cur[#cur + 1] = tk.val
        end
        i = i + 1
    end

    if #stages[#stages].args == 0 then return nil, "Incomplete pipeline" end
    return { stages = stages, redirect = redirect, background = background, source = line }
end

local builtinLibrary = sys.lib.require("shell_builtins")
local procReadCapabilities = sys.lib.require("proc_read_caps")
local builtins = {}
for name, handler in pairs(builtinLibrary.commands) do
    builtins[name] = handler
end

local shellNativeCommands = builtinLibrary.shellNativeCommands or {}
local nativeCommands = {}

local function parseJobId(value)
    if type(value) ~= "string" then return nil end
    local digits = value:match("^%%(%d+)$") or value:match("^(%d+)$")
    local number = digits and tonumber(digits) or nil
    if not number or number < 1 or number % 1 ~= 0 or number == math.huge then
        return nil
    end
    return number
end

local function findJob(jobId, includeCompleted)
    for _, job in ipairs(bgJobs) do
        if job.id == jobId then return job, "active" end
    end
    if includeCompleted then
        for _, job in ipairs(completedJobs) do
            if job.id == jobId then return job, "completed" end
        end
    end
    return nil
end

local function removeCompletedJob(target)
    for i = #completedJobs, 1, -1 do
        if completedJobs[i] == target then
            table.remove(completedJobs, i)
            return true
        end
    end
    return false
end

local function completedJobMessage(job)
    local elapsed = math.max(0, (job.completedAt or sys.time.uptime()) - (job.startedAt or sys.time.uptime()))
    if type(job.exitCode) == "number" then
        local status = job.exitCode == 0 and "Done" or "Exit"
        return string.format("[%d] %s (code %d, %.2fs): %s",
            job.id, status, job.exitCode, elapsed, job.command)
    end
    return string.format("[%d] Done (status unavailable, %.2fs): %s",
        job.id, elapsed, job.command)
end

local function activeJobPids(job)
    local alive = {}
    for _, pid in ipairs(job.pidList) do
        if job.pids[pid] and sys.proc.isAlive(pid) then
            alive[#alive + 1] = pid
        end
    end
    return alive
end

local function latestActiveJob()
    for i = #bgJobs, 1, -1 do
        local job = bgJobs[i]
        if #activeJobPids(job) > 0 then return job end
    end
    return nil
end

local function currentJobStates()
    local states = {}
    local ok, processes = pcall(sys.proc.list)
    if ok and type(processes) == "table" then
        for _, process in ipairs(processes) do
            if type(process) == "table" and type(process.pid) == "number" then
                states[process.pid] = process.state
            end
        end
    end
    return states
end

local function describeJobState(job, states)
    local liveCount, stoppedCount, unknownCount = 0, 0, 0
    for pid in pairs(job.pids) do
        if sys.proc.isAlive(pid) then
            liveCount = liveCount + 1
            if states[pid] == "stopped" then
                stoppedCount = stoppedCount + 1
            elseif states[pid] == nil then
                unknownCount = unknownCount + 1
            end
        end
    end
    if liveCount == 0 then return job.state == "cleanup" and "CLEANUP" or "EXITING" end
    if stoppedCount == liveCount then return "STOPPED" end
    if stoppedCount > 0 then return "MIXED" end
    if unknownCount > 0 then return "UNKNOWN" end
    return "RUNNING"
end

nativeCommands.keytest = function(_, args, ctx)
    if #args > 1 then return ctx.err("Usage: keytest") end
    ctx.out("Apasa taste pt coduri (q sau Ctrl+C pt iesire)...", "9")
    while true do
        local msg = sys.ipc.recv(backgroundJobPollInterval())
        if not msg then
            reconcileBgExits()
        elseif msg.topic == "proc.signal" then
            return
        elseif msg.topic == "tty.ready" then
            attachTTY()
        elseif msg.topic == "proc.exit" then
            handleProcExit(msg.payload)
            reconcileBgExits()
        elseif msg.topic == "tty.input" then
            local payload = msg.payload
            ctx.out(string.format("  ev=%-11s p1=%s", tostring(payload.ev), tostring(payload.p1)), "8")
            if payload.ev == "char" and payload.p1 == "q" then return end
        end
    end
end

nativeCommands.history = function(_, args, ctx)
    if args[2] == "-c" then
        if #args > 2 then return ctx.err("Usage: history [limit|-c]") end
        for i = #history, 1, -1 do history[i] = nil end
        ctx.out("history: cleared")
        return
    end
    if #args > 2 then return ctx.err("Usage: history [limit|-c]") end
    local limit = #history
    if args[2] then
        limit = tonumber(args[2])
        if not limit or limit ~= limit or limit == math.huge or limit < 0 or limit % 1 ~= 0 then
            return ctx.err("history: limit must be a non-negative integer")
        end
    end
    local first = math.max(1, #history - limit + 1)
    for i = first, #history do
        ctx.out(string.format("%4d  %s", i, history[i]))
    end
end

nativeCommands.jobs = function(_, args, ctx)
    if args[2] then return ctx.err("Usage: jobs") end
    drainBgExits()
    local states = currentJobStates()
    local shown = 0
    for _, job in ipairs(bgJobs) do
        shown = shown + 1
        local elapsed = math.max(0, sys.time.uptime() - (job.startedAt or sys.time.uptime()))
        ctx.out(string.format("[%d] %-8s %6.2fs PID %-16s %s",
            job.id, describeJobState(job, states), elapsed, table.concat(job.pidList, ","), job.command))
    end
    for _, job in ipairs(completedJobs) do
        shown = shown + 1
        ctx.out(completedJobMessage(job))
    end
    if shown == 0 then ctx.out("(no jobs)", "8") end
end

nativeCommands.bg = function(_, args, ctx)
    if #args > 2 then return ctx.err("Usage: bg [%job]") end
    local jobId = nil
    if args[2] then
        jobId = parseJobId(args[2])
        if not jobId then return ctx.err("bg: invalid job id") end
    end

    drainBgExits()
    local job = jobId and findJob(jobId, false) or latestActiveJob()
    if not job then return ctx.err("bg: no such active job") end
    local pids = activeJobPids(job)
    if #pids == 0 then
        drainBgExits()
        return ctx.err("bg: job has already completed")
    end

    setJobOutputMode(job, false)
    local resumed = 0
    for _, pid in ipairs(pids) do
        local callOK, sent, signalErr = pcall(sys.proc.signal, pid, sys.signals.SIGCONT)
        if callOK and sent then
            resumed = resumed + 1
        elseif sys.proc.isAlive(pid) then
            return ctx.err("bg: cannot resume PID " .. tostring(pid) .. ": "
                .. tostring(callOK and signalErr or sent))
        end
    end
    drainBgExits()
    if resumed == 0 then return ctx.err("bg: no live processes to resume") end
    ctx.out(string.format("[%d] Running %s", job.id, job.command), "5")
end

nativeCommands.fg = function(_, args, ctx)
    if #args > 2 then return ctx.err("Usage: fg [%job]") end
    local jobId = nil
    if args[2] then
        jobId = parseJobId(args[2])
        if not jobId then return ctx.err("fg: invalid job id") end
    end

    drainBgExits()
    local job = jobId and findJob(jobId, false) or latestActiveJob()
    if not job then return ctx.err("fg: no such active job") end
    local pids = activeJobPids(job)
    if #pids == 0 then
        drainBgExits()
        return ctx.err("fg: job has already completed")
    end

    waitForTTY()
    local currentTTY = sys.registry.get("tty")
    if not currentTTY then return ctx.err("fg: TTY service unavailable") end

    local attachOK, attached, attachErr = pcall(
        currentTTY.attach, id, pids[#pids], pids)
    if not attachOK or attached ~= true then
        drainBgExits()
        pids = activeJobPids(job)
        if #pids == 0 then
            return ctx.err("fg: job has already completed")
        end
        currentTTY = sys.registry.get("tty")
        if not currentTTY then return ctx.err("fg: TTY service unavailable") end
        attachOK, attached, attachErr = pcall(
            currentTTY.attach, id, pids[#pids], pids)
        if not attachOK or attached ~= true then
            attachTTY()
            return ctx.err("fg: cannot acquire foreground TTY: "
                .. tostring(attachOK and attachErr or attached))
        end
    end
    tty = currentTTY
    setJobOutputMode(job, true)
    ctx.out("[" .. tostring(job.id) .. "] " .. job.command, "9")

    for _, pid in ipairs(pids) do
        local callOK, sent, signalErr = pcall(sys.proc.signal, pid, sys.signals.SIGCONT)
        if (not callOK or not sent) and sys.proc.isAlive(pid) then
            setJobOutputMode(job, false)
            attachTTY()
            return ctx.err("fg: cannot resume PID " .. tostring(pid) .. ": "
                .. tostring(callOK and signalErr or sent))
        end
    end

    waitForeground(pids)
    drainBgExits()
    setJobOutputMode(job, false)
    if tty and tty.leaveAltScreen then pcall(tty.leaveAltScreen, id) end
    attachTTY()
end

local function waitForBackgroundJob(job)
    while true do
        local stillActive = false
        for _, active in ipairs(bgJobs) do
            if active == job then stillActive = true; break end
        end
        if not stillActive then return true end
        if job.remaining <= 0 then
            reconcileBgExits()
            for _, active in ipairs(bgJobs) do
                if active == job then
                    return false, "resource cleanup is pending: " .. tostring(job.closeError or "close failed")
                end
            end
            return true
        end

        local msg = sys.ipc.recv(1.0)
        if msg then
            if msg.topic == "proc.exit" then
                handleProcExit(msg.payload)
                reconcileBgExits()
            elseif msg.topic == "tty.ready" then
                attachTTY()
            elseif msg.topic == "proc.signal" and msg.payload
                and msg.payload.signal == sys.signals.SIGINT then
                return false, "interrupted; background job continues"
            end
        else
            reconcileBgExits()
        end
    end
end

nativeCommands.wait = function(_, args, ctx)
    if #args > 2 then return ctx.err("Usage: wait [%job]") end
    local targets = {}
    if args[2] then
        local jobId = parseJobId(args[2])
        if not jobId then return ctx.err("wait: invalid job id") end
        local job, state = findJob(jobId, true)
        if not job then return ctx.err("wait: no such job") end
        if state == "completed" then
            ctx.out(completedJobMessage(job))
            removeCompletedJob(job)
            return
        end
        targets[1] = job
    else
        for _, job in ipairs(bgJobs) do targets[#targets + 1] = job end
        for _, job in ipairs(completedJobs) do targets[#targets + 1] = job end
    end

    for _, job in ipairs(targets) do
        local ok, waitErr = waitForBackgroundJob(job)
        if not ok then return ctx.err("wait: " .. tostring(waitErr)) end
        ctx.out(completedJobMessage(job))
        removeCompletedJob(job)
    end
end

local function resolveExecutable(cmd)
    if type(cmd) ~= "string" or #cmd == 0 then return nil end
    local resolver = builtinLibrary.lookupCommand
    if type(resolver) ~= "function" then return nil end
    local callOK, kind, detail = pcall(resolver, sys, cmd)
    if not callOK then return nil end
    if kind == "binary" or kind == "path" then return detail end
    return nil
end

local function builtinStageCapabilities(name, args)
    local requested = builtinLibrary.capabilities[name]
    local granted = {}
    if type(requested) ~= "table" then return granted end

    local targetPaths = {}
    if args then
        if name == "rm" then
            local parseOptions = true
            for i = 2, #args do
                local value = args[i]
                if parseOptions and value == "--" then
                    parseOptions = false
                elseif parseOptions and (value == "-r" or value == "-R" or value == "--recursive") then
                elseif parseOptions and value:sub(1, 1) == "-" then
                else
                    targetPaths[#targetPaths + 1] = value
                end
            end
        elseif type(args[2]) == "string" then
            targetPaths[1] = args[2]
        end
    end

    local protectedWrite = false
    if name == "mkdir" or name == "rm" or name == "write" then
        for _, targetPath in ipairs(targetPaths) do
            local resolveOK, resolved = pcall(sys.fs.resolve, targetPath)
            if resolveOK and type(resolved) == "string" then
                local protectedOK, isProtected = pcall(sys.fs.isProtected, resolved)
                if protectedOK and isProtected == true then
                    protectedWrite = true
                    break
                end
            end
        end
    end

    local resolvedPath = nil
    if name == "cat" and type(args) == "table" and type(args[2]) == "string" then
        local resolveOK, resolved = pcall(sys.fs.resolve, args[2])
        if resolveOK and type(resolved) == "string" then
            resolvedPath = resolved
        end
    end
    local procReadCapability = resolvedPath and procReadCapabilities[resolvedPath] or nil

    for capability, enabled in pairs(requested) do
        local needed = enabled
        if name == "cat" then
            needed = procReadCapability == capability
        elseif capability == "fs_sys" then
            needed = protectedWrite
        elseif name == "svc" and capability == "signal" then
            local operation = args and args[2] or "list"
            needed = operation == "start" or operation == "stop" or operation == "restart"
        end

        if needed and sys.proc.hasCap(me.pid, capability) == true then
            granted[capability] = true
        end
    end
    return granted
end

local foregroundOnlyExecutables = {
    ["edit.lua"] = true,
    ["top.lua"] = true,
    ["sysmon.lua"] = true,
    ["man.lua"] = true,
    ["nyx-debug.lua"] = true,
}

local function prepareStages(plan)
    local prepared = {}
    for i = 1, #plan.stages do
        local args = plan.stages[i].args
        local cmd = args[1]

        if cmd == "sudo" then
            local subCmd = args[2]
            if not subCmd then
                return nil, "Usage: sudo <bin_cmd> [args...]  ex: sudo edit /etc/modules.json"
            end
            if subCmd:find("[/\\]") or subCmd:find("%.%.") then
                return nil, "sudo: only commands from /bin/ are allowed"
            end
            if not hasFsSys then
                return nil, "sudo: shell does not hold 'fs_sys' capability"
            end
            local binPath = "/bin/" .. subCmd .. ".lua"
            if not (sys.fs.exists(binPath) and not sys.fs.isDir(binPath)) then
                return nil, "sudo: command not found in /bin/: " .. tostring(subCmd)
            end
            if (#plan.stages > 1 or plan.background)
                and foregroundOnlyExecutables[subCmd .. ".lua"] then
                return nil, "sudo " .. subCmd .. ": interactive applications require the foreground terminal"
            end
            local sudoCaps = {
                fs_sys = true,
            }

            if subCmd == "top" then
                sudoCaps.proc_inspect = true
                sudoCaps.monitor_read = true
            elseif subCmd == "sysmon" then
                sudoCaps.monitor_read = true
            end


            if subCmd == "nyx-debug" then
                sudoCaps.signal = true
                sudoCaps.proc_inspect = true
                sudoCaps.monitor_read = true
                sudoCaps.log_read = true
            end

            prepared[i] = {
                kind = "external",
                name = subCmd,
                path = binPath,
                args = { table.unpack(args, 3) },
                caps = sudoCaps,
            }
        elseif shellNativeCommands[cmd] then
            local handler = nativeCommands[cmd]
            if type(handler) ~= "function" then
                return nil, "Shell-native command is not registered: " .. tostring(cmd)
            end
            if #plan.stages > 1 or plan.background then
                return nil, cmd .. ": shell-session commands require a standalone foreground prompt"
            end
            prepared[i] = {
                kind = "native",
                name = cmd,
                fn = handler,
                args = args,
                caps = {},
            }
        elseif builtins[cmd] then
            if cmd == "clear" and (#plan.stages > 1 or plan.background) then
                return nil, "clear: terminal control requires a standalone foreground command"
            end
            if cmd == "crash" and plan.background then
                return nil, "crash: this shell lifecycle test cannot run in the background"
            end
            prepared[i] = {
                kind = "builtin",
                name = cmd,
                fn = builtins[cmd],
                args = args,
                caps = builtinStageCapabilities(cmd, args),
            }
        else
            local binPath = resolveExecutable(cmd)
            if not binPath then
                return nil, "Command not found: " .. tostring(cmd)
            end
            local executableFile = binPath:match("([^/]+)$") or binPath
            if (#plan.stages > 1 or plan.background) and foregroundOnlyExecutables[executableFile] then
                return nil, tostring(cmd) .. ": interactive applications require the foreground terminal"
            end
            prepared[i] = {
                kind = "external",
                name = cmd,
                path = binPath,
                args = { table.unpack(args, 2) },
                caps = cmd == "top" and { proc_inspect = true, monitor_read = true }
                    or (cmd == "sysmon" and { monitor_read = true } or {}),
            }
        end
    end
    return prepared
end

local function executePipeline(plan)
    waitForTTY()
    if not tty then return end

    local ttyOut = makeTtyStream("0")
    local ttyErr = makeTtyStream("e")

    local finalOut = plan.background and backgroundSink or ttyOut
    local jobRouters = nil
    local processStderr = ttyErr
    if plan.background then
        jobRouters = {}
        local stderrRouter = makeJobOutputRouter(ttyErr)
        jobRouters.stderr = stderrRouter
        processStderr = stderrRouter
        if not plan.redirect then
            local stdoutRouter = makeJobOutputRouter(ttyOut)
            jobRouters.stdout = stdoutRouter
            finalOut = stdoutRouter
        end
    end

    local prepared, prepErr = prepareStages(plan)
    if not prepared then
        ttyErr.writeLine("err: " .. tostring(prepErr))
        return
    end

    local n = #prepared
    local pipes = {}

    local function closeEndpoint(handle, label)
        if handle == nil then return true end
        local okLookup, closeMethod = pcall(function() return handle.close end)
        if not okLookup or type(closeMethod) ~= "function" then
            return false, tostring(okLookup and "missing close()" or closeMethod)
        end
        local okClose, result, detail = pcall(closeMethod)
        if not okClose then return false, tostring(result) end
        if result == false then return false, tostring(detail or (label .. " close failed")) end
        return true
    end

    local function closeAllShellPipes()
        local errors = {}
        for k = #pipes, 1, -1 do
            local p = pipes[k]
            if p then
                if p.wOpen then
                    local ok, err = closeEndpoint(p.w, "pipe writer")
                    if ok then
                        p.wOpen = false
                    else
                        errors[#errors + 1] = "writer " .. k .. ": " .. tostring(err)
                    end
                end
                if p.rOpen then
                    local ok, err = closeEndpoint(p.r, "pipe reader")
                    if ok then
                        p.rOpen = false
                    else
                        errors[#errors + 1] = "reader " .. k .. ": " .. tostring(err)
                    end
                end
            end
        end
        return #errors == 0, errors
    end

    for i = 1, n - 1 do
        local callOk, r, w, pipeErr = pcall(sys.io.pipe)
        local rOk, rClose = false, nil
        local wOk, wClose = false, nil
        if type(r) == "table" then
            rOk, rClose = pcall(function() return r.close end)
            rOk = rOk and type(rClose) == "function"
        end
        if type(w) == "table" then
            wOk, wClose = pcall(function() return w.close end)
            wOk = wOk and type(wClose) == "function"
        end
        if not callOk or not rOk or not wOk then
            local partialCleanupErrors = {}
            if rOk then
                local ok, err = closeEndpoint(r, "partial pipe reader")
                if not ok then partialCleanupErrors[#partialCleanupErrors + 1] = "reader: " .. tostring(err) end
            end
            if wOk then
                local ok, err = closeEndpoint(w, "partial pipe writer")
                if not ok then partialCleanupErrors[#partialCleanupErrors + 1] = "writer: " .. tostring(err) end
            end
            local cleanupOk, cleanupErrors = closeAllShellPipes()
            local reason = not callOk and tostring(r)
                or (type(w) == "string" and w)
                or (type(pipeErr) == "string" and pipeErr)
                or (not rOk and "pipe returned an invalid reader handle")
                or "pipe returned an invalid writer handle"
            ttyErr.writeLine("err: cannot allocate pipeline pipe " .. tostring(i)
                .. ": " .. tostring(reason))
            for _, item in ipairs(partialCleanupErrors) do cleanupErrors[#cleanupErrors + 1] = item end
            if not cleanupOk or #cleanupErrors > 0 then
                ttyErr.writeLine("err: pipe allocation rollback had cleanup errors: "
                    .. table.concat(cleanupErrors, "; "))
            end
            return
        end
        pipes[i] = { r = r, w = w, rOpen = true, wOpen = true }
    end

    local function closeShellRead(idx)
        local p = pipes[idx]
        if p and p.rOpen then
            local ok, err = closeEndpoint(p.r, "pipe reader")
            if ok then
                p.rOpen = false
            else
                ttyErr.writeLine("err: pipe reader cleanup: " .. tostring(err))
            end
        end
    end
    local function closeShellWrite(idx)
        local p = pipes[idx]
        if p and p.wOpen then
            local ok, err = closeEndpoint(p.w, "pipe writer")
            if ok then
                p.wOpen = false
            else
                ttyErr.writeLine("err: pipe writer cleanup: " .. tostring(err))
            end
        end
    end


    local fileHandle = nil
    if plan.redirect then
        local openOk, h, oerr = pcall(sys.fs.open, plan.redirect.path, plan.redirect.mode)
        if not openOk or not h then
            local cleanupOk, cleanupErrors = closeAllShellPipes()
            ttyErr.writeLine("err: Cannot open " .. plan.redirect.path .. ": "
                .. tostring(openOk and oerr or h))
            if not cleanupOk then
                ttyErr.writeLine("err: pipe cleanup after redirection failure: "
                    .. table.concat(cleanupErrors, "; "))
            end
            return
        end
        fileHandle = h
        local autoFlush = plan.background and type(h.flush) == "function"
        finalOut = {
            write = function(s)
                local ok, werr = pcall(h.write, tostring(s))
                if not ok then return false, tostring(werr) end
                if autoFlush then pcall(h.flush) end
                return true
            end,
            writeLine = function(s)
                local ok, werr = pcall(h.write, tostring(s or "") .. "\n")
                if not ok then return false, tostring(werr) end
                if autoFlush then pcall(h.flush) end
                return true
            end,
            close = function()
                local ok, result, detail = pcall(h.close)
                if not ok then return false, tostring(result) end
                if result == false then return false, tostring(detail or "redirect close failed") end
                return true
            end,
        }
    end

    local spawnedPids = {}
    local spawnFailed = false

    for i = 1, n do
        local st = prepared[i]
        if st.kind == "external" or n > 1 or plan.background then
            local stageIn  = (i > 1) and pipes[i - 1].r or nil
            local stageOut = (i < n) and pipes[i].w or finalOut
            local processName, processPath, processArgs
            if st.kind == "external" then
                processName = st.name
                processPath = st.path
                processArgs = st.args
            else
                processName = "builtin-" .. st.name
                processPath = "/sys/modules/shell/builtin_runner.lua"
                processArgs = { st.name, stageIn and "1" or "0" }
                for argIndex = 2, #st.args do
                    processArgs[#processArgs + 1] = st.args[argIndex]
                end
            end

            local spawnOk, cpid, serr = pcall(sys.proc.spawn, processName, processPath, {
                tty = id,
                caps = st.caps,
                io = { stdin = stageIn, stdout = stageOut, stderr = processStderr },
                args = processArgs,
            })
            if not spawnOk then
                serr = cpid
                cpid = nil
            end
            if i > 1 then closeShellRead(i - 1) end
            if i < n then closeShellWrite(i) end
            if not cpid then
                ttyErr.writeLine("err: " .. tostring(serr))
                spawnFailed = true
                closeAllShellPipes()

                local rollbackFailures = {}
                local rollbackErrors = {}
                for _, startedPid in ipairs(spawnedPids) do
                    if sys.proc.isAlive(startedPid) then
                        local killCallOk, killSent, killErr = pcall(sys.proc.kill,
                            startedPid, sys.signals.SIGKILL)
                        if (not killCallOk or not killSent) and sys.proc.isAlive(startedPid) then
                            rollbackErrors[startedPid] = tostring(killErr or killSent or "kill rejected")
                            pcall(sys.proc.wait, startedPid, 0)
                            local retryOk, retrySent, retryErr = pcall(sys.proc.kill,
                                startedPid, sys.signals.SIGKILL)
                            if not retryOk or not retrySent then
                                rollbackErrors[startedPid] = tostring(retryErr or retrySent or rollbackErrors[startedPid])
                            end
                        end
                    end
                end
                for _, startedPid in ipairs(spawnedPids) do
                    pcall(sys.proc.wait, startedPid, 0)
                    if sys.proc.isAlive(startedPid) then
                        rollbackFailures[#rollbackFailures + 1] = tostring(startedPid)
                            .. " (" .. tostring(rollbackErrors[startedPid] or "still alive") .. ")"
                    end
                end
                if #rollbackFailures > 0 then
                    ttyErr.writeLine("err: pipeline rollback incomplete for PID(s): "
                        .. table.concat(rollbackFailures, ", "))
                end
                spawnedPids = {}
                if fileHandle then
                    pcall(fileHandle.close)
                    fileHandle = nil
                end
                break
            end
            spawnedPids[#spawnedPids + 1] = cpid
        end
    end

    if not spawnFailed then
        if #spawnedPids > 0 and not plan.background and tty then
            tty.attach(id, spawnedPids[#spawnedPids], spawnedPids)
        end
        for i = 1, n do
            local st = prepared[i]
            if (st.kind == "builtin" or st.kind == "native") and n == 1 and not plan.background then
                if st.kind == "builtin" and st.name == "crash" then
                    closeAllShellPipes()
                    if fileHandle then pcall(fileHandle.close) end
                    builtins.crash()
                end
                local stageIn  = (i > 1) and pipes[i - 1].r or nil
                local stageOut = (i < n) and pipes[i].w or finalOut
                local ctx = {
                    stdin = stageIn,
                    stdout = stageOut,
                    stderr = ttyErr,
                    tty = tty,
                    ttyId = id,
                    out = function(s, col) return stageOut.writeLine(s, col) end,
                    err = function(s) return ttyErr.writeLine("err: " .. tostring(s)) end,
                }
                local ok, rerr = xpcall(function()
                    st.fn(sys, st.args, ctx)
                end, function(e) return tostring(e) end)
                if not ok then ttyErr.writeLine("err: Runtime: " .. tostring(rerr)) end
                if i > 1 then closeShellRead(i - 1) end
                if i < n then closeShellWrite(i) end
            end
        end
    end

    closeAllShellPipes()

    if plan.background then
        if #spawnedPids > 0 then

            local job, jobErr = registerBackgroundJob(spawnedPids, fileHandle, plan.source, jobRouters)
            fileHandle = nil 
            if job then
                ttyOut.writeLine("[" .. tostring(job.id) .. "] [bg PID "
                    .. table.concat(spawnedPids, ",") .. "]", "8")
            else
                ttyErr.writeLine("err: cannot register background job: " .. tostring(jobErr))
            end
            if plan.redirect then
                ttyOut.writeLine("[bg] stdout -> " .. tostring(plan.redirect.path)
                    .. "; stderr suppressed until fg", "8")
            else
                ttyOut.writeLine("[bg] stdout/stderr suppressed until fg", "8")
            end
        elseif fileHandle then
            pcall(fileHandle.close)
            fileHandle = nil
        end
    else
        if #spawnedPids > 0 then
            if tty then tty.attach(id, spawnedPids[#spawnedPids], spawnedPids) end
            local results = waitForeground(spawnedPids)
            for _, pid in ipairs(spawnedPids) do
                local r = results[pid]
                if r and r.ok == false and r.code == 130 then
                    if tty then tty.writeln(id, "^C", "e", "f") end
                end
            end
        end

        if tty and tty.leaveAltScreen then tty.leaveAltScreen(id) end
        attachTTY()
        if fileHandle then pcall(fileHandle.close) end
    end
end

local function listBinCommands()
    local cmds = {}
    local items = sys.fs.list("/bin")
    if type(items) == "table" then
        for _, name in ipairs(items) do
            local base = name:match("^(.+)%.lua$")
            if base and #base > 0 then
                cmds[base] = true
            end
        end
    end
    return cmds
end

local function filterSortedPrefix(candidates, prefix, appendOnSingle)
    local out = {}
    for _, c in ipairs(candidates) do
        if #prefix == 0 or c:sub(1, #prefix) == prefix then
            out[#out + 1] = c
        end
    end
    table.sort(out)
    local disp = {}
    for i = 1, #out do disp[i] = out[i] end
    if #out == 1 and appendOnSingle then
        out[1] = out[1] .. appendOnSingle
    end
    return out, disp
end

local function completeVfsPath(tok, dirsOnly, inQuote)
    local dirPart, basePart = tok:match("^(.*[/\\])([^/\\]*)$")
    if not dirPart then
        dirPart = ""
        basePart = tok
    end
    local lookupDir = (dirPart == "") and "." or dirPart
    local items = sys.fs.list(lookupDir)
    if type(items) ~= "table" then return {}, {} end

    local resolvedDir = sys.fs.resolve(lookupDir)
    local matches, disp = {}, {}
    for _, name in ipairs(items) do
        if #basePart == 0 or name:sub(1, #basePart) == basePart then
            local full = (resolvedDir == "/") and ("/" .. name) or (resolvedDir .. "/" .. name)
            local isD = sys.fs.isDir(full)
            if not dirsOnly or isD then
                local suffix = isD and "/" or ""
                matches[#matches + 1] = dirPart .. name .. suffix
                disp[#disp + 1] = name .. suffix
            end
        end
    end
    if #matches > 1 then
        local idx = {}
        for i = 1, #matches do idx[i] = i end
        table.sort(idx, function(a, b) return matches[a] < matches[b] end)
        local sm, sd = {}, {}
        for i = 1, #idx do
            sm[i] = matches[idx[i]]
            sd[i] = disp[idx[i]]
        end
        matches, disp = sm, sd
    elseif #matches == 1 and not inQuote and matches[1]:sub(-1) ~= "/" then
        matches[1] = matches[1] .. " "
    end
    return matches, disp
end

local function shellCompleter(buf, pos)
    local before = buf:sub(1, pos)

    local segStart = 1
    local quote = nil
    for i = 1, #before do
        local c = before:sub(i, i)
        if quote then
            if c == quote then quote = nil end
        else
            if c == '"' or c == "'" then
                quote = c
            elseif c == "|" then
                segStart = i + 1
            end
        end
    end

    local seg = before:sub(segStart)
    local wordStart = #seg + 1
    local inQuote = (quote ~= nil)
    if inQuote then
        for i = #seg, 1, -1 do
            if seg:sub(i, i) == quote then
                wordStart = i + 1
                break
            end
        end
    else
        local i = #seg
        while i >= 1 and not seg:sub(i, i):match("[%s|>&]") do
            i = i - 1
        end
        wordStart = i + 1
    end

    local replaceStart = segStart + wordStart - 1
    local curTok = seg:sub(wordStart)
    local prefixSeg = seg:sub(1, wordStart - 1)

    local prevWords = {}
    local afterRedirect = false
    for w in prefixSeg:gmatch("%S+") do
        if w == ">" or w == ">>" then
            afterRedirect = true
        else
            afterRedirect = false
            prevWords[#prevWords + 1] = w:gsub("^[\"']", ""):gsub("[\"']$", "")
        end
    end

    if afterRedirect then
        local m, d = completeVfsPath(curTok, false, inQuote)
        return replaceStart, m, d
    end

    if #prevWords == 0 then
        if curTok:find("[/\\]") or curTok:sub(1, 1) == "." then
            local m, d = completeVfsPath(curTok, false, inQuote)
            return replaceStart, m, d
        end
        local set = listBinCommands()
        for name in pairs(builtins) do set[name] = true end
        for name in pairs(nativeCommands) do set[name] = true end
        set["sudo"] = true
        local list = {}
        for name in pairs(set) do list[#list + 1] = name end
        local m, d = filterSortedPrefix(list, curTok, inQuote and "" or " ")
        return replaceStart, m, d
    end

    local cmd = prevWords[1]

    if cmd == "sudo" and #prevWords == 1 then
        local set = listBinCommands()
        local list = {}
        for name in pairs(set) do list[#list + 1] = name end
        local m, d = filterSortedPrefix(list, curTok, inQuote and "" or " ")
        return replaceStart, m, d
    end

    if cmd == "type" then
        if curTok:find("[/\\]") or curTok:sub(1, 1) == "." then
            local m, d = completeVfsPath(curTok, false, inQuote)
            return replaceStart, m, d
        end
        local set = listBinCommands()
        for name in pairs(builtins) do set[name] = true end
        for name in pairs(nativeCommands) do set[name] = true end
        set.sudo = true
        local candidates = {}
        for name in pairs(set) do candidates[#candidates + 1] = name end
        local m, d = filterSortedPrefix(candidates, curTok, inQuote and "" or " ")
        return replaceStart, m, d
    end

    if cmd == "fg" or cmd == "bg" or cmd == "wait" then
        local candidates = {}
        for _, job in ipairs(bgJobs) do
            candidates[#candidates + 1] = "%" .. tostring(job.id)
        end
        if cmd == "wait" then
            for _, job in ipairs(completedJobs) do
                candidates[#candidates + 1] = "%" .. tostring(job.id)
            end
        end
        local m, d = filterSortedPrefix(candidates, curTok, inQuote and "" or " ")
        return replaceStart, m, d
    end

    if cmd == "svc" then
        if #prevWords == 1 then
            local m, d = filterSortedPrefix({ "list", "start", "stop", "restart" }, curTok, " ")
            return replaceStart, m, d
        elseif #prevWords == 2 and (prevWords[2] == "start" or prevWords[2] == "stop" or prevWords[2] == "restart") then
            local ok, svcs = sys.ipc.call("supervisor", "list", nil, 0.5)
            if ok and type(svcs) == "table" then
                local names = {}
                for _, s in ipairs(svcs) do names[#names + 1] = s.name end
                local m, d = filterSortedPrefix(names, curTok, " ")
                return replaceStart, m, d
            end
            return replaceStart, {}, {}
        end
    end

    if cmd == "hw" then
        if #prevWords == 1 then
            local m, d = filterSortedPrefix({ "list", "inspect" }, curTok, " ")
            return replaceStart, m, d
        elseif #prevWords == 2 and prevWords[2] == "inspect" then
            local names = {}
            for _, dev in ipairs(sys.hal.list()) do names[#names + 1] = dev.name end
            local m, d = filterSortedPrefix(names, curTok, " ")
            return replaceStart, m, d
        end
    end

    local dirsOnly = (cmd == "cd")
    local m, d = completeVfsPath(curTok, dirsOnly, inQuote)
    return replaceStart, m, d
end

local shellMode = hasFsSys and "ADMIN" or "USER"
tty.writeln(id, tostring(sys.version) .. " TTY" .. id .. " [" .. shellMode .. "]", "5", "f")

local promptPrefix = hasFsSys and "admin@nyxos:" or "user@nyxos:"
local promptSuffix = hasFsSys and "# " or "$ "

while true do
    drainBgExits()
    drainStaleTtyReady()
    waitForTTY()
    if tty then
        tty.write(id, promptPrefix .. sys.proc.getCwd() .. promptSuffix, "9", "f")
        local line, status = tty.readLine(
            id, sys, history, onShellIpc, shellCompleter, backgroundJobPollInterval)
        if status == "reattach" then
            attachTTY()
            waitForTTY()
        elseif line and #line > 0 then
            local plan, perr = parsePipeline(line)
            if not plan then
                if perr and tty then tty.writeln(id, "err: " .. perr, "e", "f") end
            else
                waitForTTY()
                executePipeline(plan)
            end
        end
    end
end
