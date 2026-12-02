local sys = ...
local me = sys.proc.self()

local function log(s)
    sys.io.writeLine(tostring(s), "e")
end

local function check(id, condition)
    if not condition then log("F" .. id) end
    return condition
end

local function writeFile(path, content)
    local h, err = sys.fs.open(path, "w")
    assert(h, "!")

    local ok, werr = pcall(h.write, content)
    local closeOk = pcall(h.close)

    assert(ok, "!")
    assert(closeOk, "!")
end

local function readFile(path)
    local h, err = sys.fs.open(path, "r")
    assert(h, "!")

    local ok, data = pcall(h.readAll)
    pcall(h.close)

    assert(ok, "!")
    return data
end

local function findMountReport(report, path)
    for _, m in ipairs(report.mounts or {}) do
        if m.path == path then
            return m
        end
    end
    return nil
end

local recoveryMount = "/"

for _, m in ipairs(sys.fs.mounts()) do
    if type(m.path) == "string"
        and m.path:match("^/mnt/[^/]+$")
        and m.fstype == "diskfs" then

        recoveryMount = m.path
        break
    end
end

if recoveryMount == "/" then
    log("!root")
end

local suffix = tostring(me.pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local dir = (recoveryMount == "/" and "" or recoveryMount)
    .. "/nyx-conflict-test-" .. suffix

local dst = dir .. "/target.txt"
local backup = dst .. ".nyx-backup-1"
local marker = backup .. ".nyx-txn"

local failed = false
local createdDir = false

local function cleanupOwnedFixture()
    if not createdDir then
        return true
    end

    if not sys.fs.exists(dir) then
        createdDir = false
        return true
    end
    if not sys.fs.isDir(dir) then
        return false, "test fixture path is no longer a directory"
    end

    -- Only remove entries created by this test. Never recursively delete an
    -- unexpected entry if another process has touched the private fixture.
    local allowed = {
        ["target.txt"] = true,
        ["target.txt.nyx-backup-1"] = true,
        ["target.txt.nyx-backup-1.nyx-txn"] = true,
    }
    local names, listErr = sys.fs.list(dir)
    if type(names) ~= "table" then
        return false, "cannot enumerate test fixture: " .. tostring(listErr)
    end

    for _, name in ipairs(names) do
        if not allowed[name] then
            return false, "unexpected entry left untouched: " .. tostring(name)
        end
        local path = dir .. "/" .. name
        if sys.fs.isDir(path) then
            return false, "unexpected directory left untouched: " .. tostring(name)
        end
        local deleteOK, deleteErr = sys.fs.delete(path)
        if not deleteOK or sys.fs.exists(path) then
            return false, "cannot remove test-owned file " .. path
                .. ": " .. tostring(deleteErr)
        end
    end

    local remaining, remainingErr = sys.fs.list(dir)
    if type(remaining) ~= "table" or #remaining ~= 0 then
        return false, "test fixture is not empty after cleanup: "
            .. tostring(remainingErr or (#(remaining or {}) .. " entries remain"))
    end

    local deleteOK, deleteErr = sys.fs.delete(dir)
    if not deleteOK or sys.fs.exists(dir) then
        return false, "cannot remove test fixture directory: " .. tostring(deleteErr)
    end

    createdDir = false
    return true
end

local executionOK, executionErr = xpcall(function()
    assert(not sys.fs.exists(dir), "test directory already exists: " .. dir)

    local makeOK, makeErr = sys.fs.makeDir(dir)
    assert(makeOK, "cannot create test directory: " .. tostring(makeErr))
    createdDir = true

    writeFile(dst, "LIVE_NEW_DESTINATION")
    writeFile(backup, "ORIGINAL_BACKUP")
    writeFile(marker, "NYXOS-REPLACE-1\n")

    assert(readFile(dst) == "LIVE_NEW_DESTINATION")
    assert(readFile(backup) == "ORIGINAL_BACKUP")
    assert(sys.fs.exists(marker))

    local callOK, report = pcall(sys.fs.recover, recoveryMount, {
        scope = dir, maxEntries = 64, maxDepth = 4,
    })

    assert(callOK, "recovery call failed: " .. tostring(report))
    assert(type(report) == "table", "recovery returned no report")

    local mountReport = findMountReport(report, recoveryMount)
    assert(mountReport, "recovery report omitted target mount")

    log("s=" .. tostring(mountReport.scanned))
    log("p=" .. tostring(mountReport.preserved))
    log("r=" .. tostring(mountReport.restored))
    log("f=" .. tostring(mountReport.failed))
    log("i=" .. tostring(mountReport.incomplete))

    local destinationOK =
        sys.fs.exists(dst)
        and readFile(dst) == "LIVE_NEW_DESTINATION"

    local backupOK =
        sys.fs.exists(backup)
        and readFile(backup) == "ORIGINAL_BACKUP"

    local markerOK = not sys.fs.exists(marker)

    local firstPass =
        destinationOK
        and backupOK
        and markerOK
        and mountReport.preserved >= 1
        and mountReport.incomplete == false

    check(118, destinationOK)
    check(119, backupOK)
    check(120, markerOK)
    check(121, mountReport.preserved >= 1)
    check(123, mountReport.incomplete == false)

    if firstPass then
        local secondOK, secondReport = pcall(sys.fs.recover, recoveryMount, {
            scope = dir, maxEntries = 64, maxDepth = 4,
        })

        assert(secondOK, "second recovery call failed: " .. tostring(secondReport))
        local secondMount = findMountReport(secondReport, recoveryMount)
        assert(secondMount, "second recovery report omitted target mount")

        local secondStable =
            secondMount.incomplete == false
            and secondMount.preserved >= 1
            and sys.fs.exists(dst)
            and readFile(dst) == "LIVE_NEW_DESTINATION"
            and sys.fs.exists(backup)
            and readFile(backup) == "ORIGINAL_BACKUP"
            and not sys.fs.exists(marker)

        check(153, secondStable)
        if not secondStable then failed = true end
    else
        failed = true
        log("!first-pass:" .. dir)
    end
end, function(err)
    return tostring(err)
end)

if not executionOK then
    failed = true
    log("F")
    log("!execution:" .. dir)
    log("E:" .. tostring(executionErr))
end

local cleanupCallOK, cleanupOK, cleanupErr = pcall(cleanupOwnedFixture)
if not cleanupCallOK or cleanupOK ~= true then
    failed = true
    log("F")
    log("!cleanup:" .. dir)
    log("E:" .. tostring(cleanupCallOK and cleanupErr or cleanupOK))
else
    log("cleanup=ok")
end

if createdDir or sys.fs.exists(dir) then
    failed = true
    log("F")
    log("!fixture-remains:" .. dir)
end

if failed then
    sys.proc.exit(1)
else
    sys.proc.exit(0)
end
