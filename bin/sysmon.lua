-- /bin/sysmon.lua | NyxOS System Monitor v0.5.0.2
-- Read-only dashboard backed by kernel, HAL, VFS and supervisor snapshots.

local sys = ...
local layout = sys.lib.require("sysmon_layout")
local uiLibrary = sys.lib.require("ui")
local tty = sys.registry.get("tty")
local me = sys.proc.self()
local ttyId = me.tty or 1
local ui = nil

if not tty then
    sys.io.err("sysmon: TTY service unavailable")
    sys.proc.exit(1)
    return
end
if not sys.monitor or type(sys.monitor.snapshot) ~= "function" then
    sys.io.err("sysmon: kernel monitoring API unavailable")
    sys.proc.exit(1)
    return
end

local REFRESH_SECONDS = 1
local PAGE_NAMES = {
    "Overview", "Processes", "Scheduler", "IPC", "Quotas",
    "Proc Quotas", "Services", "Hardware", "Filesystems", "Resources",
    "Hardware Events",
}
local page = 1
local scrollOffset = 0
local enteredAlt = false
local active = true
local keys = sys.keys or {}
local compactLayout = false
-- NyxOS names the reserved-word key `endKey`; older/host key maps may
-- expose it as `end`. Accept both without requiring a kernel API change.
local endKey = keys["end"] or keys.endKey
local pageViewData = {}

sys.proc.trap(sys.signals.SIGINT, true)
sys.ipc.subscribe("tty.ready")

local function bindUi()
    local instance, err = uiLibrary.create(tty, ttyId)
    if not instance then return false, err end
    ui = instance
    return true
end

local uiOk, uiErr = bindUi()
if not uiOk then
    sys.io.err("sysmon: UI initialization failed: " .. tostring(uiErr))
    sys.proc.exit(1)
    return
end

local function drawRow(y, text, fg, bg)
    if y < 1 then return end
    return ui:drawRow(y, text, { fg = fg or "0", bg = bg or "f" })
end

local function safeNumber(value, decimals)
    local n = tonumber(value) or 0
    if decimals then return string.format("%." .. tostring(decimals) .. "f", n) end
    return tostring(math.floor(n))
end

