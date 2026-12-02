-- Per-process syscall API composer. Individual syscall domains live in
-- NYXOS-FILE id=syscall_api kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing syscall API dependency: " .. name, 2)
        end
        return value
    end

    local CapabilityPolicy = dependency("CapabilityPolicy")
    local KERNEL_VERSION = dependency("KERNEL_VERSION")
    local KEYS = dependency("KEYS")
    local PRIORITY = dependency("PRIORITY")
    local SIGNALS = dependency("SIGNALS")
    local readonlyView = dependency("readonlyView")
    local buildIoSyscall = dependency("buildIoSyscall")
    local buildProcSyscall = dependency("buildProcSyscall")
    local buildIpcSyscall = dependency("buildIpcSyscall")
    local buildLockSyscall = dependency("buildLockSyscall")
    local buildLibSyscall = dependency("buildLibSyscall")
    local buildRegistrySyscall = dependency("buildRegistrySyscall")
    local buildFsSyscall = dependency("buildFsSyscall")
    local buildHalSyscall = dependency("buildHalSyscall")
    local buildMonitorSyscall = dependency("buildMonitorSyscall")
    local buildSystemSyscall = dependency("buildSystemSyscall")
    local initServices = dependency("initServices")

    local function buildSyscallAPI(proc)
        if type(proc) ~= "table" then
            error("Syscall API builder requires a process record", 2)
        end

        local function hasCap(cap)
            return CapabilityPolicy.has(proc.caps, cap)
        end
        local function requireCap(cap)
            if not hasCap(cap) then
                error("Permission denied: missing capability '" .. cap .. "'", 3)
            end
        end

        local sys = {}
        sys.version = KERNEL_VERSION
        sys.keys = readonlyView(KEYS)
        sys.signals = readonlyView(SIGNALS)
        sys.priority = readonlyView(PRIORITY)
        local systemApi = buildSystemSyscall(proc, requireCap)
        sys.time = systemApi.time
        sys.log = systemApi.log
        sys.proc = buildProcSyscall(proc, hasCap, requireCap)
        sys.io = buildIoSyscall(proc)
        sys.ipc = buildIpcSyscall(proc, requireCap)
        sys.lock = buildLockSyscall(proc)
        sys.lib = buildLibSyscall(proc, requireCap)
        sys.registry = buildRegistrySyscall(proc, hasCap, requireCap)
        sys.fs = buildFsSyscall(proc, hasCap, requireCap)
        sys.hal = buildHalSyscall(proc, hasCap, requireCap)
        sys.monitor = buildMonitorSyscall(proc, requireCap)
        sys.power = systemApi.power

        if proc.bootstrap == true then
            sys.init = readonlyView({
                servicePolicy = readonlyView(initServices.servicePolicy),
                manifestManager = readonlyView(initServices.manifestManager),
            })
        end

        return readonlyView(sys)
    end

    return buildSyscallAPI
end
