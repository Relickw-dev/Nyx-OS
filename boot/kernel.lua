-- /boot/kernel.lua | NyxOS Microkernel (release 0.5.8)
-- Fixuri de securitate & robustete:
--  * Anti-forgery pe yield-uri interne (__pipe__ / __pipe_write__) + iterare raw cu next() in Ring 0
--  * Guard pe rawset, getmetatable(non-table) + table.insert/remove/sort pentru proxy-uri readonlyView / deepFreeze
--  * Pipe-uri cu cursor O(1) + backpressure fara deadlock + tracking readers (EPIPE) + limita 64KB
--  * Fix SIGSTOP/SIGCONT/SIGKILL pe sine, timere expirate in SIGSTOP, ready-queue deduplicat
--  * Normalizare opts.priority inainte de check root, fortare mode="t" in load, topicuri IPC rezervate
--  * Capabilitati pe sys.hal.call, readonlyView pe term/redstone/turtle, wrapper HTTP checkURL & Turtle native
--  * Hotplug auto-mount/unmount pe peripheral / peripheral_detach pentru drive-uri
--  * Instruction-hook time-slicing cu fallback cooperativ si propagare prin coroutine imbricate

local host, luaBase, bootPrint = ...

local KERNEL_VERSION = "NyxOS 0.5.8"
local WATCHDOG_MS    = 50
local WATCHDOG_WINDOW = 30 -- secunde fereastra decay pentru hogWarnings
local WATCHDOG_HOOK_COUNT = 10000 -- instruction budget per process slice
local KLOG_MAX       = 160
local ZOMBIE_MAX     = 64
local PIPE_MAX_BYTES = 65536 -- 64 KB cap anti-OOM per pipe
local MAX_PENDING_WAKEUPS = 64

-- =========================================================================
-- 1. Constante: Taste, Semnale POSIX, Prioritati
-- =========================================================================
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

-- Topicuri rezervate exclusiv kernel-ului (nu pot fi trimise/publicate din user-space)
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

-- Metode Turtle asincrone care pot returna commandID pe turtle.native (CraftOS-PC / CC)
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

-- Cai de sistem protejate la scriere/stergere (necesita cap 'fs_sys' sau 'root')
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
    -- Normalizam literele si punctele/spatiile finale (protectie NTFS/Windows)
    local norm = firstSeg:lower():gsub("[%.%s]+$", "")
    return PROTECTED_SYS_SEGMENTS[norm] == true
end

local function isReadOnlyMode(mode)
    return mode == nil or mode == "r" or mode == "rb"
end

-- =========================================================================
-- 2. Utilitare, Proxy-uri Tamper-Proof (anti-rawset / anti-getmetatable) & Logger
-- =========================================================================
-- Kernel components are loaded with an isolated Lua base environment and
-- receive dependencies explicitly. This loader is defined before klog because
-- the monotonic clock is required for every kernel timestamp from boot onward.
local function loadKernelComponent(path)
    local handle, openErr = host.fs.open(path, "r")
    if not handle then error("Missing kernel component: " .. path .. " (" .. tostring(openErr) .. ")") end
    local readOk, source = pcall(function() return handle.readAll() end)
    local closeOk, closeErr = pcall(function() return handle.close() end)
    if not readOk then error("Cannot read kernel component " .. path .. ": " .. tostring(source)) end
    if not closeOk or closeErr == false then
        error("Cannot close kernel component " .. path .. ": " .. tostring(closeErr))
    end
    local env = {}
    for key, value in pairs(luaBase) do env[key] = value end
    env._G = env
    local chunk, compileErr = luaBase.load(source, "@" .. path, "t", env)
    if not chunk then error("Kernel component syntax error in " .. path .. ": " .. tostring(compileErr)) end
    local ok, factory = pcall(chunk)
    if not ok or type(factory) ~= "function" then
        error("Kernel component factory failed for " .. path .. ": " .. tostring(factory))
    end
    return factory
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

-- Load the process resource manager as a dedicated kernel component. Keeping
-- ownership and cleanup policy outside the syscall implementations makes it
-- possible to add new resource types without duplicating exit-path logic.
local resourceHandle, resourceOpenErr = host.fs.open("/boot/resource_manager.lua", "r")
if not resourceHandle then
    error("Missing kernel component: /boot/resource_manager.lua (" .. tostring(resourceOpenErr) .. ")")
end
local resourceSource = resourceHandle.readAll()
resourceHandle.close()
local resourceEnv = {}
for key, value in pairs(luaBase) do resourceEnv[key] = value end
resourceEnv._G = resourceEnv
local resourceFactory, resourceCompileErr = luaBase.load(
    resourceSource, "@/boot/resource_manager.lua", "t", resourceEnv)
if not resourceFactory then
    error("Resource manager syntax error: " .. tostring(resourceCompileErr))
end
local resourceFactoryOk, resourceManagerFactory = pcall(resourceFactory)
if not resourceFactoryOk or type(resourceManagerFactory) ~= "function" then
    error("Resource manager factory initialization failed: " .. tostring(resourceManagerFactory))
end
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

-- Kernel subsystems share the isolated component loader defined above.