local function sortedKeys(values)
    local out = {}
    for key in pairs(values or {}) do out[#out + 1] = key end
    table.sort(out)
    return out
end

local function addRow(rows, text, fg)
    rows[#rows + 1] = { text = tostring(text or ""), fg = fg or "0" }
end

local function formatBytes(value)
    if type(value) ~= "number" or value < 0 or value ~= value
        or value == math.huge or value == -math.huge then return "?" end
    if value >= 1024 * 1024 then return string.format("%.2f MiB", value / (1024 * 1024)) end
    if value >= 1024 then return string.format("%.1f KiB", value / 1024) end
    return string.format("%d B", math.floor(value))
end

local function snapshot()
    local ok, result = pcall(sys.monitor.snapshot)
    if not ok then return nil, tostring(result) end
    if type(result) ~= "table" then return nil, "Kernel returned an invalid snapshot" end
    return result
end

local function renderOverview(data, rows)
    local cpu = data.cpu or {}
    local states = data.processStates or {}
    local sched = data.scheduler or {}
    local ipc = data.ipc or {}
    local quota = data.quotas or {}
    local usage, limits = quota.usage or {}, quota.limits or {}

    if compactLayout then
        addRow(rows, string.format("Uptime %ss | processes %d",
            safeNumber(data.uptime, 1), safeNumber(data.processCount)), "0")
        addRow(rows, string.format("CPU estimate: %s%%", safeNumber(cpu.estimatedBusyPercent, 1)), "0")
    else
        addRow(rows, string.format("Uptime %ss | Processes %d | CPU estimate %s%%",
            safeNumber(data.uptime, 1), safeNumber(data.processCount), safeNumber(cpu.estimatedBusyPercent, 1)), "0")
    end
    rows[#rows + 1] = { text = string.format("States: ready %d  running %d  waiting %d  stopped %d",
        states.ready or 0, states.running or 0, states.waiting or 0,
        states.stopped or 0), fg = "0" }
    if compactLayout then
        addRow(rows, string.format("Exit history: %d recent / %d failed",
            data.recentExitCount or 0, data.recentFailureCount or 0),
            (data.recentFailureCount or 0) > 0 and "e" or "0")
        addRow(rows, string.format("Exit history capacity: %d", data.exitHistoryCapacity or 0), "8")
        addRow(rows, string.format("CPU time: %d ms | resumes %d",
            cpu.totalCpuMs or 0, cpu.totalResumes or 0), "0")
        addRow(rows, string.format("Events: %d", data.totalEvents or 0), "0")
    else
        addRow(rows, string.format("Exit history: %d recent | %d failed (cap %d)",
            data.recentExitCount or 0, data.recentFailureCount or 0,
            data.exitHistoryCapacity or 0), (data.recentFailureCount or 0) > 0 and "e" or "0")
        addRow(rows, string.format("CPU: %d ms | resumes %d | events %d",
            cpu.totalCpuMs or 0, cpu.totalResumes or 0, data.totalEvents or 0), "0")
    end
    if compactLayout then
        addRow(rows, string.format("Ready queue: %d | promotions %d",
            sched.queued or 0, sched.totalPromotions or 0), "0")
        addRow(rows, string.format("Oldest ready wait: %.2fs", sched.oldestWait or 0), "0")
        addRow(rows, string.format("IPC delivered: %d | dropped: %d",
            ipc.delivered or 0, ipc.dropped or 0), (ipc.dropped or 0) > 0 and "e" or "0")
        addRow(rows, string.format("Mailbox payload: %d bytes", ipc.mailboxPayloadBytes or 0), "0")
    else
        addRow(rows, string.format("Ready queue: %d | oldest wait %.2fs | promotions %d",
            sched.queued or 0, sched.oldestWait or 0, sched.totalPromotions or 0), "0")
        addRow(rows, string.format("IPC: delivered %d | dropped %d | mailbox %d bytes",
            ipc.delivered or 0, ipc.dropped or 0, ipc.mailboxPayloadBytes or 0),
            (ipc.dropped or 0) > 0 and "e" or "0")
    end
    rows[#rows + 1] = { text = "Global quota usage:", fg = "4" }
    local displayKinds = {
        "processes", "child_processes", "timers", "file_handles", "ipc_messages",
        "ipc_payload_bytes", "ipc_payload_entries", "pipes", "pipe_buffer_bytes",
    }
    for _, kind in ipairs(displayKinds) do
        if limits[kind] ~= nil then
            if compactLayout then
                addRow(rows, string.format("  %s", kind), "8")
                addRow(rows, string.format("    %s / %s", safeNumber(usage[kind]), safeNumber(limits[kind])), "0")
            else
                addRow(rows, string.format("  %-20s %s / %s", kind,
                    safeNumber(usage[kind]), safeNumber(limits[kind])), "0")
            end
        end
    end
end

local function renderProcesses(data, rows)
    local processes = data.processes or {}
    local names = { [1] = "RT", [2] = "NORM", [3] = "IDLE" }
    if compactLayout then
        addRow(rows, string.format("PROCESSES: %d", #processes), "4")
        for _, p in ipairs(processes) do
            local priority = (names[p.priority] or "?") .. "/" .. (names[p.effectivePriority] or "?")
            addRow(rows, string.format("PID %d - %s [%s]", p.pid or 0,
                tostring(p.name or "?"), tostring(p.state or "?")),
                p.state == "stopped" and "e" or "0")
            addRow(rows, string.format("  parent %d | priority %s | queued %s",
                p.ppid or 0, priority, p.readyQueued and "yes" or "no"), "8")
            addRow(rows, string.format("  CPU %dms | resumes %d | wait %dms",
                p.cpuMs or 0, p.resumes or 0, p.readyWaitMs or 0), "0")
        end
        return
    end

    addRow(rows, "PID PPID PRI/EFF STATE    Q CPUms RESUM WAITms NAME", "4")
    for _, p in ipairs(processes) do
        addRow(rows, string.format("%-3d %-4d %-4s %-8s %-1s %-5d %-5d %-6d %s",
                p.pid or 0, p.ppid or 0,
                (names[p.priority] or "?") .. "/" .. (names[p.effectivePriority] or "?"),
                p.state or "?", p.readyQueued and "Y" or "-",
                p.cpuMs or 0, p.resumes or 0, p.readyWaitMs or 0, p.name or "?"),
            p.state == "stopped" and "e" or "0")
    end
end

local function renderScheduler(data, rows)
    local s = data.scheduler or {}
    local base, effective = s.byPriority or {}, s.byEffectivePriority or {}
    if compactLayout then
        addRow(rows, string.format("Ready queue: %d / %d", s.queued or 0, s.capacity or 0), "0")
        addRow(rows, string.format("Aging interval: %.2fs", s.agingInterval or 0), "8")
        addRow(rows, "Base priority queues", "4")
        addRow(rows, string.format("  RT %d | NORMAL %d | IDLE %d",
            base.realtime or 0, base.normal or 0, base.idle or 0), "0")
        addRow(rows, "After priority aging", "4")
        addRow(rows, string.format("  RT %d | NORMAL %d | IDLE %d",
            effective.realtime or 0, effective.normal or 0, effective.idle or 0), "0")
        addRow(rows, string.format("Oldest wait: %.3fs", s.oldestWait or 0), "0")
        addRow(rows, string.format("Dispatch wait: %.3fs | max %.3fs",
            s.lastDispatchWait or 0, s.maxObservedWait or 0), "0")
        addRow(rows, string.format("Enqueued %d | dispatched %d", s.totalEnqueued or 0,
            s.totalDequeued or 0), "0")
        addRow(rows, string.format("Cancelled %d | reprioritized %d",
            s.totalCancelled or 0, s.totalReprioritized or 0), "0")
        addRow(rows, string.format("Promotions %d | stale nodes %d",
            s.totalPromotions or 0, s.staleEntries or 0), "0")
        addRow(rows, string.format("Ready-wait total %dms | max %dms",
            data.totalReadyWaitMs or 0, data.maxReadyWaitMs or 0), "0")
        addRow(rows, string.format("Dropped wakeups: %d", data.wakeupsDropped or 0),
            (data.wakeupsDropped or 0) > 0 and "e" or "0")
        return
    end
    rows[#rows + 1] = { text = string.format("Ready: %d / %d | aging interval %.2fs",
        s.queued or 0, s.capacity or 0, s.agingInterval or 0), fg = "0" }
    rows[#rows + 1] = { text = "Base queue counts:", fg = "4" }
    rows[#rows + 1] = { text = string.format("  realtime %d  normal %d  idle %d",
        base.realtime or 0, base.normal or 0, base.idle or 0), fg = "0" }
    rows[#rows + 1] = { text = "After priority aging:", fg = "4" }
    rows[#rows + 1] = { text = string.format("  realtime %d  normal %d  idle %d",
        effective.realtime or 0, effective.normal or 0, effective.idle or 0), fg = "0" }
    rows[#rows + 1] = { text = string.format("Oldest wait %.3fs | last dispatch %.3fs | max %.3fs",
        s.oldestWait or 0, s.lastDispatchWait or 0, s.maxObservedWait or 0), fg = "0" }
    rows[#rows + 1] = { text = string.format("Enqueued %d | dispatched %d | cancelled %d",
        s.totalEnqueued or 0, s.totalDequeued or 0, s.totalCancelled or 0), fg = "0" }
    rows[#rows + 1] = { text = string.format("Reprioritized %d | promotions %d | stale nodes %d",
        s.totalReprioritized or 0, s.totalPromotions or 0, s.staleEntries or 0), fg = "0" }
    rows[#rows + 1] = { text = string.format("Ready-wait total %dms | max %dms | dropped wakeups %d",
        data.totalReadyWaitMs or 0, data.maxReadyWaitMs or 0, data.wakeupsDropped or 0), fg = (data.wakeupsDropped or 0) > 0 and "e" or "0" }
end

