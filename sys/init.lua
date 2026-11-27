-- /sys/init.lua | PID 1 - Init & Service Supervisor v0.3.2.1
local sys = ...

local CONFIG_PATH = "/etc/modules.lua"
local services = {}
local serviceOrder = {}
local providers = {}
local pidToSvc = {}
local recoveryMode = false
local manifestError = nil

local function loadServicePolicy()
    local handle, openErr = sys.fs.open("/boot/service_policy.lua", "r")
    if not handle then
        error("Missing service policy component: /boot/service_policy.lua (" .. tostring(openErr) .. ")")
    end
    local readOk, source = pcall(function() return handle.readAll() end)
    local closeOk, closeErr = pcall(function() return handle.close() end)
    if not readOk then error("Cannot read service policy component: " .. tostring(source)) end
    if not closeOk or closeErr == false then
        error("Cannot close service policy component: " .. tostring(closeErr))
    end
    local policyEnv = {
        type = type, error = error, pairs = pairs, ipairs = ipairs,
        tostring = tostring, math = math,
    }
    local chunk, compileErr = load(source, "@/boot/service_policy.lua", "t", policyEnv)
    if not chunk then error("Service policy syntax error: " .. tostring(compileErr)) end
    local chunkOk, factory = pcall(chunk)
    if not chunkOk or type(factory) ~= "function" then
        error("Service policy factory failed: " .. tostring(factory))
    end
    local policyOk, policy = pcall(factory)
    if not policyOk or type(policy) ~= "table" then
        error("Service policy initialization failed: " .. tostring(policy))
    end
    return policy
end

local ServicePolicy = loadServicePolicy()

local function loadManifestManager()
    local handle, openErr = sys.fs.open("/boot/manifest_manager.lua", "r")
    if not handle then
        error("Missing manifest manager component: /boot/manifest_manager.lua (" .. tostring(openErr) .. ")")
    end
    local readOk, source = pcall(function() return handle.readAll() end)
    local closeOk, closeResult = pcall(function() return handle.close() end)
    if not readOk then error("Cannot read manifest manager: " .. tostring(source)) end
    if not closeOk or closeResult == false then
        error("Cannot close manifest manager: " .. tostring(closeResult))
    end
    local componentEnv = {
        type = type, error = error, pairs = pairs, ipairs = ipairs,
        next = next, getmetatable = getmetatable, tostring = tostring,
        pcall = pcall, math = math,
    }
    local chunk, compileErr = load(source, "@/boot/manifest_manager.lua", "t", componentEnv)
    if not chunk then error("Manifest manager syntax error: " .. tostring(compileErr)) end
    local chunkOk, factory = pcall(chunk)
    if not chunkOk or type(factory) ~= "function" then
        error("Manifest manager factory failed: " .. tostring(factory))
    end
    local managerOk, manager = pcall(factory)
    if not managerOk or type(manager) ~= "table" or type(manager.validate) ~= "function" then
        error("Manifest manager initialization failed: " .. tostring(manager))
    end
    return manager
end

local ManifestManager = loadManifestManager()
local dependencyGraph = {}
local serviceGraphError = nil
local DEFAULT_READINESS_TIMEOUT = 3
local RESTART_WINDOW_SECONDS = 60

local function loadManifest()
    local h, err = sys.fs.open(CONFIG_PATH, "r")
    if not h then return nil, "Cannot open " .. CONFIG_PATH .. ": " .. tostring(err) end

    local readOk, src = pcall(function() return h.readAll() end)
    local closeOk, closeResult = pcall(function() return h.close() end)
    if not readOk then return nil, "Cannot read " .. CONFIG_PATH .. ": " .. tostring(src) end
    if not closeOk or closeResult == false then
        return nil, "Cannot close " .. CONFIG_PATH .. ": " .. tostring(closeResult)
    end
    if type(src) ~= "string" then return nil, "Manifest source is not text" end

    -- The manifest receives an empty data-only environment; no sys/root APIs.
    local fn, compileErr = load(src, "@" .. CONFIG_PATH, "t", {})
    if not fn then return nil, "Syntax error in " .. CONFIG_PATH .. ": " .. tostring(compileErr) end
    local ok, raw = pcall(fn)
    if not ok then return nil, "Manifest evaluation failed: " .. tostring(raw) end

    return raw
