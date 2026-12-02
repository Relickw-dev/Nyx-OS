local sys = ...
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

local function contains(source, fragment)
    return type(source) == "string"
        and source:find(fragment, 1, true) ~= nil
end

local function matches(source, pattern)
    return type(source) == "string" and source:match(pattern) ~= nil
end

local function readFile(path)
    local h, err = sys.fs.open(path, "r")
    if not h then
        error("boot-integrity: cannot open '" .. tostring(path)
            .. "': " .. tostring(err or "unknown VFS error"), 2)
    end

    local ok, source = pcall(h.readAll)
    local closeOK, closeResult = pcall(h.close)

    if not ok then
        error("boot-integrity: cannot read '" .. tostring(path)
            .. "': " .. tostring(source), 2)
    end
    if not closeOK or closeResult == false then
        error("boot-integrity: cannot close '" .. tostring(path)
            .. "': " .. tostring(closeResult or "close returned false"), 2)
    end

    return source
end

local function compileSource(path, source)
    local fn, err = load(source, "@" .. path, "t", {})
    return fn, err
end

local function validEntry(config)
    local existsOK, exists = pcall(sys.fs.exists, config.entry)
    local dirOK, isDir = pcall(sys.fs.isDir, config.entry)

    return existsOK and dirOK and exists and not isDir
end

local function nonNegativeNumber(value)
    return type(value) == "number"
        and value >= 0
        and value == value
        and value ~= math.huge
end

local function reject(manager, candidate, fragment)
    local result, err = manager.validate(candidate)

    return result == nil
        and contains(err, fragment), err
end

