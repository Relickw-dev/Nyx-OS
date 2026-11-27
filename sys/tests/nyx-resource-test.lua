local sys = ...
local pid = sys.proc.self().pid

local allPassed = true
local handles = {}
local pipes = {}

local byteReader, byteWriter
local filePath = "/tmp/nyx-resource-" .. tostring(pid) .. ".txt"

local function log(s)
    sys.io.writeLine(tostring(s), "e")
end

local function check(id, condition, detail)
    if not condition then
        log("F" .. id .. (detail and (":" .. tostring(detail)) or ""))
        allPassed = false
    end
    return condition
end

local function usage(kind)
    local q = sys.proc.quotaStats()
    return q.usage[kind] or 0, q.limits[kind] or 0
end

local function resourceCount(kind)
    local r = sys.proc.resourceStats()
    return (r.byKind or {})[kind] or 0
end

local function cleanup()
    for i = #handles, 1, -1 do
        pcall(handles[i].close)
        handles[i] = nil
    end

    for i = #pipes, 1, -1 do
        pcall(pipes[i].writer.close)
        pcall(pipes[i].reader.close)
        pipes[i] = nil
    end

    if byteWriter then
        pcall(byteWriter.close)
        byteWriter = nil
    end

    if byteReader then
        pcall(byteReader.close)
        byteReader = nil
    end

    if sys.fs.exists(filePath) then
        pcall(sys.fs.delete, filePath)
    end
end

local ok, fatal = xpcall(function()

    local h, err = sys.fs.open(filePath, "w")
    assert(h, "!")

    h.write("NYXOS RESOURCE TEST")
    h.close()

    local baseUsage, limit = usage("file_handles")
    local baseResources = resourceCount("file_handle")
    local available = limit - baseUsage

    assert(available > 0, "!")

    for i = 1, available do
        local handle, openErr = sys.fs.open(filePath, "r")

        if not handle then
            log("E:" .. tostring(openErr))
            break
        end

        handles[#handles + 1] = handle
    end

    local filledUsage = usage("file_handles")

    local extra, extraErr = sys.fs.open(filePath, "r")

    local rejected =
        extra == nil
        and type(extraErr) == "string"
        and extraErr:find("Resource quota exceeded", 1, true) ~= nil

    if extra then handles[#handles + 1] = extra end

    check(96,
        #handles == available and filledUsage == limit)

    check(99, rejected, extraErr)

    for i = #handles, 1, -1 do
        handles[i].close()
        handles[i] = nil
    end

    check(106,
        usage("file_handles") == baseUsage)

    check(109,
        resourceCount("file_handle") == baseResources)

    local basePipes, pipeLimit = usage("pipes")
    local basePipeResources = resourceCount("pipe_quota")
    local availablePipes = pipeLimit - basePipes

    assert(availablePipes > 0, "!")

    for i = 1, availablePipes do
        local reader, writer = sys.io.pipe()

        if not reader then
            log("E:" .. tostring(writer))
            break
        end

        pipes[#pipes + 1] = {
            reader = reader,
            writer = writer,
        }
    end

    local currentPipes = usage("pipes")
    local extraReader, extraErr = sys.io.pipe()

    local rejectedPipe =
        extraReader == nil
        and type(extraErr) == "string"
        and extraErr:find(
            "Process quota exceeded for pipes", 1, true
        ) ~= nil

    if extraReader then
        local extraWriter = select(1, extraReader, extraErr)
        
        pcall(extraReader.close)
        if extraWriter then pcall(extraWriter.close) end
    end

    check(149,
        #pipes == availablePipes
        and currentPipes == pipeLimit)

    check(153, rejectedPipe, extraErr)

    for i = #pipes, 1, -1 do
        pcall(pipes[i].writer.close)
        pcall(pipes[i].reader.close)
        pipes[i] = nil
    end

    check(161,
        usage("pipes") == basePipes)

    check(164,
        resourceCount("pipe_quota") == basePipeResources)

    local baseBytes, byteLimit = usage("pipe_buffer_bytes")
    local availableBytes = byteLimit - baseBytes

    assert(availableBytes > 0, "!")

    local targetBytes = math.min(availableBytes, 65536)

    byteReader, byteWriter = sys.io.pipe()
    assert(byteReader and byteWriter, "!")

    local payload = string.rep("X", targetBytes)

    local writeOK, writeErr = byteWriter.write(payload)

    check(181,
        writeOK == true, writeErr)

    local afterWrite = usage("pipe_buffer_bytes")

    check(186,
        afterWrite == baseBytes + targetBytes)

    local overflowOK, overflowErr = byteWriter.write("Z")

    local overflowRejected =
        overflowOK == false
        and type(overflowErr) == "string"

    check(195,
        overflowRejected, overflowErr)

    check(198,
        usage("pipe_buffer_bytes") == afterWrite)

    byteWriter.close()
    byteWriter = nil

    local readOK, received = pcall(byteReader.readAll)

    check(206,
        readOK and type(received) == "string"
        and #received == targetBytes
        and received == payload)

    byteReader.close()
    byteReader = nil

    check(214,
        usage("pipe_buffer_bytes") == baseBytes)

    check(217,
        usage("pipes") == basePipes)

end, function(e)
    return tostring(e)
end)

cleanup()

if not ok then
    log("E:" .. tostring(fatal))
    allPassed = false
end

if allPassed then

else
    
    sys.proc.exit(1)
end

sys.proc.exit(0)
