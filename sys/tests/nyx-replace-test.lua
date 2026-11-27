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

    h.write(content)
    h.close()
end

local function readFile(path)
    local h, err = sys.fs.open(path, "r")
    assert(h, "!")

    local data = h.readAll()
    h.close()
    return data
end

local token = tostring(pid) .. "-"
    .. tostring(math.floor(sys.time.uptime() * 1000))

local dir = "/nyx-replace-test-" .. token

assert(not sys.fs.exists(dir), "!")
assert(sys.fs.makeDir(dir), "!")

local dst = dir .. "/target.txt"
local src = dir .. "/staged.tmp"

local backup = dst .. ".nyx-backup-1"
local marker = backup .. ".nyx-txn"

writeFile(dst, "ORIGINAL_VERSION")
writeFile(src, "NEW_VERSION")

local replaceOK, replaceErr = sys.fs.replace(src, dst)

if not replaceOK then
    log("E:" .. tostring(replaceErr))
end

local destinationOK =
    sys.fs.exists(dst)
    and readFile(dst) == "NEW_VERSION"

local sourceConsumed = not sys.fs.exists(src)

local backupCleaned = not sys.fs.exists(backup)
local markerCleaned = not sys.fs.exists(marker)

check(62, replaceOK == true)
check(63, destinationOK)
check(64, sourceConsumed)
check(65, backupCleaned)
check(66, markerCleaned)

local firstPass =
    replaceOK == true
    and destinationOK
    and sourceConsumed
    and backupCleaned
    and markerCleaned

if not firstPass then
    log("!:" .. dir)
    
    sys.proc.exit(1)
    return
end

local missingOK, missingErr =
    sys.fs.replace(dir .. "/does-not-exist.tmp", dst)

local missingSafe =
    missingOK == false
    and sys.fs.exists(dst)
    and readFile(dst) == "NEW_VERSION"

check(90, missingOK == false)
check(91, missingSafe)

local crossSrc = "/tmp/nyx-cross-" .. token .. ".tmp"
local crossDst = dir .. "/cross-target.txt"

writeFile(crossSrc, "TMPFS_SOURCE")
writeFile(crossDst, "HOSTFS_DESTINATION")

local crossOK, crossErr =
    sys.fs.replace(crossSrc, crossDst)

local crossSafe =
    crossOK == false
    and sys.fs.exists(crossSrc)
    and sys.fs.exists(crossDst)
    and readFile(crossSrc) == "TMPFS_SOURCE"
    and readFile(crossDst) == "HOSTFS_DESTINATION"
    and tostring(crossErr):find(
        "same mounted filesystem", 1, true
    ) ~= nil

check(112, crossOK == false)
check(113, crossSafe)

local finalPass =
    firstPass and missingSafe and crossSafe

if finalPass then

    assert(sys.fs.delete(crossSrc))
    assert(sys.fs.delete(dir))

else
    
    log("!:" .. dir)
    sys.proc.exit(1)
end

sys.proc.exit(0)
