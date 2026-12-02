
local sys = ...
local self = sys.proc.self()
local SIGSTOP = sys.signals.SIGSTOP
local SIGCONT = sys.signals.SIGCONT
local SIGKILL = sys.signals.SIGKILL

local totalPass, totalFail = 0, 0
local helperPath = "/tmp/nyx-pipe-lifecycle-" .. tostring(self.pid) .. ".lua"
local liveChildren = {}

local function out(message, channel)
    sys.io.writeLine(tostring(message or ""), channel or "0")
end

local function check(id, condition, detail)
    if condition then
        totalPass = totalPass + 1
    else
        totalFail = totalFail + 1
        out("F" .. tostring(id) .. (detail and (":" .. tostring(detail)) or ""), "e")
    end
    return condition
end

local helperSource = [[
local s, mode, topic, timeout, reportPid, nestedPath = ...
local me = s.proc.self()
local targetPid = type(reportPid) == "number" and reportPid > 0 and reportPid or me.ppid
local function send(suffix, payload)
    return s.ipc.send(targetPid, topic .. "_" .. suffix, payload == nil and true or payload)
end

if mode == "reader" then
    send("ready")
    local data, err = s.io.read(1)
    send("done", { data = data, err = err })
    s.proc.exit(data == "B" and 0 or 1)
elseif mode == "writer" then
    local filled, fillErr = s.io.write(string.rep("x", 65536))
    send("filled", { ok = filled, err = fillErr })
    if not filled then s.proc.exit(1) end
    local wrote, writeErr = s.io.write("B")
    send("done", { ok = wrote, err = writeErr })
    s.proc.exit(wrote and 0 or 1)
elseif mode == "timed_reader" then
    send("ready")
    local line, err = s.io.readLine(timeout)
    local quota = s.proc.quotaStats()
    send("done", { line = line, err = err, timerUsage = quota and quota.usage and quota.usage.timers or nil })
    local succeeded = (line == nil and err == "timeout")
        or ((line == "early" or line == "tail") and err == nil)
    s.proc.exit(succeeded and 0 or 1)
elseif mode == "blocked_reader" then
    send("ready")
    local data = s.io.read(1)
    s.proc.exit(data and 0 or 1)
elseif mode == "hold_writer" then
    send("ready")
    s.proc.sleep(type(timeout) == "number" and timeout > 0 and timeout or 10)
    s.proc.exit(0)
elseif mode == "delayed_writer" then
    send("ready")
    s.proc.sleep(timeout or 0.1)
    local ok, err = s.io.write("C")
    send("done", { ok = ok, err = err })
    s.proc.exit(ok and 0 or 1)
elseif mode == "owner_reader" then
    send("ready")
    local data, err = s.io.read(1)
    send("done", { data = data, err = err })
    s.proc.exit(data == "C" and err == nil and 0 or 1)
elseif mode == "pipe_owner" then
    local reader, writer = s.io.pipe()
    if not reader or not writer or type(nestedPath) ~= "string" or nestedPath == "" then
        send("ready", { error = "pipe creation or nested helper path failed" })
        s.proc.exit(1)
    end
    local readerPid, readerErr = s.proc.spawn("npl_pipe_owner_reader", nestedPath, {
        args = { "owner_reader", topic .. "_reader", 0, targetPid },
        io = { stdin = reader },
    })
    if not readerPid then
        reader.close()
        writer.close()
        send("ready", { error = "reader spawn failed: " .. tostring(readerErr) })
        s.proc.exit(1)
    end
    local writerPid, writerErr = s.proc.spawn("npl_pipe_owner_writer", nestedPath, {
        args = { "delayed_writer", topic .. "_writer", 0.1, targetPid },
        io = { stdout = writer },
    })
    if not writerPid then
        reader.close()
        writer.close()
        send("ready", {
            error = "writer spawn failed: " .. tostring(writerErr),
            readerPid = readerPid,
        })
        s.proc.exit(1)
    end
    reader.close()
    writer.close()
    send("ready", { readerPid = readerPid, writerPid = writerPid })
    s.proc.exit(0)
elseif mode == "drain_reader" then
    send("ready")
    local data = s.io.read(1)
    local eof = s.io.read(1)
    send("done", { data = data, eof = eof })
    s.proc.exit(data == "B" and eof == nil and 0 or 1)
else
    s.proc.exit(2)
end
]]

