-- VFS bootstrap adapter. It constructs the VFS using the existing kernel
-- NYXOS-FILE id=vfs_boot kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local loadVfsBootstrapChunk = ctx.loadVfsBootstrapChunk
    local host = ctx.host
    local uptime = ctx.uptime
    local KERNEL_VERSION = ctx.KERNEL_VERSION
    local klogBuf = ctx.klogBuf
    local SchedulerMetrics = assert(ctx.SchedulerMetrics, "VFS bootstrap requires SchedulerMetrics")
    local ProcessCatalog = assert(ctx.ProcessCatalog, "VFS bootstrap requires ProcessCatalog")
    local PRIORITY_NAMES = ctx.PRIORITY_NAMES
    local getLocks = ctx.getLocks
    if type(getLocks) ~= "function" then error("VFS bootstrap requires getLocks", 2) end
    local HAL = ctx.HAL
    local collectResourceDiagnostics = ctx.collectResourceDiagnostics
    local ReadyQueue = ctx.ReadyQueue
    local collectIpcDiagnostics = ctx.collectIpcDiagnostics
    local QuotaManager = ctx.QuotaManager
    local collectSystemMetrics = ctx.collectSystemMetrics
    local getVfs = ctx.getVfs

    local function initVFS()
        local vfsChunk = loadVfsBootstrapChunk("/sys/vfs/init.lua")

        local vfsOk, vfsResult = pcall(vfsChunk, {
            hostFs = host.fs,
            getUptime = uptime,
            getVersion = function() return KERNEL_VERSION end,
            getKlog = function() return klogBuf end,
            getProcs = function()
                local out = {}
                for _, process in ipairs(ProcessCatalog.listActive()) do
                    out[#out + 1] = {
                        pid = process.pid,
                        ppid = process.ppid,
                        name = process.name,
                        state = process.readyQueued and "ready" or process.state,
                        priority = process.priority,
                        cpuMs = process.cpuMs,
                    }
                end
                return out
            end,
            getStats = function()
                return {
                    uptime = uptime(),
                    procCount = ProcessCatalog.countActive(),
                    totalResumes = SchedulerMetrics.totalResumes,
                    totalCpuMs = SchedulerMetrics.totalCpuMs,
                    totalEvents = SchedulerMetrics.totalEvents,
                    priorityNames = PRIORITY_NAMES,
                }
            end,
            getLocks = getLocks,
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
                for _, process in ipairs(ProcessCatalog.listActive()) do
                    out.processes[#out.processes + 1] = {
                        pid = process.pid, name = process.name,
                        quota = QuotaManager.snapshot(process.quotaState),
                    }
                end
                return out
            end,
            getMetrics = collectSystemMetrics,
            getRecovery = function() local currentVfs = getVfs(); return currentVfs and currentVfs.recoveryStatus() or {} end,
        })
        if not vfsOk or type(vfsResult) ~= "table" then
            error("VFS initialization failed: " .. tostring(vfsResult))
        end
        return vfsResult
    end


    return initVFS
end
