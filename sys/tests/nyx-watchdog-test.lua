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
