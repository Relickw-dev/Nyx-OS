-- /boot/kernel.lua | NyxOS Microkernel (release 0.5.23)
-- NYXOS-FILE id=kernel kind=kernel abi=3 build=nyxos-0.5.23

local host, luaBase, bootPrint = ...

local SOURCE_READ_CHUNK_BYTES = 4096
local MAX_KERNEL_COMPONENT_BYTES = 48 * 1024
local MAX_VFS_BOOT_SOURCE_BYTES = 128 * 1024
local MAX_SHARED_LIBRARY_SOURCE_BYTES = 192 * 1024
local MAX_PROCESS_SOURCE_BYTES = 256 * 1024

local function readHandleSource(handle, path, maxBytes)
    if type(maxBytes) ~= "number" or maxBytes < 0 or maxBytes % 1 ~= 0
        or maxBytes ~= maxBytes or maxBytes == math.huge or maxBytes == -math.huge then
        local closeOK, closeResult = luaBase.pcall(function() return handle.close() end)
        local detail = "invalid source-size limit"
        if not closeOK then detail = detail .. "; cannot close handle: " .. tostring(closeResult) end
        return nil, "Cannot read " .. path .. ": " .. detail
    end

    local chunks = {}
    local totalBytes = 0
    local readOK, readDetail = luaBase.pcall(function()
        if type(handle.read) ~= "function" then
            error("filesystem handle does not support bounded read()", 0)
        end
        while true do
            local remaining = maxBytes - totalBytes
            local readSize = math.min(SOURCE_READ_CHUNK_BYTES, remaining + 1)
            local chunk, detail = handle.read(readSize)
            if chunk == nil then
                if detail ~= nil then error(detail, 0) end
                break
            end
            if type(chunk) ~= "string" then
                error("read() returned " .. type(chunk) .. " instead of text", 0)
            end
            if chunk == "" then break end
            if #chunk > readSize then error("read() exceeded requested size", 0) end
            if #chunk > remaining then
                error("source exceeds configured limit of " .. tostring(maxBytes) .. " bytes", 0)
            end
            totalBytes = totalBytes + #chunk
            chunks[#chunks + 1] = chunk
        end
    end)

    local source = nil
    if readOK then
        local concatOK, concatResult = luaBase.pcall(luaBase.table.concat, chunks)
        if concatOK then
            source = concatResult
        else
            readOK = false
            readDetail = concatResult
        end
    end

    local closeOK, closeResult, closeDetail = luaBase.pcall(function() return handle.close() end)
    local closeFailure = nil
    if not closeOK then
        closeFailure = closeResult
    elseif closeResult == false then
        closeFailure = closeDetail or "close returned false"
    end

    if not readOK then
        local detail = "Cannot read " .. path .. ": " .. tostring(readDetail)
        if closeFailure ~= nil then
            detail = detail .. "; cannot close handle: " .. tostring(closeFailure)
        end
        return nil, detail
    end
    if closeFailure ~= nil then
        return nil, "Cannot close " .. path .. ": " .. tostring(closeFailure)
    end
    return source
end

local KERNEL_VERSION = "NyxOS 0.5.23"
local KERNEL_ABI = 3
local BUILD_ID = "nyxos-0.5.23"
local WATCHDOG_FALLBACK_MIN_MS = 150 
local WATCHDOG_WINDOW = 30 
local WATCHDOG_HOOK_COUNT = 10000 
local WATCHDOG_MAX_DEFERRED_HOOKS = 8
local KLOG_MAX       = 160
local ZOMBIE_MAX     = 64
local PIPE_MAX_BYTES = 65536
local MAX_PENDING_WAKEUPS = 64

local KEYS = {
    space = 32,
    zero = 48, one = 49, two = 50, three = 51, four = 52,
    five = 53, six = 54, seven = 55, eight = 56, nine = 57,
    a = 65, c = 67, d = 68, l = 76, q = 81,
    escape = 256, enter = 257, tab = 258, backspace = 259,
    insert = 260, delete = 261, right = 262, left = 263,
    down = 264, up = 265, pageUp = 266, pageDown = 267,
    home = 268, endKey = 269,
    f1 = 290, f2 = 291, f3 = 292, f4 = 293,
    f5 = 294, f6 = 295, f7 = 296, f8 = 297, f12 = 301,
    numPad1 = 321, numPad2 = 322, numPad3 = 323, numPad4 = 324,
    numPadEnter = 335,
    leftShift = 340, leftCtrl = 341, leftAlt = 342,
    rightShift = 344, rightCtrl = 345, rightAlt = 346,
}
if type(host.keys) == "table" then
    for k, v in pairs(host.keys) do KEYS[k] = v end
end

local SIGNALS = {
    SIGINT  = 2,
    SIGKILL = 9,
    SIGTERM = 15,
    SIGCONT = 18,
    SIGSTOP = 19,
}

local SIGNAL_NAMES = {
    [2]  = "SIGINT",
    [9]  = "SIGKILL",
    [15] = "SIGTERM",
    [18] = "SIGCONT",
    [19] = "SIGSTOP",
}

local PRIORITY = {
    REALTIME = 1,
    NORMAL   = 2,
    IDLE     = 3,
}

local PRIORITY_NAMES = {
    [1] = "RT",
    [2] = "NORM",
    [3] = "IDLE",
}

local COMPOSITE_FILTERS = {
    __ipc_or_timer__  = { __ipc__ = true,  timer = true },
    __wait_or_timer__ = { __wait__ = true, timer = true },
    __lock_or_timer__ = { __lock__ = true, timer = true },
    __pipe_or_timer__ = { __pipe__ = true, timer = true },
}

local PRIORITY_TOPICS = {
    ["proc.signal"] = true,
    ["proc.exit"]   = true,
    ["__rpc_res__"] = true,
}

local RESERVED_IPC_TOPICS = {
    ["proc.exit"]           = true,
    ["proc.signal"]         = true,
    ["hal.attached"]        = true,
    ["hal.detached"]        = true,
    ["hal.claimed"]         = true,
    ["hal.released"]        = true,
    ["registry.registered"] = true,
    ["__rpc_req__"]         = true,
    ["__rpc_res__"]         = true,
}

local function isReservedIpcTopic(topic)
    if type(topic) ~= "string" then return true end
    if RESERVED_IPC_TOPICS[topic] then return true end
    if topic:sub(1, 2) == "__" then return true end
    return false
end

local ASYNC_TURTLE_METHODS = {
    forward = true, back = true, up = true, down = true,
    turnLeft = true, turnRight = true,
    dig = true, digUp = true, digDown = true,
    place = true, placeUp = true, placeDown = true,
    drop = true, dropUp = true, dropDown = true,
    select = true,
    attack = true, attackUp = true, attackDown = true,
    suck = true, suckUp = true, suckDown = true,
    refuel = true, transferTo = true, craft = true,
    equipLeft = true, equipRight = true,
    inspect = true, inspectUp = true, inspectDown = true,
    compare = true, compareUp = true, compareDown = true, compareTo = true,
    detect = true, detectUp = true, detectDown = true,
}

local PROTECTED_SYS_SEGMENTS = {
    ["boot"]        = true,
    ["sys"]         = true,
    ["etc"]         = true,
    ["bin"]         = true,
    ["lib"]         = true,
    ["startup"]     = true,
    ["startup.lua"] = true,
}

local function isProtectedSystemPath(absPath)
    if type(absPath) ~= "string" then return true end
    local firstSeg = absPath:match("^/([^/]+)")
    if not firstSeg then return false end
    local norm = firstSeg:lower():gsub("[%.%s]+$", "")
    return PROTECTED_SYS_SEGMENTS[norm] == true
end

local function isReadOnlyMode(mode)
    return mode == nil or mode == "r" or mode == "rb"
end

local BUILD_CONTRACT = host.buildContract
if type(BUILD_CONTRACT) ~= "table" or type(BUILD_CONTRACT.manifest) ~= "table"
    or type(BUILD_CONTRACT.sha256) ~= "function"
    or type(BUILD_CONTRACT.verified) ~= "table"
    or BUILD_CONTRACT.verified.stage1 ~= true or BUILD_CONTRACT.verified.kernel ~= true then
    error("Kernel did not receive a Stage-0/Stage-1 verified build contract")
end
local BUILD_MANIFEST = BUILD_CONTRACT.manifest
if BUILD_MANIFEST.buildId ~= BUILD_ID or BUILD_MANIFEST.kernelVersion ~= KERNEL_VERSION
    or BUILD_MANIFEST.kernelAbi ~= KERNEL_ABI then
    error("Kernel ABI or build identifier does not match the build manifest")
end

local BUILD_STATUS = {
    verified = {},
    manifestSha256 = BUILD_CONTRACT.manifestSha256,
}
for id, verified in pairs(BUILD_CONTRACT.verified) do
    if verified == true then BUILD_STATUS.verified[id] = true end
end

local function buildRecordFor(path, expectedKind, callerLimit)
    if type(path) ~= "string" or path == "" then
        error("Kernel source path must be a non-empty string", 3)
    end
    local record = BUILD_MANIFEST.filesByPath and BUILD_MANIFEST.filesByPath[path]
    if type(record) ~= "table" then
        error("Undeclared kernel source in build manifest: " .. path, 3)
    end
    if record.kind ~= expectedKind then
        error("Build manifest kind mismatch for " .. path .. ": expected " .. expectedKind, 3)
    end
    if (expectedKind == "factory" or expectedKind == "chunk")
        and record.abi ~= BUILD_MANIFEST.componentAbi then
        error("Build component ABI mismatch for " .. path, 3)
    end
    if type(record.maxBytes) ~= "number" or record.maxBytes < 1
        or record.maxBytes > (callerLimit or 0)
        or type(record.size) ~= "number" or record.size < 1
        or record.size > record.maxBytes then
        error("Invalid source ceiling/size in build manifest for " .. path, 3)
    end
    for i = 1, #(record.requires or {}) do
        local dependencyId = record.requires[i]
        if BUILD_STATUS.verified[dependencyId] ~= true then
            error("Boot component load-order violation: " .. record.id
                .. " requires verified component " .. tostring(dependencyId), 3)
        end
    end
    return record
end

local function verifySourceMarker(source, record)
    local first, second = source:match("^([^\n]*)\n([^\n]*)")
    local expected = string.format("-- NYXOS-FILE id=%s kind=%s abi=%d build=%s",
        record.id, record.kind, record.abi, BUILD_ID)
    if first ~= expected and second ~= expected then
        error("Build ABI marker mismatch for " .. record.path .. " (" .. record.id .. ")", 3)
    end
end

local function verifyBuildSource(source, path, expectedKind, callerLimit)
    if type(source) ~= "string" then
        error("Build source must be a string: " .. tostring(path), 3)
    end
    local record = buildRecordFor(path, expectedKind, callerLimit)
    if #source ~= record.size then
        error("Build size mismatch for " .. path .. ": expected " .. tostring(record.size)
            .. ", got " .. tostring(#source), 3)
    end
    local digestOK, digest = pcall(BUILD_CONTRACT.sha256, source)
    if not digestOK or digest ~= record.sha256 then
        error("Build SHA-256 mismatch for " .. path, 3)
    end
    verifySourceMarker(source, record)
    return record
end

local function loadKernelChunk(path, expectedKind, callerLimit)
    local record = buildRecordFor(path, expectedKind, callerLimit)
    local openOK, handle, openErr = luaBase.pcall(host.fs.open, path, "rb")
    if not openOK then error("Cannot open kernel source " .. path .. ": " .. tostring(handle)) end
    if not handle then error("Missing kernel component: " .. path .. " (" .. tostring(openErr) .. ")") end
    local source, readErr = readHandleSource(handle, path, record.maxBytes)
    if source == nil then error(readErr) end
    record = verifyBuildSource(source, path, expectedKind, callerLimit)
    local env = {}
    for key, value in pairs(luaBase) do env[key] = value end
    env._G = env
    local chunk, compileErr = luaBase.load(source, "@" .. path, "t", env)
    if not chunk then error("Kernel component syntax error in " .. path .. ": " .. tostring(compileErr)) end
    return chunk, record
end

local function loadKernelComponent(path)
    local chunk, record = loadKernelChunk(path, "factory", MAX_KERNEL_COMPONENT_BYTES)
    local ok, factory = pcall(chunk)
    if not ok or type(factory) ~= "function" then
        error("Kernel component factory failed for " .. path .. ": " .. tostring(factory))
    end
    BUILD_STATUS.verified[record.id] = true
    return factory
end

local function loadVfsBootstrapChunk(path)
    local chunk, record = loadKernelChunk(path, "chunk", MAX_VFS_BOOT_SOURCE_BYTES)
    BUILD_STATUS.verified[record.id] = true
    return chunk
end

local function buildIntegritySnapshot()
    local verifiedIds, missingIds = {}, {}
    for i = 1, #BUILD_MANIFEST.files do
        local record = BUILD_MANIFEST.files[i]
        if BUILD_STATUS.verified[record.id] == true then
            verifiedIds[#verifiedIds + 1] = record.id
        else
            missingIds[#missingIds + 1] = record.id
        end
    end
    table.sort(verifiedIds)
    table.sort(missingIds)
    local expected = BUILD_MANIFEST.fileCount
    return {
        buildId = BUILD_MANIFEST.buildId,
        kernelVersion = KERNEL_VERSION,
        stage1Version = BUILD_MANIFEST.stage1Version,
        stage1Abi = BUILD_MANIFEST.stage1Abi,
        kernelAbi = KERNEL_ABI,
        componentAbi = BUILD_MANIFEST.componentAbi,
        manifestSchema = BUILD_MANIFEST.schema,
        manifestSha256 = BUILD_STATUS.manifestSha256,
        expectedFiles = expected,
        verifiedFiles = #verifiedIds,
        complete = #verifiedIds == expected and #missingIds == 0,
        verifiedIds = verifiedIds,
        missingIds = missingIds,
    }
end

local TimeoutPolicyFactory = loadKernelComponent("/boot/timeout_policy.lua")
local TimeoutPolicy = TimeoutPolicyFactory()
if type(TimeoutPolicy) ~= "table" or type(TimeoutPolicy.normalize) ~= "function" then
    error("Timeout policy component returned an invalid interface")
end

local StreamLimitPolicyFactory = loadKernelComponent("/boot/stream_limit_policy.lua")
local StreamLimitPolicy = StreamLimitPolicyFactory()
if type(StreamLimitPolicy) ~= "table" or type(StreamLimitPolicy.normalize) ~= "function" then
    error("Stream limit policy component returned an invalid interface")
end

local protectedProxies = setmetatable({}, { __mode = "k" })
local MonotonicClockFactory = loadKernelComponent("/boot/monotonic_clock.lua")
local MonotonicClock = MonotonicClockFactory(host.os)

local function uptime()
    return MonotonicClock.now()
end

local function shallowCopy(tbl)
    local out = {}
    for k, v in pairs(tbl) do out[k] = v end
    return out
end

local function safeGetMetatable(obj)
    if type(obj) ~= "table" then return nil end
    return luaBase.getmetatable(obj)
end

local function makeProtectedTableLib()
    local safeTbl = shallowCopy(luaBase.table)
    local rawInsert, rawRemove, rawSort = luaBase.table.insert, luaBase.table.remove, luaBase.table.sort
    safeTbl.insert = function(t, ...)
        if protectedProxies[t] then
            error("Attempt to mutate protected kernel object", 2)
        end
        return rawInsert(t, ...)
    end
    safeTbl.remove = function(t, ...)
        if protectedProxies[t] then
            error("Attempt to mutate protected kernel object", 2)
        end
        return rawRemove(t, ...)
    end
    safeTbl.sort = function(t, ...)
        if protectedProxies[t] then
            error("Attempt to mutate protected kernel object", 2)
        end
        return rawSort(t, ...)
    end
    return safeTbl
end

local function readonlyView(tbl)
    local proxy = setmetatable({}, {
        __index = tbl,
        __newindex = function() error("Attempt to mutate read-only kernel table", 2) end,
        __pairs = function() return pairs(tbl) end,
        __metatable = false,
    })
    protectedProxies[proxy] = true
    return proxy
end

local function deepFreeze(val, seen)
    if type(val) ~= "table" then return val end
    seen = seen or {}
    if seen[val] then return seen[val] end

    local copy = {}
    local proxy = setmetatable({}, {
        __index = copy,
        __newindex = function() error("Attempt to mutate read-only shared object", 2) end,
        __pairs = function() return pairs(copy) end,
        __len = function() return #copy end,
        __metatable = false,
    })
    protectedProxies[proxy] = true
    seen[val] = proxy
    for k, v in pairs(val) do
        copy[k] = deepFreeze(v, seen)
    end
    return proxy
end

local currentProc = nil
local klogBuf = {}
local function klog(level, subsys, msg)
    local entry = string.format("[%7.2f] [%-5s] [%-6s] %s", uptime(), level, subsys, tostring(msg))
    klogBuf[#klogBuf + 1] = entry
    if #klogBuf > KLOG_MAX then table.remove(klogBuf, 1) end
end

local resourceManagerFactory = loadKernelComponent("/boot/resource_manager.lua")
local resourceManagerOk, ResourceManager = pcall(resourceManagerFactory, {
    onCleanupError = function(owner, kind, label, err)
        local pid = type(owner) == "table" and owner.pid or "?"
        local name = type(owner) == "table" and owner.name or "unknown"
        klog("ERROR", "RESOURCE", string.format(
            "PID %s (%s): %s cleanup failed%s: %s",
            tostring(pid), tostring(name), tostring(kind),
            label and (" [" .. tostring(label) .. "]") or "", tostring(err)))
    end,
})
if not resourceManagerOk or type(ResourceManager) ~= "table" then
    error("Resource manager initialization failed: " .. tostring(ResourceManager))
end

local RESOURCE_QUOTA_KINDS = {
    timer = "timers",
    file_handle = "file_handles",
    host_event = "pending_host_events",
    pipe_quota = "pipes",
    child_process = "child_processes",
    process_slot = "processes",
}

local function quotaKindsForFailedResources(failedByKind)
    local preserve = { pipe_buffer_bytes = true }
    for resourceKind, count in pairs(failedByKind or {}) do
        if count and count > 0 then
            local quotaKind = RESOURCE_QUOTA_KINDS[resourceKind]
            if quotaKind then preserve[quotaKind] = true end
        end
    end
    return preserve
end

local SchedulerFactory = loadKernelComponent("/boot/scheduler.lua")
local ReadyQueue = SchedulerFactory({ agingInterval = 5, maxQueued = 128 })
local WatchdogPolicyFactory = loadKernelComponent("/boot/watchdog_policy.lua")
local WatchdogPolicy = WatchdogPolicyFactory({
    maxDeferredHooks = WATCHDOG_MAX_DEFERRED_HOOKS,
    fallbackMinElapsedMs = WATCHDOG_FALLBACK_MIN_MS,
    warningWindowSeconds = WATCHDOG_WINDOW,
    warningsBeforeDemotion = 3,
    priorityNormal = PRIORITY.NORMAL,
    priorityIdle = PRIORITY.IDLE,
})
local QuotaManagerFactory = loadKernelComponent("/boot/quota_manager.lua")
local QuotaManager = QuotaManagerFactory()

local ServicePolicyFactory = loadKernelComponent("/boot/service_policy.lua")
local ServicePolicy = ServicePolicyFactory()
if type(ServicePolicy) ~= "table" or type(ServicePolicy.restartSettings) ~= "function"
    or type(ServicePolicy.restartDelay) ~= "function" then
    error("Service policy component returned an invalid interface")
end

local ManifestManagerFactory = loadKernelComponent("/boot/manifest_manager.lua")
local globalQuotaSnapshot = QuotaManager.snapshotGlobal()
if type(globalQuotaSnapshot) ~= "table" or type(globalQuotaSnapshot.limits) ~= "table" then
    error("Cannot obtain global quota limits for the service manifest manager")
end
local ManifestManager = ManifestManagerFactory({
    quotaLimits = globalQuotaSnapshot.limits,
    maxServices = 64,
    maxDepth = 8,
    maxEntries = 4096,
    maxStringBytes = 65536,
    maxSourceBytes = 65536,
})
if type(ManifestManager) ~= "table" or type(ManifestManager.parseJSON) ~= "function"
    or type(ManifestManager.validate) ~= "function"
    or type(ManifestManager.validateOrFallback) ~= "function"
    or type(ManifestManager.selfTest) ~= "function" then
    error("Manifest manager component returned an invalid interface")
end
local manifestManagerSelfTestOK, manifestManagerSelfTestErr = ManifestManager.selfTest()
if manifestManagerSelfTestOK ~= true then
    error("Manifest manager parser self-test failed: " .. tostring(manifestManagerSelfTestErr))
end
local TimerResourceFactory = loadKernelComponent("/boot/timer_resource.lua")
local TimerResource = TimerResourceFactory({
    quotaManager = QuotaManager,
    cancelTimer = host.os.cancelTimer,
})
local RegistryManagerFactory = loadKernelComponent("/boot/registry_manager.lua")
local RegistryManager = RegistryManagerFactory({
    maxNameLength = 64,
    maxDepth = 8,
    maxEntries = 512,
    maxStringBytes = 16384,
    quotaManager = QuotaManager,
    onProxy = function(proxy) protectedProxies[proxy] = true end,
})
local coreRegistryReserved, coreRegistryReserveErr = RegistryManager.reserveProvider(
    "supervisor", "__nyx_kernel__")
if not coreRegistryReserved then
    error("Cannot reserve core supervisor registry name: " .. tostring(coreRegistryReserveErr))
end
local IpcUtilsFactory = loadKernelComponent("/boot/ipc_utils.lua")
local IpcUtils = IpcUtilsFactory({ maxDepth = 8, maxEntries = 512, maxStringBytes = 16384 })
local ProcessArgsFactory = loadKernelComponent("/boot/process_args.lua")
local ProcessArgs = ProcessArgsFactory({
    maxArgs = 128,
    copyPayload = function(value)
        local copied, copyErr = IpcUtils.copyPayload(value)
        return copied, copyErr
    end,
})
local CapabilityPolicyFactory = loadKernelComponent("/boot/capability_policy.lua")
local CapabilityPolicy = CapabilityPolicyFactory()
local EventPolicyFactory = loadKernelComponent("/boot/event_policy.lua")
local EventPolicy = EventPolicyFactory({ hasCapability = CapabilityPolicy.has })
local SpawnPolicyFactory = loadKernelComponent("/boot/spawn_policy.lua")
local SpawnPolicy = SpawnPolicyFactory({
    copyArgs = ProcessArgs.copy,
    validateServiceName = RegistryManager.validateName,
    priorities = PRIORITY,
    capabilities = {
        root = true, fs_sys = true, display = true, event_input = true, signal = true,
        hw_diag = true, hw = true, mount = true, fs_unmount = true, net = true, power = true,
        proc_inspect = true, log_read = true, monitor_read = true,
    },
    restrictedGrants = {
        event_input = {
            serviceName = "tty",
            target = "/sys/modules/tty/init.lua",
        },
    },
})
local HalDiagnosticsFactory = loadKernelComponent("/boot/hal_diagnostics.lua")

local watchdogSetHook = type(host.debugSetHook) == "function" and host.debugSetHook or nil
local watchdogGetInfo = type(host.debugGetInfo) == "function" and host.debugGetInfo or nil
local watchdogHookSupported = false
local watchdogHookError = nil
local watchdogHookErrorLogged = false
local TIME_SLICE_TOKEN = {}

local WATCHDOG_ACTIVE_FRAME_LEVEL = 4
-- These are trusted kernel-owned frames whose manager operations are bounded or
-- contain explicit yield points. Never add userland services, VFS, or syscall_fs
-- here: those paths must remain preemptible and protect invariants at syscall boundaries.
local WATCHDOG_STACK_SCAN_DEPTH = 12
local WATCHDOG_CRITICAL_SOURCES = {
    ["@/boot/kernel.lua"] = true,
    ["@/boot/storage_mount_manager.lua"] = true,
    ["@/boot/kernel/hal_runtime.lua"] = true,
    ["@/boot/kernel/host_event_manager.lua"] = true,
    ["@/boot/kernel/timer_manager.lua"] = true,
    ["@/boot/kernel/lock_manager.lua"] = true,
    ["@/boot/kernel/ipc_manager.lua"] = true,
    ["@/boot/kernel/pipe_manager.lua"] = true,
    ["@/boot/kernel/process_runtime.lua"] = true,
    ["@/boot/kernel/syscall_api.lua"] = true,
    ["@/boot/kernel/syscall_hal.lua"] = true,
    ["@/boot/kernel/syscall_ipc.lua"] = true,
    ["@/boot/kernel/syscall_lib.lua"] = true,
    ["@/boot/kernel/syscall_lock.lua"] = true,
    ["@/boot/kernel/syscall_monitor.lua"] = true,
    ["@/boot/kernel/syscall_registry.lua"] = true,
    ["@/boot/kernel/syscall_system.lua"] = true,
    ["@/boot/kernel/syscall_io.lua"] = true,
    ["@/boot/kernel/syscall_proc.lua"] = true,
    ["@/boot/kernel/vfs_boot.lua"] = true,
}

local function probeInstructionHook()
    if not watchdogSetHook or not watchdogGetInfo then
        return false, "debug hook primitives unavailable"
    end

    local marker = {}
    local probeWorkFn = function()
        local n = 0
        while n < 10000 do n = n + 1 end
    end
    local probeFn = function()
        local protectedOK, protectedErr = pcall(probeWorkFn)
        if not protectedOK then error(tostring(protectedErr), 0) end
        return "completed-without-hook"
    end
    local probe = coroutine.create(probeFn)

    local function inspectActiveFrame()
        local infoOk, info = pcall(watchdogGetInfo, WATCHDOG_ACTIVE_FRAME_LEVEL, "fS")
        if not infoOk or type(info) ~= "table"
            or (info.func ~= probeFn and info.func ~= probeWorkFn) then
            error("debug.getinfo cannot identify the interrupted Lua frame", 0)
        end
        return info
    end

    local hook = function()
        local info = inspectActiveFrame()
        if info.func == probeWorkFn then
            coroutine.yield(marker)
        end
    end

    local setOk, setErr = pcall(watchdogSetHook, probe, hook, "", 1)
    if not setOk then return false, tostring(setErr) end

    local resumeOk, result = coroutine.resume(probe)
    pcall(watchdogSetHook, probe, nil)
    if not resumeOk then return false, tostring(result) end
    if result ~= marker then
        return false, "debug hook did not yield the probe coroutine"
    end

    local resumeAgainOK, finalResult = coroutine.resume(probe)
    if not resumeAgainOK then return false, tostring(finalResult) end
    if finalResult ~= "completed-without-hook" then
        return false, "probe did not resume cleanly after protected yield"
    end
    return true
end

watchdogHookSupported, watchdogHookError = probeInstructionHook()

local function isKernelCriticalFrame()
    if not watchdogGetInfo then return true end

    local entryWrapper = currentProc and currentProc.entryWrapper or nil
    for level = WATCHDOG_ACTIVE_FRAME_LEVEL,
        WATCHDOG_ACTIVE_FRAME_LEVEL + WATCHDOG_STACK_SCAN_DEPTH - 1 do
        local ok, info = pcall(watchdogGetInfo, level, "fS")
        if not ok then return true end
        if type(info) ~= "table" then break end

        if entryWrapper and info.func == entryWrapper then
            break
        end

        if WatchdogPolicy.isExternalCallbackFrame(currentProc, info.func, info.source) then
            return false
        end

        if WATCHDOG_CRITICAL_SOURCES[info.source or ""] then
            return true
        end
    end
    return false
end

local function instructionBudgetHook()
    local proc = currentProc
    if not proc then return end

    if proc.preemptionDisabled then
        WatchdogPolicy.deferHook(proc, "preemption-disabled")
        return
    end
    if isKernelCriticalFrame() then
        WatchdogPolicy.deferHook(proc, "kernel-critical-frame")
        return
    end

    WatchdogPolicy.recordPreemption(proc)
    coroutine.yield(TIME_SLICE_TOKEN)
end

local function installInstructionBudget(co)
    if not watchdogHookSupported then return false end
    local ok, err = pcall(watchdogSetHook, co, instructionBudgetHook, "", WATCHDOG_HOOK_COUNT)
    if ok then return true end
    if not watchdogHookErrorLogged then
        watchdogHookErrorLogged = true
        klog("WARN", "WATCH", "Instruction hook unavailable; cooperative scheduling only: " .. tostring(err))
    end
    return false
end

if not watchdogHookSupported then
    watchdogSetHook = nil
    klog("WARN", "WATCH", "Instruction-hook preemption unavailable; cooperative scheduling only: "
        .. tostring(watchdogHookError or "unsupported runtime behavior"))
else
    klog("INFO", "WATCH", "Instruction-budget preemption enabled (" .. WATCHDOG_HOOK_COUNT .. " instructions/slice)")
end

klog("INFO", "KERN", "Booting " .. KERNEL_VERSION)

local vfs = nil
local running = true
local powerAction = "shutdown"

local SCHED_METRICS = {
    totalResumes = 0,
    totalCpuMs = 0,
    totalEvents = 0,
    totalReadyWaitMs = 0,
    maxReadyWaitMs = 0,
    totalWakeupsDropped = 0,
}

local ProcessCatalogFactory = loadKernelComponent("/boot/kernel/process_catalog.lua")
local ProcessCatalog = ProcessCatalogFactory({ exitHistoryCapacity = ZOMBIE_MAX })

local PIPES = {
    nextId = 1,
    valid = setmetatable({}, { __mode = "k" }),
    writerMap = setmetatable({}, { __mode = "k" }),
    readerMap = setmetatable({}, { __mode = "k" }),
}

local LIBS = {
    cache = {},
    loading = {},
}

local claimHostEvent
local reserveHostEvent
local bindHostEvent
local releaseHostEvent
local trackVfsHandle, wrapOwnedWebsocket, closeUnclaimedEventHandles, routeOwnedHostEvent

local HalRuntimeFactory = loadKernelComponent("/boot/kernel/hal_runtime.lua")
local HalRuntime = HalRuntimeFactory({
    host = host,
    ASYNC_TURTLE_METHODS = ASYNC_TURTLE_METHODS,
    readonlyView = readonlyView,
    reserveHostEvent = function(...) return reserveHostEvent(...) end,
    bindHostEvent = function(...) return bindHostEvent(...) end,
    releaseHostEvent = function(...) return releaseHostEvent(...) end,
})
local buildReadonlyTurtle = HalRuntime.buildReadonlyTurtle

local HAL = {
    devices = {},
    claims = {},
    profile = {
        id = host.os.getComputerID(),
        label = host.os.getComputerLabel(),
        isColor = host.term.isColor(),
        isTurtle = host.turtle ~= nil,
        isPocket = host.pocket ~= nil,
        isEmulator = host.periphemu ~= nil,
        host = host.hostInfo,
    },
}

HalRuntime.scanAll(HAL)
local HALDiagnostics = HalDiagnosticsFactory({
    getDevice = function(name) return HAL.devices[name] end,
    getOwner = function(name) return HAL.claims[name] end,
    isPresent = function(name)
        return host.peripheral ~= nil and host.peripheral.isPresent(name) == true
    end,
    call = function(name, method)
        return host.peripheral.call(name, method)
    end,
    uptime = uptime,
})
klog("INFO", "HAL", string.format("ID=%d color=%s turtle=%s",
    HAL.profile.id, tostring(HAL.profile.isColor), tostring(HAL.profile.isTurtle)))

local function enqueueReady(proc)
    if not proc or proc.state == "dead" or proc.state == "stopped" then
        return false, "Process is not schedulable"
    end
    if proc.readyQueued then return true end
    local now = uptime()
    local ok, err = ReadyQueue.enqueue(proc.pid, proc.priority, proc, now)
    if not ok then
        SCHED_METRICS.totalWakeupsDropped = SCHED_METRICS.totalWakeupsDropped + 1
        klog("ERROR", "SCHED", string.format("Ready queue rejected PID %d: %s",
            proc.pid, tostring(err)))
        return false, err
    end
    proc.readyQueued = true
    proc.readySince = now
    return true
end

local function queueWakeup(proc, wakeup)
    if not proc or proc.state == "dead" or proc.state == "stopped" then return false end
    if #proc.pendingWakeups >= MAX_PENDING_WAKEUPS then
        SCHED_METRICS.totalWakeupsDropped = SCHED_METRICS.totalWakeupsDropped + 1
        klog("WARN", "SCHED", string.format(
            "Wakeup queue limit reached for PID %d (%s)", proc.pid, proc.name))
        return false, "Process wakeup queue full"
    end
    proc.pendingWakeups[#proc.pendingWakeups + 1] = wakeup
    local ok, err = enqueueReady(proc)
    if not ok then
        proc.pendingWakeups[#proc.pendingWakeups] = nil
        return false, err
    end
    return true
end

local function enqueueInternal(kind, pid)
    local proc = ProcessCatalog.getActive(pid)
    if not proc or proc.state == "dead" or proc.state == "stopped" then return false end
    if kind == "__spawn__" then
        if proc.state ~= "ready" then return false end
    elseif proc.state ~= "waiting" then
        return false
    end
    if proc.queuedInternal[kind] then return true end
    proc.queuedInternal[kind] = true
    local ok, err = queueWakeup(proc, { internal = true, kind = kind })
    if not ok then proc.queuedInternal[kind] = nil end
    return ok, err
end

local HOST_EVENT_OWNERS = {
    http_check = {},
    http_request = {},
    websocket = {},
    turtle_response = {},
}

local TimerManagerFactory = loadKernelComponent("/boot/kernel/timer_manager.lua")
local TimerManager = TimerManagerFactory({
    hostOS = host.os,
    QuotaManager = QuotaManager,
    ResourceManager = ResourceManager,
    TimerResource = TimerResource,
    TimeoutPolicy = TimeoutPolicy,
    klog = klog,
})
local startTrackedTimer = TimerManager.start
local releaseTrackedTimer = TimerManager.release

local LockManagerFactory = loadKernelComponent("/boot/kernel/lock_manager.lua")
local LockManager = LockManagerFactory({
    ProcessCatalog = ProcessCatalog,
    QuotaManager = QuotaManager,
    TimerManager = TimerManager,
    TimeoutPolicy = TimeoutPolicy,
    enqueueInternal = enqueueInternal,
    klog = klog,
})
local IPCManagerFactory = loadKernelComponent("/boot/kernel/ipc_manager.lua")
local IPCManager = IPCManagerFactory({
    ProcessCatalog = ProcessCatalog,
    QuotaManager = QuotaManager,
    IpcUtils = IpcUtils,
    PRIORITY_TOPICS = PRIORITY_TOPICS,
    uptime = uptime,
    enqueueInternal = enqueueInternal,
    TimerManager = TimerManager,
    klog = klog,
})
local ipcDeliver = IPCManager.deliver
local ipcPublish = IPCManager.publish

local function clearPipeReadWakeups(proc, timerId)
    if not proc then return end
    local pending = proc.pendingWakeups or {}
    local write = 1
    for read = 1, #pending do
        local wakeup = pending[read]
        local event = wakeup and not wakeup.internal and wakeup.event or nil
        local isTimer = event and event[1] == "timer" and event[2] == timerId
        local isPipe = wakeup and wakeup.internal and wakeup.kind == "__pipe__"
        if not isTimer and not isPipe then
            pending[write] = wakeup
            write = write + 1
        end
    end
    for index = write, #pending do pending[index] = nil end
    proc.pendingWakeups = pending
    if proc.queuedInternal then proc.queuedInternal["__pipe__"] = nil end
    TimerManager.markWakeQueued(proc, timerId, false)
end

local function processMatchesExternalFilter(proc, eventName)
    if proc.filter == nil and proc.filterSet == nil then return true end
    if type(proc.filter) == "string" then
        if proc.filter == eventName then return true end
        local composite = COMPOSITE_FILTERS[proc.filter]
        if composite and composite[eventName] then return true end
        return false
    end
    if proc.filterSet then return proc.filterSet[eventName] == true end
    return false
end

local function queueExpiredProcessTimers(proc)
    if not proc then return end
    local canQueueTimer = proc.state == "waiting"
        and processMatchesExternalFilter(proc, "timer")

    local timers = TimerManager.list(proc)
    for i = 1, #timers do
        local timer = timers[i]
        local timerId = timer.id
        if timer.fired then
            LockManager.onTimerObserved(proc, timerId)
        end
        local lockWakePending = LockManager.hasCommittedWake(proc, timerId)
        if timer.fired and timer.rpcManaged ~= true
            and not lockWakePending and canQueueTimer and not timer.wakeQueued then
            TimerManager.markWakeQueued(proc, timerId, true)
            local event = { n = 2, "timer", timerId }
            local ok, err = queueWakeup(proc, { internal = false, event = event })
            if not ok then
                TimerManager.markWakeQueued(proc, timerId, false)
                klog("WARN", "RESOURCE", "Could not queue expired timer "
                    .. tostring(timerId) .. ": " .. tostring(err))
            end
        end
    end
end

local HostEventManagerFactory = loadKernelComponent("/boot/kernel/host_event_manager.lua")
local HostEventManager = HostEventManagerFactory({
    HOST_EVENT_OWNERS = HOST_EVENT_OWNERS,
    QuotaManager = QuotaManager,
    ResourceManager = ResourceManager,
    klog = klog,
    ProcessCatalog = ProcessCatalog,
    processMatchesExternalFilter = processMatchesExternalFilter,
    queueWakeup = queueWakeup,
})
trackVfsHandle = HostEventManager.trackVfsHandle
reserveHostEvent = HostEventManager.reserveHostEvent
bindHostEvent = HostEventManager.bindHostEvent
claimHostEvent = HostEventManager.claimHostEvent
releaseHostEvent = HostEventManager.releaseHostEvent
wrapOwnedWebsocket = HostEventManager.wrapOwnedWebsocket
closeUnclaimedEventHandles = HostEventManager.closeUnclaimedEventHandles
routeOwnedHostEvent = HostEventManager.routeOwnedHostEvent

local PipeRuntimeFactory = loadKernelComponent("/boot/kernel/pipe_manager.lua")
local PipeRuntime = PipeRuntimeFactory({
    ProcessCatalog = ProcessCatalog,
    PIPES = PIPES,
    PIPE_MAX_BYTES = PIPE_MAX_BYTES,
    QuotaManager = QuotaManager,
    ResourceManager = ResourceManager,
    TimerManager = TimerManager,
    enqueueInternal = enqueueInternal,
    getCurrentProc = function() return currentProc end,
    klog = klog,
    startTrackedTimer = startTrackedTimer,
    TimeoutPolicy = TimeoutPolicy,
    clearPipeReadWakeups = clearPipeReadWakeups,
    releaseTrackedTimer = releaseTrackedTimer,
    StreamLimitPolicy = StreamLimitPolicy,
})
local pipeAvailable = PipeRuntime.pipeAvailable
local releasePipeBytes = PipeRuntime.releasePipeBytes
local compactPipe = PipeRuntime.compactPipe
local wakePipeWaiters = PipeRuntime.wakePipeWaiters
local wakePipeWriteWaiters = PipeRuntime.wakePipeWriteWaiters
local maybeFinalizePipe = PipeRuntime.maybeFinalizePipe
local closePipeWriteRef = PipeRuntime.closePipeWriteRef
local closePipeReadRef = PipeRuntime.closePipeReadRef
local hasPipeReference = PipeRuntime.hasPipeReference
local createPipe = PipeRuntime.createPipe

local ProcessRuntimeFactory = loadKernelComponent("/boot/kernel/process_runtime.lua")
local ProcessRuntime = ProcessRuntimeFactory({
    ReadyQueue = ReadyQueue,
    SchedulerMetrics = SCHED_METRICS,
    ProcessCatalog = ProcessCatalog,
    uptime = uptime,
    shallowCopy = shallowCopy,
    IPCManager = IPCManager,
    RegistryManager = RegistryManager,
    TimerManager = TimerManager,
    ResourceManager = ResourceManager,
    QuotaManager = QuotaManager,
    klog = klog,
    LockManager = LockManager,
    PIPES = PIPES,
    HAL = HAL,
    ipcPublish = ipcPublish,
    ipcDeliver = ipcDeliver,
    closePipeWriteRef = closePipeWriteRef,
    closePipeReadRef = closePipeReadRef,
    quotaKindsForFailedResources = quotaKindsForFailedResources,
    enqueueInternal = enqueueInternal,
    SIGNALS = SIGNALS,
    SIGNAL_NAMES = SIGNAL_NAMES,
    getCurrentProc = function() return currentProc end,
    setCurrentProc = function(proc) currentProc = proc end,
    pipeAvailable = pipeAvailable,
    PIPE_MAX_BYTES = PIPE_MAX_BYTES,
    queueExpiredProcessTimers = queueExpiredProcessTimers,
    WatchdogPolicy = WatchdogPolicy,
    TIME_SLICE_TOKEN = TIME_SLICE_TOKEN,
})
local deliverSignal = ProcessRuntime.deliverSignal
local resumeProcess = ProcessRuntime.resumeProcess

local function loadSharedLib(name)
    if type(name) ~= "string" or name:find("%.%.") then
        return nil, "Invalid library name"
    end
    if LIBS.cache[name] ~= nil then return LIBS.cache[name] end
    if LIBS.loading[name] then return nil, "Circular library dependency: " .. name end

    local p1 = "/lib/" .. name .. ".lua"
    local p2 = "/lib/" .. name .. "/init.lua"
    local target = vfs.exists(p1) and p1 or (vfs.exists(p2) and p2 or nil)
    if not target then return nil, "Library not found: " .. name end

    local h, err = vfs.open(target, "rb")
    if not h then return nil, "Cannot open " .. target .. ": " .. tostring(err) end
    local src, readErr = readHandleSource(h, target, MAX_SHARED_LIBRARY_SOURCE_BYTES)
    if not src then return nil, readErr end

    local libEnv = {
        _VERSION = luaBase._VERSION,
        assert = luaBase.assert, error = luaBase.error, ipairs = luaBase.ipairs,
        next = luaBase.next, pairs = luaBase.pairs, pcall = luaBase.pcall,
        xpcall = luaBase.xpcall, rawequal = luaBase.rawequal,
        rawget = luaBase.rawget, rawlen = luaBase.rawlen,
        rawset = function(tbl, k, v)
            if protectedProxies[tbl] then error("Attempt to mutate protected object", 2) end
            return luaBase.rawset(tbl, k, v)
        end,
        select = luaBase.select, getmetatable = safeGetMetatable,
        setmetatable = luaBase.setmetatable, tonumber = luaBase.tonumber,
        tostring = luaBase.tostring, type = luaBase.type,
        string = shallowCopy(luaBase.string),
        table = makeProtectedTableLib(),
        math = shallowCopy(luaBase.math),
        bit32 = luaBase.bit32 and shallowCopy(luaBase.bit32) or nil,
        utf8 = luaBase.utf8 and shallowCopy(luaBase.utf8) or nil,
        require = function(dep)
            local mod, derr = loadSharedLib(dep)
            if not mod then error(derr, 2) end
            return mod
        end,
    }
    libEnv._G = libEnv

    local fn, cerr = luaBase.load(src, "@" .. target, "t", libEnv)
    if not fn then return nil, "Library compile error (" .. name .. "): " .. tostring(cerr) end

    LIBS.loading[name] = true
    local ok, mod = pcall(fn)
    LIBS.loading[name] = nil

    if not ok then return nil, "Library runtime error (" .. name .. "): " .. tostring(mod) end
    local frozen = deepFreeze(mod == nil and true or mod)
    LIBS.cache[name] = frozen
    klog("INFO", "LIB", "Loaded shared library: " .. name)
    return frozen
end

local spawnProcess
local collectIpcDiagnostics
local collectSystemMetrics
local collectResourceAudit

local buildSyscallAPI
do
    local SyscallProcFactory = loadKernelComponent("/boot/kernel/syscall_proc.lua")
    local buildProcSyscall = SyscallProcFactory({
        CapabilityPolicy = CapabilityPolicy,
        PRIORITY = PRIORITY,
        PRIORITY_NAMES = PRIORITY_NAMES,
        ProcessCatalog = ProcessCatalog,
        QuotaManager = QuotaManager,
        ReadyQueue = ReadyQueue,
        ResourceManager = ResourceManager,
        SIGNALS = SIGNALS,
        deliverSignal = deliverSignal,
        getCurrentProc = function() return currentProc end,
        getVFS = function() return vfs end,
        klog = klog,
        releaseTrackedTimer = releaseTrackedTimer,
        shallowCopy = shallowCopy,
        spawnProcess = function(...) return spawnProcess(...) end,
        startTrackedTimer = startTrackedTimer,
        TimeoutPolicy = TimeoutPolicy,
        TimerManager = TimerManager,
        uptime = uptime,
    })

    local SyscallIoFactory = loadKernelComponent("/boot/kernel/syscall_io.lua")
    local buildIoSyscall = SyscallIoFactory({
        PIPES = PIPES,
        TIME_SLICE_TOKEN = TIME_SLICE_TOKEN,
        StreamLimitPolicy = StreamLimitPolicy,
        WATCHDOG_CRITICAL_SOURCES = WATCHDOG_CRITICAL_SOURCES,
        WatchdogPolicy = WatchdogPolicy,
        closePipeReadRef = closePipeReadRef,
        closePipeWriteRef = closePipeWriteRef,
        createPipe = createPipe,
        getCurrentProc = function() return currentProc end,
        klog = klog,
        watchdogGetInfo = watchdogGetInfo,
    })

    local SyscallIpcFactory = loadKernelComponent("/boot/kernel/syscall_ipc.lua")
    local buildIpcSyscall = SyscallIpcFactory({
        IPCManager = IPCManager,
        RegistryManager = RegistryManager,
        IpcUtils = IpcUtils,
        QuotaManager = QuotaManager,
        ProcessCatalog = ProcessCatalog,
        isReservedIpcTopic = isReservedIpcTopic,
        klog = klog,
        TimerManager = TimerManager,
        TimeoutPolicy = TimeoutPolicy,
        collectIpcDiagnostics = function(...) return collectIpcDiagnostics(...) end,
    })

    local SyscallLockFactory = loadKernelComponent("/boot/kernel/syscall_lock.lua")
    local buildLockSyscall = SyscallLockFactory({
        LockManager = LockManager,
    })

    local SyscallLibFactory = loadKernelComponent("/boot/kernel/syscall_lib.lua")
    local buildLibSyscall = SyscallLibFactory({
        LIBS = LIBS,
        loadSharedLib = loadSharedLib,
    })

    local SyscallRegistryFactory = loadKernelComponent("/boot/kernel/syscall_registry.lua")
    local buildRegistrySyscall = SyscallRegistryFactory({
        RegistryManager = RegistryManager,
        ipcPublish = ipcPublish,
    })

    local SyscallFsFactory = loadKernelComponent("/boot/kernel/syscall_fs.lua")
    local buildFsSyscall = SyscallFsFactory({
        getVFS = function() return vfs end,
        isProtectedSystemPath = isProtectedSystemPath,
        isReadOnlyMode = isReadOnlyMode,
        klog = klog,
        loadSharedLib = loadSharedLib,
        trackVfsHandle = trackVfsHandle,
        yieldProcess = function() coroutine.yield(TIME_SLICE_TOKEN) end,
        isProcessAlive = function(pid)
            local active = ProcessCatalog.getActive(pid)
            return active ~= nil and active.state ~= "dead"
        end,
    })

    local SyscallHalFactory = loadKernelComponent("/boot/kernel/syscall_hal.lua")
    local buildHalSyscall = SyscallHalFactory({
        HAL = HAL,
        HALDiagnostics = HALDiagnostics,
        buildReadonlyTurtle = buildReadonlyTurtle,
        buildDisplayFacade = function() return HalRuntime.buildDisplayFacade(host.term) end,
        buildRedstoneFacade = function() return HalRuntime.buildRedstoneFacade(host.redstone) end,
        claimHostEvent = claimHostEvent,
        host = host,
        ipcPublish = ipcPublish,
        klog = klog,
        releaseHostEvent = releaseHostEvent,
        readonlyView = readonlyView,
        shallowCopy = shallowCopy,
    })

    local SyscallMonitorFactory = loadKernelComponent("/boot/kernel/syscall_monitor.lua")
    local buildMonitorSyscall = SyscallMonitorFactory({
        collectIpcDiagnostics = function(...) return collectIpcDiagnostics(...) end,
        collectResourceAudit = function(...) return collectResourceAudit(...) end,
        collectSystemMetrics = function(...) return collectSystemMetrics(...) end,
    })

    local SyscallSystemFactory = loadKernelComponent("/boot/kernel/syscall_system.lua")
    local buildSystemSyscall = SyscallSystemFactory({
        MonotonicClock = MonotonicClock,
        host = host,
        klog = klog,
        klogBuf = klogBuf,
        setPowerState = function(action)
            powerAction = action
            running = false
        end,
        shallowCopy = shallowCopy,
        uptime = uptime,
    })

    local SyscallApiFactory = loadKernelComponent("/boot/kernel/syscall_api.lua")
    buildSyscallAPI = SyscallApiFactory({
        CapabilityPolicy = CapabilityPolicy,
        KERNEL_VERSION = KERNEL_VERSION,
        KEYS = KEYS,
        PRIORITY = PRIORITY,
        SIGNALS = SIGNALS,
        readonlyView = readonlyView,
        buildIoSyscall = buildIoSyscall,
        buildProcSyscall = buildProcSyscall,
        buildIpcSyscall = buildIpcSyscall,
        buildLockSyscall = buildLockSyscall,
        buildLibSyscall = buildLibSyscall,
        buildRegistrySyscall = buildRegistrySyscall,
        buildFsSyscall = buildFsSyscall,
        buildHalSyscall = buildHalSyscall,
        buildMonitorSyscall = buildMonitorSyscall,
        buildSystemSyscall = buildSystemSyscall,
        initServices = { servicePolicy = ServicePolicy, manifestManager = ManifestManager },
    })

end

local function createSandboxEnv(sys)
    local safeCoroutine = shallowCopy(luaBase.coroutine)
    if type(luaBase.coroutine.create) == "function" then
        safeCoroutine.create = function(fn)
            local co = luaBase.coroutine.create(fn)
            installInstructionBudget(co)
            return co
        end
    end
    if type(luaBase.coroutine.resume) == "function" then
        safeCoroutine.resume = function(co, ...)
            local args = luaBase.table.pack(...)
            while true do
                local results = luaBase.table.pack(luaBase.coroutine.resume(co,
                    luaBase.table.unpack(args, 1, args.n)))
                if not results[1] or results[2] ~= TIME_SLICE_TOKEN then
                    return luaBase.table.unpack(results, 1, results.n)
                end
                luaBase.coroutine.yield(TIME_SLICE_TOKEN)
                args = { n = 0 }
            end
        end
    end
    if type(luaBase.coroutine.wrap) == "function" then
        safeCoroutine.wrap = function(fn)
            local co = safeCoroutine.create(fn)
            return function(...)
                local results = luaBase.table.pack(safeCoroutine.resume(co, ...))
                if not results[1] then error(results[2], 2) end
                return luaBase.table.unpack(results, 2, results.n)
            end
        end
    end

    local env = {
        _VERSION = luaBase._VERSION,
        _HOST = host.hostInfo,
        assert = luaBase.assert, error = luaBase.error, ipairs = luaBase.ipairs,
        next = luaBase.next, pairs = luaBase.pairs, pcall = luaBase.pcall,
        xpcall = luaBase.xpcall, rawequal = luaBase.rawequal,
        rawget = luaBase.rawget, rawlen = luaBase.rawlen,
        rawset = function(tbl, k, v)
            if protectedProxies[tbl] then
                error("Attempt to mutate protected kernel object via rawset", 2)
            end
            return luaBase.rawset(tbl, k, v)
        end,
        select = luaBase.select, getmetatable = safeGetMetatable,
        setmetatable = luaBase.setmetatable, tonumber = luaBase.tonumber,
        tostring = luaBase.tostring, type = luaBase.type,
        coroutine = safeCoroutine,
        string = shallowCopy(luaBase.string),
        table = makeProtectedTableLib(),
        math = shallowCopy(luaBase.math),
        bit32 = luaBase.bit32 and shallowCopy(luaBase.bit32) or nil,
        utf8 = luaBase.utf8 and shallowCopy(luaBase.utf8) or nil,
        sys = sys,
    }
    env._G = env
    env.load = function(chunk, chunkname, _, customEnv)
        if type(chunkname) == "string" and WATCHDOG_CRITICAL_SOURCES[chunkname] then
            chunkname = "=(NyxOS user load) " .. chunkname
        end
        return luaBase.load(chunk, chunkname, "t", customEnv or env)
    end
    return env
end

spawnProcess = function(name, target, opts, spawnContext)
    local normalizedOpts, optionsErr = SpawnPolicy.normalize(name, target, opts, spawnContext)
    if not normalizedOpts then return nil, optionsErr end
    opts = normalizedOpts
    local pid = ProcessCatalog.peekNextPid()
    local procName = name or ("proc_" .. pid)
    local cwdOk, resolvedCwd = pcall(vfs.resolve, opts.cwd, "/")
    if not cwdOk or type(resolvedCwd) ~= "string" or resolvedCwd == "" then
        return nil, "Cannot resolve process cwd: " .. tostring(resolvedCwd)
    end
    local targetOk, resolvedTarget = pcall(vfs.resolve, target, resolvedCwd)
    if not targetOk or type(resolvedTarget) ~= "string" or resolvedTarget == "" then
        return nil, "Cannot resolve spawn target: " .. tostring(resolvedTarget)
    end
    opts.cwd = resolvedCwd

    local isBootstrapSpawn = spawnContext and spawnContext.bootstrap == true
    if isBootstrapSpawn then
        if procName ~= "init" or resolvedTarget ~= "/sys/init.lua" then
            return nil, "Bootstrap spawn is restricted to PID 1 at /sys/init.lua"
        end
    elseif procName == "init" or resolvedTarget == "/sys/init.lua" then
        return nil, "PID 1 can only be spawned through the verified bootstrap path"
    end

    local quotaState, quotaStateErr = QuotaManager.createProcess(
        { pid = pid, name = procName }, opts.limits)
    if not quotaState then
        return nil, "Invalid process quotas: " .. tostring(quotaStateErr)
    end

    local processQuotaLease, processQuotaErr = QuotaManager.acquireGlobal("processes", 1)
    if not processQuotaLease then
        QuotaManager.releaseAllLocal(quotaState)
        return nil, processQuotaErr
    end
    local pidCommitted, pidCommitErr = ProcessCatalog.commitNextPid(pid)
    if not pidCommitted then
        QuotaManager.release(processQuotaLease)
        QuotaManager.releaseAllLocal(quotaState)
        return nil, "Cannot allocate process PID: " .. tostring(pidCommitErr)
    end

    local prio = opts.priority or PRIORITY.NORMAL

    local parentProc = spawnContext and spawnContext.parent
        or (opts.ppid and ProcessCatalog.getActive(opts.ppid) or nil)
    local parentQuotaResourceId = nil
    if parentProc then
        local childQuotaLease, childQuotaErr = QuotaManager.acquire(
            parentProc.quotaState, "child_processes", 1)
        if not childQuotaLease then
            ProcessCatalog.abandonPid(pid)
            QuotaManager.release(processQuotaLease)
            QuotaManager.releaseAllLocal(quotaState)
            return nil, childQuotaErr
        end
        local resourceId, resourceErr = ResourceManager.register(
            parentProc.resources, "child_process", function()
                return QuotaManager.release(childQuotaLease)
            end, "child:" .. tostring(pid))
        if not resourceId then
            ProcessCatalog.abandonPid(pid)
            QuotaManager.release(childQuotaLease)
            QuotaManager.release(processQuotaLease)
            QuotaManager.releaseAllLocal(quotaState)
            return nil, resourceErr
        end
        parentQuotaResourceId = resourceId
    end

    local ioCfg = opts.io or {}
    local proc = {
        pid = pid,
        ppid = opts.ppid or 0,
        name = procName,
        serviceName = opts.serviceName,
        bootstrap = spawnContext and spawnContext.bootstrap == true or false,
        state = "ready",
        priority = prio,
        cwd = opts.cwd,
        tty = opts.tty or 1,
        caps = opts.caps or {},
        io = {
            stdin = ioCfg.stdin,
            stdout = ioCfg.stdout,
            stderr = ioCfg.stderr or ioCfg.stdout,
        },
        traps = {},
        writePipes = {},
        readPipes = {},
        resourceOwnerToken = {},
        queuedInternal = {},
        pendingWakeups = {},
        readyQueued = false,
        readySince = nil,
        lastReadyWaitMs = 0,
        totalReadyWaitMs = 0,
        maxReadyWaitMs = 0,
        resources = nil,
        quotaState = quotaState,
        processQuotaResourceId = nil,
        parentQuotaResourceId = parentQuotaResourceId,
        parentQuotaRegistry = parentProc and parentProc.resources or nil,
        waitingPipe = nil,
        waitingPipeWrite = nil,
        filter = nil,
        filterSet = nil,
        cpuMs = 0,
        resumes = 0,
        lastSliceMs = 0,
        maxSliceMs = 0,
        hogWarnings = 0,
        lastHogTime = 0,
        watchdogHooked = false,
        watchdogPreemptions = 0,
        watchdogOverruns = 0,
        watchdogDeferredHooks = 0,
        watchdogLastDeferredHooks = 0,
        watchdogMaxDeferredHooks = 0,
        watchdogLastOverrunReason = nil,
    }
    proc.resources = ResourceManager.create({ pid = proc.pid, name = proc.name })

    local function rollbackPipeRefs()
        for pipe, refs in pairs(proc.writePipes) do
            for _ = 1, refs do closePipeWriteRef(pipe, proc) end
        end
        for pipe, refs in pairs(proc.readPipes) do
            for _ = 1, refs do closePipeReadRef(pipe, proc) end
        end
    end

    local function failSpawn(reason)
        ProcessCatalog.abandonPid(pid)
        rollbackPipeRefs()
        local releasedOnSpawnFailure, failedOnSpawnFailure = 0, 0
        local failedByKind = {}
        if proc.resources then
            releasedOnSpawnFailure, failedOnSpawnFailure, failedByKind =
                ResourceManager.releaseAll(proc.resources, "spawn failed")
        end
        QuotaManager.releaseAllLocal(proc.quotaState,
            quotaKindsForFailedResources(failedByKind))
        if proc.parentQuotaResourceId and proc.parentQuotaRegistry then
            ResourceManager.release(proc.parentQuotaRegistry, proc.parentQuotaResourceId, "child spawn failed")
            proc.parentQuotaResourceId = nil
        end
        if proc.resources and proc.processQuotaResourceId then
            ResourceManager.release(proc.resources, proc.processQuotaResourceId, "spawn failed")
        else
            QuotaManager.release(processQuotaLease)
        end
        return nil, tostring(reason)
    end

    local processResourceId, processResourceErr = ResourceManager.register(
        proc.resources, "process_slot", function()
            return QuotaManager.release(processQuotaLease)
        end, "process:" .. tostring(pid))
    if not processResourceId then return failSpawn(processResourceErr) end
    proc.processQuotaResourceId = processResourceId

    local function attachWriteRef(stream)
        local pipe = stream and PIPES.writerMap[stream] or nil
        if not pipe then return true end
        if pipe.quotaReleased or not PIPES.valid[pipe] or pipe.closed or pipe.broken then
            return false, "Cannot inherit a closed or finalized pipe writer"
        end
        if not parentProc or (parentProc.writePipes[pipe] or 0) <= 0 then
            return false, "Cannot inherit a pipe writer without an active caller reference"
        end
        pipe.writers = pipe.writers + 1
        proc.writePipes[pipe] = (proc.writePipes[pipe] or 0) + 1
        return true
    end
    local function attachReadRef(stream)
        local pipe = stream and PIPES.readerMap[stream] or nil
        if not pipe then return true end
        if pipe.quotaReleased or not PIPES.valid[pipe] or pipe.broken then
            return false, "Cannot inherit a closed or finalized pipe reader"
        end
        if not parentProc or (parentProc.readPipes[pipe] or 0) <= 0 then
            return false, "Cannot inherit a pipe reader without an active caller reference"
        end
        pipe.readers = pipe.readers + 1
        proc.readPipes[pipe] = (proc.readPipes[pipe] or 0) + 1
        return true
    end

    local attachOK, attachErr = attachReadRef(proc.io.stdin)
    if not attachOK then return failSpawn(attachErr) end
    attachOK, attachErr = attachWriteRef(proc.io.stdout)
    if not attachOK then return failSpawn(attachErr) end
    if proc.io.stderr ~= proc.io.stdout then
        attachOK, attachErr = attachWriteRef(proc.io.stderr)
        if not attachOK then return failSpawn(attachErr) end
    end

    if type(target) ~= "string" then
        return failSpawn("Security violation: spawn target must be a VFS file path")
    end

    local openOk, h, openErr = pcall(vfs.open, resolvedTarget, "rb")
    if not openOk then
        return failSpawn("VFS error opening " .. resolvedTarget .. ": " .. tostring(h))
    end
    if not h then
        return failSpawn("Cannot open " .. resolvedTarget .. ": " .. tostring(openErr))
    end
    local src, sourceErr = readHandleSource(h, resolvedTarget, MAX_PROCESS_SOURCE_BYTES)
    if src == nil then
        return failSpawn(sourceErr or ("Invalid source data in " .. resolvedTarget))
    end

    if isBootstrapSpawn then
        local verifyOK, recordOrErr = pcall(
            verifyBuildSource, src, resolvedTarget, "chunk", MAX_PROCESS_SOURCE_BYTES)
        if not verifyOK then
            return failSpawn("PID 1 build-integrity verification failed: " .. tostring(recordOrErr))
        end
        if recordOrErr.id ~= "pid1" then
            return failSpawn("PID 1 source is not declared by the core build manifest")
        end
        BUILD_STATUS.verified[recordOrErr.id] = true
    end

    local sys = buildSyscallAPI(proc)
    local envOk, env = pcall(createSandboxEnv, sys)
    if not envOk then return failSpawn("Cannot create process environment: " .. tostring(env)) end
    local loadOk, fn, err = pcall(luaBase.load, src, "@" .. resolvedTarget, "t", env)
    if not loadOk then return failSpawn("Cannot compile " .. resolvedTarget .. ": " .. tostring(fn)) end
    if not fn then return failSpawn("Compile error in " .. resolvedTarget .. ": " .. tostring(err)) end

    local args = opts.args or {}
    proc.entryWrapper = function()
        local results = luaBase.table.pack(fn(sys, table.unpack(args)))
        return luaBase.table.unpack(results, 1, results.n)
    end
    local coroutineOk, processCoroutine = pcall(coroutine.create, proc.entryWrapper)
    if not coroutineOk then return failSpawn("Cannot create process coroutine: " .. tostring(processCoroutine)) end
    proc.co = processCoroutine
    local hookOk, hooked = pcall(installInstructionBudget, proc.co)
    if not hookOk then return failSpawn("Cannot install process watchdog: " .. tostring(hooked)) end
    proc.watchdogHooked = hooked == true

    local mailboxOK, mailboxErr = IPCManager.registerProcess(proc)
    if not mailboxOK then
        return failSpawn("Cannot initialize process IPC mailbox: " .. tostring(mailboxErr))
    end

    local published, publishErr = ProcessCatalog.addActive(proc)
    if not published then
        IPCManager.clearMailbox(proc)
        IPCManager.unregisterProcess(proc)
        return failSpawn("Cannot publish process identity: " .. tostring(publishErr))
    end
    klog("INFO", "PROC", string.format("Spawned PID %d (%s) [%s] quotas=%d",
        pid, proc.name, PRIORITY_NAMES[proc.priority] or "NORM",
        QuotaManager.snapshot(proc.quotaState).totalLeases))
    local queued, queueErr = enqueueInternal("__spawn__", pid)
    if not queued then
        local removed, removeErr = ProcessCatalog.removeActive(pid, proc)
        if not removed then
            klog("ERROR", "PROC", "Spawn rollback could not remove PID "
                .. tostring(pid) .. " from ProcessCatalog: " .. tostring(removeErr))
        end
        IPCManager.clearMailbox(proc)
        IPCManager.unregisterProcess(proc)
        return failSpawn("Cannot queue process start: " .. tostring(queueErr))
    end
    return pid
end

local function collectResourceDiagnostics()
    local out = { total = 0, byKind = {}, processes = {} }
    for _, p in ipairs(ProcessCatalog.listActive()) do
        if p and p.resources then
            local counts = ResourceManager.counts(p.resources)
            out.total = out.total + counts.total
            for kind, count in pairs(counts.byKind) do
                out.byKind[kind] = (out.byKind[kind] or 0) + count
            end
            if counts.total > 0 then
                out.processes[#out.processes + 1] = {
                    pid = p.pid, name = p.name, total = counts.total,
                    byKind = counts.byKind,
                }
            end
        end
    end
    local orphans = ResourceManager.orphanSnapshot()
    out.orphans = orphans
    out.total = out.total + (orphans.total or 0)
    for kind, count in pairs(orphans.byKind or {}) do
        out.byKind[kind] = (out.byKind[kind] or 0) + count
    end
    table.sort(out.processes, function(a, b) return a.pid < b.pid end)
    return out
end

collectResourceAudit = function()
    local out = {
        ok = true,
        errorCount = 0,
        resources = { ok = true, errorCount = 0, errors = {}, processes = {} },
        quotas = QuotaManager.audit(),
    }

    local function addResourceErrors(scope, audit)
        if audit.ok then return end
        out.ok = false
        out.resources.ok = false
        for i = 1, #(audit.errors or {}) do
            out.errorCount = out.errorCount + 1
            out.resources.errorCount = out.resources.errorCount + 1
            out.resources.errors[#out.resources.errors + 1] = scope .. ": " .. audit.errors[i]
        end
    end

    for _, proc in ipairs(ProcessCatalog.listActive()) do
        if proc and proc.resources then
            local audit = ResourceManager.audit(proc.resources)
            out.resources.processes[#out.resources.processes + 1] = {
                pid = proc.pid,
                name = proc.name,
                audit = audit,
            }
            addResourceErrors("PID " .. tostring(proc.pid) .. " (" .. tostring(proc.name) .. ")", audit)
        end
    end

    local orphanAudit = ResourceManager.auditOrphans()
    out.resources.orphans = orphanAudit
    addResourceErrors("orphan registry", orphanAudit)

    if not out.quotas.ok then
        out.ok = false
        for i = 1, #(out.quotas.errors or {}) do
            out.errorCount = out.errorCount + 1
        end
    end
    table.sort(out.resources.processes, function(a, b) return a.pid < b.pid end)
    return out
end

collectIpcDiagnostics = function()
    local metrics = IPCManager.getMetrics()
    local summary = IPCManager.getSummary()
    local out = {
        attempted = metrics.attempted,
        delivered = metrics.delivered,
        dropped = metrics.dropped,
        payloadBytes = metrics.payloadBytes,
        mailboxPayloadBytes = metrics.mailboxPayloadBytes,
        mailboxPayloadHighWater = metrics.mailboxPayloadHighWater,
        payloadEntries = metrics.payloadEntries,
        mailboxPayloadEntries = metrics.mailboxPayloadEntries,
        mailboxPayloadEntriesHighWater = metrics.mailboxPayloadEntriesHighWater,
        mailboxHighWater = metrics.mailboxHighWater,
        wakeupFailures = metrics.wakeupFailures,
        rpcCompleted = metrics.rpcCompleted,
        rpcTimedOut = metrics.rpcTimedOut,
        rpcFailed = metrics.rpcFailed,
        mailboxMessages = 0,
        subscriptions = 0,
        pendingRpc = 0,
        rpcAwaitingCaller = 0,
        rpcStates = {
            queued = 0,
            in_flight = 0,
            replied = 0,
            expired = 0,
            target_exited = 0,
        },
        mailboxes = {},
    }
    for _, p in ipairs(ProcessCatalog.listActive()) do
        if p then
            local mailbox = IPCManager.mailboxSnapshot(p)
            local mailboxCount = mailbox.messages
            out.mailboxMessages = out.mailboxMessages + mailboxCount
            if mailboxCount > 0 then
                local quota = QuotaManager.snapshot(p.quotaState)
                out.mailboxes[#out.mailboxes + 1] = {
                    pid = p.pid, name = p.name, messages = mailboxCount,
                    payloadBytes = mailbox.payloadBytes,
                    payloadEntries = mailbox.payloadEntries,
                    payloadEntryLimit = (quota.limits.ipc_payload_entries or 0)
                        + (quota.limits.ipc_critical_payload_entries or 0),
                    limit = (quota.limits.ipc_messages or 0)
                        + (quota.limits.ipc_critical_messages or 0),
                    payloadByteLimit = (quota.limits.ipc_payload_bytes or 0)
                        + (quota.limits.ipc_critical_payload_bytes or 0),
                }
            end
        end
    end
    out.subscriptions = summary.subscriptions
    out.pendingRpc = summary.pendingRpc
    out.rpcAwaitingCaller = summary.rpcAwaitingCaller
    out.rpcStates = summary.rpcStates
    table.sort(out.mailboxes, function(a, b) return a.pid < b.pid end)
    return out
end

collectSystemMetrics = function()
    local now = uptime()
    local stateCounts = { ready = 0, running = 0, waiting = 0, stopped = 0, dead = 0 }
    local processes = {}
    for _, p in ipairs(ProcessCatalog.listActive()) do
        if p then
            local reportedState = p.readyQueued and "ready" or p.state
            stateCounts[reportedState] = (stateCounts[reportedState] or 0) + 1
            local readyInfo = ReadyQueue.info(p.pid, now)
            local quotaSnapshot = QuotaManager.snapshot(p.quotaState)
            local resourceSnapshot = ResourceManager.counts(p.resources)
            processes[#processes + 1] = {
                pid = p.pid,
                ppid = p.ppid,
                name = p.name,
                state = reportedState,
                readyQueued = p.readyQueued == true,
                priority = p.priority,
                effectivePriority = readyInfo and readyInfo.effectivePriority or p.priority,
                cpuMs = p.cpuMs,
                resumes = p.resumes,
                lastSliceMs = p.lastSliceMs,
                maxSliceMs = p.maxSliceMs,
                readyWaitMs = readyInfo and (readyInfo.waited * 1000)
                    or (p.lastReadyWaitMs or 0),
                totalReadyWaitMs = p.totalReadyWaitMs or 0,
                maxReadyWaitMs = p.maxReadyWaitMs or 0,
                hogWarnings = p.hogWarnings,
                watchdogHooked = p.watchdogHooked == true,
                watchdogPreemptions = p.watchdogPreemptions or 0,
                watchdogOverruns = p.watchdogOverruns or 0,
                watchdogLastDeferredHooks = p.watchdogLastDeferredHooks or 0,
                watchdogMaxDeferredHooks = p.watchdogMaxDeferredHooks or 0,
                watchdogLastOverrunReason = p.watchdogLastOverrunReason,
                resourceCount = resourceSnapshot.total,
                resourceTypes = resourceSnapshot.byKind,
                quotaUsage = quotaSnapshot.usage,
                quotaLimits = quotaSnapshot.limits,
            }
        end
    end
    table.sort(processes, function(a, b) return a.pid < b.pid end)
    local schedulerStats = ReadyQueue.stats(now)
    local ipcStats = collectIpcDiagnostics()
    local quotaStats = QuotaManager.snapshotGlobal()
    local recentExits, recentFailures = 0, 0
    local exitSnapshot = ProcessCatalog.getExitHistorySnapshot()
    for i = 1, #exitSnapshot do
        local exitRecord = exitSnapshot[i]
        recentExits = recentExits + 1
        if not exitRecord.ok then recentFailures = recentFailures + 1 end
    end
    local elapsedMs = math.max(1, now * 1000)
    return {
        version = KERNEL_VERSION,
        build = buildIntegritySnapshot(),
        uptime = now,
        processCount = #processes,
        processStates = stateCounts,
        recentExitCount = recentExits,
        recentFailureCount = recentFailures,
        exitHistoryCapacity = ProcessCatalog.getExitHistoryCapacity(),
        processes = processes,
        cpu = {
            totalCpuMs = SCHED_METRICS.totalCpuMs,
            totalResumes = SCHED_METRICS.totalResumes,
            estimatedBusyPercent = (SCHED_METRICS.totalCpuMs / elapsedMs) * 100,
        },
        scheduler = schedulerStats,
        ipc = ipcStats,
        quotas = quotaStats,
        totalEvents = SCHED_METRICS.totalEvents,
        totalReadyWaitMs = SCHED_METRICS.totalReadyWaitMs,
        maxReadyWaitMs = SCHED_METRICS.maxReadyWaitMs,
        wakeupsDropped = SCHED_METRICS.totalWakeupsDropped,
    }
end

local VFSBootFactory = loadKernelComponent("/boot/kernel/vfs_boot.lua")
local initVFS = VFSBootFactory({
    loadVfsBootstrapChunk = loadVfsBootstrapChunk,
    ProcessCatalog = ProcessCatalog,
    host = host,
    uptime = uptime,
    KERNEL_VERSION = KERNEL_VERSION,
    klogBuf = klogBuf,
    SchedulerMetrics = SCHED_METRICS,
    PRIORITY_NAMES = PRIORITY_NAMES,
    getLocks = function() return LockManager.snapshot() end,
    HAL = HAL,
    collectResourceDiagnostics = collectResourceDiagnostics,
    ReadyQueue = ReadyQueue,
    collectIpcDiagnostics = collectIpcDiagnostics,
    QuotaManager = QuotaManager,
    collectSystemMetrics = collectSystemMetrics,
    getVfs = function() return vfs end,
})
vfs = initVFS()
klog("INFO", "VFS", "Mounted /, /tmp, /proc, /dev")

local StorageMountManagerFactory = loadKernelComponent("/boot/storage_mount_manager.lua")
local StorageMounts = StorageMountManagerFactory({
    peripheral = host.peripheral,
    vfs = vfs,
    log = function(level, message) klog(level, "VFS", message) end,
    -- Storage recovery workers are resumed serially by the kernel event loop.
    -- A mutation callback therefore cannot interleave with another kernel task.
    atomicSection = function(callback) return callback() end,
})
if host.peripheral then StorageMounts.mountExisting(HAL.devices) end

local PeripheralEventHandlerFactory = loadKernelComponent(
    "/boot/kernel/peripheral_event_handler.lua")
local PeripheralEventHandler = PeripheralEventHandlerFactory({
    HAL = HAL,
    peripheral = host.peripheral,
    classifyPeripheral = HalRuntime.classifyPeripheral,
    StorageMounts = StorageMounts,
    ipcPublish = ipcPublish,
    klog = klog,
})

SCHED_METRICS.bootRecoveryToken = { cancelled = false }

-- Bootstrap recovery is deliberately synchronous and bounded. PID 1 and the
-- NyxOS scheduler do not exist yet, so there are no NyxOS processes to schedule
-- between recovery batches. Yielding here would hand control to CraftOS's
-- outer event dispatcher and make boot depend on an external event. Runtime
-- storage recovery remains incremental in StorageMountManager.stepRecoveries.
local recoveryOk, recoveryReport = pcall(vfs.recover, nil,
    { maxEntries = 4096, maxDepth = 24, batchSize = 64 }, {
        token = SCHED_METRICS.bootRecoveryToken,
        yieldStep = function()
            if SCHED_METRICS.bootRecoveryToken.cancelled then
                error("Boot VFS recovery cancelled", 0)
            end
            -- Intentional no-yield checkpoint: bounded batch boundary before PID 1.
        end,
        atomicSection = function(callback) return callback() end,
    })
if recoveryOk and type(recoveryReport) == "table" then
    klog("INFO", "VFS", string.format(
        "Recovery scan: scanned=%d restored=%d preserved=%d ambiguous=%d failed=%d incomplete=%s",
        recoveryReport.scanned or 0, recoveryReport.restored or 0,
        recoveryReport.preserved or 0, recoveryReport.ambiguous or 0,
        recoveryReport.failed or 0, tostring(recoveryReport.incomplete == true)))
    for _, issue in ipairs(recoveryReport.issues or {}) do
        klog("WARN", "VFS", string.format("Recovery %s: %s (%s)",
            tostring(issue.kind), tostring(issue.path), tostring(issue.detail)))
    end
    if recoveryReport.failed == 0 and recoveryReport.incomplete == false then
        StorageMounts.markAllRecovered()
    end
else
    klog("WARN", "VFS", "Recovery scan failed: " .. tostring(recoveryReport))
end

bootPrint("KERN", KERNEL_VERSION .. " kernel ready. Spawning PID 1...", 8192)

local pid1, initErr = spawnProcess("init", "/sys/init.lua", {
    priority = PRIORITY.REALTIME,
    caps = { root = true, display = true, hw = true, mount = true, net = true, signal = true, power = true },
}, { bootstrap = true })
if not pid1 then
    error("Failed to spawn PID 1 (/sys/init.lua): " .. tostring(initErr))
end

local function processMatchesFilter(p, evName, isInternal)
    if isInternal then
        if p.filter == evName then return true end
        local comp = p.filter and COMPOSITE_FILTERS[p.filter]
        if comp and comp[evName] then return true end
        if p.filterSet and p.filterSet[evName] then return true end
        return false
    end
    return processMatchesExternalFilter(p, evName)
end

local function takePendingWakeup(proc)
    while #proc.pendingWakeups > 0 do
        local wakeup = table.remove(proc.pendingWakeups, 1)
        if wakeup.internal then
            proc.queuedInternal[wakeup.kind] = nil
            if wakeup.kind == "__spawn__" and proc.state == "ready" then
                return wakeup
            elseif proc.state == "waiting" and processMatchesFilter(proc, wakeup.kind, true) then
                return wakeup
            end
        elseif proc.state == "waiting" and wakeup.event
            and processMatchesFilter(proc, wakeup.event[1], false) then
            return wakeup
        end
    end
    return nil
end

local function enqueueExternalWakeup(proc, event)
    return queueWakeup(proc, { internal = false, event = event })
end

local orphanRetryTimerId = nil
local function scheduleOrphanRetry()
    local ok, timerId = pcall(host.os.startTimer, 15)
    if ok and type(timerId) == "number" then
        orphanRetryTimerId = timerId
    else
        orphanRetryTimerId = nil
        klog("WARN", "RESOURCE", "Could not schedule orphan cleanup retry: " .. tostring(timerId))
    end
end
scheduleOrphanRetry()
SCHED_METRICS.recoveryWakeQueued = false

while running do
    local steps = 0
    while ReadyQueue.size() > 0 and running do
        steps = steps + 1
        if steps > 256 then
            host.os.queueEvent("__k_yield")
            break
        end

        local proc, dispatch = ReadyQueue.pop(uptime())
        if proc then
            proc.readyQueued = false
            if proc.state ~= "dead" and proc.state ~= "stopped" then
                proc.effectivePriority = dispatch and dispatch.effectivePriority or proc.priority
                local wakeup = takePendingWakeup(proc)
                if wakeup then
                    if wakeup.internal then
                        resumeProcess(proc, wakeup.kind)
                    else
                        local event = wakeup.event
                        resumeProcess(proc, table.unpack(event, 1, event.n))
                    end
                end
                if proc.state ~= "dead" and proc.state ~= "stopped"
                    and #proc.pendingWakeups > 0 then
                    enqueueReady(proc)
                end
            else
                for wakeIndex = 1, #proc.pendingWakeups do
                    local wakeup = proc.pendingWakeups[wakeIndex]
                    local event = wakeup and not wakeup.internal and wakeup.event or nil
                    if event and event[1] == "timer" then
                        TimerManager.markWakeQueued(proc, event[2], false)
                    end
                end
                proc.pendingWakeups = {}
                proc.queuedInternal = {}
                proc.readySince = nil
            end
        end
    end

    if not running then break end

    -- Run one bounded storage recovery slice after normal process scheduling.
    -- A private recovery coroutine yields after each batch; queueing this internal
    -- event guarantees progress even when no external hardware events arrive.
    SCHED_METRICS.recoveryStepOK, SCHED_METRICS.recoveryStepErr =
        pcall(StorageMounts.stepRecoveries, 1)
    if not SCHED_METRICS.recoveryStepOK then
        klog("ERROR", "VFS", "Storage recovery worker failed: " .. tostring(SCHED_METRICS.recoveryStepErr))
    elseif StorageMounts.hasPendingRecoveries() and not SCHED_METRICS.recoveryWakeQueued then
        SCHED_METRICS.recoveryWakeQueued = true
        host.os.queueEvent("__k_recovery_step")
    end

    local ev = table.pack(coroutine.yield())
    local evName = ev[1]
    if evName == "__k_recovery_step" then SCHED_METRICS.recoveryWakeQueued = false end
    SCHED_METRICS.totalEvents = SCHED_METRICS.totalEvents + 1
    if evName == "timer" then
        if orphanRetryTimerId ~= nil and ev[2] == orphanRetryTimerId then
            orphanRetryTimerId = nil
            local retryOk, released, failed, attempted = pcall(ResourceManager.retryOrphans, 8)
            if not retryOk then
                klog("ERROR", "RESOURCE", "Orphan retry failed: " .. tostring(released))
            elseif attempted > 0 then
                klog("INFO", "RESOURCE", string.format(
                    "Orphan retry: %d released, %d still failing",
                    tonumber(released) or 0, tonumber(failed) or 0))
            end
            scheduleOrphanRetry()
        end
        local timerOwner = TimerManager.observeExpiry(
            ev[2], IPCManager.getMessageBoundary(), ProcessCatalog.getExitSequenceBoundary())
        if timerOwner then
            local ownerProc = timerOwner.proc
            local rpcRequestId = timerOwner.rpcRequestId
            if ownerProc and rpcRequestId ~= nil then
                IPCManager.expireRpcForTimer(ownerProc, ev[2])
            end
            if ownerProc and timerOwner.rpcManaged == true and TimerManager.has(ownerProc, ev[2]) then
                local released, releaseErr
                if type(rpcRequestId) == "number" then
                    released, releaseErr = IPCManager.releaseRpcTimer(rpcRequestId, "timer fired")
                else
                    released, releaseErr = TimerManager.release(ownerProc, ev[2], "timer fired")
                end
                if not released then
                    klog("WARN", "IPC", "RPC timer cleanup deferred for timer "
                        .. tostring(ev[2]) .. ": " .. tostring(releaseErr))
                end
            end

            local expectedPipe = timerOwner.pipeRead
            if ownerProc and expectedPipe and PIPES.valid[expectedPipe]
                and TimerManager.has(ownerProc, ev[2]) then
                TimerManager.setField(ownerProc, ev[2], "pipeSnapshot", {
                    pipe = expectedPipe,
                    totalWritten = expectedPipe.totalWritten or 0,
                    closed = expectedPipe.closed == true,
                    broken = expectedPipe.broken == true,
                })
            elseif ownerProc and TimerManager.has(ownerProc, ev[2]) then
                TimerManager.setField(ownerProc, ev[2], "pipeSnapshot", nil)
            end

            if not ownerProc or ownerProc.state == "dead" then
                TimerManager.detachDeadOwner(ev[2], ownerProc)
            end
        end
    end

    if evName == "__k_power" then
        break
    elseif evName == "__k_yield" then
    else
        if evName == "peripheral" then
            local called, handled, status, detail = pcall(
                PeripheralEventHandler.attach, ev[2])
            if not called then
                klog("ERROR", "HAL", "Peripheral attach handler failed: " .. tostring(handled))
            elseif handled ~= true and status ~= "peripheral-not-present" then
                klog("WARN", "HAL", "Peripheral attach ignored: "
                    .. tostring(status) .. (detail and (" (" .. tostring(detail) .. ")") or ""))
            end
        elseif evName == "peripheral_detach" then
            local called, handled, status, detail = pcall(
                PeripheralEventHandler.detach, ev[2])
            if not called then
                klog("ERROR", "HAL", "Peripheral detach handler failed: " .. tostring(handled))
            elseif handled ~= true then
                klog("WARN", "HAL", "Peripheral detach ignored: "
                    .. tostring(status) .. (detail and (" (" .. tostring(detail) .. ")") or ""))
            end
        elseif evName == "disk" then
            local side = ev[2]
            if host.peripheral and host.peripheral.isPresent(side) then
                StorageMounts.mount(side, { reason = "disk insert", recover = true })
            end
        elseif evName == "disk_eject" then
            local side = ev[2]
            StorageMounts.unmount(side, "disk eject")
        end

        local eventRule = EventPolicy.classify(evName)
        if eventRule then
            if eventRule.mode == "capability" then
                local snapshot = ProcessCatalog.listActive()
                for i = 1, #snapshot do
                    local proc = snapshot[i]
                    if proc and proc.state == "waiting"
                        and EventPolicy.canReceive(proc.caps, evName)
                        and processMatchesFilter(proc, evName, false) then
                        local eventCopy, eventCopyErr = IpcUtils.copyPayload(ev)
                        if eventCopy then
                            enqueueExternalWakeup(proc, eventCopy)
                        else
                            klog("WARN", "EVENT", "Dropped invalid host event payload for PID "
                                .. tostring(proc.pid) .. " (" .. tostring(evName) .. "): "
                                .. tostring(eventCopyErr))
                        end
                    end
                end
            elseif eventRule.mode == "owned" then
                if eventRule.family == "timer" then
                    local timerOwnerProc = TimerManager.getOwnerProcess(ev[2])
                    if timerOwnerProc then queueExpiredProcessTimers(timerOwnerProc) end
                else
                    routeOwnedHostEvent(ev, eventRule)
                end
            elseif eventRule.mode == "kernel" then
            end
        end
    end
end

klog("INFO", "KERN", "Power action: " .. powerAction)
if powerAction == "reboot" then
    host.os.reboot()
else
    host.os.shutdown()
end