end

local function validateManifestEntries(manifest)
    for _, config in ipairs(manifest) do
        local existsOk, exists = pcall(sys.fs.exists, config.entry)
        local dirOk, isDir = pcall(sys.fs.isDir, config.entry)
        if not existsOk or not dirOk then
            return false, "Cannot inspect service entry for " .. config.name
        end
        if not exists or isDir then
            return false, "Service entry for " .. config.name .. " is missing or not a file: " .. config.entry
        end
        local settings, settingsErr = ServicePolicy.restartSettings(config)
        if not settings then
            return false, "Invalid restart policy for " .. config.name .. ": " .. tostring(settingsErr)
        end
    end
    return true
end

local RECOVERY_MANIFEST = {
    {
        name = "tty",
        entry = "/sys/modules/tty/init.lua",
        provides = "tty",
        priority = "REALTIME",
        restart = "always",
        caps = { display = true, event_input = true, signal = true },
    },
    {
        name = "recovery-shell",
        entry = "/sys/modules/shell/init.lua",
        depends = { "tty" },
        priority = "NORMAL",
        restart = "always",
        tty = 1,
        -- Recovery shell can repair protected configuration, but receives no
        -- root, mount, network, hardware, or power authority.
        caps = { fs_sys = true, signal = true, proc_inspect = true,
            log_read = true, monitor_read = true },
    },
}

local function dependencyEntryReady(name, providerService)
    if not sys.registry.get(name) then return false end
    if providerService then
        local owner, serviceIdentity = sys.registry.owner(name)
        local expectedIdentity = providerService.cfg and providerService.cfg.name or nil
        return providerService.pid ~= nil and owner == providerService.pid
            and serviceIdentity == expectedIdentity
    end
    -- External providers are intentionally supported when not declared by
    -- this manifest; they cannot claim names reserved for manifest services.
    return true
end

local function waitForService(depName, timeoutSec, provSvc)
    if dependencyEntryReady(depName, provSvc) then return true end
    local deadline = sys.time.uptime() + (timeoutSec or 3)
    while true do
        if provSvc and provSvc.pid and not sys.proc.isAlive(provSvc.pid) then
            return false
        end
        local remaining = deadline - sys.time.uptime()
        if remaining <= 0 then return false end
        sys.ipc.recv(math.min(remaining, 0.25), "registry.registered")
        if dependencyEntryReady(depName, provSvc) then return true end
    end
end

