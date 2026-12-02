-- /bin/nyx-debug.lua

local sys = ...
local me = sys.proc.self()
local ttyId = me.tty or 1
local keymapLoaded, keymapLibrary = pcall(sys.lib.require, "keymap")
if not keymapLoaded or type(keymapLibrary) ~= "table" or keymapLibrary.apiVersion ~= 1
    or type(keymapLibrary.create) ~= "function" then
    sys.io.err("nyx-debug: shared keymap engine unavailable: " .. tostring(keymapLibrary))
    sys.proc.exit(1)
    return
end
local keys = sys.keys or {}
local keymap, keymapErr = keymapLibrary.create(keys, {
    profile = "diagnostic",
    contexts = { "browse" },
    bindings = {
        { id = "diagnostic.quit.legacy.lower", action = "app.quit", input = "char", value = "q",
            contexts = { "browse" }, repeatPolicy = "repeatable", description = "Cancel diagnostics", hint = "q" },
        { id = "diagnostic.quit.legacy.upper", action = "app.quit", input = "char", value = "Q",
            contexts = { "browse" }, repeatPolicy = "repeatable", description = "Cancel diagnostics", hint = "Q" },
    },
})
if not keymap then
    sys.io.err("nyx-debug: keymap initialization failed: " .. tostring(keymapErr))
    sys.proc.exit(1)
    return
end

local EXIT_PASS = 0
local EXIT_FAIL = 1
local EXIT_SKIP = 77
local EXIT_CANCELLED = 130

local SIGINT = sys.signals.SIGINT
local SIGTERM = sys.signals.SIGTERM
local MAX_TRANSCRIPT_BYTES = 245760
local MAX_RECENT_LINES = 5
local MAX_RECENT_LINE_BYTES = 180

local suite = {
    { id = "boot-integrity", path = "/sys/tests/nyx-boot-integrity.lua", timeout = 45, monitorRead = true },
    { id = "build-manifest", path = "/sys/tests/nyx-build-manifest-test.lua", timeout = 45, monitorRead = true },
    { id = "commandbar", path = "/sys/tests/nyx-commandbar-test.lua", timeout = 30 },
    { id = "keymap", path = "/sys/tests/nyx-keymap-test.lua", timeout = 30 },
    { id = "keymap-apps", path = "/sys/tests/nyx-keymap-apps-test.lua", timeout = 30 },
    { id = "tty-input", path = "/sys/tests/nyx-tty-input-test.lua", timeout = 30 },
    { id = "shell-commands", path = "/sys/tests/nyx-shell-command-test.lua", timeout = 45 },
    { id = "man-ui", path = "/sys/tests/nyx-man-ui-test.lua", timeout = 45 },
    { id = "dependency", path = "/sys/tests/nyx-dependency-test.lua", timeout = 60 },
    { id = "ipc", path = "/sys/tests/nyx-ipc-test.lua", timeout = 90 },
    { id = "ipc-lifecycle", path = "/sys/tests/nyx-ipc-lifecycle-test.lua", timeout = 90, signal = true, procInspect = true, monitorRead = true },
    { id = "fault-isolation", path = "/sys/tests/nyx-fault-test.lua", timeout = 60, procInspect = true, monitorRead = true },
    { id = "scheduler", path = "/sys/tests/nyx-scheduler-test.lua", timeout = 90, procInspect = true, monitorRead = true },
    { id = "watchdog", path = "/sys/tests/nyx-watchdog-test.lua", timeout = 90 },
    { id = "ambiguous-recovery", path = "/sys/tests/nyx-ambiguous-test.lua", timeout = 90, fsSys = true },
    { id = "invalid-marker", path = "/sys/tests/nyx-invalid-marker.lua", timeout = 90, fsSys = true },
    { id = "recovery-conflict", path = "/sys/tests/nyx-recovery-conflict.lua", timeout = 90, fsSys = true },
    { id = "recovery", path = "/sys/tests/nyx-recovery-test.lua", timeout = 90, fsSys = true },
    { id = "replace", path = "/sys/tests/nyx-replace-test.lua", timeout = 90, fsSys = true },
    { id = "resources", path = "/sys/tests/nyx-resource-test.lua", timeout = 90 },
    { id = "resource-consistency", path = "/sys/tests/nyx-resource-consistency-test.lua", timeout = 90, monitorRead = true },
    { id = "stability-stress", path = "/sys/tests/nyx-stability-stress.lua", timeout = 180, signal = true, monitorRead = true },
    { id = "peripheral-recovery", path = "/sys/tests/nyx-peripheral-recovery-stress.lua", timeout = 90 },
    { id = "hal-hotplug", path = "/sys/tests/nyx-hal-hotplug-test.lua", timeout = 60 },
    { id = "process-catalog", path = "/sys/tests/nyx-process-catalog-test.lua", timeout = 45 },
    { id = "lock-timeout", path = "/sys/tests/nyx-lock-timeout-test.lua", timeout = 30 },
    { id = "timeout-policy", path = "/sys/tests/nyx-timeout-policy-test.lua", timeout = 45, signal = true, procInspect = true },
    { id = "pipe-lifecycle", path = "/sys/tests/nyx-pipe-lifecycle-test.lua", timeout = 60, signal = true, procInspect = true, monitorRead = true },
    { id = "sigkill-cleanup", path = "/sys/tests/nyx-sigkill-cleanup.lua", timeout = 120, procInspect = true, monitorRead = true },
    { id = "vfs-security", path = "/sys/tests/nyx-vfs-security.lua", timeout = 120, fsSys = true },
    { id = "tty", path = "/sys/tests/nyx-tty-test.lua", timeout = 90, foreground = true },
    { id = "service", path = "/sys/tests/nyx-service-test.lua", timeout = 180, signal = true },
    { id = "dependency-lifecycle", path = "/sys/tests/nyx-dependency-lifecycle.lua", timeout = 180, signal = true },
    { id = "platform-regression", path = "/sys/tests/nyx-platform-regression.lua", timeout = 240, procInspect = true, monitorRead = true, logRead = true },
}

