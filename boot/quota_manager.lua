-- /boot/quota_manager.lua | NyxOS Resource Quotas v0.3.2
-- Bounded per-process and global resource accounting. Leases are idempotent,
-- can be resized for byte quotas, and keep local/global accounting consistent.

return function(options)
    options = options or {}
    if type(options) ~= "table" then error("Quota manager options must be a table", 2) end
    if options.processDefaults ~= nil and type(options.processDefaults) ~= "table" then
        error("processDefaults must be a table", 2)
    end
    if options.globalLimits ~= nil and type(options.globalLimits) ~= "table" then
        error("globalLimits must be a table", 2)
    end

    local DEFAULT_PROCESS_LIMITS = {
        timers = 32,
        file_handles = 64,
        ipc_messages = 256,
        ipc_critical_messages = 16,
        ipc_payload_bytes = 32768,
        ipc_critical_payload_bytes = 16384,
        ipc_payload_entries = 2048,
        ipc_critical_payload_entries = 512,
        ipc_subscriptions = 64,
        pending_rpc = 16,
        pending_host_events = 16,
        child_processes = 32,
        pipes = 16,
        pipe_buffer_bytes = 65536,
        locks = 16,
        registry_entries = 8,
    }

    local DEFAULT_GLOBAL_LIMITS = {
        processes = 128,
        child_processes = 128,
        timers = 512,
        file_handles = 1024,
        ipc_messages = 4096,
        ipc_critical_messages = 256,
        ipc_payload_bytes = 262144,
        ipc_critical_payload_bytes = 131072,
        ipc_payload_entries = 16384,
        ipc_critical_payload_entries = 4096,
        ipc_subscriptions = 1024,
        pending_rpc = 256,
        pending_host_events = 256,
        pipes = 128,
        pipe_buffer_bytes = 524288,
        locks = 256,
        registry_entries = 64,
    }

    local processDefaults = {}
    local globalLimits = {}
    for kind, value in pairs(DEFAULT_PROCESS_LIMITS) do processDefaults[kind] = value end
    for kind, value in pairs(DEFAULT_GLOBAL_LIMITS) do globalLimits[kind] = value end
    for kind, value in pairs(options.processDefaults or {}) do processDefaults[kind] = value end
    for kind, value in pairs(options.globalLimits or {}) do globalLimits[kind] = value end

    local globalUsage = {}
    local nextLeaseId = 1

    local function isInteger(value)
        return type(value) == "number" and value == value and value ~= math.huge
            and value ~= -math.huge and value % 1 == 0
    end

    for kind, limit in pairs(globalLimits) do
        if type(kind) ~= "string" or kind == "" or not isInteger(limit) or limit < 0 then
            error("Global quota limits must be named non-negative integers", 2)
        end
        globalUsage[kind] = 0
    end
    for kind, limit in pairs(processDefaults) do
        if type(kind) ~= "string" or globalLimits[kind] == nil then
            error("Unknown process quota default: " .. tostring(kind), 2)
        end
        if not isInteger(limit) or limit < 0 or limit > globalLimits[kind] then
            error("Invalid process quota default for " .. tostring(kind), 2)
        end
    end

    local function validateLimit(kind, value)
        if globalLimits[kind] == nil then return false, "Unknown quota kind: " .. tostring(kind) end
        if not isInteger(value) or value < 0 then
            return false, "Quota limit must be a non-negative integer: " .. tostring(kind)
        end
        if value > globalLimits[kind] then
            return false, "Quota limit exceeds global maximum for " .. tostring(kind)
        end
        return true
    end

    local function createState(owner, overrides)
        local limits = {}
        for kind, value in pairs(processDefaults) do limits[kind] = value end
        if overrides ~= nil then
            if type(overrides) ~= "table" then return nil, "Quota overrides must be a table" end
            for kind, value in pairs(overrides) do
                local ok, err = validateLimit(kind, value)
                if not ok then return nil, err end
                limits[kind] = value
            end
        end
        return {
            owner = owner,
            limits = limits,
            usage = {},
            leases = {},
            leaseCount = 0,
            closed = false,
        }
    end

    local function acquireParts(state, kind, amount, useLocal, useGlobal)
        amount = amount == nil and 1 or amount
        if type(kind) ~= "string" or kind == "" then return nil, "Invalid quota kind" end
        if not isInteger(amount) or amount <= 0 then return nil, "Quota amount must be a positive integer" end
        local hardLimit = globalLimits[kind]
        if hardLimit == nil then return nil, "Unknown quota kind: " .. kind end
        if state and state.closed then return nil, "Process quota state is closed" end

        local localCurrent = 0
        local localLimit = nil
        if useLocal then
            if not state then return nil, "Process quota state is required" end
            localCurrent = state.usage[kind] or 0
            localLimit = state.limits[kind]
            if localLimit == nil then return nil, "No process quota configured for " .. kind end
            if localCurrent + amount > localLimit then
                return nil, string.format("Process quota exceeded for %s (%d/%d)",
                    kind, localCurrent, localLimit)
            end
        end

        local globalCurrent = globalUsage[kind] or 0
        if useGlobal and globalCurrent + amount > hardLimit then
            return nil, string.format("Global quota exceeded for %s (%d/%d)",
                kind, globalCurrent, hardLimit)
        end

        local lease = {
            id = nextLeaseId,
            state = useLocal and state or nil,
            kind = kind,
            amount = amount,
            localActive = useLocal,
            globalActive = useGlobal,
            active = true,
        }
        nextLeaseId = nextLeaseId + 1

        if useLocal then
            state.usage[kind] = localCurrent + amount
            state.leases[lease] = true
            state.leaseCount = state.leaseCount + 1
        end
        if useGlobal then globalUsage[kind] = globalCurrent + amount end
        return lease
    end

    local Manager = {}

    function Manager.createProcess(owner, overrides)
        return createState(owner, overrides)
    end

    function Manager.acquire(state, kind, amount)
        return acquireParts(state, kind, amount, true, true)
    end

    function Manager.acquireGlobal(kind, amount)
        return acquireParts(nil, kind, amount, false, true)
    end

    function Manager.acquireLocal(state, kind, amount)
        return acquireParts(state, kind, amount, true, false)
    end

    function Manager.release(lease)
        if type(lease) ~= "table" or not lease.active then return false, "Quota lease is not active" end
        lease.active = false
        if lease.localActive and lease.state then
            local state = lease.state
            state.usage[lease.kind] = math.max(0, (state.usage[lease.kind] or 0) - lease.amount)
            state.leases[lease] = nil
            state.leaseCount = math.max(0, state.leaseCount - 1)
        end
        if lease.globalActive then
            globalUsage[lease.kind] = math.max(0, (globalUsage[lease.kind] or 0) - lease.amount)
        end
        return true
    end

    function Manager.resize(lease, newAmount)
        if type(lease) ~= "table" or not lease.active then return false, "Quota lease is not active" end
        if not isInteger(newAmount) or newAmount < 0 then return false, "New quota amount must be a non-negative integer" end
        local delta = newAmount - lease.amount
        if delta == 0 then return true end

        if delta > 0 then
            if lease.localActive and lease.state then
                local state = lease.state
                if state.closed then return false, "Process quota state is closed" end
                local current = state.usage[lease.kind] or 0
                local limit = state.limits[lease.kind] or 0
                if current + delta > limit then
                    return false, string.format("Process quota exceeded for %s (%d/%d)",
                        lease.kind, current, limit)
                end
            end
            if lease.globalActive then
                local current = globalUsage[lease.kind] or 0
                local limit = globalLimits[lease.kind] or 0
                if current + delta > limit then
                    return false, string.format("Global quota exceeded for %s (%d/%d)",
                        lease.kind, current, limit)
                end
            end
        end

        if lease.localActive and lease.state then
            local state = lease.state
            state.usage[lease.kind] = math.max(0, (state.usage[lease.kind] or 0) + delta)
        end
        if lease.globalActive then
            globalUsage[lease.kind] = math.max(0, (globalUsage[lease.kind] or 0) + delta)
        end
        lease.amount = newAmount
        if newAmount == 0 then return Manager.release(lease) end
        return true
    end

    function Manager.releaseAllLocal(state, preserveKinds)
        if type(state) ~= "table" then return 0 end
        preserveKinds = type(preserveKinds) == "table" and preserveKinds or {}
        local leases = {}
        for lease in pairs(state.leases) do
            if not preserveKinds[lease.kind] then leases[#leases + 1] = lease end
        end
        table.sort(leases, function(a, b) return a.id > b.id end)
        local released = 0
        for i = 1, #leases do
            if Manager.release(leases[i]) then released = released + 1 end
        end
        state.closed = true
        return released
    end

    function Manager.snapshot(state)
        local out = { owner = state and state.owner or nil, usage = {}, limits = {}, totalLeases = 0 }
        if not state then return out end
        out.totalLeases = state.leaseCount or 0
        for kind, limit in pairs(state.limits) do
            out.limits[kind] = limit
            out.usage[kind] = state.usage[kind] or 0
        end
        return out
    end

    function Manager.snapshotGlobal()
        local out = { usage = {}, limits = {}, remaining = {} }
        for kind, limit in pairs(globalLimits) do
            local usage = globalUsage[kind] or 0
            out.usage[kind] = usage
            out.limits[kind] = limit
            out.remaining[kind] = math.max(0, limit - usage)
        end
        return out
    end

    function Manager.getDefaults()
        local process, global = {}, {}
        for kind, value in pairs(processDefaults) do process[kind] = value end
        for kind, value in pairs(globalLimits) do global[kind] = value end
        return process, global
    end

    return Manager
end
