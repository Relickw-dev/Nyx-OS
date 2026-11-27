local sys = ...
local passed = true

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

local function contains(source, fragment)
    return type(source) == "string"
        and source:find(fragment, 1, true) ~= nil
end

local function readFile(path)
    local h, err = sys.fs.open(path, "r")
    assert(h, "!")

    local ok, source = pcall(h.readAll)
    local closeOK, closeResult = pcall(h.close)

    assert(ok, "!")
    assert(closeOK and closeResult ~= false,
        "!")

    return source
end

local function compileSource(path, source)
    local fn, err = load(source, "@" .. path, "t", {})
    return fn, err
end

local function validEntry(config)
    local existsOK, exists = pcall(sys.fs.exists, config.entry)
    local dirOK, isDir = pcall(sys.fs.isDir, config.entry)

    return existsOK and dirOK and exists and not isDir
end

local function nonNegativeNumber(value)
    return type(value) == "number"
        and value >= 0
        and value == value
        and value ~= math.huge
end

local function reject(manager, candidate, fragment)
    local result, err = manager.validate(candidate)

    return result == nil
        and contains(err, fragment), err
end

local runOK, runError = xpcall(function()

    local paths = {
        "/startup.lua",
        "/boot/boot.lua",
        "/boot/kernel.lua",
        "/boot/manifest_manager.lua",
        "/boot/service_policy.lua",
        "/etc/modules.lua",
        "/sys/init.lua",
        "/sys/vfs/init.lua",
    }

    local sources = {}
    local compiled = true

    for _, path in ipairs(paths) do
        local source = readFile(path)
        sources[path] = source

        local fn, err = compileSource(path, source)

        local ok = type(fn) == "function"

        check(85,
            ok, err)

        if not ok then compiled = false end
    end

    assert(compiled,
        "!")

    local stage0 = sources["/startup.lua"]

    check(96,
        contains(stage0,
            'local STAGE1_PATH = "/boot/boot.lua"'))

    check(100,
        contains(stage0,
            "os.startTimer(0.4)"))

    check(104,
        contains(stage0,
            'p1 == f12Code'))

    check(108,
        contains(stage0,
            'host.os.queueEvent("nyxos_tlco_boot")'))

    check(112,
        contains(stage0,
            "local nativeShutdown = os.shutdown"))

    local stage1 = sources["/boot/boot.lua"]

    check(118,
        contains(stage1,
            'local KERNEL_PATH   = "/boot/kernel.lua"')
        or contains(stage1,
            'local KERNEL_PATH = "/boot/kernel.lua"'))

    check(124,
        contains(stage1,
            "PANIC_LOG_MAX_BYTES = 32768"))

    check(128,
        contains(stage1,
            "PANIC_TRACE_MAX_BYTES = 8192"))

    check(132,
        contains(stage1,
            "PANIC_REASON_MAX_BYTES = 2048"))

    check(136,
        contains(stage1,
            'pcall(host.fs.open, PANIC_LOG, "a")')
        and contains(stage1, "pcall(file.write, entry)")
        and contains(stage1, "pcall(file.close)"))

    check(140,
        contains(stage1,
            'kernelPanic("Kernel syntax error", loadErr)'))

    check(144,
        contains(stage1,
            'kernelPanic("Unhandled kernel exception", panicErr)'))

    local kernel = sources["/boot/kernel.lua"]

    check(150,
        contains(kernel,
            "pcall(vfs.recover, { maxEntries = 4096, maxDepth = 24 })"))

    check(154,
        contains(kernel, "recoveryReport.scanned")
        and contains(kernel, "recoveryReport.restored")
        and contains(kernel, "recoveryReport.incomplete"))

    check(159,
        contains(kernel,
            "recoveryStatus = function() return vfs.recoveryStatus() end"))

    local managerEnv = {
        type = type,
        error = error,
        pairs = pairs,
        ipairs = ipairs,
        next = next,
        getmetatable = getmetatable,
        tostring = tostring,
        pcall = pcall,
        math = math,
    }

    local managerChunk = assert(load(
        sources["/boot/manifest_manager.lua"],
        "@/boot/manifest_manager.lua",
        "t",
        managerEnv
    ))

    local managerFactory = managerChunk()
    assert(type(managerFactory) == "function")

    local manager = managerFactory()
    assert(type(manager.validate) == "function")

    local manifestChunk = assert(load(
        sources["/etc/modules.lua"],
        "@/etc/modules.lua",
        "t",
        {}
    ))

    local manifestOK, rawManifest = pcall(manifestChunk)

    assert(manifestOK and type(rawManifest) == "table",
        "!")

    local validated, validationErr =
        manager.validate(rawManifest)

    check(203,
        type(validated) == "table", validationErr)

    assert(type(validated) == "table",
        "!")

    check(209,
        #validated == 6, #validated)

    local expectedNames = {
        "tty",
        "hwmond",
        "shell-tty1",
        "shell-tty2",
        "shell-tty3",
        "shell-tty4",
    }

    local namesOK = #validated == #expectedNames

    for i, expected in ipairs(expectedNames) do
        if not validated[i] or validated[i].name ~= expected then
            namesOK = false
        end
    end

    check(229,
        namesOK)

    check(232,
        validated ~= rawManifest
        and validated[1] ~= rawManifest[1]
        and validated[1].caps ~= rawManifest[1].caps)

    local allEntriesExist = true

    for _, config in ipairs(validated) do
        if not validEntry(config) then
            allEntriesExist = false

        end
    end

    check(246,
        allEntriesExist)

    local policyEnv = {
        type = type,
        error = error,
        pairs = pairs,
        ipairs = ipairs,
        tostring = tostring,
        math = math,
    }

    local policyChunk = assert(load(
        sources["/boot/service_policy.lua"],
        "@/boot/service_policy.lua",
        "t",
        policyEnv
    ))

    local policyFactory = policyChunk()
    local policy = policyFactory()

    local allPoliciesValid = true

    for _, config in ipairs(validated) do
        local ok, settings, err =
            pcall(policy.restartSettings, config)

        if not ok or type(settings) ~= "table" then
            allPoliciesValid = false

        end
    end

    check(280,
        allPoliciesValid)

    check(283,
        reject(manager, {
            { name = "bad", entry = "bin/test.lua" }
        }, "invalid absolute entry path"))

    check(288,
        reject(manager, {
            { name = "bad", entry = "/bin/../etc/modules.lua" }
        }, "invalid absolute entry path"))

    check(293,
        reject(manager, {
            { name = "alpha", entry = "/bin/a.lua" },
            { name = "alpha", entry = "/bin/b.lua" },
        }, "duplicate service name"))

    check(299,
        reject(manager, {
            { name = "supervisor", entry = "/bin/a.lua" }
        }, "reserved by the NyxOS kernel"))

    check(304,
        reject(manager, {
            { name = "custom", entry = "/bin/a.lua",
                provides = "supervisor" }
        }, "reserved provider name"))

    check(310,
        reject(manager, {
            { name = "custom", entry = "/bin/a.lua",
                caps = { root = true } }
        }, "unknown or non-delegable capability"))

    check(316,
        reject(manager, {
            { name = "custom", entry = "/bin/a.lua",
                malicious = true }
        }, "unknown service field"))

    check(322,
        reject(manager, {
            { name = "custom", entry = "/bin/a.lua",
                depends = {
                    [1] = "one",
                    [3] = "three",
                }
            }
        }, "depends must not contain holes"))

    local smallFactory = managerFactory

    local smallManager = smallFactory({
        maxServices = 2,
    })

    local tooMany = {
        { name = "one", entry = "/bin/one.lua" },
        { name = "two", entry = "/bin/two.lua" },
        { name = "three", entry = "/bin/three.lua" },
    }

    check(344,
        reject(smallManager, tooMany,
            "manifest exceeds its entry limit"))

    local entryManager = smallFactory({
        maxEntries = 1,
    })

    check(352,
        reject(entryManager, {
            { name = "test", entry = "/bin/test.lua" }
        }, "manifest entry budget exceeded"))

    local depthManager = smallFactory({
        maxDepth = 2,
    })

    check(361,
        reject(depthManager, {
            {
                name = "test",
                entry = "/bin/test.lua",
                restart_backoff = {
                    initial = 1,
                    maximum = 2,
                },
            }
        }, "maximum nesting depth exceeded"))

    local stringManager = smallFactory({
        maxStringBytes = 3,
    })

    check(377,
        reject(stringManager, {
            { name = "test", entry = "/x" }
        }, "string budget exceeded"))

    local cyclic = {}
    cyclic.self = cyclic

    local cyclicOK, cyclicErr = reject(manager, {
        {
            name = "cyclic",
            entry = "/bin/test.lua",
            args = cyclic,
        }
    }, "cyclic table")

    check(393,
        cyclicOK, cyclicErr)

    local decorated = setmetatable({
        name = "decorated",
        entry = "/bin/test.lua",
    }, {})

    check(401,
        reject(manager, { decorated },
            "must not have metatables"))

    local invalidPrimary = {
        { name = "broken", entry = "../escape.lua" }
    }

    local validRecovery = {
        {
            name = "recovery-shell",
            entry = "/sys/tests/nyx-platform-regression.lua",
            restart = "always",
            priority = "NORMAL",
        }
    }

    local selected, usedRecovery, originalError =
        manager.validateOrFallback(
            invalidPrimary,
            validRecovery,
            nil
        )

    check(425,
        type(selected) == "table"
        and usedRecovery == true
        and #selected == 1
        and selected[1].name == "recovery-shell")

    check(431,
        contains(originalError, "invalid absolute entry path"),
        originalError)

    local noManifest, fallbackUsed, bothErrors =
        manager.validateOrFallback(
            invalidPrimary,
            {
                { name = "broken-fallback", entry = "relative.lua" }
            },
            nil
        )

    check(444,
        noManifest == nil
        and fallbackUsed == false
        and contains(bothErrors, "Recovery manifest is invalid"))

    local recovery = sys.fs.recoveryStatus()

    assert(type(recovery) == "table",
        "!")

    local countersValid =
        nonNegativeNumber(recovery.scanned)
        and nonNegativeNumber(recovery.restored)
        and nonNegativeNumber(recovery.preserved)
        and nonNegativeNumber(recovery.ambiguous)
        and nonNegativeNumber(recovery.failed)
        and type(recovery.incomplete) == "boolean"

    check(462,
        countersValid)

    check(465,
        type(recovery.issues) == "table"
        and type(recovery.mounts) == "table"
        and #recovery.mounts >= 1)

    local mountRecordsValid = true

    for _, mount in ipairs(recovery.mounts or {}) do
        if type(mount.path) ~= "string"
            or not nonNegativeNumber(mount.scanned)
            or not nonNegativeNumber(mount.restored)
            or not nonNegativeNumber(mount.failed) then

            mountRecordsValid = false
        end
    end

    check(482,
        mountRecordsValid)

    local procRecovery = readFile("/proc/recovery")

    check(487,
        contains(procRecovery, "VFS RECOVERY"))

    check(490,
        contains(procRecovery,
            "scanned=" .. tostring(recovery.scanned)))

    check(494,
        contains(procRecovery,
            "restored=" .. tostring(recovery.restored)))

    check(498,
        contains(procRecovery,
            "incomplete=" .. tostring(recovery.incomplete == true)))

end, function(err)
    return tostring(err)
end)

if not runOK then
    log("E:" .. tostring(runError))
    passed = false
end

if runOK and passed then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
