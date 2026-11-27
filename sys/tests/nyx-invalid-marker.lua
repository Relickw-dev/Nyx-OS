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

local function getMountReport(report, path)
    for _, m in ipairs(report.mounts or {}) do
        if m.path == path then
            return m
        end
    end
end

local function findInvalidIssue(report, token)
    for _, issue in ipairs(report.issues or {}) do
        if issue.kind == "invalid_transaction_marker"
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
else
    
end

local token = tostring(pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local dir = (mountPath == "/" and "" or mountPath)
    .. "/nyx-invalid-marker-" .. token

local dst = dir .. "/target.txt"
local backup = dst .. ".nyx-backup-1"
local marker = backup .. ".nyx-txn"

assert(not sys.fs.exists(dir), "!")
assert(sys.fs.makeDir(dir), "!")

writeFile(backup, "ORIGINAL_VALID_BACKUP")

writeFile(marker, "NYXOS-REPLACE-9\n")

assert(not sys.fs.exists(dst), "!")

local ok, report = pcall(sys.fs.recover, mountPath, { scope = dir, maxEntries = 64, maxDepth = 4 })

assert(ok, "!")
assert(type(report) == "table", "!")

local mr = getMountReport(report, mountPath)
assert(mr, "!")

log("r=" .. tostring(mr.restored))
log("p=" .. tostring(mr.preserved))
log("a=" .. tostring(mr.ambiguous))
log("f=" .. tostring(mr.failed))
log("i=" .. tostring(mr.incomplete))

local backupOK =
    sys.fs.exists(backup)
    and readFile(backup) == "ORIGINAL_VALID_BACKUP"

local markerOK =
    sys.fs.exists(marker)
    and readFile(marker) == "NYXOS-REPLACE-9\n"

local noRestore = not sys.fs.exists(dst)

local issueOK = findInvalidIssue(mr, token)

local counterOK =
    mr.restored == 0
    and mr.preserved == 1
    and mr.ambiguous == 0
    and mr.failed == 0
    and mr.incomplete == false

local scopeOK = mr.scope == dir and mr.scanned == 2

check(120, backupOK)
check(121, markerOK)
check(122, noRestore)
check(123, issueOK)
check(124, counterOK)
check(125, scopeOK)

local firstPass =
    backupOK
    and markerOK
    and noRestore
    and issueOK
    and counterOK
    and scopeOK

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
    mr2.scope == dir
    and mr2.scanned == 2
    and mr2.restored == 0
    and mr2.preserved == 1
    and mr2.failed == 0
    and mr2.incomplete == false
    and findInvalidIssue(mr2, token)
    and sys.fs.exists(backup)
    and sys.fs.exists(marker)
    and not sys.fs.exists(dst)
    and readFile(backup) == "ORIGINAL_VALID_BACKUP"
    and readFile(marker) == "NYXOS-REPLACE-9\n"

check(163, secondPass)

if firstPass and secondPass then

    assert(sys.fs.delete(marker), "!")
    assert(sys.fs.delete(backup), "!")
    assert(sys.fs.delete(dir), "!")

else
    
    log("!:" .. dir)
    sys.proc.exit(1)
end

sys.proc.exit(0)