local SchedulerFactory = loadKernelComponent("/boot/scheduler.lua")
local ReadyQueue = SchedulerFactory({ agingInterval = 5, maxQueued = 128 })
local QuotaManagerFactory = loadKernelComponent("/boot/quota_manager.lua")
local QuotaManager = QuotaManagerFactory()
local RegistryManagerFactory = loadKernelComponent("/boot/registry_manager.lua")
local RegistryManager = RegistryManagerFactory({
    maxNameLength = 64,
    maxDepth = 8,
    maxEntries = 512,
    maxStringBytes = 16384,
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

-- Cobalt supports yielding from count hooks. The feature is enabled only
-- after a runtime probe confirms hook-yield behavior; getinfo lets us avoid
-- yielding in the middle of kernel/VFS/TTY critical code. Unsupported hosts
-- retain cooperative scheduling and are reported as such.
local watchdogSetHook = type(host.debugSetHook) == "function" and host.debugSetHook or nil
local watchdogGetInfo = type(host.debugGetInfo) == "function" and host.debugGetInfo or nil
local watchdogHookSupported = false
local watchdogHookError = nil
local watchdogHookErrorLogged = false
local TIME_SLICE_TOKEN = {}

-- Do not assume that every Lua host permits yielding from a debug hook.
-- Probe the actual runtime using a short-lived coroutine before enabling it.
-- debug.getinfo is called through pcall below. In Lua's stack model that
-- adds a C frame, followed by isKernelCriticalFrame() and this hook. The first
-- frame whose source can represent the interrupted workload is therefore 4.
-- Keep this in sync with inspectActiveFrame() in the runtime probe.
local WATCHDOG_ACTIVE_FRAME_LEVEL = 4
local WATCHDOG_STACK_SCAN_DEPTH = 12
local WATCHDOG_CRITICAL_SOURCES = {
    ["@/boot/kernel.lua"] = true,
    ["@/sys/vfs/init.lua"] = true,
    ["@/sys/modules/tty/init.lua"] = true,
}

local function probeInstructionHook()
    if not watchdogSetHook or not watchdogGetInfo then
        return false, "debug hook primitives unavailable"
    end

    local marker = {}
    local probeFn = function()
        local n = 0
        while n < 10000 do n = n + 1 end
        return "completed-without-hook"
    end
    local probe = coroutine.create(probeFn)

    -- This helper deliberately mirrors the production stack shape:
    -- pcall(debug.getinfo) -> helper -> hook -> interrupted Lua function.
    -- Compare function identity so a host with different stack-level rules
    -- disables preemption instead of enabling an incorrectly classified hook.
    local function inspectActiveFrame()
        local infoOk, info = pcall(watchdogGetInfo, WATCHDOG_ACTIVE_FRAME_LEVEL, "fS")
        if not infoOk or type(info) ~= "table" or info.func ~= probeFn then
            error("debug.getinfo cannot identify the interrupted Lua frame", 0)
        end
        return info
    end

    local hook = function()
        inspectActiveFrame()
        coroutine.yield(marker)
    end

    local setOk, setErr = pcall(watchdogSetHook, probe, hook, "", 1)
    if not setOk then return false, tostring(setErr) end

    local resumeOk, result = coroutine.resume(probe)
    pcall(watchdogSetHook, probe, nil)
    if resumeOk and result == marker then
        return true
    end
    if not resumeOk then return false, tostring(result) end
    return false, "debug hook did not yield the probe coroutine"
end

watchdogHookSupported, watchdogHookError = probeInstructionHook()

local function isKernelCriticalFrame()
    -- Fail closed: if stack inspection itself fails, do not yield from an
    -- unknown kernel context. The runtime probe should make this exceptional.
    if not watchdogGetInfo then return true end

    -- The process coroutine is entered through one small kernel trampoline.
    -- It remains on the stack while user code runs, so ignore that exact
    -- function by identity rather than treating every kernel.lua frame as
    -- critical. Other kernel/VFS/TTY frames still protect active operations.
    local entryWrapper = currentProc and currentProc.entryWrapper or nil
    for level = WATCHDOG_ACTIVE_FRAME_LEVEL,
        WATCHDOG_ACTIVE_FRAME_LEVEL + WATCHDOG_STACK_SCAN_DEPTH - 1 do
        local ok, info = pcall(watchdogGetInfo, level, "fS")
        if not ok then return true end
        if type(info) ~= "table" then break end

        if entryWrapper and info.func == entryWrapper then
            -- Frames below the process entry point belong to the resumer, not
            -- to this process coroutine, so no further kernel scan is needed.
            break
        end
        if WATCHDOG_CRITICAL_SOURCES[info.source or ""] then
            return true
        end
    end
    return false
end

local function instructionBudgetHook()
    if (currentProc and currentProc.preemptionDisabled) or isKernelCriticalFrame() then return end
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

-- =========================================================================
-- 3. Starea Kernel-ului
-- =========================================================================
local vfs = nil
local running = true
local powerAction = "shutdown"

local SCHED = {
    nextPid = 1,
    procs = {},
    procOrder = {},
    readyQueue = ReadyQueue,
    exitHistory = {},
    exitOrder = {},
    waiters = {},
    totalResumes = 0,
    totalCpuMs = 0,
    totalEvents = 0,
    totalReadyWaitMs = 0,
    maxReadyWaitMs = 0,
    totalWakeupsDropped = 0,
}

local IPC = {
    subs = {},
    registry = {},
    pendingRpc = {},
    nextRpcId = 1,
    nextMessageId = 1,
    metrics = {
        attempted = 0,
        delivered = 0,
        dropped = 0,
        payloadBytes = 0,
        mailboxPayloadBytes = 0,
        mailboxPayloadHighWater = 0,
        payloadEntries = 0,
        mailboxPayloadEntries = 0,
        mailboxPayloadEntriesHighWater = 0,
        mailboxHighWater = 0,
        wakeupFailures = 0,
        rpcCompleted = 0,
        rpcTimedOut = 0,
        rpcFailed = 0,
    },
}

local LOCKS = {
    table = {},
}

local PIPES = {
    nextId = 1,
    valid = setmetatable({}, { __mode = "k" }),     -- anti-forgery in Ring 0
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

local function buildReadonlyTurtle(proc)
    if type(host.turtle) ~= "table" then return nil end

    local wrapped = {}
    for k, v in pairs(host.turtle) do
        if type(v) == "function" then
            if ASYNC_TURTLE_METHODS[k] then
                wrapped[k] = function(...)
                    local pending, reserveErr = reserveHostEvent(
                        proc, "turtle_response", "turtle:" .. tostring(k))
                    if not pending then return false, reserveErr end

                    local callResults = table.pack(pcall(v, ...))
                    if not callResults[1] then
                        releaseHostEvent(pending, "turtle command call failed")
                        error(callResults[2], 2)
                    end
                    local commandResult = callResults[2]
                    if type(commandResult) ~= "number" then
                        releaseHostEvent(pending, "turtle command completed synchronously")
                        return table.unpack(callResults, 2, callResults.n)
                    end
                    if commandResult == -1 then
                        releaseHostEvent(pending, "turtle command rejected")
                        return false, "Too many commands"
                    end

                    local bound, bindErr = bindHostEvent(pending, commandResult)
                    if not bound then
                        releaseHostEvent(pending, "turtle command ownership failed")
                        return false, bindErr
                    end
                    while true do
                        local ev = table.pack(coroutine.yield("turtle_response"))
                        if ev[1] == "turtle_response" and ev[2] == commandResult then
                            return table.unpack(ev, 3, ev.n)
                        end
                    end
                end
            else
                wrapped[k] = v
            end
        end
    end
    return readonlyView(wrapped)
end

local HAL = {
    devices = {},
    claims = {},
    readonlyTerm = host.term and readonlyView(host.term) or nil,
    readonlyRedstone = host.redstone and readonlyView(host.redstone) or nil,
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

-- =========================================================================
-- 4. HAL: Detectare Automata, Hotplug & Ownership
-- =========================================================================
local function classifyPeripheral(name)
    local pTypes = { host.peripheral.getType(name) }
    local primary = pTypes[1] or "unknown"
    local methods = host.peripheral.getMethods(name) or {}

    local category = "peripheral"
    if primary == "monitor" then
        category = "display"
    elseif primary == "modem" then
        local isWireless = false
        pcall(function() isWireless = host.peripheral.call(name, "isWireless") end)
        category = isWireless and "modem_wireless" or "modem_wired"
    elseif primary == "drive" then
        category = "storage"
    elseif primary:lower():find("bridge") or primary:lower():find("chat") or primary:lower():find("detector") then
        category = "sb4_peripheral"
    end

    return {
        name = name,
        type = primary,
        types = pTypes,
        category = category,
        methods = methods,
    }
end

local function halScanAll()
    HAL.devices = {}
    if not host.peripheral then return end
    for _, name in ipairs(host.peripheral.getNames()) do
        local ok, dev = pcall(classifyPeripheral, name)
        if ok and dev then
            HAL.devices[name] = dev
        end
    end
end

halScanAll()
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

-- =========================================================================
-- 5. Ready Queues & IPC
-- =========================================================================
local function enqueueReady(proc)
    if not proc or proc.state == "dead" or proc.state == "stopped" then
        return false, "Process is not schedulable"
    end
    if proc.readyQueued then return true end
    local now = uptime()
    local ok, err = ReadyQueue.enqueue(proc.pid, proc.priority, proc, now)
    if not ok then
        SCHED.totalWakeupsDropped = SCHED.totalWakeupsDropped + 1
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
        SCHED.totalWakeupsDropped = SCHED.totalWakeupsDropped + 1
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
    local proc = SCHED.procs[pid]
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

local function releaseIpcMessageQuota(message)
    if not message or message.quotaReleased then return end
    message.quotaReleased = true
    if message.quotaLease then
        QuotaManager.release(message.quotaLease)
        message.quotaLease = nil
    end
    if message.payloadQuotaLease then
        QuotaManager.release(message.payloadQuotaLease)
        message.payloadQuotaLease = nil
    end
    if message.payloadEntriesLease then
        QuotaManager.release(message.payloadEntriesLease)
        message.payloadEntriesLease = nil
    end
    if message.metricsAccounted then
        IPC.metrics.mailboxPayloadBytes = math.max(0,
            IPC.metrics.mailboxPayloadBytes - (message.payloadBytes or 0))
        IPC.metrics.mailboxPayloadEntries = math.max(0,
            IPC.metrics.mailboxPayloadEntries - (message.payloadEntries or 0))
        message.metricsAccounted = false
    end
end

local function ipcRemoveMailbox(proc, index)
    local message = table.remove(proc.mailbox, index)
    if message then releaseIpcMessageQuota(message) end
    return message
end

local function ipcDeliver(targetPid, fromPid, topic, payload)
    IPC.metrics.attempted = IPC.metrics.attempted + 1
    local target = SCHED.procs[targetPid]
    if not target or target.state == "dead" then
        IPC.metrics.dropped = IPC.metrics.dropped + 1
        return false, "No such target process"
    end

    local topicOk, topicErr = IpcUtils.validateTopic(topic)
    if not topicOk then
        IPC.metrics.dropped = IPC.metrics.dropped + 1
        return false, topicErr
    end

    local copiedPayload, payloadErr, payloadEntries, payloadBytes = IpcUtils.copyPayload(payload)
    if payloadErr then
        IPC.metrics.dropped = IPC.metrics.dropped + 1
        return false, payloadErr
    end

    local critical = PRIORITY_TOPICS[topic] == true
    local quotaKind = critical and "ipc_critical_messages" or "ipc_messages"
    local byteQuotaKind = critical and "ipc_critical_payload_bytes" or "ipc_payload_bytes"
    local entryQuotaKind = critical and "ipc_critical_payload_entries" or "ipc_payload_entries"
    local quotaLease, quotaErr = QuotaManager.acquire(target.quotaState, quotaKind, 1)
    if not quotaLease then
        IPC.metrics.dropped = IPC.metrics.dropped + 1
        return false, quotaErr or "Mailbox message quota exceeded"
    end

    local payloadQuotaLease
    if (payloadBytes or 0) > 0 then
        payloadQuotaLease, quotaErr = QuotaManager.acquire(
            target.quotaState, byteQuotaKind, payloadBytes)
        if not payloadQuotaLease then
            QuotaManager.release(quotaLease)
            IPC.metrics.dropped = IPC.metrics.dropped + 1
            return false, quotaErr or "Mailbox payload byte quota exceeded"
        end
    end

    local payloadEntriesLease
    if (payloadEntries or 0) > 0 then
        payloadEntriesLease, quotaErr = QuotaManager.acquire(
            target.quotaState, entryQuotaKind, payloadEntries)
        if not payloadEntriesLease then
            if payloadQuotaLease then QuotaManager.release(payloadQuotaLease) end
            QuotaManager.release(quotaLease)
            IPC.metrics.dropped = IPC.metrics.dropped + 1
            return false, quotaErr or "Mailbox payload entry quota exceeded"
        end
    end

    local message = {
        id = IPC.nextMessageId,
        from = fromPid,
        topic = topic,
        payload = copiedPayload,
        time = uptime(),
        payloadBytes = payloadBytes or 0,
        payloadEntries = payloadEntries or 0,
        quotaLease = quotaLease,
        payloadQuotaLease = payloadQuotaLease,
        payloadEntriesLease = payloadEntriesLease,
        metricsAccounted = false,
    }
    IPC.nextMessageId = IPC.nextMessageId + 1
    target.mailbox[#target.mailbox + 1] = message

    -- A message must not be reported as delivered if the target cannot be
    -- queued for an IPC wakeup. Roll back the appended message and all quota
    -- leases; a later poll must never observe a message whose sender saw failure.
    if target.state == "waiting" then
        local wakeOk, wakeErr = enqueueInternal("__ipc__", targetPid)
        if not wakeOk then
            table.remove(target.mailbox, #target.mailbox)
            releaseIpcMessageQuota(message)
            IPC.metrics.dropped = IPC.metrics.dropped + 1
            IPC.metrics.wakeupFailures = IPC.metrics.wakeupFailures + 1
            return false, wakeErr or "Target process wakeup queue is full"
        end
    end

    IPC.metrics.delivered = IPC.metrics.delivered + 1
    IPC.metrics.payloadBytes = IPC.metrics.payloadBytes + message.payloadBytes
    IPC.metrics.payloadEntries = IPC.metrics.payloadEntries + message.payloadEntries
    IPC.metrics.mailboxPayloadBytes = IPC.metrics.mailboxPayloadBytes + message.payloadBytes
    IPC.metrics.mailboxPayloadEntries = IPC.metrics.mailboxPayloadEntries + message.payloadEntries
    message.metricsAccounted = true
    if IPC.metrics.mailboxPayloadBytes > IPC.metrics.mailboxPayloadHighWater then
        IPC.metrics.mailboxPayloadHighWater = IPC.metrics.mailboxPayloadBytes
    end
    if IPC.metrics.mailboxPayloadEntries > IPC.metrics.mailboxPayloadEntriesHighWater then
        IPC.metrics.mailboxPayloadEntriesHighWater = IPC.metrics.mailboxPayloadEntries
    end
    if #target.mailbox > IPC.metrics.mailboxHighWater then
        IPC.metrics.mailboxHighWater = #target.mailbox
    end
    return true
end

local function ipcPublish(fromPid, topic, payload)
    local subs = IPC.subs[topic]
    if not subs then return 0, 0 end
    local targets = {}
    for pid in pairs(subs) do targets[#targets + 1] = pid end
    table.sort(targets)
    local delivered, dropped = 0, 0
    for i = 1, #targets do
        local ok = ipcDeliver(targets[i], fromPid, topic, payload)
        if ok then delivered = delivered + 1 else dropped = dropped + 1 end
    end
    return delivered, dropped
end

-- =========================================================================
-- 6. Kernel Mutex (SIGSTOP-safe)
-- =========================================================================
local function releaseLockInternal(name, ownerPid)
    local lk = LOCKS.table[name]
    if not lk or lk.owner ~= ownerPid then return false, "Lock not held by caller" end

    local ownerProc = SCHED.procs[ownerPid]
    if ownerProc then ownerProc.locks[name] = nil end
    if lk.ownerLease then
        local released, releaseErr = QuotaManager.release(lk.ownerLease)
        lk.ownerLease = nil
        if not released then
            klog("WARN", "LOCK", string.format(
                "PID %d lock quota release failed for '%s': %s",
                ownerPid, name, tostring(releaseErr)))
        end
    end

    local i = 1
    while i <= #lk.waiters do
        local nextPid = lk.waiters[i]
        local np = SCHED.procs[nextPid]
        if not np or np.state == "dead" then
            table.remove(lk.waiters, i)
            if np and np.waitingLockLease then
                QuotaManager.release(np.waitingLockLease)
                np.waitingLockLease = nil
            end
        elseif np.state ~= "stopped" then
            local waiterLease = np.waitingLockLease
            if not waiterLease or not waiterLease.active then
                table.remove(lk.waiters, i)
                np.waitingLock = nil
                np.waitingLockLease = nil
                klog("WARN", "LOCK", string.format(
                    "Discarded waiter PID %d without an active quota lease for '%s'",
                    nextPid, name))
            else
                table.remove(lk.waiters, i)
                lk.owner = nextPid
                lk.ownerLease = waiterLease
                np.locks[name] = waiterLease
                np.waitingLock = nil
                np.waitingLockLease = nil
                enqueueInternal("__lock__", nextPid)
                return true
            end
        else
            -- SIGSTOP keeps the waiter and its quota reservation until SIGCONT.
            i = i + 1
        end
    end

    if #lk.waiters == 0 then
        LOCKS.table[name] = nil
    else
        lk.owner = nil
    end
    return true
end

-- =========================================================================
-- 7. Process-owned resources (timers and VFS handles)
-- =========================================================================
local TIMER_OWNERS = {}
local HOST_EVENT_OWNERS = {
    http_check = {},
    http_request = {},
    websocket = {},
    turtle_response = {},
}

local function startTrackedTimer(proc, seconds)
    local duration = tonumber(seconds)
    if not duration or duration < 0 or duration ~= duration
        or duration == math.huge or duration == -math.huge then
        error("Invalid timer duration", 3)
    end

    local quotaLease, quotaErr = QuotaManager.acquire(proc.quotaState, "timers", 1)
    if not quotaLease then
        error("Resource quota exceeded: " .. tostring(quotaErr), 3)
    end

    local timerOk, tid = pcall(host.os.startTimer, duration)
    if not timerOk or type(tid) ~= "number" then
        QuotaManager.release(quotaLease)
        error("Cannot start host timer: " .. tostring(tid), 3)
    end
    if TIMER_OWNERS[tid] then
        -- Never cancel a duplicate identifier here: cancellation could destroy
        -- the timer already owned by another process. Release only our quota.
        QuotaManager.release(quotaLease)
        error("Host timer identifier is already owned", 3)
    end
    local record = {
        id = tid,
        resourceId = nil,
        fired = false,
        wakeQueued = false,
    }
    local resourceId, registerErr = ResourceManager.register(
        proc.resources, "timer", function(reason)
            proc.timers[tid] = nil
            local owner = TIMER_OWNERS[tid]
            if owner and owner.record == record then TIMER_OWNERS[tid] = nil end
            local cancelOk, cancelErr = true, nil
            if reason ~= "timer fired" then
                local ok, result, detail = pcall(host.os.cancelTimer, tid)
                if not ok then
                    cancelOk, cancelErr = false, tostring(result)
                elseif result == false then
                    cancelOk, cancelErr = false, tostring(detail or "Host refused to cancel timer")
                end
            end
            local quotaReleased, quotaReleaseErr = QuotaManager.release(quotaLease)
            if not cancelOk then return false, cancelErr end
            if not quotaReleased then return false, tostring(quotaReleaseErr) end
            return true
        end, "timer:" .. tostring(tid))

    if not resourceId then
        pcall(host.os.cancelTimer, tid)
        QuotaManager.release(quotaLease)
        error("Cannot register timer resource: " .. tostring(registerErr), 3)
    end
    record.resourceId = resourceId
    proc.timers[tid] = record
    TIMER_OWNERS[tid] = { proc = proc, record = record }
    return tid
end

local function releaseTrackedTimer(proc, tid, reason)
    local record = proc and proc.timers and proc.timers[tid]
    if not record then return false end
    return ResourceManager.release(proc.resources, record.resourceId, reason or "timer cancelled")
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
    if not proc or proc.state ~= "waiting" or not processMatchesExternalFilter(proc, "timer") then
        return
    end
    -- The host timer event is the source of truth for expiration. Do not
    -- infer expiration from wall-clock deadlines: UTC can jump and timer
    -- scheduling may be quantized differently from os.epoch().
    for timerId, record in pairs(proc.timers) do
        if record.fired and not record.wakeQueued then
            record.wakeQueued = true
            local event = { n = 2, "timer", timerId }
            local ok, err = queueWakeup(proc, { internal = false, event = event })
            if not ok then
                record.wakeQueued = false
                klog("WARN", "RESOURCE", "Could not queue expired timer "
                    .. tostring(timerId) .. ": " .. tostring(err))
            end
        end
    end
end

local function trackVfsHandle(proc, rawHandle, path)
    if type(rawHandle) ~= "table" then
        return nil, "Host filesystem returned an invalid file handle"
    end
    local closeLookupOk, rawClose = pcall(function() return rawHandle.close end)
    if not closeLookupOk or type(rawClose) ~= "function" then
        return nil, "Host filesystem handle is missing close()"
    end

    local quotaLease, quotaErr = QuotaManager.acquire(proc.quotaState, "file_handles", 1)
    if not quotaLease then
        local function retryUnaccountedClose()
            local closeOk, closeResult, closeDetail = pcall(rawClose)
            if not closeOk then return false, tostring(closeResult) end
            if closeResult == false then
                return false, tostring(closeDetail or "Host refused to close file handle")
            end
            return true
        end
        local closeOk, closeResult, closeDetail = pcall(rawClose)
        if not closeOk or closeResult == false then
            local closeErr = tostring(closeOk and (closeDetail or "Host refused to close file handle") or closeResult)
            local orphanId, orphanErr = ResourceManager.registerOrphan(
                "file_handle", retryUnaccountedClose, path, proc)
            klog("ERROR", "RESOURCE", "Unaccounted file handle cleanup failed for PID "
                .. tostring(proc.pid) .. " (" .. tostring(path) .. "): " .. closeErr
                .. (orphanId and ("; orphan=" .. tostring(orphanId)) or "")
                .. (orphanErr and ("; orphan registration failed: " .. tostring(orphanErr)) or ""))
            return nil, "Resource quota exceeded: " .. tostring(quotaErr)
                .. "; handle close failed: " .. closeErr
        end
        return nil, "Resource quota exceeded: " .. tostring(quotaErr)
    end

    -- trackHandle owns the lease through its onClosed callback. If registry
    -- registration fails, it closes the raw handle or transfers the complete
    -- close-and-release callback to the kernel orphan registry. Do not release
    -- the lease here: doing so would undercount a handle whose close failed.
    local tracked, trackErr = ResourceManager.trackHandle(
        proc.resources, rawHandle, path, function()
            return QuotaManager.release(quotaLease)
        end)
    if not tracked then
        return nil, trackErr
    end
    return tracked
end

reserveHostEvent = function(proc, family, label)
    if type(proc) ~= "table" or proc.state == "dead" then
        return nil, "Invalid event owner"
    end
    local familyOwners = HOST_EVENT_OWNERS[family]
    if type(familyOwners) ~= "table" then
        return nil, "Unsupported host event ownership family"
    end
    local quotaLease, quotaErr = QuotaManager.acquire(
        proc.quotaState, "pending_host_events", 1)
    if not quotaLease then
        return nil, "Resource quota exceeded: " .. tostring(quotaErr)
    end

    local record = {
        proc = proc,
        family = family,
        key = nil,
        label = tostring(label or family),
        active = true,
        resourceId = nil,
        handle = nil,
        handleClosed = false,
    }
    local resourceId, registerErr = ResourceManager.register(
        proc.resources, "host_event", function()
            if record.key ~= nil and familyOwners[record.key] == record then
                familyOwners[record.key] = nil
            end
            record.active = false
            if record.handle and not record.handleClosed then
                local closeOk, closeResult, closeDetail = pcall(function()
                    return record.handle.close()
                end)
                if not closeOk or closeResult == false then
                    return false, "Owned host handle close failed: "
                        .. tostring(closeOk and closeDetail or closeResult)
                end
                record.handleClosed = true
                record.handle = nil
            end
            local released, releaseErr = QuotaManager.release(quotaLease)
            if not released then return false, tostring(releaseErr) end
            return true
        end, record.label)
    if not resourceId then
        QuotaManager.release(quotaLease)
        return nil, registerErr
    end
    record.resourceId = resourceId
    return record
end

bindHostEvent = function(record, key)
    if type(record) ~= "table" or not record.active then
        return false, "Invalid pending host event reservation"
    end
    if type(key) ~= "string" and type(key) ~= "number" then
        return false, "Invalid host event ownership key"
    end
    local familyOwners = HOST_EVENT_OWNERS[record.family]
    if not familyOwners then return false, "Unsupported host event ownership family" end
    local existing = familyOwners[key]
    if existing and existing.active then
        return false, "An operation for this host event key is already active"
    end
    record.key = key
    familyOwners[key] = record
    return true
end

claimHostEvent = function(proc, family, key, label)
    local record, reserveErr = reserveHostEvent(proc, family, label)
    if not record then return nil, reserveErr end
    local bound, bindErr = bindHostEvent(record, key)
    if not bound then
        releaseHostEvent(record, "host event ownership key rejected")
        return nil, bindErr
    end
    return record
end

releaseHostEvent = function(record, reason)
    if type(record) ~= "table" or not record.resourceId then return false end
    return ResourceManager.release(record.proc.resources, record.resourceId,
        reason or "host event completed")
end

local function wrapOwnedWebsocket(record, rawHandle)
    if type(rawHandle) ~= "table" then
        return nil, "Invalid websocket response handle"
    end
    local closeOk, rawClose = pcall(function() return rawHandle.close end)
    if not closeOk or type(rawClose) ~= "function" then
        return nil, "Websocket handle is missing close()"
    end

    record.handle = rawHandle
    record.handleClosed = false
    local proxy = {}
    local methods = {}
    local function close()
        if record.handleClosed then return true end
        local ok, result, detail = pcall(rawClose)
        if not ok or result == false then
            return false, tostring(ok and detail or result)
        end
        record.handleClosed = true
        record.handle = nil
        local released, releaseErr = releaseHostEvent(record, "websocket closed by owner")
        if not released then return false, tostring(releaseErr) end
        return true
    end

    setmetatable(proxy, {
        __index = function(_, key)
            if key == "close" then return close end
            if methods[key] then return methods[key] end
            local ok, member = pcall(function() return rawHandle[key] end)
            if not ok then error(member, 2) end
            if type(member) ~= "function" then return member end
            local wrapped = function(...)
                if record.handleClosed then error("Attempt to use a closed websocket", 2) end
                local args = table.pack(...)
                if args.n > 0 and args[1] == proxy then
                    for i = 1, args.n - 1 do args[i] = args[i + 1] end
                    args[args.n] = nil
                    args.n = args.n - 1
                end
                return member(table.unpack(args, 1, args.n))
            end
            methods[key] = wrapped
            return wrapped
        end,
        __newindex = function() error("Websocket handles are not assignable", 2) end,
        __metatable = false,
    })
    return proxy
end

local function closeUnclaimedEventHandles(event)
    if type(event) ~= "table" then return end
    local candidate
    if event[1] == "http_success" then
        candidate = event[3]
    elseif event[1] == "http_failure" then
        candidate = event[4]
    elseif event[1] == "websocket_success" then
        candidate = event[3]
    end
    if type(candidate) == "table" then
        local ok, closeMethod = pcall(function() return candidate.close end)
        if ok and type(closeMethod) == "function" then pcall(closeMethod) end
    end
end

local function routeOwnedHostEvent(event, rule)
    local familyOwners = HOST_EVENT_OWNERS[rule.family]
    local key = event[rule.keyIndex or 2]
    local record = familyOwners and familyOwners[key] or nil
    if not record or not record.active then
        closeUnclaimedEventHandles(event)
        return
    end

    local proc = record.proc
    if not proc or SCHED.procs[proc.pid] ~= proc then
        closeUnclaimedEventHandles(event)
        releaseHostEvent(record, "host event owner exited")
        return
    end
    if proc.state ~= "waiting" or not processMatchesExternalFilter(proc, event[1]) then
        if event[1] == "websocket_message" then
            -- Like filtered CraftOS event queues, a message may be discarded
            -- while the owner waits for another event. Keep the connection
            -- ownership alive for subsequent websocket events.
            return
        end
        closeUnclaimedEventHandles(event)
        if event[1] == "websocket_closed" then
            record.handleClosed = true
            record.handle = nil
        end
        releaseHostEvent(record, "host event had no matching waiter")
        return
    end

    if event[1] == "http_success" and type(event[3]) == "table" then
        local response, responseErr = trackVfsHandle(proc, event[3], "http:" .. tostring(key))
        if response then
            event[3] = response
        else
            event = { n = 3, "http_failure", key, tostring(responseErr) }
        end
    elseif event[1] == "http_failure" and type(event[4]) == "table" then
        local response, responseErr = trackVfsHandle(proc, event[4], "http-error:" .. tostring(key))
        if response then
            event[4] = response
        else
            event[4] = nil
            event.n = 3
        end
    elseif event[1] == "websocket_success" then
        local websocket, websocketErr = wrapOwnedWebsocket(record, event[3])
        if not websocket then
            event = { n = 3, "websocket_failure", key, tostring(websocketErr) }
        else
            event[3] = websocket
        end
    end

    if not processMatchesExternalFilter(proc, event[1]) then
        closeUnclaimedEventHandles(event)
        releaseHostEvent(record, "host event did not match waiting filter")
        return
    end

    local queued, queueErr = queueWakeup(proc, { internal = false, event = event })
    if not queued then
        closeUnclaimedEventHandles(event)
        releaseHostEvent(record, "host event could not be queued")
        klog("WARN", "EVENT", "Could not deliver owned event to PID "
            .. tostring(proc.pid) .. ": " .. tostring(queueErr))
        return
    end

    if event[1] == "websocket_success" or event[1] == "websocket_message" then
        return
    end
    if event[1] == "websocket_closed" then
        record.handleClosed = true
        record.handle = nil
    end
    releaseHostEvent(record, "host event completed")
end

-- =========================================================================
-- 8. Kernel Pipes Refcounted (Cursor O(1) + Backpressure + EPIPE + 64KB Cap)
-- =========================================================================
local function pipeAvailable(pipe)
    return math.max(0, #pipe.data - pipe.readPos + 1)
end

local function releasePipeBytes(pipe, amount)
    local remaining = math.max(0, math.floor(tonumber(amount) or 0))
    while remaining > 0 and pipe.bufferSegmentHead <= pipe.bufferSegmentTail do
        local segment = pipe.bufferSegments[pipe.bufferSegmentHead]
        local take = math.min(remaining, segment.length)
        segment.length = segment.length - take
        remaining = remaining - take
        pipe.bufferedBytes = math.max(0, pipe.bufferedBytes - take)
        local resizeOk, resizeErr = QuotaManager.resize(segment.lease, segment.length)
        if not resizeOk then
            klog("ERROR", "QUOTA", "Pipe buffer quota release failed: " .. tostring(resizeErr))
        end
        if segment.length == 0 then
            pipe.bufferSegments[pipe.bufferSegmentHead] = nil
            pipe.bufferSegmentHead = pipe.bufferSegmentHead + 1
        end
    end
    if pipe.bufferSegmentHead > pipe.bufferSegmentTail then
        pipe.bufferSegments = {}
        pipe.bufferSegmentHead = 1
        pipe.bufferSegmentTail = 0
    end
end

local function compactPipe(pipe)
    if pipe.readPos > #pipe.data then
        pipe.data = ""
        pipe.readPos = 1
    elseif (pipe.readPos > 4096 and pipe.readPos > (#pipe.data / 2))
        or (#pipe.data > PIPE_MAX_BYTES and pipe.readPos > 1)
    then
        pipe.data = pipe.data:sub(pipe.readPos)
        pipe.readPos = 1
    end
end

local function wakePipeWaiters(pipe)
    for pid in pairs(pipe.waiters) do
        local p = SCHED.procs[pid]
        if not p or p.state == "dead" then
            pipe.waiters[pid] = nil
        elseif p.state == "waiting" then
            pipe.waiters[pid] = nil
            enqueueInternal("__pipe__", pid)
        end
    end
end

local function wakePipeWriteWaiters(pipe)
    for pid in pairs(pipe.writeWaiters) do
        local p = SCHED.procs[pid]
        if not p or p.state == "dead" then
            pipe.writeWaiters[pid] = nil
        elseif p.state == "waiting" then
            pipe.writeWaiters[pid] = nil
            enqueueInternal("__pipe_write__", pid)
        end
    end
end

local function maybeFinalizePipe(pipe)
    if pipe and pipe.writers == 0 and pipe.readers == 0 and not pipe.quotaReleased then
        if pipe.bufferedBytes > 0 then releasePipeBytes(pipe, pipe.bufferedBytes) end
        pipe.quotaReleased = true
        if pipe.globalPipeQuota then
            QuotaManager.release(pipe.globalPipeQuota)
            pipe.globalPipeQuota = nil
        end
        if pipe.ownerResourceId and pipe.ownerProc and pipe.ownerProc.resources then
            ResourceManager.release(pipe.ownerProc.resources, pipe.ownerResourceId, "pipe closed")
            pipe.ownerResourceId = nil
        end
        PIPES.valid[pipe] = nil
    end
end

local function closePipeWriteRef(pipe, proc)
    if not pipe or not proc then return end
    local refs = proc.writePipes[pipe] or 0
    if refs <= 0 then return end
    proc.writePipes[pipe] = (refs > 1) and (refs - 1) or nil
    pipe.writers = math.max(0, pipe.writers - 1)
    if pipe.writers == 0 and not pipe.closed then
        pipe.closed = true
        wakePipeWaiters(pipe)
        wakePipeWriteWaiters(pipe)
    end
    maybeFinalizePipe(pipe)
end

local function closePipeReadRef(pipe, proc)
    if not pipe or not proc then return end
    local refs = proc.readPipes[pipe] or 0
    if refs <= 0 then return end
    proc.readPipes[pipe] = (refs > 1) and (refs - 1) or nil
    pipe.readers = math.max(0, pipe.readers - 1)
    if pipe.readers == 0 and not pipe.broken then
        pipe.broken = true
        releasePipeBytes(pipe, pipeAvailable(pipe))
        pipe.data = "" -- release buffered RAM immediately when no readers remain
        pipe.readPos = 1
        wakePipeWaiters(pipe)
        wakePipeWriteWaiters(pipe)
    end
    maybeFinalizePipe(pipe)
end

local function createPipe(ownerProc)
    local localPipeQuota, localQuotaErr = QuotaManager.acquireLocal(ownerProc.quotaState, "pipes", 1)
    if not localPipeQuota then return nil, localQuotaErr end
    local globalPipeQuota, globalQuotaErr = QuotaManager.acquireGlobal("pipes", 1)
    if not globalPipeQuota then
        QuotaManager.release(localPipeQuota)
        return nil, globalQuotaErr
    end

    local pipe = {
        id = PIPES.nextId,
        data = "",
        readPos = 1,
        writers = 1,
        readers = 1,
        closed = false,
        broken = false,
        waiters = {},
        writeWaiters = {},
        ownerProc = ownerProc,
        globalPipeQuota = globalPipeQuota,
        bufferSegments = {},
        bufferSegmentHead = 1,
        bufferSegmentTail = 0,
        bufferedBytes = 0,
        quotaReleased = false,
    }
    local ownerResourceId, ownerResourceErr = ResourceManager.register(
        ownerProc.resources, "pipe_quota", function()
            return QuotaManager.release(localPipeQuota)
        end, "pipe:" .. tostring(PIPES.nextId))
    if not ownerResourceId then
        QuotaManager.release(globalPipeQuota)
        QuotaManager.release(localPipeQuota)
        return nil, ownerResourceErr
    end
    pipe.ownerResourceId = ownerResourceId

    PIPES.nextId = PIPES.nextId + 1
    PIPES.valid[pipe] = true
    ownerProc.writePipes[pipe] = (ownerProc.writePipes[pipe] or 0) + 1
    ownerProc.readPipes[pipe]  = (ownerProc.readPipes[pipe] or 0) + 1

    local function appendData(str)
        str = tostring(str)
        if pipe.closed or pipe.broken then return false, "Broken pipe" end
        if #str == 0 then return true end

        local caller = currentProc or ownerProc
        local pos = 1
        local len = #str

        while pos <= len do
            if pipe.closed or pipe.broken then return false, "Broken pipe" end
            compactPipe(pipe)
            local free = PIPE_MAX_BYTES - pipeAvailable(pipe)
            if free > 0 then
                local take = math.min(free, len - pos + 1)
                local lastSegment = pipe.bufferSegments[pipe.bufferSegmentTail]
                local quotaOk, quotaErr
                if lastSegment and lastSegment.owner == caller and lastSegment.length > 0 then
                    quotaOk, quotaErr = QuotaManager.resize(lastSegment.lease, lastSegment.length + take)
                    if quotaOk then lastSegment.length = lastSegment.length + take end
                else
                    local lease
                    lease, quotaErr = QuotaManager.acquire(caller.quotaState, "pipe_buffer_bytes", take)
                    quotaOk = lease ~= nil
                    if quotaOk then
                        pipe.bufferSegmentTail = pipe.bufferSegmentTail + 1
                        pipe.bufferSegments[pipe.bufferSegmentTail] = {
                            owner = caller, length = take, lease = lease,
                        }
                    end
                end
                if not quotaOk then
                    local selfReadRefs = (caller and caller.readPipes[pipe]) or 0
                    if pipe.readers <= selfReadRefs then
                        return false, "Pipe buffer resource quota exceeded: " .. tostring(quotaErr)
                    end
                    coroutine.yield("__pipe_write__", pipe)
                else
                    pipe.data = pipe.data .. str:sub(pos, pos + take - 1)
                    pipe.bufferedBytes = pipe.bufferedBytes + take
                    pos = pos + take
                    wakePipeWaiters(pipe)
                end
            else
                -- Backpressure sigur: cedam catre cititor doar daca exista un cititor extern (evita self-deadlock)
                local selfReadRefs = (caller and caller.readPipes[pipe]) or 0
                if pipe.readers <= selfReadRefs then
                    return false, "Pipe buffer full (" .. PIPE_MAX_BYTES .. "B limit)"
                end
                coroutine.yield("__pipe_write__", pipe)
            end
        end
        return true
    end

    local writer = {
        write = function(str) return appendData(tostring(str)) end,
        writeLine = function(str) return appendData(tostring(str or "") .. "\n") end,
        close = function()
            closePipeWriteRef(pipe, currentProc or ownerProc)
            return true
        end,
        isClosed = function() return pipe.closed or pipe.broken end,
    }

    local reader = {
        readLine = function(timeout)
            local caller = currentProc or ownerProc
            local tid = timeout and startTrackedTimer(caller, timeout) or nil
            while true do
                local nl = pipe.data:find("\n", pipe.readPos, true)
                if nl then
                    if tid then releaseTrackedTimer(caller, tid, "timer cancelled") end
                    local consumed = nl + 1 - pipe.readPos
                    local line = pipe.data:sub(pipe.readPos, nl - 1):gsub("\r$", "")
                    pipe.readPos = nl + 1
                    releasePipeBytes(pipe, consumed)
                    compactPipe(pipe)
                    wakePipeWriteWaiters(pipe)
                    return line
                end
                if pipe.closed or pipe.broken then
                    if tid then releaseTrackedTimer(caller, tid, "timer cancelled") end
                    if not pipe.broken and pipeAvailable(pipe) > 0 then
                        local consumed = pipeAvailable(pipe)
                        local rem = pipe.data:sub(pipe.readPos):gsub("\r$", "")
                        pipe.data = ""
                        pipe.readPos = 1
                        releasePipeBytes(pipe, consumed)
                        wakePipeWriteWaiters(pipe)
                        return rem
                    end
                    return nil
                end
                local ev, p1 = coroutine.yield(tid and "__pipe_or_timer__" or "__pipe__", pipe)
                if tid and ev == "timer" and p1 == tid then
                    releaseTrackedTimer(caller, tid, "timer fired")
                    return nil, "timeout"
                end
            end
        end,
        readAll = function()
            local chunks = {}
            while true do
                if pipeAvailable(pipe) > 0 then
                    local consumed = pipeAvailable(pipe)
                    chunks[#chunks + 1] = pipe.data:sub(pipe.readPos)
                    pipe.data = ""
                    pipe.readPos = 1
                    releasePipeBytes(pipe, consumed)
                    wakePipeWriteWaiters(pipe)
                end
                if pipe.closed or pipe.broken then
                    return table.concat(chunks)
                end
                coroutine.yield("__pipe__", pipe)
            end
        end,
        close = function()
            closePipeReadRef(pipe, currentProc or ownerProc)
            return true
        end,
        isClosed = function() return (pipe.closed and pipeAvailable(pipe) == 0) or pipe.broken end,
    }

    PIPES.writerMap[writer] = pipe
    PIPES.readerMap[reader] = pipe
    return reader, writer, pipe
end

-- =========================================================================
-- 8. Curatare Proces & Semnale POSIX (Protectie Completa PID 1)
-- =========================================================================
local function recordExit(p, ok, exitCode, err)
    local cleanup = p.resourceCleanup or {}
    local cleanupKinds = {}
    for kind, count in pairs(cleanup.byKind or {}) do
        cleanupKinds[kind] = count
    end
    local rec = {
        pid = p.pid, ppid = p.ppid, name = p.name,
        ok = ok, code = exitCode, err = err, time = uptime(),
        resourceCleanup = {
            attempted = cleanup.attempted or 0,
            released = cleanup.released or 0,
            failed = cleanup.failed or 0,
            remaining = cleanup.remaining or 0,
            byKind = cleanupKinds,
            quotaBefore = shallowCopy(cleanup.quotaBefore or {}),
            quotaRemaining = shallowCopy(cleanup.quotaRemaining or {}),
            quotaLeasesRemaining = cleanup.quotaLeasesRemaining or 0,
        },
    }
    SCHED.exitHistory[p.pid] = rec
    SCHED.exitOrder[#SCHED.exitOrder + 1] = p.pid
    while #SCHED.exitOrder > ZOMBIE_MAX do
        local oldPid = table.remove(SCHED.exitOrder, 1)
        SCHED.exitHistory[oldPid] = nil
    end
end

local function cleanupProcess(p, ok, err, exitCode)
    if p.state == "dead" then return end
    p.state = "dead"
    exitCode = exitCode or (ok and 0 or 1)
    p.exitOk = ok
    p.exitCode = exitCode
    p.exitErr = err
    ReadyQueue.cancel(p.pid)
    p.readyQueued = false
    p.readySince = nil
    p.pendingWakeups = {}
    p.queuedInternal = {}

    for i = #p.mailbox, 1, -1 do ipcRemoveMailbox(p, i) end
    p.mailbox = {}

    local resourcesBeforeCleanup = ResourceManager.snapshot(p.resources)
    local quotaBeforeCleanup = QuotaManager.snapshot(p.quotaState)
    local releasedResources, failedResources, failedResourcesByKind =
        ResourceManager.releaseAll(p.resources, "process exit")
    local resourcesAfterCleanup = ResourceManager.counts(p.resources)
    p.resourceCleanup = {
        attempted = resourcesBeforeCleanup.total,
        released = releasedResources,
        failed = failedResources,
        orphaned = failedResources,
        remaining = resourcesAfterCleanup.total,
        byKind = resourcesBeforeCleanup.byKind,
        quotaBefore = quotaBeforeCleanup.usage,
        quotaRemaining = QuotaManager.snapshot(p.quotaState).usage,
    }
    if failedResources > 0 then
        klog("WARN", "RESOURCE", string.format(
            "PID %d (%s): released %d resources, %d cleanup failures",
            p.pid, p.name, releasedResources, failedResources))
    end

    if p.waitingPipe then
        p.waitingPipe.waiters[p.pid] = nil
        p.waitingPipe = nil
    end

    if p.waitingPipeWrite then
        p.waitingPipeWrite.writeWaiters[p.pid] = nil
        p.waitingPipeWrite = nil
    end

    if p.waitingLock then
        local waitingName = p.waitingLock
        local lk = LOCKS.table[waitingName]
        if lk then
            for i = #lk.waiters, 1, -1 do
                if lk.waiters[i] == p.pid then
                    table.remove(lk.waiters, i)
                    break
                end
            end
            if lk.owner == nil and #lk.waiters == 0 then
                LOCKS.table[waitingName] = nil
            end
        end
        p.waitingLock = nil
        if p.waitingLockLease then
            QuotaManager.release(p.waitingLockLease)
            p.waitingLockLease = nil
        end
    end

    for topic, lease in pairs(p.subs) do
        if IPC.subs[topic] then
            IPC.subs[topic][p.pid] = nil
            if next(IPC.subs[topic]) == nil then IPC.subs[topic] = nil end
        end
        if lease then QuotaManager.release(lease) end
    end
    p.subs = {}

    for reqId, req in pairs(IPC.pendingRpc) do
        if req.from == p.pid or req.to == p.pid then
            if req.to == p.pid and req.from ~= p.pid and SCHED.procs[req.from] then
                ipcDeliver(req.from, 0, "__rpc_res__", {
                    id = reqId, ok = false, result = "RPC target process exited",
                })
            end
            if req.quotaLease then QuotaManager.release(req.quotaLease) end
            IPC.pendingRpc[reqId] = nil
        end
    end

    local heldLocks = {}
    for lkName in pairs(p.locks) do heldLocks[#heldLocks + 1] = lkName end
    for i = 1, #heldLocks do releaseLockInternal(heldLocks[i], p.pid) end

    for devName, owner in pairs(HAL.claims) do
        if owner == p.pid then
            HAL.claims[devName] = nil
            klog("INFO", "HAL", "Auto-released claim on " .. devName .. " (PID " .. p.pid .. ")")
            ipcPublish(0, "hal.released", { name = devName, owner = p.pid, reason = "process_exit" })
        end
    end

    local ownedWrite = {}
    for pipe, refs in pairs(p.writePipes) do ownedWrite[#ownedWrite + 1] = { pipe = pipe, refs = refs } end
    for i = 1, #ownedWrite do
        for _ = 1, ownedWrite[i].refs do closePipeWriteRef(ownedWrite[i].pipe, p) end
    end

    local ownedRead = {}
    for pipe, refs in pairs(p.readPipes) do ownedRead[#ownedRead + 1] = { pipe = pipe, refs = refs } end
    for i = 1, #ownedRead do
        for _ = 1, ownedRead[i].refs do closePipeReadRef(ownedRead[i].pipe, p) end
    end

    for svcName, entry in pairs(IPC.registry) do
        if entry.owner == p.pid then
            IPC.registry[svcName] = nil
            if entry.quotaLease then QuotaManager.release(entry.quotaLease) end
        end
    end

    -- Most local quota leases correspond to process-scoped resources and
    -- should be empty after the normal cleanup paths. Buffered pipe segments
    -- are preserved until their remaining bytes are consumed by readers.
    QuotaManager.releaseAllLocal(p.quotaState,
        quotaKindsForFailedResources(failedResourcesByKind))
    local quotaRemaining = QuotaManager.snapshot(p.quotaState)
    if quotaRemaining.totalLeases > 0 then
        klog("WARN", "QUOTA", string.format(
            "PID %d retains %d deferred quota lease(s) after exit (pipe bytes may remain)",
            p.pid, quotaRemaining.totalLeases))
    end
    p.resourceCleanup.quotaRemaining = quotaRemaining.usage
    p.resourceCleanup.quotaLeasesRemaining = quotaRemaining.totalLeases

    if p.parentQuotaResourceId and p.parentQuotaRegistry then
        ResourceManager.release(p.parentQuotaRegistry, p.parentQuotaResourceId, "child process exit")
        p.parentQuotaResourceId = nil
    end

    if p.waitingOnPid and SCHED.waiters[p.waitingOnPid] then
        SCHED.waiters[p.waitingOnPid][p.pid] = nil
        p.waitingOnPid = nil
    end

    if not ok then
        klog("ERROR", "PROC", string.format("PID %d (%s) exited (%d): %s", p.pid, p.name, exitCode, tostring(err)))
    else
        klog("INFO", "PROC", string.format("PID %d (%s) exited (%d)", p.pid, p.name, exitCode))
    end

    recordExit(p, ok, exitCode, err)

    local wset = SCHED.waiters[p.pid]
    if wset then
        for waiterPid in pairs(wset) do enqueueInternal("__wait__", waiterPid) end
        SCHED.waiters[p.pid] = nil
    end

    ipcPublish(0, "proc.exit", {
        pid = p.pid, ppid = p.ppid, name = p.name,
        ok = ok, code = exitCode, err = err,
    })

    SCHED.procs[p.pid] = nil
    p.entryWrapper = nil
    for i = #SCHED.procOrder, 1, -1 do
        if SCHED.procOrder[i] == p.pid then
            table.remove(SCHED.procOrder, i)
            break
        end
    end
end

local function deliverSignal(target, sig, fromPid)
    if not target or target.state == "dead" then return false, "No such PID" end
    -- PID 1 nu poate fi oprit sau terminat prin semnale din user-space
    if target.pid == 1 and sig ~= SIGNALS.SIGCONT then
        return false, "Cannot signal PID 1"
    end

    local sigName = SIGNAL_NAMES[sig] or ("SIG" .. tostring(sig))

    if sig == SIGNALS.SIGKILL then
        if target == currentProc then
            coroutine.yield("__k_exit__", 128 + sig, "Killed (" .. sigName .. ")")
        end
        cleanupProcess(target, false, "Killed (" .. sigName .. ")", 128 + sig)
        return true
    elseif sig == SIGNALS.SIGSTOP then
        if target.state ~= "stopped" then
            target.prevState = (target.state == "running") and "waiting" or target.state
            target.state = "stopped"
            klog("INFO", "SIG", string.format("PID %d (%s) stopped by PID %d", target.pid, target.name, fromPid))
            if target == currentProc then
                coroutine.yield("__sigstop__")
            end
        end
        return true
    elseif sig == SIGNALS.SIGCONT then
        if target.state == "stopped" then
            target.state = target.prevState or "waiting"
            target.prevState = nil
            klog("INFO", "SIG", string.format("PID %d (%s) resumed by PID %d", target.pid, target.name, fromPid))

            if target.state == "ready" then
                enqueueInternal("__spawn__", target.pid)
            else
                if target.filter == "__sigstop__" then
                    enqueueInternal("__sigstop__", target.pid)
                end
                if #target.mailbox > 0 then
                    enqueueInternal("__ipc__", target.pid)
                end
                if target.waitingOnPid and (SCHED.exitHistory[target.waitingOnPid] or not SCHED.procs[target.waitingOnPid]) then
                    enqueueInternal("__wait__", target.pid)
                end
                if target.waitingPipe then
                    local pipe = target.waitingPipe
                    if pipeAvailable(pipe) > 0 or pipe.closed or pipe.broken then
                        enqueueInternal("__pipe__", target.pid)
                    end
                end
                if target.waitingPipeWrite then
                    local pipe = target.waitingPipeWrite
                    if pipeAvailable(pipe) < PIPE_MAX_BYTES or pipe.closed or pipe.broken then
                        enqueueInternal("__pipe_write__", target.pid)
                    end
                end
                if target.waitingLock then
                    local lkName = target.waitingLock
                    local lk = LOCKS.table[lkName]
                    if lk and lk.owner == nil then
                        local waiterIndex = nil
                        for i = 1, #lk.waiters do
                            if lk.waiters[i] == target.pid then
                                waiterIndex = i
                                break
                            end
                        end
                        local waiterLease = target.waitingLockLease
                        if waiterIndex and waiterLease and waiterLease.active then
                            table.remove(lk.waiters, waiterIndex)
                            lk.owner = target.pid
                            lk.ownerLease = waiterLease
                            target.locks[lkName] = waiterLease
                            target.waitingLock = nil
                            target.waitingLockLease = nil
                            enqueueInternal("__lock__", target.pid)
                        elseif waiterIndex then
                            table.remove(lk.waiters, waiterIndex)
                            target.waitingLock = nil
                            target.waitingLockLease = nil
                            klog("WARN", "LOCK", string.format(
                                "Cannot resume PID %d on '%s': lock quota lease is missing",
                                target.pid, lkName))
                        end
                    end
                end
                -- Timers continue while stopped; re-queue expired timers only
                -- once the resumed process is waiting for timer events again.
                queueExpiredProcessTimers(target)
            end
        end
        return true
    elseif sig == SIGNALS.SIGINT or sig == SIGNALS.SIGTERM then
        if target.traps[sig] then
            ipcDeliver(target.pid, fromPid, "proc.signal", { signal = sig, name = sigName, from = fromPid })
            return true
        else
            if target == currentProc then
                coroutine.yield("__k_exit__", 128 + sig, "Terminated by " .. sigName)
            end
            cleanupProcess(target, false, "Terminated by " .. sigName, 128 + sig)
            return true
        end
    end

    return false, "Unsupported signal: " .. tostring(sig)
end

-- =========================================================================
-- 9. Executie Corutina (Hardened Ring 0 + CPU Accounting + Watchdog)
-- =========================================================================
local function resumeProcess(p, ...)
    if not p or p.state == "dead" or p.state == "stopped" then return end

    if p.readySince then
        local waitMs = math.max(0, (uptime() - p.readySince) * 1000)
        p.lastReadyWaitMs = waitMs
        p.totalReadyWaitMs = (p.totalReadyWaitMs or 0) + waitMs
        if waitMs > (p.maxReadyWaitMs or 0) then p.maxReadyWaitMs = waitMs end
        SCHED.totalReadyWaitMs = SCHED.totalReadyWaitMs + waitMs
        if waitMs > SCHED.maxReadyWaitMs then SCHED.maxReadyWaitMs = waitMs end
        p.readySince = nil
    end

    -- Curatare automata a oricarui pipe waiter din ciclul anterior (previne leak-uri la timeout)
    if p.waitingPipe then
        p.waitingPipe.waiters[p.pid] = nil
        p.waitingPipe = nil
    end
    if p.waitingPipeWrite then
        p.waitingPipeWrite.writeWaiters[p.pid] = nil
        p.waitingPipeWrite = nil
    end

    p.state = "running"

    local prevProc = currentProc
    currentProc = p
    local t0 = uptime()
    local ok, res, extra, extra2 = coroutine.resume(p.co, ...)
    local dt = MonotonicClock.elapsedMs(t0) or 0
    currentProc = prevProc

    p.cpuMs = p.cpuMs + dt
    p.resumes = p.resumes + 1
    p.lastSliceMs = dt
    if dt > p.maxSliceMs then p.maxSliceMs = dt end
    SCHED.totalResumes = SCHED.totalResumes + 1
    SCHED.totalCpuMs = SCHED.totalCpuMs + dt

    if dt >= WATCHDOG_MS then
        local now = uptime()
        if (now - p.lastHogTime) > WATCHDOG_WINDOW then
            p.hogWarnings = 1
        else
            p.hogWarnings = p.hogWarnings + 1
        end
        p.lastHogTime = now
        klog("WARN", "WATCH", string.format("PID %d (%s) slice=%dms (warn #%d)",
            p.pid, p.name, dt, p.hogWarnings))
        if p.priority == PRIORITY.NORMAL and p.hogWarnings >= 3 then
            p.priority = PRIORITY.IDLE
            klog("WARN", "SCHED", string.format("Demoted PID %d (%s) to IDLE", p.pid, p.name))
        end
    end

    if not ok then
        cleanupProcess(p, false, res, 1)
    elseif res == "__k_exit__" then
        local code = tonumber(extra) or 0
        local reason = (type(extra2) == "string") and extra2 or (code == 0 and nil or ("exit " .. code))
        cleanupProcess(p, code == 0, reason, code)
    elseif coroutine.status(p.co) == "dead" then
        local code = (type(res) == "number") and res or 0
        cleanupProcess(p, code == 0, nil, code)
    else
        local wasStopped = (p.state == "stopped")
        if not wasStopped then
            p.state = "waiting"
        end
        p.filter = nil
        p.filterSet = nil

        if res == TIME_SLICE_TOKEN then
            p.filter = "__timeslice__"
            enqueueInternal("__timeslice__", p.pid)
        elseif res == "__pipe__" or res == "__pipe_or_timer__" then
            -- Validam strict ca `extra` este un pipe autentic al kernel-ului (anti-forgery)
            if type(extra) == "table" and PIPES.valid[extra] then
                extra.waiters[p.pid] = true
                p.waitingPipe = extra
                p.filter = res
            else
                cleanupProcess(p, false, "Security violation: forged pipe yield", 1)
                return
            end
        elseif res == "__pipe_write__" then
            if type(extra) == "table" and PIPES.valid[extra] then
                extra.writeWaiters[p.pid] = true
                p.waitingPipeWrite = extra
                p.filter = res
            else
                cleanupProcess(p, false, "Security violation: forged pipe yield", 1)
                return
            end
        elseif type(res) == "table" then
            -- Folosim next() (raw) ca sa nu declansam __pairs in Ring 0 + limita de 64 intrari
            local set = {}
            local k, v = next(res)
            local count = 0
            while k ~= nil and count < 64 do
                if type(k) == "number" and type(v) == "string" then
                    set[v] = true
                elseif type(k) == "string" and v == true then
                    set[k] = true
                end
                count = count + 1
                k, v = next(res, k)
            end
            p.filterSet = set
        elseif type(res) == "string" or res == nil then
            p.filter = res
        else
            cleanupProcess(p, false, "Invalid yield filter type: " .. type(res), 1)
        end
        if p.state == "waiting" then queueExpiredProcessTimers(p) end
    end
end

-- =========================================================================
-- 10. Loader Librarii Partajate (/lib) cu Cache Read-Only
-- =========================================================================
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

    local h, err = vfs.open(target, "r")
    if not h then return nil, "Cannot open " .. target .. ": " .. tostring(err) end
    local src = h.readAll()
    h.close()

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

-- =========================================================================
-- 11. Syscall Builder per Proces
-- =========================================================================
local spawnProcess
local collectIpcDiagnostics
local collectSystemMetrics

local function buildSyscallAPI(proc)
    local function hasCap(cap)
        return CapabilityPolicy.has(proc.caps, cap)
    end
    local function requireCap(cap)
        if not hasCap(cap) then
            error("Permission denied: missing capability '" .. cap .. "'", 3)
        end
    end
    local function hasHalCapForDevice(devName)
        if hasCap("hw") then return true end
        local dev = HAL.devices[devName]
        if dev then
            if dev.category == "display" and hasCap("display") then return true end
            if (dev.category == "modem_wireless" or dev.category == "modem_wired") and hasCap("net") then return true end
        end
        return false
    end

    local sys = {}
    sys.version  = KERNEL_VERSION
    sys.keys     = readonlyView(KEYS)
    sys.signals  = readonlyView(SIGNALS)
    sys.priority = readonlyView(PRIORITY)

    sys.time = {
        uptime = uptime,
        monotonic = uptime,
        epoch  = function(arg) return host.os.epoch(arg or "utc") end,
        clock  = host.os.clock,
        date   = host.os.date,
        diagnostics = MonotonicClock.diagnostics,
    }

    sys.log = {
        info = function(tag, msg) klog("INFO", tag or proc.name, msg) end,
        warn = function(tag, msg) klog("WARN", tag or proc.name, msg) end,
        err  = function(tag, msg) klog("ERROR", tag or proc.name, msg) end,
        read = function()
            requireCap("log_read")
            return shallowCopy(klogBuf)
        end,
    }

    sys.proc = {
        self = function()
            return {
                pid = proc.pid, ppid = proc.ppid, name = proc.name,
                serviceName = proc.serviceName,
                cwd = proc.cwd, tty = proc.tty, priority = proc.priority,
            }
        end,
        watchdogMode = function()
            return proc.watchdogHooked and "instruction-hook" or "cooperative-only"
        end,
        resourceStats = function()
            return ResourceManager.snapshot(proc.resources)
        end,
        quotaStats = function()
            return QuotaManager.snapshot(proc.quotaState)
        end,
        currentPid = function()
            return currentProc and currentProc.pid or proc.pid
        end,
        currentTty = function()
            return currentProc and currentProc.tty or proc.tty
        end,
        isAlive = function(targetPid)
            local target = SCHED.procs[targetPid]
            return target ~= nil and target.state ~= "dead"
        end,
        -- Reveal only whether the active caller owns a direct child. This is
        -- intentionally narrower than proc.list() and is used by TTY
        -- foreground hand-off without granting process-table inspection.
        isDirectChild = function(targetPid, ttyId)
            local caller = currentProc
            if not caller then return false, "No active process context" end
            if type(targetPid) ~= "number" or targetPid % 1 ~= 0 or targetPid < 1 then
                return false, "Invalid child PID"
            end
            if type(ttyId) ~= "number" or ttyId % 1 ~= 0 or ttyId < 1 or ttyId > 4 then
                return false, "Invalid TTY id"
            end
            if caller.tty ~= ttyId then
                return false, "Child TTY does not match caller TTY"
            end
            local target = SCHED.procs[targetPid]
            if not target then return false end
            return target.ppid == caller.pid and target.tty == ttyId
        end,
        hasCap = function(targetPid, cap)
            local target = SCHED.procs[targetPid]
            if not target then return false end
            if not (hasCap("root") or target.pid == proc.pid) then
                return false, "Permission denied"
            end
            return CapabilityPolicy.has(target.caps, cap)
        end,
        getCwd = function() return proc.cwd end,
        setCwd = function(path)
            local resolved = vfs.resolve(path, proc.cwd)
            if not vfs.isDir(resolved) then return false, "Not a directory: " .. resolved end
            proc.cwd = resolved
            return true, resolved
        end,
        exit = function(code)
            coroutine.yield("__k_exit__", tonumber(code) or 0)
        end,
        trap = function(sig, enabled)
            if sig == SIGNALS.SIGKILL or sig == SIGNALS.SIGSTOP then
                return false, "Signal cannot be trapped"
            end
            proc.traps[sig] = enabled and true or nil
            return true
        end,
        signal = function(targetPid, sig)
            local target = SCHED.procs[targetPid]
            if not target then return false, "No such PID" end
            if not (hasCap("signal") or target.ppid == proc.pid or target.pid == proc.pid) then
                return false, "Permission denied"
            end
            return deliverSignal(target, sig, proc.pid)
        end,
        kill = function(targetPid, sig)
            local target = SCHED.procs[targetPid]
            if not target then return false, "No such PID" end
            if not (hasCap("signal") or target.ppid == proc.pid or target.pid == proc.pid) then
                return false, "Permission denied"
            end
            return deliverSignal(target, sig or SIGNALS.SIGKILL, proc.pid)
        end,
        setPriority = function(targetPid, prio)
            local target = SCHED.procs[targetPid]
            if not target then return false, "No such PID" end
            if not (hasCap("root") or target.pid == proc.pid or target.ppid == proc.pid) then
                return false, "Permission denied"
            end
            if prio ~= PRIORITY.REALTIME and prio ~= PRIORITY.NORMAL and prio ~= PRIORITY.IDLE then
                return false, "Invalid priority"
            end
            if prio == PRIORITY.REALTIME and not hasCap("root") then
                return false, "REALTIME requires root capability"
            end
            target.priority = prio
            if target.readyQueued then
                local moved, moveErr = ReadyQueue.reprioritize(target.pid, prio)
                if not moved then
                    klog("WARN", "SCHED", string.format(
                        "Could not reprioritize queued PID %d: %s", target.pid, tostring(moveErr)))
                end
            end
            return true
        end,
        wait = function(targetPid, timeout)
            if type(targetPid) ~= "number" or targetPid < 1 or targetPid % 1 ~= 0 then
                return nil, nil, "Invalid PID"
            end
            local initialRecord = SCHED.exitHistory[targetPid]
            local initialTarget = SCHED.procs[targetPid]
            if not initialRecord and not initialTarget then
                return nil, nil, "No such PID"
            end
            local ownerPid = initialRecord and initialRecord.ppid
                or (initialTarget and initialTarget.ppid)
            if ownerPid ~= proc.pid and not hasCap("proc_inspect") then
                return nil, nil, "Permission denied"
            end

            local function copyCleanupSummary(summary)
                if type(summary) ~= "table" then return nil end
                local byKind = {}
                for kind, count in pairs(summary.byKind or {}) do byKind[kind] = count end
                return {
                    attempted = summary.attempted or 0,
                    released = summary.released or 0,
                    failed = summary.failed or 0,
                    remaining = summary.remaining or 0,
                    byKind = byKind,
                    quotaBefore = shallowCopy(summary.quotaBefore or {}),
                    quotaRemaining = shallowCopy(summary.quotaRemaining or {}),
                    quotaLeasesRemaining = summary.quotaLeasesRemaining or 0,
                }
            end
            local rec = SCHED.exitHistory[targetPid]
            if rec then return rec.ok, rec.code, rec.err, copyCleanupSummary(rec.resourceCleanup) end
            if not SCHED.procs[targetPid] then return nil, nil, "No such PID" end

            SCHED.waiters[targetPid] = SCHED.waiters[targetPid] or {}
            SCHED.waiters[targetPid][proc.pid] = true
            proc.waitingOnPid = targetPid

            local tid = timeout and startTrackedTimer(proc, timeout) or nil
            while true do
                local ev, p1 = coroutine.yield(tid and "__wait_or_timer__" or "__wait__")
                local done = SCHED.exitHistory[targetPid]
                if done then
                    if tid then releaseTrackedTimer(proc, tid, "timer cancelled") end
                    proc.waitingOnPid = nil
                    return done.ok, done.code, done.err, copyCleanupSummary(done.resourceCleanup)
                end
                if not SCHED.procs[targetPid] then
                    if tid then releaseTrackedTimer(proc, tid, "timer cancelled") end
                    proc.waitingOnPid = nil
                    return nil, nil, "Process reaped"
                end
                if tid and ev == "timer" and p1 == tid then
                    if SCHED.waiters[targetPid] then SCHED.waiters[targetPid][proc.pid] = nil end
                    releaseTrackedTimer(proc, tid, "timer fired")
                    proc.waitingOnPid = nil
                    return nil, nil, "timeout"
                end
            end
        end,
        spawn = function(name, target, opts)
            local parentLimits = QuotaManager.snapshot(proc.quotaState).limits
            return spawnProcess(name, target, opts, {
                parent = proc,
                isRoot = hasCap("root"),
                parentLimits = parentLimits,
            })
        end,
        list = function()
            requireCap("proc_inspect")
            local out = {}
            for _, pid in ipairs(SCHED.procOrder) do
                local p = SCHED.procs[pid]
                if p then
                    local readyInfo = ReadyQueue.info(p.pid, uptime())
                    out[#out + 1] = {
                        pid = p.pid, ppid = p.ppid, name = p.name,
                        state = p.readyQueued and "ready" or p.state,
                        readyQueued = p.readyQueued == true,
                        tty = p.tty, cwd = p.cwd,
                        priority = p.priority,
                        prioName = PRIORITY_NAMES[p.priority] or "NORM",
                        cpuMs = p.cpuMs, resumes = p.resumes,
                        maxSliceMs = p.maxSliceMs, hogWarnings = p.hogWarnings,
                        readyWaitMs = readyInfo and (readyInfo.waited * 1000)
                            or (p.lastReadyWaitMs or 0),
                        totalReadyWaitMs = p.totalReadyWaitMs or 0,
                        maxReadyWaitMs = p.maxReadyWaitMs or 0,
                        effectivePriority = readyInfo and readyInfo.effectivePriority or p.priority,
                        resourceCount = p.resources and p.resources.count or 0,
                        resourceTypes = p.resources and ResourceManager.counts(p.resources).byKind or {},
                        quotaUsage = QuotaManager.snapshot(p.quotaState).usage,
                        quotaLimits = QuotaManager.snapshot(p.quotaState).limits,
                    }
                end
            end
            return out
        end,
        sleep = function(seconds)
            local dur = tonumber(seconds) or 0
            local tid = startTrackedTimer(proc, dur)
            while true do
                local ev, id = coroutine.yield("timer")
                if ev == "timer" and id == tid then
                    releaseTrackedTimer(proc, tid, "timer fired")
                    return
                end
            end
        end,
        yield = function(filter)
            return coroutine.yield(filter)
        end,
    }

    sys.io = {
        pipe = function()
            local r, w, pipeOrErr = createPipe(proc)
            if not r then return nil, w end
            return r, w
        end,
        readLine = function(timeout)
            if proc.io.stdin and proc.io.stdin.readLine then
                return proc.io.stdin.readLine(timeout)
            end
            return nil
        end,
        readAll = function()
            if proc.io.stdin and proc.io.stdin.readAll then
                return proc.io.stdin.readAll()
            end
            return ""
        end,
        write = function(str, col)
            if proc.io.stdout and proc.io.stdout.write then
                return proc.io.stdout.write(tostring(str), col)
            end
            return true
        end,
        writeLine = function(str, col)
            if proc.io.stdout and proc.io.stdout.writeLine then
                return proc.io.stdout.writeLine(tostring(str or ""), col)
            end
            return true
        end,
        err = function(str)
            if proc.io.stderr and proc.io.stderr.writeLine then
                return proc.io.stderr.writeLine(tostring(str or ""), "e")
            end
            klog("ERROR", proc.name, str)
            return true
        end,
        closeStdout = function()
            local w = proc.io.stdout
            if not w then return end
            local pipe = PIPES.writerMap[w]
            if pipe then
                closePipeWriteRef(pipe, proc)
            elseif w.close then
                w.close()
            end
        end,
        closeStdin = function()
            local r = proc.io.stdin
            if not r then return end
            local pipe = PIPES.readerMap[r]
            if pipe then
                closePipeReadRef(pipe, proc)
            elseif r.close then
                r.close()
            end
        end,
        isTTY = function()
            return proc.io.stdout and proc.io.stdout.isTTY == true or false
        end,
    }

    sys.ipc = {
        send = function(targetPid, topic, payload)
            local topicOk, topicErr = IpcUtils.validateTopic(topic)
            if not topicOk then return false, topicErr end
            if isReservedIpcTopic(topic) then
                return false, "Reserved kernel IPC topic"
            end
            return ipcDeliver(targetPid, proc.pid, topic, payload)
        end,
        publish = function(topic, payload)
            local topicOk, topicErr = IpcUtils.validateTopic(topic)
            if not topicOk then return 0, topicErr end
            if isReservedIpcTopic(topic) then
                return 0, "Reserved kernel IPC topic"
            end
            return ipcPublish(proc.pid, topic, payload)
        end,
        subscribe = function(topic)
            local topicOk, topicErr = IpcUtils.validateTopic(topic)
            if not topicOk then return false, topicErr end
            if proc.subs[topic] then return true end
            local lease, quotaErr = QuotaManager.acquire(proc.quotaState, "ipc_subscriptions", 1)
            if not lease then return false, quotaErr end
            IPC.subs[topic] = IPC.subs[topic] or {}
            IPC.subs[topic][proc.pid] = true
            proc.subs[topic] = lease
            return true
        end,
        unsubscribe = function(topic)
            local lease = proc.subs[topic]
            if IPC.subs[topic] then
                IPC.subs[topic][proc.pid] = nil
                if next(IPC.subs[topic]) == nil then IPC.subs[topic] = nil end
            end
            proc.subs[topic] = nil
            if lease then QuotaManager.release(lease) end
            return lease ~= nil
        end,
        poll = function(topicFilter)
            if topicFilter ~= nil then
                local ok, err = IpcUtils.validateTopic(topicFilter)
                if not ok then return nil, err end
            end
            if not topicFilter then
                return (#proc.mailbox > 0) and ipcRemoveMailbox(proc, 1) or nil
            end
            for i = 1, #proc.mailbox do
                if proc.mailbox[i].topic == topicFilter then
                    return ipcRemoveMailbox(proc, i)
                end
            end
            return nil
        end,
        recv = function(timeout, topicFilter)
            if topicFilter ~= nil then
                local ok, err = IpcUtils.validateTopic(topicFilter)
                if not ok then return nil, err end
            end
            local function tryPop()
                if not topicFilter then
                    return (#proc.mailbox > 0) and ipcRemoveMailbox(proc, 1) or nil
                end
                for i = 1, #proc.mailbox do
                    if proc.mailbox[i].topic == topicFilter then
                        return ipcRemoveMailbox(proc, i)
                    end
                end
                return nil
            end

            local existing = tryPop()
            if existing then return existing end

            local tid = timeout and startTrackedTimer(proc, timeout) or nil
            while true do
                local ev, p1 = coroutine.yield(tid and "__ipc_or_timer__" or "__ipc__")
                local msg = tryPop()
                if msg then
                    if tid then releaseTrackedTimer(proc, tid, "timer cancelled") end
                    return msg
                end
                if tid and ev == "timer" and p1 == tid then
                    releaseTrackedTimer(proc, tid, "timer fired")
                    return nil, "timeout"
                end
            end
        end,
        call = function(target, method, payload, timeout)
            if type(method) ~= "string" or method == "" or #method > 128 then
                return false, "RPC method must be a non-empty string of at most 128 bytes"
            end
            local targetPid = target
            if type(target) == "string" then
                local entry = IPC.registry[target]
                if not entry then return false, "Unknown service: " .. target end
                targetPid = entry.owner
            end
            if type(targetPid) ~= "number" or not SCHED.procs[targetPid] then
                return false, "Target PID not running"
            end

            local rpcLease, quotaErr = QuotaManager.acquire(proc.quotaState, "pending_rpc", 1)
            if not rpcLease then return false, quotaErr end

            local reqId = IPC.nextRpcId
            IPC.nextRpcId = IPC.nextRpcId + 1

            -- Reserve the timeout before request delivery. If timer quota or
            -- host timer creation fails, the service must not receive an RPC
            -- which the caller cannot track or time out.
            local dur = timeout == nil and 5 or tonumber(timeout)
            if not dur or dur < 0 or dur ~= dur or dur == math.huge or dur == -math.huge then
                QuotaManager.release(rpcLease)
                return false, "Invalid RPC timeout"
            end
            local timerOk, tid = pcall(startTrackedTimer, proc, dur)
            if not timerOk then
                QuotaManager.release(rpcLease)
                return false, "Cannot start RPC timeout: " .. tostring(tid)
            end

            IPC.pendingRpc[reqId] = { from = proc.pid, to = targetPid, quotaLease = rpcLease }
            local delivered, derr = ipcDeliver(targetPid, proc.pid, "__rpc_req__", {
                id = reqId,
                method = method,
                data = payload,
            })
            if not delivered then
                IPC.pendingRpc[reqId] = nil
                QuotaManager.release(rpcLease)
                releaseTrackedTimer(proc, tid, "timer cancelled")
                return false, derr or "RPC delivery failed"
            end

            while true do
                for i = 1, #proc.mailbox do
                    local message = proc.mailbox[i]
                    if message.topic == "__rpc_res__" and message.payload and message.payload.id == reqId then
                        local response = ipcRemoveMailbox(proc, i)
                        releaseTrackedTimer(proc, tid, "timer cancelled")
                        IPC.pendingRpc[reqId] = nil
                        QuotaManager.release(rpcLease)
                        if response.payload.ok then IPC.metrics.rpcCompleted = IPC.metrics.rpcCompleted + 1
                        else IPC.metrics.rpcFailed = IPC.metrics.rpcFailed + 1 end
                        return response.payload.ok, response.payload.result
                    end
                end
                local ev, p1 = coroutine.yield("__ipc_or_timer__")
                if ev == "timer" and p1 == tid then
                    releaseTrackedTimer(proc, tid, "timer fired")
                    IPC.pendingRpc[reqId] = nil
                    QuotaManager.release(rpcLease)
                    IPC.metrics.rpcTimedOut = IPC.metrics.rpcTimedOut + 1
                    return false, "RPC timeout"
                end
            end
        end,
        reply = function(reqMsg, ok, result)
            if not reqMsg or not reqMsg.payload or not reqMsg.from then return false end
            local reqId = reqMsg.payload.id
            local pending = reqId and IPC.pendingRpc[reqId] or nil
            if not pending or pending.to ~= proc.pid or pending.from ~= reqMsg.from then
                return false, "Invalid or expired RPC request"
            end
            local delivered, deliverErr = ipcDeliver(reqMsg.from, proc.pid, "__rpc_res__", {
                id = reqId,
                ok = ok == true,
                result = result,
            })
            if not delivered then return false, deliverErr end
            IPC.pendingRpc[reqId] = nil
            QuotaManager.release(pending.quotaLease)
            -- RPC outcome counters are updated once, when the caller consumes
            -- the response in sys.ipc.call(), not again at server reply time.
            return true
        end,
        stats = function()
            requireCap("monitor_read")
            return collectIpcDiagnostics()
        end,
    }

    sys.lock = {
        acquire = function(name, timeout)
            if type(name) ~= "string" or #name == 0 then
                return false, "Invalid lock name: expected a non-empty string"
            end
            if #name > 64 then
                return false, "Invalid lock name: maximum length is 64 bytes"
            end
            if name:find("%c") then
                return false, "Invalid lock name: control characters are not allowed"
            end

            local duration = nil
            if timeout then
                duration = tonumber(timeout)
                if not duration or duration < 0 or duration ~= duration
                    or duration == math.huge or duration == -math.huge then
                    return false, "Invalid lock timeout"
                end
            end

            local lk = LOCKS.table[name]
            if lk and lk.owner == proc.pid then
                return false, "Lock already held by self"
            end

            local quotaLease, quotaErr = QuotaManager.acquire(proc.quotaState, "locks", 1)
            if not quotaLease then return false, quotaErr or "Lock quota exceeded" end

            if not lk then
                LOCKS.table[name] = {
                    owner = proc.pid,
                    ownerLease = quotaLease,
                    waiters = {},
                }
                proc.locks[name] = quotaLease
                return true
            end
            if lk.owner == nil then
                lk.owner = proc.pid
                lk.ownerLease = quotaLease
                proc.locks[name] = quotaLease
                return true
            end

            local tid = nil
            if duration ~= nil then
                local timerOk, timerResult = pcall(startTrackedTimer, proc, duration)
                if not timerOk then
                    QuotaManager.release(quotaLease)
                    return false, "Cannot start lock timeout: " .. tostring(timerResult)
                end
                tid = timerResult
            end

            lk.waiters[#lk.waiters + 1] = proc.pid
            proc.waitingLock = name
            proc.waitingLockLease = quotaLease
            while true do
                local ev, p1 = coroutine.yield(tid and "__lock_or_timer__" or "__lock__")
                local cur = LOCKS.table[name]
                if cur and cur.owner == proc.pid then
                    if tid then releaseTrackedTimer(proc, tid, "timer cancelled") end
                    proc.waitingLock = nil
                    proc.waitingLockLease = nil
                    return true
                end
                if tid and ev == "timer" and p1 == tid then
                    if cur then
                        for i = #cur.waiters, 1, -1 do
                            if cur.waiters[i] == proc.pid then
                                table.remove(cur.waiters, i)
                                break
                            end
                        end
                        if cur.owner == nil and #cur.waiters == 0 then
                            LOCKS.table[name] = nil
                        end
                    end
                    releaseTrackedTimer(proc, tid, "timer fired")
                    proc.waitingLock = nil
                    if proc.waitingLockLease then
                        QuotaManager.release(proc.waitingLockLease)
                        proc.waitingLockLease = nil
                    end
                    return false, "timeout"
                end
            end
        end,
        release = function(name)
            if type(name) ~= "string" or #name == 0 or #name > 64 or name:find("%c") then
                return false, "Invalid lock name"
            end
            return releaseLockInternal(name, proc.pid)
        end,
        list = function()
            local out = {}
            for name, lk in pairs(LOCKS.table) do
                out[#out + 1] = { name = name, owner = lk.owner, waiting = #lk.waiters }
            end
            table.sort(out, function(a, b) return a.name < b.name end)
            return out
        end,
    }

    sys.lib = {
        require = function(name)
            local mod, err = loadSharedLib(name)
            if not mod then error(err, 2) end
            return mod
        end,
        tryRequire = loadSharedLib,
        list = function()
            local out = {}
            for k in pairs(LIBS.cache) do out[#out + 1] = k end
            table.sort(out)
            return out
        end,
        reload = function(name)
            requireCap("root")
            LIBS.cache[name] = nil
            return loadSharedLib(name)
        end,
    }

    -- Service Registry: bounded API snapshots, per-process/global quotas,
    -- and ownership checks. The dedicated component owns API validation;
    -- process lifecycle and authorization remain in the kernel.
    sys.registry = {
        reserve = function(name, serviceName)
            requireCap("root")
            local validName, nameErr = RegistryManager.validateName(name)
            if not validName then return false, nameErr end
            local existing = IPC.registry[name]
            if existing and existing.owner ~= proc.pid then
                return false, "Cannot reserve service name '" .. name .. "': already registered by PID " .. tostring(existing.owner)
            end
            return RegistryManager.reserveProvider(name, serviceName)
        end,
        register = function(name, api)
            local validName, nameErr = RegistryManager.validateName(name)
            if not validName then return false, nameErr end

            local providerAllowed, providerErr = RegistryManager.validateProviderRegistration(
                name, proc.serviceName, hasCap("root"))
            if not providerAllowed then return false, providerErr end

            local existing = IPC.registry[name]
            if existing and existing.owner ~= proc.pid and not hasCap("root") then
                return false, "Service '" .. name .. "' is owned by PID " .. existing.owner
            end

            local stored, freezeErr = RegistryManager.freeze(api)
            if stored == nil then return false, freezeErr end

            local quotaLease = existing and existing.owner == proc.pid and existing.quotaLease or nil
            if not quotaLease then
                local quotaErr
                quotaLease, quotaErr = QuotaManager.acquire(proc.quotaState, "registry_entries", 1)
                if not quotaLease then return false, quotaErr or "Service registry quota exceeded" end
            end

            IPC.registry[name] = {
                api = stored,
                owner = proc.pid,
                serviceName = proc.serviceName,
                quotaLease = quotaLease,
            }
            if existing and existing.owner ~= proc.pid and existing.quotaLease then
                QuotaManager.release(existing.quotaLease)
            end
            ipcPublish(proc.pid, "registry.registered", { name = name, owner = proc.pid })
            return true
        end,
        unregister = function(name)
            local validName = RegistryManager.validateName(name)
            if not validName then return false end
            local entry = IPC.registry[name]
            if entry and (entry.owner == proc.pid or hasCap("root")) then
                IPC.registry[name] = nil
                if entry.quotaLease then QuotaManager.release(entry.quotaLease) end
                return true
            end
            return false
        end,
        get = function(name)
            local validName = RegistryManager.validateName(name)
            if not validName then return nil end
            local entry = IPC.registry[name]
            return entry and entry.api or nil
        end,
        owner = function(name)
            local validName = RegistryManager.validateName(name)
            if not validName then return nil end
            local entry = IPC.registry[name]
            if not entry then return nil end
            return entry.owner, entry.serviceName
        end,
        list = function()
            local names = {}
            for k, v in pairs(IPC.registry) do
                names[#names + 1] = { name = k, owner = v.owner, serviceName = v.serviceName }
            end
            table.sort(names, function(a, b) return a.name < b.name end)
            return names
        end,
    }

    local procReadCaps = {
        ["/proc/kmsg"] = "log_read",
        ["/proc/procs"] = "proc_inspect",
        ["/proc/stats"] = "monitor_read",
        ["/proc/resources"] = "monitor_read",
        ["/proc/ipc"] = "monitor_read",
        ["/proc/quotas"] = "monitor_read",
        ["/proc/metrics"] = "monitor_read",
        ["/proc/sched"] = "monitor_read",
        ["/proc/locks"] = "monitor_read",
        ["/proc/claims"] = "monitor_read",
        ["/proc/recovery"] = "monitor_read",
        ["/proc/hardware"] = "monitor_read",
    }

    local function canWritePath(resolved, allowRoot)
        if hasCap("fs_sys") then return true end
        if (not allowRoot and resolved == "/") or isProtectedSystemPath(resolved) then
            klog("WARN", "SEC", string.format("PID %d (%s) denied fs write: %s",
                proc.pid, proc.name, tostring(resolved)))
            return false, "Permission denied: protected system path '" .. resolved .. "' requires 'fs_sys'"
        end
        return true
    end

    sys.fs = {
        resolve = function(p) return vfs.resolve(p, proc.cwd) end,
        exists  = function(p) return vfs.exists(vfs.resolve(p, proc.cwd)) end,
        isDir   = function(p) return vfs.isDir(vfs.resolve(p, proc.cwd)) end,
        list    = function(p) return vfs.list(vfs.resolve(p or ".", proc.cwd)) end,
        isProtected = function(p)
            local resolved = vfs.resolve(p, proc.cwd)
            return resolved == "/" or isProtectedSystemPath(resolved)
        end,
        open    = function(p, mode)
            local resolved = vfs.resolve(p, proc.cwd)
            local m = mode or "r"
            local required = procReadCaps[resolved]
            if required and not hasCap(required) then
                return nil, "Permission denied: reading " .. resolved
                    .. " requires capability '" .. required .. "'"
            end
            if not isReadOnlyMode(m) then
                local allowed, perr = canWritePath(resolved, false)
                if not allowed then return nil, perr end
            end
            local rawHandle, openErr = vfs.open(resolved, m)
            if not rawHandle then return nil, openErr end
            return trackVfsHandle(proc, rawHandle, resolved)
        end,
        makeDir = function(p)
            local resolved = vfs.resolve(p, proc.cwd)
            local allowed, perr = canWritePath(resolved, true)
            if not allowed then return false, perr end
            return vfs.makeDir(resolved)
        end,
        delete  = function(p)
            local resolved = vfs.resolve(p, proc.cwd)
            local allowed, perr = canWritePath(resolved, false)
            if not allowed then return false, perr end
            return vfs.delete(resolved)
        end,
        replace = function(src, dst)
            local srcResolved = vfs.resolve(src, proc.cwd)
            local dstResolved = vfs.resolve(dst, proc.cwd)
            local srcAllowed, srcErr = canWritePath(srcResolved, false)
            if not srcAllowed then return false, srcErr end
            local dstAllowed, dstErr = canWritePath(dstResolved, false)
            if not dstAllowed then return false, dstErr end

            -- A replace is a short filesystem transaction. Keep the process
            -- from being time-sliced between preserving the old file and
            -- installing the new one.
            local wasCritical = proc.preemptionDisabled
            proc.preemptionDisabled = true
            local ok, result, err = pcall(vfs.replace, srcResolved, dstResolved)
            proc.preemptionDisabled = wasCritical
            if not ok then return false, "VFS replace error: " .. tostring(result) end
            return result, err
        end,
        mount   = function(target, fstype, driver)
            -- Driverul este cod Lua executat ulterior de VFS. Montarea unui
            -- driver custom ramane o operatiune root-only; capabilitatea
            -- fs_unmount nu acorda dreptul de a instala cod driver.
            requireCap("root")
            local resolved = vfs.resolve(target, proc.cwd)
            return vfs.mount(resolved, fstype, driver)
        end,
        unmount = function(target)
            requireCap("fs_unmount")
            local resolved = vfs.resolve(target, proc.cwd)
            if resolved == "/" or isProtectedSystemPath(resolved) then
                requireCap("fs_sys")
            end
            return vfs.unmount(resolved)
        end,
        mounts  = function() return vfs.mounts() end,
        recoveryStatus = function() return vfs.recoveryStatus() end,
        recover = function(target, options)
            requireCap("fs_sys")
            return vfs.recover(target, options)
        end,
    }

    sys.hal = {
        profile = function()
            requireCap("monitor_read")
            return shallowCopy(HAL.profile)
        end,
        list = function()
            requireCap("monitor_read")
            local out = {}
            for name, dev in pairs(HAL.devices) do
                out[#out + 1] = {
                    name = name, type = dev.type, category = dev.category,
                    methods = shallowCopy(dev.methods),
                    owner = HAL.claims[name],
                }
            end
            table.sort(out, function(a, b) return a.name < b.name end)
            return out
        end,
        inspect = function(name)
            requireCap("monitor_read")
            local dev = HAL.devices[name]
            if not dev then return nil end
            return {
                name = dev.name, type = dev.type, types = shallowCopy(dev.types),
                category = dev.category, methods = shallowCopy(dev.methods),
                owner = HAL.claims[name],
            }
        end,
        claim = function(devName)
            if not HAL.devices[devName] then return false, "Device not found: " .. tostring(devName) end
            if not hasHalCapForDevice(devName) then
                return false, "Permission denied: missing capability for device '" .. tostring(devName) .. "'"
            end
            if HAL.claims[devName] and HAL.claims[devName] ~= proc.pid then
                return false, "Device already claimed by PID " .. HAL.claims[devName]
            end
            if HAL.claims[devName] ~= proc.pid then
                HAL.claims[devName] = proc.pid
                klog("INFO", "HAL", string.format("PID %d claimed %s", proc.pid, devName))
                ipcPublish(0, "hal.claimed", { name = devName, owner = proc.pid })
            end
            return true
        end,
        release = function(devName)
            local previousOwner = HAL.claims[devName]
            if previousOwner == proc.pid or hasCap("root") then
                if previousOwner ~= nil then
                    HAL.claims[devName] = nil
                    klog("INFO", "HAL", string.format("PID %d released %s", proc.pid, devName))
                    ipcPublish(0, "hal.released", { name = devName, owner = previousOwner, reason = "release" })
                end
                return true
            end
            return false, "Not owner of " .. tostring(devName)
        end,
        owner = function(devName)
            requireCap("monitor_read")
            return HAL.claims[devName]
        end,
        diagnose = function(devName)
            requireCap("hw_diag")
            return HALDiagnostics.diagnose(devName, proc.pid)
        end,
        call = function(name, method, ...)
            if not host.peripheral or not host.peripheral.isPresent(name) then
                return false, "Device not present: " .. tostring(name)
            end
            if not hasHalCapForDevice(name) then
                return false, "Permission denied: missing capability for device '" .. tostring(name) .. "'"
            end
            local owner = HAL.claims[name]
            if owner and owner ~= proc.pid and not hasCap("root") then
                return false, "Device '" .. name .. "' is claimed by PID " .. owner
            end
            return pcall(host.peripheral.call, name, method, ...)
        end,
        term = function()
            requireCap("display")
            return HAL.readonlyTerm
        end,
        turtle = function()
            requireCap("hw")
            return buildReadonlyTurtle(proc)
        end,
        redstone = function()
            requireCap("hw")
            return HAL.readonlyRedstone
        end,
        http = function()
            requireCap("net")
            if not host.http then return nil end

            local function invokeOwned(family, url, label, fn, ...)
                if type(url) ~= "string" or #url == 0 then
                    return false, "Expected non-empty URL"
                end
                local owner, ownerErr = claimHostEvent(proc, family, url, label)
                if not owner then return false, ownerErr end
                local called, accepted, detail = pcall(fn, ...)
                if not called or accepted ~= true then
                    releaseHostEvent(owner, "host operation rejected")
                    if not called then return false, tostring(accepted) end
                    return false, tostring(detail or "Host rejected operation")
                end
                return true
            end

            local function checkURLAsync(url)
                if type(host.http.checkURLAsync) ~= "function" then
                    return false, "checkURLAsync not supported"
                end
                return invokeOwned("http_check", url, "http-check:" .. tostring(url),
                    host.http.checkURLAsync, url)
            end

            local function requestAsync(urlOrOptions, body, headers, binary)
                if type(host.http.request) ~= "function" then
                    return false, "HTTP requests not supported"
                end
                local url = type(urlOrOptions) == "table" and urlOrOptions.url or urlOrOptions
                if type(url) ~= "string" then return false, "Expected string URL" end
                return invokeOwned("http_request", url, "http-request:" .. url,
                    host.http.request, urlOrOptions, body, headers, binary)
            end

            local function websocketAsync(urlOrOptions, headers)
                if type(host.http.websocketAsync) ~= "function" then
                    return false, "Websockets not supported"
                end
                local url = type(urlOrOptions) == "table" and urlOrOptions.url or urlOrOptions
                if type(url) ~= "string" then return false, "Expected string URL" end
                return invokeOwned("websocket", url, "websocket:" .. url,
                    host.http.websocketAsync, urlOrOptions, headers)
            end

            local function checkURLSync(url)
                if type(url) ~= "string" then
                    return false, "Expected string URL"
                end
                local accepted, requestErr = checkURLAsync(url)
                if not accepted then return false, requestErr end
                while true do
                    local ev, checkUrl, checkOk, checkErr = coroutine.yield("http_check")
                    if ev == "http_check" and checkUrl == url then
                        return checkOk, checkErr
                    end
                end
            end

            local function doHttpSync(isPost, urlOrOpts, bodyOrHeaders, headers, binary)
                local reqUrl, reqArg
                if type(urlOrOpts) == "table" then
                    reqUrl = urlOrOpts.url
                    reqArg = shallowCopy(urlOrOpts)
                    if isPost then
                        reqArg.method = reqArg.method or "POST"
                        if reqArg.body == nil then reqArg.body = "" end
                    end
                else
                    reqUrl = urlOrOpts
                end
                if type(reqUrl) ~= "string" then
                    return nil, "Expected string URL"
                end
                if host.http.checkURLAsync then
                    local allowed, checkErr = checkURLSync(reqUrl)
                    if not allowed then return nil, checkErr end
                end

                local accepted, requestErr
                if reqArg then
                    accepted, requestErr = requestAsync(reqArg)
                elseif isPost then
                    accepted, requestErr = requestAsync(reqUrl, bodyOrHeaders or "", headers, binary)
                else
                    accepted, requestErr = requestAsync(reqUrl, nil, bodyOrHeaders, headers)
                end
                if not accepted then return nil, requestErr or "HTTP request rejected" end

                while true do
                    local ev, p1, p2, p3 = coroutine.yield({ http_success = true, http_failure = true })
                    if p1 == reqUrl then
                        if ev == "http_success" then
                            return p2
                        elseif ev == "http_failure" then
                            return nil, p2, p3
                        end
                    end
                end
            end

            local function websocketSync(urlOrOptions, headers)
                local reqUrl = type(urlOrOptions) == "table" and urlOrOptions.url or urlOrOptions
                if type(reqUrl) ~= "string" then return false, "Expected string URL" end
                local accepted, requestErr = websocketAsync(urlOrOptions, headers)
                if not accepted then return false, requestErr end
                while true do
                    local ev, p1, p2 = coroutine.yield({
                        websocket_success = true,
                        websocket_failure = true,
                    })
                    if p1 == reqUrl then
                        if ev == "websocket_success" then return p2 end
                        if ev == "websocket_failure" then return false, p2 end
                    end
                end
            end

            return readonlyView({
                request = requestAsync,
                checkURL = checkURLSync,
                checkURLAsync = checkURLAsync,
                websocketAsync = websocketAsync,
                get = function(url, headers, binary)
                    return doHttpSync(false, url, headers, binary)
                end,
                post = function(url, body, headers, binary)
                    return doHttpSync(true, url, body, headers, binary)
                end,
                websocket = websocketSync,
            })
        end,
    }

    sys.monitor = {
        snapshot = function()
            requireCap("monitor_read")
            return collectSystemMetrics()
        end,
        ipc = function()
            requireCap("monitor_read")
            return collectIpcDiagnostics()
        end,
    }

    sys.power = {
        reboot = function()
            requireCap("power")
            powerAction = "reboot"
            running = false
            host.os.queueEvent("__k_power")
        end,
        shutdown = function()
            requireCap("power")
            powerAction = "shutdown"
            running = false
            host.os.queueEvent("__k_power")
        end,
    }

    return readonlyView(sys)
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
                -- The child yielded only because its internal instruction
                -- budget expired. Propagate the private marker through the
                -- caller coroutine so the kernel scheduler can run other
                -- processes before this wrapper resumes the child. The marker
                -- never becomes a result of coroutine.resume() in user code.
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
        return luaBase.load(chunk, chunkname, "t", customEnv or env)
    end
    return env
end

spawnProcess = function(name, target, opts, spawnContext)
    local normalizedOpts, optionsErr = SpawnPolicy.normalize(name, target, opts, spawnContext)
    if not normalizedOpts then return nil, optionsErr end
    opts = normalizedOpts

    -- Resolve caller-controlled paths before any quota or resource reservation.
    -- VFS resolution is expected to be pure; pcall also contains driver/runtime
    -- faults and keeps failed preflight attempts side-effect free.
    local cwdOk, resolvedCwd = pcall(vfs.resolve, opts.cwd, "/")
    if not cwdOk or type(resolvedCwd) ~= "string" or resolvedCwd == "" then
        return nil, "Cannot resolve process cwd: " .. tostring(resolvedCwd)
    end
    local targetOk, resolvedTarget = pcall(vfs.resolve, target, resolvedCwd)
    if not targetOk or type(resolvedTarget) ~= "string" or resolvedTarget == "" then
        return nil, "Cannot resolve spawn target: " .. tostring(resolvedTarget)
    end
    opts.cwd = resolvedCwd

    local pid = SCHED.nextPid
    local procName = name or ("proc_" .. pid)
    local quotaState, quotaStateErr = QuotaManager.createProcess(
        { pid = pid, name = procName }, opts.limits)
    if not quotaState then
        return nil, "Invalid process quotas: " .. tostring(quotaStateErr)
    end

    -- All caller-controlled options are validated before reserving global or
    -- parent resources. From this point onward every acquired lease is tracked.
    local processQuotaLease, processQuotaErr = QuotaManager.acquireGlobal("processes", 1)
    if not processQuotaLease then
        QuotaManager.releaseAllLocal(quotaState)
        return nil, processQuotaErr
    end
    SCHED.nextPid = SCHED.nextPid + 1

    local prio = opts.priority or PRIORITY.NORMAL

    local parentProc = spawnContext and spawnContext.parent
        or (opts.ppid and SCHED.procs[opts.ppid] or nil)
    local parentQuotaResourceId = nil
    if parentProc then
        local childQuotaLease, childQuotaErr = QuotaManager.acquire(
            parentProc.quotaState, "child_processes", 1)
        if not childQuotaLease then
            QuotaManager.release(processQuotaLease)
            QuotaManager.releaseAllLocal(quotaState)
            return nil, childQuotaErr
        end
        local resourceId, resourceErr = ResourceManager.register(
            parentProc.resources, "child_process", function()
                return QuotaManager.release(childQuotaLease)
            end, "child:" .. tostring(pid))
        if not resourceId then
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
        mailbox = {},
        subs = {},
        traps = {},
        locks = {},
        writePipes = {},
        readPipes = {},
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
        timers = {},
        waitingPipe = nil,
        waitingPipeWrite = nil,
        waitingLock = nil,
        waitingLockLease = nil,
        waitingOnPid = nil,
        filter = nil,
        filterSet = nil,
        cpuMs = 0,
        resumes = 0,
        lastSliceMs = 0,
        maxSliceMs = 0,
        hogWarnings = 0,
        lastHogTime = 0,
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
            -- Normally handled by releaseAll above; this is an idempotent
            -- fallback for a partially initialized resource registry.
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
        if pipe and not pipe.quotaReleased then
            pipe.writers = pipe.writers + 1
            proc.writePipes[pipe] = (proc.writePipes[pipe] or 0) + 1
        end
    end
    local function attachReadRef(stream)
        local pipe = stream and PIPES.readerMap[stream] or nil
        if pipe and not pipe.quotaReleased then
            pipe.readers = pipe.readers + 1
            proc.readPipes[pipe] = (proc.readPipes[pipe] or 0) + 1
        end
    end

    attachReadRef(proc.io.stdin)
    attachWriteRef(proc.io.stdout)
    if proc.io.stderr ~= proc.io.stdout then attachWriteRef(proc.io.stderr) end

    if type(target) ~= "string" then
        return failSpawn("Security violation: spawn target must be a VFS file path")
    end

    local openOk, h, openErr = pcall(vfs.open, resolvedTarget, "r")
    if not openOk then
        return failSpawn("VFS error opening " .. resolvedTarget .. ": " .. tostring(h))
    end
    if not h then
        return failSpawn("Cannot open " .. resolvedTarget .. ": " .. tostring(openErr))
    end
    local readOk, src = pcall(function() return h.readAll() end)
    local closeOk, closeResult = pcall(function() return h.close() end)
    if not readOk then
        return failSpawn("Cannot read " .. resolvedTarget .. ": " .. tostring(src))
    end
    if not closeOk or closeResult == false then
        return failSpawn("Cannot close " .. resolvedTarget .. ": " .. tostring(closeResult))
    end
    if type(src) ~= "string" then
        return failSpawn("Invalid source data in " .. resolvedTarget)
    end

    local sys = buildSyscallAPI(proc)
    local envOk, env = pcall(createSandboxEnv, sys)
    if not envOk then return failSpawn("Cannot create process environment: " .. tostring(env)) end
    local loadOk, fn, err = pcall(luaBase.load, src, "@" .. resolvedTarget, "t", env)
    if not loadOk then return failSpawn("Cannot compile " .. resolvedTarget .. ": " .. tostring(fn)) end
    if not fn then return failSpawn("Compile error in " .. resolvedTarget .. ": " .. tostring(err)) end

    -- Process arguments are validated, data-only snapshots. Explicit I/O
    -- handles are the only supported reference-delegation channel.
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

    SCHED.procs[pid] = proc
    SCHED.procOrder[#SCHED.procOrder + 1] = pid
    klog("INFO", "PROC", string.format("Spawned PID %d (%s) [%s] quotas=%d",
        pid, proc.name, PRIORITY_NAMES[proc.priority] or "NORM",
        QuotaManager.snapshot(proc.quotaState).totalLeases))
    local queued, queueErr = enqueueInternal("__spawn__", pid)
    if not queued then
        SCHED.procs[pid] = nil
        for i = #SCHED.procOrder, 1, -1 do
            if SCHED.procOrder[i] == pid then table.remove(SCHED.procOrder, i); break end
        end
        return failSpawn("Cannot queue process start: " .. tostring(queueErr))
    end
    return pid
end

local function collectResourceDiagnostics()
    local out = { total = 0, byKind = {}, processes = {} }
    for _, pid in ipairs(SCHED.procOrder) do
        local p = SCHED.procs[pid]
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

collectIpcDiagnostics = function()
    local out = {
        attempted = IPC.metrics.attempted,
        delivered = IPC.metrics.delivered,
        dropped = IPC.metrics.dropped,
        payloadBytes = IPC.metrics.payloadBytes,
        mailboxPayloadBytes = IPC.metrics.mailboxPayloadBytes,
        mailboxPayloadHighWater = IPC.metrics.mailboxPayloadHighWater,
        payloadEntries = IPC.metrics.payloadEntries,
        mailboxPayloadEntries = IPC.metrics.mailboxPayloadEntries,
        mailboxPayloadEntriesHighWater = IPC.metrics.mailboxPayloadEntriesHighWater,
        mailboxHighWater = IPC.metrics.mailboxHighWater,
        wakeupFailures = IPC.metrics.wakeupFailures,
        rpcCompleted = IPC.metrics.rpcCompleted,
        rpcTimedOut = IPC.metrics.rpcTimedOut,
        rpcFailed = IPC.metrics.rpcFailed,
        mailboxMessages = 0,
        subscriptions = 0,
        pendingRpc = 0,
        mailboxes = {},
    }
    for _, pid in ipairs(SCHED.procOrder) do
        local p = SCHED.procs[pid]
        if p then
            local mailboxCount = #p.mailbox
            out.mailboxMessages = out.mailboxMessages + mailboxCount
            if mailboxCount > 0 then
                local mailboxBytes, mailboxEntries = 0, 0
                for i = 1, mailboxCount do
                    mailboxBytes = mailboxBytes + (p.mailbox[i].payloadBytes or 0)
                    mailboxEntries = mailboxEntries + (p.mailbox[i].payloadEntries or 0)
                end
                local quota = QuotaManager.snapshot(p.quotaState)
                out.mailboxes[#out.mailboxes + 1] = {
                    pid = p.pid, name = p.name, messages = mailboxCount,
                    payloadBytes = mailboxBytes,
                    payloadEntries = mailboxEntries,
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
    for _, subscribers in pairs(IPC.subs) do
        for _ in pairs(subscribers) do out.subscriptions = out.subscriptions + 1 end
    end
    for _ in pairs(IPC.pendingRpc) do out.pendingRpc = out.pendingRpc + 1 end
    table.sort(out.mailboxes, function(a, b) return a.pid < b.pid end)
    return out
end

collectSystemMetrics = function()
    local now = uptime()
    local stateCounts = { ready = 0, running = 0, waiting = 0, stopped = 0, dead = 0 }
    local processes = {}
    for _, pid in ipairs(SCHED.procOrder) do
        local p = SCHED.procs[pid]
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
    for i = 1, #SCHED.exitOrder do
        local exitRecord = SCHED.exitHistory[SCHED.exitOrder[i]]
        if exitRecord then
            recentExits = recentExits + 1
            if not exitRecord.ok then recentFailures = recentFailures + 1 end
        end
    end
    local elapsedMs = math.max(1, now * 1000)
    return {
        version = KERNEL_VERSION,
        uptime = now,
        processCount = #processes,
        processStates = stateCounts,
        recentExitCount = recentExits,
        recentFailureCount = recentFailures,
        exitHistoryCapacity = ZOMBIE_MAX,
        processes = processes,
        cpu = {
            totalCpuMs = SCHED.totalCpuMs,
            totalResumes = SCHED.totalResumes,
            estimatedBusyPercent = (SCHED.totalCpuMs / elapsedMs) * 100,
        },
        scheduler = schedulerStats,
        ipc = ipcStats,
        quotas = quotaStats,
        totalEvents = SCHED.totalEvents,
        totalReadyWaitMs = SCHED.totalReadyWaitMs,
        maxReadyWaitMs = SCHED.maxReadyWaitMs,
        wakeupsDropped = SCHED.totalWakeupsDropped,
    }
end

-- =========================================================================
-- 12. Montare VFS + Discuri Prezente la Boot
-- =========================================================================
local function initVFS()
    local h, err = host.fs.open("/sys/vfs/init.lua", "r")
    if not h then error("Missing VFS core: /sys/vfs/init.lua (" .. tostring(err) .. ")") end
    local src = h.readAll()
    h.close()

    local vfsEnv = {}
    for k, v in pairs(luaBase) do vfsEnv[k] = v end
    vfsEnv._G = vfsEnv

    local vfsLoader, lerr = luaBase.load(src, "@/sys/vfs/init.lua", "t", vfsEnv)
    if not vfsLoader then error("VFS syntax error: " .. tostring(lerr)) end

    vfs = vfsLoader({
        hostFs = host.fs,
        getUptime = uptime,
        getVersion = function() return KERNEL_VERSION end,
        getKlog = function() return klogBuf end,
        getProcs = function()
            local out = {}
            for _, pid in ipairs(SCHED.procOrder) do
                if SCHED.procs[pid] then out[#out + 1] = SCHED.procs[pid] end
            end
            return out
        end,
        getStats = function()
            return {
                uptime = uptime(),
                procCount = #SCHED.procOrder,
                totalResumes = SCHED.totalResumes,
                totalCpuMs = SCHED.totalCpuMs,
                totalEvents = SCHED.totalEvents,
                priorityNames = PRIORITY_NAMES,
            }
        end,
        getLocks = function()
            local out = {}
            for name, lk in pairs(LOCKS.table) do
                out[#out + 1] = { name = name, owner = lk.owner, waiting = #lk.waiters }
            end
            table.sort(out, function(a, b) return a.name < b.name end)
            return out
        end,
        getClaims = function()
            local out = {}
            for dev, pid in pairs(HAL.claims) do
                out[#out + 1] = { device = dev, owner = pid }
            end
            table.sort(out, function(a, b) return a.device < b.device end)
            return out
        end,
        getHardware = function() return HAL.profile, HAL.devices end,
        getResources = collectResourceDiagnostics,
        getScheduler = function() return ReadyQueue.stats(uptime()) end,
        getIPC = collectIpcDiagnostics,
        getQuotas = function()
            local out = { global = QuotaManager.snapshotGlobal(), processes = {} }
            for _, pid in ipairs(SCHED.procOrder) do
                local p = SCHED.procs[pid]
                if p then
                    out.processes[#out.processes + 1] = {
                        pid = p.pid, name = p.name, quota = QuotaManager.snapshot(p.quotaState),
                    }
                end
            end
            return out
        end,
        getMetrics = collectSystemMetrics,
        getRecovery = function() return vfs and vfs.recoveryStatus() or {} end,
    })
    klog("INFO", "VFS", "Mounted /, /tmp, /proc, /dev")
end

initVFS()

-- Auto-mount discuri deja inserate in drive-uri la boot
if host.peripheral then
    for name, dev in pairs(HAL.devices) do
        if dev.category == "storage" then
            local ok, mountPath = pcall(host.peripheral.call, name, "getMountPath")
            if ok and type(mountPath) == "string" and #mountPath > 0 then
                vfs.mountHostSubdir("/mnt/" .. name, mountPath)
                klog("INFO", "VFS", "Boot-mounted disk " .. name .. " at /mnt/" .. name)
            end
        end
    end
end

-- Recover interrupted host-filesystem replacements after all boot-time disk
-- mounts are known. Recovery is bounded and never overwrites an existing file.
local recoveryOk, recoveryReport = pcall(vfs.recover, { maxEntries = 4096, maxDepth = 24 })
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
else
    klog("WARN", "VFS", "Recovery scan failed: " .. tostring(recoveryReport))
end

bootPrint("KERN", KERNEL_VERSION .. " kernel ready. Spawning PID 1...", 8192)

-- =========================================================================
-- 13. Lansare PID 1 & Bucla Principala
-- =========================================================================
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
                proc.pendingWakeups = {}
                proc.queuedInternal = {}
                proc.readySince = nil
            end
        end
    end

    if not running then break end

    local ev = table.pack(coroutine.yield())
    local evName = ev[1]
    SCHED.totalEvents = SCHED.totalEvents + 1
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
        local timerOwner = TIMER_OWNERS[ev[2]]
        if timerOwner then
            -- Host timer events are authoritative. Remember actual expiry even
            -- if the owner is stopped or currently waiting for another filter.
            timerOwner.record.fired = true
            timerOwner.record.wakeQueued = false
        end
    end

    if evName == "__k_power" then
        break
    elseif evName == "__k_yield" then
        -- Internal cooperative yield; never forward it to user processes.
    else
        if evName == "peripheral" then
            local side = ev[2]
            if host.peripheral and host.peripheral.isPresent(side) then
                local ok, dev = pcall(classifyPeripheral, side)
                if ok and dev then
                    HAL.devices[side] = dev
                    klog("INFO", "HAL", "Attached: " .. side .. " (" .. dev.type .. ")")
                    if dev.category == "storage" then
                        local mok, mountPath = pcall(host.peripheral.call, side, "getMountPath")
                        if mok and type(mountPath) == "string" and #mountPath > 0 then
                            vfs.mountHostSubdir("/mnt/" .. side, mountPath)
                            klog("INFO", "VFS", "Auto-mounted disk " .. side .. " at /mnt/" .. side)
                            local rok, rreport = pcall(vfs.recover, "/mnt/" .. side,
                                { maxEntries = 4096, maxDepth = 24 })
                            if rok and type(rreport) == "table" and rreport.restored > 0 then
                                klog("INFO", "VFS", "Recovered " .. rreport.restored .. " file(s) on /mnt/" .. side)
                            elseif not rok then
                                klog("WARN", "VFS", "Disk recovery failed on " .. side .. ": " .. tostring(rreport))
                            end
                        end
                    end
                    ipcPublish(0, "hal.attached", dev)
                end
            end
        elseif evName == "peripheral_detach" then
            local side = ev[2]
            local old = HAL.devices[side]
            local detachedOwner = HAL.claims[side]
            HAL.devices[side] = nil
            HAL.claims[side] = nil
            if detachedOwner ~= nil then
                ipcPublish(0, "hal.released", { name = side, owner = detachedOwner, reason = "detached" })
            end
            if old and old.category == "storage" then
                if vfs.unmount("/mnt/" .. side) then
                    klog("INFO", "VFS", "Unmounted detached drive /mnt/" .. side)
                end
            end
            klog("INFO", "HAL", "Detached: " .. side)
            ipcPublish(0, "hal.detached", old or { name = side })
        elseif evName == "disk" then
            local side = ev[2]
            if host.peripheral and host.peripheral.isPresent(side) then
                local ok, mountPath = pcall(host.peripheral.call, side, "getMountPath")
                if ok and type(mountPath) == "string" and #mountPath > 0 then
                    vfs.mountHostSubdir("/mnt/" .. side, mountPath)
                    klog("INFO", "VFS", "Auto-mounted disk " .. side .. " at /mnt/" .. side)
                    local rok, rreport = pcall(vfs.recover, "/mnt/" .. side,
                        { maxEntries = 4096, maxDepth = 24 })
                    if rok and type(rreport) == "table" and rreport.restored > 0 then
                        klog("INFO", "VFS", "Recovered " .. rreport.restored .. " file(s) on /mnt/" .. side)
                    elseif not rok then
                        klog("WARN", "VFS", "Disk recovery failed on " .. side .. ": " .. tostring(rreport))
                    end
                end
            end
        elseif evName == "disk_eject" then
            local side = ev[2]
            vfs.unmount("/mnt/" .. side)
            klog("INFO", "VFS", "Unmounted /mnt/" .. side)
        end

        local eventRule = EventPolicy.classify(evName)
        if eventRule then
            if eventRule.mode == "capability" then
                local snapshot = shallowCopy(SCHED.procOrder)
                for i = 1, #snapshot do
                    local proc = SCHED.procs[snapshot[i]]
                    if proc and proc.state == "waiting"
                        and EventPolicy.canReceive(proc.caps, evName)
                        and processMatchesFilter(proc, evName, false) then
                        -- Host events may contain mutable payload tables (for
                        -- example modem_message/rednet_message). Give each
                        -- recipient an independent, bounded snapshot so one
                        -- process cannot mutate another process's event data.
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
                    local timerOwner = TIMER_OWNERS[ev[2]]
                    if timerOwner and timerOwner.proc then
                        queueExpiredProcessTimers(timerOwner.proc)
                    end
                else
                    routeOwnedHostEvent(ev, eventRule)
                end
            elseif eventRule.mode == "kernel" then
                -- The kernel handled these events above. Never broadcast the
                -- original host notification to userspace processes.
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
