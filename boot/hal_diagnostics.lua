-- /boot/hal_diagnostics.lua | Read-only peripheral probe policy v0.5.0
-- Keeps active diagnostic probes inside the HAL boundary. Only explicitly
-- whitelisted, side-effect-free methods are called; arbitrary methods are
-- never invoked by the diagnostics subsystem.

return function(dependencies)
    if type(dependencies) ~= "table" then
        error("HAL diagnostics dependencies must be a table", 2)
    end
    for _, name in ipairs({ "getDevice", "getOwner", "isPresent", "call", "uptime" }) do
        if type(dependencies[name]) ~= "function" then
            error("HAL diagnostics dependency '" .. name .. "' must be a function", 2)
        end
    end

    local function finiteNumber(value)
        return type(value) == "number" and value == value
            and value ~= math.huge and value ~= -math.huge
    end

    local function boundedError(value)
        local ok, text = pcall(tostring, value)
        if not ok or type(text) ~= "string" then return "Peripheral probe failed" end
        return text:gsub("[%c]", " "):sub(1, 160)
    end

    local function hasType(device, wanted)
        if device.type == wanted then return true end
        for _, value in ipairs(device.types or {}) do
            if value == wanted then return true end
        end
        return false
    end

    local function timestamp()
        local ok, value = pcall(dependencies.uptime)
        if ok and finiteNumber(value) and value >= 0 then return value end
        return 0
    end

    local function result(device, status, extra)
        local out = {
            name = device and device.name or nil,
            type = device and device.type or nil,
            category = device and device.category or nil,
            status = status,
            checkedAt = timestamp(),
        }
        if type(extra) == "table" then
            for key, value in pairs(extra) do
                if type(value) == "string" or type(value) == "number" or type(value) == "boolean" then
                    out[key] = value
                end
            end
        end
        return out
    end

    local function chooseProbe(device)
        -- CC:Tweaked's standard peripheral types. These methods are read-only:
        -- drive.isDiskPresent, modem.isWireless, and monitor.getSize.
        if hasType(device, "drive") or device.category == "storage" then
            return "isDiskPresent", "drive"
        elseif hasType(device, "modem") then
            return "isWireless", "modem"
        elseif hasType(device, "monitor") or device.category == "display" then
            return "getSize", "monitor"
        end
        return nil, nil
    end

    local function hasMethod(device, wanted)
        for _, method in ipairs(device.methods or {}) do
            if method == wanted then return true end
        end
        return false
    end

    local API = {}

    function API.diagnose(name, callerPid)
        if type(name) ~= "string" or name == "" or #name > 64 or name:find("[%c]") then
            return nil, "Invalid peripheral name"
        end

        local device = dependencies.getDevice(name)
        if type(device) ~= "table" then
            return result({ name = name }, "detached")
        end

        local presentOk, present = pcall(dependencies.isPresent, name)
        if not presentOk then
            return result(device, "degraded", {
                probe = "isPresent",
                error = boundedError(present),
            })
        end
        if present ~= true then
            return result(device, "detached")
        end

        local owner = dependencies.getOwner(name)
        if owner ~= nil and owner ~= callerPid then
            return result(device, "claimed", { owner = owner })
        end

        local method, kind = chooseProbe(device)
        if not method then
            return result(device, "unprobed", {
                reason = "No safe read-only probe is defined for this peripheral type",
            })
        end
        if not hasMethod(device, method) then
            return result(device, "unsupported", {
                probe = method,
                reason = "Peripheral does not advertise the expected read-only method",
            })
        end

        local callOk, first, second = pcall(dependencies.call, name, method)
        if not callOk then
            return result(device, "degraded", {
                probe = method,
                error = boundedError(first),
            })
        end

        if kind == "drive" then
            if type(first) ~= "boolean" then
                return result(device, "degraded", {
                    probe = method,
                    error = "Invalid response: expected boolean",
                })
            end
            return result(device, "healthy", {
                probe = method,
                mediaPresent = first,
            })
        elseif kind == "modem" then
            if type(first) ~= "boolean" then
                return result(device, "degraded", {
                    probe = method,
                    error = "Invalid response: expected boolean",
                })
            end
            return result(device, "healthy", {
                probe = method,
                wireless = first,
            })
        elseif kind == "monitor" then
            if not finiteNumber(first) or not finiteNumber(second)
                or first < 1 or second < 1 or first > 512 or second > 512 then
                return result(device, "degraded", {
                    probe = method,
                    error = "Invalid response: expected bounded positive dimensions",
                })
            end
            return result(device, "healthy", {
                probe = method,
                width = math.floor(first),
                height = math.floor(second),
            })
        end

        return result(device, "unprobed", {
            reason = "No safe read-only probe is defined for this peripheral type",
        })
    end

    return API
end
