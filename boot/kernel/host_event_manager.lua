-- Host event ownership and handle lifecycle. All mutable ownership tables and
-- NYXOS-FILE id=host_event_manager kind=factory abi=2 build=nyxos-0.5.23

return function(ctx)
    local HOST_EVENT_OWNERS = ctx.HOST_EVENT_OWNERS
    local QuotaManager = ctx.QuotaManager
    local ResourceManager = ctx.ResourceManager
    local klog = ctx.klog
    local ProcessCatalog = assert(ctx.ProcessCatalog, "Host event manager requires ProcessCatalog")
    local processMatchesExternalFilter = ctx.processMatchesExternalFilter
    local queueWakeup = ctx.queueWakeup

    local function trackVfsHandle(proc, rawHandle, path)
        if type(rawHandle) ~= "table" then
            return nil, "Host filesystem returned an invalid file handle"
        end
        local closeLookupOk, rawClose = pcall(function() return rawHandle.close end)
        if not closeLookupOk or type(rawClose) ~= "function" then
            return nil, "Host filesystem handle is missing close()"
        end

        local quotaLease, quotaErr = QuotaManager.acquire(proc.quotaState, "file_handles", 1)
        if not quotaLease then
            local function retryUnaccountedClose()
                local closeOk, closeResult, closeDetail = pcall(rawClose)
                if not closeOk then return false, tostring(closeResult) end
                if closeResult == false then
                    return false, tostring(closeDetail or "Host refused to close file handle")
                end
                return true
            end
            local closeOk, closeResult, closeDetail = pcall(rawClose)
            if not closeOk or closeResult == false then
                local closeErr = tostring(closeOk and (closeDetail or "Host refused to close file handle") or closeResult)
                local orphanId, orphanErr = ResourceManager.registerOrphan(
                    "file_handle", retryUnaccountedClose, path,
                    { pid = proc.pid, name = proc.name })
                klog("ERROR", "RESOURCE", "Unaccounted file handle cleanup failed for PID "
                    .. tostring(proc.pid) .. " (" .. tostring(path) .. "): " .. closeErr
                    .. (orphanId and ("; orphan=" .. tostring(orphanId)) or "")
                    .. (orphanErr and ("; orphan registration failed: " .. tostring(orphanErr)) or ""))
                return nil, "Resource quota exceeded: " .. tostring(quotaErr)
                    .. "; handle close failed: " .. closeErr
            end
            return nil, "Resource quota exceeded: " .. tostring(quotaErr)
        end

        local tracked, trackErr = ResourceManager.trackHandle(
            proc.resources, rawHandle, path, function()
                return QuotaManager.release(quotaLease)
            end)
        if not tracked then
            return nil, trackErr
        end
        return tracked
    end

    local function reserveHostEvent(proc, family, label)
        if type(proc) ~= "table" or proc.state == "dead" then
            return nil, "Invalid event owner"
        end
        local familyOwners = HOST_EVENT_OWNERS[family]
        if type(familyOwners) ~= "table" then
            return nil, "Unsupported host event ownership family"
        end
        local quotaLease, quotaErr = QuotaManager.acquire(
            proc.quotaState, "pending_host_events", 1)
        if not quotaLease then
            return nil, "Resource quota exceeded: " .. tostring(quotaErr)
        end

        local record = {
            proc = proc,
            family = family,
            key = nil,
            label = tostring(label or family),
            active = true,
            resourceId = nil,
            handle = nil,
            handleClosed = false,
        }
        local resourceId, registerErr = ResourceManager.register(
            proc.resources, "host_event", function()
                if record.key ~= nil and familyOwners[record.key] == record then
                    familyOwners[record.key] = nil
                end
                record.active = false
                if record.handle and not record.handleClosed then
                    local closeOk, closeResult, closeDetail = pcall(function()
                        return record.handle.close()
                    end)
                    if not closeOk or closeResult == false then
                        if record.proc and record.proc.state == "dead" then record.proc = nil end
                        return false, "Owned host handle close failed: "
                            .. tostring(closeOk and closeDetail or closeResult)
                    end
                    record.handleClosed = true
                    record.handle = nil
                end
                record.proc = nil
                local released, releaseErr = QuotaManager.release(quotaLease)
                if not released then return false, tostring(releaseErr) end
                return true
            end, record.label)
        if not resourceId then
            QuotaManager.release(quotaLease)
            return nil, registerErr
        end
        record.resourceId = resourceId
        return record
    end

    local function bindHostEvent(record, key)
        if type(record) ~= "table" or not record.active then
            return false, "Invalid pending host event reservation"
        end
        if type(key) ~= "string" and type(key) ~= "number" then
            return false, "Invalid host event ownership key"
        end
        local familyOwners = HOST_EVENT_OWNERS[record.family]
        if not familyOwners then return false, "Unsupported host event ownership family" end
        local existing = familyOwners[key]
        if existing and existing.active then
            return false, "An operation for this host event key is already active"
        end
        record.key = key
        familyOwners[key] = record
        return true
    end

    local function claimHostEvent(proc, family, key, label)
        local record, reserveErr = reserveHostEvent(proc, family, label)
        if not record then return nil, reserveErr end
        local bound, bindErr = bindHostEvent(record, key)
        if not bound then
            releaseHostEvent(record, "host event ownership key rejected")
            return nil, bindErr
        end
        return record
    end

    local function releaseHostEvent(record, reason)
        if type(record) ~= "table" or not record.resourceId then return false end
        return ResourceManager.release(record.proc.resources, record.resourceId,
            reason or "host event completed")
    end

    local function wrapOwnedWebsocket(record, rawHandle)
        if type(rawHandle) ~= "table" then
            return nil, "Invalid websocket response handle"
        end
        local closeOk, rawClose = pcall(function() return rawHandle.close end)
        if not closeOk or type(rawClose) ~= "function" then
            return nil, "Websocket handle is missing close()"
        end

        record.handle = rawHandle
        record.handleClosed = false
        local proxy = {}
        local methods = {}
        local function close()
            if record.handleClosed then return true end
            local ok, result, detail = pcall(rawClose)
            if not ok or result == false then
                return false, tostring(ok and detail or result)
            end
            record.handleClosed = true
            record.handle = nil
            local released, releaseErr = releaseHostEvent(record, "websocket closed by owner")
            if not released then return false, tostring(releaseErr) end
            return true
        end

        setmetatable(proxy, {
            __index = function(_, key)
                if key == "close" then return close end
                if methods[key] then return methods[key] end
                local ok, member = pcall(function() return rawHandle[key] end)
                if not ok then error(member, 2) end
                if type(member) ~= "function" then return member end
                local wrapped = function(...)
                    if record.handleClosed then error("Attempt to use a closed websocket", 2) end
                    local args = table.pack(...)
                    if args.n > 0 and args[1] == proxy then
                        for i = 1, args.n - 1 do args[i] = args[i + 1] end
                        args[args.n] = nil
                        args.n = args.n - 1
                    end
                    return member(table.unpack(args, 1, args.n))
                end
                methods[key] = wrapped
                return wrapped
            end,
            __newindex = function() error("Websocket handles are not assignable", 2) end,
            __metatable = false,
        })
        return proxy
    end

    local function closeUnclaimedEventHandles(event)
        if type(event) ~= "table" then return end
        local candidate
        if event[1] == "http_success" then
            candidate = event[3]
        elseif event[1] == "http_failure" then
            candidate = event[4]
        elseif event[1] == "websocket_success" then
            candidate = event[3]
        end
        if type(candidate) == "table" then
            local ok, closeMethod = pcall(function() return candidate.close end)
            if ok and type(closeMethod) == "function" then pcall(closeMethod) end
        end
    end

    local function routeOwnedHostEvent(event, rule)
        local familyOwners = HOST_EVENT_OWNERS[rule.family]
        local key = event[rule.keyIndex or 2]
        local record = familyOwners and familyOwners[key] or nil
        if not record or not record.active then
            closeUnclaimedEventHandles(event)
            return
        end

        local proc = record.proc
        if not proc or not ProcessCatalog.isActive(proc.pid, proc) then
            closeUnclaimedEventHandles(event)
            releaseHostEvent(record, "host event owner exited")
            return
        end
        if proc.state ~= "waiting" or not processMatchesExternalFilter(proc, event[1]) then
            if event[1] == "websocket_message" then
                return
            end
            closeUnclaimedEventHandles(event)
            if event[1] == "websocket_closed" then
                record.handleClosed = true
                record.handle = nil
            end
            releaseHostEvent(record, "host event had no matching waiter")
            return
        end

        if event[1] == "http_success" and type(event[3]) == "table" then
            local response, responseErr = trackVfsHandle(proc, event[3], "http:" .. tostring(key))
            if response then
                event[3] = response
            else
                event = { n = 3, "http_failure", key, tostring(responseErr) }
            end
        elseif event[1] == "http_failure" and type(event[4]) == "table" then
            local response, responseErr = trackVfsHandle(proc, event[4], "http-error:" .. tostring(key))
            if response then
                event[4] = response
            else
                event[4] = nil
                event.n = 3
            end
        elseif event[1] == "websocket_success" then
            local websocket, websocketErr = wrapOwnedWebsocket(record, event[3])
            if not websocket then
                event = { n = 3, "websocket_failure", key, tostring(websocketErr) }
            else
                event[3] = websocket
            end
        end

        if not processMatchesExternalFilter(proc, event[1]) then
            closeUnclaimedEventHandles(event)
            releaseHostEvent(record, "host event did not match waiting filter")
            return
        end

        local queued, queueErr = queueWakeup(proc, { internal = false, event = event })
        if not queued then
            closeUnclaimedEventHandles(event)
            releaseHostEvent(record, "host event could not be queued")
            klog("WARN", "EVENT", "Could not deliver owned event to PID "
                .. tostring(proc.pid) .. ": " .. tostring(queueErr))
            return
        end

        if event[1] == "websocket_success" or event[1] == "websocket_message" then
            return
        end
        if event[1] == "websocket_closed" then
            record.handleClosed = true
            record.handle = nil
        end
        releaseHostEvent(record, "host event completed")
    end


    return {
        trackVfsHandle = trackVfsHandle,
        reserveHostEvent = reserveHostEvent,
        bindHostEvent = bindHostEvent,
        claimHostEvent = claimHostEvent,
        releaseHostEvent = releaseHostEvent,
        wrapOwnedWebsocket = wrapOwnedWebsocket,
        closeUnclaimedEventHandles = closeUnclaimedEventHandles,
        routeOwnedHostEvent = routeOwnedHostEvent,
    }
end