local function writeHelper()
    local handle, err = sys.fs.open(helperPath, "w")
    if not handle then return false, err end
    local ok, writeErr = pcall(handle.write, helperSource)
    local closeOK, closeResult = pcall(handle.close)
    if not ok then return false, writeErr end
    if not closeOK or closeResult == false then
        return false, closeResult
    end
    return true
end

local function receive(topic, timeout)
    local message, err = sys.ipc.recv(timeout or 2, topic)
    if not message then return nil, err end
    return message.payload, nil
end

local function invokeStream(handle, method, ...)
    if type(handle) ~= "table" then
        return nil, "missing stream handle"
    end
    local callback = handle[method]
    if type(callback) ~= "function" then
        return nil, "stream handle has no " .. tostring(method) .. "() method"
    end
    return callback(...)
end

local function spawnHelper(name, mode, topic, io, timeout, reportPid, nestedPath)
    local pid, err = sys.proc.spawn(name, helperPath, {
        args = { mode, topic, timeout or 0, reportPid or 0, nestedPath or "" },
        io = io,
    })
    if pid then liveChildren[pid] = true end
    return pid, err
end

local function close(handle)
    if handle then pcall(handle.close) end
end

local function stopChild(pid)
    if not pid or not sys.proc.isAlive(pid) then return true end
    local ok, result, err = pcall(sys.proc.kill, pid, SIGKILL)
    if not ok or result == false then
        return false, tostring(err or result)
    end
    pcall(sys.proc.wait, pid, 1)
    liveChildren[pid] = nil
    return not sys.proc.isAlive(pid)
end

local function waitChild(pid, timeout)
    if not pid then return nil, nil, "missing child PID" end
    local ok, code, err = sys.proc.wait(pid, timeout or 2)
    if ok == nil and err == "timeout" and sys.proc.isAlive(pid) then
        stopChild(pid)
        return nil, nil, "child timed out"
    end
    liveChildren[pid] = nil
    return ok, code, err
end

local function waitChildState(pid, expectedState, timeout)
    local deadline = sys.time.uptime() + (timeout or 2)
    local lastState = nil
    repeat
        for _, process in ipairs(sys.proc.list()) do
            if process.pid == pid then
                lastState = process.state
                if lastState == expectedState then return true end
                break
            end
        end
        sys.proc.sleep(0.02)
    until sys.time.uptime() >= deadline
    return false, "expected " .. tostring(expectedState)
        .. ", observed " .. tostring(lastState)
end

local function waitProcessExit(pid, timeout)
    if not pid then return false, "missing process PID" end
    local deadline = sys.time.uptime() + (timeout or 2)
    while sys.proc.isAlive(pid) and sys.time.uptime() < deadline do
        sys.proc.sleep(0.02)
    end
    return not sys.proc.isAlive(pid), sys.proc.isAlive(pid) and "process still alive" or nil
end

local function globalQuota(kind)
    local snapshot = sys.monitor.snapshot()
    local quotas = snapshot and snapshot.quotas
    local usage = quotas and quotas.usage
    return usage and (usage[kind] or 0) or nil
end

local basePipes = globalQuota("pipes")
local basePipeBytes = globalQuota("pipe_buffer_bytes")
local helperOK, helperErr = writeHelper()
check(1101, helperOK == true, helperErr)

local probeResult, probeReason = invokeStream({
    write = function() return false, "probe-reason" end,
}, "write", "probe")
check(1102, probeResult == false and probeReason == "probe-reason",
    "invokeStream did not preserve both return values")