local function renderIpc(data, rows)
    local ipc = data.ipc or {}
    if compactLayout then
        addRow(rows, string.format("Messages: attempted %d", ipc.attempted or 0), "0")
        addRow(rows, string.format("Delivered %d | dropped %d",
            ipc.delivered or 0, ipc.dropped or 0), (ipc.dropped or 0) > 0 and "e" or "0")
        addRow(rows, string.format("Payload bytes: total %d", ipc.payloadBytes or 0), "0")
        addRow(rows, string.format("Queued %d | high-water %d",
            ipc.mailboxPayloadBytes or 0, ipc.mailboxPayloadHighWater or 0), "0")
        addRow(rows, string.format("Payload entries: total %d", ipc.payloadEntries or 0), "0")
        addRow(rows, string.format("Queued %d | high-water %d",
            ipc.mailboxPayloadEntries or 0, ipc.mailboxPayloadEntriesHighWater or 0), "0")
        addRow(rows, string.format("Mailbox high-water: %d messages", ipc.mailboxHighWater or 0), "0")
        addRow(rows, string.format("Subscriptions %d | pending RPC %d",
            ipc.subscriptions or 0, ipc.pendingRpc or 0), "0")
        addRow(rows, string.format("Wakeup failures: %d", ipc.wakeupFailures or 0),
            (ipc.wakeupFailures or 0) > 0 and "e" or "0")
        addRow(rows, string.format("RPC completed %d | timed out %d",
            ipc.rpcCompleted or 0, ipc.rpcTimedOut or 0), "0")
        addRow(rows, string.format("RPC failed: %d", ipc.rpcFailed or 0), "0")
        addRow(rows, "MAILBOXES", "4")
        for _, box in ipairs(ipc.mailboxes or {}) do
            addRow(rows, string.format("PID %d - %s", box.pid or 0, box.name or "?"), "0")
            addRow(rows, string.format("  messages %d | bytes %d | entries %d",
                box.messages or 0, box.payloadBytes or 0, box.payloadEntries or 0), "8")
        end
        return
    end
    rows[#rows + 1] = { text = string.format("Attempted %d | delivered %d | dropped %d",
        ipc.attempted or 0, ipc.delivered or 0, ipc.dropped or 0), fg = (ipc.dropped or 0) > 0 and "e" or "0" }
    rows[#rows + 1] = { text = string.format("Payload bytes total %d | queued %d | high-water %d",
        ipc.payloadBytes or 0, ipc.mailboxPayloadBytes or 0, ipc.mailboxPayloadHighWater or 0), fg = "0" }
    rows[#rows + 1] = { text = string.format("Payload entries total %d | queued %d | high-water %d",
        ipc.payloadEntries or 0, ipc.mailboxPayloadEntries or 0,
        ipc.mailboxPayloadEntriesHighWater or 0), fg = "0" }
    rows[#rows + 1] = { text = string.format("Mailbox high-water %d messages | subscriptions %d | pending RPC %d",
        ipc.mailboxHighWater or 0, ipc.subscriptions or 0, ipc.pendingRpc or 0), fg = "0" }
    rows[#rows + 1] = { text = string.format("Wakeup failures %d",
        ipc.wakeupFailures or 0), fg = (ipc.wakeupFailures or 0) > 0 and "e" or "0" }
    rows[#rows + 1] = { text = string.format("RPC completed %d | timed out %d | failed %d",
        ipc.rpcCompleted or 0, ipc.rpcTimedOut or 0, ipc.rpcFailed or 0), fg = "0" }
    rows[#rows + 1] = { text = "PID NAME               MESSAGES BYTES ENTRIES", fg = "4" }
    for _, box in ipairs(ipc.mailboxes or {}) do
        rows[#rows + 1] = { text = string.format("%-3d %-18s %-8d %-8d %d",
            box.pid or 0, box.name or "?", box.messages or 0,
            box.payloadBytes or 0, box.payloadEntries or 0), fg = "0" }
    end
end

local function renderQuotas(data, rows)
    local quota = data.quotas or {}
    local usage, limits = quota.usage or {}, quota.limits or {}
    addRow(rows, "GLOBAL RESOURCE QUOTAS (current / hard limit)", "4")
    for _, kind in ipairs(sortedKeys(limits)) do
        local used, limit = usage[kind] or 0, limits[kind] or 0
        local ratio = limit > 0 and (used / limit) or 0
        local status = ratio >= 0.9 and "e" or (ratio >= 0.7 and "6" or "0")
        if compactLayout then
            addRow(rows, kind, "8")
            addRow(rows, string.format("  %s / %s (%d%%)",
                safeNumber(used), safeNumber(limit), math.floor(ratio * 100)), status)
        else
            addRow(rows, string.format("%-28s %8s / %-8s  %3d%%", kind,
                safeNumber(used), safeNumber(limit), math.floor(ratio * 100)), status)
        end
    end
end