local function startService(name, startingSet)
    local svc = services[name]
    if not svc then return false, "Unknown service: " .. tostring(name) end
    if serviceGraphError then
        return false, "Invalid service dependency graph: " .. tostring(serviceGraphError)
    end
    if svc.restartSettingsError then
        return false, "Invalid service restart configuration: " .. tostring(svc.restartSettingsError)
    end

    if svc.pid then
        local existingPid = svc.pid
        if sys.proc.isAlive(existingPid) then
            if svc.status == "running" then
                return true, existingPid
            end
            return false, "Service " .. name .. " still has live PID " .. tostring(existingPid)
                .. " (status: " .. tostring(svc.status) .. ")"
        end
        pidToSvc[existingPid] = nil
        svc.pid = nil
        if svc.status == "running" or svc.status == "stop-failed" then
            svc.status = "exited"
        end
    end

    startingSet = startingSet or {}
    if startingSet[name] then
        return false, "Circular dependency involving: " .. tostring(name)
    end
    startingSet[name] = true

    local function finish(ok, res, failureKind)
        startingSet[name] = nil
        return ok, res, failureKind
    end

    if type(svc.cfg.depends) == "table" then
        for _, dep in ipairs(svc.cfg.depends) do
            local provName = providers[dep]
            local provSvc = provName and services[provName] or nil
            if not dependencyEntryReady(dep, provSvc) then
                if provSvc then
                    if provSvc.status == "failed" or provSvc.status == "crashed"
                        or provSvc.status == "crash-loop" or provSvc.status == "dep-failed"
                        or provSvc.status == "backoff" then
                        svc.status = "dep-failed"
                        svc.lastErr = "Dependency unavailable: " .. dep .. " (" .. tostring(provSvc.status) .. ")"
                        sys.log.err("INIT", "Service " .. name .. " failed fast (dependency " .. dep .. " is " .. provSvc.status .. ")")
                        return finish(false, svc.lastErr)
                    elseif provSvc.status == "stopped" then
                        if not provSvc.manualStop and provSvc.cfg.enabled ~= false then
                            local okDep, errDep = startService(provName, startingSet)
                            if not okDep then
                                svc.status = "dep-failed"
                                svc.lastErr = "Dependency failed: " .. dep .. " (" .. tostring(errDep) .. ")"
                                sys.log.err("INIT", "Service " .. name .. " missing dependency: " .. dep)
                                return finish(false, svc.lastErr)
                            end
                        else
                            svc.status = "dep-failed"
                            svc.lastErr = "Dependency stopped: " .. dep
                            sys.log.err("INIT", "Service " .. name .. " dependency stopped: " .. dep)
                            return finish(false, svc.lastErr)
                        end
                    end
                end

                if not waitForService(dep, 3, provSvc) then
                    svc.status = "dep-failed"
                    svc.lastErr = "Missing dependency: " .. dep
                    sys.log.err("INIT", "Service " .. name .. " missing dependency: " .. dep)
                    return finish(false, svc.lastErr)
                end
            end
        end
    end

    local spawnCallOk, pid, err = pcall(sys.proc.spawn, name, svc.cfg.entry, {
        tty = svc.cfg.tty or 1,
        serviceName = name,
        priority = svc.cfg.priority or sys.priority.NORMAL,
        caps = svc.cfg.caps or {},
        args = svc.cfg.args or {},
        limits = svc.cfg.limits,
    })
    if not spawnCallOk then
        err = pid
        pid = nil
    end
    if not pid then
        svc.status = "failed"
        svc.lastErr = err
        svc.nextRestartAt = nil
        sys.log.err("INIT", "Failed to start " .. name .. ": " .. tostring(err))
        return finish(false, err, "spawn")
    end

    local now = sys.time.uptime()
    svc.pid = pid
    svc.status = "running"
    svc.lastErr = nil
    svc.startedAt = now
    svc.lastStartedAt = now
    svc.nextRestartAt = nil
    svc.dependencyBlocked = false
    pidToSvc[pid] = name
    return finish(true, pid)
end

local function stopOneService(name, mode, reason)
    local svc = services[name]
    if not svc then return false, "Unknown service: " .. tostring(name) end

    if mode == "manual" then
        svc.manualStop = true
        svc.dependencyBlocked = false
    elseif mode == "dependency" then
        svc.dependencyBlocked = true
    end
    svc.nextRestartAt = nil

    local pid = svc.pid
    if pid then
        if sys.proc.isAlive(pid) then
            local termCallOk, termSent, termErr = pcall(sys.proc.signal, pid, sys.signals.SIGTERM)
            if not termCallOk then
                termErr = termSent
                termSent = false
            end

            if sys.proc.isAlive(pid) then
                -- SIGTERM is cooperative. Give the service a bounded interval
                -- to clean up, then use SIGKILL if it is still alive.
                pcall(sys.proc.wait, pid, 0.5)
            end

            if sys.proc.isAlive(pid) then
                local killCallOk, killSent, killErr = pcall(sys.proc.signal, pid, sys.signals.SIGKILL)
                if not killCallOk then
                    killErr = killSent
                    killSent = false
                end
                if not killSent and sys.proc.isAlive(pid) then
                    svc.status = "stop-failed"
                    svc.lastErr = "Cannot terminate PID " .. tostring(pid) .. ": " .. tostring(killErr or termErr or "signal rejected")
                    return false, svc.lastErr
                end
            end

            if sys.proc.isAlive(pid) then
                svc.status = "stop-failed"
                svc.lastErr = "PID " .. tostring(pid) .. " is still alive after SIGKILL"
                return false, svc.lastErr
            end
        end

        -- Drop the mapping only after the process is confirmed dead. Any
        -- queued proc.exit event for this manually/dependency-stopped PID is stale.
        pidToSvc[pid] = nil
        svc.pid = nil
    end

    local now = sys.time.uptime()
    svc.lastStoppedAt = now
    svc.startedAt = nil
    svc.status = mode == "dependency" and "dep-failed" or "stopped"
    svc.lastErr = mode == "dependency" and (reason or "Dependency unavailable") or nil
    return true
