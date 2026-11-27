-- /sys/modules/hwmon/init.lua | Peripheral Health Monitor v0.5.0
-- Tracks HAL inventory, ownership, bounded history, and safe HAL probes.
-- Device access remains inside the kernel HAL; this service only consumes
-- its read-only inventory and the narrowly scoped hw_diag syscall.

local sys = ...
local SERVICE_NAME = "hwmon"
local REFRESH_INTERVAL = 5
local MAX_DEVICES = 64
local MAX_PROBES_PER_CYCLE = 16
local MAX_HISTORY = 64

local devices = {}
local history = {}
local initialized = false
local running = true
local inventoryCount = 0
local inventoryTruncated = false
local inventoryTruncatedPreviously = false
local previousMedia = {}
local lastError = nil
local probeCursor = 1

local function uptime()
    local ok, value = pcall(sys.time.uptime)
    if ok and type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge and value >= 0 then
        return value
    end
    return 0
end

local function cleanText(value, maxLength)
    local ok, text = pcall(tostring, value)
    if not ok or type(text) ~= "string" then text = "unknown" end
    text = text:gsub("[%c]", " ")
    return text:sub(1, maxLength or 160)
end

local function record(kind, name, detail)
    history[#history + 1] = {
        at = uptime(),
        kind = cleanText(kind, 32),
        name = cleanText(name or "-", 64),
        detail = detail ~= nil and cleanText(detail, 160) or "",
    }
    if #history > MAX_HISTORY then table.remove(history, 1) end
end

