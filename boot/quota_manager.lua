-- /boot/quota_manager.lua | NyxOS Resource Quotas v0.3.2
-- NYXOS-FILE id=quota_manager kind=factory abi=2 build=nyxos-0.5.23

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
    local processStates = {}
    local activeLeases = {}

    local function snapshotOwner(owner)
        if type(owner) ~= "table" then return { pid = nil, name = nil } end
        local pid = rawget(owner, "pid")
        if type(pid) ~= "number" or pid ~= pid or pid == math.huge
            or pid == -math.huge or pid % 1 ~= 0 then
            pid = nil
        end
        local name = rawget(owner, "name")
        if type(name) ~= "string" then name = nil end
        return { pid = pid, name = name }
    end

    local function stateOwnerPid(state)
        local owner = type(state) == "table" and rawget(state, "owner") or nil
        local pid = type(owner) == "table" and rawget(owner, "pid") or nil
        return tostring(pid or "?")
    end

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
        local state = {
            owner = snapshotOwner(owner),
            limits = limits,
            usage = {},
            leases = {},
            leaseCount = 0,
            closed = false,
        }
        processStates[state] = true
        return state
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
        activeLeases[lease] = true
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
        activeLeases[lease] = nil
        if lease.localActive and lease.state then
            local state = lease.state
            state.usage[lease.kind] = math.max(0, (state.usage[lease.kind] or 0) - lease.amount)
            state.leases[lease] = nil
            state.leaseCount = math.max(0, state.leaseCount - 1)
            if state.closed and state.leaseCount == 0 then
                processStates[state] = nil
            end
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
        if state.leaseCount == 0 then processStates[state] = nil end
        return released
    end

    function Manager.snapshot(state)
        local out = { owner = state and snapshotOwner(state.owner) or nil,
            usage = {}, limits = {}, totalLeases = 0 }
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

    function Manager.audit()
        local errors = {}
        local computedGlobal = {}
        local activeCount = 0
        local stateCount = 0
        local activeLeaseIds = {}
        for kind in pairs(globalLimits) do computedGlobal[kind] = 0 end

        for lease in pairs(activeLeases) do
            activeCount = activeCount + 1
            if type(lease) ~= "table" or lease.active ~= true then
                errors[#errors + 1] = "active lease registry contains an inactive or invalid lease"
            else
                local kind = lease.kind
                local amount = lease.amount
                if not isInteger(lease.id) or lease.id <= 0 then
                    errors[#errors + 1] = "active lease has an invalid ID"
                elseif activeLeaseIds[lease.id] then
                    errors[#errors + 1] = "active lease ID is duplicated"
                else
                    activeLeaseIds[lease.id] = true
                end

                local kindValid = type(kind) == "string" and globalLimits[kind] ~= nil
                local amountValid = isInteger(amount) and amount > 0
                if not kindValid then
                    errors[#errors + 1] = "active lease has an unknown quota kind"
                elseif not amountValid then
                    errors[#errors + 1] = "active lease has an invalid amount for " .. kind
                end

                if lease.globalActive == true then
                    if kindValid and amountValid then
                        computedGlobal[kind] = (computedGlobal[kind] or 0) + amount
                    end
                elseif lease.globalActive ~= false then
                    errors[#errors + 1] = "active lease has an invalid globalActive flag"
                end

                if lease.localActive == true then
                    local state = lease.state
                    if type(state) ~= "table" or processStates[state] ~= true then
                        errors[#errors + 1] = "local lease references an untracked process quota state"
                    elseif type(state.leases) ~= "table" or state.leases[lease] ~= true then
                        errors[#errors + 1] = "local lease is missing from its process state"
                    end
                elseif lease.localActive == false then
                    if lease.state ~= nil then
                        errors[#errors + 1] = "global-only lease unexpectedly references a process state"
                    end
                else
                    errors[#errors + 1] = "active lease has an invalid localActive flag"
                end
                if lease.localActive ~= true and lease.globalActive ~= true then
                    errors[#errors + 1] = "active lease has no active accounting scope"
                end
            end
        end

        local globalReport = { usage = {}, computedUsage = {}, limits = {} }
        for kind, limit in pairs(globalLimits) do
            local actual = globalUsage[kind]
            local expected = computedGlobal[kind] or 0
            globalReport.usage[kind] = actual
            globalReport.computedUsage[kind] = expected
            globalReport.limits[kind] = limit
            if not isInteger(actual) then
                errors[#errors + 1] = "global " .. kind .. " usage is not a non-negative integer"
            elseif actual ~= expected then
                errors[#errors + 1] = string.format(
                    "global %s usage mismatch (stored=%d computed=%d)",
                    kind, actual, expected)
            end
            if not isInteger(actual) or actual < 0 or actual > limit then
                errors[#errors + 1] = "global " .. kind .. " usage is outside its configured limit"
            end
        end

        local stateReports = {}
        for state in pairs(processStates) do
            stateCount = stateCount + 1
            if type(state) ~= "table" then
                errors[#errors + 1] = "process quota registry contains an invalid state"
            else
                local stateLeases = type(state.leases) == "table" and state.leases or {}
                local usage = type(state.usage) == "table" and state.usage or {}
                local limits = type(state.limits) == "table" and state.limits or {}
                if type(state.leases) ~= "table" then
                    errors[#errors + 1] = "process quota state has no lease set"
                end
                if type(state.usage) ~= "table" then
                    errors[#errors + 1] = "process quota state has no usage table"
                end
                if type(state.limits) ~= "table" then
                    errors[#errors + 1] = "process quota state has no limits table"
                end
                if type(state.closed) ~= "boolean" then
                    errors[#errors + 1] = "process quota state has an invalid closed flag"
                end
                if type(state.owner) ~= "table" then
                    errors[#errors + 1] = "process quota state has no owner snapshot"
                else
                    local ownerPid = rawget(state.owner, "pid")
                    local ownerName = rawget(state.owner, "name")
                    if ownerPid ~= nil and (not isInteger(ownerPid) or ownerPid < 0) then
                        errors[#errors + 1] = "process quota state has an invalid owner PID"
                    end
                    if ownerName ~= nil and type(ownerName) ~= "string" then
                        errors[#errors + 1] = "process quota state has an invalid owner name"
                    end
                end

                local computedLocal = {}
                local localCount = 0
                for lease in pairs(stateLeases) do
                    localCount = localCount + 1
                    if activeLeases[lease] ~= true or type(lease) ~= "table"
                        or lease.active ~= true or lease.localActive ~= true
                        or lease.state ~= state then
                        errors[#errors + 1] = "process state contains an invalid local lease"
                    elseif type(lease.kind) == "string" and isInteger(lease.amount)
                        and lease.amount > 0 then
                        computedLocal[lease.kind] = (computedLocal[lease.kind] or 0) + lease.amount
                    end
                end
                if not isInteger(state.leaseCount) or state.leaseCount < 0
                    or localCount ~= state.leaseCount then
                    errors[#errors + 1] = string.format(
                        "process PID %s lease count mismatch (stored=%s computed=%d)",
                        stateOwnerPid(state),
                        tostring(state.leaseCount), localCount)
                end

                local kinds = {}
                for kind in pairs(limits) do kinds[kind] = true end
                for kind in pairs(usage) do kinds[kind] = true end
                for kind in pairs(computedLocal) do kinds[kind] = true end
                for kind in pairs(kinds) do
                    local actual = usage[kind]
                    if actual == nil then actual = 0 end
                    local expected = computedLocal[kind] or 0
                    local limit = limits[kind]
                    if not isInteger(actual) or actual ~= expected then
                        errors[#errors + 1] = string.format(
                            "process PID %s %s usage mismatch (stored=%s computed=%d)",
                            stateOwnerPid(state),
                            tostring(kind), tostring(actual), expected)
                    end
                    if not isInteger(limit) or limit < 0 or not isInteger(actual)
                        or actual < 0 or actual > limit then
                        errors[#errors + 1] = string.format(
                            "process PID %s %s usage is outside its configured limit",
                            stateOwnerPid(state), tostring(kind))
                    end
                end
                if state.closed == true and localCount == 0 then
                    errors[#errors + 1] = "closed process quota state remained registered without leases"
                end
                stateReports[#stateReports + 1] = {
                    owner = snapshotOwner(state.owner),
                    closed = state.closed == true,
                    leaseCount = localCount,
                }
            end
        end
        table.sort(stateReports, function(a, b)
            return (a.owner.pid or 0) < (b.owner.pid or 0)
        end)

        return {
            ok = #errors == 0,
            errorCount = #errors,
            errors = errors,
            activeLeases = activeCount,
            processStates = stateCount,
            global = globalReport,
            processes = stateReports,
        }
    end

    function Manager.getDefaults()
        local process, global = {}, {}
        for kind, value in pairs(processDefaults) do process[kind] = value end
        for kind, value in pairs(globalLimits) do global[kind] = value end
        return process, global
    end

    return Manager
end
