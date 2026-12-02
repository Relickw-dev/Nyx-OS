local sys = ...
local pid = sys.proc.self().pid

local dir = "/tmp/nyx-watchdog-" .. tostring(pid)

local paths = {
    mainHog = dir .. "/main-hog.lua",
    mainTick = dir .. "/main-tick.lua",
    mainMarker = dir .. "/main-marker",
    mainResult = dir .. "/main-result",
    nestedHog = dir .. "/nested-hog.lua",
    nestedTick = dir .. "/nested-tick.lua",
    nestedMarker = dir .. "/nested-marker",
    nestedResult = dir .. "/nested-result",
    callbackHog = dir .. "/callback-hog.lua",
    callbackTick = dir .. "/callback-tick.lua",
    sourceHog = dir .. "/source-hog.lua",
    sourceTick = dir .. "/source-tick.lua",
    sourceMarker = dir .. "/source-marker",
    sourceResult = dir .. "/source-result",
    delegatedParent = dir .. "/delegated-parent.lua",
    delegatedLeaf = dir .. "/delegated-leaf.lua",
    delegatedTicker = dir .. "/delegated-ticker.lua",
}

local children = {}
local passed = true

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

local function readFile(path)
    local h = sys.fs.open(path, "r")
    if not h then return nil end

    local value = h.readAll()
    h.close()
    return value
end

local function writeHelper(path, source)
    writeFile(path, source)
end

