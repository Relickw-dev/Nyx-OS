-- /sys/modules/shell/init.lua | NyxOS Bash-like Modular Shell v0.2.9 (Diagnostic ACL)
local sys = ...
local me = sys.proc.self()
local id = me.tty or 1
local hasFsSys = (sys.proc.hasCap(me.pid, "fs_sys") == true)
local tty = nil

-- Shell-ul capteaza SIGINT ca Ctrl+C sa anuleze linia, nu sa omoare shell-ul
sys.proc.trap(sys.signals.SIGINT, true)
sys.ipc.subscribe("tty.ready")
sys.ipc.subscribe("proc.exit")

-- Evidenta job-urilor background cu redirectionare (inchide fileHandle fara spawn de functie)
local bgJobs = {}

local function handleProcExit(info)
    if not info or not info.pid then return end
    for i = #bgJobs, 1, -1 do
        local job = bgJobs[i]
        if job.pids[info.pid] then
            job.pids[info.pid] = nil
            job.remaining = job.remaining - 1
            if job.remaining <= 0 then
                if job.fileHandle then pcall(job.fileHandle.close) end
                table.remove(bgJobs, i)
            end
        end
    end
end

local function drainBgExits()
    while true do
        local m = sys.ipc.poll("proc.exit")
        if not m then break end
        handleProcExit(m.payload)
    end
end

local function onShellIpc(msg)
    if msg and msg.topic == "proc.exit" then
        handleProcExit(msg.payload)
    end
end

local function attachTTY()
    tty = sys.registry.get("tty")
    if tty then
        tty.attach(id, me.pid)
        tty.setCursorBlink(id, true)
    end
end

local function waitForTTY()
    local reg = sys.registry.get("tty")
    if reg ~= tty or not tty then
        tty = nil
        while not tty do
            attachTTY()
            if tty then return end
            local m = sys.ipc.recv(1, "tty.ready")
            if not m then drainBgExits() end
        end
    end
end

local function drainStaleTtyReady()
    local refreshed = false
    while sys.ipc.poll("tty.ready") do
        refreshed = true
    end
    if refreshed then attachTTY() end
end