local states = {}
for i = 1, #suite do
    states[i] = { status = "PENDING", detail = "" }
end

local recentLines = {}
local transcript = {}
local transcriptBytes = 0
local transcriptTruncated = false
local outputPartial = { stdout = "", stderr = "" }
local activeTest = nil
local cancelRequested = false
local cancelReason = nil
local suiteFatal = false
local ttyForegroundChild = false
local enteredAltScreen = false
local ui = nil
local tty = nil
local uiError = nil
local logPath = "/tmp/nyx-debug-" .. tostring(me.pid) .. ".log"

local function appendTranscript(text)
    if transcriptTruncated or type(text) ~= "string" or #text == 0 then return end
    local remaining = MAX_TRANSCRIPT_BYTES - transcriptBytes
    if remaining <= 0 then
        transcript[#transcript + 1] = "\n[NyxOS diagnostics: transcript truncated at limit]\n"
        transcriptTruncated = true
        return
    end
    if #text > remaining then
        transcript[#transcript + 1] = text:sub(1, remaining)
        transcriptBytes = transcriptBytes + remaining
        transcript[#transcript + 1] = "\n[NyxOS diagnostics: transcript truncated at limit]\n"
        transcriptTruncated = true
        return
    end
    transcript[#transcript + 1] = text
    transcriptBytes = transcriptBytes + #text
end

local function addRecentLine(line)
    line = tostring(line or ""):gsub("[%c]", " ")
    if #line > MAX_RECENT_LINE_BYTES then
        line = line:sub(1, MAX_RECENT_LINE_BYTES - 3) .. "..."
    end
    recentLines[#recentLines + 1] = line
    while #recentLines > MAX_RECENT_LINES do
        table.remove(recentLines, 1)
    end
end

local function captureOutput(test, channel, value)
    local text = tostring(value or "")
    if #text == 0 then return true end
    appendTranscript("[" .. test.id .. "][" .. channel .. "] " .. text)

    local normalized = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local partial = outputPartial[channel] or ""
    partial = partial .. normalized
    while true do
        local newline = partial:find("\n", 1, true)
        if not newline then break end
        local line = partial:sub(1, newline - 1)
        addRecentLine(test.id .. ": " .. line)
        partial = partial:sub(newline + 1)
    end
    if #partial > MAX_RECENT_LINE_BYTES then
        addRecentLine(test.id .. ": " .. partial:sub(1, MAX_RECENT_LINE_BYTES - 3) .. "...")
        partial = ""
    end
    outputPartial[channel] = partial
    return true
end

local function flushOutputPartial(test)
    for _, channel in ipairs({ "stdout", "stderr" }) do
        local partial = outputPartial[channel]
        if partial and partial ~= "" then
            addRecentLine(test.id .. " [" .. channel .. "]: " .. partial)
            outputPartial[channel] = ""
        end
    end
end

local function makeOutputStream(test, channel)
    return {
        write = function(value)
            return captureOutput(test, channel, value)
        end,
        writeLine = function(value)
            return captureOutput(test, channel, tostring(value or "") .. "\n")
        end,
        close = function()
            return true
        end,
    }
end

local function readSource(path)
    local handle, openErr = sys.fs.open(path, "r")
    if not handle then return nil, "open failed: " .. tostring(openErr) end
    local readOK, source = pcall(function() return handle.readAll() end)
    local closeOK, closeResult = pcall(function() return handle.close() end)
    if not readOK then return nil, "read failed: " .. tostring(source) end
    if not closeOK or closeResult == false then
        return nil, "close failed: " .. tostring(closeResult)
    end
    if type(source) ~= "string" then return nil, "source is not a string" end
    return source
end

local function compileCheck(test)
    local source, readErr = readSource(test.path)
    if not source then return false, readErr end
    local chunk, compileErr = load(source, "@" .. test.path, "t", {})
    if type(chunk) ~= "function" then
        return false, "syntax error: " .. tostring(compileErr)
    end
    return true
end

local function setResult(index, status, detail, elapsed)
    states[index].status = status
    states[index].detail = tostring(detail or "")
    states[index].elapsed = elapsed
    states[index].finished = true
    appendTranscript(string.format("\n[%s] %s%s\n",
        suite[index].id, status,
        states[index].detail ~= "" and (" | " .. states[index].detail) or ""))
end

local function countStatuses()
    local counts = { PASS = 0, FAIL = 0, SKIP = 0, TIMEOUT = 0, CANCELLED = 0, ABORTED = 0 }
    local completed = 0
    for i = 1, #states do
        local status = states[i].status
        if status ~= "PENDING" and status ~= "RUNNING" then
            completed = completed + 1
            if counts[status] ~= nil then counts[status] = counts[status] + 1 end
        end
    end
    return counts, completed
end

local function bindUi()
    tty = sys.registry.get("tty")
    if type(tty) ~= "table" then return false, "TTY service is not registered" end

    local uiLibrary, libErr = sys.lib.tryRequire("ui")
    if type(uiLibrary) ~= "table" then
        return false, "Cannot load /lib/ui.lua: " .. tostring(libErr)
    end
    if uiLibrary.apiVersion ~= 1 or type(uiLibrary.create) ~= "function" then
        return false, "Incompatible shared UI library: expected API version 1, found "
            .. tostring(uiLibrary.apiVersion)
    end

    local instance, createErr = uiLibrary.create(tty, ttyId)
    if not instance then return false, "UI initialization failed: " .. tostring(createErr) end

    local requiredMethods = {
        "beginFrame", "drawCommandBar", "drawKeyValue", "drawList", "drawMessage",
        "drawProgress", "drawSection", "getSize", "setCursorBlink",
    }
    for _, methodName in ipairs(requiredMethods) do
        if type(instance[methodName]) ~= "function" then
            return false, "Shared UI API v1 is missing " .. methodName .. "()"
        end
    end
    ui = instance
    return true
end

local function attachScreen()
    enteredAltScreen = false
    if type(tty.enterAltScreen) == "function" then
        local callOK, result = pcall(tty.enterAltScreen, ttyId)
        enteredAltScreen = callOK and result == true
    end
    if not enteredAltScreen then
        local clearOK, clearResult, clearErr = pcall(tty.clear, ttyId)
        if not clearOK or clearResult == false then
            return false, "cannot clear diagnostic TTY: " .. tostring(clearErr or clearResult)
        end
    end
    if ui then
        local blinkOK, blinkResult, blinkErr = pcall(ui.setCursorBlink, ui, false)
        if not blinkOK or blinkResult == false then
            return false, "cannot disable cursor blink: " .. tostring(blinkErr or blinkResult)
        end
    end
    return true
end

local function renderFrame(currentIndex, phase)
    if not ui or not tty then return false end
    local width, height = ui:getSize()
    width = math.max(1, width or 1)
    height = math.max(1, height or 1)

    local counts, completed = countStatuses()
    local subtitle = string.format("TTY%d | PASS %d  FAIL %d  SKIP %d",
        ttyId, counts.PASS, counts.FAIL + counts.TIMEOUT, counts.SKIP)
    local frameOK, frameErr = ui:beginFrame("NYXOS DIAGNOSTICS", subtitle)
    if frameOK == false then return false, "beginFrame: " .. tostring(frameErr) end

    if height >= 6 then
        local message = phase or "Preparing diagnostic suite"
        local kind = "muted"
        if cancelRequested then
            message, kind = "Cancellation requested: " .. tostring(cancelReason or "signal"), "warning"
        elseif counts.FAIL > 0 or counts.TIMEOUT > 0 then
            message, kind = "One or more checks have failed", "error"
        elseif completed == #suite then
            message, kind = "Suite complete", counts.SKIP > 0 and "warning" or "success"
        end
        local messageOK, messageErr = ui:drawMessage(2, message, kind)
        if messageOK == false then return false, "drawMessage: " .. tostring(messageErr) end
        local progressOK, progressErr = ui:drawProgress(3, "Tests", completed, #suite, {
            fillFg = "a", emptyFg = "8", percentFg = "0",
        })
        if progressOK == false then return false, "drawProgress: " .. tostring(progressErr) end
        local currentName = currentIndex and suite[currentIndex].id or "-"
        local currentOK, currentErr = ui:drawKeyValue(4, "Current", currentName)
        if currentOK == false then return false, "drawKeyValue: " .. tostring(currentErr) end

        if height >= 14 then
            local sectionOK, sectionErr = ui:drawSection(5, "TEST RESULTS")
            if sectionOK == false then return false, "drawSection: " .. tostring(sectionErr) end
            local logSectionRow = height - 4
            local listRows = math.max(0, logSectionRow - 6)
            local items = {}
            for i = 1, #suite do
                local state = states[i]
                if state.status ~= "PENDING" then
                    local fg = "8"
                    if state.status == "PASS" then fg = "a"
                    elseif state.status == "FAIL" or state.status == "TIMEOUT" then fg = "e"
                    elseif state.status == "SKIP" then fg = "4"
                    elseif state.status == "RUNNING" then fg = "b"
                    elseif state.status == "CANCELLED" then fg = "6"
                    elseif state.status == "ABORTED" then fg = "8" end
                    items[#items + 1] = {
                        label = string.format("%02d %-20s", i, suite[i].id),
                        detail = state.status,
                        fg = fg,
                    }
                end
            end
            local first = math.max(1, #items - listRows + 1)
            local listOK, listErr = ui:drawList(6, items, {
                firstItem = first, maxRows = listRows, marker = "  ",
            })
            if listOK == false then return false, "drawList: " .. tostring(listErr) end

            local logSectionOK, logSectionErr = ui:drawSection(logSectionRow, "RECENT OUTPUT")
            if logSectionOK == false then
                return false, "drawSection recent output: " .. tostring(logSectionErr)
            end
            local logItems = {}
            for i = 1, #recentLines do
                logItems[#logItems + 1] = { label = recentLines[i], fg = "8" }
            end
            local logListOK, logListErr = ui:drawList(logSectionRow + 1, logItems, {
                firstItem = math.max(1, #logItems - 2),
                maxRows = 3,
                marker = "  ",
            })
            if logListOK == false then
                return false, "drawList recent output: " .. tostring(logListErr)
            end
        else
            local sectionOK, sectionErr = ui:drawSection(5, "TEST RESULTS")
            if sectionOK == false then return false, "drawSection: " .. tostring(sectionErr) end
            local items = {}
            for i = 1, #suite do
                if states[i].status ~= "PENDING" then
                    items[#items + 1] = {
                        label = suite[i].id,
                        detail = states[i].status,
                    }
                end
            end
            local listOK, listErr = ui:drawList(6, items, {
                firstItem = math.max(1, #items - math.max(0, height - 7) + 1),
                maxRows = math.max(0, height - 7),
            })
            if listOK == false then return false, "drawList: " .. tostring(listErr) end
        end
    elseif height >= 3 then
        local progressOK, progressErr = ui:drawProgress(2, "Tests", completed, #suite, {
            fillFg = "a", emptyFg = "8", percentFg = "0",
        })
        if progressOK == false then return false, "drawProgress: " .. tostring(progressErr) end
        local messageOK, messageErr = ui:drawMessage(3, phase or "Running diagnostics", "muted")
        if messageOK == false then return false, "drawMessage: " .. tostring(messageErr) end
    end

    local footerOK, footerErr = ui:drawCommandBar(height, {
        {
            id = "cancel", action = "app.quit", label = "Cancel",
            shortcut = keymap:getHint("app.quit") or "q",
            compactLabel = "Cancel", priority = 100,
        },
        {
            id = "interrupt", label = "Interrupt", shortcut = "Ctrl+C",
            compactLabel = "Stop", static = true, priority = 90,
        },
        {
            id = "report", label = "Report saved", compactLabel = "Report",
            static = true, priority = 10,
        },
    })
    if footerOK == false then return false, "drawCommandBar: " .. tostring(footerErr) end
    return true
end

local function safeRender(currentIndex, phase)
    local callOK, rendered, renderErr = pcall(renderFrame, currentIndex, phase)
    if not callOK then
        uiError = tostring(rendered)
        return false, uiError
    end
    if rendered == false then
        uiError = tostring(renderErr or "renderFrame returned false")
        return false, uiError
    end
    return true
end

local function handleMessage(message)
    if type(message) ~= "table" then return end
    if message.topic == "proc.signal" and type(message.payload) == "table" then
        local signal = message.payload.signal
        if signal == SIGINT or signal == SIGTERM then
            cancelRequested = true
            cancelReason = message.payload.name or tostring(signal)
        end
    elseif message.topic == "tty.input" and type(message.payload) == "table" then
        local status, action = keymap:resolve(message.payload, { shiftFallback = true })
        if status == "matched" and action.id == "app.quit" then
            cancelRequested = true
            cancelReason = "q"
        end
    elseif message.topic == "tty.ready" then
        cancelRequested = true
        cancelReason = "TTY service restarted during diagnostics"
    end
end

local function drainMessages(timeout)
    local message, err = sys.ipc.recv(timeout)
    if message then handleMessage(message) end
    return message, err
end

local function terminateChild(pid)
    if not pid or not sys.proc.isAlive(pid) then return true end

    local termOK, termResult, termErr = pcall(sys.proc.signal, pid, SIGTERM)
    local deadline = sys.time.uptime() + 0.75
    while sys.proc.isAlive(pid) and sys.time.uptime() < deadline do
        drainMessages(0.05)
    end

    local killError = nil
    if sys.proc.isAlive(pid) then
        local killOK, killResult, killErr = pcall(sys.proc.kill, pid, sys.signals.SIGKILL)
        if not killOK or killResult == false then
            killError = tostring(killErr or killResult or "SIGKILL failed")
        end
    end

    local killDeadline = sys.time.uptime() + 1.5
    while sys.proc.isAlive(pid) and sys.time.uptime() < killDeadline do
        drainMessages(0.05)
    end

    if sys.proc.isAlive(pid) then
        local detail = killError or "child remains alive after SIGKILL"
        if not termOK then detail = detail .. "; SIGTERM error: " .. tostring(termResult) end
        if termOK and termResult == false then detail = detail .. "; SIGTERM denied: " .. tostring(termErr) end
        return false, detail
    end
    return true
end

local function restoreForeground()
    if not ttyForegroundChild then return true end
    local ok, result, detail = pcall(tty.attachChild, ttyId, me.pid)
    if not ok then return false, tostring(result) end
    if result ~= true then return false, tostring(detail or "TTY foreground restoration was denied") end
    ttyForegroundChild = false
    return true
end

local function recoverChildAltScreen(restoreOuterScreen)
    if type(tty.leaveAltScreen) == "function" then
        local callOK, leaveResult, leaveErr = pcall(tty.leaveAltScreen, ttyId)
        if not callOK then return false, "cannot clear child alternate screen: " .. tostring(leaveResult) end
        if leaveResult == false and leaveErr ~= nil then
            return false, "cannot clear child alternate screen: " .. tostring(leaveErr)
        end
    end

    if restoreOuterScreen then
        if type(tty.enterAltScreen) ~= "function" then
            return false, "TTY service lost enterAltScreen()"
        end
        local callOK, enterResult, enterErr = pcall(tty.enterAltScreen, ttyId)
        if not callOK then return false, "cannot restore diagnostic alternate screen: " .. tostring(enterResult) end
        if enterResult ~= true then
            return false, "cannot restore diagnostic alternate screen: " .. tostring(enterErr)
        end
        enteredAltScreen = true
        if ui then ui:setCursorBlink(false) end
    end
    return true
end

local function runTest(index)
    local test = suite[index]
    local state = states[index]
    local preflightOK, preflightErr = compileCheck(test)
    if not preflightOK then
        setResult(index, "FAIL", "preflight: " .. tostring(preflightErr))
        return
    end

    if test.fsSys and not sys.proc.hasCap(me.pid, "fs_sys") then
        setResult(index, "FAIL", "runner lacks fs_sys required for this test")
        return
    end
    if test.signal and not sys.proc.hasCap(me.pid, "signal") then
        setResult(index, "FAIL", "runner lacks signal required for this test")
        return
    end
    if test.procInspect and not sys.proc.hasCap(me.pid, "proc_inspect") then
        setResult(index, "FAIL", "runner lacks proc_inspect required for this test")
        return
    end
    if test.monitorRead and not sys.proc.hasCap(me.pid, "monitor_read") then
        setResult(index, "FAIL", "runner lacks monitor_read required for this test")
        return
    end
    if test.logRead and not sys.proc.hasCap(me.pid, "log_read") then
        setResult(index, "FAIL", "runner lacks log_read required for this test")
        return
    end
    if test.hwDiag and not sys.proc.hasCap(me.pid, "hw_diag") then
        setResult(index, "FAIL", "runner lacks hw_diag required for this test")
        return
    end
    if test.foreground and type(tty.attachChild) ~= "function" then
        setResult(index, "SKIP", "TTY service must be restarted to expose attachChild()")
        return
    end

    local caps = {}
    if test.fsSys then caps.fs_sys = true end
    if test.signal then caps.signal = true end
    if test.procInspect then caps.proc_inspect = true end
    if test.monitorRead then caps.monitor_read = true end
    if test.logRead then caps.log_read = true end
    if test.hwDiag then caps.hw_diag = true end

    activeTest = test
    outputPartial = { stdout = "", stderr = "" }
    state.status = "RUNNING"
    state.detail = ""
    local startedAt = sys.time.uptime()
    appendTranscript("\n========== " .. test.id .. " ==========" .. "\n")
    addRecentLine("Starting " .. test.id)
    local initialDrawOK, initialDrawErr = safeRender(index, "Running " .. test.id)
    if not initialDrawOK then
        suiteFatal = true
        setResult(index, "FAIL", "UI render failed: " .. tostring(initialDrawErr))
        activeTest = nil
        return
    end

    local stdout = makeOutputStream(test, "stdout")
    local stderr = makeOutputStream(test, "stderr")
    local pid, spawnErr = sys.proc.spawn("nyx-dbg-" .. test.id, test.path, {
        tty = ttyId,
        caps = caps,
        args = test.foreground and { "--nyx-debug-foreground-gate" } or nil,
        io = { stdout = stdout, stderr = stderr },
    })

    if not pid then
        flushOutputPartial(test)
        setResult(index, "FAIL", "spawn failed: " .. tostring(spawnErr), sys.time.uptime() - startedAt)
        activeTest = nil
        return
    end

    local timedOut = false
    local childTerminationFailed = false
    local childTerminationError = nil
    local outerAltWasActive = false
    local foregroundOK, foregroundErr = true, nil
    local waitOK, exitCode, exitErr = nil, nil, nil
    local executionOK, executionErr = xpcall(function()
        if test.foreground then
            if enteredAltScreen then
                local leaveOK, leaveResult, leaveErr = pcall(tty.leaveAltScreen, ttyId)
                if not leaveOK or leaveResult ~= true then
                    error("cannot suspend diagnostic alternate screen: " .. tostring(leaveErr or leaveResult))
                end
                enteredAltScreen = false
                outerAltWasActive = true
            end
            local transferOK, transferResult, transferDetail = pcall(tty.attachChild, ttyId, pid)
            if not transferOK or transferResult ~= true then
                error("TTY foreground handoff failed: " .. tostring(transferDetail or transferResult))
            end
            ttyForegroundChild = true
            local gateOK, gateResult, gateErr = pcall(sys.ipc.send,
                pid, "nyx-debug.foreground-ready", { pid = pid })
            if not gateOK or gateResult ~= true then
                error("cannot release foreground diagnostic gate: "
                    .. tostring(gateErr or gateResult))
            end
            addRecentLine("TTY foreground delegated to PID " .. tostring(pid))
        end

        local deadline = startedAt + test.timeout
        local nextRender = sys.time.uptime() + 0.25
        while sys.proc.isAlive(pid) do
            drainMessages(0.10)
            local now = sys.time.uptime()
            if cancelRequested then
                local stopped, stopErr = terminateChild(pid)
                if not stopped then
                    childTerminationFailed = true
                    childTerminationError = stopErr
                end
                break
            end
            if now >= deadline then
                timedOut = true
                local stopped, stopErr = terminateChild(pid)
                if not stopped then
                    childTerminationFailed = true
                    childTerminationError = stopErr
                end
                break
            end
            if not test.foreground and now >= nextRender then
                local drawOK, drawErr = safeRender(index, "Running " .. test.id)
                if not drawOK then error("UI render failed: " .. tostring(drawErr)) end
                nextRender = now + 0.25
            end
        end

        foregroundOK, foregroundErr = restoreForeground()
        if foregroundOK and test.foreground then
            local altOK, altErr = recoverChildAltScreen(outerAltWasActive)
            if not altOK then foregroundOK, foregroundErr = false, altErr end
        end
        waitOK, exitCode, exitErr = sys.proc.wait(pid, 1)
    end, function(err)
        return tostring(err)
    end)

    if not executionOK then
        if sys.proc.isAlive(pid) then
            local stopOK, stopResult, stopDetail = pcall(terminateChild, pid)
            if not stopOK or stopResult == false then
                childTerminationFailed = true
                childTerminationError = tostring(stopDetail or stopResult)
            end
        end
        if ttyForegroundChild then
            local restored, restoreResult, restoreDetail = pcall(restoreForeground)
            if not restored then foregroundOK, foregroundErr = false, tostring(restoreResult)
            elseif restoreResult == false then foregroundOK, foregroundErr = false, tostring(restoreDetail) end
        end
        if foregroundOK and test.foreground then
            local altCallOK, altResult, altDetail = pcall(recoverChildAltScreen, outerAltWasActive)
            if not altCallOK or altResult == false then
                foregroundOK, foregroundErr = false, tostring(altDetail or altResult)
            end
        end
        pcall(sys.proc.wait, pid, 1)
        flushOutputPartial(test)
        local details = "runner exception: " .. tostring(executionErr)
        if foregroundErr ~= nil then details = details .. " | TTY restore: " .. tostring(foregroundErr) end
        suiteFatal = true
        setResult(index, "FAIL", details, sys.time.uptime() - startedAt)
        activeTest = nil
        return
    end

    flushOutputPartial(test)
    local elapsed = sys.time.uptime() - startedAt

    if childTerminationFailed then
        suiteFatal = true
        local status = timedOut and "TIMEOUT" or "FAIL"
        local detail = "child termination failed: " .. tostring(childTerminationError)
        if timedOut then detail = "exceeded " .. tostring(test.timeout) .. " seconds | " .. detail end
        setResult(index, status, detail, elapsed)
    elseif cancelRequested then
        setResult(index, "CANCELLED", cancelReason or "cancelled", elapsed)
    elseif timedOut then
        setResult(index, "TIMEOUT", "exceeded " .. tostring(test.timeout) .. " seconds", elapsed)
    elseif not foregroundOK then
        suiteFatal = true
        setResult(index, "FAIL", "cannot restore runner foreground: " .. tostring(foregroundErr), elapsed)
    elseif waitOK == true and exitCode == EXIT_PASS then
        setResult(index, "PASS", string.format("exit 0 | %.2fs", elapsed), elapsed)
    elseif exitCode == EXIT_SKIP then
        setResult(index, "SKIP", tostring(exitErr or "test precondition unavailable"), elapsed)
    else
        local detail = "exit=" .. tostring(exitCode)
        if exitErr ~= nil then detail = detail .. " | " .. tostring(exitErr) end
        if waitOK == nil then detail = detail .. " | wait: " .. tostring(exitErr) end
        setResult(index, "FAIL", detail, elapsed)
    end

    activeTest = nil
    if not test.foreground then
        local drawOK, drawErr = safeRender(index, "Completed " .. test.id)
        if not drawOK then
            suiteFatal = true
            addRecentLine("UI render failed after " .. test.id .. ": " .. tostring(drawErr))
        end
    end
end

local function saveReport(counts, completed)
    local summary = string.format(
        "\n========== SUMMARY ==========\nPASS=%d FAIL=%d SKIP=%d TIMEOUT=%d CANCELLED=%d ABORTED=%d COMPLETED=%d TOTAL=%d\n",
        counts.PASS, counts.FAIL, counts.SKIP, counts.TIMEOUT,
        counts.CANCELLED, counts.ABORTED, completed, #suite)
    local content = table.concat(transcript) .. summary
    local handle, openErr = sys.fs.open(logPath, "w")
    if not handle then return false, "cannot open report: " .. tostring(openErr) end
    local writeOK, writeResult, writeErr = pcall(handle.write, content)
    local closeOK, closeResult, closeErr = pcall(handle.close)
    if not writeOK or writeResult == false then
        return false, "report write failed: " .. tostring(writeErr or writeResult)
    end
    if not closeOK or closeResult == false then
        return false, "report close failed: " .. tostring(closeErr)
    end
    return true
end

-- Preconditions: the diagnostic application is intentionally maintenance-only.
if ttyId ~= 4 then
    sys.io.err("nyx-debug: run from TTY4 using: sudo nyx-debug")
    sys.proc.exit(EXIT_FAIL)
    return
end
if sys.io.isTTY() ~= true then
    sys.io.err("nyx-debug: an interactive TTY4 session is required")
    sys.proc.exit(EXIT_FAIL)
    return
end
if sys.proc.hasCap(me.pid, "fs_sys") ~= true
    or sys.proc.hasCap(me.pid, "signal") ~= true then
    sys.io.err("nyx-debug: missing runner capabilities; use sudo nyx-debug from TTY4")
    sys.proc.exit(EXIT_FAIL)
    return
end

sys.proc.trap(SIGINT, true)
sys.proc.trap(SIGTERM, true)
sys.ipc.subscribe("tty.input")
sys.ipc.subscribe("tty.ready")

local bound, bindErr = bindUi()
if not bound then
    sys.io.err("nyx-debug: " .. tostring(bindErr))
    sys.proc.exit(EXIT_FAIL)
    return
end

local screenReady, screenErr = attachScreen()
if not screenReady then
    if enteredAltScreen and type(tty.leaveAltScreen) == "function" then
        pcall(tty.leaveAltScreen, ttyId)
        enteredAltScreen = false
    end
    sys.io.err("nyx-debug: " .. tostring(screenErr))
    sys.proc.exit(EXIT_FAIL)
    return
end
addRecentLine("Preflighting " .. tostring(#suite) .. " test programs")
local initialDrawOK, initialDrawErr = safeRender(nil, "Preflight: checking test sources")
if not initialDrawOK then
    if enteredAltScreen and type(tty.leaveAltScreen) == "function" then
        pcall(tty.leaveAltScreen, ttyId)
        enteredAltScreen = false
    end
    sys.io.err("nyx-debug: cannot draw diagnostics UI: " .. tostring(initialDrawErr))
    sys.proc.exit(EXIT_FAIL)
    return
end

local watchdogMode = sys.proc.watchdogMode()
if watchdogMode ~= "instruction-hook" then
    addRecentLine("Watchdog mode: cooperative-only")
    addRecentLine("Hard timeouts cannot preempt a CPU-bound process in this mode")
end

local okRun, runErr = xpcall(function()
    drainMessages(0)
    for i = 1, #suite do
        if cancelRequested or suiteFatal then break end
        runTest(i)
    end
end, function(err)
    return tostring(err)
end)

if not okRun then
    appendTranscript("\n[nyx-debug] RUNNER ERROR: " .. tostring(runErr) .. "\n")
    addRecentLine("Runner error: " .. tostring(runErr))
    if activeTest then
        for i = 1, #suite do
            if suite[i] == activeTest and states[i].status == "RUNNING" then
                setResult(i, "FAIL", "runner exception: " .. tostring(runErr))
                break
            end
        end
    end
end

if cancelRequested or suiteFatal or not okRun then
    local pendingStatus = cancelRequested and "CANCELLED" or "ABORTED"
    local pendingDetail = cancelRequested
        and ("not run: " .. tostring(cancelReason or "cancelled"))
        or ("not run: suite aborted")
    for i = 1, #suite do
        if states[i].status == "PENDING" then
            setResult(i, pendingStatus, pendingDetail)
        end
    end
end

if ttyForegroundChild then
    local restoreOK, restoreErr = restoreForeground()
    if not restoreOK then
        suiteFatal = true
        addRecentLine("Final TTY foreground restore failed: " .. tostring(restoreErr))
        appendTranscript("\n[nyx-debug] Final TTY foreground restore failed: " .. tostring(restoreErr) .. "\n")
    end
end

local counts, completed = countStatuses()
local exitCode
if cancelRequested then
    exitCode = EXIT_CANCELLED
elseif not okRun or suiteFatal or counts.FAIL > 0 or counts.TIMEOUT > 0 then
    exitCode = EXIT_FAIL
elseif counts.SKIP > 0 or completed < #suite then
    exitCode = EXIT_SKIP
else
    exitCode = EXIT_PASS
end

local reportOK, reportErr = saveReport(counts, completed)
if not reportOK then
    addRecentLine("Report save failed: " .. tostring(reportErr))
    if exitCode == EXIT_PASS then exitCode = EXIT_FAIL end
end

local finalDrawOK, finalDrawErr = safeRender(nil, cancelRequested and "Diagnostics cancelled"
    or (exitCode == EXIT_PASS and "All diagnostics passed"
        or exitCode == EXIT_SKIP and "Diagnostics completed with skipped checks"
        or "Diagnostics completed with failures"))
if not finalDrawOK and not cancelRequested then
    exitCode = EXIT_FAIL
    addRecentLine("Final UI render failed: " .. tostring(finalDrawErr))
end

if ui then pcall(ui.setCursorBlink, ui, true) end
if enteredAltScreen and tty and type(tty.leaveAltScreen) == "function" then
    pcall(tty.leaveAltScreen, ttyId)
    enteredAltScreen = false
end

local summary = string.format(
    "NYXOS DIAGNOSTICS: %d PASS | %d FAIL | %d SKIP | %d TIMEOUT | %d CANCELLED | %d NOT RUN",
    counts.PASS, counts.FAIL, counts.SKIP, counts.TIMEOUT, counts.CANCELLED, counts.ABORTED)
sys.io.writeLine(summary, exitCode == EXIT_PASS and "5" or (exitCode == EXIT_SKIP and "4" or "e"))
if reportOK then
    sys.io.writeLine("Report saved to " .. logPath, "8")
else
    sys.io.err("Report error: " .. tostring(reportErr))
end

sys.proc.exit(exitCode)
