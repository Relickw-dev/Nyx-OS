
local sys = ...
local passed = true
local assertions = 0

local function check(id, condition, detail)
    assertions = assertions + 1
    if not condition then
        sys.io.writeLine("F" .. tostring(id) .. (detail and (":" .. tostring(detail)) or ""), "e")
        passed = false
    end
    return condition
end

local function readSource(path)
    local handle, openErr = sys.fs.open(path, "r")
    if not handle then return nil, "open failed: " .. tostring(openErr) end
    local readOK, source = pcall(handle.readAll)
    local closeOK, closeResult = pcall(handle.close)
    if not readOK then return nil, "read failed: " .. tostring(source) end
    if not closeOK or closeResult == false then
        return nil, "close failed: " .. tostring(closeResult)
    end
    if type(source) ~= "string" or #source == 0 then return nil, "empty source" end
    return source
end

local function compileFactory(path)
    local source, readErr = readSource(path)
    if not source then return nil, readErr end
    local env = {
        assert = assert,
        error = error,
        ipairs = ipairs,
        math = math,
        next = next,
        pairs = pairs,
        pcall = pcall,
        select = select,
        setmetatable = setmetatable,
        table = table,
        type = type,
    }
    local chunk, compileErr = load(source, "@" .. path, "t", env)
    if type(chunk) ~= "function" then return nil, "compile failed: " .. tostring(compileErr) end
    local ok, factory = pcall(chunk)
    if not ok then return nil, "factory chunk failed: " .. tostring(factory) end
    if type(factory) ~= "function" then return nil, "factory did not return a function" end
    return factory
end

