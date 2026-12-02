
local sys = ...
local passed = true
local cleanupNames = {}
local manager = nil
local mountState = nil

local function log(message)
    sys.io.writeLine(tostring(message), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. tostring(id) .. (detail and (":" .. tostring(detail)) or ""))
        passed = false
    end
    return condition
end

local function readSource(path)
    local handle, openErr = sys.fs.open(path, "r")
    if not handle then return nil, "open failed: " .. tostring(openErr) end
    local readOK, source = pcall(handle.readAll)
    local closeOK, closeResult, closeErr = pcall(handle.close)
    if not readOK then return nil, "read failed: " .. tostring(source) end
    if type(source) ~= "string" then return nil, "source is not a string" end
    if not closeOK or closeResult == false then
        return nil, "close failed: " .. tostring(closeErr or closeResult)
    end
    return source
end

local function cleanup()
    if manager then
        for i = #cleanupNames, 1, -1 do
            pcall(manager.unmount, cleanupNames[i], "test cleanup")
        end
    end
    if mountState then
        for path in pairs(mountState) do mountState[path] = nil end
    end
end

local runOK, runError = xpcall(function()
    local source, readErr = readSource("/boot/storage_mount_manager.lua")
    assert(source, readErr or "cannot read StorageMountManager")

    local moduleEnv = {
        coroutine = coroutine,
        error = error,
        ipairs = ipairs,
        math = math,
        pairs = pairs,
        pcall = pcall,
        string = string,
        table = table,
        tonumber = tonumber,
        tostring = tostring,
        type = type,
    }
    local chunk, compileErr = load(
        source, "@/boot/storage_mount_manager.lua", "t", moduleEnv)
    assert(type(chunk) == "function", compileErr or "cannot compile StorageMountManager")

    local factory = chunk()
    assert(type(factory) == "function", "StorageMountManager chunk did not return a factory")

    local present = {}
    local mediaPaths = {}
    mountState = {}
    local nextMountId = 1
    local mountCalls, unmountCalls, recoverCalls = 0, 0, 0
    local mountOrder = {}
    local failMountNext = false
    local failPresenceCheck = false
    local failMountPathQuery = false
    local failMountTableQuery = false
    local failRecoveryAttempts = 0
    local raceAfterSnapshot = nil

    local fakePeripheral = {
        isPresent = function(name)
            if failPresenceCheck then error("injected peripheral presence failure") end
            return present[name] == true
        end,
        call = function(name, method)
            if method ~= "getMountPath" then error("unexpected peripheral method: " .. tostring(method)) end
            if failMountPathQuery then error("injected mount-path query failure") end
            return mediaPaths[name]
        end,
    }

    local fakeVfs = {
        mounts = function()
            if failMountTableQuery then error("injected mount-table failure") end
            local out = {}
            for path, entry in pairs(mountState) do
                out[#out + 1] = { id = entry.id, path = path, fstype = entry.fstype }
            end
            if raceAfterSnapshot then
                mountState[raceAfterSnapshot.path] = raceAfterSnapshot.entry
                raceAfterSnapshot = nil
            end
            return out
        end,
        mountHostSubdirOwned = function(target, hostPath, expectedMountId)
            mountCalls = mountCalls + 1
            mountOrder[#mountOrder + 1] = target:sub(6)
            if failMountNext then
                failMountNext = false
                return false, "injected mount failure"
            end
            local current = mountState[target]
            if expectedMountId == false then
                if current then return false, "Mount point occupied" end
            elseif not current or current.id ~= expectedMountId then
                return false, "Mount ownership changed"
            end
            local id = nextMountId
            nextMountId = nextMountId + 1
            mountState[target] = {
                id = id,
                fstype = "diskfs",
                hostPath = hostPath,
            }
            return true, id
        end,
        unmountOwned = function(target, expectedMountId)
            local current = mountState[target]
            if not current then return false, "Mount not found" end
            if current.id ~= expectedMountId then
                return false, "Mount ownership changed"
            end
            mountState[target] = nil
            unmountCalls = unmountCalls + 1
            return true
        end,
        setRecoveryPending = function(target, expectedMountId, token)
            local entry = mountState[target]
            if not entry or entry.id ~= expectedMountId then return false, "Mount ownership changed" end
            if entry.recoveryToken and entry.recoveryToken ~= token then return false, "Recovery busy" end
            entry.recoveryToken = token
            return true
        end,
        cancelRecovery = function(token)
            token.cancelled = true
            for _, entry in pairs(mountState) do
                if entry.recoveryToken == token then entry.recoveryToken = nil end
            end
            return true
        end,
        recover = function(target, options, control)
            recoverCalls = recoverCalls + 1
            if control then control.yieldStep() end
            local mountedEntry = mountState[target]
            if mountedEntry then mountedEntry.recoveryToken = nil end
            if failRecoveryAttempts > 0 then
                failRecoveryAttempts = failRecoveryAttempts - 1
                return {
                    restored = 0,
                    failed = 1,
                    incomplete = true,
                    target = target,
                    maxEntries = options.maxEntries,
                    maxDepth = options.maxDepth,
                }
            end
            return {
                restored = 1,
                failed = 0,
                incomplete = false,
                target = target,
                maxEntries = options.maxEntries,
                maxDepth = options.maxDepth,
            }
        end,
    }

    local factoryOK, created = pcall(factory, {
        peripheral = fakePeripheral,
        vfs = fakeVfs,
        atomicSection = function(callback) return callback() end,
        log = function() end,
    })
    assert(factoryOK and type(created) == "table", "manager initialization failed: " .. tostring(created))
    manager = created
    local function drainRecovery()
        for _ = 1, 8 do
            local _, pending = manager.stepRecoveries(1)
            if not pending then return end
        end
        error("storage recovery worker did not drain")
    end

    local bays = { "bay_a", "bay_b", "bay_c" }
    for i = 1, #bays do
        present[bays[i]] = true
        cleanupNames[#cleanupNames + 1] = bays[i]
    end

    local cycles = 36
    local beforeMounts, beforeUnmounts, beforeRecovery = mountCalls, unmountCalls, recoverCalls
    local stressOK = true
    for cycle = 1, cycles do
        local name = bays[((cycle - 1) % #bays) + 1]
        local pathA = "diskfs/" .. name .. "/generation-" .. tostring(cycle) .. "a"
        local pathB = "diskfs/" .. name .. "/generation-" .. tostring(cycle) .. "b"
        mediaPaths[name] = pathA

        local firstOK, firstStatus = manager.mount(name, { reason = "stress attach", recover = true })
        drainRecovery()
        if not (firstOK == true and firstStatus == "mounted"
            and manager.isManaged(name) and mountState["/mnt/" .. name] ~= nil) then
            stressOK = false
        end

        local duplicateOK, duplicateStatus = manager.mount(name, { reason = "duplicate attach", recover = true })
        if not (duplicateOK == true and duplicateStatus == "unchanged") then stressOK = false end

        mediaPaths[name] = pathB
        local replacementOK, replacementStatus = manager.mount(name, { reason = "media replacement", recover = true })
        drainRecovery()
        local replaced = mountState["/mnt/" .. name]
        if not (replacementOK == true and replacementStatus == "mounted"
            and replaced ~= nil and replaced.hostPath == pathB and manager.isManaged(name)) then
            stressOK = false
        end

        mediaPaths[name] = nil
        local noMediaOK, noMediaStatus = manager.mount(name, { reason = "empty drive", recover = true })
        if not (noMediaOK == false and noMediaStatus == "no-media"
            and mountState["/mnt/" .. name] == nil and not manager.isManaged(name)) then
            stressOK = false
        end

        local reinsertPath = "diskfs/" .. name .. "/generation-" .. tostring(cycle) .. "c"
        mediaPaths[name] = reinsertPath
        local reinsertOK, reinsertStatus = manager.mount(name, { reason = "media reinsert", recover = true })
        drainRecovery()
        if not (reinsertOK == true and reinsertStatus == "mounted"
            and manager.isManaged(name) and mountState["/mnt/" .. name] ~= nil) then
            stressOK = false
        end

        local detachOK, detachStatus = manager.unmount(name, "stress detach")
        local duplicateDetachOK, duplicateDetachStatus = manager.unmount(name, "duplicate detach")
        if not (detachOK == true and detachStatus == "unmounted"
            and duplicateDetachOK == false and duplicateDetachStatus == "not-managed"
            and mountState["/mnt/" .. name] == nil and not manager.isManaged(name)) then
            stressOK = false
        end
    end

    local mountDelta = mountCalls - beforeMounts
    local unmountDelta = unmountCalls - beforeUnmounts
    local recoveryDelta = recoverCalls - beforeRecovery
    check(2301, stressOK and mountDelta == cycles * 3
        and unmountDelta == cycles * 2 and recoveryDelta == cycles * 3,
        "cycles=" .. tostring(cycles)
            .. " mounts=" .. tostring(mountDelta)
            .. " unmounts=" .. tostring(unmountDelta)
            .. " recoveries=" .. tostring(recoveryDelta))

    local emptyAfterStress = true
    for _, name in ipairs(bays) do
        if manager.isManaged(name) or mountState["/mnt/" .. name] ~= nil then
            emptyAfterStress = false
        end
    end
    check(2302, emptyAfterStress, "managed mount or VFS entry remained after stress cycles")

    present.recovery_bay = true
    mediaPaths.recovery_bay = "diskfs/recovery_bay/data"
    cleanupNames[#cleanupNames + 1] = "recovery_bay"
    failRecoveryAttempts = 1
    local recoveryFirstOK, recoveryFirstStatus = manager.mount("recovery_bay", { recover = true })
    drainRecovery()
    local recoveryBeforeRetry = recoverCalls
    local recoveryRetryOK, recoveryRetryStatus = manager.mount("recovery_bay", { recover = true })
    drainRecovery()
    local recoveryAfterRetry = recoverCalls
    local recoveryStableOK, recoveryStableStatus = manager.mount("recovery_bay", { recover = true })
    check(2303, recoveryFirstOK and recoveryFirstStatus == "mounted"
        and recoveryRetryOK and recoveryRetryStatus == "unchanged"
        and recoveryAfterRetry == recoveryBeforeRetry + 1
        and recoveryStableOK and recoveryStableStatus == "unchanged"
        and recoverCalls == recoveryAfterRetry,
        "incomplete recovery retry/completion accounting mismatch")
    local recoveryUnmountOK = manager.unmount("recovery_bay", "test complete")
    check(2304, recoveryUnmountOK == true and not manager.isManaged("recovery_bay"),
        "recovery bay did not unmount cleanly")

    present.transient_bay = true
    mediaPaths.transient_bay = "diskfs/transient_bay/data"
    cleanupNames[#cleanupNames + 1] = "transient_bay"
    local transientMountOK = manager.mount("transient_bay", { recover = false })
    local transientMountId = mountState["/mnt/transient_bay"] and mountState["/mnt/transient_bay"].id
    failMountPathQuery = true
    local pathFailureOK, pathFailureStatus = manager.mount("transient_bay", { recover = true })
    failMountPathQuery = false
    local pathFailurePreserved = manager.isManaged("transient_bay")
        and mountState["/mnt/transient_bay"] ~= nil
        and mountState["/mnt/transient_bay"].id == transientMountId
    failMountTableQuery = true
    local tableFailureOK, tableFailureStatus = manager.unmount("transient_bay", "injected failure")
    failMountTableQuery = false
    local tableFailurePreserved = manager.isManaged("transient_bay")
        and mountState["/mnt/transient_bay"] ~= nil
        and mountState["/mnt/transient_bay"].id == transientMountId
    local transientUnmountOK = manager.unmount("transient_bay", "retry after transient failure")
    check(2305, transientMountOK == true
        and pathFailureOK == false and pathFailureStatus == "mount-path-query-failed"
        and pathFailurePreserved
        and tableFailureOK == false and tableFailureStatus == "mount-table-unavailable"
        and tableFailurePreserved and transientUnmountOK == true,
        "transient failure changed or stranded the existing mount")

    present.ownership_bay = true
    mediaPaths.ownership_bay = "diskfs/ownership_bay/data"
    cleanupNames[#cleanupNames + 1] = "ownership_bay"
    local ownershipMountOK = manager.mount("ownership_bay", { recover = false })
    local foreignId = nextMountId + 50000
    mountState["/mnt/ownership_bay"] = {
        id = foreignId, fstype = "diskfs", hostPath = "foreign-owner/data",
    }
    local ownershipUnmountOK, ownershipUnmountStatus = manager.unmount("ownership_bay", "ownership replaced")
    local ownershipRetryOK, ownershipRetryStatus = manager.mount("ownership_bay", { recover = true })
    check(2306, ownershipMountOK == true
        and ownershipUnmountOK == false and ownershipUnmountStatus == "mount-ownership-lost"
        and ownershipRetryOK == false and ownershipRetryStatus == "mount-point-occupied"
        and mountState["/mnt/ownership_bay"] ~= nil
        and mountState["/mnt/ownership_bay"].id == foreignId
        and not manager.isManaged("ownership_bay"),
        "foreign replacement mount was modified or reclaimed")
    mountState["/mnt/ownership_bay"] = nil

    present.race_attach = true
    mediaPaths.race_attach = "diskfs/race_attach/data"
    cleanupNames[#cleanupNames + 1] = "race_attach"
    raceAfterSnapshot = {
        path = "/mnt/race_attach",
        entry = { id = 88001, fstype = "diskfs", hostPath = "foreign/attach" },
    }
    local raceAttachOK, raceAttachStatus = manager.mount("race_attach", { recover = false })
    check(2307, raceAttachOK == false and raceAttachStatus == "mount-point-occupied"
        and mountState["/mnt/race_attach"] ~= nil
        and mountState["/mnt/race_attach"].id == 88001
        and not manager.isManaged("race_attach"),
        "attach compare-and-swap replaced a foreign mount")
    mountState["/mnt/race_attach"] = nil

    present.race_detach = true
    mediaPaths.race_detach = "diskfs/race_detach/data"
    cleanupNames[#cleanupNames + 1] = "race_detach"
    local raceInitialOK = manager.mount("race_detach", { recover = false })
    raceAfterSnapshot = {
        path = "/mnt/race_detach",
        entry = { id = 88002, fstype = "diskfs", hostPath = "foreign/detach" },
    }
    local raceDetachOK, raceDetachStatus = manager.unmount("race_detach", "injected detach race")
    check(2308, raceInitialOK == true
        and raceDetachOK == false and raceDetachStatus == "mount-ownership-lost"
        and mountState["/mnt/race_detach"] ~= nil
        and mountState["/mnt/race_detach"].id == 88002
        and not manager.isManaged("race_detach"),
        "detach compare-and-swap removed a replacement mount")
    mountState["/mnt/race_detach"] = nil

    local bootNames = { "boot_z", "boot_b", "boot_m", "boot_a" }
    local bootDevices = { modem = { category = "modem_wireless" } }
    for i = 1, #bootNames do
        local name = bootNames[i]
        present[name] = true
        mediaPaths[name] = "diskfs/" .. name .. "/data"
        bootDevices[name] = { category = "storage" }
        cleanupNames[#cleanupNames + 1] = name
    end
    local orderBefore = #mountOrder
    local bootMounted, bootSkipped = manager.mountExisting(bootDevices)
    local expectedOrder = { "boot_a", "boot_b", "boot_m", "boot_z" }
    local orderOK = true
    for i = 1, #expectedOrder do
        if mountOrder[orderBefore + i] ~= expectedOrder[i] then orderOK = false end
    end
    check(2309, bootMounted == 4 and bootSkipped == 0 and orderOK,
        "boot enumeration was not storage-only and deterministic")
    for i = 1, #bootNames do
        manager.unmount(bootNames[i], "boot enumeration test complete")
    end

    present.absent_bay = false
    mediaPaths.absent_bay = "diskfs/absent_bay/data"
    local absentOK, absentStatus = manager.mount("absent_bay", { recover = true })
    local invalidOK, invalidStatus = manager.mount("../escape", { recover = true })
    local absentManagerFactoryOK, absentManager = pcall(factory, {
        vfs = fakeVfs,
        atomicSection = function(callback) return callback() end,
    })
    local unavailableOK, unavailableStatus = false, "factory-failed"
    if absentManagerFactoryOK and type(absentManager) == "table" then
        unavailableOK, unavailableStatus = absentManager.mount("absent_bay")
    end
    check(2310, absentOK == false and absentStatus == "peripheral-not-present"
        and invalidOK == false and invalidStatus == "invalid-peripheral-name"
        and absentManagerFactoryOK and unavailableOK == false
        and unavailableStatus == "peripheral-api-unavailable",
        "absent peripheral, invalid name, or unavailable API contract changed")

    local finalEmpty = true
    for name in pairs(present) do
        if manager.isManaged(name) or mountState["/mnt/" .. name] ~= nil then
            finalEmpty = false
        end
    end
    check(2311, finalEmpty, "managed mounts or fake VFS entries remained after recovery stress")

    log("peripheral-recovery-stress cycles=" .. tostring(cycles)
        .. " mounts=" .. tostring(mountCalls)
        .. " unmounts=" .. tostring(unmountCalls)
        .. " recoveries=" .. tostring(recoverCalls)
        .. " nextMountId=" .. tostring(nextMountId))
end, function(err)
    return tostring(err)
end)

cleanup()

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

local fakeStateEmpty = true
if mountState then
    for _ in pairs(mountState) do fakeStateEmpty = false end
end
check(2312, fakeStateEmpty, "fake mount adapter state was not cleaned")

if not passed then sys.proc.exit(1) end
sys.proc.exit(0)
