-- /sys/vfs/init.lua | NyxOS Virtual File System v0.2.9 (Mount-aware Recovery)
-- NYXOS-FILE id=vfs_bootstrap kind=chunk abi=2 build=nyxos-0.5.23
local ctx = ...
local hostFs = ctx.hostFs

local TMPFS_MAX_BYTES = 262144
local CORE_MOUNTS = {
    ["/"]     = true,
    ["/tmp"]  = true,
    ["/proc"] = true,
    ["/dev"]  = true,
}
local REQUIRED_DRIVER_METHODS = {
    "exists", "isDir", "list", "open", "makeDir", "delete",
}
local VALID_MODES = {
    r = true, rb = true, w = true, wb = true, a = true, ab = true,
    ["r+"] = true, ["w+"] = true, ["r+b"] = true, ["w+b"] = true,
}

local mounts = {}
local nextMountId = 1
local coreLocked = false
local lastRecovery = { scanned = 0, restored = 0, preserved = 0, ambiguous = 0,
    failed = 0, incomplete = false, issues = {}, mounts = {} }

local function resolve(path, cwd)
    path = tostring(path or "/"):gsub("\\", "/")
    local base = tostring(cwd or "/"):gsub("\\", "/")
    local full = (path:sub(1, 1) == "/") and path or (base .. "/" .. path)
    local parts = {}
    for seg in full:gmatch("[^/]+") do
        if seg == ".." then
            if #parts > 0 then table.remove(parts) end
        elseif seg ~= "." and seg ~= "" then
            parts[#parts + 1] = seg
        end
    end
    return "/" .. table.concat(parts, "/")
end

local function makeReadHandle(content, isBinary)
    local pos = 1
    local closed = false
    return {
        read = function(count)
            if closed or pos > #content then return nil end
            if count == nil then
                local out = isBinary and content:byte(pos) or content:sub(pos, pos)
                pos = pos + 1
                return out
            end
            local n = tonumber(count)
            if not n or n < 0 then error("Expected non-negative number", 2) end
            if n == 0 then return "" end
            local chunk = content:sub(pos, pos + n - 1)
            pos = pos + #chunk
            return #chunk > 0 and chunk or nil
        end,
        readAll = function()
            if closed then return nil end
            local out = content:sub(pos)
            pos = #content + 1
            return out
        end,
        readLine = function(withTrailing)
            if closed or pos > #content then return nil end
            local nl = content:find("\n", pos, true)
            if nl then
                local endIdx = withTrailing and nl or (nl - 1)
                if not isBinary and not withTrailing and endIdx >= pos and content:byte(endIdx) == 13 then
                    endIdx = endIdx - 1
                end
                local line = content:sub(pos, endIdx)
                pos = nl + 1
                return line
            else
                local line = content:sub(pos)
                pos = #content + 1
                return line
            end
        end,
        close = function() closed = true end,
    }
end

local function createHostDriver(rootPrefix, vfsMountPath)
    local mountBase = resolve(vfsMountPath or "/", "/")

    local function mapPath(rel)
        if rootPrefix == "" then return rel == "" and "/" or rel end
        if rel == "" then return rootPrefix end
        return rootPrefix .. "/" .. rel
    end

    local function mapVfsPath(rel)
        if mountBase == "/" then
            return rel == "" and "/" or ("/" .. rel)
        end
        return rel == "" and mountBase or (mountBase .. "/" .. rel)
    end

    local function isNativeDriveRoot(vfsPath)
        if mountBase ~= "/" or type(vfsPath) ~= "string" or vfsPath == "/" then
            return false
        end
        if vfsPath:find("/", 2, true) then return false end
        local mountName = vfsPath:match("^/([^/]+)$")
        if not mountName or not mountName:match("^disk%d*$") then return false end

        if type(hostFs.isDriveRoot) == "function" then
            local ok, isRoot = pcall(hostFs.isDriveRoot, vfsPath)
            if ok and isRoot == true then return true end
        end

        if type(hostFs.getDrive) == "function" then
            local rootOk, rootDrive = pcall(hostFs.getDrive, "/")
            local pathOk, pathDrive = pcall(hostFs.getDrive, vfsPath)
            return rootOk and pathOk
                and type(rootDrive) == "string" and type(pathDrive) == "string"
                and pathDrive ~= rootDrive and pathDrive ~= "rom"
        end
        return false
    end

    local function isNativeDrivePath(rel)
        if mountBase ~= "/" then return false end
        local vfsPath = mapVfsPath(rel)
        local firstSegment = vfsPath:match("^/([^/]+)")
        return firstSegment ~= nil and isNativeDriveRoot("/" .. firstSegment)
    end

    local function isHiddenByMount(rel)
        local vfsPath = mapVfsPath(rel)
        if vfsPath == "/rom" or vfsPath:sub(1, 5) == "/rom/" then
            return true
        end
        if isNativeDrivePath(rel) then return true end
        for _, mountInfo in ipairs(mounts) do
            if mountInfo.path ~= mountBase and mountInfo.path == vfsPath then
                return true
            end
        end
        return false
    end

    local function recover(maxEntries, maxDepth, scopeRel, control)
        if type(control) ~= "table" or type(control.yieldStep) ~= "function"
            or type(control.atomicSection) ~= "function" or type(control.token) ~= "table" then
            error("VFS host recovery requires explicit token, yieldStep and atomicSection controls", 2)
        end
        maxEntries = math.max(1, math.min(16384, math.floor(tonumber(maxEntries) or 4096)))
        maxDepth = math.max(1, math.min(64, math.floor(tonumber(maxDepth) or 24)))
        local batchSize = math.max(1, math.min(256, math.floor(tonumber(control.batchSize) or 64)))
        local batchWork = 0
        local function checkpoint()
            if control.token.cancelled == true then error("VFS recovery cancelled", 0) end
            if type(control.isOwnerAlive) == "function" and control.ownerPid ~= nil then
                local aliveOk, alive = pcall(control.isOwnerAlive, control.ownerPid)
                if not aliveOk or alive ~= true then
                    control.token.cancelled = true
                    error("VFS recovery owner is no longer active", 0)
                end
            end
            batchWork = batchWork + 1
            if batchWork >= batchSize then
                batchWork = 0
                control.yieldStep()
                if control.token.cancelled == true then error("VFS recovery cancelled", 0) end
            end
        end
        local function atomicHost(method, ...)
            local args = table.pack(...)
            local fn = hostFs[method]
            return control.atomicSection(function()
                return fn(table.unpack(args, 1, args.n))
            end)
        end
        local report = {
            scanned = 0, restored = 0, preserved = 0, ambiguous = 0,
            failed = 0, incomplete = false, issues = {},
        }
        local groups = {}
        local queueIndex = 1

        local function addIssue(kind, path, detail)
            if #report.issues < 32 then
                report.issues[#report.issues + 1] = {
                    kind = kind, path = tostring(path or ""), detail = tostring(detail or ""),
                }
            end
        end

        if scopeRel ~= nil then
            local invalidScope = type(scopeRel) ~= "string"
                or (type(scopeRel) == "string" and scopeRel:sub(1, 1) == "/")
                or (type(scopeRel) == "string" and scopeRel:find("\\", 1, true) ~= nil)
            if not invalidScope then
                for segment in scopeRel:gmatch("[^/]+") do
                    if segment == "." or segment == ".." then
                        invalidScope = true
                        break
                    end
                end
            end
            if invalidScope then
                report.failed = 1
                report.incomplete = true
                addIssue("invalid_recovery_scope", mapPath(tostring(scopeRel)),
                    "Recovery scope must be a normalized mount-relative directory")
                return report
            end

            local scopePath = mapPath(scopeRel)
            local scopeOk, scopeIsDir = pcall(hostFs.isDir, scopePath)
            if not scopeOk or scopeIsDir ~= true then
                report.failed = 1
                report.incomplete = true
                addIssue("invalid_recovery_scope", scopePath,
                    scopeOk and "Recovery scope is not a directory" or scopeIsDir)
                return report
            end
        end

        local startRel = scopeRel or ""
        local queue = { { rel = startRel, depth = 0 } }

        if isHiddenByMount(startRel) then
            report.failed = 1
            report.incomplete = true
            addIssue("recovery_scope_is_mount", mapPath(startRel),
                "Recovery scope is covered by a child mount")
            return report
        end

        local function getGroup(destination)
            local group = groups[destination]
            if not group then
                group = { backups = {}, markers = {} }
                groups[destination] = group
            end
            return group
        end

        local function readTransactionMarker(markerRel)
            local markerPath = mapPath(markerRel)
            local openOk, handle, openErr = pcall(hostFs.open, markerPath, "r")
            if not openOk or not handle then
                local detail = openOk and (openErr or "Host filesystem returned no read handle") or handle
                return false, false, detail, "marker_read_failed"
            end

            -- The transaction marker has a fixed 16-byte format. Read at most
            -- 17 bytes so a corrupt/hostile marker can never force readAll().
            local readOk, data = pcall(function()
                if type(handle.read) ~= "function" then error("Marker handle has no bounded read()", 0) end
                return handle.read(17) or ""
            end)
            local closeOk, closeResult = pcall(function() return handle.close() end)
            if not readOk then
                return false, false, data, "marker_read_failed"
            end
            if not closeOk or closeResult == false then
                local detail = closeOk and "Marker handle close failed" or closeResult
                return false, false, detail, "marker_close_failed"
            end
            if data ~= "NYXOS-REPLACE-1\n" then
                return true, false, "Unexpected marker contents", "invalid_transaction_marker"
            end
            return true, true, nil, nil
        end

        while queueIndex <= #queue do
            local item = queue[queueIndex]
            queueIndex = queueIndex + 1
            local listPath = mapPath(item.rel)
            local okList, names = pcall(hostFs.list, listPath)
            if not okList or type(names) ~= "table" then
                report.failed = report.failed + 1
                report.incomplete = true
                addIssue("list_failed", listPath, names)
            else
                for _, name in ipairs(names) do
                    local rel = item.rel == "" and tostring(name) or (item.rel .. "/" .. tostring(name))
                    if not isHiddenByMount(rel) then
                        if report.scanned >= maxEntries then
                            report.incomplete = true
                            addIssue("scan_limit", listPath, "Maximum entry count reached")
                            break
                        end
                        report.scanned = report.scanned + 1
                        checkpoint()

                        local fullPath = mapPath(rel)
                        local okDir, isDir = pcall(hostFs.isDir, fullPath)
                        if not okDir then
                            report.failed = report.failed + 1
                            report.incomplete = true
                            addIssue("stat_failed", fullPath, isDir)
                        elseif isDir then
                            if item.depth < maxDepth then
                                queue[#queue + 1] = { rel = rel, depth = item.depth + 1 }
                            elseif item.depth >= maxDepth then
                                report.incomplete = true
                                addIssue("depth_limit", fullPath,
                                    "Maximum directory depth reached")
                            end
                        else
                            local markerBase = rel:match("^(.*)%.nyx%-backup%-(%d+)%.nyx%-txn$")
                            if markerBase then
                                local backupRel = rel:sub(1, -9)
                                local destination = backupRel:match("^(.*)%.nyx%-backup%-%d+$")
                                if destination and destination ~= "" then
                                    local group = getGroup(destination)
                                    group.markers[#group.markers + 1] = { rel = rel, backup = backupRel }
                                end
                            else
                                local destination = rel:match("^(.*)%.nyx%-backup%-%d+$")
                                if destination and destination ~= "" then
                                    local group = getGroup(destination)
                                    group.backups[#group.backups + 1] = rel
                                end
                            end
                        end
                    end
                end
            end
            if report.incomplete then break end
        end

        if report.incomplete then
            addIssue("recovery_not_applied", mapPath(startRel),
                "Filesystem scan was incomplete; no recovery mutations were applied")
            return report
        end

        local destinations = {}
        for destination in pairs(groups) do destinations[#destinations + 1] = destination end
        table.sort(destinations)

        for _, destination in ipairs(destinations) do
            checkpoint()
            local group = groups[destination]
            table.sort(group.backups)
            table.sort(group.markers, function(a, b) return a.rel < b.rel end)
            local destinationPath = mapPath(destination)
            local existsOk, destinationExists = pcall(hostFs.exists, destinationPath)
            if not existsOk then
                report.failed = report.failed + 1
                report.preserved = report.preserved + #group.backups + #group.markers
                addIssue("destination_stat_failed", destinationPath, destinationExists)
            elseif #group.backups > 1 then
                report.ambiguous = report.ambiguous + 1
                report.preserved = report.preserved + #group.backups
                addIssue("ambiguous_backups", destinationPath,
                    tostring(#group.backups) .. " backup candidates; none restored")
            elseif #group.backups == 1 then
                local backupRel = group.backups[1]
                local backupPath = mapPath(backupRel)
                local matchingMarker = nil
                for _, marker in ipairs(group.markers) do
                    checkpoint()
                    if marker.backup == backupRel then
                        matchingMarker = marker
                        break
                    end
                end

                local markerValid = false
                if matchingMarker then
                    local markerPath = mapPath(matchingMarker.rel)
                    local markerReadable, valid, markerDetail, issueKind =
                        readTransactionMarker(matchingMarker.rel)
                    markerValid = markerReadable and valid
                    if issueKind then
                        if issueKind ~= "invalid_transaction_marker" then
                            report.failed = report.failed + 1
                        end
                        addIssue(issueKind, markerPath, markerDetail)
                    end
                end

                if matchingMarker and markerValid then
                    if destinationExists then
                        report.preserved = report.preserved + 1
                        if markerValid then
                            local markerPath = mapPath(matchingMarker.rel)
                            local delOk, delResult = pcall(atomicHost, "delete", markerPath)
                            if not delOk or delResult == false then
                                report.failed = report.failed + 1
                                addIssue("marker_cleanup_failed", markerPath, delResult)
                            end
                        end
                        addIssue("backup_preserved", backupPath,
                            "Destination exists; backup retained without overwrite")
                    else
                        local parentRel = destination:match("^(.*)/[^/]+$") or ""
                        local parentPath = mapPath(parentRel)
                        local parentOk, parentIsDir = pcall(hostFs.isDir, parentPath)
                        if not parentOk or not parentIsDir then
                            report.preserved = report.preserved + 1
                            report.failed = report.failed + 1
                            addIssue("restore_parent_missing", parentPath, parentIsDir)
                        else
                            local moveOk, moveResult = pcall(atomicHost, "move", backupPath, destinationPath)
                            if moveOk and moveResult ~= false then
                                report.restored = report.restored + 1
                                if matchingMarker and markerValid then
                                    local markerPath = mapPath(matchingMarker.rel)
                                    local delOk, delResult = pcall(atomicHost, "delete", markerPath)
                                    if not delOk or delResult == false then
                                        report.failed = report.failed + 1
                                        addIssue("marker_cleanup_failed", markerPath, delResult)
                                    end
                                end
                            else
                                report.failed = report.failed + 1
                                report.preserved = report.preserved + 1
                                addIssue("restore_failed", backupPath, moveResult)
                            end
                        end
                    end
                elseif not matchingMarker then
                    report.preserved = report.preserved + 1
                    addIssue("legacy_backup_unmarked", backupPath,
                        "No NyxOS transaction marker; automatic restore skipped")
                else
                    report.preserved = report.preserved + 1
                end
            elseif #group.markers > 0 then
                local destinationExistsOk, destinationExistsForMarker =
                    pcall(hostFs.exists, destinationPath)
                for _, marker in ipairs(group.markers) do
                    checkpoint()
                    local markerPath = mapPath(marker.rel)
                    local readable, valid, markerDetail, issueKind = readTransactionMarker(marker.rel)
                    if issueKind then
                        if issueKind ~= "invalid_transaction_marker" then
                            report.failed = report.failed + 1
                        end
                        addIssue(issueKind, markerPath, markerDetail)
                    end

                    if not destinationExistsOk then
                        report.failed = report.failed + 1
                        report.preserved = report.preserved + 1
                        addIssue("destination_stat_failed", destinationPath,
                            destinationExistsForMarker)
                        addIssue("transaction_marker_preserved", markerPath,
                            "Could not determine whether destination exists")
                    elseif not readable then
                        report.preserved = report.preserved + 1
                    elseif valid and destinationExistsForMarker then
                        local delOk, delResult = pcall(atomicHost, "delete", markerPath)
                        if not delOk or delResult == false then
                            report.failed = report.failed + 1
                            report.preserved = report.preserved + 1
                            addIssue("marker_cleanup_failed", markerPath, delResult)
                        end
                    else
                        report.preserved = report.preserved + 1
                        if valid then
                            addIssue("transaction_backup_missing", markerPath,
                                "Destination is absent and the transaction backup is missing")
                        else
                            addIssue("invalid_transaction_marker", markerPath, markerDetail)
                        end
                    end
                end
            end
        end

        return report
    end

    return {
        exists  = function(rel)
            if isNativeDrivePath(rel) then return false end
            return hostFs.exists(mapPath(rel))
        end,
        isDir   = function(rel)
            if isNativeDrivePath(rel) then return false end
            return hostFs.isDir(mapPath(rel))
        end,
        list    = function(rel)
            if isNativeDrivePath(rel) then
                return nil, "Native drive mounts are exposed under /mnt"
            end
            local ok, res = pcall(hostFs.list, mapPath(rel))
            if not ok then return nil, tostring(res) end
            if type(res) ~= "table" then return nil, "Host filesystem returned an invalid directory listing" end

            if mountBase == "/" then
                local filtered = {}
                for _, name in ipairs(res) do
                    local childRel = rel == "" and tostring(name)
                        or (rel .. "/" .. tostring(name))
                    if not isNativeDrivePath(childRel) then
                        filtered[#filtered + 1] = name
                    end
                end
                return filtered
            end
            return res
        end,
        open    = function(rel, mode)
            if isNativeDrivePath(rel) then
                return nil, "Native drive mounts are exposed under /mnt"
            end
            local ok, h, err = pcall(hostFs.open, mapPath(rel), mode)
            if not ok then return nil, tostring(h) end
            return h, err
        end,
        makeDir = function(rel)
            if isNativeDrivePath(rel) then
                return false, "Native drive mounts are exposed under /mnt"
            end
            local ok, err = pcall(hostFs.makeDir, mapPath(rel))
            if not ok then return false, tostring(err) end
            return true
        end,
        delete  = function(rel)
            if isNativeDrivePath(rel) then
                return false, "Native drive mounts are exposed under /mnt"
            end
            local ok, err = pcall(hostFs.delete, mapPath(rel))
            if not ok then return false, tostring(err) end
            return true
        end,
        replace = function(srcRel, dstRel)
            if isNativeDrivePath(srcRel) or isNativeDrivePath(dstRel) then
                return false, "Native drive mounts are exposed under /mnt"
            end
            if type(hostFs.move) ~= "function" then
                return false, "Host filesystem does not support move"
            end

            local srcPath = mapPath(srcRel)
            local dstPath = mapPath(dstRel)
            if not hostFs.exists(srcPath) then return false, "Source not found" end
            if hostFs.isDir(srcPath) then return false, "Source is a directory" end
            if hostFs.exists(dstPath) and hostFs.isDir(dstPath) then
                return false, "Destination is a directory"
            end
            if srcPath == dstPath then return true end

            local backupPath, markerPath = nil, nil
            if hostFs.exists(dstPath) then
                for i = 1, 64 do
                    local candidate = dstPath .. ".nyx-backup-" .. tostring(i)
                    local marker = candidate .. ".nyx-txn"
                    if not hostFs.exists(candidate) and not hostFs.exists(marker) then
                        backupPath, markerPath = candidate, marker
                        break
                    end
                end
                if not backupPath then return false, "Cannot reserve a backup path" end

                local markerOk, markerHandle, markerErr = pcall(hostFs.open, markerPath, "w")
                if not markerOk or not markerHandle then
                    return false, "Cannot create replace transaction marker: " .. tostring(markerErr or markerHandle)
                end
                local writeOk, writeErr = pcall(function()
                    markerHandle.write("NYXOS-REPLACE-1\n")
                    markerHandle.close()
                end)
                if not writeOk then
                    pcall(markerHandle.close)
                    pcall(hostFs.delete, markerPath)
                    return false, "Cannot persist replace transaction marker: " .. tostring(writeErr)
                end

                local movedOld, oldResult = pcall(hostFs.move, dstPath, backupPath)
                if not movedOld or oldResult == false then
                    pcall(hostFs.delete, markerPath)
                    return false, "Cannot preserve destination: " .. tostring(oldResult)
                end
            end

            local movedNew, newResult = pcall(hostFs.move, srcPath, dstPath)
            if movedNew and newResult ~= false then
                if backupPath then
                    local deleteOk, deleteResult = pcall(hostFs.delete, backupPath)
                    if deleteOk and deleteResult ~= false then
                        pcall(hostFs.delete, markerPath)
                    end
                end
                return true
            end

            local installErr = tostring(newResult)
            if backupPath then
                local restored, restoreResult = pcall(hostFs.move, backupPath, dstPath)
                if restored and restoreResult ~= false then
                    pcall(hostFs.delete, markerPath)
                else
                    return false, "Replace failed: " .. installErr
                        .. "; rollback failed: " .. tostring(restoreResult)
                        .. "; original preserved at " .. backupPath
                end
            end
            return false, "Replace failed: " .. installErr
        end,
        recover = recover,

        stats = function()
            local rootPath = mapPath("")
            local out = { kind = "host" }

            if type(hostFs.getCapacity) == "function" then
                local ok, value = pcall(hostFs.getCapacity, rootPath)
                if ok and type(value) == "number" and value >= 0 and value < math.huge then
                    out.capacity = value
                elseif not ok then
                    local textOk, textValue = pcall(tostring, value)
                    out.capacityError = (textOk and textValue or "Capacity query failed"):sub(1, 128)
                end
            end

            if type(hostFs.getFreeSpace) == "function" then
                local ok, value = pcall(hostFs.getFreeSpace, rootPath)
                if ok and ((type(value) == "number" and value >= 0 and value < math.huge)
                    or value == "unlimited") then
                    out.free = value
                    out.unlimited = value == "unlimited"
                elseif not ok then
                    local textOk, textValue = pcall(tostring, value)
                    out.freeError = (textOk and textValue or "Free-space query failed"):sub(1, 128)
                end
            end

            if type(out.capacity) == "number" and type(out.free) == "number" then
                out.used = math.max(0, out.capacity - out.free)
            end

            if type(hostFs.isReadOnly) == "function" then
                local ok, value = pcall(hostFs.isReadOnly, rootPath)
                if ok then out.readOnly = value == true end
            end

            if out.capacityError or out.freeError then
                out.error = table.concat({ out.capacityError or "", out.freeError or "" }, "; ")
                    :gsub("^; ", ""):gsub("; $", "")
            end
            out.available = out.capacity ~= nil or out.free ~= nil
            return out
        end,
    }
end

local function createTmpfsDriver()
    local root = { kind = "dir", children = {} }
    local usedBytes = 0
    local pendingBytes = 0

    local function calcSubtreeUsage(node)
        if not node then return 0, 0 end
        if node.kind == "file" then
            return #node.data, node.pendingLen or 0
        end
        local committed, pending = 0, 0
        for _, child in pairs(node.children) do
            local childCommitted, childPending = calcSubtreeUsage(child)
            committed = committed + childCommitted
            pending = pending + childPending
        end
        return committed, pending
    end

    local function syncNode(node)
        if not node or node.kind ~= "file" or (node.pendingLen or 0) == 0 then return true end
        node.data = node.data .. table.concat(node.pendingChunks)
        usedBytes = usedBytes + node.pendingLen
        pendingBytes = math.max(0, pendingBytes - node.pendingLen)
        node.pendingChunks = {}
        node.pendingLen = 0
        return true
    end

    local function discardSubtreePending(node)
        if not node then return end
        if node.kind == "file" then
            node.pendingChunks = {}
            node.pendingLen = 0
            return
        end
        for _, child in pairs(node.children) do
            discardSubtreePending(child)
        end
    end

    local function traverse(rel)
        if rel == "" then return root, nil, nil end
        local cur = root
        local parts = {}
        for s in rel:gmatch("[^/]+") do parts[#parts + 1] = s end
        for i = 1, #parts - 1 do
            local nextNode = cur.children and cur.children[parts[i]]
            if not nextNode or nextNode.kind ~= "dir" then return nil, nil, nil end
            cur = nextNode
        end
        local name = parts[#parts]
        return cur.children[name], cur, name
    end

    return {
        exists = function(rel) local n = traverse(rel); return n ~= nil end,
        isDir  = function(rel) local n = traverse(rel); return n ~= nil and n.kind == "dir" end,
        list   = function(rel)
            local n = traverse(rel)
            if not n or n.kind ~= "dir" then return nil, "Not a directory" end
            local out = {}
            for k in pairs(n.children) do out[#out + 1] = k end
            table.sort(out)
            return out
        end,
        makeDir = function(rel)
            local cur = root
            for s in rel:gmatch("[^/]+") do
                if not cur.children[s] then
                    cur.children[s] = { kind = "dir", children = {} }
                elseif cur.children[s].kind ~= "dir" then
                    return false, "File exists"
                end
                cur = cur.children[s]
            end
            return true
        end,
        delete = function(rel)
            local n, parent, name = traverse(rel)
            if not n or not parent then return false, "Not found" end
            local committed, pending = calcSubtreeUsage(n)
            usedBytes = math.max(0, usedBytes - committed)
            pendingBytes = math.max(0, pendingBytes - pending)
            discardSubtreePending(n)
            parent.children[name] = nil
            return true
        end,
        replace = function(srcRel, dstRel)
            if srcRel == dstRel then return true end
            local srcNode, srcParent, srcName = traverse(srcRel)
            local dstNode, dstParent, dstName = traverse(dstRel)
            if not srcNode or not srcParent then return false, "Source not found" end
            if srcNode.kind ~= "file" then return false, "Source is not a file" end
            if not dstParent then return false, "Destination parent not found" end
            if dstNode and dstNode.kind ~= "file" then return false, "Destination is not a file" end

            syncNode(srcNode)
            if dstNode then
                syncNode(dstNode)
                usedBytes = math.max(0, usedBytes - #dstNode.data)
            end
            srcParent.children[srcName] = nil
            dstParent.children[dstName] = srcNode
            return true
        end,
        open = function(rel, mode)
            mode = mode or "r"
            if not VALID_MODES[mode] then
                return nil, "Unsupported mode: " .. tostring(mode)
            end
            local n, parent, name = traverse(rel)
            local isBinary = (mode == "rb" or mode == "wb" or mode == "ab")
            local baseMode = isBinary and mode:sub(1, 1) or mode

            if baseMode == "r" then
                if not n or n.kind ~= "file" then return nil, "File not found" end
                syncNode(n)
                return makeReadHandle(n.data, isBinary)
            elseif baseMode == "w" or baseMode == "a" then
                if not parent then return nil, "Parent directory not found" end
                if n and n.kind == "dir" then return nil, "Is a directory" end

                local fileNode
                if baseMode == "a" and n and n.kind == "file" then
                    fileNode = n
                else
                    if n and n.kind == "file" then
                        syncNode(n)
                        usedBytes = math.max(0, usedBytes - #n.data)
                    end
                    fileNode = { kind = "file", data = "", pendingChunks = {}, pendingLen = 0 }
                    parent.children[name] = fileNode
                end

                local closed = false

                local function append(chunk)
                    if closed then error("Attempt to use a closed file", 3) end
                    if traverse(rel) ~= fileNode then
                        error("File was removed or replaced", 3)
                    end
                    if #chunk == 0 then return end

                    if (usedBytes + pendingBytes + #chunk) > TMPFS_MAX_BYTES then
                        error("Out of space in /tmp (" .. TMPFS_MAX_BYTES .. "B limit)", 3)
                    end
                    fileNode.pendingChunks[#fileNode.pendingChunks + 1] = chunk
                    fileNode.pendingLen = fileNode.pendingLen + #chunk
                    pendingBytes = pendingBytes + #chunk
                end

                return {
                    write = function(s)
                        local chunk
                        if isBinary and type(s) == "number" then
                            chunk = string.char(math.floor(s) % 256)
                        else
                            chunk = tostring(s)
                        end
                        append(chunk)
                    end,
                    writeLine = function(s)
                        append(tostring(s or "") .. "\n")
                    end,
                    flush = function()
                        if closed then return false end
                        if traverse(rel) ~= fileNode then
                            return false, "File was removed or replaced"
                        end
                        return syncNode(fileNode)
                    end,
                    close = function()
                        if closed then return true end
                        if traverse(rel) == fileNode then
                            syncNode(fileNode)
                        else
                            pendingBytes = math.max(0, pendingBytes - (fileNode.pendingLen or 0))
                            fileNode.pendingChunks = {}
                            fileNode.pendingLen = 0
                        end
                        closed = true
                        return true
                    end,
                }
            end
            return nil, "Unsupported mode: " .. tostring(mode)
        end,
        stats = function()
            local used = usedBytes + pendingBytes
            return {
                kind = "tmpfs",
                capacity = TMPFS_MAX_BYTES,
                used = used,
                committed = usedBytes,
                pending = pendingBytes,
                free = math.max(0, TMPFS_MAX_BYTES - used),
                available = true,
                readOnly = false,
            }
        end,
    }
end

local function createProcfsDriver()
    local files = {
        uptime = function() return string.format("%.2f\n", ctx.getUptime()) end,
        version = function() return ctx.getVersion() .. "\n" end,
        kmsg = function() return table.concat(ctx.getKlog(), "\n") .. "\n" end,
        mounts = function()
            local lines = {}
            for _, m in ipairs(mounts) do
                lines[#lines + 1] = string.format("%-12s %-8s", m.path, m.fstype)
            end
            return table.concat(lines, "\n") .. "\n"
        end,
        procs = function()
            local st = ctx.getStats()
            local lines = { "PID PRI  STATE    CPUms NAME" }
            for _, p in ipairs(ctx.getProcs()) do
                local pn = st.priorityNames[p.priority] or "NORM"
                lines[#lines + 1] = string.format("%-3d %-4s %-8s %-5d %s",
                    p.pid, pn, p.state, p.cpuMs or 0, p.name)
            end
            return table.concat(lines, "\n") .. "\n"
        end,
        stats = function()
            local st = ctx.getStats()
            return string.format(
                "uptime_s=%.2f\nprocesses=%d\ntotal_cpu_ms=%d\ntotal_resumes=%d\ntotal_events=%d\n",
                st.uptime, st.procCount, st.totalCpuMs, st.totalResumes, st.totalEvents
            )
        end,
        resources = function()
            local st = ctx.getResources()
            local lines = { "ACTIVE RESOURCES", "total=" .. tostring(st.total or 0) }
            local kinds = {}
            for kind in pairs(st.byKind or {}) do kinds[#kinds + 1] = kind end
            table.sort(kinds)
            for _, kind in ipairs(kinds) do
                lines[#lines + 1] = kind .. "=" .. tostring(st.byKind[kind])
            end
            lines[#lines + 1] = ""
            lines[#lines + 1] = "PID NAME COUNT"
            for _, proc in ipairs(st.processes or {}) do
                lines[#lines + 1] = string.format("%d %s %d", proc.pid, proc.name, proc.total)
            end
            return table.concat(lines, "\n") .. "\n"
        end,
        recovery = function()
            local st = ctx.getRecovery()
            local lines = {
                "VFS RECOVERY",
                "scanned=" .. tostring(st.scanned or 0),
                "restored=" .. tostring(st.restored or 0),
                "preserved=" .. tostring(st.preserved or 0),
                "ambiguous=" .. tostring(st.ambiguous or 0),
                "failed=" .. tostring(st.failed or 0),
                "incomplete=" .. tostring(st.incomplete == true),
            }
            for _, issue in ipairs(st.issues or {}) do
                lines[#lines + 1] = string.format("%s %s %s", issue.kind, issue.path, issue.detail)
            end
            return table.concat(lines, "\n") .. "\n"
        end,
        sched = function()
            local st = (ctx.getScheduler and ctx.getScheduler()) or {}
            local byPriority = st.byPriority or {}
            local byEffective = st.byEffectivePriority or {}
            return table.concat({
                "NYXOS SCHEDULER",
                "queued=" .. tostring(st.queued or 0),
                "capacity=" .. tostring(st.capacity or 0),
                "aging_interval_s=" .. tostring(st.agingInterval or 0),
                "base_realtime=" .. tostring(byPriority.realtime or 0),
                "base_normal=" .. tostring(byPriority.normal or 0),
                "base_idle=" .. tostring(byPriority.idle or 0),
                "effective_realtime=" .. tostring(byEffective.realtime or 0),
                "effective_normal=" .. tostring(byEffective.normal or 0),
                "effective_idle=" .. tostring(byEffective.idle or 0),
                "oldest_wait_s=" .. tostring(st.oldestWait or 0),
                "max_wait_s=" .. tostring(st.maxObservedWait or 0),
                "promotions=" .. tostring(st.totalPromotions or 0),
                "reprioritized=" .. tostring(st.totalReprioritized or 0),
                "enqueued=" .. tostring(st.totalEnqueued or 0),
                "dispatched=" .. tostring(st.totalDequeued or 0),
                "cancelled=" .. tostring(st.totalCancelled or 0),
                "stale_entries=" .. tostring(st.staleEntries or 0),
            }, "\n") .. "\n"
        end,
        ipc = function()
            local st = (ctx.getIPC and ctx.getIPC()) or {}
            local lines = {
                "NYXOS IPC",
                "attempted=" .. tostring(st.attempted or 0),
                "delivered=" .. tostring(st.delivered or 0),
                "dropped=" .. tostring(st.dropped or 0),
                "payload_bytes_total=" .. tostring(st.payloadBytes or 0),
                "mailbox_payload_bytes=" .. tostring(st.mailboxPayloadBytes or 0),
                "mailbox_payload_high_water=" .. tostring(st.mailboxPayloadHighWater or 0),
                "payload_entries_total=" .. tostring(st.payloadEntries or 0),
                "mailbox_payload_entries=" .. tostring(st.mailboxPayloadEntries or 0),
                "mailbox_payload_entries_high_water=" .. tostring(st.mailboxPayloadEntriesHighWater or 0),
                "mailbox_messages=" .. tostring(st.mailboxMessages or 0),
                "mailbox_high_water=" .. tostring(st.mailboxHighWater or 0),
                "wakeup_failures=" .. tostring(st.wakeupFailures or 0),
                "subscriptions=" .. tostring(st.subscriptions or 0),
                "pending_rpc=" .. tostring(st.pendingRpc or 0),
                "rpc_completed=" .. tostring(st.rpcCompleted or 0),
                "rpc_timed_out=" .. tostring(st.rpcTimedOut or 0),
                "rpc_failed=" .. tostring(st.rpcFailed or 0),
                "PID NAME MAILBOX",
            }
            for _, mailbox in ipairs(st.mailboxes or {}) do
                lines[#lines + 1] = string.format("%d %s %d %d %d", mailbox.pid, mailbox.name,
                    mailbox.messages, mailbox.payloadBytes or 0, mailbox.payloadEntries or 0)
            end
            return table.concat(lines, "\n") .. "\n"
        end,
        quotas = function()
            local st = (ctx.getQuotas and ctx.getQuotas()) or {}
            local global = st.global or {}
            local usage, limits = global.usage or {}, global.limits or {}
            local lines = { "NYXOS RESOURCE QUOTAS", "GLOBAL USAGE / LIMIT" }
            local kinds = {}
            for kind in pairs(limits) do kinds[#kinds + 1] = kind end
            table.sort(kinds)
            for _, kind in ipairs(kinds) do
                lines[#lines + 1] = string.format("%s=%s/%s", kind,
                    tostring(usage[kind] or 0), tostring(limits[kind] or 0))
            end
            lines[#lines + 1] = ""
            lines[#lines + 1] = "PID NAME TYPE USAGE LIMIT"
            for _, process in ipairs(st.processes or {}) do
                local quota = process.quota or {}
                for kind, limit in pairs(quota.limits or {}) do
                    lines[#lines + 1] = string.format("%d %s %s %s/%s", process.pid,
                        process.name, kind, tostring((quota.usage or {})[kind] or 0), tostring(limit))
                end
            end
            return table.concat(lines, "\n") .. "\n"
        end,
        metrics = function()
            local st = (ctx.getMetrics and ctx.getMetrics()) or {}
            local cpu = st.cpu or {}
            local states = st.processStates or {}
            local sched = st.scheduler or {}
            local ipcStats = st.ipc or {}
            return table.concat({
                "NYXOS SYSTEM METRICS",
                "version=" .. tostring(st.version or "unknown"),
                "uptime_s=" .. tostring(st.uptime or 0),
                "processes=" .. tostring(st.processCount or 0),
                "ready=" .. tostring(states.ready or 0),
                "running=" .. tostring(states.running or 0),
                "waiting=" .. tostring(states.waiting or 0),
                "stopped=" .. tostring(states.stopped or 0),
                "cpu_ms=" .. tostring(cpu.totalCpuMs or 0),
                "cpu_busy_estimate_pct=" .. tostring(cpu.estimatedBusyPercent or 0),
                "resumes=" .. tostring(cpu.totalResumes or 0),
                "events=" .. tostring(st.totalEvents or 0),
                "ready_queue=" .. tostring(sched.queued or 0),
                "ready_wait_ms_total=" .. tostring(st.totalReadyWaitMs or 0),
                "ready_wait_ms_max=" .. tostring(st.maxReadyWaitMs or 0),
                "ipc_dropped=" .. tostring(ipcStats.dropped or 0),
                "wakeups_dropped=" .. tostring(st.wakeupsDropped or 0),
            }, "\n") .. "\n"
        end,
        locks = function()
            local list = ctx.getLocks()
            if #list == 0 then return "(no active locks)\n" end
            local lines = { "LOCK            OWNER WAITING" }
            for _, lk in ipairs(list) do
                lines[#lines + 1] = string.format("%-15s %-5s %d",
                    lk.name, lk.owner and tostring(lk.owner) or "-", lk.waiting)
            end
            return table.concat(lines, "\n") .. "\n"
        end,
        claims = function()
            local list = ctx.getClaims()
            if #list == 0 then return "(no claimed peripherals)\n" end
            local lines = { "DEVICE          OWNER_PID" }
            for _, c in ipairs(list) do
                lines[#lines + 1] = string.format("%-15s %d", c.device, c.owner)
            end
            return table.concat(lines, "\n") .. "\n"
        end,
        hardware = function()
            local prof, devs = ctx.getHardware()
            local lines = {
                string.format("ID=%d Color=%s Turtle=%s Pocket=%s Emu=%s",
                    prof.id, tostring(prof.isColor), tostring(prof.isTurtle),
                    tostring(prof.isPocket), tostring(prof.isEmulator)),
                "--- Peripherals ---",
            }
            local names = {}
            for name in pairs(devs) do names[#names + 1] = name end
            table.sort(names)
            for _, name in ipairs(names) do
                local d = devs[name]
                lines[#lines + 1] = string.format("%-14s %-14s [%s] (%d methods)",
                    name, d.type, d.category, #d.methods)
            end
            return table.concat(lines, "\n") .. "\n"
        end,
    }
    return {
        exists = function(rel) return rel == "" or files[rel] ~= nil end,
        isDir  = function(rel) return rel == "" end,
        list   = function(rel)
            if rel ~= "" then return nil, "Not a directory" end
            local out = {}
            for k in pairs(files) do out[#out + 1] = k end
            table.sort(out)
            return out
        end,
        open = function(rel, mode)
            mode = mode or "r"
            if mode ~= "r" and mode ~= "rb" then return nil, "procfs is read-only" end
            if not files[rel] then return nil, "Not found" end
            return makeReadHandle(files[rel](), mode == "rb")
        end,
        makeDir = function() return false, "procfs is read-only" end,
        delete  = function() return false, "procfs is read-only" end,
        stats = function() return { kind = "virtual", virtual = true, readOnly = true } end,
    }
end

local function createDevfsDriver()
    return {
        exists = function(rel)
            if rel == "" or rel == "null" or rel == "hw" then return true end
            local devName = rel:match("^hw/(.+)$")
            if devName then
                local _, devs = ctx.getHardware()
                return devs[devName] ~= nil
            end
            return false
        end,
        isDir = function(rel) return rel == "" or rel == "hw" end,
        list = function(rel)
            if rel == "" then return { "hw", "null" } end
            if rel == "hw" then
                local _, devs = ctx.getHardware()
                local out = {}
                for name in pairs(devs) do out[#out + 1] = name end
                table.sort(out)
                return out
            end
            return nil, "Not a directory"
        end,
        open = function(rel, mode)
            mode = mode or "r"
            if not VALID_MODES[mode] then
                return nil, "Unsupported mode: " .. tostring(mode)
            end
            if rel == "null" then
                return {
                    read = function() return nil end,
                    readAll = function() return "" end,
                    readLine = function() return nil end,
                    write = function() end,
                    writeLine = function() end,
                    flush = function() end,
                    close = function() end,
                }
            end
            local devName = rel:match("^hw/(.+)$")
            if devName and (mode == "r" or mode == "rb") then
                local _, devs = ctx.getHardware()
                local d = devs[devName]
                if not d then return nil, "Device not found" end
                local info = "device: " .. d.name .. "\ntype: " .. d.type .. "\ncategory: " .. d.category
                    .. "\nmethods:\n  - " .. table.concat(d.methods, "\n  - ") .. "\n"
                return makeReadHandle(info, mode == "rb")
            end
            return nil, "Cannot open /dev/" .. rel
        end,
        makeDir = function() return false, "devfs is managed by kernel" end,
        delete  = function() return false, "devfs is managed by kernel" end,
        stats = function() return { kind = "virtual", virtual = true, readOnly = false } end,
    }
end

local function sortMounts()
    table.sort(mounts, function(a, b) return #a.path > #b.path end)
end

local function cancelRecoveryTokenInternal(token, reason)
    if type(token) ~= "table" then return 0 end
    token.cancelled = true
    token.cancelReason = type(reason) == "string" and reason:sub(1, 160) or "cancelled"
    local cleared = 0
    for _, mountInfo in ipairs(mounts) do
        if mountInfo.recoveryToken == token then
            mountInfo.recoveryToken = nil
            mountInfo.recoveryOwnerPid = nil
            mountInfo.recoveryOwnerAlive = nil
            cleared = cleared + 1
        end
    end
    return cleared
end

local function pathContains(parent, child)
    if parent == "/" then return child:sub(1, 1) == "/" end
    return child == parent or child:sub(1, #parent + 1) == parent .. "/"
end

local function refreshRecoveryLock(mountInfo)
    if mountInfo.recoveryToken ~= nil and mountInfo.recoveryOwnerPid ~= nil
        and type(mountInfo.recoveryOwnerAlive) == "function" then
        local ok, alive = pcall(mountInfo.recoveryOwnerAlive, mountInfo.recoveryOwnerPid)
        if not ok or alive ~= true then
            cancelRecoveryTokenInternal(mountInfo.recoveryToken, "recovery owner exited")
        end
    end
    return mountInfo.recoveryToken ~= nil
end

local function lookup(absPath)
    for _, m in ipairs(mounts) do
        if m.path == "/" then
            if refreshRecoveryLock(m) then return nil, "", m end
            return m.driver, absPath:sub(2), m
        elseif absPath == m.path then
            if refreshRecoveryLock(m) then return nil, "", m end
            return m.driver, "", m
        elseif absPath:sub(1, #m.path + 1) == m.path .. "/" then
            if refreshRecoveryLock(m) then return nil, "", m end
            return m.driver, absPath:sub(#m.path + 2), m
        end
    end
    return nil, ""
end

local function isMountPoint(absPath)
    for _, m in ipairs(mounts) do
        if m.path == absPath then return true end
    end
    return false
end

local function getChildMounts(absDir)
    local children = {}
    local prefix = (absDir == "/") and "/" or (absDir .. "/")
    for _, m in ipairs(mounts) do
        if m.path ~= "/" and m.path:sub(1, #prefix) == prefix then
            local rest = m.path:sub(#prefix + 1)
            local child = rest:match("^([^/]+)")
            if child and #child > 0 then
                children[child] = true
            end
        end
    end
    return children
end

local function hasChildMounts(absPath)
    return next(getChildMounts(absPath)) ~= nil
end

local function safeExists(absPath)
    local d, r = lookup(absPath)
    if d then
        local ok, res = pcall(d.exists, r)
        if ok and res then return true end
    end
    return hasChildMounts(absPath)
end

local function safeIsDir(absPath)
    local d, r = lookup(absPath)
    if d then
        local ok, res = pcall(d.isDir, r)
        if ok and res then return true end
    end
    return hasChildMounts(absPath)
end

local function validateDriver(driver)
    if type(driver) ~= "table" then
        return false, "Invalid VFS driver: expected table"
    end
    for _, mName in ipairs(REQUIRED_DRIVER_METHODS) do
        if type(driver[mName]) ~= "function" then
            return false, "Invalid VFS driver: missing method '" .. mName .. "'"
        end
    end
    return true
end

local function mountInternal(target, fstype, driver, returnIdentity, expectedMountId)
    if type(target) ~= "string" or #target == 0 then
        return false, "Invalid mount target"
    end
    if type(fstype) ~= "string" or #fstype == 0 then
        return false, "Invalid filesystem type"
    end
    local validDrv, drvErr = validateDriver(driver)
    if not validDrv then
        return false, drvErr
    end

    local norm = resolve(target, "/")
    if coreLocked and CORE_MOUNTS[norm] then
        return false, "Cannot override core mount: " .. norm
    end

    if coreLocked and norm ~= "/" then
        local cur = ""
        for seg in norm:gmatch("[^/]+") do
            cur = cur .. "/" .. seg
            if safeExists(cur) and not safeIsDir(cur) then
                return false, "Mount path conflicts with existing file: " .. cur
            end
        end
    end

    if expectedMountId ~= nil then
        local currentMount
        for i = #mounts, 1, -1 do
            if mounts[i].path == norm then
                currentMount = mounts[i]
                break
            end
        end
        if currentMount and refreshRecoveryLock(currentMount) then
            return false, "Recovery in progress"
        end
        if expectedMountId == false then
            if currentMount then return false, "Mount point occupied" end
        elseif type(expectedMountId) ~= "number" or expectedMountId < 1
            or expectedMountId % 1 ~= 0 or expectedMountId == math.huge then
            return false, "Invalid expected mount identity"
        elseif not currentMount or currentMount.id ~= expectedMountId then
            return false, "Mount ownership changed"
        end
    end

    for _, existingMount in ipairs(mounts) do
        if refreshRecoveryLock(existingMount)
            and (pathContains(existingMount.path, norm) or pathContains(norm, existingMount.path)) then
            if existingMount.recoveryOwnerPid ~= nil then
                cancelRecoveryTokenInternal(existingMount.recoveryToken,
                    "mount topology changed during process recovery")
            else
                return false, "Recovery in progress"
            end
        end
    end
    local mountId = nextMountId
    nextMountId = nextMountId + 1
    local record = { id = mountId, path = norm, fstype = fstype, driver = driver,
        recoveryToken = nil, recoveryOwnerPid = nil, recoveryOwnerAlive = nil }
    for i = #mounts, 1, -1 do
        if mounts[i].path == norm then table.remove(mounts, i) end
    end
    mounts[#mounts + 1] = record
    sortMounts()
    if returnIdentity == true then return true, mountId end
    return true
end

local function mount(target, fstype, driver)
    return mountInternal(target, fstype, driver)
end

local function unmountInternal(target, expectedMountId)
    if type(target) ~= "string" or #target == 0 then
        return false, "Invalid unmount target"
    end
    local norm = resolve(target, "/")
    if CORE_MOUNTS[norm] then
        return false, "Cannot unmount core filesystem: " .. norm
    end
    for _, mountInfo in ipairs(mounts) do
        if refreshRecoveryLock(mountInfo)
            and (pathContains(mountInfo.path, norm) or pathContains(norm, mountInfo.path)) then
            if mountInfo.recoveryOwnerPid ~= nil then
                cancelRecoveryTokenInternal(mountInfo.recoveryToken,
                    "mount topology changed during process recovery")
            else
                return false, "Recovery in progress"
            end
        end
    end
    for i = #mounts, 1, -1 do
        if mounts[i].path == norm then
            if refreshRecoveryLock(mounts[i]) then
                return false, "Recovery in progress"
            end
            if expectedMountId ~= nil and mounts[i].id ~= expectedMountId then
                return false, "Mount ownership changed"
            end
            table.remove(mounts, i)
            return true
        end
    end
    return false, "Mount not found"
end

local function unmount(target)
    return unmountInternal(target)
end

mount("/", "hostfs", createHostDriver("", "/"))
mount("/tmp", "tmpfs", createTmpfsDriver())
mount("/proc", "procfs", createProcfsDriver())
mount("/dev", "devfs", createDevfsDriver())
coreLocked = true

local function copyRecoveryReport(report, seen)
    if type(report) ~= "table" then return report end
    seen = seen or {}
    if seen[report] then return seen[report] end
    local out = {}
    seen[report] = out
    for k, v in pairs(report) do
        out[k] = type(v) == "table" and copyRecoveryReport(v, seen) or v
    end
    return out
end

return {
    resolve = resolve,
    mount = mount,
    unmount = unmount,
    mountHostSubdir = function(target, hostSubdir)
        return mount(target, "diskfs", createHostDriver(hostSubdir, target))
    end,
    mountHostSubdirOwned = function(target, hostSubdir, expectedMountId)
        if expectedMountId ~= false and (type(expectedMountId) ~= "number"
            or expectedMountId < 1 or expectedMountId % 1 ~= 0
            or expectedMountId == math.huge) then
            return false, "Invalid expected mount identity"
        end
        return mountInternal(target, "diskfs", createHostDriver(hostSubdir, target), true, expectedMountId)
    end,
    unmountOwned = function(target, expectedMountId)
        if type(expectedMountId) ~= "number" or expectedMountId < 1
            or expectedMountId % 1 ~= 0 or expectedMountId == math.huge then
            return false, "Invalid expected mount identity"
        end
        return unmountInternal(target, expectedMountId)
    end,
    setRecoveryPending = function(target, expectedMountId, token, ownerPid, isOwnerAlive)
        if type(target) ~= "string" or #target == 0 or type(token) ~= "table" then
            return false, "Invalid recovery lock arguments"
        end
        local wanted = resolve(target, "/")
        for _, mountInfo in ipairs(mounts) do
            if mountInfo.path == wanted then
                if expectedMountId ~= nil and mountInfo.id ~= expectedMountId then
                    return false, "Mount ownership changed"
                end
                if refreshRecoveryLock(mountInfo) and mountInfo.recoveryToken ~= token then
                    return false, "Recovery already in progress"
                end
                mountInfo.recoveryToken = token
                mountInfo.recoveryOwnerPid = ownerPid
                mountInfo.recoveryOwnerAlive = isOwnerAlive
                return true
            end
        end
        return false, "Mount not found"
    end,
    cancelRecovery = function(token, reason)
        return cancelRecoveryTokenInternal(token, reason) > 0
    end,
    recover = function(target, options, control)
        if type(target) == "table" and options == nil then
            options = target
            target = nil
        end
        options = options or {}
        if type(options) ~= "table" or getmetatable(options) ~= nil then
            error("VFS recover options must be a plain table", 2)
        end
        if type(control) ~= "table" or getmetatable(control) ~= nil
            or type(control.token) ~= "table" or type(control.yieldStep) ~= "function"
            or type(control.atomicSection) ~= "function" then
            error("VFS recover requires explicit token, yieldStep and atomicSection controls", 2)
        end
        local token = control.token
        if token.cancelled == true then error("VFS recovery cancelled", 2) end
        local wanted = target and resolve(target, "/") or nil
        local scopePath = nil
        if options.scope ~= nil then
            if type(options.scope) ~= "string" or options.scope == "" then
                error("VFS recovery scope must be a non-empty path", 2)
            end
            if not wanted then error("VFS recovery scope requires an explicit mount target", 2) end
            scopePath = resolve(options.scope, "/")
        end
        local aggregate = {
            scanned = 0, restored = 0, preserved = 0, ambiguous = 0,
            failed = 0, incomplete = false, issues = {}, mounts = {},
        }
        local candidates = {}
        for _, mountInfo in ipairs(mounts) do
            if type(mountInfo.driver.recover) == "function"
                and (wanted == nil or wanted == mountInfo.path) then
                candidates[#candidates + 1] = mountInfo
            end
        end
        local locked = {}
        local function releaseLocks()
            for i = 1, #locked do
                local m = locked[i]
                if m.recoveryToken == token then
                    m.recoveryToken = nil
                    m.recoveryOwnerPid = nil
                    m.recoveryOwnerAlive = nil
                end
            end
        end
        for _, mountInfo in ipairs(candidates) do
            if refreshRecoveryLock(mountInfo) and mountInfo.recoveryToken ~= token then
                aggregate.failed = aggregate.failed + 1
                aggregate.incomplete = true
                aggregate.issues[#aggregate.issues + 1] = {
                    kind = "recovery_busy", path = mountInfo.path,
                    detail = "Another recovery owns this mounted filesystem",
                }
                releaseLocks()
                lastRecovery = copyRecoveryReport(aggregate)
                return copyRecoveryReport(aggregate)
            end
            mountInfo.recoveryToken = token
            mountInfo.recoveryOwnerPid = control.ownerPid
            mountInfo.recoveryOwnerAlive = control.isOwnerAlive
            locked[#locked + 1] = mountInfo
        end
        local function checkpoint()
            if token.cancelled == true then error("VFS recovery cancelled", 0) end
            if control.ownerPid ~= nil and type(control.isOwnerAlive) == "function" then
                local aliveOk, alive = pcall(control.isOwnerAlive, control.ownerPid)
                if not aliveOk or alive ~= true then error("VFS recovery owner is no longer active", 0) end
            end
            control.yieldStep()
            if token.cancelled == true then error("VFS recovery cancelled", 0) end
        end
        local recoveryOk, recoveryErr = pcall(function()
            for _, mountInfo in ipairs(candidates) do
                checkpoint()
                local scopeRel = nil
                if scopePath then
                    local mountPath = mountInfo.path
                    if mountPath == "/" then
                        scopeRel = scopePath == "/" and "" or scopePath:sub(2)
                    elseif scopePath == mountPath then
                        scopeRel = ""
                    elseif scopePath:sub(1, #mountPath + 1) == mountPath .. "/" then
                        scopeRel = scopePath:sub(#mountPath + 2)
                    end
                    if scopeRel ~= nil then
                        for _, otherMount in ipairs(mounts) do
                            local otherPath = otherMount.path
                            local isChildMount = otherPath ~= mountPath
                                and (mountPath == "/" or otherPath:sub(1, #mountPath + 1) == mountPath .. "/")
                            if isChildMount and (scopePath == otherPath
                                or scopePath:sub(1, #otherPath + 1) == otherPath .. "/") then
                                scopeRel = nil
                                break
                            end
                        end
                    end
                    if scopeRel == nil then
                        aggregate.failed = aggregate.failed + 1
                        aggregate.incomplete = true
                        aggregate.issues[#aggregate.issues + 1] = {
                            kind = "invalid_recovery_scope", path = scopePath,
                            detail = "Scope is outside the selected mount or belongs to a nested mount",
                        }
                        break
                    end
                end
                local driverControl = {
                    token = token,
                    batchSize = options.batchSize or 64,
                    ownerPid = control.ownerPid,
                    isOwnerAlive = control.isOwnerAlive,
                    yieldStep = checkpoint,
                    atomicSection = control.atomicSection,
                }
                local ok, result = pcall(mountInfo.driver.recover,
                    options.maxEntries, options.maxDepth, scopeRel, driverControl)
                if not ok or type(result) ~= "table" then
                    aggregate.failed = aggregate.failed + 1
                    aggregate.incomplete = true
                    aggregate.issues[#aggregate.issues + 1] = {
                        kind = "mount_recovery_failed", path = mountInfo.path,
                        detail = tostring(result),
                    }
                else
                    result.path = mountInfo.path
                    if scopePath then result.scope = scopePath end
                    aggregate.mounts[#aggregate.mounts + 1] = result
                    aggregate.scanned = aggregate.scanned + (result.scanned or 0)
                    aggregate.restored = aggregate.restored + (result.restored or 0)
                    aggregate.preserved = aggregate.preserved + (result.preserved or 0)
                    aggregate.ambiguous = aggregate.ambiguous + (result.ambiguous or 0)
                    aggregate.failed = aggregate.failed + (result.failed or 0)
                    aggregate.incomplete = aggregate.incomplete or result.incomplete == true
                    for _, issue in ipairs(result.issues or {}) do
                        if #aggregate.issues < 32 then aggregate.issues[#aggregate.issues + 1] = issue end
                    end
                end
            end
        end)
        if not recoveryOk then
            aggregate.failed = aggregate.failed + 1
            aggregate.incomplete = true
            if #aggregate.issues < 32 then
                aggregate.issues[#aggregate.issues + 1] = {
                    kind = token.cancelled and "recovery_cancelled" or "recovery_interrupted",
                    path = wanted or "/", detail = tostring(recoveryErr),
                }
            end
        end
        if wanted and #aggregate.mounts == 0 and aggregate.failed == 0 then
            aggregate.failed = 1
            aggregate.issues[#aggregate.issues + 1] = {
                kind = "mount_not_recoverable", path = wanted,
                detail = "No recover-capable host filesystem is mounted at this path",
            }
        end
        releaseLocks()
        lastRecovery = copyRecoveryReport(aggregate)
        return copyRecoveryReport(aggregate)
    end,
    recoveryStatus = function()
        for _, mountInfo in ipairs(mounts) do refreshRecoveryLock(mountInfo) end
        return copyRecoveryReport(lastRecovery)
    end,
    mounts = function()
        local out = {}
        for _, m in ipairs(mounts) do
            local item = { id = m.id, path = m.path, fstype = m.fstype,
                recovering = refreshRecoveryLock(m), statsAvailable = false }
            if type(m.driver.stats) == "function" then
                local ok, statsOrErr = pcall(m.driver.stats)
                if ok and type(statsOrErr) == "table" then
                    local stats = {}
                    for key, value in next, statsOrErr do
                        local valueType = type(value)
                        local validValue = valueType == "boolean"
                            or (valueType == "string" and #value <= 128)
                            or (valueType == "number" and value == value
                                and value ~= math.huge and value ~= -math.huge)
                        if type(key) == "string" and #key <= 48 and validValue then
                            stats[key] = value
                        end
                    end
                    item.stats = stats
                    item.statsAvailable = true
                else
                    local errorValue = ok and "Invalid stats result" or statsOrErr
                    local textOk, textValue = pcall(tostring, errorValue)
                    item.statsError = (textOk and textValue or "Driver stats failed"):sub(1, 160)
                end
            end
            out[#out + 1] = item
        end
        return out
    end,
    exists = function(p)
        if type(p) ~= "string" then return false end
        return safeExists(p)
    end,
    isDir = function(p)
        if type(p) ~= "string" then return false end
        return safeIsDir(p)
    end,
    list = function(p)
        if type(p) ~= "string" then return nil, "Invalid path" end
        local d, r = lookup(p)
        if not d then return nil, "Invalid path" end
        local ok, items, err = pcall(d.list, r)
        if not ok then return nil, "VFS driver error: " .. tostring(items) end
        local childMounts = getChildMounts(p)
        if not items then
            if next(childMounts) == nil then
                return nil, err
            end
            items = {}
        end
        if next(childMounts) ~= nil then
            local seen = {}
            local merged = {}
            for _, it in ipairs(items) do
                if not seen[it] then
                    merged[#merged + 1] = it
                    seen[it] = true
                end
            end
            for child in pairs(childMounts) do
                if not seen[child] then
                    merged[#merged + 1] = child
                    seen[child] = true
                end
            end
            table.sort(merged)
            return merged
        end
        return items
    end,
    open = function(p, mode)
        if type(p) ~= "string" then return nil, "Invalid path" end
        if hasChildMounts(p) then return nil, "Is a directory" end
        local d, r = lookup(p)
        if not d then return nil, "Invalid path" end
        local ok, h, err = pcall(d.open, r, mode)
        if not ok then return nil, "VFS driver error: " .. tostring(h) end
        return h, err
    end,
    makeDir = function(p)
        if type(p) ~= "string" then return false, "Invalid path" end
        if isMountPoint(p) or hasChildMounts(p) then return true end
        local d, r = lookup(p)
        if not d then return false, "Invalid path" end
        local ok, res, err = pcall(d.makeDir, r)
        if not ok then return false, "VFS driver error: " .. tostring(res) end
        return res, err
    end,
    delete = function(p)
        if type(p) ~= "string" then return false, "Invalid path" end
        if isMountPoint(p) or hasChildMounts(p) then
            return false, "Cannot delete active mount point"
        end
        local d, r = lookup(p)
        if not d then return false, "Invalid path" end
        local ok, res, err = pcall(d.delete, r)
        if not ok then return false, "VFS driver error: " .. tostring(res) end
        return res, err
    end,
    replace = function(src, dst)
        if type(src) ~= "string" or type(dst) ~= "string" then
            return false, "Invalid path"
        end
        if src == dst then return true end
        if isMountPoint(src) or isMountPoint(dst)
            or hasChildMounts(src) or hasChildMounts(dst) then
            return false, "Cannot replace a mount point or directory"
        end
        local srcDriver, srcRel, srcMount = lookup(src)
        local dstDriver, dstRel, dstMount = lookup(dst)
        if not srcDriver or not dstDriver then return false, "Invalid path" end
        if srcMount ~= dstMount or srcDriver ~= dstDriver then
            return false, "Source and destination must be on the same mounted filesystem"
        end
        if type(srcDriver.replace) ~= "function" then
            return false, "Atomic replace is not supported by this filesystem"
        end
        local ok, res, err = pcall(srcDriver.replace, srcRel, dstRel)
        if not ok then return false, "VFS driver error: " .. tostring(res) end
        return res, err
    end,
}
