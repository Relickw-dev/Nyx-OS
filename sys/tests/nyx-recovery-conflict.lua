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
else
    
end

local suffix = tostring(me.pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local dir = (recoveryMount == "/" and "" or recoveryMount)
    .. "/nyx-conflict-test-" .. suffix

local dst = dir .. "/target.txt"
local backup = dst .. ".nyx-backup-1"
local marker = backup .. ".nyx-txn"

assert(not sys.fs.exists(dir), "!")

assert(sys.fs.makeDir(dir), "!")

writeFile(dst, "LIVE_NEW_DESTINATION")

writeFile(backup, "ORIGINAL_BACKUP")

writeFile(marker, "NYXOS-REPLACE-1\n")

assert(readFile(dst) == "LIVE_NEW_DESTINATION")
assert(readFile(backup) == "ORIGINAL_BACKUP")
assert(sys.fs.exists(marker))

local callOK, report = pcall(sys.fs.recover, recoveryMount, { scope = dir, maxEntries = 64, maxDepth = 4 })

assert(callOK, "!")
assert(type(report) == "table", "!")

local mountReport = findMountReport(report, recoveryMount)

assert(mountReport, "!")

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
check(121,
    mountReport.preserved >= 1)
check(123,
    mountReport.incomplete == false)

if not firstPass then
    log("F")
    log("!:" .. dir)
    sys.proc.exit(1)
    return
end

local secondOK, secondReport =
    pcall(sys.fs.recover, recoveryMount, { scope = dir, maxEntries = 64, maxDepth = 4 })

assert(secondOK,
    "!")

local secondMount =
    findMountReport(secondReport, recoveryMount)

assert(secondMount, "!")

local secondStable =
    secondMount.incomplete == false
    and secondMount.preserved >= 1
    and sys.fs.exists(dst)
    and readFile(dst) == "LIVE_NEW_DESTINATION"
    and sys.fs.exists(backup)
    and readFile(backup) == "ORIGINAL_BACKUP"
    and not sys.fs.exists(marker)

check(153,
    secondStable)

if firstPass and secondStable then

else
    
    sys.proc.exit(1)
end

log("!:" .. dir)
sys.proc.exit(0)
