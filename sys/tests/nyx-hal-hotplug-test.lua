
local sys = ...
local passed = true
local mountState = {}
local manager

local function check(id, condition, detail)
    if not condition then
        sys.io.writeLine("F" .. tostring(id) .. (detail and (":" .. tostring(detail)) or ""), "e")
        passed = false
    end
    return condition
end

local function readSource(path)
    local handle, openErr = sys.fs.open(path, "r")
    if not handle then return nil, openErr end
    local readOK, source = pcall(handle.readAll)
    local closeOK, closeErr = pcall(handle.close)
    if not readOK then return nil, source end
    if not closeOK then return nil, closeErr end
    if type(source) ~= "string" or #source == 0 then return nil, "empty source" end
    return source
end

local function compileFactory(path, extraEnv)
    local source, readErr = readSource(path)
    if not source then return nil, "read: " .. tostring(readErr) end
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
        string = string,
        table = table,
        tonumber = tonumber,
        tostring = tostring,
        type = type,
        xpcall = xpcall,
    }
    for key, value in pairs(extraEnv or {}) do env[key] = value end
    local chunk, compileErr = load(source, "@" .. path, "t", env)
    if type(chunk) ~= "function" then return nil, "compile: " .. tostring(compileErr) end
    local ok, factory = pcall(chunk)
    if not ok then return nil, "execute: " .. tostring(factory) end
    if type(factory) ~= "function" then return nil, "factory missing" end
    return factory
end