local function spawn(name, path, args)
    local child, err = sys.proc.spawn(name, path, {
        caps = {},
        args = args or {},
    })

    assert(child, "!")
    children[#children + 1] = child
    return child
end

local function runPair(name, hogPath, tickPath, markerPath, resultPath)

    local hogPid = spawn(name .. "_hog", hogPath, {
        markerPath, resultPath
    })

    local tickPid = spawn(name .. "_ticker", tickPath, {
        markerPath
    })

    local hogOK, hogCode, hogErr =
        sys.proc.wait(hogPid, 4)

    local tickOK, tickCode, tickErr =
        sys.proc.wait(tickPid, 4)

    local result = readFile(resultPath)
    local marker = readFile(markerPath)

    local completed =
        hogOK == true and hogCode == 0
        and tickOK == true and tickCode == 0

    local preempted = result == "preempted"

    check(88,
        completed, hogErr or tickErr)

    check(91,
        preempted, result)

    check(94,
        marker == "ok")

    return completed and preempted and marker == "ok"
end

local function cleanup()
    for i = #children, 1, -1 do
        local child = children[i]

        if sys.proc.isAlive(child) then
            pcall(sys.proc.kill, child, sys.signals.SIGKILL)
        end

        pcall(sys.proc.wait, child, 2)
    end

    for _, path in pairs(paths) do
        if sys.fs.exists(path) then
            pcall(sys.fs.delete, path)
        end
    end

    if sys.fs.exists(dir) then
        pcall(sys.fs.delete, dir)
    end
end

local mode = sys.proc.watchdogMode()

if mode ~= "instruction-hook" then
    log("S")
    
    sys.proc.exit(77)
    return
end

local ok, err = xpcall(function()

    assert(not sys.fs.exists(dir),
        "!")

    assert(sys.fs.makeDir(dir),
        "!")

    writeHelper(paths.mainHog, [[
        local s, marker, result = ...

        local sum = 0

        for i = 1, 250000 do
            sum = sum + i
        end

        local preempted = s.fs.exists(marker)

        local h = assert(s.fs.open(result, "w"))
        h.write(preempted and "preempted" or "not-preempted")
        h.close()

        s.proc.exit(0)
    ]])

    writeHelper(paths.mainTick, [[
        local s, marker = ...

        local h = assert(s.fs.open(marker, "w"))
        h.write("ok")
        h.close()

        s.proc.exit(0)
    ]])

    runPair(
        167,
        paths.mainHog,
        paths.mainTick,
        paths.mainMarker,
        paths.mainResult
    )

    writeHelper(paths.nestedHog, [[
        local s, marker, result = ...

        local co = coroutine.create(function()
            local sum = 0

            for i = 1, 250000 do
                sum = sum + i
            end

            return sum
        end)

        local coOK, value = coroutine.resume(co)

        while coOK and coroutine.status(co) ~= "dead" do
            coOK, value = coroutine.resume(co)
        end

        if not coOK then
            s.proc.exit(2)
        end

        local preempted = s.fs.exists(marker)

        local h = assert(s.fs.open(result, "w"))
        h.write(preempted and "preempted" or "not-preempted")
        h.close()

        s.proc.exit(0)
    ]])

    writeHelper(paths.nestedTick, [[
        local s, marker = ...

        local h = assert(s.fs.open(marker, "w"))
        h.write("ok")
        h.close()

        s.proc.exit(0)
    ]])

    runPair(
        217,
        paths.nestedHog,
        paths.nestedTick,
        paths.nestedMarker,
        paths.nestedResult
    )

    writeHelper(paths.callbackHog, [[
        local s = ...
        s.io.write("invoke custom stdout callback")
        s.proc.exit(0)
    ]])
    writeHelper(paths.callbackTick, [[
        local s = ...
        s.io.write("ticker")
        s.proc.exit(0)
    ]])

    local callbackState = {
        callbackStarted = false,
        siblingRan = false,
        callbackReturned = false,
        callbackPreempted = false,
        callbackIterations = 0,
    }

    local helperChunk = assert(load([[
        return function()
            callbackState.callbackStarted = true
            for i = 1, 250000 do
                callbackState.callbackIterations = i
                if callbackState.siblingRan then
                    callbackState.callbackPreempted = true
                    break
                end
            end
            callbackState.callbackReturned = true
            return true
        end
    ]], "@/tmp/nyx-watchdog-helper.lua", "t", {
        callbackState = callbackState,
    }))
    local callbackHelper = helperChunk()
    local callbackChunk = assert(load([[
        local helper = callbackHelper
        return function()
            return helper()
        end
    ]], "@/tmp/nyx-watchdog-callback.lua", "t", {
        callbackHelper = callbackHelper,
    }))

    local callbackWriter = {
        write = callbackChunk(),
    }
    local tickerWriter = {
        write = function()
            for _ = 1, 250000 do
                if callbackState.callbackStarted then
                    callbackState.siblingRan = true
                    break
                end
            end
            return true
        end,
    }

    local callbackPid, callbackSpawnErr = sys.proc.spawn(
        "watchdog_callback_hog", paths.callbackHog,
        { caps = {}, io = { stdout = callbackWriter } })
    assert(callbackPid, tostring(callbackSpawnErr))
    children[#children + 1] = callbackPid

    local tickerPid, tickerSpawnErr = sys.proc.spawn(
        "watchdog_callback_ticker", paths.callbackTick,
        { caps = {}, io = { stdout = tickerWriter } })
    assert(tickerPid, tostring(tickerSpawnErr))
    children[#children + 1] = tickerPid

    local callbackOK, callbackCode, callbackErr = sys.proc.wait(callbackPid, 4)
    local tickerOK, tickerCode, tickerErr = sys.proc.wait(tickerPid, 4)

    check(246,
        callbackOK == true and callbackCode == 0,
        callbackErr)
    check(249,
        tickerOK == true and tickerCode == 0,
        tickerErr)
    check(252,
        callbackState.callbackStarted and callbackState.siblingRan
            and callbackState.callbackReturned and callbackState.callbackPreempted
            and callbackState.callbackIterations > 0,
        "stream callback was not preempted before return")

    writeHelper(paths.sourceHog, [=[
        local s, tickerPid, marker, result, chunkName = ...
        local loaded = assert(load([[
            local s, tickerPid, marker, result = ...
            s.ipc.send(tickerPid, "source-hog-started", true)
            local sum = 0
            for i = 1, 250000 do sum = sum + i end
            local h = assert(s.fs.open(result, "w"))
            h.write(s.fs.exists(marker) and "preempted" or "not-preempted")
            h.close()
        ]], chunkName, "t"))
        loaded(s, tickerPid, marker, result)
        s.proc.exit(0)
    ]=])
    writeHelper(paths.sourceTick, [[
        local s, marker = ...
        local message = s.ipc.recv(4, "source-hog-started")
        if not message then s.proc.exit(1) end
        local h = assert(s.fs.open(marker, "w"))
        h.write("ok")
        h.close()
        s.proc.exit(0)
    ]])

    local function runSourcePreemptionTest(testName, chunkName, checkId)
        if sys.fs.exists(paths.sourceMarker) then sys.fs.delete(paths.sourceMarker) end
        if sys.fs.exists(paths.sourceResult) then sys.fs.delete(paths.sourceResult) end

        local sourceTickerPid = spawn("watchdog_" .. testName .. "_ticker", paths.sourceTick, {
            paths.sourceMarker,
        })
        local sourceHogPid = spawn("watchdog_" .. testName .. "_hog", paths.sourceHog, {
            sourceTickerPid, paths.sourceMarker, paths.sourceResult, chunkName,
        })
        local sourceHogOK, sourceHogCode, sourceHogErr =
            sys.proc.wait(sourceHogPid, 4)
        local sourceTickerOK, sourceTickerCode, sourceTickerErr =
            sys.proc.wait(sourceTickerPid, 4)
        local sourceResult = readFile(paths.sourceResult)
        local sourceMarker = readFile(paths.sourceMarker)
        check(checkId,
            sourceHogOK == true and sourceHogCode == 0
            and sourceTickerOK == true and sourceTickerCode == 0,
            sourceHogErr or sourceTickerErr)
        check(checkId + 3,
            sourceResult == "preempted" and sourceMarker == "ok",
            testName .. " source frame prevented watchdog preemption: " .. tostring(sourceResult))
    end

    runSourcePreemptionTest("kernel-source", "@/boot/kernel.lua", 255)
    runSourcePreemptionTest("tty-source", "@/sys/modules/tty/init.lua", 270)
    runSourcePreemptionTest("vfs-source", "@/sys/vfs/init.lua", 276)

    writeHelper(paths.delegatedLeaf, [[
        local s = ...
        s.io.write("delegated through parent sys.io")
        s.proc.exit(0)
    ]])
    writeHelper(paths.delegatedParent, [[
        local s, leafPath = ...
        local child, childErr = s.proc.spawn("watchdog_delegated_leaf", leafPath, {
            caps = {},
            io = { stdout = { write = s.io.write } },
        })
        if not child then
            s.io.err(childErr)
            s.proc.exit(10)
        end
        local ok, code, waitErr = s.proc.wait(child, 4)
        s.proc.exit(ok and code == 0 and 0 or 11)
    ]])

    local delegatedState = {
        callbackStarted = false,
        siblingRan = false,
        callbackReturned = false,
        callbackPreempted = false,
        callbackIterations = 0,
    }
    local delegatedWriter = {
        write = function()
            delegatedState.callbackStarted = true
            for i = 1, 250000 do
                delegatedState.callbackIterations = i
                if delegatedState.siblingRan then
                    delegatedState.callbackPreempted = true
                    break
                end
            end
            delegatedState.callbackReturned = true
            return true
        end,
    }
    local delegatedTickerWriter = {
        write = function()
            for _ = 1, 250000 do
                if delegatedState.callbackStarted then
                    delegatedState.siblingRan = true
                    break
                end
            end
            return true
        end,
    }

    local delegatedParentPid, delegatedParentErr = sys.proc.spawn(
        "watchdog_delegated_parent", paths.delegatedParent,
        { caps = {}, args = { paths.delegatedLeaf }, io = { stdout = delegatedWriter } })
    assert(delegatedParentPid, tostring(delegatedParentErr))
    children[#children + 1] = delegatedParentPid
    local delegatedTickerPid, delegatedTickerErr = sys.proc.spawn(
        "watchdog_delegated_ticker", paths.callbackTick,
        { caps = {}, io = { stdout = delegatedTickerWriter } })
    assert(delegatedTickerPid, tostring(delegatedTickerErr))
    children[#children + 1] = delegatedTickerPid

    local delegatedParentOK, delegatedParentCode, delegatedParentWaitErr =
        sys.proc.wait(delegatedParentPid, 4)
    local delegatedTickerOK, delegatedTickerCode, delegatedTickerWaitErr =
        sys.proc.wait(delegatedTickerPid, 4)
    check(261,
        delegatedParentOK == true and delegatedParentCode == 0
        and delegatedTickerOK == true and delegatedTickerCode == 0,
        delegatedParentWaitErr or delegatedTickerWaitErr)
    check(264,
        delegatedState.callbackStarted and delegatedState.siblingRan
            and delegatedState.callbackReturned and delegatedState.callbackPreempted
            and delegatedState.callbackIterations > 0,
        "delegated sys.io callback was tracked against its creator instead of the executing coroutine")

end, function(e)
    return tostring(e)
end)

cleanup()

if not ok then
    log("E:" .. tostring(err))
    passed = false
end

if ok and passed then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
