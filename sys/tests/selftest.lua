-- /sys/tests/selftest.lua | NyxOS Comprehensive Self-Test Suite v1.3
-- Acopera: Ring 0 Sandbox, Procese & Semnale POSIX, IPC/RPC/Registry, Mutex-uri,
--          Pipe-uri (>64KB backpressure & EPIPE), VFS (/, /tmp, /proc, /dev),
--          Resource Manager, recovery VFS, librarii /lib, Izolare TTY si binare userspace.
-- Utilizare: /tmp/selftest.lua [-q]   (-q afiseaza doar erorile si rezumatul)

local sys = ...
local rawArgs = { select(2, ...) }
local quiet = false
for _, a in ipairs(rawArgs) do
    if a == "-q" or a == "--quiet" then quiet = true end
end

local me = sys.proc.self()
local myTty = me.tty or 1
local TMP_DIR = "/tmp/_nyx_selftest_" .. tostring(me.pid)

local totalPass, totalFail, totalSkip = 0, 0, 0
local failedList = {}
local skippedList = {}

local function out(msg, col)
    sys.io.writeLine(tostring(msg or ""), col or "0")
end

local function section(title)
    if not quiet then
        out("=== " .. title .. " ===", "9")
    end
end

local function check(name, cond, detail)
    if cond then
        totalPass = totalPass + 1
        if not quiet then
            out("  [PASS] " .. name, "5")
        end
    else
            totalFail = totalFail + 1
            local line = "  [FAIL] " .. name .. (detail and (" -> " .. tostring(detail)) or "")
            failedList[#failedList + 1] = name .. (detail and (" (" .. tostring(detail) .. ")") or "")
            out(line, "e")
    end
end

local function skip(name, reason)
    totalSkip = totalSkip + 1
    skippedList[#skippedList + 1] = name .. (reason and (" (" .. tostring(reason) .. ")") or "")
    if not quiet then
        out("  [SKIP] " .. name .. (reason and (" (" .. tostring(reason) .. ")") or ""), "4")
    end
end

local function writeHelper(filename, code)
    local path = TMP_DIR .. "/" .. filename
    local h, err = sys.fs.open(path, "w")
    if not h then return nil, err end
    h.write(code)
    h.close()
    return path
end

local function findProc(pid)
    for _, p in ipairs(sys.proc.list()) do
        if p.pid == pid then return p end
    end
    return nil
end

local function waitUntil(predFn, maxSec)
    local deadline = sys.time.uptime() + (maxSec or 1.5)
    while sys.time.uptime() < deadline do
        if predFn() then return true end
        sys.proc.sleep(0.05)
    end
    return predFn()
end

-- =========================================================================
-- 1. Ring 0 Sandbox, Proxy-uri Tamper-Proof & Capabilitati
-- =========================================================================
local function testSandboxAndSecurity()
    section("1. Ring 0 Sandbox & Security")

    check("sys.version present", type(sys.version) == "string" and #sys.version > 0, sys.version)
    local monotonicA = sys.time and sys.time.monotonic and sys.time.monotonic() or nil
    local monotonicB = sys.time and sys.time.uptime and sys.time.uptime() or nil
    local clockDiagnostics = sys.time and sys.time.diagnostics and sys.time.diagnostics() or nil
    check("monotonic time API is exposed and non-decreasing",
        type(monotonicA) == "number" and type(monotonicB) == "number"
        and monotonicB >= monotonicA and type(clockDiagnostics) == "table"
        and clockDiagnostics.source == "os.clock")
    check("ordinary shell command does not hold kernel root", sys.proc.hasCap(me.pid, "root") ~= true)
    -- The shell itself receives fs_unmount from /etc/modules.lua, but it
    -- deliberately starts ordinary /bin commands with caps = {}. Do not
    -- mistake the command's least-privilege profile for the shell's profile.
    check("selftest does not inherit the shell's unmount authority",
        sys.proc.hasCap(me.pid, "fs_unmount") ~= true)
    local customMountOk, customMountErr = pcall(sys.fs.mount, "/tmp/_nyx_selftest_mount", "test", {})
    check("custom VFS driver mounts remain root-only",
        customMountOk == false and tostring(customMountErr):find("root", 1, true) ~= nil,
        customMountErr)
    local coreUnmountOk, coreUnmountResult = pcall(sys.fs.unmount, "/tmp")
    local deniedByCapability = not coreUnmountOk
        and tostring(coreUnmountResult):find("missing capability 'fs_unmount'", 1, true) ~= nil
    local deniedByCoreVfs = coreUnmountOk and coreUnmountResult == false
    check("core VFS mounts remain protected from unmount",
        deniedByCapability or deniedByCoreVfs,
        tostring(coreUnmountResult))
    check("getmetatable('') == nil", getmetatable("") == nil)
    check("getmetatable(123) == nil", getmetatable(123) == nil)
    check("getmetatable(fn) == nil", getmetatable(function() end) == nil)

    local uTbl = setmetatable({}, { __index = { x = 7 } })
    check("getmetatable(userTable) works", type(getmetatable(uTbl)) == "table" and uTbl.x == 7)

    check("sys __newindex blocked", not pcall(function() sys.hack = 1 end))
    check("rawset(sys) blocked", not pcall(rawset, sys, "hack", 1))
    check("rawset(sys.keys) blocked", not pcall(rawset, sys.keys, "hack", 1))
    check("table.insert(sys.keys) blocked", not pcall(table.insert, sys.keys, 1))
    check("table.remove(sys.keys) blocked", not pcall(table.remove, sys.keys, 1))
    check("table.sort(sys.keys) blocked", not pcall(table.sort, sys.keys))

    local fnBin, errBin = load("\27LuaQ\0", "bin", "b")
    check("load() blocks binary bytecode", fnBin == nil, errBin)

    local fnTxt = load("return 2 + 3", "txt", "t")
    check("load() compiles Lua text", type(fnTxt) == "function" and fnTxt() == 5)

    local spBad, spErr = sys.proc.spawn("bad", function() end)
    check("spawn(function) blocked", spBad == nil, spErr)
    local quotaBeforeInvalidSpawn = sys.monitor.snapshot().quotas.usage.processes or 0
    local badIoPid, badIoErr = sys.proc.spawn("t_bad_io", "/bin/grep.lua", { io = true })
    local badArgsPid, badArgsErr = sys.proc.spawn("t_bad_args", "/bin/grep.lua", { args = { sys } })
    local badCapsPid, badCapsErr = sys.proc.spawn("t_bad_caps", "/bin/grep.lua", { caps = { root = true } })
    local quotaAfterInvalidSpawn = sys.monitor.snapshot().quotas.usage.processes or 0
    check("invalid spawn options and non-data arguments are rejected before quota reservation",
        badIoPid == nil and badArgsPid == nil and badCapsPid == nil
        and quotaBeforeInvalidSpawn == quotaAfterInvalidSpawn,
        tostring(badIoErr) .. "; " .. tostring(badArgsErr) .. "; " .. tostring(badCapsErr))

    -- Escaladare prioritate REALTIME prin string si prin constanta numerica + non-mutare opts
    local pSleep = writeHelper("sleep_rt.lua", "local s = ...; s.proc.sleep(1.0)")
    local callerOpts = { priority = "REALTIME" }
    local pidRtStr = sys.proc.spawn("t_rt_str", pSleep, callerOpts)
    local infoStr = pidRtStr and findProc(pidRtStr) or nil
    if pidRtStr then sys.proc.kill(pidRtStr, sys.signals.SIGKILL); sys.proc.wait(pidRtStr, 1) end
    check("spawn('REALTIME') denied without root",
        pidRtStr ~= nil and infoStr ~= nil and infoStr.priority == sys.priority.NORMAL,
        infoStr and ("prio=" .. tostring(infoStr.priority)) or "no proc")
    check("spawn() does not mutate caller opts", callerOpts.priority == "REALTIME" and callerOpts.ppid == nil)

    local pidRtNum = sys.proc.spawn("t_rt_num", pSleep, { priority = sys.priority.REALTIME })
    local infoNum = pidRtNum and findProc(pidRtNum) or nil
    local okSetRt = pidRtNum and sys.proc.setPriority(pidRtNum, sys.priority.REALTIME)
    local okSetIdle = pidRtNum and sys.proc.setPriority(pidRtNum, sys.priority.IDLE)
    local infoIdle = pidRtNum and findProc(pidRtNum) or nil
    if pidRtNum then sys.proc.kill(pidRtNum, sys.signals.SIGKILL); sys.proc.wait(pidRtNum, 1) end
    check("spawn(PRIORITY.REALTIME) & setPriority(RT) denied",
        infoNum ~= nil and infoNum.priority == sys.priority.NORMAL and not okSetRt)
    check("setPriority(IDLE) allowed on own child",
        okSetIdle == true and infoIdle ~= nil and infoIdle.priority == sys.priority.IDLE)

    -- Anti-forgery yield __pipe__ / __pipe_write__ / tip invalid / __pairs ostil in Ring 0
    local pForgeR = writeHelper("forge_r.lua", 'coroutine.yield("__pipe__", {})')
    local pidFR = sys.proc.spawn("t_forge_r", pForgeR)
    local okFR, codeFR, errFR = sys.proc.wait(pidFR, 2)
    check("Forged __pipe__ yield killed", okFR == false and codeFR == 1 and tostring(errFR):find("forged") ~= nil, errFR)

    local pForgeW = writeHelper("forge_w.lua", 'coroutine.yield("__pipe_write__", {})')
    local pidFW = sys.proc.spawn("t_forge_w", pForgeW)
    local okFW, codeFW, errFW = sys.proc.wait(pidFW, 2)
    check("Forged __pipe_write__ yield killed", okFW == false and codeFW == 1 and tostring(errFW):find("forged") ~= nil, errFW)

    local pBadY = writeHelper("bad_yield.lua", "coroutine.yield(12345)")
    local pidBY = sys.proc.spawn("t_bady", pBadY)
    local okBY, _, errBY = sys.proc.wait(pidBY, 2)
    check("Invalid yield filter type killed", okBY == false and tostring(errBY):find("Invalid yield") ~= nil, errBY)

    local pPairs2 = writeHelper("hostile_pairs.lua", [[
        local s = ...
        local triggered = false
        local filt = setmetatable({ __ipc__ = true }, {
            __pairs = function() triggered = true; error("RING0_LEAK") end
        })
        s.ipc.send(s.proc.self().ppid, "ready_pairs", true)
        s.proc.yield(filt)
        s.proc.exit(triggered and 99 or 0)
    ]])
    local pidPr = sys.proc.spawn("t_pairs", pPairs2)
    local mPr = sys.ipc.recv(2, "ready_pairs")
    if pidPr then sys.ipc.send(pidPr, "wake_pairs", true) end
    local okPr, codePr = sys.proc.wait(pidPr, 2)
    check("Hostile __pairs in yield filter bypassed via next()",
        mPr ~= nil and okPr == true and codePr == 0, "ok=" .. tostring(okPr) .. " code=" .. tostring(codePr))

    -- Verificare capabilitati in copil strict neprivilegiat (caps = {})
    local pCaps = writeHelper("caps_check.lua", [[
        local s = ...
        local failures = {}
        local function mustDeny(label, fn)
            local ok, r1, r2 = pcall(fn)
            if ok and r1 ~= false and r1 ~= nil then
                failures[#failures + 1] = label
            end
        end
        mustDeny("power.reboot", function() return s.power.reboot() end)
        mustDeny("power.shutdown", function() return s.power.shutdown() end)
        mustDeny("hal.term", function() return s.hal.term() end)
        mustDeny("hal.turtle", function() return s.hal.turtle() end)
        mustDeny("hal.redstone", function() return s.hal.redstone() end)
        mustDeny("hal.http", function() return s.hal.http() end)
        mustDeny("hal.diagnose", function() return s.hal.diagnose("unknown") end)
        mustDeny("lib.reload", function() return s.lib.reload("fmt") end)
        mustDeny("fs.mount", function() return s.fs.mount("/tmp/m", "x", {}) end)
        mustDeny("fs.unmount", function() return s.fs.unmount("/tmp") end)
        local okCap1, errCap1 = s.proc.hasCap(1, "root")
        if okCap1 ~= false then failures[#failures + 1] = "hasCap(1)" end
        local devs = s.hal.list()
        if #devs > 0 then
            local okCall = s.hal.call(devs[1].name, "noSuchMethod")
            if okCall ~= false then failures[#failures + 1] = "hal.call" end
            local okClaim = s.hal.claim(devs[1].name)
            if okClaim ~= false then failures[#failures + 1] = "hal.claim" end
        end
        if #failures > 0 then
            s.io.writeLine(table.concat(failures, ","))
            s.proc.exit(1)
        end
        s.proc.exit(0)
    ]])
    local rC, wC = sys.io.pipe()
    local pidC = sys.proc.spawn("t_caps", pCaps, { caps = {}, io = { stdout = wC, stderr = wC } })
    wC.close()
    local outC = rC.readAll()
    rC.close()
    local okC, codeC = sys.proc.wait(pidC, 2)
    check("Unprivileged child denied all privileged syscalls & HAL",
        okC == true and codeC == 0, outC)
end

-- =========================================================================
-- 2. Procese, Semnale POSIX, wait() & Timere in SIGSTOP
-- =========================================================================
local function testProcessesAndSignals()
    section("2. Processes, POSIX Signals & Timers")

    -- Exit code + argumente
    local pArgs = writeHelper("args_exit.lua", [[
        local s, a, b = ...
        if a == "hello" and b == "42" then s.proc.exit(42) end
        s.proc.exit(99)
    ]])
    local pidA = sys.proc.spawn("t_args", pArgs, { args = { "hello", "42" } })
    local okA, codeA = sys.proc.wait(pidA, 2)
    check("spawn args + sys.proc.exit(42)", okA == false and codeA == 42, "code=" .. tostring(codeA))

    -- Crash runtime in copil nu afecteaza parintele
    local pErr = writeHelper("crash_child.lua", 'error("BOOM_TEST")')
    local pidE = sys.proc.spawn("t_err", pErr)
    local okE, codeE, errE = sys.proc.wait(pidE, 2)
    check("Child runtime error isolated & captured",
        okE == false and codeE == 1 and tostring(errE):find("BOOM_TEST") ~= nil, errE)

    -- wait() timeout
    local pLong = writeHelper("long_sleep.lua", "local s = ...; s.proc.sleep(5)")
    local pidL = sys.proc.spawn("t_long", pLong)
    local okW, codeW, errW = sys.proc.wait(pidL, 0.05)
    check("wait(pid, timeout) returns timeout", okW == nil and errW == "timeout", errW)
    sys.proc.kill(pidL, sys.signals.SIGKILL)
    local okL2, codeL2 = sys.proc.wait(pidL, 2)
    check("SIGKILL terminates child (code 137)", okL2 == false and codeL2 == 137, codeL2)

    -- Protectie PID 1 + netrapabilitate SIGKILL/SIGSTOP
    local okP1K = sys.proc.signal(1, sys.signals.SIGKILL)
    local okP1S = sys.proc.signal(1, sys.signals.SIGSTOP)
    local okP1T = sys.proc.signal(1, sys.signals.SIGTERM)
    check("PID 1 protected against SIGKILL/SIGSTOP/SIGTERM",
        okP1K == false and okP1S == false and okP1T == false)
    check("SIGKILL & SIGSTOP cannot be trapped",
        sys.proc.trap(sys.signals.SIGKILL, true) == false and sys.proc.trap(sys.signals.SIGSTOP, true) == false)

    -- Trap SIGINT & SIGTERM
    local pTrap = writeHelper("trap_sig.lua", [[
        local s = ...
        s.proc.trap(s.signals.SIGINT, true)
        s.proc.trap(s.signals.SIGTERM, true)
        s.ipc.send(s.proc.self().ppid, "trap_ready", true)
        local m1 = s.ipc.recv(2, "proc.signal")
        local m2 = s.ipc.recv(2, "proc.signal")
        if m1 and m2 and m1.payload.signal == s.signals.SIGINT and m2.payload.signal == s.signals.SIGTERM then
            s.proc.exit(0)
        end
        s.proc.exit(1)
    ]])
    local pidTr = sys.proc.spawn("t_trap", pTrap)
    local mTr = sys.ipc.recv(2, "trap_ready")
    if mTr then
        sys.proc.signal(pidTr, sys.signals.SIGINT)
        sys.proc.signal(pidTr, sys.signals.SIGTERM)
    end
    local okTr, codeTr = sys.proc.wait(pidTr, 2)
    check("Trapped SIGINT & SIGTERM delivered via IPC", okTr == true and codeTr == 0, codeTr)

    -- Untrapped SIGTERM -> 143
    local pidUt = sys.proc.spawn("t_untrap", pLong)
    sys.proc.signal(pidUt, sys.signals.SIGTERM)
    local okUt, codeUt = sys.proc.wait(pidUt, 2)
    check("Untrapped SIGTERM exits with 143", okUt == false and codeUt == 143, codeUt)

    -- Self SIGKILL opreste executia imediat (fara leak post-kill)
    local leakFileK = TMP_DIR .. "/self_kill_leak"
    local pSK = writeHelper("self_kill.lua", [[
        local s, marker = ...
        s.proc.kill(s.proc.self().pid, s.signals.SIGKILL)
        local f = s.fs.open(marker, "w")
        if f then f.write("LEAK"); f.close() end
    ]])
    local pidSK = sys.proc.spawn("t_sk", pSK, { args = { leakFileK } })
    local okSK, codeSK = sys.proc.wait(pidSK, 2)
    check("Self SIGKILL stops immediately (code 137, no leak)",
        okSK == false and codeSK == 137 and not sys.fs.exists(leakFileK),
        "code=" .. tostring(codeSK) .. " leak=" .. tostring(sys.fs.exists(leakFileK)))

    -- Self SIGTERM (netrapat) opreste executia imediat
    local leakFileT = TMP_DIR .. "/self_term_leak"
    local pST = writeHelper("self_term.lua", [[
        local s, marker = ...
        s.proc.signal(s.proc.self().pid, s.signals.SIGTERM)
        local f = s.fs.open(marker, "w")
        if f then f.write("LEAK"); f.close() end
    ]])
    local pidST = sys.proc.spawn("t_st", pST, { args = { leakFileT } })
    local okST, codeST = sys.proc.wait(pidST, 2)
    check("Self SIGTERM stops immediately (code 143, no leak)",
        okST == false and codeST == 143 and not sys.fs.exists(leakFileT),
        "code=" .. tostring(codeST) .. " leak=" .. tostring(sys.fs.exists(leakFileT)))

    -- Self SIGSTOP -> SIGCONT fara deadlock
    local pSS = writeHelper("self_stop.lua", [[
        local s = ...
        s.proc.signal(s.proc.self().pid, s.signals.SIGSTOP)
        s.ipc.send(s.proc.self().ppid, "self_stop_done", "OK")
        s.proc.exit(0)
    ]])
    local pidSS = sys.proc.spawn("t_ss", pSS)
    local becameStopped = waitUntil(function()
        local p = findProc(pidSS)
        return p ~= nil and p.state == "stopped"
    end, 1.5)
    sys.proc.signal(pidSS, sys.signals.SIGCONT)
    local okSS, codeSS = sys.proc.wait(pidSS, 2)
    local msgSS = sys.ipc.poll("self_stop_done")
    check("Self SIGSTOP -> SIGCONT resumes cleanly",
        becameStopped and okSS == true and codeSS == 0 and msgSS ~= nil and msgSS.payload == "OK",
        "stopped=" .. tostring(becameStopped) .. " ok=" .. tostring(okSS))

    -- Timer expirat in timpul SIGSTOP se re-emite la SIGCONT (fara deadlock)
    local pTmr = writeHelper("stop_timer.lua", [[
        local s = ...
        s.ipc.send(s.proc.self().ppid, "tmr_start", true)
        s.proc.sleep(0.1)
        s.proc.exit(0)
    ]])
    local pidTm = sys.proc.spawn("t_tmr", pTmr)
    local mTm = sys.ipc.recv(2, "tmr_start")
    sys.proc.sleep(0.05) -- ne asiguram ca e in sleep()
    sys.proc.signal(pidTm, sys.signals.SIGSTOP)
    sys.proc.sleep(0.25) -- lasam timerul de 0.1s sa expire cat timp copilul e oprit
    sys.proc.signal(pidTm, sys.signals.SIGCONT)
    local okTm, codeTm = sys.proc.wait(pidTm, 2)
    check("Timer expired during SIGSTOP wakes process on SIGCONT",
        mTm ~= nil and okTm == true and codeTm == 0, "ok=" .. tostring(okTm) .. " code=" .. tostring(codeTm))
end

-- =========================================================================
-- 3. IPC, Pub/Sub, RPC, Service Registry & Supervisor
-- =========================================================================
local function testIpcAndRegistry()
    section("3. IPC, RPC, Registry & Supervisor")

    -- Blocare topicuri rezervate kernel-ului
    local reserved = { "proc.exit", "proc.signal", "hal.attached", "hal.detached",
        "hal.claimed", "hal.released", "registry.registered", "__rpc_req__", "__rpc_res__", "__forged__" }
    local allBlocked = true
    for _, t in ipairs(reserved) do
        local okS = sys.ipc.send(me.pid, t, {})
        local cntP = sys.ipc.publish(t, {})
        if okS ~= false or cntP ~= 0 then allBlocked = false end
    end
    check("Reserved IPC topics blocked on send & publish", allBlocked)

    -- Filtrare selectiva in mailbox (fara pierderea mesajelor pe alte topicuri)
    sys.ipc.send(me.pid, "st_a", 1)
    sys.ipc.send(me.pid, "st_b", 2)
    local mb = sys.ipc.recv(1, "st_b")
    local ma = sys.ipc.poll("st_a")
    check("Selective recv(topicFilter) preserves other messages",
        mb ~= nil and mb.payload == 2 and ma ~= nil and ma.payload == 1)

    -- Pub/Sub
    sys.ipc.subscribe("st_pubsub")
    local pubCnt = sys.ipc.publish("st_pubsub", "ping")
    local mPub = sys.ipc.poll("st_pubsub")
    sys.ipc.unsubscribe("st_pubsub")
    check("IPC publish/subscribe/unsubscribe", pubCnt >= 1 and mPub ~= nil and mPub.payload == "ping")

    -- RPC + deepFreeze pe registry + anti-hijacking + auto-cleanup la exit
    local svcName = "_st_rpc_" .. tostring(me.pid)
    local pRpc = writeHelper("rpc_srv.lua", [[
        local s, name = ...
        local okReg = s.registry.register(name, { meta = { ver = 1 } })
        s.ipc.send(s.proc.self().ppid, "rpc_up", okReg)
        local req = s.ipc.recv(3, "__rpc_req__")
        if req and req.payload and req.payload.method == "double" then
            s.ipc.reply(req, true, (req.payload.data or 0) * 2)
        end
        s.ipc.recv(3, "rpc_quit")
        s.proc.exit(0)
    ]])
    local pidRpc = sys.proc.spawn("t_rpc", pRpc, { args = { svcName } })
    local mUp = sys.ipc.recv(2, "rpc_up")
    local api = sys.registry.get(svcName)
    local frozenOk = api ~= nil and not pcall(function() api.meta.ver = 99 end)
    local hijackOk = sys.registry.register(svcName, { evil = true })
    local okCall, resCall = sys.ipc.call(svcName, "double", 21, 2)
    local okSpoof = sys.ipc.reply({ from = me.pid, payload = { id = 999999 } }, true, "fake")
    sys.ipc.send(pidRpc, "rpc_quit", true)
    sys.proc.wait(pidRpc, 2)
    local cleaned = (sys.registry.get(svcName) == nil)

    check("Service registry deepFreeze & anti-hijacking",
        mUp ~= nil and mUp.payload == true and frozenOk and hijackOk == false)
    local ttyOwnerBefore, ttyIdentityBefore = sys.registry.owner("tty")
    local ttySquat = sys.registry.register("tty", { fake = true })
    local ttyOwnerAfter, ttyIdentityAfter = sys.registry.owner("tty")
    local supervisorSquat = sys.registry.register("supervisor", { fake = true })
    local reserveUnprivilegedOk = pcall(sys.registry.reserve, "_st_forbidden_reservation", "selftest")
    check("manifest service names and core supervisor registry identity cannot be squatted",
        type(ttyOwnerBefore) == "number" and ttyIdentityBefore == "tty"
        and ttySquat == false and ttyOwnerAfter == ttyOwnerBefore
        and ttyIdentityAfter == ttyIdentityBefore and supervisorSquat == false
        and reserveUnprivilegedOk == false)
    check("RPC call/reply + spoofed reply rejected + auto-unregister",
        okCall == true and resCall == 42 and okSpoof == false and cleaned,
        "res=" .. tostring(resCall) .. " clean=" .. tostring(cleaned))

    local badRegistryName, badRegistryNameErr = sys.registry.register(string.rep("x", 65), {})
    local badRegistryChars = sys.registry.register("invalid/name", {})
    local missingRegistryApi = sys.registry.register("_st_nil_api_" .. tostring(me.pid), nil)
    local hostilePairsCalled = false
    local hostileRegistryApi = setmetatable({ value = true }, {
        __pairs = function()
            hostilePairsCalled = true
            error("registry must not invoke untrusted __pairs")
        end,
    })
    local hostileRegistryOk = sys.registry.register(
        "_st_hostile_api_" .. tostring(me.pid), hostileRegistryApi)
    check("Service registry validates names and requires a supported API value",
        badRegistryName == false and tostring(badRegistryNameErr):find("64 bytes", 1, true) ~= nil
        and badRegistryChars == false and missingRegistryApi == false)
    check("Service registry rejects metatable-bearing APIs without invoking metamethods",
        hostileRegistryOk == false and not hostilePairsCalled)

    -- Child processes inherit the caller's quota profile unless the caller
    -- has the root capability. Derive the effective limit inside the child
    -- rather than relying on an override which an ordinary shell cannot set.
    local registryPrefix = "_st_regq_" .. tostring(me.pid) .. "_"
    local registryQuotaLimit = sys.proc.quotaStats().limits.registry_entries or 0
    if registryQuotaLimit < 1 then
        skip("Registry quota integration", "effective per-process registry quota is disabled")
    else
        local pRegistryQuota = writeHelper("registry_quota.lua", [[
        local s, prefix = ...
        local quota = s.proc.quotaStats()
        local limit = quota and quota.limits and quota.limits.registry_entries
        if type(limit) ~= "number" or limit < 1 or limit % 1 ~= 0 then
            s.proc.exit(2)
        end

        local firstName = prefix .. "1"
        local first = s.registry.register(firstName, { version = 1 })
        local filled = first == true
        for i = 2, limit do
            if s.registry.register(prefix .. tostring(i), { version = i }) ~= true then
                filled = false
                break
            end
            end
            
            -- Updating an owned entry must reuse its lease, even when the
        -- process has consumed its complete registry quota.
        local update = filled and s.registry.register(firstName, { version = limit + 1 })
        local api = s.registry.get(firstName)
        local overflowName = prefix .. "overflow"
        local denied, denyErr = s.registry.register(overflowName, { version = 0 })
        local quotaDenied = denied == false
            and tostring(denyErr):find("Process quota exceeded", 1, true) ~= nil
        local removed = s.registry.unregister(firstName)
        local restored = s.registry.register(overflowName, { version = limit + 2 })
        local restoredApi = s.registry.get(overflowName)

        local ok = filled and update == true and api and api.version == limit + 1
            and quotaDenied and removed == true and restored == true
            and restoredApi and restoredApi.version == limit + 2
        s.proc.exit(ok and 0 or 1)
        ]])
            local pidRegistryQuota = sys.proc.spawn("t_registry_quota", pRegistryQuota, {
                args = { registryPrefix },
            })
            local okRegistryQuota, codeRegistryQuota = sys.proc.wait(pidRegistryQuota, 2)
            check("Registry quota supports full-quota in-place update, bounds new entries, and reuses released capacity",
                okRegistryQuota == true and codeRegistryQuota == 0,
                "wait=" .. tostring(okRegistryQuota) .. " code=" .. tostring(codeRegistryQuota))
            local registryClean = true
            for i = 1, registryQuotaLimit do
                if sys.registry.get(registryPrefix .. tostring(i)) ~= nil then
                    registryClean = false
                    break
                end
            end
            registryClean = registryClean and sys.registry.get(registryPrefix .. "overflow") == nil
            check("Registry quota leases are released on process exit", registryClean)
        end

    -- Supervisor RPC (PID 1): list permis, mutare refuzata fara 'signal'
    local okSup, supList = sys.ipc.call("supervisor", "list", nil, 2)
    local hasTtySvc, ttyHealthFields = false, false
    if okSup and type(supList) == "table" then
        for _, s in ipairs(supList) do
            if s.name == "tty" and s.status == "running" then
                hasTtySvc = true
                ttyHealthFields = type(s.health) == "string"
                    and type(s.uptime) == "number" and s.uptime >= 0
                    and type(s.restartAttempt) == "number"
                    and type(s.restartPolicy) == "string"
            end
        end
    end
    check("Supervisor RPC list returns running tty", okSup == true and hasTtySvc)
    check("Supervisor reports service health and lifecycle metrics", ttyHealthFields)

    local pSupDeny = writeHelper("sup_deny.lua", [[
        local s = ...
        local ok, res = s.ipc.call("supervisor", "stop", "tty", 2)
        s.proc.exit((ok == false and tostring(res):find("Permission denied") ~= nil) and 0 or 1)
    ]])
    local pidSD = sys.proc.spawn("t_sup_deny", pSupDeny, { caps = {} })
    local okSD, codeSD = sys.proc.wait(pidSD, 2)
    check("Supervisor RPC stop denied without 'signal' cap", okSD == true and codeSD == 0, codeSD)
end

-- =========================================================================
-- 4. Kernel Mutex (Contention, Auto-Release on Kill, SIGSTOP-safe Handoff)
-- =========================================================================
local function testLocks()
    section("4. Kernel Mutexes")

    local lk1 = "_st_lk1_" .. tostring(me.pid)
    check("lock acquire & re-acquire denied",
        sys.lock.acquire(lk1) == true and sys.lock.acquire(lk1) == false)
    local overlongLockOk, overlongLockErr = sys.lock.acquire(string.rep("x", 65))
    check("lock names are bounded and reject control characters",
        overlongLockOk == false and tostring(overlongLockErr):find("64 bytes", 1, true) ~= nil
        and select(1, sys.lock.acquire("bad\nlock")) == false)

    local lkQuotaPrefix = "_st_lq_" .. tostring(me.pid) .. "_"
    local lockQuotaLimit = sys.proc.quotaStats().limits.locks or 0
    if lockQuotaLimit < 1 then
        skip("Lock quota integration", "effective per-process lock quota is disabled")
    else
        local pLkQuota = writeHelper("lk_quota.lua", [[
        local s, prefix = ...
        local quota = s.proc.quotaStats()
        local limit = quota and quota.limits and quota.limits.locks
        if type(limit) ~= "number" or limit < 1 or limit % 1 ~= 0 then
            s.proc.exit(2)
        end

        local held = {}
        local allAcquired = true
        for i = 1, limit do
            local name = prefix .. tostring(i)
            if s.lock.acquire(name) ~= true then
                allAcquired = false
                break
            end
            held[#held + 1] = name
        end

        local overflowName = prefix .. "overflow"
        local denied, denyErr = s.lock.acquire(overflowName)
        local quotaDenied = denied == false
            and tostring(denyErr):find("Process quota exceeded", 1, true) ~= nil
        local released = #held > 0 and s.lock.release(held[1])
        local restored = released and s.lock.acquire(prefix .. "replacement")
        local restoredName = prefix .. "replacement"
        local ok = allAcquired and #held == limit and quotaDenied
            and released == true and restored == true

        if restored then s.lock.release(restoredName) end
        for i = 2, #held do s.lock.release(held[i]) end
        s.proc.exit(ok and 0 or 1)
    ]])
        local pidLkQuota = sys.proc.spawn("t_lock_quota", pLkQuota, {
            args = { lkQuotaPrefix },
        })
        local okLkQuota, codeLkQuota = sys.proc.wait(pidLkQuota, 2)
        check("Lock quotas bound held locks and release capacity on unlock",
            okLkQuota == true and codeLkQuota == 0,
            "wait=" .. tostring(okLkQuota) .. " code=" .. tostring(codeLkQuota))
    end

    -- Timeout in copil
    local pLkTo = writeHelper("lk_to.lua", [[
        local s, name = ...
        local ok, err = s.lock.acquire(name, 0.05)
        s.proc.exit((ok == false and err == "timeout") and 0 or 1)
    ]])
    local pidLT = sys.proc.spawn("t_lk_to", pLkTo, { args = { lk1 } })
    local okLT, codeLT = sys.proc.wait(pidLT, 2)
    check("lock acquire timeout works", okLT == true and codeLT == 0)
    check("lock release succeeds", sys.lock.release(lk1) == true)

    local lkTimeoutHeld = "_st_lq_timeout_" .. tostring(me.pid)
    local lkAfterTimeout = "_st_lq_after_" .. tostring(me.pid)
    sys.lock.acquire(lkTimeoutHeld)
    local pLkTimeoutQuota = writeHelper("lk_timeout_quota.lua", [[
        local s, heldName, freeName = ...
        local timedOut, timeoutErr = s.lock.acquire(heldName, 0.05)
        local acquired = s.lock.acquire(freeName)
        if acquired then s.lock.release(freeName) end
        s.proc.exit(timedOut == false and timeoutErr == "timeout" and acquired == true and 0 or 1)
    ]])
    local pidLkTimeoutQuota = sys.proc.spawn("t_lock_timeout_quota", pLkTimeoutQuota, {
        args = { lkTimeoutHeld, lkAfterTimeout },
        limits = { locks = 1 },
    })
    local okLkTimeoutQuota, codeLkTimeoutQuota = sys.proc.wait(pidLkTimeoutQuota, 2)
    sys.lock.release(lkTimeoutHeld)
    check("Timed-out lock waiters release their quota reservation",
        okLkTimeoutQuota == true and codeLkTimeoutQuota == 0)

    -- Auto-release la SIGKILL
    local lk2 = "_st_lk2_" .. tostring(me.pid)
    local pLkHold = writeHelper("lk_hold.lua", [[
        local s, name = ...
        s.lock.acquire(name)
        s.ipc.send(s.proc.self().ppid, "lk_held", true)
        s.proc.sleep(5)
    ]])
    local pidLH = sys.proc.spawn("t_lk_hold", pLkHold, { args = { lk2 } })
    sys.ipc.recv(2, "lk_held")
    sys.proc.kill(pidLH, sys.signals.SIGKILL)
    sys.proc.wait(pidLH, 2)
    local gotAfterKill = sys.lock.acquire(lk2, 0.2)
    if gotAfterKill then sys.lock.release(lk2) end
    check("lock auto-released when owner is SIGKILLed", gotAfterKill == true)

    -- SIGSTOP-safe handoff: A asteapta si e oprit -> B preia lock-ul fara deadlock -> SIGCONT A preia lock-ul
    local lk3 = "_st_lk3_" .. tostring(me.pid)
    sys.lock.acquire(lk3)
    local pLkWait = writeHelper("lk_wait.lua", [[
        local s, name, tag = ...
        s.ipc.send(s.proc.self().ppid, "lk_w_" .. tag, true)
        local ok = s.lock.acquire(name, 3)
        if not ok then s.proc.exit(2) end
        s.ipc.send(s.proc.self().ppid, "lk_got_" .. tag, true)
        s.lock.release(name)
        s.proc.exit(0)
    ]])
    local pidLA = sys.proc.spawn("t_lk_a", pLkWait, { args = { lk3, "A" } })
    sys.ipc.recv(2, "lk_w_A")
    sys.proc.sleep(0.05) -- A intra in asteptare pe lock
    sys.proc.signal(pidLA, sys.signals.SIGSTOP)

    local pidLB = sys.proc.spawn("t_lk_b", pLkWait, { args = { lk3, "B" } })
    sys.ipc.recv(2, "lk_w_B")
    sys.proc.sleep(0.05) -- B intra in coada dupa A

    sys.lock.release(lk3) -- trebuie sa sara peste A (stopped) si sa-i dea lock-ul lui B
    local okLB, codeLB = sys.proc.wait(pidLB, 2)
    local mGotB = sys.ipc.poll("lk_got_B")

    -- Acum dam SIGCONT lui A -> preia lock-ul ramas liber si termina curat
    sys.proc.signal(pidLA, sys.signals.SIGCONT)
    local okLA, codeLA = sys.proc.wait(pidLA, 2)
    local mGotA = sys.ipc.poll("lk_got_A")

    check("Mutex skips SIGSTOPped waiter & wakes it on SIGCONT",
        okLB == true and codeLB == 0 and mGotB ~= nil and okLA == true and codeLA == 0 and mGotA ~= nil,
        "B=" .. tostring(okLB) .. " A=" .. tostring(okLA))
end

-- =========================================================================
-- 5. Kernel Pipes (>64 KB Backpressure, O(1) Cursor, EPIPE, Timeout)
-- =========================================================================
local function testPipes()
    section("5. Kernel Pipes (Backpressure >64KB & EPIPE)")

    -- Basic + CRLF + timeout
    local r1, w1 = sys.io.pipe()
    local toLine, toErr = r1.readLine(0.05)
    check("Pipe readLine(timeout) returns timeout", toLine == nil and toErr == "timeout", toErr)
    w1.write("alpha\r\nbeta\nlast")
    w1.close()
    local l1, l2, l3, l4 = r1.readLine(), r1.readLine(), r1.readLine(), r1.readLine()
    r1.close()
    check("Pipe readLine strips CRLF + EOF",
        l1 == "alpha" and l2 == "beta" and l3 == "last" and l4 == nil)

    -- Self-write cap anti-deadlock (fara cititor extern)
    local rCap, wCap = sys.io.pipe()
    local bigChunk = string.rep("X", 20000)
    local hitCap = false
    for _ = 1, 5 do
        local okW, errW = wCap.write(bigChunk)
        if not okW and tostring(errW):find("Pipe buffer full") then
            hitCap = true
            break
        end
    end
    wCap.close()
    rCap.close()
    check("Pipe self-write respects 64KB cap without deadlock", hitCap)

    -- Backpressure real intre 2 procese (~96 KB, 1200 linii x 80B > 65536B)
    local pWriter = writeHelper("pipe_w.lua", [[
        local s = ...
        local payload = string.rep("0123456789", 7) -- 70B + tag ~= 80B/linie
        for i = 1, 1200 do
            local ok, err = s.io.writeLine(string.format("%04d:%s", i, payload))
            if not ok then s.proc.exit(10) end
        end
        s.proc.exit(0)
    ]])
    local pReader = writeHelper("pipe_r.lua", [[
        local s = ...
        local count, bytes, bad = 0, 0, false
        while true do
            local line = s.io.readLine()
            if line == nil then break end
            count = count + 1
            bytes = bytes + #line + 1
            local num = tonumber(line:sub(1, 4))
            if num ~= count then bad = true end
        end
        s.ipc.send(s.proc.self().ppid, "pipe_bp_res", { count = count, bytes = bytes, bad = bad })
        s.proc.exit(0)
    ]])
    local rBp, wBp = sys.io.pipe()
    local pidR = sys.proc.spawn("t_pipe_r", pReader, { io = { stdin = rBp } })
    local pidW = sys.proc.spawn("t_pipe_w", pWriter, { io = { stdout = wBp } })
    rBp.close()
    wBp.close()
    local okW, codeW = sys.proc.wait(pidW, 4)
    local okR, codeR = sys.proc.wait(pidR, 4)
    local mBp = sys.ipc.poll("pipe_bp_res")
    check("Pipe >64KB backpressure transfers 1200 lines (~91KB) intact",
        okW == true and codeW == 0 and okR == true and codeR == 0
        and mBp ~= nil and mBp.payload.count == 1200 and mBp.payload.bytes > 65536 and not mBp.payload.bad,
        mBp and ("lines=" .. tostring(mBp.payload.count) .. " bytes=" .. tostring(mBp.payload.bytes)) or "no result")

    -- EPIPE (Broken pipe) cand cititorul inchide stdin si iese
    local pEpipeR = writeHelper("epipe_r.lua", [[
        local s = ...
        local first = s.io.readLine()
        s.io.closeStdin()
        s.proc.exit(first and 0 or 1)
    ]])
    local pEpipeW = writeHelper("epipe_w.lua", [[
        local s = ...
        local gotBroken = false
        for i = 1, 500 do
            local ok, err = s.io.writeLine("line_" .. i)
            if not ok and err == "Broken pipe" then
                gotBroken = true
                break
            end
            if i == 1 then s.proc.sleep(0.1) end
        end
        s.proc.exit(gotBroken and 0 or 1)
    ]])
    local rEp, wEp = sys.io.pipe()
    local pidEpR = sys.proc.spawn("t_ep_r", pEpipeR, { io = { stdin = rEp } })
    local pidEpW = sys.proc.spawn("t_ep_w", pEpipeW, { io = { stdout = wEp } })
    rEp.close()
    wEp.close()
    local okEpR, codeEpR = sys.proc.wait(pidEpR, 2)
    local okEpW, codeEpW = sys.proc.wait(pidEpW, 2)
    check("Pipe EPIPE ('Broken pipe') delivered when reader exits",
        okEpR == true and codeEpR == 0 and okEpW == true and codeEpW == 0,
        "R=" .. tostring(codeEpR) .. " W=" .. tostring(codeEpW))
end

-- =========================================================================
-- 6. VFS (/, /tmp, /proc, /dev), Cota 256KB & Protectie Cai Sistem
-- =========================================================================
local function testVfs()
    section("6. VFS (/tmp, /proc, /dev & System Path Guards)")

    check("vfs.resolve normalizes .. / . / backslash",
        sys.fs.resolve("/a/b/../c/./d\\e") == "/a/c/d/e" and sys.fs.resolve("/../../..") == "/")

    check("sys.fs.isProtected detects core & NTFS-normalized paths",
        sys.fs.isProtected("/")
        and sys.fs.isProtected("/boot/kernel.lua")
        and sys.fs.isProtected("/sys/init.lua")
        and sys.fs.isProtected("/etc/modules.lua")
        and sys.fs.isProtected("/bin/edit.lua")
        and sys.fs.isProtected("/lib/fmt.lua")
        and sys.fs.isProtected("/startup.lua")
        and sys.fs.isProtected("/Boot. /evil.lua")
        and not sys.fs.isProtected("/tmp/ok.txt"))

    -- Protectie scriere/stergere pe cai sistem intr-un copil caps={}
    local pFsGuard = writeHelper("fs_guard.lua", [[
        local s = ...
        local bad = {}
        for _, p in ipairs({ "/boot/x", "/sys/x", "/etc/x", "/bin/x", "/lib/x", "/startup.lua", "/Boot.. /x" }) do
            local h = s.fs.open(p, "w")
            if h then h.close(); bad[#bad + 1] = "open:" .. p end
            if s.fs.delete(p) then bad[#bad + 1] = "del:" .. p end
        end
        s.proc.exit(#bad == 0 and 0 or 1)
    ]])
    local pidFG = sys.proc.spawn("t_fs_guard", pFsGuard, { caps = {} })
    local okFG, codeFG = sys.proc.wait(pidFG, 2)
    check("Protected system paths block write/delete without fs_sys", okFG == true and codeFG == 0)

    -- tmpfs writes are visible immediately, like host filesystem handles.
    local fImmediate = TMP_DIR .. "/immediate.txt"
    local hImmediateW = sys.fs.open(fImmediate, "w")
    hImmediateW.write("visible-before-flush")
    local hImmediateR = sys.fs.open(fImmediate, "r")
    local immediateData = hImmediateR and hImmediateR.readAll() or nil
    if hImmediateR then hImmediateR.close() end
    hImmediateW.close()
    check("tmpfs write is visible before flush", immediateData == "visible-before-flush")

    -- tmpfs: open("w") imediat vizibil, CRLF stripping, binary, append, cota 256KB + eliberare spatiu
    local fTxt = TMP_DIR .. "/crlf.txt"
    local hw = sys.fs.open(fTxt, "w")
    local visNow = sys.fs.exists(fTxt)
    hw.write("uno\r\ndos\r\n")
    hw.flush()
    hw.close()
    local ha = sys.fs.open(fTxt, "a")
    ha.writeLine("tres")
    ha.close()
    local hr = sys.fs.open(fTxt, "r")
    local rl1, rl2, rl3, rl4 = hr.readLine(), hr.readLine(), hr.readLine(), hr.readLine()
    hr.close()
    check("tmpfs open('w') immediate + append + CRLF readLine",
        visNow and rl1 == "uno" and rl2 == "dos" and rl3 == "tres" and rl4 == nil)

    local fBin = TMP_DIR .. "/bin.dat"
    local hbw = sys.fs.open(fBin, "wb")
    hbw.write(0)
    hbw.write(65)
    hbw.write(255)
    hbw.close()
    local hbr = sys.fs.open(fBin, "rb")
    local b1, b2, b3, b4 = hbr.read(), hbr.read(), hbr.read(), hbr.read()
    hbr.close()
    check("tmpfs binary wb/rb byte round-trip", b1 == 0 and b2 == 65 and b3 == 255 and b4 == nil)

    -- Cota 256 KB + recuperare spatiu dupa stergere
    local fQuota = TMP_DIR .. "/quota.bin"
    local hq = sys.fs.open(fQuota, "w")
    local chunk32k = string.rep("Q", 32768)
    local hitQuota = false
    for _ = 1, 10 do
        local okW = pcall(hq.write, chunk32k)
        if not okW then hitQuota = true; break end
    end
    pcall(hq.close)
    sys.fs.delete(fQuota)
    local fReclaim = TMP_DIR .. "/reclaim.bin"
    local hrc = sys.fs.open(fReclaim, "w")
    local okReclaim = hrc ~= nil and pcall(hrc.write, string.rep("R", 65536))
    if hrc then pcall(hrc.close) end
    sys.fs.delete(fReclaim)
    check("tmpfs 256KB quota enforced & space reclaimed on delete", hitQuota and okReclaim)

    -- Separate handles must share one global quota; neither may defer failure
    -- until flush/close after another writer has committed.
    local fQuotaA = TMP_DIR .. "/quota-a.bin"
    local fQuotaB = TMP_DIR .. "/quota-b.bin"
    local hQuotaA = sys.fs.open(fQuotaA, "w")
    local hQuotaB = sys.fs.open(fQuotaB, "w")
    local quotaAOk = hQuotaA and pcall(hQuotaA.write, string.rep("A", 140000))
    local quotaBOk = hQuotaB and pcall(hQuotaB.write, string.rep("B", 140000))
    if hQuotaA then pcall(hQuotaA.close) end
    if hQuotaB then pcall(hQuotaB.close) end
    sys.fs.delete(fQuotaA)
    sys.fs.delete(fQuotaB)
    check("tmpfs quota shared across independent handles", quotaAOk == true and quotaBOk == false)

    -- replace must move a complete temp file over the destination and preserve
    -- the old destination if the source does not exist.
    local fReplaceDst = TMP_DIR .. "/replace-destination.txt"
    local fReplaceTmp = TMP_DIR .. "/replace-temporary.txt"
    local hOld = sys.fs.open(fReplaceDst, "w"); hOld.write("old"); hOld.close()
    local hNew = sys.fs.open(fReplaceTmp, "w"); hNew.write("new"); hNew.close()
    local replaceOk = sys.fs.replace(fReplaceTmp, fReplaceDst)
    local hCheck = sys.fs.open(fReplaceDst, "r")
    local replacedData = hCheck and hCheck.readAll() or nil
    if hCheck then hCheck.close() end
    local missingReplaceOk = sys.fs.replace(TMP_DIR .. "/missing.tmp", fReplaceDst)
    local hCheckAfter = sys.fs.open(fReplaceDst, "r")
    local preservedData = hCheckAfter and hCheckAfter.readAll() or nil
    if hCheckAfter then hCheckAfter.close() end
    check("VFS replace installs new file and preserves destination on failure",
        replaceOk == true and replacedData == "new"
        and not sys.fs.exists(fReplaceTmp)
        and missingReplaceOk == false and preservedData == "new")
    sys.fs.delete(fReplaceDst)

    -- Core mounts protejate la stergere
    local dTmp = sys.fs.delete("/tmp")
    local dProc = sys.fs.delete("/proc")
    local dDev = sys.fs.delete("/dev")
    check("Core mounts (/tmp, /proc, /dev) protected from delete",
        dTmp == false and dProc == false and dDev == false)

    -- procfs
    local procFiles = { "uptime", "version", "kmsg", "mounts", "procs", "stats",
        "locks", "claims", "hardware", "resources", "recovery" }
    local procOk = true
    for _, pf in ipairs(procFiles) do
        local h = sys.fs.open("/proc/" .. pf, "r")
        if not h then procOk = false else
            local data = h.readAll()
            h.close()
            if type(data) ~= "string" or #data == 0 then procOk = false end
        end
    end
    local procRo = (sys.fs.open("/proc/uptime", "w") == nil) and (sys.fs.makeDir("/proc/x") == false)
    check("procfs all virtual files readable & read-only", procOk and procRo)

    -- devfs
    local hNullW = sys.fs.open("/dev/null", "w")
    if hNullW then hNullW.writeLine("discard"); hNullW.close() end
    local hNullR = sys.fs.open("/dev/null", "r")
    local nullData = hNullR and hNullR.readAll() or nil
    if hNullR then hNullR.close() end
    local hNullBad = sys.fs.open("/dev/null", "invalid_mode")
    check("devfs /dev/null read/write & invalid mode rejected",
        hNullW ~= nil and nullData == "" and hNullBad == nil)
end

-- =========================================================================
-- 7. Process Resource Manager (timers, VFS handles & exit cleanup)
-- =========================================================================
local function testCoreResources()
    section("7. Process Resource Manager")

    local resourceApi = sys.proc.resourceStats
    check("per-process resource diagnostics are available", type(resourceApi) == "function")
    if type(resourceApi) ~= "function" then return end

    local before = resourceApi()
    local beforeHandles = before.byKind and before.byKind.file_handle or 0
    local probePath = TMP_DIR .. "/resource-handle-probe.txt"
    local probeHandle, probeErr = sys.fs.open(probePath, "w")
    local opened = resourceApi()
    local openedHandles = opened.byKind and opened.byKind.file_handle or 0
    local registered = probeHandle ~= nil and openedHandles == beforeHandles + 1
    if probeHandle then probeHandle.close() end
    local afterClose = resourceApi()
    local afterHandles = afterClose.byKind and afterClose.byKind.file_handle or 0
    check("VFS handles appear in per-process resource counts",
        registered, probeErr or ("before=" .. tostring(beforeHandles)
            .. " opened=" .. tostring(openedHandles)))
    check("explicit file close releases its resource registration",
        afterHandles == beforeHandles)

    -- An owner which exits without closing a VFS handle must still flush and
    -- close it through the process resource registry.
    local autoClosePath = TMP_DIR .. "/resource-auto-close.txt"
    local autoCloseProgram = writeHelper("resource_auto_close.lua", [[
        local s, path = ...
        local h, err = s.fs.open(path, "w")
        if not h then error(err or "open failed") end
        h.write("committed by process cleanup")
        s.proc.exit(0)
    ]])
    local autoClosePid = sys.proc.spawn("t_resource_auto_close", autoCloseProgram, {
        caps = {}, args = { autoClosePath },
    })
    local autoCloseOk, autoCloseCode, _, autoCloseCleanup = sys.proc.wait(autoClosePid, 2)
    local autoCloseRead = sys.fs.open(autoClosePath, "r")
    local autoCloseData = autoCloseRead and autoCloseRead.readAll() or nil
    if autoCloseRead then autoCloseRead.close() end
    -- Every process owns a process_slot lease for its global process quota.
    -- Therefore this cleanup must release two resources: process_slot + file_handle.
    local autoCloseKinds = autoCloseCleanup and autoCloseCleanup.byKind or {}
    local autoCloseQuotaBefore = autoCloseCleanup and autoCloseCleanup.quotaBefore or {}
    local autoCloseQuotaRemaining = autoCloseCleanup and autoCloseCleanup.quotaRemaining or {}
    local autoCloseKindTotal = 0
    for _, count in pairs(autoCloseKinds) do autoCloseKindTotal = autoCloseKindTotal + count end
    local autoCloseCleanupOk = autoCloseCleanup ~= nil
        and autoCloseCleanup.attempted == 2
        and autoCloseCleanup.released == 2
        and autoCloseCleanup.failed == 0
        and autoCloseCleanup.remaining == 0
        and autoCloseKindTotal == autoCloseCleanup.attempted
        and (autoCloseKinds.process_slot or 0) == 1
        and (autoCloseKinds.file_handle or 0) == 1
        and (autoCloseQuotaBefore.file_handles or 0) == 1
        and (autoCloseQuotaRemaining.file_handles or 0) == 0
        and autoCloseCleanup.quotaLeasesRemaining == 0
    check("process exit closes and commits still-open VFS handles",
        autoClosePid ~= nil and autoCloseOk == true and autoCloseCode == 0
        and autoCloseData == "committed by process cleanup"
        and autoCloseCleanupOk,
        string.format("attempted=%s released=%s failed=%s remaining=%s file_handle=%s process_slot=%s quota_handles=%s",
            tostring(autoCloseCleanup and autoCloseCleanup.attempted),
            tostring(autoCloseCleanup and autoCloseCleanup.released),
            tostring(autoCloseCleanup and autoCloseCleanup.failed),
            tostring(autoCloseCleanup and autoCloseCleanup.remaining),
            tostring(autoCloseKinds.file_handle), tostring(autoCloseKinds.process_slot),
            tostring(autoCloseQuotaRemaining.file_handles)))

    -- A killed process owning a long timer must have the timer cancelled and
    -- its resource registration removed during deterministic exit cleanup.
    -- Do not assert state == "waiting" here: waitUntil() uses its own short
    -- host timer, and CC:Tweaked timer events are filtered by event name, so
    -- that polling timer can legitimately wake this process with an unrelated
    -- timer ID. sleep() consumes the unrelated event and waits again. The
    -- stable invariant is ownership + its quota lease, not a transient state.
    local timerReadyPath = TMP_DIR .. "/resource-timer-ready.txt"
    local timerProgram = writeHelper("resource_timer_child.lua", [[
        local s, readyPath = ...
        local h = assert(s.fs.open(readyPath, "w"))
        h.write("waiting")
        h.close()
        s.proc.sleep(30)
        s.proc.exit(99)
    ]])
    local timerPid = sys.proc.spawn("t_resource_timer", timerProgram, {
        caps = {}, args = { timerReadyPath },
    })
    local timerObservedState = nil
    local timerObservedResourceCount = nil
    local timerObservedQuota = nil
    local timerOwned = timerPid and waitUntil(function()
        local p = findProc(timerPid)
        if p then
            timerObservedState = p.state
            timerObservedResourceCount = p.resourceTypes and p.resourceTypes.timer or 0
            timerObservedQuota = p.quotaUsage and p.quotaUsage.timers or 0
        end
        return p ~= nil
            and p.resourceTypes and (p.resourceTypes.timer or 0) == 1
            and p.quotaUsage and (p.quotaUsage.timers or 0) == 1
    end, 2) or false
    -- Refresh the live snapshot immediately before SIGKILL. This makes the
    -- regression prove that the timer quota was charged while the timer was
    -- owned, rather than inferring that only from the later cleanup summary.
    local timerLiveBeforeKill = timerPid and findProc(timerPid) or nil
    if timerLiveBeforeKill then
        timerObservedState = timerLiveBeforeKill.state
        timerObservedResourceCount = timerLiveBeforeKill.resourceTypes
            and timerLiveBeforeKill.resourceTypes.timer or 0
        timerObservedQuota = timerLiveBeforeKill.quotaUsage
            and timerLiveBeforeKill.quotaUsage.timers or 0
    end
    local timerKilled = timerPid and sys.proc.signal(timerPid, sys.signals.SIGKILL) or false
    local timerExitOk, timerExitCode, _, timerCleanup
    if timerPid then
        timerExitOk, timerExitCode, _, timerCleanup = sys.proc.wait(timerPid, 2)
    end
    -- The process_slot lease is part of the same owner registry as the timer.
    -- SIGKILL must release both leases, including the global process quota.
    local timerCleanupKinds = timerCleanup and timerCleanup.byKind or {}
    local timerQuotaBefore = timerCleanup and timerCleanup.quotaBefore or {}
    local timerQuotaRemaining = timerCleanup and timerCleanup.quotaRemaining or {}
    local timerCleanupKindTotal = 0
    for _, count in pairs(timerCleanupKinds) do timerCleanupKindTotal = timerCleanupKindTotal + count end
    local timerCleanupOk = timerCleanup ~= nil
        and timerCleanup.attempted == 2
        and timerCleanup.released == 2
        and timerCleanup.failed == 0
        and timerCleanup.remaining == 0
        and timerCleanupKindTotal == timerCleanup.attempted
        and (timerCleanupKinds.process_slot or 0) == 1
        and (timerCleanupKinds.timer or 0) == 1
        and (timerQuotaBefore.timers or 0) == 1
        and (timerQuotaRemaining.timers or 0) == 0
        and timerCleanup.quotaLeasesRemaining == 0
    check("SIGKILL cleanup releases a process-owned timer",
        timerOwned and timerObservedQuota == 1
        and timerKilled == true and timerExitOk == false
        and timerExitCode == 137 and timerCleanupOk,
        string.format("owned=%s state=%s live_timer_resources=%s live_timer_quota=%s killed=%s exit_ok=%s exit_code=%s cleanup=%s/%s failed=%s remaining=%s timer=%s process_slot=%s quota_before=%s quota_after=%s quota_leases=%s",
            tostring(timerOwned), tostring(timerObservedState),
            tostring(timerObservedResourceCount), tostring(timerObservedQuota),
            tostring(timerKilled), tostring(timerExitOk), tostring(timerExitCode),
            tostring(timerCleanup and timerCleanup.released),
            tostring(timerCleanup and timerCleanup.attempted),
            tostring(timerCleanup and timerCleanup.failed),
            tostring(timerCleanup and timerCleanup.remaining),
            tostring(timerCleanupKinds.timer), tostring(timerCleanupKinds.process_slot),
            tostring(timerQuotaBefore.timers), tostring(timerQuotaRemaining.timers),
            tostring(timerCleanup and timerCleanup.quotaLeasesRemaining)))
end

-- =========================================================================
-- 8. Shared Libraries (/lib/fmt.lua)
-- =========================================================================
local function testSharedLibs()
    section("8. Shared Libraries (/lib/fmt.lua, /lib/ui.lua)")

    local fmt = sys.lib.require("fmt")
    check("fmt loaded & deep-frozen",
        type(fmt) == "table"
        and not pcall(function() fmt.padRight = nil end)
        and not pcall(rawset, fmt, "hack", 1))

    check("fmt.padRight / padLeft normal & edge-cases",
        fmt.padRight("ab", 5) == "ab   "
        and fmt.padRight("abcdef", 3) == "abc"
        and fmt.padRight("abc", 0) == ""
        and fmt.padRight("abc", -5) == ""
        and fmt.padRight("abc", nil) == ""
        and fmt.padLeft("7", 3) == "  7"
        and fmt.padLeft("abc", -2) == "")

    check("fmt.duration normal & negative clamped",
        fmt.duration(0) == "00:00:00"
        and fmt.duration(3661) == "01:01:01"
        and fmt.duration(-42) == "00:00:00"
        and fmt.duration(nil) == "00:00:00")

    local uiLib = sys.lib.require("ui")
    check("ui library loaded & deep-frozen",
        type(uiLib) == "table" and uiLib.version == "1.4.0"
        and type(uiLib.create) == "function"
        and type(uiLib.theme) == "table"
        and type(uiLib.themes) == "table"
        and type(uiLib.themes["nyx-dark"]) == "table"
        and type(uiLib.themes["nyx-light"]) == "table"
        and type(uiLib.themes.monochrome) == "table"
        and uiLib.theme.headerBackground == "8"
        and type(uiLib.themes["nyx-dark"].selectedBackground) == "string"
        and not pcall(function() uiLib.themes["nyx-light"].headerBackground = "f" end)
        and not pcall(function() uiLib.version = "tampered" end)
        and not pcall(function() uiLib.theme.headerBackground = "f" end)
        and not pcall(rawset, uiLib, "hack", true))

    local uiRows = {}
    local uiWidth, uiHeight = 24, 6
    local uiTty = {
        getSize = function() return uiWidth, uiHeight end,
        clear = function() uiRows = {}; return true end,
        blitRow = function(_, row, text, fg, bg)
            uiRows[row] = { text = text, fg = fg, bg = bg }
            return true
        end,
        setCursorBlink = function() return true end,
    }
    local ui = uiLib.create(uiTty, 1)
    local uiCreateOk = type(ui) == "table"
    if ui then
        ui:beginFrame("NyxOS Test", "READY")
        ui:drawFooter("[q] Exit")
        local componentsOk = type(ui.drawMenu) == "function"
            and type(ui.drawList) == "function"
            and type(ui.drawTabs) == "function"
            and type(ui.drawDialog) == "function"
            and type(ui.drawInput) == "function"
            and type(ui.drawStyledRow) == "function"
            and type(ui.drawNotification) == "function"
            and type(ui.setTheme) == "function"
            and type(ui.drawProgress) == "function"
        ui:drawProgress(3, "Progress", 1, 2, {
            fillFg = "a", emptyFg = "8", percentFg = "0",
        })
        local progressRendered = uiRows[3] ~= nil
            and uiRows[3].text:find("Progress", 1, true) ~= nil
            and uiRows[3].text:find("50%", 1, true) ~= nil
            and uiRows[3].fg:find("a", 1, true) ~= nil
        uiCreateOk = uiCreateOk and progressRendered
            and uiRows[1] ~= nil and uiRows[6] ~= nil
            and uiRows[1].text:find("NyxOS Test", 1, true) == 1
            and uiRows[6].text:find("[q] Exit", 1, true) == 1
            and uiRows[6].fg == string.rep("f", uiWidth)
            and uiRows[6].bg == string.rep("8", uiWidth)
            and componentsOk
        if componentsOk then
            ui:drawMenu(2, { "Overview", "Services" }, 2, { maxRows = 2 })
            local menuRendered = uiRows[2] ~= nil
            ui:drawTabs(4, { "Home", "Status" }, 2)
            local tabsRendered = uiRows[4] ~= nil
            ui:drawStyledRow(5, "Styled row", "4444444444", "7777777777")
            local styledRowRendered = uiRows[5] ~= nil
                and uiRows[5].text:find("Styled row", 1, true) == 1
            local dialogDrawn, dialogBounds = ui:drawDialog({
                title = "Confirm", message = "Test", selectedButton = 2, buttons = {
                    { id = "ok", label = "OK", shortcut = "O" },
                    { id = "cancel", label = "Cancel", shortcut = "C" },
                },
            })
            uiCreateOk = uiCreateOk and menuRendered and tabsRendered and styledRowRendered
                and dialogDrawn == true and type(dialogBounds.buttons) == "table"
                and #dialogBounds.buttons == 2 and dialogBounds.buttons[1]
                and dialogBounds.buttons[1].id == "ok"
                and dialogBounds.selectedButton == 2
        end
    end
    check("ui frame/components/header/footer render through TTY API", uiCreateOk)

    local badMod = sys.lib.tryRequire("../etc/modules")
    check("sys.lib.tryRequire blocks path traversal", badMod == nil)
end

-- =========================================================================
-- 9. TTY Isolation & Non-Destructive API Checks
-- =========================================================================
local function testTtyIsolation()
    section("9. TTY Isolation & API")

    local tty = sys.registry.get("tty")
    if not tty then
        skip("TTY tests", "tty service not registered")
        return
    end

    if type(tty.attachChild) == "function" then
        check("TTY exposes scoped direct-child foreground handoff", true)
    else
        skip("TTY direct-child foreground handoff", "TTY service must be restarted to load attachChild()")
    end

    local w, h = tty.getSize()
    local cx, cy = tty.getCursor(myTty)
    check("tty.getSize / isColor / getCursor valid",
        type(w) == "number" and w >= 1 and type(h) == "number" and h >= 1
        and type(tty.isColor()) == "boolean"
        and type(cx) == "number" and type(cy) == "number")

    local otherTty = (myTty == 1) and 2 or 1
    local crossBlocked =
        (tty.write(otherTty, "X") == false)
        and (tty.writeln(otherTty, "X") == false)
        and (tty.clear(otherTty) == false)
        and (tty.blitRow(otherTty, 1, "X", "0", "f") == false)
        and (tty.setCursor(otherTty, 1, 1) == false)
        and (tty.setCursorBlink(otherTty, false) == false)
        and (tty.enterAltScreen(otherTty) == false)
        and (tty.attach(otherTty, me.pid) == false)
        and (tty.createOutputStream(otherTty, "0") == nil)
    check("Cross-TTY write/clear/blit/attach/stream blocked", crossBlocked)

    local pBgTty = writeHelper("tty_background.lua", [[
        local s = ...
        local t = s.registry.get("tty")
        local id = s.proc.self().tty
        if not t then s.proc.exit(2) end
        local ok = t.write(id, "background output must be denied")
        s.proc.exit(ok == false and 0 or 1)
    ]])
    local pidBgTty = sys.proc.spawn("t_tty_background", pBgTty, { caps = {} })
    local okBgTty, codeBgTty = sys.proc.wait(pidBgTty, 2)
    check("Same-TTY background process cannot write to terminal",
        okBgTty == true and codeBgTty == 0)

    -- Un proces care nu e session leader nu poate deturna attach() nici pe propriul TTY
    local okSelfAttach = tty.attach(myTty, me.pid)
    check("Non-session-leader blocked from tty.attach(ownTty)", okSelfAttach == false)
end

-- =========================================================================
-- 10. Scheduler Watchdog / CPU-bound Process Fairness
-- =========================================================================
local function testWatchdog()
    section("10. Scheduler Watchdog")
    local mode = sys.proc.watchdogMode and sys.proc.watchdogMode() or "cooperative-only"
    if mode ~= "instruction-hook" then
        skip("CPU-bound process preemption", "runtime exposes no safe debug instruction hook")
        return
    end

    local nested = coroutine.create(function()
        local n = 0
        while n < 30000 do n = n + 1 end
        return "nested-complete"
    end)
    local nestedOk, nestedResult = coroutine.resume(nested)
    check("nested coroutine time slices remain invisible to applications",
        nestedOk == true and nestedResult == "nested-complete")

    -- These workloads are intentionally finite. A watchdog regression should
    -- fail a check, not leave the test computer trapped in an infinite loop.
    local mainMarker = TMP_DIR .. "/watchdog-main-tick.txt"
    local mainResult = TMP_DIR .. "/watchdog-main-result.txt"
    local mainHogPath = writeHelper("watchdog_main_hog.lua", [[
        local s, marker, result = ...
        local sum = 0
        for i = 1, 250000 do sum = sum + i end
        local tickedDuringWork = s.fs.exists(marker)
        local h = assert(s.fs.open(result, "w"))
        h.write(tickedDuringWork and "preempted" or "not-preempted")
        h.close()
        s.proc.exit(0)
    ]])
    local mainTickPath = writeHelper("watchdog_main_tick.lua",
        'local s, marker = ...; local h = assert(s.fs.open(marker, "w")); h.write("ok"); h.close(); s.proc.exit(0)')

    local mainHogPid, mainHogSpawnErr = sys.proc.spawn("t_watchdog_main_hog", mainHogPath, {
        caps = {}, args = { mainMarker, mainResult },
    })
    local mainTickPid, mainTickSpawnErr = sys.proc.spawn("t_watchdog_main_tick", mainTickPath, {
        caps = {}, args = { mainMarker },
    })
    local mainHogOk, mainHogCode
    local mainTickOk, mainTickCode
    if mainHogPid then mainHogOk, mainHogCode = sys.proc.wait(mainHogPid, 3) end
    if mainTickPid then mainTickOk, mainTickCode = sys.proc.wait(mainTickPid, 3) end
    local mainResultHandle = sys.fs.open(mainResult, "r")
    local mainResultValue = mainResultHandle and mainResultHandle.readAll() or nil
    if mainResultHandle then mainResultHandle.close() end
    check("CPU-bound main process yields to other processes",
        mainHogPid ~= nil and mainTickPid ~= nil
            and mainHogOk == true and mainHogCode == 0
            and mainTickOk == true and mainTickCode == 0
            and mainResultValue == "preempted",
        mainHogSpawnErr or mainTickSpawnErr or mainResultValue)

    -- The child coroutine has its own instruction hook. The parent's code
    -- executes very little between resumes, so only proper child-marker
    -- propagation lets the ticker run before the child finishes.
    local childMarker = TMP_DIR .. "/watchdog-child-tick.txt"
    local childResult = TMP_DIR .. "/watchdog-child-result.txt"
    local childHogPath = writeHelper("watchdog_child_hog.lua", [[
        local s, marker, result = ...
        local co = coroutine.create(function()
            local sum = 0
            for i = 1, 250000 do sum = sum + i end
            return sum
        end)
        local ok, value = coroutine.resume(co)
        while ok and coroutine.status(co) ~= "dead" do
            ok, value = coroutine.resume(co)
        end
        if not ok then s.proc.exit(2) end
        local h = assert(s.fs.open(result, "w"))
        h.write(s.fs.exists(marker) and "preempted" or "not-preempted")
        h.close()
        s.proc.exit(0)
    ]])
    local childTickPath = writeHelper("watchdog_child_tick.lua",
        'local s, marker = ...; local h = assert(s.fs.open(marker, "w")); h.write("ok"); h.close(); s.proc.exit(0)')

    local childHogPid, childHogSpawnErr = sys.proc.spawn("t_watchdog_child_hog", childHogPath, {
        caps = {}, args = { childMarker, childResult },
    })
    local childTickPid, childTickSpawnErr = sys.proc.spawn("t_watchdog_child_tick", childTickPath, {
        caps = {}, args = { childMarker },
    })
    local childHogOk, childHogCode
    local childTickOk, childTickCode
    if childHogPid then childHogOk, childHogCode = sys.proc.wait(childHogPid, 3) end
    if childTickPid then childTickOk, childTickCode = sys.proc.wait(childTickPid, 3) end
    local childResultHandle = sys.fs.open(childResult, "r")
    local childResultValue = childResultHandle and childResultHandle.readAll() or nil
    if childResultHandle then childResultHandle.close() end
    check("CPU-bound nested coroutine yields through its parent",
        childHogPid ~= nil and childTickPid ~= nil
            and childHogOk == true and childHogCode == 0
            and childTickOk == true and childTickCode == 0
            and childResultValue == "preempted",
        childHogSpawnErr or childTickSpawnErr or childResultValue)
end

-- =========================================================================
-- 11. Userspace Binaries (/bin/grep.lua, /bin/edit.lua, /bin/top.lua)
-- =========================================================================

-- =========================================================================
-- 11. Kernel Evolution (ready queues, quotas, monitor snapshot and IPC copy)
-- =========================================================================
local function testKernelEvolution()
    section("11. Kernel Evolution / Scheduler / Quotas / IPC")

    local monitorOk, monitor = pcall(sys.monitor.snapshot)
    check("System monitor returns a structured kernel snapshot",
        monitorOk and type(monitor) == "table"
        and type(monitor.scheduler) == "table"
        and type(monitor.ipc) == "table"
        and type(monitor.quotas) == "table"
        and type(monitor.processes) == "table",
        not monitorOk and monitor or nil)
    if monitorOk and type(monitor) == "table" then
        check("Scheduler diagnostics expose ready queue and aging counters",
            type(monitor.scheduler.queued) == "number"
            and type(monitor.scheduler.totalPromotions) == "number"
            and type(monitor.scheduler.maxObservedWait) == "number")
        check("IPC diagnostics expose delivery and bounded mailbox counters",
            type(monitor.ipc.delivered) == "number"
            and type(monitor.ipc.dropped) == "number"
            and type(monitor.ipc.mailboxPayloadBytes) == "number")
        check("Global resource quotas expose usage and hard limits",
            type(monitor.quotas.usage) == "table"
            and type(monitor.quotas.limits) == "table"
            and type(monitor.quotas.limits.processes) == "number")
        check("Monitoring exposes bounded recent process exit history",
            type(monitor.recentExitCount) == "number"
            and type(monitor.recentFailureCount) == "number"
            and type(monitor.exitHistoryCapacity) == "number")
        local selfRecord
        for _, record in ipairs(monitor.processes) do
            if record.pid == me.pid then selfRecord = record; break end
        end
        check("Process monitoring snapshot includes per-process quotas and queue state",
            type(selfRecord) == "table" and type(selfRecord.quotaUsage) == "table"
            and type(selfRecord.quotaLimits) == "table"
            and type(selfRecord.readyQueued) == "boolean"
            and type(selfRecord.effectivePriority) == "number"
            and type(selfRecord.readyWaitMs) == "number"
            and type(selfRecord.resourceCount) == "number"
            and type(selfRecord.resourceTypes) == "table")
    end

    local mountsOk, mounts = pcall(sys.fs.mounts)
    local rootMount, tmpMount
    if mountsOk and type(mounts) == "table" then
        for _, mount in ipairs(mounts) do
            if mount.path == "/" then rootMount = mount end
            if mount.path == "/tmp" then tmpMount = mount end
        end
    end
    check("VFS mount snapshot exposes root host-space diagnostics",
        mountsOk and type(rootMount) == "table"
        and rootMount.statsAvailable == true and type(rootMount.stats) == "table"
        and (type(rootMount.stats.capacity) == "number" or rootMount.stats.free ~= nil))
    check("VFS mount snapshot exposes bounded tmpfs usage",
        mountsOk and type(tmpMount) == "table"
        and tmpMount.statsAvailable == true and type(tmpMount.stats) == "table"
        and type(tmpMount.stats.capacity) == "number"
        and type(tmpMount.stats.used) == "number"
        and type(tmpMount.stats.free) == "number")

    local profileOk, profile = pcall(sys.hal.profile)
    local devicesOk, devices = pcall(sys.hal.list)
    check("HAL profile and peripheral inventory are available to monitoring",
        profileOk and type(profile) == "table" and type(profile.id) == "number"
        and devicesOk and type(devices) == "table")

    local ownsHwDiag = sys.proc.hasCap(me.pid, "hw_diag") == true
    local diagnosePresent = sys.hal and type(sys.hal.diagnose) == "function"
    local deniedProbeOk = false
    if diagnosePresent and not ownsHwDiag then
        local callOk, result = pcall(sys.hal.diagnose, "unknown")
        deniedProbeOk = callOk == false or result == false or result == nil
    end
    check("HAL read-only diagnostic probes require the dedicated hw_diag capability",
        diagnosePresent and not ownsHwDiag and deniedProbeOk)

    local hwmon = sys.registry.get("hwmon")
    local hwmonOk, hwmonSnapshot = false, nil
    if type(hwmon) == "table" and type(hwmon.snapshot) == "function"
        and type(hwmon.history) == "function" then
        hwmonOk, hwmonSnapshot = pcall(hwmon.snapshot)
    end
    local historyOk, hwmonHistory = false, nil
    if hwmonOk and type(hwmon) == "table" and type(hwmon.history) == "function" then
        historyOk, hwmonHistory = pcall(hwmon.history, 8)
    end
    check("Peripheral health service publishes bounded snapshot and history APIs",
        hwmonOk and type(hwmonSnapshot) == "table"
        and type(hwmonSnapshot.devices) == "table"
        and type(hwmonSnapshot.summary) == "table"
        and historyOk and type(hwmonHistory) == "table")

    local ownQuota = sys.proc.quotaStats()
    check("Current process has explicit IPC byte quotas",
        type(ownQuota.limits) == "table"
        and type(ownQuota.limits.ipc_payload_bytes) == "number"
        and type(ownQuota.limits.ipc_critical_payload_bytes) == "number"
        and type(ownQuota.limits.ipc_payload_entries) == "number"
        and type(ownQuota.limits.ipc_critical_payload_entries) == "number")

    local pid = me.pid
    local before = sys.proc.quotaStats().usage.ipc_payload_bytes or 0
    local beforeEntries = sys.proc.quotaStats().usage.ipc_payload_entries or 0
    local original = { text = string.rep("x", 256), nested = { value = 1 } }
    local sendOk, sendErr = sys.ipc.send(pid, "selftest.snapshot-copy", original)
    original.text = "sender mutation"
    original.nested.value = 99
    local received = sendOk and sys.ipc.poll("selftest.snapshot-copy") or nil
    local after = sys.proc.quotaStats().usage.ipc_payload_bytes or 0
    local afterEntries = sys.proc.quotaStats().usage.ipc_payload_entries or 0
    check("IPC snapshots plain tables at the send boundary",
        sendOk == true and received ~= nil
        and received.payload.text == string.rep("x", 256)
        and received.payload.nested.value == 1, sendErr)
    check("IPC mailbox byte and entry quotas are released when consumed",
        after == before and afterEntries == beforeEntries)

    local invalidOk, invalidErr = sys.ipc.send(pid, "selftest.invalid-payload", function() end)
    check("IPC rejects non-serializable payload values",
        invalidOk == false and type(invalidErr) == "string")
end

local function testUserspaceBinaries()
    section("11. Userspace Binaries (/bin/*)")

    local function runBin(path, args, stdinStream)
        local rOut, wOut = sys.io.pipe()
        local rErr, wErr = sys.io.pipe()
        local pid = sys.proc.spawn("t_bin", path, {
            caps = {},
            args = args or {},
            io = { stdin = stdinStream, stdout = wOut, stderr = wErr },
        })
        wOut.close()
        wErr.close()
        if not pid then
            rOut.close(); rErr.close()
            return false, -1, "", "spawn failed"
        end
        local stdoutTxt = rOut.readAll()
        local stderrTxt = rErr.readAll()
        rOut.close()
        rErr.close()
        local ok, code = sys.proc.wait(pid, 3)
        return ok, code, stdoutTxt, stderrTxt
    end

    local sample = TMP_DIR .. "/grep_sample.txt"
    local hs = sys.fs.open(sample, "w")
    hs.write("Alpha one\nbeta TWO\ngamma alpha\n-dash-line\n")
    hs.close()

    -- grep -in
    local ok1, c1, o1 = runBin("/bin/grep.lua", { "-in", "alpha", sample })
    check("grep -in matches lines 1 & 3 (exit 0)",
        ok1 == true and c1 == 0 and o1 == "1:Alpha one\n3:gamma alpha\n", o1)

    -- grep -c -v
    local ok2, c2, o2 = runBin("/bin/grep.lua", { "-icv", "alpha", sample })
    check("grep -icv counts non-matching lines", ok2 == true and c2 == 0 and o2 == "2\n", o2)

    -- grep -- pattern starting with '-'
    local ok3, c3, o3 = runBin("/bin/grep.lua", { "--", "-dash-", sample })
    check("grep -- handles pattern starting with '-'", ok3 == true and c3 == 0 and o3 == "-dash-line\n", o3)

    -- grep no match -> exit 1
    local ok4, c4 = runBin("/bin/grep.lua", { "ZZZZ_NOT_FOUND", sample })
    check("grep no match returns exit 1", ok4 == false and c4 == 1, c4)

    -- grep directory -> exit 2 + "Is a directory"
    local ok5, c5, _, e5 = runBin("/bin/grep.lua", { "local", "/sys" })
    check("grep on directory exits 2 with 'Is a directory'",
        ok5 == false and c5 == 2 and e5:find("Is a directory") ~= nil, e5)

    -- grep partial error (missing file + valid file) -> exit 2 + still outputs valid match
    local ok6, c6, o6, e6 = runBin("/bin/grep.lua", { "beta", TMP_DIR .. "/nope.txt", sample })
    check("grep partial missing file exits 2 & scans valid file",
        ok6 == false and c6 == 2 and o6:find("beta TWO") ~= nil and #e6 > 0, "c=" .. tostring(c6))

    -- grep via pipe stdin
    local rIn, wIn = sys.io.pipe()
    wIn.write("foo 1\nbar 2\nfoo 3\n")
    wIn.close()
    local ok7, c7, o7 = runBin("/bin/grep.lua", { "foo" }, rIn)
    rIn.close()
    check("grep reads from stdin pipe", ok7 == true and c7 == 0 and o7 == "foo 1\nfoo 3\n", o7)

    -- edit.lua directory guard (non-destructive, exits before touching screen)
    local okEd, cEd, _, eEd = runBin("/bin/edit.lua", { "/sys" })
    check("edit /sys refuses directory cleanly (exit 1)",
        okEd == false and cEd == 1 and eEd:find("cannot edit directory") ~= nil, eEd)

    -- Compile every Lua source shipped in the OS tree. This is a syntax-only
    -- validation in the current NyxOS Lua environment; it does not execute files.
    local compileOk = true
    local compileErrors = {}
    local luaFiles = {}
    local scanVisited = {}
    local MAX_COMPILE_FILES = 4096
    local MAX_COMPILE_DEPTH = 32

    local function scanLuaTree(directory, depth)
        if depth > MAX_COMPILE_DEPTH then
            return false, "maximum directory depth exceeded at " .. directory
        end
        if scanVisited[directory] then return true end
        scanVisited[directory] = true

        local listOK, entries = pcall(sys.fs.list, directory)
        if not listOK or type(entries) ~= "table" then
            return false, directory .. ": list failed: " .. tostring(entries)
        end
        table.sort(entries)

        for _, name in ipairs(entries) do
            if type(name) ~= "string" or name == "" or name:find("/", 1, true) then
                return false, directory .. ": invalid directory entry"
            end
            local path = directory == "/" and ("/" .. name) or (directory .. "/" .. name)
            local dirOK, isDir = pcall(sys.fs.isDir, path)
            if not dirOK then
                return false, path .. ": isDir failed: " .. tostring(isDir)
            end
            if isDir then
                local ok, err = scanLuaTree(path, depth + 1)
                if not ok then return false, err end
            elseif path:match("%.lua$") then
                luaFiles[#luaFiles + 1] = path
                if #luaFiles > MAX_COMPILE_FILES then
                    return false, "Lua file limit exceeded (" .. MAX_COMPILE_FILES .. ")"
                end
            end
        end
        return true
    end

    for _, root in ipairs({ "/bin", "/lib", "/boot", "/etc", "/sys" }) do
        local ok, err = scanLuaTree(root, 0)
        if not ok then
            compileOk = false
            compileErrors[#compileErrors + 1] = err
        end
    end

    table.sort(luaFiles)
    for _, path in ipairs(luaFiles) do
        local openOK, handle, openErr = pcall(sys.fs.open, path, "r")
        if not openOK or not handle then
            compileOk = false
            compileErrors[#compileErrors + 1] = path .. " (open: " .. tostring(openErr or handle) .. ")"
        else
            local readOK, source = pcall(handle.readAll)
            local closeOK, closeResult = pcall(handle.close)
            if not readOK or type(source) ~= "string" then
                compileOk = false
                compileErrors[#compileErrors + 1] = path .. " (read: " .. tostring(source) .. ")"
            elseif not closeOK or closeResult == false then
                compileOk = false
                compileErrors[#compileErrors + 1] = path .. " (close: " .. tostring(closeResult) .. ")"
            else
                local fn, cerr = load(source, "@" .. path, "t", {})
                if not fn then
                    compileOk = false
                    compileErrors[#compileErrors + 1] = path .. " (compile: " .. tostring(cerr) .. ")"
                end
            end
        end
    end
    check("All Lua sources under /bin, /lib, /boot, /etc and /sys compile", compileOk,
        #compileErrors > 0 and table.concat(compileErrors, "; ") or (#luaFiles .. " files"))
end

-- =========================================================================
-- Runner Principal cu Cleanup Garantat
-- =========================================================================
sys.fs.makeDir(TMP_DIR)
local tStart = sys.time.uptime()

local okAll, fatalErr = xpcall(function()
    testSandboxAndSecurity()
    testProcessesAndSignals()
    testIpcAndRegistry()
    testLocks()
    testPipes()
    testVfs()
    testCoreResources()
    testSharedLibs()
    testTtyIsolation()
    testWatchdog()
    testKernelEvolution()
    testUserspaceBinaries()
end, function(e)
    return tostring(e)
end)

-- Curatare garantata director temporar
pcall(sys.fs.delete, TMP_DIR)

if not okAll then
    totalFail = totalFail + 1
    out("FATAL TEST HARNESS ERROR: " .. tostring(fatalErr), "e")
end

local elapsed = sys.time.uptime() - tStart
out("-----------------------------------------", "8")
out(string.format("NyxOS Self-Test (%.2fs): %d PASS | %d FAIL | %d SKIP",
    elapsed, totalPass, totalFail, totalSkip), totalFail == 0 and "5" or "e")

if totalFail > 0 then
    out("Failed checks:", "e")
    for _, name in ipairs(failedList) do
        out("  - " .. name, "e")
    end
end

if totalSkip > 0 then
    out("Skipped checks:", "4")
    for _, name in ipairs(skippedList) do
        out("  - " .. name, "4")
    end
end

if totalFail > 0 then
    sys.proc.exit(1)
elseif totalSkip > 0 then
    sys.proc.exit(77)
else
    sys.proc.exit(0)
end