local runOK, runError = xpcall(function()
    local present = {
        boot_monitor = true,
        disk_a = true,
        disk_b = true,
        display_a = true,
        modem_a = true,
        broken_a = true,
    }
    local types = {
        boot_monitor = { "monitor" },
        disk_a = { "drive" },
        disk_b = { "drive" },
        display_a = { "monitor" },
        modem_a = { "modem", "peripheral" },
        broken_a = { "sensor" },
    }
    local methods = {
        boot_monitor = { "write", "getSize" },
        disk_a = { "getMountPath", "hasData" },
        disk_b = { "getMountPath", "hasData" },
        display_a = { "write", "getSize" },
        modem_a = { "isWireless", "open", "transmit" },
        broken_a = { "getValue" },
    }
    local mediaPaths = { disk_a = "diskfs/disk_a/data" }
    local failPresence = false
    local failMethodList = false
    local publishFailureTopic = nil
    local events = {}
    local publicationObservations = {}
    local logs = {}
    local mountCalls, unmountCalls, recoverCalls = 0, 0, 0
    local nextMountId = 1
    local failMount = false

    local peripheral = {
        isPresent = function(name)
            if failPresence then error("injected isPresent failure") end
            return present[name] == true
        end,
        getType = function(name)
            local values = types[name] or {}
            return table.unpack(values)
        end,
        getMethods = function(name)
            if failMethodList and name == "broken_a" then
                error("injected getMethods failure")
            end
            local values = methods[name]
            local copy = {}
            for i = 1, #(values or {}) do copy[i] = values[i] end
            return copy
        end,
        getNames = function()
            local names = {}
            for name, isPresent in pairs(present) do
                if isPresent then names[#names + 1] = name end
            end
            table.sort(names)
            return names
        end,
        call = function(name, method)
            if method == "isWireless" then return name == "modem_a" end
            if method == "getMountPath" then
                if name == "disk_b" then return "diskfs/disk_b/data" end
                return mediaPaths[name]
            end
            error("unexpected peripheral call: " .. tostring(method))
        end,
    }

    local host = { peripheral = peripheral }
    local halFactory, halFactoryErr = compileFactory("/boot/kernel/hal_runtime.lua", {
        host = host,
    })
    check(2401, type(halFactory) == "function", halFactoryErr)
    if type(halFactory) ~= "function" then return end

    local halRuntimeOK, halRuntime = pcall(halFactory, {
        host = host,
        ASYNC_TURTLE_METHODS = {},
        readonlyView = function(value) return value end,
        reserveHostEvent = function() return {}, nil end,
        bindHostEvent = function() return true end,
        releaseHostEvent = function() return true end,
    })
    check(2402, halRuntimeOK and type(halRuntime) == "table"
        and type(halRuntime.classifyPeripheral) == "function",
        "HalRuntime did not export classifyPeripheral")
    if not halRuntimeOK or type(halRuntime) ~= "table" then return end

    local HAL = { devices = {}, claims = {}, profile = { id = 1 } }
    local scanOK, scanErr = pcall(halRuntime.scanAll, HAL)
    check(2403, scanOK and HAL.devices.boot_monitor ~= nil
        and HAL.devices.boot_monitor.category == "display",
        "boot scan did not use the shared classifier: " .. tostring(scanErr))

    local monitorOK, monitor = pcall(halRuntime.classifyPeripheral, "display_a")
    local modemOK, modem = pcall(halRuntime.classifyPeripheral, "modem_a")
    local diskOK, disk = pcall(halRuntime.classifyPeripheral, "disk_a")
    check(2404, monitorOK and monitor.category == "display"
        and modemOK and modem.category == "modem_wireless"
        and #modem.types == 2
        and diskOK and disk.category == "storage",
        "monitor/modem/drive classification contract changed")

    local storageSource, storageReadErr = readSource("/boot/storage_mount_manager.lua")
    local storageFactory
    if storageSource then
        local env = {
            coroutine = coroutine,
            error = error, ipairs = ipairs, math = math, pairs = pairs,
            pcall = pcall, string = string, table = table,
            tonumber = tonumber, tostring = tostring, type = type,
        }
        local chunk, compileErr = load(storageSource,
            "@/boot/storage_mount_manager.lua", "t", env)
        if chunk then
            local chunkOK, value = pcall(chunk)
            if chunkOK then storageFactory = value else storageReadErr = value end
        else
            storageReadErr = compileErr
        end
    end
    check(2405, type(storageFactory) == "function",
        "cannot load production StorageMountManager: " .. tostring(storageReadErr))
    if type(storageFactory) ~= "function" then return end

    local fakeVfs = {
        mounts = function()
            local rows = {}
            for path, entry in pairs(mountState) do
                rows[#rows + 1] = { path = path, id = entry.id, fstype = entry.fstype }
            end
            return rows
        end,
        mountHostSubdirOwned = function(target, hostPath, expectedMountId)
            mountCalls = mountCalls + 1
            if failMount then return false, "simulated mount failure" end
            local current = mountState[target]
            if expectedMountId == false then
                if current then return false, "Mount point occupied" end
            elseif not current or current.id ~= expectedMountId then
                return false, "Mount ownership changed"
            end
            local id = nextMountId
            nextMountId = nextMountId + 1
            mountState[target] = { id = id, fstype = "diskfs", hostPath = hostPath }
            return true, id
        end,
        unmountOwned = function(target, expectedMountId)
            local current = mountState[target]
            if not current then return false, "Mount not found" end
            if current.id ~= expectedMountId then return false, "Mount ownership changed" end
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
            return { target = target, restored = 0, failed = 0, incomplete = false }
        end,
    }

    local storageOK, storageMounts = pcall(storageFactory, {
        peripheral = peripheral,
        vfs = fakeVfs,
        atomicSection = function(callback) return callback() end,
        log = function() end,
    })
    check(2406, storageOK and type(storageMounts) == "table",
        "production StorageMountManager initialization failed: " .. tostring(storageMounts))
    if not storageOK or type(storageMounts) ~= "table" then return end
    manager = storageMounts

    local handlerFactory, handlerFactoryErr = compileFactory(
        "/boot/kernel/peripheral_event_handler.lua")
    check(2407, type(handlerFactory) == "function", handlerFactoryErr)
    if type(handlerFactory) ~= "function" then return end

    local handlerOK, handler = pcall(handlerFactory, {
        HAL = HAL,
        peripheral = peripheral,
        classifyPeripheral = halRuntime.classifyPeripheral,
        StorageMounts = storageMounts,
        ipcPublish = function(fromPid, topic, payload)
            if publishFailureTopic == topic then error("injected IPC publish failure") end
            local name = type(payload) == "table" and payload.name or nil
            local observation = { topic = topic, name = name }
            if name then
                observation.devicePresent = HAL.devices[name] ~= nil
                observation.claimPresent = HAL.claims[name] ~= nil
                observation.mountManaged = manager.isManaged(name)
                observation.mountPresent = mountState["/mnt/" .. name] ~= nil
            end
            publicationObservations[#publicationObservations + 1] = observation
            events[#events + 1] = { from = fromPid, topic = topic, payload = payload }
            return 1, 0
        end,
        klog = function(level, tag, message)
            logs[#logs + 1] = { level = level, tag = tag, message = message }
        end,
    })
    check(2408, handlerOK and type(handler) == "table"
        and type(handler.attach) == "function" and type(handler.detach) == "function",
        "peripheral event handler initialization failed: " .. tostring(handler))
    if not handlerOK or type(handler) ~= "table" then return end

    local attached, attachStatus, attachedDevice = handler.attach("disk_a")
    storageMounts.stepRecoveries(1)
    storageMounts.stepRecoveries(1)
    local attachedObservation = publicationObservations[#publicationObservations]
    check(2409, attached == true and attachStatus == "attached"
        and attachedDevice.category == "storage"
        and HAL.devices.disk_a == attachedDevice
        and storageMounts.isManaged("disk_a")
        and mountState["/mnt/disk_a"] ~= nil
        and attachedObservation and attachedObservation.topic == "hal.attached"
        and attachedObservation.devicePresent == true
        and attachedObservation.mountManaged == true
        and attachedObservation.mountPresent == true
        and mountCalls == 1 and recoverCalls == 1,
        "storage attach did not publish only after catalog and mount ownership were committed")

    local duplicateAttach, duplicateStatus = handler.attach("disk_a")
    local expectedDetachedDevice = HAL.devices.disk_a
    check(2410, duplicateAttach == true and duplicateStatus == "attached"
        and expectedDetachedDevice ~= nil
        and mountCalls == 1 and recoverCalls == 1,
        "duplicate attach repeated storage mount or recovery")

    HAL.claims.disk_a = 42
    local eventCountBeforeDetach = #events
    local detached, detachStatus, detachedDevice = handler.detach("disk_a")
    local releasedEvent = events[eventCountBeforeDetach + 1]
    local detachedEvent = events[eventCountBeforeDetach + 2]
    check(2411, detached == true and detachStatus == "detached"
        and detachedDevice == expectedDetachedDevice
        and HAL.devices.disk_a == nil and HAL.claims.disk_a == nil
        and not storageMounts.isManaged("disk_a")
        and mountState["/mnt/disk_a"] == nil and unmountCalls == 1
        and releasedEvent and releasedEvent.topic == "hal.released"
        and releasedEvent.payload.owner == 42
        and releasedEvent.payload.reason == "detached"
        and detachedEvent and detachedEvent.topic == "hal.detached"
        and publicationObservations[eventCountBeforeDetach + 1].devicePresent == false
        and publicationObservations[eventCountBeforeDetach + 1].claimPresent == false
        and publicationObservations[eventCountBeforeDetach + 1].mountManaged == true
        and publicationObservations[eventCountBeforeDetach + 2].devicePresent == false
        and publicationObservations[eventCountBeforeDetach + 2].claimPresent == false
        and publicationObservations[eventCountBeforeDetach + 2].mountManaged == false
        and publicationObservations[eventCountBeforeDetach + 2].mountPresent == false,
        "detach did not release claim, unmount storage and publish ordered events"
            .. " detached=" .. tostring(detached)
            .. " status=" .. tostring(detachStatus)
            .. " sameDevice=" .. tostring(detachedDevice == attachedDevice)
            .. " deviceCleared=" .. tostring(HAL.devices.disk_a == nil)
            .. " claimCleared=" .. tostring(HAL.claims.disk_a == nil)
            .. " managed=" .. tostring(storageMounts.isManaged("disk_a"))
            .. " mountPresent=" .. tostring(mountState["/mnt/disk_a"] ~= nil)
            .. " unmounts=" .. tostring(unmountCalls)
            .. " released=" .. tostring(releasedEvent and releasedEvent.topic)
            .. " detachedEvent=" .. tostring(detachedEvent and detachedEvent.topic))

    local duplicateDetach, duplicateDetachStatus = handler.detach("disk_a")
    check(2412, duplicateDetach == true and duplicateDetachStatus == "detached"
        and unmountCalls == 1,
        "duplicate detach attempted a second unmount")

    failMount = true
    local failedMountAttached, failedMountStatus, failedMountDevice = handler.attach("disk_b")
    failMount = false
    local failedMountObservation = publicationObservations[#publicationObservations]
    local failedMountCatalogCommitted = HAL.devices.disk_b == failedMountDevice
    local failedMountLeaseCreated = storageMounts.isManaged("disk_b")
    local failedMountVfsCreated = mountState["/mnt/disk_b"] ~= nil
    local failedMountDetach = handler.detach("disk_b")
    check(2419, failedMountAttached == true and failedMountStatus == "attached"
        and failedMountDevice.category == "storage"
        and failedMountCatalogCommitted
        and failedMountObservation and failedMountObservation.topic == "hal.attached"
        and failedMountObservation.devicePresent == true
        and failedMountObservation.mountManaged == false
        and not failedMountLeaseCreated and not failedMountVfsCreated
        and failedMountDetach == true and not storageMounts.isManaged("disk_b")
        and mountState["/mnt/disk_b"] == nil,
        "storage mount failure contract: attached=" .. tostring(failedMountAttached)
            .. " status=" .. tostring(failedMountStatus)
            .. " category=" .. tostring(failedMountDevice and failedMountDevice.category)
            .. " catalog=" .. tostring(failedMountCatalogCommitted)
            .. " observation=" .. tostring(failedMountObservation and failedMountObservation.topic)
            .. " observedDevice=" .. tostring(failedMountObservation and failedMountObservation.devicePresent)
            .. " observedManaged=" .. tostring(failedMountObservation and failedMountObservation.mountManaged)
            .. " leaseCreated=" .. tostring(failedMountLeaseCreated)
            .. " vfsCreated=" .. tostring(failedMountVfsCreated)
            .. " detached=" .. tostring(failedMountDetach)
            .. " managedAfter=" .. tostring(storageMounts.isManaged("disk_b"))
            .. " mountAfter=" .. tostring(mountState["/mnt/disk_b"] ~= nil))

    local mountCountBeforeDisplay = mountCalls
    local displayAttached, _, displayDevice = handler.attach("display_a")
    local modemAttached, _, modemDevice = handler.attach("modem_a")
    check(2413, displayAttached == true and displayDevice.category == "display"
        and modemAttached == true and modemDevice.category == "modem_wireless"
        and mountCalls == mountCountBeforeDisplay,
        "non-storage hotplug incorrectly attempted a storage mount")

    local staleMountOK = storageMounts.mount("disk_a", { recover = false })
    HAL.devices.disk_a = nil
    local unmountBeforeStale = unmountCalls
    local staleDetach = handler.detach("disk_a")
    check(2414, staleMountOK == true and staleDetach == true
        and not storageMounts.isManaged("disk_a")
        and mountState["/mnt/disk_a"] == nil
        and unmountCalls == unmountBeforeStale + 1,
        "detach failed to clean a manager-owned mount without a catalog record")

    local prior = HAL.devices.broken_a
    local eventCountBeforeFailure = #events
    failMethodList = true
    local brokenAttached, brokenStatus = handler.attach("broken_a")
    failMethodList = false
    failPresence = true
    local presenceAttached, presenceStatus = handler.attach("display_a")
    failPresence = false
    check(2415, brokenAttached == false and brokenStatus == "classification-failed"
        and presenceAttached == false and presenceStatus == "presence-check-failed"
        and HAL.devices.broken_a == prior and #events == eventCountBeforeFailure,
        "failed host classification/presence check mutated or published HAL state")

    HAL.claims.display_a = 77
    publishFailureTopic = "hal.released"
    local beforeFailureUnmounts = unmountCalls
    local displayDetached = handler.detach("display_a")
    publishFailureTopic = nil
    local detachedPublishFound = false
    for i = eventCountBeforeDetach + 3, #events do
        if events[i].topic == "hal.detached" and events[i].payload.name == "display_a" then
            detachedPublishFound = true
        end
    end
    check(2416, displayDetached == true and HAL.devices.display_a == nil
        and HAL.claims.display_a == nil and unmountCalls == beforeFailureUnmounts
        and detachedPublishFound,
        "IPC publication failure interrupted non-storage detach transition")

    local badNameOK, badNameStatus = handler.attach("../escape")
    local badDetachOK, badDetachStatus = handler.detach(42)
    check(2417, badNameOK == false and badNameStatus == "invalid-peripheral-name"
        and badDetachOK == false and badDetachStatus == "invalid-peripheral-name",
        "invalid hotplug event payload was accepted")

    local mountTableEmpty = true
    for _ in pairs(mountState) do mountTableEmpty = false end
    check(2418, mountTableEmpty
        and not storageMounts.isManaged("disk_a")
        and not storageMounts.isManaged("display_a"),
        "test left a VFS mount or manager lease behind")

    sys.io.writeLine("HAL hotplug: attach/detach, claims and storage lifecycle verified", "o")
end, function(err)
    return tostring(err)
end)

if not runOK then
    sys.io.writeLine("E:" .. tostring(runError), "e")
    passed = false
end

if not passed then sys.proc.exit(1) end
sys.proc.exit(0)