if helperOK then
    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_reader_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_reader_waiter", "reader", topic,
            { stdin = reader })
        local ready = pid and receive(topic .. "_ready", 2) or nil
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        local firstWrite, firstWriteErr = invokeStream(writer, "write", "A")
        local stopOK, stopResult, stopErr = false, false, nil
        if pid and ready and firstWrite == true then
            stopOK, stopResult, stopErr = pcall(sys.proc.signal, pid, SIGSTOP)
        end
        local stolen = reader and reader.read(1) or nil
        local sleepOK, sleepErr = pcall(sys.proc.sleep, 0.10)
        local contOK, contResult, contErr = false, false, nil
        if pid and stopOK and stopResult == true then
            contOK, contResult, contErr = pcall(sys.proc.signal, pid, SIGCONT)
        end
        local secondWrite, secondWriteErr = invokeStream(writer, "write", "B")
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        check(1110,
            ready ~= nil and blocked == true and firstWrite == true and stopOK and stopResult == true
            and stolen == "A" and sleepOK and contOK and contResult == true
            and secondWrite == true and done and done.data == "B"
            and childOK == true and childCode == 0,
            tostring(spawnErr or blockedErr or firstWriteErr or stopErr or contErr
                or secondWriteErr or doneErr or childErr or done and done.data))
        close(writer)
        close(reader)
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_writer_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_writer_waiter", "writer", topic,
            { stdout = writer })
        local filled, filledErr = nil, nil
        if pid then filled, filledErr = receive(topic .. "_filled", 3) end
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        local firstByte = reader and reader.read(1) or nil
        local stopOK, stopResult, stopErr = false, false, nil
        if pid and filled and filled.ok == true and blocked then
            stopOK, stopResult, stopErr = pcall(sys.proc.signal, pid, SIGSTOP)
        end
        local refillOK, refillErr = invokeStream(writer, "write", "Y")
        local sleepOK, sleepErr = pcall(sys.proc.sleep, 0.10)
        local contOK, contResult, contErr = false, false, nil
        if pid and stopOK and stopResult == true then
            contOK, contResult = pcall(sys.proc.signal, pid, SIGCONT)
        end
        local secondByte = reader and reader.read(1) or nil
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 3) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        check(1120,
            filled ~= nil and filled.ok == true and blocked == true
            and firstByte == "x" and stopOK and stopResult == true
            and refillOK == true and sleepOK
            and contOK and contResult == true and secondByte == "x"
            and done and done.ok == true and childOK == true and childCode == 0,
            tostring(spawnErr or filledErr or blockedErr or stopErr or refillErr or sleepErr
                or contErr or doneErr or childErr or done and done.err))
        close(writer)
        close(reader)
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_timeout_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_timed_reader", "timed_reader", topic,
            { stdin = reader }, 0.15)
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        local stopOK, stopResult, stopErr = false, false, nil
        if pid and ready and blocked then stopOK, stopResult = pcall(sys.proc.signal, pid, SIGSTOP) end
        local sleepOK, sleepErr = pcall(sys.proc.sleep, 0.40)
        local lateWrite, lateWriteErr = invokeStream(writer, "write", "late\n")
        local contOK, contResult, contErr = false, false, nil
        if pid and stopOK and stopResult == true then
            contOK, contResult = pcall(sys.proc.signal, pid, SIGCONT)
        end
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        close(writer)
        local lateLine = reader and reader.readLine() or nil
        local eof = reader and reader.readLine() or nil
        check(1130,
            ready ~= nil and blocked == true and stopOK and stopResult == true and sleepOK
            and lateWrite == true and contOK and contResult == true
            and done and done.line == nil and done.err == "timeout" and done.timerUsage == 0
            and childOK == true and childCode == 0
            and lateLine == "late" and eof == nil,
            tostring(spawnErr or readyErr or blockedErr or stopErr or sleepErr or lateWriteErr
                or contErr or doneErr or childErr or done and done.err
                or lateLine))
        close(reader)
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_partial_late_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_partial_late_reader", "timed_reader", topic,
            { stdin = reader }, 0.15)
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        local stopOK, stopResult, stopErr = false, false, nil
        if pid and ready and blocked then stopOK, stopResult, stopErr = pcall(sys.proc.signal, pid, SIGSTOP) end
        local prefixWrite, prefixWriteErr = invokeStream(writer, "write", "late")
        local sleepOK, sleepErr = pcall(sys.proc.sleep, 0.40)
        local newlineWrite, newlineWriteErr = invokeStream(writer, "write", "\n")
        local contOK, contResult, contErr = false, false, nil
        if pid and stopOK and stopResult == true then
            contOK, contResult, contErr = pcall(sys.proc.signal, pid, SIGCONT)
        end
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        close(writer)
        local bufferedLine = reader and reader.readLine() or nil
        local eof = reader and reader.readLine() or nil
        check(1132,
            ready ~= nil and blocked == true and stopOK and stopResult == true
            and prefixWrite == true and sleepOK and newlineWrite == true
            and contOK and contResult == true and done
            and done.line == nil and done.err == "timeout" and done.timerUsage == 0
            and childOK == true and childCode == 0
            and bufferedLine == "late" and eof == nil,
            tostring(spawnErr or readyErr or blockedErr or stopErr or prefixWriteErr
                or sleepErr or newlineWriteErr or contErr or doneErr or childErr
                or done and done.err or bufferedLine))
        close(reader)
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_early_eof_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_early_eof_reader", "timed_reader", topic,
            { stdin = reader }, 0.30)
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        local stopOK, stopResult, stopErr = false, false, nil
        if pid and ready and blocked then stopOK, stopResult, stopErr = pcall(sys.proc.signal, pid, SIGSTOP) end
        local dataWrite, dataWriteErr = invokeStream(writer, "write", "tail")
        local closeOK, closeResult, closeErr = false, false, nil
        if writer then closeOK, closeResult, closeErr = pcall(writer.close) end
        local sleepOK, sleepErr = pcall(sys.proc.sleep, 0.50)
        local contOK, contResult, contErr = false, false, nil
        if pid and stopOK and stopResult == true then
            contOK, contResult, contErr = pcall(sys.proc.signal, pid, SIGCONT)
        end
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        check(1137,
            ready ~= nil and blocked == true and stopOK and stopResult == true
            and dataWrite == true and closeOK and closeResult ~= false and sleepOK
            and contOK and contResult == true and done
            and done.line == "tail" and done.err == nil and done.timerUsage == 0
            and childOK == true and childCode == 0,
            tostring(spawnErr or readyErr or blockedErr or stopErr or dataWriteErr
                or closeErr or sleepErr or contErr or doneErr or childErr
                or done and done.err))
        close(reader)
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_late_eof_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_late_eof_reader", "timed_reader", topic,
            { stdin = reader }, 0.15)
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        local stopOK, stopResult, stopErr = false, false, nil
        if pid and ready and blocked then stopOK, stopResult, stopErr = pcall(sys.proc.signal, pid, SIGSTOP) end
        local sleepOK, sleepErr = pcall(sys.proc.sleep, 0.40)
        local dataWrite, dataWriteErr = invokeStream(writer, "write", "tail")
        local closeOK, closeResult, closeErr = false, false, nil
        if writer then closeOK, closeResult = pcall(writer.close) end
        local contOK, contResult, contErr = false, false, nil
        if pid and stopOK and stopResult == true then
            contOK, contResult, contErr = pcall(sys.proc.signal, pid, SIGCONT)
        end
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        local buffered = reader and reader.readLine() or nil
        check(1138,
            ready ~= nil and blocked == true and stopOK and stopResult == true
            and sleepOK and dataWrite == true and closeOK and closeResult ~= false
            and contOK and contResult == true and done
            and done.line == nil and done.err == "timeout" and done.timerUsage == 0
            and childOK == true and childCode == 0 and buffered == "tail",
            tostring(spawnErr or readyErr or blockedErr or stopErr or sleepErr
                or dataWriteErr or closeErr or contErr or doneErr or childErr
                or done and done.err or buffered))
        close(reader)
    end

    do
        local reader, writer = sys.io.pipe()
        local prefix = string.rep("p", 8192)
        local prefixWrite, prefixWriteErr = invokeStream(writer, "write", prefix)
        local prefixRead = reader and reader.read(#prefix)
        local topic = "npl_early_timeout_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_early_timed_reader", "timed_reader", topic,
            { stdin = reader }, 0.30)
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        local stopOK, stopResult, stopErr = false, false, nil
        if pid and ready and blocked then
            stopOK, stopResult, stopErr = pcall(sys.proc.signal, pid, SIGSTOP)
        end
        local earlyWrite, earlyWriteErr = invokeStream(writer, "write", "early\n")
        local sleepOK, sleepErr = pcall(sys.proc.sleep, 0.50)
        local contOK, contResult, contErr = false, false, nil
        if pid and stopOK and stopResult == true then
            contOK, contResult, contErr = pcall(sys.proc.signal, pid, SIGCONT)
        end
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        close(writer)
        check(1135,
            prefixWrite == true and prefixRead == prefix
            and ready ~= nil and blocked == true and stopOK and stopResult == true
            and earlyWrite == true and sleepOK and contOK and contResult == true
            and done and done.line == "early" and done.err == nil and done.timerUsage == 0
            and childOK == true and childCode == 0,
            tostring(prefixWriteErr or spawnErr or readyErr or blockedErr or stopErr
                or earlyWriteErr or sleepErr or contErr or doneErr or childErr or done and done.err))
        close(reader)
    end

    do
        local reader, writer = sys.io.pipe()
        writer.close()
        local pid, spawnErr = sys.proc.spawn("npl_closed_writer", helperPath, {
            args = { "writer", "npl_closed_writer_" .. tostring(self.pid) },
            io = { stdout = writer },
        })
        close(reader)
        check(1140,
            pid == nil and type(spawnErr) == "string"
            and spawnErr:find("closed", 1, true) ~= nil,
            spawnErr)
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_writer_owner_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_writer_owner_holder", "hold_writer", topic,
            { stdout = writer }, 10)
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        close(writer)
        local childPid, inheritErr = sys.proc.spawn("npl_writer_without_owner", helperPath, {
            args = { "writer", "npl_writer_without_owner_" .. tostring(self.pid) },
            io = { stdout = writer },
        })
        local killOK, killErr = stopChild(pid)
        close(reader)
        check(1145,
            ready ~= nil and blocked == true and childPid == nil
            and type(inheritErr) == "string"
            and inheritErr:find("active caller reference", 1, true) ~= nil
            and killOK == true,
            tostring(spawnErr or readyErr or blockedErr or inheritErr or killErr))
    end

    do
        local reader, writer = sys.io.pipe()
        reader.close()
        local pid, spawnErr = sys.proc.spawn("npl_closed_reader", helperPath, {
            args = { "reader", "npl_closed_reader_" .. tostring(self.pid) },
            io = { stdin = reader },
        })
        close(writer)
        check(1150,
            pid == nil and type(spawnErr) == "string"
            and spawnErr:find("closed", 1, true) ~= nil,
            spawnErr)
    end

    do
        local reader, writer = sys.io.pipe()
        reader.close()
        local pid, spawnErr = sys.proc.spawn("npl_broken_pipe_writer", helperPath, {
            args = { "writer", "npl_broken_pipe_writer_" .. tostring(self.pid) },
            io = { stdout = writer },
        })
        close(writer)
        check(1152,
            pid == nil and type(spawnErr) == "string"
            and spawnErr:find("closed or finalized pipe writer", 1, true) ~= nil,
            spawnErr)
    end

    do
        local reader, writer = sys.io.pipe()
        local writeOK, writeErr = writer.write("B")
        writer.close()
        local topic = "npl_drain_reader_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_reader_after_eof", "drain_reader", topic,
            { stdin = reader })
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        close(reader)
        check(1155,
            writeOK == true and ready ~= nil and done and done.data == "B"
            and done.eof == nil and childOK == true and childCode == 0,
            tostring(writeErr or spawnErr or readyErr or doneErr or childErr
                or done and done.data))
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_reader_ref_owner_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_reader_ref_holder", "reader", topic,
            { stdin = reader })
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        close(reader)
        local parentRead, parentReadErr = invokeStream(reader, "read", 1)
        local parentLine, parentLineErr = invokeStream(reader, "readLine", 0.1)
        local parentAll, parentAllErr = invokeStream(reader, "readAll")
        local writeOK, writeErr = invokeStream(writer, "write", "B")
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        check(1180,
            ready ~= nil
            and parentRead == nil and parentReadErr == "Pipe reader reference is closed"
            and parentLine == nil and parentLineErr == "Pipe reader reference is closed"
            and parentAll == nil and parentAllErr == "Pipe reader reference is closed"
            and writeOK == true and done and done.data == "B" and done.err == nil
            and childOK == true and childCode == 0,
            tostring(spawnErr or readyErr or parentReadErr or parentLineErr
                or parentAllErr or writeErr or doneErr or childErr or done and done.err))
        close(writer)
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_writer_ref_owner_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_writer_ref_holder", "delayed_writer", topic,
            { stdout = writer }, 0.1)
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        close(writer)
        local tostringCalls = 0
        local staleValue = setmetatable({}, {
            __tostring = function()
                tostringCalls = tostringCalls + 1
                return "SHOULD_NOT_BE_WRITTEN"
            end,
        })
        local parentWrite, parentWriteErr = invokeStream(writer, "write", staleValue)
        local parentLineWrite, parentLineWriteErr = invokeStream(writer, "writeLine", staleValue)
        local parentClosed = writer.isClosed()
        local done, doneErr = nil, nil
        if pid then done, doneErr = receive(topic .. "_done", 2) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        local data = reader and reader.read(1) or nil
        local eof = reader and reader.read(1) or nil
        if pid and childOK == nil and sys.proc.isAlive(pid) then stopChild(pid) end
        check(1185,
            ready ~= nil
            and parentWrite == false and parentWriteErr == "Pipe writer reference is closed"
            and parentLineWrite == false and parentLineWriteErr == "Pipe writer reference is closed"
            and tostringCalls == 0
            and parentClosed == true
            and done and done.ok == true and done.err == nil
            and childOK == true and childCode == 0
            and data == "C" and eof == nil,
            tostring(spawnErr or readyErr or parentWriteErr or parentLineWriteErr
                or (tostringCalls > 0 and "revoked writer executed __tostring" or nil)
                or doneErr or childErr or done and done.err))
        close(reader)
    end

    do
        local topic = "npl_pipe_owner_exit_" .. tostring(self.pid)
        local ownerPid, ownerSpawnErr = spawnHelper("npl_pipe_owner", "pipe_owner",
            topic, nil, 0, self.pid, helperPath)
        local ownerReady, ownerReadyErr = nil, nil
        if ownerPid then ownerReady, ownerReadyErr = receive(topic .. "_ready", 3) end
        local readerPid = ownerReady and ownerReady.readerPid or nil
        local writerPid = ownerReady and ownerReady.writerPid or nil
        if readerPid then liveChildren[readerPid] = true end
        if writerPid then liveChildren[writerPid] = true end
        local ownerOK, ownerCode, ownerErr = nil, nil, nil
        if ownerPid then ownerOK, ownerCode, ownerErr = waitChild(ownerPid, 3) end
        local readerReady, readerReadyErr = nil, nil
        local writerReady, writerReadyErr = nil, nil
        if not (ownerReady and ownerReady.error) then
            if readerPid then readerReady, readerReadyErr = receive(topic .. "_reader_ready", 3) end
            if writerPid then writerReady, writerReadyErr = receive(topic .. "_writer_ready", 3) end
        end
        local writerDone, writerDoneErr = nil, nil
        local readerDone, readerDoneErr = nil, nil
        if not (ownerReady and ownerReady.error) then
            if writerPid then writerDone, writerDoneErr = receive(topic .. "_writer_done", 3) end
            if readerPid then readerDone, readerDoneErr = receive(topic .. "_reader_done", 3) end
        end
        local readerGone, readerGoneErr = false, nil
        local writerGone, writerGoneErr = false, nil
        if readerPid then readerGone, readerGoneErr = waitProcessExit(readerPid, 2) end
        if writerPid then writerGone, writerGoneErr = waitProcessExit(writerPid, 2) end
        if readerPid and not readerGone then stopChild(readerPid) end
        if writerPid and not writerGone then stopChild(writerPid) end
        check(1195,
            ownerReady ~= nil and ownerReady.error == nil
            and ownerOK == true and ownerCode == 0
            and readerPid ~= nil and writerPid ~= nil
            and readerReady ~= nil and writerReady ~= nil
            and writerDone and writerDone.ok == true and writerDone.err == nil
            and readerDone and readerDone.data == "C" and readerDone.err == nil
            and readerGone == true and writerGone == true,
            tostring(ownerSpawnErr or ownerReadyErr or ownerErr
                or ownerReady and ownerReady.error or readerReadyErr or writerReadyErr
                or writerDoneErr or readerDoneErr or readerGoneErr or writerGoneErr
                or readerDone and readerDone.data))
        if readerPid then liveChildren[readerPid] = nil end
        if writerPid then liveChildren[writerPid] = nil end
    end

    do
        local reader, writer = sys.io.pipe()
        local topic = "npl_killed_reader_" .. tostring(self.pid)
        local pid, spawnErr = spawnHelper("npl_killed_reader", "blocked_reader", topic,
            { stdin = reader })
        local ready, readyErr = nil, nil
        if pid then ready, readyErr = receive(topic .. "_ready", 2) end
        local blocked, blockedErr = false, nil
        if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
        close(reader)
        local killOK, killResult, killErr = false, false, nil
        if pid and ready then killOK, killResult, killErr = pcall(sys.proc.kill, pid, SIGKILL) end
        local childOK, childCode, childErr = nil, nil, nil
        if pid then childOK, childCode, childErr = waitChild(pid, 2) end
        local writeOK, writeErr = invokeStream(writer, "write", "x")
        local passed = ready ~= nil and blocked == true and killOK and killResult == true
            and childOK == false and childCode == 128 + SIGKILL
            and writeOK == false and writeErr == "Broken pipe"
        local detail = string.format(
            "ready=%s blocked=%s killCall=%s killResult=%s childOK=%s childCode=%s writeOK=%s writeErr=%s errors={spawn:%s ready:%s blocked:%s kill:%s child:%s}",
            tostring(ready ~= nil), tostring(blocked), tostring(killOK), tostring(killResult),
            tostring(childOK), tostring(childCode), tostring(writeOK), tostring(writeErr),
            tostring(spawnErr), tostring(readyErr), tostring(blockedErr),
            tostring(killErr), tostring(childErr))
        check(1160, passed, detail)
        close(writer)
    end
