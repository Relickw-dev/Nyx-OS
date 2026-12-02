-- Per-process hardware abstraction and HTTP syscall API.
-- NYXOS-FILE id=syscall_hal kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing syscall component dependency: " .. name, 2)
        end
        return value
    end

    local HAL = dependency("HAL")
    local HALDiagnostics = dependency("HALDiagnostics")
    local buildReadonlyTurtle = dependency("buildReadonlyTurtle")
    local buildDisplayFacade = dependency("buildDisplayFacade")
    local buildRedstoneFacade = dependency("buildRedstoneFacade")
    local claimHostEvent = dependency("claimHostEvent")
    local host = dependency("host")
    local ipcPublish = dependency("ipcPublish")
    local klog = dependency("klog")
    local releaseHostEvent = dependency("releaseHostEvent")
    local readonlyView = dependency("readonlyView")
    local shallowCopy = dependency("shallowCopy")
    return function(proc, hasCap, requireCap)
        if type(proc) ~= "table" then
            error("Syscall component requires a process record", 2)
        end
        local function hasHalCapForDevice(devName)
            if hasCap("hw") then return true end
            local dev = HAL.devices[devName]
            if dev then
                if dev.category == "display" and hasCap("display") then return true end
                if (dev.category == "modem_wireless" or dev.category == "modem_wired") and hasCap("net") then return true end
            end
            return false
        end

        return {
            profile = function()
                requireCap("monitor_read")
                return shallowCopy(HAL.profile)
            end,
            list = function()
                requireCap("monitor_read")
                local out = {}
                for name, dev in pairs(HAL.devices) do
                    out[#out + 1] = {
                        name = name, type = dev.type, category = dev.category,
                        methods = shallowCopy(dev.methods),
                        owner = HAL.claims[name],
                    }
                end
                table.sort(out, function(a, b) return a.name < b.name end)
                return out
            end,
            inspect = function(name)
                requireCap("monitor_read")
                local dev = HAL.devices[name]
                if not dev then return nil end
                return {
                    name = dev.name, type = dev.type, types = shallowCopy(dev.types),
                    category = dev.category, methods = shallowCopy(dev.methods),
                    owner = HAL.claims[name],
                }
            end,
            claim = function(devName)
                if not HAL.devices[devName] then return false, "Device not found: " .. tostring(devName) end
                if not hasHalCapForDevice(devName) then
                    return false, "Permission denied: missing capability for device '" .. tostring(devName) .. "'"
                end
                if HAL.claims[devName] and HAL.claims[devName] ~= proc.pid then
                    return false, "Device already claimed by PID " .. HAL.claims[devName]
                end
                if HAL.claims[devName] ~= proc.pid then
                    HAL.claims[devName] = proc.pid
                    klog("INFO", "HAL", string.format("PID %d claimed %s", proc.pid, devName))
                    ipcPublish(0, "hal.claimed", { name = devName, owner = proc.pid })
                end
                return true
            end,
            release = function(devName)
                local previousOwner = HAL.claims[devName]
                if previousOwner == proc.pid or hasCap("root") then
                    if previousOwner ~= nil then
                        HAL.claims[devName] = nil
                        klog("INFO", "HAL", string.format("PID %d released %s", proc.pid, devName))
                        ipcPublish(0, "hal.released", { name = devName, owner = previousOwner, reason = "release" })
                    end
                    return true
                end
                return false, "Not owner of " .. tostring(devName)
            end,
            owner = function(devName)
                requireCap("monitor_read")
                return HAL.claims[devName]
            end,
            diagnose = function(devName)
                requireCap("hw_diag")
                return HALDiagnostics.diagnose(devName, proc.pid)
            end,
            call = function(name, method, ...)
                if not host.peripheral or not host.peripheral.isPresent(name) then
                    return false, "Device not present: " .. tostring(name)
                end
                if not hasHalCapForDevice(name) then
                    return false, "Permission denied: missing capability for device '" .. tostring(name) .. "'"
                end
                local owner = HAL.claims[name]
                if owner and owner ~= proc.pid and not hasCap("root") then
                    return false, "Device '" .. name .. "' is claimed by PID " .. owner
                end
                return pcall(host.peripheral.call, name, method, ...)
            end,
            term = function()
                requireCap("display")
                return buildDisplayFacade()
            end,
            turtle = function()
                requireCap("hw")
                return buildReadonlyTurtle(proc)
            end,
            redstone = function()
                requireCap("hw")
                return buildRedstoneFacade()
            end,
            http = function()
                requireCap("net")
                if not host.http then return nil end

                local function invokeOwned(family, url, label, fn, ...)
                    if type(url) ~= "string" or #url == 0 then
                        return false, "Expected non-empty URL"
                    end
                    local owner, ownerErr = claimHostEvent(proc, family, url, label)
                    if not owner then return false, ownerErr end
                    local called, accepted, detail = pcall(fn, ...)
                    if not called or accepted ~= true then
                        releaseHostEvent(owner, "host operation rejected")
                        if not called then return false, tostring(accepted) end
                        return false, tostring(detail or "Host rejected operation")
                    end
                    return true
                end

                local function checkURLAsync(url)
                    if type(host.http.checkURLAsync) ~= "function" then
                        return false, "checkURLAsync not supported"
                    end
                    return invokeOwned("http_check", url, "http-check:" .. tostring(url),
                        host.http.checkURLAsync, url)
                end

                local function requestAsync(urlOrOptions, body, headers, binary)
                    if type(host.http.request) ~= "function" then
                        return false, "HTTP requests not supported"
                    end
                    local url = type(urlOrOptions) == "table" and urlOrOptions.url or urlOrOptions
                    if type(url) ~= "string" then return false, "Expected string URL" end
                    return invokeOwned("http_request", url, "http-request:" .. url,
                        host.http.request, urlOrOptions, body, headers, binary)
                end

                local function websocketAsync(urlOrOptions, headers)
                    if type(host.http.websocketAsync) ~= "function" then
                        return false, "Websockets not supported"
                    end
                    local url = type(urlOrOptions) == "table" and urlOrOptions.url or urlOrOptions
                    if type(url) ~= "string" then return false, "Expected string URL" end
                    return invokeOwned("websocket", url, "websocket:" .. url,
                        host.http.websocketAsync, urlOrOptions, headers)
                end

                local function checkURLSync(url)
                    if type(url) ~= "string" then
                        return false, "Expected string URL"
                    end
                    local accepted, requestErr = checkURLAsync(url)
                    if not accepted then return false, requestErr end
                    while true do
                        local ev, checkUrl, checkOk, checkErr = coroutine.yield("http_check")
                        if ev == "http_check" and checkUrl == url then
                            return checkOk, checkErr
                        end
                    end
                end

                local function doHttpSync(isPost, urlOrOpts, bodyOrHeaders, headers, binary)
                    local reqUrl, reqArg
                    if type(urlOrOpts) == "table" then
                        reqUrl = urlOrOpts.url
                        reqArg = shallowCopy(urlOrOpts)
                        if isPost then
                            reqArg.method = reqArg.method or "POST"
                            if reqArg.body == nil then reqArg.body = "" end
                        end
                    else
                        reqUrl = urlOrOpts
                    end
                    if type(reqUrl) ~= "string" then
                        return nil, "Expected string URL"
                    end
                    if host.http.checkURLAsync then
                        local allowed, checkErr = checkURLSync(reqUrl)
                        if not allowed then return nil, checkErr end
                    end

                    local accepted, requestErr
                    if reqArg then
                        accepted, requestErr = requestAsync(reqArg)
                    elseif isPost then
                        accepted, requestErr = requestAsync(reqUrl, bodyOrHeaders or "", headers, binary)
                    else
                        accepted, requestErr = requestAsync(reqUrl, nil, bodyOrHeaders, headers)
                    end
                    if not accepted then return nil, requestErr or "HTTP request rejected" end

                    while true do
                        local ev, p1, p2, p3 = coroutine.yield({ http_success = true, http_failure = true })
                        if p1 == reqUrl then
                            if ev == "http_success" then
                                return p2
                            elseif ev == "http_failure" then
                                return nil, p2, p3
                            end
                        end
                    end
                end

                local function websocketSync(urlOrOptions, headers)
                    local reqUrl = type(urlOrOptions) == "table" and urlOrOptions.url or urlOrOptions
                    if type(reqUrl) ~= "string" then return false, "Expected string URL" end
                    local accepted, requestErr = websocketAsync(urlOrOptions, headers)
                    if not accepted then return false, requestErr end
                    while true do
                        local ev, p1, p2 = coroutine.yield({
                            websocket_success = true,
                            websocket_failure = true,
                        })
                        if p1 == reqUrl then
                            if ev == "websocket_success" then return p2 end
                            if ev == "websocket_failure" then return false, p2 end
                        end
                    end
                end

                return readonlyView({
                    request = requestAsync,
                    checkURL = checkURLSync,
                    checkURLAsync = checkURLAsync,
                    websocketAsync = websocketAsync,
                    get = function(url, headers, binary)
                        return doHttpSync(false, url, headers, binary)
                    end,
                    post = function(url, body, headers, binary)
                        return doHttpSync(true, url, body, headers, binary)
                    end,
                    websocket = websocketSync,
                })
            end,
        }

    end
end
