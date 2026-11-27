-- /bin/top.lua | NyxOS Live Process Monitor v0.3.0
-- Reference application using the shared NyxOS console UI library.

local sys = ...
local fmt = sys.lib.require("fmt")
local uiLibrary = sys.lib.require("ui")
local tty = sys.registry.get("tty")
local me = sys.proc.self()
local ttyId = me.tty or 1

if not tty then
    sys.io.err("top: TTY service unavailable")
    sys.proc.exit(1)
    return
end

local REFRESH_INTERVAL = 1.0
local enteredAlt = false
local ui = nil

sys.proc.trap(sys.signals.SIGINT, true)
sys.ipc.subscribe("tty.ready")

local function bindUi()
    local instance, err = uiLibrary.create(tty, ttyId)
    if not instance then return false, err end
    ui = instance
    return true
end

local function attachScreen()
    if tty.enterAltScreen then
        enteredAlt = tty.enterAltScreen(ttyId) == true
    else
        enteredAlt = false
    end
    if not enteredAlt then tty.clear(ttyId) end
    if ui then ui:setCursorBlink(false) end
end

local function reattachTTY()
    tty = sys.registry.get("tty")
    if not tty then return false, "TTY service unavailable" end
    local ok, err = bindUi()
    if not ok then return false, err end
    attachScreen()
    return true
end

local function buildProcessRows(processes)
    local rows = {}
    for _, process in ipairs(processes) do
        rows[#rows + 1] = {
            pid = process.pid or 0,
            priority = process.prioName or "?",
            state = process.state or "?",
            cpu = process.cpuMs or 0,
            resumes = process.resumes or 0,
            slice = process.maxSliceMs or 0,
            name = process.name or "?",
            fg = process.state == "stopped" and "e" or "0",
        }
    end
    return rows
end

local PROCESS_COLUMNS = {
    { key = "pid", label = "PID", width = 4, minWidth = 3, align = "right", shrinkPriority = 1 },
    { key = "priority", label = "PRI", width = 8, minWidth = 3, shrinkPriority = 3 },
    { key = "state", label = "STATE", width = 8, minWidth = 4, shrinkPriority = 2 },
    { key = "cpu", label = "CPU", width = 7, minWidth = 3, align = "right", shrinkPriority = 1 },
    { key = "resumes", label = "RESUM", width = 6, minWidth = 3, align = "right", shrinkPriority = 4, hidePriority = 2 },
    { key = "slice", label = "MAXms", width = 6, minWidth = 3, align = "right", shrinkPriority = 5, hidePriority = 3 },
    { key = "name", label = "NAME", width = 12, minWidth = 4, flex = 1, shrinkPriority = 6 },
}

local function render()
    if not tty or not ui then return end
    local width, height = ui:getSize()
    width = math.max(1, width)
    height = math.max(1, height)

    local processes = sys.proc.list() or {}
    table.sort(processes, function(a, b)
        local cpuA, cpuB = tonumber(a.cpuMs) or 0, tonumber(b.cpuMs) or 0
        if cpuA ~= cpuB then return cpuA > cpuB end
        return (a.pid or 0) < (b.pid or 0)
    end)

    local locks = sys.lock.list() or {}
    local devices = sys.hal.list() or {}
    local uptime = fmt.duration(sys.time.uptime())
    local subtitle = string.format("UP %s  P:%d  L:%d  HW:%d",
        uptime, #processes, #locks, #devices)

    ui:beginFrame("NYXOS TOP", subtitle)
    local rows = buildProcessRows(processes)
    ui:drawTable(2, PROCESS_COLUMNS, rows, {
        maxRows = math.max(0, height - 2),
        emptyText = "No processes are currently registered.",
        headerStyle = { fg = "4", bg = "f" },
    })
    ui:drawFooter("[q] Exit | Auto refresh: 1.0s")
end

local okBind, bindErr = bindUi()
if not okBind then
    sys.io.err("top: UI initialization failed: " .. tostring(bindErr))
    sys.proc.exit(1)
    return
end
attachScreen()

local okRun, runErr = xpcall(function()
    render()
    local nextRefresh = sys.time.uptime() + REFRESH_INTERVAL

    while true do
        local remaining = nextRefresh - sys.time.uptime()
        if remaining <= 0 then
            render()
            nextRefresh = sys.time.uptime() + REFRESH_INTERVAL
        else
            local message, err = sys.ipc.recv(remaining)
            if message then
                if message.topic == "proc.signal" then
                    break
                elseif message.topic == "tty.ready" then
                    local ok, attachErr = reattachTTY()
                    if not ok then error(attachErr) end
                    render()
                    nextRefresh = sys.time.uptime() + REFRESH_INTERVAL
                elseif message.topic == "tty.input" and type(message.payload) == "table" then
                    local payload = message.payload
                    if payload.ev == "term_resize" then
                        render()
                    elseif payload.ev == "char" and type(payload.p1) == "string"
                        and payload.p1:lower() == "q" then
                        break
                    end
                end
            elseif err == "timeout" then
                render()
                nextRefresh = sys.time.uptime() + REFRESH_INTERVAL
            end
        end
    end
end, function(err)
    return tostring(err)
end)

if tty then
    local restored = enteredAlt and tty.leaveAltScreen
        and tty.leaveAltScreen(ttyId) == true or false
    if not restored then
        tty.clear(ttyId)
        tty.setCursorBlink(ttyId, true)
    end
end

if not okRun then
    sys.io.err("top: fatal error: " .. tostring(runErr))
    sys.proc.exit(1)
end
sys.proc.exit(0)
