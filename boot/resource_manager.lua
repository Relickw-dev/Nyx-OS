-- /boot/resource_manager.lua | NyxOS Resource Manager v0.2.10
-- NYXOS-FILE id=resource_manager kind=factory abi=2 build=nyxos-0.5.23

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
        retryCursor = 0,
    }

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

    local function snapshotOwner(owner)
        if type(owner) ~= "table" then
            return { pid = nil, name = nil }
        end
        local pid = rawget(owner, "pid")
        if type(pid) ~= "number" or pid ~= pid
            or pid == math.huge or pid == -math.huge or pid % 1 ~= 0 then
            pid = nil
        end
        local name = rawget(owner, "name")
        if type(name) ~= "string" then name = nil end
        return { pid = pid, name = name }
    end

    local function notifyCleanupError(owner, kind, label, err)
        if type(onCleanupError) == "function" then
            pcall(onCleanupError, snapshotOwner(owner), kind, label, tostring(err))
        end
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
            originalOwner = snapshotOwner(originOwner or registry.owner),
        }
    end

    function Manager.create(owner)
        return {
            owner = snapshotOwner(owner),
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
        local count = #ids
        if count == 0 then return released, failed, attempted end

        local startIndex = 1
        local cursor = orphanRegistry.retryCursor or 0
        for i = 1, count do
            if ids[i] > cursor then
                startIndex = i
                break
            end
        end

        local visited = 0
        while visited < count and attempted < limit do
            local index = ((startIndex + visited - 1) % count) + 1
            local id = ids[index]
            visited = visited + 1
            if orphanRegistry.entries[id] then
                attempted = attempted + 1
                orphanRegistry.retryCursor = id
                local ok = Manager.release(orphanRegistry, id, "orphan retry")
                if ok then released = released + 1 else failed = failed + 1 end
            end
        end
        return released, failed, attempted
    end

    function Manager.orphanSnapshot()
        local out = {
            total = orphanRegistry.count,
            retryCursor = orphanRegistry.retryCursor or 0,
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

    local function isPositiveInteger(value)
        return type(value) == "number" and value == value
            and value ~= math.huge and value ~= -math.huge
            and value % 1 == 0 and value > 0
    end

    local function auditOwner(owner, label, errors)
        if type(owner) ~= "table" then
            errors[#errors + 1] = label .. " is not an owner snapshot"
            return
        end
        local pid = rawget(owner, "pid")
        if pid ~= nil and (not isPositiveInteger(pid) and pid ~= 0) then
            errors[#errors + 1] = label .. " has an invalid PID"
        end
        local name = rawget(owner, "name")
        if name ~= nil and type(name) ~= "string" then
            errors[#errors + 1] = label .. " has an invalid name"
        end
    end

    local function auditRegistry(registry)
        local errors = {}
        if type(registry) ~= "table" then
            return { ok = false, errorCount = 1,
                errors = { "Invalid resource registry" }, total = 0, byKind = {} }
        end

        local entriesValid = type(registry.entries) == "table"
        local byKindValid = type(registry.byKind) == "table"
        local entries = entriesValid and registry.entries or {}
        local byKind = byKindValid and registry.byKind or {}
        if not entriesValid then errors[#errors + 1] = "registry entries is not a table" end
        if not byKindValid then errors[#errors + 1] = "registry byKind is not a table" end
        if not isPositiveInteger(registry.nextId) then
            errors[#errors + 1] = "registry nextId is not a positive integer"
        end
        auditOwner(registry.owner, "registry owner", errors)

        local actualCount = 0
        local actualByKind = {}
        local maxId = 0

        for id, entry in pairs(entries) do
            actualCount = actualCount + 1
            if isPositiveInteger(id) and id > maxId then maxId = id end
            if not isPositiveInteger(id) then
                errors[#errors + 1] = "resource entry has an invalid ID: " .. tostring(id)
            end
            if type(entry) ~= "table" then
                errors[#errors + 1] = "resource entry " .. tostring(id) .. " is not a table"
            else
                if entry.id ~= id then
                    errors[#errors + 1] = "resource entry key/id mismatch at " .. tostring(id)
                end
                if entry.active ~= true then
                    errors[#errors + 1] = "resource entry " .. tostring(id) .. " is not active"
                end
                if type(entry.releasing) ~= "boolean" then
                    errors[#errors + 1] = "resource entry " .. tostring(id) .. " has an invalid releasing flag"
                end
                if type(entry.kind) ~= "string" or entry.kind == "" then
                    errors[#errors + 1] = "resource entry " .. tostring(id) .. " has an invalid kind"
                else
                    actualByKind[entry.kind] = (actualByKind[entry.kind] or 0) + 1
                    local kindSet = byKind[entry.kind]
                    if type(kindSet) ~= "table" or kindSet[id] ~= true then
                        errors[#errors + 1] = "resource entry " .. tostring(id)
                            .. " is missing from byKind[" .. entry.kind .. "]"
                    end
                end
                if type(entry.cleanup) ~= "function" then
                    errors[#errors + 1] = "resource entry " .. tostring(id) .. " has no cleanup function"
                end
                auditOwner(entry.originalOwner, "resource entry " .. tostring(id) .. " owner", errors)
                if not isPositiveInteger(entry.attempts) and entry.attempts ~= 0 then
                    errors[#errors + 1] = "resource entry " .. tostring(id) .. " has an invalid attempts count"
                end
                if type(entry.cleanupFailed) ~= "boolean" then
                    errors[#errors + 1] = "resource entry " .. tostring(id) .. " has an invalid cleanupFailed flag"
                end
            end
        end

        for kind, kindSet in pairs(byKind) do
            if type(kind) ~= "string" or kind == "" then
                errors[#errors + 1] = "byKind contains an invalid kind key"
            end
            if type(kindSet) ~= "table" then
                errors[#errors + 1] = "byKind entry " .. tostring(kind) .. " is not a table"
            else
                if next(kindSet) == nil then
                    errors[#errors + 1] = "byKind contains an empty index for " .. tostring(kind)
                end
                for id, present in pairs(kindSet) do
                    local entry = entries[id]
                    if present ~= true or type(entry) ~= "table" or entry.kind ~= kind then
                        errors[#errors + 1] = "stale byKind index for " .. tostring(kind)
                            .. " resource " .. tostring(id)
                    end
                end
            end
        end

        if not isPositiveInteger(registry.count) and registry.count ~= 0 then
            errors[#errors + 1] = "registry count is not a non-negative integer"
        end
        if registry.count ~= actualCount then
            errors[#errors + 1] = string.format(
                "registry count mismatch (stored=%s computed=%d)",
                tostring(registry.count), actualCount)
        end
        if isPositiveInteger(registry.nextId) and registry.nextId <= maxId then
            errors[#errors + 1] = "registry nextId does not exceed existing resource IDs"
        end
        local reportedByKind = {}
        for kind, count in pairs(actualByKind) do reportedByKind[kind] = count end
        return {
            ok = #errors == 0,
            errorCount = #errors,
            errors = errors,
            total = actualCount,
            storedTotal = registry.count,
            byKind = reportedByKind,
            closing = registry.closing == true,
            owner = snapshotOwner(registry.owner),
        }
    end

    function Manager.audit(registry)
        return auditRegistry(registry)
    end

    function Manager.auditOrphans()
        return auditRegistry(orphanRegistry)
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
