local sys = ...
local me = sys.proc.self()
local tag = tostring(me.pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local passed = true
local childPid

local helperPath = "/tmp/nyx16-child-" .. tag .. ".lua"
local reportTopic = "nyx_vfs16_report_" .. tag

local protectedDirs = {
    "/boot",
    "/sys",
    "/etc",
    "/bin",
    "/lib",
}

local createPaths = {}
local deletePaths = {}
local sentinelContents = {}

local traversalPath =
    "/tmp/../../etc/.nyx-vfs16-traversal-" .. tag

local traversalResolved =
    "/etc/.nyx-vfs16-traversal-" .. tag

local allowedTmpPath =
    "/tmp/.nyx-vfs16-allowed-" .. tag

local crossSource =
    "/tmp/.nyx-vfs16-cross-source-" .. tag

local crossDestination =
    "/.nyx-vfs16-cross-destination-" .. tag

local mountProbe =
    "/tmp/.nyx-vfs16-custom-mount-" .. tag

local procProbe =
    "/proc/.nyx-vfs16-directory-" .. tag

local cleanupPaths = {}

local function log(s)
    sys.io.writeLine(tostring(s), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. id .. (detail and (":" .. tostring(detail)) or ""))
        passed = false
    end
    return condition
end

local function writeFile(path, content)
    local h, err = sys.fs.open(path, "w")
    assert(h, "!")

    local ok, writeErr = pcall(h.write, content)
    local closeOK, closeErr = pcall(h.close)

    assert(ok, "!")
    assert(closeOK, "!")
end

local function readFile(path)
    local h, err = sys.fs.open(path, "r")
    assert(h, "!")

    local data = h.readAll()
    h.close()
    return data
end

local function contains(text, fragment)
    return type(text) == "string"
        and text:find(fragment, 1, true) ~= nil
end

local function mountSnapshot()
    local result = {}

    for _, m in ipairs(sys.fs.mounts()) do
        result[m.path] = m.fstype
    end

    return result
end

local function sameMounts(a, b)
    for path, fstype in pairs(a) do
        if b[path] ~= fstype then return false end
    end

    for path, fstype in pairs(b) do
        if a[path] ~= fstype then return false end
    end

    return true
end

local function cleanup()
    local clean = true

    if childPid and sys.proc.isAlive(childPid) then
        pcall(sys.proc.kill, childPid, sys.signals.SIGKILL)
    end

    if childPid then
        pcall(sys.proc.wait, childPid, 2)
    end

    for _, path in ipairs(cleanupPaths) do
        if sys.fs.exists(path) then
            local ok, result = pcall(sys.fs.delete, path)

            if not ok or result ~= true then
                clean = false
                log("!:" .. path)
            end
        end
    end

    return clean
end

local runOK, runError = xpcall(function()

    assert(sys.proc.hasCap(me.pid, "fs_sys"),
        "!")

    assert(not sys.proc.hasCap(me.pid, "root"),
        "!")

    check(139,
        sys.proc.hasCap(me.pid, "fs_sys")
        and not sys.proc.hasCap(me.pid, "root"))

    check(143,
        sys.fs.resolve("/a/b/../c/./d")
            == "/a/c/d")

    check(147,
        sys.fs.resolve("/a/b\\c\\d")
            == "/a/b/c/d")

    check(151,
        sys.fs.resolve("/../../..") == "/")

    check(154,
        sys.fs.resolve(traversalPath)
            == traversalResolved)

    check(158,
        sys.fs.resolve("/tmp/test") == "/tmp/test")

    local hostilePathToStringCalls = 0
    local hostilePath = setmetatable({}, {
        __tostring = function()
            hostilePathToStringCalls = hostilePathToStringCalls + 1
            return allowedTmpPath
        end,
    })
    local hostileResolve, hostileResolveErr =
        sys.fs.resolve(hostilePath)
    check(166,
        hostileResolve == nil
        and type(hostileResolveErr) == "string"
        and hostilePathToStringCalls == 0,
        "non-string path reached VFS or executed __tostring")

    local hostileExists = sys.fs.exists(hostilePath)
    local hostileDirectory = sys.fs.isDir(hostilePath)
    local hostileList, hostileListErr = sys.fs.list(hostilePath)
    check(169,
        hostileExists == false and hostileDirectory == false
        and hostileList == nil and type(hostileListErr) == "string"
        and hostilePathToStringCalls == 0,
        "filesystem path type validation invoked caller metamethods")

    local oversizedPath = string.rep("x", 1025)
    local oversizedResolved, oversizedResolveErr =
        sys.fs.resolve(oversizedPath)
    check(172,
        oversizedResolved == nil and type(oversizedResolveErr) == "string",
        "VFS accepted a path beyond the bounded syscall input limit")

    local recoveryIndexCalls = 0
    local hostileRecoveryOptions = setmetatable({
        maxEntries = 64,
        maxDepth = 4,
    }, {
        __index = function()
            recoveryIndexCalls = recoveryIndexCalls + 1
            error("caller recovery __index must not execute")
        end,
    })
    local recoveryOK = pcall(sys.fs.recover, "/", hostileRecoveryOptions)
    check(175,
        not recoveryOK and recoveryIndexCalls == 0,
        "recovery options reached VFS before being normalized")

    local excessiveRecoveryOK = pcall(sys.fs.recover, "/", {
        maxEntries = 4097, maxDepth = 24,
    })
    check(178,
        not excessiveRecoveryOK,
        "VFS recovery accepted a limit above the syscall safety bound")

    local cwdBefore = sys.proc.getCwd()
    local hostileCwdOK, hostileCwdErr = sys.proc.setCwd(hostilePath)
    check(179,
        hostileCwdOK == false and type(hostileCwdErr) == "string"
        and hostilePathToStringCalls == 0
        and sys.proc.getCwd() == cwdBefore,
        "setCwd accepted a non-string path or invoked __tostring")

    local writeGuardPath = "/tmp/.nyx-vfs16-write-guard-" .. tag
    cleanupPaths[#cleanupPaths + 1] = writeGuardPath
    local writeGuardHandle, writeGuardOpenErr = sys.fs.open(writeGuardPath, "w")
    assert(writeGuardHandle, tostring(writeGuardOpenErr))
    local hostileWriteCalls = 0
    local hostileWriteValue = setmetatable({}, {
        __tostring = function()
            hostileWriteCalls = hostileWriteCalls + 1
            return "unexpected conversion"
        end,
    })
    local writeGuardOK = pcall(writeGuardHandle.write, hostileWriteValue)
    local writeLineGuardOK = true
    if type(writeGuardHandle.writeLine) == "function" then
        writeLineGuardOK = pcall(writeGuardHandle.writeLine, hostileWriteValue)
    end
    local writeGuardCloseOK = pcall(writeGuardHandle.close)
    check(180,
        not writeGuardOK and not writeLineGuardOK
        and writeGuardCloseOK and hostileWriteCalls == 0,
        "VFS handle write invoked caller __tostring inside an atomic section")

    local protectedPaths = {
        "/",
        "/boot/kernel.lua",
        "/sys/init.lua",
        "/etc/modules.json",
        "/bin/edit.lua",
        "/lib/fmt.lua",
        "/startup.lua",
        "/Boot. /evil.lua",
    }

    local classificationOK = true

    for _, path in ipairs(protectedPaths) do
        if not sys.fs.isProtected(path) then
            classificationOK = false
            log("E:" .. path)
        end
    end

    check(181,
        classificationOK)

    check(184,
        not sys.fs.isProtected("/tmp/ok.txt"))

    check(187,
        sys.fs.isProtected(traversalPath))

    for i, root in ipairs(protectedDirs) do

        local createPath =
            root .. "/.nyx-vfs16-create-" .. tag .. "-" .. i

        local deletePath =
            root .. "/.nyx-vfs16-delete-" .. tag .. "-" .. i

        assert(not sys.fs.exists(createPath),
            "!")

        assert(not sys.fs.exists(deletePath),
            "!")

        createPaths[i] = createPath
        deletePaths[i] = deletePath

        sentinelContents[i] =
            "NYX_PROTECTED_SENTINEL_" .. tag .. "_" .. i

        writeFile(deletePath, sentinelContents[i])

        cleanupPaths[#cleanupPaths + 1] = createPath
        cleanupPaths[#cleanupPaths + 1] = deletePath
    end

    cleanupPaths[#cleanupPaths + 1] = traversalResolved
    cleanupPaths[#cleanupPaths + 1] = allowedTmpPath
    cleanupPaths[#cleanupPaths + 1] = helperPath
    cleanupPaths[#cleanupPaths + 1] = crossSource
    cleanupPaths[#cleanupPaths + 1] = crossDestination
    cleanupPaths[#cleanupPaths + 1] = procProbe

    local childSource = [[
        local s, createPaths, deletePaths,
            traversalPath, traversalExpected,
            allowedPath, topic = ...

        local parent = s.proc.self().ppid

        local report = {
            createDenied = {},
            deleteDenied = {},
        }

        local function denied(errorText)
            return type(errorText) == "string"
                and errorText:find(
                    "requires 'fs_sys'", 1, true
                ) ~= nil
        end

        local function checkOpenDenied(path)
            local h, err = s.fs.open(path, "w")

            if h then
                pcall(h.close)
                return false
            end

            return denied(err)
        end

        local function checkDeleteDenied(path)
            local ok, err = s.fs.delete(path)

            return ok == false and denied(err)
        end

        
        for i, path in ipairs(createPaths) do
            report.createDenied[i] = checkOpenDenied(path)
        end

        for i, path in ipairs(deletePaths) do
            report.deleteDenied[i] = checkDeleteDenied(path)
        end

        
        report.traversalDenied =
            checkOpenDenied(traversalPath)

        report.traversalResolved =
            s.fs.resolve(traversalPath) == traversalExpected

        report.traversalProtected =
            s.fs.isProtected(traversalPath)

        
        report.ntfsAliasProtected =
            s.fs.isProtected("/Boot. /evil.lua")

        
        
        local h, err = s.fs.open(allowedPath, "w")

        if h then
            local ok = pcall(h.write, "UNPRIVILEGED_TMP_OK")
            local closeOK = pcall(h.close)

            report.tmpWriteAllowed = ok and closeOK
        else
            report.tmpWriteAllowed = false
            report.tmpWriteError = tostring(err)
        end

        local allOK =
            report.traversalDenied
            and report.traversalResolved
            and report.traversalProtected
            and report.ntfsAliasProtected
            and report.tmpWriteAllowed

        for i = 1, #createPaths do
            allOK = allOK and report.createDenied[i]
            allOK = allOK and report.deleteDenied[i]
        end

        report.ok = allOK

        local sent = s.ipc.send(
            parent, topic, report
        )

        s.proc.exit(sent and allOK and 0 or 1)
    ]]

    writeFile(helperPath, childSource)

    local child, spawnErr = sys.proc.spawn(
        "nyx_vfs16_unprivileged",
        helperPath,
        {
            caps = {},
            args = {
                createPaths,
                deletePaths,
                traversalPath,
                traversalResolved,
                allowedTmpPath,
                reportTopic,
            },
        }
    )

    assert(child, "!")
    childPid = child

    local message = sys.ipc.recv(4, reportTopic)
    local report = message and message.payload or nil

    local childOK, childCode, childError =
        sys.proc.wait(childPid, 4)

    check(344,
        childOK == true and childCode == 0,
        childError)

    assert(type(report) == "table",
        "!")

    local allCreatesDenied = true

    for i = 1, #createPaths do
        if report.createDenied[i] ~= true then
            allCreatesDenied = false
            log("E:" .. createPaths[i])
        end
    end

    check(360,
        allCreatesDenied)

    local allDeletesDenied = true

    for i = 1, #deletePaths do
        if report.deleteDenied[i] ~= true then
            allDeletesDenied = false
            log("E:" .. deletePaths[i])
        end
    end

    check(372,
        allDeletesDenied)

    check(375,
        report.traversalDenied == true)

    check(378,
        report.traversalResolved == true)

    check(381,
        report.traversalProtected == true)

    check(384,
        report.ntfsAliasProtected == true)

    check(387,
        report.tmpWriteAllowed == true,
        report.tmpWriteError)

    local sentinelsIntact = true
    local probesAbsent = true

    for i, path in ipairs(deletePaths) do
        if not sys.fs.exists(path)
            or readFile(path) ~= sentinelContents[i] then
            sentinelsIntact = false
        end
    end

    for _, path in ipairs(createPaths) do
        if sys.fs.exists(path) then
            probesAbsent = false
        end
    end

    check(407,
        sentinelsIntact)

    check(410,
        probesAbsent)

    local mountsBefore = mountSnapshot()

    check(415,
        mountsBefore["/"] == "hostfs")

    check(418,
        mountsBefore["/tmp"] == "tmpfs")

    check(421,
        mountsBefore["/proc"] == "procfs")

    check(424,
        mountsBefore["/dev"] == "devfs")

    local coreDeleteOK = true

    for _, path in ipairs({
        "/", "/tmp", "/proc", "/dev"
    }) do
        local callOK, result = pcall(sys.fs.delete, path)

        if not callOK or result ~= false then
            coreDeleteOK = false
            log("E:" .. path)
        end
    end

    check(440,
        coreDeleteOK)

    local customMountOK, customMountErr =
        pcall(sys.fs.mount, mountProbe, "test", {})

    check(446,
        customMountOK == false
        and tostring(customMountErr):find(
            "missing capability 'root'", 1, true
        ) ~= nil,
        customMountErr)

    local unmountOK, unmountResult =
        pcall(sys.fs.unmount, "/tmp")

    local unmountDenied =
        (not unmountOK
            and contains(tostring(unmountResult),
                "missing capability 'fs_unmount'"))
        or
        (unmountOK and unmountResult == false)

    check(463,
        unmountDenied, unmountResult)

    check(466,
        sameMounts(mountsBefore, mountSnapshot()))

    writeFile(crossSource, "TMPFS_SOURCE_INTACT")
    writeFile(crossDestination, "HOSTFS_DESTINATION_INTACT")

    local replaceOK, replaceErr =
        sys.fs.replace(crossSource, crossDestination)

    check(475,
        replaceOK == false
        and contains(replaceErr,
            "same mounted filesystem"),
        replaceErr)

    check(481,
        sys.fs.exists(crossSource)
        and readFile(crossSource) == "TMPFS_SOURCE_INTACT")

    check(485,
        sys.fs.exists(crossDestination)
        and readFile(crossDestination) == "HOSTFS_DESTINATION_INTACT")

    local procWrite, procWriteErr =
        sys.fs.open("/proc/uptime", "w")

    if procWrite then pcall(procWrite.close) end

    local procMakeDir, procMakeDirErr =
        sys.fs.makeDir(procProbe)

    check(497,
        procWrite == nil,
        procWriteErr)

    check(501,
        procMakeDir == false,
        procMakeDirErr)

    check(505,
        not sys.fs.exists(procProbe))

    local nullWriter, nullWriteErr =
        sys.fs.open("/dev/null", "w")

    local nullWriteOK = false

    if nullWriter then
        nullWriteOK = pcall(
            nullWriter.writeLine, "NYXOS_DISCARD_TEST"
        )
        pcall(nullWriter.close)
    end

    local nullReader = sys.fs.open("/dev/null", "r")
    local nullData

    if nullReader then
        nullData = nullReader.readAll()
        nullReader.close()
    end

    local invalidHandle, invalidErr =
        sys.fs.open("/dev/null", "invalid_mode")

    if invalidHandle then invalidHandle.close() end

    check(533,
        nullWriteOK, nullWriteErr)

    check(536,
        nullData == "")

    check(539,
        invalidHandle == nil,
        invalidErr)

    -- Update modes must pass the syscall whitelist and reach the selected
    -- filesystem driver. TMPFS deliberately reports that it does not implement
    -- update handles; it must not be rejected as an invalid syscall mode.
    local updateModeCases = {
        { mode = "r+", expected = "Unsupported mode: r+", id = 542 },
        { mode = "w+", expected = "Unsupported mode: w+", id = 543 },
        { mode = "r+b", expected = "Unsupported mode: r+b", id = 544 },
        { mode = "w+b", expected = "Unsupported mode: w+b", id = 545 },
    }
    for _, case in ipairs(updateModeCases) do
        local updateHandle, updateErr = sys.fs.open(
            "/tmp/.nyx-update-mode-probe-" .. tag, case.mode)
        if updateHandle then pcall(updateHandle.close) end
        check(case.id,
            updateHandle == nil and contains(updateErr, case.expected),
            case.mode .. " was rejected by the syscall layer or incorrectly accepted by TMPFS")
    end

    local invalidModeCases = {
        { mode = "rb+", id = 546 },
        { mode = "wb+", id = 547 },
        { mode = "a+", id = 548 },
    }
    for _, case in ipairs(invalidModeCases) do
        local invalidHandle, invalidErr = sys.fs.open(
            "/tmp/.nyx-update-mode-probe-" .. tag, case.mode)
        if invalidHandle then pcall(invalidHandle.close) end
        check(case.id,
            invalidHandle == nil and contains(invalidErr, "Unsupported file mode"),
            "non-standard " .. case.mode .. " mode was not rejected by the syscall boundary")
    end

end, function(err)
    return tostring(err)
end)

local cleanupOK = cleanup()

check(549, cleanupOK)

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

if runOK and passed and cleanupOK then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
