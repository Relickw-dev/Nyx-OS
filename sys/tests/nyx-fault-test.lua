local sys = ...
local parentPid = sys.proc.self().pid

local token = tostring(parentPid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local dir = "/tmp/nyx-fault-" .. token
local crashPath = dir .. "/crash.lua"
local healthyPath = dir .. "/healthy.lua"

local crashPid
local healthyPid
local passed = true

local readyTopic = "nyx_fault_ready_" .. token
local continueTopic = "nyx_fault_continue_" .. token
local doneTopic = "nyx_fault_done_" .. token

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

local function findProcess(pid)
    for _, p in ipairs(sys.proc.list()) do
        if p.pid == pid then return p end
    end
    return nil
end

local function supervisorSnapshot()
    local owner = sys.registry.owner("supervisor")
    local rpcOK, services = sys.ipc.call(
        "supervisor", "list", nil, 3
    )

    assert(owner == 1, "!")
    assert(rpcOK and type(services) == "table",
        "!")

    local snapshot = {}

    for _, svc in ipairs(services) do
        snapshot[svc.name] = {
            status = svc.status,
            pid = svc.pid,
            restarts = svc.restarts,
        }
    end

    return owner, snapshot
end

local function compareSnapshots(a, b)
    for name, old in pairs(a) do
        local new = b[name]

        if not new then return false, "Missing service: " .. name end

        if old.status ~= new.status
            or old.pid ~= new.pid
            or old.restarts ~= new.restarts then

            return false, "Service changed: " .. name
        end
    end

    for name in pairs(b) do
        if not a[name] then
            return false, "Unexpected service: " .. name
        end
    end

    return true
end

local function cleanup()
    for _, pid in ipairs({ healthyPid, crashPid }) do
        if pid and sys.proc.isAlive(pid) then
            pcall(sys.proc.kill, pid, sys.signals.SIGKILL)
        end

        if pid then pcall(sys.proc.wait, pid, 2) end
    end

    for _, path in ipairs({ crashPath, healthyPath }) do
        if sys.fs.exists(path) then
            pcall(sys.fs.delete, path)
        end
    end

    if sys.fs.exists(dir) then
        pcall(sys.fs.delete, dir)
    end
end

local runOK, runError = xpcall(function()

    assert(not sys.fs.exists(dir), "!")
    assert(sys.fs.makeDir(dir), "!")

    local supervisorOwnerBefore, supervisorBefore =
        supervisorSnapshot()

    check(119, sys.proc.isAlive(1))

    writeFile(crashPath, [[
        error("NYX_FAULT_ISOLATION_SENTINEL")
    ]])

    writeFile(healthyPath, [[
        local s, readyTopic, continueTopic, doneTopic = ...

        local parent = s.proc.self().ppid

        local sent, err = s.ipc.send(
            parent,
            readyTopic,
            { ready = true }
        )

        if not sent then
            s.proc.exit(10)
        end

        local msg = s.ipc.recv(8, continueTopic)

        if not msg then
            s.proc.exit(11)
        end

        local ok = s.ipc.send(parent, doneTopic, {
            alive = true,
            nonce = msg.payload.nonce,
        })

        s.proc.exit(ok and 0 or 12)
    ]])

    crashPid = assert(sys.proc.spawn(
        "nyx_fault_child",
        crashPath,
        { caps = {} }
    ))

    healthyPid = assert(sys.proc.spawn(
        "nyx_healthy_child",
        healthyPath,
        {
            caps = {},
            args = {
                readyTopic,
                continueTopic,
                doneTopic,
            },
        }
    ))

    local ready = sys.ipc.recv(3, readyTopic)

    assert(ready and ready.payload
        and ready.payload.ready,
        "!")

    check(179, true)

    local crashOK, crashCode, crashError =
        sys.proc.wait(crashPid, 3)

    local expectedCrash =
        crashOK == false
        and crashCode == 1
        and tostring(crashError):find(
            "NYX_FAULT_ISOLATION_SENTINEL", 1, true
        ) ~= nil

    check(191,
        expectedCrash, crashError)

    check(194,
        not sys.proc.isAlive(crashPid)
        and findProcess(crashPid) == nil)

    check(198,
        sys.proc.self().pid == parentPid)

    check(201,
        sys.proc.isAlive(healthyPid))

    local sent, sendErr = sys.ipc.send(
        healthyPid,
        continueTopic,
        { nonce = token }
    )

    check(210,
        sent == true, sendErr)

    local done = sys.ipc.recv(3, doneTopic)

    local siblingResponded =
        done ~= nil
        and done.payload
        and done.payload.alive == true
        and done.payload.nonce == token

    check(221,
        siblingResponded)

    local siblingOK, siblingCode, siblingError =
        sys.proc.wait(healthyPid, 3)

    check(227,
        siblingOK == true and siblingCode == 0,
        siblingError)

    local supervisorOwnerAfter, supervisorAfter =
        supervisorSnapshot()

    check(234, sys.proc.isAlive(1))

    check(236,
        supervisorOwnerAfter == supervisorOwnerBefore)

    local same, difference =
        compareSnapshots(supervisorBefore, supervisorAfter)

    check(242, same, difference)

    check(244,
        type(supervisorAfter) == "table")

    local parentStillOperational =
        sys.proc.self().pid == parentPid
        and type(sys.proc.list()) == "table"
        and type(sys.fs.exists(dir)) == "boolean"

    check(252,
        parentStillOperational)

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
