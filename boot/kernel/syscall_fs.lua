-- Per-process VFS and filesystem syscall API.
-- NYXOS-FILE id=syscall_fs kind=factory abi=2 build=nyxos-0.5.23
return function(ctx)
    local function dependency(name)
        local value = ctx[name]
        if value == nil then
            error("Missing syscall component dependency: " .. name, 2)
        end
        return value
    end

    local getVFS = dependency("getVFS")
    local isProtectedSystemPath = dependency("isProtectedSystemPath")
    local isReadOnlyMode = dependency("isReadOnlyMode")
    local klog = dependency("klog")
    local loadSharedLib = dependency("loadSharedLib")
    local trackVfsHandle = dependency("trackVfsHandle")
    local yieldProcess = dependency("yieldProcess")
    local isProcessAlive = dependency("isProcessAlive")

    return function(proc, hasCap, requireCap)
        if type(proc) ~= "table" then
            error("Syscall component requires a process record", 2)
        end
        local procReadCaps, procReadCapsErr = loadSharedLib("proc_read_caps")
        if type(procReadCaps) ~= "table" then
            error("Cannot load procfs read capability policy: " .. tostring(procReadCapsErr))
        end

        -- VFS calls are atomic at the syscall boundary, not because the whole
        -- VFS or syscall_fs source file is exempt from the instruction watchdog.
        -- This keeps shared VFS metadata stable while allowing service code and
        -- file-handle reads to remain preemptible.
        local function withVfsAtomicSection(callback)
            local wasDisabled = proc.preemptionDisabled
            proc.preemptionDisabled = true
            local results = table.pack(pcall(callback))
            proc.preemptionDisabled = wasDisabled
            if not results[1] then error(results[2], 0) end
            return table.unpack(results, 2, results.n)
        end

        local mutatingHandleMethods = {
            write = true,
            writeLine = true,
            flush = true,
            close = true,
        }
        -- CC:Tweaked supports update modes from 1.109.0. Keep the binary
        -- suffix terminal: r+b / w+b are valid; rb+ / wb+ are not.
        local VALID_FILE_MODES = {
            r = true, rb = true, w = true, wb = true, a = true, ab = true,
            ["r+"] = true, ["w+"] = true, ["r+b"] = true, ["w+b"] = true,
        }
        local MAX_VFS_PATH_BYTES = 1024

        local function guardVfsHandle(rawHandle)
            if type(rawHandle) ~= "table" then return rawHandle end
            local proxy = {}
            local methods = {}
            setmetatable(proxy, {
                __index = function(_, key)
                    if methods[key] then return methods[key] end
                    local ok, member = pcall(function() return rawHandle[key] end)
                    if not ok then error(member, 2) end
                    if type(member) ~= "function" then return member end

                    local wrapped = function(...)
                        local args = table.pack(...)
                        if args.n > 0 and args[1] == proxy then
                            for i = 1, args.n - 1 do args[i] = args[i + 1] end
                            args[args.n] = nil
                            args.n = args.n - 1
                        end
                        -- VFS drivers may stringify write arguments. Never let a
                        -- process-controlled __tostring metamethod execute while
                        -- the syscall has preemption disabled.
                        if key == "write" then
                            local valueType = type(args[1])
                            if valueType ~= "string" and valueType ~= "number" then
                                error("VFS write expects a string or number", 2)
                            end
                        elseif key == "writeLine" then
                            local valueType = type(args[1])
                            if args.n > 0 and valueType ~= "string" and valueType ~= "number" then
                                error("VFS writeLine expects a string or number", 2)
                            end
                        end
                        local function invoke()
                            return member(table.unpack(args, 1, args.n))
                        end
                        if mutatingHandleMethods[key] then
                            return withVfsAtomicSection(invoke)
                        end
                        return invoke()
                    end
                    methods[key] = wrapped
                    return wrapped
                end,
                __newindex = function() error("VFS file handles are not assignable", 2) end,
                __metatable = false,
            })
            return proxy
        end

        local function validatePathArgument(path, label)
            label = label or "Path"
            if type(path) ~= "string" then
                return nil, label .. " must be a string"
            end
            if #path > MAX_VFS_PATH_BYTES then
                return nil, label .. " exceeds the " .. MAX_VFS_PATH_BYTES .. " byte limit"
            end
            return path
        end

        local function validateRecoveryInteger(value, label, maximum, defaultValue)
            if value == nil then return defaultValue end
            if type(value) ~= "number" or value ~= value
                or value == math.huge or value == -math.huge
                or value % 1 ~= 0 or value < 1 or value > maximum then
                error(label .. " must be an integer from 1 to " .. tostring(maximum), 3)
            end
            return value
        end

        local function normalizeRecoveryArguments(target, options)
            -- Preserve VFS.recover(options) while ensuring no caller-owned table
            -- or metatable reaches VFS while the syscall has preemption disabled.
            if type(target) == "table" and options == nil then
                options = target
                target = nil
            end
            if target ~= nil then
                local validTarget, targetErr = validatePathArgument(
                    target, "VFS recovery target")
                if not validTarget then error(targetErr, 3) end
                target = validTarget
            end
            if options == nil then options = {} end
            if type(options) ~= "table" or getmetatable(options) ~= nil then
                error("VFS recovery options must be a plain table", 3)
            end

            local safeOptions = { maxEntries = 4096, maxDepth = 24, batchSize = 64 }
            for key, value in pairs(options) do
                if key == "scope" then
                    if type(value) ~= "string" or value == "" or #value > 1024 then
                        error("VFS recovery scope must be a non-empty path string of at most 1024 bytes", 3)
                    end
                    safeOptions.scope = value
                elseif key == "maxEntries" then
                    safeOptions.maxEntries = validateRecoveryInteger(value,
                        "VFS recovery maxEntries", 4096, 4096)
                elseif key == "maxDepth" then
                    safeOptions.maxDepth = validateRecoveryInteger(value,
                        "VFS recovery maxDepth", 24, 24)
                elseif key == "batchSize" then
                    safeOptions.batchSize = validateRecoveryInteger(value,
                        "VFS recovery batchSize", 256, 64)
                else
                    error("Unknown VFS recovery option (key type "
                        .. type(key) .. ")", 3)
                end
            end
            return target, safeOptions
        end

        local function canWritePath(resolved, allowRoot)
            if hasCap("fs_sys") then return true end
            if (not allowRoot and resolved == "/") or isProtectedSystemPath(resolved) then
                klog("WARN", "SEC", string.format("PID %d (%s) denied fs write: %s",
                    proc.pid, proc.name, tostring(resolved)))
                return false, "Permission denied: protected system path '" .. resolved .. "' requires 'fs_sys'"
            end
            return true
        end

        local fsApi = {
            resolve = function(p)
                local path, pathErr = validatePathArgument(p, "Path")
                if not path then return nil, pathErr end
                return withVfsAtomicSection(function()
                    return getVFS().resolve(path, proc.cwd)
                end)
            end,
            exists = function(p)
                local path = validatePathArgument(p, "Path")
                if not path then return false end
                return withVfsAtomicSection(function()
                    local vfs = getVFS()
                    return vfs.exists(vfs.resolve(path, proc.cwd))
                end)
            end,
            isDir = function(p)
                local path = validatePathArgument(p, "Path")
                if not path then return false end
                return withVfsAtomicSection(function()
                    local vfs = getVFS()
                    return vfs.isDir(vfs.resolve(path, proc.cwd))
                end)
            end,
            list = function(p)
                if p == nil then p = "." end
                local path, pathErr = validatePathArgument(p, "Path")
                if not path then return nil, pathErr end
                return withVfsAtomicSection(function()
                    local vfs = getVFS()
                    return vfs.list(vfs.resolve(path, proc.cwd))
                end)
            end,
            isProtected = function(p)
                local path, pathErr = validatePathArgument(p, "Path")
                if not path then return false, pathErr end
                return withVfsAtomicSection(function()
                    local vfs = getVFS()
                    local resolved = vfs.resolve(path, proc.cwd)
                    return resolved == "/" or isProtectedSystemPath(resolved)
                end)
            end,
            open = function(p, mode)
                local path, pathErr = validatePathArgument(p, "Path")
                if not path then return nil, pathErr end
                if mode ~= nil and type(mode) ~= "string" then
                    return nil, "File mode must be a string"
                end
                if mode ~= nil and not VALID_FILE_MODES[mode] then
                    return nil, "Unsupported file mode"
                end
                return withVfsAtomicSection(function()
                    local vfs = getVFS()
                    local absPath = vfs.resolve(path, proc.cwd)
                    local m = mode or "r"
                    local required = procReadCaps[absPath]
                    if required and not hasCap(required) then
                        return nil, "Permission denied: reading " .. absPath
                            .. " requires capability '" .. required .. "'"
                    end
                    if not isReadOnlyMode(m) then
                        local allowed, perr = canWritePath(absPath, false)
                        if not allowed then return nil, perr end
                    end
                    local rawHandle, openErr = vfs.open(absPath, m)
                    if not rawHandle then return nil, openErr end
                    -- Open and resource registration are one transition: a process
                    -- must never be preempted while owning an untracked raw handle.
                    local tracked, trackErr = trackVfsHandle(
                        proc, guardVfsHandle(rawHandle), absPath)
                    if not tracked then return nil, trackErr end
                    return tracked
                end)
            end,
            makeDir = function(p)
                local path, pathErr = validatePathArgument(p, "Path")
                if not path then return false, pathErr end
                return withVfsAtomicSection(function()
                    local vfs = getVFS()
                    local resolved = vfs.resolve(path, proc.cwd)
                    local allowed, perr = canWritePath(resolved, true)
                    if not allowed then return false, perr end
                    return vfs.makeDir(resolved)
                end)
            end,
            delete = function(p)
                local path, pathErr = validatePathArgument(p, "Path")
                if not path then return false, pathErr end
                return withVfsAtomicSection(function()
                    local vfs = getVFS()
                    local resolved = vfs.resolve(path, proc.cwd)
                    local allowed, perr = canWritePath(resolved, false)
                    if not allowed then return false, perr end
                    return vfs.delete(resolved)
                end)
            end,
            replace = function(src, dst)
                local sourcePath, sourcePathErr = validatePathArgument(src, "Source path")
                if not sourcePath then return false, sourcePathErr end
                local destinationPath, destinationPathErr = validatePathArgument(dst, "Destination path")
                if not destinationPath then return false, destinationPathErr end
                return withVfsAtomicSection(function()
                    local vfs = getVFS()
                    local srcResolved = vfs.resolve(sourcePath, proc.cwd)
                    local dstResolved = vfs.resolve(destinationPath, proc.cwd)
                    local srcAllowed, srcErr = canWritePath(srcResolved, false)
                    if not srcAllowed then return false, srcErr end
                    local dstAllowed, dstErr = canWritePath(dstResolved, false)
                    if not dstAllowed then return false, dstErr end
                    local ok, result, detail = pcall(vfs.replace, srcResolved, dstResolved)
                    if not ok then
                        return false, "VFS replace error: " .. tostring(result)
                    end
                    return result, detail
                end)
            end,
            mount = function(target, fstype, driver)
                local path, pathErr = validatePathArgument(target, "Mount target")
                if not path then return false, pathErr end
                if type(fstype) ~= "string" or fstype == "" or #fstype > 64 then
                    return false, "Filesystem type must be a non-empty string of at most 64 bytes"
                end
                return withVfsAtomicSection(function()
                    requireCap("root")
                    local vfs = getVFS()
                    local resolved = vfs.resolve(path, proc.cwd)
                    return vfs.mount(resolved, fstype, driver)
                end)
            end,
            unmount = function(target)
                local path, pathErr = validatePathArgument(target, "Unmount target")
                if not path then return false, pathErr end
                return withVfsAtomicSection(function()
                    requireCap("fs_unmount")
                    local vfs = getVFS()
                    local resolved = vfs.resolve(path, proc.cwd)
                    if resolved == "/" or isProtectedSystemPath(resolved) then
                        requireCap("fs_sys")
                    end
                    return vfs.unmount(resolved)
                end)
            end,
            mounts = function()
                return withVfsAtomicSection(function()
                    return getVFS().mounts()
                end)
            end,
            recoveryStatus = function()
                return withVfsAtomicSection(function()
                    return getVFS().recoveryStatus()
                end)
            end,
            recover = function(target, options)
                requireCap("fs_sys")
                local safeTarget, safeOptions = normalizeRecoveryArguments(target, options)
                local token = { cancelled = false }
                return getVFS().recover(safeTarget, safeOptions, {
                    token = token,
                    ownerPid = proc.pid,
                    isOwnerAlive = isProcessAlive,
                    yieldStep = function()
                        if token.cancelled then error("VFS recovery cancelled", 0) end
                        yieldProcess()
                        if token.cancelled then error("VFS recovery cancelled", 0) end
                    end,
                    atomicSection = withVfsAtomicSection,
                })
            end,
        }
        return fsApi
    end
end