local runOK, runError = xpcall(function()
    local factory, factoryErr = compileFactory("/boot/kernel/process_catalog.lua")
    check(2801, type(factory) == "function", factoryErr)
    if type(factory) ~= "function" then return end

    local invalidOK = pcall(factory, { exitHistoryCapacity = 0 })
    check(2802, invalidOK == false, "zero exit-history capacity was accepted")

    local ok, catalog = pcall(factory, { exitHistoryCapacity = 2 })
    check(2803, ok and type(catalog) == "table", "ProcessCatalog initialization failed")
    if not ok or type(catalog) ~= "table" then return end

    check(2804, catalog.peekNextPid() == 1, "initial PID cursor is not 1")
    local committed, commitErr = catalog.commitNextPid(2)
    check(2805, committed == false and catalog.peekNextPid() == 1,
        "out-of-order PID commit changed the allocator: " .. tostring(commitErr))

    local p1 = { pid = 1, ppid = 0, name = "init", state = "ready" }
    local p2 = { pid = 2, ppid = 1, name = "worker-a", state = "ready" }
    local p3 = { pid = 3, ppid = 1, name = "worker-b", state = "ready" }
    local p4 = { pid = 4, ppid = 1, name = "waiter", state = "waiting" }

    local c1 = catalog.commitNextPid(1)
    local uncommitted, uncommittedErr = catalog.addActive(p2)
    local a1, a1Err = catalog.addActive(p1)
    check(2806, c1 and a1 and uncommitted == false
        and catalog.getActive(1) == p1 and catalog.isActive(1, p1),
        "PID commit/publication ordering failed: " .. tostring(uncommittedErr or a1Err))

    local duplicate, duplicateErr = catalog.addActive(p1)
    check(2807, duplicate == false and catalog.getActive(1) == p1,
        "duplicate active PID was accepted: " .. tostring(duplicateErr))
    local wrongIdentity, identityErr = catalog.removeActive(1, p2)
    check(2808, wrongIdentity == false and catalog.getActive(1) == p1,
        "removeActive accepted a mismatched process identity: " .. tostring(identityErr))

    local c2 = catalog.commitNextPid(2)
    local c3 = catalog.commitNextPid(3)
    local c4 = catalog.commitNextPid(4)
    local a2 = catalog.addActive(p2)
    local a3 = catalog.addActive(p3)
    local a4 = catalog.addActive(p4)
    check(2809, c2 and c3 and c4 and a2 and a3 and a4 and catalog.countActive() == 4,
        "active membership count/order is inconsistent")

    local activeSnapshot = catalog.listActive()
    local ordered = activeSnapshot[1] == p1 and activeSnapshot[2] == p2
        and activeSnapshot[3] == p3 and activeSnapshot[4] == p4
    activeSnapshot[1] = nil
    check(2810, ordered and catalog.getActive(1) == p1 and catalog.countActive() == 4,
        "active list is not an isolated ordered membership snapshot")

    local invalidRecord, invalidErr = catalog.recordExit({
        pid = 1, ppid = 0, name = "init", ok = true, code = "0", time = 1,
    })
    local unknownRecord, unknownRecordErr = catalog.recordExit({
        pid = 99, ppid = 1, name = "unknown", ok = true, code = 0, time = 1,
    })
    local liveRecord, liveRecordErr = catalog.recordExit({
        pid = 2, ppid = 1, name = "worker-a", ok = false, code = 23, time = 1,
    })
    check(2811, invalidRecord == nil and unknownRecord == nil and liveRecord == nil
        and catalog.getExitSequenceBoundary() == 0,
        "invalid, unknown or not-yet-dead process consumed an exit sequence: "
            .. tostring(invalidErr or unknownRecordErr or liveRecordErr))

    p2.state = "dead"
    local record1, record1Err = catalog.recordExit({
        pid = 2, ppid = 1, name = "worker-a", ok = false, code = 23,
        err = "exit 23", time = 10,
        resourceCleanup = {
            attempted = 3, released = 2, failed = 1, remaining = 1,
            byKind = { timer = 1 }, quotaBefore = { timers = 1 },
            quotaRemaining = { timers = 1 }, quotaLeasesRemaining = 1,
        },
    })
    local removed2, removedProcess2 = catalog.removeActive(2, p2)
    local orderAfterRemove = catalog.listActive()
    check(2812, type(record1) == "table" and record1.sequence == 1
        and record1.pid == 2 and record1.code == 23 and record1.ok == false
        and removed2 and removedProcess2 == p2 and catalog.getActive(2) == nil
        and orderAfterRemove[1] == p1 and orderAfterRemove[2] == p3
        and orderAfterRemove[3] == p4 and catalog.countActive() == 3,
        "exit recording or removing a middle process corrupted active order: " .. tostring(record1Err))

    record1.name = "tampered"
    record1.resourceCleanup.byKind.timer = 99
    record1.resourceCleanup.quotaRemaining.timers = 99
    local fetched1 = catalog.getExitRecord(2)
    local history1 = catalog.getExitHistorySnapshot()
    history1[1].resourceCleanup.byKind.timer = 77
    history1[1] = nil
    check(2813, fetched1 and fetched1.name == "worker-a"
        and fetched1.resourceCleanup.byKind.timer == 1
        and fetched1.resourceCleanup.quotaRemaining.timers == 1
        and #catalog.getExitHistorySnapshot() == 1,
        "exit history leaked mutable internal records")

    local duplicateExit, duplicateExitErr = catalog.recordExit({
        pid = 2, ppid = 1, name = "worker-a", ok = true, code = 0, time = 11,
    })
    check(2814, duplicateExit == nil and catalog.getExitSequenceBoundary() == 1,
        "duplicate exit record was accepted: " .. tostring(duplicateExitErr))

    p3.state = "dead"
    local exitP3 = catalog.recordExit({
        pid = 3, ppid = 1, name = "worker-b", ok = true, code = 0, time = 12,
    })
    local removed3 = catalog.removeActive(3, p3)
    local p5 = { pid = 5, ppid = 1, name = "short-lived", state = "ready" }
    local c5 = catalog.commitNextPid(5)
    local a5 = catalog.addActive(p5)
    p5.state = "dead"
    local exitP5 = catalog.recordExit({
        pid = 5, ppid = 1, name = "short-lived", ok = true, code = 0, time = 13,
    })
    local removed5 = catalog.removeActive(5, p5)
    local bounded = catalog.getExitHistorySnapshot()
    check(2815, exitP3 and removed3 and c5 and a5 and exitP5 and removed5
        and #bounded == 2 and bounded[1].pid == 3 and bounded[1].sequence == 2
        and bounded[2].pid == 5 and bounded[2].sequence == 3
        and catalog.getExitHistoryCapacity() == 2
        and catalog.getExitSequenceBoundary() == 3
        and catalog.getExitRecord(2) == nil,
        "exit history capacity/order/sequence boundary is inconsistent")

    local reusedPid, reusedPidErr = catalog.addActive(p2)
    check(2828, reusedPid == false and catalog.getActive(2) == nil,
        "an evicted historical PID was republished: " .. tostring(reusedPidErr))

    check(2816, catalog.isKnown(1) and catalog.isKnown(3)
        and not catalog.isKnown(2) and catalog.isResolved(3),
        "known/resolved state does not follow active and bounded-exit membership")

    local waiter = p4
    local target = p1
    local registered, registerErr = catalog.registerWaiter(target.pid, waiter.pid)
    local reverse = catalog.getWaitTarget(waiter.pid)
    local duplicateWait = catalog.registerWaiter(target.pid, waiter.pid)
    check(2817, registered and reverse == target.pid and duplicateWait == false,
        "waiter registration or duplicate-wait guard failed: " .. tostring(registerErr))

    local wrongUnregister = catalog.unregisterWaiter(waiter.pid, 3)
    check(2818, wrongUnregister == false and catalog.getWaitTarget(waiter.pid) == target.pid,
        "waiter unregister ignored expected target identity")

    local consumed = catalog.takeWaiters(target.pid)
    check(2819, #consumed == 1 and consumed[1] == waiter.pid
        and catalog.getWaitTarget(waiter.pid) == target.pid,
        "takeWaiters did not consume target edge while retaining reverse waiter edge")

    local removedTarget = catalog.removeActive(target.pid, target)
    local unresolved = catalog.isResolved(target.pid)
    check(2820, removedTarget and unresolved,
        "wait target removal was not visible as resolved after target-side wakeup snapshot")

    local unregistered = catalog.unregisterWaiter(waiter.pid, target.pid)
    check(2821, unregistered and catalog.getWaitTarget(waiter.pid) == nil,
        "waiter reverse edge was not cleared after resume")

    local p6 = { pid = 6, ppid = 1, name = "waiter-b", state = "waiting" }
    local p7 = { pid = 7, ppid = 1, name = "waiter-c", state = "waiting" }
    local p8 = { pid = 8, ppid = 1, name = "target-b", state = "ready" }
    local c6 = catalog.commitNextPid(6)
    local c7 = catalog.commitNextPid(7)
    local c8 = catalog.commitNextPid(8)
    local a6 = catalog.addActive(p6)
    local a7 = catalog.addActive(p7)
    local a8 = catalog.addActive(p8)
    local w6 = catalog.registerWaiter(8, 6)
    local w7 = catalog.registerWaiter(8, 7)
    local removedWaiter = catalog.unregisterWaiter(6, 8)
    local taken = catalog.takeWaiters(8)
    table.sort(taken)
    check(2822, c6 and c7 and c8 and a6 and a7 and a8 and w6 and w7
        and removedWaiter and #taken == 1 and taken[1] == 7
        and catalog.getWaitTarget(7) == 8,
        "waiter cleanup leaked into target wakeup set or lost reverse stopped-wait state")

    local waiterCleanup, waiterCleanupTarget = catalog.unregisterWaiter(7)
    check(2823, waiterCleanup and waiterCleanupTarget == 8
        and catalog.getWaitTarget(7) == nil,
        "waiter process cleanup did not remove reverse edge")

    local noActiveWaiter, noActiveWaiterErr = catalog.registerWaiter(8, 99)
    check(2824, noActiveWaiter == false,
        "wait registration accepted a waiter that was not active: " .. tostring(noActiveWaiterErr))

    local duplicateTargetRemove, removeTargetErr = catalog.removeActive(8, p6)
    check(2825, duplicateTargetRemove == false and catalog.getActive(8) == p8,
        "removeActive removed target with mismatched owner: " .. tostring(removeTargetErr))

    
    local removed4 = catalog.removeActive(4, p4)
    local removed6 = catalog.removeActive(6, p6)
    local removed7 = catalog.removeActive(7, p7)
    local removed8 = catalog.removeActive(8, p8)
    check(2826, removed4 and removed6 and removed7 and removed8
        and catalog.countActive() == 0 and #catalog.listActive() == 0,
        "active catalog did not return to an empty state")

    local nextPid = catalog.peekNextPid()
    check(2827, nextPid == 9,
        "PID cursor was reused or advanced unexpectedly: " .. tostring(nextPid))

    local reserved = catalog.commitNextPid(9)
    local abandoned = catalog.abandonPid(9)
    local abandonedProcess = { pid = 9, ppid = 1, name = "abandoned", state = "ready" }
    local republishedAbandoned = catalog.addActive(abandonedProcess)
    check(2829, reserved and abandoned and republishedAbandoned == false
        and catalog.peekNextPid() == 10,
        "abandoned PID reservation was reusable or rolled back")

end, function(err)
    if debug and debug.traceback then return debug.traceback(err, 2) end
    return tostring(err)
end)

if not runOK then
    sys.io.writeLine("ProcessCatalog test harness error: " .. tostring(runError), "e")
    sys.proc.exit(1)
end

if passed then
    sys.io.writeLine("ProcessCatalog: " .. tostring(assertions) .. " assertions passed", "o")
    sys.proc.exit(0)
else
    sys.proc.exit(1)
end