-- Asteapta procesele foreground si reataseaza automat daca serviciul TTY reporneste
local function waitForeground(pids)
    local pending = {}
    local results = {}
    local remaining = 0

    for _, pid in ipairs(pids) do
        if sys.proc.isAlive(pid) then
            pending[pid] = true
            remaining = remaining + 1
        else
            local ok, code = sys.proc.wait(pid, 0)
            results[pid] = { ok = ok, code = code }
        end
    end

    local function reattachAliveFg()
        tty = sys.registry.get("tty")
        if not tty then return end
        local aliveGrp = {}
        for _, pid in ipairs(pids) do
            if pending[pid] and sys.proc.isAlive(pid) then
                aliveGrp[#aliveGrp + 1] = pid
            end
        end
        if #aliveGrp > 0 then
            tty.attach(id, aliveGrp[#aliveGrp], aliveGrp)
        else
            attachTTY()
        end
    end

    while remaining > 0 do
        local msg, err = sys.ipc.recv(1.0)
        if msg then
            if msg.topic == "proc.exit" and type(msg.payload) == "table" then
                handleProcExit(msg.payload)
                local pid = msg.payload.pid
                if pid and pending[pid] then
                    pending[pid] = nil
                    remaining = remaining - 1
                    results[pid] = { ok = msg.payload.ok, code = msg.payload.code }
                end
            elseif msg.topic == "tty.ready" then
                reattachAliveFg()
            end
        elseif err == "timeout" then
            -- Verificare defensiva in cazul in care un proc.exit a fost consumat anterior
            for pid in pairs(pending) do
                if not sys.proc.isAlive(pid) then
                    pending[pid] = nil
                    remaining = remaining - 1
                    local ok, code = sys.proc.wait(pid, 0)
                    results[pid] = { ok = ok, code = code }
                end
            end
        end
    end

    return results
end

waitForTTY()

-- =========================================================================
-- Tokenizer cu suport pentru |, >, >>, &, ghilimele imbricate & validare
-- =========================================================================
local function tokenize(line)
    local tokens = {}
    local i, len = 1, #line
    while i <= len do
        while i <= len and line:sub(i, i):match("%s") do i = i + 1 end
        if i > len then break end
        local ch = line:sub(i, i)
        if ch == "|" or ch == "&" then
            tokens[#tokens + 1] = { kind = "op", val = ch }
            i = i + 1
        elseif ch == ">" then
            if line:sub(i, i + 1) == ">>" then
                tokens[#tokens + 1] = { kind = "op", val = ">>" }
                i = i + 2
            else
                tokens[#tokens + 1] = { kind = "op", val = ">" }
                i = i + 1
            end
        else
            local parts = {}
            while i <= len do
                local c = line:sub(i, i)
                if c:match("[%s|>&]") then break end
                if c == '"' or c == "'" then
                    local j = line:find(c, i + 1, true)
                    if not j then
                        return nil, "Syntax error: unterminated quote"
                    end
                    parts[#parts + 1] = line:sub(i + 1, j - 1)
                    i = j + 1
                else
                    local start = i
                    while i <= len and not line:sub(i, i):match("[%s|>&\"']") do
                        i = i + 1
                    end
                    parts[#parts + 1] = line:sub(start, i - 1)
                end
            end
            tokens[#tokens + 1] = { kind = "word", val = table.concat(parts) }
        end
    end
    return tokens
end

local function parsePipeline(line)
    local tokens, terr = tokenize(line)
    if not tokens then return nil, terr end
    if #tokens == 0 then return nil end

    local background = false
    if tokens[#tokens].kind == "op" and tokens[#tokens].val == "&" then
        background = true
        table.remove(tokens)
    end
    if #tokens == 0 then return nil, "Syntax error near '&'" end

    local stages = { { args = {} } }
    local redirect = nil
    local i = 1
    while i <= #tokens do
        local tk = tokens[i]
        if tk.kind == "op" and tk.val == "|" then
            if redirect then
                return nil, "Syntax error: output redirection only allowed on final stage"
            end
            if #stages[#stages].args == 0 then return nil, "Syntax error near '|'" end
            stages[#stages + 1] = { args = {} }
        elseif tk.kind == "op" and tk.val == "&" then
            return nil, "Unexpected '&' in pipeline"
        elseif tk.kind == "op" and (tk.val == ">" or tk.val == ">>") then
            if redirect then
                return nil, "Syntax error: multiple output redirections"
            end
            local nextTk = tokens[i + 1]
            if not nextTk or nextTk.kind ~= "word" then
                return nil, "Missing file after '" .. tk.val .. "'"
            end
            redirect = { mode = (tk.val == ">>") and "a" or "w", path = nextTk.val }
            i = i + 1
        elseif tk.kind == "word" then
            local cur = stages[#stages].args
            cur[#cur + 1] = tk.val
        end
        i = i + 1
    end

    if #stages[#stages].args == 0 then return nil, "Incomplete pipeline" end
    return { stages = stages, redirect = redirect, background = background }
end

-- =========================================================================
-- Comenzi Built-in (toate scriu prin ctx.stdout / ctx.stderr pt pipe-uri!)
-- =========================================================================
local builtins = {}

builtins.help = function(args, ctx)
    ctx.out("Comenzi " .. tostring(sys.version) .. " (suporta |, >, >>, &, Tab):", "9")
    ctx.out("  FS   : ls, cd, pwd, cat, edit, mkdir, rm, write, mount")
    ctx.out("  PROC : ps, kill [-9|-TERM|-STOP|-CONT] <pid>, top, sysmon")
    ctx.out("  KERN : dmesg, uname, uptime, stats, locks, libs")
    ctx.out("  SVC  : svc [list|start|stop|restart <name>], mod")
    ctx.out("  HW   : hw [list|inspect <dev>], keytest")
    ctx.out("  PIPE : grep [-i|-v] <pat>  ex: hw | grep modem")
    ctx.out("  SYS  : sudo <bin>, clear, crash, reboot, shutdown")
    ctx.out("  TEST : sudo nyx-debug (diagnostics, TTY4 only)")
end

builtins.clear  = function() if tty then tty.clear(id) end end
builtins.uname  = function(_, ctx) ctx.out(sys.version, "9") end
builtins.uptime = function(_, ctx) ctx.out(string.format("up %.2f s", sys.time.uptime())) end
builtins.pwd    = function(_, ctx) ctx.out(sys.proc.getCwd()) end

builtins.cd = function(args, ctx)
    local ok, res = sys.proc.setCwd(args[2] or "/")
    if not ok then ctx.err(res) end
end

builtins.ls = function(args, ctx)
    local target = args[2] or "."
    local items, lerr = sys.fs.list(target)
    if not items then return ctx.err(lerr or "Cannot list") end
    local base = sys.fs.resolve(target)
    for _, name in ipairs(items) do
        local full = (base == "/") and ("/" .. name) or (base .. "/" .. name)
        if sys.fs.isDir(full) then ctx.out(name .. "/", "3") else ctx.out(name, "0") end
    end
end

builtins.cat = function(args, ctx)
    if not args[2] then
        if ctx.stdin then
            while true do
                local l = ctx.stdin.readLine()
                if not l then break end
                local okW, werr = ctx.stdout.writeLine(l, "0")
                if not okW then
                    if werr ~= "Broken pipe" then ctx.err(werr or "Write error") end
                    return
                end
            end
            return
        end
        return ctx.err("Usage: cat <path>")
    end
    local h, oerr = sys.fs.open(args[2], "r")
    if not h then return ctx.err(oerr or "Cannot open") end
    local content = h.readAll() or ""
    h.close()
    local okW, werr = ctx.stdout.write(content, "0")
    if not okW then
        if werr ~= "Broken pipe" then ctx.err(werr or "Write error") end
        return
    end
    if ctx.stdout.isTTY and #content > 0 and content:sub(-1) ~= "\n" then
        ctx.out("")
    end
end

builtins.mkdir = function(args, ctx)
    if not args[2] then return ctx.err("Usage: mkdir <dir>") end
    local ok, merr = sys.fs.makeDir(args[2])
    if not ok then ctx.err(merr or "Failed") end
end

builtins.rm = function(args, ctx)
    if not args[2] then return ctx.err("Usage: rm <path>") end
    local ok, derr = sys.fs.delete(args[2])
    if not ok then ctx.err(derr or "Failed") end
end

builtins.write = function(args, ctx)
    if not args[2] then return ctx.err("Usage: write <path> <text>") end
    local h, oerr = sys.fs.open(args[2], "w")
    if not h then return ctx.err(oerr or "Cannot write") end
    local ok, werr = pcall(function()
        h.write(table.concat(args, " ", 3) .. "\n")
    end)
    local okClose, cerr = pcall(h.close)
    if not ok then
        ctx.err(tostring(werr))
    elseif not okClose then
        ctx.err(tostring(cerr))
    end
end

builtins.mount = function(_, ctx)
    for _, m in ipairs(sys.fs.mounts()) do
        ctx.out(string.format("%-10s on %s", m.fstype, m.path))
    end
end

builtins.ps = function(_, ctx)
    ctx.out("PID PRI  STATE    CPUms NAME", "9")
    for _, p in ipairs(sys.proc.list()) do
        ctx.out(string.format("%-3d %-4s %-8s %-5d %s",
            p.pid, p.prioName, p.state, p.cpuMs, p.name))
    end
end

builtins.kill = function(args, ctx)
    local sig = sys.signals.SIGTERM
    local pidArg = args[2]
    if args[2] and args[2]:sub(1, 1) == "-" then
        local flag = args[2]:sub(2):upper()
        local map = {
            ["9"] = sys.signals.SIGKILL, KILL = sys.signals.SIGKILL, SIGKILL = sys.signals.SIGKILL,
            ["2"] = sys.signals.SIGINT,  INT  = sys.signals.SIGINT,  SIGINT  = sys.signals.SIGINT,
            ["15"] = sys.signals.SIGTERM, TERM = sys.signals.SIGTERM, SIGTERM = sys.signals.SIGTERM,
            ["18"] = sys.signals.SIGCONT, CONT = sys.signals.SIGCONT, SIGCONT = sys.signals.SIGCONT,
            ["19"] = sys.signals.SIGSTOP, STOP = sys.signals.SIGSTOP, SIGSTOP = sys.signals.SIGSTOP,
        }
        sig = map[flag]
        if not sig then return ctx.err("Unknown signal: " .. args[2]) end
        pidArg = args[3]
    end
    local pid = tonumber(pidArg)
    if not pid then return ctx.err("Usage: kill [-9|-TERM|-STOP|-CONT] <pid>") end
    local ok, kerr = sys.proc.signal(pid, sig)
    if not ok then ctx.err(kerr) else ctx.out("Signal " .. sig .. " -> PID " .. pid, "4") end
end

builtins.dmesg = function(args, ctx)
    local logs = sys.log.read()
    local n = tonumber(args[2]) or 15
    local start = math.max(1, #logs - n + 1)
    for i = start, #logs do ctx.out(logs[i], "8") end
end

builtins.stats = function(_, ctx)
    local h = sys.fs.open("/proc/stats", "r")
    if not h then return ctx.err("Cannot read /proc/stats") end
    local txt = h.readAll()
    h.close()
    ctx.stdout.write(txt, "0")
end

builtins.locks = function(_, ctx)
    local list = sys.lock.list()
    if #list == 0 then return ctx.out("(niciun lock activ)", "8") end
    ctx.out("LOCK            OWNER WAITING", "9")
    for _, lk in ipairs(list) do
        ctx.out(string.format("%-15s %-5s %d", lk.name, tostring(lk.owner or "-"), lk.waiting))
    end
end

builtins.libs = function(_, ctx)
    local list = sys.lib.list()
    if #list == 0 then return ctx.out("(nicio librarie /lib incarcata inca)", "8") end
    ctx.out("Librarii partajate in cache:", "9")
    for _, name in ipairs(list) do ctx.out("  " .. name) end
end

builtins.mod = function(_, ctx)
    ctx.out("Servicii inregistrate in kernel:", "9")
    for _, r in ipairs(sys.registry.list()) do
        ctx.out(string.format("  %-14s (owner PID %d)", r.name, r.owner))
    end
end

builtins.svc = function(args, ctx)
    local sub = args[2] or "list"
    if sub == "list" then
        local ok, res = sys.ipc.call("supervisor", "list")
        if not ok then return ctx.err(res or "Supervisor unavailable") end
        ctx.out("SERVICE      STATUS     HEALTH    PID  R UP    NEXT", "9")
        for _, s in ipairs(res) do
            ctx.out(string.format("%-12.12s %-10.10s %-9.9s %-4s %d %.1fs %s",
                s.name, s.status, s.health or "?", tostring(s.pid or "-"),
                s.restarts or 0, s.uptime or 0,
                s.nextRestartIn and string.format("%.1fs", s.nextRestartIn) or "-"))
        end
    elseif sub == "start" or sub == "stop" or sub == "restart" then
        if not args[3] then return ctx.err("Usage: svc " .. sub .. " <name>") end
        local ok, res = sys.ipc.call("supervisor", sub, args[3])
        if not ok then ctx.err(res or "Failed") else ctx.out("svc " .. sub .. " " .. args[3] .. ": OK", "5") end
    else
        ctx.err("Unknown subcommand: " .. sub)
    end
end

builtins.hw = function(args, ctx)
    local sub = args[2] or "list"
    if sub == "list" then
        local prof = sys.hal.profile()
        ctx.out(string.format("ID:%d Color:%s Turtle:%s Emu:%s",
            prof.id, tostring(prof.isColor), tostring(prof.isTurtle), tostring(prof.isEmulator)), "9")
        local devs = sys.hal.list()
        if #devs == 0 then
            ctx.out("  (niciun periferic detectat)")
        else
            for _, d in ipairs(devs) do
                local own = d.owner and (" PID:" .. d.owner) or ""
                ctx.out(string.format("  %-12s %-12s [%s]%s", d.name, d.type, d.category, own))
            end
        end
    elseif sub == "inspect" and args[3] then
        local d = sys.hal.inspect(args[3])
        if not d then return ctx.err("Device not found: " .. args[3]) end
        ctx.out(d.name .. " (" .. d.type .. " / " .. d.category .. "):", "9")
        ctx.out("  " .. table.concat(d.methods, ", "), "8")
    else
        ctx.err("Usage: hw [list | inspect <name>]")
    end
end

builtins.keytest = function(_, ctx)
    ctx.out("Apasa taste pt coduri (q sau Ctrl+C pt iesire)...", "9")
    while true do
        local msg = sys.ipc.recv()
        if msg and msg.topic == "proc.signal" then return end
        if msg and msg.topic == "tty.ready" then
            attachTTY()
        elseif msg and msg.topic == "proc.exit" then
            handleProcExit(msg.payload)
        elseif msg and msg.topic == "tty.input" then
            local p = msg.payload
            ctx.out(string.format("  ev=%-11s p1=%s", tostring(p.ev), tostring(p.p1)), "8")
            if p.ev == "char" and p.p1 == "q" then return end
        end
    end
end

builtins.crash = function()
    error("Simulated shell crash (PID 1 will respawn this shell!)")
end

builtins.reboot   = function() sys.power.reboot() end
builtins.shutdown = function() sys.power.shutdown() end

-- =========================================================================
-- Motor de Executie Pipeline + Redirectionare + Process Groups + sudo
-- =========================================================================
local function resolveExecutable(cmd)
    if type(cmd) ~= "string" or #cmd == 0 then return nil end
    if not cmd:find("[/\\]") and not cmd:find("%.%.") then
        local binPath = "/bin/" .. cmd .. ".lua"
        if sys.fs.exists(binPath) and not sys.fs.isDir(binPath) then return binPath end
    end
    if sys.fs.exists(cmd) and not sys.fs.isDir(cmd) then return cmd end
    return nil
end

local function prepareStages(plan)
    local prepared = {}
    for i = 1, #plan.stages do
        local args = plan.stages[i].args
        local cmd = args[1]

        if cmd == "sudo" then
            local subCmd = args[2]
            if not subCmd then
                return nil, "Usage: sudo <bin_cmd> [args...]  ex: sudo edit /etc/modules.lua"
            end
            if subCmd:find("[/\\]") or subCmd:find("%.%.") then
                return nil, "sudo: only commands from /bin/ are allowed"
            end
            if not hasFsSys then
                return nil, "sudo: shell does not hold 'fs_sys' capability"
            end
            local binPath = "/bin/" .. subCmd .. ".lua"
            if not (sys.fs.exists(binPath) and not sys.fs.isDir(binPath)) then
                return nil, "sudo: command not found in /bin/: " .. tostring(subCmd)
            end
            local sudoCaps = {
                fs_sys = true,
            }

            if subCmd == "top" then
                sudoCaps.proc_inspect = true
                sudoCaps.monitor_read = true
            elseif subCmd == "sysmon" then
                sudoCaps.monitor_read = true
            end

            -- The unified diagnostics application owns orchestration. It receives
            -- signal so it can delegate it only to the service tests that need it.
            if subCmd == "nyx-debug" then
                sudoCaps.signal = true
                sudoCaps.proc_inspect = true
                sudoCaps.monitor_read = true
                sudoCaps.log_read = true
            end

            prepared[i] = {
                kind = "external",
                name = subCmd,
                path = binPath,
                args = { table.unpack(args, 3) },
                caps = sudoCaps,
            }
        elseif builtins[cmd] then
            prepared[i] = {
                kind = "builtin",
                name = cmd,
                fn = builtins[cmd],
                args = args,
            }
        else
            local binPath = resolveExecutable(cmd)
            if not binPath then
                return nil, "Command not found: " .. tostring(cmd)
            end
            -- Least privilege: executabilele din /bin/ pornesc fara capabilitati privilegiate
            prepared[i] = {
                kind = "external",
                name = cmd,
                path = binPath,
                args = { table.unpack(args, 2) },
                caps = cmd == "top" and { proc_inspect = true, monitor_read = true }
                    or (cmd == "sysmon" and { monitor_read = true } or {}),
            }
        end
    end
    return prepared
end

local function executePipeline(plan)
    waitForTTY()
    if not tty then return end

    local function makeTtyStream(defaultFg)
        return {
            isTTY = true,
            write = function(s, col)
                local cur = sys.registry.get("tty")
                if cur then return cur.write(id, s, col or defaultFg or "0", "f") end
                return false
            end,
            writeLine = function(s, col)
                local cur = sys.registry.get("tty")
                if cur then return cur.writeln(id, s, col or defaultFg or "0", "f") end
                return false
            end,
            close = function() return true end,
        }
    end

    local ttyOut = makeTtyStream("0")
    local ttyErr = makeTtyStream("e")

    -- 1. Validare upfront a tuturor stagiilor (fara a trunchia fisiere sau porni procese partial)
    local prepared, prepErr = prepareStages(plan)
    if not prepared then
        ttyErr.writeLine("err: " .. tostring(prepErr))
        return
    end

    -- 2. Cream toate pipe-urile inainte de a deschide redirectionari sau
    -- de a porni procese. O lipsa de quota nu trebuie sa lase un pipeline partial.
    local n = #prepared
    local pipes = {}

    local function closeEndpoint(handle, label)
        if handle == nil then return true end
        local okLookup, closeMethod = pcall(function() return handle.close end)
        if not okLookup or type(closeMethod) ~= "function" then
            return false, tostring(okLookup and "missing close()" or closeMethod)
        end
        local okClose, result, detail = pcall(closeMethod)
        if not okClose then return false, tostring(result) end
        if result == false then return false, tostring(detail or (label .. " close failed")) end
        return true
    end

    local function closeAllShellPipes()
        local errors = {}
        for k = #pipes, 1, -1 do
            local p = pipes[k]
            if p then
                if p.wOpen then
                    local ok, err = closeEndpoint(p.w, "pipe writer")
                    if ok then
                        p.wOpen = false
                    else
                        errors[#errors + 1] = "writer " .. k .. ": " .. tostring(err)
                    end
                end
                if p.rOpen then
                    local ok, err = closeEndpoint(p.r, "pipe reader")
                    if ok then
                        p.rOpen = false
                    else
                        errors[#errors + 1] = "reader " .. k .. ": " .. tostring(err)
                    end
                end
            end
        end
        return #errors == 0, errors
    end

    for i = 1, n - 1 do
        local callOk, r, w, pipeErr = pcall(sys.io.pipe)
        local rOk, rClose = false, nil
        local wOk, wClose = false, nil
        if type(r) == "table" then
            rOk, rClose = pcall(function() return r.close end)
            rOk = rOk and type(rClose) == "function"
        end
        if type(w) == "table" then
            wOk, wClose = pcall(function() return w.close end)
            wOk = wOk and type(wClose) == "function"
        end
        if not callOk or not rOk or not wOk then
            local partialCleanupErrors = {}
            if rOk then
                local ok, err = closeEndpoint(r, "partial pipe reader")
                if not ok then partialCleanupErrors[#partialCleanupErrors + 1] = "reader: " .. tostring(err) end
            end
            if wOk then
                local ok, err = closeEndpoint(w, "partial pipe writer")
                if not ok then partialCleanupErrors[#partialCleanupErrors + 1] = "writer: " .. tostring(err) end
            end
            local cleanupOk, cleanupErrors = closeAllShellPipes()
            local reason = not callOk and tostring(r)
                or (type(w) == "string" and w)
                or (type(pipeErr) == "string" and pipeErr)
                or (not rOk and "pipe returned an invalid reader handle")
                or "pipe returned an invalid writer handle"
            ttyErr.writeLine("err: cannot allocate pipeline pipe " .. tostring(i)
                .. ": " .. tostring(reason))
            for _, item in ipairs(partialCleanupErrors) do cleanupErrors[#cleanupErrors + 1] = item end
            if not cleanupOk or #cleanupErrors > 0 then
                ttyErr.writeLine("err: pipe allocation rollback had cleanup errors: "
                    .. table.concat(cleanupErrors, "; "))
            end
            return
        end
        pipes[i] = { r = r, w = w, rOpen = true, wOpen = true }
    end

    local function closeShellRead(idx)
        local p = pipes[idx]
        if p and p.rOpen then
            local ok, err = closeEndpoint(p.r, "pipe reader")
            if ok then
                p.rOpen = false
            else
                ttyErr.writeLine("err: pipe reader cleanup: " .. tostring(err))
            end
        end
    end
    local function closeShellWrite(idx)
        local p = pipes[idx]
        if p and p.wOpen then
            local ok, err = closeEndpoint(p.w, "pipe writer")
            if ok then
                p.wOpen = false
            else
                ttyErr.writeLine("err: pipe writer cleanup: " .. tostring(err))
            end
        end
    end

    -- 3. Abia dupa rezervarea completa a pipe-urilor deschidem redirectionarea.
    local finalOut = ttyOut
    local fileHandle = nil
    if plan.redirect then
        local openOk, h, oerr = pcall(sys.fs.open, plan.redirect.path, plan.redirect.mode)
        if not openOk or not h then
            local cleanupOk, cleanupErrors = closeAllShellPipes()
            ttyErr.writeLine("err: Cannot open " .. plan.redirect.path .. ": "
                .. tostring(openOk and oerr or h))
            if not cleanupOk then
                ttyErr.writeLine("err: pipe cleanup after redirection failure: "
                    .. table.concat(cleanupErrors, "; "))
            end
            return
        end
        fileHandle = h
        local autoFlush = plan.background and type(h.flush) == "function"
        finalOut = {
            write = function(s)
                local ok, werr = pcall(h.write, tostring(s))
                if not ok then return false, tostring(werr) end
                if autoFlush then pcall(h.flush) end
                return true
            end,
            writeLine = function(s)
                local ok, werr = pcall(h.write, tostring(s or "") .. "\n")
                if not ok then return false, tostring(werr) end
                if autoFlush then pcall(h.flush) end
                return true
            end,
            close = function()
                local ok, result, detail = pcall(h.close)
                if not ok then return false, tostring(result) end
                if result == false then return false, tostring(detail or "redirect close failed") end
                return true
            end,
        }
    end

    -- 4. Trecerea 1: pornim toate stagiile externe mai intai (activeaza backpressure >64KB pe builtin | extern)
    local spawnedPids = {}
    local spawnFailed = false

    for i = 1, n do
        local st = prepared[i]
        if st.kind == "external" then
            local stageIn  = (i > 1) and pipes[i - 1].r or nil
            local stageOut = (i < n) and pipes[i].w or finalOut
            local spawnOk, cpid, serr = pcall(sys.proc.spawn, st.name, st.path, {
                tty = id,
                caps = st.caps,
                io = { stdin = stageIn, stdout = stageOut, stderr = ttyErr },
                args = st.args,
            })
            if not spawnOk then
                serr = cpid
                cpid = nil
            end
            if i > 1 then closeShellRead(i - 1) end
            if i < n then closeShellWrite(i) end
            if not cpid then
                ttyErr.writeLine("err: " .. tostring(serr))
                spawnFailed = true
                closeAllShellPipes()

                -- A partially-created pipeline is not a valid job. Kill every
                -- child that was launched earlier and release its pipe refs.
                local rollbackFailures = {}
                local rollbackErrors = {}
                for _, startedPid in ipairs(spawnedPids) do
                    if sys.proc.isAlive(startedPid) then
                        local killCallOk, killSent, killErr = pcall(sys.proc.kill,
                            startedPid, sys.signals.SIGKILL)
                        if (not killCallOk or not killSent) and sys.proc.isAlive(startedPid) then
                            rollbackErrors[startedPid] = tostring(killErr or killSent or "kill rejected")
                            pcall(sys.proc.wait, startedPid, 0)
                            local retryOk, retrySent, retryErr = pcall(sys.proc.kill,
                                startedPid, sys.signals.SIGKILL)
                            if not retryOk or not retrySent then
                                rollbackErrors[startedPid] = tostring(retryErr or retrySent or rollbackErrors[startedPid])
                            end
                        end
                    end
                end
                for _, startedPid in ipairs(spawnedPids) do
                    pcall(sys.proc.wait, startedPid, 0)
                    if sys.proc.isAlive(startedPid) then
                        rollbackFailures[#rollbackFailures + 1] = tostring(startedPid)
                            .. " (" .. tostring(rollbackErrors[startedPid] or "still alive") .. ")"
                    end
                end
                if #rollbackFailures > 0 then
                    ttyErr.writeLine("err: pipeline rollback incomplete for PID(s): "
                        .. table.concat(rollbackFailures, ", "))
                end
                spawnedPids = {}
                if fileHandle then
                    pcall(fileHandle.close)
                    fileHandle = nil
                end
                break
            end
            spawnedPids[#spawnedPids + 1] = cpid
        end
    end

    -- 5. Trecerea 2: rulam stagiile built-in (daca nu a esuat pornirea vreunui binar)
    if not spawnFailed then
        if #spawnedPids > 0 and not plan.background and tty then
            tty.attach(id, spawnedPids[#spawnedPids], spawnedPids)
        end
        for i = 1, n do
            local st = prepared[i]
            if st.kind == "builtin" then
                if st.name == "crash" then
                    closeAllShellPipes()
                    if fileHandle then pcall(fileHandle.close) end
                    builtins.crash()
                end
                local stageIn  = (i > 1) and pipes[i - 1].r or nil
                local stageOut = (i < n) and pipes[i].w or finalOut
                local ctx = {
                    stdin = stageIn,
                    stdout = stageOut,
                    stderr = ttyErr,
                    out = function(s, col) return stageOut.writeLine(s, col) end,
                    err = function(s) return ttyErr.writeLine("err: " .. tostring(s)) end,
                }
                local ok, rerr = xpcall(function()
                    st.fn(st.args, ctx)
                end, function(e) return tostring(e) end)
                if not ok then ttyErr.writeLine("err: Runtime: " .. tostring(rerr)) end
                if i > 1 then closeShellRead(i - 1) end
                if i < n then closeShellWrite(i) end
            end
        end
    end

    closeAllShellPipes()

    -- 6. Finalizare foreground / background
    if plan.background then
        if #spawnedPids > 0 then
            ttyOut.writeLine("[bg PID " .. table.concat(spawnedPids, ",") .. "]", "8")
            if fileHandle then
                local pidSet = {}
                local aliveCount = 0
                for _, pid in ipairs(spawnedPids) do
                    if sys.proc.isAlive(pid) then
                        pidSet[pid] = true
                        aliveCount = aliveCount + 1
                    end
                end
                if aliveCount > 0 then
                    bgJobs[#bgJobs + 1] = {
                        pids = pidSet,
                        remaining = aliveCount,
                        fileHandle = fileHandle,
                    }
                    fileHandle = nil
                else
                    pcall(fileHandle.close)
                end
            end
        elseif fileHandle then
            pcall(fileHandle.close)
        end
    else
        if #spawnedPids > 0 then
            if tty then tty.attach(id, spawnedPids[#spawnedPids], spawnedPids) end
            local results = waitForeground(spawnedPids)
            for _, pid in ipairs(spawnedPids) do
                local r = results[pid]
                if r and r.ok == false and r.code == 130 then
                    if tty then tty.writeln(id, "^C", "e", "f") end
                end
            end
        end

        if tty and tty.leaveAltScreen then tty.leaveAltScreen(id) end
        attachTTY()
        if fileHandle then pcall(fileHandle.close) end
    end
end

-- =========================================================================
-- Tab-Completion Contextual (Comenzi, /bin, svc, hw, Cai VFS)
-- =========================================================================
local function listBinCommands()
    local cmds = {}
    local items = sys.fs.list("/bin")
    if type(items) == "table" then
        for _, name in ipairs(items) do
            local base = name:match("^(.+)%.lua$")
            if base and #base > 0 then
                cmds[base] = true
            end
        end
    end
    return cmds
end

local function filterSortedPrefix(candidates, prefix, appendOnSingle)
    local out = {}
    for _, c in ipairs(candidates) do
        if #prefix == 0 or c:sub(1, #prefix) == prefix then
            out[#out + 1] = c
        end
    end
    table.sort(out)
    local disp = {}
    for i = 1, #out do disp[i] = out[i] end
    if #out == 1 and appendOnSingle then
        out[1] = out[1] .. appendOnSingle
    end
    return out, disp
end

local function completeVfsPath(tok, dirsOnly, inQuote)
    local dirPart, basePart = tok:match("^(.*[/\\])([^/\\]*)$")
    if not dirPart then
        dirPart = ""
        basePart = tok
    end
    local lookupDir = (dirPart == "") and "." or dirPart
    local items = sys.fs.list(lookupDir)
    if type(items) ~= "table" then return {}, {} end

    local resolvedDir = sys.fs.resolve(lookupDir)
    local matches, disp = {}, {}
    for _, name in ipairs(items) do
        if #basePart == 0 or name:sub(1, #basePart) == basePart then
            local full = (resolvedDir == "/") and ("/" .. name) or (resolvedDir .. "/" .. name)
            local isD = sys.fs.isDir(full)
            if not dirsOnly or isD then
                local suffix = isD and "/" or ""
                matches[#matches + 1] = dirPart .. name .. suffix
                disp[#disp + 1] = name .. suffix
            end
        end
    end
    -- Sortam sincron matches si disp
    if #matches > 1 then
        local idx = {}
        for i = 1, #matches do idx[i] = i end
        table.sort(idx, function(a, b) return matches[a] < matches[b] end)
        local sm, sd = {}, {}
        for i = 1, #idx do
            sm[i] = matches[idx[i]]
            sd[i] = disp[idx[i]]
        end
        matches, disp = sm, sd
    elseif #matches == 1 and not inQuote and matches[1]:sub(-1) ~= "/" then
        matches[1] = matches[1] .. " "
    end
    return matches, disp
end

local function shellCompleter(buf, pos)
    local before = buf:sub(1, pos)

    -- Gasim ultimul segment al pipeline-ului (dupa ultimul '|' necotat)
    local segStart = 1
    local quote = nil
    for i = 1, #before do
        local c = before:sub(i, i)
        if quote then
            if c == quote then quote = nil end
        else
            if c == '"' or c == "'" then
                quote = c
            elseif c == "|" then
                segStart = i + 1
            end
        end
    end

    local seg = before:sub(segStart)
    -- Determinam inceputul cuvantului curent din seg
    local wordStart = #seg + 1
    local inQuote = (quote ~= nil)
    if inQuote then
        -- Cautam ghilimeaua de deschidere
        for i = #seg, 1, -1 do
            if seg:sub(i, i) == quote then
                wordStart = i + 1
                break
            end
        end
    else
        local i = #seg
        while i >= 1 and not seg:sub(i, i):match("[%s|>&]") do
            i = i - 1
        end
        wordStart = i + 1
    end

    local replaceStart = segStart + wordStart - 1
    local curTok = seg:sub(wordStart)
    local prefixSeg = seg:sub(1, wordStart - 1)

    -- Extragem cuvintele anterioare din segmentul curent
    local prevWords = {}
    local afterRedirect = false
    for w in prefixSeg:gmatch("%S+") do
        if w == ">" or w == ">>" then
            afterRedirect = true
        else
            afterRedirect = false
            prevWords[#prevWords + 1] = w:gsub("^[\"']", ""):gsub("[\"']$", "")
        end
    end

    -- 1. Dupa redirectionare > / >> -> cale VFS
    if afterRedirect then
        local m, d = completeVfsPath(curTok, false, inQuote)
        return replaceStart, m, d
    end

    -- 2. Pozitie de comanda (primul cuvant din segment)
    if #prevWords == 0 then
        if curTok:find("[/\\]") or curTok:sub(1, 1) == "." then
            local m, d = completeVfsPath(curTok, false, inQuote)
            return replaceStart, m, d
        end
        local set = listBinCommands()
        for name in pairs(builtins) do set[name] = true end
        set["sudo"] = true
        local list = {}
        for name in pairs(set) do list[#list + 1] = name end
        local m, d = filterSortedPrefix(list, curTok, inQuote and "" or " ")
        return replaceStart, m, d
    end

    local cmd = prevWords[1]

    -- 3. Primul argument dupa sudo -> doar comenzi din /bin/
    if cmd == "sudo" and #prevWords == 1 then
        local set = listBinCommands()
        local list = {}
        for name in pairs(set) do list[#list + 1] = name end
        local m, d = filterSortedPrefix(list, curTok, inQuote and "" or " ")
        return replaceStart, m, d
    end

    -- 4. Subcomenzi & servicii pentru svc
    if cmd == "svc" then
        if #prevWords == 1 then
            local m, d = filterSortedPrefix({ "list", "start", "stop", "restart" }, curTok, " ")
            return replaceStart, m, d
        elseif #prevWords == 2 and (prevWords[2] == "start" or prevWords[2] == "stop" or prevWords[2] == "restart") then
            local ok, svcs = sys.ipc.call("supervisor", "list", nil, 0.5)
            if ok and type(svcs) == "table" then
                local names = {}
                for _, s in ipairs(svcs) do names[#names + 1] = s.name end
                local m, d = filterSortedPrefix(names, curTok, " ")
                return replaceStart, m, d
            end
            return replaceStart, {}, {}
        end
    end

    -- 5. Subcomenzi & periferice pentru hw
    if cmd == "hw" then
        if #prevWords == 1 then
            local m, d = filterSortedPrefix({ "list", "inspect" }, curTok, " ")
            return replaceStart, m, d
        elseif #prevWords == 2 and prevWords[2] == "inspect" then
            local names = {}
            for _, dev in ipairs(sys.hal.list()) do names[#names + 1] = dev.name end
            local m, d = filterSortedPrefix(names, curTok, " ")
            return replaceStart, m, d
        end
    end

    -- 6. Implicit: completare cai VFS (pentru cd doar directoare)
    local dirsOnly = (cmd == "cd")
    local m, d = completeVfsPath(curTok, dirsOnly, inQuote)
    return replaceStart, m, d
end

-- Banner de start
local shellMode = hasFsSys and "ADMIN" or "USER"
tty.writeln(id, tostring(sys.version) .. " TTY" .. id .. " [" .. shellMode .. "] | 'help' | Tab | F5-F8/Click", "5", "f")

local history = {}
-- fs_sys grants system-file maintenance, not unrestricted kernel root.
local promptPrefix = hasFsSys and "admin@nyxos:" or "user@nyxos:"
local promptSuffix = hasFsSys and "# " or "$ "

while true do
    drainBgExits()
    drainStaleTtyReady()
    waitForTTY()
    if tty then
        tty.write(id, promptPrefix .. sys.proc.getCwd() .. promptSuffix, "9", "f")
        local line, status = tty.readLine(id, sys, history, onShellIpc, shellCompleter)
        if status == "reattach" then
            attachTTY()
            waitForTTY()
        elseif line and #line > 0 then
            local plan, perr = parsePipeline(line)
            if not plan then
                if perr and tty then tty.writeln(id, "err: " .. perr, "e", "f") end
            else
                waitForTTY()
                executePipeline(plan)
            end
        end
    end
end