end

if helperOK then
    local reader, writer = sys.io.pipe()
    local topic = "npl_killed_timed_reader_" .. tostring(self.pid)
    local pid, spawnErr = spawnHelper("npl_killed_timed_reader", "timed_reader", topic,
        { stdin = reader }, 10)
    local ready, readyErr = nil, nil
    if pid then ready, readyErr = receive(topic .. "_ready", 2) end
    local blocked, blockedErr = false, nil
    if pid then blocked, blockedErr = waitChildState(pid, "waiting", 2) end
    local killOK, killResult, killErr = false, false, nil
    if pid and ready and blocked then killOK, killResult, killErr = pcall(sys.proc.kill, pid, SIGKILL) end
    local childOK, childCode, childErr, cleanup = nil, nil, nil, nil
    if pid then
        childOK, childCode, childErr, cleanup = sys.proc.wait(pid, 2)
        liveChildren[pid] = nil
    end
    local cleanupKinds = cleanup and cleanup.byKind or {}
    local cleanupQuota = cleanup and cleanup.quotaRemaining or {}
    local dataWrite, dataWriteErr = invokeStream(writer, "write", "alive\n")
    close(writer)
    local line = reader and reader.readLine() or nil
    local eof = reader and reader.readLine() or nil
    check(1165,
        ready ~= nil and blocked == true and killOK and killResult == true
        and childOK == false and childCode == 128 + SIGKILL
        and cleanup and cleanup.failed == 0 and cleanup.remaining == 0
        and cleanupKinds.timer == 1 and cleanupQuota.timers == 0
        and dataWrite == true and line == "alive" and eof == nil,
        tostring(spawnErr or readyErr or blockedErr or killErr or childErr or dataWriteErr
            or cleanup and cleanup.failed or line))
    close(reader)
