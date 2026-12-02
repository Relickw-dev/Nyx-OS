-- Kernel peripheral attach/detach event transitions.
-- NYXOS-FILE id=peripheral_event_handler kind=factory abi=2 build=nyxos-0.5.23

return function(ctx)
    if type(ctx) ~= "table" then
        error("PeripheralEventHandler dependencies must be a table", 2)
    end

    local HAL = ctx.HAL
    local peripheral = ctx.peripheral
    local classifyPeripheral = ctx.classifyPeripheral
    local StorageMounts = ctx.StorageMounts
    local ipcPublish = ctx.ipcPublish
    local klog = ctx.klog

    if type(HAL) ~= "table" or type(HAL.devices) ~= "table" or type(HAL.claims) ~= "table" then
        error("PeripheralEventHandler requires kernel-owned HAL device and claim tables", 2)
    end
    if peripheral ~= nil and type(peripheral) ~= "table" then
        error("PeripheralEventHandler peripheral API must be a table or nil", 2)
    end
    if type(classifyPeripheral) ~= "function" then
        error("PeripheralEventHandler requires HalRuntime.classifyPeripheral", 2)
    end
    if type(StorageMounts) ~= "table"
        or type(StorageMounts.mount) ~= "function"
        or type(StorageMounts.unmount) ~= "function"
        or type(StorageMounts.isManaged) ~= "function" then
        error("PeripheralEventHandler requires StorageMountManager lifecycle methods", 2)
    end
    if type(ipcPublish) ~= "function" then
        error("PeripheralEventHandler requires IPC publish", 2)
    end
    if type(klog) ~= "function" then
        error("PeripheralEventHandler requires kernel logging", 2)
    end

    local function validName(name)
        return type(name) == "string" and #name > 0 and #name <= 128
            and name ~= "." and name ~= ".."
            and not name:find("/", 1, true)
            and not name:find("\\", 1, true)
            and not name:find("%c")
    end

    local function log(level, message)
        pcall(klog, level, "HAL", tostring(message))
    end

    local function publish(topic, payload)
        local ok, delivered, dropped = pcall(ipcPublish, 0, topic, payload)
        if not ok then
            log("WARN", "Could not publish " .. topic .. ": " .. tostring(delivered))
            return false, tostring(delivered)
        end
        if type(dropped) == "number" and dropped > 0 then
            log("WARN", string.format(
                "Dropped %d subscriber delivery(s) for %s", dropped, topic))
        end
        return true, delivered, dropped
    end

    local Handler = {}

    function Handler.attach(name)
        if not validName(name) then return false, "invalid-peripheral-name" end
        if not peripheral or type(peripheral.isPresent) ~= "function" then
            return false, "peripheral-api-unavailable"
        end

        local presentOK, present = pcall(peripheral.isPresent, name)
        if not presentOK then
            log("WARN", "Presence check failed for " .. name .. ": " .. tostring(present))
            return false, "presence-check-failed", tostring(present)
        end
        if present ~= true then return false, "peripheral-not-present" end

        local classifyOK, device = pcall(classifyPeripheral, name)
        if not classifyOK then
            log("WARN", "Classification failed for " .. name .. ": " .. tostring(device))
            return false, "classification-failed", tostring(device)
        end
        if type(device) ~= "table" or device.name ~= name
            or type(device.type) ~= "string" or type(device.category) ~= "string"
            or type(device.types) ~= "table" or type(device.methods) ~= "table" then
            log("WARN", "Classifier returned an invalid device record for " .. name)
            return false, "invalid-classification"
        end

        HAL.devices[name] = device
        log("INFO", "Attached: " .. name .. " (" .. device.type .. ")")

        if device.category == "storage" then
            local mountCallOK, mounted, status, detail = pcall(
                StorageMounts.mount, name, { reason = "peripheral attach", recover = true })
            if not mountCallOK then
                log("WARN", "Storage mount handler failed for " .. name .. ": " .. tostring(mounted))
            elseif mounted ~= true and status ~= "no-media" and status ~= "peripheral-not-present" then
                log("WARN", "Storage mount failed for " .. name .. ": "
                    .. tostring(status) .. (detail and (" (" .. tostring(detail) .. ")") or ""))
            end
        end

        publish("hal.attached", device)
        return true, "attached", device
    end

    function Handler.detach(name)
        if not validName(name) then return false, "invalid-peripheral-name" end

        local old = HAL.devices[name]
        local detachedOwner = HAL.claims[name]

        HAL.devices[name] = nil
        HAL.claims[name] = nil

        if detachedOwner ~= nil then
            publish("hal.released", {
                name = name,
                owner = detachedOwner,
                reason = "detached",
            })
        end

        local shouldUnmount = type(old) == "table" and old.category == "storage"
        if not shouldUnmount then
            local managedOK, managed = pcall(StorageMounts.isManaged, name)
            if managedOK then
                shouldUnmount = managed == true
            else
                log("WARN", "Could not inspect storage mount ownership for "
                    .. name .. ": " .. tostring(managed))
            end
        end

        if shouldUnmount then
            local unmountCallOK, unmounted, status, detail = pcall(
                StorageMounts.unmount, name, "peripheral detach")
            if not unmountCallOK then
                log("WARN", "Storage unmount handler failed for " .. name .. ": " .. tostring(unmounted))
            elseif unmounted ~= true and status ~= "not-managed" then
                log("WARN", "Storage unmount failed for " .. name .. ": "
                    .. tostring(status) .. (detail and (" (" .. tostring(detail) .. ")") or ""))
            end
        end

        log("INFO", "Detached: " .. name)
        publish("hal.detached", old or { name = name })
        return true, "detached", old
    end

    return Handler
end