end

local function dependentOrder(name)
    local ordered, err = ServicePolicy.dependentOrder(name, dependencyGraph)
    if not ordered then
        sys.log.err("INIT", "Cannot resolve dependents of " .. tostring(name) .. ": " .. tostring(err))
        return nil, err
    end
    return ordered
end

local function stopDependents(name, reason)
    local ordered, orderErr = dependentOrder(name)
    if not ordered then return false, orderErr end
    -- Dependents are stopped in reverse topological order: leaf services first.
    for index = #ordered, 1, -1 do
        local dependentName = ordered[index]
        local dependent = services[dependentName]
        if dependent and not dependent.manualStop then
            local ok, err = stopOneService(dependentName, "dependency",
                "Dependency unavailable: " .. tostring(name) .. (reason and (" (" .. tostring(reason) .. ")") or ""))
            if not ok then
                sys.log.err("INIT", "Could not stop dependent " .. dependentName .. ": " .. tostring(err))
                return false, err
            end
        end
    end
    return true
end

local function startDependents(name)
    local ordered, orderErr = dependentOrder(name)
    if not ordered then return false, orderErr end
    -- Services are started in topological order. startService still performs
    -- the authoritative registry-readiness check for every declared dependency.
    local failures = {}
    for _, dependentName in ipairs(ordered) do
        local dependent = services[dependentName]
        if dependent and dependent.dependencyBlocked and not dependent.manualStop
            and dependent.cfg.enabled ~= false then
            local ok, err = startService(dependentName)
            if not ok then
                dependent.status = "dep-failed"
                dependent.lastErr = "Could not restore after dependency restart: " .. tostring(err)
                sys.log.warn("INIT", "Dependent service " .. dependentName .. " remains blocked: " .. tostring(err))
                failures[#failures + 1] = dependentName .. ": " .. tostring(err)
            end
        end
    end
    if #failures > 0 then
        return false, table.concat(failures, "; ")
    end
    return true
end

local function stopService(name)
    local svc = services[name]
    if not svc then return false, "Unknown service: " .. tostring(name) end
    local dependentsOk, dependentsErr = stopDependents(name, "manual stop")
    if not dependentsOk then return false, "Cannot stop dependencies safely: " .. tostring(dependentsErr) end
    return stopOneService(name, "manual")
end

local function configuredNames(value)
    if type(value) == "string" and value ~= "" then return { value } end
    if type(value) == "table" then
        local out = {}
        for _, name in ipairs(value) do
            if type(name) == "string" and name ~= "" then out[#out + 1] = name end
        end
        return out
    end
    return {}
end

local function serviceHealth(svc, now)
    if svc.status == "backoff" then return "restarting" end
    if svc.status ~= "running" then return svc.status end
    if not svc.pid or not sys.proc.isAlive(svc.pid) then return "stale" end

    for _, dependency in ipairs(configuredNames(svc.cfg.depends)) do
        local providerName = providers[dependency]
        local providerService = providerName and services[providerName] or nil
        if not dependencyEntryReady(dependency, providerService) then return "degraded" end
    end
    for _, provided in ipairs(configuredNames(svc.cfg.provides)) do
        if not dependencyEntryReady(provided, svc) then
            local startedAt = svc.startedAt or now
            return (now - startedAt) <= DEFAULT_READINESS_TIMEOUT and "starting" or "degraded"
        end
    end
    return "healthy"
end

local function listServices()
    local out = {}
    local now = sys.time.uptime()
    for name, svc in pairs(services) do
        local alive = svc.pid ~= nil and sys.proc.isAlive(svc.pid)
        local uptime = alive and svc.startedAt and math.max(0, now - svc.startedAt) or 0
        local nextRestartIn = svc.nextRestartAt and math.max(0, svc.nextRestartAt - now) or nil
        out[#out + 1] = {
            name = name,
            status = svc.status,
            bootMode = recoveryMode and "recovery" or "normal",
            manifestError = recoveryMode and manifestError or nil,
            health = serviceHealth(svc, now),
            pid = svc.pid,
            uptime = uptime,
            restarts = svc.restarts,
            restartAttempt = alive and svc.startedAt
                and uptime >= svc.restartSettings.stableAfter and 0 or (svc.restartAttempts or 0),
            restartPolicy = svc.cfg.restart or "never",
            lastErr = svc.lastErr,
            lastStartedAt = svc.lastStartedAt,
            lastExitAt = svc.lastExitAt,
            lastExitCode = svc.lastExitCode,
            lastExitOk = svc.lastExitOk,
            lastRestartDelay = svc.lastRestartDelay,
            nextRestartIn = nextRestartIn,
            dependencyBlocked = svc.dependencyBlocked == true,
        }
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

local function handleRpc(msg)
    local req = msg.payload
    if type(req) ~= "table" then return end

    local method = req.method
    local data = req.data
    local svcName = (type(data) == "table") and data.name or data

    if method == "list" then
        sys.ipc.reply(msg, true, listServices())
        return
    end

    -- Operatiile mutante necesita capabilitatea 'signal' sau 'root'
    if not sys.proc.hasCap(msg.from, "signal") then
        sys.ipc.reply(msg, false, "Permission denied: missing 'signal' capability")
        return
    end

    if method == "start" then
        if services[svcName] then
            services[svcName].manualStop = false
            services[svcName].crashTimes = {}
            services[svcName].restartAttempts = 0
            services[svcName].nextRestartAt = nil
        end
        local ok, res = startService(svcName)
        if ok then
            local restored, restoreErr = startDependents(svcName)
            if not restored then
                sys.log.warn("INIT", "Service " .. tostring(svcName) .. " started; dependent restoration incomplete: " .. tostring(restoreErr))
            end
        end
        sys.ipc.reply(msg, ok, res)
    elseif method == "stop" then
        local ok, err = stopService(svcName)
        sys.ipc.reply(msg, ok, err)
    elseif method == "restart" then
        local okStop, errStop = stopService(svcName)
        if not okStop then
            sys.ipc.reply(msg, false, errStop)
            return
        end
        if services[svcName] then
            services[svcName].manualStop = false
            services[svcName].crashTimes = {}
            services[svcName].restartAttempts = 0
            services[svcName].nextRestartAt = nil
        end
        local okStart, resStart = startService(svcName)
        if okStart then
            local restored, restoreErr = startDependents(svcName)
            if not restored then
                sys.log.warn("INIT", "Service " .. tostring(svcName) .. " restarted; dependent restoration incomplete: " .. tostring(restoreErr))
            end
        end
        sys.ipc.reply(msg, okStart, resStart)
    else
        sys.ipc.reply(msg, false, "Unknown supervisor RPC method: " .. tostring(method))
    end
end

local function scheduleRestart(svc, name, now, reason)
    local nextAttempt = (svc.restartAttempts or 0) + 1
    local delay, delayErr = ServicePolicy.restartDelay(nextAttempt, svc.restartSettings)
    if not delay then
        svc.status = "failed"
        svc.nextRestartAt = nil
        svc.lastErr = "Invalid restart policy: " .. tostring(delayErr)
        sys.log.err("INIT", "Cannot schedule restart for " .. name .. ": " .. tostring(delayErr))
        return false
    end

    svc.restartAttempts = nextAttempt
    svc.lastRestartDelay = delay
    svc.nextRestartAt = now + delay
    svc.status = "backoff"
    if reason then svc.lastErr = reason end
    sys.log.warn("INIT", string.format(
        "Restarting %s (#%d) in %.2fs (attempt %d)",
        name, svc.restarts, delay, svc.restartAttempts))
    return true
end

local function restartServiceNow(name)
    local svc = services[name]
    if not svc or svc.manualStop or svc.cfg.enabled == false then return false end
    local ok, result, failureKind = startService(name)
    if not ok then
        svc.lastErr = result
        sys.log.err("INIT", "Scheduled restart of " .. name .. " failed: " .. tostring(result))
        -- A transient process-creation failure is not a process exit, but it
        -- must not permanently consume the scheduled restart. Retry it using
        -- the next bounded backoff slot. Configuration/dependency failures
        -- remain visible as failures and are not blindly retried here.
        if failureKind == "spawn" then
            scheduleRestart(svc, name, sys.time.uptime(), "Spawn failed: " .. tostring(result))
        end
        return false
    end
    local restored, restoreErr = startDependents(name)
    if not restored then
        sys.log.warn("INIT", "Restarted " .. name .. " but dependent restoration is incomplete: " .. tostring(restoreErr))
    end
    return true
end

local function processDueRestarts()
    local now = sys.time.uptime()
    for _, name in ipairs(serviceOrder) do
        local svc = services[name]
        if svc and svc.nextRestartAt and svc.nextRestartAt <= now then
            svc.nextRestartAt = nil
            if not svc.manualStop and svc.cfg.enabled ~= false then
                restartServiceNow(name)
            else
                svc.status = "stopped"
            end
        end
    end
end

local function nextSupervisorWait()
    local now = sys.time.uptime()
    local wait
    for _, name in ipairs(serviceOrder) do
        local svc = services[name]
        if svc and svc.nextRestartAt then
            local remaining = math.max(0.01, svc.nextRestartAt - now)
            wait = wait and math.min(wait, remaining) or remaining
        end
    end
    -- Keep PID 1 event-driven while no restart is pending. A timer is created
    -- only for the nearest scheduled restart deadline.
    return wait
end

local function handleProcessExit(info)
    local name = pidToSvc[info.pid]
    if not name or not services[name] then return end
    pidToSvc[info.pid] = nil
    local svc = services[name]
    svc.pid = nil
    local now = sys.time.uptime()
    local runDuration = svc.startedAt and math.max(0, now - svc.startedAt) or 0
    svc.lastExitAt = now
    svc.lastExitCode = info.code
    svc.lastExitOk = info.ok == true
    svc.lastErr = info.err
    svc.startedAt = nil
    svc.status = info.ok and "exited" or "crashed"

    if runDuration >= svc.restartSettings.stableAfter then
        svc.restartAttempts = 0
        svc.crashTimes = {}
    end

    local dependentsOk, dependentsErr = stopDependents(name, "provider exited")
    if not dependentsOk then
        sys.log.err("INIT", "Dependent cleanup after " .. name .. " exit was incomplete: " .. tostring(dependentsErr))
    end

    local policy = svc.cfg.restart or "never"
    local shouldRestart = (not svc.manualStop)
        and (policy == "always" or (policy == "on-failure" and not info.ok))

    if shouldRestart then
        svc.crashTimes[#svc.crashTimes + 1] = now
        while #svc.crashTimes > 0 and (now - svc.crashTimes[1]) > RESTART_WINDOW_SECONDS do
            table.remove(svc.crashTimes, 1)
        end

        if #svc.crashTimes > 5 then
            svc.status = "crash-loop"
            svc.nextRestartAt = nil
            sys.log.err("INIT", "Service " .. name .. " disabled (crash-loop >5 exits/60s)")
        else
            svc.restarts = svc.restarts + 1
            scheduleRestart(svc, name, now)
        end
    end
end

-- Inregistram doar descriptorul RPC (fara closure-uri ale lui PID 1)
local supervisorRegistered, supervisorRegisterErr = sys.registry.register("supervisor", {
    rpc = true,
    methods = { "list", "start", "stop", "restart" },
})
if not supervisorRegistered then
    error("Cannot register supervisor service: " .. tostring(supervisorRegisterErr))
end

sys.ipc.subscribe("proc.exit")
sys.ipc.subscribe("registry.registered")

local function configureServices(manifest)
    for key in pairs(services) do services[key] = nil end
    for index = #serviceOrder, 1, -1 do serviceOrder[index] = nil end
    for key in pairs(providers) do providers[key] = nil end
    for key in pairs(dependencyGraph) do dependencyGraph[key] = nil end

    for _, cfg in ipairs(manifest) do
        local restartSettings, restartSettingsErr = ServicePolicy.restartSettings(cfg)
        services[cfg.name] = {
            cfg = cfg,
            status = restartSettings and "stopped" or "failed",
            pid = nil,
            restarts = 0,
            restartAttempts = 0,
            crashTimes = {},
            manualStop = false,
            dependencyBlocked = false,
            restartSettings = restartSettings or { initial = 0.5, maximum = 8, stableAfter = 30 },
            restartSettingsError = restartSettingsErr,
            lastErr = restartSettingsErr,
        }
        serviceOrder[#serviceOrder + 1] = cfg.name
    end

    local providerMap, providerMapErr = ServicePolicy.buildProviderMap(serviceOrder, services)
    if not providerMap then return false, providerMapErr end
    local graph, graphBuildErr = ServicePolicy.buildDependencyGraph(serviceOrder, services, providerMap)
    if not graph then return false, graphBuildErr end
    local graphValid, graphErr = ServicePolicy.validateDependencyGraph(serviceOrder, graph)
    if not graphValid then return false, graphErr end

    for name, serviceName in pairs(providerMap) do providers[name] = serviceName end
    for name, children in pairs(graph) do dependencyGraph[name] = children end
    return true
end

local function selectRecoveryManifest(reason)
    local recovery, _, fallbackErr = ManifestManager.validateOrFallback(
        nil, RECOVERY_MANIFEST, reason)
    if not recovery then return nil, fallbackErr end
    local entriesOk, entriesErr = validateManifestEntries(recovery)
    if not entriesOk then
        return nil, "Recovery service entries are unavailable: " .. tostring(entriesErr)
    end
    return recovery, nil
end

local rawManifest, loadErr = loadManifest()
local manifest, usedRecovery, validationErr = ManifestManager.validateOrFallback(
    rawManifest, RECOVERY_MANIFEST, loadErr)
if not manifest then
    error("Cannot validate normal or recovery manifest: " .. tostring(validationErr))
end
if usedRecovery then
    recoveryMode = true
    manifestError = validationErr or "Manifest validation failed"
    local recoveryManifest, recoveryErr = selectRecoveryManifest(manifestError)
    if not recoveryManifest then error(tostring(recoveryErr)) end
    manifest = recoveryManifest
    sys.log.err("INIT", "Entering recovery boot: " .. tostring(manifestError))
else
    local entriesOk, entriesErr = validateManifestEntries(manifest)
    if not entriesOk then
        local recoveryManifest, recoveryErr = selectRecoveryManifest(entriesErr)
        if not recoveryManifest then error("Cannot load recovery manifest: " .. tostring(recoveryErr)) end
        manifest = recoveryManifest
        recoveryMode = true
        manifestError = entriesErr
        sys.log.err("INIT", "Entering recovery boot: " .. tostring(manifestError))
    end
end

local configured, configureErr = configureServices(manifest)
if not configured and not recoveryMode then
    local graphError = "Manifest service graph is invalid: " .. tostring(configureErr)
    local recoveryManifest, recoveryErr = selectRecoveryManifest(graphError)
    if not recoveryManifest then error("Cannot load recovery manifest: " .. tostring(recoveryErr)) end
    manifest = recoveryManifest
    recoveryMode = true
    manifestError = graphError
    sys.log.err("INIT", "Entering recovery boot: " .. tostring(manifestError))
    configured, configureErr = configureServices(manifest)
end
if not configured then
    error("Cannot configure recovery services: " .. tostring(configureErr))
end

-- Reserve every manifest service/provider name before any manifest process is
-- started. Only PID 1 (root) can create reservations.
local reservedNames = {}
for providerName in pairs(providers) do reservedNames[#reservedNames + 1] = providerName end
table.sort(reservedNames)
for _, providerName in ipairs(reservedNames) do
    local reserved, reserveErr = sys.registry.reserve(providerName, providers[providerName])
    if not reserved then
        error("Cannot reserve service registry name '" .. providerName .. "': " .. tostring(reserveErr))
    end
end

if recoveryMode then
    sys.log.warn("INIT", "Recovery mode active; manifest error: " .. tostring(manifestError))
end

-- Trecerea 2: pornim serviciile activate (dependentele sunt rezolvate automat)
for _, name in ipairs(serviceOrder) do
    local svc = services[name]
    if svc and svc.cfg.enabled ~= false and svc.status == "stopped" then
        startService(name)
    end
end

while true do
    local msg = sys.ipc.recv(nextSupervisorWait())
    if msg then
        if msg.topic == "__rpc_req__" then
            handleRpc(msg)
        elseif msg.topic == "proc.exit" and msg.from == 0 and type(msg.payload) == "table" then
            handleProcessExit(msg.payload)
        end
    end
    processDueRestarts()
end
