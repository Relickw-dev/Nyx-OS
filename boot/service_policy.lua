-- /boot/service_policy.lua | NyxOS Service Supervisor Policy v0.3.2
-- Pure policy helpers: no kernel, filesystem, IPC, or process access.
return function(options)
    if options ~= nil and type(options) ~= "table" then
        error("service policy options must be a table", 2)
    end
    options = options or {}

    local defaults = {
        initial = options.initialDelay or 0.5,
        maximum = options.maximumDelay or 8,
        stableAfter = options.stableAfter or 30,
    }

    local function finiteNumber(value)
        return type(value) == "number" and value == value
            and value ~= math.huge and value ~= -math.huge
    end

    local function validDelay(value, minimum, maximum)
        return finiteNumber(value) and value >= minimum and value <= maximum
    end

    local function restartSettings(config)
        if type(config) ~= "table" then
            return nil, "service configuration must be a table"
        end
        if config.restart ~= nil and config.restart ~= "always"
            and config.restart ~= "on-failure" and config.restart ~= "never" then
            return nil, "restart must be always, on-failure, or never"
        end
        local raw = config.restart_backoff
        if raw == nil then
            return {
                initial = defaults.initial,
                maximum = defaults.maximum,
                stableAfter = defaults.stableAfter,
            }
        end
        if type(raw) ~= "table" then
            return nil, "restart_backoff must be a table"
        end
        for key in pairs(raw) do
            if key ~= "initial" and key ~= "maximum" and key ~= "stable_after" then
                return nil, "unknown restart_backoff field: " .. tostring(key)
            end
        end
        local initial = raw.initial == nil and defaults.initial or raw.initial
        local maximum = raw.maximum == nil and defaults.maximum or raw.maximum
        local stableAfter = raw.stable_after == nil and defaults.stableAfter or raw.stable_after
        if not validDelay(initial, 0.1, 60) then
            return nil, "restart_backoff.initial must be between 0.1 and 60 seconds"
        end
        if not validDelay(maximum, initial, 300) then
            return nil, "restart_backoff.maximum must be between initial and 300 seconds"
        end
        if not validDelay(stableAfter, 1, 3600) then
            return nil, "restart_backoff.stable_after must be between 1 and 3600 seconds"
        end
        return { initial = initial, maximum = maximum, stableAfter = stableAfter }
    end

    local function restartDelay(attempt, settings)
        if not finiteNumber(attempt) or attempt < 1 or attempt % 1 ~= 0 then
            return nil, "restart attempt must be a positive integer"
        end
        settings = settings or defaults
        if type(settings) ~= "table"
            or not validDelay(settings.initial, 0.1, 60)
            or not validDelay(settings.maximum, settings.initial, 300) then
            return nil, "invalid restart backoff settings"
        end
        local delay = settings.initial
        local remaining = attempt - 1
        while remaining > 0 and delay < settings.maximum do
            delay = math.min(settings.maximum, delay * 2)
            remaining = remaining - 1
        end
        return delay
    end

    local function buildProviderMap(serviceOrder, services)
        if type(serviceOrder) ~= "table" or type(services) ~= "table" then
            return nil, "provider map inputs must be tables"
        end
        local providers = {}
        local function claim(name, serviceName)
            if type(name) ~= "string" or name == "" then
                return false, "provider names must be non-empty strings"
            end
            local existing = providers[name]
            if existing and existing ~= serviceName then
                return false, "provider name '" .. name .. "' is claimed by both "
                    .. existing .. " and " .. serviceName
            end
            providers[name] = serviceName
            return true
        end

        for _, serviceName in ipairs(serviceOrder) do
            local service = services[serviceName]
            local config = type(service) == "table" and (service.cfg or service) or nil
            if type(config) ~= "table" then
                return nil, "missing service configuration for " .. tostring(serviceName)
            end
            local claimed, claimErr = claim(serviceName, serviceName)
            if not claimed then return nil, claimErr end

            local provides = config.provides
            if type(provides) == "string" then
                if provides == "" then return nil, "provides must not be empty for " .. serviceName end
                claimed, claimErr = claim(provides, serviceName)
                if not claimed then return nil, claimErr end
            elseif provides ~= nil then
                if type(provides) ~= "table" then
                    return nil, "provides must be a string or array for " .. serviceName
                end
                local count = 0
                for key in pairs(provides) do
                    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
                        return nil, "provides must be a dense array for " .. serviceName
                    end
                    count = count + 1
                end
                for index = 1, count do
                    if provides[index] == nil then
                        return nil, "provides must not contain array holes for " .. serviceName
                    end
                end
                for _, provided in ipairs(provides) do
                    claimed, claimErr = claim(provided, serviceName)
                    if not claimed then return nil, claimErr end
                end
            end
        end
        return providers
    end

    local function buildDependencyGraph(serviceOrder, services, providerMap)
        if type(serviceOrder) ~= "table" or type(services) ~= "table"
            or type(providerMap) ~= "table" then
            return nil, "dependency graph inputs must be tables"
        end
        local graph = {}
        for _, name in ipairs(serviceOrder) do
            graph[name] = {}
        end
        for _, name in ipairs(serviceOrder) do
            local service = services[name]
            local config = type(service) == "table" and (service.cfg or service) or nil
            if type(config) ~= "table" then
                return nil, "missing service configuration for " .. tostring(name)
            end
            local dependencies = config.depends
            if dependencies ~= nil and type(dependencies) ~= "table" then
                return nil, "depends must be a table for " .. tostring(name)
            end
            local dependencyCount = 0
            for key in pairs(dependencies or {}) do
                if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
                    return nil, "depends must be a dense array for " .. tostring(name)
                end
                dependencyCount = dependencyCount + 1
            end
            for index = 1, dependencyCount do
                if dependencies[index] == nil then
                    return nil, "depends must not contain array holes for " .. tostring(name)
                end
            end
            local seen = {}
            for _, dependency in ipairs(dependencies or {}) do
                if type(dependency) ~= "string" or dependency == "" then
                    return nil, "invalid dependency in service " .. tostring(name)
                end
                local provider = providerMap[dependency]
                if provider == nil and services[dependency] ~= nil then
                    provider = dependency
                end
                -- Dependencies provided externally by a non-manifest registry
                -- provider are intentionally not represented in this graph.
                if provider and graph[provider] then
                    if not seen[provider] then
                        graph[provider][#graph[provider] + 1] = name
                        seen[provider] = true
                    end
                end
            end
        end
        return graph
    end

    local function dependentOrder(root, graph)
        if type(root) ~= "string" or type(graph) ~= "table" then
            return nil, "root and dependency graph are required"
        end
        if graph[root] == nil then return {}, nil end

        -- Discover the downstream subgraph. The root is already running, so
        -- its outgoing edges do not contribute to the remaining indegrees.
        local reachable, discovered = {}, { [root] = true }
        local queue, head = { root }, 1
        while head <= #queue do
            local current = queue[head]
            head = head + 1
            for _, child in ipairs(graph[current] or {}) do
                if child == root then
                    return nil, "circular service dependency involving " .. root
                end
                if graph[child] == nil then
                    return nil, "dependency graph references unknown service " .. tostring(child)
                end
                if not discovered[child] then
                    discovered[child] = true
                    reachable[#reachable + 1] = child
                    queue[#queue + 1] = child
                end
            end
        end

        -- Kahn ordering is required instead of a plain DFS: a dependent may
        -- require multiple providers in the same downstream tree (a diamond).
        local indegree = {}
        for _, name in ipairs(reachable) do indegree[name] = 0 end
        for _, provider in ipairs(reachable) do
            for _, child in ipairs(graph[provider] or {}) do
                if discovered[child] then indegree[child] = indegree[child] + 1 end
            end
        end

        local ordered, emitted = {}, {}
        while #ordered < #reachable do
            local candidate
            for _, name in ipairs(reachable) do
                if not emitted[name] and indegree[name] == 0 then
                    candidate = name
                    break
                end
            end
            if not candidate then
                return nil, "circular service dependency below " .. root
            end
            emitted[candidate] = true
            ordered[#ordered + 1] = candidate
            for _, child in ipairs(graph[candidate] or {}) do
                if indegree[child] ~= nil then indegree[child] = indegree[child] - 1 end
            end
        end
        return ordered
    end

    local function validateDependencyGraph(serviceOrder, graph)
        if type(serviceOrder) ~= "table" or type(graph) ~= "table" then
            return false, "service order and graph must be tables"
        end
        for _, name in ipairs(serviceOrder) do
            local order, err = dependentOrder(name, graph)
            if not order then return false, err end
        end
        return true
    end

    return {
        restartSettings = restartSettings,
        restartDelay = restartDelay,
        buildProviderMap = buildProviderMap,
        buildDependencyGraph = buildDependencyGraph,
        dependentOrder = dependentOrder,
        validateDependencyGraph = validateDependencyGraph,
    }
end