end

do
    local reader, writer = sys.io.pipe()
    local writeOK, writeErr = writer.write("bounded")
    writer.close()
    local data, readErr = reader.readAll(7)
    check(1196,
        writeOK == true and data == "bounded" and readErr == nil,
        tostring(writeErr or readErr or data))
    close(reader)
end

do
    local reader, writer = sys.io.pipe()
    local writeOK, writeErr = writer.write("123456")
    writer.close()
    local data, readErr = reader.readAll(5)
    local tail, tailErr = reader.read(1)
    local eof = reader.read(1)
    check(1197,
        writeOK == true and data == nil and readErr == "readAll limit exceeded"
        and tail == "6" and tailErr == nil and eof == nil,
        tostring(writeErr or readErr or tailErr or data or tail or eof))
    close(reader)
end

for pid in pairs(liveChildren) do stopChild(pid) end
if sys.fs.exists(helperPath) then pcall(sys.fs.delete, helperPath) end

local finalPipes = globalQuota("pipes")
local finalPipeBytes = globalQuota("pipe_buffer_bytes")
check(1190,
    basePipes ~= nil and finalPipes == basePipes
    and basePipeBytes ~= nil and finalPipeBytes == basePipeBytes,
    "pipes=" .. tostring(finalPipes) .. "/" .. tostring(basePipes)
        .. " bytes=" .. tostring(finalPipeBytes) .. "/" .. tostring(basePipeBytes))

out(string.format("pipe-lifecycle PASS=%d FAIL=%d", totalPass, totalFail))
if totalFail > 0 then sys.proc.exit(1) end
sys.proc.exit(0)
