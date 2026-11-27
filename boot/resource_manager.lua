-- /boot/resource_manager.lua | NyxOS Resource Manager v0.2.8
-- Process-owned cleanup with retryable failures and a kernel orphan registry.

return function(options)
    options = options or {}
    local onCleanupError = options.onCleanupError

    local Manager = {}
    local orphanRegistry = {
        owner = { pid = 0, name = "kernel-resource-orphans" },
        nextId = 1,
        entries = {},
        byKind = {},
        count = 0,
        closing = false,
    }

    local function notifyCleanupError(owner, kind, label, err)
        if type(onCleanupError) == "function" then
            pcall(onCleanupError, owner, kind, label, tostring(err))
        end
    end

    local function addEntry(registry, entry)
        registry.entries[entry.id] = entry
        local kindSet = registry.byKind[entry.kind]
        if not kindSet then
            kindSet = {}
            registry.byKind[entry.kind] = kindSet
        end
        kindSet[entry.id] = true
        registry.count = registry.count + 1
    end

    local function removeEntry(registry, entry)
        registry.entries[entry.id] = nil
        local kindSet = registry.byKind[entry.kind]
        if kindSet then
            kindSet[entry.id] = nil
            if next(kindSet) == nil then registry.byKind[entry.kind] = nil end
        end
        registry.count = math.max(0, registry.count - 1)
        entry.active = false
        entry.releasing = false
    end

    local function makeEntry(registry, id, kind, cleanup, label, originOwner)
        return {
            id = id,
            kind = kind,
            cleanup = cleanup,
            label = type(label) == "string" and label or nil,
            active = true,
            releasing = false,
            attempts = 0,
            cleanupFailed = false,
            lastError = nil,
            originalOwner = originOwner or registry.owner,
        }
    end

    function Manager.create(owner)
        return {
            owner = owner,
            nextId = 1,
            entries = {},
            byKind = {},
            count = 0,
            closing = false,
        }
    end

    function Manager.register(registry, kind, cleanup, label)
        if type(registry) ~= "table" then
            return nil, "Invalid resource registry"
        end
        if registry.closing then
            return nil, "Resource registry is closing"
        end
        if type(kind) ~= "string" or kind == "" then
            return nil, "Invalid resource kind"
        end
        if type(cleanup) ~= "function" then
            return nil, "Resource cleanup must be a function"
        end

        local id = registry.nextId
        registry.nextId = id + 1
        addEntry(registry, makeEntry(registry, id, kind, cleanup, label))
        return id
    end

    function Manager.registerOrphan(kind, cleanup, label, owner)
        if type(kind) ~= "string" or kind == "" or type(cleanup) ~= "function" then
            return nil, "Invalid orphan resource"
        end
        local id = orphanRegistry.nextId
        orphanRegistry.nextId = id + 1
        addEntry(orphanRegistry, makeEntry(
            orphanRegistry, id, kind, cleanup, label, owner))
        return id
    end

    function Manager.release(registry, id, reason)
        if type(registry) ~= "table" then return false, "Invalid resource registry" end
        local entry = registry.entries[id]
        if not entry or not entry.active then return false, "Resource already released" end
        if entry.releasing then return false, "Resource cleanup is already in progress" end

        -- Keep the entry visible while its destructor runs. A failed cleanup
        -- remains retryable, while the releasing guard prevents re-entrancy.
        entry.releasing = true
        entry.attempts = (entry.attempts or 0) + 1
        local ok, result, detail = pcall(entry.cleanup, reason or "released")
        entry.releasing = false

        if not ok or result == false then
            local cleanupErr = tostring(ok and (detail or "Resource cleanup failed") or result)
            entry.cleanupFailed = true
            entry.lastError = cleanupErr
            notifyCleanupError(entry.originalOwner or registry.owner,
                entry.kind, entry.label, cleanupErr)
            return false, cleanupErr
        end

        removeEntry(registry, entry)
        return true, result, detail
    end

    function Manager.releaseKind(registry, kind, reason)
        if type(registry) ~= "table" then return 0, 0 end
        local kindSet = registry.byKind[kind]
        if not kindSet then return 0, 0 end
        local ids = {}
        for id in pairs(kindSet) do ids[#ids + 1] = id end
        table.sort(ids, function(a, b) return a > b end)
        local released, failed = 0, 0
        for i = 1, #ids do
            local ok = Manager.release(registry, ids[i], reason or "kind cleanup")
            if ok then released = released + 1 else failed = failed + 1 end
        end
        return released, failed
    end

    local function moveFailedEntriesToOrphans(registry)
        local ids = {}
        for id in pairs(registry.entries) do ids[#ids + 1] = id end
        table.sort(ids)
        local moved = 0
        for i = 1, #ids do
            local entry = registry.entries[ids[i]]
            if entry and entry.active and not entry.releasing then
                local originalOwner = entry.originalOwner or registry.owner
                removeEntry(registry, entry)
                local newId = orphanRegistry.nextId
                orphanRegistry.nextId = newId + 1
                local orphan = makeEntry(orphanRegistry, newId, entry.kind,
                    entry.cleanup, entry.label, originalOwner)
                orphan.sourceId = entry.id
                orphan.attempts = entry.attempts or 0
                orphan.cleanupFailed = true
                orphan.lastError = entry.lastError
                addEntry(orphanRegistry, orphan)
                moved = moved + 1
            end
        end
        return moved
    end

    function Manager.releaseAll(registry, reason)
        if type(registry) ~= "table" then return 0, 0, {} end
        registry.closing = true
        local ids = {}
        for id in pairs(registry.entries) do ids[#ids + 1] = id end
        table.sort(ids, function(a, b) return a > b end)
        local released, failed = 0, 0
        local failedByKind = {}
        for i = 1, #ids do
            local entry = registry.entries[ids[i]]
            local ok = Manager.release(registry, ids[i], reason or "owner cleanup")
            if ok then
                released = released + 1
            else
                failed = failed + 1
                if entry then
                    failedByKind[entry.kind] = (failedByKind[entry.kind] or 0) + 1
                end
            end
        end
        if registry ~= orphanRegistry and failed > 0 then
            moveFailedEntriesToOrphans(registry)
        end
        return released, failed, failedByKind
    end

    function Manager.retryOrphans(maxAttempts)
        local limit = tonumber(maxAttempts) or 8
        limit = math.max(1, math.min(64, math.floor(limit)))
        local ids = {}
        for id in pairs(orphanRegistry.entries) do ids[#ids + 1] = id end
        table.sort(ids)

        local attempted, released, failed = 0, 0, 0
        for i = 1, #ids do
            if attempted >= limit then break end
            attempted = attempted + 1
            local ok = Manager.release(orphanRegistry, ids[i], "orphan retry")
            if ok then released = released + 1 else failed = failed + 1 end
        end
        return released, failed, attempted
    end

    function Manager.orphanSnapshot()
        local out = {
            total = orphanRegistry.count,
            byKind = {},
            resources = {},
        }
        for kind, set in pairs(orphanRegistry.byKind) do
            local count = 0
            for _ in pairs(set) do count = count + 1 end
            out.byKind[kind] = count
        end
        for _, entry in pairs(orphanRegistry.entries) do
            local owner = entry.originalOwner or {}
            out.resources[#out.resources + 1] = {
                id = entry.id,
                sourceId = entry.sourceId,
                kind = entry.kind,
                label = entry.label,
                ownerPid = owner.pid,
                ownerName = owner.name,
                attempts = entry.attempts or 0,
                lastError = entry.lastError,
            }
        end
        table.sort(out.resources, function(a, b) return a.id < b.id end)
        return out
    end

    function Manager.counts(registry)
        local out = { total = 0, byKind = {} }
        if type(registry) ~= "table" then return out end
        out.total = registry.count or 0
        for kind, set in pairs(registry.byKind or {}) do
            local count = 0
            for _ in pairs(set) do count = count + 1 end
            out.byKind[kind] = count
        end
        return out
    end

    function Manager.snapshot(registry)
        local out = Manager.counts(registry)
        out.resources = {}
        if type(registry) ~= "table" then return out end
        for _, entry in pairs(registry.entries) do
            out.resources[#out.resources + 1] = {
                id = entry.id,
                kind = entry.kind,
                label = entry.label,
                cleanupFailed = entry.cleanupFailed == true,
                attempts = entry.attempts or 0,
                lastError = entry.lastError,
            }
        end
        table.sort(out.resources, function(a, b) return a.id < b.id end)
        return out
    end

    function Manager.trackHandle(registry, rawHandle, label, onClosed)
        if type(rawHandle) ~= "table" then
            return nil, "Invalid resource handle"
        end
        local closeLookupOk, rawClose = pcall(function() return rawHandle.close end)
        if not closeLookupOk then
            return nil, "Cannot inspect VFS handle close method: " .. tostring(rawClose)
        end
        if type(rawClose) ~= "function" then
            return nil, "VFS handle is missing close()"
        end

        local closeState = "open"
        local closeError = nil
        local rawClosed = false
        local callbackCompleted = false
        local proxy = {}
        local methods = {}

        local function closeUnderlying()
            if closeState == "closed" then return true end
            if closeState == "closing" then return false, "Handle cleanup is already in progress" end
            closeState = "closing"

            if not rawClosed then
                local ok, result, detail = pcall(rawClose)
                if not ok or result == false then
                    closeState = "failed"
                    closeError = tostring(ok and (detail or "Underlying file handle close failed") or result)
                    return false, closeError
                end
                rawClosed = true
            end

            if type(onClosed) == "function" and not callbackCompleted then
                local ok, result, detail = pcall(onClosed)
                if not ok or result == false then
                    closeState = "failed"
                    closeError = "Resource release callback failed: "
                        .. tostring(ok and (detail or "callback returned false") or result)
                    return false, closeError
                end
                callbackCompleted = true
            end

            closeState = "closed"
            closeError = nil
            return true
        end

        local resourceLabel = tostring(label or "VFS handle")
        local resourceId, registerErr = Manager.register(
            registry, "file_handle", closeUnderlying, resourceLabel)
        if not resourceId then
            local closeOk, closeResult, closeDetail = pcall(closeUnderlying)
            if not closeOk or closeResult == false then
                local cleanupErr = tostring(closeOk and closeDetail or closeResult)
                local owner = type(registry) == "table" and registry.owner or nil
                local orphanId, orphanErr = Manager.registerOrphan(
                    "file_handle", closeUnderlying, resourceLabel, owner)
                notifyCleanupError(owner, "file_handle", resourceLabel,
                    tostring(registerErr) .. "; " .. cleanupErr
                        .. (orphanId and ("; orphan=" .. tostring(orphanId)) or "")
                        .. (orphanErr and ("; orphan registration failed: " .. tostring(orphanErr)) or ""))
                return nil, tostring(registerErr) .. "; handle close failed: " .. cleanupErr
            end
            return nil, registerErr
        end

        local function close()
            if closeState == "closed" then return true end
            local ok, releaseErr = Manager.release(registry, resourceId, "file handle closed")
            if not ok then
                closeState = "failed"
                closeError = tostring(releaseErr)
                return false, closeError
            end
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
                    if closeState ~= "open" then
                        error("Attempt to use a closed or failed VFS handle", 2)
                    end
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
            __newindex = function() error("VFS file handles are not assignable", 2) end,
            __metatable = false,
        })
        return proxy
    end

    return Manager
end
