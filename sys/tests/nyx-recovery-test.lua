local sys = ...

local function log(message)
    sys.io.writeLine(tostring(message), "e")
end

local function writeFile(path, content)
    local h, err = sys.fs.open(path, "w")
    assert(h, "!")

    local ok, werr = pcall(h.write, content)
    local cok, cerr = pcall(h.close)

    assert(ok, "!")
    assert(cok, "!")
end

local function readFile(path)
    local h, err = sys.fs.open(path, "r")
    assert(h, "!")

    local data = h.readAll()
    h.close()
    return data
end

local pid = sys.proc.self().pid
local token = tostring(pid) .. "-" .. tostring(math.floor(sys.time.uptime() * 1000))
local dir = "/nyx-recovery-test-" .. token

if sys.fs.exists(dir) then
    error("Test directory already exists: " .. dir)
end

local ok, err = sys.fs.makeDir(dir)
assert(ok, "!")

local dst = dir .. "/target.txt"
local src = dir .. "/new-version.tmp"

local backup = dst .. ".nyx-backup-1"
local marker = backup .. ".nyx-txn"

writeFile(dst, "ORIGINAL_BEFORE_CRASH")

writeFile(src, "NEW_VERSION_NOT_INSTALLED")

writeFile(backup, "ORIGINAL_BEFORE_CRASH")

writeFile(marker, "NYXOS-REPLACE-1\n")

assert(sys.fs.delete(dst), "!")

assert(not sys.fs.exists(dst), "!")
assert(sys.fs.exists(backup), "!")
assert(sys.fs.exists(marker), "!")

local recoveryOK, report = pcall(sys.fs.recover, "/", {
    scope = dir, maxEntries = 64, maxDepth = 4, batchSize = 2,
})

assert(recoveryOK, "!")
assert(type(report) == "table", "!")

log("s=" .. tostring(report.scanned))
log("r=" .. tostring(report.restored))
log("p=" .. tostring(report.preserved))
log("a=" .. tostring(report.ambiguous))
log("f=" .. tostring(report.failed))
log("i=" .. tostring(report.incomplete))

local restoredData = nil
if sys.fs.exists(dst) then
    restoredData = readFile(dst)
end

local restored =
    report.restored >= 1
    and restoredData == "ORIGINAL_BEFORE_CRASH"
    and not sys.fs.exists(backup)
    and not sys.fs.exists(marker)
    and sys.fs.exists(src)

if restored then

    local ok2, report2 = pcall(sys.fs.recover, "/", {
        scope = dir, maxEntries = 64, maxDepth = 4, batchSize = 2,
    })

    local idempotent =
        ok2
        and type(report2) == "table"
        and report2.restored == 0
        and report2.failed == 0
        and report2.incomplete == false

    if idempotent then
        
    else
        log("F")
    end

    if idempotent then
        sys.fs.delete(dir)

        sys.proc.exit(0)
    else
        log("!:" .. dir)
        
        sys.proc.exit(1)
    end
else
    log("F")
    log("!:" .. dir)

    for _, issue in ipairs(report.issues or {}) do
        log(tostring(issue.kind) .. " | "
            .. tostring(issue.path) .. " | "
            .. tostring(issue.detail))
    end
end

sys.proc.exit(1)