local function renderProcessQuotas(data, rows)
    if compactLayout then
        addRow(rows, "PER-PROCESS RESOURCE QUOTAS", "4")
        for _, process in ipairs(data.processes or {}) do
            local usage, limits = process.quotaUsage or {}, process.quotaLimits or {}
            addRow(rows, string.format("PID %d - %s", process.pid or 0,
                tostring(process.name or "?")), "0")
            addRow(rows, string.format("  resources %d | timers %d/%d",
                process.resourceCount or 0, usage.timers or 0, limits.timers or 0), "8")
            addRow(rows, string.format("  file handles %d/%d",
                usage.file_handles or 0, limits.file_handles or 0), "8")
            local ipcUsed = (usage.ipc_messages or 0) + (usage.ipc_critical_messages or 0)
            local ipcLimit = (limits.ipc_messages or 0) + (limits.ipc_critical_messages or 0)
            local byteUsed = (usage.ipc_payload_bytes or 0) + (usage.ipc_critical_payload_bytes or 0)
            local byteLimit = (limits.ipc_payload_bytes or 0) + (limits.ipc_critical_payload_bytes or 0)
            local entryUsed = (usage.ipc_payload_entries or 0) + (usage.ipc_critical_payload_entries or 0)
            local entryLimit = (limits.ipc_payload_entries or 0) + (limits.ipc_critical_payload_entries or 0)
            addRow(rows, string.format("  IPC messages %d/%d", ipcUsed, ipcLimit), "8")
            addRow(rows, string.format("  IPC bytes %d/%d", byteUsed, byteLimit), "8")
            addRow(rows, string.format("  IPC entries %d/%d", entryUsed, entryLimit), "8")
            addRow(rows, string.format("  Pipe bytes %d/%d",
                usage.pipe_buffer_bytes or 0, limits.pipe_buffer_bytes or 0), "8")
        end
        return
    end

    rows[#rows + 1] = { text = "PID NAME       R  TIMER    FILE", fg = "4" }
    rows[#rows + 1] = { text = "  IPC MSG/BYTES/ENTRIES/PIPE-BYTES", fg = "4" }
    for _, process in ipairs(data.processes or {}) do
        local usage, limits = process.quotaUsage or {}, process.quotaLimits or {}
        local timerText = string.format("%d/%d", usage.timers or 0, limits.timers or 0)
        local fileText = string.format("%d/%d", usage.file_handles or 0, limits.file_handles or 0)
        local ipcUsed = (usage.ipc_messages or 0) + (usage.ipc_critical_messages or 0)
        local ipcLimit = (limits.ipc_messages or 0) + (limits.ipc_critical_messages or 0)
        local byteUsed = (usage.ipc_payload_bytes or 0) + (usage.ipc_critical_payload_bytes or 0)
        local byteLimit = (limits.ipc_payload_bytes or 0) + (limits.ipc_critical_payload_bytes or 0)
        local entryUsed = (usage.ipc_payload_entries or 0) + (usage.ipc_critical_payload_entries or 0)
        local entryLimit = (limits.ipc_payload_entries or 0) + (limits.ipc_critical_payload_entries or 0)
        local pipeText = string.format("%d/%d", usage.pipe_buffer_bytes or 0, limits.pipe_buffer_bytes or 0)
        rows[#rows + 1] = { text = string.format("%-3d %-10.10s R%-2d T%-7s F%-7s",
            process.pid or 0, process.name or "?", process.resourceCount or 0,
            timerText, fileText), fg = "0" }
        rows[#rows + 1] = { text = string.format("  M%s B%s E%s P%s",
            string.format("%d/%d", ipcUsed, ipcLimit),
            string.format("%d/%d", byteUsed, byteLimit),
            string.format("%d/%d", entryUsed, entryLimit), pipeText), fg = "0" }
    end
end


