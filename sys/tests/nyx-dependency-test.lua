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

local function contains(value, fragment)
    return type(value) == "string"
        and value:find(fragment, 1, true) ~= nil
end

local function readSource(path)
    local h, err = sys.fs.open(path, "r")
    assert(h, "!")

    local ok, source = pcall(h.readAll)
    local closeOK, closeResult = pcall(h.close)

    assert(ok, "!")
    assert(closeOK and closeResult ~= false,
        "!")

    return source
end

local function loadModule(path, env)
    local source = readSource(path)

    local chunk, err = load(source, "@" .. path, "t", env)
    assert(chunk, "!")

    return chunk()
end

local function indexOf(list, value)
    for i, item in ipairs(list) do
        if item == value then return i end
    end
    return nil
end

local function countValues(list, value)
    local n = 0

    for _, item in ipairs(list) do
        if item == value then n = n + 1 end
    end

    return n
end

local runOK, runError = xpcall(function()

    local policyEnv = {
        type = type,
        error = error,
        pairs = pairs,
        ipairs = ipairs,
        tostring = tostring,
        math = math,
    }

    local factory = loadModule(
        "/boot/service_policy.lua",
        policyEnv
    )

    assert(type(factory) == "function",
        "!")

    local Policy = factory()

    assert(type(Policy.buildProviderMap) == "function")
    assert(type(Policy.buildDependencyGraph) == "function")
    assert(type(Policy.dependentOrder) == "function")

    check(86, true)

    local managerFactory = loadModule("/boot/manifest_manager.lua", {
        type = type, error = error, pairs = pairs, ipairs = ipairs, next = next,
        getmetatable = getmetatable, tostring = tostring, pcall = pcall,
        tonumber = tonumber, string = string, table = table, math = math,
    })
    local manifestManager = managerFactory()
    local manifestSource = readSource("/etc/modules.json")
    local manifest, manifestErr = manifestManager.parseJSON(manifestSource)
    assert(type(manifest) == "table", tostring(manifestErr))

    local serviceOrder = {}
    local services = {}

    for _, config in ipairs(manifest) do
        serviceOrder[#serviceOrder + 1] = config.name
        services[config.name] = config
    end

    local providers, providerErr =
        Policy.buildProviderMap(serviceOrder, services)

    assert(providers,
        "!")

    local graph, graphErr =
        Policy.buildDependencyGraph(
            serviceOrder,
            services,
            providers
        )

    assert(graph,
        "!")

    local valid, validationErr =
        Policy.validateDependencyGraph(serviceOrder, graph)

    check(123,
        valid, validationErr)

    check(126,
        providers.tty == "tty")

    local shellServices = {
        "shell-tty1",
        "shell-tty2",
        "shell-tty3",
        "shell-tty4",
    }

    local dependentCount =
        #Policy.dependentOrder("tty", graph)

    check(139,
        dependentCount == 4,
        dependentCount)

    local actualOrder =
        Policy.dependentOrder("tty", graph)

    local expectedOrder = {
        "shell-tty1",
        "shell-tty2",
        "shell-tty3",
        "shell-tty4",
    }

    local correctStartOrder = #actualOrder == 4

    for i, name in ipairs(expectedOrder) do
        if actualOrder[i] ~= name then
            correctStartOrder = false
        end
    end

    check(161,
        correctStartOrder,
        table.concat(actualOrder, ", "))

    local allDependOnTTY = true

    for _, name in ipairs(shellServices) do
        local config = services[name]

        if not config
            or type(config.depends) ~= "table"
            or config.depends[1] ~= "tty" then

            allDependOnTTY = false
        end
    end

    check(178,
        allDependOnTTY)

    local stopOrder = {}

    for i = #actualOrder, 1, -1 do
        stopOrder[#stopOrder + 1] = actualOrder[i]
    end

    local expectedStopOrder = {
        "shell-tty4",
        "shell-tty3",
        "shell-tty2",
        "shell-tty1",
    }

    local correctStopOrder = true

    for i, name in ipairs(expectedStopOrder) do
        if stopOrder[i] ~= name then
            correctStopOrder = false
        end
    end

    check(202,
        correctStopOrder,
        table.concat(stopOrder, ", "))

    check(206,
        #Policy.dependentOrder("hwmond", graph) == 0)

    local diamondOrder = {
        "core",
        "metrics",
        "auth",
        "api",
        "ui",
    }

    local diamondServices = {
        core = {
            provides = "core",
        },

        metrics = {
            provides = "metrics",
            depends = { "core" },
        },

        auth = {
            provides = "auth",
            depends = { "core" },
        },

        api = {
            provides = "api",
            depends = {
                "metrics",
                "auth",
                "metrics",
            },
        },

        ui = {
            provides = "ui",
            depends = { "api" },
        },
    }

    local diamondProviders =
        assert(Policy.buildProviderMap(
            diamondOrder,
            diamondServices
        ))

    local diamondGraph =
        assert(Policy.buildDependencyGraph(
            diamondOrder,
            diamondServices,
            diamondProviders
        ))

    local diamondResult =
        assert(Policy.dependentOrder("core", diamondGraph))

    local expectedDiamond = {
        "metrics",
        "auth",
        "api",
        "ui",
    }

    local diamondCorrect =
        #diamondResult == #expectedDiamond

    for i, name in ipairs(expectedDiamond) do
        if diamondResult[i] ~= name then
            diamondCorrect = false
        end
    end

    check(279,
        diamondCorrect,
        table.concat(diamondResult, ", "))

    check(283,
        countValues(diamondGraph.metrics, "api") == 1)

    local position = {
        core = 0,
    }

    for i, name in ipairs(diamondResult) do
        position[name] = i
    end

    local allEdgesValid = true

    for provider, children in pairs(diamondGraph) do
        for _, child in ipairs(children) do
            if position[provider] == nil
                or position[child] == nil
                or position[provider] >= position[child] then

                allEdgesValid = false
            end
        end
    end

    check(307,
        allEdgesValid)

    local reverseCorrect = true

    local stopPosition = {}
    for i = #diamondResult, 1, -1 do
        stopPosition[diamondResult[i]] =
            #diamondResult - i + 1
    end

    stopPosition.core = #diamondResult + 1

    for provider, children in pairs(diamondGraph) do
        for _, child in ipairs(children) do
            if stopPosition[child] >= stopPosition[provider] then
                reverseCorrect = false
            end
        end
    end

    check(328,
        reverseCorrect)

    local cycleOrder = { "alpha", "beta" }

    local cycleServices = {
        alpha = {
            depends = { "beta" },
        },

        beta = {
            depends = { "alpha" },
        },
    }

    local cycleProviders = assert(
        Policy.buildProviderMap(cycleOrder, cycleServices)
    )

    local cycleGraph = assert(
        Policy.buildDependencyGraph(
            cycleOrder,
            cycleServices,
            cycleProviders
        )
    )

    local cycleResult, cycleErr =
        Policy.dependentOrder("alpha", cycleGraph)

    check(358,
        cycleResult == nil
        and contains(cycleErr, "circular"),
        cycleErr)

    local cycleValid, validationErr =
        Policy.validateDependencyGraph(
            cycleOrder,
            cycleGraph
        )

    check(369,
        cycleValid == false
        and contains(validationErr, "circular"),
        validationErr)

    local duplicateOrder = {
        "provider-a",
        "provider-b",
    }

    local duplicateServices = {
        ["provider-a"] = {
            provides = "shared-device",
        },

        ["provider-b"] = {
            provides = "shared-device",
        },
    }

    local duplicateMap, duplicateErr =
        Policy.buildProviderMap(
            duplicateOrder,
            duplicateServices
        )

    check(395,
        duplicateMap == nil
        and contains(duplicateErr, "claimed by both"),
        duplicateErr)

    local sparseOrder = { "root", "consumer" }

    local sparseServices = {
        root = {},

        consumer = {
            depends = {
                [1] = "root",
                [3] = "missing",
            },
        },
    }

    local sparseProviders = assert(
        Policy.buildProviderMap(
            sparseOrder,
            sparseServices
        )
    )

    local sparseGraph, sparseErr =
        Policy.buildDependencyGraph(
            sparseOrder,
            sparseServices,
            sparseProviders
        )

    check(427,
        sparseGraph == nil
        and contains(sparseErr, "array holes"),
        sparseErr)

    local settings = assert(
        Policy.restartSettings({
            restart = "always",
        })
    )

    check(438,
        settings.initial == 0.5
        and settings.maximum == 8
        and settings.stableAfter == 30)

    local delays = {
        0.5, 1, 2, 4, 8, 8,
    }

    local delaysCorrect = true

    for attempt, expected in ipairs(delays) do
        local actual = Policy.restartDelay(attempt)

        if type(actual) ~= "number"
            or math.abs(actual - expected) > 0.0001 then

            delaysCorrect = false
            log("E:" .. attempt
                .. ": " .. tostring(actual))
        end
    end

    check(461,
        delaysCorrect)

    local invalidDelay = Policy.restartDelay(0)

    check(466,
        invalidDelay == nil)

    local invalidSettings, invalidErr =
        Policy.restartSettings({
            restart = "always",
            restart_backoff = {
                initial = 1,
                maximum = 0.5,
            },
        })

    check(478,
        invalidSettings == nil
        and contains(invalidErr, "maximum"))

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
