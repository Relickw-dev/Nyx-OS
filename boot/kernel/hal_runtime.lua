-- Kernel HAL runtime helpers. Mutable HAL state remains kernel-owned.
-- NYXOS-FILE id=hal_runtime kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local host = ctx.host
    local ASYNC_TURTLE_METHODS = ctx.ASYNC_TURTLE_METHODS
    local readonlyView = ctx.readonlyView
    local reserveHostEvent = ctx.reserveHostEvent
    local bindHostEvent = ctx.bindHostEvent
    local releaseHostEvent = ctx.releaseHostEvent


    local DISPLAY_METHODS = {
        "write", "blit", "clear", "clearLine", "scroll",
        "getCursorPos", "setCursorPos", "getCursorBlink", "setCursorBlink",
        "getSize", "isColor", "isColour",
        "getTextColor", "getTextColour", "setTextColor", "setTextColour",
        "getBackgroundColor", "getBackgroundColour",
        "setBackgroundColor", "setBackgroundColour",
        "getPaletteColor", "getPaletteColour",
        "setPaletteColor", "setPaletteColour",
    }

    local REDSTONE_METHODS = {
        "getSides", "getInput", "setOutput", "getOutput",
        "getAnalogInput", "setAnalogOutput", "getAnalogOutput",
        "getBundledInput", "getBundledOutput", "setBundledOutput",
        "testBundledInput", "pulse",
    }

    local function buildFacade(source, methods)
        if type(source) ~= "table" then return nil end
        local exposed = {}
        for i = 1, #methods do
            local name = methods[i]
            local fn = source[name]
            if type(fn) == "function" then exposed[name] = fn end
        end
        return readonlyView(exposed)
    end

    local function buildDisplayFacade(source)
        return buildFacade(source or host.term, DISPLAY_METHODS)
    end

    local function buildRedstoneFacade(source)
        return buildFacade(source or host.redstone, REDSTONE_METHODS)
    end

    local function buildReadonlyTurtle(proc)
        if type(host.turtle) ~= "table" then return nil end

        local wrapped = {}
        for k, v in pairs(host.turtle) do
            if type(v) == "function" then
                if ASYNC_TURTLE_METHODS[k] then
                    wrapped[k] = function(...)
                        local pending, reserveErr = reserveHostEvent(
                            proc, "turtle_response", "turtle:" .. tostring(k))
                        if not pending then return false, reserveErr end

                        local callResults = table.pack(pcall(v, ...))
                        if not callResults[1] then
                            releaseHostEvent(pending, "turtle command call failed")
                            error(callResults[2], 2)
                        end
                        local commandResult = callResults[2]
                        if type(commandResult) ~= "number" then
                            releaseHostEvent(pending, "turtle command completed synchronously")
                            return table.unpack(callResults, 2, callResults.n)
                        end
                        if commandResult == -1 then
                            releaseHostEvent(pending, "turtle command rejected")
                            return false, "Too many commands"
                        end

                        local bound, bindErr = bindHostEvent(pending, commandResult)
                        if not bound then
                            releaseHostEvent(pending, "turtle command ownership failed")
                            return false, bindErr
                        end
                        while true do
                            local ev = table.pack(coroutine.yield("turtle_response"))
                            if ev[1] == "turtle_response" and ev[2] == commandResult then
                                return table.unpack(ev, 3, ev.n)
                            end
                        end
                    end
                else
                    wrapped[k] = v
                end
            end
        end
        return readonlyView(wrapped)
    end


    local function classifyPeripheral(name)
        local pTypes = { host.peripheral.getType(name) }
        local primary = pTypes[1] or "unknown"
        local methods = host.peripheral.getMethods(name) or {}

        local category = "peripheral"
        if primary == "monitor" then
            category = "display"
        elseif primary == "modem" then
            local isWireless = false
            pcall(function() isWireless = host.peripheral.call(name, "isWireless") end)
            category = isWireless and "modem_wireless" or "modem_wired"
        elseif primary == "drive" then
            category = "storage"
        elseif primary:lower():find("bridge") or primary:lower():find("chat") or primary:lower():find("detector") then
            category = "sb4_peripheral"
        end

        return {
            name = name,
            type = primary,
            types = pTypes,
            category = category,
            methods = methods,
        }
end


    local function scanAll(HAL)
        HAL.devices = {}
        if not host.peripheral then return end
        for _, name in ipairs(host.peripheral.getNames()) do
            local ok, dev = pcall(classifyPeripheral, name)
            if ok and dev then
                HAL.devices[name] = dev
            end
        end
    end

    return {
        buildReadonlyTurtle = buildReadonlyTurtle,
        buildDisplayFacade = buildDisplayFacade,
        buildRedstoneFacade = buildRedstoneFacade,
        classifyPeripheral = classifyPeripheral,
        scanAll = scanAll,
    }
end