local function sortedDeviceNames(source)
    local names = {}
    for name in pairs(source) do names[#names + 1] = name end
    table.sort(names)
    return names
end

local function processNames()
    local names, states = {}, {}
    if not sys.monitor or type(sys.monitor.snapshot) ~= "function" then
        return names, states
    end
    local ok, snapshot = pcall(sys.monitor.snapshot)
    if not ok or type(snapshot) ~= "table" or type(snapshot.processes) ~= "table" then
        return names, states
    end
    for _, process in ipairs(snapshot.processes) do
        if type(process) == "table" and type(process.pid) == "number" then
            names[process.pid] = cleanText(process.name or "?", 32)
            states[process.pid] = cleanText(process.state or "?", 16)
        end
    end
    return names, states
end

local function updateInventory()
    if not sys.hal or type(sys.hal.list) ~= "function" then
        lastError = "HAL inventory API unavailable"
        return false
    end

    local listOk, list = pcall(sys.hal.list)
    if not listOk or type(list) ~= "table" then
        lastError = cleanText(list, 160)
        return false
    end

    local names, states = processNames()
    local nextDevices = {}
    inventoryCount = #list
    inventoryTruncated = inventoryCount > MAX_DEVICES

    -- Keep already tracked devices in the selected set before admitting new
    -- names. HAL inventory is sorted, so selecting its first N entries on
    -- every scan would otherwise make a newly attached low-sorting name evict
    -- the previous last entry and create false detach/attach history.
    local availableByName, availableOrder = {}, {}
    for _, device in ipairs(list) do
        if type(device) == "table" and type(device.name) == "string"
            and device.name ~= "" and #device.name <= 64
            and availableByName[device.name] == nil then
            availableByName[device.name] = device
            availableOrder[#availableOrder + 1] = device.name
        end
    end

    local selectedNames, selected = {}, {}
    local function selectName(name)
        if #selectedNames >= MAX_DEVICES or selected[name] or not availableByName[name] then return end
        selected[name] = true
        selectedNames[#selectedNames + 1] = name
    end
    for _, name in ipairs(sortedDeviceNames(devices)) do selectName(name) end
    for _, name in ipairs(availableOrder) do selectName(name) end

    for _, name in ipairs(selectedNames) do
        local device = availableByName[name]
        local previous = devices[name]
        local row = previous or {
            name = name,
            health = "pending",
            probeStatus = "pending",
        }
        local previousOwner = previous and previous.owner or nil
        local owner = type(device.owner) == "number" and device.owner or nil

        row.name = name
        row.type = cleanText(device.type or "unknown", 64)
        row.category = cleanText(device.category or "peripheral", 48)
        row.methodsCount = type(device.methods) == "table" and #device.methods or 0
        row.owner = owner
        row.ownerName = owner and (names[owner] or ("PID " .. tostring(owner))) or nil
        row.ownerState = owner and states[owner] or nil

        if owner ~= previousOwner then
            if owner ~= nil then
                if previous ~= nil and initialized then
                    record("claimed", name, "claimed by " .. tostring(row.ownerName))
                end
                row.health = "claimed"
                row.probeStatus = "claimed"
                row.lastError = nil
                row.reason = "Active probe skipped while another process owns the claim"
                previousMedia[name] = nil
            elseif previousOwner ~= nil then
                if initialized then record("released", name, "claim released") end
                row.health = "pending"
                row.probeStatus = "pending"
                row.probe = nil
                row.lastError = nil
                row.reason = nil
                row.mediaPresent = nil
                row.wireless = nil
                row.width = nil
                row.height = nil
                previousMedia[name] = nil
            end
        elseif owner ~= nil then
            -- A service may start after a process has already claimed a
            -- device. Reflect that ownership immediately, even when the
            -- first diagnostic batch has not reached this row yet.
            row.health = "claimed"
            row.probeStatus = "claimed"
        end

        if not previous and initialized then
            record("attached", name, row.type .. " / " .. row.category)
        end
        nextDevices[name] = row
    end

    if initialized then
        for name, previous in pairs(devices) do
            if nextDevices[name] == nil then
                record("detached", name, tostring(previous.type or "unknown") .. " detached")
                previousMedia[name] = nil
            end
        end
    end

    if inventoryTruncated ~= (inventoryTruncatedPreviously or false) then
        record(inventoryTruncated and "inventory-truncated" or "inventory-restored",
            "HAL", inventoryTruncated and (tostring(inventoryCount - MAX_DEVICES) .. " device(s) not tracked")
                or "all devices are tracked")
    end
    inventoryTruncatedPreviously = inventoryTruncated
    devices = nextDevices
    initialized = true
    lastError = nil
    return true
end

local function applyProbe(name)
    local row = devices[name]
    if not row then return false end

    if row.owner ~= nil then
        row.health = "claimed"
        row.probeStatus = "claimed"
        return true
    end
    if not sys.hal or type(sys.hal.diagnose) ~= "function" then
        row.health = "unavailable"
        row.probeStatus = "unavailable"
        row.lastError = "HAL diagnostics API unavailable"
        return false
    end

    local previousStatus = row.probeStatus
    local callOk, diagnosis, diagnosisErr = pcall(sys.hal.diagnose, name)
    if not callOk then
        diagnosis = { status = "degraded", error = cleanText(diagnosis, 160) }
    elseif type(diagnosis) ~= "table" then
        diagnosis = { status = "degraded", error = cleanText(diagnosisErr or "Invalid HAL diagnostic result", 160) }
    end

    local status = diagnosis.status
    row.probeStatus = cleanText(status or "unknown", 24)
    row.probe = type(diagnosis.probe) == "string" and diagnosis.probe or nil
    row.lastChecked = type(diagnosis.checkedAt) == "number" and diagnosis.checkedAt or uptime()
    row.lastError = type(diagnosis.error) == "string" and cleanText(diagnosis.error, 160) or nil
    row.reason = type(diagnosis.reason) == "string" and cleanText(diagnosis.reason, 120) or nil
    row.mediaPresent = nil
    if type(diagnosis.mediaPresent) == "boolean" then row.mediaPresent = diagnosis.mediaPresent end
    row.wireless = nil
    if type(diagnosis.wireless) == "boolean" then row.wireless = diagnosis.wireless end
    row.width = type(diagnosis.width) == "number" and diagnosis.width or nil
    row.height = type(diagnosis.height) == "number" and diagnosis.height or nil

    if status == "healthy" then
        row.health = "healthy"
    elseif status == "claimed" then
        row.health = "claimed"
        if type(diagnosis.owner) == "number" then row.owner = diagnosis.owner end
    elseif status == "unprobed" or status == "unsupported" then
        row.health = "unprobed"
    elseif status == "detached" then
        row.health = "pending"
    else
        row.health = "degraded"
    end

    if status == "degraded" and previousStatus ~= "degraded" then
        record("probe-failed", name, row.lastError or "Read-only peripheral probe failed")
    elseif status == "healthy" and previousStatus == "degraded" then
        record("probe-recovered", name, "read-only probe responded again")
    end

    if type(row.mediaPresent) == "boolean" and type(previousMedia[name]) == "boolean"
        and row.mediaPresent ~= previousMedia[name] then
        record(row.mediaPresent and "media-inserted" or "media-ejected", name,
            row.mediaPresent and "drive media inserted" or "drive media removed")
    end
    if type(row.mediaPresent) == "boolean" then
        previousMedia[name] = row.mediaPresent
    else
        previousMedia[name] = nil
    end
    return true
end

local function probeBatch()
    local names = sortedDeviceNames(devices)
    if #names == 0 then probeCursor = 1; return end
    if probeCursor > #names then probeCursor = 1 end

    local count = math.min(MAX_PROBES_PER_CYCLE, #names)
    for _ = 1, count do
        if probeCursor > #names then probeCursor = 1 end
        local name = names[probeCursor]
        probeCursor = probeCursor + 1
        applyProbe(name)
    end
end

local function copyDevice(device)
    local out = {}
    for key, value in pairs(device) do
        if type(value) == "string" or type(value) == "number" or type(value) == "boolean" then
            out[key] = value
        end
    end
    return out
end

local function snapshot()
    local names = sortedDeviceNames(devices)
    local out = {
        updatedAt = uptime(),
        deviceCount = inventoryCount,
        trackedCount = #names,
        truncated = inventoryTruncated,
        lastError = lastError,
        summary = { healthy = 0, degraded = 0, claimed = 0, unprobed = 0, pending = 0, unavailable = 0 },
        devices = {},
    }
    for _, name in ipairs(names) do
        local device = devices[name]
        local health = device.health or "pending"
        out.summary[health] = (out.summary[health] or 0) + 1
        out.devices[#out.devices + 1] = copyDevice(device)
    end
    return out
end

local function getHistory(limit)
    if limit == nil then limit = 32 end
    if type(limit) ~= "number" or limit ~= limit or limit == math.huge
        or limit == -math.huge or limit < 1 then
        return nil, "History limit must be a positive finite number"
    end
    limit = math.max(1, math.min(MAX_HISTORY, math.floor(limit)))
    local out = {}
    local first = math.max(1, #history - limit + 1)
    for index = #history, first, -1 do
        local item = history[index]
        out[#out + 1] = {
            at = item.at,
            kind = item.kind,
            name = item.name,
            detail = item.detail,
        }
    end
    return out
end

local api = {
    snapshot = snapshot,
    history = getHistory,
}

for _, topic in ipairs({ "hal.attached", "hal.detached", "hal.claimed", "hal.released", "proc.signal" }) do
    local subscribed, subscribeErr = sys.ipc.subscribe(topic)
    if not subscribed then
        error("hwmon cannot subscribe to " .. topic .. ": " .. tostring(subscribeErr))
    end
end

if sys.signals and sys.signals.SIGTERM then sys.proc.trap(sys.signals.SIGTERM, true) end
if sys.signals and sys.signals.SIGINT then sys.proc.trap(sys.signals.SIGINT, true) end

local registered, registerErr = sys.registry.register(SERVICE_NAME, api)
if not registered then error("hwmon registry registration failed: " .. tostring(registerErr)) end

updateInventory()
probeBatch()
local nextProbeAt = uptime() + REFRESH_INTERVAL

while running do
    local remaining = math.max(0, nextProbeAt - uptime())
    local message, receiveErr = sys.ipc.recv(remaining)
    if message then
        if message.topic == "proc.signal" then
            local signal = message.payload and message.payload.signal
            if signal == sys.signals.SIGTERM or signal == sys.signals.SIGINT then
                running = false
            end
        elseif message.topic == "hal.attached" or message.topic == "hal.detached"
            or message.topic == "hal.claimed" or message.topic == "hal.released" then
            updateInventory()
        end
    elseif receiveErr == "timeout" then
        updateInventory()
        probeBatch()
        nextProbeAt = uptime() + REFRESH_INTERVAL
    elseif receiveErr ~= nil then
        lastError = cleanText(receiveErr, 160)
        if sys.log and sys.log.warn then sys.log.warn("HWMON", lastError) end
    end

    if running and uptime() >= nextProbeAt then
        updateInventory()
        probeBatch()
        nextProbeAt = uptime() + REFRESH_INTERVAL
    end
end

sys.registry.unregister(SERVICE_NAME)
sys.proc.exit(0)
