-- /boot/storage_mount_manager.lua | Idempotent CC:Tweaked drive mount lifecycle.
-- NYXOS-FILE id=storage_mount_manager kind=factory abi=2 build=nyxos-0.5.23

return function(deps)
    if type(deps) ~= "table" then error("StorageMountManager dependencies must be a table", 2) end

    local peripheral = deps.peripheral
    local vfs = deps.vfs
    local logger = deps.log
    local atomicSection = deps.atomicSection

    if peripheral ~= nil and type(peripheral) ~= "table" then
        error("StorageMountManager peripheral API must be a table or nil", 2)
    end
    if type(vfs) ~= "table" then error("StorageMountManager requires VFS API", 2) end
    if peripheral and (type(peripheral.isPresent) ~= "function"
        or type(peripheral.call) ~= "function") then
        error("StorageMountManager requires peripheral.isPresent and peripheral.call", 2)
    end
    if type(vfs.mountHostSubdirOwned) ~= "function" or type(vfs.unmountOwned) ~= "function"
        or type(vfs.mounts) ~= "function" or type(vfs.recover) ~= "function"
        or type(vfs.setRecoveryPending) ~= "function" or type(vfs.cancelRecovery) ~= "function" then
        error("StorageMountManager requires owned mount/unmount, recovery-lock and recover APIs", 2)
    end
    if type(atomicSection) ~= "function" then
        error("StorageMountManager requires an explicit atomicSection callback", 2)
    end

    local managed = {}
    local recoveryJobs = {}
    local RECOVERY_YIELD = {}
    local inspectMounts

    local function log(level, message)
        if type(logger) == "function" then pcall(logger, level, message) end
    end

    local function removeRecoveryJob(job)
        for i = #recoveryJobs, 1, -1 do
            if recoveryJobs[i] == job then table.remove(recoveryJobs, i) end
        end
        if job.record and job.record.recoveryJob == job then
            job.record.recoveryJob = nil
        end
    end

    local function cancelRecordRecovery(record, reason)
        local job = record and record.recoveryJob
        if not job then return false end
        job.token.cancelled = true
        pcall(vfs.cancelRecovery, job.token, reason or "storage media changed")
        removeRecoveryJob(job)
        return true
    end

    local function queueRecovery(record, options)
        if record.recoveryComplete == true then return true, "already-recovered" end
        if record.recoveryJob then return true, "recovery-pending" end
        local token = { cancelled = false }
        local locked, lockErr = vfs.setRecoveryPending(
            record.target, record.mountId, token)
        if locked ~= true then
            log("WARN", "Cannot lock " .. record.target .. " for recovery: " .. tostring(lockErr))
            return false, "recovery-lock-failed", tostring(lockErr)
        end
        local job = { record = record, token = token, state = "queued" }
        job.co = coroutine.create(function()
            return vfs.recover(record.target, {
                maxEntries = options.maxEntries or 4096,
                maxDepth = options.maxDepth or 24,
                batchSize = options.batchSize or 64,
            }, {
                token = token,
                yieldStep = function()
                    if token.cancelled then error("VFS recovery cancelled", 0) end
                    coroutine.yield(RECOVERY_YIELD)
                    if token.cancelled then error("VFS recovery cancelled", 0) end
                end,
                atomicSection = atomicSection,
            })
        end)
        record.recoveryJob = job
        recoveryJobs[#recoveryJobs + 1] = job
        log("INFO", "Queued incremental recovery for " .. record.target)
        return true, "recovery-pending"
    end

    local function jobMediaStillMatches(job)
        local record = job.record
        if not peripheral then return true end
        local presentOk, present = pcall(peripheral.isPresent, record.peripheralName)
        if not presentOk or present ~= true then return false end
        local pathOk, hostPath = pcall(peripheral.call, record.peripheralName, "getMountPath")
        if not pathOk or hostPath ~= record.hostPath then return false end
        local mounts = inspectMounts()
        local mount = mounts and mounts[record.target]
        return mount ~= nil and mount.id == record.mountId and mount.fstype == "diskfs"
    end

    local function finishRecoveryJob(job, ok, result)
        local record = job.record
        if not ok then
            log("WARN", "Recovery failed on " .. record.target .. ": " .. tostring(result))
            job.token.cancelled = true
            pcall(vfs.cancelRecovery, job.token, "recovery failed")
            record.recoveryComplete = false
        elseif type(result) ~= "table" then
            log("WARN", "Recovery returned an invalid report for " .. record.target)
            job.token.cancelled = true
            pcall(vfs.cancelRecovery, job.token, "invalid recovery report")
            record.recoveryComplete = false
        else
            local restored = tonumber(result.restored)
            local failed = tonumber(result.failed)
            record.recoveryComplete = restored ~= nil and failed == 0
                and result.incomplete == false
            if not record.recoveryComplete then
                log("WARN", string.format(
                    "Recovery on %s: restored=%s failed=%s incomplete=%s",
                    record.target, tostring(restored), tostring(failed), tostring(result.incomplete)))
            elseif restored > 0 then
                log("INFO", "Recovered " .. restored .. " file(s) on " .. record.target)
            end
        end
        removeRecoveryJob(job)
    end

    local function validPeripheralName(name)
        return type(name) == "string" and #name > 0 and #name <= 128
            and name ~= "." and name ~= ".."
            and not name:find("/", 1, true)
            and not name:find("\\", 1, true)
            and not name:find("%c")
    end

    local function targetFor(name)
        return "/mnt/" .. name
    end

    inspectMounts = function()
        local ok, entries = pcall(vfs.mounts)
        if not ok or type(entries) ~= "table" then
            return nil, "Cannot inspect VFS mount table: " .. tostring(entries)
        end

        local byPath = {}
        for _, entry in ipairs(entries) do
            if type(entry) == "table" and type(entry.path) == "string" then
                if type(entry.id) ~= "number" or entry.id < 1
                    or entry.id % 1 ~= 0 or entry.id == math.huge then
                    return nil, "VFS mount entry is missing a stable identity: " .. entry.path
                end
                byPath[entry.path] = { id = entry.id, fstype = entry.fstype }
            end
        end
        return byPath
    end

    local function unmountManaged(name, reason)
        local record = managed[name]
        if not record then return false, "not-managed" end

        local target = record.target
        cancelRecordRecovery(record, reason or "storage unmounted")
        local mounts, inspectErr = inspectMounts()
        if not mounts then return false, "mount-table-unavailable", inspectErr end

        local currentMount = mounts[target]
        if currentMount == nil then
            managed[name] = nil
            return true, "already-absent"
        end
        if currentMount.id ~= record.mountId or currentMount.fstype ~= "diskfs" then
            managed[name] = nil
            return false, "mount-ownership-lost", currentMount.fstype
        end

        local ok, result, err = pcall(vfs.unmountOwned, target, record.mountId)
        if not ok then return false, "unmount-threw", tostring(result) end
        if result ~= true then
            if err == "Mount ownership changed" then
                managed[name] = nil
                return false, "mount-ownership-lost", tostring(err)
            end
            return false, "unmount-failed", tostring(err or result)
        end

        managed[name] = nil
        log("INFO", "Unmounted " .. target .. (reason and (" (" .. reason .. ")") or ""))
        return true, "unmounted"
    end

    local Manager = {}

    function Manager.mount(name, options)
        if not validPeripheralName(name) then return false, "invalid-peripheral-name" end
        if options ~= nil and type(options) ~= "table" then return false, "invalid-options" end
        options = options or {}
        if not peripheral then return false, "peripheral-api-unavailable" end

        local presentOk, present = pcall(peripheral.isPresent, name)
        if not presentOk then return false, "presence-check-failed", tostring(present) end
        if present ~= true then return false, "peripheral-not-present" end

        local pathOk, hostPath = pcall(peripheral.call, name, "getMountPath")
        if not pathOk then return false, "mount-path-query-failed", tostring(hostPath) end
        if type(hostPath) ~= "string" or #hostPath == 0 then
            local cleanupOk, cleanupStatus, cleanupDetail = unmountManaged(name, "media unavailable")
            if not cleanupOk and cleanupStatus ~= "not-managed" then
                return false, "no-media-cleanup-failed", tostring(cleanupDetail or cleanupStatus)
            end
            return false, "no-media"
        end

        local target = targetFor(name)
        local mounts, inspectErr = inspectMounts()
        if not mounts then return false, "mount-table-unavailable", inspectErr end

        local currentMount = mounts[target]
        local previous = managed[name]
        if previous and currentMount == nil then
            managed[name] = nil
            previous = nil
        elseif previous and currentMount
            and (currentMount.id ~= previous.mountId or currentMount.fstype ~= "diskfs") then
            managed[name] = nil
            return false, "mount-ownership-lost", tostring(currentMount.fstype)
        end
        if currentMount ~= nil and not previous then
            return false, "mount-point-occupied", tostring(currentMount.fstype)
        end

        if previous and previous.hostPath == hostPath and currentMount
            and currentMount.id == previous.mountId and currentMount.fstype == "diskfs" then
            if options.recover == true and not previous.recoveryComplete then
                local queued, queueStatus, queueDetail = queueRecovery(previous, options)
                if not queued then return false, queueStatus, queueDetail end
                return true, "unchanged", queueStatus
            end
            return true, "unchanged"
        end

        if previous then cancelRecordRecovery(previous, "storage media identity changed") end
        local expectedMountId = previous and previous.mountId or false
        local mountOk, mounted, mountIdOrErr = pcall(
            vfs.mountHostSubdirOwned, target, hostPath, expectedMountId)
        if not mountOk then
            return false, "mount-threw", tostring(mounted)
        end
        if mounted ~= true then
            if mountIdOrErr == "Mount ownership changed" then
                managed[name] = nil
                return false, "mount-ownership-lost", tostring(mountIdOrErr)
            end
            if mountIdOrErr == "Mount point occupied" then
                return false, "mount-point-occupied", tostring(mountIdOrErr)
            end
            return false, "mount-failed", tostring(mountIdOrErr or mounted)
        end
        if type(mountIdOrErr) ~= "number" or mountIdOrErr < 1
            or mountIdOrErr % 1 ~= 0 or mountIdOrErr == math.huge then
            return false, "mount-identity-unavailable", tostring(mountIdOrErr)
        end

        local record = {
            target = target, hostPath = hostPath, mountId = mountIdOrErr,
            peripheralName = name, recoveryComplete = false,
        }
        managed[name] = record
        log("INFO", "Mounted disk " .. name .. " at " .. target
            .. (options.reason and (" (" .. tostring(options.reason) .. ")") or ""))

        if options.recover == true then
            local queued, queueStatus, queueDetail = queueRecovery(record, options)
            if not queued then return false, queueStatus, queueDetail end
            return true, "mounted", queueStatus
        end

        return true, "mounted"
    end

    function Manager.unmount(name, reason)
        if not validPeripheralName(name) then return false, "invalid-peripheral-name" end
        return unmountManaged(name, reason)
    end

    function Manager.mountExisting(devices)
        if type(devices) ~= "table" then return 0, 0 end
        local names = {}
        for name, device in pairs(devices) do
            if type(device) == "table" and device.category == "storage"
                and validPeripheralName(name) then
                names[#names + 1] = name
            end
        end
        table.sort(names)

        local mounted, skipped = 0, 0
        if not peripheral then return 0, #names end
        for _, name in ipairs(names) do
            local ok, status = Manager.mount(name, { reason = "boot", recover = false })
            if ok then
                if status == "mounted" then mounted = mounted + 1 else skipped = skipped + 1 end
            elseif status == "no-media" or status == "peripheral-not-present" then
                skipped = skipped + 1
            end
        end
        return mounted, skipped
    end

    local mountInternal = Manager.mount
    function Manager.mount(name, options)
        local ok, status, detail = mountInternal(name, options)
        if not ok and status ~= "no-media" and status ~= "peripheral-not-present" then
            log("WARN", "Mount failed for " .. tostring(name) .. ": "
                .. tostring(status) .. (detail and (" (" .. tostring(detail) .. ")") or ""))
        end
        return ok, status, detail
    end

    local unmountInternal = Manager.unmount
    function Manager.unmount(name, reason)
        local ok, status, detail = unmountInternal(name, reason)
        if not ok and status ~= "not-managed" then
            log("WARN", "Unmount failed for " .. tostring(name) .. ": "
                .. tostring(status) .. (detail and (" (" .. tostring(detail) .. ")") or ""))
        end
        return ok, status, detail
    end

    function Manager.stepRecoveries(maxSteps)
        maxSteps = math.max(1, math.min(8, math.floor(tonumber(maxSteps) or 1)))
        local completed = 0
        local index = 1
        while index <= #recoveryJobs and completed < maxSteps do
            local job = recoveryJobs[index]
            if job.token.cancelled or not jobMediaStillMatches(job) then
                job.token.cancelled = true
                pcall(vfs.cancelRecovery, job.token, "storage media detached or replaced")
                log("WARN", "Cancelled recovery for " .. job.record.target .. " because media identity changed")
                removeRecoveryJob(job)
            else
                local resumeResults = table.pack(coroutine.resume(job.co))
                if not resumeResults[1] then
                    finishRecoveryJob(job, false, resumeResults[2])
                elseif coroutine.status(job.co) == "dead" then
                    finishRecoveryJob(job, true, resumeResults[2])
                elseif resumeResults[2] ~= RECOVERY_YIELD then
                    finishRecoveryJob(job, false, "Recovery worker yielded an unexpected value")
                else
                    job.state = "running"
                    index = index + 1
                end
                completed = completed + 1
            end
        end
        return completed, #recoveryJobs > 0
    end

    function Manager.hasPendingRecoveries()
        return #recoveryJobs > 0
    end

    function Manager.cancelRecovery(name, reason)
        if not validPeripheralName(name) then return false end
        return cancelRecordRecovery(managed[name], reason or "cancelled by caller")
    end

    function Manager.markAllRecovered()
        local marked = 0
        for _, record in pairs(managed) do
            record.recoveryComplete = true
            marked = marked + 1
        end
        return marked
    end

    function Manager.isManaged(name)
        return validPeripheralName(name) and managed[name] ~= nil or false
    end

    return Manager
end
