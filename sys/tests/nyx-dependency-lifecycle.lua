local sys = ...
local me = sys.proc.self()

local TARGET = "shell-tty1"
local PROVIDER = "tty"

local siblings = {
    "shell-tty2",
    "shell-tty3",
    "shell-tty4",
}

local passed = true
local needsRestore = false
local skipped = false
local originalPid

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

local function call(method, name)
    return sys.ipc.call("supervisor", method, name, 5)
end

local function listServices()
    local ok, result = sys.ipc.call(
        "supervisor", "list", nil, 3
    )

    assert(ok and type(result) == "table",
        "!")

    return result
end

local function getService(name)
    for _, svc in ipairs(listServices()) do
        if svc.name == name then
            return svc
        end
    end

    return nil
end

local function waitFor(name, predicate, timeout)
    local deadline = sys.time.uptime() + timeout

    repeat
        local svc = getService(name)

        if svc and predicate(svc) then
            return svc
        end

        sys.proc.sleep(0.05)
    until sys.time.uptime() >= deadline

    return nil
end

local function snapshotSiblings()
    local snapshot = {}

    for _, name in ipairs(siblings) do
        local svc = assert(getService(name),
            "!")

        assert(svc.status == "running"
            and svc.health == "healthy"
            and type(svc.pid) == "number",
            "!")

        snapshot[name] = svc.pid
    end

    return snapshot
end

local function verifySiblings(snapshot)
    for name, oldPid in pairs(snapshot) do
        local svc = getService(name)

        if not svc
            or svc.status ~= "running"
            or svc.health ~= "healthy"
            or svc.pid ~= oldPid then

            return false, name
        end
    end

    return true
end

local function verifyProvider(expectedPid)
    local provider = getService(PROVIDER)
    local owner, identity = sys.registry.owner(PROVIDER)

    return provider ~= nil
        and provider.status == "running"
        and provider.health == "healthy"
        and provider.pid == expectedPid
        and owner == expectedPid
        and identity == PROVIDER
end

local function restoreTarget()
    local current = getService(TARGET)

    if current and current.status == "running"
        and current.health == "healthy" then
        return true
    end

    local ok, result = call("start", TARGET)

    if not ok then
        log("E:" .. tostring(result))
        return false
    end

    local restored = waitFor(TARGET, function(s)
        return s.status == "running"
            and s.health == "healthy"
            and type(s.pid) == "number"
    end, 8)

    return restored ~= nil
end

local runOK, runError = xpcall(function()

    assert(me.tty == 4,
        "!")

    local provider = assert(getService(PROVIDER))
    local target = assert(getService(TARGET))

    assert(provider.status == "running"
        and provider.health == "healthy"
        and type(provider.pid) == "number",
        "!")

    assert(target.status == "running"
        and target.health == "healthy"
        and type(target.pid) == "number",
        "!")

    assert(target.restartPolicy == "always",
        "!")

    originalPid = target.pid

    local providerPid = provider.pid
    local siblingSnapshot = snapshotSiblings()

    local owner, identity = sys.registry.owner(PROVIDER)

    assert(owner == providerPid and identity == PROVIDER,
        "!")

    local startOK, startResult = call("start", TARGET)

    check(174,
        startOK == true, startResult)

    check(177,
        startOK and startResult == originalPid)

    local afterStart = getService(TARGET)

    check(182,
        afterStart.status == "running"
        and afterStart.health == "healthy"
        and afterStart.pid == originalPid)

    needsRestore = true

    local stopOK, stopResult = call("stop", TARGET)

    check(191,
        stopOK == true, stopResult)

    assert(stopOK, "!")

    local stopped = waitFor(TARGET, function(s)
        return s.status == "stopped"
            and s.pid == nil
    end, 4)

    check(201,
        stopped ~= nil)

    check(204,
        not sys.proc.isAlive(originalPid))

    sys.proc.sleep(0.8)

    local stableStopped = getService(TARGET)

    check(211,
        stableStopped.status == "stopped"
        and stableStopped.pid == nil)

    check(215,
        verifyProvider(providerPid))

    local siblingsOK, changedSibling =
        verifySiblings(siblingSnapshot)

    check(221,
        siblingsOK, changedSibling)

    local restartOK, restartResult =
        call("start", TARGET)

    check(227,
        restartOK == true, restartResult)

    assert(restartOK,
        "!")

    local replacement = waitFor(TARGET, function(s)
        return s.status == "running"
            and s.health == "healthy"
            and type(s.pid) == "number"
            and s.pid ~= originalPid
    end, 8)

    check(240,
        replacement ~= nil,
        replacement and replacement.pid)

    if replacement then
        needsRestore = false

        check(247,
            replacement.pid ~= originalPid)

        check(250,
            verifyProvider(providerPid))

        local newSiblingsOK, newChanged =
            verifySiblings(siblingSnapshot)

        check(256,
            newSiblingsOK, newChanged)

        check(259,
            replacement.status == "running"
            and replacement.health == "healthy")

        check(263,
            restartResult == replacement.pid)
    end

end, function(err)
    return tostring(err)
end)

if needsRestore then
    log("!")

    local restoreOK, restoreError = pcall(restoreTarget)

    local restored = restoreOK and restoreError == true

    check(278,
        restored)

    if restored then
        needsRestore = false
    else
        log("!")
    end
end

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

if not runOK then
    
    sys.proc.exit(1)
elseif passed and not needsRestore then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
