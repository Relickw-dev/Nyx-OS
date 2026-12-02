-- /bin/top.lua | NyxOS Live Process Monitor v0.3.0

local sys = ...
local fmt = sys.lib.require("fmt")
local uiLibrary = sys.lib.require("ui")
local keymapLoaded, keymapLibrary = pcall(sys.lib.require, "keymap")
if not keymapLoaded or type(keymapLibrary) ~= "table" or keymapLibrary.apiVersion ~= 1
    or type(keymapLibrary.create) ~= "function" then
    sys.io.err("top: shared keymap engine unavailable: " .. tostring(keymapLibrary))
    sys.proc.exit(1)
    return
end
local tty = sys.registry.get("tty")
local me = sys.proc.self()
local ttyId = me.tty or 1
local keys = sys.keys or {}
local keymap, keymapErr = keymapLibrary.create(keys, {
    profile = "base",
    contexts = { "browse" },
    bindings = {
        { id = "top.quit.legacy.lower", action = "app.quit", input = "char", value = "q",
            contexts = { "browse" }, repeatPolicy = "repeatable", description = "Quit top", hint = "q" },
        { id = "top.quit.legacy.upper", action = "app.quit", input = "char", value = "Q",
            contexts = { "browse" }, repeatPolicy = "repeatable", description = "Quit top", hint = "Q" },
    },
})
if not keymap then
    sys.io.err("top: keymap initialization failed: " .. tostring(keymapErr))
    sys.proc.exit(1)
    return
end

if not tty then
    sys.io.err("top: TTY service unavailable")
    sys.proc.exit(1)
    return
end

local REFRESH_INTERVAL = 1.0
local enteredAlt = false
local ui = nil
local uiTheme = nil

sys.proc.trap(sys.signals.SIGINT, true)
sys.ipc.subscribe("tty.ready")

local function bindUi()
    if uiLibrary.apiVersion ~= 1 then
        return false, "incompatible shared UI library API: expected version 1"
    end
    local instance, err = uiLibrary.create(tty, ttyId)
    if not instance then return false, err end
    local requiredMethods = { "beginFrame", "drawCommandBar", "drawTable", "getSize", "getTheme" }
    for _, methodName in ipairs(requiredMethods) do
        if type(instance[methodName]) ~= "function" then
            return false, "shared UI API v1 is missing " .. methodName .. "()"
        end
    end
    ui = instance
    uiTheme = ui:getTheme()
    if type(uiTheme) ~= "table" then
        ui = nil
        uiTheme = nil
        return false, "shared UI returned an invalid theme"
    end
    return true
end

local function attachScreen()
    if tty.enterAltScreen then
        enteredAlt = tty.enterAltScreen(ttyId) == true
    else
        enteredAlt = false
    end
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

local function requireUiSuccess(operation, ok, detail)
    if ok ~= true then
        error(operation .. " failed: " .. tostring(detail or "unknown UI error"))
    end
end

local function render()
    if not tty or not ui then return end
    local width, height, sizeErr = ui:getSize()
    if not width or not height then
        error("getSize failed: " .. tostring(sizeErr or "invalid TTY dimensions"))
    end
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

    local frameOK, frameErr = ui:beginFrame("TOP", subtitle)
    requireUiSuccess("beginFrame", frameOK, frameErr)

    local rows = buildProcessRows(processes)
    local drawnRows, drawErr = ui:drawTable(2, PROCESS_COLUMNS, rows, {
        maxRows = math.max(0, height - 2),
        emptyText = "No processes are currently registered.",
        rowStyle = function(source)
            local foreground = source and source.state == "stopped"
                and uiTheme.errorForeground or uiTheme.foreground
            return { fg = foreground, bg = uiTheme.background }
        end,
    })
    if type(drawnRows) ~= "number" or drawnRows < 0 then
        error("drawTable failed: " .. tostring(drawErr or drawnRows or "unknown UI error"))
    end

    local footerOK, footerErr = ui:drawCommandBar(height, {
        {
            id = "quit", action = "app.quit", label = "Quit",
            shortcut = keymap:getHint("app.quit") or "q",
            compactLabel = "Quit", priority = 100,
        },
        {
            id = "refresh-status", label = "Auto refresh 1s", compactLabel = "Refresh 1s",
            static = true, priority = 10,
        },
    })
    requireUiSuccess("drawCommandBar", footerOK, footerErr)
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
                    else
                        local status, action = keymap:resolve(payload, { shiftFallback = true })
                        if status == "matched" and action.id == "app.quit" then
                            break
                        end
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
