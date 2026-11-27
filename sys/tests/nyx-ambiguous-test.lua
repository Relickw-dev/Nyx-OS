local sys = ...
local pid = sys.proc.self().pid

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
    local closeOK = pcall(h.close)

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

local function getMountReport(report, mountPath)
    for _, m in ipairs(report.mounts or {}) do
        if m.path == mountPath then
            return m
        end
    end
end

local function hasAmbiguousIssue(report, token)
    for _, issue in ipairs(report.issues or {}) do
        if issue.kind == "ambiguous_backups"
            and tostring(issue.path):find(token, 1, true) then
            return true
        end
    end
    return false
end

local mountPath = "/"

for _, m in ipairs(sys.fs.mounts()) do
    if m.fstype == "diskfs" then
        mountPath = m.path
        break
    end
end

if mountPath == "/" then
    log("!root")
    log("!backup")
else
    
end

local token = tostring(pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local dir = (mountPath == "/" and "" or mountPath)
    .. "/nyx-ambiguous-" .. token

local dst = dir .. "/target.txt"

local backup1 = dst .. ".nyx-backup-1"
local backup2 = dst .. ".nyx-backup-2"

local marker1 = backup1 .. ".nyx-txn"
local marker2 = backup2 .. ".nyx-txn"

assert(not sys.fs.exists(dir), "!")
assert(sys.fs.makeDir(dir), "!")

writeFile(backup1, "BACKUP_VERSION_ONE")
writeFile(backup2, "BACKUP_VERSION_TWO")

writeFile(marker1, "NYXOS-REPLACE-1\n")
writeFile(marker2, "NYXOS-REPLACE-1\n")

assert(not sys.fs.exists(dst), "!")

local ok, report = pcall(sys.fs.recover, mountPath, { scope = dir, maxEntries = 64, maxDepth = 4 })

assert(ok, "!")
assert(type(report) == "table", "!")

local mr = getMountReport(report, mountPath)

assert(mr, "!")

log("a=" .. tostring(mr.ambiguous))
log("p=" .. tostring(mr.preserved))
log("r=" .. tostring(mr.restored))
log("f=" .. tostring(mr.failed))
log("i=" .. tostring(mr.incomplete))

local backupsOK =
    sys.fs.exists(backup1)
    and sys.fs.exists(backup2)
    and readFile(backup1) == "BACKUP_VERSION_ONE"
    and readFile(backup2) == "BACKUP_VERSION_TWO"

local markersOK =
    sys.fs.exists(marker1)
    and sys.fs.exists(marker2)
    and readFile(marker1) == "NYXOS-REPLACE-1\n"
    and readFile(marker2) == "NYXOS-REPLACE-1\n"

local destinationOK = not sys.fs.exists(dst)

local ambiguityOK =
    mr.ambiguous >= 1
    and hasAmbiguousIssue(report, token)

local preservationOK = mr.preserved >= 2

local completeOK = mr.incomplete == false

check(129, ambiguityOK)
check(130, backupsOK)
check(131, markersOK)
check(132, destinationOK)
check(133, preservationOK)
check(134, completeOK)

local firstPass =
    backupsOK
    and markersOK
    and destinationOK
    and ambiguityOK
    and preservationOK
    and completeOK

if not firstPass then
    log("F")
    log("!:" .. dir)
    sys.proc.exit(1)
    return
end

local ok2, report2 = pcall(sys.fs.recover, mountPath, { scope = dir, maxEntries = 64, maxDepth = 4 })

assert(ok2, "!")

local mr2 = getMountReport(report2, mountPath)

assert(mr2, "!")

local secondPass =
    mr2.ambiguous >= 1
    and mr2.incomplete == false
    and hasAmbiguousIssue(report2, token)
    and sys.fs.exists(backup1)
    and sys.fs.exists(backup2)
    and sys.fs.exists(marker1)
    and sys.fs.exists(marker2)
    and not sys.fs.exists(dst)
    and readFile(backup1) == "BACKUP_VERSION_ONE"
    and readFile(backup2) == "BACKUP_VERSION_TWO"

check(171, secondPass)

if firstPass and secondPass then

    for _, path in ipairs({
        marker1, marker2, backup1, backup2
    }) do
        assert(sys.fs.delete(path), "!")
    end

    assert(sys.fs.delete(dir), "!")
    
else
    
    log("!:" .. dir)
    sys.proc.exit(1)
end

sys.proc.exit(0)