local runOK, runError = xpcall(function()

    local paths = {
        "/startup.lua",
        "/boot/boot.lua",
        "/boot/kernel.lua",
        "/boot/build.manifest",
        "/boot/timeout_policy.lua",
        "/boot/monotonic_clock.lua",
        "/boot/storage_mount_manager.lua",
        "/boot/kernel/peripheral_event_handler.lua",
        "/boot/watchdog_policy.lua",
        "/boot/resource_manager.lua",
        "/boot/quota_manager.lua",
        "/boot/scheduler.lua",
        "/boot/timer_resource.lua",
        "/boot/stream_limit_policy.lua",
        "/boot/registry_manager.lua",
        "/boot/ipc_utils.lua",
        "/boot/kernel/timer_manager.lua",
        "/boot/kernel/lock_manager.lua",
        "/boot/kernel/ipc_manager.lua",
        "/boot/kernel/process_catalog.lua",
        "/boot/process_args.lua",
        "/boot/capability_policy.lua",
        "/boot/event_policy.lua",
        "/boot/spawn_policy.lua",
        "/boot/hal_diagnostics.lua",
        "/boot/manifest_manager.lua",
        "/boot/service_policy.lua",
        "/boot/kernel/hal_runtime.lua",
        "/boot/kernel/host_event_manager.lua",
        "/boot/kernel/pipe_manager.lua",
        "/boot/kernel/process_runtime.lua",
        "/boot/kernel/syscall_proc.lua",
        "/boot/kernel/syscall_io.lua",
        "/boot/kernel/syscall_ipc.lua",
        "/boot/kernel/syscall_lock.lua",
        "/boot/kernel/syscall_lib.lua",
        "/boot/kernel/syscall_registry.lua",
        "/boot/kernel/syscall_fs.lua",
        "/boot/kernel/syscall_hal.lua",
        "/boot/kernel/syscall_monitor.lua",
        "/boot/kernel/syscall_system.lua",
        "/boot/kernel/syscall_api.lua",
        "/boot/kernel/vfs_boot.lua",
        "/etc/modules.json",
        "/lib/tty_policy.lua",
        "/lib/tty_input_policy.lua",
        "/lib/tty_input_state.lua",
        "/lib/keymap.lua",
        "/lib/keymap_profiles.lua",
        "/lib/keymap_features.lua",
        "/lib/sysmon_layout.lua",
        "/lib/proc_read_caps.lua",
        "/lib/shell_builtins.lua",
        "/lib/manual_catalog.lua",
        "/lib/ui.lua",
        "/bin/man.lua",
        "/bin/top.lua",
        "/bin/sysmon.lua",
        "/bin/edit.lua",
        "/sys/init.lua",
        "/sys/vfs/init.lua",
        "/sys/modules/tty/init.lua",
        "/sys/modules/shell/init.lua",
        "/sys/modules/shell/builtin_runner.lua",
        "/bin/nyx-debug.lua",
        "/sys/tests/nyx-shell-command-test.lua",
        "/sys/tests/nyx-commandbar-test.lua",
        "/sys/tests/nyx-keymap-test.lua",
        "/sys/tests/nyx-keymap-apps-test.lua",
        "/sys/tests/nyx-tty-input-test.lua",
        "/sys/tests/nyx-timeout-policy-test.lua",
        "/sys/tests/nyx-build-manifest-test.lua",
        "/sys/tests/nyx-hal-hotplug-test.lua",
        "/sys/tests/nyx-process-catalog-test.lua",
        "/sys/tests/nyx-pipe-lifecycle-test.lua",
        "/sys/tests/nyx-platform-regression.lua",
        "/sys/tests/nyx-tty-test.lua",
    }

    local sources = {}
    local compiled = true

    for _, path in ipairs(paths) do
        local source = readFile(path)
        sources[path] = source

        if path == "/boot/build.manifest" then
            check(85,
                contains(source, "NYXOS-BUILD-MANIFEST|1"),
                "build manifest signature missing")
        elseif path == "/etc/modules.json" then
            check(85,
                type(source) == "string" and #source > 0
                    and source:match("^%s*%[") ~= nil,
                "service configuration must be a non-empty JSON array")
        else
            local fn, err = compileSource(path, source)
            local ok = type(fn) == "function"
            check(85,
                ok, err)
            if not ok then compiled = false end
        end
    end

    assert(compiled,
        "!")

    local stage0 = sources["/startup.lua"]

    check(96,
        matches(stage0, 'local%s+STAGE1_PATH%s*=%s*"/boot/boot.lua"'))

    check(100,
        matches(stage0, 'local%s+RECOVERY_TIMEOUT_SECONDS%s*=%s*0%.8')
        and contains(stage0, 'nativePcall(os.startTimer, RECOVERY_TIMEOUT_SECONDS)'))

    check(104,
        contains(stage0,
            'p1 == f12Code'))

    check(108,
        contains(stage0,
            'host.os.queueEvent("nyxos_tlco_boot")'))

    check(112,
        matches(stage0, 'local%s+nativeShutdown%s*=%s*os%.shutdown'))

    local stage1 = sources["/boot/boot.lua"]

    check(118,
        matches(stage1, 'local%s+KERNEL_PATH%s*=%s*"/boot/kernel.lua"'))

    check(124,
        matches(stage1, 'PANIC_LOG_MAX_BYTES%s*=%s*32768'))

    check(128,
        matches(stage1, 'PANIC_TRACE_MAX_BYTES%s*=%s*8192'))

    check(132,
        matches(stage1, 'PANIC_REASON_MAX_BYTES%s*=%s*2048'))

    check(136,
        contains(stage1, '_pcall(FS.open, PANIC_LOG, "ab")')
        and contains(stage1, '_pcall(file.write, entry)')
        and contains(stage1, '_pcall(closeChecked, file, "panic log")'))

    check(140,
        contains(stage1, 'kernelPanic("Kernel syntax error", safeErrorText(loadErr,'))

    check(144,
        contains(stage1,
            'kernelPanic("Unhandled kernel exception", panicErr)'))

    local kernel = sources["/boot/kernel.lua"]
    local vfsBoot = sources["/boot/kernel/vfs_boot.lua"]
    local syscallIo = sources["/boot/kernel/syscall_io.lua"]
    local syscallIpc = sources["/boot/kernel/syscall_ipc.lua"]
    local syscallRegistry = sources["/boot/kernel/syscall_registry.lua"]
    local syscallFs = sources["/boot/kernel/syscall_fs.lua"]
    local hostEventManager = sources["/boot/kernel/host_event_manager.lua"]
    local processRuntime = sources["/boot/kernel/process_runtime.lua"]

    local bootRecoveryStart = kernel:find("local recoveryOk, recoveryReport = pcall(vfs.recover, nil,", 1, true)
    local bootRecoveryEnd = bootRecoveryStart and kernel:find("if recoveryOk and type(recoveryReport)", bootRecoveryStart, true) or nil
    local bootRecoverySource = bootRecoveryStart and bootRecoveryEnd
        and kernel:sub(bootRecoveryStart, bootRecoveryEnd) or ""
    check(150,
        contains(bootRecoverySource, "maxEntries = 4096")
        and contains(bootRecoverySource, "maxDepth = 24")
        and contains(bootRecoverySource, "batchSize = 64")
        and contains(bootRecoverySource, "yieldStep = function()")
        and contains(bootRecoverySource, "Boot VFS recovery cancelled")
        and contains(bootRecoverySource, "atomicSection = function(callback) return callback() end")
        and not contains(bootRecoverySource, "coroutine.yield")
        and not contains(bootRecoverySource, "queueEvent"),
        "pre-PID-1 recovery must be bounded and must not wait for an external event")

    check(154,
        contains(kernel, "recoveryReport.scanned")
        and contains(kernel, "recoveryReport.restored")
        and contains(kernel, "recoveryReport.incomplete"))

    check(159,
        contains(sources["/boot/kernel/syscall_fs.lua"],
            "recoveryStatus = function()")
        and contains(sources["/boot/kernel/syscall_fs.lua"],
            "return getVFS().recoveryStatus()")
        and contains(sources["/boot/kernel/vfs_boot.lua"],
            "getRecovery = function()")
        and contains(sources["/boot/kernel/vfs_boot.lua"],
            "currentVfs.recoveryStatus()"),
        "VFS recovery status must be exposed consistently through syscall and procfs")

    check(163,
        contains(kernel,
            'loadKernelComponent("/boot/storage_mount_manager.lua")')
        and contains(kernel,
            '["@/boot/storage_mount_manager.lua"] = true'))

    local storageMountManager = sources["/boot/storage_mount_manager.lua"]
    check(167,
        contains(storageMountManager, "function Manager.mountExisting")
        and contains(storageMountManager, '"mount-ownership-lost"')
        and contains(storageMountManager, "options.recover == true"))
    check(499,
        contains(storageMountManager, "currentMount.id ~= record.mountId")
        and contains(storageMountManager, "mountId = mountIdOrErr")
        and contains(storageMountManager, "vfs.unmountOwned")
        and contains(storageMountManager, "vfs.mountHostSubdirOwned"))
    check(500,
        contains(sources["/sys/vfs/init.lua"], "nextMountId")
        and contains(sources["/sys/vfs/init.lua"], "id = m.id")
        and contains(sources["/boot/kernel.lua"], 'loadKernelComponent("/boot/resource_manager.lua")')
        and contains(sources["/boot/kernel.lua"], "loadVfsBootstrapChunk = loadVfsBootstrapChunk")
        and contains(vfsBoot, 'loadVfsBootstrapChunk("/sys/vfs/init.lua")'))
    check(501,
        contains(sources["/sys/vfs/init.lua"], "local nextMountId = 1")
        and contains(sources["/sys/vfs/init.lua"], "local record = { id = mountId, path = norm")
        and contains(sources["/sys/vfs/init.lua"], "return true, mountId")
        and contains(sources["/sys/vfs/init.lua"], "mountHostSubdirOwned")
        and contains(sources["/sys/vfs/init.lua"], "unmountOwned = function")
        and contains(sources["/sys/vfs/init.lua"], "Mount ownership changed")
        and contains(sources["/sys/vfs/init.lua"], "id = m.id"),
        "VFS mount generation/compare-and-swap contract drifted")
    check(502,
        contains(storageMountManager, "currentMount.id ~= record.mountId")
        and contains(storageMountManager, "currentMount.id == previous.mountId")
        and contains(storageMountManager, "expectedMountId = previous and previous.mountId or false")
        and contains(storageMountManager, '"mount-ownership-lost"')
        and contains(storageMountManager, '"mount-point-occupied"'),
        "storage mount ownership and compare-and-swap policy drifted")
    check(503,
        contains(kernel, 'loadKernelComponent("/boot/resource_manager.lua")')
        and contains(kernel, "local function loadKernelChunk(path, expectedKind, callerLimit)")
        and contains(kernel, "local function loadKernelComponent(path)")
        and contains(kernel, 'loadKernelChunk(path, "factory", MAX_KERNEL_COMPONENT_BYTES)')
        and contains(kernel, 'local function loadVfsBootstrapChunk(path)')
        and contains(kernel, 'loadKernelChunk(path, "chunk", MAX_VFS_BOOT_SOURCE_BYTES)')
        and contains(vfsBoot, 'loadVfsBootstrapChunk("/sys/vfs/init.lua")')
        and contains(vfsBoot, "pcall(vfsChunk, {")
        and contains(vfsBoot, 'if not vfsOk or type(vfsResult) ~= "table" then')
        and not contains(kernel, 'host.fs.open("/sys/vfs/init.lua", "r")')
        and not contains(kernel, 'host.fs.open("/boot/resource_manager.lua", "r")'),
        "kernel component and VFS bootstrap loading must share the bounded source loader")
    check(504,
        contains(sources["/sys/vfs/init.lua"], "local function mount(target, fstype, driver)")
        and contains(sources["/sys/vfs/init.lua"], "local function unmount(target)")
        and contains(sources["/sys/vfs/init.lua"], "return mountInternal(target, fstype, driver)")
        and contains(sources["/sys/vfs/init.lua"], "return unmountInternal(target)"),
        "public VFS mount/unmount signatures changed during ownership hardening")
    check(516,
        contains(kernel, "WatchdogPolicy.isExternalCallbackFrame(currentProc, info.func, info.source)")
        and contains(syscallIo, "WatchdogPolicy.beginExternalCallback(watchdogProc, fn, callbackSource)")
        and contains(syscallIo, "WatchdogPolicy.beginExternalCallback(")
        and contains(syscallIo, "watchdogProc, invokeExternalStreamCallback)")
        and contains(syscallIo, "invokeExternalStreamCallback")
        and contains(kernel, "coroutine.yield(TIME_SLICE_TOKEN)"),
        "external stream callbacks are not tracked as preemptible watchdog boundaries")

    check(517,
        contains(syscallIpc, "call = function(target, method, payload, timeout)")
        and contains(syscallIpc, "RegistryManager.resolveRpcTarget")
        and contains(syscallIpc, "RPC method '")
        and contains(sources["/boot/registry_manager.lua"], 'entry.mode ~= "rpc"')
        and contains(sources["/boot/registry_manager.lua"], "entry.methodSet[method]")
        and contains(syscallRegistry, "registerRPC = registryRegisterRPC"),
        "registry shared/RPC transport contract drifted")

    check(518,
        contains(sources["/sys/init.lua"], 'sys.registry.registerRPC(\n    "supervisor"')
        and contains(sources["/sys/modules/tty/init.lua"], "TTYPolicy.normalizeForegroundGroup")
        and contains(sources["/sys/modules/tty/init.lua"], "local function isValidTTYId(id)")
        and contains(sources["/sys/modules/tty/init.lua"], "if not isValidTTYId(id) then return false, \"Invalid TTY id\" end")
        and contains(sources["/lib/tty_policy.lua"], "Duplicate PID in foreground group")
        and contains(sources["/lib/tty_policy.lua"], "isDirectChild")
        and contains(processRuntime, 'target.state == "dead"'),
        "supervisor RPC registration or TTY foreground policy is not wired")

    check(519,
        contains(syscallIo, 'local callbackIsKernelCritical = info.what == "Lua"')
        and contains(syscallIo, "if not callbackIsKernelCritical then")
        and contains(syscallIo, "local watchdogProc = getCurrentProc() or proc")
        and contains(kernel, "=(NyxOS user load) ")
        and contains(kernel, "WATCHDOG_CRITICAL_SOURCES[chunkname]")
        and contains(kernel, "local protectedOK, protectedErr = pcall(probeWorkFn)")
        and contains(kernel, "if info.func == probeWorkFn then"),
        "watchdog critical callback protection or load-source provenance guard drifted")

    check(505,
        contains(sources["/sys/vfs/init.lua"], "local function isNativeDriveRoot(vfsPath)")
        and contains(sources["/sys/vfs/init.lua"], "hostFs.isDriveRoot")
        and contains(sources["/sys/vfs/init.lua"], "hostFs.getDrive")
        and contains(sources["/sys/vfs/init.lua"], "local function isNativeDrivePath(rel)")
        and contains(sources["/sys/vfs/init.lua"], "Native drive mounts are exposed under /mnt"),
        "VFS does not enforce the canonical /mnt namespace for native CC:Tweaked drive mounts")
    local timerResource = sources["/boot/timer_resource.lua"]
    check(506,
        contains(kernel, 'loadKernelComponent("/boot/timer_resource.lua")')
        and contains(sources["/boot/kernel/timer_manager.lua"], "TimerResource.createCleanup")
        and contains(sources["/boot/kernel/timer_manager.lua"], "record.fired = true")
        and contains(kernel, "TimerManager.observeExpiry("),
        "kernel timer lifecycle does not use the retry-safe timer resource helper")
    check(507,
        contains(timerResource, "local cancellationComplete = false")
        and contains(timerResource, "record.fired == true")
        and contains(timerResource, "quotaLease.active == false")
        and contains(timerResource, "timerMap[timerId] = nil"),
        "timer cleanup does not preserve cancellation/quota state across retries")
    check(508,
        contains(sources["/boot/resource_manager.lua"], "retryCursor")
        and contains(sources["/boot/resource_manager.lua"], "local startIndex = 1")
        and contains(sources["/boot/resource_manager.lua"], "while visited < count and attempted < limit"),
        "orphan cleanup retries are not round-robin/fair")
    check(509,
        contains(sources["/boot/kernel/timer_manager.lua"], "owner.proc = nil")
        and contains(hostEventManager, "record.proc = nil")
        and contains(kernel, "retryOrphans, 8"),
        "orphaned timer/host-event cleanup still retains dead owners or skips bounded retry")
    check(510,
        contains(kernel, 'timer = "timers"')
        and contains(processRuntime, "quotaKindsForFailedResources(failedResourcesByKind)")
        and contains(processRuntime, "QuotaManager.releaseAllLocal(p.quotaState"),
        "failed timer resources are not preserved in process quota accounting")
    local initSource = sources["/sys/init.lua"]
    check(511,
        contains(initSource, "SERVICE_EXIT_RECONCILE_INTERVAL = 1")
        and contains(initSource, "local function reconcileServiceExits()")
        and contains(initSource, "pcall(sys.proc.isAlive, pid)")
        and contains(initSource, "pcall(sys.proc.wait, pid, 0)")
        and contains(initSource, "reconcileServiceExits()"),
        "PID 1 has no periodic fallback for dropped proc.exit notifications")
    local shellSource = sources["/sys/modules/shell/init.lua"]
    local ttySource = sources["/sys/modules/tty/init.lua"]
    check(512,
        contains(shellSource, "local function reconcileBgExits()")
        and contains(shellSource, "pcall(sys.proc.isAlive, pid)")
        and contains(shellSource, "backgroundJobPollInterval")
        and contains(shellSource, "sys.proc.wait, pid, 0"),
        "shell background jobs lack bounded reconciliation for dropped proc.exit notifications")
    check(513,
        contains(ttySource, "idlePollIntervalProvider")
        and contains(ttySource, "procSys.ipc.recv(getIdlePollTimeout())")
        and contains(ttySource, "onOtherMsg(nil, recvErr)"),
        "TTY input loop cannot perform caller-controlled, bounded idle polling")

    local watchdogPolicy = sources["/boot/watchdog_policy.lua"]
    check(171,
        contains(kernel, 'loadKernelComponent("/boot/watchdog_policy.lua")')
        and contains(processRuntime, "WatchdogPolicy.beginSlice(p)")
        and contains(processRuntime, "WatchdogPolicy.finishSlice(p")
        and contains(watchdogPolicy, "function Policy.deferHook")
        and contains(watchdogPolicy, "function Policy.recordPreemption")
        and contains(watchdogPolicy, "function Policy.finishSlice"))
    check(174,
        contains(kernel, "WATCHDOG_FALLBACK_MIN_MS = 150")
        and contains(kernel, "WATCHDOG_MAX_DEFERRED_HOOKS = 8")
        and contains(kernel, "fallbackMinElapsedMs = WATCHDOG_FALLBACK_MIN_MS"),
        "kernel watchdog thresholds and policy configuration drifted")

    local watchdogEnv = {
        error = error, math = math, tonumber = tonumber, type = type,
    }
    local watchdogChunk = assert(load(
        watchdogPolicy,
        "@/boot/watchdog_policy.lua",
        "t",
        watchdogEnv
    ))
    local watchdogFactory = watchdogChunk()
    local watchdogFactoryOK, watchdog = pcall(watchdogFactory, {
        maxDeferredHooks = 2, fallbackMinElapsedMs = 150,
        priorityNormal = 2, priorityIdle = 3,
    })
    check(178, watchdogFactoryOK and type(watchdog) == "table"
        and type(watchdog.finishSlice) == "function", watchdog)

    local monotonicChunk = assert(load(
        sources["/boot/monotonic_clock.lua"],
        "@/boot/monotonic_clock.lua",
        "t",
        { type = type, error = error, pcall = pcall, math = math }
    ))
    local monotonicFactory = monotonicChunk()
    local monotonicClock = monotonicFactory({ clock = function() return 1 end })
    local monotonicDiagnostics = monotonicClock.diagnostics()
    check(172,
        type(monotonicDiagnostics) == "table"
        and monotonicDiagnostics.source == "os.clock"
        and monotonicDiagnostics.resolutionMs == 50
        and monotonicDiagnostics.precision == "computer-tick",
        monotonicDiagnostics)

    local managerEnv = {
        type = type,
        error = error,
        pairs = pairs,
        ipairs = ipairs,
        next = next,
        getmetatable = getmetatable,
        tostring = tostring,
        pcall = pcall,
        tonumber = tonumber,
        string = string,
        table = table,
        math = math,
    }

    local managerChunk = assert(load(
        sources["/boot/manifest_manager.lua"],
        "@/boot/manifest_manager.lua",
        "t",
        managerEnv
    ))

    local managerFactory = managerChunk()
    assert(type(managerFactory) == "function")
    local manager = managerFactory()

    local quotaSnapshotOK, quotaSnapshot = pcall(sys.monitor.snapshot)
    local quotaLimits = quotaSnapshotOK and type(quotaSnapshot) == "table"
        and type(quotaSnapshot.quotas) == "table" and quotaSnapshot.quotas.limits or nil
    check(520,
        type(quotaLimits) == "table" and type(quotaLimits.timers) == "number",
        "kernel snapshot did not expose global quota ceilings")
    assert(type(quotaLimits) == "table", "!")

    local quotaManager = managerFactory({ quotaLimits = quotaLimits })
    assert(type(quotaManager.parseJSON) == "function")
    assert(type(quotaManager.selfTest) == "function")
    local parserOK, parserErr = quotaManager.selfTest()
    check(554,
        parserOK == true,
        "strict JSON parser self-test failed: " .. tostring(parserErr))
    local rawManifest, manifestParseErr = quotaManager.parseJSON(sources["/etc/modules.json"])
    assert(type(rawManifest) == "table",
        "service JSON manifest parse failed: " .. tostring(manifestParseErr))
    local quotaValid = quotaManager.validate(rawManifest)
    check(521,
        type(quotaValid) == "table",
        "current service manifest exceeds actual kernel quota ceilings")
    local timerMaximum = quotaLimits.timers
    check(522,
        reject(quotaManager, {
            { name = "too-many-timers", entry = "/bin/test.lua", limits = { timers = timerMaximum + 1 } }
        }, "exceeds global maximum " .. tostring(timerMaximum)),
        "manifest accepted a per-service quota above the kernel global maximum")

    local invalidQuotaLimits = {}
    for kind, maximum in pairs(quotaLimits) do
        invalidQuotaLimits[kind] = maximum
    end
    invalidQuotaLimits.timers = math.huge
    local invalidQuotaOptionsOK = pcall(managerFactory, { quotaLimits = invalidQuotaLimits })
    check(528,
        not invalidQuotaOptionsOK,
        "manifest manager accepted a non-finite kernel quota ceiling")
    local incompleteQuotaOptionsOK = pcall(managerFactory, { quotaLimits = {} })
    check(529,
        not incompleteQuotaOptionsOK,
        "manifest manager accepted an incomplete kernel quota snapshot")

    local procCapsChunk = assert(load(
        sources["/lib/proc_read_caps.lua"],
        "@/lib/proc_read_caps.lua",
        "t",
        {}
    ))
    local procCaps = procCapsChunk()
    local expectedProcCaps = {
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
    local procCapsMatch = type(procCaps) == "table"
    local procCapsCount = 0
    for path, capability in pairs(expectedProcCaps) do
        procCapsCount = procCapsCount + 1
        if procCaps[path] ~= capability then procCapsMatch = false end
    end
    local actualProcCapsCount = 0
    if type(procCaps) == "table" then
        for _ in pairs(procCaps) do actualProcCapsCount = actualProcCapsCount + 1 end
    end
    check(523,
        procCapsMatch and actualProcCapsCount == procCapsCount,
        "shared procfs read-capability policy is incomplete or contains unexpected entries")
    check(524,
        contains(syscallFs, 'loadSharedLib("proc_read_caps")')
        and contains(shellSource, 'sys.lib.require("proc_read_caps")')
        and contains(shellSource, "procReadCapabilities[resolvedPath]")
        and not contains(sources["/lib/shell_builtins.lua"], "procReadCapabilities ="),
        "kernel and shell do not consume the same procfs read-capability policy")

    check(525,
        matches(stage0, 'MAX_STAGE1_SOURCE_BYTES%s*=%s*64%s*%*%s*1024')
        and contains(stage0, "local function readBoundedSource(path, maxBytes)")
        and contains(stage0, "handle.read(readSize)")
        and contains(stage0, "nativePcall(nativeTableConcat, chunks)")
        and contains(stage0, "nativePcall(function()")
        and not contains(stage0, "handle.readAll()")
        and matches(stage1, 'MAX_KERNEL_SOURCE_BYTES%s*=%s*192%s*%*%s*1024')
        and contains(stage1, "local function readBoundedSource(handle, path, maxBytes)")
        and contains(stage1, "handle.read(readSize)")
        and contains(stage1, "_pcall(tConcat, chunks)")
        and contains(stage1, "_pcall(function()")
        and not contains(stage1, "handle.readAll()")
        and contains(kernel, "local function readHandleSource(handle, path, maxBytes)")
        and matches(kernel, 'MAX_KERNEL_COMPONENT_BYTES%s*=%s*48%s*%*%s*1024')
        and matches(kernel, 'MAX_VFS_BOOT_SOURCE_BYTES%s*=%s*128%s*%*%s*1024')
        and contains(kernel, 'local function loadVfsBootstrapChunk(path)')
        and contains(kernel, 'loadKernelChunk(path, "chunk", MAX_VFS_BOOT_SOURCE_BYTES)')
        and contains(sources["/boot/kernel/vfs_boot.lua"], 'ctx.loadVfsBootstrapChunk')
        and matches(kernel, 'MAX_SHARED_LIBRARY_SOURCE_BYTES%s*=%s*192%s*%*%s*1024')
        and matches(kernel, 'MAX_PROCESS_SOURCE_BYTES%s*=%s*256%s*%*%s*1024')
        and contains(kernel, "readHandleSource(handle, path, record.maxBytes)")
        and contains(kernel, "readHandleSource(h, target, MAX_SHARED_LIBRARY_SOURCE_BYTES)")
        and contains(kernel, "readHandleSource(h, resolvedTarget, MAX_PROCESS_SOURCE_BYTES)")
        and not contains(kernel, "handle.readAll()"),
        "Stage-0, Stage-1, and kernel executable-source loaders must enforce bounded reads")
    local legacyConfigGuardPos = initSource:find("sys.fs.exists, LEGACY_CONFIG_PATH", 1, true)
    local currentConfigOpenPos = initSource:find('sys.fs.open(CONFIG_PATH, "r")', 1, true)
    check(526,
        contains(initSource, "local function readBoundedSource(handle, path, maxBytes)")
        and contains(initSource, 'local CONFIG_PATH = "/etc/modules.json"')
        and contains(initSource, 'local LEGACY_CONFIG_PATH = "/etc/modules.lua"')
        and contains(initSource, "MAX_MANIFEST_SOURCE_BYTES = 65536")
        and contains(initSource, "ManifestManager.parseJSON(src)")
        and contains(initSource, "sys.init")
        and legacyConfigGuardPos ~= nil and currentConfigOpenPos ~= nil
        and legacyConfigGuardPos < currentConfigOpenPos
        and not contains(initSource, 'load(src, "@" .. CONFIG_PATH'),
        "PID 1 must use bounded JSON and fail safely on an un-migrated executable legacy configuration")
    check(527,
        contains(kernel, 'local KERNEL_VERSION = "NyxOS 0.5.23"')
        and matches(stage1, 'EXPECTED_STAGE1_VERSION%s*=%s*"0%.2%.5"')
        and contains(stage1, "NYXOS-FILE id=stage1 kind=stage1 abi=2 build=nyxos-0.5.23")
        and contains(initSource, "NYXOS-FILE id=pid1 kind=chunk abi=2 build=nyxos-0.5.23")
        and contains(sources["/boot/service_policy.lua"], "NYXOS-FILE id=service_policy kind=factory")
        and contains(sources["/boot/manifest_manager.lua"], "NYXOS-FILE id=manifest_manager kind=factory"),
        "release metadata or PID 1 core build markers are inconsistent with NyxOS 0.5.23")
    check(555,
        contains(kernel, 'loadKernelComponent("/boot/service_policy.lua")')
        and contains(kernel, 'loadKernelComponent("/boot/manifest_manager.lua")')
        and contains(kernel, 'verifyBuildSource, src, resolvedTarget, "chunk", MAX_PROCESS_SOURCE_BYTES')
        and contains(kernel, 'recordOrErr.id ~= "pid1"')
        and contains(kernel, 'initServices = { servicePolicy = ServicePolicy, manifestManager = ManifestManager }')
        and contains(sources["/boot/build.manifest"], "file|pid1|/sys/init.lua|chunk|")
        and contains(sources["/boot/build.manifest"], "file|service_policy|/boot/service_policy.lua|factory|")
        and contains(sources["/boot/build.manifest"], "file|manifest_manager|/boot/manifest_manager.lua|factory|"),
        "PID 1 and supervisor policy components must be part of the verified core build chain")
    local syscallApiSource = sources["/boot/kernel/syscall_api.lua"]
    local _, bootstrapLaunchCount = kernel:gsub("%{%s*bootstrap%s*=%s*true%s*%}", "")
    check(558,
        contains(syscallApiSource, "if proc.bootstrap == true then")
        and contains(syscallApiSource, "servicePolicy = readonlyView(initServices.servicePolicy)")
        and contains(syscallApiSource, "manifestManager = readonlyView(initServices.manifestManager)")
        and contains(kernel, "bootstrap = spawnContext and spawnContext.bootstrap == true or false")
        and contains(kernel, 'procName ~= "init" or resolvedTarget ~= "/sys/init.lua"')
        and contains(kernel, 'elseif procName == "init" or resolvedTarget == "/sys/init.lua"')
        and bootstrapLaunchCount == 1,
        "verified supervisor interfaces and PID 1 bootstrap privilege must remain exclusive to the single kernel launch")
    check(556,
        not contains(sources["/etc/modules.json"], "function")
        and not contains(initSource, 'load(src, "@" .. CONFIG_PATH')
        and contains(initSource, "local function readBoundedSource(handle, path, maxBytes)")
        and contains(initSource, "MAX_MANIFEST_SOURCE_BYTES = 65536")
        and contains(sources["/boot/manifest_manager.lua"], "function Manager.parseJSON(source)")
        and contains(sources["/boot/manifest_manager.lua"], "duplicate JSON object key")
        and contains(sources["/boot/manifest_manager.lua"], "trailing data after JSON value"),
        "service configuration must be parsed as bounded declarative JSON, never executed as Lua")
    local openSyscallStart = syscallFs:find("open = function(p, mode)", 1, true)
    local openSyscallEnd = openSyscallStart
        and syscallFs:find("makeDir = function(p)", openSyscallStart, true)
    local openSyscallSource = openSyscallStart and openSyscallEnd
        and syscallFs:sub(openSyscallStart, openSyscallEnd - 1) or ""
    local openCallAt = openSyscallSource:find("vfs.open(absPath, m)", 1, true)
    local trackCallAt = openSyscallSource:find("trackVfsHandle(", 1, true)
    check(557,
        not contains(kernel, '["@/sys/vfs/init.lua"] = true')
        and not contains(kernel, '["@/sys/modules/tty/init.lua"] = true')
        and not contains(kernel, '["@/boot/kernel/syscall_fs.lua"] = true')
        and contains(syscallFs, "withVfsAtomicSection(callback)")
        and contains(syscallFs, "proc.preemptionDisabled = true")
        and contains(syscallFs, "proc.preemptionDisabled = wasDisabled")
        and contains(syscallFs, "guardVfsHandle(rawHandle)")
        and openCallAt ~= nil and trackCallAt ~= nil and trackCallAt > openCallAt
        and contains(syscallFs, '"VFS replace error: "'),
        "VFS and TTY must remain preemptible outside narrow atomic sections, with open+resource registration kept atomic")

    local componentSizesValid = true
    local componentCount = 0
    for path in kernel:gmatch('loadKernelComponent%(%s*"([^"]+)"%s*%)') do
        componentCount = componentCount + 1
        local source = sources[path]
        if type(source) ~= "string" or #source > 48 * 1024 then
            componentSizesValid = false
            break
        end
    end

    local timeoutPolicySource = sources["/boot/timeout_policy.lua"]
    check(544,
        type(timeoutPolicySource) == "string"
        and contains(timeoutPolicySource, "duration ~= duration")
        and contains(timeoutPolicySource, "math.huge")
        and contains(timeoutPolicySource, 'valueType ~= "number" and valueType ~= "string"')
        and contains(kernel, 'loadKernelComponent("/boot/timeout_policy.lua")')
        and contains(kernel, "IPCManager.getMessageBoundary()")
        and contains(kernel, "ProcessCatalog.getExitSequenceBoundary()")
        and contains(sources["/boot/kernel/timer_manager.lua"], "record.messageIdBoundary = messageIdBoundary")
        and contains(sources["/boot/kernel/timer_manager.lua"], "record.exitSequenceBoundary = exitSequenceBoundary")
        and contains(sources["/sys/tests/nyx-timeout-policy-test.lua"], "runIpcLateMessageRace")
        and contains(sources["/sys/tests/nyx-timeout-policy-test.lua"], "runProcWaitRace"),
        "shared timeout validation or deadline regression coverage is incomplete")

    check(545,
        componentCount > 0 and componentSizesValid
        and #stage0 <= 64 * 1024
        and #stage1 <= 192 * 1024
        and type(sources["/sys/vfs/init.lua"]) == "string"
        and #sources["/sys/vfs/init.lua"] <= 128 * 1024
        and type(sources["/sys/tests/nyx-platform-regression.lua"]) == "string"
        and #sources["/sys/tests/nyx-platform-regression.lua"] <= 256 * 1024
        and #kernel <= 192 * 1024
        and #sources["/lib/ui.lua"] <= 192 * 1024
        and #sources["/bin/edit.lua"] <= 256 * 1024,
        "an executable source exceeds its configured loader ceiling")
    check(546,
        contains(syscallIpc, 'local collectIpcDiagnostics = dependency("collectIpcDiagnostics")')
        and contains(kernel, 'collectIpcDiagnostics = function(...) return collectIpcDiagnostics(...) end'),
        "IPC diagnostics callback is not explicitly injected into the syscall factory")
    check(547,
        contains(sources["/sys/tests/nyx-timeout-policy-test.lua"],
            'finalOK == false and finalCode == 23 and finalErr == "exit 23"')
        and contains(sources["/sys/tests/nyx-timeout-policy-test.lua"],
            'report.ok == false and report.code == 23')
        and contains(sources["/sys/tests/nyx-timeout-policy-test.lua"],
            'waitErr == "exit 23"'),
        "timeout regression expectations do not match nonzero proc.exit semantics")

    local timerManagerSource = sources["/boot/kernel/timer_manager.lua"]
    local lockManagerSource = sources["/boot/kernel/lock_manager.lua"]
    local ipcManagerSource = sources["/boot/kernel/ipc_manager.lua"]
    local halRuntimeSource = sources["/boot/kernel/hal_runtime.lua"]
    local streamPolicySource = sources["/boot/stream_limit_policy.lua"]
    check(548,
        type(timerManagerSource) == "string"
        and type(lockManagerSource) == "string"
        and type(ipcManagerSource) == "string"
        and contains(kernel, 'loadKernelComponent("/boot/kernel/timer_manager.lua")')
        and contains(kernel, 'loadKernelComponent("/boot/kernel/lock_manager.lua")')
        and contains(kernel, 'loadKernelComponent("/boot/kernel/ipc_manager.lua")')
        and contains(kernel, "ipcDeliver = ipcDeliver")
        and contains(processRuntime, "IPCManager.cleanupProcess(p)")
        and contains(processRuntime, "LockManager.cleanupWaiter(p)")
        and contains(processRuntime, "LockManager.releaseOwned(p)")
        and contains(processRuntime, "TimerManager.clearOperationData(p)"),
        "timer/lock/IPC managers or process lifecycle injection is incomplete")
    check(549,
        contains(timerManagerSource, "local recordsByPid = {}")
        and contains(timerManagerSource, "local owners = {}")
        and contains(lockManagerSource, "local ownedByPid = {}")
        and contains(lockManagerSource, "local waitsByPid = {}")
        and contains(ipcManagerSource, "mailboxes = {}")
        and contains(ipcManagerSource, "pendingRpc = {}")
        and not contains(processRuntime, "p.timers")
        and not contains(processRuntime, "p.lockWait")
        and not contains(processRuntime, "p.locks")
        and not contains(processRuntime, "p.mailbox")
        and not contains(processRuntime, "p.pendingRpc"),
        "manager state has leaked back into process records")
    check(550,
        contains(halRuntimeSource, "DISPLAY_METHODS")
        and contains(halRuntimeSource, "REDSTONE_METHODS")
        and contains(halRuntimeSource, "buildDisplayFacade")
        and contains(halRuntimeSource, "buildRedstoneFacade")
        and not contains(halRuntimeSource, '"redirect"')
        and not contains(halRuntimeSource, '"native"')
        and contains(sources["/boot/kernel/syscall_hal.lua"], 'requireCap("display")')
        and contains(sources["/boot/kernel/syscall_hal.lua"], 'requireCap("hw")'),
        "HAL syscalls do not expose capability-scoped allowlisted facades")
    check(551,
        type(streamPolicySource) == "string"
        and contains(sources["/boot/kernel/pipe_manager.lua"], "StreamLimitPolicy.normalize(maxBytes)")
        and contains(sources["/boot/kernel/syscall_io.lua"], "Bounded readAll requires a read(count) stream")
        and contains(sources["/boot/kernel/syscall_io.lua"], 'return invokeStreamMethod(stdin, "readAll", limit)')
        and contains(sources["/sys/tests/nyx-platform-regression.lua"], "boundedPipePath")
        and contains(sources["/sys/tests/nyx-pipe-lifecycle-test.lua"], 'reader.readAll(5)'),
        "bounded readAll contract or kernel-pipe overflow regression coverage is incomplete")


    local processCatalogSource = sources["/boot/kernel/process_catalog.lua"]
    local syscallProcSource = sources["/boot/kernel/syscall_proc.lua"]
    local processCatalogTestSource = sources["/sys/tests/nyx-process-catalog-test.lua"]
    check(1801,
        type(processCatalogSource) == "string"
        and contains(kernel, 'loadKernelComponent("/boot/kernel/process_catalog.lua")')
        and contains(kernel, "ProcessCatalogFactory({ exitHistoryCapacity = ZOMBIE_MAX })")
        and contains(kernel, "ProcessCatalog.peekNextPid()")
        and contains(kernel, "ProcessCatalog.commitNextPid(pid)")
        and contains(kernel, "ProcessCatalog.abandonPid(pid)")
        and contains(kernel, "ProcessCatalog.addActive(proc)")
        and contains(processCatalogSource, "local pendingPidReservations = {}")
        and contains(processCatalogSource, "local activeByPid = {}")
        and contains(processCatalogSource, "local exitByPid = {}")
        and contains(processCatalogSource, 'PID has no pending allocation reservation')
        and contains(processCatalogSource, "local waitersByTarget = {}")
        and contains(processCatalogSource, "local waitTargetByWaiter = {}"),
        "ProcessCatalog is missing from kernel composition or does not own all identity indexes")

    local migratedSources = {
        kernel, processRuntime, syscallProcSource, syscallIpc,
        sources["/boot/kernel/ipc_manager.lua"],
        sources["/boot/kernel/lock_manager.lua"],
        hostEventManager,
        sources["/boot/kernel/pipe_manager.lua"],
        vfsBoot,
    }
    local identityLeaks = false
    for i = 1, #migratedSources do
        local source = migratedSources[i]
        if contains(source, "SCHED.procs") or contains(source, "SCHED.procOrder")
            or contains(source, "SCHED.exitHistory") or contains(source, "SCHED.exitOrder")
            or contains(source, "SCHED.waiters") or contains(source, "SCHED.nextPid")
            or contains(source, "SCHED.nextExitSequence") or contains(source, "waitingOnPid") then
            identityLeaks = true
            break
        end
    end
    check(1802,
        not identityLeaks,
        "a migrated kernel module still accesses legacy SCHED process identity or wait-graph state")

    check(1803,
        contains(processRuntime, "ProcessCatalog.recordExit(rec)")
        and contains(processRuntime, "ProcessCatalog.takeWaiters(p.pid)")
        and contains(processRuntime, "ProcessCatalog.removeActive(p.pid, p)")
        and contains(processRuntime, "ProcessCatalog.unregisterWaiter(p.pid)")
        and contains(kernel, "ProcessCatalog.getExitSequenceBoundary()"),
        "process exit/wait publication ordering or timer sequence boundary is not owned by ProcessCatalog")

    check(1804,
        contains(syscallProcSource, 'dependency("ProcessCatalog")')
        and contains(syscallProcSource, "ProcessCatalog.registerWaiter(targetPid, proc.pid)")
        and contains(syscallProcSource, "ProcessCatalog.unregisterWaiter(proc.pid, targetPid)")
        and contains(syscallProcSource, "ProcessCatalog.getExitRecord(targetPid)")
        and contains(sources["/boot/kernel/host_event_manager.lua"], "ProcessCatalog.isActive(proc.pid, proc)"),
        "process syscalls or host-event ownership are not using the catalog API")

    check(1805,
        contains(vfsBoot, "ProcessCatalog.listActive()")
        and contains(vfsBoot, "ProcessCatalog.countActive()")
        and contains(vfsBoot, "cpuMs = process.cpuMs")
        and contains(vfsBoot, "quota = QuotaManager.snapshot(process.quotaState)"),
        "VFS does not receive data-only process rows from ProcessCatalog")

    check(1806,
        type(processCatalogTestSource) == "string"
        and contains(processCatalogTestSource, "getExitHistorySnapshot")
        and contains(processCatalogTestSource, "takeWaiters")
        and contains(processCatalogTestSource, "commitNextPid")
        and contains(processCatalogTestSource, "evicted historical PID was republished")
        and contains(processCatalogTestSource, "abandoned PID reservation was reusable")
        and contains(sources["/bin/nyx-debug.lua"], 'id = "process-catalog"'),
        "ProcessCatalog lifecycle regression suite is missing or not registered")

    check(1807,
        contains(sources["/sys/tests/nyx-build-manifest-test.lua"], 'build.expectedFiles == 43')
        and contains(sources["/sys/tests/nyx-build-manifest-test.lua"], 'build.componentAbi == 2')
        and matches(stage0, 'local%s+EXPECTED_COMPONENT_ABI%s*=%s*2')
        and contains(sources["/boot/build.manifest"], "component_abi|2")
        and contains(sources["/sys/tests/nyx-build-manifest-test.lua"], '"process_catalog"')
        and contains(sources["/boot/build.manifest"], "file_count|43")
        and contains(sources["/boot/build.manifest"], "|process_catalog|/boot/kernel/process_catalog.lua|factory|2|"),
        "ProcessCatalog build manifest record, component ABI or expected file count is inconsistent")


    local keymapSource = sources["/lib/keymap.lua"]
    local keymapProfilesSource = sources["/lib/keymap_profiles.lua"]
    local keymapFeaturesSource = sources["/lib/keymap_features.lua"]
    local ttyInputPolicySource = sources["/lib/tty_input_policy.lua"]
    local ttyInputStateSource = sources["/lib/tty_input_state.lua"]
    local ttySource = sources["/sys/modules/tty/init.lua"]
    local keymapTestSource = sources["/sys/tests/nyx-keymap-test.lua"]
    local keymapAppsTestSource = sources["/sys/tests/nyx-keymap-apps-test.lua"]
    local ttyInputTestSource = sources["/sys/tests/nyx-tty-input-test.lua"]
    check(542,
        type(keymapSource) == "string"
        and contains(keymapSource, 'apiVersion = 1')
        and contains(keymapSource, 'function Keymap.create(keys, options)')
        and contains(keymapSource, 'version = "1.5.0"')
        and contains(keymapSource, 'Keybinding collision in context')
        and contains(keymapSource, 'Keymap contexts must be popped in LIFO order')
        and contains(keymapSource, 'suppressedKeyChars')
        and contains(keymapSource, 'paired_char_consumed')
        and contains(keymapSource, 'edge_character_repeat')
        and type(keymapProfilesSource) == "string"
        and contains(keymapProfilesSource, 'version = "1.3.0"')
        and contains(keymapProfilesSource, 'monitor = {')
        and contains(keymapProfilesSource, 'editor = {')
        and contains(keymapSource, 'features = true')
        and contains(keymapSource, 'function Keymap.listFeatures()')
        and type(keymapFeaturesSource) == "string"
        and contains(keymapFeaturesSource, 'searchable = {')
        and contains(keymapFeaturesSource, 'activatable = {')
        and contains(keymapFeaturesSource, 'function Features.get(name)')
        and type(ttyInputPolicySource) == "string"
        and contains(ttyInputPolicySource, 'function Policy.resolveSwitchTarget')
        and contains(ttyInputPolicySource, 'function Policy.isReservedChord')
        and contains(ttyInputPolicySource, 'function Policy.isTerminateChord')
        and type(ttyInputStateSource) == "string"
        and contains(ttyInputStateSource, 'function methods:beginEvent')
        and contains(ttyInputStateSource, 'function methods:bindKeyRoute')
        and contains(ttyInputStateSource, 'function methods:metadataForChar')
        and contains(ttyInputStateSource, 'result.repeated = repeated')
        and contains(ttyInputStateSource, 'result.modifiers = copyModifiers(lastKeyEvent.modifiers)')
        and contains(ttySource, 'sys.lib.require, "tty_input_policy"')
        and contains(ttySource, 'sys.lib.require, "tty_input_state"')
        and contains(ttySource, 'TTYInputPolicy.resolveSwitchTarget')
        and contains(ttySource, 'TTYInputPolicy.isReservedChord')
        and contains(ttySource, 'inputState:beginEvent(ev)')
        and contains(ttySource, 'shift = modifiers.shift')
        and contains(ttySource, 'type(p1) == "string" and #p1 > 0')
        and contains(ttySource, 'if pairedChar then')
        and contains(ttySource, 'if type(p1) == "string" then')
        and contains(ttySource, 'TTYInputPolicy.isTerminateChord')
        and type(keymapTestSource) == "string"
        and contains(keymapTestSource, 'sys.lib.require("keymap")')
        and contains(keymapTestSource, 'modifiers = { shift = true }')
        and type(keymapAppsTestSource) == "string"
        and contains(keymapAppsTestSource, 'profile = "searchable_list"')
        and contains(keymapAppsTestSource, 'profile = "monitor"')
        and contains(keymapAppsTestSource, 'profile = "editor"')
        and type(ttyInputTestSource) == "string"
        and contains(ttyInputTestSource, 'sys.lib.require("tty_input_state")')
        and contains(sources["/bin/nyx-debug.lua"], '"/sys/tests/nyx-commandbar-test.lua"')
        and contains(sources["/bin/nyx-debug.lua"], '"/sys/tests/nyx-keymap-test.lua"')
        and contains(sources["/bin/nyx-debug.lua"], '"/sys/tests/nyx-keymap-apps-test.lua"')
        and contains(sources["/bin/nyx-debug.lua"], '"/sys/tests/nyx-tty-input-test.lua"'),
        "shared keymap engine, TTY input-state contract, or diagnostic tests are incomplete")

    check(543,
        contains(sources["/bin/top.lua"], 'keymap:resolve(')
        and contains(sources["/bin/sysmon.lua"], 'keymap:resolve(')
        and contains(sources["/bin/man.lua"], 'keymap:resolve(')
        and contains(sources["/bin/nyx-debug.lua"], 'keymap:resolve(')
        and contains(sources["/bin/edit.lua"], 'editorKeymap:resolve(')
        and contains(sources["/bin/man.lua"], 'status == "suppressed"')
        and contains(sources["/bin/edit.lua"], 'status == "suppressed"')
        and contains(sources["/lib/sysmon_layout.lua"], 'function M.footerCommands(hints)'),
        "one or more interactive applications bypass the shared keymap contract")

    local uiSource = sources["/lib/ui.lua"]
    local catalogSource = sources["/lib/manual_catalog.lua"]
    check(541,
        contains(shellSource, '["man.lua"] = true')
        and contains(sources["/bin/man.lua"], 'sys.lib.require, "ui"')
        and contains(sources["/bin/man.lua"], 'sys.lib.require, "manual_catalog"')
        and contains(sources["/bin/man.lua"], '["APPLICATIONS (/bin)"] = "Apps"')
        and contains(sources["/bin/man.lua"], '["GUIDES"] = "Guides"')
        and contains(uiSource, 'version = "1.6.2"')
        and contains(uiSource, 'apiVersion = 1')
        and contains(uiSource, "function ui:drawViewport")
        and contains(uiSource, "function ui:layoutCommandBar")
        and contains(uiSource, "function ui:drawCommandBar")
        and contains(uiSource, "source.clickable == true")
        and contains(catalogSource, "application_ui = {"),
        "man is not registered as a foreground application using the shared UI toolkit and catalog")

    local builtinSource = sources["/lib/shell_builtins.lua"]
    local runnerSource = sources["/sys/modules/shell/builtin_runner.lua"]
    check(530,
        contains(builtinSource, "commands.echo = function")
        and contains(builtinSource, "commands.printf = function")
        and not contains(builtinSource, "commands.which = function")
        and contains(builtinSource, "commands.type = function")
        and contains(shellSource, "nativeCommands.jobs = function")
        and contains(shellSource, "nativeCommands.fg = function")
        and contains(shellSource, "nativeCommands.bg = function")
        and contains(shellSource, "nativeCommands.wait = function")
        and contains(shellSource, "shellNativeCommands[cmd]"),
        "0.5.18 shell command layers are incomplete")

    local fgStart = shellSource:find("nativeCommands.fg = function", 1, true)
    local fgEnd = fgStart and shellSource:find("local function waitForBackgroundJob", fgStart, true)
    local fgSource = fgStart and fgEnd and shellSource:sub(fgStart, fgEnd - 1) or ""
    local ttyAttachAt = fgSource:find("currentTTY.attach", 1, true)
    local outputRouteAt = fgSource:find("setJobOutputMode(job, true)", 1, true)
    local resumeAt = fgSource:find("sys.proc.signal", 1, true)
    check(531,
        ttyAttachAt ~= nil and outputRouteAt ~= nil and resumeAt ~= nil
        and ttyAttachAt < outputRouteAt and outputRouteAt < resumeAt,
        "fg must attach TTY and restore output routes before SIGCONT")

    check(532,
        contains(shellSource, "local resolvedPath = nil")
        and contains(shellSource, "local procReadCapability = resolvedPath and procReadCapabilities[resolvedPath]"),
        "pipeline builtin capability delegation does not resolve command paths")

    check(533,
        contains(builtinSource, 'resolved == "/"')
        and contains(builtinSource, 'is a directory (use -r)')
        and contains(builtinSource, 'arg == "--recursive"'),
        "rm does not enforce explicit recursive directory deletion and root protection")

    check(534,
        contains(runnerSource, "commandResult = command(sys, args, ctx)")
        and contains(runnerSource, "commandResult == false and 1 or 0")
        and contains(sources["/bin/nyx-debug.lua"] or "", "nyx-shell-command-test.lua"),
        "shared builtin result status or runtime test registration is missing")

    local routerDeclarationAt = shellSource:find("local finalOut = plan.background and backgroundSink or ttyOut", 1, true)
    local stdoutRouterAt = shellSource:find("local stdoutRouter = makeJobOutputRouter(ttyOut)", 1, true)
    check(535,
        contains(shellSource, "local function makeJobOutputRouter(foregroundTarget)")
        and contains(shellSource, "currentTarget = foregroundTarget")
        and contains(shellSource, "currentTarget = backgroundSink")
        and contains(shellSource, "ioRouters = ioRouters or {}")
        and contains(shellSource, "setJobOutputMode(job, true)")
        and contains(shellSource, "setJobOutputMode(job, false)")
        and routerDeclarationAt ~= nil and stdoutRouterAt ~= nil
        and routerDeclarationAt < stdoutRouterAt,
        "background stdout/stderr routers are not safely switchable or initialized")
    check(536,
        contains(shellSource, 'for _, job in ipairs(completedJobs) do targets[#targets + 1] = job end')
        and contains(shellSource, 'job.ioRouters = nil')
        and contains(shellSource, 'local function latestActiveJob()')
        and not contains(shellSource, 'results = {},'),
        "wait/default job selection or completed-job resource cleanup is inconsistent")
    check(537,
        contains(shellSource, 'if cmd == "type" then')
        and contains(shellSource, 'if cmd == "fg" or cmd == "bg" or cmd == "wait" then')
        and contains(shellSource, 'candidates[#candidates + 1] = "%" .. tostring(job.id)'),
        "shell completion does not expose command names and session-local job selectors")
    check(538,
        contains(runnerSource, "setmetatable(stdout")
        and contains(runnerSource, 'if key == "isTTY" then return sys.io.isTTY() end')
        and not contains(runnerSource, "isTTY = sys.io.isTTY()"),
        "builtin runner must observe foreground TTY routing changes dynamically")
    check(539,
        contains(builtinSource, "lookupCommand = function(sys, name)")
        and contains(builtinSource, "lookupCommand = lookupCommand")
        and contains(builtinSource, "local localExistsOK, localExists = pcall(sys.fs.exists, resolved)")
        and contains(shellSource, "builtinLibrary.lookupCommand")
        and not contains(shellSource, 'local binPath = "/bin/" .. cmd .. ".lua"'),
        "shell and type must share one command-resolution implementation")
    check(540,
        contains(catalogSource, "local MANUAL_DOCS = {")
        and contains(catalogSource, "local MANUAL_SECTIONS = {")
        and contains(catalogSource, 'local function copyData(value)')
        and contains(catalogSource, 'local function buildCategories()')
        and contains(catalogSource, 'local function getSnapshot()')
        and contains(catalogSource, 'return { getSnapshot = getSnapshot }')
        and contains(catalogSource, 'categories = buildCategories()')
        and not contains(catalogSource, 'help = {')
        and not contains(builtinSource, 'commands.help = function')
        and contains(shellSource, 'if cmd == "type" then')
        and not contains(shellSource, 'cmd == "help"')
        and not contains(shellSource, 'cmd == "which"'),
        "man must be the sole documentation UI and command completion must not expose removed commands")

    local validated, validationErr =
        manager.validate(rawManifest)

    check(203,
        type(validated) == "table", validationErr)

    assert(type(validated) == "table",
        "!")

    check(209,
        #validated == 6, #validated)

    local expectedNames = {
        "tty",
        "hwmond",
        "shell-tty1",
        "shell-tty2",
        "shell-tty3",
        "shell-tty4",
    }

    local namesOK = #validated == #expectedNames

    for i, expected in ipairs(expectedNames) do
        if not validated[i] or validated[i].name ~= expected then
            namesOK = false
        end
    end

    check(229,
        namesOK)

    check(232,
        validated ~= rawManifest
        and validated[1] ~= rawManifest[1]
        and validated[1].caps ~= rawManifest[1].caps)

    local allEntriesExist = true

    for _, config in ipairs(validated) do
        if not validEntry(config) then
            allEntriesExist = false

        end
    end

    check(246,
        allEntriesExist)

    local policyEnv = {
        type = type,
        error = error,
        pairs = pairs,
        ipairs = ipairs,
        tostring = tostring,
        math = math,
    }

    local policyChunk = assert(load(
        sources["/boot/service_policy.lua"],
        "@/boot/service_policy.lua",
        "t",
        policyEnv
    ))

    local policyFactory = policyChunk()
    local policy = policyFactory()

    local allPoliciesValid = true

    for _, config in ipairs(validated) do
        local ok, settings, err =
            pcall(policy.restartSettings, config)

        if not ok or type(settings) ~= "table" then
            allPoliciesValid = false

        end
    end

    check(280,
        allPoliciesValid)

    check(283,
        reject(manager, {
            { name = "bad", entry = "bin/test.lua" }
        }, "invalid absolute entry path"))

    check(288,
        reject(manager, {
            { name = "bad", entry = "/bin/../etc/modules.json" }
        }, "invalid absolute entry path"))

    check(293,
        reject(manager, {
            { name = "alpha", entry = "/bin/a.lua" },
            { name = "alpha", entry = "/bin/b.lua" },
        }, "duplicate service name"))

    check(299,
        reject(manager, {
            { name = "supervisor", entry = "/bin/a.lua" }
        }, "reserved by the NyxOS kernel"))

    check(304,
        reject(manager, {
            { name = "custom", entry = "/bin/a.lua",
                provides = "supervisor" }
        }, "reserved provider name"))

    check(310,
        reject(manager, {
            { name = "custom", entry = "/bin/a.lua",
                caps = { root = true } }
        }, "unknown or non-delegable capability"))

    check(316,
        reject(manager, {
            { name = "custom", entry = "/bin/a.lua",
                malicious = true }
        }, "unknown service field"))

    check(322,
        reject(manager, {
            { name = "custom", entry = "/bin/a.lua",
                depends = {
                    [1] = "one",
                    [3] = "three",
                }
            }
        }, "depends must not contain holes"))

    local smallFactory = managerFactory

    local smallManager = smallFactory({
        maxServices = 2,
    })

    local tooMany = {
        { name = "one", entry = "/bin/one.lua" },
        { name = "two", entry = "/bin/two.lua" },
        { name = "three", entry = "/bin/three.lua" },
    }

    check(344,
        reject(smallManager, tooMany,
            "manifest exceeds its entry limit"))

    local entryManager = smallFactory({
        maxEntries = 1,
    })

    check(352,
        reject(entryManager, {
            { name = "test", entry = "/bin/test.lua" }
        }, "manifest entry budget exceeded"))

    local depthManager = smallFactory({
        maxDepth = 2,
    })

    check(361,
        reject(depthManager, {
            {
                name = "test",
                entry = "/bin/test.lua",
                restart_backoff = {
                    initial = 1,
                    maximum = 2,
                },
            }
        }, "maximum nesting depth exceeded"))

    local stringManager = smallFactory({
        maxStringBytes = 3,
    })

    check(377,
        reject(stringManager, {
            { name = "test", entry = "/x" }
        }, "string budget exceeded"))

    local cyclic = {}
    cyclic.self = cyclic

    local cyclicOK, cyclicErr = reject(manager, {
        {
            name = "cyclic",
            entry = "/bin/test.lua",
            args = cyclic,
        }
    }, "cyclic table")

    check(393,
        cyclicOK, cyclicErr)

    local decorated = setmetatable({
        name = "decorated",
        entry = "/bin/test.lua",
    }, {})

    check(401,
        reject(manager, { decorated },
            "must not have metatables"))

    local invalidPrimary = {
        { name = "broken", entry = "../escape.lua" }
    }

    local validRecovery = {
        {
            name = "recovery-shell",
            entry = "/sys/tests/nyx-platform-regression.lua",
            restart = "always",
            priority = "NORMAL",
        }
    }

    local selected, usedRecovery, originalError =
        manager.validateOrFallback(
            invalidPrimary,
            validRecovery,
            nil
        )

    check(425,
        type(selected) == "table"
        and usedRecovery == true
        and #selected == 1
        and selected[1].name == "recovery-shell")

    check(431,
        contains(originalError, "invalid absolute entry path"),
        originalError)

    local noManifest, fallbackUsed, bothErrors =
        manager.validateOrFallback(
            invalidPrimary,
            {
                { name = "broken-fallback", entry = "relative.lua" }
            },
            nil
        )

    check(444,
        noManifest == nil
        and fallbackUsed == false
        and contains(bothErrors, "Recovery manifest is invalid"))

    local recovery = sys.fs.recoveryStatus()

    assert(type(recovery) == "table",
        "!")

    local countersValid =
        nonNegativeNumber(recovery.scanned)
        and nonNegativeNumber(recovery.restored)
        and nonNegativeNumber(recovery.preserved)
        and nonNegativeNumber(recovery.ambiguous)
        and nonNegativeNumber(recovery.failed)
        and type(recovery.incomplete) == "boolean"

    check(462,
        countersValid)

    check(465,
        type(recovery.issues) == "table"
        and type(recovery.mounts) == "table"
        and #recovery.mounts >= 1)

    local mountRecordsValid = true

    for _, mount in ipairs(recovery.mounts or {}) do
        if type(mount.path) ~= "string"
            or not nonNegativeNumber(mount.scanned)
            or not nonNegativeNumber(mount.restored)
            or not nonNegativeNumber(mount.failed) then

            mountRecordsValid = false
        end
    end

    check(482,
        mountRecordsValid)

    local procRecovery = readFile("/proc/recovery")

    check(487,
        contains(procRecovery, "VFS RECOVERY"))

    check(490,
        contains(procRecovery,
            "scanned=" .. tostring(recovery.scanned)))

    check(494,
        contains(procRecovery,
            "restored=" .. tostring(recovery.restored)))

    check(498,
        contains(procRecovery,
            "incomplete=" .. tostring(recovery.incomplete == true)))


    local metricsOK, metrics = pcall(sys.monitor.snapshot)
    local build = metricsOK and type(metrics) == "table" and metrics.build or nil
    check(560,
        type(build) == "table"
        and build.buildId == "nyxos-0.5.23"
        and build.kernelVersion == "NyxOS 0.5.23"
        and build.stage1Version == "0.2.5"
        and build.stage1Abi == 2 and build.kernelAbi == 3
        and build.manifestSchema == 1
        and build.complete == true
        and build.expectedFiles == 43
        and build.verifiedFiles == build.expectedFiles
        and contains(table.concat(build.verifiedIds or {}, ","), "pid1")
        and contains(table.concat(build.verifiedIds or {}, ","), "service_policy")
        and contains(table.concat(build.verifiedIds or {}, ","), "manifest_manager")
        and type(build.manifestSha256) == "string"
        and #build.manifestSha256 == 64,
        "runtime build manifest verification is incomplete")

    check(561,
        contains(stage0, 'local EXPECTED_MANIFEST_SHA256 =')
        and contains(stage0, 'parseBuildManifest(source)')
        and contains(stage0, 'nativePcall(sha256, stage1Src)')
        and contains(stage1, 'Kernel deployment integrity check failed')
        and contains(kernel, 'Build SHA-256 mismatch for ')
        and contains(kernel, 'Build component ABI mismatch for ')
        and contains(kernel, 'Boot component load-order violation: '),
        "Stage-0/Stage-1/kernel build integrity chain is incomplete")

    check(562,
        contains(sources["/boot/build.manifest"], "NYXOS-BUILD-MANIFEST|1")
        and contains(sources["/boot/build.manifest"], "build_id|nyxos-0.5.23")
        and contains(sources["/boot/build.manifest"], "file_count|43")
        and contains(kernel, 'build = buildIntegritySnapshot()')
        and contains(sources["/sys/tests/nyx-build-manifest-test.lua"], 'build.complete == true')
        and contains(sources["/bin/nyx-debug.lua"], 'id = "build-manifest"'),
        "build manifest or runtime integrity diagnostics are missing")

    local halRuntime = sources["/boot/kernel/hal_runtime.lua"]
    local peripheralHandler = sources["/boot/kernel/peripheral_event_handler.lua"]
    check(563,
        contains(halRuntime, "classifyPeripheral = classifyPeripheral")
        and contains(kernel, "classifyPeripheral = HalRuntime.classifyPeripheral")
        and contains(kernel, 'local PeripheralEventHandlerFactory = loadKernelComponent(')
        and contains(kernel, '"/boot/kernel/peripheral_event_handler.lua")')
        and contains(peripheralHandler, 'StorageMounts.mount')
        and contains(peripheralHandler, 'StorageMounts.unmount'),
        "HAL classifier export or production hotplug handler wiring drifted")

    check(564,
        contains(kernel, "PeripheralEventHandler.attach, ev[2]")
        and contains(kernel, "PeripheralEventHandler.detach, ev[2]")
        and not contains(kernel, "pcall(classifyPeripheral, side)"),
        "kernel hotplug path bypasses the explicit peripheral event handler")

    local recoveryNormalizePos = syscallFs:find(
        "local safeTarget, safeOptions = normalizeRecoveryArguments", 1, true)
    local recoveryCallPos = recoveryNormalizePos
        and syscallFs:find("return getVFS().recover(safeTarget, safeOptions, {",
            recoveryNormalizePos + 1, true) or nil
    local recoverySource = ""
    if recoveryNormalizePos and recoveryCallPos then
        local recoveryEnd = syscallFs:find("\n            end,", recoveryCallPos, true)
        recoverySource = syscallFs:sub(recoveryNormalizePos, recoveryEnd or #syscallFs)
    end
    check(565,
        matches(syscallFs, 'local%s+MAX_VFS_PATH_BYTES%s*=%s*1024')
        and contains(syscallFs, "local VALID_FILE_MODES = {")
        and contains(syscallFs, "getmetatable(options) ~= nil")
        and contains(syscallFs, "VFS recovery maxEntries")
        and contains(syscallFs, "VFS recovery maxDepth")
        and recoveryNormalizePos ~= nil and recoveryCallPos ~= nil
        and recoveryCallPos > recoveryNormalizePos
        and contains(recoverySource, "ownerPid = proc.pid")
        and contains(recoverySource, "isOwnerAlive = isProcessAlive")
        and contains(recoverySource, "yieldProcess()")
        and contains(recoverySource, "atomicSection = withVfsAtomicSection")
        and not contains(recoverySource, "withVfsAtomicSection(function()"),
        "VFS recovery must be normalized first and yield between narrow atomic mutations")

    check(566,
        contains(sources["/boot/kernel/syscall_proc.lua"],
            'Working directory path must be a string')
        and contains(sources["/boot/kernel/syscall_proc.lua"],
            'path:find("[%c%z]")')
        and contains(syscallFs,
            'VFS write expects a string or number')
        and contains(syscallFs,
            'VFS writeLine expects a string or number'),
        "VFS and process cwd syscall boundaries permit caller metamethods in critical code")

    check(567,
        contains(sources["/bin/nyx-debug.lua"],
            'args = test.foreground and { "--nyx-debug-foreground-gate" } or nil')
        and contains(sources["/bin/nyx-debug.lua"],
            'pid, "nyx-debug.foreground-ready", { pid = pid }')
        and contains(sources["/sys/tests/nyx-tty-test.lua"],
            'sys.ipc.recv(nil, "nyx-debug.foreground-ready")')
        and contains(sources["/sys/tests/nyx-tty-test.lua"],
            'ready.from == me.ppid')
        and contains(sources["/sys/tests/nyx-tty-test.lua"],
            'ready.payload.pid == me.pid'),
        "foreground TTY diagnostics must wait for the parent IPC gate before accessing TTY")

end, function(err)
    return tostring(err)
end)

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

if runOK and passed then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
