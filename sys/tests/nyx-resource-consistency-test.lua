local sys = ...
local me = sys.proc.self()

local allPassed = true
local filePath = "/tmp/nyx-resource-audit-" .. tostring(me.pid) .. ".tmp"
local fileHandle = nil
local pipeReader, pipeWriter = nil, nil

local function log(message)
    sys.io.writeLine(tostring(message), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. tostring(id) .. (detail and (":" .. tostring(detail)) or ""))
        allPassed = false
    end
    return condition
end

local function collectAudit()
    local ok, report = pcall(sys.monitor.auditResources)
    if not ok then return nil, tostring(report) end
    if type(report) ~= "table" then return nil, "audit returned a non-table result" end
    return report
end

local function auditHealthy(id, phase)
    local report, err = collectAudit()
    if not report then
        check(id, false, phase .. ": " .. tostring(err))
        return false
    end
    local errors = {}
    for _, message in ipairs((report.resources and report.resources.errors) or {}) do
        errors[#errors + 1] = tostring(message)
    end
    for _, message in ipairs((report.quotas and report.quotas.errors) or {}) do
        errors[#errors + 1] = tostring(message)
    end
    local ok = report.ok == true and report.errorCount == 0
        and report.resources and report.resources.ok == true
        and report.quotas and report.quotas.ok == true
    check(id, ok, phase .. (not ok and (": " .. table.concat(errors, " | ")) or ""))
    return ok
end

local function cleanup()
    if pipeWriter then pcall(pipeWriter.close); pipeWriter = nil end
    if pipeReader then pcall(pipeReader.close); pipeReader = nil end
    if fileHandle then pcall(fileHandle.close); fileHandle = nil end
    if sys.fs.exists(filePath) then pcall(sys.fs.delete, filePath) end
end

local runOK, runError = xpcall(function()
    auditHealthy(1701, "baseline")

    local baseQuota = sys.proc.quotaStats()
    local baseResources = sys.proc.resourceStats()
    local baseFileHandles = (baseQuota.usage and baseQuota.usage.file_handles) or 0
    local basePipes = (baseQuota.usage and baseQuota.usage.pipes) or 0
    local basePipeBytes = (baseQuota.usage and baseQuota.usage.pipe_buffer_bytes) or 0
    local baseFileResources = (baseResources.byKind and baseResources.byKind.file_handle) or 0
    local basePipeResources = (baseResources.byKind and baseResources.byKind.pipe_quota) or 0

    local openErr
    fileHandle, openErr = sys.fs.open(filePath, "w")
    check(1702, fileHandle ~= nil, openErr)
    assert(fileHandle, "!")
    fileHandle.write("resource-consistency")
    auditHealthy(1703, "file handle active")

    local pipeErr
    pipeReader, pipeWriter, pipeErr = sys.io.pipe()
    check(1704, pipeReader ~= nil and pipeWriter ~= nil, pipeErr)
    assert(pipeReader and pipeWriter, "!")
    local payload = string.rep("Q", 4096)
    local writeOK, writeErr = pipeWriter.write(payload)
    check(1705, writeOK == true, writeErr)
    auditHealthy(1706, "pipe with live buffer lease")

    pipeWriter.close()
    pipeWriter = nil
    local readData, readErr = pipeReader.readAll()
    check(1707, readData == payload, readErr)
    auditHealthy(1708, "pipe buffer drained")

    pipeReader.close()
    pipeReader = nil
    fileHandle.close()
    fileHandle = nil
    auditHealthy(1709, "file and pipe closed")

    local afterQuota = sys.proc.quotaStats()
    local afterResources = sys.proc.resourceStats()
    check(1710,
        (afterQuota.usage.file_handles or 0) == baseFileHandles
        and (afterQuota.usage.pipes or 0) == basePipes
        and (afterQuota.usage.pipe_buffer_bytes or 0) == basePipeBytes,
        "process quota did not return to baseline")
    check(1711,
        (afterResources.byKind.file_handle or 0) == baseFileResources
        and (afterResources.byKind.pipe_quota or 0) == basePipeResources,
        "resource registry did not return to baseline")

    sys.proc.sleep(0.05)
    auditHealthy(1712, "tracked timer completed")
    local timerQuota = sys.proc.quotaStats()
    local timerResources = sys.proc.resourceStats()
    check(1713,
        (timerQuota.usage.timers or 0) == 0
        and (timerResources.byKind.timer or 0) == 0,
        "completed sleep retained timer quota or resource entry")

    for iteration = 1, 4 do
        local reader, writer = sys.io.pipe()
        assert(reader and writer, "!")
        local text = "cycle-" .. tostring(iteration)
        local ok = writer.write(text)
        writer.close()
        local data = reader.readAll()
        reader.close()
        check(1720 + iteration, ok == true and data == text,
            "pipe stress cycle " .. tostring(iteration) .. " failed")
        auditHealthy(1730 + iteration, "after pipe cycle " .. tostring(iteration))
    end
end, function(err)
    return tostring(err)
end)

cleanup()

if not runOK then
    log("E:" .. tostring(runError))
    allPassed = false
end

auditHealthy(1740, "final cleanup")

if not allPassed then
    sys.proc.exit(1)
end
sys.proc.exit(0)