local function renderServices(rows)
    local source = pageViewData.services or {}
    local servicesOrErr = source.data
    if source.ok ~= true or type(servicesOrErr) ~= "table" then
        addRow(rows, "Supervisor unavailable: " .. tostring(source.error or "unknown error"), "e")
        return
    end
    if compactLayout then
        addRow(rows, string.format("SERVICES: %d", #servicesOrErr), "4")
        for _, service in ipairs(servicesOrErr) do
            local unhealthy = service.health == "degraded" or service.health == "stale"
                or service.health == "crash-loop" or service.health == "dep-failed"
                or service.health == "stop-failed" or service.health == "crashed"
                or service.status == "failed"
            local serviceColor = service.health == "healthy" and "0" or (unhealthy and "e" or "6")
            addRow(rows, string.format("%s [%s]", tostring(service.name or "?"),
                tostring(service.status or "?")), serviceColor)
            addRow(rows, string.format("  health %s | PID %s",
                tostring(service.health or "?"), tostring(service.pid or "-")), serviceColor)
            addRow(rows, string.format("  uptime %.1fs | restarts %d",
                tonumber(service.uptime) or 0, service.restarts or 0), "8")
            addRow(rows, string.format("  attempt %d | next %s",
                service.restartAttempt or 0,
                service.nextRestartIn and string.format("%.1fs", service.nextRestartIn) or "-"), "8")
            if service.lastErr then addRow(rows, "  last error: " .. tostring(service.lastErr), "e") end
        end
        return
    end

    rows[#rows + 1] = { text = "SERVICE       STATUS      HEALTH      PID", fg = "4" }
    for _, service in ipairs(servicesOrErr) do
        local unhealthy = service.health == "degraded" or service.health == "stale"
            or service.health == "crash-loop" or service.health == "dep-failed"
            or service.health == "stop-failed" or service.health == "crashed"
            or service.status == "failed"
        local serviceColor = service.health == "healthy" and "0" or (unhealthy and "e" or "6")
        rows[#rows + 1] = {
            text = string.format("%-13.13s %-11.11s %-11.11s %s",
                service.name or "?", service.status or "?", service.health or "?",
                tostring(service.pid or "-")),
            fg = serviceColor,
        }
        rows[#rows + 1] = {
            text = string.format("  up %.1fs | restarts %d | attempt %d | next %s",
                tonumber(service.uptime) or 0, service.restarts or 0,
                service.restartAttempt or 0,
                service.nextRestartIn and string.format("%.1fs", service.nextRestartIn) or "-"),
            fg = "0",
        }
        if service.lastErr then
            rows[#rows + 1] = { text = "  last: " .. tostring(service.lastErr), fg = "e" }
        end
    end
end

local function getHardwareMonitor()
    if not sys.registry or type(sys.registry.get) ~= "function" then return nil end
    local ok, api = pcall(sys.registry.get, "hwmon")
    if ok and type(api) == "table" and type(api.snapshot) == "function" then
        return api
    end
    return nil
end

local function renderHardware(rows)
    local source = pageViewData.hardware or {}
    local profile = source.profile
    if source.profileOk ~= true or type(profile) ~= "table" then
        addRow(rows, "Hardware profile unavailable: " .. tostring(source.profileError or "HAL unavailable"), "e")
        return
    end

    if compactLayout then
        addRow(rows, string.format("COMPUTER ID %s", tostring(profile.id or "?")), "4")
        addRow(rows, string.format("Color %s | Turtle %s",
            tostring(profile.isColor == true), tostring(profile.isTurtle == true)), "8")
        addRow(rows, string.format("Pocket %s | Emulator %s",
            tostring(profile.isPocket == true), tostring(profile.isEmulator == true)), "8")
    else
        addRow(rows, string.format("COMPUTER ID %s | Color %s | Turtle %s | Pocket %s | Emulator %s",
            tostring(profile.id or "?"), tostring(profile.isColor == true),
            tostring(profile.isTurtle == true), tostring(profile.isPocket == true),
            tostring(profile.isEmulator == true)), "4")
    end
    if type(profile.label) == "string" and profile.label ~= "" then
        addRow(rows, "Label: " .. profile.label, "0")
    end
    if type(profile.host) == "string" and profile.host ~= "" then
        addRow(rows, "Host: " .. profile.host, "0")
    end

    local devices, summary
    local report = source.report
    if source.hwmonAvailable then
        if type(report) == "table" and type(report.devices) == "table" then
            devices = report.devices
            summary = report.summary or {}
            if compactLayout then
                addRow(rows, string.format("HEALTH: %d healthy | %d degraded",
                    summary.healthy or 0, summary.degraded or 0),
                    (summary.degraded or 0) > 0 and "e" or "4")
                addRow(rows, string.format("Claimed %d | unprobed %d",
                    summary.claimed or 0, summary.unprobed or 0), "4")
                addRow(rows, string.format("Pending %d | unavailable %d",
                    summary.pending or 0, summary.unavailable or 0), "4")
            else
                addRow(rows, string.format("HEALTH: %d healthy | %d degraded | %d claimed",
                    summary.healthy or 0, summary.degraded or 0, summary.claimed or 0),
                    (summary.degraded or 0) > 0 and "e" or "4")
                addRow(rows, string.format("        %d unprobed | %d pending | %d unavailable",
                    summary.unprobed or 0, summary.pending or 0, summary.unavailable or 0), "4")
            end
            addRow(rows, string.format("Tracking %d/%d peripheral(s)%s",
                report.trackedCount or #devices, report.deviceCount or #devices,
                report.truncated and " | inventory truncated" or ""), report.truncated and "6" or "8")
            if report.lastError then addRow(rows, "hwmon: " .. tostring(report.lastError), "e") end
        else
            addRow(rows, "hwmon snapshot unavailable: " .. tostring(source.hwmonError or "invalid response"), "e")
        end
    end

    if not devices then
        local fallback = source.fallback
        if source.fallbackOk ~= true or type(fallback) ~= "table" then
            addRow(rows, "HAL inventory unavailable: " .. tostring(source.fallbackError or "HAL unavailable"), "e")
            return
        end
        devices = {}
        for _, device in ipairs(fallback) do
            devices[#devices + 1] = {
                name = device.name, type = device.type, category = device.category,
                owner = device.owner, ownerName = device.owner and ("PID " .. tostring(device.owner)) or nil,
                methodsCount = type(device.methods) == "table" and #device.methods or 0,
                health = device.owner and "claimed" or "pending",
            }
        end
        addRow(rows, "hwmon unavailable; showing passive HAL inventory only", "6")
    end

    addRow(rows, "PERIPHERAL HEALTH", "4")
    for _, device in ipairs(devices) do
        local health = tostring(device.health or "pending")
        local color = health == "healthy" and "a"
            or (health == "degraded" and "e" or (health == "claimed" and "6" or "8"))
        local owner = device.ownerName and (tostring(device.ownerName) .. " (" .. tostring(device.owner) .. ")")
            or (device.owner and ("PID " .. tostring(device.owner)) or "-")
        local ownerState = device.ownerState and (" / " .. tostring(device.ownerState)) or ""
        local detail = string.format("  owner %s%s | probe %s | methods %d",
            owner, ownerState, tostring(device.probe or device.probeStatus or "pending"), device.methodsCount or 0)
        if device.mediaPresent ~= nil then detail = detail .. " | media " .. (device.mediaPresent and "inserted" or "empty") end
        if device.wireless ~= nil then detail = detail .. " | " .. (device.wireless and "wireless" or "wired") end
        if device.width and device.height then detail = detail .. string.format(" | %dx%d", device.width, device.height) end
        if compactLayout then
            addRow(rows, string.format("%s [%s]", tostring(device.name or "?"),
                tostring(device.type or "?")), color)
            addRow(rows, string.format("  category %s | %s",
                tostring(device.category or "?"), health), color)
            addRow(rows, detail, "8")
        else
            addRow(rows, string.format("%-16.16s %-12.12s [%s] %s",
                tostring(device.name or "?"), tostring(device.type or "?"),
                tostring(device.category or "?"), health), color)
            addRow(rows, detail, "8")
        end
        if device.lastError then
            addRow(rows, "  probe error: " .. tostring(device.lastError), "e")
        elseif device.reason then
            addRow(rows, "  note: " .. tostring(device.reason), "8")
        end
    end
    if #devices == 0 then addRow(rows, "No peripherals detected", "8") end
end

local function renderHardwareHistory(rows)
    local source = pageViewData.hardwareHistory or {}
    if source.available ~= true then
        addRow(rows, "Hardware event history unavailable: " .. tostring(source.error or "hwmon service not running"), "e")
        return
    end
    local events = source.events
    if type(events) ~= "table" then
        addRow(rows, "Cannot read hardware event history: " .. tostring(source.error or "invalid response"), "e")
        return
    end
    addRow(rows, string.format("RECENT HARDWARE EVENTS: %d (newest first)", #events), "4")
    if not compactLayout then addRow(rows, "TIME     EVENT             DEVICE           DETAIL", "4") end
    for _, event in ipairs(events) do
        local kind = tostring(event.kind or "event")
        local color = (kind == "probe-failed" or kind == "detached" or kind == "inventory-truncated")
            and "e" or ((kind == "claimed" or kind == "released") and "6" or "0")
        if compactLayout then
            addRow(rows, string.format("%.1fs - %s", tonumber(event.at) or 0, kind), color)
            addRow(rows, "  device: " .. tostring(event.name or "?"), "8")
            if event.detail and event.detail ~= "" then
                addRow(rows, "  " .. tostring(event.detail), "8")
            end
        else
            addRow(rows, string.format("%7.1fs %-17.17s %-16.16s %s",
                tonumber(event.at) or 0, kind, tostring(event.name or "?"), tostring(event.detail or "")), color)
        end
    end
    if #events == 0 then addRow(rows, "No hardware events recorded since hwmond started", "8") end
    addRow(rows, "History is bounded and held in memory; it resets if hwmond restarts", "8")
end

local function renderFilesystems(rows)
    local source = pageViewData.filesystems or {}
    local mounts = source.mounts
    if source.mountsOk ~= true or type(mounts) ~= "table" then
        addRow(rows, "Cannot read VFS mounts: " .. tostring(source.mountsError or "unavailable"), "e")
        return
    end

    addRow(rows, string.format("MOUNTED FILESYSTEMS: %d", #mounts), "4")
    addRow(rows, "MOUNT USAGE (driver-reported accounting)", "4")
    for _, mount in ipairs(mounts) do
        local stats = type(mount.stats) == "table" and mount.stats or {}
        local used = type(stats.used) == "number" and formatBytes(stats.used) or "?"
        local capacity = type(stats.capacity) == "number" and formatBytes(stats.capacity) or "?"
        local free
        if stats.unlimited then free = "unlimited"
        elseif type(stats.free) == "number" then free = formatBytes(stats.free)
        elseif stats.virtual then free = "virtual"
        else free = "unavailable" end

        local ratio = type(stats.used) == "number" and type(stats.capacity) == "number"
            and stats.capacity > 0 and stats.used / stats.capacity or nil
        local color = ratio and (ratio >= 0.9 and "e" or (ratio >= 0.7 and "6" or "0")) or "0"
        local state
        if mount.statsAvailable ~= true or stats.available == false then
            state = "stats unavailable"
        elseif stats.virtual then
            state = "virtual"
        elseif stats.readOnly then
            state = "read-only"
        else
            state = "accounted"
        end
        local detail = state
        if type(stats.pending) == "number" and stats.pending > 0 then
            detail = detail .. string.format(" | pending %s", formatBytes(stats.pending))
        end
        if type(ratio) == "number" then detail = detail .. string.format(" | %.1f%% used", ratio * 100) end
        if mount.statsError then detail = detail .. " | driver error: " .. tostring(mount.statsError) end
        if stats.error then detail = detail .. " | host stat error: " .. tostring(stats.error) end
        if compactLayout then
            addRow(rows, string.format("%s [%s]", tostring(mount.path or "?"),
                tostring(mount.fstype or "?")), "0")
            addRow(rows, string.format("  used %s / %s", used, capacity), color)
            addRow(rows, string.format("  free %s", free), "0")
            addRow(rows, "  " .. detail, (mount.statsError or stats.error) and "e" or "8")
        else
            addRow(rows, string.format("%s [%s]", tostring(mount.path or "?"),
                tostring(mount.fstype or "?")), "0")
            addRow(rows, string.format("  Used %s / %s | free %s", used, capacity, free), color)
            addRow(rows, "  " .. detail, (mount.statsError or stats.error) and "e" or "8")
        end
    end

    if source.recoveryAvailable then
        local recoveryOk, recovery = source.recoveryOk, source.recovery
        if recoveryOk and type(recovery) == "table" then
            addRow(rows, "VFS RECOVERY (last report)", "4")
            if compactLayout then
                addRow(rows, string.format("Scanned %d | restored %d",
                    recovery.scanned or 0, recovery.restored or 0), "0")
                addRow(rows, string.format("Preserved %d | ambiguous %d",
                    recovery.preserved or 0, recovery.ambiguous or 0), "0")
                addRow(rows, string.format("Failed %d | incomplete %s",
                    recovery.failed or 0, tostring(recovery.incomplete == true)),
                    ((recovery.failed or 0) > 0 or recovery.incomplete == true) and "e" or "0")
                addRow(rows, string.format("Issues: %d",
                    type(recovery.issues) == "table" and #recovery.issues or 0), "8")
            else
                addRow(rows, string.format("Scanned %d | restored %d | preserved %d | ambiguous %d",
                    recovery.scanned or 0, recovery.restored or 0,
                    recovery.preserved or 0, recovery.ambiguous or 0), "0")
                addRow(rows, string.format("Failed %d | incomplete %s | issues %d",
                    recovery.failed or 0, tostring(recovery.incomplete == true),
                    type(recovery.issues) == "table" and #recovery.issues or 0),
                    ((recovery.failed or 0) > 0 or recovery.incomplete == true) and "e" or "0")
            end
            for index, issue in ipairs(recovery.issues or {}) do
                if index > 8 then break end
                rows[#rows + 1] = { text = string.format("  %s %s: %s",
                    tostring(issue.kind or "issue"), tostring(issue.path or ""),
                    tostring(issue.detail or "")), fg = "e" }
            end
        elseif not recoveryOk then
            rows[#rows + 1] = { text = "Recovery report unavailable: " .. tostring(source.recoveryError or recovery), fg = "e" }
        end
    end
end

local function renderResources(data, rows)
    local totals, total = {}, 0
    local processes = data.processes or {}
    for _, process in ipairs(processes) do
        local kinds = process.resourceTypes or {}
        for kind, count in pairs(kinds) do
            if type(count) == "number" and count > 0 then
                totals[kind] = (totals[kind] or 0) + count
                total = total + count
            end
        end
    end

    addRow(rows, string.format("ACTIVE PROCESS-OWNED RESOURCES: %d", total), "4")
    addRow(rows, "BY RESOURCE TYPE", "4")
    for _, kind in ipairs(sortedKeys(totals)) do
        if compactLayout then
            addRow(rows, string.format("  %s: %d", kind, totals[kind]), "0")
        else
            addRow(rows, string.format("  %-24s %d", kind, totals[kind]), "0")
        end
    end
    addRow(rows, compactLayout and "PROCESS RESOURCE DETAILS" or "PID  PROCESS          COUNT  RESOURCE TYPES", "4")
    for _, process in ipairs(processes) do
        local kinds = process.resourceTypes or {}
        if (process.resourceCount or 0) > 0 then
            local summaries = {}
            for _, kind in ipairs(sortedKeys(kinds)) do
                if (kinds[kind] or 0) > 0 then
                    summaries[#summaries + 1] = tostring(kind) .. "=" .. tostring(kinds[kind])
                end
            end
            if compactLayout then
                addRow(rows, string.format("PID %d - %s", process.pid or 0,
                    tostring(process.name or "?")), "0")
                addRow(rows, string.format("  count %d | %s", process.resourceCount or 0,
                    table.concat(summaries, ", ")), "8")
            else
                addRow(rows, string.format("%-4d %-16.16s %-6d %s",
                    process.pid or 0, tostring(process.name or "?"), process.resourceCount or 0,
                    table.concat(summaries, ", ")), "0")
            end
        end
    end
    if total == 0 then rows[#rows + 1] = { text = "No process-owned resources are currently registered", fg = "8" } end

    addRow(rows, "ACTIVE LOCKS", "4")
    local lockSource = pageViewData.locks or {}
    local locksOk, locks = lockSource.ok, lockSource.data
    if locksOk and type(locks) == "table" then
        if #locks == 0 then
            rows[#rows + 1] = { text = "  (no active locks)", fg = "8" }
        else
            if not compactLayout then addRow(rows, "NAME                         OWNER WAITERS", "4") end
            for _, lock in ipairs(locks) do
                if compactLayout then
                    addRow(rows, tostring(lock.name or "?"), (lock.waiting or 0) > 0 and "6" or "0")
                    addRow(rows, string.format("  owner %s | waiters %d",
                        lock.owner and tostring(lock.owner) or "-", lock.waiting or 0), "8")
                else
                    addRow(rows, string.format("%-28.28s %-5s %d",
                        tostring(lock.name or "?"), lock.owner and tostring(lock.owner) or "-",
                        lock.waiting or 0), (lock.waiting or 0) > 0 and "6" or "0")
                end
            end
        end
    else
        rows[#rows + 1] = { text = "Lock diagnostics unavailable: " .. tostring(locks or lockSource.error), fg = "e" }
    end
    addRow(rows, "Note: accounting is not the Lua heap size", "8")
end

-- Collect page-specific service/HAL/VFS data once per refresh cycle. Rendering
-- and terminal resize are then pure transformations of cached snapshots and
-- never repeat RPCs, peripheral inventory calls, or VFS diagnostics.
local function samplePageViewData()
    pageViewData = {}

    if page == 7 then
        local callOk, serviceOk, result = pcall(sys.ipc.call, "supervisor", "list", nil, 0.5)
        pageViewData.services = {
            ok = callOk and serviceOk == true and type(result) == "table",
            data = result,
            error = not callOk and serviceOk or (serviceOk ~= true and result or "invalid supervisor response"),
        }
    elseif page == 8 then
        local hardware = {}
        pageViewData.hardware = hardware
        if sys.hal and type(sys.hal.profile) == "function" then
            hardware.profileOk, hardware.profile = pcall(sys.hal.profile)
            if not hardware.profileOk then hardware.profileError = hardware.profile end
        else
            hardware.profileError = "HAL diagnostics unavailable"
        end

        local api = getHardwareMonitor()
        hardware.hwmonAvailable = api ~= nil
        if api then
            local ok, report = pcall(api.snapshot)
            if ok and type(report) == "table" and type(report.devices) == "table" then
                hardware.report = report
            else
                hardware.hwmonError = ok and "invalid hwmon snapshot" or report
            end
        end

        if not hardware.report then
            if sys.hal and type(sys.hal.list) == "function" then
                hardware.fallbackOk, hardware.fallback = pcall(sys.hal.list)
                if not hardware.fallbackOk then hardware.fallbackError = hardware.fallback end
            else
                hardware.fallbackError = "HAL inventory unavailable"
            end
        end
    elseif page == 9 then
        local filesystems = {}
        pageViewData.filesystems = filesystems
        if sys.fs and type(sys.fs.mounts) == "function" then
            filesystems.mountsOk, filesystems.mounts = pcall(sys.fs.mounts)
            if not filesystems.mountsOk then filesystems.mountsError = filesystems.mounts end
            if filesystems.mountsOk and type(filesystems.mounts) == "table" then
                table.sort(filesystems.mounts, function(a, b)
                    return tostring(a.path or "") < tostring(b.path or "")
                end)
            end
        else
            filesystems.mountsError = "VFS mount diagnostics unavailable"
        end
        if sys.fs and type(sys.fs.recoveryStatus) == "function" then
            filesystems.recoveryAvailable = true
            filesystems.recoveryOk, filesystems.recovery = pcall(sys.fs.recoveryStatus)
            if not filesystems.recoveryOk then filesystems.recoveryError = filesystems.recovery end
        end
    elseif page == 10 then
        local locks = {}
        pageViewData.locks = locks
        if sys.lock and type(sys.lock.list) == "function" then
            locks.ok, locks.data = pcall(sys.lock.list)
            if not locks.ok then locks.error = locks.data end
        else
            locks.error = "lock diagnostics unavailable"
        end
    elseif page == 11 then
        local history = { available = false }
        pageViewData.hardwareHistory = history
        local api = getHardwareMonitor()
        if not api or type(api.history) ~= "function" then
            history.error = "hwmon service not running"
        else
            local ok, events = pcall(api.history, 48)
            if ok and type(events) == "table" then
                history.available = true
                history.events = events
            else
                history.error = ok and "invalid history response" or events
            end
        end
    end
end

local function reattachTTY()
    local current = sys.registry.get("tty")
    if not current then return false end
    tty = current
    local ok, err = bindUi()
    if not ok then return false, err end
    enteredAlt = tty.enterAltScreen and tty.enterAltScreen(ttyId) == true or false
    tty.setCursorBlink(ttyId, false)
    return true
end

local cachedRows = {}
local cachedError = nil
local cachedData = nil

local function buildRows(data, width)
    compactLayout = layout.isCompact(width)
    local rows = {}
    if page == 1 then renderOverview(data, rows)
    elseif page == 2 then renderProcesses(data, rows)
    elseif page == 3 then renderScheduler(data, rows)
    elseif page == 4 then renderIpc(data, rows)
    elseif page == 5 then renderQuotas(data, rows)
    elseif page == 6 then renderProcessQuotas(data, rows)
    elseif page == 7 then renderServices(rows)
    elseif page == 8 then renderHardware(rows)
    elseif page == 9 then renderFilesystems(rows)
    elseif page == 10 then renderResources(data, rows)
    elseif page == 11 then renderHardwareHistory(rows)
    end
    return layout.wrapRows(rows, width)
end

-- Draw the current cached view only. Scrolling changes the viewport, not the
-- sampled kernel metrics; this avoids making cumulative counters appear to
-- jump simply because the user moves through a long page.
local function renderFrame()
    local width, height = tty.getSize()
    width = math.max(1, math.floor(tonumber(width) or 1))
    height = math.max(1, math.floor(tonumber(height) or 1))
    ui:clear()

    local header
    if layout.isCompact(width) then
        header = string.format("SYSMON 0.5.0.2 | %02d/%02d %s", page, #PAGE_NAMES, PAGE_NAMES[page])
    else
        header = string.format("NYXOS SYSMON 0.5.0.2 | %s | page %d/%d",
            PAGE_NAMES[page], page, #PAGE_NAMES)
    end
    ui:drawHeader(layout.fit(header, width), nil, { fg = "9", bg = "f" })
    if cachedError then
        drawRow(3, "Kernel monitoring error: " .. cachedError, "e", "f", width)
        scrollOffset = 0
    else
        local available = math.max(0, height - 2)
        local maxOffset = math.max(0, #cachedRows - available)
        scrollOffset = math.max(0, math.min(scrollOffset, maxOffset))
        for i = 1, available do
            local row = cachedRows[scrollOffset + i]
            if row then drawRow(i + 1, row.text, row.fg, "f", width) end
        end
    end

    -- One persistent navigation bar for every page and scroll position.
    -- Inverse colors distinguish the footer from data without changing layout.
    ui:drawFooter(layout.footerText(width), { fg = "f", bg = "8" })
end

-- Refresh the read-only snapshot and rebuild rows only when data is due or
-- the selected page changes. Input used only for scrolling calls renderFrame.
local function refreshAndRender()
    local data, err = snapshot()
    cachedError = err
    cachedData = data
    cachedRows = {}
    if not err then
        samplePageViewData()
        local width = tty.getSize()
        cachedRows = buildRows(data, width)
    end
    renderFrame()
end

local function selectPage(target)
    if type(target) ~= "number" or target < 1 or target > #PAGE_NAMES or page == target then
        return false
    end
    page = target
    scrollOffset = 0
    refreshAndRender()
    return true
end

local pageKeyMap = {}
local pageKeyNames = { "one", "two", "three", "four", "five", "six", "seven", "eight", "nine" }
for index, name in ipairs(pageKeyNames) do
    local code = keys[name]
    if type(code) == "number" then pageKeyMap[code] = index end
end
if type(keys.zero) == "number" then pageKeyMap[keys.zero] = 10 end

local okRun, runErr = xpcall(function()
    enteredAlt = tty.enterAltScreen and tty.enterAltScreen(ttyId) == true or false
    if not enteredAlt then tty.clear(ttyId) end
    tty.setCursorBlink(ttyId, false)
    refreshAndRender()
    local nextRefresh = sys.time.uptime() + REFRESH_SECONDS

    while active do
        local remaining = nextRefresh - sys.time.uptime()
        if remaining <= 0 then
            refreshAndRender()
            nextRefresh = sys.time.uptime() + REFRESH_SECONDS
        else
            local message, recvErr = sys.ipc.recv(remaining)
            if message then
                if message.topic == "proc.signal" then
                    active = false
                elseif message.topic == "tty.ready" then
                    if reattachTTY() then refreshAndRender() end
                    nextRefresh = sys.time.uptime() + REFRESH_SECONDS
                elseif message.topic == "tty.input" and type(message.payload) == "table" then
                    local input = message.payload
                    if input.ev == "char" and type(input.p1) == "string" then
                        -- Digit shortcuts are deliberately not handled from
                        -- char events: CC:Tweaked may repeat chars while a key
                        -- is held. Page selection is edge-triggered below.
                        if keys.h == nil and input.p1:lower() == "h" then
                            if selectPage(11) then nextRefresh = sys.time.uptime() + REFRESH_SECONDS end
                        elseif keys.q == nil and input.p1:lower() == "q" then
                            active = false
                        end
                    elseif input.ev == "key" then
                        local isHeld = input.p2 == true
                        local targetPage = pageKeyMap[input.p1]
                        if not isHeld and targetPage then
                            if selectPage(targetPage) then nextRefresh = sys.time.uptime() + REFRESH_SECONDS end
                        elseif not isHeld and keys.h ~= nil and input.p1 == keys.h then
                            if selectPage(11) then nextRefresh = sys.time.uptime() + REFRESH_SECONDS end
                        elseif not isHeld and keys.q ~= nil and input.p1 == keys.q then
                            active = false
                        else
                            local changed = false
                            local pageChanged = false
                            if input.p1 == keys.up then
                                scrollOffset = math.max(0, scrollOffset - 3)
                                changed = true
                            elseif input.p1 == keys.down then
                                scrollOffset = scrollOffset + 3
                                changed = true
                            elseif input.p1 == keys.pageUp then
                                scrollOffset = math.max(0, scrollOffset - 8)
                                changed = true
                            elseif input.p1 == keys.pageDown then
                                scrollOffset = scrollOffset + 8
                                changed = true
                            elseif input.p1 == keys.home then
                                scrollOffset = 0
                                changed = true
                            elseif endKey ~= nil and input.p1 == endKey then
                                scrollOffset = 1000000000
                                changed = true
                            elseif input.p1 == keys.left then
                                page = page > 1 and page - 1 or #PAGE_NAMES
                                scrollOffset = 0
                                changed = true
                                pageChanged = true
                            elseif input.p1 == keys.right then
                                page = page < #PAGE_NAMES and page + 1 or 1
                                scrollOffset = 0
                                changed = true
                                pageChanged = true
                            end
                            if changed then
                                if pageChanged then
                                    refreshAndRender()
                                    nextRefresh = sys.time.uptime() + REFRESH_SECONDS
                                else
                                    renderFrame()
                                end
                            end
                        end
                    elseif input.ev == "mouse_scroll" and type(input.p1) == "number" then
                        scrollOffset = math.max(0, scrollOffset + (input.p1 > 0 and 3 or -3))
                        renderFrame()
                    elseif input.ev == "term_resize" then
                        if not cachedError and cachedData then
                            local width = tty.getSize()
                            cachedRows = buildRows(cachedData, width)
                        end
                        renderFrame()
                    end
                end
            elseif recvErr == "timeout" then
                refreshAndRender()
                nextRefresh = sys.time.uptime() + REFRESH_SECONDS
            end
        end
    end
end, function(err)
    return tostring(err)
end)

if tty then
    local restored = enteredAlt and tty.leaveAltScreen and tty.leaveAltScreen(ttyId) == true
    if not restored then
        tty.clear(ttyId)
        tty.setCursorBlink(ttyId, true)
    end
end

if not okRun then
    sys.io.err("sysmon: " .. tostring(runErr))
    sys.proc.exit(1)
end
sys.proc.exit(0)
