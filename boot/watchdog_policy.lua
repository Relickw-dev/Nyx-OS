-- /boot/watchdog_policy.lua | NyxOS Watchdog Policy v0.1.0
-- NYXOS-FILE id=watchdog_policy kind=factory abi=2 build=nyxos-0.5.23

return function(options)
    if options ~= nil and type(options) ~= "table" then
        error("watchdog policy options must be a table", 2)
    end
    options = options or {}

    local function finite(value)
        return type(value) == "number" and value == value
            and value ~= math.huge and value ~= -math.huge
    end

    local function positiveInteger(name, value, default)
        if value == nil then value = default end
        if not finite(value) or value < 1 or value % 1 ~= 0 then
            error(name .. " must be a finite positive integer", 3)
        end
        return value
    end

    local function positiveNumber(name, value, default)
        if value == nil then value = default end
        if not finite(value) or value <= 0 then
            error(name .. " must be a finite positive number", 3)
        end
        return value
    end

    local maxDeferredHooks = positiveInteger(
        "maxDeferredHooks", options.maxDeferredHooks, 8)
    local fallbackMinElapsedMs = positiveNumber(
        "fallbackMinElapsedMs", options.fallbackMinElapsedMs, 150)
    local warningWindowSeconds = positiveNumber(
        "warningWindowSeconds", options.warningWindowSeconds, 30)
    local warningsBeforeDemotion = positiveInteger(
        "warningsBeforeDemotion", options.warningsBeforeDemotion, 3)
    local priorityNormal = options.priorityNormal == nil and 2 or options.priorityNormal
    local priorityIdle = options.priorityIdle == nil and 3 or options.priorityIdle
    if not finite(priorityNormal) or priorityNormal % 1 ~= 0
        or not finite(priorityIdle) or priorityIdle % 1 ~= 0
        or priorityNormal == priorityIdle then
        error("watchdog priorities must be distinct finite integers", 2)
    end

    local Policy = {}

    function Policy.beginSlice(process)
        if type(process) ~= "table" then
            error("watchdog process record is required", 2)
        end
        process.watchdogDeferredHooks = 0
        process.watchdogSliceDeferredReason = nil
    end

    function Policy.deferHook(process, reason)
        if type(process) ~= "table" then return 0 end
        local count = (process.watchdogDeferredHooks or 0) + 1
        process.watchdogDeferredHooks = count
        process.watchdogSliceDeferredReason = reason or "kernel-critical-frame"
        return count
    end

    function Policy.recordPreemption(process)
        if type(process) ~= "table" then return 0 end
        local count = (process.watchdogPreemptions or 0) + 1
        process.watchdogPreemptions = count
        return count
    end

    function Policy.beginExternalCallback(process, fn, source)
        if type(process) ~= "table" or type(fn) ~= "function"
            or (source ~= nil and (type(source) ~= "string" or source == "")) then
            return false
        end

        local functions = process.watchdogExternalCallbackFunctions
        if type(functions) ~= "table" then
            functions = {}
            process.watchdogExternalCallbackFunctions = functions
        end
        functions[fn] = (functions[fn] or 0) + 1

        if source ~= nil then
            local sources = process.watchdogExternalCallbackSources
            if type(sources) ~= "table" then
                sources = {}
                process.watchdogExternalCallbackSources = sources
            end
            sources[source] = (sources[source] or 0) + 1
        end
        return true
    end

    function Policy.endExternalCallback(process, fn, source)
        if type(process) ~= "table" then return false end
        local functions = process.watchdogExternalCallbackFunctions
        if type(functions) ~= "table" then return false end

        local functionCount = functions[fn]
        if type(functionCount) == "number" and functionCount > 1 then
            functions[fn] = functionCount - 1
        else
            functions[fn] = nil
        end

        if source ~= nil then
            local sources = process.watchdogExternalCallbackSources
            if type(sources) == "table" then
                local sourceCount = sources[source]
                if type(sourceCount) == "number" and sourceCount > 1 then
                    sources[source] = sourceCount - 1
                else
                    sources[source] = nil
                end
            end
        end
        return true
    end

    function Policy.isExternalCallbackFrame(process, fn, source)
        if type(process) ~= "table" then return false end
        local functions = process.watchdogExternalCallbackFunctions
        if type(functions) == "table" and functions[fn] ~= nil then
            return true
        end
        local sources = process.watchdogExternalCallbackSources
        return type(sources) == "table" and type(source) == "string"
            and sources[source] ~= nil
    end

    function Policy.finishSlice(process, context)
        if type(process) ~= "table" then
            error("watchdog process record is required", 2)
        end
        if type(context) ~= "table" then
            error("watchdog slice context is required", 2)
        end

        local deferred = process.watchdogDeferredHooks or 0
        if not finite(deferred) or deferred < 0 then deferred = 0 end
        deferred = math.floor(deferred)
        process.watchdogDeferredHooks = 0
        process.watchdogLastDeferredHooks = deferred
        if deferred > (process.watchdogMaxDeferredHooks or 0) then
            process.watchdogMaxDeferredHooks = deferred
        end

        local reason
        local wasInstructionPreempted = context.result == context.timeSliceToken
        if process.watchdogHooked == true or wasInstructionPreempted then
            if deferred >= maxDeferredHooks then
                reason = process.watchdogSliceDeferredReason or "kernel-critical-frame"
                reason = "unpreemptible-instruction-budget:" .. tostring(reason)
            end
        else
            local elapsedMs = context.elapsedMs
            if finite(elapsedMs) and elapsedMs >= fallbackMinElapsedMs then
                reason = "cooperative-time-overrun"
            end
        end

        process.watchdogSliceDeferredReason = nil
        if not reason then
            return {
                warned = false,
                demoted = false,
                deferredHooks = deferred,
            }
        end

        local now = context.nowSeconds
        if not finite(now) or now < 0 then now = process.lastHogTime or 0 end
        local last = process.lastHogTime or 0
        if now < last then now = last end
        local warnings
        if (now - last) > warningWindowSeconds then
            warnings = 1
        else
            warnings = (process.hogWarnings or 0) + 1
        end

        process.hogWarnings = warnings
        process.lastHogTime = now
        process.watchdogOverruns = (process.watchdogOverruns or 0) + 1
        process.watchdogLastOverrunReason = reason

        local demoted = false
        if process.priority == priorityNormal and warnings >= warningsBeforeDemotion then
            process.priority = priorityIdle
            demoted = true
        end

        return {
            warned = true,
            demoted = demoted,
            reason = reason,
            warnings = warnings,
            deferredHooks = deferred,
        }
    end

    function Policy.config()
        return {
            maxDeferredHooks = maxDeferredHooks,
            fallbackMinElapsedMs = fallbackMinElapsedMs,
            warningWindowSeconds = warningWindowSeconds,
            warningsBeforeDemotion = warningsBeforeDemotion,
            priorityNormal = priorityNormal,
            priorityIdle = priorityIdle,
        }
    end

    return Policy
end
